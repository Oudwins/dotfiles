# Tubby runs socialmemory (modules/nixos/services/socialmemory). Phones upload
# conversation audio here; the server deletes it once it is transcribed.
{
  config,
  configLib,
  ...
}:

let
  bucket = "socialmemory";
  site = "${config.my.server.location}.${config.my.domain}";
in
{
  # Tubby reads the same key from this shared file.
  sops.secrets."socialmemory/rustfs-secret-key".sopsFile =
    configLib.secretFile "sops/shared/socialmemory.yaml";

  services.rustfs = {
    # Catches audio the server never got to delete.
    buckets.${bucket}.lifecycle.Rules = [
      {
        ID = "expire";
        Status = "Enabled";
        Expiration.Days = 7;
      }
    ];
    users.${bucket} = {
      secretKeyFile = config.sops.secrets."socialmemory/rustfs-secret-key".path;
      policy = {
        Version = "2012-10-17";
        Statement = [
          {
            Effect = "Allow";
            Action = [
              "s3:GetObject"
              "s3:PutObject"
              "s3:DeleteObject"
            ];
            Resource = [ "arn:aws:s3:::${bucket}/*" ];
          }
          {
            # Without it, looking up a missing object is a 403 instead of a 404.
            Effect = "Allow";
            Action = [ "s3:ListBucket" ];
            Resource = [ "arn:aws:s3:::${bucket}" ];
          }
        ];
      };
    };
  };

  # Keep the RustFS API and console on loopback. Forward only path-style
  # requests for this bucket, preserving the signed Host and request URI.
  services.nginx.virtualHosts."${config.my.services.socialmemory.subdomain}.${site}" = {
    useACMEHost = site;
    onlySSL = true;
    locations."/".return = "404";
    locations."~ ^/${bucket}(/|$)" = {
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
