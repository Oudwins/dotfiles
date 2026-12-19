package main

import (
	"cmp"
	"context"
	"fmt"
	"log/slog"
	"slices"
	"strings"
	"sync"
	"time"
)

type node struct {
	Name   string `json:"name" jsonschema:"pass this to set_exit_node"`
	OS     string `json:"os"`
	Online bool   `json:"online"`
}

type state struct {
	Current *node  `json:"current" jsonschema:"the exit node in use; null means traffic leaves directly from this server"`
	Nodes   []node `json:"nodes" jsonschema:"tailnet nodes offering to be an exit node"`
}

type tailnet interface {
	status(context.Context) (status, error)
	setExitNode(ctx context.Context, ip string) error
}

type controller struct {
	tailnet tailnet
	// mu orders changes, so the offline check never undoes a newer choice.
	mu sync.Mutex
}

func (c *controller) state(ctx context.Context) (state, error) {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.read(ctx)
}

func (c *controller) read(ctx context.Context) (state, error) {
	st, err := c.tailnet.status(ctx)
	if err != nil {
		return state{}, err
	}
	if st.BackendState != "Running" {
		return state{}, fmt.Errorf("the egress node is %s, not running", st.BackendState)
	}
	result := state{Nodes: []node{}}
	for _, p := range st.Peer {
		n := node{Name: p.name(), OS: p.OS, Online: p.Online}
		if p.ExitNode {
			result.Current = &n
		}
		if p.ExitNodeOption {
			result.Nodes = append(result.Nodes, n)
		}
	}
	slices.SortFunc(result.Nodes, func(a, b node) int { return cmp.Compare(a.Name, b.Name) })
	return result, nil
}

// use switches to the exit node called name, or to direct when name is "".
func (c *controller) use(ctx context.Context, name string) (state, error) {
	c.mu.Lock()
	defer c.mu.Unlock()
	ip := ""
	if name != "" {
		st, err := c.tailnet.status(ctx)
		if err != nil {
			return state{}, err
		}
		var choices []string
		for _, p := range st.Peer {
			if !p.ExitNodeOption {
				continue
			}
			choices = append(choices, p.name())
			if strings.EqualFold(name, p.name()) {
				if !p.Online {
					return state{}, fmt.Errorf("%s is offline", p.name())
				}
				ip = p.TailscaleIPs[0]
			}
		}
		if ip == "" {
			slices.Sort(choices)
			return state{}, fmt.Errorf("%q is not an exit node; choose one of: %s", name, strings.Join(choices, ", "))
		}
	}
	if err := c.tailnet.setExitNode(ctx, ip); err != nil {
		return state{}, err
	}
	slog.Info("exit node changed", "node", cmp.Or(name, "direct"))
	return c.read(ctx)
}

// clearUnusable switches to direct when the exit node in use went offline or
// stopped offering itself, which would otherwise drop all traffic sent through
// the proxy.
func (c *controller) clearUnusable(ctx context.Context) error {
	c.mu.Lock()
	defer c.mu.Unlock()
	st, err := c.tailnet.status(ctx)
	if err != nil {
		return err
	}
	for _, p := range st.Peer {
		if p.ExitNode && (!p.Online || !p.ExitNodeOption) {
			slog.Warn("exit node unusable; traffic now leaves directly", "node", p.name(), "online", p.Online)
			return c.tailnet.setExitNode(ctx, "")
		}
	}
	return nil
}

func (c *controller) watch(ctx context.Context, every time.Duration) {
	ticker := time.NewTicker(every)
	defer ticker.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
			check, cancel := context.WithTimeout(ctx, 20*time.Second)
			if err := c.clearUnusable(check); err != nil {
				slog.Error("exit node check failed", "error", err)
			}
			cancel()
		}
	}
}
