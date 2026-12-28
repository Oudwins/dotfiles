{
  config,
  pkgs,
  ...
}:

# https://freshrss.github.io/FreshRSS/en/admins/05_Backup.html
let
  serviceName = "freshrss";
  inherit (config.services.freshrss) dataDir user;
  inherit (config.users.users.${user}) group;
  backupDir = "${dataDir}/restic-backups";
  fullTextRssDir = "${config.my.services.baseDataDir}/full-text-rss";
  fullTextRssUnit = "${config.virtualisation.oci-containers.backend}-fullfeedrss.service";
  # The feed updater writes to the SQLite databases every 5 minutes, so stop it
  # along with the web app while copying them.
  units = "phpfpm-${config.services.freshrss.pool}.service freshrss-updater.timer";
  rsyncFlags = "-a --delete --exclude '/restic-backups' --exclude '/cache'";
in
{
  systemd.tmpfiles.rules = [ "d ${backupDir} 700 root root -" ];
  # A missed backup catching up at boot must not copy a half-configured install.
  systemd.services."restic-backups-${serviceName}".after = [ "freshrss-config.service" ];

  my.resticBackup.${serviceName} = {
    enable = true;
    user = "root";
    healthchecks.enable = true;

    extraConfig = {
      backupPrepareCommand = ''
        set -euo pipefail

        systemctl stop ${units} freshrss-updater.service
        trap 'systemctl start ${units}' EXIT
        ${pkgs.rsync}/bin/rsync ${rsyncFlags} ${dataDir}/ ${backupDir}/
        # Don't snapshot an install the restore would refuse.
        test -s ${backupDir}/config.php
      '';
      paths = [
        backupDir
        fullTextRssDir
      ];
    };
    # `sudo backups restore freshrss --apply` stages the snapshot, then runs this
    # with the staging dir.
    restoreApplication = pkgs.writeShellApplication {
      name = "restore-freshrss";
      runtimeInputs = with pkgs; [
        coreutils
        rsync
        systemd
      ];
      text = ''
        staged="$1${backupDir}"
        test -s "$staged/config.php" -a -d "$1${fullTextRssDir}"

        systemctl stop ${units} freshrss-updater.service ${fullTextRssUnit}
        # --chown: the freshrss uid can differ on a rebuilt host
        rsync ${rsyncFlags} --chown=${user}:${group} "$staged/" ${dataDir}/
        rsync -a --delete "$1${fullTextRssDir}/" ${fullTextRssDir}/
        # cache/ isn't backed up and FreshRSS won't recreate the directory itself
        test -d ${dataDir}/cache || install -d -m 0770 -o ${user} -g ${group} ${dataDir}/cache
        systemctl start ${units} ${fullTextRssUnit}
      '';
    };
  };
}
