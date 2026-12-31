package main

import (
	"errors"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"time"
)

type plugin struct {
	ID, Path, Config       string
	AllUsers, AllLibraries bool
	AllowWriteAccess       bool
	Enabled                bool
}

// Navidrome adds new and updated plugins disabled. Its CLI only edits the
// database, so configure the running server instead.
func (nd *api) provisionPlugin(path, config string) error {
	id := strings.TrimSuffix(filepath.Base(path), ".ndp")
	want := plugin{ID: id, Path: path, Config: config, AllUsers: true, AllLibraries: true, Enabled: true}
	for range 60 {
		var plugins []plugin
		if err := nd.call("/api/plugin", nil, &plugins); err != nil {
			return err
		}
		for _, got := range plugins {
			// The path changes in the same write that disables an updated plugin.
			// Enabling it any earlier would be undone.
			if got.ID != id || got.Path != path {
				continue
			}
			if got == want {
				return nil
			}
			return nd.request(http.MethodPut, "/api/plugin/"+url.PathEscape(id), map[string]any{
				"config": config, "allUsers": true, "allLibraries": true,
				"allowWriteAccess": false, "enabled": true,
			}, nil)
		}
		time.Sleep(time.Second)
	}
	return errors.New("waiting for Navidrome to discover " + path)
}

func provisionLyrics() error {
	config, err := os.ReadFile(os.Getenv("LYRICS_CONFIG"))
	if err != nil {
		return err
	}
	admin, err := loadAdmin()
	if err != nil {
		return err
	}
	server := api{os.Getenv("NAVIDROME_URL"), http.Header{}}
	if err := server.waitReady("/app/"); err != nil {
		return err
	}
	nd, err := navidromeSession("/auth/login", admin)
	if err != nil {
		return err
	}
	return nd.provisionPlugin(os.Getenv("LYRICS_PLUGIN"), string(config))
}
