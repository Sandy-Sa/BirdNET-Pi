#!/usr/bin/env bash
#
# One-time reorganisation of the pre-existing backup into the layout that
# birdnet-backup.sh expects.
#
# Worth doing rather than starting from scratch: the existing recordings carry
# timestamps that match the Pi exactly, so rsync accepts them as current and
# skips them. Deleting first would mean re-pulling about 21 GB over wifi for no
# gain. This only renames directories within the share, which the NAS does as a
# metadata operation.
#
# Before:                              After:
#   BirdSongs/Extracted/By_Date/  ->     recordings/By_Date/
#   BirdSongs/April-2026/         ->     (removed: empty, and raw segments the
#   BirdSongs/Extracted/*.php     ->      Pi already deleted)
#   birds-backup.db               ->     db/birds-<mtime-date>.db.gz
#
# Usage: migrate-existing-backup.sh [-n] [-c CONFIG]
#   -n  dry run: print every action, change nothing

set -euo pipefail

readonly SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"

DRY_RUN=0
CONFIG="${SCRIPT_DIR}/birdnet-backup.conf"

while getopts "nc:h" opt; do
  case "$opt" in
    n) DRY_RUN=1 ;;
    c) CONFIG="$OPTARG" ;;
    h) sed -n '3,20p' "${BASH_SOURCE[0]}"; exit 0 ;;
    *) echo "Usage: $0 [-n] [-c CONFIG]" >&2; exit 2 ;;
  esac
done

MOUNT_ROOT=/Volumes/Personal-Drive
DEST_ROOT=/Volumes/Personal-Drive/backup/birdnet-pi

if [ -f "$CONFIG" ]; then
  # shellcheck disable=SC1090
  source "$CONFIG"
fi

say() { printf '%s\n' "$*"; }
run() {
  if [ "$DRY_RUN" -eq 1 ]; then
    say "  would: $*"
  else
    say "  $*"
    "$@"
  fi
}

mount | grep -qF " on ${MOUNT_ROOT} " || {
  say "ERROR: NAS share is not mounted at ${MOUNT_ROOT}"
  exit 1
}
[ -d "$DEST_ROOT" ] || { say "ERROR: ${DEST_ROOT} does not exist"; exit 1; }

[ "$DRY_RUN" -eq 1 ] && say "DRY RUN -- nothing will be changed" && say ""

OLD_BY_DATE="${DEST_ROOT}/BirdSongs/Extracted/By_Date"
NEW_BY_DATE="${DEST_ROOT}/recordings/By_Date"

# --- 1. Move the recordings into the new tree ---------------------------------

say "1. Recordings"
if [ -d "$OLD_BY_DATE" ] && [ ! -d "$NEW_BY_DATE" ]; then
  count=$(find "$OLD_BY_DATE" -maxdepth 1 -type d | wc -l | tr -d ' ')
  say "  found ${OLD_BY_DATE} (~$((count - 1)) date directories)"
  run mkdir -p "${DEST_ROOT}/recordings"
  run mv "$OLD_BY_DATE" "$NEW_BY_DATE"
elif [ -d "$NEW_BY_DATE" ]; then
  say "  ${NEW_BY_DATE} already exists, nothing to move"
else
  say "  no existing By_Date found, the first backup will create it"
fi

# --- 2. Fold the loose database copy into the dated series --------------------

say "2. Database"
OLD_DB="${DEST_ROOT}/birds-backup.db"
if [ -f "$OLD_DB" ]; then
  # Name it for the day it was taken, not today, so the retention window does
  # not mistake a months-old copy for a fresh snapshot.
  db_date=$(stat -f '%Sm' -t '%Y-%m-%d' "$OLD_DB")
  target="${DEST_ROOT}/db/birds-${db_date}.db.gz"
  say "  ${OLD_DB} dates from ${db_date}"
  run mkdir -p "${DEST_ROOT}/db"
  if [ "$DRY_RUN" -eq 1 ]; then
    say "  would: gzip -c ${OLD_DB} > ${target} && rm ${OLD_DB}"
  else
    gzip -c "$OLD_DB" > "${target}.partial"
    mv "${target}.partial" "$target"
    rm -f "$OLD_DB"
    say "  archived as $(basename "$target")"
  fi
else
  say "  no loose birds-backup.db, nothing to fold in"
fi

# --- 3. Drop what should never have been copied -------------------------------

# What remains under BirdSongs/ once the recordings have moved out is the
# wreckage of the old backup following the symlinks in Extracted/ -- pointers
# into the BirdNET-Pi web root, which landed as 1067-byte stubs -- plus
# .DS_Store litter and the monthly directories, whose raw segments the Pi
# deleted long ago.
#
# The check below is on total size rather than file types or counts. Over SMB
# those symlinks are reported inconsistently: `find -type f` matches them while
# `find -type l` does not, and a recursive walk disagrees with `-maxdepth 1`.
# Size is the one signal the share reports reliably, and it is also the signal
# that actually matters -- real recordings are large, wreckage is not.
readonly LEFTOVER_MAX_MB=100

say "3. Cleanup"
if [ -d "${DEST_ROOT}/BirdSongs" ]; then
  if [ "$DRY_RUN" -eq 1 ] && [ -d "$OLD_BY_DATE" ]; then
    # The recordings are still in place, so measuring now would just weigh the
    # 21 GB archive that step 1 is about to move out from under this.
    say "  after the move, BirdSongs/ should hold only web-root symlink stubs,"
    say "  .DS_Store files and the near-empty monthly directories"
    say "  would: rm -rf ${DEST_ROOT}/BirdSongs, if under ${LEFTOVER_MAX_MB} MB"
  else
    left_kb=$(du -sk "${DEST_ROOT}/BirdSongs" 2>/dev/null | awk '{print $1}')
    say "  BirdSongs/ leftovers: $((left_kb / 1024)) MB"

    if [ "$left_kb" -gt $((LEFTOVER_MAX_MB * 1024)) ]; then
      # Refuse rather than guess. Deleting is not reversible, and the entire
      # point of this tree is to be the copy that survives.
      say "  NOT removing BirdSongs/: more than ${LEFTOVER_MAX_MB} MB remains,"
      say "  which means it holds something this script did not expect. Inspect:"
      say "    du -sh ${DEST_ROOT}/BirdSongs/*"
    else
      run rm -rf "${DEST_ROOT}/BirdSongs"
    fi
  fi
fi

ds=$(find "$DEST_ROOT" -name '.DS_Store' 2>/dev/null | wc -l | tr -d ' ')
say "  removing ${ds} .DS_Store files"
if [ "$DRY_RUN" -eq 0 ]; then
  find "$DEST_ROOT" -name '.DS_Store' -delete 2>/dev/null || true
fi

say ""
say "Done. Layout now:"
if [ "$DRY_RUN" -eq 0 ]; then
  ls -1 "$DEST_ROOT" 2>/dev/null | sed 's/^/  /'
fi
say ""
say "Next: backup/birdnet-backup.sh -n     (dry run, confirms the delta)"
