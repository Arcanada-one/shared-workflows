#!/usr/bin/env bats

setup() {
  SYNC_SCRIPT="$BATS_TEST_DIRNAME/../scripts/sync-publish-tree.sh"
  PRUNE_SCRIPT="$BATS_TEST_DIRNAME/../scripts/prune-webroot-generations.sh"
  mkdir -p "$BATS_TEST_TMPDIR/source/dist" \
    "$BATS_TEST_TMPDIR/source/nested/node_modules/pkg" \
    "$BATS_TEST_TMPDIR/source/.shared-workflows/scripts" \
    "$BATS_TEST_TMPDIR/source/.cache" \
    "$BATS_TEST_TMPDIR/source/.venv" \
    "$BATS_TEST_TMPDIR/source/.git"
  printf site > "$BATS_TEST_TMPDIR/source/index.php"
  printf bundle > "$BATS_TEST_TMPDIR/source/dist/app.js"
  printf dep > "$BATS_TEST_TMPDIR/source/nested/node_modules/pkg/index.js"
  printf helper > "$BATS_TEST_TMPDIR/source/.shared-workflows/scripts/helper.sh"
  printf cache > "$BATS_TEST_TMPDIR/source/.cache/value"
  printf venv > "$BATS_TEST_TMPDIR/source/.venv/value"
  printf ref > "$BATS_TEST_TMPDIR/source/.git/HEAD"
}

teardown() {
  if [ -n "${PHP_SERVER_PID:-}" ]; then
    kill "$PHP_SERVER_PID" 2>/dev/null || true
  fi
}

extract_curl_step() {
  local workflow="$BATS_TEST_DIRNAME/../.github/workflows/deploy-static-site.yml"
  awk -v step="$1" -v key="$3" '
    index($0, "      - name: " step) == 1 { in_step = 1; next }
    in_step && /^        run: \|$/ { in_run = 1; next }
    in_step && !in_run && $0 ~ ("^          " key ":") {
      if ($0 ~ ("secrets\\." key)) bound_token = 1
    }
    in_run && /^      - name:/ { exit }
    in_run { sub(/^          /, ""); print }
    END { if (!in_run || !bound_token) exit 1 }
  ' "$workflow" > "$2"
}

setup_curl_fixture() {
  CURL_BIN="$BATS_TEST_TMPDIR/bin"
  CURL_LOG="$BATS_TEST_TMPDIR/curl.log"
  CURL_CAPTURE="$BATS_TEST_TMPDIR/curl-entry.log"
  CHILD_CAPTURE="$BATS_TEST_TMPDIR/credential-child.log"
  REAL_JQ="$(command -v jq)"
  mkdir -p "$CURL_BIN"

  cat > "$CURL_BIN/jq" <<'STUB'
#!/bin/bash
set -euo pipefail
while IFS= read -r -d '' entry; do
  case "$entry" in
    CF_API_TOKEN=*|OPSBOT_KEY=*|OPSBOT_URL=*|cf_token=*|cf_token_json=*|opsbot_key=*|opsbot_url=*|*synthetic-ambient-key*|*synthetic-opsbot-key*|*synthetic-test-token*|*https://example.com/events*)
      echo 'credential inherited by a child' >&2
      exit 65 ;;
  esac
done </proc/self/environ
[[ "$*" != *synthetic-opsbot-key* && "$*" != *synthetic-test-token* && "$*" != *https://example.com/events* ]]
tool="${0##*/}"
printf '%s child environment clean\n' "$tool" >> "$CHILD_CAPTURE"
if [[ "$tool" == bash ]]; then
  exec /bin/bash "$@"
fi
exec "$REAL_JQ" "$@"
STUB
  chmod +x "$CURL_BIN/jq"
  cp "$CURL_BIN/jq" "$CURL_BIN/bash"

  cat > "$CURL_BIN/curl" <<'EOF'
#!/bin/bash
set -euo pipefail
{
  printf '%s\n' 'curl entry'
  printf 'argv %s\n' "$@"
  env | sed 's/^/env /'
} >> "$CURL_CAPTURE"
token=synthetic-test-token
if [[ "$CURL_SCENARIO" == opsbot-* ]]; then
  token=synthetic-opsbot-key
fi
if [[ ${CF_API_TOKEN+x} || ${OPSBOT_KEY+x} || ${cf_token+x} || ${opsbot_key+x} ||
      "$*" == *"$token"* || "$1 $2 $3" != "--disable --config -" || "$*" != *"--max-redirs 0"* || "$*" == *" -L "* || "$*" == *" --location "* ]] ||
   ! IFS= read -r config ||
   [[ "$config" != "header = \"Authorization: Bearer $token\"" ]]; then
  printf '%s\n' "unexpected credential transport" >> "$CURL_LOG"
  exit 65
fi
if [[ "$CURL_SCENARIO" == opsbot-* ]]; then
  [[ "$*" == *"-X POST"* && "$*" != *"https://example.com/events"* &&
     "$*" == *'"body":"deploy example.com failed (run 12345)"'* ]]
  IFS= read -r config
  [[ "$config" == 'url = "https://example.com/events"' ]]
  printf '%s\n' notify >> "$CURL_LOG"
  if [[ "$CURL_SCENARIO" == opsbot-error ]]; then
    exit 22
  fi
  if [[ "$CURL_SCENARIO" == opsbot-redirect ]]; then
    printf 302
    exit 0
  fi
  printf 204
  exit 0
fi
if [[ "$*" == *"/purge_cache"* ]]; then
  [[ "$*" == *"zones/0123456789abcdef0123456789abcdef/purge_cache"* ]]
  printf '%s\n' purge >> "$CURL_LOG"
  case "$CURL_SCENARIO" in
    purge-http-error)
      if [[ "$*" == *"-fsS"* ]]; then
        echo 'curl: (22) The requested URL returned error: 500' >&2
        exit 22
      fi
      printf '%s\n' '{"success":false,"errors":[{"message":"SENSITIVE_PURGE_HTTP_BODY"}]}'
      ;;
    purge-api-error)
      printf '%s\n' '{"success":false,"errors":[{"message":"SENSITIVE_PURGE_API_BODY","success":true}]}'
      ;;
    purge-redirect|noncompact-success)
      printf '%s\n' '{"success" : true}'
      ;;
    *)
      echo "unexpected purge scenario: $CURL_SCENARIO" >&2
      exit 64
      ;;
  esac
  if [[ "$CURL_SCENARIO" == purge-redirect ]]; then
    printf '\n302'
  else
    printf '\n200'
  fi
  exit 0
fi

[[ "$*" == *"--get --data-urlencode name=example.com https://api.cloudflare.com/client/v4/zones"* ]]
printf '%s\n' lookup >> "$CURL_LOG"
case "$CURL_SCENARIO" in
  empty-zone)
    printf '%s\n' '{"success":true,"result":[]}'
    ;;
  multiple-zones)
    printf '%s\n' '{"success":true,"result":[{"name":"example.com","id":"0123456789abcdef0123456789abcdef"},{"id":"fedcba9876543210fedcba9876543210"}]}'
    ;;
  malformed-zone)
    printf '%s\n' '{"success":true,"result":['
    ;;
  wrong-zone-name)
    printf '%s\n' '{"success":true,"result":[{"name":"other.example","id":"0123456789abcdef0123456789abcdef"}]}'
    ;;
  missing-zone-name)
    printf '%s\n' '{"success":true,"result":[{"id":"0123456789abcdef0123456789abcdef"}]}'
    ;;
  wrong-zone-type)
    printf '%s\n' '{"success":true,"result":{"name":"example.com","id":"0123456789abcdef0123456789abcdef"}}'
    ;;
  nul-zone-id)
    printf '{"success":true,"result":[{"name":"example.com","id":"0123456789abcdef\0%s"}]}' 0123456789abcdef
    ;;
  lookup-transport-error)
    exit 28
    ;;
  auth-error)
    if [[ "$*" == *"-fsS"* ]]; then
      echo 'curl: (22) The requested URL returned error: 401' >&2
      exit 22
    fi
    printf '%s\n' '{"success":false,"errors":[{"message":"SENSITIVE_LOOKUP_HTTP_BODY"}]}'
    ;;
  api-error)
    printf '%s\n' '{"success":false,"errors":[{"code":10000,"message":"SENSITIVE_LOOKUP_API_BODY","success":true}]}'
    ;;
  purge-http-error|purge-api-error|purge-redirect|lookup-redirect)
    printf '%s\n' '{"success":true,"result":[{"name":"example.com","id":"0123456789abcdef0123456789abcdef"}]}'
    ;;
  noncompact-success)
    printf '%s\n' '{
      "success" : true,
      "result" : [
        { "name" : "EXAMPLE.COM", "id" : "0123456789abcdef0123456789abcdef" }
      ]
    }'
    ;;
  *)
    echo "unexpected curl scenario: $CURL_SCENARIO" >&2
    exit 64
    ;;
esac
if [[ "$CURL_SCENARIO" == lookup-redirect ]]; then
  printf '\n302'
else
  printf '\n200'
fi
EOF
  chmod +x "$CURL_BIN/curl"
}

setup_cloudflare_fixture() {
  CF_WORK="$BATS_TEST_TMPDIR/checkout"
  mkdir -p "$CF_WORK/.shared-workflows/scripts"
  cp "$BATS_TEST_DIRNAME/../scripts/cloudflare-cache.sh" "$CF_WORK/.shared-workflows/scripts/"
  extract_curl_step "Validate Cloudflare purge inputs" "$CF_WORK/lookup.sh" CF_API_TOKEN || return 1
  extract_curl_step "Cloudflare cache purge " "$CF_WORK/purge.sh" CF_API_TOKEN || return 1
  setup_curl_fixture
}

run_cloudflare_step() {
  local token="${4-synthetic-test-token}"
  local mode="${2:-required}"
  run env -i DOMAIN=example.com CF_API_TOKEN="$token" OPSBOT_KEY=synthetic-ambient-key \
    cf_token=synthetic-ambient-key cf_token_json=synthetic-ambient-key opsbot_key=synthetic-ambient-key \
    CLOUDFLARE_PURGE_MODE="$mode" CLOUDFLARE_ZONE="${3:-auto}" \
    CURL_SCENARIO="$1" CURL_LOG="$CURL_LOG" CURL_CAPTURE="$CURL_CAPTURE" PATH="$CURL_BIN:$PATH" \
    CHILD_CAPTURE="$CHILD_CAPTURE" REAL_JQ="$REAL_JQ" \
    GITHUB_OUTPUT="$CF_WORK/lookup-output" /bin/bash -c '
      set -e
      cd "$1"
      /bin/bash -ax lookup.sh
      if [ -s "$GITHUB_OUTPUT" ]; then
        IFS= read -r line < "$GITHUB_OUTPUT"
        CLOUDFLARE_ZONE_ID="${line#zone=}" /bin/bash -ax purge.sh
      elif [ "$CLOUDFLARE_PURGE_MODE" = required ]; then
        exit 90
      fi
    ' _ "$CF_WORK"
}

assert_cloudflare_outputs_redacted() {
  [[ "$output" != *"synthetic-test-token"* ]] \
    && ! grep -qF "synthetic-test-token" "$CURL_LOG"
}

run_opsbot_step() {
  local script="$BATS_TEST_TMPDIR/opsbot.sh"
  setup_curl_fixture
  extract_curl_step "Notify Ops Bot on failure" "$script" OPSBOT_KEY || return 1
  run env -i \
    DOMAIN=example.com GITHUB_RUN_ID=12345 \
    CF_API_TOKEN=synthetic-ambient-key OPSBOT_KEY="$2" \
    cf_token=synthetic-ambient-key opsbot_key=synthetic-ambient-key opsbot_url=synthetic-ambient-key \
    OPSBOT_URL="${3-https://example.com/events}" CURL_SCENARIO="$1" \
    CURL_LOG="$CURL_LOG" CURL_CAPTURE="$CURL_CAPTURE" PATH="$CURL_BIN:$PATH" \
    CHILD_CAPTURE="$CHILD_CAPTURE" REAL_JQ="$REAL_JQ" \
    /bin/bash -ax "$script"
}

assert_curl_entry_redacted() {
  [ "$(grep -cFx 'curl entry' "$CURL_CAPTURE")" -eq "$1" ] &&
    [ "$(grep -cFx 'argv --config' "$CURL_CAPTURE")" -eq "$1" ] &&
    [ "$(grep -c '^env PATH=' "$CURL_CAPTURE")" -eq "$1" ] &&
    ! grep -Eq 'synthetic-(test-token|opsbot-key|ambient-key)|https://example.com/events|^env (CF_API_TOKEN|OPSBOT_KEY|OPSBOT_URL|cf_token|cf_token_json|opsbot_key|opsbot_url)=' "$CURL_CAPTURE"
}

@test "workflow and action run bodies contain no credential expressions" {
  repo="$BATS_TEST_DIRNAME/.."
  scan="$BATS_TEST_DIRNAME/fixtures/check-credential-expressions.py"
  run python3 "$scan" "$repo/.github"
  [ "$status" -eq 0 ]
}

@test "credential expression scan rejects inline and multiline run bodies" {
  scan="$BATS_TEST_DIRNAME/fixtures/check-credential-expressions.py"
  fixture="$BATS_TEST_TMPDIR/credential-expressions.yml"
  cat > "$fixture" <<'YAML'
steps:
  - env:
      CAP: ${{ secrets.SYNTHETIC }}
    run: printf '%s' "$CAP"
  - run: echo '${{ github.token }}'
  - run: >
      printf '%s' '${{
        env["OPSBOT_KEY"] }}'
  - run: |
      echo '${{ steps.auth.outputs.registry_token }}'
  - run: |
      echo '${{ toJSON(secrets.CF_API_TOKEN) }}'
  - run : echo '${{ github["token"] }}'
  - { run: "echo '${{ secrets.SYNTHETIC }}'", shell: bash }
  - run: echo '${{ env.CAP }}'
  - run: echo '${{ inputs.github-token }}'
YAML
  run python3 "$scan" "$fixture"
  [ "$status" -eq 1 ] &&
    [ "$(printf '%s\n' "$output" | grep -c 'credential expression inside run')" -eq 8 ]
}

@test "publish sync excludes dependencies and caches but retains build output" {
  run bash "$SYNC_SCRIPT" "$BATS_TEST_TMPDIR/source" "$BATS_TEST_TMPDIR/dest"
  [ "$status" -eq 0 ] \
    && [ -f "$BATS_TEST_TMPDIR/dest/index.php" ] \
    && [ -f "$BATS_TEST_TMPDIR/dest/dist/app.js" ] \
    && [ ! -e "$BATS_TEST_TMPDIR/dest/nested/node_modules" ] \
    && [ ! -e "$BATS_TEST_TMPDIR/dest/.cache" ] \
    && [ ! -e "$BATS_TEST_TMPDIR/dest/.venv" ] \
    && [ ! -e "$BATS_TEST_TMPDIR/dest/.shared-workflows" ] \
    && [ ! -e "$BATS_TEST_TMPDIR/dest/.git" ]
}

@test "pruning retains two newest sequenced archives and keeps legacy directories" {
  parent="$BATS_TEST_TMPDIR/www"
  mkdir -p "$parent/site" "$parent/site.old.legacy" "$parent/site.broken.old"
  for generation in 0000000000000001 0000000000000002 0000000000000003 0000000000000004; do
    mkdir -p "$parent/site.old.g$generation" "$parent/.site.deploy-generations/$generation"
  done
  mkdir -p "$parent/.site.deploy-generations/"{0000000000000001,0000000000000002,0000000000000004}/verified
  run env WEBROOT_PARENT="$parent" bash "$PRUNE_SCRIPT" site
  [ "$status" -eq 0 ] &&
    [ ! -e "$parent/site.old.g0000000000000001" ] &&
    [ ! -e "$parent/site.old.g0000000000000002" ] &&
    [ -d "$parent/site.old.g0000000000000003" ] &&
    [ -d "$parent/site.old.g0000000000000004" ] &&
    [ -d "$parent/site.old.legacy" ] &&
    [ -d "$parent/site" ] &&
    [ -d "$parent/site.broken.old" ] &&
    [ ! -e "$parent/.site.prune.lock" ]
}

@test "pruning rejects unsafe webroot names without deletion" {
  parent="$BATS_TEST_TMPDIR/www"
  mkdir -p "$parent/site.old.111"
  run env WEBROOT_PARENT="$parent" bash "$PRUNE_SCRIPT" '../site'
  [ "$status" -ne 0 ] && [ -d "$parent/site.old.111" ]
}

@test "pruning refuses symlink generations" {
  parent="$BATS_TEST_TMPDIR/www"
  mkdir -p "$parent/site" "$parent/site.old.111" "$parent/site.old.222" "$parent/outside"
  ln -s "$parent/outside" "$parent/site.old.000"
  run env WEBROOT_PARENT="$parent" bash "$PRUNE_SCRIPT" site
  [ "$status" -ne 0 ] \
    && [ -L "$parent/site.old.000" ] \
    && [ -d "$parent/outside" ]
}

@test "pruning refuses a concurrent lock holder" {
  parent="$BATS_TEST_TMPDIR/www"
  mkdir -p "$parent/site" "$parent/.site.prune.lock"
  run env WEBROOT_PARENT="$parent" bash "$PRUNE_SCRIPT" site
  [ "$status" -eq 3 ] && [ -d "$parent/site" ]
}

@test "workflow checks purge inputs before install and verifies publicly before pruning" {
  workflow="$BATS_TEST_DIRNAME/../.github/workflows/deploy-static-site.yml"
  disk_line="$(grep -n 'Check disk capacity before build' "$workflow" | cut -d: -f1)"
  freshness_line="$(grep -n 'Check caller main before deployment authorization' "$workflow" | cut -d: -f1)"
  build_line="$(grep -n 'Optional build step' "$workflow" | cut -d: -f1)"
  health_line="$(grep -n 'Health check with rollback' "$workflow" | cut -d: -f1)"
  prune_line="$(grep -n 'Prune old webroot generations' "$workflow" | cut -d: -f1)"
  preflight_line="$(grep -n 'Validate Cloudflare purge inputs' "$workflow" | cut -d: -f1)"
  install_line="$(grep -n -- '- name: Atomic install' "$workflow" | cut -d: -f1)"
  purge_line="$(grep -n -- '- name: Cloudflare cache purge' "$workflow" | cut -d: -f1)"
  public_line="$(grep -n -- '- name: Verify the public deployment generation' "$workflow" | cut -d: -f1)"
  notify_line="$(grep -n -- '- name: Notify Ops Bot on failure' "$workflow" | cut -d: -f1)"
  [ -n "$disk_line" ] \
    && [ -n "$prune_line" ] \
    && [ "$disk_line" -lt "$build_line" ] \
    && [ "$freshness_line" -lt "$disk_line" ] \
    && [ "$preflight_line" -lt "$install_line" ] \
    && [ "$install_line" -lt "$health_line" ] \
    && [ "$health_line" -lt "$purge_line" ] \
    && [ "$purge_line" -lt "$public_line" ] \
    && [ "$public_line" -lt "$prune_line" ] \
    && [ "$prune_line" -lt "$notify_line" ] \
    && grep -qF "if: steps.public_verify.outcome == 'success'" "$workflow" \
    && grep -qF 'if: failure()' "$workflow"
}

@test "public verification runs after a real purge or a configured skip" {
  python3 - "$BATS_TEST_DIRNAME/../.github/workflows/deploy-static-site.yml" <<'PYTHON'
import sys
import yaml

with open(sys.argv[1]) as source:
    steps = yaml.safe_load(source)["jobs"]["deploy"]["steps"]
by_id = {step["id"]: step for step in steps if "id" in step}
guard = " ".join(by_id["public_verify"]["if"].split())
assert guard == (
    "success() && steps.install.outputs.installed == 'true' && "
    "(steps.purge.outcome == 'success' || "
    "(inputs.cloudflare_purge != 'required' && steps.cloudflare.outcome == 'success' && "
    "steps.purge.outcome == 'skipped'))"
)
PYTHON
}

@test "generated build stamp is guarded against direct web execution" {
  publish="$BATS_TEST_TMPDIR/publish"
  mkdir -p "$publish"

  run bash -c 'cd "$1" && bash "$2" publish deadbeefdeadbeefdeadbeefdeadbeefdeadbeef' \
    _ "$BATS_TEST_TMPDIR" "$BATS_TEST_DIRNAME/../scripts/write-build-info.sh"
  [ "$status" -eq 0 ]
  [ -f "$publish/build-info.php" ]
  grep -qF "PHP_SAPI !== 'cli'" "$publish/build-info.php"
  grep -qF "http_response_code(404)" "$publish/build-info.php"
  grep -qF "build_sha" "$publish/build-info.php"
  grep -qxF "if (PHP_SAPI !== 'cli' && get_included_files()[0] === __FILE__) {" "$publish/build-info.php"
  run grep -qF "CUBRIM_ENTRY" "$publish/build-info.php"
  [ "$status" -eq 1 ]
  [ "$(cat "$publish/SOURCE_COMMIT")" = deadbeefdeadbeefdeadbeefdeadbeefdeadbeef ]
}

@test "generated build stamp serves an including page and refuses a direct web request" {
  command -v php >/dev/null 2>&1 || skip "php is not on this runner; web-SAPI behaviour not exercised here"
  command -v curl >/dev/null 2>&1 || skip "curl is not on this runner; web-SAPI behaviour not exercised here"
  sha=0123456789abcdef0123456789abcdef01234567
  site="$BATS_TEST_TMPDIR/site"
  mkdir -p "$site"
  run bash -c 'cd "$1" && bash "$2" site "$3"' \
    _ "$BATS_TEST_TMPDIR" "$BATS_TEST_DIRNAME/../scripts/write-build-info.sh" "$sha"
  [ "$status" -eq 0 ]
  # A named entry page, not index.php: php -S without a router falls back to
  # index.php, so only a route-specific marker proves which script answered.
  cat > "$site/page.php" <<'PHP'
<?php
$config = [];
require __DIR__ . '/build-info.php';
echo 'PAGE_MARKER:' . $config['build_sha'];
PHP
  port="$(python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1]); s.close()')"
  php -S "127.0.0.1:$port" -t "$site" >"$BATS_TEST_TMPDIR/php-server.log" 2>&1 &
  PHP_SERVER_PID=$!
  for _ in $(seq 1 50); do
    curl -s -o /dev/null "http://127.0.0.1:$port/" && break
    kill -0 "$PHP_SERVER_PID" 2>/dev/null || { cat "$BATS_TEST_TMPDIR/php-server.log" >&2; false; }
    sleep 0.1
  done

  page_status="$(curl -s -o "$BATS_TEST_TMPDIR/page.body" -w '%{http_code}' "http://127.0.0.1:$port/page.php")"
  direct_status="$(curl -s -o "$BATS_TEST_TMPDIR/direct.body" -w '%{http_code}' "http://127.0.0.1:$port/build-info.php")"
  kill "$PHP_SERVER_PID"; wait "$PHP_SERVER_PID" 2>/dev/null || true; PHP_SERVER_PID=

  [ "$page_status" = 200 ]
  [ "$(cat "$BATS_TEST_TMPDIR/page.body")" = "PAGE_MARKER:$sha" ]
  [ "$direct_status" = 404 ]
  [ ! -s "$BATS_TEST_TMPDIR/direct.body" ]
}

@test "janitor workflow restricts execution to the trusted private caller" {
  workflow="$BATS_TEST_DIRNAME/../.github/workflows/runner-workdir-janitor.yml"
  grep -qF "github.repository == 'Arcanada-one/datarim-club-site'" "$workflow"
}

@test "reusable workflows pin actions and bind control checkouts to their exact revision" {
  deploy="$BATS_TEST_DIRNAME/../.github/workflows/deploy-static-site.yml"
  janitor="$BATS_TEST_DIRNAME/../.github/workflows/runner-workdir-janitor.yml"

  for workflow in "$deploy" "$janitor"; do
    while IFS= read -r action; do
      [[ "$action" =~ ^[^@[:space:]]+@[0-9a-f]{40}$ ]] || return 1
    done < <(
      sed 's/[[:space:]]*#.*$//' "$workflow" |
        sed -n 's/^[[:space:]]*uses:[[:space:]]*//p'
    )

    python3 - "$workflow" <<'PYTHON' || return 1
import sys
import yaml

with open(sys.argv[1]) as file:
    workflow = yaml.safe_load(file)
checkouts = [step["with"] for job in workflow["jobs"].values() for step in job["steps"]
             if step.get("uses", "").startswith("actions/checkout@")]
controls = [step for step in checkouts if "repository" in step]
assert len(controls) == 1
assert controls[0]["repository"] == "${{ job.workflow_repository }}"
assert controls[0]["ref"] == "${{ job.workflow_sha }}"
if sys.argv[1].endswith("deploy-static-site.yml"):
    site = [step for step in checkouts if "repository" not in step]
    assert len(site) == 1 and site[0]["ref"] == "${{ github.sha }}"
    assert all(step["persist-credentials"] is False for step in checkouts)
PYTHON
  done
}

@test "reusable workflows explicitly restrict their token to read-only contents" {
  deploy="$BATS_TEST_DIRNAME/../.github/workflows/deploy-static-site.yml"
  janitor="$BATS_TEST_DIRNAME/../.github/workflows/runner-workdir-janitor.yml"

  grep -A1 '^permissions:$' "$deploy" | grep -qF 'contents: read' \
    && grep -A1 '^permissions:$' "$janitor" | grep -qF 'contents: read'
}

@test "Cloudflare empty zone lookup fails required mode without purging" {
  setup_cloudflare_fixture
  run_cloudflare_step empty-zone
  assert_cloudflare_outputs_redacted \
    && [ "$status" -ne 0 ] \
    && [[ "$output" == *"no zone in required mode"* ]] \
    && [ "$(cat "$CURL_LOG")" = lookup ]
}

@test "Cloudflare required with explicit none fails before any request" {
  setup_cloudflare_fixture
  run_cloudflare_step empty-zone required none ""
  [ "$status" -eq 1 ] \
    && [[ "$output" == *"incompatible with cloudflare_purge=required"* ]] \
    && [ ! -e "$CURL_LOG" ]
}

@test "Cloudflare optional with explicit none skips without a request" {
  setup_cloudflare_fixture
  run_cloudflare_step empty-zone optional none ""
  [ "$status" -eq 0 ] \
    && [[ "$output" == *"skipped by configuration"* ]] \
    && [ ! -e "$CURL_LOG" ]
}

@test "Cloudflare empty zone lookup still skips in optional mode" {
  setup_cloudflare_fixture
  run_cloudflare_step empty-zone optional
  assert_cloudflare_outputs_redacted \
    && [ "$status" -eq 0 ] \
    && [[ "$output" == *"skipping optional purge"* ]] \
    && [ "$(cat "$CURL_LOG")" = lookup ]
}

@test "Cloudflare ambiguous zone lookup fails without purging" {
  setup_cloudflare_fixture
  run_cloudflare_step multiple-zones
  assert_cloudflare_outputs_redacted \
    && [ "$status" -ne 0 ] \
    && [[ "$output" == *"unambiguous zone result"* ]] \
    && [ "$(cat "$CURL_LOG")" = lookup ]
}

@test "Cloudflare rejects malformed and incorrectly shaped zone results without purging" {
  setup_cloudflare_fixture
  for scenario in malformed-zone wrong-zone-type wrong-zone-name missing-zone-name; do
    run_cloudflare_step "$scenario"
    [ "$status" -eq 1 ]
    [[ "$output" == *"unambiguous zone result"* ]]
    [ ! -s "$CF_WORK/lookup-output" ]
    [ "$(cat "$CURL_LOG")" = lookup ]
    : > "$CURL_LOG"
  done
}

@test "Cloudflare gives a clear lookup diagnostic even when transport exits silently" {
  setup_cloudflare_fixture
  run_cloudflare_step lookup-transport-error
  [ "$status" -eq 1 ]
  [[ "$output" == *"Cloudflare zone lookup request failed."* ]]
  [ ! -s "$CF_WORK/lookup-output" ]
  [ "$(cat "$CURL_LOG")" = lookup ]
}

@test "Cloudflare off mode skips without contacting the API" {
  setup_cloudflare_fixture
  run_cloudflare_step lookup-transport-error off
  [ "$status" -eq 0 ]
  [[ "$output" == *"skipped by configuration"* ]]
  [ ! -e "$CURL_LOG" ]
}

@test "Cloudflare rejects an invalid token before making a request" {
  setup_cloudflare_fixture
  run_cloudflare_step empty-zone required auto $'synthetic-test-token\ninvalid'
  [ "$status" -ne 0 ] \
    && [[ "$output" == *"CF_API_TOKEN has an invalid format"* ]] \
    && [[ "$output" != *"synthetic-test-token"* ]] \
    && [ ! -e "$CURL_LOG" ]
}

@test "Cloudflare authentication error remains a hard failure" {
  setup_cloudflare_fixture
  run_cloudflare_step auth-error
  assert_cloudflare_outputs_redacted \
    && [[ "$output" != *"SENSITIVE_LOOKUP_HTTP_BODY"* ]] \
    && [ "$status" -ne 0 ] \
    && [[ "$output" == *"requested URL returned error: 401"* ]]
}

@test "Cloudflare API error remains a hard failure" {
  setup_cloudflare_fixture
  run_cloudflare_step api-error
  assert_cloudflare_outputs_redacted \
    && [[ "$output" != *"SENSITIVE_LOOKUP_API_BODY"* ]] \
    && [ "$status" -ne 0 ] \
    && [[ "$output" == *"Cloudflare zone lookup did not report success"* ]]
}

@test "Cloudflare purge HTTP error remains a hard failure without response-body logging" {
  setup_cloudflare_fixture
  run_cloudflare_step purge-http-error
  assert_cloudflare_outputs_redacted \
    && [[ "$output" != *"SENSITIVE_PURGE_HTTP_BODY"* ]] \
    && [ "$status" -ne 0 ] \
    && [[ "$output" == *"requested URL returned error: 500"* ]] \
    && [ "$(wc -l < "$CURL_LOG")" -eq 2 ]
}

@test "Cloudflare purge API error remains a hard failure without response-body logging" {
  setup_cloudflare_fixture
  run_cloudflare_step purge-api-error
  assert_cloudflare_outputs_redacted \
    && [[ "$output" != *"SENSITIVE_PURGE_API_BODY"* ]] \
    && [ "$status" -ne 0 ] \
    && [[ "$output" == *"Cloudflare cache purge did not report success"* ]] \
    && [ "$(wc -l < "$CURL_LOG")" -eq 2 ]
}

@test "Cloudflare non-compact zone JSON resolves the zone and purges successfully" {
  setup_cloudflare_fixture
  run_cloudflare_step noncompact-success
  assert_cloudflare_outputs_redacted \
    && [ "$status" -eq 0 ] \
    && [[ "$output" == *"Cloudflare cache purged (purge_everything)."* ]] \
    && [ "$(wc -l < "$CURL_LOG")" -eq 2 ] \
    && assert_curl_entry_redacted 2 \
    && [ "$(grep -cFx 'bash child environment clean' "$CHILD_CAPTURE")" -eq 2 ] \
    && [ "$(grep -cFx 'jq child environment clean' "$CHILD_CAPTURE")" -ge 2 ]
}

@test "Cloudflare required mode fails closed when CF_API_TOKEN is unset (issue #9)" {
  setup_cloudflare_fixture
  run_cloudflare_step empty-zone required auto ""
  [ "$status" -ne 0 ] \
    && [[ "$output" == *"CF_API_TOKEN"* ]] \
    && [[ "$output" == *"required"* ]] \
    && [ ! -e "$CURL_LOG" ]
}

@test "Cloudflare optional mode still skips when CF_API_TOKEN is unset" {
  setup_cloudflare_fixture
  run_cloudflare_step empty-zone optional auto ""
  [ "$status" -eq 0 ] \
    && [[ "$output" == *"skipping optional Cloudflare cache purge"* ]] \
    && [ ! -e "$CURL_LOG" ]
}

@test "Ops Bot sends its key only by curl config stdin" {
  run_opsbot_step opsbot-success synthetic-opsbot-key
  [ "$status" -eq 0 ] \
    && [ "$(cat "$CURL_LOG")" = notify ] \
    && [ "$output" = '+ set +x' ] \
    && [ "$(grep -cFx 'jq child environment clean' "$CHILD_CAPTURE")" -eq 1 ] \
    && assert_curl_entry_redacted 1
}

@test "Ops Bot rejects a URL that would escape curl configuration" {
  run_opsbot_step opsbot-success synthetic-opsbot-key $'https://example.com/events"\nlocation'
  [ "$status" -eq 0 ]
  [[ "$output" == *"URL could not be read"* ]]
  [[ "$output" != *"https://example.com/events"* && "$output" != *synthetic-opsbot-key* ]]
  [ ! -e "$CURL_LOG" ]
}

@test "Ops Bot calls curl zero times without a key" {
  run_opsbot_step opsbot-success ""
  [ "$status" -eq 0 ] \
    && [[ "$output" == *"skipping notification"* ]] \
    && [ ! -e "$CURL_CAPTURE" ]
}

@test "Ops Bot request failure remains non-fatal" {
  run_opsbot_step opsbot-error synthetic-opsbot-key
  [ "$status" -eq 0 ] \
    && [[ "$output" == *"notification failed (non-fatal)"* ]] \
    && assert_curl_entry_redacted 1
}

@test "Ops Bot refuses an authenticated redirect without a second request" {
  run_opsbot_step opsbot-redirect synthetic-opsbot-key
  [ "$status" -eq 0 ] \
    && [[ "$output" == *"notification failed (non-fatal)"* ]] \
    && [ "$(cat "$CURL_LOG")" = notify ] \
    && assert_curl_entry_redacted 1
}

@test "Cloudflare refuses a redirect status at either API boundary" {
  setup_cloudflare_fixture
  run_cloudflare_step lookup-redirect
  [ "$status" -eq 1 ] && [ "$(cat "$CURL_LOG")" = lookup ]
  : > "$CURL_LOG"
  : > "$CURL_CAPTURE"
  run_cloudflare_step purge-redirect
  [ "$status" -eq 1 ] && [ "$(cat "$CURL_LOG")" = $'lookup\npurge' ]
}

@test "pruning preserves this install's predecessor even when it is oldest" {
  parent="$BATS_TEST_TMPDIR/retired"
  mkdir -p "$parent/site.old.first" "$parent/site.old.second" "$parent/site.old.previous"
  touch -t 202601010101 "$parent/site.old.previous"
  run env WEBROOT_PARENT="$parent" PRESERVE_GENERATION="$parent/site.old.previous" bash "$PRUNE_SCRIPT" site
  [ "$status" -eq 0 ] && [ -d "$parent/site.old.previous" ]
}

@test "a literal NUL in a zone ID fails closed without a purge" {
  setup_cloudflare_fixture
  run_cloudflare_step nul-zone-id
  [ "$status" -eq 1 ]
  [[ "$output" == *"Cloudflare zone lookup request failed"* ]]
  [ ! -s "$CF_WORK/lookup-output" ]
  [ "$(cat "$CURL_LOG")" = lookup ]
}
