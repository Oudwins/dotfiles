# Lets Hermes publish with `artifact publish` (the artifacts skill) to
# this host's artifacts site. Hermes has no Agent Vault, so a loopback-only
# nginx site stands in for its router: it adds the upload token and forwards to
# the upload server. Hermes's container shares the host network, so it reaches
# that site without ever holding the token.
{
  config,
  configLib,
  lib,
  pkgs,
  ...
}:

let
  artifacts = config.services.artifacts;
  # Loopback port of the token-adding site.
  port = 8096;
  artifact = pkgs.runCommand "artifact" { nativeBuildInputs = [ pkgs.makeWrapper ]; } ''
    makeWrapper ${lib.getExe pkgs.artifact} $out/bin/artifact ${
      lib.escapeShellArgs [
        "--set-default"
        "ARTIFACT_BACKEND"
        "s3"
        "--set-default"
        "ARTIFACT_UPLOAD_URL"
        "http://127.0.0.1:${toString port}"
        "--set-default"
        "ARTIFACT_PUBLIC_URL"
        artifacts.url
      ]
    }
  '';
  # The container's HOME. extraPackages never reach its PATH, but its terminal
  # adds ~/.local/bin, and /nix/store is mounted.
  home = "${config.services.hermes-agent.stateDir}/home";
  inherit (config.services.hermes-agent) user group;
in
{
  imports = [ (configLib.relativeToRoot "modules/nixos/services/artifacts/service.nix") ];

  sops.templates."hermes-artifacts-auth.conf" = {
    owner = config.services.nginx.user;
    content = ''proxy_set_header Authorization "Bearer ${config.sops.placeholder."artifacts/token"}";'';
    reloadUnits = [ "nginx.service" ];
  };

  services.nginx.virtualHosts.hermes-artifacts = {
    listen = [
      {
        addr = "127.0.0.1";
        inherit port;
      }
    ];
    locations."/" = {
      proxyPass = "http://unix:${artifacts.socket}:/_upload/";
      # The upload server enforces the size limit.
      extraConfig = ''
        include ${config.sops.templates."hermes-artifacts-auth.conf".path};
        # Loopback: the upload server names this machine as the publisher.
        proxy_set_header X-Real-IP $remote_addr;
        client_max_body_size 0;
        proxy_request_buffering off;
      '';
    };
  };

  systemd.tmpfiles.rules = [
    "d ${home}/.local 0755 ${user} ${group} - -"
    "d ${home}/.local/bin 0755 ${user} ${group} - -"
    "L+ ${home}/.local/bin/artifact - - - - ${artifact}/bin/artifact"
  ];

  services.hermes-agent.hermesHomeFiles."skills/artifacts/SKILL.md" =
    configLib.relativeToRoot "agents/nix-skills/artifacts/SKILL.md";
}
