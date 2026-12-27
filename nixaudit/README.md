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
  `10.20.20.23:3100/9090` and `192.168.1.196:8123` and rejects everything else.
  The rule is not trusted: the auditor probes a non-allowlisted address every
  night and exports the result as `nixaudit_egress_blocked`, so the wall pages
  when it stops being a wall (`AuditorEgressOpen`).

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
   per-host error-count digest and a bounded set of quoted lines. The output is
   asked for as JSON and parsed with three levels of tolerance: strict parse,
   then the first brace-balanced object (the usual failure is a model that says
   "Sure, here you go:" first), then the prose itself. Nothing is discarded,
   because nothing this stage produces can page or act — and each fallback says
   so in the report, so unstructured triage is visible instead of silent. A
   truncated mid-thought answer is kept and marked the same way.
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

`git` exists only inside the `nix-shell` above, so do not add a `git log` proof
line to a script version of this: run under `set -e` it aborts the bootstrap
after the clone and before the switch, which looks like a build failure.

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

Expected on the first run: `nixaudit_llm_ok 1`, `nixaudit_egress_blocked 1`, and
a short list of real findings. `audit: 0 critical, 0 warning, 0 info` is the
target, but the very first night is allowed to be noisier: `baseline.json` starts
empty, so anything that compares against history stays quiet while anything that
compares against a threshold reports whatever is true right now — including
pre-existing failed units nobody had ever looked at.

Two ways to look half-healthy and be blind anyway, both of which this container
hit on its first night and both of which show up as warnings here rather than as
a clean run:

* `prometheus_unreachable` / `loki_unreachable` warnings. Every threshold check
  reads those two APIs; if one is unreachable the checks return nothing, which
  is indistinguishable from nothing being wrong. Prometheus in particular is
  bound to `0.0.0.0` on nixmonitoring and firewalled down to this container plus
  the hypervisor (`networking.nftables` in `nixmonitoring/monitoring.nix`), so a
  connection refused means that allowlist moved.
* A LogQL query that fails to parse answers HTTP 400 and the script records a
  `loki_unreachable` warning. It does not abort the run, so a broken credential
  check looks exactly like a night with no credential attacks.

To confirm the confinement actually bites:

```bash
pct exec 118 -- /run/current-system/sw/bin/bash -lc \
  'runuser -u nixaudit -- curl -m 5 -sS -o /dev/null -w "%{http_code}\n" http://1.1.1.1/ ; echo rc=$?'
```

Expect a **fast** non-zero exit (a reject: "Could not connect"), not a timeout —
a timeout would mean something else is silently dropping the packet.

Do **not** expect a `nixaudit-egress-drop:` journal entry. Inside an
unprivileged container the nftables `log` prefix reaches neither the guest's
journal nor the hypervisor's dmesg, because `nf_log_syslog` is not loaded and a
guest cannot load it. The rule was confirmed once by its own counters
(`nft list table inet nixaudit_egress`, which showed `packets 1` on the log and
reject lines) and after that the nightly probe replaced the log as the evidence.
That is why the confinement is a metric and not a log line.

## What the first night actually found

Kept because none of these stopped the run. Each one either produced a
plausible-looking report or a warning that reads like a quiet night, which is the
failure mode worth writing down: an auditor that cannot see is worse than no
auditor, because it is read as a clean bill of health.

* **gzip on the inference request** → `400 "There was an error parsing the
  body"`. The gateway is a plain OpenAI-compatible server and does not decode
  `Content-Encoding: gzip`; Loki does, so the transport differs per endpoint and
  the shared helper hid that. Now only GETs go through the helper.
* **`\.service` in a LogQL regex** → `400 parse error: invalid char escape`.
  Double-quoted LogQL literals process escapes the way Go does, so a literal dot
  needs `\\.` inside them. The credential-attack check had been returning nothing
  since the day it was written. All regexes here are **raw** strings (backticks)
  now: nothing to escape, so the trap cannot be re-stepped on.
* **`Invalid user` as an SSH pattern, fleet-wide** → thirteen hosts reported a
  failed SSH login that was neither SSH nor a failure: it matched a dbus-broker
  config warning (`Invalid user-name ... user="systemd-timesync"`) that every
  NixOS container logs. Both SSH queries are scoped to
  `systemd_unit="ssh.service"` now.
* **Prometheus on `127.0.0.1`** → seven `connection refused` warnings, and every
  metric-based check silently contributing nothing.
* **LogQL sent to Prometheus.** `count_over_time({job="systemd-journal"}[24h])` is
  a LogQL metric query; pointed at Prometheus it parses as "any metric labelled
  so" and answers with no series. Both log-derived aggregations went to the wrong
  sink, so the per-host log-silence baseline was never recorded and the error
  digest was always empty. Two sinks, two dialects: `prom_query` and
  `loki_metric` are not interchangeable.
* **`detected_level="error"` in a selector.** Loki's `detected_level` is a
  *detected field*: computed at query time, present in the response you get back,
  and **not in the index** — the selector matches nothing, and
  `/loki/api/v1/label/detected_level/values` comes back empty. It is the most
  convincing kind of bug, because the label you filtered on is visibly there in
  the answer. Error lines are matched by pattern now (`ERROR_PATTERN`, measured at
  ~18k lines a day across 18 hosts).
* **`max_tokens` on a reasoning model.** The gateway serves a model that writes
  its thinking into `reasoning_content` first, and `max_tokens` covers both
  halves. At 900 the thinking ate the whole budget: `finish_reason: "length"`,
  and the message came back with **no `content` key**, which surfaced as
  `KeyError: 'content'`. 2400 on the same prompt: 1531 tokens of thinking, a
  1441-character answer, `finish_reason: "stop"`.
* **a bare `401` in the credential pattern** → 771 hits in 24h, of which 362 were
  one iPhone replaying `POST /sync` with an expired Element X token ("Token is
  not active") and zero were login attempts. A 401 is only evidence about a
  credential when the request was offering one, so 401/403 counts are limited to
  `/_matrix/.../login|refresh|password|register`. That leaves a measured baseline
  of ~25 lines a day (dovecot password guessing) under a threshold of 200. The
  finding now also names the top three source addresses, because "who" is the
  first question and the answer is already in the log line.

## Deploying a change to audit.py

Two containers, one hash, so the order matters and the failure is self-inflicted
noise rather than a hole:

1. Edit `audit.py`, recompute `shasum -a 256`, write the new value into
   `AuditorCopyStale` in `nixmonitoring/prometheus-alerts.yml`, commit, push.
2. `nixos-rebuild switch` on **CT118** (it pulls the repo itself: `/root/deploy.sh`).
3. `nixos-rebuild switch` on **CT113**, which is what actually loads the rules
   file. Skipping this leaves the old hash in the running rule set while CT118
   publishes the new one, and `AuditorCopyStale` goes pending for an hour later —
   a false alarm about a copy that is in fact current, raised by the one rule
   whose job is to catch a copy that is stale.

The alert has `for: 2h`, so doing both switches in one sitting never pages.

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
