# Executor as a dedicated `executor` account, with the same home-manager module
# workstations get through roles/agents.nix, listening on loopback. default.nix
# serves it at <subdomain>.<location>.<domain>; a host that serves it some
# other way sets EXECUTOR_WEB_BASE_URL itself. Declare MCP servers with
# home-manager.users.executor.services.executor.mcpServers.<slug>.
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
in
{
  imports = [ inputs.home-manager.nixosModules.home-manager ];

  options.services.executor = {
    enable = lib.mkEnableOption "Executor, as the executor account";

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

    # pkgs.executor comes from this repo's overlay.
    home-manager.useGlobalPkgs = lib.mkDefault true;
    home-manager.users.${user} = {
      imports = [ (configLib.relativeToRoot "modules/home/common/executor") ];
      home.stateVersion = config.system.stateVersion;
      services.executor = {
        enable = true;
        inherit (cfg) authTokenFile;
      };
    };
  };
}
