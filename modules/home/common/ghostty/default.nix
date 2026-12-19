{ lib, pkgs, ... }:

{
  home.file.".config/ghostty/config.ghostty".text = ''
    # disable topbar. So it behaves like alacritty
    gtk-titlebar = false
    gtk-tabs-location = hidden
    confirm-close-surface = false


    # Window settings
    window-padding-x = 0
    window-padding-y = 0

    # Terminal settings
    term = xterm-256color

    # Copy selections to both the system clipboard and primary selection.
    copy-on-select = clipboard


    # Color scheme from omarchy theme
    background = 1a1b26
    foreground = a9b1d6

    # Normal colors
    palette = 0=#32344a
    palette = 1=#f7768e
    palette = 2=#9ece6a
    palette = 3=#e0af68
    palette = 4=#7aa2f7
    palette = 5=#ad8ee6
    palette = 6=#449dab
    palette = 7=#787c99

    # Bright colors
    palette = 8=#444b6a
    palette = 9=#ff7a93
    palette = 10=#b9f27c
    palette = 11=#ff9e64
    palette = 12=#7da6ff
    palette = 13=#bb9af7
    palette = 14=#0db9d7
    palette = 15=#acb0d0

    # Selection color
    selection-background = 7aa2f7
  ''
  + lib.optionalString pkgs.stdenv.hostPlatform.isDarwin ''
    # Mirror alacritty: Option acts as Alt, Command+key sends Meta+key for tmux
    macos-option-as-alt = true
    # tmux window switching. Bind the physical keys: Ghostty's default
    # cmd+digit_N=goto_tab:N bindings outrank plain cmd+N ones.
    keybind = cmd+digit_1=esc:1
    keybind = cmd+digit_2=esc:2
    keybind = cmd+digit_3=esc:3
    keybind = cmd+digit_4=esc:4
    keybind = cmd+digit_5=esc:5
    keybind = cmd+digit_6=esc:6
    keybind = cmd+digit_7=esc:7
    keybind = cmd+digit_8=esc:8
    keybind = cmd+h=esc:h
    keybind = cmd+j=esc:j
    keybind = cmd+l=esc:l
    # sessionizer
    keybind = cmd+k=esc:k
    # droner: launch with or without the current project. New window moves to
    # cmd+alt+n, full screen stays on cmd+ctrl+f, splits on cmd+alt+arrows.
    keybind = cmd+n=esc:n
    keybind = cmd+shift+n=esc:N
    keybind = cmd+alt+n=new_window
    # droner send and next. tmux folds ESC[27;9;13~ into Alt+Enter, so send
    # Ctrl+Alt+Shift+Enter, which it keeps distinct.
    keybind = cmd+enter=csi:13;8u
    # adjacent droner thread. Alt+[ in CSI-u: a bare ESC [ starts a CSI sequence.
    keybind = cmd+[=csi:91;3u
    keybind = cmd+]=csi:93;3u
  '';
}
