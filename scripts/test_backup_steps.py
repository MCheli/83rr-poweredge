#!/usr/bin/env python3
"""Unit tests for scripts/lib/backup-steps.sh (backup.sh's readable step record, Tasks #457).

    python3 -m unittest scripts/test_backup_steps.py

Each test runs a small bash script that sources the library the way backup.sh
does (set -euo pipefail, record_failure, step_begin/step_end), with the status
directory in a temp dir and OpenSearch replaced by a local HTTP server that
keeps the posted doc. Needs bash and jq (both on the server and ubuntu-latest).
"""

import http.server
import json
import os
import shutil
import stat
import subprocess
import tempfile
import textwrap
import threading
import unittest
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
LIB = REPO / "scripts/lib/backup-steps.sh"

PRELUDE = textwrap.dedent('''\
    set -euo pipefail
    BACKUP_FAILURES=0
    FAILED_ITEMS=""
    record_failure() {
        BACKUP_FAILURES=$((BACKUP_FAILURES + 1))
        FAILED_ITEMS="${FAILED_ITEMS}"$'\\n'"  - $1"
    }
    source "$LIB"
''')


class _Capture(http.server.BaseHTTPRequestHandler):
    docs = []

    def do_POST(self):
        body = self.rfile.read(int(self.headers.get("Content-Length", 0)))
        type(self).docs.append((self.path, json.loads(body)))
        self.send_response(201)
        self.end_headers()
        self.wfile.write(b"{}")

    def log_message(self, *args):
        pass


@unittest.skipUnless(shutil.which("jq") and shutil.which("bash"), "needs bash and jq")
class BackupStepsTest(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp(prefix="backup-steps-test-"))
        self.addCleanup(shutil.rmtree, self.tmp)
        self.status = self.tmp / "status"
        _Capture.docs = []
        self.server = http.server.HTTPServer(("127.0.0.1", 0), _Capture)
        threading.Thread(target=self.server.serve_forever, daemon=True).start()
        self.addCleanup(self.server.server_close)
        self.addCleanup(self.server.shutdown)

    def run_bash(self, body, extra_env=None):
        env = dict(os.environ, LIB=str(LIB), BACKUP_STATUS_DIR=str(self.status),
                   BACKUP_STEPS_OPENSEARCH=f"http://127.0.0.1:{self.server.server_port}")
        env.update(extra_env or {})
        return subprocess.run(["bash", "-c", PRELUDE + textwrap.dedent(body)],
                              env=env, capture_output=True, text=True, timeout=60)

    def lines(self):
        return (self.status / "backup-steps.log").read_text().splitlines()

    def test_ok_run(self):
        r = self.run_bash('''
            steps_init nightly
            step_begin "Seafile DB dump"; true || record_failure "Seafile DB dump"; step_end
            step_begin "k3s volumes"; true; step_end
        ''')
        self.assertEqual(r.returncode, 0, r.stderr)
        lines = self.lines()
        self.assertEqual(len(lines), 4)
        self.assertIn("step=START result=ok mode=nightly", lines[0])
        self.assertIn('step="Seafile DB dump" result=ok', lines[1])
        self.assertIn("step=END result=ok exit=0", lines[3])
        self.assertEqual(self.status.stat().st_mode & 0o777, 0o755)
        self.assertEqual(stat.S_IMODE((self.status / "backup-steps.log").stat().st_mode), 0o644)
        self.assertEqual(len(_Capture.docs), 1)
        path, doc = _Capture.docs[0]
        self.assertTrue(path.startswith("/logs-homelab-") and path.endswith("/_doc"))
        self.assertEqual(doc["container_name"], "backup-run")
        self.assertEqual(doc["event_type"], "backup_run")
        self.assertEqual(doc["result"], "ok")
        self.assertEqual(doc["level"], "INFO")
        self.assertEqual(doc["failed_steps"], [])
        self.assertEqual(doc["errors"], [])

    def test_failed_steps_are_named_with_their_messages(self):
        r = self.run_bash('''
            steps_init nightly
            step_begin "Tasks DB dump"; false || record_failure "Tasks DB dump"; step_end
            step_begin "k3s volumes"
            record_failure "k3s volume asa/asa-data (rsync exit 23)"
            record_failure 'k3s volume plex/plex-config "x" (rsync exit 12)'
            step_end
            step_begin "Cleanup"; true; step_end
            exit 1
        ''')
        self.assertEqual(r.returncode, 1, r.stderr)
        lines = self.lines()
        self.assertIn('step="Tasks DB dump" result=failed', lines[1])
        self.assertIn('error="Tasks DB dump"', lines[1])
        self.assertIn('step="k3s volumes" result=failed', lines[2])
        self.assertIn("asa/asa-data (rsync exit 23); k3s volume plex/plex-config 'x' (rsync exit 12)", lines[2])
        self.assertIn('step="Cleanup" result=ok', lines[3])
        self.assertIn('step=END result=failed exit=1', lines[4])
        self.assertIn('failures=3 failed_steps="Tasks DB dump,k3s volumes"', lines[4])
        doc = _Capture.docs[0][1]
        self.assertEqual(doc["result"], "failed")
        self.assertEqual(doc["level"], "WARNING")
        self.assertEqual(doc["exit_code"], 1)
        self.assertEqual(doc["failures"], 3)
        self.assertEqual(doc["failed_steps"], ["Tasks DB dump", "k3s volumes"])
        self.assertEqual(len(doc["errors"]), 3)
        self.assertTrue(doc["errors"][1].startswith("k3s volumes: k3s volume asa/asa-data"))

    def test_abort_inside_a_step_is_recorded(self):
        r = self.run_bash('''
            steps_init nightly
            step_begin "Docker volumes"; ( exit 7 ); step_end
            step_begin "never reached"; step_end
        ''')
        self.assertEqual(r.returncode, 7, r.stderr)
        lines = self.lines()
        self.assertEqual(len(lines), 3)
        self.assertIn('step="Docker volumes" result=aborted', lines[1])
        self.assertIn("exit=7", lines[1])
        self.assertIn('step=END result=failed exit=7 secs=', lines[2])
        self.assertIn('failed_steps="Docker volumes"', lines[2])
        self.assertEqual(_Capture.docs[0][1]["failed_steps"], ["Docker volumes"])

    def test_without_init_nothing_is_written(self):
        r = self.run_bash('''
            step_begin "NAS mount"; true; step_end
        ''')
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertFalse(self.status.exists())
        self.assertEqual(_Capture.docs, [])

    def test_unreachable_opensearch_and_unwritable_dir_never_fail_the_run(self):
        blocker = self.tmp / "file"
        blocker.write_text("")
        r = self.run_bash('''
            steps_init nightly
            step_begin "NAS mount"; true; step_end
        ''', {"BACKUP_STATUS_DIR": str(blocker / "sub"), "BACKUP_STEPS_OPENSEARCH": "http://127.0.0.1:9"})
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn("not sent", r.stdout)

    def test_log_is_trimmed(self):
        r = self.run_bash('''
            for i in 1 2 3; do
                ( steps_init nightly; step_begin "s$i"; true; step_end )
            done
        ''', {"BACKUP_STEPS_KEEP_LINES": "5"})
        self.assertEqual(r.returncode, 0, r.stderr)
        lines = self.lines()
        self.assertEqual(len(lines), 5)
        self.assertIn("step=END", lines[-1])
        self.assertEqual(stat.S_IMODE((self.status / "backup-steps.log").stat().st_mode), 0o644)


if __name__ == "__main__":
    unittest.main()
