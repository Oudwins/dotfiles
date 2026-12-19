// Publish and check the mail DNS records a NixOS mail host describes.
//
// The spec is `services.mailHosting.dns.spec` (modules/nixos/services/mail),
// as JSON. Each record owns only the records at its name and type whose
// content starts with its `match` prefix, so the zone's other records (site
// verifications, other senders' DKIM, ...) are never touched.
package main

import (
	"encoding/json"
	"fmt"
	"log"
	"os"
	"slices"
)

const usage = `Publish and check the mail DNS records a NixOS mail host describes.

  mail-dns preview SPEC   show what push would change (Cloudflare API)
  mail-dns push SPEC      apply those changes
  mail-dns check SPEC     check public DNS: the records, and every domain's
                          SPF and DMARC, including ones edited by hand

SPEC is services.mailHosting.dns.spec as JSON.
`

// Spec is what the mail module describes: the records to publish and the
// domains whose SPF and DMARC must let the mail host send.
type Spec struct {
	FQDN    string   `json:"fqdn"`
	Domains []string `json:"domains"`
	Records []Record `json:"records"`
}

func main() {
	log.SetFlags(0)
	if len(os.Args) != 3 || !slices.Contains([]string{"preview", "push", "check"}, os.Args[1]) {
		fmt.Fprint(os.Stderr, usage)
		os.Exit(2)
	}
	action := os.Args[1]
	data, err := os.ReadFile(os.Args[2])
	if err != nil {
		log.Fatal(err)
	}
	var spec Spec
	if err := json.Unmarshal(data, &spec); err != nil {
		log.Fatalf("%s: %v", os.Args[2], err)
	}
	resolveDKIM(spec.Records)

	if action != "check" {
		sync(spec, action == "push")
		return
	}
	problems := check(spec, doh)
	for _, problem := range problems {
		fmt.Println(problem)
	}
	if len(problems) > 0 {
		os.Exit(1)
	}
	fmt.Println("Every record is published, and every domain's SPF and DMARC is valid.")
}
