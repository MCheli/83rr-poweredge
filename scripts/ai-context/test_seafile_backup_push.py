"""Tests for seafile-backup-push.py: the divergence guard and the per-folder listing (no network).

Run: python3 -m unittest scripts/ai-context/test_seafile_backup_push.py
"""

import importlib.util
import json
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


# A small library: path -> "dir" or "file". Seafile's dir/ API answers with full
# parent_dir paths for both flat and recursive listings (checked on the live
# library on 2026-12-29: the per-folder walk found the same 14859 files and 2878
# folders, with the same ids, as the one recursive listing of "/").
TREE = {
    "/README.md": "file",
    "/02-systems": "dir", "/02-systems/a.md": "file",
    "/03-diary": "dir", "/03-diary/2026": "dir", "/03-diary/2026/12": "dir",
    "/03-diary/2026/12/2026-12-29.md": "file", "/03-diary/2026/12/deep": "dir",
    "/03-diary/2026/12/deep/x.md": "file", "/03-diary/2026/empty": "dir",
    "/04-work": "dir", "/04-work/people.md": "file", "/04-work/sub": "dir",
    "/04-work/sub/s.md": "file",
    "/05-raw": "dir", "/05-raw/README.md": "file",
    "/05-raw/mac-mini": "dir", "/05-raw/mac-mini/2025": "dir",
    "/05-raw/mac-mini/2025/01": "dir", "/05-raw/mac-mini/2025/01/a.md": "file",
    "/05-raw/mac-mini/_state.json": "file",
    "/05-raw/work-laptop": "dir", "/05-raw/work-laptop/2026": "dir",
    "/05-raw/work-laptop/2026/w.md": "file",
}


def dirent(path):
    parent, name = push.posixpath.split(path)
    item = {"type": TREE[path], "name": name, "parent_dir": parent, "mtime": "2026-12-29T10:00:00+00:00"}
    if TREE[path] == "file":
        item.update(id="id" + path, size=len(path))
    return item


class FakeSeafile:
    """urlopen stand-in that serves TREE like Seafile's via-repo-token dir/ API (GET only)."""

    def __init__(self, fail_hosts=()):
        self.seen = []  # (host, method, path, recursive, timeout)
        self.fail_hosts = set(fail_hosts)

    def __call__(self, req, timeout):
        parts = push.urllib.parse.urlsplit(req.full_url)
        q = dict(push.urllib.parse.parse_qsl(parts.query))
        path, rec = q.get("path", "/"), q.get("recursive") == "1"
        self.seen.append((parts.netloc, req.get_method(), path, rec, timeout))
        if parts.netloc in self.fail_hosts:
            raise push.urllib.error.URLError("refused")
        inside = (lambda p: p != path and push.inside(p, path))
        if rec:
            items = [dirent(p) for p in TREE if inside(p)]
        else:
            items = [dirent(p) for p in TREE if inside(p) and push.posixpath.dirname(p) == path]
        body = json.dumps({"dirent_list": items, "user_perm": "rw"}).encode()

        class Resp:
            def __enter__(self):
                return self

            def __exit__(self, *a):
                return False

            def read(self):
                return body
        return Resp()

    def listing(self, sf):
        with mock.patch.object(push.urllib.request, "urlopen", self), \
                mock.patch.object(push.time, "sleep", lambda s: None), \
                mock.patch.object(push, "log", lambda m: None):
            return sf.listing()


def whole_listing():
    """What the old single recursive listing of "/" returned, minus NEVER_PUSH."""
    keep = [p for p in TREE if not any(push.under(p, b) for b in push.NEVER_PUSH)]
    files = {p: dict(id="id" + p, mtime="2026-12-29T10:00:00+00:00", size=len(p))
             for p in keep if TREE[p] == "file"}
    dirs = {"/"} | {p for p in keep if TREE[p] == "dir"}
    return files, dirs


class PerFolderListingTest(unittest.TestCase):
    def setUp(self):
        self.fake = FakeSeafile()
        self.sf = push.Seafile("https://files.example.invalid", "t", listing_url="")
        self.files = self.fake.listing(self.sf)

    def test_same_files_and_dirs_as_whole_listing(self):
        files, dirs = whole_listing()
        self.assertEqual(self.files, files)
        self.assertEqual(self.sf.known_dirs, dirs)

    def test_never_lists_never_push_folders(self):
        for _, _, path, _, _ in self.fake.seen:
            self.assertFalse(any(push.under(path, b) for b in push.NEVER_PUSH), path)
        self.assertFalse(any(push.under(p, b) for p in self.files for b in push.NEVER_PUSH))

    def test_only_get_requests(self):
        self.assertEqual({m for _, m, _, _, _ in self.fake.seen}, {"GET"})

    def test_recursive_only_at_split_depth(self):
        for _, _, path, rec, _ in self.fake.seen:
            depth = 0 if path == "/" else path.count("/")
            self.assertEqual(rec, depth >= push.LISTING_SPLIT_DEPTH, path)
        # /05-raw holds a NEVER_PUSH folder: listed flat, its children walked one by one
        self.assertIn(("files.example.invalid", "GET", "/05-raw", False, push.LISTING_TIMEOUT), self.fake.seen)
        self.assertIn(("files.example.invalid", "GET", "/05-raw/mac-mini/2025", True, push.LISTING_TIMEOUT),
                      self.fake.seen)

    def test_every_listing_request_gets_listing_timeout(self):
        self.assertEqual({t for *_, t in self.fake.seen}, {push.LISTING_TIMEOUT})
        self.assertGreater(push.LISTING_TIMEOUT, self.sf.timeout)

    def test_entry_outside_the_listed_folder_is_refused(self):
        sf = push.Seafile("https://files.example.invalid", "t", listing_url="")
        bad = [{"type": "file", "name": "x.md", "parent_dir": "/elsewhere"}]
        with mock.patch.object(sf, "_list_dir", lambda path, rec: bad if path == "/02-systems" else
                               [{"type": "dir", "name": "02-systems", "parent_dir": "/"}]):
            with self.assertRaises(RuntimeError):
                sf.listing()


class ListingUrlTest(unittest.TestCase):
    """The listing goes to listing_url (no Cloudflare 100 s cut) and falls back to seafile_url,
    per request; other calls never use listing_url."""

    def test_listing_uses_listing_url_other_calls_do_not(self):
        fake = FakeSeafile()
        sf = push.Seafile("https://files.example.invalid", "t", listing_url="http://127.0.0.1:30201")
        fake.listing(sf)
        n = len(fake.seen)
        self.assertEqual({h for h, *_ in fake.seen}, {"127.0.0.1:30201"})
        with mock.patch.object(push.urllib.request, "urlopen", fake):
            sf.permission()
        self.assertEqual(fake.seen[n:], [("files.example.invalid", "GET", "/", False, 120.0)])

    def test_listing_falls_back_to_seafile_url(self):
        fake = FakeSeafile(fail_hosts={"127.0.0.1:30201"})
        sf = push.Seafile("https://files.example.invalid", "t", listing_url="http://127.0.0.1:30201")
        files = fake.listing(sf)
        self.assertEqual(files, whole_listing()[0])
        self.assertEqual(fake.seen[:4], [("127.0.0.1:30201", "GET", "/", False, push.LISTING_TIMEOUT)] * 3
                         + [("files.example.invalid", "GET", "/", False, push.LISTING_TIMEOUT)])


if __name__ == "__main__":
    unittest.main()
