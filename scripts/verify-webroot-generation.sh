#!/usr/bin/env bash
set -euo pipefail

source "$(dirname -- "$0")/webroot-generation.sh"
operation="$1"
domain="$2"
scheme="$3"
webroot="$4"
generation="$5"
beacon="$6"
sha="$7"
predecessor="$8"
dst="${WEBROOT_PARENT:-/var/www}/$webroot"
[[ "$domain" =~ ^[A-Za-z0-9][A-Za-z0-9.-]*$ && "$generation" =~ ^[0-9]{16}$ &&
   "$beacon" =~ ^[A-Za-z0-9]{8}$ && "$sha" =~ ^[0-9a-f]{40}$ && "$scheme" =~ ^https?$ ]] || exit 2
open_webroot_generation_state "$dst"
entry="$generation_state/$generation"
[[ -d "$entry" && ! -L "$entry" ]] || exit 2
marker="shared-deploy-$generation-$beacon.txt"
path="$dst/.well-known/$marker"
[[ -z "$predecessor" || "$predecessor" == "$dst.old.g$generation" ]] || exit 2

origin_request() {
  local protocol="$1" resource="$2" max_size="$3" port=80
  if [[ "$protocol" == https ]]; then port=443; fi
  # The origin uses a private certificate. Bypass proxies and DNS, and never
  # follow a Location header. HTTP may upgrade only to the same fixed origin.
  curl --disable --no-location --noproxy '*' --proto "=$protocol" --insecure \
    --resolve "$domain:$port:127.0.0.1" --silent --show-error \
    --max-time 15 --max-filesize "$max_size" --write-out '\n%{http_code}' \
    --url "$protocol://$domain$resource" | LC_ALL=C tr '\000' '?'
}

origin_read() {
  local resource="$1" max_size="$2" response
  response="$(origin_request "$scheme" "$resource" "$max_size")" || return 1
  if [[ "$scheme" == http && "${response##*$'\n'}" =~ ^30[1278]$ ]]; then
    response="$(origin_request https "$resource" "$max_size")" || return 1
  fi
  printf '%s' "$response"
}

origin_healthy() {
  local url="$scheme://$domain/" response status redirect port attempt
  for ((attempt=0; attempt<4; attempt++)); do
    port=80
    if [[ "$url" == https:* ]]; then port=443; fi
    response="$(curl --disable --no-location --noproxy '*' --proto '=http,https' --insecure \
      --resolve "$domain:$port:127.0.0.1" --silent --show-error \
      --max-time 10 --output /dev/null --write-out '%{http_code}\n%{redirect_url}' \
      --url "$url")" || return 1
    status="${response%%$'\n'*}"
    if [[ "$status" =~ ^2[0-9]{2}$ ]]; then return 0; fi
    redirect="${response#*$'\n'}"
    [[ "$status" =~ ^30[12378]$ ]] || return 1
    if [[ "$redirect" == "https://$domain/"* ||
          ( "$url" == http:* && "$redirect" == "http://$domain/"* ) ]]; then
      url="$redirect"
    else
      return 1
    fi
  done
  return 1
}

matches_sha() {
  # Curl callers replace NULs before Bash can silently drop them.
  [[ "${1##*$'\n'}" == 200 && "${1%$'\n'*}" == "$2" ]]
}

restore_origin() {
  local record restored_inode restored_entry='' name restored_sha response candidate
  if [[ -z "$predecessor" ]]; then
    echo '::error::No predecessor is available for rollback.' >&2
    return 1
  fi
  [[ -f "$entry/inode" && ! -L "$entry/inode" ]] || return 1
  rollback_webroot_generation "$dst" "$predecessor" "$(cat -- "$entry/inode")" || return
  restored_inode="$(stat -c '%d:%i' -- "$dst")" || return
  for record in "$generation_state"/[0-9]*/inode; do
    [[ -f "$record" && ! -L "$record" ]] || continue
    if [[ "$(cat -- "$record")" == "$restored_inode" ]]; then
      restored_entry="${record%/inode}"
    fi
  done
  if [[ -n "$restored_entry" ]]; then
    record="$restored_entry/candidate"
    [[ -f "$record" && ! -L "$record" ]] || return 1
    read -r name restored_sha < "$record" || return
    [[ "$name" =~ ^shared-deploy-${restored_entry##*/}-[A-Za-z0-9]{8}\.txt$ &&
       "$restored_sha" =~ ^[0-9a-f]{40}$ ]] || return 1
    candidate="$dst/.well-known/$name"
    if [[ -f "$candidate" && ! -L "$candidate" && -r "$candidate" ]] &&
      cmp -s -- "$candidate" <(printf '%s' "$restored_sha") &&
      origin_healthy && response="$(origin_read "/.well-known/$name" 1024)" &&
      matches_sha "$response" "$restored_sha"; then
      echo "Restored origin SHA verified: $restored_sha"
      return 0
    fi
    echo '::error::Rollback restored the archive but the origin SHA did not match.' >&2
    return 1
  fi
  # Releases installed before full-SHA markers have no comparable SHA.
  if origin_healthy; then
    echo 'Restored legacy origin responded successfully; predecessor SHA NOT_MEASURED.'
    return 0
  fi
  echo '::error::Rollback restored the legacy archive but origin health did not pass.' >&2
  return 1
}

case "$operation" in
  origin)
    if [[ -f "$path" && ! -L "$path" && -r "$path" ]] &&
      cmp -s -- "$path" <(printf '%s' "$sha") &&
      origin_healthy &&
      response="$(origin_read "/.well-known/$marker" 1024)" && matches_sha "$response" "$sha"; then
      echo "Origin deployment SHA verified: $sha"
      exit 0
    fi
    echo '::error::Origin health or SHA readback failed; restoring the predecessor.' >&2
    ;;
  public)
    if [[ -f "$path" && ! -L "$path" && -r "$path" ]] &&
      cmp -s -- "$path" <(printf '%s' "$sha") &&
      response="$(curl --disable --no-location --proto '=https' --fail --silent --show-error \
        --max-time 20 --max-filesize 1024 --write-out '\n%{http_code}' \
        --url "https://$domain/.well-known/$marker" | LC_ALL=C tr '\000' '?')" && matches_sha "$response" "$sha"; then
      # Record verification only after the public readback that follows purge.
      [[ -d "$entry/verified" ]] || mkdir -- "$entry/verified"
      [[ ! -L "$entry/verified" ]] || exit 2
      echo "Public deployment SHA verified: $sha"
      exit 0
    fi
    echo '::error::Public SHA readback failed; restoring the predecessor.' >&2
    ;;
  *) exit 2 ;;
esac

restore_origin || echo '::error::Origin rollback could not be verified.' >&2
exit 1
