{ pkgs, ... }:

{
  nixpkgs.config.allowUnfree = true;

  nix.enable = true;
  nix.settings.experimental-features = "nix-command flakes";

  programs.zsh.enable = true;

  fonts.packages = with pkgs; [ nerd-fonts.jetbrains-mono ];

  system.defaults = {
    dock = {
      autohide = true;
      mru-spaces = false;
      autohide-time-modifier = 0.0;
      expose-animation-duration = 0.0;
      launchanim = false;
      persistent-apps = [
        # {
        #   app = "${pkgs.alacritty}/Applications/Alacritty.app";
        # }
        { app = "/Applications/Google Chrome.app"; }
        { app = "${pkgs.firefox}/Applications/Firefox.app"; }
        { app = "/Applications/Telegram.app"; }
      ];
    };
    NSGlobalDomain = {
      ApplePressAndHoldEnabled = false;
      KeyRepeat = 2;
      "com.apple.swipescrolldirection" = false;
      NSAutomaticCapitalizationEnabled = false;
      NSAutomaticDashSubstitutionEnabled = false;
      NSAutomaticInlinePredictionEnabled = true;
      NSAutomaticPeriodSubstitutionEnabled = false;
      NSAutomaticQuoteSubstitutionEnabled = false;
      NSAutomaticSpellingCorrectionEnabled = false;
      NSAutomaticWindowAnimationsEnabled = false;
      NSScrollAnimationEnabled = false;
      NSUseAnimatedFocusRing = false;
      NSWindowResizeTime = 0.0;
      AppleICUForce24HourTime = true;
      AppleInterfaceStyle = "Dark";
    };
    # Turns off "Displays have separate Spaces"; AeroSpace's guide recommends it
    # for stability and performance. Takes effect after logging out.
    spaces.spans-displays = true;
    loginwindow.LoginwindowText = "tmx";
    loginwindow.GuestEnabled = false;
    screencapture.location = "~/Pictures/screenshots";
    screensaver.askForPasswordDelay = 10;
    finder = {
      _FXShowPosixPathInTitle = true;
      AppleShowAllExtensions = true;
      FXPreferredViewStyle = "clmv";
      AppleShowAllFiles = true;
      FXDefaultSearchScope = "SCcf";
      NewWindowTarget = "Home";
      ShowPathbar = true;
    };
  };
}
