# Claude Code Infrastructure Management Guide

How to operate the 83RR PowerEdge homelab (Dell PowerEdge R630, Ubuntu 24.04, `83rr-poweredge`, 192.168.1.179, clock in UTC). This file is authoritative.

## 🎯 Current Architecture (k3s, since December 2026)

- **Everything runs in k3s** (v1.37, single node, own containerd, data in `/data/k3s`), deployed by **Argo CD** from the private GitOps repo **MCheli/homelab-k8s** (clone on the Mac mini: `~/repos/homelab-k8s`). What is on its `main` is what runs. The move from Docker Compose happened in eight phases on 2026-12-07/08; phase 9 pruned this repo.
- **Docker runs no app.** It stays installed to build the server-built images (`make k8s-image`) and for one-off containers (the off-site backup's restic). The old Compose containers, images and volumes, the rollback copies, were deleted on 2026-12-16 (Mark's yes, Tasks #290/#385): there is no rollback to Compose any more (`scripts/k8s-rollback.sh` refuses to run; the Compose definitions and the Compose-era config copies are still in the repo for a later cleanup). The NAS keeps the volumes' last frozen copies under `latest/docker-volumes/`. Unused images are removed weekly by `image-cleanup.timer` (host-apply, below).
- **Edge**: the same nginx and vhosts as before, as the k3s Deployment `edge/nginx` on hostPorts 80/443 (vhosts in homelab-k8s `apps/edge/conf.d/production.conf`, certificates as TLS Secrets, `reloader` and NGINX-exporter sidecars).
- **TLS**: Cloudflare Origin certificate for public sites (to 2040); Let's Encrypt for `*.ops` and `status` (renewed daily), and for the NAS's `nas.ops` (renewed here, loaded into DSM). **DNS**: Cloudflare.
- **This repo** holds the host config (cron, backups, UPS, fail2ban, firewall guards, sysctl, sudoers, LE renewal, Home Assistant jobs), the OpenSearch config, the sources of the server-built images, the tests and the rollback copies. Kubernetes manifests are **not** here.
- **Agent access: `claude-agent` has full passwordless sudo on the R630**, kept by Mark's decision on 2026-12-16 (Tasks #436/#448) and defined in host-apply (`infrastructure/host-apply/managed/`: `sudoers.d/claude-agent`, `claude-agent-account.service` for the user, its `docker` group and ssh key). It is the login of the k3s agent pods (Session dispatch, `ssh r630`); every sudo command is logged to `/var/log/sudo-claude-agent.log`. **You have root there: be careful with destructive commands** (deleting data, volumes, PVCs, databases, firewall or sshd changes, reboots): check what a command touches first, prefer dry runs, and the NEVER rules below still apply. Root changes that should last go into host-apply by PR, not by hand. The `mcheli` login (used from the Mac mini, `ssh 83rr-poweredge`) has no passwordless sudo: from there, root steps go through host-apply or a `claude-agent` session. The narrow standing rules in `/etc/sudoers.d/` stay: `backup` (`backup.sh`'s `rsync -aL --delete`, `mount /mnt/nas`, `test -d`), `nut-pre-shutdown` (user nut), `fail2ban-status` (read-only jail status), `claude-weekly-sweep` (`apt-get update`/`-y upgrade`, `ufw status`, read-only `smartctl --scan`/`-H -A`; source `infrastructure/sudoers/claude-weekly-sweep`) and `no-mail` (sources in the repo: `scripts/backup-sudoers`, `infrastructure/{sudoers,fail2ban,nut}/`). (The temporary move-era rule `91-claude-k8s-move` was removed on 2026-12-07; that is not about `claude-agent`.)

### Core principles
- Config changes are **PRs to homelab-k8s**; Argo CD applies `main` within 3 minutes (hard refresh: `kubectl -n argocd annotate application <app> argocd.argoproj.io/refresh=hard --overwrite`). Never `kubectl apply/edit/patch` an object Argo CD manages: self-heal reverts it. Exceptions on purpose: the single-writer apps' Applications ignore `replicas`, so `kubectl scale` sticks there.
- New app images arrive by themselves: **Argo CD Image Updater** follows the digest behind `:latest` for every `ghcr.io/mcheli/*` app (one ImageUpdater per app in homelab-k8s `argocd/applications/`; `kubectl -n argocd get imageupdaters`). Third-party images are pinned by digest in homelab-k8s and bumped deliberately.
- Secrets are Kubernetes Secrets created on the server from this repo's `.env` (never in git; homelab-k8s `docs/app-pattern.md`); about 15 exist only in the cluster and come back from the k3s state backup (`docs/BACKUP_RESTORE.md`).
- Planned stops never page: open a Kuma maintenance window first (`venv/bin/python scripts/kuma-maintenance.py start "<why>" "<monitor>"`, end it afterwards).

---

## ☸️ Working with the cluster

- **kubectl** works only on the server as `mcheli` (`KUBECONFIG=~/.kube/config` exported in `~/.zshenv`/`~/.bashrc`; cron and the Makefile pass `--kubeconfig`). From the Mac mini: `ssh 83rr-poweredge 'kubectl ...'`. The k3s API (6443) is not reachable from the LAN (ufw). `~/.kube/config` is a copy of `/etc/rancher/k3s/k3s.yaml` (cluster-admin); its client certificate expires **2027-12-07** and refreshing the copy needs root (Tasks #301).
- **Argo CD**: UI `argocd.ops.markcheli.com` (LAN; fallback https://192.168.1.179:30443, self-signed); app-of-apps `root` over `argocd/applications/` in homelab-k8s. `kubectl -n argocd get applications`.
- **Namespaces**: one per app, named after the old Compose container (`tasks`, `cookbook`, `seafile`, `edge`, ...); Deployment = namespace in most apps (`edge` has `nginx`; `deptrack` has `deptrack-apiserver`/`-frontend`; `seafile` has `seafile`, `seafile-db`, `seafile-redis`, `seafile-notification`; `tallied` has `tallied`, `tallied-scheduler`). Namespaces with no app: `ghcr-credentials` and `nas-credentials` (only External Secrets' Secrets: the ghcr.io pull secret; `nas-dsm-login`, the NAS's DSM login for the certificate deploy), `agents` (the pods of the Session dispatch connector's k3s sessions, started on demand) and `external-secrets` (the External Secrets Operator; its stores are homelab-k8s `apps/external-secrets-stores`).
- **Logs**: `make k8s-logs a=APP` or OpenSearch (`scripts/logq.sh errors 6`); Fluent Bit (a DaemonSet) ships every pod's log with `container_name` = the old Compose name.
- **Databases**: CloudNativePG, one cluster per app (`<app>-db`, Postgres 16; Dependency-Track on 17). `make k8s-psql a=APP`; nightly dump CronJob `<app>-db-dump` (01:30 UTC) → `/data/k3s-pg-dumps/<app>/`; `make k8s-dump a=APP` runs it now. Seafile's MariaDB is a Deployment on PVC `seafile-db-data`: `kubectl -n seafile exec -it deploy/seafile-db -- sh -c 'mariadb -uroot -p"$MARIADB_ROOT_PASSWORD"'`.
- **Storage**: local-path PVCs under `/data/k3s/storage/pvc-<uid>_<ns>_<pvc>` (`kubectl get pv`); hostPath in place for `/storage/seafile`, `/storage/media` (Plex, read-only), `/data/ai-context/{notes,raw}`, OpenClaw's state in the server checkout (`infrastructure/openclaw/openclaw-home`, gitignored) and ARK's config template (`infrastructure/asa/config`).
- **Server-built images** (nginx-edge; obsidian-headless until Obsidian Sync's retirement on 2026-12-09): `make k8s-image i=<name>` builds here and pushes to the local registry (homelab-k8s `apps/registry`, **127.0.0.1:5000**, loopback only, no cost, no root); then bump `newTag` in homelab-k8s. nginx-edge still runs the image imported before the registry existed; its next rebuild switches it to the registry (homelab-k8s `docs/runbook.md` "Locally built images").
- **Ports**: NodePorts 30000-32000 (Plex owns 32400); the full list is homelab-k8s `docs/ports.md`. Host ports: 80/443 (edge hostPorts), 25565 (Minecraft hostPort), 7777/udp (ARK hostPort), 32400/32469/1900 (Plex hostNetwork), 5432 (Tallied's Postgres: Service `tallied-db-public` externalIP), 127.0.0.1:5000 (registry). hostPorts are portmap DNAT rules, not sockets (`sudo iptables -t nat -S CNI-HOSTPORT-DNAT`); ufw's INPUT policy is DROP.
- **Reaching services from the host or a pod**: host scripts use the NodePorts (ntfy `http://192.168.1.179:30105`, Prometheus `:30160`, Grafana `:30161`, OpenSearch `:30162`, basic-memory `:30140/mcp`); pods use `<svc>.<ns>.svc.cluster.local`; people use the public or `*.ops` URLs. The observability NodePorts answer the host and pods, never a LAN device (the `*.ops` vhosts add basic auth). Never the old Docker names (`http://ntfy`, `http://basic-memory:8000`, `opensearch:9200`).
- **The node's own requests** reach `*.ops` as 192.168.1.179 (allowed); pods' requests to the node's 443 arrive as 10.42.0.1 (refused by the `*.ops` allow lists), by design.
- **Game servers**: `kubectl -n minecraft exec deploy/minecraft -- rcon-cli <cmd>`; `kubectl -n asa exec deploy/asa -- asa-ctrl rcon --exec ListPlayers` (RCON never leaves the pod). The UPS pre-shutdown saves both worlds through `k3s kubectl exec`; both games are off by default and turned on at games.markcheli.com (homelab-k8s `apps/games-portal`); Kuma watches them through the portal's `/api/status/ark` and `/api/status/minecraft` (`scripts/kuma-push-ark.sh` and the old ARK/Minecraft monitors are retired and paused since 2026-12-16).

---

## 📋 Standard Operating Procedures

All on the server in `~/83rr-poweredge` (run `make help`).

```bash
make status                  # Argo CD apps not Synced/Healthy, pods not Running, disk, memory
make health                  # public URLs, workloads, Prometheus/Grafana/OpenSearch, Prometheus targets
make test                    # scripts/test_infrastructure.py (DNS, URLs, k3s workloads, CNPG, Argo CD, logs)
make k8s-status              # Argo CD apps, Deployments, Postgres clusters
make k8s-logs a=APP [d=DEP]  # follow logs
make k8s-restart a=APP       # rolling restart of every Deployment in the namespace (demos reseed on start)
make k8s-psql a=APP          # psql in the app's CNPG database
make k8s-dump a=APP          # run the nightly pg_dump job now
make k8s-image i=NAME        # build + push a server-built image
make deploy-tasks            # Tasks: DB backup, newest image now, checks (deploy-cookbook likewise)
make nginx-test / nginx-reload   # in the edge pod (the reloader does this by itself on a config change)
```

### Deploy
- **App code**: merge in the app repo; CI pushes `:latest`; Image Updater rolls it within ~2 minutes (Recreate apps have a few seconds of downtime: the single-writer SQLite apps, the edge, Seafile, the game servers).
- **Config** (env, resources, vhosts, Grafana rules/dashboards, Prometheus scrape config, a new app): PR to homelab-k8s. Patterns: `docs/app-pattern.md` (stateless app) and `docs/postgres.md` (app with a database, the restore test every database passed) there.
- **Vhosts**: homelab-k8s `apps/edge/conf.d/production.conf`. The reloader sidecar runs `nginx -t` and reloads within ~15 s; a failing config is refused and logged `RELOAD REFUSED` (`make k8s-logs a=edge d=nginx`, container `reloader`). Every `*.ops` server block must keep `allow 192.168.1.0/24; deny all;`. An edge pod restart (image or pod-spec change) is a few seconds without any site, since hostPorts allow one pod at a time.
- **Host config** (crontab, NUT, fail2ban, nodeport-guard, sysctl, sudoers, logrotate, systemd): edit here, merge, `git pull --ff-only` in the server checkout, then the component's install script (needs root: a `claude-agent` session or Mark; new root-level changes go into host-apply instead) or `crontab` (no root; diff with `crontab -l` first, `infrastructure/cron/README.md`).

### Merging changes
Pull requests are merged with the approved helper on the Mac mini: `~/.local/bin/gh-safe-merge MCheli/83rr-poweredge <PR> --squash` (refuses failing checks, and pending ones unless `--auto`; merge once CodeQL has passed; a raw `gh pr merge` is refused there). homelab-k8s has no CI: `gh-safe-merge MCheli/homelab-k8s <PR> --squash`. Then `git pull --ff-only` in the server checkout (`~/83rr-poweredge`) and check `git status` is clean. The server checkout is shared: never `git checkout --`/reset a file another session may have edited live; `git diff` first.

### Rollback to Compose (retired 2026-12-16)
None any more: the Compose containers, images and volumes were deleted on 2026-12-16 (Tasks #290/#385), and `make k8s-rollback` refuses to run. Roll back inside k3s: Argo CD history or a PR reverting the homelab-k8s change; for data, the backups (`docs/BACKUP_RESTORE.md`).

### Troubleshoot a service
```bash
kubectl -n APP get pods -o wide            # state, restarts, node
kubectl -n APP describe pod POD            # events: image pull, probes, OOMKilled
make k8s-logs a=APP                        # or: kubectl -n APP logs deploy/APP --previous
kubectl -n argocd get application APP -o jsonpath='{.status.sync.status} {.status.health.status}'
curl -s -o /dev/null -w '%{http_code}\n' http://192.168.1.179:<NodePort>/<health>   # the app without the edge
kubectl top pods -A --sort-by=memory | head
```

---

## 🏗️ Services

Per-app manifests: homelab-k8s `apps/<namespace>`. The column "notes" keeps what an operator needs; details are in each app's manifests and homelab-k8s `docs/runbook.md`.

| App | Namespace / NodePort | Notes |
|---|---|---|
| edge nginx | `edge`, hostPorts 80/443 | every public and `*.ops` vhost; `nginx.conf`, `00-tls.conf` (TLS 1.2/1.3, Mozilla intermediate) and vhosts as ConfigMaps; Secrets `wildcard-markcheli`, `letsencrypt-ops-markcheli`, `letsencrypt-status`, `edge-htpasswd`; exporter Service `nginx-metrics.edge:9113` |
| personal-website, flask-api | 30100, 30101 | Nuxt site + Flask API (`flask-api-env` Secret) |
| tasks (+ Tasks MCP connector `/mcp`) | 30120, CNPG `tasks-db` | Google SSO; the connector's sign-in allowlist is `HOMELAB_MCP_ALLOWED_EMAILS` (name kept from retired homelab-mcp); `scripts/tasks-deploy.sh` |
| cookbook | 30121, CNPG `cookbook-db` | AI on each user's own Anthropic key (no server key); `scripts/cookbook-deploy.sh` |
| tallied + scheduler | 30242 (Docker-nginx rollback only), CNPG `tallied-db` | public Postgres on the host's **5432** on purpose: Service `tallied-db-public` (externalIP, eTP Local so clients keep their address; LAN NodePort 30243); `tld_*` household roles hostssl+scram from anywhere, `tallied`/`tallied_app`/`postgres`/`tallied_sql_runner_*` only from pods; fail2ban jail `postgresql-tallied` bans in mangle PREROUTING before kube-proxy's DNAT (`infrastructure/fail2ban/README.md`); Fluent Bit rebuilds the old log line for it |
| tasks-demo, cookbook-demo, tallied-demo | 30102, 30103, 30104, CNPG `<app>-db` | read-only made-up data (Claudius Banks), each app reaches only its own DB; cron `kubectl rollout restart`s them nightly to reseed |
| knowledge-demo | 30108, emptyDir | Knowledge in demo mode: a made-up vault (Claudius Banks) generated on every start, visitors may edit it; DNS-only egress, so no route to the real notes; `knowledge-demo-env` Secret (its own JWT secret and pepper); reset by the same nightly restart |
| seafile (+ MariaDB, Redis, notification) | 30201 web, 30202 notification | `/storage/seafile` hostPath; digests in homelab-k8s `apps/seafile/kustomization.yaml`; upgrades: dump first (`docs/seafile-upgrade-2026-11.md` for the 12/13 changes) |
| plex | hostNetwork (32400) | config PVC `plex-config`, `/storage/media` read-only; digest-pinned, must stay ≥ 1.43.3.10861; unauthenticated public requests get 401 (the edge's pod address is outside `allowedNetworks`) |
| minecraft | hostPort 25565 | Paper, world on PVC `minecraft-data`; DNS-only record |
| asa (ARK) | hostPort 7777/udp | PVC `asa-data`; passwords from Secret `asa-env` rendered into `GameUserSettings.ini` from the template in `infrastructure/asa/config/`; SIGTERM never reaches ARK, so the pod's preStop hook saves over RCON on every stop; off by default (scaled to 0, games portal) |
| ntfy | 30105 | all alerts (topic `homelab`, deny-all auth); `server.yml` ConfigMap; user/ACL admin `kubectl -n ntfy exec deploy/ntfy -- ntfy user|access|token ...` |
| uptime-kuma | 30164 | https://status.markcheli.com; monitors/notification/status page from `scripts/setup_uptime_kuma.py`; ARK is a push monitor |
| prometheus, node-exporter | 30160; DaemonSet | 30-day TSDB on PVC; scrapes kube-state-metrics (30910), node-exporter (plus cron textfile metrics in `logs/textfile/`), the kubelet's cAdvisor (job `cadvisor`) and the edge's exporter |
| grafana | 30161 | dashboards, alert rules and contact points provisioned from homelab-k8s `apps/grafana/` (rules → ntfy: targets down, disk, memory, restart loops, pods restarting/not Ready, stale backup, cert expiry, UPS on battery) |
| opensearch, opensearch-dashboards | 30162, 30163 | daily `logs-homelab-*` indices, 90-day ISM, log alert monitors (`infrastructure/opensearch/`, applied by its scripts) |
| fluent-bit | DaemonSet | pod logs + Plex, Seafile and fail2ban log files → OpenSearch; tail positions in `/data/k3s/fluent-bit`; runs on the node labelled `homelab.markcheli.com/fluent-bit=k3s` |
| deptrack | 30106 UI, 30107 API, CNPG `deptrack-db` (PG 17) | `scripts/sbom-scan.sh` (cron 03:30 UTC) scans every running image and uploads; new HIGH/CRITICAL → ntfy (`docs/dependency-track.md`) |
| daily-report | 30165 | thermal printer at 192.168.1.147:9100; **printing paused** since 2026-11-23 (`REPORT_TIMES` empty in its deployment.yaml; set `05:00` by PR to resume); `/render` spends Anthropic credit |
| energy-monitor | 30122, CNPG `energy-monitor-db` | no login of its own: must stay behind the `*.ops` allowlist; its NodePort admits only LAN/pod sources |
| openclaw | 30200 | Discord channel only; state in the server checkout's gitignored `infrastructure/openclaw/` folders; control UI at openclaw.ops |
| basic-memory | 30140 | AI Context notes MCP (the main copy of the notes since 2026-11-23): `/data/ai-context/notes` read-write; nginx admits only the Mac mini (192.168.1.161); single writer |
| knowledge | 30141 | notes reader/editor (how Mark reads the notes); vault mounted read-only, edits go through basic-memory; `/ambient` frameable only by the Mac mini kiosk. Obsidian Sync (pods `obsidian-sync-notes`/`-raw`) was retired on 2026-12-09: unused, 3 inbound files ever (2026-11-23); the notes' copies are the Seafile backup push, the NAS mirror, R2 off-site and git |
| session-dispatch | 30144 | claude.ai "Session dispatch" connector (https://dispatch.markcheli.com/mcp, MCheli/session-dispatch, GHCR image): `bus_*` Claude Code sessions on the Mac mini over ssh (bus-gateway); OAuth store on PVC `session-dispatch-data` |
| imessage-mcp | 30143 | claude.ai "iMessage" connector (https://imessage.markcheli.com/mcp, MCheli/imessage-mcp): `imessage_*` over the same ssh link |
| mcp-directory | 30145 | static page at https://mcp.markcheli.com listing the connectors (the old 83RR connector paths answer 410). homelab-mcp, the single connector before the per-app split (Tasks #315), is retired: `infrastructure/homelab-mcp/README.md` |
| house-transcriber | - | indoor UniFi cameras only (never Driveway or the doorbell) → `/data/ai-context/raw/house-transcripts/`; gated by HA `input_boolean.house_transcription`; logs counts only (`docs/house-transcriber.md`) |
| control-page (+ control-actions) | 30220 | 83rr control (MCheli/83rr-control): UI at `server.ops.markcheli.com` (LAN only, viewing needs no sign-in), MCP connector at https://control.markcheli.com/mcp. The page's ServiceAccount is read-only; Sync/Restart/Roll back/Resume auto-sync (Mark's Google sign-in, allowlisted apps) go to the ClusterIP-only `control-actions` Deployment in the same namespace, which holds the write rights and the audit log (PVCs `control-actions-data`, `control-page-history`) |
| server-site | 30221 | static architecture page https://server.markcheli.com (MCheli/server-site; NetworkPolicy: no egress); `server-site-preview` (30222) is a LAN-only preview with no vhost or DNS |
| registry | 127.0.0.1:5000 | local image registry for the server-built images |
| Home Assistant | (own box) | https://home.markcheli.com through the edge; `scripts/ha-auto-update.py` and the other `ha-*` jobs |

The AI Context notes: every AI note write goes through basic-memory (claude.ai via `notes_write`/`notes_edit`, Mac mini sessions via `bm_write`/`bm_edit`); `templates/` is never rewritten; the vaults auto-commit to local git every 15 min and the Seafile "AI Context" library is a 30-minute backup (`scripts/ai-context/seafile-backup-push.py`). `infrastructure/ai-context/README.md`.

### Host-level config (not containers)
- **host-apply (root changes by PR)** - `infrastructure/host-apply/`: sudoers drop-ins, systemd units and apt packages under `managed/` are applied by the server itself (timer every 5 minutes, root) from a verified `main`, touching only files it installed (manifest). New root-level host changes go there as a PR instead of a hand-run script; programs that its units run go in `managed/bin/` (installed root-owned in `/usr/local/lib/host-apply/bin/`). Log `/var/log/host-apply.log`; `sudo host-apply --dry-run`. README there.
- **k3s state copy** - `k3s-state-backup.timer` (host-apply, root, daily 01:45): see Backups below. **`/mnt/critical`** - `mnt-critical.automount` (host-apply): the NAS share Critical read-only, for the Home Assistant backups' off-site copy. **`/mnt/nas`** stays the fstab mount; `nas-mount-retry.timer` (host-apply, every 2 min) mounts it again once the NAS answers, e.g. when the NAS boots later than the R630 after a power cut (Tasks #575).
- **Image cleanup** - `image-cleanup.timer` (host-apply, root, Sundays 07:10 UTC): removes stopped Docker containers (>24 h), Docker images no container uses (>7 days old, restic kept), old build cache, anonymous unused Docker volumes (never named ones), and k3s containerd images that no container uses and no workload references (pinned and imported images kept). The registry's PVC is never touched. `journalctl -u image-cleanup`; `sudo /usr/local/lib/host-apply/bin/image-cleanup --dry-run` shows what it would remove. The kubelet's own image GC only starts at 85 % disk (`imageGCHighThresholdPercent`), so this is what keeps containerd small.
- **claude-agent account** - `claude-agent-account.service` + `sudoers.d/claude-agent` (host-apply): the agent login and its full sudo (see Agent access above).
- **SMART disk check** - `smart-health.timer` (host-apply, root, hourly): reads the 8 disks' SMART data → `logs/textfile/smart-health.prom` (Grafana `hl-smart-*`) and `cron-smart-health.prom` (weekly report). smartd still only mails root (unread). `journalctl -u smart-health`.
- **Fans, temperatures, power** - `server-thermals.timer` (host-apply, root, every minute): read-only iDRAC readings over in-band IPMI (fan RPM, inlet/exhaust/CPU temps, DCMI watts) → `logs/textfile/server-thermals.prom` (`homelab_ipmi_*`, Grafana System Metrics row "Fans, temperatures and power"). Never sets a fan or thermal setting (fan profile changes are Mark's decision). `journalctl -u server-thermals`.
- **Memory errors** - `memory-errors.timer` (host-apply, root, hourly): corrected/uncorrected memory error records the BIOS reports firmware-first (GHES `[Hardware Error]` kernel lines, per DIMM) → `logs/textfile/memory-errors.prom` (`homelab_memory_errors{dimm,severity,window}`, Grafana `hl-memory-errors`). The EDAC counters (`node_edac_*`, `/sys/devices/system/edac`) stay 0 on this box and don't see them. `journalctl -u memory-errors`.

Plain files with an install header, installed by hand with root (a `claude-agent` session or Mark; candidates to move into host-apply):
- **NUT (UPS shutdown)** - `infrastructure/nut/`: CyberPower CP1500PFCRM2U on USB (UPS `ups`), upsd on localhost and the LAN for the Synology NAS. After 5 minutes on battery (or low battery) `pre-shutdown.sh` (from host-apply: `managed/bin/nut-pre-shutdown`) unmounts `/mnt/nas`, saves the ARK and Minecraft worlds over RCON (`k3s kubectl exec`) and powers the NAS fully off (`nas-ups-poweroff`, Mark's choice 2026-12-26; falls back to DSM's Standby), then forced shutdown takes the R630 down; HA wakes both with Wake-on-LAN when mains is back. If the UPS ran flat, the NAS needs its power button. Never run `nas-ups-poweroff --test-poweroff` without Mark's yes; `--check` is read-only. The real test cuts mains and needs Mark's yes. `sudo infrastructure/nut/install.sh --check`.
- **fail2ban** - `infrastructure/fail2ban/`: `sshd` and `postgresql-tallied` (mangle PREROUTING, ports 5432 and 30243). Bans go to OpenSearch and ntfy.
- **nodeport-guard** - `infrastructure/nodeport-guard/`: a mangle chain (systemd timer, every minute) that keeps Docker containers other than nginx away from basic-memory's NodePort and pod/service addresses (only matters during a Compose rollback). `sudo k8s-nodeport-guard --status`.
- **sysctl** - `infrastructure/sysctl/`: `fs.inotify.max_user_instances=1024` (k3s + Fluent Bit ran out at 128).
- **sudoers** - `infrastructure/sudoers/`: `no-mail` (no sendmail on refused `sudo -n`).
- **sshd** - `infrastructure/sshd/`: drop-in `10-hardening.conf` (`X11Forwarding no`); `sudo infrastructure/sshd/install.sh` checks with `sshd -t` before it reloads, `--check` shows the state.
- **crontab** - `infrastructure/cron/crontab` is the source of truth for the `mcheli` crontab (UTC; every line through `scripts/cron-notify.sh`, which pushes failures to ntfy). `infrastructure/cron/README.md`.
- **Backups** - `scripts/backup.sh`, nightly 02:00 UTC to the NAS (`/mnt/nas/83rr-backup`): the CNPG dumps (fails if one is 26 h old), a dump of Seafile's MariaDB (through `kubectl exec`), every stateful PVC (`K3S_VOLUMES` in `scripts/lib/k3s-volumes.sh`: ntfy, deptrack, knowledge, session-dispatch, imessage-mcp, control-page (audit log, history), prometheus, grafana, minecraft, asa, plex, energy-monitor, uptime-kuma; not OpenSearch's logs), Seafile's data, `/data/ai-context`, the k3s state copy and the host config. Add every new PVC that holds state. Alerts three ways (cron wrapper, OpenSearch `backup-no-heartbeat`, Grafana `hl-backup-stale`). Which step failed, readable by any account (the log under `/home/mcheli` isn't): `/data/backup-status/backup-steps.log` and the OpenSearch `backup-run` doc (Tasks #457). `docs/BACKUP_RESTORE.md`.
- **Off-site backup** - `scripts/offsite-backup.sh`, 05:00 UTC: restic (digest-pinned container) → Cloudflare R2, encrypted; credentials in `~/.config/restic-offsite/env` (1Password "R2 offsite backup (restic)"). Also the newest 3 Home Assistant backups (NAS share `Critical`, read-only at `/mnt/critical`) and the newest `pre-upgrade-*` folder; without the NAS it backs up from the server's own folders (tag `nas-fallback`, ntfy alert); `db-4h` every 4 h sends the app dumps. `docs/offsite-backup.md`.
- **k3s state** - `k3s-state-backup.timer` (host-apply, root, 01:45 UTC): the k3s datastore, token, TLS and `secrets.json` (the cluster-only Secrets) to `/data/k3s-state-backup`, copied by both backups; how a rebuild gets the Secrets back: `docs/BACKUP_RESTORE.md`.
- **Let's Encrypt** - `scripts/renew-letsencrypt-certs.sh`, 03:00 UTC: certbot with Cloudflare DNS-01 for `*.ops`, `status` and `nas.ops`, then refreshes the edge's TLS Secrets (the reloader picks them up) and, last, `scripts/nas-dsm-cert-deploy.py` loads `nas.ops` into the NAS's DSM over its API (only when the NAS serves anything else; login `claude-agent` from the Secret `nas-credentials/nas-dsm-login`, External Secrets). A failure pages (OpenSearch `letsencrypt-renew-failed`, with the failed step). `docs/LETSENCRYPT_LOCAL_SSL.md`.
- **Home Assistant auto-update** - `scripts/ha-auto-update.py`, daily 04:15 US Eastern, 3-day soak, never a Core X.Y.0. `docs/home-assistant-auto-update.md`.
- **systemd drop-in** - `infrastructure/systemd/docker-wait-storage.conf` (Docker waits for the `/storage` RAID mount); **logrotate** - `infrastructure/logrotate/83rr-backup`.

### Environment variables
Root `.env` (gitignored; `.env.example` lists every variable without values): Cloudflare credentials, app secrets (the source of the k8s Secrets), `OPS_BASIC_AUTH_*` for the tests, `LOCAL_IP`. `infrastructure/openclaw/.env` feeds OpenClaw's Secret.

---

## 📊 Service Endpoints

**Public (Cloudflare proxied, A → the home's public address, which is dynamic: `scripts/cloudflare-ddns.py` keeps the records on it)**: www, flask, cookbook, cookbook-demo, money, money-demo, tasks, tasks-demo, files, videos, home, knowledge, knowledge-demo, mcp, control, imessage, dispatch, server, ntfy, status `.markcheli.com` (control, imessage and dispatch expose only their MCP/OAuth paths: homelab-k8s `apps/edge/conf.d/public-mcp-connectors.conf`). **DNS-only**: `minecraft.markcheli.com` (25565). **ARK**: 7777/udp on the public IP.

**LAN-only (`*.ops.markcheli.com` → 192.168.1.179, DNS-only, Let's Encrypt)**: dashboard (Grafana; admin / `GRAFANA_ADMIN_PASSWORD`), prometheus, logs (OpenSearch Dashboards), opensearch, report, deptrack (own login, 1Password), energy, openclaw, server (83rr control), argocd (own login), memory (`/mcp`, Mac mini only). The `*.ops` vhosts share the public :443 listener, so every one carries `allow 192.168.1.0/24; deny all;`, and Prometheus/OpenSearch add basic auth ("Ops Services"). Argo CD: https://192.168.1.179:30443 (LAN).

> ⚠️ "LAN-only" is DNS + nginx allow lists, not isolation. Reachability depends on the router's NAT and the host firewall (ufw INPUT DROP; NodePorts are not opened to the internet). Security backlog: `docs/SECURITY_PLAN.md`.

---

## 🔐 Certificates

| Certificate | Used by | Issuer | Expires | Renewal |
|---|---|---|---|---|
| `wildcard-markcheli` | every public vhost | Cloudflare Origin CA | 2040 | by hand: new Origin cert in the Cloudflare dashboard, replace the files in `infrastructure/nginx/certs/` (gitignored keys), then `kubectl -n edge create secret tls wildcard-markcheli --cert=... --key=... --dry-run=client -o yaml \| kubectl apply -f -` |
| `letsencrypt-ops-markcheli` | every `*.ops` vhost | Let's Encrypt | 90 days | automatic, cron 03:00 UTC |
| `letsencrypt-status` | status.markcheli.com | Let's Encrypt | 90 days | automatic, same job |
| lineage `nas.ops.markcheli.com` (no edge Secret) | the NAS's DSM (443/5001, Log Center's log receiving) | Let's Encrypt | 90 days | automatic, same job: `scripts/nas-dsm-cert-deploy.py` imports it over DSM entry "nas.ops.markcheli.com" (Tasks #551); `--check` is read-only; roll back in `docs/LETSENCRYPT_LOCAL_SSL.md` |

Cloudflare SSL mode must stay **Full (Strict)**. Grafana rule `hl-cert-expiry` alerts under 14 days (the NAS's from what it really serves).

## 🌐 DNS

The public A records follow the home's dynamic public address by themselves: `scripts/cloudflare-ddns.py` (cron, every 5 minutes) compares it (two lookup services must agree) with the address it last applied (`logs/cloudflare-ddns.json`) and, on a change, updates every `markcheli.com` A record that held the old one, then sends one ntfy push; 3 failed runs in a row page (`cron job failed: cloudflare-ddns`). Not covered: the "your own devices" address in the OpenSearch pipeline and `nginx-5xx-burst` monitor. ARK's `-PublicIPForEpic` follows by itself: homelab-k8s `apps/asa` resolves `ark.markcheli.com` at every start (since 2026-12-25). Cloudflare dashboard for one-offs; `scripts/cloudflare_dns_manager.py list|create` (creates DNS-only records, right for `*.ops`; it has no delete). Troubleshoot with `dig @1.1.1.1 <name> +short` and `openssl s_client -connect <name>:443 -servername <name>`. New hostnames are NXDOMAIN-cached for minutes: test with `curl --resolve`.

## 📊 Monitoring

Grafana (dashboards: Infrastructure Overview, System Metrics, Docker/Containers, NGINX, Dependency-Track trend) and Prometheus as above; logs, dashboards and every alert route: **`docs/OBSERVABILITY.md`**.

```promql
# Pod CPU (% of the host)
sum by (namespace) (rate(container_cpu_usage_seconds_total{container!=""}[5m])) / scalar(count(node_cpu_seconds_total{mode="idle"})) * 100
# Pod memory (GB)
sum by (namespace) (container_memory_working_set_bytes{container!=""}) / 1e9
# Host CPU (%)
100 - (avg(irate(node_cpu_seconds_total{mode="idle"}[5m])) * 100)
```

---

## 🚨 Critical Rules for Claude Code

### NEVER
1. Commit without running the tests (`make test` on the server; unit tests under `scripts/test_*.py`: `make test-unit`).
2. Ignore or dismiss 4XX/5XX responses as "expected".
3. Delete PVCs, CNPG clusters or other data without a verified backup and Mark's yes (full sudo makes this easier to do by accident, not more allowed).
4. `kubectl apply/edit` objects Argo CD manages, or change production config outside a PR.
5. Print, log or commit a secret value (no `kubectl get secret -o yaml/json`, no `.data`): check a Secret exists with `kubectl get secret <name>` only. This repo is **public**: no tokens, and no addresses beyond those already in it.
6. Assume a service works: verify.

### ALWAYS
1. Check `make status` / `make health` after any change, and the app's logs.
2. Verify public services answer 200 or a proper redirect.
3. Open a Kuma maintenance window before a planned stop.
4. Update `scripts/README.md` when adding or significantly changing a script.
5. Keep homelab-k8s `docs/ports.md` and `K3S_VOLUMES` (`scripts/lib/k3s-volumes.sh`) in step with new apps.

### HTTP status codes
200 and 301/302 are fine; 401, 403, 404 and 5xx mean investigate: pod state and events, app logs, Argo CD sync, the vhost in homelab-k8s, the app's NodePort directly, then fix and re-test. (Known by design: Plex `/` without a token answers 401; `*.ops` from a pod answers 403.)

### Change levels
- **Level 1** (most): a vhost, env var or alert rule → PR to homelab-k8s, watch it sync.
- **Level 2**: an image bump or one app's restart → PR or `make k8s-restart`, check logs and URLs.
- **Level 3**: a new app, a database move, a major version upgrade, anything that drops a site → plan, backup, Mark's approval.

---

## 📁 File Structure

```
~/83rr-poweredge/
├── CLAUDE.md, README.md, Makefile
├── .env / .env.example            # secrets (gitignored) / their names
├── docker-compose.yml, docker-compose.prod.yml   # old Compose definitions (profile legacy-k8s-moved), unused since 2026-12-16
├── docs/                          # BACKUP_RESTORE, OBSERVABILITY, SECURITY_PLAN, offsite-backup, upgrades, ...
├── infrastructure/
│   ├── cron/ fail2ban/ nut/ nodeport-guard/ sysctl/ sudoers/ sshd/ systemd/ logrotate/ samba/   # host config
│   ├── host-apply/                # root host changes by PR: managed/ applied by a timer on the server
│   ├── opensearch/                # template, pipeline, ISM, alert monitors, saved objects
│   ├── ai-context/ nginx/         # sources of the server-built images (+ Compose rollback bits)
│   ├── homelab-mcp/               # README only: the retired 83RR connector and where its tools went
│   ├── asa/ openclaw/             # read in place by their pods
│   ├── offsite-backup/ dependency-track/ ntfy/   # restic excludes, DT notification template, Kuma ntfy helper
│   └── monitoring/ fluent-bit/ minecraft/        # Compose-era config: rollback copies (live config is in homelab-k8s)
└── scripts/                       # see scripts/README.md
    ├── test_infrastructure.py     # ⭐ main test
    ├── backup.sh, offsite-backup.sh, cron-notify.sh, renew-letsencrypt-certs.sh, sbom-scan.sh, ...
    ├── k8s-rollback.sh            # retired 2026-12-16 (refuses to run)
    ├── k8s-image.sh               # build + push server-built images
    ├── k3s-roll.sh, tasks-deploy.sh, cookbook-deploy.sh
    ├── kuma-maintenance.py, kuma-push-ark.sh, setup_uptime_kuma.py, logq.sh, alert-test.sh
    ├── ha-*.py                    # Home Assistant jobs (cron)
    ├── ai-context/                # vault jobs (autocommit, Seafile backup push, basic-memory client)
    └── one-time/                  # one-off scripts (root)
```

## 📜 Script Management Protocol

Maintain `scripts/README.md` whenever a script is added, significantly changed, removed or its usage changes: purpose, language, usage with real commands, when to use, what it integrates with; update its "Last Updated" line and keep the emoji tags (⭐ PRIMARY, 🚀 QUICK, 🏗️ DEPLOYMENT, 🌐 DNS, 📊 DIAGNOSTICS, 🔐 SECURITY, ⚠️ EMERGENCY). Python scripts run from the venv at `./venv` (`make setup`: uv when installed, else pip from `requirements.txt`; then `source venv/bin/activate`). Dependencies go in `pyproject.toml`; `make lock` re-locks `uv.lock` and regenerates `requirements.txt` (never edit it by hand); commit both.

## 🎯 Success Criteria

1. `make status`: every Argo CD Application Synced/Healthy, no pod outside Running/Completed.
2. `make k8s-status`: every Deployment ready, every CNPG cluster "Cluster in healthy state".
3. Every public URL answers 200 or a proper redirect; https://status.markcheli.com shows everything up.
4. `make nginx-test` passes; no `RELOAD REFUSED` in the reloader's log.
5. All Prometheus targets up (prometheus, cadvisor, node-exporter, nginx-exporter, kube-state-metrics).
6. Logs arriving in OpenSearch (Fluent Bit); no errors in recent app logs.
7. `docker ps` empty apart from a one-off job (restic during the off-site backup).
8. Last night's backup and off-site run succeeded (no ntfy alert).

## 📖 Additional Documentation

- **MCheli/homelab-k8s** (private): `README.md` (status), `docs/runbook.md` (install, Argo CD, edge, locally built images, removing k3s), `docs/app-pattern.md`, `docs/postgres.md`, `docs/ports.md`
- **docs/BACKUP_RESTORE.md**, **docs/offsite-backup.md** - backup coverage and restore
- **docs/OBSERVABILITY.md** - logs, metrics, dashboards, alert routes
- **docs/SECURITY_PLAN.md** - security backlog
- **docs/POST_REBOOT_CHECKLIST.md** - after a reboot or power cut
- **infrastructure/cron/README.md**, **infrastructure/nut/README.md**, **infrastructure/fail2ban/README.md**, **infrastructure/homelab-mcp/README.md** (retired; where its tools went), **infrastructure/ai-context/README.md**
- **scripts/README.md** - every script

---

**Last Updated**: December 22, 2026 (the server renews the NAS's nas.ops certificate and loads it into DSM, Tasks #551); December 16, 2026 (Docker leftovers deleted, weekly image cleanup; claude-agent's full sudo kept and moved into host-apply)
**Architecture**: k3s + Argo CD, NGINX edge in k3s, Cloudflare in front; Docker only builds images and runs one-off jobs (Compose leftovers deleted 2026-12-16)
