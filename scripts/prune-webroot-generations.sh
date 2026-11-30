#!/usr/bin/env bash
set -euo pipefail

webroot="${1:-}"
parent="${WEBROOT_PARENT:-/var/www}"
retain="${RETAIN_GENERATIONS:-2}"
preserve="${PRESERVE_GENERATION:-}"

if [[ -z "$webroot" || "$webroot" == */* || "$webroot" == "." || "$webroot" == ".." ]]; then
  echo "[prune-webroot] unsafe webroot basename: ${webroot:-<empty>}" >&2
  exit 2
fi
if ! [[ "$retain" =~ ^[0-9]+$ ]] || (( retain < 1 )); then
  echo "[prune-webroot] RETAIN_GENERATIONS must be a positive integer" >&2
  exit 2
fi
[[ -d "$parent" && ! -L "$parent" ]] || { echo "[prune-webroot] unsafe parent: $parent" >&2; exit 2; }

lock_dir="$parent/.${webroot}.prune.lock"
if ! mkdir "$lock_dir" 2>/dev/null; then
  echo "[prune-webroot] another prune is active for $webroot" >&2
  exit 3
fi
trap 'rmdir "$lock_dir" 2>/dev/null || true' EXIT

source "$(dirname -- "$0")/webroot-generation.sh"
open_webroot_generation_state "$parent/$webroot"
latest_verified=
for entry in "$generation_state/"*; do
  generation="${entry##*/}"
  [[ "$generation" =~ ^[0-9]{16}$ ]] || continue
  [[ -d "$entry" && ! -L "$entry" ]] || exit 2
  if [[ -e "$entry/verified" || -L "$entry/verified" ]]; then
    [[ -d "$entry/verified" && ! -L "$entry/verified" ]] || exit 2
    if [[ -z "$latest_verified" || "$generation" > "$latest_verified" ]]; then
      latest_verified="$generation"
    fi
  fi
done

records=()
for candidate in "$parent/$webroot.old."*; do
  [[ -e "$candidate" || -L "$candidate" ]] || continue
  if [[ -L "$candidate" || ! -d "$candidate" ]]; then
    echo "[prune-webroot] refusing non-directory or symlink candidate: $candidate" >&2
    exit 2
  fi
  retirement="${candidate#"$parent/$webroot.old.g"}"
  # Legacy archives have no trusted sequence. Keep them.
  [[ "$retirement" =~ ^[0-9]{16}$ ]] || continue
  [[ -d "$generation_state/$retirement" ]] || exit 2
  records+=("$retirement")
done

if [[ -z "$latest_verified" ]]; then
  echo "[prune-webroot] no verified generation; retaining all archives"
  exit 0
fi
if (( ${#records[@]} <= retain )); then
  echo "[prune-webroot] retaining all sequenced archives"
  exit 0
fi

export LC_ALL=C
mapfile -t sorted < <(printf '%s\n' "${records[@]}" | sort -r)
for (( index=retain; index<${#sorted[@]}; index++ )); do
  retirement="${sorted[index]}"
  # A generation was archived by a later attempt. Its retirement sequence is
  # strictly greater than its own. The strict comparison conservatively also
  # protects the immediate predecessor of the most recently verified attempt.
  [[ "$retirement" < "$latest_verified" ]] || continue
  # Only this retirement attempt's verification releases its predecessor.
  [[ -d "$generation_state/$retirement/verified" ]] || continue
  candidate="$parent/$webroot.old.g$retirement"
  [[ "$candidate" != "$preserve" ]] || continue
  rm -rf -- "$candidate"
  echo "[prune-webroot] removed $candidate"
done
echo "[prune-webroot] retained unresolved and recent archives"
