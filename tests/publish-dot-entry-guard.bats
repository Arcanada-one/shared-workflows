#!/usr/bin/env bats
# The publish sync refuses dot-named entries (only a real .well-known/ directory may be published).
# Fixtures are built at run time: git cannot track a path named .git.

setup() {
  SYNC_SCRIPT="$BATS_TEST_DIRNAME/../scripts/sync-publish-tree.sh"
  SITE="$BATS_TEST_TMPDIR/site"
  DEST="$BATS_TEST_TMPDIR/dest"
  mkdir -p "$SITE"
  printf page > "$SITE/index.html"
}

well_known() {
  mkdir -p "$SITE/.well-known"
  printf 'Contact: mailto:security@example.com\n' > "$SITE/.well-known/security.txt"
}

sync_site() {
  run bash "$SYNC_SCRIPT" "${1:-$SITE}" "$DEST"
}

refused_with() {
  [ "$status" -eq 1 ] && [[ "$output" == *"refused: $1"* ]] && [ ! -e "$DEST" ]
}

@test "guard refuses a .git file, .env.example and a nested .arcana, and names only them" {
  well_known
  printf 'gitdir: SYNTHETIC_CONTENT_MARKER\n' > "$SITE/.git"
  printf 'KEY=SYNTHETIC_CONTENT_MARKER\n' > "$SITE/.env.example"
  mkdir -p "$SITE/assets/.arcana"
  printf SYNTHETIC_CONTENT_MARKER > "$SITE/assets/.arcana/x"
  sync_site
  refused_with ".git" \
    && refused_with ".env.example" \
    && refused_with "assets/.arcana/" \
    && [ "$(grep -c '^refused: ' <<<"$output")" -eq 3 ] \
    && [[ "$output" != *"well-known/security.txt"* ]] \
    && [[ "$output" != *"SYNTHETIC_CONTENT_MARKER"* ]]
}

@test "guard accepts a tree whose only dot entry is a .well-known directory" {
  well_known
  sync_site
  [ "$status" -eq 0 ] \
    && [ -f "$DEST/index.html" ] \
    && [ -f "$DEST/.well-known/security.txt" ]
}

@test "guard accepts .well-known below the root" {
  mkdir -p "$SITE/sub/.well-known"
  printf ok > "$SITE/sub/.well-known/assetlinks.json"
  sync_site
  [ "$status" -eq 0 ] && [ -f "$DEST/sub/.well-known/assetlinks.json" ]
}

@test "guard refuses a dot name inside .well-known" {
  well_known
  printf x > "$SITE/.well-known/.env"
  sync_site
  refused_with ".well-known/.env"
}

@test "guard refuses .well-known when it is a file" {
  printf x > "$SITE/.well-known"
  sync_site
  refused_with ".well-known"
}

@test "guard refuses .well-known when it is a symbolic link" {
  mkdir -p "$BATS_TEST_TMPDIR/outside"
  ln -s "$BATS_TEST_TMPDIR/outside" "$SITE/.well-known"
  sync_site
  refused_with ".well-known"
}

@test "guard refuses a symbolic link named like a never-published directory" {
  mkdir -p "$BATS_TEST_TMPDIR/outside"
  ln -s "$BATS_TEST_TMPDIR/outside" "$SITE/.git"
  sync_site
  refused_with ".git"
}

@test "guard refuses an ordinary symbolic link and does not follow it" {
  mkdir -p "$BATS_TEST_TMPDIR/outside"
  printf x > "$BATS_TEST_TMPDIR/outside/.env"
  ln -s "$BATS_TEST_TMPDIR/outside" "$SITE/linked"
  sync_site
  refused_with "linked (symbolic link)" \
    && [ "$(grep -c '^refused: ' <<<"$output")" -eq 1 ] \
    && [[ "$output" != *"$BATS_TEST_TMPDIR/outside"* ]]
}

@test "guard skips exactly the directories the sync never copies" {
  for name in node_modules .git .github .shared-workflows .cache .npm .pnpm-store __pycache__ .pytest_cache .venv; do
    mkdir -p "$SITE/$name" "$SITE/deep/$name"
    printf x > "$SITE/$name/.inner"
    printf x > "$SITE/deep/$name/value"
  done
  sync_site
  [ "$status" -eq 0 ] \
    && [ -f "$DEST/index.html" ] \
    && [ -z "$(find "$DEST" -name '.*' -print)" ] \
    && [ -z "$(find "$DEST" -name node_modules -print)" ]
}

@test "whatever the guard accepts is published without a dot name other than .well-known" {
  well_known
  mkdir -p "$SITE/a/b/.venv" "$SITE/a/node_modules"
  printf x > "$SITE/a/b/page.html"
  printf x > "$SITE/a/b/name.with.dots"
  sync_site
  [ "$status" -eq 0 ] && [ -z "$(find "$DEST" -mindepth 1 -name '.*' ! -name .well-known -print)" ]
}

@test "guard accepts a clean publish directory that is itself dot-named" {
  mkdir -p "$BATS_TEST_TMPDIR/checkout/.publish"
  printf page > "$BATS_TEST_TMPDIR/checkout/.publish/index.html"
  run bash -c 'cd "$1" && bash "$2" ./.publish "$3"' _ "$BATS_TEST_TMPDIR/checkout" "$SYNC_SCRIPT" "$DEST"
  [ "$status" -eq 0 ] && [ -f "$DEST/index.html" ]
}

@test "guard reports paths relative to a repository-root publish directory" {
  printf x > "$SITE/.gitignore"
  run bash -c 'cd "$1" && bash "$2" ./. "$3"' _ "$SITE" "$SYNC_SCRIPT" "$DEST"
  [ "$status" -eq 1 ] && grep -qx 'refused: .gitignore' <<<"$output" && [ ! -e "$DEST" ]
}

@test "guard refuses a publish directory that is a symbolic link" {
  printf x > "$SITE/.env"
  ln -s "$SITE" "$BATS_TEST_TMPDIR/link"
  sync_site "$BATS_TEST_TMPDIR/link/"
  [ "$status" -eq 1 ] && [[ "$output" == *"symbolic link"* ]] && [ ! -e "$DEST" ]
}

@test "guard escapes a name that carries a newline and a workflow command" {
  printf x > "$SITE/.x"$'\n'"::error::injected"
  sync_site
  [ "$status" -eq 1 ] \
    && [ "$(grep -c '^refused: ' <<<"$output")" -eq 1 ] \
    && ! grep -q '^::error::injected' <<<"$output" \
    && [ ! -e "$DEST" ]
}

@test "guard sees a dot name that is not valid UTF-8" {
  printf x > "$SITE/."$'\xff'
  run env LANG=C.UTF-8 LC_ALL=C.UTF-8 bash "$SYNC_SCRIPT" "$SITE" "$DEST"
  [ "$status" -eq 1 ] && [ ! -e "$DEST" ]
}

@test "guard fails closed when the publish tree cannot be read completely" {
  mkdir -p "$BATS_TEST_TMPDIR/bin"
  printf '#!/bin/sh\nexit 1\n' > "$BATS_TEST_TMPDIR/bin/find"
  chmod +x "$BATS_TEST_TMPDIR/bin/find"
  run env PATH="$BATS_TEST_TMPDIR/bin:$PATH" bash "$SYNC_SCRIPT" "$SITE" "$DEST"
  [ "$status" -eq 1 ] && [[ "$output" == *"could not read the whole publish source"* ]] && [ ! -e "$DEST" ]
}

@test "workflow runs the guarded sync before it touches the live webroot" {
  workflow="$BATS_TEST_DIRNAME/../.github/workflows/deploy-static-site.yml"
  sync_line="$(grep -n 'scripts/sync-publish-tree.sh "./${PUBLISH_DIR}" "${next}"' "$workflow" | cut -d: -f1)"
  retire_line="$(grep -n 'mv -T -- "${dst}" "$predecessor"' "$workflow" | cut -d: -f1)"
  install_line="$(grep -n 'mv -T -- "${next}" "${dst}"' "$workflow" | cut -d: -f1)"
  [ -n "$sync_line" ] && [ -n "$retire_line" ] && [ -n "$install_line" ] \
    && [ "$sync_line" -lt "$retire_line" ] && [ "$sync_line" -lt "$install_line" ] \
    && grep -qx '          set -euo pipefail' "$workflow"
}
