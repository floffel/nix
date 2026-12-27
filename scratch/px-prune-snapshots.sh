#!/bin/bash
#
# Prune the hand-made snapshots on the Proxmox host's container volumes.
#
# Why this exists: every upgrade, storage move and experiment left a
# `pct snapshot` behind and nothing ever removed one.  Measured on 2026-12-27:
# subvol-108-disk-0 reported 132 GiB used against 8.5 GiB referenced, i.e.
# ~124 GiB of the pool belonged to three snapshots, two of them five and ten
# weeks old.  Nothing measured it, so the pool looked 36% used while one
# container's own quota was full of history, and the guests on the "zfs" pool
# were being told to grow their volumes when the real number was hidden in a
# snapshot chain.
#
# Policy (every guard is load-bearing):
#   * destroy snapshots older than KEEP_DAYS (default 21);
#   * never destroy @vzdump -- that snapshot belongs to a backup.  Removing it
#     while vzdump streams from it truncates the archive being written;
#   * never destroy the NEWEST snapshot of a dataset, however old, so every
#     guest always keeps one local rollback point;
#   * skip a dataset that has an @vzdump snapshot at all right now, because
#     that means the nightly run is working through it at this moment.
#   * and with --run, refuse to start at all while the backup watchdog reports
#     verdict=RUNNING.  Destroying an old snapshot cannot disturb a backup that
#     reads a newer one, but a prune that overlaps the nightly run is a prune
#     whose numbers nobody can trust, and it is not worth the argument.
#     Two signals are consulted, in this order: the px-s3-backup unit state
#     (authoritative) and the watchdog's status line (a 15-minute sample).
#     STATUS=... KEEP_RUNNING=0 overrides the guard deliberately.
#
# This is not the only copy of anything: px-s3-backup.sh streams every guest
# into the Garage bucket nightly, and the age floor keeps a local margin on top
# of that.  Run it as a dry run first; it prints every destroy before it does it.
#
# Usage:
#   px-prune-snapshots.sh                  dry run (default, destroys nothing)
#   px-prune-snapshots.sh --run            destroy what the policy allows
#   px-prune-snapshots.sh --keep-days 30 --run
#   px-prune-snapshots.sh --run --only 108 --only 101
#
# --only restricts the pass to one VMID (repeatable). It exists because the
# nightly run works through the guests in order: while it is still going, the
# volumes it has already finished are safe to prune and the ones it has not
# reached are the ones the RUNNING guard is protecting. Rather than override
# the guard, prune the finished half.
#
# Exit: 0 when the pass completed (including "nothing to do"); 1 if zfs is
# missing, a snapshot could not be read, or a destroy failed.
#
# Declining because the backup is running exits 0, and that distinction is the
# whole point: on 2026-12-27 the timer fired minutes after it was installed
# (Persistent=true with no stored timestamp runs at once), the guard did its job
# and refused, and systemd filed that as a failed unit -- a page for the guard
# working correctly. A refusal is the policy winning, not the job breaking;
# "the prune has not run in six weeks" is what deserves paging, and
# SnapshotPruneNotRunning covers exactly that.

set -uo pipefail
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

KEEP_DAYS=21
RUN=0
ONLY=""

while [ $# -gt 0 ]; do
  case "$1" in
    --run) RUN=1; shift ;;
    --dry-run) RUN=0; shift ;;
    --keep-days) KEEP_DAYS=${2:-}; shift 2 ;;
    --only) ONLY="$ONLY ${2:-}"; shift 2 ;;
    -h|--help) sed -n '2,/^# Exit/p' "$0"; exit 0 ;;
    *) echo "unknown argument: $1 (see --help)" >&2; exit 1 ;;
  esac
done

case "$KEEP_DAYS" in ''|*[!0-9]*) echo "ERROR: --keep-days needs a number" >&2; exit 1 ;; esac
for w in $ONLY; do
  case "$w" in ''|*[!0-9]*) echo "ERROR: --only needs a VMID" >&2; exit 1 ;; esac
done
command -v zfs >/dev/null 2>&1 || { echo "ERROR: zfs not in PATH (run this on the host)" >&2; exit 1; }

NOW=$(date +%s)
CUTOFF=$(( NOW - KEEP_DAYS * 86400 ))
FAILED=0
TOTAL_REPORTED=0

STATUS=${STATUS:-/root/upgrade/status}
KEEP_RUNNING=${KEEP_RUNNING:-1}

# Whether the nightly run is in flight, from the only two signals available.
#
# The unit comes first because it is authoritative. The watchdog file is a
# 15-minute sample, and that ordering cost a whole night on 2026-12-27: the
# backup unit exited at 04:30, the file still said verdict=RUNNING
# (checked=04:26, guests_done=18), so both the timer and a job that had been
# waiting for the unit to finish declined, six pages went out overnight about
# 132 GiB of snapshots, and nothing was reclaimed until a human ran the pass at
# 10:20. A stale "RUNNING" is not a running backup.
unit_state=$(systemctl show -p ActiveState --value px-s3-backup.service 2>/dev/null)
have_unit=0
backup_running=0
case "$unit_state" in
  active|activating|reloading) backup_running=1; have_unit=1 ;;
  inactive|failed) have_unit=1 ;;
esac

file_running=0
have_file=0
if [ -r "$STATUS" ]; then
  have_file=1
  if grep -q 'verdict=RUNNING' "$STATUS" 2>/dev/null; then
    checked=$(sed -n 's/.*checked=\([^ ]*\).*/\1/p' "$STATUS" 2>/dev/null | head -1)
    ce=$(date -d "$checked" +%s 2>/dev/null)
    # Younger than two watchdog passes: believe it. Older: the watchdog has not
    # caught up with a run that already ended.
    if [ -n "$ce" ] && [ $(( NOW - ce )) -lt 1800 ]; then file_running=1; fi
  fi
fi

if [ "$RUN" = 1 ] && [ "$KEEP_RUNNING" = 1 ]; then
  if [ "$backup_running" = 1 ] || [ "$file_running" = 1 ]; then
    echo "DECLINED: the nightly backup is running (unit=$unit_state status=$(cat "$STATUS" 2>/dev/null))"
    echo "Nothing destroyed. This is the guard working; the next timer tick"
    echo "tries again, and KEEP_RUNNING=0 overrides it deliberately."
    exit 0
  fi
  if [ "$have_unit" = 0 ] && [ "$have_file" = 0 ]; then
    # "Cannot tell" must never read as "safe to destroy".
    echo "DECLINED: can neither query px-s3-backup.service nor read $STATUS"
    echo "Nothing destroyed. Run this on the Proxmox host, or pass KEEP_RUNNING=0"
    echo "once you have confirmed no backup is running."
    exit 0
  fi
fi

echo "px-prune-snapshots: $(date -Is) keep_days=$KEEP_DAYS mode=$( [ "$RUN" = 1 ] && echo RUN || echo DRY-RUN )"

# Container rootfs and mount-point volumes only.  vm-* datasets are qemu disks
# (their snapshots are managed by whoever took them) and anything else on these
# pools is not a container root we created a pre-upgrade snapshot of.
ALL=$(zfs list -H -o name -t filesystem,volume 2>/dev/null \
  | grep -E '/subvol-[0-9]+-(disk|mp)-[0-9]+$' | sort)
[ -n "$ALL" ] || { echo "ERROR: no subvol-*-disk-* datasets found" >&2; exit 1; }

DATASETS=""
for ds in $ALL; do
  if [ -n "$ONLY" ]; then
    dsid=$(printf '%s' "$ds" | sed -n 's#.*/subvol-\([0-9]\+\)-.*#\1#p')
    match=0
    for w in $ONLY; do
      [ "$w" = "$dsid" ] && match=1
    done
    [ "$match" = 1 ] || continue
  fi
  DATASETS="$DATASETS $ds"
done
[ -n "$DATASETS" ] || { echo "ERROR: no volume matched --only$ONLY" >&2; exit 1; }

for ds in $DATASETS; do
  # name + creation epoch, oldest first.  -p makes `creation` a number; without
  # it zfs prints "Fri Oct 22 23:17 2026" and there is nothing to compare.
  list=$(zfs list -H -o name -t snapshot -d 1 "$ds" 2>/dev/null | while read -r s; do
    e=$(zfs get -p -H -o value creation "$s" 2>/dev/null | tr -cd '0-9')
    [ -n "$e" ] && printf '%s %s\n' "$s" "$e"
  done | sort -k2 -n)
  [ -n "$list" ] || continue

  if printf '%s\n' "$list" | grep -q '@vzdump$'; then
    echo "SKIP $ds: has an @vzdump snapshot (a backup is running on it)"
    continue
  fi

  newest=$(printf '%s\n' "$list" | tail -1 | awk '{print $1}')
  count=$(printf '%s\n' "$list" | wc -l | tr -d ' ')
  before=$(zfs list -H -o used,avail "$ds")
  freed=0
  kept=0

  while read -r snap epoch; do
    [ -n "${snap:-}" ] || continue
    case "$snap" in
      *@vzdump) kept=$(( kept + 1 )); continue ;;
    esac
    if [ "$snap" = "$newest" ]; then
      kept=$(( kept + 1 ))
      continue
    fi
    if [ "$epoch" -ge "$CUTOFF" ]; then
      kept=$(( kept + 1 ))
      continue
    fi
    # -p, not the default human-readable columns: piping "75.7G" through
    # `tr -cd 0-9` silently turns a 75 GiB snapshot into "757 bytes", which
    # made a whole dry run report a reclaim three orders of magnitude wrong.
    bytes=$(zfs list -H -p -o used "$snap" 2>/dev/null | tr -cd '0-9')
    if [ "$RUN" = 1 ]; then
      if zfs destroy "$snap"; then
        echo "DESTROYED $snap (age $(( (NOW - epoch) / 86400 ))d, reported ${bytes:-0} bytes)"
      else
        echo "FAILED to destroy $snap" >&2
        FAILED=$(( FAILED + 1 ))
        continue
      fi
    else
      echo "WOULD DESTROY $snap (age $(( (NOW - epoch) / 86400 ))d, reported ${bytes:-0} bytes)"
    fi
    freed=$(( freed + ${bytes:-0} ))
  done <<< "$list"

  TOTAL_REPORTED=$(( TOTAL_REPORTED + freed ))
  printf '%s: %s snapshot(s), %s kept, %s bytes reported destroyed\n' \
    "$ds" "$count" "$kept" "$freed"
  printf '    used/avail before: %s\n    used/avail after:  %s\n' \
    "$before" "$(zfs list -H -o used,avail "$ds")"
done

echo "pool free now:"
zpool list -o name,size,free,cap 2>/dev/null | sed 's/^/    /'
echo "px-prune-snapshots: done $(date -Is), reported reclaim this pass $TOTAL_REPORTED bytes$( [ "$RUN" = 1 ] || echo ' (dry run, nothing destroyed)' )"
if [ "$TOTAL_REPORTED" -gt 0 ] && [ "$RUN" != 1 ]; then
  echo "note: the number above is the sum of each snapshot's own 'used'.  The"
  echo "      pool frees less: a snapshot's exclusive share shrinks once later"
  echo "      snapshots exist, and destroying an old one can free almost nothing."
fi
[ "$FAILED" -eq 0 ] || exit 1
exit 0
