package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os/exec"
	"strings"
)

// The subset of `tailscale status --json` the controller reads.
type status struct {
	BackendState   string
	Peer           map[string]peer
	ExitNodeStatus *struct{ Online bool }
}

type peer struct {
	HostName       string
	DNSName        string
	OS             string
	TailscaleIPs   []string
	Online         bool
	ExitNode       bool
	ExitNodeOption bool
	Location       *struct{ Country, City string }
}

// name is the node's MagicDNS label, unique in the tailnet unlike HostName.
func (p peer) name() string {
	return strings.ToLower(strings.SplitN(p.DNSName, ".", 2)[0])
}

// tailscale drives the egress tailscaled through its CLI and LocalAPI socket.
type tailscale struct {
	cli    string
	socket string
}

func (t tailscale) run(ctx context.Context, args ...string) ([]byte, error) {
	output, err := exec.CommandContext(ctx, t.cli, append([]string{"--socket", t.socket}, args...)...).Output()
	if exitErr, ok := errors.AsType[*exec.ExitError](err); ok {
		return nil, fmt.Errorf("tailscale %s: %s", args[0], strings.TrimSpace(string(exitErr.Stderr)))
	}
	return output, err
}

func (t tailscale) status(ctx context.Context) (status, error) {
	var result status
	output, err := t.run(ctx, "status", "--json")
	if err != nil {
		return result, err
	}
	return result, json.Unmarshal(output, &result)
}

// setExitNode routes the node's traffic through ip; "" sends it out directly.
func (t tailscale) setExitNode(ctx context.Context, ip string) error {
	_, err := t.run(ctx, "set", "--exit-node="+ip)
	return err
}
