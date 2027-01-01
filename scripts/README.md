# Infrastructure Scripts Documentation

This directory contains all active infrastructure management scripts for the 83RR PowerEdge homelab.

**Last Updated:** December 31, 2026 (host-apply's new hourly `memory-errors` counts the R630's firmware-first (GHES) memory error records from the kernel log into `memory-errors.prom`, since the EDAC counters never see them (Tasks #639); tests `test_memory_errors.py` in `make test-unit`). December 29, 2026 (`ai-context/seafile-backup-push.py` lists the Seafile library one folder per request instead of one recursive listing that timed out during the nightly house-transcriber batch, Tasks #618). December 28, 2026 (new OpenSearch monitor `nas-dsm-warning` pages the NAS's own warning and error lines, since DSM's email fails (agent task #612); tests `test_nas_dsm_warning_monitor.py` in `make test-unit`). December 26, 2026 (host-apply's new `nas-ups-poweroff` powers the NAS fully off in a power cut and `nut-pre-shutdown` now reaches `/etc/nut` by merge; tests `test_nas_ups_poweroff.py` in `make test-unit`). December 25, 2026 (host-apply's `nas-mount-retry` timer mounts `/mnt/nas` again by itself once the NAS answers, after the Dec 24-25 outage left it unmounted (Tasks #575); tests `test_nas_mount_retry.py` in `make test-unit`). December 22, 2026 (new `nas-dsm-cert-deploy.py`: the server renews the NAS's `nas.ops.markcheli.com` certificate and loads it into DSM, agent task #551; `renew-letsencrypt-certs.sh` runs it last, keeps loading the other certificates when certbot fails for one lineage and posts one `renew_failed` doc naming the step instead of two; `emit_alert_metrics.sh` adds the NAS's served certificate to `homelab_cert_not_after_timestamp_seconds`; tests `test_nas_dsm_cert_deploy.py`, `test_renew_letsencrypt.py` in `make test-unit`). December 18, 2026 (the AI Context cron jobs (`seafile-backup-push.py`, `git-autocommit.sh`, `recent-ai-changes.py`, `seafile-pull.py`) run the repo's scripts from host-apply's checkout `/opt/host-apply` instead of hand-placed copies in `/data/ai-context/bin` that had missed #229's fix (Tasks #507); `test_crontab.py` checks every crontab script is in the repo and none runs from `/data/ai-context/bin`). December 16, 2026 (host-apply's every-minute `server-thermals` (iDRAC fans, temperatures, power as textfile metrics; tests `test_server_thermals.py` in `make test-unit`); earlier the same day, Docker leftovers deleted: `k8s-rollback.sh` retired, `backup.sh` no longer mirrors Docker volumes, host-apply's weekly `image-cleanup` and the `claude-agent` account added; earlier the same day, `offsite-backup.sh` retention made safe for the R2 bucket lock rules (DR gap 17): both forgets keep every snapshot of the last 31 days (`--keep-within 31d`; db-4h no longer keeps only the last 12) and the Sunday prune uses `--max-unused unlimited`; earlier the same day, DR backup fixes: DR backup fixes: `offsite-backup.sh` backs up from the server's own folders when the NAS is missing (tag `nas-fallback`, priority 4 ntfy push; `OFFSITE_NAS_MOUNT` to test), adds the newest 3 Home Assistant backups and the newest `pre-upgrade-*` folder, and a new `db-4h` subcommand (cron every 4 h) sends the 4-hourly app dumps off-site; `backup.sh` copies the k3s state (datastore, token, TLS, cluster-only Secrets) written by the new root job `infrastructure/host-apply/managed/bin/k3s-state-backup`, and has `--only k3s-state`; `K3S_VOLUMES` moved to `lib/k3s-volumes.sh` for both; tests `test_offsite_backup.py` in `make test-unit`). December 15, 2026 (`backup.sh` retries a k3s volume mirror once after a NAS hiccup, like the Docker volume and AI Context mirrors: all three go through `mirror_rsync` in the new `lib/backup-mirror.sh` (30 s wait, NAS remounted if it dropped, no retry into an unmounted `/mnt/nas`), tests `test_backup_mirror.py` in `make test-unit`; the 2026-12-15 run failed on one SMB drop during ARK's `.pak` (`asa/asa-data`, rsync exit 11); earlier the same day, `sbom-scan.sh` carries a suppressed NOT_AFFECTED/FALSE_POSITIVE to every newer build when an image holds several versions of one package and the old analyses agree: grafana's three prometheus modules sat in "needs review" as "3 candidates"; earlier the same day, `backup.sh` records each run's steps in `/data/backup-status/backup-steps.log` and an OpenSearch `backup-run` doc, readable without access to `/home/mcheli` (Tasks #457): new `lib/backup-steps.sh`, tests `test_backup_steps.py` in `make test-unit`). December 12, 2026 (`ai-context/notes-secret-scan.sh` committed executable: its first cron run failed with exit 126 (Tasks #429); new `test_crontab.py` (in `make test-unit`) fails any PR whose crontab runs a repo script that isn't committed as 100755). December 11, 2026 (hourly SMART disk check `infrastructure/host-apply/managed/bin/smart-health` (root timer via host-apply, tests in `test_smart_health.py`), wrapped by the root copy of `cron-notify.sh` so it appears as `cron-smart-health.prom`; earlier the same day, new host apply job `infrastructure/host-apply/apply.sh`: root host changes by PR, applied by a timer on the server; `cron-notify.sh` takes `CRON_NOTIFY_ENV_FILE` and `CRON_NOTIFY_LOG_HINT` so it can wrap it; earlier the same day, #403: `test_infrastructure.py` and `setup_uptime_kuma.py` cover the December apps: imessage-mcp, control (+ control-actions), mcp-directory, server-site, knowledge-demo, dispatch and ntfy monitors; earlier the same day, new `one-time/mark-sudo-batch-2026-12-11.sh`: Mark's root batch: fwupd/linux-firmware, Webmin purge, smartctl in the claude-weekly-sweep sudo rule, Samba mDNS off; earlier the same day, `offsite-backup.sh`: named restic containers (#289), textfile metrics for snapshot count, repo size and the restore test, new `metrics` subcommand (#309)). December 10, 2026 (`sbom-scan.sh` sends the urgent exploitable-findings alert itself after the triage replays, via the new `deptrack-exploitable.py`; DT's push rule stays off; earlier the same day, new `ai-context/notes-secret-scan.sh`: weekly gitleaks over the notes vault, since MCheli/notes can't carry the shared security workflow; earlier the same day, Python deps in `pyproject.toml` + `uv.lock`, `make setup`/`make test-unit`/`make lock`, `requirements.txt` generated from the lock; earlier the same day, `git-autocommit.sh`: the notes vault pushes with its own MCheli/notes deploy key). December 9, 2026 (new `ha-printer-jobs.py`: the 3D printer's jobs per day into the AI Context raw folder for the diary; earlier the same day, Obsidian Sync retired: `k8s-image.sh` builds only nginx-edge, `k8s-rollback.sh` lost its obsidian-sync case; earlier, December 8, `sbom-scan.sh` scans the k3s pods without needing any Docker container; earlier, December 7, k3s move phase 9: the move scripts, `infrastructure_manager.py`, `quick_service_test.py`, `ssh_manager.py`, `archive/` and the Docker data-disk one-time scripts removed (git history keeps them); new `k8s-rollback.sh` (the one rollback, until Tasks #290) and `k8s-image.sh` (server-built images to the local registry, #292))
**Infrastructure Version:** k3s + Argo CD (MCheli/homelab-k8s); no Docker Compose rollback since 2026-12-16 (Tasks #290)
**Architecture:** scripts run on the server (cron or by hand, `kubectl` as mcheli) or from the Mac mini

---

## 📋 Active Scripts

### 1. `test_infrastructure.py` ⭐ PRIMARY TESTING
**Purpose:** Comprehensive infrastructure health testing
**Size:** 28KB
**Language:** Python 3

**Description:**
Main testing script that validates all infrastructure components. Should be run before every git commit to ensure system health.

**Tests Performed:**
- DNS resolution for every public and `*.ops` hostname; `*.ops` records must point at `LOCAL_IP` (.env)
- Docker: nothing should run there (a running container is reported as a rollback in progress)
- k3s (run it on the server, needs `kubectl`): every app's Deployment(s) or DaemonSet ready (the list is `expected_k3s` in the script), each CloudNativePG cluster "Cluster in healthy state", every Argo CD Application Synced + Healthy
- OpenSearch cluster health, log indices, today's log ingestion
- SSL certificate validation, HTTP status, expected content and response time for public services (website, flask, cookbook, plex, seafile + `/notification/ping`, home assistant, tallied/tasks `/api/health`, ntfy `/v1/health`, uptime-kuma status page) and LAN services (grafana, daily-report, energy-monitor, openclaw, Dependency-Track `/api/version`)
- nginx basic-auth gate (`auth_basic "Ops Services"`) on logs/opensearch/prometheus `.ops` vhosts: without credentials, PASS only on a genuine nginx `401` + `WWW-Authenticate: Basic realm="Ops Services"` (labelled "Auth-gated"); set `OPS_BASIC_AUTH_USER` / `OPS_BASIC_AUTH_PASSWORD` in `.env` to test the upstreams end-to-end (expects 200 + content)
- Minecraft server TCP connection
- Backups: NAS mounted at `/mnt/nas` (WARN) and last `backup-heartbeat` from `backup.sh` in OpenSearch within 26h (FAIL otherwise)
- Git working tree / sync status

**Usage:**
```bash
source venv/bin/activate
python scripts/test_infrastructure.py
```

**Expected Results:**
- 0 failures; warnings only for uncommitted changes or a transiently unmounted NAS
- All critical services return HTTP 200 or proper redirects
- NO unexplained 4XX errors (the only accepted 401 is the verified nginx "Ops Services" gate)

**Referenced in:** CLAUDE.md (pre-commit checklist)

---

### 2. `cloudflare_dns_manager.py` 🌐 DNS MANAGEMENT
**Purpose:** Cloudflare DNS record management
**Size:** 18KB
**Language:** Python 3

**Description:**
Manages DNS records in Cloudflare for both public and LAN services.

**Features:**
- List all DNS records
- Add new DNS records
- Delete DNS records
- Update existing records
- Audit current DNS configuration

**Usage:**
```bash
source venv/bin/activate

# List all DNS records
python scripts/cloudflare_dns_manager.py list

# Add A record
python scripts/cloudflare_dns_manager.py add <subdomain> <ip_address>

# Delete record
python scripts/cloudflare_dns_manager.py delete <subdomain>

# Audit configuration
python scripts/cloudflare_dns_manager.py audit
```

**Environment Variables Required:**
- `CLOUDFLARE_API_TOKEN` - Cloudflare API token with DNS edit permissions
- `CLOUDFLARE_ZONE_ID` - Zone ID for markcheli.com

**Referenced in:** CLAUDE.md (DNS management section)

---

### 3. `opensearch_diagnostic.py` 📊 LOG DIAGNOSTICS
**Purpose:** OpenSearch cluster diagnostics and log analysis
**Size:** 11KB
**Language:** Python 3

**Description:**
Diagnostic tool for OpenSearch logging infrastructure. Run it on the server: it curls OpenSearch's k3s NodePort (`http://192.168.1.179:30162`, override with `OPENSEARCH_URL`; since 2026-12-07, before that `docker exec opensearch`).

**Features:**
- Cluster health monitoring
- Index listing and statistics
- Log searching with filters
- Recent log retrieval
- Error log analysis
- Test log injection

**Usage:**
```bash
source venv/bin/activate

# Check cluster health
python scripts/opensearch_diagnostic.py health

# List indices
python scripts/opensearch_diagnostic.py indices

# View recent logs (last hour)
python scripts/opensearch_diagnostic.py recent

# View recent logs (custom time)
python scripts/opensearch_diagnostic.py recent --hours 24

# Search for errors
python scripts/opensearch_diagnostic.py errors --hours 6

# Search for specific term
python scripts/opensearch_diagnostic.py search "connection failed"

# Add test log entry
python scripts/opensearch_diagnostic.py test-log
```

**Integration:**
- Provides centralized log access across all containers

---

### 4. `renew-letsencrypt-certs.sh` 🔐 SSL RENEWAL
**Purpose:** Automated Let's Encrypt renewal: the edge's `*.ops` and `status` certificates and the NAS's DSM certificate
**Size:** 7KB (+ `test_renew_letsencrypt.py`, unit tests for its failure handling)
**Language:** Bash

**Description:**
Nightly renewal of every certbot lineage in `~/letsencrypt/config` (`ops.markcheli.com` wildcard, `status.markcheli.com`, and `nas.ops.markcheli.com` once issued), DNS-01 through Cloudflare. Details: `docs/LETSENCRYPT_LOCAL_SSL.md`.

**What It Does:**
1. Runs `certbot renew` with the Cloudflare DNS plugin (renews within 30 days of expiry). A lineage that fails doesn't stop the rest: the others are still loaded, the run fails at the end.
2. Copies the `*.ops` and `status` certificates to `infrastructure/nginx/certs/` (gitignored) and refreshes the edge's TLS Secrets (its reloader sidecar reloads nginx)
3. Last, if the lineage `nas.ops.markcheli.com` exists: `nas-dsm-cert-deploy.py` (#32) loads it into the NAS's DSM when the NAS serves anything else (no DSM login otherwise). A NAS failure never stops steps 1-2 but fails the run.
4. Any failure: exit 1 (cron-notify.sh pushes it) and exactly one `renew_failed` doc whose `msg` names the step (certbot, the NAS deploy's last line, or the step that stopped the script), shown in the OpenSearch monitor `letsencrypt-renew-failed`'s push; `renew_completed` only when everything worked. (Before 2026-12-22 an `EXIT ERR` trap posted the failure doc twice and a certbot failure stopped the copies.)

**Cron Schedule:**
```cron
0 3 * * * /home/mcheli/83rr-poweredge/scripts/cron-notify.sh letsencrypt-renew /home/mcheli/83rr-poweredge/scripts/renew-letsencrypt-certs.sh >> /home/mcheli/letsencrypt/logs/renewal.log 2>&1
```
(The whole crontab is versioned in `infrastructure/cron/crontab`.)

**Manual Execution:**
```bash
./scripts/renew-letsencrypt-certs.sh
python3 -m unittest scripts/test_renew_letsencrypt.py   # fake certbot, local fake OpenSearch
```
`LETSENCRYPT_DIR`, `PROJECT_ROOT` and `OPENSEARCH_URL` override the defaults (the tests use them).

**Note:** Public services (*.markcheli.com) use Cloudflare Origin Certificates (15-year validity, no renewal needed)

---

### 5. `emit_security_telemetry.sh` 🔐 SECURITY TELEMETRY

**Purpose:** Emit host security signals into OpenSearch for alerting
**Size:** ~3KB
**Language:** Bash

**Description:**
Cron collector (every 10 min, as `mcheli`) that ships two signals into
`logs-homelab-*` so the OpenSearch alerting monitors can fire:
- `security_unexpected_port` — a TCP port is LISTENing that is not in the
  script's `ALLOWED_PORTS` allowlist (rogue/new service, bad container publish).
  k3s hostNetwork sockets that must stay on loopback are checked per socket
  instead (`k3s_loopback`: bound to 127.0.0.1/::1, named process, in a k3s
  pod): the Plex helpers and the local image registry on 5000.
- `security_external_db_conn` — an ESTABLISHED connection to a sensitive
  backend port (OpenSearch 9200/9300, Postgres 5432, Grafana 3000) from a
  non-loopback, non-docker-bridge peer (firewall/NAT gap or lateral movement).

Read-only (`ss`), no sudo. Uses the same in-container OpenSearch `_doc`
endpoint as `backup.sh`. All failures non-fatal.

**Paired monitors** (`infrastructure/opensearch/config/alerting/monitors/`):
`security-unexpected-listen-port.json`, `security-external-db-conn.json`,
`docker-exec-into-sock-container.json` — apply via the loop in
`infrastructure/opensearch/config/alerting/README.md`.

**Usage:**
```bash
# Runs from cron; manual run:
/home/mcheli/83rr-poweredge/scripts/emit_security_telemetry.sh
```

**When to Use:**
- Runs automatically; run manually to seed/test telemetry after changes.

**Maintenance:** when you intentionally add a service/port, add the port to
`ALLOWED_PORTS` or the unexpected-port monitor will alert. Host services in
the list: 3493 (NUT upsd for the NAS's UPS client, since 2026-11-25). 5432
connections are still emitted but `security-external-db-conn` no longer pages
on them (public on purpose for Tallied's `tld_*` roles).

**Referenced in:** CLAUDE.md (security backlog E3)

---

### 6. `alert-test.sh` 🚀 ALERT PATH CHECK

**Purpose:** Prove that OpenSearch alerting and Uptime Kuma can still reach ntfy
**Size:** ~2KB
**Language:** Bash

**Description:**
Sends one test alert through OpenSearch alerting (a one-off monitor run via
`infrastructure/opensearch/config/alerting/wire-ntfy.py --test-only`, the same
path a real alert takes) and one through Uptime Kuma's own ntfy provider
(`infrastructure/ntfy/kuma-ntfy.js test`), then checks that both landed in
ntfy's message cache (topic `homelab`; read from the ntfy pod in k3s with
`kubectl exec`, cache.db plus its WAL). Prints `ALERT TEST OK` / `ALERT TEST
FAILED` and exits non-zero on failure. Reads no secrets itself. Each run sends
two pushes to Mark's phone.

Exists because alerting silently failed from 2026-09-04 to 2026-10-31 (SendGrid
out of credits) and nothing noticed.

**Usage:**
```bash
~/83rr-poweredge/scripts/alert-test.sh
```

**When to Use:**
- Weekly: the Mac mini's homelab-weekly-check runs it (`act.sh alert-test`).
- After touching ntfy, the `ntfy-homelab` channel, monitors or Kuma notifications.

**Referenced in:** infrastructure/opensearch/config/alerting/README.md

---

### 7. `sbom-scan.sh` 🔐 SBOM / CVE SCAN

**Purpose:** Nightly SBOM of every running container, uploaded to Dependency-Track
**Size:** ~59KB
**Language:** Bash (+ python3 for JSON)

**Description:**
For each running container: resolves image ID, tag and registry digest, makes
a CycloneDX SBOM of that exact image with Syft (`~/.local/bin/syft`), and
uploads it to Dependency-Track as project `<container>`, ONE stable version
`running` (since 2026-11-03; before that one version `<tag>@<digest12>` per
image). Image ref and digest are stored on that version as properties (group
`sbom-scan`) and tags (`digest:<12 hex>`, `image:<ref>`); a container whose
digest matches the stored one is skipped (idempotent). Re-uploading into the
same version keeps findings and analyses of components still in the image, and
DT's portfolio history stays continuous, so its dashboard shows the burn-down.
A package whose version changes is a new component, so the analysed findings
of `running` are snapshotted before each re-upload and replayed after DT has
processed the BOM (kept in `~/.cache/sbom-scan/pending/` for the next run if
it hasn't). Every analysis copy matches the same purl first, then the same
purl at another version: a suppressed NOT_AFFECTED/FALSE_POSITIVE is carried
to every newer-or-equal build of that package that has no analysis yet (dpkg
/ apk / semver order, comment "re-verify"; each gets the analysis of the
nearest older-or-equal old version). An image that vendors several versions of
one module (grafana ships three of prometheus) is handled per package and
vulnerability: carried when all the old analyses agree, components already
analysed are left alone. Downgrades, analyses that disagree and other states
are logged as "needs review" and pushed to ntfy (one push; not with
`--no-notify`).
Only `--migrate-stable` moves a container off the old per-digest model (the
nightly run keeps unmigrated containers on it): the old latest version is
cloned to `running`, missing analyses are copied (two-pass, as above)
with `DT_TRIAGE_API_KEY`, and the old versions are deactivated (not deleted;
needs `PORTFOLIO_MANAGEMENT`, else it warns and continues). A re-run finishes
a half-done migration. After each full run it appends DT's current portfolio totals to
`logs/deptrack-metrics.jsonl` and writes `logs/textfile/deptrack.prom` for
node-exporter's textfile collector (Grafana "Dependency-Track trend").
Talks to the Dependency-Track API without nginx: its k3s NodePort
`http://192.168.1.179:30107` since 2026-12-07 (the Compose container on the
docker bridge only after a rollback; `DT_URL` overrides), reads
`DT_API_KEY` / `DT_TRIAGE_API_KEY` / `NTFY_PUBLISH_TOKEN` from `.env`, logs to
`logs/sbom-scan.log`, sends one ntfy push (topic `homelab`) on failure, one when analyses need review and one listing suppressions carried to a newer build (each also logged).
No sudo and no containerd socket.

**Urgent alert (since 2026-12-10):** after every upload and analysis replay,
`check_exploitable` runs `scripts/deptrack-exploitable.py` (Python, unit tests
in `scripts/test_deptrack_exploitable.py`): the open findings (not suppressed,
not Not affected / False positive / Resolved) of every current project in
`infrastructure/dependency-track/internet-projects.txt` that are KEV, or
HIGH/CRITICAL with EPSS >= 0.1, go out as ONE priority-5 push listing only
findings not alerted on before (record `~/.cache/sbom-scan/exploitable-alerted.json`,
saved only after the push is sent). A failed check sends a priority-4 push and
makes the run exit 1. `--dry-run` only logs what it would send; `--only` checks
that one project if it is internet-facing; `--no-notify` neither sends nor
records. This replaces DT's own push rule, which fired before the replay (off
for good, see `deptrack-setup.sh`).

k3s (since 2026-12-07): the running pod containers are the list (Docker runs
nothing, so an empty `docker ps` is normal; only Compose services count there,
for a rollback, never one-off `docker run` containers). Each is scanned from
the registry by the digest it runs (`syft scan registry:...`; the local
registry `localhost:5000` over plain http; k3s keeps images in its own
containerd, which Syft can't open). An image k3s runs without a registry
digest (nginx-edge until its first `make k8s-image` build) is read from
Docker's copy by image ID. Project names continue the Compose ones: a moved
app's container is named after its namespace and the old `container_name`
(`flask-api`), or its Deployment when that differs (`server-site-preview`); a
container named `<namespace>-…` keeps its name (`tallied-scheduler`,
`seafile-notification`); seafile's `mariadb` is `seafile-db` and the edge's
`nginx`/`nginx-exporter` keep those names; a CloudNativePG instance takes its
cluster name (`tasks-demo-db`); other pods are `<namespace>-<container>`
(`argocd-server`). Terminating pods and the edge's `reloader` sidecar are
skipped. `--deactivate-missing` counts k3s workloads as present, so a moved app
is never deactivated. Needs `kubectl` with `~/.kube/config` (the script sets
`KUBECONFIG` for cron).

**Usage:**
```bash
scripts/sbom-scan.sh                  # what cron runs (03:30)
scripts/sbom-scan.sh --dry-run        # list what would be uploaded (GETs only)
scripts/sbom-scan.sh --only plex      # one container
scripts/sbom-scan.sh --force          # re-upload unchanged images too
scripts/sbom-scan.sh --migrate-stable [--dry-run]               # one-time: move every container onto "running" (clone + upload + copy analyses + deactivate old versions)
scripts/sbom-scan.sh --deactivate-superseded-only [--dry-run]   # no scan: deactivate all non-latest versions
scripts/sbom-scan.sh --deactivate-missing [--dry-run]            # no scan: deactivate projects whose container is gone (after removing a service; not in cron)
```

**When to Use:**
- Runs from mcheli's crontab: `30 3 * * * /home/mcheli/83rr-poweredge/scripts/cron-notify.sh sbom-scan /home/mcheli/83rr-poweredge/scripts/sbom-scan.sh >/dev/null 2>&1`
- Manually after bumping an image, to see its findings before the next night.
- `--migrate-stable` once after deploying the stable-version change (dry run first). Idempotent: containers already on `running` are skipped, analyses are never overwritten. Needs a working `DT_TRIAGE_API_KEY`.
- `--deactivate-missing` once, by hand, after removing a service: sets `active=false` on every version of each `sbom-scan`-tagged project whose name matches no existing container, running or stopped, in k3s or Docker (refuses if neither lists anything). If the container returns, the nightly run reactivates its `running` version.

**Referenced in:** docs/dependency-track.md

---

### 8. `install-syft.sh` 🔐 SUPPLY CHAIN

**Purpose:** Install the pinned, verified Syft release used by `sbom-scan.sh`
**Size:** ~4KB
**Language:** Bash

**Description:**
Downloads `syft_<ver>_linux_amd64.tar.gz` and checks it against the sha256
pinned in the script (taken from the release's `checksums.txt` after its
Sigstore signature was verified with cosign). Also checks the published
checksums file agrees, and re-verifies the signature when cosign is
installed. Installs to `~/.local/bin/syft`; no-op if that version is already
there. Trivy is intentionally not used (March 2026 release compromise).

**Usage:**
```bash
scripts/install-syft.sh            # install / no-op
scripts/install-syft.sh --force    # reinstall
```

**When to Use:**
- Once at deploy; again after bumping `SYFT_VERSION` + `SYFT_SHA256` (steps in the script header).

**Referenced in:** docs/dependency-track.md

---

### 9. `deptrack-setup.sh` 🏗️ DEPLOYMENT

**Purpose:** First boot and idempotent configuration of Dependency-Track
**Size:** ~27KB
**Language:** Bash (+ python3 for JSON)

**Description:**
`init-admin` replaces the default admin/admin password with a random one in a
0600 file (for 1Password). `apply` sets the base URL, enables OSV + NVD
(GitHub Advisories only with `DT_GITHUB_TOKEN`) and starts mirrors, stores the
ntfy token as a DT secret, installs the `ntfy` webhook publisher with
`infrastructure/dependency-track/ntfy-template.peb`, creates the alert policy
(CEL: any KEV finding, or HIGH/CRITICAL with EPSS >= 0.1 in an internet-exposed
project, list in `infrastructure/dependency-track/internet-projects.txt`) and
the push rule that fires only on that policy's violations (created disabled
and **kept off** since 2026-12-10: it fired before `sbom-scan.sh` re-applied
the saved analyses, so the scan sends the urgent alert itself; renames the old
severity rule in place), adds the weekly digest (scheduled `NEW_VULNERABILITIES_SUMMARY` rule,
Saturdays 13:00 UTC), and creates team `sbom-scanner` with an API key written
to `.env` as `DT_API_KEY`. `triage-key` creates team `triage`
(VIEW_PORTFOLIO, VIEW_VULNERABILITY, VULNERABILITY_ANALYSIS) and writes its
key to `.env` as `DT_TRIAGE_API_KEY`. Since the k3s move (2026-12-07) it
talks to the API NodePort `http://192.168.1.179:30107`, the rules post to
`http://ntfy.ntfy.svc.cluster.local/`, and `test-alert` reads ntfy's cache from
its pod. Every step checks state first;
re-running is safe.

**Usage:**
```bash
scripts/deptrack-setup.sh init-admin
scripts/deptrack-setup.sh apply
scripts/deptrack-setup.sh triage-key    # key for the weekly sweep -> DT_TRIAGE_API_KEY
scripts/deptrack-setup.sh status        # mirrors, projects, rules on/off, policy
scripts/deptrack-setup.sh alerts on|off # push rule only (off is its expected state); the digest keeps running
scripts/deptrack-setup.sh test-alert    # push + digest test, verified in ntfy's cache
```

**When to Use:**
- Deploy (see the runbook in docs/dependency-track.md), after rotating the ntfy token or scanner key, and after changing which services are internet-exposed (`INTERNET_PROJECTS`).

**Referenced in:** docs/dependency-track.md

---

### 10. `logq.sh` 📊 LOG DIAGNOSTICS
**Purpose:** Read-only OpenSearch log query, built for deploy watches
**Size:** 3KB
**Language:** Bash (needs `jq` on the caller)

**Description:**
Runs one `_search` against `logs-homelab-*` and prints the total hits, the hits per container and the 10 most common messages (digits normalised to `N`). It only reads. OpenSearch runs with the security plugin disabled, in k3s since 2026-12-07; its NodePort (30162) answers the server but not LAN devices, so the script curls it directly when it runs on the server and over `ssh 83rr-poweredge` anywhere else (override the host with `LOGQ_SSH_HOST`).

Arguments are positional: `[query] [hours] [container]`. The query is OpenSearch `query_string` syntax, and the default field is `log`. The special query `errors` (the default) expands to `level:(ERROR OR FATAL OR CRITICAL OR PANIC) OR status:>=500 OR log:(error OR traceback OR exception OR panic)`. That's broad on purpose (it catches the word "error", so seafile-db's "Aborted connection" warnings show up), so scope it to a container or compare against a pre-deploy baseline. `hours` can be fractional (`0.25` = 15 minutes).

Exit codes: `0` = no hits, `1` = hits, `2` = the query or transport failed.

**Usage:**
```bash
scripts/logq.sh                                   # errors, last 1h, all containers
scripts/logq.sh errors 6                          # errors, last 6h
scripts/logq.sh errors 1 tasks                    # errors for one container
scripts/logq.sh 'container_name:nginx AND status:>=500' 24
scripts/logq.sh 'container_name:grafana AND log:"Database locked"' 24

# Deploy watch: non-zero exit means something matched
scripts/logq.sh errors 0.25 tasks || echo "new errors after deploy"
```

**When to Use:**
- After a deploy, to confirm the redeployed container isn't logging new errors
- Quick "is X still happening?" checks across the 90 days of retained logs
- Use `opensearch_diagnostic.py` or OpenSearch Dashboards (logs.ops) for browsing and anything interactive

**Referenced in:** docs/grafana-sqlite-locked.md, CLAUDE.md

### 11. `cookbook-deploy.sh` / `tasks-deploy.sh` / `k3s-roll.sh` 🏗️ DEPLOYMENT
**Purpose:** By-hand deploy of Cookbook or Tasks and its public demo (all in k3s), with a backup and checks
**Size:** 2KB each
**Language:** Bash (runs on the server)

**Description:**
Since 2026-12-08 the apps and their demos run in k3s (MCheli/homelab-k8s) and Argo CD Image Updater rolls a new `:latest` image out by itself within ~2 minutes. The deploy scripts are the path with checks: dump the production database from its CloudNativePG pod (`<app>-db-1`, as postgres) to `~/cookbook-backups/` or `~/tasks-backups/`, run `k3s-roll.sh` (reads the digest behind `ghcr.io/mcheli/<app>:latest`, restarts the Image Updater controller when an app is behind so it checks now, waits until each Deployment runs that digest and its rollout is complete; migrations run in the entrypoint, the demos reseed Claudius Banks), then check the public URLs: health, auth config, (Cookbook) the public recipe count, and that a write to the demo is refused with 403. Before 2026-12-08 they pulled and recreated the Compose services; that would now start the rollback-only containers, so never use `docker compose` for these apps.

**Usage:**
```bash
ssh 83rr-poweredge 'bash ~/83rr-poweredge/scripts/cookbook-deploy.sh'   # or: make deploy-cookbook
ssh 83rr-poweredge 'bash ~/83rr-poweredge/scripts/tasks-deploy.sh'      # or: make deploy-tasks
ssh 83rr-poweredge '~/83rr-poweredge/scripts/k3s-roll.sh ghcr.io/mcheli/<image> <app> [<app>...]'
```

**When to Use:**
- Any deploy you want verified end to end, or "now" instead of within 2 minutes
- Not needed for routine image updates (Image Updater)

**Referenced in:** github.com/MCheli/cookbook docs/DEPLOYING.md

### 12. `ai-context/seafile-pull.py` 🔄 SEAFILE MIRROR (retired 2026-11-23, kept for roll-back)
**Purpose:** Keep local Markdown folders current from a Seafile library, read-only (the AI Context trial, before the cut-over; since 2026-11-24 the daily work-laptop copy)
**Size:** 12KB
**Language:** Python 3 (stdlib only; runs on the server from cron)

**Description:**
Lists a Seafile library through the `via-repo-token` API with a **read-only library token** (it refuses any other permission), downloads only files whose Seafile file id changed since the last run, keeps the Seafile mtime, and never deletes anything locally. Targets, includes and excludes come from a JSON config kept outside the repo (`/data/ai-context/pull-config.json`; format in the script's docstring). A lock file stops overlapping runs. **Its cron line was commented out at the 2026-11-23 cut-over** (the server folders are the main copy now and Seafile receives pushes, see #17); the script, its config, state and read-only token stay in place for a roll-back. Never run it with `pull-config.json` while the backup push is active: it would overwrite local notes with Seafile's older copies. **Since 2026-11-24 a second config, `pull-work-config.json`, runs daily** and mirrors only Seafile `05-raw/work-laptop` into `/data/ai-context/work-laptop` (outside both vaults; the knowledge app mounts it read-only). Per-target options `redact_names` (no file names in any log line) and `dir_mode` (e.g. `"775"`, applied to every folder after a run) were added for it.

**Usage:**
```bash
python3 scripts/ai-context/seafile-pull.py --config /data/ai-context/pull-config.json [--dry-run] [--target notes] [--max-files N]
# cron (deploy user): */30 * * * *  -> /data/ai-context/logs/seafile-pull.log   (DISABLED since 2026-11-23)
python3 scripts/ai-context/seafile-pull.py --config /data/ai-context/pull-work-config.json
# cron (deploy user): 20 4 * * *    -> /data/ai-context/logs/seafile-pull-work.log
```

**When to Use:**
- `pull-config.json`: only for a roll-back to Seafile as the main copy (infrastructure/ai-context/README.md, "Roll-back"); `--dry-run` first
- `pull-work-config.json`: runs itself daily; run by hand to refresh the work-laptop copy sooner (infrastructure/ai-context/README.md, "Work-laptop copy")

**Referenced in:** infrastructure/ai-context/README.md, CLAUDE.md

---

### 13. `ai-context/git-autocommit.sh` 🔄 LOCAL HISTORY
**Purpose:** Commit whatever changed in the AI Context vault folders (local git), optionally push listed repos
**Size:** 2KB
**Language:** Bash (runs on the server from cron)

**Description:**
For each folder given, `git add -A` and commit as `auto: <timestamp>` when the index differs. Repos listed in `AUTOCOMMIT_PUSH_REPOS` (space-separated paths) are also pushed with `git push -q origin HEAD` whenever the remote is behind: one attempt per run, failures logged, no retries; an `origin` remote and upstream must exist (set up by hand once). The notes vault pushes with its own MCheli/notes deploy key (`~/.ssh/github_notes_deploy`, picked by the vault's `core.sshCommand`; setup in infrastructure/ai-context/README.md). Repos not listed are never pushed. Never resets or deletes. The repos are created once by hand (`git init`, author `ai-context-autocommit <noreply@localhost>`, `.gitignore` from `infrastructure/ai-context/vault.gitignore`).

**Usage:**
```bash
AUTOCOMMIT_PUSH_REPOS=/data/ai-context/notes scripts/ai-context/git-autocommit.sh /data/ai-context/notes /data/ai-context/raw
# cron (deploy user): */15 * * * *  -> /data/ai-context/logs/git-autocommit.log
```

**When to Use:**
- Runs itself every 15 minutes; `git -C /data/ai-context/notes log --oneline | head` shows the history

**Referenced in:** infrastructure/ai-context/README.md

---

### 14. `ai-context/seafile-backup-push.py` 🔄 SEAFILE BACKUP
**Purpose:** Push the AI Context vaults on the server into the Seafile "AI Context" library (backup), the reverse of `seafile-pull.py`
**Size:** 14KB
**Language:** Python 3 (stdlib only; runs on the server from cron)

**Description:**
Since the 2026-11-23 cut-over the folders under `/data/ai-context` are the main copy and Seafile only receives. The script lists the library one folder per request (since 2026-12-29: flat down to depth 3, then one recursive request per folder; `/04-work` and `/05-raw/work-laptop` are never listed; the single recursive listing of `/` timed out under the nightly house-transcriber batch, Tasks #618) (`via-repo-token` API, **read-write library token**, refuses a read-only one; token file must be mode 600), then uploads with `replace=1` every local file that changed: per-target state (`size`, `mtime`, `sha256` as last uploaded) decides, files not in the state yet are compared with Seafile's listing (same size and a Seafile mtime at least as new as the local one = in sync, so the first run uploaded only the 2336 notes the front-matter normalisation had changed). It **never deletes or moves anything in Seafile**, hard-refuses any path that would land under `/04-work` or `/05-raw/work-laptop`, skips dot-paths (`.git`, `.obsidian`, `.trash`), everything the vault's `.gitignore` ignores (the secret-flagged raw dumps) and the configured `exclude_names`, and skips files over `max_file_mb` (90, Cloudflare's upload limit) with a log line. **Divergence guard** (`guard_prefixes`, default `/03-diary`): before uploading, every Seafile file under a guarded prefix that is missing on the server, or that Seafile holds in a version this script did not upload (file id ≠ the `remote_id` recorded at upload) and with a newer mtime than the local copy, is logged as `DIVERGED <path>`, never overwritten and never imported; a human resolves it. A file missing on the server whose Seafile id still equals the recorded `remote_id` is **stale** (renamed or deleted here): one `stale: N` count line, left in Seafile, not DIVERGED (since 2026-11-25; test: `python3 -m unittest scripts/ai-context/test_seafile_backup_push.py`). `--adopt-remote` (once, by hand, when Seafile is known to hold only this script's uploads) records the current Seafile ids for unchanged files that predate the guard. Lock file against overlapping runs. Config outside the repo: `/data/ai-context/push-config.json` (format in the docstring).

**Usage:**
```bash
python3 scripts/ai-context/seafile-backup-push.py --config /data/ai-context/push-config.json [--dry-run] [--target notes|raw] [--max-files N] [--adopt-remote]
# cron (deploy user): */30 * * * *  python3 /opt/host-apply/scripts/ai-context/seafile-backup-push.py (host-apply's checkout, no copy step) -> /data/ai-context/logs/seafile-backup-push.log
# check: grep -c " uploaded " /data/ai-context/logs/seafile-backup-push.log ; grep -E "DIVERGED|FAIL|REFUSED|ERROR" ...
```

**When to Use:**
- Runs itself every 30 minutes; `--dry-run` lists what would be uploaded (one line per file)
- After a bulk change in a vault, to see the backup catch up; never together with `seafile-pull.py`

**Referenced in:** infrastructure/ai-context/README.md, CLAUDE.md

---

### 15. `ai-context/bm.py` 🔄 BASIC-MEMORY CLIENT
**Purpose:** Command-line MCP client for basic-memory (the notes vault server), so sessions and scripts can read and write notes without an MCP host
**Size:** 22KB
**Language:** Python 3 (standard library only)

**Description:**
Speaks streamable-HTTP MCP (JSON-RPC over POST, SSE or JSON replies, one session per invocation) to the basic-memory server at `https://memory.ops.markcheli.com/mcp` (`BM_URL` to override, e.g. the container's `http://<ip>:8000/mcp` on the server). Subcommands `tools`, `read`, `search`, `context`, `write`, `edit` map onto the server's `bm_*` tools with their real parameter names (`title`+`directory` or `identifier`, `note_type`, `tags`, `metadata`, `overwrite`, `expected_checksum`; `command` with `append`/`prepend`/`find_replace`/`replace_section`/`insert_before_section`/`insert_after_section`/`set_metadata`), and `call <tool> <json>` reaches any tool. Results are JSON (`--raw` for text). `--transport auto` falls back to the `curl` binary when Python cannot open sockets (the Claude Code sandbox on the Mac mini). Full parameter tables and observed server behaviour (permalink line added, YAML lists re-serialised, final newline dropped, body kept byte for byte): `scripts/ai-context/BM-CLIENT.md`.

**Usage:**
```bash
python3 scripts/ai-context/bm.py tools --names
python3 scripts/ai-context/bm.py read README.md --output-format json
python3 scripts/ai-context/bm.py write --title "Note Title" --folder some/folder --content-file note.md --output-format json
python3 scripts/ai-context/bm.py edit some/note.md --operation set_metadata --metadata '{"updated": "2026-11-23"}' --checksum <from read>
python3 scripts/ai-context/bm.py call bm_man '{"page": "bm_edit"}' --raw
```

**When to Use:**
- Any scripted or shell-driven note write (every AI write goes through basic-memory, never the vault files)
- Checking how the server indexed a note (`context`, `search`) or what a tool accepts (`tools --describe`)

**Referenced in:** infrastructure/ai-context/README.md, scripts/ai-context/BM-CLIENT.md

---

### 16. `ai-context/recent-ai-changes.py` 🔄 AI CHANGE LOG NOTE
**Purpose:** Keep the vault note `maps/Recently changed by AI.md` current: every note written or edited through basic-memory in the last 7 days, grouped by day
**Size:** 10KB
**Language:** Python 3 (standard library only; runs on the server from cron, imports `bm.py` from the same directory)

**Description:**
Opens basic-memory's SQLite index **read-only** (`file:…memory.db?mode=ro`), reads `accepted_project_note_change` (the table where basic-memory logs each write made through its tools: `accepted_at` in UTC, `operation`, `file_path`, `title`), keeps the last `--days` (7), joins the `entity` table for the current title, and groups by day in America/New_York, newest first. Repeated writes of one note on one day collapse into one line with a count (`- 21:49 · [[2021-01-12]] (updated, 5×)`; the ` ·` keeps basic-memory from minting a relation type "21:49" out of the line, it becomes a plain `links_to` edge); when a note's title is not its file name the link is `[[path|Title]]` so Obsidian resolves it; a `bm_move` (operation `moved`, `previous_file_path` set) reads `(moved from <old file name>)` and links the note's current title, so a renamed note is one line. At most `--max-lines` (300) entry lines; the note's own writes are skipped, and so are notes no longer in the vault (`--vault`, default `/data/ai-context/notes`; a removed note would be a dead link). The note is then written **through basic-memory** (`bm_write` with `overwrite`, using `bm.py`'s client), like every other AI write. The cron line sets `BM_URL=http://192.168.1.179:30140/mcp` (basic-memory's k3s NodePort since 2026-12-07); unset, the script asks `docker inspect basic-memory` for the Compose container's IP (the rollback); `--dry-run` prints the note instead.

**Usage:**
```bash
python3 scripts/ai-context/recent-ai-changes.py --dry-run                      # on the server: print, write nothing
python3 scripts/ai-context/recent-ai-changes.py [--days 7] [--max-lines 300]     # write maps/Recently changed by AI.md
# cron (deploy user): 7 * * * *  -> /data/ai-context/logs/recent-ai-changes.log
# deploy: none; merge to main, cron runs it from /opt/host-apply/scripts/ai-context/ (host-apply's checkout) within ~5 min
```

**When to Use:**
- Runs itself hourly at :07; read the result with `python3 scripts/ai-context/bm.py --raw read "maps/Recently changed by AI.md"`
- After a bulk writing session, to see what it touched (or `--dry-run --days 1`)

**Referenced in:** infrastructure/ai-context/README.md

---

### 17. `ha-auto-update.py` 🏗️ HOME ASSISTANT AUTO-UPDATE
**Purpose:** Install Home Assistant's own updates (Supervisor, add-ons, HACS, Core, OS) unattended, after a 3-day soak, with a backup and health checks
**Size:** 31KB (+ `test_ha_auto_update.py`, unit tests for the planning logic)
**Language:** Python 3 (standard library only; runs on the server from cron)

**Description:**
Talks to the HA Yellow over the LAN REST API (`HA_URL`, default `http://192.168.1.121:8123`, so restarts don't go through nginx). **Scope** is the `update.*` entities of the `hassio` and `hacs` integrations only (found with the `integration_entities()` template); device firmware (UniFi, ZHA, ESPHome devices, Matter, Synology DSM, the Yellow's radio/board firmware) is never touched. **Hold rules:** a version installs only after it has been offered for 3 days (first-seen times in `~/.cache/ha-auto-update/state.json`; a version the state file hasn't seen is dated from HA's own history, up to 10 days back); Core `X.Y.0` releases are never installed (waits for `X.Y.1`); a version skipped in the HA UI is never installed; nothing is installed while any in-scope update shows *in progress* (someone updating by hand), and one stuck there with no change for 6 h gets a single alert. **Order:** Supervisor → add-ons → HACS → Core → OS, one at a time. Before Core or OS it runs `backup.create_automatic` (Mark's automatic-backup settings: locations, encryption, retention) and waits for it; `update.install` gets `backup: true` where the entity supports it and `version: <soaked version>` where it supports choosing one. **After each install and at the end:** `/api/` answers, `/api/config` is `RUNNING`, `installed_version` is the target, and unavailable entities are not more than 25 (or 10 %) above the pre-run count (waits up to 10 min for them to come back). The first failure stops the run, sends a **priority-5 ntfy push** (topic `homelab`, says whether a backup was made) and files a **Tasks agent item** "Home Assistant auto-update failed: <component>" (personal list, source `ha-auto-update`). It never restores backups (Supervisor already rolls back a Core update that fails to start). Installs that succeed → one priority-2 push listing the versions; nothing installed → silent. Log: `logs/ha-auto-update.log` (no secrets).

**Usage:**
```bash
scripts/ha-auto-update.py --dry-run      # the plan for every in-scope entity, changes nothing
scripts/ha-auto-update.py                # a real run (what cron runs)
scripts/ha-auto-update.py --no-notify    # no ntfy push / Tasks item
python3 scripts/test_ha_auto_update.py   # unit tests
# cron (mcheli, server on UTC; --at-hour keeps only the 04:15 America/New_York firing, DST-proof):
#   15 8,9 * * * /home/mcheli/83rr-poweredge/scripts/ha-auto-update.py --at-hour 4 >/dev/null 2>&1
```
`.env` keys: `HA_AUTO_UPDATE_TOKEN` (1Password Agents "HA agent token"), `HA_AUTO_UPDATE_TASKS_API_KEY` (Agents "Tasks API key"), `NTFY_PUBLISH_TOKEN`; optional `HA_URL`. Copy a key in without printing it: `agent-op read "op://Agents/HA agent token/credential" | ssh 83rr-poweredge '...append to .env...'`.

**When to Use:**
- Runs itself daily at 04:15 ET; `--dry-run` to see what is pending and when each update becomes due
- To hold an update for good: skip that version in the HA UI (Settings → System → Updates → Skip)
- Don't use it for device firmware; those stay manual by design

**Referenced in:** docs/home-assistant-auto-update.md

---

### 18. `cron-notify.sh` 🚀 CRON FAILURE ALERTS
**Purpose:** Run one cron job; if it exits non-zero, send ONE ntfy push naming the job
**Size:** 6KB
**Language:** Bash (+ a python3 one-liner for the JSON body)

**Description:**
Every line of the server's crontab runs through it. Runs the command directly (no eval) and exits with its exit code. First failure after a success: one push to topic `homelab`, priority 4, "cron job failed: NAME" (exit code, duration, host). Further failures stay quiet (state file `logs/cron-notify/NAME.failed`) until the next success sends one priority-2 "recovered". Every run also writes `logs/textfile/cron-NAME.prom` (`homelab_cron_last_run_timestamp_seconds`, `homelab_cron_last_exit_code`, `homelab_cron_last_success_timestamp_seconds`, label `job`) for the Grafana rule "Backup not succeeded in 26 h". Token: `NTFY_PUBLISH_TOKEN` from `.env`, sent in a header file (never argv or log); posts to ntfy's k3s NodePort `http://192.168.1.179:30105/` (since 2026-12-07; before that the ntfy container's IP), falls back to the public URL. A failed push never changes the exit code.

**Usage:**
```bash
# crontab (env assignments before the wrapper, redirect at the end):
0 2 * * * /home/mcheli/83rr-poweredge/scripts/cron-notify.sh backup /home/mcheli/83rr-poweredge/scripts/backup.sh >> /home/mcheli/83rr-poweredge/logs/backup.log 2>&1
# route test (one push, no state left behind):
CRON_NOTIFY_STATE_DIR=$(mktemp -d) CRON_NOTIFY_TEXTFILE_DIR=/nonexistent scripts/cron-notify.sh TEST-cron-route false
```

`CRON_NOTIFY_ENV_FILE` (where to read the token; default the repo's `.env`) and `CRON_NOTIFY_LOG_HINT` (where the failure push says the log is) let the root-owned copy wrap `host-apply` (`infrastructure/host-apply/host-apply.service`).

**When to Use:**
- For every cron job, including new ones (docs/OBSERVABILITY.md#cron-wrapper)

**Referenced in:** docs/OBSERVABILITY.md

---

### 19. `emit_alert_metrics.sh` 📊 ALERT METRICS
**Purpose:** Certificate expiry and UPS state as node-exporter textfile metrics for the Grafana alert rules
**Size:** 4KB
**Language:** Bash

**Description:**
Writes `logs/textfile/homelab-alerts.prom` atomically: `homelab_cert_not_after_timestamp_seconds{cert}` for every `ssl_certificate` nginx's `production.conf` serves (read from `infrastructure/nginx/certs`), plus `cert="nas.ops.markcheli.com"`: the expiry of what the NAS's DSM serves on 443, read live (`openssl s_client`, at most every 5 minutes, 5 s timeout; the last value read is kept in `logs/textfile/nas-cert.cache`, so a NAS that is down neither stalls the script nor hides a coming expiry; `homelab_cert_probe_last_success_timestamp_seconds{cert}` says when the read last worked; `NAS_CERT_HOST` (SNI and label), `NAS_CERT_CONNECT` (address:port), `NAS_CERT_INTERVAL`, `NAS_CERT_TIMEOUT` override), and `homelab_ups_up`, `homelab_ups_on_battery`, `homelab_ups_low_battery`, `homelab_ups_battery_charge_percent`, `homelab_ups_battery_runtime_seconds`, `homelab_ups_load_percent` from `upsc ups@localhost`. Read-only, no secrets, no sudo. Grafana's "Alert metrics stale" rule fires if the file stops being refreshed.

**Usage:**
```bash
scripts/emit_alert_metrics.sh && command cat logs/textfile/homelab-alerts.prom
# cron (every minute):
#   * * * * * /home/mcheli/83rr-poweredge/scripts/cron-notify.sh alert-metrics /home/mcheli/83rr-poweredge/scripts/emit_alert_metrics.sh >> /home/mcheli/83rr-poweredge/logs/alert_metrics.log 2>&1
```

**When to Use:**
- Runs itself from cron; run by hand to check what the cert/UPS rules see

**Referenced in:** docs/OBSERVABILITY.md, homelab-k8s `apps/grafana/alerting/rules.yaml` (`hl-cert-expiry`)

---

### 20. `backup.sh` ⭐ NIGHTLY BACKUP
**Purpose:** Nightly backup of databases, volumes, configs, Seafile data and AI Context to the NAS (`/mnt/nas/83rr-backup`)
**Size:** 28KB
**Language:** Bash

**Description:**
Dumps the Postgres/MariaDB databases, rsyncs the project dir, Seafile data, `/data/ai-context` (notes + RAW vaults with git history) into `latest/` (the Docker-volume step went on 2026-12-16 with the volumes; the NAS keeps their frozen copies in `latest/docker-volumes/`), copies basic-memory's SQLite index with the SQLite backup API (`latest/ai-context-db/memory.db.gz`), hardlinks daily/weekly/monthly snapshots, prunes by the retention policy and, only if nothing failed, emits the `backup-heartbeat` doc to OpenSearch (its absence alerts). Since 2026-12-07 it also mirrors `/data/k3s-pg-dumps/` (the nightly `pg_dump` of each k3s CloudNativePG database, written at 01:30 UTC by a CronJob per app) to `latest/k3s-pg-dumps/`, and counts a namespace whose newest dump is 26 h or older as a failure (no heartbeat). Also since 2026-12-07 it writes `databases/tallied_globals_<ts>.sql.gz` (`pg_dumpall --globals-only` of `tallied-db`, the roles `pg_dump` leaves out; restore it before the Tallied dump). Since phase 5a (2026-12-07) `backup_k3s_volumes` mirrors the k3s PVCs listed in `K3S_VOLUMES` (ntfy `ntfy-data`, deptrack `deptrack-data`; host path looked up from the PV) to `latest/k3s-volumes/<ns>_<pvc>/`, a missing one counting as a failure, and the Dependency-Track dump comes from whichever copy is live (Compose `deptrack-db` or the CNPG pod `deptrack/deptrack-db-1`). The Tasks, Cookbook and Energy Monitor dumps (`databases/{tasks,cookbook,energy_monitor}_<ts>.sql.gz`) come from whichever copy is live (`backup_app_pg`): the Compose DB container while it runs (before 2026-12-08, or after a rollback), otherwise the CloudNativePG pod `<app>-db-1` in k3s. Since 2026-12-15 (Tasks #457) each run (not `--dry-run`) also records its steps where accounts without access to `/home/mcheli` can read them (`scripts/lib/backup-steps.sh`, tests in `test_backup_steps.py`): one line per step (ok/failed/aborted, seconds, the script's own failure message, never command output) plus START/END lines in `/data/backup-status/backup-steps.log` (0644, last 5000 lines), and one `backup-run` doc per run in OpenSearch (`result`, `exit_code`, `failed_steps`, `errors`). Every rsync mirror (k3s volumes, Docker volumes, AI Context) goes through `mirror_rsync` (`scripts/lib/backup-mirror.sh`, tests in `test_backup_mirror.py`): exit 0 and 24 (files vanished mid-copy) are success; anything else is retried once after `BACKUP_RETRY_DELAY` seconds (30), with the NAS mount checked first and remounted (`sudo mount /mnt/nas`) if it dropped; without the mount there is no retry, so nothing lands on the local disk. Since 2026-12-15, after a one-minute SMB drop ("Host is down (112)", rsync exit 11) failed the night's `asa/asa-data` mirror. Full details and restore steps: `docs/BACKUP_RESTORE.md`.

**Usage:**
```bash
scripts/backup.sh                     # full run (what cron runs at 02:00 UTC, through cron-notify.sh)
scripts/backup.sh --dry-run           # what would be copied and pruned
scripts/backup.sh --only ai-context   # AI Context mirror + basic-memory DB + the knowledge-data PVC only (no snapshot/cleanup/heartbeat)
scripts/backup.sh --only k3s-state    # only the k3s state copy (/data/k3s-state-backup -> latest/k3s-state)
tail -n 30 /data/backup-status/backup-steps.log   # which step failed (any account on the host)
```

**When to Use:**
- Runs itself nightly; run `--only ai-context` by hand after changing that part, or before risky work on the vaults

**Referenced in:** docs/BACKUP_RESTORE.md

---

### 21. `ha-unifi-bandwidth-guard.py` 🚀 HA UNIFI BANDWIDTH ALLOWLIST
**Purpose:** Keep Home Assistant's UniFi per-client RX/TX sensors to a short allowlist, so the recorder doesn't fill with every client's rate
**Size:** 10KB (+ `test_ha_unifi_bandwidth_guard.py`, unit tests for the filter and websocket framing)
**Language:** Python 3 (standard library only, including a minimal websocket client; runs on the server from cron)

**Description:**
The UniFi integration's bandwidth option creates an RX and a TX sensor for every client, and those for clients that join later arrive **enabled**. Every 10 minutes this job reads HA's entity registry over the LAN websocket API (`HA_URL`, default `http://192.168.1.121:8123`) and sets `disabled_by: user` on every enabled UniFi client RX/TX sensor (unique_id `rx-<mac>` / `tx-<mac>`) whose MAC isn't allowlisted. Built-in allowlist: R630, DESKTOP-G2025 (gaming PC), Mac mini (wired), Meta Quest 3, MarksNAS; `HA_BANDWIDTH_ALLOW` (comma-separated MACs) replaces it. It never enables anything and never touches port RX/TX sensors, trackers, other entities or the integration options. Quiet runs log nothing; runs that disable something append the entity ids to `logs/ha-unifi-bandwidth-guard.log` (no secrets). Uses the `HA_AUTO_UPDATE_TOKEN` that `ha-auto-update.py` already has in `.env`.

**Usage:**
```bash
scripts/ha-unifi-bandwidth-guard.py --dry-run            # what it would disable, changes nothing
scripts/ha-unifi-bandwidth-guard.py                      # a real run (what cron runs)
python3 -m unittest scripts/test_ha_unifi_bandwidth_guard.py
# cron (mcheli, every 10 minutes):
#   */10 * * * * /home/mcheli/83rr-poweredge/scripts/cron-notify.sh ha-unifi-bandwidth-guard /home/mcheli/83rr-poweredge/scripts/ha-unifi-bandwidth-guard.py >/dev/null 2>&1
```

**When to Use:**
- Runs itself; to add a device's bandwidth, add its MAC to the allowlist (or `HA_BANDWIDTH_ALLOW`) and re-enable its two sensors in HA
- Not needed if the UniFi bandwidth option is turned off again

**Referenced in:** this file (set up 2026-11-27 with the HA "Network" dashboard and alerts)

---

### 22. `ha-nws-wind-alert.py` 🚀 NWS WIND ALERT → HOME ASSISTANT
**Purpose:** Mirror an active NWS wind alert for home into HA helpers, so the front-yard inflatables' wind hold trips on it and can't clear until it ends
**Size:** 9KB (+ `test_ha_nws_wind_alert.py`, unit tests for the alert filter and the HA write plan)
**Language:** Python 3 (standard library only; runs on the server from cron)

**Description:**
Every 5 minutes it reads zone.home's latitude/longitude from HA (`/api/config`, so no location is stored in the repo), asks `https://api.weather.gov/alerts/active?point=<lat>,<lon>` (generic User-Agent `home-assistant-inflatables (contact: none)`) and keeps three UI helpers up to date: `input_boolean.nws_wind_alert_active`, `input_datetime.nws_wind_alert_ends` and `input_text.nws_wind_alert_event`. Matching events: Wind Advisory, High Wind Warning, Extreme Wind Warning, Tropical Storm Warning, Hurricane Warning (status Actual, not Cancel), in effect from `onset` (else `effective`) until `ends` (else `expires`). Only differences are written. HA's automation "Inflatables High Wind Shutoff" trips on the boolean and treats the alert as over once the end time has passed, so a dead poller can't hold the inflatables off for good. Fail-safe: any error changes nothing and is logged to `logs/ha-nws-wind-alert.log`; the job exits non-zero (one ntfy push through `cron-notify.sh`) only after 3 failed runs in a row (count in `logs/ha-nws-wind-alert.failures`). Uses `HA_AUTO_UPDATE_TOKEN` from `.env`; `HA_URL` overrides the default `http://192.168.1.121:8123`.

**Usage:**
```bash
scripts/ha-nws-wind-alert.py --dry-run            # what it would set, changes nothing
scripts/ha-nws-wind-alert.py                      # a real run (what cron runs)
python3 -m unittest scripts/test_ha_nws_wind_alert.py
# cron (mcheli, every 5 minutes):
#   */5 * * * * /home/mcheli/83rr-poweredge/scripts/cron-notify.sh ha-nws-wind-alert /home/mcheli/83rr-poweredge/scripts/ha-nws-wind-alert.py >/dev/null 2>&1
```

**When to Use:**
- Runs itself; run `--dry-run` to see what NWS has in effect for home right now
- Not needed once the inflatables are packed away (comment out the cron line; the helpers then stay off)

**Referenced in:** this file, `infrastructure/cron/crontab` (set up 2026-12-07 after the hold cleared three times during that day's Wind Advisory)

---

### 23. `offsite-backup.sh` ⭐ OFF-SITE BACKUP
**Purpose:** Encrypted off-site copy of the NAS backup (plus `/storage/share` and a few home-dir credential files) to a Cloudflare R2 bucket with restic
**Size:** 15KB (+ `infrastructure/offsite-backup/excludes.txt`)
**Language:** Bash (restic runs in the digest-pinned `restic/restic` container)

**Description:**
Backs up the consistent copies `backup.sh` made on the NAS (`latest/{ai-context,ai-context-db,config,seafile,docker-volumes}` and the newest dump of each database), minus Plex media, live/hot DB data dirs, Prometheus, the ARK install and regenerable caches. restic encrypts client-side; credentials come from `~/.config/restic-offsite/env` (mode 600, outside the repo; values in 1Password "R2 offsite backup (restic)"). `nightly` waits for a running `backup.sh` (up to 2 h), backs up, applies retention (everything of the last 31 days plus 7 daily / 4 weekly / 6 monthly, prune on Sundays with `--max-unused unlimited`; since 2026-12-16, so the R2 bucket lock rules never refuse a delete: `docs/offsite-backup.md` "Retention and bucket locks"), on Sundays runs `check --read-data-subset=5%` and a restore test with checksum comparison, then writes the textfile metrics (`logs/textfile/offsite-backup.prom`: `homelab_offsite_snapshots`, `homelab_offsite_repo_bytes`; every restore test writes `offsite-restore-test.prom`: `homelab_offsite_restore_test_success`, `homelab_offsite_restore_test_timestamp_seconds`) and sends the `offsite-backup-heartbeat` doc to OpenSearch. Containers are named `offsite-restic-<command>-<pid>`. Any failure exits non-zero for `cron-notify.sh`. Since 2026-12-16: the k3s state copy (`latest/k3s-state`), the newest 3 Home Assistant backups (NAS share `Critical`, `/mnt/critical/ha_backup_home`) and the newest `pre-upgrade-*` folder are included; when the NAS isn't mounted, `backup` reads the same data from the server's own folders (mapped to the same snapshot paths, restic as root, tag `nas-fallback`) and pushes a priority 4 ntfy alert instead of failing; `db-4h` (cron every 4 h at :45) backs up only the newest Tasks, Tallied, cookbook and energy-monitor dumps plus Tallied's roles (tag `db-4h`, the last 31 days kept). Full details and disaster recovery: `docs/offsite-backup.md`.

**Usage:**
```bash
scripts/offsite-backup.sh measure        # dry run of the selection into a throwaway local repo (no R2, no credentials)
scripts/offsite-backup.sh init           # once; no-op if the repository exists
scripts/offsite-backup.sh backup
OFFSITE_LIMIT_UPLOAD_KIB=5000 scripts/offsite-backup.sh backup   # optional upload cap in KiB/s (restic --limit-upload)
scripts/offsite-backup.sh restore-test   # restore samples, compare SHA-256, clean up
scripts/offsite-backup.sh snapshots
scripts/offsite-backup.sh metrics        # refresh the snapshot count / repo size metrics only (no backup)
scripts/offsite-backup.sh heartbeat      # send the success heartbeat by hand (after a manual first run)
scripts/offsite-backup.sh nightly        # what cron runs (log: logs/offsite-backup.log, newest run)
scripts/offsite-backup.sh db-4h          # what cron runs every 4 h (log: logs/offsite-backup-db.log)
OFFSITE_NAS_MOUNT=/nonexistent scripts/offsite-backup.sh backup        # test the NAS fallback without unmounting the NAS
OFFSITE_NAS_MOUNT=/nonexistent scripts/offsite-backup.sh restore-test  # restore test of the newest fallback snapshot
# cron (mcheli, 05:00 UTC; active since 2026-12-07):
#   0 5 * * * /home/mcheli/83rr-poweredge/scripts/cron-notify.sh offsite-backup /home/mcheli/83rr-poweredge/scripts/offsite-backup.sh nightly >/dev/null 2>&1
```

**When to Use:**
- Runs itself nightly once enabled; run `measure` after changing the selection, `restore-test` whenever you want proof the copy is readable

**Referenced in:** docs/offsite-backup.md, docs/BACKUP_RESTORE.md, infrastructure/cron/

---

### 24. `kuma-push-ark.sh` 🚀 ARK HEARTBEAT
**Purpose:** Feed Uptime Kuma's "ARK Server" push monitor from the host. **Retired 2026-12-16** (cron line commented out, monitor paused): the games portal turns ARK on and off, and Kuma's "ARK (games portal)" monitor reads its `/api/status/ark`, which counts "off on purpose" as up. Bring it back by uncommenting the crontab line and resuming the monitor together.
**Size:** 2KB
**Language:** Bash (cron every minute through `cron-notify.sh`)

**Description:**
Since 2026-12-07 the ARK monitor is a push monitor instead of a Docker-container monitor, so Kuma needs no docker.sock (a precondition for moving it to k3s, task #288; GameDig's ASA query gets 403 from Epic). ARK itself runs in k3s since the same day (phase 7): the script checks that the `asa` Deployment's pod is Ready (its readiness probe = 7777/udp bound); while the Deployment is at 0 (a rollback) it checks the Compose `asa` container and 7777/udp on the host as before. It then pushes `status=up` (or `down` with the reason) to `https://status.markcheli.com/api/push/<token>`, resolved to 127.0.0.1 so it goes straight to nginx and works wherever Kuma runs. The token is `KUMA_ARK_PUSH_TOKEN` in `.env` (fed to curl through a config on stdin, never on the command line); `setup_uptime_kuma.py` gives the monitor the same token. Exits 1 only when Kuma can't be reached (one cron-notify alert).

**Usage:**
```bash
scripts/kuma-push-ark.sh          # what cron runs; silent when up
```

**Referenced in:** infrastructure/cron/crontab, setup_uptime_kuma.py, docs/OBSERVABILITY.md (status page)

---

### 25. `kuma-maintenance.py` 🚀 PLANNED-STOP SILENCE
**Purpose:** Open or end an Uptime Kuma maintenance window for named monitors
**Size:** 3KB
**Language:** Python 3 (repo venv: uptime-kuma-api), on the server

**Description:**
A monitor in maintenance records MAINTENANCE beats and pushes nothing; ending the window pushes no "Up" either (pausing and resuming a monitor would). Use it before any planned stop of something Kuma watches. Finds Kuma at its Docker address or the k3s NodePort 30164, like `setup_uptime_kuma.py`; credentials from `.env`, never printed.

**Usage:**
```bash
venv/bin/python scripts/kuma-maintenance.py start "k3s move: Plex" "Plex"   # prints the id
venv/bin/python scripts/kuma-maintenance.py end 2
venv/bin/python scripts/kuma-maintenance.py list
```

**Referenced in:** CLAUDE.md, MCheli/homelab-k8s docs/runbook.md

---

### 26. `k8s-rollback.sh` ⚠️ EMERGENCY
**Purpose:** RETIRED 2026-12-16: refuses to run (exit 2). The Compose containers, images and Docker volumes it needed were deleted (Tasks #290/#385); roll back inside k3s instead. What it did while they existed:
**Size:** 12KB
**Language:** Bash (on the server as mcheli; kubectl, docker compose)

**Description:**
The one maintained rollback since the k3s move ended (it replaced the phase 7/8, Uptime Kuma and homelab-mcp move scripts, which are in git history). `edge` starts the Docker nginx (Docker's DNAT for 80/443 wins over the k3s edge's hostPorts at once); it must come first for any app nginx serves, since only it reaches Compose containers by name. `<app>` scales the k3s Deployment(s) to 0 where two writers would clash (the SQLite/single-writer apps, games, Plex, Seafile, Tallied), starts the Compose service from the `legacy-k8s-moved` profile (databases follow through `depends_on`), swaps the app's NodePort back to its Compose upstream in `infrastructure/nginx/conf.d/production.conf` (every use of that NodePort; `nginx -t`, reload, reverted on failure) and prints any extra step (Grafana datasource, Fluent Bit output, Kuma setup). Special cases: `tallied` also removes the 5432 externalIP; `fluent-bit` unlabels the node. homelab-mcp had a case too until it was retired (per-app MCP split; `infrastructure/homelab-mcp/README.md`). `house-transcriber` refuses until its Deployment is at 0 in git. Data comes back as of each app's cutover (2026-12-07/08). The Docker nginx serves this repo's `production.conf`, a copy as of the edge move. Rolling forward again: the script's header.

**Usage:**
```bash
scripts/k8s-rollback.sh edge          # first, for any app with a vhost
scripts/k8s-rollback.sh tasks         # or: make k8s-rollback a=tasks
```

**When to Use:**
- An app fails in k3s and a fix isn't quick, and Mark agreed to lose what changed since its cutover
- Never after Tasks #290 (the volumes and this script go together)

**Referenced in:** Makefile (k8s-rollback), docker-compose.yml, infrastructure/nginx/conf.d/production.conf, CLAUDE.md, README.md

---

### 27. `k8s-image.sh` 🏗️ DEPLOYMENT
**Purpose:** Build a server-built image (nginx-edge) and push it to the local registry k3s pulls from
**Size:** 2KB
**Language:** Bash (on the server as mcheli; docker, no sudo)

**Description:**
Task #292. The registry is MCheli/homelab-k8s `apps/registry`: a hostNetwork pod on 127.0.0.1:5000 (loopback only; containerd pulls `localhost:5000/...` over plain HTTP by default, Docker pushes to localhost without config). The script builds from `infrastructure/nginx/Dockerfile.edge` (it also built `obsidian-headless` until Obsidian Sync was retired on 2026-12-09: unused, 3 inbound files ever; Mark reads the notes at knowledge.markcheli.com, AI writes go through basic-memory, backups are the Seafile push, the NAS mirror, R2 off-site and git), tags `localhost:5000/<name>:<first 12 of the image id>` (an unchanged build gives the same tag), pushes, checks the registry lists the tag and prints the `newTag` to set in homelab-k8s. `PULL=1` refreshes the base image first (CVE rebuilds). It replaced `docker save | sudo k3s ctr images import`.

**Usage:**
```bash
make k8s-image i=nginx-edge             # = scripts/k8s-image.sh nginx-edge
PULL=1 scripts/k8s-image.sh nginx-edge
```

**Referenced in:** Makefile (k8s-image), CLAUDE.md, MCheli/homelab-k8s docs/runbook.md "Locally built images"

---

### 28. `ha-printer-jobs.py` 🚀 3D PRINTER JOBS → DIARY RAW DUMP
**Purpose:** Record what printed on the Bambu Lab X1 Carbon each day, for the nightly daily diary
**Size:** 31KB (+ `test_ha_printer_jobs.py`: finish, failure, cancel, pause/resume, a job over midnight, a start before recording began, no prints, file shape)
**Language:** Python 3 (standard library only; runs on the server from cron)

**Description:**
Reads the printer's history from Home Assistant over the LAN REST API (`HA_URL`, default `http://192.168.1.121:8123`; **GET only**: `/api/states` and `/api/history/period`, never a service call). The entities come from the ha-bambulab integration and are found by their `sensor.*_print_status` suffix (`PRINTER_PREFIX` overrides). For each local day (America/New_York) it writes `/data/ai-context/raw/3d-printer/YYYY/YYYY-MM-DD/printer.json` (a plain-English `summary` and a `jobs` list: name, start, end, duration, outcome finished/failed/cancelled/in progress, filament weight and length, layers, AMS filament type/name/colour, pauses, print and HMS errors) and then `manifest.json` (machine `3d-printer`, generator `83rr-poweredge ha-printer-jobs/<version>`, `sources.printer` ok/empty/unavailable/error; today is `complete: false, partial: true`), plus `3d-printer/README.md`. A job belongs to the day it ended; one still printing at the end of a day is listed there as "in progress". History is read from 48 h before the day, so overnight jobs are whole; a job already printing when HA first recorded the printer gets start "unknown, before recording began". Each run rewrites today and the three days before (late finishes, outages); days ending before HA's first printer record are skipped. Bambu reports a user cancel as "failed": it is called "cancelled" only when the print error code says so or the printer went straight back to idle. If HA can't be reached nothing already written is touched (only a missing today gets an `unavailable` manifest) and the run exits 1, so `cron-notify.sh` pushes. Files are 0644, folders 0775, owner mcheli, like the other raw writers; the Knowledge notes connector's `raw_*` tools see them at `3d-printer/...`. Uses `HA_AUTO_UPDATE_TOKEN` from `.env` (`RAW_DIR` overrides the output root). Log: `logs/ha-printer-jobs.log` (no secrets).

**Usage:**
```bash
scripts/ha-printer-jobs.py --dry-run               # print each day's printer.json, write nothing
scripts/ha-printer-jobs.py                         # today + the three days before (what cron runs)
scripts/ha-printer-jobs.py --date 2026-12-09       # one day
scripts/ha-printer-jobs.py --backfill              # every day HA still has history for (~10 days)
python3 -m unittest scripts/test_ha_printer_jobs.py
# cron (mcheli; 22:40 America/New_York, before the Mac mini collector at 22:45 and the diary at 23:19):
#   40 2,3 * * * /home/mcheli/83rr-poweredge/scripts/cron-notify.sh ha-printer-jobs /home/mcheli/83rr-poweredge/scripts/ha-printer-jobs.py --at-hour 22 >/dev/null 2>&1
```

**When to Use:**
- Runs itself nightly; `--dry-run` shows what HA has for the printer right now
- `--backfill` after an outage of more than a few days

**Referenced in:** this file, `infrastructure/cron/crontab`, `infrastructure/cron/README.md`, `/data/ai-context/raw/3d-printer/README.md` (set up 2026-12-09)

---

### 29. `ai-context/notes-secret-scan.sh` 🔐 NOTES SECRET SCAN
**Purpose:** Weekly gitleaks scan of the AI Context notes vault's whole git history (the MCheli/notes repo)
**Language:** Bash (+ a few lines of Python 3 to print the report without values)

**Description:**
Every other MCheli repo runs the shared `security / secrets` check on GitHub (MCheli/.github `security.yml`). `notes` can't: `git-autocommit.sh` pushes it with a plain `git push`, so any commit added on GitHub would make every later push fail, and a scan in the public MCheli/.github repo would put note file names into public logs. So the server scans `/data/ai-context/notes` itself, read-only, with the same pinned gitleaks (8.30.1, installed on first run into `~/.local/share/gitleaks/8.30.1/` from the release tarball, sha256-checked, no root) and the shared config (`.gitleaks.toml` fetched from MCheli/.github main, last good copy cached). It prints counts and rule / file / line / commit / fingerprint only, never a value, and exits 1 when anything is found, so `cron-notify.sh` sends one ntfy push ("cron job failed: notes-secret-scan"). False positives: add the fingerprint to `/data/ai-context/notes-gitleaksignore` (outside the vault, never committed) with a `#` comment above it. Log: `/data/ai-context/logs/notes-secret-scan.log`. Every repo script a crontab line runs must be committed executable (`git update-index --chmod=+x`); `scripts/test_crontab.py` checks it in CI.

**Usage:**
```bash
scripts/ai-context/notes-secret-scan.sh                    # /data/ai-context/notes
scripts/ai-context/notes-secret-scan.sh /path/to/repo      # any local git repo
# cron (mcheli; Saturdays 05:40 UTC, before the weekly security sweep):
#   40 5 * * 6 /home/mcheli/83rr-poweredge/scripts/cron-notify.sh notes-secret-scan /home/mcheli/83rr-poweredge/scripts/ai-context/notes-secret-scan.sh >> /data/ai-context/logs/notes-secret-scan.log 2>&1
```

**When to Use:**
- Runs itself weekly; by hand after pasting anything credential-like into a note
- A real finding: rotate the credential, then remove it from the note (history keeps it; the vault is private)

**Referenced in:** this file, `infrastructure/cron/crontab`, MCheli/.github `README.md` (set up 2026-12-10)

---

### 30. `infrastructure/host-apply/apply.sh` (`host-apply`) 🔐 HOST APPLY JOB
**Purpose:** Apply root-level host config (sudoers drop-ins, systemd units, apt packages) from `infrastructure/host-apply/managed/` on a verified `main`, so root changes are PRs, not hand-run scripts
**Language:** Bash (git, jq, curl)

**Description:**
Installed as `/usr/local/sbin/host-apply` by `infrastructure/host-apply/install.sh` (once, root). After that, `host-apply.timer` runs it every 5 minutes through a root-owned copy of `cron-notify.sh`. It fetches `main` into `/opt/host-apply`. A SHA it hasn't applied yet must descend from the last applied one, and the public GitHub API must report it `verification.verified`. It then installs or removes only files it installed itself (manifest in `/var/lib/host-apply/`). Sudoers files pass `visudo -cf` and then `visudo -c`. It refreshes its own files from the same SHA. Log: `/var/log/host-apply.log` and `journalctl -u host-apply`. Details and safety checks: `infrastructure/host-apply/README.md`. Unit test: `scripts/test_host_apply.py` (fakes for curl, visudo, systemctl, apt; part of `make test-unit`).

**Usage:**
```bash
sudo host-apply --dry-run                 # what origin/main would change
sudo systemctl start host-apply.service   # apply now instead of waiting for the timer
sudo tail -n 20 /var/log/host-apply.log
```

**Programs it installs** (`managed/bin/`, tests in `scripts/`): `smart-health`, `server-thermals` (every-minute read-only iDRAC fans/temperatures/power → `server-thermals.prom`, `scripts/test_server_thermals.py`), `memory-errors` (hourly read-only count of the GHES memory error records in the kernel log, per DIMM → `memory-errors.prom`, `scripts/test_memory_errors.py`), `k3s-state-backup`, `image-cleanup` (weekly unused Docker/containerd image removal, `scripts/test_image_cleanup.py`; `sudo /usr/local/lib/host-apply/bin/image-cleanup --dry-run`), `claude-agent-account` (the agent login with full sudo, Mark's decision 2026-12-16), `nas-mount-retry` (every 2 minutes: mounts `/mnt/nas` again once the NAS answers after it booted later than the R630, `scripts/test_nas_mount_retry.py`), `nut-pre-shutdown` and `nas-ups-poweroff` (what NUT runs before the R630 halts, and the NAS power-off it ends with, `scripts/test_nas_ups_poweroff.py`). Details: `infrastructure/host-apply/README.md`.

**When to Use:**
- Any sudoers, systemd unit or apt package change on the R630: a PR touching `infrastructure/host-apply/managed/`

**Referenced in:** `infrastructure/host-apply/README.md`, `CLAUDE.md` (host-level config), knowledge note "02-systems/server-platform/Host apply job" (set up 2026-12-11)

---

### 31. `ha-logs-pull.py` 📜 HOME ASSISTANT LOGS → OPENSEARCH
**Purpose:** Get Home Assistant's own logs into OpenSearch (HA has no remote syslog, and on HA OS no log file either)
**Size:** 8KB (+ `test_ha_logs_pull.py`, unit tests for the cursor bookkeeping and the log file)
**Language:** Python 3 (standard library only; runs on the server from cron)

**Description:**
Every minute it reads HA OS's journal through Home Assistant's Supervisor proxy (`/api/hassio/{core,supervisor,host}/logs?verbose&no_colors`) and appends each new entry, one line, `<time with zone> <host> <identifier>[pid]: <message>`, to `logs/home-assistant.log`. Fluent Bit already tails `logs/*.log` (homelab-k8s `apps/fluent-bit`) and labels these lines `container_name` `device-homeassistant`, `source=device`, `app` = the journal identifier (`homeassistant`, `hassio_supervisor`, `systemd`...), into `logs-host-*` (90 days). Only new entries are read: the Supervisor API takes `Range: entries=<cursor>:<skip>:<count>` and returns `X-First-Cursor`; `logs/ha-logs-pull.state.json` keeps each stream's cursor and how many entries came with it. First run (or a cursor the journal lost): the last 1000 entries per stream. The file is renamed to `home-assistant.log.1` past 50 MB (about 1.5-2 MB a day). Every HA log route needs an admin user (no read-only token type exists), so it reuses `HA_AUTO_UPDATE_TOKEN` from `.env` (1Password Agents "HA agent token") and makes read-only calls only; `HA_URL` overrides `http://192.168.1.121:8123`. Fail-safe: errors go to `logs/ha-logs-pull.log`; the job exits non-zero (one ntfy push through `cron-notify.sh`) only after 10 failed runs in a row, so an HA restart or update stays quiet.

**Usage:**
```bash
scripts/ha-logs-pull.py --dry-run     # how many new entries per stream, writes nothing
scripts/ha-logs-pull.py               # a real run (what cron runs)
python3 -m unittest scripts/test_ha_logs_pull.py
# cron (mcheli, every minute):
#   * * * * * /home/mcheli/83rr-poweredge/scripts/cron-notify.sh ha-logs-pull /home/mcheli/83rr-poweredge/scripts/ha-logs-pull.py >/dev/null 2>&1
```

**When to Use:**
- Runs itself; read the result with the control connector (`control_logs_search source=device-homeassistant`) or OpenSearch Dashboards (`container_name:device-homeassistant`)
- Start over: delete `logs/ha-logs-pull.state.json` (the next run reads the last 1000 entries again)

**Referenced in:** this file, `infrastructure/cron/crontab`, homelab-k8s `apps/fluent-bit` (set up 2026-12-16, Tasks #459)

---

### 32. `nas-dsm-cert-deploy.py` 🔐 NAS CERTIFICATE DEPLOY
**Purpose:** Load the server's Let's Encrypt certificate for `nas.ops.markcheli.com` into the Synology NAS's DSM (agent task #551)
**Size:** 24KB (+ `test_nas_dsm_cert_deploy.py`: a fake DSM over TLS with a throwaway CA)
**Language:** Python 3 (standard library only) plus the `openssl` and `kubectl` commands

**Description:**
Run last by `renew-letsencrypt-certs.sh` when the lineage `~/letsencrypt/config/live/nas.ops.markcheli.com` exists. Compares the SHA-256 fingerprint of the certificate the NAS serves on 443 and 5001 (SNI `nas.ops.markcheli.com`) with the lineage's: the same on both → one line, exit 0, no DSM login (so every night is quiet, and a certificate something else put there is replaced by ours). Otherwise it refuses a lineage that is expired, doesn't match its key, doesn't name `nas.ops.markcheli.com`, doesn't chain to a trusted root (a staging certificate would lock it out) or expires before a served certificate for the same name. A served certificate for the name that expires later than ours and passes normal TLS verification (something else installed it, e.g. a hand import in DSM) is left as it is: one line, exit 0, no login; ours takes over once it renews and is the later one. If that later certificate doesn't verify, it fails. Otherwise it reads the DSM login (`claude-agent`) from the k3s Secret `nas-credentials/nas-dsm-login` (External Secrets from 1Password, homelab-k8s `apps/external-secrets-stores/nas-dsm-login.yaml`) through kubectl's stdout; logs in over HTTPS with certificate verification (credentials in the POST body; session id as the `id` cookie, SynoToken as `X-SYNO-TOKEN`, never in a URL); finds exactly one DSM certificate described `nas.ops.markcheli.com` (never creates one); imports key, cert and intermediate over its id with the same description (`as_default` only if it is the default already), like acme.sh's `deploy/synology_dsm.sh`; logs out; waits up to 3 minutes until 443 and 5001 serve the new certificate (DSM restarts its web server); logs in again (proving the new certificate verifies) and checks the entry kept its id, default flag and bound services. Never prints the password, session id, SynoToken or key.

Exit codes: 0 done or nothing to do (including "newer valid certificate, leaving it"), 2 lineage refused or missing (or a later served certificate that doesn't verify), 3 NAS unreachable (or its certificate doesn't verify for the login), 4 login unavailable or refused (DSM code named, e.g. 400 wrong password, 407 IP blocked), 5 DSM API error or not exactly one entry, 6 new certificate not served in time, 7 entry changed by the import, 1 unexpected. The last line of a failure, `nas-cert: FAILED (exit N): <reason>`, goes into the `renew_failed` alert.

**Usage:**
```bash
scripts/nas-dsm-cert-deploy.py --compare-only   # fingerprints only, no login
scripts/nas-dsm-cert-deploy.py --check          # + login, list: entry id, default, services, what it would do; changes nothing
scripts/nas-dsm-cert-deploy.py                  # what the nightly run does
python3 -m unittest scripts/test_nas_dsm_cert_deploy.py
```
`--lineage`, `--host`, `--ports`, `--api-port`, `--kubectl`, `--kubeconfig`, `--cafile` (tests), `--wait` override the defaults.

**When to Use:**
- Runs itself every night; `--check` to see the DSM entry; a plain run after a hand-issued certificate
- Roll back: docs/LETSENCRYPT_LOCAL_SSL.md "NAS certificate"

**Referenced in:** docs/LETSENCRYPT_LOCAL_SSL.md, CLAUDE.md (Certificates), homelab-k8s `apps/external-secrets-stores/nas-dsm-login.yaml`

---

### 33. `cloudflare-ddns.py` 🌐 PUBLIC ADDRESS → CLOUDFLARE DNS
**Purpose**: Keep the public `markcheli.com` A records on the home's dynamic public address
**Status**: ✅ Active (cron, every 5 minutes)

The home's public address changed in the 2026-12-24 power outage and every public site answered 522 until the records were fixed by hand (Tasks #574). Every 5 minutes this job asks three lookup services (api.ipify.org, checkip.amazonaws.com, ipv4.icanhazip.com; generic User-Agent) for the address: at least two must give the same public IPv4 address and none may disagree. If it equals the address last applied (`logs/cloudflare-ddns.json`) the run ends with no Cloudflare call. Otherwise it PATCHes only `content` on every A record whose value is exactly the old address (name, proxied and TTL stay; `*.ops` and every other record are never touched), moves the state only when every update succeeded, and sends one ntfy push naming what does not follow by itself (the "your own devices" address in the OpenSearch pipeline and `nginx-5xx-burst` monitor). ARK's `-PublicIPForEpic` follows by itself since 2026-12-25: homelab-k8s `apps/asa` resolves `ark.markcheli.com` (one of these A records) at every start. With no state file it adopts the current address when records already hold it and otherwise asks for `--from-ip`; it never guesses. Fail-safe: an error changes nothing more and is logged to `logs/cloudflare-ddns.log`; the job exits non-zero (one ntfy push through `cron-notify.sh`) only after 3 failed runs in a row. Uses `CLOUDFLARE_API_TOKEN` from `.env` (never printed).

```bash
scripts/cloudflare-ddns.py --dry-run              # what it would change, writes nothing
scripts/cloudflare-ddns.py                        # a real run (what cron runs)
scripts/cloudflare-ddns.py --from-ip 203.0.113.7  # one-off: the records still hold this address
python3 -m unittest scripts/test_cloudflare_ddns.py
```

---

## 📁 Directory Structure

```
scripts/
├── README.md                         # This file
├── test_infrastructure.py            # ⭐ Main testing script (on the server)
├── backup.sh, offsite-backup.sh      # ⭐ Nightly NAS backup, off-site restic copy
├── cron-notify.sh                    # 🚀 Cron wrapper: failures → ntfy, results → textfile metrics
├── emit_alert_metrics.sh, emit_security_telemetry.sh   # 📊 / 🔐 textfile metrics and security telemetry (cron)
├── k8s-rollback.sh                   # retired 2026-12-16 (refuses to run; Compose volumes deleted)
├── k8s-image.sh                      # 🏗️ Server-built images → local registry
├── k3s-roll.sh, tasks-deploy.sh, cookbook-deploy.sh   # 🏗️ Newest image now, deploys with DB backup
├── kuma-maintenance.py, kuma-push-ark.sh, setup_uptime_kuma.py   # 🚀 Uptime Kuma: silence, ARK heartbeat, monitors
├── alert-test.sh                     # 🚀 Weekly alert path check (ntfy)
├── logq.sh, opensearch_diagnostic.py # 📊 OpenSearch queries
├── renew-letsencrypt-certs.sh        # 🔐 Let's Encrypt renewal + edge Secrets (cron)
├── sbom-scan.sh, install-syft.sh, deptrack-setup.sh   # 🔐 SBOMs → Dependency-Track
├── deptrack-exploitable.py        # 🔐 sbom-scan.sh's urgent alert (after the triage replays)
├── cloudflare_dns_manager.py, cloudflare_cache_purge.py, cloudflare_security_*.sh   # 🌐 Cloudflare
├── ha-auto-update.py, ha-unifi-bandwidth-guard.py, ha-nws-wind-alert.py, ha-printer-jobs.py (+ test_*.py)   # Home Assistant jobs (cron)
├── backup-sudoers                    # the narrow sudoers rule backup.sh needs (installed by hand)
├── ai-context/                       # 🔄 Notes vault: bm.py (basic-memory client) + BM-CLIENT.md, recent-ai-changes.py, git-autocommit.sh, seafile-backup-push.py, seafile-pull.py (retired)
└── one-time/                         # One-off scripts (root): seafile_conf_migrate.py, webmin-disable.sh, mark-sudo-batch-2026-12-11.sh
```

---

## 🔄 Script Workflow

### Change and verify
```bash
# Cluster config: PR to MCheli/homelab-k8s, Argo CD syncs main; then on the server:
make status && make health
make test                              # scripts/test_infrastructure.py
# Host scripts in this repo: unit tests first
make test-unit                         # uv run pytest, or venv/bin/python -m unittest without uv
```

### Troubleshooting
```bash
make status                            # what isn't Synced/Healthy/Running
make k8s-logs a=APP                    # one app's logs
scripts/logq.sh errors 6               # errors across everything, last 6 h (OpenSearch)
python scripts/opensearch_diagnostic.py errors --hours 24
```

---

## 📝 Maintenance Instructions

- **Adding a script**: shebang and a header comment saying what it does and how to run it; `chmod +x` for shell scripts; a section here (purpose, language, usage, when to use, what references it); CLAUDE.md if it changes a standard workflow.
- **Changing a script**: update its section here and its usage examples; run its tests and `make test`.
- **Retiring a script**: delete it (git history keeps it), remove its section and every reference (`grep -rn <name>`).

---

## ⚙️ Environment Setup

Python scripts use the repo venv at `./venv`: `make setup` (with uv: `uv sync --frozen` into `./venv` from `uv.lock`; without uv, as on the server: `python3 -m venv venv` and `venv/bin/pip install -r requirements.txt`, which `make lock` generates from `uv.lock`). Dependencies go in `pyproject.toml`; `make lock` updates `uv.lock` and `requirements.txt`. Scripts read the root `.env` (Cloudflare token and zone, app secrets, `OPS_BASIC_AUTH_*`, `LOCAL_IP`); never print its values.

---

## 📚 Related Documentation

- **CLAUDE.md** - how agents operate the server
- **README.md** - project overview
- **scripts/one-time/README.md** - one-off scripts
- **MCheli/homelab-k8s** (private) - manifests and runbook

---

**🤖 Auto-Update Instruction:** update this file whenever a script is added, significantly changed, removed or its usage changes; update "Last Updated" and keep the format.
