#!/bin/zsh
# Nightly snapshot of this Mac's Dyad databases into a backup folder.
#
#   $DEST_ROOT/<device-folder>/<YYYY-MM>/final/        completed months, written once
#   $DEST_ROOT/<device-folder>/<YYYY-MM>/<YYYY-MM-DD>/ current month, nightly; newest 7 kept
#
# Uses `logs.py backup` (SQLite online backup, verified .sqlite.gz), so it is safe while the recorder runs.
set -u
TOOLS=${0:A:h}
DATA_BASE="${DYAD_DATA_DIR:-$HOME/Library/Application Support/Dyad}"
[[ -d "$DATA_BASE/devices" ]] || DATA_BASE="$HOME/Library/Application Support/ActivityTracker"
DATA="$DATA_BASE/devices"
DEST_ROOT="${DYAD_BACKUP_DIR:-$HOME/Dropbox/DyadBackups}"
KEEP_NIGHTLY=7
PY=/usr/bin/python3

uuid=$(ioreg -rd1 -c IOPlatformExpertDevice | awk -F'"' '/IOPlatformUUID/{print $4}')
device_dir=$(ls -d "$DATA"/*-"${uuid[1,8]}" 2>/dev/null | head -1)
[[ -n $device_dir ]] || { echo "$(date -u +%FT%TZ) no device folder for $uuid under $DATA" >&2; exit 1; }
device=${device_dir:t}
current=$(date -u +%Y-%m)
today=$(date -u +%Y-%m-%d)   # UTC, same as the monthly DB names
rc=0

for db in "$device_dir"/<->-<->.sqlite(N); do
  month=${db:t:r}
  base="$DEST_ROOT/$device/$month"
  if [[ $month < $current ]]; then target=$base/final; else target=$base/$today; fi
  # A target only counts once its verified .sqlite.gz exists; a leftover folder from a failed run is retried.
  [[ -f $target/$month.sqlite.gz ]] && continue
  [[ -d $target ]] && rm -rf "$target"
  mkdir -p "$base"
  if $PY "$TOOLS/logs.py" backup "$db" "$target"; then
    echo "$(date -u +%FT%TZ) backed up $device/$month -> ${target:t}"
  else
    echo "$(date -u +%FT%TZ) FAILED $device/$month" >&2; rm -rf "$target"; rc=1
  fi
  if [[ $month == $current ]]; then
    # Drop failed/empty nightly folders, then keep the newest $KEEP_NIGHTLY good ones.
    for d in "$base"/<->-<->-<->(N/); do [[ -f $d/$month.sqlite.gz ]] || rm -rf "$d"; done
    nightly=("$base"/<->-<->-<->(N/On))
    for old in "${nightly[@]:$KEEP_NIGHTLY}"; do rm -rf "$old"; done
  fi
done
exit $rc
