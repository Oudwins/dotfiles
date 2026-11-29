{ lib, ... }:
{
  # Show Spotlight search (symbolic hotkey 64) on alt+space: char 32, keycode
  # 49, option modifier 524288. -dict-add keeps the other symbolic hotkeys;
  # writing the whole AppleSymbolicHotKeys dict would replace them.
  home.activation.spotlightHotkey = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
    run /usr/bin/defaults write com.apple.symbolichotkeys AppleSymbolicHotKeys -dict-add 64 \
      '<dict><key>enabled</key><true/><key>value</key><dict><key>parameters</key><array><integer>32</integer><integer>49</integer><integer>524288</integer></array><key>type</key><string>standard</string></dict></dict>'
    run /System/Library/PrivateFrameworks/SystemAdministration.framework/Resources/activateSettings -u
  '';
}
