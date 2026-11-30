#!/usr/bin/env bash
set -euo pipefail

domain="${1:-}"
scheme="${2:-}"
expected="${3:-}"
if [[ ! "$domain" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ||
      ! "$scheme" =~ ^https?$ || ( "$expected" != --health && ! "$expected" =~ ^[0-9a-f]{40}$ ) ]]; then
  echo "::error::Invalid origin revision probe parameters." >&2
  exit 1
fi

origin_healthy() {
  local url="$scheme://$domain/" response status redirect port attempt
  for ((attempt=0; attempt<4; attempt++)); do
    port=80
    if [[ "$url" == https:* ]]; then port=443; fi
    response="$(curl --disable --no-location --globoff --noproxy '*' --proto '=http,https' --insecure \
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

if [[ "$expected" == --health ]]; then
  origin_healthy
  exit
fi

marker="$(mktemp)"
trap 'rm -f -- "$marker"' EXIT
probe() {
  curl --disable -fsSk --noproxy '*' --max-redirs 0 \
    --connect-timeout 5 --max-time 15 --max-filesize 65536 \
    --resolve "${domain}:80:127.0.0.1" --resolve "${domain}:443:127.0.0.1" \
    -o "$marker" -w '%{http_code}' -- "${1}://${domain}/SOURCE_COMMIT"
}
code="$(probe "$scheme")" || code=
if [[ "$scheme" == http && "$code" =~ ^30[12378]$ ]]; then
  # Probe the same origin over HTTPS. Never follow a server-supplied location.
  code="$(probe https)" || code=
fi
if [[ "$code" != 200 ]] || ! cmp -s -- "$marker" <(printf '%s\n' "$expected"); then
  echo "::error::Origin did not serve the expected full source revision." >&2
  exit 1
fi
