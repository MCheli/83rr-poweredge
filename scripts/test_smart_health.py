#!/usr/bin/env python3
"""Unit tests for infrastructure/host-apply/managed/bin/smart-health (no root, no disks).

    python3 -m unittest scripts/test_smart_health.py

A fake smartctl (first argument --smartctl) answers with JSON shaped like
smartctl 7.4's --json output; the disk's behaviour is picked by its path.
"""

import os
import shutil
import subprocess
import sys
import tempfile
import textwrap
import unittest
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
PROG = REPO / "infrastructure/host-apply/managed/bin/smart-health"

FAKE_SMARTCTL = textwrap.dedent('''\
    #!/usr/bin/env python3
    import json, os, sys
    path = sys.argv[-1]
    name = os.path.basename(path)
    if name.startswith("missing"):
        print(json.dumps({"smartctl": {"exit_status": 2, "messages": [
            {"string": "Smartctl open device: " + path + " failed: No such device", "severity": "error"}]}}))
        sys.exit(2)
    failing = name.startswith("failing")
    attrs = [{"id": 5, "raw": {"value": 3 if failing else 0}}, {"id": 9, "raw": {"value": 7000}},
             {"id": 197, "raw": {"value": 0}}, {"id": 198, "raw": {"value": 0}}]
    if not name.startswith("noid187"):
        attrs.append({"id": 187, "raw": {"value": 0}})
    print(json.dumps({
        "smartctl": {"exit_status": 8 if failing else 0},
        "model_name": "Model \\"X\\"", "serial_number": "SN-" + name,
        "smart_status": {"passed": not failing},
        "temperature": {"current": 31},
        "ata_smart_attributes": {"table": attrs},
    }))
    sys.exit(8 if failing else 0)
''')


class SmartHealthTest(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp(prefix="smart-health-test-"))
        self.addCleanup(shutil.rmtree, self.tmp)
        self.fake = self.tmp / "smartctl"
        self.fake.write_text(FAKE_SMARTCTL)
        self.fake.chmod(0o755)
        self.out = self.tmp / "textfile"
        self.out.mkdir()

    def run_check(self, *devices, expect=None):
        args = [sys.executable, str(PROG), "--smartctl", str(self.fake), "--textfile-dir", str(self.out)]
        for d in devices:
            args += ["--device", d]
        args += ["--expect", str(expect if expect is not None else len(devices))]
        return subprocess.run(args, capture_output=True, text=True)

    def prom(self):
        return (self.out / "smart-health.prom").read_text()

    def test_all_healthy(self):
        r = self.run_check("/dev/disk/by-id/a:sat", "/dev/disk/by-id/noid187-b:megaraid,1")
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        p = self.prom()
        self.assertIn('homelab_smart_read_ok{device="a",type="sat",model="Model \\"X\\"",serial="SN-a"} 1', p)
        self.assertIn('homelab_smart_health_passed{device="noid187-b",type="megaraid,1",', p)
        self.assertIn('homelab_smart_attribute_raw{device="a",type="sat",model="Model \\"X\\"",serial="SN-a",id="187"} 0', p)
        self.assertNotIn('serial="SN-noid187-b",id="187"', p, "absent attributes are not invented")
        self.assertNotIn('id="9"', p, "only 5, 187, 197, 198")
        self.assertIn("homelab_smart_temperature_celsius{", p)
        self.assertIn("homelab_smart_disks_found 2\n", p)
        self.assertIn("homelab_smart_disks_expected 2\n", p)
        self.assertEqual(sorted(os.listdir(self.out)), ["smart-health.prom"], "no temp file left")
        self.assertEqual(os.stat(self.out / "smart-health.prom").st_mode & 0o777, 0o644)

    def test_failing_disk_exits_nonzero(self):
        r = self.run_check("/dev/disk/by-id/a:sat", "/dev/disk/by-id/failing-c:sat")
        self.assertEqual(r.returncode, 1)
        p = self.prom()
        self.assertIn('homelab_smart_health_passed{device="failing-c",type="sat",model="Model \\"X\\"",serial="SN-failing-c"} 0', p)
        self.assertIn('homelab_smart_read_ok{device="failing-c",type="sat",model="Model \\"X\\"",serial="SN-failing-c"} 1', p)
        self.assertIn('serial="SN-failing-c",id="5"} 3', p)
        self.assertIn("not PASSED", r.stderr)

    def test_unreadable_disk_and_too_few(self):
        r = self.run_check("/dev/disk/by-id/a:sat", "/dev/disk/by-id/missing-d:sat", expect=8)
        self.assertEqual(r.returncode, 1)
        p = self.prom()
        self.assertIn('homelab_smart_read_ok{device="missing-d",type="sat",model="",serial=""} 0', p)
        self.assertIn("homelab_smart_disks_found 1\n", p)
        self.assertIn("1 of 8 disks read", r.stderr)

    def test_unwritable_dir_fails(self):
        r = subprocess.run([sys.executable, str(PROG), "--smartctl", str(self.fake), "--textfile-dir",
                            str(self.tmp / "nope"), "--device", "/dev/x:sat", "--expect", "1"],
                           capture_output=True, text=True)
        self.assertEqual(r.returncode, 1)
        self.assertIn("could not write", r.stderr)

    def test_default_device_list_is_the_eight_disks(self):
        src = PROG.read_text()
        self.assertEqual(src.count('", "sat"),'), 6)
        self.assertEqual(src.count('(H330_VD, "megaraid,'), 2)


if __name__ == "__main__":
    unittest.main()
