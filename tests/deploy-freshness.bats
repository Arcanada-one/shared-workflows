#!/usr/bin/env bats

setup() {
  scripts="$BATS_TEST_DIRNAME/../scripts"
  export GITHUB_REF=refs/heads/main
  export GITHUB_REPOSITORY=example/site
  export GITHUB_API_URL=https://api.github.com
  export GITHUB_SHA=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
  export GITHUB_EVENT_NAME=push
  export TRACE="$BATS_TEST_TMPDIR/trace"
  export PATH="$BATS_TEST_TMPDIR/bin:$PATH"
  mkdir "$BATS_TEST_TMPDIR/bin"
  cat > "$BATS_TEST_TMPDIR/bin/curl" <<'STUB'
#!/bin/bash
set -eu
[[ "$1" == --disable ]]
[[ "$*" != *synthetic_fixture_token* ]]
[[ " $* " != *" --location "* && " $* " != *" --location-trusted "* ]]
url="${@: -1}"
arguments="$*"
printf '%s\n' "$url" >> "$TRACE"
while (($#)); do
  if [[ "$1" == -o ]]; then
    response="$2"
    break
  fi
  shift
done
case "$url" in
  http://example.com/|https://example.com/en/|https://example.com/en/\[1-3\])
    [[ "$arguments" == *"--noproxy *"* && "$arguments" == *"--no-location"* && "$arguments" == *"--globoff"* ]] || exit 98
    if [[ "$url" == https:* ]]; then
      printf '200\n'
    else
      printf '302\n%s' "$HEALTH_REDIRECT"
    fi
    ;;
  https://api.github.com/repos/example/site/git/ref/heads/main)
    if IFS= read -r line; then
      [[ "$line" == 'header = "Authorization: Bearer synthetic_fixture_token"' ]]
    else
      exit 95
    fi
    [[ "${TRANSPORT_ERROR:-false}" == false ]] || exit 22
    if [[ "${MAIN_NUL:-false}" == true ]]; then
      printf '{"ref":"refs/heads/main","object":{"type":"commit","sha":"%s\0%s"}}' \
        "${GITHUB_SHA:0:20}" "${GITHUB_SHA:20}" > "$response"
    else
      printf '%s' "$REPLY_BODY" > "$response"
    fi
    printf '%s' "${HTTP_STATUS:-200}"
    ;;
  http://example.com/SOURCE_COMMIT|https://example.com/SOURCE_COMMIT)
    [[ "${TRANSPORT_ERROR:-false}" == false ]] || exit 22
    printf '%s' "$REPLY_BODY" > "$response"
    if [[ "$url" == http:* && "${UPGRADE:-false}" == true ]]; then
      printf 301
    else
      printf '%s' "${HTTP_STATUS:-200}"
    fi
    ;;
  *) exit 98 ;;
esac
STUB
  chmod +x "$BATS_TEST_TMPDIR/bin/curl"
}

check_freshness() {
  run bash "$scripts/check-site-main.sh" <<< '"synthetic_fixture_token"'
}

valid_reply() {
  printf '{"ref":"refs/heads/main","object":{"type":"commit","sha":"%s"}}' "$1"
}

early_freshness_step() {
  awk '
    /^      - name: Check caller main before deployment authorization/ { in_step = 1; next }
    in_step && /^        run: \|$/ { in_run = 1; next }
    in_run && /^      - name:/ { exit }
    in_run { sub(/^          /, ""); print }
  ' "$BATS_TEST_DIRNAME/../.github/workflows/deploy-static-site.yml"
}

@test "early caller main step gives the credential to the child only on stdin" {
  work="$BATS_TEST_TMPDIR/checkout"
  mkdir -p "$work/.shared-workflows/scripts"
  cp "$scripts/check-site-main.sh" "$work/.shared-workflows/scripts/"
  early_freshness_step > "$work/step.sh"
  cat > "$BATS_TEST_TMPDIR/bin/bash" <<'STUB'
#!/bin/bash
set -eu
[[ ! -v CALLER_MAIN_TOKEN_JSON && ! -v caller_main_token_json ]]
[[ "$*" != *synthetic_fixture_token* ]]
IFS= read -r credential
[[ "$credential" == '"synthetic_fixture_token"' ]]
exec /bin/bash "$@" <<< "$credential"
STUB
  chmod +x "$BATS_TEST_TMPDIR/bin/bash"
  cd "$work"
  export REPLY_BODY="$(valid_reply "$GITHUB_SHA")"
  export GITHUB_OUTPUT="$work/output"
  run env CALLER_MAIN_TOKEN_JSON='"synthetic_fixture_token"' caller_main_token_json=synthetic_ambient /bin/bash -ax step.sh
  [ "$status" -eq 0 ]
  [[ "$output" != *synthetic_fixture_token* && "$output" != *synthetic_ambient* ]]
  [ "$(cat "$GITHUB_OUTPUT")" = current=true ]
  [ "$(wc -l < "$TRACE")" -eq 1 ]
}

@test "missing Python fails before caller main authorization for push and manual dispatch" {
  work="$BATS_TEST_TMPDIR/no-python"
  mkdir "$work"
  early_freshness_step > "$work/step.sh"
  cat > "$work/bash" <<'STUB'
#!/bin/bash
printf 'freshness helper started\n' >> "$TRACE"
STUB
  chmod +x "$work/bash"
  export GITHUB_OUTPUT="$work/output"
  for event in push workflow_dispatch; do
    run env PATH="$work" GITHUB_EVENT_NAME="$event" CALLER_MAIN_TOKEN_JSON='"synthetic_fixture_token"' \
      /bin/bash "$work/step.sh"
    [ "$status" -eq 1 ] || return 1
    [ "$output" = "::error::python3 is required on the site deploy runner to validate the caller main ref." ] || return 1
    [ ! -e "$GITHUB_OUTPUT" ] || return 1
    [ ! -e "$TRACE" ] || return 1
  done
}

@test "caller main equality authorizes push and manual dispatch" {
  export REPLY_BODY
  REPLY_BODY="$(printf '{"ref":"refs/heads/main","object":{"sha":"%s","type":"commit","url":"https://example.com/commit"},"url":"https://example.com/ref"}' "$GITHUB_SHA")"
  check_freshness
  [ "$status" -eq 0 ]
  [ "$output" = true ]
  export GITHUB_EVENT_NAME=workflow_dispatch
  check_freshness
  [ "$status" -eq 0 ]
  [ "$output" = true ]
}

@test "a superseded push skips but stale manual dispatch and non-main refs fail" {
  export REPLY_BODY="$(valid_reply bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb)"
  check_freshness
  [ "$status" -eq 0 ]
  [[ "$output" == *false ]]
  export GITHUB_EVENT_NAME=workflow_dispatch
  check_freshness
  [ "$status" -eq 1 ]
  [[ "$output" == *"Refusing a stale deployment request"* ]]
  export GITHUB_REF=refs/heads/feature
  check_freshness
  [ "$status" -eq 1 ]
  [[ "$output" == *"requires a valid main-branch caller"* ]]
  [ "$(wc -l < "$TRACE")" -eq 2 ]
}

@test "API transport, HTTP and unusable main ref results fail closed" {
  export REPLY_BODY="$(valid_reply "$GITHUB_SHA")"
  export TRANSPORT_ERROR=true
  check_freshness
  [ "$status" -eq 1 ]
  [[ "$output" == *"Could not read the live caller main ref"* ]]
  export TRANSPORT_ERROR=false HTTP_STATUS
  for HTTP_STATUS in 302 500; do
    check_freshness
    [ "$status" -eq 1 ] || return 1
    [[ "$output" == *"Could not read the live caller main ref"* ]] || return 1
  done
  export HTTP_STATUS=200
  for bad in 'not json' '{}' "$(valid_reply "${GITHUB_SHA::8}")" \
    '{"ref":"refs/heads/other","object":{"type":"commit","sha":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}}' \
    '{"ref":"refs/heads/main","object":{"type":"tag","sha":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}}' \
    "$(valid_reply "$GITHUB_SHA")$(valid_reply "$GITHUB_SHA")"; do
    export REPLY_BODY="$bad"
    check_freshness
    [ "$status" -eq 1 ] || return 1
    [[ "$output" == *"invalid caller main ref"* ]] || return 1
  done
}

@test "duplicate JSON members fail closed for push and manual dispatch" {
  export REPLY_BODY GITHUB_EVENT_NAME
  for GITHUB_EVENT_NAME in push workflow_dispatch; do
    for REPLY_BODY in \
      '{"ref":"refs/heads/main","ref":"refs/heads/main","object":{"type":"commit","sha":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"}}' \
      '{"ref":"refs/heads/main","object":{"type":"commit","sha":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb","sha":"cccccccccccccccccccccccccccccccccccccccc"}}'; do
      check_freshness
      [ "$status" -eq 1 ] || return 1
      [ "$output" = "::error::GitHub returned an invalid caller main ref." ] || return 1
    done
  done
}

@test "strict ref response rejects malformed JSON, non-object roots and invalid SHA values" {
  export REPLY_BODY
  for REPLY_BODY in \
    '{"ref":' \
    '[]' \
    'null' \
    '{"ref":"refs/heads/main","object":[]}' \
    '{"ref":"refs/heads/main","object":{"type":"commit"}}' \
    '{"ref":"refs/heads/main","object":{"type":"commit","sha":true}}' \
    '{"ref":"refs/heads/main","object":{"type":"commit","sha":["aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"]}}' \
    '{"ref":"refs/heads/main","object":{"type":"commit","sha":"gggggggggggggggggggggggggggggggggggggggg"}}' \
    '{"ref":"refs/heads/main","object":{"type":"commit","sha":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"},"extra":NaN}'; do
    check_freshness
    [ "$status" -eq 1 ] || return 1
    [ "$output" = "::error::GitHub returned an invalid caller main ref." ] || return 1
  done
}

@test "origin readback requires the exact full SHA and HTTP 200" {
  export REPLY_BODY="$GITHUB_SHA"$'\n'
  run bash "$scripts/verify-site-origin-sha.sh" example.com https "$GITHUB_SHA"
  [ "$status" -eq 0 ]
  for bad in "${GITHUB_SHA::8}" "$GITHUB_SHA" "$REPLY_BODY"$'\n' bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb$'\n'; do
    export REPLY_BODY="$bad"
    run bash "$scripts/verify-site-origin-sha.sh" example.com https "$GITHUB_SHA"
    [ "$status" -eq 1 ] || return 1
  done
  export REPLY_BODY="$GITHUB_SHA"$'\n' HTTP_STATUS=302
  run bash "$scripts/verify-site-origin-sha.sh" example.com https "$GITHUB_SHA"
  [ "$status" -eq 1 ]
}

@test "origin marker uses a same-host HTTPS probe after an HTTP upgrade" {
  export REPLY_BODY="$GITHUB_SHA"$'\n' UPGRADE=true
  run bash "$scripts/verify-site-origin-sha.sh" example.com http "$GITHUB_SHA"
  [ "$status" -eq 0 ]
  [ "$(cat "$TRACE")" = $'http://example.com/SOURCE_COMMIT\nhttps://example.com/SOURCE_COMMIT' ]
}

@test "matching caller-provided stamps are preserved and mismatches are rejected" {
  cd "$BATS_TEST_TMPDIR"
  mkdir publish
  bash "$scripts/write-build-info.sh" publish "$GITHUB_SHA"
  cp publish/build-info.php original
  touch -t 202501010000 publish/build-info.php publish/SOURCE_COMMIT
  stamp_mtime="$(stat -c %y publish/build-info.php)"
  marker_mtime="$(stat -c %y publish/SOURCE_COMMIT)"
  run bash "$scripts/write-build-info.sh" publish "$GITHUB_SHA"
  [ "$status" -eq 0 ]
  cmp -s original publish/build-info.php
  [ "$(stat -c %y publish/build-info.php)" = "$stamp_mtime" ]
  [ "$(stat -c %y publish/SOURCE_COMMIT)" = "$marker_mtime" ]
  run bash "$scripts/write-build-info.sh" publish bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
  [ "$status" -eq 1 ]
  cmp -s original publish/build-info.php
  [ "$(cat publish/SOURCE_COMMIT)" = "$GITHUB_SHA" ]
}

@test "a contradictory PHP assignment prevents source stamp publication" {
  cd "$BATS_TEST_TMPDIR"
  mkdir publish
  bash "$scripts/write-build-info.sh" publish "$GITHUB_SHA"
  rm publish/SOURCE_COMMIT
  printf "\$config['build_sha'] = '%s';\n" bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb >> publish/build-info.php
  cp publish/build-info.php original
  run bash "$scripts/write-build-info.sh" publish "$GITHUB_SHA"
  [ "$status" -eq 1 ]
  [[ "$output" == *"not the canonical stamp"* ]]
  cmp -s original publish/build-info.php
  [ ! -e publish/SOURCE_COMMIT ]
}

@test "a literal NUL in a main-tip SHA fails closed" {
  export MAIN_NUL=true
  check_freshness
  [ "$status" -eq 1 ]
  [[ "$output" == *"invalid caller main ref"* ]]
}

@test "origin health only follows bounded same-domain redirects" {
  export HEALTH_REDIRECT=https://example.com/en/
  run bash "$scripts/verify-site-origin-sha.sh" example.com http --health
  [ "$status" -eq 0 ]
  [ "$(cat "$TRACE")" = $'http://example.com/\nhttps://example.com/en/' ]
  : > "$TRACE"
  export HEALTH_REDIRECT='https://example.com/en/[1-3]'
  run bash "$scripts/verify-site-origin-sha.sh" example.com http --health
  [ "$status" -eq 0 ]
  [ "$(cat "$TRACE")" = $'http://example.com/\nhttps://example.com/en/[1-3]' ]
  : > "$TRACE"
  export HEALTH_REDIRECT=https://other.example/
  run bash "$scripts/verify-site-origin-sha.sh" example.com http --health
  [ "$status" -eq 1 ]
  [ "$(cat "$TRACE")" = http://example.com/ ]
}


@test "a non-main push skips and an unsupported caller event fails without a request" {
  export GITHUB_REF=refs/heads/feature
  check_freshness
  [ "$status" -eq 0 ]
  [[ "$output" == *false ]]
  export GITHUB_REF=refs/heads/main GITHUB_EVENT_NAME=schedule
  check_freshness
  [ "$status" -eq 1 ]
  [ ! -e "$TRACE" ]
}
