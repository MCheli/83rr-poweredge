#!/usr/bin/env python3
"""
ha-nws-wind-alert.py - mirror active NWS wind alerts for home into Home Assistant helpers.

Runs on the R630 from cron (every 5 minutes) against the NWS alerts API and the
Home Assistant Yellow's REST API on the LAN.

Why: the front-yard inflatables' wind hold (HA automation "Inflatables High
Wind Shutoff") missed most of the 2026-12-07 Wind Advisory: the house weather
station is sheltered (its gusts run about a third of NWS Norwood's) and the hold
cleared in every short lull. Mark's decision (2026-12-07): an active NWS wind
alert trips the hold on its own and keeps it from clearing until the alert ends.
HA's YAML config isn't in a repo or editable from here, so instead of a RESTful
sensor this job keeps three UI helpers up to date:

  input_boolean.nws_wind_alert_active  on while a matching alert is in effect
  input_datetime.nws_wind_alert_ends   when it ends ('ends', else 'expires')
  input_text.nws_wind_alert_event      e.g. "Wind Advisory" (empty when none)

Matching alerts: Wind Advisory, High Wind Warning, Extreme Wind Warning,
Tropical Storm Warning, Hurricane Warning; status Actual, not a Cancel message;
in effect only from 'onset' (else 'effective') until 'ends' (else 'expires').
The point is zone.home's latitude/longitude, read from HA (/api/config) each
run, so no location is stored here. Requests to api.weather.gov carry a generic
User-Agent and nothing personal.

Fail-safe: on any error (NWS or HA unreachable, bad JSON) nothing is changed
and the error is logged; the job exits non-zero (one ntfy push via
cron-notify.sh) only after 3 failed runs in a row. The automation also treats
the alert as over once input_datetime.nws_wind_alert_ends has passed, so a
dead poller can't hold the inflatables off past the alert's end.

Usage:
  scripts/ha-nws-wind-alert.py --dry-run   # show what it would set
  scripts/ha-nws-wind-alert.py             # what cron runs

Needs in .env (read, never sourced): HA_AUTO_UPDATE_TOKEN (1Password Agents
"HA agent token"). Optional: HA_URL (default http://192.168.1.121:8123).
Stdlib only, no sudo. Changes are logged to logs/ha-nws-wind-alert.log (event,
times, no secrets); quiet runs log nothing.

Cron (mcheli's crontab):
  */5 * * * * /home/mcheli/83rr-poweredge/scripts/cron-notify.sh ha-nws-wind-alert /home/mcheli/83rr-poweredge/scripts/ha-nws-wind-alert.py >/dev/null 2>&1
"""

from __future__ import annotations

import argparse
import fcntl
import json
import os
import sys
import urllib.error
import urllib.request
from datetime import datetime, timezone
from pathlib import Path
from zoneinfo import ZoneInfo

PROJECT_DIR = Path(__file__).resolve().parent.parent
ENV_FILE = Path(os.environ.get("ENV_FILE", PROJECT_DIR / ".env"))
LOG_FILE = Path(os.environ.get("LOG_FILE", PROJECT_DIR / "logs" / "ha-nws-wind-alert.log"))
STATE_FILE = Path(os.environ.get("STATE_FILE", PROJECT_DIR / "logs" / "ha-nws-wind-alert.failures"))
LOCK_FILE = Path(os.environ.get("LOCK_FILE", "/tmp/ha-nws-wind-alert.lock"))
DEFAULT_HA_URL = "http://192.168.1.121:8123"
NWS_URL = "https://api.weather.gov/alerts/active?point={lat:.4f},{lon:.4f}"
USER_AGENT = "home-assistant-inflatables (contact: none)"
LOCAL_TZ = ZoneInfo("America/New_York")
FAIL_AFTER = 3

WIND_EVENTS = ("Wind Advisory", "High Wind Warning", "Extreme Wind Warning",
               "Tropical Storm Warning", "Hurricane Warning")
E_ACTIVE = "input_boolean.nws_wind_alert_active"
E_ENDS = "input_datetime.nws_wind_alert_ends"
E_EVENT = "input_text.nws_wind_alert_event"


def log(msg: str, to_file: bool = False) -> None:
    line = f"[{datetime.now(LOCAL_TZ):%Y-%m-%d %H:%M:%S}] {msg}"
    print(line, flush=True)
    if to_file:
        LOG_FILE.parent.mkdir(parents=True, exist_ok=True)
        with LOG_FILE.open("a") as fh:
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


def _ts(s: str | None) -> datetime | None:
    if not s:
        return None
    try:
        d = datetime.fromisoformat(s)
    except ValueError:
        return None
    return d if d.tzinfo else None


def active_wind_alert(features: list[dict], now: datetime) -> dict | None:
    """The matching alert in effect now with the latest end, as {event, ends}; None if none.

    In effect from onset (else effective) until ends (else expires). Several at
    once (an advisory upgraded to a warning): the latest end wins, and every
    event name in effect is listed.
    """
    hits = []
    for f in features:
        p = f.get("properties") or {}
        if p.get("event") not in WIND_EVENTS or p.get("status") != "Actual" or p.get("messageType") == "Cancel":
            continue
        start = _ts(p.get("onset")) or _ts(p.get("effective"))
        end = _ts(p.get("ends")) or _ts(p.get("expires"))
        if start is None or end is None or not (start <= now < end):
            continue
        hits.append((end, p["event"]))
    if not hits:
        return None
    events = []
    for _, ev in sorted(hits, key=lambda h: WIND_EVENTS.index(h[1]), reverse=True):
        if ev not in events:
            events.append(ev)
    return {"event": ", ".join(events), "ends": max(h[0] for h in hits)}


def plan(current: dict, alert: dict | None) -> list[tuple[str, str, dict]]:
    """HA service calls (domain, service, data) that bring the helpers to `alert`.

    `current` maps entity_id -> state dict (as /api/states returns it). Only
    differences are written, so quiet runs don't touch the recorder.
    """
    calls = []
    active = (current.get(E_ACTIVE) or {}).get("state")
    event = (current.get(E_EVENT) or {}).get("state")
    ends_ts = ((current.get(E_ENDS) or {}).get("attributes") or {}).get("timestamp")
    if alert is None:
        if active != "off":
            calls.append(("input_boolean", "turn_off", {"entity_id": E_ACTIVE}))
        if event not in ("", None):
            calls.append(("input_text", "set_value", {"entity_id": E_EVENT, "value": ""}))
        return calls
    want_ts = int(alert["ends"].timestamp())
    # ends first, then the event name, then the boolean: the automation reads all three on the flip
    if not isinstance(ends_ts, (int, float)) or int(ends_ts) != want_ts:
        calls.append(("input_datetime", "set_datetime", {"entity_id": E_ENDS, "timestamp": want_ts}))
    if event != alert["event"]:
        calls.append(("input_text", "set_value", {"entity_id": E_EVENT, "value": alert["event"][:100]}))
    if active != "on":
        calls.append(("input_boolean", "turn_on", {"entity_id": E_ACTIVE}))
    return calls


def http_json(url: str, headers: dict, body: dict | None = None, timeout: float = 30):
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(url, data=data, method="POST" if body is not None else "GET")
    for k, v in headers.items():
        req.add_header(k, v)
    with urllib.request.urlopen(req, timeout=timeout) as r:
        return json.loads(r.read().decode())


def run(args) -> None:
    env = load_env(ENV_FILE)
    token = os.environ.get("HA_AUTO_UPDATE_TOKEN") or env.get("HA_AUTO_UPDATE_TOKEN", "")
    if not token:
        raise RuntimeError("HA_AUTO_UPDATE_TOKEN not set in .env")
    base = (os.environ.get("HA_URL") or env.get("HA_URL") or DEFAULT_HA_URL).rstrip("/")
    ha = {"Authorization": "Bearer " + token, "Content-Type": "application/json"}

    cfg = http_json(base + "/api/config", ha)
    lat, lon = float(cfg["latitude"]), float(cfg["longitude"])
    nws = http_json(NWS_URL.format(lat=lat, lon=lon),
                    {"User-Agent": USER_AGENT, "Accept": "application/geo+json"})
    if not isinstance(nws.get("features"), list):
        raise ValueError("NWS answer has no features list")
    alert = active_wind_alert(nws["features"], datetime.now(timezone.utc))

    current = {}
    for eid in (E_ACTIVE, E_ENDS, E_EVENT):
        try:
            current[eid] = http_json(f"{base}/api/states/{eid}", ha)
        except urllib.error.HTTPError as e:
            raise RuntimeError(f"{eid} missing in HA (HTTP {e.code}); create the helper first") from None

    calls = plan(current, alert)
    desc = (f"{alert['event']} until {alert['ends'].astimezone(LOCAL_TZ):%Y-%m-%d %H:%M %Z}"
            if alert else "no wind alert")
    if args.dry_run:
        log(f"dry run: {desc}; would call {[f'{d}.{s}' for d, s, _ in calls] or 'nothing'}")
        return
    for domain, service, data in calls:
        http_json(f"{base}/api/services/{domain}/{service}", ha, data)
    if calls:
        log(f"{desc}: {', '.join(f'{d}.{s}' for d, s, _ in calls)}", to_file=True)


def main(argv=None) -> int:
    p = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    p.add_argument("--dry-run", action="store_true", help="show what would be set, change nothing")
    args = p.parse_args(argv)
    with open(LOCK_FILE, "w") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            return 0
        try:
            run(args)
        except (OSError, RuntimeError, ValueError, KeyError, TypeError) as e:
            fails = 1
            try:
                fails += int(STATE_FILE.read_text().strip() or 0)
            except (OSError, ValueError):
                pass
            if not args.dry_run:
                STATE_FILE.parent.mkdir(parents=True, exist_ok=True)
                STATE_FILE.write_text(str(fails))
            log(f"failed ({fails} in a row), nothing changed: {type(e).__name__}: {e}", to_file=True)
            return 1 if fails >= FAIL_AFTER else 0
        STATE_FILE.unlink(missing_ok=True)
        return 0


if __name__ == "__main__":
    sys.exit(main())
