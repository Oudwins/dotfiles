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
      '';
      paths = [
        backupDir
        fullTextRssDir
      ];
    };
  };

  environment.systemPackages = [
    (pkgs.writeShellApplication {
      name = "${serviceName}-restore";
      runtimeInputs = [ pkgs.rsync ];
      text = ''
        set -euo pipefail

        # Restore into an empty dir first so nothing stale in ${backupDir}
        # leaks into the live data, and the services stay up if this fails.
        tmp=$(sudo mktemp -d)
        trap 'sudo rm -rf "$tmp"' EXIT
        sudo restic-${serviceName} restore --target "$tmp" latest
        sudo test -d "$tmp${backupDir}" -a -d "$tmp${fullTextRssDir}"

        sudo systemctl stop ${units} freshrss-updater.service ${fullTextRssUnit}
        # --chown: the freshrss uid can differ on a rebuilt host
        sudo rsync ${rsyncFlags} --chown=${user}:${group} "$tmp${backupDir}/" ${dataDir}/
        sudo rsync -a --delete "$tmp${fullTextRssDir}/" ${fullTextRssDir}/
        # cache/ isn't backed up and FreshRSS won't recreate the directory itself
        sudo test -d ${dataDir}/cache || sudo install -d -m 0770 -o ${user} -g ${group} ${dataDir}/cache
        sudo systemctl start ${units} ${fullTextRssUnit}
      '';
    })
  ];
}
