package main

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"testing"
)

func TestProvisionPlugin(t *testing.T) {
	const path, config = "/new/nd-lyrics.ndp", `{"providerMode":"priority"}`
	// Navidrome still lists the previous build until it scans the plugins folder.
	state := plugin{ID: "nd-lyrics", Path: "/old/nd-lyrics.ndp", Enabled: true}
	reads, updates := 0, 0
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.Method + " " + r.URL.Path {
		case "GET /api/plugin":
			json.NewEncoder(w).Encode([]plugin{state})
			if reads++; reads == 1 {
				state.Path, state.Enabled, state.AllowWriteAccess = path, false, true
			}
		case "PUT /api/plugin/nd-lyrics":
			if state.Path != path {
				t.Error("updated the plugin before Navidrome scanned it")
			}
			if err := json.NewDecoder(r.Body).Decode(&state); err != nil {
				t.Error(err)
			}
			updates++
		default:
			t.Errorf("unexpected request %s %s", r.Method, r.URL.Path)
		}
	}))
	defer server.Close()
	nd := api{server.URL, http.Header{}}
	for range 2 {
		if err := nd.provisionPlugin(path, config); err != nil {
			t.Fatal(err)
		}
	}
	want := plugin{ID: "nd-lyrics", Path: path, Config: config, AllUsers: true, AllLibraries: true, Enabled: true}
	if state != want || updates != 1 {
		t.Fatalf("unexpected state after %d updates: %+v", updates, state)
	}
}
