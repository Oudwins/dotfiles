package main

import (
	"encoding/json"
	"errors"
	"io/fs"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"slices"
	"strings"
)

const listenerRoot = "/listeners"

type library struct {
	ID   int
	Path string
}

type listener struct {
	ID, UserName string
	IsAdmin      bool
	Libraries    []library
}

// Adopt existing accounts by name. Passwords and roles belong to Navidrome
// after creation, and removing a declaration never deletes listening history.
func (nd *api) listeners() ([]listener, error) {
	var users []listener
	if err := nd.call("/api/user", nil, &users); err != nil {
		return nil, err
	}
	raw, err := os.ReadFile(filepath.Join(os.Getenv("CREDENTIALS_DIRECTORY"), "users"))
	if errors.Is(err, fs.ErrNotExist) {
		return users, nil
	}
	if err != nil {
		return nil, err
	}
	var passwords map[string]string
	if err := json.Unmarshal(raw, &passwords); err != nil || passwords == nil {
		return nil, errors.New("expected a JSON object mapping Navidrome usernames to passwords")
	}
	created := false
	for name, password := range passwords {
		name = strings.TrimSpace(name)
		if name == "" || strings.EqualFold(name, "admin") {
			return nil, errors.New("invalid or reserved listener name")
		}
		if slices.ContainsFunc(users, func(u listener) bool { return strings.EqualFold(name, u.UserName) }) {
			continue
		}
		password = strings.TrimRight(password, "\r\n")
		if password == "" {
			return nil, errors.New("empty initial listener password")
		}
		if err := nd.call("/api/user", map[string]string{"userName": name, "name": name, "password": password}, nil); err != nil {
			return nil, err
		}
		created = true
	}
	if created {
		// Read back IDs and any default grants before replacing library assignments.
		if err := nd.call("/api/user", nil, &users); err != nil {
			return nil, err
		}
	}
	return users, nil
}

func syncListeners() error {
	admin, err := loadAdmin()
	if err != nil {
		return err
	}
	nd, err := navidrome(admin)
	if err != nil {
		return err
	}
	users, err := nd.listeners()
	if err != nil {
		return err
	}
	var libraries []library
	if err := nd.call("/api/library", nil, &libraries); err != nil {
		return err
	}
	// PUT replaces the whole list. Keep unrelated grants and share only
	// the default music library and Soulbeet's listener folders.
	for _, user := range users {
		if user.IsAdmin {
			continue
		}
		var ids []int
		for _, lib := range user.Libraries {
			ids = append(ids, lib.ID)
		}
		for _, lib := range libraries {
			if lib.ID != 1 && !strings.HasPrefix(filepath.Clean(lib.Path), listenerRoot+"/") {
				continue
			}
			if !slices.Contains(ids, lib.ID) {
				ids = append(ids, lib.ID)
			}
		}
		if len(ids) == len(user.Libraries) {
			continue
		}
		path := "/api/user/" + url.PathEscape(user.ID) + "/library"
		if err := nd.request(http.MethodPut, path, map[string][]int{"libraryIds": ids}, nil); err != nil {
			return err
		}
	}
	return nil
}
