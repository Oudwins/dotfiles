// Command artifact publishes files, such as HTML reports, at a URL others can open.
//
// It has two backends, chosen with ARTIFACT_BACKEND (each machine's Nix
// config sets the default; the variable overrides it; one never falls back to
// the other):
//
//   - s3: publish holds no credentials. It sends plain requests to
//     ARTIFACT_UPLOAD_URL (Agent Vault's router), which adds the upload
//     server's bearer token, and prints links under ARTIFACT_PUBLIC_URL.
//     `artifact serve` is that upload server.
//   - claude: Claude Artifacts on claude.ai, with this CLI's own OAuth login
//     (artifact -claude-login). See claude.go.
package main

import (
	"bytes"
	"context"
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"io/fs"
	"maps"
	"mime"
	"net/http"
	"net/url"
	"os"
	"os/signal"
	"path/filepath"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"time"
)

const usage = `Usage:
  artifact -claude-login
      Log in to claude.ai for the claude backend (separate from any agent's login).
  artifact publish [-id ID-OR-URL] PATH
      Upload a file or a directory (recursively, skipping hidden files, keeping
      relative paths) and print its URL. -id publishes a new version of an
      existing artifact and keeps its URL. On claude, a directory needs a
      top-level index.html. Manage access in the artifact’s Share menu.
  artifact pull [-version N] ID-OR-URL DEST
      Download an artifact's files into DEST, which must be new or empty.
      -version picks an older version (s3 only; default: the latest).
  artifact list [-json]
      List artifacts, including ones published from other machines (on
      claude: yours and the ones shared with you).
  artifact comments list ID-OR-URL [-all] [-json]
      Show open comment threads (-all: resolved ones too).
  artifact comments reply ID-OR-URL THREAD -m TEXT
  artifact comments resolve ID-OR-URL THREAD [-m TEXT]
      Reply to a thread, or resolve it with an optional last comment. s3 only.
  artifact watch ID-OR-URL [-interval S] [-count N] [-no-comments] [-json]
      Print new versions, comments and resolved threads as they happen.
      -count exits after N events.
  artifact serve [flags]
      Run the s3 backend's upload server (see artifact serve -h).

ARTIFACT_BACKEND (s3 or claude) picks the backend.
`

func main() {
	if len(os.Args) < 2 {
		fmt.Fprint(os.Stderr, usage)
		os.Exit(2)
	}
	var err error
	switch os.Args[1] {
	case "-claude-login", "--claude-login":
		err = claudeLogin()
	case "publish":
		err = publish(os.Args[2:])
	case "pull":
		err = pull(os.Args[2:])
	case "list":
		err = list(os.Args[2:])
	case "comments":
		err = comments(os.Args[2:])
	case "watch":
		err = watch(os.Args[2:])
	case "serve":
		err = serve(os.Args[2:])
	case "-h", "--help", "help":
		fmt.Print(usage)
	default:
		fmt.Fprint(os.Stderr, usage)
		os.Exit(2)
	}
	if err != nil {
		if errors.Is(err, errLogin) {
			fmt.Fprintln(os.Stderr, errClaudeLogin)
		} else {
			fmt.Fprintln(os.Stderr, "artifact:", err)
		}
		os.Exit(1)
	}
}

func backend() (string, error) {
	switch value := os.Getenv("ARTIFACT_BACKEND"); value {
	case "", "s3":
		return "s3", nil
	case "claude":
		return "claude", nil
	default:
		return "", fmt.Errorf("ARTIFACT_BACKEND must be s3 or claude, not %q", value)
	}
}

// parseArgs parses flags anywhere among the arguments, as in
// "watch ID -interval 5", and returns the positional ones. It exits with the
// usage unless there are exactly want of them.
func parseArgs(flags *flag.FlagSet, args []string, want int) []string {
	flags.Usage = func() { fmt.Fprint(flags.Output(), usage) }
	var positional []string
	for {
		flags.Parse(args)
		if flags.NArg() == 0 {
			break
		}
		positional = append(positional, flags.Arg(0))
		args = flags.Args()[1:]
	}
	if len(positional) != want {
		flags.Usage()
		os.Exit(2)
	}
	return positional
}

func printJSON(value any) error {
	encoder := json.NewEncoder(os.Stdout)
	encoder.SetIndent("", "  ")
	return encoder.Encode(value)
}

func errNotSupported(command string) error {
	return fmt.Errorf("%s is not supported by the claude backend; it needs ARTIFACT_BACKEND=s3", command)
}

// The form newID generates. Uploads accept no other IDs, so agents can't pick
// a name another agent also uses; -id only reuses an ID it was given.
var validID = regexp.MustCompile(`^[a-z0-9][a-z0-9-]{0,39}-[0-9a-f]{8}$`)

func publish(args []string) error {
	flags := flag.NewFlagSet("publish", flag.ExitOnError)
	id := flags.String("id", "", "existing artifact to publish into, as its ID or URL (default: a new one)")
	root := parseArgs(flags, args, 1)[0]
	name, err := backend()
	if err != nil {
		return err
	}
	if name == "claude" {
		return claudePublish(*id, root)
	}
	uploadURL, publicURL, err := s3URLs()
	if err != nil {
		return err
	}
	info, err := os.Stat(root)
	if err != nil {
		return err
	}
	// The version this one replaces: the latest, or none for a new artifact.
	base := 0
	if *id == "" {
		*id = newID(root)
	} else if *id, err = s3ID(*id); err != nil {
		return err
	} else {
		var state artifactState
		if err := s3Call(http.MethodGet, "/"+*id, nil, &state); err != nil {
			return err
		}
		base = state.Latest
	}

	// Keys relative to the artifact, mapped to local paths.
	files := map[string]string{}
	if info.IsDir() {
		err = filepath.WalkDir(root, func(file string, entry fs.DirEntry, err error) error {
			if err != nil {
				return err
			}
			if file != root && strings.HasPrefix(entry.Name(), ".") {
				if entry.IsDir() {
					return filepath.SkipDir
				}
				return nil
			}
			if !entry.Type().IsRegular() {
				return nil
			}
			relative, err := filepath.Rel(root, file)
			files[filepath.ToSlash(relative)] = file
			return err
		})
		if err != nil {
			return err
		}
		if len(files) == 0 {
			return fmt.Errorf("%s has no files to publish", root)
		}
	} else {
		files[filepath.Base(root)] = root
	}

	// Each publish uploads a new version, which only replaces the latest once
	// every file is in.
	var reserved struct {
		Version int `json:"version"`
	}
	if err := s3Call(http.MethodPost, "/"+*id+"/versions", map[string]int{"base": base}, &reserved); err != nil {
		return err
	}
	prefix := fmt.Sprintf("%s/@%d/", *id, reserved.Version)
	for _, key := range slices.Sorted(maps.Keys(files)) {
		if err := upload(uploadURL+"/"+escapePath(prefix+key), files[key]); err != nil {
			return fmt.Errorf("upload %s: %w", key, err)
		}
	}
	if err := s3Call(http.MethodPost, fmt.Sprintf("/%s/versions/%d/commit", *id, reserved.Version), nil, nil); err != nil {
		return err
	}

	if !info.IsDir() {
		fmt.Println(publicURL + "/" + escapePath(*id+"/"+filepath.Base(root)))
		return nil
	}
	if _, ok := files["index.html"]; !ok {
		fmt.Fprintln(os.Stderr, "artifact: no index.html, so the URL below lists nothing; link to a file inside it")
	}
	fmt.Println(publicURL + "/" + *id + "/")
	return nil
}

func s3URLs() (string, string, error) {
	uploadURL := strings.TrimRight(os.Getenv("ARTIFACT_UPLOAD_URL"), "/")
	publicURL := strings.TrimRight(os.Getenv("ARTIFACT_PUBLIC_URL"), "/")
	if uploadURL == "" || publicURL == "" {
		return "", "", errors.New("ARTIFACT_UPLOAD_URL and ARTIFACT_PUBLIC_URL must be set")
	}
	return uploadURL, publicURL, nil
}

// s3ID takes an artifact's ID, or its URL under ARTIFACT_PUBLIC_URL.
func s3ID(value string) (string, error) {
	id := value
	if parsed, err := url.Parse(value); err == nil && parsed.Host != "" {
		rest := parsed.Path
		if public, err := url.Parse(strings.TrimRight(os.Getenv("ARTIFACT_PUBLIC_URL"), "/")); err == nil && public.Host == parsed.Host {
			rest = strings.TrimPrefix(rest, public.Path)
		}
		id, _, _ = strings.Cut(strings.TrimPrefix(rest, "/"), "/")
	}
	if !validID.MatchString(id) {
		return "", fmt.Errorf("invalid artifact ID %q: pass the ID of an existing artifact, or its URL (like report-1a2b3c4d)", value)
	}
	return id, nil
}

// newID derives a readable, unique ID from a path: "Q3 Report.html" -> "q3-report-1a2b3c4d".
func newID(file string) string {
	name := strings.TrimSuffix(filepath.Base(file), filepath.Ext(file))
	slug := strings.Trim(regexp.MustCompile(`[^a-z0-9]+`).ReplaceAllString(strings.ToLower(name), "-"), "-")
	if len(slug) > 40 {
		slug = strings.TrimRight(slug[:40], "-")
	}
	if slug == "" {
		slug = "artifact"
	}
	suffix := make([]byte, 4)
	rand.Read(suffix)
	return slug + "-" + hex.EncodeToString(suffix)
}

// s3Call sends a request to the upload server through Agent Vault, with body
// as JSON, and decodes its JSON answer into out.
func s3Call(method, path string, body, out any) error {
	uploadURL, _, err := s3URLs()
	if err != nil {
		return err
	}
	var reader io.Reader
	if body != nil {
		data, _ := json.Marshal(body)
		reader = bytes.NewReader(data)
	}
	request, err := http.NewRequest(method, uploadURL+path, reader)
	if err != nil {
		return err
	}
	request.Header.Set("Content-Type", "application/json")
	response, err := http.DefaultClient.Do(request)
	if err != nil {
		return err
	}
	defer response.Body.Close()
	if response.StatusCode/100 != 2 {
		message, _ := io.ReadAll(io.LimitReader(response.Body, 4096))
		return &apiError{status: response.StatusCode, body: message}
	}
	if out == nil {
		return nil
	}
	return json.NewDecoder(response.Body).Decode(out)
}

func upload(target, file string) error {
	body, err := os.Open(file)
	if err != nil {
		return err
	}
	defer body.Close()
	info, err := body.Stat()
	if err != nil {
		return err
	}
	request, err := http.NewRequest(http.MethodPut, target, body)
	if err != nil {
		return err
	}
	// Without a length Go would send the file chunked, which S3 rejects.
	request.ContentLength = info.Size()
	if info.Size() == 0 {
		request.Body = http.NoBody
	}
	if contentType := mime.TypeByExtension(filepath.Ext(file)); contentType != "" {
		request.Header.Set("Content-Type", contentType)
	}
	response, err := http.DefaultClient.Do(request)
	if err != nil {
		return err
	}
	defer response.Body.Close()
	if response.StatusCode/100 != 2 {
		message, _ := io.ReadAll(io.LimitReader(response.Body, 4096))
		return fmt.Errorf("%s: %s", response.Status, strings.TrimSpace(string(message)))
	}
	return nil
}

func pull(args []string) error {
	flags := flag.NewFlagSet("pull", flag.ExitOnError)
	pick := flags.Int("version", 0, "version to pull (default: the latest); s3 only")
	positional := parseArgs(flags, args, 2)
	id, dest := positional[0], positional[1]
	name, err := backend()
	if err != nil {
		return err
	}
	if name == "claude" {
		if *pick != 0 {
			return errNotSupported("artifact pull -version")
		}
		err = claudePull(id, dest)
	} else {
		err = s3Pull(id, dest, *pick)
	}
	if err != nil {
		return err
	}
	fmt.Fprintln(os.Stderr, "artifact: pulled into", dest)
	return nil
}

// pullFiles writes each key's bytes under dest, which must be new or empty.
// Keys come from the server, so each is checked before anything is written.
func pullFiles(dest string, keys []string, fetch func(key string) ([]byte, error)) error {
	for _, key := range keys {
		if !validKey("a-00000000/" + key) {
			return fmt.Errorf("refusing to write unsafe path %q", key)
		}
	}
	entries, err := os.ReadDir(dest)
	if err != nil && !errors.Is(err, fs.ErrNotExist) {
		return err
	}
	if len(entries) > 0 {
		return fmt.Errorf("%s is not empty; pull into a new or empty directory", dest)
	}
	// Everything is downloaded before anything is written, so a failed pull
	// leaves dest as it was.
	contents := map[string][]byte{}
	for _, key := range keys {
		data, err := fetch(key)
		if err != nil {
			return fmt.Errorf("pull %s: %w", key, err)
		}
		contents[key] = data
	}
	for key, data := range contents {
		file := filepath.Join(dest, filepath.FromSlash(key))
		if err := os.MkdirAll(filepath.Dir(file), 0o755); err != nil {
			return err
		}
		if err := os.WriteFile(file, data, 0o644); err != nil {
			return err
		}
	}
	return nil
}

// listedArtifact is one row of `artifact list`, from either backend.
type listedArtifact struct {
	ID      string       `json:"id"`
	URL     string       `json:"url"`
	Title   string       `json:"title,omitempty"`
	Updated string       `json:"updated"`
	Owner   string       `json:"owner,omitempty"`
	Machine string       `json:"machine,omitempty"`
	Version int          `json:"version,omitempty"`
	Files   []listedFile `json:"files,omitempty"`
	// s3 only: what the index page shows, from the latest version's description.
	Kind    string        `json:"kind,omitempty"`
	Entry   string        `json:"entry,omitempty"`
	Excerpt string        `json:"excerpt,omitempty"`
	Expires string        `json:"expires,omitempty"`
	Threads *threadCounts `json:"threads,omitempty"`
}

type threadCounts struct {
	Open    int `json:"open"`
	ToAgent int `json:"to_agent"`
}

type listedFile struct {
	Path     string `json:"path"`
	Size     int64  `json:"size"`
	Modified string `json:"modified"`
}

func list(args []string) error {
	flags := flag.NewFlagSet("list", flag.ExitOnError)
	asJSON := flags.Bool("json", false, "print JSON")
	parseArgs(flags, args, 0)
	name, err := backend()
	if err != nil {
		return err
	}
	var artifacts []listedArtifact
	if name == "claude" {
		artifacts, err = claudeList()
	} else {
		artifacts, err = s3List()
	}
	if err != nil {
		return err
	}
	if *asJSON {
		if artifacts == nil {
			artifacts = []listedArtifact{}
		}
		return printJSON(artifacts)
	}
	if len(artifacts) == 0 {
		fmt.Fprintln(os.Stderr, "No artifacts.")
	}
	for _, artifact := range artifacts {
		detail := artifact.Title
		if artifact.Files != nil {
			detail = strings.TrimSpace(fmt.Sprintf("%s  v%d, %d files", artifact.Title, artifact.Version, len(artifact.Files)))
		}
		if artifact.Owner != "" {
			detail += " (" + strings.TrimSuffix(artifact.Owner+" on "+artifact.Machine, " on ") + ")"
		}
		fmt.Printf("%s  %s  %s\n", artifact.URL, artifact.Updated, detail)
	}
	return nil
}

func comments(args []string) error {
	flags := flag.NewFlagSet("comments", flag.ExitOnError)
	all := flags.Bool("all", false, "include resolved threads")
	asJSON := flags.Bool("json", false, "print JSON")
	text := flags.String("m", "", "the comment's text")
	want := map[string]int{"list": 1, "reply": 2, "resolve": 2}
	if len(args) == 0 || want[args[0]] == 0 {
		flags.Usage()
		os.Exit(2)
	}
	action := args[0]
	positional := parseArgs(flags, args[1:], want[action])
	name, err := backend()
	if err != nil {
		return err
	}
	if name == "claude" {
		if action != "list" {
			return errNotSupported("artifact comments " + action)
		}
		return claudeCommentsList(positional[0], *all, *asJSON)
	}
	id, err := s3ID(positional[0])
	if err != nil {
		return err
	}
	if action == "list" {
		var state artifactState
		if err := s3Call(http.MethodGet, "/"+id, nil, &state); err != nil {
			return err
		}
		return printThreads(state.Threads, *all, *asJSON)
	}
	if action == "reply" && strings.TrimSpace(*text) == "" {
		return errors.New("comments reply needs -m TEXT")
	}
	action = map[string]string{"reply": "comments", "resolve": "resolve"}[action]
	var changed thread
	if err := s3Call(http.MethodPost, "/"+id+"/threads/"+url.PathEscape(positional[1])+"/"+action, map[string]string{"text": *text}, &changed); err != nil {
		return err
	}
	return printThreads([]thread{changed}, true, *asJSON)
}

func watch(args []string) error {
	flags := flag.NewFlagSet("watch", flag.ExitOnError)
	interval := flags.Float64("interval", 30, "seconds between polls")
	count := flags.Int("count", 0, "exit after this many events (0: never)")
	noComments := flags.Bool("no-comments", false, "watch for new versions only")
	asJSON := flags.Bool("json", false, "print one JSON object per event")
	id := parseArgs(flags, args, 1)[0]
	name, err := backend()
	if err != nil {
		return err
	}
	if *interval <= 0 || *count < 0 {
		return errors.New("-interval must be positive and -count not negative")
	}
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt)
	defer stop()
	every := time.Duration(*interval * float64(time.Second))
	if name == "claude" {
		return claudeWatch(ctx, id, every, *count, !*noComments, *asJSON)
	}
	if id, err = s3ID(id); err != nil {
		return err
	}
	_, publicURL, _ := s3URLs()
	poll := func() (string, []thread, error) {
		var state artifactState
		err := s3Call(http.MethodGet, "/"+id, nil, &state)
		if *noComments {
			state.Threads = nil
		}
		return strconv.Itoa(state.Latest), state.Threads, err
	}
	fatal := func(err error) bool {
		var apiErr *apiError
		return errors.As(err, &apiErr) && apiErr.status/100 == 4
	}
	return watchLoop(ctx, publicURL+"/"+id+"/", poll, fatal, every, *count, *asJSON)
}

// s3List asks the upload server, which lists the bucket with its own key.
func s3List() ([]listedArtifact, error) {
	uploadURL, publicURL, err := s3URLs()
	if err != nil {
		return nil, err
	}
	response, err := http.Get(uploadURL + "/")
	if err != nil {
		return nil, err
	}
	defer response.Body.Close()
	if response.StatusCode != http.StatusOK {
		message, _ := io.ReadAll(io.LimitReader(response.Body, 4096))
		return nil, fmt.Errorf("listing: %s: %s", response.Status, strings.TrimSpace(string(message)))
	}
	var artifacts []listedArtifact
	if err := json.NewDecoder(response.Body).Decode(&artifacts); err != nil {
		return nil, fmt.Errorf("listing: %w", err)
	}
	for index := range artifacts {
		artifacts[index].URL = publicURL + "/" + artifacts[index].ID + "/"
	}
	return artifacts, nil
}

// s3Pull downloads a version's files, the latest unless pick is set, through
// the upload server.
func s3Pull(value, dest string, pick int) error {
	id, err := s3ID(value)
	if err != nil {
		return err
	}
	var state artifactState
	if err := s3Call(http.MethodGet, "/"+id, nil, &state); err != nil {
		return err
	}
	if pick == 0 {
		pick = state.Latest
	}
	index := slices.IndexFunc(state.Versions, func(v version) bool { return v.N == pick })
	if index < 0 || state.Versions[index].Expired {
		return fmt.Errorf("%s has no version %d to pull", id, pick)
	}
	var keys []string
	for _, file := range state.Versions[index].Files {
		keys = append(keys, file.Path)
	}
	uploadURL, _, _ := s3URLs()
	return pullFiles(dest, keys, func(key string) ([]byte, error) {
		response, err := http.Get(uploadURL + "/" + escapePath(fmt.Sprintf("%s/@%d/%s", id, pick, key)))
		if err != nil {
			return nil, err
		}
		defer response.Body.Close()
		if response.StatusCode != http.StatusOK {
			return nil, errors.New(response.Status)
		}
		return io.ReadAll(response.Body)
	})
}

// validKey accepts slash-separated object keys without empty, "." or ".." segments.
func validKey(key string) bool {
	if key == "" || len(key) > 1024 || strings.ContainsAny(key, "\\\x00") {
		return false
	}
	if id, _, ok := strings.Cut(key, "/"); !ok || !validID.MatchString(id) {
		return false
	}
	for _, segment := range strings.Split(key, "/") {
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

// escapePath percent-encodes every byte of each segment except SigV4's
// unreserved characters, so the path sent is the one signed.
func escapePath(key string) string {
	segments := strings.Split(key, "/")
	for index, segment := range segments {
		var escaped strings.Builder
		for _, char := range []byte(segment) {
			if 'A' <= char && char <= 'Z' || 'a' <= char && char <= 'z' || '0' <= char && char <= '9' || strings.IndexByte("-_.~", char) >= 0 {
				escaped.WriteByte(char)
			} else {
				fmt.Fprintf(&escaped, "%%%02X", char)
			}
		}
		segments[index] = escaped.String()
	}
	return strings.Join(segments, "/")
}

// sign adds an AWS Signature Version 4 for S3, covering the host and every
// header already set. X-Amz-Content-Sha256 must already hold the payload hash.
func sign(request *http.Request, accessKey, secretKey, region string, now time.Time) {
	timestamp := now.UTC().Format("20060102T150405Z")
	date := timestamp[:8]
	request.Header.Set("X-Amz-Date", timestamp)

	headers := map[string]string{"host": request.URL.Host}
	for name, values := range request.Header {
		headers[strings.ToLower(name)] = strings.TrimSpace(strings.Join(values, ","))
	}
	names := slices.Sorted(maps.Keys(headers))
	var canonicalHeaders strings.Builder
	for _, name := range names {
		canonicalHeaders.WriteString(name + ":" + headers[name] + "\n")
	}
	signedHeaders := strings.Join(names, ";")

	canonicalRequest := strings.Join([]string{
		request.Method,
		request.URL.EscapedPath(),
		request.URL.RawQuery,
		canonicalHeaders.String(),
		signedHeaders,
		request.Header.Get("X-Amz-Content-Sha256"),
	}, "\n")
	scope := date + "/" + region + "/s3/aws4_request"
	hash := sha256.Sum256([]byte(canonicalRequest))
	stringToSign := "AWS4-HMAC-SHA256\n" + timestamp + "\n" + scope + "\n" + hex.EncodeToString(hash[:])

	key := []byte("AWS4" + secretKey)
	for _, part := range []string{date, region, "s3", "aws4_request"} {
		key = hmacSHA256(key, part)
	}
	signature := hex.EncodeToString(hmacSHA256(key, stringToSign))
	request.Header.Set("Authorization", fmt.Sprintf(
		"AWS4-HMAC-SHA256 Credential=%s/%s, SignedHeaders=%s, Signature=%s",
		accessKey, scope, signedHeaders, signature,
	))
}

func hmacSHA256(key []byte, data string) []byte {
	mac := hmac.New(sha256.New, key)
	mac.Write([]byte(data))
	return mac.Sum(nil)
}
