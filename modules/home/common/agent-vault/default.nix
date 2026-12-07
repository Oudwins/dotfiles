{
  config,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.services.agent-vault;
  runner = pkgs.agent-vault-service.override { agent-vault = cfg.package; };
  json = pkgs.formats.json { };
  configFiles = [
    cfg.configFile
  ]
  ++ lib.optional (cfg.settings != { }) (json.generate "agent-vault-settings.json" cfg.settings);
  modes = {
    agent-vault = "server";
    agent-vault-credentials = "credentials";
    agent-vault-router = "router";
  };
  arguments =
    mode:
    if mode == "router" then
      [
        "${pkgs.agent-vault-router}/bin/agent-vault-router"
      ]
      ++ configFiles
    else
      [
        "${runner}/bin/agent-vault-service"
        mode
        "--config"
      ]
      ++ configFiles;
  environment = {
    AGENT_VAULT_TELEMETRY = "false";
    AGENT_VAULT_OWNER_EMAIL = cfg.ownerEmail;
    AGENT_VAULT_OWNER_PASSWORD_FILE = cfg.ownerPasswordFile;
    AGENT_VAULT_NETWORK_ALLOWLIST = lib.concatStringsSep "," (
      [
        "127.0.0.1/32"
        "::1/128"
      ]
      ++ cfg.networkAllowlist
    );
  }
  // cfg.environment;
in
{
  options.services.agent-vault = {
    enable = lib.mkEnableOption "Agent Vault, credential helper, MCP router and proxied coding-agent launchers";
    package = lib.mkOption {
      type = lib.types.package;
      default = pkgs.agent-vault;
      description = "Agent Vault package.";
    };
    configFile = lib.mkOption {
      type = lib.types.str;
      default = "${config.home.homeDirectory}/.config/agent-vault/config.json";
      description = "Stow-managed configuration for proxy ports, credential sources and upstream services.";
    };
    settings = lib.mkOption {
      inherit (json) type;
      default = { };
      description = "Host-specific additions to configFile, in the same format, e.g. services that need a secret only some hosts have.";
    };
    ownerEmail = lib.mkOption {
      type = lib.types.str;
      description = "Email of the owner account the helper registers and signs in with.";
    };
    ownerPasswordFile = lib.mkOption {
      type = lib.types.str;
      description = "File holding the owner account's password.";
    };
    environment = lib.mkOption {
      type = lib.types.attrsOf lib.types.str;
      default = { };
      description = "Service environment, including each agent service's upstream URL.";
    };
    networkAllowlist = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = "Private networks (CIDRs) Agent Vault may connect to besides loopback; all other private and CGNAT ranges stay blocked.";
    };
  };

  config = lib.mkIf cfg.enable {
    home.packages = [
      cfg.package
      runner
      pkgs.agent-vault-clients
      pkgs.agent-vault-router
    ];

    home.sessionPath = [ "${pkgs.agent-vault-clients}/bin" ];
    # The agents remain manually installed under ~/.npm. These launchers take
    # precedence even on macOS, where the shell prepends that npm directory.
    programs.zsh.envExtra = lib.mkAfter ''
      export PATH="${pkgs.agent-vault-clients}/bin:$PATH"
    '';
    programs.bash.bashrcExtra = lib.mkAfter ''
      export PATH="${pkgs.agent-vault-clients}/bin:$PATH"
    '';

    systemd.user.services = lib.mkIf pkgs.stdenv.hostPlatform.isLinux (
      lib.mapAttrs (name: mode: {
        Unit = {
          Description = name;
          After = [
            "network-online.target"
          ]
          ++ lib.optional (mode == "credentials") "agent-vault.service"
          ++ lib.optional (mode == "router") "agent-vault-credentials.service";
          Wants = [
            "network-online.target"
          ]
          ++ lib.optional (mode == "router") "agent-vault-credentials.service";
        }
        // lib.optionalAttrs (mode != "server") { PartOf = [ "agent-vault.service" ]; };
        Service = {
          ExecStart = lib.escapeShellArgs (arguments mode);
          Environment = lib.mapAttrsToList (key: value: "${key}=${value}") environment;
          Restart = "always";
          RestartSec = if mode == "credentials" then 60 else 5;
          UMask = "0077";
        };
        Install.WantedBy = [ "default.target" ];
      }) modes
    );

    # Go programs on macOS ignore SSL_CERT_FILE and trust only the keychain, so
    # trust the proxy's CA (for TLS only) in this user's login keychain, and drop
    # CAs a reset replaced. macOS asks for the login password once per new CA.
    home.activation.trustAgentVaultCA = lib.mkIf pkgs.stdenv.hostPlatform.isDarwin (
      lib.hm.dag.entryAfter [ "setupLaunchAgents" ] ''
        ca="$HOME/.agent-vault/ca.pem"
        keychain="$HOME/Library/Keychains/login.keychain-db"
        if [ ! -e "$ca" ]; then
          warnEcho "Agent Vault has no CA yet; switch again once it has started, to trust it for Go programs."
        else
          fingerprint=$(${lib.getExe pkgs.openssl} x509 -in "$ca" -noout -fingerprint -sha1 | cut -d= -f2 | tr -d :)
          for stale in $(/usr/bin/security find-certificate -a -Z -c "Agent Vault Root CA" "$keychain" 2>/dev/null \
            | sed -n 's/^SHA-1 hash: //p' | grep -vx "$fingerprint"); do
            run /usr/bin/security delete-certificate -Z "$stale" -t "$keychain" \
              || warnEcho "Could not remove an old Agent Vault CA ($stale) from the login keychain."
          done
          settings=$(mktemp)
          /usr/bin/security trust-settings-export "$settings" >/dev/null 2>&1 || true
          if ! grep -q "<key>$fingerprint</key>" "$settings"; then
            run /usr/bin/security add-trusted-cert -r trustRoot -p ssl \
              -k "$keychain" "$ca" \
              || warnEcho "Could not trust Agent Vault's CA; Go programs in agent sessions will reject its certificates."
          fi
          rm -f "$settings"
        fi
      ''
    );

    launchd.agents = lib.mkIf pkgs.stdenv.hostPlatform.isDarwin (
      lib.mapAttrs (name: mode: {
        enable = true;
        config = {
          ProgramArguments = arguments mode;
          EnvironmentVariables = environment;
          KeepAlive = true;
          RunAtLoad = true;
          ThrottleInterval = if mode == "credentials" then 60 else 5;
          ProcessType = "Background";
          StandardOutPath = "${config.home.homeDirectory}/Library/Logs/${name}.log";
          StandardErrorPath = "${config.home.homeDirectory}/Library/Logs/${name}.error.log";
        };
      }) modes
    );
  };
}
