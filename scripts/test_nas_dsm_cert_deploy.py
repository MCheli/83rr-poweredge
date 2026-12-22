#!/usr/bin/env python3
"""Unit tests for scripts/nas-dsm-cert-deploy.py (no NAS, no cluster, no network).

    python3 -m unittest scripts/test_nas_dsm_cert_deploy.py

A fake DSM (HTTPS on two local ports, certificates from a throwaway test CA made with
openssl) answers SYNO.API.Info, SYNO.API.Auth login/logout, SYNO.Core.Certificate.CRT
list and SYNO.Core.Certificate import like DSM 7.4 does, refuses calls without the
session cookie and X-SYNO-TOKEN (error 119), and after an import serves the uploaded
certificate. A fake kubectl prints the login Secret. Every run checks that the password,
session id, SynoToken and key never reach the output.
"""

import base64
import email.parser
import email.policy
import importlib.util
import json
import os
import shutil
import ssl
import subprocess
import sys
import tempfile
import textwrap
import threading
import time
import unittest
import urllib.parse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
PROG = REPO / "scripts/nas-dsm-cert-deploy.py"
NAME = "localhost"
PASSWORD = "pw-Zq8!unique-never-print"
SID = "sid-Hk2unique-never-print"
TOKEN = "tok-Wm5unique-never-print"


def load_module():
    spec = importlib.util.spec_from_file_location("nas_dsm_cert_deploy", PROG)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def openssl(*args, cwd):
    subprocess.run(["openssl", *args], cwd=cwd, check=True, capture_output=True)


def make_pki(d):
    """Test CA plus leaf certificates (EC P-256), written into d."""
    openssl("req", "-x509", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:P-256", "-nodes",
            "-keyout", "ca.key", "-out", "ca.pem", "-days", "30", "-subj", "/CN=nas-cert test CA",
            "-addext", "basicConstraints=critical,CA:TRUE",
            "-addext", "keyUsage=critical,keyCertSign,cRLSign", cwd=d)

    def leaf(stem, name, days, key=None):
        if key is None:
            openssl("ecparam", "-name", "prime256v1", "-genkey", "-noout", "-out", f"{stem}.key", cwd=d)
            key = f"{stem}.key"
        openssl("req", "-new", "-key", key, "-out", f"{stem}.csr", "-subj", f"/CN={name}", cwd=d)
        (Path(d) / f"{stem}.ext").write_text(
            f"subjectAltName=DNS:{name}\nbasicConstraints=CA:FALSE\nkeyUsage=critical,digitalSignature\n"
            "extendedKeyUsage=serverAuth\nsubjectKeyIdentifier=hash\nauthorityKeyIdentifier=keyid\n")
        openssl("x509", "-req", "-in", f"{stem}.csr", "-CA", "ca.pem", "-CAkey", "ca.key", "-CAcreateserial",
                "-days", str(days), "-extfile", f"{stem}.ext", "-out", f"{stem}.pem", cwd=d)

    leaf("old", NAME, 20)      # what the NAS serves at first
    leaf("new", NAME, 89)      # the lineage
    leaf("later", NAME, 200)   # served, but expires after the lineage
    leaf("other", "other.test", 89)
    # A later certificate for the name from an unknown CA (self-signed): doesn't verify.
    openssl("req", "-x509", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:P-256", "-nodes",
            "-keyout", "rogue.key", "-out", "rogue.pem", "-days", "200", "-subj", f"/CN={NAME}",
            "-addext", f"subjectAltName=DNS:{NAME}", cwd=d)


def write_lineage(d, cert, key, chain="ca.pem"):
    live = Path(d) / "live" / f"{cert}-{key}"
    live.mkdir(parents=True, exist_ok=True)
    shutil.copy(Path(d) / f"{cert}.pem", live / "cert.pem")
    shutil.copy(Path(d) / chain, live / "chain.pem")
    shutil.copy(Path(d) / f"{key}.key", live / "privkey.pem")
    (live / "fullchain.pem").write_text((live / "cert.pem").read_text() + (live / "chain.pem").read_text())
    return live


class FakeDSM:
    """State shared by the two fake listeners."""

    def __init__(self, pki):
        self.pki = Path(pki)
        self.calls = []
        self.imports = []
        self.lock = threading.Lock()
        self.login_error = None
        self.import_error = None
        self.never_switch = False
        self.change_bindings = False
        self.set_served("old")
        self.certs = [
            {"id": "3CUVMN", "desc": NAME, "is_default": True, "valid_till": "Dec 30 04:02:00 2026 GMT",
             "services": [{"display_name": "DSM Desktop Service", "service": "default", "subscriber": "system"},
                          {"display_name": NAME, "service": "FQDN", "subscriber": "system"},
                          {"display_name": "Log Receiving", "service": "logcenter", "subscriber": "LogCenter"}]},
            {"id": "AbC123", "desc": "synology.me", "is_default": False, "services": []},
        ]

    def set_served(self, stem=None, certfile=None, keyfile=None):
        ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        ctx.load_cert_chain(certfile or self.pki / f"{stem}.pem", keyfile or self.pki / f"{stem}.key")
        self.ctx = ctx
        self.port_ctx = {}  # per-port override until the next change
        return ctx

    def count(self, method):
        return sum(1 for c in self.calls if c == method)


def make_handler(dsm):
    class Handler(BaseHTTPRequestHandler):
        def log_message(self, *a):
            pass

        def reply(self, obj):
            body = json.dumps(obj).encode()
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def authed(self):
            return (f"id={SID}" in (self.headers.get("Cookie") or "")
                    and self.headers.get("X-SYNO-TOKEN") == TOKEN)

        def do_GET(self):
            url = urllib.parse.urlsplit(self.path)
            q = dict(urllib.parse.parse_qsl(url.query))
            if url.path == "/webapi/query.cgi" and q.get("api") == "SYNO.API.Info":
                dsm.calls.append("info")
                return self.reply({"success": True, "data": {"SYNO.API.Auth": {"path": "entry.cgi",
                                                                               "minVersion": 1, "maxVersion": 7}}})
            self.reply({"success": False, "error": {"code": 102}})

        def do_POST(self):
            url = urllib.parse.urlsplit(self.path)
            q = dict(urllib.parse.parse_qsl(url.query))
            raw = self.rfile.read(int(self.headers.get("Content-Length", 0)))
            ctype = self.headers.get("Content-Type", "")
            if ctype.startswith("multipart/form-data"):
                msg = email.parser.BytesParser(policy=email.policy.HTTP).parsebytes(
                    f"Content-Type: {ctype}\r\n\r\n".encode() + raw)
                form = {part.get_param("name", header="content-disposition"): part.get_payload(decode=True)
                        for part in msg.iter_parts()}
            else:
                form = {k: v.encode() for k, v in urllib.parse.parse_qsl(raw.decode())}
            q.update({k: v.decode() for k, v in form.items() if k in ("api", "method", "version")})
            api, method = q.get("api"), q.get("method")
            if url.path != "/webapi/entry.cgi":
                return self.reply({"success": False, "error": {"code": 102}})
            if api == "SYNO.API.Auth" and method == "login":
                dsm.calls.append("login")
                ok = (form.get("account") == b"claude-agent" and form.get("passwd") == PASSWORD.encode()
                      and form.get("format") == b"sid" and form.get("enable_syno_token") == b"yes"
                      and "passwd" not in url.query)
                if not ok or dsm.login_error:
                    return self.reply({"success": False, "error": {"code": dsm.login_error or 400}})
                return self.reply({"success": True, "data": {"sid": SID, "synotoken": TOKEN, "did": "x"}})
            if not self.authed():
                dsm.calls.append(f"unauthed {api}.{method}")
                return self.reply({"success": False, "error": {"code": 119}})
            if api == "SYNO.API.Auth" and method == "logout":
                dsm.calls.append("logout")
                return self.reply({"success": True})
            if api == "SYNO.Core.Certificate.CRT" and method == "list":
                dsm.calls.append("list")
                return self.reply({"success": True, "data": {"certificates": dsm.certs}})
            if api == "SYNO.Core.Certificate" and method == "import":
                dsm.calls.append("import")
                dsm.imports.append(form)
                if dsm.import_error:
                    return self.reply({"success": False, "error": {"code": dsm.import_error}})
                if not dsm.never_switch:
                    d = Path(tempfile.mkdtemp(dir=dsm.pki))
                    (d / "c.pem").write_bytes(form["cert"] + form["inter_cert"])
                    (d / "k.pem").write_bytes(form["key"])
                    dsm.set_served(certfile=d / "c.pem", keyfile=d / "k.pem")
                if dsm.change_bindings:
                    dsm.certs[0]["services"] = dsm.certs[0]["services"][:1]
                return self.reply({"success": True, "data": {"restart_httpd": True}})
            self.reply({"success": False, "error": {"code": 103}})

    return Handler


class TLSServer(ThreadingHTTPServer):
    daemon_threads = True

    def __init__(self, dsm):
        self.dsm = dsm
        super().__init__(("127.0.0.1", 0), make_handler(dsm))

    def get_request(self):
        sock, addr = super().get_request()
        sock.settimeout(5)
        ctx = self.dsm.port_ctx.get(self.server_address[1], self.dsm.ctx)
        return ctx.wrap_socket(sock, server_side=True), addr


@unittest.skipUnless(shutil.which("openssl"), "needs the openssl command")
class NasDsmCertDeployTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.tmp = tempfile.mkdtemp(prefix="nas-cert-test-")
        make_pki(cls.tmp)
        cls.mod = load_module()

    @classmethod
    def tearDownClass(cls):
        shutil.rmtree(cls.tmp, ignore_errors=True)

    def setUp(self):
        self.dsm = FakeDSM(self.tmp)
        self.servers = [TLSServer(self.dsm), TLSServer(self.dsm)]
        for s in self.servers:
            threading.Thread(target=s.serve_forever, daemon=True).start()
        self.api_port = self.servers[0].server_address[1]
        self.ports = f"{self.api_port},{self.servers[1].server_address[1]}"
        self.work = Path(tempfile.mkdtemp(dir=self.tmp))
        self.kubectl_log = self.work / "kubectl.log"
        self.kubectl = self.work / "kubectl"
        # The fake Secret reaches the fake kubectl through the environment (run_prog), never a file.
        self.kubectl.write_text(textwrap.dedent(f'''\
            #!/bin/sh
            printf '%s\\n' "$*" >> {self.kubectl_log}
            [ -n "$FAKE_KUBECTL_FAIL" ] && {{ echo 'Error from server (NotFound): secrets "nas-dsm-login" not found' >&2; exit 1; }}
            printf '%s\\n' "$FAKE_SECRET_JSON"
            '''))
        self.kubectl.chmod(0o755)
        self.lineage = write_lineage(self.tmp, "new", "new")

    def tearDown(self):
        for s in self.servers:
            s.shutdown()
            s.server_close()

    def run_prog(self, *extra, lineage=None, env=None, cafile=True):
        args = [sys.executable, str(PROG), "--name", NAME, "--host", NAME, "--ports", self.ports,
                "--api-port", str(self.api_port), "--kubectl", str(self.kubectl), "--kubeconfig", "",
                "--lineage", str(lineage or self.lineage), "--wait", "3", "--poll", "0.1"]
        if cafile:
            args += ["--cafile", str(Path(self.tmp) / "ca.pem")]
        fake_secret = json.dumps({"data": {"username": base64.b64encode(b"claude-agent").decode(),
                                           "password": base64.b64encode(PASSWORD.encode()).decode()}})
        p = subprocess.run(args + list(extra), capture_output=True, text=True, timeout=60,
                           env={**os.environ, "FAKE_SECRET_JSON": fake_secret, **(env or {})})
        out = p.stdout + p.stderr
        key = (Path(self.tmp) / "new.key").read_text()
        for s in (PASSWORD, SID, TOKEN, "PRIVATE KEY", key.splitlines()[1]):
            self.assertNotIn(s, out, f"secret leaked into the output:\n{out}")
        self.assertNotIn("Traceback", out)
        return p.returncode, out

    def served_fp(self, port):
        return self.mod.fingerprint(self.mod.served_cert(NAME, port))

    def fp(self, stem):
        return self.mod.cert_facts((Path(self.tmp) / f"{stem}.pem").read_text())["sha256"]

    # -- the nightly no-op -----------------------------------------------------------
    def test_match_means_no_login(self):
        self.dsm.set_served("new")
        code, out = self.run_prog()
        self.assertEqual(code, 0, out)
        self.assertIn("nothing to do", out)
        self.assertEqual(self.dsm.calls, [])
        self.assertFalse(self.kubectl_log.exists(), "kubectl must not run when nothing changes")

    # -- the import --------------------------------------------------------------------
    def test_import_with_the_right_fields(self):
        code, out = self.run_prog()
        self.assertEqual(code, 0, out)
        self.assertEqual(self.dsm.calls, ["info", "login", "list", "import", "logout",
                                          "info", "login", "list", "logout"])
        self.assertEqual(len(self.dsm.imports), 1)
        form = self.dsm.imports[0]
        self.assertEqual(form["id"], b"3CUVMN")
        self.assertEqual(form["desc"], NAME.encode())
        self.assertEqual(form["as_default"], b"true")
        self.assertEqual(form["key"], (self.lineage / "privkey.pem").read_bytes())
        self.assertEqual(form["cert"], (self.lineage / "cert.pem").read_bytes())
        self.assertEqual(form["inter_cert"], (self.lineage / "chain.pem").read_bytes())
        for port in self.ports.split(","):
            self.assertEqual(self.served_fp(int(port)), self.fp("new"))
        self.assertIn("done: entry id 3CUVMN kept default=True", out)
        args = self.kubectl_log.read_text()
        self.assertIn("-n nas-credentials get secret nas-dsm-login -o json", args)

    def test_not_default_is_not_made_default(self):
        self.dsm.certs[0]["is_default"] = False
        code, out = self.run_prog()
        self.assertEqual(code, 0, out)
        self.assertNotIn("as_default", self.dsm.imports[0])

    def test_one_port_differs(self):
        # The API port already serves the lineage's certificate, the second port the
        # old one: that still imports, and afterwards both serve the new one.
        old = self.dsm.ctx
        self.dsm.set_served("new")
        self.dsm.port_ctx = {self.servers[1].server_address[1]: old}
        code, out = self.run_prog()
        self.assertEqual(code, 0, out)
        self.assertEqual(self.dsm.calls.count("import"), 1)
        for port in self.ports.split(","):
            self.assertEqual(self.served_fp(int(port)), self.fp("new"))

    # -- refusals and failures ---------------------------------------------------------
    def test_two_entries(self):
        self.dsm.certs.append(dict(self.dsm.certs[0], id="Dup999", is_default=False))
        code, out = self.run_prog()
        self.assertEqual(code, 5, out)
        self.assertIn("found 2", out)
        self.assertNotIn("import", self.dsm.calls)
        self.assertEqual(self.dsm.calls[-1], "logout")

    def test_zero_entries(self):
        self.dsm.certs = self.dsm.certs[1:]
        code, out = self.run_prog()
        self.assertEqual(code, 5, out)
        self.assertIn("found 0 (never creates one)", out)
        self.assertNotIn("import", self.dsm.calls)
        self.assertEqual(self.dsm.calls[-1], "logout")

    def test_login_error(self):
        self.dsm.login_error = 407
        code, out = self.run_prog()
        self.assertEqual(code, 4, out)
        self.assertIn("DSM refused the login: error 407 (IP address blocked", out)
        self.assertEqual(self.dsm.calls, ["info", "login"])

    def test_import_error(self):
        self.dsm.import_error = 5508
        code, out = self.run_prog()
        self.assertEqual(code, 5, out)
        self.assertIn("import failed: DSM error 5508", out)
        self.assertEqual(self.dsm.calls[-1], "logout")

    def test_bindings_changed(self):
        self.dsm.change_bindings = True
        code, out = self.run_prog()
        self.assertEqual(code, 7, out)
        self.assertIn("DSM entry changed by the import (services)", out)

    def test_served_certificate_never_changes(self):
        self.dsm.never_switch = True
        code, out = self.run_prog("--wait", "1")
        self.assertEqual(code, 6, out)
        self.assertIn("still doesn't serve the new certificate", out)
        self.assertEqual(self.dsm.calls.count("import"), 1)

    def test_secret_unreadable(self):
        code, out = self.run_prog(env={"FAKE_KUBECTL_FAIL": "1"})
        self.assertEqual(code, 4, out)
        self.assertIn("can't read Secret nas-credentials/nas-dsm-login: Error from server (NotFound)", out)
        self.assertEqual(self.dsm.calls, [])

    def test_served_newer_valid_is_left_alone(self):
        self.dsm.set_served("later")  # test CA, right name: verifies
        code, out = self.run_prog()
        self.assertEqual(code, 0, out)
        self.assertIn("the NAS serves a newer valid certificate that something else installed", out)
        self.assertIn("leaving it", out)
        self.assertEqual(self.dsm.calls, [])
        self.assertFalse(self.kubectl_log.exists())

    def test_served_newer_valid_check_says_so(self):
        self.dsm.set_served("later")
        code, out = self.run_prog("--check")
        self.assertEqual(code, 0, out)
        self.assertIn("check: nothing to do (leaving the newer valid certificate)", out)
        self.assertNotIn("import", self.dsm.calls)

    def test_served_newer_unverified_is_refused(self):
        self.dsm.set_served("rogue")  # later, right name, but no trusted chain
        code, out = self.run_prog()
        self.assertEqual(code, 2, out)
        self.assertIn("expires later", out)
        self.assertIn("doesn't verify", out)
        self.assertEqual(self.dsm.calls, [])

    def test_served_newer_on_one_port_older_on_the_other(self):
        old = self.dsm.ctx
        self.dsm.set_served("later")
        self.dsm.port_ctx = {self.servers[1].server_address[1]: old}
        code, out = self.run_prog()
        self.assertEqual(code, 2, out)
        self.assertIn("serve an older one", out)
        self.assertEqual(self.dsm.calls, [])

    def test_lineage_for_another_name(self):
        code, out = self.run_prog(lineage=write_lineage(self.tmp, "other", "other"))
        self.assertEqual(code, 2, out)
        self.assertIn("doesn't name localhost", out)
        self.assertEqual(self.dsm.calls, [])

    def test_key_mismatch(self):
        code, out = self.run_prog(lineage=write_lineage(self.tmp, "new", "old"))
        self.assertEqual(code, 2, out)
        self.assertIn("privkey.pem doesn't match cert.pem", out)

    def test_untrusted_chain(self):
        # Without --cafile the system store doesn't know the test CA, as with a
        # Let's Encrypt staging certificate.
        code, out = self.run_prog(cafile=False)
        self.assertEqual(code, 2, out)
        self.assertIn("doesn't chain to a trusted root", out)
        self.assertEqual(self.dsm.calls, [])

    def test_nas_unreachable(self):
        self.ports = f"{self.api_port},1"
        code, out = self.run_prog()
        self.assertEqual(code, 3, out)
        self.assertIn("NAS unreachable: localhost:1", out)

    def test_lineage_missing(self):
        code, out = self.run_prog(lineage=self.work / "nope")
        self.assertEqual(code, 2, out)
        self.assertIn("lineage file missing", out)

    def test_expired_lineage(self):
        facts = self.mod.cert_facts((Path(self.tmp) / "new.pem").read_text())
        with self.assertRaises(self.mod.Fail) as cm:
            self.mod.check_lineage(facts, NAME, now=facts["not_after"] + 1)
        self.assertEqual(cm.exception.code, 2)
        self.assertIn("expired", cm.exception.reason)
        self.mod.check_lineage(facts, NAME, now=facts["not_after"] - 1)

    def test_wildcard_covers(self):
        self.assertTrue(self.mod.covers(["*.ops.markcheli.com"], "nas.ops.markcheli.com"))
        self.assertFalse(self.mod.covers(["ops.markcheli.com"], "nas.ops.markcheli.com"))

    # -- read-only modes ---------------------------------------------------------------
    def test_check_changes_nothing(self):
        code, out = self.run_prog("--check")
        self.assertEqual(code, 0, out)
        self.assertIn("would import the lineage over id 3CUVMN (as_default=True)", out)
        self.assertIn("services: DSM Desktop Service [system/default], Log Receiving [LogCenter/logcenter], "
                      "localhost [system/FQDN]", out)
        self.assertEqual(self.dsm.calls, ["info", "login", "list", "logout"])

    def test_check_when_matching_still_lists(self):
        self.dsm.set_served("new")
        code, out = self.run_prog("--check")
        self.assertEqual(code, 0, out)
        self.assertIn("check: nothing to do", out)
        self.assertEqual(self.dsm.calls, ["info", "login", "list", "logout"])

    def test_compare_only_never_logs_in(self):
        code, out = self.run_prog("--compare-only")
        self.assertEqual(code, 0, out)
        self.assertIn("compare only: would import", out)
        self.assertEqual(self.dsm.calls, [])
        self.assertFalse(self.kubectl_log.exists())


if __name__ == "__main__":
    unittest.main()
