package main

import (
	"context"
	"strings"
	"testing"
)

type fakeTailnet struct {
	st  status
	set []string
}

func (f *fakeTailnet) status(context.Context) (status, error) { return f.st, nil }

func (f *fakeTailnet) setExitNode(_ context.Context, ip string) error {
	f.set = append(f.set, ip)
	for key, p := range f.st.Peer {
		p.ExitNode = ip != "" && p.TailscaleIPs[0] == ip
		f.st.Peer[key] = p
	}
	return nil
}

func newFake() *fakeTailnet {
	return &fakeTailnet{st: status{BackendState: "Running", Peer: map[string]peer{
		"a": {DNSName: "laptop.tail.ts.net.", OS: "linux", TailscaleIPs: []string{"100.1.1.1"}, Online: true, ExitNodeOption: true},
		"b": {DNSName: "phone.tail.ts.net.", OS: "android", TailscaleIPs: []string{"100.1.1.2"}, Online: false, ExitNodeOption: true},
		"c": {DNSName: "printer.tail.ts.net.", TailscaleIPs: []string{"100.1.1.3"}, Online: true},
	}}}
}

func TestUseSetsByIPAndRejectsOthers(t *testing.T) {
	fake := newFake()
	c := &controller{tailnet: fake}
	result, err := c.use(t.Context(), "Laptop")
	if err != nil || result.Current == nil || result.Current.Name != "laptop" || fake.set[0] != "100.1.1.1" {
		t.Fatalf("use laptop: %+v %v %v", result, err, fake.set)
	}
	if len(result.Nodes) != 2 {
		t.Fatalf("only exit node options are listed: %+v", result.Nodes)
	}
	if _, err := c.use(t.Context(), "phone"); err == nil || !strings.Contains(err.Error(), "offline") {
		t.Fatalf("offline node accepted: %v", err)
	}
	if _, err := c.use(t.Context(), "printer"); err == nil || !strings.Contains(err.Error(), "laptop, phone") {
		t.Fatalf("non exit node accepted: %v", err)
	}
	if result, err := c.use(t.Context(), ""); err != nil || result.Current != nil || fake.set[1] != "" {
		t.Fatalf("direct: %+v %v", result, err)
	}
}

func TestClearOfflineFallsBackToDirect(t *testing.T) {
	fake := newFake()
	c := &controller{tailnet: fake}
	if _, err := c.use(t.Context(), "laptop"); err != nil {
		t.Fatal(err)
	}
	if err := c.clearOffline(t.Context()); err != nil || len(fake.set) != 1 {
		t.Fatalf("online exit node cleared: %v %v", err, fake.set)
	}
	laptop := fake.st.Peer["a"]
	laptop.Online = false
	fake.st.Peer["a"] = laptop
	if err := c.clearOffline(t.Context()); err != nil {
		t.Fatal(err)
	}
	result, _ := c.state(t.Context())
	if result.Current != nil || result.Fallback == nil || result.Fallback.From != "laptop" {
		t.Fatalf("no fallback: %+v", result)
	}
	laptop.Online = true
	fake.st.Peer["a"] = laptop
	if result, _ := c.use(t.Context(), "laptop"); result.Fallback != nil {
		t.Fatalf("fallback kept after a new choice: %+v", result)
	}
}
