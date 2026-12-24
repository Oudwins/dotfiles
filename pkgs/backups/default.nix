{
  writeShellApplication,
  writeText,
  python3,
  fzf,
  systemd,
  jobs,
}:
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
    exec ${python3}/bin/python3 -I ${./backups.py} ${writeText "backup-jobs.json" (builtins.toJSON jobs)} "$@"
  '';
}
