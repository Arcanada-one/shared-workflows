#!/usr/bin/env bash
set +ax
set -euo pipefail

repo="$1"
event="$2"
ref="$3"
sha="$4"
unset main_token GH_DEPLOY_TOKEN
IFS= read -r main_token

if ! [[ "$repo" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ && "$sha" =~ ^[0-9a-f]{40}$ &&
        "$main_token" =~ ^[A-Za-z0-9_-]+$ ]]; then
  echo '::error::Invalid release context or missing GitHub credential.' >&2
  exit 1
fi

case "$event" in
  push|workflow_dispatch) ;;
  *) echo '::error::Unsupported site deployment event.' >&2; exit 1 ;;
esac

if [[ "$ref" != refs/heads/main ]]; then
  if [[ "$event" == push ]]; then
    echo 'Skipping site deployment from a non-main push.' >&2
    echo false
    exit 0
  fi
  echo '::error::Manual site deployment must target main.' >&2
  exit 1
fi

# Use a fixed API origin and enter the bearer via curl's stdin-only config.
# Fail on any redirect or incomplete/malformed ref response.
if ! response="$(curl --disable --config - --no-location --proto '=https' --fail --silent --show-error \
  --max-time 20 --max-filesize 16384 --write-out '\n%{http_code}' \
  --url "https://api.github.com/repos/$repo/git/ref/heads/main" \
  < <(printf 'header = "Authorization: Bearer %s"\n' "$main_token"))" ||
  [[ "${response##*$'\n'}" != 200 ]] ||
  ! tip="$(jq -ser 'select(length == 1) | .[0] | select(.ref == "refs/heads/main" and .object.type == "commit")
    | .object.sha | strings | select(test("\\A[0-9a-f]{40}\\z"))' 2>/dev/null <<< "${response%$'\n'*}")"; then
  echo '::error::Could not verify the live main tip.' >&2
  exit 1
fi
if [[ "$tip" == "$sha" ]]; then
  echo true
elif [[ "$event" == push ]]; then
  echo 'Skipping superseded site deployment.' >&2
  echo false
else
  echo '::error::Manual site deployment no longer matches live main.' >&2
  exit 1
fi
