#!/bin/sh
# shellcheck disable=SC2154
for f in "$OPENCMU_ROOT"/jci/gui/resources/js/backupparking/backupparkingAppDict_*.js; do
  [ -f "$f" ] || continue
  rel=$(_rel_to_root "$f")
  [ -f "$OPENCMU_BACKUP/$rel" ] || [ -f "$OPENCMU_BACKUP/${f#/}" ] || continue
  rollback_path "$f"
done
