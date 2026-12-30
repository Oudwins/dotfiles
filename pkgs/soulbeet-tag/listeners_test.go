package main

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"slices"
	"testing"
)

func TestSharedMusic(t *testing.T) {
	dir := t.TempDir()
	t.Setenv("CREDENTIALS_DIRECTORY", dir)
	for file, value := range map[string]string{
		"admin-password": "fixture",
		"users":          `{" ALICE ": "unused", "Bob": "new-password\n"}`,
	} {
		if err := os.WriteFile(filepath.Join(dir, file), []byte(value), 0600); err != nil {
			t.Fatal(err)
		}
	}
	// Alice already has an unrelated grant. The existing admin has no
	// explicit grants. Neither should have their credentials changed.
	users := []listener{
		{ID: "a", UserName: "Alice", Libraries: []library{{ID: 8}, {ID: 2}}},
		{ID: "owner", UserName: "Owner", IsAdmin: true},
	}
	libs := []library{
		{ID: 1, Path: "/library/Music"},
		{ID: 2, Path: "/listeners/alice"},
		{ID: 3, Path: "/listeners/bob"},
		{ID: 8, Path: "/listeners-private/other"},
	}
	creates, updates := 0, 0
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/auth/login" && r.Header.Get("X-ND-Authorization") != "Bearer session" {
			t.Error("missing admin session")
		}
		switch r.Method + " " + r.URL.Path {
		case "POST /auth/login":
			w.Write([]byte(`{"token":"session"}`))
		case "GET /api/user":
			json.NewEncoder(w).Encode(users)
		case "GET /api/library":
			json.NewEncoder(w).Encode(libs)
		case "POST /api/user":
			var body struct {
				UserName, Password string
				IsAdmin            bool
			}
			if json.NewDecoder(r.Body).Decode(&body) != nil || body.UserName != "Bob" || body.Password != "new-password" || body.IsAdmin {
				t.Error("unexpected listener creation")
			}
			users = append(users, listener{ID: "b", UserName: "Bob", Libraries: []library{{ID: 1}}})
			creates++
			w.Write([]byte(`{"id":"b"}`))
		case "PUT /api/user/a/library", "PUT /api/user/b/library":
			var body struct{ LibraryIDs []int }
			if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
				t.Error(err)
				return
			}
			i, want := 0, []int{1, 2, 3, 8}
			if r.URL.Path == "/api/user/b/library" {
				i, want = 2, []int{1, 2, 3}
			}
			slices.Sort(body.LibraryIDs)
			if !slices.Equal(body.LibraryIDs, want) {
				t.Errorf("unexpected grants %v", body.LibraryIDs)
			}
			users[i].Libraries = nil
			for _, id := range body.LibraryIDs {
				users[i].Libraries = append(users[i].Libraries, library{ID: id})
			}
			updates++
		default:
			t.Errorf("unexpected request %s %s", r.Method, r.URL.Path)
		}
	}))
	defer server.Close()
	t.Setenv("NAVIDROME_URL", server.URL)
	for range 2 {
		if err := syncListeners(); err != nil {
			t.Fatal(err)
		}
		if creates != 1 || updates != 2 {
			t.Fatalf("created %d listeners and wrote %d grants", creates, updates)
		}
	}
	// Hosts without a users file still share music with existing listeners.
	if err := os.Remove(filepath.Join(dir, "users")); err != nil {
		t.Fatal(err)
	}
	users[2].Libraries = []library{{ID: 3}}
	if err := syncListeners(); err != nil {
		t.Fatal(err)
	}
	if creates != 1 || updates != 3 {
		t.Fatal("expected only a library update without a users file")
	}
}
