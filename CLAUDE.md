# Claude Code Infrastructure Management Guide

This document provides Claude Code with comprehensive instructions for managing the 83RR PowerEdge homelab infrastructure.

> `.claude/project-context.md` and `.claude/requirements.md` are **out of date** (they predate the k3s move and still list removed services such as Marimo). This file is authoritative; ignore those two until they are rewritten.

## 🎯 Current Architecture (k3s, as of December 2026)

**Deployment Method**: k3s with Argo CD for everything (GitOps repo MCheli/homelab-k8s, private) since phase 8 of the move (2026-12-07). Nothing runs in Docker Compose; its definitions and volumes are rollback copies (profile `legacy-k8s-moved`) until the final pruning.
**Reverse Proxy**: NGINX in k3s (homelab-k8s `apps/edge`: the same nginx and vhosts as the old container, hostPorts 80/443, config as ConfigMaps, certificates as TLS Secrets)
**SSL Certificates**: Cloudflare Origin Certificate for public sites (valid to 2040); Let's Encrypt for `*.ops` and the status page (auto-renewed)
**DNS Provider**: Cloudflare
**Container Runtime**: Docker + k3s v1.37 (own containerd) on Ubuntu 24.04 LTS (Dell PowerEdge R630, 192.168.1.179; clock in UTC)

### Core Principles
- **Docker Compose** for every service that hasn't moved: `docker compose -f docker-compose.yml -f docker-compose.prod.yml` (or the Makefile)
- **k3s + Argo CD** for moved apps: manifests in MCheli/homelab-k8s, `main` is what runs; never `kubectl apply/edit` an Argo-managed object by hand (selfHeal reverts it)
- **Long-lived Certificates**: Cloudflare Origin Certificate valid until 2040 for everything behind Cloudflare
- **Minimal Complexity**: move one app at a time, keep the Compose service for rollback

### Hybrid state: what runs where (k3s move, since 2026-12-07)
| App | Where | NodePort | Rollback |
|---|---|---|---|
| personal-website | k3s `personal-website` | 30100 | Compose profile `legacy-k8s-moved` |
| flask-api | k3s `flask-api` | 30101 | same |
| tasks-demo + DB | k3s `tasks-demo` (CloudNativePG `tasks-demo-db`) | 30102 | same (data as of cutover) |
| cookbook-demo + DB | k3s `cookbook-demo` (CloudNativePG `cookbook-demo-db`) | 30103 | same |
| tallied-demo + DB | k3s `tallied-demo` (CloudNativePG `tallied-demo-db`) | 30104 | same |
| ntfy | k3s `ntfy` (user.db/cache.db on PVC `ntfy-data`) | 30105 | same (data as of cutover); repoint the publishers back to `http://ntfy` |
| house-transcriber | k3s `house-transcriber` (no ports; hostPath to the RAW vault) | - | scale the k8s Deployment to 0 in git first, then the profile (never both) |
| Dependency-Track + DB | k3s `deptrack` (`deptrack-apiserver`, `deptrack-frontend`, CloudNativePG `deptrack-db`, PVC `deptrack-data`) | 30106 UI, 30107 API | same (data as of cutover) |
| basic-memory (notes MCP) | k3s `basic-memory` (hostPath: `/data/ai-context/notes` rw + `state/basic-memory`, the index; NetworkPolicy: no LAN, only Docker/node/knowledge/homelab-mcp) | 30140 | `make k8s-rollback a=basic-memory` (pod to 0, then the ai-context Compose service); point memory.ops, the recent-ai-changes cron line and knowledge/homelab-mcp back at `http://basic-memory:8000` |
| Obsidian Sync clients | k3s `obsidian-sync-notes`, `obsidian-sync-raw` (hostPath vaults + login state; locally built image imported into containerd) | - | `make k8s-rollback a=obsidian-sync-notes` (and `-raw`) |
| knowledge | k3s `knowledge` (PVC `knowledge-data`; vaults read-only) | 30141 | `make k8s-rollback a=knowledge` (data as of cutover) |
| homelab-mcp (claude.ai connector) | k3s `homelab-mcp` (PVC `homelab-mcp-data`, the OAuth store; locally built image) | 30142 | `scripts/k8s-rollback-homelab-mcp.sh` (one command: pod to 0, OAuth store copied back, container, nginx) |
| Prometheus | k3s `prometheus` (PVC `prometheus-data`, the 30-day TSDB; scrape config in homelab-k8s `apps/prometheus/prometheus.yml`) | 30160 | `make k8s-rollback a=prometheus` (pod to 0, Compose service; TSDB as of cutover); point nginx prometheus.ops, the Grafana datasource, daily-report and the Kuma monitor back at `http://prometheus:9090` |
| node-exporter | k3s `node-exporter` (DaemonSet: hostPID, `/` read-only, `logs/textfile`) | - (ClusterIP) | `make k8s-rollback a=node-exporter` |
| Grafana | k3s `grafana` (PVC `grafana-data`, grafana.db; **provisioning now lives in homelab-k8s `apps/grafana/`**, this repo's copy is the rollback's) | 30161 | `make k8s-rollback a=grafana`; nginx dashboard.ops back to `http://grafana:3000` |
| OpenSearch | k3s `opensearch` (PVC `opensearch-data`; same cluster UUID, monitors, channel, template, pipeline, ISM) | 30162 | `make k8s-rollback a=opensearch` (data as of cutover); `fluent-bit.conf` and nginx back to `opensearch:9200` |
| OpenSearch Dashboards | k3s `opensearch-dashboards` (stateless; saved objects live in OpenSearch) | 30163 | `make k8s-rollback a=opensearch-dashboards` |
| daily-report | k3s `daily-report` (printing still paused: `REPORT_TIMES` empty in its deployment.yaml) | 30165 | `make k8s-rollback a=daily-report`; nginx report.ops back to `http://daily-report:8080` |
| Uptime Kuma | k3s `uptime-kuma` (PVC `uptime-kuma-data`, kuma.db; replicas hand-scaled like the other SQLite apps; ARK is a push monitor through nginx) | 30164 | `make k8s-rollback a=uptime-kuma` (= `scripts/k8s-move-uptime-kuma.sh rollback`, pod to 0 first; data as of cutover); nginx `$kuma_backend` back to `http://uptime-kuma:3001`; re-run `setup_uptime_kuma.py` |
| tasks + DB (also the Tasks MCP connector `/mcp`) | k3s `tasks` (CloudNativePG `tasks-db`) | 30120 | `make k8s-rollback a=tasks` (starts `tasks-db` too; data as of cutover); both `$tasks_backend` lines back to `http://tasks:8000` |
| cookbook + DB | k3s `cookbook` (CloudNativePG `cookbook-db`) | 30121 | `make k8s-rollback a=cookbook`; `$cookbook_backend` back to `http://cookbook:8000` |
| energy-monitor + DB | k3s `energy-monitor` (CloudNativePG `energy-monitor-db`, PVC `energy-monitor-data`; no auth, so its NodePort answers LAN/Docker/pod sources only; egress to the LAN for the ESPHome meter) | 30122 | `make k8s-rollback a=energy-monitor`; `$energy_monitor_backend` back to `http://energy-monitor:8000` and the Kuma monitor |
| OpenClaw | k3s `openclaw` (hostPath: `infrastructure/openclaw/openclaw-home` + `gogcli` in the server checkout, in place; NetworkPolicy + nodeport-guard: only nginx in, internet out) | 30200 | `make k8s-rollback a=openclaw` (pod to 0, standalone Compose service, nginx back to `openclaw:18789`) |
| Minecraft | k3s `minecraft` (PVC `minecraft-data`; **hostPort 25565**, no nginx) | - | `make k8s-rollback a=minecraft` (world as of cutover) |
| ARK (asa) | k3s `asa` (PVC `asa-data` = the four `asa_*` volumes as sub-folders; **hostPort 7777/udp**; RCON only via `kubectl -n asa exec deploy/asa -- asa-ctrl rcon --exec ...`) | - | `make k8s-rollback a=asa` (world as of cutover) |
| Plex | k3s `plex` (**hostNetwork**: 32400/32469/1900 on the host as before; PVC `plex-config`; `/storage/media` read-only in place; no GPU) | - | `make k8s-rollback a=plex` (pod to 0, Compose service, nginx back to `plex:32400`) |
| Seafile + MariaDB + Redis + notification | k3s `seafile` since the night of 2026-12-07 (Deployments `seafile`, `seafile-db`, `seafile-redis`, `seafile-notification`; `/storage/seafile` in place as a hostPath; MariaDB on PVC `seafile-db-data`, moved by dump/restore) | 30201 web, 30202 notification | `make k8s-rollback a=seafile` (all four pods to 0, Compose services, nginx back; DB as of cutover) |
| Tallied + scheduler + public Postgres | k3s `tallied` since 2026-12-07 (CloudNativePG `tallied-db`; the host's **5432** is Service `tallied-db-public`'s externalIP, eTP Local so clients keep their address; fail2ban bans in mangle PREROUTING before the DNAT; Fluent Bit rebuilds the Compose log line as `container_name tallied-db`) | 30242 (Docker nginx rollback), 30243 (LAN 5432 door) | `make k8s-rollback a=tallied` (= `scripts/k8s-move-p8.sh tallied-rollback`: pods to 0, 5432 back, Compose services, nginx; DB as of cutover) |
| edge nginx (every vhost) | k3s `edge` since 2026-12-07 (Deployment `nginx`: hostPorts 80/443, reloader + NGINX exporter sidecars; vhosts in homelab-k8s `apps/edge/conf.d/production.conf`) | hostPorts 80/443 | `make k8s-rollback a=edge` (= `docker start nginx`: Docker's DNAT wins over the hostPorts at once; the Compose nginx uses this repo's `production.conf` and the NodePorts) |
| Fluent Bit | k3s `fluent-bit` DaemonSet since 2026-12-07 (same inputs and `container_name` values; no Docker event stream; runs on the node labelled `homelab.markcheli.com/fluent-bit=k3s`) | - | `make k8s-rollback a=fluent-bit` |
| cAdvisor, NGINX exporter, Watchtower | **retired** 2026-12-07: Prometheus scrapes the kubelet's cAdvisor and the edge's exporter sidecar; Argo CD Image Updater replaced Watchtower | - | cAdvisor/exporter: profile `legacy-k8s-moved` + revert homelab-k8s `apps/prometheus/prometheus.yml` |
| everything else | nothing is left in Docker | - | - |

**Reaching ntfy**: Docker containers and host scripts publish to `http://192.168.1.179:30105` (the NodePort, no internet hop); pods use `http://ntfy.ntfy.svc.cluster.local`; phones and anything off the LAN use `https://ntfy.markcheli.com`. Never `http://ntfy` (that Docker name is gone). User/ACL admin: `kubectl -n ntfy exec deploy/ntfy -- ntfy user|access|token ...`.

**Reaching basic-memory**: the Mac mini through `https://memory.ops.markcheli.com/mcp` (nginx, 192.168.1.161 only); host scripts `http://192.168.1.179:30140/mcp`; pods `http://basic-memory.basic-memory.svc.cluster.local:8000/mcp`. Never `http://basic-memory:8000` (Docker name gone). The AI Context pods are single writers: their Argo CD Applications ignore `replicas`, so `kubectl scale` sticks; never run a pod and its Compose service at once. Locally built images (homelab-mcp, obsidian-headless): build here, `k3s ctr images import`, bump the tag in homelab-k8s (its `docs/runbook.md` "Locally built images").

**Reaching the observability stack** (k3s since 2026-12-07): host scripts and Docker containers use the NodePorts, Prometheus `http://192.168.1.179:30160`, Grafana `:30161`, OpenSearch `:30162` (Fluent Bit, every heartbeat/telemetry script, `logq.sh`, `apply-monitors.py`; never `docker exec opensearch curl` any more), Dashboards `:30163`; pods use `<name>.<name>.svc.cluster.local`. These NodePorts answer the host, Docker and pods only, never a LAN device directly (the `*.ops` vhosts add basic auth). Humans keep using the `*.ops` URLs. Docker containers can't reach basic-memory's NodePort or pod/service addresses at all: the host firewall guard `infrastructure/nodeport-guard/` (task #291) admits only nginx.

- **kubectl**: only on the server as `mcheli` (`KUBECONFIG=~/.kube/config` exported in `~/.zshenv`/`~/.bashrc`; cron and the Makefile pass `--kubeconfig`). From the Mac mini: `ssh 83rr-poweredge 'kubectl ...'`.
- **Makefile**: `make k8s-status`, `k8s-logs a=APP`, `k8s-restart a=APP`, `k8s-psql a=APP`, `k8s-dump a=APP`, `k8s-rollback a=APP`. `make deploy/pull/restart s=APP` refuse moved apps (naming a profiled Compose service would start the old container).
- **Deploy**: new images arrive by themselves (Argo CD Image Updater, digest behind `:latest`, rolling update with no downtime); config changes are PRs to MCheli/homelab-k8s; Secrets are created on the server from `.env` (homelab-k8s `docs/app-pattern.md`). Argo CD UI: https://192.168.1.179:30443 (LAN).
- **Pattern for moving an app**: homelab-k8s `docs/app-pattern.md` (stateless) and `docs/postgres.md` (database: CNPG cluster, NetworkPolicies, nightly dump, the restore test every database must pass, restore-test log). NodePorts: `docs/ports.md` there (30000-32000 only; Plex owns 32400).
- **Rollback**: `make k8s-rollback a=APP`, then set the app's nginx backend back to the Compose upstream named in the comment above it, `nginx -t`, reload. Since phase 8 a single-app rollback also means bringing the Docker nginx back first (`make k8s-rollback a=edge`), since only it can reach Compose containers by name. Phase 7 apps (openclaw, minecraft, asa, plex, seafile) roll back in one step through `scripts/k8s-move-p7.sh rollback APP` (nginx included).
- **Planned stops never page**: before stopping anything Kuma watches, open a Kuma maintenance window (`venv/bin/python scripts/kuma-maintenance.py start "<why>" "<monitor>"`, end it afterwards: no Down and no Up push), and add any Compose container you stop to `container-died`'s must_not list (apply it live with `apply-monitors.py`). Host ports: hostNetwork/hostPort pods meet ufw (INPUT policy DROP) where Docker's publishing bypassed it, and their sockets show up in `emit_security_telemetry.sh`'s port check.
- **Game servers and Plex**: Minecraft and ARK take their game ports as hostPorts (an iptables DNAT, no host socket: `sudo iptables -t nat -S | grep -- '--dport 7777'`); Plex runs on hostNetwork, and ufw admits 172.16.0.0/12 to 32400 (nginx) and the LAN to 32400/32469/1900. The UPS pre-shutdown saves both worlds through `k3s kubectl exec`; `scripts/kuma-push-ark.sh` reports the asa pod's readiness (= 7777/udp bound).
- **Edge nginx**: vhost changes are PRs to homelab-k8s `apps/edge/conf.d/production.conf` (no restart: the `reloader` sidecar runs `nginx -t` and reloads within ~15 s, and refuses a config that fails the test, logging `RELOAD REFUSED`); `make nginx-test` / `make nginx-reload` run in the pod. This repo's `infrastructure/nginx/conf.d/production.conf` is the Docker rollback's copy; keep both in step or regenerate the edge's with `scripts/k8s-edge-conf.py`. Let's Encrypt renewal (`renew-letsencrypt-certs.sh`) refreshes the edge's TLS Secrets. The node's own requests reach `*.ops` as 192.168.1.179 (allowed); pods' requests arrive as 10.42.0.1 (refused), as before.
- **Observability**: Prometheus, Grafana and OpenSearch themselves run in k3s (see the table). Fluent Bit (a DaemonSet) ships pod logs with the Compose `container_name`; Prometheus scrapes kube-state-metrics, node-exporter (both in-cluster), the kubelet's cAdvisor (job `cadvisor`, `name` relabelled like before) and the edge's NGINX exporter sidecar; Grafana rules `hl-pod-restarting` / `hl-pod-not-ready` push to ntfy; `scripts/sbom-scan.sh` also scans k3s images; `scripts/test_infrastructure.py` checks Deployments, DaemonSets, CNPG clusters and Argo CD apps. Grafana alert rules, dashboards and contact points are edited in homelab-k8s `apps/grafana/`.
- **Backups**: each CNPG database is dumped nightly (01:30 UTC) to `/data/k3s-pg-dumps/<app>/`; `scripts/backup.sh` mirrors that to the NAS and fails if a dump is 26 h old. App files on PVCs (ntfy `ntfy-data`, Dependency-Track `deptrack-data`, knowledge `knowledge-data`, homelab-mcp `homelab-mcp-data`, Prometheus `prometheus-data`, Grafana `grafana-data`, Minecraft `minecraft-data`, ARK `asa-data` (without the Proton prefix), Plex `plex-config`, energy-monitor `energy-monitor-data`, Uptime Kuma `uptime-kuma-data`) are mirrored by `backup_k3s_volumes` to `latest/k3s-volumes/<ns>_<pvc>/` (list `K3S_VOLUMES` in backup.sh; add every new PVC that holds state; OpenSearch's logs are not backed up, as before the move).
- **Host limits**: `fs.inotify.max_user_instances=1024` (`infrastructure/sysctl/`): with k3s next to Docker the default 128 ran out and Fluent Bit could not start its inputs.
- **Temporary**: agents have passwordless sudo on the server (`/etc/sudoers.d/91-claude-k8s-move`) until the move is finished.

---

## 🐍 Python Environment Setup

**IMPORTANT**: Always use the local virtual environment for Python development.

### Setup Commands
```bash
# Create virtual environment (if not exists)
python3 -m venv venv

# Activate virtual environment (always do this first)
source venv/bin/activate

# Install/update dependencies
pip install -r requirements.txt
```

### Running Python Scripts
Always activate the virtual environment before running any Python scripts:
```bash
source venv/bin/activate && python script_name.py
```

**All script examples in this document assume the virtual environment is activated.**

---

## 📋 Standard Operating Procedures

**On the server, always pass both production files**: `docker compose -f docker-compose.yml -f docker-compose.prod.yml ...`. A bare `docker compose` also loads `docker-compose.override.yml` (local development settings). The Makefile targets (`make deploy`, `make restart`, `make pull`, ...) already do this; only `make up-dev` uses the override file. (Tasks and Cookbook run in k3s since 2026-12-07: `scripts/tasks-deploy.sh` / `scripts/cookbook-deploy.sh`, or `make deploy-tasks` / `deploy-cookbook`, back up the CNPG database and roll the newest image through Argo CD Image Updater.) The examples below write the long form as `$DC`:

```bash
DC="docker compose -f docker-compose.yml -f docker-compose.prod.yml"
```

### Deploy All Services
```bash
# Navigate to project directory
cd ~/83rr-poweredge

# Deploy all services (production configuration)
$DC up -d                       # or: make up

# Deploy specific service
$DC up -d <service_name>

# Check deployment status
docker ps
```

Services that moved to k3s sit in the profile `legacy-k8s-moved`, which is never turned on except for a rollback (homelab-mcp, once profile `mcp`, is one of them since 2026-12-07; the server's `COMPOSE_PROFILES=mcp` no longer starts anything). basic-memory and the Obsidian sync clients (rollback definitions, also `legacy-k8s-moved`) and OpenClaw have their own standalone compose files (`infrastructure/ai-context/`, `infrastructure/openclaw/`).

### Update Existing Service
```bash
# Pull latest changes
git pull --ff-only

# Pull a new image (GHCR apps) or rebuild (locally built: nginx, homelab-mcp)
$DC pull <service_name>
$DC build <service_name>

# Recreate the service with the new image/configuration
$DC up -d --no-deps <service_name>      # or: make deploy s=<service_name>

# Verify service is healthy
docker ps | grep <service_name>
```

### View Logs
```bash
# View logs for specific service
docker compose logs -f <service_name>

# View logs for all services
docker compose logs -f

# View last 100 lines
docker compose logs --tail 100 <service_name>

# Search logs for errors
docker compose logs <service_name> | grep -i error

# Search OpenSearch (all services, last N hours)
scripts/logq.sh errors 6
```

Read-only commands (`logs`, `exec`, `ps`) act on the running containers and work with or without the extra `-f` flags.

### Stop/Restart Services
```bash
# Stop specific service
$DC stop <service_name>

# Restart specific service
$DC restart <service_name>      # or: make restart s=<service_name>

# Stop all services
$DC down

# Stop all services and remove volumes (⚠️  DANGER: deletes data)
$DC down -v
```

### Merging changes
Pull requests are merged with the approved helper on the Mac mini, `~/.local/bin/gh-safe-merge MCheli/83rr-poweredge <PR> --squash` (it refuses a PR with failing checks, and one with pending checks unless `--auto` is given, so merge once CodeQL has passed; a raw `gh pr merge` is refused there). Then `git pull --ff-only` in the server checkout (`~/83rr-poweredge`) and check that `git status` is clean.

---

## 🏗️ Infrastructure Architecture

### Active Services
The main stack is `docker-compose.yml` + `docker-compose.prod.yml`; entries 27 and 31 have standalone compose files. Entries marked **in k3s** run in the cluster instead (see "Hybrid state" above); their Compose definitions stay for rollback only. Images marked digest-pinned are not watchtower-managed and are bumped deliberately; the `ghcr.io/mcheli/*` app images carry the Watchtower label and update themselves.

1. **nginx** - Reverse proxy and SSL termination. **In k3s since 2026-12-07** (homelab-k8s `apps/edge`, Deployment `nginx`, hostPorts 80/443; image `nginx-edge` built from `infrastructure/nginx/Dockerfile.edge` and imported into containerd; `nginx.conf`, `00-tls.conf` and the vhosts as ConfigMaps, reloaded in place by the `reloader` sidecar; the three certificates as TLS Secrets, the htpasswd as a Secret; NGINX exporter sidecar). Moved after a request-by-request parity test (`scripts/k8s-edge-parity.sh`); switched with `scripts/k8s-move-p8.sh edge-switch` (~10 s). The Compose service (built from `infrastructure/nginx`, bind-mounted `conf.d/` and `certs/`) is the stopped rollback: `docker start nginx`.
2. **personal-website** - Nuxt.js personal portfolio (image from ghcr.io/mcheli/personal-website). **Runs in k3s since 2026-12-07** (private repo MCheli/homelab-k8s, `apps/personal-website`, NodePort 30100; Argo CD Image Updater deploys new images, not Watchtower). nginx proxies to `192.168.1.179:30100`; the Compose service is kept under profile `legacy-k8s-moved` for rollback only.
3. **cookbook** / **cookbook-db** - Cookbook app (FastAPI + Vue, image from ghcr.io/mcheli/cookbook, port 8000): public recipes, Google sign-in for anyone, weekly lists, Whole Foods cart, AI on each user's own Anthropic key (no server AI key). **cookbook-demo** / **cookbook-demo-db**: the read-only public demo (Claudius Banks seed), **in k3s since 2026-12-07** (homelab-k8s `apps/cookbook-demo`, CloudNativePG `cookbook-demo-db`, NodePort 30103, NetworkPolicy: app reaches only its DB and the internet; cron `kubectl rollout restart`s it nightly to reseed); its Compose services are stopped under profile `legacy-k8s-moved` (volume kept). Deploy with checks: `scripts/cookbook-deploy.sh` (production cookbook only)
4. **flask-api** - Python Flask REST API (image from ghcr.io/mcheli/flask-api). **Runs in k3s since 2026-12-07** (MCheli/homelab-k8s `apps/flask-api`, NodePort 30101, Image Updater; secrets in the k8s Secret `flask-api-env` made from `.env`; ntfy via its public URL). nginx proxies flask.markcheli.com and www…/api/ to `192.168.1.179:30101`; Compose service under profile `legacy-k8s-moved` for rollback only.
5. **minecraft** - Minecraft Java Edition server (Paper, `itzg/minecraft-server`, digest-pinned), port 25565 straight to the host (not proxied). **In k3s since 2026-12-07** (homelab-k8s `apps/minecraft`, hostPort 25565, world on PVC `minecraft-data`; `kubectl -n minecraft exec deploy/minecraft -- rcon-cli <cmd>`). The Compose service and its `minecraft_data_local` volume are the rollback copy.
6. **asa** - ARK: Survival Ascended dedicated server (`mschnitzer/asa-linux-server`, Wine/Proton, digest-pinned). Game port 7777/udp forwarded from the internet. **In k3s since 2026-12-07** (homelab-k8s `apps/asa`, hostPort 7777/udp, PVC `asa-data`; RCON 11520 only inside the pod: `kubectl -n asa exec deploy/asa -- asa-ctrl rcon --exec ListPlayers`). The admin and join passwords come from `.env` (k8s Secret `asa-env`) and are rendered into `GameUserSettings.ini` at start (the template in `infrastructure/asa/config/` has placeholders only; the pod reads it from the server checkout). ARK ignores SIGTERM, so the UPS shutdown saves the world over RCON first (`infrastructure/nut/pre-shutdown.sh`). Kuma's "ARK Server" is a push monitor fed by `scripts/kuma-push-ark.sh`.
7. **plex** - Plex Media Server for streaming movies/TV/music. **In k3s since 2026-12-07** (homelab-k8s `apps/plex`, hostNetwork so 32400/32469/1900 stay on the host, config on PVC `plex-config`, `/storage/media` read-only; nginx proxies videos.markcheli.com to `192.168.1.179:32400`, still from its Docker address, which is outside Plex's `allowedNetworks`). Digest-pinned; must stay >= 1.43.3.10861 (exploited 2026-10-18).
8. **seafile** - Self-hosted file sync and share (Dropbox alternative). 13.0 Docker layout (env-driven config) with `seafile-db` (MariaDB 10.11), `seafile-redis` (cache; `seafile-memcached` removed 2026-11-25) and `seafile-notification` (desktop sync push, edge-routed at `/notification`); digest-pinned, not watchtower-managed. **In k3s since the night of 2026-12-07** (homelab-k8s `apps/seafile`: same service names, `/storage/seafile` in place, MariaDB on PVC `seafile-db-data`, NodePorts 30201/30202 behind nginx; DB shell: `kubectl -n seafile exec -it deploy/seafile-db -- sh -c 'mariadb -uroot -p"$MARIADB_ROOT_PASSWORD"'`). Upgrades: `docs/seafile-upgrade-2026-11.md` (dump first; the digests now live in homelab-k8s `apps/seafile/kustomization.yaml`)
9. **opensearch** - Log aggregation and search (daily `logs-homelab-*` indices, 90-day retention, log-based alert monitors). **In k3s since 2026-12-07** (homelab-k8s `apps/opensearch`, NodePort 30162, data on PVC `opensearch-data`; moved with an identical copy of the data directory, Compose service under `legacy-k8s-moved`). Everything on the host reaches it at `http://192.168.1.179:30162`.
10. **opensearch-dashboards** - OpenSearch visualization (4 saved log dashboards). **In k3s since 2026-12-07** (`apps/opensearch-dashboards`, NodePort 30163, stateless).
11. **grafana** - Metrics dashboards (7 provisioned dashboards) and the Prometheus alert rules that push to ntfy, incl. `hl-pod-restarting` / `hl-pod-not-ready` for k3s pods. **In k3s since 2026-12-07** (`apps/grafana`, NodePort 30161, grafana.db on PVC `grafana-data`). Its provisioning (dashboards, rules, contact points, policy) is in homelab-k8s `apps/grafana/` now; `infrastructure/monitoring/grafana/provisioning/` here is the Compose rollback's copy.
12. **prometheus** - Metrics collection and storage (30-day retention). **In k3s since 2026-12-07** (`apps/prometheus`, NodePort 30160, TSDB on PVC `prometheus-data`, scrape config `apps/prometheus/prometheus.yml`: in-cluster kube-state-metrics, node-exporter and the edge's NGINX exporter, the kubelet's cAdvisor on 10250; job/instance labels kept from Compose). A merged config change rolls the pod; `make prometheus-reload` forces a reload.
13. **cadvisor** - **Retired 2026-12-07**: container metrics come from the kubelet's built-in cAdvisor (Prometheus job `cadvisor`, ServiceAccount token, `name` relabelled as before; homelab-k8s `apps/prometheus`). Its cadvisor.ops UI and Kuma monitor went with it; the Compose service is a stopped rollback copy.
14. **fluent-bit** - Log shipper: k3s pod logs (`/var/log/containers`, kube-system excluded; `container_name` = k8s container name, plus `k8s_namespace`/`k8s_pod`, `source: k8s`; the CNPG tallied-db log rebuilt as the Compose line), any Docker container's logs, and the Plex, Seafile and fail2ban log files → OpenSearch. **A k3s DaemonSet since 2026-12-07** (homelab-k8s `apps/fluent-bit`, config there; tail positions in `/data/k3s/fluent-bit`; no Docker event stream, so `container-died` has nothing to watch any more and pod crashes alert through `hl-pod-restarting`/`hl-pod-not-ready`). The config here (`infrastructure/fluent-bit/`) is the rollback's.
15. **node-exporter** - Host system metrics (CPU, memory, disk) plus textfile metrics written by cron scripts (`logs/textfile/`). **In k3s since 2026-12-07** (`apps/node-exporter`, a DaemonSet with the same host view; ClusterIP only).
16. **nginx-exporter** - NGINX metrics for Prometheus. **Retired 2026-12-07** as a container: a sidecar of the k3s edge nginx (Service `nginx-metrics.edge:9113`, job `nginx-exporter`, same instance label).
17. **tallied** / **tallied-scheduler** - Personal finance dashboard (image from ghcr.io/mcheli/tallied); the scheduler is the same image running background jobs. **In k3s since 2026-12-07** (homelab-k8s `apps/tallied`, Image Updater; Secret `tallied-env` from `.env`; NodePort 30242 only for the Docker nginx rollback).
18. **tallied-db** - PostgreSQL database for Tallied. Port 5432 is public on purpose (per-household `tld_*` roles, hostssl + scram; `tallied`/`tallied_app`/`postgres` and the Database page's per-tenant query logins `tallied_sql_runner_*` only from pods, never from the masqueraded 10.42.0.1). **In k3s since 2026-12-07** (CloudNativePG `tallied-db`, moved after a restore test with identical row counts; the host's 5432 is Service `tallied-db-public`'s externalIP with eTP Local, so clients keep their address; nightly dump + roles in `/data/k3s-pg-dumps/tallied/`). Host fail2ban jail `postgresql-tallied` bans guessing on 5432 (and the LAN NodePort 30243) in mangle PREROUTING, before kube-proxy's DNAT (log fed by Fluent Bit, which rebuilds the Compose log line from CNPG's JSON, to `/var/log/pg-auth/`); lockout proven from a TEST-NET address on 2026-12-07; bans and `tld_` logins alert via ntfy. Docs: `infrastructure/fail2ban/README.md`, homelab-k8s `docs/runbook.md` "Tallied: public 5432"
19. **tallied-demo** / **tallied-demo-db** - Tallied public demo at money-demo.markcheli.com: read-only, made-up Claudius Banks data. **In k3s since 2026-12-07** (homelab-k8s `apps/tallied-demo`, CloudNativePG `tallied-demo-db`, NodePort 30104; the app connects as `tallied_app`, which with the `tallied_sql_runner_*` roles came over in the restore; NetworkPolicy: app reaches only its DB and the internet; no scheduler; cron `kubectl rollout restart`s it nightly to reseed). Compose services stopped under profile `legacy-k8s-moved` (volume kept).
20. **tasks** / **tasks-db** - Cycle-based todo app (image from ghcr.io/mcheli/tasks), Google SSO auth. The app also serves the **Tasks MCP connector** for claude.ai at https://tasks.markcheli.com/mcp (OAuth; sign-in limited to the same allowlist as homelab-mcp, `HOMELAB_MCP_ALLOWED_EMAILS`; never on the demo). **In k3s since 2026-12-07** (homelab-k8s `apps/tasks`, NodePort 30120, CloudNativePG `tasks-db`; Compose services under `legacy-k8s-moved`, volume kept). Deploy with checks: `scripts/tasks-deploy.sh`
21. **tasks-demo** / **tasks-demo-db** - Tasks public demo at tasks-demo.markcheli.com, **in k3s since 2026-12-07** like the Tallied demo (homelab-k8s `apps/tasks-demo`, CloudNativePG `tasks-demo-db`, NodePort 30102, nightly `kubectl rollout restart` reseed); Compose services stopped under profile `legacy-k8s-moved` (volume kept).
22. **daily-report** - Thermal-printer daily report generator (image from ghcr.io/mcheli/daily-report) for the LAN printer at 192.168.1.147:9100. Scheduled printing is **paused** since 2026-11-23 (printer unplugged): `REPORT_TIMES` is empty. **In k3s since 2026-12-07** (homelab-k8s `apps/daily-report`, NodePort 30165, Image Updater; Prometheus in-cluster, Secret `daily-report-env`); to resume printing set `REPORT_TIMES` to `05:00` (US Eastern) in its `deployment.yaml` there (PR). The preview page and `/trigger` (report.ops) still work.
23. **energy-monitor** / **energy-monitor-db** - Panel tool that maps breaker circuits to energy-monitor CT channels (image `ghcr.io/mcheli/panel-tool`, from MCheli/energy-monitor). LAN-only at energy.ops.markcheli.com; it has no login of its own, so it must stay behind the `*.ops` allowlist. **In k3s since 2026-12-07** (homelab-k8s `apps/energy-monitor`, NodePort 30122 limited by NetworkPolicy to LAN/Docker/pod sources, CloudNativePG `energy-monitor-db`, PVC `energy-monitor-data`). It stores no readings: the live state comes from the ESPHome meter (192.168.1.224) on each request.
24. **uptime-kuma** - Uptime monitor and the public status page https://status.markcheli.com (digest-pinned slim image). Probes the public, LAN and game endpoints and alerts through ntfy; monitors, notification and status page are set up by `scripts/setup_uptime_kuma.py`. **In k3s since 2026-12-07** (homelab-k8s `apps/uptime-kuma`, NodePort 30164, PVC `uptime-kuma-data`; moved with `scripts/k8s-move-uptime-kuma.sh`, task #288): its monitors probe moved services at their NodePorts, and "ARK Server" is a push monitor fed every minute by `scripts/kuma-push-ark.sh` (cron, through nginx; token `KUMA_ARK_PUSH_TOKEN`). Its ntfy notification posts to `http://192.168.1.179:30105`.
25. **ntfy** - Push notifications for homelab alerts (ntfy.markcheli.com, deny-all auth, topic `homelab`). **In k3s since 2026-12-07** (homelab-k8s `apps/ntfy`, NodePort 30105, server.yml as a ConfigMap there, user.db/cache.db on PVC `ntfy-data`; Compose service under `legacy-k8s-moved`). OpenSearch alerting, Uptime Kuma, Grafana, Watchtower, the cron wrapper, NUT, homelab-mcp's `alerts_recent` and Dependency-Track all publish to (or read from) it (replaced email alerting 2026-10-31); the URL each one uses is in the "Reaching ntfy" note above. Routes: `docs/OBSERVABILITY.md#alerting`; ntfy setup: `infrastructure/opensearch/config/alerting/README.md`
26. **watchtower** - **Retired 2026-12-07** (container removed, Compose service and its `watchtower-update-failure` monitor retired): every `ghcr.io/mcheli/*` app runs in k3s, where Argo CD Image Updater follows the digest behind `:latest` (one ImageUpdater per app in homelab-k8s `argocd/applications/`; status `kubectl -n argocd get imageupdaters`). Third-party images are digest-pinned and bumped deliberately.
27. **openclaw** - Self-hosted agent/automation runtime (image `ghcr.io/openclaw/openclaw`, pinned by digest in `infrastructure/openclaw/docker-compose.yml`), on `openclaw-net` (egress) plus the internal `openclaw_nginx-openclaw` network; runtime data (secrets, credentials, workspace, agent state) under `infrastructure/openclaw/` (gitignored). **In k3s since 2026-12-07** (homelab-k8s `apps/openclaw`, NodePort 30200, the same folders mounted in place; Secret `openclaw-env` from `infrastructure/openclaw/.env`; `trustedProxies` in openclaw.json also lists 10.42.0.1/32, where nginx's NodePort traffic arrives from). Only the Discord channel is in use; the control UI is proxied by the main nginx at https://openclaw.ops.markcheli.com (LAN-only, :443 only — the old :80 ESP32 WebSocket path was removed 2026-11-01).
28. **deptrack-apiserver / deptrack-frontend / deptrack-db** - OWASP Dependency-Track v5 (LAN-only, deptrack.ops.markcheli.com): CVE tracking of every running container's SBOM. `scripts/sbom-scan.sh` (Syft, cron 03:30 UTC) uploads nightly; new HIGH/CRITICAL findings go to ntfy. Images pinned by digest, not watchtower-managed. **In k3s since 2026-12-07** (homelab-k8s `apps/deptrack`: namespace `deptrack`, CloudNativePG `deptrack-db` on Postgres 17, KEK keyset on PVC `deptrack-data`, NodePorts 30106 UI / 30107 API; the scanner uses the API NodePort). Docs + runbook: `docs/dependency-track.md`
29. **homelab-mcp** - claude.ai connector (remote MCP server): read-only tools for the Seafile "AI Context" library (a backup copy of the notes since the 2026-11-23 cut-over), `notes_*` tools forwarded to basic-memory in-cluster (fixed allowlist: 6 read tools plus `notes_write`/`notes_edit` since the cut-over, the only write path for AI notes; project pinned; no delete/move; writes refused under `templates/`; `HOMELAB_MCP_NOTES_MCP_URL`), plus optional `bus_*` tools that start Claude Code sessions on the Mac mini by ssh over the LAN (forced command into bus-gateway in the private mac-mini-collector repo; the mini has no public port) and, over that same link, four **read-only iMessage tools** (`imessage_recent`, `imessage_search`, `imessage_threads`, `imessage_unanswered`, since 2026-11-23: bus-gateway forwards them to the mini's iMessage service, `collector imessage-serve`, a LaunchAgent under the collector's Full-Disk-Access launcher that opens chat.db `mode=ro` and listens on a 0600 Unix socket; verification codes dropped, tapbacks skipped, limit ≤100, text ≤1,000 chars, answers ≤50 KB; no message text in any log; no new secret or port), plus `imessage_send` since 2026-11-28 (existing chats only, exact match or an error listing candidates, ≤2,000 chars + one image ≤10 MB, 10/hour, append-only audit log and `~/.session-bus/imessage-send-off` on the mini; MCP request bodies raised to 16 MB in server.py and nginx for the image), plus the read-only `alerts_recent` tool since 2026-12-05 (polls ntfy topic `homelab` through its k3s NodePort as ntfy user `claude-reader`, read-only; `NTFY_READ_TOKEN` in `.env`; off when unset), built locally from `infrastructure/homelab-mcp` (not GHCR, not watchtower-managed). **In k3s since 2026-12-07** (homelab-k8s `apps/homelab-mcp`, NodePort 30142, OAuth store on PVC `homelab-mcp-data`, the image imported into containerd; Seafile through `https://files.markcheli.com`, basic-memory and ntfy in-cluster, the Mac mini by ssh); the Compose service is under `legacy-k8s-moved`, rollback `scripts/k8s-rollback-homelab-mcp.sh`. Google OAuth sign-in limited to `HOMELAB_MCP_ALLOWED_EMAILS`; Seafile access via a read-only library token (startup refuses an rw token). Edge-routed at https://mcp.markcheli.com (MCP endpoint `/mcp`). Docs: `infrastructure/homelab-mcp/README.md`
30. **house-transcriber** - Transcribes speech from the 5 indoor UniFi cameras (allowlist by Protect id + MAC; never Driveway or the Front Door doorbell) into the AI Context RAW vault on this server (`/data/ai-context/raw/house-transcripts/YYYY/YYYY-MM-DD.md`, bind mount `/output`, runs as uid 1000; since the 2026-11-23 cut-over, before that the Seafile library through a read-write token, kept in the image as the roll-back). Image `ghcr.io/mcheli/house-transcriber` (private repo); CPU Whisper (faster-whisper), capped at 6 CPUs / 6 GB (raised from 4 GB 2026-12-04). No ports, no nginx route. Gated by HA `input_boolean.house_transcription` (fails closed). Logs counts only, never transcript text. **In k3s since 2026-12-07** (homelab-k8s `apps/house-transcriber`: same hostPath output folder, weights on PVC `house-transcriber-models`, egress-only NetworkPolicy to Protect/HA/DNS/HTTPS, Recreate so two never run at once, Argo CD Image Updater instead of Watchtower); its Compose service is under `legacy-k8s-moved`. Docs + deploy runbook: `docs/house-transcriber.md`
31. **basic-memory / obsidian-sync-notes / obsidian-sync-raw** - AI Context, **the main copy since the 2026-11-23 cut-over**: plain-Markdown vaults under `/data/ai-context/{notes,raw}` (outside the repo; auto-committed to local git every 15 min, notes pushed to the private repo MCheli/notes; tag `pre-cutover-2026-11-23` marks the state before), **basic-memory** 1.0.0 (digest-pinned, not watchtower-managed) mounting the real notes vault **read-write** and serving MCP at https://memory.ops.markcheli.com/mcp (nginx admits only the Mac mini, 192.168.1.161; no auth of its own) and to claude.ai through homelab-mcp's OAuth (#29). Every AI note write goes through basic-memory (Mark's decision 2026-11-23; no session edits vault files directly); `templates/` is in `.bmignore` and never rewritten; the one-time front-matter normalisation of all 2336 notes is a single vault commit. The Seafile "AI Context" library is now a **backup**: `scripts/ai-context/seafile-backup-push.py` (cron `*/30`, read-write library token in `/data/ai-context/.secrets/seafile-rw-token`) uploads changed files, never deletes, never touches `04-work/` or `05-raw/work-laptop/` (which stay Seafile-only); the old pull cron line is commented out (roll-back path, with the index-copy rsync and the pull token). The official Obsidian Sync headless client, one per vault, carries the notes to Mark's devices and his edits back. **basic-memory and both Obsidian clients run in k3s since 2026-12-07** (homelab-k8s `apps/basic-memory`, NodePort 30140, and `apps/obsidian-sync`; same host folders via hostPath, Recreate, single writer); their standalone compose file `infrastructure/ai-context/docker-compose.yml` is the rollback (profile `legacy-k8s-moved`). Writers: claude.ai via `notes_write`/`notes_edit`, Mac mini sessions via `bm_write`/`bm_edit`, house-transcriber straight into the RAW vault (#30); the Mac mini collector still writes to Seafile `05-raw/mac-mini` (not pulled any more) until it is pointed at the server. The vaults, basic-memory's index (copied through `kubectl exec`) and the homelab-mcp store (PVC) are in the nightly backup (`docs/BACKUP_RESTORE.md`). Docs + roll-back: `infrastructure/ai-context/README.md`
32. **knowledge** - Web reader and editor for the AI Context notes vault (image `ghcr.io/mcheli/knowledge`, private repo MCheli/knowledge). **In k3s since 2026-12-07** (homelab-k8s `apps/knowledge`, NodePort 30141, `/data` on PVC `knowledge-data`, Argo CD Image Updater instead of Watchtower; basic-memory at `http://basic-memory.basic-memory.svc.cluster.local:8000/mcp`; Compose service under `legacy-k8s-moved`). Described as it was under Compose: FastAPI + Vue on :8000, mounts `/data/ai-context/notes` **read-only** at `/vault`, indexes it into SQLite (FTS5) in the `knowledge_data` volume on start and keeps the index live with a file watcher (never writes to the vault itself). The editor (owner, and editors within their grants) saves, creates and appends notes only through basic-memory's MCP tools over the Docker network: `KNOWLEDGE_BASIC_MEMORY_URL=http://basic-memory:8000/mcp` and `KNOWLEDGE_BASIC_MEMORY_PROJECT=main` (the basic-memory project rooted at the same vault; an empty URL turns the editor off, every write then answers 503). Google sign-in, owner + allowlist (`KNOWLEDGE_OWNER_EMAIL`, `KNOWLEDGE_ALLOWED_EMAILS`), same Google OAuth client as Tasks/Cookbook; production refuses default secrets or the dev login. Public through Cloudflare at https://knowledge.markcheli.com (deployed 2026-11-24). `/ambient` (the graph slide of the ambient display) may be framed by the Mac mini kiosk only: `KNOWLEDGE_AMBIENT_FRAME_ANCESTORS=http://127.0.0.1:8765` in compose and an nginx `location = /ambient` without X-Frame-Options; every other page stays unframeable. Deploy: automatic (Image Updater follows `:latest`); restart with `make k8s-restart a=knowledge`

### Host-level config (not containers)
Plain files with an install header, installed on the host by hand (or by an agent with sudo):
- **NUT (UPS shutdown)** - `infrastructure/nut/` (since 2026-11-25): Network UPS Tools 2.8.1 (Ubuntu packages; upsd listens on localhost and the LAN address, port 3493, for the Synology NAS, which is a NUT network client) for the CyberPower CP1500PFCRM2U on USB, UPS name `ups`. After 5 minutes on battery (or low battery first) `pre-shutdown.sh` unmounts `/mnt/nas` and saves the ARK and Minecraft worlds over RCON, then forced shutdown takes the NAS and the R630 down cleanly. Kill-power is off: the UPS keeps powering the router and Home Assistant. Just before the shutdown NUT calls a Home Assistant webhook; when house mains is back, HA wakes the R630 and the NAS with Wake-on-LAN. ntfy pushes to `homelab`. Install/verify: `sudo infrastructure/nut/install.sh [--check]`; the real test cuts mains and needs Mark's yes. Docs: `infrastructure/nut/README.md`
- **fail2ban** - `infrastructure/fail2ban/`: two jails, `sshd` (Ubuntu's default) and `postgresql-tallied` (bans in the DOCKER-USER chain). Install: `sudo infrastructure/fail2ban/install.sh`; bans are logged to OpenSearch and summarised in ntfy. Docs: `infrastructure/fail2ban/README.md`
- **sudoers** - `infrastructure/sudoers/` (since 2026-12-04): `no-mail` stops sudo mailing on refused `sudo -n` (postfix has no `main.cf`, so each one logged a sendmail failure). Install: `sudo infrastructure/sudoers/install.sh [--check]`
- **crontab** - `infrastructure/cron/crontab` is the source of truth for the `mcheli` crontab (times in UTC; every line runs through `scripts/cron-notify.sh`, which pushes failures to ntfy). Diff against `crontab -l` before installing: `infrastructure/cron/README.md`
- **Backups** - `scripts/backup.sh`, nightly at 02:00 UTC to the NAS (`/mnt/nas/83rr-backup`): database dumps, Docker volumes, configs, Seafile data and, since 2026-11-25, `/data/ai-context`. Failure or a missing run alerts three ways (cron wrapper, OpenSearch `backup-no-heartbeat`, Grafana `hl-backup-stale`). Docs + restore: `docs/BACKUP_RESTORE.md`
- **Off-site backup** - `scripts/offsite-backup.sh` (live since 2026-12-07: first snapshot and restore test done, cron line installed, OpenSearch monitor `offsite-backup-no-heartbeat` enabled): restic in a digest-pinned container copies the NAS backup's consistent copies (minus Plex media, hot DB data dirs, Prometheus, the ARK install) plus `/storage/share`, encrypted, to a Cloudflare R2 bucket at 05:00 UTC. Credentials in `~/.config/restic-offsite/env` (outside the repo; 1Password "R2 offsite backup (restic)"). Docs + disaster recovery: `docs/offsite-backup.md`
- **Home Assistant auto-update** - `scripts/ha-auto-update.py`, from cron daily at 04:15 US Eastern: installs Home Assistant OS/Supervisor/Core/add-on updates after a 3-day soak (never a Core X.Y.0), with a backup and health checks first. Docs: `docs/home-assistant-auto-update.md`
- **Let's Encrypt renewal** - `scripts/renew-letsencrypt-certs.sh`, cron daily at 03:00 UTC (certbot, Cloudflare DNS-01): the `*.ops.markcheli.com` and `status.markcheli.com` certificates. Details: `docs/LETSENCRYPT_LOCAL_SSL.md`
- **systemd drop-in** - `infrastructure/systemd/docker-wait-storage.conf` (Docker waits for the `/storage` RAID mount)
- **k8s NodePort guard** - `infrastructure/nodeport-guard/` (since 2026-12-07, task #291): a mangle PREROUTING chain, refreshed every minute by a systemd timer, drops new connections from Docker containers other than nginx to basic-memory's NodePort (30140) and to pod/service addresses directly (Docker traffic reaches pods masqueraded, so a NetworkPolicy can't tell nginx apart). Install: `sudo infrastructure/nodeport-guard/install.sh [--check]`; status: `sudo k8s-nodeport-guard --status`
- **sysctl** - `infrastructure/sysctl/` (since 2026-12-07): `fs.inotify.max_user_instances=1024`
- **logrotate** - `infrastructure/logrotate/83rr-backup` (caps the backup log)

### Service Dependencies
- **nginx** (the k3s edge) carries every vhost; an edge pod restart (image or pod-spec change) is a few seconds without any site, since hostPorts allow one pod at a time
- **prometheus** should start before **grafana** (datasource dependency)
- All other services are independent

### Environment Variables
Each service can use `.env` files from its infrastructure directory:
- `infrastructure/minecraft/.env` - Minecraft server configuration
- Root `.env` - Cloudflare credentials, app secrets and global settings, including `COMPOSE_PROFILES=mcp` (a leftover: no service has that profile since homelab-mcp moved to k3s), and the values the k3s Secrets are made from (`.env.example` lists every variable, without values)

---

## 📊 Service Endpoints

### Public Services (HTTPS via Cloudflare)
- **https://www.markcheli.com** - Personal website
- **https://cookbook.markcheli.com** - Cookbook app (public recipes; Google SSO for lists, products, AI)
- **https://cookbook-demo.markcheli.com** - Cookbook public demo (read-only, made-up data)
- **https://flask.markcheli.com** - Flask API
- **https://videos.markcheli.com** - Plex Media Server (streaming movies, TV, music)
- **https://files.markcheli.com** - Seafile file sync and share
- **https://home.markcheli.com** - Home Assistant smart home platform (runs on its own box; nginx proxies it)
- **https://money.markcheli.com** - Tallied personal finance dashboard (Google SSO)
- **https://money-demo.markcheli.com** - Tallied public demo (read-only, made-up data)
- **https://tasks.markcheli.com** - Tasks cycle-based todo app (Google SSO); **https://tasks.markcheli.com/mcp** is the Tasks MCP connector (OAuth)
- **https://tasks-demo.markcheli.com** - Tasks public demo (read-only, made-up data)
- **https://knowledge.markcheli.com** - Knowledge, web reader + editor for the AI Context notes vault (Google SSO, owner + allowlist; edits go through basic-memory, the vault mount stays read-only)
- **https://mcp.markcheli.com/mcp** - homelab-mcp claude.ai connector (OAuth required; read-only Seafile AI Context library (backup copy), basic-memory notes read + write/edit, optional Mac mini session bus + live iMessage tools: read-only, plus `imessage_send` into existing chats)
- **https://ntfy.markcheli.com** - ntfy push alerts (deny-all; publish token `NTFY_PUBLISH_TOKEN` in `.env`)
- **https://status.markcheli.com** - Uptime Kuma status page
- **minecraft.markcheli.com:25565** - Minecraft server (DNS-only record, straight to the host)
- **ARK: Survival Ascended** - port 7777/udp on the public IP (no hostname)

### LAN-Only Services (HTTPS with Let's Encrypt)

> ⚠️ **"LAN-only" is DNS/proxy convention, NOT enforced isolation.** `*.ops`
> hostnames resolve to the LAN IP and are not Cloudflare-proxied, but the
> underlying container/host ports bind to `0.0.0.0` (all interfaces), e.g.
> OpenSearch `9200/9300`, Postgres `5432`, Grafana `3000`. Actual reachability
> depends entirely on router NAT + host firewall. Do not assume these are
> unreachable. The `*.ops` vhosts share nginx's public :443 listener, so every
> `*.ops` server block MUST carry `allow 192.168.1.0/24; deny all;` (enforced
> since 2026-10-18). Security backlog: **`docs/SECURITY_PLAN.md`**.

- **https://dashboard.ops.markcheli.com** - Grafana dashboards (user `admin`, password in `.env` as `GRAFANA_ADMIN_PASSWORD`; rotated 2026-10-18, compose refuses to start without it)
- **https://prometheus.ops.markcheli.com** - Prometheus metrics
- **https://logs.ops.markcheli.com** - OpenSearch Dashboards
- **https://opensearch.ops.markcheli.com** - OpenSearch API
- **https://report.ops.markcheli.com** - Daily report HTML preview + ad-hoc trigger API (LAN-only, bearer token required for `/trigger`)
- **https://deptrack.ops.markcheli.com** - Dependency-Track (own login: admin password in 1Password; scanner key `DT_API_KEY` in `.env`)
- **https://energy.ops.markcheli.com** - Energy monitor panel tool (no login of its own)
- **https://openclaw.ops.markcheli.com** - OpenClaw control UI
- **https://memory.ops.markcheli.com/mcp** - basic-memory MCP (admits only the Mac mini, 192.168.1.161)

### NGINX Routing
All HTTPS traffic is handled by NGINX:
- **All routes**: Defined in `infrastructure/nginx/conf.d/production.conf`, public and `*.ops` LAN vhosts alike (there is no separate `local.conf`; every `*.ops` server block carries `allow 192.168.1.0/24; deny all;`)
- **TLS defaults**: `conf.d/00-tls.conf` (http context, loaded first): TLS 1.2/1.3 only, Mozilla intermediate ciphers, shared session cache, session tickets off. Applies to every `listen 443 ssl` block.
- `conf.d/production.conf.full` and `default.conf.disabled` are not loaded (nginx only includes `conf.d/*.conf`)
- **SSL certificates**: Located in `infrastructure/nginx/certs/` (keys and the Let's Encrypt files are gitignored; see below)

---

## 🔐 SSL Certificate Management

Three certificates are in use (check with `grep -h ssl_certificate infrastructure/nginx/conf.d/production.conf | sort | uniq -c`):

| Certificate | Used by | Issuer | Expires | Renewal |
|---|---|---|---|---|
| `wildcard-markcheli.crt/.key` | every public `*.markcheli.com` vhost | Cloudflare Origin CA | 2040 | by hand, every 15 years |
| `letsencrypt-ops-markcheli.crt/.key` | every `*.ops.markcheli.com` vhost | Let's Encrypt | 90 days | automatic, cron 03:00 UTC |
| `letsencrypt-status.crt/.key` | `status.markcheli.com` | Let's Encrypt | 90 days | automatic, same job |

`wildcard-ops-markcheli.crt` (a Cloudflare Origin certificate for `*.ops`) is still on disk but no vhost uses it: `*.ops` names are not proxied by Cloudflare, so browsers need a publicly trusted certificate. Expiry of every configured certificate is watched by the Grafana rule `hl-cert-expiry` (under 14 days).

### Cloudflare Origin Certificates (public sites)
**Benefits**:
- ✅ **15-year validity** (expires 2040) - no 90-day renewals
- ✅ **Automatic HTTPS** - Cloudflare handles public SSL
- ✅ **Origin protection** - Certificates only work through Cloudflare proxy

**Renewal (2039-2040)**: create a new Origin Certificate for `*.markcheli.com` in the Cloudflare dashboard (SSL/TLS → Origin Server), then:
```bash
cp new-certs/wildcard-markcheli.crt new-certs/wildcard-markcheli.key infrastructure/nginx/certs/
make nginx-test && make nginx-reload   # in the k3s edge pod (it also reloads by itself when its Secrets change)
```
(The old API script, `cloudflare_ssl_manager.py`, is in `scripts/archive/` and is not maintained.)

### Let's Encrypt (`*.ops` and status)
`scripts/renew-letsencrypt-certs.sh` runs certbot with the Cloudflare DNS-01 plugin (credentials in `~/.secrets/cloudflare.ini` on the server), copies the renewed files into `infrastructure/nginx/certs/`, tests and reloads nginx. A failure writes a `renew_failed` document that the OpenSearch monitor `letsencrypt-renew-failed` pages on, and the cron wrapper pushes too. Setup and manual runs: `docs/LETSENCRYPT_LOCAL_SSL.md`

### Cloudflare SSL Mode
**Required Setting**: "Full (Strict)" mode in Cloudflare dashboard
- Ensures end-to-end encryption
- Validates origin certificates
- Prevents SSL errors

---

## 🌐 DNS Management with Cloudflare

### DNS Configuration
DNS records can be managed two ways: via the Cloudflare Dashboard (for one-offs / proxied flag changes) or via `scripts/cloudflare_dns_manager.py` (preferred for adding LAN-only `*.ops.markcheli.com` records — the script defaults to `proxied: false`, which matches the existing LAN pattern).

**Public Services** (proxied through Cloudflare, A record → `173.48.155.66`, the public IP):
- `www`, `flask`, `videos`, `files`, `home`, `knowledge`, `mcp`, `ntfy`, `status`
- `cookbook`, `cookbook-demo`, `money`, `money-demo`, `tasks`, `tasks-demo`

**DNS-only (not proxied)**:
- `minecraft.markcheli.com` → A record → `173.48.155.66` (Cloudflare can't proxy the Minecraft protocol)

**LAN Services** (DNS-only, not proxied):
- `*.ops.markcheli.com` → A record → `192.168.1.179` (LAN IP)
- Used for internal services like Grafana (dashboard.ops), Prometheus, etc.

### DNS Management Scripts
```bash
# View current DNS records
python scripts/cloudflare_dns_manager.py list

# Add new DNS record (creates as DNS-only / unproxied — fine for *.ops.markcheli.com)
python scripts/cloudflare_dns_manager.py create --domain markcheli.com --type A --name <fqdn> --content <ip> --ttl 300

# Delete DNS record — the `delete` action is registered in argparse but has no handler in main();
# delete via the Cloudflare Dashboard or extend the script if needed.
```

### DNS Troubleshooting
```bash
# Check DNS resolution
dig www.markcheli.com +short

# Check from specific DNS server
dig @1.1.1.1 www.markcheli.com +short

# Verify SSL certificate
openssl s_client -connect www.markcheli.com:443 -servername www.markcheli.com
```

---

## 📊 Monitoring with Prometheus & Grafana

### Access Monitoring Dashboards
**Grafana**: https://dashboard.ops.markcheli.com
- **Login**: admin / `GRAFANA_ADMIN_PASSWORD` from `.env`
- **Pre-configured datasource**: Prometheus
- **Provisioned dashboards** (MCheli/homelab-k8s `apps/grafana/dashboards/` since the k3s move; the copy in `infrastructure/monitoring/grafana/provisioning/` is the rollback's): Infrastructure Overview, System Metrics, Docker Containers, Containers — Glance, Docker Services, NGINX, Dependency-Track trend
- **Alert rules** (homelab-k8s `apps/grafana/alerting/`): target down, disk, memory, restart loops, k3s pods restarting / not Ready, stale backup, certificate expiry, UPS on battery → ntfy

**Prometheus**: https://prometheus.ops.markcheli.com
- Query interface for metrics
- 30-day retention policy

**Container metrics**: the kubelet's built-in cAdvisor, scraped by Prometheus (job `cadvisor`); per-container CPU/memory/network in the Grafana container dashboards (the cadvisor.ops UI retired with the Compose cAdvisor on 2026-12-07)

Logs, log dashboards and every alert route: **`docs/OBSERVABILITY.md`**.

### Key Metrics Monitored
- **CPU usage** per container and total system
- **Memory usage** per container and total system
- **Network I/O** per container
- **Disk I/O** and usage
- **Container health** and restart counts

### Useful Prometheus Queries
```promql
# Container CPU usage (% of total system)
rate(container_cpu_usage_seconds_total{name!=""}[1m]) / scalar(count(count(node_cpu_seconds_total) by (cpu))) * 100

# Container memory usage (GB)
container_memory_usage_bytes{name!=""} / 1024 / 1024 / 1024

# System CPU usage (%)
100 - (avg(irate(node_cpu_seconds_total{mode="idle"}[5m])) * 100)
```

---

## 🔧 Common Operations

### Add New Service
1. **Create service directory**:
   ```bash
   mkdir -p infrastructure/<service>
   ```

2. **Create docker-compose.yml**:
   ```yaml
   services:
     <service>:
       image: <image>
       container_name: <service>
       networks:
         - app-network
       # ... other config
   ```

3. **Add to main docker-compose.yml** (usual) and deploy with the production files, or deploy standalone:
   ```bash
   docker compose -f docker-compose.yml -f docker-compose.prod.yml up -d <service>
   docker compose -f infrastructure/<service>/docker-compose.yml up -d   # standalone
   ```

4. **Add NGINX routing** (if web service):
   - Edit `infrastructure/nginx/conf.d/production.conf` (public and `*.ops` vhosts both live here)
   - Add upstream and server block
   - Reload NGINX: `make nginx-reload   # in the k3s edge pod`

5. **Add DNS record** in Cloudflare dashboard (or `scripts/cloudflare_dns_manager.py create` for a LAN-only `*.ops` name)
6. **Add an Uptime Kuma monitor** (`scripts/setup_uptime_kuma.py`) and, if it keeps data, add it to `scripts/backup.sh`

### Update Service Configuration
1. **Edit configuration files** (docker-compose.yml, .env, etc.)
2. **Recreate service**:
   ```bash
   docker compose -f docker-compose.yml -f docker-compose.prod.yml up -d <service>
   ```
3. **Verify**:
   ```bash
   docker ps | grep <service>
   docker compose logs <service>
   ```

### Troubleshoot Service Issues
```bash
# Check container status
docker ps -a | grep <service>

# View recent logs
docker compose logs --tail 50 <service>

# Check container resource usage
docker stats <service>

# Inspect container details
docker inspect <service>

# Get shell access to container
docker exec -it <service> /bin/bash  # or /bin/sh

# Restart problematic service
docker compose -f docker-compose.yml -f docker-compose.prod.yml restart <service>
```

### NGINX Configuration Changes
```bash
# Test NGINX configuration
make nginx-test     # in the k3s edge pod

# Reload NGINX (without downtime)
make nginx-reload   # in the k3s edge pod

# View NGINX logs (and the reloader's: -c reloader)
make k8s-logs a=edge

# Check NGINX routing
kubectl -n edge exec deploy/nginx -c nginx -- cat /etc/nginx/conf.d/production.conf
```

---

## 🚨 Critical Rules for Claude Code

### NEVER Do These
1. **NEVER** commit without running tests
2. **NEVER** ignore or dismiss 4XX/5XX HTTP errors as "expected"
3. **NEVER** delete Docker volumes without verified backups
4. **NEVER** modify production configs without testing locally first
5. **NEVER** assume services are working - always verify

### ALWAYS Do These
1. **ALWAYS** use `docker compose -f docker-compose.yml -f docker-compose.prod.yml` (or the Makefile) for deployment
2. **ALWAYS** test configuration changes with `nginx -t` before reloading
3. **ALWAYS** check logs after deployment changes
4. **ALWAYS** verify services return HTTP 200 or proper redirects
5. **ALWAYS** run health checks after changes
6. **ALWAYS** investigate 4XX/5XX errors immediately
7. **ALWAYS** create backups before destructive operations
8. **ALWAYS** update `scripts/README.md` when adding or significantly modifying scripts

### Pre-Commit Checklist
```bash
# 1. Verify all services are running
docker ps

# 2. Test service health
curl -I https://www.markcheli.com
curl -I https://flask.markcheli.com
curl -s http://192.168.1.179:30160/-/healthy  # Prometheus (k3s NodePort; answers the server, not the LAN)

# 3. Check for errors in logs
docker compose logs --tail 100 | grep -i error

# 4. Verify NGINX config is valid
make nginx-test     # in the k3s edge pod

# 5. Run infrastructure tests (if available)
python scripts/test_infrastructure.py

# 6. Compose files still parse (on the server)
docker compose -f docker-compose.yml -f docker-compose.prod.yml config -q
```

---

## 🚨 HTTP Status Code Standards

### Acceptable Responses
- **HTTP 200**: Service functioning correctly ✅
- **HTTP 301/302**: Proper redirects (HTTP→HTTPS) ✅

### Unacceptable Responses (Must Investigate)
- **HTTP 401**: Authentication problems ❌
- **HTTP 403**: Authorization problems ❌
- **HTTP 404**: Missing resources or routing issues ❌
- **HTTP 500+**: Server errors ❌

### Investigation Process
When encountering 4XX/5XX errors:

1. **Do NOT dismiss the error**
2. **Check container health**: `docker ps`
3. **View container logs**: `docker compose logs <service>`
4. **Verify NGINX routing**: Check conf.d files
5. **Test internal connectivity**: `docker exec nginx curl http://<service>:<port>`
6. **Fix the underlying issue**
7. **Re-test to confirm resolution**

---

## 🚨 Surgical Change Protocol

### Change Classification

**🟢 LEVEL 1: Configuration File Changes (90% of requests)**
- **Examples**: Add NGINX route, update environment variable
- **Method**: Edit file, reload service
- **Tools**: Direct file editing, `docker compose exec`
- **Time**: 1-3 minutes

**🟡 LEVEL 2: Container Updates (8% of requests)**
- **Examples**: Update single service, change image version
- **Method**: `docker compose up -d <service>`
- **Time**: 5-10 minutes

**🔴 LEVEL 3: Infrastructure Changes (2% of requests)**
- **Examples**: Add new service, major version upgrades
- **Method**: Full testing, staged rollout
- **Requires**: User approval + backup plan
- **Time**: 15+ minutes

### Minimal Change Principle

**For simple config changes (NGINX routing, env vars)**:
```bash
# ✅ CORRECT: Edit and reload
vim infrastructure/nginx/conf.d/production.conf
make nginx-test     # in the k3s edge pod
make nginx-reload   # in the k3s edge pod
# Test: curl -I https://new-service.markcheli.com
```

**❌ WRONG: Rebuild everything**:
```bash
# DON'T DO THIS for simple changes
docker compose down
docker compose up -d --build
```

### Pre-Change Checklist
1. **Identify change level** (1, 2, or 3)
2. **Save current state** (git commit or backup)
3. **Plan rollback** (know how to undo)
4. **Make minimal change** (only what's needed)
5. **Test immediately** (verify change works)

---

## 📁 File Structure

```
~/83rr-poweredge/
├── docker-compose.yml              # Base service definitions
├── docker-compose.prod.yml         # Production overrides (always pass with the base file)
├── docker-compose.override.yml     # Local development overrides (never on the server)
├── Makefile                       # Common operations (make help)
├── .env                           # Environment variables (gitignored; .env.example lists them)
├── CLAUDE.md                      # This document
├── README.md                      # Project overview
├── docs/                          # Runbooks: OBSERVABILITY, BACKUP_RESTORE, SECURITY_PLAN, upgrades...
│
├── infrastructure/
│   ├── nginx/                     # NGINX reverse proxy (Dockerfile, conf.d/, certs/)
│   ├── ai-context/                # basic-memory + Obsidian sync (standalone compose)
│   ├── asa/                       # ARK server config template
│   ├── cron/                      # Server crontab (source of truth)
│   ├── dependency-track/          # Dependency-Track config
│   ├── fail2ban/                  # Host fail2ban jails and filters
│   ├── fluent-bit/                # Log shipper to OpenSearch
│   ├── homelab-mcp/               # claude.ai connector (built locally)
│   ├── logrotate/                 # Host logrotate config
│   ├── minecraft/                 # Minecraft server
│   ├── monitoring/                # Prometheus/Grafana (dashboards, alert rules)
│   ├── ntfy/                      # ntfy server config, Kuma wiring
│   ├── nut/                       # UPS shutdown (host config)
│   ├── openclaw/                  # OpenClaw (standalone compose)
│   ├── opensearch/                # Index template, pipeline, ISM, monitors, saved objects
│   ├── sudoers/                   # Host sudoers drop-ins (no-mail)
│   └── systemd/                   # Docker waits for /storage
│   (no local dirs for: personal-website, flask-api, cookbook, tallied, tasks, knowledge,
│    daily-report, energy-monitor, house-transcriber — image-only, defined in docker-compose.yml;
│    the k3s manifests for the moved apps are in MCheli/homelab-k8s, not here)
│
└── scripts/
    ├── README.md                         # Script documentation (update this when modifying scripts!)
    ├── test_infrastructure.py            # ⭐ Main testing script
    ├── quick_service_test.py            # 🚀 Quick health checks
    ├── infrastructure_manager.py        # 🏗️ Deployment controller
    ├── cookbook-deploy.sh, tasks-deploy.sh  # 🏗️ App deploys with backup + checks
    ├── backup.sh                        # Nightly NAS backup
    ├── cron-notify.sh                   # Cron wrapper: failures → ntfy, results → Grafana
    ├── cloudflare_dns_manager.py        # 🌐 DNS management
    ├── cloudflare_cache_purge.py        # 🌐 Cache purge (make deploy / purge-cache)
    ├── logq.sh                          # 📊 Read-only OpenSearch log queries
    ├── opensearch_diagnostic.py         # 📊 Log diagnostics
    ├── renew-letsencrypt-certs.sh       # 🔐 Let's Encrypt renewal (cron)
    ├── ha-auto-update.py                # Home Assistant auto-update (cron)
    ├── ssh_manager.py                   # ⚠️ Emergency SSH
    ├── ai-context/                      # AI Context vault jobs (autocommit, Seafile backup push)
    ├── one-time/                        # One-time setup scripts
    └── archive/                         # Obsolete/migration scripts
```

---

## 📜 Script Management Protocol

**IMPORTANT:** Claude Code must maintain `scripts/README.md` whenever scripts are modified.

### When to Update scripts/README.md

Update `scripts/README.md` when:
1. **Adding a new script** to the `scripts/` directory
2. **Significantly modifying** an existing script (functionality changes, not just bug fixes)
3. **Archiving a script** (move to `scripts/archive/`)
4. **Changing script usage patterns** or command-line interfaces

### What to Update

When updating scripts/README.md:
- Add/modify the relevant script section with:
  - Purpose and description
  - File size and language
  - Usage examples with actual commands
  - When to use / when not to use
  - Integration points with other scripts
- Update the "Last Updated" timestamp
- Maintain consistent formatting with existing entries
- Keep emoji indicators (⭐ PRIMARY, 🚀 QUICK, etc.)

### Update Format

```markdown
### N. `script_name.py` 🔧 PURPOSE TAG
**Purpose:** Brief one-line description
**Size:** XXkB
**Language:** Python 3

**Description:**
Detailed explanation of what this script does.

**Usage:**
\`\`\`bash
source venv/bin/activate
python scripts/script_name.py [options]
\`\`\`

**When to Use:**
- Bullet points

**Referenced in:** CLAUDE.md, README.md, etc.
```

### Script Categories

- ⭐ PRIMARY - Main infrastructure scripts (testing, deployment)
- 🚀 QUICK - Fast validation/checks
- 🏗️ DEPLOYMENT - Infrastructure deployment
- 🌐 DNS - DNS management
- 📊 DIAGNOSTICS - Troubleshooting and logs
- 🔐 SECURITY - SSL/TLS management
- ⚠️ EMERGENCY - Emergency/fallback tools

---

## 🎯 Success Criteria

Infrastructure is considered healthy when:
1. ✅ All Compose services show as "Up" in `docker ps` (except those under the `legacy-k8s-moved` profile, which stay stopped)
2. ✅ `make k8s-status`: every Argo CD Application Synced/Healthy, every Deployment ready, every CloudNativePG cluster "Cluster in healthy state"
3. ✅ All public services return HTTP 200 or proper redirects
4. ✅ NGINX config passes validation: `nginx -t`
5. ✅ Monitoring dashboards are accessible (Grafana, Prometheus)
6. ✅ Minecraft server responds on port 25565, and https://status.markcheli.com shows everything up
7. ✅ All Prometheus targets are "up" (prometheus, cadvisor, node-exporter, nginx-exporter, kube-state-metrics)
8. ✅ Logs appearing in OpenSearch (via Fluent Bit)
9. ✅ No error messages in recent logs (`docker compose logs`, `make k8s-logs a=APP`)

---

## 🚀 Quick Reference Commands

### Makefile Commands (Recommended)
```bash
make help              # Show all available commands
make up                # Start all services (production)
make down              # Stop all services
make status            # Show container status
make health            # Run health checks on all services
make logs              # Follow all logs
make logs s=nginx      # Follow specific service logs
make restart s=nginx   # Restart specific service
make nginx-test        # Test NGINX configuration
make nginx-reload      # Reload NGINX configuration
make build s=NAME      # Build specific service
make deploy s=NAME     # Pull + recreate one service, purge its Cloudflare cache (Compose only)
make k8s-status        # k3s: Argo CD apps, Deployments, Postgres clusters
make k8s-restart a=APP # k3s: rolling restart (k8s-logs, k8s-psql, k8s-dump, k8s-rollback too)
```

### Direct Docker Compose Commands
```bash
# Deploy everything
cd ~/83rr-poweredge
DC="docker compose -f docker-compose.yml -f docker-compose.prod.yml"
$DC up -d

# Check status
docker ps

# View logs
docker compose logs -f <service>

# Restart service
$DC restart <service>

# Reload NGINX config
make nginx-reload   # in the k3s edge pod

# Test NGINX config
make nginx-test     # in the k3s edge pod

# Health check
curl -I https://www.markcheli.com
curl -s http://192.168.1.179:30160/-/healthy  # Prometheus (k3s NodePort; answers the server, not the LAN)

# Clean up unused resources
docker system prune -a --volumes  # ⚠️  DANGER: removes unused data
```

---

## 🔑 Environment Configuration

Required variables in `.env`:
```bash
# Cloudflare (for DNS and SSL management)
CLOUDFLARE_API_TOKEN=your_token_here
CLOUDFLARE_ZONE_ID=your_zone_id_here
CLOUDFLARE_EMAIL=your_email@example.com

# Optional: Service-specific configurations
# See infrastructure/<service>/.env files for service-specific vars
```

---

## 📖 Additional Documentation

- **docs/OBSERVABILITY.md** - Logs, metrics, dashboards and every alert route (ntfy)
- **docs/BACKUP_RESTORE.md** - What the nightly backup covers and how to restore
- **docs/SECURITY_PLAN.md** - Security backlog
- **infrastructure/cron/README.md** - The server crontab and how to install it
- **infrastructure/nut/README.md** - UPS shutdown and power restore
- **docs/DEPLOYMENT_STATUS.md** - Older deployment notes (history)
- **Makefile** - Run `make help` for available commands
- **infrastructure/nginx/README.md** - NGINX configuration guide
- **infrastructure/monitoring/README.md** - Prometheus/Grafana monitoring guide
- **infrastructure/fluent-bit/README.md** - Fluent Bit log shipping guide
- **scripts/README.md** - Python script documentation
- **MCheli/homelab-k8s** (private) - k3s manifests, `README.md` (status), `docs/runbook.md` (install, Argo CD, removing k3s), `docs/app-pattern.md`, `docs/postgres.md`, `docs/ports.md`

---

**Last Updated**: December 7, 2026
**Architecture Version**: k3s + Argo CD (NGINX edge in k3s + Cloudflare); the k3s move's phase 8 (2026-12-07) left nothing running in Docker Compose. Still to come: the final pruning (Compose definitions, Docker volumes after Mark's OK, the temporary sudo rule).
**Status**: Production-ready, all services operational
