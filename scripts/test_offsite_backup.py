#!/usr/bin/env python3
"""Checks on scripts/offsite-backup.sh's NAS fallback and db-4h runs, with
docker, kubectl and curl stubbed (no root, no network, no R2).

    python3 -m unittest scripts/test_offsite_backup.py

The script is copied into a temp project with its lib and excludes; the
server folders live under OFFSITE_SERVER_ROOT. The docker stub records every
`docker run` command line; restic itself never runs.
"""

import json
import os
import shutil
import stat
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent

DOCKER_STUB = """#!/bin/bash
printf '%s\\0' "$@" >> "$STUB_LOG/docker.calls"; printf '\\n' >> "$STUB_LOG/docker.calls"
# root_missing_paths: "... sh -c SCRIPT check PATH...": print the missing ones
# (/root/.nas-credentials never exists here).
seen=0
for a in "$@"; do
  if [[ $seen == 1 ]]; then
    [[ -e "$a" && "$a" != /root/* ]] || echo "$a"
  fi
  [[ "$a" == "check" ]] && seen=1
done
exit 0
"""

KUBECTL_STUB = """#!/bin/bash
args="$*"
case "$args" in
  *" get pvc "*) echo "pv-$(echo "$args" | awk '{for(i=1;i<=NF;i++) if($i=="get"){print $(i+2)}}')";;
  *" get pv "*) pv=$(echo "$args" | awk '{for(i=1;i<=NF;i++) if($i=="pv"){print $(i+1)}}'); echo "$STUB_SRV/data/k3s/storage/$pv";;
  *" exec "*) echo "-- a dump";;
  *) exit 1;;
esac
"""

CURL_STUB = """#!/bin/bash
for ((i=1;i<=$#;i++)); do
  if [[ "${!i}" == "-d" ]]; then j=$((i+1)); printf '%s\\n' "${!j}" >> "$STUB_LOG/ntfy.bodies"; fi
done
exit 0
"""


class OffsiteFallbackTest(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp())
        proj = self.tmp / "proj"
        (proj / "scripts/lib").mkdir(parents=True)
        (proj / "infrastructure/offsite-backup").mkdir(parents=True)
        shutil.copy(REPO / "scripts/offsite-backup.sh", proj / "scripts/")
        shutil.copy(REPO / "scripts/lib/k3s-volumes.sh", proj / "scripts/lib/")
        shutil.copy(REPO / "infrastructure/offsite-backup/excludes.txt", proj / "infrastructure/offsite-backup/")
        (proj / ".env").write_text("NTFY_PUBLISH_TOKEN=tk_test\n")
        self.proj = proj
        self.home = self.tmp / "home"
        envf = self.home / ".config/restic-offsite/env"
        envf.parent.mkdir(parents=True)
        envf.write_text("RESTIC_REPOSITORY=s3:x\nRESTIC_PASSWORD=x\nAWS_ACCESS_KEY_ID=x\nAWS_SECRET_ACCESS_KEY=x\n")
        envf.chmod(0o600)
        self.srv = self.tmp / "srv"
        for d in ("data/ai-context", "storage/seafile", "data/k3s-state-backup", "data/offsite-fallback"):
            (self.srv / d).mkdir(parents=True)
        for ns, name in (("tasks", "tasks"), ("tallied", "tallied"), ("cookbook", "cookbook"),
                         ("energy-monitor", "panel_tool"), ("deptrack", "dtrack"), ("tasks-demo", "tasks_demo")):
            d = self.srv / "data/k3s-pg-dumps" / ns
            d.mkdir(parents=True)
            (d / f"{name}_2026-12-16_09-30-01.sql.gz").write_bytes(b"x")
        for line in (REPO / "scripts/lib/k3s-volumes.sh").read_text().splitlines():
            line = line.strip()
            if line.startswith('"') and "/" in line:
                pvc = line.split('"')[1].split("/")[1]
                (self.srv / "data/k3s/storage" / f"pv-{pvc}").mkdir(parents=True, exist_ok=True)
        self.bin = self.tmp / "bin"
        self.bin.mkdir()
        self.log = self.tmp / "log"
        self.log.mkdir()
        for name, body in (("docker", DOCKER_STUB), ("kubectl", KUBECTL_STUB), ("curl", CURL_STUB)):
            p = self.bin / name
            p.write_text(body)
            p.chmod(p.stat().st_mode | stat.S_IEXEC)

    def tearDown(self):
        shutil.rmtree(self.tmp, ignore_errors=True)

    def run_script(self, *args, nas=None):
        env = dict(os.environ, HOME=str(self.home), PATH=f"{self.bin}:{os.environ['PATH']}",
                   STUB_LOG=str(self.log), STUB_SRV=str(self.srv),
                   OFFSITE_NAS_MOUNT=str(nas or self.tmp / "no-nas"), OFFSITE_SERVER_ROOT=str(self.srv),
                   OFFSITE_KUBECTL=str(self.bin / "kubectl"),
                   OFFSITE_TEXTFILE_DIR=str(self.tmp / "textfile"))
        return subprocess.run(["bash", str(self.proj / "scripts/offsite-backup.sh"), *args],
                              env=env, capture_output=True, text=True, timeout=60)

    def docker_runs(self):
        raw = (self.log / "docker.calls").read_text()
        calls = [c.strip("\n").split("\0") for c in raw.split("\0\n") if c.strip("\n")]
        return [c for c in calls if c and c[0] == "run"]

    def test_fallback_backup(self):
        r = self.run_script("backup")
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        runs = [c for c in self.docker_runs() if "backup" in c and "--tag" in c]
        self.assertEqual(len(runs), 1, self.docker_runs())
        c = runs[0]
        self.assertEqual(c[c.index("--user") + 1], "0:0")
        self.assertEqual(c[c.index("--tag") + 1], "nas-fallback")
        mounts = [c[i + 1] for i, a in enumerate(c) if a == "-v"]
        self.assertIn(f"{self.srv}/storage/seafile:/src/nas/latest/seafile:ro", mounts)
        self.assertIn(f"{self.srv}/data/k3s/storage/pv-ntfy-data:/src/nas/latest/k3s-volumes/ntfy_ntfy-data:ro", mounts)
        self.assertIn(f"{self.srv}/data/k3s-state-backup:/src/nas/latest/k3s-state:ro", mounts)
        self.assertTrue(any(m.endswith(":/cache") and "restic-offsite-fallback" in m for m in mounts))
        # sources were checked as root, never bind-mounted directly for the check
        checks = [c for c in self.docker_runs() if "check" in c]
        self.assertTrue(checks)
        self.assertNotIn(f"{self.srv}/data/k3s/storage/pv-ntfy-data:/h{self.srv}/data/k3s/storage/pv-ntfy-data:ro", checks[-1])
        self.assertIn("/src/nas/databases/tasks_2026-12-16_09-30-01.sql.gz", c)
        self.assertIn("/src/nas/databases/energy_monitor_2026-12-16_09-30-01.sql.gz", c)
        self.assertTrue(any(a.startswith("/src/nas/databases/seafile_") for a in c))
        self.assertTrue(any(a.startswith("/src/nas/databases/tallied_globals_") for a in c))
        self.assertIn("/src/nas/latest/k3s-pg-dumps/tasks-demo/tasks_demo_2026-12-16_09-30-01.sql.gz", c)
        self.assertNotIn("/src/nas/latest/k3s-pg-dumps/tasks/tasks_2026-12-16_09-30-01.sql.gz", c)
        self.assertIn("/src/nas/latest/seafile", c)
        self.assertIn("/src/nas/latest/config/83rr-poweredge/**/.git", c)  # fallback excludes
        # the hard link, not a copy
        linked = self.srv / "data/offsite-fallback/databases/tasks_2026-12-16_09-30-01.sql.gz"
        self.assertEqual(linked.stat().st_ino,
                         (self.srv / "data/k3s-pg-dumps/tasks/tasks_2026-12-16_09-30-01.sql.gz").stat().st_ino)
        bodies = [json.loads(b) for b in (self.log / "ntfy.bodies").read_text().splitlines()]
        self.assertEqual(len(bodies), 1)
        self.assertEqual(bodies[0]["priority"], 4)
        self.assertIn("WITHOUT the NAS", bodies[0]["title"])
        self.assertIn("test", bodies[0]["message"])
        self.assertNotIn("tk_test", r.stdout + r.stderr)

    def test_fallback_missing_pvc_fails(self):
        shutil.rmtree(self.srv / "data/k3s/storage/pv-ntfy-data")
        r = self.run_script("backup")
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("source(s) not found", r.stderr)
        self.assertIn("pv-ntfy-data", r.stderr)

    @unittest.skipUnless("--timeout" in subprocess.run(["flock", "--help"], capture_output=True, text=True).stdout
                         + subprocess.run(["flock", "--help"], capture_output=True, text=True).stderr,
                         "needs util-linux flock (-w), as on the server and in CI")
    def test_db_4h(self):
        r = self.run_script("db-4h")
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        runs = self.docker_runs()
        b = [c for c in runs if "backup" in c and "--tag" in c][0]
        self.assertEqual(b[b.index("--tag") + 1], "db-4h")
        self.assertNotEqual(b[b.index("--user") + 1], "0:0")
        self.assertIn("/src/k3s-pg-dumps/tallied/tallied_2026-12-16_09-30-01.sql.gz", b)
        self.assertFalse(any("deptrack" in a for a in b))
        self.assertTrue(any(a.startswith("/src/db-4h/tallied_globals_") for a in b))
        f = [c for c in runs if "forget" in c][0]
        self.assertEqual(f[f.index("--keep-within") + 1], "31d")
        self.assertNotIn("--keep-last", f)
        self.assertTrue((self.proj / "logs/offsite-backup-db.log").exists())


    def test_forget_never_removes_young_snapshots(self):
        # R2 bucket locks (DR gap 17): keep everything of the last 31 days,
        # on top of 7 daily / 4 weekly / 6 monthly; prune never repacks.
        nas = self.tmp / "nas"
        (nas / "83rr-backup").mkdir(parents=True)
        for args, pruned in ((("forget",), False), (("forget", "--prune"), True)):
            (self.log / "docker.calls").unlink(missing_ok=True)
            r = self.run_script(*args, nas=nas)
            self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
            f = [c for c in self.docker_runs() if "forget" in c][0]
            self.assertEqual(f[f.index("--keep-within") + 1], "31d")
            self.assertEqual(f[f.index("--keep-daily") + 1], "7")
            self.assertEqual(f[f.index("--keep-weekly") + 1], "4")
            self.assertEqual(f[f.index("--keep-monthly") + 1], "6")
            self.assertNotIn("--keep-last", f)
            self.assertEqual([f.count(t) for t in ("nightly", "nas-fallback")], [1, 1])
            if pruned:
                self.assertIn("--prune", f)
                self.assertEqual(f[f.index("--max-unused") + 1], "unlimited")
            else:
                self.assertNotIn("--prune", f)
                self.assertNotIn("--max-unused", f)


if __name__ == "__main__":
    unittest.main()
