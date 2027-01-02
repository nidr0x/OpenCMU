#!/bin/sh
# shellcheck disable=SC1091
# OpenCMU installer.
# Runs on the CMU, or against a fake root for testing.
set -eu

SELF_DIR=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
. "$SELF_DIR/lib/common.sh"
. "$SELF_DIR/lib/manifest.sh"
. "$SELF_DIR/lib/patch.sh"
. "$SELF_DIR/lib/tweaks.sh"

USB_DIR=""
ROOT="/"
DRY_RUN=1
ROLLBACK=0
FORCE=0
EXPERIMENTAL=0
TWEAKS=""
CLI_TWEAKS=""
CLI_EXPERIMENTAL=0
AUTO_ROLLBACK=0
CLI_AUTO_ROLLBACK=0
PROFILE=""
LIST=0
STATUS=0
VERIFY=0
DIFF=0
PRUNE_BACKUPS=0
KEEP_BACKUPS=3

usage() {
  cat <<'EOF'
usage: install.sh [options]

  --usb PATH          payload directory (default: this script's directory)
  --root PATH         target root (default: /; use a fake root for testing)
  --apply             actually change files (default is dry-run)
  --dry-run           print the plan only (default)
  --rollback          restore the last receipt's backup (needs --apply)
  --tweaks "A B"      tweak ids to apply (default: manifest DEFAULT_TWEAKS)
  --profile PATH      load tweaks and OPENCMU_* variables from a profile file
  --status            show current install state and exit
  --verify            verify the last install's receipt, backup, and files
  --diff              show diff between active backup and current target files
  --prune-backups     remove old backup directories (keeps newest --keep N and active)
  --keep N            number of recent backups to keep with --prune-backups (default: 3)
  --list              list available tweaks and exit
  --experimental      allow tweaks marked TWEAK_EXPERIMENTAL=1
  --auto-rollback     roll back automatically if a tweak fails during --apply
  --force             allow a missing /jci/version.ini (bench roots only)
  -h, --help          show this help
EOF
}

need_value() {
  [ $# -ge 2 ] || die "missing value for $1"
}

while [ $# -gt 0 ]; do
  case "$1" in
    --usb)          need_value "$@"; USB_DIR=$2; shift 2 ;;
    --root)
      need_value "$@"
      [ -n "$2" ] || die "--root value must not be empty"
      ROOT=$2
      shift 2
      ;;
    --apply)        DRY_RUN=0; shift ;;
    --dry-run)      DRY_RUN=1; shift ;;
    --rollback)     ROLLBACK=1; shift ;;
    --tweaks)       need_value "$@"; TWEAKS=$2; CLI_TWEAKS=$2; shift 2 ;;
    --profile)      need_value "$@"; PROFILE=$2; shift 2 ;;
    --status)       STATUS=1; shift ;;
    --verify)       VERIFY=1; shift ;;
    --diff)         DIFF=1; shift ;;
    --prune-backups) PRUNE_BACKUPS=1; shift ;;
    --keep)         need_value "$@"; KEEP_BACKUPS=$2; shift 2 ;;
    --list)         LIST=1; shift ;;
    --experimental) EXPERIMENTAL=1; CLI_EXPERIMENTAL=1; shift ;;
    --auto-rollback) AUTO_ROLLBACK=1; CLI_AUTO_ROLLBACK=1; shift ;;
    --force)        FORCE=1; shift ;;
    -h|--help)      usage; exit 0 ;;
    *)              die "unknown argument: $1" ;;
  esac
done

[ -n "$USB_DIR" ] || USB_DIR=$SELF_DIR
[ -d "$USB_DIR" ] || die "payload directory not found: $USB_DIR"
[ -f "$USB_DIR/manifest.env" ] || die "manifest.env not found in $USB_DIR"

ROOT=${ROOT%/}
[ -n "$ROOT" ] || ROOT=/
if [ "$LIST" -eq 0 ]; then
  [ -d "$ROOT" ] || die "root not found: $ROOT"
  # Canonicalize so backups, receipts and the lock all record the same path,
  # whichever spelling (symlink, trailing dot, relative) the caller used.
  ROOT=$(CDPATH='' cd -- "$ROOT" && pwd)
fi

export OPENCMU_ROOT="$ROOT"
export OPENCMU_USB="$USB_DIR"
export OPENCMU_STATE="$ROOT/data/opencmu/state"
OPENCMU_BACKUP="$ROOT/data/opencmu/backups/$(date +%Y%m%d-%H%M%S)-$$"
export OPENCMU_BACKUP
export OPENCMU_LOG="$ROOT/data/opencmu/logs/install.log"
export OPENCMU_DRY_RUN="$DRY_RUN"
export OPENCMU_FORCE="$FORCE"
export OPENCMU_ENABLE_EXPERIMENTAL="$EXPERIMENTAL"

ver="unknown"

check_free_space() {
  _fs_dir=$1
  _fs_avail=$(df -Pk "$_fs_dir" 2>/dev/null | awk 'NR==2 {print $4}')
  case "$_fs_avail" in
    ''|*[!0-9]*)
      die "cannot determine free space on $_fs_dir (df failed or printed no numeric size)"
      ;;
    *)
      [ "$_fs_avail" -ge 10240 ] || die "less than 10 MB free on $_fs_dir"
      ;;
  esac
}

ensure_state() {
  mkdir -p "$OPENCMU_STATE" "$OPENCMU_BACKUP" "$(dirname "$OPENCMU_LOG")"
  [ -f "$OPENCMU_STATE/installed.list" ] || : > "$OPENCMU_STATE/installed.list"
  [ -w "$OPENCMU_STATE" ] || die "state directory is not writable: $OPENCMU_STATE"
  check_free_space "$OPENCMU_ROOT"
  check_free_space "$OPENCMU_STATE"
}

# Serialize writes to the state directory. atomic_write() clears the EXIT
# traps, so cleanup cannot depend on a trap: the lock is released explicitly
# on the success paths, and a lock left behind by a dead process is detected
# through its pid file on the next run.
acquire_lock() {
  lockdir="$OPENCMU_STATE/lock"
  mkdir -p "$OPENCMU_STATE"
  if mkdir "$lockdir" 2>/dev/null; then
    printf '%s\n' "$$" > "$lockdir/pid"
    return 0
  fi
  lock_pid=$(cat "$lockdir/pid" 2>/dev/null || printf '')
  case "$lock_pid" in
    ''|*[!0-9]*)
      warn "removing unreadable installer lock: $lockdir"
      ;;
    *)
      if kill -0 "$lock_pid" 2>/dev/null; then
        die "another installer run is active (pid $lock_pid); if that is wrong, remove $lockdir"
      fi
      warn "removing stale installer lock (pid $lock_pid is gone)"
      ;;
  esac
  rm -f "$lockdir/pid"
  rmdir "$lockdir" 2>/dev/null || true
  mkdir "$lockdir" 2>/dev/null || die "cannot acquire installer lock: $lockdir"
  printf '%s\n' "$$" > "$lockdir/pid"
}

# release_lock: only removes a lock this process owns.
release_lock() {
  lockdir="$OPENCMU_STATE/lock"
  [ -d "$lockdir" ] || return 0
  lock_pid=$(cat "$lockdir/pid" 2>/dev/null || printf '')
  [ "$lock_pid" = "$$" ] || return 0
  rm -f "$lockdir/pid"
  rmdir "$lockdir" 2>/dev/null || true
}

write_receipt() {
  ids=$1
  # Validate before touching the state directory: an unsafe value must not
  # leave a half-written receipt behind.
  case "$PROJECT_NAME$PROJECT_VERSION${ver:-}$OPENCMU_BACKUP$ids" in
    *\"*|*\\*|*"	"*|*"
"*) die "receipt contains characters that are unsafe for JSON" ;;
  esac

  _wr_rel="/data/opencmu/backups/$(basename "$OPENCMU_BACKUP")"
  ts=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  {
    echo "PROJECT=\"$PROJECT_NAME\""
    echo "VERSION=\"$PROJECT_VERSION\""
    echo "INSTALLED_AT=$ts"
    echo "FIRMWARE=\"${ver:-unknown}\""
    echo "BACKUP_DIR=\"$OPENCMU_BACKUP\""
    echo "BACKUP_REL=\"$_wr_rel\""
    echo "TWEAKS=\"$ids\""
  } > "$OPENCMU_STATE/receipt.env.tmp"
  sync "$OPENCMU_STATE/receipt.env.tmp" 2>/dev/null || sync
  mv "$OPENCMU_STATE/receipt.env.tmp" "$OPENCMU_STATE/receipt.env"

  json_ids=""
  json_details=""
  for id in $ids; do
    json_ids="${json_ids}\"$id\","
    t_name=$id
    t_risk="unknown"
    if [ -f "$OPENCMU_USB/tweaks/$id/tweak.env" ]; then
      t_meta=$(
        TWEAK_NAME=""
        TWEAK_RISK=""
        # shellcheck disable=SC1090
        . "$OPENCMU_USB/tweaks/$id/tweak.env"
        printf '%s\n%s\n' "${TWEAK_NAME:-$id}" "${TWEAK_RISK:-unknown}"
      )
      t_name=$(printf '%s\n' "$t_meta" | sed -n '1p' | awk '{ gsub(/["\\\t\r]/, ""); print }')
      t_risk=$(printf '%s\n' "$t_meta" | sed -n '2p' | awk '{ gsub(/["\\\t\r]/, ""); print }')
    fi
    json_details="${json_details}{\"id\":\"$id\",\"name\":\"$t_name\",\"risk\":\"$t_risk\"},"
  done
  json_ids=${json_ids%,}
  json_details=${json_details%,}
  printf '{"project":"%s","version":"%s","installed_at":"%s","firmware":"%s","tweaks":[%s],"tweak_details":[%s],"backup_dir":"%s","backup_rel":"%s"}\n' \
    "$PROJECT_NAME" "$PROJECT_VERSION" "$ts" "${ver:-unknown}" "$json_ids" "$json_details" "$OPENCMU_BACKUP" "$_wr_rel" \
    > "$OPENCMU_STATE/receipt.json.tmp"
  sync "$OPENCMU_STATE/receipt.json.tmp" 2>/dev/null || sync
  mv "$OPENCMU_STATE/receipt.json.tmp" "$OPENCMU_STATE/receipt.json"
}

resolve_backup_dir() {
  if [ -n "${BACKUP_DIR:-}" ] && [ -d "$BACKUP_DIR" ]; then
    return 0
  fi
  if [ -n "${BACKUP_REL:-}" ]; then
    _rb_candidate="$OPENCMU_ROOT/${BACKUP_REL#/}"
    if [ -d "$_rb_candidate" ]; then
      BACKUP_DIR="$_rb_candidate"
      return 0
    fi
  fi
  return 1
}

sync_dashboard() {
  [ -d "$OPENCMU_USB/app" ] || return 0
  [ -f "$OPENCMU_STATE/receipt.json" ] || return 0
  _sd_dst="$OPENCMU_ROOT/data/opencmu/app"
  mkdir -p "$_sd_dst"
  cp -R "$OPENCMU_USB/app/." "$_sd_dst/"
  cp "$OPENCMU_STATE/receipt.json" "$_sd_dst/state.json.tmp"
  sync "$_sd_dst/state.json.tmp" 2>/dev/null || sync
  mv "$_sd_dst/state.json.tmp" "$_sd_dst/state.json"
}

load_profile() {
  [ -n "$PROFILE" ] || return 0
  [ -f "$PROFILE" ] || die "profile not found: $PROFILE"
  set -a
  # shellcheck disable=SC1090
  . "$PROFILE"
  set +a
  [ -n "$CLI_TWEAKS" ] && TWEAKS=$CLI_TWEAKS
  [ "$CLI_EXPERIMENTAL" -eq 1 ] && EXPERIMENTAL=1
  [ "$CLI_AUTO_ROLLBACK" -eq 1 ] && AUTO_ROLLBACK=1
  export OPENCMU_ENABLE_EXPERIMENTAL="$EXPERIMENTAL"
  export OPENCMU_AUTO_ROLLBACK="$AUTO_ROLLBACK"
  log "profile: $PROFILE"
}

do_status() {
  if [ ! -f "$OPENCMU_STATE/receipt.env" ]; then
    log "status: not installed"
    return 0
  fi
  # shellcheck disable=SC1090
  . "$OPENCMU_STATE/receipt.env"
  log "status: installed"
  log "project: ${PROJECT:-unknown} ${VERSION:-unknown}"
  log "firmware: ${FIRMWARE:-unknown}"
  log "installed_at: ${INSTALLED_AT:-unknown}"
  log "backup_dir: ${BACKUP_DIR:-missing}"
  log "tweaks: ${TWEAKS:-none}"

  if [ -d "$OPENCMU_ROOT/data/opencmu/boot.d" ]; then
    _hooks=""
    for _hf in "$OPENCMU_ROOT/data/opencmu/boot.d"/*.sh; do
      [ -f "$_hf" ] && [ -x "$_hf" ] || continue
      _hooks="${_hooks:+$_hooks }${_hf##*/}"
    done
    [ -n "$_hooks" ] && log "boot_hooks: $_hooks"
  fi

  if [ -f "$OPENCMU_STATE/lock/pid" ]; then
    _lpid=$(cat "$OPENCMU_STATE/lock/pid" 2>/dev/null || printf '')
    case "$_lpid" in
      ''|*[!0-9]*) warn "unreadable installer lock in $OPENCMU_STATE/lock" ;;
      *)
        if kill -0 "$_lpid" 2>/dev/null; then
          warn "installer lock active (pid $_lpid)"
        else
          warn "stale installer lock (pid $_lpid is gone)"
        fi
        ;;
    esac
  fi
  return 0
}

do_verify() {
  [ -f "$OPENCMU_STATE/receipt.env" ] || die "no receipt; nothing to verify"
  # shellcheck disable=SC1090
  . "$OPENCMU_STATE/receipt.env"
  resolve_backup_dir || die "backup directory missing: ${BACKUP_DIR:-none}"
  [ -f "$OPENCMU_STATE/receipt.json" ] || die "receipt.json missing"
  [ -f "$OPENCMU_STATE/installed.list" ] || die "installed.list missing"

  if [ -s "$OPENCMU_STATE/installed.list" ]; then
    while IFS= read -r _vid || [ -n "$_vid" ]; do
      [ -n "$_vid" ] || continue
      valid_tweak_id "$_vid" || die "invalid tweak id in installed.list: $_vid"
      [ -f "$OPENCMU_USB/tweaks/$_vid/rollback.sh" ] || die "missing rollback script for $_vid"
    done < "$OPENCMU_STATE/installed.list"
    verify_payload_hashes "$(tr '\n' ' ' < "$OPENCMU_STATE/installed.list")"
  fi

  if [ -f "$BACKUP_DIR/.created" ]; then
    while IFS= read -r _cp || [ -n "$_cp" ]; do
      [ -n "$_cp" ] || continue
      case "$_cp" in
        /*) _ctarget=$_cp ;;
        *)  _ctarget="${OPENCMU_ROOT%/}/$_cp" ;;
      esac
      [ -e "$_ctarget" ] || die "created file missing: $_ctarget"
    done < "$BACKUP_DIR/.created"
  fi

  if [ -f "$BACKUP_DIR/.sha256" ]; then
    while IFS= read -r _sline || [ -n "$_sline" ]; do
      [ -n "$_sline" ] || continue
      _sexp=${_sline%%  *}
      _srel=${_sline#*  }
      [ -f "$BACKUP_DIR/$_srel" ] || die "backup file missing: $_srel"
      _sact=$(sha256_file "$BACKUP_DIR/$_srel")
      [ "$_sact" = "$_sexp" ] || die "backup checksum mismatch: $_srel"
    done < "$BACKUP_DIR/.sha256"
  fi

  _vtmp=$(mktemp "${TMPDIR:-/tmp}/opencmu-verify.XXXXXX")
  _vfail=""
  find "$BACKUP_DIR" -type f ! -name .created ! -name .sha256 > "$_vtmp"
  while IFS= read -r _bf; do
    [ -n "$_bf" ] || continue
    _vrel=${_bf#"$BACKUP_DIR/"}
    _vtarget="${OPENCMU_ROOT%/}/$_vrel"
    if [ ! -e "$_vtarget" ] || [ -L "$_vtarget" ]; then
      _vfail=$_vtarget
      break
    fi
  done < "$_vtmp"
  rm -f "$_vtmp"
  [ -z "$_vfail" ] || die "target missing or symlink: $_vfail"

  log "verify: ok"
  return 0
}

do_diff() {
  [ -f "$OPENCMU_STATE/receipt.env" ] || die "no receipt; nothing to diff"
  # shellcheck disable=SC1090
  . "$OPENCMU_STATE/receipt.env"
  resolve_backup_dir || die "backup directory missing: ${BACKUP_DIR:-${BACKUP_REL:-none}}"

  if [ -f "$BACKUP_DIR/.created" ]; then
    while IFS= read -r _cp || [ -n "$_cp" ]; do
      [ -n "$_cp" ] || continue
      printf 'created: /%s\n' "${_cp#/}"
    done < "$BACKUP_DIR/.created"
  fi

  _dtmp=$(mktemp "${TMPDIR:-/tmp}/opencmu-diff.XXXXXX")
  find "$BACKUP_DIR" -type f ! -name .created ! -name .sha256 | LC_ALL=C sort > "$_dtmp"
  while IFS= read -r _bf; do
    [ -n "$_bf" ] || continue
    _drel=${_bf#"$BACKUP_DIR/"}
    _dtarget="${OPENCMU_ROOT%/}/$_drel"
    if [ ! -e "$_dtarget" ]; then
      printf 'missing: /%s\n' "$_drel"
      continue
    fi
    set +e
    diff -u "$_bf" "$_dtarget"
    set -e
  done < "$_dtmp"
  rm -f "$_dtmp"
  return 0
}

do_prune_backups() {
  case "$KEEP_BACKUPS" in
    ''|*[!0-9]*|0) die "--keep must be a positive integer: $KEEP_BACKUPS" ;;
  esac

  _pb_base="$OPENCMU_ROOT/data/opencmu/backups"
  if [ ! -d "$_pb_base" ]; then
    log "prune-backups: no backups directory"
    return 0
  fi

  _pb_active=""
  if [ -f "$OPENCMU_STATE/receipt.env" ]; then
    # shellcheck disable=SC1090
    . "$OPENCMU_STATE/receipt.env"
    if resolve_backup_dir; then
      _pb_active=$(basename "$BACKUP_DIR")
    fi
  fi

  _pb_list=$(mktemp "${TMPDIR:-/tmp}/opencmu-prune.XXXXXX")
  find "$_pb_base" -mindepth 1 -maxdepth 1 -type d | LC_ALL=C sort -r > "$_pb_list"

  _pb_kept=0
  _pb_removed=0
  [ "$DRY_RUN" -eq 0 ] && acquire_lock
  while IFS= read -r _pd; do
    [ -n "$_pd" ] || continue
    _pname=$(basename "$_pd")
    if [ -n "$_pb_active" ] && [ "$_pname" = "$_pb_active" ]; then
      log "keep (active): $_pname"
      continue
    fi
    if [ "$_pb_kept" -lt "$KEEP_BACKUPS" ]; then
      _pb_kept=$((_pb_kept + 1))
      log "keep: $_pname"
      continue
    fi
    if [ "$DRY_RUN" -eq 1 ]; then
      log "would prune: $_pname"
    else
      rm -rf "$_pd"
      log "pruned: $_pname"
    fi
    _pb_removed=$((_pb_removed + 1))
  done < "$_pb_list"
  rm -f "$_pb_list"
  [ "$DRY_RUN" -eq 0 ] && release_lock

  if [ "$DRY_RUN" -eq 1 ]; then
    log "prune-backups dry-run complete ($((_pb_removed)) would be removed)"
  else
    log "prune-backups complete ($((_pb_removed)) removed)"
  fi
  return 0
}

do_rollback() {
  [ -f "$OPENCMU_STATE/receipt.env" ] || die "no receipt; cannot rollback automatically"
  . "$OPENCMU_STATE/receipt.env"
  [ -n "${BACKUP_DIR:-}" ] || [ -n "${BACKUP_REL:-}" ] || die "receipt has no BACKUP_DIR"
  resolve_backup_dir || die "backup directory missing: ${BACKUP_DIR:-${BACKUP_REL:-none}}"

  OPENCMU_BACKUP="$BACKUP_DIR"
  export OPENCMU_BACKUP

  if [ "$DRY_RUN" -eq 1 ]; then
    if [ ! -s "$OPENCMU_STATE/installed.list" ]; then
      log "rollback plan (dry-run): no tweaks recorded"
    else
      log "rollback plan (dry-run): $(tr '\n' ' ' < "$OPENCMU_STATE/installed.list")"
      log "re-run with --apply --rollback to restore"
    fi
    return 0
  fi

  acquire_lock
  mkdir -p "$(dirname "$OPENCMU_LOG")"
  if [ ! -s "$OPENCMU_STATE/installed.list" ]; then
    if [ -s "$OPENCMU_BACKUP/.created" ] || [ -n "$(find "$OPENCMU_BACKUP" -type f ! -name .created ! -name .sha256 | head -n 1)" ]; then
      warn "installed.list is empty but $OPENCMU_BACKUP contains backups"
      warn "nothing was rolled back; inspect the backup and remove $OPENCMU_STATE/receipt.env manually"
      release_lock
      return 1
    fi
    log "no changes recorded; clearing receipt"
    rm -f "$OPENCMU_STATE/receipt.env" "$OPENCMU_STATE/receipt.json" \
          "$OPENCMU_ROOT/data/opencmu/app/state.json"
    release_lock
    return 0
  fi

  verify_payload_hashes "$(tr '\n' ' ' < "$OPENCMU_STATE/installed.list")"
  for id in $(reverse_file "$OPENCMU_STATE/installed.list"); do
    rollback_tweak "$id"
  done

  rm -f "$OPENCMU_STATE/installed.list" "$OPENCMU_STATE/receipt.env" \
        "$OPENCMU_STATE/receipt.json" "$OPENCMU_ROOT/data/opencmu/app/state.json"
  release_lock
  log "rollback complete; backups kept in $OPENCMU_BACKUP"
}

main() {
  need_cmd awk
  load_manifest

  if [ "$LIST" -eq 1 ]; then
    list_tweaks
    return 0
  fi

  if [ "$STATUS" -eq 1 ]; then
    do_status
    return 0
  fi

  if [ "$VERIFY" -eq 1 ]; then
    do_verify
    return 0
  fi

  if [ "$DIFF" -eq 1 ]; then
    do_diff
    return 0
  fi

  if [ "$PRUNE_BACKUPS" -eq 1 ]; then
    do_prune_backups
    return 0
  fi

  if [ "$ROLLBACK" -eq 1 ]; then
    do_rollback || return 1
    return 0
  fi

  load_profile
  check_firmware

  plan=${TWEAKS:-$DEFAULT_TWEAKS}
  [ -n "$plan" ] || die "no tweaks selected"
  plan=$(dedup_plan "$plan")

  log "payload: $PROJECT_NAME $PROJECT_VERSION"
  log "root: $OPENCMU_ROOT"
  log "plan: $plan"

  if [ "$DRY_RUN" -eq 1 ]; then
    seen_before=""
    for id in $plan; do
      preflight_tweak "$id" "$seen_before" "$plan"
      seen_before="${seen_before:+$seen_before }$id"
    done
    verify_payload_hashes "$plan"
    if [ -f "$OPENCMU_STATE/receipt.env" ]; then
      warn "a previous install is recorded in $OPENCMU_STATE; run --apply --rollback first"
    fi
    for id in $plan; do
      apply_tweak "$id"
    done
    log "dry-run complete; re-run with --apply to change files"
    return 0
  fi

  seen_before=""
  for id in $plan; do
    preflight_tweak "$id" "$seen_before" "$plan"
    seen_before="${seen_before:+$seen_before }$id"
  done

  if [ -f "$OPENCMU_STATE/receipt.env" ]; then
    die "a previous install is recorded in $OPENCMU_STATE; run --apply --rollback first"
  fi

  ensure_state
  verify_payload_hashes "$plan"
  export OPENCMU_AUTO_ROLLBACK="$AUTO_ROLLBACK"
  acquire_lock
  mkdir -p "$(dirname "$OPENCMU_LOG")"
  write_receipt "$plan"
  for id in $plan; do
    if ! apply_tweak "$id"; then
      if [ "$AUTO_ROLLBACK" -eq 1 ]; then
        warn "running automatic rollback"
        for _rid in $(reverse_file "$OPENCMU_STATE/installed.list"); do
          rollback_tweak "$_rid"
        done
        rm -f "$OPENCMU_STATE/installed.list" "$OPENCMU_STATE/receipt.env" \
              "$OPENCMU_STATE/receipt.json" "$OPENCMU_ROOT/data/opencmu/app/state.json"
        die "install failed on $id; automatic rollback complete"
      fi
      die "tweak failed: $id (recorded for rollback)"
    fi
  done

  write_receipt "$plan"
  sync_dashboard
  release_lock
  log "install complete"
  log "receipt: $OPENCMU_STATE/receipt.env"
}

main
