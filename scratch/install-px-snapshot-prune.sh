#!/bin/bash
#
# Install/refresh the weekly snapshot prune on the Proxmox host.
# Run from the repository checkout, on the host, as root:
#
#   scratch/install-px-snapshot-prune.sh
#
# Idempotent: safe to re-run after every change to the script or the units.
# Nothing is destroyed by installing -- the first real pass happens when the
# timer fires, and its output is in journalctl -u px-snapshot-prune.service.

set -euo pipefail

SRC=$(cd "$(dirname "$0")" && pwd)

if [ "$(id -u)" != "0" ]; then
  echo "run as root (installs into /usr/local/sbin and /etc/systemd/system)" >&2
  exit 1
fi

install -m 700 -o root -g root "$SRC/px-prune-snapshots.sh" /usr/local/sbin/px-prune-snapshots.sh
install -m 644 -o root -g root "$SRC/systemd/px-snapshot-prune.service" /etc/systemd/system/px-snapshot-prune.service
install -m 644 -o root -g root "$SRC/systemd/px-snapshot-prune.timer" /etc/systemd/system/px-snapshot-prune.timer

systemctl daemon-reload
systemctl enable --now px-snapshot-prune.timer

echo "installed. First look at what it WOULD remove:"
echo "  /usr/local/sbin/px-prune-snapshots.sh            # dry run"
echo "then run it for real with: systemctl start px-snapshot-prune.service"
echo
systemctl --no-pager --no-legend list-timers px-snapshot-prune.timer
