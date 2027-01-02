#!/bin/sh
# shellcheck disable=SC1090,SC1091,SC2153,SC2154
# 19. Hardware-readiness checks: payload SHA256SUMS verification, plan
#     deduplication, TWEAK_REQUIRES preflight, and /data free-space check.
VER_PAY="$TMP/verified-usb"
sh "$ROOT_DIR/builder/build-usb.sh" "$VER_PAY" >/dev/null
FAKE19="$TMP/root19"
make_root "$FAKE19"
sh "$VER_PAY/install.sh" --usb "$VER_PAY" --root "$FAKE19" --apply >/dev/null
grep -q 'payload checksums verified' "$FAKE19/data/opencmu/logs/install.log" ||
  fail "verified payload did not record checksum check"
sh "$VER_PAY/install.sh" --usb "$VER_PAY" --root "$FAKE19" --apply --rollback >/dev/null

printf '\n# tampered\n' >> "$VER_PAY/tweaks/00-example/apply.sh"
err=$(sh "$VER_PAY/install.sh" --usb "$VER_PAY" --root "$FAKE19" --apply 2>&1 || true)
printf '%s\n' "$err" | grep -q 'checksum mismatch' ||
  fail "tampered payload was not rejected by SHA256SUMS check"
[ ! -e "$FAKE19/data/opencmu/state/receipt.env" ] ||
  fail "tampered payload wrote receipt.env"
pass "payload SHA256SUMS verification behaves"

# Plan deduplication.
sh "$PAYLOAD/install.sh" --usb "$PAYLOAD" --root "$FAKE19" --apply \
  --tweaks "00-example 00-example" >/dev/null
[ "$(wc -l < "$FAKE19/data/opencmu/state/installed.list" | tr -d ' ')" = "1" ] ||
  fail "duplicate tweak ran more than once"
grep -q '^TWEAKS="00-example"$' "$FAKE19/data/opencmu/state/receipt.env" ||
  fail "receipt.env kept duplicate tweak id"
sh "$PAYLOAD/install.sh" --usb "$PAYLOAD" --root "$FAKE19" --apply --rollback >/dev/null
pass "plan deduplication removes duplicate tweaks"

# TWEAK_REQUIRES preflight must reject missing or out-of-order dependencies
# before creating receipt.env.
FAKE20="$TMP/root20"
make_root "$FAKE20"
err=$(sh "$PAYLOAD/install.sh" --usb "$PAYLOAD" --root "$FAKE20" \
  --apply --experimental --tweaks "61-keep-cluster-compass" 2>&1 || true)
printf '%s\n' "$err" | grep -q 'requires 60-startup-hook' ||
  fail "missing TWEAK_REQUIRES did not fail in preflight"
[ ! -e "$FAKE20/data/opencmu/state/receipt.env" ] ||
  fail "missing TWEAK_REQUIRES wrote receipt.env"
err=$(sh "$PAYLOAD/install.sh" --usb "$PAYLOAD" --root "$FAKE20" \
  --apply --experimental --tweaks "61-keep-cluster-compass 60-startup-hook" 2>&1 || true)
printf '%s\n' "$err" | grep -q 'listed before it' ||
  fail "out-of-order TWEAK_REQUIRES did not fail in preflight"
[ ! -e "$FAKE20/data/opencmu/state/receipt.env" ] ||
  fail "out-of-order TWEAK_REQUIRES wrote receipt.env"
pass "TWEAK_REQUIRES preflight enforces order and presence"

# /data free-space check must fail even when root has plenty of space.
mkdir -p "$TMP/fakedf-data"
cat > "$TMP/fakedf-data/df" <<'EOF'
#!/bin/sh
printf 'Filesystem 1024-blocks Used Available Capacity Mounted\n'
case "$2" in
  */data/opencmu/state) printf 'devdata 102400 100000 2048 98%% /data\n' ;;
  *) printf 'devroot 102400 10000 92400 10%% /\n' ;;
esac
EOF
chmod +x "$TMP/fakedf-data/df"
err=$(PATH="$TMP/fakedf-data:$PATH" sh "$PAYLOAD/install.sh" --usb "$PAYLOAD" \
  --root "$FAKE20" --apply 2>&1 || true)
printf '%s\n' "$err" | grep -q 'less than 10 MB free' ||
  fail "low /data free space did not abort the install"
pass "free space is checked on both root and /data"

# 20. ES5 syntax checker for HMI JS payloads and the dashboard.
if command -v python3 >/dev/null 2>&1; then
  python3 "$ROOT_DIR/tests/check-es5.py" \
    "$ROOT_DIR/app/js/opencmu.js" "$ROOT_DIR"/tweaks/*/impl.js >/dev/null ||
    fail "ES5 checker rejected repository JS files"
  printf 'const f = () => 1;\n' > "$TMP/bad-es6.js"
  if python3 "$ROOT_DIR/tests/check-es5.py" "$TMP/bad-es6.js" >/dev/null 2>&1; then
    fail "ES5 checker accepted ES6 syntax"
  fi
  cat > "$TMP/ok-es5.js" <<'EOF'
// const =>
var s = "let => `x`";
EOF
  python3 "$ROOT_DIR/tests/check-es5.py" "$TMP/ok-es5.js" >/dev/null ||
    fail "ES5 checker flagged ES6 tokens inside comments or strings"
  pass "ES5 checker validates repository JS and rejects ES6"
fi

# 21. --status, --verify, --profile, and dashboard state sync.
FAKE21="$TMP/root21"
make_root "$FAKE21"
DASH_PAY="$TMP/dash-usb"
sh "$ROOT_DIR/builder/build-usb.sh" "$DASH_PAY" >/dev/null

out=$(sh "$DASH_PAY/install.sh" --usb "$DASH_PAY" --root "$FAKE21" --status)
printf '%s\n' "$out" | grep -q 'status: not installed' ||
  fail "--status did not report not installed"
[ ! -e "$FAKE21/data/opencmu/state" ] ||
  fail "--status must not create state directory"

sh "$DASH_PAY/install.sh" --usb "$DASH_PAY" --root "$FAKE21" --apply >/dev/null
out=$(sh "$DASH_PAY/install.sh" --usb "$DASH_PAY" --root "$FAKE21" --status)
printf '%s\n' "$out" | grep -q 'status: installed' ||
  fail "--status did not report installed"
printf '%s\n' "$out" | grep -q 'tweaks: 00-example' ||
  fail "--status did not list installed tweaks"

out=$(sh "$DASH_PAY/install.sh" --usb "$DASH_PAY" --root "$FAKE21" --verify)
printf '%s\n' "$out" | grep -q 'verify: ok' ||
  fail "--verify failed on a clean install"

# Dashboard state.json must be synced with tweak_details.
[ -f "$FAKE21/data/opencmu/app/state.json" ] ||
  fail "dashboard state.json was not synced on apply"
grep -q '"tweak_details"' "$FAKE21/data/opencmu/app/state.json" ||
  fail "dashboard state.json missing tweak_details"
grep -q '"id":"00-example"' "$FAKE21/data/opencmu/app/state.json" ||
  fail "dashboard state.json missing 00-example detail"

# Removing a created file must make --verify fail.
rm -f "$FAKE21/data/opencmu/example-marker.txt"
if sh "$DASH_PAY/install.sh" --usb "$DASH_PAY" --root "$FAKE21" --verify >/dev/null 2>&1; then
  fail "--verify passed after removing a created file"
fi

sh "$DASH_PAY/install.sh" --usb "$DASH_PAY" --root "$FAKE21" --apply --rollback >/dev/null
[ ! -e "$FAKE21/data/opencmu/app/state.json" ] ||
  fail "dashboard state.json was not removed on rollback"
pass "--status, --verify, and dashboard sync behave"

# --profile loads TWEAKS, EXPERIMENTAL, and OPENCMU_* vars; CLI flags override.
FAKE22="$TMP/root22"
make_root "$FAKE22"
mkdir -p "$FAKE22/jci/gui/apps/system/js"
printf 'var systemApp = function () {};\n' > "$FAKE22/jci/gui/apps/system/js/systemApp.js"
cat > "$TMP/bench.profile.env" <<'EOF'
TWEAKS="38-order-audio-sources"
EXPERIMENTAL=1
OPENCMU_AUDIO_ORDER="BTAudio,USB_A"
EOF

sh "$DASH_PAY/install.sh" --usb "$DASH_PAY" --root "$FAKE22" \
  --profile "$TMP/bench.profile.env" --apply >/dev/null
grep -q 'preferredAudioSourceIds = "BTAudio,USB_A"' \
  "$FAKE22/jci/gui/apps/system/js/systemApp.js" ||
  fail "--profile did not apply OPENCMU_AUDIO_ORDER"
sh "$DASH_PAY/install.sh" --usb "$DASH_PAY" --root "$FAKE22" --apply --rollback >/dev/null

sh "$DASH_PAY/install.sh" --usb "$DASH_PAY" --root "$FAKE22" \
  --profile "$TMP/bench.profile.env" --tweaks "00-example" --apply >/dev/null
grep -q '^TWEAKS="00-example"$' "$FAKE22/data/opencmu/state/receipt.env" ||
  fail "CLI --tweaks did not override profile TWEAKS"
sh "$DASH_PAY/install.sh" --usb "$DASH_PAY" --root "$FAKE22" --apply --rollback >/dev/null
pass "--profile loads settings and respects CLI overrides"

# 22. PR 1 safety & durability checks:
#     dry-run preflight, root-relative portable backups, backup .sha256 verify,
#     secret file mode 600, and --auto-rollback.
FAKE23="$TMP/root23"
make_root "$FAKE23"
if sh "$PAYLOAD/install.sh" --usb "$PAYLOAD" --root "$FAKE23" \
     --tweaks "61-keep-cluster-compass" >/dev/null 2>&1; then
  fail "dry-run did not reject missing TWEAK_REQUIRES"
fi
if sh "$PAYLOAD/install.sh" --usb "$PAYLOAD" --root "$FAKE23" \
     --tweaks "61-keep-cluster-compass 60-startup-hook" >/dev/null 2>&1; then
  fail "dry-run did not reject out-of-order TWEAK_REQUIRES"
fi
TAMPER_PAY="$TMP/tamper-dry-usb"
sh "$ROOT_DIR/builder/build-usb.sh" "$TAMPER_PAY" >/dev/null
printf '\n# tampered\n' >> "$TAMPER_PAY/tweaks/00-example/apply.sh"
if sh "$TAMPER_PAY/install.sh" --usb "$TAMPER_PAY" --root "$FAKE23" >/dev/null 2>&1; then
  fail "dry-run did not reject tampered SHA256SUMS"
fi
pass "dry-run enforces preflight and checksums"

# Root-relative backups and BACKUP_REL portability across moved roots.
FAKE24="$TMP/root24-orig"
make_root "$FAKE24"
mkdir -p "$FAKE24/jci/sm"
printf 'stock-sm\n' > "$FAKE24/jci/sm/sm.conf"
sh "$PAYLOAD/install.sh" --usb "$PAYLOAD" --root "$FAKE24" --apply --tweaks "00-example" >/dev/null
. "$FAKE24/data/opencmu/state/receipt.env"
[ -n "${BACKUP_REL:-}" ] || fail "receipt.env missing BACKUP_REL"
[ -f "$BACKUP_DIR/.created" ] || fail "missing .created in backup"
grep -qx 'data/opencmu/example-marker.txt' "$BACKUP_DIR/.created" ||
  fail ".created did not store root-relative path"
FAKE24_MOVED="$TMP/root24-moved"
mv "$FAKE24" "$FAKE24_MOVED"
sh "$PAYLOAD/install.sh" --usb "$PAYLOAD" --root "$FAKE24_MOVED" --verify >/dev/null ||
  fail "--verify failed after moving root (BACKUP_REL portability)"
sh "$PAYLOAD/install.sh" --usb "$PAYLOAD" --root "$FAKE24_MOVED" --apply --rollback >/dev/null ||
  fail "--rollback failed after moving root (BACKUP_REL portability)"
[ ! -e "$FAKE24_MOVED/data/opencmu/example-marker.txt" ] ||
  fail "portable rollback left marker behind"
pass "root-relative backups and BACKUP_REL are portable"

# --verify detects corrupted backup file via .sha256.
FAKE25="$TMP/root25"
make_root "$FAKE25"
mkdir -p "$FAKE25/jci/gui/apps/system/js"
printf 'var systemApp = function () {};\n' > "$FAKE25/jci/gui/apps/system/js/systemApp.js"
OPENCMU_AUDIO_ORDER="BTAudio,USB_A" sh "$PAYLOAD/install.sh" --usb "$PAYLOAD" --root "$FAKE25" --apply --experimental \
  --tweaks "38-order-audio-sources" >/dev/null
. "$FAKE25/data/opencmu/state/receipt.env"
[ -f "$BACKUP_DIR/.sha256" ] || fail "backup did not write .sha256 manifest"
sh "$PAYLOAD/install.sh" --usb "$PAYLOAD" --root "$FAKE25" --verify >/dev/null
printf 'corrupted\n' >> "$BACKUP_DIR/jci/gui/apps/system/js/systemApp.js"
if sh "$PAYLOAD/install.sh" --usb "$PAYLOAD" --root "$FAKE25" --verify >/dev/null 2>&1; then
  fail "--verify passed after corrupting a backup file"
fi
pass "--verify detects corrupted backup via .sha256"

# --auto-rollback reverts partial install and clears receipt on tweak failure.
FAKE26="$TMP/root26"
make_root "$FAKE26"
if sh "$PAYLOAD/install.sh" --usb "$PAYLOAD" --root "$FAKE26" \
     --apply --auto-rollback --tweaks "00-example 70-fail" >/dev/null 2>&1; then
  fail "--auto-rollback install reported success"
fi
[ ! -e "$FAKE26/data/opencmu/example-marker.txt" ] || fail "--auto-rollback left 00-example"
[ ! -e "$FAKE26/data/opencmu/test-70.txt" ] || fail "--auto-rollback left 70-fail"
[ ! -f "$FAKE26/data/opencmu/state/receipt.env" ] || fail "--auto-rollback left receipt.env"
pass "--auto-rollback reverts partial installs"

# 23. PR 2 operational features: --diff, --prune-backups, and bootstrap.sh.
FAKE27="$TMP/root27"
make_root "$FAKE27"
mkdir -p "$FAKE27/jci/gui/apps/system/js"
printf 'var systemApp = function () {};\n' > "$FAKE27/jci/gui/apps/system/js/systemApp.js"
OPENCMU_AUDIO_ORDER="BTAudio,USB_A" sh "$PAYLOAD/install.sh" --usb "$PAYLOAD" --root "$FAKE27" \
  --apply --experimental --tweaks "00-example 38-order-audio-sources" >/dev/null
diff_out=$(sh "$PAYLOAD/install.sh" --usb "$PAYLOAD" --root "$FAKE27" --diff)
printf '%s\n' "$diff_out" | grep -q 'created: /data/opencmu/example-marker.txt' ||
  fail "--diff did not list created file"
printf '%s\n' "$diff_out" | grep -q '+.*preferredAudioSourceIds = "BTAudio,USB_A"' ||
  fail "--diff did not show unified diff for modified file"
pass "--diff shows modified and created files"

# --prune-backups keeps active backup and newest N backups.
mkdir -p "$FAKE27/data/opencmu/backups/20200101-000001-1" \
         "$FAKE27/data/opencmu/backups/20200101-000002-1" \
         "$FAKE27/data/opencmu/backups/20200101-000003-1" \
         "$FAKE27/data/opencmu/backups/20200101-000004-1"
prune_dry=$(sh "$PAYLOAD/install.sh" --usb "$PAYLOAD" --root "$FAKE27" --prune-backups --keep 2)
printf '%s\n' "$prune_dry" | grep -q 'would prune: 20200101-000001-1' ||
  fail "--prune-backups dry-run did not plan oldest backup"
[ -d "$FAKE27/data/opencmu/backups/20200101-000001-1" ] ||
  fail "--prune-backups dry-run deleted a backup"
sh "$PAYLOAD/install.sh" --usb "$PAYLOAD" --root "$FAKE27" --prune-backups --keep 2 --apply >/dev/null
[ ! -d "$FAKE27/data/opencmu/backups/20200101-000001-1" ] ||
  fail "--prune-backups did not delete oldest backup"
[ ! -d "$FAKE27/data/opencmu/backups/20200101-000002-1" ] ||
  fail "--prune-backups did not delete second oldest backup"
[ -d "$FAKE27/data/opencmu/backups/20200101-000003-1" ] ||
  fail "--prune-backups deleted a backup within --keep"
[ -d "$FAKE27/data/opencmu/backups/20200101-000004-1" ] ||
  fail "--prune-backups deleted a backup within --keep"
. "$FAKE27/data/opencmu/state/receipt.env"
[ -d "$BACKUP_DIR" ] || fail "--prune-backups deleted the active backup"
pass "--prune-backups respects dry-run, --keep, and active backup"

# bootstrap.sh exports install.log and receipt.json when USB is writable.
BOOT_PAY="$TMP/boot-usb"
sh "$ROOT_DIR/builder/build-usb.sh" "$BOOT_PAY" >/dev/null
FAKE28="$TMP/root28"
make_root "$FAKE28"
sh "$BOOT_PAY/bootstrap.sh" --root "$FAKE28" --apply >/dev/null
[ -f "$BOOT_PAY/opencmu-logs/install.log" ] ||
  fail "bootstrap.sh did not export install.log"
[ -f "$BOOT_PAY/opencmu-logs/receipt.json" ] ||
  fail "bootstrap.sh did not export receipt.json"
pass "bootstrap.sh exports logs to writable USB"
