#!/usr/bin/env bats

setup() {
  export PATH_FIXTURE="$BATS_TEST_TMPDIR/bin"
  export REQUEST_TRACE="$BATS_TEST_TMPDIR/request"
  export WEBROOT_FIXTURE="$BATS_TEST_TMPDIR/webroot"
  mkdir "$PATH_FIXTURE" "$WEBROOT_FIXTURE"
  printf 'original\n' > "$WEBROOT_FIXTURE/index.html"
  PREFLIGHT="$BATS_TEST_TMPDIR/preflight.sh"
  python3 - "$BATS_TEST_DIRNAME/../.github/workflows/deploy-static-site.yml" <<'PY' > "$PREFLIGHT"
from pathlib import Path
import sys
import yaml

workflow = yaml.load(Path(sys.argv[1]).read_text(), Loader=yaml.BaseLoader)
steps = workflow["jobs"]["deploy"]["steps"]
preflight = [step for step in steps if step.get("name") == "Preflight Python 3"]
assert len(preflight) == 1 and steps[0] == preflight[0]
assert "env" not in preflight[0]
print(preflight[0]["run"], end="")
PY
  cat >> "$PREFLIGHT" <<'SH'
printf 'request\n' > "$REQUEST_TRACE"
printf 'changed\n' > "$WEBROOT_FIXTURE/index.html"
SH
}

@test "missing Python fails before any request or webroot change" {
  run /bin/bash -c 'PATH="$PATH_FIXTURE" /bin/bash "$1"' _ "$PREFLIGHT"
  [ "$status" -eq 1 ]
  [[ "$output" == *"python3 >= 3.6 is required on the site deploy runner."* ]]
  [ ! -e "$REQUEST_TRACE" ]
  [ "$(cat "$WEBROOT_FIXTURE/index.html")" = original ]
}

@test "an interpreter below the minimum fails before the request" {
  printf '#!/bin/bash\nexit 1\n' > "$PATH_FIXTURE/python3"
  chmod +x "$PATH_FIXTURE/python3"
  run /bin/bash -c 'PATH="$PATH_FIXTURE" /bin/bash "$1"' _ "$PREFLIGHT"
  [ "$status" -eq 1 ]
  [ ! -e "$REQUEST_TRACE" ]
  [ "$(cat "$WEBROOT_FIXTURE/index.html")" = original ]
}

@test "a supported Python reaches the following deployment phase" {
  ln -s "$(command -v python3)" "$PATH_FIXTURE/python3"
  run /bin/bash -c 'PATH="$PATH_FIXTURE" /bin/bash "$1"' _ "$PREFLIGHT"
  [ "$status" -eq 0 ]
  [ "$(cat "$REQUEST_TRACE")" = request ]
  [ "$(cat "$WEBROOT_FIXTURE/index.html")" = changed ]
}
