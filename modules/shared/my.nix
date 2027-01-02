# Single source of truth for per-host values (replaces the old servers `vars`).
# Defaults live here; private values come from nix-secrets soft secrets
# (merged by lib/soft.nix); a host file overrides either with a plain assignment.
{ config, lib, ... }:

let
  inherit (lib) mkOption types;

  str =
    default:
    mkOption {
      type = types.str;
      inherit default;
    };
  required = mkOption { type = types.str; };
  subdomains = lib.mapAttrs (_: default: { subdomain = str default; });
in
{
  options.my = {
    # RustFS servers every job on this machine backs up to, by the storage host's
    # my.server.location (served at backups.<location>.<domain>). The first is
    # the default restore source. The storage host grants each source its bucket.
    # Empty on a machine that can't reach any: all its jobs then go to B2.
    restic.rustfsTargets = mkOption {
      type = types.listOf types.str;
      default = [ "vela" ];
    };
    resticBackup = mkOption {
      type = types.attrsOf (
        types.submodule {
          options = {
            enable = lib.mkEnableOption "";
            # Also back up to Backblaze B2, which has little free space.
            critical = lib.mkEnableOption "";
            user = mkOption {
              type = types.str;
              default = "root";
            };
            healthchecks.enable = lib.mkEnableOption "";
            # systemd LoadCredential entries ("id:/path") made available to the job via
            # $CREDENTIALS_DIRECTORY, so it can read secrets without running as root
            loadCredentials = mkOption {
              type = types.listOf types.str;
              default = [ ];
            };
            # Runs after the job succeeds or fails, as its own unit with the same user and
            # credentials. Use instead of backupCleanupCommand (ExecStopPost), which runs
            # after systemd has already removed the credentials.
            cleanupCommand = mkOption {
              type = types.nullOr types.lines;
              default = null;
            };
            restoreApplication = mkOption {
              type = types.nullOr types.package;
              default = null;
              description = "Optional application restore program taking a verified staging directory.";
            };
            extraConfig = mkOption {
              type = types.attrsOf types.anything;
              default = { };
            };
          };
        }
      );
      default = { };
    };

    domain = required;
    email = required;
    # Private domains a host serves or connects to, by a neutral key, e.g.
    # "postmaster@${config.my.domains.main}". Values come from soft secrets.
    domains = mkOption {
      type = types.attrsOf types.str;
      default = { };
    };
    # Mail relay services send notifications through (the mailserver on iss).
    # The `from` address is also the SMTP login. Hosts set passwordFile.
    smtp = {
      host = required;
      port = mkOption {
        type = types.port;
        default = 465;
      };
      from = str "no-reply@${config.my.domain}";
      passwordFile = mkOption { type = types.str; };
    };
    # Frigate's cameras by name: services.frigate.cameras without passwordFile,
    # which the host fills from sops. Values come from soft secrets.
    frigate.cameras = mkOption {
      type = types.attrsOf (types.attrsOf types.str);
      default = { };
    };
    # Names of Oudwins' private GitHub repos Forgejo mirrors
    # (hosts/tubby/forgejo-mirrors.nix). Values come from soft secrets.
    forgejo.privateGithubMirrors = mkOption {
      type = types.listOf types.str;
      default = [ ];
    };
    navidrome.usersFile = mkOption {
      type = types.nullOr types.str;
      default = null;
      description = "JSON file mapping Navidrome usernames to their initial passwords.";
    };
    # Where servers push their logs and metrics
    # (logs-agent.nix and metrics-agent.nix in modules/nixos/services/metrics): tubby.
    telemetry.url = str "https://${config.my.services.telemetry.subdomain}.t.${config.my.domain}";
    # MagicDNS suffix of the tailnet, e.g. "tailXXXX.ts.net".
    tailnet = required;
    # Single sign-on (modules/nixos/services/sso). Service modules that support
    # it wire themselves up when it is enabled; services.<name> = false opts one out.
    sso = {
      enable = lib.mkEnableOption "SSO from the caller's Tailscale identity";
      services = mkOption {
        type = types.attrsOf types.bool;
        default = { };
        example = {
          grafana = false;
        };
      };
      # Named sets of service names. The built-in "admin" tag is every service.
      tags = mkOption {
        type = types.attrsOf (types.listOf types.str);
        default = { };
      };
      # Keyed by Tailscale login name.
      users = mkOption {
        type = types.attrsOf (
          types.submodule {
            options.tags = mkOption { type = types.listOf types.str; };
          }
        );
        default = { };
      };
    };
    username = str "tmx";
    initialPassword = str "nixos";

    networking = {
      sshMasterKeyPath = str "/etc/ssh/ssh_master_key";
    };

    providers.openrouter.baseURL = str "https://openrouter.ai/api/v1";

    services = {
      baseDataDir = str "/var/lib";
      media = subdomains {
        prowlarr = "prowlarr";
        lidarr = "lidarr";
        slskd = "slskd";
        soulbeet = "soulbeet";
        radarr = "radarr";
        sonarr = "sonarr";
        bazarr = "bazarr";
        jellyseerr = "jellyseerr";
        jellyfin = "media";
        navidrome = "navidrome";
        audiobookshelf = "books";
      };
    }
    // subdomains {
      nextcloud = "cloud";
      onlyoffice = "office";
      transmission = "tors";
      paperless = "paper";
      shiori = "shiori";
      freshrss = "rss";
      rssfeeds = "feeds";
      syncthing = "syncthing";
      grafana = "grafana";
      telemetry = "telemetry";
      ntfy = "ntfy";
      vaultwarden = "warden";
      solidtime = "time";
      immich = "immich";
      frigate = "frigate";
      mealie = "mealie";
      memos = "memos";
      executor = "executor";
      hermes = "hermes";
      llmproxy = "llmproxy";
      t3code = "t3";
      artifacts = "artifacts";
      firecrawl = "firecrawl";
      wifiControl = "wifi";
      exitNode = "exitnode";
      forgejo = "forgejo";
      manager = "manager";
      couchdb = "couchdb";
      whatsapp = "whatsapp";
      socialmemory = "memory";
      socialmemorySync = "memory-sync";
    };

    # How `just deploy <host>` reaches this machine. null = not deployable remotely.
    deploy = {
      host = mkOption {
        type = types.nullOr types.str;
        default = null;
      };
      user = str "root";
      port = mkOption {
        type = types.port;
        default = builtins.head (lib.attrByPath [ "services" "openssh" "ports" ] [ 22 ] config);
      };
      buildOnTarget = mkOption {
        type = types.bool;
        default = false;
      };
    };
  };
}
