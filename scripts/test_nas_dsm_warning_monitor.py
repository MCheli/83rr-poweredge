#!/usr/bin/env python3
"""Unit tests for the OpenSearch monitor nas-dsm-warning (no OpenSearch needed).

    python3 -m unittest scripts/test_nas_dsm_warning_monitor.py

The monitor pushes the NAS's own warning and error lines (DSM Log Center ->
syslog -> Fluent Bit, container_name device-nas in logs-host-*) to ntfy, because
DSM's own email fails (agent task #612). These tests check the file's shape, that
the exclusions drop only the known noise (real lines from the NAS's log,
2026-12-16..28), and that the ntfy template stays valid JSON. The live check is
`apply-monitors.py --dry-run nas-dsm-warning` on the server.
"""

import json
import re
import unittest
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
MONITOR = REPO / "infrastructure/opensearch/config/alerting/monitors/nas-dsm-warning.json"

# Real WARNING/ERROR lines from device-nas, 2026-12-16 to 2026-12-28 (tabs as DSM sends them).
KEEP = [
    "SYSTEM_ADMIN:\tFailed to send email. (Error: Server Response Code: 401).",
    "SYSTEM:\tFailed to send email. (Failed to execute request curl_easy_perform error: 7).",
]
DROP = [
    "SYSTEM:\tFailed to automatically renew [nas.ops.markcheli.com].",
    "SYSTEM:\tServer is on battery.",
    "SYSTEM:\tServer going to Safe Shutdown.",
]
# Made-up storage lines of the kind the monitor exists for: must never be excluded.
STORAGE = [
    "SYSTEM:\tStorage Pool 1 is degraded.",
    "SYSTEM:\tDrive 2 has failed.",
]


def words(text):
    return re.findall(r"[a-z0-9]+", text.lower())


def phrase_matches(phrase, text):
    """Rough model of match_phrase on a standard-analyzed text field."""
    p, t = words(phrase), words(text)
    return any(t[i:i + len(p)] == p for i in range(len(t) - len(p) + 1))


def render(template, ctx):
    """Minimal mustache: {{#a.b}}..{{/a.b}} sections over lists, {{x}} / {{{x}}} vars."""
    def lookup(path, scopes):
        for scope in reversed(scopes):
            cur, ok = scope, True
            for part in path.split("."):
                if isinstance(cur, list) and part.isdigit() and int(part) < len(cur):
                    cur = cur[int(part)]
                elif isinstance(cur, dict) and part in cur:
                    cur = cur[part]
                else:
                    ok = False
                    break
            if ok:
                return cur
        return ""

    def run(tpl, scopes):
        out, pos = [], 0
        for m in re.finditer(r"\{\{#([\w.]+)\}\}(.*?)\{\{/\1\}\}", tpl, re.S):
            out.append(sub(tpl[pos:m.start()], scopes))
            items = lookup(m.group(1), scopes)
            for item in items if isinstance(items, list) else ([items] if items else []):
                out.append(run(m.group(2), scopes + [item]))
            pos = m.end()
        out.append(sub(tpl[pos:], scopes))
        return "".join(out)

    def sub(text, scopes):
        return re.sub(r"\{\{\{?([\w.]+)\}?\}\}", lambda m: str(lookup(m.group(1), scopes)), text)

    return run(template, [ctx])


def sanitize(line):
    """What the painless script field `line` does (kept in step with the monitor)."""
    out = []
    for c in line:
        if len(out) >= 300:
            break
        if c == '"':
            out.append("'")
        elif c == "\\":
            out.append("/")
        elif ord(c) < 32 or ord(c) == 127:
            out.append(" ")
        else:
            out.append(c)
    return "".join(out)


class MonitorShape(unittest.TestCase):
    def setUp(self):
        self.m = json.loads(MONITOR.read_text(encoding="utf-8"))
        self.search = self.m["inputs"][0]["search"]
        self.bool = self.search["query"]["query"]["bool"]

    def test_name_matches_file(self):
        self.assertEqual(self.m["name"], MONITOR.stem)
        self.assertTrue(self.m["enabled"])
        self.assertEqual(self.m["monitor_type"], "query_level_monitor")

    def test_reads_the_nas_lines_in_the_host_indices(self):
        self.assertEqual(self.search["indices"], ["logs-host-*"])
        self.assertIn({"term": {"container_name": "device-nas"}}, self.bool["filter"])
        levels = next(f["terms"]["level"] for f in self.bool["filter"] if "terms" in f)
        # The Fluent Bit device parser maps syslog severities to these three (and INFO/DEBUG).
        self.assertEqual(sorted(levels), ["CRITICAL", "ERROR", "WARNING"])

    def test_window_equals_the_interval(self):
        """gt period_end-Nm .. lte period_end, N = the schedule: no gap, no double count."""
        period = self.m["schedule"]["period"]
        self.assertEqual(period["unit"], "MINUTES")
        rng = next(f["range"]["@timestamp"] for f in self.bool["filter"] if "range" in f)
        self.assertEqual(rng["gt"], "{{period_end}}||-%dm" % period["interval"])
        self.assertEqual(rng["lte"], "{{period_end}}")
        self.assertEqual(rng["format"], "epoch_millis")

    def test_exclusions_drop_only_the_known_noise(self):
        phrases = [c["match_phrase"]["log"] for c in self.bool["must_not"]]
        for line in DROP:
            self.assertTrue(any(phrase_matches(p, line) for p in phrases), line)
        for line in KEEP + STORAGE:
            self.assertFalse(any(phrase_matches(p, line) for p in phrases), line)

    def test_line_field_strips_what_would_break_the_json(self):
        src = self.search["query"]["script_fields"]["line"]["script"]["source"]
        for needle in ("(char) 34", "(char) 92", "c < (char) 32", "(char) 127", "b.length() < 300"):
            self.assertIn(needle, src)
        self.assertFalse(self.search["query"]["_source"])

    def test_trigger_survives_an_incomplete_search(self):
        """README 'After an OpenSearch restart': no blank page when hits is missing."""
        cond = self.m["triggers"][0]["condition"]["script"]["source"]
        self.assertIn("ctx.results[0].hits != null", cond)
        self.assertIn("hits.total.value > 0", cond)

    def test_action_goes_to_ntfy_with_a_throttle(self):
        action = self.m["triggers"][0]["actions"][0]
        self.assertEqual(action["destination_id"], "ntfy-homelab")
        self.assertTrue(action["throttle_enabled"])
        self.assertEqual(action["throttle"], {"value": 60, "unit": "MINUTES"})

    def test_rendered_message_is_valid_json(self):
        tpl = self.m["triggers"][0]["actions"][0]["message_template"]["source"]
        raw = KEEP + ['odd "quoted" \\ back\\slash\tand\nnewline ' + "x" * 400]
        hits = [{"fields": {"et": ["Dec 27 10:13 AM"], "lvl": ["ERROR"], "line": [sanitize(r)]}}
                for r in raw]
        ctx = {"ctx": {"results": [{"hits": {"total": {"value": len(hits)}, "hits": hits}}]}}
        body = json.loads(render(tpl, ctx))
        self.assertEqual(body["topic"], "homelab")
        self.assertEqual(body["priority"], 4)
        self.assertIn("Server Response Code: 401", body["message"])
        self.assertIn("logged 3 warning", body["message"])
        self.assertTrue(all(len(h["fields"]["line"][0]) <= 300 for h in hits))


if __name__ == "__main__":
    unittest.main()
