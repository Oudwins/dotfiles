# Home-manager users on this host.
{ inputs, ... }:

{
  home-manager.users.tmx =
    {
      config,
      configLib,
      lib,
      osConfig,
      pkgs,
      ...
    }:
    {
      imports = [
        ../../users/tmx/home.nix
        ../../modules/home/linux
        ../../modules/home/common/executor/soulbeet.nix
        inputs.clips.homeManagerModules.default
        inputs.graphvim.homeManagerModules.default
      ];

      # Its config.json is Stow-linked, and its pr-review-doc skill is
      # agents/commands/pr-review-doc, so neither settings nor installSkill.
      services.graphvim.enable = true;

      # Keep the app and its QA context local. Only media goes to Vela.
      services.clips = {
        enable = true;
        environment = {
          CLIPS_TRANSCRIPTION_PROVIDER = "elevenlabs";
          S3_ENDPOINT = "https://clips.vela.${osConfig.my.domain}";
          S3_BUCKET = "clips";
          S3_REGION = "us-east-1";
          S3_ACCESS_KEY_ID = "clips";
        };
        secretFiles = {
          ELEVENLABS_API_KEY = config.sops.secrets."elevenlabs/api_key".path;
          S3_SECRET_ACCESS_KEY = config.sops.secrets."clips/rustfs-secret-key".path;
        };
      };
      # Vela's RustFS user reads the same key.
      sops.secrets."clips/rustfs-secret-key".sopsFile = configLib.secretFile "sops/shared/clips.yaml";
      systemd.user.services.clips = {
        Unit = {
          After = [ "sops-nix.service" ];
          Wants = [ "sops-nix.service" ];
        };
        # The database lock survives an unclean stop, and its PID can be reused
        # after a reboot, which makes Clips refuse to open its own database.
        Service.ExecStartPre = "${pkgs.coreutils}/bin/rm -f ${config.xdg.dataHome}/clips/data/pglite.agent-native-pglite.lock";
      };
      # Connect it once with OAuth in Executor.
      services.executor.mcpServers.clips = {
        name = "Clips";
        description = "QA recordings: transcripts, frames and browser context";
        endpoint = "http://127.0.0.1:${toString config.services.clips.port}/_agent-native/mcp";
        authentication = "oauth2";
      };
      my.dashboard.services.clips = {
        label = "Clips";
        description = "QA screen recordings";
        url = "http://127.0.0.1:${toString config.services.clips.port}";
        category = "apps";
        icon = "mdi-record-rec";
      };

      # Installed outside Nix; this is the port it listens on.
      my.dashboard.services.t3code = {
        label = "T3 Code";
        description = "Coding agent workspace";
        url = "http://127.0.0.1:3773";
        category = "agents";
        icon = "mdi-code-braces";
      };

      home.packages = with pkgs; [
        xclip # clipboard
        # dotool # virtual keyboard for typing anywhere
      ];

      home.sessionVariables =
        let
          home = config.home.homeDirectory;
          projectParentDirs = [
            "open_source"
            "work"
            "personal"
            "projects"
            ".config"
          ];
          projects = [
            "dotfiles"
            "nix-secrets"
          ];
          obsidianDirs = [ "notes" ];
        in
        {
          TERMINAL = "ghostty";
          EDITOR = "nvim";
          CODE_PROJECTS_PARENT_DIRS = builtins.concatStringsSep ":" (
            map (dir: "${home}/${dir}") projectParentDirs
          );
          CODE_PROJECTS = builtins.concatStringsSep ":" (map (dir: "${home}/${dir}") projects);
          OBSIDIAN_VAULT_DIRS = builtins.concatStringsSep ":" (map (dir: "${home}/${dir}") obsidianDirs);
          LAUNCHER = "rofi -show drun";
          DMENU = "rofi -dmenu";
          SCREENSHOT = "flameshot gui";
          GTK_THEME = "Adwaita:dark";
          QT_STYLE_OVERRIDE = lib.mkForce "Fusion";
          BROWSER = "brave";
        };
    };
}
