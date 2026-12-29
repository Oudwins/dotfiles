// Prints this machine's addresses and every network it reaches without a
// gateway, from the routing tables, so prefixes from DHCP or router
// advertisements count too. Networks the arguments (CIDRs) or a wider entry
// already cover are left out, so Docker's bridges and veths and rotating IPv6
// addresses don't change the list. Needs ip on PATH.
package main

import (
	"encoding/json"
	"fmt"
	"log"
	"net/netip"
	"os"
	"os/exec"
	"slices"
)

type route struct {
	Dst     string `json:"dst"`
	Gateway string `json:"gateway"`
}

func routes(args ...string) []route {
	output, err := exec.Command("ip", append([]string{"-j"}, args...)...).Output()
	if err != nil {
		log.Fatalf("ip %v: %v", args, err)
	}
	var parsed []route
	if err := json.Unmarshal(output, &parsed); err != nil {
		log.Fatalf("ip %v: %v", args, err)
	}
	return parsed
}

// ip prints a single address without a prefix length.
func parse(dst string) netip.Prefix {
	if prefix, err := netip.ParsePrefix(dst); err == nil {
		return prefix.Masked()
	}
	addr, err := netip.ParseAddr(dst)
	if err != nil {
		log.Fatalf("route %q: %v", dst, err)
	}
	return netip.PrefixFrom(addr, addr.BitLen())
}

// Whether a network other than itself in others contains network.
func covered(network netip.Prefix, others []netip.Prefix) bool {
	for _, other := range others {
		if other != network && other.Bits() <= network.Bits() && other.Contains(network.Addr()) {
			return true
		}
	}
	return false
}

func main() {
	var denied []netip.Prefix
	for _, arg := range os.Args[1:] {
		denied = append(denied, netip.MustParsePrefix(arg))
	}

	var networks []netip.Prefix
	for _, family := range []string{"-4", "-6"} {
		local := routes(family, "route", "show", "table", "local", "type", "local")
		main := routes(family, "route", "show", "table", "main")
		for _, r := range append(local, main...) {
			if r.Dst == "default" || r.Gateway != "" {
				continue
			}
			network := parse(r.Dst)
			if !covered(network, denied) && !slices.Contains(denied, network) &&
				!slices.Contains(networks, network) {
				networks = append(networks, network)
			}
		}
	}

	var listed []netip.Prefix
	for _, network := range networks {
		if !covered(network, networks) {
			listed = append(listed, network)
		}
	}
	slices.SortFunc(listed, func(a, b netip.Prefix) int {
		if c := a.Addr().Compare(b.Addr()); c != 0 {
			return c
		}
		return a.Bits() - b.Bits()
	})
	for _, network := range listed {
		fmt.Println(network)
	}
}
