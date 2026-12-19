# The toolbar's Share on this host's artifacts site: a temporary public link
# to one version, for someone off the tailnet. The upload server checks who
# asks and what may be shared, and hands the version's files to the share
# service (modules/nixos/services/share), which publishes them.
{ config, configLib, ... }:

{
  imports = [
    (configLib.relativeToRoot "modules/nixos/services/artifacts")
    (configLib.relativeToRoot "modules/nixos/services/share")
  ];

  services.artifacts.shareSocket = config.services.share.socket;
  systemd.services.artifact-upload.serviceConfig.SupplementaryGroups = [
    config.services.share.group
  ];
}
