#!/usr/bin/env python3
"""Unit tests for infrastructure/host-apply/managed/bin/image-cleanup (no root,
no Docker, no cluster): its `run` is replaced by a fake that answers the
docker / k3s crictl / k3s kubectl calls from canned data and records removals.

    python3 -m unittest scripts/test_image_cleanup.py
"""

import datetime as dt
import importlib.machinery
import importlib.util
import io
import json
import types
import unittest
from contextlib import redirect_stdout
from pathlib import Path

PROG = Path(__file__).resolve().parent.parent / "infrastructure/host-apply/managed/bin/image-cleanup"


def load():
    loader = importlib.machinery.SourceFileLoader("image_cleanup", str(PROG))
    spec = importlib.util.spec_from_loader("image_cleanup", loader)
    mod = importlib.util.module_from_spec(spec)
    loader.exec_module(mod)
    return mod


def ago(hours):
    t = dt.datetime.now(dt.timezone.utc) - dt.timedelta(hours=hours)
    return t.strftime("%Y-%m-%d %H:%M:%S +0000 UTC")


class Fake:
    """Answers the program's commands; records every removal."""

    def __init__(self, workloads=None):
        self.removed = []
        self.cri_images = []
        self.cri_containers = []
        self.workloads = workloads if workloads is not None else []
        self.docker_images = []      # dicts as `docker image ls --format json` prints
        self.docker_containers = {}  # id -> inspect dict
        self.used_by = {}            # container id -> image id

    def __call__(self, cmd, check=True):
        out = ""
        if cmd[1:2] == ["crictl"]:
            assert cmd[2] == "--timeout", cmd  # never crictl's 2 s default
            cmd = cmd[:2] + cmd[4:]
        if cmd[1:3] == ["crictl", "images"]:
            out = json.dumps({"images": self.cri_images})
        elif cmd[1:3] == ["crictl", "ps"]:
            out = json.dumps({"containers": self.cri_containers})
        elif cmd[1:3] == ["crictl", "imagefsinfo"]:
            out = json.dumps({"status": {"imageFilesystems": [{"usedBytes": {"value": "1000"}}]}})
        elif cmd[1:3] == ["crictl", "rmi"]:
            self.removed.append(("cri", cmd[3]))
        elif cmd[1:3] == ["kubectl", "get"]:
            out = json.dumps({"items": self.workloads})
        elif cmd[1:3] == ["system", "df"]:
            out = json.dumps({"Type": "Images", "TotalCount": "1", "Size": "1B"})
        elif cmd[1:3] == ["ps", "-aq"]:
            if "--filter" in cmd:
                out = "\n".join(c for c, i in self.docker_containers.items() if i["State"]["Status"] != "running")
            else:
                out = "\n".join(self.docker_containers)
        elif cmd[1] == "inspect" and cmd[2] == "-f":
            out = self.used_by.get(cmd[4], "")
        elif cmd[1] == "inspect":
            out = json.dumps([self.docker_containers[cmd[2]]])
        elif cmd[1:3] == ["image", "ls"]:
            out = "\n".join(json.dumps(d) for d in self.docker_images)
        elif cmd[1] in ("rm", "rmi"):
            self.removed.append((cmd[1], tuple(cmd[2:])))
        elif cmd[1] in ("image", "builder", "volume", "network"):
            self.removed.append(("prune", tuple(cmd[1:])))
        return types.SimpleNamespace(returncode=0, stdout=out, stderr="")


def args(**kw):
    base = dict(dry_run=False, image_age=168, container_age=24, keep=["restic/restic"])
    base.update(kw)
    return types.SimpleNamespace(**base)


def pod(*images, statuses=()):
    return {"spec": {"containers": [{"image": i} for i in images]},
            "status": {"containerStatuses": list(statuses)}}


def cri_image(iid, tags=(), digests=(), pinned=False):
    return {"id": iid, "repoTags": list(tags), "repoDigests": list(digests), "size": "100", "pinned": pinned}


class TestHelpers(unittest.TestCase):
    def setUp(self):
        self.m = load()

    def test_normalize(self):
        n = self.m.normalize
        self.assertEqual(n("postgres:16"), ("docker.io/library/postgres:16", None))
        self.assertEqual(n("redis"), ("docker.io/library/redis:latest", None))
        self.assertEqual(n("restic/restic:0.20.0"), ("docker.io/restic/restic:0.20.0", None))
        self.assertEqual(n("ghcr.io/mcheli/tasks@sha256:ab"), (None, "ghcr.io/mcheli/tasks@sha256:ab"))
        self.assertEqual(n("ghcr.io/x/y:1.2@sha256:ab"), ("ghcr.io/x/y:1.2", "ghcr.io/x/y@sha256:ab"))
        self.assertEqual(n("127.0.0.1:5000/nginx-edge:abc"), ("127.0.0.1:5000/nginx-edge:abc", None))
        self.assertEqual(n("localhost/x"), ("localhost/x:latest", None))

    def test_parse_docker_time(self):
        p = self.m.parse_docker_time
        want = dt.datetime(2024, 3, 8, 2, 42, 55, tzinfo=dt.timezone.utc)
        # "UTC" holds a T: the old check `"T" in s` took the wrong format.
        self.assertEqual(p("2024-03-08 02:42:55 +0000 UTC"), want)
        self.assertEqual(p("2024-03-08T02:42:55.123456789Z"), want)


class TestContainerd(unittest.TestCase):
    def setUp(self):
        self.m = load()
        self.m.failures.clear()

    def run_cleanup(self, fake, **kw):
        self.m.run = fake
        with redirect_stdout(io.StringIO()):
            self.m.containerd_cleanup(args(**kw))

    def test_keeps_used_referenced_pinned_and_imported(self):
        f = Fake(workloads=[pod("postgres:16", "ghcr.io/mcheli/tasks@sha256:keepme")])
        f.cri_images = [
            cri_image("sha256:inuse", digests=["ghcr.io/mcheli/a@sha256:1"]),
            cri_image("sha256:bytag", tags=["docker.io/library/postgres:16"], digests=["docker.io/library/postgres@sha256:2"]),
            cri_image("sha256:bydigest", digests=["ghcr.io/mcheli/tasks@sha256:keepme"]),
            cri_image("sha256:pause", tags=["docker.io/rancher/mirrored-pause:3.10"], digests=["x@sha256:3"], pinned=True),
            cri_image("sha256:imported", tags=["docker.io/library/nginx-edge:abc"]),
            cri_image("sha256:old", digests=["ghcr.io/mcheli/tasks@sha256:old"]),
        ]
        f.cri_containers = [{"image": {"image": "sha256:inuse"}, "imageRef": "sha256:inuse"}]
        self.run_cleanup(f)
        self.assertEqual(f.removed, [("cri", "sha256:old")])
        self.assertEqual(self.m.failures, [])

    def test_resolved_digest_of_a_tag_is_kept(self):
        # A pod on :latest whose status names the digest it runs.
        f = Fake(workloads=[pod("ghcr.io/mcheli/x:latest", statuses=[
            {"image": "ghcr.io/mcheli/x:latest", "imageID": "ghcr.io/mcheli/x@sha256:now"}])])
        f.cri_images = [cri_image("sha256:now", digests=["ghcr.io/mcheli/x@sha256:now"]),
                        cri_image("sha256:before", digests=["ghcr.io/mcheli/x@sha256:before"])]
        self.run_cleanup(f)
        self.assertEqual(f.removed, [("cri", "sha256:before")])

    def test_no_workloads_removes_nothing_and_fails(self):
        f = Fake(workloads=[])
        f.cri_images = [cri_image("sha256:old", digests=["a/b@sha256:1"])]
        self.m.run = f
        with redirect_stdout(io.StringIO()):
            with self.assertRaises(RuntimeError):
                self.m.containerd_cleanup(args())
        self.assertEqual(f.removed, [])

    def test_dry_run_removes_nothing(self):
        f = Fake(workloads=[pod("postgres:16")])
        f.cri_images = [cri_image("sha256:old", digests=["a/b@sha256:1"])]
        self.run_cleanup(f, dry_run=True)
        self.assertEqual(f.removed, [])


class TestDocker(unittest.TestCase):
    def setUp(self):
        self.m = load()
        self.m.failures.clear()

    def test_rules(self):
        f = Fake()
        old, new = ago(400), ago(2)
        f.docker_containers = {
            "c-old": {"Created": "2026-01-01T00:00:00.1Z", "Name": "/old", "State": {"Status": "exited"}},
            "c-new": {"Created": dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.1Z"),
                      "Name": "/new", "State": {"Status": "exited"}},
            "c-run": {"Created": "2026-01-01T00:00:00.1Z", "Name": "/run", "State": {"Status": "running"}},
        }
        f.used_by = {"c-run": "sha256:used", "c-new": "sha256:young"}
        f.docker_images = [
            {"ID": "sha256:used", "Repository": "postgres", "Tag": "16", "CreatedAt": old, "Size": "1"},
            {"ID": "sha256:restic", "Repository": "restic/restic", "Tag": "0.20.0", "CreatedAt": old, "Size": "1"},
            {"ID": "sha256:young", "Repository": "nginx-edge", "Tag": "local", "CreatedAt": new, "Size": "1"},
            {"ID": "sha256:old", "Repository": "grafana/grafana", "Tag": "a", "CreatedAt": old, "Size": "1"},
            {"ID": "sha256:old", "Repository": "grafana/grafana", "Tag": "b", "CreatedAt": old, "Size": "1"},
            {"ID": "sha256:none", "Repository": "<none>", "Tag": "<none>", "CreatedAt": old, "Size": "1"},
            # 2026-12-16 first run: a tag plus an untagged repo whose Digest is
            # empty made the invalid reference "repo@" (docker rmi refused it).
            {"ID": "sha256:dt", "Repository": "deptrack-rollback", "Tag": "1", "CreatedAt": old, "Size": "1"},
            {"ID": "sha256:dt", "Repository": "ghcr.io/dependencytrack/frontend", "Tag": "<none>", "Digest": "", "CreatedAt": old, "Size": "1"},
            {"ID": "sha256:dg", "Repository": "binwiederhier/ntfy", "Tag": "<none>", "Digest": "sha256:abc", "CreatedAt": old, "Size": "1"},
        ]
        self.m.run = f
        with redirect_stdout(io.StringIO()):
            self.m.docker_cleanup(args())
        rm = [r for r in f.removed if r[0] == "rm"]
        rmi = [r for r in f.removed if r[0] == "rmi"]
        prunes = [r[1] for r in f.removed if r[0] == "prune"]
        self.assertEqual(rm, [("rm", ("c-old",))])  # not the young one, not the running one
        self.assertEqual(sorted(rmi), [("rmi", ("binwiederhier/ntfy@sha256:abc",)),
                                       ("rmi", ("deptrack-rollback:1",)),
                                       ("rmi", ("grafana/grafana:a", "grafana/grafana:b")),
                                       ("rmi", ("sha256:none",))])
        self.assertFalse(any(ref.endswith("@") for r in rmi for ref in r[1]))
        self.assertTrue(all("--force" not in r[1] and "-f" not in r[1] for r in rmi))
        self.assertIn(("volume", "prune", "-f"), prunes)  # never --all: named volumes stay
        self.assertFalse(any("--all" in p or "-a" in p for p in prunes))


if __name__ == "__main__":
    unittest.main()
