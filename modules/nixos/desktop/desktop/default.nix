{ config, pkgs, ... }:

{
  services.displayManager = {
    sddm.enable = true;
    defaultSession = "none+awesome";
  };
  services.xserver = {
    enable = true;
    windowManager.awesome = {
      enable = true;
      luaModules = with pkgs.luaPackages; [
        luarocks
        luadbi-mysql
      ];
    };
    xkb = {
      layout = "us,es";
      variant = "";
    };
  };

  # Palm brushes while typing otherwise register as taps.
  services.libinput.touchpad.disableWhileTyping = true;
  # Drag lock keeps the button held after a tap-drag until the next tap.
  services.libinput.touchpad.tappingDragLock = false;
  services.libinput.touchpad.additionalOptions = ''
    Option "ScrollPixelDistance" "10"
  '';

  services.picom.enable = true;
  services.autorandr.enable = true;
  services.gnome.gnome-keyring.enable = true;
  security.pam.services.sddm.enableGnomeKeyring = true;
  programs.dconf.enable = true;

  programs.appimage = {
    enable = true;
    binfmt = true;
  };

  programs.thunar.enable = true;
  programs.thunar.plugins = [ pkgs.xfce.thunar-archive-plugin ];
  # thunar.service ships without [Install]; start the daemon at login so launches reuse it.
  # Order it after the target: otherwise the target waits on Thunar, Thunar waits on
  # xdg-desktop-portal-gtk, which waits on the target, until a 25s D-Bus timeout.
  systemd.user.services.thunar = {
    wantedBy = [ "graphical-session.target" ];
    after = [ "graphical-session.target" ];
  };
  programs.xfconf.enable = true;
  # udiskie automounts; without thunar-volman installed this only logs errors on device add
  home-manager.users.${config.my.username}.xfconf.settings.thunar.misc-volume-management = false;

  console = {
    packages = [ pkgs.terminus_font ];
    font = "${pkgs.terminus_font}/share/consolefonts/ter-i22b.psf.gz";
    useXkbConfig = true;
  };

  fonts = {
    packages = with pkgs; [
      noto-fonts
      noto-fonts-cjk-sans
      noto-fonts-color-emoji
      font-awesome
      source-han-sans
      source-han-sans
      source-han-serif
      nerd-fonts.meslo-lg
    ];
    fontconfig = {
      enable = true;
      defaultFonts = {
        monospace = [ "Meslo LG M regular Nerd Font Complete Mono" ];
        serif = [
          "noto Serif"
          "Source Han Serif"
        ];
        sansSerif = [
          "Noto Sans"
          "Source Han Sans"
        ];
      };
    };
  };

  environment.systemPackages = with pkgs; [
    awesome
    adwaita-icon-theme
    brightnessctl
  ];
}
