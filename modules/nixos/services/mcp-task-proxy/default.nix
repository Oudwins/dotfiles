{
  config,
  lib,
  pkgs,
  ...
}:

let
  json = pkgs.formats.json { };
in
{
  options.services.mcp-task-proxy.instances = lib.mkOption {
    default = { };
    description = ''
      MCP servers served through mcp-task-proxy, by name. Tools listed in `tasks`
      run as background tasks; every other tool passes through.
    '';
    type = lib.types.attrsOf (
      lib.types.submodule (
        { config, ... }: {
          options = {
            port = lib.mkOption { type = lib.types.port; };
            upstream = lib.mkOption {
              inherit (json) type;
              description = "`{ command = [ … ]; env = { … }; }` or `{ url = …; headers = { … }; }`.";
            };
            tasks = lib.mkOption {
              inherit (json) type;
              default = { };
              description = ''
                Task tools by name. `{ }` runs that upstream tool as a blocking task
                (`resume = true` re-runs it after a restart). `{ poll = "<tool>";
                until = "<path>"; cursor = { arg; from; }; every_s; }` defines a wait
                that calls `<tool>` until `<path>` in its result is truthy.
              '';
            };
            url = lib.mkOption {
              type = lib.types.str;
              readOnly = true;
              default = "http://127.0.0.1:${toString config.port}/mcp";
            };
          };
        }
      )
    );
  };

  config.systemd.services = lib.mapAttrs' (
    name: instance:
    lib.nameValuePair "mcp-task-proxy-${name}" {
      wantedBy = [ "multi-user.target" ];
      after = [ "network.target" ];
      serviceConfig = {
        ExecStart = "${lib.getExe pkgs.mcp-task-proxy} ${
          json.generate "mcp-task-proxy-${name}.json" {
            listen.port = instance.port;
            inherit (instance) upstream tasks;
          }
        }";
        DynamicUser = true;
        StateDirectory = "mcp-task-proxy/${name}";
        Restart = "on-failure";
      };
    }
  ) config.services.mcp-task-proxy.instances;
}
