# NixOS Service Configuration for the Nginx Reverse Proxy and Roundcube Webmail
{ config, pkgs, lib, ... }:

let
  # kvspb/nginx-auth-ldap is a source-only third-party module. nginx has no
  # module ABI to link a .so against here: pkgs/servers/http/nginx/generic.nix
  # copies every entry of `modules` into the build and appends
  # --add-module=<that path>, so the entry has to *be* the unpacked source tree
  # (with its `config` descriptor). That is also how every module shipped under
  # nixpkgs' servers/http/nginx/modules is defined: dontBuild plus
  # `cp --recursive . $out`.
  #
  # The previous definition ran `make` and copied objs/ngx_http_auth_ldap_module.so
  # into $out. It could never have worked: the pinned tree contains exactly
  # LICENSE, README.md, config, example.conf and ngx_http_auth_ldap_module.c —
  # no makefile — so the build log ends with "make: *** No targets specified and
  # no makefile found" and the derivation has no output (on the container,
  # `ls /nix/store/*nginx-auth-ldap*` shows only a .drv and a .lock). nginx's
  # `modules` list is interpolated as the derivation *output*, so nginx cannot be
  # configured until that output exists: the 26.11 channel bump was the first
  # thing that actually tried to rebuild nginx and it died in the builder. Why an
  # earlier nginx build succeeded with this definition in place is not explained
  # by anything on the box, and `nginx -V` cannot answer it — nixpkgs copies every
  # module into the build top, so a /nix/var/nix/builds path there is normal.
  nginx-auth-ldap = pkgs.stdenvNoCC.mkDerivation rec {
    pname = "nginx-auth-ldap";
    version = "241200eac8e4acae74d353291bd27f79e5ca3dc4";
    src = pkgs.fetchFromGitHub {
      owner = "kvspb";
      repo = "nginx-auth-ldap";
      rev = version;
      sha256 = "sha256-NE539zZ/OqSEZidgdPlv8rDJ6yvPyi+k4Hm5NNLpAPs=";
    };
    # Nothing is compiled here; the LDAP headers the module needs come from
    # pkgs.openldap, which is added to *nginx's* buildInputs below.
    dontConfigure = true;
    dontBuild = true;
    dontFixup = true;
    installPhase = ''
      runHook preInstall
      mkdir -p "$out"
      cp --recursive --no-preserve=ownership . "$out"
      runHook postInstall
    '';
    meta = {
      license = [ pkgs.lib.licenses.bsd2 ];
    };
  };

  nextcloud-setup-script = pkgs.writeShellScript "nextcloud-setup-override" ''
    set -euo pipefail

    export OCC_BIN="${config.services.nextcloud.occ}/bin/nextcloud-occ"
    CRED_DIR="$CREDENTIALS_DIRECTORY"

    if [ -z "$(<"$CRED_DIR/dbpass")" ]; then
      echo "dbpass is empty!" >&2; exit 1
    fi
    if [ -z "$(<"$CRED_DIR/adminpass")" ]; then
      echo "adminpass is empty!" >&2; exit 1
    fi

    if [[ ! -O "/var/lib/nextcloud-data/config" ]]; then
      echo "/var/lib/nextcloud-data/config not owned by nextcloud!" >&2; exit 1
    fi

    touch /var/lib/nextcloud-data/config/config.php
    chown nextcloud:nextcloud /var/lib/nextcloud-data/config/config.php

    if [[ ! -s /var/lib/nextcloud-data/config/config.php ]]; then
      DBPASS="$(<"$CRED_DIR/dbpass")"
      ADMINPASS="$(<"$CRED_DIR/adminpass")"
      $OCC_BIN maintenance:install \
        --admin-pass "$ADMINPASS" \
        --admin-user "admin" \
        --data-dir "/var/lib/nextcloud-data/data" \
        --database "pgsql" \
        --database-host "nixpostgres" \
        --database-name "nextcloud" \
        --database-pass "$DBPASS" \
        --database-user "nextcloud"
      chown nextcloud:nextcloud /var/lib/nextcloud-data/config/config.php
    fi

    # occ upgrade puts Nextcloud into maintenance mode for the duration and
    # leaves it on if the upgrade fails. Report the failure instead of
    # swallowing it (the old `|| true` left the instance bricked on every
    # subsequent rebuild), then always clear maintenance mode so app
    # commands (user_oidc in nextcloud-setup-oidc) work after setup.
    set +e
    upgrade_out=$($OCC_BIN upgrade 2>&1)
    upgrade_rc=$?
    set -e
    if [ "$upgrade_rc" -ne 0 ]; then
      echo "Warning: occ upgrade failed (rc=$upgrade_rc):" >&2
      echo "$upgrade_out" >&2
    fi
    $OCC_BIN maintenance:mode --off 2>/dev/null || true

    $OCC_BIN config:system:delete trusted_domains 2>/dev/null || true
    $OCC_BIN config:system:set trusted_domains 0 --value="cloud.minnecker.com"
    echo "Done."
  '';

  # Element Web client — configured to connect to the local Synapse homeserver.
  element-web = pkgs.element-web.override {
    conf = {
      default_server_config = {
        "m.homeserver" = {
          base_url = "https://matrix.minnecker.com";
          server_name = "minnecker.com";
        };
      };
    };
  };

  # The certificate files the vhosts below actually read. Certificates are
  # renewed on nixnsd and arrive here over the shared NAS mount, so nothing on
  # this box reloads nginx when they rotate — the ACME module's `reloadServices`
  # cannot reach across containers. Derive the list from the vhosts so a new
  # certificate is watched without touching this binding.
  # The implicit `default` vhost declares sslCertificate/sslCertificateKey but
  # never defines them, and reading one aborts evaluation ("was accessed but
  # has no value defined") while `?` still reports true because the option is
  # declared. tryEval is the only way to ask for a value that exists.
  vhostCerts = v:
    let
      maybe = name: let r = lib.tryEval v.${name}; in lib.optional r.success r.value;
    in
      maybe "sslCertificate" ++ maybe "sslCertificateKey";
  certFiles = lib.unique (lib.filter (p: p != null && p != "")
    (lib.concatMap vhostCerts (lib.attrValues config.services.nginx.virtualHosts)));
in
{
  # 1. Custom Nginx Service Configuration
  services.nginx = {
    enable = true;

    # Compile Nginx with mail proxy capabilities and custom modules
    package = (pkgs.nginx.override {
      withMail = true;
      withMailSsl = true;
      withAIO = true;
      withThreads = true;
      reusePort = true;
      tcpFastOpen = true;
      modules = [
        pkgs.nginxModules.brotli
        pkgs.nginxModules.njs
        nginx-auth-ldap
      ];
    }).overrideAttrs (oldAttrs: {
      buildInputs = oldAttrs.buildInputs ++ [ pkgs.openldap ];
    });

    # Set system-wide client max body size to allow large files in cloud/webmail
    clientMaxBodySize = "64M";

    # The kie.minnecker.com token map uses a "Bearer <token>" key (~71 chars)
    # which exceeds nginx's default 64-byte map hash bucket, so bump it.
    mapHashBucketSize = 128;

    # Common HTTP configurations loaded into Nginx http context.
    # The ldap.conf is generated by nixidm's kanidm-mail-token service and
    # shared via the read-only mail/ldap secrets mount (isolated subdir of
    # the mail secrets, so nixnginx never sees DKIM/Dovecot/Postfix secrets).
    commonHttpConfig = ''
      aio threads;
      server_names_hash_bucket_size 128;
      proxy_headers_hash_max_size 1024;
      proxy_headers_hash_bucket_size 128;

      brotli on;

      add_header Strict-Transport-Security "max-age=31536000; includeSubDomains" always;

      # Per-client edge rate limiting. This is a broad DoS/flood guard for
      # every vhost; authentication brute force is handled by CrowdSec,
      # which can react to repeated failures. 30 r/s with a 60
      # request burst allows normal page assets and Nextcloud sync while
      # stopping request floods.
      #
      # The budget is per source address, and a household reaches us through
      # one NAT address shared by every device and user on the LAN: several
      # Nextcloud sync clients plus DAV polling plus normal browsing easily
      # exceeds 30 r/s in bursts. Those throttled requests are logged by nginx
      # as `limiting requests`, which CrowdSec's nginx-req-limit-exceeded
      # scenario turns into a multi-hour firewall ban — so an over-tight limit
      # here took the whole household off every vhost. Raised to 50 r/s with a
      # 150 request burst and 80 concurrent connections: still a flood guard,
      # but no longer reachable by ordinary use.
      #
      # Matrix media needs its own bucket. Synapse enforces authenticated
      # media (MSC3916), so Element Web renders images with a service worker
      # that fetches dozens of /_matrix/client/v1/media/... objects in
      # parallel for one room. Sharing the single web bucket -- and the 40
      # connection cap, which every vhost on this IP counts against for one
      # client -- made those fetches fail with 429/503, which Element reports
      # as "Fehler beim Herunterladen des Bildes". An empty limit key means
      # "do not limit this request", so the two maps split traffic by URI
      # without loosening the guard for anything else. Media uploads share
      # the matrix bucket; they are authenticated and bounded by
      # client_max_body_size.
      #
      # Single-page-app builds need their own bucket too. Open WebUI ships a
      # content-hashed SvelteKit bundle under /_app/immutable/ and a cold load
      # fetches roughly 150 of those chunks at once. Sharing the single web
      # bucket meant the load ran the 50 r/s / 150 burst budget dry: nginx
      # rejected ~27 chunks with 429 (excess logged at 150.8, i.e. pinned at
      # the burst limit), the router then failed to import its own modules and
      # the UI reported the chat as broken. Worse, CrowdSec's
      # nginx-req-limit-exceeded scenario fires at capacity 5, so one page
      # load banned the visitor -- on 2026-11-28 it banned the owner's own
      # home address twice in one morning. The chunks are static, cheap and
      # not an authentication surface, so they get a separate bucket instead of
      # a bypass: still bounded, but a normal first load fits inside it.
      map $uri $web_limit_key {
        default                               $binary_remote_addr;
        "~^/_matrix/(client/v1/media|media)/" "";
        "~^/_app/immutable/"                  "";
      }
      map $uri $matrix_limit_key {
        default                               "";
        "~^/_matrix/(client/v1/media|media)/" $binary_remote_addr;
      }
      map $uri $spa_assets_limit_key {
        default                               "";
        "~^/_app/immutable/"                  $binary_remote_addr;
      }

      limit_req_zone $web_limit_key zone=web:20m rate=50r/s;
      limit_req_zone $matrix_limit_key zone=matrix_media:20m rate=300r/s;
      limit_req_zone $spa_assets_limit_key zone=spa_assets:20m rate=300r/s;
      limit_conn_zone $web_limit_key zone=addr:20m;
      limit_conn_zone $matrix_limit_key zone=matrix_media_conn:20m;
      limit_conn_zone $spa_assets_limit_key zone=spa_assets_conn:20m;
      limit_req zone=web burst=150 nodelay;
      limit_req zone=matrix_media burst=300 nodelay;
      limit_req zone=spa_assets burst=300 nodelay;
      limit_conn addr 80;
      limit_conn matrix_media_conn 200;
      limit_conn spa_assets_conn 200;
      limit_req_status 429;

      auth_ldap_cache_enabled on;
      auth_ldap_cache_expiration_time 10000;
      auth_ldap_cache_size 1000;

      # Send access + error logs to syslog (journald) so Grafana Alloy's
      # journald source picks them up and ships them to Loki. Without this,
      # nginx logs only to /var/log/nginx/*.log and the monitoring dashboard's
      # {systemd_unit="nginx.service"} Loki queries return nothing.
      # Only ship 4xx/5xx access lines to Loki. Successful asset/API
      # requests are high-volume and are not used by CrowdSec or fail2ban;
      # probes, auth failures and errors remain for security analysis.
      map $status $access_loggable {
        ~^[23] 0;
        default 1;
      }
      # The 2xx filter above has one blind spot worth naming: Synapse mirrors
      # every Matrix upload into the Garage bucket *before* answering
      # (nixmatrix/synapse.nix, store_synchronous: true), so an upload can sit
      # open for tens of seconds and still return 200 — and the edge then logs
      # nothing about it. On 2026-12-27 that made a "video upload failed"
      # report impossible to split into "never reached the proxy" versus
      # reached it and was slow; the duration was only ever in Synapse's own
      # access log. Logging the request line costs nothing here (a handful per
      # day) and answers exactly that question. Downloads are deliberately NOT
      # included: Element's service worker fetches dozens of media objects per
      # room, which is what made the unfiltered log unusable in the first place.
      map $request_uri $matrix_media_write {
        default                               0;
        "~^/_matrix/media/v3/(upload|create)" 1;
      }
      # `if=` takes a single variable, not an expression, so OR the two
      # conditions through a concatenated map: any "1" in the pair logs.
      map "$access_loggable$matrix_media_write" $nginx_loggable {
        default 0;
        "~1"    1;
      }
      access_log syslog:server=unix:/dev/log combined if=$nginx_loggable;
      error_log syslog:server=unix:/dev/log;

      # Include LDAP configurations from the isolated mail/ldap secrets mount
      include /var/lib/secrets/mail/ldap/nginx-ldap.conf;

      # Include the bearer-token map for kie.minnecker.com (generated at
      # runtime by the kie-proxy-token oneshot from /var/lib/kie-proxy/token).
      include /var/lib/kie-proxy/nginx-map.conf;
    '';

    # 2. Upstream Definitions
    # Replicates the upstreams.conf from the Arch system
    upstreams = {
      forgejo.servers = { "nixforgejo:3000" = { }; };
      matrix.servers = { "nixmatrix:8008" = { }; };
      mas.servers = { "nixmatrix:8080" = { }; };
      jitsi.servers = { "nixjitsi:80" = { }; };
      wikijs.servers = { "nixwikijs:3000" = { }; };
      paperless.servers = { "nixpaperless:8000" = { }; };
      jupyter.servers = { "nixjupyter:8888" = { }; };
      vaultwarden.servers = { "nixvaultwarden:8080" = { }; };
      ki.servers = { "192.168.1.196:8080" = { }; };
      # OpenAI-compatible LLM endpoint on the same host as `ki` but on the
      # LLM API port (matches Open WebUI's OPENAI_API_BASE_URL). Gated by the
      # kie.minnecker.com vhost's bearer-token check (see kie-auth.js).
      kiellm.servers = { "192.168.1.196:8123" = { }; };
      # Pin the IPv6 address: open-webui runs `uvicorn --host ::`, which binds
      # an IPV6_V6ONLY socket, so the A record in ./hosts.nix (10.20.20.24)
      # refuses connections. Letting nginx resolve the name puts a dead
      # endpoint in rotation; GETs then silently retry on the v6 server, but
      # POST/PATCH/DELETE are not retried by default (proxy_next_upstream has
      # no `non_idempotent`), so chat/send/upload and the OIDC callback
      # intermittently returned 502. Same reason nixmail/mail-api.py calls
      # [fd01::24] directly.
      openwebui.servers = { "[fd01::24]:8080" = { }; };
      nixmonitoring.servers = { "nixmonitoring:3000" = { }; };
      idm.servers = { "nixidm:8443" = { }; };
      # Rspamd controller (WebUI/history) on the mail host.
      nixmail.servers = { "nixmail:11334" = { }; };
    };

    # 3. Virtual Hosts Configuration
    virtualHosts = {
      # Default catch-all site
      "default" = {
        default = true;
        listen = [
          { addr = "0.0.0.0"; port = 80; }
          { addr = "[::]"; port = 80; }
        ];
        serverName = "riese.minnecker.com _";
        root = "/usr/share/webapps/localhost/htdocs";
        extraConfig = ''
          error_page 500 502 503 504 /50x.html;
        '';
        locations."= /50x.html" = {
          root = "${pkgs.nginx}/html";
        };
        locations."= /healthz" = {
          extraConfig = "return 200 '{\"status\":\"ok\"}'; default_type application/json;";
        };
      };

      # identity.minnecker.com — WireGuard-over-WebSocket fallback entry point.
      #
      # Lets a WireGuard client on a network that blocks UDP/VPN reach the
      # tunnel inside a real TLS session. No DNS or certificate change was
      # needed: the zone's `* IN CNAME px` already resolves this name and the
      # `*.minnecker.com` wildcard cert (nixnsd/acme.nix) already covers it.
      #
      # Clients must connect with wss:// (websocket), never https:// (http2):
      # nginx turns h2 streams into http/1.1 and wstunnel cannot multiplex
      # over that, so an https:// client fails. The server auto-detects which
      # one was used, so nothing here has to change to support both later.
      "identity.minnecker.com" = {
        forceSSL = true;
        sslCertificate = "/var/lib/secrets/ssl/minnecker.com/fullchain.pem";
        sslCertificateKey = "/var/lib/secrets/ssl/minnecker.com/key.pem";
        locations."/" = {
          proxyPass = "http://127.0.0.1:8470";
          extraConfig = ''
            proxy_http_version 1.1;
            proxy_set_header Upgrade $http_upgrade;
            proxy_set_header Connection $connection_upgrade;
            proxy_set_header Host $host;
            proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
            proxy_set_header X-Forwarded-Proto https;
            # A tunnel is one long-lived request: no read timeout, and no
            # buffering, or nginx chops the stream up.
            proxy_read_timeout 3600s;
            proxy_send_timeout 3600s;
            proxy_buffering off;
            proxy_request_buffering off;
          '';
        };
      };

      # app.substitution.art
      "app.substitution.art" = {
        forceSSL = true;
        sslCertificate = "/var/lib/secrets/ssl/substitution.art/fullchain.pem";
        sslCertificateKey = "/var/lib/secrets/ssl/substitution.art/key.pem";
        root = "/usr/share/webapps/substitution.art/htdocs/app/web/";
        locations."/" = {
          tryFiles = "$uri $uri/ /index.html";
        };
        extraConfig = ''
          charset utf-8;
          client_max_body_size 200M;
        '';
      };

      # substitution.art / www.substitution.art
      "substitution.art" = {
        serverAliases = [ "www.substitution.art" ];
        forceSSL = true;
        sslCertificate = "/var/lib/secrets/ssl/substitution.art/fullchain.pem";
        sslCertificateKey = "/var/lib/secrets/ssl/substitution.art/key.pem";
        root = "/usr/share/webapps/substitution.art/htdocs/www/";
        extraConfig = ''
          charset utf-8;
          client_max_body_size 200M;
        '';
      };

      # bau.minnecker.com
      "bau.minnecker.com" = {
        forceSSL = true;
        sslCertificate = "/var/lib/secrets/ssl/minnecker.com/fullchain.pem";
        sslCertificateKey = "/var/lib/secrets/ssl/minnecker.com/key.pem";
        root = "/usr/share/webapps/bau.minnecker.com/Hausbau-MinneckerWebsite";
        globalRedirect = null;
        extraConfig = ''
          charset utf-8;
          client_max_body_size 10M;
          expires 1m;
          index home.html index.html;

          add_header Referrer-Policy "no-referrer" always;
          add_header X-Content-Type-Options "nosniff" always;
          add_header X-Frame-Options "SAMEORIGIN" always;
          add_header X-Permitted-Cross-Domain-Policies "none" always;
          add_header X-XSS-Protection "1; mode=block" always;
          add_header Strict-Transport-Security "max-age=31536000; includeSubDomains" always;

          # gzip settings matching original configuration
          gzip on;
          gzip_vary on;
          gzip_comp_level 9;
          gzip_min_length 256;
          gzip_proxied expired no-cache no-store private no_last_modified no_etag auth;
          gzip_types application/atom+xml application/javascript application/json application/ld+json application/manifest+json application/rss+xml application/vnd.geo+json application/vnd.ms-fontobject application/x-font-ttf application/x-web-app-manifest+json application/xhtml+xml application/xml font/opentype image/bmp image/svg+xml image/x-icon text/cache-manifest text/css text/plain text/vcard text/vnd.rim.location.xloc text/vtt text/x-component text/x-cross-domain-policy;
        '';
      };

      # cloud.minnecker.com (Nextcloud Server)
      # Location blocks (PHP, try_files, /.well-known/) are managed by
      # services.nextcloud — only SSL certs and custom headers belong here.
      # Adding manual try_files or PHP locations duplicates what the
      # Nextcloud module injects, causing nginx config errors.
      "cloud.minnecker.com" = {
        forceSSL = true;
        sslCertificate = "/var/lib/secrets/ssl/minnecker.com/fullchain.pem";
        sslCertificateKey = "/var/lib/secrets/ssl/minnecker.com/key.pem";
        extraConfig = ''
          charset utf-8;
          expires 1m;
        '';
      };

      # git.minnecker.com / git.flos.dev (Forgejo Proxy)
      "git.minnecker.com" = {
        forceSSL = true;
        sslCertificate = "/var/lib/secrets/ssl/minnecker.com/fullchain.pem";
        sslCertificateKey = "/var/lib/secrets/ssl/minnecker.com/key.pem";
        locations."/" = {
          proxyPass = "http://forgejo";
          proxyWebsockets = true;
          extraConfig = ''
            proxy_set_header Host $host;
            proxy_set_header X-Real-IP $remote_addr;
            proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
            proxy_set_header X-Forwarded-Proto $scheme;
            proxy_set_header X-Forwarded-Host $host;
          '';
        };
        extraConfig = ''
          charset utf-8;
          client_max_body_size 1G;
        '';
      };

      # idm.minnecker.com (Kanidm SSO & Web UI)
      "idm.minnecker.com" = {
        forceSSL = true;
        sslCertificate = "/var/lib/secrets/ssl/minnecker.com/fullchain.pem";
        sslCertificateKey = "/var/lib/secrets/ssl/minnecker.com/key.pem";
        locations."/" = {
          proxyPass = "https://idm";
          proxyWebsockets = true;
          extraConfig = ''
            proxy_set_header X-Forwarded-Proto https;
            # Replace, don't append: a client-supplied X-Forwarded-For must
            # not be trusted. Kanidm is configured to trust these proxies.
            proxy_set_header X-Forwarded-For $remote_addr;
            proxy_set_header X-Real-IP $remote_addr;
            proxy_set_header Host $host;
            proxy_ssl_verify off;
          '';
        };
      };

      # monitoring.minnecker.com (Grafana Dashboard)
      "monitoring.minnecker.com" = {
        forceSSL = true;
        sslCertificate = "/var/lib/secrets/ssl/minnecker.com/fullchain.pem";
        sslCertificateKey = "/var/lib/secrets/ssl/minnecker.com/key.pem";
        locations."/" = {
          proxyPass = "http://nixmonitoring";
          proxyWebsockets = true;
          extraConfig = ''
            proxy_set_header Host $host;
            proxy_set_header X-Real-IP $remote_addr;
            proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
            proxy_set_header X-Forwarded-Proto $scheme;
          '';
        };
      };

      # ai.minnecker.com (Open WebUI LLM Interface)
      "ai.minnecker.com" = {
        forceSSL = true;
        sslCertificate = "/var/lib/secrets/ssl/minnecker.com/fullchain.pem";
        sslCertificateKey = "/var/lib/secrets/ssl/minnecker.com/key.pem";
        # Local password login is switched off in the app (ENABLE_LOGIN_FORM
        # and ENABLE_SIGNUP are False; Kanidm OIDC is the only auth path and its
        # routes are /oauth/oidc/callback and
        # /api/v1/auths/oauth/{provider}/token/exchange -- not these two), but
        # open-webui still mounts the endpoints and answers them. The access log
        # holds 18,114 POST /api/v1/auths/signin attempts, every one answered
        # 400, and each cost a bcrypt round inside the app before being
        # refused -- the authenticate_user lines prove the hash really ran.
        #
        # Refusing at the edge removes that work and the log noise, and makes
        # the attempts bannable: open-webui's own 400 matched no CrowdSec auth
        # scenario (they key on 401/403), which is why 18k failed logins
        # produced zero bans, while a 403 here is picked up by
        # LePresidente/http-generic-403-bf and enforced by the firewall bouncer.
        # Nobody at home uses this endpoint, so there is no self-ban risk.
        locations."= /api/v1/auths/signin" = {
          return = "403";
        };
        locations."= /api/v1/auths/signup" = {
          return = "403";
        };
        locations."/" = {
          proxyPass = "http://openwebui";
          proxyWebsockets = true;
          extraConfig = ''
            proxy_set_header Host $host;
            proxy_set_header X-Real-IP $remote_addr;
            proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
            proxy_set_header X-Forwarded-Proto $scheme;

            # PDF/document parsing (including OCR) is synchronous and can
            # easily exceed nginx's 60s default for a larger document.
            proxy_read_timeout 600s;
            proxy_send_timeout 600s;
          '';
        };
        extraConfig = ''
          charset utf-8;
          # nginx defaults to 1m, which rejects most PDFs before they ever
          # reach Open WebUI (the UI then reports the upload/parse as failed).
          # Images are usually below 1m, which is why only PDFs seem broken.
          client_max_body_size 100M;
        '';
      };

      # ki.minnecker.com (LDAP Protected Proxy)
      "ki.minnecker.com" = {
        forceSSL = true;
        sslCertificate = "/var/lib/secrets/ssl/minnecker.com/fullchain.pem";
        sslCertificateKey = "/var/lib/secrets/ssl/minnecker.com/key.pem";
        locations."/" = {
          proxyPass = "http://ki";
          proxyWebsockets = true;
          extraConfig = ''
            auth_ldap "Forbidden";
            auth_ldap_servers mail_users;
            auth_delay 1s;

            proxy_set_header Host $host;
            proxy_set_header X-Real-IP $remote_addr;
            proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
            proxy_set_header X-Forwarded-Proto $scheme;
            proxy_redirect off;
            proxy_buffering off;
            chunked_transfer_encoding off;
            proxy_set_header authorization "";
            proxy_set_header Authorization "";
          '';
        };
        extraConfig = ''
          charset utf-8;
          client_max_body_size 5M;
        '';
      };

      # kie.minnecker.com (Token-Gated OpenAI LLM Proxy)
      #
      # Public, bearer-token-gated reverse proxy to the OpenAI-compatible LLM
      # endpoint (192.168.1.196:8123, same backend Open WebUI uses). Clients
      # authenticate with `Authorization: Bearer <token>`; the token is checked
      # via a map directive ($kie_token_ok) generated at runtime from
      # /var/lib/kie-proxy/token. The client's Authorization header is then
      # OVERWRITTEN with the upstream's fixed key (the literal injected below)
      # before proxying, so the proxy token is never forwarded to the LLM
      # backend. nixopenwebui/open-webui.nix uses the same literal directly;
      # rotate both together.
      "kie.minnecker.com" = {
        forceSSL = true;
        sslCertificate = "/var/lib/secrets/ssl/minnecker.com/fullchain.pem";
        sslCertificateKey = "/var/lib/secrets/ssl/minnecker.com/key.pem";
        extraConfig = ''
          charset utf-8;
          client_max_body_size 100M;
        '';
        locations."/" = {
          proxyPass = "http://kiellm";
          proxyWebsockets = true;
          extraConfig = ''
            if ($kie_token_ok = 0) {
              return 401;
            }

            proxy_set_header Host $host;
            proxy_set_header X-Real-IP $remote_addr;
            proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
            proxy_set_header X-Forwarded-Proto $scheme;
            # Replace the client's bearer token with the upstream LLM's fixed
            # key — the proxy gate token must not reach the backend.
            proxy_set_header Authorization "Bearer 1234";
            proxy_buffering off;
            chunked_transfer_encoding off;
            proxy_read_timeout 600;
            proxy_send_timeout 600;
          '';
        };
      };

      # localhost (Nginx Javascript Mail Auth Helper)
      "localhost" = {
        listen = [
          { addr = "127.0.0.1"; port = 80; }
          { addr = "[::1]"; port = 80; }
          { addr = "10.0.30.1"; port = 80; }
        ];
        extraConfig = ''
          js_import auth from ${./auth.js};
          error_log /var/log/nginx/localhost.err.log;
        '';
        locations."/hello" = {
          extraConfig = "js_content auth.hello;";
        };
        locations."/test/" = {
          extraConfig = "js_content auth.test;";
        };
        locations."/dbg_headers/" = {
          extraConfig = "js_content auth.printHeaders;";
        };
        locations."/auth/" = {
          extraConfig = "js_content auth.validate;";
        };
        locations."/ldapauth" = {
          proxyPass = "http://localhost/doldapauth";
          extraConfig = ''
            proxy_set_header Authorization "Basic $arg_auth";
            proxy_pass_header Authorization;
          '';
        };
        locations."/doldapauth" = {
          extraConfig = ''
            auth_ldap "Forbidden";
            auth_ldap_servers mail_users;
            auth_delay 10s;
            js_content auth.granted;
          '';
        };
      };

      # rspamd.minnecker.com (Rspamd WebUI + scan history)
      #
      # Reverse proxy to the rspamd controller on nixmail (11334). Protected
      # by the same nginx-LDAP auth as ki.minnecker.com (auth_ldap mail_users)
      # since the controller itself only trusts the proxy's secure_ip and
      # relies on nginx to gate access. WebSocket support lets the WebUI
      # stream live scan events. WebUI content is served by the rspamd
      # controller itself.
      "rspamd.minnecker.com" = {
        forceSSL = true;
        sslCertificate = "/var/lib/secrets/ssl/minnecker.com/fullchain.pem";
        sslCertificateKey = "/var/lib/secrets/ssl/minnecker.com/key.pem";
        locations."/" = {
          proxyPass = "http://nixmail";
          proxyWebsockets = true;
          extraConfig = ''
            auth_ldap "Forbidden";
            auth_ldap_servers mail_users;
            auth_delay 1s;

            proxy_set_header Host $host;
            proxy_set_header X-Real-IP $remote_addr;
            proxy_set_header X-Forwarded-Proto $scheme;
            proxy_redirect off;
            proxy_buffering off;
            chunked_transfer_encoding off;
          '';
        };
        extraConfig = ''
          charset utf-8;
          client_max_body_size 5M;
        '';
      };

      # mta-sts.minnecker.com (MTA-STS policy host)
      #
      # Serves the MTA-STS policy file. The host is reached via the wildcard
      # CNAME to the nginx proxy; only this well-known path is needed.
      # Policy must list every published MX. The old riese MX has been
      # removed, so only mx.minnecker.com is listed.
      "mta-sts.minnecker.com" = {
        forceSSL = true;
        sslCertificate = "/var/lib/secrets/ssl/minnecker.com/fullchain.pem";
        sslCertificateKey = "/var/lib/secrets/ssl/minnecker.com/key.pem";
        locations."= /.well-known/mta-sts.txt" = {
          extraConfig = ''
            default_type text/plain;
            return 200 'version: STSv1\nmode: enforce\nmx: mx.minnecker.com\nmax_age: 86400\n';
          '';
        };
      };

      # autoconfig.minnecker.com (Thunderbird autoconfig)
      #
      # autoconfig.minnecker.com is a CNAME to mail/px. Serve the standard
      # Thunderbird autoconfig XML for both well-known paths with OAuth2
      # against the Kanidm `mail` client.
      "autoconfig.minnecker.com" = {
        forceSSL = true;
        sslCertificate = "/var/lib/secrets/ssl/minnecker.com/fullchain.pem";
        sslCertificateKey = "/var/lib/secrets/ssl/minnecker.com/key.pem";
        locations."= /mail/config-v1.1.xml" = {
          extraConfig = ''
            default_type application/xml;
            return 200 '<?xml version="1.0" encoding="UTF-8"?><clientConfig version="1.1"><emailProvider id="minnecker.com"><domain>minnecker.com</domain><displayName>Minnecker Mail</displayName><displayShortName>Minnecker</displayShortName><incomingServer type="imap"><hostname>mx.minnecker.com</hostname><port>993</port><socketType>SSL</socketType><authentication>OAuth2</authentication><username>%EMAILADDRESS%</username></incomingServer><outgoingServer type="smtp"><hostname>mx.minnecker.com</hostname><port>465</port><socketType>SSL</socketType><authentication>OAuth2</authentication><username>%EMAILADDRESS%</username></outgoingServer></emailProvider></clientConfig>';
          '';
        };
        locations."= /.well-known/autoconfig/mail/config-v1.1.xml" = {
          extraConfig = ''
            default_type application/xml;
            return 200 '<?xml version="1.0" encoding="UTF-8"?><clientConfig version="1.1"><emailProvider id="minnecker.com"><domain>minnecker.com</domain><displayName>Minnecker Mail</displayName><displayShortName>Minnecker</displayShortName><incomingServer type="imap"><hostname>mx.minnecker.com</hostname><port>993</port><socketType>SSL</socketType><authentication>OAuth2</authentication><username>%EMAILADDRESS%</username></incomingServer><outgoingServer type="smtp"><hostname>mx.minnecker.com</hostname><port>465</port><socketType>SSL</socketType><authentication>OAuth2</authentication><username>%EMAILADDRESS%</username></outgoingServer></emailProvider></clientConfig>';
          '';
        };
      };

      # mail.minnecker.com (Roundcube)
      "mail.minnecker.com" = {
        forceSSL = true;
        sslCertificate = "/var/lib/secrets/ssl/minnecker.com/fullchain.pem";
        sslCertificateKey = "/var/lib/secrets/ssl/minnecker.com/key.pem";
        # Points to Roundcube files within Nix store
        root = "${config.services.roundcube.package}/public_html";
        locations."/" = {
          index = "index.php";
        };
        locations."~ \\.php(/.*)?$" = {
          extraConfig = ''
            fastcgi_pass unix:${config.services.phpfpm.pools.roundcube.socket};
            fastcgi_index index.php;
            include ${config.services.nginx.package}/conf/fastcgi.conf;

            fastcgi_split_path_info ^(.+\.php)(/.*)$;
            fastcgi_param SCRIPT_FILENAME $request_filename;
            fastcgi_param PATH_INFO $fastcgi_path_info;
          '';
        };
        extraConfig = ''
          charset utf-8;
          client_max_body_size 64M;
          fastcgi_hide_header X-Powered-By;
          add_header X-Frame-Options "SAMEORIGIN" always;
          add_header Content-Security-Policy "default-src 'self'; script-src 'self' 'unsafe-inline' 'unsafe-eval'; style-src 'self' 'unsafe-inline'; img-src 'self' data: blob: https:; font-src 'self' data:; connect-src 'self'; frame-src 'self'; worker-src 'self' blob:; frame-ancestors 'self'; base-uri 'self'; form-action 'self'" always;
          add_header Strict-Transport-Security "max-age=31536000; includeSubDomains" always;
        '';
      };

      # matrix.minnecker.com (Element Web client, MAS OAuth, & Matrix Synapse Reverse Proxy)
      "matrix.minnecker.com" = {
        forceSSL = true;
        sslCertificate = "/var/lib/secrets/ssl/minnecker.com/fullchain.pem";
        sslCertificateKey = "/var/lib/secrets/ssl/minnecker.com/key.pem";
        root = "${element-web}";
        extraConfig = ''
          charset utf-8;
          client_max_body_size 2G;

          # MAS compatibility layer: login/logout/refresh → MAS instead of Synapse
          location ~ ^/_matrix/client/(.*)/(login|logout|refresh) {
            proxy_http_version 1.1;
            proxy_pass http://mas;
            proxy_set_header X-Forwarded-Proto https;
            proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
            proxy_set_header Host $host;
          }
        '';
        locations."/.well-known/matrix/server" = {
          extraConfig = "return 200 '{ \"m.server\": \"matrix.minnecker.com:443\" }';";
        };
        locations."/.well-known/matrix/client" = {
          extraConfig = ''
            default_type application/json;
            add_header Access-Control-Allow-Origin "*" always;
            add_header Access-Control-Allow-Methods "GET, OPTIONS" always;
            add_header Access-Control-Allow-Headers "Authorization, Content-Type" always;
            add_header Strict-Transport-Security "max-age=31536000; includeSubDomains" always;
            return 200 '{"m.homeserver":{"base_url":"https://matrix.minnecker.com"},"m.turn_servers":[{"uris":["turn:turn.minnecker.com:3478?transport=udp","turns:turn.minnecker.com:5349?transport=tcp"],"username":"","password":""}],"org.matrix.msc4143.rtc_foci":[{"type":"livekit","livekit_service_url":"https://livekit.minnecker.com/jwt"}]}';
          '';
        };
        locations."/.well-known/openid-configuration" = {
          proxyPass = "http://mas";
          extraConfig = ''
            proxy_http_version 1.1;
            proxy_set_header X-Forwarded-Proto https;
            proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
            proxy_set_header Host $host;
          '';
        };
        locations."/.well-known/oauth-authorization-server" = {
          proxyPass = "http://mas";
          extraConfig = ''
            proxy_http_version 1.1;
            proxy_set_header X-Forwarded-Proto https;
            proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
            proxy_set_header Host $host;
          '';
        };
        locations."/account" = {
          proxyPass = "http://mas";
          extraConfig = ''
            proxy_http_version 1.1;
            proxy_set_header X-Forwarded-Proto https;
            proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
            proxy_set_header Host $host;
          '';
        };
        locations."/authorize" = {
          proxyPass = "http://mas";
          extraConfig = ''
            proxy_http_version 1.1;
            proxy_set_header X-Forwarded-Proto https;
            proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
            proxy_set_header Host $host;
          '';
        };
        locations."/oauth2/" = {
          proxyPass = "http://mas";
          extraConfig = ''
            proxy_http_version 1.1;
            proxy_set_header X-Forwarded-Proto https;
            proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
            proxy_set_header Host $host;
          '';
        };
        locations."/api" = {
          proxyPass = "http://mas";
          extraConfig = ''
            proxy_http_version 1.1;
            proxy_set_header X-Forwarded-Proto https;
            proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
            proxy_set_header Host $host;
          '';
        };
        locations."/upstream" = {
          proxyPass = "http://mas";
          extraConfig = ''
            proxy_http_version 1.1;
            proxy_set_header X-Forwarded-Proto https;
            proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
            proxy_set_header Host $host;
          '';
        };
        locations."/assets" = {
          proxyPass = "http://mas";
          extraConfig = ''
            proxy_http_version 1.1;
            proxy_set_header X-Forwarded-Proto https;
            proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
            proxy_set_header Host $host;
          '';
        };
        locations."/complete-compat-sso" = {
          proxyPass = "http://mas";
          extraConfig = ''
            proxy_http_version 1.1;
            proxy_set_header X-Forwarded-Proto https;
            proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
            proxy_set_header Host $host;
          '';
        };
        locations."/graphql" = {
          proxyPass = "http://mas";
          extraConfig = ''
            proxy_http_version 1.1;
            proxy_set_header X-Forwarded-Proto https;
            proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
            proxy_set_header Host $host;
          '';
        };
        locations."/token" = {
          proxyPass = "http://mas";
          extraConfig = ''
            proxy_http_version 1.1;
            proxy_set_header X-Forwarded-Proto https;
            proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
            proxy_set_header Host $host;
          '';
        };
        locations."/userinfo" = {
          proxyPass = "http://mas";
          extraConfig = ''
            proxy_http_version 1.1;
            proxy_set_header X-Forwarded-Proto https;
            proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
            proxy_set_header Host $host;
          '';
        };
        locations."/jwks" = {
          proxyPass = "http://mas";
          extraConfig = ''
            proxy_http_version 1.1;
            proxy_set_header X-Forwarded-Proto https;
            proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
            proxy_set_header Host $host;
          '';
        };
        locations."/login" = {
          proxyPass = "http://mas";
          extraConfig = ''
            proxy_http_version 1.1;
            proxy_set_header X-Forwarded-Proto https;
            proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
            proxy_set_header Host $host;
          '';
        };
        locations."/consent" = {
          proxyPass = "http://mas";
          extraConfig = ''
            proxy_http_version 1.1;
            proxy_set_header X-Forwarded-Proto https;
            proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
            proxy_set_header Host $host;
          '';
        };
        locations."/register" = {
          proxyPass = "http://mas";
          extraConfig = ''
            proxy_http_version 1.1;
            proxy_set_header X-Forwarded-Proto https;
            proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
            proxy_set_header Host $host;
          '';
        };
        locations."/reauth" = {
          proxyPass = "http://mas";
          extraConfig = ''
            proxy_http_version 1.1;
            proxy_set_header X-Forwarded-Proto https;
            proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
            proxy_set_header Host $host;
          '';
        };
        locations."/_matrix" = {
          proxyPass = "http://matrix";
          extraConfig = ''
            proxy_http_version 1.1;
            proxy_set_header X-Forwarded-Proto https;
            proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
            proxy_set_header Host $host;
            proxy_set_header Upgrade $http_upgrade;
            proxy_set_header Connection $connection_upgrade;
            proxy_read_timeout 600;
            proxy_send_timeout 600;
          '';
        };

        # Synapse admin API (no longer serves OIDC callbacks — MAS handles those)
        locations."^~ /_synapse/admin" = {
          proxyPass = "http://matrix";
          extraConfig = ''
            allow 192.168.0.0/16;
            allow 10.100.0.0/24;
            allow 10.10.10.5;
            allow fd00::/64;
            deny all;
            proxy_http_version 1.1;
            proxy_set_header X-Forwarded-Proto https;
            proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
            proxy_set_header Host $host;
          '';
        };
        locations."/_synapse" = {
          proxyPass = "http://matrix";
          extraConfig = ''
            proxy_http_version 1.1;
            proxy_set_header X-Forwarded-Proto https;
            proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
            proxy_set_header Host $host;
          '';
        };
      };

      # vault.minnecker.com (Vaultwarden Proxy)
      "vault.minnecker.com" = {
        forceSSL = true;
        sslCertificate = "/var/lib/secrets/ssl/minnecker.com/fullchain.pem";
        sslCertificateKey = "/var/lib/secrets/ssl/minnecker.com/key.pem";
        locations."/" = {
          proxyPass = "http://vaultwarden";
          extraConfig = ''
            proxy_set_header Host $host;
            proxy_set_header X-Real-IP $remote_addr;
            proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
            proxy_set_header X-Forwarded-Proto $scheme;
            proxy_set_header Upgrade $http_upgrade;
            proxy_set_header Connection $http_connection;
            proxy_redirect off;
            proxy_http_version 1.1;
            proxy_buffering off;
            chunked_transfer_encoding off;
            add_header Access-Control-Allow-Credentials true;
            add_header Referrer-Policy "same-origin";
            add_header Strict-Transport-Security "max-age=31536000; includeSubDomains" always;
            error_log /var/log/nginx/vaultwarden.error.log;
          '';
        };
        extraConfig = ''
          # LAN + WireGuard clients (10.100.0.0/24 tunnel subnet,
          # 10.10.10.5 nixwireguard host address).
          # Written as the network address on purpose: "192.168.1.1/16" made
          # nginx warn that the low address bits are meaningless, because it
          # silently normalises to this same /16 anyway.
          allow 192.168.0.0/16;
          allow 10.100.0.0/24;
          allow 10.10.10.5;
          deny all;
          charset utf-8;
          # Bitwarden's default max attachment/send size is 625 MB.
          client_max_body_size 625M;
        '';
      };

      # wiki.minnecker.com (Wiki.js Proxy)
      "wiki.minnecker.com" = {
        forceSSL = true;
        sslCertificate = "/var/lib/secrets/ssl/minnecker.com/fullchain.pem";
        sslCertificateKey = "/var/lib/secrets/ssl/minnecker.com/key.pem";
        locations."/" = {
          proxyPass = "http://wikijs";
          extraConfig = ''
            proxy_set_header Host $host;
            proxy_set_header X-Real-IP $remote_addr;
            proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
            proxy_set_header X-Forwarded-Proto $scheme;
            proxy_http_version 1.1;
            proxy_set_header Upgrade $http_upgrade;
            proxy_set_header Connection $connection_upgrade;
            proxy_set_header X-Scheme $scheme;
            proxy_set_header X-Forwarded-Host $host;
            proxy_buffering off;
            error_log /var/log/nginx/wiki.error.log;
          '';
        };
        extraConfig = ''
          charset utf-8;
          client_max_body_size 500M;
        '';
      };

      # paperless.minnecker.com (Paperless-ngx Proxy)
      "paperless.minnecker.com" = {
        forceSSL = true;
        sslCertificate = "/var/lib/secrets/ssl/minnecker.com/fullchain.pem";
        sslCertificateKey = "/var/lib/secrets/ssl/minnecker.com/key.pem";
        locations."/" = {
          proxyPass = "http://paperless";
          extraConfig = ''
            proxy_set_header Host $host;
            proxy_set_header X-Real-IP $remote_addr;
            proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
            proxy_set_header X-Forwarded-Proto $scheme;
            proxy_http_version 1.1;
            proxy_set_header Upgrade $http_upgrade;
            proxy_set_header Connection $connection_upgrade;
            error_log /var/log/nginx/paperless.error.log;
          '';
        };
        # The UI watches /ws/status for consumer/scheduler progress; without
        # the websocket upgrade a finished scan never shows up in the browser.
        locations."/ws/status" = {
          proxyPass = "http://paperless";
          proxyWebsockets = true;
        };
        extraConfig = ''
          charset utf-8;
          # Scans are uploaded straight from the multifunction printer.
          client_max_body_size 500M;
        '';
      };

      # lab.minnecker.com (JupyterLab)
      #
      # Kernels and terminals are websockets on the same port as the UI
      # (/api/kernels/<id>/websocket, /terminals/websocket/<id>), so the
      # upgrade headers live on the catch-all location.  proxy_read_timeout has
      # to be raised well above the 60 s default: nginx closes a websocket that
      # sees no traffic for a minute, which the UI reports as a dead kernel
      # while the notebook is simply thinking.  A notebook that loads a large
      # CSV or a dataset upload from the browser needs more than the 1 M nginx
      # default for PUT bodies.
      "lab.minnecker.com" = {
        forceSSL = true;
        sslCertificate = "/var/lib/secrets/ssl/minnecker.com/fullchain.pem";
        sslCertificateKey = "/var/lib/secrets/ssl/minnecker.com/key.pem";
        locations."/" = {
          proxyPass = "http://jupyter";
          extraConfig = ''
            proxy_set_header Host $host;
            proxy_set_header X-Real-IP $remote_addr;
            proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
            proxy_set_header X-Forwarded-Proto $scheme;
            proxy_http_version 1.1;
            proxy_set_header Upgrade $http_upgrade;
            proxy_set_header Connection $connection_upgrade;
            proxy_read_timeout 3600s;
            proxy_send_timeout 3600s;
            error_log /var/log/nginx/lab.error.log;
          '';
        };
        extraConfig = ''
          charset utf-8;
          client_max_body_size 1024M;
        '';
      };

      # meet.minnecker.com (Jitsi Meet Proxy)
      "meet.minnecker.com" = {
        forceSSL = true;
        sslCertificate = "/var/lib/secrets/ssl/minnecker.com/fullchain.pem";
        sslCertificateKey = "/var/lib/secrets/ssl/minnecker.com/key.pem";
        locations."/" = {
          proxyPass = "http://jitsi";
          extraConfig = ''
            proxy_set_header Host $host;
            proxy_set_header X-Real-IP $remote_addr;
            proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
            proxy_set_header X-Forwarded-Proto $scheme;
            proxy_http_version 1.1;
            proxy_set_header Upgrade $http_upgrade;
            proxy_set_header Connection $connection_upgrade;
          '';
        };
        extraConfig = ''
          charset utf-8;
          client_max_body_size 500M;
        '';
      };

      # livekit.minnecker.com (LiveKit SFU WebSocket proxy for Element X VoIP)
      "livekit.minnecker.com" = {
        forceSSL = true;
        sslCertificate = "/var/lib/secrets/ssl/minnecker.com/fullchain.pem";
        sslCertificateKey = "/var/lib/secrets/ssl/minnecker.com/key.pem";
        locations."/jwt/" = {
          proxyPass = "http://127.0.0.1:8082/";
          extraConfig = ''
            proxy_set_header Host $host;
            proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
            proxy_set_header X-Forwarded-Proto $scheme;
          '';
        };
        locations."/" = {
          proxyPass = "http://127.0.0.1:7880";
          proxyWebsockets = true;
          extraConfig = ''
            proxy_set_header Host $host;
            proxy_set_header X-Real-IP $remote_addr;
            proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
            proxy_set_header X-Forwarded-Proto $scheme;
            proxy_read_timeout 86400;
          '';
        };
        extraConfig = ''
          charset utf-8;
          client_max_body_size 64M;
        '';
      };

      # www.minnecker.com / minnecker.com
      "www.minnecker.com" = {
        serverAliases = [ "minnecker.com" ];
        forceSSL = true;
        sslCertificate = "/var/lib/secrets/ssl/minnecker.com/fullchain.pem";
        sslCertificateKey = "/var/lib/secrets/ssl/minnecker.com/key.pem";
        root = "/usr/share/webapps/www.minnecker.com";
        locations."/.well-known/matrix/server" = {
          extraConfig = "default_type application/json; return 200 '{ \"m.server\": \"matrix.minnecker.com:443\" }';";
        };
        # BIMI logo (pre-VMC stub). Referenced by default._bimi.
        # Exact-match location (not prefix) so the alias can't be traversed,
        # and use expires instead of add_header so the parent-level headers
        # (x-frame-options, x-content-type-options, x-xss-protection, ...)
        # are not dropped by a nested add_header.
        locations."= /bimi-logo.svg" = {
          alias = "${./bimi-logo.svg}";
          extraConfig = ''
            default_type image/svg+xml;
            expires 1d;
          '';
        };
        locations."/.well-known/matrix/client" = {
          extraConfig = ''
            default_type application/json;
            return 200 '{"m.homeserver":{"base_url":"https://matrix.minnecker.com"},"m.turn_servers":[{"uris":["turn:turn.minnecker.com:3478?transport=udp","turns:turn.minnecker.com:5349?transport=tcp"],"username":"","password":""}],"org.matrix.msc4143.rtc_foci":[{"type":"livekit","livekit_service_url":"https://livekit.minnecker.com/jwt"}]}';
          '';
        };
        locations."/api/whatsapp/webhook" = {
          proxyPass = "http://192.168.1.196:8002";
          extraConfig = ''
            proxy_set_header Host $host;
            proxy_set_header X-Real-IP $remote_addr;
            proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
            proxy_set_header X-Forwarded-Proto $scheme;
            proxy_max_temp_file_size 0;
            client_max_body_size 10m;
            proxy_buffering off;
          '';
        };
        extraConfig = ''
          charset utf-8;
          client_max_body_size 100M;
          expires 1m;
          index home.html index.html;

          add_header Access-Control-Allow-Origin "*" always;
          add_header Referrer-Policy "no-referrer" always;
          add_header X-Content-Type-Options "nosniff" always;
          add_header X-Frame-Options "SAMEORIGIN" always;
          add_header X-Permitted-Cross-Domain-Policies "none" always;
          add_header X-XSS-Protection "1; mode=block" always;
          add_header Strict-Transport-Security "max-age=31536000; includeSubDomains" always;

          # gzip settings matching original configuration
          gzip on;
          gzip_vary on;
          gzip_comp_level 9;
          gzip_min_length 256;
          gzip_proxied expired no-cache no-store private no_last_modified no_etag auth;
          gzip_types application/atom+xml application/javascript application/json application/ld+json application/manifest+json application/rss+xml application/vnd.geo+json application/vnd.ms-fontobject application/x-font-ttf application/x-web-app-manifest+json application/xhtml+xml application/xml font/opentype image/bmp image/svg+xml image/x-icon text/cache-manifest text/css text/plain text/vcard text/vnd.rim.location.xloc text/vtt text/x-component text/x-cross-domain-policy;
        '';
      };
    };

    # Mail proxy removed: clients now connect directly to nixmail (Dovecot/
    # Postfix) via host-level port forwarding. The nginx mail proxy could not
    # pass XOAUTH2 through to Dovecot (it converts all auth to IMAP LOGIN /
    # SMTP AUTH PLAIN when re-authenticating to the backend), which blocked
    # OAuth2-based mail authentication. Dovecot and Postfix now handle TLS
    # and all auth mechanisms (XOAUTH2 + PLAIN) directly.
  };

  # 3b. WireGuard-over-WebSocket fallback (wstunnel)
  #
  # nginx terminates TLS for identity.minnecker.com (vhost above) and proxies
  # the websocket to this plain ws listener; wstunnel then forwards UDP to the
  # WireGuard listener on nixwireguard (CT 100).
  #
  # `restrict-to` is the important line: it pins this box to exactly one
  # destination. Without it wstunnel is an open relay into the internal
  # networks. nixwireguard itself is not touched here -- see AGENTS.md.
  #
  # Nothing in this block is a secret. The websocket path prefix is
  # obfuscation only; what actually protects the tunnel is `restrict-to`
  # plus WireGuard's own key authentication, since an unauthenticated peer
  # cannot do anything useful against port 51820.
  services.wstunnel = {
    enable = true;
    servers.wireguard = {
      listen = {
        host = "127.0.0.1";
        port = 8470;
        # nginx does TLS; wstunnel speaks plain websocket on loopback.
        enableHTTPS = false;
      };
      settings = {
        restrict-to = [
          {
            host = "10.10.10.5";
            port = 51820;
          }
        ];
      };
    };
  };

  # 4. Roundcube Webmail Service Configuration
  services.roundcube = {
    enable = true;
    hostName = "mail.minnecker.com";

    # The NixOS module only supports plugins shipped with Roundcube. Wrap the
    # stock package and add our small ManageSieve master-auth plugin plus the
    # RCMCardDAV plugin (Nextcloud contacts sync), including its admin config.
    package = pkgs.runCommand "roundcube-with-plugins" { } ''
      cp -r ${pkgs.roundcube}/. $out/
      chmod -R u+w $out/plugins
      mkdir -p $out/plugins/sieve_master
      cp ${./sieve_master.php} $out/plugins/sieve_master/sieve_master.php
      cp -r ${pkgs.roundcubePlugins.carddav}/plugins/carddav $out/plugins/carddav
      chmod -R u+w $out/plugins/carddav
      # markasjunk receives the affected UIDs from the server but its JS
      # discarded them and relied on the current message-list selection.
      # Clicking Spam while viewing a message therefore learned it in rspamd
      # but did not move it. Pass the UIDs through to move_messages().
      sed -i 's/this\.move_messages(mbox);/this.move_messages(mbox, null, uids);/' \
        $out/plugins/markasjunk/markasjunk.js
      sed -i 's/this\.move_messages(a):/this.move_messages(a,null,n):/' \
        $out/plugins/markasjunk/markasjunk.min.js
      # Fail the build instead of silently shipping the old behaviour if a
      # Roundcube upgrade changes the plugin source or minifier output.
      grep -qF 'this.move_messages(mbox, null, uids);' \
        $out/plugins/markasjunk/markasjunk.js || {
          echo "ERROR: markasjunk.js patch did not apply; review the upstream plugin" >&2
          exit 1
        }
      grep -qF 'this.move_messages(a,null,n):' \
        $out/plugins/markasjunk/markasjunk.min.js || {
          echo "ERROR: markasjunk.min.js patch did not apply; review the upstream plugin" >&2
          exit 1
        }
      cat > $out/plugins/carddav/config.inc.php <<'PHP'
      <?php
      // OAuth2 logins have no IMAP password, so the default "encrypted"
      // password store (which derives its key from the login password)
      // cannot be used. Encrypt CardDAV app passwords with des_key instead.
      $prefs['_GLOBAL']['pwstore_scheme'] = 'des_key';

      // Nextcloud (nixnginx, same host) address books. Nextcloud user ids are
      // the full mail address, so %u maps 1:1. Users only have to add their
      // Nextcloud *app password* (Settings -> Security -> App passwords) once
      // in Settings -> Preferences -> CardDAV; the account fields are prefilled.
      $prefs['nextcloud'] = [
          'accountname'           => 'Nextcloud',
          'username'              => '%u',
          'password'              => "",
          'discovery_url'         => 'https://cloud.minnecker.com/remote.php/dav/addressbooks/users/%u/',
          'preemptive_basic_auth' => true,
          'name'                  => 'Nextcloud Kontakte',
          'active'                => true,
          'readonly'              => false,
          'refresh_time'          => '00:15:00',
          'fixed'                 => [ 'accountname', 'username', 'discovery_url', 'preemptive_basic_auth', 'ssl_noverify' ],
      ];

      // Use the writeable Nextcloud "Contacts" book as Roundcube's default
      // address book and as target for auto-collected recipients/senders.
      $prefs['_GLOBAL']['default_addressbook'] = [
          'preset'   => 'nextcloud',
          'matchurl' => '#/contacts/?$#',
      ];
      $prefs['_GLOBAL']['collected_recipients'] = [
          'preset'   => 'nextcloud',
          'matchurl' => '#/contacts/?$#',
      ];
      $prefs['_GLOBAL']['collected_senders'] = [
          'preset'   => 'nextcloud',
          'matchurl' => '#/contacts/?$#',
      ];
      PHP
    '';
    configureNginx = false;

    # We do not run a local database, it resides on nixpostgres
    database = {
      host = "nixpostgres";
      passwordFile = "/var/lib/roundcube/pgpass";
    };

    # Inject variables dynamically at runtime from external secrets file (not in nix store)
    extraConfig = ''
      // Load database credentials from the shared Postgres secrets mount
      $db_password = rtrim(file_get_contents('/var/lib/secrets/postgres/roundcube/db-password'));
      $config['db_dsnw'] = "pgsql://roundcube:$db_password@nixpostgres/roundcube";

      // Load session encryption key from mounted secrets
      $des_key = rtrim(file_get_contents('/var/lib/secrets/nginx/roundcube-des-key.txt'));
      $config['des_key'] = $des_key;

      // Use the public mail hostname so Roundcube's STARTTLS verification
      // matches the *.minnecker.com certificate (connecting to the bare
      // "nixmail" name fails with a peer-name mismatch). hosts.nix maps
      // mx.minnecker.com to nixmail internally.
      $config['imap_host'] = 'mx.minnecker.com:143';
      $config['smtp_host'] = 'mx.minnecker.com:587';
      $config['auto_create_user'] = true;
      $config['product_name'] = 'Mail';
      $config['language'] = 'de_DE';
      $config['prefer_html'] = false;
      $config['draft_autosave'] = 60;
      $config['mime_param_folding'] = 0;
      $config['max_message_size'] = "2G";

      // OAuth2 / OIDC login via Kanidm. Roundcube 1.6+ has built-in
      // OAuth2 support (no plugin): users click "Login with Kanidm",
      // authenticate in the browser (with MFA), and Roundcube receives an
      // access token it then uses to bind to Dovecot via XOAUTH2 — so
      // webmail needs no POSIX password.
      //
      // Uses the SAME 'mail' OAuth2 client as desktop/mobile mail apps
      // (public, PKCE, no client_secret). Kanidm's userinfo endpoint is
      // per-client, so all tokens Dovecot validates must come from the same
      // client. Dovecot's oauth2 passdb points at /oauth2/openid/mail/userinfo.
      $config['oauth_provider']      = 'generic';
      $config['oauth_provider_name'] = 'Kanidm';
      $config['oauth_client_id']     = 'mail';
      $config['oauth_client_secret'] = 'none';
      // OIDC discovery — Kanidm serves a per-client .well-known document
      // that supplies auth/token/userinfo/jwks endpoints.
      $config['oauth_config_uri']    = 'https://idm.minnecker.com/oauth2/openid/mail/.well-known/openid-configuration';
      $config['oauth_scope']         = 'openid email profile';
      // Resolve the IMAP username from the userinfo `email` claim — must
      // match Dovecot's oauth2 username_attribute (also `email`).
      $config['oauth_identity_fields'] = ['email'];
      // Send users straight to Kanidm SSO on the login page.
      $config['oauth_login_redirect'] = true;
      // Explicit XOAUTH2 — Dovecot advertises this mechanism; don't rely on
      // Roundcube's auto-selection ('OAUTH' default may pick OAUTHBEARER
      // which Dovecot also supports but the format can differ).
      $config['oauth_auth_type'] = 'XOAUTH2';
      // Cache discovery/JWKS in the Roundcube DB (avoids re-fetching on
      // every login; required/recommended when oauth_config_uri is set).
      $config['oauth_cache']     = 'db';
      $config['oauth_cache_ttl'] = 600;

      // Enigma PGP: writable GnuPG homedir. gnupg is added to the PHP-FPM
      // service PATH and the directory is created by tmpfiles in
      // nixnginx/configuration.nix.
      $config['enigma_pgp_homedir'] = '/var/lib/roundcube/enigma';

      // Mark as spam/ham -> move + learn into rspamd Bayes. rspamc is
      // installed system-wide in nixnginx and reaches the rspamd controller
      // on the internal nixmail address (secure_ip includes nixnginx, so the
      // write endpoints need no controller password).
      $config['markasjunk_learning_driver'] = 'cmd_learn';
      $config['markasjunk_spam_mbox'] = 'Junk';
      $config['markasjunk_ham_mbox'] = 'INBOX';
      $config['markasjunk_spam_cmd'] = '/run/current-system/sw/bin/rspamc -h [fd01::13]:11334 learn_spam %f';
      $config['markasjunk_ham_cmd'] = '/run/current-system/sw/bin/rspamc -h [fd01::13]:11334 learn_ham %f';
      $config['markasjunk_move_spam'] = true;
      $config['markasjunk_move_ham'] = true;

      // ManageSieve via the Dovecot master user. Net_Sieve has no XOAUTH2,
      // so the plugin authenticates as sieveadmin with a master password
      // read from the shared secrets mount and acts as the logged-in user.
      $config['managesieve_host'] = 'tls://mx.minnecker.com:4190';
      $config['managesieve_auth_type'] = 'PLAIN';
      $config['managesieve_auth_cid'] = 'sieveadmin';
      $config['managesieve_auth_pw'] = trim(@file_get_contents('/var/lib/secrets/ssl/minnecker.com/managesieve-master-password'));

    '';

    # Plugins used in original Roundcube installation.
    # enigma: configured with a writable PGP homedir and gnupg in the FPM path.
    # managesieve: uses the Dovecot master user above.
    # acl: shared mailbox permissions (eltern@/travel@ etc.).
    plugins = [
      "acl"
      "additional_message_headers"
      "attachment_reminder"
      "carddav"
      "enigma"
      "identity_select"
      "managesieve"
      "markasjunk"
      "sieve_master"
      "newmail_notifier"
      "show_additional_headers"
    ];
  };

  services.phpfpm.pools.roundcube.settings."php_admin_value[open_basedir]" =
    "/nix/store:/var/lib/roundcube:/var/lib/php:/var/lib/secrets:/tmp:/run:/dev/null:/etc:/proc";

  # 5. Nextcloud Service Configuration
  services.nextcloud = {
    enable = true;
    hostName = "cloud.minnecker.com";
    # 34 (EOL of 33 is 2027-02-28). Nextcloud must be upgraded one major at a
    # time, so this is 33 -> 34 and not 33 -> 35; apps come from the matching
    # nextcloud34Packages set below.
    package = pkgs.nextcloud34;

    datadir = "/var/lib/nextcloud-data";

    maxUploadSize = "6G";

    # Served over HTTPS by nginx → module injects the HSTS
    # (Strict-Transport-Security) header that the security check expects.
    https = true;

    # We do not run a local database, it resides on nixpostgres
    database.createLocally = false;

    config = {
      dbtype = "pgsql";
      dbhost = "nixpostgres";
      dbname = "nextcloud";
      dbuser = "nextcloud";
      dbpassFile = "/var/lib/secrets/postgres/nextcloud/db-password";
      # adminpassFile and adminuser are gone on nixos-26.11 (the module asserts
      # that they no longer have any effect). They were already dead here: the
      # module's nextcloud-setup unit is replaced wholesale below
      # (serviceConfig.ExecStart = lib.mkForce nextcloud-setup-script), and that
      # script runs `occ maintenance:install --admin-user admin --admin-pass
      # "$ADMINPASS"` from the unit's injected adminpass credential. Dropping
      # the two options therefore changes nothing on either channel — the
      # password still comes from the same file, just not through the module.
      # The secret file itself stays where it is, since the credential unit
      # reads it by path.
      #
      # adminuser still has to be mentioned once: on 26.05 the two options are
      # validated as a pair and adminuser defaults to "admin", so deleting only
      # adminpassFile trips "if adminpassFile is null, adminuser must be null as
      # well". Null disables the module's initial-admin creation, which is what
      # we want anyway given the setup unit is overridden below. On 26.11 it is
      # a removed option where even a null definition asserts, hence mkIf: for a
      # plain nullable option a false condition just drops the definition and
      # lets the default stand. An option-presence probe cannot be used here —
      # mkRemovedOptionModule still declares the removed name, so
      # `options...config ? adminuser` is true on both channels.
      adminuser = lib.mkIf (lib.versionOlder lib.version "26.11") null;

      # Primary file storage on the internal Garage S3 bucket
      # (CT 104 -> 192.168.1.132).  User file *content* lives in the bucket
      # under the key urn:oid:<oc_filecache.fileid>, which is what
      # OC\Files\ObjectStore\ObjectStoreStorage::getURN() derives from the
      # default objectPrefix; homes are then served by
      # OC\Files\Mount\ObjectHomeMountProvider (storage id
      # "object::user:<uid>") instead of OC\Files\Mount\LocalHomeMountProvider
      # ("home::<uid>").  The datadir keeps only config/, appdata/ (previews,
      # avatars, DAV) and scratch, so it no longer needs shared storage.
      #
      # Bucket, key id, endpoint and region are non-secret identifiers; the
      # secret key is loaded at service start via LoadCredential=s3_secret
      # (the module hands runtimeSystemdCredentials to the phpfpm pool, cron
      # and setup units) and read by nix_read_secret(), so it never ends up in
      # the Nix store.  The access key id has no file equivalent in this
      # module and is useless without the secret.
      #
      # Flipping this on changes which storage id Nextcloud resolves for every
      # user, so it must land in the same maintenance window as
      # nixnginx/maintenance/remap-objectstore.sql (see README.md): enabling it
      # before the rows are remapped makes existing files temporarily
      # invisible, which is why the pre-migration pg_dump is the rollback.
      objectstore.s3 = {
        enable = true;
        bucket = "nextcloud";
        key = "GK3456a6057a197119dfce5aae";
        secretFile = "/var/lib/secrets/s3/nextcloud/secret-key";
        hostname = "192.168.1.132";
        port = 3900;
        useSsl = false;
        region = "garage";
        # Garage is addressed as http://host/bucket, not bucket.host.
        usePathStyle = true;
      };
    };

    settings = {
      # Declare the local proxy as trusted, and crucially set
      # forwarded_for_headers to an EMPTY array. Nextcloud otherwise defaults
      # to reading HTTP_X_FORWARDED_FOR from trusted proxies; since this edge
      # does not append its own X-Forwarded-For, that default would let
      # clients spoof the IP Nextcloud sees (ban evasion) or collapse many
      # clients onto one value — the false "too many failed attempts" lockouts
      # Nextcloud suffered in the past. With an empty array, brute-force
      # protection and the audit log key solely off REMOTE_ADDR.
      trusted_proxies = [ "127.0.0.1" "::1" ];
      forwarded_for_headers = [ ];
      overwriteprotocol = "https";

      # File-based logging so the log viewer works in the web admin UI
      # (the module default of "syslog" disables it).
      log_type = "file";

      # Run the maintenance window (daily background jobs) at 02:00 local
      # time to avoid resource-heavy tasks during normal usage hours.
      maintenance_window_start = 2;

      # idm.minnecker.com resolves to this host's own IP (10.20.20.14) via
      # networking.extraHosts, to dodge the hairpin-NAT self-reference
      # described in configuration.nix. Nextcloud's Guzzle HTTP client
      # (used by user_oidc to fetch the OIDC discovery/JWKS documents)
      # treats any RFC1918 destination as a private address and blocks it
      # (OC\Http\Client\DnsPinMiddleware → "violates local access rules"),
      # which surfaces at login as "Could not reach the provider". This
      # flag explicitly permits local-remote calls so the OIDC flow can
      # reach the IdP through the local nginx listener.
      allow_local_remote_servers = true;

      # Redis for session caching and distributed locking, provided by
      # nixpostgres on the container LAN. Host and port go into config.php
      # via settings; the password is injected via secretFile to avoid
      # being baked into the world-readable Nix store.
      "memcache.distributed" = ''\OC\Memcache\Redis'';
      "memcache.locking" = ''\OC\Memcache\Redis'';
      redis = {
        host = "nixpostgres";
        port = 6379;
      };
    };

    configureRedis = false;

    # Raised above the security-check threshold of 8. The interned strings
    # buffer is carved out of the opcache shared-memory segment, so
    # memory_consumption must be raised alongside it — with the module
    # default of 128M a 128M buffer leaves no room for the code cache and
    # php-fpm aborts at startup with "insufficient shared memory".
    phpOptions = {
      "opcache.interned_strings_buffer" = "128";
      "opcache.memory_consumption" = "512";
      memory_limit = lib.mkForce "512M";
    };

    poolSettings = {
      "pm" = "dynamic";
      "pm.max_children" = "16";
      "pm.start_servers" = "4";
      "pm.min_spare_servers" = "2";
      "pm.max_spare_servers" = "6";
      "pm.max_requests" = "500";
      "pm.status_path" = "/status";
      "php_admin_value[open_basedir]" = "/nix/store:/var/lib/nextcloud:/var/lib/nextcloud-data:/var/lib/php:/tmp:/run:/dev/null:/etc:/proc";
    };

    # configureRedis adds a local Unix-socket Redis (conflicts with our
    # remote nixpostgres Redis), so we load the PHP Redis extension
    # manually instead.
    phpExtraExtensions = allPkgs: [ allPkgs.redis ];

    # Redis password injected via JSON secret file generated at boot
    # from the shared host-disk mount. Must not go through settings because
    # that would land it in the Nix store.
    secretFile = "/run/nextcloud-redis-secrets.json";

    # Install the OIDC client application
    extraAppsEnable = true;
    extraApps = {
      inherit (pkgs.nextcloud34Packages.apps) user_oidc calendar contacts;
    };
  };

  # The default nextcloud-setup runs "occ app:enable" which fails because
  # the Nextcloud webroot lives in the read-only Nix store. Override with a
  # minimal setup that skips app:enable — user_oidc is already installed via
  # extraApps and is enabled by nextcloud-setup-oidc on first boot.
  #
  # We explicitly LoadCredential the same secrets so credential-passing works
  # exactly like the module-generated unit.
  systemd.services.nextcloud-setup.unitConfig = { };
  systemd.services.nextcloud-setup = {
    serviceConfig.LoadCredential = [
      "dbpass:${config.services.nextcloud.config.dbpassFile}"
      # The path is spelled out rather than read back from the option: the
      # module removed config.adminpassFile on nixos-26.11, and this unit is the
      # only thing that ever used it (the setup script above reads the
      # credential, not the module). Keep the two paths in sync by hand.
      "adminpass:/var/lib/secrets/nginx/nextcloud-admin-password.txt"
    ];
    serviceConfig.ExecStart = lib.mkForce nextcloud-setup-script;
    serviceConfig.TimeoutStopSec = "30s";
    serviceConfig.TimeoutStartSec = "300s";
    serviceConfig.KillMode = "mixed";
    serviceConfig.KillSignal = "SIGINT";
  };

  # Auto-configure Nextcloud OIDC client registration on service start.
  #
  # Registration fetches the OIDC discovery document from idm.minnecker.com,
  # which is only reachable once networking + DNS are fully up. The service is
  # therefore allowed to retry: a failed registration exits non-zero and
  # systemd restarts it (Restart=on-failure) until it succeeds. Once the
  # provider exists the idempotency probe below exits 0 immediately, so
  # rebuilds and reboots of an already-configured instance succeed cleanly
  # instead of failing and restart-looping.
  systemd.services.nextcloud-setup-oidc = {
    description = "Configure Nextcloud OIDC Provider";
    after = [ "network-online.target" "nextcloud-setup.service" ];
    wants = [ "network-online.target" ];
    wantedBy = [ "multi-user.target" ];

    # curl probes the IdP discovery endpoint; coreutils provides cat.
    path = [ pkgs.curl pkgs.coreutils ];

    startLimitBurst = 10;
    startLimitIntervalSec = 300;

    serviceConfig = {
      Type = "oneshot";
      User = "root";
      Group = "root";
      Restart = "on-failure";
      RestartSec = 10;
    };

    serviceConfig.ExecStart = pkgs.writeShellScript "nextcloud-setup-oidc" ''
      set -euo pipefail
      occ="${config.services.nextcloud.occ}/bin/nextcloud-occ"
      discovery="https://idm.minnecker.com/oauth2/openid/nextcloud/.well-known/openid-configuration"
      secret_file="/var/lib/secrets/oauth2/nextcloud/secret"
      provider="kanidm"

      # A failed occ upgrade in nextcloud-setup leaves maintenance mode on
      # and no app commands loaded, which also breaks the probe below. The
      # instance must come up out of maintenance; this mirrors the clear in
      # nextcloud-setup and covers case where that unit wasn't restarted.
      $occ maintenance:mode --off 2>/dev/null || true

      # Idempotency guard: `user_oidc:provider <id>` (no options) returns 0
      # when the provider exists and 255 when it doesn't. Once registered,
      # everything this service does is already in place, so succeed quietly
      # instead of failing/restart-looping on every rebuild. Any other exit
      # code (DB down, app command not registered) falls through to the full
      # registration path below, which logs visibly and retries.
      set +e
      $occ user_oidc:provider "$provider" >/dev/null 2>&1
      probe_rc=$?
      set -e
      if [ "$probe_rc" -eq 0 ]; then
        echo "user_oidc provider '$provider' already registered — nothing to do."
        exit 0
      fi

      # First-boot dependencies: the OAuth2 secrets mount and the IdP
      # discovery endpoint. Bail non-zero so Restart=on-failure retries.
      if [ ! -s "$secret_file" ]; then
        echo "Error: $secret_file missing or empty (OAuth2 secrets mount not ready). Retrying." >&2
        exit 1
      fi

      if ! curl -fsS --max-time 10 "$discovery" >/dev/null; then
        echo "Error: IdM discovery endpoint unreachable at $discovery. Retrying." >&2
        exit 1
      fi

      # user_oidc is installed via extraApps into the read-only Nix store;
      # occ app:enable can fail here, but enabled-state lives in the DB and
      # the app only needs enabling the first time. Log the failure and keep
      # going — the provider command below fails loudly if the app really is
      # disabled (its commands then aren't registered).
      set +e
      enable_out=$($occ app:enable user_oidc 2>&1)
      enable_rc=$?
      set -e
      if [ "$enable_rc" -ne 0 ]; then
        echo "Warning: occ app:enable user_oidc failed (rc=$enable_rc): $enable_out" >&2
      fi

      # Make OIDC the default login method: hides the local login form and
      # auto-redirects to the IdP. Admins can still reach the native form via
      # https://cloud.minnecker.com/login?direct=1 as an escape hatch.
      $occ config:app:set --value=0 user_oidc allow_multiple_user_backends

      client_secret=$(cat "$secret_file")

      set +e
      provider_out=$($occ user_oidc:provider "$provider" \
        --clientid="nextcloud" \
        --clientsecret="$client_secret" \
        --discoveryuri="$discovery" \
        --scope="openid email profile" \
        --mapping-uid="preferred_username" \
        --unique-uid=1 \
        --mapping-groups="groups" \
        --group-provisioning=1 2>&1)
      provider_rc=$?
      set -e
      if [ "$provider_rc" -ne 0 ]; then
        echo "Error: occ user_oidc:provider failed (rc=$provider_rc):" >&2
        echo "$provider_out" >&2
        exit 1
      fi
      echo "Kanidm OIDC provider registered/updated."
    '';
  };

  # Auto-provision the bearer token for the kie.minnecker.com LLM proxy gate.
  #
  # /var/lib/secrets/nginx is a read-only bind mount on this container, so the
  # token lives in a writable state dir (/var/lib/kie-proxy). Generated once
  # with openssl on first boot and persisted across restarts. The oneshot also
  # (re)generates an nginx map snippet (nginx-map.conf) that maps the
  # client's Authorization header to $kie_token_ok (1 = match, 0 = deny);
  # this is included from commonHttpConfig. Both files are root:root 0600
  # since the nginx master (root) reads them at config parse time. Coupled
  # to nginx.service (partOf + bindsTo) so it re-runs on every (re)start.
  systemd.services.kie-proxy-token = {
    description = "Provision kie.minnecker.com proxy token + nginx map snippet";
    wantedBy = [ "nginx.service" ];
    before = [ "nginx.service" ];
    partOf = [ "nginx.service" ];
    bindsTo = [ "nginx.service" ];
    serviceConfig.Type = "oneshot";
    path = [ pkgs.openssl pkgs.coreutils ];
    script = ''
      set -euo pipefail
      d=/var/lib/kie-proxy
      install -d -m 750 -o root -g nginx "$d"
      f="$d/token"
      mapf="$d/nginx-map.conf"

      if [ ! -s "$f" ]; then
        echo "Generating new kie proxy token..."
        token=$(openssl rand -hex 32)
      else
        echo "kie proxy token already present — keeping it."
        token=$(cat "$f")
      fi

      # Write the token file (idempotent — never overwrite an existing one).
      # root:nginx 640 so the nginx master can read it but no other user.
      ( umask 027
        printf '%s\n' "$token" > "$f"
      )
      chmod 640 "$f"
      chown root:nginx "$f"

      # Always (re)generate the map snippet from the current token so it
      # stays in sync if the token file was manually rotated. root:nginx 640
      # so the nginx master (and pre-start config test) can read it.
      cat > "$mapf" <<EOF
      map \$http_authorization \$kie_token_ok {
          default 0;
          "Bearer $token" 1;
      }
      EOF
      chmod 640 "$mapf"
      chown root:nginx "$mapf"
    '';
  };

  # Auto-generate the .pgpass file for Roundcube in its writeable StateDirectory
  # to bypass permission issues with the read-only mounted secrets directory.
  systemd.services.roundcube-setup = {
    preStart = ''
      if [ -f /var/lib/secrets/postgres/roundcube/db-password ]; then
        password=$(cat /var/lib/secrets/postgres/roundcube/db-password)
        echo "*:*:*:roundcube:$password" > /var/lib/roundcube/pgpass
        chmod 600 /var/lib/roundcube/pgpass
      else
        echo "Error: /var/lib/secrets/postgres/roundcube/db-password not found!"
        exit 1
      fi
    '';
  };

  # Generate Nextcloud Redis secrets JSON file from the password provisioned
  # on nixpostgres (shared via the host-disk bind mount). This oneshot runs before
  # nextcloud-setup so the secretFile is present when config.php is written.
  systemd.services.nextcloud-redis-secrets = {
    description = "Generate Nextcloud Redis secrets from the shared password file";
    wantedBy = [ "nextcloud-setup.service" ];
    before = [ "nextcloud-setup.service" ];
    serviceConfig = {
      Type = "oneshot";
      User = "root";
    };
    script = ''
      set -euo pipefail
      pwf="/var/lib/secrets/redis/nextcloud-password"
      if [ ! -f "$pwf" ]; then
        echo "Error: $pwf not found — secrets mount missing or password not provisioned yet" >&2
        exit 1
      fi
      pw=$(cat "$pwf")
      printf '{"redis":{"password":"%s"}}' "$pw" > /run/nextcloud-redis-secrets.json
      chmod 644 /run/nextcloud-redis-secrets.json
    '';
  };

  # Coturn TURN/STUN server for Matrix VoIP (Element X voice/video calls).
  #
  # Uses the same TLS certificates as nginx (shared ACME wildcard certs).
  # Auth is HMAC-based (REST API): Synapse generates short-lived credentials
  # for clients using the shared secret. The secret is generated at
  # activation time and mirrored to the host secrets share at
  # /var/lib/secrets/coturn/shared-secret (a Proxmox bind mount, see README) so
  # nixmatrix can read it.
  services.coturn = {
    enable = true;
    listening-ips = [ "::" ];
    listening-port = 3478;
    tls-listening-port = 5349;
    realm = "turn.minnecker.com";
    lt-cred-mech = true;
    use-auth-secret = true;
    static-auth-secret-file = "/var/lib/coturn/shared-secret";
    cert = "/var/lib/secrets/ssl/minnecker.com/fullchain.pem";
    pkey = "/var/lib/secrets/ssl/minnecker.com/key.pem";
    min-port = 49152;
    max-port = 65535;
    secure-stun = true;
    no-cli = true;
    extraConfig = ''
      no-multicast-peers
      denied-peer-ip=0.0.0.0-0.255.255.255
      denied-peer-ip=10.0.0.0-10.255.255.255
      denied-peer-ip=127.0.0.0-127.255.255.255
      denied-peer-ip=169.254.0.0-169.254.255.255
      denied-peer-ip=172.16.0.0-172.31.255.255
      denied-peer-ip=192.168.0.0-192.168.255.255
      denied-peer-ip=::1
      denied-peer-ip=fc00::-fdff:ffff:ffff:ffff:ffff:ffff:ffff:ffff
      denied-peer-ip=fe80::-febf:ffff:ffff:ffff:ffff:ffff:ffff:ffff
    '';
  };

  # LiveKit SFU — required by Element X/Element Call for MatrixRTC VoIP.
  # WebSocket signaling proxied through nginx; UDP media ports forwarded
  # by host routing.  Uses Redis on nixpostgres for session coordination.
  services.livekit = {
    enable = true;
    openFirewall = false;
    redis.createLocally = false;
    settings = {
      port = 7880;
      redis.address = "nixpostgres:6379";
      rtc = {
        port_range_start = 40000;
        port_range_end = 41000;
        # Advertise the public IP for RTC media so clients on other networks
        # can reach the SFU through the host DNAT (uses STUN to detect it).
        use_external_ip = true;
      };
    };
    keyFile = "/var/lib/livekit/keys.yaml";
  };

  # Inject the Redis password at runtime — the livekit module generates a
  # config in the read-only Nix store, so we build our own at /run/ with
  # the password from the shared host-disk mount and point ExecStart at it.
  systemd.services.livekit = {
    serviceConfig.RuntimeDirectory = "livekit";
    serviceConfig.SupplementaryGroups = [ "livekit-keys" ];
    preStart = ''
      set -euo pipefail
      REDIS_PW=$(cat /var/lib/secrets/redis/nextcloud-password)
      cat > /run/livekit/config.json <<EOF
      {
        "port": 7880,
        "redis": {
          "address": "nixpostgres:6379",
          "password": "$REDIS_PW"
        },
        "rtc": {
          "port_range_start": 40000,
          "port_range_end": 41000,
          "use_external_ip": true
        },
        "room": {
          "auto_create": false
        }
      }
      EOF
      chmod 600 /run/livekit/config.json
    '';
    serviceConfig.ExecStart = lib.mkForce [
      "${pkgs.livekit}/bin/livekit-server --config=/run/livekit/config.json --key-file=/var/lib/livekit/keys.yaml"
    ];
  };

  services.lk-jwt-service = {
    enable = true;
    port = 8082;
    livekitUrl = "wss://livekit.minnecker.com";
    keyFile = "/var/lib/livekit/keys.yaml";
  };

  systemd.services.lk-jwt-service.serviceConfig.SupplementaryGroups = [ "livekit-keys" ];

  # lk-jwt-service needs LIVEKIT_FULL_ACCESS_HOMESERVERS so local users can
  # trigger LiveKit room creation.  The nixpkgs module doesn't set it.
  systemd.services.lk-jwt-service.environment.LIVEKIT_FULL_ACCESS_HOMESERVERS = "minnecker.com";

  # Shared group so livekit and lk-jwt-service (dynamic users) can read the
  # key file via group permissions without it being world-readable.  Named
  # livekit-keys to avoid colliding with livekit's DynamicUser (which uses
  # the name "livekit").
  users.groups.livekit-keys = { };

  # Generate LiveKit API keys at activation time.  Shared by livekit and
  # lk-jwt-service (both point to the same keyFile).
  system.activationScripts.livekit-keys = ''
    install -d -m 755 /var/lib/livekit
    if [ ! -s /var/lib/livekit/keys.yaml ]; then
      secret=$(${pkgs.openssl}/bin/openssl rand -hex 32)
      printf 'lk-jwt-service: %s\n' "$secret" > /var/lib/livekit/keys.yaml
    fi
    chown root:livekit-keys /var/lib/livekit/keys.yaml
    chmod 640 /var/lib/livekit/keys.yaml
  '';

  # Generate the TURN shared secret at activation time — before any service
  # starts.  The coturn module's ExecStartPre (replace-secret) runs as the
  # coturn user, so the file must be readable by that user.
  system.activationScripts.coturn-secret = ''
    install -d -m 755 /var/lib/coturn
    if [ ! -s /var/lib/coturn/shared-secret ]; then
      ${pkgs.openssl}/bin/openssl rand -hex 32 > /var/lib/coturn/shared-secret
    fi
    chmod 644 /var/lib/coturn/shared-secret
    if [ -d /var/lib/secrets/coturn ]; then
      cp /var/lib/coturn/shared-secret /var/lib/secrets/coturn/shared-secret
      # The mirrored copy is read by nixmatrix's root-run
      # matrix-synapse-secrets-config unit.  Every container on this host
      # shares one uid mapping (0 -> 100000), so root *here* is the owner over
      # there and 0600 is enough.  Chowning this file to `coturn` — as the
      # local copy below is — would instead make it unreadable in nixmatrix
      # and silently replace Synapse's turn_shared_secret with PLACEHOLDER.
      chown root:root /var/lib/secrets/coturn/shared-secret
      chmod 600 /var/lib/secrets/coturn/shared-secret
    fi
    if id coturn >/dev/null 2>&1; then
      chown coturn:coturn /var/lib/coturn/shared-secret
      chmod 600 /var/lib/coturn/shared-secret
    fi
  '';

  # A renewed certificate is only useful once nginx picks it up. Because the
  # files change on a mount rather than through a local ACME unit, watch them
  # and reload on change; otherwise the edge keeps presenting the previous
  # certificate until the next restart and a successful renewal still ends in
  # an expired certificate in production.
  systemd.services.nginx-cert-reload = {
    description = "Reload nginx after a certificate rotation on the shared mount";
    after = [ "nginx.service" ];
    serviceConfig = {
      Type = "oneshot";
      # try-reload-or-restart so a rotation while nginx is down still lands.
      ExecStart = "${pkgs.systemd}/bin/systemctl try-reload-or-restart nginx.service";
    };
  };

  systemd.paths.nginx-cert-reload = {
    description = "Watch the certificate files nginx serves";
    wantedBy = [ "multi-user.target" ];
    # PathChanged fires on content or mtime change, which is what postRun's
    # `cp` produces — the containing directory is not touched.
    pathConfig.PathChanged = certFiles;
  };
}
