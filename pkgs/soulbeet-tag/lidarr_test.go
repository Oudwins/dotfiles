package main

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"testing"
)

func TestProvisionLidarr(t *testing.T) {
	config := filepath.Join(t.TempDir(), "config.xml")
	if err := os.WriteFile(config, []byte("<Config><ApiKey>fixture</ApiKey></Config>"), 0600); err != nil {
		t.Fatal(err)
	}
	t.Setenv("LIDARR_CONFIG", config)
	t.Setenv("MUSIC_ROOT", "/music")
	t.Setenv("SLSKD_URL", "http://localhost:5030")
	t.Setenv("SLSKD_API_KEY", "test")
	saved := map[string]map[string]any{}
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("X-Api-Key") != "fixture" {
			t.Error("missing key")
		}
		path := r.URL.Path
		if r.Method != "GET" {
			if _, ok := saved[path]; ok {
				t.Errorf("overwrote %s", path)
			}
			var body map[string]any
			if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
				t.Error(err)
			}
			saved[path] = body
			return
		}
		switch path {
		case "/api/v1/rootfolder", "/api/v1/notification", "/api/v1/downloadclient", "/api/v1/indexer":
			if item, ok := saved[path]; ok {
				json.NewEncoder(w).Encode([]any{item})
			} else {
				w.Write([]byte("[]"))
			}
		case "/api/v1/config/naming":
			w.Write([]byte(`{"id":1,"renameTracks":false,"existing":true}`))
		case "/api/v1/qualityprofile", "/api/v1/metadataprofile":
			w.Write([]byte(`[{"id":2},{"id":3}]`))
		case "/api/v1/notification/schema":
			w.Write([]byte(`[{"implementation":"CustomScript","fields":[{"name":"path"}]}]`))
		case "/api/v1/downloadclient/schema", "/api/v1/indexer/schema":
			w.Write([]byte(`[{"implementation":"SlskdClient","fields":[{"name":"baseUrl"},{"name":"apiKey"}]},{"implementation":"SlskdIndexer","fields":[{"name":"apiKey"},{"name":"baseUrl"}]}]`))
		default:
			t.Errorf("unexpected request %s", path)
		}
	}))
	defer server.Close()
	t.Setenv("LIDARR_URL", server.URL)
	for range 2 {
		if err := provisionLidarr(); err != nil {
			t.Fatal(err)
		}
	}
	naming := saved["/api/v1/config/naming/1"]
	root := saved["/api/v1/rootfolder"]
	if naming["renameTracks"] != true || naming["existing"] != true || root["path"] != "/music/Albums" || root["defaultQualityProfileId"] != 2.0 || root["defaultMetadataProfileId"] != 2.0 {
		t.Fatal("incorrect fresh library setup")
	}
	if saved["/api/v1/notification"]["onUpgrade"] != true || saved["/api/v1/downloadclient"]["enable"] != true || saved["/api/v1/indexer"]["implementation"] != "SlskdIndexer" {
		t.Fatal("incorrect providers")
	}
}
