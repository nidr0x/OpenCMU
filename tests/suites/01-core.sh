#!/bin/sh
# shellcheck disable=SC1090,SC1091,SC2153,SC2154
# 1. Dry run plans the tweak and writes nothing.
out=$(run)
printf '%s\n' "$out" | grep -q 'would apply: 00-example' || fail "dry run did not plan 00-example"
[ ! -e "$FAKE/data/opencmu/example-marker.txt" ] || fail "dry run wrote the marker"
[ ! -d "$FAKE/data/opencmu/state" ] || fail "dry run created the state directory"
pass "dry run writes nothing"

# 2. Apply creates the marker, the receipt, and the backup.
run --apply >/dev/null
MARKER="$FAKE/data/opencmu/example-marker.txt"
RECEIPT="$FAKE/data/opencmu/state/receipt.env"
[ -f "$MARKER" ] || fail "apply did not create the marker"
[ -f "$RECEIPT" ] || fail "apply did not write the receipt"
. "$RECEIPT"
[ "$TWEAKS" = "00-example" ] || fail "receipt has wrong tweak list: $TWEAKS"
[ -d "$BACKUP_DIR" ] || fail "backup directory missing: $BACKUP_DIR"
pass "apply writes marker, receipt, and backup"

# 2b. A second apply is refused until the first install is rolled back.
if run --apply >/dev/null 2>&1; then
  fail "installer allowed a second apply without rollback"
fi
pass "second apply requires rollback"

# 3. Rollback is a dry run by default.
out=$(run --rollback)
printf '%s\n' "$out" | grep -q 'dry-run' || fail "rollback dry run not reported"
[ -f "$MARKER" ] || fail "rollback dry run removed the marker"
pass "rollback dry run keeps files"

# 4. Rollback with --apply removes the created marker and clears the receipt.
run --apply --rollback >/dev/null
[ ! -e "$MARKER" ] || fail "rollback left the marker"
[ ! -f "$RECEIPT" ] || fail "rollback left the receipt"
pass "rollback restores the fake root"

# 4b. Hashing falls back to openssl: the unit has no sha256sum or shasum.
if command -v openssl >/dev/null 2>&1 && [ -x /bin/sh ]; then
  ONLY="$TMP/bin-openssl"
  mkdir -p "$ONLY"
  ln -s "$(command -v openssl)" "$ONLY/openssl"
  ln -s "$(command -v awk)" "$ONLY/awk"
  openssl_hash=$(PATH="$ONLY" /bin/sh -c \
    ". '$ROOT_DIR/installer/lib/common.sh'; sha256_file '$ROOT_DIR/README.md'")
  [ "$openssl_hash" = "$(hash "$ROOT_DIR/README.md")" ] ||
    fail "sha256_file does not fall back to openssl"
  pass "hashing works without sha256sum"
fi

# 5. Firmware guard rejects old and new versions.
printf '[Info]\nJCI_SW_VER=73.00.000\n' > "$FAKE/jci/version.ini"
if run --apply >/dev/null 2>&1; then
  fail "installer accepted firmware 73.00.000"
fi
printf '[Info]\nJCI_SW_VER=75.00.001\n' > "$FAKE/jci/version.ini"
if run --apply >/dev/null 2>&1; then
  fail "installer accepted firmware 75.00.001"
fi
printf '[Info]\nJCI_SW_VER=74.00.331\n' > "$FAKE/jci/version.ini"
if run --apply >/dev/null 2>&1; then
  fail "installer accepted firmware 74.00.331"
fi
printf '[Info]\nJCI_SW_VER=74.00.324\n' > "$FAKE/jci/version.ini"
pass "firmware guard rejects versions outside the range"

# 5b. The real 74.00.324 version.ini carries a build prefix and quotes:
# JCI_SW_VER="MAZ_CMU-150_74.00.324". Only the numeric part may be compared.
printf '[VersionInfo]\nJCI_SW_VER="MAZ_CMU-150_74.00.324"\n' > "$FAKE/jci/version.ini"
out=$(run)
printf '%s\n' "$out" | grep -q 'firmware: 74.00.324' ||
  fail "stock version format was not normalized to its numeric part"
printf '[Info]\nJCI_SW_VER=74.00.324\n' > "$FAKE/jci/version.ini"
pass "stock version format is normalized"

# 6. Missing version.ini is fatal unless --force is passed.
mv "$FAKE/jci/version.ini" "$FAKE/jci/version.ini.bak"
if run --apply >/dev/null 2>&1; then
  fail "installer accepted a missing version.ini"
fi
mv "$FAKE/jci/version.ini.bak" "$FAKE/jci/version.ini"
pass "missing version.ini is fatal"

# 7. Experimental tweaks need --experimental and must not create state on failure.
FAKE2="$TMP/root2"
make_root "$FAKE2"
if sh "$PAYLOAD/install.sh" --usb "$PAYLOAD" --root "$FAKE2" --apply --tweaks 90-replacement-template >/dev/null 2>&1; then
  fail "experimental tweak ran without --experimental"
fi
[ ! -d "$FAKE2/data/opencmu/state" ] || fail "failed preflight created state"
pass "experimental gating fails before writing"

# 8. Hash-verified replacement and rollback (experimental template).
FAKE3="$TMP/root3"
make_root "$FAKE3"
mkdir -p "$FAKE3/opt/opencmu-test"
TARGET="$FAKE3/opt/opencmu-test/sample.txt"
REPL="$TMP/sample.patched"
printf 'stock\n' > "$TARGET"
printf 'patched\n' > "$REPL"
STOCK_HASH=$(hash "$TARGET")

cat > "$PAYLOAD/tweaks/90-replacement-template/tweak.local.env" <<EOF
TARGET_FILE=$TARGET
REPLACEMENT_FILE=$REPL
EXPECTED_SHA256=$STOCK_HASH
EOF

sh "$PAYLOAD/install.sh" --usb "$PAYLOAD" --root "$FAKE3" --apply --experimental --tweaks 90-replacement-template >/dev/null
[ "$(cat "$TARGET")" = "patched" ] || fail "replacement was not installed"
sh "$PAYLOAD/install.sh" --usb "$PAYLOAD" --root "$FAKE3" --apply --rollback >/dev/null
[ "$(cat "$TARGET")" = "stock" ] || fail "replacement was not rolled back"
pass "hash-verified replacement rolls back"

# 9. A wrong expected hash aborts and leaves the target untouched.
cat > "$PAYLOAD/tweaks/90-replacement-template/tweak.local.env" <<EOF
TARGET_FILE=$TARGET
REPLACEMENT_FILE=$REPL
EXPECTED_SHA256=0000000000000000000000000000000000000000000000000000000000000000
EOF
if sh "$PAYLOAD/install.sh" --usb "$PAYLOAD" --root "$FAKE3" --apply --experimental --tweaks 90-replacement-template >/dev/null 2>&1; then
  fail "installer accepted a wrong expected hash"
fi
[ "$(cat "$TARGET")" = "stock" ] || fail "wrong hash still changed the target"
sh "$PAYLOAD/install.sh" --usb "$PAYLOAD" --root "$FAKE3" --apply --rollback >/dev/null
[ ! -f "$FAKE3/data/opencmu/state/receipt.env" ] || fail "rollback left the receipt after a failed apply"
rm -f "$PAYLOAD/tweaks/90-replacement-template/tweak.local.env"
pass "wrong hash aborts without writing"

# 10. Multi-tweak plan: quoted receipt and reverse-order rollback.
FAKE4="$TMP/root4"
make_root "$FAKE4"
run4() {
  sh "$PAYLOAD/install.sh" --usb "$PAYLOAD" --root "$FAKE4" "$@"
}
run4 --apply --tweaks "00-example 60-test" >/dev/null
[ -f "$FAKE4/data/opencmu/example-marker.txt" ] || fail "multi-tweak: 00-example missing"
[ -f "$FAKE4/data/opencmu/test-60.txt" ] || fail "multi-tweak: 60-test missing"
. "$FAKE4/data/opencmu/state/receipt.env"
[ "$TWEAKS" = "00-example 60-test" ] || fail "multi-tweak receipt: $TWEAKS"
run4 --apply --rollback >/dev/null
[ ! -e "$FAKE4/data/opencmu/example-marker.txt" ] || fail "multi-tweak rollback left 00-example"
[ ! -e "$FAKE4/data/opencmu/test-60.txt" ] || fail "multi-tweak rollback left 60-test"
[ ! -f "$FAKE4/data/opencmu/state/receipt.env" ] || fail "multi-tweak rollback left the receipt"
pass "multi-tweak install and rollback"

# 11. A failing tweak is journaled and its partial writes are rolled back.
FAKE5="$TMP/root5"
make_root "$FAKE5"
run5() {
  sh "$PAYLOAD/install.sh" --usb "$PAYLOAD" --root "$FAKE5" "$@"
}
if run5 --apply --tweaks "00-example 70-fail" >/dev/null 2>&1; then
  fail "failing tweak reported success"
fi
[ -f "$FAKE5/data/opencmu/example-marker.txt" ] || fail "partial: first tweak was not applied"
[ -f "$FAKE5/data/opencmu/test-70.txt" ] || fail "partial: failing tweak did not write before failing"
[ -f "$FAKE5/data/opencmu/state/receipt.env" ] || fail "partial: receipt was lost"
grep -qx '70-fail' "$FAKE5/data/opencmu/state/installed.list" || fail "partial: failing tweak was not journaled"
run5 --apply --rollback >/dev/null
[ ! -e "$FAKE5/data/opencmu/example-marker.txt" ] || fail "partial rollback left 00-example"
[ ! -e "$FAKE5/data/opencmu/test-70.txt" ] || fail "partial rollback left 70-fail"
[ ! -f "$FAKE5/data/opencmu/state/receipt.env" ] || fail "partial rollback left the receipt"
pass "partial install is journaled and rolled back"

# 11c. A bare failing command inside apply.sh must fail the tweak: errexit
# used to be cancelled by the || context around the subshell.
if run5 --apply --tweaks 71-errexit >/dev/null 2>&1; then
  fail "errexit was ignored inside the apply subshell"
fi
[ "$(cat "$FAKE5/data/opencmu/test-71.txt")" = "before-failure" ] ||
  fail "errexit: apply continued past a failing command"
run5 --apply --rollback >/dev/null
[ ! -e "$FAKE5/data/opencmu/test-71.txt" ] || fail "errexit rollback left the file behind"
pass "errexit holds inside the apply subshell"

# 11b. An empty journal with a non-empty backup is not cleared blindly.
FAKE6="$TMP/root6"
make_root "$FAKE6"
run6() {
  sh "$PAYLOAD/install.sh" --usb "$PAYLOAD" --root "$FAKE6" "$@"
}
run6 --apply >/dev/null
: > "$FAKE6/data/opencmu/state/installed.list"
if run6 --apply --rollback >/dev/null 2>&1; then
  fail "rollback cleared the receipt with an empty journal and a non-empty backup"
fi
[ -f "$FAKE6/data/opencmu/state/receipt.env" ] || fail "rollback dropped the receipt in the ambiguous case"
[ -f "$FAKE6/data/opencmu/example-marker.txt" ] || fail "ambiguous rollback still changed files"
printf '00-example\n' > "$FAKE6/data/opencmu/state/installed.list"
run6 --apply --rollback >/dev/null
[ ! -e "$FAKE6/data/opencmu/example-marker.txt" ] || fail "repaired journal did not roll back"
pass "ambiguous rollback refuses and can be repaired"

# 12. --list shows bundled and experimental tweaks.
out=$(run --list)
printf '%s\n' "$out" | grep -q '00-example' || fail "--list omitted 00-example"
printf '%s\n' "$out" | grep -q '90-replacement-template' || fail "--list omitted 90-replacement-template"
pass "--list shows tweaks"

# 13. Builder, extra-file detection, and reproducible .up output.
if command -v python3 >/dev/null 2>&1; then
  sh "$ROOT_DIR/builder/build-usb.sh" "$TMP/usb" >/dev/null
  sh "$ROOT_DIR/builder/verify-usb.sh" "$TMP/usb" >/dev/null
  [ -f "$TMP/usb/install.sh" ] || fail "USB build missing install.sh"
  [ -f "$TMP/usb/SHA256SUMS" ] || fail "USB build missing SHA256SUMS"
  [ -f "$TMP/usb/jci-autoupdate" ] || fail "USB build missing jci-autoupdate"

  printf 'extra\n' > "$TMP/usb/extra.txt"
  if sh "$ROOT_DIR/builder/verify-usb.sh" "$TMP/usb" >/dev/null 2>&1; then
    fail "verify-usb accepted an unlisted file"
  fi
  rm -f "$TMP/usb/extra.txt"

  python3 "$ROOT_DIR/builder/make-up.py" --out "$TMP/a.up" --force >/dev/null 2>&1
  python3 "$ROOT_DIR/builder/make-up.py" --out "$TMP/b.up" --force >/dev/null 2>&1
  cmp -s "$TMP/a.up" "$TMP/b.up" || fail ".up build is not reproducible"

  python3 - "$TMP/a.up" <<'PY'
import sys
import zipfile

with zipfile.ZipFile(sys.argv[1]) as zf:
    names = sorted(zf.namelist())
    assert names == ["main_instructions.ini", "versions.ini"], names
    main = zf.read("main_instructions.ini").decode()
    versions = zf.read("versions.ini").decode()
    assert 'Execute, "bootstrap", "execute.ini", 1' in main
    assert "JCI_SW_VER" in versions
PY
  pass "USB payload, extra-file check, and reproducible .up"

  # A '..' component in the destination must be refused before rm -rf sees
  # it: "$TMP/guard/../x" would otherwise resolve to a directory outside the
  # requested destination.
  mkdir -p "$TMP/guard"
  if sh "$ROOT_DIR/builder/build-usb.sh" "$TMP/guard/../x" >/dev/null 2>&1; then
    fail "build-usb accepted a '..' destination"
  fi
  [ -d "$TMP/guard" ] || fail "build-usb removed a parent through '..'"
  if sh "$ROOT_DIR/builder/build-collect.sh" "$TMP/guard/../y" >/dev/null 2>&1; then
    fail "build-collect accepted a '..' destination"
  fi
  [ -d "$TMP/guard" ] || fail "build-collect removed a parent through '..'"
  pass "builders refuse unsafe destinations"
fi

