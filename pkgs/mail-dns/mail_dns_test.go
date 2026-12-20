package main

import (
	"crypto/rand"
	"crypto/rsa"
	"crypto/x509"
	"encoding/pem"
	"maps"
	"reflect"
	"strings"
	"testing"
)

func record(id, rtype, name, content string) Record {
	return Record{ID: id, Type: rtype, Name: name, Content: content}
}

func want(rtype, name, match, content string) Record {
	return Record{Type: rtype, Name: name, Match: match, Content: content}
}

func priority(record Record, value int) Record {
	record.Priority = &value
	return record
}

var spf = want("TXT", "example.com", "v=spf1", "v=spf1 mx -all")

func assertPlan(t *testing.T, got, expected []Change) {
	t.Helper()
	if !reflect.DeepEqual(got, expected) {
		t.Errorf("plan = %+v, want %+v", got, expected)
	}
}

func TestPlanChangesOnlyTheRecordItOwns(t *testing.T) {
	// DNSControl turned the verification record into the SPF here.
	verification := record("1", "TXT", "example.com", `"google-site-verification=abc"`)
	old := record("2", "TXT", "example.com", `"v=spf1 +a +mx ~all"`)
	assertPlan(t, plan([]Record{spf}, []Record{verification, old}), []Change{{Action: "update", Old: old, New: spf}})
}

func TestPlanCreatesAMissingRecordBesideOthers(t *testing.T) {
	verification := record("1", "TXT", "example.com", `"google-site-verification=abc"`)
	assertPlan(t, plan([]Record{spf}, []Record{verification}), []Change{{Action: "create", New: spf}})
}

func TestPlanUpToDateRecordsNeedNothing(t *testing.T) {
	current := record("2", "TXT", "example.com", `"v=spf1 mx -all"`)
	assertPlan(t, plan([]Record{spf}, []Record{current}), nil)
}

func TestPlanDeletesASecondOwnedRecord(t *testing.T) {
	current := record("2", "TXT", "example.com", `"v=spf1 mx -all"`)
	extra := record("3", "TXT", "example.com", `"v=spf1 include:old.example ~all"`)
	assertPlan(t, plan([]Record{spf}, []Record{extra, current}), []Change{{Action: "delete", Old: extra}})
}

func TestPlanLeavesOtherNamesAndTypesAlone(t *testing.T) {
	otherName := record("1", "TXT", "envelope.example.com", `"v=spf1 include:amazonses.com ~all"`)
	otherType := priority(record("2", "MX", "envelope.example.com", "feedback-smtp.example"), 10)
	assertPlan(t, plan([]Record{spf}, []Record{otherName, otherType}), []Change{{Action: "create", New: spf}})
}

func TestPlanMXPriorityCounts(t *testing.T) {
	mx := priority(want("MX", "example.com", "", "mail.example.org"), 10)
	current := priority(record("1", "MX", "example.com", "mail.example.org"), 20)
	assertPlan(t, plan([]Record{mx}, []Record{current}), []Change{{Action: "update", Old: current, New: mx}})
}

func TestPlanChunkedTXTMatchesTheJoinedValue(t *testing.T) {
	key := "v=DKIM1; k=rsa; p=" + strings.Repeat("A", 400)
	dkim := want("TXT", "mail._domainkey.example.com", "", key)
	current := record("1", "TXT", "mail._domainkey.example.com", txtContent(key))
	assertPlan(t, plan([]Record{dkim}, []Record{current}), nil)
}

func TestTXTRoundTrip(t *testing.T) {
	value := strings.Repeat("x", 600)
	content := txtContent(value)
	for _, chunk := range strings.Split(content, " ") {
		if len(chunk) > 257 {
			t.Errorf("chunk of %d characters", len(chunk))
		}
	}
	if got := txtValue(content); got != value {
		t.Errorf("txtValue(txtContent(x)) = %q", got)
	}
}

func TestTXTUnquoted(t *testing.T) {
	if got := txtValue("v=spf1 mx -all"); got != "v=spf1 mx -all" {
		t.Errorf("txtValue = %q", got)
	}
}

func TestDKIMPublicKey(t *testing.T) {
	key, err := rsa.GenerateKey(rand.Reader, 2048)
	if err != nil {
		t.Fatal(err)
	}
	expected, _ := x509.MarshalPKIXPublicKey(&key.PublicKey)
	pkcs8, _ := x509.MarshalPKCS8PrivateKey(key)
	for blockType, der := range map[string][]byte{
		"PRIVATE KEY":     pkcs8,
		"RSA PRIVATE KEY": x509.MarshalPKCS1PrivateKey(key),
	} {
		got, err := dkimPublicKey(pem.EncodeToMemory(&pem.Block{Type: blockType, Bytes: der}))
		if err != nil || !reflect.DeepEqual(got, expected) {
			t.Errorf("%s: wrong public key (%v)", blockType, err)
		}
	}
}

type zone map[[2]string][]string

func (z zone) with(extra zone) zone {
	merged := maps.Clone(z)
	maps.Copy(merged, extra)
	return merged
}

func (z zone) resolve(name, rtype string) []string {
	return z[[2]string{name, rtype}]
}

const server = "192.0.2.25"

var example = zone{
	{"mail.example.org", "A"}:      {server},
	{"example.org", "MX"}:          {"10 mail.example.org."},
	{"example.com", "MX"}:          {"10 mail.example.org."},
	{"_spf.sender.example", "TXT"}: {`"v=spf1 ip4:198.51.100.0/24 ~all"`},
}

func assertPasses(t *testing.T, z zone, ip string, expected bool) {
	t.Helper()
	passes, err := spfPasses("example.com", ip, z.resolve)
	if err != nil || passes != expected {
		t.Errorf("spfPasses(%s) = %v, %v; want %v", ip, passes, err, expected)
	}
}

func TestSPFMXPassesTheServer(t *testing.T) {
	z := example.with(zone{{"example.com", "TXT"}: {`"v=spf1 mx -all"`}})
	assertPasses(t, z, server, true)
	assertPasses(t, z, "203.0.113.1", false)
}

func TestSPFIncludeAndRedirect(t *testing.T) {
	z := example.with(zone{
		{"example.com", "TXT"}: {`"v=spf1 include:_spf.sender.example redirect=example.org"`},
		{"example.org", "TXT"}: {`"v=spf1 mx -all"`},
	})
	assertPasses(t, z, "198.51.100.7", true)
	assertPasses(t, z, server, true)
}

func TestSPFSoftfailIsNotAPass(t *testing.T) {
	assertPasses(t, example.with(zone{{"example.com", "TXT"}: {`"v=spf1 ~mx -all"`}}), server, false)
}

func TestSPFCountsNestedLookups(t *testing.T) {
	z := zone{}
	var includes []string
	for _, name := range []string{"s0", "s1", "s2", "s3", "s4"} {
		includes = append(includes, "include:"+name+".example")
		z[[2]string{name + ".example", "TXT"}] = []string{`"v=spf1 a mx ~all"`}
	}
	z[[2]string{"example.com", "TXT"}] = []string{`"v=spf1 ` + strings.Join(includes, " ") + ` ip4:192.0.2.1 -all"`}
	if got := spfLookups("example.com", z.resolve); got != 15 {
		t.Errorf("spfLookups = %d, want 15", got)
	}
}

func TestSPFTwoRecordsFail(t *testing.T) {
	z := example.with(zone{{"example.com", "TXT"}: {`"v=spf1 mx -all"`, `"v=spf1 -all"`}})
	if _, err := spfPasses("example.com", server, z.resolve); err == nil {
		t.Error("two SPF records passed")
	}
}

func TestSPFIncludeWithoutSPFFailsBeforeLaterTerms(t *testing.T) {
	// A sender dropping its SPF record breaks every message, even ones `mx` would pass.
	z := example.with(zone{{"example.com", "TXT"}: {`"v=spf1 include:gone.example mx -all"`}})
	if _, err := spfPasses("example.com", server, z.resolve); err == nil {
		t.Error("an include without SPF passed")
	}
}
