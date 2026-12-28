# The deep half of the nightly audit: an agent that chooses its own questions.
#
# Why this file is separate from audit.nix although it runs in the same
# container: the one-shot auditor is a program that asks a model one question.
# This one hands a model a toolbox. That difference is the whole security
# question, so the walls around it are separate too -- three users instead of
# one, and a different network allowlist for each.
#
# Read nixaudit/lab.py first. This file only contains the walls.
#
#   uid  mode     user               egress allowed          runs a model
#   930  audit    nixaudit           Loki, Prom, gateway     one-shot
#   931  fetch    nixaudit-postman   Loki, Prom, gateway*    never
#   931  deliver  nixaudit-postman   bridge                  never
#   932  audit    nixaudit-deep      gateway only            agent loop
#
#  * reachable as an address to *probe*, never to use: no key for it exists in
#    this uid, and the rule allowing it does not exist either. See audit.nix.
#
# No uid here can do two dangerous things at once. The invariant that makes an
# LLM safe to run on attacker-written log lines is:
#
#   the thing that talks to the model can reach nothing else, and the thing that
#   holds the credentials never talks to the model.
#
# The agent gets the inference key and nothing else: no Loki (its push API is
# unauthenticated on this LAN, so reaching it would let an injected run write
# the evidence we are looking for), no Prometheus, no pager, no shell. The
# postman holds the pager token and reads Loki, but runs no model, so there is
# nothing inside it for a log line to address.
{ config, pkgs, lib, ... }:

let
  # Fixed uids because audit.nix's egress rules match on them. An allocator
  # bump would silently move a wall, and a firewall rule that depends on a uid
  # that can move is not a firewall rule.
  postmanUid = 931;
  deepUid = 932;
  nixmonitoring = "10.20.20.23";  # Loki 3100, Prometheus 9090, matrix-bridge 9099
  llmHost = "192.168.1.196";      # the OpenAI-compatible backend
  labDir = "/var/lib/nixaudit-lab";
  secretsDir = "/var/lib/secrets/nixaudit-lab";
  textfile = "/var/lib/node-exporter-textfile";
in
{
  users.groups.nixaudit-lab = { };

  # The two primary groups. Declared explicitly because isSystemUser does not
  # invent them, and nixpkgs refuses to eval a user whose primary group is
  # undefined -- which the firewall pre-flight in the deploy caught before
  # anything on this container was touched.
  users.groups.nixaudit-postman = { };
  users.groups.nixaudit-deep = { };

  # The postman: fetch, and deliver. It is the only uid here that can touch both
  # the log store and the alerts room, which is exactly why it never runs a
  # model -- there is no conversation in this user for an injected line to join.
  users.users.nixaudit-postman = {
    isSystemUser = true;
    uid = postmanUid;
    group = "nixaudit-postman";
    extraGroups = [ "nixaudit-lab" "node-exporter" ];
    home = labDir;
    description = "Nightly audit corpus fetcher and report deliverer";
  };

  # The agent: the only uid in the fleet that acts on model output (as tool
  # calls). It gets a read-only view of a copy of yesterday's logs.
  users.users.nixaudit-deep = {
    isSystemUser = true;
    uid = deepUid;
    group = "nixaudit-deep";
    extraGroups = [ "nixaudit-lab" "node-exporter" ];
    home = labDir;
    description = "Nightly deep audit agent";
  };

  # Ownership is the filesystem half of the split, and it is load-bearing:
  #
  #   corpus/   written by postman, read by deep     -> postman:nixaudit-lab 2770
  #   reports/  written by deep,   read by postman   -> deep:nixaudit-lab    2770
  #
  # So the agent cannot delete the artifact it is about to have delivered, and
  # the deliverer cannot rewrite what the agent concluded. The setgid bit keeps
  # the group across file replacement, and 0770 on the parent keeps the other
  # container users out of both.
  systemd.tmpfiles.settings."10-nixaudit-lab" = {
    "/var/lib/nixaudit-lab".d = {
      mode = "2770";
      user = "root";
      group = "nixaudit-lab";
    };
    "/var/lib/nixaudit-lab/corpus".d = {
      mode = "2770";
      user = "nixaudit-postman";
      group = "nixaudit-lab";
    };
    # 90 days, matching Loki's retention, so "what did the agent see that night"
    # stays answerable for exactly as long as the logs it read exist.
    "/var/lib/nixaudit-lab/reports".d = {
      mode = "2770";
      user = "nixaudit-deep";
      group = "nixaudit-lab";
      age = "90d";
    };
  };

  # One directory, two files, and neither user can read the other's. That is the
  # point: the agent's only credential is the inference key, the deliverer's
  # only credential is the pager token. A shared 0640 file would give the uid
  # that runs models a path to the pager.
  #
  # Both are copies of secrets that live elsewhere, created once by hand:
  #   install -d -m 0750 -o root -g nixaudit-lab <secretsDir>
  #   install -m 0600 -o nixaudit-deep    -g nixaudit-deep    /dev/null llm-key
  #     # same token as nixaudit:/var/lib/secrets/nixaudit/llm-key
  #   install -m 0600 -o nixaudit-postman -g nixaudit-postman /dev/null pager-token
  #     # same PAGER_TOKEN as nixmonitoring:/var/lib/secrets/matrix-bridge/webhook.env
  systemd.services.nixaudit-lab-secrets = {
    description = "Create the deep-audit secrets directory";
    wantedBy = [ "multi-user.target" ];
    before = [ "nixaudit-deep.service" "nixaudit-deep-deliver.service" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
    };
    script = ''
      install -d -m 0750 -o root -g nixaudit-lab ${secretsDir}
      for name in llm-key pager-token; do
        if [ ! -s ${secretsDir}/$name ]; then
          echo "NOTE: ${secretsDir}/$name is absent -- see the comment above"
        fi
      done
    '';
  };

  # ---------------------------------------------------------------- 1. fetch
  systemd.services.nixaudit-deep-fetch = {
    description = "Deep audit: collect the corpus the agent may see";
    after = [ "network-online.target" "nixaudit-lab-secrets.service" ];
    requires = [ "nixaudit-lab-secrets.service" ];
    wants = [ "network-online.target" ];
    # The chain is explicit rather than three timers: fetch, then only on
    # success the agent, then only on success delivery. A night where the corpus
    # could not be collected must not produce a confident report about a day
    # nobody fetched, and a night with no report must not deliver anything.
    unitConfig.OnSuccess = [ "nixaudit-deep.service" ];
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${pkgs.python3}/bin/python3 ${./lab.py} fetch";
      User = "nixaudit-postman";
      Group = "nixaudit-postman";
      WorkingDirectory = labDir;
      ReadWritePaths = [ "${labDir}/corpus" textfile ];

      # Endpoints are addresses, not names: the egress rule allows exact
      # destinations, and a name resolving elsewhere would either break the run
      # or quietly widen an allowlist.
      Environment = [
        "LOKI_URL=http://${nixmonitoring}:3100"
        "PROM_URL=http://${nixmonitoring}:9090"
        # The gateway address is passed to this uid so its egress probe has
        # something to aim at. Nothing here can use it: no key file exists in
        # this uid and no nftables rule allows it.
        "LLM_BASE_URL=http://${llmHost}:8123/v1"
        "TEXTFILE_FETCH=${textfile}/deep-fetch.prom"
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
      # A day of matching logs is held in memory before it is written, and the
      # corpus budget is 60 MB of text; Python objects are bigger than their
      # bytes, and this is the one unit that holds all four sources at once.
      MemoryMax = "512M";
      TasksMax = 64;
      TimeoutStartSec = "12m";
    };
  };

  # ---------------------------------------------------------------- 2. audit
  systemd.services.nixaudit-deep = {
    description = "Deep audit: agent loop over the corpus (tools, and one network destination)";
    after = [ "nixaudit-deep-fetch.service" ];
    # `after` only, no `requires`: OnSuccess above decides whether this runs, and
    # a requires would also run it after a fetch that produced nothing.
    unitConfig.OnSuccess = [ "nixaudit-deep-deliver.service" ];
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${pkgs.python3}/bin/python3 ${./lab.py} audit";
      User = "nixaudit-deep";
      Group = "nixaudit-deep";
      WorkingDirectory = labDir;
      # ProtectSystem=strict already makes everything else read-only, so the
      # corpus needs no extra mount. This list is what is *writable*: two paths,
      # neither of which is a credential or a log store.
      ReadWritePaths = [ "${labDir}/reports" textfile ];

      Environment = [
        # Set, but refused by the firewall. They exist so the probe in lab.py
        # can report *which* endpoint leaked, and so a future rule that wrongly
        # allows one shows up as a passing probe instead of a silent hole.
        "LOKI_URL=http://${nixmonitoring}:3100"
        "PROM_URL=http://${nixmonitoring}:9090"
        "LLM_BASE_URL=http://${llmHost}:8123/v1"
        "LLM_KEY_FILE=${secretsDir}/llm-key"
        "TEXTFILE=${textfile}/deep.prom"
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
      # The agent's own budget is 660s plus a 150s reserve for the final call.
      # The unit timeout sits just above it, so a wedged model call is what gets
      # killed rather than the whole night.
      TimeoutStartSec = "15m";
    };
  };

  # -------------------------------------------------------------- 3. deliver
  systemd.services.nixaudit-deep-deliver = {
    description = "Deep audit: post tonight's report to the alerts room (amber)";
    after = [ "nixaudit-deep.service" ];
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${pkgs.python3}/bin/python3 ${./lab.py} deliver";
      User = "nixaudit-postman";
      Group = "nixaudit-postman";
      WorkingDirectory = labDir;
      ReadWritePaths = [ textfile ];

      Environment = [
        # The bridge lives on nixmonitoring, next to the synapse it talks to.
        "BRIDGE_URL=http://${nixmonitoring}:9099"
        "PAGER_TOKEN_FILE=${secretsDir}/pager-token"
        "TEXTFILE_DELIVER=${textfile}/deep-deliver.prom"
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
      MemoryMax = "64M";
      TasksMax = 32;
      TimeoutStartSec = "2m";
    };
  };

  systemd.timers.nixaudit-deep = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      # Which unit the timer actually starts. Without this, systemd defaults to
      # the matching name -- nixaudit-deep.service, the agent -- and the chain
      # runs backwards from the middle: the agent audits whatever corpus happens
      # to be on disk, forever, while fetch never wakes up. Nothing would fail,
      # a report would appear every night, and it would be yesterday's
      # conclusions about the day before. `systemctl list-timers` is what shows
      # this, which is why it is in the verification list below.
      Unit = "nixaudit-deep-fetch.service";
      # After the one-shot auditor (02:00+15m) and the digest (02:45+10m): the
      # agent reads the same logs and should not compete with either, and its
      # report should reach the room after the digest, not before it.
      OnCalendar = "03:15";
      RandomizedDelaySec = "20m";
      Persistent = true;
    };
  };

  # The wall itself is in audit.nix: table inet nixaudit_egress, per-uid rules
  # for 930/931/932. One table so the whole policy can be read in one place --
  # and read it does have to be, because a rule that allows uid 931 what it was
  # meant to allow uid 932 is the failure this design cannot survive.
}
