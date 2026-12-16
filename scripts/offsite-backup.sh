#!/bin/bash
# =============================================================================
# offsite-backup.sh — encrypted off-site copy of the homelab (restic → R2)
# =============================================================================
# Runs restic in a container (image pinned by digest below) and backs up to a
# Cloudflare R2 bucket. restic encrypts on this host before anything leaves it.
# Docs, include/exclude reasoning and disaster recovery: docs/offsite-backup.md
#
# Usage:
#   offsite-backup.sh init           # create the repository (once; no-op if it exists)
#   offsite-backup.sh backup         # one snapshot (waits for backup.sh first)
#   offsite-backup.sh forget [--prune]   # apply retention (everything 31 days, 7 daily,
#                                    # 4 weekly, 6 monthly; R2 bucket locks, below)
#   offsite-backup.sh check          # verify the repository + read 5% of the data
#   offsite-backup.sh restore-test   # restore sample files, compare checksums
#   offsite-backup.sh nightly        # cron: backup, forget (prune + check +
#                                    # restore-test on Sundays), metrics, heartbeat
#   offsite-backup.sh db-4h          # cron every 4 h: only the newest app database
#                                    # dumps (tag db-4h, 31 days kept)
#   offsite-backup.sh snapshots      # list snapshots
#   offsite-backup.sh heartbeat      # send the success heartbeat by hand (after a
#                                    # manual first backup + restore-test passed)
#   offsite-backup.sh measure        # dry run against a throwaway local repo:
#                                    # what a backup would read/add (no R2 contact)
#   offsite-backup.sh metrics        # refresh the snapshot count / repo size
#                                    # textfile metrics only (no backup; reads R2's index)
#
# Prometheus textfile metrics (logs/textfile/, read by node-exporter; atomic
# tmp + mv):
#   offsite-backup.prom        homelab_offsite_snapshots, homelab_offsite_repo_bytes,
#                              homelab_offsite_metrics_timestamp_seconds
#                              (nightly after forget, and `metrics`)
#   offsite-restore-test.prom  homelab_offsite_restore_test_success (1/0),
#                              homelab_offsite_restore_test_timestamp_seconds
#                              (every restore-test, pass or fail: Sundays)
#
# Containers are named offsite-restic-<restic command>-<pid> and
# offsite-restic-measure-<pid>, so `docker ps` shows what is running.
#
# OFFSITE_LIMIT_UPLOAD_KIB=5000 caps uploads at that many KiB/s (restic
# --limit-upload) for any subcommand; unset or empty means no limit.
#
# Credentials: ~/.config/restic-offsite/env (mode 600, OUTSIDE the repo), one
# KEY=value per line, no quotes or `export` (it is a docker --env-file):
#   RESTIC_REPOSITORY=s3:https://<account-id>.r2.cloudflarestorage.com/<bucket>
#   RESTIC_PASSWORD=<repository password>
#   AWS_ACCESS_KEY_ID=<R2 API token access key id>
#   AWS_SECRET_ACCESS_KEY=<R2 API token secret>
#   AWS_DEFAULT_REGION=auto
# The values live in 1Password (vault Agents, item "R2 offsite backup (restic)").
# Without RESTIC_PASSWORD the backup can never be read: keep it in 1Password.
#
# What it reads (read-only mounts, see infrastructure/offsite-backup/excludes.txt):
#   - the consistent copies backup.sh wrote to the NAS: latest/{ai-context,
#     ai-context-db,config,seafile,docker-volumes,k3s-state}, every k3s PVC
#     mirror (latest/k3s-volumes), the newest dump of each database in
#     databases/ and the newest CloudNativePG dump of every other namespace
#     (latest/k3s-pg-dumps: the demos), and the newest pre-upgrade-* folder
#     (copies taken before an upgrade, which exist only on the NAS)
#   - the newest HA_BACKUPS_KEEP Home Assistant backups (already encrypted by
#     HA) from the NAS share Critical (/mnt/critical/ha_backup_home, mounted
#     read-only by host-apply's mnt-critical.automount) as /src/ha-backups/
#   - /storage/share, and ~/.secrets, ~/.config/deptrack, ~/.ssh, ~/.kube
# NOT: Plex media (/storage/media), live database data dirs, the ARK install.
#
# NAS fallback (DR gap 1, 2026-12-16): when the NAS is not mounted, `backup`
# no longer stops. It backs up the same data straight from the server's own
# folders, mounted at the paths they have in the NAS copy (so the snapshot
# looks the same and the excludes and restore steps don't change): the
# CloudNativePG dumps, fresh Seafile MariaDB and Tallied roles dumps (written
# to FALLBACK_DIR), /data/ai-context (without basic-memory's live index, which
# rebuilds from the notes), /storage/seafile, the checkout with .env, Let's
# Encrypt, the NAS credentials, the k3s state copy and every K3S_VOLUMES PVC.
# Not in a fallback snapshot: the frozen Docker volume copies, the HA backups
# and pre-upgrade folders (they live on the NAS). The snapshot gets the tag
# FALLBACK_TAG instead of `nightly`, restic runs as root in its container (the
# PVCs and Seafile's files are not all mcheli's) and a high-priority ntfy push
# says the NAS was missing. OFFSITE_NAS_MOUNT points the NAS check elsewhere
# (a test of this path without unmounting the NAS: OFFSITE_NAS_MOUNT=/nonexistent).
#
# Cron (infrastructure/cron/crontab), 05:00 UTC after backup.sh (02:00):
#   0 5 * * * .../scripts/cron-notify.sh offsite-backup .../scripts/offsite-backup.sh nightly >/dev/null 2>&1
# and every 4 hours, 15 minutes after the CloudNativePG dumps (homelab-k8s:
# Tasks, Tallied, cookbook and energy-monitor at 01:30, 05:30, ... 21:30 UTC):
#   45 1-23/4 * * * .../scripts/cron-notify.sh offsite-backup-db .../scripts/offsite-backup.sh db-4h >/dev/null 2>&1
# db-4h waits up to 90 min for a running nightly instead of failing.
# `nightly` writes its log to logs/offsite-backup.log (newest run only).
# Any failure exits non-zero, so cron-notify.sh pushes to ntfy. A successful
# nightly run sends the OpenSearch heartbeat `offsite-backup-heartbeat`
# (monitor offsite-backup-no-heartbeat).
# =============================================================================

set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
LOG_FILE="${PROJECT_DIR}/logs/offsite-backup.log"
LOCK_FILE="${PROJECT_DIR}/logs/offsite-backup.lock"
ENV_FILE="${OFFSITE_ENV_FILE:-${HOME}/.config/restic-offsite/env}"
EXCLUDE_FILE="${PROJECT_DIR}/infrastructure/offsite-backup/excludes.txt"
CACHE_DIR="${HOME}/.cache/restic-offsite"
TEXTFILE_DIR="${OFFSITE_TEXTFILE_DIR:-${PROJECT_DIR}/logs/textfile}"   # node-exporter textfile collector

# restic 0.20.0, multi-arch index digest. Bump deliberately (not watchtower).
RESTIC_IMAGE="restic/restic:0.20.0@sha256:93999df80d4ac6cb148e82d2ef1fe6a81996f17ff535e772723538211b31555a"
# Fixed so snapshots group together wherever the job runs (container, k8s pod).
SNAPSHOT_HOST="83rr-poweredge"
SNAPSHOT_TAG="nightly"

NAS_MOUNT="${OFFSITE_NAS_MOUNT:-/mnt/nas}"
NAS_BACKUP="${NAS_MOUNT}/83rr-backup"
# NAS fallback (header): tag, root-owned staging for fresh dumps, own cache.
FALLBACK_TAG="nas-fallback"
# Prefix for the server folders the fallback and db-4h read (tests only).
SRV_ROOT="${OFFSITE_SERVER_ROOT:-}"
FALLBACK_DIR="${SRV_ROOT}/data/offsite-fallback"
FALLBACK_CACHE_DIR="${HOME}/.cache/restic-offsite-fallback"
KUBECTL=("${OFFSITE_KUBECTL:-/usr/local/bin/kubectl}" --kubeconfig "${HOME}/.kube/config")
# Home Assistant backups (Synology DSM agent → share Critical, ha_backup_home).
HA_BACKUP_DIR="${OFFSITE_HA_BACKUP_DIR:-/mnt/critical/ha_backup_home}"
HA_BACKUPS_KEEP=3
HA_BACKUP_MAX_AGE_H=50     # HA backs up daily; older than this = warn on ntfy
ENV_DOTFILE="${PROJECT_DIR}/.env"   # NTFY_PUBLISH_TOKEN (read with grep, never sourced)
NTFY_URLS=("http://192.168.1.179:30105/" "https://ntfy.markcheli.com/")
# The mode cmd_backup chose: nas (normal) or fallback. Other subcommands
# use the NAS if it is mounted, else the fallback mapping.
MODE=""
RESTIC_AS_ROOT=0   # 1 only for a fallback `backup` (root-owned sources)
SNAP_TAG="nightly"
DUMPS_HOST_DIR="${NAS_BACKUP}/databases"
PG_DUMPS_HOST_DIR="${NAS_BACKUP}/latest/k3s-pg-dumps"
# Database dump series in databases/ (backup.sh): the newest of each is backed up.
DB_SERVICES=(seafile tallied tallied_globals tasks cookbook energy_monitor deptrack)
DUMP_MAX_AGE_H=30

# Host path -> container path. Missing optional sources are skipped (a mount
# of a missing path would make docker create it as root). In fallback mode
# set_mode replaces REQUIRED_SOURCES with the server's own folders.
REQUIRED_SOURCES=("${NAS_BACKUP}:/src/nas")
OPTIONAL_SOURCES=(
    "/storage/share:/src/share"
    "${HOME}/.secrets:/src/home/secrets"
    "${HOME}/.config/deptrack:/src/home/config-deptrack"
    "${HOME}/.ssh:/src/home/ssh"
    "${HOME}/.kube:/src/home/kube"
)
# Backup targets under /src/nas (the database dumps are added at run time).
NAS_TARGETS=(
    latest/ai-context
    latest/ai-context-db
    latest/config
    latest/seafile
    latest/docker-volumes
    # Every k3s PVC mirror (backup.sh K3S_VOLUMES: ntfy, Dependency-Track's
    # KEK, knowledge, session-dispatch, imessage-mcp, control-page, Grafana,
    # Uptime Kuma, the game worlds, Plex's
    # config), with the per-volume choices the Compose volumes had (excludes:
    # no Prometheus TSDB, ARK only its saves, Plex no caches; the media
    # library stays out). Whole folder since 2026-12-08 (task #295).
    latest/k3s-volumes
    # The k3s cluster state copy (datastore, token, TLS, the Secrets no
    # controller owns; backup.sh backup_k3s_state, DR gap 12, 2026-12-16).
    latest/k3s-state
)
# CloudNativePG nightly dumps (backup.sh mirrors /data/k3s-pg-dumps to
# latest/k3s-pg-dumps/<namespace>/): the newest dump of each namespace (and
# Tallied's newest roles dump) is added, except where backup.sh already writes
# that database into databases/ (DB_SERVICES above), so every database is
# off-site exactly once: the demos, and anything moved later.
K3S_DUMPS_COVERED=(tasks cookbook energy-monitor deptrack tallied seafile)

# db-4h (every 4 hours): the newest dump of these namespaces plus fresh Tallied
# roles, so the off-site copy of the app data is at most ~4 h old. Kept: every
# db-4h snapshot of the last KEEP_WITHIN (~186, under 1 MB each); the nightly
# snapshots keep the longer history.
DB4H_TAG="db-4h"
DB4H_NAMESPACES=(tasks tallied cookbook energy-monitor)
DB4H_MAX_AGE_H=6
# Retention vs the R2 bucket locks (DR gap 17, 2026-12-16; docs/offsite-backup.md
# "Retention and bucket locks"): the bucket refuses deletes under data/ and
# snapshots/ for 30 days after upload, and a restic forget that can't delete a
# snapshot file fails as a whole. So no forget may ever pick a snapshot younger
# than 31 days (restic measures --keep-within from the group's newest snapshot,
# which is never newer than now, so this keeps at least every snapshot of the
# last 31 days), and prune keeps partly used packs (--max-unused unlimited)
# instead of repacking young ones. Never shorten KEEP_WITHIN below the lock + 1 day.
KEEP_WITHIN="31d"
KEEP_DAILY=7
KEEP_WEEKLY=4
KEEP_MONTHLY=6
CHECK_SUBSET="5%"
WAIT_FOR_BACKUP_S=7200      # wait up to 2 h for a running backup.sh
# Optional upload cap in KiB/s (restic --limit-upload), e.g. for a big first
# upload while the home uplink is in use. Empty = no limit.
LIMIT_UPLOAD_KIB="${OFFSITE_LIMIT_UPLOAD_KIB:-}"

# K3S_VOLUMES (namespace/pvc), shared with backup.sh.
# shellcheck source=lib/k3s-volumes.sh
source "$(dirname "$(readlink -f "$0")")/lib/k3s-volumes.sh"

log()   { echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*"; }
error() { echo "[$(date '+%Y-%m-%d %H:%M:%S')] ERROR: $*" >&2; }
die()   { error "$*"; exit 1; }

usage() {
    sed -n '/^# Usage:/,/^# Credentials:/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'
    exit 2
}

# --- restic in a container ----------------------------------------------------
MOUNTS=()
build_mounts() {
    local spec host
    MOUNTS=()
    for spec in "${REQUIRED_SOURCES[@]}"; do
        host="${spec%%:*}"
        # Fallback sources were checked as root (root_missing_paths): the
        # PVC folders and /root are not visible to mcheli.
        [[ "$SOURCES_CHECKED_AS_ROOT" == 1 || -d "$host" ]] || die "source ${host} not found"
        MOUNTS+=(-v "${spec}:ro")
    done
    for spec in "${OPTIONAL_SOURCES[@]}"; do
        host="${spec%%:*}"
        if [[ -e "$host" ]]; then
            MOUNTS+=(-v "${spec}:ro")
        else
            log "optional source ${host} not found, skipping"
        fi
    done
    MOUNTS+=(-v "${EXCLUDE_FILE}:/etc/restic/excludes.txt:ro")
    if [[ -n "$HA_MOUNT_DIR" ]]; then
        MOUNTS+=(-v "${HA_MOUNT_DIR}:/src/ha-backups:ro")
    fi
}
HA_MOUNT_DIR=""   # set by ha_backup_targets when HA backups are included
SOURCES_CHECKED_AS_ROOT=0

# root_missing_paths PATH... -> prints each PATH that doesn't exist, checked
# by root in a throwaway container (no network; the top-level folders mounted
# read-only), because mcheli can't look into /data/k3s/storage or /root.
# Mounting the parents, never the paths themselves: docker would create a
# missing bind-mount source as an empty root-owned folder.
root_missing_paths() {
    local p top tops=() mounts=()
    for p in "$@"; do
        top="/$(cut -d/ -f2 <<< "$p")"
        [[ " ${tops[*]} " == *" ${top} "* ]] || tops+=("$top")
    done
    for top in "${tops[@]}"; do mounts+=(-v "${top}:/h${top}:ro"); done
    docker run --rm --user 0:0 --network none "${mounts[@]}" --entrypoint sh "$RESTIC_IMAGE" \
        -c 'for p; do [ -e "/h$p" ] || echo "$p"; done' check "$@"
}

# --- NAS or fallback ----------------------------------------------------------
nas_present() { mountpoint -q "$NAS_MOUNT" && [[ -d "$NAS_BACKUP" ]]; }

# set_mode nas|fallback: where the sources come from (header "NAS fallback").
# Fallback maps each local folder to its path in the NAS copy.
set_mode() {
    MODE="$1"
    if [[ "$MODE" == nas ]]; then
        REQUIRED_SOURCES=("${NAS_BACKUP}:/src/nas")
        DUMPS_HOST_DIR="${NAS_BACKUP}/databases"
        PG_DUMPS_HOST_DIR="${NAS_BACKUP}/latest/k3s-pg-dumps"
        SNAP_TAG="$SNAPSHOT_TAG"
        return 0
    fi
    SNAP_TAG="$FALLBACK_TAG"
    DUMPS_HOST_DIR="${FALLBACK_DIR}/databases"
    (umask 077; mkdir -p "$DUMPS_HOST_DIR")   # filled by fallback_prepare_dumps
    PG_DUMPS_HOST_DIR="${SRV_ROOT}/data/k3s-pg-dumps"
    REQUIRED_SOURCES=(
        "${DUMPS_HOST_DIR}:/src/nas/databases"
        "${PG_DUMPS_HOST_DIR}:/src/nas/latest/k3s-pg-dumps"
        "${SRV_ROOT}/data/ai-context:/src/nas/latest/ai-context"
        "${SRV_ROOT}/storage/seafile:/src/nas/latest/seafile"
        "${PROJECT_DIR}:/src/nas/latest/config/83rr-poweredge"
        "${SRV_ROOT}/data/k3s-state-backup:/src/nas/latest/k3s-state"
    )
    [[ -d "${HOME}/letsencrypt" ]] && REQUIRED_SOURCES+=("${HOME}/letsencrypt:/src/nas/latest/config/letsencrypt")
    # Root-only file (fstab's CIFS login); the container runs as root here.
    if [[ -z "$(root_missing_paths /root/.nas-credentials)" ]]; then
        REQUIRED_SOURCES+=("/root/.nas-credentials:/src/nas/latest/config/nas-credentials")
    else
        log "fallback: /root/.nas-credentials not found, left out"
    fi
    local item ns pvc pv path
    for item in "${K3S_VOLUMES[@]}"; do
        ns="${item%%/*}"; pvc="${item#*/}"
        pv=$("${KUBECTL[@]}" -n "$ns" get pvc "$pvc" -o jsonpath='{.spec.volumeName}' 2>/dev/null) || pv=""
        path=""
        [[ -z "$pv" ]] || path=$("${KUBECTL[@]}" get pv "$pv" -o jsonpath='{.spec.hostPath.path}{.spec.local.path}' 2>/dev/null) || path=""
        if [[ -z "$path" ]]; then
            die "k3s volume ${ns}/${pvc}: PVC or its host path not found"
        fi
        REQUIRED_SOURCES+=("${path}:/src/nas/latest/k3s-volumes/${ns}_${pvc}")
    done
    local spec hosts=() missing
    for spec in "${REQUIRED_SOURCES[@]}"; do hosts+=("${spec%%:*}"); done
    missing=$(root_missing_paths "${hosts[@]}") || die "fallback: could not check the sources as root"
    [[ -z "$missing" ]] || die "fallback: source(s) not found: $(tr '\n' ' ' <<< "$missing")"
    SOURCES_CHECKED_AS_ROOT=1
}

# Fresh dumps for a fallback run in FALLBACK_DIR/databases, named like
# backup.sh's databases/ series so newest_dumps and the restore test work
# unchanged: Seafile's MariaDB and the Tallied roles are dumped now; the
# CloudNativePG apps' newest nightly dumps are hard-linked (same file system).
fallback_prepare_dumps() {
    local d="${FALLBACK_DIR}/databases" ts
    ts=$(date +%Y-%m-%d_%H-%M-%S)
    (umask 077; mkdir -p "$d")
    chmod 0700 "$FALLBACK_DIR" "$d"
    find "$d" -maxdepth 1 -type f -delete
    log "fallback: dumping Seafile's MariaDB and the Tallied roles to ${d}"
    "${KUBECTL[@]}" -n seafile exec deploy/seafile-db -- sh -c \
        'exec mariadb-dump -uroot -p"$MARIADB_ROOT_PASSWORD" --all-databases --single-transaction --quick --lock-tables=false' \
        2>/dev/null | gzip > "${d}/seafile_${ts}.sql.gz.partial" \
        || die "fallback: Seafile MariaDB dump failed"
    mv "${d}/seafile_${ts}.sql.gz.partial" "${d}/seafile_${ts}.sql.gz"
    "${KUBECTL[@]}" -n tallied exec tallied-db-1 -c postgres -- pg_dumpall -U postgres --globals-only \
        2>/dev/null | gzip > "${d}/tallied_globals_${ts}.sql.gz.partial" \
        || die "fallback: Tallied roles dump failed"
    mv "${d}/tallied_globals_${ts}.sql.gz.partial" "${d}/tallied_globals_${ts}.sql.gz"
    # series:namespace for the CloudNativePG nightly dumps.
    local pair series ns f stamp
    for pair in tallied:tallied tasks:tasks cookbook:cookbook energy_monitor:energy-monitor deptrack:deptrack; do
        series="${pair%%:*}"; ns="${pair#*:}"
        f=$(find "${PG_DUMPS_HOST_DIR}/${ns}" -maxdepth 1 -type f -name '*.sql.gz' ! -name 'roles_*' \
                -printf '%T@ %p\n' 2>/dev/null | sort -rn | head -n 1 | cut -d' ' -f2-)
        [[ -n "$f" ]] || die "fallback: no CloudNativePG dump in ${PG_DUMPS_HOST_DIR}/${ns}"
        stamp=$(basename "$f" .sql.gz); stamp="${stamp: -19}"
        ln "$f" "${d}/${series}_${stamp}.sql.gz"
    done
}

# Newest HA_BACKUPS_KEEP Home Assistant backups (+ their _meta.json), as
# container paths in HA_TARGETS. Never fails the run: a missing share or a
# stale newest backup is a ntfy warning (the rest of the off-site copy matters more).
HA_TARGETS=()
ha_backup_targets() {
    HA_TARGETS=() HA_MOUNT_DIR=""
    # The automount mounts on first access; a dead NAS must not hang the run.
    if ! timeout 90 test -d "$HA_BACKUP_DIR" 2>/dev/null; then
        WARNINGS+=("Home Assistant backups: ${HA_BACKUP_DIR} not reachable, none sent off-site")
        return 0
    fi
    local f age_h files=()
    mapfile -t files < <(timeout 90 find "$HA_BACKUP_DIR" -maxdepth 1 -type f -name '*.tar' -printf '%T@ %f\n' \
        | sort -rn | head -n "$HA_BACKUPS_KEEP" | cut -d' ' -f2-)
    if [[ ${#files[@]} -eq 0 ]]; then
        WARNINGS+=("Home Assistant backups: no .tar in ${HA_BACKUP_DIR}")
        return 0
    fi
    age_h=$(( ($(date +%s) - $(stat -c %Y "${HA_BACKUP_DIR}/${files[0]}")) / 3600 ))
    if [[ $age_h -gt $HA_BACKUP_MAX_AGE_H ]]; then
        WARNINGS+=("Home Assistant backups: the newest (${files[0]}) is ${age_h} h old")
    fi
    HA_MOUNT_DIR="$HA_BACKUP_DIR"
    for f in "${files[@]}"; do
        HA_TARGETS+=("/src/ha-backups/${f}")
        [[ -f "${HA_BACKUP_DIR}/${f%.tar}_meta.json" ]] && HA_TARGETS+=("/src/ha-backups/${f%.tar}_meta.json")
    done
    log "Home Assistant: the newest ${#files[@]} backups (newest ${age_h} h old)"
}

# --- ntfy (warnings and the fallback alert) ------------------------------------
WARNINGS=()
# ntfy_push PRIORITY TAG TITLE MESSAGE. The token goes to curl in a header
# file (never on a command line or in the log). Never fails the run.
ntfy_push() {
    local token hdr body url sent=false
    token=$(grep -E '^NTFY_PUBLISH_TOKEN=' "$ENV_DOTFILE" 2>/dev/null | tail -n 1 | cut -d= -f2-) || token=""
    token="${token%\"}"; token="${token#\"}"; token="${token%\'}"; token="${token#\'}"
    if [[ -z "$token" ]]; then
        log "NTFY_PUBLISH_TOKEN not found; push \"$3\" not sent"
        return 0
    fi
    hdr=$(umask 077; mktemp)
    printf 'Authorization: Bearer %s\n' "$token" > "$hdr"
    unset token
    body=$(python3 -c 'import json, sys; print(json.dumps({"topic": "homelab", "priority": int(sys.argv[1]), "tags": [sys.argv[2], "offsite-backup"], "title": sys.argv[3], "message": sys.argv[4]}))' \
        "$1" "$2" "$3" "$4")
    for url in "${NTFY_URLS[@]}"; do
        if curl -fsS -o /dev/null --max-time 15 -H @"$hdr" -H 'Content-Type: application/json' -d "$body" "$url" 2>/dev/null; then
            sent=true
            log "ntfy: \"$3\" sent"
            break
        fi
    done
    rm -f "$hdr"
    [[ "$sent" == true ]] || log "ntfy: could not send \"$3\""
    return 0
}

send_warnings() {
    [[ ${#WARNINGS[@]} -gt 0 ]] || return 0
    local w
    for w in "${WARNINGS[@]}"; do log "WARNING: ${w}"; done
    ntfy_push 3 warning "off-site backup: ${#WARNINGS[@]} warning(s)" "$(printf '%s\n' "${WARNINGS[@]}")"
}

check_env_file() {
    [[ -f "$ENV_FILE" ]] || die "credentials file ${ENV_FILE} not found (docs/offsite-backup.md#credentials)"
    local mode
    mode=$(stat -c '%a' "$ENV_FILE")
    [[ "$mode" == "600" || "$mode" == "400" ]] || die "${ENV_FILE} is mode ${mode}; chmod 600 it"
    local key
    for key in RESTIC_REPOSITORY RESTIC_PASSWORD AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY; do
        grep -q "^${key}=." "$ENV_FILE" || die "${ENV_FILE} has no ${key}"
    done
}

# container_name SUFFIX -> prints offsite-restic-SUFFIX-<pid>. The PID keeps it
# unique among live runs (a run calls docker one container at a time); a
# container left with that name can only belong to a dead process that had the
# same PID, so it is removed first instead of making `docker run` fail.
container_name() {
    local name="offsite-restic-${1//[^A-Za-z0-9_.-]/_}-$$"
    docker rm -f "$name" >/dev/null 2>&1 || true
    printf '%s' "$name"
}

# restic ARGS... — run restic as the invoking user (all sources are readable
# by mcheli; files it restores stay removable without sudo).
restic() {
    local name user cache
    name=$(container_name "${1:-restic}")
    # Fallback mode reads root-owned files (PVCs, Seafile): root in the
    # container, with its own cache so mcheli's cache never gets root files.
    if [[ "$RESTIC_AS_ROOT" == 1 ]]; then
        user="0:0" cache="$FALLBACK_CACHE_DIR"
    else
        user="$(id -u):$(id -g)" cache="$CACHE_DIR"
    fi
    mkdir -p "$cache"
    docker run --rm \
        --name "$name" \
        --hostname "$SNAPSHOT_HOST" \
        --user "$user" \
        --env-file "$ENV_FILE" \
        -e RESTIC_CACHE_DIR=/cache \
        -v "${cache}:/cache" \
        "${EXTRA_DOCKER_ARGS[@]}" \
        "${MOUNTS[@]}" \
        "$RESTIC_IMAGE" "${RESTIC_GLOBAL_FLAGS[@]}" "$@"
}
EXTRA_DOCKER_ARGS=()
RESTIC_GLOBAL_FLAGS=()
if [[ -n "$LIMIT_UPLOAD_KIB" ]]; then
    [[ "$LIMIT_UPLOAD_KIB" =~ ^[1-9][0-9]*$ ]] \
        || die "OFFSITE_LIMIT_UPLOAD_KIB must be a positive whole number of KiB/s, got '${LIMIT_UPLOAD_KIB}'"
    RESTIC_GLOBAL_FLAGS=(--limit-upload "$LIMIT_UPLOAD_KIB")
fi

is_sunday() { [[ $(date -u +%u) -eq 7 ]]; }

# --- waiting for the NAS copy -------------------------------------------------
# backup.sh takes no lock, so look for its process (cron runs it through
# cron-notify.sh, whose command line also names scripts/backup.sh).
# Only a shell actually running backup.sh counts (its command line starts with
# the interpreter and the script). A bare `pgrep -f scripts/backup.sh` also
# matched anything that merely mentions the script, e.g. a `while pgrep -f
# scripts/backup.sh` wait loop left in an ssh session, which matched itself and
# never ended: on 2026-12-08 that made the 05:00 run wait 2 h and give up.
BACKUP_PROC_RE='^((/usr)?/bin/)?(ba)?sh [^ ]*scripts/backup\.sh( |$)'
wait_for_nas_backup() {
    local waited=0
    while pgrep -f "$BACKUP_PROC_RE" >/dev/null; do
        if [[ $waited -eq 0 ]]; then
            log "backup.sh is still running; waiting up to $((WAIT_FOR_BACKUP_S / 60)) min"
        fi
        if [[ $waited -ge $WAIT_FOR_BACKUP_S ]]; then
            die "backup.sh still running after $((WAIT_FOR_BACKUP_S / 60)) min; not backing up a half-written NAS copy"
        fi
        sleep 60
        waited=$((waited + 60))
    done
    [[ $waited -eq 0 ]] || log "backup.sh finished after ~$((waited / 60)) min of waiting"
}

# Newest dump per service, as container paths, one per line.
newest_dumps() {
    local svc f age_h now
    now=$(date +%s)
    for svc in "${DB_SERVICES[@]}"; do
        f=$(find "${DUMPS_HOST_DIR}" -maxdepth 1 -type f -regextype posix-extended \
                -regex ".*/${svc}_[0-9]{4}-[0-9]{2}-[0-9]{2}_[0-9]{2}-[0-9]{2}-[0-9]{2}\.sql\.gz" \
                -printf '%T@ %p\n' | sort -rn | head -n 1 | cut -d' ' -f2-)
        if [[ -z "$f" ]]; then
            error "no ${svc} dump in ${DUMPS_HOST_DIR}"
            return 1
        fi
        age_h=$(( (now - $(stat -c %Y "$f")) / 3600 ))
        if [[ $age_h -gt $DUMP_MAX_AGE_H ]]; then
            # Still back it up (an old dump beats none); backup.sh's own
            # alerts cover the failed dump.
            log "WARNING: newest ${svc} dump is ${age_h} h old ($(basename "$f"))"
        fi
        echo "/src/nas/databases/$(basename "$f")"
    done
    local dir ns
    for dir in "${PG_DUMPS_HOST_DIR}"/*/; do
        [[ -d "$dir" ]] || continue
        ns=$(basename "$dir")
        [[ " ${K3S_DUMPS_COVERED[*]} " == *" ${ns} "* ]] && continue
        f=$(find "$dir" -maxdepth 1 -type f -name '*.sql.gz' ! -name 'roles_*' -printf '%T@ %p\n' \
                | sort -rn | head -n 1 | cut -d' ' -f2-)
        if [[ -z "$f" ]]; then
            log "WARNING: no nightly dump in latest/k3s-pg-dumps/${ns} yet"
            continue
        fi
        echo "/src/nas/latest/k3s-pg-dumps/${ns}/$(basename "$f")"
    done
}

backup_targets() {
    local t spec
    TARGETS=()
    if [[ "$MODE" == nas ]]; then
        for t in "${NAS_TARGETS[@]}"; do
            if [[ -e "${NAS_BACKUP}/${t}" ]]; then
                TARGETS+=("/src/nas/${t}")
            else
                die "${NAS_BACKUP}/${t} not found (has backup.sh run?)"
            fi
        done
        # The newest pre-upgrade copy (NAS-only data; DR gap 8).
        t=$(find "$NAS_BACKUP" -maxdepth 1 -type d -name 'pre-upgrade-*' -printf '%f\n' | sort | tail -n 1)
        [[ -z "$t" ]] || TARGETS+=("/src/nas/${t}")
    else
        # Every mapped folder except the two dump folders (newest_dumps picks
        # single files from those).
        for spec in "${REQUIRED_SOURCES[@]}"; do
            t="${spec#*:}"
            [[ "$t" == /src/nas/databases || "$t" == /src/nas/latest/k3s-pg-dumps ]] && continue
            TARGETS+=("$t")
        done
    fi
    TARGETS+=("${HA_TARGETS[@]}")
    local dumps
    dumps=$(newest_dumps) || die "database dumps missing"
    mapfile -t -O "${#TARGETS[@]}" TARGETS <<< "$dumps"
    local spec
    for spec in "${OPTIONAL_SOURCES[@]}"; do
        [[ -e "${spec%%:*}" ]] && TARGETS+=("${spec#*:}")
    done
    return 0
}

# shellcheck disable=SC2054  # "host,tags" is one restic argument
BACKUP_FLAGS=(
    # Daily dump file names differ, so group by host+tag (not paths) to find
    # the parent snapshot; otherwise every run would re-read everything.
    --group-by host,tags
    # CIFS inode numbers are not stable across remounts.
    --ignore-inode
    --exclude-caches
    --exclude-file /etc/restic/excludes.txt
)
# What backup.sh's rsyncs leave out of the folders a fallback reads directly
# (the NAS copy never has them): checkout build and VCS folders, Seafile's
# logs, basic-memory's live index (rebuilt from the notes on start).
FALLBACK_EXCLUDES=(
    --exclude '/src/nas/latest/config/83rr-poweredge/**/node_modules'
    --exclude '/src/nas/latest/config/83rr-poweredge/**/venv'
    --exclude '/src/nas/latest/config/83rr-poweredge/**/.git'
    --exclude '/src/nas/latest/config/83rr-poweredge/**/*.pyc'
    --exclude '/src/nas/latest/config/83rr-poweredge/**/.nuxt'
    --exclude '/src/nas/latest/config/83rr-poweredge/**/.output'
    --exclude '/src/nas/latest/config/83rr-poweredge/infrastructure/openclaw/openclaw-home/plugin-skills'
    --exclude '/src/nas/latest/seafile/**/logs'
    --exclude '/src/nas/latest/ai-context/state/basic-memory/config/memory.db*'
    --exclude '/src/nas/latest/ai-context/state/basic-memory/config/fastembed_cache'
    --exclude '/src/nas/latest/ai-context/state/basic-memory/.backup-tmp'
    --exclude '/src/nas/latest/k3s-state/.tmp.*'
)

# --- subcommands --------------------------------------------------------------
cmd_init() {
    check_env_file
    build_mounts
    if restic cat config >/dev/null 2>&1; then
        log "repository already initialised"
        return 0
    fi
    log "initialising repository"
    restic init
}

cmd_backup() {
    check_env_file
    local extra=()
    if nas_present; then
        set_mode nas
        wait_for_nas_backup
    else
        error "NAS is not mounted at ${NAS_MOUNT}: backing up from the server's own folders (tag ${FALLBACK_TAG})"
        set_mode fallback
        RESTIC_AS_ROOT=1
        fallback_prepare_dumps
        extra=("${FALLBACK_EXCLUDES[@]}")
    fi
    [[ "$MODE" == nas ]] && ha_backup_targets
    build_mounts
    backup_targets
    log "backing up ${#TARGETS[@]} paths (mode ${MODE}, tag ${SNAP_TAG})"
    restic unlock    # removes stale locks only
    restic backup --tag "$SNAP_TAG" "${BACKUP_FLAGS[@]}" "${extra[@]}" "${TARGETS[@]}"
    if [[ "$MODE" == fallback ]]; then
        local note=""
        [[ "$NAS_MOUNT" == /mnt/nas ]] || note=" (test: the NAS check was pointed at ${NAS_MOUNT} by OFFSITE_NAS_MOUNT; the NAS itself is fine)"
        ntfy_push 4 rotating_light "off-site backup ran WITHOUT the NAS" \
            "The NAS is not mounted at ${NAS_MOUNT}, so tonight's off-site copy to R2 was made straight from the server's own folders (restic tag ${FALLBACK_TAG}). The NAS copy itself is not being made: check the NAS.${note}"
    fi
    send_warnings
}

cmd_forget() {
    check_env_file
    build_mounts
    local prune=()
    [[ "${1:-}" == "--prune" ]] && prune=(--prune --max-unused unlimited)
    log "forget: keep everything within ${KEEP_WITHIN}, ${KEEP_DAILY} daily, ${KEEP_WEEKLY} weekly, ${KEEP_MONTHLY} monthly${prune:+ (and prune)}"
    # Each tag (nightly, nas-fallback) is its own group with the same policy.
    restic forget --host "$SNAPSHOT_HOST" --tag "$SNAPSHOT_TAG" --tag "$FALLBACK_TAG" --group-by host,tags \
        --keep-within "$KEEP_WITHIN" --keep-daily "$KEEP_DAILY" --keep-weekly "$KEEP_WEEKLY" --keep-monthly "$KEEP_MONTHLY" \
        "${prune[@]}"
}

cmd_check() {
    check_env_file
    build_mounts
    log "check: repository structure + ${CHECK_SUBSET} of the data"
    restic check --read-data-subset="$CHECK_SUBSET"
}

cmd_snapshots() {
    check_env_file
    build_mounts
    restic snapshots --host "$SNAPSHOT_HOST"
}

# Restore a few files from the latest snapshot and compare them with the
# sources: the newest Tasks dump and one Seafile block (both never change once
# written, so a mismatch means the backup is wrong, not that the file moved on).
# host_path CONTAINER_PATH -> the host file it was read from (longest mapped
# prefix in REQUIRED_SOURCES; /src/ha-backups from the HA folder).
host_path() {
    local p="$1" spec host ctr best_host="" best_len=0
    for spec in "${REQUIRED_SOURCES[@]}"; do
        host="${spec%%:*}"; ctr="${spec#*:}"
        if [[ "$p" == "$ctr" || "$p" == "$ctr/"* ]] && [[ ${#ctr} -gt $best_len ]]; then
            best_host="${host}${p#"$ctr"}" best_len=${#ctr}
        fi
    done
    if [[ -z "$best_host" && "$p" == /src/ha-backups/* ]]; then
        best_host="${HA_BACKUP_DIR}${p#/src/ha-backups}"
    fi
    printf '%s' "$best_host"
}

# sha256 of a source file; files only root can read (Seafile's blocks in a
# fallback) are hashed in a throwaway root container, read-only.
source_sha256() {
    if [[ -r "$1" ]]; then
        sha256sum "$1" | cut -d' ' -f1
    else
        docker run --rm --user 0:0 --network none -v "$1:/f:ro" --entrypoint sha256sum \
            "$RESTIC_IMAGE" /f | cut -d' ' -f1
    fi
}

cmd_restore_test() {
    check_env_file
    # Test the newest snapshot of the mode this run would back up in: the
    # NAS copy when it is mounted, else the fallback (tag nas-fallback).
    if nas_present; then set_mode nas; else set_mode fallback; fi
    build_mounts
    local work
    work=$(mktemp -d "${PROJECT_DIR}/logs/.offsite-restore.XXXXXX")
    # Whatever ends the run (die, a failed restic call under set -e, success),
    # the EXIT trap records the result: success only if RESTORE_TEST_OK=1.
    RESTORE_TEST_OK=0
    # shellcheck disable=SC2064  # expand $work now
    trap "rm -rf -- '${work}'; write_restore_test_metrics" EXIT

    local snap_json samples
    snap_json="${work}/ls.json"
    restic ls --json --recursive --host "$SNAPSHOT_HOST" --tag "$SNAP_TAG" latest \
        /src/nas/databases /src/nas/latest/seafile/seafile/seafile-data/storage/blocks \
        > "$snap_json"
    samples=$(python3 - "$snap_json" <<'PY'
import json, random, sys
dumps, blocks = [], []
for line in open(sys.argv[1]):
    try:
        node = json.loads(line)
    except ValueError:
        continue
    if node.get("type") != "file":
        continue
    path = node.get("path", "")
    if path.startswith("/src/nas/databases/tasks_") and path.endswith(".sql.gz"):
        dumps.append(path)
    elif "/storage/blocks/" in path:
        blocks.append(path)
if not dumps or not blocks:
    sys.exit("latest snapshot has no tasks dump or no Seafile block")
print(sorted(dumps)[-1])
print(random.choice(blocks))
PY
) || die "could not pick sample files from the latest snapshot"

    local -a files
    mapfile -t files <<< "$samples"
    local include=()
    local f
    for f in "${files[@]}"; do include+=(--include "$f"); done

    EXTRA_DOCKER_ARGS=(-v "${work}:/restore")
    restic restore --host "$SNAPSHOT_HOST" --tag "$SNAP_TAG" latest \
        --target /restore "${include[@]}"
    EXTRA_DOCKER_ARGS=()

    local failed=0 src got want
    for f in "${files[@]}"; do
        src=$(host_path "$f")
        if [[ ! -f "${work}${f}" ]]; then
            error "restore-test: ${f} was not restored"
            failed=1
            continue
        fi
        want=$(source_sha256 "$src")
        got=$(sha256sum "${work}${f}" | cut -d' ' -f1)
        if [[ "$want" == "$got" ]]; then
            log "restore-test: OK ${f#/src/nas/} ($(stat -c %s "${work}${f}") bytes)"
        else
            error "restore-test: CHECKSUM MISMATCH ${f#/src/nas/}"
            failed=1
        fi
    done
    [[ $failed -eq 0 ]] || die "restore-test failed"
    RESTORE_TEST_OK=1
    log "restore-test passed"
}

# db-4h: the newest CloudNativePG dump of each DB4H_NAMESPACES app (written
# every 4 hours) and a fresh pg_dumpall --globals-only of tallied-db, then
# forget db-4h snapshots older than KEEP_WITHIN (the Sunday prune frees their
# data). Small: under 1 MB a run.
cmd_db_4h() {
    check_env_file
    local stage="${FALLBACK_DIR}/db-4h" ts ns f age_h now targets=()
    ts=$(date +%Y-%m-%d_%H-%M-%S)
    now=$(date +%s)
    (umask 077; mkdir -p "$stage")
    chmod 0700 "$FALLBACK_DIR" "$stage"
    find "$stage" -maxdepth 1 -type f -delete
    "${KUBECTL[@]}" -n tallied exec tallied-db-1 -c postgres -- pg_dumpall -U postgres --globals-only \
        2>/dev/null | gzip > "${stage}/tallied_globals_${ts}.sql.gz.partial" \
        || die "Tallied roles dump failed"
    mv "${stage}/tallied_globals_${ts}.sql.gz.partial" "${stage}/tallied_globals_${ts}.sql.gz"
    targets+=("/src/db-4h/tallied_globals_${ts}.sql.gz")
    for ns in "${DB4H_NAMESPACES[@]}"; do
        f=$(find "${SRV_ROOT}/data/k3s-pg-dumps/${ns}" -maxdepth 1 -type f -name '*.sql.gz' ! -name 'roles_*' \
                -printf '%T@ %p\n' 2>/dev/null | sort -rn | head -n 1 | cut -d' ' -f2-)
        [[ -n "$f" ]] || die "no dump in ${SRV_ROOT}/data/k3s-pg-dumps/${ns}"
        age_h=$(( (now - $(stat -c %Y "$f")) / 3600 ))
        [[ $age_h -le $DB4H_MAX_AGE_H ]] || WARNINGS+=("db-4h: the newest ${ns} dump is ${age_h} h old ($(basename "$f"))")
        targets+=("/src/k3s-pg-dumps/${ns}/$(basename "$f")")
    done
    REQUIRED_SOURCES=("${SRV_ROOT}/data/k3s-pg-dumps:/src/k3s-pg-dumps" "${stage}:/src/db-4h")
    OPTIONAL_SOURCES=()
    build_mounts
    log "db-4h: backing up ${#targets[@]} dump files"
    restic unlock
    restic backup --tag "$DB4H_TAG" --group-by host,tags --exclude-caches "${targets[@]}"
    restic forget --host "$SNAPSHOT_HOST" --tag "$DB4H_TAG" --group-by host,tags --keep-within "$KEEP_WITHIN"
    send_warnings
    log "db-4h: done"
}

# --- textfile metrics (node-exporter) -----------------------------------------
# write_prom FILE  (content on stdin) -> atomic replace in $TEXTFILE_DIR.
# Skipped quietly when the directory is missing (e.g. a copy run elsewhere).
write_prom() {
    local dest="${TEXTFILE_DIR}/$1" tmp
    if [[ ! -d "$TEXTFILE_DIR" ]]; then
        cat >/dev/null
        return 0
    fi
    tmp=$(mktemp "${TEXTFILE_DIR}/.${1}.XXXXXX") || return 1
    cat > "$tmp"
    chmod 644 "$tmp"
    command mv -f "$tmp" "$dest"
}

# Runs from cmd_restore_test's EXIT trap, so it must never fail the exit code.
write_restore_test_metrics() {
    local ok="${RESTORE_TEST_OK:-0}"
    {
        echo "# HELP homelab_offsite_restore_test_success 1 if the last off-site restore test restored the sample files with matching checksums, else 0."
        echo "# TYPE homelab_offsite_restore_test_success gauge"
        echo "homelab_offsite_restore_test_success ${ok}"
        echo "# HELP homelab_offsite_restore_test_timestamp_seconds When the last off-site restore test finished (pass or fail)."
        echo "# TYPE homelab_offsite_restore_test_timestamp_seconds gauge"
        echo "homelab_offsite_restore_test_timestamp_seconds $(date +%s)"
    } | write_prom offsite-restore-test.prom || true
    log "restore-test metrics written (success=${ok})"
}

# Snapshot count and repository size (restic stats --mode raw-data: the
# compressed, deduplicated bytes stored in R2). Reads only the repository's
# index and snapshot files; uploads nothing.
cmd_metrics() {
    check_env_file
    local snaps_json stats_json values
    snaps_json=$(restic snapshots --json --host "$SNAPSHOT_HOST" --tag "$SNAPSHOT_TAG" --tag "$FALLBACK_TAG")
    stats_json=$(restic stats --json --mode raw-data)
    values=$(python3 -c '
import json, sys
snaps = json.loads(sys.argv[1]) or []
stats = json.loads(sys.argv[2])
print(len(snaps), int(stats["total_size"]))
' "$snaps_json" "$stats_json") || die "could not parse restic snapshots/stats output"
    local count bytes
    read -r count bytes <<< "$values"
    {
        echo "# HELP homelab_offsite_snapshots Snapshots in the off-site restic repository (host ${SNAPSHOT_HOST}, tags ${SNAPSHOT_TAG} and ${FALLBACK_TAG})."
        echo "# TYPE homelab_offsite_snapshots gauge"
        echo "homelab_offsite_snapshots ${count}"
        echo "# HELP homelab_offsite_repo_bytes Bytes stored in the off-site restic repository (raw-data: compressed, deduplicated)."
        echo "# TYPE homelab_offsite_repo_bytes gauge"
        echo "homelab_offsite_repo_bytes ${bytes}"
        echo "# HELP homelab_offsite_metrics_timestamp_seconds When the off-site repository metrics were last read."
        echo "# TYPE homelab_offsite_metrics_timestamp_seconds gauge"
        echo "homelab_offsite_metrics_timestamp_seconds $(date +%s)"
    } | write_prom offsite-backup.prom
    log "metrics: ${count} snapshots, ${bytes} bytes in the repository"
}

# Dry run into a throwaway local repository inside the container: reads the
# same sources with the same excludes and reports what the first backup would
# add. Never contacts R2 and needs no credentials file.
cmd_measure() {
    nas_present || die "measure reads the NAS copy; ${NAS_MOUNT} is not mounted"
    set_mode nas
    ha_backup_targets
    build_mounts
    backup_targets
    log "measuring ${#TARGETS[@]} paths (dry run, local throwaway repository)"
    local name
    name=$(container_name measure)
    docker run --rm \
        --name "$name" \
        --hostname "$SNAPSHOT_HOST" \
        --user "$(id -u):$(id -g)" \
        -e RESTIC_REPOSITORY=/tmp/measure-repo \
        -e RESTIC_CACHE_DIR=/tmp/measure-cache \
        "${MOUNTS[@]}" \
        --entrypoint sh "$RESTIC_IMAGE" -c \
        'restic init --insecure-no-password -q && exec restic backup --insecure-no-password --dry-run "$@"' \
        measure "${BACKUP_FLAGS[@]}" "${TARGETS[@]}"
}

emit_heartbeat() {
    local now_iso payload
    now_iso=$(date -u +"%Y-%m-%dT%H:%M:%S.000Z")
    payload="{\"@timestamp\":\"${now_iso}\",\"container_name\":\"offsite-backup-heartbeat\",\"event_type\":\"offsite_backup_completed\",\"level\":\"INFO\",\"mode\":\"${MODE:-nas}\",\"msg\":\"83rr-poweredge off-site backup completed successfully${MODE:+ (${MODE})}\"}"
    # OpenSearch in k3s (NodePort 30162) since 2026-12-07.
    if curl -sf -m 20 -X POST \
        "${OPENSEARCH_URL:-http://192.168.1.179:30162}/logs-homelab-$(date -u +%Y.%m.%d)/_doc" \
        -H 'Content-Type: application/json' \
        -d "${payload}" >/dev/null 2>&1; then
        log "heartbeat sent to OpenSearch"
    else
        log "could not send the heartbeat (OpenSearch unreachable?), non-fatal"
    fi
}

cmd_nightly() {
    log "=== off-site backup (nightly) ==="
    cmd_backup
    if is_sunday; then
        cmd_forget --prune
        cmd_check
        cmd_restore_test
    else
        cmd_forget
    fi
    # Metrics never fail the backup (a subshell, so die only ends it).
    ( cmd_metrics ) || log "WARNING: could not refresh the off-site metrics (non-fatal)"
    emit_heartbeat
    log "=== off-site backup completed ==="
}

# --- main ---------------------------------------------------------------------
main() {
    local cmd="${1:-}"
    [[ $# -gt 0 ]] && shift
    case "$cmd" in
        init)         cmd_init ;;
        backup)       cmd_backup ;;
        forget)       cmd_forget "$@" ;;
        check)        cmd_check ;;
        restore-test) cmd_restore_test ;;
        snapshots)    cmd_snapshots ;;
        measure)      cmd_measure ;;
        heartbeat)    emit_heartbeat ;;
        metrics)      cmd_metrics ;;
        nightly)      cmd_nightly ;;
        db-4h)        cmd_db_4h ;;
        *)            usage ;;
    esac
}

cmd="${1:-}"
case "$cmd" in
    init|backup|forget|check|restore-test|snapshots|measure|heartbeat|metrics|nightly|db-4h) ;;
    *) usage ;;
esac

mkdir -p "${PROJECT_DIR}/logs"
# One run at a time (cron and a by-hand run must not overlap).
exec 9>"$LOCK_FILE"
if [[ "$cmd" == "db-4h" ]]; then
    # The 05:45 run usually meets the nightly (05:00): wait for it.
    flock -w 5400 9 || die "another offsite-backup.sh run held ${LOCK_FILE} for 90 min"
else
    flock -n 9 || die "another offsite-backup.sh run holds ${LOCK_FILE}"
fi

if [[ "$cmd" == "nightly" || "$cmd" == "db-4h" ]]; then
    # Newest run only: the log is replaced each run (db-4h has its own).
    log_file="$LOG_FILE"
    [[ "$cmd" == "db-4h" ]] && log_file="${PROJECT_DIR}/logs/offsite-backup-db.log"
    main "$@" 2>&1 | tee "$log_file"
    exit "${PIPESTATUS[0]}"
fi
main "$@"
