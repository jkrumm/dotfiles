#!/usr/bin/env python3
"""check-select.py and its use by check-run.sh, against a temp repo with fake suites."""

import json
import os
import shutil
import subprocess
import tempfile
import time
import unittest

SCRIPTS = os.path.dirname(os.path.realpath(__file__))
MAKEFILE = """
check-suites:
	@echo a-test glob-test exists-test
a-test:
	@/bin/bash scripts/a.sh
glob-test:
	@for f in conf/*.conf; do grep -q ok $$f || exit 1; done
exists-test:
	@test -f data/marker
"""


class CheckSelect(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, self.tmp)
        self.repo = os.path.join(self.tmp, "repo")
        self.store = os.path.join(self.tmp, "store")
        self.env = {k: v for k, v in os.environ.items() if not k.startswith(("MAKE", "MFLAGS", "CHECK_", "GIT_", "CI"))}
        self.env["HOME"] = self.tmp
        self.write("Makefile", MAKEFILE)
        self.write("scripts/a.sh", "exit 0\n")
        self.write("conf/one.conf", "ok\n")
        self.write("data/marker", "x\n")
        self.write("data/listed", "x\n")
        for name in ("check-run.sh", "check-select.py"):
            shutil.copy(os.path.join(SCRIPTS, name), os.path.join(self.repo, "scripts", name))
        self.sh("git", "init", "-q")
        self.commit()
        self.record()

    def write(self, path, text):
        full = os.path.join(self.repo, path)
        os.makedirs(os.path.dirname(full), exist_ok=True)
        with open(full, "w") as handle:
            handle.write(text)

    def sh(self, *args, **env):
        return subprocess.run(args, cwd=self.repo, env={**self.env, **env}, capture_output=True, text=True)

    def commit(self):
        self.sh("git", "add", "-A")
        self.sh("git", "-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "-qm", "c")

    def record(self, *suites):
        return self.sh("python3", "scripts/check-select.py", "record", "--root", self.repo, "--store", self.store,
                       "--clone", os.path.join(self.tmp, "clone"), *suites)

    def picked(self, *extra):
        out = self.sh("python3", "scripts/check-select.py", "select", "--root", self.repo, "--store", self.store,
                      *extra, "a-test", "glob-test", "exists-test").stdout
        return [line.split()[1] for line in out.splitlines() if line.startswith("run ")]

    def test_unchanged_is_skipped(self):
        self.assertEqual(self.picked(), [])

    def test_a_changed_input_selects_its_suite_and_it_is_red(self):
        self.write("scripts/a.sh", "exit 1\n")
        self.assertEqual(self.picked(), ["a-test"])
        self.assertNotEqual(self.sh("make", "a-test").returncode, 0)

    def test_a_new_file_in_a_globbed_directory_selects_its_suite(self):
        self.write("conf/two.conf", "bad\n")
        self.assertEqual(self.picked(), ["glob-test"])

    def test_a_removed_file_that_is_only_tested_for_existence(self):
        os.unlink(os.path.join(self.repo, "data/marker"))
        self.write("data/other", "x\n")
        # data/ holds nothing the suite reads: the nightly run is what finds this one.
        self.assertEqual(self.picked(), [])
        out = self.commit() or self.record()
        self.assertIn("exists-test: selection fault", out.stdout)

    def test_the_runner_all_force_and_age(self):
        self.assertEqual(self.picked("--all"), ["a-test", "glob-test", "exists-test"])
        self.assertEqual(self.picked("--force", "glob-test"), ["glob-test"])
        path = os.path.join(self.store, "a-test.json")
        with open(path) as handle:
            record = json.load(handle)
        record["at"] = int(time.time()) - 15 * 86400
        with open(path, "w") as handle:
            json.dump(record, handle)
        self.assertEqual(self.picked(), ["a-test"])
        os.unlink(path)
        self.assertEqual(self.picked(), ["a-test"])
        self.write("Makefile", MAKEFILE + "# changed\n")
        self.assertEqual(self.picked(), ["a-test", "glob-test", "exists-test"])

    def test_a_red_suite_keeps_its_record_and_runs_until_green(self):
        # Red in the record run only, at content that was green: the load-induced red of a nightly run.
        self.write("Makefile", MAKEFILE.replace("@/bin/bash scripts/a.sh", "@test ! -e $(HOME)/broken && /bin/bash scripts/a.sh"))
        self.commit()
        self.record()
        broken = os.path.join(self.tmp, "broken")
        path = os.path.join(self.store, "a-test.json")
        with open(path) as handle:
            before = handle.read()
        open(broken, "w").close()
        out = self.record("a-test")
        self.assertEqual(out.returncode, 1)
        with open(path) as handle:
            self.assertEqual(handle.read(), before)
        os.unlink(broken)
        self.assertEqual(self.picked(), ["a-test"])
        self.sh("/bin/bash", "scripts/check-run.sh", "make", "a-test", "", CHECK_STORE=self.store)
        self.assertEqual(self.picked(), [])

    def test_a_red_record_run_keeps_an_input_the_suite_began_to_read(self):
        # The suite began to read data/new after its record was made, and its record run is red. A check then stamps it
        # green, and an edit to data/new alone must select the suite.
        self.write("data/new", "one\n")
        self.write("scripts/a.sh", "cat data/new > /dev/null || exit 1\ntest ! -e \"$HOME/broken\"\n")
        self.commit()
        broken = os.path.join(self.tmp, "broken")
        open(broken, "w").close()
        self.assertEqual(self.record("a-test").returncode, 1)
        os.unlink(broken)
        self.sh("/bin/bash", "scripts/check-run.sh", "make", "a-test", "", CHECK_STORE=self.store)
        self.assertEqual(self.picked(), [])
        self.write("data/new", "two\n")
        self.assertEqual(self.picked(), ["a-test"])

    def test_a_red_suite_with_a_record_is_no_selection_fault(self):
        self.write("scripts/a.sh", "exit 1\n")
        self.commit()
        out = self.record("a-test")
        self.assertEqual(out.returncode, 1)
        self.assertTrue(os.path.exists(os.path.join(self.store, "a-test.json")))
        self.assertNotIn("selection fault (", out.stdout)

    def test_a_red_suite_with_no_record_runs(self):
        os.unlink(os.path.join(self.store, "a-test.json"))
        self.write("scripts/a.sh", "exit 1\n")
        self.commit()
        out = self.record()
        self.assertEqual(out.returncode, 1)
        self.assertFalse(os.path.exists(os.path.join(self.store, "a-test.json")))
        self.assertNotIn("selection fault (", out.stdout)
        self.assertIn("a-test", self.picked())

    def test_a_red_run_takes_the_green_stamp_away(self):
        # The suite depends on something no record holds: red at content that was green.
        self.write("Makefile", MAKEFILE.replace("@/bin/bash scripts/a.sh", "@test ! -e $(HOME)/broken && /bin/bash scripts/a.sh"))
        self.commit()
        self.record()

        def check(suites, slow, **env):
            return self.sh("/bin/bash", "scripts/check-run.sh", "make", suites, slow, CHECK_STORE=self.store, **env)

        broken = os.path.join(self.tmp, "broken")
        for lanes in (("a-test", ""), ("", "a-test")):
            if os.path.exists(broken):
                os.unlink(broken)
            self.record("a-test")
            self.assertEqual(self.picked(), [])
            open(broken, "w").close()
            self.assertEqual(check(*lanes, CHECK_ALL="1").returncode, 1)
            self.assertIn("a-test", self.picked())

    def test_check_run_skips_stamps_and_runs_everything_with_all(self):
        def check(**env):
            return self.sh("/bin/bash", "scripts/check-run.sh", "make", "a-test glob-test", "exists-test", CHECK_STORE=self.store, **env).stdout

        self.assertIn("skipped 3 of 3", check())
        self.write("scripts/a.sh", "exit 0 # edited\n")
        first = check()
        self.assertIn("skipped 2 of 3", first)
        self.assertIn("== a-test", first)
        self.assertIn("skipped 3 of 3", check())
        self.assertNotIn("skipped", check(CHECK_ALL="1"))
        self.assertNotIn("skipped", check(CI="true"))
        self.assertIn("skipped 2 of 3", check(CHECK_ALWAYS="a-test"))


if __name__ == "__main__":
    unittest.main()
