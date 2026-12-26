#!/bin/bash
#
# Install/refresh the host metrics sampler and its timer on the Proxmox host.
# Run from the repository checkout, on the host, as root:
#
#   scratch/install-px-host-metrics.sh
#
# Why an installer: the host has no checkout, so every script under
# /usr/local/sbin used to be copied by hand. That is how the host ended up
# running a stale backup script for eight weeks while its metrics reported
# success -- the file that ran was not the file in the repository, and nothing
# compared the two. This installer therefore prints both hashes and fails if a
# later run finds the installed copy differing from what it just installed.

set -euo pipefail

SRC=$(cd "$(dirname "$0")" && pwd)

if [ "$(id -u)" != "0" ]; then
  echo "run as root (installs into /usr/local/sbin and /etc/systemd/system)" >&2
  exit 1
fi

install -m 750 -o root -g root "$SRC/px-host-metrics.sh" /usr/local/sbin/px-host-metrics.sh
install -m 644 -o root -g root "$SRC/systemd/px-host-metrics.service" /etc/systemd/system/px-host-metrics.service
install -m 644 -o root -g root "$SRC/systemd/px-host-metrics.timer" /etc/systemd/system/px-host-metrics.timer

systemctl daemon-reload
systemctl enable --now px-host-metrics.timer

# Run once immediately so the new series are in the textfile within a minute
# instead of after the next timer tick.
systemctl restart px-host-metrics.service

want=$(sha256sum "$SRC/px-host-metrics.sh" | awk '{print $1}')
have=$(sha256sum /usr/local/sbin/px-host-metrics.sh | awk '{print $1}')
if [ "$want" != "$have" ]; then
  echo "ERROR: installed copy does not match the repository" >&2
  exit 1
fi
echo "installed px-host-metrics.sh sha256=$have"
echo "it reports itself as: curl -s localhost:9100/metrics | grep px_host_metrics_script_info"
