#!/usr/bin/env python3
"""Unit tests for infrastructure/host-apply/managed/bin/server-thermals (no root, no iDRAC).

    python3 -m unittest scripts/test_server_thermals.py

A fake ipmitool (--ipmitool) answers like ipmitool 1.8.19 on the R630's iDRAC8
2.84 (output copied from the server on 2026-12-16, trimmed); FAKE_IPMI_MODE picks
a failure and every call is logged to FAKE_IPMI_LOG.
"""

import os
import shutil
import subprocess
import sys
import tempfile
import textwrap
import time
import unittest
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
PROG = REPO / "infrastructure/host-apply/managed/bin/server-thermals"

FAKE_IPMITOOL = textwrap.dedent('''\
    #!/usr/bin/env python3
    import os, sys
    args = sys.argv[1:]
    mode = os.environ.get("FAKE_IPMI_MODE", "")
    with open(os.environ["FAKE_IPMI_LOG"], "a") as f:
        f.write(" ".join(args) + "\\n")
    cached = args[:1] == ["-S"]
    if cached:
        args = args[2:]
    SDR = """\\
    Fan1A            | 30h | ok  |  7.1 | 4680 RPM
    Fan1B            | 31h | ok  |  7.1 | 4200 RPM
    Inlet Temp       | 04h | ok  |  7.1 | 23 degrees C
    CPU Usage        | FDh | ok  |  7.1 | 4 percent
    Exhaust Temp     | 01h | ok  |  7.1 | 38 degrees C
    Temp             | 0Eh | ok  |  3.1 | 61 degrees C
    Temp             | 0Fh | ok  |  3.2 | 59 degrees C
    Fan2A            | 32h | ns  |  7.1 | No Reading
    Current 1        | 6Ah | ok  | 10.1 | 0.80 Amps
    Voltage 1        | 6Ch | ok  | 10.1 | 116 Volts
    Pwr Consumption  | 77h | ok  |  7.1 | 182 Watts
    """
    if args[:2] == ["sdr", "dump"]:
        if mode == "dump-fails":
            sys.exit(1)
        open(args[2], "w").write("SDR")
        sys.exit(0)
    if args == ["sdr", "elist", "full"]:
        if mode == "sdr-fails" or (mode == "cache-broken" and cached and
                                   open(os.environ["FAKE_IPMI_LOG"]).read().count("sdr dump") < 2):
            print("Unable to open SDR for reading", file=sys.stderr)
            sys.exit(1)
        print(SDR, end="")
        sys.exit(0)
    if args == ["dcmi", "power", "reading"]:
        if mode == "dcmi-fails":
            sys.exit(1)
        print("""
        Instantaneous power reading:                   186 Watts
        Minimum during sampling period:                  1 Watts
        Power reading state is:                   activated
    """)
        sys.exit(0)
    print("unexpected call", args, file=sys.stderr)
    sys.exit(3)
''')

ALLOWED = ({"sdr", "elist", "full"}, {"dcmi", "power", "reading"})


class ServerThermalsTest(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp(prefix="server-thermals-test-"))
        self.addCleanup(shutil.rmtree, self.tmp)
        self.fake = self.tmp / "ipmitool"
        self.fake.write_text(FAKE_IPMITOOL)
        self.fake.chmod(0o755)
        self.out = self.tmp / "textfile"
        self.out.mkdir()
        self.state = self.tmp / "state"
        self.log = self.tmp / "calls.log"
        self.log.write_text("")

    def run_check(self, mode="", textfile=None):
        env = dict(os.environ, FAKE_IPMI_MODE=mode, FAKE_IPMI_LOG=str(self.log))
        return subprocess.run([sys.executable, str(PROG), "--ipmitool", str(self.fake),
                               "--textfile-dir", str(textfile or self.out), "--state-dir", str(self.state)],
                              capture_output=True, text=True, env=env)

    def prom(self):
        return (self.out / "server-thermals.prom").read_text()

    def calls(self):
        return self.log.read_text().splitlines()

    def test_healthy_read(self):
        r = self.run_check()
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        p = self.prom()
        self.assertIn("homelab_ipmi_read_ok 1\n", p)
        self.assertIn('homelab_ipmi_fan_rpm{sensor="Fan1A"} 4680\n', p)
        self.assertIn('homelab_ipmi_fan_rpm{sensor="Fan1B"} 4200\n', p)
        self.assertNotIn("Fan2A", p, "a fan without a reading is left out, not 0")
        self.assertIn('homelab_ipmi_temperature_celsius{sensor="Inlet Temp"} 23\n', p)
        self.assertIn('homelab_ipmi_temperature_celsius{sensor="Exhaust Temp"} 38\n', p)
        self.assertIn('homelab_ipmi_temperature_celsius{sensor="CPU1 Temp"} 61\n', p)
        self.assertIn('homelab_ipmi_temperature_celsius{sensor="CPU2 Temp"} 59\n', p)
        self.assertIn('homelab_ipmi_power_watts{source="dcmi"} 186\n', p)
        self.assertIn('homelab_ipmi_current_amps{sensor="Current 1"} 0.8\n', p)
        self.assertIn('homelab_ipmi_voltage_volts{sensor="Voltage 1"} 116\n', p)
        self.assertIn("homelab_ipmi_fans_found 2\n", p)
        self.assertIn("homelab_ipmi_last_run_timestamp_seconds ", p)
        self.assertIn("homelab_ipmi_run_duration_seconds ", p)
        self.assertNotIn("percent", p)
        self.assertEqual(sorted(os.listdir(self.out)), ["server-thermals.prom"], "no temp file left")
        self.assertEqual(os.stat(self.out / "server-thermals.prom").st_mode & 0o777, 0o644)

    def test_cache_built_once_then_reused(self):
        self.run_check()
        self.run_check()
        c = self.calls()
        self.assertEqual(sum(x.startswith("sdr dump") for x in c), 1, c)
        cache = str(self.state / "sdr.cache")
        self.assertEqual(c.count(f"-S {cache} sdr elist full"), 2, c)
        self.assertEqual(len(c), 5, "first run: dump, elist, dcmi; then elist, dcmi")

    def test_old_cache_is_rebuilt(self):
        self.run_check()
        old = time.time() - 2 * 86400
        os.utime(self.state / "sdr.cache", (old, old))
        self.run_check()
        self.assertEqual(sum(x.startswith("sdr dump") for x in self.calls()), 2)

    def test_broken_cache_rebuilt_and_retried(self):
        r = self.run_check(mode="cache-broken")
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertIn("homelab_ipmi_read_ok 1\n", self.prom())
        self.assertEqual(sum(x.startswith("sdr dump") for x in self.calls()), 2)

    def test_no_cache_when_dump_fails(self):
        r = self.run_check(mode="dump-fails")
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertIn("sdr elist full", self.calls())
        self.assertFalse((self.state / "sdr.cache").exists())

    def test_dcmi_fails_falls_back_to_sdr_power(self):
        r = self.run_check(mode="dcmi-fails")
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertIn('homelab_ipmi_power_watts{source="sdr"} 182\n', self.prom())

    def test_sdr_fails_writes_read_ok_0_and_exits_1(self):
        r = self.run_check(mode="sdr-fails")
        self.assertEqual(r.returncode, 1)
        p = self.prom()
        self.assertIn("homelab_ipmi_read_ok 0\n", p)
        self.assertIn("homelab_ipmi_fans_found 0\n", p)
        self.assertNotIn("homelab_ipmi_fan_rpm{", p)
        self.assertIn("PROBLEM: sdr elist exit 1", r.stderr)

    def test_unwritable_dir_fails(self):
        r = self.run_check(textfile=self.tmp / "nope")
        self.assertEqual(r.returncode, 1)
        self.assertIn("could not write", r.stderr)

    def test_only_read_commands(self):
        for mode in ("", "cache-broken", "dcmi-fails", "sdr-fails", "dump-fails"):
            self.run_check(mode=mode)
        for call in self.calls():
            words = call.split()
            if words[0] == "-S":
                words = words[2:]
            self.assertTrue(words[:2] == ["sdr", "dump"] or set(words) in ALLOWED, call)
        self.assertNotIn('"raw"', PROG.read_text(), "never a raw command (fan settings are raw)")


if __name__ == "__main__":
    unittest.main()
