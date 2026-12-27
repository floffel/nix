#!/bin/bash
#
# Host-only metrics for the Proxmox host, exported through the node_exporter
# textfile collector.
#
# Why this exists: the host runs vzdump, restic, ZFS and pmxcfs, i.e. the
# things that actually hold the data, and until 2026-12-26 it was not scraped at
# all -- every alert rule in nixmonitoring/prometheus-alerts.yml could only see
# the guests. node_exporter covers CPU, disk and unit state by itself; what it
# cannot know is the application-level state that lives in files under
# /root/upgrade and /var/backups, and the pool health that only zpool reports.
#
# Deliberately read-only: this script writes exactly one file and runs as root
# so it can read /root/upgrade (mode 700). Nothing here may touch the backups
# or the pools; a metrics script that can break the thing it measures is worse
# than no metric.
#
# Exit: 0 when the file was written. On any failure the previous file stays in
# place, so a transient error looks like stale data (which the alerts catch)
# rather than like missing data (which they might not).

set -uo pipefail
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

OUT_DIR=${OUT_DIR:-/var/lib/prometheus/node-exporter}
OUT=${OUT:-$OUT_DIR/px.prom}
STATUS=${STATUS:-/root/upgrade/status}
SECRETS_DIR=${SECRETS_DIR:-/var/backups/host-secrets}
# Written by backup-host-secrets.sh only when both its checks pass.
SECRETS_STAMP=${SECRETS_STAMP:-/var/backups/host-secrets/.last-success}

NOW=$(date +%s)

# The textfile collector skips files ending in .tmp, so a scratch name in the
# same directory is safe to build in and then rename into place. Renaming is
# what makes a scrape never see a half-written file.
TMP="$OUT.tmp"
trap 'rm -f "$TMP"' EXIT

emit() { printf '%s\n' "$*" >>"$TMP"; }

# help <metric> <one-line description>. Both lines must carry the metric name:
# writing the description where the TYPE line expects the name produces a file
# the textfile collector rejects, and it then drops the WHOLE file silently --
# the same failure mode that hid the mail metrics in November 2026.
help() { printf '# HELP %s %s\n# TYPE %s gauge\n' "$1" "$2" "$1" >>"$TMP"; }

: >"$TMP" || exit 1

# Which copy of this script is actually running. The host has no checkout of
# this repository: everything under /usr/local/sbin is copied there by hand, and
# that is how the host ran a stale backup script from 2026-11-01 to 2026-12-26
# while every metric said the job was healthy. Hashing $0 makes "installed !=
# repository" a question a query can answer; absent() on this series then pages
# when the installed copy predates the version that reports a hash at all.
self=$(sha256sum "$0" 2>/dev/null | awk '{print $1}')
case "${self:-}" in
  ''|*[!0-9a-f]*) self="unknown" ;;
esac
printf '# HELP px_host_metrics_script_info sha256 of the running copy of this script; missing means the installed copy is older than the version that reports itself.\n# TYPE px_host_metrics_script_info gauge\n' >>"$TMP"
emit "px_host_metrics_script_info{sha256=\"$self\"} 1"

# Which copy of the BACKUP WATCHDOG is installed.  Same reasoning as above, one
# step further out: the sampler can report its own hash all day while the
# script it is supposed to be reporting about is stale, and the watchdog is the
# one that decides whether the nightly restic run gets believed.  The expected
# hash lives in prometheus-alerts.yml as a label matcher, so forgetting to
# reinstall after a repository change is an alert rather than a rumour -- bump
# both in the same commit.
WATCH=${WATCH:-/root/upgrade/05-backup-watch.sh}
wsha=$(sha256sum "$WATCH" 2>/dev/null | awk '{print $1}')
case "${wsha:-}" in
  ''|*[!0-9a-f]*) wsha="unknown" ;;
esac
printf '# HELP px_backup_watch_script_info sha256 of the installed backup watchdog; missing means the sampler is older than the version that reports it.\n# TYPE px_backup_watch_script_info gauge\n' >>"$TMP"
emit "px_backup_watch_script_info{sha256=\"$wsha\"} 1"

# Can the watchdog actually page?  It logs a failed notification and carries on
# by design -- a watchdog that dies while reporting is worse than one that only
# writes files -- so nothing else in this fleet would notice a pager that has
# been returning 401 for a week.  The marker file is written by the watchdog
# itself and removed on the next successful notification.
NOTIFY_FAIL=${NOTIFY_FAIL:-/root/upgrade/.watch-state/notify-fail}
printf '# HELP px_backup_watch_notify_ok 1 when the watchdog last reached the pager, 0 when its last notification failed.\n# TYPE px_backup_watch_notify_ok gauge\n' >>"$TMP"
if [ -f "$NOTIFY_FAIL" ]; then
  emit "px_backup_watch_notify_ok 0"
else
  emit "px_backup_watch_notify_ok 1"
fi

# ------------------------------------------------------------------- backups ---
# The watchdog (px-backup-watch.sh) writes a single status line:
#   verdict=<IDLE|OK|FAIL|RUNNING|STALE|HUNG> detail=... checked=<ISO> last_success=<epoch>
# last_success is the epoch of the last run that exited 0 AND wrote its own
# verdict into monitor.log, so it is the strongest available statement that the
# off-host copy is current. A missing file or a missing epoch becomes 0, which
# makes every age-based rule fire: "cannot tell" must never look like "fine".

verdict="unknown"
last_success=0
if [ -r "$STATUS" ]; then
  line=$(cat "$STATUS" 2>/dev/null)
  v=$(printf '%s' "$line" | sed -n 's/.*verdict=\([^ ]*\).*/\1/p')
  [ -n "$v" ] && verdict="$v"
  e=$(printf '%s' "$line" | sed -n 's/.*last_success=\([0-9]*\).*/\1/p')
  [ -n "$e" ] && last_success="$e"
fi

help px_backup_last_success_timestamp_seconds \
  "Unix time of the last off-host backup run that exited 0 and confirmed its own verdict; 0 when that has never been established"
emit "px_backup_last_success_timestamp_seconds $last_success"

if [ "$last_success" -gt 0 ]; then
  age=$(( NOW - last_success ))
  [ "$age" -lt 0 ] && age=0
else
  age=$(( NOW ))
fi
help px_backup_last_success_age_seconds "Seconds since the last confirmed off-host backup success"
emit "px_backup_last_success_age_seconds $age"

# An info-style series so `cscli`-free alerting can match on the verdict string
# itself, most importantly verdict=FAIL. Only the current verdict is present; a
# series disappearing means the verdict changed, which is why the rules below
# alert on the value being present rather than on it going away.
printf '# HELP px_backup_verdict_info Last verdict written by the backup watchdog.\n' >>"$TMP"
printf '# TYPE px_backup_verdict_info gauge\n' >>"$TMP"
emit "px_backup_verdict_info{verdict=\"$verdict\"} 1"

# The watchdog heartbeat. /root/upgrade/.watch-last is NOT this -- it holds the
# last reported *backup* exit epoch and is only rewritten on a state transition,
# so it sat 14 h stale while the watchdog was running happily every 15 minutes.
# The heartbeat is the checked=<ISO> field of the status line, which
# status_line() rewrites on every pass including the healthy IDLE one. Without
# a heartbeat a dead watchdog is indistinguishable from a healthy backup, which
# is the failure mode that made the 2026-11-26 outage silent.
watch_run=0
if [ -r "$STATUS" ]; then
  iso=$(sed -n 's/.*checked=\([^ ]*\).*/\1/p' "$STATUS" 2>/dev/null | head -1)
  if [ -n "$iso" ]; then
    w=$(date -d "$iso" +%s 2>/dev/null)
    [ -n "$w" ] && watch_run="$w"
  fi
fi
help px_backup_watchdog_last_run_timestamp_seconds "Unix time of the last backup watchdog pass, from the status line it writes every 15 minutes; 0 when it is unreadable"
emit "px_backup_watchdog_last_run_timestamp_seconds $watch_run"
wage=$(( NOW - watch_run ))
[ "$wage" -lt 0 ] && wage=0
[ "$watch_run" -eq 0 ] && wage=$(( NOW ))
help px_backup_watchdog_last_run_age_seconds "Seconds since the backup watchdog last wrote its status line"
emit "px_backup_watchdog_last_run_age_seconds $wage"

# Host secrets: the local archive is the on-disk copy; its freshness is cheap to
# expose and the off-host freshness is covered by px_backup_* above.
newest_epoch=0
if [ -d "$SECRETS_DIR" ]; then
  newest=$(ls -1t "$SECRETS_DIR"/host-secrets-*.tar.zst 2>/dev/null | head -1)
  if [ -n "$newest" ]; then
    newest_epoch=$(stat -c %Y "$newest" 2>/dev/null || echo 0)
  fi
fi
help px_host_secrets_archive_timestamp_seconds "Unix time of the newest host-secrets archive on this disk; 0 when none exists"
emit "px_host_secrets_archive_timestamp_seconds $newest_epoch"
sage=$(( NOW - newest_epoch ))
[ "$sage" -lt 0 ] && sage=0
[ "$newest_epoch" -eq 0 ] && sage=$(( NOW ))
help px_host_secrets_archive_age_seconds "Seconds since the newest host-secrets archive was written"
emit "px_host_secrets_archive_age_seconds $sage"

# ...but archive freshness alone is not a verdict, and this is the metric that
# lied: from 2026-11-01 to 2026-12-26 the host ran a stale copy of the backup
# script that wrote a valid local archive every night and then failed its
# off-host check. px_host_secrets_archive_age_seconds stayed green the whole
# time. This series reports the job's own verdict instead of its side effect,
# so "the archive is fine but the backup is broken" finally becomes visible.
secrets_ok=0
if [ -r "$SECRETS_STAMP" ]; then
  secrets_ok=$(head -1 "$SECRETS_STAMP" 2>/dev/null | tr -cd '0-9')
  case "${secrets_ok:-0}" in ''|*[!0-9]*) secrets_ok=0 ;; esac
fi
[ -z "$secrets_ok" ] && secrets_ok=0
help px_host_secrets_backup_last_success_timestamp_seconds "Unix time of the last run of backup-host-secrets.sh that passed both its checks; 0 when there is no such record"
emit "px_host_secrets_backup_last_success_timestamp_seconds $secrets_ok"
soage=$(( NOW - secrets_ok ))
[ "$soage" -lt 0 ] && soage=0
[ "$secrets_ok" -eq 0 ] && soage=$(( NOW ))
help px_host_secrets_backup_age_seconds "Seconds since backup-host-secrets.sh last passed both its checks"
emit "px_host_secrets_backup_age_seconds $soage"

# ----------------------------------------------------------------------- ZFS ---
# node_exporter's zfs collector reports IO counts and pool state, but reads them
# from /proc and /sys and reports nothing useful about *why* a pool is sick.
# zpool is authoritative, and its health string is the thing to page on: a pool
# in FAULTED or DEGRADED state with plenty of free space passes every
# capacity rule in the fleet.
if command -v zpool >/dev/null 2>&1; then
  printf '# HELP px_zpool_health ZFS pool health: 1 for ONLINE, 0 for any other state.\n' >>"$TMP"
  printf '# TYPE px_zpool_health gauge\n' >>"$TMP"
  printf '# HELP px_zpool_capacity_percent ZFS pool capacity used, from zpool list.\n' >>"$TMP"
  printf '# TYPE px_zpool_capacity_percent gauge\n' >>"$TMP"
  printf '# HELP px_zpool_free_bytes ZFS pool free space, from zpool list.\n' >>"$TMP"
  printf '# TYPE px_zpool_free_bytes gauge\n' >>"$TMP"
  while read -r name health cap free; do
    [ -n "${name:-}" ] || continue
    case "$health" in
      ONLINE) h=1 ;;
      *) h=0 ;;
    esac
    cap=${cap%\%}
    case "$cap" in ''|*[!0-9]*) cap=0 ;; esac
    case "$free" in ''|*[!0-9]*) free=0 ;; esac
    emit "px_zpool_health{pool=\"$name\",health=\"$health\"} $h"
    emit "px_zpool_capacity_percent{pool=\"$name\"} $cap"
    emit "px_zpool_free_bytes{pool=\"$name\"} $free"
  done < <(zpool list -p -P -o name,health,cap,free 2>/dev/null | tail -n +2)
fi

# ------------------------------------------------- snapshot backlog per volume ---
# `used` on a container dataset counts the space its snapshots hold, `refer` is
# what the live filesystem references, so the difference is pure history.  On
# 2026-12-27 nixforgejo-runner's rootfs reported 132 GiB used against 8.5 GiB
# referenced: ~124 GiB of the pool was three pre-upgrade snapshots, and nothing
# measured it.  A guest cannot see this from inside -- df there reports its own
# refquota headroom -- so the fleet's disk rules can only ever report the
# symptom (quota filling), never this cause.
if command -v zfs >/dev/null 2>&1; then
  printf '# HELP px_snapshot_count Snapshots on a container volume.\n# TYPE px_snapshot_count gauge\n' >>"$TMP"
  printf '# HELP px_snapshot_history_bytes Space held by snapshots on a container volume (dataset used minus referenced).\n# TYPE px_snapshot_history_bytes gauge\n' >>"$TMP"
  printf '# HELP px_snapshot_oldest_age_seconds Age of the oldest snapshot on a container volume; 0 when it has none.\n# TYPE px_snapshot_oldest_age_seconds gauge\n' >>"$TMP"
  while read -r ds; do
    [ -n "${ds:-}" ] || continue
    vmid=$(printf '%s' "$ds" | sed -n 's#.*/subvol-\([0-9]\+\)-.*#\1#p')
    pool=${ds%%/*}
    read -r used refer < <(zfs list -H -p -o used,refer "$ds" 2>/dev/null)
    case "${used:-}" in ''|*[!0-9]*) continue ;; esac
    case "${refer:-}" in ''|*[!0-9]*) refer=0 ;; esac
    history=$(( used - refer ))
    [ "$history" -lt 0 ] && history=0

    count=0
    oldest=0
    while read -r snap; do
      [ -n "${snap:-}" ] || continue
      count=$(( count + 1 ))
      e=$(zfs get -p -H -o value creation "$snap" 2>/dev/null | tr -cd '0-9')
      [ -n "$e" ] || continue
      if [ "$oldest" -eq 0 ] || [ "$e" -lt "$oldest" ]; then oldest=$e; fi
    done < <(zfs list -H -o name -t snapshot -d 1 "$ds" 2>/dev/null)
    age=0
    [ "$oldest" -gt 0 ] && age=$(( NOW - oldest ))
    [ "$age" -lt 0 ] && age=0

    emit "px_snapshot_count{dataset=\"$ds\",vmid=\"$vmid\",pool=\"$pool\"} $count"
    emit "px_snapshot_history_bytes{dataset=\"$ds\",vmid=\"$vmid\",pool=\"$pool\"} $history"
    emit "px_snapshot_oldest_age_seconds{dataset=\"$ds\",vmid=\"$vmid\",pool=\"$pool\"} $age"
  done < <(zfs list -H -o name -t filesystem,volume 2>/dev/null \
    | grep -E '/subvol-[0-9]+-(disk|mp)-[0-9]+$')
fi

# --------------------------------------------------------------- pmxcfs/other ---
# /etc/pve is the cluster FS. If pmxcfs is not mounted, every LXC config on the
# host reads as an empty directory and the nightly backups quietly store nothing
# (this invariant is why px-s3-backup.sh re-lists each snapshot).
if mountpoint -q /etc/pve 2>/dev/null; then
  pve=1
else
  pve=0
fi
help px_pmxcfs_mounted "1 when /etc/pve is a mountpoint; 0 means the LXC configs are an empty directory"
emit "px_pmxcfs_mounted $pve"

chmod 644 "$TMP" 2>/dev/null
mv -f "$TMP" "$OUT" || exit 1
trap - EXIT
exit 0
