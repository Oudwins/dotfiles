{
  buildGoModule,
  lib,
  writeShellApplication,
  writeText,
  fzf,
  systemd,
  jobs,
}:
let
  backups = buildGoModule {
    pname = "backups";
    version = "0.1.0";
    src = lib.cleanSource ./.;
    vendorHash = null;
    env.CGO_ENABLED = 0;
  };
in
writeShellApplication {
  name = "backups";
  runtimeInputs = [
    fzf
    systemd
  ];
  inheritPath = false;
  text = ''
    # The NixOS Restic wrappers set the repository and credentials at runtime.
    export PATH="$PATH:/run/current-system/sw/bin"
    unset FZF_DEFAULT_OPTS FZF_DEFAULT_OPTS_FILE
    exec ${backups}/bin/backups ${writeText "backup-jobs.json" (builtins.toJSON jobs)} "$@"
  '';
}
