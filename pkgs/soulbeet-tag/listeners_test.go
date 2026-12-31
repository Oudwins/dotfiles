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
	t.Setenv("IMPORTS_ROOT", dir)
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
		{ID: "owner", UserName: "admin", IsAdmin: true},
	}
	libs := []library{
		{ID: 1, Path: "/library/Music"},
		{ID: 2, Path: "/listeners/Alice"},
		{ID: 8, Path: "/listeners-private/other"},
	}
	creates, updates := 0, 0
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/auth/login" && r.Header.Get("X-ND-Authorization") != "Bearer session" {
			t.Error("missing admin session")
		}
		switch r.Method + " " + r.URL.Path {
		case "POST /auth/login":
			w.Write([]byte(`{"token":"session","isAdmin":true}`))
		case "GET /api/user":
			json.NewEncoder(w).Encode(users)
		case "GET /api/library":
			json.NewEncoder(w).Encode(libs)
		case "POST /api/library":
			var body struct {
				Name, Path      string
				DefaultNewUsers bool
			}
			if json.NewDecoder(r.Body).Decode(&body) != nil || body.Name != "Bob" || body.Path != "/listeners/Bob" || !body.DefaultNewUsers || len(libs) != 3 {
				t.Error("unexpected personal library")
			}
			if info, err := os.Stat(filepath.Join(dir, "Bob")); err != nil || !info.IsDir() {
				t.Error("missing listener directory")
			}
			libs = append(libs, library{ID: 3, Path: body.Path})
			w.Write([]byte(`{"id":"3"}`))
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
	admin, err := loadAdmin()
	if err != nil {
		t.Fatal(err)
	}
	nd, err := navidromeSession("/auth/login", admin)
	if err != nil {
		t.Fatal(err)
	}
	for range 2 {
		if err := nd.provisionListeners(); err != nil {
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
	if err := nd.provisionListeners(); err != nil {
		t.Fatal(err)
	}
	if creates != 1 || updates != 3 {
		t.Fatal("expected only a library update without a users file")
	}
}

func TestRefuseNonAdminSession(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Write([]byte(`{"token":"session","isAdmin":false}`))
	}))
	defer server.Close()
	t.Setenv("NAVIDROME_URL", server.URL)
	if _, err := navidromeSession("/auth/login", login{}); err == nil {
		t.Fatal("accepted a non-admin automation account")
	}
}
