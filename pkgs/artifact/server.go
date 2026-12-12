// `artifact serve`, the s3 backend's server. Behind nginx it answers:
//
//   - /_upload/… (Agent Vault adds the bearer token it checks): agents reserve,
//     upload and commit versions, list and pull artifacts, and reply to or
//     resolve comment threads.
//   - /_api/… (nginx's auth_request adds the viewer's Tailscale login as
//     X-Webauth-Login): the toolbar reads versions and threads, and comments.
//   - /_view/…: the wrapper page, the toolbar around an iframe of the raw site.
//   - /_latest/… and /_bridge.js: for the raw site, a redirect to an
//     artifact's latest version and the script nginx adds to its HTML pages.
//
// A version is an immutable prefix <id>/@<n>/ in the bucket. The rest of an
// artifact (its versions, which one is latest, its comment threads) is one
// JSON file per artifact in -state-dir.
//
// It trusts X-Webauth-Login, so only nginx may reach it: under systemd it
// takes the socket systemd passes, which only nginx can open.
package main

import (
	"crypto/rand"
	"crypto/subtle"
	_ "embed"
	"encoding/hex"
	"encoding/json"
	"encoding/xml"
	"errors"
	"flag"
	"fmt"
	"html/template"
	"io"
	"io/fs"
	"log"
	"mime"
	"net"
	"net/http"
	"net/url"
	"os"
	"path"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"sync"
	"time"
)

//go:embed web/wrapper.html
var wrapperHTML string

//go:embed web/bridge.js
var bridgeJS string

var wrapperPage = template.Must(template.New("wrapper").Parse(wrapperHTML))

type server struct {
	endpoint  *url.URL
	bucket    string
	region    string
	accessKey string
	secretKey string
	token     string
	maxSize   int64
	client    *http.Client
	stateDir  string
	// The artifacts site, where the toolbar runs, and the one serving files.
	appHost string
	rawHost string
	// How long the bucket keeps a version's files.
	expire time.Duration
	// Serialises changes to state files.
	mu sync.Mutex
}

type version struct {
	N       int          `json:"n"`
	At      string       `json:"at"`
	Files   []listedFile `json:"files"`
	Expired bool         `json:"expired,omitempty"`
}

type artifactState struct {
	ID     string `json:"id"`
	Latest int    `json:"latest"`
	// The last version number handed out, and the base of each one not yet committed.
	Reserved int         `json:"reserved"`
	Pending  map[int]int `json:"pending,omitempty"`
	Versions []version   `json:"versions"`
	Threads  []thread    `json:"threads"`
}

type statusError struct {
	status  int
	message string
}

func (e *statusError) Error() string { return e.message }

func errStatus(status int, format string, args ...any) error {
	return &statusError{status, fmt.Sprintf(format, args...)}
}

func serve(args []string) error {
	flags := flag.NewFlagSet("serve", flag.ExitOnError)
	listen := flags.String("listen", "127.0.0.1:8095", "address to listen on, without a socket from systemd")
	endpoint := flags.String("endpoint", "http://127.0.0.1:9000", "S3 endpoint (path-style)")
	bucket := flags.String("bucket", "artifacts", "bucket uploads are written to")
	region := flags.String("region", "us-east-1", "S3 region requests are signed for")
	accessKey := flags.String("access-key", "", "S3 access key")
	secretKeyFile := flags.String("secret-key-file", "", "file holding the S3 secret key")
	tokenFile := flags.String("token-file", "", "file holding the bearer token uploads must carry")
	maxSize := flags.Int64("max-size", 256<<20, "largest accepted file, in bytes")
	stateDir := flags.String("state-dir", "", "directory keeping each artifact's versions and comments")
	publicURL := flags.String("public-url", "", "URL of the artifacts site, where the toolbar runs")
	rawURL := flags.String("raw-url", "", "URL of the site serving artifact files")
	expireDays := flags.Int("expire-days", 180, "days the bucket keeps a version's files")
	flags.Parse(args)

	target, err := url.Parse(*endpoint)
	if err != nil || target.Host == "" {
		return fmt.Errorf("invalid -endpoint %q", *endpoint)
	}
	s := &server{
		endpoint:  target,
		bucket:    *bucket,
		region:    *region,
		accessKey: *accessKey,
		maxSize:   *maxSize,
		stateDir:  *stateDir,
		expire:    time.Duration(*expireDays) * 24 * time.Hour,
		// Uploads go to a local S3 endpoint; never through a proxy from the environment.
		client: &http.Client{Transport: &http.Transport{Proxy: nil}},
	}
	for flagValue, host := range map[string]*string{*publicURL: &s.appHost, *rawURL: &s.rawHost} {
		parsed, err := url.Parse(flagValue)
		if err != nil || parsed.Host == "" {
			return errors.New("-public-url and -raw-url must be URLs")
		}
		*host = parsed.Host
	}
	if s.secretKey, err = readSecret(*secretKeyFile); err != nil {
		return err
	}
	if s.token, err = readSecret(*tokenFile); err != nil {
		return err
	}
	if s.accessKey == "" || s.stateDir == "" {
		return errors.New("-access-key and -state-dir are required")
	}
	// systemd socket activation passes the listening socket as fd 3.
	var listener net.Listener
	if os.Getenv("LISTEN_FDS") == "1" && os.Getenv("LISTEN_PID") == strconv.Itoa(os.Getpid()) {
		listener, err = net.FileListener(os.NewFile(3, "systemd socket"))
	} else {
		listener, err = net.Listen("tcp", *listen)
	}
	if err != nil {
		return err
	}
	log.Printf("accepting uploads for bucket %s on %s", s.bucket, listener.Addr())
	return http.Serve(listener, s)
}

func readSecret(file string) (string, error) {
	if file == "" {
		return "", errors.New("-secret-key-file and -token-file are required")
	}
	data, err := os.ReadFile(file)
	if err != nil {
		return "", err
	}
	secret := strings.TrimSpace(string(data))
	if secret == "" {
		return "", fmt.Errorf("%s is empty", file)
	}
	return secret, nil
}

func (s *server) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	var err error
	switch p := r.URL.Path; {
	case strings.HasPrefix(p, "/_api/"):
		err = s.serveAPI(w, r, strings.TrimPrefix(p, "/_api/"))
	case strings.HasPrefix(p, "/_view/"):
		err = s.serveView(w, r, strings.TrimPrefix(p, "/_view/"))
	case strings.HasPrefix(p, "/_latest/"):
		err = s.serveLatest(w, r, strings.TrimPrefix(p, "/_latest/"))
	case p == "/_bridge.js":
		w.Header().Set("Content-Type", "text/javascript; charset=utf-8")
		w.Header().Set("Cache-Control", "no-cache")
		io.WriteString(w, strings.Replace(bridgeJS, `"__APP_HOST__"`, strconv.Quote(s.appHost), 1))
	case strings.HasPrefix(p, "/_upload/"):
		err = s.serveAgent(w, r, strings.TrimPrefix(p, "/_upload/"))
	default:
		err = errStatus(http.StatusNotFound, "not found")
	}
	if err != nil {
		var status *statusError
		if !errors.As(err, &status) {
			log.Printf("%s %s: %v", r.Method, r.URL.Path, err)
			status = &statusError{http.StatusInternalServerError, "internal error"}
		}
		http.Error(w, status.message, status.status)
	}
}

// serveAgent answers requests carrying the bearer token, from Agent Vault.
func (s *server) serveAgent(w http.ResponseWriter, r *http.Request, rest string) error {
	token, ok := strings.CutPrefix(r.Header.Get("Authorization"), "Bearer ")
	if !ok || subtle.ConstantTimeCompare([]byte(token), []byte(s.token)) != 1 {
		return errStatus(http.StatusUnauthorized, "invalid or missing bearer token")
	}
	if rest == "" && r.Method == http.MethodGet {
		return s.list(w)
	}
	id, tail, _ := strings.Cut(rest, "/")
	if !validID.MatchString(id) {
		return errStatus(http.StatusBadRequest, "invalid path")
	}
	parts := strings.Split(tail, "/")
	switch {
	case tail == "" && r.Method == http.MethodGet:
		state, err := s.load(id)
		if err != nil {
			return err
		}
		return writeJSON(w, s.present(state))
	case strings.HasPrefix(tail, "@"):
		n, err := strconv.Atoi(strings.TrimPrefix(parts[0], "@"))
		key := id + "/" + tail
		if err != nil || n < 1 || len(parts) < 2 || !validKey(key) {
			return errStatus(http.StatusBadRequest, "invalid path")
		}
		switch r.Method {
		case http.MethodPut:
			return s.upload(w, r, id, n, key)
		case http.MethodGet:
			return s.download(w, r, key)
		}
	case tail == "versions" && r.Method == http.MethodPost:
		var body struct {
			Base int `json:"base"`
		}
		if err := readJSON(r, &body); err != nil {
			return err
		}
		return s.reserve(w, id, body.Base)
	case len(parts) == 3 && parts[0] == "versions" && parts[2] == "commit" && r.Method == http.MethodPost:
		n, err := strconv.Atoi(parts[1])
		if err != nil {
			return errStatus(http.StatusBadRequest, "invalid version %q", parts[1])
		}
		return s.commit(w, r, id, n)
	case len(parts) == 3 && parts[0] == "threads" && r.Method == http.MethodPost:
		return s.changeThread(w, r, id, parts[1], parts[2], "agent")
	}
	return errStatus(http.StatusNotFound, "unknown request %s %s", r.Method, r.URL.Path)
}

// serveAPI answers the toolbar. nginx sets X-Webauth-Login from the viewer's
// Tailscale identity on every /_api/ request, replacing any the client sent.
func (s *server) serveAPI(w http.ResponseWriter, r *http.Request, rest string) error {
	login := r.Header.Get("X-Webauth-Login")
	if login == "" {
		return errStatus(http.StatusUnauthorized, "comments need a Tailscale login")
	}
	id, tail, _ := strings.Cut(rest, "/")
	if !validID.MatchString(id) {
		return errStatus(http.StatusNotFound, "no artifact %s", id)
	}
	if r.Method == http.MethodGet && tail == "" {
		state, err := s.load(id)
		if err != nil {
			return err
		}
		return writeJSON(w, s.present(state))
	}
	if r.Method != http.MethodPost {
		return errStatus(http.StatusMethodNotAllowed, "only GET and POST")
	}
	// The login comes with every request from this machine, whichever page sent
	// it. A JSON body needs a CORS preflight, which is never answered, and the
	// Origin check refuses pages on other sites, the raw one included.
	contentType, _, _ := mime.ParseMediaType(r.Header.Get("Content-Type"))
	origin, err := url.Parse(r.Header.Get("Origin"))
	if contentType != "application/json" || err != nil || origin.Host != s.appHost {
		return errStatus(http.StatusForbidden, "cross-site request refused")
	}
	parts := strings.Split(tail, "/")
	switch {
	case tail == "threads":
		var body struct {
			Version int            `json:"version"`
			Anchor  map[string]any `json:"anchor"`
			Text    string         `json:"text"`
			ToAgent bool           `json:"to_agent"`
		}
		if err := readJSON(r, &body); err != nil {
			return err
		}
		if strings.TrimSpace(body.Text) == "" {
			return errStatus(http.StatusBadRequest, "a comment needs text")
		}
		var created thread
		_, err := s.update(id, false, func(state *artifactState) error {
			if !slices.ContainsFunc(state.Versions, func(v version) bool { return v.N == body.Version }) {
				return errStatus(http.StatusBadRequest, "no version %d", body.Version)
			}
			now := timestamp()
			created = thread{
				ID: randomHex(4), Version: body.Version, Anchor: body.Anchor, AttachedTo: attachedTo(body.Anchor),
				SentToClaude: body.ToAgent,
				Comments:     []comment{{ID: randomHex(4), Author: login, Text: body.Text, CreatedAt: now, ToClaude: body.ToAgent}},
			}
			state.Threads = append(state.Threads, created)
			return nil
		})
		if err != nil {
			return err
		}
		return writeJSON(w, created)
	case len(parts) == 3 && parts[0] == "threads":
		return s.changeThread(w, r, id, parts[1], parts[2], login)
	}
	return errStatus(http.StatusNotFound, "unknown request %s %s", r.Method, r.URL.Path)
}

// changeThread adds a comment to a thread ("comments") or resolves it
// ("resolve", with an optional closing comment).
func (s *server) changeThread(w http.ResponseWriter, r *http.Request, id, threadID, action, author string) error {
	var body struct {
		Text    string `json:"text"`
		ToAgent bool   `json:"to_agent"`
	}
	if err := readJSON(r, &body); err != nil {
		return err
	}
	if action != "comments" && action != "resolve" {
		return errStatus(http.StatusNotFound, "unknown request %s %s", r.Method, r.URL.Path)
	}
	if action == "comments" && strings.TrimSpace(body.Text) == "" {
		return errStatus(http.StatusBadRequest, "a comment needs text")
	}
	var changed thread
	_, err := s.update(id, false, func(state *artifactState) error {
		index := slices.IndexFunc(state.Threads, func(t thread) bool { return t.ID == threadID })
		if index < 0 {
			return errStatus(http.StatusNotFound, "no thread %s", threadID)
		}
		t := &state.Threads[index]
		now := timestamp()
		if strings.TrimSpace(body.Text) != "" {
			t.Comments = append(t.Comments, comment{ID: randomHex(4), Author: author, Text: body.Text, CreatedAt: now, ToClaude: body.ToAgent})
			t.SentToClaude = t.SentToClaude || body.ToAgent
		}
		if action == "resolve" {
			t.Resolved, t.ResolvedAt = true, now
		}
		changed = *t
		return nil
	})
	if err != nil {
		return err
	}
	return writeJSON(w, changed)
}

// serveView answers the wrapper page for /<id>/<path>?v=<n> on the artifacts
// site: the toolbar, around an iframe of that page on the raw site.
func (s *server) serveView(w http.ResponseWriter, r *http.Request, rest string) error {
	id, page, _ := strings.Cut(rest, "/")
	if !validID.MatchString(id) {
		return errStatus(http.StatusNotFound, "no artifact %s", id)
	}
	state, err := s.load(id)
	if err != nil {
		return err
	}
	state = s.present(state)
	if state.Latest == 0 || state.Versions[len(state.Versions)-1].Expired {
		return errStatus(http.StatusNotFound, "no artifact %s", id)
	}
	w.Header().Set("Content-Type", "text/html; charset=utf-8")
	w.Header().Set("X-Frame-Options", "DENY")
	w.Header().Set("Cache-Control", "no-cache")
	return wrapperPage.Execute(w, map[string]any{
		"ID": id,
		"Config": map[string]any{
			"id": id, "path": page, "latest": state.Latest,
			"appHost": s.appHost, "rawHost": s.rawHost,
		},
	})
}

// serveLatest redirects the raw site's /<id>/<path> to the latest version's.
func (s *server) serveLatest(w http.ResponseWriter, r *http.Request, rest string) error {
	id, page, _ := strings.Cut(rest, "/")
	if !validID.MatchString(id) {
		return errStatus(http.StatusNotFound, "no artifact %s", id)
	}
	state, err := s.load(id)
	if err != nil {
		return err
	}
	if state.Latest == 0 {
		return errStatus(http.StatusNotFound, "no artifact %s", id)
	}
	target := url.URL{Path: fmt.Sprintf("/%s/@%d/%s", id, state.Latest, page), RawQuery: r.URL.RawQuery}
	w.Header().Set("Cache-Control", "no-cache")
	http.Redirect(w, r, target.String(), http.StatusFound)
	return nil
}

// reserve hands out the next version number if base is still the latest, as
// claude's baseVersion does. A base of 0 creates the artifact.
func (s *server) reserve(w http.ResponseWriter, id string, base int) error {
	var n int
	_, err := s.update(id, true, func(state *artifactState) error {
		if state.Latest != base {
			return errStatus(http.StatusConflict, "artifact %s is at version %d, not %d; publish again", id, state.Latest, base)
		}
		state.Reserved++
		n = state.Reserved
		state.Pending[n] = base
		return nil
	})
	if err != nil {
		return err
	}
	return writeJSON(w, map[string]int{"version": n})
}

// commit makes an uploaded version the latest, with the files the bucket holds for it.
func (s *server) commit(w http.ResponseWriter, r *http.Request, id string, n int) error {
	files, err := s.listObjects(r, fmt.Sprintf("%s/@%d/", id, n))
	if err != nil {
		return err
	}
	_, err = s.update(id, false, func(state *artifactState) error {
		base, ok := state.Pending[n]
		if !ok {
			return errStatus(http.StatusConflict, "version %d of %s isn't open", n, id)
		}
		if base != state.Latest {
			return errStatus(http.StatusConflict, "artifact %s is now at version %d; publish again", id, state.Latest)
		}
		if len(files) == 0 {
			return errStatus(http.StatusBadRequest, "version %d of %s has no files", n, id)
		}
		state.Versions = append(state.Versions, version{N: n, At: timestamp(), Files: files})
		state.Latest = n
		delete(state.Pending, n)
		return nil
	})
	if err != nil {
		return err
	}
	return writeJSON(w, map[string]int{"version": n})
}

// upload streams a file of a reserved, uncommitted version to the bucket.
func (s *server) upload(w http.ResponseWriter, r *http.Request, id string, n int, key string) error {
	state, err := s.load(id)
	if err != nil {
		return err
	}
	if _, ok := state.Pending[n]; !ok {
		return errStatus(http.StatusConflict, "version %d of %s isn't open for uploads", n, id)
	}
	if r.ContentLength < 0 {
		return errStatus(http.StatusLengthRequired, "Content-Length is required")
	}
	if r.ContentLength > s.maxSize {
		return errStatus(http.StatusRequestEntityTooLarge, "file is larger than %d bytes", s.maxSize)
	}
	contentType := mime.TypeByExtension(path.Ext(key))
	if contentType == "" {
		contentType = r.Header.Get("Content-Type")
	}
	if contentType == "" {
		contentType = "application/octet-stream"
	}
	request, err := s.storageRequest(r, http.MethodPut, key, "", r.Body)
	if err != nil {
		return err
	}
	request.ContentLength = r.ContentLength
	if r.ContentLength == 0 {
		request.Body = http.NoBody
	}
	request.Header.Set("Content-Type", contentType)
	request.Header.Set("X-Amz-Content-Sha256", "UNSIGNED-PAYLOAD")
	sign(request, s.accessKey, s.secretKey, s.region, time.Now())
	response, err := s.client.Do(request)
	if err != nil {
		log.Printf("PUT %s: %v", key, err)
		return errStatus(http.StatusBadGateway, "storage unavailable")
	}
	defer response.Body.Close()
	if response.StatusCode/100 != 2 {
		message, _ := io.ReadAll(io.LimitReader(response.Body, 4096))
		log.Printf("PUT %s: storage answered %s: %s", key, response.Status, message)
		return errStatus(http.StatusBadGateway, "storage rejected the upload: %s", response.Status)
	}
	log.Printf("stored %s (%d bytes)", key, r.ContentLength)
	w.WriteHeader(http.StatusCreated)
	return nil
}

// download streams a file from the bucket, for `artifact pull`.
func (s *server) download(w http.ResponseWriter, r *http.Request, key string) error {
	request, err := s.storageRequest(r, http.MethodGet, key, "", nil)
	if err != nil {
		return err
	}
	request.Header.Set("X-Amz-Content-Sha256", emptySHA256)
	sign(request, s.accessKey, s.secretKey, s.region, time.Now())
	response, err := s.client.Do(request)
	if err != nil {
		return errStatus(http.StatusBadGateway, "storage unavailable")
	}
	defer response.Body.Close()
	if response.StatusCode != http.StatusOK {
		return errStatus(response.StatusCode, "storage answered %s", response.Status)
	}
	w.Header().Set("Content-Type", response.Header.Get("Content-Type"))
	io.Copy(w, response.Body)
	return nil
}

const emptySHA256 = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"

func (s *server) storageRequest(r *http.Request, method, key, query string, body io.Reader) (*http.Request, error) {
	target := *s.endpoint
	target.Path = "/" + s.bucket + "/" + key
	target.RawPath = "/" + escapePath(s.bucket+"/"+key)
	target.RawQuery = query
	if key == "" {
		target.Path, target.RawPath = "/"+s.bucket, ""
	}
	return http.NewRequestWithContext(r.Context(), method, target.String(), body)
}

// listObjects lists the bucket's files under prefix with the server's key,
// with paths relative to it; anonymous listing stays disabled.
func (s *server) listObjects(r *http.Request, prefix string) ([]listedFile, error) {
	var files []listedFile
	continuation := ""
	for {
		query := url.Values{"list-type": {"2"}, "prefix": {prefix}}
		if continuation != "" {
			query.Set("continuation-token", continuation)
		}
		// SigV4 signs the query with spaces as %20.
		request, err := s.storageRequest(r, http.MethodGet, "", strings.ReplaceAll(query.Encode(), "+", "%20"), nil)
		if err != nil {
			return nil, err
		}
		request.Header.Set("X-Amz-Content-Sha256", emptySHA256)
		sign(request, s.accessKey, s.secretKey, s.region, time.Now())
		response, err := s.client.Do(request)
		if err != nil {
			log.Printf("list: %v", err)
			return nil, errStatus(http.StatusBadGateway, "storage unavailable")
		}
		var page struct {
			Contents []struct {
				Key          string
				Size         int64
				LastModified string
			}
			IsTruncated           bool
			NextContinuationToken string
		}
		if response.StatusCode != http.StatusOK {
			message, _ := io.ReadAll(io.LimitReader(response.Body, 4096))
			response.Body.Close()
			log.Printf("list: storage answered %s: %s", response.Status, message)
			return nil, errStatus(http.StatusBadGateway, "storage refused the listing: %s", response.Status)
		}
		err = xml.NewDecoder(response.Body).Decode(&page)
		response.Body.Close()
		if err != nil {
			log.Printf("list: %v", err)
			return nil, errStatus(http.StatusBadGateway, "storage answered an unreadable listing")
		}
		for _, object := range page.Contents {
			if file, ok := strings.CutPrefix(object.Key, prefix); ok && validKey(object.Key) {
				files = append(files, listedFile{Path: file, Size: object.Size, Modified: object.LastModified})
			}
		}
		if !page.IsTruncated || page.NextContinuationToken == "" {
			return files, nil
		}
		continuation = page.NextContinuationToken
	}
}

// list answers every artifact whose latest version hasn't expired, with that
// version's files, most recently published first.
func (s *server) list(w http.ResponseWriter) error {
	entries, err := os.ReadDir(s.stateDir)
	if err != nil {
		return err
	}
	artifacts := []listedArtifact{}
	for _, entry := range entries {
		id, ok := strings.CutSuffix(entry.Name(), ".json")
		if !ok || !validID.MatchString(id) {
			continue
		}
		state, err := s.load(id)
		if err != nil {
			return err
		}
		state = s.present(state)
		if state.Latest == 0 || state.Versions[len(state.Versions)-1].Expired {
			continue
		}
		latest := state.Versions[len(state.Versions)-1]
		artifacts = append(artifacts, listedArtifact{ID: id, Updated: latest.At, Version: latest.N, Files: latest.Files})
	}
	slices.SortFunc(artifacts, func(a, b listedArtifact) int { return strings.Compare(b.Updated, a.Updated) })
	return writeJSON(w, artifacts)
}

func (s *server) stateFile(id string) string {
	return filepath.Join(s.stateDir, id+".json")
}

func (s *server) load(id string) (*artifactState, error) {
	data, err := os.ReadFile(s.stateFile(id))
	if errors.Is(err, fs.ErrNotExist) {
		return nil, errStatus(http.StatusNotFound, "no artifact %s", id)
	}
	if err != nil {
		return nil, err
	}
	var state artifactState
	if err := json.Unmarshal(data, &state); err != nil {
		return nil, fmt.Errorf("%s: %w", s.stateFile(id), err)
	}
	if state.Pending == nil {
		state.Pending = map[int]int{}
	}
	return &state, nil
}

// update changes an artifact's state and saves it, replacing the file whole
// so readers never see half of it. create starts a missing artifact.
func (s *server) update(id string, create bool, change func(*artifactState) error) (*artifactState, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	state, err := s.load(id)
	var missing *statusError
	if create && errors.As(err, &missing) && missing.status == http.StatusNotFound {
		state, err = &artifactState{ID: id, Pending: map[int]int{}, Versions: []version{}, Threads: []thread{}}, nil
	}
	if err != nil {
		return nil, err
	}
	if err := change(state); err != nil {
		return nil, err
	}
	data, err := json.MarshalIndent(state, "", "  ")
	if err != nil {
		return nil, err
	}
	temporary := s.stateFile(id) + ".tmp"
	if err := os.WriteFile(temporary, data, 0o600); err != nil {
		return nil, err
	}
	return state, os.Rename(temporary, s.stateFile(id))
}

// present marks the versions the bucket has expired and leaves out pending ones.
func (s *server) present(state *artifactState) *artifactState {
	shown := *state
	shown.Pending = nil
	shown.Versions = slices.Clone(state.Versions)
	for index, v := range shown.Versions {
		at, err := time.Parse(time.RFC3339, v.At)
		shown.Versions[index].Expired = err == nil && time.Since(at) > s.expire
	}
	return &shown
}

func readJSON(r *http.Request, value any) error {
	if err := json.NewDecoder(http.MaxBytesReader(nil, r.Body, 64<<10)).Decode(value); err != nil && !errors.Is(err, io.EOF) {
		return errStatus(http.StatusBadRequest, "invalid JSON: %v", err)
	}
	return nil
}

func writeJSON(w http.ResponseWriter, value any) error {
	w.Header().Set("Content-Type", "application/json")
	w.Header().Set("Cache-Control", "no-store")
	return json.NewEncoder(w).Encode(value)
}

func timestamp() string {
	return time.Now().UTC().Format(time.RFC3339)
}

func randomHex(size int) string {
	data := make([]byte, size)
	rand.Read(data)
	return hex.EncodeToString(data)
}
