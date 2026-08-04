# BirdNET-Pi off-box backup

Nightly backup of the Pi's database and recordings to the NAS.

Everything here runs on a **workstation**, not on the Pi — which is why it lives
in its own top-level directory rather than in `scripts/`. `scripts/` is deployed
onto the Pi; nothing in `backup/` ever is. Keeping it separate also means
merging upstream BirdNET-Pi changes never touches these files.

## Why the workstation is in the path

The Pi is on `10.0.1.0/24` and the NAS is on `10.0.0.0/24`. The router forwards
`10.0.0.x → 10.0.1.x`, but not the reverse: from the Pi, ICMP to `10.0.0.16`
gets 100% loss and TCP/445 hangs rather than being refused, which is a firewall
drop rather than a missing route. So the Pi cannot push to the NAS, and this
Mac — which reaches both — has to pull from one and write to the other.

rsync reads over SSH and writes straight to the mounted share, so the 42 GB
archive is never staged locally.

### Removing the workstation from the path

This is a router change, not something a script can arrange. In the UniFi
console, add a firewall rule permitting the Pi to reach the NAS:

    action:      Allow
    source:      10.0.1.205   (the Pi — give it a DHCP reservation first)
    destination: 10.0.0.16
    port:        445/tcp      (SMB)

Verify with `nc -vz 10.0.0.16 445` on the Pi. Once that passes, the Pi can mount
the share itself with `cifs-utils` and run the sync from a systemd timer, and
this Mac drops out entirely. Note the trade-off: it widens the IoT VLAN's access
to your main network, which is the isolation you presumably set up on purpose.

Until then, backups only happen when the Mac is awake and on the home network.

## Setup

```sh
cp backup/birdnet-backup.conf.example backup/birdnet-backup.conf
$EDITOR backup/birdnet-backup.conf          # host, paths, retention
```

SSH key auth to the Pi must work **without an ssh-agent**, because launchd jobs
do not inherit one:

```sh
env -u SSH_AUTH_SOCK ssh -o BatchMode=yes bpi true && echo OK
```

If that fails, the key is passphrase-protected; add a dedicated passphraseless
key for the backup, or load it into the login keychain.

One-time reorganisation of the older backup (renames within the share, so it is
near-instant, and preserves ~21 GB that would otherwise be re-pulled):

```sh
backup/migrate-existing-backup.sh -n        # inspect first
backup/migrate-existing-backup.sh
```

Then a dry run, then the real thing:

```sh
backup/birdnet-backup.sh -n
backup/birdnet-backup.sh
```

## Run it manually

This is the supported way to run it — see the next section for why it is not
scheduled.

```sh
caffeinate -s backup/birdnet-backup.sh
```

`caffeinate -s` keeps the Mac awake for the duration while on AC power, which
matters because a full catch-up run takes hours. On battery the machine still
sleeps; `--partial` keeps the progress and the next run resumes from it.

It must be started from a terminal, not from launchd or cron — again, see below.

## Why this is not on a schedule

**macOS blocks launchd-spawned processes from network volumes**, and a
background job gets no prompt to fix it.

A LaunchAgent was tried first and failed every night. It fired on time and
exited 0, but every run stopped at:

    SKIP: /Volumes/Personal-Drive/backup/birdnet-pi is not writable: \
    touch: ...: Operation not permitted

The same script, same user, seconds apart, tells the whole story:

| Launched from | `ls` the share | `touch` a file |
| ------------- | -------------- | -------------- |
| a terminal    | ok             | ok             |
| launchd       | fail           | Operation not permitted |

`Operation not permitted` is EPERM from TCC, not a filesystem error. The same
launchd job writes `~/Library/Logs` happily, so it is not a general permissions
problem — it is specifically the network volume. A terminal has been granted
that access; a bare LaunchAgent inherits nothing.

Fixing it means granting Full Disk Access, which can only be done by hand in
System Settings and cannot be scripted. Two ways, if you ever want the schedule
back:

- Wrap the script in a small `.app` and grant Full Disk Access to that alone.
  Narrow, and it appears in System Settings under its own name.
- Grant Full Disk Access to `/bin/bash`. One click, but then *every* shell
  script on the machine has it.

[`local.birdnet-backup.plist`](local.birdnet-backup.plist) is kept here for that
case. It runs at 22:00 daily and is loaded with:

```sh
cp backup/local.birdnet-backup.plist ~/Library/LaunchAgents/
launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/local.birdnet-backup.plist
```

**Do not load it without granting the access first** — it will skip silently
every night and look like a working backup. Verify a grant took effect by
running the script from launchd and checking the log says `Preflight OK`:

```sh
launchctl kickstart -p gui/$(id -u)/local.birdnet-backup
tail -5 ~/Library/Logs/birdnet-backup/backup-*.log
```

## What a run does

It first checks that the share is genuinely mounted and writable and that the Pi
answers over SSH. **If either is missing it logs `SKIP:` and exits 0** — nothing
is written. The failure above is exactly this check earning its keep.

When both are present:

1. **Database.** `sqlite3 .backup` snapshots `birds.db` on the Pi (~7s), which
   is verified with `pragma integrity_check` before it is shipped and rotated
   in. The analyser writes continuously and the Pi runs `journal_mode=delete`,
   so a plain file copy can tear and there is no WAL to recover from. Stored
   compressed and dated, ~8 MB per day.
2. **Config.** `birdnet.conf`, `BirdDB.txt` and the species lists as a dated
   `tar.gz`.
3. **Recordings.** Incremental rsync of `By_Date` and `Charts`.

No BirdNET service is stopped, so it is safe to run at any time.

## Layout on the NAS

```
backup/birdnet-pi/
  db/          birds-2026-08-04.db.gz        30 daily snapshots
  config/      config-2026-08-04.tar.gz      30 daily bundles
  recordings/  By_Date/  Charts/             mirrored, not versioned
  .last-success
```

Run logs: `~/Library/Logs/birdnet-backup/`. Follow a run with
`tail -f ~/Library/Logs/birdnet-backup/backup-*.log`.

## Restoring

Recordings are plain files — copy back the directories you need.

Database:

```sh
gunzip -c /Volumes/Personal-Drive/backup/birdnet-pi/db/birds-2026-08-04.db.gz > birds.db
sqlite3 birds.db "pragma integrity_check; select count(*) from detections;"
```

Then, on the Pi, stop services before swapping the file in — replacing a
database underneath a running analyser corrupts it:

```sh
~/BirdNET-Pi/scripts/stop_core_services.sh
cp birds.db ~/BirdNET-Pi/scripts/birds.db
~/BirdNET-Pi/scripts/restart_services.sh
```

For a full rebuild onto a fresh Pi, the repo's own
[`scripts/backup_data.sh`](../scripts/backup_data.sh) `-a restore` path expects a
single tar built by its own `-a backup`, which is not what this produces. Restore
the pieces individually instead: config bundle, then database, then recordings.

## Design notes

Things that are deliberate, and that will look wrong if you change them:

- **`--modify-window=1` is load-bearing.** SMB timestamp granularity is coarser
  than local filesystems. Without it, rsync judges every file changed and
  re-copies all 42 GB nightly. With it, a warm run transfers zero files.
- **`By_Date` and `Charts` are named explicitly.** `Extracted/`'s top level is
  symlinks into the BirdNET-Pi web root. Syncing the parent follows them; that
  is what left a pile of identical 1067-byte files in the previous backup.
- **`--no-perms --no-owner --no-group`**, i.e. not `-a`. SMB cannot represent
  POSIX ownership, and asking it to produces per-file errors on every run.
- **`DELETE=0` by default.** The Pi's disk sits around 94% full and prunes old
  recordings over time. Mirroring deletions would erase the only remaining copy
  of exactly the material worth keeping, so the NAS accumulates instead — the
  backup doubles as an offload.
- **macOS 26 ships openrsync**, not GNU rsync 3.x. The flags used here are
  verified against it; `--info=progress2` and friends are not assumed.
- **Do not read `--stats` in a dry run.** openrsync counts what it actually
  transferred, so `-n` always reports `Number of files transferred: 0`, even
  against an empty destination — GNU rsync instead reports what it *would* have
  sent. `-n` therefore forces `-v`, and the per-file listing is the real
  preview. `Number of files:` (the enumeration) is still meaningful.

## Caveats

This copies to one NAS on the same LAN. It is not offsite, and a fire, theft, or
ransomware event takes both copies. For the database that is cheap to fix — it
compresses to ~8 MB, small enough to also push somewhere off-network.
