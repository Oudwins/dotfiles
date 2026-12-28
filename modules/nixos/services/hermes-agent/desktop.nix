# Bot Screen: an Xfce desktop inside Hermes's container that its browser and
# computer_use act on, and the Webapp, on loopback, to watch it and take over
# for logins, 2FA or CAPTCHAs (Bots → Screen). Sign-in is username/password:
# set HERMES_DASHBOARD_BASIC_AUTH_{USERNAME,PASSWORD,SECRET} in the hermes-env
# secret. Without them the gateway keeps the Webapp off and runs as before.
# The screen viewer needs HTTPS: whatever serves the Webapp adds it and sets
# settings.webapp.public_url (screen.nix does both with nginx).
{
  services.hermes-agent = {
    # Hermes's sandbox image: Debian with TigerVNC, Xfce and cua-driver. Tag
    # `desktop`; bump the digest to update. The browser stays Nix's Chromium
    # (browser.executable_path), which also draws on the screen.
    container.image = "docker.io/nousresearch/hermes-sandbox@sha256:71355676daf1efc82dfa6b6afe819aec40b5363b97351112c9d0fc3f25fafe4d";
    # The image's XDG_RUNTIME_DIR belongs to its own user, not hermes, so the
    # screen can't start; empty, Hermes falls back to ~/.cache. Hermes only
    # finds a cua-driver it installed itself unless told where one is.
    container.extraOptions = [
      "--env=XDG_RUNTIME_DIR="
      "--env=HERMES_CUA_DRIVER_CMD=/usr/local/bin/cua-driver"
    ];
    settings = {
      # Bring the screen up on the first browser or computer_use call, and
      # open the browser on it so it can be watched and taken over.
      bot_desktop.auto_start = true;
      browser.headed = true;
      webapp = {
        enabled = true;
        host = "127.0.0.1";
        port = 9120;
      };
    };
  };
}
