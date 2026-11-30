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

if ! api_token="$(jq -ser 'select(length == 1) | .[0] | strings | select(test("\\A[A-Za-z0-9_]+\\z"))' 2>/dev/null)"; then
  echo "::error::Could not read the GitHub credential for the caller main check." >&2
  exit 1
fi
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
if ! tip="$(python3 -I - "$response" 2>/dev/null <<'PY'
import json
import re
import sys


def unique_members(pairs):
    members = {}
    for key, value in pairs:
        if key in members:
            raise ValueError("duplicate JSON member")
        members[key] = value
    return members


def invalid_constant(value):
    raise ValueError("non-JSON constant")


try:
    with open(sys.argv[1], encoding="utf-8") as response:
        ref = json.load(response, object_pairs_hook=unique_members, parse_constant=invalid_constant)
    if not isinstance(ref, dict) or ref.get("ref") != "refs/heads/main":
        raise ValueError("invalid main ref")
    target = ref.get("object")
    if not isinstance(target, dict) or target.get("type") != "commit":
        raise ValueError("invalid ref target")
    sha = target.get("sha")
    if not isinstance(sha, str) or re.fullmatch(r"[0-9a-f]{40}", sha) is None:
        raise ValueError("invalid commit SHA")
except (OSError, ValueError, RecursionError):
    sys.exit(1)

print(sha)
PY
)"; then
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
