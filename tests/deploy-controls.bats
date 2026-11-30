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

extract_curl_step() {
  local workflow="$BATS_TEST_DIRNAME/../.github/workflows/deploy-static-site.yml"
  awk -v step="$1" '
    index($0, "      - name: " step) == 1 { in_step = 1; next }
    in_step && /^        run: \|$/ { in_run = 1; next }
    in_step && !in_run && /^[[:space:]]*(CF_API_TOKEN|OPSBOT_KEY):/ { exported_token = 1 }
    in_run && /^      - name:/ { exit }
    in_run { sub(/^          /, ""); print }
    END { if (!in_run || exported_token) exit 1 }
  ' "$workflow" > "$2"
}

render_curl_step() {
  CURL_FIXTURE_JSON="$4" awk -v key="$3" '
    $0 ~ ("toJSON\\(secrets\\." key "\\)") {
      print ENVIRON["CURL_FIXTURE_JSON"]; substitutions++; next
    }
    { print }
    END { if (substitutions != 1) exit 1 }
  ' "$1" > "$2"
}

setup_curl_fixture() {
  CURL_BIN="$BATS_TEST_TMPDIR/bin"
  CURL_LOG="$BATS_TEST_TMPDIR/curl.log"
  CURL_CAPTURE="$BATS_TEST_TMPDIR/curl-entry.log"
  mkdir -p "$CURL_BIN"

  cat > "$CURL_BIN/curl" <<'EOF'
#!/usr/bin/env bash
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
      "$*" == *"$token"* || "$1 $2 $3" != "--disable --config -" ]] ||
   ! IFS= read -r config ||
   [[ "$config" != "header = \"Authorization: Bearer $token\"" ]]; then
  printf '%s\n' "unexpected credential transport" >> "$CURL_LOG"
  exit 65
fi
if [[ "$CURL_SCENARIO" == opsbot-* ]]; then
  [[ "$*" == *"-X POST"* && "$*" == *"https://example.com/events"* &&
     "$*" == *'"body":"deploy example.com failed (run 12345)"'* ]]
  printf '%s\n' notify >> "$CURL_LOG"
  if [[ "$CURL_SCENARIO" == opsbot-error ]]; then
    exit 22
  fi
  printf '%s\n' synthetic-notifier-response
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
    noncompact-success)
      printf '%s\n' '{"success" : true}'
      ;;
    *)
      echo "unexpected purge scenario: $CURL_SCENARIO" >&2
      exit 64
      ;;
  esac
  exit 0
fi

[[ "$*" == *"--get --data-urlencode name=example.com https://api.cloudflare.com/client/v4/zones"* ]]
printf '%s\n' lookup >> "$CURL_LOG"
case "$CURL_SCENARIO" in
  empty-zone)
    printf '%s\n' '{"success":true,"result":[]}'
    ;;
  multiple-zones)
    printf '%s\n' '{"success":true,"result":[{"id":"0123456789abcdef0123456789abcdef"},{"id":"fedcba9876543210fedcba9876543210"}]}'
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
  purge-http-error|purge-api-error)
    printf '%s\n' '{"success":true,"result":[{"id":"0123456789abcdef0123456789abcdef"}]}'
    ;;
  noncompact-success)
    printf '%s\n' '{
      "success" : true,
      "result" : [
        { "id" : "0123456789abcdef0123456789abcdef" }
      ]
    }'
    ;;
  *)
    echo "unexpected curl scenario: $CURL_SCENARIO" >&2
    exit 64
    ;;
esac
EOF
  chmod +x "$CURL_BIN/curl"
}

setup_cloudflare_fixture() {
  CF_SCRIPT="$BATS_TEST_TMPDIR/cloudflare-purge.sh"
  CF_TEMPLATE="$BATS_TEST_TMPDIR/cloudflare-purge.template"
  extract_curl_step "Cloudflare cache purge " "$CF_TEMPLATE" || return 1
  setup_curl_fixture
}

run_cloudflare_step() {
  local token_json='"synthetic-test-token"'
  if [ "$#" -ge 4 ]; then
    token_json="$4"
  fi
  render_curl_step "$CF_TEMPLATE" "$CF_SCRIPT" CF_API_TOKEN "$token_json" || return 1
  run env -i \
    DOMAIN=example.com \
    CF_API_TOKEN=synthetic-ambient-key \
    OPSBOT_KEY=synthetic-ambient-key \
    CLOUDFLARE_PURGE_MODE="${2:-required}" \
    CLOUDFLARE_ZONE="${3:-auto}" \
    CURL_SCENARIO="$1" \
    CURL_LOG="$CURL_LOG" \
    CURL_CAPTURE="$CURL_CAPTURE" \
    PATH="$CURL_BIN:$PATH" \
    bash "$CF_SCRIPT"
}

assert_cloudflare_outputs_redacted() {
  [[ "$output" != *"synthetic-test-token"* ]] \
    && ! grep -qF "synthetic-test-token" "$CURL_LOG"
}

run_opsbot_step() {
  local template="$BATS_TEST_TMPDIR/opsbot.template"
  local script="$BATS_TEST_TMPDIR/opsbot.sh"
  setup_curl_fixture
  extract_curl_step "Notify Ops Bot on failure" "$template" || return 1
  render_curl_step "$template" "$script" OPSBOT_KEY "$2" || return 1
  run env -i \
    DOMAIN=example.com \
    GITHUB_RUN_ID=12345 \
    CF_API_TOKEN=synthetic-ambient-key \
    OPSBOT_KEY=synthetic-ambient-key \
    OPSBOT_URL=https://example.com/events \
    CURL_SCENARIO="$1" \
    CURL_LOG="$CURL_LOG" \
    CURL_CAPTURE="$CURL_CAPTURE" \
    PATH="$CURL_BIN:$PATH" \
    bash "$script"
}

assert_curl_entry_redacted() {
  [ "$(grep -cFx 'curl entry' "$CURL_CAPTURE")" -eq "$1" ] &&
    [ "$(grep -cFx 'argv --config' "$CURL_CAPTURE")" -eq "$1" ] &&
    [ "$(grep -c '^env PATH=' "$CURL_CAPTURE")" -eq "$1" ] &&
    ! grep -Eq 'synthetic-(test-token|opsbot-key|ambient-key)|^env (CF_API_TOKEN|OPSBOT_KEY|cf_token|opsbot_key)=' "$CURL_CAPTURE"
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

@test "pruning retains two newest old generations and ignores live and broken" {
  parent="$BATS_TEST_TMPDIR/www"
  mkdir -p "$parent/site" "$parent/site.old.111" "$parent/site.old.222" \
    "$parent/site.old.333" "$parent/site.old.444" "$parent/site.broken.555"
  touch -t 202601010101 "$parent/site.old.111"
  touch -t 202602010101 "$parent/site.old.222"
  touch -t 202603010101 "$parent/site.old.333"
  touch -t 202604010101 "$parent/site.old.444"

  run env WEBROOT_PARENT="$parent" bash "$PRUNE_SCRIPT" site
  [ "$status" -eq 0 ] \
    && [ ! -e "$parent/site.old.111" ] \
    && [ ! -e "$parent/site.old.222" ] \
    && [ -d "$parent/site.old.333" ] \
    && [ -d "$parent/site.old.444" ] \
    && [ -d "$parent/site" ] \
    && [ -d "$parent/site.broken.555" ] \
    && [ ! -e "$parent/.site.prune.lock" ]

  run env WEBROOT_PARENT="$parent" bash "$PRUNE_SCRIPT" site
  [ "$status" -eq 0 ] && [ ! -e "$parent/.site.prune.lock" ]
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

@test "workflow invokes disk check before optional build and prunes after health" {
  workflow="$BATS_TEST_DIRNAME/../.github/workflows/deploy-static-site.yml"
  disk_line="$(grep -n 'Check disk capacity before build' "$workflow" | cut -d: -f1)"
  build_line="$(grep -n 'Optional build step' "$workflow" | cut -d: -f1)"
  health_line="$(grep -n 'Health check with rollback' "$workflow" | cut -d: -f1)"
  prune_line="$(grep -n 'Prune old webroot generations' "$workflow" | cut -d: -f1)"
  [ -n "$disk_line" ] \
    && [ -n "$prune_line" ] \
    && [ "$disk_line" -lt "$build_line" ] \
    && [ "$prune_line" -gt "$health_line" ]
}

@test "generated build stamp is guarded against direct web execution" {
  publish="$BATS_TEST_TMPDIR/publish"
  mkdir -p "$publish"

  run bash -c "cd \"$BATS_TEST_TMPDIR\" && bash \"$BATS_TEST_DIRNAME/../scripts/write-build-info.sh\" publish deadbeef"
  [ "$status" -eq 0 ]
  [ -f "$publish/build-info.php" ]
  grep -qF "PHP_SAPI !== 'cli'" "$publish/build-info.php"
  grep -qF "http_response_code(404)" "$publish/build-info.php"
  grep -qF "build_sha" "$publish/build-info.php"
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

    mapfile -t refs < <(
      sed 's/[[:space:]]*#.*$//' "$workflow" |
        sed -n 's/^[[:space:]]*ref:[[:space:]]*//p'
    )
    [ "${#refs[@]}" -eq 1 ] || return 1
    [ "${refs[0]}" = '${{ job.workflow_sha }}' ] || return 1

    mapfile -t repositories < <(
      sed 's/[[:space:]]*#.*$//' "$workflow" |
        sed -n 's/^[[:space:]]*repository:[[:space:]]*//p'
    )
    [ "${#repositories[@]}" -eq 1 ] || return 1
    [ "${repositories[0]}" = '${{ job.workflow_repository }}' ] || return 1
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

@test "Cloudflare explicit none skips required mode without a token or a request" {
  setup_cloudflare_fixture
  run_cloudflare_step empty-zone required none '""'
  [ "$status" -eq 0 ] \
    && [[ "$output" == *"cloudflare_zone=none — skipping Cloudflare cache purge."* ]] \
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

@test "Cloudflare rejects an invalid token before making a request" {
  setup_cloudflare_fixture
  run_cloudflare_step empty-zone required auto '"synthetic-test-token\ninvalid"'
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
    && assert_curl_entry_redacted 2
}

@test "Cloudflare required mode fails closed when CF_API_TOKEN is unset (issue #9)" {
  setup_cloudflare_fixture
  run_cloudflare_step empty-zone required auto '""'
  [ "$status" -ne 0 ] \
    && [[ "$output" == *"CF_API_TOKEN"* ]] \
    && [[ "$output" == *"required"* ]] \
    && [ ! -e "$CURL_LOG" ]
}

@test "Cloudflare optional mode still skips when CF_API_TOKEN is unset" {
  setup_cloudflare_fixture
  run_cloudflare_step empty-zone optional auto '""'
  [ "$status" -eq 0 ] \
    && [[ "$output" == *"skipping optional Cloudflare cache purge"* ]] \
    && [ ! -e "$CURL_LOG" ]
}

@test "Ops Bot sends its key only by curl config stdin" {
  run_opsbot_step opsbot-success '"synthetic-opsbot-key"'
  [ "$status" -eq 0 ] \
    && [ "$(cat "$CURL_LOG")" = notify ] \
    && [ -z "$output" ] \
    && assert_curl_entry_redacted 1
}

@test "Ops Bot calls curl zero times without a key" {
  run_opsbot_step opsbot-success '""'
  [ "$status" -eq 0 ] \
    && [[ "$output" == *"skipping notification"* ]] \
    && [ ! -e "$CURL_CAPTURE" ]
}

@test "Ops Bot request failure remains non-fatal" {
  run_opsbot_step opsbot-error '"synthetic-opsbot-key"'
  [ "$status" -eq 0 ] \
    && [[ "$output" == *"notification failed (non-fatal)"* ]] \
    && assert_curl_entry_redacted 1
}
