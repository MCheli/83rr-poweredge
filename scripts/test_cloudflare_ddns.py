#!/usr/bin/env python3
"""Unit tests for cloudflare-ddns.py (no network).

    python3 -m unittest scripts/test_cloudflare_ddns.py
"""

import importlib.util
import os
import tempfile
import unittest
from pathlib import Path

_spec = importlib.util.spec_from_file_location("cfddns", Path(__file__).with_name("cloudflare-ddns.py"))
d = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(d)

OLD, NEW = "198.51.100.7", "93.184.216.34"  # made-up old address (documentation range), a public new one


def rec(i, name, content, proxied=True, ttl=1, rtype="A"):
    return {"id": f"id{i}", "type": rtype, "name": name, "content": content, "proxied": proxied, "ttl": ttl}


def zone_records():
    return [
        rec(1, "www.markcheli.com", OLD),
        rec(2, "minecraft.markcheli.com", OLD, proxied=False),
        rec(3, "ark.markcheli.com", OLD, proxied=False, ttl=300),
        rec(4, "logs.ops.markcheli.com", "192.168.1.179", proxied=False, ttl=300),
        rec(5, "elsewhere.markcheli.com", "8.8.8.8"),
    ]


class FakeCf:
    def __init__(self, records, fail_ids=()):
        self.records, self.fail_ids, self.patched = records, set(fail_ids), []

    def __call__(self, token):  # stands in for the Cloudflare class
        self.token = token
        return self

    def zone_id(self):
        return "zone1"

    def a_records(self, zone):
        return [dict(r) for r in self.records]

    def set_content(self, zone, record_id, content):
        if record_id in self.fail_ids:
            raise d.DdnsError("HTTP 500")
        r = next(r for r in self.records if r["id"] == record_id)
        r["content"] = content
        self.patched.append(record_id)
        return dict(r)


class Base(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        d.STATE_FILE = Path(self.tmp.name) / "state.json"
        d.LOG_FILE = Path(self.tmp.name) / "log"
        os.environ["CLOUDFLARE_API_TOKEN"] = "test-token"
        self.addCleanup(os.environ.pop, "CLOUDFLARE_API_TOKEN", None)
        self.pushes = []

    def go(self, cf, ip=NEW, dry_run=False, from_ip=None):
        return d.run(dry_run, from_ip, cf_factory=cf, lookup=lambda: ip, notify=lambda *a: self.pushes.append(a))


class PublicAddress(unittest.TestCase):
    def test_accepts_only_public_ipv4(self):
        self.assertEqual(d.public_ipv4(" 93.184.216.34\n"), NEW)
        for bad in ("192.168.1.179", "10.0.0.1", "127.0.0.1", "100.64.0.1", "2606:4700::1", "<html>", "", "1.2.3"):
            self.assertIsNone(d.public_ipv4(bad), bad)

    def test_two_sources_must_agree(self):
        self.assertEqual(d.agreed_ip([NEW, NEW, None]), NEW)
        self.assertEqual(d.agreed_ip([NEW, NEW, NEW]), NEW)

    def test_one_answer_is_not_enough(self):
        with self.assertRaises(d.DdnsError):
            d.agreed_ip([NEW, None, None])
        with self.assertRaises(d.DdnsError):
            d.agreed_ip([None, None, None])

    def test_any_disagreement_fails(self):
        with self.assertRaises(d.DdnsError):
            d.agreed_ip([NEW, NEW, OLD])


class Run(Base):
    def test_unchanged_makes_no_cloudflare_call(self):
        d.write_state({"ip": NEW})
        def boom(token):
            raise AssertionError("Cloudflare must not be called")
        self.assertIn("unchanged", self.go(boom))

    def test_change_updates_only_records_on_the_old_address(self):
        d.write_state({"ip": OLD})
        cf = FakeCf(zone_records())
        self.assertIn("changed 3", self.go(cf))
        self.assertEqual(sorted(cf.patched), ["id1", "id2", "id3"])
        by = {r["id"]: r for r in cf.records}
        self.assertEqual(by["id4"]["content"], "192.168.1.179")
        self.assertEqual(by["id5"]["content"], "8.8.8.8")
        self.assertEqual((by["id3"]["proxied"], by["id3"]["ttl"]), (False, 300))
        self.assertEqual(d.read_state()["ip"], NEW)
        self.assertEqual(len(self.pushes), 1)

    def test_dry_run_changes_nothing(self):
        d.write_state({"ip": OLD})
        cf = FakeCf(zone_records())
        self.assertIn("would change 3", self.go(cf, dry_run=True))
        self.assertEqual(cf.patched, [])
        self.assertEqual(d.read_state()["ip"], OLD)

    def test_partial_failure_keeps_state_and_next_run_finishes(self):
        d.write_state({"ip": OLD})
        cf = FakeCf(zone_records(), fail_ids={"id2"})
        with self.assertRaises(d.DdnsError):
            self.go(cf)
        self.assertEqual(d.read_state()["ip"], OLD)
        self.assertEqual(self.pushes, [])
        cf.fail_ids, cf.patched = set(), []
        self.go(cf)
        self.assertEqual(cf.patched, ["id2"])
        self.assertEqual(d.read_state()["ip"], NEW)

    def test_first_run_adopts_when_records_already_current(self):
        recs = zone_records()
        for r in recs[:3]:
            r["content"] = NEW
        cf = FakeCf(recs)
        self.assertIn("first run", self.go(cf))
        self.assertEqual(cf.patched, [])
        self.assertEqual(d.read_state()["ip"], NEW)

    def test_first_run_never_guesses(self):
        cf = FakeCf(zone_records())
        with self.assertRaises(d.DdnsError):
            self.go(cf)
        self.assertEqual(cf.patched, [])

    def test_from_ip_one_off(self):
        cf = FakeCf(zone_records())
        self.assertIn("changed 3", self.go(cf, from_ip=OLD))
        self.assertEqual(d.read_state()["ip"], NEW)

    def test_records_changed_some_other_way_fails(self):
        d.write_state({"ip": "203.0.113.7"})
        with self.assertRaises(d.DdnsError):
            self.go(FakeCf(zone_records()))

    def test_missing_token_fails(self):
        d.write_state({"ip": OLD})
        os.environ.pop("CLOUDFLARE_API_TOKEN")
        d.ENV_FILE = Path(self.tmp.name) / "no-env"
        with self.assertRaises(d.DdnsError):
            self.go(FakeCf(zone_records()))

    def test_unexpected_patch_result_counts_as_failure(self):
        d.write_state({"ip": OLD})
        cf = FakeCf(zone_records())
        real = cf.set_content
        cf.set_content = lambda z, i, c: {**real(z, i, c), "proxied": None}
        with self.assertRaises(d.DdnsError):
            self.go(cf)
        self.assertEqual(d.read_state()["ip"], OLD)


if __name__ == "__main__":
    unittest.main()
