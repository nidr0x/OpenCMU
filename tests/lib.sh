#!/bin/sh
# shellcheck disable=SC1090,SC1091,SC2034
# OpenCMU smoke test. Runs the installer against a temporary fake root.
# Never touches a real CMU or the repository's tracked files.
set -eu

ROOT_DIR=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
TMP=$(mktemp -d "${TMPDIR:-/tmp}/opencmu-test.XXXXXX")
trap 'rm -rf "$TMP"' EXIT INT TERM

FAKE="$TMP/root"
PAYLOAD="$TMP/payload"

fail() {
  printf 'FAIL: %s\n' "$*" >&2
  exit 1
}

pass() {
  printf 'ok - %s\n' "$*"
}

make_root() {
  root=$1
  mkdir -p "$root/jci"
  printf '[Info]\nJCI_SW_VER=74.00.324\n' > "$root/jci/version.ini"
}

hash() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | awk '{print $1}'
  else
    shasum -a 256 "$1" | awk '{print $1}'
  fi
}

mkdir -p "$PAYLOAD/lib"
cp "$ROOT_DIR/installer/install.sh" "$PAYLOAD/"
cp "$ROOT_DIR"/installer/lib/*.sh "$PAYLOAD/lib/"
cp "$ROOT_DIR/manifest.env" "$PAYLOAD/"
cp -R "$ROOT_DIR/tweaks" "$PAYLOAD/tweaks"
make_root "$FAKE"

# Test-only tweaks: one succeeds, one writes a file and then fails.
mkdir -p "$PAYLOAD/tweaks/60-test" "$PAYLOAD/tweaks/70-fail" "$PAYLOAD/tweaks/71-errexit"
cat > "$PAYLOAD/tweaks/60-test/tweak.env" <<'EOF'
TWEAK_NAME="Test tweak 60"
TWEAK_RISK="low"
EOF
cat > "$PAYLOAD/tweaks/60-test/apply.sh" <<'EOF'
target="$OPENCMU_ROOT/data/opencmu/test-60.txt"
record_created "$target"
backup_file "$target" >/dev/null || die "backup failed"
printf 'test-60\n' > "$target"
log "wrote $target"
EOF
cat > "$PAYLOAD/tweaks/60-test/rollback.sh" <<'EOF'
rollback_path "$OPENCMU_ROOT/data/opencmu/test-60.txt"
EOF
cat > "$PAYLOAD/tweaks/70-fail/tweak.env" <<'EOF'
TWEAK_NAME="Test tweak 70"
TWEAK_RISK="low"
EOF
cat > "$PAYLOAD/tweaks/70-fail/apply.sh" <<'EOF'
target="$OPENCMU_ROOT/data/opencmu/test-70.txt"
record_created "$target"
backup_file "$target" >/dev/null || die "backup failed"
printf 'test-70\n' > "$target"
die "intentional failure after writing"
EOF
cat > "$PAYLOAD/tweaks/70-fail/rollback.sh" <<'EOF'
rollback_path "$OPENCMU_ROOT/data/opencmu/test-70.txt"
EOF
cat > "$PAYLOAD/tweaks/71-errexit/tweak.env" <<'EOF'
TWEAK_NAME="Test tweak 71"
TWEAK_RISK="low"
EOF
# A bare failing command in the middle of apply.sh. errexit used to be
# cancelled by the || context around the subshell, so this tweak "succeeded"
# and kept writing after the failure.
cat > "$PAYLOAD/tweaks/71-errexit/apply.sh" <<'EOF'
target="$OPENCMU_ROOT/data/opencmu/test-71.txt"
record_created "$target"
backup_file "$target" >/dev/null || die "backup failed"
printf 'before-failure\n' > "$target"
false
printf 'after-failure\n' > "$target"
EOF
cat > "$PAYLOAD/tweaks/71-errexit/rollback.sh" <<'EOF'
rollback_path "$OPENCMU_ROOT/data/opencmu/test-71.txt"
EOF

run() {
  sh "$PAYLOAD/install.sh" --usb "$PAYLOAD" --root "$FAKE" "$@"
}

