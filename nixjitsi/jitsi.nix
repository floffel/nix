# NixOS Service Configuration for Jitsi Meet
{ config, pkgs, lib, ... }:

let
  # Both jitsi-meet and its dependency olm carry meta.knownVulnerabilities on
  # every channel we use, so this container cannot build without accepting them.
  # The advisory is the libolm deprecation (CVE-2024-45191/45192/45193):
  # side-channel issues in a crypto library that upstream disclaims as secure
  # and will not maintain. nixpkgs ships no newer jitsi-meet and no olm
  # replacement, so the only options are to accept it, stay on 26.05 forever,
  # or retire meet.minnecker.com. Accepted deliberately on 2026-12-26, because
  # the advisory states network exploitation is not known to be practical and
  # we do not rely on Jitsi's end-to-end-encrypted chat panel. Revisit if that
  # changes or if an olm replacement lands in nixpkgs.
  #
  # The entries are derived from the packages instead of spelled out, because
  # permittedInsecurePackages matches on the literal string "pname-version" and
  # a stale entry stops matching silently: 26.05 ships jitsi-meet 1.0.8792 and
  # 26.11 ships 1.0.9365, so the hardcoded name that let this container build
  # for months became a build failure the moment the channel moved -- which
  # looks like jitsi being broken rather than like a policy decision that has to
  # be re-made. Note jitsi-meet is flagged in its own right, not only via olm,
  # so accepting olm alone is not enough.
  acceptedInsecure = builtins.filter (x: x != null) (map
    (p: if p == null || p.pname == null || p.version == null then null
        else "${p.pname}-${p.version}")
    [ (pkgs.jitsi-meet or null) (pkgs.olm or null) ]);
in
{
  nixpkgs.config.permittedInsecurePackages = acceptedInsecure;

  # The logrotate-checkconf.service runs as root without capabilities and fails
  # inside this unprivileged LXC: its `su nginx nginx` switch cannot traverse
  # the 750 nginx-owned log directory, producing a false "Permission denied".
  # The actual logrotate.service (which does the rotation) keeps working.
  systemd.services.logrotate-checkconf.enable = false;

  # A reverse proxy sits in front of this container, so nginx here sees little
  # direct traffic. The NixOS nginx module registers a logrotate block under the
  # `nginx` key (weekly, rotate 26); override the same key so we merge into one
  # block and cap retention to avoid unbounded growth: rotate daily, keep only
  # a few compressed archives, and trigger early rotation on size so the total
  # stays well under ~500 MB.
  services.logrotate.settings.nginx = {
    frequency = "daily";
    rotate = 3;
    maxsize = "100M";
  };

  services.jitsi-meet = {
    enable = true;
    hostName = "meet.minnecker.com";
    secureDomain.enable = true;
    secureDomain.authentication = "internal_hashed";

    # Enable Nginx on the local container to serve the web assets
    nginx.enable = true;
  };

  systemd.services.jitsi-admin-secret = {
    description = "Generate the Jitsi secure-domain admin password";
    wantedBy = [ "prosody.service" ];
    before = [ "prosody.service" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
    };
    path = [ pkgs.openssl pkgs.coreutils ];
    script = ''
      set -euo pipefail
      f=/var/lib/jitsi-meet/admin-password
      if [ ! -s "$f" ]; then
        (umask 027; openssl rand -hex 24 > "$f")
      fi
      chown root:jitsi-meet "$f"
      chmod 0640 "$f"
    '';
  };

  systemd.services.jitsi-admin-user = {
    description = "Provision the Jitsi secure-domain admin account";
    wantedBy = [ "multi-user.target" ];
    after = [ "prosody.service" "jitsi-admin-secret.service" ];
    requires = [ "jitsi-admin-secret.service" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      User = "prosody";
      Group = "prosody";
      SupplementaryGroups = [ "jitsi-meet" ];
      Restart = "on-failure";
      RestartSec = "5s";
    };
    script = ''
      set -euo pipefail
      ${config.services.prosody.package}/bin/prosodyctl register admin ${config.services.jitsi-meet.hostName} "$(cat /var/lib/jitsi-meet/admin-password)" || true
    '';
  };

  # Disable ACME and ForceSSL locally so traffic can be proxied over HTTP
  services.nginx.virtualHosts."meet.minnecker.com" = {
    enableACME = false;
    forceSSL = false;
    # The nixnginx front proxy (10.20.20.14 on the service LAN) already
    # terminates TLS and forwards X-Forwarded-For. Rewrite $remote_addr to the
    # real client IP here so Prosody/Jicofo and the Jitsi web app see it
    # directly instead of the proxy address.
    extraConfig = ''
      set_real_ip_from 10.20.20.14;
      set_real_ip_from fd01::14;
      real_ip_header X-Forwarded-For;
      real_ip_recursive on;
    '';
  };

  services.jitsi-videobridge = {
    enable = true;
    nat = {
      localAddress = "10.20.20.22";
      publicAddress = "meet.minnecker.com";
    };
  };
}
