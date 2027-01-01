#!/usr/bin/env python3
"""The daemon (colima/docker-ondemand.py) against a fake colima whose "VM" is a small HTTP server on the socket."""

import asyncio
import fcntl
import hashlib
import importlib.util
import json
import os
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import threading
import time
import unittest
import unittest.mock

HERE = os.path.dirname(os.path.abspath(__file__))
DAEMON = os.path.join(HERE, "docker-ondemand.py")

ENGINE = r'''
import json, os, socketserver, sys
sock = sys.argv[1]
class Handler(socketserver.StreamRequestHandler):
    def handle(self):
        line = self.rfile.readline().decode()
        while self.rfile.readline() not in (b"\r\n", b""):
            pass
        path = line.split(" ")[1]
        if path == "/echo":
            body = self.rfile.read()  # until the client's half close
        elif path == "/containers/json":
            count = os.path.join(os.environ["HOME"], "containers")
            n = int(open(count).read()) if os.path.exists(count) else 0
            body = json.dumps([{}] * n).encode()
        elif path == "/version":
            body = b'{"ApiVersion":"1.43"}'
        else:
            body = b"OK"
        self.wfile.write(b"HTTP/1.0 200 OK\r\nApi-Version: 1.43\r\n\r\n" + body)
if os.path.islink(sock):
    sys.exit("refusing to remove `" + sock + "`: not a socket")  # lima refuses a link where its socket goes
if os.path.lexists(sock):
    os.unlink(sock)
class Server(socketserver.ThreadingMixIn, socketserver.UnixStreamServer):
    daemon_threads = True
Server(sock, Handler).serve_forever()
'''

COLIMA = r'''#!/bin/bash
echo "$1" >>"$HOME/calls"
pid="$HOME/.colima/_lima/colima/ha.pid"
if [ "$1" = start ]; then
  [ -f "$HOME/broken" ] && { echo "disk image is dirty"; exit 1; }
  sleep 0.5
  "$PYTHON" "$HOME/engine.py" "$HOME/.colima/default/docker.sock" >/dev/null 2>&1 &
  echo $! >"$pid"
  # like colima, return only once the socket answers to its name (the daemon renames it to engine.sock at once)
  until [ -S "$HOME/.colima/default/docker.sock" ] || [ -S "$HOME/.colima/default/engine.sock" ]; do
    kill -0 $! 2>/dev/null || exit 1
    sleep 0.05
  done
else
  [ -f "$pid" ] && kill "$(cat "$pid")" 2>/dev/null
  rm -f "$pid" "$HOME/.colima/default/docker.sock"
  rm -rf "$HOME/.docker/contexts"  # colima stop removes its docker context
  rm -f "$HOME/.docker/config.json"  # and falls back to `default`
fi
exit 0
'''

DOCKER = r'''#!/bin/bash
# `docker context create|update|use colima ...`: the files the CLI reads
if [ "$2" = use ]; then mkdir -p "$HOME/.docker" && echo '{"currentContext":"colima"}' >"$HOME/.docker/config.json"; exit; fi
dir="$HOME/.docker/contexts/meta/$(printf colima | shasum -a 256 | cut -d' ' -f1)"
mkdir -p "$dir" && printf '{"Endpoints":{"docker":{"Host":"%s"}}}' "${!##host=}" >"$dir/meta.json"
'''


class Door(unittest.TestCase):
    def setUp(self):
        self.home = tempfile.mkdtemp(prefix="od", dir="/tmp")  # a unix socket path is at most 104 bytes
        for sub in (".colima/default", ".colima/_lima/colima"):
            os.makedirs(os.path.join(self.home, sub))
        self.write("engine.py", ENGINE)
        self.write("colima", COLIMA)
        os.chmod(self.path("colima"), 0o755)
        self.write("docker", DOCKER)
        os.chmod(self.path("docker"), 0o755)
        self.env = dict(os.environ, HOME=self.home, PYTHON=sys.executable, DOCKER_ONDEMAND_COLIMA=self.path("colima"),
                        DOCKER_ONDEMAND_DOCKER=self.path("docker"), DOCKER_ONDEMAND_TICK_SECONDS="0.05")
        self.env.pop("DOCKER_CONFIG", None)
        self.daemon = None
        self.start_daemon()

    def tearDown(self):
        self.stop_daemon()
        pid = self.path(".colima/_lima/colima/ha.pid")
        if os.path.exists(pid):
            try:
                os.kill(int(self.read(pid)), signal.SIGKILL)
            except (OSError, ValueError):
                pass
        shutil.rmtree(self.home, ignore_errors=True)

    def path(self, name):
        return os.path.join(self.home, name)

    def write(self, name, text):
        with open(self.path(name), "w") as handle:
            handle.write(text)

    def read(self, name):
        with open(self.path(name)) as handle:
            return handle.read()

    def settled(self, name):  # the fake docker writes these in place: ready once they parse, not once they exist
        try:
            return json.loads(self.read(name))
        except (OSError, ValueError):
            return None

    def calls(self):
        return self.read("calls").split() if os.path.exists(self.path("calls")) else []

    def start_daemon(self):
        self.daemon = subprocess.Popen([sys.executable, DAEMON, "run"], env=self.env, stdout=subprocess.DEVNULL)
        state = self.path(".local/state/docker-ondemand/state.json")
        # it listens before it writes its first state
        self.wait(lambda: os.path.exists(state) and json.loads(self.read(state))["pid"] == self.daemon.pid)

    def stop_daemon(self):
        if self.daemon:
            self.daemon.kill()
            self.daemon.wait()

    def wait(self, predicate, seconds=60):  # a hang still fails; a loaded host runs the fake VM slowly
        deadline = time.time() + seconds
        while not predicate():
            self.assertLess(time.time(), deadline, "timed out")
            time.sleep(0.05)

    def request(self, path="/info", body=b"", method="GET"):
        return self.raw(f"{method} {path} HTTP/1.0\r\n\r\n".encode() + body)

    def raw(self, payload):
        with socket.socket(socket.AF_UNIX) as client:
            client.settimeout(15)
            client.connect(self.path(".colima/default/docker.sock"))
            client.sendall(payload)
            client.shutdown(socket.SHUT_WR)
            answer = b""
            while True:
                chunk = client.recv(65536)
                if not chunk:
                    return answer
                answer += chunk

    def state(self):
        return json.loads(self.read(".local/state/docker-ondemand/state.json"))["state"]

    def check(self):
        return subprocess.run([sys.executable, DAEMON, "check"], env=self.env, capture_output=True, text=True)

    def start(self):  # no clock here: the daemon bounds its start (START_TIMEOUT, then a 60 s engine wait)
        return subprocess.run([sys.executable, DAEMON, "start"], env=self.env, capture_output=True, text=True)

    def stop_by_hand(self):
        subprocess.run([self.path("colima"), "stop"], env=self.env, check=True)

    def assert_refused(self, answer):
        head, _, body = answer.partition(b"\r\n\r\n")
        self.assertIn(b"500", head.split(b"\r\n")[0], answer)
        self.assertEqual(json.loads(body)["message"],
                         "the mini runs no Docker VM, native Postgres and the VPS are the way, "
                         "`make colima-start` starts it by hand")

    def test_no_request_starts_the_vm(self):
        started = time.time()
        for method, path in (("GET", "/v1.43/containers/json"), ("GET", "/info"), ("GET", "/_ping")):
            self.assert_refused(self.request(path, method=method))
        self.assert_refused(self.request("/v1.43/containers/create", b"x" * 100000, method="POST"))
        head = self.request("/_ping", method="HEAD")
        self.assertIn(b"500", head)
        self.assertTrue(head.endswith(b"\r\n\r\n"), head)
        self.assertLess(time.time() - started, 8)
        self.assertEqual(self.calls(), [])
        result = self.check()
        self.assertEqual((result.returncode, result.stdout.strip()), (0, "docker VM stopped"))

    def test_a_start_by_hand_is_proxied_and_a_half_close_keeps_the_answer(self):
        result = self.start()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.request("/echo", b"hello").split(b"\r\n\r\n")[1], b"hello")
        self.assertTrue(os.path.islink(self.path(".colima/default/docker.sock")))
        self.wait(lambda: self.state() == "up")
        self.assertEqual(self.start().returncode, 0)
        self.assertEqual(self.calls(), ["start"])
        self.assertIn("starting the VM by hand", self.read("Library/Logs/docker-ondemand.log"))

    def test_a_stop_by_hand_refuses_again_and_keeps_the_context(self):
        context = self.path(".docker/contexts/meta/" + hashlib.sha256(b"colima").hexdigest() + "/meta.json")
        config = self.path(".docker/config.json")
        self.assertEqual(self.start().returncode, 0)
        self.wait(lambda: self.state() == "up" and self.settled(config))
        self.stop_by_hand()
        self.wait(lambda: self.state() == "stopped" and self.settled(context) and self.settled(config))
        self.assertEqual(json.loads(self.read(context))["Endpoints"]["docker"]["Host"],
                         "unix://" + self.path(".colima/docker-front.sock"))
        self.assertEqual(json.loads(self.read(config))["currentContext"], "colima")
        self.assert_refused(self.request())
        self.assertEqual(self.calls(), ["start", "stop"])

    def test_a_failed_start_reports_and_leaves_the_link(self):
        self.write("broken", "")
        result = self.start()
        self.assertEqual(result.returncode, 1)
        self.assertIn("disk image is dirty", result.stdout)
        self.wait(lambda: os.path.islink(self.path(".colima/default/docker.sock")))
        self.assert_refused(self.request())
        self.assertEqual(self.check().returncode, 0)

    def test_a_restarted_daemon_proxies_the_running_vm(self):
        self.assertEqual(self.start().returncode, 0)
        self.stop_daemon()
        self.start_daemon()
        self.assertIn(b"OK", self.request("/info"))

    def test_a_restart_for_a_new_file_is_marked_deliberate(self):
        copy = self.path("activator.py")
        shutil.copy(DAEMON, copy)
        self.stop_daemon()
        self.daemon = subprocess.Popen([sys.executable, copy, "run"], env=self.env, stdout=subprocess.DEVNULL)
        state = self.path(".local/state/docker-ondemand/state.json")
        self.wait(lambda: json.loads(self.read(state))["pid"] == self.daemon.pid)
        os.utime(copy, (1, 1))  # a deploy
        self.assertEqual(self.daemon.wait(60), 0)  # a hang guard: a loaded host ticks slowly
        mark = self.read(".local/state/devhost/deliberate-restart/com.jkrumm.docker-ondemand")
        self.assertAlmostEqual(int(mark.split()[0]), time.time(), delta=60)


class Claim(unittest.TestCase):
    def test_a_deploy_during_startup_still_restarts(self):
        home = tempfile.mkdtemp(prefix="od", dir="/tmp")
        self.addCleanup(shutil.rmtree, home, ignore_errors=True)
        copy = os.path.join(home, "activator.py")
        shutil.copy(DAEMON, copy)
        saved = os.environ["HOME"]
        os.environ["HOME"] = home
        try:
            spec = importlib.util.spec_from_file_location("docker_ondemand_copy", copy)
            module = importlib.util.module_from_spec(spec)
            spec.loader.exec_module(module)
        finally:
            os.environ["HOME"] = saved
        save = module.Daemon.save

        def save_then_the_deploy(daemon):
            save(daemon)
            os.utime(copy, (1, 1))  # lands with the first state

        with unittest.mock.patch.object(module, "keep_context", lambda: None), \
                unittest.mock.patch.object(module.Daemon, "save", save_then_the_deploy):
            asyncio.run(asyncio.wait_for(module.Daemon().run(), 60))
        self.assertTrue(os.path.exists(module.RESTART_MARK))

    def test_a_start_that_removes_the_link_is_not_linked_over(self):
        # a start by hand removes the link between claim()'s lstat and its readlink: nothing may link over the start
        home = tempfile.mkdtemp(prefix="od", dir="/tmp")
        self.addCleanup(shutil.rmtree, home, ignore_errors=True)
        saved = os.environ["HOME"]
        os.environ["HOME"] = home
        try:
            spec = importlib.util.spec_from_file_location("docker_ondemand", DAEMON)
            module = importlib.util.module_from_spec(spec)
            spec.loader.exec_module(module)
        finally:
            os.environ["HOME"] = saved
        os.makedirs(os.path.dirname(module.STARTING))
        os.makedirs(os.path.dirname(module.PUBLIC))
        open(module.STARTING, "w").close()
        os.symlink(module.FRONT, module.PUBLIC)
        real_lstat = os.lstat

        def lstat_then_the_start(path, *args, **kwargs):
            found = real_lstat(path, *args, **kwargs)
            if path == module.PUBLIC:
                os.unlink(path)  # the start's removal lands here
            return found

        with unittest.mock.patch.object(module.os, "lstat", lstat_then_the_start):
            module.claim()
        self.assertFalse(os.path.lexists(module.PUBLIC), "claim() linked over a start by hand")

    def test_nothing_is_linked_while_a_start_holds_the_lock(self):
        home = tempfile.mkdtemp(prefix="od", dir="/tmp")
        self.addCleanup(shutil.rmtree, home, ignore_errors=True)
        saved = os.environ["HOME"]
        os.environ["HOME"] = home
        try:
            spec = importlib.util.spec_from_file_location("docker_ondemand", DAEMON)
            module = importlib.util.module_from_spec(spec)
            spec.loader.exec_module(module)
        finally:
            os.environ["HOME"] = saved
        os.makedirs(os.path.dirname(module.STARTING))
        os.makedirs(os.path.dirname(module.PUBLIC))
        with open(module.STARTING + ".lock", "w") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)  # a start by hand, before its marker and its removal of the link
            module.claim()
        self.assertFalse(os.path.lexists(module.PUBLIC), "claim() linked while a start held the lock")


if __name__ == "__main__":
    unittest.main()
