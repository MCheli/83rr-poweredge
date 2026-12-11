# k8s NodePort guard (host firewall)

Since 2026-12-07 (task #291). Keeps Docker containers away from k3s services
that have no auth of their own: basic-memory (notes MCP, NodePort 30140),
OpenClaw's control UI (30200) and energy-monitor (30122, since 2026-12-10,
task #355), which only nginx (`memory.ops`, `openclaw.ops`, `energy.ops`) may
reach from Docker.

## Why a host rule and not a NetworkPolicy

Traffic from a Docker container to a NodePort is masqueraded to the cni0
address (10.42.0.1) on its way to the pod, exactly like the host's own
traffic, so basic-memory's NetworkPolicy can't tell nginx from any other
container. Under Compose only the `infrastructure` network reached it; after
the k3s move every container on the host could.

In the `mangle` table's PREROUTING the packet still carries the container's
own address (before kube-proxy's DNAT), and neither Docker nor k3s manage that
chain. `k8s-nodeport-guard` keeps one chain there, `K8S-NODEPORT-GUARD`, which
drops NEW connections from the Docker networks (172.16.0.0/12), except from
nginx's addresses, to:

- the guarded NodePorts (`GUARDED_PORTS`, now `30122` energy-monitor, `30140` basic-memory and `30200` OpenClaw) on any host address
  (192.168.1.179, the Docker gateways, 10.42.0.1), and
- pod and service addresses directly (10.42.0.0/16, 10.43.0.0/16): Docker
  containers reach k3s only through NodePorts.

Not affected: the host itself (cron jobs such as `recent-ai-changes`), pods
(knowledge uses the in-cluster name; so did homelab-mcp until it was retired), the LAN (refused by the
NetworkPolicy), other NodePorts (nginx, Prometheus and Uptime Kuma use them).

A dropped connection times out (REJECT isn't allowed in `mangle`).

nginx's addresses change when its container is recreated. The timer re-runs
the script every minute, so memory.ops can be refused for up to a minute after
an nginx recreate (a reload changes nothing).

## Files

| File | Installed as |
|---|---|
| `k8s-nodeport-guard.sh` | `/usr/local/sbin/k8s-nodeport-guard` |
| `k8s-nodeport-guard.service` | `/etc/systemd/system/` (oneshot) |
| `k8s-nodeport-guard.timer` | `/etc/systemd/system/` (30 s after boot, then every minute) |

```bash
sudo infrastructure/nodeport-guard/install.sh           # install + enable
sudo infrastructure/nodeport-guard/install.sh --check   # compare with the repo
sudo k8s-nodeport-guard --status                         # chain with counters
sudo k8s-nodeport-guard --dry-run                        # counting rules only, no DROP
sudo k8s-nodeport-guard --remove                         # remove (stop the timer first)
```

To guard another port, add it to `GUARDED_PORTS` and re-run `install.sh`.

## Verified (2026-12-07)

- Dry run first: in a minute of normal traffic no Docker container other than
  nginx touched 30140 or the pod/service ranges (counters 0 apart from the test).
- From the `prometheus` container: `192.168.1.179:30140`, `172.24.0.1:30140`
  and the ClusterIP `10.43.165.112:8000` time out (before: 406 from the app).
- Still working: `bm.py search` from the Mac mini through
  `https://memory.ops.markcheli.com/mcp`, the host (`curl
  http://192.168.1.179:30140/mcp` answers), and the knowledge and homelab-mcp
  pods through `basic-memory.basic-memory.svc.cluster.local:8000`.
