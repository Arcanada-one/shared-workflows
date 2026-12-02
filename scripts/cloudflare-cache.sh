#!/usr/bin/env bash
set +ax
set -euo pipefail
unset CF_API_TOKEN OPSBOT_KEY cf_token opsbot_key

operation="$1"
zone_mode="${CLOUDFLARE_ZONE:-auto}"
mode="${CLOUDFLARE_PURGE_MODE:-required}"

if [ "$operation" = lookup ]; then
  case "$mode" in
    required|optional|off) ;;
    *) echo "::error::cloudflare_purge must be required, optional or off." >&2; exit 1 ;;
  esac
  case "$zone_mode" in
    auto|none) ;;
    *) echo "::error::cloudflare_zone must be auto or none." >&2; exit 1 ;;
  esac
  if [ "$zone_mode" = none ] && [ "$mode" = required ]; then
    echo "::error::cloudflare_zone=none is incompatible with cloudflare_purge=required." >&2
    exit 1
  fi
  if [ "$mode" = off ] || [ "$zone_mode" = none ]; then
    echo "NOTE: Cloudflare cache purge skipped by configuration."
    exit 0
  fi
fi

if ! command -v jq >/dev/null 2>&1; then
  echo "::error::jq is required for the Cloudflare cache step and was not found on this runner." >&2
  exit 1
fi

if ! cf_token="$(jq -ser 'select(length == 1) | .[0] | strings | select(test("\\A[A-Za-z0-9_-]*\\z"))' 2>/dev/null)"; then
  echo "::error::CF_API_TOKEN has an invalid format." >&2
  exit 1
fi
if [ -z "$cf_token" ]; then
  if [ "$operation" = lookup ] && [ "$mode" = optional ]; then
    echo "NOTE: CF_API_TOKEN is not set — skipping optional Cloudflare cache purge."
    exit 0
  fi
  echo "::error::CF_API_TOKEN is required for Cloudflare purge. Forward it from the caller." >&2
  exit 1
fi

cloudflare_request() (
  local raw response
  raw="$(mktemp)" || exit 1
  trap 'rm -f -- "$raw"' EXIT
  curl --disable --config - -fsS --max-redirs 0 --max-filesize 1048576 \
    --write-out '\n%{http_code}' "$@" \
    < <(printf 'header = "Authorization: Bearer %s"\n' "$cf_token") > "$raw" || exit 1
  # Compare raw bytes before Bash can silently remove NUL bytes.
  if ! cmp -s -- "$raw" <(LC_ALL=C tr -d '\000' < "$raw"); then
    echo "::error::Cloudflare returned invalid response bytes." >&2
    exit 1
  fi
  response="$(cat -- "$raw")" || exit 1
  if [ "${response##*$'\n'}" != 200 ]; then
    echo "::error::Cloudflare did not return HTTP 200." >&2
    exit 1
  fi
  printf '%s\n' "${response%$'\n'*}"
)

case "$operation" in
  lookup)
    if ! zones_resp="$(cloudflare_request --max-time 20 --get \
      --data-urlencode "name=$DOMAIN" "https://api.cloudflare.com/client/v4/zones")"; then
      echo "::error::Cloudflare zone lookup request failed." >&2
      exit 1
    fi
    if ! zone="$(jq -ser --arg domain "$DOMAIN" '
      select(length == 1) | .[0]
      | select(.success == true and (.result | type) == "array") | .result
      | if length == 0 then ""
        elif length == 1 then .[0]
          | select((.name | strings | ascii_downcase) == ($domain | ascii_downcase))
          | .id | strings | select(test("\\A[0-9a-f]{32}\\z"))
        else empty
        end
    ' 2>/dev/null <<< "$zones_resp")"; then
      echo "::error::Cloudflare zone lookup did not report success and an unambiguous zone result matching the requested domain." >&2
      exit 1
    fi
    if [ -z "$zone" ]; then
      if [ "$mode" = required ]; then
        echo "::error::Cloudflare zone lookup returned no zone in required mode." >&2
        exit 1
      fi
      echo "NOTE: Cloudflare zone lookup returned no zone — skipping optional purge."
      exit 0
    fi
    printf 'zone=%s\n' "$zone" >> "$GITHUB_OUTPUT"
    ;;
  purge)
    zone="${CLOUDFLARE_ZONE_ID:-}"
    if ! [[ "$zone" =~ ^[0-9a-f]{32}$ ]]; then
      echo "::error::Cloudflare purge requires a validated zone from preflight." >&2
      exit 1
    fi
    echo "Purging Cloudflare cache for $DOMAIN (zone $zone) ..."
    resp="$(cloudflare_request --max-time 30 -X POST \
      "https://api.cloudflare.com/client/v4/zones/${zone}/purge_cache" \
      -H "Content-Type: application/json" \
      --data '{"purge_everything":true}')"
    if ! jq -se 'length == 1 and .[0].success == true' >/dev/null 2>&1 <<< "$resp"; then
      echo "::error::Cloudflare cache purge did not report success." >&2
      exit 1
    fi
    echo "Cloudflare cache purged (purge_everything)."
    ;;
  *)
    echo "::error::unknown Cloudflare cache operation." >&2
    exit 1
    ;;
esac
