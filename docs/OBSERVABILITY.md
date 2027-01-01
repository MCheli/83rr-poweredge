# Observability: logs, metrics, dashboards, alerting

How the homelab watches itself: where logs and metrics come from, where they are
stored, which dashboards exist, and how alerts reach a phone. Config lives in the
repo; this page is the map.

| Piece | What it does | Config | UI |
|---|---|---|---|
| Piece | Runs in | What it does | Config | UI |
|---|---|---|---|---|
| **Fluent Bit** | k3s DaemonSet since 2026-12-07 (`fluent-bit`) | ships k3s pod logs, any Docker container's logs and a few host log files to OpenSearch | homelab-k8s `apps/fluent-bit/` (this repo's `infrastructure/fluent-bit/` is the rollback's copy) | none |
| **OpenSearch** | k3s, NodePort 30162 | log store (daily indices `logs-homelab-YYYY.MM.DD`), log-based alert monitors | `infrastructure/opensearch/config/` (applied through the API); manifests homelab-k8s `apps/opensearch` | <https://opensearch.ops.markcheli.com> (API) |
| **OpenSearch Dashboards** | k3s, NodePort 30163 | Discover, saved searches, 4 log dashboards | `infrastructure/opensearch/config/saved_objects/` | <https://logs.ops.markcheli.com> |
| **Prometheus** | k3s, NodePort 30160 | metrics, 15 s scrapes, 30-day retention | homelab-k8s `apps/prometheus/prometheus.yml` | <https://prometheus.ops.markcheli.com> |
| **node-exporter** | k3s DaemonSet | host metrics, plus textfile metrics written by cron scripts | homelab-k8s `apps/node-exporter` | none |
| **container metrics / NGINX exporter** | k3s since 2026-12-07: the kubelet's built-in cAdvisor (job `cadvisor`) and a sidecar of the edge nginx (job `nginx-exporter`) | container and nginx metrics, same job/instance/`name` labels as the Compose containers had | homelab-k8s `apps/prometheus/prometheus.yml`, `apps/edge` | none (the cadvisor.ops UI retired) |
| **Grafana** | k3s, NodePort 30161 | 7 provisioned dashboards, 12 Prometheus alert rules | homelab-k8s `apps/grafana/` | <https://dashboard.ops.markcheli.com> |
| **Uptime Kuma** | k3s since 2026-12-07 (`uptime-kuma`, NodePort 30164) | external up/down probes and the public status page | `scripts/setup_uptime_kuma.py` | <https://status.markcheli.com> |
| **Dependency-Track** | k3s | CVEs in every running container's SBOM | `docs/dependency-track.md` | <https://deptrack.ops.markcheli.com> |
| **ntfy** | k3s, NodePort 30105 | where every alert ends up (topic `homelab`) | homelab-k8s `apps/ntfy/server.yml` | <https://ntfy.markcheli.com> |

The `*.ops` hostnames are LAN-only (nginx allowlist, see `CLAUDE.md`). The
observability NodePorts answer the host, Docker containers and pods, never a LAN
device directly (their `*.ops` vhosts add basic auth). Scripts on the server use
them: `curl http://192.168.1.179:30162/...` for OpenSearch, `:30160` for
Prometheus. Moved to k3s on 2026-12-07 (phase 6; evidence in homelab-k8s
`docs/runbook.md` "Observability stack").

---

## Logs

### Pipeline

```
docker logs ─┐
docker events ┤                                    ingest pipeline
plex, seafile ├─▶ Fluent Bit ──(filters)──▶ OpenSearch ──(homelab-logs)──▶ logs-homelab-YYYY.MM.DD
fail2ban.log ─┘        │                                                    (ISM: 7 d hot, delete at 90 d)
                       └─▶ /var/log/pg-auth/ (tallied-db auth lines, for fail2ban)
```

**Inputs** (`infrastructure/fluent-bit/fluent-bit.conf`):
- every container's JSON log under `/var/lib/docker/containers/`, with the
  container name added by `extract_container.lua`;
- the Docker event stream (`docker_events`), normalised by `docker_metadata.lua`:
  `die`/`kill`/`oom` become `level: ERROR`, and the record gets `event_type`,
  `compose_project`, `compose_oneoff`, `exit_code` and `image`, so restarts, OOMs and
  Watchtower updates are queryable without grepping log text;
- Plex's and Seafile's own log files, and the host's `/var/log/fail2ban.log`
  (tagged `container_name: plex`, `seafile`, `fail2ban`, `source: file`);
- k3s pod logs (since 2026-12-07): `/var/log/containers/*.log` (CRI format,
  kube-system left out) with `source: k8s`, `k8s_namespace`, `k8s_pod`,
  `k8s_container`. `container_name` is the k8s container name when it equals the
  namespace (every moved app, so `tasks-demo` etc. keep their Compose name and
  their parsing), otherwise `<namespace>-<container>`: CloudNativePG instances are
  `<app>-postgres` (e.g. `tasks-demo-postgres`; CNPG logs JSON), dump jobs
  `<app>-pg-dump`, Argo CD `argocd-server`. Details: `infrastructure/fluent-bit/README.md`.

**Since phase 8 (2026-12-07)** Fluent Bit is a k3s DaemonSet without the
Docker event stream (no docker.sock in pods) and nothing runs in Docker, so
`container-died` and the Docker-restart gate of the noisy monitors (the
"deploy noise" classification) see no events any more. A tallied-db record
from CloudNativePG is rebuilt into the Compose log line (`container_name
tallied-db`) for fail2ban and the pg-* monitors.

**k3s gaps**: the Docker-event inputs (`container-died` monitor, the restart gate
of the noisy monitors) don't see pods. Pod restarts and pods that aren't Ready
alert through the Grafana rules `hl-pod-restarting` / `hl-pod-not-ready`
instead, and a k8s rollout (Image Updater, the nightly demo reseed) is not
recognised as "deploy noise". Rollouts are zero-downtime (new pod Ready before
the old one stops, 10 s preStop), so they rarely produce 5xx.

**Dropped before indexing** (noise with no signal): successful healthchecks (`GET
/health`, `/api/health`, `/api/v1/health` answered 200), Plex `DEBUG`/`VERBOSE`
lines, and tallied-db's routine connection lines (local-socket connections and the
"received"/"authenticated" lines; remote "connection authorized" lines are kept for
the `pg-tld-login` monitor).

**Parsing** happens in the OpenSearch ingest pipeline `homelab-logs`
(`ingest_pipeline_homelab_logs.json`, the index template's default pipeline), one
grok branch per log format: nginx (combined + XFF + host/upstream/timing),
uvicorn/asgi apps, gunicorn, Watchtower, OpenSearch and Dashboards, Seafile, Fluent
Bit, fail2ban, and Postgres (`*-db`). Levels are normalised to upper case (`WARN` →
`WARNING`); lines no branch matches get a level from a fallback regex (the first
CRITICAL/FATAL/ERROR/WARNING/INFO/DEBUG/TRACE word). Agent pods (k8s namespace
`agents`) are the exception: their JSON transcript lines and `AGENT_RESULT` lines
quote tool output and code, so they skip the fallback and have no level, except an
`AGENT_RESULT {"status":"failed"...}` line (a run that failed), which is `ERROR`.
Their `[agent-runner]` lines still use the fallback (since 2026-12-16).

**Retention**: ISM policy `ism_policy_homelab_logs.json`, hot for 7 days, then
read-only, deleted at 90 days (about 90 daily indices at any time).

**Other writers**: a few cron scripts post documents straight into the same indices,
so they can be alerted on like logs: `backup.sh` (`event_type: backup_completed`),
`renew-letsencrypt-certs.sh` (`renew_completed` / `renew_failed`) and
`emit_security_telemetry.sh` (`security_unexpected_port`,
`security_external_db_conn`). Until 2026-12-04 `emit_host_metrics.sh` also posted
disk/memory/CPU/load (`metric`) every 5 min for the OpenSearch monitor
`host-disk-pressure`; both were retired because the Grafana rules `hl-disk-85` /
`hl-disk-95` alert on the same disks (`scripts/archive/`,
`infrastructure/opensearch/config/alerting/retired/`).

**Host log files** (since 2026-12-15): the logs that cron jobs and host scripts
write to files (`~mcheli/83rr-poweredge/logs/*.log` such as `backup.log` and
`offsite-backup.log`, `/data/backup-status/*.log`, `/data/ai-context/logs/*.log`,
`~mcheli/letsencrypt/logs/*.log` and `/var/log/host-apply.log`) are shipped by
Fluent Bit (MCheli/homelab-k8s `apps/fluent-bit`, tag `host.*`) into their own
daily indices, `logs-host-*`, not `logs-homelab-*`. So they never reach the
`logs-homelab-*` monitors (an old ERROR line read from the start of a file can't
page `error-rate-5m`; failed cron jobs already alert through `cron-notify.sh`) and
don't change the control page's error counts. Each line has `log`, `log_file` (the
host path), `container_name` (`host-<file name without .log>`, e.g. `host-backup`),
`source: host`, `offset` (byte offset in the file, for ordering) and `level` when
the line has a level word. `@timestamp` is when Fluent Bit read the line: live
lines within seconds of being written; lines already in a file when shipping
started were read from the start of the file and carry that read time. Agents read
them through the control connector (`control_logs_search`, `control_logs_tail`),
no sudo needed. Mappings and retention (90 days, as for the other logs):
`index_template_logs_host.json` and `ism_policy_logs_host.json`, applied with
`infrastructure/opensearch/config/apply-host-logs.sh` (any account on the server;
`--check` shows what's live). Apply them before Fluent Bit first writes a
`logs-host-*` index.

Applying template, pipeline and Fluent Bit changes in the right order:
`infrastructure/opensearch/config/alerting/README.md`, "Rollout order".

### Index pattern and fields

Index pattern `logs-homelab-*` (saved object id `logs-homelab`), time field
`@timestamp`. Mappings: `index_template_logs_homelab.json`; after a mapping change,
refresh the field list in *Dashboards Management → Index patterns*.

| Field | Type | Set by | Notes |
|---|---|---|---|
| `@timestamp` | date | Fluent Bit | The time field to use everywhere. |
| `time` | date | Docker JSON | Original write time; within a millisecond of `@timestamp`. |
| `app_time` | keyword | grok | The app's own timestamp (formats vary, so kept as text). |
| `container_name`, `container_id` | keyword | Lua filters | Name as in `docker ps`; first 12 chars of the id. |
| `stream` | keyword | Docker | `stdout` / `stderr`. |
| `log` | text | Fluent Bit | The raw line; always present. |
| `msg` | text | grok | Message body without level/timestamp. |
| `level` | keyword | grok / fallback | `DEBUG`, `INFO`, `WARNING`, `ERROR`, `CRITICAL`, `FATAL`. |
| `logger`, `scope`, `subscope`, `thread_id`, `pid` | keyword | grok | Logger/module and process details where the format has them. |
| `method`, `path`, `status`, `bytes`, `http_version` | keyword / integer / long | nginx and app access logs | `path` has no query string. |
| `client_ip` | ip | access logs, Postgres, fail2ban | A real `ip` type: CIDR queries work. |
| `client_port`, `remote_user`, `referrer`, `user_agent`, `x_forwarded_for` | various | access logs | |
| `host`, `upstream_addr`, `upstream_status`, `upstream_response_time`, `request_time` | keyword / float | nginx | Which vhost, which backend, how long. |
| `healthcheck` | boolean | pipeline | `true` only for genuine probes (Kuma, Docker HEALTHCHECK, LAN curl/wget). Successes are dropped at Fluent Bit, so any `healthcheck:true` document is a failure. |
| `event_type`, `event_scope` | keyword | Docker events, pipeline, scripts | e.g. `die`, `start`, `fail2ban_ban`, `pg_auth_failure`, `backup_completed`, `metric`. |
| `compose_project`, `compose_oneoff`, `exit_code`, `image` | keyword / integer | Docker events | `exit_code` 137 = SIGKILL/OOM, 143 = SIGTERM. |
| `wt_failed`, `wt_updated`, `wt_scanned`, `extras` | integer / text | Watchtower | Per update session. |
| `pg_user`, `pg_db` | keyword | Postgres | From the tallied-db log prefix. |
| `metric_name`, `metric_value` | keyword / float | `emit_security_telemetry.sh` (`metric_name`); `emit_host_metrics.sh` until 2026-12-04 | |
| `source` | keyword | several | `file` for the Plex/Seafile/fail2ban file inputs. |
| `ingest_error` | text | pipeline `on_failure` | A processor failed: `_exists_:ingest_error` finds broken parses. |

### Log dashboards (OpenSearch Dashboards)

Exported in `infrastructure/opensearch/config/saved_objects/*.ndjson`; a fresh
install imports them with `POST /api/saved_objects/_import` on Dashboards.

| Dashboard | What's on it |
|---|---|
| **Service Health Overview** | log volume and error rate by service, level breakdown, recent errors and warnings |
| **HTTP Edge (nginx)** | status-code distribution, top paths, top client IPs, 5xx / 4xx / 401 events |
| **Operations & Lifecycle** | healthcheck failures, Watchtower update failures, lines the parser couldn't read |
| **Lifecycle History** | backups, image updates and container restarts over time |

### Querying logs

From a terminal, `scripts/logq.sh` runs read-only searches (on the server or from a
machine that can ssh to it): `logq.sh errors 6` (errors in the last 6 h),
`logq.sh errors 1 tasks`, `logq.sh 'container_name:tasks AND log:timeout' 2`. It
prints hits per container and the top messages, and exits 1 when anything matched,
so a deploy check can use it.

Discover queries (Lucene):

| What | Query |
|---|---|
| Errors right now | `level:(ERROR OR CRITICAL OR FATAL)` |
| Server errors at the edge | `container_name:nginx AND status:[500 TO 599]` |
| One vhost | `container_name:nginx AND host:"tasks.markcheli.com"` |
| Failed auth at the edge | `container_name:nginx AND status:401` |
| Healthcheck failures | `healthcheck:true` |
| Containers that died | `event_scope:container AND event_type:die AND NOT exit_code:0` |
| Watchtower failures | `container_name:watchtower AND wt_failed:>0` |
| fail2ban bans | `container_name:fail2ban AND event_type:fail2ban_ban` |
| Lines the parser couldn't read | `_exists_:ingest_error` |
| External (non-LAN) requests | `container_name:nginx AND NOT client_ip:192.168.0.0/16` |

---

## Metrics

**Prometheus** runs in k3s since 2026-12-07 (MCheli/homelab-k8s `apps/prometheus`,
NodePort 30160; its 30-day TSDB was copied over, so history is continuous). Its
scrape config (`apps/prometheus/prometheus.yml` there) has five jobs every 15 s:
`prometheus`, `cadvisor` (since 2026-12-07 the kubelet's built-in cAdvisor at
`https://192.168.1.179:10250/metrics/cadvisor`, authenticated with Prometheus's
ServiceAccount token, `nodes/metrics` only), `nginx-exporter` (since 2026-12-07
the edge nginx's sidecar, `nginx-metrics.edge:9113`), `node-exporter` (a k3s
DaemonSet) and `kube-state-metrics` (k3s object state: pods, Deployments,
restarts, readiness). Every job keeps the `instance` label it had under Compose
(`cadvisor:8080`, `node-exporter:9100`, ...), so series continue across the move,
and the `cadvisor` job relabels `name` the way the dashboards
expect: the k8s container name (= the old Compose name for
moved apps), `<namespace>-postgres` / `edge-reloader` for generic names, and the
namespace for the pod's network counters. From the host:
`curl http://192.168.1.179:30160/api/v1/query?query=up`; from the LAN, the UI.
`infrastructure/monitoring/prometheus.yml` here is only the Compose rollback's copy.

**node-exporter built-ins** used by rules besides the usual CPU/memory/filesystem: the
mdadm collector (on by default, `/proc/mdstat`): `node_md_state{device,state}`,
`node_md_disks{state="active|failed|spare"}`, `node_md_disks_required`,
`node_md_blocks`, `node_md_blocks_synced`.

**Textfile metrics**: node-exporter reads `logs/textfile/*.prom` (hostPath into
the DaemonSet), written by cron scripts (alert metrics, cron job results,
Dependency-Track gauges). The list of files and metrics is under "Alerting" below.

**Grafana dashboards** (Grafana in k3s since 2026-12-07, NodePort 30161;
provisioned from homelab-k8s `apps/grafana/dashboards/`, a ConfigMap, so a merged
change rolls the pod):

| Dashboard | File |
|---|---|
| Infrastructure Overview | `infrastructure-overview.json` |
| System Metrics (node-exporter) | `system.json` |
| Docker Containers | `containers.json` |
| Containers — Glance | `containers-glance.json` |
| Docker Services | `docker-services.json` |
| NGINX | `nginx.json` |
| Dependency-Track trend | `dependency-track.json` |

The JSON files directly under `infrastructure/monitoring/` are older exports and are
not provisioned. More on the exporters and queries: `infrastructure/monitoring/README.md`.

---

## Alerting

Every alert ends up as a push from the self-hosted **ntfy** (`ntfy.markcheli.com`,
topic `homelab`, deny-all auth) to Mark's phone. Publishers use the write-only
`alerts` user's token (`NTFY_PUBLISH_TOKEN` in `.env`, never in the repo); the phone
reads with the read-only `mark` user (1Password Agents / "ntfy phone user"). ntfy setup,
users and token rotation: `infrastructure/opensearch/config/alerting/README.md`.

**Where ntfy runs** (since 2026-12-07): in k3s (MCheli/homelab-k8s `apps/ntfy`,
NodePort 30105; its `server.yml` is a ConfigMap there, `user.db`/`cache.db` on the
`ntfy-data` PVC). Publishers post to its NodePort `http://192.168.1.179:30105`
(no internet hop): the OpenSearch channel `ntfy-homelab` (OpenSearch is a pod
too, the NodePort works from there), Uptime Kuma's notification, Watchtower,
and the host scripts (`cron-notify.sh`, `sbom-scan.sh`,
`ha-auto-update.py`, with `https://ntfy.markcheli.com` as their fallback). The
Grafana contact points and Dependency-Track use
`http://ntfy.ntfy.svc.cluster.local/`; NUT and flask-api use the public URL. The old
Docker name `http://ntfy` no longer resolves. User and ACL admin:
`kubectl -n ntfy exec deploy/ntfy -- ntfy user|access|token ...`.

**Claude reads the same alerts** (since 2026-12-05): the claude.ai control
connector (control-page, https://control.markcheli.com/mcp; MCheli/83rr-control)
reads ntfy in-cluster as the ntfy user `claude-reader` (read-only on `homelab`
only; token `NTFY_READ_TOKEN` in `.env`, copy in 1Password Agents / "ntfy
claude-reader token"), so a claude.ai chat can list the last 72 hours of pushes.
Until the per-app MCP split (Tasks #315) this was homelab-mcp's `alerts_recent`
(retired; `infrastructure/homelab-mcp/README.md`).

**Priorities:** 4–5 (high/urgent) buzz the phone; 3 makes a normal sound; 1–2 are
silent and only show in the ntfy app. Only things that need action soon use 4+.

### Routes

| Route | Source of truth | What it sends | Priority |
|---|---|---|---|
| OpenSearch alerting | `infrastructure/opensearch/config/alerting/monitors/*.json` (`apply-monitors.py`) | log-based monitors: error rate, nginx 5xx, auth brute force, healthcheck failures, container died, **backup heartbeat absent 26 h** (`backup-no-heartbeat`), **LE renewal failed**, **the NAS's own warning/error lines** (`nas-dsm-warning`, `device-nas` in `logs-host-*`), security telemetry, fail2ban, Postgres | per monitor (see that README, "Phone alerts: what each one means") |
| Uptime Kuma | `scripts/setup_uptime_kuma.py` (games: the games portal's `/api/status/<game>` since 2026-12-16; the ARK push monitor and its cron are paused/off; the Pi wall screen pushes its nightly update result) | public endpoint up/down, a refused Pi update | 4 |
| Grafana unified alerting | MCheli/homelab-k8s `apps/grafana/alerting/` (`rules.yaml`, `contact-points.yaml`, `policies.yaml`; the copy under `infrastructure/monitoring/grafana/provisioning/` is the Compose rollback's) | Prometheus rules below | 4 for `severity=critical`, 2 for `warning` |
| Cron jobs | `scripts/cron-notify.sh` wrapping every crontab line | "cron job failed: NAME" once per failure streak; "recovered" on the next success | 4 failed, 2 recovered |
| NUT (UPS) | `infrastructure/nut/upssched-cmd` | on battery, low battery, shutdown, back on mains | 2–5 (`infrastructure/nut/README.md`) |
| Dependency-Track | `scripts/sbom-scan.sh`, `scripts/deptrack-setup.sh` | new HIGH/CRITICAL CVEs | 3 |
| Off-site server check | `.github/workflows/server-down-check.yml` (GitHub Actions) | server, its power or its internet line gone: a GitHub **issue** assigned to Mark (email), not ntfy (see below) | email |

### Off-site server check (GitHub Actions)

Every route above runs on the server, so a dead server, a power cut that outlasts
the UPS or a dead internet line would alert nobody (and the nightly backups would
stop silently). `.github/workflows/server-down-check.yml` runs on GitHub's runners
every 30 minutes (`17,47 * * * *`) and fetches `www`, `cookbook` and `tasks`
`.markcheli.com` with curl (20 s timeout, 2 retries). Only a 2xx/3xx counts as up
(Cloudflare answers 52x itself when the origin is gone); the server counts as down
only when **all three** fail, so one broken app doesn't page. No ntfy, no
third-party service, no actions (the runner's `gh` with the job's `GITHUB_TOKEN`,
`permissions: issues: write`). The aim is knowing within hours, not minutes:
GitHub may start scheduled runs late.

When it is down:

1. **An issue** "Home server is not answering (outside check)", label
   `server-down`, opened by `github-actions[bot]`, **assigned to MCheli** and
   **@MCheli** in the body, with the time, each site's status code and the run link.
   Assignment and mentions are "participating" notifications (GitHub docs,
   "Configuring notifications"), which reach Mark's inbox. While such an issue is
   open, later failing runs add nothing, so a long outage sends **one** email.
2. **The run fails**, as a second route. GitHub sends a failed scheduled run to the
   user who created the workflow (MCheli; it moves to whoever later edits the `cron`
   line or re-enables the workflow), but only if Actions notifications are on in that
   user's settings. On 2026-12-16 the forced-failure run's email never reached Mark's
   inbox (none had in 14 days), so this route is assumed off; the issue is the one
   that counts.

The first passing run after that comments "Back up at <time>" with the status codes
and closes the issue. Don't close it by hand while the server is still down: the
next failing run would open a new one.

- **60-day rule**: GitHub disables scheduled workflows in a public repo after 60
  days without repository activity. This repo has commits most days, so it does not
  bite; if the repo ever goes quiet, push a commit or re-enable the workflow
  (Actions tab), which makes that user the failed-run recipient.
- **Test the route**: `gh workflow run server-down-check.yml -R MCheli/83rr-poweredge -f force_failure=true`
  checks a `.invalid` host: the run fails and opens a test issue (marked as a test).
  A normal run afterwards (`gh workflow run server-down-check.yml -R MCheli/83rr-poweredge`)
  must pass and close it. Proven 2026-12-16 (see History).
- It is not a PR or required check: `schedule` and `workflow_dispatch` only.

### Grafana rules (Prometheus)

Grafana-managed rules, evaluated every minute against the `prometheus` datasource and
provisioned read-only from homelab-k8s `apps/grafana/alerting/rules.yaml` (a merged
change rolls the Grafana pod; UI edits are refused). Group key `alertname`, so one push per rule even when several series fire.
Critical alerts repeat every 4 h while firing, warnings once a day; resolved notices go
to the same contact point.

| Rule (uid) | Condition | For | Severity |
|---|---|---|---|
| Prometheus target down (`hl-target-down`) | `up < 1` (prometheus, cadvisor, node-exporter, nginx-exporter, kube-state-metrics) | 5 m | critical |
| Disk above 85% (`hl-disk-85`) | `/`, `/data`, `/storage`, `/mnt/nas` used > 85% | 15 m | warning |
| Disk above 95% (`hl-disk-95`) | same mounts > 95% | 5 m | critical |
| Host memory pressure (`hl-memory-low`) | `MemAvailable/MemTotal < 10%` | 15 m | critical |
| k3s pod restarting repeatedly (`hl-pod-restarting`) | more than 1 container restart in 15 min (`increase(kube_pod_container_status_restarts_total[15m])`), per namespace/pod/container | 5 m | critical |
| *(retired 2026-12-09, homelab-k8s #70)* `hl-restart-loop` | counted new container starts per cAdvisor name, so every k3s rollout looked like a restart; `hl-pod-restarting` covers real restarts | | |
| k3s pod not Ready (`hl-pod-not-ready`) | a Running/Pending/Unknown pod with `kube_pod_status_ready{condition="false"}` (finished Job pods excluded) | 5 m | critical |
| Backup not succeeded in 26 h (`hl-backup-stale`) | `homelab_cron_last_success_timestamp_seconds{exported_job="backup"}` older than 26 h (the file's `job` label is scraped as `exported_job`; until 2026-12-04 the rule matched `job` and so never had data) | 10 m | warning (backstop to the OpenSearch heartbeat monitor) |
| Certificate expires in under 14 days (`hl-cert-expiry`) | any `ssl_certificate` in `production.conf`, and what the NAS serves on 443 (`cert="nas.ops.markcheli.com"`, read live, last value kept while the NAS is unreachable; since 2026-12-22, agent task #551) | 1 h | warning (LE renews at 30 days; renewal failures already alert) |
| UPS on battery (`hl-ups-on-battery`) | `homelab_ups_on_battery > 0` | 1 m | warning (backstop; NUT sends the loud push itself) |
| Alert metrics stale (`hl-alert-metrics-stale`) | `logs/textfile/homelab-alerts.prom` missing or > 10 min old | 5 m | warning |
| node-exporter textfile parse error (`hl-textfile-error`) | `node_textfile_scrape_error > 0` | 10 m | warning |
| RAID array degraded (`hl-md-degraded`) | md0 (`/storage`, RAID 5 over the six SSDs) has a member missing (`node_md_disks_required` − `node_md_disks{state="active"}`) or marked failed (`node_md_disks{state="failed"}`); text says how to replace the disk | 1 m | critical |
| RAID array inactive or not reported (`hl-md-inactive`) | `node_md_state{device="md0",state="inactive"}` is 1; no data (md0 not assembled) alerts too | 5 m | critical |
| RAID array resync or rebuild running (`hl-md-resync`) | `node_md_state` is `resync`, `recovering` or `check` (the monthly scrub too), with % done | 1 m | warning |
| Server inlet air too warm (`hl-inlet-temp-high`) | iDRAC `Inlet Temp` above 32 °C (Dell's R630 continuous-operation limit is 35 °C; the iDRAC itself warns at 42 °C); no data stays OK | 15 m | warning |
| Disk SMART health failed (`hl-smart-health-failed`) | a disk read by `smart-health` and not PASSED | 1 m | critical |
| Disk SMART check blind (`hl-smart-disks-missing`) | fewer than 8 disks read, or the last run > 2 h 10 min old; no data (file gone) alerts too | 10 m | critical |
| Disk bad-sector counters rising (`hl-smart-counters-rising`) | SMART attribute 5, 187, 197 or 198 higher than 6 h ago | 1 m | critical |
| Disk bad-sector counters above 0 (`hl-smart-counters-nonzero`) | SMART attribute 5, 187, 197 or 198 > 0 | 10 m | warning |

Query errors (Prometheus unreachable) raise a `DatasourceError` alert after the same
pending period. No Alertmanager: Grafana's built-in one does routing and grouping.

**Textfile metrics** (node-exporter, `logs/textfile/` → `/textfile`):
- `scripts/emit_alert_metrics.sh` (cron every minute) → `homelab-alerts.prom`:
  `homelab_cert_not_after_timestamp_seconds{cert}` (plus the NAS's live certificate and
  `homelab_cert_probe_last_success_timestamp_seconds{cert}`, when that read last worked;
  cache `logs/textfile/nas-cert.cache`), `homelab_ups_up`,
  `homelab_ups_on_battery`, `homelab_ups_low_battery`,
  `homelab_ups_battery_charge_percent`, `homelab_ups_battery_runtime_seconds`,
  `homelab_ups_load_percent` (from `upsc ups@localhost`, no login needed).
- `scripts/cron-notify.sh` → `cron-<job>.prom`: `homelab_cron_last_run_timestamp_seconds`,
  `homelab_cron_last_exit_code`, `homelab_cron_last_success_timestamp_seconds` (label `job`).
- `scripts/sbom-scan.sh` → `deptrack.prom` (Dependency-Track portfolio gauges).
- `scripts/offsite-backup.sh` → `offsite-backup.prom`: `homelab_offsite_snapshots`,
  `homelab_offsite_repo_bytes`, `homelab_offsite_metrics_timestamp_seconds` (nightly, or
  `offsite-backup.sh metrics`); `offsite-restore-test.prom`:
  `homelab_offsite_restore_test_success` (1/0), `homelab_offsite_restore_test_timestamp_seconds`
  (Sunday restore tests).
- `smart-health.timer` (root, hourly, `infrastructure/host-apply`) → `smart-health.prom`:
  `homelab_smart_read_ok`, `homelab_smart_health_passed`, `homelab_smart_temperature_celsius`,
  `homelab_smart_attribute_raw{id="5|187|197|198"}` (labels `device`, `type`, `model`, `serial`),
  `homelab_smart_disks_found`, `homelab_smart_disks_expected`,
  `homelab_smart_last_run_timestamp_seconds`; and, through `cron-notify.sh`,
  `cron-smart-health.prom` like a cron job. smartd (`smartmontools.service`) still runs
  and mails root, which nobody reads: this timer is the alerting path.
- `server-thermals.timer` (root, every minute, `infrastructure/host-apply`) → `server-thermals.prom`,
  read-only from the iDRAC over in-band IPMI: `homelab_ipmi_fan_rpm{sensor="Fan1A..Fan7B"}`,
  `homelab_ipmi_temperature_celsius{sensor="Inlet Temp|Exhaust Temp|CPU1 Temp|CPU2 Temp"}`,
  `homelab_ipmi_power_watts{source="dcmi"}` (`source="sdr"` when DCMI gives nothing),
  `homelab_ipmi_current_amps{sensor}`, `homelab_ipmi_voltage_volts{sensor}` (PSU input),
  `homelab_ipmi_read_ok`, `homelab_ipmi_fans_found`, `homelab_ipmi_run_duration_seconds`,
  `homelab_ipmi_last_run_timestamp_seconds`. Shown in the System Metrics dashboard, row
  "Fans, temperatures and power", next to CPU cores busy. No push when a read fails (a
  one-minute job would page on every IPMI hiccup): `homelab_ipmi_read_ok 0` and a failed unit.
  The fans were not visible to node-exporter before (no hwmon fan chip); its hwmon collector
  still gives the CPU package temperatures (`node_hwmon_temp_celsius{chip="platform_coretemp_N",sensor="temp1"}`).
- `memory-errors.timer` (root, hourly at :41, `infrastructure/host-apply`) → `memory-errors.prom`:
  the hardware error records the BIOS hands the kernel firmware-first (GHES, `{N}[Hardware Error]:`
  lines in the kernel log), counted from the journal:
  `homelab_memory_errors{dimm="B3",severity="corrected",window="24h|7d|30d|90d"}`,
  `homelab_memory_error_last_timestamp_seconds{dimm,severity}`,
  `homelab_hardware_errors_other{section,severity,window}`, `homelab_memory_errors_read_ok`,
  `homelab_memory_errors_journal_oldest_timestamp_seconds`, `..._last_run_timestamp_seconds`.
  Why not `node_edac_*`: on the R630 (firmware first mode) corrected memory errors never reach
  sb_edac's counters, which stayed 0 through 7 corrected errors on DIMM B3 (2026-11-28 to
  2026-12-31, Tasks #639), and they reset at every boot. Grafana rule `hl-memory-errors`.
- A job removed from the crontab leaves its `cron-<job>.prom` behind with its last values:
  delete that file when the line goes (the stale `cron-host-metrics.prom`, exit 127 from
  2026-12-04, was removed on 2026-12-11).

### Cron wrapper

Every line in the server's crontab (`crontab -l` as `mcheli`; versioned in
`infrastructure/cron/crontab`) runs through
`scripts/cron-notify.sh NAME COMMAND [ARGS...]`; the log redirect stays at the end of
the line and env assignments go before the wrapper. A non-zero exit sends one push;
further failures stay quiet (state in `logs/cron-notify/NAME.failed`) until a success
sends "recovered". New cron jobs must be added the same way:

```cron
0 2 * * * /home/mcheli/83rr-poweredge/scripts/cron-notify.sh backup /home/mcheli/83rr-poweredge/scripts/backup.sh >> /home/mcheli/83rr-poweredge/logs/backup.log 2>&1
```

### Testing the routes

- OpenSearch + Kuma: `scripts/alert-test.sh` (weekly from the Mac mini's homelab check).
- Grafana: Alerting → Contact points → `ntfy-high` / `ntfy-low` → Test, or as admin
  `POST /apis/notifications.alerting.grafana.app/v1beta1/namespaces/default/receivers/<name>/test`
  (`<name>` from `GET …/receivers`, e.g. `bnRmeS1oaWdo` for ntfy-high) with body
  `{"integration": {"uid": "ntfy-high", "type": "webhook", "settings": {…url, httpMethod, authorization_scheme…}, "secureFields": {"authorization_credentials": true}}, "alert": {"labels": {"alertname": "TEST …"}, "annotations": {"summary": "TEST …"}}}`
  (the stored token is reused; Grafana 13 removed the old `/api/alertmanager/grafana/config/api/v1/receivers/test`).
- Watchtower: a `--run-once --monitor-only` watchtower container that matches no
  container sends only its startup message; set `WATCHTOWER_NOTIFICATION_TITLE_TAG=TEST`.
- Cron wrapper: `CRON_NOTIFY_STATE_DIR=$(mktemp -d) CRON_NOTIFY_TEXTFILE_DIR=/nonexistent scripts/cron-notify.sh TEST-cron-route false`
  sends one "cron job failed: TEST-cron-route" and leaves no state.
- Read what arrived: `GET https://ntfy.markcheli.com/homelab/json?poll=1&since=15m`
  as the `mark` user (or the cache.db query in `scripts/alert-test.sh`).
- **End to end without touching `homelab`** (how the k3s move proved each path on
  2026-12-07): give the `alerts` user write access and `everyone` read access to a
  random scratch topic (`kubectl -n ntfy exec deploy/ntfy -- ntfy access alerts
  p6-scratch-<hex> write-only`, same for `everyone ... read-only`), then
  (1) Grafana: a temporary folder, contact point (same webhook, scratch topic) and an
  always-firing rule (`vector(1) > 0`, `notification_settings.receiver` = that
  contact point) through the provisioning API with `X-Disable-Provenance: true`;
  (2) OpenSearch: a temporary scheduled monitor whose action uses the real
  `ntfy-homelab` channel with the scratch topic in the message body; (3) Kuma: a
  temporary ntfy notification on the scratch topic and an HTTP monitor that can't
  succeed. Poll `http://192.168.1.179:30105/<topic>/json?poll=1`, then delete the
  temporary objects and `ntfy access --reset` both ACLs. All three arrived within a
  minute.
- RAID rules (2026-12-16): a temporary copy of `hl-md-degraded` with the threshold
  at `> -1` (true on a healthy array) in its own rule group, made through the
  provisioning API with `X-Disable-Provenance: true`, went through the real policy to
  `ntfy-high` and reached `homelab` at priority 4 thirty seconds after it fired; then
  `DELETE /api/v1/provisioning/alert-rules/<uid>`. Never test by failing a disk.

---

## Status page

<https://status.markcheli.com> is Uptime Kuma's public status page (slug
`homelab`), built by `scripts/setup_uptime_kuma.py` (re-runnable: it upserts the
monitors, tags, the ntfy notification and the page). Groups: **Public services**
(the `*.markcheli.com` sites), **LAN-only services** (the `*.ops` tools), and
**External SaaS dependencies**; it also checks the ARK and Minecraft game servers
(Minecraft with GameDig; ARK through a push monitor that `scripts/kuma-push-ark.sh`
feeds every minute from host cron, because GameDig's ARK: Survival Ascended query
gets 403 from Epic and a Docker-container monitor would need docker.sock in Kuma).
Kuma probes from the server itself, which is honest about reachability but not an
outside view: an outage of the whole host or its internet link takes the page down
with it; the off-site GitHub Actions check (Alerting above) covers that case. It has its own Let's Encrypt certificate (`letsencrypt-status.crt`) so LAN
clients get a trusted certificate too.

---

## Ideas not built yet

- **Request IDs**: no app propagates an `X-Request-Id` from nginx, so following one
  request across nginx and an app means matching times and paths by hand.
- **Alert inhibition**: when nginx or the whole host is down, every dependent check
  fires. Neither OpenSearch alerting nor Grafana's built-in Alertmanager is set up to
  suppress the dependants.

---

## History

- 2026-05: Fluent Bit → OpenSearch pipeline, ingest pipeline, saved dashboards.
- 2026-10-31: ntfy replaced email alerting (SendGrid, whose free plan had silently
  stopped sending on 2026-09-04).
- 2026-11: Docker events, nginx host/upstream fields, Postgres and fail2ban parsing,
  log-noise cleanup; Grafana alert rules, Watchtower reports and the cron wrapper
  joined ntfy (PRs #88, #89).
- 2026-12-07: ntfy, then Prometheus (with its TSDB), node-exporter, Grafana (with
  grafana.db; provisioning moved to MCheli/homelab-k8s), OpenSearch (with its data
  directory) and Dashboards moved to k3s; Fluent Bit, cAdvisor and the NGINX exporter
  stay in Docker; Kuma's ARK check became a push monitor (PRs #131-#138).
- 2026-12-07 (phase 8): Fluent Bit became a k3s DaemonSet (no Docker event
  stream), container metrics come from the kubelet's cAdvisor and NGINX metrics
  from the edge's sidecar (cAdvisor, the exporter and the cadvisor.ops UI and
  Kuma monitor retired), Watchtower retired with its `watchtower-update-failure`
  monitor (Argo CD Image Updater; its own errors are in
  `argocd-image-updater-controller`'s log, failed pods alert through the
  Grafana pod rules).
- 2026-12-16: off-site server check (DR gap 18): a GitHub Actions workflow fetches three
  public sites every 30 minutes and GitHub emails Mark when all fail; proven with one
  normal and one forced-failure manual run right after the merge (PR #213).
- 2026-12-16 (later): the failed-run email never reached Mark (Actions emails are
  off), so a down server now also opens one `server-down` issue assigned to and
  mentioning MCheli, closed by the next passing run; proven with a forced-failure
  run and a normal run (PR #214).

**Last updated**: 2026-12-16
