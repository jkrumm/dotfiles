#!/usr/bin/env python3
"""The MacBook side of the file verbs (scripts/iumac-gate.sh file-ls | file-get | file-put). All containment lives here.

    macbook-file-serve.py ls|get|put --home <dir> --stage <empty dir the gate made>

stdin: ls: the path (empty: the roots), then "depth=<n>" and "newer=<minutes>"; get: the path; put: the target folder
below the inbox (may be empty), then a tar stream. The mini wrote all of it, so all of it is untrusted.
get copies into <stage>/payload and never writes anywhere else; put writes only below the inbox and never replaces a file.
<stage>/meta gets root=, reason=, name= and skipped= lines for the gate (its log takes the root, never a file name).
Exit 0 done, 126 refused, 1 failed.

ls and get run through the MacBook's herdr core (its Full Disk Access reaches Documents and friends), put under sshd.
Runs under /usr/bin/python3 (3.9).
"""

import os
import stat
import sys
import tarfile
import time

ROOTS_FILE = "SourceRoot/dotfiles/config/macbook-read-roots.tsv"
CONSENT_FILE = ".config/jk/file-roots.consent"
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

    # --- the roots and the grant -------------------------------------------------------------------------------

    def rows(self, path):
        out = []
        try:
            with open(path, encoding="utf-8") as f:
                lines = f.read().split("\n")
        except FileNotFoundError:
            return out
        for line in lines:
            if not line.strip() or line.startswith("#"):
                continue
            parts = line.split("\t")
            if len(parts) == 2 and parts[1] in ("read", "inbox"):
                out.append((parts[0], parts[1]))
        return out

    def listed(self):
        """The usable rows as (name, mode, granted). A row counts as granted only when the consent holds it unchanged."""
        granted = set(self.rows(os.path.join(self.home, CONSENT_FILE)))
        out = []
        for name, mode in self.rows(os.path.join(self.home, ROOTS_FILE)):
            parts = name.split("/")
            if name.startswith("/"):
                if len(parts) < 3 or parts[1] != "Volumes" or any(p in ("", ".", "..") for p in parts[1:]):
                    continue
            elif any(p in ("", ".", "..", "~") for p in parts):
                continue
            out.append((name, mode, (name, mode) in granted))
        return out

    def expand(self, name):
        return name if name.startswith("/") else os.path.join(self.home, name)

    # --- containment ---------------------------------------------------------------------------------------------

    @staticmethod
    def ident(path):
        try:
            st = os.stat(path)
        except OSError:
            return None
        return (st.st_dev, st.st_ino)

    def within(self, real, root_real):
        """Is the resolved path the root or below it? By file identity, so case and umlaut form do not matter."""
        want = self.ident(root_real)
        if want is None:
            return False
        while True:
            if self.ident(real) == want:
                return True
            parent = os.path.dirname(real)
            if parent == real:
                return False
            real = parent

    def requested(self, raw):
        """The asked path as an absolute lexical path. `..` is refused, never resolved."""
        if len(raw) > 1024 or not printable(raw):
            raise Stop("badpath", "control characters or too long")
        if raw == "~" or (raw.startswith("~") and not raw.startswith("~/")):
            raise Stop("outside", "only ~/<folder> below a read root")
        if raw.startswith("~/"):
            raw = raw[2:]
        if ".." in raw.split("/"):
            raise Stop("dotdot", "a path with .. is refused")
        return os.path.normpath(raw if raw.startswith("/") else os.path.join(self.home, raw))

    def resolve(self, raw):
        """(lexical, resolved) when the resolved path is inside a granted root; refuses before it tells whether it exists."""
        lexical = self.requested(raw)
        real = os.path.realpath(lexical)
        ungranted = None
        for name, _mode, granted in self.listed():
            root_real = os.path.realpath(self.expand(name))
            # A root that resolves to the home directory or above it is never served.
            if self.within(self.home, root_real) or not self.within(real, root_real):
                continue
            if granted:
                self.note("root", name)
                return lexical, real
            ungranted = name
        # A granted root that is not there (the inbox before the first put, an unmounted volume) has no identity to match.
        for name, _mode, granted in self.listed():
            root = self.expand(name)
            if granted and not os.path.exists(root) and (lexical == root or lexical.startswith(root + os.sep)):
                self.note("root", name)
                raise Stop("notfound", "the granted folder %s is not there on the MacBook" % name, 1)
        if ungranted is not None:
            self.note("root", ungranted)
            raise Stop("notgranted", "the owner has not granted the root " + ungranted)
        raise Stop("outside", "not below a read root (macbook-file ls lists them)")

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
        if raw == "":
            rows = self.listed()
            if not any(granted for _n, _m, granted in rows):
                raise Stop("notgranted", "no root is granted")
            for name, mode, granted in rows:
                say("%s\t%s\t%s" % (name, mode, "granted" if granted else "not granted"))
            return
        lexical, real = self.resolve(raw)
        try:
            st = os.stat(real)
        except FileNotFoundError:
            raise Stop("notfound", "no such file or folder", 1)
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
                raise Stop("outside", "a write outside the inbox is refused: " + clean(name))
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
    def conflict(inbox, parts, is_dir):
        """A put merges into existing folders and refuses everything else that is already there."""
        path = inbox
        for index, part in enumerate(parts):
            path = os.path.join(path, part)
            try:
                st = os.lstat(path)
            except FileNotFoundError:
                return
            if not stat.S_ISDIR(st.st_mode) or (index == len(parts) - 1 and not is_dir):
                raise Stop("exists", "already in the inbox, a put never replaces: " + "/".join(parts[: index + 1]))

    def put(self, stream):
        inboxes = [(name, granted) for name, mode, granted in self.listed() if mode == "inbox"]
        if len(inboxes) != 1 or inboxes[0][0].startswith("/"):
            raise Stop("noinbox", "the roots file needs exactly one inbox row below the home directory")
        inbox_name, granted = inboxes[0]
        self.note("root", inbox_name)
        if not granted:
            raise Stop("notgranted", "the owner has not granted the inbox " + inbox_name)

        try:
            into = stream.readline(2048).decode("utf-8").rstrip("\n")
        except UnicodeDecodeError:
            raise Stop("badpath", "not UTF-8")
        if into.startswith("/"):
            raise Stop("outside", "a write outside the inbox is refused")
        prefix = self.relative_parts(into) if into else []

        payload = os.path.join(self.stage, "payload")
        os.mkdir(payload, 0o700)
        self.bytes = self.files = 0
        entries = []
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
                    entries.append((parts, staged, member.isdir()))
        except tarfile.TarError:
            raise Stop("badstream", "not a complete tar stream", 1)
        except FileExistsError:
            raise Stop("duplicate", "two entries with one name")
        if not entries:
            raise Stop("empty", "nothing to put", 1)

        base = self.real_dirs(self.home, inbox_name.split("/"))
        for parts, _staged, is_dir in entries:
            self.conflict(base, prefix + parts, is_dir)
        for parts, staged, is_dir in entries:
            parts = prefix + parts
            if is_dir:
                self.real_dirs(base, parts)
                continue
            folder = self.real_dirs(base, parts[:-1])
            try:
                # A hard link fails on an existing name: the one atomic never-replace.
                os.link(staged, os.path.join(folder, parts[-1]))
            except FileExistsError:
                raise Stop("exists", "already in the inbox, a put never replaces: " + "/".join(parts))
            say("%s/%s" % (inbox_name, "/".join(parts)))


def main(argv):
    if len(argv) != 6 or argv[1] not in ("ls", "get", "put") or argv[2] != "--home" or argv[4] != "--stage":
        sys.stderr.write("usage: macbook-file-serve.py ls|get|put --home <dir> --stage <dir>\n")
        return 2
    serve = Serve(argv[3], argv[5])
    stream = sys.stdin.buffer
    try:
        if argv[1] == "put":
            serve.put(stream)
            return 0
        try:
            lines = stream.read(4096).decode("utf-8").split("\n")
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
