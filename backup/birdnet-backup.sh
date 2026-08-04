#!/usr/bin/env bash
#
# Back up a BirdNET-Pi to a NAS share.
#
# This runs on a workstation that can reach both machines, because the Pi sits
# on an isolated VLAN and cannot open connections to the NAS itself. rsync reads
# over ssh and writes straight to the mounted share, so the full recording
# archive is never staged on this machine.
#
# Safe to run at any time: the database is snapshotted with sqlite3's online
# backup API rather than copied from under the analyser, and no BirdNET service
# is stopped.
#
# Usage: birdnet-backup.sh [-n] [-v] [-c CONFIG]
#   -n  dry run: report what would transfer, change nothing
#   -v  verbose: name every file transferred
#   -c  use an alternate config file

set -euo pipefail

readonly SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
readonly START_EPOCH=$(date +%s)

DRY_RUN=0
VERBOSE=0
CONFIG="${SCRIPT_DIR}/birdnet-backup.conf"

while getopts "nvc:h" opt; do
  case "$opt" in
    n) DRY_RUN=1 ;;
    v) VERBOSE=1 ;;
    c) CONFIG="$OPTARG" ;;
    h) sed -n '3,20p' "${BASH_SOURCE[0]}"; exit 0 ;;
    *) echo "Usage: $0 [-n] [-v] [-c CONFIG]" >&2; exit 2 ;;
  esac
done

# --- Configuration ------------------------------------------------------------

PI_HOST=bpi
PI_HOME=/home/bugs
MOUNT_ROOT=/Volumes/Personal-Drive
DEST_ROOT=/Volumes/Personal-Drive/backup/birdnet-pi
DB_KEEP=30
CONFIG_KEEP=30
LOG_KEEP=60
DELETE=0
SSH_TIMEOUT=15

if [ -f "$CONFIG" ]; then
  # shellcheck disable=SC1090
  source "$CONFIG"
fi

readonly LOG_DIR="${HOME}/Library/Logs/birdnet-backup"
readonly STAMP=$(date +%Y-%m-%d)
readonly LOG_FILE="${LOG_DIR}/backup-$(date +%Y-%m-%d_%H%M%S).log"
readonly LOCK_DIR="${TMPDIR:-/tmp}/birdnet-backup.lock"
readonly SSH_OPTS=(-o BatchMode=yes -o ConnectTimeout="$SSH_TIMEOUT")

mkdir -p "$LOG_DIR"

# --- Logging ------------------------------------------------------------------

log() { printf '%s  %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" | tee -a "$LOG_FILE"; }
die() { log "ERROR: $*"; exit 1; }

# A skip is a normal outcome, not a failure: the laptop is often shut or off the
# network at 22:00. Exit 0 so launchd does not treat it as a crash.
skip() { log "SKIP: $*"; exit 0; }

human() {
  awk -v b="$1" 'BEGIN {
    split("B KB MB GB TB", u, " ")
    i = 1
    while (b >= 1024 && i < 5) { b /= 1024; i++ }
    printf (i == 1 ? "%d %s\n" : "%.1f %s\n"), b, u[i]
  }'
}

# --- Locking ------------------------------------------------------------------

# mkdir is atomic; macOS has no flock(1). A previous run that died without
# cleaning up leaves a stale directory, so age it out after six hours.
acquire_lock() {
  if ! mkdir "$LOCK_DIR" 2>/dev/null; then
    local age
    age=$(( $(date +%s) - $(stat -f %m "$LOCK_DIR" 2>/dev/null || date +%s) ))
    if [ "$age" -gt 21600 ]; then
      log "Removing stale lock (age ${age}s)"
      rm -rf "$LOCK_DIR"
      mkdir "$LOCK_DIR" 2>/dev/null || skip "could not acquire lock"
    else
      skip "another backup is already running (lock age ${age}s)"
    fi
  fi
  trap 'rm -rf "$LOCK_DIR"' EXIT
}

# --- Preflight ----------------------------------------------------------------

preflight() {
  # A live mount, not a leftover directory. If the share is not mounted, macOS
  # may still leave /Volumes/... lying around, and rsyncing into that would look
  # like a successful backup of nothing.
  mount | grep -qF " on ${MOUNT_ROOT} " \
    || skip "NAS share is not mounted at ${MOUNT_ROOT}"

  [ -d "$DEST_ROOT" ] || {
    [ "$DRY_RUN" -eq 1 ] && log "Would create ${DEST_ROOT}" || mkdir -p "$DEST_ROOT"
  }

  # Prove it is writable rather than assuming; SMB shares can mount read-only.
  # Keep the actual error: "Operation not permitted" (macOS denying this
  # process access to a network volume) needs a completely different fix from
  # "Permission denied" or a disconnected share, and swallowing stderr here
  # makes the two indistinguishable in the morning.
  local probe="${DEST_ROOT}/.write-probe.$$"
  if [ "$DRY_RUN" -eq 0 ]; then
    local err
    if ! err=$(touch "$probe" 2>&1); then
      skip "${DEST_ROOT} is not writable: ${err:-unknown error}"
    fi
    rm -f "$probe"
  fi

  ssh "${SSH_OPTS[@]}" "$PI_HOST" true 2>/dev/null \
    || skip "Pi (${PI_HOST}) is not reachable"

  log "Preflight OK: ${PI_HOST} reachable, ${MOUNT_ROOT} mounted and writable"
}

# --- Stage 1: database --------------------------------------------------------

# sqlite3's .backup takes a consistent snapshot of a database that is being
# written to. A plain file copy of birds.db can tear, and the Pi runs in
# journal_mode=delete, so there is no WAL to recover the difference from.
backup_database() {
  local dest_dir="${DEST_ROOT}/db"
  local target="${dest_dir}/birds-${STAMP}.db.gz"

  if [ "$DRY_RUN" -eq 1 ]; then
    log "Would snapshot birds.db -> ${target}"
    return
  fi

  mkdir -p "$dest_dir"
  local tmp="${dest_dir}/.birds-${STAMP}.db.gz.partial"

  log "Snapshotting database on the Pi"
  if ! ssh "${SSH_OPTS[@]}" "$PI_HOST" bash -s -- "${PI_HOME}/BirdNET-Pi/scripts/birds.db" \
      > "$tmp" <<'REMOTE'
set -euo pipefail
DB="$1"
[ -f "$DB" ] || { echo "database not found: $DB" >&2; exit 1; }

# Need room for a second copy of the database; the Pi runs close to full.
need=$(( $(stat -c %s "$DB") / 1024 * 2 ))
avail=$(df -Pk /tmp | awk 'NR==2 {print $4}')
[ "$avail" -gt "$need" ] || { echo "not enough space in /tmp on the Pi" >&2; exit 1; }

T=$(mktemp /tmp/birds-XXXXXX.db)
trap 'rm -f "$T"' EXIT
sqlite3 "$DB" ".backup '$T'"

# Verify before shipping, so a corrupt snapshot cannot quietly rotate a good
# one out of the retention window.
[ "$(sqlite3 "$T" 'pragma integrity_check;')" = "ok" ] \
  || { echo "integrity check FAILED on snapshot" >&2; exit 1; }

gzip -c "$T"
REMOTE
  then
    rm -f "$tmp"
    die "database snapshot failed"
  fi

  [ -s "$tmp" ] || { rm -f "$tmp"; die "database snapshot was empty"; }

  # Only now does it become the day's snapshot: a partial transfer never lands
  # under the real name.
  mv "$tmp" "$target"
  log "Database saved: $(human "$(stat -f %z "$target")") -> $(basename "$target")"

  prune "$dest_dir" 'birds-*.db.gz' "$DB_KEEP" "database snapshots"
}

# --- Stage 2: configuration ---------------------------------------------------

# Small, and worthless without the matching database, so it is versioned
# alongside it as a dated bundle rather than mirrored.
backup_config() {
  local dest_dir="${DEST_ROOT}/config"
  local target="${dest_dir}/config-${STAMP}.tar.gz"

  if [ "$DRY_RUN" -eq 1 ]; then
    log "Would archive config -> ${target}"
    return
  fi

  mkdir -p "$dest_dir"
  local tmp="${dest_dir}/.config-${STAMP}.tar.gz.partial"

  log "Archiving configuration and BirdDB.txt"
  if ! ssh "${SSH_OPTS[@]}" "$PI_HOST" bash -s -- "${PI_HOME}/BirdNET-Pi" \
      > "$tmp" <<'REMOTE'
set -euo pipefail
cd "$1"
files=()
for f in birdnet.conf BirdDB.txt apprise.txt body.txt \
         exclude_species_list.txt include_species_list.txt \
         confirmed_species_list.txt \
         scripts/blacklisted_images.txt scripts/disk_check_exclude.txt; do
  [ -f "$f" ] && files+=("$f")
done
[ ${#files[@]} -gt 0 ] || { echo "no config files found" >&2; exit 1; }
tar -czf - "${files[@]}"
REMOTE
  then
    rm -f "$tmp"
    die "config archive failed"
  fi

  [ -s "$tmp" ] || { rm -f "$tmp"; die "config archive was empty"; }
  mv "$tmp" "$target"
  log "Config saved: $(human "$(stat -f %z "$target")") -> $(basename "$target")"

  prune "$dest_dir" 'config-*.tar.gz' "$CONFIG_KEEP" "config bundles"
}

# --- Stage 3: recordings ------------------------------------------------------

# By_Date and Charts are named explicitly rather than syncing Extracted/, whose
# top level is a pile of symlinks into the BirdNET-Pi web root. Following those
# is what filled the previous backup with junk.
backup_recordings() {
  local args=(
    -rlt                      # recurse, keep symlinks as symlinks, keep mtimes
    --no-perms --no-owner --no-group   # SMB cannot represent POSIX ownership
    --modify-window=1         # SMB timestamps are coarse; without this every
                              # run re-copies the entire archive
    --exclude='.DS_Store' --exclude='._*'
    --partial                 # a 20 GB first run must survive an interruption
    --stats
  )
  # -v is forced under -n on purpose. openrsync's --stats counts what it
  # *actually* transferred, which in a dry run is always zero -- it will report
  # "Number of files transferred: 0" even against an empty destination, unlike
  # GNU rsync, which reports what it would have sent. The per-file listing from
  # -v is the only honest preview of the delta.
  [ "$DRY_RUN" -eq 1 ] && args+=(-n -v)
  [ "$VERBOSE" -eq 1 ] && args+=(-v)
  [ "$DELETE" -eq 1 ] && args+=(--delete)

  local pair
  for pair in "Extracted/By_Date:By_Date" "Extracted/Charts:Charts"; do
    local src="${PI_HOME}/BirdSongs/${pair%%:*}"
    local dst="${DEST_ROOT}/recordings/${pair##*:}"

    [ "$DRY_RUN" -eq 0 ] && mkdir -p "$dst"
    log "Syncing ${pair##*:}"

    # errexit off around the pipeline so a non-zero rsync does not kill the run
    # before its exit code can be classified. PIPESTATUS must be read by the
    # very next command, or it is overwritten.
    local rc=0
    set +e
    rsync "${args[@]}" -e "ssh ${SSH_OPTS[*]}" \
      "${PI_HOST}:${src}/" "${dst}/" 2>&1 \
      | grep -vE 'post-quantum|store now, decrypt later|may need to be upgraded|^\*\* ' \
      | tee -a "$LOG_FILE"
    rc=${PIPESTATUS[0]}
    set -e
    # 24 means source files vanished mid-transfer. The Pi is analysing live, so
    # a detection directory can be rewritten while we read it; that is expected.
    if [ "$rc" -ne 0 ] && [ "$rc" -ne 24 ]; then
      die "rsync of ${pair##*:} failed with exit ${rc}"
    fi
    [ "$rc" -eq 24 ] && log "Note: some files changed during transfer (rsync 24), will resync next run"
  done
}

# --- Retention ----------------------------------------------------------------

prune() {
  local dir="$1" glob="$2" keep="$3" what="$4"

  # Scoped with `local`, not inlined on the assignment below. A bare
  # `IFS=$'\n' old=(...)` leaves IFS changed for the rest of the run, and
  # `${SSH_OPTS[*]}` in stage 3 joins on its first character -- which would
  # hand rsync a newline-mangled `-e ssh ...`.
  local IFS=$'\n'
  local -a old
  # shellcheck disable=SC2207
  old=($(find "$dir" -maxdepth 1 -name "$glob" -type f \
         -exec stat -f '%m %N' {} + 2>/dev/null \
         | sort -rn | tail -n +$((keep + 1)) | cut -d' ' -f2-))
  [ "${#old[@]}" -eq 0 ] && return 0
  local f
  for f in "${old[@]}"; do
    [ -n "$f" ] && rm -f "$f"
  done
  log "Pruned ${#old[@]} old ${what} (keeping ${keep})"
}

prune_logs() {
  # shellcheck disable=SC2012
  ls -t "${LOG_DIR}"/backup-*.log 2>/dev/null | tail -n +$((LOG_KEEP + 1)) \
    | while read -r f; do rm -f "$f"; done
}

# --- Main ---------------------------------------------------------------------

main() {
  local mode=""
  [ "$DRY_RUN" -eq 1 ] && mode=" (DRY RUN)"
  log "===== BirdNET-Pi backup starting${mode} ====="
  acquire_lock
  preflight
  backup_database
  backup_config
  backup_recordings

  if [ "$DRY_RUN" -eq 0 ]; then
    date '+%Y-%m-%d %H:%M:%S' > "${DEST_ROOT}/.last-success"
  fi

  local elapsed=$(( $(date +%s) - START_EPOCH ))
  log "===== Completed in $((elapsed / 60))m $((elapsed % 60))s ====="
  prune_logs
}

main "$@"
