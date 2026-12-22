#!/usr/bin/env python3
"""Unit tests for scripts/renew-letsencrypt-certs.sh's failure handling (no certbot, no cluster).

    python3 -m unittest scripts/test_renew_letsencrypt.py

The script runs from a throwaway PROJECT_ROOT (its scripts/ is this repo's) with a fake
certbot on PATH, LETSENCRYPT_DIR in a temp folder, HOME there too (so kubectl finds no
kubeconfig and the edge step is skipped) and OPENSEARCH_URL at a local listener that
records the docs. Checks: one renew_failed doc per failed run (the old EXIT+ERR trap
posted two), the certificates are still copied when certbot fails for one lineage, a
NAS deploy failure fails the run with its reason and no renew_completed heartbeat.
"""

import json
import os
import shutil
import subprocess
import tempfile
import threading
import unittest
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
SCRIPT = REPO / "scripts/renew-letsencrypt-certs.sh"
PEM = "-----BEGIN CERTIFICATE-----\nZmFrZQ==\n-----END CERTIFICATE-----\n"


class Recorder(BaseHTTPRequestHandler):
    docs = []

    def log_message(self, *a):
        pass

    def do_POST(self):
        body = self.rfile.read(int(self.headers.get("Content-Length", 0)))
        Recorder.docs.append(json.loads(body))
        self.send_response(201)
        self.send_header("Content-Length", "2")
        self.end_headers()
        self.wfile.write(b"{}")


class RenewScriptTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.server = ThreadingHTTPServer(("127.0.0.1", 0), Recorder)
        threading.Thread(target=cls.server.serve_forever, daemon=True).start()

    @classmethod
    def tearDownClass(cls):
        cls.server.shutdown()
        cls.server.server_close()

    def setUp(self):
        Recorder.docs = []
        self.tmp = Path(tempfile.mkdtemp(prefix="renew-test-"))
        self.root = self.tmp / "root"
        (self.root / "infrastructure/nginx/certs").mkdir(parents=True)
        (self.root / "scripts").symlink_to(REPO / "scripts")
        self.le = self.tmp / "le"
        self.bin = self.tmp / "bin"
        self.bin.mkdir()
        (self.bin / "certbot").write_text('#!/bin/sh\necho "certbot $*" >> "$FAKE_CERTBOT_LOG"\nexit "${FAKE_CERTBOT_RC:-0}"\n')
        (self.bin / "certbot").chmod(0o755)
        self.lineage("ops.markcheli.com")
        self.lineage("status.markcheli.com")

    def tearDown(self):
        shutil.rmtree(self.tmp, ignore_errors=True)

    def lineage(self, name, files=("fullchain", "privkey")):
        live = self.le / "config/live" / name
        live.mkdir(parents=True, exist_ok=True)
        for f in files:
            (live / f"{f}.pem").write_text(PEM if f != "privkey" else "fake key\n")

    def run_script(self, certbot_rc=0):
        env = {"PATH": f"{self.bin}:/usr/bin:/bin", "HOME": str(self.tmp), "PROJECT_ROOT": str(self.root),
               "LETSENCRYPT_DIR": str(self.le), "OPENSEARCH_URL": f"http://127.0.0.1:{self.server.server_address[1]}",
               "FAKE_CERTBOT_RC": str(certbot_rc), "FAKE_CERTBOT_LOG": str(self.tmp / "certbot.log")}
        p = subprocess.run(["bash", str(SCRIPT)], env=env, capture_output=True, text=True, timeout=60)
        return p.returncode, p.stdout + p.stderr

    def events(self, kind):
        return [d for d in Recorder.docs if d.get("event_type") == kind]

    def copied(self):
        return (self.root / "infrastructure/nginx/certs/letsencrypt-ops-markcheli.crt").is_file() and \
               (self.root / "infrastructure/nginx/certs/letsencrypt-status.crt").is_file()

    def test_success_posts_only_the_heartbeat(self):
        code, out = self.run_script()
        self.assertEqual(code, 0, out)
        self.assertTrue(self.copied())
        self.assertEqual(len(self.events("renew_completed")), 1)
        self.assertEqual(self.events("renew_failed"), [])
        self.assertNotIn("NAS", out)  # no NAS lineage: the deploy step doesn't run

    def test_certbot_failure_still_loads_the_others(self):
        code, out = self.run_script(certbot_rc=1)
        self.assertEqual(code, 1, out)
        self.assertTrue(self.copied(), "a failed lineage must not stop the copies")
        failed = self.events("renew_failed")
        self.assertEqual(len(failed), 1, Recorder.docs)
        self.assertIn("certbot renew exited 1", failed[0]["msg"])
        self.assertEqual(self.events("renew_completed"), [])

    def test_nas_failure_fails_the_run_after_the_copies(self):
        self.lineage("nas.ops.markcheli.com", files=("cert",))  # chain.pem and privkey.pem missing
        code, out = self.run_script()
        self.assertEqual(code, 1, out)
        self.assertTrue(self.copied())
        failed = self.events("renew_failed")
        self.assertEqual(len(failed), 1, Recorder.docs)
        self.assertIn("NAS certificate deploy (nas-dsm-cert-deploy.py) exited 2: nas-cert: FAILED (exit 2): "
                      "lineage file missing", failed[0]["msg"])
        self.assertEqual(self.events("renew_completed"), [])

    def test_both_fail_one_doc_with_both_reasons(self):
        self.lineage("nas.ops.markcheli.com", files=("cert",))
        code, out = self.run_script(certbot_rc=1)
        self.assertEqual(code, 1, out)
        failed = self.events("renew_failed")
        self.assertEqual(len(failed), 1, Recorder.docs)
        self.assertIn("certbot renew exited 1", failed[0]["msg"])
        self.assertIn("NAS certificate deploy", failed[0]["msg"])

    def test_copy_failure_posts_once_with_the_step(self):
        shutil.rmtree(self.le / "config/live/ops.markcheli.com")
        code, out = self.run_script()
        self.assertNotEqual(code, 0, out)
        failed = self.events("renew_failed")
        self.assertEqual(len(failed), 1, Recorder.docs)
        self.assertIn("step copy the certificates failed", failed[0]["msg"])
        self.assertEqual(self.events("renew_completed"), [])


if __name__ == "__main__":
    unittest.main()
