# Serves one Bitwarden/Vaultwarden account through the Bitwarden MCP server as
# Executor's stdio MCP server `bitwarden`. The agent may read and change
# everything that account can.
{
  config,
  lib,
  pkgs,
  ...
}:

let
  executor = config.services.executor;
  cfg = executor.bitwarden;
  bw = lib.getExe pkgs.bitwarden-cli;
  # bw's login state, kept in the executor account's home.
  appDataDir = "${config.users.users.executor.home}/bitwarden-cli";
  # Each bw call takes seconds, and Executor gives a stdio server 15s to list
  # its tools, so the vault is unlocked once here, before Executor starts.
  unlock = pkgs.writeShellScript "bitwarden-unlock" ''
    set -euo pipefail
    # Read KEY=value lines without a shell, so the password may hold any character.
    while IFS='=' read -r key value || [[ -n "$key" ]]; do
      [[ -n "$key" ]] && export "$key=$value"
    done < ${cfg.environmentFile}
    export BITWARDENCLI_APPDATA_DIR=${appDataDir}
    if [[ "$(${bw} status | ${lib.getExe pkgs.jq} -r .status)" == unauthenticated ]]; then
      ${bw} config server ${cfg.server}
      ${bw} login --apikey
    fi
    umask 077
    ${bw} unlock --passwordenv BW_PASSWORD --raw > "$XDG_RUNTIME_DIR/bitwarden-session"
    ${bw} sync
  '';
  launcher = pkgs.writeShellScript "bitwarden-mcp" ''
    set -euo pipefail
    export BITWARDENCLI_APPDATA_DIR=${appDataDir}
    BW_SESSION="$(< "$XDG_RUNTIME_DIR/bitwarden-session")"
    export BW_SESSION
    exec ${lib.getExe pkgs.bitwarden-mcp-server}
  '';
in
{
  options.services.executor.bitwarden = lib.mkOption {
    default = null;
    description = "The Bitwarden account Executor serves through the Bitwarden MCP server, if any.";
    type = lib.types.nullOr (
      lib.types.submodule {
        options = {
          server = lib.mkOption {
            type = lib.types.str;
            description = "URL of the Bitwarden or Vaultwarden server holding the account.";
          };
          environmentFile = lib.mkOption {
            type = lib.types.str;
            description = "KEY=value lines with the account's API key (BW_CLIENTID, BW_CLIENTSECRET) and master password (BW_PASSWORD), readable by the executor account.";
          };
        };
      }
    );
  };

  config = lib.mkIf (executor.enable && cfg != null) {
    home-manager.users.executor = {
      services.executor.mcpServers.bitwarden = {
        name = "Bitwarden";
        description = "Read and change the vault of the agent's Bitwarden account.";
        transport = "stdio";
        command = "${launcher}";
      };
      systemd.user.services.bitwarden-unlock = {
        Unit = {
          Description = "Unlock the Bitwarden vault Executor serves";
          After = [ "network-online.target" ];
          Wants = [ "network-online.target" ];
        };
        Service = {
          Type = "oneshot";
          RemainAfterExit = true;
          ExecStart = "${unlock}";
        };
      };
      systemd.user.services.executor.Unit = {
        After = [ "bitwarden-unlock.service" ];
        Wants = [ "bitwarden-unlock.service" ];
      };
    };
  };
}
