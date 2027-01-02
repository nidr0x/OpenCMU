#!/bin/sh
# shellcheck disable=SC1090,SC1091
# OpenCMU smoke test runner. Runs suites against a temporary fake root.
# Usage: sh tests/smoke.sh [suite ...] (e.g. 01-core 03-ops)
set -eu

ROOT_DIR=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
. "$ROOT_DIR/tests/lib.sh"

if [ $# -eq 0 ]; then
  for suite in "$ROOT_DIR"/tests/suites/*.sh; do
    [ -f "$suite" ] || continue
    . "$suite"
  done
else
  for name in "$@"; do
    suite="$ROOT_DIR/tests/suites/${name%.sh}.sh"
    [ -f "$suite" ] || fail "unknown suite: $name"
    . "$suite"
  done
fi

printf '\nall tests passed\n'
