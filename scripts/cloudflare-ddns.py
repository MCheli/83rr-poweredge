#!/usr/bin/env python3
"""
cloudflare-ddns.py - keep markcheli.com's public A records on the home's current public address.

Runs on the R630 from cron (every 5 minutes). The home connection has a dynamic
address; after the 2026-12-24 power outage it changed and every public site
answered 522 through Cloudflare until the records were fixed by hand
(Tasks #574). This job does that fix by itself.

Each run:
  1. Asks three "what is my address" services (plain HTTPS, generic User-Agent,
     nothing personal sent). At least two must answer with the same public IPv4
     address and none may disagree; otherwise the run fails and changes nothing.
  2. Compares it with the address it last applied (state file). Same: done, with
     no Cloudflare call.
  3. Different: lists the zone's records and PATCHes only `content` on every A
     record whose value is exactly the old address. Name, proxied, TTL and
     every other record are left alone (so the LAN records for *.ops and any
     record pointing elsewhere are never touched). The state file moves to the
     new address only when every update succeeded, so a partial run is finished
     by the next one.
  4. After a change: one ntfy push (priority 3) naming the old and new address
     and what does NOT follow by itself (the "your own devices" address in the
     OpenSearch pipeline/monitor). ARK's -PublicIPForEpic follows by itself
     since 2026-12-25: homelab-k8s apps/asa resolves ark.markcheli.com at start.

First run (no state file): if A records already hold the current address the
state is written and nothing changes; otherwise it fails and asks for
`--from-ip OLD` once, by hand. It never guesses which records are "ours".

Failure: the run logs the reason and exits non-zero only after 3 failed runs in
a row (15 minutes), so one slow lookup doesn't page; cron-notify.sh then sends
one "cron job failed: cloudflare-ddns" push and a "recovered" one later.

Usage:
  scripts/cloudflare-ddns.py --dry-run            # show what it would change
  scripts/cloudflare-ddns.py                      # what cron runs
  scripts/cloudflare-ddns.py --from-ip 203.0.113.7   # one-off: the records still hold this address

Needs in .env (read, never sourced): CLOUDFLARE_API_TOKEN (Zone Read + DNS Write
on markcheli.com; the same token certbot uses). Optional: NTFY_PUBLISH_TOKEN for
the change push. Stdlib only, no sudo. Log: logs/cloudflare-ddns.log (changes
and failures; quiet runs log nothing). The token is never printed or logged.

Cloudflare API (checked against developers.cloudflare.com/api, 2026-12-25):
GET /zones?name=, GET /zones/{zone}/dns_records?type=A&page=&per_page=,
PATCH /zones/{zone}/dns_records/{id} with {"content": ...}.

Cron (mcheli's crontab):
  */5 * * * * /home/mcheli/83rr-poweredge/scripts/cron-notify.sh cloudflare-ddns /home/mcheli/83rr-poweredge/scripts/cloudflare-ddns.py >/dev/null 2>&1
"""

from __future__ import annotations

import argparse
import fcntl
import ipaddress
import json
import os
import sys
import urllib.error
import urllib.parse
import urllib.request
from collections import Counter
from datetime import datetime, timezone
from pathlib import Path

PROJECT_DIR = Path(__file__).resolve().parent.parent
ENV_FILE = Path(os.environ.get("ENV_FILE", PROJECT_DIR / ".env"))
LOG_FILE = Path(os.environ.get("LOG_FILE", PROJECT_DIR / "logs" / "cloudflare-ddns.log"))
STATE_FILE = Path(os.environ.get("STATE_FILE", PROJECT_DIR / "logs" / "cloudflare-ddns.json"))
LOCK_FILE = Path(os.environ.get("LOCK_FILE", "/tmp/cloudflare-ddns.lock"))
ZONE = "markcheli.com"
API = "https://api.cloudflare.com/client/v4"
IP_SOURCES = ("https://api.ipify.org", "https://checkip.amazonaws.com", "https://ipv4.icanhazip.com")
NTFY_URLS = ("http://192.168.1.179:30105/", "https://ntfy.markcheli.com/")
USER_AGENT = "ddns-updater"
FAIL_AFTER = 3
MAX_RECORDS = 60  # refuse to rewrite more records than the zone could plausibly hold


class DdnsError(Exception):
    pass


def log(msg: str, to_file: bool = True) -> None:
    line = f"[{datetime.now(timezone.utc):%Y-%m-%d %H:%M:%S}Z] {msg}"
    print(line, flush=True)
    if to_file:
        try:
            LOG_FILE.parent.mkdir(parents=True, exist_ok=True)
            with LOG_FILE.open("a") as f:
                f.write(line + "\n")
        except OSError:
            pass


def env_get(key: str) -> str:
    """KEY=value from .env without sourcing it; the environment wins."""
    if os.environ.get(key):
        return os.environ[key]
    try:
        lines = ENV_FILE.read_text().splitlines()
    except OSError:
        return ""
    val = ""
    for line in lines:
        if line.startswith(key + "="):
            val = line.split("=", 1)[1].strip().strip("\"'")
    return val


def public_ipv4(text: str) -> str | None:
    """The text as a public IPv4 address, else None."""
    try:
        ip = ipaddress.ip_address(text.strip())
    except ValueError:
        return None
    return str(ip) if ip.version == 4 and ip.is_global else None


def http_text(url: str, timeout: int = 10) -> str:
    req = urllib.request.Request(url, headers={"User-Agent": USER_AGENT})
    with urllib.request.urlopen(req, timeout=timeout) as r:
        return r.read(200).decode("ascii", "replace")


def agreed_ip(answers: list[str | None]) -> str:
    """The address at least two sources gave, with no source disagreeing."""
    seen = Counter(a for a in answers if a)
    if len(seen) > 1:
        raise DdnsError(f"lookup services disagree: {dict(seen)}")
    if not seen or next(iter(seen.values())) < 2:
        raise DdnsError(f"fewer than two lookup services answered ({sum(seen.values())} of {len(answers)})")
    return next(iter(seen))


def current_ip() -> str:
    answers = []
    for url in IP_SOURCES:
        try:
            answers.append(public_ipv4(http_text(url)))
        except (OSError, ValueError):
            answers.append(None)
    return agreed_ip(answers)


class Cloudflare:
    def __init__(self, token: str):
        self._token = token

    def call(self, method: str, path: str, body: dict | None = None) -> dict:
        req = urllib.request.Request(
            API + path, method=method,
            data=json.dumps(body).encode() if body is not None else None,
            headers={"Authorization": "Bearer " + self._token, "Content-Type": "application/json",
                     "User-Agent": USER_AGENT})
        try:
            with urllib.request.urlopen(req, timeout=30) as r:
                data = json.load(r)
        except urllib.error.HTTPError as e:
            try:
                errs = json.load(e).get("errors")
            except ValueError:
                errs = None
            raise DdnsError(f"Cloudflare {method} {path.split('?')[0]}: HTTP {e.code} {errs or ''}".strip()) from None
        except (OSError, ValueError) as e:
            raise DdnsError(f"Cloudflare {method} {path.split('?')[0]}: {type(e).__name__}: {e}") from None
        if not data.get("success"):
            raise DdnsError(f"Cloudflare {method} {path.split('?')[0]}: {data.get('errors')}")
        return data

    def zone_id(self) -> str:
        res = self.call("GET", "/zones?name=" + urllib.parse.quote(ZONE))["result"]
        if len(res) != 1:
            raise DdnsError(f"expected one zone named {ZONE}, got {len(res)}")
        return res[0]["id"]

    def a_records(self, zone: str) -> list[dict]:
        out, page = [], 1
        while True:
            data = self.call("GET", f"/zones/{zone}/dns_records?type=A&per_page=100&page={page}")
            out += data["result"]
            if page >= (data.get("result_info") or {}).get("total_pages", 1):
                return out
            page += 1

    def set_content(self, zone: str, record_id: str, content: str) -> dict:
        return self.call("PATCH", f"/zones/{zone}/dns_records/{record_id}", {"content": content})["result"]


def to_update(records: list[dict], old: str) -> list[dict]:
    """A records whose value is exactly the old address; nothing else."""
    return [r for r in records if r.get("type") == "A" and r.get("content") == old]


def read_state() -> dict:
    try:
        return json.loads(STATE_FILE.read_text())
    except (OSError, ValueError):
        return {}


def write_state(state: dict) -> None:
    STATE_FILE.parent.mkdir(parents=True, exist_ok=True)
    tmp = STATE_FILE.with_suffix(".tmp")
    tmp.write_text(json.dumps(state) + "\n")
    tmp.replace(STATE_FILE)


def ntfy_change(old: str, new: str, names: list[str]) -> None:
    """Best effort: tell Mark the address changed. Never fails the run."""
    token = env_get("NTFY_PUBLISH_TOKEN")
    if not token:
        return
    body = json.dumps({
        "topic": "homelab", "priority": 3, "tags": ["globe_with_meridians", "cron"],
        "title": "Public address changed: DNS updated",
        "message": (f"{old} -> {new}. {len(names)} markcheli.com A records updated by cloudflare-ddns. "
                    "Not updated by itself: the 'your own devices' address in the OpenSearch "
                    "pipeline and nginx-5xx-burst monitor. ARK picks up the new address at its next start."),
    }).encode()
    for url in NTFY_URLS:
        req = urllib.request.Request(url, data=body, headers={
            "Authorization": "Bearer " + token, "Content-Type": "application/json"})
        try:
            urllib.request.urlopen(req, timeout=15).close()
            return
        except OSError:
            continue


def run(dry_run: bool, from_ip: str | None, cf_factory=Cloudflare, lookup=current_ip, notify=ntfy_change) -> str:
    """One pass. Returns a one-line summary; raises DdnsError on failure."""
    new = lookup()
    state = read_state()
    old = from_ip or state.get("ip")
    if old == new and not from_ip:
        return f"unchanged ({new})"

    token = env_get("CLOUDFLARE_API_TOKEN")
    if not token:
        raise DdnsError("CLOUDFLARE_API_TOKEN is not set in .env")
    cf = cf_factory(token)
    zone = cf.zone_id()
    records = cf.a_records(zone)

    if old is None:  # first run: adopt, never guess
        if to_update(records, new):
            if not dry_run:
                write_state({"ip": new, "since": datetime.now(timezone.utc).isoformat(timespec="seconds")})
            return (f"first run: {len(to_update(records, new))} A records already hold {new}; "
                    + ("dry run, state not written" if dry_run else "state written"))
        raise DdnsError(f"no state file and no A record holds {new}: run once with --from-ip <address the records hold>")

    todo = to_update(records, old)
    if len(todo) > MAX_RECORDS:
        raise DdnsError(f"{len(todo)} records to change is more than {MAX_RECORDS}; refusing")
    if not todo and not to_update(records, new):
        raise DdnsError(f"no A record holds {old} or {new}: the records were changed some other way; check by hand")
    names = sorted(r["name"] for r in todo)
    if dry_run:
        return f"dry run: would change {len(todo)} A records {old} -> {new}: {', '.join(names)}"

    failed = []
    for r in todo:
        try:
            got = cf.set_content(zone, r["id"], new)
            if got.get("content") != new or got.get("proxied") != r.get("proxied") or got.get("ttl") != r.get("ttl"):
                failed.append(f"{r['name']} (unexpected result)")
        except DdnsError as e:
            failed.append(f"{r['name']} ({e})")
    if failed:
        raise DdnsError(f"{len(failed)} of {len(todo)} updates failed, will retry: {'; '.join(failed)[:500]}")
    write_state({"ip": new, "previous": old, "since": datetime.now(timezone.utc).isoformat(timespec="seconds")})
    if todo:
        notify(old, new, names)
    return f"changed {len(todo)} A records {old} -> {new}: {', '.join(names)}"


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("--dry-run", action="store_true", help="show what would change; write nothing")
    ap.add_argument("--from-ip", help="one-off: the address the records hold now")
    args = ap.parse_args()
    if args.from_ip and not public_ipv4(args.from_ip):
        ap.error("--from-ip must be a public IPv4 address")

    lock = LOCK_FILE.open("w")
    try:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError:
        print("another run holds the lock; skipping")
        return 0

    try:
        summary = run(args.dry_run, args.from_ip)
    except DdnsError as e:
        state = read_state()
        fails = int(state.get("failures", 0)) + 1
        log(f"FAILED ({fails} in a row): {e}")
        if not args.dry_run:
            write_state({**state, "failures": fails})
        return 1 if (fails >= FAIL_AFTER or args.dry_run or args.from_ip) else 0
    quiet = summary.startswith("unchanged")
    log(summary, to_file=not quiet)
    if quiet and read_state().get("failures"):
        state = read_state()
        state.pop("failures", None)
        write_state(state)
        log("recovered after failed runs")
    return 0


if __name__ == "__main__":
    sys.exit(main())
