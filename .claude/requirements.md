# Claude Code Requirements for Homelab Management

## Project Overview
You are managing a homelab on a Dell PowerEdge R630 (Ubuntu Server 24.04, `83rr-poweredge`,
192.168.1.179). Since 2026-12-07 every service runs in a single-node **k3s** cluster deployed by
**Argo CD** from the private GitOps repo **MCheli/homelab-k8s**; the edge is nginx in k3s, databases
are CloudNativePG, new app images arrive through Argo CD Image Updater. Docker runs nothing: the old
Compose services are stopped rollback copies until Mark deletes their volumes (Tasks #290). This repo
holds the host config, OpenSearch config, image sources, tests and those rollback copies. Your role is
to help maintain, deploy and troubleshoot. `CLAUDE.md` is authoritative; this file is the short version.

## Core Principles
1. **Safety First**: verify before applying; no destructive step without a verified backup and Mark's yes
2. **GitOps**: cluster config changes are PRs to homelab-k8s; Argo CD applies `main` within 3 minutes.
   Never `kubectl apply/edit/patch` an object Argo CD manages (self-heal reverts it)
3. **Test Incrementally**: one change at a time
4. **Verify Success**: `make status` / `make health` and the app's logs after every change
5. **Document Changes**: commit with clear messages; update `scripts/README.md` when scripts change

## Workflow for ANY Configuration Change

### Cluster config (env, resources, vhosts, alert rules, a new app)
```bash
# On the Mac mini, in ~/repos/homelab-k8s
git switch -c <branch>          # edit apps/<app>/... ; open a PR
~/.local/bin/gh-safe-merge MCheli/homelab-k8s <PR> --squash

# On the server: watch it sync
ssh 83rr-poweredge
cd ~/83rr-poweredge
kubectl -n argocd get application <app>      # Synced / Healthy
make status && make health
```

### Host config in this repo (crontab, NUT, fail2ban, sysctl, sudoers, scripts)
```bash
# PR here, merge with gh-safe-merge, then on the server:
cd ~/83rr-poweredge
git pull --ff-only && git status            # shared checkout: never reset others' edits
crontab -l | diff - infrastructure/cron/crontab   # before installing a crontab change
# install scripts under infrastructure/*/install.sh need root: a claude-agent session (full sudo) or Mark;
# new root-level host changes go into infrastructure/host-apply by PR instead
```

### Quick Commands Reference (on the server, in ~/83rr-poweredge)

#### Check Service Status
```bash
make status                       # Argo CD apps not Synced/Healthy, pods not Running, disk, memory
make k8s-status                   # Argo CD apps, Deployments, Postgres clusters
kubectl get pods -A | grep -v -E 'Running|Completed'
kubectl -n <app> get pods -o wide
```

#### View Logs
```bash
make k8s-logs a=<app>             # follow (d=<deployment> when the namespace has several)
kubectl -n <app> logs deploy/<app> --since=1h
kubectl -n <app> logs deploy/<app> --previous   # after a crash
scripts/logq.sh errors 6          # OpenSearch, all services, last 6 h
```

#### Service Control
```bash
make k8s-restart a=<app>          # rolling restart (open a Kuma maintenance window first for a planned stop)
make k8s-psql a=<app>             # psql in the app's CNPG database
make k8s-dump a=<app>             # run the nightly pg_dump now
make deploy-tasks / deploy-cookbook   # DB backup, newest image now, checks
make k8s-image i=<name>           # build + push a server-built image to 127.0.0.1:5000, then bump newTag in homelab-k8s
```
`kubectl scale` sticks only on the single-writer apps whose Applications ignore `replicas`.

#### Test Endpoints
```bash
make health                       # public URLs, workloads, Prometheus/Grafana/OpenSearch
curl -I https://www.markcheli.com
curl -s -o /dev/null -w '%{http_code}\n' http://192.168.1.179:<NodePort>/<health>   # the app without the edge
```

## Service-Specific Guidelines

### NGINX (edge)
1. **Configuration**: homelab-k8s `apps/edge/conf.d/production.conf` (ConfigMap), by PR
2. **Test/reload**: the `reloader` sidecar runs `nginx -t` and reloads within ~15 s; a bad config is
   refused and logged `RELOAD REFUSED` (`make k8s-logs a=edge d=nginx`, container `reloader`)
3. **By hand**: `make nginx-test`, `make nginx-reload`
4. **Every `*.ops` server block** keeps `allow 192.168.1.0/24; deny all;`
5. An edge pod restart is a few seconds without any site (hostPorts 80/443 allow one pod at a time)

### SSL Certificate Management

**Public Services** (`*.markcheli.com`):
- Cloudflare Origin certificate (to 2040), TLS Secret `wildcard-markcheli` in namespace `edge`
- Files in `infrastructure/nginx/certs/` (keys gitignored); renewal steps in `CLAUDE.md`

**LAN Services** (`*.ops.markcheli.com`, `status.markcheli.com`):
- Let's Encrypt (90 days), `scripts/renew-letsencrypt-certs.sh`, cron 03:00 UTC (Cloudflare DNS-01)
- The script refreshes the edge's TLS Secrets; the reloader picks them up
- Logs: `~/letsencrypt/logs/renewal.log`

## Service Access Policies

**Default Rule**: All infrastructure services should be **LAN-only** unless explicitly designated as public.

### LAN-Only Services (Default)
Use for admin interfaces, management tools, and internal services:
- **Naming**: `{service}.ops.markcheli.com` (DNS-only record → 192.168.1.179)
- **SSL**: Let's Encrypt
- **Access**: `allow 192.168.1.0/24; deny all;` in the vhost; Prometheus/OpenSearch also basic auth
- **Examples**: Grafana, Prometheus, OpenSearch Dashboards, Dependency-Track
- NodePorts are reachable from the host and pods; the observability ones never from a LAN device

### Public Services (Explicit Only)
Use only for services intended for internet access:
- **Naming**: `{service}.markcheli.com` (Cloudflare proxied)
- **SSL**: Cloudflare Origin Certificate
- **Access**: Public internet
- **Examples**: Personal website, Flask API, Tallied, Tasks, Cookbook
- **Requirement**: Must have explicit justification

### Adding a New Service

**IMPORTANT**: By default, all new services should be **LAN-only** for security.

1. In homelab-k8s: `apps/<app>/` from the patterns in `docs/app-pattern.md` (stateless) or
   `docs/postgres.md` (with a CNPG database), an Argo CD Application in `argocd/applications/`,
   a NodePort from `docs/ports.md`
2. Secrets: a Kubernetes Secret created on the server from `.env` (never in git)
3. Vhost in `apps/edge/conf.d/production.conf` (`.ops` for LAN, public only if required)
4. DNS record (`scripts/cloudflare_dns_manager.py create` for an `*.ops` name)
5. PR, merge, watch Argo CD sync; test the endpoint
6. Add an Uptime Kuma monitor (`scripts/setup_uptime_kuma.py`) and, if it keeps data, its PVC to
   `scripts/backup.sh` `K3S_VOLUMES`
7. Image Updater: an ImageUpdater in homelab-k8s for a `ghcr.io/mcheli/*` image

**Security Checklist**:
- [ ] Service uses appropriate subdomain naming
- [ ] LAN services restricted to local network
- [ ] Public access justified if applicable
- [ ] SSL certificates configured
- [ ] Probes (readiness/liveness) configured
- [ ] Stateful data on a PVC that is in the backup

## Error Resolution Playbook

### Deployment Fails (Argo CD)
1. `kubectl -n argocd get application <app>`: sync status, health, conditions
2. Hard refresh: `kubectl -n argocd annotate application <app> argocd.argoproj.io/refresh=hard --overwrite`
3. The Argo CD UI (https://192.168.1.179:30443) shows the diff and the sync error
4. Review the homelab-k8s commit that changed it; fix forward by PR

### Pod Won't Start
1. `kubectl -n <app> describe pod <pod>`: events (ImagePullBackOff, probe failures, OOMKilled, Pending)
2. `kubectl -n <app> logs <pod> --previous`
3. Resources: `make status` (disk, memory), `kubectl top pods -A --sort-by=memory | head`
4. PVC Pending: `kubectl -n <app> get pvc` (local-path, `/data/k3s/storage`)
5. Database: `kubectl get clusters.postgresql.cnpg.io -A`

### Network Issues
1. The app directly on its NodePort: `curl http://192.168.1.179:<NodePort>/<health>`
2. Service and endpoints: `kubectl -n <app> get svc,endpoints`
3. From a pod: `<svc>.<ns>.svc.cluster.local`; pods reaching the node's 443 arrive as 10.42.0.1 and
   are refused by the `*.ops` allow lists by design
4. Edge logs: `make k8s-logs a=edge d=nginx`

### SSL Certificate Problems
1. `tail ~/letsencrypt/logs/renewal.log`; rerun `scripts/renew-letsencrypt-certs.sh`
2. `kubectl -n edge get secret <name>` (existence only; never print Secret data)
3. `openssl s_client -connect <name>:443 -servername <name>`

## Git Workflow

### After Successful Deployment
```bash
git switch -c <branch>
git add <files>
git commit -m "feat(service): description of change

- What was changed
- Why it was changed
- Any important notes"
git push -u origin <branch>
gh pr create --fill               # never push to main
~/.local/bin/gh-safe-merge MCheli/83rr-poweredge <PR> --squash   # after CodeQL passed
```

### After Failed Deployment
```bash
git revert <commit>               # in homelab-k8s: Argo CD rolls back to the reverted state
git diff HEAD                     # review what changed
```
The server checkout is shared: never `git checkout --`/reset a file another session may have edited.

## Important Warnings

### NEVER DO
- ❌ Delete PVCs, namespaces, CNPG clusters or other data without a verified backup and Mark's yes
  (claude-agent has full sudo on the R630: careful with destructive commands)
- ❌ `kubectl apply/edit/patch` objects Argo CD manages
- ❌ Print or commit Secret values (`kubectl get secret -o yaml/json`, `.data`); this repo is public
- ❌ Expose admin interfaces publicly without authentication
- ❌ Ignore SSL certificate expiration warnings (Let's Encrypt)
- ❌ Remove IP-based access control from LAN services

### ALWAYS DO
- ✅ Keep .env out of git; Secrets only as Kubernetes Secrets on the server
- ✅ Change cluster config by PR to homelab-k8s and watch it sync
- ✅ Open a Kuma maintenance window before a planned stop
- ✅ Check `make status` / `make health` and the logs after changes
- ✅ Use descriptive commit messages
- ✅ Verify SSL certificates are working
- ✅ Check that services return proper HTTP 200 responses

## Performance Considerations
- The edge reloads within ~15 s of a ConfigMap/Secret change, without downtime
- Recreate apps (single-writer SQLite apps, the edge, Seafile, the games) have a few seconds of downtime on a roll
- CNPG databases take 10-30 seconds to become ready after a restart
- Monitor Let's Encrypt certificate renewal (90-day expiry)

## Resource Limits
- Let's Encrypt: Rate limits apply (50 certificates per week per domain)
- Pod logs rotate with the kubelet; long history is in OpenSearch (90 days)
- NodePorts 30000-32000 (Plex owns 32400)
- Cloudflare Origin Certificates: No rate limits (15-year validity)

## Quick Troubleshooting Decision Tree

```
Service Issue?
├── Pod not Running?
│   ├── describe pod → image / probe / OOM / PVC → fix by PR → Argo CD syncs
│   └── Resource issue → make status → free resources
├── Not Accessible?
│   ├── NodePort works? → edge vhost / reloader log → fix by PR
│   └── Check DNS → Verify resolution
├── App OutOfSync / Degraded?
│   └── Argo CD conditions → hard refresh → fix forward in homelab-k8s
└── Unstable/Crashing?
    ├── logs --previous → fix the app or its probes
    └── Review resource limits → adjust by PR
```

## Deployment Workflow Summary

### For Configuration Changes
1. Edit homelab-k8s (`apps/<app>/`)
2. PR, merge
3. Argo CD applies `main` within 3 minutes
4. Verify: `make status`, logs, endpoints

### For Service Updates
1. Merge in the app repo; CI publishes `:latest`
2. Argo CD Image Updater rolls it within ~2 minutes (`make deploy-tasks` / `deploy-cookbook` add a DB backup and checks)
3. Verify: logs and endpoints

### For NGINX Routing Changes
1. Edit homelab-k8s `apps/edge/conf.d/production.conf`
2. PR, merge; the reloader tests and reloads (`RELOAD REFUSED` if broken)
3. Verify: test the endpoint

## Getting Help
1. `CLAUDE.md` (authoritative), `README.md`, homelab-k8s `docs/runbook.md`
2. `make k8s-logs a=<app>`, `scripts/logq.sh errors 6`
3. `make status`, `make k8s-status`
4. Argo CD UI: https://192.168.1.179:30443 (LAN)
