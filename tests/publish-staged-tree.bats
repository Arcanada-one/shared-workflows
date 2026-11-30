#!/usr/bin/env bats
# The tree that becomes live is the staged tree. These tests run the workflow's own install step, with /var/www
# replaced by a temporary directory, and plant entries between the copy and the promotion.

setup() {
  WORKFLOW="$BATS_TEST_DIRNAME/../.github/workflows/deploy-static-site.yml"
  STEP="$BATS_TEST_TMPDIR/install-step.sh"
  WWW="$BATS_TEST_TMPDIR/www"
  WORK="$BATS_TEST_TMPDIR/checkout"
  mkdir -p "$WWW/site" "$WORK/.shared-workflows/scripts" "$BATS_TEST_TMPDIR/bin"
  cp "$BATS_TEST_DIRNAME/../scripts/sync-publish-tree.sh" "$WORK/.shared-workflows/scripts/"
  cp "$BATS_TEST_DIRNAME/../scripts/verify-site-origin-sha.sh" "$WORK/.shared-workflows/scripts/"
  cat > "$WORK/.shared-workflows/scripts/check-site-main.sh" <<'STUB'
printf '%s\n' "${FRESHNESS_RESULT:-true}"
exit "${FRESHNESS_EXIT:-0}"
STUB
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
  run env WEBROOT=site PUBLISH_DIR=. GITHUB_SHA=0123456789abcdef GITHUB_OUTPUT="$BATS_TEST_TMPDIR/install-output" PATH="$BATS_TEST_TMPDIR/bin:$PATH" \
    bash -c 'cd "$1" && bash "$2"' _ "$WORK" "$STEP"
}

@test "a push that becomes stale during staging leaves live and removes its staging tree" {
  export FRESHNESS_RESULT=false
  install_step
  [ "$status" -eq 0 ] &&
    [ "$(cat "$WWW/site/index.html")" = old-site ] &&
    [ ! -e "$BATS_TEST_TMPDIR/install-output" ] &&
    [ "$(find "$WWW" -mindepth 1 -maxdepth 1 | wc -l)" -eq 1 ]
}

@test "failed freshness check during staging leaves the live tree untouched" {
  export FRESHNESS_EXIT=1
  install_step
  live_site_untouched && [ ! -e "$BATS_TEST_TMPDIR/install-output" ]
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

@test "failed origin health or wrong full revision restores the exact predecessor" {
  install_step
  [ "$status" -eq 0 ]
  IFS= read -r predecessor < "$BATS_TEST_TMPDIR/install-output"
  predecessor="${predecessor#predecessor=}"
  mkdir "$WWW/site.old.unrelated"
  printf unrelated > "$WWW/site.old.unrelated/index.html"
  awk '
    /^      - name: Health check with rollback/ { in_step = 1; next }
    in_step && /^        run: \|$/ { in_run = 1; next }
    in_run && /^      - name:/ { exit }
    in_run { sub(/^          /, ""); print }
  ' "$WORKFLOW" | sed "s#\"/var/www/#\"$WWW/#" > "$BATS_TEST_TMPDIR/health.sh"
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
    run env WEBROOT=site DOMAIN=example.com SCHEME=http PREDECESSOR="$predecessor" \
      RELEASE_SHA=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa ROOT_STATUS="$root_status" \
      PATH="$BATS_TEST_TMPDIR/bin:$PATH" bash -c 'cd "$1" && bash "$2"' _ "$WORK" "$BATS_TEST_TMPDIR/health.sh"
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
