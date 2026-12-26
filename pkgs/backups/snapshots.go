package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"maps"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"sync"
	"time"
)

func restic(repo string, args ...string) *exec.Cmd {
	return resticContext(context.Background(), repo, args...)
}

func resticContext(ctx context.Context, repo string, args ...string) *exec.Cmd {
	// Keep root-owned cache files out of the scheduled backup user's cache.
	home, err := os.UserHomeDir()
	if err != nil {
		return exec.CommandContext(ctx, repo, append([]string{"--no-cache"}, args...)...)
	}
	return exec.CommandContext(ctx, repo, append([]string{"--cache-dir", filepath.Join(home, ".cache/restic")}, args...)...)
}

func execute(cmd *exec.Cmd) error {
	cmd.Stdin, cmd.Stdout, cmd.Stderr = os.Stdin, os.Stdout, os.Stderr
	return cmd.Run()
}

type snapshot struct {
	ID      string
	Time    time.Time
	Tags    []string
	Summary struct {
		Size *uint64 `json:"total_bytes_processed"`
	}
	location string
	details  json.RawMessage
}

func (s snapshot) label() string {
	amount := "-"
	if s.Summary.Size != nil {
		digits := strconv.FormatUint(*s.Summary.Size, 10)
		for i := len(digits) - 3; i > 0; i -= 3 {
			digits = digits[:i] + "," + digits[i:]
		}
		amount = digits + " B"
	}
	tags := strconv.Quote(strings.Join(s.Tags, ", "))
	return fmt.Sprintf("%s  %-12s %.12s  %16s  %s", s.Time.Local().Format("2006-01-02 15:04:05 MST"),
		s.location, s.ID, amount, tags[1:len(tags)-1])
}

func fetch(location, repo string) ([]snapshot, error) {
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	data, err := resticContext(ctx, repo, "snapshots", "--json").Output()
	if err != nil {
		return nil, err
	}
	var raw []json.RawMessage
	if err := json.Unmarshal(data, &raw); err != nil {
		return nil, err
	}
	entries := make([]snapshot, len(raw))
	for i, row := range raw {
		entries[i] = snapshot{location: location, details: row}
		if err := json.Unmarshal(row, &entries[i]); err != nil {
			return nil, err
		}
	}
	return entries, nil
}

func (j job) snapshots() ([]snapshot, error) {
	locations := slices.Sorted(maps.Keys(j.Sources))
	results := make([][]snapshot, len(locations))
	errs := make([]error, len(locations))
	var wg sync.WaitGroup
	for i, location := range locations {
		wg.Go(func() {
			rows, err := fetch(location, j.Sources[location])
			if err != nil {
				errs[i] = fmt.Errorf("cannot list snapshots at %s: %w", location, err)
			}
			results[i] = rows
		})
	}
	wg.Wait()
	all := slices.Concat(results...)
	slices.SortStableFunc(all, func(a, b snapshot) int { return b.Time.Compare(a.Time) })
	return all, errors.Join(errs...)
}

func chooseSnapshot(prompt string, entries []snapshot) (snapshot, error) {
	labels := make([]string, len(entries))
	for i, s := range entries {
		labels[i] = s.label()
	}
	i, err := pick(prompt, labels)
	if err != nil {
		return snapshot{}, err
	}
	return entries[i], nil
}

func (j job) selectSnapshot(o options) error {
	entries, err := j.snapshots()
	if o.command == "snapshots" {
		for _, s := range entries {
			fmt.Println(s.label())
		}
		if len(entries) == 0 && err == nil {
			fmt.Println("No snapshots found.")
		}
		return err
	}
	if err != nil {
		if o.snapshot != "" || len(entries) == 0 {
			return fmt.Errorf("%w. Specify a reachable location with --from", err)
		}
		fmt.Fprintln(os.Stderr, err)
	}
	if len(entries) == 0 {
		return errors.New("no snapshots available")
	}
	var selected snapshot
	if o.snapshot != "" {
		var matches []snapshot
		for _, s := range entries {
			if strings.HasPrefix(s.ID, o.snapshot) {
				matches = append(matches, s)
			}
		}
		if len(matches) != 1 {
			return errors.New("no unique match. Check the snapshot ID and location")
		}
		selected = matches[0]
	} else {
		selected, err = chooseSnapshot(o.name+" · choose snapshot", entries)
		if err != nil {
			return err
		}
	}

	action := o.command
	if o.apply {
		action = "apply"
	}
	if action == "" {
		type actionItem struct{ command, label string }
		actions := []actionItem{
			{"browse", "Browse and recover files"},
			{"restore", "Restore to a new directory"},
			{"diff", "Compare with another snapshot"},
			{"details", "Snapshot details"},
			{"check", "Check repository integrity"},
		}
		if j.Apply != "" {
			actions = append(actions, actionItem{"apply", "Restore live application…"})
		}
		labels := make([]string, len(actions))
		for i, item := range actions {
			labels[i] = item.label
		}
		i, err := pick(fmt.Sprintf("%s · %s · %.12s", o.name, selected.location, selected.ID), labels)
		if err != nil {
			return err
		}
		action = actions[i].command
	}
	repo := j.Sources[selected.location]
	switch action {
	case "apply":
		return apply(o.name, j.Apply, repo, selected)
	case "restore":
		return restore(context.Background(), repo, selected.ID, o.target, "/")
	case "browse":
		return browse(repo, selected.ID, o.target)
	case "details":
		var details bytes.Buffer
		if err := json.Indent(&details, selected.details, "", "  "); err != nil {
			return err
		}
		fmt.Println(details.String())
		return nil
	case "check":
		return execute(restic(repo, "check"))
	case "diff":
		var others []snapshot
		for _, s := range entries {
			if s.location == selected.location && s.ID != selected.ID {
				others = append(others, s)
			}
		}
		if len(others) == 0 {
			return errors.New("no other snapshots at this location")
		}
		other, err := chooseSnapshot("Compare with", others)
		if err != nil {
			return err
		}
		return execute(restic(repo, "diff", selected.ID, other.ID))
	}
	return fmt.Errorf("unknown action %q", action)
}
