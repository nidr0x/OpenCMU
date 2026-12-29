#!/usr/bin/env python3
"""Check that JS files stay valid ES5 for the CMU's Opera/Presto engine.

Strips line comments, block comments, and quoted strings (preserving newlines),
then rejects common ES6+ syntax and unbalanced delimiters. When ``node`` is
available on PATH, also runs ``node --check`` on each file.
"""

import re
import shutil
import subprocess
import sys
from pathlib import Path

ES6_PATTERNS = (
    (re.compile(r"`"), "template literal (ES6+)"),
    (re.compile(r"=>"), "arrow function (ES6+)"),
    (re.compile(r"\.\.\."), "spread/rest operator (ES6+)"),
    (re.compile(r"\b(const|let|class|async|await|import|export)\b"), "ES6+ keyword"),
    (re.compile(r"\bfor\s*\([^;)]*\bof\b"), "for...of loop (ES6+)"),
)

OPEN_TO_CLOSE = {"(": ")", "[": "]", "{": "}"}
CLOSE_TO_OPEN = {")": "(", "]": "[", "}": "{"}


def strip_strings_and_comments(src: str) -> str:
    """Replace comments and quoted string contents with spaces, keeping newlines."""
    out = []
    i = 0
    n = len(src)
    while i < n:
        ch = src[i]
        nxt = src[i + 1] if i + 1 < n else ""
        if ch == "/" and nxt == "/":
            out.append("  ")
            i += 2
            while i < n and src[i] != "\n":
                out.append(" ")
                i += 1
        elif ch == "/" and nxt == "*":
            out.append("  ")
            i += 2
            while i < n:
                if src[i] == "*" and i + 1 < n and src[i + 1] == "/":
                    out.append("  ")
                    i += 2
                    break
                out.append("\n" if src[i] == "\n" else " ")
                i += 1
        elif ch in ("'", '"'):
            quote = ch
            out.append(" ")
            i += 1
            while i < n:
                c = src[i]
                if c == "\\" and i + 1 < n:
                    out.append(" ")
                    out.append("\n" if src[i + 1] == "\n" else " ")
                    i += 2
                    continue
                if c == quote:
                    out.append(" ")
                    i += 1
                    break
                out.append("\n" if c == "\n" else " ")
                i += 1
        else:
            out.append(ch)
            i += 1
    return "".join(out)


def check_delimiters(path: str, stripped: str) -> list[str]:
    errors = []
    stack = []
    line = 1
    for ch in stripped:
        if ch == "\n":
            line += 1
        elif ch in OPEN_TO_CLOSE:
            stack.append((ch, line))
        elif ch in CLOSE_TO_OPEN:
            if not stack or stack[-1][0] != CLOSE_TO_OPEN[ch]:
                errors.append(f"{path}:{line}: unmatched '{ch}'")
            else:
                stack.pop()
    for ch, open_line in stack:
        errors.append(f"{path}:{open_line}: unclosed '{ch}'")
    return errors


def check_file(path_str: str, node_bin: str | None) -> list[str]:
    path = Path(path_str)
    if not path.is_file():
        return [f"{path_str}: file not found"]

    src = path.read_text(encoding="utf-8")
    stripped = strip_strings_and_comments(src)
    errors = []

    for lineno, line in enumerate(stripped.splitlines(), start=1):
        for pattern, label in ES6_PATTERNS:
            match = pattern.search(line)
            if match:
                errors.append(f"{path_str}:{lineno}: {label}: {match.group(0)!r}")

    errors.extend(check_delimiters(path_str, stripped))

    if node_bin:
        proc = subprocess.run(
            [node_bin, "--check", path_str],
            capture_output=True,
            text=True,
        )
        if proc.returncode != 0:
            msg = (proc.stderr or proc.stdout).strip().splitlines()
            detail = msg[0] if msg else "syntax error"
            errors.append(f"{path_str}: node --check failed: {detail}")

    return errors


def main(argv: list[str]) -> int:
    if not argv:
        print("usage: check-es5.py FILE [FILE...]", file=sys.stderr)
        return 1

    node_bin = shutil.which("node")
    all_errors = []
    for path_str in argv:
        all_errors.extend(check_file(path_str, node_bin))

    if all_errors:
        for err in all_errors:
            print(err, file=sys.stderr)
        return 1

    print(f"es5: ok ({len(argv)} files)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
