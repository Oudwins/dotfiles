// Command issue-inbox files the problems a server finds in itself as issues in
// the homelab inbox, a Forgejo repo agents work through at their own pace
// (modules/nixos/services/issue-inbox).
//
//	issue-inbox sweep                      run every check, file what's new
//	issue-inbox report -key K -title T [-body B]   file a report by hand
//
// Each problem is fingerprinted by host, kind and key and filed once: a new
// one opens an issue, one that comes back gets a comment on its issue, which
// is reopened if it was closed. sweep remembers what is still present between
// runs, so a problem is filed again only after it went away. A problem that
// failed to file is retried on the next run.
//
// Configured by ISSUE_INBOX_URL (Forgejo), ISSUE_INBOX_REPO (owner/name),
// ISSUE_INBOX_TOKEN_FILE, ISSUE_INBOX_HOST and, for sweep, ISSUE_INBOX_STATE
// (the state file).
package main

import (
	"bufio"
	"bytes"
	"cmp"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"log"
	"net/http"
	"os"
	"os/exec"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"syscall"
	"time"
)

// A problem found on this host. Key identifies it within its kind (a unit, a
// mount point, a disk, a log pattern); Title and Body only describe it.
type problem struct {
	Kind, Key, Title, Body string
}

func main() {
	log.SetFlags(0)
	if len(os.Args) < 2 {
		log.Fatal("usage: issue-inbox sweep | report -key K -title T [-body B]")
	}
	in, err := newInbox()
	if err != nil {
		log.Fatal(err)
	}
	switch os.Args[1] {
	case "sweep":
		err = sweep(in, os.Getenv("ISSUE_INBOX_STATE"), detect)
	case "report":
		flags := flag.NewFlagSet("report", flag.ExitOnError)
		key := flags.String("key", "", "what the report is about; reports with the same key share an issue")
		title := flags.String("title", "", "issue title")
		body := flags.String("body", "", "issue body")
		flags.Parse(os.Args[2:])
		if *key == "" || *title == "" {
			log.Fatal("report needs -key and -title")
		}
		err = in.file(problem{Kind: "manual", Key: *key, Title: *title, Body: *body})
	default:
		err = fmt.Errorf("unknown command %q", os.Args[1])
	}
	if err != nil {
		log.Fatal(err)
	}
}

// sweep files every problem detect finds that wasn't present on the last run.
func sweep(in *inbox, statePath string, detect func() ([]problem, []error)) error {
	problems, errs := detect()
	previous := map[string]time.Time{}
	if data, err := os.ReadFile(statePath); err == nil {
		if err := json.Unmarshal(data, &previous); err != nil {
			return fmt.Errorf("%s: %w", statePath, err)
		}
	} else if !errors.Is(err, os.ErrNotExist) {
		return err
	}
	present := map[string]time.Time{}
	for _, p := range problems {
		fp := in.fingerprint(p)
		if _, ok := present[fp]; ok {
			continue
		}
		if since, ok := previous[fp]; ok {
			present[fp] = since
			continue
		}
		if err := in.file(p); err != nil {
			errs = append(errs, err)
			continue
		}
		present[fp] = time.Now().UTC()
	}
	data, err := json.MarshalIndent(present, "", "  ")
	if err != nil {
		return err
	}
	tmp := statePath + ".tmp"
	if err := os.WriteFile(tmp, data, 0o600); err != nil {
		return err
	}
	if err := os.Rename(tmp, statePath); err != nil {
		return err
	}
	return errors.Join(errs...)
}

// Forgejo

type inbox struct {
	url, token, repo, host string
	client                 *http.Client
	labels                 map[string]int64 // by name, loaded on first use
	issues                 []issue          // this host's, loaded on first use
}

type issue struct {
	Number int64  `json:"number"`
	State  string `json:"state"`
	Body   string `json:"body"`
}

func newInbox() (*inbox, error) {
	in := &inbox{
		url:    strings.TrimSuffix(os.Getenv("ISSUE_INBOX_URL"), "/"),
		repo:   os.Getenv("ISSUE_INBOX_REPO"),
		host:   os.Getenv("ISSUE_INBOX_HOST"),
		client: &http.Client{Timeout: 30 * time.Second},
	}
	if in.url == "" || in.repo == "" || in.host == "" {
		return nil, errors.New("ISSUE_INBOX_URL, ISSUE_INBOX_REPO and ISSUE_INBOX_HOST must be set")
	}
	token, err := os.ReadFile(os.Getenv("ISSUE_INBOX_TOKEN_FILE"))
	if err != nil {
		return nil, fmt.Errorf("reading ISSUE_INBOX_TOKEN_FILE: %w", err)
	}
	in.token = strings.TrimSpace(string(token))
	return in, nil
}

func (in *inbox) fingerprint(p problem) string {
	sum := sha256.Sum256([]byte(in.host + "\x00" + p.Kind + "\x00" + p.Key))
	return hex.EncodeToString(sum[:8])
}

// marker ties an issue to its fingerprint, hidden in the rendered body.
func marker(fp string) string { return "<!-- issue-inbox:" + fp + " -->" }

// file opens an issue for p, or comments on (and reopens) the one it has.
func (in *inbox) file(p problem) error {
	fp := in.fingerprint(p)
	found, err := in.find(fp)
	if err != nil {
		return err
	}
	now := time.Now().UTC().Format(time.RFC3339)
	repo := "/repos/" + in.repo
	if found == nil {
		var labels []int64
		for _, name := range []string{"inbox", "host/" + in.host, "kind/" + p.Kind} {
			id, err := in.label(name)
			if err != nil {
				return err
			}
			labels = append(labels, id)
		}
		var created issue
		body := fmt.Sprintf("Found on **%s** at %s.\n\n%s\n\n%s", in.host, now, p.Body, marker(fp))
		if err := in.call("POST", repo+"/issues", map[string]any{
			"title":  in.host + ": " + p.Title,
			"body":   body,
			"labels": labels,
		}, &created); err != nil {
			return fmt.Errorf("filing %q: %w", p.Title, err)
		}
		in.issues = append(in.issues, created)
		log.Printf("filed #%d %s: %s", created.Number, in.host, p.Title)
		return nil
	}
	comment := "Seen again at " + now + "."
	if found.State == "closed" {
		if err := in.call("PATCH", fmt.Sprintf("%s/issues/%d", repo, found.Number), map[string]any{"state": "open"}, nil); err != nil {
			return fmt.Errorf("reopening #%d: %w", found.Number, err)
		}
		found.State = "open"
		comment = "Seen again at " + now + ", so reopened."
	}
	if err := in.call("POST", fmt.Sprintf("%s/issues/%d/comments", repo, found.Number), map[string]any{
		"body": comment + "\n\n" + p.Body,
	}, nil); err != nil {
		return fmt.Errorf("commenting on #%d: %w", found.Number, err)
	}
	log.Printf("updated #%d %s: %s", found.Number, in.host, p.Title)
	return nil
}

func (in *inbox) find(fp string) (*issue, error) {
	if in.issues == nil {
		issues, err := pages[issue](in, "/repos/"+in.repo+"/issues?type=issues&state=all&labels=host/"+in.host)
		if err != nil {
			return nil, err
		}
		in.issues = issues
	}
	for i := range in.issues {
		if strings.Contains(in.issues[i].Body, marker(fp)) {
			return &in.issues[i], nil
		}
	}
	return nil, nil
}

func (in *inbox) label(name string) (int64, error) {
	if in.labels == nil {
		labels, err := pages[struct {
			ID   int64  `json:"id"`
			Name string `json:"name"`
		}](in, "/repos/"+in.repo+"/labels?")
		if err != nil {
			return 0, err
		}
		in.labels = map[string]int64{}
		for _, l := range labels {
			in.labels[l.Name] = l.ID
		}
	}
	if id, ok := in.labels[name]; ok {
		return id, nil
	}
	var created struct {
		ID int64 `json:"id"`
	}
	color := map[string]string{"inbox": "#d73a4a", "host": "#0075ca", "kind": "#5319e7"}[strings.Split(name, "/")[0]]
	if err := in.call("POST", "/repos/"+in.repo+"/labels", map[string]any{"name": name, "color": color}, &created); err != nil {
		return 0, fmt.Errorf("creating label %s: %w", name, err)
	}
	in.labels[name] = created.ID
	return created.ID, nil
}

func (in *inbox) call(method, path string, body, out any) error {
	var reader io.Reader
	if body != nil {
		data, err := json.Marshal(body)
		if err != nil {
			return err
		}
		reader = bytes.NewReader(data)
	}
	req, err := http.NewRequest(method, in.url+"/api/v1"+path, reader)
	if err != nil {
		return err
	}
	req.Header.Set("Authorization", "token "+in.token)
	req.Header.Set("Content-Type", "application/json")
	res, err := in.client.Do(req)
	if err != nil {
		return err
	}
	defer res.Body.Close()
	data, err := io.ReadAll(res.Body)
	if err != nil {
		return err
	}
	if res.StatusCode >= 300 {
		return fmt.Errorf("%s %s: %d %s", method, path, res.StatusCode, data)
	}
	if out == nil || len(data) == 0 {
		return nil
	}
	return json.Unmarshal(data, out)
}

// pages fetches every page of a list; path ends in its query string or "?".
func pages[T any](in *inbox, path string) ([]T, error) {
	all := []T{}
	sep := "&"
	if strings.HasSuffix(path, "?") {
		sep = ""
	}
	for page := 1; ; page++ {
		var items []T
		if err := in.call("GET", fmt.Sprintf("%s%slimit=50&page=%d", path, sep, page), nil, &items); err != nil {
			return nil, err
		}
		if len(items) == 0 {
			return all, nil
		}
		all = append(all, items...)
	}
}

// Checks

const (
	diskFullPercent   = 90
	pressurePercent   = 10 // of the last 5 minutes with every task stalled
	journalMinRepeats = 3  // of an error pattern in the last day
	journalMaxIssues  = 10 // patterns filed per run, most frequent first
	evidenceBytes     = 8000
)

func detect() ([]problem, []error) {
	var problems []problem
	var errs []error
	for _, check := range []func() ([]problem, error){failedUnits, fullDisks, smartHealth, pressure, journalErrors} {
		found, err := check()
		problems = append(problems, found...)
		if err != nil {
			errs = append(errs, err)
		}
	}
	return problems, errs
}

// output runs a command and returns its stdout even when it exits non-zero,
// as systemctl status and smartctl do to report what they found.
func output(name string, args ...string) (string, error) {
	out, err := exec.Command(name, args...).Output()
	var exit *exec.ExitError
	if errors.As(err, &exit) {
		err = nil
	}
	return string(out), err
}

func block(text string) string {
	if len(text) > evidenceBytes {
		text = text[:evidenceBytes] + "\n…"
	}
	return "```\n" + strings.TrimRight(text, "\n") + "\n```"
}

func failedUnits() ([]problem, error) {
	out, err := output("systemctl", "list-units", "--failed", "--output=json", "--no-pager")
	if err != nil {
		return nil, fmt.Errorf("listing failed units: %w", err)
	}
	var units []struct {
		Unit string `json:"unit"`
	}
	if err := json.Unmarshal([]byte(out), &units); err != nil {
		return nil, fmt.Errorf("listing failed units: %w", err)
	}
	var problems []problem
	for _, u := range units {
		status, _ := output("systemctl", "status", "--no-pager", "--lines=40", u.Unit)
		problems = append(problems, problem{
			Kind:  "unit",
			Key:   u.Unit,
			Title: u.Unit + " failed",
			Body:  "`" + u.Unit + "` is in the failed state.\n\n" + block(status),
		})
	}
	return problems, nil
}

// Filesystems that hold data, as opposed to virtual ones like tmpfs or proc.
var diskTypes = []string{"ext2", "ext3", "ext4", "xfs", "btrfs", "zfs", "bcachefs", "f2fs", "vfat"}

type mount struct{ device, path, fsType string }

// parseMounts reads /proc/self/mounts, keeping one mount per data device.
func parseMounts(r io.Reader) []mount {
	var mounts []mount
	seen := map[string]bool{}
	scanner := bufio.NewScanner(r)
	for scanner.Scan() {
		f := strings.Fields(scanner.Text())
		if len(f) < 3 || !slices.Contains(diskTypes, f[2]) || seen[f[0]] {
			continue
		}
		seen[f[0]] = true
		// Spaces and such are octal-escaped, as in "\040".
		path, err := strconv.Unquote(`"` + strings.ReplaceAll(f[1], `"`, `\"`) + `"`)
		if err != nil {
			path = f[1]
		}
		mounts = append(mounts, mount{f[0], path, f[2]})
	}
	return mounts
}

// usedPercent is the share of the space available to users that is taken,
// as df shows it.
func usedPercent(total, free, available uint64) uint64 {
	used := total - free
	if used+available == 0 {
		return 0
	}
	return (used*100 + used + available - 1) / (used + available)
}

func fullDisks() ([]problem, error) {
	f, err := os.Open("/proc/self/mounts")
	if err != nil {
		return nil, err
	}
	defer f.Close()
	var problems []problem
	for _, m := range parseMounts(f) {
		var st syscall.Statfs_t
		if err := syscall.Statfs(m.path, &st); err != nil {
			continue
		}
		size := uint64(st.Bsize)
		percent := usedPercent(st.Blocks, st.Bfree, st.Bavail)
		if percent < diskFullPercent {
			continue
		}
		gib := func(blocks uint64) string { return fmt.Sprintf("%.1f GiB", float64(blocks*size)/(1<<30)) }
		problems = append(problems, problem{
			Kind:  "disk",
			Key:   m.path,
			Title: fmt.Sprintf("%s is %d%% full", m.path, percent),
			Body: fmt.Sprintf("`%s` (%s on `%s`) is %d%% full: %s free of %s.",
				m.path, m.fsType, m.device, percent, gib(st.Bavail), gib(st.Blocks)),
		})
	}
	return problems, nil
}

func smartHealth() ([]problem, error) {
	if _, err := exec.LookPath("smartctl"); err != nil {
		return nil, nil
	}
	out, err := output("smartctl", "--scan-open", "--json")
	if err != nil {
		return nil, fmt.Errorf("scanning disks: %w", err)
	}
	var scan struct {
		Devices []struct{ Name, Type string } `json:"devices"`
	}
	if err := json.Unmarshal([]byte(out), &scan); err != nil {
		return nil, fmt.Errorf("scanning disks: %w", err)
	}
	var problems []problem
	for _, d := range scan.Devices {
		out, err := output("smartctl", "--info", "--health", "--json", "-d", d.Type, d.Name)
		if err != nil {
			return problems, err
		}
		var health struct {
			Model       string `json:"model_name"`
			Serial      string `json:"serial_number"`
			SmartStatus *struct {
				Passed bool `json:"passed"`
			} `json:"smart_status"`
		}
		if json.Unmarshal([]byte(out), &health) != nil || health.SmartStatus == nil || health.SmartStatus.Passed {
			continue
		}
		report, _ := output("smartctl", "--all", "-d", d.Type, d.Name)
		problems = append(problems, problem{
			Kind:  "smart",
			Key:   cmp.Or(health.Serial, d.Name),
			Title: fmt.Sprintf("SMART health check fails on %s (%s)", d.Name, health.Model),
			Body:  "The disk reports that it is failing its SMART self-assessment.\n\n" + block(report),
		})
	}
	return problems, nil
}

// fullAvg300 reads the "full" avg300 of a /proc/pressure file.
func fullAvg300(text string) (float64, bool) {
	for _, line := range strings.Split(text, "\n") {
		if !strings.HasPrefix(line, "full ") {
			continue
		}
		for _, field := range strings.Fields(line) {
			if value, ok := strings.CutPrefix(field, "avg300="); ok {
				v, err := strconv.ParseFloat(value, 64)
				return v, err == nil
			}
		}
	}
	return 0, false
}

func pressure() ([]problem, error) {
	var problems []problem
	for _, resource := range []string{"memory", "io"} {
		data, err := os.ReadFile("/proc/pressure/" + resource)
		if err != nil {
			continue // a kernel without PSI
		}
		avg, ok := fullAvg300(string(data))
		if !ok || avg < pressurePercent {
			continue
		}
		problems = append(problems, problem{
			Kind:  "pressure",
			Key:   resource,
			Title: "Sustained " + resource + " pressure",
			Body: fmt.Sprintf("Every task was stalled on %s for %.0f%% of the last 5 minutes.\n\n%s",
				resource, avg, block(string(data))),
		})
	}
	return problems, nil
}

func journalErrors() ([]problem, error) {
	cmd := exec.Command("journalctl", "--priority=err", "--since=-24h", "--output=json", "--no-pager")
	stdout, err := cmd.StdoutPipe()
	if err != nil {
		return nil, err
	}
	if err := cmd.Start(); err != nil {
		return nil, fmt.Errorf("reading the journal: %w", err)
	}
	patterns, err := groupJournal(stdout)
	if waitErr := cmd.Wait(); err == nil && waitErr != nil {
		err = fmt.Errorf("reading the journal: %w", waitErr)
	}
	return journalProblems(patterns), err
}

type pattern struct {
	source, message string
	count           int
	first, last     time.Time
	samples         []string
}

// groupJournal groups journalctl --output=json entries by source and message,
// with the parts that vary between repeats masked.
func groupJournal(r io.Reader) ([]*pattern, error) {
	byKey := map[string]*pattern{}
	var order []*pattern
	decoder := json.NewDecoder(r)
	for {
		var entry struct {
			Message    json.RawMessage `json:"MESSAGE"`
			Unit       string          `json:"_SYSTEMD_UNIT"`
			Identifier string          `json:"SYSLOG_IDENTIFIER"`
			Realtime   string          `json:"__REALTIME_TIMESTAMP"`
		}
		if err := decoder.Decode(&entry); err == io.EOF {
			break
		} else if err != nil {
			return order, err
		}
		message := journalString(entry.Message)
		if message == "" {
			continue
		}
		source := cmp.Or(entry.Unit, entry.Identifier, "unknown")
		normalized := normalize(message)
		key := source + "\x00" + normalized
		p := byKey[key]
		if p == nil {
			p = &pattern{source: source, message: normalized}
			byKey[key] = p
			order = append(order, p)
		}
		p.count++
		if micros, err := strconv.ParseInt(entry.Realtime, 10, 64); err == nil {
			at := time.UnixMicro(micros).UTC()
			if p.first.IsZero() || at.Before(p.first) {
				p.first = at
			}
			if at.After(p.last) {
				p.last = at
			}
		}
		if len(p.samples) < 3 && !slices.Contains(p.samples, message) {
			p.samples = append(p.samples, message)
		}
	}
	return order, nil
}

// journalString decodes a journal field, which journalctl writes as a string,
// or as an array of bytes when it isn't valid UTF-8.
func journalString(raw json.RawMessage) string {
	var s string
	if json.Unmarshal(raw, &s) == nil {
		return s
	}
	var b []byte
	var ints []int
	if json.Unmarshal(raw, &ints) == nil {
		for _, i := range ints {
			b = append(b, byte(i))
		}
	}
	return strings.ToValidUTF8(string(b), "�")
}

var (
	uuidPattern     = regexp.MustCompile(`[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}`)
	storePattern    = regexp.MustCompile(`/nix/store/[0-9a-z]{32}-`)
	hexPattern      = regexp.MustCompile(`\b(0x[0-9a-fA-F]+|[0-9a-fA-F]{8,})\b`)
	numberPattern   = regexp.MustCompile(`\d+`)
	spacePattern    = regexp.MustCompile(`\s+`)
	maxMessageRunes = 300
)

// normalize masks what varies between repeats of a message: ids, hashes and
// numbers (pids, ports, addresses, sizes, durations).
func normalize(message string) string {
	s := uuidPattern.ReplaceAllString(message, "<uuid>")
	s = storePattern.ReplaceAllString(s, "/nix/store/<hash>-")
	s = hexPattern.ReplaceAllStringFunc(s, func(m string) string {
		if strings.HasPrefix(m, "0x") || strings.ContainsAny(m, "0123456789") {
			return "<hex>"
		}
		return m
	})
	s = numberPattern.ReplaceAllString(s, "N")
	s = strings.TrimSpace(spacePattern.ReplaceAllString(s, " "))
	if runes := []rune(s); len(runes) > maxMessageRunes {
		s = string(runes[:maxMessageRunes]) + "…"
	}
	return s
}

func journalProblems(patterns []*pattern) []problem {
	var recurring []*pattern
	for _, p := range patterns {
		if p.count >= journalMinRepeats {
			recurring = append(recurring, p)
		}
	}
	slices.SortStableFunc(recurring, func(a, b *pattern) int { return b.count - a.count })
	if len(recurring) > journalMaxIssues {
		recurring = recurring[:journalMaxIssues]
	}
	var problems []problem
	for _, p := range recurring {
		title := p.message
		if runes := []rune(title); len(runes) > 80 {
			title = string(runes[:80]) + "…"
		}
		problems = append(problems, problem{
			Kind:  "journal",
			Key:   p.source + " " + p.message,
			Title: "Recurring error in " + p.source + ": " + title,
			Body: fmt.Sprintf("`%s` logged this error %d times in the last 24 hours (%s to %s). Pattern:\n\n%s\n\nSamples:\n\n%s",
				p.source, p.count, p.first.Format(time.RFC3339), p.last.Format(time.RFC3339),
				block(p.message), block(strings.Join(p.samples, "\n"))),
		})
	}
	return problems
}
