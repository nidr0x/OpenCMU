#!/usr/bin/env python3
"""Validate tweak metadata files and README.md catalog consistency."""

import re
import sys
from pathlib import Path

VALID_RISKS = {"low", "medium", "high"}
VALID_BOOLS = {"0", "1"}


def parse_tweak_env(path: Path) -> dict[str, str]:
    data: dict[str, str] = {}
    for raw in path.read_text(encoding="utf-8").splitlines():
        line = raw.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        key, val = line.split("=", 1)
        key = key.strip()
        val = val.strip()
        if len(val) >= 2 and val[0] == val[-1] and val[0] in ("'", '"'):
            val = val[1:-1]
        data[key] = val
    return data


def main() -> int:
    root = Path(__file__).resolve().parent.parent
    tweaks_dir = root / "tweaks"
    readme = root / "README.md"
    errors: list[str] = []

    if not tweaks_dir.is_dir():
        print("tweaks/ directory not found", file=sys.stderr)
        return 1

    tweak_ids: set[str] = set()
    for entry in sorted(tweaks_dir.iterdir()):
        if not entry.is_dir():
            continue
        tid = entry.name
        tweak_ids.add(tid)
        for req in ("tweak.env", "apply.sh", "rollback.sh"):
            if not (entry / req).is_file():
                errors.append(f"tweaks/{tid}: missing {req}")
        env_path = entry / "tweak.env"
        if not env_path.is_file():
            continue
        meta = parse_tweak_env(env_path)
        if not meta.get("TWEAK_NAME"):
            errors.append(f"tweaks/{tid}/tweak.env: TWEAK_NAME is missing or empty")
        risk = meta.get("TWEAK_RISK", "")
        if risk not in VALID_RISKS:
            errors.append(f"tweaks/{tid}/tweak.env: invalid TWEAK_RISK={risk!r}")
        if "TWEAK_EXPERIMENTAL" in meta and meta["TWEAK_EXPERIMENTAL"] not in VALID_BOOLS:
            errors.append(
                f"tweaks/{tid}/tweak.env: invalid TWEAK_EXPERIMENTAL={meta['TWEAK_EXPERIMENTAL']!r}"
            )

    readme_text = readme.read_text(encoding="utf-8")
    in_table = False
    readme_ids: set[str] = set()
    for line in readme_text.splitlines():
        if line.strip() == "| Id | Risk | Default | What it does |":
            in_table = True
            continue
        if in_table:
            if not line.startswith("|"):
                break
            if line.startswith("| ---"):
                continue
            m = re.match(r"^\|\s*`([^`]+)`\s*\|", line)
            if m:
                readme_ids.add(m.group(1))

    for missing in sorted(tweak_ids - readme_ids):
        errors.append(f"README.md: tweak {missing!r} missing from bundled tweaks table")
    for extra in sorted(readme_ids - tweak_ids):
        errors.append(f"README.md: table lists unknown tweak {extra!r}")

    if errors:
        for err in errors:
            print(err, file=sys.stderr)
        return 1

    print(f"metadata: ok ({len(tweak_ids)} tweaks)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
