# WhatsApp for Hermes: whatsapp-mcp keeps linked accounts and their messages and
# serves them over MCP on localhost. mcp-task-proxy adds wait_for_message, which
# Hermes gets as a background task. Accounts are linked at the nginx host below.
{
  config,
  configLib,
  lib,
  pkgs,
  ...
}:

let
  mcpPort = 8770;
  uiPort = 8771;
  host = "${config.my.services.whatsapp.subdomain}.${config.my.server.location}.${config.my.domain}";
  limits = config.services.whatsapp-mcp.limits;
  option =
    type: default: description:
    lib.mkOption { inherit type default description; };
  count = option lib.types.ints.positive;
in
{
  imports = [
    (configLib.relativeToRoot "modules/nixos/services/nginx")
    ../mcp-task-proxy
  ];

  # Keep Hermes' sends clear of WhatsApp's spam detection, which bans accounts
  # that message many strangers or send the same text to many chats. Counted per
  # linked account, over sends made through MCP only.
  options.services.whatsapp-mcp.limits = {
    gapSeconds = {
      min = option lib.types.ints.unsigned 2 "Least seconds between two sends.";
      max =
        option lib.types.ints.unsigned 7
          "Most seconds between two sends sent back to back; each gap is random between min and max.";
    };
    perMinute = count 5 "Sends per minute.";
    perHour = count 60 "Sends per hour.";
    perDay = count 300 "Sends per day.";
    newContactsPerHour = count 3 "Chats that have never written to the account sent to per hour.";
    newContactsPerDay = count 10 "Chats that have never written to the account sent to per day.";
    sameTextChatsPerHour = count 3 "Chats the same text is sent to per hour.";
    rateLimitedPauseHours = count 24 "Hours the account sends nothing after WhatsApp answers a send with its rate-limit error (463).";
  };

  config.systemd.services.whatsapp-mcp = {
    wantedBy = [ "multi-user.target" ];
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    environment.TZ = config.time.timeZone;
    serviceConfig = {
      ExecStart = lib.escapeShellArgs [
        (lib.getExe pkgs.whatsapp-mcp)
        "-mcp=127.0.0.1:${toString mcpPort}"
        "-ui=127.0.0.1:${toString uiPort}"
        "-min-gap=${toString limits.gapSeconds.min}s"
        "-max-gap=${toString limits.gapSeconds.max}s"
        "-per-minute=${toString limits.perMinute}"
        "-per-hour=${toString limits.perHour}"
        "-per-day=${toString limits.perDay}"
        "-new-per-hour=${toString limits.newContactsPerHour}"
        "-new-per-day=${toString limits.newContactsPerDay}"
        "-same-text-chats=${toString limits.sameTextChatsPerHour}"
        "-rate-limited-pause=${toString limits.rateLimitedPauseHours}h"
      ];
      DynamicUser = true;
      StateDirectory = "whatsapp-mcp";
      Restart = "always";
    };
  };

  config.services.mcp-task-proxy.instances.whatsapp = {
    port = 8772;
    upstream.url = "http://127.0.0.1:${toString mcpPort}/mcp";
    tasks.wait_for_message = {
      poll = "new_messages";
      until = "messages";
      cursor = {
        arg = "after";
        from = "cursor";
      };
      every_s = 2;
      description = "Wait for the next WhatsApp messages from others, optionally only in one chat or account.";
    };
  };

  config.services.nginx.virtualHosts.${host} = {
    useACMEHost = "${config.my.server.location}.${config.my.domain}";
    addSSL = true;
    locations."/" = {
      proxyPass = "http://127.0.0.1:${toString uiPort}";
      recommendedProxySettings = true;
    };
  };

  config.my.dashboard.services.whatsapp = {
    label = "WhatsApp";
    description = "Link WhatsApp accounts for Hermes";
    url = "https://${host}";
    category = "apis & mcps";
    icon = "whatsapp";
  };
}
