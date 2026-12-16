#!/usr/bin/env python3
"""Unit tests for ha-logs-pull.py (no network).

    python3 -m unittest scripts/test_ha_logs_pull.py
"""

import importlib.util
import tempfile
import unittest
from pathlib import Path
from unittest import mock

_spec = importlib.util.spec_from_file_location("ha_logs_pull", Path(__file__).with_name("ha-logs-pull.py"))
h = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(h)

E1 = "2026-12-16 06:42:21.595-05:00 homeassistant homeassistant[694]: 2026-12-16 06:42:21.594 ERROR (MainThread) [x] boom"
E1_TB = "Traceback (most recent call last):\n  File \"x.py\", line 1"
E2 = "2026-12-16 06:42:22.001-05:00 homeassistant homeassistant[694]: pyatv.exceptions.ProtocolError: Failed"
E3 = "2026-12-16 06:14:41.955-05:00 homeassistant hassio_supervisor[694]: INFO starting"


class Entries(unittest.TestCase):
    def test_counts_entries_not_continuation_lines(self):
        self.assertEqual(h.count_entries("\n".join([E1, E1_TB, E2]) + "\n"), 2)

    def test_empty(self):
        self.assertEqual(h.count_entries(""), 0)


class Cursor(unittest.TestCase):
    def test_first_read_has_no_range(self):
        self.assertIsNone(h.range_header(None))
        self.assertIsNone(h.range_header({}))

    def test_next_read_skips_what_came_with_the_cursor(self):
        self.assertEqual(h.range_header({"cursor": "s=abc;i=1", "seen": 7}),
                         f"entries=s=abc;i=1:7:{h.MAX_ENTRIES}")

    def test_state_moves_to_the_new_first_cursor(self):
        self.assertEqual(h.next_state({"cursor": "old", "seen": 3}, "new", E1 + "\n" + E2 + "\n"),
                         {"cursor": "new", "seen": 2})

    def test_nothing_new_keeps_the_state(self):
        old = {"cursor": "old", "seen": 3}
        self.assertEqual(h.next_state(old, None, ""), old)
        self.assertEqual(h.next_state(old, "x", "no entry here\n"), old)


class Files(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.dir = Path(self.tmp.name)

    def tearDown(self):
        self.tmp.cleanup()

    def test_append_drops_blank_lines_and_ends_with_newline(self):
        p = self.dir / "home-assistant.log"
        h.append_lines(p, E1 + "\r\n\n" + E2)
        h.append_lines(p, "")
        self.assertEqual(p.read_text(), E1 + "\n" + E2 + "\n")

    def test_rotates_only_when_big(self):
        p = self.dir / "home-assistant.log"
        p.write_text("x\n")
        h.rotate_if_big(p)
        self.assertTrue(p.exists())
        with mock.patch.object(h, "MAX_LOG_BYTES", 1):
            h.rotate_if_big(p)
        self.assertFalse(p.exists())
        self.assertTrue((self.dir / "home-assistant.log.1").exists())
        h.rotate_if_big(p)  # missing file: no error


class Run(unittest.TestCase):
    """run() against a fake Supervisor: first read, then only what is new."""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        d = Path(self.tmp.name)
        (d / ".env").write_text("HA_AUTO_UPDATE_TOKEN=t\n")
        self.patches = [
            mock.patch.object(h, "ENV_FILE", d / ".env"),
            mock.patch.object(h, "LOG_DIR", d),
            mock.patch.object(h, "OUT_FILE", d / "home-assistant.log"),
            mock.patch.object(h, "JOB_LOG", d / "ha-logs-pull.log"),
            mock.patch.object(h, "STATE_FILE", d / "state.json"),
            mock.patch.object(h, "STREAMS", ("core",)),
        ]
        for p in self.patches:
            p.start()
        self.out = d / "home-assistant.log"

    def tearDown(self):
        for p in self.patches:
            p.stop()
        self.tmp.cleanup()

    def test_first_then_incremental_then_lost_cursor(self):
        args = mock.Mock(dry_run=False)
        calls = []

        def fake(base, token, stream, rng):
            calls.append(rng)
            if len(calls) == 1:
                return "c1", E1 + "\n" + E2 + "\n"
            if len(calls) == 2:
                return "c3", E3 + "\n"
            if len(calls) == 3:
                raise h.CursorLost("core: HTTP 416")
            return "c9", E1 + "\n"

        with mock.patch.object(h, "fetch", side_effect=fake):
            h.run(args)
            h.run(args)
            h.run(args)
        self.assertEqual(calls, [None, f"entries=c1:2:{h.MAX_ENTRIES}", f"entries=c3:1:{h.MAX_ENTRIES}", None])
        self.assertEqual(self.out.read_text(), "\n".join([E1, E2, E3, E1]) + "\n")
        self.assertEqual(h.load_state(), {"core": {"cursor": "c9", "seen": 1}})


if __name__ == "__main__":
    unittest.main()
