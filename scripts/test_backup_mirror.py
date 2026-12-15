#!/usr/bin/env python3
"""Unit tests for scripts/lib/backup-mirror.sh (backup.sh's mirror_rsync: one retry
after a NAS hiccup, the 2026-12-15 asa/asa-data rsync exit 11).

    python3 -m unittest scripts/test_backup_mirror.py

Each test runs a small bash script that sources the library under
set -euo pipefail, with safe_rsync, mountpoint and sudo replaced by fakes that
log their calls: safe_rsync exits with the next code from RSYNC_CODES, and
mountpoint answers from MOUNTED (a file: its content "1" = mounted). A further
test checks that backup.sh's three mirrors all go through mirror_rsync.
"""

import os
import re
import shutil
import subprocess
import tempfile
import textwrap
import unittest
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
LIB = REPO / "scripts/lib/backup-mirror.sh"
BACKUP = REPO / "scripts/backup.sh"

PRELUDE = textwrap.dedent('''\
    set -euo pipefail
    log()   { echo "LOG $1"; }
    error() { echo "ERROR $1"; }
    calls="$WORK/calls"; : > "$calls"
    read -r -a codes <<< "$RSYNC_CODES"
    n=0
    safe_rsync() {
        echo "rsync $*" >> "$calls"
        local c="${codes[$n]:-0}"; n=$((n + 1)); return "$c"
    }
    mountpoint() { echo "mountpoint $*" >> "$calls"; [[ "$(cat "$WORK/mounted")" == 1 ]]; }
    sleep() { echo "sleep $*" >> "$calls"; }
    sudo() {
        echo "sudo $*" >> "$calls"
        [[ "$1 $2" == "mount $NAS_MOUNT" ]] && cat "$WORK/mount_result" > "$WORK/mounted"
        return 0
    }
    source "$LIB"
''')


@unittest.skipUnless(shutil.which("bash"), "needs bash")
class MirrorRsyncTest(unittest.TestCase):
    def setUp(self):
        self.work = Path(tempfile.mkdtemp(prefix="backup-mirror-test-"))
        self.addCleanup(shutil.rmtree, self.work)

    def run_bash(self, codes, mounted=True, mount_works=True):
        (self.work / "mounted").write_text("1" if mounted else "0")
        (self.work / "mount_result").write_text("1" if mount_works else "0")
        body = '''
            if mirror_rsync "k3s volume asa/asa-data" sudo rsync -aL --delete /src/ /dst/; then
                echo "RESULT ok rc=$MIRROR_RC"
            else
                echo "RESULT failed rc=$MIRROR_RC"
            fi
        '''
        env = dict(os.environ, LIB=str(LIB), WORK=str(self.work), RSYNC_CODES=codes,
                   NAS_MOUNT="/mnt/nas", BACKUP_RETRY_DELAY="7")
        r = subprocess.run(["bash", "-c", PRELUDE + textwrap.dedent(body)],
                           env=env, capture_output=True, text=True, timeout=30)
        self.assertEqual(r.returncode, 0, r.stderr)
        calls = (self.work / "calls").read_text().splitlines()
        return r.stdout, calls

    def rsyncs(self, calls):
        return [c for c in calls if c.startswith("rsync ")]

    def test_success_runs_once(self):
        out, calls = self.run_bash("0")
        self.assertIn("RESULT ok rc=0", out)
        self.assertEqual(self.rsyncs(calls), ["rsync sudo rsync -aL --delete /src/ /dst/"])
        self.assertNotIn("sleep 7", calls)

    def test_vanished_files_24_is_success_without_retry(self):
        out, calls = self.run_bash("24")
        self.assertIn("RESULT ok rc=24", out)
        self.assertEqual(len(self.rsyncs(calls)), 1)

    def test_smb_drop_is_retried_and_succeeds(self):
        # The 2026-12-15 case: "Host is down (112)", rsync exit 11, then fine.
        out, calls = self.run_bash("11 0")
        self.assertIn("RESULT ok rc=0", out)
        self.assertIn("LOG   Retrying k3s volume asa/asa-data in 7s (rsync exit 11)...", out)
        self.assertEqual(len(self.rsyncs(calls)), 2)
        # waits, then checks the mount, then retries the same command
        self.assertEqual(calls[1:4], ["sleep 7", "mountpoint -q /mnt/nas",
                                      "rsync sudo rsync -aL --delete /src/ /dst/"])
        self.assertFalse(any(c.startswith("sudo mount") for c in calls))

    def test_retry_24_is_success(self):
        out, _ = self.run_bash("11 24")
        self.assertIn("RESULT ok rc=24", out)

    def test_two_failures_fail_with_the_last_code(self):
        out, calls = self.run_bash("11 23")
        self.assertIn("RESULT failed rc=23", out)
        self.assertEqual(len(self.rsyncs(calls)), 2)

    def test_lost_mount_is_remounted_before_the_retry(self):
        out, calls = self.run_bash("11 0", mounted=False, mount_works=True)
        self.assertIn("RESULT ok rc=0", out)
        self.assertIn("sudo mount /mnt/nas", calls)
        self.assertLess(calls.index("sudo mount /mnt/nas"), len(calls) - 1)
        self.assertEqual(len(self.rsyncs(calls)), 2)

    def test_no_retry_into_an_unmounted_mount_point(self):
        # mount fails: the retry would write to the local disk under /mnt/nas.
        out, calls = self.run_bash("11 0", mounted=False, mount_works=False)
        self.assertIn("RESULT failed rc=11", out)
        self.assertIn("ERROR NAS still not mounted: no retry for k3s volume asa/asa-data", out)
        self.assertEqual(len(self.rsyncs(calls)), 1)


class BackupUsesMirrorRsyncTest(unittest.TestCase):
    def test_every_mirror_goes_through_mirror_rsync(self):
        src = BACKUP.read_text()
        self.assertIn('/lib/backup-mirror.sh"', src)
        for fn in ("backup_k3s_volumes", "backup_docker_volumes", "backup_ai_context"):
            m = re.search(r"^%s\(\) \{\n(.*?)^\}" % fn, src, re.S | re.M)
            self.assertIsNotNone(m, fn)
            body = m.group(1)
            self.assertIn("mirror_rsync ", body, fn)
            # no bare single-shot rsync left beside it
            self.assertNotRegex(body, r"^\s*safe_rsync ", fn)

    def test_sudo_rsync_keeps_the_sudoers_leading_args(self):
        # /etc/sudoers.d/backup allows `/usr/bin/rsync -aL --delete *` only.
        src = BACKUP.read_text()
        self.assertIn("sudo rsync -aL --delete --safe-links --exclude 'steamapps/compatdata'", src)


if __name__ == "__main__":
    unittest.main()
