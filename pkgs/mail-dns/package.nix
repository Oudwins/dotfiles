{
  lib,
  python3Packages,
  sops,
  openssl,
}:

python3Packages.buildPythonApplication {
  pname = "mail-dns";
  version = "0.1.0";
  pyproject = true;

  src = lib.fileset.toSource {
    root = ./.;
    fileset = lib.fileset.unions [
      ./pyproject.toml
      ./mail_dns.py
      ./tests
    ];
  };

  build-system = [ python3Packages.setuptools ];

  # Derives DKIM public keys from the private keys in sops.
  makeWrapperArgs = [
    "--prefix PATH : ${
      lib.makeBinPath [
        sops
        openssl
      ]
    }"
  ];

  nativeCheckInputs = [ python3Packages.pytestCheckHook ];

  meta = {
    description = "Publishes and checks the mail DNS records a mail host describes";
    mainProgram = "mail-dns";
    platforms = lib.platforms.linux ++ lib.platforms.darwin;
  };
}
