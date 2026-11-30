#!/usr/bin/env python3
"""Verify the live main ref of a public source without caller credentials."""

import json
import os
import re
import subprocess
import sys


MAIN_REF = "refs/heads/main"
MAX_RESPONSE_BYTES = 65536
SHA = re.compile(r"[0-9a-f]{40}")
REPOSITORY = re.compile(r"[A-Za-z0-9][A-Za-z0-9-]{0,38}/[A-Za-z0-9_.-]{1,100}")


def unique_members(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise ValueError("Duplicate JSON member")
        result[key] = value
    return result


def reject_constant(_):
    raise ValueError("Nonstandard JSON constant")


def read_main(repository):
    response = subprocess.run(
        [
            "curl", "--disable", "--proto", "=https", "--max-redirs", "0",
            "--connect-timeout", "5", "--max-time", "15",
            "--max-filesize", str(MAX_RESPONSE_BYTES), "--silent", "--fail",
            "--header", "Accept: application/vnd.github+json",
            "--header", "Cache-Control: no-cache", "--write-out", "\n%{http_code}",
            "--url", f"https://api.github.com/repos/{repository}/git/ref/heads/main",
        ],
        check=True, stdout=subprocess.PIPE, timeout=16,
    ).stdout
    body, _, status = response.rpartition(b"\n")
    if status != b"200" or len(body) > MAX_RESPONSE_BYTES:
        raise ValueError("Public ref requires a direct HTTP 200")
    ref = json.loads(body.decode("utf-8"), object_pairs_hook=unique_members, parse_constant=reject_constant)
    commit = ref["object"]
    sha = commit["sha"]
    if ref["ref"] != MAIN_REF or commit["type"] != "commit" or not isinstance(sha, str) or not SHA.fullmatch(sha):
        raise ValueError("Invalid public main ref")
    return sha


def main(repository, expected, event):
    if (
        not REPOSITORY.fullmatch(repository)
        or repository.split("/")[1] in (".", "..")
        or not SHA.fullmatch(expected)
        or event not in ("push", "workflow_dispatch")
    ):
        sys.exit("::error::Public freshness requires a valid repository, explicit full source SHA and supported event.")
    try:
        tip = read_main(repository)
    except (OSError, subprocess.SubprocessError, ValueError, RecursionError, KeyError, TypeError):
        sys.exit("::error::Could not verify the live public source main ref.")
    if tip == expected:
        print("true")
    elif event == "push":
        print("Public source main has advanced. Skipping superseded push.", file=sys.stderr)
        print("false")
    else:
        sys.exit("::error::Refusing a stale public source for manual deployment.")


if __name__ == "__main__":
    main(*sys.argv[1:], os.environ.get("GITHUB_EVENT_NAME", ""))
