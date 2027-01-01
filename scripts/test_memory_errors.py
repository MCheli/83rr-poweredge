#!/usr/bin/env python3
"""Unit tests for infrastructure/host-apply/managed/bin/memory-errors (no root, no journal).

    python3 -m unittest scripts/test_memory_errors.py

A fake journalctl (--journalctl) prints `-o json` entries built from the R630's own
kernel lines (GHES record of 2026-12-30 03:33:38 UTC on DIMM B3, copied from the
server on 2026-12-31) and honours --since; FAKE_JOURNAL_MODE picks a failure and
every call is logged to FAKE_JOURNAL_LOG.
"""

import json
import os
import shutil
import subprocess
import sys
import tempfile
import textwrap
import unittest
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
PROG = REPO / "infrastructure/host-apply/managed/bin/memory-errors"

NOW = 1798711200  # 2026-12-31 09:20 UTC


def ghes(n, boot, ts, dimm="B3", severity="corrected", section="memory error", col=888):
    lines = [
        "Hardware error from APEI Generic Hardware Error Source: 4",
        "It has been corrected by h/w and requires no further action",
        f"event severity: {severity}",
        f" Error 0, type: {severity}",
    ]
    if dimm:
        lines.append(f" fru_text: {dimm}")
    lines += [
        f"  section_type: {section}",
        "   error_status: Storage error in DRAM memory (0x0000000000000400)",
        "  physical_address: 0x0000001607fdafc0",
        f"  node:1 card:2 module:0 rank:0 bank:0 row:45549 column:{col} ",
        "  error_type: 2, single-bit ECC",
    ]
    out = [(boot, ts * 1_000_000 + i, f"{{{n}}}[Hardware Error]: {t}") for i, t in enumerate(lines)]
    out.append((boot, ts * 1_000_000 + 50, "mce: [Hardware Error]: Machine check events logged"))
    return out


FAKE = textwrap.dedent('''\
    #!/usr/bin/env python3
    import json, os, sys
    args = sys.argv[1:]
    with open(os.environ["FAKE_JOURNAL_LOG"], "a") as f:
        f.write(" ".join(args) + "\\n")
    mode = os.environ.get("FAKE_JOURNAL_MODE", "")
    entries = json.load(open(os.environ["FAKE_JOURNAL_DATA"]))
    if "-n" in args:  # oldest entry
        e = min(entries, key=lambda x: x[1]) if entries else None
        if e:
            print(json.dumps({"__REALTIME_TIMESTAMP": str(e[1]), "_BOOT_ID": e[0]}))
        sys.exit(0)
    if mode == "fail":
        print("Failed to open journal", file=sys.stderr)
        sys.exit(1 if os.environ.get("FAKE_RC1") else 2)
    since = int(args[args.index("--since") + 1].lstrip("@")) * 1_000_000
    hits = [e for e in entries if e[1] >= since and "Hardware Error" in e[2]]
    for boot, usec, msg in hits:
        print(json.dumps({"__REALTIME_TIMESTAMP": str(usec), "_BOOT_ID": boot, "MESSAGE": msg}))
    sys.exit(0 if hits else 1)
''')


class MemoryErrorsTest(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp(prefix="memory-errors-test-"))
        self.addCleanup(shutil.rmtree, self.tmp)
        self.fake = self.tmp / "journalctl"
        self.fake.write_text(FAKE)
        self.fake.chmod(0o755)
        self.out = self.tmp / "textfile"
        self.out.mkdir()
        self.state = self.tmp / "state"
        self.data = self.tmp / "entries.json"
        self.log = self.tmp / "calls.log"
        self.log.write_text("")
        self.set_entries([])

    def set_entries(self, entries):
        self.data.write_text(json.dumps(entries))

    def run_prog(self, now=NOW, mode="", **env):
        e = dict(os.environ, FAKE_JOURNAL_DATA=str(self.data), FAKE_JOURNAL_LOG=str(self.log),
                 FAKE_JOURNAL_MODE=mode, **env)
        return subprocess.run([sys.executable, str(PROG), "--journalctl", str(self.fake),
                               "--textfile-dir", str(self.out), "--state-dir", str(self.state),
                               "--now", str(now)], capture_output=True, text=True, env=e)

    def prom(self):
        return (self.out / "memory-errors.prom").read_text()

    def test_no_errors_is_a_clean_read(self):
        r = self.run_prog()
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        p = self.prom()
        self.assertIn("homelab_memory_errors_read_ok 1\n", p)
        self.assertNotIn("homelab_memory_errors{", p)
        self.assertIn(f"homelab_memory_errors_last_run_timestamp_seconds {NOW}\n", p)
        self.assertEqual(sorted(os.listdir(self.out)), ["memory-errors.prom"], "no temp file left")
        self.assertEqual(os.stat(self.out / "memory-errors.prom").st_mode & 0o777, 0o644)

    def test_counts_per_dimm_and_window(self):
        entries = (ghes(1, "bootA", NOW - 40 * 86400)            # 40 days ago: 90d only
                   + ghes(1, "bootB", NOW - 2 * 86400)           # 2 days: 7d, 30d, 90d
                   + ghes(2, "bootB", NOW - 2 * 86400 + 155)
                   + ghes(3, "bootB", NOW - 3600, col=88)        # 1 hour: every window
                   + ghes(4, "bootB", NOW - 600, dimm="A1"))
        self.set_entries(entries)
        r = self.run_prog()
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        p = self.prom()
        for w, n in (("24h", 1), ("7d", 3), ("30d", 3), ("90d", 4)):
            self.assertIn(f'homelab_memory_errors{{dimm="B3",severity="corrected",window="{w}"}} {n}\n', p)
        self.assertIn('homelab_memory_errors{dimm="A1",severity="corrected",window="24h"} 1\n', p)
        self.assertIn(f'homelab_memory_error_last_timestamp_seconds{{dimm="B3",severity="corrected"}} {NOW - 3600}\n', p)
        self.assertIn(f"homelab_memory_errors_journal_oldest_timestamp_seconds {NOW - 40 * 86400}\n", p)
        self.assertIn("5 record(s)", r.stdout)

    def test_record_numbers_reused_across_boots_are_separate(self):
        # {1} restarts at every boot: two boots' {1} are two records.
        self.set_entries(ghes(1, "bootA", NOW - 5000) + ghes(1, "bootB", NOW - 4000))
        self.run_prog()
        self.assertIn('homelab_memory_errors{dimm="B3",severity="corrected",window="24h"} 2\n', self.prom())

    def test_incremental_run_reads_only_new_lines_and_keeps_old_records(self):
        self.set_entries(ghes(1, "bootB", NOW - 7200))
        self.run_prog()
        later = NOW + 3600
        self.set_entries(ghes(1, "bootB", NOW - 7200) + ghes(2, "bootB", NOW + 1800))
        r = self.run_prog(now=later)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        calls = [c for c in self.log.read_text().splitlines() if "--since" in c]
        self.assertIn(f"--since @{NOW - 90 * 86400}", calls[0], "first run reads the whole window")
        self.assertIn(f"--since @{NOW - 600}", calls[1], "then from the last run minus the overlap")
        self.assertIn('homelab_memory_errors{dimm="B3",severity="corrected",window="24h"} 2\n', self.prom())

    def test_overlap_does_not_double_count(self):
        self.set_entries(ghes(1, "bootB", NOW - 60))
        self.run_prog()
        self.run_prog(now=NOW + 300)
        self.assertIn('homelab_memory_errors{dimm="B3",severity="corrected",window="24h"} 1\n', self.prom())

    def test_records_older_than_the_window_are_dropped(self):
        self.set_entries(ghes(1, "bootA", NOW - 86400))
        self.run_prog()
        self.set_entries([])
        self.run_prog(now=NOW + 90 * 86400)
        self.assertNotIn("homelab_memory_errors{", self.prom())
        state = json.loads((self.state / "records.json").read_text())
        self.assertEqual(state["records"], {})

    def test_non_memory_record_and_unknown_dimm(self):
        self.set_entries(ghes(1, "b", NOW - 60, dimm="", section="PCIe error", severity="recoverable")
                         + ghes(2, "b", NOW - 30, dimm=""))
        self.run_prog()
        p = self.prom()
        self.assertIn('homelab_hardware_errors_other{section="PCIe error",severity="recoverable",window="24h"} 1\n', p)
        self.assertIn('homelab_memory_errors{dimm="unknown",severity="corrected",window="24h"} 1\n', p)

    def test_journal_failure_reports_and_keeps_state(self):
        self.set_entries(ghes(1, "bootB", NOW - 60))
        self.run_prog()
        before = (self.state / "records.json").read_text()
        r = self.run_prog(now=NOW + 3600, mode="fail")
        self.assertEqual(r.returncode, 1)
        self.assertIn("PROBLEM: journalctl exit 2", r.stderr)
        p = self.prom()
        self.assertIn("homelab_memory_errors_read_ok 0\n", p)
        self.assertIn('window="24h"} 1\n', p, "known records still reported")
        self.assertEqual((self.state / "records.json").read_text(), before, "state not advanced")

    def test_exit_1_with_a_message_is_a_failure(self):
        r = self.run_prog(mode="fail", FAKE_RC1="1")
        self.assertEqual(r.returncode, 1)
        self.assertIn("homelab_memory_errors_read_ok 0\n", self.prom())

    def test_unwritable_textfile_dir_fails(self):
        self.out.chmod(0o500)
        self.addCleanup(self.out.chmod, 0o700)
        if os.access(self.out, os.W_OK):
            self.skipTest("running as root")
        r = self.run_prog()
        self.assertEqual(r.returncode, 1)
        self.assertIn("could not write", r.stderr)


if __name__ == "__main__":
    unittest.main()
