package main

import (
	"bytes"
	"encoding/json"
	"fmt"
	"io"
	"log"
	"net/http"
	"os"
	"sort"
	"strings"
)

const api = "https://api.cloudflare.com/client/v4"

type cloudflare struct{ token string }

func (cf cloudflare) call(method, path string, body any) []byte {
	var data io.Reader
	if body != nil {
		encoded, err := json.Marshal(body)
		if err != nil {
			log.Fatal(err)
		}
		data = bytes.NewReader(encoded)
	}
	request, err := http.NewRequest(method, api+path, data)
	if err != nil {
		log.Fatal(err)
	}
	request.Header.Set("Authorization", "Bearer "+cf.token)
	request.Header.Set("Content-Type", "application/json")
	response, err := http.DefaultClient.Do(request)
	if err != nil {
		log.Fatalf("Cloudflare %s %s: %v", method, path, err)
	}
	defer response.Body.Close()
	result, err := io.ReadAll(response.Body)
	if err != nil {
		log.Fatalf("Cloudflare %s %s: %v", method, path, err)
	}
	if response.StatusCode >= 300 {
		log.Fatalf("Cloudflare %s %s: %d %s", method, path, response.StatusCode, result)
	}
	return result
}

func pages[T any](cf cloudflare, path string) []T {
	separator := "?"
	if strings.Contains(path, "?") {
		separator = "&"
	}
	var all []T
	for page := 1; ; page++ {
		var result struct {
			Result     []T `json:"result"`
			ResultInfo struct {
				TotalPages int `json:"total_pages"`
			} `json:"result_info"`
		}
		data := cf.call("GET", fmt.Sprintf("%s%sper_page=100&page=%d", path, separator, page), nil)
		if err := json.Unmarshal(data, &result); err != nil {
			log.Fatalf("Cloudflare GET %s: %v", path, err)
		}
		all = append(all, result.Result...)
		if page >= result.ResultInfo.TotalPages {
			return all
		}
	}
}

func (cf cloudflare) zones() map[string]string {
	zones := map[string]string{}
	for _, zone := range pages[struct{ ID, Name string }](cf, "/zones") {
		zones[zone.Name] = zone.ID
	}
	return zones
}

func (cf cloudflare) apply(zoneID string, change Change) {
	body := func(want Record) map[string]any {
		content := want.Content
		if want.Type == "TXT" {
			content = txtContent(value(want))
		}
		data := map[string]any{"type": want.Type, "name": want.Name, "content": content}
		if want.Priority != nil {
			data["priority"] = *want.Priority
		}
		return data
	}

	records := "/zones/" + zoneID + "/dns_records"
	switch change.Action {
	case "create":
		data := body(change.New)
		data["ttl"] = 1
		data["proxied"] = false
		cf.call("POST", records, data)
	case "update":
		cf.call("PATCH", records+"/"+change.Old.ID, body(change.New))
	default:
		cf.call("DELETE", records+"/"+change.Old.ID, nil)
	}
}

// zoneOf is the longest zone name `name` sits in.
func zoneOf(name string, zones map[string]string) string {
	best := ""
	for zone := range zones {
		if (name == zone || strings.HasSuffix(name, "."+zone)) && len(zone) > len(best) {
			best = zone
		}
	}
	return best
}

func sync(spec Spec, apply bool) {
	token := os.Getenv("CLOUDFLARE_API_TOKEN")
	if token == "" {
		log.Fatal("CLOUDFLARE_API_TOKEN is not set.")
	}
	cf := cloudflare{token}
	zones := cf.zones()
	byZone := map[string][]Record{}
	for _, record := range spec.Records {
		zone := zoneOf(record.Name, zones)
		if zone == "" {
			log.Fatalf("No zone the token can reach holds %s.", record.Name)
		}
		byZone[zone] = append(byZone[zone], record)
	}
	names := make([]string, 0, len(byZone))
	for zone := range byZone {
		names = append(names, zone)
	}
	sort.Strings(names)

	total := 0
	for _, zone := range names {
		changes := plan(byZone[zone], pages[Record](cf, "/zones/"+zones[zone]+"/dns_records"))
		total += len(changes)
		for _, change := range changes {
			fmt.Printf("%s: %s\n", zone, describe(change))
			if apply {
				cf.apply(zones[zone], change)
			}
		}
	}
	if total == 0 {
		fmt.Println("Every record is up to date.")
	} else if !apply {
		fmt.Printf("%d change(s). Run `just dns push` to apply them.\n", total)
	}
}
