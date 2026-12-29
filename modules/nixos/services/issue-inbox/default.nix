# The homelab issue inbox: every 15 minutes this server files the problems it
# finds in itself (failed units, full disks, failing SMART checks, sustained
# memory or IO pressure, errors its journal keeps repeating) as issues in
# my.forgejo.inboxRepo on tubby's Forgejo, one per problem. Nothing notifies
# anyone; agents work through them over Executor's Forgejo MCP. pkgs/issue-inbox
# describes how problems are fingerprinted and filed. Report one by hand:
#
#   sudo issue-inbox report -key <what> -title <title> -body <details>
#
# The token can only write issues: a Forgejo access token of my.username with
# the write:issue scope, in nix-secrets sops/shared/forgejo-inbox.yaml.
{
  config,
  configLib,
  lib,
  pkgs,
  ...
}:

let
  issue-inbox = pkgs.runCommand "issue-inbox" { nativeBuildInputs = [ pkgs.makeWrapper ]; } ''
    makeWrapper ${lib.getExe pkgs.issue-inbox} $out/bin/issue-inbox ${
      lib.escapeShellArgs [
        "--prefix"
        "PATH"
        ":"
        (lib.makeBinPath [
          config.systemd.package
          pkgs.smartmontools
        ])
        "--set"
        "ISSUE_INBOX_URL"
        config.my.forgejo.url
        "--set"
        "ISSUE_INBOX_REPO"
        config.my.forgejo.inboxRepo
        "--set"
        "ISSUE_INBOX_HOST"
        config.networking.hostName
        "--set"
        "ISSUE_INBOX_TOKEN_FILE"
        config.sops.secrets."forgejo-inbox/token".path
        "--set"
        "ISSUE_INBOX_STATE"
        "/var/lib/issue-inbox/state.json"
      ]
    }
  '';
in
{
  sops.secrets."forgejo-inbox/token" = {
    sopsFile = configLib.secretFile "sops/shared/forgejo-inbox.yaml";
    key = "token";
  };

  environment.systemPackages = [ issue-inbox ];

  systemd.services.issue-inbox = {
    description = "File this server's problems in the homelab issue inbox";
    wants = [ "network-online.target" ];
    after = [ "network-online.target" ];
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${lib.getExe' issue-inbox "issue-inbox"} sweep";
      StateDirectory = "issue-inbox";
    };
  };

  systemd.timers.issue-inbox = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "*:0/15";
      RandomizedDelaySec = "2min";
    };
  };
}
