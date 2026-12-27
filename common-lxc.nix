# Common settings for Proxmox LXC containers
{ config, options, pkgs, lib, modulesPath, ... }:

let
  # What "self-healing" means for a unit here, kept in one place: come back
  # forever (no start-rate limit) at a pace that neither spins a core nor buries
  # the cause in log noise. Both halves are required -- a rate limit is
  # meaningless for a unit that never restarts, and Restart= is meaningless once
  # the rate limit has parked the unit in state=failed.
  #
  # mkForce per option: several modules ship their own values (the postgres
  # module sets StartLimitIntervalSec=605, open-webui ships Restart=no) and a
  # plain assignment can lose to them.
  selfHeal = {
    unitConfig.StartLimitIntervalSec = lib.mkForce 0;
    serviceConfig = {
      Restart = lib.mkForce "always";
      RestartSec = lib.mkForce "5s";
    };
  };
in
{
  imports = [
    (modulesPath + "/virtualisation/proxmox-lxc.nix")
  ];

  # Proxmox LXC Container specific settings
  boot.isContainer = true;
  
  proxmoxLXC = {
    # Set to true to manage networking manually within each configuration.nix
    # When false, systemd-networkd is enabled to accept network configuration from Proxmox.
    manageNetwork = false;
    privileged = false;
  };

  nixpkgs.overlays = [
    (final: prev: {
      php84 =
        if prev.lib.versionOlder prev.php84.version "8.4.28"
        then
          prev.php84.buildEnv
            {
              phpAttrsOverrides = (_: {
                version = "8.4.28";
                src = prev.fetchurl {
                  url = "https://www.php.net/distributions/php-8.4.28.tar.bz2";
                  hash = "sha256-sjqhvlt0YprWJP0BNlwOTfbYh4RzmD8zc0lDPvNJwfc=";
                };
              });
              extensions = { enabled, ... }:
                map
                  (ext:
                    if ext.extensionName == "filter"
                    then
                      ext.overrideAttrs
                        (_: {
                          postConfigure = ''
                            substituteInPlace \
                              tests/oom_filter_input.phpt \
                              tests/oom_filter_input_array.phpt \
                              tests/oom_filter_default_encoded.phpt \
                              --replace-fail "'-n'," "'-n', '-d', 'extension=$PWD/modules/filter.so',"
                          '';
                        })
                    else ext
                  )
                  enabled;
            }
        else prev.php84;
      php = final.php84;
    })
  ];

  # Disable sandboxing inside the container since LXC profiles usually restrict the system calls Nix sandbox uses
  nix.settings.sandbox = false;

  # Garbage-collect old generations weekly to keep the container rootfs from growing.
  # Deletes store paths not reachable from any current generation older than 7 days.
  nix.gc = {
    automatic = true;
    dates = "weekly";
    options = "--delete-older-than 7d";
  };

  # Suppress systemd units that are incompatible with LXC containers to avoid boot and rebuild failures
  systemd.suppressedSystemUnits = [
    "dev-mqueue.mount"
    "sys-kernel-debug.mount"
    "sys-fs-fuse-connections.mount"
  ];

  # Let Proxmox host handle fstrim
  services.fstrim.enable = false; # Let Proxmox host handle fstrim

  # Limit systemd journal log sizes to prevent disk exhaustion in LXC
  #
  # The option moved: nixos-26.05 has services.journald.extraConfig and
  # nixos-26.11 removed it in favour of the structured settings (verified by
  # evaluating options.services.journald.?settings against both branches).
  # Because every container carries its own nix channel, the fleet can be
  # migrated one guest at a time, so this file has to build on both. Testing
  # `options` rather than lib.version keeps it correct on either channel and
  # removes itself once the whole fleet is on 26.11 -- defining the missing
  # option at all is an evaluation error, so this cannot be a plain mkIf.
  services.journald =
    if options.services.journald ? settings
    then { settings.Journal.SystemMaxUse = "500M"; }
    else { extraConfig = "SystemMaxUse=500M"; };

  # 1. Enable Prometheus Node Exporter globally for system metrics scraping
  services.prometheus.exporters.node = {
    enable = true;
    enabledCollectors = [ "systemd" "textfile" ]; # systemd: service status; textfile: custom metrics (e.g. wireguard)
    # Bind on "[::]" so Prometheus (which scrapes by short name, resolving
    # IPv6 first) reaches the exporter. "[::]" dual-stacks on Linux
    # (net.ipv6.bindv6only=0), covering both IPv4 and IPv6. The module
    # concatenates listenAddress:port, so "[::]" yields "[::]:9100".
    listenAddress = "[::]";
    # Textfile collector reads *.prom files from this directory. Services
    # that produce custom metrics (wireguard peer stats, etc.) write here.
    extraFlags = [ "--collector.textfile.directory=/var/lib/node-exporter-textfile" ];
  };

  # Ensure the textfile directory exists and is writable by node-exporter
  # (runs as the "node-exporter" user). Services writing metrics should drop
  # files here; node-exporter picks them up on the next scrape.
  systemd.tmpfiles.settings."10-node-exporter-textfile" = {
    "/var/lib/node-exporter-textfile".d = {
      # 2775 rather than 0755 so an unprivileged service can publish metrics:
      # with setgid, files created here inherit the node-exporter group, which is
      # what keeps the exporter able to read them while the writer stays
      # non-root. Writers opt in by joining the group (see nixaudit/audit.nix);
      # nothing else is a member, so this widens access to no one.
      mode = "2775";
      user = "node-exporter";
      group = "node-exporter";
    };
  };

  # 2. Enable Grafana Alloy globally to aggregate and forward journal logs to Loki
  services.alloy = {
    enable = true;
    configPath = pkgs.writeText "config.alloy" ''
      loki.write "local_loki" {
        endpoint {
          url = "http://nixmonitoring:3100/loki/api/v1/push"
        }
      }

      loki.relabel "journal" {
        // Do NOT put forward_to here — this component only defines relabel
        // rules. The journal source applies them via relabel_rules below.
        // Alloy drops __journal_* internal labels BEFORE forwarding to
        // forward_to receivers, so relabeling must happen at the source
        // level via relabel_rules, not in the pipeline.
        forward_to = []
        rule {
          source_labels = ["__journal__systemd_unit"]
          target_label  = "systemd_unit"
        }
        rule {
          source_labels = ["__journal__hostname"]
          target_label  = "host"
        }
      }

      loki.source.journal "read" {
        forward_to    = [loki.write.local_loki.receiver]
        relabel_rules = loki.relabel.journal.rules
        labels        = { job = "systemd-journal" }
      }
    '';
  };

  # Allow Grafana Alloy to read systemd-journal logs
  users.users.alloy = {
    isSystemUser = true;
    group = "alloy";
    extraGroups = [ "systemd-journal" ];
  };
  users.groups.alloy = {};

  # Disable OpenSSH daemon (management is done via Proxmox pct enter)
  services.openssh.enable = false;

  # Disable QEMU Guest Agent since this runs as an LXC container, not a VM
  services.qemuGuest.enable = false;

  # Set your time zone.
  time.timeZone = "Europe/Berlin";

  # Select internationalisation properties.
  i18n.defaultLocale = "en_US.UTF-8";
  console = {
    font = "Lat2-Terminus16";
    keyMap = "us";
  };

  # System-wide packages common to all containers
  environment.systemPackages = with pkgs; [
    vim
    git
    rsync
    htop
    tmux
    dnsutils # provides dig, nslookup, host
    tcpdump
    netcat
    inetutils   # provides telnet and other classic inet tools
  ];

  # A service must come back on its own once the reason it died is gone.
  # On 2026-11-26 the Proxmox ZFS pool that all container rootfs live on ran
  # out of space: postgres PANIC'd while writing pg_control, and after two
  # immediate restart attempts systemd hit its default start limit and left
  # the unit in "failed" for five hours -- even though the pool had free space
  # again long before that. StartLimitIntervalSec=0 switches the rate limit
  # off, so a unit retries every RestartSec until it succeeds and a transient
  # ENOSPC/OOM/dependency blip costs seconds instead of an outage that needs a
  # human awake.
  #
  # The trade-off is deliberate: a unit that fails hard now retries forever
  # instead of settling into state=failed, so "it gave up" is no longer a
  # signal. CriticalServiceNotRunning in
  # nixmonitoring/prometheus-alerts.yml pages on the observable half of that
  # (a critical unit that is not active), and the cause of a loop is nearly
  # always paged by the rule for whatever broke underneath it.
  #
  # mkForce is required per unit: the postgres module ships
  # StartLimitIntervalSec=605, exactly the five-minute window that turned the
  # full pool into a stuck unit, and a plain assignment would lose to it.
  systemd.services.postgresql = lib.mkIf config.services.postgresql.enable {
    unitConfig.StartLimitIntervalSec = lib.mkForce 0;
    serviceConfig.RestartSec = lib.mkDefault "15s";
  };

  # Same reasoning for the rest of the always-on fleet. Each override is gated
  # on the module that owns the unit, because naming a service here would
  # otherwise materialise a phantom unit on containers that do not run it.
  # These four also restart fast enough by default that an unlimited retry
  # loop stays cheap; only postgres needs its RestartSec raised.
  systemd.services.forgejo = lib.mkIf config.services.forgejo.enable {
    unitConfig.StartLimitIntervalSec = lib.mkForce 0;
  };
  # dovecot: the start limit alone was not enough. It ships Restart=on-failure,
  # which does not restart a clean exit, so it is on the full self-heal set now.
  systemd.services.dovecot = lib.mkIf config.services.dovecot2.enable selfHeal;
  systemd.services.postfix = lib.mkIf config.services.postfix.enable {
    unitConfig.StartLimitIntervalSec = lib.mkForce 0;
  };
  systemd.services.nginx = lib.mkIf config.services.nginx.enable {
    unitConfig.StartLimitIntervalSec = lib.mkForce 0;
  };
  # kanidmd was the unit this file most nearly missed: the start limit was
  # lifted here, but the module ships Restart=no, so a crash or a clean exit
  # still left the identity provider down with unlimited retries that could
  # never fire. Every other service's login depends on it.
  #
  # The unit is called kanidm.service on nixos-26.11 and kanidmd.service on
  # 26.05. Naming the wrong one is not a silent no-op: an override here
  # declares the unit, so it manufactures a phantom service that has no
  # ExecStart -- verified on nixidm, where the kanidmd override left the real
  # kanidm.service on Restart=no and added an empty kanidmd.service alongside
  # it. 26.11 is the target channel for this container, so the new name is used
  # and the old one is dropped rather than kept "for compatibility".
  systemd.services.kanidm = lib.mkIf config.services.kanidm.server.enable selfHeal;

  # Open WebUI was the always-on service this list missed, and it paid for the
  # miss: the module ships Restart=no, so when uvicorn aborted inside glibc
  # ("malloc(): mismatching next->prev_size", SIGABRT) while chewing on a flood
  # of POST /api/v1/channels/webhooks/... on 2026-12-22, the unit went to
  # state=failed and stayed there until a human noticed on 2026-12-25.
  #
  # StartLimitIntervalSec alone would not have fixed this: a start rate limit
  # only matters for a unit that restarts at all, so here both halves are
  # needed and both have to be mkForce'd past the module's own values.
  # RestartSec goes from the module's 100 ms to 5 s because this is a
  # Python/uvicorn process that loads embedding models on boot; a 100 ms retry
  # loop would spin a core and bury the crash in log noise instead of coming
  # back at a readable pace.
  #
  # The paging half of the same gap is closed in
  # nixmonitoring/prometheus-alerts.yml (CriticalServiceNotRunning), which did
  # not list this unit either -- that is why three days of downtime produced
  # no page.
  systemd.services.open-webui = lib.mkIf config.services.open-webui.enable selfHeal;

  # The rest of the units that were still running with Restart=no, found by
  # auditing every active unit on every container on 2026-12-26 instead of
  # waiting for the next one to fall over. Gated on the module that owns each
  # unit, so none of them materialises a phantom unit elsewhere.
  #
  # crowdsec-firewall-bouncer is the one worth reading twice: it is the only
  # enforcement point this fleet has (there is no nginx bouncer here, and the
  # firewall bouncer deliberately ignores the twitchy hub scenarios), so a crash
  # turns blocking off silently -- LAPI keeps issuing bans, the dashboards keep
  # counting them, and nothing is actually dropped. Same for the three redis
  # instances, whose absence takes Nextcloud, Paperless and rspamd with them.
  #
  # The `or false` on each gate is load-bearing: services.redis.servers is an
  # attrset of submodules, so reading .nextcloud.enable on a container that
  # declares no such server is an "attribute missing" evaluation error rather
  # than false -- which took out every container on the first attempt.
  #
  # jitsi-videobridge gates both Jitsi units: jicofo has no option of its own to
  # gate on, and both units exist only on the container that enables the bridge.
  systemd.services.wiki-js = lib.mkIf config.services.wiki-js.enable selfHeal;
  systemd.services.jicofo = lib.mkIf config.services.jitsi-videobridge.enable selfHeal;
  systemd.services.jitsi-videobridge2 =
    lib.mkIf config.services.jitsi-videobridge.enable selfHeal;
  systemd.services.redis-nextcloud =
    lib.mkIf (config.services.redis.servers.nextcloud.enable or false) selfHeal;
  systemd.services.redis-rspamd =
    lib.mkIf (config.services.redis.servers.rspamd.enable or false) selfHeal;
  # Gated on the redis server rather than on services.paperless.*: on this
  # fleet the paperless broker is declared as a redis server instance by the
  # paperless module, and gating on the instance is what actually names the
  # unit. The first attempt gated on services.paperless.server.enable, which
  # evaluated false here, so redis-paperless silently kept Restart=no.
  systemd.services.redis-paperless =
    lib.mkIf (config.services.redis.servers.paperless.enable or false) selfHeal;
  systemd.services.crowdsec-firewall-bouncer =
    lib.mkIf config.services.crowdsec-firewall-bouncer.enable selfHeal;

  # Second pass, 2026-12-26. The audit above only looked for Restart=no and
  # missed the larger group: Restart=on-failure. That setting does not restart a
  # service that exits with status 0, which is precisely how forgejo sat dead
  # for twelve hours (see the CriticalServiceNotRunning rule), so on-failure is
  # nearly as bad as no for the failure this fleet actually experiences. The
  # corrected audit also caught kanidmd still on Restart=no -- the single unit
  # every other service's login depends on.
  #
  # Each gate is the module that owns the unit, so nothing materialises a
  # phantom unit on a container that does not run it.
  #
  # Deliberately NOT included: dbus-broker, systemd-networkd, systemd-oomd and
  # nix-daemon. Those are supervisor-managed or restart-on-failure by design,
  # and forcing always on a unit that reports clean exit when it means "I have
  # nothing to do" produces a hot restart loop.
  systemd.services.unbound = lib.mkIf (config.services.unbound.enable or false) selfHeal;
  systemd.services.matrix-synapse =
    lib.mkIf (config.services.matrix-synapse.enable or false) selfHeal;
  systemd.services.matrix-authentication-service =
    # Gated on synapse, not on matrix-authentication-service: the MAS module has
    # no .enable at that path, so the gate evaluated false and the override did
    # nothing. The two units only ever coexist on nixmatrix.
    lib.mkIf (config.services.matrix-synapse.enable or false) selfHeal;
  systemd.services.coturn = lib.mkIf (config.services.coturn.enable or false) selfHeal;
  systemd.services.grafana = lib.mkIf (config.services.grafana.enable or false) selfHeal;
  systemd.services.influxdb2 =
    lib.mkIf (config.services.influxdb2.enable or false) selfHeal;
  systemd.services.jupyter = lib.mkIf (config.services.jupyter.enable or false) selfHeal;
  systemd.services.prosody = lib.mkIf (config.services.prosody.enable or false) selfHeal;
  # All four paperless units: the consumer, beat and celery workers are as much
  # an outage as the web UI when they stop -- documents just stop being indexed,
  # with nothing answering at the edge to notice.
  #
  # Gated on the paperless redis instance rather than on services.paperless
  # .server.enable, for the same reason redis-paperless is: on this fleet that
  # option evaluates false even though paperless is running, so gating on it
  # silently did nothing (verified: all four units stayed on Restart=no after
  # the first attempt).
  systemd.services.paperless-web =
    lib.mkIf (config.services.redis.servers.paperless.enable or false) selfHeal;
  systemd.services.paperless-consumer =
    lib.mkIf (config.services.redis.servers.paperless.enable or false) selfHeal;
  systemd.services.paperless-scheduler =
    lib.mkIf (config.services.redis.servers.paperless.enable or false) selfHeal;
  systemd.services.paperless-task-queue =
    lib.mkIf (config.services.redis.servers.paperless.enable or false) selfHeal;

  # CrowdSec's hub updater cannot apply what it downloaded. The module runs
  # crowdsec-update-hub.service as a dynamic user and chains
  # ExecStartPost=systemctl reload crowdsec.service, and reloading a *different*
  # unit over D-Bus is not something an unprivileged dynamic uid may do: the
  # download succeeds and the unit still exits status=4/NOPERMISSION, so the
  # hub index refreshed but the agent kept running the old patterns, and the
  # unit landed in state=failed once a day.
  #
  # Two layers had to be peeled back to get here, both by reading the failure
  # after deploying rather than by guessing:
  #   * the "+" prefix runs that one ExecStartPost as root regardless of
  #     User=/DynamicUser=, which fixes the D-Bus permission error without
  #     de-sandboxing the download. Running the whole unit as root is wrong:
  #     the module's seccomp deny-list (~@privileged ~@resources ...) then
  #     kills cscli with SIGSYS ("code=killed, status=31/SYS").
  #   * with privileges, the reload still failed -- "Job type reload is not
  #     applicable for unit crowdsec.service", because the module gives
  #     crowdsec.service no ExecReload (CanReload=no). The step the module
  #     chains is therefore unimplementable on NixOS as written, which is why
  #     the hub index downloaded but the unit reported failure every day.
  #
  # A restart is what actually applies an updated hub. It runs daily at 00:01,
  # the agent comes back in well under a second, and decisions live in the
  # LAPI/database rather than in the agent's memory, so nothing is lost.
  #
  # Gated on the module, so it lands on the two hosts that run CrowdSec
  # (nixnginx, nixmail) and never on nixwireguard -- CT 100 stays out of the
  # blocking strategy entirely.
  systemd.services.crowdsec-update-hub = lib.mkIf config.services.crowdsec.enable {
    serviceConfig.ExecStartPost = lib.mkForce [ "+systemctl restart crowdsec.service" ];
  };

  system.stateVersion = "26.05";
}
