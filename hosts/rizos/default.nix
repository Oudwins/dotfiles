{ config, configLib, inputs, outputs, lib, ... }:

{
  imports = [
    (configLib.relativeToRoot "modules/nixos/hardware/disko/encryptedDisko.nix")
    (configLib.relativeToRoot "modules/nixos/core/remote-unlock.nix")
    (configLib.relativeToRoot "modules/nixos/core/server-base")
    (configLib.relativeToRoot "roles/server")
    (configLib.relativeToRoot "modules/nixos/core/sops")

    # users
    (configLib.relativeToRoot "users/root/nixos.nix")
    (configLib.relativeToRoot "users/tmx/server.nix")
    inputs.disko.nixosModules.disko

    (configLib.relativeToRoot "modules/nixos/core/tailscale.nix")
    (configLib.relativeToRoot "modules/nixos/services/ssl/cloudflare")
    (configLib.relativeToRoot "modules/nixos/services/dashboard")

    # Coding agents: LLM proxy, Executor, Agent Vault, agent CLIs and T3 Code
    inputs.home-manager.nixosModules.home-manager
    (configLib.relativeToRoot "roles/agents.nix")
    # Serves them to agents on nixos as <subdomain>.r.<domain>
    (configLib.relativeToRoot "modules/nixos/services/remote-agents")
    # Files agents publish with `artifact publish`, at artifacts.r.<domain>
    (configLib.relativeToRoot "modules/nixos/services/artifacts")
    # The llm-sessions database, and this proxy recording into it
    (configLib.relativeToRoot "modules/nixos/services/llm-sessions")
    (configLib.relativeToRoot "modules/shared/llm-session-recorder")
    (configLib.relativeToRoot "modules/nixos/core/dotfiles-bootstrap.nix")
    ./home.nix
  ] ++ lib.optional (builtins.pathExists ./hardware-configuration.nix)
    ./hardware-configuration.nix;

  sops.defaultSopsFile = configLib.secretFile "sops/hosts/rizos.yaml";
  # Decrypts tmx's home-manager secrets.
  sops.secrets."users/tmx/age_key".owner = config.my.username;
  # tmx's default SSH key (e.g. for GitHub); its public key is in a comment
  # above it in rizos.yaml.
  sops.secrets."users/tmx/ssh_key" = {
    owner = config.my.username;
    path = "${config.users.users.${config.my.username}.home}/.ssh/id_ed25519";
  };

  home-manager = {
    useGlobalPkgs = true;
    useUserPackages = true;
    backupFileExtension = "backup";
    extraSpecialArgs = { inherit inputs outputs configLib; };
  };
  # Agent Vault, Executor and T3 Code are user services; run them without a login.
  users.users.${config.my.username}.linger = true;

  # A long-lived `t3 auth session issue --token-only`.
  sops.secrets."t3code/nginx_token" = {
    sopsFile = configLib.secretFile "sops/shared/t3code.yaml";
    owner = config.services.nginx.user;
    restartUnits = [ "nginx.service" ];
  };
  my.remoteAgents.t3code.tokenFile = config.sops.secrets."t3code/nginx_token".path;

  agents.executor.cloudflare.enable = true;
  agents.github.enable = true;
  agents.artifacts.enable = true;

  # Root decrypts the proxy's keys with the master key, not tmx's SSH key.
  services.cli-proxy-api.sshKeyFile = config.my.networking.sshMasterKeyPath;
  services.cli-proxy-api.secretsFile = configLib.secretFile "sops/shared/cli-proxy-api-personal.yaml";
  services.cli-proxy-api.configFile = "${config.users.users.tmx.home}/.cli-proxy-api/personal.yaml";
  # Its configuration is a Stow-managed file.
  systemd.services.cli-proxy-api = {
    wants = [ "dotfiles-bootstrap.service" ];
    after = [ "dotfiles-bootstrap.service" ];
  };

  # Shared by the database and every proxy that records into it.
  sops.secrets."llm-sessions/recorder-password" = {
    sopsFile = configLib.secretFile "sops/shared/llm-sessions.yaml";
    owner = "cli-proxy-api";
  };
  services.llm-sessions.recorderPasswordFile = config.sops.secrets."llm-sessions/recorder-password".path;
  services.cli-proxy-api.sessionRecorder = {
    url = "http://127.0.0.1:${toString config.my.clickhouse.httpPort}";
    passwordFile = config.sops.secrets."llm-sessions/recorder-password".path;
  };

  # DNS points *.r.<domain> at the tailnet address; the services stay off the LAN.
  networking.firewall.interfaces.tailscale0.allowedTCPPorts = [ 443 ];

  # nixos-anywhere generates the hardware configuration before installation.
  nixpkgs.hostPlatform = lib.mkDefault "x86_64-linux";
  disko.devices.disk.main.device = "/dev/nvme0n1";

  my.server.location = "r";
  time.timeZone = "Europe/Madrid";

  networking = {
    hostName = "rizos";
    useNetworkd = true;
    useDHCP = false;
  };

  boot = {
    loader.systemd-boot.enable = true;
    loader.efi.canTouchEfiVariables = true;

    # NIC drivers are not necessarily included by nixos-generate-config.
    initrd.availableKernelModules = [ "r8169" "e1000e" "igb" "igc" ];
  };

  my.server.security.level = "intranet";

  # Agents (emulators, builds, browsers) can exhaust RAM. Without swap the
  # kernel thrashes page cache instead of OOM-killing, stalling the whole box
  # for hours. zram gives the kernel somewhere to put anonymous pages and
  # gives systemd-oomd swap and pressure to act on.
  zramSwap.enable = true;
  # zram is far cheaper than dropping and re-reading file pages from LUKS.
  boot.kernel.sysctl = {
    "vm.swappiness" = 180;
    "vm.page-cluster" = 0;
  };

  # Kill the cgroup under the most pressure (each T3 Code agent gets its own
  # scope) or, as a last resort, the one using the most swap.
  systemd.oomd.enableUserSlices = true;
  systemd.slices."-".sliceConfig.ManagedOOMSwap = "kill";

  # Keep remote access responsive under pressure: reserve memory (including
  # their file pages) and never pick them as oomd victims. With
  # memory_recursiveprot a unit's MemoryMin only holds if its slice has one.
  systemd.slices.system.sliceConfig.MemoryMin = "512M";
  systemd.services.sshd.serviceConfig = { MemoryMin = "128M"; ManagedOOMPreference = "omit"; };
  systemd.services.tailscaled.serviceConfig = { MemoryMin = "128M"; ManagedOOMPreference = "omit"; };
  systemd.services.systemd-networkd.serviceConfig = { MemoryMin = "128M"; ManagedOOMPreference = "omit"; };

  # A crashing qemu dumped 10+ GB to the encrypted disk for 20 minutes during
  # the memory crisis. Skip cores that large.
  systemd.coredump.settings.Coredump = {
    ProcessSizeMax = "2G";
    ExternalSizeMax = "2G";
  };

  system.stateVersion = "26.05";
}
