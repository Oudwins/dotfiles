package main

import (
	"encoding/json"
	"errors"
	"io/fs"
	"net/http"
	"net/url"
	"os"
	"os/exec"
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

// Only accept names Soulbeet uses verbatim as a single folder component.
func validListener(name string) bool {
	return name != "" && name != "." && strings.TrimSpace(name) == name &&
		!strings.ContainsAny(name, "/\\\x00") && !strings.Contains(name, "..")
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
		if !validListener(name) || strings.EqualFold(name, "admin") {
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

func (nd *api) provisionListeners() error {
	users, err := nd.listeners()
	if err != nil {
		return err
	}
	var libraries []library
	if err := nd.call("/api/library", nil, &libraries); err != nil {
		return err
	}
	// Soulbeet reuses a library with the same path. Give listeners both
	// libraries before first login so its [1] -> [personal] rule never fires.
	created := false
	for _, user := range users {
		name := user.UserName
		if strings.EqualFold(name, "admin") {
			continue
		}
		if !validListener(name) {
			return errors.New("expected a Navidrome username usable as a Soulbeet folder name")
		}
		dir := filepath.Join(os.Getenv("IMPORTS_ROOT"), name)
		if err := os.Mkdir(dir, 0770); err != nil && !errors.Is(err, fs.ErrExist) {
			return err
		}
		if info, err := os.Lstat(dir); err != nil || !info.IsDir() {
			return errors.New("expected a listener directory")
		}
		path := filepath.Join(listenerRoot, name)
		if slices.ContainsFunc(libraries, func(lib library) bool { return filepath.Clean(lib.Path) == path }) {
			continue
		}
		if err := nd.call("/api/library", map[string]any{"name": name, "path": path, "defaultNewUsers": true}, nil); err != nil {
			return err
		}
		created = true
	}
	if created {
		if err := nd.call("/api/library", nil, &libraries); err != nil {
			return err
		}
	}
	return nd.shareLibraries(users, libraries)
}

func (nd *api) shareLibraries(users []listener, libraries []library) error {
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

// Navidrome only accepts createAdmin on an empty database. An existing
// installation needs its local CLI and a terminal for the two password prompts.
func provisionNavidrome() error {
	admin, err := loadAdmin()
	if err != nil {
		return err
	}
	server := api{os.Getenv("NAVIDROME_URL"), http.Header{}}
	if err := server.waitReady("/app/"); err != nil {
		return err
	}
	data, err := exec.Command("navidrome", "-n", "user", "list", "-f", "json").Output()
	if err != nil {
		return errors.New("failed to list Navidrome users")
	}
	var users []listener
	if err := json.Unmarshal(data, &users); err != nil {
		return err
	}
	endpoint := "/auth/login"
	if len(users) == 0 {
		endpoint = "/auth/createAdmin"
	} else if !slices.ContainsFunc(users, func(u listener) bool { return strings.EqualFold(u.UserName, admin.Username) }) {
		cmd := exec.Command("script", "-qec", "navidrome -n user create --username admin --admin", "--echo", "never", "/dev/null")
		cmd.Stdin = strings.NewReader(strings.Repeat(admin.Password+"\n", 2))
		if err := cmd.Run(); err != nil {
			return errors.New("failed to create Navidrome automation admin")
		}
	}
	nd, err := navidromeSession(endpoint, admin)
	if err != nil {
		return err
	}
	return nd.provisionListeners()
}
