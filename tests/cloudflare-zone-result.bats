#!/usr/bin/env bats

setup() {
  mkdir "$BATS_TEST_TMPDIR/bin"
  export PATH="$BATS_TEST_TMPDIR/bin:$PATH"
  export CLOUDFLARE_PURGE_MODE=required CLOUDFLARE_ZONE=auto
  export DOMAIN=example.com GITHUB_OUTPUT="$BATS_TEST_TMPDIR/outputs"
  export LOOKUPS="$BATS_TEST_TMPDIR/lookups"
  cat > "$BATS_TEST_TMPDIR/bin/curl" <<'STUB'
#!/bin/bash
set -euo pipefail
[[ "$*" == *"--get --data-urlencode name=example.com https://api.cloudflare.com/client/v4/zones" ]]
IFS= read -r config
[[ "$config" == 'header = "Authorization: Bearer synthetic-zone-fixture"' ]]
printf 'lookup\n' >> "$LOOKUPS"
printf '%s\n200' "$ZONE_RESULT"
STUB
  chmod +x "$BATS_TEST_TMPDIR/bin/curl"
}

@test "zone lookup rejects an invalid result ID even when a nested value resembles a valid ID" {
  export ZONE_RESULT='{"success":true,"result":[{"name":"example.com","id":"invalid","other":{"id":"0123456789abcdef0123456789abcdef"}}]}'
  run bash "$BATS_TEST_DIRNAME/../scripts/cloudflare-cache.sh" lookup <<<'"synthetic-zone-fixture"'
  [ "$status" -eq 1 ]
  [[ "$output" == *"unambiguous zone result"* ]]
  [ "$(cat "$LOOKUPS")" = lookup ]
  [ ! -e "$GITHUB_OUTPUT" ]
}

@test "optional skip accepts an empty result but never treats multiple zones as an empty result" {
  export CLOUDFLARE_PURGE_MODE=optional
  export ZONE_RESULT='{"success":true,"result":[]}'
  run bash "$BATS_TEST_DIRNAME/../scripts/cloudflare-cache.sh" lookup <<<'"synthetic-zone-fixture"'
  [ "$status" -eq 0 ]
  [[ "$output" == *"skipping optional purge"* ]]
  [ ! -e "$GITHUB_OUTPUT" ]

  export ZONE_RESULT='{"success":true,"result":[{"id":"0123456789abcdef0123456789abcdef"},{"id":"fedcba9876543210fedcba9876543210"}]}'
  run bash "$BATS_TEST_DIRNAME/../scripts/cloudflare-cache.sh" lookup <<<'"synthetic-zone-fixture"'
  [ "$status" -eq 1 ]
  [[ "$output" == *"unambiguous zone result"* ]]
  [ "$(cat "$LOOKUPS")" = $'lookup\nlookup' ]
  [ ! -e "$GITHUB_OUTPUT" ]
}

@test "a runner without jq gets a named error and makes no Cloudflare request" {
  export ZONE_RESULT='{"success":true,"result":[]}'
  ! PATH="$BATS_TEST_TMPDIR/bin" command -v jq
  PATH="$BATS_TEST_TMPDIR/bin" run /bin/bash "$BATS_TEST_DIRNAME/../scripts/cloudflare-cache.sh" lookup <<<'"synthetic-zone-fixture"'
  [ "$status" -eq 1 ]
  [[ "$output" == *"jq is required for the Cloudflare cache step"* ]]
  [[ "$output" != *synthetic-zone-fixture* ]]
  [ ! -e "$LOOKUPS" ]
  [ ! -e "$GITHUB_OUTPUT" ]
}
