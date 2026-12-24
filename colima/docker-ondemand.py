#!/usr/bin/env python3
"""The mini's Colima VM runs only while something uses Docker.

This daemon (com.jkrumm.docker-ondemand) owns the path every Docker client already uses,
~/.colima/default/docker.sock: it is a symlink to our listener, and the `colima` context points at the
listener itself. /var/run/docker.sock points at the listener's own socket, ~/.colima/docker-front.sock, which a start
never removes. A connection starts the VM when it is stopped and is then proxied to the engine; lima's own socket, which `colima start` creates on that path, is renamed to engine.sock at once. A start removes the link first: lima refuses to
bind over it. The VM is stopped after 15 minutes with no
running container and no connected client. `colima stop` removes the `colima` docker context, without which the CLI fails
before it reaches any socket, and falls back to `default`, so the daemon creates it again, pointed at its own listener (that
path stays during a start), and selects it.

A read that must not wake the VM or count as use (heartbeat, registry) connects to engine.sock.

  docker-ondemand.py run     the daemon
  docker-ondemand.py check   one line, exit 1 when the daemon is not working or the last start failed (never wakes)

Env (tests): DOCKER_ONDEMAND_COLIMA, DOCKER_ONDEMAND_DOCKER, DOCKER_ONDEMAND_IDLE_SECONDS, DOCKER_ONDEMAND_TICK_SECONDS,
DOCKER_ONDEMAND_POLL_SECONDS, DOCKER_ONDEMAND_START_TIMEOUT, DOCKER_ONDEMAND_COOLDOWN_SECONDS.
"""

import asyncio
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
# the heartbeat pages a launchd restart nobody marked (scripts/lib/launchd-restarts.sh)
RESTART_MARK = os.path.join(HOME, ".local/state/devhost/deliberate-restart/com.jkrumm.docker-ondemand")
DOCKER_CONFIG = os.environ.get("DOCKER_CONFIG") or os.path.join(HOME, ".docker")
CONTEXT = os.path.join(DOCKER_CONFIG, "contexts/meta", hashlib.sha256(b"colima").hexdigest(), "meta.json")

COLIMA = os.environ.get("DOCKER_ONDEMAND_COLIMA", "/opt/homebrew/opt/colima/bin/colima")
DOCKER = os.environ.get("DOCKER_ONDEMAND_DOCKER", "/opt/homebrew/bin/docker")
IDLE = float(os.environ.get("DOCKER_ONDEMAND_IDLE_SECONDS", "900"))
TICK = float(os.environ.get("DOCKER_ONDEMAND_TICK_SECONDS", "0.5"))
POLL = float(os.environ.get("DOCKER_ONDEMAND_POLL_SECONDS", "30"))
START_TIMEOUT = float(os.environ.get("DOCKER_ONDEMAND_START_TIMEOUT", "300"))
COOLDOWN = float(os.environ.get("DOCKER_ONDEMAND_COOLDOWN_SECONDS", "600"))
FAST_FAILS = 3
STALE_SECONDS = 180


def log(message):
    print(time.strftime("%Y-%m-%d %H:%M:%S ") + message, flush=True)


def vm_alive():
    try:
        with open(HA_PID) as handle:
            os.kill(int(handle.read().strip()), 0)
    except (OSError, ValueError):
        return False
    return True


def boot_id():
    try:
        out = subprocess.run(["/usr/sbin/sysctl", "-n", "kern.boottime"], capture_output=True, text=True, timeout=10).stdout
    except (OSError, subprocess.SubprocessError):
        return ""
    return out.split("}")[0].strip()


def read_state():
    try:
        with open(STATE) as handle:
            value = json.load(handle)
    except (OSError, ValueError):
        return {}
    return value if isinstance(value, dict) else {}


_starting = False  # True while colima start runs: lima binds its socket on PUBLIC then


def claim():
    """Keep PUBLIC a symlink to our listener; a real socket there is lima's and moves to ENGINE."""
    try:
        mode = os.lstat(PUBLIC).st_mode
    except FileNotFoundError:
        mode = None
    if mode is not None and stat.S_ISSOCK(mode):
        os.rename(PUBLIC, ENGINE)
    elif mode is not None and stat.S_ISLNK(mode) and os.readlink(PUBLIC) == FRONT:
        return
    elif mode is None and _starting:
        return  # lima is binding its socket; a link here would make it refuse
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


async def engine_get(path):
    """GET on the engine socket; None when it does not answer 200."""
    writer = None
    try:
        reader, writer = await asyncio.wait_for(asyncio.open_unix_connection(ENGINE), 5)
        writer.write(f"GET {path} HTTP/1.0\r\nHost: docker\r\n\r\n".encode())
        response = await asyncio.wait_for(reader.read(), 10)
    except (OSError, asyncio.TimeoutError):
        return None
    finally:
        if writer:
            writer.close()
    head, _, body = response.partition(b"\r\n\r\n")
    return body if head.split(b" ")[1:2] == [b"200"] else None


async def running_containers():
    body = await engine_get("/containers/json")
    try:
        return None if body is None else len(json.loads(body))
    except ValueError:
        return None


async def colima(*args):
    process = await asyncio.create_subprocess_exec(
        COLIMA, *args, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT
    )
    try:
        out, _ = await asyncio.wait_for(process.communicate(), START_TIMEOUT)
    except asyncio.TimeoutError:
        process.kill()
        return 124, f"colima {args[0]} did not end within {START_TIMEOUT:.0f}s"
    return process.returncode, out.decode(errors="replace").strip()


def peer_command(writer):
    """Who woke the VM, for the log: macOS LOCAL_PEERPID."""
    try:
        sock = writer.get_extra_info("socket")
        pid = sock.getsockopt(0, 2)
        return subprocess.run(["/bin/ps", "-o", "command=", "-p", str(pid)], capture_output=True, text=True, timeout=5).stdout.strip()[:160]
    except (OSError, AttributeError, subprocess.SubprocessError):
        return ""


def mark_restart():
    try:
        os.makedirs(os.path.dirname(RESTART_MARK), exist_ok=True)
        with open(RESTART_MARK, "a") as handle:
            handle.write(f"{int(time.time())}\n")
    except OSError as exc:
        log(f"no restart marker, the heartbeat will page this restart: {exc}")


class Daemon:
    def __init__(self):
        previous = read_state()
        self.lock = asyncio.Lock()
        self.state = "stopped"
        self.connections = 0
        self.containers = 0
        self.idle_since = time.monotonic()
        self.resume = bool(previous.get("resume"))
        self.resume_pending = bool(previous.get("resume_pending"))  # a start we owe containers that did not work yet
        self.previous_boot = previous.get("boot", "")
        self.boot = boot_id()
        self.fails = int(previous.get("fails", 0))
        self.error = previous.get("error", "")
        self.retry_at = 0.0
        self.start_seconds = previous.get("last_start_seconds")

    def save(self):
        os.makedirs(os.path.dirname(STATE), exist_ok=True)
        value = {
            "pid": os.getpid(),
            "state": "failed" if self.error and self.state == "stopped" else self.state,
            "updated": time.time(),
            "connections": self.connections,
            "containers": self.containers,
            "resume": self.resume,
            "resume_pending": self.resume_pending,
            "boot": self.boot,
            "fails": self.fails,
            "error": self.error,
            "last_start_seconds": self.start_seconds,
        }
        with open(STATE + ".tmp", "w") as handle:
            json.dump(value, handle)
        os.replace(STATE + ".tmp", STATE)

    def set_state(self, state):
        self.state = state
        self.save()

    def mark_up(self):
        self.idle_since = time.monotonic()
        self.fails, self.error, self.retry_at = 0, "", 0.0
        self.resume_pending = False
        self.set_state("up")

    async def wait_engine(self, seconds):
        deadline = time.monotonic() + seconds
        while time.monotonic() < deadline:
            claim()
            if await engine_get("/_ping") is not None:
                return True
            await asyncio.sleep(0.2)
        return False

    async def stop_vm(self, force=False):
        self.set_state("stopping")
        code, out = await colima("stop", "--force") if force else await colima("stop")
        claim()
        keep_context()
        if code != 0:
            log(f"colima stop failed rc={code}: {out[-500:]}")
        if not vm_alive() and os.path.lexists(ENGINE):
            os.unlink(ENGINE)
        self.containers = 0
        self.set_state("up" if vm_alive() else "stopped")

    async def ensure_up(self, who=""):
        """One start whatever the number of callers. Raises RuntimeError with what a client should read."""
        global _starting
        async with self.lock:
            if vm_alive():
                if await self.wait_engine(10):
                    if self.state != "up":
                        self.mark_up()
                    return
                log("the VM runs but its docker socket does not answer: restarting it")
                await self.stop_vm(force=True)
            if time.monotonic() < self.retry_at:
                raise RuntimeError(f"docker VM failed to start {self.fails} times, next attempt in {self.retry_at - time.monotonic():.0f}s: {self.error}")
            log(f"starting the VM{' for: ' + who if who else ''}")
            started = time.monotonic()
            self.set_state("starting")
            if os.path.islink(PUBLIC) and os.readlink(PUBLIC) == FRONT:
                os.unlink(PUBLIC)  # lima refuses to bind its socket over a link: ours steps aside for the start
            _starting = True
            watcher = asyncio.ensure_future(self.claim_fast())
            try:
                code, out = await colima("start")
                if code == 0 and not await self.wait_engine(60):
                    code, out = 1, "the engine socket did not answer after colima start"
            finally:
                _starting = False
                watcher.cancel()
                claim()
            if code != 0:
                self.fails += 1
                self.error = out.splitlines()[-1][-300:] if out else f"rc={code}"
                if self.fails >= FAST_FAILS:
                    self.retry_at = time.monotonic() + COOLDOWN
                log(f"START FAILED rc={code} (failure {self.fails}): {out[-800:]}")
                await self.stop_vm(force=True)
                self.save()
                raise RuntimeError(f"docker VM failed to start: {self.error}")
            self.start_seconds = round(time.monotonic() - started, 1)
            log(f"VM up after {self.start_seconds}s")
            self.mark_up()

    async def claim_fast(self):
        # lima binds its socket late in the start: a client that reaches it before dockerd does fails
        while True:
            claim()
            await asyncio.sleep(0.02)

    async def serve(self, reader, writer):
        self.connections += 1
        upstream_writer = None
        try:
            upstream = None
            if self.state == "up" and vm_alive():
                try:
                    upstream = await asyncio.open_unix_connection(ENGINE)
                except OSError:
                    pass
            if upstream is None:
                who = "" if self.state in ("up", "starting") else peer_command(writer)
                try:
                    await self.ensure_up(who)
                    upstream = await asyncio.open_unix_connection(ENGINE)
                except (RuntimeError, OSError) as exc:
                    body = json.dumps({"message": str(exc)}).encode()
                    writer.write(b"HTTP/1.1 500 Internal Server Error\r\nContent-Type: application/json\r\n"
                                 b"Connection: close\r\nContent-Length: %d\r\n\r\n" % len(body) + body)
                    await writer.drain()
                    return
            upstream_reader, upstream_writer = upstream
            sending = asyncio.ensure_future(pipe(reader, upstream_writer))
            # the engine ends the exchange: a client's half close (`docker run -i`) must not cut the answer
            await pipe(upstream_reader, writer)
            sending.cancel()
        finally:
            self.connections -= 1
            self.idle_since = time.monotonic()
            for stream in (writer, upstream_writer):
                if stream:
                    stream.close()

    async def poll(self):
        """One look at the VM: adopt a start by hand, notice a crash or a dead socket, stop it when idle."""
        if self.lock.locked():
            return
        alive = vm_alive()
        if not alive:
            if self.state == "up":
                crashed = os.path.exists(HA_PID)
                log("the VM " + ("died" if crashed else "was stopped"))
                self.set_state("stopped")
                self.resume_pending = crashed and self.resume
            # containers ran and nobody may connect for them: retried until it works (ensure_up backs off)
            if self.resume_pending and time.monotonic() >= self.retry_at:
                await self.ensure_up("containers that ran before a reboot or crash")
            return
        if self.state != "up":
            if await engine_get("/_ping") is not None:
                self.mark_up()
            return
        count = await running_containers()
        if count is None:
            await self.ensure_up("a dead docker socket")
            return
        self.containers, self.resume = count, count > 0
        if count or self.connections:
            self.idle_since = time.monotonic()
        elif time.monotonic() - self.idle_since >= IDLE:
            async with self.lock:
                # the client count last: one that connects during the question is already proxied, not held by the lock
                if await running_containers() == 0 and not self.connections:
                    log(f"no container and no client for {IDLE:.0f}s: stopping the VM")
                    await self.stop_vm()

    async def run(self):
        os.makedirs(os.path.dirname(PUBLIC), exist_ok=True)
        if os.path.lexists(FRONT):
            os.unlink(FRONT)
        server = await asyncio.start_unix_server(self.serve, FRONT)
        os.chmod(FRONT, 0o600)
        claim()
        keep_context()
        if vm_alive():
            if await self.wait_engine(10):
                self.mark_up()
        elif self.resume and (self.boot != self.previous_boot or os.path.exists(HA_PID)):
            self.resume_pending = True
        self.save()
        own = os.stat(__file__).st_mtime
        saved = time.monotonic()
        polled = saved - POLL  # look at once: a start owed to containers must not wait
        async with server:
            while True:
                await asyncio.sleep(TICK)
                claim()
                if not self.lock.locked():
                    keep_context()  # a stop by hand removes it too
                now = time.monotonic()
                if now - polled >= POLL:
                    polled = now
                    asyncio.ensure_future(self.poll_logged())
                if now - saved >= min(POLL, 30):
                    saved = now
                    self.save()
                # a deploy changed this file: take it over when nothing is connected (launchd starts it again)
                if os.stat(__file__).st_mtime != own and not self.connections and not self.lock.locked():
                    log("this file changed: exiting for launchd to start the new one")
                    mark_restart()
                    return

    async def poll_logged(self):
        try:
            await self.poll()
        except RuntimeError as exc:
            log(str(exc))


async def pipe(reader, writer):
    try:
        while True:
            chunk = await reader.read(65536)
            if not chunk:
                break
            writer.write(chunk)
            await writer.drain()
        if writer.can_write_eof():
            writer.write_eof()
    except OSError:
        writer.close()


def check():
    value = read_state()
    age = time.time() - value.get("updated", 0)
    if age > STALE_SECONDS:
        return f"docker-ondemand has not written its state for {age:.0f}s (launchctl print gui/$UID/com.jkrumm.docker-ondemand)", 1
    if value.get("error"):
        return f"docker VM failed to start ({value.get('fails')} times): {value['error']} (~/Library/Logs/docker-ondemand.log)", 1
    if value.get("state") == "starting":
        return "docker VM starting: the public link is away for the start", 0
    if not (os.path.islink(PUBLIC) and os.readlink(PUBLIC) == FRONT):
        return f"{PUBLIC} is not the link to the activator: no client can start the VM", 1
    # never connect: any connection to the listener starts the VM
    if not os.path.exists(FRONT):
        return f"{FRONT} is missing: the activator does not listen", 1
    return f"docker VM {value.get('state')}, {value.get('containers', 0)} container(s), last start {value.get('last_start_seconds')}s", 0


def main():
    command = sys.argv[1] if len(sys.argv) > 1 else "run"
    if command == "check":
        line, code = check()
        print(line)
        return code
    if command != "run":
        print(__doc__, file=sys.stderr)
        return 2

    async def start():
        await Daemon().run()

    asyncio.run(start())
    return 0


if __name__ == "__main__":
    sys.exit(main())
