package main

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestImportQueue(t *testing.T) {
	dir := t.TempDir()
	t.Chdir(dir)
	t.Setenv("CREDENTIALS_DIRECTORY", dir)
	t.Setenv("MUSIC_ROOT", dir)
	artist := filepath.Join(dir, "Albums", "Fixture Quartet")
	if err := os.MkdirAll(artist, 0700); err != nil {
		t.Fatal(err)
	}
	track := filepath.Join(artist, "Session", "01.flac")
	write := func(name string, v any) {
		data, err := json.Marshal(v)
		if err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(name, data, 0600); err != nil {
			t.Fatal(err)
		}
	}
	if err := os.WriteFile("admin-password", []byte("fixture\n"), 0600); err != nil {
		t.Fatal(err)
	}
	write("event.0.json", event{Artist: dir, Added: []string{track}})
	for _, name := range []string{"event.1.json", "event.2.json"} {
		write(name, event{Artist: artist, Added: []string{track}})
	}
	active := true
	failed := true
	starts := 0
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/api/auth/login" && r.URL.Path != "/api/auth/options" && r.Header.Get("Cookie") != "auth_token=session" {
			t.Error("missing session")
		}
		switch r.URL.Path {
		case "/api/auth/options":
		case "/api/auth/login":
			var body login
			if err := json.NewDecoder(r.Body).Decode(&body); err != nil || body != (login{"admin", "fixture"}) {
				t.Error("unexpected linked login")
			}
			http.SetCookie(w, &http.Cookie{Name: "auth_token", Value: "session", Secure: true})
			w.Write([]byte(`{"navidrome_status":"Connected"}`))
		case "/api/folder":
			w.Write([]byte(`{"path":"/music"}`))
		case "/api/settings":
			w.Write([]byte(`{"archival_upgrade_mode":"off","discovery_enabled":false}`))
		case "/api/library-import/active":
			if active {
				w.Write([]byte(`{"library_batch_id":"busy"}`))
			} else {
				w.Write([]byte("{}"))
			}
		case "/api/library-import/scan":
			w.Write([]byte(`{"total_files":2}`))
		case "/api/library-import/start":
			var payload map[string]string
			if err := json.NewDecoder(r.Body).Decode(&payload); err != nil || payload["mode"] != "tag_in_place" || payload["source_path"] != "/music/Albums/Fixture Quartet" {
				t.Errorf("unexpected import %v: %v", payload, err)
			}
			if failed {
				w.WriteHeader(503)
				return
			}
			starts++
			w.Write([]byte(`{"id":"batch"}`))
		default:
			t.Errorf("unexpected request %s", r.URL.Path)
		}
	}))
	defer server.Close()
	t.Setenv("SOULBEET_URL", server.URL)
	check := func(want int, wantErr bool) {
		t.Helper()
		err := run()
		files, _ := filepath.Glob("event.*.json")
		if len(files) != want || (err != nil) != wantErr {
			t.Fatalf("queued %v, error %v", files, err)
		}
	}
	check(3, false)
	active = false
	check(2, true)
	failed = false
	check(0, false)
	if starts != 1 {
		t.Errorf("started %d batches", starts)
	}
	if _, err := os.Stat("event.0.json.review"); err != nil {
		t.Error(err)
	}
}

func TestReplacement(t *testing.T) {
	path := "/library/Albums/Artist/Album/02.flac"
	e := event{Artist: "/library/Albums/Artist", Added: []string{path}, Deleted: []string{path}}
	_, replaced, err := e.paths("/library")
	if err != nil || replaced != "Albums/Artist/Album/02.flac" {
		t.Fatalf("replacement %s: %v", replaced, err)
	}
	e.Added = []string{"/library/Albums/Artist/../../Imports/02.flac"}
	if _, _, err := e.paths("/library"); err == nil {
		t.Error("accepted a path outside the artist folder")
	}
}

func TestOnlyRematchAnExactAlbum(t *testing.T) {
	e := event{Added: []string{"/music/Albums/A/01.flac", "/music/Albums/A/02.flac"}}
	album := []song{{LibraryID: 1, Path: "Albums/A/02.flac"}, {LibraryID: 1, Path: "Albums/A/01.flac"}}
	if !e.matches("/music", album) {
		t.Fatal("reordered album rejected")
	}
	if e.matches("/music", album[:1]) {
		t.Error("accepted a partial album")
	}
	album[0].Path = "Imports/A/02.flac"
	if e.matches("/music", album) {
		t.Error("accepted a playlist copy")
	}
}

func TestInitAdminOnlyChangesSeed(t *testing.T) {
	seeded := true
	changes := 0
	folders := 0
	roots := 0
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/api/auth/options":
		case "/.well-known/oauth-authorization-server":
			if seeded {
				w.WriteHeader(http.StatusServiceUnavailable)
			}
		case "/api/auth/login":
			var body login
			if err := json.NewDecoder(r.Body).Decode(&body); err != nil || body.Username != "admin" {
				t.Error("invalid admin login")
			}
			if seeded != (body.Password == "admin") {
				t.Error("used the seed password at the wrong time")
			}
			if !seeded && body.Password != "fixture" {
				w.WriteHeader(http.StatusUnauthorized)
				return
			}
			http.SetCookie(w, &http.Cookie{Name: "auth_token", Value: "session"})
			w.Write([]byte(`{"password_change_required":true}`))
		case "/api/users/password":
			var body map[string]string
			if err := json.NewDecoder(r.Body).Decode(&body); err != nil || body["current_password"] != "admin" || body["password"] != "fixture" || r.Header.Get("Cookie") != "auth_token=session" {
				t.Error("unexpected password change request")
			}
			changes++
			seeded = false
		case "/api/folders":
			var folder struct{ Path string }
			if seeded || r.Header.Get("Cookie") != "auth_token=session" || json.NewDecoder(r.Body).Decode(&folder) != nil || folder.Path != "/music" {
				t.Error("unexpected library setup")
			}
			folders++
			if folders == 1 {
				w.WriteHeader(http.StatusServiceUnavailable)
			}
		case "/api/folders/roots":
			var root struct{ Path string }
			if json.NewDecoder(r.Body).Decode(&root) != nil || root.Path != "/listeners" {
				t.Error("missing listener root")
			}
			roots++
		default:
			t.Errorf("unexpected request %s", r.URL.Path)
		}
	}))
	defer server.Close()
	s := api{server.URL, http.Header{}}
	if err := s.initAdmin(strings.NewReader("\n")); err == nil {
		t.Fatal("accepted an empty credential")
	}
	if err := s.initAdmin(strings.NewReader("fixture\n")); err == nil {
		t.Fatal("ignored failed library setup")
	}
	if err := s.initAdmin(strings.NewReader("replacement")); err == nil {
		t.Fatal("accepted a different password")
	}
	if err := s.initAdmin(strings.NewReader("fixture")); err != nil {
		t.Fatal(err)
	}
	if changes != 1 || folders != 2 || roots != 1 {
		t.Fatalf("changed password %d times, attempted library setup %d times and listener root %d times", changes, folders, roots)
	}
}
