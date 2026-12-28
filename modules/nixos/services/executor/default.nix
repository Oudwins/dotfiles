# Runs Executor on a server with the same home-manager module workstations get
# through roles/agents.nix, as a dedicated `executor` account, and serves it at
# <subdomain>.<location>.<domain>. The token gates the API, /mcp and the UI;
# open the UI once at https://<host>/?_token=<token>. Declare MCP servers
# with home-manager.users.executor.services.executor.mcpServers.<slug>.
{
  config,
  configLib,
  inputs,
  lib,
  ...
}:

let
  cfg = config.services.executor;
  user = "executor";
  host = "${config.my.services.executor.subdomain}.${config.my.server.location}.${config.my.domain}";
in
{
  imports = [
    inputs.home-manager.nixosModules.home-manager
    (configLib.relativeToRoot "modules/nixos/services/nginx")
    ./himalaya.nix
    ./bitwarden.nix
    ./caldav.nix
  ];

  options.services.executor = {
    enable = lib.mkEnableOption "Executor, served at <subdomain>.<location>.<domain>";

    authTokenFile = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = "Bearer token for the API, /mcp and the UI, readable by the executor account. When null, Executor mints its own.";
    };
  };

  config = lib.mkIf cfg.enable {
    users.groups.${user} = { };
    users.users.${user} = {
      isSystemUser = true;
      group = user;
      home = "/var/lib/executor";
      createHome = true;
      # Executor is a home-manager user service; run it without a login.
      linger = true;
    };
    # Home-manager activation talks to the Nix daemon, which servers limit to @wheel.
    nix.settings.allowed-users = [ user ];

    # pkgs.executor comes from this repo's overlay.
    home-manager.useGlobalPkgs = lib.mkDefault true;
    home-manager.users.${user} = {
      imports = [ (configLib.relativeToRoot "modules/home/common/executor") ];
      home.stateVersion = config.system.stateVersion;
      services.executor = {
        enable = true;
        authTokenFile = cfg.authTokenFile;
        # Approval and OAuth links point at nginx, not the loopback port.
        environment.EXECUTOR_WEB_BASE_URL = "https://${host}";
      };
    };

    networking.firewall.allowedTCPPorts = [
      80
      443
    ];

    services.nginx.virtualHosts.${host} = {
      useACMEHost = "${config.my.server.location}.${config.my.domain}";
      addSSL = true;
      locations."/" = {
        proxyPass = "http://127.0.0.1:${toString config.home-manager.users.${user}.services.executor.port}";
        proxyWebsockets = true;
        recommendedProxySettings = true;
      };
    };

    my.dashboard.services.executor = {
      label = "Executor";
      description = "MCP gateway";
      url = "https://${host}";
      category = "agents";
      icon = "mdi-hub";
    };
  };
}
