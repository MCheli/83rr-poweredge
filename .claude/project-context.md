# Homelab Infrastructure Context

Short orientation for agents. `CLAUDE.md` at the repo root is authoritative (commands, services,
rules); `README.md` is the overview. This file follows them as of 2026-12-07 (k3s move, phase 9).

## System Architecture

### Server Details
- **Host**: Dell PowerEdge R630, Ubuntu Server 24.04 LTS, hostname `83rr-poweredge`, clock in UTC
- **Local IP**: 192.168.1.179 (ssh alias `83rr-poweredge`, user `mcheli`)
- **Public IP**: dynamic (the home connection); `scripts/cloudflare-ddns.py` keeps the public Cloudflare A records on it (Cloudflare proxies the public sites)
- **Platform**: single-node **k3s** v1.37 (own containerd, data in `/data/k3s`), deployed by **Argo CD**
- **Docker**: installed but runs **no app**; it builds the server-built images and runs one-off jobs
  (restic). The Compose leftovers (containers, images, volumes) were deleted 2026-12-16 (Tasks #290);
  `image-cleanup.timer` (host-apply) removes unused Docker and containerd images weekly.
- **sudo / agent access**: the `claude-agent` login (k3s agent pods, `ssh r630`) has **full
  passwordless sudo** on the R630, kept by Mark's decision 2026-12-16 (Tasks #436/#448), defined in
  host-apply (`managed/sudoers.d/claude-agent`, `claude-agent-account.service`); every sudo command
  is logged to `/var/log/sudo-claude-agent.log`. You have root there: **be careful with destructive
  commands** (check what they touch, dry-run first, the NEVER rules still apply) and put lasting root
  changes into host-apply by PR. `mcheli` (Mac mini sessions) has no passwordless sudo beyond the
  narrow rules (backup, apt-get update/upgrade, ufw status, fail2ban status).

### Where things live
- **Kubernetes manifests**: private GitOps repo **MCheli/homelab-k8s** (`apps/<app>/`, one Argo CD
  Application per app in `argocd/applications/`, app-of-apps `root`). What is on its `main` runs.
- **This repo**: host config (cron, backups, UPS, fail2ban, firewall guards, sysctl, sudoers, Let's
  Encrypt renewal, Home Assistant jobs), OpenSearch config, sources of the server-built images, tests,
  and the Compose rollback copies.
- **Secrets**: Kubernetes Secrets created on the server from this repo's `.env` (gitignored).

### Network Setup
- **Primary Domain**: markcheli.com, DNS at Cloudflare
- **Public Services**: `*.markcheli.com`, Cloudflare proxied ("Full (Strict)"), Cloudflare Origin
  certificate (valid to 2040)
- **LAN Services**: `*.ops.markcheli.com` → 192.168.1.179 (DNS-only), Let's Encrypt via DNS-01,
  renewed daily; every `*.ops` vhost carries `allow 192.168.1.0/24; deny all;`
- **Argo CD UI**: https://192.168.1.179:30443 (LAN only, self-signed)

## Cluster Building Blocks

- **Edge**: nginx as Deployment `edge/nginx` on hostPorts 80/443, containers `nginx`, `reloader`
  (runs `nginx -t` and reloads on ConfigMap/Secret changes, logs `RELOAD REFUSED` on a bad config)
  and `nginx-exporter`. Vhosts live in homelab-k8s `apps/edge/conf.d/production.conf`; certificates
  are TLS Secrets `wildcard-markcheli`, `letsencrypt-ops-markcheli`, `letsencrypt-status`.
- **Databases**: CloudNativePG, one Postgres cluster per app (`<app>-db`, Postgres 16; Dependency-Track
  17); nightly dump CronJob `<app>-db-dump` at 01:30 UTC → `/data/k3s-pg-dumps/<app>/`. Seafile keeps
  MariaDB as a Deployment on PVC `seafile-db-data`.
- **Storage**: local-path PVCs under `/data/k3s/storage/pvc-<uid>_<ns>_<pvc>`; hostPath in place for
  `/storage/seafile`, `/storage/media` (Plex, read-only), `/data/ai-context/{notes,raw}`, OpenClaw's
  state and ARK's config template.
- **Images**: `ghcr.io/mcheli/*` apps are rolled by **Argo CD Image Updater** (follows the digest
  behind `:latest`; Watchtower is retired). Third-party images are pinned by digest in homelab-k8s.
  Server-built images (homelab-mcp, obsidian-headless, nginx-edge) go to the local registry on
  127.0.0.1:5000 via `make k8s-image i=<name>`.
- **Namespaces**: one per app, named after the old Compose container (`tasks`, `cookbook`, `seafile`,
  `edge`, ...); NodePorts 30000-32000 (list: homelab-k8s `docs/ports.md`).
- **Observability**: Prometheus (NodePort 30160), Grafana (30161), OpenSearch (30162) + Dashboards,
  Fluent Bit DaemonSet, kube-state-metrics, node-exporter; alerts go to ntfy (topic `homelab`).

## Important Paths

### On Server (83rr-poweredge)
```
/home/mcheli/83rr-poweredge/            # this repo (shared checkout: never reset files others edit)
├── CLAUDE.md, README.md, Makefile      # source of truth for operating the cluster
├── docker-compose.yml, docker-compose.prod.yml   # rollback definitions only (profile legacy-k8s-moved)
├── infrastructure/                     # host config, OpenSearch config, image sources, rollback copies
├── scripts/                            # backups, cron jobs, deploy helpers, rollback, tests
├── logs/                               # backup.log, offsite-backup.log, textfile/ (cron metrics)
└── .env                                # secrets (gitignored), source of the k8s Secrets

/home/mcheli/.kube/config               # kubectl for mcheli (cluster-admin; cert expires 2027-12-07)
/home/mcheli/letsencrypt/               # certbot config, work and logs (renewal.log)
/data/k3s/                              # k3s data: storage/ (PVCs), agent/ (containerd images)
/data/k3s-pg-dumps/<app>/               # nightly CNPG dumps
/data/ai-context/{notes,raw}            # AI Context vaults (basic-memory, Obsidian Sync)
/storage/                               # RAID 5: Seafile data, Plex media
/mnt/nas/83rr-backup/                   # nightly backup target (Synology)
```

## Deployment Method
- **App code**: merge in the app repo; CI pushes `:latest`; Image Updater rolls it within ~2 minutes.
- **Config** (env, resources, vhosts, alert rules, a new app): a PR to MCheli/homelab-k8s; Argo CD
  applies `main` within 3 minutes. Never `kubectl apply/edit/patch` what Argo CD manages (self-heal
  reverts it).
- **Host config**: edit here, merge with `~/.local/bin/gh-safe-merge MCheli/83rr-poweredge <PR> --squash`,
  `git pull --ff-only` in the server checkout, then the component's install script (root: a `claude-agent` session or Mark) or
  `crontab` (diff with `crontab -l` first).
- **Compose**: no rollback any more; its containers, images and volumes were deleted 2026-12-16
  (Tasks #290) and `make k8s-rollback` refuses to run. Roll back inside k3s (Argo CD history,
  a revert PR in homelab-k8s) or restore from the backups (`docs/BACKUP_RESTORE.md`).

## Common Tasks (on the server, in ~/83rr-poweredge)

```bash
make status                  # Argo CD apps not Synced/Healthy, pods not Running, disk, memory
make health                  # public URLs, workloads, Prometheus/Grafana/OpenSearch, targets
make test                    # scripts/test_infrastructure.py
make k8s-status              # Argo CD apps, Deployments, Postgres clusters
make k8s-logs a=APP [d=DEP]  # follow logs (also in OpenSearch: scripts/logq.sh errors 6)
make k8s-restart a=APP       # rolling restart of the namespace's Deployments
make k8s-psql a=APP          # psql in the app's CNPG database
make k8s-dump a=APP          # run the nightly pg_dump job now
make nginx-test / nginx-reload   # in the edge pod (the reloader does this by itself)
```
From the Mac mini: `ssh 83rr-poweredge 'kubectl ...'` (the k3s API is not reachable from the LAN).

## SSL Certificate Management

| Certificate | Used by | Issuer | Renewal |
|---|---|---|---|
| `wildcard-markcheli` | every public vhost | Cloudflare Origin CA, to 2040 | by hand: new cert, replace files in `infrastructure/nginx/certs/`, recreate the TLS Secret (`CLAUDE.md`) |
| `letsencrypt-ops-markcheli` | every `*.ops` vhost | Let's Encrypt, 90 days | `scripts/renew-letsencrypt-certs.sh`, cron 03:00 UTC; also refreshes the edge's TLS Secrets |
| `letsencrypt-status` | status.markcheli.com | Let's Encrypt, 90 days | same job |

Grafana rule `hl-cert-expiry` alerts under 14 days.

## Backups
- `scripts/backup.sh`, 02:00 UTC → NAS: CNPG dumps (fails if one is 26 h old), Seafile's MariaDB,
  every stateful PVC (`K3S_VOLUMES`), Seafile data, `/data/ai-context`, host config.
- `scripts/offsite-backup.sh`, 05:00 UTC → restic, encrypted, Cloudflare R2.
- A failed or missing run alerts through ntfy. Details: `docs/BACKUP_RESTORE.md`, `docs/offsite-backup.md`.

## Emergency Procedures

### App down
1. `kubectl -n APP get pods -o wide` and `kubectl -n APP describe pod POD` (events: image pull, probes, OOMKilled)
2. `make k8s-logs a=APP` (or `kubectl -n APP logs deploy/APP --previous`)
3. `kubectl -n argocd get application APP` (Synced/Healthy?) and the app's NodePort directly
4. `make k8s-restart a=APP` (open a Kuma maintenance window first for a planned stop)

### Edge not routing
1. `make nginx-test`; `make k8s-logs a=edge d=nginx` (container `reloader`: `RELOAD REFUSED`)
2. The vhost in homelab-k8s `apps/edge/conf.d/production.conf`, fixed by PR
3. An edge pod restart is a few seconds without any site (hostPorts allow one pod at a time)

### SSL certificate problems
1. `tail ~/letsencrypt/logs/renewal.log`; rerun `scripts/renew-letsencrypt-certs.sh`
2. `kubectl -n edge get secret letsencrypt-ops-markcheli` (existence only; never print Secret data)

### Cannot connect
1. `ping 192.168.1.179`; `ssh 83rr-poweredge 'kubectl get nodes'`
2. `make status`; after a power cut: `docs/POST_REBOOT_CHECKLIST.md`
