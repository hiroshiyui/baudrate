#!/bin/sh
# Pulls Baudrate backups from the server to this machine (ADR 0028).
#
# Backups live on the server for a week; this keeps a longer history somewhere
# the server cannot reach. It is a *pull*: the server holds no credential for
# this machine, and nothing here is ever sent back.
#
# Usage: pull-backups.sh   (settings come from the environment)
#
#   BAUDRATE_BACKUP_HOST         user@host of the restricted pull account
#   BAUDRATE_BACKUP_PORT         SSH port (default 22)
#   BAUDRATE_BACKUP_KEY          SSH key for it (default ~/.ssh/baudrate-backup-pull)
#   BAUDRATE_BACKUP_DEST         where to keep copies (default ~/Backups/baudrate)
#   BAUDRATE_BACKUP_KEEP         copies to keep here (default 30)
#   BAUDRATE_BACKUP_STALE_HOURS  warn above this age (default 36)
#
# Exit codes: 0 all good, 1 the pull or a check failed, 2 the newest backup is
# older than BAUDRATE_BACKUP_STALE_HOURS (backups may have stopped running).
#
# The newest copy is verified against the CHECKSUMS.sha256 the server wrote —
# the dump and every upload — so corruption in transit, or bit rot on either
# disk, shows up as a failure rather than as a backup nobody can restore.
#
# Each run also verifies one older copy: whichever has gone longest without a
# successful check, never-checked copies first. Every dump is unique to its
# copy and would otherwise be checked only on the day it was newest, so this is
# what notices rot in a three-week-old backup before it is needed. With 30
# copies, each is re-checked about once a month. Successful checks are recorded
# as stamp files in $BAUDRATE_BACKUP_DEST/.verified.
#
# Needs rsync and GNU coreutils; pg_restore is used when present.
set -eu

HOST=${BAUDRATE_BACKUP_HOST:-baudrate-pull@baudrate.tw}
PORT=${BAUDRATE_BACKUP_PORT:-22}
KEY=${BAUDRATE_BACKUP_KEY:-$HOME/.ssh/baudrate-backup-pull}
DEST=${BAUDRATE_BACKUP_DEST:-$HOME/Backups/baudrate}
KEEP=${BAUDRATE_BACKUP_KEEP:-30}
STALE_HOURS=${BAUDRATE_BACKUP_STALE_HOURS:-36}
MAX_REMOVALS=2

mkdir -p "$DEST/daily" "$DEST/predeploy"
chmod 700 "$DEST"

# -H keeps the server's hard links, so a week of backups costs about one copy
# of the uploads here too.
#
# A server someone took over must not be able to destroy what it already handed
# over, and it writes everything this script reads, checksums included. So:
#   * no --delete, and --ignore-existing: a file already here is never replaced;
#   * only regular files and directories are taken, no links or devices;
#   * only names the backup makes count as copies, and none from the future;
#   * a run removes at most MAX_REMOVALS old copies, and says when more are due.
# The key on the far side may only read (rrsync -ro).
ssh_cmd="ssh -i $KEY -p $PORT -o IdentitiesOnly=yes -o BatchMode=yes"
# The server builds each backup under daily/.incomplete-<name> and renames it
# only when it is complete. Excluding hidden entries keeps a pull that overlaps
# a running backup from bringing the half-built folder here, where, with no
# --delete, it would stay forever.
rsync -aH --no-links --no-devices --no-specials --ignore-existing --info=stats2 --exclude='/.*' -e "$ssh_cmd" "$HOST:daily/" "$DEST/daily/"
rsync -aH --no-links --no-devices --no-specials --ignore-existing --info=stats2 --exclude='/.*' -e "$ssh_cmd" "$HOST:predeploy/" "$DEST/predeploy/"

# A half-built folder pulled before that exclude existed is not a backup and
# never becomes one; the server has long since removed its own.
find "$DEST/daily" -mindepth 1 -maxdepth 1 -type d -name '.incomplete-*' -exec rm -rf {} +

# Names from the server, so nothing but the exact form is read: a name holding
# a newline would otherwise reach the `rm` below as a path of its own.
STAMP='[0-9]{8}T[0-9]{6}Z'
export LC_ALL=C

# Complete copies only, oldest first. Backup names are UTC timestamps.
copies() {
  find "$DEST/daily" -mindepth 1 -maxdepth 1 -type d -regextype posix-extended \
    -regex ".*/$STAMP" | sort
}

dumps() {
  find "$DEST/predeploy" -mindepth 1 -maxdepth 1 -type f -regextype posix-extended \
    -regex ".*/$STAMP(-[A-Za-z0-9._-]+)?\.dump" | sort
}

# A name from the future would count as the newest and push out real copies.
latest_allowed=$(date -u -d '+1 day' +%Y%m%dT%H%M%SZ)
future=$({ copies; dumps; } | while read -r path; do
  name=$(basename "$path")
  [ "$(printf '%s\n%s\n' "$(echo "$name" | cut -c1-16)" "$latest_allowed" | sort | tail -1)" = "$latest_allowed" ] ||
    echo "$path"
done)
if [ -n "$future" ]; then
  echo "pull-backups: dated in the future, so nothing was removed; check the server:" >&2
  echo "$future" >&2
  exit 1
fi

newest=$(copies | tail -1)
if [ -z "$newest" ]; then
  echo "pull-backups: no backups in $DEST/daily" >&2
  exit 1
fi

# Reads one recorded hash out of the pretty-printed manifest, scoped to the
# block it belongs to: the manifest holds more than one sha256, so matching the
# first one in the file would silently compare the wrong thing.
manifest_sha256() { # <manifest> <block>
  sed -n "/\"$2\"/,/}/s/.*\"sha256\": *\"\([0-9a-f]\{64\}\)\".*/\1/p" "$1" | head -1
}

# The server records what it wrote; checking it here proves the copy arrived
# intact, not merely that rsync exited 0 — and, run again later, that it has
# stayed intact since. Prints the reason and returns 1 on any mismatch; stamps
# the copy as verified on success.
verify_copy() { # <dir>
  dir=$1

  if [ -f "$dir/CHECKSUMS.sha256" ]; then
    # Verify the list itself before trusting it. A truncated or rewritten list
    # would otherwise happily certify a truncated backup.
    recorded=$(manifest_sha256 "$dir/MANIFEST.json" checksums)
    copied=$(sha256sum "$dir/CHECKSUMS.sha256" | cut -d' ' -f1)
    if [ -z "$recorded" ] || [ "$recorded" != "$copied" ]; then
      echo "pull-backups: CHECKSUMS.sha256 does not match the manifest in $dir" >&2
      return 1
    fi

    # Covers the dump and every upload, so a silently corrupted image is caught
    # as readily as a truncated dump.
    if ! (cd "$dir" && sha256sum --quiet -c CHECKSUMS.sha256); then
      echo "pull-backups: files in $dir do not match their recorded checksums" >&2
      return 1
    fi
  else
    # A backup taken before the checksum list existed. The dump is all there
    # is to check; its uploads are covered by the copies that came after.
    recorded=$(manifest_sha256 "$dir/MANIFEST.json" database)
    copied=$(sha256sum "$dir/db.dump" | cut -d' ' -f1)
    if [ -z "$recorded" ] || [ "$recorded" != "$copied" ]; then
      echo "pull-backups: checksum mismatch for $dir/db.dump" >&2
      return 1
    fi
    echo "pull-backups: $dir predates CHECKSUMS.sha256; only the dump was verified" >&2
  fi

  if command -v pg_restore >/dev/null 2>&1; then
    if ! pg_restore --list "$dir/db.dump" >/dev/null; then
      echo "pull-backups: $dir/db.dump does not read as a dump" >&2
      return 1
    fi
  fi

  mkdir -p "$DEST/.verified"
  touch "$DEST/.verified/$(basename "$dir")"
}

verify_copy "$newest" || exit 1

# Retention here counts complete copies, like the server's. A backup is made
# once a night, so more than a few falling due at once means a long pause
# between pulls, or a server making up copies to push out the real ones.
retire() { # <lister>
  due=$("$1" | head -n "-$KEEP")
  [ -n "$due" ] || return 0
  if [ "$(echo "$due" | wc -l)" -gt "$MAX_REMOVALS" ]; then
    echo "pull-backups: $(echo "$due" | wc -l) $1 are over the limit of $KEEP; removing $MAX_REMOVALS." >&2
    echo "pull-backups: expected after a pause between pulls, otherwise check the server." >&2
  fi
  echo "$due" | head -n "$MAX_REMOVALS" | while read -r old; do rm -rf -- "$old"; done
}
retire copies
retire dumps

# Stamps of copies retention has removed.
if [ -d "$DEST/.verified" ]; then
  for stamp in "$DEST/.verified"/*; do
    [ -e "$stamp" ] || continue
    [ -d "$DEST/daily/$(basename "$stamp")" ] || rm -f "$stamp"
  done
fi

# The older copy whose last successful check is longest ago; a copy never
# checked counts as time 0, and ties go to the older copy.
older=$(
  copies | grep -vxF "$newest" | while read -r dir; do
    stamp="$DEST/.verified/$(basename "$dir")"
    if [ -f "$stamp" ]; then
      echo "$(date -r "$stamp" +%s) $dir"
    else
      echo "0 $dir"
    fi
  done | sort -s -n -k1,1 | head -1 | cut -d' ' -f2-
)
also=""
if [ -n "$older" ]; then
  verify_copy "$older" || exit 1
  also="; also verified $(basename "$older")"
fi

count=$(copies | wc -l)
age_hours=$(( ( $(date +%s) - $(date -r "$newest/MANIFEST.json" +%s) ) / 3600 ))
size=$(du -sh "$DEST" | cut -f1)

if [ "$age_hours" -gt "$STALE_HOURS" ]; then
  echo "pull-backups: newest backup is ${age_hours}h old (over ${STALE_HOURS}h): $newest" >&2
  echo "pull-backups: backups on the server may have stopped running." >&2
  exit 2
fi

echo "pull-backups: $count copies in $DEST ($size); newest $(basename "$newest"), ${age_hours}h old$also"
