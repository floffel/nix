#!/usr/bin/env python3
"""Ship the Proxmox host's journal to Loki, and count a few security signals.

Why this exists: every guest ships its journal to Loki through Alloy, but the
hypervisor did not, so the one machine that owns every container -- root SSH
logins, kernel messages, vzdump, pmxcfs, cron -- was invisible to anything that
reads logs centrally.  In 24 hours it writes about 14k lines, including ~1.6k
from sshd, and there is no fail2ban or CrowdSec bouncer on this host, so nothing
at all was watching it.

Why not Alloy: the host is Debian with no nix and no Grafana apt repo.  Adding a
third-party repository and a daemon to a hypervisor to move 14k lines a day is
the wrong trade, so this is stdlib-only python3 and nothing else to install.

The metrics half matters as much as the shipping half.  Log content cannot be
alerted on from Prometheus rules, so the patterns that must page are counted
here, at ingest time, and exported through the node_exporter textfile
collector.  The pattern list below is the whole contract -- it is deliberately
short, fixed-label, and readable in one screen, because a log-based alert whose
conditions nobody can read is not an alert.

Read-only by construction: it reads the journal and POSTs to Loki.  Nothing here
may write outside its state directory and /var/lib/prometheus/node-exporter.
"""

import gzip
import hashlib
import json
import os
import re
import select
import signal
import socket
import subprocess
import sys
import time
import urllib.error
import urllib.request

LOKI = os.environ.get("LOKI_URL", "http://10.20.20.23:3100/loki/api/v1/push")
STATEDIR = os.environ.get("STATEDIR", "/var/lib/px-journal-ship")
CURSOR = os.path.join(STATEDIR, "cursor")
# Written by the shipper, read by node_exporter. The collector ignores files
# that do not end in .prom, so the .tmp scratch name is safe to build in place.
METRICS = os.environ.get("METRICS", "/var/lib/prometheus/node-exporter/px-journal.prom")
HOST = os.environ.get("HOSTNAME_LABEL") or socket.gethostname()
SKIP_UNITS = {"px-journal-ship.service"}  # do not feed our own logs back in

BATCH = 200
FLUSH_SECONDS = 5.0
IDLE_HEARTBEAT_SECONDS = 5.0
PUSH_TIMEOUT = 10
PUSH_RETRIES = 3
# What we keep if Loki is unreachable. Older entries are dropped first: for
# intrusion detection the newest lines are the ones anyone acts on, and a
# bounded buffer means a long Loki outage cannot grow this process's memory.
MAX_BUFFERED = 5000
# First-run history window, and a hard cap on it. The window exists so a fresh
# install is useful immediately; the cap exists so a wrong guess about retention
# cannot turn into a bulk import.
BOOTSTRAP_SINCE = os.environ.get("BOOTSTRAP_SINCE", "-1h")
BOOTSTRAP_LIMIT = int(os.environ.get("BOOTSTRAP_LIMIT", "20000"))

# name -> compiled pattern. Keep labels low-cardinality: one series per name,
# no per-IP or per-user labels, or a brute-force attempt would itself become a
# cardinality attack on Prometheus.
PATTERNS = {
    "ssh_auth_failure": re.compile(
        r"Failed password|Invalid user|maximum authentication attempts"
        r"|Connection closed by authenticating user|not allowed because"
    ),
    "ssh_accepted": re.compile(r"Accepted (publickey|password|keyboard-interactive)"),
    "privilege_escalation": re.compile(r"COMMAND=/|pam_unix\(sudo:session\): session opened"),
    "sudo_auth_failure": re.compile(r"sudo.*authentication failure|sudo:.*incorrect password"),
    "oom_kill": re.compile(r"Out of memory|oom-kill|Killed process \d+"),
    "zfs_data_error": re.compile(r"data error|checksum error|persistent errors|cannot open"),
    "cluster_fs_error": re.compile(r"pmxcfs|corosync.*(error|lost|recovered)", re.I),
    "container_error": re.compile(r"pve-container@(?:\d+):.*(?:ERROR|failed|timed out)", re.I),
}

counters = {name: 0 for name in PATTERNS}
shipped = 0
dropped = 0
push_failures = 0
heartbeat = 0.0
running = True


def stop(signum, frame):
    global running
    running = False


signal.signal(signal.SIGTERM, stop)
signal.signal(signal.SIGINT, stop)

self_sha = "unknown"
try:
    with open(__file__, "rb") as handle:
        self_sha = hashlib.sha256(handle.read()).hexdigest()
except OSError:
    pass


def field(record, key, default=""):
    """Journal fields are strings, except when entries were merged, in which
    case systemd hands out a list -- take the last value rather than crash."""
    value = record.get(key, default)
    if isinstance(value, list):
        value = value[-1] if value else default
    return str(value)


def label(value):
    """Loki rejects a label with a newline or an unexpected quote, and one bad
    record must not stop the stream."""
    value = re.sub(r"[^0-9A-Za-z_.:/@-]", "_", str(value))
    return value[:80] or "unknown"


def record_line(record):
    """(labels, nanoseconds, line) for one journal record."""
    unit = field(record, "_SYSTEMD_UNIT") or field(record, "SYSLOG_IDENTIFIER") or "unknown"
    labels = {
        "host": label(HOST),
        "job": "systemd-journal",
        "systemd_unit": label(unit),
    }
    usec = field(record, "__REALTIME_TIMESTAMP", "0")
    try:
        ts_ns = str(int(usec) * 1000)
    except ValueError:
        ts_ns = str(int(time.time() * 1e9))
    # The unit name is already a label, so the line carries identifier + message.
    # PRIORITY is deliberately not repeated in the text: Loki detects the level
    # itself (detected_level) and a leading "6" only makes lines harder to read.
    ident = field(record, "SYSLOG_IDENTIFIER") or field(record, "_COMM")
    line = " ".join(p for p in (ident, field(record, "MESSAGE")) if p)
    return labels, ts_ns, line


def scan(line):
    for name, pattern in PATTERNS.items():
        if pattern.search(line):
            counters[name] += 1


def write_metrics():
    """Atomic write; the collector renames nothing, so a half-written file would
    drop the whole set silently (that is how the mail metrics vanished in
    November 2026)."""
    tmp = METRICS + ".tmp"
    try:
        os.makedirs(os.path.dirname(METRICS), exist_ok=True)
        with open(tmp, "w") as out:
            out.write(
                "# HELP px_journal_shipper_info sha256 of the running shipper; "
                "missing means it is not installed or predates this version.\n"
                "# TYPE px_journal_shipper_info gauge\n"
                'px_journal_shipper_info{sha256="%s"} 1\n' % self_sha
            )
            out.write("# HELP px_journal_shipped_total lines pushed to Loki.\n"
                      "# TYPE px_journal_shipped_total counter\n"
                      "px_journal_shipped_total %d\n" % shipped)
            out.write("# HELP px_journal_dropped_total lines discarded because Loki could not be reached.\n"
                      "# TYPE px_journal_dropped_total counter\n"
                      "px_journal_dropped_total %d\n" % dropped)
            out.write("# HELP px_journal_push_failures_total failed push attempts.\n"
                      "# TYPE px_journal_push_failures_total counter\n"
                      "px_journal_push_failures_total %d\n" % push_failures)
            out.write("# HELP px_journal_last_heartbeat_timestamp_seconds when the ship loop last ran; staleness means wedged or dead.\n"
                      "# TYPE px_journal_last_heartbeat_timestamp_seconds gauge\n"
                      "px_journal_last_heartbeat_timestamp_seconds %d\n" % int(heartbeat))
            out.write("# HELP px_journal_last_push_timestamp_seconds when a push last returned 2xx.\n"
                      "# TYPE px_journal_last_push_timestamp_seconds gauge\n"
                      "px_journal_last_push_timestamp_seconds %d\n" % int(last_push))
            out.write("# HELP px_journal_log_events_total security-relevant lines counted at ingest. See PATTERNS in px-journal-ship.py for the definitions.\n"
                      "# TYPE px_journal_log_events_total counter\n")
            for name, value in sorted(counters.items()):
                out.write('px_journal_log_events_total{kind="%s"} %d\n' % (name, value))
        os.replace(tmp, METRICS)
    except OSError as exc:
        print("metrics write failed: %s" % exc, file=sys.stderr, flush=True)


last_push = 0.0


def push(batch):
    """POST one batch. Returns True on 2xx."""
    global push_failures, last_push
    if not batch:
        return True
    streams = {}
    for labels, ts_ns, line in batch:
        key = tuple(sorted(labels.items()))
        streams.setdefault(key, {"stream": dict(key), "values": []})["values"].append([ts_ns, line])
    body = json.dumps({"streams": list(streams.values())}).encode("utf-8")
    request = urllib.request.Request(
        LOKI,
        data=gzip.compress(body, 1),
        headers={
            "Content-Type": "application/json",
            "Content-Encoding": "gzip",
            "User-Agent": "px-journal-ship/1",
        },
        method="POST",
    )
    for attempt in range(PUSH_RETRIES):
        try:
            with urllib.request.urlopen(request, timeout=PUSH_TIMEOUT) as response:
                if 200 <= response.status < 300:
                    last_push = time.time()
                    return True
                push_failures += 1
        except (urllib.error.URLError, OSError, ValueError) as exc:
            push_failures += 1
            print("push failed (%d/%d): %s" % (attempt + 1, PUSH_RETRIES, exc),
                  file=sys.stderr, flush=True)
        time.sleep(1 + attempt * 2)
    return False


def journal():
    cmd = [
        "journalctl", "-f", "-o", "json", "--no-pager",
        "--cursor-file", CURSOR,
    ]
    # No --since here: journalctl refuses to combine it with --cursor-file
    # ("Please specify only one of --since=, --cursor=, --cursor-file=,
    # --after-cursor=") and exits 1, which looks like a journal problem and is
    # an argument problem. The first-run window is seeded by bootstrap()
    # instead, so this call is the same every time.
    #
    # stderr is inherited on purpose. Sending it to DEVNULL turned "insufficient
    # permissions" into a silent restart loop; now journalctl's own words reach
    # journalctl -u px-journal-ship.
    return subprocess.Popen(cmd, stdout=subprocess.PIPE, text=True, bufsize=1)


def bootstrap():
    """First run only: push the recent window, then leave the cursor at its end.

    Without this the follow loop starts from the beginning of the archive --
    940 MB on this host -- and the first thing the new log pipeline does is
    flood Loki. BOOTSTRAP_LIMIT caps it so a mistake here cannot take the log
    store down with it.
    """
    cmd = ["journalctl", "--since", BOOTSTRAP_SINCE, "-o", "json", "--no-pager",
           "--show-cursor"]
    proc = subprocess.run(cmd, capture_output=True, text=True)
    if proc.returncode != 0:
        print("bootstrap journalctl rc=%s: %s" % (proc.returncode, proc.stderr.strip()[:200]),
              file=sys.stderr, flush=True)
        return []
    entries = []
    cursor = None
    for line in proc.stdout.splitlines():
        if line.startswith("cursor="):
            cursor = line[len("cursor="):].strip()
            continue
        if not line.strip():
            continue
        try:
            entries.append(json.loads(line))
        except ValueError:
            continue
    if cursor:
        with open(CURSOR, "w") as handle:
            handle.write(cursor)
    if len(entries) > BOOTSTRAP_LIMIT:
        print("bootstrap truncated %d entries to %d" % (len(entries), BOOTSTRAP_LIMIT),
              file=sys.stderr, flush=True)
        entries = entries[-BOOTSTRAP_LIMIT:]
    return entries


def main():
    global shipped, dropped, heartbeat
    os.makedirs(STATEDIR, exist_ok=True)
    heartbeat = time.time()
    buffer = []
    flushed = time.time()
    beat = time.time()

    if not os.path.exists(CURSOR):
        for record in bootstrap():
            labels, ts_ns, text = record_line(record)
            if labels["systemd_unit"] in SKIP_UNITS:
                continue
            scan(text)
            buffer.append((labels, ts_ns, text))
        print("bootstrapped %d entries from %s" % (len(buffer), BOOTSTRAP_SINCE),
              file=sys.stderr, flush=True)
        if push(buffer):
            shipped += len(buffer)
            buffer = []

    proc = journal()

    while running:
        ready, _, _ = select.select([proc.stdout], [], [], 1.0)
        now = time.time()

        if ready:
            line = proc.stdout.readline()
            if not line:
                # journalctl exits when its files vanish (vacuum, reboot).
                rc = proc.poll()
                if rc is not None:
                    print("journalctl exited rc=%s; restarting" % rc, file=sys.stderr, flush=True)
                    time.sleep(2)
                    proc = journal()
                continue
            try:
                record = json.loads(line)
            except ValueError:
                continue
            if not record:
                continue
            labels, ts_ns, text = record_line(record)
            if labels["systemd_unit"] in SKIP_UNITS:
                continue
            scan(text)
            buffer.append((labels, ts_ns, text))
            if len(buffer) > MAX_BUFFERED:
                drop = len(buffer) - MAX_BUFFERED
                del buffer[:drop]
                dropped += drop

        if len(buffer) >= BATCH or (buffer and now - flushed >= FLUSH_SECONDS):
            if push(buffer):
                shipped += len(buffer)
                buffer = []
            else:
                drop = max(1, len(buffer) - MAX_BUFFERED // 2)
                dropped += drop
                del buffer[:drop]
                print("dropped %d lines after failed push" % drop, file=sys.stderr, flush=True)
            flushed = now

        if now - beat >= IDLE_HEARTBEAT_SECONDS:
            heartbeat = now
            beat = now
            write_metrics()

    push(buffer)
    write_metrics()
    proc.terminate()
    return 0


if __name__ == "__main__":
    sys.exit(main())
