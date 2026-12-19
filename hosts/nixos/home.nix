# Home-manager users on this host.
{ inputs, ... }:

{
  home-manager.users.tmx =
    {
      config,
      lib,
      osConfig,
      pkgs,
      ...
    }:
    {
      imports = [
        ../../users/tmx/home.nix
        ../../modules/home/linux
        inputs.clips.homeManagerModules.default
      ];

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
          S3_SECRET_ACCESS_KEY = "${config.xdg.stateHome}/clips/rustfs-secret-key";
        };
      };
      systemd.user.services.clips = {
        Unit = {
          After = [ "sops-nix.service" ];
          Wants = [ "sops-nix.service" ];
        };
        # Fetch once using the workstation's trusted SSH connection. Subsequent
        # starts can open the local library even when Vela is offline.
        Service.ExecStartPre = toString (
          pkgs.writeShellScript "clips-storage-key" ''
            set -eu
            file=${lib.escapeShellArg config.services.clips.secretFiles.S3_SECRET_ACCESS_KEY}
            if [ ! -s "$file" ]; then
              umask 077
              ${pkgs.coreutils}/bin/mkdir -p "''${file%/*}"
              key=$(${pkgs.openssh}/bin/ssh -T -o BatchMode=yes -o StrictHostKeyChecking=yes \
                -o ConnectTimeout=10 vela cat /var/lib/clips/rustfs-secret-key)
              [[ "$key" =~ ^[0-9a-f]{40}$ ]]
              printf '%s\n' "$key" > "$file.new"
              ${pkgs.coreutils}/bin/mv "$file.new" "$file"
            fi
          ''
        );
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
