#!/usr/bin/env bash
set -euo pipefail

if [[ $# -ne 2 ]]; then
  echo "usage: sync-publish-tree.sh SOURCE DESTINATION" >&2
  exit 2
fi

source_dir="$1"
destination="$2"
[[ -d "$source_dir" ]] || { echo "source directory not found: $source_dir" >&2; exit 2; }

refuse() {
  echo "::error::$1 — refusing to publish" >&2
  exit 1
}

# without_trailing_slashes PATH: "dir//" -> "dir"; "/" stays.
without_trailing_slashes() {
  local path="$1"
  while [[ "$path" == */ && "$path" != "/" ]]; do path="${path%/}"; done
  printf '%s' "$path"
}

root="$(without_trailing_slashes "$source_dir")"
staging="$(without_trailing_slashes "$destination")"

# find would not enter a link while rsync "$root/" would copy its target.
[[ ! -L "$root" ]] || refuse "publish source is a symbolic link"

# The destination is a staging directory of this run only: absent, or an empty
# real directory. rsync --delete keeps excluded names that are already there, so
# leftovers in a reused directory would be published.
[[ ! -L "$staging" ]] || refuse "staging path is a symbolic link"
if [[ -e "$staging" ]]; then
  [[ -d "$staging" ]] || refuse "staging path is not a directory"
  first_entry="$(find "$staging/." -mindepth 1 -print -quit)" || refuse "could not read the staging directory"
  [[ -z "$first_entry" ]] || refuse "staging directory is not empty"
fi

# Directories that are never copied, at any depth. This one list drives both the
# scan of the source and rsync.
never_published=(
  node_modules .git .github .shared-workflows .cache .npm .pnpm-store
  __pycache__ .pytest_cache .venv
)

listing="$(mktemp)"
trap 'rm -f -- "$listing"' EXIT

# scan_tree WHAT DIRECTORY [find-expression-to-skip...]
# Refuses every symbolic link, and every entry whose name starts with "." except
# a real directory named .well-known (dot names inside it are still refused).
# Links are never followed. Relative paths are printed, never contents or link
# targets. A scan that cannot read the whole tree refuses too.
scan_tree() {
  local what="$1" tree="$2" entry relative
  shift 2
  # LC_ALL=C: a name that is not valid UTF-8 must still match '.*'.
  if ! LC_ALL=C find "$tree/." -mindepth 1 \
    "$@" \
    \( -type d -name .well-known \) -o \
    \( \( -name '.*' -o -type l \) -prune -print0 \) >"$listing"; then
    refuse "could not read the whole $what"
  fi
  [[ -s "$listing" ]] || return 0
  echo "::error::$what holds dot-named entries or symbolic links; only a .well-known/ directory may be dot-named — refusing to publish" >&2
  while IFS= read -r -d '' entry; do
    relative="${entry#"$tree"/./}"
    # %q keeps a newline or "::" in a file name from becoming a workflow command.
    if [[ -L "$entry" ]]; then
      printf 'refused: %q (symbolic link)\n' "$relative" >&2
    elif [[ -d "$entry" ]]; then
      printf 'refused: %q\n' "$relative/" >&2
    else
      printf 'refused: %q\n' "$relative" >&2
    fi
  done <"$listing"
  exit 1
}

skip=()
excludes=()
for name in "${never_published[@]}"; do
  if (( ${#skip[@]} )); then skip+=(-o); fi
  skip+=(-name "$name")
  excludes+=("--exclude=$name/")
done

# Early, readable refusal on the source, before anything is created. The
# directories that are never copied are skipped here.
scan_tree "publish source" "$root" '(' -type d '(' "${skip[@]}" ')' -prune ')' -o

rsync -a --delete "${excludes[@]}" "${source_dir%/}/" "${staging}/"

# The binding check: the staged tree is what becomes live. Nothing is skipped, so
# it also shows that the never-copied directories with dot names did not arrive,
# and it catches anything that appeared after the source was scanned.
scan_tree "staged tree" "$staging"
