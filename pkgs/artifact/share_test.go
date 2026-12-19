package main

import (
	"archive/tar"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"sync"
	"testing"
	"time"
)

// fakeShares answers the share service's API on a Unix socket, keeping what
// each share was sent: its query and files.
type fakeShares struct {
	mu     sync.Mutex
	shares []serviceShare
	sent   map[string]map[string]string
	query  map[string]string
}

func newFakeShares(t *testing.T) (*fakeShares, string) {
	f := &fakeShares{sent: map[string]map[string]string{}, query: map[string]string{}}
	socket := filepath.Join(t.TempDir(), "share.sock")
	listener, err := net.Listen("unix", socket)
	if err != nil {
		t.Fatal(err)
	}
	server := httptest.NewUnstartedServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		f.mu.Lock()
		defer f.mu.Unlock()
		switch id, one := strings.CutPrefix(r.URL.Path, "/shares/"); {
		case r.URL.Path == "/shares" && r.Method == http.MethodGet:
			json.NewEncoder(w).Encode(f.shares)
		case r.URL.Path == "/shares" && r.Method == http.MethodPost:
			if hours, _ := strconv.Atoi(r.URL.Query().Get("hours")); !slices.Contains([]int{1, 24, 72, 168}, hours) {
				http.Error(w, "a share lasts one of [1 24 72 168] hours", http.StatusBadRequest)
				return
			}
			sh := serviceShare{ID: fmt.Sprintf("s%d", len(f.sent)+1), Expires: time.Now().Add(time.Hour).UTC(), Labels: map[string]string{}}
			sh.URL = "https://fake.trycloudflare.com/" + sh.ID + "token/"
			for _, label := range r.URL.Query()["label"] {
				key, value, _ := strings.Cut(label, "=")
				sh.Labels[key] = value
			}
			files := map[string]string{}
			archive := tar.NewReader(r.Body)
			for header, err := archive.Next(); err == nil; header, err = archive.Next() {
				data, _ := io.ReadAll(archive)
				files[header.Name] = string(data)
			}
			f.sent[sh.ID], f.query[sh.ID] = files, r.URL.RawQuery
			f.shares = append(f.shares, sh)
			json.NewEncoder(w).Encode(sh)
		case one && r.Method == http.MethodDelete:
			f.shares = slices.DeleteFunc(f.shares, func(sh serviceShare) bool { return sh.ID == id })
			w.WriteHeader(http.StatusNoContent)
		default:
			http.NotFound(w, r)
		}
	}))
	server.Listener = listener
	server.Start()
	t.Cleanup(server.Close)
	return f, socket
}

const app = "https://artifacts.r.test"

func TestShareSendsOnlyTheVersion(t *testing.T) {
	upload := s3Site(t)
	fake, socket := newFakeShares(t)
	upload.Config.Handler.(*server).shareAPI = shareClient(socket)
	root := t.TempDir()
	writeFiles(t, root, map[string]string{"index.html": "one", "app.js": "js", "sub/a b.css": "body{}"})
	id, _ := s3ID(publishS3(t, root))
	writeFiles(t, root, map[string]string{"index.html": "two", "v2-only.js": "secret"})
	publishS3(t, "-id", id, root)
	otherRoot := t.TempDir()
	writeFiles(t, otherRoot, map[string]string{"index.html": "other"})
	other, _ := s3ID(publishS3(t, otherRoot))

	status, body := toolbar(t, upload, "ada@example.com", app, id+"/shares", `{"version":1,"hours":72}`)
	var created toolbarShare
	json.Unmarshal([]byte(body), &created)
	if status != http.StatusOK || created.Version != 1 || created.By != "ada@example.com" || created.URL != "https://fake.trycloudflare.com/s1token/" {
		t.Fatalf("share: %d %s", status, body)
	}
	if got, want := fake.sent["s1"], map[string]string{"index.html": "one", "app.js": "js", "sub/a b.css": "body{}"}; fmt.Sprint(got) != fmt.Sprint(want) {
		t.Errorf("sent %v, want version 1's files %v", got, want)
	}
	if query := fake.query["s1"]; !strings.Contains(query, "hours=72") || !strings.Contains(query, "label=artifact%3D"+id) ||
		!strings.Contains(query, "label=version%3D1") || !strings.Contains(query, "entry=index.html") {
		t.Errorf("query %s", query)
	}

	// The service's rules reach the toolbar, and the artifact's checks come first.
	for _, c := range []struct {
		login, origin, path, body string
		want                      int
	}{
		{"ada@example.com", app, id + "/shares", `{"version":1,"hours":5}`, http.StatusBadRequest},
		{"ada@example.com", app, id + "/shares", `{"version":3,"hours":72}`, http.StatusBadRequest},
		{"ada@example.com", app, "missing-0000aaaa/shares", `{"version":1,"hours":72}`, http.StatusNotFound},
		{"", app, id + "/shares", `{"version":1,"hours":72}`, http.StatusUnauthorized},
		{"ada@example.com", "https://artifacts-raw.r.test", id + "/shares", `{"version":1,"hours":72}`, http.StatusForbidden},
		{"", app, id + "/shares", "", http.StatusUnauthorized},
	} {
		if status, body := toolbar(t, upload, c.login, c.origin, c.path, c.body); status != c.want {
			t.Errorf("%+v: %d %s", c, status, body)
		}
	}
	if len(fake.sent) != 1 {
		t.Errorf("refused shares reached the service: %v", fake.query)
	}

	// Each artifact lists and revokes only its own shares.
	toolbar(t, upload, "bob@example.com", app, other+"/shares", `{"version":1,"hours":1}`)
	status, body = toolbar(t, upload, "ada@example.com", app, id+"/shares", "")
	if status != http.StatusOK || !strings.Contains(body, `"id":"s1"`) || strings.Contains(body, `"s2"`) {
		t.Errorf("list: %d %s", status, body)
	}
	if status, body := toolbar(t, upload, "ada@example.com", app, id+"/shares/s2/revoke", "{}"); status != http.StatusNotFound {
		t.Errorf("revoking another artifact's share: %d %s", status, body)
	}
	status, body = toolbar(t, upload, "ada@example.com", app, id+"/shares/s1/revoke", "{}")
	if status != http.StatusOK || body != "[]\n" || len(fake.shares) != 1 {
		t.Errorf("revoke: %d %s, service has %v", status, body, fake.shares)
	}

	// Agents never see shares.
	var state map[string]any
	if err := s3Call(http.MethodGet, "/"+id, nil, &state); err != nil || strings.Contains(fmt.Sprint(state), "trycloudflare") {
		t.Errorf("agents' view of the artifact: %v %v", err, state)
	}
}

func TestShareOffOrDown(t *testing.T) {
	upload := s3Site(t)
	root := t.TempDir()
	writeFiles(t, root, map[string]string{"index.html": "one"})
	id, _ := s3ID(publishS3(t, root))
	if status, body := toolbar(t, upload, "ada@example.com", app, id+"/shares", `{"version":1,"hours":72}`); status != http.StatusNotFound {
		t.Errorf("sharing while it's off: %d %s", status, body)
	}
	response, _ := http.Get(upload.URL + "/_view/" + id + "/")
	page, _ := io.ReadAll(response.Body)
	if !strings.Contains(string(page), `"sharing":false`) {
		t.Errorf("the toolbar offers sharing while it's off")
	}
	upload.Config.Handler.(*server).shareAPI = shareClient(filepath.Join(t.TempDir(), "missing.sock"))
	if status, body := toolbar(t, upload, "ada@example.com", app, id+"/shares", ""); status != http.StatusServiceUnavailable {
		t.Errorf("listing with the service down: %d %s", status, body)
	}
}
