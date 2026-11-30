#!/usr/bin/env bash
set -euo pipefail

domain="${1:-}"
scheme="${2:-}"
expected="${3:-}"
if [[ ! "$domain" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ||
      ! "$scheme" =~ ^https?$ || ! "$expected" =~ ^[0-9a-f]{40}$ ]]; then
  echo "::error::Invalid origin revision probe parameters." >&2
  exit 1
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
