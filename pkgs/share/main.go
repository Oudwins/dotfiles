// share publishes sets of files at temporary public URLs, for people who
// can't reach this machine otherwise. Callers only use its API, on a Unix
// socket; how a share gets public (today, one Cloudflare Quick Tunnel) and
// what its URL is stay its own business:
//
//   - POST /shares?hours=<h>&entry=<path>&label=<k>=<v>…, with a tar of the
//     files as the body: keeps a copy of the files and answers the share,
//     with its URL, once it's reachable.
//   - GET /shares: every running share.
//   - DELETE /shares/<id>: stops a share at once.
//
// A share's URL is https://<tunnel host>/<token>/<entry>, the token random
// per share. The origin behind the tunnel listens on loopback and serves a
// share's files read-only under its token; anything else is a bare 404, as if
// nothing were served there.
//
// The tunnel runs only while there are shares: the first one starts it, with
// a new random hostname, and removing the last stops it. Shares live in memory
// and their files in -data, so a restart ends them all. Tokens are never
// logged.
package main

import (
	"archive/tar"
	"bufio"
	"context"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"net/url"
	"os"
	"os/exec"
	"path"
	"path/filepath"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"sync"
	"time"
)

// What cloudflared prints once the quick tunnel is up.
var tunnelURL = regexp.MustCompile(`https://[a-z0-9-]+\.trycloudflare\.com`)

type share struct {
	ID      string            `json:"id"`
	URL     string            `json:"url"`
	Entry   string            `json:"entry"`
	Expires time.Time         `json:"expires"`
	Labels  map[string]string `json:"labels"`
	token   string
	dir     string
	files   map[string]bool
	expiry  *time.Timer
}

// tunnel is one run of cloudflared. ready closes once host is known or the
// run is over.
type tunnel struct {
	host  string
	ready chan struct{}
	stop  context.CancelFunc
}

type service struct {
	tunnelCommand string
	origin        string
	data          string
	hours         []int
	maxShares     int
	maxSize       int64
	startTimeout  time.Duration
	// How long a dead tunnel waits before starting again.
	retry time.Duration
	// What a share's hours are; tests shorten it.
	unit time.Duration

	mu      sync.Mutex
	shares  map[string]*share
	byToken map[string]*share
	tunnel  *tunnel
}

func main() {
	log.SetFlags(0)
	api := flag.String("api", "/run/share/api.sock", "Unix socket the API listens on")
	origin := flag.String("origin", "127.0.0.1:8080", "loopback address of the origin the tunnel forwards to")
	tunnelCommand := flag.String("tunnel", "cloudflared", "cloudflared")
	data := flag.String("data", "/data", "directory keeping the shared files")
	hours := flag.String("hours", "1,24,72,168", "durations a share may last, in hours")
	maxShares := flag.Int("max-shares", 10, "shares running at once")
	maxSize := flag.Int64("max-size", 256<<20, "largest share, in bytes")
	startTimeout := flag.Duration("start-timeout", time.Minute, "how long the tunnel may take to come up")
	flag.Parse()

	s := &service{tunnelCommand: *tunnelCommand, origin: *origin, data: *data, maxShares: *maxShares, maxSize: *maxSize,
		startTimeout: *startTimeout, retry: 5 * time.Second, unit: time.Hour, shares: map[string]*share{}, byToken: map[string]*share{}}
	for _, field := range strings.Split(*hours, ",") {
		h, err := strconv.Atoi(strings.TrimSpace(field))
		if err != nil || h < 1 {
			log.Fatalf("-hours: %q isn't a number of hours", field)
		}
		s.hours = append(s.hours, h)
	}
	if err := s.run(*api); err != nil {
		log.Fatal(err)
	}
}

// run serves the origin and the API until one fails.
func (s *service) run(api string) error {
	// Files left by a previous run belong to shares that ended with it.
	entries, _ := os.ReadDir(s.data)
	for _, entry := range entries {
		os.RemoveAll(filepath.Join(s.data, entry.Name()))
	}
	originListener, err := net.Listen("tcp", s.origin)
	if err != nil {
		return err
	}
	os.Remove(api)
	apiListener, err := net.Listen("unix", api)
	if err != nil {
		return err
	}
	// The socket's directory decides who may use it.
	if err := os.Chmod(api, 0o660); err != nil {
		return err
	}
	log.Printf("API on %s, origin on %s", api, originListener.Addr())
	failed := make(chan error, 2)
	go func() { failed <- serve(originListener, s.serveOrigin()) }()
	go func() { failed <- serve(apiListener, s.serveAPI()) }()
	return <-failed
}

func serve(listener net.Listener, handler http.Handler) error {
	return (&http.Server{Handler: handler, ReadHeaderTimeout: 10 * time.Second,
		// Its errors could name request paths, and so tokens.
		ErrorLog: log.New(io.Discard, "", 0)}).Serve(listener)
}

type statusError struct {
	status  int
	message string
}

func (e *statusError) Error() string { return e.message }

func errStatus(status int, format string, args ...any) error {
	return &statusError{status, fmt.Sprintf(format, args...)}
}

func (s *service) serveAPI() http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var err error
		switch id, isOne := strings.CutPrefix(r.URL.Path, "/shares/"); {
		case r.URL.Path == "/shares" && r.Method == http.MethodGet:
			err = writeJSON(w, s.list())
		case r.URL.Path == "/shares" && r.Method == http.MethodPost:
			var created share
			if created, err = s.create(r); err == nil {
				err = writeJSON(w, created)
			}
		case isOne && r.Method == http.MethodDelete:
			if err = s.remove(id, "revoked"); err == nil {
				w.WriteHeader(http.StatusNoContent)
			}
		default:
			err = errStatus(http.StatusNotFound, "unknown request %s %s", r.Method, r.URL.Path)
		}
		if err != nil {
			var status *statusError
			if !errors.As(err, &status) {
				log.Printf("%s %s: %v", r.Method, r.URL.Path, err)
				status = &statusError{http.StatusInternalServerError, "internal error"}
			}
			http.Error(w, status.message, status.status)
		}
	})
}

// list answers the running shares, soonest to expire first, with their URLs
// at the tunnel's current hostname.
func (s *service) list() []share {
	s.mu.Lock()
	defer s.mu.Unlock()
	listed := []share{}
	for _, sh := range s.shares {
		listed = append(listed, s.present(sh))
	}
	slices.SortFunc(listed, func(a, b share) int { return a.Expires.Compare(b.Expires) })
	return listed
}

// present is sh as the API shows it. Callers hold s.mu.
func (s *service) present(sh *share) share {
	shown := *sh
	shown.URL = ""
	if s.tunnel != nil && s.tunnel.host != "" {
		// A directory's index.html is its own URL.
		entry := sh.Entry
		if entry == "index.html" || strings.HasSuffix(entry, "/index.html") {
			entry = strings.TrimSuffix(entry, "index.html")
		}
		shown.URL = s.tunnel.host + "/" + sh.token + "/" + (&url.URL{Path: entry}).EscapedPath()
	}
	return shown
}

// create keeps the request's files as a new share and answers it once the
// tunnel is up.
func (s *service) create(r *http.Request) (share, error) {
	query := r.URL.Query()
	hours, err := strconv.Atoi(query.Get("hours"))
	if err != nil || !slices.Contains(s.hours, hours) {
		return share{}, errStatus(http.StatusBadRequest, "a share lasts one of %v hours", s.hours)
	}
	labels := map[string]string{}
	for _, label := range query["label"] {
		key, value, ok := strings.Cut(label, "=")
		if !ok || key == "" {
			return share{}, errStatus(http.StatusBadRequest, "a label is key=value, not %q", label)
		}
		labels[key] = value
	}
	sh := &share{ID: randomHex(4), Entry: query.Get("entry"), Labels: labels, token: randomHex(16),
		Expires: time.Now().Add(time.Duration(hours) * s.unit).UTC()}
	sh.dir = filepath.Join(s.data, sh.ID)
	if sh.files, err = s.unpack(r.Body, sh.dir); err != nil {
		os.RemoveAll(sh.dir)
		return share{}, err
	}
	if sh.Entry != "" && !sh.files[sh.Entry] {
		os.RemoveAll(sh.dir)
		return share{}, errStatus(http.StatusBadRequest, "the entry %q isn't one of the files", sh.Entry)
	}

	s.mu.Lock()
	if len(s.shares) >= s.maxShares {
		s.mu.Unlock()
		os.RemoveAll(sh.dir)
		return share{}, errStatus(http.StatusTooManyRequests, "%d shares are already running; remove one first", s.maxShares)
	}
	s.shares[sh.ID], s.byToken[sh.token] = sh, sh
	sh.expiry = time.AfterFunc(time.Until(sh.Expires), func() { s.remove(sh.ID, "expired") })
	t := s.startTunnel()
	s.mu.Unlock()

	select {
	case <-t.ready:
	case <-time.After(s.startTimeout):
	case <-r.Context().Done():
	}
	s.mu.Lock()
	up := t.host != ""
	shown := s.present(sh)
	s.mu.Unlock()
	if !up {
		s.remove(sh.ID, "dropped: the tunnel didn't come up")
		return share{}, errStatus(http.StatusBadGateway, "the tunnel didn't come up")
	}
	log.Printf("share %s %v is up until %s", sh.ID, sh.Labels, sh.Expires.Format(time.RFC3339))
	return shown, nil
}

// unpack writes a tar's regular files under dir, refusing any path that
// would leave it, and answers their paths.
func (s *service) unpack(body io.Reader, dir string) (map[string]bool, error) {
	files := map[string]bool{}
	archive := tar.NewReader(body)
	var total int64
	for {
		header, err := archive.Next()
		if errors.Is(err, io.EOF) {
			break
		}
		if err != nil {
			return nil, errStatus(http.StatusBadRequest, "the body isn't a tar: %v", err)
		}
		if header.Typeflag == tar.TypeDir {
			continue
		}
		name := header.Name
		if header.Typeflag != tar.TypeReg || !validPath(name) {
			return nil, errStatus(http.StatusBadRequest, "refusing %q: only regular files at relative paths", name)
		}
		if total += header.Size; total > s.maxSize {
			return nil, errStatus(http.StatusRequestEntityTooLarge, "a share holds at most %d bytes", s.maxSize)
		}
		target := filepath.Join(dir, filepath.FromSlash(name))
		if err := os.MkdirAll(filepath.Dir(target), 0o700); err != nil {
			return nil, err
		}
		file, err := os.OpenFile(target, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0o600)
		if err != nil {
			return nil, errStatus(http.StatusBadRequest, "refusing %q: %v", name, err)
		}
		_, err = io.Copy(file, archive)
		if closeErr := file.Close(); err == nil {
			err = closeErr
		}
		if err != nil {
			return nil, err
		}
		files[name] = true
	}
	if len(files) == 0 {
		return nil, errStatus(http.StatusBadRequest, "a share needs files")
	}
	return files, nil
}

// validPath accepts slash-separated relative paths without empty, "." or
// ".." segments or control characters.
func validPath(name string) bool {
	if name == "" || len(name) > 1024 || strings.ContainsAny(name, "\\\x00") || path.IsAbs(name) {
		return false
	}
	for _, segment := range strings.Split(name, "/") {
		if segment == "" || segment == "." || segment == ".." {
			return false
		}
		for _, char := range segment {
			if char < 0x20 || char == 0x7f {
				return false
			}
		}
	}
	return true
}

// remove stops a share and deletes its files; the last one stops the tunnel.
func (s *service) remove(id, why string) error {
	s.mu.Lock()
	sh := s.shares[id]
	if sh == nil {
		s.mu.Unlock()
		return errStatus(http.StatusNotFound, "no share %s", id)
	}
	delete(s.shares, id)
	delete(s.byToken, sh.token)
	sh.expiry.Stop()
	if len(s.shares) == 0 && s.tunnel != nil {
		s.tunnel.stop()
		s.tunnel = nil
	}
	s.mu.Unlock()
	os.RemoveAll(sh.dir)
	log.Printf("share %s %s", id, why)
	return nil
}

// startTunnel answers the running tunnel, starting one if there's none.
// Callers hold s.mu.
func (s *service) startTunnel() *tunnel {
	if s.tunnel != nil {
		return s.tunnel
	}
	ctx, cancel := context.WithCancel(context.Background())
	t := &tunnel{ready: make(chan struct{}), stop: cancel}
	s.tunnel = t
	command := exec.CommandContext(ctx, s.tunnelCommand, "tunnel", "--no-autoupdate", "--url", "http://"+s.origin)
	command.WaitDelay = 5 * time.Second
	output, err := command.StderrPipe()
	if err == nil {
		err = command.Start()
	}
	if err != nil {
		log.Printf("tunnel: %v", err)
		close(t.ready)
		s.tunnel = nil
		cancel()
		return t
	}
	log.Print("tunnel starting")
	go func() {
		lines := bufio.NewScanner(output)
		for lines.Scan() {
			if host := tunnelURL.FindString(lines.Text()); host != "" {
				s.mu.Lock()
				if t.host == "" {
					t.host = host
					close(t.ready)
					log.Printf("tunnel up at %s", host)
				}
				s.mu.Unlock()
			}
		}
		err := command.Wait()
		s.mu.Lock()
		defer s.mu.Unlock()
		if t.host == "" {
			close(t.ready)
		}
		if s.tunnel != t {
			log.Print("tunnel stopped")
			return
		}
		// It died under running shares: they come back at a new hostname,
		// trying again until one comes up or they've all ended.
		log.Printf("tunnel exited: %v", err)
		s.tunnel = nil
		if len(s.shares) > 0 {
			time.AfterFunc(s.retry, func() {
				s.mu.Lock()
				defer s.mu.Unlock()
				if s.tunnel == nil && len(s.shares) > 0 {
					s.startTunnel()
				}
			})
		}
	}()
	return t
}

// serveOrigin serves each share's files, read-only, under its token.
func (s *service) serveOrigin() http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		token, file, slash := strings.Cut(strings.TrimPrefix(r.URL.Path, "/"), "/")
		s.mu.Lock()
		sh := s.byToken[token]
		s.mu.Unlock()
		// Without a share's token there's nothing to see: a bare 404, with no
		// body or header of ours to tell scrapers what runs here.
		if sh == nil || !time.Now().Before(sh.Expires) {
			w.WriteHeader(http.StatusNotFound)
			return
		}
		// Revoking must work at once, so nothing caches; links out mustn't
		// carry the token in a Referer.
		w.Header().Set("Cache-Control", "no-store")
		w.Header().Set("Referrer-Policy", "no-referrer")
		w.Header().Set("X-Robots-Tag", "noindex, nofollow")
		w.Header().Set("X-Content-Type-Options", "nosniff")
		if r.Method != http.MethodGet && r.Method != http.MethodHead {
			http.Error(w, "read-only", http.StatusMethodNotAllowed)
			return
		}
		// Relative links resolve against the directory.
		if !slash {
			http.Redirect(w, r, "/"+token+"/", http.StatusFound)
			return
		}
		if file == "" || strings.HasSuffix(file, "/") {
			file += "index.html"
		}
		if !sh.files[file] {
			http.NotFound(w, r)
			return
		}
		f, err := os.Open(filepath.Join(sh.dir, filepath.FromSlash(file)))
		if err != nil {
			http.NotFound(w, r)
			return
		}
		defer f.Close()
		info, err := f.Stat()
		if err != nil {
			http.NotFound(w, r)
			return
		}
		// Sets the type from the extension and answers ranges, for PDFs and media.
		http.ServeContent(w, r, file, info.ModTime(), f)
	})
}

func writeJSON(w http.ResponseWriter, value any) error {
	w.Header().Set("Content-Type", "application/json")
	return json.NewEncoder(w).Encode(value)
}

func randomHex(size int) string {
	data := make([]byte, size)
	rand.Read(data)
	return hex.EncodeToString(data)
}
