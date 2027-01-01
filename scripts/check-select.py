#!/usr/bin/env python3
"""Which suites of `make check` must run, from what each one reads.

select  prints "run <suite> <digest|->" or "skip <suite> <digest>" per suite (scripts/check-run.sh calls it)
record  runs every suite one at a time in a private clone and records the files it read and the directories it
        listed (access times), stamps the green ones and reports red ones (`make check-record`, nightly)

A record is <store>/<suite>.json; a green run of a suite at some content is the empty file
<store>/green/<suite>/<digest>. The store is check-record/ in the repo's common git dir, shared by every
worktree. The digest covers the content of the recorded files and of the runner, and the entry names of every
listed directory and every input's parent directories (a test for existence leaves no access time). Of the Makefile
it covers the part the suite can depend on (Slicer). docs/check-selection.md.
"""

import argparse
import fcntl
import hashlib
import json
import os
import re
import shutil
import signal
import subprocess
import sys
import time

# Inputs of every suite whatever its record says: what runs it and what defines it.
RUNNER = ("scripts/check-run.sh", "scripts/check-select.py")
MAKEFILE = "Makefile"
# Suites that read this repo's Makefile as data (scripts/makefile-readers.test.py finds them): the whole file counts.
WHOLE_MAKEFILE = frozenset({"rd-test", "deploy-guard-test", "macbook-sync-test", "makefile-readers-test", "agent-shell-test",
                            "fresh-mini-test", "lead-bundle-test"})
# The rules that start the suites: their own text counts for every suite, the targets they start do not.
RUNNER_RULES = ("check", "check-linux", "check-linux-step")
# Which suites there are says nothing about what one of them does.
SUITE_LISTS = frozenset({"CHECK_SERIAL", "CHECK_SLOW"})
MAX_AGE = 14 * 86400
SUITE_TIMEOUT = 900


def git(root, *args):
    return subprocess.run(["git", "-C", root, *args], check=True, capture_output=True, text=True).stdout


def store_of(root):
    return os.path.join(git(root, "rev-parse", "--path-format=absolute", "--git-common-dir").strip(), "check-record")


class Unreadable(Exception):
    """The slicer cannot tell what this part of the Makefile depends on."""


class Slicer:
    """The part of a Makefile that a target can depend on, in file order; the whole text when that cannot be told.

    Always in: what make acts on while it parses (conditionals with their bodies, define, export, $(shell ...)
    assignments, special targets), names every recipe's environment holds, and RUNNER_RULES. Then, for the target: its
    rule, its prerequisites, the targets it calls through make, and every variable any of these refers to. Comment
    lines outside recipes count for nothing.
    """

    ASSIGN = re.compile(r"(?:override\s+)?([\w.-]+)\s*(?:::?=|\?=|\+=|!=|=)")
    CONDITIONAL = re.compile(r"(?:ifeq|ifneq|ifdef|ifndef)\b")
    PARSE_TIME = re.compile(r"\$[({](?:shell|error|warning|info)\b")
    # A name make itself reads, or one that is in every environment and so reaches every recipe.
    AMBIENT = re.compile(r"(?:SHELL|\.SHELLFLAGS|MAKE\w*|MFLAGS|GNUMAKEFLAGS|VPATH|PATH|HOME|USER|LOGNAME|TMPDIR|LANG|LC_\w+|TERM|CI)$")
    REFERENCE = re.compile(r"\$(?:[({]([^\s(){}$:,=]*)(\$?)|(\w))")
    MAKE_CALL = re.compile(r"\$[({]MAKE[)}]")
    PLAIN_MAKE = re.compile(r"(?<![\w.-])g?make\b([^;|&]*)")
    WORD = re.compile(r"""(?:[^\s"';|&()]|"[^"]*"|'[^']*')+|[;|&()]""")

    def __init__(self, text):
        self.text = text
        self.items = []  # the text of each item, in file order
        self.always = set()
        self.variables = {}  # name -> items that assign it
        self.rules = {}  # target -> items of its rules
        self.prerequisites = {}
        self.phony = set()
        try:
            self.parse()
            self.readable = True
        except Unreadable:
            self.readable = False

    @staticmethod
    def logical_lines(text):
        joined = ""
        for line in text.split("\n"):
            joined += line
            if (len(line) - len(line.rstrip("\\"))) % 2:
                joined += "\n"
                continue
            yield joined
            joined = ""
        if joined:
            yield joined

    def add(self, text, always=False):
        self.items.append(text)
        if always:
            self.always.add(len(self.items) - 1)
        return len(self.items) - 1

    def parse(self):
        depth = defines = 0
        rule = None  # the item recipe lines belong to
        for line in self.logical_lines(self.text):
            word = line.strip()
            if defines:
                self.items[block] += "\n" + line
                defines += bool(re.match(r"define\b", word)) - bool(re.match(r"endef\b", word))
                continue
            if line.startswith("\t") and rule is not None:
                self.items[rule] += "\n" + line
                if depth:
                    self.always.add(rule)
                continue
            if not word or word.startswith("#"):
                continue
            if line.startswith("\t"):
                raise Unreadable("a tab line outside a rule")
            if re.match(r"(?:override\s+)?define\b", word):
                block, defines, rule = self.add(line, always=True), 1, None
            elif self.CONDITIONAL.match(word):
                depth += 1
                self.add(line, always=True)
            elif re.match(r"(?:else|endif)\b", word):
                depth -= word.startswith("endif")
                # Recipe lines after it still belong to the rule before it.
                self.add(line, always=True)
            elif re.match(r"(?:un)?export\b", word):
                if re.fullmatch(r"(?:un)?export\s*(?:#.*)?", word):
                    raise Unreadable("every variable is exported")
                self.export(line, word)
                rule = None
            elif match := self.ASSIGN.match(word):
                always = depth or self.PARSE_TIME.search(word) or "!=" in match[0] or self.AMBIENT.match(match[1])
                self.variables.setdefault(match[1], []).append(self.add(line, always))
                rule = None
            elif re.match(r"\$[({](?:error|warning|info)\b", word):
                self.add(line, always=True)
                rule = None
            else:
                rule = self.rule(line, word, depth)
        if depth or defines:
            raise Unreadable("an open block")
        for text in self.items:
            text = text.replace("$$", "")
            if re.search(r"\$[({](?:eval|call)\b", text) or any(m[2] for m in self.REFERENCE.finditer(text)):
                raise Unreadable("eval, call or a computed variable name")

    def export(self, line, word):
        item = self.add(line, always=True)
        rest = re.sub(r"^(?:un)?export\s+", "", word)
        if match := self.ASSIGN.match(rest):
            self.variables.setdefault(match[1], []).append(item)
        elif "$" in rest:
            raise Unreadable("a computed export")
        else:
            self.items[item] += "".join(f"\n$({name})" for name in rest.split("#")[0].split())

    def rule(self, line, word, depth):
        head = re.split(r"(?<!\\)#", word)[0]
        targets, colon, rest = head.partition(":")
        # include, vpath, computed targets, pattern and double-colon rules.
        if not colon or re.search(r"[$%=]", targets) or rest.startswith(":") or re.match(r"(?:-?include|sinclude|vpath)\b", word):
            raise Unreadable(word)
        names = targets.split()
        if names == [".PHONY"] and "$" not in rest and not depth:
            self.phony.update(rest.split())
            return self.add("")
        special = any(name.startswith(".") for name in names)
        item = self.add(line, always=depth or special or self.PARSE_TIME.search(head))
        if not self.ASSIGN.match(rest.strip()):
            before = rest.split(";")[0].replace("|", " ")
            if re.search(r"[:%]", re.sub(r"\$[({][^)}]*[)}]", "", before)):
                raise Unreadable(word)
        else:
            before = ""
        for name in names:
            self.rules.setdefault(name, []).append(item)
            self.prerequisites.setdefault(name, []).extend(before.split())
        return item

    def called(self, text):
        """The targets a rule's recipe, or a variable's value, makes."""
        found = set()
        if re.match(r"\$[({](?:error|warning|info)\b", text):
            return found
        for index, line in enumerate(text.replace("\\\n", " ").split("\n")):
            if index == 0:
                line = re.sub(r"(?<!\\)#.*", "", line)
            for match in self.MAKE_CALL.finditer(line):
                rest = line[match.end():]
                if rest[:1] not in ("", " ", "\t"):
                    raise Unreadable("make handed to another program")
                named = False
                for word in self.WORD.findall(rest):
                    if word in ";|&()":
                        break
                    if re.match(r"\w+=", word) or re.fullmatch(r"--no-print-directory|-[skBn]+", word):
                        continue
                    # Redirections and what follows them name no target.
                    if re.match(r"\d*[<>]", word):
                        break
                    if word not in self.rules:
                        raise Unreadable(f"make {word}")
                    found.add(word)
                    named = True
                if not named:
                    raise Unreadable("make with no target")
            # It may be prose (an echo): every word that is a target counts, and none at all cannot be told.
            for match in self.PLAIN_MAKE.finditer(line):
                named = {word for word in re.findall(r"[\w.-]+", match[1]) if word in self.rules}
                if not named or "$" in match[1]:
                    raise Unreadable("make with no target that can be read")
                found |= named
        return found

    def slice(self, target):
        """The text a suite's digest covers."""
        if not self.readable or target in WHOLE_MAKEFILE or target not in self.rules:
            return self.text
        try:
            return self.closure(target)
        except Unreadable:
            return self.text

    def closure(self, target):
        taken, targets = set(), set()
        runner = {item for name in RUNNER_RULES for item in self.rules.get(name, ())}
        todo, goals = [*self.always, *runner], [target]
        while todo or goals:
            if goals:
                name = goals.pop()
                if "$" in name:
                    raise Unreadable("a computed prerequisite")
                if name in targets or name not in self.rules:
                    continue
                targets.add(name)
                todo.extend(self.rules[name])
                goals.extend(self.prerequisites[name])
                # A runner's rule may be taken already, without the targets it calls.
                for item in self.rules[name]:
                    goals.extend(self.called(self.items[item]))
                continue
            item = todo.pop()
            if item in taken:
                continue
            taken.add(item)
            text = self.items[item].replace("$$", "")
            if item not in runner:
                if re.search(r"MAKEFILE_LIST|\.VARIABLES|\bMakefile\b", text):
                    raise Unreadable("the Makefile read as data")
                goals.extend(self.called(self.items[item]))
            for match in self.REFERENCE.finditer(text):
                name = match[1] or match[3]
                if name and name not in SUITE_LISTS:
                    todo.extend(self.variables.get(name, ()))
        phony = sorted(targets & self.phony)
        return "\n".join([*(self.items[item] for item in sorted(taken)), f".PHONY: {phony}"])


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
        self.slicer = None

    def makefile(self, suite):
        if self.slicer is None:
            try:
                with open(os.path.join(self.root, MAKEFILE), encoding="utf-8", errors="surrogateescape") as handle:
                    self.slicer = Slicer(handle.read())
            except OSError:
                self.slicer = Slicer("")
        return hashlib.sha256(self.slicer.slice(suite).encode("utf-8", "surrogateescape")).hexdigest()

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

    def digest(self, suite, record):
        files = sorted((set(record["files"]) | set(RUNNER)) - {MAKEFILE})
        dirs = set(record["dirs"]) | {"."}
        for path in files:
            while path:
                path = os.path.dirname(path)
                dirs.add(path or ".")
        out = hashlib.sha256(f"M {self.makefile(suite)}\n".encode())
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
        digest = tree.digest(suite, record)
        if not args.all and suite not in force and fresh(green_path(store, suite, digest), now):
            skipped.append((suite, digest))
            print("skip", suite, digest)
        else:
            print("run", suite, digest)
    if skipped:
        with open(os.path.join(store, "skips.log"), "a") as handle:
            handle.write("".join(f"{int(now)} {suite} {digest}\n" for suite, digest in skipped))


def skipped_since(store, since):
    """The digest each skip since the time was taken with, per suite. Rows from before digests were logged are dropped."""
    try:
        with open(os.path.join(store, "skips.log")) as handle:
            rows = [line.split() for line in handle]
    except OSError:
        return {}
    digests = {}
    for row in rows:
        if len(row) == 3 and row[0].isdigit() and int(row[0]) >= since:
            digests.setdefault(row[1], []).append(row[2])
    return digests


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
            digest = tree.digest(suite, new)
            os.makedirs(os.path.dirname(green_path(store, suite, digest)), exist_ok=True)
            open(green_path(store, suite, digest), "w").close()
            continue
        # Red: a selection fault when this day's checks skipped it, or the record would skip it here.
        red.append(suite)
        # A skip is a fault only when it took the content this red run failed on. A skip of older content, which was
        # green then, is no fault: the red run is on content edited since.
        red_digest = None if old is None else tree.digest(suite, old)
        skips = skipped_since(store, time.time() - 86400).get(suite, []).count(red_digest)
        would = old is not None and fresh(green_path(store, suite, red_digest), time.time())
        if skips or would:
            faults[suite] = f"skipped {skips} times in 24 h" + (", its record would skip it here" if would else "")
        # A red run stops early and reads less than a green one, so its own record is never stored. The old one stays,
        # widened by what the red run read, so an input it read is in the digest from now on. The date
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
