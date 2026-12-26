{
  config,
  configLib,
  ...
}:

let
  port = 3536;
  domain = "${config.my.services.forgejo.subdomain}.${config.my.server.location}.${config.my.domain}";
in
{
  imports = [
    (configLib.relativeToRoot "modules/nixos/services/nginx")
    ./backups.nix
    ./repos.nix
  ];

  services.forgejo = {
    enable = true;
    lfs.enable = true;
    settings = {
      DEFAULT.APP_NAME = "${config.my.domain}: Forgejo";
      # The first account to sign up would be an admin; forgejo-repos makes it.
      service.DISABLE_REGISTRATION = true;
      server = {
        DOMAIN = domain;
        ROOT_URL = "https://${domain}/";
        HTTP_PORT = port;
      };
      mailer = {
        ENABLED = true;
        PROTOCOL = "smtps";
        SMTP_ADDR = config.my.smtp.host;
        SMTP_PORT = config.my.smtp.port;
        FROM = "Forgejo <${config.my.smtp.from}>";
        USER = config.my.smtp.from;
      };
    };
    secrets.mailer.PASSWD = config.my.smtp.passwordFile;
  };

  services.nginx.virtualHosts.${domain} = {
    useACMEHost = "${config.my.server.location}.${config.my.domain}";
    addSSL = true;
    locations."/" = {
      proxyPass = "http://localhost:${toString port}";
      proxyWebsockets = true;
      # Git pushes and LFS uploads
      extraConfig = "client_max_body_size 0;";
    };
  };

  my.dashboard.services.forgejo = {
    label = "Forgejo";
    description = "Git repository manager";
    url = "https://${domain}";
    category = "apps";
    icon = "forgejo";
  };
}
