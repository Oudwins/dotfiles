# Declarative Forgejo repos. forgejo-repos.service (pkgs/forgejo-repos) creates each repo
# in services.forgejo.repos that is missing, applies its settings and adds its
# push mirrors, on boot and whenever the declarations change. It deletes
# nothing but the leftover of its own failed migration, so repos made in the
# UI are left alone. To re-apply settings
# changed in the UI: systemctl restart forgejo-repos
#
# It works as an admin named config.my.username, created on first run, whose
# password it sets from adminPasswordFile on every run, through a token kept in
# the state directory; delete the file for a new one.
#
# importFromGitea migrates every repo the same user sees in this machine's
# Gitea that Forgejo lacks, with history and LFS objects (not issues, PRs,
# releases or wikis), through a read-only Gitea token. Repos of other owners
# (orgs) fail, failing the run, until that owner exists in Forgejo.
{
  config,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.services.forgejo;
  gitea = config.services.gitea;
  inherit (lib) mkOption types;
  json = (pkgs.formats.json { }).type;
  admin = config.my.username;
  tokenFile = "${cfg.stateDir}/nix-repos-token";
  giteaTokenFile = "${cfg.stateDir}/gitea-import-token";
  # Credentials go in the *File options; inline ones would land in the store.
  inlineSecrets = lib.concatLists (
    lib.mapAttrsToList (
      name: repo:
      map (key: "${name}: ${key}") (
        lib.intersectLists [ "auth_token" "auth_password" "remote_password" ] (
          lib.attrNames repo.settings
          ++ lib.attrNames (lib.optionalAttrs (repo.migrate != null) repo.migrate)
          ++ lib.concatMap lib.attrNames repo.pushMirrors
        )
      )
    ) cfg.repos
  );
  secretFile =
    description:
    mkOption {
      type = types.nullOr types.str;
      default = null;
      inherit description;
    };
  configFile = pkgs.writeText "forgejo-repos.json" (
    builtins.toJSON {
      url = "http://localhost:${toString cfg.settings.server.HTTP_PORT}";
      inherit tokenFile;
      inherit (cfg) repos;
      gitea =
        if cfg.importFromGitea then
          {
            url = "http://localhost:${toString gitea.settings.server.HTTP_PORT}";
            tokenFile = giteaTokenFile;
          }
        else
          null;
    }
  );
in
{
  options.services.forgejo = {
    repos = mkOption {
      description = ''
        Repos by "owner/name". The owner must already exist in Forgejo.
        Field names are the Forgejo API's (https://forgejo.org/api/).
      '';
      default = { };
      example = lib.literalExpression ''
        {
          "tmx/dotfiles" = {
            settings = {
              description = "My dotfiles";
              private = false;
              has_wiki = false;
            };
            migrate = {
              clone_addr = "https://github.com/tmx/dotfiles";
              mirror = true;
            };
            pushMirrors = [
              {
                remote_address = "https://codeberg.org/tmx/dotfiles.git";
                remote_username = "tmx";
                passwordFile = config.sops.secrets."codeberg/token".path;
                sync_on_commit = true;
                interval = "0"; # on commit only
              }
            ];
          };
        }
      '';
      type = types.attrsOf (
        types.submodule {
          options = {
            settings = mkOption {
              type = json;
              default = { };
              description = "Body of PATCH /repos/{owner}/{repo}, applied on every run and on creation.";
            };
            migrate = mkOption {
              default = null;
              description = ''
                Body of POST /repos/migrate. When set, a missing repo is migrated
                from clone_addr (with LFS) instead of created empty; `mirror = true`
                keeps pulling from it. Only used to create the repo.
              '';
              type = types.nullOr (
                types.submodule {
                  freeformType = json;
                  options.authTokenFile = secretFile "File with the source's token, readable by forgejo.";
                }
              );
            };
            pushMirrors = mkOption {
              default = [ ];
              description = ''
                Bodies of POST /repos/{owner}/{repo}/push_mirrors, added when no
                mirror has their remote_address (compared without the user part,
                which Forgejo doesn't list). Existing mirrors are never changed
                or removed.
              '';
              type = types.listOf (
                types.submodule {
                  freeformType = json;
                  options.remote_address = mkOption { type = types.str; };
                  # Forgejo rejects a mirror without one; "0" syncs only on commit.
                  options.interval = mkOption {
                    type = types.str;
                    default = "8h0m0s";
                  };
                  options.passwordFile = secretFile "File with remote_password, readable by forgejo.";
                }
              );
            };
          };
        }
      );
    };
    # While on, migrations may reach any private or loopback address; turn it
    # off once the import is checked.
    importFromGitea = lib.mkEnableOption "importing this machine's Gitea repos";
    adminPasswordFile = mkOption {
      type = types.str;
      description = "File with the password of the admin config.my.username, readable by forgejo.";
    };
  };

  config = {
    assertions = [
      {
        assertion = inlineSecrets == [ ];
        message = "services.forgejo.repos: use passwordFile/authTokenFile instead of ${lib.concatStringsSep ", " inlineSecrets}";
      }
    ];

    # Gitea listens on localhost, which migrations may not reach otherwise.
    services.forgejo.settings.migrations.ALLOW_LOCALNETWORKS = lib.mkIf cfg.importFromGitea true;

    # Root, to hand Gitea's token to forgejo. forgejo-repos runs without it,
    # creating no empty repo then.
    systemd.services.forgejo-gitea-token = lib.mkIf cfg.importFromGitea {
      description = "Gitea token for Forgejo to import its repos";
      after = [ "gitea.service" ];
      requires = [ "gitea.service" ];
      environment = lib.getAttrs [
        "GITEA_WORK_DIR"
        "GITEA_CUSTOM"
      ] config.systemd.services.gitea.environment;
      path = [
        gitea.package
        pkgs.util-linux
      ];
      script = ''
        if [ ! -s ${giteaTokenFile} ]; then
          token=$(runuser -u ${gitea.user} -- gitea admin user generate-access-token --username ${admin} \
            --token-name "forgejo-import-$(date +%s)" --scopes read:repository,read:user --raw)
          install -m 600 -o ${cfg.user} -g ${cfg.group} /dev/stdin ${giteaTokenFile} <<< "$token"
        fi
      '';
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
      };
    };

    systemd.services.forgejo-repos = {
      description = "Create and configure the declared Forgejo repos";
      after = [ "forgejo.service" ] ++ lib.optional cfg.importFromGitea "forgejo-gitea-token.service";
      requires = [ "forgejo.service" ];
      wants = lib.optional cfg.importFromGitea "forgejo-gitea-token.service";
      wantedBy = [ "multi-user.target" ];
      environment = lib.getAttrs [
        "USER"
        "HOME"
        "FORGEJO_WORK_DIR"
        "FORGEJO_CUSTOM"
      ] config.systemd.services.forgejo.environment;
      path = [
        cfg.package
        pkgs.gawk
      ];
      script = ''
        if ! forgejo admin user list | awk 'NR > 1 && $2 == "${admin}" { found = 1 } END { exit !found }'; then
          forgejo admin user create --admin --username ${admin} --email ${config.my.email} \
            --password "$(< ${cfg.adminPasswordFile})" --must-change-password=false > /dev/null
        else
          forgejo admin user change-password --username ${admin} \
            --password "$(< ${cfg.adminPasswordFile})" --must-change-password=false > /dev/null
        fi
        if [ ! -s ${tokenFile} ]; then
          (umask 077; forgejo admin user generate-access-token --username ${admin} \
            --token-name "nix-repos-$(date +%s)" --scopes write:admin,write:repository,write:user --raw > ${tokenFile})
        fi
        exec ${lib.getExe pkgs.forgejo-repos} ${configFile}
      '';
      serviceConfig = {
        Type = "oneshot";
        # So a rebuild that changes the declarations runs it again.
        RemainAfterExit = true;
        User = cfg.user;
        Group = cfg.group;
      };
    };
  };
}
