# Music imports

Everyone with a Navidrome account can play Lidarr albums and music imported
by other listeners. A playlist belongs to the account that imports it.
New playlists are private by default. Navidrome administrators can see
private playlists. Listeners can choose to make their own playlists public.

## Sign in

Deploy with `just deploy <host>`. On `tubby`, open **Soulbeet** in the
management dashboard. The existing SSO allowlist controls access to the
website. Declaring a Navidrome user does not grant SSO access. On `faker`,
run `ssh -N -L 8791:127.0.0.1:8791 faker` and open <http://127.0.0.1:8791>.

Sign in to Soulbeet with **your own Navidrome username and password**.
On first login, use the exact capitalization of your Navidrome username
so Soulbeet picks up the prepared import folder. Use your own login for
MCP consent too. Reserve `admin` for automation and administration.

## Manage listeners

Listeners live only in the host's SOPS file, as a JSON map from Navidrome
username to initial password. To add one on Tubby, run `just secrets tubby`
and add a line. Keep the `|` so SOPS encrypts the whole map, names included.

```yaml
navidrome:
  users: |
    {
      "alice": "<Alice's initial password>",
      "bob": "<Bob's initial password>"
    }
```

A new host also passes that secret's path as `my.navidrome.usersFile`, as
`hosts/tubby/default.nix` does.

Run `just secrets-push` and deploy. The `navidrome-soulbeet` setup job runs
at boot and when the users secret changes. It creates missing accounts
as regular users. Existing usernames keep their IDs,
passwords, privileges, playlists and history. The initial password applies
only on creation. A changed username creates a separate account.

To retire a listener on Tubby, follow these steps in order.

1. Remove their entry with `just secrets tubby`. Run `just secrets-push`
   to update the pinned secrets, then `just deploy tubby`. Wait for a
   successful deployment before deleting either account. Otherwise setup
   can recreate the Navidrome user with their initial password.
2. Delete the user in Navidrome.
3. As a Soulbeet admin, delete the user under **Settings → Users & Libraries**
   to revoke their MCP grants. Soulbeet deletes pending Discovery tracks
   but leaves imported music on disk. Keep the import folder for shared playback.

Soulbeet 1.0.1 replaces a listener's access to the default library with
their personal library if the default is their only assignment. Setup
creates each person's library under `/listeners` in advance and grants
everyone access to all of them and the default library. Soulbeet reuses
the matching path and keeps the existing assignments. Other grants stay
intact. No timer changes permissions.

Use names that are valid single directory names without slashes, backslashes,
or `..`. If you add an account directly in Navidrome, run
`sudo systemctl restart navidrome-soulbeet` before its first Soulbeet login.
Run the same command to share an unexpected new import library.

Lidarr albums stay in `Music/Albums`. Soulbeet keeps each listener's Beets
database separate and files new music under `media/music-imports` on the
host. Both services see this directory at `/listeners`, outside the default
library so tracks are indexed once. Keep one-star deletion off. Removing
an imported file affects everyone who plays it.

## Automation account

Nix creates the Navidrome `admin` if missing and checks its privileges and
password before starting Soulbeet. While the seeded password is in use,
Soulbeet limits the admin to password setup and blocks MCP for everyone.
An isolated container changes the password and sets the admin's folder to
`/music`. The Lidarr worker links
the accounts using `soulbeet/admin_password` from SOPS through systemd
`LoadCredential`. It disables Discovery and automatic upgrades for this
account. Use **Tag In-Place** for Lidarr albums. **Tag & Organize** can
move them. Back up `/var/lib/soulbeet` including `secret.key`.

To rotate the linked login, change the password in Navidrome and update
`soulbeet/admin_password` in the same host's SOPS file before redeploying.
Sign in to Soulbeet with the new password. Changing SOPS alone never
resets a live password.

## Add your own files

1. Upload an album folder or single tracks from the workstation. Leave off the
   trailing slash, which would upload the folder's contents without the folder.
   Put single tracks in a new folder first if you plan to fix their tags in
   step 2, which works on one folder.

   ```sh
   just add-music ~/Downloads/"Some Album"
   ```

   The files land in the `tmx` listener's folder and everyone can play them
   once Navidrome picks them up. Stop here if their tags are already good.
   Rerun the command to resume an interrupted upload. Files reported as
   `exists` were skipped, never overwritten. If one is a different track with
   the same name, rename it and upload it again.
2. To fix tags and file names, sign in to Soulbeet as `tmx` and open
   **Settings → My Library → Import music**. Under **Import from another
   folder**, enter the uploaded album, such as `/listeners/tmx/Some Album`,
   and select **Rescan**. Choose **Tag & Organize** and start the import. It
   moves the files into `Artist/Album`, so there is no upload to clean up.
   The default folder covers every upload not imported yet, including ones
   you left alone in step 1.
3. Settle uncertain matches under **Activity → Imports**. For music that
   MusicBrainz doesn't have, such as mixes, keep the current tags.

## Import a playlist

Open **Library → Import Playlist**, paste a public Spotify playlist link,
then **Preview**. Check the selection and track count before importing.
Soulbeet reads up to 100 tracks from Spotify's public preview and can collapse
repeated tracks. It reuses existing songs, searches for missing ones through
slskd and fills the Navidrome playlist as imports finish. Private playlists
and exact copies of long playlists are outside this workflow.

## Review tags in the UI or with an agent

After switching the NixOS workstation and deploying Vela, run each command
from the workstation. Open the link it prints and approve access with the
intended listener account before running the next command.

```sh
soulbeet-connect
ssh root@vela 'runuser -u executor -- /var/lib/executor/.nix-profile/bin/soulbeet-connect'
```

Use these commands for reconnects too. They register separate OAuth clients
for the workstation and Hermes so the same listener can use both. Executor's
default Connect flow uses a shared client that only accepts local callbacks.
Revoke either grant in Soulbeet under **Settings → Account → Connected apps**.
If Soulbeet reports an unknown app, remove its saved OAuth client from
the affected Executor gateway and rerun that gateway's command.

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

On Tubby, open **Management → Soulseek** in Glance. After SSO, sign in
to slskd as `admin` with `slskd/web_password` from SOPS. **Downloads**
shows queued, active, successful and failed transfers. Check Lidarr's
**Activity → History** for album imports and Soulbeet's **Activity → Imports**
for tagging decisions. Hosts without SSO keep the UI on loopback only.

Lidarr and Soulbeet use the local API on port 5030. SOPS renders a separate
environment file with only `slskd/api_key` for the two clients. Lidarr
generates its own API key locally and the setup job reads it directly
from Lidarr's configuration.

By default, slskd shares no downloads or library folders with Soulseek peers.
No incoming peer port is forwarded. Completed downloads have no age-based
cleanup so files waiting for review survive. Check disk usage and discard
unwanted downloads in Soulbeet.

```sh
sudo systemctl restart slskd.service lidarr-music.service soulbeet.service
sudo journalctl -u slskd -u lidarr-music -u soulbeet -u soulbeet-import -n 50
```

Soulbeet seeds the slskd connection once. After rotating the key, update
**Settings → Connections** and both **Soulseek** entries in Lidarr.
Leave Tubifarry's **Inclusive** option off so it ignores unrelated transfers.

## Audio quality

Lidarr applies the **High quality lossy** profile to every root folder
and existing artist during setup. It prefers MP3 320 or V0, AAC 256, 320
or VBR, and Vorbis Q6–Q10. Lidarr 3.1.6 also classifies Opus in Vorbis
tiers, so a recognized 192 kbps Opus file qualifies as Q6. There is no
separate Opus quality in this version. Ordinary FLAC and ALAC are fallbacks.
The profile excludes 24-bit formats and disables automatic upgrades.
Change the lists in `LIDARR_QUALITY` in `music.nix` to adjust the policy.

Soulbeet handles playlist imports separately. It can still select a FLAC
file on the first import. Automatic FLAC upgrades start **Off** for new
listeners and reset to **Off** on each Soulbeet restart. A manual upgrade
is still possible. Neither setup step converts existing audio.

Soulbeet 1.0.1 only exposes quality preferences through each user's login.
Before launching the container, Nix applies the preference to the offline
SQLite database and installs the `nix_listener_quality` trigger for new
accounts. Check the settings schema and application defaults before
upgrading the image. Back up the Soulbeet data directory first.

## Lyrics

Navidrome looks for a lyrics file beside the track, then asks the
[nd-lyrics](https://github.com/J0R6IT0/navidrome-lyrics-plugin) plugin, then
reads embedded tags. The plugin sends track details to lrc.red and LRCLIB
when a client such as Symfonium requests lyrics. Navidrome's own web UI
does not show them.

The `navidrome-lyrics` setup job configures and enables the plugin whenever
Navidrome starts, including after a plugin update. It saves the plugin's own
default settings, allows all users and libraries, and leaves write access
off. The next start replaces changes made in **Plugins → Lyrics**.

## Lidarr tagging

The setup job adds missing **Soulseek** indexer and download client entries
and a **Soulbeet** Connect script. It enables **Rename Tracks** and disables
**Write Audio Tags**. A fresh library uses `Music/Albums` and the first
metadata profile. Existing root paths and naming templates stay in place.
Use one directory per album under `Music/Albums` for the tagging worker.

The worker runs a minute after boot and then an hour after each run ends.
It submits at most one artist from `/var/lib/soulbeet-queue` per run.
To process the next artist sooner, run `sudo systemctl start soulbeet-import`.
Scanning the parent lets Beets group the album correctly.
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
