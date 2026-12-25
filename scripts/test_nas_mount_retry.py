#!/usr/bin/env python3
"""Unit tests for infrastructure/host-apply/managed/bin/nas-mount-retry (no root, no NAS).

    python3 -m unittest scripts/test_nas_mount_retry.py

A fake systemctl answers `show -P LoadState|Where|What` and records every call;
its `start` appends the mount to a fake mount table (or doesn't, when the test
says the mount fails). "The NAS" is a TCP listener on 127.0.0.1.
"""

import os
import shutil
import socket
import subprocess
import tempfile
import textwrap
import time
import unittest
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
PROG = REPO / "infrastructure/host-apply/managed/bin/nas-mount-retry"

FAKE_SYSTEMCTL = textwrap.dedent('''\
    #!/bin/bash
    d="$(dirname "$0")"
    echo "$*" >>"$d/calls"
    case "$1 $2 $3" in
        "show -P LoadState") cat "$d/loadstate" ;;
        "show -P Where") echo /mnt/nas ;;
        "show -P What") cat "$d/what" ;;
    esac
    if [[ "$1" == start && ! -e "$d/mount-fails" ]]; then
        echo "$(cat "$d/what") /mnt/nas cifs rw 0 0" >>"$d/mounts"
    fi
    exit 0
''')


class NasMountRetryTest(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp(prefix="nas-mount-retry-test-"))
        self.addCleanup(shutil.rmtree, self.tmp)
        self.systemctl = self.tmp / "systemctl"
        self.systemctl.write_text(FAKE_SYSTEMCTL)
        self.systemctl.chmod(0o755)
        (self.tmp / "loadstate").write_text("loaded\n")
        self.mounts = self.tmp / "mounts"
        self.mounts.write_text("/dev/sda1 / ext4 rw 0 0\n")
        self.stamp = self.tmp / "pre-shutdown.done"
        self.state = self.tmp / "state"
        # The "NAS": a listener on a free port.
        self.nas = socket.socket()
        self.nas.bind(("127.0.0.1", 0))
        self.nas.listen(8)
        self.addCleanup(self.nas.close)
        self.port = self.nas.getsockname()[1]
        self.set_what("//127.0.0.1/Performance")

    def set_what(self, what):
        (self.tmp / "what").write_text(what + "\n")

    def run_prog(self, *extra, port=None):
        args = [str(PROG), "--systemctl", str(self.systemctl), "--mounts", str(self.mounts),
                "--stamp", str(self.stamp), "--state-dir", str(self.state),
                "--port", str(port or self.port), "--probe-timeout", "2", *extra]
        return subprocess.run(args, capture_output=True, text=True, timeout=30)

    def calls(self):
        p = self.tmp / "calls"
        return p.read_text().splitlines() if p.exists() else []

    def started(self):
        return [c for c in self.calls() if c.startswith("start ")]

    def closed_port(self):
        s = socket.socket()
        s.bind(("127.0.0.1", 0))
        port = s.getsockname()[1]
        s.close()  # nothing listens there any more
        return port

    def test_already_mounted_does_nothing(self):
        self.mounts.write_text("//127.0.0.1/Performance /mnt/nas cifs rw 0 0\n")
        r = self.run_prog()
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(r.stdout, "")
        self.assertEqual(self.started(), [])

    def test_nas_back_mounts_it(self):
        r = self.run_prog()
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertEqual(self.started(), ["start mnt-nas.mount"])
        self.assertIn("reset-failed mnt-nas.mount", self.calls())
        self.assertIn("/mnt/nas mounted again", r.stdout)

    def test_nas_down_waits_quietly(self):
        port = self.closed_port()
        r1 = self.run_prog(port=port)
        r2 = self.run_prog(port=port)
        self.assertEqual((r1.returncode, r2.returncode), (0, 0))
        self.assertEqual(self.started(), [])
        self.assertIn("does not answer", r1.stdout)
        self.assertEqual(r2.stdout, "", "logs only when the NAS first stops answering")
        # Back up: mounts, and the "down" note is cleared for next time.
        r3 = self.run_prog()
        self.assertEqual(r3.returncode, 0)
        self.assertEqual(self.started(), ["start mnt-nas.mount"])
        self.assertFalse((self.state / "down").exists())

    def test_mount_fails_although_nas_answers(self):
        (self.tmp / "mount-fails").touch()
        r = self.run_prog()
        self.assertEqual(r.returncode, 1)
        self.assertIn("did not mount", r.stdout)

    def test_fresh_ups_shutdown_stamp_skips(self):
        self.stamp.touch()
        r = self.run_prog()
        self.assertEqual(r.returncode, 0)
        self.assertEqual(self.started(), [])
        self.assertIn("UPS shutdown unmounted it", r.stdout)

    def test_old_stamp_is_ignored(self):
        self.stamp.touch()
        old = time.time() - 3600
        os.utime(self.stamp, (old, old))
        r = self.run_prog()
        self.assertEqual(r.returncode, 0)
        self.assertEqual(self.started(), ["start mnt-nas.mount"])

    def test_unit_not_loaded(self):
        (self.tmp / "loadstate").write_text("not-found\n")
        r = self.run_prog()
        self.assertEqual(r.returncode, 1)
        self.assertIn("not loaded", r.stdout)
        self.assertEqual(self.started(), [])

    def test_non_cifs_what_refused(self):
        self.set_what("/dev/sdz1")
        r = self.run_prog()
        self.assertEqual(r.returncode, 1)
        self.assertEqual(self.started(), [])

    def test_usage(self):
        for args in (["--unit"], ["--unit", "mnt-nas.service"], ["--port", "x"], ["--bogus", "1"]):
            r = subprocess.run([str(PROG), *args], capture_output=True, text=True, timeout=10)
            self.assertEqual(r.returncode, 2, args)

    def test_units_point_at_the_installed_program(self):
        svc = (REPO / "infrastructure/host-apply/managed/systemd/nas-mount-retry.service").read_text()
        self.assertIn("ExecStart=/usr/local/lib/host-apply/bin/nas-mount-retry --unit mnt-nas.mount", svc)
        enable = (REPO / "infrastructure/host-apply/managed/systemd-enable.txt").read_text().split()
        self.assertIn("nas-mount-retry.timer", enable)
        self.assertNotIn("nas-mount-retry.service", enable)


if __name__ == "__main__":
    unittest.main()
