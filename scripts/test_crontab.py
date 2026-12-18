#!/usr/bin/env python3
"""Checks on infrastructure/cron/crontab (no root, no network).

    python3 -m unittest scripts/test_crontab.py

cron (through scripts/cron-notify.sh) runs each job's program directly, so a
repo script committed without its execute bit fails with exit 126 ("Permission
denied") at its first scheduled run: notes-secret-scan on 2026-12-12 (Tasks
#429). This test fails the PR instead: every program a crontab line runs from
this repo must exist and be committed as mode 100755.

The AI Context jobs once ran hand-placed copies in /data/ai-context/bin, which
missed a merged fix (#229, Tasks #507). They now run the scripts from host-apply's
root-owned checkout (/opt/host-apply), so every script a line names under either
checkout must exist in the repo, and no line may run a copy outside them.
"""

import re
import shlex
import subprocess
import unittest
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
CRONTAB = REPO / "infrastructure" / "cron" / "crontab"
CHECKOUT = "/home/mcheli/83rr-poweredge/"  # the server checkout the crontab points at
HOST_APPLY = "/opt/host-apply/"  # host-apply's checkout: the verified, applied main
CHECKOUTS = (CHECKOUT, HOST_APPLY)
HAND_COPIES = "/data/ai-context/bin/"  # the old hand-placed copies (drifted)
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


def scripts(argv):
    """The scripts an interpreter runs (python3 SCRIPT ...), wrapped or not."""
    out = []
    for i, a in enumerate(argv[:-1]):
        if Path(a).name.startswith("python"):
            out.append(argv[i + 1])
    return out


def repo_rel(path):
    for prefix in CHECKOUTS:
        if path.startswith(prefix):
            return path[len(prefix):]
    return None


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
                rel = repo_rel(prog)
                if rel is None:
                    continue  # system binaries, python3
                with self.subTest(line=n, program=rel):
                    self.assertTrue((REPO / rel).is_file(), f"crontab line {n}: {rel} is not in the repo")
                    self.assertEqual(
                        git_mode(rel), "100755",
                        f"crontab line {n}: {rel} is not committed executable "
                        f"(cron would exit 126); fix: git update-index --chmod=+x {rel}",
                    )
                checked += 1
        self.assertGreater(checked, 5)

    def test_interpreted_scripts_are_in_the_repo(self):
        checked = 0
        for n, argv in cron_jobs():
            for script in scripts(argv):
                rel = repo_rel(script)
                with self.subTest(line=n, script=script):
                    self.assertIsNotNone(rel, f"crontab line {n}: {script} is not run from a repo checkout")
                    self.assertTrue((REPO / rel).is_file(), f"crontab line {n}: {rel} is not in the repo")
                checked += 1
        self.assertGreater(checked, 2)

    def test_no_hand_placed_copies(self):
        for n, raw in enumerate(CRONTAB.read_text().splitlines(), 1):
            if raw.lstrip().startswith("#"):
                continue
            self.assertFalse(HAND_COPIES in raw,
                             f"crontab line {n} runs a hand-placed copy; run the repo's script (/opt/host-apply/...)")


if __name__ == "__main__":
    unittest.main()
