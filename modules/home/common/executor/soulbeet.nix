{
  config,
  lib,
  osConfig,
  pkgs,
  ...
}:
let
  executor = config.services.executor;
  origin = "https://${osConfig.my.services.media.soulbeet.subdomain}.t.${osConfig.my.domain}";
  # Register on demand so Executor can start while Tubby is offline.
  registration = {
    owner = "org";
    slug = "soulbeet";
    originIntegration = "soulbeet";
    clientName = "Executor on ${osConfig.networking.hostName}";
    registrationEndpoint = "${origin}/oauth/register";
    authorizationUrl = "${origin}/oauth/authorize";
    tokenUrl = "${origin}/oauth/token";
    resource = "${origin}/mcp";
    # Discovery advertises only soulful. Refresh tokens require offline_access.
    scopes = [
      "soulful"
      "offline_access"
    ];
  };
in
{
  services.executor.mcpServers.soulbeet = {
    name = "Soulbeet";
    description = "Review music imports and match or correct tags.";
    endpoint = registration.resource;
    remoteTransport = "streamable-http";
    authentication = "oauth2";
    oauthScopes = registration.scopes;
  };

  # Executor's built-in client ID only allows loopback callbacks. Reusing the
  # same client ID for a listener also replaces their other Soulbeet grant.
  home.packages = [
    (pkgs.writeShellApplication {
      name = "soulbeet-connect";
      runtimeInputs = [
        pkgs.curl
        pkgs.jq
      ];
      text = ''
        executor_oauth() {
          jq -er '"Authorization: Bearer " + .token' ${lib.escapeShellArg "${executor.dataDir}/server-control/auth.json"} |
            curl --fail-with-body --silent --show-error --header @- --json "$2" \
              "http://${executor.host}:${toString executor.port}/api/oauth/$1"
        }

        client=$(executor_oauth clients/register-dynamic ${lib.escapeShellArg (builtins.toJSON registration)})
        request=$(jq -ce '{client: .client, clientOwner: "org", owner: "org", name: "default",
          integration: "soulbeet", template: "oauth2"}' <<<"$client")
        executor_oauth start "$request" | jq -er .authorizationUrl
      '';
    })
  ];
}
