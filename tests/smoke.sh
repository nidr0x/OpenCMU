#!/bin/sh
# shellcheck disable=SC1090,SC1091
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

# 14. Firmware text patches: apply, idempotency, and rollback.
FAKE7="$TMP/root7"
make_root "$FAKE7"
mkdir -p "$FAKE7/jci/gui/apps/system/js" \
         "$FAKE7/jci/gui/apps/system/controls/MainMenu/js" \
         "$FAKE7/jci/gui/common/controls/List2/js" \
         "$FAKE7/jci/gui/common/controls/NowPlaying4/js" \
         "$FAKE7/jci/gui/common/controls/NowPlaying4/css" \
         "$FAKE7/jci/gui/common/controls/Ump3/css" \
         "$FAKE7/jci/gui/common/js" \
         "$FAKE7/jci/gui/apps/usbaudio/js" \
         "$FAKE7/jci/gui/apps/btaudio/js" \
         "$FAKE7/jci/gui/apps/carplay/js" \
         "$FAKE7/jci/gui/resources/js/backupparking" \
         "$FAKE7/jci/opera/opera_home" \
         "$FAKE7/jci/sm" \
         "$FAKE7/jci/vim"

cat > "$FAKE7/jci/gui/apps/system/js/systemApp.js" <<'EOF'
systemApp.prototype.buildTemplates = function () {
    return {
        "Disclaimer" : {
            "template" : "NoCtrlTmplt",
            "displayedFunction" : this._displayedDisclaimer.bind(this),
        },
    };
};

systemApp.prototype._displayedDisclaimer = function () {
    return true;
};
EOF

cat > "$FAKE7/jci/gui/common/controls/List2/js/List2Ctrl.js" <<'EOF'
var List2Ctrl = function () {
    this.autoscrollTier1Timeout :                1500,
    this.autoscrollTier2Timeout :                5000,
    this.autoscrollTier1Interval :               500,
    this.autoscrollTier2Interval :               1000,
};
EOF

cat > "$FAKE7/jci/gui/resources/js/backupparking/backupparkingAppDict_NA.js" <<'EOF'
var dict = {
    "BUC-SafetyText" : "Always check your surroundings.",
    "BUC-Other" : "keep me"
};
EOF

# A second dictionary carrying the same key: the tweak must patch every file
# it finds, not only the first one.
cat > "$FAKE7/jci/gui/resources/js/backupparking/backupparkingAppDict_EU.js" <<'EOF'
var dict = {
    "BUC-SafetyText" : "Look around before reversing.",
    "BUC-Other" : "keep me too"
};
EOF

printf '.NowPlaying4CtrlArtworkImageDiv {\n  top: 10px;\n}\n' \
  > "$FAKE7/jci/gui/common/controls/NowPlaying4/css/NowPlaying4Ctrl.css"
printf 'var NowPlaying4Ctrl = function () {};\n' \
  > "$FAKE7/jci/gui/common/controls/NowPlaying4/js/NowPlaying4Ctrl.js"
printf '.Ump3CtrlButtonIcon {\n  background-size: 32px 32px;\n}\n' \
  > "$FAKE7/jci/gui/common/controls/Ump3/css/Ump3Ctrl.css"

cat > "$FAKE7/jci/opera/opera_home/opera.ini" <<'EOF'
Console Error Log Enabled=0

[Disk Cache]
Enabled=0
Size=2000
Multimedia Stream Size=4096
EOF

cat > "$FAKE7/jci/vim/JCI_KEY_CONFIG.xml" <<'EOF'
<key_config>
  <sw1 codeSW1Button6="JCI_KEY_MUTE" />
</key_config>
EOF

cat > "$FAKE7/jci/gui/apps/system/controls/MainMenu/js/MainMenuCtrl.js" <<'EOF'
MainMenuCtrl.prototype._offsetFocus = function (direction) {
    var index = this._getFocus();
    index += direction;

    if (index < 0)
    {
        index = 0;
    }
    if (index > 4)
    {
        index = 4;
    }
    this._focusedIndex = index;
};
EOF

cat > "$FAKE7/jci/gui/common/js/Common.js" <<'EOF'
var Common = function () {
};

Common.prototype._init = function () {
    framework.addEventListener("common", {
        "Global.AtSpeed" : this._AtSpeedMsgHandler.bind(this),
        "Global.Other" : this._otherHandler.bind(this),
    });
};

Common.prototype.beep = function(pressType, eventCause)
{
    framework.sendEventToMmui("common", "Beep");
};
EOF

for app in usbaudio btaudio; do
  cat > "$FAKE7/jci/gui/apps/$app/js/${app}App.js" <<'EOF'
var notification = {
    text1 : msg.params.payload.album,
    text2 : msg.params.payload.title,
};
EOF
done

# Shaped like stock usbaudioApp.js on 74.00.324: the "Powered by Gracenote"
# detail line is set from three call sites inside the USB audio app.
cat >> "$FAKE7/jci/gui/apps/usbaudio/js/usbaudioApp.js" <<'EOF'
this._currentContextTemplate.nowPlaying4Ctrl.setDetailLine3({detailTextId: "Gracenote"});
this._currentContextTemplate.nowPlaying4Ctrl.setDetailLine3({detailTextId: "Gracenote"});
this._currentContextTemplate.nowPlaying4Ctrl.setDetailLine3({detailTextId: "Gracenote"});
EOF

cat > "$FAKE7/jci/gui/apps/carplay/js/carplayApp.js" <<'EOF'
carplayApp.prototype._SendCPSessionStateMsgHandler = function (msg) {
    this._cachedCPSessionState = msg.params;
};
EOF

# Shaped like the stock Service Manager config: one <service> block per unit,
# attributes on the opening line. Every service the plan disables must be
# present: a partial set aborts before writing (see the partial-set test).
cat > "$FAKE7/jci/sm/sm.conf" <<'EOF'
<service_manager>
  <service name="jciSXMS" autorun="yes" retry_count="0">
    <path>/jci/svc/jciSXMS.so</path>
  </service>
  <service name="jciXMMGR" autorun="yes" retry_count="0">
    <path>/jci/svc/jciXMMGR.so</path>
  </service>
  <service name="jciXMDATA" autorun="yes" retry_count="0">
    <path>/jci/svc/jciXMDATA.so</path>
  </service>
  <service name="jcixmad" autorun="yes" retry_count="0">
    <path>/jci/svc/jcixmad.so</path>
  </service>
  <service name="jcixm" autorun="yes" retry_count="0">
    <path>/jci/svc/jcixm.so</path>
  </service>
  <service name="blm_ira_pandora" autorun="yes" retry_count="0">
    <path>/jci/svc/pandora.so</path>
  </service>
  <service name="irs_server" autorun="yes" retry_count="0">
    <path>/jci/svc/irs_server.so</path>
  </service>
  <service name="blm_ira_stitcher" autorun="yes" retry_count="0">
    <path>/jci/svc/stitcher.so</path>
  </service>
  <service name="irsstitcher_server" autorun="yes" retry_count="0">
    <path>/jci/svc/irsstitcher.so</path>
  </service>
  <service name="blm_ira_aha" autorun="yes" retry_count="0">
    <path>/jci/svc/aha.so</path>
  </service>
  <service name="jcidvd" autorun="yes" retry_count="0">
    <path>/jci/svc/dvd.so</path>
  </service>
  <stage name="stage_gap2">
    <wait value="blm_ira_aha"/>
  </stage>
  <stage name="stage_vr">
    <wait value="blm_ira_aha"/>
  </stage>
  <stage name="stage_wifi">
    <wait value="blm_ira_aha"/>
  </stage>
</service_manager>
EOF

run7() {
  sh "$PAYLOAD/install.sh" --usb "$PAYLOAD" --root "$FAKE7" "$@"
}

PLAN="30-no-disclaimer 31-no-reverse-warning 32-shorter-delay 33-no-gracenote-text 34-bigger-album-art 35-usb-audio-mod 36-opera-cache-increase 37-mute-pause 40-menu-loop 41-list-loop 42-no-beeps 43-touch-while-driving 44-track-notification 45-carplay-autoforeground 46-disable-siriusxm 47-disable-pandora 48-disable-stitcher 49-disable-internet-radio-servers 50-disable-aha"
run7 --apply --experimental --tweaks "$PLAN" >/dev/null 2>"$TMP/warn7"
! grep -qF 'MISSING' "$TMP/warn7" || fail "disable-siriusxm: a requested service is missing from the fixture"

SYS="$FAKE7/jci/gui/apps/system/js/systemApp.js"
grep -qF 'this._noMoreDisclaimer.bind(this)' "$SYS" || fail "no-disclaimer: binding not replaced"
grep -qF 'systemApp.prototype._noMoreDisclaimer = function' "$SYS" || fail "no-disclaimer: handler not inserted"
[ "$(grep -cF 'opencmu:no-disclaimer' "$SYS")" = "1" ] || fail "no-disclaimer: marker count wrong"
grep -qF 'framework.sendEventToMmui("system", "NotifyDisclaimerEnd");' "$SYS" || fail "no-disclaimer: body missing"

grep -qF '"BUC-SafetyText" : " "' "$FAKE7/jci/gui/resources/js/backupparking/backupparkingAppDict_NA.js" ||
  fail "no-reverse-warning: value not blanked"
grep -qF '"BUC-Other" : "keep me"' "$FAKE7/jci/gui/resources/js/backupparking/backupparkingAppDict_NA.js" ||
  fail "no-reverse-warning: unrelated entry changed"
grep -qF '"BUC-SafetyText" : " "' "$FAKE7/jci/gui/resources/js/backupparking/backupparkingAppDict_EU.js" ||
  fail "no-reverse-warning: second dictionary not blanked"
grep -qF '"BUC-Other" : "keep me too"' "$FAKE7/jci/gui/resources/js/backupparking/backupparkingAppDict_EU.js" ||
  fail "no-reverse-warning: unrelated entry in second dictionary changed"

grep -qF 'autoscrollTier1Timeout :                150,' "$FAKE7/jci/gui/common/controls/List2/js/List2Ctrl.js" ||
  fail "shorter-delay: tier1 timeout not shortened"
grep -qF 'autoscrollTier2Interval :               300,' "$FAKE7/jci/gui/common/controls/List2/js/List2Ctrl.js" ||
  fail "shorter-delay: tier2 interval not shortened"

grep -qF 'setDetailLine3({detailTextId: ""});' "$FAKE7/jci/gui/apps/usbaudio/js/usbaudioApp.js" ||
  fail "no-gracenote: detail line not cleared"
[ "$(grep -cF 'setDetailLine3({detailTextId: ""});' "$FAKE7/jci/gui/apps/usbaudio/js/usbaudioApp.js")" = "3" ] ||
  fail "no-gracenote: not all three call sites were cleared"
[ "$(grep -cF 'detailTextId: "Gracenote"' "$FAKE7/jci/gui/apps/usbaudio/js/usbaudioApp.js")" = "0" ] ||
  fail "no-gracenote: a Gracenote call site survived"

[ "$(grep -cF 'opencmu:bigger-album-art' "$FAKE7/jci/gui/common/controls/NowPlaying4/css/NowPlaying4Ctrl.css")" = "1" ] ||
  fail "bigger-album-art: marker count wrong"
[ "$(grep -cF 'opencmu:usb-audio-mod' "$FAKE7/jci/gui/common/controls/Ump3/css/Ump3Ctrl.css")" = "1" ] ||
  fail "usb-audio-mod: marker count wrong"

grep -qF 'Enabled=1' "$FAKE7/jci/opera/opera_home/opera.ini" ||
  fail "opera-cache: disk cache not enabled"
grep -qF 'Size=8000' "$FAKE7/jci/opera/opera_home/opera.ini" ||
  fail "opera-cache: disk cache size not raised"
[ "$(grep -cF 'Enabled=0' "$FAKE7/jci/opera/opera_home/opera.ini")" = "1" ] ||
  fail "opera-cache: the wrong Enabled= line was flipped"

grep -qF 'codeSW1Button6="JCI_KEY_PLAYPAUSE"' "$FAKE7/jci/vim/JCI_KEY_CONFIG.xml" ||
  fail "mute-pause: binding not remapped"

MENU="$FAKE7/jci/gui/apps/system/controls/MainMenu/js/MainMenuCtrl.js"
grep -qF 'index = this._coins.length - 1; // opencmu:menu-loop' "$MENU" ||
  fail "menu-loop: left edge not wrapped"
grep -qF 'if (index > this._coins.length - 1) // opencmu:menu-loop' "$MENU" ||
  fail "menu-loop: right edge not wrapped"
grep -qF 'index = 0; // opencmu:menu-loop' "$MENU" ||
  fail "menu-loop: right edge body not wrapped"

COMMON="$FAKE7/jci/gui/common/js/Common.js"
[ "$(grep -cF 'opencmu:list-loop' "$FAKE7/jci/gui/common/controls/List2/js/List2Ctrl.js")" = "1" ] ||
  fail "list-loop: block not appended once"
grep -qF 'Common.prototype.beep_stock = function(pressType, eventCause)' "$COMMON" ||
  fail "no-beeps: stock implementation not renamed"
[ "$(grep -cF 'opencmu:no-beeps' "$COMMON")" = "1" ] || fail "no-beeps: stub not inserted once"
[ "$(grep -cF '"Global.AtSpeed" : this._AtSpeedMsgHandler.bind(this),' "$COMMON")" = "0" ] ||
  fail "touch-while-driving: speed handler still registered"
grep -qF '// opencmu:touch-while-driving' "$COMMON" ||
  fail "touch-while-driving: marker missing"

grep -qF 'text2 : ((msg.params.payload.artist && msg.params.payload.title)' \
  "$FAKE7/jci/gui/apps/usbaudio/js/usbaudioApp.js" ||
  fail "track-notification: usbaudio payload not rewritten"
grep -qF 'text2 : msg.params.payload.title,' "$FAKE7/jci/gui/apps/btaudio/js/btaudioApp.js" ||
  fail "track-notification: btaudio must stay stock"

[ "$(grep -cF 'opencmu:carplay-autoforeground' "$FAKE7/jci/gui/apps/carplay/js/carplayApp.js")" = "1" ] ||
  fail "carplay-autoforeground: block not appended once"

SM="$FAKE7/jci/sm/sm.conf"
[ "$(grep -cF 'autorun="no"' "$SM")" = "10" ] || fail "disable-*: wrong number of services switched off"
grep -qF '<service name="jcidvd" autorun="yes"' "$SM" || fail "disable-*: untouched service was modified"
[ "$(grep -cF 'value="stage_ir"' "$SM")" = "3" ] || fail "disable-aha: stage waits not rewired"
[ "$(grep -cF 'value="blm_ira_aha"' "$SM")" = "0" ] || fail "disable-aha: stage still waits on Aha"
pass "firmware text patches apply"

# 14b. Rollback restores every patched file byte for byte.
run7 --apply --rollback >/dev/null
grep -qF 'this._displayedDisclaimer.bind(this)' "$SYS" || fail "rollback: disclaimer binding not restored"
grep -qF 'autoscrollTier1Timeout :                1500,' "$FAKE7/jci/gui/common/controls/List2/js/List2Ctrl.js" ||
  fail "rollback: list delay not restored"
grep -qF '"BUC-SafetyText" : "Always check your surroundings."' "$FAKE7/jci/gui/resources/js/backupparking/backupparkingAppDict_NA.js" ||
  fail "rollback: reverse warning not restored"
grep -qF '"BUC-SafetyText" : "Look around before reversing."' "$FAKE7/jci/gui/resources/js/backupparking/backupparkingAppDict_EU.js" ||
  fail "rollback: second dictionary not restored"
[ "$(grep -cF 'setDetailLine3({detailTextId: "Gracenote"});' "$FAKE7/jci/gui/apps/usbaudio/js/usbaudioApp.js")" = "3" ] ||
  fail "rollback: gracenote call sites not restored"
grep -qF 'Enabled=0' "$FAKE7/jci/opera/opera_home/opera.ini" ||
  fail "rollback: opera disk cache not restored"
grep -qF 'Size=2000' "$FAKE7/jci/opera/opera_home/opera.ini" ||
  fail "rollback: opera disk cache size not restored"
grep -qF 'codeSW1Button6="JCI_KEY_MUTE"' "$FAKE7/jci/vim/JCI_KEY_CONFIG.xml" ||
  fail "rollback: key binding not restored"
[ "$(grep -cF 'opencmu:bigger-album-art' "$FAKE7/jci/gui/common/controls/NowPlaying4/css/NowPlaying4Ctrl.css" || true)" = "0" ] ||
  fail "rollback: appended block left behind"
[ "$(grep -cF 'opencmu:list-loop' "$FAKE7/jci/gui/common/controls/List2/js/List2Ctrl.js" || true)" = "0" ] ||
  fail "rollback: list-loop block left behind"
[ "$(grep -cF 'opencmu:carplay-autoforeground' "$FAKE7/jci/gui/apps/carplay/js/carplayApp.js" || true)" = "0" ] ||
  fail "rollback: carplay block left behind"
grep -qF '"Global.AtSpeed" : this._AtSpeedMsgHandler.bind(this),' "$COMMON" ||
  fail "rollback: speed handler not restored"
grep -qF 'Common.prototype.beep = function(pressType, eventCause)' "$COMMON" ||
  fail "rollback: beep not restored"
[ "$(grep -cF 'autorun="no"' "$SM" || true)" = "0" ] || fail "rollback: services not restored"
[ "$(grep -cF 'value="blm_ira_aha"' "$SM" || true)" = "3" ] || fail "rollback: stage waits not restored"
pass "firmware text patches roll back"

# 14b2. A single-tweak rollback must also restore its file byte for byte.
# A batch rollback cannot prove this: when two tweaks patch the same file, the
# other tweak's rollback can mask a tweak that rolls back the wrong file.
run7 --apply --experimental --tweaks 33-no-gracenote-text >/dev/null
grep -qF 'setDetailLine3({detailTextId: ""});' "$FAKE7/jci/gui/apps/usbaudio/js/usbaudioApp.js" ||
  fail "single-tweak rollback setup: gracenote not patched"
run7 --apply --rollback >/dev/null
[ "$(grep -cF 'setDetailLine3({detailTextId: "Gracenote"});' "$FAKE7/jci/gui/apps/usbaudio/js/usbaudioApp.js")" = "3" ] ||
  fail "single-tweak rollback: gracenote call sites not restored"
run7 --apply --experimental --tweaks 44-track-notification >/dev/null
run7 --apply --rollback >/dev/null
grep -qF 'text2 : msg.params.payload.title,' "$FAKE7/jci/gui/apps/usbaudio/js/usbaudioApp.js" ||
  fail "single-tweak rollback: usbaudio payload not restored"
pass "single-tweak rollbacks restore their own file"

# 14c. Re-applying must not duplicate the appended blocks.
run7 --apply --experimental --tweaks "34-bigger-album-art 35-usb-audio-mod 40-menu-loop 41-list-loop 42-no-beeps 45-carplay-autoforeground" >/dev/null
rm -f "$FAKE7/data/opencmu/state/receipt.env" "$FAKE7/data/opencmu/state/receipt.json"
: > "$FAKE7/data/opencmu/state/installed.list"
run7 --apply --experimental --tweaks "34-bigger-album-art 35-usb-audio-mod 40-menu-loop 41-list-loop 42-no-beeps 45-carplay-autoforeground" >/dev/null
[ "$(grep -cF 'opencmu:bigger-album-art' "$FAKE7/jci/gui/common/controls/NowPlaying4/css/NowPlaying4Ctrl.css")" = "1" ] ||
  fail "bigger-album-art duplicated on re-apply"
[ "$(grep -cF 'opencmu:list-loop' "$FAKE7/jci/gui/common/controls/List2/js/List2Ctrl.js")" = "1" ] ||
  fail "list-loop duplicated on re-apply"
[ "$(grep -cF 'opencmu:carplay-autoforeground' "$FAKE7/jci/gui/apps/carplay/js/carplayApp.js")" = "1" ] ||
  fail "carplay-autoforeground duplicated on re-apply"
[ "$(grep -cF 'opencmu:no-beeps' "$COMMON")" = "1" ] || fail "no-beeps duplicated on re-apply"
[ "$(grep -cF 'Common.prototype.beep_stock = function' "$COMMON")" = "1" ] ||
  fail "no-beeps renamed twice on re-apply"
[ "$(grep -cF 'opencmu:usb-audio-mod' "$FAKE7/jci/gui/common/controls/Ump3/css/Ump3Ctrl.css")" = "1" ] ||
  fail "usb-audio-mod duplicated on re-apply"
[ "$(grep -cF 'opencmu:menu-loop' "$MENU")" = "3" ] ||
  fail "menu-loop duplicated or incomplete on re-apply"
pass "text patches are idempotent"

# 14c2. The Opera cache tweak must survive a re-apply: its old patch_number
# key was the stock value itself, which vanishes after the first patch, so
# the second run used to die instead of skipping.
rm -f "$FAKE7/data/opencmu/state/receipt.env" "$FAKE7/data/opencmu/state/receipt.json"
: > "$FAKE7/data/opencmu/state/installed.list"
run7 --apply --experimental --tweaks 36-opera-cache-increase >/dev/null
grep -qF 'Size=8000' "$FAKE7/jci/opera/opera_home/opera.ini" ||
  fail "opera-cache: first apply did not raise the size"
rm -f "$FAKE7/data/opencmu/state/receipt.env" "$FAKE7/data/opencmu/state/receipt.json"
: > "$FAKE7/data/opencmu/state/installed.list"
run7 --apply --experimental --tweaks 36-opera-cache-increase >/dev/null
[ "$(grep -cF 'Size=8000' "$FAKE7/jci/opera/opera_home/opera.ini")" = "1" ] ||
  fail "opera-cache: size duplicated or lost on re-apply"
pass "opera cache increase is idempotent"

# 14d. A missing anchor aborts before writing anything.
FAKE8="$TMP/root8"
make_root "$FAKE8"
mkdir -p "$FAKE8/jci/gui/apps/system/js"
printf 'systemApp.prototype.buildTemplates = function () { return {}; };\n' \
  > "$FAKE8/jci/gui/apps/system/js/systemApp.js"
BEFORE=$(hash "$FAKE8/jci/gui/apps/system/js/systemApp.js")
if sh "$PAYLOAD/install.sh" --usb "$PAYLOAD" --root "$FAKE8" \
     --apply --experimental --tweaks 30-no-disclaimer >/dev/null 2>&1; then
  fail "missing anchor was accepted"
fi
[ "$(hash "$FAKE8/jci/gui/apps/system/js/systemApp.js")" = "$BEFORE" ] ||
  fail "missing anchor still modified the target"
pass "missing anchor aborts without writing"

# 14e. A service set this firmware does not have must not be half-applied.
FAKE9="$TMP/root9"
make_root "$FAKE9"
mkdir -p "$FAKE9/jci/sm"
cat > "$FAKE9/jci/sm/sm.conf" <<'EOF'
<service_manager>
  <service name="jcidvd" autorun="yes" retry_count="0">
    <path>/jci/svc/dvd.so</path>
  </service>
  <stage name="stage_vr">
    <wait value="blm_ira_aha"/>
  </stage>
  <stage name="stage_wifi">
    <wait value="blm_ira_aha"/>
  </stage>
</service_manager>
EOF
SM9="$FAKE9/jci/sm/sm.conf"
SM9BEFORE=$(hash "$SM9")

if sh "$PAYLOAD/install.sh" --usb "$PAYLOAD" --root "$FAKE9" \
     --apply --experimental --tweaks 46-disable-siriusxm >/dev/null 2>&1; then
  fail "service set with no match was accepted"
fi
[ "$(hash "$SM9")" = "$SM9BEFORE" ] || fail "failed service patch still wrote sm.conf"

# The Aha tweak needs three stage waits; two must abort before the first write,
# leaving both the waits and the service alone.
if sh "$PAYLOAD/install.sh" --usb "$PAYLOAD" --root "$FAKE9" \
     --apply --experimental --tweaks 50-disable-aha >/dev/null 2>&1; then
  fail "Aha tweak accepted an incomplete stage set"
fi
[ "$(hash "$SM9")" = "$SM9BEFORE" ] || fail "failed Aha patch still wrote sm.conf"
pass "service patches abort before writing"

# 14f. Boot and runtime tweaks: WebSockets, DLT, CPU affinity, and the
# config-driven off-board service. tranlogo ships autorun="no" already, the
# way stock 74.00.324 does.
FAKE10="$TMP/root10"
make_root "$FAKE10"
mkdir -p "$FAKE10/jci/gui/framework/js" "$FAKE10/jci/sm" "$FAKE10/etc" "$FAKE10/jci/scripts"

cat > "$FAKE10/jci/scripts/start_wifi.sh" <<'EOF'
#!/bin/sh
case $MODEVALUE in
start)
    # Load the WIFI modules
    insmod /lib/modules/wl12xx.ko
    ;;
stop)
    rmmod wl12xx
    ;;
esac
EOF

cat > "$FAKE10/jci/gui/framework/js/Websockets.js" <<'EOF'
function _isStack(item) {
    return false;
}

function _delStack(item) {
    return false;
}
EOF

cat > "$FAKE10/etc/dlt.conf" <<'EOF'
[General]
SendMessageTime = 500
SharedMemorySize = 4000000
EOF

cat > "$FAKE10/jci/sm/sm.conf" <<'EOF'
<service_manager>
  <service name="tranlogo" type="process" exit_allowed="yes" ready_flag="/var/run/tranlogo_ready_flag" autorun="no">
    <exec>/usr/bin/splashplayer</exec>
  </service>
  <service name="start_wifi" autorun="yes" retry_count="0">
    <path>/jci/scripts/jci-wifiap.sh</path>
  </service>
  <service name="NMS_svc" autorun="yes" affinity_mask="0x01" retry_count="0">
    <path>/jci/svc/nms.so</path>
  </service>
  <service name="blm_nms_svc" autorun="yes" affinity_mask="0x01" retry_count="0">
    <path>/jci/svc/nms_blm.so</path>
  </service>
  <service name="jciCARPLAY" autorun="yes" affinity_mask="0x01" retry_count="0">
    <path>/jci/svc/carplay.so</path>
  </service>
  <service name="carplayd" autorun="yes" retry_count="0">
    <path>/usr/bin/carplayd</path>
  </service>
  <service name="jciDAB" autorun="yes" retry_count="0">
    <path>/jci/svc/dab.so</path>
  </service>
</service_manager>
EOF

SM10="$FAKE10/jci/sm/sm.conf"
DUPES_BEFORE=$(grep -cF 'opencmu:' "$SM10" || true)

OPENCMU_OFFBOARD_SERVICE=jciDAB sh "$PAYLOAD/install.sh" --usb "$PAYLOAD" --root "$FAKE10" \
  --apply --experimental \
  --tweaks "51-fix-websocket-msg-ordering 52-dlt-logging-reduction 54-wifi-boot-off-busy-core 55-carplay-engine-off-busy-core 56-disable-offboard 74-earlier-wifi-init" >/dev/null

WS="$FAKE10/jci/gui/framework/js/Websockets.js"
grep -qF 'Websockets.prototype._isStack = function(' "$WS" || fail "websockets: _isStack not exposed"
grep -qF 'Websockets.prototype._delStack = function(' "$WS" || fail "websockets: _delStack not exposed"

DLT="$FAKE10/etc/dlt.conf"
grep -qF 'SendMessageTime = 0' "$DLT" || fail "dlt: send interval not reduced"
grep -qF 'SharedMemorySize = 1048576' "$DLT" || fail "dlt: shared memory not reduced"

[ "$(grep -cF 'autorun="no"' "$SM10")" = "2" ] ||
  fail "boot tweaks: wrong number of disabled services (tranlogo ships autorun=\"no\")"
WF="$FAKE10/jci/scripts/start_wifi.sh"
grep -qF 'opencmu:earlier-wifi-init' "$WF" || fail "wifi-init: wait loop not inserted"
[ "$(grep -cF '/sys/class/net/wlan0' "$WF")" = "1" ] || fail "wifi-init: wait loop duplicated"
grep -qF 'name="start_wifi" autorun="yes" retry_count="0" affinity_mask="0x02"' "$SM10" ||
  fail "wifi-core: start_wifi affinity not set"
grep -qF 'name="NMS_svc" autorun="yes" affinity_mask="0x02" retry_count="0"' "$SM10" ||
  fail "wifi-core: NMS_svc affinity not set"
grep -qF 'name="blm_nms_svc" autorun="yes" affinity_mask="0x02" retry_count="0"' "$SM10" ||
  fail "wifi-core: blm_nms_svc affinity not set"
grep -qF 'name="jciCARPLAY" autorun="yes" affinity_mask="0x02"' "$SM10" ||
  fail "carplay-core: affinity not rewritten"
! grep -qF 'name="carplayd" autorun="yes" retry_count="0" affinity_mask' "$SM10" ||
  fail "carplay-core: carplayd should stay untouched"
grep -qF '<service name="jciDAB" autorun="no"' "$SM10" ||
  fail "disable-offboard: configured service not disabled"
[ "$(grep -cF 'opencmu:' "$SM10" || true)" = "$DUPES_BEFORE" ] || fail "boot tweaks wrote a marker into sm.conf"
pass "boot and runtime tweaks apply"


sh "$PAYLOAD/install.sh" --usb "$PAYLOAD" --root "$FAKE10" --apply --rollback >/dev/null
grep -qF 'function _isStack(' "$WS" || fail "rollback: websockets not restored"
grep -qF 'SendMessageTime = 500' "$DLT" || fail "rollback: dlt not restored"
! grep -qF 'opencmu:earlier-wifi-init' "$WF" || fail "rollback: wifi wait loop left behind"
[ "$(grep -cF 'autorun="no"' "$SM10" || true)" = "1" ] || fail "rollback: sm.conf not restored"
! grep -qF 'affinity_mask="0x02"' "$SM10" || fail "rollback: affinity left behind"
pass "boot and runtime tweaks roll back"

# 14f-bis. Applying again over the patched tree must not duplicate or re-insert
# anything. The receipt is cleared to bypass the guard, not the tweak logic.
OPENCMU_OFFBOARD_SERVICE=jciDAB sh "$PAYLOAD/install.sh" --usb "$PAYLOAD" --root "$FAKE10" \
  --apply --experimental \
  --tweaks "51-fix-websocket-msg-ordering 52-dlt-logging-reduction 54-wifi-boot-off-busy-core 55-carplay-engine-off-busy-core 56-disable-offboard 74-earlier-wifi-init" >/dev/null
rm -f "$FAKE10/data/opencmu/state/receipt.env" "$FAKE10/data/opencmu/state/receipt.json"
: > "$FAKE10/data/opencmu/state/installed.list"
OPENCMU_OFFBOARD_SERVICE=jciDAB sh "$PAYLOAD/install.sh" --usb "$PAYLOAD" --root "$FAKE10" \
  --apply --experimental \
  --tweaks "51-fix-websocket-msg-ordering 52-dlt-logging-reduction 54-wifi-boot-off-busy-core 55-carplay-engine-off-busy-core 56-disable-offboard 74-earlier-wifi-init" >/dev/null
[ "$(grep -cF 'Websockets.prototype._isStack = function(' "$WS")" = "1" ] ||
  fail "websockets duplicated on re-apply"
[ "$(grep -cF 'SendMessageTime = 0' "$DLT")" = "1" ] || fail "dlt duplicated on re-apply"
[ "$(grep -cF 'affinity_mask="0x02"' "$SM10")" = "4" ] || fail "affinity duplicated on re-apply"
[ "$(grep -cF 'opencmu:earlier-wifi-init' "$WF")" = "1" ] || fail "wifi wait loop duplicated on re-apply"
[ "$(grep -cF 'autorun="no"' "$SM10")" = "2" ] || fail "autorun duplicated on re-apply"
pass "boot and runtime tweaks are idempotent"

# 14f-ter. Tweak 53 must refuse: switching tranlogo off cannot skip the
# animation on 74.00.324, so reporting success would be a fake.
rm -f "$FAKE10/data/opencmu/state/receipt.env" "$FAKE10/data/opencmu/state/receipt.json"
: > "$FAKE10/data/opencmu/state/installed.list"
if sh "$PAYLOAD/install.sh" --usb "$PAYLOAD" --root "$FAKE10" \
     --apply --experimental --tweaks 53-skip-startup-animation >/dev/null 2>&1; then
  fail "skip-startup-animation reported success on a no-op"
fi
pass "skip-startup-animation refuses instead of faking success"

# 14g. The off-board tweak refuses to guess a service name.
if sh "$PAYLOAD/install.sh" --usb "$PAYLOAD" --root "$FAKE10" \
     --apply --experimental --tweaks 56-disable-offboard >/dev/null 2>&1; then
  fail "disable-offboard ran without a service name"
fi
pass "disable-offboard requires a target"

# 15a. Firewall, AA touch, and the startup hook.
FAKE11="$TMP/root11"
make_root "$FAKE11"
mkdir -p "$FAKE11/jci/scripts" "$FAKE11/jci/sm" "$FAKE11/etc" "$FAKE11/data_persist"

# Shaped like stock jci-fw.sh: the brace sits on its own line, so the
# insertion must land after the "{" and inside the function body.
cat > "$FAKE11/jci/scripts/jci-fw.sh" <<'EOF'
#!/bin/sh
firewall_start()
{
    log "installing firewall rules one by one"
}
firewall_start "$1"
EOF

cat > "$FAKE11/jci/scripts/stage_gap2.sh" <<'EOF'
#!/bin/sh
start_vehicle_services
EOF

cat > "$FAKE11/etc/aap_system_attributes.xml" <<'EOF'
<aap_system>
    <input_devices>
        <device name="touch"/>
    </input_devices>
    <key_codes>
        <key code="1"/>
    </key_codes>
</aap_system>
EOF
cp "$FAKE11/etc/aap_system_attributes.xml" "$FAKE11/etc/aap_system_attributes_UCP.xml"

cat > "$FAKE11/jci/sm/sm.conf" <<'EOF'
<service_manager>
  <service name="jciAAPA" autorun="yes" reset_board="yes" retry_count="0">
    <path>/usr/bin/aap_service</path>
  </service>
</service_manager>
EOF

RULES11="$TMP/wcp.rules"
cat > "$RULES11" <<'EOF'
*filter
:INPUT DROP [0:0]
:FORWARD DROP [0:0]
:OUTPUT ACCEPT [0:0]
-A INPUT -i wlan0 -p udp --dport 53 -j ACCEPT
COMMIT
EOF

SHIM11="$TMP/libpatch-blmjciaapa.so"
printf 'not a real shim\n' > "$SHIM11"
SHIM11_SUM=$(hash "$SHIM11")

run11() {
  OPENCMU_WCP_RULES="$RULES11" \
  OPENCMU_FW_ANCHOR='firewall_start()' \
  OPENCMU_AATOUCH_SHIM="$SHIM11" \
  OPENCMU_AATOUCH_SHA256="$SHIM11_SUM" \
  sh "$PAYLOAD/install.sh" --usb "$PAYLOAD" --root "$FAKE11" "$@"
}

FW11="$FAKE11/jci/scripts/jci-fw.sh"
XML11="$FAKE11/etc/aap_system_attributes.xml"
UCP11="$FAKE11/etc/aap_system_attributes_UCP.xml"
SM11="$FAKE11/jci/sm/sm.conf"
ST11="$FAKE11/jci/scripts/stage_gap2.sh"

run11 --apply --experimental \
  --tweaks "57-firewall-iptables-restore 58-install-aatouch 59-enable-aa-touch 60-startup-hook" >/dev/null

sed -n '/^{/,/^}$/p' "$FW11" | grep -qF 'opencmu:firewall-iptables-restore' ||
  fail "firewall: fast path not inserted inside firewall_start"
cmp -s "$RULES11" "$FAKE11/jci/scripts/jci-fw-wcp.rules" || fail "firewall: ruleset not installed"
[ -x "$FAKE11/data_persist/oem-aa-mod/libpatch-blmjciaapa.so" ] || fail "aatouch: shim not installed"
grep -qF 'touch = true' "$FAKE11/data_persist/oem-aa-mod/libpatch.conf" || fail "aatouch: config not written"
sed -n '/<input_devices>/,/<\/input_devices>/p' "$XML11" | grep -qF '<use_internally>true</use_internally>' ||
  fail "aa-touch: primary block not inside <input_devices>"
sed -n '/<input_devices>/,/<\/input_devices>/p' "$UCP11" | grep -qF '<use_internally>false</use_internally>' ||
  fail "aa-touch: secondary block not inside <input_devices>"
grep -qF 'reset_board="no"' "$SM11" || fail "aa-touch: reset_board not set"
grep -qF 'env_name="LD_PRELOAD"' "$SM11" || fail "aa-touch: preload not added"
grep -qF 'opencmu:boot-hook' "$ST11" || fail "startup-hook: block not appended"
[ -f "$FAKE11/data/opencmu/boot.d/README.txt" ] || fail "startup-hook: boot.d not created"
pass "firewall, AA touch, and startup hook apply"

sh "$PAYLOAD/install.sh" --usb "$PAYLOAD" --root "$FAKE11" --apply --rollback >/dev/null
! grep -qF 'opencmu:firewall-iptables-restore' "$FW11" || fail "rollback: jci-fw.sh not restored"
[ ! -f "$FAKE11/jci/scripts/jci-fw-wcp.rules" ] || fail "rollback: ruleset left behind"
[ ! -f "$FAKE11/data_persist/oem-aa-mod/libpatch-blmjciaapa.so" ] || fail "rollback: shim left behind"
! grep -qF '<touch_screen>' "$XML11" || fail "rollback: XML not restored"
! grep -qF 'reset_board="no"' "$SM11" || fail "rollback: sm.conf not restored"
! grep -qF 'opencmu:boot-hook' "$ST11" || fail "rollback: stage script not restored"
pass "firewall, AA touch, and startup hook roll back"

# From stock again: apply once, then apply again over the patched tree. The
# receipt is cleared between runs to bypass the guard, not the tweak logic.
run11 --apply --experimental \
  --tweaks "57-firewall-iptables-restore 58-install-aatouch 59-enable-aa-touch 60-startup-hook" >/dev/null
rm -f "$FAKE11/data/opencmu/state/receipt.env" "$FAKE11/data/opencmu/state/receipt.json"
: > "$FAKE11/data/opencmu/state/installed.list"
run11 --apply --experimental \
  --tweaks "57-firewall-iptables-restore 58-install-aatouch 59-enable-aa-touch 60-startup-hook" >/dev/null
[ "$(grep -cF '<touch_screen>' "$XML11")" = "1" ] || fail "aa-touch: duplicate touch block"
[ "$(grep -cF 'env_name="LD_PRELOAD"' "$SM11")" = "1" ] || fail "aa-touch: duplicate preload"
[ "$(grep -cF 'opencmu:boot-hook' "$ST11")" = "1" ] || fail "startup-hook: duplicate block"
[ "$(grep -cF 'opencmu:firewall-iptables-restore' "$FW11")" = "1" ] || fail "firewall: duplicate fast path"
pass "firewall, AA touch, and startup hook are idempotent"



# 15b. The three new tweaks refuse to guess their inputs.
if OPENCMU_WCP_RULES="$RULES11" sh "$PAYLOAD/install.sh" --usb "$PAYLOAD" --root "$FAKE11" \
     --apply --experimental --tweaks 57-firewall-iptables-restore >/dev/null 2>&1; then
  fail "firewall: ran without an anchor"
fi
if OPENCMU_AATOUCH_SHIM="$SHIM11" OPENCMU_AATOUCH_SHA256=deadbeef \
   sh "$PAYLOAD/install.sh" --usb "$PAYLOAD" --root "$FAKE11" \
     --apply --experimental --tweaks 58-install-aatouch >/dev/null 2>&1; then
  fail "aatouch: accepted a wrong digest"
fi
if sh "$PAYLOAD/install.sh" --usb "$PAYLOAD" --root "$FAKE11" \
     --apply --experimental --tweaks 59-enable-aa-touch >/dev/null 2>&1; then
  fail "aa-touch: enabled without the shim"
fi
pass "new tweaks refuse to guess their inputs"

# 16. keep-cluster-compass: refuses without the boot hook, then installs a
# runtime into boot.d and removes it on rollback.
FAKE12="$TMP/root12"
make_root "$FAKE12"
mkdir -p "$FAKE12/jci/scripts"

cat > "$FAKE12/jci/scripts/stage_gap2.sh" <<'EOF'
#!/bin/sh
start_vehicle_services
EOF

run12() {
  sh "$PAYLOAD/install.sh" --usb "$PAYLOAD" --root "$FAKE12" "$@"
}

if run12 --apply --experimental --tweaks 61-keep-cluster-compass >/dev/null 2>&1; then
  fail "compass: ran without the boot hook"
fi
[ ! -e "$FAKE12/data/opencmu/boot.d/61-cluster-compass.sh" ] ||
  fail "compass: wrote the runtime on a failed run"
[ ! -e "$FAKE12/data/opencmu/state/receipt.env" ] ||
  fail "compass: wrote receipt.env on a failed preflight"
rm -f "$FAKE12/data/opencmu/state/receipt.env" \
      "$FAKE12/data/opencmu/state/receipt.json" \
      "$FAKE12/data/opencmu/state/installed.list"

run12 --apply --experimental \
  --tweaks "60-startup-hook 61-keep-cluster-compass" >/dev/null

CC12="$FAKE12/data/opencmu/boot.d/61-cluster-compass.sh"
[ -x "$CC12" ] || fail "compass: runtime not installed or not executable"
sh -n "$CC12" || fail "compass: runtime has a syntax error"
grep -qF 'NoSpeedRestrict_TouchDisplay' "$CC12" || fail "compass: member missing"
grep -qF 'unix:path=/tmp/dbus_service_socket' "$CC12" || fail "compass: socket missing"
out=$(OPENCMU_COMPASS_LOCK="$TMP/cc.lock" sh "$CC12" --status || true)
[ "$out" = "not running" ] || fail "compass: status should report not running"
pass "keep-cluster-compass installs a boot runtime"

run12 --apply --rollback >/dev/null
[ ! -f "$CC12" ] || fail "compass: rollback left the runtime behind"
pass "keep-cluster-compass rolls back"

# 17. The ScreenTune-parity batch: service switches, artwork, touchscreen,
# Wi-Fi init, SSH and Wi-Fi client.
FAKE13="$TMP/root13"
make_root "$FAKE13"
mkdir -p "$FAKE13/jci/scripts" "$FAKE13/jci/sm" \
         "$FAKE13/jci/gui/common/controls/NowPlaying4/js" \
         "$FAKE13/jci/gui/apps/system/js" \
         "$FAKE13/etc/ssh"

cat > "$FAKE13/jci/scripts/start_wifi.sh" <<'EOF'
#!/bin/sh
case $MODEVALUE in
start)
    # Load the WIFI modules
    insmod /lib/modules/wl12xx.ko
    ;;
stop)
    rmmod wl12xx
    ;;
esac
EOF

cat > "$FAKE13/jci/scripts/stage_gap2.sh" <<'EOF'
#!/bin/sh
start_vehicle_services
EOF

cat > "$FAKE13/jci/gui/common/controls/NowPlaying4/js/NowPlaying4Ctrl.js" <<'EOF'
NowPlaying4Ctrl.prototype.setArtworkImagePath = function(imagePath)
{
    log.debug("setArtworkImagePath() called: " + imagePath);

    // Album Image
    if (imagePath)
    {
        this.properties.artworkImagePath = imagePath;
        this._artworkImage.src = this.properties.artworkImagePath;
    }
    else
    {
        if (this.properties.ctrlStyle === "Style6")
        {
            this._artworkImageFrame.className = "NowPlaying4CtrlHidden";
        }
        else
        {
            this.properties.artworkImagePath = "";
        	this._artworkImage.src = this.properties.noArtworkImagePath;
        }
    }
};
EOF

cat > "$FAKE13/jci/gui/apps/system/js/systemApp.js" <<'EOF'
systemApp.prototype._buildEntertainmentDataList = function () {
    return { items: [], itemCount: 0 };
};

systemApp.prototype._StatusMenuBTAudioMsgHandler = function (msg) {
    this._lastBtPayload = msg && msg.params && msg.params.payload;
};
EOF

cat > "$FAKE13/etc/ssh/sshd_config" <<'EOF'
# OpenSSH 5.9 stock
Port 36000
PermitRootLogin yes
PasswordAuthentication yes
EOF

cat > "$FAKE13/jci/sm/sm.conf" <<'EOF'
<service_manager>
  <service name="blm_ira_pandora" autorun="yes" retry_count="0">
    <path>/jci/svc/pandora.so</path>
  </service>
  <service name="blm_ira_stitcher" autorun="yes" retry_count="0">
    <path>/jci/svc/stitcher.so</path>
  </service>
  <service name="irs_server" autorun="yes" retry_count="0">
    <path>/jci/svc/irs_server.so</path>
  </service>
  <service name="irsstitcher_server" autorun="yes" retry_count="0">
    <path>/jci/svc/irsstitcher.so</path>
  </service>
  <service name="start_wifi" autorun="yes" retry_count="0">
    <path>/jci/scripts/jci-wifiap.sh</path>
  </service>
  <service name="NMS_svc" autorun="yes" affinity_mask="0x01" retry_count="0">
    <path>/jci/svc/nms.so</path>
  </service>
  <service name="blm_nms_svc" autorun="yes" affinity_mask="0x01" retry_count="0">
    <path>/jci/svc/nms_blm.so</path>
  </service>
  <service name="jciCARPLAY" autorun="yes" affinity_mask="0x01" retry_count="0">
    <path>/jci/svc/carplay.so</path>
  </service>
  <service name="jciCD" autorun="yes" retry_count="0"><path>/jci/svc/cd.so</path></service>
  <service name="jcidvd" autorun="yes" retry_count="0"><path>/jci/svc/dvd.so</path></service>
  <service name="jcitv" autorun="yes" retry_count="0"><path>/jci/svc/tv.so</path></service>
  <service name="jciDAB" autorun="yes" retry_count="0"><path>/jci/svc/dab.so</path></service>
  <service name="jciVUI" autorun="yes" retry_count="0"><path>/jci/svc/vui.so</path></service>
  <service name="jcitraffic" autorun="yes" retry_count="0"><path>/jci/svc/traffic.so</path></service>
  <service name="jciTestDiag" autorun="yes" retry_count="0"><path>/jci/svc/diag.so</path></service>
  <service name="kapture" autorun="yes" retry_count="0"><path>/usr/bin/kapture</path></service>
  <service name="jciEem" autorun="yes" retry_count="0"><path>/jci/svc/eem.so</path></service>
  <service name="jciVwm" autorun="yes" retry_count="0"><path>/jci/svc/vwm.so</path></service>
  <service name="jciDriverid" autorun="yes" retry_count="0"><path>/jci/svc/driverid.so</path></service>
  <service name="jciblmVdt" autorun="yes" retry_count="0"><path>/jci/svc/vdt.so</path></service>
  <service name="jciIdm" autorun="yes" retry_count="0"><path>/jci/svc/idm.so</path></service>
  <service name="jciVdtcon" autorun="yes" retry_count="0"><path>/jci/svc/vdtcon.so</path></service>
  <service name="jcinavi" autorun="yes" retry_count="0"><path>/jci/svc/navi.so</path></service>
  <service name="JVMM" autorun="yes" retry_count="0"><path>/jci/svc/jvmm.so</path></service>
</service_manager>
EOF

KEY13="$TMP/id_rsa.pub"
printf 'ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAABAQC7 bench@opencmu\n' > "$KEY13"

run13() {
  OPENCMU_SSH_PUBKEY="$KEY13" OPENCMU_SSH_START=0 \
  OPENCMU_WIFI_SSID='OpenCMU Bench' OPENCMU_WIFI_PSK='correct horse battery staple' \
  OPENCMU_AUDIO_ORDER='BTAudio,USB_A' \
  sh "$PAYLOAD/install.sh" --usb "$PAYLOAD" --root "$FAKE13" "$@"
}

PLAN13="38-order-audio-sources 47-disable-pandora 48-disable-stitcher 54-wifi-boot-off-busy-core 55-carplay-engine-off-busy-core 60-startup-hook 62-disable-touchscreen 63-no-blank-art 64-disable-jcicd 65-disable-dvd 66-disable-tv 67-disable-dab 68-disable-voice 69-disable-traffic 70-disable-diagnostics 71-disable-telematics 72-disable-nav 73-disable-jvmm 74-earlier-wifi-init 75-enable-ssh 76-enable-wifi-client 77-boot-profiler 78-select-bt-audio-first"
run13 --apply --experimental --tweaks "$PLAN13" >/dev/null

SM13="$FAKE13/jci/sm/sm.conf"
NP13="$FAKE13/jci/gui/common/controls/NowPlaying4/js/NowPlaying4Ctrl.js"
SY13="$FAKE13/jci/gui/apps/system/js/systemApp.js"
WF13="$FAKE13/jci/scripts/start_wifi.sh"
SSH13="$FAKE13/etc/ssh/sshd_config"
KEYS13="$FAKE13/data/opencmu/ssh/authorized_keys"
WCONF13="$FAKE13/data/opencmu/config/wifi-client.conf"
WPA13="$FAKE13/data/opencmu/wifi/wpa_supplicant.conf"
TOUCH13="$FAKE13/data/opencmu/boot.d/62-disable-touchscreen.sh"
WIFI13="$FAKE13/data/opencmu/boot.d/76-wifi-client.sh"
PROF13="$FAKE13/data/opencmu/boot.d/77-boot-profiler.sh"

[ "$(grep -cF 'autorun="no"' "$SM13")" = "18" ] || fail "disable batch: wrong number of services switched off"
grep -qF 'name="irs_server" autorun="yes"' "$SM13" || fail "47/48: shared IR server was disabled"
grep -qF 'name="irsstitcher_server" autorun="yes"' "$SM13" || fail "47/48: shared IR stitcher server was disabled"
grep -qF 'name="blm_ira_pandora" autorun="no"' "$SM13" || fail "disable-pandora: service not disabled"
grep -qF 'name="blm_ira_stitcher" autorun="no"' "$SM13" || fail "disable-stitcher: service not disabled"
for svc in jciCD jcidvd jcitv jciDAB jciVUI jcitraffic jciTestDiag kapture jciEem jciVwm jciDriverid jciblmVdt jciIdm jciVdtcon jcinavi JVMM; do
  grep -qF "name=\"$svc\" autorun=\"no\"" "$SM13" || fail "disable batch: $svc not disabled"
done

[ "$(grep -cF 'affinity_mask="0x02"' "$SM13")" = "4" ] || fail "wifi-core: wrong affinity count"
grep -qF 'name="start_wifi" autorun="yes" retry_count="0" affinity_mask="0x02"' "$SM13" ||
  fail "wifi-core: start_wifi not pinned"
grep -qF 'name="NMS_svc" autorun="yes" affinity_mask="0x02" retry_count="0"' "$SM13" ||
  fail "wifi-core: NMS_svc not pinned"
grep -qF 'name="blm_nms_svc" autorun="yes" affinity_mask="0x02" retry_count="0"' "$SM13" ||
  fail "wifi-core: blm_nms_svc not pinned"

[ "$(grep -cF 'opencmu:earlier-wifi-init' "$WF13")" = "1" ] || fail "earlier-wifi-init: block count wrong"
grep -qF 'opencmu:no-blank-art' "$NP13" || fail "no-blank-art: marker missing"
grep -A1 'this.properties.artworkImagePath = imagePath;' "$NP13" | grep -qF 'NowPlaying4CtrlArtworkImageDiv' ||
  fail "no-blank-art: frame class not inserted after the assignment"

[ "$(grep -cF 'opencmu:order-audio-sources' "$SY13")" = "1" ] ||
  fail "order-audio-sources: marker count wrong"
grep -qF 'preferredAudioSourceIds = "BTAudio,USB_A"' "$SY13" ||
  fail "order-audio-sources: requested order not installed"
grep -qF 'opencmuAudioOrderWrapped' "$SY13" || fail "order-audio-sources: guard missing"

[ "$(grep -cF 'opencmu:select-bt-audio-first' "$SY13")" = "1" ] ||
  fail "select-bt-audio-first: marker count wrong"
grep -qF 'systemApp.prototype._StatusMenuBTAudioMsgHandler = wrapped;' "$SY13" ||
  fail "select-bt-audio-first: handler not wrapped"
grep -qF 'opencmuBtAudioFirstWrapped' "$SY13" ||
  fail "select-bt-audio-first: guard missing"
if command -v node >/dev/null 2>&1; then
  node --check "$SY13" || fail "systemApp.js appended JS does not parse"

  # Behavior: an Available message with a device name must result in exactly
  # one SelectBTAudio, later Available messages must not repeat it, and an
  # Available message without a device name must not select at all.
  TMP78="$TMP/bt78"
  mkdir -p "$TMP78"
  cat > "$TMP78/harness.js" <<'EOF'
function systemApp() { this.uiaId = "system"; }
systemApp.prototype._buildEntertainmentDataList = function () {
    return { items: [], itemCount: 0 };
};
systemApp.prototype._StatusMenuBTAudioMsgHandler = function (msg) {
    this._lastBtPayload = msg && msg.params && msg.params.payload;
};
var events = [];
var framework = { sendEventToMmui: function (uiaId, event) { events.push(uiaId + ":" + event); } };
var log = { debug: function () {} };
EOF
  cat "$SY13" >> "$TMP78/harness.js"
  cat >> "$TMP78/harness.js" <<'EOF'
var app = new systemApp();
var available = { params: { payload: { appStatus: "Available", deviceName: "Phone" } } };
app._StatusMenuBTAudioMsgHandler(available);
app._StatusMenuBTAudioMsgHandler(available);
app._StatusMenuBTAudioMsgHandler({ params: { payload: { appStatus: "Available", deviceName: "Phone" } } });
app._StatusMenuBTAudioMsgHandler({ params: { payload: { appStatus: "Available" } } });
app._StatusMenuBTAudioMsgHandler({ params: { payload: { appStatus: "Unavailable", deviceName: "Phone" } } });
var selected = events.filter(function (e) { return e === "system:SelectBTAudio"; });
if (selected.length !== 1) {
    console.error("SelectBTAudio fired " + selected.length + " times, expected 1");
    process.exit(1);
}
if (events.length !== 1) {
    console.error("extra events sent: " + events.join(","));
    process.exit(1);
}
if (app._lastBtPayload.deviceName !== "Phone") {
    console.error("stock handler did not run");
    process.exit(1);
}
EOF
  node "$TMP78/harness.js" || fail "select-bt-audio-first: behavior test failed"
  rm -rf "$TMP78"
fi

if [ ! -x "$TOUCH13" ] || ! sh -n "$TOUCH13"; then
  fail "disable-touchscreen: runtime missing or invalid"
fi
grep -qF 'com.jci.lvds.SpeedRestriction' "$TOUCH13" || fail "disable-touchscreen: member missing"
if [ ! -x "$WIFI13" ] || ! sh -n "$WIFI13"; then
  fail "wifi-client: runtime missing or invalid"
fi
[ -x "$PROF13" ] || fail "boot-profiler: runtime missing"

# The profiler is one-shot. Run it against a fake timeline and require the
# expected milestone lines, then check that a second run under an active lock
# exits without writing its own BOOT.
PTMP="$TMP/prof"
mkdir -p "$PTMP/bin"
printf '#!/bin/sh\ncat "%s/netstat.source" 2>/dev/null\n' "$PTMP" > "$PTMP/bin/netstat"
chmod +x "$PTMP/bin/netstat"
: > "$PTMP/netstat.source"
printf '100.0 0\n' > "$PTMP/uptime"
touch "$PTMP/wlan0" "$PTMP/ready"
# An empty netstat must not produce a CARPLAY_UP event: the old probe pipeline
# returned success whenever netstat had no ESTABLISHED lines.
OPENCMU_PROFILER_LOG="$PTMP/prof.log" OPENCMU_PROFILER_UPTIME="$PTMP/uptime" \
OPENCMU_PROFILER_WLAN="$PTMP/wlan0" OPENCMU_PROFILER_READY_FLAG="$PTMP/ready" \
OPENCMU_PROFILER_WINDOW=2 OPENCMU_PROFILER_STEADY=0 OPENCMU_PROFILER_LOCK="$PTMP/lock" \
PATH="$PTMP/bin:$PATH" \
  sh "$PROF13"
for _line in BOOT EVENT WIFI_MODULES EVENT WIFI_READY STEADY SNAPSHOT WIFI_UP DONE; do
  grep -qF "$_line" "$PTMP/prof.log" || fail "boot-profiler: log missing '$_line'"
done
grep -qF 'EVENT CARPLAY_UP' "$PTMP/prof.log" &&
  fail "boot-profiler: CARPLAY_UP fired without established connections"

# A matching netstat line must fire CARPLAY_UP.
printf 'tcp4 0 0 192.168.53.1:7000 192.168.53.20:52341 ESTABLISHED\n' > "$PTMP/netstat.source"
: > "$PTMP/prof.log"
OPENCMU_PROFILER_LOG="$PTMP/prof.log" OPENCMU_PROFILER_UPTIME="$PTMP/uptime" \
OPENCMU_PROFILER_WLAN="$PTMP/wlan0" OPENCMU_PROFILER_READY_FLAG="$PTMP/ready" \
OPENCMU_PROFILER_WINDOW=2 OPENCMU_PROFILER_STEADY=0 OPENCMU_PROFILER_LOCK="$PTMP/lock2" \
PATH="$PTMP/bin:$PATH" \
  sh "$PROF13"
grep -qF 'EVENT CARPLAY_UP' "$PTMP/prof.log" ||
  fail "boot-profiler: CARPLAY_UP did not fire on an established session"

# A second run must refuse while the first holds the lock. The first run uses
# an unreachable WLAN to guarantee it stays alive for the whole window.
: > "$PTMP/conc.log"
OPENCMU_PROFILER_LOG="$PTMP/conc.log" OPENCMU_PROFILER_UPTIME="$PTMP/uptime" \
OPENCMU_PROFILER_WLAN="$PTMP/nowhere" OPENCMU_PROFILER_READY_FLAG="$PTMP/nowhere" \
OPENCMU_PROFILER_WINDOW=3 OPENCMU_PROFILER_STEADY=0 OPENCMU_PROFILER_LOCK="$PTMP/lock" \
  sh "$PROF13" &
profpid=$!
sleep 1
OPENCMU_PROFILER_LOG="$PTMP/conc.log" OPENCMU_PROFILER_UPTIME="$PTMP/uptime" \
OPENCMU_PROFILER_WLAN="$PTMP/nowhere" OPENCMU_PROFILER_READY_FLAG="$PTMP/nowhere" \
OPENCMU_PROFILER_WINDOW=1 OPENCMU_PROFILER_STEADY=0 OPENCMU_PROFILER_LOCK="$PTMP/lock" \
  sh "$PROF13"
[ "$(grep -cF 'BOOT' "$PTMP/conc.log")" = "1" ] ||
  fail "boot-profiler: concurrent run wrote a second BOOT"
grep -qF 'another profiler run is active' "$PTMP/conc.log" ||
  fail "boot-profiler: lock collision not reported"
wait "$profpid"
rm -rf "$PTMP"
pass "boot-profiler runtime behaves"

[ "$(head -1 "$SSH13")" = '# [opencmu:enable-ssh] key-only SSH; prepended because the first value wins' ] ||
  fail "enable-ssh: block was not prepended"
[ "$(grep -cF 'opencmu:enable-ssh' "$SSH13")" = "1" ] || fail "enable-ssh: block duplicated"
grep -qF 'PermitRootLogin without-password' "$SSH13" || fail "enable-ssh: root login policy missing"
grep -qF 'PasswordAuthentication no' "$SSH13" || fail "enable-ssh: password auth not disabled"
grep -qF 'Port 22' "$SSH13" || fail "enable-ssh: port 22 missing"
grep -qxF "$(cat "$KEY13")" "$KEYS13" || fail "enable-ssh: key not installed"
[ "$(find "$KEYS13" -perm 600 -print 2>/dev/null)" = "$KEYS13" ] || fail "enable-ssh: key file is not mode 600"

[ "$(find "$WCONF13" -perm 600 -print 2>/dev/null)" = "$WCONF13" ] || fail "wifi-client: config is not mode 600"
( . "$WCONF13"; [ "$WIFI_SSID" = 'OpenCMU Bench' ] && [ "$WIFI_PSK" = 'correct horse battery staple' ]) ||
  fail "wifi-client: config does not round-trip"
grep -qF 'ssid="OpenCMU Bench"' "$WPA13" || fail "wifi-client: ssid missing from wpa config"
grep -qF 'psk="correct horse battery staple"' "$WPA13" || fail "wifi-client: psk missing from wpa config"
pass "ScreenTune-parity batch applies"

run13 --apply --rollback >/dev/null
[ "$(grep -cF 'autorun="no"' "$SM13" || true)" = "0" ] || fail "rollback: services not restored"
[ "$(grep -cF 'affinity_mask="0x02"' "$SM13" || true)" = "0" ] || fail "rollback: affinity left behind"
[ "$(grep -cF 'opencmu:earlier-wifi-init' "$WF13" || true)" = "0" ] || fail "rollback: wifi wait left behind"
[ "$(grep -cF 'opencmu:no-blank-art' "$NP13" || true)" = "0" ] || fail "rollback: artwork patch left behind"
[ "$(grep -cF 'opencmu:order-audio-sources' "$SY13" || true)" = "0" ] ||
  fail "rollback: audio order left behind"
[ "$(grep -cF 'opencmu:select-bt-audio-first' "$SY13" || true)" = "0" ] ||
  fail "rollback: select-bt-audio-first left behind"
grep -qF 'PasswordAuthentication yes' "$SSH13" || fail "rollback: sshd_config not restored"
[ ! -e "$KEYS13" ] || fail "rollback: authorized key left behind"
[ ! -e "$WCONF13" ] || fail "rollback: wifi config left behind"
[ ! -e "$WPA13" ] || fail "rollback: wpa config left behind"
[ ! -e "$TOUCH13" ] || fail "rollback: touchscreen runtime left behind"
[ ! -e "$WIFI13" ] || fail "rollback: wifi client runtime left behind"
[ ! -e "$PROF13" ] || fail "rollback: profiler runtime left behind"
pass "ScreenTune-parity batch rolls back"

# 17b. The new tweaks refuse incomplete or unsafe inputs before writing.
# A refused tweak leaves a receipt behind, so clear the state between attempts.
clean13() {
  rm -f "$FAKE13/data/opencmu/state/receipt.env" \
        "$FAKE13/data/opencmu/state/receipt.json" \
        "$FAKE13/data/opencmu/state/installed.list"
}

if run13 --apply --experimental --tweaks 62-disable-touchscreen >/dev/null 2>&1; then
  fail "disable-touchscreen: ran without the boot hook"
fi
clean13
if OPENCMU_SSH_START=0 sh "$PAYLOAD/install.sh" --usb "$PAYLOAD" --root "$FAKE13" \
     --apply --experimental --tweaks 75-enable-ssh >/dev/null 2>&1; then
  fail "enable-ssh: ran without a public key"
fi
clean13
printf 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAI bench@opencmu\n' > "$TMP/id_ed25519.pub"
if OPENCMU_SSH_PUBKEY="$TMP/id_ed25519.pub" OPENCMU_SSH_START=0 \
   sh "$PAYLOAD/install.sh" --usb "$PAYLOAD" --root "$FAKE13" \
     --apply --experimental --tweaks 75-enable-ssh >/dev/null 2>&1; then
  fail "enable-ssh: accepted an ed25519 key"
fi
clean13
if OPENCMU_WIFI_PSK='correct horse battery staple' \
   sh "$PAYLOAD/install.sh" --usb "$PAYLOAD" --root "$FAKE13" \
     --apply --experimental --tweaks 76-enable-wifi-client >/dev/null 2>&1; then
  fail "wifi-client: ran without an SSID"
fi
clean13
if sh "$PAYLOAD/install.sh" --usb "$PAYLOAD" --root "$FAKE13" \
     --apply --experimental --tweaks 38-order-audio-sources >/dev/null 2>&1; then
  fail "order-audio-sources: ran without OPENCMU_AUDIO_ORDER"
fi
clean13
if OPENCMU_AUDIO_ORDER='BTAudio,NotAStockID' sh "$PAYLOAD/install.sh" --usb "$PAYLOAD" \
     --root "$FAKE13" --apply --experimental --tweaks 38-order-audio-sources >/dev/null 2>&1; then
  fail "order-audio-sources: accepted an unknown source ID"
fi
clean13
if OPENCMU_AUDIO_ORDER='BTAudio,BTAudio' sh "$PAYLOAD/install.sh" --usb "$PAYLOAD" \
     --root "$FAKE13" --apply --experimental --tweaks 38-order-audio-sources >/dev/null 2>&1; then
  fail "order-audio-sources: accepted a repeated source ID"
fi
clean13
pass "SSH and Wi-Fi client require their inputs"

# 17c. Apply once, clear the receipt to bypass the guard, then apply again over
# the patched tree: markers and service counts must not move.
run13 --apply --experimental --tweaks "$PLAN13" >/dev/null
rm -f "$FAKE13/data/opencmu/state/receipt.env" "$FAKE13/data/opencmu/state/receipt.json"
: > "$FAKE13/data/opencmu/state/installed.list"
run13 --apply --experimental --tweaks "$PLAN13" >/dev/null
[ "$(grep -cF 'autorun="no"' "$SM13")" = "18" ] || fail "disable batch duplicated on re-apply"
[ "$(grep -cF 'affinity_mask="0x02"' "$SM13")" = "4" ] || fail "wifi-core duplicated on re-apply"
[ "$(grep -cF 'opencmu:earlier-wifi-init' "$WF13")" = "1" ] || fail "earlier-wifi-init duplicated"
[ "$(grep -cF 'opencmu:no-blank-art' "$NP13")" = "1" ] || fail "no-blank-art duplicated"
[ "$(grep -cF 'opencmu:enable-ssh' "$SSH13")" = "1" ] || fail "enable-ssh duplicated"
[ "$(grep -cF 'opencmu:order-audio-sources' "$SY13")" = "1" ] ||
  fail "order-audio-sources duplicated on re-apply"
[ "$(grep -cF 'opencmu:select-bt-audio-first' "$SY13")" = "1" ] ||
  fail "select-bt-audio-first duplicated on re-apply"
[ "$(wc -l < "$KEYS13" | tr -d ' ')" = "1" ] || fail "enable-ssh: key file grew"
pass "ScreenTune-parity batch is idempotent"

# 17d. Re-applying 38 with a different order must fail instead of silently
# keeping the list that is already embedded.
clean13
if OPENCMU_AUDIO_ORDER='USB_A,BTAudio' sh "$PAYLOAD/install.sh" --usb "$PAYLOAD" \
     --root "$FAKE13" --apply --experimental --tweaks 38-order-audio-sources >/dev/null 2>&1; then
  fail "order-audio-sources: accepted a different order over an installed one"
fi
grep -qF 'preferredAudioSourceIds = "BTAudio,USB_A"' "$SY13" ||
  fail "order-audio-sources: the installed order changed on a refused re-apply"
clean13
pass "audio order refuses a conflicting re-apply"

# 17c. Missing anchors and missing services abort without writing.
FAKE14="$TMP/root14"
make_root "$FAKE14"
mkdir -p "$FAKE14/jci/scripts" "$FAKE14/jci/sm" \
         "$FAKE14/jci/gui/common/controls/NowPlaying4/js"
printf '#!/bin/sh\nstart_wifi() { :; }\n' > "$FAKE14/jci/scripts/start_wifi.sh"
printf 'var NowPlaying4Ctrl = function () {};\n' \
  > "$FAKE14/jci/gui/common/controls/NowPlaying4/js/NowPlaying4Ctrl.js"
printf '<service_manager>\n</service_manager>\n' > "$FAKE14/jci/sm/sm.conf"

for spec in \
  "54-wifi-boot-off-busy-core|$FAKE14/jci/sm/sm.conf" \
  "63-no-blank-art|$FAKE14/jci/gui/common/controls/NowPlaying4/js/NowPlaying4Ctrl.js" \
  "74-earlier-wifi-init|$FAKE14/jci/scripts/start_wifi.sh"; do
  tweak=${spec%%|*}
  file=${spec#*|}
  before=$(hash "$file")
  if sh "$PAYLOAD/install.sh" --usb "$PAYLOAD" --root "$FAKE14" \
       --apply --experimental --tweaks "$tweak" >/dev/null 2>&1; then
    fail "$tweak: accepted a missing anchor or service"
  fi
  [ "$(hash "$file")" = "$before" ] || fail "$tweak: wrote after a failed check"
done
pass "new tweaks abort before writing"

# A service set that is only partially present must abort too: patching only
# the services it finds would leave sm.conf half-disabled.
FAKE15="$TMP/root15"
make_root "$FAKE15"
mkdir -p "$FAKE15/jci/sm"
cat > "$FAKE15/jci/sm/sm.conf" <<'EOF'
<service_manager>
  <service name="jciSXMS" autorun="yes" retry_count="0">
    <path>/jci/svc/jciSXMS.so</path>
  </service>
</service_manager>
EOF
SM15="$FAKE15/jci/sm/sm.conf"
SM15BEFORE=$(hash "$SM15")
if sh "$PAYLOAD/install.sh" --usb "$PAYLOAD" --root "$FAKE15" \
     --apply --experimental --tweaks 46-disable-siriusxm >/dev/null 2>&1; then
  fail "partial service set was accepted"
fi
[ "$(hash "$SM15")" = "$SM15BEFORE" ] || fail "partial service patch still wrote sm.conf"
pass "partial service sets abort before writing"

# A10. Receipt safety, the state lock, --root validation, the free-space
# check, and the empty-literal guards.
FAKE16="$TMP/root16"
make_root "$FAKE16"
# An unsafe firmware string must be rejected before anything is written.
printf '[Info]\nJCI_SW_VER=74.00.324\\\n' > "$FAKE16/jci/version.ini"
err=$(sh "$PAYLOAD/install.sh" --usb "$PAYLOAD" --root "$FAKE16" --apply 2>&1 || true)
printf '%s\n' "$err" | grep -q 'unsafe for JSON' ||
  fail "unsafe firmware string was not rejected at the receipt"
[ ! -e "$FAKE16/data/opencmu/state/receipt.env" ] ||
  fail "unsafe receipt was written"

# The failed run left its lock behind. A live holder must be respected; once
# it dies, the next run must reclaim the lock.
mkdir -p "$FAKE16/data/opencmu/state/lock"
sleep 30 &
holder=$!
printf '%s\n' "$holder" > "$FAKE16/data/opencmu/state/lock/pid"
err=$(sh "$PAYLOAD/install.sh" --usb "$PAYLOAD" --root "$FAKE16" --apply 2>&1 || true)
printf '%s\n' "$err" | grep -q 'another installer run is active' ||
  fail "a live lock holder was not respected"
kill "$holder" 2>/dev/null || true
wait "$holder" 2>/dev/null || true

# df reporting a non-numeric size must abort instead of skipping the check.
mkdir -p "$TMP/fakedf"
cat > "$TMP/fakedf/df" <<'EOF'
#!/bin/sh
printf 'Filesystem 1024-blocks Used Available Capacity Mounted\n'
printf 'devfs 1024 512 n/a 50%% /\n'
EOF
chmod +x "$TMP/fakedf/df"
err=$(PATH="$TMP/fakedf:$PATH" sh "$PAYLOAD/install.sh" --usb "$PAYLOAD" \
  --root "$FAKE16" --apply 2>&1 || true)
printf '%s\n' "$err" | grep -q 'cannot determine free space' ||
  fail "an unusable df result did not abort the install"

# Clean version, dead lock: the next run must reclaim it, finish, and release
# the lock on both the apply and the rollback path.
printf '[Info]\nJCI_SW_VER=74.00.324\n' > "$FAKE16/jci/version.ini"
sh "$PAYLOAD/install.sh" --usb "$PAYLOAD" --root "$FAKE16" --apply >/dev/null
[ -f "$FAKE16/data/opencmu/example-marker.txt" ] ||
  fail "install did not complete after lock recovery"
[ ! -e "$FAKE16/data/opencmu/state/lock" ] ||
  fail "lock not released after a successful apply"
sh "$PAYLOAD/install.sh" --usb "$PAYLOAD" --root "$FAKE16" --apply --rollback >/dev/null
[ ! -e "$FAKE16/data/opencmu/state/lock" ] ||
  fail "lock not released after a rollback"
pass "receipt safety, df check, and lock behave"

# --root must reject an empty value and a missing directory.
err=$(sh "$PAYLOAD/install.sh" --usb "$PAYLOAD" --root "" --apply 2>&1 || true)
printf '%s\n' "$err" | grep -q 'must not be empty' ||
  fail "an empty --root was accepted"
err=$(sh "$PAYLOAD/install.sh" --usb "$PAYLOAD" --root "$TMP/no-such-root" --apply 2>&1 || true)
printf '%s\n' "$err" | grep -q 'root not found' ||
  fail "a missing --root was accepted"
pass "--root rejects empty and missing paths"

# A5. Empty literals and markers must be rejected: awk and grep treat them as
# "match everything", which used to report a false "already patched".
printf 'x\n' > "$TMP/empty-lit.txt"
printf 'block\n' > "$TMP/empty-block.txt"
err=$(sh -c '
  . "$1"
  . "$2"
  patch_subst "$3" "" "y"
' sh "$ROOT_DIR/installer/lib/common.sh" "$ROOT_DIR/installer/lib/patch.sh" \
  "$TMP/empty-lit.txt" 2>&1 || true)
printf '%s\n' "$err" | grep -q 'OLD must not be empty' ||
  fail "patch_subst accepted an empty OLD"
err=$(sh -c '
  . "$1"
  . "$2"
  append_once "$3" "" "$4"
' sh "$ROOT_DIR/installer/lib/common.sh" "$ROOT_DIR/installer/lib/patch.sh" \
  "$TMP/empty-lit.txt" "$TMP/empty-block.txt" 2>&1 || true)
printf '%s\n' "$err" | grep -q 'MARKER must not be empty' ||
  fail "append_once accepted an empty marker"
pass "empty literals and markers are rejected"

# 15. Read-only stock collector.
COLROOT="$TMP/collect/root"
COLUSB="$TMP/collect/usb"
mkdir -p "$COLROOT/jci/gui/apps/system/js" "$COLROOT/etc" "$COLUSB"
: > "$COLUSB/.opencmu-collect"
printf 'JCI_SW_VER=74.00.324\n' > "$COLROOT/jci/version.ini"
printf 'var systemApp = {};\n' > "$COLROOT/jci/gui/apps/system/js/systemApp.js"
printf 'Key = 1\n' > "$COLROOT/etc/dlt.conf"
SBEFORE=$(hash "$COLROOT/jci/gui/apps/system/js/systemApp.js")

OPENCMU_COLLECT_ROOT="$COLROOT" \
OPENCMU_COLLECT_FILES="$ROOT_DIR/builder/collect.files" \
  sh "$ROOT_DIR/builder/collect.sh" "$COLUSB" >/dev/null

DUMP="$COLUSB/opencmu-dump"
[ -f "$DUMP/DONE" ] || fail "collector did not record completion"
[ -f "$DUMP/files/jci/gui/apps/system/js/systemApp.js" ] || fail "collector missed a whitelisted file"
[ -f "$DUMP/files/etc/dlt.conf" ] || fail "collector missed a file outside /jci"
grep -q "  /jci/version.ini\$" "$DUMP/manifest.txt" || fail "collector manifest missing an entry"
grep -q '^MISSING  /jci/gui/framework/js/Websockets.js' "$DUMP/manifest.txt" ||
  fail "collector did not record a missing path"
[ "$(hash "$COLROOT/jci/gui/apps/system/js/systemApp.js")" = "$SBEFORE" ] ||
  fail "collector modified a source file"
pass "stock collector copies read-only"

# 15b. The collector payload carries the on-unit trigger and a checksum list.
if command -v python3 >/dev/null 2>&1; then
  sh "$ROOT_DIR/builder/build-collect.sh" "$TMP/collect-dist" >/dev/null
  [ -f "$TMP/collect-dist/bootstrap.sh" ] || fail "collector payload missing bootstrap.sh"
  [ -f "$TMP/collect-dist/collect.sh" ] || fail "collector payload missing collect.sh"
  [ -f "$TMP/collect-dist/files.txt" ] || fail "collector payload missing files.txt"
  [ -f "$TMP/collect-dist/.opencmu-collect" ] || fail "collector payload missing its marker"
  [ -f "$TMP/collect-dist/SHA256SUMS" ] || fail "collector payload missing SHA256SUMS"
  UPNAME=""
  for f in "$TMP/collect-dist"/*.up; do
    [ -f "$f" ] || continue
    UPNAME=${f##*/}
  done
  [ -n "$UPNAME" ] || fail "collector payload has no .up file"
  case "$UPNAME" in
    */*) fail "collector .up name contains a path separator" ;;
    *'.opencmu-collect'*) : ;;
    *) fail "collector .up name lacks the USB marker lookup" ;;
  esac
  pass "collector payload builds"
fi

# 18. Regression tests: persistent install.log, lock release on die(),
#     wifi-client wait validation & kill_matching(), and cluster-compass MONFILE.
FAKE17="$TMP/root17"
make_root "$FAKE17"
sh "$PAYLOAD/install.sh" --usb "$PAYLOAD" --root "$FAKE17" >/dev/null
[ ! -e "$FAKE17/data/opencmu/logs/install.log" ] ||
  fail "dry-run must not create install.log"
sh "$PAYLOAD/install.sh" --usb "$PAYLOAD" --root "$FAKE17" --apply >/dev/null
[ -s "$FAKE17/data/opencmu/logs/install.log" ] ||
  fail "apply did not write install.log"
grep -q 'INFO: install complete' "$FAKE17/data/opencmu/logs/install.log" ||
  fail "install.log missing completion line"
sh "$PAYLOAD/install.sh" --usb "$PAYLOAD" --root "$FAKE17" --apply --rollback >/dev/null
grep -q 'INFO: rollback complete' "$FAKE17/data/opencmu/logs/install.log" ||
  fail "install.log missing rollback line"

# Failing apply must release its lock in die().
mkdir -p "$FAKE17/jci/sm"
printf '[Info]\nJCI_SW_VER=74.00.324\n' > "$FAKE17/jci/version.ini"
printf '<service_manager>\n</service_manager>\n' > "$FAKE17/jci/sm/sm.conf"
if sh "$PAYLOAD/install.sh" --usb "$PAYLOAD" --root "$FAKE17" \
     --apply --experimental --tweaks 46-disable-siriusxm >/dev/null 2>&1; then
  fail "expected 46-disable-siriusxm to fail on empty sm.conf"
fi
[ ! -e "$FAKE17/data/opencmu/state/lock" ] ||
  fail "lock was not released after die()"
pass "install.log and lock release on die() behave"

# wifi-client wait validation.
FAKE18="$TMP/root18"
make_root "$FAKE18"
mkdir -p "$FAKE18/data/opencmu/boot.d"
printf 'ok\n' > "$FAKE18/data/opencmu/boot.d/README.txt"
for bad in 0 abc "10;id"; do
  if OPENCMU_WIFI_SSID="test" OPENCMU_WIFI_PSK="12345678" OPENCMU_WIFI_IFACE_WAIT="$bad" \
     sh "$PAYLOAD/install.sh" --usb "$PAYLOAD" --root "$FAKE18" \
       --apply --experimental --tweaks 76-enable-wifi-client >/dev/null 2>&1; then
    fail "wifi-client accepted invalid OPENCMU_WIFI_IFACE_WAIT=$bad"
  fi
  if OPENCMU_WIFI_SSID="test" OPENCMU_WIFI_PSK="12345678" OPENCMU_WIFI_ASSOC_WAIT="$bad" \
     sh "$PAYLOAD/install.sh" --usb "$PAYLOAD" --root "$FAKE18" \
       --apply --experimental --tweaks 76-enable-wifi-client >/dev/null 2>&1; then
    fail "wifi-client accepted invalid OPENCMU_WIFI_ASSOC_WAIT=$bad"
  fi
done
pass "wifi-client validates wait intervals"

# wifi-client kill_matching() must match literal substrings instead of '.*'.
WC_TMP="$TMP/wc-kill"
mkdir -p "$WC_TMP/bin"
printf "WIFI_IFACE='wlan0'\n" > "$WC_TMP/wifi.conf"
sleep 30 &
wc_match=$!
sleep 30 &
wc_other=$!
cat > "$WC_TMP/bin/ps" <<EOF
#!/bin/sh
printf '  PID USER     COMMAND\n'
printf '%s root     udhcpc -b -i wlan0\n' "$wc_match"
printf '%s root     udhcpc -b -i eth0\n' "$wc_other"
EOF
chmod +x "$WC_TMP/bin/ps"
PATH="$WC_TMP/bin:$PATH" \
OPENCMU_WIFI_CONF="$WC_TMP/wifi.conf" \
OPENCMU_WIFI_LOCK="$WC_TMP/lock" \
OPENCMU_WIFI_LOG="$WC_TMP/wifi.log" \
  sh "$ROOT_DIR/tweaks/76-enable-wifi-client/wifi-client.sh" --stop >/dev/null
sleep 0.2 2>/dev/null || sleep 1
if kill -0 "$wc_match" 2>/dev/null; then
  kill "$wc_match" "$wc_other" 2>/dev/null || true
  fail "wifi-client --stop missed udhcpc on wlan0"
fi
if ! kill -0 "$wc_other" 2>/dev/null; then
  fail "wifi-client --stop killed udhcpc on unrelated interface"
fi
kill "$wc_other" 2>/dev/null || true
wait "$wc_match" "$wc_other" 2>/dev/null || true
pass "wifi-client kill_matching matches literally"

# cluster-compass records dbus-monitor PID in MONFILE and terminates it on --stop.
CC_TMP="$TMP/cc-mon"
mkdir -p "$CC_TMP/bin"
cat > "$CC_TMP/bin/dbus-send" <<'EOF'
#!/bin/sh
exit 1
EOF
cat > "$CC_TMP/bin/dbus-monitor" <<'EOF'
#!/bin/sh
exec sleep 30
EOF
chmod +x "$CC_TMP/bin/dbus-send" "$CC_TMP/bin/dbus-monitor"
PATH="$CC_TMP/bin:$PATH" \
OPENCMU_COMPASS_LOCK="$CC_TMP/lock" \
OPENCMU_COMPASS_LOG="$CC_TMP/cc.log" \
  sh "$ROOT_DIR/tweaks/61-keep-cluster-compass/cluster-compass.sh" >/dev/null 2>&1 &
cc_pid=$!
i=0
while [ "$i" -lt 20 ] && [ ! -s "$CC_TMP/lock/monitor.pid" ]; do
  i=$((i + 1))
  sleep 0.1 2>/dev/null || sleep 1
done
[ -s "$CC_TMP/lock/monitor.pid" ] || {
  kill "$cc_pid" 2>/dev/null || true
  fail "cluster-compass did not write monitor.pid"
}
mon_pid=$(cat "$CC_TMP/lock/monitor.pid")
kill -0 "$mon_pid" 2>/dev/null || {
  kill "$cc_pid" 2>/dev/null || true
  fail "cluster-compass monitor.pid is not alive"
}
OPENCMU_COMPASS_LOCK="$CC_TMP/lock" \
OPENCMU_COMPASS_LOG="$CC_TMP/cc.log" \
  sh "$ROOT_DIR/tweaks/61-keep-cluster-compass/cluster-compass.sh" --stop >/dev/null 2>&1
wait "$cc_pid" 2>/dev/null || true
sleep 0.2 2>/dev/null || sleep 1
if kill -0 "$mon_pid" 2>/dev/null; then
  kill "$mon_pid" 2>/dev/null || true
  fail "cluster-compass --stop left dbus-monitor running"
fi
[ ! -e "$CC_TMP/lock" ] || fail "cluster-compass --stop left lock directory behind"
pass "cluster-compass records and stops dbus-monitor"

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

printf '\nall tests passed\n'
