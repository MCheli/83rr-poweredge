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
| Script | `scripts/offsite-backup.sh` (`init`, `backup`, `forget`, `check`, `restore-test`, `nightly`, `db-4h`, `snapshots`, `measure`, `metrics`) |
| Excludes | `infrastructure/offsite-backup/excludes.txt` |
| restic | container `restic/restic:0.20.0`, pinned by digest in the script (bumped by hand, not watchtower) |
| Repository | R2 bucket, S3 API (`RESTIC_REPOSITORY` in the credentials file) |
| Credentials | `~/.config/restic-offsite/env` on the server, mode 600, outside the repo; values in 1Password |
| Schedule | 05:00 UTC daily, after `backup.sh` (02:00); `db-4h` every 4 hours at :45 (01:45 ... 21:45) |
| Snapshot tags | `nightly` (from the NAS copy), `nas-fallback` (the NAS was missing: from the server's own folders), `db-4h` (app database dumps only) |
| Log | `~/83rr-poweredge/logs/offsite-backup.log` and `offsite-backup-db.log` (newest run only) |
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
| `/src/nas/latest/docker-volumes/*` | NAS copies of the old Docker volumes, frozen since the volumes were deleted on 2026-12-16 (Tasks #290) | grafana, knowledge (`app.sqlite`), minecraft world, ntfy, uptime-kuma, deptrack KEK, energy-monitor, Plex config (databases + `Preferences.xml`), ARK saves; minus the exclusions below. New volumes added to `backup.sh` are included automatically |
| `/src/nas/latest/k3s-state` | NAS copy of `/data/k3s-state-backup` (root timer `k3s-state-backup`, 01:45 UTC, host-apply) | the k3s SQLite datastore (consistent copy), server token, `tls.tar`, `secrets.json` (the Secrets no controller owns). Since 2026-12-16 (DR gap 12); restore: [BACKUP_RESTORE.md](BACKUP_RESTORE.md#cluster-only-secrets-and-the-k3s-state) |
| `/src/nas/pre-upgrade-<date>` | the **newest** `pre-upgrade-*` folder on the NAS | dumps and volume tarballs taken before an upgrade; they exist only on the NAS (DR gap 8). Older ones stay in older snapshots until retention drops them |
| `/src/ha-backups/<name>.tar` (+ `_meta.json`) | the newest 3 in `/mnt/critical/ha_backup_home` (NAS share `Critical`, mounted read-only by host-apply's `mnt-critical.automount`) | Home Assistant's daily backups (its Synology DSM backup agent writes them there; ~0.56 GB each, already encrypted by HA, so HA's backup encryption key is needed to restore them). A missing share or a newest backup over 50 h old is a ntfy warning, not a failure. Since 2026-12-16 (DR gap 2) |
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
| OpenSearch, Fluent Bit, Docker images | same as the NAS backup ([BACKUP_RESTORE.md](BACKUP_RESTORE.md#what-the-nas-copy-holds)) |
| `/data/backups`, `/data/backups-manual`, `/data/asa*` | one-off pre-change copies; add to the targets in the script if any becomes important |

**Database roles:** `pg_dump` saves one database, not the cluster's roles.
Since 2026-12-07 `backup.sh` also writes `tallied_globals_<ts>.sql.gz`
(`pg_dumpall --globals-only` of `tallied-db`: Tallied's per-household `tld_*`
roles and the `tallied_app` / `tallied_sql_runner_*` logins, with password
hashes), and the newest one is in every snapshot. After an off-site restore,
load it before the Tallied dump
([BACKUP_RESTORE.md](BACKUP_RESTORE.md#one-database-postgres-cloudnativepg)).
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

Added 2026-12-16 (prices as of Dec 2026: Standard $0.0185/GB-month, Class A
operations $4.50/million, free egress): the Home Assistant backups are new
encrypted files every day, so the retained snapshots hold about 19 distinct
ones, ~11 GB, **~$0.20/month**; the pre-upgrade folder 1.1 GB once (~$0.02);
the k3s state copy (44 MB, partly deduplicated) a few cents at most; `db-4h`
under 1 MB a run and ~30 operations, ~5,000 Class A operations a month
(**~$0.02**, inside R2's free monthly allowance). So roughly **$0.45/month** in all.

## When the NAS is missing (fallback)

Since 2026-12-16 (DR gap 1) a NAS that is down no longer stops the off-site
copy. When `/mnt/nas` is not mounted, `backup` reads the same data straight
from the server, each folder mounted at the path it has in the NAS copy, so
the snapshot looks the same and the restore steps don't change:

| Snapshot path | Read from |
|---|---|
| `/src/nas/databases/` | `/data/offsite-fallback/databases/`: fresh Seafile MariaDB and Tallied roles dumps made by the run, plus hard links to the newest CloudNativePG dump of Tallied, Tasks, cookbook, energy-monitor and Dependency-Track under backup.sh's names |
| `/src/nas/latest/k3s-pg-dumps/` | `/data/k3s-pg-dumps` (the newest dump of the demos) |
| `/src/nas/latest/ai-context` | `/data/ai-context`, without basic-memory's live index (it rebuilds from the notes; no `ai-context-db` in a fallback) |
| `/src/nas/latest/seafile` | `/storage/seafile` (without logs) |
| `/src/nas/latest/config/{83rr-poweredge,letsencrypt,nas-credentials}` | the checkout (with `.env`; no `.git`, `venv`, `node_modules`), `~/letsencrypt`, `/root/.nas-credentials` |
| `/src/nas/latest/k3s-state` | `/data/k3s-state-backup` |
| `/src/nas/latest/k3s-volumes/<ns>_<pvc>` | each `K3S_VOLUMES` PVC (`scripts/lib/k3s-volumes.sh`) under `/data/k3s/storage` |

Left out of a fallback: the frozen Docker volume copies, the Home Assistant
backups and the pre-upgrade folders (all on the NAS). The snapshot is tagged
`nas-fallback`; restic runs as root in its container (the PVCs and Seafile's
files belong to several users) with its own cache
(`~/.cache/restic-offsite-fallback`). The run sends a **priority 4 ntfy push**
("off-site backup ran WITHOUT the NAS") and still sends the heartbeat (with
`"mode":"fallback"`), because the off-site copy is current. Retention is the
same 7/4/6 per tag.

Test without unmounting the NAS: `OFFSITE_NAS_MOUNT=/nonexistent
scripts/offsite-backup.sh backup` (the push then says it was a test), and
`OFFSITE_NAS_MOUNT=/nonexistent scripts/offsite-backup.sh restore-test` checks
the newest fallback snapshot.

## Every 4 hours: app databases (db-4h)

The CloudNativePG dumps of Tasks, Tallied, cookbook and energy-monitor run
every 4 hours since 2026-12-16 (homelab-k8s `apps/<app>/pg-dump.yaml`,
01:30, 05:30, ... 21:30 UTC; Dependency-Track and the demos stay nightly).
`offsite-backup.sh db-4h` (cron at :45 of the same hours) sends the newest
dump of each plus a fresh `pg_dumpall --globals-only` of `tallied-db` to R2
with the tag `db-4h`, then keeps every such snapshot of the last 31 days
(about 186; before 2026-12-16 the last 12) and forgets older ones (the Sunday
prune frees their data; [retention and bucket locks](#retention-and-bucket-locks)). So the off-site copy of the app data is at most
about 4 hours old. Its 05:45 run waits for the nightly's lock. The dump
folders stay bounded: each CronJob deletes its dumps after 7 days.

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
   back up a half-written NAS copy. If the NAS isn't mounted it doesn't wait
   or fail: it backs up from the server's own folders instead
   ([fallback](#when-the-nas-is-missing-fallback)).
2. `backup`: one snapshot, tag `nightly` (`nas-fallback` without the NAS), host `83rr-poweredge`. Parent
   snapshots are found by host + tag (the dump file names change nightly) and
   `--ignore-inode` keeps CIFS inode churn from forcing a full re-read.
3. `forget --keep-within 31d --keep-daily 7 --keep-weekly 4 --keep-monthly 6`
   (tags `nightly` and `nas-fallback`, each its own group); on Sundays with
   `--prune --max-unused unlimited` (only weekly, to limit R2 operations). Why
   these flags: [retention and bucket locks](#retention-and-bucket-locks).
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

## Retention and bucket locks

DR gap 17 (Mark said yes 2026-12-16): R2 **bucket lock rules** stop anyone
holding the server's R2 key (an attacker on the server, ransomware) from
deleting or overwriting the last 30 days of backups. R2 refuses a delete or
overwrite under a locked prefix with HTTP 409 until the object is older than the
rule's duration. R2 has no S3 Object Lock or versioning; these rules are the
only lock it has. Changing them needs an Admin token, which the server doesn't hold.

The repository is the **root of bucket `83rr-offsite-backup`** (no path after
the bucket in `RESTIC_REPOSITORY`), so the prefixes are restic's own folders:

| Rule name | Prefix | Duration | Why |
|---|---|---|---|
| `lock-data` | `data/` | 30 days | the packs: the backed-up data |
| `lock-snapshots` | `snapshots/` | 30 days | the snapshot files |
| `lock-keys` | `keys/` | indefinite | the key files: without one the repository can't be opened |
| `lock-config` | `config` | indefinite | the repository's config file |

Deliberately **not** locked: `locks/` (restic creates and deletes a lock file
every run) and `index/` (prune rewrites it; `restic repair index` rebuilds it
from the packs if it is ever deleted). The rules are added in the Cloudflare
dashboard (R2 → bucket → Settings → Bucket lock rules) or with `wrangler r2
bucket lock add` from Mark's own machine, **never from the server**.

How restic (0.20.0) behaves under the locks, and what the script does about it:

- `forget` fails as a whole if it can't delete a snapshot file, and then
  skips the prune. So **no forget policy may ever pick a snapshot younger than
  31 days**: both forgets carry `--keep-within 31d` (`KEEP_WITHIN` in the
  script; the nightly also keeps 7 daily, 4 weekly and 6 monthly, so it keeps
  at least what it kept before; `db-4h` keeps only the last 31 days). restic
  measures `--keep-within` from the newest snapshot of the group, which is
  never newer than now, so it always keeps at least every snapshot of the last
  31 days. The extra day covers the hours between a snapshot's time (its start)
  and the moment its files finished uploading, which is when the lock clock starts.
- `prune` only warns about a pack it can't delete (it is tried again on a later
  run), but aborts if it can't delete an index file (`index/` stays unlocked).
  `--max-unused unlimited` stops it from repacking partly used packs, which
  would mean deleting young packs. Packs that only forgotten snapshots used are
  at least 31 days old, so they can be deleted. Cost: some unused space stays
  in partly used packs. With large dump files that is little.
- Never shorten `KEEP_WITHIN` below the lock's duration + 1 day, never back-date
  a snapshot (`--time`) and never `restic copy` into this repository: either
  would break "snapshot age = upload age".
- `keys/` is locked indefinitely, so `restic key remove` (and `key passwd`)
  will fail: a repository password can be added but never revoked.

Checked on 2026-12-16 before the locks were added: `forget --dry-run` with the
new policies against the live repository kept all 10 snapshots (all under 31
days old). In a throwaway local repository with 200 days of back-dated nightly
snapshots, 40 days of 4-hourly `db-4h` ones and two `nas-fallback` ones, the
youngest snapshot either policy would remove was 31.0 days old. The nightly
policy kept 35 (the old one kept 14, all of them among the 35) and db-4h kept 186.

Cost of the longer retention (prices as of Dec 2026, $0.0185/GB-month above
the free 10 GB; deletes are free): within the last 31 days the nightly now
keeps all ~31 snapshots instead of ~10. Each night holds ~1.15 GB that doesn't
deduplicate (the Dependency-Track dump ~575 MB and a Home Assistant backup
~580 MB), so about **24 GB more, ~$0.45/month** (≈ $0.90/month in all). The
~186 `db-4h` snapshots hold about 130 MB (under a cent a month) and the same
operations as before.

## Alerts

- **NAS missing**: the run still succeeds from the server's own folders and
  pushes "off-site backup ran WITHOUT the NAS" (ntfy priority 4) every time.
- **Warnings** (ntfy priority 3, run not failed): the Home Assistant share
  unreachable or its newest backup over 50 h old; a `db-4h` dump over 6 h old.
- **Cron wrapper**: any failure (`backup.sh` overrunning,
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

The full runbook (hardware, k3s, Argo CD, Secrets, data in order of
importance) is in [BACKUP_RESTORE.md](BACKUP_RESTORE.md#total-loss-server-and-nas)
and, in more depth, in the AI Context note "DR plan - total loss of server and
NAS". The R2 part:

1. Create `~/.config/restic-offsite/env` (mode 600) from 1Password as in
   [Credentials](#credentials).
2. Pick the newest full snapshot: `nightly` or, if the NAS died first,
   `nas-fallback` (same layout). `db-4h` snapshots hold only newer app dumps.
   ```bash
   R="docker run --rm --env-file $HOME/.config/restic-offsite/env --user $(id -u):$(id -g) -v $HOME/restore:/restore restic/restic:0.20.0"
   mkdir -p ~/restore
   $R snapshots --host 83rr-poweredge
   $R restore <snapshot-id> --target /restore --verify
   ```
   A fallback snapshot holds root-owned files: restore it with `--user 0:0`
   and `sudo chown` afterwards, or ownership is lost.
3. `~/restore/src/nas/` then has the layout of `/mnt/nas/83rr-backup/`
   (`latest/...`, `databases/`), so BACKUP_RESTORE.md applies with that path.
   Newer app dumps: `$R restore latest --tag db-4h --target /restore`
   (files under `/restore/src/k3s-pg-dumps/<app>/` and `/restore/src/db-4h/`).
   Home Assistant backups: `/restore/src/ha-backups/` (restore them in HA's
   onboarding with HA's own backup encryption key).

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
  The token must stay an **Object Read & Write** token scoped to this one
  bucket (an Admin token could remove the bucket locks).
  Rotating the repository password: `restic key add` (same `docker run`),
  update 1Password first. Under the bucket lock `key remove` fails, so the
  old password stays valid ([retention and bucket locks](#retention-and-bucket-locks)).
