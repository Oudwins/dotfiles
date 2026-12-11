{ config, configLib, inputs, lib, pkgs, ... }@args:

let
  exitProxy = config.services.exit-node-control.proxy;
  exitProxyForContainers = "http://host.docker.internal:${toString config.services.exit-node-control.proxyPort}";
  llmHost = lib.head (
    lib.splitString "/" (lib.removePrefix "https://" config.services.hermes-agent.settings.model.base_url)
  );
  # LLM, speech, model metadata, Matrix, Executor and the tailnet stay direct.
  noProxy = lib.concatStringsSep "," [
    "127.0.0.1"
    "localhost"
    "::1"
    llmHost
    "models.dev"
    "elevenlabs.io"
    config.my.domain
    "ts.net"
    "100.64.0.0/10"
  ];
  exitProxyEnvironment =
    lib.genAttrs [ "HTTP_PROXY" "HTTPS_PROXY" "http_proxy" "https_proxy" ] (_: exitProxy)
    // lib.genAttrs [ "NO_PROXY" "no_proxy" ] (_: noProxy);
in
{
  imports = [
    ./hardware-configuration.nix
    (configLib.relativeToRoot "modules/nixos/core/server-base")
    (configLib.relativeToRoot "modules/nixos/core/sops")
    (configLib.relativeToRoot "roles/server")

    # Disk
    inputs.disko.nixosModules.disko
    (configLib.relativeToRoot "modules/nixos/hardware/disko/simpleDisko.nix")
    {
      _module.args = {
        disk = "/dev/nvme0n1";
        inherit lib;
        specialArgs = args;
      };
    }
    ./storage.nix

    # Users
    (configLib.relativeToRoot "users/tmx/server.nix")

    # Services
    (configLib.relativeToRoot "modules/nixos/core/tailscale.nix")
    (configLib.relativeToRoot "modules/nixos/services/ssl/cloudflare")
    (configLib.relativeToRoot "modules/nixos/services/hermes-agent")
    # Hermes publishes with `artifact publish`, to artifacts.vela.<domain>
    (configLib.relativeToRoot "modules/nixos/services/hermes-agent/artifacts.nix")
    # A desktop for Hermes's browser, watched from https://hermes.vela.<domain>
    (configLib.relativeToRoot "modules/nixos/services/hermes-agent/screen.nix")
    (configLib.relativeToRoot "modules/nixos/services/whatsapp-mcp")
    (configLib.relativeToRoot "modules/nixos/services/executor")
    (configLib.relativeToRoot "modules/nixos/services/firecrawl")
    (configLib.relativeToRoot "modules/nixos/services/exit-node-control")
    (configLib.relativeToRoot "modules/nixos/services/matrix")
    (configLib.relativeToRoot "modules/nixos/services/matrix/whatsapp.nix")
    (configLib.relativeToRoot "modules/nixos/services/frigate")
    ./cameras.nix
    inputs.hermes-agent.nixosModules.default
  ];

  sops.defaultSopsFile = configLib.secretFile "sops/hosts/vela.yaml";

  services.executor = {
    enable = true;
    authTokenFile = config.sops.secrets."executor/token".path;
    himalaya = {
      email = "el@${config.my.domain}";
      passwordFile = config.sops.secrets."himalaya/password".path;
    };
    # The agent's account on tubby's Vaultwarden.
    bitwarden = {
      server = "https://${config.my.services.vaultwarden.subdomain}.t.${config.my.domain}";
      environmentFile = config.sops.secrets."bitwarden/env_file".path;
    };
  };
  sops.secrets."executor/token".owner = "executor";
  sops.secrets."himalaya/password".owner = "executor";
  sops.secrets."bitwarden/env_file".owner = "executor";
  # Hermes reaches Executor's /mcp with the same token.
  sops.templates."hermes-executor.env".content =
    "EXECUTOR_MCP_TOKEN=${config.sops.placeholder."executor/token"}\n";
  services.hermes-agent = {
    honcho.enable = true;
    environmentFiles = [ config.sops.templates."hermes-executor.env".path ];
    container.extraOptions = [ "--env-file=${config.sops.templates."hermes-executor.env".path}" ];
    # Search goes to SearXNG and pages are read through Firecrawl.
    environment = {
      FIRECRAWL_API_URL = "http://127.0.0.1:${toString config.services.firecrawl.port}";
      SEARXNG_URL = "http://127.0.0.1:${toString config.services.searxng.port}";
    }
    // exitProxyEnvironment;
    mcpServers.exit-node.url = config.services.exit-node-control.mcpUrl;
    settings = {
      web = {
        search_backend = "searxng";
        extract_backend = "firecrawl";
      };
      # Matrix ignores NO_PROXY, so the gateway must not read the proxy variables.
      gateway.trust_env = false;
      # execute_code drops environment variables not listed here.
      terminal.env_passthrough = builtins.attrNames exitProxyEnvironment;
      browser.chromium_args = [
        "--proxy-server=${exitProxy}"
        "--proxy-bypass-list=${config.my.domain};*.${config.my.domain};*.ts.net;100.64.0.0/10"
      ];
    };
  };
  sops.secrets."firecrawl/env_file" = { };
  services.firecrawl = {
    enable = true;
    environmentFile = config.sops.secrets."firecrawl/env_file".path;
    proxy = exitProxyForContainers;
  };
  services.searxng = {
    enable = true;
    proxy = exitProxyForContainers;
  };

  # Hermes's web traffic (search, page extraction, its browser and shell) leaves
  # through the exit node picked at exitnode.vela.<domain> or by Hermes over MCP,
  # so results match where the user is. Everything else on vela stays direct.
  services.exit-node-control.enable = true;
  # The containers reach the proxy through the host's address on their bridge.
  virtualisation.oci-containers.containers = lib.genAttrs [
    "searxng"
    "firecrawl"
    "firecrawl-playwright"
  ] (_: { extraOptions = [ "--add-host=host.docker.internal:host-gateway" ]; });
  networking.firewall.interfaces."br-+".allowedTCPPorts = [ config.services.exit-node-control.proxyPort ];

  # RustFS keeps its data on the HDD pool (storage.nix), and waits for it to be
  # mounted rather than writing to the NVMe directory underneath.
  services.rustfs.settings.RUSTFS_VOLUMES = "/srv/storage/rustfs";
  systemd.services.rustfs.unitConfig.RequiresMountsFor = [
    config.services.rustfs.settings.RUSTFS_VOLUMES
  ];
  # Frigate's recordings live on the HDD pool too. Its recordings path is fixed,
  # so the pool directory is bind-mounted over it, where both Frigate and the
  # nginx that plays them back see it; Frigate waits for the mount.
  systemd.tmpfiles.rules = [ "d /srv/storage/frigate/recordings 0750 frigate frigate -" ];
  fileSystems."/var/lib/frigate/recordings" = {
    device = "/srv/storage/frigate/recordings";
    fsType = "none";
    # The source directory comes from tmpfiles, after the pool is mounted.
    options = [
      "bind"
      "nofail"
      "x-systemd.after=systemd-tmpfiles-setup.service"
    ];
  };
  systemd.services.frigate.unitConfig.RequiresMountsFor = [ "/var/lib/frigate/recordings" ];
  # Reads every copy monthly and repairs bad blocks from the other drive.
  services.btrfs.autoScrub.enable = true;

  my.hermes-agent.matrix = {
    homeserver = "https://matrix.${config.my.domain}";
    allowedUsers = [ "@tmx:${config.my.matrix.domain}" ];
    # homeRoom comes from soft secrets.
    allowedRooms = [ config.my.hermes-agent.matrix.homeRoom ];
  };
  my.matrix.domain = "matrix.${config.my.domain}";
  my.matrix.whatsapp.userId = "@tmx:${config.my.matrix.domain}";
  my.matrix.whatsapp.senderLocalpart = "eDfImKwIBgZB35A1KVuWJhCdJlMltcI9";
  my.server.location = "vela";
  my.server.security.level = "intranet";
  networking.hostName = "vela";
  time.timeZone = "Europe/Madrid";

  # VA-API on the i7-8700's UHD 630, for Frigate's video decoding.
  hardware.graphics = {
    enable = true;
    extraPackages = [ pkgs.intel-media-driver ];
  };

  boot.loader.systemd-boot.enable = true;
  boot.loader.efi.canTouchEfiVariables = true;

  system.stateVersion = "26.05";
}
