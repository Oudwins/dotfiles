# Mail server (simple-nixos-mailserver) for every mail domain the host's
# accounts use. With services.mailHosting.dns.enable it is also the public
# mail host: it serves the MTA-STS policy and describes the DNS records every
# domain needs, which `just dns` publishes (docs/mail.md).
{
  config,
  lib,
  pkgs,
  inputs,
  ...
}:

let
  cfg = config.services.mailHosting;
  ms = config.mailserver;
  domainOf = address: lib.last (lib.splitString "@" address);
  reportDomain = domainOf cfg.reportAddress;

  # One policy for every domain, since they all use this host as their MX.
  # RFC 8461 ends policy lines with CRLF.
  mtaStsPolicy = lib.concatMapStrings (line: line + "\r\n") [
    "version: STSv1"
    "mode: ${cfg.mtaSts.mode}"
    "mx: ${ms.fqdn}"
    "max_age: 604800"
  ];
  # A new id tells senders to fetch the policy again.
  mtaStsId = builtins.substring 0 20 (builtins.hashString "sha256" mtaStsPolicy);

  # The sops secret a DKIM key file comes from, so `just dns` can derive the
  # public key from the same private key the server signs with.
  dkimSource =
    keyFile:
    let
      secret = lib.findFirst (s: s.path == keyFile) null (lib.attrValues config.sops.secrets);
    in
    lib.optionalAttrs (secret != null) {
      sopsFile = toString secret.sopsFile;
      inherit (secret) key;
    };
  dkimSelectors = domain: ms.dkim.domains.${domain}.selectors or { };

  # `match` is the content prefix that marks a record at this name and type as
  # ours; anything else there is left alone.
  txt = name: match: content: {
    inherit name match content;
    type = "TXT";
  };

  domainRecords =
    domain:
    let
      settings = cfg.domains.${domain};
      all = settings.records == "all";
    in
    [
      {
        name = domain;
        type = "MX";
        match = "";
        content = ms.fqdn;
        priority = 10;
      }
      {
        name = "mta-sts.${domain}";
        type = "CNAME";
        match = "";
        content = ms.fqdn;
      }
      (txt "_mta-sts.${domain}" "v=STSv1" "v=STSv1; id=${mtaStsId}")
      (txt "_smtp._tls.${domain}" "v=TLSRPTv1" "v=TLSRPTv1; rua=mailto:${cfg.reportAddress}")
    ]
    ++ lib.mapAttrsToList (selector: key: {
      name = "${selector}._domainkey.${domain}";
      type = "TXT";
      match = "";
      dkim = dkimSource key.keyFile;
    }) (dkimSelectors domain)
    ++ lib.optionals all [
      (txt domain "v=spf1" (
        lib.concatStringsSep " " (
          [ "v=spf1 mx" ] ++ map (include: "include:${include}") settings.spf.include ++ [ "-all" ]
        )
      ))
      (txt "_dmarc.${domain}" "v=DMARC1"
        "v=DMARC1; p=${settings.dmarc.policy}; rua=mailto:${cfg.reportAddress}"
      )
    ]
    # Lets this domain send its DMARC reports to an address on another domain.
    ++ lib.optional (domain != reportDomain) (
      txt "${domain}._report._dmarc.${reportDomain}" "" "v=DMARC1"
    );
in
{
  imports = [ inputs.simple-nixos-mailserver.nixosModules.default ];

  options.services.mailHosting = {
    dns = {
      enable = lib.mkEnableOption "serving MTA-STS and publishing DNS records (`just dns`) for every mail domain";
      spec = lib.mkOption {
        type = lib.types.attrs;
        readOnly = true;
        description = "What `just dns` reads: the records to publish and the domains to check.";
      };
    };

    reportAddress = lib.mkOption {
      type = lib.types.str;
      description = "Where every domain's DMARC and TLS reports go.";
    };

    mtaSts.mode = lib.mkOption {
      type = lib.types.enum [
        "testing"
        "enforce"
      ];
      default = "testing";
      description = "testing only reports TLS failures; enforce makes senders refuse to deliver without TLS.";
    };

    domains = lib.mkOption {
      description = "Settings per mail domain. Every domain the accounts use gets the defaults.";
      default = { };
      type = lib.types.attrsOf (
        lib.types.submodule {
          options = {
            records = lib.mkOption {
              type = lib.types.enum [
                "all"
                "server"
              ];
              default = "all";
              description = ''
                all: publish every mail record. server: only the records this
                server must get right (MX, DKIM, MTA-STS, TLS reporting); SPF
                and DMARC stay with whoever runs the domain's other senders.
              '';
            };
            spf.include = lib.mkOption {
              type = lib.types.listOf lib.types.str;
              default = [ ];
              description = "Other senders allowed in the SPF record, besides this server.";
            };
            dmarc.policy = lib.mkOption {
              type = lib.types.enum [
                "none"
                "quarantine"
                "reject"
              ];
              default = "none";
            };
          };
        }
      );
    };
  };

  config = lib.mkMerge [
    {
      # nixos-mailserver requires a local DNSSEC-validating resolver
      services.unbound.enable = true;

      security.acme.certs.${ms.fqdn} = { };

      mailserver = {
        enable = true;
        enableNixpkgsReleaseCheck = false;
        domains = lib.unique (map domainOf (lib.attrNames ms.accounts));
        x509.useACMEHost = ms.fqdn;

        mailboxes.Junk = {
          auto = "subscribe";
          special_use = "\\Junk";
        };

        # full text search & don't store indexes with emails
        indexDir = "/var/lib/dovecot/indices";
        fullTextSearch = {
          enable = true;
          # index new email as they arrive
          autoIndex = true;
        };
      };

      services.mailHosting.domains = lib.genAttrs ms.domains (_: { });
    }

    (lib.mkIf cfg.dns.enable {
      assertions = [
        {
          assertion = lib.all (domain: lib.elem domain ms.domains) (lib.attrNames cfg.domains);
          message = "services.mailHosting.domains has a domain no mail account uses.";
        }
      ]
      ++ map (domain: {
        assertion =
          dkimSelectors domain != { }
          && lib.all (key: key.keyFile != null && dkimSource key.keyFile != { }) (
            lib.attrValues (dkimSelectors domain)
          );
        message = "Mail domain ${domain} needs its DKIM keys from sops: set mailserver.dkim.domains.<domain>.selectors.<selector>.keyFile to a sops secret's path.";
      }) ms.domains;

      services.mailHosting.dns.spec = {
        inherit (ms) fqdn;
        inherit (ms) domains;
        records = lib.concatMap domainRecords ms.domains;
      };

      # HTTP-01: the host's DNS token need not cover every mail domain's zone.
      security.acme.certs = lib.genAttrs (map (domain: "mta-sts.${domain}") ms.domains) (_: {
        dnsProvider = null;
      });

      services.nginx = {
        enable = true;
        virtualHosts = lib.genAttrs (map (domain: "mta-sts.${domain}") ms.domains) (_: {
          enableACME = true;
          forceSSL = true;
          # NGINX2Shell (CVE-2026-123007/123633) is only reachable over HTTP/2.
          # Re-enable once nixpkgs ships nginx >= 1.30.7.
          http2 = false;
          locations."= /.well-known/mta-sts.txt" = {
            alias = pkgs.writeText "mta-sts.txt" mtaStsPolicy;
            extraConfig = "default_type text/plain;";
          };
        });
      };

      networking.firewall.allowedTCPPorts = [
        80
        443
      ];
    })
  ];
}
