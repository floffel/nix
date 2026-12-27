#!/bin/bash
#
# Install (or reinstall) the host journal shipper on the Proxmox host.
#
# Run ON THE HOST from a checkout of this repository:
#   bash scratch/install-px-journal-ship.sh
#
# Idempotent. It copies the script and the unit, creates the service user, and
# then verifies three things instead of trusting the copy: the installed hash
# matches the repository, the unit is active, and the textfile metrics appeared.
# The hash is what the BackupWatchdogCopyStale-style rule in
# nixmonitoring/prometheus-alerts.yml matches against, so "installed != repo"
# becomes an alert. Bump nothing here when the script changes -- reinstall, and
# update the expected hash in the rule in the same commit.
set -uo pipefail

SRC=${SRC:-scratch/px-journal-ship.py}
UNIT_SRC=${UNIT_SRC:-scratch/systemd/px-journal-ship.service}
DEST=/usr/local/sbin/px-journal-ship.py
UNIT=/etc/systemd/system/px-journal-ship.service
METRICS=/var/lib/prometheus/node-exporter/px-journal.prom
USER=pxjournal

fail() { echo "FAIL: $*" >&2; exit 1; }
[ -r "$SRC" ] || fail "$SRC not readable; run this from the repository root"
[ -r "$UNIT_SRC" ] || fail "$UNIT_SRC not readable"

python3 -c "import ast,sys; ast.parse(open('$SRC').read())" || fail "python syntax error in $SRC"

want=$(sha256sum "$SRC" | awk '{print $1}')

if ! id -u "$USER" >/dev/null 2>&1; then
  useradd --system --no-create-home --shell /usr/sbin/nologin "$USER" || fail "could not create $USER"
  echo "created service user $USER"
fi

# The metrics file lives in node_exporter's textfile directory, which Debian
# owns as prometheus:prometheus 0755 -- so the service user cannot write it,
# and the unit starts fine while exporting nothing. Making the directory
# group-writable and setgid (new files inherit the group, so node_exporter
# keeps reading them) plus one group membership is the whole fix, and it is
# done here because doing it by hand is how the next host gets it wrong.
install -d -m 0755 -o prometheus -g prometheus /var/lib/prometheus/node-exporter
chmod 2775 /var/lib/prometheus/node-exporter || fail "could not make the textfile directory group-writable"
if ! id -nG "$USER" | tr ' ' '\n' | grep -qx prometheus; then
  usermod -aG prometheus "$USER" || fail "could not add $USER to the prometheus group"
  echo "added $USER to group prometheus"
fi

# Fail here rather than after eight seconds of "unit active": the two things
# that actually break are journal read access and the metrics directory.
runuser -u "$USER" -- touch /var/lib/prometheus/node-exporter/.writetest \
  || fail "$USER cannot write the textfile directory"
rm -f /var/lib/prometheus/node-exporter/.writetest
runuser -u "$USER" -- journalctl -n 1 --no-pager >/dev/null 2>&1 \
  || echo "NOTE: journalctl as $USER needs SupplementaryGroups=systemd-journal, which only systemd applies at unit start; the real check is the unit's own log below."

install -d -m 0755 /usr/local/sbin
install -m 0755 -o root -g root "$SRC" "$DEST"
install -m 0644 -o root -g root "$UNIT_SRC" "$UNIT"

have=$(sha256sum "$DEST" | awk '{print $1}')
[ "$have" = "$want" ] || fail "hash mismatch after install: $have != $want"
echo "installed $DEST sha256=$have"

systemctl daemon-reload
systemctl enable --now px-journal-ship.service || fail "could not start px-journal-ship"
sleep 8

state=$(systemctl show -p ActiveState --value px-journal-ship)
echo "unit: $state"
[ "$state" = active ] || { journalctl -u px-journal-ship -n 25 --no-pager; fail "unit not active"; }

if [ -r "$METRICS" ]; then
  grep -E 'px_journal_(shipper_info|last_heartbeat|log_events_total\{kind="ssh)' "$METRICS" | head -6
  grep -q "sha256=\"$want\"" "$METRICS" || fail "metrics report a different hash than was installed"
else
  fail "$METRICS not written; the shipper may have failed to reach the journal"
fi

echo
echo "OK. Journal now ships to Loki as host=\$(hostname); verify with:"
echo "  curl -sG http://10.20.20.23:3100/loki/api/v1/label/host/values | tr , '\n' | grep px"
