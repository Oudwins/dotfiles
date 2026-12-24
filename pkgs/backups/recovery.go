package main

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"os/signal"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
)

func restore(ctx context.Context, repo, id, target, path string) error {
	var err error
	if target == "" {
		target, err = os.MkdirTemp("/var/tmp", "restore-")
	} else {
		err = os.Mkdir(target, 0o700)
	}
	if err != nil {
		return err
	}
	fmt.Println("Restoring to", target)
	args := []string{"restore", id, "--target", target, "--verify"}
	if path != "/" {
		// Restic treats --include as a glob. Match the selected name literally.
		literal := strings.NewReplacer(`\`, `\\`, "*", `\*`, "?", `\?`, "[", `\[`)
		args = append(args, "--include", literal.Replace(path))
	}
	return execute(resticContext(ctx, repo, args...))
}

type node struct {
	Kind             string `json:"struct_type"`
	Name, Path, Type string
}

func browse(repo, id, target string) error {
	dir := "/"
	for {
		data, err := restic(repo, "ls", "--json", id, dir).Output()
		if err != nil {
			return fmt.Errorf("list %q: %w", dir, err)
		}
		decoder := json.NewDecoder(bytes.NewReader(data))
		var children []node
		labels := []string{"Restore this directory"}
		for {
			var n node
			err := decoder.Decode(&n)
			if errors.Is(err, io.EOF) {
				break
			}
			if err != nil {
				return err
			}
			if n.Kind != "node" || n.Path == dir {
				continue
			}
			children = append(children, n)
			prefix := "  "
			if n.Type == "dir" {
				prefix = "▸ "
			}
			labels = append(labels, prefix+strconv.Quote(n.Name))
		}
		i, err := pick(strconv.Quote(dir), labels)
		if errors.Is(err, cancelled) && dir != "/" {
			dir = filepath.Dir(dir)
			continue
		}
		if err != nil {
			return err
		}
		if i == 0 {
			return restore(context.Background(), repo, id, target, dir)
		}
		child := children[i-1]
		if child.Type != "dir" {
			return restore(context.Background(), repo, id, target, child.Path)
		}
		dir = child.Path
	}
}

func apply(name, program, repo string, s snapshot) error {
	if !interactive() {
		return errors.New("live recovery requires interactive confirmation")
	}
	fmt.Printf("Replace live %s data from %s\nType %s to continue: ", name, s.label(), name)
	answer, err := bufio.NewReader(os.Stdin).ReadString('\n')
	if err != nil || strings.TrimSuffix(answer, "\n") != name {
		return errors.New("cancelled")
	}
	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGHUP, os.Interrupt, syscall.SIGTERM)
	defer stop()
	stage, err := os.MkdirTemp("/var/tmp", "recovery-")
	if err != nil {
		return err
	}
	defer os.RemoveAll(stage)
	target := filepath.Join(stage, "snapshot")
	if err := restore(ctx, repo, s.ID, target, "/"); err != nil {
		return err
	}

	lock, err := os.OpenFile("/run/restic-restore-"+name+".lock", os.O_CREATE|os.O_WRONLY, 0o600)
	if err != nil {
		return err
	}
	defer lock.Close()
	if err := syscall.Flock(int(lock.Fd()), syscall.LOCK_EX|syscall.LOCK_NB); err != nil {
		return fmt.Errorf("lock %s for recovery: %w", name, err)
	}
	data, err := exec.Command("systemctl", "show", unit(name), "-p", "ActiveState", "--value").Output()
	if err != nil {
		return err
	}
	if state := strings.TrimSpace(string(data)); state != "inactive" && state != "failed" {
		return fmt.Errorf("backup unit is %s. Try again when idle", state)
	}
	if err := ctx.Err(); err != nil {
		return err
	}
	// Finish the restart or rollback even if the SSH connection drops.
	signal.Ignore(syscall.SIGHUP, os.Interrupt, syscall.SIGTERM)
	cmd := exec.Command(program, target)
	cmd.ExtraFiles = []*os.File{lock}
	return execute(cmd)
}
