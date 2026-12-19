"""Tests for the divergence guard of seafile-backup-push.py (no network).

Run: python3 -m unittest scripts/ai-context/test_seafile_backup_push.py
"""

import importlib.util
import os
import tempfile
import unittest
from unittest import mock
from datetime import datetime, timezone
from pathlib import Path

_spec = importlib.util.spec_from_file_location(
    "seafile_backup_push", Path(__file__).with_name("seafile-backup-push.py"))
push = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(push)


def iso(ts: float) -> str:
    return datetime.fromtimestamp(ts, timezone.utc).isoformat()


class FindDivergedTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.src = Path(self.tmp.name)
        (self.src / "03-diary").mkdir()
        self.now = 1_800_000_000.0
        for name in ("kept.md", "foreign-newer.md", "older.md"):
            p = self.src / "03-diary" / name
            p.write_text("x")
            os.utime(p, (self.now, self.now))

    def tearDown(self):
        self.tmp.cleanup()

    def run_guard(self, remote, state):
        return push.find_diverged(remote, "/", self.src, state, ["/03-diary"])

    def test_classification(self):
        old, new = iso(self.now - 3600), iso(self.now + 3600)
        remote = {
            # renamed/deleted here, Seafile still holds our upload -> stale
            "/03-diary/_month-summary.md": dict(id="our1", mtime=old, size=1),
            # missing here and Seafile's id is not ours -> DIVERGED
            "/03-diary/foreign-new.md": dict(id="theirs", mtime=old, size=1),
            # missing here, no remote_id recorded -> DIVERGED (can't prove it's ours)
            "/03-diary/unknown.md": dict(id="x", mtime=old, size=1),
            # present on both, our version -> fine
            "/03-diary/kept.md": dict(id="our2", mtime=new, size=1),
            # present on both, changed in Seafile by someone else -> DIVERGED
            "/03-diary/foreign-newer.md": dict(id="other", mtime=new, size=2),
            # present on both, Seafile older -> fine
            "/03-diary/older.md": dict(id="other2", mtime=old, size=1),
            # outside the guarded prefix -> ignored
            "/02-systems/gone.md": dict(id="z", mtime=old, size=1),
        }
        state = {
            "03-diary/_month-summary.md": dict(remote_id="our1"),
            "03-diary/foreign-new.md": dict(remote_id="our-old"),
            "03-diary/unknown.md": dict(size=1),
            "03-diary/kept.md": dict(remote_id="our2"),
            "03-diary/foreign-newer.md": dict(remote_id="our3"),
        }
        diverged, stale = self.run_guard(remote, state)
        self.assertEqual(stale, {"03-diary/_month-summary.md"})
        self.assertEqual(diverged, {
            "03-diary/foreign-new.md": "missing on this server",
            "03-diary/unknown.md": "missing on this server",
            "03-diary/foreign-newer.md": "Seafile copy is newer and not ours",
        })


class TimeoutTest(unittest.TestCase):
    """The recursive listing gets LISTING_TIMEOUT; other calls keep the default."""

    def test_listing_uses_long_timeout(self):
        sf = push.Seafile("https://example.invalid", "t")
        seen = []

        class Resp:
            def __enter__(self):
                return self

            def __exit__(self, *a):
                return False

            def read(self):
                return b'{"dirent_list": [], "user_perm": "rw"}'

        def fake_urlopen(req, timeout):
            seen.append(timeout)
            return Resp()

        with mock.patch.object(push.urllib.request, "urlopen", fake_urlopen):
            sf.listing()
            sf.permission()
        self.assertEqual(seen, [push.LISTING_TIMEOUT, sf.timeout])
        self.assertGreater(push.LISTING_TIMEOUT, sf.timeout)


class ListingUrlTest(unittest.TestCase):
    """The listing goes to listing_url (no Cloudflare 100 s cut) and falls back to seafile_url."""

    def _run(self, fail_hosts):
        sf = push.Seafile("https://files.example.invalid", "t", listing_url="http://127.0.0.1:30201")
        seen = []

        class Resp:
            def __enter__(self):
                return self

            def __exit__(self, *a):
                return False

            def read(self):
                return b'{"dirent_list": [], "user_perm": "rw"}'

        def fake_urlopen(req, timeout):
            host = push.urllib.parse.urlsplit(req.full_url).netloc
            seen.append((host, timeout))
            if host in fail_hosts:
                raise push.urllib.error.URLError("refused")
            return Resp()

        with mock.patch.object(push.urllib.request, "urlopen", fake_urlopen), \
                mock.patch.object(push.time, "sleep", lambda s: None), \
                mock.patch.object(push, "log", lambda m: None):
            sf.listing()
            sf.permission()
        return seen

    def test_listing_uses_listing_url_other_calls_do_not(self):
        self.assertEqual(self._run(set()), [("127.0.0.1:30201", push.LISTING_TIMEOUT),
                                            ("files.example.invalid", 120.0)])

    def test_listing_falls_back_to_seafile_url(self):
        seen = self._run({"127.0.0.1:30201"})
        self.assertEqual(seen[:3], [("127.0.0.1:30201", push.LISTING_TIMEOUT)] * 3)
        self.assertEqual(seen[3:], [("files.example.invalid", push.LISTING_TIMEOUT),
                                    ("files.example.invalid", 120.0)])


if __name__ == "__main__":
    unittest.main()
