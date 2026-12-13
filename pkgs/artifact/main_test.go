package main

import (
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"maps"
	"net"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"
)

// The GET Object example from AWS's Signature Version 4 documentation for S3.
func TestSignMatchesAWSExample(t *testing.T) {
	request, _ := http.NewRequest(http.MethodGet, "https://examplebucket.s3.amazonaws.com/test.txt", nil)
	request.Header.Set("Range", "bytes=0-9")
	request.Header.Set("X-Amz-Content-Sha256", "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
	sign(request, "AKIAIOSFODNN7EXAMPLE", "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY", "us-east-1",
		time.Date(2013, 5, 24, 0, 0, 0, 0, time.UTC))
	want := "AWS4-HMAC-SHA256 Credential=AKIAIOSFODNN7EXAMPLE/20130524/us-east-1/s3/aws4_request, " +
		"SignedHeaders=host;range;x-amz-content-sha256;x-amz-date, " +
		"Signature=f0e8bdb87c964420e857bd35b5d6ed310bd44f0170aba48dd91039c6036bdb41"
	if got := request.Header.Get("Authorization"); got != want {
		t.Fatalf("Authorization:\n got %s\nwant %s", got, want)
	}
}

func TestValidKey(t *testing.T) {
	for key, want := range map[string]bool{
		"report-1a2b3c4d/index.html":   true,
		"report-1a2b3c4d/a b/c.css":    true,
		"":                             false,
		"notes/index.html":             false,
		"report-1a2b3c4d":              false,
		"report-1a2b3c4d/":             false,
		"/report-1a2b3c4d/index.html":  false,
		"report-1a2b3c4d//index.html":  false,
		"report-1a2b3c4d/../secret":    false,
		"report-1a2b3c4d/./index.html": false,
		"report-1a2b3c4d/a\\b":         false,
		"report-1a2b3c4d/a\nb":         false,
	} {
		if got := validKey(key); got != want {
			t.Errorf("validKey(%q) = %v, want %v", key, got, want)
		}
	}
}

func TestEscapePath(t *testing.T) {
	if got, want := escapePath("a b/c+d!.html"), "a%20b/c%2Bd%21.html"; got != want {
		t.Fatalf("escapePath = %q, want %q", got, want)
	}
}

func TestNewID(t *testing.T) {
	id := newID("/tmp/Q3 Report (final).html")
	if !strings.HasPrefix(id, "q3-report-final-") || !validID.MatchString(id) {
		t.Fatalf("newID = %q", id)
	}
	if id := newID("/tmp/.html"); !strings.HasPrefix(id, "artifact-") {
		t.Fatalf("newID for an empty name = %q", id)
	}
	if id := newID(strings.Repeat("long name ", 10)); !validID.MatchString(id) {
		t.Fatalf("newID for a long name = %q", id)
	}
}

func captureStdout(t *testing.T, f func() error) (string, error) {
	t.Helper()
	read, write, _ := os.Pipe()
	saved := os.Stdout
	os.Stdout = write
	err := f()
	os.Stdout = saved
	write.Close()
	out, _ := io.ReadAll(read)
	return string(out), err
}

func writeFiles(t *testing.T, root string, files map[string]string) {
	t.Helper()
	for name, content := range files {
		file := filepath.Join(root, filepath.FromSlash(name))
		os.MkdirAll(filepath.Dir(file), 0o755)
		if err := os.WriteFile(file, []byte(content), 0o644); err != nil {
			t.Fatal(err)
		}
	}
}

// fakeClaude stands in for claude.ai's Artifacts API, OAuth token endpoint and
// content host, recording requests.
type fakeClaude struct {
	t        *testing.T
	mu       sync.Mutex
	requests []string
	deploys  []map[string]any
	refresh  int
	// accepted is the access token the API takes; others answer 401.
	accepted string
	threads  []any
	version  string
	files    map[string]string
	server   *httptest.Server
}

const fakeSlug = "0b5c9d3e-1a2b-4c3d-8e9f-0123456789ab"

func newFakeClaude(t *testing.T) *fakeClaude {
	f := &fakeClaude{t: t, accepted: "access-1", version: "v1",
		files: map[string]string{"index.html": "<h1>hi</h1>", "sub/a.css": "body{}"}}
	f.server = httptest.NewServer(http.HandlerFunc(f.serve))
	t.Cleanup(f.server.Close)
	saved := []string{claudeAPI, claudeTokenURL, claudeContentHost}
	claudeAPI, claudeTokenURL, claudeContentHost = f.server.URL, f.server.URL+"/oauth/token", f.server.URL+"/content/%s"
	t.Cleanup(func() { claudeAPI, claudeTokenURL, claudeContentHost = saved[0], saved[1], saved[2] })
	t.Setenv("XDG_STATE_HOME", t.TempDir())
	t.Setenv("ARTIFACT_BACKEND", "claude")
	return f
}

func (f *fakeClaude) login(expiresAt int64) {
	file, _ := claudeCredentialsFile()
	if err := writeClaudeCredentials(file, &claudeCredentials{AccessToken: "access-1", RefreshToken: "refresh-1", ExpiresAt: expiresAt}); err != nil {
		f.t.Fatal(err)
	}
}

func (f *fakeClaude) serve(w http.ResponseWriter, r *http.Request) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.requests = append(f.requests, r.Method+" "+r.URL.Path)
	reply := func(value any) { json.NewEncoder(w).Encode(value) }
	var body map[string]any
	json.NewDecoder(r.Body).Decode(&body)
	if r.URL.Path == "/unavailable" {
		http.Error(w, "down", http.StatusServiceUnavailable)
		return
	}
	if r.URL.Path == "/oauth/token" {
		f.refresh++
		if body["refresh_token"] != "refresh-1" || body["client_id"] != claudeClientID {
			http.Error(w, `{"error":"invalid_grant"}`, http.StatusBadRequest)
			return
		}
		reply(map[string]any{"access_token": f.accepted, "refresh_token": "refresh-2", "expires_in": 3600})
		return
	}
	if strings.HasPrefix(r.URL.Path, "/content/") {
		if r.Header.Get("Authorization") != "" || r.URL.Query().Get("__frame_t") != "asset-token" {
			http.Error(w, "bad token", http.StatusForbidden)
			return
		}
		key := strings.TrimPrefix(r.URL.Path, "/content/"+fakeSlug+"/_f/"+f.version+"/_src/")
		content, ok := f.files[key]
		if !ok {
			http.NotFound(w, r)
			return
		}
		io.WriteString(w, content)
		return
	}
	if r.Header.Get("Authorization") != "Bearer "+f.accepted || r.Header.Get("anthropic-beta") != "oauth-2025-04-20" {
		w.WriteHeader(http.StatusUnauthorized)
		return
	}
	switch {
	case r.URL.Path == "/api/frame/deploy/direct":
		f.deploys = append(f.deploys, body)
		reply(map[string]any{"slug": fakeSlug, "version": "v2"})
	case r.URL.Path == "/api/frame/"+fakeSlug:
		var files []any
		for path, content := range f.files {
			sum := sha256.Sum256([]byte(content))
			files = append(files, map[string]any{"path": path, "sha256": hex.EncodeToString(sum[:])})
		}
		reply(map[string]any{"ver": f.version, "assetToken": "asset-token", "files": files})
	case r.URL.Path == "/api/frame/artifacts":
		rel, token := r.URL.Query().Get("rel"), r.URL.Query().Get("page_token")
		switch {
		case rel == "mine" && token == "":
			reply(map[string]any{"artifacts": []any{map[string]any{"id": "a1", "title": "One", "updated_at": "2026-11-02"}}, "next_page_token": "t2"})
		case rel == "mine":
			reply(map[string]any{"artifacts": []any{map[string]any{"id": "a2", "title": "Two", "created_at": "2026-11-01"}}})
		default:
			reply(map[string]any{"artifacts": []any{map[string]any{"id": "a3", "title": "Theirs", "updated_at": "2026-11-03"}, map[string]any{"id": "a1"}}})
		}
	case r.URL.Path == "/api/frame/comments/"+fakeSlug:
		reply(map[string]any{"threads": f.threads, "names": map[string]string{"u1": "Ada"}})
	default:
		http.NotFound(w, r)
	}
}

func TestClaudeSlug(t *testing.T) {
	for input, want := range map[string]string{
		fakeSlug: fakeSlug,
		"https://claude.ai/code/artifact/" + fakeSlug: fakeSlug,
		"https://claude.ai/artifact/1111111111111111": "00000000-0000-0000-0000-000000000000",
		"https://claude.ai/artifact/111111111111111z": "00000000-0000-0000-0000-000000000039",
	} {
		if got, err := claudeSlug(input); err != nil || got != want {
			t.Errorf("claudeSlug(%q) = %q, %v; want %q", input, got, err, want)
		}
	}
	if _, err := claudeSlug("report-1a2b3c4d"); err == nil {
		t.Error("claudeSlug accepted an s3 ID")
	}
}

func TestClaudeNotLoggedIn(t *testing.T) {
	newFakeClaude(t)
	_, err := captureStdout(t, func() error { return list(nil) })
	if !errors.Is(err, errLogin) || err.Error() != "Could not upload. Please log in to Claude using: artifact -claude-login" {
		t.Fatalf("list without a login: %v", err)
	}
}

func TestClaudeRefresh(t *testing.T) {
	f := newFakeClaude(t)
	f.login(time.Now().Add(-time.Hour).UnixMilli())
	f.accepted = "access-2"
	if _, err := claudeList(); err != nil {
		t.Fatal(err)
	}
	file, _ := claudeCredentialsFile()
	info, err := os.Stat(file)
	if err != nil || info.Mode().Perm() != 0o600 {
		t.Fatalf("credentials file: %v %v", info.Mode(), err)
	}
	creds, _ := readClaudeCredentials(file)
	if creds.AccessToken != "access-2" || creds.RefreshToken != "refresh-2" || f.refresh != 1 {
		t.Fatalf("after refresh: %+v, %d refreshes", creds, f.refresh)
	}

	// A token the server rejects is refreshed once.
	f.login(time.Now().Add(time.Hour).UnixMilli())
	f.accepted = "access-3"
	if _, err := claudeList(); err != nil || f.refresh != 2 {
		t.Fatalf("after a 401: %v, %d refreshes", err, f.refresh)
	}

	// An outage at the token endpoint is not a lost login.
	saved := claudeTokenURL
	claudeTokenURL = f.server.URL + "/unavailable"
	writeClaudeCredentials(file, &claudeCredentials{AccessToken: "old", RefreshToken: "refresh-1", ExpiresAt: 1})
	if _, err := claudeList(); err == nil || errors.Is(err, errLogin) {
		t.Fatalf("token endpoint outage: %v", err)
	}
	claudeTokenURL = saved

	// A refused refresh means logging in again.
	writeClaudeCredentials(file, &claudeCredentials{AccessToken: "old", RefreshToken: "revoked", ExpiresAt: 1})
	if _, err := claudeList(); !errors.Is(err, errLogin) {
		t.Fatalf("refused refresh: %v", err)
	}
}

func TestClaudeNetworkErrorIsReported(t *testing.T) {
	f := newFakeClaude(t)
	f.login(time.Now().Add(time.Hour).UnixMilli())
	claudeAPI = "http://127.0.0.1:1"
	_, err := claudeList()
	if err == nil || errors.Is(err, errLogin) || !strings.Contains(err.Error(), "network error") {
		t.Fatalf("network failure: %v", err)
	}
}

func TestClaudePublishAndUpdate(t *testing.T) {
	f := newFakeClaude(t)
	f.login(time.Now().Add(time.Hour).UnixMilli())
	root := t.TempDir()
	writeFiles(t, root, map[string]string{
		"index.html": "<title>My Report</title>", "sub/app.js": "1", "logo.png": "\x89PNG",
		".env": "secret", ".git/config": "secret",
	})
	out, err := captureStdout(t, func() error { return publish([]string{root}) })
	if err != nil || out != "https://claude.ai/code/artifact/"+fakeSlug+"\n" {
		t.Fatalf("publish: %q, %v", out, err)
	}
	deploy := f.deploys[0]
	manifest := deploy["manifest"].(map[string]any)
	if got := slices.Sorted(maps.Keys(manifest)); !slices.Equal(got, []string{"index.html", "logo.png", "sub/app.js"}) {
		t.Fatalf("manifest paths: %v", got)
	}
	if png := manifest["logo.png"].(map[string]any); png["content"] != base64.StdEncoding.EncodeToString([]byte("\x89PNG")) || png["contentType"] != "image/png" {
		t.Fatalf("binary file: %v", png)
	}
	if deploy["title"] != "My Report" || deploy["mode"] != "replace" || deploy["slug"] != nil {
		t.Fatalf("deploy body: %v", deploy)
	}
	// -id updates in place on top of the live version.
	out, err = captureStdout(t, func() error { return publish([]string{"-id", "https://claude.ai/code/artifact/" + fakeSlug, root}) })
	if err != nil || !strings.Contains(out, fakeSlug) {
		t.Fatalf("publish -id: %q, %v", out, err)
	}
	if deploy := f.deploys[1]; deploy["slug"] != fakeSlug || deploy["baseVersion"] != "v1" {
		t.Fatalf("update: %v", deploy)
	}
}

func TestClaudePublishLimits(t *testing.T) {
	f := newFakeClaude(t)
	f.login(time.Now().Add(time.Hour).UnixMilli())
	for files, want := range map[string]map[string]string{
		"top-level index.html":             {"sub/index.html": "x"},
		`don't serve files of type ".exe"`: {"index.html": "x", "tool.exe": "x"},
		"only as UTF-8":                    {"index.html": "\xff\xfe"},
	} {
		root := t.TempDir()
		writeFiles(t, root, want)
		_, err := captureStdout(t, func() error { return publish([]string{root}) })
		if err == nil || !strings.Contains(err.Error(), files) {
			t.Errorf("publish %v: %v, want %q", want, err, files)
		}
	}
	if len(f.deploys) != 0 {
		t.Fatal("published despite a limit")
	}
}

func TestClaudePull(t *testing.T) {
	f := newFakeClaude(t)
	f.login(time.Now().Add(time.Hour).UnixMilli())
	dest := filepath.Join(t.TempDir(), "out")
	if _, err := captureStdout(t, func() error { return pull([]string{fakeSlug, dest}) }); err != nil {
		t.Fatal(err)
	}
	if data, _ := os.ReadFile(filepath.Join(dest, "sub", "a.css")); string(data) != "body{}" {
		t.Fatalf("pulled sub/a.css: %q", data)
	}
	if err := pullFiles(dest, []string{"x"}, nil); err == nil || !strings.Contains(err.Error(), "not empty") {
		t.Fatalf("pull into a non-empty directory: %v", err)
	}
	// A failed download writes nothing, so the pull can be retried.
	failed := filepath.Join(t.TempDir(), "failed")
	if err := pullFiles(failed, []string{"index.html", "missing.css"}, func(key string) ([]byte, error) {
		if key == "missing.css" {
			return nil, errors.New("gone")
		}
		return []byte("x"), nil
	}); err == nil {
		t.Fatal("pull with a failed download succeeded")
	}
	if entries, _ := os.ReadDir(failed); len(entries) != 0 {
		t.Fatalf("a failed pull left %v", entries)
	}
	f.files = map[string]string{"../escape": "x"}
	if _, err := captureStdout(t, func() error { return pull([]string{fakeSlug, t.TempDir()}) }); err == nil || !strings.Contains(err.Error(), "unsafe") {
		t.Fatalf("pull with an unsafe path: %v", err)
	}
}

func TestClaudeList(t *testing.T) {
	f := newFakeClaude(t)
	f.login(time.Now().Add(time.Hour).UnixMilli())
	out, err := captureStdout(t, func() error { return list([]string{"--json"}) })
	if err != nil {
		t.Fatal(err)
	}
	var rows []listedArtifact
	json.Unmarshal([]byte(out), &rows)
	var got []string
	for _, row := range rows {
		got = append(got, row.ID+" "+row.Owner+" "+row.Updated)
	}
	want := []string{"a1 me 2026-11-02", "a2 me 2026-11-01", "a3 shared with me 2026-11-03"}
	if !slices.Equal(got, want) {
		t.Fatalf("list: %q", got)
	}
}

func fakeThread(id, resolvedAt string, comments ...map[string]any) map[string]any {
	return map[string]any{"id": id, "resolved_at": resolvedAt, "anchor": map[string]any{"label": "the chart"}, "comments": comments}
}

func TestClaudeCommentsList(t *testing.T) {
	f := newFakeClaude(t)
	f.login(time.Now().Add(time.Hour).UnixMilli())
	f.threads = []any{
		fakeThread("t1", "", map[string]any{"id": "c1", "author": map[string]any{"account": "u1"}, "text": "fix this", "created_at": "2026-11-01T10:00:00Z", "to_claude_at": "2026-11-01T10:00:00Z"}),
		fakeThread("t2", "2026-11-02T00:00:00Z", map[string]any{"id": "c2", "author": map[string]any{"role": "assistant"}, "text": "done"}),
	}
	out, err := captureStdout(t, func() error { return comments([]string{"list", fakeSlug, "--json"}) })
	if err != nil {
		t.Fatal(err)
	}
	var threads []thread
	json.Unmarshal([]byte(out), &threads)
	if len(threads) != 1 || threads[0].ID != "t1" || threads[0].AttachedTo != "the chart" {
		t.Fatalf("open threads: %+v", threads)
	}
	if c := threads[0].Comments[0]; c.Author != "Ada" || c.Text != "fix this" || !c.ToClaude || c.CreatedAt == "" {
		t.Fatalf("comment: %+v", c)
	}
	out, _ = captureStdout(t, func() error { return comments([]string{"list", "-all", fakeSlug}) })
	if !strings.Contains(out, "thread t2  resolved") || !strings.Contains(out, "Claude: done") || !strings.Contains(out, "on the chart") {
		t.Fatalf("all threads:\n%s", out)
	}
}

func TestClaudeWatch(t *testing.T) {
	f := newFakeClaude(t)
	f.login(time.Now().Add(time.Hour).UnixMilli())
	f.threads = []any{fakeThread("t1", "", map[string]any{"id": "old", "author": map[string]any{"account": "u1"}, "text": "before"})}
	go func() {
		time.Sleep(30 * time.Millisecond)
		f.mu.Lock()
		f.version = "v2"
		f.threads = []any{fakeThread("t1", "2026-11-03T00:00:00Z",
			map[string]any{"id": "old", "author": map[string]any{"account": "u1"}, "text": "before"},
			map[string]any{"id": "new", "author": map[string]any{"account": "u1"}, "text": "after", "to_claude_at": "x"})}
		f.mu.Unlock()
	}()
	out, err := captureStdout(t, func() error {
		return claudeWatch(t.Context(), fakeSlug, 10*time.Millisecond, 3, true, true)
	})
	if err != nil {
		t.Fatal(err)
	}
	lines := strings.Split(strings.TrimSpace(out), "\n")
	want := []string{
		`{"event":"version","version":"v2","previous":"v1"}`,
		`{"event":"comment","thread":"t1","comment":"new","author":"Ada","text":"after","to_claude":true,"attached_to":"the chart"}`,
		`{"event":"resolved","thread":"t1","at":"2026-11-03T00:00:00Z"}`,
	}
	if !slices.Equal(lines, want) {
		t.Fatalf("watch events:\n%s", out)
	}

	// -no-comments reads no comments; -count counts events, not polls.
	f.mu.Lock()
	f.requests = nil
	f.mu.Unlock()
	go func() {
		time.Sleep(30 * time.Millisecond)
		f.mu.Lock()
		f.version = "v3"
		f.mu.Unlock()
	}()
	out, _ = captureStdout(t, func() error { return claudeWatch(t.Context(), fakeSlug, 10*time.Millisecond, 1, false, false) })
	if out != "version v3 (was v2)\n" || slices.ContainsFunc(f.requests, func(r string) bool { return strings.Contains(r, "comments") }) {
		t.Fatalf("version-only watch: %q, %v", out, f.requests)
	}
}

func TestClaudeRefusesS3OnlyCommands(t *testing.T) {
	t.Setenv("ARTIFACT_BACKEND", "claude")
	for _, err := range []error{
		comments([]string{"reply", fakeSlug, "t1", "-m", "x"}),
		comments([]string{"resolve", fakeSlug, "t1"}),
		pull([]string{"-version", "2", fakeSlug, t.TempDir()}),
	} {
		if err == nil || !strings.Contains(err.Error(), "not supported") {
			t.Errorf("claude: %v", err)
		}
	}
	t.Setenv("ARTIFACT_BACKEND", "ftp")
	if err := list(nil); err == nil || !strings.Contains(err.Error(), "s3 or claude") {
		t.Errorf("unknown backend: %v", err)
	}
}

func TestS3ID(t *testing.T) {
	for input, want := range map[string]string{
		"report-1a2b3c4d": "report-1a2b3c4d",
		"https://artifacts.r.test/report-1a2b3c4d/":           "report-1a2b3c4d",
		"https://artifacts.r.test/report-1a2b3c4d/sub/a.html": "report-1a2b3c4d",
	} {
		if got, err := s3ID(input); err != nil || got != want {
			t.Errorf("s3ID(%q) = %q, %v", input, got, err)
		}
	}
	t.Setenv("ARTIFACT_PUBLIC_URL", "http://127.0.0.1:9000/artifacts/")
	if got, err := s3ID("http://127.0.0.1:9000/artifacts/report-1a2b3c4d/"); err != nil || got != "report-1a2b3c4d" {
		t.Errorf("s3ID under a public URL with a path = %q, %v", got, err)
	}
	if _, err := s3ID("notes"); err == nil {
		t.Error("s3ID accepted an invented ID")
	}
}

// fakeS3 keeps objects in memory and answers the path-style requests the
// upload server signs: PUT and GET of an object, and ListObjectsV2.
func fakeS3(t *testing.T) *httptest.Server {
	var mu sync.Mutex
	objects := map[string]string{}
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if !strings.HasPrefix(r.Header.Get("Authorization"), "AWS4-HMAC-SHA256 Credential=key/") {
			http.Error(w, "denied", http.StatusForbidden)
			return
		}
		mu.Lock()
		defer mu.Unlock()
		key, ok := strings.CutPrefix(r.URL.Path, "/artifacts/")
		switch {
		case r.Method == http.MethodPut && ok:
			data, _ := io.ReadAll(r.Body)
			objects[key] = string(data)
		case r.Method == http.MethodGet && ok:
			data, found := objects[key]
			if !found {
				http.NotFound(w, r)
				return
			}
			io.WriteString(w, data)
		case r.Method == http.MethodGet && r.URL.Path == "/artifacts":
			io.WriteString(w, "<ListBucketResult><IsTruncated>false</IsTruncated>")
			for _, key := range slices.Sorted(maps.Keys(objects)) {
				if strings.HasPrefix(key, r.URL.Query().Get("prefix")) {
					fmt.Fprintf(w, "<Contents><Key>%s</Key><Size>%d</Size><LastModified>2026-11-01T00:00:00.000Z</LastModified></Contents>", key, len(objects[key]))
				}
			}
			io.WriteString(w, "</ListBucketResult>")
		default:
			http.Error(w, "unexpected "+r.Method+" "+r.URL.String(), http.StatusBadRequest)
		}
	}))
	t.Cleanup(server.Close)
	return server
}

// fakeTailscaled answers tailscaled's LocalAPI: 100.64.0.2 is ada's laptop,
// no other address is on the tailnet, and this machine is ada's server.
func fakeTailscaled(t *testing.T) string {
	socket := filepath.Join(t.TempDir(), "tailscaled.sock")
	listener, err := net.Listen("unix", socket)
	if err != nil {
		t.Fatal(err)
	}
	server := httptest.NewUnstartedServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch {
		case r.URL.Path == "/localapi/v0/whois" && r.URL.Query().Get("addr") == "100.64.0.2:1":
			io.WriteString(w, `{"Node":{"Name":"laptop.example.ts.net."},"UserProfile":{"LoginName":"ada@example.com"}}`)
		case r.URL.Path == "/localapi/v0/status":
			io.WriteString(w, `{"Self":{"DNSName":"server.example.ts.net.","UserID":7},"User":{"7":{"LoginName":"ada@example.com"}}}`)
		default:
			http.NotFound(w, r)
		}
	}))
	server.Listener = listener
	server.Start()
	t.Cleanup(server.Close)
	return socket
}

// realIP is the address the site's nginx sees publishes come from.
var realIP = "100.64.0.2"

// s3Site runs the upload server against fakeS3 and fakeTailscaled behind a
// stand-in for Agent Vault's router and the site's nginx, which add the token
// and the client's address, and points the CLI at them.
func s3Site(t *testing.T) *httptest.Server {
	endpoint, _ := url.Parse(fakeS3(t).URL)
	upload := httptest.NewServer(&server{endpoint: endpoint, bucket: "artifacts", region: "us-east-1", accessKey: "key", secretKey: "secret",
		token: "tok", maxSize: 1 << 20, client: http.DefaultClient, stateDir: t.TempDir(),
		appHost: "artifacts.r.test", rawHost: "artifacts-raw.r.test", expire: 180 * 24 * time.Hour, tailscale: unixClient(fakeTailscaled(t))})
	t.Cleanup(upload.Close)
	router := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		request, _ := http.NewRequest(r.Method, upload.URL+"/_upload"+r.URL.EscapedPath(), r.Body)
		request.ContentLength = r.ContentLength
		request.Header = r.Header.Clone()
		request.Header.Set("Authorization", "Bearer tok")
		request.Header.Set("X-Real-IP", realIP)
		response, err := http.DefaultClient.Do(request)
		if err != nil {
			t.Error(err)
			return
		}
		defer response.Body.Close()
		w.WriteHeader(response.StatusCode)
		io.Copy(w, response.Body)
	}))
	t.Cleanup(router.Close)
	t.Setenv("ARTIFACT_BACKEND", "s3")
	t.Setenv("ARTIFACT_UPLOAD_URL", router.URL)
	t.Setenv("ARTIFACT_PUBLIC_URL", "https://artifacts.r.test")
	return upload
}

func publishS3(t *testing.T, args ...string) string {
	t.Helper()
	out, err := captureStdout(t, func() error { return publish(args) })
	if err != nil {
		t.Fatal(err)
	}
	return strings.TrimSpace(out)
}

func TestS3Versions(t *testing.T) {
	upload := s3Site(t)
	if response, _ := http.Get(upload.URL + "/_upload/"); response.StatusCode != http.StatusUnauthorized {
		t.Fatalf("listing without the token: %s", response.Status)
	}
	if response, _ := http.Get(upload.URL + "/"); response.StatusCode != http.StatusNotFound {
		t.Fatalf("a path outside the server's prefixes: %s", response.Status)
	}

	root := t.TempDir()
	writeFiles(t, root, map[string]string{"index.html": "one", "old.css": "x", "sub/a b.css": "body{}"})
	link := publishS3(t, root)
	id, _ := s3ID(link)
	if link != "https://artifacts.r.test/"+id+"/" {
		t.Fatalf("publish printed %q", link)
	}
	os.Remove(filepath.Join(root, "old.css"))
	writeFiles(t, root, map[string]string{"index.html": "two"})
	if again := publishS3(t, "-id", link, root); again != link {
		t.Fatalf("republish printed %q", again)
	}

	// A version only replaces the one it was based on.
	var reserved struct{ Version int }
	if err := s3Call(http.MethodPost, "/"+id+"/versions", map[string]int{"base": 1}, &reserved); err == nil || !strings.Contains(err.Error(), "at version 2, not 1") {
		t.Fatalf("stale base: %v", err)
	}
	if err := s3Call(http.MethodPost, "/"+id+"/versions", map[string]int{"base": 0}, &reserved); err == nil {
		t.Fatal("base 0 reserved a version of an existing artifact")
	}
	s3Call(http.MethodPost, "/"+id+"/versions", map[string]int{"base": 2}, &reserved)
	s3Call(http.MethodPost, "/"+id+"/versions", map[string]int{"base": 2}, nil)
	request, _ := http.NewRequest(http.MethodPut, os.Getenv("ARTIFACT_UPLOAD_URL")+"/"+id+"/@1/index.html", strings.NewReader("x"))
	if response, _ := http.DefaultClient.Do(request); response.StatusCode != http.StatusConflict {
		t.Fatalf("upload into a committed version: %s", response.Status)
	}
	if err := s3Call(http.MethodPost, fmt.Sprintf("/%s/versions/%d/commit", id, reserved.Version), nil, nil); err == nil || !strings.Contains(err.Error(), "no files") {
		t.Fatalf("committing an empty version: %v", err)
	}

	out, err := captureStdout(t, func() error { return list([]string{"-json"}) })
	if err != nil {
		t.Fatal(err)
	}
	var rows []listedArtifact
	json.Unmarshal([]byte(out), &rows)
	if len(rows) != 1 || rows[0].ID != id || rows[0].Version != 2 || len(rows[0].Files) != 2 || rows[0].URL != link {
		t.Fatalf("list: %s", out)
	}

	latest := filepath.Join(t.TempDir(), "latest")
	first := filepath.Join(t.TempDir(), "first")
	if _, err := captureStdout(t, func() error { return pull([]string{link, latest}) }); err != nil {
		t.Fatal(err)
	}
	if _, err := captureStdout(t, func() error { return pull([]string{"-version", "1", id, first}) }); err != nil {
		t.Fatal(err)
	}
	for file, want := range map[string]string{
		filepath.Join(latest, "index.html"): "two", filepath.Join(latest, "sub", "a b.css"): "body{}",
		filepath.Join(first, "index.html"): "one", filepath.Join(first, "old.css"): "x",
	} {
		if data, _ := os.ReadFile(file); string(data) != want {
			t.Errorf("%s: %q", file, data)
		}
	}
	if _, err := os.Stat(filepath.Join(latest, "old.css")); err == nil {
		t.Error("a file removed in version 2 was pulled with it")
	}

	// The raw site's /<id>/<path> and the wrapper page.
	client := &http.Client{CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}
	response, _ := client.Get(upload.URL + "/_latest/" + id + "/sub/a%20b.css?x=1")
	if location := response.Header.Get("Location"); response.StatusCode != http.StatusFound || location != "/"+id+"/@2/sub/a%20b.css?x=1" {
		t.Fatalf("latest redirect: %s %q", response.Status, location)
	}
	response, _ = http.Get(upload.URL + "/_view/" + id + "/sub/page.html")
	page, _ := io.ReadAll(response.Body)
	if response.StatusCode != http.StatusOK || !strings.Contains(string(page), `"rawHost":"artifacts-raw.r.test"`) ||
		!strings.Contains(string(page), `"path":"sub/page.html"`) || response.Header.Get("X-Frame-Options") != "DENY" {
		t.Fatalf("wrapper: %s\n%s", response.Status, page)
	}
	for _, path := range []string{"/_view/notes/", "/_view/missing-0000aaaa/", "/_latest/missing-0000aaaa/x"} {
		if response, _ := http.Get(upload.URL + path); response.StatusCode != http.StatusNotFound {
			t.Errorf("%s: %s", path, response.Status)
		}
	}
	response, _ = http.Get(upload.URL + "/_bridge.js")
	script, _ := io.ReadAll(response.Body)
	if !strings.Contains(string(script), `location.protocol + "//" + "artifacts.r.test"`) {
		t.Fatalf("bridge.js doesn't name the artifacts site:\n%.300s", script)
	}
}

// toolbar sends a request the way the wrapper page does, through nginx.
func toolbar(t *testing.T, upload *httptest.Server, login, origin, path, body string) (int, string) {
	t.Helper()
	method := http.MethodGet
	if body != "" {
		method = http.MethodPost
	}
	request, _ := http.NewRequest(method, upload.URL+"/_api/"+path, strings.NewReader(body))
	request.Header.Set("Content-Type", "application/json")
	request.Header.Set("Origin", origin)
	if login != "" {
		request.Header.Set("X-Webauth-Login", login)
	}
	response, err := http.DefaultClient.Do(request)
	if err != nil {
		t.Fatal(err)
	}
	defer response.Body.Close()
	data, _ := io.ReadAll(response.Body)
	return response.StatusCode, string(data)
}

func TestS3Comments(t *testing.T) {
	upload := s3Site(t)
	root := t.TempDir()
	writeFiles(t, root, map[string]string{"index.html": "<p>hello</p>"})
	id, _ := s3ID(publishS3(t, root))
	app := "https://artifacts.r.test"

	newThread := `{"version":1,"anchor":{"path":"","selector":"p:nth-of-type(1)","quote":{"exact":"hello"},"label":"\"hello\""},"text":"why?","to_agent":true}`
	for _, c := range []struct {
		login, origin, body string
		want                int
	}{
		{"", app, newThread, http.StatusUnauthorized},
		{"ada@example.com", "https://artifacts-raw.r.test", newThread, http.StatusForbidden},
		{"ada@example.com", "https://evil.example", newThread, http.StatusForbidden},
		{"ada@example.com", app, `{"version":9,"text":"x"}`, http.StatusBadRequest},
		{"ada@example.com", app, `{"version":1,"text":" "}`, http.StatusBadRequest},
	} {
		if status, body := toolbar(t, upload, c.login, c.origin, id+"/threads", c.body); status != c.want {
			t.Errorf("%s from %s: %d %s", c.login, c.origin, status, body)
		}
	}
	status, body := toolbar(t, upload, "ada@example.com", app, id+"/threads", newThread)
	var created thread
	json.Unmarshal([]byte(body), &created)
	if status != http.StatusOK || created.AttachedTo != `"hello"` || created.Version != 1 || !created.SentToClaude || created.Comments[0].Author != "ada@example.com" {
		t.Fatalf("new thread: %d %s", status, body)
	}

	// Agents see it, reply and resolve; the toolbar sees that.
	out, err := captureStdout(t, func() error { return comments([]string{"list", id}) })
	if err != nil || !strings.Contains(out, "thread "+created.ID+"  sent to agent") || !strings.Contains(out, `ada@example.com: why?  [to agent]`) {
		t.Fatalf("comments list: %v\n%s", err, out)
	}
	if err := comments([]string{"reply", id, created.ID}); err == nil {
		t.Fatal("reply without -m")
	}
	if _, err := captureStdout(t, func() error { return comments([]string{"reply", id, created.ID, "-m", "because"}) }); err != nil {
		t.Fatal(err)
	}
	if _, err := captureStdout(t, func() error { return comments([]string{"resolve", id, created.ID}) }); err != nil {
		t.Fatal(err)
	}
	if out, _ := captureStdout(t, func() error { return comments([]string{"list", id}) }); strings.Contains(out, created.ID) {
		t.Fatalf("resolved thread listed as open:\n%s", out)
	}
	_, body = toolbar(t, upload, "ada@example.com", app, id, "")
	var state artifactState
	json.Unmarshal([]byte(body), &state)
	if len(state.Threads) != 1 || !state.Threads[0].Resolved ||
		state.Threads[0].Comments[1].Author != "agent" || state.Threads[0].Comments[1].Text != "because" || state.Pending != nil {
		t.Fatalf("toolbar state: %s", body)
	}
	if status, _ := toolbar(t, upload, "ada@example.com", app, id+"/threads/nope/comments", `{"text":"x"}`); status != http.StatusNotFound {
		t.Fatalf("reply to a missing thread: %d", status)
	}

	// The agents' prefix doesn't lead to the toolbar's API, even with the token.
	request, _ := http.NewRequest(http.MethodPost, os.Getenv("ARTIFACT_UPLOAD_URL")+"/_api/"+id+"/threads", strings.NewReader(newThread))
	request.Header.Set("Content-Type", "application/json")
	request.Header.Set("Origin", app)
	request.Header.Set("X-Webauth-Login", "mallory")
	if response, _ := http.DefaultClient.Do(request); response.StatusCode != http.StatusBadRequest {
		t.Fatalf("toolbar API through /_upload/: %s", response.Status)
	}
}

func TestS3Watch(t *testing.T) {
	site := s3Site(t)
	root := t.TempDir()
	writeFiles(t, root, map[string]string{"index.html": "one"})
	id, _ := s3ID(publishS3(t, root))
	go func() {
		time.Sleep(50 * time.Millisecond)
		toolbar(t, site, "ada@example.com", "https://artifacts.r.test", id+"/threads", `{"version":1,"anchor":{"label":"the chart"},"text":"bigger"}`)
		// publish's own output would land in the watch's captured stdout.
		var reserved struct{ Version int }
		s3Call(http.MethodPost, "/"+id+"/versions", map[string]int{"base": 1}, &reserved)
		upload(os.Getenv("ARTIFACT_UPLOAD_URL")+"/"+id+"/@2/index.html", filepath.Join(root, "index.html"))
		s3Call(http.MethodPost, "/"+id+"/versions/2/commit", nil, nil)
	}()
	out, err := captureStdout(t, func() error { return watch([]string{id, "-interval", "0.02", "-count", "2", "-json"}) })
	if err != nil {
		t.Fatal(err)
	}
	var events []watchEvent
	for _, line := range strings.Split(strings.TrimSpace(out), "\n") {
		var event watchEvent
		json.Unmarshal([]byte(line), &event)
		events = append(events, event)
	}
	kinds := map[string]watchEvent{}
	for _, event := range events {
		kinds[event.Event] = event
	}
	if len(events) != 2 || kinds["version"].Version != "2" || kinds["version"].Previous != "1" ||
		kinds["comment"].Text != "bigger" || kinds["comment"].AttachedTo != "the chart" {
		t.Fatalf("watch events:\n%s", out)
	}
	if err := watch([]string{"missing-0000aaaa", "-interval", "0.01"}); err == nil {
		t.Fatal("watching a missing artifact")
	}
}

func TestS3Index(t *testing.T) {
	upload := s3Site(t)
	publishDir := func(name string, files map[string]string) string {
		root := filepath.Join(t.TempDir(), name)
		writeFiles(t, root, files)
		id, _ := s3ID(publishS3(t, root))
		return id
	}
	site := publishDir("plan", map[string]string{"index.html": "<html><head><title>\n  Q3 &amp; plan </title></head>", "app.js": "x"})
	docs := t.TempDir()
	writeFiles(t, docs, map[string]string{"notes.md": "intro\n# Weekly\x1b]0;x\a sync\u202e\n- one\n- two\n"})
	doc, _ := s3ID(publishS3(t, filepath.Join(docs, "notes.md")))
	data := publishDir("bench", map[string]string{"results.json": `{"mb_s": 412}`, "runs.csv": "run\n1\n"})
	media := publishDir("shots", map[string]string{"a.png": "png", "b.jpg": "jpg"})
	// Off the tailnet nobody is named; from this machine (hermes's site), its owner.
	realIP = "100.64.0.9"
	file := publishDir("logs", map[string]string{"build.log": "ok", "test.log": "ok"})
	realIP = "127.0.0.1"
	local := publishDir("local", map[string]string{"page.html": "<p>no title</p>"})
	realIP = "100.64.0.2"
	toolbar(t, upload, "ada", "https://artifacts.r.test", site+"/threads", `{"version":1,"anchor":{},"text":"why?","to_agent":true}`)
	toolbar(t, upload, "ada", "https://artifacts.r.test", site+"/threads", `{"version":1,"anchor":{},"text":"and?"}`)

	// A version from before descriptions gets one when it's listed, saved once.
	stateDir := upload.Config.Handler.(*server).stateDir
	stateFile := filepath.Join(stateDir, data+".json")
	saved, _ := os.ReadFile(stateFile)
	var state artifactState
	json.Unmarshal(saved, &state)
	state.Versions[0].description = description{}
	saved, _ = json.Marshal(state)
	os.WriteFile(stateFile, saved, 0o600)

	if status, _ := toolbar(t, upload, "", "", "", ""); status != http.StatusUnauthorized {
		t.Fatalf("index list without a login: %d", status)
	}
	status, body := toolbar(t, upload, "ada", "", "", "")
	var rows []listedArtifact
	if err := json.Unmarshal([]byte(body), &rows); status != http.StatusOK || err != nil {
		t.Fatalf("index list: %d %s", status, body)
	}
	byID := map[string]listedArtifact{}
	for _, row := range rows {
		byID[row.ID] = row
	}
	ada := "ada@example.com"
	for id, want := range map[string]listedArtifact{
		site: {Title: "Q3 & plan", Kind: "site", Entry: "index.html", Owner: ada, Machine: "laptop", Threads: &threadCounts{Open: 2, ToAgent: 1}},
		// Control characters and bidirectional overrides are dropped.
		doc:   {Title: "Weekly]0;x sync", Kind: "doc", Entry: "notes.md", Owner: ada, Machine: "laptop", Excerpt: "intro\n# Weekly]0;x sync\n- one\n- two\n"},
		data:  {Title: "bench", Kind: "data", Entry: "results.json", Owner: ada, Machine: "laptop", Excerpt: `{"mb_s": 412}`},
		media: {Title: "shots", Kind: "media", Entry: "a.png", Owner: ada, Machine: "laptop"},
		file:  {Title: "logs", Kind: "file", Entry: "build.log"},
		local: {Title: "page.html", Kind: "site", Entry: "page.html", Owner: ada, Machine: "server"},
	} {
		got := byID[id]
		if want.Threads == nil {
			want.Threads = &threadCounts{}
		}
		if got.Title != want.Title || got.Kind != want.Kind || got.Entry != want.Entry || got.Owner != want.Owner || got.Machine != want.Machine ||
			got.Excerpt != want.Excerpt || got.Threads == nil || *got.Threads != *want.Threads {
			t.Errorf("%s: got %+v %+v, want %+v %+v", id, got, got.Threads, want, want.Threads)
		}
		updated, _ := time.Parse(time.RFC3339, got.Updated)
		if got.Expires != updated.Add(180*24*time.Hour).Format(time.RFC3339) {
			t.Errorf("%s expires %s, updated %s", id, got.Expires, got.Updated)
		}
	}
	saved, _ = os.ReadFile(stateFile)
	if !strings.Contains(string(saved), `"kind": "data"`) {
		t.Errorf("the derived description wasn't saved:\n%s", saved)
	}

	out, err := captureStdout(t, func() error { return list(nil) })
	if err != nil || !strings.Contains(out, "Q3 & plan  v1, 2 files (ada@example.com on laptop)") {
		t.Fatalf("list: %v\n%s", err, out)
	}

	response, _ := http.Get(upload.URL + "/_index")
	page, _ := io.ReadAll(response.Body)
	if response.StatusCode != http.StatusOK || !strings.Contains(string(page), `"rawHost":"artifacts-raw.r.test"`) || response.Header.Get("X-Frame-Options") != "DENY" {
		t.Fatalf("index page: %s\n%.300s", response.Status, page)
	}
}

func TestParseArgsInterspersed(t *testing.T) {
	flags := flag.NewFlagSet("watch", flag.ExitOnError)
	interval := flags.Float64("interval", 30, "")
	asJSON := flags.Bool("json", false, "")
	got := parseArgs(flags, []string{"ID", "--interval", "5", "--json"}, 1)
	if got[0] != "ID" || *interval != 5 || !*asJSON {
		t.Fatalf("parseArgs: %v %v %v", got, *interval, *asJSON)
	}
}
