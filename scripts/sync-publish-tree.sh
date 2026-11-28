#!/usr/bin/env bash
set -euo pipefail

if [[ $# -ne 2 ]]; then
  echo "usage: sync-publish-tree.sh SOURCE DESTINATION" >&2
  exit 2
fi

source_dir="$1"
destination="$2"
[[ -d "$source_dir" ]] || { echo "source directory not found: $source_dir" >&2; exit 2; }

# Directories that are never copied, at any depth. This one list drives both the
# dot-entry guard and rsync, so the guard judges exactly what would be published.
never_published=(
  node_modules .git .github .shared-workflows .cache .npm .pnpm-store
  __pycache__ .pytest_cache .venv
)

# Dot-entry guard. Refuse to publish any entry whose name starts with "." — a
# worktree's .git FILE, .env.example, .gitignore, tool directories, .DS_Store.
# The one exception is a real directory named .well-known; dot names inside it
# are still refused. Names are printed, contents never. Runs before anything is
# written to DESTINATION.
root="$source_dir"
while [[ "$root" == */ && "$root" != "/" ]]; do root="${root%/}"; done
if [[ -L "$root" ]]; then
  # find would not enter the link while rsync "$root/" would copy its target.
  echo "::error::publish source is a symbolic link — refusing to publish" >&2
  exit 1
fi

skip=()
for name in "${never_published[@]}"; do
  if (( ${#skip[@]} )); then skip+=(-o); fi
  skip+=(-name "$name")
done

listing="$(mktemp)"
trap 'rm -f -- "$listing"' EXIT
# LC_ALL=C: a name that is not valid UTF-8 must still match '.*'.
if ! LC_ALL=C find "$root/." -mindepth 1 \
  \( -type d \( "${skip[@]}" \) -prune \) -o \
  \( -type d -name .well-known \) -o \
  \( -name '.*' -prune -print0 \) >"$listing"; then
  echo "::error::could not read the whole publish tree — refusing to publish" >&2
  exit 1
fi

if [[ -s "$listing" ]]; then
  echo "::error::publish tree holds dot-named entries; only a .well-known/ directory is allowed — refusing to publish" >&2
  while IFS= read -r -d '' entry; do
    relative="${entry#"$root"/./}"
    if [[ -d "$entry" && ! -L "$entry" ]]; then relative+="/"; fi
    # %q keeps a newline or "::" in a file name from becoming a workflow command.
    printf 'refused: %q\n' "$relative" >&2
  done <"$listing"
  exit 1
fi

excludes=()
for name in "${never_published[@]}"; do
  excludes+=("--exclude=$name/")
done

rsync -a --delete "${excludes[@]}" "${source_dir%/}/" "${destination%/}/"
