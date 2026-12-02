#!/usr/bin/env bash
set +ax
set -euo pipefail

case "${GITHUB_EVENT_NAME:-}" in
  push|workflow_dispatch) ;;
  *) echo "::error::Unsupported site deployment event." >&2; exit 1 ;;
esac
if [[ "${GITHUB_REF:-}" != refs/heads/main && "$GITHUB_EVENT_NAME" == push ]]; then
  echo "Skipping site deployment from a non-main push." >&2
  printf 'false\n'
  exit 0
fi
if [[ "${GITHUB_REF:-}" != refs/heads/main ||
      ! "${GITHUB_SHA:-}" =~ ^[0-9a-f]{40}$ ||
      ! "${GITHUB_REPOSITORY:-}" =~ ^[A-Za-z0-9][A-Za-z0-9-]*/[A-Za-z0-9_.-]+$ ||
      "${GITHUB_REPOSITORY##*/}" =~ ^\.{1,2}$ ||
      ! "${GITHUB_API_URL:-}" =~ ^https://[A-Za-z0-9.-]+(:[0-9]+)?(/api/v3)?$ ]]; then
  echo "::error::Deploy freshness requires a valid main-branch caller and GitHub API endpoint." >&2
  exit 1
fi

if ! command -v jq >/dev/null 2>&1; then
  echo "::error::jq is required for the caller main check and was not found on this runner." >&2
  exit 1
fi

# A real Actions github.token is longer than 300 characters and contains '-' and '.'
# (measured on arcana-www-arcanada, 2026-12-02). The allowed set excludes only what
# could break out of the quoted curl config header below: quotes, backslashes,
# whitespace and control characters. jq stderr stays discarded here because a jq
# error message can quote a fragment of its input, and this input is the credential;
# the diagnosis names the input's type, length and disallowed-character count only.
if ! result="$(jq -sr '
    if length != 1 then "bad \(length) JSON values"
    elif (.[0] | type) != "string" then "bad a JSON \(.[0] | type)"
    elif (.[0] | test("\\A[A-Za-z0-9_.-]{1,4096}\\z")) then "ok \(.[0])"
    else "bad a string of length \(.[0] | length) with \(.[0] | [scan("[^A-Za-z0-9_.-]")] | length) disallowed characters"
    end' 2>/dev/null)"; then
  result="bad not JSON"
fi
if [[ "$result" != "ok "* ]]; then
  echo "::error::The GitHub credential for the caller main check is unusable: ${result#bad }." >&2
  exit 1
fi
api_token="${result#ok }"
unset result
export -n api_token
response="$(mktemp)"
trap 'rm -f -- "$response"' EXIT
if ! status="$(curl --disable --config - --proto '=https' --max-redirs 0 -fsS \
  --connect-timeout 5 --max-time 15 --max-filesize 65536 \
  -o "$response" -w '%{http_code}' -- \
  "${GITHUB_API_URL}/repos/${GITHUB_REPOSITORY}/git/ref/heads/main" \
  < <(printf 'header = "Authorization: Bearer %s"\n' "$api_token"))" || [[ "$status" != 200 ]]; then
  echo "::error::Could not read the live caller main ref." >&2
  exit 1
fi
if ! cmp -s -- "$response" <(LC_ALL=C tr -d '\000' < "$response"); then
  echo "::error::GitHub returned an invalid caller main ref." >&2
  exit 1
fi
if ! tip="$(jq -ser 'select(length == 1) | .[0]
  | select(.ref == "refs/heads/main" and .object.type == "commit")
  | .object.sha | strings | select(test("\\A[0-9a-f]{40}\\z"))' "$response")"; then
  echo "::error::GitHub returned an invalid caller main ref." >&2
  exit 1
fi

if [[ "$tip" == "$GITHUB_SHA" ]]; then
  printf 'true\n'
elif [[ "${GITHUB_EVENT_NAME:-}" == push ]]; then
  echo "Caller main has advanced. Skipping superseded push." >&2
  printf 'false\n'
else
  echo "::error::Refusing a stale deployment request for caller main." >&2
  exit 1
fi
