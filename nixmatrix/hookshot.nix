# NixOS Service Configuration for matrix-hookshot
#
# What this is for: one internal HTTP endpoint that turns a POST into a Matrix
# message, so that Alertmanager, the Proxmox backup watchdog and any cron job
# can page without going through mail.  Mail was the previous answer and is on
# the same box as the thing that pages (nixmail), which is exactly how the
# 2026-11-26 outage stayed silent; ntfy.sh was the stopgap after that, and it
# worked but put every alert body on a third-party server for 12 h.  Hookshot is
# an appservice of our own Synapse, so the content stays here and the room is a
# normal Matrix room with history.
#
# Shape of a page: sender POSTs {"text": "..."} to
# http://10.20.20.19:9000/webhook/<hookId>.  The last segment is *not* the
# hook's name: hookshot keys generic hooks on a random UUID called the hookId,
# which it keeps in its own room account data and describes in its source as a
# bearer secret.  Anyone who has it can post into the room, so it lives in
# /var/lib/secrets/hookshot/alerts-hookid and in Alertmanager's env file --
# never in this repo, and never in the world-readable Nix store.
#
# The hook itself is room state (type
# uk.half-shot.matrix-hookshot.generic.hook, state key "alerts"), created by
# scratch/matrix-alerts-setup.sh -- not by this file, because it needs a room ID
# that only exists at runtime.  That script is idempotent and is the way to
# rebuild the hook after a room is recreated.
#
# Two decisions worth knowing:
#   * the webhook listener binds the service LAN address, never 0.0.0.0.  The
#     container has no firewall of its own and the Proxmox host has no input
#     firewall, so "internal" has to be a bind address, not an assumption;
#   * hookshot sends webhook messages as m.notice by default, and Matrix's
#     default push rules do NOT notify for m.notice.  A pager whose messages
#     never produce a notification is worse than no pager, so the hook's
#     transformation function sets msgtype m.text and an explicit
#     m.mentions of the alerting user.  That needs allowJsTransformationFunctions,
#     which is documented as risky for *untrusted* scripts: the only script here
#     is the one scratch/matrix-alerts-setup.sh writes, and the only actors able
#     to change it are the bot and the members of a private room.
{ config, pkgs, lib, ... }:

let
  domain = "minnecker.com";
  # The person paged.  Localpart comes from Kanidm's spn via MAS's
  # localpartTemplate (nixmatrix/mas.nix), so florian@minnecker.com -> florian.
  alertUser = "@florian:${domain}";
  matrixIp = "10.20.20.19"; # nixmatrix, see hosts.nix

  appservicePort = 9993;
  webhookPort = 9000;
  metricsPort = 9001;

  # Single-container secret: the repo convention is
  # /var/lib/secrets/<name> with no mount entry (README, "Mounting Secrets via
  # Proxmox Host").  It lives inside the guest, so the nightly vzdump stream
  # covers it.
  secretsDir = "/var/lib/secrets/hookshot";
  regPath = "${secretsDir}/registration.yaml";
in
{
  # ------------------------------------------------------------------ secrets --
  # Synapse and hookshot must be handed byte-identical tokens, so this is one
  # generated file read by both, not two copies of the same secret.  It is
  # generated once and never rewritten: a regenerated token would silently
  # disconnect the appservice, and Synapse caches registrations at startup.
  systemd.services.hookshot-secrets = {
    description = "Provision the matrix-hookshot appservice registration";
    wantedBy = [ "multi-user.target" ];
    # Before Synapse, because a homeserver that loads a missing or mismatched
    # registration does not fail loudly -- it just never talks to the bridge.
    before = [ "matrix-synapse.service" "matrix-hookshot.service" ];
    path = [ pkgs.openssl pkgs.coreutils ];
    script = ''
      d=${secretsDir}
      if [ ! -s "$d/registration.yaml" ]; then
        echo "Generating $d/registration.yaml"
        install -d -m 0750 -o root -g matrix-synapse "$d"
        as_token=$(openssl rand -hex 32)
        hs_token=$(openssl rand -hex 32)
        umask 077
        cat > "$d/registration.yaml.tmp" <<EOF
id: matrix-hookshot
as_token: $as_token
hs_token: $hs_token
url: "http://127.0.0.1:${toString appservicePort}"
sender_localpart: hookshot
rate_limited: false
namespaces:
  aliases:
    # Exactly the one alias the pager room gets, not a wildcard: an empty
    # namespace made createRoom fail with M_EXCLUSIVE ("This application
    # service has not reserved this kind of alias"), and reserving #alerts_.*
    # would let the bridge claim names it has no business claiming.
    - regex: '#alerts:minnecker\.com'
      exclusive: true
  rooms: []
  users:
    - regex: "@hookshot:${domain}"
      exclusive: true
    - regex: "@_webhooks_.*:${domain}"
      exclusive: true
EOF
        mv "$d/registration.yaml.tmp" "$d/registration.yaml"
      fi
      # root:matrix-synapse 0640: Synapse reads it as its own group, and the
      # hookshot service is in that group too (SupplementaryGroups below).
      chown root:matrix-synapse "$d" "$d/registration.yaml"
      chmod 0750 "$d"
      chmod 0640 "$d/registration.yaml"
    '';
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
    };
  };

  users.groups.matrix-hookshot = { };
  users.users.matrix-hookshot = {
    isSystemUser = true;
    group = "matrix-hookshot";
    home = "/var/lib/matrix-hookshot";
    description = "matrix-hookshot appservice user";
  };

  services.matrix-synapse.settings.app_service_config_files = [ regPath ];

  services.matrix-hookshot = {
    enable = true;
    registrationFile = regPath;

    settings = {
      bridge = {
        domain = domain;
        url = "http://localhost:8008";
        port = appservicePort;
        bindAddress = "127.0.0.1";
      };

      logging = {
        level = "info";
      };

      # Binding a listener to the metrics port is not the same as serving
      # metrics: bindResource only runs when metrics.enabled is set, so the
      # port sits open and answers 404 for every path.  A scrape of an open port
      # that 404s is reported by Prometheus as a failed scrape, which looks like
      # "hookshot is unhealthy" rather than "metrics were never turned on" --
      # and it took reading the source to tell the two apart.
      metrics = {
        enabled = true;
      };

      # Encrypts tokens the bridge stores; generated by the module's preStart
      # into the state directory, so it survives restarts and is backed up with
      # the container.
      passFile = "/var/lib/matrix-hookshot/passkey.pem";

      listeners = [
        {
          # The pager endpoint.  Service LAN only, see the header.
          port = webhookPort;
          bindAddress = matrixIp;
          resources = [ "webhooks" ];
        }
        {
          port = metricsPort;
          # Bound to the LAN address, not loopback, so nixmonitoring can scrape
          # it: a pager nobody monitors is how the ntfy path spent four months
          # having never delivered a message.  PrometheusTargetDown then covers
          # hookshot dying without any new rule.
          bindAddress = matrixIp;
          resources = [ "metrics" ];
        }
      ];

      generic = {
        enabled = true;
        urlPrefix = "http://${matrixIp}:${toString webhookPort}/webhook/";
        # Must stay in sync with the registration namespace above.
        userIdPrefix = "_webhooks_";
        allowJsTransformationFunctions = true;
        # Raw payloads in the room would bury the message; the bridge already
        # sends the text it wants read.
        includeHookBody = false;
        # Answer as soon as it is accepted: a pager must not block on Synapse.
        waitForComplete = false;
        enableHttpGet = false;
      };
    };
  };

  # The module ships neither a user nor any sandboxing, so it would run as root
  # with the whole filesystem writable.
  systemd.services.matrix-hookshot = {
    after = [ "hookshot-secrets.service" ];
    requires = [ "hookshot-secrets.service" ];
    serviceConfig = {
      User = "matrix-hookshot";
      Group = "matrix-hookshot";
      # to read /var/lib/secrets/hookshot/registration.yaml
      SupplementaryGroups = [ "matrix-synapse" ];
      StateDirectory = "matrix-hookshot";
      StateDirectoryMode = "0700";
      WorkingDirectory = "/var/lib/matrix-hookshot";

      CapabilityBoundingSet = "";
      AmbientCapabilities = "";
      LockPersonality = true;
      MemoryDenyWriteExecute = false; # Node compiles; denying W^X breaks it
      NoNewPrivileges = true;
      PrivateTmp = true;
      PrivateDevices = true;
      ProtectClock = true;
      ProtectControlGroups = true;
      ProtectHome = true;
      ProtectHostname = true;
      ProtectKernelLogs = true;
      ProtectKernelModules = true;
      ProtectKernelTunables = true;
      ProtectProc = "invisible";
      ProcSubset = "pid";
      ProtectSystem = "strict";
      RemoveIPC = true;
      RestrictAddressFamilies = [ "AF_INET" "AF_INET6" ];
      RestrictNamespaces = true;
      RestrictRealtime = true;
      RestrictSUIDSGID = true;
      SystemCallArchitectures = "native";
      LimitNOFILE = 16384;
      Restart = "always";
      RestartSec = "5s";
    };
  };
}
