"""Interactive front end to this host's NixOS Restic wrappers."""

import argparse
import fcntl
import json
import os
import re
import signal
import subprocess
import sys
import tempfile
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime
from pathlib import Path


def output(*args, **kwargs):
    return subprocess.check_output(args, text=True, **kwargs)


def restic(repo, *args):
    # Don't populate a service user's scheduled backup cache with root-owned files.
    return [repo, "--cache-dir", str(Path.home() / ".cache/restic"), *args]


def pick(prompt, labels):
    if not sys.stdin.isatty():
        sys.exit(f"{prompt} requires a terminal or an explicit selection.")
    # Match by index, never parse a filename or snapshot identifier out of display text.
    rows = "".join(f"{i}\t{label}\n" for i, label in enumerate(labels))
    result = subprocess.run(
        ["fzf", "--delimiter=\t", "--with-nth=2..", "--layout=reverse", "--no-sort",
         "--height=80%", "--border", "--prompt", prompt + " > "],
        input=rows, text=True, stdout=subprocess.PIPE,
    )
    if result.returncode in (1, 130):
        return None
    result.check_returncode()
    return int(result.stdout.partition("\t")[0])


def job_rows(jobs):
    # Show local unit state immediately even if a repository is offline.
    for name, job in jobs.items():
        state = dict(line.split("=", 1) for line in output(
            "systemctl", "show", f"restic-backups-{name}.service",
            "-p", "ActiveState,Result,ExecMainStartTimestamp",
        ).splitlines() if "=" in line)
        started = state.get("ExecMainStartTimestamp") or "no run this boot"
        result = state.get("ActiveState")
        if result == "inactive":
            result = state.get("Result") if state.get("ExecMainStartTimestamp") else "-"
        yield f"{name:24} {','.join(job['sources']):16} {result:12} {started}"


def snapshots(sources):
    def fetch(location):
        try:
            items = json.loads(output(*restic(sources[location], "snapshots", "--json"), timeout=30))
            return [(location, s) for s in items or []]
        except (subprocess.SubprocessError, OSError, ValueError):
            print(f"Cannot list snapshots at {location}.", file=sys.stderr)
            return None

    with ThreadPoolExecutor(max_workers=4) as pool:
        results = list(pool.map(fetch, sources))
    entries = [row for result in results if result for row in result]
    entries.sort(key=lambda row: datetime.fromisoformat(row[1]["time"]), reverse=True)
    return entries, None in results


def label(entry):
    location, snap = entry
    date = datetime.fromisoformat(snap["time"]).astimezone()
    size = snap.get("summary", {}).get("total_bytes_processed")
    amount = "-" if size is None else f"{size:,} B"
    tags = ", ".join(repr(tag)[1:-1] for tag in snap.get("tags") or [])
    return f"{date:%Y-%m-%d %H:%M:%S %Z}  {location:12} {snap['id'][:12]}  {amount:>16}  {tags}"


def restore(repo, snapshot, target, path="/"):
    if target:
        Path(target).mkdir(mode=0o700)
    else:
        target = tempfile.mkdtemp(prefix="restore-", dir="/var/tmp")
    print(f"Restoring to {target}", flush=True)
    # Restic treats --include as a glob. A selected filename must be literal.
    include = [] if path == "/" else ["--include", re.escape(path)]
    subprocess.run(restic(repo, "restore", snapshot, "--target", target, "--verify", *include), check=True)


def browse(repo, snapshot, target):
    directory = "/"
    while True:
        rows = output(*restic(repo, "ls", "--json", snapshot, directory))
        children = [node for node in map(json.loads, rows.splitlines())
                    if node.get("struct_type") == "node" and node["path"] != directory]
        labels = ["Restore this directory"] + [
            ("▸ " if node["type"] == "dir" else "  ") + repr(node["name"])
            for node in children
        ]
        choice = pick(repr(directory), labels)
        if choice is None:
            if directory == "/":
                return
            directory = str(Path(directory).parent)
        elif choice == 0:
            return restore(repo, snapshot, target, directory)
        else:
            node = children[choice - 1]
            if node["type"] == "dir":
                directory = node["path"]
            else:
                return restore(repo, snapshot, target, node["path"])


def apply(name, program, repo, entry):
    if not sys.stdin.isatty():
        sys.exit("Live recovery requires interactive confirmation.")
    print(f"Replace live {name} data from {label(entry)}")
    if input(f"Type {name} to continue: ") != name:
        sys.exit("Cancelled.")
    with tempfile.TemporaryDirectory(prefix="recovery-", dir="/var/tmp") as stage:
        target = Path(stage) / "snapshot"
        restore(repo, entry[1]["id"], target)
        with open(f"/run/restic-restore-{name}.lock", "a") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            state = output("systemctl", "show", f"restic-backups-{name}.service",
                           "-p", "ActiveState", "--value").strip()
            if state not in ("inactive", "failed"):
                sys.exit(f"Backup unit is {state}. Try again when idle.")
            # Once replacement starts, finish the restart or rollback even on SSH disconnect.
            for sig in (signal.SIGHUP, signal.SIGINT, signal.SIGTERM):
                signal.signal(sig, signal.SIG_IGN)
            subprocess.run([program, target], check=True, pass_fds=(lock.fileno(),))


def main():
    with open(sys.argv[1]) as manifest:
        jobs = json.load(manifest)
    parser = argparse.ArgumentParser(
        prog="backups", description=__doc__,
        epilog="Run without arguments to select a job, snapshot and action. "
               "Restore writes to a new directory unless you explicitly choose --apply.",
    )
    parser.add_argument("command", nargs="?", choices=["list", "snapshots", "browse", "restore", "check", "run"])
    parser.add_argument("job", nargs="?", choices=jobs)
    parser.add_argument("--from", dest="source", help="limit to one configured location")
    parser.add_argument("--snapshot", help="unique snapshot ID or prefix")
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--target", help="new directory for recovered files (default: private directory in /var/tmp)")
    mode.add_argument("--apply", action="store_true", help="confirm live application recovery")
    args = parser.parse_args(sys.argv[2:])
    if args.apply and args.command != "restore":
        parser.error("--apply requires restore")
    if (args.snapshot or args.target) and args.command not in ("browse", "restore"):
        parser.error("--snapshot and --target require browse or restore")
    if args.command in ("list", "run") and args.source:
        parser.error("list and run operate on whole jobs")
    if args.command == "list":
        if args.job:
            parser.error("list shows all jobs")
        print(f"{'JOB':24} {'LOCATIONS':16} {'UNIT':12} LAST START")
        print(*job_rows(jobs), sep="\n")
        return

    name = args.job
    if not name:
        choice = pick("Job · locations · unit · last start", job_rows(jobs))
        if choice is None:
            return
        name = list(jobs)[choice]
    job = jobs[name]
    if args.command == "run":
        return subprocess.run(["systemctl", "start", f"restic-backups-{name}.service"], check=True)
    if args.apply and not job["apply"]:
        parser.error(f"{name} supports file recovery only")
    sources = job["sources"]
    if args.source:
        if args.source not in sources:
            parser.error(f"Choose a location from {', '.join(sources)}")
        sources = {args.source: sources[args.source]}
    if args.command == "check":
        failed = False
        for location, repo in sources.items():
            print(f"Checking {name} at {location}", flush=True)
            result = subprocess.run(restic(repo, "check"))
            failed |= result.returncode != 0
        sys.exit(int(failed))

    entries, failed = snapshots(sources)
    labels = list(map(label, entries))
    if args.command == "snapshots":
        print("\n".join(labels) or "No snapshots found.")
        sys.exit(int(failed))
    if not entries:
        sys.exit("No snapshots available.")
    if args.snapshot is not None:
        if failed:
            sys.exit("Incomplete listing. Specify a reachable location with --from.")
        matches = [row for row in entries if row[1]["id"].startswith(args.snapshot)]
        if not args.snapshot or len(matches) != 1:
            parser.error("No unique match. Check the snapshot ID and location.")
        entry = matches[0]
    else:
        index = pick(f"{name} · choose snapshot", labels)
        if index is None:
            return
        entry = entries[index]
    location, snap = entry
    repo = sources[location]
    action = "apply" if args.apply else args.command
    if not action:
        actions = {"browse": "Browse and recover files", "restore": "Restore to a new directory",
                   "diff": "Compare with another snapshot", "details": "Snapshot details",
                   "check": "Check repository integrity"}
        if job["apply"]:
            actions["apply"] = "Restore live application…"
        index = pick(f"{name} · {location} · {snap['id'][:12]}", actions.values())
        if index is None:
            return
        action = list(actions)[index]
    if action == "apply":
        apply(name, job["apply"], repo, entry)
    elif action == "restore":
        restore(repo, snap["id"], args.target)
    elif action == "browse":
        browse(repo, snap["id"], args.target)
    elif action == "details":
        print(json.dumps(snap, indent=2))
    elif action == "check":
        subprocess.run(restic(repo, "check"), check=True)
    elif action == "diff":
        others = [row for row in entries if row[0] == location and row != entry]
        if not others:
            sys.exit("No other snapshots at this location.")
        index = pick("Compare with", map(label, others))
        if index is not None:
            subprocess.run(restic(repo, "diff", snap["id"], others[index][1]["id"]), check=True)


if __name__ == "__main__":
    os.umask(0o077)
    try:
        main()
    except (KeyboardInterrupt, EOFError):
        sys.exit(130)
    except (OSError, subprocess.CalledProcessError) as error:
        sys.exit(str(error))
