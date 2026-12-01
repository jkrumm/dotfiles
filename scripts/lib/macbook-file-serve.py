#!/usr/bin/env python3
"""The MacBook side of the file verbs (scripts/iumac-gate.sh file-ls | file-get | file-put).

    macbook-file-serve.py ls|get|receive|place --home <dir> --stage <dir the gate made>

stdin: ls: the path (empty: the home folder), then "depth=<n>" and "newer=<minutes>"; get: the path; receive: the target
folder (empty or relative: in the inbox; ~/... or absolute: anywhere), then a tar stream; place: nothing.
get copies into <stage>/payload. A put is two steps: receive unpacks the tar into <stage>/payload, place moves it into the
target folder and never replaces a file. <stage>/meta gets where=, reason=, name= and skipped= lines for the gate.
Exit 0 done, 126 refused, 1 failed.

ls, get and a place outside the inbox run through the MacBook's herdr core (its Full Disk Access reaches Documents and
friends), the rest under sshd. Runs under /usr/bin/python3 (3.9).
"""

import os
import shutil
import stat
import sys
import tarfile
import time

INBOX = "Inbox/mini"
MAX_BYTES = int(os.environ.get("MACBOOK_FILE_MAX_BYTES", 4 * 1024**3))
MAX_FILES = int(os.environ.get("MACBOOK_FILE_MAX_FILES", 20000))
MAX_LINES = int(os.environ.get("MACBOOK_FILE_MAX_LINES", 5000))
CHUNK = 1024 * 1024


class Stop(Exception):
    def __init__(self, reason, detail="", code=126):
        super().__init__(reason)
        self.reason, self.detail, self.code = reason, detail, code


def say(text):
    sys.stdout.buffer.write((text + "\n").encode("utf-8", "replace"))


def clean(text):
    return "".join("?" if ord(c) < 32 or ord(c) == 127 else c for c in text)


def printable(text):
    return clean(text) == text


class Serve:
    def __init__(self, home, stage):
        self.home = os.path.realpath(home)
        self.stage = stage
        self.meta = {}

    def note(self, key, value):
        self.meta[key] = value
        with open(os.path.join(self.stage, "meta"), "w", encoding="utf-8") as f:
            for k, v in self.meta.items():
                f.write("%s=%s\n" % (k, clean(str(v))))

    # --- paths ---------------------------------------------------------------------------------------------------

    def expand(self, raw):
        """A MacBook path as written: from the home (with or without ~) or absolute."""
        if len(raw) > 4096 or not printable(raw):
            raise Stop("badpath", "control characters or too long")
        if raw == "~":
            raw = ""
        elif raw.startswith("~/"):
            raw = raw[2:]
        return os.path.join(self.home, raw)

    def resolve(self, raw):
        """(the path as shown, the resolved path)."""
        path = self.expand(raw)
        real = os.path.realpath(path)
        return os.path.normpath(path), real

    def shown(self, path):
        prefix = self.home + os.sep
        return path[len(prefix) :] if path.startswith(prefix) else path

    # --- ls ------------------------------------------------------------------------------------------------------

    def line(self, path, st):
        kind = "/" if stat.S_ISDIR(st.st_mode) else "@" if stat.S_ISLNK(st.st_mode) else ""
        size = str(st.st_size) if stat.S_ISREG(st.st_mode) else "-"
        when = time.strftime("%Y-%m-%d %H:%M", time.localtime(st.st_mtime))
        return "%s\t%s\t%s%s" % (when, size, clean(self.shown(path)), kind)

    def ls(self, raw, depth, newer):
        lexical, real = self.resolve(raw)
        try:
            st = os.stat(real)
        except FileNotFoundError:
            raise Stop("notfound", "no such file or folder", 1)
        except OSError as err:
            raise Stop("unreadable", str(err.strerror), 1)
        if not stat.S_ISDIR(st.st_mode):
            say(self.line(lexical, st))
            return
        cutoff = None if newer is None else time.time() - newer * 60
        count = 0
        todo = [(real, lexical, 1)]
        while todo:
            folder, shown_as, level = todo.pop(0)
            try:
                names = sorted(os.listdir(folder))
            except OSError as err:
                if level == 1:
                    raise Stop("unreadable", str(err.strerror), 1)
                say("# unreadable: " + clean(self.shown(shown_as)))
                continue
            for name in names:
                if name == ".DS_Store":
                    continue
                try:
                    entry = os.lstat(os.path.join(folder, name))
                except OSError:
                    continue
                if stat.S_ISDIR(entry.st_mode) and level < depth:
                    todo.append((os.path.join(folder, name), os.path.join(shown_as, name), level + 1))
                # newer: files only, as `find -type f -mmin` does.
                if cutoff is not None and not (stat.S_ISREG(entry.st_mode) and entry.st_mtime >= cutoff):
                    continue
                if count >= MAX_LINES:
                    say("# cut at %d entries: name a folder below, or use --newer" % MAX_LINES)
                    return
                say(self.line(os.path.join(shown_as, name), entry))
                count += 1

    # --- get -----------------------------------------------------------------------------------------------------

    def spend(self, size=0, files=0):
        self.bytes += size
        self.files += files
        if self.bytes > MAX_BYTES or self.files > MAX_FILES:
            raise Stop("toobig", "over %d bytes or %d files: ask for a smaller folder" % (MAX_BYTES, MAX_FILES))

    def write_new(self, path, source):
        fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o644)
        with os.fdopen(fd, "wb") as out:
            while True:
                block = source.read(CHUNK)
                if not block:
                    return
                self.spend(size=len(block))
                out.write(block)

    def copy(self, source, target):
        """Regular files and folders only; links and special files are counted as skipped."""
        st = os.lstat(source)
        if stat.S_ISDIR(st.st_mode):
            # A fetched folder that holds the staging folder would copy into itself.
            if os.path.samestat(st, os.stat(self.stage)):
                return
            self.spend(files=1)
            os.mkdir(target, 0o755)
            for name in sorted(os.listdir(source)):
                if name == ".DS_Store":
                    continue
                if not printable(name):
                    self.skipped += 1
                    continue
                self.copy(os.path.join(source, name), os.path.join(target, name))
        elif stat.S_ISREG(st.st_mode):
            self.spend(files=1)
            # O_NONBLOCK: a file swapped for a pipe must not hang the transfer.
            fd = os.open(source, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
            with os.fdopen(fd, "rb") as f:
                if not stat.S_ISREG(os.fstat(f.fileno()).st_mode):
                    raise Stop("changed", "a file changed while it was read", 1)
                self.write_new(target, f)
        else:
            self.skipped += 1
            return
        os.utime(target, (st.st_atime, st.st_mtime))

    def get(self, raw):
        if raw == "":
            raise Stop("badpath", "no path")
        lexical, real = self.resolve(raw)
        if not os.path.exists(real):
            raise Stop("notfound", "no such file or folder", 1)
        name = os.path.basename(lexical)
        if not name:
            raise Stop("badpath", "name a file or folder, not the whole disk")
        payload = os.path.join(self.stage, "payload")
        os.mkdir(payload, 0o700)
        self.bytes = self.files = self.skipped = 0
        try:
            self.copy(real, os.path.join(payload, name))
        except OSError as err:
            raise Stop("unreadable", str(err.strerror), 1)
        if not os.path.lexists(os.path.join(payload, name)):
            raise Stop("notfile", "not a file or folder", 1)
        self.note("name", name)
        self.note("skipped", self.skipped)

    # --- put -----------------------------------------------------------------------------------------------------

    @staticmethod
    def relative_parts(name):
        while name.startswith("./"):
            name = name[2:]
        name = name.rstrip("/")
        parts = name.split("/")
        for part in parts:
            if part in ("", ".", "..") or not printable(part) or len(part.encode("utf-8", "surrogateescape")) > 255:
                raise Stop("outside", "a write outside the target folder is refused: " + clean(name))
        return parts

    @staticmethod
    def real_dirs(base, parts):
        """base/parts as folders, each created when missing; a link or a file on the way refuses."""
        path = base
        for part in parts:
            path = os.path.join(path, part)
            try:
                os.mkdir(path, 0o755)
            except FileExistsError:
                if not stat.S_ISDIR(os.lstat(path).st_mode):
                    raise Stop("exists", "not a folder, nothing is replaced: " + part)
        return path

    @staticmethod
    def conflict(base, parts, is_dir):
        """A put merges into existing folders and refuses everything else that is already there."""
        path = base
        for index, part in enumerate(parts):
            path = os.path.join(path, part)
            try:
                st = os.lstat(path)
            except FileNotFoundError:
                return
            if not stat.S_ISDIR(st.st_mode) or (index == len(parts) - 1 and not is_dir):
                raise Stop("exists", "already there, a put never replaces: " + "/".join(parts[: index + 1]))

    def target(self, into):
        """(where, base, below) of a put: empty or relative is below the inbox, ~/... or absolute is that folder.
        base is created as named, links followed; every part below it is walked and a link there refuses."""
        if into == "~" or into.startswith("~/") or into.startswith("/"):
            return "disk", os.path.normpath(self.expand(into)), []
        parts = self.relative_parts(into) if into else []
        return "inbox", self.home, INBOX.split("/") + parts

    def receive(self, stream):
        try:
            into = stream.readline(8192).decode("utf-8").rstrip("\n")
        except UnicodeDecodeError:
            raise Stop("badpath", "not UTF-8")
        where, base, below = self.target(into)

        payload = os.path.join(self.stage, "payload")
        os.mkdir(payload, 0o700)
        self.bytes = self.files = 0
        try:
            with tarfile.open(fileobj=stream, mode="r|") as tar:
                for member in tar:
                    parts = self.relative_parts(member.name)
                    if not (member.isreg() or member.isdir()):
                        raise Stop("link", "only files and folders are accepted: " + clean(member.name))
                    self.spend(files=1)
                    staged = os.path.join(payload, *parts)
                    if member.isdir():
                        self.real_dirs(payload, parts)
                    else:
                        self.real_dirs(payload, parts[:-1])
                        self.write_new(staged, tar.extractfile(member))
                        os.utime(staged, (member.mtime, member.mtime))
        except tarfile.TarError:
            raise Stop("badstream", "not a complete tar stream", 1)
        except FileExistsError:
            raise Stop("duplicate", "two entries with one name")
        if not os.listdir(payload):
            raise Stop("empty", "nothing to put", 1)
        with open(os.path.join(self.stage, "target"), "w", encoding="utf-8") as f:
            f.write("\n".join([base] + below))
        self.note("where", where)

    @staticmethod
    def staged(payload):
        """(parts, staged path, is a folder) of everything received, a folder before what it holds."""
        for folder, dirs, files in os.walk(payload):
            dirs.sort()
            for name in sorted(dirs + files):
                path = os.path.join(folder, name)
                yield os.path.relpath(path, payload).split(os.sep), path, name in dirs

    def place_file(self, staged, target):
        """One file into place, never over an existing name."""
        try:
            # A hard link fails on an existing name: the one atomic never-replace.
            os.link(staged, target)
            return
        except FileExistsError:
            raise
        except OSError:
            pass  # another volume, or a filesystem without hard links: an exclusive create
        made = False
        try:
            with open(staged, "rb") as source, open(target, "xb") as out:
                made = True
                shutil.copyfileobj(source, out, CHUNK)
        except OSError:
            # A half-written file would block the retry: a put never replaces.
            if made:
                os.unlink(target)
            raise
        st = os.stat(staged)
        os.utime(target, (st.st_atime, st.st_mtime))

    def place(self):
        with open(os.path.join(self.stage, "target"), encoding="utf-8") as f:
            base, *below = f.read().split("\n")
        entries = list(self.staged(os.path.join(self.stage, "payload")))
        self.bytes = self.files = 0
        try:
            try:
                os.makedirs(base, exist_ok=True)
            except (FileExistsError, NotADirectoryError):
                raise Stop("exists", "not a folder, nothing is replaced: " + self.shown(base))
            base = self.real_dirs(base, below)
            for parts, _staged, is_dir in entries:
                self.conflict(base, parts, is_dir)
            for parts, staged, is_dir in entries:
                if is_dir:
                    self.real_dirs(base, parts)
                    continue
                target = os.path.join(self.real_dirs(base, parts[:-1]), parts[-1])
                try:
                    self.place_file(staged, target)
                except FileExistsError:
                    raise Stop("exists", "already there, a put never replaces: " + "/".join(parts))
                say(self.shown(target))
        except OSError as err:
            raise Stop("unwritable", str(err.strerror), 1)


def main(argv):
    if len(argv) != 6 or argv[1] not in ("ls", "get", "receive", "place") or argv[2] != "--home" or argv[4] != "--stage":
        sys.stderr.write("usage: macbook-file-serve.py ls|get|receive|place --home <dir> --stage <dir>\n")
        return 2
    serve = Serve(argv[3], argv[5])
    stream = sys.stdin.buffer
    try:
        if argv[1] == "receive":
            serve.receive(stream)
            return 0
        if argv[1] == "place":
            serve.place()
            return 0
        try:
            lines = stream.read(8192).decode("utf-8").split("\n")
        except UnicodeDecodeError:
            raise Stop("badpath", "not UTF-8")
        if argv[1] == "get":
            serve.get(lines[0])
            return 0
        options = dict(line.split("=", 1) for line in lines[1:] if "=" in line)
        try:
            depth = min(max(int(options.get("depth", "1")), 1), 5)
            newer = int(options["newer"]) if "newer" in options else None
        except ValueError:
            raise Stop("badoption", "depth and newer are numbers")
        serve.ls(lines[0], depth, newer)
        return 0
    except Stop as stop:
        serve.note("reason", stop.reason)
        serve.note("detail", stop.detail)
        return stop.code


if __name__ == "__main__":
    sys.exit(main(sys.argv))
