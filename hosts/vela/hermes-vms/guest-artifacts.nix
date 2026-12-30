# The VM's own artifacts site: the gallery and artifacts on port 8444 of its
# Tailscale node, and their raw files on 8445, another origin. Only its user
# and the tailnet's members see it; vela's site stays out of their reach.
{
  configLib,
  fqdn,
  lib,
  config,
  ...
}:

let
  # Only root and nginx can open /run/nginx, so /_api/ requests come from
  # tailscaled, which replaces any Tailscale-User-Login the client sent.
  # On a port, Hermes could connect too, and comment as anyone.
  sites = {
    "8444" = "/run/nginx/artifacts.sock";
    "8445" = "/run/nginx/artifacts-raw.sock";
  };
in
{
  imports = [
    (configLib.relativeToRoot "modules/nixos/services/artifacts/service.nix")
    (configLib.relativeToRoot "modules/nixos/services/hermes-agent/artifacts.nix")
  ];

  services.artifacts = {
    url = "https://${fqdn}:8444";
    rawUrl = "https://${fqdn}:8445";
    viewerLogin = "$http_tailscale_user_login";
  };

  services.nginx.virtualHosts = lib.mapAttrs' (
    port: socket:
    lib.nameValuePair "${fqdn}:${port}" {
      serverName = fqdn;
      listen = [ { addr = "unix:${socket}"; } ];
    }
  ) sites;

  systemd.services.tailscale-serve.script = lib.mkAfter (
    lib.concatStrings (
      lib.mapAttrsToList (port: socket: ''
        ${lib.getExe config.services.tailscale.package} serve --bg --https=${port} unix:${socket}
      '') sites
    )
  );
}
