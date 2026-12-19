{
  config,
  pkgs,
  lib,
  ...
}@args:
let
  # Gaps match the visible border, so the border fills the gap instead of
  # overlapping neighbours. The round style centres its stroke on the window
  # edge and clips the inner half, hence the doubled stroke width below.
  borderWidth = 6;
in
{
  services.jankyborders = {
    enable = true;
    settings = {
      style = "round";
      width = 2 * borderWidth;
      hidpi = "on";
      active_color = "0xffe2e2e3";
      # Transparent, so only the focused window gets a border.
      inactive_color = "0x00000000";
    };
  };

  programs.aerospace = {
    enable = true;
    # Home Manager runs AeroSpace as a launchd agent (start at login, kept
    # alive) and reloads it when the config changes.
    launchd.enable = true;
    settings = {
      config-version = 2;
      # Workspaces bound below; config-version 1 kept these alive implicitly.
      persistent-workspaces = [
        "1"
        "2"
        "3"
        "4"
        "5"
        "6"
        "7"
        "8"
        "9"
        "term"
      ];
      after-startup-command = [ ];
      on-window-detected = [
        {
          "if".app-id = "com.google.Chrome";
          run = "move-node-to-workspace 2";
        }
        {
          "if".app-id = "com.tinyspeck.slackmacgap";
          run = "move-node-to-workspace 3";
        }
        {
          "if".app-id = "com.t3tools.t3code";
          run = "move-node-to-workspace 4";
        }
        {
          "if".app-id = "md.obsidian";
          run = "move-node-to-workspace 5";
        }
      ];
      enable-normalization-flatten-containers = true;
      enable-normalization-opposite-orientation-for-nested-containers = true;
      accordion-padding = 30;
      default-root-container-layout = "tiles";
      default-root-container-orientation = "auto";
      on-focused-monitor-changed = [ "move-mouse monitor-lazy-center" ];
      # Workaround for nikitabobko/AeroSpace#1615: layout can lag after a window
      # closes until the next refresh. Closing focuses another window, and any
      # CLI call forces a refresh. Drop once #1615 is fixed.
      on-focus-changed = [
        "exec-and-forget ${lib.getExe config.programs.aerospace.package} list-windows --all"
      ];
      automatically-unhide-macos-hidden-apps = false;
      key-mapping = {
        preset = "qwerty";
      };
      gaps = {
        inner.horizontal = borderWidth;
        inner.vertical = borderWidth;
        outer.left = borderWidth;
        outer.bottom = borderWidth;
        outer.top = borderWidth;
        outer.right = borderWidth;
      };
      mode.main.binding = {
        alt-slash = "layout tiles horizontal vertical";
        alt-comma = "layout accordion horizontal vertical";
        alt-h = "focus left";
        alt-j = "focus down";
        alt-k = "focus up";
        alt-l = "focus right";
        alt-shift-h = "move left";
        alt-shift-j = "move down";
        alt-shift-k = "move up";
        alt-shift-l = "move right";
        alt-minus = "resize smart -50";
        alt-equal = "resize smart +50";
        alt-1 = "workspace 1";
        alt-2 = "workspace 2";
        alt-3 = "workspace 3";
        alt-4 = "workspace 4";
        alt-5 = "workspace 5";
        alt-6 = "workspace 6";
        alt-7 = "workspace 7";
        alt-8 = "workspace 8";
        alt-9 = "workspace 9";
        alt-backtick = "workspace term";
        alt-shift-1 = "move-node-to-workspace 1";
        alt-shift-2 = "move-node-to-workspace 2";
        alt-shift-3 = "move-node-to-workspace 3";
        alt-shift-4 = "move-node-to-workspace 4";
        alt-shift-5 = "move-node-to-workspace 5";
        alt-shift-6 = "move-node-to-workspace 6";
        alt-shift-7 = "move-node-to-workspace 7";
        alt-shift-8 = "move-node-to-workspace 8";
        alt-shift-9 = "move-node-to-workspace 9";
        alt-shift-backtick = "move-node-to-workspace term";
        alt-tab = "workspace-back-and-forth";
        alt-shift-tab = "move-workspace-to-monitor --wrap-around next";
        alt-shift-semicolon = "mode service";
      };
      mode.service.binding = {
        esc = [
          "reload-config"
          "mode main"
        ];
        r = [
          "flatten-workspace-tree"
          "mode main"
        ];
        f = [
          "layout floating tiling"
          "mode main"
        ];
        backspace = [
          "close-all-windows-but-current"
          "mode main"
        ];
        alt-shift-h = [
          "join-with left"
          "mode main"
        ];
        alt-shift-j = [
          "join-with down"
          "mode main"
        ];
        alt-shift-k = [
          "join-with up"
          "mode main"
        ];
        alt-shift-l = [
          "join-with right"
          "mode main"
        ];
        down = "volume down";
        up = "volume up";
        shift-down = [
          "volume set 0"
          "mode main"
        ];
      };
    };
  };
}
