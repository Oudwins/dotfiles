// The Lidarr hook leaves one event per album for the Soulbeet import worker.
package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"time"
)

type event struct {
	Artist, Release string
	Added, Deleted  []string
}

// Keep host paths out of Soulbeet. An upgrade can reuse an already indexed path.
func (e event) paths(root string) (artist, replaced string, err error) {
	rel, err := filepath.Rel(root, e.Artist)
	if err != nil || !strings.HasPrefix(rel, "Albums/") || len(e.Added) == 0 {
		return "", "", fmt.Errorf("expected a Lidarr album under %s/Albums", root)
	}
	for _, path := range e.Added {
		if !strings.HasPrefix(filepath.Clean(path), filepath.Clean(e.Artist)+"/") {
			return "", "", fmt.Errorf("track outside artist directory: %s", path)
		}
		if slices.Contains(e.Deleted, path) {
			replaced, _ = filepath.Rel(root, path)
		}
	}
	return "/music/" + rel, replaced, nil
}

type api struct {
	base   string
	header http.Header
}

var client = http.Client{
	Timeout:       2 * time.Minute,
	CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
}

func (a *api) call(path string, input, output any) error {
	method := http.MethodGet
	if input != nil {
		method = http.MethodPost
	}
	return a.request(method, path, input, output)
}

func (a *api) request(method, path string, input, output any) error {
	return a.requestContext(context.Background(), method, path, input, output)
}

func (a *api) requestContext(ctx context.Context, method, path string, input, output any) error {
	var body bytes.Buffer
	if input != nil {
		if err := json.NewEncoder(&body).Encode(input); err != nil {
			return err
		}
	}
	req, err := http.NewRequestWithContext(ctx, method, a.base+path, &body)
	if err != nil {
		return err
	}
	req.Header = a.header.Clone()
	req.Header.Set("Content-Type", "application/json")
	resp, err := client.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	if resp.StatusCode/100 != 2 {
		return fmt.Errorf("%s: %s", path, resp.Status)
	}
	// PUBLIC_URL uses Secure cookies. This client only contacts the fixed loopback endpoint.
	for _, c := range resp.Cookies() {
		if c.Name == "auth_token" {
			a.header.Set("Cookie", c.Name+"="+c.Value)
		}
	}
	if output == nil {
		return nil
	}
	return json.NewDecoder(resp.Body).Decode(output)
}

type login struct {
	Username string `json:"username"`
	Password string `json:"password"`
}

func adminLogin(input io.Reader) (login, error) {
	raw, err := io.ReadAll(input)
	if err != nil {
		return login{}, err
	}
	password := strings.TrimRight(string(raw), "\r\n")
	if password == "" || password == "admin" {
		return login{}, errors.New("invalid Soulbeet admin password")
	}
	return login{"admin", password}, nil
}

func loadAdmin() (login, error) {
	password, err := os.Open(filepath.Join(os.Getenv("CREDENTIALS_DIRECTORY"), "admin-password"))
	if err != nil {
		return login{}, err
	}
	defer password.Close()
	return adminLogin(password)
}

func (s *api) setup(login login) error {
	var account struct {
		Status string `json:"navidrome_status"`
		Change bool   `json:"password_change_required"`
	}
	if err := s.call("/api/auth/login", login, &account); err != nil {
		return err
	}
	if account.Change || account.Status != "Connected" {
		return errors.New("Soulbeet admin is not linked to Navidrome, check the SOPS password")
	}
	var folder struct{ Path string }
	if err := s.call("/api/folder", nil, &folder); err != nil {
		return err
	}
	if folder.Path != "/music" {
		return errors.New("set the Soulbeet personal library to /music before enabling imports")
	}
	var settings struct {
		Discovery bool   `json:"discovery_enabled"`
		Upgrades  string `json:"archival_upgrade_mode"`
	}
	if err := s.call("/api/settings", nil, &settings); err != nil {
		return err
	}
	if settings.Discovery || settings.Upgrades != "off" {
		return s.call("/api/settings", map[string]any{"update": map[string]any{"discovery_enabled": false, "archival_upgrade_mode": "off"}}, nil)
	}
	return nil
}

var needsReview = errors.New("review the upgrade in Soulbeet's Fix Metadata dialog")

type song struct {
	Path, ID, AlbumID string
	LibraryID         int
	Missing           bool
}

// Navidrome can group a playlist copy with an album, or split an album when
// replacement tags differ. Only rematch an exact set of Lidarr files.
func (e event) matches(root string, songs []song) bool {
	if len(songs) != len(e.Added) {
		return false
	}
	for _, track := range songs {
		if track.Missing || track.LibraryID != 1 || !slices.Contains(e.Added, filepath.Join(root, track.Path)) {
			return false
		}
	}
	return true
}

func navidromeSession(endpoint string, login login) (*api, error) {
	nd := api{os.Getenv("NAVIDROME_URL"), http.Header{}}
	var session struct {
		Token   string
		IsAdmin bool
	}
	if err := nd.call(endpoint, login, &session); err != nil {
		return nil, err
	}
	if !session.IsAdmin || session.Token == "" {
		return nil, errors.New("expected a Navidrome administrator session")
	}
	nd.header.Set("X-ND-Authorization", "Bearer "+session.Token)
	return &nd, nil
}

// In-place imports skip paths already in Beets. Look up a replacement by its
// exact Navidrome path, then ask Soulbeet to rematch that album without moving it.
func (s *api) rematch(login login, path string, e event) error {
	nd, err := navidromeSession("/auth/login", login)
	if err != nil {
		return err
	}
	var songs []song
	if err := nd.call("/api/song?path="+url.QueryEscape(path), nil, &songs); err != nil {
		return err
	}
	for _, track := range songs {
		if track.Path != path || track.AlbumID == "" || track.LibraryID != 1 || track.Missing {
			continue
		}
		var album []song
		if err := nd.call("/api/song?_end=1000&album_id="+url.QueryEscape(track.AlbumID), nil, &album); err != nil {
			return err
		}
		if !e.matches(os.Getenv("MUSIC_ROOT"), album) {
			return needsReview
		}
		mode := map[string]any{"kind": "rematch", "album_mode": true}
		if e.Release != "" {
			mode["candidate"] = map[string]string{"data_source": "MusicBrainz", "id": e.Release}
		}
		request := map[string]any{
			"song_id": track.ID, "album_id": track.AlbumID,
			"mode": mode, "relocate": false,
		}
		var result struct{ Entries []struct{ Status string } }
		if err := s.call("/api/library-care/retag", map[string]any{"req": request}, &result); err != nil {
			return err
		}
		if len(result.Entries) == 0 {
			return errors.New("empty rematch response")
		}
		for _, entry := range result.Entries {
			if !strings.HasPrefix(entry.Status, "retagged") {
				return needsReview
			}
		}
		return nil
	}
	return fmt.Errorf("waiting for Navidrome to index %s", path)
}

func run() error {
	files, _ := filepath.Glob("event.*.json")
	_, setupErr := os.Stat("configured")
	if len(files) == 0 && setupErr == nil {
		return nil
	}
	login, err := loadAdmin()
	if err != nil {
		return err
	}
	s := api{os.Getenv("SOULBEET_URL"), http.Header{}}
	if setupErr != nil {
		// On deployment the boot timer can fire while Docker is starting.
		if err := s.waitReady("/api/auth/options"); err != nil {
			return err
		}
	}
	if err := s.setup(login); err != nil {
		return err
	}
	if setupErr != nil {
		if err := os.WriteFile("configured", nil, 0600); err != nil {
			return err
		}
	}
	if len(files) == 0 {
		return nil
	}
	var active struct {
		Batch string `json:"library_batch_id"`
	}
	if err := s.call("/api/library-import/active", nil, &active); err != nil {
		return err
	}
	if active.Batch != "" {
		return nil
	}
	// A scan covers the whole artist. Coalesce queued albums from this snapshot
	// so a second event doesn't immediately resubmit an album awaiting review.
	var artist string
	var pending []string
	for _, file := range files {
		data, err := os.ReadFile(file)
		if err != nil {
			return err
		}
		var e event
		var source, replaced string
		if err = json.Unmarshal(data, &e); err == nil {
			source, replaced, err = e.paths(os.Getenv("MUSIC_ROOT"))
		}
		if err != nil {
			log.Printf("%s: %v", file, err)
			if err := os.Rename(file, file+".review"); err != nil {
				return err
			}
			continue
		}
		if artist != "" && artist != source {
			continue
		}
		if _, err := os.Stat(e.Artist); err != nil {
			log.Printf("%s: %v", file, err)
			continue
		}
		if replaced != "" {
			if err := s.rematch(login, replaced, e); err != nil {
				log.Printf("%s (%s): %v", file, replaced, err)
				if errors.Is(err, needsReview) {
					if err := os.Rename(file, file+".review"); err != nil {
						return err
					}
				}
				continue
			}
		}
		artist = source
		pending = append(pending, file)
	}
	if len(pending) == 0 {
		return nil
	}
	var scan struct {
		Total int `json:"total_files"`
	}
	if err := s.call("/api/library-import/scan", map[string]string{"source_path": artist}, &scan); err != nil {
		return err
	}
	if scan.Total > 0 {
		var batch struct{ ID string }
		if err := s.call("/api/library-import/start", map[string]string{"source_path": artist, "mode": "tag_in_place"}, &batch); err != nil {
			return err
		}
		if batch.ID == "" {
			return errors.New("Soulbeet did not acknowledge the import")
		}
		log.Printf("Soulbeet batch %s for %s", batch.ID, artist)
	}
	for _, file := range pending {
		if err := os.Remove(file); err != nil {
			return err
		}
	}
	return nil
}

func (s *api) waitReady(path string) error {
	for attempt := 0; ; attempt++ {
		err := s.call(path, nil, nil)
		if err == nil {
			return nil
		}
		if attempt == 59 {
			return err
		}
		time.Sleep(time.Second)
	}
}

// The isolated first start has no Navidrome login or other backend credentials.
// OAuth discovery is blocked while the seeded account still needs a password.
func (s *api) initAdmin(input io.Reader) error {
	const discovery = "/.well-known/oauth-authorization-server"
	if err := s.waitReady("/api/auth/options"); err != nil {
		return err
	}
	admin, err := adminLogin(input)
	if err != nil {
		return err
	}
	if s.call(discovery, nil, nil) != nil {
		var account struct {
			Change bool `json:"password_change_required"`
		}
		const seed = "admin"
		if err := s.call("/api/auth/login", login{seed, seed}, &account); err != nil {
			return err
		}
		if !account.Change {
			return errors.New("Soulbeet did not request a first-run password change")
		}
		change := map[string]string{"current_password": seed, "password": admin.Password}
		if err := s.call("/api/users/password", change, nil); err != nil {
			return err
		}
	} else if err := s.call("/api/auth/login", admin, nil); err != nil {
		// Recover an interrupted setup without resetting an existing password.
		return err
	}
	// Set the library before the first linked login can sync /music/admin.
	if err := s.call("/api/folders", map[string]string{"name": "Music", "path": "/music"}, nil); err != nil {
		return err
	}
	// Soulbeet uses the first approved root in lexical order for new listeners.
	if err := s.call("/api/folders/roots", map[string]string{"path": listenerRoot}, nil); err != nil {
		return err
	}
	return s.call(discovery, nil, nil)
}

func main() {
	var err error
	switch {
	case len(os.Args) == 1:
		err = run()
	case len(os.Args) == 2 && os.Args[1] == "lidarr":
		err = provisionLidarr()
	case len(os.Args) == 2 && os.Args[1] == "navidrome":
		err = provisionNavidrome()
	case len(os.Args) == 2 && os.Args[1] == "lyrics":
		err = provisionLyrics()
	case len(os.Args) == 3 && os.Args[1] == "init-admin":
		s := api{os.Args[2], http.Header{}}
		err = s.initAdmin(os.Stdin)
	default:
		log.Fatal("usage: soulbeet-tag [lidarr | navidrome | lyrics | init-admin URL]")
	}
	if err != nil {
		log.Fatal(err)
	}
}
