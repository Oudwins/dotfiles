package main

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"sync/atomic"
	"testing"
)

func TestProvisionLidarr(t *testing.T) {
	config := filepath.Join(t.TempDir(), "config.xml")
	if err := os.WriteFile(config, []byte("<Config><ApiKey>fixture</ApiKey></Config>"), 0600); err != nil {
		t.Fatal(err)
	}
	t.Setenv("LIDARR_CONFIG", config)
	t.Setenv("LIDARR_QUALITY", `{"preferred":["MP3-320","AAC-256"],"fallback":["FLAC","ALAC"]}`)
	t.Setenv("MUSIC_ROOT", "/music")
	t.Setenv("SLSKD_API_KEY", "test")
	var probes atomic.Int32
	slskd := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/api/v0/server" || r.Header.Get("X-API-Key") != "test" {
			t.Error("unexpected slskd probe")
		}
		json.NewEncoder(w).Encode(map[string]bool{"isConnected": true, "isLoggedIn": probes.Add(1) > 1})
	}))
	defer slskd.Close()
	t.Setenv("SLSKD_URL", slskd.URL)
	saved := map[string]map[string]any{}
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/ping" {
			w.Write([]byte(`{"status":"OK"}`))
			return
		}
		if probes.Load() < 2 {
			t.Error("provisioned before Soulseek login")
		}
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
			switch path {
			case "/api/v1/qualityprofile":
				body["id"] = 4.0
				json.NewEncoder(w).Encode(body)
			case "/api/v1/rootfolder":
				body["id"] = 1.0
			}
			saved[path] = body
			return
		}
		switch path {
		case "/api/v1/qualityprofile", "/api/v1/rootfolder", "/api/v1/notification", "/api/v1/downloadclient", "/api/v1/indexer":
			if item, ok := saved[path]; ok {
				json.NewEncoder(w).Encode([]any{item})
			} else {
				w.Write([]byte("[]"))
			}
		case "/api/v1/config/naming":
			if item, ok := saved[path+"/1"]; ok {
				json.NewEncoder(w).Encode(item)
			} else {
				w.Write([]byte(`{"id":1,"renameTracks":false,"existing":true}`))
			}
		case "/api/v1/config/metadataprovider":
			w.Write([]byte(`{"id":1,"writeAudioTags":"no"}`))
		case "/api/v1/qualityprofile/schema":
			w.Write([]byte(`{"items":[
				{"quality":{"name":"Unknown","id":0}},
				{"items":[{"quality":{"name":"MP3-320","id":1}},{"quality":{"name":"AAC-256","id":2}}]},
				{"items":[{"quality":{"name":"FLAC","id":3}},{"quality":{"name":"ALAC","id":4}},{"quality":{"name":"FLAC 24bit","id":5}}]}
			]}`))
		case "/api/v1/artist":
			w.Write([]byte(`[{"id":6,"qualityProfileId":4}]`))
		case "/api/v1/metadataprofile":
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
	if naming["renameTracks"] != true || naming["existing"] != true || root["path"] != "/music/Albums" || root["defaultQualityProfileId"] != 4.0 || root["defaultMetadataProfileId"] != 2.0 {
		t.Fatal("incorrect fresh library setup")
	}
	var profile qualityProfile
	raw, err := json.Marshal(saved["/api/v1/qualityprofile"])
	if err != nil || json.Unmarshal(raw, &profile) != nil || len(profile.Items) != 4 || profile.UpgradeAllowed {
		t.Fatal("invalid quality profile")
	}
	items := profile.Items
	if items[0].Allowed || items[1].Allowed || !items[2].Allowed || !items[3].Allowed ||
		items[2].Items[0].Quality.Name != "FLAC" || items[3].Items[0].Quality.Name != "MP3-320" || profile.Cutoff != items[3].ID {
		t.Fatal("expected lossy first, lossless fallback and no high-resolution or unknown formats")
	}
	if saved["/api/v1/notification"]["onUpgrade"] != true || saved["/api/v1/downloadclient"]["enable"] != true || saved["/api/v1/indexer"]["implementation"] != "SlskdIndexer" {
		t.Fatal("incorrect providers")
	}
}
