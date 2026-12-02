#!/bin/sh
# shellcheck disable=SC2154
# The dictionary file name carries a region suffix, and a unit can ship more
# than one dictionary, so every file is resolved by content and patched.
count=0
for f in "$OPENCMU_ROOT"/jci/gui/resources/js/backupparking/backupparkingAppDict_*.js; do
  [ -f "$f" ] || continue
  if grep -qF -- '"BUC-SafetyText"' "$f"; then
    count=$((count + 1))
  fi
done

[ "$count" -gt 0 ] || die "no backupparking dictionary with BUC-SafetyText found"

for f in "$OPENCMU_ROOT"/jci/gui/resources/js/backupparking/backupparkingAppDict_*.js; do
  [ -f "$f" ] || continue
  if grep -qF -- '"BUC-SafetyText"' "$f"; then
    patch_quoted_value "$f" '"BUC-SafetyText"' ' '
  fi
done
