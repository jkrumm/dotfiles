#!/usr/bin/env python3
"""The mini runs no Docker VM. This daemon answers every Docker call with one line that says so.

It (com.jkrumm.docker-ondemand) owns the path every Docker client uses: ~/.colima/default/docker.sock is a symlink to our
listener, the `colima` context and /var/run/docker.sock point at the listener itself (~/.colima/docker-front.sock). While
the VM is stopped a request is answered with MESSAGE. No request starts the VM. A VM started by hand
(`make colima-start`, the `start` command below) is proxied to: lima's own socket, which the start creates on the public
path, is renamed to engine.sock. `colima stop` removes the `colima` docker context and falls back to `default`, so the daemon
creates it again, pointed at its own listener, and selects it. Nothing here stops the VM either: `make colima-stop`.

  docker-ondemand.py run     the daemon
  docker-ondemand.py start   start the VM by hand, then wait until the engine answers
  docker-ondemand.py check   one line, exit 1 when the daemon is not working

Env (tests): DOCKER_ONDEMAND_COLIMA, DOCKER_ONDEMAND_DOCKER, DOCKER_ONDEMAND_TICK_SECONDS, DOCKER_ONDEMAND_START_TIMEOUT.
"""

import asyncio
import fcntl
import hashlib
import json
import os
import stat
import subprocess
import sys
import time

HOME = os.path.expanduser("~")
PUBLIC = os.path.join(HOME, ".colima/default/docker.sock")
ENGINE = os.path.join(HOME, ".colima/default/engine.sock")
FRONT = os.path.join(HOME, ".colima/docker-front.sock")
HA_PID = os.path.join(HOME, ".colima/_lima/colima/ha.pid")
STATE = os.path.join(HOME, ".local/state/docker-ondemand/state.json")
STARTING = os.path.join(HOME, ".local/state/docker-ondemand/starting")  # present while a start by hand runs
LOG = os.path.join(HOME, "Library/Logs/docker-ondemand.log")
# the heartbeat pages a launchd restart nobody marked (scripts/lib/launchd-restarts.sh)
RESTART_MARK = os.path.join(HOME, ".local/state/devhost/deliberate-restart/com.jkrumm.docker-ondemand")
DOCKER_CONFIG = os.environ.get("DOCKER_CONFIG") or os.path.join(HOME, ".docker")
CONTEXT = os.path.join(DOCKER_CONFIG, "contexts/meta", hashlib.sha256(b"colima").hexdigest(), "meta.json")

COLIMA = os.environ.get("DOCKER_ONDEMAND_COLIMA", "/opt/homebrew/opt/colima/bin/colima")
DOCKER = os.environ.get("DOCKER_ONDEMAND_DOCKER", "/opt/homebrew/bin/docker")
TICK = float(os.environ.get("DOCKER_ONDEMAND_TICK_SECONDS", "0.5"))
START_TIMEOUT = float(os.environ.get("DOCKER_ONDEMAND_START_TIMEOUT", "300"))
STALE_SECONDS = 180
SAVE_SECONDS = 30

MESSAGE = "the mini runs no Docker VM, native Postgres and the VPS are the way, `make colima-start` starts it by hand"
DEAD_MESSAGE = "the Docker VM runs but its socket does not answer: `make colima-restart`"


def log(message):
    print(time.strftime("%Y-%m-%d %H:%M:%S ") + message, flush=True)


def vm_alive():
    try:
        with open(HA_PID) as handle:
            os.kill(int(handle.read().strip()), 0)
    except (OSError, ValueError):
        return False
    return True


def read_state():
    try:
        with open(STATE) as handle:
            value = json.load(handle)
    except (OSError, ValueError):
        return {}
    return value if isinstance(value, dict) else {}


def starting():
    """A start by hand is running: lima binds its socket on PUBLIC then."""
    try:
        return time.time() - os.stat(STARTING).st_mtime < START_TIMEOUT
    except OSError:
        return False


def link_target(path):
    """The target of a symlink, or None once it is gone: a stop removes the link between the lstat and this read."""
    try:
        return os.readlink(path)
    except OSError:
        return None


def claim():
    """Keep PUBLIC a symlink to our listener; a real socket there is lima's and moves to ENGINE. The link is made under the
    lock that start() holds for its whole run: no link lands over lima's socket while it binds, and a start's removal of
    the link cannot land between these reads and the link."""
    try:
        mode = os.lstat(PUBLIC).st_mode
    except FileNotFoundError:
        mode = None
    if mode is not None and stat.S_ISSOCK(mode):
        os.rename(PUBLIC, ENGINE)
    os.makedirs(os.path.dirname(STARTING), exist_ok=True)
    with open(STARTING + ".lock", "a") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            return  # a start by hand holds the lock: lima is binding its socket on PUBLIC
        if starting():
            return
        if mode is not None and stat.S_ISLNK(mode) and link_target(PUBLIC) == FRONT:
            return
        temporary = PUBLIC + ".new"
        if os.path.lexists(temporary):
            os.unlink(temporary)
        os.symlink(FRONT, temporary)
        os.replace(temporary, PUBLIC)


_context_retry_at = 0.0


def context_host():
    try:
        with open(CONTEXT) as handle:
            return json.load(handle)["Endpoints"]["docker"]["Host"]
    except (OSError, ValueError, KeyError, TypeError):
        return None


def current_context():
    try:
        with open(os.path.join(DOCKER_CONFIG, "config.json")) as handle:
            return json.load(handle).get("currentContext") or "default"
    except FileNotFoundError:
        return "default"
    except (OSError, ValueError, AttributeError):
        return None


def docker_context(*args):
    """One `docker context` write; a failure is logged and nothing is tried for a minute."""
    global _context_retry_at
    try:
        result = subprocess.run([DOCKER, "context", *args], capture_output=True, text=True, timeout=10)
        error = "" if result.returncode == 0 else result.stderr.strip()[-300:]
    except (OSError, subprocess.SubprocessError) as exc:
        error = str(exc)
    if error:
        _context_retry_at = time.monotonic() + 60
        log(f"docker context {args[0]} colima failed: {error}")


def keep_context():
    """The `colima` context points at FRONT, which a start never takes away, and is the current one; colima leaves an
    existing context alone. A stop removes it and falls back to `default`, whose socket has the gap; any other choice
    stays. Never during a start: colima creates it then and fails on a race."""
    if time.monotonic() < _context_retry_at:
        return
    wanted = "unix://" + FRONT
    if context_host() != wanted:
        verb = "update" if os.path.exists(CONTEXT) else "create"
        docker_context(verb, "colima", "--description", "colima", "--docker", "host=" + wanted)
    if context_host() == wanted and current_context() == "default":
        docker_context("use", "colima")


def parse_head(head):
    """Method, path, query, version and headers of a request head without its blank line; None when malformed."""
    lines = head.split(b"\r\n")
    parts = lines[0].decode(errors="replace").split(" ")
    if len(parts) != 3:
        return None
    method, target, version = parts
    path, _, query = target.partition("?")
    headers = {}
    for line in lines[1:]:
        name, sep, value = line.partition(b":")
        if sep:
            headers[name.strip().lower().decode(errors="replace")] = value.strip().decode(errors="replace")
    return {"method": method, "path": path, "query": query, "version": version, "headers": headers}


async def read_head(reader):
    """The next request head with its blank line; None at the end of the connection."""
    try:
        return await reader.readuntil(b"\r\n\r\n")
    except (asyncio.IncompleteReadError, asyncio.LimitOverrunError, OSError):
        return None


def refusal(message, head_only):
    body = json.dumps({"message": message}).encode()
    head = (b"HTTP/1.1 500 Internal Server Error\r\nContent-Type: application/json\r\n"
            b"Connection: close\r\nContent-Length: %d\r\n\r\n" % len(body))
    return head if head_only else head + body


async def engine_answers():
    writer = None
    try:
        reader, writer = await asyncio.wait_for(asyncio.open_unix_connection(ENGINE), 5)
        writer.write(b"GET /_ping HTTP/1.0\r\nHost: docker\r\n\r\n")
        response = await asyncio.wait_for(reader.read(), 10)
    except (OSError, asyncio.TimeoutError):
        return False
    finally:
        if writer:
            writer.close()
    return response.split(b" ")[1:2] == [b"200"]


def mark_restart():
    try:
        os.makedirs(os.path.dirname(RESTART_MARK), exist_ok=True)
        with open(RESTART_MARK, "a") as handle:
            handle.write(f"{int(time.time())}\n")
    except OSError as exc:
        log(f"no restart marker, the heartbeat will page this restart: {exc}")


class Daemon:
    def __init__(self):
        self.connections = 0
        self.state = None

    def save(self):
        os.makedirs(os.path.dirname(STATE), exist_ok=True)
        with open(STATE + ".tmp", "w") as handle:
            json.dump({"pid": os.getpid(), "state": self.state, "updated": time.time()}, handle)
        os.replace(STATE + ".tmp", STATE)

    def look(self):
        """Note a start or stop of the VM; each one is a line in the log."""
        state = "starting" if starting() else "up" if vm_alive() else "stopped"
        if state == self.state:
            return
        if state == "up":
            log("the VM is up")
        elif state == "stopped":
            if self.state == "up":
                log("the VM is stopped")
            if os.path.lexists(ENGINE):
                os.unlink(ENGINE)
        self.state = state
        self.save()

    async def serve(self, reader, writer):
        self.connections += 1
        upstream = None
        try:
            alive = vm_alive()
            if alive:
                try:
                    upstream = await asyncio.open_unix_connection(ENGINE)
                except OSError:
                    pass
            if upstream is None:
                await self.refuse(reader, writer, DEAD_MESSAGE if alive and not starting() else MESSAGE)
                return
            sending = asyncio.ensure_future(pipe(reader, upstream[1]))
            # the engine ends the exchange: a client's half close (`docker run -i`) must not cut the answer
            await pipe(upstream[0], writer)
            sending.cancel()
        finally:
            self.connections -= 1
            for stream in (writer, upstream and upstream[1]):
                if stream:
                    stream.close()

    async def refuse(self, reader, writer, message):
        head = await read_head(reader)
        if head is None:
            return
        request = parse_head(head[:-4])
        try:
            writer.write(refusal(message, request is not None and request["method"] == "HEAD"))
            await writer.drain()
            writer.write_eof()
            # a body still on the way: closing over it would reset the client before it reads the answer
            await asyncio.wait_for(reader.read(), 1)
        except (OSError, asyncio.TimeoutError):
            pass

    async def run(self):
        # before the first state: a deploy that lands during startup must not become "own"
        own = os.stat(__file__).st_mtime
        os.makedirs(os.path.dirname(PUBLIC), exist_ok=True)
        if os.path.lexists(FRONT):
            os.unlink(FRONT)
        server = await asyncio.start_unix_server(self.serve, FRONT)
        os.chmod(FRONT, 0o600)
        claim()
        keep_context()
        self.look()
        self.save()
        saved = time.monotonic()
        async with server:
            while True:
                await asyncio.sleep(TICK)
                claim()
                if not starting():
                    keep_context()  # a stop by hand removes it
                self.look()
                if time.monotonic() - saved >= SAVE_SECONDS:
                    saved = time.monotonic()
                    self.save()
                # a deploy changed this file: take it over when nothing is connected (launchd starts it again)
                if os.stat(__file__).st_mtime != own and not self.connections and not starting():
                    log("this file changed: exiting for launchd to start the new one")
                    mark_restart()
                    return


async def pipe(reader, writer, watch=None):
    try:
        while True:
            chunk = await reader.read(65536)
            if not chunk:
                break
            if watch:
                watch(chunk)
            writer.write(chunk)
            await writer.drain()
    except OSError:
        writer.close()
        return
    # a half close: the peer may already have answered and gone, and its answer must still reach the other side
    if writer.can_write_eof():
        try:
            writer.write_eof()
        except OSError:
            pass


def start():
    """The one way the VM starts: by hand. One start at a time: a second one waits, then finds the VM up."""
    os.makedirs(os.path.dirname(STARTING), exist_ok=True)
    with open(STARTING + ".lock", "w") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        code = start_locked()
    claim()  # the link comes back now, not at the daemon's next tick: no link is made while the lock is held
    return code


def start_locked():
    if vm_alive():
        print("docker VM already up")
        return 0
    os.makedirs(os.path.dirname(LOG), exist_ok=True)
    with open(LOG, "a") as handle:
        handle.write(time.strftime("%Y-%m-%d %H:%M:%S ") + "starting the VM by hand\n")
    open(STARTING, "w").close()
    try:
        return start_vm()
    finally:
        os.unlink(STARTING)  # kept through the engine wait: check() reads the link as away for the whole start


def start_vm():
    try:
        if os.path.lexists(ENGINE):
            os.unlink(ENGINE)  # a dead one from before
        if os.path.islink(PUBLIC):
            os.unlink(PUBLIC)  # lima refuses to bind its socket over a link: ours steps aside for the start
        code = subprocess.run([COLIMA, "start"], stdin=subprocess.DEVNULL, timeout=START_TIMEOUT).returncode
    except (OSError, subprocess.SubprocessError) as exc:
        print(f"colima start: {exc}", file=sys.stderr)
        code = 1
    if code != 0:
        print(f"docker VM did not start (colima rc={code})", file=sys.stderr)
        return 1
    deadline = time.monotonic() + 60
    while not asyncio.run(engine_answers()):
        if time.monotonic() >= deadline:
            print("the engine socket does not answer: is com.jkrumm.docker-ondemand loaded?", file=sys.stderr)
            return 1
        time.sleep(0.2)
    print("docker VM up (stop it: make colima-stop)")
    return 0


def check():
    value = read_state()
    age = time.time() - value.get("updated", 0)
    if age > STALE_SECONDS:
        return f"docker-ondemand has not written its state for {age:.0f}s (launchctl print gui/$UID/com.jkrumm.docker-ondemand)", 1
    if value.get("state") == "starting":
        return "docker VM starting: the public link is away for the start", 0
    if link_target(PUBLIC) != FRONT:
        return f"{PUBLIC} is not the link to the daemon: a client gets no answer", 1
    if not os.path.exists(FRONT):
        return f"{FRONT} is missing: the daemon does not listen", 1
    return f"docker VM {value.get('state')}", 0


def main():
    command = sys.argv[1] if len(sys.argv) > 1 else "run"
    if command == "check":
        line, code = check()
        print(line)
        return code
    if command == "start":
        return start()
    if command != "run":
        print(__doc__, file=sys.stderr)
        return 2

    asyncio.run(Daemon().run())
    return 0


if __name__ == "__main__":
    sys.exit(main())
