# 83RR PowerEdge Homelab Infrastructure

Homelab on a Dell PowerEdge R630 (Ubuntu Server 24.04): a single-node **k3s** cluster deployed by **Argo CD** (GitOps), an NGINX edge with Cloudflare in front, CloudNativePG databases, and a Prometheus/Grafana/OpenSearch monitoring stack that pushes alerts to the phone through ntfy.

Until December 2026 everything ran in Docker Compose. Over one day (2026-12-07/08, in eight phases) every service moved to k3s, one app at a time, each with a restore test and a rollback path. Docker now runs nothing.

## Where things live

| What | Where |
|---|---|
| Kubernetes manifests (every app, the edge's vhosts, Grafana dashboards and alert rules, Prometheus scrape config) | **MCheli/homelab-k8s** (private): `apps/<app>/`, one Argo CD Application per app in `argocd/applications/`. What is on its `main` is what runs. |
| Host config the cluster doesn't own: crontab, backups, UPS shutdown, fail2ban, firewall guards, sysctl, Let's Encrypt renewal, Home Assistant jobs | **this repo**: `infrastructure/` (install scripts with a header each) and `scripts/` |
| Images built on the server (the edge nginx) | this repo (`infrastructure/nginx/Dockerfile.edge`), pushed to a local registry with `make k8s-image` |
| OpenSearch index template, ingest pipeline, alert monitors and saved dashboards | this repo, `infrastructure/opensearch/` (applied to the cluster by its scripts) |
| App images (`ghcr.io/mcheli/*`) | each app's own repo; Argo CD Image Updater rolls a new `:latest` within ~2 minutes |
| Secrets | Kubernetes Secrets made on the server from `.env` (gitignored; `.env.example` lists the names), never in git |
| Old Compose definitions | `docker-compose.yml` + `docker-compose.prod.yml` (profile `legacy-k8s-moved`); unused: the containers, images and volumes were deleted on 2026-12-16 (Tasks #290) |

## The cluster

- **k3s** v1.37, single node, data in `/data/k3s`; Traefik and ServiceLB off; NodePorts limited to 30000-32000 (Plex owns 32400).
- **Argo CD** (app-of-apps `root`) syncs MCheli/homelab-k8s; UI at `argocd.ops.markcheli.com` (LAN only; NodePort 30443 as a fallback). Never `kubectl apply/edit` an object Argo CD manages: self-heal reverts it.
- **Edge**: the same nginx and vhosts as before, as a k3s Deployment on hostPorts 80/443 (namespace `edge`); a reloader sidecar runs `nginx -t` and reloads when its ConfigMaps or TLS Secrets change.
- **Databases**: CloudNativePG, one Postgres cluster per app (`<app>-db`), dumped nightly to `/data/k3s-pg-dumps/<app>/`. Seafile keeps MariaDB (a Deployment on a PVC).
- **Storage**: local-path PVCs under `/data/k3s/storage`; big host folders (Seafile's data, Plex media, the AI Context vaults, OpenClaw's state) are mounted in place as hostPath volumes.
- **Local registry** on 127.0.0.1:5000 for the images built on the server (no cost, no root).

### Services

| App | URL | Namespace |
|---|---|---|
| Personal website (Nuxt) + Flask API | https://www.markcheli.com, https://flask.markcheli.com | `personal-website`, `flask-api` |
| Tasks (also the claude.ai Tasks connector at `/mcp`) | https://tasks.markcheli.com | `tasks` |
| Cookbook | https://cookbook.markcheli.com | `cookbook` |
| Tallied (finance; its Postgres is public on 5432 on purpose, guarded by fail2ban) | https://money.markcheli.com | `tallied` |
| Public demos (read-only made-up data, reseeded nightly) | https://tasks-demo.markcheli.com, https://cookbook-demo.markcheli.com, https://money-demo.markcheli.com | `*-demo` |
| Seafile (file sync) | https://files.markcheli.com | `seafile` |
| Plex | https://videos.markcheli.com | `plex` (hostNetwork) |
| Knowledge (AI Context notes reader/editor) | https://knowledge.markcheli.com | `knowledge` |
| Knowledge demo (a made-up vault visitors may edit, reset nightly) | https://knowledge-demo.markcheli.com | `knowledge-demo` |
| Architecture page: how this server is built, deployed, backed up, watched and secured | https://server.markcheli.com | `server-site` |
| claude.ai connectors, one per app (directory at https://mcp.markcheli.com): Notes, 83RR control, iMessage, Session dispatch (Mac mini sessions) | https://knowledge.markcheli.com/mcp, https://control.markcheli.com/mcp, https://imessage.markcheli.com/mcp, https://dispatch.markcheli.com/mcp | `knowledge`, `control-page`, `imessage-mcp`, `session-dispatch`, `mcp-directory` |
| basic-memory (notes MCP) | `memory.ops.markcheli.com/mcp` (LAN, Mac mini only) | `basic-memory` |
| house-transcriber (indoor camera speech → notes vault; outbound only) | - | `house-transcriber` |
| ntfy (alerts to the phone) | https://ntfy.markcheli.com | `ntfy` |
| Uptime Kuma (status page) | https://status.markcheli.com | `uptime-kuma` |
| Minecraft, ARK: Survival Ascended | minecraft.markcheli.com:25565, 7777/udp | `minecraft`, `asa` |
| Home Assistant (own box; the edge proxies it) | https://home.markcheli.com | - |
| Grafana, Prometheus, OpenSearch + Dashboards | `dashboard.ops`, `prometheus.ops`, `opensearch.ops`, `logs.ops.markcheli.com` (LAN) | `grafana`, `prometheus`, `opensearch`, `opensearch-dashboards` |
| Dependency-Track (CVE tracking of every running image) | `deptrack.ops.markcheli.com` (LAN) | `deptrack` |
| daily-report, energy-monitor panel tool, OpenClaw | `report.ops`, `energy.ops`, `openclaw.ops.markcheli.com` (LAN) | `daily-report`, `energy-monitor`, `openclaw` |
| 83rr control: status page for the cluster, with audited Sync/Restart/Roll back for Mark (a separate action service holds the write rights) | UI `server.ops.markcheli.com` (LAN); MCP connector https://control.markcheli.com/mcp | `control-page` |

`*.ops.markcheli.com` names resolve to the LAN address and every `*.ops` vhost allows only 192.168.1.0/24. NodePorts and port numbers per app: `docs/ports.md` in homelab-k8s.

## Operating it

Run these on the server (`ssh 83rr-poweredge`, then `cd ~/83rr-poweredge`); `kubectl` works there for `mcheli` (no kubectl access from outside the server).

```bash
make status                 # anything not Synced/Healthy, pods not Running, disk, memory
make health                 # public URLs, workloads, monitoring endpoints, Prometheus targets
make test                   # the full infrastructure test
make k8s-status             # Argo CD apps, Deployments, Postgres clusters
make k8s-logs a=tasks       # follow an app's logs (also in OpenSearch: scripts/logq.sh)
make k8s-restart a=tasks    # rolling restart
make k8s-psql a=tasks       # psql in the app's CloudNativePG database
make k8s-dump a=tasks       # run the nightly dump now
```

**Deploying**
- New app image: push to the app repo; CI publishes `:latest`, Argo CD Image Updater rolls it within ~2 minutes (new pod Ready before the old one stops). `make deploy-tasks` / `make deploy-cookbook` add a DB backup and checks.
- Config change (env, resources, vhosts, alert rules, a new app): a PR to MCheli/homelab-k8s; Argo CD applies `main` within 3 minutes.
- Server-built image: `make k8s-image i=nginx-edge`, then bump `newTag` in homelab-k8s.
- Third-party images are pinned by digest in homelab-k8s and bumped deliberately.

**Backups**: `scripts/backup.sh` runs nightly (02:00 UTC) to the Synology NAS: the CNPG dumps, every PVC that holds state, Seafile's data, the AI Context vaults and the host config; `scripts/offsite-backup.sh` sends an encrypted restic copy to Cloudflare R2 at 05:00 UTC. A failed or missing run alerts through ntfy. What is covered and how to restore: [docs/BACKUP_RESTORE.md](docs/BACKUP_RESTORE.md), [docs/offsite-backup.md](docs/offsite-backup.md).

**Rollback to Compose**: retired on 2026-12-16, when the old Compose containers, images and volumes were deleted (Tasks #290); `make k8s-rollback` refuses to run. Roll back inside k3s (Argo CD history, a revert PR in homelab-k8s) or restore from the backups.

**Alerts**: Grafana rules (targets down, disk, memory, pods restarting or not Ready, stale backup, certificate expiry, UPS on battery), OpenSearch log monitors, Uptime Kuma probes and the cron wrapper all push to ntfy. [docs/OBSERVABILITY.md](docs/OBSERVABILITY.md).

## TLS and DNS

- Public sites: Cloudflare proxy in "Full (Strict)" mode with a Cloudflare Origin certificate (valid to 2040).
- `*.ops.markcheli.com` and `status.markcheli.com`: Let's Encrypt via Cloudflare DNS-01, renewed daily by `scripts/renew-letsencrypt-certs.sh`, which also refreshes the edge's TLS Secrets ([docs/LETSENCRYPT_LOCAL_SSL.md](docs/LETSENCRYPT_LOCAL_SSL.md)).
- DNS at Cloudflare; `scripts/cloudflare_dns_manager.py` adds LAN-only `*.ops` records, and `scripts/cloudflare-ddns.py` (cron, every 5 minutes) keeps the public A records on the home's dynamic public address.

## Repository layout

```
├── infrastructure/
│   ├── cron/              # The server crontab (source of truth)
│   ├── fail2ban/          # sshd + postgresql-tallied jails (bans before kube-proxy's DNAT)
│   ├── nut/               # UPS shutdown and power restore
│   ├── nodeport-guard/    # Firewall guard for NodePorts and pod addresses
│   ├── opensearch/        # Index template, pipeline, ISM, alert monitors, saved objects
│   ├── homelab-mcp/       # README only: the retired 83RR connector and where its tools went
│   ├── ai-context/        # AI Context vault notes, basic-memory rollback (Obsidian Sync retired 2026-12-09)
│   ├── nginx/             # Edge image (Dockerfile.edge); the Compose nginx rollback copy
│   ├── asa/ openclaw/     # Read in place by their pods (ARK's config template; OpenClaw's gitignored state)
│   ├── sudoers/ sysctl/ systemd/ logrotate/ offsite-backup/ dependency-track/ ...
│   └── monitoring/ fluent-bit/ minecraft/   # Compose-era config, rollback copies (live config is in homelab-k8s)
├── scripts/               # Backups, cron jobs, deploy helpers, rollback, tests (scripts/README.md)
├── docs/                  # Runbooks: backup/restore, observability, security plan, upgrades
├── docker-compose*.yml    # Rollback definitions only (profile legacy-k8s-moved)
├── Makefile               # make help
└── CLAUDE.md              # How agents operate this server
```

## Development

Python scripts use the venv at `./venv` (cron and the scripts run `venv/bin/python`). Set it up with `make setup` (with uv: `uv sync --frozen` into `./venv` from `uv.lock`; without uv, as on the server: `python3 -m venv venv` and `venv/bin/pip install -r requirements.txt`, which `make lock` generates from `uv.lock`). Dependencies live in `pyproject.toml` (Python 3.12, the server's system python3); after changing one run `make lock` and commit `uv.lock` and `requirements.txt` together (`make check-lock` confirms they match). `make test-unit` runs the host scripts' unit tests; `make test` is the live infrastructure test. Changes go through pull requests; CI (`.github/workflows/ci.yml`: `make check-lock` and `make test-unit` on ubuntu-latest) and CodeQL must pass before merging. Agent instructions: [CLAUDE.md](CLAUDE.md).

## Related

- **MCheli/homelab-k8s** (private): the Kubernetes manifests Argo CD deploys; this repo holds what runs on the host around them.
- [MCheli/server-site](https://github.com/MCheli/server-site): the public write-up of this server at https://server.markcheli.com.
- [MCheli/83rr-control](https://github.com/MCheli/83rr-control): the control page and its claude.ai connector (`control-page` above).
- [MCheli/knowledge](https://github.com/MCheli/knowledge): the notes reader/editor and its demo; every edit is saved through the basic-memory service on this server.
- [MCheli/energy-monitor](https://github.com/MCheli/energy-monitor): the panel tool behind `energy.ops` (image `panel-tool`).

---

Built by [Mark Cheli](https://www.markcheli.com/projects#homelab).
