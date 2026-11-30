#!/usr/bin/env bash
set -euo pipefail

source "$(dirname -- "$0")/webroot-generation.sh"
domain="$1"
webroot="$2"
generation="$3"
beacon="$4"
predecessor="$5"
release_sha="$6"
scheme="$7"
dst="${WEBROOT_PARENT:-/var/www}/$webroot"
[[ "$domain" =~ ^[A-Za-z0-9.-]+$ && "$generation" =~ ^[0-9]{16}$ &&
   "$beacon" =~ ^[A-Za-z0-9]{8}$ && "$release_sha" =~ ^[0-9a-f]{40}$ && "$scheme" =~ ^https?$ ]] || exit 2
[[ -z "$predecessor" || "$predecessor" == "$dst.old.g$generation" ]] || exit 2
open_webroot_generation_state "$dst"
entry="$generation_state/$generation"
[[ -d "$entry" && ! -L "$entry" ]] || exit 2
marker="shared-deploy-$generation-$beacon.txt"
path="$dst/.well-known/$marker"
expected="$generation-$beacon"
webroot_generation_is_live "$dst" "$generation" || exit 2
revision_file=
trap 'if [[ -n "$revision_file" ]]; then rm -f -- "$revision_file"; fi' EXIT
if ! [[ -f "$path" && ! -L "$path" ]] || ! cmp -s -- "$path" <(printf '%s' "$expected") ||
  ! revision_file="$(mktemp)" ||
  ! code="$(curl --disable --no-location --proto '=https' --fail --silent --show-error \
    --max-time 20 --max-filesize 1024 --output "$revision_file" --write-out '%{http_code}' \
    --url "https://$domain/.well-known/$marker")" ||
  [[ "$code" != 200 ]] || ! cmp -s -- "$revision_file" <(printf '%s' "$expected"); then
  echo "::error::Public verification did not return this deployment marker." >&2
  rollback_and_verify_webroot "$dst" "$predecessor" "$generation" "$domain" "$scheme"
  exit 1
fi

if ! code="$(curl --disable --no-location --proto '=https' --fail --silent --show-error \
    --max-time 20 --max-filesize 1024 --output "$revision_file" --write-out '%{http_code}' \
    --url "https://$domain/SOURCE_COMMIT")" ||
  [[ "$code" != 200 ]] || ! cmp -s -- "$revision_file" <(printf '%s\n' "$release_sha"); then
  echo "::error::Public SOURCE_COMMIT did not match the expected full source revision." >&2
  rollback_and_verify_webroot "$dst" "$predecessor" "$generation" "$domain" "$scheme"
  exit 1
fi

# An empty directory is an atomic verification record. Never mark before the
# successful public readback after a successful purge or a configured skip.
if [[ ! -d "$entry/verified" ]]; then
  mkdir -- "$entry/verified"
fi
[[ ! -L "$entry/verified" ]] || exit 2
printf 'Public SOURCE_COMMIT verified: %s\n' "$(cat -- "$revision_file")"
