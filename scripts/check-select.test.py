#!/usr/bin/env python3
"""check-select.py and its use by check-run.sh, against a temp repo with fake suites."""

import importlib.util
import json
import os
import shutil
import subprocess
import tempfile
import time
import unittest

SCRIPTS = os.path.dirname(os.path.realpath(__file__))
spec = importlib.util.spec_from_file_location("check_select", os.path.join(SCRIPTS, "check-select.py"))
check_select = importlib.util.module_from_spec(spec)
spec.loader.exec_module(check_select)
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
SLICED = """
UNUSED := 1
# a comment
CHECK_SERIAL := a-test
CHECK_SERIAL += glob-test
PARSED := $(shell echo 1)
ifeq ($(PARSED),2)
BRANCH := 1
endif
SENT := 1
export SENT
define SENT_LINES
LINES=1
endef
DEEP := ok
FLAGS = $(DEEP)
.PHONY: check check-suites a-test glob-test exists-test called nested before other
check:
	@echo checking $(CHECK_SERIAL)
check-suites:
	@echo a-test glob-test exists-test
a-test: before ## says what it does
	@# in the recipe
	@/bin/bash scripts/a.sh
before:
	@test -n before
glob-test:
	@for f in conf/*.conf; do \\
		grep -q $(FLAGS) $$f || exit 1; done
exists-test:
	@$(MAKE) --no-print-directory called ARG="a b"; test -f data/marker
called:
	@test -n called
	@if true; then $(MAKE) -s nested >/dev/null; fi
nested:
	@test -n nested
other:
	@echo deploying
"""


# Everything each fake suite can read. A record is taken from access times, so another process on the host that reads
# the temp repo while a suite runs (a file scanner does, on a loaded Mac) widens it, and the suite is then selected by a
# file it never opened. Harmless for a real record, not for an assertion about which suites were picked.
READS = {
    "a-test": {"Makefile", "scripts/a.sh", "data/new", ".", "data", "scripts"},
    "glob-test": {"Makefile", "conf/one.conf", ".", "conf"},
    "exists-test": {"Makefile", "."},
}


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
        out = self.record_uncut(*suites)
        self.drop_foreign_reads(os.path.join(self.tmp, "clone"), out.stdout)
        return out

    def record_uncut(self, *suites):
        return self.sh("python3", "scripts/check-select.py", "record", "--root", self.repo, "--store", self.store,
                       "--clone", os.path.join(self.tmp, "clone"), *suites)

    def drop_foreign_reads(self, clone, report):
        """Cut every record down to READS, and stamp what the run found green at the cut record."""
        tree = check_select.Tree(clone)
        for suite, reads in READS.items():
            record = check_select.read_record(self.store, suite)
            if record is None:
                continue
            for key in ("files", "dirs"):
                record[key] = [path for path in record[key] if path in reads]
            check_select.write_json(os.path.join(self.store, suite + ".json"), record)
            if f"{suite} rc=0 " in report:
                stamp = check_select.green_path(self.store, suite, tree.digest(suite, record))
                open(stamp, "w").close()

    def picked(self, *extra):
        out = self.sh("python3", "scripts/check-select.py", "select", "--root", self.repo, "--store", self.store,
                      *extra, "a-test", "glob-test", "exists-test").stdout
        return [line.split()[1] for line in out.splitlines() if line.startswith("run ")]

    def test_unchanged_is_skipped(self):
        self.assertEqual(self.picked(), [])

    def test_a_green_record_run_stamps_every_suite_it_ran(self):
        # The record run's own stamp: record() above writes one too. Nothing is edited, so a widened record is no matter.
        shutil.rmtree(self.store)
        self.assertEqual(self.record_uncut().returncode, 0)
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
        os.unlink(os.path.join(self.repo, "Makefile"))
        self.assertEqual(self.picked(), ["a-test", "glob-test", "exists-test"])

    def selected(self, before, *edits):
        """The suites each edit (old, new) of the Makefile selects, from a green record of `before`."""
        self.write("Makefile", before)
        self.commit()
        self.assertEqual(self.record().returncode, 0)
        self.assertEqual(self.picked(), [])
        out = []
        for old, new in edits:
            self.assertEqual(before.count(old), 1, old)
            self.write("Makefile", before.replace(old, new))
            out.append(self.picked())
        return out

    def test_a_makefile_edit_selects_the_suites_it_can_reach(self):
        every = ["a-test", "glob-test", "exists-test"]
        cases = [
            # unrelated: another recipe, a variable nobody here uses, a comment, a new target, the list of suites
            ("@echo deploying", "@echo shipping", []),
            ("UNUSED := 1", "UNUSED := 2", []),
            ("# a comment", "# another", []),
            ("other:\n", "new:\n\t@true\nother:\n", []),
            ("CHECK_SERIAL := a-test", "CHECK_SERIAL := b-test a-test", []),
            # the suite's own recipe, a # in it, a variable it uses, one that variable uses
            ("@/bin/bash scripts/a.sh", "@/bin/bash -u scripts/a.sh", ["a-test"]),
            ("# in the recipe", "# in a recipe", ["a-test"]),
            ("FLAGS = $(DEEP)", "FLAGS = $(DEEP) ", ["glob-test"]),
            ("DEEP := ok", "DEEP := ok#", ["glob-test"]),
            # a target it calls, one that target calls, a prerequisite
            ("@test -n called", "@test -n Called", ["exists-test"]),
            ("@test -n nested", "@test -n Nested", ["exists-test"]),
            ("@test -n before", "@test -n Before", ["a-test"]),
            # what make does while it parses, and the rules that start the suites
            ("PARSED := $(shell echo 1)", "PARSED := $(shell echo 2)", every),
            ("BRANCH := 1", "BRANCH := 2", every),
            ("SENT := 1", "SENT := 2", every),
            ("LINES=1", "LINES=2", every),
            ("@echo checking", "@echo check", every),
        ]
        picked = self.selected(SLICED, *[(old, new) for old, new, _ in cases])
        for (old, _, want), got in zip(cases, picked):
            self.assertEqual(got, want, old)

    def reached(self, before, old, new):
        """The suites whose part of the Makefile the edit changes, asked of the slicer itself."""
        self.assertEqual(before.count(old), 1, old)
        one, two = (check_select.Slicer(text) for text in (before, before.replace(old, new)))
        return [suite for suite in ("a-test", "glob-test", "exists-test") if one.slice(suite) != two.slice(suite)]

    def test_an_unreadable_construct_selects_every_suite(self):
        self.assertEqual(self.reached(SLICED, "@echo deploying", "@echo shipping"), [])
        for construct in ("$(eval NEW := 1)", "CALLED = $(call UNUSED,1)", "%.out: %.in\n\t@true", "NAMED = $($(UNUSED))",
                          "-include other.mk", "twice::\n\t@true", "export"):
            with self.subTest(construct):
                self.assertEqual(self.reached(SLICED + construct + "\n", "@echo deploying", "@echo shipping"),
                                 ["a-test", "glob-test", "exists-test"])

    def test_a_recipe_the_slicer_cannot_follow_selects_its_suite(self):
        for line in ("$(MAKE) $(DEEP)", "$(MAKE) -C sub all", "$(MAKE) nested; $(MAKE) $(DEEP)", "true '$(MAKE)'", "make $(DEEP)", "grep -q . Makefile",
                     "true $(MAKEFILE_LIST)"):
            with self.subTest(line):
                before = SLICED.replace("# in the recipe", "# in the recipe\n\t@: || " + line)
                self.assertEqual(self.reached(before, "@echo deploying", "@echo shipping"), ["a-test"])

    def test_every_make_call_of_a_recipe_line_is_followed(self):
        base = SLICED + "one:\n\t@test -n one\ntwo:\n\t@test -n two\n"
        for line in ("$(MAKE) one; $(MAKE) two", "$(MAKE) one && $(MAKE) two", "$(MAKE) one && \\\n\t${MAKE} two"):
            with self.subTest(line):
                before = base.replace("# in the recipe", "# in the recipe\n\t@" + line)
                self.assertEqual(self.reached(before, "@test -n two", "@test -n Two"), ["a-test"])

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

    def test_a_skip_of_content_that_was_green_is_no_fault_for_a_later_red_run(self):
        # Skipped while its content was green. The red run is on content edited since, so the skip did not hide it.
        self.assertEqual(self.picked(), [])
        self.write("scripts/a.sh", "exit 1\n")
        self.commit()
        out = self.record("a-test")
        self.assertEqual(out.returncode, 1)
        self.assertNotIn("selection fault (", out.stdout)

    def test_a_skip_of_content_that_is_red_on_the_same_inputs_is_a_fault(self):
        # The suite reads $HOME/broken, which no digest holds: skipped green, then red on the same inputs.
        self.write("Makefile", MAKEFILE.replace("@/bin/bash scripts/a.sh", "@test ! -e $(HOME)/broken && /bin/bash scripts/a.sh"))
        self.commit()
        self.record()
        self.assertEqual(self.picked(), [])
        open(os.path.join(self.tmp, "broken"), "w").close()
        out = self.record("a-test")
        self.assertEqual(out.returncode, 1)
        self.assertIn("a-test: selection fault (skipped 1 times in 24 h", out.stdout)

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
