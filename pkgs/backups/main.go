// Command backups browses the local NixOS Restic jobs in a generated manifest.
package main

import (
	"bytes"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"maps"
	"os"
	"os/exec"
	"slices"
	"strconv"
	"strings"
	"syscall"
)

type job struct {
	Sources map[string]string
	Apply   string
}

type options struct {
	command, name, source, snapshot, target string
	apply                                   bool
}

func parse(args []string) (options, error) {
	var o options
	flags := flag.NewFlagSet("backups", flag.ContinueOnError)
	flags.Usage = func() {
		fmt.Fprintln(os.Stderr, "Usage: backups [list | snapshots | browse | restore | check | run] [job] [options]")
		fmt.Fprintln(os.Stderr, "Run without arguments to choose a job, snapshot and action.")
		flags.PrintDefaults()
	}
	flags.StringVar(&o.source, "from", "", "limit to one configured location")
	flags.StringVar(&o.snapshot, "snapshot", "", "unique snapshot ID or prefix")
	flags.StringVar(&o.target, "target", "", "new recovery directory (default: private directory in /var/tmp)")
	flags.BoolVar(&o.apply, "apply", false, "confirm live application recovery")

	// Accept flags on either side of the command and job name.
	var positional []string
	for len(args) > 0 {
		if err := flags.Parse(args); err != nil {
			return o, err
		}
		args = flags.Args()
		if len(args) > 0 {
			positional = append(positional, args[0])
			args = args[1:]
		}
	}
	if len(positional) > 0 {
		o.command = positional[0]
	}
	if len(positional) > 1 {
		o.name = positional[1]
	}
	if len(positional) > 2 || o.command == "list" && o.name != "" {
		return o, errors.New("unexpected arguments, see backups --help")
	}
	switch o.command {
	case "list", "run":
		if o.source != "" {
			return o, errors.New("list and run operate on whole jobs")
		}
	case "", "snapshots", "check", "restore", "browse":
	default:
		return o, fmt.Errorf("unknown command %q", o.command)
	}
	if o.apply && (o.command != "restore" || o.target != "") {
		return o, errors.New("--apply requires restore without --target")
	}
	if (o.snapshot != "" || o.target != "") && o.command != "browse" && o.command != "restore" {
		return o, errors.New("--snapshot and --target require browse or restore")
	}
	return o, nil
}

var cancelled = errors.New("selection cancelled")

func interactive() bool {
	info, err := os.Stdin.Stat()
	return err == nil && info.Mode()&os.ModeCharDevice != 0
}

// Let fzf return the original index, regardless of the displayed filename or tags.
func pick(prompt string, labels []string) (int, error) {
	if !interactive() {
		return 0, fmt.Errorf("%s requires a terminal or an explicit selection", prompt)
	}
	var rows bytes.Buffer
	for i, label := range labels {
		fmt.Fprintf(&rows, "%d\t%s\n", i, label)
	}
	cmd := exec.Command("fzf", "--delimiter=\t", "--with-nth=2..", "--layout=reverse", "--no-sort",
		"--height=80%", "--border", "--prompt", prompt+" > ")
	cmd.Stdin, cmd.Stderr = &rows, os.Stderr
	out, err := cmd.Output()
	if err != nil {
		var exit *exec.ExitError
		if errors.As(err, &exit) && (exit.ExitCode() == 1 || exit.ExitCode() == 130) {
			return 0, cancelled
		}
		return 0, err
	}
	raw, _, ok := strings.Cut(string(out), "\t")
	i, err := strconv.Atoi(raw)
	if !ok || err != nil || i < 0 || i >= len(labels) {
		return 0, errors.New("invalid picker selection")
	}
	return i, nil
}

func unit(name string) string {
	return "restic-backups-" + name + ".service"
}

// Show local state immediately even if a repository is offline.
func jobRows(names []string, jobs map[string]job) ([]string, error) {
	var rows []string
	for _, name := range names {
		data, err := exec.Command("systemctl", "show", unit(name), "-p", "ActiveState,Result,ExecMainStartTimestamp").Output()
		if err != nil {
			return nil, fmt.Errorf("read %s state: %w", name, err)
		}
		state := make(map[string]string)
		for line := range strings.Lines(string(data)) {
			key, value, _ := strings.Cut(strings.TrimSpace(line), "=")
			state[key] = value
		}
		result, started := state["ActiveState"], state["ExecMainStartTimestamp"]
		if result == "inactive" {
			result = state["Result"]
			if started == "" {
				result = "-"
			}
		}
		if started == "" {
			started = "no run this boot"
		}
		locations := strings.Join(slices.Sorted(maps.Keys(jobs[name].Sources)), ",")
		rows = append(rows, fmt.Sprintf("%-24s %-16s %-12s %s", name, locations, result, started))
	}
	return rows, nil
}

func run(args []string) error {
	if len(args) == 0 {
		return errors.New("missing job manifest")
	}
	o, err := parse(args[1:])
	if err != nil {
		return err
	}
	data, err := os.ReadFile(args[0])
	if err != nil {
		return err
	}
	var jobs map[string]job
	if err := json.Unmarshal(data, &jobs); err != nil {
		return err
	}
	if o.name == "" {
		names := slices.Sorted(maps.Keys(jobs))
		rows, err := jobRows(names, jobs)
		if err != nil {
			return err
		}
		if o.command == "list" {
			fmt.Printf("%-24s %-16s %-12s LAST START\n%s\n", "JOB", "LOCATIONS", "UNIT", strings.Join(rows, "\n"))
			return nil
		}
		i, err := pick("Job · locations · unit · last start", rows)
		if err != nil {
			return err
		}
		o.name = names[i]
	}
	j, ok := jobs[o.name]
	if !ok {
		return fmt.Errorf("unknown job %q", o.name)
	}
	if o.command == "run" {
		return execute(exec.Command("systemctl", "start", unit(o.name)))
	}
	if o.apply && j.Apply == "" {
		return fmt.Errorf("%s supports file recovery only", o.name)
	}
	if o.source != "" {
		repo, ok := j.Sources[o.source]
		if !ok {
			return fmt.Errorf("unknown location %q for %s", o.source, o.name)
		}
		j.Sources = map[string]string{o.source: repo}
	}
	if o.command == "check" {
		var failures error
		for _, location := range slices.Sorted(maps.Keys(j.Sources)) {
			fmt.Printf("Checking %s at %s\n", o.name, location)
			failures = errors.Join(failures, execute(restic(j.Sources[location], "check")))
		}
		return failures
	}
	return j.selectSnapshot(o)
}

func main() {
	syscall.Umask(0o077)
	err := run(os.Args[1:])
	if err != nil && !errors.Is(err, cancelled) && !errors.Is(err, flag.ErrHelp) {
		fmt.Fprintln(os.Stderr, "backups:", err)
		os.Exit(1)
	}
}
