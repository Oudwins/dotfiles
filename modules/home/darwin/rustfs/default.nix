# RustFS, an S3-compatible object store, as a launchd agent on loopback. Data
# lives in $XDG_DATA_HOME/rustfs. The buckets in services.rustfs.buckets are
# created on every start; removing one here leaves it in RustFS.
{
  config,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.services.rustfs;
  dataDir = "${config.xdg.dataHome}/rustfs";
  service = pkgs.writeShellApplication {
    name = "rustfs-service";
    text = ''
      umask 077
      mkdir -p ${lib.escapeShellArg dataDir}
      RUSTFS_ACCESS_KEY_FILE=${lib.escapeShellArg cfg.accessKeyFile} \
      RUSTFS_SECRET_KEY_FILE=${lib.escapeShellArg cfg.secretKeyFile} \
        ${lib.getExe' pkgs.unstable.rustfs "rustfs"} server \
          --address ${lib.escapeShellArg cfg.address} \
          --console-address 127.0.0.1:9001 \
          ${lib.escapeShellArg dataDir} &
      server_pid=$!
      RC_CONFIG_DIR=$(mktemp -d)
      export RC_CONFIG_DIR

      # Invoked indirectly by the signal traps below.
      # shellcheck disable=SC2329
      cleanup() {
        rm -rf "$RC_CONFIG_DIR"
        kill "$server_pid" 2>/dev/null || true
        wait "$server_pid" 2>/dev/null || true
      }
      trap cleanup EXIT INT TERM

      # Keys never appear in arguments, where other processes could read them.
      printf 'schema_version = 1\n\n[[aliases]]\nname = "local"\nendpoint = "http://%s"\naccess_key = "%s"\nsecret_key = "%s"\n' \
        ${lib.escapeShellArg cfg.address} "$(< ${lib.escapeShellArg cfg.accessKeyFile})" \
        "$(< ${lib.escapeShellArg cfg.secretKeyFile})" > "$RC_CONFIG_DIR/config.toml"
      rc() { ${lib.getExe pkgs.unstable.rustfs-cli} --no-color --no-progress "$@"; }
      rc ready local --timeout 30 >/dev/null
      ${lib.concatMapStrings (bucket: ''
        rc bucket create --ignore-existing local/${bucket}
      '') cfg.buckets}
      rm -rf "$RC_CONFIG_DIR"

      status=0
      wait "$server_pid" || status=$?
      trap - EXIT INT TERM
      exit "$status"
    '';
  };
in
{
  options.services.rustfs = {
    address = lib.mkOption {
      type = lib.types.str;
      default = "127.0.0.1:9000";
      description = "Loopback address and port of the S3 API.";
    };
    accessKeyFile = lib.mkOption {
      type = lib.types.str;
      description = "File holding the root access key.";
    };
    secretKeyFile = lib.mkOption {
      type = lib.types.str;
      description = "File holding the root secret key (at least 8 characters).";
    };
    buckets = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = "Private buckets to create.";
    };
  };

  config = {
    home.packages = [ pkgs.unstable.rustfs-cli ];

    launchd.agents.rustfs = {
      enable = true;
      config = {
        ProgramArguments = [ (lib.getExe service) ];
        KeepAlive = true;
        ProcessType = "Background";
        RunAtLoad = true;
      };
    };
  };
}
