# A private RustFS bucket that services and agents pass files through, each
# file deleted some days after it was last written. Every user here may read,
# write, list and delete anything in it.
{ config, lib, ... }:

let
  cfg = config.services.rustfs.temp;
in
{
  imports = [ ./. ];

  options.services.rustfs.temp = {
    bucket = lib.mkOption {
      type = lib.types.str;
      default = "temp";
      readOnly = true;
      description = "The bucket's name.";
    };
    expireDays = lib.mkOption {
      type = lib.types.ints.positive;
      default = 7;
      description = "Days after it was last written that a file is deleted.";
    };
    users = lib.mkOption {
      type = lib.types.attrsOf lib.types.str;
      default = { };
      description = "Users of the bucket, by access key, each the file holding its secret key.";
    };
  };

  config.services.rustfs = {
    enable = true;
    buckets.${cfg.bucket}.lifecycle.Rules = [
      {
        ID = "expire";
        Status = "Enabled";
        Expiration.Days = cfg.expireDays;
      }
    ];
    users = lib.mapAttrs (_: secretKeyFile: {
      inherit secretKeyFile;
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
            Resource = [ "arn:aws:s3:::${cfg.bucket}/*" ];
          }
          {
            Effect = "Allow";
            Action = [ "s3:ListBucket" ];
            Resource = [ "arn:aws:s3:::${cfg.bucket}" ];
          }
        ];
      };
    }) cfg.users;
  };
}
