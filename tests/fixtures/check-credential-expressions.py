"""Reject credential-bearing GitHub expressions in parsed shell steps."""
import re
import sys
from pathlib import Path

import yaml


EXPRESSION = re.compile(r"\$\{\{(.*?)\}\}", re.S)
CREDENTIAL_CONTEXT = re.compile(r"(?<![\w.])(?:secrets|github|env|steps|needs)\b", re.I)
CREDENTIAL_INPUT = re.compile(r"\binputs\s*(?:\.|\[)\s*['\"]?[\w-]*(?:token|secret|password|credential|(?:_|-)key)", re.I)


def steps(value, path=(), visited=None):
    if visited is None:
        visited = set()
    if not isinstance(value, (dict, list)) or id(value) in visited:
        return
    visited.add(id(value))
    if isinstance(value, dict):
        body = value.get("run")
        if isinstance(body, str):
            yield (*path, "run"), body
        entries = value.items()
    else:
        entries = enumerate(value)
    for key, child in entries:
        yield from steps(child, (*path, str(key)), visited)


def yaml_files(inputs):
    for path in inputs:
        if path.is_dir():
            yield from sorted(candidate for candidate in path.rglob("*")
                              if candidate.is_file() and candidate.suffix in {".yml", ".yaml"})
        else:
            yield path


def main():
    failed = False
    for path in yaml_files(Path(name) for name in sys.argv[1:]):
        try:
            for location, body in steps(yaml.safe_load(path.read_text(encoding="utf-8"))):
                for expression in EXPRESSION.findall(body):
                    if CREDENTIAL_CONTEXT.search(expression) or CREDENTIAL_INPUT.search(expression):
                        # Expressions may contain values that must not be echoed.
                        print(f"{path}:{'.'.join(location)}: credential expression inside run", file=sys.stderr)
                        failed = True
        except (OSError, ValueError, yaml.YAMLError):
            print(f"{path}: could not parse GitHub YAML", file=sys.stderr)
            failed = True
    return int(failed)


if __name__ == "__main__":
    sys.exit(main())
