#!/usr/bin/env python3
"""Generate the k3s edge nginx's production.conf from this repo's copy.

Phase 8 of the k3s move: nginx itself moves into the cluster (MCheli/homelab-k8s
apps/edge). Its vhosts are this repo's infrastructure/nginx/conf.d/production.conf
with the backends rewritten for a pod:

  - 192.168.1.179:<NodePort>  -> <service>.<namespace>.svc.cluster.local:<port>
    (looked up in the cluster: `kubectl get svc -A -o json`); Plex's 32400 is
    hostNetwork, not a NodePort, and stays as it is
  - a Docker service name     -> its k3s service (DOCKER_NAMES below)
  - resolver 127.0.0.11       -> kube-dns (10.43.0.10)
  - /etc/nginx/.htpasswd      -> /etc/nginx/auth/htpasswd (a Secret)

Everything else (server blocks, headers, rate limits, allow/deny, body
limits, timeouts, the CVE mitigations) is copied byte for byte. Fails if a
backend is left that a pod can't reach.

Usage (on the server):
  python3 scripts/k8s-edge-conf.py [production.conf] > .../homelab-k8s/apps/edge/conf.d/production.conf
"""
import json
import re
import subprocess
import sys

NODE = "192.168.1.179"
KUBE_DNS = "10.43.0.10"
HOST_PORTS = {"32400"}  # Plex, hostNetwork on the node

# Compose service names still in the file -> what a pod uses instead.
DOCKER_NAMES = {
    "cadvisor:8080": "172.24.0.1:9180",  # Docker cAdvisor's published port, until it retires
    "tallied:8000": "tallied.tallied.svc.cluster.local:8000",
    "seafile:80": "seafile.seafile.svc.cluster.local:80",
    "seafile-notification:8083": "seafile-notification.seafile.svc.cluster.local:8083",
    "uptime-kuma:3001": "uptime-kuma.uptime-kuma.svc.cluster.local:3001",
    "cookbook:8000": "cookbook.cookbook.svc.cluster.local:8000",
    "tasks:8000": "tasks.tasks.svc.cluster.local:8000",
    "energy-monitor:8000": "energy-monitor.energy-monitor.svc.cluster.local:8000",
    "openclaw:18789": "openclaw.openclaw.svc.cluster.local:18789",
    "plex:32400": f"{NODE}:32400",
}


def nodeport_map():
    svcs = json.loads(subprocess.check_output(["kubectl", "get", "svc", "-A", "-o", "json"]))
    out = {}
    for s in svcs["items"]:
        for p in s["spec"].get("ports", []):
            if p.get("nodePort"):
                out[str(p["nodePort"])] = (
                    f'{s["metadata"]["name"]}.{s["metadata"]["namespace"]}.svc.cluster.local:{p["port"]}')
    return out


def main():
    src = sys.argv[1] if len(sys.argv) > 1 else "infrastructure/nginx/conf.d/production.conf"
    text = open(src).read()
    nps = nodeport_map()

    def node(m):
        port = m.group(1)
        if port in HOST_PORTS:
            return m.group(0)
        if port not in nps:
            sys.exit(f"no k3s service has NodePort {port}")
        return nps[port]

    head = ("# GENERATED from MCheli/83rr-poweredge infrastructure/nginx/conf.d/production.conf\n"
            "# by scripts/k8s-edge-conf.py (backends rewritten for a pod; everything else\n"
            "# copied). Edit the vhosts there and regenerate, or edit here once the\n"
            "# Docker nginx is retired (homelab-k8s docs/runbook.md \"Edge\").\n")
    out = []
    for line in text.splitlines(keepends=True):
        code, sep, comment = line.partition("#")
        if code.strip().startswith("resolver "):
            code = re.sub(r"resolver \S+", f"resolver {KUBE_DNS}", code)
        code = code.replace("/etc/nginx/.htpasswd", "/etc/nginx/auth/htpasswd")
        if re.search(r"^\s*(server|set|proxy_pass)\s", code):
            code = re.sub(re.escape(NODE) + r":(\d+)", node, code)
            for old, new in DOCKER_NAMES.items():
                code = re.sub(r"(?<![\w.-])" + re.escape(old) + r"(?![\w])", new, code)
        out.append(code + sep + comment)
    result = head + "".join(out)

    # Every backend must now be an IP, an in-cluster name or a named upstream.
    upstreams = set(re.findall(r"^\s*upstream\s+(\S+)", result, re.M))
    bad = []
    for m in re.finditer(r"^\s*(?:server|set \$\w+|proxy_pass)\s+(?:https?://)?([^\s;]+);", result, re.M):
        target = m.group(1)
        if target.startswith("$") or target in upstreams:
            continue
        host = target.split(":")[0].split("/")[0]
        if re.fullmatch(r"[\d.]+", host) or host.endswith(".svc.cluster.local"):
            continue
        bad.append(target)
    if bad:
        sys.exit("backends a pod can't reach: " + ", ".join(sorted(set(bad))))
    sys.stdout.write(result)


if __name__ == "__main__":
    main()
