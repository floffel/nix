"""Alertmanager -> Matrix formatter.

Alertmanager has no Matrix receiver, and hookshot's generic webhook takes a
plain {"text": ...} body, so something has to turn a webhook payload into one
readable line per alert. That is this file: a ten-line HTTP server that
Alertmanager posts to and that posts on to hookshot.

It is the successor to ntfy-bridge.py, which did the same job against ntfy.sh.
The formatting is deliberately unchanged, because it was written against real
pages from the 2026-11-26 outage: Alertmanager's raw body arrives as several
hundred characters of JSON on the receiving device, so the summarising has to
happen before the network leaves the building.

Standard library only, and no secret in this file. The secret is the URL it
posts to: hookshot keys generic webhooks on a random hookId and treats that id
as a bearer credential, so MATRIX_WEBHOOK_URL arrives from an env file under
/var/lib/secrets and is not baked into the Nix store or this repo. Knowing the
URL lets you write into the alerts room (spam, not disclosure), which is also
why hookshot's listener binds the LAN address instead of 0.0.0.0 and why the
room is read with a real Matrix login.

Two payload shapes are accepted: an Alertmanager webhook (summarised by
render()), and a direct {"text": ..., "title": ...} for callers that already
know what they want said -- the Proxmox backup watchdog uses that one, since it
pages about the nightly restic run and has no Alertmanager incident to forge.
"""

import hmac
import ipaddress
import json
import os
import sys
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

WEBHOOK = os.environ.get("MATRIX_WEBHOOK_URL", "").strip()
# Shared token callers must present.  Without it the bridge is an open relay
# into the alerts room: it holds the hookId, so anything that can reach port
# 9099 can post as the pager bot.  "LAN only" was the previous boundary and it
# is still the network one, but a laptop with a malware problem is on the LAN.
# Loopback stays usable for this container's own callers only because
# Alertmanager talks to us over it -- see ALLOW_LOOPBACK.
TOKEN = os.environ.get("PAGER_TOKEN", "").strip()
# Loopback is exempt.  Not for convenience: Alertmanager's webhook receiver
# cannot read a secret at run time any other way than through a second copy of
# the token file, and two copies of one secret is how you get two versions of
# it.  A caller already inside this container gains nothing by being exempt --
# this process holds the hookId in its own environment, so anything that can
# read that has the webhook anyway.  The boundary that matters is the LAN, and
# the LAN is not exempt.
EXEMPT_NETS = [ipaddress.ip_network("127.0.0.0/8"), ipaddress.ip_network("::1/128")]
# 9099, not 9094: Alertmanager binds 9093 for its web API and 9094 for the
# gossip cluster, so taking 9094 makes alertmanager fail to start with
# "bind: address already in use" (that is how this was first caught).
PORT = int(os.environ.get("BRIDGE_PORT", "9099"))
BIND = os.environ.get("BRIDGE_BIND", "127.0.0.1")
MAX_ALERTS = 6
BODY_LIMIT = 900

# Matrix has no notification priorities, so severity becomes a prefix the eye
# catches in a room list. The mention that actually triggers a push is added by
# the hookshot hook (scratch/matrix-alerts-setup.sh), not here.
CRITICAL_PREFIX = "\U0001f534 "


def render(payload):
    """Turn an Alertmanager webhook into (title, body, critical)."""
    status = str(payload.get("status", "firing")).lower()
    alerts = payload.get("alerts") or []

    names = sorted({str((a.get("labels") or {}).get("alertname", "alert")) for a in alerts})
    title = "%s: %s" % ("RESOLVED" if status == "resolved" else "FIRING", ", ".join(names))
    if len(alerts) > 1:
        title += " (%d alerts)" % len(alerts)

    lines = []
    critical = False
    for alert in alerts[:MAX_ALERTS]:
        labels = alert.get("labels") or {}
        annotations = alert.get("annotations") or {}
        if (labels.get("severity") or "") == "critical":
            critical = True
        where = labels.get("instance") or labels.get("job") or ""
        summary = (annotations.get("summary") or labels.get("alertname") or "alert").strip()
        detail = (annotations.get("description") or "").strip().replace("\n", " ")
        # Summaries already name the instance for most rules; repeating it makes
        # the line too long to read in a notification.
        suffix = ""
        if where and where not in summary:
            suffix = " @ %s" % where
        lines.append("- %s%s" % (summary, suffix))
        if detail:
            lines.append("  %s" % detail[:BODY_LIMIT])
    if len(alerts) > MAX_ALERTS:
        lines.append("- ... and %d more" % (len(alerts) - MAX_ALERTS))

    return title, "\n".join(lines) or title, critical


def compose(title, body, critical):
    """One markdown message. Hookshot renders markdown itself."""
    text = "**%s**\n%s" % (title, body) if title else body
    if critical:
        text = CRITICAL_PREFIX + text
    return text


def publish(text):
    """POST to hookshot and return the upstream HTTP status."""
    data = json.dumps({"text": text}).encode("utf-8")
    request = urllib.request.Request(
        WEBHOOK,
        data=data,
        headers={"Content-Type": "application/json"},
        method="POST",
    )
    with urllib.request.urlopen(request, timeout=15) as response:
        return response.status


class Handler(BaseHTTPRequestHandler):
    # HTTP/1.1 would advertise keep-alive, and Alertmanager's webhook client
    # then holds the connection open. With a single-threaded server that one
    # idle connection stops every later page from being served -- curl got
    # "connection failed" while the service was up and delivering. So: threads,
    # and close each connection after its response.
    protocol_version = "HTTP/1.1"
    close_connection = True

    def reply(self, code, body=b""):
        self.send_response(code)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Connection", "close")
        self.end_headers()
        if body:
            self.wfile.write(body)

    def do_POST(self):
        if not self.authorised():
            # 401 and nothing else: a wrong token must not look like a broken
            # bridge, and Alertmanager retries on 5xx but not on 4xx, so 401
            # also stops a misconfigured sender from hammering the room.
            print("rejected %s: bad or missing token" % self.client_address[0],
                  file=sys.stderr, flush=True)
            return self.reply(401, b"unauthorised\n")
        length = int(self.headers.get("Content-Length") or 0)
        try:
            payload = json.loads(self.rfile.read(length).decode("utf-8"))
        except Exception as exc:
            print("bad webhook payload: %s" % exc, file=sys.stderr, flush=True)
            return self.reply(400)
        try:
            if payload.get("text"):
                title = str(payload.get("title") or "")[:120]
                body = str(payload["text"])[:2000]
                # The watchdog sends priority=high for a failed backup; carry
                # that over into the prefix so the two senders look the same.
                critical = str(payload.get("priority") or "").strip() in ("high", "urgent", "5")
            else:
                title, body, critical = render(payload)
            text = compose(title, body, critical)
        except Exception as exc:
            print("bad webhook payload: %s" % exc, file=sys.stderr, flush=True)
            return self.reply(400)
        try:
            upstream = publish(text)
        except Exception as exc:
            # Non-2xx makes Alertmanager log and retry the notification, which
            # is what turns "the pager is down" into a visible error.
            print("publish failed (%s): %s" % (title, exc), file=sys.stderr, flush=True)
            return self.reply(502)
        if not 200 <= upstream < 300:
            print("hookshot returned %s (%s)" % (upstream, title), file=sys.stderr, flush=True)
            return self.reply(502)
        self.reply(200)

    def do_GET(self):
        # Liveness only. Whether the *room* still receives is proved by the
        # hookshot scrape (PrometheusTargetDown) and by the test in
        # scratch/matrix-alerts-setup.sh.
        # Deliberately unauthenticated: a probe that needs a secret cannot tell
        # the difference between "no token" and "no bridge".
        self.reply(200, b"ok\n")

    def authorised(self):
        """True if this POST may post to the room.

        Both header shapes are accepted because the non-local sender is a shell
        script: the Proxmox watchdog sends X-Pager-Token, and anything written
        later can use the standard Authorization: Bearer.  Compared in constant
        time -- the token is a secret, and this is a network-facing compare.
        """
        if not TOKEN:
            # Refusing to start on a missing token (see main()) means this is
            # only reachable if someone sets BRIDGE_ALLOW_UNAUTHENTICATED on
            # purpose, which is how you debug a room you just locked out.
            return True
        try:
            peer = ipaddress.ip_address(self.client_address[0])
        except ValueError:
            peer = None
        if peer is not None and any(peer in net for net in EXEMPT_NETS):
            return True
        supplied = self.headers.get("X-Pager-Token") or ""
        if not supplied:
            auth = self.headers.get("Authorization") or ""
            if auth.lower().startswith("bearer "):
                supplied = auth[7:].strip()
        return bool(supplied) and hmac.compare_digest(supplied, TOKEN)

    def log_message(self, fmt, *args):
        pass


def main():
    if not WEBHOOK:
        print("MATRIX_WEBHOOK_URL is not set; refusing to start", file=sys.stderr)
        return 1
    if not TOKEN and not os.environ.get("BRIDGE_ALLOW_UNAUTHENTICATED"):
        print("PAGER_TOKEN is not set; refusing to start (the bridge is an "
              "open relay into the alerts room without it)", file=sys.stderr)
        return 1
    ThreadingHTTPServer((BIND, PORT), Handler).serve_forever()
    return 0


if __name__ == "__main__":
    sys.exit(main())
