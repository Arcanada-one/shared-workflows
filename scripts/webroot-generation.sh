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

webroot_generation_is_live() {
  local dst="$1" generation="$2" record inode
  [[ "$generation" =~ ^[0-9]{16}$ && -d "$dst" && ! -L "$dst" ]] || return 2
  record="$generation_state/$generation/inode"
  [[ -f "$record" && ! -L "$record" ]] || return 2
  IFS= read -r inode < "$record" || return 2
  [[ "$inode" =~ ^[0-9]+:[0-9]+$ && "$(stat -c '%d:%i' -- "$dst")" == "$inode" ]]
}

rollback_and_verify_webroot() {
  local dst="$1" predecessor="$2" generation="$3" domain="$4" scheme="$5"
  local failed="$dst.broken.g$generation" restored_inode record sha_record='' restored_sha
  webroot_generation_is_live "$dst" "$generation" || return 2
  if [[ -n "$predecessor" ]]; then
    [[ "$predecessor" == "$dst.old.g$generation" && -d "$predecessor" && ! -L "$predecessor" ]] || return 2
  fi
  [[ ! -e "$failed" && ! -L "$failed" ]] || return 2
  mv -T -- "$dst" "$failed" || return
  [[ -n "$predecessor" ]] || return 0
  if ! mv -T -- "$predecessor" "$dst"; then
    echo "::error::Could not restore the predecessor archive." >&2
    if ! mv -T -- "$failed" "$dst"; then
      echo "::error::Could not recover the live path after the failed rollback." >&2
    fi
    return 1
  fi
  restored_inode="$(stat -c '%d:%i' -- "$dst")" || return
  for record in "$generation_state"/[0-9]*/inode; do
    [[ -f "$record" && ! -L "$record" ]] || continue
    if [[ "$(cat -- "$record")" == "$restored_inode" ]]; then
      sha_record="${record%/inode}/source-sha"
    fi
  done
  local origin_helper="${BASH_SOURCE[0]%/*}/verify-site-origin-sha.sh"
  if ! bash "$origin_helper" "$domain" "$scheme" --health; then
    echo "::error::Restored origin did not pass its health check." >&2
    return 1
  fi
  if [[ -z "$sha_record" ]]; then
    echo "Restored legacy origin responded successfully; predecessor SHA NOT_MEASURED."
    return 0
  fi
  if [[ ! -f "$sha_record" || -L "$sha_record" ]] ||
    ! IFS= read -r restored_sha < "$sha_record" ||
    ! [[ "$restored_sha" =~ ^[0-9a-f]{40}$ ]] ||
    ! cmp -s -- "$sha_record" <(printf '%s\n' "$restored_sha") ||
    ! bash "$origin_helper" "$domain" "$scheme" "$restored_sha"; then
    echo "::error::Restored origin did not serve its recorded source revision." >&2
    return 1
  fi
  echo "Restored origin SHA verified: $restored_sha"
}
