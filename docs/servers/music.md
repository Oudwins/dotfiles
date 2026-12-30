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
   The first start sets this password in an isolated container before the
   web service starts. A failed setup blocks startup. Restarts and changes
   to this secret leave an existing password alone. SSO protects the
   website and Soulbeet manages its own sessions and MCP consent.
3. In **Settings → My Library**, set the personal folder to `/music`
   before linking Navidrome. This is the existing library root. Keeping it
   as one folder avoids creating overlapping libraries. Choose **Tag In-Place**
   for existing Lidarr albums. **Tag & Organize** can move them.
4. Under **Settings → Account**, connect the Navidrome account with the
   same username. Once linked, use the Navidrome password to sign in.
   Use a Navidrome admin for immediate scans. Keep Discovery,
   automatic FLAC upgrades and one-star deletion off. Under **Connections**,
   use Soulseek as the only download source.
5. For automatic Lidarr tagging, supply the linked account's login as
   `soulbeet/login` in the host's encrypted SOPS YAML and declare
   `sops.secrets."soulbeet/login" = { };` in its Nix configuration.
   Alternatively use a root-only `/etc/soulbeet.json` with mode `0600`.
   Both expect the same JSON object.

   ```json
   {"username":"admin","password":"<linked Navidrome password>"}
   ```

   Run `sudo systemctl start soulbeet-import.service` after adding the
   credential. Systemd passes it to the worker through `LoadCredential`.
   Without it, Lidarr events wait on disk and manual imports remain available.
   The worker disables Discovery and automatic upgrades on setup and when
   processing imports. Back up `/var/lib/soulbeet` including `secret.key`.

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

## Enable Soulseek on one host

Supply `slskd/env_file` in the host's encrypted SOPS YAML and declare
`sops.secrets."slskd/env_file" = { };` or install a root-only
`/etc/slskd.env` with mode `0600`. Use unquoted values without backslashes
or surrounding whitespace so Docker and systemd read them alike.

```dotenv
SLSKD_SLSK_USERNAME=<Soulseek username>
SLSKD_SLSK_PASSWORD=<Soulseek password>
SLSKD_USERNAME=<slskd web username>
SLSKD_PASSWORD=<slskd web password>
SLSKD_API_KEY=<random API key, e.g. 32 random bytes encoded as hex>
```

Without this file slskd stays off. Use separate Soulseek accounts if both
hosts run concurrently. The slskd API listens on loopback port 5030.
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
