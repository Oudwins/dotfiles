# The hermes-heike VM: Hermes with its screen, and its own Executor, both served on
# the VM's own Tailscale node, which is shared with its user:
#
#   https://hermes-heike.<tailnet>         Hermes's web app: chat and screen
#   https://hermes-heike.<tailnet>:8443    Executor (first visit: /?_token=<token>)
#   https://hermes-heike.<tailnet>:8444    what Hermes publishes (guest-artifacts.nix)
#
# The root filesystem is a tmpfs; everything kept is in /var, on a volume. Log
# in from vela: ssh root@10.233.1.2.
{
  config,
  configLib,
  inputs,
  lib,
  pkgs,
  fqdn,
  hostIp,
  keyDir,
  tap,
  ...
}:

let
  mac = "02:00:00:00:01:02";
  executorPort = config.home-manager.users.executor.services.executor.port;
  tailscale = lib.getExe config.services.tailscale.package;
in
{
  imports = [
    inputs.sops-nix.nixosModules.sops
    inputs.hermes-agent.nixosModules.default
    (configLib.relativeToRoot "modules/nixos/services/hermes-agent")
    (configLib.relativeToRoot "modules/nixos/services/hermes-agent/desktop.nix")
    (configLib.relativeToRoot "modules/nixos/services/executor/service.nix")
    ./guest-artifacts.nix
  ];

  microvm = {
    hypervisor = "cloud-hypervisor";
    vcpu = 3;
    mem = 4096;
    interfaces = [
      {
        type = "tap";
        id = tap;
        inherit mac;
      }
    ];
    volumes = [
      {
        image = "var.img";
        mountPoint = "/var";
        size = 40 * 1024;
      }
    ];
    shares = [
      {
        proto = "virtiofs";
        tag = "key";
        source = keyDir;
        mountPoint = "/key";
        readOnly = true;
      }
    ];
    # Home-manager's activation (Executor) needs a Nix daemon, and that a store
    # it can write to.
    writableStoreOverlay = "/nix/.rw-store";
  };
  # Activation reads the key, and keeps users' IDs in /var/lib/nixos.
  fileSystems."/key".neededForBoot = true;
  fileSystems."/var".neededForBoot = true;
  zramSwap.enable = true;

  systemd.network.networks."10-uplink" = {
    matchConfig.MACAddress = mac;
    address = [ "10.233.1.2/30" ];
    gateway = [ hostIp ];
    dns = [ "1.1.1.1" ];
  };

  services.openssh = {
    enable = true;
    hostKeys = [
      {
        path = "/var/lib/ssh/ssh_host_ed25519_key";
        type = "ed25519";
      }
    ];
    settings = {
      PasswordAuthentication = false;
      KbdInteractiveAuthentication = false;
      # Only from vela: the VM's user reaches every port on the Tailscale node.
      AllowUsers = [ "root@${hostIp}" ];
    };
  };
  users.mutableUsers = false;
  # Without the keys' comments, which name their owner.
  users.users.root.openssh.authorizedKeys.keys = map (
    file: lib.concatStringsSep " " (lib.take 2 (lib.splitString " " (builtins.readFile file)))
  ) (lib.filesystem.listFilesRecursive (configLib.relativeToRoot "users/tmx/keys"));

  sops = {
    defaultSopsFile = configLib.secretFile "sops/hosts/hermes-heike.yaml";
    age.keyFile = "/key/age_key";
    age.sshKeyPaths = [ ];
    gnupg.sshKeyPaths = [ ];
    secrets."tailscale/auth_key" = { };
    secrets."executor/token".owner = "executor";
    # Hermes reaches Executor's /mcp with the same token.
    templates."hermes-executor.env".content = "EXECUTOR_MCP_TOKEN=${
      config.sops.placeholder."executor/token"
    }\n";
  };

  services.tailscale = {
    enable = true;
    package = pkgs.unstable.tailscale;
    authKeyFile = config.sops.secrets."tailscale/auth_key".path;
    # Refuses to join as anything else: an untagged node would be its owner's,
    # which the tailnet's policy lets reach every machine.
    extraUpFlags = [ "--advertise-tags=tag:hermes" ];
  };
  systemd.services.tailscale-serve = {
    description = "Serve Hermes and Executor on the tailnet";
    wants = [ "tailscaled-autoconnect.service" ];
    after = [ "tailscaled-autoconnect.service" ];
    wantedBy = [ "multi-user.target" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      Restart = "on-failure";
      RestartSec = 30;
    };
    script = ''
      ${tailscale} serve reset
      ${tailscale} serve --bg --https=443 http://127.0.0.1:${toString config.services.hermes-agent.settings.webapp.port}
      ${tailscale} serve --bg --https=8443 http://127.0.0.1:${toString executorPort}
    '';
  };

  services.executor = {
    enable = true;
    authTokenFile = config.sops.secrets."executor/token".path;
  };
  home-manager.users.executor.services.executor.environment.EXECUTOR_WEB_BASE_URL =
    "https://${fqdn}:8443";

  services.hermes-agent = {
    environmentFiles = [ config.sops.templates."hermes-executor.env".path ];
    container.extraOptions = [ "--env-file=${config.sops.templates."hermes-executor.env".path}" ];
    # vela's, through its bridge (network.nix).
    environment = {
      SEARXNG_URL = "http://${hostIp}:8888";
      FIRECRAWL_API_URL = "http://${hostIp}:3002";
    };
    settings = {
      web = {
        search_backend = "searxng";
        extract_backend = "firecrawl";
      };
      webapp.public_url = "https://${fqdn}";
    };
  };

  system.stateVersion = "26.05";
}
