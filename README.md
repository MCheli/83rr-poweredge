# 83RR PowerEdge Homelab Infrastructure

Homelab infrastructure on a Dell PowerEdge R630 (Ubuntu Server 24.04): NGINX reverse proxy, Cloudflare SSL, Prometheus/Grafana/OpenSearch monitoring, and a move in progress from Docker Compose to k3s.

## Hybrid state: Docker Compose + k3s (since December 2026)

The server runs two stacks side by side:

- **Docker Compose** (this repo): the edge (NGINX on 80/443), the Docker-side collectors (cAdvisor, NGINX exporter, Fluent Bit) and the rest; everything else has moved (table below).
- **k3s** (single node, data in `/data/k3s`, Traefik and ServiceLB off) with **Argo CD** syncing the private GitOps repo `MCheli/homelab-k8s`. Apps moved so far:

| App | Public URL | NodePort | Since |
|---|---|---|---|
| personal-website | https://www.markcheli.com | 30100 | 2026-12-07 |
| flask-api | https://flask.markcheli.com | 30101 | 2026-12-07 |
| tasks-demo + its Postgres (CloudNativePG) | https://tasks-demo.markcheli.com | 30102 | 2026-12-07 |
| cookbook-demo + its Postgres (CloudNativePG) | https://cookbook-demo.markcheli.com | 30103 | 2026-12-07 |
| tallied-demo + its Postgres (CloudNativePG) | https://money-demo.markcheli.com | 30104 | 2026-12-07 |
| ntfy (homelab alerts to the phone) | https://ntfy.markcheli.com | 30105 | 2026-12-07 |
| house-transcriber (camera speech → AI Context RAW vault; outbound only) | - | - | 2026-12-07 |
| Dependency-Track + its Postgres 17 (CloudNativePG) | https://deptrack.ops.markcheli.com (LAN) | 30106 UI, 30107 API | 2026-12-07 |
| basic-memory (AI Context notes MCP; the vault stays a host folder) | https://memory.ops.markcheli.com/mcp (Mac mini only) | 30140 | 2026-12-07 |
| Obsidian Sync clients (notes and RAW vaults) | - | - | 2026-12-07 |
| Knowledge (notes reader/editor) | https://knowledge.markcheli.com | 30141 | 2026-12-07 |
| homelab-mcp (the claude.ai connector) | https://mcp.markcheli.com/mcp | 30142 | 2026-12-07 |
| Prometheus (30-day TSDB moved with it) + node-exporter (DaemonSet) | https://prometheus.ops.markcheli.com (LAN) | 30160 | 2026-12-07 |
| Grafana (dashboards + alert rules → ntfy) | https://dashboard.ops.markcheli.com (LAN) | 30161 | 2026-12-07 |
| OpenSearch (90 days of logs, alert monitors) + OpenSearch Dashboards | https://opensearch.ops / https://logs.ops.markcheli.com (LAN) | 30162, 30163 | 2026-12-07 |
| daily-report (thermal-printer report; printing paused) | https://report.ops.markcheli.com (LAN) | 30165 | 2026-12-07 |
| OpenClaw (agent runtime, Discord; state stays in the checkout's gitignored folders) | https://openclaw.ops.markcheli.com (LAN) | 30200 | 2026-12-07 |
| Minecraft (Paper) | minecraft.markcheli.com:25565 | hostPort 25565 | 2026-12-07 |
| ARK: Survival Ascended | public IP, 7777/udp | hostPort 7777/udp | 2026-12-07 |
| Plex (hostNetwork; media stays on `/storage/media`) | https://videos.markcheli.com | host 32400 | 2026-12-07 |
| Tasks + its Postgres (CloudNativePG; also the Tasks MCP connector `/mcp`) | https://tasks.markcheli.com | 30120 | 2026-12-07 |
| Cookbook + its Postgres (CloudNativePG) | https://cookbook.markcheli.com | 30121 | 2026-12-07 |
| Energy monitor panel tool + its Postgres (CloudNativePG) | https://energy.ops.markcheli.com (LAN) | 30122 | 2026-12-07 |
| Uptime Kuma (status page, uptime alerts) | https://status.markcheli.com | 30164 | 2026-12-07 |
| Seafile + MariaDB + Redis + notification server (`/storage/seafile` stays in place) | https://files.markcheli.com | 30201, 30202 | 2026-12-07 |

Still in Docker on purpose: cAdvisor, the NGINX exporter and Fluent Bit read the Docker daemon, the nginx container and host log files (cAdvisor and the exporter publish on the Docker gateway `172.24.0.1` for Prometheus). Uptime Kuma moved after energy-monitor, its last Docker-name monitor; its ARK check is a push monitor.

NGINX (still Docker) proxies each moved app to `http://192.168.1.179:<NodePort>`; Docker containers and host scripts reach ntfy the same way (`http://192.168.1.179:30105`). Argo CD Image Updater replaces Watchtower for the `ghcr.io/mcheli/*` images (ntfy and Dependency-Track stay digest-pinned and are bumped by hand, as before). Host scripts, Fluent Bit and the Docker containers reach Prometheus, Grafana and OpenSearch at their NodePorts too; those answer the host, Docker and pods but never a LAN device directly (people use the `*.ops` vhosts, which add basic auth), and a host firewall guard keeps every Docker container except nginx away from basic-memory and from pod addresses (`infrastructure/nodeport-guard/`). App files on k3s volumes (ntfy's user database, Dependency-Track's key set, Knowledge's app database, homelab-mcp's OAuth store, Prometheus's TSDB, grafana.db, the Minecraft and ARK worlds, Plex's database) are mirrored to the NAS by `scripts/backup.sh` too. Their databases run on the CloudNativePG operator, dumped nightly to `/data/k3s-pg-dumps` and copied to the NAS by `scripts/backup.sh`. kube-state-metrics (NodePort 30910) feeds Prometheus, so pod restarts and pods that aren't Ready alert through Grafana to ntfy. Every moved app's Compose service is kept, stopped, under the profile `legacy-k8s-moved` for rollback. The AI Context stack (basic-memory, Obsidian Sync, Knowledge, homelab-mcp) mounts the notes folders on the host directly; homelab-mcp and the Obsidian client are built here and imported into k3s, and homelab-mcp rolls back with `scripts/k8s-rollback-homelab-mcp.sh`. How to run kubectl, deploy and roll back: [Kubernetes (k3s)](#kubernetes-k3s) below; manifests, app pattern and the database move procedure live in MCheli/homelab-k8s.

## Project Structure

```
├── infrastructure/           # Service configurations (Compose stack + host config)
│   ├── nginx/               # NGINX reverse proxy (also the edge for k3s apps)
│   ├── opensearch/          # OpenSearch logging stack
│   ├── minecraft/           # Minecraft server
│   ├── monitoring/          # Prometheus/Grafana (scrapes kube-state-metrics too)
│   ├── fluent-bit/          # Log shipper (Docker + k3s pod logs)
│   ├── cron/                # Server crontab (source of truth)
│   └── ...                  # nut, fail2ban, homelab-mcp, ai-context, openclaw, ...
├── scripts/                 # Management and utility scripts (scripts/README.md)
├── docker-compose.yml       # Base service definitions
├── docker-compose.prod.yml  # Production overrides
├── Makefile                 # Common operations (make help), incl. k8s-* targets
├── .env                     # Environment configuration (secrets; also the source of k8s Secrets)
├── requirements.txt         # Python dependencies
└── venv/                    # Python virtual environment
```
Kubernetes manifests are not here: they are in MCheli/homelab-k8s (private), synced by Argo CD.

## Quick Start

### 1. Environment Setup
```bash
# Create and activate virtual environment
python3 -m venv venv
source venv/bin/activate

# Install dependencies
pip install -r requirements.txt
```

### 2. Deploy Infrastructure
```bash
# Navigate to project directory
cd ~/83rr-poweredge

# Deploy all services (using Makefile)
make up

# Or use docker compose directly
docker compose -f docker-compose.yml -f docker-compose.prod.yml up -d

# Check service status
make status

# View logs
make logs
```

### 3. Verify Deployment
```bash
# Run health checks on all services
make health

# Or test manually
curl http://localhost/health
curl -I https://www.markcheli.com
curl https://flask.markcheli.com/health
```

## Current Infrastructure

### Active Services

**Public Services:**
- **Personal Website** - https://www.markcheli.com, https://markcheli.com (k3s)
  - Nuxt.js terminal-style interactive website
  - Communicates with Flask API backend
- **Flask API** - https://flask.markcheli.com (k3s)
  - Python API with weather endpoint and profile data
  - Health check: `/health`
- **Public demos** (k3s, each with its own CloudNativePG database, read-only made-up data, reseeded nightly by a `kubectl rollout restart` from cron) - https://tasks-demo.markcheli.com, https://cookbook-demo.markcheli.com, https://money-demo.markcheli.com
- **Plex Media Server** - https://videos.markcheli.com
  - Media streaming for movies, TV shows, and music
  - Personal media library management
- **Seafile** - https://files.markcheli.com
  - Self-hosted file sync and share (Dropbox alternative)
  - File storage, sync, and collaboration
- **Home Assistant** - https://home.markcheli.com
  - Smart home automation platform
- **Tallied** - https://money.markcheli.com
  - Personal finance dashboard with Google SSO
- **Tasks** - https://tasks.markcheli.com (also a claude.ai custom connector at `/mcp`, served by the app itself: OAuth 2.1 with the app's own Google sign-in, same allowed account as homelab-mcp; see the MCheli/tasks repo)
  - Cycle-based todo app with Google SSO
- **Knowledge** - https://knowledge.markcheli.com
  - Read-only web reader for the AI Context notes vault (mounted read-only from `/data/ai-context/notes`; SQLite FTS index kept live by a file watcher); Google SSO, owner + allowlist (see the MCheli/knowledge repo)
- **Minecraft Server** - minecraft.markcheli.com:25565
  - Java Edition server (port 25565)
- **homelab-mcp** - https://mcp.markcheli.com/mcp (claude.ai custom connector, Google OAuth, one allowed account)
  - Read-only Seafile "AI Context" library, basic-memory notes (read + write/edit), Claude Code sessions on the Mac mini over the LAN (`bus_*`)
  - **Read-only, live iMessage tools** (`imessage_recent`, `imessage_search`, `imessage_threads`, `imessage_unanswered`, since 2026-11-23): forwarded over the same pinned ssh link to the Mac mini, where a small service under the collector's Full-Disk-Access launcher opens `chat.db` read-only (`mode=ro`) and listens only on a 0600 Unix socket. Nothing can be marked read or deleted; verification codes are dropped; no message text is ever logged here.
  - **`imessage_send`** (since 2026-11-28): send text and optionally one image into a chat that **already exists** (never a new recipient; an ambiguous name is an error listing the matches), through Messages on the mini. Limits enforced on the mini: 2,000 characters, one PNG/JPEG/HEIC/GIF up to 10 MB, 10 sends per hour, append-only audit log, separate off switch for sending. Details: `infrastructure/homelab-mcp/README.md`

**LAN-Only Services** (*.ops.markcheli.com):
- **Grafana** - https://dashboard.ops.markcheli.com
  - Monitoring dashboards (login: admin / `GRAFANA_ADMIN_PASSWORD` in `.env`)
  - 5 provisioned dashboards (System, Infrastructure, Docker, NGINX, Containers)
- **Prometheus** - https://prometheus.ops.markcheli.com
  - Metrics database with 30-day retention
- **cAdvisor** - https://cadvisor.ops.markcheli.com
  - Container resource metrics
- **OpenSearch Dashboards** - https://logs.ops.markcheli.com
  - Log visualization and search
- **Daily Report** - https://report.ops.markcheli.com
  - Thermal-printer report generator (HTML preview + bearer-protected `/trigger`); prints daily at 05:00 ET to LAN printer at 192.168.1.147:9100
  - **Scheduled printing paused since 2026-11-23** (printer unplugged): `REPORT_TIMES=` is empty in `docker-compose.yml`, so nothing prints but the preview and `/trigger` keep working. To resume, set `REPORT_TIMES=05:00` again and run `docker compose -f docker-compose.yml -f docker-compose.prod.yml up -d daily-report`

**Infrastructure Services:**
- **NGINX** - Reverse proxy with SSL termination
  - Ports: 80 (HTTP), 443 (HTTPS), 25565 (Minecraft)
- **OpenSearch** - Log aggregation and search engine
- **Fluent Bit** - Log shipper (Docker logs → OpenSearch)
- **Node Exporter** - Host system metrics (CPU, memory, disk)
- **NGINX Exporter** - NGINX metrics for Prometheus
- **Seafile DB** - MariaDB database backend for Seafile
- **Seafile Redis** - Cache for Seafile 13 (`CACHE_PROVIDER=redis`)
- **Tallied DB** - PostgreSQL database backend for Tallied
- **Tasks DB** - PostgreSQL database backend for Tasks
- **Watchtower** - Automatic container updates for the Compose apps (monitors ghcr.io images; k3s apps use Argo CD Image Updater)

### Server Details
- **Host**: 83rr-poweredge
- **OS**: Ubuntu Server 24.04.3 LTS
- **User**: mcheli
- **Local IP**: 192.168.1.179
- **Public IP**: 173.48.155.66
- **Management**: Docker Compose (native) + k3s v1.37 with Argo CD (MCheli/homelab-k8s)

## Architecture

### Reverse Proxy
- **NGINX** with Cloudflare Origin Certificates and Let's Encrypt
- Configuration: `infrastructure/nginx/conf.d/production.conf`
- SSL Certificates:
  - Public services: Cloudflare Origin Certificates (15-year validity)
  - LAN services: Let's Encrypt wildcard (90-day, auto-renewal)

### SSL/TLS Configuration
- **Public Services** (*.markcheli.com):
  - Cloudflare Origin Certificates (valid until 2040)
  - Cloudflare SSL Mode: Full (Strict)
  - Automatic HTTPS redirects
- **LAN Services** (*.ops.markcheli.com):
  - Let's Encrypt wildcard certificates
  - Auto-renewal via cron (daily at 3:00 AM)
  - Cloudflare DNS-01 challenge

### Deployment Method
- **Docker Compose** for everything not yet moved: base config + production overrides, always `-f docker-compose.yml -f docker-compose.prod.yml` (or the Makefile)
- **k3s + Argo CD (GitOps)** for the moved apps: what is on `main` in MCheli/homelab-k8s is what runs
- **Pre-built Images** - App services pull from ghcr.io (built via GitHub Actions)
- **Auto-deploy** - Watchtower (Compose) and Argo CD Image Updater (k3s, zero-downtime rolling updates) follow the digest behind `:latest`

## Service Management

### Makefile Commands (Recommended)

```bash
# View all available commands
make help

# Start all services (production)
make up

# Stop all services
make down

# Restart all or specific service
make restart
make restart s=nginx

# Build services
make build
make build s=personal-website

# View logs
make logs
make logs s=grafana

# Check status and health
make status
make health
```

### Direct Docker Compose Commands

```bash
# Start all services
docker compose -f docker-compose.yml -f docker-compose.prod.yml up -d

# Stop all services
docker compose -f docker-compose.yml -f docker-compose.prod.yml down

# Restart a specific service
docker compose -f docker-compose.yml -f docker-compose.prod.yml restart <service_name>

# Rebuild and restart a service
docker compose -f docker-compose.yml -f docker-compose.prod.yml up -d --build <service_name>

# View logs
docker compose logs -f <service_name>

# Check service status
docker ps
docker compose ps
```

### NGINX Management

```bash
# Test configuration
make nginx-test

# Reload configuration (no downtime)
make nginx-reload

# View NGINX logs
make logs s=nginx
```

### SSL Certificate Renewal

**Cloudflare Certificates** (public services):
- No renewal required until 2040

**Let's Encrypt Certificates** (LAN services):
- Auto-renewal: Daily cron job at 3:00 AM
- Manual renewal: `bash scripts/renew-letsencrypt-certs.sh`
- Check renewal logs: `cat ~/letsencrypt/logs/renewal.log`

## Kubernetes (k3s)

k3s runs on the same host next to Docker (installed 2026-12-07; data in `/data/k3s`, NodePorts limited to 30000-32000 because Plex owns 32400). Install details, Argo CD access and how to remove k3s without touching Compose: `docs/runbook.md` in MCheli/homelab-k8s.

**kubectl** works for `mcheli` on the server (`KUBECONFIG=~/.kube/config` is exported in `~/.zshenv` and `~/.bashrc`; cron and the Makefile pass `--kubeconfig` explicitly). There is no kubectl access from outside the server.

```bash
make k8s-status            # Argo CD apps, Deployments, Postgres clusters
make k8s-logs a=tasks-demo # follow an app's logs (also in OpenSearch, container_name = app)
make k8s-restart a=tasks-demo
make k8s-psql a=tasks-demo # psql as postgres in the app's CloudNativePG database
make k8s-dump a=tasks-demo # run the nightly pg_dump now (→ /data/k3s-pg-dumps/tasks-demo/)
```

**Deploying**
- A new app image: CI pushes `:latest`, Argo CD Image Updater sees the new digest within about 2 minutes and Argo CD rolls the Deployment (new pod Ready before the old one stops). Nothing to do here; `make deploy` refuses moved apps.
- Config changes (env, resources, ports, new apps): a PR to MCheli/homelab-k8s; Argo CD applies `main` within 3 minutes (hard refresh: `kubectl -n argocd annotate application <app> argocd.argoproj.io/refresh=hard --overwrite`).
- Secrets: Kubernetes Secrets created on the server from this repo's `.env` (never in git); see `docs/app-pattern.md` in homelab-k8s.
- Argo CD UI: https://192.168.1.179:30443 (LAN only, self-signed).

**Rollback of a moved app to Compose**: `make k8s-rollback a=<app>` starts its Compose service from the `legacy-k8s-moved` profile (for a demo with a database, with the data as of its cutover); then point its backend in `infrastructure/nginx/conf.d/production.conf` back to the Compose upstream named in the comment above that line, and `make nginx-test && make nginx-reload`.

**Databases** in k3s use CloudNativePG, one cluster per app (`<app>-db`, Postgres 16). Each one passed a restore test before it moved (final dump with the app stopped, restore, identical row counts per table); the procedure and results are in `docs/postgres.md` in homelab-k8s.

**Alerts**: Grafana rules `hl-pod-restarting` and `hl-pod-not-ready` (kube-state-metrics) push to ntfy; Uptime Kuma still probes every public URL through nginx.

## Configuration Management

All service configurations are managed in the repository:

- `docker-compose.yml` - Base service definitions
- `docker-compose.prod.yml` - Production overrides
- `infrastructure/*/` - Service-specific configurations
- `.env` - Environment variables and secrets

### Adding a New Service

1. Edit `docker-compose.yml` to add service definition
2. Create service configuration in `infrastructure/<service>/`
3. Add NGINX server block to `infrastructure/nginx/conf.d/production.conf`
4. Deploy: `docker compose -f docker-compose.yml -f docker-compose.prod.yml up -d <service>`
5. Test endpoint and verify health
6. Commit changes to git

## Environment Variables

Required variables in `.env`:
```bash
# Cloudflare (for Let's Encrypt DNS-01 challenge)
CLOUDFLARE_API_TOKEN=your_api_token_here

# Infrastructure
INFRASTRUCTURE_ENV=production

# Optional: API keys for services
OPENWEATHER_API_KEY=your_openweather_key
```

## Monitoring & Health Checks

### Metrics Stack
- **Grafana Dashboard** (k3s): https://dashboard.ops.markcheli.com
  - Pre-configured Prometheus datasource
  - 7 provisioned dashboards and 12 alert rules, defined in MCheli/homelab-k8s `apps/grafana/`
  - Login: admin / `GRAFANA_ADMIN_PASSWORD` in `.env`
- **Prometheus** (k3s): https://prometheus.ops.markcheli.com
  - 30-day metric retention
  - Scrapes: cAdvisor and NGINX Exporter (Docker, at `172.24.0.1`), Node Exporter and kube-state-metrics (in-cluster)
- **cAdvisor** (Docker): https://cadvisor.ops.markcheli.com
  - Real-time container resource metrics
- **Node Exporter** (k3s DaemonSet): Host system metrics (CPU, memory, disk, network) and the cron jobs' textfile metrics
- **NGINX Exporter** (Docker): NGINX connections and request metrics

### Logging Stack
- **Fluent Bit** (Docker): Log shipper collecting from all Docker containers, Docker events and k3s pods (`/var/log/containers`; a moved app keeps its Compose `container_name`)
  - Ships to OpenSearch (NodePort 30162) with daily index rotation
- **OpenSearch** (k3s): Centralized log storage and search, plus the log-based alert monitors
- **OpenSearch Dashboards** (k3s): https://logs.ops.markcheli.com
  - Log visualization and search
  - Daily indices: `logs-homelab-YYYY.MM.DD`

## Security

- **SSL Everywhere**: All services use HTTPS
- **LAN Restrictions**: Admin interfaces restricted to 192.168.1.0/24
- **Cloudflare Protection**: Public services proxied through Cloudflare
- **Container Security**: Non-root users, isolated networks (Compose internal networks; NetworkPolicies in k3s, e.g. each demo app reaches only its own database)
- **Automatic Updates**: Security patches via Docker image updates

## Development

See `CLAUDE.md` for detailed development instructions and infrastructure management policies.

### Python Virtual Environment

Always use the virtual environment for Python scripts:
```bash
source venv/bin/activate
python scripts/<script_name>.py
```

### Git Workflow

```bash
# Make changes to configuration
# Test deployment (on the server: production files, never the dev override)
docker compose -f docker-compose.yml -f docker-compose.prod.yml config -q
docker compose -f docker-compose.yml -f docker-compose.prod.yml up -d

# Commit changes
git add .
git commit -m "feat: description of change"
git push
```

## Troubleshooting

### Service Won't Start
```bash
# Check logs
docker compose logs <service_name>

# Check Docker status
systemctl status docker

# Verify configuration
docker compose config

# Check resources
df -h
free -h
```

### NGINX Routing Issues
```bash
# Test configuration
docker compose exec nginx nginx -t

# Check routing logs
docker compose logs nginx | grep <service>

# Reload configuration
docker compose exec nginx nginx -s reload
```

### SSL Certificate Issues

**Public Services:**
```bash
# Verify certificates in place
ls -la infrastructure/nginx/certs/wildcard-markcheli.*

# Check Cloudflare dashboard SSL mode (should be "Full (Strict)")
```

**LAN Services:**
```bash
# Check renewal logs
cat ~/letsencrypt/logs/renewal.log

# Test manual renewal
bash scripts/renew-letsencrypt-certs.sh

# Verify certificates
ls -la infrastructure/nginx/certs/letsencrypt-ops-markcheli.*
```

### Network Issues
```bash
# Check Docker networks
docker network ls
docker network inspect infrastructure

# Test connectivity between containers
docker exec <container1> ping <container2>
```

## Documentation

### Project Documentation
- **CLAUDE.md** - Comprehensive infrastructure management guide for Claude Code
- **docs/DEPLOYMENT_STATUS.md** - Current deployment status and service health
- **Makefile** - Run `make help` for all available commands

### Infrastructure Documentation
- **infrastructure/nginx/README.md** - NGINX reverse proxy configuration
- **infrastructure/monitoring/README.md** - Prometheus/Grafana monitoring setup
- **infrastructure/fluent-bit/README.md** - Fluent Bit log shipping configuration
- **scripts/README.md** - Python script documentation

## Support & Maintenance

- **Health Checks**: All services include Docker health checks
- **Auto-Restart**: Services restart automatically on failure
- **Log Rotation**: Configured for all services
- **Certificate Renewal**: Automatic for Let's Encrypt certificates

---

Built with ❤️ by Mark Cheli | Powered by Docker, NGINX, and Cloudflare
