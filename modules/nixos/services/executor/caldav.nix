# Serves CalDAV calendars through caldav-mcp as Executor's remote MCP server
# `caldav`. caldav-mcp keeps no accounts: each Executor connection holds a
# server URL (e.g. https://<nextcloud>/remote.php/dav), username and password,
# and Executor sends them with every request. Declare an account in `accounts`
# or add it as a connection in Executor's UI; each gets its own tools. The agent
# may read and change every calendar the account can.
{
  config,
  lib,
  pkgs,
  ...
}:

let
  executor = config.services.executor;
  port = 8773;
in
{
  options.services.executor.caldav = {
    enable = lib.mkEnableOption "CalDAV calendars in Executor, one account per connection";

    accounts = lib.mkOption {
      type = lib.types.attrsOf (
        lib.types.submodule {
          options = {
            url = lib.mkOption {
              type = lib.types.str;
              description = "CalDAV server URL, e.g. https://<nextcloud>/remote.php/dav.";
            };
            usernameFile = lib.mkOption {
              type = lib.types.str;
              description = "File holding the username, readable by the executor user.";
            };
            passwordFile = lib.mkOption {
              type = lib.types.str;
              description = "File holding the password or app password, readable by the executor user.";
            };
          };
        }
      );
      default = { };
      description = "CalDAV accounts Executor connects, named after their connection.";
    };
  };

  config = lib.mkIf (executor.enable && executor.caldav.enable) {
    systemd.services.caldav-mcp = {
      description = "CalDAV MCP server for Executor";
      wantedBy = [ "multi-user.target" ];
      after = [ "network-online.target" ];
      wants = [ "network-online.target" ];
      # Event times are written in, and read without an offset as, local time.
      environment.TZ = config.time.timeZone;
      serviceConfig = {
        ExecStart = "${lib.getExe pkgs.caldav-mcp} -listen 127.0.0.1:${toString port}";
        DynamicUser = true;
        Restart = "always";
      };
    };

    home-manager.users.executor.services.executor.mcpServers.caldav = {
      name = "Calendar";
      description = "Read and change the calendars of each connected CalDAV account.";
      endpoint = "http://127.0.0.1:${toString port}/mcp";
      secretHeaders = [
        "X-CalDAV-URL"
        "X-CalDAV-Username"
        "X-CalDAV-Password"
      ];
      connections = lib.mapAttrs (name: account: {
        "X-CalDAV-URL" = toString (pkgs.writeText "caldav-${name}-url" account.url);
        "X-CalDAV-Username" = account.usernameFile;
        "X-CalDAV-Password" = account.passwordFile;
      }) executor.caldav.accounts;
    };
  };
}
