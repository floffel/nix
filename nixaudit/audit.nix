# NixOS Service Configuration for the nightly fleet audit
#
# What this is: a container that wakes at 02:00, reads Prometheus and Loki,
# runs a handful of deterministic intrusion checks, asks a language model to turn
# the result into prose, writes a report, and exports metrics. It has no inbound
# service, no shell access, no credentials beyond the inference endpoint, and an
# output firewall rule so that "prompt injection becomes exfiltration" is not a
# network problem.
#
# Read nixaudit/audit.py first: the paging decision is made there, by fixed
# thresholds, and never by the model. This file only contains the walls.
{ config, pkgs, lib, ... }:

let
  # Fixed uid because the nftables rule below matches on it. NixOS would
  # otherwise allocate one, and an allocator bump would silently widen or narrow
  # the confinement -- a firewall rule that depends on a uid that can move is not
  # a firewall rule.
  auditUid = 930;
  # The two deep-audit uids (deep.nix). Named here as well because the egress
  # table below is the one place all three are decided, and a rule that says
  # "931" in one file and "the postman" in another is how a wall gets left open.
  postmanUid = 931;
  deepUid = 932;
  nixmonitoring = "10.20.20.23";  # Loki 3100, Prometheus 9090 (hosts.nix)
  llmHost = "192.168.1.196";      # the OpenAI-compatible backend, see nixnginx/nginx.nix
  secretsDir = "/var/lib/secrets/nixaudit";
in
{
  users.groups.nixaudit = { };
  users.users.nixaudit = {
    isSystemUser = true;
    uid = auditUid;
    group = "nixaudit";
    # The textfile directory is owned by node-exporter; group membership plus the
    # setgid bit in common-lxc.nix is what lets an unprivileged service publish
    # metrics without running as root.
    extraGroups = [ "node-exporter" ];
    home = "/var/lib/nixaudit";
    description = "Nightly fleet auditor";
  };

  # The inference key. Deliberately not in the repository and not generated
  # here: it is a copy of the gateway token, and a service that invents its own
  # credential would fail in a way that looks like an attack. Create it once:
  #   install -m 0600 -o nixaudit -g nixaudit /dev/null \
  #     /var/lib/secrets/nixaudit/llm-key && echo '<token>' > .../llm-key
  # Without it the audit still runs and still pages on real findings; it just
  # skips the prose, and nixaudit_llm_ok 0 makes that visible instead of silent.
  systemd.services.nixaudit-secrets = {
    description = "Create the nixaudit secrets directory";
    wantedBy = [ "multi-user.target" ];
    before = [ "nixaudit.service" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
    };
    script = ''
      install -d -m 0750 -o nixaudit -g nixaudit ${secretsDir}
      if [ ! -s ${secretsDir}/llm-key ]; then
        echo "NOTE: ${secretsDir}/llm-key is absent -- LLM triage will be skipped"
      fi
    '';
  };

  systemd.services.nixaudit = {
    description = "Nightly fleet audit (deterministic checks, then LLM triage)";
    after = [ "network-online.target" "nixaudit-secrets.service" ];
    requires = [ "nixaudit-secrets.service" ];
    wants = [ "network-online.target" ];
    # The timer, not this unit, decides when. WantedBy is deliberately absent: a
    # service that runs at every boot would make the report reflect whatever the
    # machine happened to do last, not last night.
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${pkgs.python3}/bin/python3 ${./audit.py}";
      User = "nixaudit";
      Group = "nixaudit";
      StateDirectory = "nixaudit";
      StateDirectoryMode = "0750";
      WorkingDirectory = "/var/lib/nixaudit";
      ReadWritePaths = "/var/lib/node-exporter-textfile";

      # Endpoints are addresses, not names: the egress rule below allows exact
      # destinations, and a name that resolves somewhere else would either break
      # the run or quietly widen the allowlist.
      Environment = [
        "LOKI_URL=http://${nixmonitoring}:3100"
        "PROM_URL=http://${nixmonitoring}:9090"
        # The base URL only: the model id is discovered from /v1/models at run
        # time, because this gateway serves one model and its name changes when
        # the operator swaps it.
        "LLM_BASE_URL=http://${llmHost}:8123/v1"
        "LLM_KEY_FILE=${secretsDir}/llm-key"
      ];

      CapabilityBoundingSet = "";
      AmbientCapabilities = "";
      NoNewPrivileges = true;
      PrivateDevices = true;
      PrivateTmp = true;
      ProtectClock = true;
      ProtectControlGroups = true;
      ProtectHome = true;
      ProtectHostname = true;
      ProtectKernelLogs = true;
      ProtectKernelModules = true;
      ProtectKernelTunables = true;
      ProtectSystem = "strict";
      RestrictAddressFamilies = [ "AF_INET" ];
      RestrictNamespaces = true;
      RestrictRealtime = true;
      RestrictSUIDSGID = true;
      SystemCallArchitectures = "native";
      LockPersonality = true;
      MemoryMax = "384M";
      TasksMax = 64;
      TimeoutStartSec = "25m";
    };
  };

  systemd.timers.nixaudit = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "02:00";
      # A jitter keeps nine nightly jobs from becoming a nightly traffic spike,
      # and Persistent catches up after downtime without turning a missed night
      # into a silent one.
      RandomizedDelaySec = "15m";
      Persistent = true;
    };
  };

  # Confinement, and the reason this is its own container.
  #
  # The auditor's prompt contains text an attacker controls -- User-Agent
  # strings, usernames, requested paths, filenames, all of it lands in journald
  # and therefore in the prompt. Nothing in this design lets that text run
  # anything; this rule closes the one path that still matters, which is the
  # process being talked into sending its inputs somewhere else.
  #
  # Everything below applies to the audit uids only -- 930 (the one-shot auditor
  # configured here) and 931/932 (the deep agent and its postman, configured in
  # deep.nix). The administrator (root) is unaffected, so nix-shell,
  # nixos-rebuild and debugging still work; confining the admin would be theatre
  # with a support burden.
  #
  # All three live in one table on purpose. The policy is one sentence -- each
  # uid may reach the endpoints its own job needs and nothing else -- and three
  # uids split across three tables is how a mistake becomes invisible. Read it
  # as a matrix: the columns are destinations, the rows are uids, and every cell
  # that is not listed below must be refused.
  #
  #                     Loki:3100  Prom:9090  bridge:9099  gateway:8123
  #   930 nixaudit          yes        yes        no          yes
  #   931 nixaudit-postman  yes        yes        yes         NO
  #   932 nixaudit-deep     NO         NO         NO          yes
  #
  # The two NO cells in the middle column of 932 are the design. The agent runs
  # models on attacker-written text; if it could reach Loki it could write the
  # logs being audited (auth_enabled is false on this LAN), and if it could
  # reach the bridge it could report its own conclusions to the room.
  networking.nftables = {
    enable = true;
    ruleset = ''
      table inet nixaudit_egress {
        chain output {
          type filter hook output priority filter; policy accept;

          # Established traffic for everyone else passes untouched.
          ct state established,related accept

          # The auditor: Loki, Prometheus, the inference endpoint. Nothing else,
          # and IPv4 only -- there is no legitimate IPv6 destination for it.
          meta skuid ${toString auditUid} ip daddr ${nixmonitoring} tcp dport { 3100, 9090 } accept
          meta skuid ${toString auditUid} ip daddr ${llmHost} tcp dport 8123 accept

          # The postman (deep.nix): the log stores, plus the bridge to hand the
          # finished report to. Deliberately no 8123 -- a uid that reads
          # attacker-written log lines and holds the pager token must not be
          # able to reach a model, because that is the loop this whole file
          # exists to break.
          meta skuid ${toString postmanUid} ip daddr ${nixmonitoring} tcp dport { 3100, 9090, 9099 } accept

          # The agent (deep.nix): one destination, the inference endpoint. Not
          # the log stores it is reasoning about, not the room it reports to.
          meta skuid ${toString deepUid} ip daddr ${llmHost} tcp dport 8123 accept

          # Log before rejecting, not after: a reject terminates evaluation, so a
          # log rule behind it never fires. Worth knowing that this line is
          # decorative in practice: inside an unprivileged container the prefix
          # reaches neither the container's journal nor the hypervisor's dmesg
          # (nf_log_syslog is not loaded and a guest cannot load it), so it was
          # verified once by rule counters and never by a readable message.
          # The proof that actually gets watched is the nightly probe in
          # audit.py's check_egress_confinement and the nixaudit_egress_blocked
          # metric it exports -- see AuditorEgressOpen in nixmonitoring.
          #
          # That probe aims at 1.1.1.1. Keep it out of this allowlist: an entry
          # here would not fail the test loudly, it would flip it to "blocked is
          # false", which the rule then reports as healthy confinement forever.
          #
          # The set covers all three uids so a fourth added later cannot fall
          # through to the chain's `policy accept`. It cannot: an unlisted uid
          # matches nothing here and is accepted by policy -- which is why
          # adding a uid to deep.nix without adding a line above is the change
          # to be afraid of. AuditorDeepEgressOpen is the backstop: each uid
          # probes an endpoint it must not reach and reports what it found.
          meta skuid { ${toString auditUid}, ${toString postmanUid}, ${toString deepUid} } counter log prefix "nixaudit-egress-drop: "
          meta skuid { ${toString auditUid}, ${toString postmanUid}, ${toString deepUid} } counter reject
        }
      }
    '';
  };

  # Reports are the artifact; the container holds nothing that cannot be rebuilt.
  # 90 days matches Loki's retention so the two windows line up when someone asks
  # "what did the audit say that night".
  systemd.tmpfiles.settings."10-nixaudit-reports" = {
    "/var/lib/nixaudit/reports".d = {
      mode = "0750";
      user = "nixaudit";
      group = "nixaudit";
      age = "90d";
    };
  };
}
