# Serves one mail account through `himalaya mcp` as Executor's stdio MCP
# server `himalaya`. The agent may read, change and send mail.
{
  config,
  lib,
  pkgs,
  ...
}:

let
  executor = config.services.executor;
  cfg = executor.himalaya;
  login = {
    username = cfg.email;
    password.command = [
      "${pkgs.coreutils}/bin/cat"
      cfg.passwordFile
    ];
  };
  configFile = (pkgs.formats.toml { }).generate "himalaya.toml" {
    accounts.default = {
      default = true;
      inherit (cfg) email;
      # Implicit TLS: IMAP on 993, SMTP on 465.
      imap.server = cfg.server;
      imap.sasl.plain = login;
      smtp.server = cfg.server;
      smtp.sasl.plain = login;
    };
  };
in
{
  options.services.executor.himalaya = lib.mkOption {
    default = null;
    description = "The mail account Executor serves through himalaya, if any.";
    type = lib.types.nullOr (
      lib.types.submodule {
        options = {
          email = lib.mkOption {
            type = lib.types.str;
            description = "Address of the account, also its IMAP and SMTP login.";
          };
          server = lib.mkOption {
            type = lib.types.str;
            default = config.my.smtp.host;
            description = "IMAP and SMTP server of the account.";
          };
          passwordFile = lib.mkOption {
            type = lib.types.str;
            description = "The account's password, readable by the executor account.";
          };
        };
      }
    );
  };

  config = lib.mkIf (executor.enable && cfg != null) {
    home-manager.users.executor.services.executor.mcpServers.himalaya = {
      name = "Mail";
      description = "Read, change and send mail as ${cfg.email}.";
      transport = "stdio";
      command = lib.getExe pkgs.himalaya;
      args = [
        "--config"
        "${configFile}"
        "mcp"
        "--allow-write"
        "--allow-send"
      ];
    };
  };
}
