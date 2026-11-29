# Lets the self-hosted Executor run `himalaya mcp` for one mail account over
# stdio, inside its container. Add it in Executor's UI as a stdio MCP with
# command /usr/local/bin/himalaya-mcp. The agent may read, change and send mail.
{ config, lib, pkgs, ... }:

let
  executor = config.services.executor;
  cfg = executor.himalaya;
  # Where the container sees the password.
  passwordPath = "/run/secrets/himalaya-password";
  login = {
    username = cfg.email;
    # A list runs without a shell; the image has no /bin/sh.
    password.command = [ "${pkgs.coreutils}/bin/cat" passwordPath ];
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
  # A fixed path for Executor's UI, so updates need no edit there.
  launcher = pkgs.writeShellScript "himalaya-mcp" ''
    exec ${lib.getExe pkgs.himalaya} --config ${configFile} mcp --allow-write --allow-send
  '';
in
{
  options.services.executor.himalaya = lib.mkOption {
    default = null;
    description = "The mail account Executor serves through himalaya, if any.";
    type = lib.types.nullOr (lib.types.submodule {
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
          type = lib.types.path;
          description = "The account's password, readable by Executor's container user (65532). The mount pins the file it was given, so a new password needs a restart of the container.";
        };
      };
    });
  };

  config = lib.mkIf (executor.enable && cfg != null) {
    virtualisation.oci-containers.containers.executor.volumes = [
      # The launcher and everything it runs live in the store.
      "/nix/store:/nix/store:ro"
      "${launcher}:/usr/local/bin/himalaya-mcp:ro"
      "${cfg.passwordFile}:${passwordPath}:ro"
    ];
  };
}
