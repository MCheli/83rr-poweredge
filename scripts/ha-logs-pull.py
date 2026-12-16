#!/usr/bin/env python3
"""Home Assistant's logs -> logs/home-assistant.log, for Fluent Bit and OpenSearch.

Home Assistant has no remote syslog, and on HA OS it writes no
home-assistant.log either (the Supervisor turns the file off, so
/api/error_log is not registered): its logs are in HA OS's journal. This job
reads that journal every minute through HA's Supervisor proxy,
/api/hassio/<stream>/logs, for three streams: core (Home Assistant itself),
supervisor and host (HA OS: systemd, NetworkManager, the kernel...). Each
journal entry is one line, in the Supervisor's verbose format:

    2026-12-16 06:42:21.595-05:00 homeassistant homeassistant[694]: <message>

and is appended to logs/home-assistant.log. Fluent Bit already tails that
folder (homelab-k8s apps/fluent-bit, "Host log files") and labels these lines
container_name device-homeassistant, source=device, into logs-host-* (90 days).

Reading only what is new: the Supervisor's log API takes a journal Range
header, entries=<cursor>:<skip>:<count>, and answers with X-First-Cursor, the
cursor of the first entry it returned. The state file keeps, per stream, that
cursor and how many entries came with it; the next run asks for
entries=<cursor>:<that many>:<MAX_ENTRIES>, i.e. everything after them. The
first run (or a cursor the journal no longer has) starts with the last
FIRST_LINES entries.

Auth: every Home Assistant log route needs an admin user (core's
hassio/http.py PATHS_ADMIN; /api/error_log and system_log are require_admin
too), so there is no read-only way. This reuses the token the other HA jobs
already have, HA_AUTO_UPDATE_TOKEN in .env (1Password Agents "HA agent
token"); HA_URL overrides http://192.168.1.121:8123. Read-only calls only.

logs/home-assistant.log is renamed to home-assistant.log.1 once it passes
MAX_LOG_BYTES (Fluent Bit's tail ignores *.log.1). A failed run changes
nothing and is logged to logs/ha-logs-pull.log; the job exits non-zero (one
ntfy push through cron-notify.sh) only after FAIL_AFTER failed runs in a row,
so a Home Assistant restart or update stays quiet.
"""

import argparse
import fcntl
import json
import os
import re
import sys
import urllib.error
import urllib.request
from datetime import datetime, timezone
from pathlib import Path

PROJECT_DIR = Path(__file__).resolve().parent.parent
ENV_FILE = Path(os.environ.get("ENV_FILE", PROJECT_DIR / ".env"))
LOG_DIR = Path(os.environ.get("LOG_DIR", PROJECT_DIR / "logs"))
OUT_FILE = LOG_DIR / "home-assistant.log"
JOB_LOG = LOG_DIR / "ha-logs-pull.log"
STATE_FILE = LOG_DIR / "ha-logs-pull.state.json"
FAIL_FILE = LOG_DIR / "ha-logs-pull.failures"
LOCK_FILE = Path(os.environ.get("LOCK_FILE", "/tmp/ha-logs-pull.lock"))
DEFAULT_HA_URL = "http://192.168.1.121:8123"

STREAMS = ("core", "supervisor", "host")
MAX_ENTRIES = 5000          # per stream and run; the rest comes next minute
FIRST_LINES = 1000          # first run / lost cursor: start this far back
MAX_LOG_BYTES = 50 * 1024 * 1024
FAIL_AFTER = 10             # minutes of failures before cron-notify pushes
TIMEOUT = 30

# The start of one journal entry in the verbose format (a message's own line
# breaks never start like this).
ENTRY_RE = re.compile(r"^\d{4}-\d\d-\d\d \d\d:\d\d:\d\d(\.\d+)?[+-]\d\d:\d\d ")


def log(msg: str) -> None:
    line = f"[{datetime.now(timezone.utc):%Y-%m-%d %H:%M:%S}] {msg}"
    print(line, flush=True)
    LOG_DIR.mkdir(parents=True, exist_ok=True)
    with JOB_LOG.open("a") as fh:
        fh.write(line + "\n")


def load_env(path: Path) -> dict:
    """KEY=value lines of .env, without sourcing it (values may hold shell metachars)."""
    out = {}
    if not path.exists():
        return out
    for line in path.read_text().splitlines():
        if not line or line.lstrip().startswith("#") or "=" not in line:
            continue
        k, v = line.split("=", 1)
        v = v.strip()
        if len(v) >= 2 and v[0] == v[-1] and v[0] in "\"'":
            v = v[1:-1]
        out[k.strip()] = v
    return out


def count_entries(text: str) -> int:
    return sum(1 for line in text.splitlines() if ENTRY_RE.match(line))


def range_header(state: dict | None) -> str | None:
    """The Range header for the next read of one stream, or None for a first read."""
    if not state or not state.get("cursor"):
        return None
    return f"entries={state['cursor']}:{int(state.get('seen', 0))}:{MAX_ENTRIES}"


def next_state(old: dict | None, first_cursor: str | None, text: str) -> dict | None:
    """The stream's state after a read that returned text (X-First-Cursor first_cursor)."""
    n = count_entries(text)
    if n == 0 or not first_cursor:
        return old
    return {"cursor": first_cursor, "seen": n}


class CursorLost(Exception):
    pass


def fetch(base: str, token: str, stream: str, rng: str | None) -> tuple[str | None, str]:
    url = f"{base}/api/hassio/{stream}/logs?verbose&no_colors"
    if rng is None:
        url += f"&lines={FIRST_LINES}"
    req = urllib.request.Request(url, headers={
        "Authorization": f"Bearer {token}",
        "Accept": "text/plain",
    })
    if rng is not None:
        req.add_header("Range", rng)
    try:
        with urllib.request.urlopen(req, timeout=TIMEOUT) as resp:
            body = resp.read().decode("utf-8", errors="replace")
            return resp.headers.get("X-First-Cursor"), body
    except urllib.error.HTTPError as e:
        # A cursor the journal no longer has (vacuumed, HA OS reinstalled):
        # the Supervisor answers 4xx from systemd-journal-gatewayd.
        if rng is not None and 400 <= e.code < 500 and e.code not in (401, 403):
            raise CursorLost(f"{stream}: HTTP {e.code}") from e
        raise RuntimeError(f"{stream}: HTTP {e.code}") from e


def rotate_if_big(path: Path) -> None:
    try:
        if path.stat().st_size > MAX_LOG_BYTES:
            os.replace(path, path.with_name(path.name + ".1"))
    except FileNotFoundError:
        pass


def append_lines(path: Path, text: str) -> None:
    lines = [ln.rstrip("\r") for ln in text.splitlines() if ln.strip()]
    if not lines:
        return
    with path.open("a", encoding="utf-8") as fh:
        fh.write("\n".join(lines) + "\n")


def load_state() -> dict:
    try:
        data = json.loads(STATE_FILE.read_text())
        return data if isinstance(data, dict) else {}
    except (OSError, ValueError):
        return {}


def save_state(state: dict) -> None:
    tmp = STATE_FILE.with_suffix(".tmp")
    tmp.write_text(json.dumps(state, indent=1, sort_keys=True) + "\n")
    os.replace(tmp, STATE_FILE)


def run(args) -> None:
    env = load_env(ENV_FILE)
    token = env.get("HA_AUTO_UPDATE_TOKEN") or ""
    if not token:
        raise RuntimeError(f"HA_AUTO_UPDATE_TOKEN missing in {ENV_FILE}")
    base = (env.get("HA_URL") or DEFAULT_HA_URL).rstrip("/")
    state = load_state()
    LOG_DIR.mkdir(parents=True, exist_ok=True)
    rotate_if_big(OUT_FILE)
    for stream in STREAMS:
        old = state.get(stream)
        rng = range_header(old)
        try:
            first, text = fetch(base, token, stream, rng)
        except CursorLost as e:
            log(f"{e}: cursor no longer in the journal, starting again from the last {FIRST_LINES} entries")
            old, rng = None, None
            first, text = fetch(base, token, stream, None)
        n = count_entries(text)
        if args.dry_run:
            print(f"{stream}: {n} new entries (range {'first read' if rng is None else 'after cursor'})")
            continue
        append_lines(OUT_FILE, text)
        state[stream] = next_state(old, first, text)
        save_state(state)
        if rng is None:
            log(f"{stream}: first read, {n} entries")


def main(argv=None) -> int:
    p = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    p.add_argument("--dry-run", action="store_true", help="count what is new, write nothing")
    args = p.parse_args(argv)
    with open(LOCK_FILE, "w") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            return 0
        try:
            run(args)
        except (OSError, RuntimeError, ValueError) as e:
            fails = 1
            try:
                fails += int(FAIL_FILE.read_text().strip() or 0)
            except (OSError, ValueError):
                pass
            if not args.dry_run:
                FAIL_FILE.parent.mkdir(parents=True, exist_ok=True)
                FAIL_FILE.write_text(str(fails))
                log(f"failed ({fails} in a row): {type(e).__name__}: {e}")
            else:
                print(f"failed: {type(e).__name__}: {e}")
            return 1 if fails >= FAIL_AFTER else 0
        FAIL_FILE.unlink(missing_ok=True)
        return 0


if __name__ == "__main__":
    sys.exit(main())
