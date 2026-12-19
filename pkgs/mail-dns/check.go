package main

import (
	"encoding/json"
	"fmt"
	"log"
	"net/http"
	"net/netip"
	"net/url"
	"regexp"
	"slices"
	"strconv"
	"strings"
)

const (
	dohURL         = "https://cloudflare-dns.com/dns-query"
	spfLookupLimit = 10
)

// resolver answers a DNS query with each answer's data, as DNS presents it.
type resolver func(name, rtype string) []string

func doh(name, rtype string) []string {
	query := url.Values{"name": {name}, "type": {rtype}}
	request, err := http.NewRequest("GET", dohURL+"?"+query.Encode(), nil)
	if err != nil {
		log.Fatal(err)
	}
	request.Header.Set("Accept", "application/dns-json")
	response, err := http.DefaultClient.Do(request)
	if err != nil {
		log.Fatalf("DNS %s %s: %v", rtype, name, err)
	}
	defer response.Body.Close()
	if response.StatusCode != http.StatusOK {
		log.Fatalf("DNS %s %s: %s", rtype, name, response.Status)
	}
	var result struct {
		Answer []struct {
			Type int    `json:"type"`
			Data string `json:"data"`
		}
	}
	if err := json.NewDecoder(response.Body).Decode(&result); err != nil {
		log.Fatalf("DNS %s %s: %v", rtype, name, err)
	}
	code := map[string]int{"A": 1, "CNAME": 5, "MX": 15, "TXT": 16}[rtype]
	var data []string
	for _, answer := range result.Answer {
		if answer.Type == code {
			data = append(data, answer.Data)
		}
	}
	return data
}

func spfRecords(domain string, resolve resolver) []string {
	var records []string
	for _, data := range resolve(domain, "TXT") {
		if record := txtValue(data); strings.HasPrefix(strings.ToLower(record), "v=spf1 ") {
			records = append(records, record)
		}
	}
	return records
}

func spfTerms(record string) []string {
	return strings.Fields(record)[1:]
}

var spfLookupTerm = regexp.MustCompile(`^(a|mx|ptr|exists)([:/]|$)`)

// spfLookups is how many DNS lookups evaluating domain's SPF can cost (limit: 10).
func spfLookups(domain string, resolve resolver) int {
	records := spfRecords(domain, resolve)
	if len(records) != 1 {
		return 0
	}
	count := 0
	for _, term := range spfTerms(records[0]) {
		mechanism := strings.ToLower(strings.TrimLeft(term, "+-~?"))
		if strings.HasPrefix(mechanism, "include:") || strings.HasPrefix(mechanism, "redirect=") {
			count += 1 + spfLookups(term[strings.IndexAny(term, ":=")+1:], resolve)
		} else if spfLookupTerm.MatchString(mechanism) {
			count++
		}
	}
	return count
}

// kind[:target or =target][/prefix], e.g. ip4:192.0.2.0/24, mx, a:host/24
var spfTerm = regexp.MustCompile(`(?i)^([a-z0-9]+)(?:[:=]([^/]*))?(?:/(\d+))?(?://\d+)?$`)

func inNetwork(address netip.Addr, host, bits string) bool {
	if bits == "" {
		bits = "32"
	}
	network, err := netip.ParsePrefix(host + "/" + bits)
	return err == nil && network.Masked().Contains(address)
}

// spfPasses is whether domain's SPF gives ip a pass. An error is a permerror:
// receivers fail SPF outright instead of evaluating on.
func spfPasses(domain, ip string, resolve resolver) (bool, error) {
	records := spfRecords(domain, resolve)
	if len(records) != 1 {
		return false, fmt.Errorf("%s has %d SPF records, want one", domain, len(records))
	}
	address, err := netip.ParseAddr(ip)
	if err != nil {
		return false, err
	}
	redirect := ""
	for _, term := range spfTerms(records[0]) {
		qualifier := byte('+')
		if strings.IndexByte("+-~?", term[0]) >= 0 {
			qualifier = term[0]
		}
		parsed := spfTerm.FindStringSubmatch(strings.TrimLeft(term, "+-~?"))
		if parsed == nil {
			continue
		}
		kind, target, prefix := strings.ToLower(parsed[1]), parsed[2], parsed[3]
		if target == "" {
			target = domain
		}
		matched := false
		switch kind {
		case "redirect":
			redirect = target
			continue
		case "all":
			matched = true
		case "ip4":
			matched = inNetwork(address, target, prefix)
		case "include":
			if matched, err = spfPasses(target, ip, resolve); err != nil {
				return false, err
			}
		case "a", "mx":
			hosts := []string{target}
			if kind == "mx" {
				hosts = nil
				for _, data := range resolve(target, "MX") {
					fields := strings.Fields(data)
					hosts = append(hosts, strings.TrimRight(fields[len(fields)-1], "."))
				}
			}
			for _, host := range hosts {
				for _, a := range resolve(host, "A") {
					matched = matched || inNetwork(address, a, prefix)
				}
			}
		}
		if matched {
			return qualifier == '+', nil
		}
	}
	if redirect == "" {
		return false, nil
	}
	return spfPasses(redirect, ip, resolve)
}

// dmarcPolicies is the p= of every DMARC record at domain. The version must
// be the first tag, or receivers ignore the record.
func dmarcPolicies(domain string, resolve resolver) []string {
	var policies []string
	for _, data := range resolve("_dmarc."+domain, "TXT") {
		tags := strings.Split(txtValue(data), ";")
		key, version, _ := strings.Cut(tags[0], "=")
		if strings.TrimSpace(key) != "v" || strings.TrimSpace(version) != "DMARC1" {
			continue
		}
		policy := ""
		for _, tag := range tags[1:] {
			if key, value, _ := strings.Cut(tag, "="); strings.TrimSpace(key) == "p" {
				policy = strings.TrimSpace(value)
			}
		}
		policies = append(policies, policy)
	}
	return policies
}

// check is every problem public DNS has with the spec's records and its
// domains' SPF and DMARC.
func check(spec Spec, resolve resolver) []string {
	var problems []string
	for _, want := range spec.Records {
		var owned []Record
		for _, data := range resolve(want.Name, want.Type) {
			found := Record{Name: want.Name, Type: want.Type, Content: data}
			if want.Type == "MX" {
				priority, host, _ := strings.Cut(data, " ")
				if number, err := strconv.Atoi(priority); err == nil {
					found.Content, found.Priority = host, &number
				}
			}
			if owns(want, found) {
				owned = append(owned, found)
			}
		}
		if !slices.ContainsFunc(owned, func(record Record) bool { return same(want, record) }) {
			values := []string{}
			for _, record := range owned {
				values = append(values, value(record))
			}
			found := "nothing"
			if len(values) > 0 {
				found = strings.Join(values, ", ")
			}
			problems = append(problems, fmt.Sprintf("%s %s: want %s, found %s", want.Type, want.Name, value(want), found))
		} else if len(owned) > 1 {
			problems = append(problems, fmt.Sprintf("%s %s: %d records, want one", want.Type, want.Name, len(owned)))
		}
	}

	ips := resolve(spec.FQDN, "A")
	for _, domain := range spec.Domains {
		if records := spfRecords(domain, resolve); len(records) != 1 {
			problems = append(problems, fmt.Sprintf("SPF %s: %d records, want one", domain, len(records)))
		} else {
			if lookups := spfLookups(domain, resolve); lookups > spfLookupLimit {
				problems = append(problems, fmt.Sprintf("SPF %s: %d DNS lookups, over the limit of %d", domain, lookups, spfLookupLimit))
			}
			for _, ip := range ips {
				passes, err := spfPasses(domain, ip, resolve)
				if err != nil {
					problems = append(problems, fmt.Sprintf("SPF %s: fails for every sender: %v", domain, err))
				} else if !passes {
					problems = append(problems, fmt.Sprintf("SPF %s: does not allow %s (%s)", domain, spec.FQDN, ip))
				}
			}
		}
		policies := dmarcPolicies(domain, resolve)
		if len(policies) != 1 || !slices.Contains([]string{"none", "quarantine", "reject"}, policies[0]) {
			problems = append(problems, fmt.Sprintf("DMARC %s: want one record at _dmarc.%s with p=none, quarantine or reject", domain, domain))
		}
	}
	return problems
}
