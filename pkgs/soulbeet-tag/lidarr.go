package main

import (
	"context"
	"encoding/xml"
	"errors"
	"fmt"
	"net/http"
	"os"
	"path/filepath"
	"time"
)

// Docker can still be pulling slskd when systemd starts this oneshot.
// Tubifarry validates the client against a logged-in Soulseek session.
func waitForMusic(lidarrURL, slskdURL, key string) error {
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Minute)
	defer cancel()
	lidarr := api{lidarrURL, http.Header{}}
	slskd := api{slskdURL, http.Header{"X-Api-Key": {key}}}
	const interval = 5 * time.Second
	probe := func(service *api, path string, result any) error {
		req, stop := context.WithTimeout(ctx, interval)
		defer stop()
		return service.requestContext(req, http.MethodGet, path, nil, result)
	}
	ticker := time.NewTicker(interval)
	defer ticker.Stop()
	for {
		var server struct{ IsLoggedIn bool }
		err := probe(&lidarr, "/ping", nil)
		if err == nil {
			err = probe(&slskd, "/api/v0/server", &server)
		}
		if err == nil && server.IsLoggedIn {
			return nil
		}
		if err == nil {
			err = errors.New("slskd is not logged in to Soulseek")
		}
		select {
		case <-ctx.Done():
			return fmt.Errorf("timed out waiting for music services: %w", err)
		case <-ticker.C:
		}
	}
}

func provisionLidarr() error {
	lidarrURL := os.Getenv("LIDARR_URL")
	fields := map[string]string{"baseUrl": os.Getenv("SLSKD_URL"), "apiKey": os.Getenv("SLSKD_API_KEY")}
	if err := waitForMusic(lidarrURL, fields["baseUrl"], fields["apiKey"]); err != nil {
		return err
	}
	raw, err := os.ReadFile(os.Getenv("LIDARR_CONFIG"))
	if err != nil {
		return err
	}
	var config struct {
		APIKey string `xml:"ApiKey"`
	}
	if err := xml.Unmarshal(raw, &config); err != nil || config.APIKey == "" {
		return errors.New("missing Lidarr API key")
	}
	l := api{lidarrURL + "/api/v1", http.Header{}}
	l.header.Set("X-Api-Key", config.APIKey)
	if err := l.configureLibrary(); err != nil {
		return err
	}
	if err := l.register("/notification", "CustomScript", "Soulbeet", map[string]string{
		"path": "/run/current-system/sw/bin/lidarr-soulbeet",
	}); err != nil {
		return err
	}
	if err := l.register("/downloadclient", "SlskdClient", "Soulseek", fields); err != nil {
		return err
	}
	return l.register("/indexer", "SlskdIndexer", "Soulseek", fields)
}

// Start from the installed plugin's schema and leave existing UI edits alone.
func (l *api) register(path, implementation, name string, fields map[string]string) error {
	var existing []struct{ Name string }
	if err := l.call(path, nil, &existing); err != nil {
		return err
	}
	for _, provider := range existing {
		if provider.Name == name {
			return nil
		}
	}
	var schemas []map[string]any
	if err := l.call(path+"/schema", nil, &schemas); err != nil {
		return err
	}
	for _, schema := range schemas {
		if schema["implementation"] != implementation {
			continue
		}
		schema["name"] = name
		switch implementation {
		case "CustomScript":
			schema["onReleaseImport"], schema["onUpgrade"] = true, true
		case "SlskdClient":
			schema["enable"] = true
		}
		// Preserve every other field supplied by the installed version.
		options, _ := schema["fields"].([]any)
		byName := make(map[string]map[string]any)
		for _, option := range options {
			field, _ := option.(map[string]any)
			key, _ := field["name"].(string)
			byName[key] = field
		}
		for key, value := range fields {
			if byName[key] == nil || value == "" {
				return fmt.Errorf("missing %s field or value for %s", key, implementation)
			}
			byName[key]["value"] = value
		}
		return l.call(path, schema, nil)
	}
	return fmt.Errorf("missing Lidarr schema for %s", implementation)
}

func (l *api) configureLibrary() error {
	quality, err := l.qualityProfile()
	if err != nil {
		return err
	}
	// Keep releases in their own folders and let Soulbeet write the tags.
	if err := l.setting("/config/naming", "renameTracks", true); err != nil {
		return err
	}
	if err := l.setting("/config/metadataprovider", "writeAudioTags", "no"); err != nil {
		return err
	}

	var roots []map[string]any
	if err := l.call("/rootfolder", nil, &roots); err != nil {
		return err
	}
	if len(roots) == 0 {
		var metadata []struct{ ID int }
		if err := l.call("/metadataprofile", nil, &metadata); err != nil {
			return err
		}
		if len(metadata) == 0 {
			return errors.New("no Lidarr metadata profiles")
		}
		root := map[string]any{
			"name": "Albums", "path": filepath.Join(os.Getenv("MUSIC_ROOT"), "Albums"),
			"defaultQualityProfileId": quality, "defaultMetadataProfileId": metadata[0].ID,
		}
		return l.call("/rootfolder", root, nil)
	}
	for _, root := range roots {
		if root["defaultQualityProfileId"] != float64(quality) {
			root["defaultQualityProfileId"] = quality
			if err := l.request(http.MethodPut, fmt.Sprint("/rootfolder/", root["id"]), root, nil); err != nil {
				return err
			}
		}
	}

	// Changing root defaults alone leaves existing artists on their old profiles.
	var artists []struct{ ID, QualityProfileID int }
	if err := l.call("/artist", nil, &artists); err != nil {
		return err
	}
	var ids []int
	for _, artist := range artists {
		if artist.QualityProfileID != quality {
			ids = append(ids, artist.ID)
		}
	}
	if len(ids) == 0 {
		return nil
	}
	return l.request(http.MethodPut, "/artist/editor", map[string]any{"artistIds": ids, "qualityProfileId": quality}, nil)
}

func (l *api) setting(path, key string, value any) error {
	var config map[string]any
	if err := l.call(path, nil, &config); err != nil {
		return err
	}
	if config[key] == value {
		return nil
	}
	config[key] = value
	return l.request(http.MethodPut, fmt.Sprint(path, "/", config["id"]), config, nil)
}
