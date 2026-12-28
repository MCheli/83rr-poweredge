#!/usr/bin/env python3
"""Unit tests for host-apply's nas-ups-poweroff and nut-pre-shutdown (no NAS, no root).

    python3 -m unittest scripts/test_nas_ups_poweroff.py

A fake DSM (HTTPS on 127.0.0.1, throwaway CA) answers like DSM 7.4 does and records every
call; fake upsc, kubectl, curl and /proc stand in for the server. The point of most tests:
the power-off is sent only when the UPS is on battery, at most once per outage, never by
--check, and every failure ends quickly and says so.
"""

import base64
import json
import os
import re
import shutil
import ssl
import subprocess
import sys
import tempfile
import threading
import time
import unittest
import urllib.parse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
MANAGED = REPO / "infrastructure/host-apply/managed"
PROG = MANAGED / "bin/nas-ups-poweroff"
PRE = MANAGED / "bin/nut-pre-shutdown"
NAME = "nas.test"
PASSWORD, SID, TOKEN = "pw-Zq8!never-print", "sid-Hk2-never-print", "tok-Wm5-never-print"
NTFY_TOKEN = "tk_never_print"
SECRETS = (PASSWORD, SID, TOKEN, NTFY_TOKEN)


def openssl(*args, cwd):
    subprocess.run(["openssl", *args], cwd=cwd, check=True, capture_output=True)


def make_pki(d):
    openssl("req", "-x509", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:P-256", "-nodes",
            "-keyout", "ca.key", "-out", "ca.pem", "-days", "30", "-subj", "/CN=test CA",
            "-addext", "basicConstraints=critical,CA:TRUE",
            "-addext", "keyUsage=critical,keyCertSign,cRLSign", cwd=d)
    for stem, name in (("nas", NAME), ("other", "other.test")):
        openssl("req", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:P-256", "-nodes",
                "-keyout", f"{stem}.key", "-out", f"{stem}.csr", "-subj", f"/CN={name}", cwd=d)
        (Path(d) / f"{stem}.ext").write_text(
            f"subjectAltName=DNS:{name}\nbasicConstraints=CA:FALSE\nkeyUsage=critical,digitalSignature\n"
            "extendedKeyUsage=serverAuth\nsubjectKeyIdentifier=hash\nauthorityKeyIdentifier=keyid\n")
        openssl("x509", "-req", "-in", f"{stem}.csr", "-CA", "ca.pem", "-CAkey", "ca.key", "-CAcreateserial",
                "-days", "20", "-extfile", f"{stem}.ext", "-out", f"{stem}.pem", cwd=d)


class FakeDSM:
    def __init__(self):
        self.calls = []            # (api, method, params)
        self.info = {"SYNO.API.Auth": {"path": "entry.cgi", "minVersion": 1, "maxVersion": 7},
                     "SYNO.Core.System": {"path": "entry.cgi", "minVersion": 1, "maxVersion": 3}}
        self.login_error = None
        self.shutdown_errors = []  # one `error` object per refused call, in order
        self.power = {"rc_power_config": True, "wol1": True, "wol2": True}
        self.on_shutdown = lambda: None
        self.hang = self.drop = False

    def shutdowns(self):
        return [p for a, m, p in self.calls if m == "shutdown"]


def make_handler(dsm):
    class Handler(BaseHTTPRequestHandler):
        def log_message(self, *a):
            pass

        def reply(self, data=None, error=None):
            body = json.dumps({"success": error is None, **({"error": error} if error else {"data": data or {}})}).encode()
            self.send_response(200)
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def do_POST(self):
            assert self.path == "/webapi/entry.cgi", "no parameter may travel in the URL"
            body = self.rfile.read(int(self.headers["Content-Length"])).decode()
            p = dict(urllib.parse.parse_qsl(body))
            api, method = p.pop("api"), p.pop("method")
            dsm.calls.append((api, method, p))
            if dsm.hang:
                time.sleep(5)
                return
            if api == "SYNO.API.Info":
                return self.reply(dsm.info)
            if method == "login":
                if dsm.login_error:
                    return self.reply(error={"code": dsm.login_error})
                ok = p["account"] == "claude-agent" and p["passwd"] == PASSWORD
                return self.reply({"sid": SID, "synotoken": TOKEN}) if ok else self.reply(error={"code": 400})
            if f"id={SID}" not in (self.headers.get("Cookie") or "") or self.headers.get("X-SYNO-TOKEN") != TOKEN:
                return self.reply(error={"code": 119})
            if method == "shutdown":
                if dsm.shutdown_errors:
                    return self.reply(error=dsm.shutdown_errors.pop(0))
                dsm.on_shutdown()
                if dsm.drop:
                    self.close_connection = True
                    return
            if api == "SYNO.Core.Hardware.PowerRecovery":
                return self.reply(dsm.power)
            self.reply()

    return Handler


class NasUpsPoweroffTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.pki = Path(tempfile.mkdtemp(prefix="nas-ups-pki-"))
        make_pki(cls.pki)

    @classmethod
    def tearDownClass(cls):
        shutil.rmtree(cls.pki)

    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp(prefix="nas-ups-test-"))
        self.addCleanup(shutil.rmtree, self.tmp)
        self.dsm = FakeDSM()
        self.serve("nas")
        self.status, self.clients = self.tmp / "status", self.tmp / "clients"
        self.set_ups("OB DISCHRG")
        self.clients.write_text("127.0.0.1\n127.0.0.2\n")
        self.dsm.on_shutdown = lambda: self.clients.write_text("127.0.0.1\n")
        secret = {"data": {"username": base64.b64encode(b"claude-agent").decode(),
                           "password": base64.b64encode(PASSWORD.encode()).decode()}}
        # The fake kubectl prints it from its environment, so it never lands in a file.
        self.env = {**os.environ, "FAKE_SECRET": json.dumps(secret)}
        self.tool("upsc", 'if [ "$1" = -c ]; then cat "$d/clients"; else cat "$d/status"; fi')
        self.tool("kubectl", 'echo "$*" >>"$d/kubectl-calls"; [ -e "$d/k3s-down" ] && exit 1; printf %s "$FAKE_SECRET"')
        self.tool("curl", 'echo "$*" >>"$d/pushes"; cat >>"$d/push-stdin"; [ -e "$d/ntfy-down" ] && exit 7; exit 0')
        self.proc = self.tmp / "proc"
        self.process(1, "/sbin/init")
        (self.proc / "self").mkdir()
        (self.tmp / "ntfy.env").write_text(
            f"# comment\nNTFY_URL=https://ntfy.test\nNTFY_TOPIC=homelab\nNTFY_TOKEN={NTFY_TOKEN}\nNTFY_CACERT=\n")
        self.hook, self.program = self.tmp / "hook", self.tmp / "program"
        self.hook.write_text("v2\n")
        self.program.write_text("v2\n")
        self.mounts = self.tmp / "mounts"
        self.mounts.write_text("systemd-1 /mnt/critical autofs rw 0 0\n")

    def serve(self, stem):
        srv = ThreadingHTTPServer(("127.0.0.2", 0), make_handler(self.dsm))
        srv.daemon_threads = True
        ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        ctx.minimum_version = ssl.TLSVersion.TLSv1_2
        ctx.load_cert_chain(self.pki / f"{stem}.pem", self.pki / f"{stem}.key")
        srv.socket = ctx.wrap_socket(srv.socket, server_side=True)
        threading.Thread(target=srv.serve_forever, kwargs={"poll_interval": 0.05}, daemon=True).start()
        self.addCleanup(srv.server_close)
        self.addCleanup(srv.shutdown)
        self.port = srv.server_address[1]
        self.srv = srv

    def tool(self, name, body):
        f = self.tmp / name
        f.write_text(f'#!/bin/bash\nd="$(dirname "$0")"\n{body}\n')
        f.chmod(0o755)

    def process(self, pid, *argv):
        (self.proc / str(pid)).mkdir(parents=True)
        (self.proc / str(pid) / "cmdline").write_bytes(b"".join(a.encode() + b"\0" for a in argv))

    def set_ups(self, status):
        self.status.write_text(status + "\n")

    def run_prog(self, *extra, timeout=30):
        t = self.tmp
        cmd = [sys.executable, "-I", str(PROG), "--name", NAME, "--ip", "127.0.0.2", "--port", str(self.port),
               "--cafile", str(self.pki / "ca.pem"), "--kubectl", str(t / "kubectl"), "--upsc", str(t / "upsc"),
               "--curl", str(t / "curl"), "--proc", str(self.proc), "--ntfy-env", str(t / "ntfy.env"),
               "--mounts", str(self.mounts), "--stamp", str(t / "tried"), "--wait-off", "2",
               "--hook", str(self.hook), "--program", str(self.program), *extra]
        r = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout, env=self.env)
        out = r.stdout + r.stderr + self.pushes()
        for s in SECRETS:
            self.assertNotIn(s, out)
        self.assertNotIn("Traceback", out)
        return r

    def pushes(self):
        f = self.tmp / "pushes"
        return f.read_text() if f.exists() else ""

    # --- when it acts ---

    def test_on_battery_powers_off_once_with_dsms_own_parameters(self):
        r = self.run_prog()
        self.assertEqual(r.returncode, 0, r.stdout)
        self.assertEqual(self.dsm.shutdowns(), [{"version": "2", "local": "true", "firmware_upgrade": "false",
                                                "cache_check_shutdown": "true", "force": "false"}])
        self.assertIn("left the UPS server", r.stdout)
        self.assertEqual(self.pushes().count("Title:"), 1)
        self.assertIn("NAS turning off", self.pushes())
        self.assertIn(NTFY_TOKEN, (self.tmp / "push-stdin").read_text())
        # upsmon's SHUTDOWNCMD runs the script again a few seconds later.
        r = self.run_prog()
        self.assertEqual(r.returncode, 0)
        self.assertIn("already tried", r.stdout)
        self.assertEqual(len(self.dsm.shutdowns()), 1)
        self.assertEqual(self.pushes().count("Title:"), 1)

    def test_forced_shutdown_counts_and_does_not_wait(self):
        self.set_ups("FSD OL")
        self.dsm.on_shutdown = lambda: None  # stays a client
        t = time.monotonic()
        r = self.run_prog("--wait-off", "20")
        self.assertLess(time.monotonic() - t, 10)
        self.assertEqual(r.returncode, 0)
        self.assertEqual(len(self.dsm.shutdowns()), 1)

    def test_never_on_mains_or_unknown_status(self):
        for status in ("OL", "OL CHRG", "OL CAL", "OL TEST", "", "NOBODY OBSCURE"):
            self.set_ups(status)
            r = self.run_prog()
            self.assertEqual(r.returncode, 0)
            self.assertIn("nothing done", r.stdout, status)
        self.tool("upsc", "echo 'Error: Data stale' >&2; exit 1")
        self.assertIn("nothing done", self.run_prog().stdout)
        self.assertEqual(self.dsm.calls, [])
        self.assertEqual(self.pushes(), "")

    def test_a_new_outage_tries_again(self):
        self.run_prog()
        os.utime(self.tmp / "tried", (time.time() - 3600,) * 2)
        self.clients.write_text("127.0.0.1\n127.0.0.2\n")
        self.run_prog()
        self.assertEqual(len(self.dsm.shutdowns()), 2)

    # --- busy NAS ---

    def test_running_tasks_are_forced_in_an_outage(self):
        self.dsm.shutdown_errors = [{"code": 117, "errors": {"runningTasks": [{"task": "x"}]}}]
        r = self.run_prog()
        self.assertEqual(r.returncode, 0, r.stdout)
        self.assertEqual([p["force"] for p in self.dsm.shutdowns()], ["false", "true"])

    def test_blocking_tasks_are_never_forced(self):
        self.dsm.shutdown_errors = [{"code": 117, "errors": {"blockingTasks": [1], "runningTasks": [1]}}]
        r = self.run_prog()
        self.assertEqual(r.returncode, 1)
        self.assertEqual([p["force"] for p in self.dsm.shutdowns()], ["false"])
        self.assertIn("NAS not turned off", self.pushes())
        self.assertIn(("SYNO.API.Auth", "logout"), [c[:2] for c in self.dsm.calls])

    # --- failures: quick, one push, Standby takes over ---

    def assert_failed(self, r, reason, sent=0):
        self.assertEqual(r.returncode, 1, r.stdout)
        self.assertIn(reason, r.stdout)
        self.assertEqual(len(self.dsm.shutdowns()), sent)
        self.assertEqual(self.pushes().count("Title:"), 1)
        self.assertIn("NAS not turned off", self.pushes())

    def test_nas_off(self):
        self.srv.shutdown()
        self.srv.server_close()
        self.assert_failed(self.run_prog(), "doesn't answer")

    def test_nas_hangs_is_cut_at_the_budget(self):
        self.dsm.hang = True
        t = time.monotonic()
        r = self.run_prog("--budget", "2")
        self.assertLess(time.monotonic() - t, 5)
        self.assert_failed(r, "no answer within 2 s")

    def test_api_gone_or_changed(self):
        del self.dsm.info["SYNO.Core.System"]
        self.assert_failed(self.run_prog(), "no longer offers")

    def test_api_version_gone(self):
        self.dsm.info["SYNO.Core.System"]["minVersion"] = 3
        self.assert_failed(self.run_prog(), "versions 3-3")

    def test_login_refused(self):
        self.dsm.login_error = 403
        self.assert_failed(self.run_prog(), "login: DSM error 403")

    def test_k3s_down(self):
        (self.tmp / "k3s-down").touch()
        self.assert_failed(self.run_prog(), "can't read the DSM login")

    def test_wrong_certificate_gets_no_password(self):
        self.serve("other")
        self.assert_failed(self.run_prog(), "certificate")
        self.assertEqual(self.dsm.calls, [])

    def test_answer_lost_but_nas_goes_down(self):
        self.dsm.drop = True
        r = self.run_prog()
        self.assertEqual(r.returncode, 0, r.stdout)
        self.assertIn("NAS turning off", self.pushes())

    def test_answer_lost_and_nas_stays(self):
        self.dsm.drop = True
        self.dsm.on_shutdown = lambda: None
        self.assert_failed(self.run_prog(), "doesn't answer", sent=1)

    def test_ntfy_down_changes_nothing(self):
        (self.tmp / "ntfy-down").touch()
        r = self.run_prog()
        self.assertEqual(r.returncode, 0)
        self.assertIn("push not sent", r.stdout)

    # --- --check and --test-poweroff ---

    def test_check_never_sends_it(self):
        for status in ("OL", "OB DISCHRG"):
            self.set_ups(status)
            r = self.run_prog("--check")
            self.assertEqual(r.returncode, 0, r.stdout)
            self.assertIn("check passed", r.stdout)
        self.assertEqual(self.dsm.shutdowns(), [])
        self.assertEqual(self.pushes(), "")
        self.assertFalse((self.tmp / "tried").exists())
        self.assertEqual({m for _, m, _ in self.dsm.calls}, {"query", "login", "get", "logout"})

    def test_check_finds_problems(self):
        self.dsm.power = {"rc_power_config": True, "wol1": False}
        r = self.run_prog("--check")
        self.assertEqual(r.returncode, 1)
        self.assertIn("Wake-on-LAN is off", r.stdout)

    def test_check_notices_an_old_hook(self):
        self.hook.write_text("v1\n")
        r = self.run_prog("--check")
        self.assertEqual(r.returncode, 1)
        self.assertIn("not the version from main", r.stdout)

    def test_deadline_shortens_the_wait_but_keeps_the_push(self):
        self.dsm.on_shutdown = lambda: None  # stays a client
        t = time.monotonic()
        r = self.run_prog("--deadline", "16", "--wait-off", "30")
        self.assertLess(time.monotonic() - t, 5)
        self.assertEqual(r.returncode, 0, r.stdout)
        self.assertIn("NAS turning off", self.pushes())

    def test_test_mode_refuses_when_mounted_or_backing_up(self):
        self.set_ups("OL")
        self.mounts.write_text("//MarksNAS/Critical /mnt/critical cifs ro 0 0\n")
        self.assertEqual(self.run_prog("--test-poweroff").returncode, 2)
        self.mounts.write_text("systemd-1 /mnt/critical autofs rw 0 0\n")
        for script in ("backup.sh", "offsite-backup.sh"):
            self.process(77, "/bin/bash", f"/home/mcheli/83rr-poweredge/scripts/{script}")
            r = self.run_prog("--test-poweroff")
            self.assertEqual(r.returncode, 2)
            self.assertIn("a backup is running (pid 77)", r.stdout)
            shutil.rmtree(self.proc / "77")
        self.assertEqual(self.dsm.calls, [])

    def test_text_that_only_names_the_backup_is_not_a_backup(self):
        self.set_ups("OL")
        self.process(78, "claude", "-p", "check that scripts/backup.sh and scripts/offsite-backup.sh are not running")
        self.process(79, "bash", "-c", "pgrep -f scripts/backup.sh")
        self.assertEqual(self.run_prog("--test-poweroff").returncode, 0)
        self.assertEqual(len(self.dsm.shutdowns()), 1)

    def test_test_mode_sends_but_never_forces(self):
        self.set_ups("OL")
        self.dsm.shutdown_errors = [{"code": 117, "errors": {"runningTasks": [1]}}]
        r = self.run_prog("--test-poweroff")
        self.assertEqual(r.returncode, 1)
        self.assertEqual([p["force"] for p in self.dsm.shutdowns()], ["false"])
        self.assertEqual(self.run_prog("--test-poweroff").returncode, 0)
        self.assertEqual(len(self.dsm.shutdowns()), 2)


class PreShutdownTest(unittest.TestCase):
    """The shell script around it, with every host path pointed into a temp dir."""

    def run_script(self, nas_off_body, runs=1):
        tmp = Path(tempfile.mkdtemp(prefix="nut-pre-"))
        self.addCleanup(shutil.rmtree, tmp)
        src = PRE.read_text()
        for var, value in (("LOCK", tmp / "lock"), ("STAMP", tmp / "stamp"), ("NAS_OFF", tmp / "nas-off"),
                           ("NAS_MOUNTS", "(/nonexistent-nas)"), ("NAS_OFF_WAIT", "2")):
            src, n = re.subn(rf"^{var}=.*$", f"{var}={value}", src, flags=re.M)
            self.assertEqual(n, 1, var)
        src = src.replace("K3S_KUBECTL=(/usr/local/bin/k3s kubectl)", f"K3S_KUBECTL=({tmp}/k3s kubectl)")
        script = tmp / "pre.sh"
        script.write_text(src)
        for name, body in (("logger", f'shift 3; echo "$*" >>{tmp}/log'), ("docker", "exit 1"), ("k3s", "echo 0")):
            (tmp / name).write_text(f"#!/bin/bash\n{body}\n")
            (tmp / name).chmod(0o755)
        if nas_off_body is not None:
            (tmp / "nas-off").write_text(f"#!/bin/bash\n{nas_off_body}\n")
            (tmp / "nas-off").chmod(0o755)
        env = {"PATH": f"{tmp}:{os.environ['PATH']}"}
        for _ in range(runs):
            r = subprocess.run(["bash", str(script)], env=env, capture_output=True, text=True, timeout=30)
            self.assertEqual(r.returncode, 0, "must never stop the shutdown")
        return tmp, (tmp / "log").read_text()

    def test_order_worlds_then_nas(self):
        tmp, log = self.run_script('[[ "$1" == --deadline && "$2" -le 2 && -e "$(dirname "$0")/stamp" ]] && touch "$(dirname "$0")/after-saves"')
        self.assertTrue((tmp / "after-saves").exists(), "the NAS step comes after the world saves")
        self.assertIn("NAS power-off step done", log)
        self.assertLess(log.index("minecraft:"), log.index("NAS power-off"))

    def test_failure_hang_or_missing_program_never_block(self):
        self.assertIn("goes into Standby instead", self.run_script("exit 1")[1])
        t = time.monotonic()
        self.assertIn("goes into Standby instead", self.run_script("sleep 60")[1])
        self.assertLess(time.monotonic() - t, 10)
        self.assertIn("missing, skipped", self.run_script(None)[1])


class WiringTest(unittest.TestCase):
    def test_paths_agree(self):
        self.assertIn("NAS_OFF=/usr/local/lib/host-apply/bin/nas-ups-poweroff\n", PRE.read_text())
        unit = (MANAGED / "systemd/nut-pre-shutdown.service").read_text()
        self.assertIn("mv -f /etc/nut/.pre-shutdown.sh.new /etc/nut/pre-shutdown.sh", unit)
        self.assertIn("managed/bin/nut-pre-shutdown", (REPO / "infrastructure/nut/install.sh").read_text())
        check = (MANAGED / "systemd/nas-ups-poweroff-check.service").read_text()
        starts = [x for x in check.splitlines() if x.startswith("ExecStart=")]
        self.assertEqual(len(starts), 1)
        self.assertTrue(starts[0].endswith("nas-ups-poweroff --check"), "the timer may only ever run --check")
        enabled = (MANAGED / "systemd-enable.txt").read_text().split("\n")
        for u in ("nut-pre-shutdown.service", "nut-pre-shutdown.path", "nas-ups-poweroff-check.timer"):
            self.assertIn(u, enabled)

    def test_no_reboot_or_boot_path_runs_the_power_off(self):
        """An ordinary reboot must not reach it: systemd only ever copies the shell script
        and runs --check; the script itself is called by NUT alone."""
        for unit in (MANAGED / "systemd").iterdir():
            for line in unit.read_text().splitlines():
                if line.startswith("Exec") and "nas-ups-poweroff" in line:
                    self.assertTrue(line.endswith("--check"), f"{unit.name}: {line}")
                if line.startswith("Exec") and "pre-shutdown" in line:
                    self.assertRegex(line, r"^Exec\w+=/usr/bin/(bash -n|install -o|mv -f) ", unit.name)
        nut = REPO / "infrastructure/nut"
        callers = [f.name for f in nut.iterdir() if f.name not in ("README.md", "install.sh") and any(
            "/etc/nut/pre-shutdown.sh" in x and not x.lstrip().startswith("#") for x in f.read_text().splitlines())]
        self.assertEqual(sorted(callers), ["sudoers-nut-pre-shutdown", "upsmon.conf", "upssched-cmd"])


if __name__ == "__main__":
    unittest.main()
