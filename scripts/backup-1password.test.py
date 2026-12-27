"""Hermetic tests for backup-1password.py: files in the export, prune choice, size / item-count guards."""
import base64
import contextlib
import importlib.util
import io
import json
import subprocess
import tempfile
import unittest
from datetime import date, timedelta
from pathlib import Path
from unittest import mock

SRC = Path(__file__).with_name("backup-1password.py")
spec = importlib.util.spec_from_file_location("backup_1password", SRC)
bp = importlib.util.module_from_spec(spec)
spec.loader.exec_module(bp)


class ItemCountDrop(unittest.TestCase):
    def test_first_run_passes(self):
        self.assertFalse(bp.item_count_dropped(None, 5))
        self.assertFalse(bp.item_count_dropped(0, 5))

    def test_small_drop_and_growth_pass(self):
        self.assertFalse(bp.item_count_dropped(100, 80))
        self.assertFalse(bp.item_count_dropped(100, 130))

    def test_over_twenty_percent_refused(self):
        self.assertTrue(bp.item_count_dropped(100, 79))
        self.assertTrue(bp.item_count_dropped(370, 0))


class UploadSize(unittest.TestCase):
    def test_equal_ok(self):
        self.assertTrue(bp.upload_size_ok(1234, 1234))

    def test_mismatch_or_missing_fails(self):
        self.assertFalse(bp.upload_size_ok(1234, 1000))
        self.assertFalse(bp.upload_size_ok(1234, None))


class CountState(unittest.TestCase):
    def test_roundtrip_and_missing(self):
        with tempfile.TemporaryDirectory() as d:
            bp.STATE_DIR = Path(d) / "s"
            bp.COUNT_FILE = bp.STATE_DIR / "last_item_count"
            self.assertIsNone(bp.read_last_count())
            bp.write_last_count(42)
            self.assertEqual(bp.read_last_count(), 42)
            bp.COUNT_FILE.write_text("junk")
            self.assertIsNone(bp.read_last_count())


DOC_BYTES = b"%PDF\x00\xff\n"
KEY_BYTES = b"-----KEY-----\n\n"
ITEMS = {
    "doc1": {"id": "doc1", "category": "DOCUMENT",
             "files": [{"id": "f1", "name": "scan.pdf", "size": len(DOC_BYTES)}]},
    "log1": {"id": "log1", "category": "LOGIN",
             "files": [{"id": "f2", "name": "key.p8", "size": len(KEY_BYTES),
                        "section": {"id": "s1", "label": "Schlüssel (alt) [ü]"}}]},
}


class FakeHost:
    """Stands in for op, age, ssh, rsync and curl."""

    def __init__(self, fail_read=None, short_read=None, fail_prune=False):
        self.fail_read, self.short_read, self.fail_prune = fail_read, short_read, fail_prune
        self.argvs, self.exported, self.uploaded, self.size = [], None, False, 0
        self.curl_argv, self.curl_config = None, None

    def check_output(self, argv, **_):
        self.argvs.append(argv)
        if argv[0] == "ssh":
            if "ls -1" in argv[-1]:
                if self.fail_prune:
                    raise subprocess.CalledProcessError(255, "ssh")
                return b""
            return str(self.size).encode()
        verb = argv[1:3]
        if verb == ["vault", "list"]:
            return json.dumps([{"id": "v1", "name": "Privat"}]).encode()
        if verb == ["item", "list"]:
            return json.dumps([{"id": i} for i in ITEMS]).encode()
        if verb == ["item", "get"]:
            return json.dumps(ITEMS[argv[3]]).encode()
        if argv[1] == "read":
            ref = argv[-3]  # ... <ref> --account <account>
            if ref.startswith("op://homelab/"):
                return b"https://kuma.example.com/push\n"
            data = {"op://v1/doc1/f1": DOC_BYTES, "op://v1/log1/s1/f2": KEY_BYTES}[ref]
            if self.fail_read and ref.endswith(self.fail_read):
                raise subprocess.CalledProcessError(1, argv)
            return data[:-1] if self.short_read and ref.endswith(self.short_read) else data
        raise AssertionError(f"unexpected call: {argv}")

    def run(self, argv, **kw):
        if argv[0] == "age":
            self.exported = json.loads(kw["input"])
            out = Path(argv[argv.index("-o") + 1])
            out.write_bytes(b"cipher")
            self.size = out.stat().st_size
        elif argv[0] == "rsync":
            self.uploaded = True
        elif argv[0] == "curl":
            self.curl_argv, self.curl_config = argv, kw["input"]


class KumaCurlConfig(unittest.TestCase):
    def test_quote_backslash_and_line_breaks_are_escaped(self):
        self.assertEqual(bp.kuma_curl_config('https://h/api/push/a"b\\c\nd'),
                         b'url = "https://h/api/push/a\\"b\\\\c\\nd"\n')


class Export(unittest.TestCase):
    def run_main(self, host):
        out = io.StringIO()
        with tempfile.TemporaryDirectory() as d, \
                mock.patch.object(bp, "STATE_DIR", Path(d)), \
                mock.patch.object(bp, "COUNT_FILE", Path(d) / "count"), \
                mock.patch.object(bp.subprocess, "check_output", host.check_output), \
                mock.patch.object(bp.subprocess, "run", host.run), \
                contextlib.redirect_stdout(out), contextlib.redirect_stderr(out):
            bp.main()
        return out.getvalue()

    def test_document_and_attachment_bytes_are_exported(self):
        host = FakeHost()
        out = self.run_main(host)
        by_id = {i["id"]: i for i in host.exported["Privat"]}
        self.assertEqual(base64.b64decode(by_id["doc1"]["files"][0]["content_base64"]), DOC_BYTES)
        self.assertEqual(base64.b64decode(by_id["log1"]["files"][0]["content_base64"]), KEY_BYTES)
        self.assertIn("2 items, 2 files", out)
        argv = " ".join(a for call in host.argvs for a in call)
        for name in ("Schlüssel", "scan.pdf", "key.p8", "Privat"):
            self.assertNotIn(name, argv)

    def test_failed_read_or_size_mismatch_uploads_nothing(self):
        for host, error in ((FakeHost(fail_read="f2"), subprocess.CalledProcessError),
                            (FakeHost(short_read="f1"), RuntimeError)):
            with self.assertRaises(error):
                self.run_main(host)
            self.assertIsNone(host.exported)
            self.assertFalse(host.uploaded)

    def test_push_url_reaches_curl_on_stdin_not_argv(self):
        host = FakeHost()
        self.run_main(host)
        self.assertIsNotNone(host.curl_argv)
        self.assertNotIn("kuma.example.com", " ".join(host.curl_argv))
        self.assertIn("-K", host.curl_argv)
        self.assertEqual(host.curl_config, b'url = "https://kuma.example.com/push"\n')

    def test_failed_prune_exits_with_its_own_code_after_the_upload(self):
        host = FakeHost(fail_prune=True)
        with self.assertRaises(SystemExit) as caught:
            self.run_main(host)
        self.assertEqual(caught.exception.code, bp.PRUNE_FAILED_RC)
        self.assertTrue(host.uploaded)


def backup_name(day):
    return f"1password-{day.isoformat()}.json.age"


class Prune(unittest.TestCase):
    def test_newest_eight_and_newest_of_each_month_stay(self):
        days = [date(2026, 1, 1) + timedelta(days=n) for n in range(365)]
        names = [backup_name(d) for d in days]
        kept = set(names) - set(bp.prune_doomed(names, 8))
        month_ends = {backup_name(d) for d in days if (d + timedelta(days=1)).month != d.month}
        self.assertEqual(kept, set(names[-8:]) | month_ends)

    def test_few_files_and_foreign_names_are_left_alone(self):
        names = [backup_name(date(2026, 1, n)) for n in range(1, 9)]
        self.assertEqual(bp.prune_doomed(names, 8), [])
        self.assertEqual(bp.prune_doomed(["notes.txt", "x.json.age", *names], 8), [])


if __name__ == "__main__":
    unittest.main()
