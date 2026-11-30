#!/usr/bin/env bats
# The tree that becomes live is the staged tree. These tests run the workflow's own install step, with /var/www
# replaced by a temporary directory, and plant entries between the copy and the promotion.

setup() {
  WORKFLOW="$BATS_TEST_DIRNAME/../.github/workflows/deploy-static-site.yml"
  STEP="$BATS_TEST_TMPDIR/install-step.sh"
  WWW="$BATS_TEST_TMPDIR/www"
  WORK="$BATS_TEST_TMPDIR/checkout"
  RELEASE_SHA=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
  mkdir -p "$WWW/site" "$WORK/.shared-workflows/scripts" "$BATS_TEST_TMPDIR/bin"
  cp "$BATS_TEST_DIRNAME/../scripts/"{sync-publish-tree,webroot-generation}.sh "$WORK/.shared-workflows/scripts/"
  cp "$BATS_TEST_DIRNAME/../scripts/verify-site-origin-sha.sh" "$WORK/.shared-workflows/scripts/"
  cp "$BATS_TEST_DIRNAME/../scripts/check-public-source-main.py" "$WORK/.shared-workflows/scripts/"
  cat > "$WORK/.shared-workflows/scripts/check-site-main.sh" <<'STUB'
set -eu
[[ ! -v CALLER_MAIN_TOKEN_JSON && ! -v caller_main_token_json && "$#" -eq 0 ]]
IFS= read -r credential
[[ "$credential" == '"synthetic_install_token"' ]]
printf '%s\n' "${FRESHNESS_RESULT:-true}"
exit "${FRESHNESS_EXIT:-0}"
STUB
  # Observe a staging child that starts before the late credential consumer.
  local real_rsync
  real_rsync="$(command -v rsync)"
  cat > "$BATS_TEST_TMPDIR/bin/rsync" <<'STUB'
#!/bin/bash
set -eu
[[ ! -v CALLER_MAIN_TOKEN_JSON && ! -v caller_main_token_json ]]
[[ "$*" != *synthetic_install_token* ]]
printf 'clean staging child\n' > "$STAGING_CHILD"
exec "$REAL_RSYNC" "$@"
STUB
  chmod +x "$BATS_TEST_TMPDIR/bin/rsync"
  export REAL_RSYNC="$real_rsync" STAGING_CHILD="$BATS_TEST_TMPDIR/staging-child"
  printf old-site > "$WWW/site/index.html"
  printf new-site > "$WORK/index.html"
  chmod 755 "$WORK"
  awk '
    /^      - name: Atomic install/ { in_step = 1; next }
    in_step && /^        run: \|$/ { in_run = 1; next }
    in_run && /^      - name:/ { exit }
    in_run { sub(/^          /, ""); print }
  ' "$WORKFLOW" | sed "s#\"/var/www/#\"$WWW/#" > "$STEP"
  grep -qF "dst=\"$WWW/\${WEBROOT}\"" "$STEP"
}

teardown() {
  chmod -R u+rwX "$BATS_TEST_TMPDIR" 2>/dev/null || true
}

install_step() {
  : > "$BATS_TEST_TMPDIR/install-output"
  printf '%s\n' "$RELEASE_SHA" > "$WORK/SOURCE_COMMIT"
  run env RELEASE_SHA="$RELEASE_SHA" WEBROOT=site PUBLISH_DIR=. GITHUB_SHA="${CALLER_SHA:-0123456789abcdef0123456789abcdef01234567}" \
    GITHUB_API_URL=https://api.github.com GITHUB_REPOSITORY=example/site GITHUB_REF="${CALLER_REF:-refs/heads/main}" \
    GITHUB_EVENT_NAME="${CALLER_EVENT:-push}" GITHUB_OUTPUT="$BATS_TEST_TMPDIR/install-output" \
    PATH="${INSTALL_PATH:-$BATS_TEST_TMPDIR/bin:$PATH}" \
    CALLER_MAIN_TOKEN_JSON='"synthetic_install_token"' caller_main_token_json=synthetic_ambient \
    PUBLIC_SOURCE_REPOSITORY="${PUBLIC_SOURCE_REPOSITORY:-}" PUBLIC_SOURCE_SHA="${PUBLIC_SOURCE_SHA:-}" \
    /bin/bash -c 'cd "$1" && /bin/bash -ax "$2"' _ "$WORK" "$STEP"
}

@test "a push that becomes stale during staging leaves live and removes its staging tree" {
  export FRESHNESS_RESULT=false
  install_step
  [ "$status" -eq 0 ] &&
    [ "$(cat "$WWW/site/index.html")" = old-site ] &&
    [ ! -s "$BATS_TEST_TMPDIR/install-output" ] &&
    [ "$(cat "$STAGING_CHILD")" = "clean staging child" ] &&
    [[ "$output" != *synthetic_install_token* && "$output" != *synthetic_ambient* ]] &&
    [ "$(find "$WWW" -mindepth 1 -maxdepth 1 ! -name .site.deploy-generations | wc -l)" -eq 1 ]
}

@test "failed freshness check during staging leaves the live tree untouched" {
  export FRESHNESS_EXIT=1
  install_step
  live_site_untouched && [ ! -s "$BATS_TEST_TMPDIR/install-output" ]
}

# after_copy SHELL-LINE: a stand-in rsync that copies for real and then runs the line with $staging set.
after_copy() {
  local real
  real="$REAL_RSYNC"
  printf '#!/usr/bin/env bash\n"%s" "$@" || exit $?\nstaging="${@: -1}"\n%s\n' "$real" "$1" > "$BATS_TEST_TMPDIR/bin/rsync"
  chmod +x "$BATS_TEST_TMPDIR/bin/rsync"
}

live_site_untouched() {
  [ "$status" -ne 0 ] \
    && [ "$(cat "$WWW/site/index.html")" = old-site ] \
    && [ "$(find "$WWW" -mindepth 1 -maxdepth 1 ! -name .site.deploy-generations | wc -l)" -eq 1 ]
}

public_source_fixture() {
  export PUBLIC_SOURCE_REPOSITORY=example/example PUBLIC_SOURCE_SHA="$RELEASE_SHA"
  export PUBLIC_BODY="$BATS_TEST_TMPDIR/public-body" PUBLIC_CALL="$BATS_TEST_TMPDIR/public-call"
  export GENERATION_DIRECTORY="$WWW/.site.deploy-generations"
  cat > "$BATS_TEST_TMPDIR/bin/curl" <<'STUB'
#!/usr/bin/env bash
set -eu
[[ "$1" == --disable && "${@: -1}" == https://api.github.com/repos/example/example/git/ref/heads/main ]]
[[ "$*" != *Authorization* && "$*" != *synthetic_install_token* && "$*" != *--location* ]]
[[ ! -v CALLER_MAIN_TOKEN_JSON && ! -v caller_main_token_json ]]
rc=0
flock -n -E 42 "$GENERATION_DIRECTORY" true || rc=$?
[[ "$rc" -eq 42 ]]
printf 'generation lock held\n' >> "$PUBLIC_CALL"
[[ "${PUBLIC_TRANSPORT_ERROR:-false}" == false ]] || exit 7
cat "$PUBLIC_BODY"
printf '\n%s' "${PUBLIC_HTTP_STATUS:-200}"
STUB
  chmod +x "$BATS_TEST_TMPDIR/bin/curl"
  printf '{"ref":"refs/heads/main","object":{"type":"commit","sha":"%s"}}' "$RELEASE_SHA" > "$PUBLIC_BODY"
}

public_source_skip_preserves_origin() {
  [ "$status" -eq 0 ] \
    && [ "$(cat "$WWW/site/index.html")" = old-site ] \
    && [ ! -s "$BATS_TEST_TMPDIR/install-output" ] \
    && [ "$(cat "$PUBLIC_CALL")" = "generation lock held" ] \
    && [ -z "$(ls -A "$GENERATION_DIRECTORY")" ] \
    && [ "$(find "$WWW" -mindepth 1 -maxdepth 1 ! -name .site.deploy-generations | wc -l)" -eq 1 ]
}

@test "current public main installs under the generation lock and exposes the install result" {
  public_source_fixture
  install_step
  [ "$status" -eq 0 ]
  [ "$(cat "$WWW/site/index.html")" = new-site ]
  [ "$(cat "$PUBLIC_CALL")" = "generation lock held" ]
  grep -qxF 'installed=true' "$BATS_TEST_TMPDIR/install-output"
  grep -qF 'value: ${{ jobs.deploy.outputs.installed }}' "$WORKFLOW"
  grep -qF 'installed: ${{ steps.install.outputs.installed }}' "$WORKFLOW"
}

@test "public main advancing during staging makes a push skip without touching the live webroot" {
  public_source_fixture
  after_copy "sed -i 's/$RELEASE_SHA/bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb/' \"\$PUBLIC_BODY\""
  install_step
  public_source_skip_preserves_origin
}

@test "a stale public source on manual dispatch fails before generation allocation" {
  public_source_fixture
  sed -i "s/$RELEASE_SHA/bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb/" "$PUBLIC_BODY"
  export CALLER_EVENT=workflow_dispatch
  install_step
  live_site_untouched
  [ ! -s "$BATS_TEST_TMPDIR/install-output" ]
  [ -z "$(ls -A "$GENERATION_DIRECTORY")" ]
}

@test "public ref rejects malformed duplicate and nonstandard JSON before install" {
  public_source_fixture
  local body valid
  valid="$(cat "$PUBLIC_BODY")"
  for body in 'not json' "$valid $valid" \
    '{"ref":"refs/heads/main","object":null}' \
    "{\"ref\":\"refs/heads/main\",\"ref\":\"refs/heads/main\",\"object\":{\"type\":\"commit\",\"sha\":\"$RELEASE_SHA\"}}" \
    "${valid%\}},\"metadata\":NaN}" "${valid%\}},\"metadata\":Infinity}" "${valid%\}},\"metadata\":-Infinity}"; do
    printf '%s' "$body" > "$PUBLIC_BODY"
    install_step
    live_site_untouched
    [ ! -s "$BATS_TEST_TMPDIR/install-output" ]
    [ -z "$(ls -A "$GENERATION_DIRECTORY")" ]
  done
}

@test "public ref transport error and redirects fail closed" {
  public_source_fixture
  export PUBLIC_TRANSPORT_ERROR=true
  install_step
  live_site_untouched
  export PUBLIC_TRANSPORT_ERROR=false PUBLIC_HTTP_STATUS=302
  install_step
  live_site_untouched
  [ ! -s "$BATS_TEST_TMPDIR/install-output" ]
  [ -z "$(ls -A "$GENERATION_DIRECTORY")" ]
}

@test "missing Python fails before a public ref request and leaves the live webroot untouched" {
  public_source_fixture
  export INSTALL_PATH="$BATS_TEST_TMPDIR/bin"
  local tool
  for tool in bash chmod cp find flock mkdir mktemp rm stat mv; do
    ln -s "$(command -v "$tool")" "$INSTALL_PATH/$tool"
  done
  install_step
  [ "$status" -eq 1 ]
  [[ "$output" == *"python3 is required on the site deploy runner to validate the caller main ref."* ]]
  [ "$(cat "$STAGING_CHILD")" = "clean staging child" ]
  live_site_untouched
  [ ! -e "$PUBLIC_CALL" ]
  [ ! -s "$BATS_TEST_TMPDIR/install-output" ]
  [ -z "$(ls -A "$GENERATION_DIRECTORY")" ]
}

@test "public verifier rejects an unsafe repository and a missing explicit SHA without making a request" {
  public_source_fixture
  export PUBLIC_SOURCE_REPOSITORY='example/..'
  install_step
  live_site_untouched
  [ ! -e "$PUBLIC_CALL" ]
  export PUBLIC_SOURCE_REPOSITORY=example/example PUBLIC_SOURCE_SHA=
  install_step
  live_site_untouched
  [ ! -e "$PUBLIC_CALL" ]
}

@test "omitting the public source repository installs with the existing private-only gate" {
  public_source_fixture
  unset PUBLIC_SOURCE_REPOSITORY PUBLIC_SOURCE_SHA
  rm "$WORK/.shared-workflows/scripts/check-public-source-main.py"
  install_step
  [ "$status" -eq 0 ]
  [ "$(cat "$WWW/site/index.html")" = new-site ]
  [ ! -e "$PUBLIC_CALL" ]
  grep -qxF 'installed=true' "$BATS_TEST_TMPDIR/install-output"
}

@test "install step promotes a clean tree, keeps server .env files and the source directory mode" {
  printf SERVER=1 > "$WWW/site/.env"
  printf SERVER=2 > "$WWW/site/.env.local"
  install_step
  [ "$status" -eq 0 ] \
    && [ "$(cat "$WWW/site/index.html")" = new-site ] \
    && [ "$(cat "$WWW/site/.env")" = SERVER=1 ] \
    && [ "$(cat "$WWW/site/.env.local")" = SERVER=2 ] \
    && [ "$(stat -c %a "$WWW/site")" = 755 ] \
    && [ -z "$(find "$WWW" -mindepth 1 -maxdepth 1 -name 'site.next.*')" ]
}

@test "install step uses fresh staging: a leftover per-commit directory is neither reused nor published" {
  mkdir -p "$WWW/site.next.01234567/.git"
  printf leftover > "$WWW/site.next.01234567/.git/config"
  install_step
  [ "$status" -eq 0 ] \
    && [ "$(cat "$WWW/site/index.html")" = new-site ] \
    && [ ! -e "$WWW/site/.git" ] \
    && [ -f "$WWW/site.next.01234567/.git/config" ]
}

@test "install step refuses a dot entry planted in staging before promotion" {
  after_copy 'printf planted > "$staging/.env.planted"'
  install_step
  live_site_untouched \
    && [[ "$output" == *"staged tree holds"* ]] \
    && [[ "$output" == *"refused: .env.planted"* ]]
}

@test "staged scan skips nothing: a never-copied directory that arrives anyway is refused" {
  after_copy 'mkdir -p "$staging/sub/.git" && printf x > "$staging/sub/.git/config"'
  install_step
  live_site_untouched && [[ "$output" == *"refused: sub/.git/"* ]]
}

@test "install step refuses a link planted in staging before promotion" {
  after_copy 'ln -s index.html "$staging/late-link"'
  install_step
  live_site_untouched && [[ "$output" == *"refused: late-link (symbolic link)"* ]]
}

@test "install step refuses an ordinary-named link that points to a dot path" {
  mkdir -p "$WORK/.git"
  printf SECRET_MARKER > "$WORK/.git/config"
  ln -s .git/config "$WORK/settings.txt"
  install_step
  live_site_untouched \
    && [[ "$output" == *"refused: settings.txt (symbolic link)"* ]] \
    && [[ "$output" != *"SECRET_MARKER"* ]] \
    && [[ "$output" != *".git/config"* ]]
}

@test "install step refuses when the staged tree cannot be read completely" {
  [ "$(id -u)" -ne 0 ] || skip "root reads every directory"
  after_copy 'mkdir "$staging/locked" && chmod 000 "$staging/locked"'
  install_step
  live_site_untouched && [[ "$output" == *"could not read the whole staged tree"* ]]
}

@test "install step refuses an unreadable directory in the publish source" {
  [ "$(id -u)" -ne 0 ] || skip "root reads every directory"
  mkdir "$WORK/locked"
  chmod 000 "$WORK/locked"
  install_step
  live_site_untouched && [[ "$output" == *"could not read the whole publish source"* ]]
}

@test "sync refuses a destination that already has content" {
  mkdir -p "$BATS_TEST_TMPDIR/used/.cache"
  run bash "$WORK/.shared-workflows/scripts/sync-publish-tree.sh" "$WORK" "$BATS_TEST_TMPDIR/used"
  [ "$status" -eq 1 ] && [[ "$output" == *"staging directory is not empty"* ]]
}

@test "repeated install at the same commit keeps distinct predecessor archives" {
  install_step
  [ "$status" -eq 0 ]
  IFS= read -r first < "$BATS_TEST_TMPDIR/install-output"
  first="${first#predecessor=}"
  printf newer-site > "$WORK/index.html"
  install_step
  [ "$status" -eq 0 ]
  IFS= read -r second < "$BATS_TEST_TMPDIR/install-output"
  second="${second#predecessor=}"
  [ "$first" != "$second" ] &&
    [ "$(cat "$first/index.html")" = old-site ] &&
    [ "$(cat "$second/index.html")" = new-site ]
}

extract_health_step() {
  awk '
    /^      - name: Health check with rollback/ { in_step = 1; next }
    in_step && /^        run: \|$/ { in_run = 1; next }
    in_run && /^      - name:/ { exit }
    in_run { sub(/^          /, ""); print }
  ' "$WORKFLOW" | sed "s#\"/var/www/#\"$WWW/#" > "$BATS_TEST_TMPDIR/health.sh"
}

run_health_step() {
  run env WEBROOT=site DOMAIN=example.com SCHEME=http PREDECESSOR="$predecessor" \
    GENERATION="$generation" BEACON="$beacon" RELEASE_SHA="$RELEASE_SHA" ROOT_STATUS="$1" \
    PATH="$BATS_TEST_TMPDIR/bin:$PATH" bash -c 'cd "$1" && bash "$2"' _ "$WORK" "$BATS_TEST_TMPDIR/health.sh"
}

@test "failed origin health or wrong full revision restores the exact predecessor" {
  install_step
  [ "$status" -eq 0 ]
  read_attempt
  mkdir "$WWW/site.old.unrelated"
  printf unrelated > "$WWW/site.old.unrelated/index.html"
  extract_health_step
  cat > "$BATS_TEST_TMPDIR/bin/curl" <<'STUB'
#!/usr/bin/env bash
if [[ "$*" != *SOURCE_COMMIT ]]; then
  printf '%s' "$ROOT_STATUS"
  exit 0
fi
while (($#)); do
  if [[ "$1" == -o ]]; then
    printf '%040d\n' 0 > "$2"
    break
  fi
  shift
done
printf 200
STUB
  chmod +x "$BATS_TEST_TMPDIR/bin/curl"
  for root_status in 503 200; do
    run_health_step "$root_status"
    [ "$status" -eq 1 ] || return 1
    [ "$(cat "$WWW/site/index.html")" = old-site ] || return 1
    [ "$(cat "$WWW/site.old.unrelated/index.html")" = unrelated ] || return 1
    [ "$(cat "$WWW/site.broken.${predecessor##*.}/index.html")" = new-site ] || return 1
    if [[ "$root_status" == 503 ]]; then
      mv "$WWW/site" "$predecessor"
      mv "$WWW/site.broken.${predecessor##*.}" "$WWW/site"
    fi
  done
}

read_attempt() {
  predecessor="$(sed -n 's/^predecessor=//p' "$BATS_TEST_TMPDIR/install-output")"
  generation="$(sed -n 's/^generation=//p' "$BATS_TEST_TMPDIR/install-output")"
  beacon="$(sed -n 's/^beacon=//p' "$BATS_TEST_TMPDIR/install-output")"
}

stub_public_readback() {
  cat > "$BATS_TEST_TMPDIR/bin/curl" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
if [[ "$*" == *"/purge_cache"* ]]; then
  IFS= read -r config
  [[ "$config" == 'header = "Authorization: Bearer synthetic-purge-failure"' ]]
  printf '{"success":false}\n200'
  exit 0
fi
if [[ "$*" == *--resolve* ]]; then
  [[ "$*" == *"--noproxy *"* ]]
  if [[ "${*: -1}" == */SOURCE_COMMIT ]]; then
    while [[ "$1" != -o ]]; do shift; done
    if [[ -v RESTORED_SHA ]]; then
      printf '%s\n' "$RESTORED_SHA" > "$2"
    else
      cat "$FIXTURE_WEBROOT/SOURCE_COMMIT" > "$2"
    fi
    printf 200
  else
    printf '200\n'
  fi
  exit 0
fi
[[ "$1" == --disable && "$2" == --no-location && "$3 $4" == "--proto =https" ]]
if [[ "${*: -1}" == "https://example.com/SOURCE_COMMIT" ]]; then
  while [[ "$1" != --output ]]; do shift; done
  printf '%s' "$PUBLIC_REVISION_BODY" > "$2"
  printf '%s' "$PUBLIC_REVISION_STATUS"
  exit 0
fi
[[ "${*: -1}" == "https://example.com/.well-known/shared-deploy-$EXPECTED.txt" ]]
while [[ "$1" != --output ]]; do shift; done
printf '%s' "$PUBLIC_BODY" > "$2"
if [[ "${PUBLIC_NUL:-false}" == true ]]; then printf '\0' >> "$2"; fi
printf '%s' "$PUBLIC_STATUS"
STUB
  chmod +x "$BATS_TEST_TMPDIR/bin/curl"
}

verify_attempt() {
  run env WEBROOT_PARENT="$WWW" PATH="$BATS_TEST_TMPDIR/bin:$PATH" \
    EXPECTED="$generation-$beacon" PUBLIC_BODY="$1" PUBLIC_STATUS="${2:-200}" \
    FIXTURE_WEBROOT="$WWW/site" \
    PUBLIC_REVISION_BODY="${3-$RELEASE_SHA$'\n'}" PUBLIC_REVISION_STATUS="${4:-200}" \
    bash "$BATS_TEST_DIRNAME/../scripts/verify-webroot-generation.sh" example.com site \
      "$generation" "$beacon" "$predecessor" "$RELEASE_SHA" http
}

@test "a later prune preserves the last verified origin across a failed purge" {
  stub_public_readback
  printf verified-site > "$WORK/index.html"
  install_step
  [ "$status" -eq 0 ]
  read_attempt
  verified="$generation"
  verify_attempt "$generation-$beacon"
  [ "$status" -eq 0 ]
  [[ "$output" == *"Public SOURCE_COMMIT verified: $RELEASE_SHA"* ]]
  [ -d "$WWW/.site.deploy-generations/$verified/verified" ]

  printf purge-failed-site > "$WORK/index.html"
  install_step
  [ "$status" -eq 0 ]
  read_attempt
  unverified="$generation"
  protected="$predecessor"
  run env DOMAIN=example.com CLOUDFLARE_ZONE_ID=0123456789abcdef0123456789abcdef \
    PATH="$BATS_TEST_TMPDIR/bin:$PATH" bash "$BATS_TEST_DIRNAME/../scripts/cloudflare-cache.sh" purge \
    <<<'"synthetic-purge-failure"'
  [ "$status" -eq 1 ]
  [[ "$output" == *"purge did not report success"* ]]
  [ "$(cat "$WWW/site/index.html")" = purge-failed-site ]
  [ "$(cat "$protected/index.html")" = verified-site ]
  # A red purge skips verification, so its generation has no verified marker.
  [ ! -e "$WWW/.site.deploy-generations/$unverified/verified" ]

  printf next-site > "$WORK/index.html"
  install_step
  [ "$status" -eq 0 ]
  read_attempt
  # Stress the pruner before the new run verifies. The current predecessor
  # alone would not protect the earlier verified archive with retention one.
  run env WEBROOT_PARENT="$WWW" RETAIN_GENERATIONS=1 PRESERVE_GENERATION="$predecessor" \
    bash "$BATS_TEST_DIRNAME/../scripts/prune-webroot-generations.sh" site
  [ "$status" -eq 0 ]
  [ "$(cat "$protected/index.html")" = verified-site ]
  [ "$(cat "$predecessor/index.html")" = purge-failed-site ]

  verify_attempt "$generation-$beacon"
  [ "$status" -eq 0 ]
  [ -d "$WWW/.site.deploy-generations/$generation/verified" ]
  run env WEBROOT_PARENT="$WWW" PRESERVE_GENERATION="$predecessor" \
    bash "$BATS_TEST_DIRNAME/../scripts/prune-webroot-generations.sh" site
  [ "$status" -eq 0 ]
  [ "$(cat "$protected/index.html")" = verified-site ]
}

@test "a stale public body restores the predecessor without creating a verified marker" {
  install_step
  [ "$status" -eq 0 ]
  read_attempt
  stub_public_readback
  verify_attempt older-public-response
  [ "$status" -eq 1 ]
  [ ! -e "$WWW/.site.deploy-generations/$generation/verified" ]
  [ "$(cat "$WWW/site/index.html")" = old-site ]
}

@test "public revision must be the exact full SHA with HTTP 200 before recording verification" {
  stub_public_readback
  for case_name in stale extra-bytes no-newline http-redirect; do
    install_step
    [ "$status" -eq 0 ]
    read_attempt
    case "$case_name" in
      stale) verify_attempt "$generation-$beacon" 200 "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"$'\n' ;;
      extra-bytes) verify_attempt "$generation-$beacon" 200 "$RELEASE_SHA"$'\n\n' ;;
      no-newline) verify_attempt "$generation-$beacon" 200 "$RELEASE_SHA" ;;
      http-redirect) verify_attempt "$generation-$beacon" 200 "$RELEASE_SHA"$'\n' 302 ;;
    esac
    [ "$status" -eq 1 ]
    [[ "$output" == *"Public SOURCE_COMMIT did not match"* ]]
    [ ! -e "$WWW/.site.deploy-generations/$generation/verified" ]
    [ "$(cat "$WWW/site/index.html")" = old-site ]
    [ "$(cat "$WWW/site.broken.${predecessor##*.}/index.html")" = new-site ]
  done
}

install_without_predecessor() {
  rm -- "$WWW/site/index.html"
  rmdir -- "$WWW/site"
  install_step
  [ "$status" -eq 0 ] || return 1
  read_attempt
  [ -z "$predecessor" ] && [ -f "$WWW/site/index.html" ]
}

assert_first_generation_quarantined() {
  [ "$status" -eq 1 ] &&
    [ ! -e "$WWW/site" ] &&
    [ "$(cat "$WWW/site.broken.g$generation/index.html")" = new-site ] &&
    [ ! -e "$WWW/.site.deploy-generations/$generation/verified" ]
}

@test "failed origin health restores absence on a first install" {
  install_without_predecessor
  extract_health_step
  printf '#!/bin/bash\nprintf 503\n' > "$BATS_TEST_TMPDIR/bin/curl"
  chmod +x "$BATS_TEST_TMPDIR/bin/curl"
  run_health_step 503
  assert_first_generation_quarantined
}

@test "a stale public revision restores absence on a first install" {
  install_without_predecessor
  stub_public_readback
  verify_attempt "$generation-$beacon" 200 "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"$'\n'
  assert_first_generation_quarantined
}

@test "purge API failure keeps a healthy first installation live" {
  install_without_predecessor
  stub_public_readback
  run env DOMAIN=example.com CLOUDFLARE_ZONE_ID=0123456789abcdef0123456789abcdef \
    PATH="$BATS_TEST_TMPDIR/bin:$PATH" bash "$BATS_TEST_DIRNAME/../scripts/cloudflare-cache.sh" purge \
    <<<'"synthetic-purge-failure"'
  [ "$status" -eq 1 ]
  [[ "$output" == *"purge did not report success"* ]]
  [ "$(cat "$WWW/site/index.html")" = new-site ]
  [ ! -e "$WWW/site.broken.g$generation" ]
  [ ! -e "$WWW/.site.deploy-generations/$generation/verified" ]
}


@test "four releases preserve both unresolved predecessors after two purge failures" {
  stub_public_readback
  printf first-verified > "$WORK/index.html"
  install_step
  [ "$status" -eq 0 ]
  read_attempt
  verify_attempt "$generation-$beacon"
  [ "$status" -eq 0 ]

  for version in 2 3; do
    printf -v RELEASE_SHA '%040d' "$version"
    printf 'release-%s' "$version" > "$WORK/index.html"
    install_step
    [ "$status" -eq 0 ]
    read_attempt
    if [[ "$version" == 2 ]]; then
      original="$predecessor"
      unresolved="$generation"
    else
      second="$predecessor"
    fi
    run env DOMAIN=example.com CLOUDFLARE_ZONE_ID=0123456789abcdef0123456789abcdef \
      PATH="$BATS_TEST_TMPDIR/bin:$PATH" bash "$BATS_TEST_DIRNAME/../scripts/cloudflare-cache.sh" purge \
      <<<'"synthetic-purge-failure"'
    [ "$status" -eq 1 ]
    [[ "$output" == *"purge did not report success"* ]]
    [ ! -e "$WWW/.site.deploy-generations/$generation/verified" ]
  done
  [ "$(cat "$original/index.html")" = first-verified ]

  printf -v RELEASE_SHA '%040d' 4
  printf fourth-verified > "$WORK/index.html"
  install_step
  [ "$status" -eq 0 ]
  read_attempt
  verify_attempt "$generation-$beacon"
  [ "$status" -eq 0 ]
  [ ! -e "$WWW/.site.deploy-generations/$unresolved/verified" ]
  run env WEBROOT_PARENT="$WWW" PRESERVE_GENERATION="$predecessor" \
    bash "$BATS_TEST_DIRNAME/../scripts/prune-webroot-generations.sh" site
  [ "$status" -eq 0 ]
  [ "$(cat "$WWW/site/index.html")" = fourth-verified ]
  [ "$(cat "$original/index.html")" = first-verified ]
  [ "$(cat "$second/index.html")" = release-2 ]
}


@test "missing local attempt marker still restores the owned predecessor" {
  stub_public_readback
  install_step
  [ "$status" -eq 0 ]
  read_attempt
  rm -- "$WWW/site/.well-known/shared-deploy-$generation-$beacon.txt"
  verify_attempt "$generation-$beacon"
  [ "$status" -eq 1 ]
  [ "$(cat "$WWW/site/index.html")" = old-site ]
  [[ "$output" == *"Restored legacy origin responded successfully"* ]]
}

@test "a superseded verifier cannot roll back a different live directory" {
  stub_public_readback
  install_step
  [ "$status" -eq 0 ]
  read_attempt
  mv "$WWW/site" "$WWW/replaced"
  mkdir -p "$WWW/site/.well-known"
  cp "$WWW/replaced/.well-known/shared-deploy-$generation-$beacon.txt" "$WWW/site/.well-known/"
  printf newer > "$WWW/site/index.html"
  verify_attempt "$generation-$beacon"
  [ "$status" -eq 2 ]
  [ "$(cat "$WWW/site/index.html")" = newer ]
}

@test "rollback reads the restored origin's recorded SHA and refuses a mismatch" {
  stub_public_readback
  previous="$RELEASE_SHA"
  install_step
  [ "$status" -eq 0 ]
  read_attempt
  verify_attempt "$generation-$beacon"
  [ "$status" -eq 0 ]

  for restored in "$previous" bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb; do
    RELEASE_SHA=cccccccccccccccccccccccccccccccccccccccc
    install_step
    [ "$status" -eq 0 ]
    read_attempt
    export RESTORED_SHA="$restored"
    verify_attempt "$generation-$beacon" 200 "$previous"$'\n'
    [ "$status" -eq 1 ]
    if [[ "$restored" == "$previous" ]]; then
      [[ "$output" == *"Restored origin SHA verified: $previous"* ]]
    else
      [[ "$output" == *"Restored origin did not serve its recorded source revision"* ]]
    fi
    [ "$(cat "$WWW/site/SOURCE_COMMIT")" = "$previous" ]
  done
}

@test "a public beacon with extra binary bytes rolls back" {
  stub_public_readback
  install_step
  [ "$status" -eq 0 ]
  read_attempt
  export PUBLIC_NUL=true
  verify_attempt "$generation-$beacon"
  [ "$status" -eq 1 ]
  [ "$(cat "$WWW/site/index.html")" = old-site ]
}


@test "rollback never accepts a health flag as a recorded source revision" {
  stub_public_readback
  install_step
  [ "$status" -eq 0 ]
  read_attempt
  record="$WWW/.site.deploy-generations/$generation/source-sha"
  printf '%s\n' --health > "$record"

  RELEASE_SHA=cccccccccccccccccccccccccccccccccccccccc
  install_step
  [ "$status" -eq 0 ]
  read_attempt
  verify_attempt stale-beacon
  [ "$status" -eq 1 ]
  [[ "$output" == *"Restored origin did not serve its recorded source revision"* ]]
  [[ "$output" != *"Restored origin SHA verified"* ]]
}

@test "actual late freshness guard uses the GitHub response before changing live" {
  cp "$BATS_TEST_DIRNAME/../scripts/check-site-main.sh" "$WORK/.shared-workflows/scripts/"
  cat > "$BATS_TEST_TMPDIR/bin/curl" <<'STUB'
#!/bin/bash
set -euo pipefail
[[ ! -v CALLER_MAIN_TOKEN_JSON && ! -v caller_main_token_json && "$*" != *synthetic_install_token* ]]
[[ "${*: -1}" == https://api.github.com/repos/example/site/git/ref/heads/main ]]
IFS= read -r authorization
[[ "$authorization" == 'header = "Authorization: Bearer synthetic_install_token"' ]]
while [[ "$1" != -o ]]; do shift; done
printf '%s' "$LIVE_MAIN_BODY" > "$2"
printf '200'
STUB
  chmod +x "$BATS_TEST_TMPDIR/bin/curl"
  export CALLER_SHA=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
  export LIVE_MAIN_BODY='{"ref":"refs/heads/main","object":{"type":"commit","sha":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}}'
  install_step
  [ "$status" -eq 0 ]
  grep -Fx 'installed=true' "$BATS_TEST_TMPDIR/install-output"

  printf newer > "$WORK/index.html"
  export LIVE_MAIN_BODY='{"ref":"refs/heads/main","object":{"type":"commit","sha":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"}}'
  install_step
  [ "$status" -eq 0 ]
  [ ! -s "$BATS_TEST_TMPDIR/install-output" ]
  [ "$(cat "$WWW/site/index.html")" = new-site ]
  CALLER_EVENT=workflow_dispatch install_step
  [ "$status" -eq 1 ]
  [[ "$output" == *"Refusing a stale deployment request"* ]]
  export LIVE_MAIN_BODY='{"ref":'
  install_step
  [ "$status" -eq 1 ]
  [[ "$output" == *"invalid caller main ref"* ]]
  [ "$(cat "$WWW/site/index.html")" = new-site ]
}


@test "a failed predecessor rename puts the original directory back while rollback stays red" {
  stub_public_readback
  install_step
  [ "$status" -eq 0 ]
  read_attempt
  export REAL_MV="$(command -v mv)" BLOCKED_PREDECESSOR="$predecessor"
  cat > "$BATS_TEST_TMPDIR/bin/mv" <<'STUB'
#!/bin/bash
[[ "$3" != "$BLOCKED_PREDECESSOR" ]] || exit 42
exec "$REAL_MV" "$@"
STUB
  chmod +x "$BATS_TEST_TMPDIR/bin/mv"
  verify_attempt stale-beacon
  [ "$status" -eq 1 ]
  [[ "$output" == *"Could not restore the predecessor archive"* ]]
  [[ "$output" != *"Restored origin SHA verified"* ]]
  [ "$(cat "$WWW/site/index.html")" = new-site ]
  [ "$(cat "$predecessor/index.html")" = old-site ]
  [ ! -e "$WWW/site.broken.g$generation" ]
  [ ! -e "$WWW/.site.deploy-generations/$generation/verified" ]
}
