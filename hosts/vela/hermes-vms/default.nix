# hermes-heike: a second Hermes, in a microVM (guest.nix) with its own kernel,
# store image, secrets and Tailscale node, on a network that reaches only the
# internet and this machine's search and scraping (network.nix). The guest gets
# none of this repo's my.* values: its agent could read them from its store.
# This machine holds the age key that decrypts the VM's secrets and shares it
# with the guest, so the VM has them from its first boot.
{
  config,
  configLib,
  inputs,
  lib,
  pkgs,
  ...
}:

let
  name = "hermes-heike";
  bridge = "br-heike";
  # dhcpcd ignores interfaces named tap*.
  tap = "tap-heike";
  keyDir = "/run/${name}-key";
in
{
  imports = [
    inputs.microvm.nixosModules.host
    ./network.nix
  ];

  microvm.vms.${name} = {
    specialArgs = {
      inherit
        configLib
        inputs
        keyDir
        tap
        ;
      hostIp = (lib.head config.networking.interfaces.${bridge}.ipv4.addresses).address;
      # The VM's own name in the tailnet, which it learns from Tailscale anyway.
      fqdn = "${name}.${config.my.tailnet}";
    };
    config = ./guest.nix;
  };

  # Extras of the host module this VM doesn't use: merging guests' identical
  # memory pages, and a helper that lets any user attach to a bridge.
  hardware.ksm.enable = false;
  security.wrappers.qemu-bridge-helper.enable = false;

  systemd.services."microvm-tap-interfaces@${name}" = {
    requires = [ "${bridge}-netdev.service" ];
    after = [ "${bridge}-netdev.service" ];
    serviceConfig.ExecStartPost = "${lib.getExe' pkgs.iproute2 "ip"} link set ${tap} master ${bridge}";
  };

  sops.secrets."${name}/age_key".restartUnits = [ "${name}-key.service" ];
  # A copy, because every activation moves the secrets to a new directory while
  # the VM keeps the one it was started with.
  systemd.services."${name}-key" = {
    description = "Share the age key of ${name}'s secrets with it";
    before = [ "microvm-virtiofsd@${name}.service" ];
    requiredBy = [ "microvm-virtiofsd@${name}.service" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStart = "${lib.getExe' pkgs.coreutils "install"} -D -m 0400 ${
        config.sops.secrets."${name}/age_key".path
      } ${keyDir}/age_key";
    };
  };
}
