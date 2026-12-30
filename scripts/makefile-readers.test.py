#!/usr/bin/env python3
"""Every suite that reads this repo's Makefile as data is in WHOLE_MAKEFILE of check-select.py.

Make's own read of the Makefile leaves the same access time as a suite's, so no record can tell the two apart: a test
file that names a Makefile has to be classified here, by hand, as a reader or as one that uses a scratch file.
"""

import importlib.util
import os
import re
import subprocess
import unittest

ROOT = os.path.dirname(os.path.dirname(os.path.realpath(__file__)))
# Test file -> the suite that runs it.
READERS = {
    "scripts/deploy-guard.test.sh": "deploy-guard-test",
    "scripts/factory-hooks.test.sh": "rd-test",
    "scripts/fresh-mini.test.sh": "fresh-mini-test",
    "scripts/macbook-sync.test.sh": "macbook-sync-test",
    "scripts/makefile-readers.test.py": "makefile-readers-test",
    "scripts/agent-shell.test.sh": "agent-shell-test",
    "scripts/lead-bundle.test.sh": "lead-bundle-test",
}
# They write their own Makefile, or only quote the name.
SCRATCH = {
    "config/opencode/plugins/claude-guards.test.ts",
    "hooks/docker-makefile.test.ts",
    "hooks/protect-branches.test.ts",
    "hooks/test-slot.test.ts",
    "scripts/check-run.test.sh",
    "scripts/check-select.test.py",
    "scripts/drift-check.test.sh",
    "scripts/hc-resume.test.ts",
    "scripts/mini-registry.test.ts",
    "scripts/paper-link.test.sh",
}
# The file by name, make as an element of an argument list, make through $MAKE, or a make run in a directory or on a
# file held in a variable.
_VARIABLE = r"""["']?\$(?!\{?HOME)"""
NAMES_IT = re.compile("|".join((
    r"\bMakefile\b",
    r"""(?:[\[(,]|^)\s*["']make["']\s*[,\])]""",
    r"\$(?:MAKE\b|\{MAKE\})",
    rf"(?<![\w.-])make\b[^;|&#]*\s(?:-\w*[Cf]\s*|--(?:directory|file|makefile)[=\s]\s*){_VARIABLE}",
    rf"\bcd\s+{_VARIABLE}[^#]*?(?<![\w.-])make\s",
)))
COMMENT = re.compile(r"\s*(?:#|//|\*|/\*)")


def text_of(path):
    with open(os.path.join(ROOT, path), encoding="utf-8", errors="replace") as handle:
        return handle.read()


def test_files():
    out = subprocess.run(["git", "-C", ROOT, "ls-files", "-z", "--cached", "--others", "--exclude-standard"],
                         check=True, capture_output=True, text=True).stdout
    return sorted({p for p in out.split("\0") if re.search(r"\.test\.\w+$", p) and os.path.isfile(os.path.join(ROOT, p))})


class MakefileReaders(unittest.TestCase):
    def test_every_test_file_that_names_a_makefile_is_classified(self):
        found = {path for path in test_files()
                 if any(NAMES_IT.search(line) and not COMMENT.match(line) for line in text_of(path).splitlines())}
        self.assertEqual(sorted(found - set(READERS) - SCRATCH), [],
                         "reads the repo's Makefile? Add it to READERS here and its suite to WHOLE_MAKEFILE in "
                         "check-select.py; else to SCRATCH")
        self.assertEqual(sorted((set(READERS) | SCRATCH) - found), [], "no longer names a Makefile: drop the entry")

    def test_each_spelling_of_a_make_run_names_it(self):
        for line in ('subprocess.run(["make", "-C", root])', "  'make',", 'make --directory "$ROOT" check',
                     'make --directory=$ROOT check', 'make --file "${ROOT}/x.mk" check', '"$MAKE" -s check',
                     '${MAKE} check', 'cd "$ROOT" && make check', '(cd $ROOT; make -s check)'):
            with self.subTest(line):
                self.assertRegex(line, NAMES_IT)
        for line in ('make --directory "$HOME/x" check', 'cd "$HOME/x" && make check', 'echo "run make check"'):
            with self.subTest(line):
                self.assertNotRegex(line, NAMES_IT)

    def test_the_whole_file_list_is_the_readers_suites(self):
        spec = importlib.util.spec_from_file_location("check_select", os.path.join(ROOT, "scripts/check-select.py"))
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        self.assertEqual(module.WHOLE_MAKEFILE, set(READERS.values()))
        makefile = text_of("Makefile")
        for path, suite in READERS.items():
            recipe = re.search(rf"^{re.escape(suite)}:.*\n(?:\t.*\n)+", makefile, re.M)
            self.assertIsNotNone(recipe, suite)
            self.assertIn(path, recipe[0], f"{suite} runs {path}")


if __name__ == "__main__":
    unittest.main()
