#!/usr/bin/env python3
"""Which suites of `make check` must run, from what each one reads.

select  prints "run <suite> <digest|->" or "skip <suite> <digest>" per suite (scripts/check-run.sh calls it)
record  runs every suite one at a time in a private clone and records the files it read and the directories it
        listed (access times), stamps the green ones and reports red ones (`make check-record`, nightly)

A record is <store>/<suite>.json; a green run of a suite at some content is the empty file
<store>/green/<suite>/<digest>. The store is check-record/ in the repo's common git dir, shared by every
worktree. The digest covers the content of the recorded files and of the runner, and the entry names of every
listed directory and every input's parent directories (a test for existence leaves no access time).
docs/check-selection.md.
"""

import argparse
import fcntl
import hashlib
import json
import os
import shutil
import signal
import subprocess
import sys
import time

# Inputs of every suite whatever its record says: what runs it and what defines it.
RUNNER = ("Makefile", "scripts/check-run.sh", "scripts/check-select.py")
MAX_AGE = 14 * 86400
SUITE_TIMEOUT = 900


def git(root, *args):
    return subprocess.run(["git", "-C", root, *args], check=True, capture_output=True, text=True).stdout


def store_of(root):
    return os.path.join(git(root, "rev-parse", "--path-format=absolute", "--git-common-dir").strip(), "check-record")


class Tree:
    """The tracked and unignored files of a checkout, hashed once each."""

    def __init__(self, root):
        self.root = root
        self.children = {}
        for path in git(root, "ls-files", "-z", "--cached", "--others", "--exclude-standard").split("\0"):
            # A deleted file is still in the index.
            if not path or not os.path.lexists(os.path.join(root, path)):
                continue
            while path:
                parent = os.path.dirname(path)
                self.children.setdefault(parent or ".", set()).add(os.path.basename(path))
                path = parent
        self.hashes = {}

    def file(self, path):
        if path not in self.hashes:
            full = os.path.join(self.root, path)
            try:
                if os.path.islink(full):
                    value = "link " + os.readlink(full)
                else:
                    with open(full, "rb") as handle:
                        value = hashlib.sha256(handle.read()).hexdigest()
                    value += " x" if os.access(full, os.X_OK) else ""
            except OSError:
                value = "-"
            self.hashes[path] = value
        return self.hashes[path]

    def digest(self, record):
        files = sorted(set(record["files"]) | set(RUNNER))
        dirs = set(record["dirs"])
        for path in files:
            while path:
                path = os.path.dirname(path)
                dirs.add(path or ".")
        out = hashlib.sha256()
        for path in files:
            out.update(f"F {path} {self.file(path)}\n".encode())
        for path in sorted(dirs):
            out.update(f"D {path} {sorted(self.children.get(path, ()))}\n".encode())
        return out.hexdigest()


def read_record(store, suite):
    try:
        with open(os.path.join(store, suite + ".json")) as handle:
            record = json.load(handle)
        return record if {"at", "files", "dirs"} <= set(record) else None
    except (OSError, ValueError):
        return None


def green_path(store, suite, digest):
    return os.path.join(store, "green", suite, digest)


def fresh(path, now):
    try:
        return now - os.stat(path).st_mtime < MAX_AGE
    except OSError:
        return False


def select(args):
    root, store, now = args.root, args.store or store_of(args.root), time.time()
    tree, skipped = Tree(root), []
    force = set(args.force.split())
    for suite in args.suites:
        record = read_record(store, suite)
        if record is None or now - record["at"] >= MAX_AGE:
            print("run", suite, "-")
            continue
        digest = tree.digest(record)
        if not args.all and suite not in force and fresh(green_path(store, suite, digest), now):
            skipped.append(suite)
            print("skip", suite, digest)
        else:
            print("run", suite, digest)
    if skipped:
        with open(os.path.join(store, "skips.log"), "a") as handle:
            handle.write("".join(f"{int(now)} {suite}\n" for suite in skipped))


def skipped_since(store, since):
    try:
        with open(os.path.join(store, "skips.log")) as handle:
            rows = [line.split() for line in handle]
    except OSError:
        return {}
    count = {}
    for row in rows:
        if len(row) == 2 and row[0].isdigit() and int(row[0]) >= since:
            count[row[1]] = count.get(row[1], 0) + 1
    return count


def prune(store, now):
    for folder, _, names in os.walk(os.path.join(store, "green")):
        for name in names:
            if not fresh(os.path.join(folder, name), now):
                os.unlink(os.path.join(folder, name))
    log = os.path.join(store, "skips.log")
    if os.path.exists(log):
        with open(log) as handle:
            keep = [line for line in handle if line.split()[0].isdigit() and int(line.split()[0]) >= now - 2 * 86400]
        with open(log, "w") as handle:
            handle.writelines(keep)


def checkout(source, clone):
    """A clone of source's HEAD that no other process reads, so an access time is the suite's."""
    if not os.path.isdir(os.path.join(clone, ".git")):
        os.makedirs(os.path.dirname(clone), exist_ok=True)
        subprocess.run(["git", "clone", "--quiet", "--no-checkout", source, clone], check=True)
    commit = git(source, "rev-parse", "HEAD").strip()
    git(clone, "fetch", "--quiet", source, "HEAD")
    git(clone, "checkout", "--quiet", "--force", "--detach", commit)
    # git must not reread a file only because its ctime moved with the access time.
    git(clone, "config", "core.trustctime", "false")
    git(clone, "config", "core.fsmonitor", "false")
    return commit


def run_suite(clone, suite, log):
    """Run one suite and return (rc, record of what it read, cpu seconds)."""
    git(clone, "reset", "--quiet", "--hard")
    git(clone, "clean", "-fdxq")
    files = [p for p in git(clone, "ls-files", "-z").split("\0") if p and not os.path.islink(os.path.join(clone, p))]
    dirs = {"."}
    for path in files:
        while os.path.dirname(path):
            path = os.path.dirname(path)
            dirs.add(path)
    for path in [*files, *dirs]:
        full = os.path.join(clone, path)
        mtime = os.stat(full).st_mtime_ns
        os.utime(full, ns=(mtime - 86400 * 10**9, mtime))
    env = {k: v for k, v in os.environ.items() if not k.startswith(("MAKE", "MFLAGS", "CHECK_"))}
    env["PYTHONDONTWRITEBYTECODE"] = "1"
    began = time.time()
    with open(log, "w") as handle:
        proc = subprocess.Popen(
            ["make", "--no-print-directory", suite], cwd=clone, env=env,
            stdin=subprocess.DEVNULL, stdout=handle, stderr=subprocess.STDOUT, start_new_session=True,
        )
        cpu = 0.0
        while True:
            pid, status, usage = os.wait4(proc.pid, os.WNOHANG)
            if pid:
                rc, cpu = os.waitstatus_to_exitcode(status), usage.ru_utime + usage.ru_stime
                break
            if time.time() - began > SUITE_TIMEOUT:
                os.killpg(proc.pid, signal.SIGKILL)
                os.wait4(proc.pid, 0)
                rc = 124
                break
            time.sleep(0.05)
        proc.returncode = rc

    def touched(path):
        return os.stat(os.path.join(clone, path), follow_symlinks=False).st_atime >= began - 1

    record = {
        "at": int(began),
        "files": [p for p in files if os.path.exists(os.path.join(clone, p)) and touched(p)],
        "dirs": sorted(d for d in dirs if os.path.isdir(os.path.join(clone, d)) and touched(d)),
    }
    return rc, record, round(cpu, 2)


def write_json(path, value):
    with open(path + ".tmp", "w") as handle:
        json.dump(value, handle)
    os.replace(path + ".tmp", path)


def record(args):
    source, store = args.root, args.store or store_of(args.root)
    state = os.path.expanduser("~/.local/state/dotfiles-check")
    clone = args.clone or os.path.join(state, "clone")
    logs = os.path.join(store, "logs")
    os.makedirs(logs, exist_ok=True)
    lock = open(os.path.join(store, "lock"), "w")
    try:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        print("check-record: another recording holds the store", file=sys.stderr)
        return 1
    commit = checkout(source, clone)
    suites = args.suites or subprocess.run(
        ["make", "--no-print-directory", "-s", "check-suites"], cwd=clone, check=True, capture_output=True, text=True,
    ).stdout.split()
    start = time.time()
    red, faults, rows = [], {}, []
    for suite in suites:
        rc, new, cpu = run_suite(clone, suite, os.path.join(logs, suite + ".log"))
        git(clone, "reset", "--quiet", "--hard")
        git(clone, "clean", "-fdxq")
        tree = Tree(clone)
        old = read_record(store, suite)
        path = os.path.join(store, suite + ".json")
        rows.append({"suite": suite, "rc": rc, "cpu": cpu, "files": len(new["files"])})
        print(f"{suite} rc={rc} cpu={cpu} files={len(new['files'])} dirs={len(new['dirs'])}", flush=True)
        if rc == 0:
            write_json(path, new)
            digest = tree.digest(new)
            os.makedirs(os.path.dirname(green_path(store, suite, digest)), exist_ok=True)
            open(green_path(store, suite, digest), "w").close()
            continue
        # Red: a selection fault when this day's checks skipped it, or the record would skip it here.
        red.append(suite)
        skips = skipped_since(store, time.time() - 86400).get(suite, 0)
        would = old is not None and fresh(green_path(store, suite, tree.digest(old)), time.time())
        if skips or would:
            faults[suite] = f"skipped {skips} times in 24 h" + (", its record would skip it here" if would else "")
        # A red run stops early and reads less than a green one, so its own record is never stored. The old one stays,
        # widened by what the red run read, so an input the suite began to read is in the digest from now on. The date
        # stays, so a record that stays red still ages out. Every green stamp goes: the next check of any content runs
        # the suite and can stamp it again.
        if old is not None:
            old["files"] = sorted(set(old["files"]) | set(new["files"]))
            old["dirs"] = sorted(set(old["dirs"]) | set(new["dirs"]))
            write_json(path, old)
        shutil.rmtree(os.path.join(store, "green", suite), ignore_errors=True)
    prune(store, time.time())
    if not args.suites:
        write_json(os.path.join(store, "last-full.json"), {
            "at": int(start), "commit": commit, "seconds": int(time.time() - start),
            "cpu": round(sum(r["cpu"] for r in rows), 1), "red": red, "selection_faults": faults, "suites": rows,
        })
    print(f"check-record: {len(suites)} suites, {len(red)} red, {len(faults)} selection faults at {commit[:10]}")
    for suite in red:
        fault = f"selection fault ({faults[suite]})" if suite in faults else "red"
        print(f"  ✗ {suite}: {fault}; log {logs}/{suite}.log")
    if red and args.signal:
        return file_signal(commit, red, faults, logs)
    return 1 if red else 0


def file_signal(commit, red, faults, logs):
    title = f"Nightly check: {len(faults)} selection faults" if faults else "Nightly check: suites red on master"
    lines = [f"The nightly full `make check` of dotfiles at {commit} had red suites."]
    for suite in red:
        lines.append(f"- {suite}: " + (f"SELECTION FAULT, {faults[suite]}" if suite in faults else "red"))
    lines += [
        f"Logs: {logs}/<suite>.log. Rerun one: `make <suite>`.",
        "A selection fault means `make check` skipped a suite that is red: find the input its record misses "
        "(docs/check-selection.md) and add it to the digest or to CHECK_ALWAYS. Green on a rerun in the check clone "
        "points at a time limit too tight for the niced run on a loaded host.",
    ]
    factory = os.path.expanduser("~/.local/bin/factory")
    done = subprocess.run(
        [factory, "signal", "file", "--from", "agent:dotfiles", "--repo", "dotfiles", "--title", title, "--text", "\n".join(lines)],
        capture_output=True, text=True, timeout=60,
    )
    if done.returncode != 0:
        print("check-record: signal refused: " + (done.stderr or done.stdout).strip()[:300], file=sys.stderr)
        return 1
    return 0


def main():
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    sub = parser.add_subparsers(dest="verb", required=True)
    here = os.path.dirname(os.path.dirname(os.path.realpath(__file__)))
    for name in ("select", "record"):
        verb = sub.add_parser(name)
        verb.add_argument("--root", default=here)
        verb.add_argument("--store")
        verb.add_argument("suites", nargs="*")
        if name == "select":
            verb.add_argument("--all", action="store_true")
            verb.add_argument("--force", default="", help="suites that run whatever their digest (red last time, CHECK_ALWAYS)")
        else:
            verb.add_argument("--clone")
            verb.add_argument("--signal", action="store_true", help="file one factory signal when a suite is red")
    args = parser.parse_args()
    if args.verb == "select":
        select(args)
        return 0
    return record(args)


if __name__ == "__main__":
    sys.exit(main())
