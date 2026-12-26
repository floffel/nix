# NixOS Service Configuration for Open WebUI
{ config, pkgs, lib, ... }:

let
  # Read-only mail tool server provided by nixmail (nixmail/mail-api.py).
  # Access control is enforced by the bridge: it only accepts connections
  # from this container's address and uses the forwarded
  # X-OpenWebUI-User-Email header to select the mailbox. No shared secret
  # is needed, and the model can never choose another user's mailbox.
  mailToolServer = [
    {
      type = "openapi";
      url = "http://10.20.20.13:8081";
      path = "/openapi.json";
      auth_type = "session";
      key = "";
      config = {
        enable = true;
        # Empty access_grants means admin-only in Open WebUI 0.11; grant
        # read access to every signed-in user.
        access_grants = [
          {
            principal_type = "user";
            principal_id = "*";
            permission = "read";
          }
        ];
      };
    }
  ];
in
{
  # Allow unfree packages since NixOS marks Open WebUI's modified license as unfree
  nixpkgs.config.allowUnfree = true;

  services.open-webui = {
    enable = true;
    port = 8080;
    # NOTE: uvicorn turns this into an AF_INET6 socket with IPV6_V6ONLY set,
    # so despite hosts.nix advertising 10.20.20.24 as well, the service is
    # reachable over IPv6 only (10.20.20.24:8080 is connection-refused).
    # Consumers must use fd01::24 — see the openwebui upstream in
    # ../nixnginx/nginx.nix and nixmail/mail-api.py.
    host = "::";
    
    # Configure OAuth/OIDC against Kanidm SSO and link local LLM API
    environment = {
      WEBUI_URL = "https://ai.minnecker.com";
      OPENID_PROVIDER_URL = "https://idm.minnecker.com/oauth2/openid/open-webui/.well-known/openid-configuration";
      OPENID_REDIRECT_URI = "https://ai.minnecker.com/oauth/oidc/callback";
      OAUTH_CLIENT_ID = "open-webui";
      # open-webui is a public PKCE client (no basic secret, see
      # nixidm/kanidm.nix). Open WebUI only registers the OIDC provider when
      # OAUTH_CLIENT_SECRET *or* OAUTH_CODE_CHALLENGE_METHOD is set, so we
      # must set the latter to S256 — otherwise the provider is never
      # registered and the callback 500s.
      OAUTH_CODE_CHALLENGE_METHOD = "S256";
      OAUTH_PROVIDER_NAME = "Kanidm SSO";
      ENABLE_OAUTH_SIGNUP = "True";
      OAUTH_AUTO_REDIRECT = "True";
      # The module default is '*', and the app warns about it on every start
      # ("CORS_ALLOW_ORIGIN IS SET TO '*' - NOT RECOMMENDED FOR PRODUCTION
      # DEPLOYMENTS"). This instance is internet-facing and its session cookie
      # travels with credentialed cross-origin requests, so any page the family
      # visited could have called the API as them. Pin it to the app's own
      # origin (WEBUI_URL below).
      CORS_ALLOW_ORIGIN = "https://ai.minnecker.com";
      ENABLE_SIGNUP = "False"; # Disables open public registration for security hardening
      ENABLE_LOGIN_FORM = "False"; # Hide local username/password login — Kanidm SSO is the only auth path

      # Role mapping from the Kanidm `roles` claim (see nixidm/kanidm.nix
      # claimMaps.roles: open_webui_users -> "user", open_webui_admins /
      # idm_admins -> "admin"). OAUTH_ALLOWED_ROLES gates who may sign in;
      # OAUTH_ADMIN_ROLES grants the Open WebUI admin role. With these set,
      # the first-run "create admin account" prompt is bypassed because the
      # first SSO login auto-provisions the user from the claim rather than
      # from a local signup form.
      OAUTH_ROLES_CLAIM = "roles";
      OAUTH_ALLOWED_ROLES = "user,admin";
      OAUTH_ADMIN_ROLES = "admin";

      # Default connection settings for the local LLM server.
      #
      # The key is not a placeholder. The server (omlx on the LAN box, same
      # backend kie.minnecker.com proxies) enforces bearer auth, so "x" made
      # every completion fail: /v1/models returns
      # {"error":{"message":"Invalid API key","type":"authentication_error"}}
      # with "x" and the model list with the real key. Open WebUI surfaces that
      # upstream rejection as a 500 on POST /api/chat/completions, which is what
      # looked like "ai.minnecker.com is down" while the UI itself loaded fine.
      #
      # Single source of truth: this is the same literal that nixnginx/nginx.nix
      # injects as `Authorization: Bearer 1234` for the kie.minnecker.com proxy.
      # If the LLM key rotates, both places must change.
      OPENAI_API_BASE_URL = "http://192.168.1.196:8123/v1";
      OPENAI_API_KEY = "1234";
      ENABLE_OLLAMA_API = "False"; # Disable local Ollama since we use remote OpenAI API

      # OCR images embedded in PDFs. Without this, Open WebUI's default
      # PyPDFLoader only extracts the PDF text layer; scanned/image-only PDFs
      # yield no text and the document appears unparseable. The Nix package
      # ships rapidocr (with its models), so this works without an external
      # Tika/Docling service.
      PDF_EXTRACT_IMAGES = "True";

      # Declarative tool server list (also seeded into the DB by the
      # open-webui-tool-server oneshot for existing installations). The
      # "session" auth type sends the logged-in user's Open WebUI session
      # token; the mail bridge resolves it via /api/v1/auths/ and then
      # impersonates exactly that user's mailbox (read-only).
      TOOL_SERVER_CONNECTIONS = builtins.toJSON mailToolServer;
    };
  };

  # Load sensitive environment variables at runtime. Open WebUI is a public
  # PKCE client against Kanidm (see nixidm/kanidm.nix), so there is NO shared
  # OAuth2 basic secret to pull from a mount — the client id ("open-webui") is
  # all that's required, and it is set declaratively above. Likewise the LLM
  # endpoint (OPENAI_API_BASE_URL / OPENAI_API_KEY) is already declared in
  # `environment`, so this file is only needed for optional runtime overrides.
  # The open-webui-secrets oneshot below provisions it idempotently (empty,
  # correct ownership) so no manual step is required; the leading "-" makes
  # systemd tolerate a missing file as an extra safety net.
  systemd.services.open-webui.serviceConfig.EnvironmentFile = "-/var/lib/secrets/open-webui/env";

  # Provision the env file idempotently on every (re)start of open-webui,
  # mirroring the grafana-secrets / vaultwarden-secrets pattern. The file is
  # intentionally empty: all required config is declarative (OIDC client id,
  # LLM endpoint). It exists solely so the EnvironmentFile directive above has
  # a target and so an operator can drop in overrides (e.g. a different LLM
  # API key) without a rebuild. partOf + bindsTo couple this oneshot to
  # open-webui.service so it re-runs on every (re)start; RemainAfterExit is
  # omitted so each restart re-asserts ownership/permissions.
  #
  # NOTE: services.open-webui uses DynamicUser=true, so there is no persistent
  # "open-webui" system user to chown to (the UID is random per start). This
  # is fine because systemd's EnvironmentFile= is read by the manager (PID 1,
  # root) before exec'ing the service, not by the dynamic user — so a
  # root:root 0600 file is readable by the manager and never exposed to the
  # service's random UID.
  systemd.services.open-webui-secrets = {
    description = "Provision Open WebUI runtime env file (idempotent)";
    wantedBy = [ "open-webui.service" ];
    before = [ "open-webui.service" ];
    partOf = [ "open-webui.service" ];
    bindsTo = [ "open-webui.service" ];
    serviceConfig = {
      Type = "oneshot";
    };
    path = [ pkgs.coreutils ];
    script = ''
      set -euo pipefail
      d=/var/lib/secrets/open-webui
      f="$d/env"
      install -d -m 755 -o root -g root "$d"
      # Create the file if it doesn't exist; never overwrite so manual
      # overrides survive restarts.
      if [ ! -e "$f" ]; then
        : > "$f"
      fi
      chown root:root "$f"
      chmod 644 "$f"
    '';
  };

  # Core dumps land in the unit's state directory. NixOS leaves
  # kernel.core_pattern at the plain "core" default and that sysctl is not
  # namespaced, so a container cannot route dumps into systemd-coredump the way
  # a host can -- doing that would mean changing the Proxmox host kernel for
  # every guest. The Dec 22 crash therefore wrote core.849209 next to the
  # database: 5.7 GB apparent size, 260 MB actually on disk because it is
  # sparse.
  #
  # Those dumps are worth keeping -- that file is the only surviving evidence of
  # what the Dec 22 probe did to the process -- but open-webui now restarts
  # itself with no start limit, so a crash loop would add ~260 MB per crash.
  # Keep the two newest: enough to compare crashes, bounded so it cannot fill
  # the subvolume.
  systemd.services.open-webui-core-prune = {
    description = "Keep only the two newest Open WebUI core dumps";
    serviceConfig.Type = "oneshot";
    path = [ pkgs.coreutils ];
    script = ''
      d=/var/lib/private/open-webui
      ls -1t "$d"/core.* 2>/dev/null | tail -n +3 | while read -r f; do
        rm -f "$f"
      done
    '';
  };
  systemd.timers.open-webui-core-prune = {
    description = "Prune old Open WebUI core dumps daily";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "daily";
      Persistent = true;
      Unit = "open-webui-core-prune.service";
    };
  };

  # Open WebUI activity metrics (last_active_at / chats) for Grafana.
  systemd.services.openwebui-usage-exporter = {
    description = "Export Open WebUI user activity to Prometheus textfile";
    serviceConfig.Type = "oneshot";
    path = [ pkgs.python3 pkgs.coreutils ];
    script = ''
      set -euo pipefail
      OUT=/var/lib/node-exporter-textfile/openwebui.prom
      TMP=$(mktemp /var/lib/node-exporter-textfile/.openwebui-prom.XXXXXX)
      trap 'rm -f "$TMP"' EXIT
      ${pkgs.python3}/bin/python3 ${./usage-metrics.py} > "$TMP"
      chmod 0644 "$TMP"
      mv -f "$TMP" "$OUT"
    '';
  };
  systemd.timers.openwebui-usage-exporter = {
    description = "Periodically export Open WebUI activity metrics";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "*:0/1";
      Unit = "openwebui-usage-exporter.service";
    };
  };

  # Open WebUI persists tool server connections in its config table, so the
  # TOOL_SERVER_CONNECTIONS env var only seeds the value on a fresh install.
  # This oneshot makes the declarative list authoritative on existing
  # installations too. It runs before open-webui starts (SQLite is not
  # locked) and preserves the open-webui ownership of the WAL/SHM files.
  systemd.services.open-webui-tool-server = {
    description = "Upsert declarative Open WebUI tool server connections";
    wantedBy = [ "open-webui.service" ];
    before = [ "open-webui.service" ];
    partOf = [ "open-webui.service" ];
    environment.TOOL_SERVER_CONNECTIONS = builtins.toJSON mailToolServer;
    serviceConfig.Type = "oneshot";
    path = [ pkgs.python3 pkgs.coreutils ];
    script = ''
      set -euo pipefail
      DB=/var/lib/private/open-webui/data/webui.db
      [ -f "$DB" ] || exit 0
      ${pkgs.python3}/bin/python3 - "$DB" <<'PY'
import json
import os
import sqlite3
import sys
import time

db = sys.argv[1]
value = json.loads(os.environ["TOOL_SERVER_CONNECTIONS"])
con = sqlite3.connect(db)
with con:
    con.execute(
        "INSERT INTO config(key, value, updated_at) VALUES('tool_server.connections', ?, ?) "
        "ON CONFLICT(key) DO UPDATE SET value=excluded.value, updated_at=excluded.updated_at",
        (json.dumps(value), int(time.time())),
    )
PY
      for f in "$DB-wal" "$DB-shm"; do
        if [ -e "$f" ]; then
          chown --reference="$DB" "$f"
        fi
      done
    '';
  };
}
