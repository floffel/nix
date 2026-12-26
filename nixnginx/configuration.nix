# NixOS Server Configuration for the Nginx Reverse Proxy Container (nixnginx)
{ config, options, pkgs, lib, ... }:

let
  # nixos-26.11 restructured the CrowdSec module: the config.yaml body moved
  # under services.crowdsec.settings.config, localConfig was removed outright,
  # acquisitions became settings.acquisitions, and stage rules became
  # settings.scenarios / settings.profiles. The layout is probed from the option
  # set instead of the channel version so this container can roll its channel
  # back. `settings` is a submodule, so only getSubOptions reveals the
  # difference -- `options...settings ? config` is false on both channels.
  #
  # Same probe as nixmail/nixmail.nix; keep the two in sync.
  crowdsecTyped =
    let t = options.services.crowdsec.settings.type;
    in (t ? getSubOptions) && (t.getSubOptions [ ]) ? config;

  # Machine credentials for the local LAPI. The option name differs per layout
  # (settings.lapi.credentialsFile vs api.client.credentials_path), the path is
  # the same file that already holds the registered machine on disk.
  lapiCredentialsFile = "/var/lib/crowdsec/local-api-credentials";

  # nginx access/error logs from journald. Everything else about this host
  # (LAPI, bouncer, hub) is configured once above.
  nginxAcquisition = {
    source = "journalctl";
    journalctl_filter = [ "_SYSTEMD_UNIT=nginx.service" ];
    labels = { type = "nginx"; };
  };

  # The hub's http-probing scenario bans after 10 distinct 404/403/400 paths
  # within 10 s, for the default 4 h, and its `blackhole: 5m` re-bans
  # immediately on any further hit. That is far too twitchy for a shared NAT
  # egress: a CLI or sync client that retries a handful of missing raw files
  # (this is what actually fired) took the whole household offline. Hub scenarios
  # cannot be edited in place — cscli re-creates the symlinks on every start —
  # so this is a local replacement with a much higher threshold and no
  # blackhole, the hub copy is stopped from banning further below, and the
  # sentence itself is set by the remediation profiles below.
  localScenarios = [
    {
      type = "leaky";
      name = "local/http-probing-relaxed";
      description = "Site scanning/probing from a single ip, relaxed for shared NAT egress";
      filter = "evt.Meta.service == 'http' && evt.Meta.http_status in ['404', '403', '400'] && evt.Parsed.static_ressource == 'false'";
      groupby = "evt.Meta.source_ip + '/' + evt.Parsed.target_fqdn";
      distinct = "evt.Meta.http_path";
      # 400 distinct paths, not the hub's 10 and not the 25 this had first.
      # Measured from the access log: a single `forgejo-cli` run enumerates the
      # optional PR-template paths of a repository
      # (raw/{docs,.github,.gitea}%2F{pull_request_template,PULL_REQUEST_TEMPLATE}.{yml,yaml,md}),
      # which is ~50 distinct 404s in a few seconds, and a `git push` with
      # broken credentials adds another ~40. That is ordinary tooling, and it
      # banned the household.
      #
      # 100 was still too low: a logged-in browse session of one repository's
      # pull-request list fired 101 distinct 404s on 2026-11-20 (Forgejo answers
      # an anonymous request for a private issue with a 404, and the links on
      # that page are exactly such requests), which banned the operator's own
      # dynamic NAT address for 30 m. 400 keeps a wide margin over ordinary
      # tooling and browsing; a real scanner walks thousands of paths.
      capacity = 400;
      leakspeed = "10s";
      # No `duration` here: a scenario-level duration is ignored, the sentence
      # comes from the remediation profiles below.
      reprocess = true;
      labels = {
        remediation = true;
        service = "http";
        behavior = "http:scan";
        label = "HTTP Probing (relaxed)";
        confidence = 1;
        spoofable = 0;
        classification = [ "attack.T1595" ];
      };
    }
    {
      type = "leaky";
      name = "local/http-crawl-relaxed";
      description = "Aggressive crawl on non static resources, relaxed for shared NAT egress";
      filter = "evt.Meta.log_type in ['http_access-log', 'http_error-log'] && evt.Parsed.static_ressource == 'false' && evt.Parsed.verb in ['GET', 'HEAD']";
      groupby = "evt.Meta.source_ip + '/' + evt.Meta.target_fqdn";
      distinct = "evt.Parsed.file_name";
      # 600 distinct files instead of the hub's 40. The hub copy banned the
      # operator on 2026-11-20 with 46 events from ordinary browsing, and its
      # `blackhole: 1m` re-banned on every further request. With a 1 s leak the
      # bucket only fills if a client holds several requests per second for
      # minutes, which is what scraping looks like; a person clicking around or
      # a sync client does not get there.
      capacity = 600;
      leakspeed = "1s";
      # No `duration` here either — see the remediation profiles below.
      reprocess = true;
      labels = {
        remediation = true;
        service = "http";
        behavior = "http:crawl";
        label = "Aggressive Crawl (relaxed)";
        confidence = 1;
        spoofable = 0;
        classification = [ "attack.T1595" ];
      };
    }
    {
      # Credential brute force. Nothing here caught the December flood.
      #
      # open-webui answers a bad login with 400, and no installed auth scenario
      # matches 400: crowdsecurity/http-generic-bf and the LePresidente ones key
      # off 401/403. So 18,114 failed logins against one host produced exactly
      # zero alerts and zero bans, which is the answer to "why did the firewall
      # not block it". The hardening in nginx.nix then made those routes answer
      # 403 at the edge, so a repeat of the same attack now presents as a flood
      # of POSTs answered 403 -- which is what this filter matches.
      #
      # 60 failures against a leak of one per 30 s. The measured attack ran at
      # 0.2 requests/s, so it fills the bucket in about six minutes; the
      # household's worst realistic case is a person mistyping a password or one
      # git client with stale credentials, which is single digits and leaks away
      # inside half an hour. Deliberately biased high, per the operator's
      # instruction that a false ban of the shared NAT egress is worse than a
      # slower ban of an attacker.
      #
      # Grouped per host as well as per address, so a client that misbehaves
      # against one vhost cannot spend this budget against another.
      type = "leaky";
      name = "local/http-auth-bf-relaxed";
      description = "Credential brute force against login endpoints, relaxed for shared NAT egress";
      filter = "evt.Meta.service == 'http' && evt.Parsed.verb == 'POST' && evt.Meta.http_status in ['400', '401', '403']";
      groupby = "evt.Meta.source_ip + '/' + evt.Parsed.target_fqdn";
      capacity = 60;
      leakspeed = "30s";
      # No `duration`: the sentence comes from the remediation profiles below.
      reprocess = true;
      labels = {
        remediation = true;
        service = "http";
        behavior = "http:brute-force";
        label = "HTTP Auth Brute Force (relaxed)";
        confidence = 2;
        spoofable = 0;
        classification = [ "credentialAccess.T1110" ];
      };
    }
    {
      # The missing volume scenario.
      #
      # The December flood was 5,144 POSTs to a single path, answered 422. It
      # matched nothing, for three separate reasons: local/http-probing-relaxed
      # counts DISTINCT paths, so one path repeated forever is one event;
      # local/http-crawl-relaxed is GET/HEAD-only and counts distinct file names;
      # and no capacity-shaped scenario was installed at all. An attacker could
      # repeat one failing request indefinitely without ever producing a
      # distinct key.
      #
      # This is the one that counts events instead of variety, so `distinct` is
      # deliberately absent. 429 is in the list on purpose: the hub's
      # nginx-req-limit-exceeded is stopped from banning further down (its
      # throttle is already the mitigation), and without this an unlimited 429
      # flood would again be invisible.
      #
      # 500 failures against a leak of one per minute. The worst legitimate
      # bursts actually measured on this box are ~101 distinct 404s from one
      # logged-in browse session of a private repository's PR list and ~90 from a
      # forgejo-cli run, so 500 keeps roughly a five-fold margin over ordinary
      # tooling, which is the bias the operator asked for. The attack was
      # 5,144, and fills this at its own measured rate in under an hour.
      type = "leaky";
      name = "local/http-error-repeat";
      description = "Sustained volume of failing requests from one ip, relaxed for shared NAT egress";
      filter = "evt.Meta.service == 'http' && evt.Meta.http_status in ['400', '401', '403', '404', '422', '429'] && evt.Parsed.static_ressource == 'false'";
      groupby = "evt.Meta.source_ip + '/' + evt.Parsed.target_fqdn";
      capacity = 500;
      leakspeed = "1m";
      reprocess = true;
      labels = {
        remediation = true;
        service = "http";
        behavior = "http:scan";
        label = "Repeated Request Failures (relaxed)";
        confidence = 1;
        spoofable = 0;
        classification = [ "attack.T1595" ];
      };
    }
  ];

  # How long a ban lasts. Supplying this list replaces the upstream module's
  # default — which is exactly the two catch-all profiles re-declared at the
  # bottom — so forgetting them silently turns remediation off for every
  # scenario except the ones named above. Profiles are tried in order and
  # `on_success = "break"` stops at the first match, so the specific ones have
  # to be listed before the catch-alls.
  #
  # 4 h fits an attack and not a rate-shaped false positive from the operator's
  # own dynamic NAT address: the same forgejo-cli/git noise that fired the
  # probing scenarios took cloud, matrix, git, idm, wiki and vaultwarden
  # offline for a quarter of the working day. Volume-shaped scenarios therefore
  # get a short cool-down (the offender comes straight back if it is real), and
  # everything that indicates an actual attack keeps 4 h.
  remediationProfiles = [
    {
      # "this IP made a lot of similar requests" —CLIs, sync clients and
      # crawlers trip these as much as scanners do.
      name = "local_probing_remediation";
      filters = [
        "Alert.Remediation == true && Alert.GetScope() == 'Ip' && Alert.Scenario in ['local/http-probing-relaxed', 'local/http-crawl-relaxed', 'crowdsecurity/http-probing', 'crowdsecurity/nginx-req-limit-exceeded', 'crowdsecurity/http-crawl-non_statics']"
      ];
      decisions = [ { type = "ban"; duration = "10m"; } ];
      on_success = "break";
    }
    {
      # Authentication floods. Kept longer than the probing noise because it is
      # a real signal, but not 4 h: five 401 answers inside ~50 s is also what
      # a git client with stale credentials does, and that is the most likely
      # way for the operator to lock himself out.
      name = "local_auth_bf_remediation";
      filters = [
        "Alert.Remediation == true && Alert.GetScope() == 'Ip' && Alert.Scenario in ['local/http-auth-bf-relaxed', 'crowdsecurity/http-generic-bf', 'LePresidente/http-generic-401-bf', 'LePresidente/http-generic-403-bf']"
      ];
      decisions = [ { type = "ban"; duration = "1h"; } ];
      on_success = "break";
    }
    {
      # Volume-shaped failure floods. The signal is real -- 500 failing requests
      # from one address is not a person -- but the shape is the same one that
      # took the household offline in November, so the sentence stays short
      # enough that a misjudgement is a hiccup and not a lost working session.
      # 30 m also means an attacker who rotates gets re-banned on every address.
      name = "local_error_repeat_remediation";
      filters = [
        "Alert.Remediation == true && Alert.GetScope() == 'Ip' && Alert.Scenario in ['local/http-error-repeat']"
      ];
      decisions = [ { type = "ban"; duration = "30m"; } ];
      on_success = "break";
    }
    # Re-declared upstream defaults: everything else that asks for remediation.
    {
      name = "default_ip_remediation";
      filters = [ "Alert.Remediation == true && Alert.GetScope() == 'Ip'" ];
      decisions = [ { type = "ban"; duration = "4h"; } ];
      on_success = "break";
    }
    {
      name = "default_range_remediation";
      filters = [ "Alert.Remediation == true && Alert.GetScope() == 'Range'" ];
      decisions = [ { type = "ban"; duration = "4h"; } ];
      on_success = "break";
    }
  ];

in


{
  imports = [
    ../common-lxc.nix
    ../hosts.nix
    ./nginx.nix
  ];

  # GnuPG for the Roundcube Enigma plugin; rspamc for markasjunk learning.
  # ipset is operational tooling: the firewall bouncer implements its bans as
  # ipset entries, and without the CLI there is no way to check whether a
  # decision actually reached the kernel (`ipset list crowdsec-blacklists-0`).
  environment.systemPackages = [ pkgs.gnupg pkgs.rspamd pkgs.ipset ];

  # Enigma PGP support in Roundcube.
  systemd.tmpfiles.rules = [
    "d /var/lib/roundcube/enigma 0700 nginx nginx -"
    "d /var/lib/crowdsec/state 0750 crowdsec crowdsec - -"
    "L+ /var/lib/crowdsec/state/GeoLite2-City.mmdb - - - - ${pkgs.dbip-city-lite}/share/dbip/dbip-city-lite.mmdb"
    "L+ /var/lib/crowdsec/state/GeoLite2-ASN.mmdb - - - - ${pkgs.dbip-asn-lite}/share/dbip/dbip-asn-lite.mmdb"
  ];
  systemd.services.phpfpm-roundcube.path = [ pkgs.gnupg ];

  # Fail2ban — brute-force and scan protection in front of all public vhosts.
  # CrowdSec: parses nginx access/error logs from journald and blocks the
  # offending source IP at the firewall. It replaces the former fail2ban
  # jails and uses the community scenarios for scanners, probes and HTTP
  # abuse; decisions are shared with every bouncer.
  # recursiveUpdate, not `//`: both layout branches below contribute keys under
  # `settings`, and a shallow merge would drop whichever side came first.
  services.crowdsec = lib.recursiveUpdate {
    enable = true;
    # proxmox-lxc.nix forces networking.hostName to "" when manageHostName is
    # false, so the module's hostname default would register an unnamed LAPI
    # machine (and produce credentials without a login). Pin the name.
    name = "nixnginx";
    autoUpdateService = true;
    hub.collections = [ "crowdsecurity/nginx" ];
    # The collection install does not enable the base parsers; without these the
    # journald lines never reach nginx-logs and every line is unparsed.
    hub.parsers = [
      "crowdsecurity/syslog-logs"
      "crowdsecurity/dateparse-enrich"
      "crowdsecurity/whitelists"
    ];
  } (if crowdsecTyped then {
    # nixos-26.11. settings.config is the config.yaml body and is a *freeform*
    # submodule, so it accepts any attribute at all: a wrong key evaluates
    # cleanly and only fails when `crowdsec -t` runs in ExecStartPre, i.e. after
    # the switch. Two traps, both paid for on nixmail: `general` is not a key in
    # config.yaml (it was the old option's name for the body), and machine
    # credentials belong to api.client, not api.server.
    #
    # Validate a change here with `crowdsec -c <merged config> -t` on the
    # container before rebuilding it. This is the fleet's only LAPI, so a bad
    # config here does not just disable blocking here, it takes the decision
    # source away from mail's bouncer too.
    settings.config = {
      # The NixOS module requires a credentials path when the local LAPI is
      # enabled; cscli writes the machine credentials here.
      api.client.credentials_path = lapiCredentialsFile;
      api.server = {
        enable = true;
        # The local agent/bouncer resolve this wildcard address to loopback; the
        # firewall below restricts external access to the bouncer hosts.
        listen_uri = "0.0.0.0:8080";
      };
      # Expose CrowdSec's Prometheus endpoint on the service LAN for scraping.
      prometheus.listen_addr = "10.20.20.14";
      # nixos-26.11 moved the state directory from /var/lib/crowdsec/state to
      # /var/lib/crowdsec/data. On this container that move is the one thing
      # that must not happen quietly: state/ holds the central LAPI database
      # every other host reports to — `cscli bouncers list` shows
      # nixmail-bouncer and forgejo-bouncer registered here, so an empty
      # replacement database would silently un-ban everything and leave those
      # agents authenticating against nothing — the alert history behind the
      # Grafana security dashboard, and the GeoIP databases the tmpfiles rules
      # above install. db_path/hub_dir/index_path/console_path are option
      # defaults interpolated from data_dir, so pinning this one follows.
      #
      # What deliberately did NOT come across: 26.05 wrote
      # `online_client.pull.{blocklists,community} = true` and `sharing = true`
      # into config.yaml, and 26.11 does not. That is inert here — CAPI was
      # never registered on this host (`cscli capi status` reports it as
      # unconfigured and there is no online_api_credentials.yaml), so those
      # flags only described willingness to talk to a Central API that does not
      # exist. If CAPI is ever registered, the equivalent settings are
      # services.crowdsec.settings.capi plus api.server.online_client.
      config_paths.data_dir = "/var/lib/crowdsec/state";
    };
    settings.acquisitions = [ nginxAcquisition ];
    settings.scenarios = localScenarios;
    settings.profiles = remediationProfiles;
  } else {
    # nixos-26.05 layout, kept so the channel can be rolled back. Identical
    # content, taken from the same let bindings, under the old option names.
    settings.general.api.server = {
      enable = true;
      # The local agent/bouncer resolve this wildcard address to loopback; the
      # firewall below restricts external access to the bouncer hosts.
      listen_uri = "0.0.0.0:8080";
    };
    settings.lapi.credentialsFile = lapiCredentialsFile;
    # Expose CrowdSec's Prometheus endpoint on the service LAN for scraping.
    settings.general.prometheus.listen_addr = "10.20.20.14";
    localConfig.acquisitions = [ nginxAcquisition ];
    localConfig.scenarios = localScenarios;
    localConfig.profiles = remediationProfiles;
  });

  # Never ban the Proxmox host's own public addresses. They are static Hetzner
  # addresses and every DNAT/hairpin connection to a container arrives from one
  # of them, so banning them would take down the whole host.
  #
  # The operator's own addresses are deliberately NOT listed here: the
  # household gets a dynamic IPv4 and a renumbered IPv6 prefix, so an address
  # allowlist would rot silently and give false confidence. False positives are
  # instead handled structurally — the nginx edge limit was loosened (it was
  # the actual trigger, see nginx.nix), and the two scenarios that fire on
  # ordinary traffic got higher thresholds or lost their ban below.
  #
  # This stage file deliberately lives under environment.etc and NOT under
  # services.crowdsec.localConfig: the upstream module installs localConfig
  # stage files as tmpfiles.d `L+` entries whose names embed the derivation
  # hash, and tmpfiles never prunes them. Editing such a stage file therefore
  # leaves an orphan that re-declares the same parser name, and CrowdSec then
  # ignores one of the two at random ("multiple parsers named
  # local/whitelist-hosts"), silently reverting the change while the freshly
  # generated file still looks correct. A fixed name is replaced in place.
  environment.etc."crowdsec/parsers/s02-enrich/99-local-whitelist-hosts.yaml".source =
    (pkgs.formats.yaml { }).generate "local-whitelist-hosts.yaml" {
      name = "local/whitelist-hosts";
      description = "Whitelist the Proxmox host public addresses";
      whitelist = {
        reason = "proxmox host public ip";
        cidr = [
          # DNAT/hairpin source for every container on this host.
          "178.63.124.242/32"
          "195.201.13.200/32"
        ];
      };
    };


  # Stop the hub copies of these three scenarios from banning. They are the
  # ones that fire on legitimate heavy clients:
  #   * nginx-req-limit-exceeded — nginx answered 429 on its own; the throttle
  #     IS the mitigation, a firewall ban on top only hits the household.
  #   * http-probing — replaced by local/http-probing-relaxed above.
  #   * http-crawl-non_statics — replaced by local/http-crawl-relaxed above,
  #     and its `blackhole: 1m` re-bans on the next request after the cool-down,
  #     which is how one browse session turns into a rolling ban.
  # Filtering happens in the bouncer, so the alerts are still recorded and stay
  # visible in `cscli alerts list` and Grafana; only the ban is dropped. Every
  # other scenario (sensitive files, path traversal, CVE probing, brute force,
  # bad user agents) keeps banning at the hub defaults.

  services.crowdsec-firewall-bouncer.settings.scenarios_not_containing = [
    "crowdsecurity/http-probing"
    "crowdsecurity/nginx-req-limit-exceeded"
    "crowdsecurity/http-crawl-non_statics"
  ];

  # Upstream sets no restart trigger that covers the generated CrowdSec config,
  # so `nixos-rebuild switch` rewrites /etc/crowdsec but leaves the running
  # agent on the old ruleset — the change looks deployed but is inert.
  systemd.services.crowdsec.restartTriggers = [
    (pkgs.writeText "crowdsec-settings" (builtins.toJSON config.services.crowdsec.settings))
    (pkgs.writeText "crowdsec-hub" (builtins.toJSON config.services.crowdsec.hub))
    config.environment.etc."crowdsec/parsers/s02-enrich/99-local-whitelist-hosts.yaml".source
    config.systemd.services.crowdsec-stage-prune.script
  ]
  # `localConfig` only exists on 26.05 and naming it at all aborts evaluation on
  # 26.11, so the extra trigger has to be contributed through lib.optionals
  # rather than listed. On 26.11 that content lives inside settings.config,
  # settings.scenarios and settings.profiles, and the first trigger above
  # already serialises all of them.
  ++ lib.optionals (!crowdsecTyped) [
    (pkgs.writeText "crowdsec-local-config" (builtins.toJSON config.services.crowdsec.localConfig))
  ];
  systemd.services.crowdsec-firewall-bouncer.restartTriggers = [
    (pkgs.writeText "crowdsec-bouncer-settings"
      (builtins.toJSON config.services.crowdsec-firewall-bouncer.settings))
  ];

  # Belt and braces for the tmpfiles problem above: drop stage symlinks that
  # point into the Nix store but are no longer declared by the active tmpfiles
  # rules, i.e. orphans from an earlier generation. Hub files are skipped
  # because they resolve under /var/lib/crowdsec/state/hub, and our own
  # environment.etc entry because it resolves under /etc/static.
  #
  # This has to be its own unit: the upstream module's extraConfig carries an
  # empty `ExecStartPre=`, which resets the list and silently discards anything
  # contributed through systemd.services.crowdsec.preStart.
  systemd.services.crowdsec-stage-prune = {
    description = "Prune orphan CrowdSec stage files";
    before = [ "crowdsec.service" ];
    after = [ "local-fs.target" ];
    wantedBy = [ "multi-user.target" ];
    serviceConfig.Type = "oneshot";
    path = [ pkgs.coreutils pkgs.gnugrep ];
    script = ''
      for link in /etc/crowdsec/parsers/*/* /etc/crowdsec/scenarios/* \
                  /etc/crowdsec/postoverflows/*/*; do
        [ -L "$link" ] || continue
        target="$(readlink "$link" || true)"
        case "$target" in /nix/store/*) ;; *) continue ;; esac
        grep -qF "$target" /etc/tmpfiles.d/*.conf 2>/dev/null && continue
        echo "pruning orphan CrowdSec stage file $link -> $target"
        rm -f "$link"
      done
    '';
  };
  # Pull the prune in on every CrowdSec start, not only at boot. Wants rather
  # than Requires, so a pruning failure can never keep the security agent down.
  systemd.services.crowdsec.wants = [ "crowdsec-stage-prune.service" ];
  services.crowdsec-firewall-bouncer = {
    enable = true;
    # Registers the bouncer against the local CrowdSec LAPI and manages the
    # iptables/ipset rules (networking.nftables is disabled in this repo).
    registerBouncer.enable = true;
  };

  # NixOS 26.05's crowdsec module runs its two stateful units as DynamicUser
  # while sharing /var/lib/crowdsec; the second unit then cannot write the
  # first unit's machine credentials. Run both as the static crowdsec user.
  systemd.services.crowdsec.serviceConfig.DynamicUser = lib.mkForce false;
  systemd.services.crowdsec.serviceConfig.PrivateUsers = lib.mkForce false;
  systemd.services.crowdsec-firewall-bouncer-register.serviceConfig.DynamicUser =
    lib.mkForce false;
  systemd.services.crowdsec-firewall-bouncer-register.serviceConfig.PrivateUsers =
    lib.mkForce false;
  systemd.services.crowdsec-firewall-bouncer-register.serviceConfig.User =
    lib.mkForce "crowdsec";
  systemd.services.crowdsec-firewall-bouncer-register.serviceConfig.Group =
    lib.mkForce "crowdsec";
  # The module's bouncer registration calls the raw cscli binary, which
  # defaults to /etc/crowdsec/config.yaml; expose the generated config there.
  #
  # Per channel, inside one declaration: on 26.05 the module never wrote that
  # file so it is generated here from settings.general, while on 26.11 the
  # module owns the path (a tmpfiles symlink to the packaged default, with
  # settings.config merged from config.yaml.local) and pointing this entry at
  # the same packaged default keeps the two writers in agreement instead of
  # racing over one path. See nixmail/nixmail.nix for why the choice cannot be
  # expressed with mkIf/optionalAttrs.
  environment.etc."crowdsec/config.yaml".source =
    if crowdsecTyped then
      "${config.services.crowdsec.package}/share/crowdsec/config/config.yaml"
    else
      (pkgs.formats.yaml { }).generate "crowdsec.yaml"
        config.services.crowdsec.settings.general;

  # Export active CrowdSec decisions (IP, reason/scenario, origin and
  # remaining duration) for the Grafana security dashboard.
  systemd.services.crowdsec-decisions-exporter = {
    description = "Export active CrowdSec decisions to Prometheus textfile";
    serviceConfig.Type = "oneshot";
    path = [ pkgs.crowdsec pkgs.python3 pkgs.coreutils ];
    script = ''
      set -euo pipefail
      OUT=/var/lib/node-exporter-textfile/crowdsec.prom
      TMP=$(mktemp /var/lib/node-exporter-textfile/.crowdsec-prom.XXXXXX)
      trap 'rm -f "$TMP"' EXIT
      ${pkgs.crowdsec}/bin/cscli -c /etc/crowdsec/config.yaml decisions list -o json 2>/dev/null \
        | ${pkgs.python3}/bin/python3 ${../nixmonitoring/crowdsec-decisions.py} > "$TMP" || true
      if [ -s "$TMP" ]; then
        chmod 0644 "$TMP"
        mv -f "$TMP" "$OUT"
      fi
    '';
  };
  systemd.timers.crowdsec-decisions-exporter = {
    description = "Periodically export CrowdSec decisions";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "*:0/1";
      Unit = "crowdsec-decisions-exporter.service";
    };
  };

  # Networking
  networking = {
    hostName = "nixnginx";

    # Static IP Configuration matching the nixnginx server setup
    useDHCP = false;

    # Firewall; the CrowdSec firewall bouncer inserts its own INPUT chain.
    firewall = {
      enable = true;
      # Public HTTP(S) only. Scrape and LAPI access is source-restricted below.
      allowedTCPPorts = [ 80 443 ];
      allowedUDPPorts = [ 3478 5349 ];
      allowedUDPPortRanges = [{ from = 49152; to = 65535; } { from = 40000; to = 41000; }];
      extraCommands = ''
        iptables -A nixos-fw -p tcp -s 10.20.20.11 --dport 8080 -j nixos-fw-accept
        iptables -A nixos-fw -p tcp -s 10.20.20.12 --dport 8080 -j nixos-fw-accept
        iptables -A nixos-fw -p tcp -s 10.20.20.13 --dport 8080 -j nixos-fw-accept
        ip6tables -A nixos-fw -p tcp -s fd01::11 --dport 8080 -j nixos-fw-accept
        ip6tables -A nixos-fw -p tcp -s fd01::12 --dport 8080 -j nixos-fw-accept
        ip6tables -A nixos-fw -p tcp -s fd01::13 --dport 8080 -j nixos-fw-accept
        iptables -A nixos-fw -p tcp -s 10.20.20.23 --dport 6060 -j nixos-fw-accept
        ip6tables -A nixos-fw -p tcp -s fd01::23 --dport 6060 -j nixos-fw-accept
        iptables -A nixos-fw -p tcp -s 10.20.20.23 --dport 9100 -j nixos-fw-accept
        ip6tables -A nixos-fw -p tcp -s fd01::23 --dport 9100 -j nixos-fw-accept
      '';
    };

    # Pin the public service hostnames to the local nginx reverse proxy.
    #
    # Hairpin NAT on the Proxmox host routes cross-container traffic destined
    # for the public IP back to nixnginx — but it CANNOT handle the
    # self-referential case where nixnginx itself curls a *.minnecker.com URL
    # (e.g. Nextcloud's user_oidc discovery fetch against idm.minnecker.com).
    # The kernel drops the DNAT'd loopback packet (src=10.20.20.14
    # dst=10.20.20.14) before it reaches the nat POSTROUTING hook, so no SNAT
    # rule can rescue it. Resolving the public hostnames to nixnginx's own
    # address locally avoids the round trip entirely: the kernel connects
    # directly to its own nginx listener on :443, still going through the full
    # TLS + vhost + proxy_pass chain (same certs, same upstreams). Only this
    # container is affected; other containers keep using hairpin.
    extraHosts = ''
      10.20.20.14 idm.minnecker.com
      fd01::14 idm.minnecker.com
      10.20.20.14 cloud.minnecker.com
      fd01::14 cloud.minnecker.com
      10.20.20.14 git.minnecker.com
      fd01::14 git.minnecker.com
      10.20.20.14 monitoring.minnecker.com
      fd01::14 monitoring.minnecker.com
      10.20.20.14 matrix.minnecker.com
      fd01::14 matrix.minnecker.com
      10.20.20.14 ai.minnecker.com
      fd01::14 ai.minnecker.com
      10.20.20.14 kie.minnecker.com
      fd01::14 kie.minnecker.com
      10.20.20.14 mail.minnecker.com
      fd01::14 mail.minnecker.com
      10.20.20.14 vault.minnecker.com
      fd01::14 vault.minnecker.com
      10.20.20.14 wiki.minnecker.com
      fd01::14 wiki.minnecker.com
      10.20.20.14 meet.minnecker.com
      fd01::14 meet.minnecker.com
      10.20.20.14 livekit.minnecker.com
      fd01::14 livekit.minnecker.com
      10.20.20.14 www.minnecker.com minnecker.com
      fd01::14 www.minnecker.com minnecker.com
    '';
  };
}
