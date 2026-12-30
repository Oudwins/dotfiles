package main

import (
	"encoding/xml"
	"errors"
	"fmt"
	"net/http"
	"os"
	"path/filepath"
)

func provisionLidarr() error {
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
	l := api{os.Getenv("LIDARR_URL") + "/api/v1", http.Header{}}
	l.header.Set("X-Api-Key", config.APIKey)
	if err := l.seedRoot(); err != nil {
		return err
	}
	if err := l.register("/notification", "CustomScript", "Soulbeet", map[string]string{
		"path": "/run/current-system/sw/bin/lidarr-soulbeet",
	}); err != nil {
		return err
	}
	fields := map[string]string{"baseUrl": os.Getenv("SLSKD_URL"), "apiKey": os.Getenv("SLSKD_API_KEY")}
	if err := l.register("/downloadclient", "SlskdClient", "Soulseek", fields); err != nil {
		return err
	}
	return l.register("/indexer", "SlskdIndexer", "Soulseek", fields)
}

func (l *api) seedRoot() error {
	var roots []struct{}
	if err := l.call("/rootfolder", nil, &roots); err != nil || len(roots) > 0 {
		return err
	}
	root := map[string]any{"name": "Albums", "path": filepath.Join(os.Getenv("MUSIC_ROOT"), "Albums")}
	for path, field := range map[string]string{
		"/qualityprofile":  "defaultQualityProfileId",
		"/metadataprofile": "defaultMetadataProfileId",
	} {
		var profiles []struct{ ID int }
		if err := l.call(path, nil, &profiles); err != nil {
			return err
		}
		if len(profiles) == 0 {
			return fmt.Errorf("no profiles returned by Lidarr %s", path)
		}
		root[field] = profiles[0].ID
	}
	// The default templates put each release in a separate folder for Beets.
	var naming map[string]any
	if err := l.call("/config/naming", nil, &naming); err != nil {
		return err
	}
	naming["renameTracks"] = true
	if err := l.request(http.MethodPut, fmt.Sprint("/config/naming/", naming["id"]), naming, nil); err != nil {
		return err
	}
	return l.call("/rootfolder", root, nil)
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
