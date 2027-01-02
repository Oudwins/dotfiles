{
  config,
  configLib,
  inputs,
  lib,
  pkgs,
  ...
}@args:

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
    (configLib.relativeToRoot "modules/nixos/services/metrics/logs-agent.nix")
    (configLib.relativeToRoot "modules/nixos/services/metrics/metrics-agent.nix")
    (configLib.relativeToRoot "modules/nixos/services/ssl/cloudflare")
    (configLib.relativeToRoot "modules/nixos/services/hermes-agent")
    (configLib.relativeToRoot "modules/nixos/services/hermes-agent/backup.nix")
    # Hermes talks on Matrix and can keep its memory in this host's Honcho.
    (configLib.relativeToRoot "modules/nixos/services/hermes-agent/matrix.nix")
    (configLib.relativeToRoot "modules/nixos/services/hermes-agent/honcho.nix")
    # Hermes publishes with `artifact publish`, to artifacts.vela.<domain>
    (configLib.relativeToRoot "modules/nixos/services/hermes-agent/artifacts.nix")
    # The toolbar's Share: temporary public links for someone off the tailnet
    (configLib.relativeToRoot "modules/nixos/services/artifacts/sharing.nix")
    # A desktop for Hermes's browser, watched from https://hermes.vela.<domain>
    (configLib.relativeToRoot "modules/nixos/services/hermes-agent/screen.nix")
    # Hermes searches and browses from the exit node picked at exitnode.vela.<domain>
    (configLib.relativeToRoot "modules/nixos/services/hermes-agent/exit-node.nix")
    # Hermes reads and sends WhatsApp messages, and their media through RustFS's temp bucket
    (configLib.relativeToRoot "modules/nixos/services/hermes-agent/whatsapp.nix")
    (configLib.relativeToRoot "modules/nixos/services/executor")
    (configLib.relativeToRoot "modules/nixos/services/firecrawl")
    (configLib.relativeToRoot "modules/nixos/services/matrix")
    (configLib.relativeToRoot "modules/nixos/services/matrix/whatsapp.nix")
    (configLib.relativeToRoot "modules/nixos/services/frigate")
    ./cameras.nix
    ./clips.nix
    ./socialmemory.nix
    ./backups.nix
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
    caldav = {
      enable = true;
      accounts.personal = {
        url = "https://${config.my.services.nextcloud.subdomain}.t.${config.my.domain}/remote.php/dav";
        usernameFile = config.sops.secrets."caldav/personal/username".path;
        passwordFile = config.sops.secrets."caldav/personal/password".path;
      };
    };
  };
  sops.secrets."executor/token".owner = "executor";
  sops.secrets."himalaya/password".owner = "executor";
  sops.secrets."bitwarden/env_file".owner = "executor";
  sops.secrets."elevenlabs/api_key".owner = "executor";
  sops.secrets."caldav/personal/username".owner = "executor";
  sops.secrets."caldav/personal/password".owner = "executor";
  home-manager.users.executor.imports = [ ../../modules/home/common/executor/soulbeet.nix ];
  home-manager.users.executor.services.executor.openapiSpecs.elevenlabs = {
    name = "ElevenLabs API";
    spec = "https://api.elevenlabs.io/openapi.json";
    # The spec has no `servers` entry.
    baseUrl = "https://api.elevenlabs.io";
    tokenHeader = "xi-api-key";
    tokenPrefix = "";
    tokenFile = config.sops.secrets."elevenlabs/api_key".path;
    healthCheck = {
      operation = "user.getUserInfo";
      identityField = "email";
    };
  };
  # Connect it once with OAuth in Executor. Without oauthScopes, Executor requests
  # every scope IBKR offers, including submitting orders. IBKR allows one AI
  # connection per account, so connecting the account elsewhere disconnects this one.
  home-manager.users.executor.services.executor.mcpServers.ibkr = {
    name = "Interactive Brokers";
    description = "Read-only Interactive Brokers market data and account information.";
    endpoint = "https://api.ibkr.com/v1/api/mcp-public";
    authentication = "oauth2";
    oauthScopes = [ "mcp.read" ];
  };
  # Hermes reaches Executor's /mcp with the same token.
  sops.templates."hermes-executor.env".content = "EXECUTOR_MCP_TOKEN=${
    config.sops.placeholder."executor/token"
  }\n";
  services.hermes-agent = {
    honcho.enable = true;
    environmentFiles = [ config.sops.templates."hermes-executor.env".path ];
    container.extraOptions = [ "--env-file=${config.sops.templates."hermes-executor.env".path}" ];
    # Search goes to SearXNG and pages are read through Firecrawl.
    environment = {
      FIRECRAWL_API_URL = "http://127.0.0.1:${toString config.services.firecrawl.port}";
      SEARXNG_URL = "http://127.0.0.1:${toString config.services.searxng.port}";
    };
    settings.web = {
      search_backend = "searxng";
      extract_backend = "firecrawl";
    };
  };
  sops.secrets."firecrawl/env_file" = { };
  services.firecrawl = {
    enable = true;
    environmentFile = config.sops.secrets."firecrawl/env_file".path;
  };
  services.searxng.enable = true;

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

  # vela has no swap. Frigate, Hermes's browser and Ollama each peak at 4-5 GiB
  # in 15 GiB; when they peak together, zram gives the kernel somewhere to put
  # anonymous pages before it has to kill a service.
  zramSwap.enable = true;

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
  my.tailscale.exitNode.enable = true;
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
