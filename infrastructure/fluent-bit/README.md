# Fluent Bit Log Shipper

Fluent Bit collects logs and ships them to OpenSearch for centralized log management.

> **Since 2026-12-07 Fluent Bit is a k3s DaemonSet** (MCheli/homelab-k8s `apps/fluent-bit`,
> where its live config is): it reads every pod's log under `/var/log/containers` (with
> `container_name` = the old Compose name) plus the Plex, Seafile and fail2ban log files.
> Logs: `make k8s-logs a=fluent-bit`; restart: `kubectl -n fluent-bit rollout restart
> ds/fluent-bit`. This folder and
> everything below describe the Compose container, now the stopped rollback copy
> (`make k8s-rollback a=fluent-bit`, until Tasks #290).

## Overview

- **Role**: Log collection and forwarding
- **Image**: fluent/fluent-bit:5.1.5 (pinned by digest in docker-compose.yml)
- **Output**: OpenSearch (logs-homelab-* indices)
- **Input**: Docker container JSON logs

## Architecture

```
┌─────────────────────────────────────────────────────────────────────────────┐
│                              Docker Host                                     │
│                                                                              │
│  ┌──────────┐ ┌──────────┐ ┌──────────┐                                    │
│  │  nginx   │ │  grafana │ │  flask   │  ... other containers              │
│  └────┬─────┘ └────┬─────┘ └────┬─────┘                                    │
│       │            │            │                                           │
│       ▼            ▼            ▼                                           │
│  /var/lib/docker/containers/*/*.log (JSON format)                          │
│                      │                                                       │
│                      ▼                                                       │
│              ┌──────────────┐                                               │
│              │  Fluent Bit  │                                               │
│              │              │                                               │
│              │  • Parse     │                                               │
│              │  • Enrich    │                                               │
│              │  • Forward   │                                               │
│              └──────┬───────┘                                               │
│                     │                                                        │
│                     ▼                                                        │
│              ┌──────────────┐         ┌─────────────────────┐              │
│              │  OpenSearch  │────────►│ OpenSearch Dashboards│              │
│              └──────────────┘         └─────────────────────┘              │
│                                                                              │
└─────────────────────────────────────────────────────────────────────────────┘
```

## Directory Structure

```
fluent-bit/
├── fluent-bit.conf      # Main configuration
├── parsers.conf         # Log parsers (Docker JSON format)
├── docker_metadata.lua  # Lua script for container name extraction
└── extract_container.lua # Alternative container ID extraction
```

## Configuration

### Input (fluent-bit.conf)

```ini
[INPUT]
    Name              tail
    Path              /var/lib/docker/containers/*/*.log
    Parser            docker
    Tag               docker.<container_id>
    Tag_Regex         (?<container_id>[a-z0-9]{64})-json\.log$
    Refresh_Interval  10
    Mem_Buf_Limit     5MB
    Skip_Long_Lines   On
    DB                /var/log/flb_docker.db
    Read_from_Head    On
```

### Filters

1. **Lua Filter**: Extracts container name from Docker config
2. **Modify Filter**: Adds environment labels (homelab, 83rr-poweredge)

### Output

```ini
[OUTPUT]
    Name            opensearch
    Match_Regex     ^(docker|k8s|plex|seafile|f2b)\..*
    Host            192.168.1.179   # OpenSearch in k3s, NodePort (since 2026-12-07)
    Port            30162
    Logstash_Format On
    Logstash_Prefix logs-homelab
    Suppress_Type_Name On
```

## Log Fields

Each log entry includes:

| Field | Description | Example |
|-------|-------------|---------|
| `@timestamp` | Log timestamp | 2026-01-04T12:00:00Z |
| `log` | Original log message | "GET / HTTP/1.1" 200 |
| `stream` | stdout or stderr | stdout |
| `container_id` | Short container ID | abc123def456 |
| `container_name` | Container name | nginx |
| `environment` | Environment label | homelab |
| `infrastructure` | Infrastructure label | 83rr-poweredge |

Docker daemon events (`docker_events` input, `normalize_docker_event` in
`docker_metadata.lua`) also get `event_type` (die, start, oom…), `event_scope`
(container, image…), `compose_project` (the `com.docker.compose.project` label;
absent for `docker run` scratch containers), `compose_oneoff` (`True` for
`docker compose run` containers) and, on die events, `exit_code`.
The `container-died` alert relies on the last three
(`infrastructure/opensearch/config/alerting/README.md`).

## Management Commands

```bash
# View Fluent Bit logs
make logs s=fluent-bit
# or: docker compose logs -f fluent-bit

# Restart Fluent Bit
make restart s=fluent-bit

# Check Fluent Bit metrics
curl http://localhost:2020/api/v1/metrics

# Reset position database (re-read all logs)
docker compose stop fluent-bit
docker run --rm -v 83rr-poweredge_fluent_bit_data:/data alpine rm -f /data/flb_docker.db
docker compose -f docker-compose.yml -f docker-compose.prod.yml up -d fluent-bit
```

## Viewing Logs in OpenSearch

1. Access OpenSearch Dashboards: https://logs-local.ops.markcheli.com
2. Go to **Discover**
3. Select index pattern: `logs-homelab-*`
4. Filter by `container_name` to view specific service logs

### Useful Queries

```
# All nginx logs
container_name: nginx

# Error logs from any container
log: *error* OR log: *Error* OR log: *ERROR*

# Logs from last hour
@timestamp: [now-1h TO now]

# Flask API requests
container_name: flask-api AND log: *GET* OR log: *POST*
```

## Volume Mounts

| Host Path | Container Path | Purpose |
|-----------|---------------|---------|
| `/var/lib/docker/containers` | `/var/lib/docker/containers:ro` | Docker log files |
| `fluent_bit_data` volume | `/var/log` | Position database |
| `./fluent-bit.conf` | `/fluent-bit/etc/fluent-bit.conf` | Configuration |
| `./parsers.conf` | `/fluent-bit/etc/parsers.conf` | Parsers |
| `./docker_metadata.lua` | `/fluent-bit/etc/docker_metadata.lua` | Lua script |
| `/var/log/pg-auth` | `/pg-auth` | tallied-db auth failure lines for fail2ban (file output) |
| `/var/log` | `/host-log:ro` | `/var/log/fail2ban.log` (tail input, `container_name: fail2ban`) |
| `/var/log/containers`, `/var/log/pods` | same paths, `:ro` | k3s pod logs (symlinks in `containers/` point at absolute `/var/log/pods/...` paths) |

### k3s pod logs (2026-12-07)

Apps moved to k3s (MCheli/homelab-k8s) log through containerd, not Docker. A
tail input reads `/var/log/containers/*.log` (CRI format, built-in `cri`
multiline parser; kube-system left out) with tag
`k8s.<namespace>.<pod>.<container>`, and `add_k8s_fields` in
`docker_metadata.lua` sets:

- `container_name`: the k8s container name. Moved apps keep their Compose
  name as both namespace and container name (`flask-api`, `personal-website`),
  so the ingest pipeline, dashboards and monitors match exactly as before.
  Other pods get the namespace in front (`argocd-server`, `argocd-redis`).
- `k8s_namespace`, `k8s_pod`, `k8s_container`, `stream`, `source: k8s`.

Query: `source:k8s and k8s_namespace:flask-api`. Not covered for k8s pods:
the `container-died` monitor (it reads Docker events; a pod restart is not
one). Argo CD shows restarts, and the Kuma probes still go through nginx.

### tallied-db auth lines for fail2ban (2026-11-25)

A `rewrite_tag` filter copies every tallied-db record to tag
`pgauth.tallied-db` (keep on, so the original still goes to OpenSearch), a
grep keeps only the `FATAL:` auth failures (password failed, no pg_hba entry,
pg_hba rejects), and a `file` output writes just the log text to
`/var/log/pg-auth/tallied-db.log`, a path that survives a tallied-db recreate.
The OpenSearch output uses `Match_Regex ^(docker|k8s|plex|seafile|f2b)\..*` so the
copies don't get indexed twice. **A new input tag must be added to that
regex** or its records won't reach OpenSearch. Jail and thresholds:
`infrastructure/fail2ban/README.md`.

## Index Management

Logs are stored in daily indices:
- Pattern: `logs-homelab-YYYY.MM.DD`
- Example: `logs-homelab-2026.01.04`

### Check Index Status

```bash
# OpenSearch runs in k3s since 2026-12-07; its NodePort answers the server.
# List all log indices
curl -s "http://192.168.1.179:30162/_cat/indices/logs-homelab-*?v&s=index"

# Count documents
curl -s "http://192.168.1.179:30162/logs-homelab-*/_count"
```

## Troubleshooting

### Logs Not Appearing in OpenSearch

```bash
# Check Fluent Bit is running
docker ps | grep fluent-bit

# Check Fluent Bit logs for errors
docker compose logs fluent-bit | grep -i error

# Verify OpenSearch is healthy
curl -s http://192.168.1.179:30162/_cluster/health

# Fluent Bit ships to the NodePort (fluent-bit.conf: Host 192.168.1.179, Port 30162);
# the image is distroless, so test the path from another container instead:
docker exec nginx curl -s -o /dev/null -w "%{http_code}\n" http://192.168.1.179:30162/

# "Too many open files" (tail_fs_inotify.c errno=24) at start means the host ran
# out of inotify instances: see infrastructure/sysctl/README.md.
```

### Missing Container Names

The Lua script reads container names from Docker config files. Ensure:
- `/var/lib/docker/containers` is mounted read-only
- Containers have been running long enough for config files to exist

### High Memory Usage

Adjust `Mem_Buf_Limit` in fluent-bit.conf if Fluent Bit uses too much memory:
```ini
Mem_Buf_Limit     10MB  # Increase buffer limit
```

### Duplicate Logs After Restart

The position database (`/var/log/flb_docker.db`) tracks read positions. If logs are duplicated:
1. Check if the database was deleted
2. Verify `Read_from_Head` is only enabled for initial ingestion

## Performance Tuning

| Setting | Default | Description |
|---------|---------|-------------|
| `Flush` | 5 | Seconds between output flushes |
| `Refresh_Interval` | 10 | Seconds between file checks |
| `Mem_Buf_Limit` | 5MB | Maximum memory buffer per input |
| `Buffer_Size` | 5MB | Output buffer size |

---

Part of the 83RR PowerEdge homelab infrastructure.
