# Backup & Restore — 83RR PowerEdge (k3s era)

What is backed up, where, and how to get it back. The scripts are the
authority (`scripts/backup.sh`, `scripts/offsite-backup.sh`,
`infrastructure/host-apply/managed/bin/k3s-state-backup`); if this page and a
script disagree, read the script. The full disaster-recovery runbooks (total
loss, NAS loss, account lockout, what a rebuild needs from 1Password) are the
AI Context notes under `02-systems/disaster-recovery/` ("Disaster recovery -
overview", "DR plan - total loss of server and NAS", "DR plans - other
contingencies", "DR gaps and fixes").

Rewritten 2026-12-16 for k3s; the Compose-era procedure is in git history.

---

## The three copies

| Copy | When (UTC) | Where | What |
|---|---|---|---|
| CloudNativePG dumps | Tasks, Tallied, cookbook, energy-monitor every 4 h (01:30, 05:30, ... 21:30); Dependency-Track and the demos 01:30 | `/data/k3s-pg-dumps/<app>/` on the server, 7 days kept (each CronJob deletes older ones; homelab-k8s `apps/<app>/pg-dump.yaml`) | `pg_dump` of each app database |
| k3s state copy | 01:45 (`k3s-state-backup.timer`, root, host-apply) | `/data/k3s-state-backup/` (root:mcheli 0750) | the k3s SQLite datastore (consistent copy), server token, `tls.tar`, `secrets.json` (the Secrets no controller owns) |
| NAS backup (`backup.sh`) | 02:00, about 2 h | `//MarksNAS/Performance/83rr-backup/` at `/mnt/nas` | everything below; `latest/` mirrored, `daily/` (7), `weekly/` (4), `monthly/` (3) hard-link snapshots, 14 dumps per series in `databases/` |
| Off-site (`offsite-backup.sh`) | 05:00 (`nightly`), and every 4 h at :45 (`db-4h`) | Cloudflare R2, restic-encrypted | the NAS copy (minus Plex media, Prometheus TSDB, the ARK install), the newest 3 Home Assistant backups and the newest `pre-upgrade-*` folder; without the NAS, the same data straight from the server (tag `nas-fallback`). Details and costs: [offsite-backup.md](offsite-backup.md) |

### What the NAS copy holds

| NAS path | Source | Notes |
|---|---|---|
| `databases/<series>_<ts>.sql.gz` | `backup.sh` dumps through `kubectl exec`: `seafile` (MariaDB, all DBs), `tallied`, `tallied_globals` (Tallied's roles: `pg_dumpall --globals-only`), `tasks`, `cookbook`, `energy_monitor`, `deptrack` | the authoritative copy of each database |
| `latest/k3s-pg-dumps/<app>/` | `/data/k3s-pg-dumps` | the CronJob dumps (7 days), incl. the demos |
| `latest/k3s-volumes/<ns>_<pvc>/` | every PVC in `scripts/lib/k3s-volumes.sh` (ntfy, deptrack KEK, knowledge, prometheus, grafana, minecraft, asa, plex config, energy-monitor, uptime-kuma, session-dispatch, imessage-mcp, control-page ×2) | live copies of SQLite apps (WAL files included); restore owners per pod uid |
| `latest/k3s-state/` | `/data/k3s-state-backup` | see [Cluster-only Secrets and the k3s state](#cluster-only-secrets-and-the-k3s-state) |
| `latest/config/` | the server checkout (with `.env`, nginx certs, `.htpasswd`, openclaw state), `~/letsencrypt`, `/root/.nas-credentials` | secrets in clear, like `latest/k3s-state` |
| `latest/seafile/` | `/storage/seafile` | Seafile libraries (blocks) and seahub data |
| `latest/ai-context/`, `latest/ai-context-db/memory.db.gz` | `/data/ai-context`; basic-memory's index via the SQLite backup API | the notes and RAW vaults with their git history |
| `latest/docker-volumes/` | the old Compose volumes (deleted on the server 2026-12-16, Tasks #290) | their last frozen copies as of each app's cutover, no longer updated; not current data |
| `pre-upgrade-<date>/` | by hand before an upgrade | the newest one also goes off-site |

Home Assistant writes its own encrypted daily backups (14 kept) to another NAS
share, `Critical/ha_backup_home`, through its Synology DSM backup agent; the
server mounts that share read-only at `/mnt/critical` (host-apply
`mnt-critical.automount`) only to send the newest three off-site. Restoring
one needs HA's backup encryption key.

**Not backed up, on purpose:** Plex media (`/storage/media`, ~3.5 TB; Mark
decided losing it is acceptable), OpenSearch's logs, container images (the
edge image is built by CI and published to ghcr), the CNPG data directories
(the dumps are the copy), the local image registry.

---

## Is it working?

- **83rr control**, Backups tab (or the connector's `control_backups`): last
  success of the NAS backup, the off-site job and the database dumps.
- **Alerts** (ntfy): a failed cron job (any of `backup`, `offsite-backup`,
  `offsite-backup-db`, `k3s-state-backup`), OpenSearch `backup-no-heartbeat`
  (26 h, priority 5) and `offsite-backup-no-heartbeat` (30 h), Grafana
  `hl-backup-stale`, "off-site backup ran WITHOUT the NAS" (priority 4).
- **Which step failed**, readable by any account:
  `tail -n 30 /data/backup-status/backup-steps.log` (one line per step and an
  `END` line per run; Tasks #457). The full log is `~/83rr-poweredge/logs/backup.log`.
- `backup.sh` records a failure (no heartbeat) when a CNPG dump or the k3s
  state copy is over 26 h old, a listed PVC is missing, or a mirror fails
  twice (one retry after a NAS hiccup, `scripts/lib/backup-mirror.sh`).
- `./scripts/backup.sh --dry-run` shows what a run would copy and prune;
  `--only ai-context` and `--only k3s-state` run one part.
- Every Sunday the off-site job restores the newest Tasks dump and a random
  Seafile block from R2 and compares checksums.

### The NAS is down

`backup.sh` tries `sudo mount /mnt/nas` and fails the run (alerts as above).
The off-site job no longer stops: it backs up from the server's own folders
with the tag `nas-fallback` and pushes a priority 4 alert, so R2 stays current
while the NAS is fixed. Nothing to do by hand; once the NAS is back the next
02:00 run catches up (or run `backup.sh` by hand). The mount comes back by itself:
host-apply's `nas-mount-retry.timer` remounts `/mnt/nas` within about 2 minutes of
the NAS answering on SMB, and `/mnt/critical` is an automount. The Home Assistant backups
can't go off-site while the NAS is down (they live there).

---

## Restoring

Always scale the app to 0 first (`kubectl -n <app> scale deploy/<app>
--replicas=0`; Argo CD ignores `replicas` only for the single-writer apps,
otherwise pause auto-sync with 83rr control's action or a homelab-k8s PR),
restore, then scale back up. Restore into a temp dir and compare before
replacing anything live. Source below is `/mnt/nas/83rr-backup`; from R2 it is
`~/restore/src/nas` after a restic restore ([offsite-backup.md](offsite-backup.md#restore)).

### One database (Postgres, CloudNativePG)

Into an empty database as `postgres` (homelab-k8s `docs/postgres.md`
"Backups"; `make k8s-psql a=<app>` to look first):

```bash
gunzip -c /mnt/nas/83rr-backup/databases/tasks_<ts>.sql.gz \
  | kubectl -n tasks exec -i tasks-db-1 -c postgres -- psql -U postgres -d tasks -v ON_ERROR_STOP=1
```

Same for `cookbook` (db `cookbook`), `energy-monitor` (db `panel_tool`),
`tallied` (db `tallied`) and the demos (`latest/k3s-pg-dumps/<app>/`). A dump
newer than last night's is in `/data/k3s-pg-dumps/<app>/` (every 4 h) or in
R2's `db-4h` snapshots.

- **Tallied**: load its roles first. In CloudNativePG keep only the role lines
  that aren't the operator's own:
  `gunzip -c tallied_globals_<ts>.sql.gz | grep -E '^(CREATE ROLE|ALTER ROLE|GRANT) ' | grep -vE '^(CREATE|ALTER) ROLE (postgres|streaming_replica|tallied)( |;)' | grep -vE '^GRANT .* TO (postgres|tallied)( |;)' | sed -E 's/ GRANTED BY tallied;$/ GRANTED BY postgres;/' | kubectl -n tallied exec -i tallied-db-1 -c postgres -- psql -U postgres -d postgres`
  then the `tallied_<ts>` dump. Reconnect Monarch in the UI afterwards.
- **Dependency-Track**: restore the `deptrack-data` PVC (its KEK keyset)
  together with the dump, apiserver stopped, same or newer DT version
  (`docs/dependency-track.md`).

### Seafile's MariaDB

```bash
gunzip -c /mnt/nas/83rr-backup/databases/seafile_<ts>.sql.gz \
  | kubectl -n seafile exec -i deploy/seafile-db -- sh -c 'exec mariadb -uroot -p"$MARIADB_ROOT_PASSWORD"'
```
Its files: `sudo rsync -a /mnt/nas/83rr-backup/latest/seafile/ /storage/seafile/`.

### One PVC

```bash
pv=$(kubectl -n <ns> get pvc <pvc> -o jsonpath='{.spec.volumeName}')
dest=$(kubectl get pv "$pv" -o jsonpath='{.spec.hostPath.path}{.spec.local.path}')
sudo rsync -a --delete /mnt/nas/83rr-backup/latest/k3s-volumes/<ns>_<pvc>/ "$dest/"
sudo chown -R <uid>:<gid> "$dest"   # ntfy 1000:1000, deptrack 1000:0, prometheus 65534:65534, grafana 472:0, session-dispatch 10001:10001, minecraft 1000:1000
```

### AI Context

`rsync -a /mnt/nas/83rr-backup/latest/ai-context/ /data/ai-context/` before
basic-memory and knowledge start (`chmod 700 /data/ai-context/.secrets`), and
optionally `gunzip -c latest/ai-context-db/memory.db.gz >
/data/ai-context/state/basic-memory/config/memory.db` (otherwise it reindexes).
One note: copy it from `daily/<date>/ai-context/...` to a temp dir and write it
back through basic-memory (`bm_write`), never into the vault directly.
Anything newer than the backup is in MCheli/notes (git) or the Seafile
"AI Context" library.

### Cluster-only Secrets and the k3s state

About 15 Secrets exist only in the cluster: no source in `.env`, 1Password or
git (Argo CD's deploy key `argocd/repo-homelab-k8s`, `ghcr-pull` in many
namespaces, the alert-responder and connector tokens, control-page auth and
signing keys, agents' `github-token` / `github-signing` / `r630-ssh`, ...).
Since 2026-12-16 the root timer `k3s-state-backup` (host-apply, 01:45 UTC)
writes `/data/k3s-state-backup/`, which `backup.sh` copies to
`latest/k3s-state/` and the off-site job to R2:

| File | What |
|---|---|
| `secrets.json` | every Secret without an `ownerReferences` entry (operators and k3s remake the owned ones), minus service-account tokens and Helm release records; metadata trimmed to name, namespace, labels and annotations. A `kubectl` List |
| `state.db` | the k3s SQLite datastore (kine), copied with SQLite's online backup API and checked with `PRAGMA quick_check` |
| `token` | the k3s server token (k3s needs it to read the datastore's encrypted bootstrap data) |
| `tls.tar` | `/data/k3s/server/tls`: the cluster CAs and keys |
| `MANIFEST` | sizes and the Secret count (no values) |

Every file holds secrets in clear (like `.env`): copy them only as files, never
`cat` them. Never print a Secret's value; list names only.

**Rebuild from GitHub (the normal path):** install k3s and Argo CD as homelab-k8s
`docs/runbook.md` says, then put the old Secrets back before or while Argo CD
creates the apps. `kubectl create` only adds Secrets that don't exist yet, so a
Secret the new cluster already made is never overwritten:

```bash
S=/mnt/nas/83rr-backup/latest/k3s-state/secrets.json      # or ~/restore/src/nas/latest/k3s-state/secrets.json
jq -r '.items[] | "\(.metadata.namespace)/\(.metadata.name)"' "$S"   # names only
# Argo CD's deploy key first, so it can read homelab-k8s:
jq '{apiVersion:"v1",kind:"List",items:[.items[]|select(.metadata.namespace=="argocd")]}' "$S" \
  | kubectl create -f - 2>&1 | grep -v AlreadyExists
kubectl apply -n argocd -f argocd/root-app.yaml      # in the homelab-k8s checkout
# Then the rest, again as namespaces appear (safe to re-run):
kubectl create -f "$S" 2>&1 | grep -vE 'AlreadyExists|namespaces ".*" not found'
```

Afterwards: pods that crash-looped for a missing Secret restart by themselves
(or `make k8s-restart a=<app>`). If the old server was stolen rather than
burnt, rotate the keys it held instead of reusing them (GitHub deploy key and
agents' token/ssh key, ghcr token, connector tokens).

**Whole cluster from the datastore (same hostname, not yet rehearsed):**
k3s's documented SQLite restore (docs.k3s.io "Backup and Restore", embedded
SQLite): install k3s with the same flags without starting it
(`INSTALL_K3S_SKIP_START=true`), then as root:
`mkdir -p /data/k3s/server/db && cp state.db /data/k3s/server/db/ && cp token /data/k3s/server/token && tar -xf tls.tar -C /data/k3s/server && chmod -R go= /data/k3s/server`,
restore the PVC folders to the paths the restored PVs name (`kubectl get pv`
after start), then `systemctl start k3s`. Everything comes back as it was,
including objects Argo CD would recreate anyway. Prefer the GitHub path unless
the hardware and hostname are the same.

### Total loss (server and NAS)

1. Hardware, Ubuntu 24.04, user `mcheli` (uid 1000), Docker, `git`, `jq`,
   `cifs-utils`.
2. Pull the newest snapshot from R2 into `~/restore`
   ([offsite-backup.md](offsite-backup.md#disaster-recovery-new-machine-only-1password--r2)).
3. `git clone https://github.com/MCheli/83rr-poweredge ~/83rr-poweredge`, then
   `rsync -a ~/restore/src/nas/latest/config/83rr-poweredge/ ~/83rr-poweredge/`
   (`.env`, certificates); `~/restore/src/home/secrets` → `~/.secrets`.
4. k3s + Argo CD (homelab-k8s `docs/runbook.md`), Secrets from `secrets.json`
   as above, app Secrets that came from `.env` as homelab-k8s
   `docs/app-pattern.md` says.
5. Data in order: AI Context, Tallied (roles first), Tasks, the other
   databases, Seafile, the PVCs (`/src/nas/latest/k3s-volumes/`), the Samba
   share (`~/restore/src/share/`).
6. Host config: `sudo infrastructure/host-apply/install.sh` (then the timer
   applies `managed/`), the crontab (`infrastructure/cron/README.md`), NUT,
   fail2ban; Cloudflare DNS to the new public IP.
7. Check: Argo CD all Synced/Healthy, `make health`, a recent transaction,
   task and note, then run `scripts/offsite-backup.sh nightly` (same R2
   repository: history continues).

Step-by-step with the reasoning, time estimates and the 1Password items:
the AI Context note "DR plan - total loss of server and NAS".

### NAS lost, server fine

Replace or rebuild the Synology (share `Performance`, the CIFS user from
`latest/config/nas-credentials` or 1Password), mount it, run
`scripts/backup.sh` by hand, point Home Assistant's backup agent at the new
share. Off-site kept running meanwhile (tag `nas-fallback`).

---

## Testing

- **Weekly, automatic:** the Sunday off-site restore test (above).
- **By hand, any time:** restore one dump into a throwaway Postgres container
  (`docker run -d --name rt -e POSTGRES_PASSWORD=x postgres:16-alpine`, load
  the dump, count rows, `docker rm -f rt`); `OFFSITE_NAS_MOUNT=/nonexistent
  scripts/offsite-backup.sh restore-test` checks the newest fallback snapshot.
- **Yearly:** a full rebuild on a spare machine or VM from R2 alone (DR gap 15).

---

**Last updated**: 2026-12-16 (rewritten for k3s; k3s state and cluster-only Secrets backed up; off-site NAS fallback, Home Assistant and pre-upgrade copies, 4-hourly database copies)
