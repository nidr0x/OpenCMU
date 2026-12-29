#!/bin/sh
# shellcheck disable=SC1091
# OpenCMU manifest and firmware helpers. Sourced by install.sh.

load_manifest() {
  [ -f "$OPENCMU_USB/manifest.env" ] || die "manifest.env missing"
  . "$OPENCMU_USB/manifest.env"

  [ "${MANIFEST_SCHEMA:-}" = "1" ] || die "unsupported manifest schema: ${MANIFEST_SCHEMA:-none}"
  [ -n "${PROJECT_NAME:-}" ] || die "manifest missing PROJECT_NAME"
  [ -n "${PROJECT_VERSION:-}" ] || die "manifest missing PROJECT_VERSION"
  [ -n "${FIRMWARE_MIN:-}" ] || die "manifest missing FIRMWARE_MIN"
  [ -n "${FIRMWARE_MAX:-}" ] || die "manifest missing FIRMWARE_MAX"
  [ -n "${DEFAULT_TWEAKS:-}" ] || die "manifest missing DEFAULT_TWEAKS"
}

check_firmware() {
  vi="$OPENCMU_ROOT/jci/version.ini"

  if [ ! -f "$vi" ]; then
    if [ "$OPENCMU_FORCE" -eq 1 ]; then
      warn "missing $vi; continuing because --force was passed"
      ver="unknown"
      return 0
    fi
    die "missing $vi (use --force only on a bench root)"
  fi

  ver=$(awk -F= '/^[[:space:]]*JCI_SW_VER[[:space:]]*=/ {
    v = $2
    gsub(/[[:space:]"]/, "", v)
    # Stock 74.00.324 ships JCI_SW_VER="MAZ_CMU-150_74.00.324". Versions are
    # compared on the numeric part only: drop everything up to the last "_",
    # which leaves bare versions such as 74.00.324 untouched.
    sub(/^.*_/, "", v)
    print v
    exit
  }' "$vi")

  [ -n "$ver" ] || die "JCI_SW_VER not found in $vi"
  log "firmware: $ver (allowed: $FIRMWARE_MIN .. $FIRMWARE_MAX)"

  version_ge "$ver" "$FIRMWARE_MIN" || die "firmware $ver is older than $FIRMWARE_MIN"
  version_le "$ver" "$FIRMWARE_MAX" || die "firmware $ver is newer than $FIRMWARE_MAX"
}

_lookup_sha256() {
  awk -v f="$2" 'length($0) >= 67 && substr($0, 65, 2) == "  " && substr($0, 67) == f { print substr($0, 1, 64); exit }' "$1"
}

_verify_rel_file() {
  _vf_sums=$1
  _vf_rel=$2
  [ -f "$OPENCMU_USB/$_vf_rel" ] || return 0
  _vf_expected=$(_lookup_sha256 "$_vf_sums" "$_vf_rel")
  [ -n "$_vf_expected" ] || die "payload file missing from SHA256SUMS: $_vf_rel"
  _vf_actual=$(sha256_file "$OPENCMU_USB/$_vf_rel")
  [ "$_vf_actual" = "$_vf_expected" ] || die "payload checksum mismatch: $_vf_rel"
}

verify_payload_hashes() {
  _vp_sums="$OPENCMU_USB/SHA256SUMS"
  [ -f "$_vp_sums" ] || return 0

  _verify_rel_file "$_vp_sums" "manifest.env"
  _verify_rel_file "$_vp_sums" "install.sh"
  for _vp_lib in "$OPENCMU_USB"/lib/*.sh; do
    [ -f "$_vp_lib" ] || continue
    _verify_rel_file "$_vp_sums" "lib/${_vp_lib##*/}"
  done

  for _vp_id in $1; do
    valid_tweak_id "$_vp_id" || die "invalid tweak id: $_vp_id"
    for _vp_f in "$OPENCMU_USB/tweaks/$_vp_id"/*; do
      [ -f "$_vp_f" ] || continue
      _vp_base=${_vp_f##*/}
      [ "$_vp_base" = "tweak.local.env" ] && continue
      _verify_rel_file "$_vp_sums" "tweaks/$_vp_id/$_vp_base"
    done
  done

  log "payload checksums verified"
}
