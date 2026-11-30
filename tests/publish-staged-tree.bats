#!/usr/bin/env bats
# The tree that becomes live is the staged tree. These tests run the workflow's own install step, with /var/www
# replaced by a temporary directory, and plant entries between the copy and the promotion.

setup() {
  WORKFLOW="$BATS_TEST_DIRNAME/../.github/workflows/deploy-static-site.yml"
  STEP="$BATS_TEST_TMPDIR/install-step.sh"
  AUTH_STEP="$BATS_TEST_TMPDIR/authorize.sh"
  SHA=0123456789abcdef0123456789abcdef01234567
  OTHER_SHA=abcdef012345abcdef012345abcdef012345abcd
  WWW="$BATS_TEST_TMPDIR/www"
  WORK="$BATS_TEST_TMPDIR/checkout"
  mkdir -p "$WWW/site" "$WORK/.shared-workflows/scripts" "$BATS_TEST_TMPDIR/bin"
  cp "$BATS_TEST_DIRNAME/../scripts/"{sync-publish-tree,webroot-generation,check-site-main}.sh "$WORK/.shared-workflows/scripts/"
  printf old-site > "$WWW/site/index.html"
  printf new-site > "$WORK/index.html"
  chmod 755 "$WORK"
  workflow_step 'Atomic install' | sed "s#\"/var/www/#\"$WWW/#" > "$STEP"
  workflow_step 'Check live main before deployment authorization' > "$AUTH_STEP"
  grep -qF "dst=\"$WWW/\${WEBROOT}\"" "$STEP"
  stub_readbacks
}

workflow_step() {
  awk -v step="$1" '
    index($0, "      - name: " step) == 1 { in_step = 1; next }
    in_step && /^        run: \|$/ { in_run = 1; next }
    in_run && /^      - name:/ { exit }
    in_run { sub(/^          /, ""); print }
  ' "$WORKFLOW"
}

teardown() {
  chmod -R u+rwX "$BATS_TEST_TMPDIR" 2>/dev/null || true
}

run_workflow_step() {
  local file="$1"
  : > "$BATS_TEST_TMPDIR/install-output"
  run env WEBROOT=site PUBLISH_DIR=. GITHUB_SHA="$SHA" GITHUB_REPOSITORY=sample-org/sample-site \
    GITHUB_EVENT_NAME="${EVENT:-push}" GITHUB_REF="${REF:-refs/heads/main}" \
    GH_DEPLOY_TOKEN=synthetic-github-bearer main_token=synthetic-ambient \
    EXPECTED_MAIN="${LIVE_MAIN:-$SHA}" GITHUB_SCENARIO="${GITHUB_SCENARIO:-ok}" \
    STUB_LOG="$BATS_TEST_TMPDIR/stub.log" GITHUB_OUTPUT="$BATS_TEST_TMPDIR/install-output" \
    PATH="$BATS_TEST_TMPDIR/bin:$PATH" bash -c 'cd "$1" && bash -a "$2"' _ "$WORK" "$file"
}

install_step() {
  run_workflow_step "$STEP"
}

# after_copy SHELL-LINE: a stand-in rsync that copies for real and then runs the line with $staging set.
after_copy() {
  local real
  real="$(command -v rsync)"
  printf '#!/usr/bin/env bash\n"%s" "$@" || exit $?\nstaging="${@: -1}"\n%s\n' "$real" "$1" > "$BATS_TEST_TMPDIR/bin/rsync"
  chmod +x "$BATS_TEST_TMPDIR/bin/rsync"
}

live_site_untouched() {
  [ "$status" -ne 0 ] \
    && [ "$(cat "$WWW/site/index.html")" = old-site ] \
    && [ "$(find "$WWW" -mindepth 1 -maxdepth 1 | wc -l)" -eq 1 ]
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
  : > "$BATS_TEST_TMPDIR/install-output"
  install_step
  [ "$status" -eq 0 ]
  IFS= read -r second < "$BATS_TEST_TMPDIR/install-output"
  second="${second#predecessor=}"
  [ "$first" != "$second" ] &&
    [ "$(cat "$first/index.html")" = old-site ] &&
    [ "$(cat "$second/index.html")" = new-site ]
}

read_attempt() {
  predecessor="$(sed -n 's/^predecessor=//p' "$BATS_TEST_TMPDIR/install-output")"
  generation="$(sed -n 's/^generation=//p' "$BATS_TEST_TMPDIR/install-output")"
  beacon="$(sed -n 's/^beacon=//p' "$BATS_TEST_TMPDIR/install-output")"
}

stub_readbacks() {
  cat > "$BATS_TEST_TMPDIR/bin/curl" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
if [[ "$*" == *"/purge_cache"* ]]; then
  IFS= read -r config
  [[ "$config" == 'header = "Authorization: Bearer synthetic-purge-failure"' ]]
  printf '{"success":false}\n200'
  exit 0
fi
url="${*: -1}"
case "$url" in
  https://api.github.com/repos/sample-org/sample-site/git/ref/heads/main)
    [[ -z "${GH_DEPLOY_TOKEN+x}${main_token+x}" && "$*" != *synthetic-github-bearer* ]]
    [[ "$1" == --disable && "$2 $3" == '--config -' && "$*" == *--no-location* ]]
    IFS= read -r config
    [[ "$config" == 'header = "Authorization: Bearer synthetic-github-bearer"' ]]
    echo main >> "$STUB_LOG"
    case "$GITHUB_SCENARIO" in
      ok) printf '{"ref":"refs/heads/main","object":{"type":"commit","sha":"%s"}}\n200' "$EXPECTED_MAIN" ;;
      malformed) printf '{"ref":"refs/heads/main","object":{"type":"commit","sha":"short"}}\n200' ;;
      redirect) printf '\n302' ;;
      denied) exit 22 ;;
    esac
    ;;
  *)
    [[ "$1" == --disable && "$2" == --no-location ]]
    if [[ "$*" == *--resolve* ]]; then
      [[ "$*" == *"--noproxy *"* && "$*" == *127.0.0.1* ]]
      [[ "$url" == http://example.com/* || "$url" == https://example.com/* ]]
      printf 'origin %s\n' "$url" >> "$STUB_LOG"
      case "$url" in
        */.well-known/shared-deploy-"$EXPECTED".txt)
          printf '%s\n%s' "$ORIGIN_BODY" "$ORIGIN_STATUS"
          ;;
        */.well-known/*)
          if [[ -n "${RESTORED_BODY:-}" ]]; then
            printf '%s\n200' "$RESTORED_BODY"
          else
            printf '%s\n200' "$(cat -- "$FIXTURE_WEBROOT/.well-known/${url##*/}")"
          fi
          ;;
        *)
          case "${HEALTH_MODE:-ok}" in
            ok) printf '200\n' ;;
            cross-origin) printf '302\nhttps://other.example/' ;;
            same-origin)
              if [[ "$url" == http://example.com/ ]]; then
                printf '302\nhttps://example.com/en/'
              else
                printf '200\n'
              fi
              ;;
          esac
          ;;
      esac
    else
      [[ "$*" != *--insecure* && "$3 $4" == "--proto =https" ]]
      [[ "$url" == "https://example.com/.well-known/shared-deploy-$EXPECTED.txt" ]]
      echo public >> "$STUB_LOG"
      if [[ "${PUBLIC_NUL:-false}" == true ]]; then printf '\0'; fi
      printf '%s\n%s' "$PUBLIC_BODY" "$PUBLIC_STATUS"
    fi
    ;;
esac
STUB
  chmod +x "$BATS_TEST_TMPDIR/bin/curl"
}

verify_attempt() {
  run env WEBROOT_PARENT="$WWW" PATH="$BATS_TEST_TMPDIR/bin:$PATH" \
    EXPECTED="$generation-$beacon" PUBLIC_BODY="$1" PUBLIC_STATUS="${2:-200}" PUBLIC_NUL="${PUBLIC_NUL:-false}" \
    ORIGIN_BODY="${ORIGIN_BODY-$SHA}" ORIGIN_STATUS="${ORIGIN_STATUS:-200}" \
    FIXTURE_WEBROOT="$WWW/site" RESTORED_BODY="${RESTORED_BODY:-}" HEALTH_MODE="${HEALTH_MODE:-ok}" \
    STUB_LOG="$BATS_TEST_TMPDIR/stub.log" \
    bash "$BATS_TEST_DIRNAME/../scripts/verify-webroot-generation.sh" "${OPERATION:-public}" example.com http site \
      "$generation" "$beacon" "$SHA" "$predecessor"
}

@test "preflight succeeds for current main and skips stale pushes" {
  run_workflow_step "$AUTH_STEP"
  [ "$status" -eq 0 ]
  [ "$(cat "$BATS_TEST_TMPDIR/install-output")" = proceed=true ]
  LIVE_MAIN="$OTHER_SHA" run_workflow_step "$AUTH_STEP"
  [ "$status" -eq 0 ]
  [ "$(cat "$BATS_TEST_TMPDIR/install-output")" = proceed=false ]
}

@test "cutover rechecks live main and skips a push superseded after preflight" {
  run_workflow_step "$AUTH_STEP"
  [ "$status" -eq 0 ]
  [ "$(cat "$BATS_TEST_TMPDIR/install-output")" = proceed=true ]
  LIVE_MAIN="$OTHER_SHA" install_step
  [ "$status" -eq 0 ]
  [ "$(cat "$WWW/site/index.html")" = old-site ]
  [ ! -s "$BATS_TEST_TMPDIR/install-output" ]
  [ "$(grep -cFx main "$BATS_TEST_TMPDIR/stub.log")" -eq 2 ]
}

@test "stale manual dispatch and GitHub API errors fail closed at both guards" {
  for step in "$AUTH_STEP" "$STEP"; do
    EVENT=workflow_dispatch LIVE_MAIN="$OTHER_SHA" run_workflow_step "$step"
    [ "$status" -ne 0 ]
    EVENT=workflow_dispatch REF=refs/heads/stale run_workflow_step "$step"
    [ "$status" -ne 0 ]
    for scenario in malformed redirect denied; do
      GITHUB_SCENARIO="$scenario" run_workflow_step "$step"
      [ "$status" -ne 0 ]
      [[ "$output" == *"Could not verify the live main tip"* ]]
    done
    [ "$(cat "$WWW/site/index.html")" = old-site ]
    [ ! -s "$BATS_TEST_TMPDIR/install-output" ]
  done
}

@test "origin verifies the full SHA over direct loopback" {
  install_step
  [ "$status" -eq 0 ]
  read_attempt
  OPERATION=origin verify_attempt "$SHA"
  [ "$status" -eq 0 ]
  [[ "$output" == *"Origin deployment SHA verified: $SHA"* ]]
}

@test "origin health follows bounded same-domain language and HTTPS redirects" {
  install_step
  [ "$status" -eq 0 ]
  read_attempt
  OPERATION=origin HEALTH_MODE=same-origin verify_attempt "$SHA"
  [ "$status" -eq 0 ]
  grep -Fx 'origin https://example.com/en/' "$BATS_TEST_TMPDIR/stub.log"
}

@test "wrong full origin SHA restores precisely the archive and verifies the legacy origin" {
  install_step
  [ "$status" -eq 0 ]
  read_attempt
  mkdir "$WWW/site.old.unrelated"
  printf unrelated > "$WWW/site.old.unrelated/index.html"
  OPERATION=origin ORIGIN_BODY="$OTHER_SHA" verify_attempt "$SHA"
  [ "$status" -eq 1 ]
  [[ "$output" == *"Restored legacy origin responded successfully"* ]]
  [ "$(cat "$WWW/site/index.html")" = old-site ]
  [ "$(cat "$WWW/site.old.unrelated/index.html")" = unrelated ]
  [ "$(cat "$WWW/site.broken.${predecessor##*.}/index.html")" = new-site ]
}

@test "a cross-origin origin-health redirect is refused without a follow-up" {
  install_step
  [ "$status" -eq 0 ]
  read_attempt
  OPERATION=origin HEALTH_MODE=cross-origin verify_attempt "$SHA"
  [ "$status" -eq 1 ]
  [ "$(cat "$WWW/site/index.html")" = old-site ]
  ! grep -q other.example "$BATS_TEST_TMPDIR/stub.log"
}

@test "public SHA mismatch restores and reads the predecessor's recorded full SHA" {
  install_step
  [ "$status" -eq 0 ]
  read_attempt
  verify_attempt "$SHA"
  [ "$status" -eq 0 ]
  previous_sha="$SHA"
  SHA="$OTHER_SHA"
  install_step
  [ "$status" -eq 0 ]
  read_attempt
  verify_attempt "$previous_sha"
  [ "$status" -eq 1 ]
  [[ "$output" == *"Restored origin SHA verified: $previous_sha"* ]]
  [ ! -e "$WWW/.site.deploy-generations/$generation/verified" ]
}

@test "rollback cannot report success when the restored origin serves the wrong SHA" {
  install_step
  [ "$status" -eq 0 ]
  read_attempt
  printf second-site > "$WORK/index.html"
  previous_sha="$SHA"
  SHA="$OTHER_SHA"
  install_step
  [ "$status" -eq 0 ]
  read_attempt
  RESTORED_BODY="$SHA" verify_attempt "$previous_sha"
  [ "$status" -eq 1 ]
  [[ "$output" == *"Origin rollback could not be verified"* ]]
  [[ "$output" != *"Restored origin SHA verified"* ]]
  [ "$(cat "$WWW/site/index.html")" = new-site ]
}

@test "a missing candidate marker still permits a rollback of the exact installed inode" {
  install_step
  [ "$status" -eq 0 ]
  read_attempt
  rm -- "$WWW/site/.well-known/shared-deploy-$generation-$beacon.txt"
  OPERATION=origin verify_attempt "$SHA"
  [ "$status" -eq 1 ]
  [ "$(cat "$WWW/site/index.html")" = old-site ]
}

@test "a later prune preserves the last verified origin across a failed purge" {
  printf verified-site > "$WORK/index.html"
  install_step
  [ "$status" -eq 0 ]
  read_attempt
  verified="$generation"
  verify_attempt "$SHA"
  [ "$status" -eq 0 ]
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

  verify_attempt "$SHA"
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
  verify_attempt older-public-response
  [ "$status" -eq 1 ]
  [ ! -e "$WWW/.site.deploy-generations/$generation/verified" ]
  [ "$(cat "$WWW/site/index.html")" = old-site ]
}

@test "public readback rejects extra binary bytes even when the text SHA matches" {
  install_step
  [ "$status" -eq 0 ]
  read_attempt
  PUBLIC_NUL=true verify_attempt "$SHA"
  [ "$status" -eq 1 ]
  [ ! -e "$WWW/.site.deploy-generations/$generation/verified" ]
  [ "$(cat "$WWW/site/index.html")" = old-site ]
}
