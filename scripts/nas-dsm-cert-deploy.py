#!/usr/bin/env python3
"""Load the server's Let's Encrypt certificate for nas.ops.markcheli.com into the NAS's DSM.

Run by renew-letsencrypt-certs.sh (cron 03:00 UTC, as mcheli) after `certbot renew`,
when the lineage ~/letsencrypt/config/live/nas.ops.markcheli.com exists. Agent task #551:
DSM's own renewal can't reach a LAN-only name and the old acme.sh task on the NAS stopped
after the DSM 7.4 upgrade, so the server issues the certificate (DNS-01) and imports it.

Every night:
  1. Read the lineage (cert.pem, chain.pem, privkey.pem) and refuse one that is expired,
     doesn't match its key, doesn't name nas.ops.markcheli.com, or doesn't chain to a
     trusted root (a staging certificate would lock this program out of DSM).
  2. Compare its SHA-256 fingerprint with the certificate the NAS serves on 443 and 5001
     (SNI nas.ops.markcheli.com). Both the same: say so and stop, without logging in.
  3. Otherwise (renewed, or something else replaced it): refuse if ours expires before a
     served certificate for the same name; read the DSM login from the k3s Secret
     nas-credentials/nas-dsm-login (kubectl, through a pipe); log in over HTTPS with
     verification on (POST body; the session goes in the `id` cookie and the SynoToken in
     X-SYNO-TOKEN, never in a URL); list the certificates; find exactly one entry described
     nas.ops.markcheli.com; import key, cert and intermediate over its id with the same
     description (as_default only if it already is the default), like acme.sh's
     deploy/synology_dsm.sh; log out.
  4. Wait (bounded) until 443 and 5001 serve the new certificate (DSM restarts its web
     server), log in again (this login proves the new certificate verifies), list again
     and check the entry kept its id, default flag and bound services.

--check: steps 1-2, then log in and list read-only, print the entry and what a run would
do; changes nothing. --compare-only: steps 1-2 only (needs only cert.pem), never logs in.

Python 3 standard library plus the openssl and kubectl commands. Never prints the
password, session id, SynoToken or key. Exit codes: 0 done or nothing to do (also when the
NAS serves a newer certificate for the name that verifies normally: left as it is), 2
lineage refused or missing (or a newer served certificate that doesn't verify), 3 NAS unreachable, 4 login unavailable or refused, 5 DSM API error or
not exactly one entry, 6 new certificate not served in time, 7 entry changed after the
import, 1 anything unexpected. The last line of a failure is "nas-cert: FAILED (exit N):
<reason>" (renew-letsencrypt-certs.sh puts it in the renew_failed alert).
"""

import argparse
import base64
import hashlib
import json
import os
import socket
import ssl
import subprocess
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
import uuid
from pathlib import Path

NAME = "nas.ops.markcheli.com"
DEFAULT_LINEAGE = Path.home() / "letsencrypt/config/live" / NAME
DEFAULT_KUBECONFIG = Path.home() / ".kube/config"
SECRET_NS = "nas-credentials"
SECRET_NAME = "nas-dsm-login"

EXIT_FAIL, EXIT_LINEAGE, EXIT_UNREACHABLE, EXIT_LOGIN, EXIT_API, EXIT_TIMEOUT, EXIT_CHANGED = 1, 2, 3, 4, 5, 6, 7

# DSM's SYNO.API.Auth login error codes (DSM Login Web API guide; acme.sh's messages).
LOGIN_ERRORS = {
    400: "no such account or wrong password",
    401: "account disabled",
    402: "permission denied",
    403: "2-factor code required",
    404: "2-factor code wrong",
    406: "2-factor authentication enforced",
    407: "IP address blocked (DSM auto block)",
    408: "password expired, can't change",
    409: "password expired",
    410: "password must be changed",
}

_secrets = set()  # every value that must never reach the output


class Fail(Exception):
    def __init__(self, code, reason):
        super().__init__(reason)
        self.code = code
        self.reason = reason


def redact(text):
    text = str(text)
    for s in sorted(_secrets, key=len, reverse=True):
        if s:
            text = text.replace(s, "<redacted>")
    return text


def log(msg):
    print(redact(f"nas-cert: {msg}"), flush=True)


def secret(value):
    if value:
        _secrets.add(value)
    return value


# --- certificates ---------------------------------------------------------------------

def fingerprint(der):
    return hashlib.sha256(der).hexdigest()


def cert_facts(pem):
    """notAfter (epoch), SHA-256 fingerprint and DNS names of one PEM certificate."""
    pem = pem if isinstance(pem, str) else pem.decode()
    try:
        der = ssl.PEM_cert_to_DER_cert(pem)
    except ValueError:
        raise Fail(EXIT_LINEAGE, "not a PEM certificate")
    out = subprocess.run(["openssl", "x509", "-noout", "-enddate", "-ext", "subjectAltName"],
                         input=pem, capture_output=True, text=True, timeout=20)
    if out.returncode != 0:
        raise Fail(EXIT_LINEAGE, "openssl can't read the certificate")
    not_after, names = None, []
    for line in out.stdout.splitlines():
        line = line.strip()
        if line.startswith("notAfter="):
            not_after = ssl.cert_time_to_seconds(line.split("=", 1)[1])
        for part in line.split(","):
            part = part.strip()
            if part.startswith("DNS:"):
                names.append(part[4:].lower())
    return {"not_after": not_after, "sha256": fingerprint(der), "names": names}


def first_pem(text):
    end = "-----END CERTIFICATE-----"
    i = text.find(end)
    return text[:i + len(end)] + "\n" if i >= 0 else text


def covers(names, name):
    name = name.lower()
    if name in names:
        return True
    head, _, rest = name.partition(".")
    return bool(rest) and f"*.{rest}" in names


def utc(ts):
    return time.strftime("%Y-%m-%d %H:%M UTC", time.gmtime(ts)) if ts else "?"


def load_lineage(lineage, name, cafile=None, now=None, compare_only=False):
    """Read and check the lineage; returns facts plus the file paths."""
    lineage = Path(lineage)
    files = {k: lineage / f"{k}.pem" for k in ("cert", "chain", "privkey")}
    needed = ["cert"] if compare_only else list(files)
    for k in needed:
        if not files[k].is_file():
            raise Fail(EXIT_LINEAGE, f"lineage file missing: {files[k]}")
    facts = cert_facts(first_pem(files["cert"].read_text()))
    facts["files"] = files
    if compare_only:
        return facts
    check_lineage(facts, name, now)
    try:  # the key must belong to the certificate (raises on a mismatch)
        ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER).load_cert_chain(files["cert"], files["privkey"])
    except (ssl.SSLError, OSError) as e:
        raise Fail(EXIT_LINEAGE, f"privkey.pem doesn't match cert.pem ({type(e).__name__})")
    cmd = ["openssl", "verify", "-purpose", "sslserver", "-untrusted", str(files["chain"])]
    if cafile:
        cmd += ["-CAfile", str(cafile)]
    out = subprocess.run(cmd + [str(files["cert"])], capture_output=True, text=True, timeout=20)
    if out.returncode != 0 or not out.stdout.strip().endswith(": OK"):
        why = (out.stderr or out.stdout).strip().splitlines()
        raise Fail(EXIT_LINEAGE, "certificate doesn't chain to a trusted root (staging?): "
                   + (why[-1] if why else "openssl verify failed"))
    return facts


def check_lineage(facts, name, now=None):
    now = time.time() if now is None else now
    if not facts["not_after"] or facts["not_after"] <= now:
        raise Fail(EXIT_LINEAGE, f"lineage certificate expired ({utc(facts['not_after'])})")
    if not covers(facts["names"], name):
        raise Fail(EXIT_LINEAGE, f"lineage certificate doesn't name {name} (names: {', '.join(facts['names']) or 'none'})")


def served_cert(host, port, timeout=10):
    """DER of the certificate host:port serves for SNI host. No verification: this only
    reads what is served (it may be expired or untrusted); nothing is sent."""
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
    ctx.minimum_version = ssl.TLSVersion.TLSv1_2
    ctx.check_hostname = False
    ctx.verify_mode = ssl.CERT_NONE
    with socket.create_connection((host, port), timeout=timeout) as sock:
        with ctx.wrap_socket(sock, server_hostname=host) as tls:
            return tls.getpeercert(binary_form=True)


def served_verifies(host, port, expected_sha256, cafile=None, timeout=10):
    """True if host:port passes normal TLS verification (trusted chain, host name, dates)
    and serves the certificate with this fingerprint."""
    ctx = ssl.create_default_context(cafile=str(cafile) if cafile else None)
    ctx.minimum_version = ssl.TLSVersion.TLSv1_2
    try:
        with socket.create_connection((host, port), timeout=timeout) as sock:
            with ctx.wrap_socket(sock, server_hostname=host) as tls:
                return fingerprint(tls.getpeercert(binary_form=True)) == expected_sha256
    except (OSError, ssl.SSLError):
        return False


def read_served(host, ports, timeout=10):
    result = {}
    for port in ports:
        try:
            der = served_cert(host, port, timeout)
        except (OSError, ssl.SSLError) as e:
            raise Fail(EXIT_UNREACHABLE, f"NAS unreachable: {host}:{port} ({type(e).__name__}: {e})")
        result[port] = cert_facts(ssl.DER_cert_to_PEM_cert(der))
    return result


# --- credentials ------------------------------------------------------------------------

def read_login(kubectl, kubeconfig):
    cmd = [kubectl]
    if kubeconfig:
        cmd += ["--kubeconfig", str(kubeconfig)]
    cmd += ["-n", SECRET_NS, "get", "secret", SECRET_NAME, "-o", "json"]
    try:
        out = subprocess.run(cmd, capture_output=True, text=True, timeout=30)
    except (OSError, subprocess.TimeoutExpired) as e:
        raise Fail(EXIT_LOGIN, f"kubectl failed ({type(e).__name__})")
    if out.returncode != 0:
        first = (out.stderr.strip().splitlines() or ["no message"])[0][:200]
        raise Fail(EXIT_LOGIN, f"can't read Secret {SECRET_NS}/{SECRET_NAME}: {first}")
    try:
        data = json.loads(out.stdout).get("data") or {}
        user = base64.b64decode(data["username"]).decode()
        password = base64.b64decode(data["password"]).decode()
    except (ValueError, KeyError, TypeError):
        raise Fail(EXIT_LOGIN, f"Secret {SECRET_NS}/{SECRET_NAME} has no usable username/password keys")
    secret(password)
    if not user or not password:
        raise Fail(EXIT_LOGIN, f"Secret {SECRET_NS}/{SECRET_NAME} has an empty username or password")
    return user, password


# --- DSM Web API ------------------------------------------------------------------------

class DSM:
    def __init__(self, host, port, cafile=None, timeout=30):
        self.base = f"https://{host}{'' if port == 443 else f':{port}'}/webapi"
        ctx = ssl.create_default_context(cafile=str(cafile) if cafile else None)  # verification on
        ctx.minimum_version = ssl.TLSVersion.TLSv1_2
        self.opener = urllib.request.build_opener(urllib.request.ProxyHandler({}),
                                                  urllib.request.HTTPSHandler(context=ctx))
        self.timeout = timeout
        self.sid = self.token = None
        self.auth_path, self.auth_version = "entry.cgi", 6

    def _call(self, path, body=None, query=None, content_type=None, what="request"):
        url = f"{self.base}/{path}" + ("?" + urllib.parse.urlencode(query) if query else "")
        headers = {"User-Agent": "nas-dsm-cert-deploy"}
        if content_type:
            headers["Content-Type"] = content_type
        if self.sid:
            headers["Cookie"] = f"id={self.sid}"
            headers["X-SYNO-TOKEN"] = self.token
        req = urllib.request.Request(url, data=body, headers=headers, method="POST" if body is not None else "GET")
        try:
            with self.opener.open(req, timeout=self.timeout) as resp:
                raw = resp.read()
        except ssl.SSLCertVerificationError as e:
            raise Fail(EXIT_UNREACHABLE, f"{what}: the NAS's certificate doesn't verify ({e.verify_message})")
        except urllib.error.HTTPError as e:
            raise Fail(EXIT_API, f"{what}: HTTP {e.code}")
        except (urllib.error.URLError, OSError) as e:
            reason = getattr(e, "reason", e)
            if isinstance(reason, ssl.SSLCertVerificationError):
                raise Fail(EXIT_UNREACHABLE, f"{what}: the NAS's certificate doesn't verify ({reason.verify_message})")
            raise Fail(EXIT_UNREACHABLE, f"{what}: NAS unreachable ({type(reason).__name__}: {reason})")
        try:
            return json.loads(raw)
        except ValueError:
            raise Fail(EXIT_API, f"{what}: answer is not JSON")

    @staticmethod
    def _error(resp):
        if resp.get("success"):
            return None
        return (resp.get("error") or {}).get("code", "?")

    def login(self, user, password):
        info = self._call("query.cgi", query={"api": "SYNO.API.Info", "version": "1", "method": "query",
                                              "query": "SYNO.API.Auth"}, what="API info")
        auth = (info.get("data") or {}).get("SYNO.API.Auth") or {}
        self.auth_path = auth.get("path", "entry.cgi")
        self.auth_version = int(auth.get("maxVersion", 6))
        body = urllib.parse.urlencode({"api": "SYNO.API.Auth", "version": str(self.auth_version),
                                       "method": "login", "account": user, "passwd": password,
                                       "format": "sid", "enable_syno_token": "yes"}).encode()
        resp = self._call(self.auth_path, body=body, content_type="application/x-www-form-urlencoded",
                          what="login")
        code = self._error(resp)
        if code is not None:
            raise Fail(EXIT_LOGIN, f"DSM refused the login: error {code} ({LOGIN_ERRORS.get(code, 'see the DSM API guide')})")
        data = resp.get("data") or {}
        sid, token = data.get("sid"), data.get("synotoken")
        secret(sid)
        secret(token)
        if not sid or not token:
            raise Fail(EXIT_LOGIN, "DSM login answered without a session id or SynoToken")
        self.sid, self.token = sid, token
        log(f"logged in to DSM as {user}")

    def logout(self):
        if not self.sid:
            return
        body = urllib.parse.urlencode({"api": "SYNO.API.Auth", "version": str(self.auth_version),
                                       "method": "logout"}).encode()
        try:
            resp = self._call(self.auth_path, body=body, content_type="application/x-www-form-urlencoded",
                              what="logout")
            code = self._error(resp)
            log("logged out" if code is None else f"logout answered error {code} (ignored)")
        except Fail as e:
            log(f"logout failed (ignored): {e.reason}")
        self.sid = self.token = None

    def list_certs(self):
        body = urllib.parse.urlencode({"api": "SYNO.Core.Certificate.CRT", "version": "1",
                                       "method": "list"}).encode()
        resp = self._call("entry.cgi", body=body, content_type="application/x-www-form-urlencoded",
                          what="certificate list")
        code = self._error(resp)
        if code is not None:
            raise Fail(EXIT_API, f"certificate list failed: DSM error {code}"
                       + (" (claude-agent is not an administrator)" if code == 105 else ""))
        return (resp.get("data") or {}).get("certificates") or []

    def import_cert(self, files, entry_id, desc, as_default):
        boundary = "----nas-cert-" + uuid.uuid4().hex
        parts = []
        for field, key in (("key", "privkey"), ("cert", "cert"), ("inter_cert", "chain")):
            parts.append((f'--{boundary}\r\nContent-Disposition: form-data; name="{field}"; '
                          f'filename="{files[key].name}"\r\nContent-Type: application/octet-stream\r\n\r\n').encode()
                         + files[key].read_bytes() + b"\r\n")
        fields = [("id", entry_id), ("desc", desc)] + ([("as_default", "true")] if as_default else [])
        for field, value in fields:
            parts.append(f'--{boundary}\r\nContent-Disposition: form-data; name="{field}"\r\n\r\n{value}\r\n'.encode())
        body = b"".join(parts) + f"--{boundary}--\r\n".encode()
        resp = self._call("entry.cgi", body=body,
                          query={"api": "SYNO.Core.Certificate", "method": "import", "version": "1"},
                          content_type=f"multipart/form-data; boundary={boundary}", what="import")
        code = self._error(resp)
        if code is not None:
            raise Fail(EXIT_API, f"import failed: DSM error {code}")
        return bool((resp.get("data") or {}).get("restart_httpd"))


def services_of(entry):
    return sorted({(s.get("subscriber", ""), s.get("service", ""), s.get("display_name", ""))
                   for s in entry.get("services") or []})


def describe_services(entry):
    return ", ".join(sorted(f"{d} [{sub}/{svc}]" if d else f"{sub}/{svc}"
                            for sub, svc, d in services_of(entry))) or "none"


def find_entry(certs, desc):
    matches = [c for c in certs if c.get("desc") == desc]
    if len(matches) != 1:
        raise Fail(EXIT_API, f"expected exactly one DSM certificate described '{desc}', found {len(matches)}"
                   + ("" if matches else " (never creates one)"))
    return matches[0]


# --- main -------------------------------------------------------------------------------

def run(args):
    ports = [int(p) for p in args.ports.split(",")]
    lineage = load_lineage(args.lineage, args.name, args.cafile, compare_only=args.compare_only)
    log(f"lineage {args.lineage}: expires {utc(lineage['not_after'])}, sha256 {lineage['sha256'][:16]}")
    served = read_served(args.host, ports)
    for port, facts in served.items():
        log(f"{args.host}:{port} serves sha256 {facts['sha256'][:16]}, expires {utc(facts['not_after'])}"
            + ("" if facts["sha256"] != lineage["sha256"] else " (same as the lineage)"))
    differing = [p for p, f in served.items() if f["sha256"] != lineage["sha256"]]

    if not differing and not args.check:
        log("the NAS already serves the lineage's certificate on every port; nothing to do")
        return 0
    if args.compare_only:
        log("compare only: " + ("nothing to do" if not differing else
                                f"would import (ports {', '.join(map(str, differing))} differ)"))
        return 0

    # A served certificate for the name that expires after ours: something else (e.g. the
    # NAS's old acme.sh task) installed it. If it verifies normally, the NAS is fine: leave
    # it; ours takes over once it renews and is the later one. If it doesn't verify, fail.
    newer = [p for p in differing if covers(served[p]["names"], args.name)
             and served[p]["not_after"] and served[p]["not_after"] > lineage["not_after"]]
    leave = False
    if newer:
        bad = [p for p in newer if not served_verifies(args.host, p, served[p]["sha256"], args.cafile)]
        if bad:
            raise Fail(EXIT_LINEAGE, f"refusing: port {bad[0]} serves a certificate for {args.name} that expires "
                       f"later ({utc(served[bad[0]]['not_after'])}) than the lineage's ({utc(lineage['not_after'])}) "
                       "but doesn't verify")
        if newer != differing:
            older = [p for p in differing if p not in newer]
            raise Fail(EXIT_LINEAGE, f"refusing: port(s) {', '.join(map(str, newer))} serve a newer valid certificate "
                       f"but port(s) {', '.join(map(str, older))} serve an older one; check DSM by hand")
        log(f"the NAS serves a newer valid certificate that something else installed "
            f"(expires {utc(served[newer[0]]['not_after'])}, ours {utc(lineage['not_after'])}); leaving it")
        if not args.check:
            return 0
        leave = True

    user, password = read_login(args.kubectl, args.kubeconfig)
    dsm = DSM(args.host, args.api_port, args.cafile)
    try:
        dsm.login(user, password)
        entry = find_entry(dsm.list_certs(), args.name)
        before = {"id": entry.get("id"), "is_default": bool(entry.get("is_default")),
                  "services": services_of(entry)}
        log(f"DSM entry id {before['id']}: default={before['is_default']}, services: {describe_services(entry)}, "
            f"valid till {entry.get('valid_till', '?')}")
        if args.check:
            log("check: " + ("nothing to do (the NAS serves the lineage's certificate)" if not differing else
                             "nothing to do (leaving the newer valid certificate)" if leave else
                             f"would import the lineage over id {before['id']} (as_default={before['is_default']})"))
            return 0
        restart = dsm.import_cert(lineage["files"], before["id"], args.name, before["is_default"])
        log(f"imported over id {before['id']} (as_default={before['is_default']}); "
            + ("DSM restarts its web server" if restart else "no web server restart needed"))
    finally:
        dsm.logout()

    deadline = time.monotonic() + args.wait
    pending = list(ports)
    while pending:
        for port in list(pending):
            try:
                if fingerprint(served_cert(args.host, port, timeout=5)) == lineage["sha256"]:
                    pending.remove(port)
            except (OSError, ssl.SSLError):
                pass  # the web server restarts
        if pending and time.monotonic() >= deadline:
            raise Fail(EXIT_TIMEOUT, f"after {args.wait:g} s the NAS still doesn't serve the new certificate "
                       f"on port(s) {', '.join(map(str, pending))}")
        if pending:
            time.sleep(args.poll)
    log(f"the NAS serves the new certificate on {', '.join(map(str, ports))}")

    # Second login: proves the new certificate verifies, and reads the entry back.
    dsm = DSM(args.host, args.api_port, args.cafile)
    try:
        dsm.login(user, password)
        after_entry = find_entry(dsm.list_certs(), args.name)
    finally:
        dsm.logout()
    after = {"id": after_entry.get("id"), "is_default": bool(after_entry.get("is_default")),
             "services": services_of(after_entry)}
    if after != before:
        changed = [k for k in before if before[k] != after[k]]
        raise Fail(EXIT_CHANGED, f"DSM entry changed by the import ({', '.join(changed)}): before id {before['id']} "
                   f"default={before['is_default']}, after id {after['id']} default={after['is_default']}, "
                   f"services now: {describe_services(after_entry)}")
    log(f"done: entry id {after['id']} kept default={after['is_default']} and its services; "
        f"valid till {after_entry.get('valid_till', '?')}")
    return 0


def main(argv=None):
    p = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    p.add_argument("--check", action="store_true", help="read-only: log in, list, print what a run would do")
    p.add_argument("--compare-only", action="store_true", help="only compare fingerprints; never log in")
    p.add_argument("--lineage", default=str(DEFAULT_LINEAGE), help="certbot live dir (default %(default)s)")
    p.add_argument("--name", default=NAME, help="name and DSM description (default %(default)s)")
    p.add_argument("--host", default=NAME, help="NAS host name (default %(default)s)")
    p.add_argument("--ports", default="443,5001", help="ports to compare (default %(default)s)")
    p.add_argument("--api-port", type=int, default=443, help="DSM API port (default %(default)s)")
    p.add_argument("--kubectl", default=os.environ.get("KUBECTL", "/usr/local/bin/kubectl"))
    p.add_argument("--kubeconfig", default=str(DEFAULT_KUBECONFIG))
    p.add_argument("--cafile", help="trust only this CA bundle (tests); default: the system store")
    p.add_argument("--wait", type=float, default=180, help="seconds to wait for the new certificate (default 180)")
    p.add_argument("--poll", type=float, default=5, help=argparse.SUPPRESS)
    args = p.parse_args(argv)
    try:
        return run(args)
    except Fail as e:
        log(f"FAILED (exit {e.code}): {e.reason}")
        return e.code
    except Exception as e:  # never a traceback: it could carry a value
        log(f"FAILED (exit {EXIT_FAIL}): unexpected {type(e).__name__}: {e}")
        return EXIT_FAIL


if __name__ == "__main__":
    sys.exit(main())
