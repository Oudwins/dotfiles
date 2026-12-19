{ config, pkgs, ... }:

let
  # see: https://github.com/NixOS/nixpkgs/blob/fe2ecaf706a5907b5e54d979fbde4924d84b65fc/pkgs/misc/tmux-plugins/default.nix#L15
  # See: https://haseebmajid.dev/posts/2023-07-10-setting-up-tmux-with-nix-home-manager/
  tmux-super-fingers = pkgs.tmuxPlugins.mkTmuxPlugin {
    pluginName = "tmux-super-fingers";
    version = "unstable-2023-01-06";
    src = pkgs.fetchFromGitHub {
      owner = "artemave";
      repo = "tmux_super_fingers";
      rev = "2c12044984124e74e21a5a87d00f844083e4bdf7";
      sha256 = "sha256-cPZCV8xk9QpU49/7H8iGhQYK6JwWjviL29eWabuqruc=";
    };
  };

  home = config.home.homeDirectory;
  # Tells droner the calling session, directory and client. Only run-shell
  # expands formats, so the popups are opened through it.
  droner = "DRONER_CURRENT=#{q:session_name} DRONER_CWD=#{q:pane_current_path} DRONER_CLIENT=#{q:client_name} droner";
  dronerPopup = "tmux display-popup -c #{q:client_name} -E -w 80% -h 60% -T droner env ${droner}";
in
{
  home.packages = with pkgs; [ fzf ];

  programs.tmux = {
    enable = true;
    terminal = "tmux-256color";
    historyLimit = 100000;
    plugins = [
      pkgs.tmuxPlugins.sensible
      {
        plugin = pkgs.tmuxPlugins.vim-tmux-navigator;
        extraConfig = ''
          # sets <leader>C-l to clear terminal
          bind C-l send-keys 'C-l'
        '';
      }
      pkgs.tmuxPlugins.tokyo-night-tmux
      {
        plugin = pkgs.tmuxPlugins.yank;
        extraConfig = ''
          set -g @yank_selection_mouse clipboard
        '';
      }
      pkgs.tmuxPlugins.resurrect
      pkgs.tmuxPlugins.continuum
    ];
    extraConfig = ''
      # allows mouse support
      set -g mouse on
      # integrates clipboard
      set -s set-clipboard on
      ###
      # Key Bindings
      ###
      # vim bindings
      set -g mode-keys vi
      # Sets alt+{n} for switching windows
      bind-key -n M-1 select-window -t :1
      bind-key -n M-2 select-window -t :2
      bind-key -n M-3 select-window -t :3
      bind-key -n M-4 select-window -t :4
      bind-key -n M-5 select-window -t :5
      bind-key -n M-6 select-window -t :6
      bind-key -n M-7 select-window -t :7
      bind-key -n M-8 select-window -t :8
      # configures moving between windows with prefix + {hl}
      bind-key -T prefix h previous-window
      bind-key -T prefix l next-window
      # Start windows and panes at 1, not 0
      set -g base-index 1
      set -g pane-base-index 1
      set-window-option -g pane-base-index 1
      set-option -g renumber-windows on
      # Stay in CWD on split
      bind '"' split-window -v -c "#{pane_current_path}"
      bind % split-window -h -c "#{pane_current_path}"
      # set <leader>R to reload config
      unbind R
      bind R source-file ~/.config/tmux/tmux.conf \; display-message "Config reloaded..."
      # open tmux sessionizer
      bind-key -n M-k display-popup -E "${home}/dotfiles/scripts/tmux-sessionizer.sh"
      # droner (Ghostty sends these for cmd+n, cmd+shift+n, cmd+[, cmd+], cmd+enter)
      bind-key -n M-n run-shell -b "${dronerPopup} launch"
      bind-key -n M-N run-shell -b "${dronerPopup} launch --here"
      bind-key -n M-[ run-shell "${droner} prev"
      bind-key -n M-] run-shell "${droner} next"
      # Send and next reaches only managed Pi, as Super+Enter
      bind-key -n C-M-S-Enter if-shell -F "#{&&:#{@droner_id},#{==:#{window_index},1}}" "send-keys -H 1b 5b 31 33 3b 39 75"

      ###
      # Plugin Key Bindings
      ###
      # YANK Plugin key bindings
      bind-key -T copy-mode-vi v send-keys -X begin-selection
      bind-key -T copy-mode-vi C-v send-keys -X rectangle-toggle

      # needed for pi.dev
      set -g extended-keys on
      set -g extended-keys-format csi-u
    '';
  };
}
