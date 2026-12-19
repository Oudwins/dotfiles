# The NixOS workstation runs Clips. Vela stores its private recordings.
{
  config,
  configLib,
  ...
}:

let
  bucket = "clips";
  site = "${config.my.server.location}.${config.my.domain}";
in
{
  # The workstation reads the same key from this shared file.
  sops.secrets."clips/rustfs-secret-key".sopsFile = configLib.secretFile "sops/shared/clips.yaml";

  services.rustfs = {
    buckets.${bucket} = { };
    users.${bucket} = {
      secretKeyFile = config.sops.secrets."clips/rustfs-secret-key".path;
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
            Resource = [ "arn:aws:s3:::${bucket}/*" ];
          }
          {
            Effect = "Allow";
            Action = [
              "s3:ListBucket"
              "s3:GetBucketVersioning"
            ];
            Resource = [ "arn:aws:s3:::${bucket}" ];
          }
        ];
      };
    };
  };

  # Keep the RustFS API and console on loopback. Forward only path-style
  # requests for this bucket, preserving the signed Host and request URI.
  services.nginx.virtualHosts."clips.${site}" = {
    useACMEHost = site;
    onlySSL = true;
    locations."/".return = "404";
    locations."~ ^/${bucket}(/|$)" = {
      proxyPass = "http://${config.services.rustfs.settings.RUSTFS_ADDRESS}";
      extraConfig = ''
        allow 100.64.0.0/10;
        allow fd7a:115c:a1e0::/48;
        deny all;
        proxy_set_header Host $http_host;
        proxy_http_version 1.1;
        proxy_request_buffering off;
        proxy_buffering off;
        client_max_body_size 0;
      '';
    };
  };
}
