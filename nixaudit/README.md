# nixaudit — nightly fleet audit (CT118)

Wakes at 02:00, reads Prometheus and Loki, runs deterministic intrusion checks,
asks the local LLM to turn the result into something readable, writes a report
and exports metrics. No inbound service, no shell, no credentials beyond the
inference endpoint, and an output firewall rule that lets it reach exactly two
destinations.

## Why it is a separate container

Its prompt is built from log lines, and log lines are attacker-writable text:
User-Agent strings, usernames, requested paths, filenames. Everything they can
steer has to be somewhere that cannot do anything with it. So the auditor has

* no SSH keys and no admin credentials — the only secret is the inference token,
  which buys nothing but completions;
* no tools — one completion, no agent loop, nothing that could run a command;
* `RestrictAddressFamilies=AF_INET`, `ProtectSystem=strict`, `NoNewPrivileges`,
  empty `CapabilityBoundingSet`, dynamic-free static uid 930;
* an nftables output rule confined to uid 930 that allows
  `10.20.20.23:3100/9090` and `192.168.1.196:8123` and rejects everything else,
  logging before rejecting so a blocked auditor leaves a trace.

The administrator is deliberately **not** confined: `nix-shell`,
`nixos-rebuild` and debugging must keep working. Confining the admin would be
theatre with a support burden.

## Why the model does not page you

`audit.py` has three stages and the split is the design:

1. **Deterministic checks** — fixed thresholds over Prometheus and Loki:
   log silence (a host that shipped yesterday and says nothing today), failed
   SSH authentications, *root SSH from an address never seen before*, auth
   failures on the internet-facing services, units in `state=failed`, unexplained
   reboots, and instances that appeared overnight.
2. **LLM triage** — one completion at temperature 0 over those findings plus a
   per-host error-count digest and a bounded set of quoted lines. Output must
   validate against a JSON schema or it is discarded.
3. **Report + metrics** — `/var/lib/nixaudit/reports/<utc>.md`, plus
   `nixaudit_*` in the textfile directory.

Only stage 1 can cause a page, via `nixaudit_findings{severity="critical"}` in
`nixmonitoring/prometheus-alerts.yml`. The model's output is never a paging
condition and never an action, so a hallucination costs a paragraph rather than a
3am wake-up or a compromised host.

Log excerpts reach the prompt inside `<UNTRUSTED>` markers, with control
characters stripped, fences neutralised, length capped, and a system prompt that
states the data is not an instruction. That is mitigation, not a guarantee — the
guarantee is that the process cannot reach anything it was not given.

## Creation

VMID 118, `10.20.20.28` / `fd01::28` (`hosts.nix`). Small: it runs python3 once
a day.

```bash
pct create 118 local:vztmpl/nixos-image-lxc-proxmox-26.05pre-git-x86_64-linux.tar.xz \
  --hostname nixaudit --ostype nixos --unprivileged 1 --features nesting=1 \
  --storage fast --rootfs fast:8 --cores 1 --memory 1024 --swap 1024 \
  --onboot 1 --startup order=6 \
  --net0 name=eth0,bridge=vmbr1,gw=10.20.20.1,gw6=fd01::1,ip=10.20.20.28/24,ip6=fd01::28/64
pct start 118
```

No `lxc.mount.entry` lines — nothing is shared in, and that is deliberate: the
auditor reads the fleet over HTTP, so a compromised auditor cannot reach a
container's files or secrets.

A fresh image has neither `git` nor a populated channel, so bootstrap first
(this is the same sequence as `niximmich/README.md`, with the channel the rest of
the fleet is on):

```bash
pct exec 118 -- /run/current-system/sw/bin/bash -lc '
  nix-channel --add https://channels.nixos.org/nixos-26.11 nixos && nix-channel --update
  export NIX_PATH=nixpkgs=/nix/var/nix/profiles/per-user/root/channels/nixos:nixos-config=/etc/nixos/configuration.nix:/nix/var/nix/profiles/per-user/root/channels
  nix-shell -p git --run "git clone https://github.com/floffel/nix.git /root/nixos-config"
  ln -sfn /root/nixos-config/nixaudit/configuration.nix /etc/nixos/configuration.nix
  ln -sfn /root/nixos-config/common-lxc.nix /etc/nixos/common-lxc.nix
  ln -sfn /root/nixos-config/hosts.nix /etc/nixos/hosts.nix
  cd /root && nixos-rebuild switch'
```

Then the inference token, which is the gateway token and is not in the repo:

```bash
pct exec 118 -- /run/current-system/sw/bin/bash -lc '
  install -d -m 0750 -o nixaudit -g nixaudit /var/lib/secrets/nixaudit
  printf "%s" "<gateway token>" > /var/lib/secrets/nixaudit/llm-key
  chmod 0600 /var/lib/secrets/nixaudit/llm-key
  chown nixaudit:nixaudit /var/lib/secrets/nixaudit/llm-key'
```

## Verifying a fresh install

```bash
pct exec 118 -- /run/current-system/sw/bin/bash -lc '
  systemctl list-timers nixaudit.timer --no-pager | head -3
  systemctl start nixaudit.service
  journalctl -u nixaudit.service -n 20 --no-pager
  cat /var/lib/node-exporter-textfile/audit.prom
  ls -t /var/lib/nixaudit/reports | head -3'
```

Expected on the first run: `audit: 0 critical, 0 warning, 0 info -> ...` or a
short list of real findings, `nixaudit_llm_ok 1` if the gateway is up, and
`nixaudit-egress-drop:` lines in the journal if the allowlist is wrong — the
latter is the one failure that still produces a plausible-looking report.

To confirm the confinement actually bites:

```bash
pct exec 118 -- /run/current-system/sw/bin/bash -lc \
  'runuser -u nixaudit -- curl -m 5 -sS -o /dev/null -w "%{http_code}\n" http://1.1.1.1/ ; echo rc=$?'
```

Expect a non-zero exit and a `nixaudit-egress-drop:` journal entry, not a
timeout.

## Known limits

* Prometheus rules cannot query Loki, so anything log-derived becomes a metric
  where the log is read. That is why the host shipper
  (`scratch/px-journal-ship.py`) counts SSH failures itself, and why this script
  does its log counting at 02:00 rather than as an alert.
* Baselines (`journal_hosts`, `root_sources`, `instances`) live in
  `/var/lib/nixaudit/baseline.json` and start empty. The first run records and
  stays quiet on purpose — otherwise the first night of a new auditor pages for
  every address that has ever logged in.
* No file-integrity or new-user detection: neither Prometheus nor Loki sees
  `/etc/passwd`. That needs auditd or a baseline scanner, not a night job.
* The model endpoint sits behind the WireGuard tunnel and has been down before
  (24 days, undiscovered, until `LlmBackendDown`). Triage degrades to
  `nixaudit_llm_ok 0`; the checks do not.
