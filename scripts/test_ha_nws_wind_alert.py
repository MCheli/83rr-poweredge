#!/usr/bin/env python3
"""Unit tests for ha-nws-wind-alert.py (no network).

    python3 -m unittest scripts/test_ha_nws_wind_alert.py
"""

import importlib.util
import unittest
from datetime import datetime, timezone
from pathlib import Path

_spec = importlib.util.spec_from_file_location("nws_alert", Path(__file__).with_name("ha-nws-wind-alert.py"))
n = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(n)

NOW = datetime(2026, 12, 7, 17, 45, tzinfo=timezone.utc)  # 12:45 PM ET


def feat(event="Wind Advisory", onset="2026-12-07T04:00:00-05:00", effective="2026-12-07T03:37:00-05:00",
         ends="2026-12-07T23:00:00-05:00", expires="2026-12-07T17:00:00-05:00", status="Actual", mtype="Update"):
    return {"properties": {"event": event, "onset": onset, "effective": effective, "ends": ends,
                           "expires": expires, "status": status, "messageType": mtype}}


class ActiveWindAlert(unittest.TestCase):
    def test_todays_advisory_active_until_ends_not_expires(self):
        a = n.active_wind_alert([feat()], NOW)
        self.assertEqual(a["event"], "Wind Advisory")
        self.assertEqual(a["ends"], datetime(2026, 12, 8, 4, 0, tzinfo=timezone.utc))

    def test_not_before_onset(self):
        self.assertIsNone(n.active_wind_alert([feat(onset="2026-12-07T13:00:00-05:00")], NOW))

    def test_effective_when_no_onset(self):
        self.assertIsNotNone(n.active_wind_alert([feat(onset=None)], NOW))

    def test_expires_when_no_ends(self):
        a = n.active_wind_alert([feat(ends=None)], NOW)
        self.assertEqual(a["ends"], datetime(2026, 12, 7, 22, 0, tzinfo=timezone.utc))

    def test_over_after_end(self):
        self.assertIsNone(n.active_wind_alert([feat(ends="2026-12-07T12:00:00-05:00")], NOW))

    def test_other_events_tests_and_cancels_ignored(self):
        self.assertIsNone(n.active_wind_alert([feat(event="Flood Watch"), feat(status="Test"),
                                               feat(mtype="Cancel"), feat(event="Wind Chill Advisory")], NOW))

    def test_warning_and_advisory_latest_end_and_both_names(self):
        a = n.active_wind_alert([feat(), feat(event="High Wind Warning", ends="2026-12-08T02:00:00-05:00")], NOW)
        self.assertEqual(a["event"], "High Wind Warning, Wind Advisory")
        self.assertEqual(a["ends"], datetime(2026, 12, 8, 7, 0, tzinfo=timezone.utc))

    def test_tropical_events_count(self):
        for ev in ("Tropical Storm Warning", "Hurricane Warning", "Extreme Wind Warning"):
            self.assertEqual(n.active_wind_alert([feat(event=ev)], NOW)["event"], ev)

    def test_bad_times_ignored(self):
        self.assertIsNone(n.active_wind_alert([feat(onset="soon", effective=None)], NOW))
        self.assertIsNone(n.active_wind_alert([feat(onset="2026-12-07T04:00:00", effective=None)], NOW))  # no offset


def cur(active="off", event="", ts=None):
    return {n.E_ACTIVE: {"state": active}, n.E_EVENT: {"state": event},
            n.E_ENDS: {"state": "x", "attributes": {"timestamp": ts} if ts is not None else {}}}


class Plan(unittest.TestCase):
    A = {"event": "Wind Advisory", "ends": datetime(2026, 12, 8, 4, 0, tzinfo=timezone.utc)}

    def names(self, calls):
        return [f"{d}.{s}" for d, s, _ in calls]

    def test_turn_on_sets_ends_event_then_boolean(self):
        calls = n.plan(cur(), self.A)
        self.assertEqual(self.names(calls), ["input_datetime.set_datetime", "input_text.set_value", "input_boolean.turn_on"])
        self.assertEqual(calls[0][2]["timestamp"], int(self.A["ends"].timestamp()))

    def test_no_change_no_calls(self):
        self.assertEqual(n.plan(cur("on", "Wind Advisory", self.A["ends"].timestamp()), self.A), [])

    def test_extended_alert_updates_ends_only(self):
        self.assertEqual(self.names(n.plan(cur("on", "Wind Advisory", 1.0), self.A)), ["input_datetime.set_datetime"])

    def test_off_clears_boolean_and_event_keeps_ends(self):
        self.assertEqual(self.names(n.plan(cur("on", "Wind Advisory", 5.0), None)),
                         ["input_boolean.turn_off", "input_text.set_value"])
        self.assertEqual(n.plan(cur("off", "", 5.0), None), [])


if __name__ == "__main__":
    unittest.main()
