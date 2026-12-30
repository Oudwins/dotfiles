# Music imports

On `tubby` and `faker`, Navidrome scans both parts of the music library.

- Lidarr manages albums in `Music/Albums` on new installations. Tubifarry
  connects Lidarr to Soulseek through slskd. Beets tags albums in place.
- [MusicGrabber](https://gitlab.com/g33kphr33k/MusicGrabber) handles manual
  singles and playlists in `Music/Imports`. It applies its own tags and keeps
  the source audio format by default. It can read Lidarr albums and completed
  slskd downloads, and only has write access to `Imports` within the library.

## Import a playlist

Deploy with `just deploy <host>`. On `tubby`, open **MusicGrabber** in the
management dashboard with SSO access to `musicgrabber`. On `faker`, run
`ssh -N -L 8791:127.0.0.1:8791 faker` and open <http://127.0.0.1:8791>.
Keep the service on loopback. Its default single-user mode has no login.

1. For duplicate checks across the library, enter your
   Navidrome credentials under **Settings → Connections → Navidrome** and
   select **Test Connection**. In Navidrome's **Players**, enable **Report
   Real Path** for MusicGrabber and test again. This lets M3U entries point
   to existing files. Immediate rescans require a Navidrome admin account.
   Scheduled scans work with a regular account or without this connection.
2. In **Bulk Import**, paste a public Spotify playlist link and review the
   tracks. Spotify supplies the list. MusicGrabber searches the enabled
   sources for missing tracks.
3. Choose to create an M3U, give it a name and enable **Save files to
   Playlists folder** to use `Music/Imports/Playlists`. Start the import
   and check the queue for any unmatched tracks. Use **Watched Playlists**
   only if you want repeated imports.

MusicGrabber reads Lidarr's API key at startup. Restart `musicgrabber.service`
after changing that key. Its web sources use the host's network connection.
Only the Soulseek traffic goes through Gluetun.

## Enable Soulseek on one host

Supply a root-only environment file. For SOPS, add the multiline value
`slskd/env_file` to the host's encrypted YAML in nix-secrets and declare
`sops.secrets."slskd/env_file" = { };` in that host's Nix configuration.
Alternatively, put the file at `/etc/slskd.env` on the server with mode
`0600`. Use unquoted values, one per line. Generate credentials without
backslashes or surrounding whitespace so Docker and systemd read them alike.

```dotenv
SLSKD_SLSK_USERNAME=<Soulseek username>
SLSKD_SLSK_PASSWORD=<Soulseek password>
SLSKD_USERNAME=<slskd web username>
SLSKD_PASSWORD=<slskd web password>
SLSKD_API_KEY=<random API key, e.g. 32 random bytes encoded as hex>
```

Without the file, slskd stays off. MusicGrabber's other sources and Beets
still work. Use separate Soulseek accounts if both hosts run concurrently.
slskd exposes its web API on loopback port 5030. No library directories
are shared with peers and no incoming peer port is forwarded.

Systemd cleans up files in `media/soulseek/complete` after 14 days of
inactivity, including files that failed to import. Retry failed imports
within that window. This rule leaves incomplete downloads and the music
library alone.

MusicGrabber uses the slskd web login. Tubifarry uses the slskd API key.
If you add the file after deployment or rotate credentials, run these
commands on the server.

```sh
sudo systemctl restart slskd.service lidarr-music.service musicgrabber.service
sudo journalctl -u slskd -u lidarr-music -u musicgrabber -n 50
```

The setup job adds missing entries named **Soulseek** under both Indexers
and Download Clients and **Beets** under Connect. It preserves existing
entries. If the API key changes, also update both Soulseek entries in Lidarr.
Test both connections in Lidarr settings.

A fresh Lidarr uses its first quality and metadata profiles and enables
**Rename Tracks** so each release gets its own folder. For existing libraries,
check that the naming templates put albums in separate folders. Tracks directly
under the artist folder are tagged as singles to avoid changing other albums.
Keep `Music/Imports` outside Lidarr's roots and leave Lidarr's
**Write Audio Tags** disabled. Each Lidarr service start restores the version
of Tubifarry pinned in Nix.

## Review tagging

Beets looks up a Lidarr album by its MusicBrainz release ID when available.
Uncertain matches retain their original tags. Lidarr imports with hard links
are skipped to protect seeded files. Review skipped paths in
`/var/lib/lidarr/.config/Lidarr/beets-review.log`. Picard is useful for
manually resolving those exceptions.
