package main

import (
	"archive/tar"
	"bytes"
	"encoding/json"
	"fmt"
	"io"
	"log"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"testing"
	"time"
)

// With FAKE_TUNNEL set, the test binary stands in for `cloudflared tunnel
// --url <origin>`: "up" prints a new trycloudflare.com URL and waits to be
// killed; "die" does the same, except that its first run exits soon after
// and its second exits at once; "fail" exits at once and "slow" never comes
// up. It writes its PID to FAKE_TUNNEL_PIDS.
func TestMain(m *testing.M) {
	mode := os.Getenv("FAKE_TUNNEL")
	if mode == "" {
		os.Exit(m.Run())
	}
	os.WriteFile(filepath.Join(os.Getenv("FAKE_TUNNEL_PIDS"), strconv.Itoa(os.Getpid())), nil, 0o600)
	runs, _ := os.ReadDir(os.Getenv("FAKE_TUNNEL_PIDS"))
	if mode == "die" && len(runs) == 2 {
		mode = "fail"
	}
	switch mode {
	case "up", "die":
		fmt.Fprintf(os.Stderr, "INF |  https://fake-%d.trycloudflare.com  |\n", os.Getpid())
		if mode == "die" && len(runs) == 1 {
			time.Sleep(300 * time.Millisecond)
			os.Exit(1)
		}
	case "fail":
		fmt.Fprintln(os.Stderr, "ERR failed to request quick Tunnel")
		os.Exit(1)
	}
	select {}
}

type fixture struct {
	s      *service
	api    *httptest.Server
	origin *httptest.Server
	pids   string
	log    *bytes.Buffer
}

func start(t *testing.T, mode string) *fixture {
	f := &fixture{pids: t.TempDir(), log: &bytes.Buffer{}}
	t.Setenv("FAKE_TUNNEL", mode)
	t.Setenv("FAKE_TUNNEL_PIDS", f.pids)
	log.SetOutput(f.log)
	f.s = &service{tunnelCommand: os.Args[0], data: t.TempDir(), hours: []int{1, 24, 72, 168}, maxShares: 3, maxSize: 1 << 20,
		startTimeout: 2 * time.Second, retry: 50 * time.Millisecond, unit: time.Hour, shares: map[string]*share{}, byToken: map[string]*share{}}
	f.origin = httptest.NewServer(f.s.serveOrigin())
	f.s.origin = f.origin.Listener.Addr().String()
	f.api = httptest.NewServer(f.s.serveAPI())
	t.Cleanup(func() {
		for _, sh := range f.s.list() {
			f.s.remove(sh.ID, "cleaned up")
		}
		f.api.Close()
		f.origin.Close()
		log.SetOutput(os.Stderr)
	})
	return f
}

// tunnels counts the fake tunnels still alive.
func (f *fixture) tunnels() int {
	entries, _ := os.ReadDir(f.pids)
	running := 0
	for _, entry := range entries {
		pid, _ := strconv.Atoi(entry.Name())
		if syscall.Kill(pid, 0) == nil {
			running++
		}
	}
	return running
}

// eventually waits for check to hold.
func eventually(t *testing.T, what string, check func() bool) {
	t.Helper()
	for deadline := time.Now().Add(10 * time.Second); !check(); time.Sleep(20 * time.Millisecond) {
		if time.Now().After(deadline) {
			t.Fatalf("timed out waiting for %s", what)
		}
	}
}

func tarOf(t *testing.T, files map[string]string) []byte {
	var buffer bytes.Buffer
	archive := tar.NewWriter(&buffer)
	for name, body := range files {
		archive.WriteHeader(&tar.Header{Name: name, Mode: 0o644, Size: int64(len(body)), Typeflag: tar.TypeReg})
		io.WriteString(archive, body)
	}
	archive.Close()
	return buffer.Bytes()
}

func (f *fixture) create(t *testing.T, query string, body []byte) (int, share, string) {
	t.Helper()
	response, err := http.Post(f.api.URL+"/shares?"+query, "application/x-tar", bytes.NewReader(body))
	if err != nil {
		t.Fatal(err)
	}
	defer response.Body.Close()
	data, _ := io.ReadAll(response.Body)
	var created share
	json.Unmarshal(data, &created)
	return response.StatusCode, created, string(data)
}

func (f *fixture) mustCreate(t *testing.T, query string, files map[string]string) share {
	t.Helper()
	status, created, body := f.create(t, query, tarOf(t, files))
	if status != http.StatusOK {
		t.Fatalf("create %s: %d %s", query, status, body)
	}
	return created
}

func (f *fixture) delete(t *testing.T, id string) int {
	request, _ := http.NewRequest(http.MethodDelete, f.api.URL+"/shares/"+id, nil)
	response, err := http.DefaultClient.Do(request)
	if err != nil {
		t.Fatal(err)
	}
	response.Body.Close()
	return response.StatusCode
}

// at fetches a share's path from the origin, as the tunnel would.
func (f *fixture) at(t *testing.T, path string, header ...string) (int, string, http.Header) {
	t.Helper()
	request, _ := http.NewRequest(http.MethodGet, f.origin.URL+path, nil)
	for index := 0; index < len(header); index += 2 {
		request.Header.Set(header[index], header[index+1])
	}
	client := &http.Client{CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}
	response, err := client.Do(request)
	if err != nil {
		return 0, err.Error(), nil
	}
	defer response.Body.Close()
	data, _ := io.ReadAll(response.Body)
	return response.StatusCode, string(data), response.Header
}

// split answers a share URL's host and token.
func split(t *testing.T, sh share) (string, string) {
	t.Helper()
	parsed, err := url.Parse(sh.URL)
	token, _, _ := strings.Cut(strings.TrimPrefix(parsed.Path, "/"), "/")
	if err != nil || !strings.HasSuffix(parsed.Host, ".trycloudflare.com") || len(token) != 32 {
		t.Fatalf("share URL %q", sh.URL)
	}
	return parsed.Host, token
}

func TestServesEachShareItsOwnFiles(t *testing.T) {
	f := start(t, "up")
	a := f.mustCreate(t, "hours=72&label=artifact=report&label=by=ada", map[string]string{
		"index.html": "<script src=app.js></script>a", "app.js": "new Worker('w.js')", "w.js": "postMessage(1)",
		"doc.pdf": "%PDF-1.4 0123456789", "sub/a b.css": "body{}", "sub/deeper/x.txt": "x"})
	b := f.mustCreate(t, "hours=1&entry=page.html", map[string]string{"page.html": "b", "index.html": "b index"})
	hostA, tokenA := split(t, a)
	hostB, tokenB := split(t, b)
	if hostA != hostB || f.tunnels() != 1 {
		t.Errorf("two shares, %d tunnels: %s %s", f.tunnels(), hostA, hostB)
	}
	if !strings.HasSuffix(a.URL, "/"+tokenA+"/") || !strings.HasSuffix(b.URL, "/"+tokenB+"/page.html") {
		t.Errorf("entry URLs: %s %s", a.URL, b.URL)
	}
	if a.Labels["artifact"] != "report" || a.Labels["by"] != "ada" || time.Until(a.Expires) < 71*time.Hour || time.Until(b.Expires) > time.Hour {
		t.Errorf("shares: %+v %+v", a, b)
	}

	for path, want := range map[string]string{
		"/" + tokenA + "/":                 "text/html",
		"/" + tokenA + "/app.js":           "text/javascript",
		"/" + tokenA + "/w.js":             "text/javascript",
		"/" + tokenA + "/doc.pdf":          "application/pdf",
		"/" + tokenA + "/sub/a%20b.css":    "text/css",
		"/" + tokenA + "/sub/deeper/x.txt": "text/plain",
		"/" + tokenB + "/page.html":        "text/html",
	} {
		status, _, header := f.at(t, path)
		if status != http.StatusOK || !strings.HasPrefix(header.Get("Content-Type"), want) {
			t.Errorf("%s: %d %q", path, status, header.Get("Content-Type"))
		}
		if header.Get("Cache-Control") != "no-store" || header.Get("Referrer-Policy") != "no-referrer" {
			t.Errorf("%s headers: %v", path, header)
		}
	}
	if status, body, _ := f.at(t, "/"+tokenA+"/doc.pdf", "Range", "bytes=0-3"); status != http.StatusPartialContent || body != "%PDF" {
		t.Errorf("range: %d %q", status, body)
	}
	for _, path := range []string{
		"/", "/x", "/" + strings.Repeat("0", 32) + "/", "/" + tokenA + "/page.html", "/" + tokenB + "/app.js",
		"/" + tokenA + "/sub/", "/" + tokenA + "/sub", "/" + tokenA + "/missing", "/" + tokenA + "/../" + tokenB + "/page.html",
		"/" + tokenA + "/%2e%2e/" + tokenB + "/page.html", "/" + tokenA + "/sub/../../" + b.ID + "/page.html", "/shares",
	} {
		if status, body, _ := f.at(t, path); status != http.StatusNotFound {
			t.Errorf("%s: %d %q", path, status, body)
		}
	}
	// Without a token, the answer gives nothing away, whatever the method.
	for _, method := range []string{http.MethodGet, http.MethodPost} {
		request, _ := http.NewRequest(method, f.origin.URL+"/"+strings.Repeat("0", 32)+"/", nil)
		response, err := http.DefaultClient.Do(request)
		if err != nil {
			t.Fatal(err)
		}
		body, _ := io.ReadAll(response.Body)
		response.Body.Close()
		response.Header.Del("Date")
		response.Header.Del("Content-Length")
		if response.StatusCode != http.StatusNotFound || len(body) != 0 || len(response.Header) != 0 {
			t.Errorf("%s without a token: %d %q %v", method, response.StatusCode, body, response.Header)
		}
	}
	if status, _, header := f.at(t, "/"+tokenA); status != http.StatusFound || header.Get("Location") != "/"+tokenA+"/" {
		t.Errorf("token without a slash: %d %v", status, header)
	}
	response, _ := http.Post(f.origin.URL+"/"+tokenA+"/index.html", "text/plain", strings.NewReader("x"))
	if response.StatusCode != http.StatusMethodNotAllowed {
		t.Errorf("POST to a share: %s", response.Status)
	}

	response, _ = http.Get(f.api.URL + "/shares")
	var listed []share
	json.NewDecoder(response.Body).Decode(&listed)
	if len(listed) != 2 || listed[0].ID != b.ID || listed[1].URL != a.URL {
		t.Errorf("list: %+v", listed)
	}
	for _, token := range []string{tokenA, tokenB} {
		if strings.Contains(f.log.String(), token) {
			t.Errorf("a token was logged:\n%s", f.log)
		}
	}
}

func TestRefusesBadShares(t *testing.T) {
	f := start(t, "up")
	symlink := func() []byte {
		var buffer bytes.Buffer
		archive := tar.NewWriter(&buffer)
		archive.WriteHeader(&tar.Header{Name: "link", Linkname: "/etc/passwd", Typeflag: tar.TypeSymlink})
		archive.Close()
		return buffer.Bytes()
	}()
	for _, c := range []struct {
		query string
		body  []byte
		want  int
	}{
		{"hours=5", tarOf(t, map[string]string{"a": "a"}), http.StatusBadRequest},
		{"hours=x", tarOf(t, map[string]string{"a": "a"}), http.StatusBadRequest},
		{"hours=1&label=nolabel", tarOf(t, map[string]string{"a": "a"}), http.StatusBadRequest},
		{"hours=1&entry=missing.html", tarOf(t, map[string]string{"a": "a"}), http.StatusBadRequest},
		{"hours=1", tarOf(t, map[string]string{"../escape": "a"}), http.StatusBadRequest},
		{"hours=1", tarOf(t, map[string]string{"/etc/x": "a"}), http.StatusBadRequest},
		{"hours=1", tarOf(t, map[string]string{"a//b": "a"}), http.StatusBadRequest},
		{"hours=1", symlink, http.StatusBadRequest},
		{"hours=1", tarOf(t, map[string]string{}), http.StatusBadRequest},
		{"hours=1", []byte("not a tar at all, but long enough to be read as a header block"), http.StatusBadRequest},
		{"hours=1", tarOf(t, map[string]string{"big": strings.Repeat("x", 1<<20+1)}), http.StatusRequestEntityTooLarge},
	} {
		if status, _, body := f.create(t, c.query, c.body); status != c.want {
			t.Errorf("%s: %d %s", c.query, status, body)
		}
	}
	if entries, _ := os.ReadDir(f.s.data); len(entries) != 0 || f.tunnels() != 0 {
		t.Errorf("refused shares left %d directories and %d tunnels", len(entries), f.tunnels())
	}
	for range 3 {
		f.mustCreate(t, "hours=1", map[string]string{"a": "a"})
	}
	if status, _, body := f.create(t, "hours=1", tarOf(t, map[string]string{"a": "a"})); status != http.StatusTooManyRequests {
		t.Errorf("a fourth share: %d %s", status, body)
	}
}

func TestTunnelRunsOnlyWhileSomethingIsShared(t *testing.T) {
	f := start(t, "up")
	if f.tunnels() != 0 {
		t.Fatal("a tunnel runs before any share")
	}
	a := f.mustCreate(t, "hours=72", map[string]string{"index.html": "a"})
	b := f.mustCreate(t, "hours=72", map[string]string{"index.html": "b"})
	first, tokenA := split(t, a)
	_, tokenB := split(t, b)

	// Revoking one share ends it at once and deletes its files; the tunnel
	// stays for the other.
	if status := f.delete(t, a.ID); status != http.StatusNoContent {
		t.Fatalf("delete: %d", status)
	}
	if status, _, _ := f.at(t, "/"+tokenA+"/"); status != http.StatusNotFound {
		t.Errorf("a revoked share answers %d", status)
	}
	if _, err := os.Stat(filepath.Join(f.s.data, a.ID)); !os.IsNotExist(err) {
		t.Errorf("a revoked share's files are kept: %v", err)
	}
	if status, _, _ := f.at(t, "/"+tokenB+"/"); status != http.StatusOK || f.tunnels() != 1 {
		t.Errorf("the other share: %d, %d tunnels", status, f.tunnels())
	}
	if status := f.delete(t, a.ID); status != http.StatusNotFound {
		t.Errorf("deleting twice: %d", status)
	}

	// The last one stops the tunnel; the next share gets a new hostname.
	f.delete(t, b.ID)
	eventually(t, "the tunnel to stop", func() bool { return f.tunnels() == 0 })
	c := f.mustCreate(t, "hours=72", map[string]string{"index.html": "c"})
	if host, _ := split(t, c); host == first {
		t.Errorf("a share after none reuses the hostname %s", host)
	}

	// Expiry, with an hour 200ms long, ends shares and then the tunnel.
	f.s.unit = 200 * time.Millisecond
	_, tokenD := split(t, f.mustCreate(t, "hours=1", map[string]string{"index.html": "d"}))
	f.delete(t, c.ID)
	eventually(t, "the share to expire and the tunnel to stop", func() bool { return f.tunnels() == 0 && len(f.s.list()) == 0 })
	if status, _, _ := f.at(t, "/"+tokenD+"/"); status != http.StatusNotFound {
		t.Errorf("an expired share answers %d", status)
	}
	if entries, _ := os.ReadDir(f.s.data); len(entries) != 0 {
		t.Errorf("expired shares left files: %v", entries)
	}
}

func TestTunnelThatDiesComesBackAtANewHostname(t *testing.T) {
	f := start(t, "die")
	sh := f.mustCreate(t, "hours=72", map[string]string{"index.html": "a"})
	first, token := split(t, sh)
	eventually(t, "a new hostname", func() bool {
		listed := f.s.list()
		return len(listed) == 1 && listed[0].URL != "" && !strings.Contains(listed[0].URL, first)
	})
	if status, _, _ := f.at(t, "/"+token+"/"); status != http.StatusOK {
		t.Errorf("the share after the tunnel came back: %d", status)
	}
	f.delete(t, sh.ID)
	eventually(t, "the tunnel to stop", func() bool { return f.tunnels() == 0 })
}

func TestTunnelThatNeverComesUp(t *testing.T) {
	for _, mode := range []string{"fail", "slow"} {
		t.Run(mode, func(t *testing.T) {
			f := start(t, mode)
			if status, _, body := f.create(t, "hours=72", tarOf(t, map[string]string{"index.html": "a"})); status != http.StatusBadGateway {
				t.Fatalf("%d %s", status, body)
			}
			eventually(t, "the tunnel to stop", func() bool { return f.tunnels() == 0 })
			if entries, _ := os.ReadDir(f.s.data); len(f.s.list()) != 0 || len(entries) != 0 {
				t.Errorf("a share that never came up is kept: %v %v", f.s.list(), entries)
			}
		})
	}
}
