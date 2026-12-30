# The artifacts service (service.nix) on this host's own names:
# artifacts.<location>.<domain>, and artifacts-raw.<location>.<domain> for each
# version's files. tailscale-nginx-auth names the viewer.
#
# sharing.nix adds the toolbar's Share: a temporary public link to one
# version for someone off the tailnet, published by the share service.
#
# Unlike other modules, this one picks the file of its sops secrets: every host
# that runs it uses the same ones, from nix-secrets sops/shared/artifacts.yaml.
# The token there is also the one agents.artifacts has Agent Vault send.
{
  config,
  configLib,
  lib,
  ...
}:

let
  cfg = config.services.artifacts;
  site = "${config.my.server.location}.${config.my.domain}";
  host = "${config.my.services.artifacts.subdomain}.${site}";
  rawHost = "${config.my.services.artifacts.subdomain}-raw.${site}";
  tls = {
    useACMEHost = site;
    addSSL = true;
  };
in
{
  imports = [ ./service.nix ];

  services.artifacts = {
    url = "https://${host}";
    rawUrl = "https://${rawHost}";
    viewerLogin = "$artifacts_login";
  };

  sops.secrets =
    lib.genAttrs [ "artifacts/rustfs-env" "artifacts/rustfs-secret-key" "artifacts/token" ]
      (_: {
        sopsFile = configLib.secretFile "sops/shared/artifacts.yaml";
      });

  my.dashboard.services.artifacts = {
    label = "Artifacts";
    description = "Gallery of every published artifact";
    inherit (cfg) url;
    category = "agents";
    icon = "mdi-folder-multiple-outline";
  };

  # Puts the viewer's Tailscale login on /_api/ requests.
  services.nginx.tailscaleAuth.enable = true;

  services.nginx.virtualHosts.${rawHost} = tls;
  services.nginx.virtualHosts.${host} = tls // {
    # auth_request asks tailscale-nginx-auth who the caller is.
    locations."/_api/".extraConfig = ''
      auth_request /_auth;
      # The full login (ada@example.com), which versions' owners use too.
      auth_request_set $artifacts_login $upstream_http_tailscale_user;
    '';
    locations."= /_auth".extraConfig = ''
      internal;
      proxy_pass http://unix:${config.services.tailscaleAuth.socketPath};
      proxy_pass_request_body off;
      proxy_set_header Content-Length "";
      proxy_set_header Host $host;
      proxy_set_header Remote-Addr $remote_addr;
      proxy_set_header Remote-Port $remote_port;
      proxy_set_header Original-URI $request_uri;
      # Refuses nodes shared from other tailnets. tailscale-nginx-auth cuts the
      # tailnet from the node's FQDN, so it keeps the trailing dot.
      proxy_set_header Expected-Tailnet "${config.my.tailnet}.";
    '';
  };
}
