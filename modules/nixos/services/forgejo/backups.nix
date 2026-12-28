{
  config,
  pkgs,
  lib,
  ...
}:
# For more info see restic-backup.nix
let
  serviceName = lib.last (lib.splitString "/" (builtins.toString ./.)); # Parent directory name
  cfg = config.services.forgejo;
in
{
  systemd.tmpfiles.rules = [ "d ${cfg.stateDir}/backup 700 ${cfg.user} ${cfg.group} -" ];

  my.resticBackup.${serviceName} = {
    enable = true;
    inherit (cfg) user;
    healthchecks.enable = true;

    extraConfig = {
      # consistent copy of the live sqlite db; the raw files are excluded below
      backupPrepareCommand = ''
        ${pkgs.sqlite}/bin/sqlite3 ${cfg.database.path} ".backup '${cfg.stateDir}/backup/forgejo.db'"
      '';
      paths = [
        cfg.repositoryRoot
        "${cfg.stateDir}/data"
        cfg.customDir
        "${cfg.stateDir}/backup"
      ];
      exclude = [
        "${cfg.database.path}*"
        "${cfg.stateDir}/data/indexers"
        "${cfg.stateDir}/data/queues"
        "${cfg.stateDir}/data/repo-archive"
      ];
    };
  };
}
