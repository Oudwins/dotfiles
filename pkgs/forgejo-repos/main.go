// Command forgejo-repos brings Forgejo in line with services.forgejo.repos
// (modules/nixos/services/forgejo/repos.nix), whose config file it takes.
//
// With `gitea` set, every repo the Gitea user can see that Forgejo lacks is
// migrated first, history and LFS objects included. Then each declared repo is
// created if missing (empty, or migrated from `migrate.clone_addr`), gets its
// `settings` applied and its missing push mirrors added. Nothing else is
// deleted or changed (only what a failed migration of its own left behind), so
// repos made in the UI stay as they are. Errors are reported per repo and fail
// the run at the end.
package main

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"maps"
	"net/http"
	"net/url"
	"os"
	"slices"
	"strings"
)

type config struct {
	URL       string          `json:"url"`
	TokenFile string          `json:"tokenFile"`
	Repos     map[string]repo `json:"repos"`
	Gitea     *struct {
		URL       string `json:"url"`
		TokenFile string `json:"tokenFile"`
	} `json:"gitea"`
}

// Bodies of Forgejo API calls, passed on as declared.
type repo struct {
	Settings    map[string]any   `json:"settings"`
	Migrate     map[string]any   `json:"migrate"`
	PushMirrors []map[string]any `json:"pushMirrors"`
}

type giteaRepo struct {
	FullName    string `json:"full_name"`
	Private     bool   `json:"private"`
	Description string `json:"description"`
	Mirror      bool   `json:"mirror"`
	OriginalURL string `json:"original_url"`
	Owner       struct {
		Visibility string `json:"visibility"`
	} `json:"owner"`
}

func readSecret(path string) (string, error) {
	data, err := os.ReadFile(path)
	return strings.TrimSpace(string(data)), err
}

type apiError struct {
	message string
	code    int
}

func (e *apiError) Error() string { return e.message }

type api struct{ url, token string }

func (a api) call(method, path string, body, out any) error {
	var reader io.Reader
	if body != nil {
		data, err := json.Marshal(body)
		if err != nil {
			return err
		}
		reader = bytes.NewReader(data)
	}
	req, err := http.NewRequest(method, a.url+"/api/v1"+path, reader)
	if err != nil {
		return err
	}
	req.Header.Set("Authorization", "token "+a.token)
	req.Header.Set("Content-Type", "application/json")
	res, err := http.DefaultClient.Do(req)
	if err != nil {
		return err
	}
	defer res.Body.Close()
	data, err := io.ReadAll(res.Body)
	if err != nil {
		return err
	}
	if res.StatusCode >= 300 {
		return &apiError{fmt.Sprintf("%s %s: %d %s", method, path, res.StatusCode, data), res.StatusCode}
	}
	if out == nil || len(data) == 0 {
		return nil
	}
	return json.Unmarshal(data, out)
}

func (a api) exists(path string) (bool, error) {
	err := a.call("GET", path, nil, nil)
	var e *apiError
	if errors.As(err, &e) && e.code == http.StatusNotFound {
		return false, nil
	}
	return err == nil, err
}

func pages[T any](a api, path string) ([]T, error) {
	var all []T
	for page := 1; ; page++ {
		var items []T
		if err := a.call("GET", fmt.Sprintf("%s?limit=50&page=%d", path, page), nil, &items); err != nil {
			return nil, err
		}
		if len(items) == 0 {
			return all, nil
		}
		all = append(all, items...)
	}
}

// address returns a remote address as Forgejo lists it, without the user it
// strips.
func address(remote string) string {
	if !strings.Contains(remote, "://") { // user@host:path
		remote = "ssh://" + strings.Replace(remote, ":", "/", 1)
	}
	u, err := url.Parse(remote)
	if err != nil {
		return remote
	}
	u.User = nil
	return u.String()
}

func migrateRepo(forgejo api, name string, body map[string]any) error {
	err := forgejo.call("POST", "/repos/migrate", body, nil)
	// Forgejo keeps the repo a failed migration made, which would then pass
	// for migrated. It is told apart from one made meanwhile by the source it
	// records; a 409 means the name was taken before it began.
	var e *apiError
	if !errors.As(err, &e) || e.code == http.StatusConflict {
		return err
	}
	var leftover struct {
		OriginalURL string `json:"original_url"`
	}
	cloneAddr, _ := body["clone_addr"].(string)
	if forgejo.call("GET", "/repos/"+name, nil, &leftover) == nil && address(leftover.OriginalURL) == address(cloneAddr) {
		return errors.Join(err, forgejo.call("DELETE", "/repos/"+name, nil, nil))
	}
	return err
}

func reconcile(forgejo api, name string, r repo, mayCreateEmpty bool) error {
	owner, repoName, _ := strings.Cut(name, "/")
	// Forgejo collapses "a//b" to "a/b", another repo.
	if owner == "" || repoName == "" || strings.Contains(repoName, "/") {
		return errors.New(`not "owner/name"`)
	}
	exists, err := forgejo.exists("/repos/" + name)
	if err != nil {
		return err
	}
	if !exists {
		if r.Migrate == nil {
			if !mayCreateEmpty {
				return errors.New("not created empty while its Gitea import hasn't run")
			}
			body := map[string]any{}
			maps.Copy(body, r.Settings)
			body["name"] = repoName
			err = forgejo.call("POST", "/admin/users/"+owner+"/repos", body, nil)
		} else {
			body := map[string]any{"service": "git", "lfs": true}
			for _, key := range []string{"private", "description"} {
				if value, ok := r.Settings[key]; ok {
					body[key] = value
				}
			}
			maps.Copy(body, r.Migrate)
			delete(body, "authTokenFile")
			body["repo_owner"], body["repo_name"] = owner, repoName
			if file, ok := r.Migrate["authTokenFile"].(string); ok {
				if body["auth_token"], err = readSecret(file); err != nil {
					return err
				}
			}
			err = migrateRepo(forgejo, name, body)
		}
		if err != nil {
			return err
		}
		fmt.Printf("%s: created\n", name)
	}
	if len(r.Settings) > 0 {
		if err := forgejo.call("PATCH", "/repos/"+name, r.Settings, nil); err != nil {
			return err
		}
	}
	if len(r.PushMirrors) == 0 {
		return nil
	}
	// Push mirrors can't be edited, so one already pointing at the address is
	// left alone; change the address to replace it.
	mirrors, err := pages[struct {
		RemoteAddress string `json:"remote_address"`
	}](forgejo, "/repos/"+name+"/push_mirrors")
	if err != nil {
		return err
	}
	existing := map[string]bool{}
	for _, mirror := range mirrors {
		existing[address(mirror.RemoteAddress)] = true
	}
	for _, mirror := range r.PushMirrors {
		remote, _ := mirror["remote_address"].(string)
		if existing[address(remote)] {
			continue
		}
		body := maps.Clone(mirror)
		delete(body, "passwordFile")
		if file, ok := mirror["passwordFile"].(string); ok {
			if body["remote_password"], err = readSecret(file); err != nil {
				return err
			}
		}
		if err := forgejo.call("POST", "/repos/"+name+"/push_mirrors", body, nil); err != nil {
			return err
		}
		fmt.Printf("%s: push mirror to %s added\n", name, remote)
	}
	return nil
}

func importGitea(forgejo, gitea api, migrated map[string]bool, attempt func(string, func() error) bool) error {
	sources, err := pages[giteaRepo](gitea, "/user/repos")
	if err != nil {
		return err
	}
	for _, source := range sources {
		name := source.FullName
		if migrated[strings.ToLower(name)] {
			continue
		}
		exists, err := forgejo.exists("/repos/" + name)
		if err != nil {
			return err
		}
		if exists {
			continue
		}
		owner, repoName, _ := strings.Cut(name, "/")
		body := map[string]any{
			"service":    "git",
			"lfs":        true,
			"clone_addr": gitea.url + "/" + name + ".git",
			"auth_token": gitea.token,
			"repo_owner": owner,
			"repo_name":  repoName,
			// Gitea hides a public repo of a private or limited owner.
			"private":     source.Private || source.Owner.Visibility != "public",
			"description": source.Description,
		}
		if attempt(name, func() error { return migrateRepo(forgejo, name, body) }) {
			note := ""
			if source.Mirror {
				note = ", was a pull mirror of " + source.OriginalURL
			}
			fmt.Printf("%s: imported from Gitea%s\n", name, note)
		}
	}
	return nil
}

func main() {
	data, err := os.ReadFile(os.Args[1])
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
	var cfg config
	if err := json.Unmarshal(data, &cfg); err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
	token, err := readSecret(cfg.TokenFile)
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
	forgejo := api{cfg.URL, token}

	var failed []string
	attempt := func(name string, action func() error) bool {
		if err := action(); err != nil {
			fmt.Fprintf(os.Stderr, "%s: %v\n", name, err)
			failed = append(failed, name)
			return false
		}
		return true
	}

	// Imported first, so a repo declared only for its settings gets Gitea's
	// history rather than being created empty; one declared with `migrate`
	// comes from there instead.
	// Until it has gone through, an empty repo could take the place of one
	// Gitea has, so none is created.
	if cfg.Gitea != nil {
		// Forgejo's names ignore case.
		migrated := map[string]bool{}
		for name, r := range cfg.Repos {
			if r.Migrate != nil {
				migrated[strings.ToLower(name)] = true
			}
		}
		attempt("gitea import", func() error {
			token, err := readSecret(cfg.Gitea.TokenFile)
			if err != nil {
				return err
			}
			return importGitea(forgejo, api{cfg.Gitea.URL, token}, migrated, attempt)
		})
	}
	notImported := map[string]bool{}
	for _, name := range failed {
		notImported[strings.ToLower(name)] = true
	}
	for _, name := range slices.Sorted(maps.Keys(cfg.Repos)) {
		mayCreateEmpty := !notImported["gitea import"] && !notImported[strings.ToLower(name)]
		attempt(name, func() error { return reconcile(forgejo, name, cfg.Repos[name], mayCreateEmpty) })
	}
	if len(failed) > 0 {
		fmt.Fprintf(os.Stderr, "failed: %s\n", strings.Join(failed, ", "))
		os.Exit(1)
	}
}
