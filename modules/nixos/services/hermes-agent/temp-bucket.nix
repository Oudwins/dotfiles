# Lets Hermes keep files in, and pass them to other services through, the
# RustFS temp bucket (the temp-bucket skill), with `rc` and the alias `s3`.
# rc reads the alias, with Hermes's key, from RC_HOST_s3 in its environment.
{
  config,
  configLib,
  pkgs,
  ...
}:

let
  env = config.sops.templates."hermes-temp-bucket.env".path;
  # The container's HOME. extraPackages never reach its PATH, but its terminal
  # adds ~/.local/bin, and /nix/store is mounted.
  home = "${config.services.hermes-agent.stateDir}/home";
  inherit (config.services.hermes-agent) user group;
in
{
  imports = [ (configLib.relativeToRoot "modules/nixos/services/rustfs/temp.nix") ];

  # The key goes into a URL, so it must be URL-safe (e.g. `openssl rand -hex 24`).
  sops.secrets."hermes/rustfs-secret-key" = { };
  services.rustfs.temp.users.hermes = config.sops.secrets."hermes/rustfs-secret-key".path;
  sops.templates."hermes-temp-bucket.env".content = "RC_HOST_s3=http://hermes:${
    config.sops.placeholder."hermes/rustfs-secret-key"
  }@${config.services.rustfs.settings.RUSTFS_ADDRESS}\n";

  services.hermes-agent = {
    environmentFiles = [ env ];
    container.extraOptions = [ "--env-file=${env}" ];
    hermesHomeFiles."skills/temp-bucket/SKILL.md" =
      configLib.relativeToRoot "agents/nix-skills/temp-bucket/SKILL.md";
  };

  systemd.tmpfiles.rules = [
    "d ${home}/.local 0755 ${user} ${group} - -"
    "d ${home}/.local/bin 0755 ${user} ${group} - -"
    "L+ ${home}/.local/bin/rc - - - - ${pkgs.unstable.rustfs-cli}/bin/rc"
  ];
}
