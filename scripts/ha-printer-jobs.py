#!/usr/bin/env python3
"""
ha-printer-jobs.py - what printed on the Bambu Lab X1 Carbon, one raw dump per day.

Runs on the R630 from cron (22:40 America/New_York) and reads the printer's
history from Home Assistant (ha-bambulab integration) over the LAN REST API.
GET only: /api/states and /api/history/period. It never calls a service.

For each local day (America/New_York) it writes, into the AI Context raw
folder (/data/ai-context/raw, layout in its README.md):

  3d-printer/YYYY/YYYY-MM-DD/printer.json   # summary + jobs
  3d-printer/YYYY/YYYY-MM-DD/manifest.json  # written last
  3d-printer/README.md                      # kept in step with this script

A job belongs to the day it ended. A job still printing when the day ended
(or now, for today) is listed for that day as "in progress". History is read
from 48 h before the day starts, so overnight jobs are whole. When a job was
already printing at the first state HA recorded for the printer, its start is
"unknown, before recording began" (never guessed).

Each run rewrites today, yesterday and the two days before (late finishes,
outages). --backfill rewrites every day HA still has history for (about 10
days); --date YYYY-MM-DD does one day. Days that end before HA's first
recorded printer state are skipped (nothing written).

Outcomes: finished (print_status finish), failed (failed), cancelled (failed
with Bambu's "cancelled" error code, or running/pause straight to idle),
in progress. Bambu reports a cancel as "failed"; when the integration exposes
no error code the two can't be told apart and the job says "failed".

Usage:
  scripts/ha-printer-jobs.py                 # what cron runs
  scripts/ha-printer-jobs.py --dry-run       # print printer.json for each day, write nothing
  scripts/ha-printer-jobs.py --date 2026-12-09
  scripts/ha-printer-jobs.py --backfill

Needs in .env (read, never sourced): HA_AUTO_UPDATE_TOKEN (the long-lived
token ha-auto-update.py uses). Optional env: HA_URL (default
http://192.168.1.121:8123), RAW_DIR (default /data/ai-context/raw),
PRINTER_PREFIX (entity prefix; default: found by the _print_status suffix).
No sudo. Log: logs/ha-printer-jobs.log (no secrets).

Cron (mcheli's crontab; the server runs on UTC, --at-hour 22 keeps the firing
that is 22:xx in New York):
  40 2,3 * * * .../scripts/cron-notify.sh ha-printer-jobs .../scripts/ha-printer-jobs.py --at-hour 22
"""

from __future__ import annotations

import argparse
import json
import os
import sys
import urllib.error
import urllib.parse
import urllib.request
from datetime import date, datetime, timedelta, timezone
from pathlib import Path
from zoneinfo import ZoneInfo

VERSION = "1.0.0"
GENERATOR = f"83rr-poweredge ha-printer-jobs/{VERSION}"
MACHINE = "3d-printer"
PROJECT_DIR = Path(__file__).resolve().parent.parent
ENV_FILE = Path(os.environ.get("ENV_FILE", PROJECT_DIR / ".env"))
LOG_FILE = Path(os.environ.get("LOG_FILE", PROJECT_DIR / "logs" / "ha-printer-jobs.log"))
DEFAULT_HA_URL = "http://192.168.1.121:8123"
DEFAULT_RAW_DIR = "/data/ai-context/raw"
LOCAL_TZ = ZoneInfo("America/New_York")
USER_AGENT = f"ha-printer-jobs/{VERSION}"
LOOKBACK = timedelta(hours=48)
HISTORY_DAYS = 11          # HA's recorder keeps ~10 days
DEFAULT_DAYS = 4           # today + the three days before

ACTIVE = {"prepare", "running", "pause", "slicing", "init"}
TERMINAL = {"finish", "failed"}
NO_DATA = {"unavailable", "unknown", "", None}
# Bambu's print_error for a print stopped by the user (0x0300400C).
CANCEL_CODES = {"0300400c", "50348044", "0300_400c"}

# Entity suffixes read (after the printer prefix, e.g. "dining_x1c_<serial>").
SENSORS = ("print_status", "task_name", "current_stage", "print_progress", "start_time", "end_time",
           "current_layer", "total_layer_count", "print_weight", "print_length", "active_tray")
BINARY = ("print_error", "hms_errors")
TRAYS = [f"ams_{a}_tray_{t}" for a in (1, 2, 3, 4) for t in (1, 2, 3, 4)] + ["externalspool_external_spool"]
NOISE_ATTRS = {"friendly_name", "device_class", "icon", "options", "Count", "count"}

COLOURS = {  # rough names for AMS hex colours
    "black": (0, 0, 0), "white": (255, 255, 255), "grey": (128, 128, 128), "light grey": (200, 200, 200),
    "dark grey": (64, 64, 64), "red": (200, 30, 30), "orange": (240, 130, 20), "yellow": (240, 220, 40),
    "green": (40, 160, 60), "dark green": (20, 80, 40), "light blue": (160, 210, 230), "blue": (30, 80, 200),
    "navy": (20, 30, 90), "purple": (120, 50, 160), "pink": (240, 150, 190), "brown": (120, 70, 30),
    "beige": (220, 200, 160), "gold": (200, 160, 60), "silver": (170, 170, 175), "teal": (0, 130, 130),
}


class Unavailable(Exception):
    """Home Assistant could not be reached or refused the request."""


# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

_log_fh = None


def log(msg: str) -> None:
    line = f"[{datetime.now(LOCAL_TZ):%Y-%m-%d %H:%M:%S}] {msg}"
    print(line, file=sys.stderr, flush=True)
    if _log_fh:
        _log_fh.write(line + "\n")
        _log_fh.flush()


def load_env(path: Path) -> dict:
    """KEY=value lines of .env, without sourcing it."""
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


def parse_ts(s: str) -> datetime:
    return datetime.fromisoformat(s.replace("Z", "+00:00"))


def local_iso(dt: datetime | None) -> str | None:
    return dt.astimezone(LOCAL_TZ).isoformat(timespec="seconds") if dt else None


def clock(dt: datetime) -> str:
    """9:01 PM"""
    return dt.astimezone(LOCAL_TZ).strftime("%I:%M %p").lstrip("0")


def day_bounds(d: date) -> tuple[datetime, datetime]:
    start = datetime(d.year, d.month, d.day, tzinfo=LOCAL_TZ)
    nxt = d + timedelta(days=1)
    return start, datetime(nxt.year, nxt.month, nxt.day, tzinfo=LOCAL_TZ)


def fmt_duration(td: timedelta | None) -> str | None:
    if td is None:
        return None
    mins = int(round(td.total_seconds() / 60))
    h, m = divmod(mins, 60)
    if h and m:
        return f"{h} h {m} min"
    return f"{h} h" if h else f"{m} min"


def num(v) -> float | None:
    try:
        f = float(v)
    except (TypeError, ValueError):
        return None
    return f


def colour_name(hexstr: str | None) -> str | None:
    if not hexstr or not isinstance(hexstr, str):
        return None
    h = hexstr.lstrip("#")
    if len(h) < 6:
        return None
    try:
        rgb = tuple(int(h[i:i + 2], 16) for i in (0, 2, 4))
    except ValueError:
        return None
    return min(COLOURS, key=lambda n: sum((a - b) ** 2 for a, b in zip(COLOURS[n], rgb)))


def clean_name(task: str | None) -> str | None:
    if not task or task in NO_DATA:
        return None
    name = task
    for suf in (".gcode.3mf", ".3mf", ".gcode.gco", ".gcode"):
        if name.lower().endswith(suf):
            name = name[: -len(suf)]
            break
    return name


# ---------------------------------------------------------------------------
# Home Assistant (GET only)
# ---------------------------------------------------------------------------

class HA:
    def __init__(self, url: str, token: str):
        self.url = url.rstrip("/")
        self.token = token

    def get(self, path: str):
        req = urllib.request.Request(self.url + path, method="GET", headers={
            "Authorization": f"Bearer {self.token}", "User-Agent": USER_AGENT})
        try:
            with urllib.request.urlopen(req, timeout=90) as r:
                return json.load(r)
        except (urllib.error.URLError, OSError, ValueError) as e:
            raise Unavailable(f"GET {path.split('?')[0]}: {e.__class__.__name__}: {getattr(e, 'code', '') or e}")

    def states(self) -> list[dict]:
        return self.get("/api/states")

    def history(self, entity_ids: list[str], start: datetime, end: datetime) -> dict[str, list[dict]]:
        q = urllib.parse.urlencode({
            "filter_entity_id": ",".join(entity_ids),
            "end_time": end.astimezone(timezone.utc).isoformat(),
            "significant_changes_only": "0",
        })
        ts = urllib.parse.quote(start.astimezone(timezone.utc).isoformat())
        data = self.get(f"/api/history/period/{ts}?{q}")
        out: dict[str, list[dict]] = {}
        for series in data or []:
            if series:
                out[series[0]["entity_id"]] = series
        return out


def find_prefix(states: list[dict]) -> str | None:
    """'dining_x1c_<serial>' from sensor.<prefix>_print_status (the first Bambu printer)."""
    env = os.environ.get("PRINTER_PREFIX")
    if env:
        return env
    for s in sorted(states, key=lambda s: s["entity_id"]):
        eid = s["entity_id"]
        if eid.startswith("sensor.") and eid.endswith("_print_status") and "x1c" in eid:
            return eid[len("sensor."):-len("_print_status")]
    for s in sorted(states, key=lambda s: s["entity_id"]):
        eid = s["entity_id"]
        if eid.startswith("sensor.") and eid.endswith("_print_status"):
            return eid[len("sensor."):-len("_print_status")]
    return None


def entity_ids(prefix: str, existing: set[str]) -> dict[str, str]:
    """key -> entity_id for every entity of interest that exists."""
    out = {}
    for k in SENSORS + tuple(TRAYS):
        eid = f"sensor.{prefix}_{k}"
        if eid in existing:
            out[k] = eid
    for k in BINARY:
        eid = f"binary_sensor.{prefix}_{k}"
        if eid in existing:
            out[k] = eid
    return out


# ---------------------------------------------------------------------------
# Job reconstruction (pure; tested with synthetic history)
# ---------------------------------------------------------------------------

def _series(hist: dict[str, list[dict]], ids: dict[str, str], key: str) -> list[tuple[datetime, str, dict]]:
    eid = ids.get(key)
    rows = hist.get(eid, []) if eid else []
    out = [(parse_ts(r.get("last_changed") or r["last_updated"]), r.get("state"), r.get("attributes") or {})
           for r in rows]
    out.sort(key=lambda x: x[0])
    return out


def value_at(series, t: datetime, valid=lambda s: s not in NO_DATA):
    """Last valid (time, state, attrs) at or before t."""
    best = None
    for row in series:
        if row[0] > t:
            break
        if valid(row[1]):
            best = row
    return best


def rows_between(series, a: datetime, b: datetime):
    """Rows in [a, b], plus the row in force at a."""
    before = value_at(series, a)
    rows = [r for r in series if a < r[0] <= b]
    return ([before] if before else []) + rows


def segment_jobs(status_series, window_end: datetime) -> list[dict]:
    """Split print_status history into jobs.

    A job opens on a valid state in ACTIVE after a non-active one (or at the
    first recorded state) and closes at the first finish/failed/idle after it.
    unavailable/unknown/offline in between keep the job open.
    """
    jobs = []
    cur = None
    first_t = status_series[0][0] if status_series else None
    for t, st, _a in status_series:
        if t > window_end:
            break
        if st in NO_DATA or st == "offline":
            continue
        if st in ACTIVE:
            if cur is None:
                cur = {"start": t, "start_known": t != first_t, "pauses": [], "end": None, "status": None}
            if st == "pause":
                if not cur["pauses"] or cur["pauses"][-1][1] is not None:
                    cur["pauses"].append([t, None])
            elif cur["pauses"] and cur["pauses"][-1][1] is None:
                cur["pauses"][-1][1] = t
            continue
        if cur is not None and (st in TERMINAL or st == "idle"):
            cur["end"] = t
            cur["status"] = st
            if cur["pauses"] and cur["pauses"][-1][1] is None:
                cur["pauses"][-1][1] = t
            jobs.append(cur)
            cur = None
    if cur is not None:
        jobs.append(cur)
    return jobs


def _error_details(series, a: datetime, b: datetime, label: str) -> list[dict]:
    out = []
    seen = set()
    for t, st, attrs in rows_between(series, a, b):
        if st != "on":
            continue
        detail = {k: v for k, v in attrs.items() if k not in NOISE_ATTRS}
        key = json.dumps(detail, sort_keys=True)
        if key in seen:
            continue
        seen.add(key)
        out.append({"source": label, "time": local_iso(max(t, a)), "detail": detail})
    return out


def _is_cancel(errors: list[dict]) -> bool:
    for e in errors:
        blob = json.dumps(e.get("detail", {})).lower()
        if "cancel" in blob or any(c in blob for c in CANCEL_CODES):
            return True
    return False


def _filament_from_attrs(attrs: dict, state: str | None) -> dict | None:
    if not attrs and not state:
        return None
    if attrs.get("empty") is True:
        return None
    blank = lambda v: v in NO_DATA or str(v).strip().lower() in {"empty", "none", "unknown"}  # noqa: E731
    name = attrs.get("name") if not blank(attrs.get("name")) else (None if blank(state) else state)
    if not name and blank(attrs.get("type")):
        return None
    colour = attrs.get("color")
    return {"type": attrs.get("type"), "name": name, "colour": colour, "colour_name": colour_name(colour)}


def describe_job(job: dict, hist, ids, upto: datetime, first_record: datetime | None, now: datetime) -> dict:
    s = lambda k: _series(hist, ids, k)  # noqa: E731
    start, end = job["start"], job["end"]
    seen_to = min(end, upto) if end else min(upto, now)
    in_progress = end is None or end > upto

    # Name: the task in force during the job.
    task_row = value_at(s("task_name"), seen_to) or value_at(s("task_name"), seen_to + timedelta(minutes=2))
    name = clean_name(task_row[1]) if task_row else None

    # Printer-reported start time beats our first observation.
    start_known = job["start_known"]
    start_dt = start if start_known else None
    st_row = value_at(s("start_time"), seen_to)
    if st_row:
        try:
            reported = parse_ts(st_row[1])
            # Only a start that fits this job: up to 30 min before we saw it begin (prepare
            # phase) when we saw the start, else any time before it was first recorded.
            fits = (start - timedelta(minutes=30) <= reported <= start + timedelta(minutes=10)) if start_known \
                else (start - LOOKBACK <= reported <= start)
            if fits:
                start_dt, start_known = reported, True
        except (TypeError, ValueError):
            pass

    # Per-job numbers: last valid non-zero value while the job ran (they persist after finish).
    def last_num(key, positive=True, at=None):
        row = value_at(s(key), at or seen_to,
                       valid=lambda v: num(v) is not None and (num(v) > 0 or not positive))
        if row and row[0] >= start - timedelta(minutes=5):
            return num(row[1])
        if row and not start_known:   # job began before recording: anything recorded counts
            return num(row[1])
        return None

    weight = last_num("print_weight")
    length = last_num("print_length")
    total_layers = last_num("total_layer_count")
    # Layers/progress: take them just before the terminal state (the printer resets them after).
    pre_end = seen_to - timedelta(seconds=1) if (end and not in_progress) else seen_to
    layer = last_num("current_layer", positive=False, at=pre_end)
    progress = last_num("print_progress", positive=False, at=pre_end)
    if end and not in_progress and job["status"] == "finish":
        if total_layers:
            layer = total_layers
        progress = 100.0

    # Filament(s): active_tray during the job, else the trays named in ams_mapping.
    filaments, seen = [], set()
    for _t, st, attrs in rows_between(s("active_tray"), start, seen_to):
        f = _filament_from_attrs(attrs, st)
        if f:
            k = (f["type"], f["name"], f["colour"])
            if k not in seen:
                seen.add(k)
                filaments.append(f)
    if not filaments and task_row:
        for m in task_row[2].get("ams_mapping") or []:
            try:
                key = f"ams_{int(m['ams']) + 1}_tray_{int(m['tray']) + 1}"
            except (KeyError, TypeError, ValueError):
                continue
            row = value_at(s(key), seen_to)
            f = _filament_from_attrs(row[2], row[1]) if row else None
            if f:
                k = (f["type"], f["name"], f["colour"])
                if k not in seen:
                    seen.add(k)
                    filaments.append(f)

    errors = _error_details(s("print_error"), start, seen_to, "print_error") + \
        _error_details(s("hms_errors"), start, seen_to, "hms_errors")
    stages = []
    for _t, st, _a in rows_between(s("current_stage"), start, seen_to):
        if st and st not in NO_DATA and (st.startswith("paused_") or "error" in st) and st not in stages:
            stages.append(st)

    if in_progress:
        outcome = "in progress"
    elif job["status"] == "finish":
        outcome = "finished"
    elif job["status"] == "failed":
        outcome = "cancelled" if _is_cancel(errors) else "failed"
    else:  # straight to idle from running/pause
        outcome = "cancelled"

    pauses = []
    paused_total = timedelta()
    for a, b in job["pauses"]:
        b_eff = b if b is not None and b <= seen_to else seen_to
        if a > seen_to:
            continue
        paused_total += b_eff - a
        pauses.append({"from": local_iso(a), "to": local_iso(b) if b is not None and b <= seen_to else None})

    duration = (seen_to - start_dt) if start_dt else None
    expected_end = None
    if in_progress:
        er = value_at(s("end_time"), seen_to)
        if er:
            try:
                expected_end = local_iso(parse_ts(er[1]))
            except (TypeError, ValueError):
                pass

    if start_known:
        start_text = local_iso(start_dt)
    elif first_record is not None and abs((start - first_record).total_seconds()) < 120:
        start_text = "unknown, before recording began"
    else:
        start_text = "unknown, before the history read for this day"

    return {
        "name": name,
        "task_file": task_row[1] if task_row else None,
        "start": start_text,
        "first_seen": local_iso(start),
        "end": None if in_progress else local_iso(end),
        "duration": fmt_duration(duration) if not in_progress else None,
        "duration_minutes": round(duration.total_seconds() / 60) if (duration and not in_progress) else None,
        "elapsed_so_far": fmt_duration(duration) if in_progress and duration else None,
        "as_of": local_iso(seen_to) if in_progress else None,
        "expected_end": expected_end,
        "outcome": outcome,
        "final_status": None if in_progress else job["status"],
        "progress_percent": progress,
        "layers_done": int(layer) if layer is not None else None,
        "layers_total": int(total_layers) if total_layers is not None else None,
        "filament_weight_g": weight,
        "filament_length_m": length,
        "filaments": filaments,
        "pauses": pauses,
        "paused_minutes": round(paused_total.total_seconds() / 60) if pauses else 0,
        "stages_of_note": stages,
        "errors": errors,
    }


def job_sentence(j: dict) -> str:
    name = j["name"] or "an unnamed job"
    fil = ", ".join(" ".join(x for x in (f.get("colour_name"), f.get("name") or f.get("type")) if x)
                    for f in j["filaments"]) or None
    grams = f"{int(j['filament_weight_g'] + 0.5)} g" if j["filament_weight_g"] else None
    material = " ".join(x for x in (grams, fil) if x)
    if j["outcome"] == "in progress":
        detail = []
        if j["progress_percent"] is not None:
            detail.append(f"{j['progress_percent']:g}%")
        if j["layers_done"] is not None and j["layers_total"]:
            detail.append(f"layer {j['layers_done']} of {j['layers_total']}")
        if j["start"].startswith("unknown"):
            detail.append("started before recording began")
        else:
            detail.append(f"started {clock(parse_ts(j['start']))}")
        s = f"{name}, still printing at {clock(parse_ts(j['as_of']))} ({', '.join(detail)})"
        if j["expected_end"]:
            s += f", expected to finish {clock(parse_ts(j['expected_end']))}"
        if material:
            s += f", {material} for the whole print"
        return s
    verb = {"finished": "finished", "failed": "failed", "cancelled": "cancelled"}[j["outcome"]]
    s = f"{name}, {verb} {clock(parse_ts(j['end']))}"
    if j["duration"]:
        s += f" after {j['duration']}"
    elif j["start"].startswith("unknown"):
        s += " (start unknown, before recording began)"
    if j["outcome"] != "finished" and j["layers_done"] is not None and j["layers_total"]:
        s += f" at layer {j['layers_done']} of {j['layers_total']}"
    if j["paused_minutes"]:
        s += f", paused {fmt_duration(timedelta(minutes=j['paused_minutes']))}"
    if material:
        s += f", {material}" + (" planned" if j["outcome"] != "finished" else "")
    return s


def build_day(d: date, hist, ids, first_record: datetime | None, now: datetime) -> dict:
    """printer.json content for local day d (pure)."""
    day_start, day_end = day_bounds(d)
    upto = min(day_end, now)
    jobs_raw = segment_jobs(_series(hist, ids, "print_status"), upto)
    jobs = []
    for job in jobs_raw:
        ended_in_day = job["end"] is not None and day_start <= job["end"] < upto
        ended_on_time = job["end"] is not None and job["end"] < upto
        running_at_upto = (job["end"] is None or job["end"] >= upto) and job["start"] < upto
        if ended_in_day or (running_at_upto and not ended_on_time):
            if job["end"] is not None and job["end"] >= upto:
                job = dict(job, end=None, status=None)
            jobs.append(describe_job(job, hist, ids, upto, first_record, now))
    jobs.sort(key=lambda j: j["end"] or "9999")

    if not jobs:
        summary = "No prints."
    else:
        n = len(jobs)
        summary = f"{n} print{'s' if n != 1 else ''}: " + "; ".join(job_sentence(j) for j in jobs) + "."
    return {
        "date": d.isoformat(),
        "printer": "Bambu Lab X1 Carbon (dining room)",
        "summary": summary,
        "jobs": jobs,
        "recording_began": local_iso(first_record),
        "complete": now >= day_end,
        "as_of": local_iso(upto),
        "source": "Home Assistant history (ha-bambulab integration), read-only",
    }


# ---------------------------------------------------------------------------
# Writing
# ---------------------------------------------------------------------------

README_TEXT = """---
title: 3d-printer raw dumps
updated: {today}
source: generated
---

# 3d-printer — what printed on the Bambu Lab X1 Carbon

Written by `scripts/ha-printer-jobs.py` in the 83rr-poweredge repo, on the R630 (cron 22:40 America/New_York),
from Home Assistant's history of the printer (ha-bambulab integration; read-only, GET requests only).

## Files
```
3d-printer/YYYY/YYYY-MM-DD/
  printer.json    # summary + jobs for that local day
  manifest.json   # written last
```

`printer.json`:
- `summary`: plain English, e.g. "1 print: Bracket, finished 9:01 PM after 3 h 10 min, 42 g light blue Bambu PLA Matte."
  or "No prints."
- `jobs`: one per print that **ended** that day, plus any still printing at the end of the day (`outcome`
  "in progress"; it shows again, finished, on the day it ended). Fields: `name`, `start` (local ISO time, or
  "unknown, before recording began"), `end`, `duration`, `outcome` (finished, failed, cancelled, in progress),
  `progress_percent`, `layers_done`/`layers_total`, `filament_weight_g` and `filament_length_m` (the slicer's
  figures for the whole print), `filaments` (AMS tray type, name, colour hex and a rough colour name),
  `pauses`, `errors` (print error / HMS details seen during the job), `stages_of_note` (paused_* stages).
- `complete` is false for today (the manifest says `partial: true`); the next nightly runs rewrite the last four
  days, so late finishes are caught.

## Notes for the diary
- Bambu reports a user-cancelled print as "failed"; it is called "cancelled" only when the error code says so or
  the printer went straight back to idle.
- Recording began on 2026-12-09 at about 6:39 PM ET (when the integration was added). No folder exists for
  earlier days; that is not a gap.
- `sources.printer.status` in the manifest: `ok` (history read; jobs may be empty), `empty` (no printer history
  for the day), `unavailable` (Home Assistant could not be reached; written only when no earlier dump exists),
  `error`.
"""


def write_json_atomic(path: Path, data) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_name(f".{path.name}.tmp")
    tmp.write_text(json.dumps(data, indent=1, ensure_ascii=False) + "\n")
    os.chmod(tmp, 0o644)
    os.replace(tmp, path)


def write_text_if_changed(path: Path, text: str) -> None:
    if path.exists() and path.read_text() == text:
        return
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_name(f".{path.name}.tmp")
    tmp.write_text(text)
    os.chmod(tmp, 0o644)
    os.replace(tmp, path)


def day_dir(root: Path, d: date) -> Path:
    return root / MACHINE / f"{d:%Y}" / d.isoformat()


def manifest(d: date, now: datetime, status: str, count: int, complete: bool) -> dict:
    m = {
        "machine": MACHINE,
        "date": d.isoformat(),
        "generated_at": now.astimezone(LOCAL_TZ).isoformat(timespec="seconds"),
        "generator": GENERATOR,
        "complete": complete,
    }
    if not complete:
        m["partial"] = True
    m["files"] = [{
        "name": "printer.json", "kind": "3d-printer",
        "description": "Bambu Lab X1 Carbon prints that day: plain-English summary, then each job's name, "
                       "start/end, duration, outcome (finished/failed/cancelled/in progress), filament weight "
                       "and length, layers, AMS filament(s), pauses and errors.",
    }]
    m["sources"] = {"printer": {"status": status, "count": count}}
    return m


def write_day(root: Path, d: date, payload: dict, status: str, now: datetime) -> Path:
    ddir = day_dir(root, d)
    ddir.mkdir(parents=True, exist_ok=True)
    os.chmod(ddir, 0o775)
    for p in (ddir.parent, ddir.parent.parent):
        if p.exists():
            os.chmod(p, 0o775)
    write_json_atomic(ddir / "printer.json", payload)
    write_json_atomic(ddir / "manifest.json",
                      manifest(d, now, status, len(payload.get("jobs", [])), payload.get("complete", False)))
    return ddir


# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------

def first_recorded(ha: HA, status_id: str, now: datetime) -> datetime | None:
    hist = ha.history([status_id], now - timedelta(days=HISTORY_DAYS), now)
    rows = hist.get(status_id) or []
    times = [parse_ts(r.get("last_changed") or r["last_updated"]) for r in rows]
    return min(times) if times else None


def days_to_run(args, now: datetime, first_record: datetime | None) -> list[date]:
    today = now.astimezone(LOCAL_TZ).date()
    if args.date:
        return [date.fromisoformat(args.date)]
    n = HISTORY_DAYS if args.backfill else DEFAULT_DAYS
    days = [today - timedelta(days=i) for i in range(n - 1, -1, -1)]
    if first_record is not None:
        days = [d for d in days if day_bounds(d)[1] > first_record]
    else:
        days = [today]
    return days


def main(argv=None) -> int:
    global _log_fh
    p = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    p.add_argument("--date", help="one local day, YYYY-MM-DD")
    p.add_argument("--backfill", action="store_true", help="every day HA still has history for")
    p.add_argument("--dry-run", action="store_true", help="print printer.json for each day, write nothing")
    p.add_argument("--at-hour", type=int, help="exit unless it is this hour in America/New_York (cron on UTC)")
    args = p.parse_args(argv)

    now = datetime.now(timezone.utc)
    if args.at_hour is not None and now.astimezone(LOCAL_TZ).hour != args.at_hour:
        return 0
    if not args.dry_run:
        LOG_FILE.parent.mkdir(parents=True, exist_ok=True)
        _log_fh = open(LOG_FILE, "a")

    env = load_env(ENV_FILE)
    token = os.environ.get("HA_AUTO_UPDATE_TOKEN") or env.get("HA_AUTO_UPDATE_TOKEN", "")
    url = os.environ.get("HA_URL") or env.get("HA_URL") or DEFAULT_HA_URL
    root = Path(os.environ.get("RAW_DIR") or DEFAULT_RAW_DIR)
    if not token:
        log("ERROR: HA_AUTO_UPDATE_TOKEN missing from .env")
        return 2
    if not args.dry_run and not root.is_dir():
        log(f"ERROR: raw folder {root} missing")
        return 2
    ha = HA(url, token)

    try:
        states = ha.states()
        prefix = find_prefix(states)
        if not prefix:
            raise Unavailable("no sensor.*_print_status entity (is the Bambu Lab integration loaded?)")
        ids = entity_ids(prefix, {s["entity_id"] for s in states})
        first_record = first_recorded(ha, ids["print_status"], now)
    except Unavailable as e:
        log(f"Home Assistant unavailable: {e}")
        if not args.dry_run:
            today = now.astimezone(LOCAL_TZ).date()
            ddir = day_dir(root, today)
            if not (ddir / "manifest.json").exists():
                write_day(root, today, {"date": today.isoformat(), "summary": "Printer history unavailable "
                                        "(Home Assistant could not be reached).", "jobs": [], "complete": False},
                          "unavailable", now)
                log(f"wrote {ddir} (unavailable)")
        return 1

    rc = 0
    for d in days_to_run(args, now, first_record):
        day_start, day_end = day_bounds(d)
        try:
            hist = ha.history(sorted(ids.values()), day_start - LOOKBACK, min(day_end, now))
            payload = build_day(d, hist, ids, first_record, now)
            has_data = bool(hist.get(ids["print_status"]))
            status = "ok" if has_data else "empty"
        except Unavailable as e:
            log(f"{d}: Home Assistant unavailable: {e}; kept what was there")
            rc = 1
            continue
        except Exception as e:  # noqa: BLE001 - one bad day must not stop the others
            log(f"{d}: ERROR {e.__class__.__name__}: {e}")
            payload = {"date": d.isoformat(), "summary": "Printer history could not be processed.",
                       "jobs": [], "complete": now >= day_end}
            status, rc = "error", 1
        if args.dry_run:
            print(json.dumps(payload, indent=1, ensure_ascii=False))
            continue
        ddir = write_day(root, d, payload, status, now)
        log(f"{d}: {status}, {len(payload['jobs'])} job(s) -> {ddir}")

    if not args.dry_run:
        write_text_if_changed(root / MACHINE / "README.md",
                              README_TEXT.replace("{today}", "2026-12-09"))
    return rc


if __name__ == "__main__":
    sys.exit(main())
