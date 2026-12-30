# Music imports

On `tubby` and `faker`, Lidarr manages albums in `Music/Albums`. Soulbeet
uses its bundled Beets to tag those albums in place and files manual downloads
under `Music/Imports`. Navidrome serves both from one library. Tubifarry and
Soulbeet share the same slskd instance through Gluetun.

## Set up one listener

1. Deploy with `just deploy <host>`. On `tubby`, open **Soulbeet** in the
   management dashboard with SSO access to `soulbeet`. On `faker`, run
   `ssh -N -L 8791:127.0.0.1:8791 faker` and open <http://127.0.0.1:8791>.
2. Sign in as `admin` with the host's `soulbeet/admin_password` from SOPS.
   This dedicated Navidrome account owns the imported playlists. Other
   listeners can play the music and see playlists you make public.
   SSO protects the website where enabled. Soulbeet manages its sessions
   and MCP consent.

Nix creates the Navidrome admin if missing. It verifies an existing
`admin` and stops Soulbeet startup if the password or privileges don't
match. It leaves all existing Navidrome accounts unchanged. On first
start an isolated Soulbeet container sets the same password and selects
`/music` before connecting to Navidrome. The import timer signs in and
links the accounts automatically within a minute. It also disables
Discovery and automatic upgrades. Systemd delivers the password through
`LoadCredential` to each job. No separate login file is needed.

Keep the personal library at `/music` to avoid overlapping libraries.
Use **Tag In-Place** for Lidarr albums. **Tag & Organize** can move them.
Keep one-star deletion off and use Soulseek as the only download source.
Back up `/var/lib/soulbeet` including `secret.key`.

To rotate the linked login, change the password in Navidrome and update
`soulbeet/admin_password` in the same host's SOPS file before redeploying.
Sign in to Soulbeet with the new password. Changing SOPS alone never
resets a live password.

## Import a playlist

Open **Library → Import Playlist**, paste a public Spotify playlist link,
then **Preview**. Check the selection and track count before importing.
Soulbeet reads up to 100 tracks from Spotify's public preview and can collapse
repeated tracks. It reuses existing songs, searches for missing ones through
slskd and fills the Navidrome playlist as imports finish. Private playlists
and exact copies of long playlists are outside this workflow.

## Review tags in the UI or with an agent

- Open **Activity → Imports**. **Needs a source** asks which file to use.
  Under **Needs a match**, select **Choose match** to compare editions,
  paste a MusicBrainz ID or edit tags. Check **Failed** for lookup errors.
- Connect an OAuth-capable MCP client to the Soulbeet origin followed by
  `/mcp`. On the SSH tunnel use `http://127.0.0.1:8791/mcp`. Check
  **Settings → System** for security warnings if authorization fails.
- Use `get_library_import` and `resolve_library_import_item` for Lidarr
  imports. For download jobs use `get_batch`, `get_import_choices` and
  `resolve_import`. Preview changes to indexed music with `retag_tracks`
  and `dry_run: true`. Keep `relocate: false` for Lidarr albums.
- Writing tags requires **Settings → Account → Connected apps → Allow
  managing library files**. This also permits moves and deletions. Limit
  the tools exposed to the agent in your MCP client.

## Soulseek and slskd credentials

Each host has its own generated `soulseek/username` and
`soulseek/password` in SOPS. On deployment slskd attempts to sign in
through Gluetun, registering the name on first use. To use an existing
account, replace these values before deployment. Use single-line values
without quotes and a different account on each concurrent host.

The slskd web login is `admin` with `slskd/web_password`. Its API listens
on loopback port 5030. SOPS renders a separate environment file with only
`slskd/api_key` for the two clients. Lidarr generates its own API key
locally and the setup job reads it directly from Lidarr's configuration.

No library directories are shared with peers and no incoming peer port
is forwarded. Completed downloads have no age-based cleanup so files waiting
for review survive. Check disk usage and discard unwanted downloads in Soulbeet.

```sh
sudo systemctl restart slskd.service lidarr-music.service soulbeet.service
sudo journalctl -u slskd -u lidarr-music -u soulbeet -u soulbeet-import -n 50
```

Soulbeet seeds the slskd connection once. After rotating the key, update
**Settings → Connections** and both **Soulseek** entries in Lidarr.
Leave Tubifarry's **Inclusive** option off so it ignores unrelated transfers.

## Lidarr tagging

The setup job adds missing **Soulseek** indexer and download client entries
and a **Soulbeet** Connect script. A fresh library uses the first quality and
metadata profiles and enables **Rename Tracks**. Keep the root at
`Music/Albums`, use one directory per album and disable **Write Audio Tags**.
Existing roots and naming settings are preserved.

Every minute the worker checks `/var/lib/soulbeet-queue` and submits one
artist at a time. Scanning the parent lets Beets group the album correctly.
A busy or unavailable service leaves the event queued. After a Soulbeet
restart, resume any paused batch under **Activity → Imports**.

If Lidarr replaces a file at the same path, a normal scan skips it. The
worker asks Soulbeet to rematch the indexed album using Lidarr's release
ID when available. This requires the default Navidrome library and an exact
match between its album files and the files Lidarr just imported. A partial
upgrade, a split album or a failed match leaves a `.review` event and
logs the track in `journalctl -u soulbeet-import`. Open **Fix Metadata**
on the existing album or use `retag_tracks` through MCP. These updates
are separate from the new-import queue.
