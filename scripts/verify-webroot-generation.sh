#!/usr/bin/env bash
set -euo pipefail

source "$(dirname -- "$0")/webroot-generation.sh"
domain="$1"
webroot="$2"
generation="$3"
beacon="$4"
predecessor="$5"
dst="${WEBROOT_PARENT:-/var/www}/$webroot"
[[ "$domain" =~ ^[A-Za-z0-9.-]+$ && "$generation" =~ ^[0-9]{16}$ && "$beacon" =~ ^[A-Za-z0-9]{8}$ ]] || exit 2
open_webroot_generation_state "$dst"
entry="$generation_state/$generation"
[[ -d "$entry" && ! -L "$entry" ]] || exit 2
marker="shared-deploy-$generation-$beacon.txt"
path="$dst/.well-known/$marker"
expected="$generation-$beacon"
[[ -f "$path" && ! -L "$path" && "$(cat -- "$path")" == "$expected" ]] || exit 2

if ! response="$(curl --disable --no-location --proto '=https' --fail --silent --show-error \
  --max-time 20 --max-filesize 1024 --write-out '\n%{http_code}' \
  --url "https://$domain/.well-known/$marker")" ||
  [[ "${response##*$'\n'}" != 200 || "${response%$'\n'*}" != "$expected" ]]; then
  echo "::error::Public verification did not return this deployment marker." >&2
  rollback_webroot_generation "$dst" "$predecessor" "$marker"
  exit 1
fi

# An empty directory is an atomic verification record. Never mark before the
# successful public readback. The workflow invokes this only after a real purge.
if [[ ! -d "$entry/verified" ]]; then
  mkdir -- "$entry/verified"
fi
[[ ! -L "$entry/verified" ]] || exit 2
echo "Public deployment marker verified."
