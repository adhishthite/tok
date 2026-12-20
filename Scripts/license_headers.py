#!/usr/bin/env python3
# Copyright 2026 Adhish Thite
# SPDX-License-Identifier: Apache-2.0

"""Check or add the Apache-2.0 header on tracked Swift, Python, and shell files."""

import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
COPYRIGHT = "Copyright 2026 Adhish Thite"
SPDX = "SPDX-License-Identifier: Apache-2.0"
COMMENT_PREFIX = {".swift": "// ", ".py": "# ", ".sh": "# "}


def header_lines(suffix):
    prefix = COMMENT_PREFIX[suffix]
    return [prefix + COPYRIGHT, prefix + SPDX]


def split_shebang(text):
    if text.startswith("#!"):
        first, _, rest = text.partition("\n")
        return first + "\n", rest
    return "", text


def has_header(text, suffix):
    _, body = split_shebang(text)
    return body.splitlines()[:2] == header_lines(suffix)


def with_header(text, suffix):
    if has_header(text, suffix):
        return text
    shebang, body = split_shebang(text)
    return shebang + "\n".join(header_lines(suffix)) + "\n\n" + body.lstrip("\n")


def tracked_files(include_untracked=False):
    patterns = [f"*{suffix}" for suffix in COMMENT_PREFIX]
    command = ["git", "ls-files", "-z", "--cached"]
    if include_untracked:
        command.extend(["--others", "--exclude-standard"])
    command.extend(["--", *patterns])
    output = subprocess.run(
        command,
        cwd=ROOT,
        capture_output=True,
        text=True,
        timeout=10,
        check=True,
    ).stdout
    files = []
    for line in dict.fromkeys(output.split("\0")):
        if not line:
            continue
        path = ROOT / line
        if not path.is_symlink() and path.is_file():
            files.append(path)
    return files


def main(arguments):
    write = False
    check = False
    include_untracked = False
    for arg in arguments:
        if arg == "--write" and not write:
            write = True
        elif arg == "--check" and not check:
            check = True
        elif arg == "--include-untracked" and not include_untracked:
            include_untracked = True
        else:
            print(
                "Usage: license_headers.py [--check | --write] [--include-untracked]",
                file=sys.stderr,
            )
            return 2
    if write and check:
        print(
            "Usage: license_headers.py [--check | --write] [--include-untracked]",
            file=sys.stderr,
        )
        return 2
    missing = []
    for path in tracked_files(include_untracked=include_untracked):
        text = path.read_text(encoding="utf-8")
        if has_header(text, path.suffix):
            continue
        if write:
            path.write_text(with_header(text, path.suffix), encoding="utf-8")
        missing.append(path.relative_to(ROOT))
    if write:
        print(f"Added license headers to {len(missing)} files.")
        return 0
    for path in missing:
        print(f"Missing license header: {path}", file=sys.stderr)
    if missing:
        print("Run: python3 Scripts/license_headers.py --write", file=sys.stderr)
        return 1
    if include_untracked:
        print("PASS: every tracked and untracked source file has the license header.")
    else:
        print("PASS: every tracked source file has the license header.")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
