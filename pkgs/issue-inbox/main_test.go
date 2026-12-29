package main

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"testing"
)

// fakeForgejo keeps the issues, labels and comments of one repo in memory.
type fakeForgejo struct {
	mu       sync.Mutex
	issues   []map[string]any
	labels   []map[string]any
	comments map[int][]string
}

func (f *fakeForgejo) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	f.mu.Lock()
	defer f.mu.Unlock()
	if r.Header.Get("Authorization") != "token secret" {
		w.WriteHeader(http.StatusUnauthorized)
		return
	}
	var body map[string]any
	json.NewDecoder(r.Body).Decode(&body)
	path := strings.TrimPrefix(r.URL.Path, "/api/v1/repos/tmx/dotfiles")
	page := func(items []map[string]any) []map[string]any {
		if r.URL.Query().Get("page") != "1" {
			return []map[string]any{}
		}
		return items
	}
	reply := func(v any) { json.NewEncoder(w).Encode(v) }
	parts := strings.Split(strings.Trim(path, "/"), "/")
	switch {
	case r.Method == "GET" && path == "/labels":
		reply(page(f.labels))
	case r.Method == "POST" && path == "/labels":
		body["id"] = len(f.labels) + 1
		f.labels = append(f.labels, body)
		reply(body)
	case r.Method == "GET" && path == "/issues":
		var matching []map[string]any
		for _, i := range f.issues {
			if strings.Contains(i["labelNames"].(string), r.URL.Query().Get("labels")) {
				matching = append(matching, i)
			}
		}
		reply(page(matching))
	case r.Method == "POST" && path == "/issues":
		var names []string
		for _, id := range body["labels"].([]any) {
			names = append(names, f.labels[int(id.(float64))-1]["name"].(string))
		}
		body["number"] = len(f.issues) + 1
		body["state"] = "open"
		body["labelNames"] = strings.Join(names, ",")
		f.issues = append(f.issues, body)
		reply(body)
	case len(parts) >= 2 && parts[0] == "issues":
		n, _ := strconv.Atoi(parts[1])
		if r.Method == "PATCH" {
			f.issues[n-1]["state"] = body["state"]
		} else {
			f.comments[n] = append(f.comments[n], body["body"].(string))
		}
		reply(map[string]any{})
	default:
		http.NotFound(w, r)
	}
}

func testInbox(t *testing.T) (*inbox, *fakeForgejo) {
	fake := &fakeForgejo{comments: map[int][]string{}}
	server := httptest.NewServer(fake)
	t.Cleanup(server.Close)
	return &inbox{url: server.URL, token: "secret", repo: "tmx/dotfiles", host: "vela", client: server.Client()}, fake
}

func TestFileOpensCommentsAndReopens(t *testing.T) {
	in, fake := testInbox(t)
	p := problem{Kind: "unit", Key: "foo.service", Title: "foo.service failed", Body: "status"}

	if err := in.file(p); err != nil {
		t.Fatal(err)
	}
	if len(fake.issues) != 1 || fake.issues[0]["title"] != "vela: foo.service failed" {
		t.Fatalf("issues = %v", fake.issues)
	}
	if got := fake.issues[0]["labelNames"]; got != "inbox,host/vela,kind/unit" {
		t.Errorf("labels = %v", got)
	}

	// A fresh run (no cached issues) finds the issue by its marker.
	in.issues, in.labels = nil, nil
	if err := in.file(p); err != nil {
		t.Fatal(err)
	}
	if len(fake.issues) != 1 || len(fake.comments[1]) != 1 || !strings.HasPrefix(fake.comments[1][0], "Seen again at ") {
		t.Fatalf("issues = %d, comments = %v", len(fake.issues), fake.comments)
	}
	if len(fake.labels) != 3 {
		t.Errorf("labels created again: %v", fake.labels)
	}

	fake.issues[0]["state"] = "closed"
	in.issues = nil
	if err := in.file(p); err != nil {
		t.Fatal(err)
	}
	if fake.issues[0]["state"] != "open" || !strings.Contains(fake.comments[1][1], "so reopened") {
		t.Fatalf("state = %v, comments = %v", fake.issues[0]["state"], fake.comments[1])
	}

	// Another host's identical problem is its own issue.
	other := *in
	other.host, other.issues, other.labels = "tubby", nil, nil
	if err := other.file(p); err != nil {
		t.Fatal(err)
	}
	if len(fake.issues) != 2 {
		t.Fatalf("issues = %d", len(fake.issues))
	}
}

func TestSweepFilesOnlyWhatIsNew(t *testing.T) {
	in, fake := testInbox(t)
	state := filepath.Join(t.TempDir(), "state.json")
	a := problem{Kind: "disk", Key: "/", Title: "/ is 95% full"}
	b := problem{Kind: "unit", Key: "b.service", Title: "b.service failed"}
	run := func(problems ...problem) {
		t.Helper()
		in.issues = nil
		if err := sweep(in, state, func() ([]problem, []error) { return problems, nil }); err != nil {
			t.Fatal(err)
		}
	}

	run(a, a)
	run(a, b)
	if len(fake.issues) != 2 || len(fake.comments[1]) != 0 {
		t.Fatalf("still-present problem filed again: issues = %d, comments = %v", len(fake.issues), fake.comments)
	}
	run(b)    // a went away
	run(a, b) // and came back
	if len(fake.issues) != 2 || len(fake.comments[1]) != 1 || len(fake.comments[2]) != 0 {
		t.Fatalf("issues = %d, comments = %v", len(fake.issues), fake.comments)
	}
}

func TestSweepRetriesWhatFailedToFile(t *testing.T) {
	in, fake := testInbox(t)
	state := filepath.Join(t.TempDir(), "state.json")
	p := problem{Kind: "disk", Key: "/", Title: "/ is 95% full"}
	detect := func() ([]problem, []error) { return []problem{p}, nil }

	in.token = "wrong"
	if err := sweep(in, state, detect); err == nil {
		t.Fatal("sweep reported no error")
	}
	in.token, in.issues, in.labels = "secret", nil, nil
	if err := sweep(in, state, detect); err != nil {
		t.Fatal(err)
	}
	if len(fake.issues) != 1 {
		t.Fatalf("issues = %d", len(fake.issues))
	}
}

func TestNormalize(t *testing.T) {
	for _, tc := range []struct{ in, want string }{
		{"Connection to 10.0.0.12:5432 failed after 3021ms", "Connection to N.N.N.N:N failed after Nms"},
		{"job 3f2a9c1e-1d2b-4c3d-8e9f-0a1b2c3d4e5f   timed out", "job <uuid> timed out"},
		{"loading /nix/store/abcdefghijklmnopqrstuvwxyz012345-foo-1.2/lib", "loading /nix/store/<hash>-foo-N.N/lib"},
		{"bad pointer 0xdeadbeef at deadbeef00 in feedface", "bad pointer <hex> at <hex> in feedface"},
	} {
		if got := normalize(tc.in); got != tc.want {
			t.Errorf("normalize(%q) = %q, want %q", tc.in, got, tc.want)
		}
	}
}

func TestJournalPatterns(t *testing.T) {
	lines := []string{
		`{"MESSAGE":"Failed to connect to 10.0.0.1","_SYSTEMD_UNIT":"a.service","__REALTIME_TIMESTAMP":"1700000000000000"}`,
		`{"MESSAGE":"Failed to connect to 10.0.0.2","_SYSTEMD_UNIT":"a.service","__REALTIME_TIMESTAMP":"1700000060000000"}`,
		`{"MESSAGE":"Failed to connect to 10.0.0.2","_SYSTEMD_UNIT":"a.service","__REALTIME_TIMESTAMP":"1700000030000000"}`,
		// The same message from another source is another pattern.
		`{"MESSAGE":"Failed to connect to 10.0.0.1","SYSLOG_IDENTIFIER":"kernel"}`,
		// Not valid UTF-8, so written as bytes ("ab\xff").
		`{"MESSAGE":[97,98,255],"SYSLOG_IDENTIFIER":"kernel"}`,
		`{"MESSAGE":null}`,
	}
	patterns, err := groupJournal(strings.NewReader(strings.Join(lines, "\n")))
	if err != nil {
		t.Fatal(err)
	}
	if len(patterns) != 3 {
		t.Fatalf("patterns = %d", len(patterns))
	}
	first := patterns[0]
	if first.source != "a.service" || first.count != 3 || len(first.samples) != 2 {
		t.Errorf("first = %+v", first)
	}
	if first.first.Unix() != 1700000000 || first.last.Unix() != 1700000060 {
		t.Errorf("first/last = %v %v", first.first, first.last)
	}
	if patterns[2].message != "ab�" {
		t.Errorf("byte message = %q", patterns[2].message)
	}

	problems := journalProblems(patterns)
	if len(problems) != 1 || problems[0].Key != "a.service Failed to connect to N.N.N.N" {
		t.Fatalf("problems = %+v", problems)
	}
}

func TestJournalProblemsKeepsTheMostFrequent(t *testing.T) {
	var patterns []*pattern
	for i := range journalMaxIssues + 5 {
		patterns = append(patterns, &pattern{source: "s", message: strconv.Itoa(i), count: journalMinRepeats + i})
	}
	problems := journalProblems(patterns)
	if len(problems) != journalMaxIssues || problems[0].Key != "s "+strconv.Itoa(journalMaxIssues+4) {
		t.Fatalf("got %d, first %q", len(problems), problems[0].Key)
	}
}

func TestParseMounts(t *testing.T) {
	mounts := parseMounts(strings.NewReader(`/dev/sda2 / ext4 rw 0 0
proc /proc proc rw 0 0
tmpfs /run tmpfs rw 0 0
/dev/sda1 /boot vfat rw 0 0
/dev/sda2 /nix/store ext4 ro 0 0
tank/data /mnt/my\040data zfs rw 0 0
`))
	want := []mount{{"/dev/sda2", "/", "ext4"}, {"/dev/sda1", "/boot", "vfat"}, {"tank/data", "/mnt/my data", "zfs"}}
	if len(mounts) != len(want) {
		t.Fatalf("mounts = %v", mounts)
	}
	for i := range want {
		if mounts[i] != want[i] {
			t.Errorf("mounts[%d] = %v, want %v", i, mounts[i], want[i])
		}
	}
}

func TestUsedPercent(t *testing.T) {
	// df: 100 blocks, 10 free, 5 of them reserved for root -> 90/95 = 95%.
	if got := usedPercent(100, 10, 5); got != 95 {
		t.Errorf("got %d", got)
	}
	if got := usedPercent(0, 0, 0); got != 0 {
		t.Errorf("empty = %d", got)
	}
}

func TestFullAvg300(t *testing.T) {
	avg, ok := fullAvg300("some avg10=1.00 avg60=2.00 avg300=30.00 total=1\nfull avg10=0.50 avg60=4.00 avg300=12.50 total=1\n")
	if !ok || avg != 12.5 {
		t.Errorf("got %v %v", avg, ok)
	}
	if _, ok := fullAvg300("some avg10=0.00 avg60=0.00 avg300=0.00 total=0\n"); ok {
		t.Error("cpu has no full line")
	}
}
