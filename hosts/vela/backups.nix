# Vela's RustFS stores the Restic backups of every machine in this flake that
# lists vela's location in my.restic.rustfsTargets
# (modules/nixos/core/restic-backup.nix). Each gets a private bucket,
# restic-<hostname>, and a key that only reaches it.
{
  config,
  configLib,
  lib,
  outputs,
  ...
}:

let
  inherit (config.my.server) location;
  # networking.hostName of each machine with Restic jobs that targets this host.
  sources = lib.pipe outputs.nixosConfigurations [
    lib.attrValues
    (lib.filter (
      host:
      lib.elem location host.config.my.restic.rustfsTargets && host.config.services.restic.backups != { }
    ))
    (map (host: host.config.networking.hostName))
  ];
  bucket = source: "restic-${source}";
  site = "${location}.${config.my.domain}";
in
{
  # The source machine reads the same key from this shared file.
  sops.secrets = lib.genAttrs (map bucket sources) (name: {
    sopsFile = configLib.secretFile "sops/shared/${name}.yaml";
    key = "restic/rustfs-secret-key";
  });

  services.rustfs = {
    buckets = lib.genAttrs (map bucket sources) (_: { });
    users = lib.genAttrs (map bucket sources) (name: {
      secretKeyFile = config.sops.secrets.${name}.path;
      policy = {
        Version = "2012-10-17";
        Statement = [
          {
            Effect = "Allow";
            Action = [
              "s3:GetObject"
              "s3:PutObject"
              "s3:DeleteObject"
              "s3:AbortMultipartUpload"
              "s3:ListMultipartUploadParts"
            ];
            Resource = [ "arn:aws:s3:::${name}/*" ];
          }
          {
            Effect = "Allow";
            Action = [
              "s3:ListBucket"
              "s3:GetBucketLocation"
              "s3:ListBucketMultipartUploads"
            ];
            Resource = [ "arn:aws:s3:::${name}" ];
          }
        ];
      };
    });
  };

  # Keep the RustFS API and console on loopback. Forward only path-style
  # requests for these buckets from the tailnet, preserving the signed Host and URI.
  services.nginx.virtualHosts."backups.${site}" = {
    useACMEHost = site;
    onlySSL = true;
    locations."/".return = "404";
    locations."~ ^/(${lib.concatMapStringsSep "|" bucket sources})(/|$)" = {
      proxyPass = "http://${config.services.rustfs.settings.RUSTFS_ADDRESS}";
      extraConfig = ''
        allow 100.64.0.0/10;
        allow fd7a:115c:a1e0::/48;
        deny all;
        proxy_set_header Host $host;
        proxy_http_version 1.1;
        proxy_request_buffering off;
        proxy_buffering off;
        client_max_body_size 0;
      '';
    };
  };
}
