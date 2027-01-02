#!/bin/sh
# OpenCMU USB entrypoint.
# Finds the payload directory and hands control to install.sh.
# When invoked without arguments and opencmu.profile exists on the USB root,
# it loads that profile and applies only when OPENCMU_AUTO_APPLY=1.
set -eu

SELF=$0
case "$SELF" in
  */*) USB_DIR=$(CDPATH='' cd -- "$(dirname -- "$SELF")" && pwd) ;;
  *)   USB_DIR=$(pwd) ;;
esac

ROOT_HINT="/"
if [ $# -eq 0 ] && [ -f "$USB_DIR/opencmu.profile" ]; then
  auto_apply=$(
    OPENCMU_AUTO_APPLY=0
    # shellcheck disable=SC1091
    . "$USB_DIR/opencmu.profile"
    printf '%s\n' "${OPENCMU_AUTO_APPLY:-0}"
  )
  set -- --profile "$USB_DIR/opencmu.profile"
  if [ "$auto_apply" = "1" ]; then
    set -- "$@" --apply --auto-rollback
  fi
else
  _prev=""
  for _arg in "$@"; do
    if [ "$_prev" = "--root" ]; then
      ROOT_HINT=$_arg
      break
    fi
    _prev=$_arg
  done
fi

set +e
/bin/sh "$USB_DIR/install.sh" --usb "$USB_DIR" "$@"
rc=$?
set -e

if [ -w "$USB_DIR" ] && [ "${OPENCMU_USB_EXPORT_LOGS:-1}" = "1" ]; then
  _log_src="${ROOT_HINT%/}/data/opencmu/logs/install.log"
  _rec_src="${ROOT_HINT%/}/data/opencmu/state/receipt.json"
  if [ -f "$_log_src" ] || [ -f "$_rec_src" ]; then
    mkdir -p "$USB_DIR/opencmu-logs" 2>/dev/null || true
    [ -f "$_log_src" ] && cp "$_log_src" "$USB_DIR/opencmu-logs/install.log" 2>/dev/null || true
    [ -f "$_rec_src" ] && cp "$_rec_src" "$USB_DIR/opencmu-logs/receipt.json" 2>/dev/null || true
    sync 2>/dev/null || true
  fi
fi

exit "$rc"
