# Files agents publish with `artifact publish` (pkgs/artifact), with versions
# and comment threads, served by `artifact serve` and a RustFS bucket on two sites:
#
#   - artifacts.<location>.<domain>: / is a gallery of every artifact, to search
#     and filter. An artifact's URL, /<id>/<path>, is a wrapper page with a
#     toolbar to switch versions and comment, around an iframe of the raw site.
#     /_upload/ is the upload server, behind the bearer token Agent Vault's
#     router adds for agents on this or any other machine (roles/agents.nix,
#     agents.artifacts); it names each version's publisher from the Tailscale
#     identity of the machine it came from. /_api/ is the gallery's and the
#     toolbar's, behind the viewer's Tailscale login (tailscale-nginx-auth).
#   - artifacts-raw.<location>.<domain>: each version's files, read-only from
#     the bucket at /<id>/@<n>/<path>, with a script added to HTML pages that
#     anchors comments. It's another origin, so an artifact's own scripts can't
#     comment, or read comments, as the viewer.
#
# sharing.nix adds the toolbar's Share: a temporary public link to one
# version for someone off the tailnet, published by the share service.
#
# A directory's URL serves its index.html. The bucket can't be listed
# anonymously; `artifact list` asks the upload server.
#
# Unlike other modules, this one declares its own sops secrets: every host that
# runs it uses the same ones, from nix-secrets sops/shared/artifacts.yaml. The
# token there is also the one agents.artifacts has Agent Vault send.
{
  config,
  configLib,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.services.artifacts;
  bucket = "artifacts";
  # Largest file accepted, in bytes; nginx and the upload server both enforce it.
  maxSize = 256 * 1024 * 1024;
  rustfs = config.services.rustfs.settings.RUSTFS_ADDRESS;
  secret = name: config.sops.secrets."artifacts/${name}".path;
  site = "${config.my.server.location}.${config.my.domain}";
  host = "${config.my.services.artifacts.subdomain}.${site}";
  rawHost = "${config.my.services.artifacts.subdomain}-raw.${site}";
  upload = "http://unix:${cfg.socket}:";
in
{
  imports = [
    (configLib.relativeToRoot "modules/nixos/services/rustfs")
    (configLib.relativeToRoot "modules/nixos/services/nginx")
  ];

  options.services.artifacts = {
    url = lib.mkOption {
      type = lib.types.str;
      default = "https://${host}";
      readOnly = true;
      description = "Where artifacts are served and uploaded; agents.artifacts uses it when its address is null.";
    };
    socket = lib.mkOption {
      type = lib.types.str;
      default = "/run/artifact-upload.sock";
      readOnly = true;
      description = "The upload server's socket, which only nginx can open.";
    };
    expireDays = lib.mkOption {
      type = lib.types.ints.positive;
      default = 180;
      description = "Days after its last upload that an artifact's file is deleted.";
    };
    shareSocket = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = "The share service's API, for the toolbar's Share (sharing.nix sets it); null hides Share.";
    };
  };

  config = {
    sops.secrets =
      lib.genAttrs [ "artifacts/rustfs-env" "artifacts/rustfs-secret-key" "artifacts/token" ]
        (_: {
          sopsFile = configLib.secretFile "sops/shared/artifacts.yaml";
        });

    services.rustfs = {
      enable = true;
      # RUSTFS_ACCESS_KEY and RUSTFS_SECRET_KEY, the root credentials.
      environmentFile = secret "rustfs-env";
      buckets.${bucket} = {
        # Anyone can read an object, but not list the bucket.
        policy = {
          Version = "2012-10-17";
          Statement = [
            {
              Effect = "Allow";
              Principal.AWS = [ "*" ];
              Action = [ "s3:GetObject" ];
              Resource = [ "arn:aws:s3:::${bucket}/*" ];
            }
          ];
        };
        # Each file is deleted this long after it was last uploaded; republishing
        # uploads every file again, so it restarts the clock.
        lifecycle.Rules = [
          {
            ID = "expire";
            Status = "Enabled";
            Expiration.Days = cfg.expireDays;
          }
        ];
      };
      # Writes and lists for the upload server, which answers `artifact list`
      # only to requests with the token; it can't delete artifacts.
      users.${bucket} = {
        secretKeyFile = secret "rustfs-secret-key";
        policy = {
          Version = "2012-10-17";
          Statement = [
            {
              Effect = "Allow";
              Action = [
                "s3:PutObject"
                "s3:AbortMultipartUpload"
                "s3:ListMultipartUploadParts"
              ];
              Resource = [ "arn:aws:s3:::${bucket}/*" ];
            }
            {
              Effect = "Allow";
              Action = [ "s3:ListBucket" ];
              Resource = [ "arn:aws:s3:::${bucket}" ];
            }
          ];
        };
      };
    };

    my.dashboard.services.artifacts = {
      label = "Artifacts";
      description = "Gallery of every published artifact";
      inherit (cfg) url;
      category = "agents";
      icon = "mdi-folder-multiple-outline";
    };

    # Puts the viewer's Tailscale login on /_api/ requests.
    services.nginx.tailscaleAuth.enable = true;

    # The server trusts the X-Webauth-Login nginx sets, so nothing else on the
    # machine, agents included, may reach it.
    systemd.sockets.artifact-upload = {
      wantedBy = [ "sockets.target" ];
      listenStreams = [ cfg.socket ];
      socketConfig = {
        SocketUser = config.services.nginx.user;
        SocketGroup = config.services.nginx.group;
        SocketMode = "0600";
      };
    };

    systemd.services.artifact-upload = {
      description = "Artifact upload server";
      after = [ "rustfs-provision.service" ];
      requires = [
        "rustfs-provision.service"
        "artifact-upload.socket"
      ];
      wantedBy = [ "multi-user.target" ];
      serviceConfig = {
        ExecStart = lib.escapeShellArgs (
          [
            (lib.getExe pkgs.artifact)
            "serve"
            "-endpoint"
            "http://${rustfs}"
            "-bucket"
            bucket
            "-access-key"
            bucket
            "-secret-key-file"
            "%d/secret-key"
            "-token-file"
            "%d/token"
            "-max-size"
            (toString maxSize)
            "-state-dir"
            "%S/artifacts"
            "-public-url"
            cfg.url
            "-raw-url"
            "https://${rawHost}"
            "-expire-days"
            (toString cfg.expireDays)
          ]
          ++ lib.optionals (cfg.shareSocket != null) [
            "-share-socket"
            cfg.shareSocket
          ]
        );
        # Each artifact's versions and comment threads.
        StateDirectory = "artifacts";
        LoadCredential = [
          "secret-key:${secret "rustfs-secret-key"}"
          # The bearer token uploads must carry; Agent Vault injects it.
          "token:${secret "token"}"
        ];
        DynamicUser = true;
        Restart = "always";
        RestartSec = 5;
        NoNewPrivileges = true;
        ProtectHome = true;
        PrivateTmp = true;
        PrivateDevices = true;
        ProtectKernelTunables = true;
        ProtectKernelModules = true;
        ProtectControlGroups = true;
      };
    };

    services.nginx.virtualHosts.${host} = {
      useACMEHost = site;
      addSSL = true;
      # The gallery; its list comes from /_api/.
      locations."= /" = {
        proxyPass = "${upload}/_index";
        extraConfig = "limit_except GET { deny all; }";
      };
      # Artifact IDs can't start with "_", so this never shadows one. Bodies
      # stream to the upload server, which rejects a missing token before
      # reading them, and asks tailscaled who the client's address is.
      locations."/_upload/" = {
        proxyPass = "${upload}/_upload/";
        extraConfig = ''
          client_max_body_size ${toString maxSize};
          proxy_request_buffering off;
          proxy_set_header X-Real-IP $remote_addr;
        '';
      };
      # The toolbar's API. auth_request asks tailscale-nginx-auth who the
      # caller is and passes on their login, replacing any the client sent.
      locations."/_api/" = {
        proxyPass = "${upload}/_api/";
        extraConfig = ''
          auth_request /_auth;
          # The full login (ada@example.com), which versions' owners use too.
          auth_request_set $artifacts_login $upstream_http_tailscale_user;
          proxy_set_header X-Webauth-Login $artifacts_login;
        '';
      };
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
      # Every artifact URL is the wrapper page.
      locations."/" = {
        proxyPass = "${upload}/_view/";
        extraConfig = "limit_except GET { deny all; }";
      };
    };

    # Anonymous reads straight from the bucket, which can't be listed.
    services.nginx.virtualHosts.${rawHost} = {
      useACMEHost = site;
      addSSL = true;
      locations."= /".return = "404";
      locations."= /_bridge.js".proxyPass = "${upload}/_bridge.js";
      # What add_after_body appends to HTML pages, wherever their </body> is.
      locations."= /_bridge.html".extraConfig = ''
        internal;
        default_type text/html;
        return 200 '<script src="/_bridge.js"></script>';
      '';
      # A version's files never change.
      locations."~ ^/[^/]+/@[0-9]+/" = {
        proxyPass = "http://${rustfs}";
        extraConfig = ''
          limit_except GET { deny all; }
          rewrite ^/(.*)/$ /${bucket}/$1/index.html break;
          rewrite ^/(.*)$ /${bucket}/$1 break;
          # add_after_body needs the body uncompressed and whole.
          proxy_set_header Accept-Encoding "";
          proxy_set_header If-None-Match "";
          proxy_set_header If-Modified-Since "";
          add_after_body /_bridge.html;
          add_header Content-Security-Policy "frame-ancestors ${host}" always;
        '';
      };
      # /<id>/<path> redirects to the latest version's.
      locations."/" = {
        proxyPass = "${upload}/_latest/";
        extraConfig = "limit_except GET { deny all; }";
      };
    };
  };
}
