package main

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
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
	write("login", map[string]string{"username": "fixture", "password": "fixture"})
	write("event.0.json", event{Artist: dir, Added: []string{track}})
	for _, name := range []string{"event.1.json", "event.2.json"} {
		write(name, event{Artist: artist, Added: []string{track}})
	}
	active := true
	failed := true
	starts := 0
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/api/auth/login" && r.Header.Get("Cookie") != "auth_token=session" {
			t.Error("missing session")
		}
		switch r.URL.Path {
		case "/api/auth/login":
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
