#!/usr/bin/env python3
"""Checks on infrastructure/cron/crontab (no root, no network).

    python3 -m unittest scripts/test_crontab.py

cron (through scripts/cron-notify.sh) runs each job's program directly, so a
repo script committed without its execute bit fails with exit 126 ("Permission
denied") at its first scheduled run: notes-secret-scan on 2026-12-12 (Tasks
#429). This test fails the PR instead: every program a crontab line runs from
this repo must exist and be committed as mode 100755.
"""

import re
import shlex
import subprocess
import unittest
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
CRONTAB = REPO / "infrastructure" / "cron" / "crontab"
CHECKOUT = "/home/mcheli/83rr-poweredge/"  # the server checkout the crontab points at
ENV_ASSIGN = re.compile(r"^[A-Za-z_][A-Za-z0-9_]*=")


def cron_jobs():
    """(line number, argv) for every job line (schedule fields dropped)."""
    jobs = []
    for n, raw in enumerate(CRONTAB.read_text().splitlines(), 1):
        line = raw.strip()
        if not line or line.startswith("#") or ENV_ASSIGN.match(line):
            continue  # blanks, comments, crontab-wide variables
        fields = line.split(None, 1 if line.startswith("@") else 5)
        argv = shlex.split(fields[-1], comments=True)
        while argv and ENV_ASSIGN.match(argv[0]):
            argv.pop(0)  # per-job VAR=value prefixes
        jobs.append((n, argv))
    return jobs


def programs(argv):
    """The programs a job line executes: its command and, for cron-notify.sh,
    the wrapped command (argv: cron-notify.sh NAME PROGRAM ARGS...)."""
    progs = argv[:1]
    if argv and argv[0].endswith("/cron-notify.sh") and len(argv) >= 3:
        progs.append(argv[2])
    return progs


def git_mode(rel):
    out = subprocess.run(
        ["git", "-C", str(REPO), "ls-files", "-s", "--", rel],
        capture_output=True, text=True, check=True,
    ).stdout.split()
    return out[0] if out else None


class CrontabTest(unittest.TestCase):
    def test_jobs_parsed(self):
        self.assertGreater(len(cron_jobs()), 5)

    def test_repo_programs_are_executable(self):
        checked = 0
        for n, argv in cron_jobs():
            for prog in programs(argv):
                if not prog.startswith(CHECKOUT):
                    continue  # system binaries, python3, /data/ai-context/bin copies
                rel = prog[len(CHECKOUT):]
                with self.subTest(line=n, program=rel):
                    self.assertTrue((REPO / rel).is_file(), f"crontab line {n}: {rel} is not in the repo")
                    self.assertEqual(
                        git_mode(rel), "100755",
                        f"crontab line {n}: {rel} is not committed executable "
                        f"(cron would exit 126); fix: git update-index --chmod=+x {rel}",
                    )
                checked += 1
        self.assertGreater(checked, 5)


if __name__ == "__main__":
    unittest.main()
