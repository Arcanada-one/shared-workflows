#!/usr/bin/env bash
# Host-local ordering for archive retirement and public-confirmation records.
open_webroot_generation_state() {
  local parent="${1%/*}" name="${1##*/}"
  if ! [[ "$name" =~ ^[A-Za-z0-9._-]+$ && "$name" != . && "$name" != .. ]] ||
    ! [[ -d "$parent" && ! -L "$parent" ]]; then
    echo "::error::Unsafe webroot for generation tracking." >&2
    return 2
  fi
  generation_state="$parent/.$name.deploy-generations"
  (umask 077; mkdir -p -- "$generation_state") || return
  [[ -d "$generation_state" && ! -L "$generation_state" ]] || return 2
  exec {generation_lock}<"$generation_state"
  flock -x "$generation_lock"
}

allocate_webroot_generation() {
  local entry index highest=0
  for entry in "$generation_state/"*; do
    index="${entry##*/}"
    [[ "$index" =~ ^[0-9]{16}$ ]] || continue
    [[ -d "$entry" && ! -L "$entry" ]] || return 2
    if (( 10#$index > highest )); then highest=$((10#$index)); fi
  done
  (( highest < 9999999999999999 )) || return 2
  printf -v generation '%016d' "$((highest + 1))"
  (umask 077; mkdir -- "$generation_state/$generation")
}

rollback_webroot_generation() {
  local dst="$1" predecessor="$2" generation="$3" marker="$4"
  [[ "$generation" =~ ^[0-9]{16}$ && "$marker" =~ ^shared-deploy-$generation-[A-Za-z0-9]{8}\.txt$ ]] || return 2
  # Only undo the still-live attempt that failed verification.
  [[ -f "$dst/.well-known/$marker" && ! -L "$dst/.well-known/$marker" ]] || return 2
  if [[ -n "$predecessor" ]]; then
    [[ "$predecessor" == "$dst.old.g$generation" && -d "$predecessor" && ! -L "$predecessor" ]] || return 2
  fi
  local failed="$dst.broken.g$generation"
  [[ ! -e "$failed" && ! -L "$failed" ]] || return 2
  mv -T -- "$dst" "$failed" || return
  if [[ -n "$predecessor" ]]; then
    mv -T -- "$predecessor" "$dst"
  fi
}
