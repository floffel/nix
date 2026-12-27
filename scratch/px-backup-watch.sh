#!/usr/bin/env bash
# 15-minute backup watchdog (px-backup-watch.timer).
#   * backup running   -> append progress to monitor.log
#   * backup just done -> append the verdict to monitor.log
#   * backup failed    -> BACKUP-FAIL   in alerts.log
#   * backup hung      -> BACKUP-HUNG   in alerts.log
#   * backup never ran -> BACKUP-STALE  in alerts.log
#
# px-s3-backup.service is a long-running oneshot: while it works its
# ActiveState is "activating", NOT "active" -- treating only "active" as
# running made this report a failure for every successful run.
#
# The three alerting branches are deliberately independent, because the failure
# that matters most is the one that produces no log line at all: a nightly run
# that never starts. The original version only looked at runs that had *ended*
# within the last 15 minutes, so "timer did not fire" and "run wedged" were both
# silent. Every alert is deduplicated by a signature file so one incident pages
# once instead of every 15 minutes for a week.
LOG=${LOG:-/root/upgrade/monitor.log}
ALERTS=${ALERTS:-/root/upgrade/alerts.log}
STATUS=${STATUS:-/root/upgrade/status}
STATEDIR=${STATEDIR:-/root/upgrade/.watch-state}
UNIT=${UNIT:-px-s3-backup.service}

# Normal run: starts 23:30 (+/- 20 min jitter), takes ~2.5 h. A 5 h ceiling is
# therefore ~2x headroom: loud enough to catch a wedge, loose enough to stay
# quiet while restic verifies 400 snapshots.
MAX_RUNTIME_SEC=$((5 * 3600))
# Runs are daily, so 26 h without a success means the last one was skipped.
STALE_AFTER_SEC=$((26 * 3600))

# Paging. Pages go through the Matrix bridge on nixmonitoring, which holds the
# webhook URL -- this script needs no secret of its own.  It still speaks the
# direct {"text","title","priority"} shape rather than an Alertmanager body.
#
# The host IS scraped by Prometheus now (node_exporter on vmbr1, plus the
# px_backup_* metrics written by px-host-metrics.sh), so this direct page is
# deliberately redundant.  The path it duplicates needs Prometheus,
# Alertmanager, the bridge and nixmonitoring to all be healthy, and 2026-11-26
# was exactly a case where the monitoring host sat on the storage that was
# failing, so a watchdog that pages on its own still fires when the monitoring
# stack is the broken part.  (It no longer reaches a different *machine*: since
# paging moved to our own Matrix, both paths end on this host. The off-site
# property belonged to ntfy.sh and was traded for keeping alert content here.)
#
# A failed notification is logged and never changes the verdict, because a
# watchdog that dies while reporting is worse than one that only writes files.
BRIDGE=${BRIDGE:-http://10.20.20.23:9099/}
# The bridge on nixmonitoring is open to the service LAN, so it now requires a
# shared token -- otherwise anything plugged into the LAN could post as the
# pager.  Loopback is exempt, which is how Alertmanager still reaches it; the
# host is not loopback, so this script presents the token.
#
# It lives under /var/lib/secrets on the host, which is the path the nightly
# host-secrets archive already includes, so this new secret is covered by a
# backup from the day it is created.  It is read into a variable and passed as
# one argv string: a token visible in ps on a single-user hypervisor is a worse
# trade than a notification that fails because curl's config-file syntax was
# remembered wrongly at 03:00.
TOKEN_FILE=${TOKEN_FILE:-/var/lib/secrets/pager/bridge-token}

notify() {
  # notify <title> <text> <priority> <tags> [level]
  #
  # `level` is the traffic light the bridge puts in front of the message
  # (red|amber|green, see nixmonitoring/matrix-bridge.py). It is passed
  # explicitly instead of being derived from `priority`, because priority
  # predates the third light: this script also posts on *success*, and a
  # success that says nothing about its own importance arrives with no prefix --
  # which is indistinguishable from a warning nobody marked.
  local title="$1" prio="$3" tags="$4" level="${5:-}" body out rc
  # Strip the characters that would break the JSON string rather than pulling
  # in a JSON encoder for one line of output.
  body=$(printf '%s' "$2" | tr -d '"\\' | tr '\n\t' '  ' | cut -c1-280)
  local auth=()
  if [ -r "$TOKEN_FILE" ]; then
    auth=(-H "X-Pager-Token: $(head -1 "$TOKEN_FILE" | tr -d '[:space:]')")
  else
    # Loud in the log, and recorded as a failure below: a watchdog that cannot
    # page has to leave evidence, not just a memory.
    echo "$(date -Is) notify NO TOKEN at $TOKEN_FILE" >>"$LOG"
  fi
  # Built by hand, and only because the body is already stripped of quotes and
  # backslashes above; the level is a fixed word from our own call sites, never
  # from the backup output, so it needs no stripping of its own.
  local json="{\"title\":\"$title\",\"text\":\"$body\",\"priority\":\"$prio\",\"tags\":\"$tags\""
  [ -n "$level" ] && json="$json,\"level\":\"$level\""
  json="$json}"
  out=$(curl -fsS -m 10 -X POST "$BRIDGE" "${auth[@]}" -H 'Content-Type: application/json' \
        --data-binary "$json" 2>&1)
  rc=$?
  if [ "$rc" -ne 0 ]; then
    echo "$(date -Is) notify FAILED bridge=$BRIDGE rc=$rc out=$out" >>"$LOG"
    # Evidence for the sampler: px-host-metrics.sh turns this marker into
    # px_backup_watch_notify_ok 0, which pages.  "The watchdog ran but could
    # not reach the pager" is invisible in every other signal this script
    # writes -- the verdict stays OK, the timer stays healthy.
    printf '%s\n' "$(date -Is)" >"$STATEDIR/notify-fail" 2>/dev/null
  else
    rm -f "$STATEDIR/notify-fail" 2>/dev/null
  fi
  return 0
}

mkdir -p "$STATEDIR"

epoch_of() {
  local ts="$1"
  [ -z "$ts" ] && return 1
  [ "$ts" = "n/a" ] && return 1
  date -d "$ts" +%s 2>/dev/null
}

# alert <signature> <message> -- once per signature.
alert() {
  # One local per assignment: bash expands every word of a single `local`
  # statement before assigning any of them, so referring to $sig in the same
  # line that defines it silently produced "$STATEDIR/" and the dedupe file was
  # never written -- which would have re-alerted every 15 minutes forever.
  local sig="$1"
  local msg="$2"
  local f="$STATEDIR/$sig"
  [ -f "$f" ] && [ "$(cat "$f" 2>/dev/null)" = "$sig" ] && return 0
  echo "$sig" >"$f"
  echo "$(date -Is) $msg" >>"$ALERTS"
  echo "$(date -Is) ALERT $msg" >>"$LOG"
  notify "backup ALERT ($sig)" "$msg" high rotating_light red
}

status_line() {
  # one machine-readable line so a human or an agent can check the whole
  # picture with a single cat.
  echo "verdict=$1 detail=$2 checked=$(date -Is) last_success=${3:-unknown}" >"$STATUS"
}

# The most recent *successful* completion, judged from the script's own verdict
# line rather than the unit's exit code (a zero exit with a failed integrity
# check must not count as success).
last_success_epoch() {
  local line
  line=$(journalctl -u "$UNIT" --since "-3 days" --no-pager 2>/dev/null \
         | grep "backup finished successfully" | tail -1)
  [ -z "$line" ] && return 1
  epoch_of "$(echo "$line" | awk '{print $1" "$2}')"
}

now=$(date +%s)
lse=$(last_success_epoch) || lse=0
state=$(systemctl show -p ActiveState --value "$UNIT")

case "$state" in
  active|activating|reloading)
    done_count=$(journalctl -u "$UNIT" --since "-8 h" --no-pager 2>/dev/null | grep -cE "snapshot [0-9a-f]{8},")
    current=$(journalctl -u "$UNIT" --since "-30 min" --no-pager 2>/dev/null | grep -oE "guest [0-9]+ \(([a-z0-9-]+)\): streaming" | tail -1)
    echo "$(date -Is) $state: guests_done=$done_count current=${current:-unknown}" >>"$LOG"
    started=$(epoch_of "$(systemctl show -p ActiveEnterTimestamp --value "$UNIT")") || started=$now
    runtime=$(( now - started ))
    if [ "$runtime" -gt "$MAX_RUNTIME_SEC" ]; then
      alert "hung-$started" "BACKUP-HUNG unit=$UNIT running=${runtime}s > ${MAX_RUNTIME_SEC}s since $(date -d "@$started" -Is) -- restic may be wedged on a dead S3 endpoint"
      status_line "HUNG" "runtime=${runtime}s" "$lse"
    else
      status_line "RUNNING" "runtime=${runtime}s guests_done=$done_count" "$lse"
    fi
    exit 0
    ;;
esac

# Not running. Did it end within the last 15 minutes? If so, report the verdict.
inactive_ts=$(systemctl show -p ExecMainExitTimestamp --value "$UNIT")
if [ "${inactive_ts:-n/a}" != "n/a" ]; then
  exit_epoch=$(epoch_of "$inactive_ts") || exit_epoch=0
  if [ $(( now - exit_epoch )) -le 900 ]; then
    last_report=$(cat ${WATCHLAST:-/root/upgrade/.watch-last} 2>/dev/null)
    if [ "$last_report" != "$exit_epoch" ]; then
      echo "$exit_epoch" >${WATCHLAST:-/root/upgrade/.watch-last}
      rc=$(systemctl show -p ExecMainStatus --value "$UNIT")
      outcome=$(journalctl -u "$UNIT" --since "-8 h" --no-pager 2>/dev/null \
                | grep -E "backup finished successfully|no errors were found|repository: [0-9]|ERROR|error" | tail -6)
      {
        echo "=== backup run ended $(date -Is) main_status=$rc"
        echo "$outcome"
      } >>"$LOG"
      # Success needs BOTH a clean exit and the script's own verdict in the log.
      if [ "$rc" = "0" ] && echo "$outcome" | grep -q "backup finished successfully"; then
        echo "$(date -Is) backup OK (main_status=0)" >>"$LOG"
        rm -f "$STATEDIR"/fail-* "$STATEDIR"/hung-* 2>/dev/null
        status_line "OK" "main_status=$rc" "$exit_epoch"
        # The user asked to be told when the run finishes, not only when it
        # breaks. One page per run, on the same transition that writes the
        # verdict, so it cannot repeat within a run.
        summary=$(echo "$outcome" | grep -E "repository: [0-9]|no errors were found" | tr '\n' ' ')
        notify "backup OK" "nightly restic finished, main_status=0. ${summary:-no repository summary line found}" default white_check_mark green
      else
        alert "fail-$exit_epoch" "BACKUP-FAIL unit=$UNIT main_status=$rc -- check before running destructive upgrades"
        status_line "FAIL" "main_status=$rc" "$lse"
      fi
      exit 0
    fi
  fi
fi

# Nothing ended recently: the only question left is whether a run is overdue.
if [ "$lse" -eq 0 ]; then
  alert "stale-never" "BACKUP-STALE unit=$UNIT no successful backup found in the last 3 days of journald -- the nightly timer may never have fired"
  status_line "STALE" "no success in journal window" 0
elif [ $(( now - lse )) -gt "$STALE_AFTER_SEC" ]; then
  age_h=$(( (now - lse) / 3600 ))
  alert "stale-$lse" "BACKUP-STALE unit=$UNIT last success $(date -d "@$lse" -Is) is ${age_h}h old (> $((STALE_AFTER_SEC/3600))h) -- run skipped or timer dead"
  status_line "STALE" "last success ${age_h}h ago" "$lse"
else
  age_h=$(( (now - lse) / 3600 ))
  status_line "IDLE" "last success ${age_h}h ago" "$lse"
fi
exit 0
