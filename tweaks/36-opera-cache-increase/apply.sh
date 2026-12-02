#!/bin/sh
# shellcheck disable=SC2154
# Stock 74.00.324 ships the Opera disk cache disabled ([Disk Cache] Enabled=0)
# and tiny (Size=2000 KB), so every redraw re-reads images from the unit.
# Enable it and raise the size. The memory cache ([Cache] Figure/Document) is
# left alone on purpose: raising it trades RAM the UI needs.
target="$OPENCMU_ROOT/jci/opera/opera_home/opera.ini"

patch_line_after_once "$target" '[Disk Cache]' 'Enabled=0' 'Enabled=1'
# "Size=" is not unique in opera.ini (Multimedia Stream Size=4096), and the
# stock value itself vanishes after the first patch, so anchor on the section
# and probe idempotency with the new value.
patch_line_after_once "$target" '[Disk Cache]' 'Size=2000' 'Size=8000'
