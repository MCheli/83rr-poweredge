# Monitoring stack (metrics)

Prometheus, Grafana and the exporters for the 83RR PowerEdge. Logs, alert routes
and the status page: [docs/OBSERVABILITY.md](../../docs/OBSERVABILITY.md).

Since 2026-12-07 (k3s move, phases 6 and 8) Prometheus, Grafana and node-exporter run in
k3s and are defined in the private GitOps repo **MCheli/homelab-k8s** (`apps/prometheus`,
`apps/grafana`, `apps/node-exporter`); container metrics come from the kubelet's
built-in cAdvisor and NGINX metrics from the edge pod's exporter sidecar (the Docker
cAdvisor and NGINX exporter were retired). What is left in this folder is the copy
the Compose rollback would load (until Tasks #290); edit the live config in homelab-k8s.

## Components

| Component | Runs in | Reached at | People use |
|-----------|---------|------------|------------|
| Prometheus | k3s `prometheus` (PVC `prometheus-data`, 30-day TSDB) | NodePort `192.168.1.179:30160`; in-cluster `prometheus.prometheus.svc.cluster.local:9090` | https://prometheus.ops.markcheli.com (LAN + basic auth) |
| Grafana | k3s `grafana` (PVC `grafana-data`, grafana.db) | NodePort 30161; in-cluster `grafana.grafana.svc.cluster.local:3000` | https://dashboard.ops.markcheli.com (LAN) |
| node-exporter | k3s `node-exporter` (DaemonSet: hostPID, `/` read-only, `logs/textfile`) | in-cluster only, `node-exporter.node-exporter.svc.cluster.local:9100` | - |
| kube-state-metrics | k3s (Argo CD Helm app) | in-cluster `kube-state-metrics.kube-state-metrics.svc.cluster.local:8080` (NodePort 30910 too) | - |
| cAdvisor | Docker | `172.24.0.1:9180` (published on the infrastructure network's gateway only) | https://cadvisor.ops.markcheli.com (LAN + basic auth) |
| NGINX exporter | Docker | `172.24.0.1:9113` | - |

The NodePorts answer the host, Docker containers and pods, never a LAN device
directly (NetworkPolicies in homelab-k8s): the `*.ops` vhosts add basic auth on top
of the LAN allowlist, and the NodePorts must not bypass it.

## Where the config lives

| What | File |
|---|---|
| Scrape config | homelab-k8s `apps/prometheus/prometheus.yml` (a ConfigMap; a merged change rolls the pod) |
| Grafana datasource | homelab-k8s `apps/grafana/datasources/datasources.yaml` (Prometheus in-cluster, uid `prometheus`) |
| Dashboards (7) | homelab-k8s `apps/grafana/dashboards/*.json` + `dashboards.yaml` |
| Alert rules (12), contact points (ntfy-high/low), policy | homelab-k8s `apps/grafana/alerting/` |
| cAdvisor, NGINX exporter | `docker-compose.yml` here |
| Rollback copies | `prometheus.yml` and `grafana/provisioning/` here (NodePort addresses instead of in-cluster names) |

The JSON files directly in this folder (`grafana-dashboard*.json`) are old exports
and are not provisioned anywhere.

## Scrape targets

Five jobs every 15 s; each keeps the `instance` label it had under Compose, so the
history copied with the TSDB continues as the same series:

| Job | Target | `instance` label |
|---|---|---|
| prometheus | `localhost:9090` | `localhost:9090` |
| cadvisor | `172.24.0.1:9180` | `cadvisor:8080` |
| nginx-exporter | `172.24.0.1:9113` | `nginx-exporter:9113` |
| node-exporter | in-cluster `:9100` | `node-exporter:9100` |
| kube-state-metrics | in-cluster `:8080` | `192.168.1.179:30910` |

cAdvisor sees Docker containers by name (and pod cgroups without names); k3s pods
show up through kube-state-metrics (state, restarts, readiness).

## Common commands (on the server)

```bash
# Target health
curl -s http://192.168.1.179:30160/api/v1/targets | \
  python3 -c "import sys,json; [print(t['labels']['job'], t['health']) for t in json.load(sys.stdin)['data']['activeTargets']]"
make health                       # includes the targets

# A query
curl -s http://192.168.1.179:30160/api/v1/query --data-urlencode 'query=up'

# Reload / restart
make prometheus-reload            # lifecycle API (a merged ConfigMap change rolls the pod anyway)
make grafana-reload               # rollout restart of the Grafana pod

# Logs
kubectl -n prometheus logs deploy/prometheus --tail=50
kubectl -n grafana logs deploy/grafana --tail=50

# An exporter's raw metrics
kubectl -n node-exporter exec ds/node-exporter -- wget -qO- localhost:9100/metrics | head
```

## Useful queries

```promql
# Host CPU %
100 - (avg(irate(node_cpu_seconds_total{mode="idle"}[5m])) * 100)
# Host memory %
(1 - (node_memory_MemAvailable_bytes / node_memory_MemTotal_bytes)) * 100
# Root disk %
(1 - (node_filesystem_avail_bytes{mountpoint="/"} / node_filesystem_size_bytes{mountpoint="/"})) * 100
# Docker container CPU (cores) and memory
rate(container_cpu_usage_seconds_total{name!=""}[1m])
container_memory_usage_bytes{name!=""}
# k3s pods not Ready / restarts
kube_pod_status_ready{condition="false"} == 1
increase(kube_pod_container_status_restarts_total[15m])
# NGINX
nginx_connections_active
rate(nginx_http_requests_total[1m])
```

## Data retention

Prometheus keeps 30 days (`--storage.tsdb.retention.time=30d` in homelab-k8s
`apps/prometheus/deployment.yaml`) on the `prometheus-data` PVC
(`/data/k3s/storage/pvc-*_prometheus_prometheus-data`), mirrored nightly to the NAS by
`scripts/backup.sh` (`K3S_VOLUMES`). XOR2 chunks stay off, so an older Prometheus
can still read the TSDB after a rollback.

## Alerting

Grafana's unified alerting evaluates the 12 rules every minute and pushes to ntfy
(`ntfy-high` for `severity=critical`, `ntfy-low` otherwise). Rule list, priorities
and how to test the route: [docs/OBSERVABILITY.md#alerting](../../docs/OBSERVABILITY.md#alerting).

## Troubleshooting

- **A dashboard shows "No data"**: check the targets (above), then the datasource
  health in Grafana (Connections → Data sources → Prometheus → Test). The datasource
  uid must stay `prometheus`; dashboards and rules refer to it.
- **cAdvisor or NGINX exporter target down**: `docker ps | grep -E 'cadvisor|exporter'`,
  `ss -tln | grep 172.24.0.1`. If the infrastructure network were recreated with a
  different subnet, the `172.24.0.1:` port bindings in `docker-compose.yml` fail at
  `up`: change them and the targets in homelab-k8s together.
- **node-exporter target down**: `kubectl -n node-exporter get pods`; the textfile
  directory `~/83rr-poweredge/logs/textfile` must exist (the DaemonSet mounts it with
  `type: Directory`).
- **Rollback to Compose**: `make k8s-rollback a=prometheus` (and `a=grafana`,
  `a=node-exporter`), then point nginx, the Grafana datasource and daily-report back
  at the Docker names (CLAUDE.md "Hybrid state" table).
