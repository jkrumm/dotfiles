#!/usr/bin/env python3
"""The activator (colima/docker-ondemand.py) against a fake colima whose "VM" is a small HTTP server on the socket."""

import hashlib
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
  sleep 0.3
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


class OnDemand(unittest.TestCase):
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
                        DOCKER_ONDEMAND_DOCKER=self.path("docker"),
                        DOCKER_ONDEMAND_IDLE_SECONDS="3", DOCKER_ONDEMAND_READ_IDLE_SECONDS="1",
                        DOCKER_ONDEMAND_TICK_SECONDS="0.05",
                        DOCKER_ONDEMAND_POLL_SECONDS="0.2")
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

    def wait(self, predicate, seconds=10):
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

    def test_two_callers_start_one_vm_and_a_half_close_keeps_the_answer(self):
        answers = []
        threads = [threading.Thread(target=lambda: answers.append(self.request("/echo", b"hello"))) for _ in range(2)]
        for thread in threads:
            thread.start()
        for thread in threads:
            thread.join(20)
        self.assertEqual([a.split(b"\r\n\r\n")[1] for a in answers], [b"hello", b"hello"])
        self.assertEqual(self.calls().count("start"), 1)
        self.assertTrue(os.path.islink(self.path(".colima/default/docker.sock")))

    def test_idle_vm_stops_and_the_next_call_starts_it(self):
        self.request()
        self.wait(lambda: self.state() == "stopped", seconds=30)
        self.assertIn("stop", self.calls())
        self.assertEqual(self.check().returncode, 0, self.check().stdout)
        self.assertEqual(self.calls().count("start"), 1, "check must not wake the VM")
        self.assertIn(b"OK", self.request())
        self.assertEqual(self.calls().count("start"), 2)

    def test_the_docker_context_survives_every_stop(self):
        context = self.path(".docker/contexts/meta/" + hashlib.sha256(b"colima").hexdigest() + "/meta.json")
        self.wait(lambda: os.path.exists(context))
        self.request()
        self.wait(lambda: self.state() == "stopped" and os.path.exists(context), seconds=30)
        front = "unix://" + self.path(".colima/docker-front.sock")
        host = lambda: json.loads(self.read(context))["Endpoints"]["docker"]["Host"]
        self.assertEqual(host(), front)
        self.write(context, '{"Endpoints":{"docker":{"Host":"unix:///elsewhere"}}}')  # a `colima start` by hand
        self.wait(lambda: host() == front)
        config = self.path(".docker/config.json")
        self.wait(lambda: os.path.exists(config))
        shutil.rmtree(self.path(".docker"))  # a stop by hand
        self.wait(lambda: os.path.exists(context) and os.path.exists(config))
        self.assertEqual(json.loads(self.read(config))["currentContext"], "colima")

    def test_a_restart_for_a_new_file_is_marked_deliberate(self):
        copy = self.path("activator.py")
        shutil.copy(DAEMON, copy)
        self.stop_daemon()
        self.daemon = subprocess.Popen([sys.executable, copy, "run"], env=self.env, stdout=subprocess.DEVNULL)
        state = self.path(".local/state/docker-ondemand/state.json")
        self.wait(lambda: json.loads(self.read(state))["pid"] == self.daemon.pid)
        os.utime(copy, (1, 1))  # a deploy
        self.assertEqual(self.daemon.wait(10), 0)
        mark = self.read(".local/state/devhost/deliberate-restart/com.jkrumm.docker-ondemand")
        self.assertAlmostEqual(int(mark.split()[0]), time.time(), delta=60)

    def test_running_container_keeps_the_vm_up(self):
        self.write("containers", "1")
        self.request()
        time.sleep(3)
        self.assertEqual(self.state(), "up")
        self.assertNotIn("stop", self.calls())

    def test_failed_start_answers_the_client_and_fails_the_check(self):
        self.write("broken", "")
        self.assertIn(b"disk image is dirty", self.request())
        result = self.check()
        self.assertEqual(result.returncode, 1)
        self.assertIn("failed to start", result.stdout)
        os.unlink(self.path("broken"))
        self.assertIn(b"OK", self.request())
        self.assertEqual(self.check().returncode, 0)

    def test_containers_from_before_a_reboot_start_the_vm(self):
        self.write("containers", "1")
        self.request()
        self.wait(lambda: json.loads(self.read(".local/state/docker-ondemand/state.json"))["resume"])
        self.stop_daemon()
        # a power cut: the VM is gone, its pid file is left
        os.kill(int(self.read(".colima/_lima/colima/ha.pid")), signal.SIGKILL)
        self.write(".colima/_lima/colima/ha.pid", "999999")
        self.write("broken", "")  # the first start after the reboot fails: retried with no client asking
        self.start_daemon()
        self.wait(lambda: self.calls().count("start") >= 2)
        os.unlink(self.path("broken"))
        self.wait(lambda: self.state() == "up")

    def test_a_restarted_daemon_adopts_the_running_vm(self):
        self.request()
        self.stop_daemon()
        self.start_daemon()
        self.wait(lambda: self.state() == "up")
        self.assertIn(b"OK", self.request())
        self.assertEqual(self.calls().count("start"), 1)


    def test_a_stopped_vm_answers_docker_ps_and_starts_nothing(self):
        self.request()
        self.wait(lambda: self.state() == "stopped", seconds=30)
        starts = self.calls().count("start")
        answer = self.raw(b"HEAD /_ping HTTP/1.1\r\nHost: docker\r\n\r\n"
                          b"GET /v1.43/containers/json HTTP/1.1\r\nHost: docker\r\n\r\n")
        self.assertIn(b"Api-Version: 1.43", answer)
        self.assertTrue(answer.endswith(b"\r\n\r\n[]"), answer)
        self.assertEqual(self.calls().count("start"), starts)
        self.assertEqual(self.state(), "stopped")

    def test_a_listing_then_a_start_on_one_connection_gets_the_vm(self):
        self.request()
        self.wait(lambda: self.state() == "stopped", seconds=30)
        starts = self.calls().count("start")
        answer = self.raw(b"GET /containers/json HTTP/1.1\r\nHost: docker\r\n\r\n"
                          b"POST /v1.43/containers/create HTTP/1.1\r\nHost: docker\r\nContent-Length: 0\r\n\r\n")
        self.assertIn(b"[]", answer)
        self.assertIn(b"OK", answer)
        self.assertEqual(self.calls().count("start"), starts + 1)

    def test_a_listing_with_all_a_create_and_info_start_the_vm(self):
        self.request()
        self.wait(lambda: self.state() == "stopped", seconds=30)
        for method, path in (("GET", "/containers/json?all=1"), ("POST", "/v1.43/containers/create"), ("GET", "/info")):
            starts = self.calls().count("start")
            self.request(path, method=method)
            self.assertEqual(self.calls().count("start"), starts + 1, path)
            self.wait(lambda: self.state() == "stopped", seconds=30)

    def test_reads_alone_do_not_keep_an_idle_vm_up(self):
        self.request("/v1.43/containers/create", method="POST")  # a docker run
        started = time.time()
        while self.state() == "up":
            self.request("/containers/json")
            time.sleep(0.3)
            self.assertLess(time.time() - started, 30, "reads kept the VM up")  # IDLE is 3 s; a stop slowed by load is not a read
        self.wait(lambda: self.state() == "stopped", seconds=30)  # "stopping" is set before colima removes the socket
        self.assertIn("stop", self.calls())
        self.request("/v1.43/containers/create", method="POST")  # the next run restarts the full idle time
        restarted = time.time()
        while time.time() - restarted < 1.5:
            self.request("/containers/json")
            time.sleep(0.3)
        self.assertEqual(self.state(), "up")

    def test_a_vm_started_by_a_read_stops_after_the_read_idle_time(self):
        self.request()
        started = time.time()
        self.wait(lambda: self.state() == "stopped", seconds=30)
        # READ_IDLE is 1 s; the full IDLE of 3 s would be past this bound
        self.assertLess(time.time() - started, 2, "the read's VM kept the full idle time")


if __name__ == "__main__":
    unittest.main()
