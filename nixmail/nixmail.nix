{ config, options, pkgs, lib, ... }:

let
  # Where parsedmarc reads its DMARC/TLS-RPT reports from.  Dovecot stores the
  # IMAP mailbox "Reports" as this hidden Maildir folder.
  reportsMaildir = "/var/vmail/minnecker.com/florian/maildir/.Reports";
  reportsUser = "florian@minnecker.com";

  # nixos-26.11 restructured the CrowdSec module. The config.yaml content moved
  # wholesale under services.crowdsec.settings.config (a freeform submodule that
  # is what actually gets rendered to config.yaml), acquisitions became
  # settings.acquisitions, and localConfig was removed outright.
  #
  # The option set is probed rather than the version because the rest of the
  # fleet is still on 26.05 and this container must stay able to roll its
  # channel back. `settings` is a submodule, so its sub-options are only
  # reachable through getSubOptions -- `options...settings ? config` is false on
  # both channels.
  crowdsecTyped =
    let t = options.services.crowdsec.settings.type;
    in (t ? getSubOptions) && (t.getSubOptions [ ]) ? config;

  # nixos-26.11 dropped services.parsedmarc.provision.elasticsearch (Elasticsearch
  # provisioning is gone in favour of OpenSearch). We only ever set it to false,
  # so on the new channel the line is simply not needed. It cannot be kept
  # "harmlessly": mkRemovedOptionModule still declares the old name, so a
  # presence test sees it on both channels -- the arrival of `opensearch` is the
  # only reliable discriminator.
  parsedmarcHasOpensearch = options.services.parsedmarc.provision ? opensearch;

  # parsedmarc config rendered from our own ini (the NixOS module's generated
  # ini + stock unit are unsuitable: they assume a DynamicUser and IMAP.
  # See the parsedmarc section below).
  parsedmarcIni = (pkgs.formats.ini { }).generate "parsedmarc.ini" {
    general = {
      save_aggregate = false;
      save_forensic = false;
    };
    maildir = {
      maildir_path = reportsMaildir;
      create = true;
    };
    # What happens to a report after it has been parsed.  parsedmarc reads
    # these keys ONLY from [mailbox] (cli.py: mailbox_config["delete"]); the
    # same key inside [maildir] is silently ignored -- which is why raw reports
    # were kept for months although this config asked for deletion, and why
    # they ended up in parsedmarc's archive folder.
    #
    # reports_folder deliberately stays at its default "INBOX": for the Maildir
    # input that means the root of maildir_path, i.e. our .Reports folder.
    mailbox = {
      delete = true;
    };
    # One human-readable digest per parsedmarc run, submitted to our own
    # loopback SMTP listener (no auth needed: loopback is in mynetworks and
    # the recipient is a local virtual address). The systemd timer below
    # runs parsedmarc once a day, so exactly one digest is sent per day.
    smtp = {
      host = "127.0.0.1";
      port = 587;
      ssl = false;
      skip_certificate_verification = true;
      user = "reports@minnecker.com";
      password = "";
      from = "reports@minnecker.com";
      to = "florian@minnecker.com";
      subject = "DMARC/TLS-RPT Tagesbericht";
    };
  };
in
{
  systemd.tmpfiles.rules = [
    "d /var/vmail 0770 dovecot dovecot - -"
    # CrowdSec GeoIP enrichment. DB-IP Lite is a free MaxMind-format
    # alternative to MaxMind GeoLite2 (which requires an account/license).
    "d /var/lib/crowdsec/state 0750 crowdsec crowdsec - -"
    "L+ /var/lib/crowdsec/state/GeoLite2-City.mmdb - - - - ${pkgs.dbip-city-lite}/share/dbip/dbip-city-lite.mmdb"
    "L+ /var/lib/crowdsec/state/GeoLite2-ASN.mmdb - - - - ${pkgs.dbip-asn-lite}/share/dbip/dbip-asn-lite.mmdb"
  ];

  # Generate Dovecot + Postfix LDAP config files from the shared mail
  # token (provisioned by nixidm's kanidm-mail-token service on every
  # Kanidm start).  Runs before dovecot and postfix so the files exist
  # at service startup.  The token file lives on the shared host-disk mount
  # and is refreshed automatically; this service just renders the
  # per-consumer config files from it.
  systemd.services.mail-ldap-config = {
    description = "Generate Dovecot/Postfix LDAP config from shared mail token";
    # NOTE: the NixOS dovecot2 module names its unit "dovecot" (not
    # "dovecot2"), see nixos/modules/services/mail/dovecot.nix.
    wantedBy = [ "dovecot.service" "postfix.service" ];
    before = [ "dovecot.service" "postfix.service" ];
    # No RemainAfterExit: the service must re-enter "inactive (dead)" after
    # running so the mail-ldap-config.path watcher can re-trigger it when the
    # shared token file rotates. Boot ordering is unaffected — `before`/`wantedBy`
    # govern the start transaction, not steady-state.
    serviceConfig = {
      Type = "oneshot";
    };
    script = ''
      set -euo pipefail

      TOKEN_FILE=/var/lib/secrets/mail/ldap/ldap-token
      DEST=/var/lib/secrets/mail

      # Wait for the token file to exist (nixidm may not have run yet
      # on a fresh boot after a Kanidm DB restore)
      for i in $(seq 1 30); do
        if [ -s "$TOKEN_FILE" ]; then
          break
        fi
        echo "Waiting for mail LDAP token..."
        sleep 2
      done
      if [ ! -s "$TOKEN_FILE" ]; then
        echo "ERROR: $TOKEN_FILE not found — start nixidm first." >&2
        exit 1
      fi

      TOKEN=$(cat "$TOKEN_FILE")
      mkdir -p "$DEST/dovecot" "$DEST/postfix"

      # 1. Dovecot LDAP password file
      printf '%s' "$TOKEN" > "$DEST/dovecot/ldap-password.txt"
      chmod 644 "$DEST/dovecot/ldap-password.txt"
      if id dovecot >/dev/null 2>&1; then
        chown "$(id -u dovecot):$(id -g dovecot)" "$DEST/dovecot/ldap-password.txt"
      fi

      # 2. Postfix LDAP query configuration files
      write_cf() {
        local name="$1" filter="$2" attr="$3" format="$4"
        {
          echo "server_host = ldaps://ldap:636"
          echo "search_base = dc=minnecker,dc=com"
          echo "query_filter = $filter"
          echo "result_attribute = $attr"
          [ -n "$format" ] && [ "$format" != "-" ] && echo "result_format = $format"
          echo "bind = yes"
          echo "bind_dn = dn=token"
          echo "bind_pw = $TOKEN"
          echo "version = 3"
          echo "tls_require_cert = no"
        } > "$DEST/postfix/$name"
        chmod 644 "$DEST/postfix/$name"
      }

      write_cf ldap-recipients.cf  '(&(mail=%s)(memberof=cn=mail_users,ou=groups,dc=minnecker,dc=com))' mail -
      write_cf ldap-aliases.cf     '(&(mail=%s)(memberof=cn=mail_users,ou=groups,dc=minnecker,dc=com))' uid '%s@minnecker.com'
      write_cf ldap-senders.cf      '(&(mail=%s)(memberof=cn=mail_users,ou=groups,dc=minnecker,dc=com))' uid -
      # Escape the asterisk: an LDAP filter value of *@domain is a wildcard
      # that matches every mail_users member, so any unknown recipient would
      # resolve to all users. \2a matches the literal catch-all alias address
      # (*@domain) that an operator sets explicitly on one Kanidm account.
      write_cf ldap-catchalls.cf   '(&(mail=\2a@%d)(memberof=cn=mail_users,ou=groups,dc=minnecker,dc=com))' uid '%s@minnecker.com'
      write_cf ldap-domains.cf      '(mail=*@%s)' mail -

      if id postfix >/dev/null 2>&1; then
        chown -R "$(id -u postfix):$(id -g postfix)" "$DEST/postfix"
      fi

      echo "Dovecot/Postfix LDAP configs generated."
    '';
  };

  # The mail LDAP token is regenerated by nixidm's kanidm-mail-token service
  # on every Kanidm (re)start (so it is always signed by the current key
  # set, which is invalidated on a DB restore). The old token is destroyed
  # in the process, so any consumer still holding the previous token keeps
  # binding fine (the JWS signature stays valid and the token's own expiry
  # is None) but every search fails with "The token grace window has
  # passed ... SessionExpired" — the ApiTokenSession was removed from the
  # account entry.
  #
  # mail-ldap-config above only runs once at boot, so without a watcher
  # nixmail keeps presenting the destroyed token after every kanidm
  # restart. This path unit re-triggers the render + reloads the consumers
  # whenever the shared token file changes on its mount, keeping the
  # baked-in bind credentials in sync.
  systemd.paths.mail-ldap-config = {
    description = "Watch the shared mail LDAP token for rotation";
    wantedBy = [ "multi-user.target" ];
    pathConfig = {
      PathChanged = "/var/lib/secrets/mail/ldap/ldap-token";
      Unit = "mail-ldap-config.service";
    };
  };

  # Re-rendering the .cf / password files is not enough — Postfix and
  # Dovecot read them once at startup and cache the bind credentials and
  # long-lived LDAP connections. Reload (not restart) so they re-read config
  # and drop/re-establish pooled LDAP connections with the fresh token,
  # without dropping active SMTP/IMAP sessions. Guarded with `is-active`
  # because this service also runs once at boot, before dovecot/postfix
  # have started, where a reload call would fail the oneshot.
  systemd.services.mail-ldap-config.serviceConfig.ExecStartPost = [
    "${pkgs.bash}/bin/bash -c 'systemctl is-active --quiet postfix && ${pkgs.postfix}/bin/postfix reload || true; systemctl is-active --quiet dovecot && ${pkgs.dovecot}/bin/doveadm reload || true'"
  ];

  systemd.services.dovecot.environment = {
    LDAPTLS_REQCERT = "never";
  };

  # Postfix Configuration
  services.postfix = {
    enable = true;

    # Use module settings for main.cf
    settings = {
      main = {
        # Outbound HELO/rDNS identity: PTR for both public addresses is
        # px.minnecker.com, and px also has matching A/AAAA records. The MX
        # and client-facing name is mx.minnecker.com (same IP). Keeping the
        # HELO on px avoids an external rDNS change and gives forward-
        # confirmed reverse DNS.
        myhostname = "px.minnecker.com";
        mydomain = "minnecker.com";
        compatibility_level = "3.10";
        recipient_delimiter = "+.";
        smtpd_banner = "$myhostname ESMTP";

        local_destination_concurrency_limit = "10";
        default_destination_concurrency_limit = "20";
        inet_protocols = "all";

        # Deliver ALL mail via LMTP
        mailbox_transport = "lmtp:unix:private/dovecot-lmtp";
        virtual_transport = "lmtp:unix:private/dovecot-lmtp";

        smtpd_sasl_auth_enable = "yes";
        smtpd_sasl_local_domain = "minnecker.com";
        smtpd_sasl_type = "dovecot";
        smtpd_sasl_path = "private/auth";
        smtpd_sasl_security_options = "noanonymous";

        # Order matters: permit_auth_destination would stop evaluation for
        # every recipient in a virtual domain, making later checks
        # unreachable. reject_unauth_destination only rejects relay to
        # foreign domains and lets the remaining checks run.
        #
        # reject_unlisted_recipient is intentionally NOT used: the mail
        # domains have explicit catch-all aliases (*@domain -> florian@)
        # in Kanidm, and Postfix's unlisted check only consults
        # virtual_mailbox_maps, which would reject those addresses before
        # the catch-all alias map is reached.
        #
        # Do NOT add reject_rbl_client here: the upstream resolver returns
        # Spamhaus' 127.255.255.254 "open resolver / query refused" answer,
        # which Postfix treats as a listing (rejecting every message).
        # Rspamd's rbl module handles that return code explicitly
        # (RBL_SPAMHAUS_BLOCKED_OPENRESOLVER weight 0) and does the DNSBL
        # filtering for us.
        smtpd_recipient_restrictions = "permit_sasl_authenticated, reject_unauth_destination, reject_unknown_recipient_domain";
        smtpd_helo_restrictions = "permit_sasl_authenticated, reject_invalid_hostname, reject_unknown_hostname, reject_non_fqdn_hostname";
        smtpd_helo_required = "yes";

        # Baseline SMTP anti-abuse limits (Postfix defaults are unlimited).
        # These are per-client, per-minute limits; generous for normal users
        # but they cap password spraying, relay probing and compromised-
        # account bursts before CrowdSec has to intervene.
        disable_vrfy_command = "yes";
        smtpd_client_connection_count_limit = "20";
        smtpd_client_connection_rate_limit = "30";
        smtpd_client_message_rate_limit = "30";
        smtpd_client_recipient_rate_limit = "60";
        smtpd_client_new_tls_session_rate_limit = "30";
        smtpd_client_auth_rate_limit = "10";

        biff = "no";

        virtual_alias_maps = "proxy:ldap:/var/lib/secrets/mail/postfix/ldap-aliases.cf, hash:/etc/postfix/catchall";
        virtual_mailbox_domains = "proxy:ldap:/var/lib/secrets/mail/postfix/ldap-domains.cf";
        virtual_mailbox_maps = "proxy:ldap:/var/lib/secrets/mail/postfix/ldap-recipients.cf";
        smtpd_sender_login_maps = "proxy:ldap:/var/lib/secrets/mail/postfix/ldap-senders.cf";
        local_recipient_maps = "$virtual_mailbox_maps";

        smtpd_milters = "inet:127.0.0.1:11332";
        non_smtpd_milters = "inet:127.0.0.1:11332";

        # A flaky/dead milter must NEVER tempfail delivery of otherwise
        # valid mail. If rspamd is slow or down, accept and deliver
        # without spam headers rather than bouncing the sender.
        milter_default_action = "accept";

        # postscreen runs on port 25 only (submission/submissions bypass it,
        # so authenticated mail is unaffected). Postfix 3.11 postscreen has
        # no built-in greylisting; the former postscreen_greylist_* options
        # were unknown parameters and silently ignored. Add postgrey/rspamd
        # greylisting separately if desired.
        # The Spamhaus site pattern deliberately matches only 127.0.0.2..11,
        # so Spamhaus' 127.255.255.254 "open resolver" answer is not a hit.
        postscreen_dnsbl_sites = "zen.spamhaus.org=127.0.0.[2..11]*3,bl.spamcop.net=127.0.0.2*2";

        smtp_tls_security_level = "may";
        # Record the TLS status of every outbound delivery.  With level 0 the
        # delivery line says only `tls=may`, which is the *policy*, so it is
        # impossible to tell from the log whether STARTTLS actually happened --
        # which is exactly what a remote 451 "Server configuration error" needs
        # you to rule out.  Level 1 logs cipher, certificate subject and issuer
        # once per delivery; a few dozen lines a day here.
        smtp_tls_loglevel = "1";

        # TLS certificates for direct client connections (previously
        # terminated by the nginx mail proxy on ports 465/993/587/143).
        # The same cert/key pair used by nginx and Kanidm.
        smtpd_tls_cert_file = "/var/lib/secrets/ssl/minnecker.com/fullchain.pem";
        smtpd_tls_key_file = "/var/lib/secrets/ssl/minnecker.com/key.pem";
        smtpd_tls_security_level = "may";
      };

      master = {
        # Do NOT override the module's `smtp` entry: that is the outbound
        # `smtp unix` transport the queue manager uses for every external
        # domain. Port 25 is the separate `smtp_inet` entry (name = "smtp",
        # type = "inet"); only its command is switched to postscreen here.
        # Overriding `smtp` with an inet listener removes the outbound
        # transport and makes every external delivery fail with
        # "mail transport unavailable" (dsn=4.3.0).
        smtp_inet = {
          command = lib.mkForce "postscreen";
          chroot = false;
          maxproc = 1;
        };
        # postscreen hands the already-accepted connection to smtpd via a
        # "pass" service. A unix service here makes postscreen connect to a
        # separate socket; smtpd then sees localhost and a NUL byte instead
        # of the real client, so every external SMTP session is dropped.
        smtpd = {
          type = "pass";
          chroot = false;
          command = "smtpd";
        };
        dnsblog = {
          type = "unix";
          private = true;
          chroot = false;
          maxproc = 0;
          command = "dnsblog";
        };
        submission = {
          type = "inet";
          private = false;
          chroot = false;
          command = "smtpd";
          args = [
            "-o" "smtpd_sasl_auth_enable=yes"
            "-o" "smtpd_sasl_type=dovecot"
            "-o" "smtpd_sasl_path=private/auth"
            "-o" "smtpd_sasl_security_options=noanonymous"
            "-o" "milter_macro_daemon_name=ORIGINATING"
          ];
        };
        # Implicit-TLS SMTPS (port 465). Previously terminated by the nginx
        # mail proxy; now exposed directly via host port forwarding. Wrapper
        # mode enables implicit TLS (no STARTTLS negotiation).
        submissions = {
          type = "inet";
          private = false;
          chroot = false;
          command = "smtpd";
          args = [
            "-o" "smtpd_tls_wrappermode=yes"
            "-o" "smtpd_sasl_auth_enable=yes"
            "-o" "smtpd_sasl_type=dovecot"
            "-o" "smtpd_sasl_path=private/auth"
            "-o" "smtpd_sasl_security_options=noanonymous"
            "-o" "milter_macro_daemon_name=ORIGINATING"
          ];
        };
      };
    };

    extraAliases = ''
      root: florian@minnecker.com
    '';

    # Postfix-native domain catch-all. The @domain form is only consulted
    # for recipients that are not found as a real virtual mailbox, so valid
    # users keep their recipient-delimiter detail (user.tag -> user) while
    # unknown recipients fall through to florian.
    mapFiles."catchall" = pkgs.writeText "postfix-catchall" ''
      @minnecker.com florian@minnecker.com
      @floffel.de florian@minnecker.com
      @sbminnecker.de florian@minnecker.com
      @substitution.art florian@minnecker.com
      @sbminni.de florian@minnecker.com
    '';
  };

  # Dovecot Configuration
  services.dovecot2 = {
    enable = true;

    settings = {
      dovecot_config_version = "2.4.4";
      dovecot_storage_version = "2.4.4";

      # TLS certificates for direct client connections (previously
      # terminated by the nginx mail proxy; now exposed directly via host
      # port forwarding).
      ssl_server_cert_file = "/var/lib/secrets/ssl/minnecker.com/fullchain.pem";
      ssl_server_key_file = "/var/lib/secrets/ssl/minnecker.com/key.pem";

      auth_allow_cleartext = true;
      # Keep verbose failed-auth logging (brute-force visibility), but turn
      # off debug: the XOAUTH2 login path has been verified end-to-end, and
      # debug only adds LDAP dumps plus benign "SSL stream closed" idle
      # messages from the Kanidm userinfo HTTP client.
      auth_verbose = true;
      auth_debug = false;
      # Advertise XOAUTH2 alongside PLAIN/LOGIN. The oauth2 mechanism
      # validates Kanidm access tokens via the global oauth2 filter; PLAIN
      # falls through to the LDAP passdb (POSIX password) for legacy clients.
      auth_mechanisms = [ "plain" "login" "xoauth2" ];

      # The nginx mail proxy is removed — clients connect directly. Keep
      # PROXY protocol trust for any future HAProxy/TCP-proxy that may sit
      # in front, but it is no longer required for the auth flow.
      haproxy_trusted_networks = [ "10.20.20.14/32" "fd01::14/128" ];
      login_trusted_networks = [ "127.0.0.1/32" "::1/128" "10.20.20.14/32" "fd01::14/128" ];

      lda_mailbox_autocreate = true;
      lda_mailbox_autosubscribe = true;

      mail_driver = "maildir";
      mail_uid = "dovecot";
      mail_gid = "dovecot";

      mail_home = "/var/vmail/%{user | domain | lower }/%{user}/";
      mail_path = "/var/vmail/%{user | domain | lower }/%{user | username | lower }/maildir/";

      protocols = [ "imap" "pop3" "lmtp" "sieve" ];
      recipient_delimiter = "+.";
      # Bcc-only address tags (GitHub notifications) never appear in To/Cc,
      # and this Pigeonhole does not expose the LMTP envelope detail to Sieve.
      # LMTP can save directly to the mailbox named by the detail instead.
      lmtp_save_to_detail_mailbox = true;
      ssl = "yes";

      # Dovecot 2.4's lib-ldap sets LDAP_OPT_X_TLS_REQUIRE_CERT per-connection
      # based on ssl_client_require_valid_cert, overriding LDAPTLS_REQCERT.
      # Kanidm's TLS cert is for minnecker.com, not the short name 'ldap', so
      # disable cert verification for outbound LDAP connections (same as
      # Postfix's tls_require_cert=no).
      ssl_client_require_valid_cert = false;

      # OAuth2 token validation for XOAUTH2 authentication. Mail clients
      # (Thunderbird, K-9, Apple Mail, ...) that support OAuth2 obtain an
      # access token via Kanidm's browser-based authorisation code flow
      # (using the user's full Kanidm credentials, including MFA) and
      # present it to Dovecot via the XOAUTH2 SASL mechanism.
      #
      # Dovecot 2.4 changed the OAuth2 model: the XOAUTH2/OAUTHBEARER
      # mechanisms no longer use a passdb for token validation. Instead,
      # auth_sasl_oauth2_initialize() calls db_oauth2_init() against the
      # *global* auth event, reading the top-level `oauth2 { }` named
      # filter. If that filter is absent (or only nested inside a passdb),
      # introspection_mode stays empty and the auth process fatals with
      # "Cannot initialize oauth2: Missing oauth2_introspection_mode
      # setting" on startup — which surfaces as "Auth process broken" and
      # the master service throttling login attempts.
      #
      # Dovecot validates the token by calling Kanidm's OIDC userinfo
      # endpoint with the token as a Bearer header (introspection_mode =
      # auth). Kanidm returns the user's claims (sub, email, ...); Dovecot
      # extracts the `email` field as the IMAP/SMTP username and proceeds
      # with the userdb lookup below.
      #
      # This eliminates the need for a separate POSIX password for mail —
      # the user authenticates once via Kanidm SSO and the mail client
      # caches/refreshes the token automatically.
      oauth2 = {
        # Kanidm's per-client OIDC userinfo endpoint. The short name
        # `nixidm` resolves via hosts.nix (10.20.20.15). TLS cert
        # verification is disabled globally (ssl_client_require_valid_cert
        # = false) because the cert is for minnecker.com, not the short
        # hostname.
        introspection_url = "https://nixidm:8443/oauth2/openid/mail/userinfo";
        # Send the token as Authorization: Bearer (GET). Kanidm's userinfo
        # endpoint expects this — not ?access_token= (which is the default
        # tokeninfo_url mode) or POST body (RFC 7662 introspection).
        introspection_mode = "auth";
        # Extract the user's email from the userinfo response as the
        # Dovecot username. The `email` scope is granted via the scope
        # map on the `mail` OAuth2 client in kanidm.nix.
        username_attribute = "email";
      };

      # Dovecot 2.4's XOAUTH2/OAUTHBEARER mechanisms read the global
      # `oauth2 { }` filter above directly and deliberately do NOT use a
      # passdb for token validation. A `passdb oauth2` here would only add
      # the Password Grant path, which is not configured (no grant_url) and
      # makes every PLAIN/LOGIN attempt log
      # "Password grant failed: Invalid HTTP URL: Relative HTTP URL not
      # allowed" before falling through to the LDAP passdb. Leave it out.

      "passdb ldap" = {
        driver = "ldap";
        ldap_uris = "ldaps://ldap";
        ldap_auth_dn = "dn=token";
        ldap_auth_dn_password = "</var/lib/secrets/mail/dovecot/ldap-password.txt";
        ldap_base = "dc=minnecker,dc=com";
        passdb_ldap_filter = "(&(|(mail=%{user})(uid=%{user}))(memberof=cn=mail_users,ou=groups,dc=minnecker,dc=com))";
        # Kanidm does NOT expose userPassword over LDAP. Password verification
        # must happen via an LDAP bind as the found user DN using their POSIX
        # password (kanidm person posix set-password). Without passdb_ldap_bind
        # Dovecot tries to read userPassword and auth always fails.
        passdb_ldap_bind = true;
      };

      "userdb ldap" = {
        driver = "ldap";
        ldap_uris = "ldaps://ldap";
        ldap_auth_dn = "dn=token";
        ldap_auth_dn_password = "</var/lib/secrets/mail/dovecot/ldap-password.txt";
        ldap_base = "dc=minnecker,dc=com";
        userdb_ldap_filter = "(&(|(mail=%{user})(uid=%{user}))(memberof=cn=mail_users,ou=groups,dc=minnecker,dc=com))";
      };

      # ManageSieve master user: Roundcube's managesieve plugin cannot do
      # XOAUTH2, so it authenticates with a master password (from a shared
      # secret file) and acts as the logged-in user. The passwd file is
      # generated from the secret before dovecot starts.
      auth_master_user_separator = "*";
      "passdb master" = {
        driver = "passwd-file";
        passwd_file_path = "/run/dovecot-auth/master-users";
        master = true;
        result_success = "continue";
      };

      # Shared mailboxes (eltern@/travel@ and per-user sharing).
      "mail_plugins" = { acl = true; };
      "protocol imap" = { mail_plugins = { imap_acl = true; }; };
      acl_driver = "vfile";
      "namespace inbox" = {
        inbox = true;
        separator = "/";
        subscriptions = true;
        type = "private";
        "mailbox Drafts" = { special_use = "\\Drafts"; };
        "mailbox Junk" = { special_use = "\\Junk"; };
        "mailbox Trash" = { special_use = "\\Trash"; };
        "mailbox Sent" = { special_use = "\\Sent"; };
        "mailbox \"Sent Messages\"" = { special_use = "\\Sent"; };
      };

      "service imap-login" = {
        "inet_listener imap" = { port = 143; };
        # Listener used by the nginx mail proxy (PROXY protocol). auth.js
        # points IMAP here (port 10143); haproxy is enabled so Dovecot reads
        # the real client IP from the PROXY header sent by nginx.
        "inet_listener imap_haproxy" = { port = 10143; haproxy = true; };
      };

      "service pop3-login" = { "inet_listener pop3" = { port = 110; }; };
      "service submission-login" = { "inet_listener submission" = { port = 587; }; };
      "service managesieve-login" = { "inet_listener sieve" = { port = 4190; }; };

      "service lmtp" = {
        "unix_listener /var/lib/postfix/queue/private/dovecot-lmtp" = {
          group = "postfix"; mode = "0666"; user = "postfix";
        };
      };

      "service auth" = {
        "unix_listener /var/lib/postfix/queue/private/auth" = {
          group = "postfix"; mode = "0666"; user = "postfix";
        };
      };

      # Dovecot 2.4: `$mail_plugins` variable no longer exists (it is treated
      # as a literal plugin name, fatally breaking delivery). Plugin lists in
      # protocol sections use the attr-of-bool form instead.
      "protocol lda" = { mail_plugins = { sieve = true; }; };
      "protocol lmtp" = { mail_plugins = { sieve = true; }; };

      # Deliberately DO NOT set sieve_extensions / sieve_global_extensions:
      # setting them restricts pigeonhole to ONLY the listed extensions. In
      # 2.4 armed-with-defaults, all compiled extensions (fileinto, envelope
      # incl. :detail, mailbox, variables, ...) become available. A
      # restrictive list here is what broke the routing sieve ('unknown Sieve
      # capability fileinto', 'unknown tagged argument :detail').

      # Global BEFORE sieve: routing (quarantine, spam->Junk, reports,
      # +detail auto-folder). Order of rules matters (see routing.sieve).
      "sieve_script routing" = {
        # Dovecot 2.4 named block: the setting is sieve_script_type, not
        # `type` (which the NixOS module does not render here). Without
        # "before" the script defaults to personal and is never executed.
        sieve_script_type = "before";
        path = "/etc/dovecot/routing.sieve";
        # This setting is a DIRECTORY, not a file.
        sieve_script_bin_path = "/var/lib/dovecot/sieve-bin";
      };
      "sieve_script personal" = { active_path = "~/.dovecot.sieve"; driver = "file"; path = "~/sieve"; };
    };
  };

  # Local Redis for rspamd: scan history (WebUI graphs) + bayes/statistics.
  # Bound to loopback only; rspamd connects with no password.
  services.redis.servers.rspamd = {
    enable = true;
    bind = "127.0.0.1";
    port = 6379;
    save = [ ];
    openFirewall = false;
  };

  # Rspamd configuration using module locals
  services.rspamd = {
    enable = true;

    workers = {
      # S0: make the production milter real. Postfix sends smtpd_milters to
      # inet:127.0.0.1:11332, but the NixOS module only starts `normal` +
      # `controller` workers by default (unix socket / 11334). Without this
      # rspamd_proxy worker nothing listens on 11332 and every milter call
      # fails/times out — so X-Spam-* headers (and hence the spam sieve and
      # the quarantine flag) never appear in production. self_scan lets the
      # proxy worker reuse the local `normal` worker.
      rspamd_proxy = {
        bindSockets = lib.mkForce [ "127.0.0.1:11332" ];
        extraConfig = ''
          upstream "local" {
            default = yes;
            self_scan = yes;
          }
        '';
      };

      # Controller/WebUI reachable from the nginx proxy container
      # (10.20.20.14 / fd01::14) for rspamd.minnecker.com, in addition to
      # loopback. secure_ip + password are set in local.d/worker-controller.inc.
      controller = {
        bindSockets = lib.mkForce [ "[::]:11334" ];
      };
    };

    locals = {
      "dkim_signing.conf".text = ''
        enabled = true;
        allow_envfrom_empty = true;
        # Users authenticate as @minnecker.com but may send as an alias in
        # another hosted domain, so do not require the auth user/envelope
        # domain to match the header From domain.
        allow_hdrfrom_mismatch = true;
        allow_username_mismatch = true;
        sign_authenticated = true;
        sign_local = true;
        use_domain = "header";
        use_esld = false;
        # Never sign a domain we have no key for with the minnecker key.
        try_fallback = false;
        selector = "minnecker";
        path = "/var/lib/secrets/mail/dkim/$domain.$selector.key";
        domain {
          "minnecker.com" {
            # Dual-sign during the 2048-bit rotation: the old selector is
            # already propagated, the new one may still be in resolver caches.
            selectors [
              { path = "/var/lib/secrets/mail/dkim/minnecker.com.private"; selector = "minnecker"; }
              { path = "/var/lib/secrets/mail/dkim/minnecker.com-2048.private"; selector = "minnecker2"; }
            ];
          }
          "floffel.de" { path = "/var/lib/secrets/mail/dkim/floffel.de.private"; selector = "minnecker"; }
          "sbminnecker.de" { path = "/var/lib/secrets/mail/dkim/sbminnecker.de.private"; selector = "minnecker"; }
          "substitution.art" { path = "/var/lib/secrets/mail/dkim/substitution.art.private"; selector = "minnecker"; }
          "sbminni.de" { path = "/var/lib/secrets/mail/dkim/sbminni.de.private"; selector = "minnecker"; }
        }
      '';

      # ARC: sign with the same key under the `arc` selector so forwarded
      # mail keeps an independent auth chain.
      "arc.conf".text = ''
        enabled = true;
        # Keep ARC on the already-propagated legacy selector during the DKIM
        # rotation; move to arc2 once minnecker2 is broadly cached.
        selector = "arc";
        domain = "minnecker.com";
        path = "/var/lib/secrets/mail/dkim/minnecker.com.private";
        sign_authenticated = true;
        sign_local = true;
        allow_envfrom_empty = true;
      '';

      # Point rspamd at the local Redis for history + stats.
      "redis.conf".text = ''
        servers = "127.0.0.1:6379";
      '';
      "history_redis.conf".text = ''
        servers = "127.0.0.1:6379";
      '';

      # Bayes classifier (Redis-backed, already the default backend in
      # rspamd's statistic.conf). Enable autolearn so the classifier trains
      # itself from the traffic rspamd scans: messages scoring >= 6 are
      # learned as spam, messages scoring <= -0.5 as ham. min_learns is
      # lowered from the upstream default of 200 so the classifier starts
      # producing BAYES_HAM/BAYES_SPAM verdicts after a few dozen samples
      # instead of staying silent for months. Explicit user feedback
      # ("Mark as junk"/"Not junk" in Roundcube) is learned through
      # rspamc learn_spam/learn_ham (see nixnginx markasjunk config).
      "classifier-bayes.conf".text = ''
        min_learns = 20;
        autolearn {
          spam_threshold = 5.0;
          ham_threshold = -0.5;
          check_balance = true;
          min_balance = 0.9;
        }
      '';

      # Score bands. add_header adds the X-Spam-* headers (drives the spam
      # sieve); reject is raised well above the quarantine band so the
      # quarantine tier (milter_headers below) catches borderline mail in a
      # mailbox instead of bouncing it. 5.0 (instead of rspamd's default 6)
      # means a confident Bayes verdict plus one weak signal already files
      # mail into Junk; false positives are recoverable with "Not junk" in
      # Roundcube, which feeds learn_ham.
      "actions.conf".text = ''
        add_header = 5.0;
        reject = 40;
      '';

      # Add the built-in spam header AND a custom quarantine flag header.
      # Messages scoring >= 12 (but below reject=40) get
      # X-Rspamd-Quarantine: yes, which the global routing sieve redirects to
      # the quarantine mailbox. Do NOT define a `quarantine` action here: it
      # maps to Postfix's hold queue, not a mailbox.
      "milter_headers.conf".text = ''
        use = ["spam-header"];
        extended_spam_headers = true;
        custom {
          "X-Rspamd-Quarantine" = "return function(task, common_headers) if task:get_score() >= 12 then return 'yes' end return nil end";
        }
      '';

      # Controller auth: secure_ip addresses bypass auth for reads; other
      # clients (e.g. the public internet via the LDAP-gated nginx vhost)
      # still pass the nginx LDAP check, and write operations need the
      # password anyway. Passwords are read at runtime from the rw secrets
      # mount via rspamd's $file$ directive (plaintext, provisioned by the
      # mail-rspamd-password oneshot).
      "worker-controller.inc".text = ''
        secure_ip = "127.0.0.1,::1,10.20.20.1,fd01::1,10.20.20.14,fd01::14";
        password = "$file$/var/lib/secrets/mail/rspamd/controller-password";
        enable_password = "$file$/var/lib/secrets/mail/rspamd/controller-enable-password";
      '';

      # Allow $file$ to read the controller passwords from the rw secrets
      # mount (outside the read-only /etc/rspamd config directory).
      "options.inc".text = ''
        secure_config = false;
      '';

      # Adaptive greylisting in rspamd (Redis-backed). Authenticated and
      # local mail is never greylisted, so submission is unaffected; only
      # unknown inbound senders get the temporary 451 and retry.
      "greylist.conf".text = ''
        enabled = true;
        expire = 86400;
        timeout = 300;
        key_prefix = "rg";
        max_data_len = 10k;
        message = "Try again later";
        symbol = "GREYLIST";
        action = "soft reject";
        check_local = false;
        check_authed = false;
      '';
    };
  };

  # Provision one 2048-bit DKIM key per hosted sending domain if missing,
  # and emit ready-to-paste DNS hint files. Idempotent; runs before rspamd
  # so every signing key exists at startup. The operator pastes the records
  # from /var/lib/secrets/mail/dkim/<domain>.dns into the zone and bumps the
  # serial (see nixnsd).
  systemd.services.mail-dkim-key = {
    description = "Provision DKIM signing keys + DNS hints for rspamd";
    wantedBy = [ "rspamd.service" ];
    before = [ "rspamd.service" ];
    serviceConfig.Type = "oneshot";
    path = with pkgs; [ openssl coreutils util-linux ];
    script = ''
      set -euo pipefail
      D=/var/lib/secrets/mail/dkim
      install -d -m 0700 -o rspamd -g rspamd "$D" 2>/dev/null || true

      gen_key() {
        local d="$1" key="$D/$1.private"
        if [ ! -s "$key" ]; then
          echo "Generating new 2048-bit DKIM key for $d..."
          runuser -u rspamd -- ${pkgs.openssl}/bin/openssl genrsa -out "$key" 2048 2>/dev/null \
            || ${pkgs.openssl}/bin/openssl genrsa -out "$key" 2048 2>/dev/null
        fi
        # The secrets mount may be root-squashed, so tolerate chgrp failure;
        # the rspamd group can read 0640 files created by the rspamd user.
        chgrp rspamd "$key" 2>/dev/null || true
        chmod 0640 "$key" 2>/dev/null || true
      }

      pubkey() {
        ${pkgs.openssl}/bin/openssl rsa -in "$D/$1.private" -pubout -outform DER 2>/dev/null \
          | base64 | tr -d '\n'
      }

      for d in minnecker.com floffel.de sbminnecker.de substitution.art sbminni.de; do
        gen_key "$d"
      done
      gen_key "minnecker.com-2048"

      PUBKEY=$(pubkey minnecker.com-2048)
      OLDPUB=$(pubkey minnecker.com)
      cat > "$D/minnecker.dns" <<EOF
; DNS hint for minnecker.com (operator pastes into the zone, then bumps serial).
; active 2048-bit rotation key
minnecker2._domainkey IN TXT ( "v=DKIM1; k=rsa; " "p=$PUBKEY" )
arc2._domainkey IN TXT ( "v=DKIM1; k=rsa; " "p=$PUBKEY" )
; legacy 1024-bit key (keep while old signatures are still verified)
minnecker._domainkey IN TXT ( "v=DKIM1; k=rsa; " "p=$OLDPUB" )
arc._domainkey IN TXT ( "v=DKIM1; k=rsa; " "p=$OLDPUB" )
EOF

      for d in floffel.de sbminnecker.de substitution.art sbminni.de; do
        PUBKEY=$(pubkey "$d")
        cat > "$D/$d.dns" <<EOF
; DNS hint for $d
minnecker._domainkey IN TXT ( "v=DKIM1; k=rsa; " "p=$PUBKEY" )
EOF
      done

      chgrp rspamd "$D"/*.dns 2>/dev/null || true
      chmod 0640 "$D"/*.dns 2>/dev/null || true
    '';
  };

  # Generate rspamd controller passwords on first boot into the rw secrets
  # mount. rspamd accepts a PLAINTEXT controller `password` (it compares
  # directly; only when the value starts with a $2$ bcrypt hash does it run
  # verify), so we store the generated plaintext and let the controller read
  # it via $file$. The operator finds/overrides the password at
  # /var/lib/secrets/mail/rspamd/controller-password (.enable- variant for
  # write ops). rspamadm pw cannot be used non-interactively here, hence the
  # plaintext approach.
  systemd.services.mail-rspamd-password = {
    description = "Provision rspamd controller passwords";
    wantedBy = [ "rspamd.service" ];
    before = [ "rspamd.service" ];
    serviceConfig.Type = "oneshot";
    path = [ pkgs.openssl pkgs.coreutils ];
    script = ''
      set -euo pipefail
      D=/var/lib/secrets/mail/rspamd
      install -d -m 0750 -o rspamd -g rspamd "$D"
      for f in controller-password controller-enable-password; do
        if [ ! -s "$D/$f" ]; then
          openssl rand -hex 20 > "$D/$f"
        fi
        chown rspamd:rspamd "$D/$f"
        chmod 600 "$D/$f"
      done
    '';
  };


  environment.systemPackages = [ pkgs.dovecot_pigeonhole ];

  # Global BEFORE sieve. Runs for every delivered message, before the user's
  # personal script. Rule ORDER is critical:
  #   1. Mail expressly addressed to the quarantine mailbox -> Quarantine and
  #      STOP. This MUST come first: a re-submitted (redirected) quarantined
  #      message would otherwise hit rule 2 again and loop forever.
  #   2. rspamd's quarantine verdict header -> the recipient's Quarantine
  #      mailbox (filed directly; no redirect, so no re-injection loop).
  #   3. rspamd spam verdict headers -> Junk (consolidated from the previous
  #      standalone spam-global script so ordering with quarantine is
  #      deterministic).
  #   4. DMARC/TLS-RPT aggregate reports (To/Cc reports@) -> hidden .Reports
  #      mailbox that parsedmarc watches.
  #
  # NOTE: recipient-detail routing (user+tag / user.tag -> tag mailbox) is
  # done from the preserved To/Cc header, not from the envelope: pigeonhole
  # 2.4 here lacks the envelope :detail tagged argument, and Postfix's
  # alias/catch-all expansion strips the detail before LMTP.
  environment.etc."dovecot/routing.sieve".text = ''
    require ["fileinto", "mailbox", "envelope", "variables", "subaddress"];

    # 1. Mail expressly addressed to the quarantine mailbox -> Quarantine.
    # quarantine@ is an alias for florian@minnecker.com, so the final
    # envelope localpart is florian; match the original To header as well.
    if anyof (
      envelope :localpart "to" "quarantine",
      header :contains "To" "quarantine@minnecker.com"
    ) {
      fileinto :create "Quarantine";
      stop;
    }

    # 2. rspamd quarantine verdict -> the recipient's Quarantine mailbox.
    # File directly instead of redirecting to quarantine@: the live
    # pigeonhole build has no editheader extension for a loop marker, and
    # a redirect would be re-delivered with the X-Rspamd-Quarantine header
    # and loop forever.
    if header :contains "X-Rspamd-Quarantine" "yes" {
      fileinto :create "Quarantine";
      stop;
    }

    # 3. Spam verdict -> Junk.
    if anyof (
      header :contains "X-Spam-Flag" "YES",
      header :contains "X-Spam" "Yes"
    ) {
      fileinto :create "Junk";
      stop;
    }

    # 4. DMARC / TLS-RPT aggregate reports -> Reports mailbox.
    # Use the IMAP mailbox name "Reports" (no leading dot): Dovecot rejects
    # '.Reports' as an invalid Sieve mailbox name, but stores it on disk as
    # the Maildir folder .Reports, which is what parsedmarc watches.
    if anyof (
      header :contains "To" "reports@minnecker.com",
      header :contains "Cc" "reports@minnecker.com"
    ) {
      fileinto :create "Reports";
      stop;
    }

    # Address tags (user+tag@ and user.tag@) are handled by Dovecot's
    # lmtp_save_to_detail_mailbox, which uses the actual LMTP envelope
    # recipient. Keeping a header-based rule here would misfile messages whose
    # To/Cc contains an unrelated external address with a dot in the local
    # part (e.g. carola.kaden@example.com -> mailbox "kaden").
  '';

  # Export Dovecot stats to Prometheus via the node_exporter textfile
  # collector (already enabled globally, directory 0755 node-exporter).
  # Runs every minute; writes dovecot.prom only on success (keeps the last
  # good file on transient failures).
  # Dovecot compiles the global routing sieve to /var/lib/dovecot/routing.svbin.
  # The NixOS module leaves /var/lib/dovecot root-owned, so the dovecot user
  # cannot write the compiled script and LMTP logs
  # "mkdir_parents_chgrp(...) failed: Permission denied" on every delivery.
  # Make the state directory writable by dovecot before the service starts.
  systemd.services.dovecot.preStart = lib.mkAfter ''
    install -d -m 0750 -o dovecot -g dovecot /var/lib/dovecot
    install -d -m 0750 -o dovecot -g dovecot /var/lib/dovecot/sieve-bin
    install -d -m 0750 -o dovecot -g dovecot /var/lib/dovecot/db
    chown -R dovecot:dovecot /var/lib/dovecot
  '';


  # Shared mailboxes via per-user Maildir symlinks. This is the documented
  # Dovecot approach and avoids the shared-namespace owner_* variables that
  # this 2.4 build does not expand. eltern@ is mounted for sabine/bodo;
  # travel@ for florian/helena. Idempotent and re-created on every boot.
  # Shared mailboxes are driven entirely by Kanidm groups named
  # mail_shared_<owner>. The owner mailbox is <owner>@minnecker.com; group
  # members get a per-user Maildir symlink and an ACL. The public repo only
  # contains the prefix, never personal names.
  systemd.services.mail-shared-mailboxes = {
    description = "Sync Kanidm mail_shared_* groups into Dovecot shared mailboxes";
    wantedBy = [ "multi-user.target" ];
    after = [ "dovecot.service" ];
    requires = [ "dovecot.service" ];
    serviceConfig = {
      Type = "oneshot";
      # No RemainAfterExit: the unit must return to inactive so the
      # mail-shared-mailboxes timer can start it again every 5 minutes.
      # With RemainAfterExit the unit stays "active (exited)" and timer
      # starts become no-ops, so group changes were only seen after a boot.
    };
    path = with pkgs; [ dovecot coreutils openldap gawk ];
    script = ''
      set -euo pipefail
      export LDAPTLS_REQCERT=never
      TOKEN=$(cat /var/lib/secrets/mail/ldap/ldap-token)
      LDAPSEARCH=${pkgs.openldap}/bin/ldapsearch
      MEMBERS=$(mktemp)
      EXPECTED=$(mktemp)
      trap 'rm -f "$MEMBERS" "$EXPECTED"' EXIT

      # The LDAP token can read mail users (and their memberOf), but not the
      # group entries themselves. Derive owner/member pairs from each user's
      # memberOf values: spn=mail_shared_<owner>@minnecker.com.
      "$LDAPSEARCH" -LLL -x -H ldaps://ldap -D dn=token -w "$TOKEN" \
        -b dc=minnecker,dc=com '(&(objectClass=person)(mail=*))' mail memberOf 2>/dev/null |
      awk '
        /^dn: / { mail=""; next }
        /^mail: / && mail == "" { mail=substr($0,7) }
        /^memberof: spn=mail_shared_/ {
          g=substr($0, index($0,"spn=mail_shared_")+4);
          sub(/@.*/,"",g); sub(/^mail_shared_/,"",g);
          if (mail != "") print g "\t" mail
        }
      ' > "$MEMBERS" || true

      while IFS=$'\t' read -r owner member_mail; do
        [ -n "$owner" ] && [ -n "$member_mail" ] || continue
        owner_mail="$owner@minnecker.com"
        member_user=''${member_mail%%@*}
        member_domain=''${member_mail#*@}
        owner_path="/var/vmail/minnecker.com/$owner/maildir"
        member_path="/var/vmail/$member_domain/$member_user/maildir"
        doveadm mailbox create -u "$owner_mail" INBOX >/dev/null 2>&1 || true
        doveadm mailbox create -u "$member_mail" INBOX >/dev/null 2>&1 || true
        ln -sfn "$owner_path" "$member_path/.mail_shared.$owner"
        # Subscribe the shared folder so clients that hide unsubscribed
        # mailboxes (mobile IMAP, some desktop clients) still show it.
        doveadm mailbox subscribe -u "$member_mail" "mail_shared/$owner" >/dev/null 2>&1 || true
        # A symlink to the owner's maildir root exposes its INBOX but does not
        # recurse into maildir++ subfolders. Mirror each owner subfolder as a
        # child symlink (e.g. .mail_shared.travel.test -> travel/maildir/.test)
        # so tag folders such as travel.test@ become visible to members.
        for sub in "$owner_path"/.[!.]*; do
          [ -d "$sub" ] || continue
          subname=$(basename "$sub")
          subname=$(printf '%s' "$subname" | cut -c2-)
          case "$subname" in
            cur|new|tmp|dovecot*|mail_shared*) continue ;;
          esac
          ln -sfn "$sub" "$member_path/.mail_shared.$owner.$subname"
          doveadm mailbox subscribe -u "$member_mail" "mail_shared/$owner/$subname" >/dev/null 2>&1 || true
        done
        # Drop child symlinks whose owner subfolder was removed.
        for link in "$member_path/.mail_shared.$owner".*; do
          [ -L "$link" ] || continue
          [ -e "$link" ] || rm -f "$link"
        done
        doveadm acl set -u "$owner_mail" INBOX user="$member_mail" \
          lookup read write write-seen write-deleted insert create delete expunge >/dev/null 2>&1 || true
        printf '%s\t%s\n' "$owner" "$member_mail" >> "$EXPECTED"
      done < "$MEMBERS"

      # Prune shares for removed members or deleted groups. Child symlinks
      # contain a second dot after .mail_shared.<owner> and are skipped here;
      # they are removed together with their top-level owner link below.
      find /var/vmail -type l -name '.mail_shared.*' 2>/dev/null | while read -r link; do
        link_base=''${link##*/}
        owner=''${link_base#.mail_shared.}
        case "$owner" in *.*) continue ;; esac
        member_path=''${link%/.mail_shared.*}
        member_domain=''${member_path#/var/vmail/}
        member_domain=''${member_domain%%/*}
        member_user=''${member_path#/var/vmail/*/}
        member_user=''${member_user%%/*}
        member_mail="$member_user@$member_domain"
        if ! grep -qxF "$owner"$'\t'"$member_mail" "$EXPECTED" 2>/dev/null; then
          doveadm mailbox unsubscribe -u "$member_mail" "mail_shared/$owner" >/dev/null 2>&1 || true
          for child in "$member_path/.mail_shared.$owner".*; do
            [ -L "$child" ] || continue
            rm -f "$child"
          done
          rm -f "$link"
          doveadm acl delete -u "$owner@minnecker.com" INBOX user="$member_mail" >/dev/null 2>&1 || true
        fi
      done
    '';
  };

  systemd.timers.mail-shared-mailboxes = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "*:0/5";
      Persistent = true;
    };
  };

  # Secondary mail addresses.  A Kanidm account can carry several `mail`
  # values (a legacy @sbminnecker.de or @sbminni.de one next to the canonical
  # @minnecker.com one).  Postfix already rewrites those to the canonical
  # address: ldap-aliases.cf maps any `mail` value to <uid>@minnecker.com and
  # virtual_alias_maps is consulted before virtual_mailbox_maps, so delivery
  # has always been correct.
  #
  # Dovecot was the half that was not linked.  It derives storage from the
  # *login string* (mail_path = /var/vmail/%{user|domain|lower}/...), while
  # authentication matches on *any* `mail` value.  So logging in with a
  # secondary address authenticates against the real account and then opens a
  # path that was never created: a silently empty mailbox that looks exactly
  # like lost mail.  Link each secondary address to its canonical Maildir so
  # any address of an account opens the same mailbox.
  #
  # Symlinks rather than auth_username_maps on purpose: a broken username map
  # locks everyone out of IMAP, a broken link affects one address.  Do not
  # "fix" this by deleting the secondary `mail` values instead - that removes
  # the recipients from ldap-recipients.cf and the @domain catch-all would
  # start redirecting that mail to florian.
  # Secondary mail addresses.  A Kanidm account can carry several `mail`
  # values (a legacy @sbminnecker.de or @sbminni.de one next to the canonical
  # @minnecker.com one).  Postfix already rewrites those to the canonical
  # address: ldap-aliases.cf maps any `mail` value to <uid>@minnecker.com and
  # virtual_alias_maps is consulted before virtual_mailbox_maps, so delivery
  # has always been correct.
  #
  # Dovecot was the half that was not linked.  It authenticates on any `mail`
  # value but derives storage from the *login string*
  # (mail_path = /var/vmail/%{user|domain|lower}/%{user|username|lower}/maildir/),
  # so logging in with a secondary address authenticated against the real
  # account and then opened a path that had never been created: a silently
  # empty mailbox that looks exactly like deleted mail.
  #
  # Dovecot 2.4 has no way to express that indirection - both
  # `auth_username_maps` and passdb/userdb `override_fields` were removed, so
  # there is no supported way to point one login at another path.  Linking the
  # Maildirs is therefore the only option, and it has one sharp edge: the
  # instant anything opens that mailbox Dovecot creates a real directory
  # there, after which `ln -s` would silently create a nested
  # maildir/maildir symlink.  The unit below therefore distinguishes the three
  # cases explicitly and never deletes: an unexpected directory holding
  # messages is left alone, an empty one is moved aside under /var/lib/dovecot
  # so the change is reversible.
  #
  # Do not "fix" this by deleting the secondary `mail` values instead - that
  # removes those addresses from ldap-recipients.cf and the @domain catch-all
  # would start redirecting their mail to florian.
  systemd.services.mail-alias-mailboxes = {
    description = "Link secondary mail addresses to their canonical Dovecot Maildir";
    wantedBy = [ "multi-user.target" ];
    after = [ "dovecot.service" ];
    requires = [ "dovecot.service" ];
    serviceConfig = {
      Type = "oneshot";
      # Must return to inactive so the timer can re-run it, see the note on
      # mail-shared-mailboxes above.
    };
    path = with pkgs; [ dovecot coreutils openldap gawk ];
    script = ''
      set -euo pipefail
      export LDAPTLS_REQCERT=never
      TOKEN=$(cat /var/lib/secrets/mail/ldap/ldap-token)
      LDAPSEARCH=${pkgs.openldap}/bin/ldapsearch
      REPLACED=/var/lib/dovecot/alias-replaced
      ACCOUNTS=$(mktemp)
      EXPECTED=$(mktemp)
      trap 'rm -f "$ACCOUNTS" "$EXPECTED"' EXIT

      # One line per account: <uid> and every mail value it owns.
      "$LDAPSEARCH" -LLL -x -H ldaps://ldap -D dn=token -w "$TOKEN" \
        -b dc=minnecker,dc=com '(&(objectClass=person)(mail=*))' uid mail 2>/dev/null |
      awk '
        function flush() { if (u != "" && m != "") print u "\t" m; u = ""; m = "" }
        /^dn: / { flush(); next }
        /^uid: / { u = substr($0, 6) }
        /^mail: / { m = (m == "" ? substr($0, 7) : m "," substr($0, 7)) }
        END { flush() }
      ' > "$ACCOUNTS" || true

      # A failed query must not be mistaken for "all aliases were deleted".
      if [ ! -s "$ACCOUNTS" ]; then
        echo "No mail accounts read from LDAP, leaving links untouched." >&2
        exit 0
      fi

      while IFS=$(printf '\t') read -r uid mails; do
        [ -n "$uid" ] || continue
        # The canonical address is the account name itself, not simply the
        # first or last @minnecker.com value: functional addresses such as
        # abuse@, postmaster@ or reports@ live on the same account too.
        canonical="$uid@minnecker.com"
        case ",$mails," in
          *",$canonical,"*) ;;
          *) echo "No canonical address for $uid, skipping" >&2; continue ;;
        esac
        target="/var/vmail/minnecker.com/$uid/maildir"
        [ -d "$target" ] || continue

        for m in ''${mails//,/ }; do
          # Wildcard values (*@domain) are catch-all declarations, not logins.
          case "$m" in \**) continue ;; esac
          [ "$m" = "$canonical" ] && continue
          alias_user=''${m%%@*}
          alias_domain=''${m#*@}
          link="/var/vmail/$alias_domain/$alias_user/maildir"
          [ "$link" = "$target" ] && continue

          if [ -L "$link" ]; then
            ln -sfn "$target" "$link"
          elif [ -d "$link" ]; then
            count=$(find "$link" \( -path '*/cur/*' -o -path '*/new/*' \) -type f | wc -l)
            if [ "$count" -gt 0 ]; then
              echo "REFUSING to touch $link: it holds $count messages" >&2
              continue
            fi
            install -d -m 0750 -o dovecot -g dovecot "$REPLACED"
            backup="$REPLACED/$alias_domain-$alias_user-$(date +%Y%m%d%H%M%S)"
            mv "$link" "$backup"
            echo "Moved empty $link aside to $backup"
            ln -sfn "$target" "$link"
          else
            install -d -m 0770 -o dovecot -g dovecot "''${link%/*}"
            ln -sfn "$target" "$link"
          fi
          chown -h dovecot:dovecot "$link"
          # The domain directory is created implicitly by install -d and ends up
          # root-owned; the mailbox itself works either way, but keep it tidy.
          chown dovecot:dovecot "''${link%/*/*}" 2>/dev/null || true
          chmod 0770 "''${link%/*/*}" 2>/dev/null || true
          printf '%s\n' "$link" >> "$EXPECTED"
          # No folder subscription is needed here: the link points at the
          # canonical Maildir, so the alias login reads the very same
          # `subscriptions` file as the real account.  Subscribing through it
          # again would rewrite that file once per folder per alias on every
          # run, which for florian's four functional addresses meant about
          # 2 900 doveadm calls every five minutes for no effect.
        done
      done < "$ACCOUNTS"

      # Prune links for addresses that were removed from Kanidm.  Only
      # top-level maildir symlinks are candidates; real mailboxes are
      # directories and are never matched.
      find /var/vmail -mindepth 3 -maxdepth 3 -type l -name maildir 2>/dev/null |
      while read -r link; do
        if ! grep -Fxq "$link" "$EXPECTED" 2>/dev/null; then
          rm -f "$link"
          rmdir "''${link%/maildir}" 2>/dev/null || true
          echo "pruned $link"
        fi
      done
    '';
  };

  systemd.timers.mail-alias-mailboxes = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "*:0/5";
      Persistent = true;
    };
  };

  # Read-only IMAP bridge for Open WebUI. Open WebUI calls it as an OpenAPI
  # tool server and forwards the authenticated user's address in
  # X-OpenWebUI-User-Email; the bridge impersonates exactly that mailbox via
  # the Dovecot master user below. It is reachable only from Open WebUI's
  # container address (and loopback for debugging).
  systemd.services.mail-api-secrets = {
    description = "Provision Dovecot master password for the mail API";
    wantedBy = [ "mail-api.service" "dovecot.service" ];
    before = [ "mail-api.service" "dovecot.service" ];
    serviceConfig.Type = "oneshot";
    path = [ pkgs.openssl pkgs.coreutils ];
    script = ''
      set -euo pipefail
      D=/var/lib/secrets/mail/api
      install -d -m 0750 "$D"
      if [ ! -s "$D/master-password" ]; then
        openssl rand -hex 24 > "$D/master-password"
      fi
      chmod 600 "$D/master-password"
    '';
  };

  systemd.services.mail-api = {
    description = "Read-only IMAP API for Open WebUI";
    wantedBy = [ "multi-user.target" ];
    after = [ "dovecot.service" "mail-api-secrets.service" ];
    requires = [ "dovecot.service" "mail-api-secrets.service" ];
    # pdftotext is used to extract text from PDF attachments.
    path = [ pkgs.poppler-utils ];
    serviceConfig = {
      DynamicUser = true;
      ExecStart = "${pkgs.python3}/bin/python3 ${./mail-api.py}";
      LoadCredential = "imap-master-password:/var/lib/secrets/mail/api/master-password";
      Environment = [
        "MAIL_API_ADDR=10.20.20.13"
        "MAIL_API_PORT=8081"
        "MAIL_API_MASTER_USER=mailapi"
        # Open WebUI binds an IPv6-only [::]:8080, so use its v6 address.
        "MAIL_API_OPENWEBUI_AUTH_URL=http://[fd01::24]:8080/api/v1/auths/"
      ];
      Restart = "on-failure";
      RestartSec = "5s";
      NoNewPrivileges = true;
      PrivateTmp = true;
      ProtectSystem = "strict";
      ProtectHome = true;
      RestrictAddressFamilies = [ "AF_INET" "AF_INET6" ];
    };
  };

  # ManageSieve master user for Roundcube. The password is generated once in
  # the shared secrets tree; only the derived passwd-file is written to /run.
  # Roundcube reads the same secret from the shared mount.
  systemd.services.managesieve-master-user = {
    description = "Generate Dovecot master passwd for ManageSieve and the mail API";
    wantedBy = [ "dovecot.service" ];
    before = [ "dovecot.service" ];
    after = [ "mail-api-secrets.service" ];
    requires = [ "mail-api-secrets.service" ];
    serviceConfig.Type = "oneshot";
    path = with pkgs; [ openssl coreutils ];
    script = ''
      set -euo pipefail
      SECRET=/var/lib/secrets/ssl/minnecker.com/managesieve-master-password
      API_SECRET=/var/lib/secrets/mail/api/master-password
      if [ ! -s "$SECRET" ]; then
        echo "ERROR: $SECRET is missing; generate it with 'openssl rand -hex 32'" >&2
        exit 1
      fi
      install -d -m 0750 -o dovecot2 -g dovecot2 /run/dovecot-auth
      PW=$(cat "$SECRET")
      API_PW=$(cat "$API_SECRET")
      printf 'sieveadmin:{PLAIN}%s\nmailapi:{PLAIN}%s\n' "$PW" "$API_PW" > /run/dovecot-auth/master-users
      chown dovecot2:dovecot2 /run/dovecot-auth/master-users
      chmod 0600 /run/dovecot-auth/master-users
    '';
  };

  systemd.services.dovecot-stats-exporter = {
    description = "Export Dovecot stats to Prometheus textfile";
    serviceConfig.Type = "oneshot";
    path = [ pkgs.dovecot pkgs.coreutils pkgs.gawk ];
    script = ''
      set -euo pipefail
      OUT=/var/lib/node-exporter-textfile/dovecot.prom
      TMP=$(mktemp /var/lib/node-exporter-textfile/.dovecot-prom.XXXXXX)
      trap 'rm -f "$TMP"' EXIT
      # Dovecot 2.4 removed the --format prometheus option; parse the
      # tab-separated stats dump. The dump only contains rows once the
      # stats service has collected events.
      doveadm stats dump 2>/dev/null | \
        ${pkgs.gawk}/bin/gawk 'BEGIN{FS="\t"} NR>1 && $1!="" {gsub(/\./,"_",$1); gsub(/[^A-Za-z0-9_]/,"_",$2); printf "dovecot_%s_%s_count %s\n", $1, $2, $3; printf "dovecot_%s_%s_sum %s\n", $1, $2, $4}' > "$TMP" || true
      if [ -s "$TMP" ]; then
        chmod 0644 "$TMP"
        mv -f "$TMP" "$OUT"
      fi
    '';
  };
  systemd.timers.dovecot-stats-exporter = {
    description = "Periodically export Dovecot stats";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "*:0/1";
      Unit = "dovecot-stats-exporter.service";
    };
  };

  # Postfix queue depth, size and recipient count from `postqueue -j`.
  # Node exporter's textfile collector exposes these to Prometheus.
  systemd.services.postfix-queue-exporter = {
    description = "Export Postfix queue metrics to Prometheus textfile";
    serviceConfig.Type = "oneshot";
    path = [ pkgs.postfix pkgs.python3 pkgs.coreutils ];
    script = ''
      set -euo pipefail
      OUT=/var/lib/node-exporter-textfile/postfix.prom
      TMP=$(mktemp /var/lib/node-exporter-textfile/.postfix-prom.XXXXXX)
      trap 'rm -f "$TMP"' EXIT
      postqueue -j 2>/dev/null | ${pkgs.python3}/bin/python3 ${./queue-metrics.py} > "$TMP" || true
      if [ -s "$TMP" ]; then
        chmod 0644 "$TMP"
        mv -f "$TMP" "$OUT"
      fi
    '';
  };
  systemd.timers.postfix-queue-exporter = {
    description = "Periodically export Postfix queue metrics";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "*:0/1";
      Unit = "postfix-queue-exporter.service";
    };
  };

  # Maildir visibility check: message files on disk vs. what Dovecot indexes
  # vs. what clients are subscribed to.  Both mail scares on this host were
  # invisible *folders*, not lost messages, and neither a disk-usage nor a
  # queue check can see them.  See mail-health-metrics.py.
  systemd.services.mail-health-exporter = {
    description = "Export Maildir visibility metrics to Prometheus textfile";
    serviceConfig.Type = "oneshot";
    path = [ pkgs.dovecot pkgs.python3 pkgs.coreutils ];
    script = ''
      set -euo pipefail
      OUT=/var/lib/node-exporter-textfile/mail-health.prom
      TMP=$(mktemp /var/lib/node-exporter-textfile/.mail-health-prom.XXXXXX)
      trap 'rm -f "$TMP"' EXIT
      ${pkgs.python3}/bin/python3 ${./mail-health-metrics.py} > "$TMP"
      if [ -s "$TMP" ]; then
        chmod 0644 "$TMP"
        mv -f "$TMP" "$OUT"
      fi
    '';
  };
  systemd.timers.mail-health-exporter = {
    description = "Periodically check that every message on disk is reachable";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "*:0/15";
      Persistent = true;
      Unit = "mail-health-exporter.service";
    };
  };



  # Postfix HELO/relay rejects and SASL/Dovecot auth failures are handled by
  # fail2ban. CrowdSec's stock Postfix parser still does not match journald
  # here, so automatic mail-IP blocking must not depend on it.
  services.fail2ban = {
    enable = true;
    jails = {
      postfix-helo = {
        enabled = true;
        filter = "postfix-helo";
        settings = {
          backend = "systemd";
          journalmatch = "_SYSTEMD_UNIT=postfix.service";
          port = "25,465,587";
          maxretry = 1;
          findtime = "10m";
          bantime = "1d";
        };
      };
      postfix-relay = {
        enabled = true;
        filter = "postfix-relay";
        settings = {
          backend = "systemd";
          journalmatch = "_SYSTEMD_UNIT=postfix.service";
          port = "25,465,587";
          maxretry = 1;
          findtime = "10m";
          bantime = "7d";
        };
      };
      postfix-sasl = {
        enabled = true;
        filter = "postfix-sasl";
        settings = {
          backend = "systemd";
          journalmatch = "_SYSTEMD_UNIT=postfix.service";
          port = "25,465,587";
          maxretry = 5;
          findtime = "10m";
          bantime = "1d";
        };
      };
      dovecot-auth = {
        enabled = true;
        filter = "dovecot-auth";
        settings = {
          backend = "systemd";
          journalmatch = "_SYSTEMD_UNIT=dovecot.service";
          port = "143,993,110,995,4190";
          maxretry = 3;
          findtime = "10m";
          bantime = "1d";
        };
      };
    };
  };
  environment.etc."fail2ban/filter.d/postfix-helo.conf".text = ''
    [Definition]
    failregex = .*NOQUEUE: reject: RCPT from .*\[<HOST>\]: [0-9]+ [0-9.]+ <[^>]*>: Helo command rejected: .*$
    ignoreregex =
  '';
  environment.etc."fail2ban/filter.d/postfix-relay.conf".text = ''
    [Definition]
    failregex = .*NOQUEUE: reject: RCPT from .*\[<HOST>\]: [0-9]+ [0-9.]+ <[^>]*>: Relay access denied.*$
    ignoreregex =
  '';
  environment.etc."fail2ban/filter.d/postfix-sasl.conf".text = ''
    [Definition]
    failregex = .*warning: .*\[<HOST>\]: SASL (?:LOGIN|PLAIN|(?:CRAM|DIGEST)-MD5) authentication failed:.*$
    ignoreregex =
  '';
  environment.etc."fail2ban/filter.d/dovecot-auth.conf".text = ''
    [Definition]
    failregex = .*(?:auth failed|Authentication failed).*rip=<HOST>.*$
    ignoreregex =
  '';

  # CrowdSec: parse Postfix/Dovecot logs from journald and ban abusive
  # source IPs at the firewall. This complements fail2ban for the cases
  # adds protocol-aware detections on top of rspamd (which filters message
  # content, not SMTP/IMAP client behaviour). Decisions are shared through
  # the central LAPI with every CrowdSec bouncer.
  # The mail agent's Postfix/Dovecot acquisitions do not parse journald in
  # this CrowdSec version. Fail2ban covers mail auth/HELO/relay abuse, and the
  # separate firewall bouncer still enforces central LAPI decisions. Keep the
  # agent disabled to avoid a permanently failing service and wasted CPU.
  # recursiveUpdate, not `//`: the two layout branches both contribute keys
  # under `settings`, and a shallow merge would drop the LAPI credentials from
  # whichever side came first.
  services.crowdsec = lib.recursiveUpdate {
    enable = true;
    # Same proxmox-lxc empty-hostname caveat as on nixnginx.
    name = "nixmail";
    autoUpdateService = true;
    hub.collections = [ "crowdsecurity/postfix" "crowdsecurity/dovecot" ];
    # The collection install does not enable the base parsers; without these the
    # journald lines never reach postfix-logs and every line is unparsed.
    hub.parsers = [
      "crowdsecurity/syslog-logs"
      "crowdsecurity/dateparse-enrich"
      "crowdsecurity/whitelists"
    ];
    # Postfix/Dovecot auth and HELO/relay rejects are handled by fail2ban
    # (the stock CrowdSec Postfix parser does not match journald here). Mail
    # still enforces central LAPI decisions through its firewall bouncer.
    # Postfix HELO/relay/SASL abuse is handled by fail2ban because the stock
    # CrowdSec Postfix parser does not match journald; keep only the working
    # Dovecot acquisition here.
  } (if crowdsecTyped then {
    # nixos-26.11: settings.config is the config.yaml body, acquisitions is a
    # first-class option.
    #
    # WARNING about this block: settings.config is a *freeform* submodule, so
    # evaluation accepts any key at all. Two wrong guesses here both evaluated
    # cleanly and then failed at activation, because `crowdsec -t` in
    # ExecStartPre rejects unknown fields:
    #
    #   * settings.general.X does NOT become settings.config.general.X. The old
    #     option was named "general" as a name for "the config.yaml body", not
    #     as a key inside it -- the `general` level has to be dropped.
    #   * settings.lapi.credentialsFile does NOT become
    #     api.server.credentials_path: crowdsec's LocalApiServerCfg has no such
    #     field. Machine credentials belong to the *client*, which is also what
    #     the packaged default config.yaml shows.
    #
    # The keys must match ${cfg.package}/share/crowdsec/config/config.yaml for
    # the packaged CrowdSec version, not the 26.05 option names. Check with
    # `crowdsec -c <merged> -t` before rebuilding a host on it.
    settings.config = {
      api.client.credentials_path = "/var/lib/crowdsec/mail-machine.yaml";
      api.server = {
        enable = false;
        listen_uri = "127.0.0.1:8080";
      };
      prometheus.listen_addr = "0.0.0.0";
      # nixos-26.11 also moved the state directory: the 26.05 module hardcoded
      # data_dir = /var/lib/crowdsec/state, the new default is
      # /var/lib/crowdsec/data. Taken at face value the upgrade abandons the
      # existing database and hub in state/ and opens a fresh pair, and it
      # silently disconnects the GeoIP databases -- the tmpfiles rules near the
      # top of this file install them as /var/lib/crowdsec/state/GeoLite2-*.mmdb,
      # so country/ASN would simply stop being enriched into decisions. Pinning
      # the old path keeps both. db_path/hub_dir/index_path are option defaults
      # interpolated from data_dir, so they follow it.
      #
      # Same reasoning applies to nixnginx, only worse: its state/ holds the
      # central LAPI database that every other host reports to, so an upgrade
      # must not be allowed to relocate it either.
      config_paths.data_dir = "/var/lib/crowdsec/state";
    };
    settings.acquisitions = [
      {
        source = "journalctl";
        journalctl_filter = [ "_SYSTEMD_UNIT=dovecot.service" ];
        labels = { type = "syslog"; };
      }
    ];
  } else {
    # nixos-26.05 layout, kept so the channel can be rolled back.
    settings.lapi.credentialsFile = "/var/lib/crowdsec/mail-machine.yaml";
    settings.general = {
      api.server = {
        enable = false;
        listen_uri = "127.0.0.1:8080";
      };
      prometheus.listen_addr = "0.0.0.0";
    };
    localConfig.acquisitions = [
      {
        source = "journalctl";
        journalctl_filter = [ "_SYSTEMD_UNIT=dovecot.service" ];
        labels = { type = "syslog"; };
      }
    ];
  });

  # Never ban the Proxmox host's own public addresses (DNAT/hairpin traffic).
  #
  # Installed as a stage file under environment.etc on both channels rather than
  # through localConfig.parsers. Two reasons, both learned the hard way on
  # nixnginx (see the comment on the same file there): the module installs
  # localConfig stage files as tmpfiles `L+` entries whose names embed the
  # derivation hash and are never pruned, so an edit leaves an orphan that
  # re-declares the same parser name and CrowdSec then ignores one of the two at
  # random; and on 26.11 localConfig no longer exists at all.
  environment.etc."crowdsec/parsers/s02-enrich/99-local-whitelist-hosts.yaml".source =
    (pkgs.formats.yaml { }).generate "local-whitelist-hosts.yaml" {
      name = "local/whitelist-hosts";
      description = "Whitelist the Proxmox host public addresses";
      # The operator's own addresses are deliberately absent: the household has
      # a dynamic IPv4 and a renumbered IPv6 prefix, so an allowlist would rot
      # silently and give false confidence.
      whitelist = {
        reason = "proxmox host public ip";
        cidr = [ "178.63.124.242/32" "195.201.13.200/32" ];
      };
    };

  services.crowdsec-firewall-bouncer = {
    enable = true;
    # Pull decisions from the central LAPI on nixnginx.
    registerBouncer.enable = false;
    secrets.apiKeyPath = "/var/lib/crowdsec/mail-bouncer.key";
    settings.api_url = "http://10.20.20.14:8080";
  };
  # Same NixOS 26.05 crowding module workarounds as on nixnginx: shared
  # /var/lib/crowdsec must be writable by the static crowdsec user, and the
  # bouncer's raw cscli call needs /etc/crowdsec/config.yaml.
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
  # The bouncer registers itself with a raw `cscli` call, which needs
  # /etc/crowdsec/config.yaml to exist.
  #
  # On nixos-26.05 the module never wrote that file, so it is generated here
  # from settings.general -- the config.yaml body in the old layout.
  #
  # On nixos-26.11 the module owns the path: it installs config.yaml as a
  # tmpfiles symlink to the packaged default and puts settings.config into
  # config.yaml.local, which CrowdSec merges on top. Pointing this entry at the
  # same packaged default keeps the two writers in agreement instead of racing
  # over one path, and the upstream override mechanism still applies.
  #
  # The channel choice happens inside a single declaration rather than through
  # mkIf/optionalAttrs. Naming the sub-option at all makes the attrsOf submodule
  # demand a value for .source, so a condition that evaluates to false still
  # aborts with "accessed but has no value defined"; and a module file may not
  # mix top-level option declarations with `config =`.
  environment.etc."crowdsec/config.yaml".source =
    if crowdsecTyped then
      "${config.services.crowdsec.package}/share/crowdsec/config/config.yaml"
    else
      (pkgs.formats.yaml { }).generate "crowdsec.yaml"
        config.services.crowdsec.settings.general;

  # Notes: Ensure DKIM private key remains outside the Nix store at
  # /var/lib/secrets/mail/dkim/minnecker.com.private and is readable by rspamd.

  # DMARC + TLS-RPT report processing (parsedmarc).
  #
  # parsedmarc reads DMARC/TLS-RPT aggregate mail DIRECTLY FROM DISK via
  # its Maildir input — no IMAP, no POSIX password. The routing sieve
  # files report mail into the hidden ".Reports" mailbox, which Dovecot
  # stores on disk as florian's maildir subfolder:
  #
  #   /var/vmail/minnecker.com/florian/maildir/.Reports/
  #
  # parsedmarc runs as the dovecot mail user (see the systemd override
  # below) so it can read that Maildir. Reports are deleted after parsing
  # (raw aggregates aren't worth keeping once ingested) -- via [mailbox]
  # delete, NOT [maildir] delete: parsedmarc ignores the latter, and with it
  # ignored every report was instead moved into an archive folder that Dovecot
  # cannot read (see the visibility note below). The digest is
  # sent via our own submission on loopback WITHOUT authentication
  # (the recipient is a local virtual address, so reject_unauth_destination
  # passes and the alias/catch-all maps resolve it), so there is NO
  # operator-managed secret for parsedmarc at all.
  #
  # postmaster@, reports@, quarantine@ and the *@domain catch-alls are
  # Kanidm mail attributes on florian, not Postfix aliases.
  services.parsedmarc = {
    enable = true;

    provision = {
      localMail.enable = false;
      geoIp = false;
      grafana.datasource = false;
      grafana.dashboard = false;
    } // lib.optionalAttrs (!parsedmarcHasOpensearch) {
      elasticsearch = false;
    };

    # Config is generated from `parsedmarcIni` (top of file) and injected by
    # the overridden unit below, not from the module's settings renderer.
    settings = { };
  };

  # The stock parsedmarc NixOS module runs the service as a throwaway
  # DynamicUser and its ExecStartPre does `chown parsedmarc:parsedmarc` on the
  # generated ini — neither works here: there is no such user (DynamicUser is
  # off) and Dovecot-owned Maildirs need the dovecot user to read them.
  #
  # Replace the unit: run as the dovecot mail user (owner of /var/vmail), in
  # the host user namespace (so the dovecot UID is visible), and point it at
  # our rendererd ini. Ensure dovecot and the LDA-delivery path are up first.
  systemd.services.parsedmarc = {
    after = [ "dovecot.service" "postfix.service" ];
    # Only the timer may trigger a run. The upstream module pulls the unit
    # into multi-user.target, so every `nixos-rebuild switch` starts it (the
    # unit is inactive between runs) and mails a digest. Persistent=true on
    # the timer still catches up a missed daily run after a reboot.
    wantedBy = lib.mkForce [ ];
    # ExecStartPost shells out to `doveadm` (maildir-flatten-nested.py), and a
    # unit's PATH is built only from this service's declared dependencies --
    # parsedmarc does not pull Dovecot in, so the step failed with
    # FileNotFoundError: 'doveadm' on every run from 2026-11-23 onwards: the
    # unit reported failed daily and the nested .Archive scaffolding stayed in
    # the Maildir. Same path list the mail-health exporter uses.
    path = [ pkgs.dovecot pkgs.coreutils ];
    serviceConfig = lib.mkForce {
      # one-shot scan; ExecStartPost must only run once parsedmarc exited
      Type = "oneshot";
      User = "dovecot";
      Group = "dovecot";
      RuntimeDirectory = "parsedmarc";
      RuntimeDirectoryMode = "0755";
      ExecStartPre = "+${pkgs.writeShellScript "parsedmarc-pre" ''
        install -m 0640 -o dovecot -g dovecot ${parsedmarcIni} /run/parsedmarc/parsedmarc.ini
      ''}";
      ExecStart = "${pkgs.parsedmarc}/bin/parsedmarc -c /run/parsedmarc/parsedmarc.ini";
      # parsedmarc creates its archive folders unconditionally (create_folders
      # defaults to True even with delete=true), and its Maildir connection
      # builds them with Python's mailbox.Maildir, which NESTS subfolders:
      # .Reports/.Archive/<category>.  Dovecot's maildir++ layout keeps every
      # mailbox in ONE flat directory of the Maildir root, so such a tree is
      # not a mailbox at all -- anything written into it is invisible to every
      # IMAP client.  With [mailbox] delete no messages end up there, but the
      # empty scaffolding still appears every run, so this prunes it -- and it
      # would still rescue the messages themselves if deletion ever regressed.
      ExecStartPost = "+${pkgs.python3}/bin/python3 ${./maildir-flatten-nested.py} --maildir /var/vmail/minnecker.com/florian/maildir --user ${reportsUser} --nested .Reports/.Archive";
      RestrictAddressFamilies = [ "AF_UNIX" "AF_INET" "AF_INET6" ];
      PrivateUsers = false;
      ProtectHome = true;
      ProtectSystem = false;
    };
  };

  # parsedmarc's Maildir input is a one-shot scan (no IMAP watch), so run it
  # periodically instead of only once at boot.
  systemd.timers.parsedmarc = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      # One digest per day instead of one every 5 minutes. Empty aggregate
      # reports still produce an empty attachment; if the digest is not
      # wanted at all, remove the [smtp] section from parsedmarcIni.
      OnCalendar = "*-*-* 06:00:00";
      RandomizedDelaySec = "15m";
      Persistent = true;
    };
  };
}
