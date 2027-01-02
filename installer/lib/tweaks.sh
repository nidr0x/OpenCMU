#!/bin/sh
# shellcheck disable=SC1091
# OpenCMU tweak helpers. Sourced by install.sh.

list_tweaks() {
  for dir in "$OPENCMU_USB"/tweaks/*/; do
    [ -f "$dir/tweak.env" ] || continue
    id=$(basename "$dir")
    (
      . "$dir/tweak.env"
      printf '%s\t%s\t%s\t%s\n' \
        "$id" "${TWEAK_RISK:-unknown}" "${TWEAK_EXPERIMENTAL:-0}" "${TWEAK_NAME:-$id}"
    )
  done
}

valid_tweak_id() {
  case "$1" in
    ''|.|..|*[!A-Za-z0-9._-]*) return 1 ;;
  esac
  return 0
}

# validate_tweak_files ID -> sets $dir after checking the whole tweak is usable.
# Used by preflight_tweak and by apply_tweak (including in dry-run), so a
# payload with a missing script fails the same way in every mode.
validate_tweak_files() {
  id=$1
  valid_tweak_id "$id" || die "invalid tweak id: $id"
  dir="$OPENCMU_USB/tweaks/$id"
  [ -f "$dir/tweak.env" ] || die "unknown tweak: $id"
  [ -f "$dir/apply.sh" ] || die "tweak has no apply.sh: $id"
  [ -f "$dir/rollback.sh" ] || die "tweak has no rollback.sh: $id"
}

dedup_plan() {
  _dp_out=""
  _dp_seen=" "
  for _dp_id in $1; do
    case "$_dp_seen" in
      *" $_dp_id "*) continue ;;
    esac
    _dp_seen="$_dp_seen$_dp_id "
    _dp_out="${_dp_out:+$_dp_out }$_dp_id"
  done
  printf '%s\n' "$_dp_out"
}

preflight_tweak() {
  validate_tweak_files "$1"
  id=$1
  seen_before=${2:-}
  full_plan=${3:-}
  dir="$OPENCMU_USB/tweaks/$id"

  TWEAK_EXPERIMENTAL=0
  TWEAK_REQUIRES=""
  TWEAK_REQUIRES_PATH=""
  . "$dir/tweak.env"

  if [ "${TWEAK_EXPERIMENTAL:-0}" = "1" ] && [ "${OPENCMU_ENABLE_EXPERIMENTAL:-0}" != "1" ]; then
    if [ "${OPENCMU_DRY_RUN:-1}" = "1" ]; then
      warn "experimental tweak skipped without --experimental: $id"
    else
      die "experimental tweak requires --experimental: $id"
    fi
  fi

  if [ -n "${TWEAK_REQUIRES:-}" ]; then
    for _req in $TWEAK_REQUIRES; do
      case " $seen_before " in
        *" $_req "*) continue ;;
      esac
      case " $full_plan " in
        *" $_req "*) die "tweak $id requires $_req to be listed before it" ;;
      esac
      if [ -n "${TWEAK_REQUIRES_PATH:-}" ] && [ -e "$OPENCMU_ROOT/$TWEAK_REQUIRES_PATH" ]; then
        continue
      fi
      die "tweak $id requires $_req"
    done
  fi
}

apply_tweak() {
  validate_tweak_files "$1"
  id=$1
  dir="$OPENCMU_USB/tweaks/$id"

  TWEAK_EXPERIMENTAL=0
  . "$dir/tweak.env"

  if [ "${TWEAK_EXPERIMENTAL:-0}" = "1" ] && [ "${OPENCMU_ENABLE_EXPERIMENTAL:-0}" != "1" ]; then
    if [ "$OPENCMU_DRY_RUN" -eq 1 ]; then
      warn "experimental tweak skipped without --experimental: $id"
      return 0
    fi
    die "experimental tweak requires --experimental: $id"
  fi

  if [ "$OPENCMU_DRY_RUN" -eq 1 ]; then
    log "would apply: $id - ${TWEAK_NAME:-$id}"
    return 0
  fi

  log "applying: $id - ${TWEAK_NAME:-$id}"
  printf '%s\n' "$id" >> "$OPENCMU_STATE/installed.list"
  sync "$OPENCMU_STATE/installed.list" 2>/dev/null || sync
  # The subshell runs outside any || context: errexit inside it must stay
  # effective, so the exit code is captured here and checked afterwards.
  set +e
  ( set -eu; . "$dir/apply.sh" )
  tweak_rc=$?
  set -e
  if [ "$tweak_rc" -ne 0 ]; then
    if [ "${OPENCMU_AUTO_ROLLBACK:-0}" = "1" ]; then
      warn "tweak failed: $id (auto-rollback requested)"
      return "$tweak_rc"
    fi
    die "tweak failed: $id (recorded for rollback)"
  fi
}

rollback_tweak() {
  id=$1
  valid_tweak_id "$id" || die "invalid tweak id: $id"
  dir="$OPENCMU_USB/tweaks/$id"

  [ -d "$dir" ] || die "tweak not present in payload: $id (keep the original USB)"
  [ -f "$dir/rollback.sh" ] || die "no rollback.sh for tweak: $id"

  log "rolling back: $id"
  set +e
  ( set -eu; . "$dir/rollback.sh" )
  tweak_rc=$?
  set -e
  [ "$tweak_rc" -eq 0 ] || die "rollback failed: $id"
}
