#!/usr/bin/env python3
"""Unit tests for infrastructure/host-apply/apply.sh (no root, no network).

    python3 -m unittest scripts/test_host_apply.py

Each test builds a throwaway git "origin" holding infrastructure/host-apply and
scripts/cron-notify.sh, points every path of the runner into a temp dir
(HOST_APPLY_*), and puts fakes for curl (the GitHub API), visudo, systemctl,
apt-get, dpkg-query and chown first on PATH. git, jq, flock and tar are real.
"""

import json
import os
import shutil
import stat
import subprocess
import tempfile
import textwrap
import unittest
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
SRC = REPO / "infrastructure" / "host-apply"
APPLY = SRC / "apply.sh"
MANAGED = "infrastructure/host-apply/managed"

FAKES = {
    # curl ... URL: answer like GET /repos/.../commits/<sha>; SHAs listed in
    # $FAKE_DIR/unverified come back verified=false.
    "curl": r"""
        url="${!#}"; sha="${url##*/}"
        v=true; grep -qx "$sha" "$FAKE_DIR/unverified" 2>/dev/null && v=false
        echo "$url" >> "$FAKE_DIR/curl.calls"
        printf '{"sha":"%s","commit":{"verification":{"verified":%s,"reason":"%s"}}}\n' \
            "$sha" "$v" "$([[ $v == true ]] && echo valid || echo unsigned)"
    """,
    # visudo -cf FILE fails if FILE holds BAD; visudo -c fails if any file in
    # the sudoers dir does.
    "visudo": r"""
        if [[ "$1" == -cf ]]; then ! grep -q BAD "$2"; exit; fi
        ! grep -rqs BAD "$HOST_APPLY_SUDOERS_DIR"
    """,
    "systemctl": r"""echo "$*" >> "$FAKE_DIR/systemctl.calls" """,
    "apt-get": r"""echo "$*" >> "$FAKE_DIR/apt.calls" """,
    "dpkg-query": r"""grep -qx "${!#}" "$FAKE_DIR/installed" 2>/dev/null && echo 'install ok installed' """,
    "chown": "true",
}


def sh(*args, cwd=None):
    return subprocess.run(args, cwd=cwd, check=True, capture_output=True, text=True).stdout.strip()


class HostApplyTest(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp(prefix="host-apply-test-"))
        self.addCleanup(shutil.rmtree, self.tmp)
        self.fake = self.tmp / "fake"
        (self.fake / "bin").mkdir(parents=True)
        for name, body in FAKES.items():
            p = self.fake / "bin" / name
            p.write_text("#!/bin/bash\n" + textwrap.dedent(body))
            p.chmod(0o755)
        self.root = self.tmp / "root"
        self.sudoers = self.root / "etc/sudoers.d"
        self.systemd = self.root / "etc/systemd/system"
        for d in (self.sudoers, self.systemd):
            d.mkdir(parents=True)
        # A file host-apply never installed (a hand-made drop-in).
        (self.sudoers / "hand-made").write_text("# not ours\n")
        self.origin = self.tmp / "origin"
        shutil.copytree(SRC, self.origin / "infrastructure/host-apply")
        # Start from an empty managed/ whatever the repo's own holds right now.
        shutil.rmtree(self.origin / MANAGED)
        for d in ("sudoers.d", "systemd"):
            (self.origin / MANAGED / d).mkdir(parents=True)
            (self.origin / MANAGED / d / ".gitkeep").touch()
        (self.origin / "scripts").mkdir()
        shutil.copy(REPO / "scripts/cron-notify.sh", self.origin / "scripts/cron-notify.sh")
        sh("git", "init", "-q", "-b", "main", str(self.origin))
        self.commit("initial")
        self.env = {
            **os.environ,
            "PATH": f"{self.fake / 'bin'}:{os.environ['PATH']}",
            "FAKE_DIR": str(self.fake),
            "HOST_APPLY_TEST": "1",
            "HOST_APPLY_REPO_URL": str(self.origin),
            "HOST_APPLY_API_URL": "https://api.example.invalid/commits",
            "HOST_APPLY_CHECKOUT": str(self.tmp / "checkout"),
            "HOST_APPLY_STATE_DIR": str(self.tmp / "state"),
            "HOST_APPLY_LOG": str(self.tmp / "host-apply.log"),
            "HOST_APPLY_LOCK": str(self.tmp / "lock"),
            "HOST_APPLY_SUDOERS_DIR": str(self.sudoers),
            "HOST_APPLY_SYSTEMD_DIR": str(self.systemd),
            "HOST_APPLY_BIN_DIR": str(self.root / "usr/local/lib/host-apply/bin"),
            "HOST_APPLY_ROOT": str(self.root),
        }

    # --- helpers ---------------------------------------------------------
    def commit(self, msg):
        sh("git", "add", "-A", cwd=self.origin)
        sh("git", "-c", "user.name=t", "-c", "user.email=t@example.invalid", "-c", "commit.gpgsign=false",
           "commit", "-q", "--allow-empty", "-m", msg, cwd=self.origin)
        return sh("git", "rev-parse", "HEAD", cwd=self.origin)

    def put(self, rel, text):
        p = self.origin / MANAGED / rel
        p.parent.mkdir(parents=True, exist_ok=True)
        p.write_text(text)

    def drop(self, rel):
        (self.origin / MANAGED / rel).unlink()

    def run_apply(self, *args):
        return subprocess.run(["bash", str(APPLY), *args], env=self.env, capture_output=True, text=True)

    def calls(self, name):
        p = self.fake / f"{name}.calls"
        return p.read_text().splitlines() if p.exists() else []

    def last_applied(self):
        p = self.tmp / "state/last-applied-sha"
        return p.read_text().strip() if p.exists() else None

    def manifest(self):
        return (self.tmp / "state/manifest").read_text().splitlines()

    # --- tests -----------------------------------------------------------
    def test_first_run_applies_then_no_changes(self):
        head = sh("git", "rev-parse", "HEAD", cwd=self.origin)
        r = self.run_apply()
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertIn(f"applied {head}: ", r.stdout)
        self.assertEqual(self.last_applied(), head)
        self.assertEqual(sorted(os.listdir(self.sudoers)), ["hand-made"])
        # Self-update put the runner's own files under the prefix.
        self.assertTrue((self.root / "usr/local/sbin/host-apply").exists())
        self.assertTrue((self.root / "etc/systemd/system/host-apply.timer").exists())
        r = self.run_apply()
        self.assertEqual(r.returncode, 0)
        self.assertIn("no changes", r.stdout)
        self.assertEqual(len(self.calls("curl")), 1, "an unchanged SHA must not hit the API")
        self.assertIn("no changes", (self.tmp / "host-apply.log").read_text())

    def test_working_tree_is_kept_at_the_applied_sha(self):
        # mcheli's cron runs the AI Context scripts from the checkout's working
        # tree, so a hand edit (or a failed checkout) is put back on the next run.
        head = sh("git", "rev-parse", "HEAD", cwd=self.origin)
        self.assertEqual(self.run_apply().returncode, 0)
        tree = self.tmp / "checkout"
        self.assertEqual(sh("git", "rev-parse", "HEAD", cwd=tree), head)
        notify = tree / "scripts/cron-notify.sh"
        original = notify.read_text()
        notify.write_text("# edited by hand\n")
        r = self.run_apply()
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertIn("put back to the applied", r.stdout)
        self.assertIn("no changes", r.stdout)
        self.assertEqual(notify.read_text(), original)
        r = self.run_apply()
        self.assertNotIn("put back", r.stdout)

    def test_sudoers_add_then_remove_leaves_others_alone(self):
        self.run_apply()
        self.put("sudoers.d/zz-canary", "# canary\n")
        sha = self.commit("canary")
        r = self.run_apply()
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        dest = self.sudoers / "zz-canary"
        self.assertEqual(dest.read_text(), "# canary\n")
        self.assertEqual(stat.S_IMODE(dest.stat().st_mode), 0o440)
        self.assertIn("sudoers zz-canary", self.manifest())
        self.assertIn(f"applied {sha}", r.stdout)
        self.drop("sudoers.d/zz-canary")
        self.commit("no canary")
        r = self.run_apply()
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertFalse(dest.exists())
        self.assertEqual(sorted(os.listdir(self.sudoers)), ["hand-made"])
        self.assertEqual((self.sudoers / "hand-made").read_text(), "# not ours\n")
        self.assertNotIn("sudoers zz-canary", self.manifest())

    def test_unverified_commit_is_refused(self):
        self.run_apply()
        self.put("sudoers.d/evil", "# x\n")
        sha = self.commit("unsigned")
        (self.fake / "unverified").write_text(sha + "\n")
        r = self.run_apply()
        self.assertEqual(r.returncode, 1)
        self.assertIn("is not verified by GitHub", r.stdout)
        self.assertFalse((self.sudoers / "evil").exists())
        self.assertNotEqual(self.last_applied(), sha)

    def test_rewritten_history_is_refused(self):
        self.run_apply()
        old = self.last_applied()
        sh("git", "checkout", "-q", "--orphan", "other", cwd=self.origin)
        new = self.commit("unrelated root")
        sh("git", "branch", "-q", "-M", "other", "main", cwd=self.origin)
        r = self.run_apply()
        self.assertEqual(r.returncode, 1)
        self.assertIn("does not descend", r.stdout)
        self.assertEqual(self.last_applied(), old)
        self.assertNotEqual(old, new)

    def test_unmanaged_file_of_same_name_is_left_alone(self):
        self.put("sudoers.d/hand-made", "# ours?\n")
        self.commit("collide")
        r = self.run_apply()
        self.assertEqual(r.returncode, 1)
        self.assertIn("was not installed by host-apply", r.stdout)
        self.assertEqual((self.sudoers / "hand-made").read_text(), "# not ours\n")
        self.assertIsNone(self.last_applied())

    def test_invalid_sudoers_is_not_installed(self):
        self.put("sudoers.d/good", "# fine\n")
        self.put("sudoers.d/broken", "BAD\n")
        self.put("sudoers.d/dot.ted", "# ignored by sudo\n")
        self.commit("mixed")
        r = self.run_apply()
        self.assertEqual(r.returncode, 1)
        self.assertIn("visudo -cf failed", r.stdout)
        self.assertIn("name must match", r.stdout)
        self.assertFalse((self.sudoers / "broken").exists())
        self.assertFalse((self.sudoers / "dot.ted").exists())
        self.assertTrue((self.sudoers / "good").exists())
        self.assertIsNone(self.last_applied(), "a run with errors is not recorded")

    def test_systemd_units_enable_and_remove(self):
        self.put("systemd/demo.service", "[Service]\nExecStart=/bin/true\n")
        self.put("systemd/demo.timer", "[Timer]\nOnCalendar=daily\n")
        self.put("systemd-enable.txt", "# c\ndemo.timer\n")
        self.commit("units")
        r = self.run_apply()
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertEqual(stat.S_IMODE((self.systemd / "demo.service").stat().st_mode), 0o644)
        self.assertIn("daemon-reload", self.calls("systemctl"))
        self.assertIn("enable --now demo.timer", self.calls("systemctl"))
        self.drop("systemd/demo.service")
        self.drop("systemd/demo.timer")
        self.put("systemd-enable.txt", "")
        self.commit("units gone")
        r = self.run_apply()
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertIn("disable --now demo.timer", self.calls("systemctl"))
        self.assertFalse((self.systemd / "demo.service").exists())
        self.assertFalse((self.systemd / "demo.timer").exists())

    def test_mount_and_automount_units(self):
        self.put("systemd/mnt-demo.mount", "[Mount]\nWhat=//nas/x\nWhere=/mnt/demo\nType=cifs\n")
        self.put("systemd/mnt-demo.automount", "[Automount]\nWhere=/mnt/demo\n")
        self.put("systemd/bad.unitx", "[Unit]\n")
        self.put("systemd-enable.txt", "mnt-demo.automount\n")
        self.commit("mount units")
        r = self.run_apply()
        self.assertTrue((self.systemd / "mnt-demo.mount").exists())
        self.assertTrue((self.systemd / "mnt-demo.automount").exists())
        self.assertFalse((self.systemd / "bad.unitx").exists())
        self.assertIn("not a unit file name", r.stdout + r.stderr)
        self.assertIn("enable --now mnt-demo.automount", self.calls("systemctl"))

    def test_bin_installed_before_units_then_removed(self):
        bindir = self.root / "usr/local/lib/host-apply/bin"
        self.put("bin/demo-check", "#!/bin/sh\necho ok\n")
        self.put("systemd/demo.service", f"[Service]\nExecStart={bindir}/demo-check\n")
        self.put("systemd-enable.txt", "demo.service\n")
        self.commit("bin + unit")
        r = self.run_apply()
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        dest = bindir / "demo-check"
        self.assertEqual(dest.read_text(), "#!/bin/sh\necho ok\n")
        self.assertEqual(stat.S_IMODE(dest.stat().st_mode), 0o755)
        self.assertIn("bin demo-check", self.manifest())
        # The program is in place before the unit that runs it is enabled.
        self.assertLess(r.stdout.index(f"installed {dest}"), r.stdout.index("enabled and started demo.service"))
        self.drop("bin/demo-check")
        self.drop("systemd/demo.service")
        self.put("systemd-enable.txt", "")
        self.commit("gone")
        r = self.run_apply()
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertFalse(dest.exists())
        self.assertNotIn("bin demo-check", self.manifest())

    def test_bin_refuses_bad_names_and_foreign_files(self):
        bindir = self.root / "usr/local/lib/host-apply/bin"
        bindir.mkdir(parents=True)
        (bindir / "foreign").write_text("# not ours\n")
        self.put("bin/foreign", "#!/bin/sh\n")
        self.put("bin/dot.py", "#!/bin/sh\n")
        self.put("bin/fine", "#!/bin/sh\n")
        self.commit("mixed bins")
        r = self.run_apply()
        self.assertEqual(r.returncode, 1)
        self.assertIn("bin/foreign: ", r.stdout)
        self.assertIn("was not installed by host-apply", r.stdout)
        self.assertIn("bin/dot.py: name must match", r.stdout)
        self.assertEqual((bindir / "foreign").read_text(), "# not ours\n")
        self.assertFalse((bindir / "dot.py").exists())
        self.assertTrue((bindir / "fine").exists())
        self.assertIsNone(self.last_applied())

    def test_enable_list_only_takes_own_units(self):
        self.put("systemd-enable.txt", "ssh.service\n")
        self.commit("foreign unit")
        r = self.run_apply()
        self.assertEqual(r.returncode, 1)
        self.assertIn("not a unit host-apply installs", r.stdout)
        self.assertNotIn("enable --now ssh.service", self.calls("systemctl"))

    def test_packages_install_only_missing(self):
        (self.fake / "installed").write_text("jq\n")
        self.put("packages.txt", "# tools\njq  tree\n")
        self.commit("pkgs")
        r = self.run_apply()
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        apt = self.calls("apt")
        self.assertTrue(any(c.startswith("install") and c.endswith(" tree") for c in apt), apt)
        self.assertFalse(any("remove" in c or "purge" in c for c in apt))

    def test_broken_runner_is_not_self_installed(self):
        self.run_apply()
        good = (self.root / "usr/local/sbin/host-apply").read_text()
        (self.origin / "infrastructure/host-apply/apply.sh").write_text("#!/bin/bash\nif then\n")
        sha = self.commit("broken runner")
        r = self.run_apply()
        self.assertEqual(r.returncode, 1)
        self.assertIn("fails bash -n", r.stdout)
        self.assertEqual((self.root / "usr/local/sbin/host-apply").read_text(), good)
        self.assertNotEqual(self.last_applied(), sha)

    def test_dry_run_changes_nothing(self):
        self.put("sudoers.d/zz-canary", "# canary\n")
        self.commit("canary")
        r = self.run_apply("--dry-run")
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertIn("would install", r.stdout)
        self.assertFalse((self.sudoers / "zz-canary").exists())
        self.assertFalse((self.tmp / "state").exists())
        self.assertFalse((self.tmp / "host-apply.log").exists())
        self.assertEqual(self.calls("systemctl"), [])


if __name__ == "__main__":
    unittest.main()
