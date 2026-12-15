# Backup & Restore — 83RR PowerEdge

This document describes what is backed up, how to restore from a full device
failure, and how to test a restore without touching production. The authoritative
script is `scripts/backup.sh`; this doc describes the *intent* and *recovery
procedure*. If they disagree, read the script.

**Off-site copy**: the NAS sits next to the server. `scripts/offsite-backup.sh`
copies most of this backup (not Plex media, the ARK install or the hot DB data
dirs) encrypted to Cloudflare R2 with restic, nightly at 05:00 UTC once enabled.
What it holds and how to rebuild from only 1Password + R2 when the NAS is gone
too: [offsite-backup.md](offsite-backup.md).

---

## What is backed up

**Schedule**: cron at `0 2 * * *` (daily 02:00 server time, which is UTC; a full run takes about an hour).
**Destination**: NAS at `//MarksNAS/Performance/83rr-backup/` (CIFS mount at `/mnt/nas`).
**Retention** (set in `backup.sh`): 7 daily / 4 weekly / 3 monthly snapshots, hardlinked.
Pruning uses `find -mtime +N`, which only matches entries at least N+1 full days old, so
on disk you will normally see 8–9 daily, 5 weekly and 3–4 monthly snapshots. That is expected.

### Database dumps — `/mnt/nas/83rr-backup/databases/*.sql.gz`

These are the *authoritative* recovery path for stateful services. The volume rsyncs
below are a hot copy of the data dirs and may not be crash-consistent.

| Service | Dump | Container | Command |
|---|---|---|---|
| Seafile (MariaDB) | `seafile_<ts>.sql.gz` | `seafile-db` (the k3s pod `seafile/seafile-db` once Seafile has moved: `kubectl exec ... mariadb-dump`; whichever side runs) | `mysqldump --all-databases` |
| Tallied (PostgreSQL) | `tallied_<ts>.sql.gz` | CloudNativePG `tallied/tallied-db-1` since 2026-12-07 (the Compose `tallied-db` when a rollback runs it) | `pg_dump tallied` |
| Tallied roles (PostgreSQL) | `tallied_globals_<ts>.sql.gz` | same | `pg_dumpall --globals-only`: the `tld_*`, `tallied_app` and `tallied_sql_runner_*` roles with their password hashes, which `pg_dump` leaves out. Restore before the Tallied dump; in CNPG keep only the role lines that aren't CNPG's own: `grep -E '^(CREATE ROLE\|ALTER ROLE\|GRANT) ' \| grep -vE '^(CREATE\|ALTER) ROLE (postgres\|streaming_replica\|tallied)( \|;)' \| grep -vE '^GRANT .* TO (postgres\|tallied)( \|;)' \| sed -E 's/ GRANTED BY tallied;$/ GRANTED BY postgres;/'` (the filter the move used; its script is in homelab-k8s git history). The k3s CronJob also writes `roles_<ts>.sql.gz` next to its nightly dump in `/data/k3s-pg-dumps/tallied/`. The other Postgres clusters hold only their owner role |
| Tasks (PostgreSQL) | `tasks_<ts>.sql.gz` | the k3s CNPG pod `tasks/tasks-db-1` since 2026-12-07 (`tasks-db` after a rollback; whichever runs) | `pg_dump tasks` |
| Cookbook (PostgreSQL) | `cookbook_<ts>.sql.gz` | the k3s CNPG pod `cookbook/cookbook-db-1` since 2026-12-07 (`cookbook-db` after a rollback) | `pg_dump cookbook` |
| Energy Monitor (PostgreSQL) | `energy_monitor_<ts>.sql.gz` | the k3s CNPG pod `energy-monitor/energy-monitor-db-1` since 2026-12-07 (`energy-monitor-db` after a rollback) | `pg_dump panel_tool` |
| Dependency-Track (PostgreSQL) | `deptrack_<ts>.sql.gz` | `deptrack-db` | `pg_dump dtrack` (its data dir is not rsynced: the dump is authoritative and the mirrored NVD/OSV data makes the dir large). Skipped, not failed, while the `deptrack-db` container doesn't exist |

The `cleanup_old_backups` step keeps the newest `DB_DUMPS_KEEP_PER_SERVICE` (14) compressed
dumps **per service**, derived from the filename prefix, so a new service is covered
automatically. It is count-based on purpose: a long streak of failed backups can never
prune away the last good dumps. Uncompressed `*.sql` files only appear when a dump failed
before gzip; they are kept `DB_PARTIAL_KEEP_DAYS` (2) days for forensics, then removed.
Dumps of a retired service (no new files) keep their newest 14 forever; delete those by hand.
Only files named exactly `<service>_YYYY-MM-DD_HH-MM-SS.sql.gz` are counted or pruned, so a
hand-made dump such as `seafile_before-upgrade.sql.gz` is never touched.

### k3s databases (CloudNativePG) — `latest/k3s-pg-dumps/<app>/`

Apps moved to k3s keep their database in a CloudNativePG cluster (since
2026-12-07: `tasks-demo-db`, `cookbook-demo-db`, `tallied-demo-db`). Each has a
CronJob (`<app>-db-dump`, MCheli/homelab-k8s `apps/<app>/pg-dump.yaml`) that at
**01:30 UTC** writes `pg_dump | gzip` to `/data/k3s-pg-dumps/<app>/<db>_<ts>.sql.gz`
on the host and keeps 7 there. `backup_k3s_pg_dumps` in `backup.sh` mirrors the
whole folder to `latest/k3s-pg-dumps/` (the dated snapshots keep older nights)
and records a failure, which suppresses the heartbeat, when a namespace's newest
dump is 26 h old or older (a failed or missing dump job). Each folder also holds
the `cutover-<ts>/` evidence of that database's move (final Docker dump, roles,
row counts).

Restore one (app at 0 replicas, empty database; homelab-k8s `docs/postgres.md`
"Backups"):
```bash
gunzip -c /mnt/nas/83rr-backup/latest/k3s-pg-dumps/tasks-demo/tasks_demo_<ts>.sql.gz \
  | kubectl -n tasks-demo exec -i tasks-demo-db-1 -c postgres -- psql -U postgres -d tasks_demo -v ON_ERROR_STOP=1
```
The cluster's own data dir (`/data/k3s/storage/pvc-*`) and the k3s state
(`/data/k3s/server`) are not backed up as a whole: the manifests are in git (Argo CD
recreates everything), and the dump is the authoritative copy. A dump job can be
run by hand with `make k8s-dump a=<app>`.

### k3s app volumes — `latest/k3s-volumes/<namespace>_<pvc>/`

Files an app keeps outside a database live on local-path PVCs (since phase 5a,
2026-12-07). `backup_k3s_volumes` mirrors the PVCs listed in `K3S_VOLUMES`
(backup.sh), finding each host path from its PV; a listed PVC that is missing
is a backup failure.

| PVC | What |
|---|---|
| `ntfy/ntfy-data` | ntfy users, access rules, tokens (`user.db`) and the 72 h message cache |
| `knowledge/knowledge-data` | Knowledge's `app.sqlite` (users, grants, API keys, saved layouts) and `index.sqlite` (regenerable); copied live |
| `session-dispatch/session-dispatch-data` | the Session dispatch connector's OAuth store (`oauth.db`, SQLite: claude.ai client registrations, hashed tokens); restore owned 10001:10001. Losing it only means reconnecting the connector. (homelab-mcp's `homelab-mcp-data` until its retirement; its last mirror stays under `k3s-volumes/`) |
| `imessage-mcp/imessage-mcp-data` | the iMessage connector's OAuth store (`oauth.db`, SQLite, hashed tokens; since 2026-12-09). Losing it only means reconnecting the connector |
| `control-page/control-actions-data` | control-actions' audit log of every write action (`audit.db`, SQLite) and its replay-guard nonces (since 2026-12-09) |
| `control-page/control-page-history` | the control page's history (alerts, deploys, restarts beyond ntfy's 72 h and Argo CD's last 10 syncs; SQLite; since 2026-12-09) |
| `deptrack/deptrack-data` | Dependency-Track's KEK keyset: **restore it together with the `deptrack_*.sql.gz` dump** |
| `prometheus/prometheus-data` | Prometheus's 30-day TSDB (since phase 6, 2026-12-07; copied live like the Compose volume was); restore owned 65534:65534 |
| `grafana/grafana-data` | `grafana.db` (users, preferences, alert state, silences, annotations; dashboards and rules come from homelab-k8s provisioning); copied live, WAL files included; restore owned 472:0 |
| `minecraft/minecraft-data` | The Minecraft world, server config and plugins (since phase 7, 2026-12-07); restore owned 1000:1000. Off-site too |
| `asa/asa-data` | ARK: `server-files/` (the install plus `ShooterGame/Saved`, the world and server config), `steam/`, `steamcmd/`, `cluster-shared/`; the Proton prefix `steamapps/compatdata` is excluded (regenerable; `-L` on it once recursed the whole host). Root-owned. Off-site keeps only `server-files/ShooterGame/Saved` |
| `plex/plex-config` | Plex's database, preferences and metadata, *not media*; restore keeps the owners (1000, `Library` root). Off-site without caches and logs |

Not backed up, as before the move: OpenSearch's data (`opensearch/opensearch-data`,
90 days of logs; its monitors, template, pipeline and ISM policy are in this repo
under `infrastructure/opensearch/config/`).

Restore one: scale the app to 0 in homelab-k8s, then copy the folder back into
the PVC's host path (`kubectl get pv $(kubectl -n <ns> get pvc <pvc> -o jsonpath='{.spec.volumeName}') -o jsonpath='{.spec.hostPath.path}{.spec.local.path}'`),
`chown` it to the pod's uid (ntfy 1000:1000, deptrack 1000:0) and scale back up.
house-transcriber's Whisper weights are left out on purpose (regenerable).

To see exactly what the next run would prune (snapshots, dumps and partials, one line each),
run `./scripts/backup.sh --dry-run`. The dry run and the real run share one selection
function, so the list is what a real run would delete.

### File mirrors — `/mnt/nas/83rr-backup/latest/`

`latest/` is rsynced fresh every night; `daily/<date>/`, `weekly/<date>/`, and
`monthly/<date>/` are hardlinked snapshots.

| Path on host | Backup destination | Why |
|---|---|---|
| `~/83rr-poweredge/` | `latest/config/83rr-poweredge/` | Compose, nginx confs, certs, scripts, **`.env`** |
| `/home/mcheli/letsencrypt/` | `latest/config/letsencrypt/` | LE certs for `*.ops.markcheli.com` |
| `/root/.nas-credentials` | `latest/config/nas-credentials` | Required to mount the NAS during recovery |
| `/storage/seafile/` | `latest/seafile/` | Seafile blob storage (~3 GB) |
| `/data/ai-context/` | `latest/ai-context/` | AI Context, the main copy since 2026-11-23 (~180 MB on the NAS): `notes/` and `raw/` vaults **with their local `.git` history** (house transcripts, iPhone health, Mac mini dumps: the RAW vault has no other off-box copy), `work-laptop/`, `bin/`, the pull/push configs, `.secrets/` (Seafile library tokens), `logs/`, and `state/` (the retired Obsidian Sync clients' old state, seafile push/pull state, basic-memory config). Excluded: basic-memory's live `memory.db*` (copied separately, next row) and its downloaded embedding model `state/basic-memory/config/fastembed_cache/` (65 MB, re-downloaded on start) |
| basic-memory `memory.db` (SQLite, 650 MB) | `latest/ai-context-db/memory.db.gz` (~290 MB) | basic-memory's index of the notes vault (entities, relations, search and vector index). Copied with the SQLite backup API from inside basic-memory (the k3s pod through `kubectl exec` since 2026-12-07, or the Compose container when it runs; no `sqlite3` on the host; neither running is a recorded failure), checked with `PRAGMA quick_check`, gzipped to `.partial` and renamed, so a failed run never replaces the previous good copy. Regenerable from `notes/` (a full reindex takes a while), so it's a convenience, not the only copy of anything |

The AI Context part can be run on its own (mirror, DB copy and the k3s PVCs
`knowledge-data`; no snapshot, cleanup or heartbeat):
`~/83rr-poweredge/scripts/backup.sh --only ai-context` (about 2.5 min). Its
failures are recorded like every other part, so in the nightly run they
suppress the success heartbeat.

The NAS (CIFS) mount does not keep file modification times, so every rsync
re-copies every file each night and the hardlinked snapshots share almost
nothing. That's why a snapshot costs about the full size of `latest/`
(the AI Context part adds ~470 MB per snapshot, ~7.5 GB over the ~16 snapshots
kept).

### Docker volumes — `latest/docker-volumes/<volume>/`

| Volume | Approx size | Why |
|---|---|---|
| `83rr-poweredge_grafana_data` | 42 M | Dashboards, datasources, users. Since 2026-12-07 the rollback copy as of the k3s cutover (live: `k3s-volumes/grafana_grafana-data`) |
| `83rr-poweredge_prometheus_data` | 3.4 G | Metrics history (~30 days TSDB retention). Since 2026-12-07 the rollback copy as of the k3s cutover (live: `k3s-volumes/prometheus_prometheus-data`) |
| `83rr-poweredge_minecraft_data_local` | 366 M | World saves. Since 2026-12-07 the rollback copy as of the k3s cutover (live: `k3s-volumes/minecraft_minecraft-data`); the same goes for `plex_config` and `asa_server_files` (live: `plex_plex-config`, `asa_asa-data`) |
| `83rr-poweredge_plex_config` | 312 M | Plex's metadata DB only — *not media* |
| `83rr-poweredge_tallied_db_data` | 81 M | Postgres data dir (use `.sql.gz` for restore) |
| `83rr-poweredge_tasks_db_data` | 47 M | Postgres data dir (use `.sql.gz` for restore) |
| `83rr-poweredge_knowledge_data` | small | Knowledge's `app.sqlite` (users, grants, API keys, saved 3D layouts); `index.sqlite` is also there but is rebuilt from the notes vault on every start (copied live, WAL files included). Since 2026-12-07 the rollback copy as of the k3s cutover (live: `k3s-volumes/knowledge_knowledge-data`) |
| `83rr-poweredge_energy_monitor_db_data` | 47 M | Postgres data dir (use `.sql.gz` for restore) |
| `83rr-poweredge_energy_monitor_data` | small | Snapshots and logs from the panel-tool app |
| `83rr-poweredge_uptime_kuma_data` | 666 M | Uptime Kuma monitors, notifications, status page, heartbeat history (SQLite; copied live, WAL files included) |
| `83rr-poweredge_ntfy_data` | <1 M | ntfy users, access rules and tokens (`user.db`); message cache. Since 2026-12-07 the rollback copy as of the k3s cutover (live data: `k3s-volumes/ntfy_ntfy-data`); same for `deptrack_data` below |
| `83rr-poweredge_deptrack_data` | small | Dependency-Track's KEK keyset (`.dependency-track/keys/`). **Restore it together with the `deptrack_*.sql.gz` dump**: without it the secrets stored in the DB (ntfy token, GitHub token) can't be decrypted and must be re-entered (`scripts/deptrack-setup.sh apply`) |

---

## What is NOT backed up

These are *intentional* exclusions. If any of them matters to you, the backup
script needs to grow.

| Excluded | Reason |
|---|---|
| `/storage/media` (Plex library, ~2.3 TB) | Re-rippable / re-downloadable. Too large for the NAS target. |
| OpenSearch data | Logs are ephemeral; Fluent Bit re-ships from container stdout. |
| Fluent Bit buffer / Marimo / personal-website-node-modules | Ephemeral or regenerable. |
| Docker images | Pulled from `ghcr.io` / Docker Hub on `docker compose up`. |
| k3s state and CNPG data dirs (`/data/k3s`) | Manifests are in MCheli/homelab-k8s (Argo CD rebuilds the cluster's objects); Secrets are recreated from `.env`; databases come back from `latest/k3s-pg-dumps/`. Reinstall: homelab-k8s `docs/runbook.md`. |
| Old demo DB volumes (`*_demo_db_data`) | Not in the volume list (never were); kept untouched on the host only as the rollback copy from the k3s cutover. |
| Crontab / systemd units / `/etc` | Re-created by hand during recovery. The single backup cron line is documented in `scripts/backup.sh` header. |
| Monarch session token (Tallied) | Provider invalidates on re-login; must reconnect via UI after restore. |
| Home Assistant token in Energy Monitor | Encrypted at rest with `ENERGY_MONITOR_SECRET_KEY` from `.env` — which *is* backed up — so this survives if `.env` does. |

---

## Operational health checks

**Before trusting the backup, look at:**

1. **Last successful run timestamp**:
   `tail -5 ~/83rr-poweredge/logs/backup.log` — should end with `Backup completed successfully!` from the most recent night.
2. **Current dump sizes** — they should grow gradually, not collapse to a few KB:
   ```bash
   ls -la /mnt/nas/83rr-backup/databases/*.sql.gz | tail -20
   ```
   A sudden drop from MB to KB means the source DB was empty or the dump aborted mid-stream.
3. **Snapshot continuity**:
   ```bash
   ls /mnt/nas/83rr-backup/daily/   # should have today + previous 6 days
   ls /mnt/nas/83rr-backup/weekly/  # last 4 Sundays
   ```
   Gaps mean the script failed to run on those days.

### Known failure mode: NAS not mounted

If the NAS is unreachable at 02:00, `check_nas_mount` aborts the entire run.
A 10-day silent gap happened in April 2026, before there was any backup
alerting. A failed or missing run now pushes to ntfy three ways (details in
[OBSERVABILITY.md](OBSERVABILITY.md#alerting)):

- **Cron wrapper**: the crontab line runs through `scripts/cron-notify.sh backup`,
  so a non-zero exit sends "cron job failed: backup" (priority 4), and the next
  success sends "recovered".
- **OpenSearch `backup-no-heartbeat`**: no `backup_completed` document (written
  by a successful run) in the last 26 hours; the loudest page (priority 5).
- **Grafana `hl-backup-stale`** ("Backup not succeeded in 26 h"): the cron
  wrapper's `homelab_cron_last_success_timestamp_seconds{job="backup"}` is older
  than 26 hours. A backstop that still works if OpenSearch is down.

To check by hand:
```bash
grep "Backup completed successfully" ~/83rr-poweredge/logs/backup.log | tail -7
```

### Which step failed (readable without access to `/home/mcheli`)

`logs/backup.log` lives in Mark's home directory, which other accounts (such as
`claude-agent`) can't read. Since 2026-12-15 (Tasks #457) every run (not
`--dry-run`) also records its steps in two places anyone on the host can read
(`scripts/lib/backup-steps.sh`):

- **`/data/backup-status/backup-steps.log`** (directory 0755, file 0644, owned
  by mcheli; last 5000 lines): a `START` line, one line per step
  (`result=ok|failed|aborted`, seconds, and for a failure the script's own
  message, e.g. `k3s volume asa/asa-data (rsync exit 23)`), then an `END` line
  with the exit code and `failed_steps`. `aborted` means the script stopped
  inside that step (`set -e` or the NAS check); the full output is still only
  in `logs/backup.log`.
- **OpenSearch**: one doc per run, `container_name: backup-run`,
  `event_type: backup_run`, with `result`, `exit_code`, `failed_steps` and
  `errors` (level `WARNING` when it failed; no new alert hangs on it).

Only the script's own failure messages are recorded, never a command's output,
so no password or token can end up there.

```bash
tail -n 30 /data/backup-status/backup-steps.log
grep 'step=END' /data/backup-status/backup-steps.log | tail -7
curl -s 'http://192.168.1.179:30162/logs-homelab-*/_search' -H 'Content-Type: application/json' \
  -d '{"size":3,"sort":[{"@timestamp":"desc"}],"query":{"term":{"container_name":"backup-run"}}}'
```

### A NAS hiccup during a mirror (one retry)

Every rsync mirror (k3s volumes, Docker volumes, AI Context) goes through
`mirror_rsync` (`scripts/lib/backup-mirror.sh`): exit 0, or 24 (source files
vanished mid-copy), counts as success. Any other exit is retried once after 30
seconds (`BACKUP_RETRY_DELAY`). Before the retry the NAS mount is checked, and
remounted with `sudo mount /mnt/nas` if it dropped. If the NAS still isn't
mounted, there is no retry, so nothing is written to the local disk under
`/mnt/nas`. A retry is logged as `Retrying <item> in 30s (rsync exit N)...` in
`logs/backup.log`. Only a second failure counts as a failure and suppresses the
heartbeat.

Why: on 2026-12-15 the NAS's SMB link stalled for about a minute at 02:26 UTC
(kernel: `CIFS: VFS: \\MarksNAS sends on sock ... stuck for 15 seconds`). rsync
then failed on ARK's `.pak` file with `Host is down (112)` and exit 11. The k3s
volume mirrors had no retry then, so one blip failed the whole night. Every
later step worked, because the soft CIFS mount reconnects by itself.

---

## Recovery from full device failure

Assumes new hardware + the NAS is intact. Total RTO ~4–8 hours including image
pulls and SSL setup.

### Step 1 — Bootstrap the OS

1. Install Ubuntu 24.04 LTS (what the server runs), Docker Engine, Docker Compose v2,
   `cifs-utils`, `git`.
2. Create user `mcheli` with the same UID/GID (1000:1000) the existing files use.
3. Add the user to the `docker` group.

### Step 2 — Mount the NAS

You need `/root/.nas-credentials` before you can mount the NAS. Get it from:
- The off-host password-manager copy (the contents are tiny — `username=`/`password=`/`domain=`), **or**
- A previous file backup on a separate medium.

```bash
sudo mkdir -p /mnt/nas
sudo bash -c 'cat > /root/.nas-credentials' <<'EOF'
username=<from password manager>
password=<from password manager>
domain=<from password manager>
EOF
sudo chmod 600 /root/.nas-credentials

# Add fstab entry:
echo '//MarksNAS/Performance /mnt/nas cifs credentials=/root/.nas-credentials,uid=1000,gid=1000,file_mode=0755,dir_mode=0755,vers=3.0,soft,nofail,_netdev 0 0' | sudo tee -a /etc/fstab
sudo mount /mnt/nas
```

Once mounted, you can also retrieve the credentials file from
`/mnt/nas/83rr-backup/latest/config/nas-credentials` for verification.

### Step 3 — Restore the project directory

```bash
rsync -aL /mnt/nas/83rr-backup/latest/config/83rr-poweredge/ ~/83rr-poweredge/
```

This includes `.env` with all secrets — make sure NAS access is locked down.

### Step 4 — Restore Let's Encrypt certs

```bash
sudo mkdir -p /home/mcheli/letsencrypt
sudo rsync -aL /mnt/nas/83rr-backup/latest/config/letsencrypt/ /home/mcheli/letsencrypt/
sudo chown -R root:root /home/mcheli/letsencrypt
```

### Step 5 — Restore Seafile blob storage

```bash
sudo mkdir -p /storage/seafile
sudo rsync -aL /mnt/nas/83rr-backup/latest/seafile/ /storage/seafile/
```

### Step 6 — Re-create Docker volumes from the rsync mirror

For each volume in `backup.sh:backup_docker_volumes()`:

```bash
for vol in 83rr-poweredge_grafana_data 83rr-poweredge_prometheus_data \
           83rr-poweredge_minecraft_data_local 83rr-poweredge_plex_config \
           83rr-poweredge_tallied_db_data 83rr-poweredge_tasks_db_data \
           83rr-poweredge_energy_monitor_db_data 83rr-poweredge_energy_monitor_data \
           83rr-poweredge_asa_server_files \
           83rr-poweredge_uptime_kuma_data 83rr-poweredge_ntfy_data \
           83rr-poweredge_cookbook_db_data 83rr-poweredge_knowledge_data \
           83rr-poweredge_deptrack_data; do
  docker volume create "$vol"
  # Docker's data root on this host is /data/docker, not /var/lib/docker; ask Docker for the path.
  sudo rsync -aL "/mnt/nas/83rr-backup/latest/docker-volumes/$vol/" \
                 "$(docker volume inspect -f '{{.Mountpoint}}' "$vol")/"
done
```

The game worlds and Plex run in k3s since 2026-12-07: once Argo CD has
recreated their PVCs (`minecraft-data`, `asa-data`, `plex-config`; bind each with
a throwaway pod or by scaling the app to 1
and back to 0), copy `latest/k3s-volumes/<ns>_<pvc>/` into the PVC folder
(`kubectl get pv` shows it) with `sudo rsync -aHAX --numeric-ids`, then scale the
Deployment to 1. ARK's Proton prefix isn't in the backup; the image recreates it.

### Step 6b — Restore AI Context

Restore the folder before starting `basic-memory`, knowledge or
house-transcriber, so none of them starts on an empty vault (until its
retirement on 2026-12-09, Obsidian Sync would also have synced the emptiness to
Mark's devices):

```bash
sudo mkdir -p /data/ai-context && sudo chown mcheli:mcheli /data/ai-context
rsync -aL /mnt/nas/83rr-backup/latest/ai-context/ /data/ai-context/
chmod 700 /data/ai-context/.secrets   # the NAS doesn't keep modes
# basic-memory index (optional: without it basic-memory reindexes notes/ on start)
gunzip -c /mnt/nas/83rr-backup/latest/ai-context-db/memory.db.gz \
  > /data/ai-context/state/basic-memory/config/memory.db
```

Then reinstall the AI Context cron lines (git auto-commit, Seafile backup push,
recent-ai-changes, work-laptop pull: see `infrastructure/ai-context/README.md`;
the notes push needs the MCheli/notes deploy key and the vault's
`core.sshCommand`, same README) and start the stack: in k3s (since 2026-12-07) Argo CD recreates basic-memory
and knowledge from MCheli/homelab-k8s (their
pods mount these host folders; put the knowledge PVC directory back from
`latest/k3s-volumes/` before scaling it up); or,
without k3s, from `infrastructure/ai-context/docker-compose.yml` with
`--profile legacy-k8s-moved`.
`git -C /data/ai-context/notes log -1` shows how fresh the restored notes are;
anything newer is in the private repo MCheli/notes (notes only) or the Seafile
"AI Context" library (up to 30 min behind).

To restore **one file** (a note or a transcript) from a given night, copy it from
the snapshot into a temp dir, compare, then move it into place:

```bash
mkdir /tmp/restore && rsync -a /mnt/nas/83rr-backup/daily/<date>/ai-context/raw/house-transcripts/2026/<day>.md /tmp/restore/
```

For a note, prefer writing the restored text back through basic-memory
(`bm_write`) over copying the file into the vault, per the AI Context write rule.

### Step 7 — Bring the stack up

```bash
cd ~/83rr-poweredge
docker login ghcr.io          # GITHUB_USERNAME / GITHUB_TOKEN from .env
docker compose -f docker-compose.yml -f docker-compose.prod.yml pull
docker compose -f docker-compose.yml -f docker-compose.prod.yml up -d
```

### Step 8 — Restore SQL dumps (authoritative state)

The volume rsync gave you a hot copy that may not be crash-consistent for Postgres.
Replay the dumps over what came up:

```bash
# Pick the most recent file for each service in /mnt/nas/83rr-backup/databases/
# Example with placeholder timestamps — substitute the actual newest file:

# Seafile (in k3s after phase 7; the Compose container after a rollback:
# docker exec -i seafile-db mysql -u root -p"$SEAFILE_DB_ROOT_PASSWORD")
gunzip -c /mnt/nas/83rr-backup/databases/seafile_<ts>.sql.gz | \
  kubectl -n seafile exec -i deploy/seafile-db -- sh -c 'exec mariadb -uroot -p"$MARIADB_ROOT_PASSWORD"'

# Tallied: roles first (the dump's GRANTs and ownership need them). The
# "role tallied already exists" error is expected (the container made it);
# into a fresh container the role statements otherwise all apply.
gunzip -c /mnt/nas/83rr-backup/databases/tallied_globals_<ts>.sql.gz | \
  docker exec -i tallied-db psql -U tallied -d postgres
gunzip -c /mnt/nas/83rr-backup/databases/tallied_<ts>.sql.gz | \
  docker exec -i tallied-db psql -U tallied tallied

# Tasks, Cookbook, Energy Monitor: in k3s since 2026-12-07 (CloudNativePG).
# Scale the app to 0 in MCheli/homelab-k8s first, restore into an empty
# database as postgres (homelab-k8s docs/postgres.md "Backups"), then back to 1.
gunzip -c /mnt/nas/83rr-backup/databases/tasks_<ts>.sql.gz | \
  kubectl -n tasks exec -i tasks-db-1 -c postgres -- psql -U postgres -d tasks -v ON_ERROR_STOP=1
gunzip -c /mnt/nas/83rr-backup/databases/cookbook_<ts>.sql.gz | \
  kubectl -n cookbook exec -i cookbook-db-1 -c postgres -- psql -U postgres -d cookbook -v ON_ERROR_STOP=1
gunzip -c /mnt/nas/83rr-backup/databases/energy_monitor_<ts>.sql.gz | \
  kubectl -n energy-monitor exec -i energy-monitor-db-1 -c postgres -- psql -U postgres -d panel_tool -v ON_ERROR_STOP=1

# Dependency-Track: restore into an EMPTY database with the apiserver
# stopped, restore the deptrack_data volume first, then start the apiserver
# (same or newer DT version; it runs migrations). See docs/dependency-track.md.
docker compose stop deptrack-apiserver
gunzip -c /mnt/nas/83rr-backup/databases/deptrack_<ts>.sql.gz | \
  docker exec -i deptrack-db psql -U dtrack dtrack
```

The Postgres targets need the database to exist (it will, from the volume restore) —
if you're starting from an empty volume, `docker compose -f docker-compose.yml -f docker-compose.prod.yml up -d <db>` first, then
let the app's migrations run, then load the dump.

### Step 9 — Reinstall the backup cron

```bash
crontab -e
# Add:
0 2 * * * /home/mcheli/83rr-poweredge/scripts/backup.sh >> /home/mcheli/83rr-poweredge/logs/backup.log 2>&1
```

### Step 10 — Reconnect external integrations

- **Tallied**: open the UI, reconnect Monarch (token doesn't survive sessions).
  SimpleFin should still authenticate from stored creds.
- **Energy Monitor**: open `https://energy.ops.markcheli.com` — the in-app setup
  screen should pre-fill with the previous ESPHome URL and HA token (decrypted
  from `.env`'s `ENERGY_MONITOR_SECRET_KEY`). Verify connectivity to ESPHome.
- **Cloudflare**: verify DNS still points to your new server's public IP. If the
  IP changed, update via `python scripts/cloudflare_dns_manager.py` (script is in
  the restored project dir; venv: `make setup` in the restored project dir).

### Step 11 — Smoke test

```bash
docker ps                                                 # all services Up (healthy)
curl -I https://www.markcheli.com                         # 200
curl -fsS https://energy.ops.markcheli.com/api/health     # 200 from LAN
docker compose logs --tail 50 | grep -i error             # nothing concerning
```

---

## Testing a restore (without touching production)

The point of testing is to prove the backups are *actually usable* — not just that
files exist. Do this on a separate machine (a VM, a spare laptop, even an old
Raspberry Pi for the small services). **Never restore over the live `/var/lib/docker`
or live volumes.**

### Minimal restore test

This is a "can I bring up Tallied from yesterday's backup" smoke test. Takes ~15
minutes and verifies the most-likely-to-corrupt path (Postgres dumps).

1. **On a sandbox machine** with Docker installed, pick one service and one DB:
   ```bash
   mkdir -p /tmp/restore-test && cd /tmp/restore-test

   # Mount the NAS read-only so you can't accidentally modify it
   sudo mkdir -p /mnt/nas-ro
   sudo mount -t cifs -o ro,credentials=/root/.nas-credentials,vers=3.0 \
     //MarksNAS/Performance /mnt/nas-ro

   # Spin up an isolated Postgres just for this test
   docker run -d --name restore-test-pg \
     -e POSTGRES_USER=tallied -e POSTGRES_PASSWORD=test \
     -e POSTGRES_DB=tallied -p 25432:5432 postgres:16.16-alpine

   # Wait for it to be ready, then load the latest dump
   until docker exec restore-test-pg pg_isready -U tallied; do sleep 1; done
   gunzip -c /mnt/nas-ro/83rr-backup/databases/tallied_*.sql.gz | tail -1 \
     | docker exec -i restore-test-pg psql -U tallied tallied

   # Verify
   docker exec restore-test-pg psql -U tallied tallied -c \
     "SELECT count(*) FROM tenant_f00ffe2e.transactions;"
   ```

2. Repeat with `tasks` and `energy_monitor` substituting database/user/table names.
3. Tear down: `docker rm -f restore-test-pg && sudo umount /mnt/nas-ro`.

If any of those `psql` loads emit errors, you have a corrupted dump and need to
fall back to the volume mirror or an earlier snapshot. Log what you find.

### Full restore test

This is closer to a real DR drill. Plan for half a day.

1. Provision a fresh VM (Ubuntu 24.04, Docker, ≥50 GB disk, ≥8 GB RAM).
2. Follow steps 2–8 of the **Recovery from full device failure** procedure above,
   but:
   - Mount the NAS **read-only** (`-o ro`) to guarantee you can't damage backups
   - Skip step 9 (don't install the backup cron on the test VM)
   - In step 10, do not reconnect Monarch or modify Cloudflare DNS — those would
     touch production state. Just verify the local UI loads and the database is
     populated.
3. Run smoke tests (step 11). Note any errors.
4. After the test, tear down the VM. Don't keep restored copies of `.env` lying
   around on machines you don't control.

### What "passing" means

- All containers start with `(healthy)` status within 5 minutes.
- The Tallied UI shows transactions, the Tasks UI shows tasks, Energy Monitor
  shows breaker mappings.
- Grafana dashboards render with historical data.
- Prometheus targets show recent scrape times (will be stale, but TSDB intact).

If anything fails, fix the backup script before declaring success — silent
backup loss is worse than no backup, because you trust it.

### Cadence

- **Minimal restore test**: monthly. Quick, cheap, catches dump-format regressions.
- **Full restore test**: yearly, or after major architecture changes (new service
  added, Postgres major version upgrade, OS upgrade, etc.). Schedule it like a
  fire drill — pick a calm week, allocate a day.

---

## Improvements queued (not yet implemented)

- Stale entries in `/mnt/nas/83rr-backup/latest/docker-volumes/` from removed
  services (e.g., the JupyterHub leftovers) need a cleanup pass — `rsync --delete`
  doesn't remove sibling dirs that aren't in the sync list.
- Plex media (~2.3 TB) is intentionally not backed up. If you decide it should
  be, plan for a dedicated large-volume target — the NAS is undersized for it.

---

**Last updated**: 2026-12-07 (AI Context stack in k3s: basic-memory index copied through kubectl exec, knowledge and homelab-mcp on k3s PVCs). Earlier: 2026-11-25 (AI Context, basic-memory index and homelab-mcp volume added; backup alerting, Ubuntu 24.04)
