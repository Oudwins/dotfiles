# Every my.resticBackup job writes to each RustFS server in my.restic.rustfsTargets,
# and critical jobs also to Backblaze B2. A machine with no RustFS target sends
# every job to B2. restic-backups-<job> prepares the data
# once on the job's timer, starts one worker per destination
# (restic-backups-<job>-<destination>) and fails if any of them fails, then runs
# the cleanup. restic-<job> is the job's first destination.
{
  config,
  configLib,
  pkgs,
  lib,
  ...
}:
let
  cfg = lib.filterAttrs (_: value: value.enable) config.my.resticBackup;
  inherit (config.my.restic) rustfsTargets;
  host = config.networking.hostName;
  group = config.users.groups.backup.name;
  toB2 = value: value.critical || !useRustfs;
  anyCritical = lib.any toB2 (lib.attrValues cfg);
  healthchecksEnable = lib.any (value: value.healthchecks.enable) (lib.attrValues cfg);
  # NixOS Restic's default schedule, unless the job sets one (null: manual only).
  timerConfig =
    value:
    value.extraConfig.timerConfig or {
      OnCalendar = "daily";
      Persistent = true;
    };

  destinations = value: rustfsTargets ++ lib.optional (toB2 value) "b2";
  worker = name: destination: "${name}-${destination}";
  workerUnit = name: destination: "restic-backups-${worker name destination}.service";

  secret = name: config.sops.secrets.${name}.path or "/run/secrets/${name}";
  rustfsEnvironment =
    config.sops.templates."restic-rustfs.env".path or "/run/secrets/restic/rustfs-environment";
  useRustfs = rustfsTargets != [ ];
  b2Repository =
    name:
    config.sops.templates."restic-repository-${name}".path or "/run/secrets/restic/repository-${name}";

  # Path-style requests to the storage host's nginx, which only forwards bucket paths.
  repository =
    name: destination:
    if destination == "b2" then
      {
        repositoryFile = b2Repository name;
        environmentFile = secret "restic/environment";
      }
    else
      {
        repository = "s3:https://backups.${destination}.${config.my.domain}/restic-${host}/${name}";
        environmentFile = rustfsEnvironment;
        extraOptions = [
          "s3.bucket-lookup=path"
          "s3.region=us-east-1"
        ];
      };
in
{
  config = lib.mkIf (cfg != { }) {
    assertions = [
      {
        assertion = lib.allUnique rustfsTargets && !(lib.elem "b2" rustfsTargets);
        message = "my.restic.rustfsTargets must be unique and must not contain b2";
      }
    ];

    environment.systemPackages = [
      (pkgs.callPackage ../../../pkgs/backups {
        jobs = lib.mapAttrs (name: job: {
          sources = lib.genAttrs (destinations job) (destination: "restic-${worker name destination}");
          apply = if job.restoreApplication == null then null else lib.getExe job.restoreApplication;
        }) cfg;
      })
    ]
    # Restore helpers keep using restic-<job>, which opens its first destination.
    ++ lib.mapAttrsToList (
      name: value:
      pkgs.writeShellScriptBin "restic-${name}" ''
        exec restic-${worker name (lib.head (destinations value))} "$@"
      ''
    ) cfg;

    systemd.tmpfiles.rules =
      lib.optionals (!config.my.sops.enable) (
        [
          "z /run/secrets/restic/password 440 root ${group} -"
          "z /run/secrets/restic/rustfs-environment 440 root ${group} -"
          "z /run/secrets/healthchecks-ping-key 440 root ${group} -"
        ]
        ++ lib.optional anyCritical "z /run/secrets/restic/environment 440 root ${group} -"
        ++ lib.mapAttrsToList (name: _: "z ${b2Repository name} 440 root ${group} -") (
          lib.filterAttrs (_: toB2) cfg
        )
      )
      ++ lib.concatLists (
        lib.mapAttrsToList (
          name: value:
          map (
            destination:
            "d /var/cache/restic-backups-${worker name destination} 700 ${value.user} ${value.user} -"
          ) (destinations value)
        ) cfg
      );

    # adds users from the resticBackup.user option to the backup group
    users.groups.backup.members = builtins.filter (user: user != config.users.users.root.name) (
      lib.mapAttrsToList (_: value: value.user) cfg
    );

    sops = lib.optionalAttrs config.my.sops.enable (
      let
        permissions = {
          mode = "440";
          inherit group;
        };
      in
      {
        secrets = {
          "restic/password" = permissions;
          # Shared with the storage hosts, which grant this machine its bucket.
          "restic/rustfs-secret-key" = lib.mkIf useRustfs (
            permissions
            // {
              sopsFile = configLib.secretFile "sops/shared/restic-${host}.yaml";
            }
          );
          "restic/repo" = lib.mkIf anyCritical permissions;
          "restic/environment" = lib.mkIf anyCritical permissions;
          "healthchecks-ping-key" = lib.mkIf healthchecksEnable permissions;
        };
        templates =
          lib.optionalAttrs useRustfs {
            "restic-rustfs.env" = permissions // {
              content = ''
                AWS_ACCESS_KEY_ID=restic-${host}
                AWS_SECRET_ACCESS_KEY=${config.sops.placeholder."restic/rustfs-secret-key"}
              '';
            };
          }
          // lib.mapAttrs' (
            name: _:
            lib.nameValuePair "restic-repository-${name}" (
              permissions
              // {
                content = "${config.sops.placeholder."restic/repo"}/${host}.${name}";
              }
            )
          ) (lib.filterAttrs (_: toB2) cfg);
      }
    );

    # Workers only upload: preparation, cleanup and the timer belong to the job.
    services.restic.backups = lib.mkMerge (
      lib.mapAttrsToList (
        name: value:
        lib.listToAttrs (
          map (
            destination:
            lib.nameValuePair (worker name destination) (
              {
                inherit (value) user;
                initialize = true;
                passwordFile = secret "restic/password";
                pruneOpts = [
                  "--keep-daily 7"
                  "--keep-weekly 4"
                  "--keep-monthly 6"
                  "--keep-yearly 1"
                ];
              }
              // removeAttrs value.extraConfig [
                "backupPrepareCommand"
                "backupCleanupCommand"
                "timerConfig"
              ]
              // repository name destination
              // {
                timerConfig = null;
              }
            )
          ) (destinations value)
        )
      ) cfg
    );

    systemd.timers = lib.mapAttrs' (
      name: value:
      lib.nameValuePair "restic-backups-${name}" {
        wantedBy = [ "timers.target" ];
        timerConfig = timerConfig value;
      }
    ) (lib.filterAttrs (_: value: timerConfig value != null) cfg);

    systemd.services = lib.mkMerge [
      (lib.mapAttrs' (
        name: value:
        lib.nameValuePair "restic-backups-${name}" {
          description = "Restic backup ${name}";
          restartIfChanged = false;
          preStart = lib.mkIf (
            value.extraConfig.backupPrepareCommand or null != null
          ) "${pkgs.writeScript "backupPrepareCommand" value.extraConfig.backupPrepareCommand}";
          postStop = lib.mkIf (
            value.extraConfig.backupCleanupCommand or null != null
          ) "${pkgs.writeScript "backupCleanupCommand" value.extraConfig.backupCleanupCommand}";
          serviceConfig = {
            Type = "oneshot";
            User = value.user;
            # Check before preparation, including for manual systemctl starts.
            ExecStartPre = lib.mkIf (value.restoreApplication != null) (
              lib.mkBefore [
                "+${pkgs.util-linux}/bin/flock -n /run/restic-restore-${name}.lock ${pkgs.coreutils}/bin/true"
              ]
            );
            # Waits for every destination, and fails if any of them failed.
            ExecStart = "+${pkgs.systemd}/bin/systemctl start ${
              lib.concatMapStringsSep " " (workerUnit name) (destinations value)
            }";
            # A stopped job stops its workers before any cleanup runs.
            ExecStopPost = lib.mkBefore [
              "+${pkgs.systemd}/bin/systemctl stop ${
                lib.concatMapStringsSep " " (workerUnit name) (destinations value)
              }"
            ];
            LoadCredential = lib.mkIf (value.loadCredentials != [ ]) value.loadCredentials;
          };
          onSuccess = lib.mkIf (value.cleanupCommand != null) [ "restic-backups-${name}-cleanup.service" ];
          onFailure = lib.mkIf (value.cleanupCommand != null) [ "restic-backups-${name}-cleanup.service" ];
        }
      ) cfg)
      (lib.mapAttrs' (
        name: value:
        lib.nameValuePair "restic-backups-${name}-cleanup" {
          script = value.cleanupCommand;
          serviceConfig = {
            Type = "oneshot";
            User = value.user;
            LoadCredential = lib.mkIf (value.loadCredentials != [ ]) value.loadCredentials;
          };
        }
      ) (lib.filterAttrs (_: value: value.cleanupCommand != null) cfg))
    ];

    # backup healthchecks. Not yet tested TODO
    # systemd.services = lib.mkMerge [
    #   (lib.mapAttrs'
    #     (
    #       name: _:
    #         lib.nameValuePair "restic-backups-${name}" {
    #           wants = [ "healthcheck-ping@${name}-backup_start.service" ];
    #           onSuccess = [ "healthcheck-ping@${name}-backup.service" ];
    #           onFailure = [ "healthcheck-ping@${name}-backup_fail.service" ];
    #         }
    #     )
    #     (lib.filterAttrs (_: value: value.healthchecks.enable) cfg))

    #   (lib.mkIf healthchecksEnable {
    #     "healthcheck-ping@" = {
    #       description = "Pings healthcheck (%i)";
    #       serviceConfig.Type = "oneshot";
    #       scriptArgs = "%i";
    #       script = ''
    #         ${lib.getExe pkgs.curl} -fsS -m 10 --retry 5  https://hc-ping.com/$(cat ${
    #           config.sops.secrets."healthchecks-ping-key".path or "/run/secrets/healthchecks-ping-key"
    #         })/$(echo $1 | tr _ /)
    #       '';
    #     };
    #   })
    # ];
  };
}
