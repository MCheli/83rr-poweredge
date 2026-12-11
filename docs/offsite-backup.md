# Off-site backup — restic to Cloudflare R2

The nightly NAS backup (`scripts/backup.sh`, [BACKUP_RESTORE.md](BACKUP_RESTORE.md))
protects against a dead server, but the NAS sits next to it: a fire, flood,
theft or a ransomware run across the LAN takes both. `scripts/offsite-backup.sh`
copies the important part of the NAS backup, plus a few things it doesn't hold,
to a Cloudflare R2 bucket with [restic](https://restic.net). restic encrypts
and deduplicates on the server before anything leaves it; R2 only ever sees
encrypted packs.

Approved by Mark 2026-12-07: restic to R2, everything except the Plex media
library, ARK saves only.

| | |
|---|---|
| Script | `scripts/offsite-backup.sh` (`init`, `backup`, `forget`, `check`, `restore-test`, `nightly`, `snapshots`, `measure`, `metrics`) |
| Excludes | `infrastructure/offsite-backup/excludes.txt` |
| restic | container `restic/restic:0.20.0`, pinned by digest in the script (bumped by hand, not watchtower) |
| Repository | R2 bucket, S3 API (`RESTIC_REPOSITORY` in the credentials file) |
| Credentials | `~/.config/restic-offsite/env` on the server, mode 600, outside the repo; values in 1Password |
| Schedule | 05:00 UTC daily, after `backup.sh` (02:00) |
| Log | `~/83rr-poweredge/logs/offsite-backup.log` (newest run only) |
| Alerts | cron wrapper → ntfy on failure; OpenSearch `offsite-backup-no-heartbeat` (30 h) |
| Metrics | `logs/textfile/offsite-backup.prom` (snapshot count, repo bytes) and `offsite-restore-test.prom` (last restore test) for node-exporter |

Portability: everything runs in a `docker run --rm` container with the sources
mounted read-only and a fixed hostname (`83rr-poweredge`), so the same command
moves to a Kubernetes CronJob (same image, same env vars from a Secret, same
read-only mounts) without touching the repository or the snapshot history.

---

## What is backed up

The job reads the **copies `backup.sh` already made on the NAS** (consistent:
dumps, not live database files) plus a few small things the NAS copy doesn't
have. Paths in a snapshot start with `/src/...`:

| Snapshot path | Host source | What |
|---|---|---|
| `/src/nas/databases/<svc>_<ts>.sql.gz` | `/mnt/nas/83rr-backup/databases/` | the **newest** dump of each database: seafile (MariaDB, all DBs), tallied, tallied_globals (tallied-db's roles), tasks, cookbook, energy_monitor, deptrack. restic's history keeps the older nights |
| `/src/nas/latest/ai-context` | NAS copy of `/data/ai-context` | notes and RAW vaults with their local git history, scripts, configs, `.secrets` |
| `/src/nas/latest/ai-context-db` | NAS | consistent copy of basic-memory's SQLite index |
| `/src/nas/latest/config` | NAS copy of the repo checkout, `~/letsencrypt`, `/root/.nas-credentials` | includes every untracked secret file in the checkout (`.env`, nginx keys and `.htpasswd`, openclaw runtime data, ARK `GameUserSettings.ini`) |
| `/src/nas/latest/seafile` | NAS copy of `/storage/seafile` | all Seafile libraries (block storage) and seahub data |
| `/src/nas/latest/k3s-volumes` | NAS copies of every k3s PVC that holds state (backup.sh `K3S_VOLUMES`: ntfy, Dependency-Track's KEK, knowledge, session-dispatch, imessage-mcp, control-page's audit log and history, Grafana, Uptime Kuma, energy-monitor, the game worlds, Plex's config) | the whole folder since 2026-12-07 (task #295; before, only ARK, Minecraft and Plex), with the choices the old Docker volumes had: no Prometheus TSDB, no Grafana plugins, no knowledge search index, ARK only its saves, Plex no caches |
| `/src/nas/latest/k3s-pg-dumps/<namespace>/<newest>.sql.gz` | the newest CloudNativePG nightly dump of each namespace whose database backup.sh doesn't already dump into `databases/` | so every database is off-site exactly once: today the three demos (`tasks-demo`, `cookbook-demo`, `tallied-demo`) and anything moved later |
| `/src/nas/latest/docker-volumes/*` | NAS copies of the Docker volumes | grafana, knowledge (`app.sqlite`), minecraft world, ntfy, uptime-kuma, deptrack KEK, energy-monitor, Plex config (databases + `Preferences.xml`), ARK saves; minus the exclusions below. New volumes added to `backup.sh` are included automatically |
| `/src/share` | `/storage/share` | the Samba share (not in the NAS backup) |
| `/src/home/{secrets,config-deptrack,ssh,kube}` | `~/.secrets` (Cloudflare DNS token for certbot), `~/.config/deptrack`, `~/.ssh`, `~/.kube` | small credential files not covered elsewhere |

## What is NOT backed up, and why

| Excluded | Why |
|---|---|
| `/storage/media` (Plex library, ~3.5 TB) | re-rippable; would cost ~$50/month on R2 |
| Live Postgres/MariaDB data dirs, and the NAS's hot copies of them (`*_db_data`) | not crash-consistent; the dumps are the real copy |
| `prometheus_data` | metrics history, ~5 GB churning nightly |
| ARK install (`asa_server_files` except `ShooterGame/Saved`) | ~147 GB that steamcmd downloads again; `Saved/Logs` and ARK's rolling `TheIsland_WP_<date>.ark` copies are dropped too (restic history replaces them) |
| Plex `Cache`, `Codecs`, `Logs`, `Crash Reports`, `Diagnostics`, `Drivers`, `Updates`, `Transcode` | regenerated by Plex |
| Grafana `plugins`, Knowledge `index.sqlite`, `house_transcriber_models` | downloaded or rebuilt on start |
| Repo checkout `logs/`, nginx logs, `__pycache__`, `.DS_Store`, `._*` | noise |
| OpenSearch, Fluent Bit, Docker images | same as the NAS backup ([BACKUP_RESTORE.md](BACKUP_RESTORE.md#what-is-not-backed-up)) |
| `/data/backups`, `/data/backups-manual`, `/data/asa*` | one-off pre-change copies; add to the targets in the script if any becomes important |

**Database roles:** `pg_dump` saves one database, not the cluster's roles.
Since 2026-12-07 `backup.sh` also writes `tallied_globals_<ts>.sql.gz`
(`pg_dumpall --globals-only` of `tallied-db`: Tallied's per-household `tld_*`
roles and the `tallied_app` / `tallied_sql_runner_*` logins, with password
hashes), and the newest one is in every snapshot. After an off-site restore,
load it before the Tallied dump
([BACKUP_RESTORE.md step 8](BACKUP_RESTORE.md#step-8--restore-sql-dumps-authoritative-state)).
The other Docker Postgres clusters hold only their owner role, which the
container creates from its environment.

### Size and cost

Measured 2026-12-07 with `scripts/offsite-backup.sh measure` (a dry run of the
real selection into a throwaway local repository): **178k files, 14.4 GiB
read, 14.0 GiB after deduplication, 12.0 GiB stored** after restic's
compression. Biggest items:

| Item | Size |
|---|---|
| `/storage/share` (three zip archives from January 2026: 7.1 GB, 0.67 GB, 0.36 GB) | 8.2 GB |
| Seafile block storage | 4.1 GB |
| uptime-kuma (`kuma.db`) | 0.69 GB |
| Dependency-Track dump (newest) | 0.58 GB |
| ARK saves (`ShooterGame/Saved`) | ~0.4 GB |
| Plex config (databases, metadata, media thumbnails) | ~0.36 GB |
| Minecraft world | 0.32 GB |
| AI Context vaults + basic-memory index | 0.29 + 0.30 GB |
| Seafile dump (newest) | 27 MB |

R2 Standard is $0.015/GB-month after the first 10 GB, with free egress, so a
restore or `check` costs only operations. First month: ~12.9 GB → about
$0.05/month. Most of the set (Seafile, the share) barely changes; growth is
mostly the nightly database dumps, and the Dependency-Track dump (~575 MB
gzipped, a new file every night that doesn't deduplicate) dominates it: with 7
daily + 4 weekly + 6 monthly snapshots kept, about 17 of them, ~10 GB, so a
steady state around 23 GB, roughly **$0.20/month**.

---

## Credentials

The job reads `~/.config/restic-offsite/env` on the server (mode 600; the
script refuses anything looser). It is a docker `--env-file`: one `KEY=value`
per line, no quotes, no `export`:

```
RESTIC_REPOSITORY=s3:https://<account-id>.r2.cloudflarestorage.com/<bucket>
RESTIC_PASSWORD=<repository password>
AWS_ACCESS_KEY_ID=<R2 API token: access key id>
AWS_SECRET_ACCESS_KEY=<R2 API token: secret access key>
AWS_DEFAULT_REGION=auto
```

The values live in **1Password, vault Agents, item "R2 offsite backup
(restic)"**, and nowhere in this repo (it is public). The R2 API token should be
scoped to this one bucket (Object Read & Write).

**`RESTIC_PASSWORD` is the only key to the data.** If it is lost, the backup is
unreadable. It must stay in 1Password (and ideally a second, offline place).

Create the file (on the server, with the values from 1Password):

```bash
mkdir -p ~/.config/restic-offsite && chmod 700 ~/.config/restic-offsite
install -m 600 /dev/null ~/.config/restic-offsite/env
# then fill it in with an editor; never paste the values into a shell command line
```

## First run

```bash
cd ~/83rr-poweredge
scripts/offsite-backup.sh init           # creates the repository (no-op if it exists)
scripts/offsite-backup.sh backup         # first upload: the whole set, can take hours
scripts/offsite-backup.sh restore-test   # restore samples, compare checksums
scripts/offsite-backup.sh snapshots
```

### Upload limit

`OFFSITE_LIMIT_UPLOAD_KIB` caps restic's uploads at that many KiB/s
(`--limit-upload`) for any subcommand; unset or empty means no limit, which is
what cron uses. Use it when a big upload must not fill the home uplink, e.g.
the first backup on a working day at about 40 Mbit/s, run in the background so
it survives the ssh session (only `nightly` writes the log by itself):

```bash
OFFSITE_LIMIT_UPLOAD_KIB=5000 setsid nohup scripts/offsite-backup.sh backup \
    > logs/offsite-backup.log 2>&1 < /dev/null &
tail -f logs/offsite-backup.log
```

A manual `backup` sends no heartbeat; only `nightly` does. After a manual
first backup and a passing `restore-test`, send one by hand with
`scripts/offsite-backup.sh heartbeat`, so the monitor doesn't page before the
first nightly run.

Then uncomment the `offsite-backup` line in `infrastructure/cron/crontab` and
install the crontab ([cron README](../infrastructure/cron/README.md)), and turn
on the heartbeat monitor: set `"enabled": true` in
`infrastructure/opensearch/config/alerting/monitors/offsite-backup-no-heartbeat.json`
and run `apply-monitors.py offsite-backup-no-heartbeat`.

Done 2026-12-07: first backup (capped at 5000 KiB/s), restore test, manual
heartbeat, cron line installed, monitor enabled.

## Schedule

```
0 5 * * * /home/mcheli/83rr-poweredge/scripts/cron-notify.sh offsite-backup /home/mcheli/83rr-poweredge/scripts/offsite-backup.sh nightly >/dev/null 2>&1
```

`nightly` does, in order:

1. Waits while `backup.sh` is still running (it takes no lock, so the script
   looks for its process), for up to 2 hours; after that it fails rather than
   back up a half-written NAS copy. It also fails if the NAS isn't mounted.
2. `backup`: one snapshot, tag `nightly`, host `83rr-poweredge`. Parent
   snapshots are found by host + tag (the dump file names change nightly) and
   `--ignore-inode` keeps CIFS inode churn from forcing a full re-read.
3. `forget --keep-daily 7 --keep-weekly 4 --keep-monthly 6`; on Sundays with
   `--prune` (pruning rewrites packs, so only weekly to limit R2 operations).
4. Sundays only: `check --read-data-subset=5%` and `restore-test` (restores the
   newest Tasks dump and a random Seafile block, compares SHA-256 with the NAS
   copy, deletes the temp dir; a mismatch fails the run). Every restore test,
   pass or fail, writes `logs/textfile/offsite-restore-test.prom`:
   `homelab_offsite_restore_test_success` (1/0) and
   `homelab_offsite_restore_test_timestamp_seconds`.
5. `metrics` (non-fatal): `restic snapshots` + `restic stats --mode raw-data`
   into `logs/textfile/offsite-backup.prom`: `homelab_offsite_snapshots`,
   `homelab_offsite_repo_bytes` (compressed, deduplicated bytes in R2) and
   `homelab_offsite_metrics_timestamp_seconds`. `offsite-backup.sh metrics`
   refreshes them by hand without a backup (it reads only the repository's
   index and snapshot files).
6. Sends the OpenSearch heartbeat (`container_name: offsite-backup-heartbeat`,
   `event_type: offsite_backup_completed`).

Only one run at a time (`flock` on `logs/offsite-backup.lock`). The restic
containers are named `offsite-restic-<restic command>-<pid>` (and
`offsite-restic-measure-<pid>`), so `docker ps` shows what is running.

## Alerts

- **Cron wrapper**: any failure (NAS not mounted, `backup.sh` overrunning,
  credentials missing, restic error, unreadable source file, restore mismatch)
  exits non-zero, and `cron-notify.sh` pushes "cron job failed: offsite-backup"
  to ntfy once per failure streak, then "recovered".
- **OpenSearch `offsite-backup-no-heartbeat`**: no successful run in 30 hours
  (priority 4). Catches a removed cron line or a job that never starts.
- The log of the newest run: `~/83rr-poweredge/logs/offsite-backup.log`.

---

## Restore

All restic commands below run through the script's container, so nothing has
to be installed. For an ad-hoc restic command use the same `docker run` the
script uses, e.g.:

```bash
docker run --rm --env-file ~/.config/restic-offsite/env --user "$(id -u):$(id -g)" \
  -v "$PWD/restore:/restore" restic/restic:0.20.0 \
  restore latest --host 83rr-poweredge --tag nightly --target /restore \
  --include /src/nas/latest/ai-context/notes/03-diary/2026-12-06.md
```

Files land under `restore/src/...`, mirroring the snapshot paths. `ls latest
/src/nas/databases` (same `docker run`, command `ls`) lists the dumps in the
newest snapshot; `snapshots` lists every night that is kept.

### Disaster recovery: new machine, only 1Password + R2

Assumes the server **and** the NAS are gone. You need: any Linux machine with
Docker, the 1Password item "R2 offsite backup (restic)", and internet access.

1. **Bootstrap the OS** as in [BACKUP_RESTORE.md step 1](BACKUP_RESTORE.md#step-1--bootstrap-the-os)
   (Ubuntu 24.04, Docker, user `mcheli` uid 1000, `git`).
2. **Credentials file**: create `~/.config/restic-offsite/env` (mode 600) from
   1Password as in [Credentials](#credentials).
3. **Pull everything from R2** into a staging directory (about the size of the
   measured set; free egress):
   ```bash
   mkdir -p ~/restore
   docker run --rm --env-file ~/.config/restic-offsite/env --user "$(id -u):$(id -g)" \
     -v ~/restore:/restore restic/restic:0.20.0 \
     restore latest --host 83rr-poweredge --tag nightly --target /restore --verify
   ```
   `~/restore/src/nas/` now has the same layout as `/mnt/nas/83rr-backup/`
   (`latest/...` and `databases/` with one dump per service), so the NAS
   runbook applies with that path in place of `/mnt/nas/83rr-backup`.
4. **Repo checkout and secrets**:
   `git clone https://github.com/MCheli/83rr-poweredge ~/83rr-poweredge`, then
   copy the untracked files over it:
   `rsync -a ~/restore/src/nas/latest/config/83rr-poweredge/ ~/83rr-poweredge/`
   (`.env`, nginx certificates and keys, `.htpasswd`, openclaw data, ARK config).
   `~/restore/src/home/secrets/cloudflare.ini` goes back to `~/.secrets/`
   (mode 600) for certbot; `~/restore/src/nas/latest/config/letsencrypt/` to
   `~/letsencrypt/`.
5. **Seafile, AI Context, Docker volumes**: follow
   [BACKUP_RESTORE.md steps 5, 6 and 6b](BACKUP_RESTORE.md#step-5--restore-seafile-blob-storage)
   with `~/restore/src/nas` as the source. Two differences: the `*_db_data`
   and `prometheus_data` volumes are not in the off-site copy (create them
   empty and let the containers initialise them), and the ARK volume holds only
   `ShooterGame/Saved` (the container downloads the game on first start, then
   uses the restored saves).
6. **Bring the stack up** ([step 7](BACKUP_RESTORE.md#step-7--bring-the-stack-up)),
   then **replay the dumps** into the fresh databases
   ([step 8](BACKUP_RESTORE.md#step-8--restore-sql-dumps-authoritative-state))
   from `~/restore/src/nas/databases/`. For Tallied, load
   `tallied_globals_<ts>.sql.gz` (the roles) before `tallied_<ts>.sql.gz`.
7. **The Samba share**: `rsync -a ~/restore/src/share/ /storage/share/`.
8. **NAS**: when a new NAS exists, `~/restore/src/nas/latest/config/nas-credentials`
   is the old mount credential; mount it and re-run `backup.sh`.
9. Reconnect the integrations and smoke test as in
   [BACKUP_RESTORE.md steps 10–11](BACKUP_RESTORE.md#step-10--reconnect-external-integrations),
   reinstall the crontab, and point `offsite-backup.sh` at the same R2
   repository: new snapshots continue the same history.

### Restore one file or one database

```bash
# Which nights exist
scripts/offsite-backup.sh snapshots
# One file from a given snapshot id (from the list) into ./restore
docker run --rm --env-file ~/.config/restic-offsite/env --user "$(id -u):$(id -g)" \
  -v "$PWD/restore:/restore" restic/restic:0.20.0 \
  restore <snapshot-id> --target /restore --include /src/nas/databases/tasks_<ts>.sql.gz
```

Compare before you replace anything live, and write AI Context notes back
through basic-memory rather than copying files into the vault.

---

## Maintenance

- **Bump restic**: `docker pull restic/restic:<new>` on the server,
  `docker buildx imagetools inspect restic/restic:<new>` for the index digest,
  update `RESTIC_IMAGE` in the script, run `snapshots` and `restore-test`.
- **Change what is included**: edit `NAS_TARGETS` / `OPTIONAL_SOURCES` in the
  script or `infrastructure/offsite-backup/excludes.txt`, then run `measure`
  to see the effect before the next night.
- **Rotate the R2 token**: create a new bucket-scoped token in Cloudflare,
  update 1Password and the env file, run `snapshots`, delete the old token.
  Rotating the repository password: `restic key add` / `key remove` (same
  `docker run`), and update 1Password first.
