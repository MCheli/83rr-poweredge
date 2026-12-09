#!/usr/bin/env python3
"""Unit tests for ha-printer-jobs.py (synthetic HA history, no network).

    python3 -m unittest scripts/test_ha_printer_jobs.py
"""

import importlib.util
import json
import os
import tempfile
import unittest
from datetime import date, datetime, timedelta, timezone
from pathlib import Path
from zoneinfo import ZoneInfo

_spec = importlib.util.spec_from_file_location("printer_jobs", Path(__file__).with_name("ha-printer-jobs.py"))
p = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(p)

ET = ZoneInfo("America/New_York")
PFX = "dining_x1c_00m09a372500411"
IDS = p.entity_ids(PFX, {f"sensor.{PFX}_{k}" for k in p.SENSORS + tuple(p.TRAYS)} |
                   {f"binary_sensor.{PFX}_{k}" for k in p.BINARY})
DAY = date(2026, 12, 5)
TRAY = {"type": "PLA", "color": "#A3D8E1FF", "name": "Bambu PLA Matte"}


def t(h, m=0, d=DAY):
    """Local wall time on day d -> aware UTC datetime."""
    return datetime(d.year, d.month, d.day, h, m, tzinfo=ET).astimezone(timezone.utc)


class Hist:
    """Build HA /api/history/period-shaped data."""

    def __init__(self):
        self.rows = {}

    def add(self, key, when, state, attrs=None):
        eid = IDS[key]
        self.rows.setdefault(eid, []).append({"entity_id": eid, "state": str(state),
                                              "attributes": attrs or {},
                                              "last_changed": when.isoformat()})
        return self

    def job(self, start, end, final, name="Bracket.gcode.3mf", weight=42.5, length=14.2, layers=120,
            done=None, pauses=(), tray=TRAY):
        self.add("print_status", start, "prepare")
        self.add("task_name", start, name, {"ams_mapping": [{"ams": 0, "tray": 0}]})
        self.add("print_weight", start, 0).add("print_weight", start + timedelta(seconds=8), weight)
        self.add("print_length", start, 0).add("print_length", start + timedelta(seconds=8), length)
        self.add("total_layer_count", start, layers)
        self.add("active_tray", start, tray["name"], tray)
        run = start + timedelta(minutes=5)
        self.add("print_status", run, "running")
        self.add("current_layer", run, 1)
        for a, b in pauses:
            self.add("print_status", a, "pause")
            self.add("current_stage", a, "paused_filament_runout")
            self.add("print_status", b, "running")
            self.add("current_stage", b, "printing")
        if end is not None:
            self.add("current_layer", end - timedelta(minutes=1), done if done is not None else layers)
            self.add("print_progress", end - timedelta(minutes=1), 100 if final == "finish" else 37)
            self.add("print_status", end, final)
            self.add("current_layer", end + timedelta(seconds=30), 0)
        return self

    def data(self):
        for rows in self.rows.values():
            rows.sort(key=lambda r: r["last_changed"])
        return self.rows


def build(h, d=DAY, now=None, first=None):
    now = now or t(12, 0, d + timedelta(days=2))
    hist = h.data()
    if first is None:
        times = [p.parse_ts(r["last_changed"]) for rows in hist.values() for r in rows]
        first = min(times) if times else None
    return p.build_day(d, hist, IDS, first, now)


class Jobs(unittest.TestCase):
    def base(self):
        # Idle well before, so starts are "known".
        return Hist().add("print_status", t(0, 0, DAY - timedelta(days=1)), "idle")

    def test_normal_finish(self):
        out = build(self.base().job(t(17, 51), t(21, 1), "finish"))
        self.assertEqual(len(out["jobs"]), 1)
        j = out["jobs"][0]
        self.assertEqual(j["outcome"], "finished")
        self.assertEqual(j["name"], "Bracket")
        self.assertEqual(j["duration"], "3 h 10 min")
        self.assertEqual(j["filament_weight_g"], 42.5)
        self.assertEqual(j["filament_length_m"], 14.2)
        self.assertEqual((j["layers_done"], j["layers_total"]), (120, 120))
        self.assertEqual(j["filaments"][0]["type"], "PLA")
        self.assertEqual(j["filaments"][0]["colour_name"], "light blue")
        self.assertEqual(out["summary"],
                         "1 print: Bracket, finished 9:01 PM after 3 h 10 min, 43 g light blue Bambu PLA Matte.")
        self.assertTrue(out["complete"])

    def test_failure(self):
        h = self.base().job(t(9), t(10, 30), "failed", done=44)
        h.add("print_error", t(10, 29), "on", {"error_code": "0C00_8005", "description": "Spaghetti detected"})
        j = build(h)["jobs"][0]
        self.assertEqual(j["outcome"], "failed")
        self.assertEqual(j["layers_done"], 44)
        self.assertEqual(j["errors"][0]["detail"]["description"], "Spaghetti detected")
        self.assertIn("failed 10:30 AM after 1 h 30 min at layer 44 of 120", build(h)["summary"])

    def test_cancel_by_error_code(self):
        h = self.base().job(t(9), t(9, 40), "failed", done=10)
        h.add("print_error", t(9, 40), "on", {"code": "0300400C"})
        self.assertEqual(build(h)["jobs"][0]["outcome"], "cancelled")

    def test_cancel_straight_to_idle(self):
        h = self.base().job(t(9), t(9, 40), "idle", done=10)
        j = build(h)["jobs"][0]
        self.assertEqual(j["outcome"], "cancelled")
        self.assertIn("cancelled 9:40 AM", build(h)["summary"])

    def test_pause_resume(self):
        h = self.base().job(t(13), t(16), "finish", pauses=[(t(14), t(14, 25))])
        out = build(h)
        self.assertEqual(len(out["jobs"]), 1)
        j = out["jobs"][0]
        self.assertEqual(j["outcome"], "finished")
        self.assertEqual(j["paused_minutes"], 25)
        self.assertEqual(j["stages_of_note"], ["paused_filament_runout"])
        self.assertIn("paused 25 min", out["summary"])

    def test_job_spanning_midnight(self):
        h = self.base().job(t(22), t(3, 0, DAY + timedelta(days=1)), "finish")
        first_day = build(h, DAY)
        self.assertEqual(first_day["jobs"][0]["outcome"], "in progress")
        self.assertIn("still printing", first_day["summary"])
        next_day = build(h, DAY + timedelta(days=1))
        j = next_day["jobs"][0]
        self.assertEqual(j["outcome"], "finished")
        self.assertEqual(j["duration"], "5 h")
        self.assertEqual(j["start"], t(22).astimezone(ET).isoformat())

    def test_start_predates_history(self):
        # Recording begins mid-print (integration added): first state is already "running".
        h = Hist()
        h.add("print_status", t(18, 39), "running")
        h.add("task_name", t(18, 39), "Dog_Poop_Bag_Dispenser_Right Side (Female).gcode.3mf")
        h.add("start_time", t(18, 39), "unknown")
        h.add("end_time", t(18, 39), t(21, 1).isoformat())
        h.add("print_weight", t(18, 39), 288.46)
        h.add("total_layer_count", t(18, 39), 146)
        h.add("current_layer", t(18, 45), 60)
        h.add("print_progress", t(18, 45), 54)
        h.add("active_tray", t(18, 39), "Bambu PLA Matte", TRAY)
        # Today, as of 6:50 PM: in progress.
        out = build(h, DAY, now=t(18, 50))
        j = out["jobs"][0]
        self.assertEqual(j["outcome"], "in progress")
        self.assertEqual(j["start"], "unknown, before recording began")
        self.assertEqual(j["expected_end"], t(21, 1).astimezone(ET).isoformat())
        self.assertFalse(out["complete"])
        self.assertIn("Dog_Poop_Bag_Dispenser_Right Side (Female), still printing", out["summary"])
        self.assertIn("still printing at 6:50 PM (54%, layer 60 of 146, started before recording began), expected to finish 9:01 PM, 288 g light blue Bambu PLA Matte for the whole print", out["summary"])
        # Later that night it finished: no duration, start still unknown.
        h.add("print_status", t(21, 1), "finish")
        out = build(h, DAY, now=t(23, 0))
        j = out["jobs"][0]
        self.assertEqual(j["outcome"], "finished")
        self.assertIsNone(j["duration"])
        self.assertIn("(start unknown, before recording began)", out["summary"])

    def test_no_prints(self):
        out = build(self.base())
        self.assertEqual(out["jobs"], [])
        self.assertEqual(out["summary"], "No prints.")

    def test_job_ending_previous_day_not_listed(self):
        h = self.base().job(t(20, 0, DAY - timedelta(days=1)), t(23, 0, DAY - timedelta(days=1)), "finish")
        self.assertEqual(build(h)["jobs"], [])

    def test_two_jobs_and_unavailable_gap(self):
        h = self.base().job(t(8), t(9), "finish", name="A.3mf").job(t(10), t(12), "finish", name="B.gcode.3mf")
        h.add("print_status", t(11), "unavailable")  # HA restart mid-print keeps the job open
        out = build(h)
        self.assertEqual([j["name"] for j in out["jobs"]], ["A", "B"])
        self.assertTrue(out["summary"].startswith("2 prints: A, finished 9:00 AM after 1 h"))


class Files(unittest.TestCase):
    def test_write_day_manifest_last_and_shape(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            now = t(18, 50)
            payload = {"date": "2026-12-05", "summary": "No prints.", "jobs": [], "complete": False}
            ddir = p.write_day(root, DAY, payload, "ok", now)
            self.assertEqual(ddir, root / "3d-printer" / "2026" / "2026-12-05")
            m = json.loads((ddir / "manifest.json").read_text())
            self.assertEqual(m["machine"], "3d-printer")
            self.assertEqual(m["generator"], f"83rr-poweredge ha-printer-jobs/{p.VERSION}")
            self.assertEqual((m["complete"], m["partial"]), (False, True))
            self.assertEqual(m["sources"], {"printer": {"status": "ok", "count": 0}})
            self.assertEqual(m["files"][0]["name"], "printer.json")
            self.assertGreaterEqual(os.stat(ddir / "manifest.json").st_mtime_ns,
                                    os.stat(ddir / "printer.json").st_mtime_ns)
            self.assertEqual(oct(os.stat(ddir / "printer.json").st_mode & 0o777), "0o644")
            self.assertFalse([x for x in os.listdir(ddir) if x.startswith(".")])

    def test_days_to_run_skips_before_recording(self):
        class A:
            date = None
            backfill = False
        now = t(18, 50, date(2026, 12, 9))
        days = p.days_to_run(A, now, t(18, 39, date(2026, 12, 9)))
        self.assertEqual(days, [date(2026, 12, 9)])
        days = p.days_to_run(A, now, t(1, 0, date(2026, 12, 1)))
        self.assertEqual(days, [date(2026, 12, 6), date(2026, 12, 7), date(2026, 12, 8), date(2026, 12, 9)])

    def test_find_prefix(self):
        states = [{"entity_id": "sensor.other"}, {"entity_id": f"sensor.{PFX}_print_status"}]
        self.assertEqual(p.find_prefix(states), PFX)


if __name__ == "__main__":
    unittest.main()
