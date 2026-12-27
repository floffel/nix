#!/usr/bin/env python3
"""Nightly all-clear digest: one green or amber message about the whole fleet.

Why this exists: 51 rules can page, and none of them say "everything is fine".
Silence is the only signal that a healthy night was healthy, and silence is also
what a dead auditor, a dead shipper or a deleted timer looks like. This posts one
message a night that has to *earn* its green dot by checking, so the absence of
the message is itself a finding and a green dot is a claim with receipts.

The three lights are a notification policy, not cosmetics. The bridge prefixes
them and hookshot mentions you only on red (see nixmonitoring/matrix-bridge.py),
so "notify me on mentions" in Element gives exactly the split that was asked
for: red wakes you, amber and green wait in the room.

Nothing here is invented. Every line is a query against Prometheus or Loki on
loopback, and every threshold is a number measured on this fleet, with the
measurement in the comment next to it. It reads no logs and no model output --
the prose version of this is nixaudit's report, which is written by a confined
container because its prompt is made of attacker-writable text. This file has no
attacker-writable input at all, which is why it is allowed to talk to the pager
and that one is not.

Loopback only, deliberately: the unit runs with PrivateNetwork=yes, so this
process cannot reach anything off the box even if it wanted to.
"""

import hashlib
import json
import os
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

PROM = os.environ.get("PROM_URL", "http://127.0.0.1:9090")
LOKI = os.environ.get("LOKI_URL", "http://127.0.0.1:3100")
BRIDGE = os.environ.get("BRIDGE_URL", "http://127.0.0.1:9099")
TEXTFILE = os.environ.get("TEXTFILE", "/var/lib/node-exporter-textfile/recap.prom")
STAMP = os.environ.get("STAMP", "/var/lib/nightly-recap/last-post")
BRIDGE_TOKEN = os.environ.get("PAGER_TOKEN", "").strip()

# Age limits. Each is "expected cadence + generous slack", measured, not rounded
# up out of habit: the audit runs at 02:00 plus up to 15 min of jitter, the
# nightly restic run lands in the small hours, and the hypervisor's journal
# shipper beats every minute. 26 h and 30 h mean one missed night is amber --
# not a page, because AuditorStale and BackupWatchdogCannotPage already page if
# that miss is real and persistent.
AUDIT_MAX_AGE = 26 * 3600
BACKUP_MAX_AGE = 30 * 3600
SHIPPER_MAX_AGE = 45 * 60
DISK_MIN_FREE = 0.10          # a fleet-wide 10% floor; nothing is near it today
REPOST_COOLDOWN = 12 * 3600   # so debugging restarts do not spam the room

# Verdicts that mean "the backup is not currently failing". The watchdog writes
# IDLE between runs, so IDLE is the normal healthy value, not a missing result.
BACKUP_OK_VERDICTS = ("IDLE", "OK", "DONE", "SUCCESS")

SELF_SHA = "unknown"
try:
    with open(__file__, "rb") as _handle:
        SELF_SHA = hashlib.sha256(_handle.read()).hexdigest()
except OSError:
    pass


def get(url, timeout=25):
    request = urllib.request.Request(url, method="GET")
    with urllib.request.urlopen(request, timeout=timeout) as response:
        return json.loads(response.read().decode("utf-8", "replace"))


def scalar(query, empty=None):
    """One number from an instant query.

    An empty result is not the same thing as a failed query, and it does not
    mean the same thing twice: `count(up == 0)` answers with no series when no
    target is down, so reading that as unknown made the digest claim "scrape
    targets: unknown" on a healthy fleet; but `time() - max(px_backup_...)`
    answering with no series means the metric has never appeared, and reading
    *that* as zero would call a dead exporter green.

    So the caller decides, per query, what an empty answer means. `empty` is
    that value; without it an empty answer is None, which every check treats as
    "could not look" and therefore never as green.
    """
    try:
        result = get("%s/api/v1/query?query=%s" % (PROM, urllib.parse.quote(query)))["data"]["result"]
    except (urllib.error.URLError, OSError, ValueError, KeyError):
        return None
    if not result:
        return empty
    try:
        return float(result[0]["value"][1])
    except (KeyError, IndexError, TypeError, ValueError):
        return None


def first_label(query, label):
    """The value of one label from the first series of a query, or None."""
    try:
        result = get("%s/api/v1/query?query=%s" % (PROM, urllib.parse.quote(query)))["data"]["result"]
    except (urllib.error.URLError, OSError, ValueError, KeyError):
        return None
    if not result:
        return None
    return result[0].get("metric", {}).get(label)


def firing_alerts():
    """Names of alerts in state=firing right now.

    /api/v1/alerts and not the ALERTS metric: this fleet runs Prometheus 3.16,
    where an instant query for ALERTS comes back empty, so a check written
    against it would report "no alerts firing" forever -- including during an
    outage. The endpoint is what the UI itself uses.

    Pending alerts are excluded on purpose. Every alert here has to sit through
    a `for:` window first, so a pending one is an incident that is minutes from
    firing or one that already resolved itself; the digest posts once a night,
    and an all-clear that fails because something was mid-window at 02:45 would
    be amber for a reason nobody can act on. It also means the digest never
    double-reports: if the pending alert does fire, you get the page.
    """
    try:
        alerts = get("%s/api/v1/alerts" % PROM)["data"]["alerts"]
    except (urllib.error.URLError, OSError, ValueError, KeyError):
        return None
    return sorted({str((a.get("labels") or {}).get("alertname", "?"))
                   for a in alerts or [] if a.get("state") == "firing"})


def hours(seconds):
    return "%.1f h" % (seconds / 3600.0)


def checks():
    """(name, ok, line) for everything the green dot has to be true about.

    `ok` is None when the number could not be read. That is amber, never green:
    a check that could not run has not earned anything.
    """
    out = []

    # No series for `up == 0` means no target is down, which is the healthy
    # answer. No series for `count(up)` means Prometheus is scraping nothing,
    # which is not.
    total, down = scalar("count(up)"), scalar("count(up == 0)", empty=0)
    if total is None or down is None or total == 0:
        out.append(("targets", None, "scrape targets: unknown (Prometheus returned nothing)"))
    else:
        out.append(("targets", down == 0,
                    "%d/%d scrape targets up" % (int(total - down), int(total))))

    names = firing_alerts()
    if names is None:
        out.append(("alerts", None, "alerts: unknown (could not read the alert list)"))
    else:
        listed = ", ".join(names[:6]) + ("" if len(names) <= 6 else " (+%d)" % (len(names) - 6))
        out.append(("alerts", not names,
                    "no alerts firing" if not names else "%d alert(s) firing: %s" % (len(names), listed)))

    worst = scalar('min(node_filesystem_avail_bytes{fstype!~"tmpfs|overlay|squashfs|fuse.*"} '
                   '/ node_filesystem_size_bytes{fstype!~"tmpfs|overlay|squashfs|fuse.*"})')
    if worst is None:
        out.append(("disk", None, "disk: unknown (no filesystem metrics)"))
    else:
        out.append(("disk", worst >= DISK_MIN_FREE,
                    "worst filesystem %.0f%% free" % (worst * 100)))

    backup_age = scalar("time() - max(px_backup_last_success_timestamp_seconds)")
    verdict = first_label("px_backup_verdict_info", "verdict")
    if backup_age is None:
        out.append(("backup", None, "backup: unknown (no last-success metric)"))
    else:
        ok = backup_age <= BACKUP_MAX_AGE and (verdict or "UNKNOWN") in BACKUP_OK_VERDICTS
        out.append(("backup", ok, "last good backup %s ago, watchdog verdict %s"
                    % (hours(backup_age), verdict or "unknown")))

    audit_age = scalar("time() - max(nixaudit_last_run_timestamp_seconds)")
    critical = scalar('max(nixaudit_findings{severity="critical"})')
    confined = scalar("min(nixaudit_egress_blocked)")
    if audit_age is None:
        out.append(("audit", None, "audit: unknown (the auditor has never reported)"))
    else:
        # `critical == 0` rather than `not critical`: an unreadable count is
        # None, and None must never satisfy "zero critical findings" -- which is
        # what `(critical or 0) == 0` would have done.
        ok = audit_age <= AUDIT_MAX_AGE and critical == 0 and confined == 1
        out.append(("audit", ok, "fleet audit %s ago: %s, egress %s"
                    % (hours(audit_age),
                       "unknown critical count" if critical is None
                       else "%d critical finding(s)" % int(critical),
                       "confined" if confined == 1 else "NOT CONFIRMED")))

    ship_age = scalar("time() - max(px_journal_last_heartbeat_timestamp_seconds)")
    if ship_age is None:
        out.append(("logs", None, "logs: unknown (the hypervisor shipper never reported)"))
    else:
        out.append(("logs", ship_age <= SHIPPER_MAX_AGE,
                    "hypervisor journal shipped %.0f min ago" % (ship_age / 60.0)))

    return out


def notes():
    """Context that is not a pass/fail. Deliberately not checks: log silence
    belongs to the auditor (it owns the per-host baseline), and CrowdSec ban
    counts swing by tens a day, so either one as a green-blocker would be a
    brittle constant pretending to be a policy."""
    lines = []
    try:
        end = int(time.time())
        result = get("%s/loki/api/v1/query_range?query=%s&start=%d&end=%d&step=3600"
                     % (LOKI, urllib.parse.quote(
                         'count(count by (host) (count_over_time({job="systemd-journal"}[24h])))'),
                        end - 3600, end))["data"]["result"]
        if result and result[0].get("values"):
            lines.append("%d hosts shipped journals in 24h" % float(result[0]["values"][-1][1]))
    except (urllib.error.URLError, OSError, ValueError, KeyError, IndexError):
        pass
    for query, label, fmt in (
        ("max(cs_active_decisions)", "bans", "%d active CrowdSec decisions"),
        ("sum(nixaudit_findings{severity=\"warning\"})", "audit", "%d warning-level audit findings"),
    ):
        value = scalar(query)
        if value is not None:
            lines.append(fmt % int(value))
    return lines


def compose(results, extra):
    failed = [name for name, ok, _ in results if ok is not True]
    level = "green" if not failed else "amber"
    title = "nightly recap" if not failed else "nightly recap: %d check(s) need a look" % len(failed)
    body = "\n".join(["%s %s" % ("-" if ok else "\u2717", line) for _, ok, line in results])
    if extra:
        body += "\n" + "\n".join("- %s" % line for line in extra)
    return level, title, body, failed


def write_metrics(failed):
    directory = TEXTFILE.rsplit("/", 1)[0]
    os.makedirs(directory, exist_ok=True)
    tmp = TEXTFILE + ".tmp"
    with open(tmp, "w") as out:
        out.write('# HELP recap_script_info sha256 of the running recap; missing means it predates this version.\n'
                  '# TYPE recap_script_info gauge\n'
                  'recap_script_info{sha256="%s"} 1\n' % SELF_SHA)
        out.write("# HELP recap_last_run_timestamp_seconds when the recap last finished.\n"
                  "# TYPE recap_last_run_timestamp_seconds gauge\n"
                  "recap_last_run_timestamp_seconds %d\n" % int(time.time()))
        out.write("# HELP recap_green 1 when every check passed, 0 when the message was amber.\n"
                  "# TYPE recap_green gauge\n"
                  "recap_green %d\n" % (1 if not failed else 0))
        out.write("# HELP recap_checks_failed how many checks did not pass.\n"
                  "# TYPE recap_checks_failed gauge\n"
                  "recap_checks_failed %d\n" % len(failed))
    os.replace(tmp, TEXTFILE)


def post(level, title, body):
    payload = {"text": body[:1600], "title": title, "level": level}
    headers = {"Content-Type": "application/json"}
    if BRIDGE_TOKEN:
        headers["X-Pager-Token"] = BRIDGE_TOKEN
    request = urllib.request.Request(BRIDGE, data=json.dumps(payload).encode("utf-8"),
                                     headers=headers, method="POST")
    with urllib.request.urlopen(request, timeout=20) as response:
        return response.status


def main():
    if os.path.exists(STAMP) and time.time() - os.path.getmtime(STAMP) < REPOST_COOLDOWN:
        print("recap already posted within the last %d h; not repeating"
              % (REPOST_COOLDOWN // 3600), flush=True)
        return 0

    results = checks()
    if all(ok is None for _, ok, _ in results):
        # Nothing could be read, which means this instance is broken rather than
        # the fleet being unhealthy. Saying so in the room would be two lies at
        # once: it implies the checks ran, and it marks the night as reported.
        # Exit non-zero instead, and let NightlyRecapStale be the signal.
        print("no check returned a number: Prometheus and Loki are both "
              "unreachable from here; refusing to post", file=sys.stderr)
        return 1
    extra = notes()
    level, title, body, failed = compose(results, extra)

    try:
        status = post(level, title, body)
    except (urllib.error.URLError, OSError) as exc:
        # The bridge is the one dependency that is not sampled: if it is gone,
        # nothing else here matters, and the journal line is the evidence.
        print("could not reach the bridge at %s: %s" % (BRIDGE, exc), file=sys.stderr)
        return 1
    print("recap: %s -> %s (bridge HTTP %s)%s"
          % (level, title, status, (" failed: " + ", ".join(failed)) if failed else ""), flush=True)

    if not 200 <= status < 300:
        # No stamp and no metrics update: the missing recap is the signal, and
        # NightlyRecapStale is what turns it into a page.
        print("bridge refused the recap; leaving no stamp so the timer retries", file=sys.stderr)
        return 1

    os.makedirs(STAMP.rsplit("/", 1)[0], exist_ok=True)
    with open(STAMP, "w") as out:
        out.write(title + "\n")
    write_metrics(failed)
    return 0


if __name__ == "__main__":
    sys.exit(main())
