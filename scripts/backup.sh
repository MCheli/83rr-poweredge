#!/bin/bash
# =============================================================================
# 83RR PowerEdge Backup Script
# =============================================================================
# Backs up critical data to NAS: //MarksNAS/Performance/83rr-backup/
#
# Usage:
#   ./backup.sh              # Run full backup
#   ./backup.sh --dry-run    # Show what would be backed up
#   ./backup.sh --only ai-context   # Only the AI Context part (by-hand run/test:
#                                   # no snapshot, cleanup or heartbeat)
#   ./backup.sh --only k3s-state    # Only the k3s cluster state copy (likewise)
#
# Schedule via cron (daily at 2:00 AM):
#   0 2 * * * /home/mcheli/83rr-poweredge/scripts/backup.sh >> /home/mcheli/83rr-poweredge/logs/backup.log 2>&1
#
# INTENTIONALLY NOT BACKED UP:
#   - /storage/media (Plex library, ~2.3 TB) — too large for the NAS;
#     content is re-rippable / re-downloadable. If a media-loss event
#     would matter to you, set up a separate large-volume backup target.
#   - OpenSearch's data (90 days of logs) and Fluent Bit's tail positions —
#     logs and ephemeral state.
#   - Docker and containerd images — reproducible from ghcr.io / dockerhub
#     (the locally built ones from this repo).
#
# What runs where (k3s since the 2026-12 move, MCheli/homelab-k8s): app
# databases are dumped from their CloudNativePG pods (or the Compose container
# when a rollback runs it), the CNPG nightly dumps and the k3s PVCs are
# mirrored, and the Docker volumes still on disk are mirrored as the frozen
# rollback copies they are (until Mark agrees to delete them, task #290).
# =============================================================================

set -euo pipefail

# Configuration
BACKUP_ROOT="/mnt/nas/83rr-backup"
PROJECT_DIR="/home/mcheli/83rr-poweredge"
LOG_DIR="${PROJECT_DIR}/logs"
DATE=$(date +%Y-%m-%d)
TIMESTAMP=$(date +%Y-%m-%d_%H-%M-%S)
DRY_RUN=false
ONLY=""

# AI Context (main copy of the notes + RAW vault since the 2026-11-23 cut-over).
# basic-memory keeps its SQLite index in its state dir; it is copied with the
# SQLite backup API from inside the container, never as a live file. In k3s
# since 2026-12-07 (namespace basic-memory, same hostPath state dir); the
# Compose container is the rollback and is used when it runs.
AI_CONTEXT_DIR="/data/ai-context"
BM_CONTAINER="basic-memory"
BM_K3S_NS="basic-memory"
BM_STATE_HOST="${AI_CONTEXT_DIR}/state/basic-memory"   # mounted at /state in the container/pod
BM_DB_CONTAINER="/state/config/memory.db"
BM_TMP_REL=".backup-tmp"                               # under BM_STATE_HOST, excluded from the rsync

# Load database credentials from .env
if [[ -f "${PROJECT_DIR}/.env" ]]; then
    source <(grep -E '^(SEAFILE_DB_ROOT_PASSWORD|TALLIED_DB_PASSWORD|TASKS_DB_PASSWORD)=' "${PROJECT_DIR}/.env")
fi
SEAFILE_DB_PASS="${SEAFILE_DB_ROOT_PASSWORD:-}"
TALLIED_DB_PASS="${TALLIED_DB_PASSWORD:-}"
TASKS_DB_PASS="${TASKS_DB_PASSWORD:-}"

# Retention settings
DAILY_KEEP=7
WEEKLY_KEEP=4
MONTHLY_KEEP=3
# Database dumps: newest N compressed dumps kept PER SERVICE (seafile, tallied, cookbook,
# tasks, energy_monitor, ...). Count-based on purpose: a long run of failed
# backups can never prune away the last good dumps.
DB_DUMPS_KEEP_PER_SERVICE=14
# Uncompressed *.sql files only exist when a dump failed midway (gzip never
# ran). Keep them this many days for forensics, then remove.
DB_PARTIAL_KEEP_DAYS=2

# Colors for output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m' # No Color

# Parse arguments
while [[ $# -gt 0 ]]; do
    case "$1" in
        --dry-run)
            DRY_RUN=true
            echo -e "${YELLOW}=== DRY RUN MODE ===${NC}"
            ;;
        --only)
            ONLY="${2:-}"
            if [[ "$ONLY" != "ai-context" && "$ONLY" != "k3s-state" ]]; then
                echo "Usage: $0 [--dry-run] [--only ai-context|k3s-state]" >&2
                exit 2
            fi
            shift
            ;;
        *)
            echo "Usage: $0 [--dry-run] [--only ai-context|k3s-state]" >&2
            exit 2
            ;;
    esac
    shift
done

# Per-step record (steps_init, step_begin, step_end): scripts/lib/backup-steps.sh
# shellcheck source=lib/backup-steps.sh
source "$(dirname "$(readlink -f "$0")")/lib/backup-steps.sh"
# One rsync mirror with a single retry after a NAS hiccup (mirror_rsync):
# scripts/lib/backup-mirror.sh
# shellcheck source=lib/backup-mirror.sh
source "$(dirname "$(readlink -f "$0")")/lib/backup-mirror.sh"
# Without steps_init (--dry-run) the step markers record nothing.

# Logging
mkdir -p "${LOG_DIR}"
log() {
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] $1"
}

error() {
    echo -e "${RED}[ERROR]${NC} $1" >&2
}

success() {
    echo -e "${GREEN}[OK]${NC} $1"
}

# --- Failure tracking ---------------------------------------------------------
# Any recorded failure makes the whole run exit non-zero, prints a loud
# summary, and SUPPRESSES the success heartbeat. The heartbeat is the
# canonical "backup OK" signal feeding the OpenSearch absence monitor, so
# suppressing it on failure is what turns a silent partial backup into an
# alert. (Root cause of the 2026-05-17 host lockup: a partial backup that
# still reported "completed successfully".)
BACKUP_FAILURES=0
FAILED_ITEMS=""
record_failure() {
    BACKUP_FAILURES=$((BACKUP_FAILURES + 1))
    FAILED_ITEMS="${FAILED_ITEMS}"$'\n'"  - $1"
    error "$1"
}

# --- Memory-capped rsync ------------------------------------------------------
# Hard ceiling on virtual memory for any rsync we spawn. A runaway rsync
# (e.g. following a self-referential Wine/Proton `dosdevices/z: -> /`
# symlink) builds its in-memory file list until it OOM-kills the host.
# With this cap it hits ENOMEM and dies in seconds instead. 8 GiB, in KiB.
# sudo does not reset RLIMIT_AS, so the rsync child inherits this limit.
# Idle I/O class too (inherited through sudo the same way, so the sudoers
# rule still sees the bare rsync command): the PVCs and Docker volumes share
# /data (sdg) with k3s's SQLite datastore, and a full-speed ARK mirror once
# stalled it for a minute (2026-12-09 02:25 UTC: leader-election restarts).
# mq-deadline honours the class and ages idle requests after 10 s, so the
# backup is slowed under load, never starved.
RSYNC_VMEM_CAP_KB=8388608
safe_rsync() {
    ( ulimit -v "${RSYNC_VMEM_CAP_KB}"; ionice -c3 "$@" )
}
# Cap for the k3s volume mirrors (KiB/s, about half of sdg's sequential
# read), so the big ones (ARK, Plex, Prometheus) leave the disk room.
K3S_VOLUME_BWLIMIT=60000

# Check if NAS is mounted
check_nas_mount() {
    if ! mountpoint -q /mnt/nas; then
        error "NAS is not mounted at /mnt/nas"
        log "Attempting to mount NAS..."
        sudo mount /mnt/nas || {
            error "Failed to mount NAS. Backup aborted."
            exit 1
        }
        # mount can exit 0 even when mount.cifs fails (2026-10-18: "mount
        # error(113)" then a false "[OK] NAS mounted" and a confusing mkdir
        # failure). Trust the mount table, not the exit code.
        if ! mountpoint -q /mnt/nas; then
            error "NAS still not mounted after mount attempt (NAS down?). Backup aborted."
            exit 1
        fi
    fi
    success "NAS mounted"
}

# Create backup directories
setup_backup_dirs() {
    local dirs=(
        "${BACKUP_ROOT}/daily"
        "${BACKUP_ROOT}/weekly"
        "${BACKUP_ROOT}/monthly"
        "${BACKUP_ROOT}/databases"
        "${BACKUP_ROOT}/latest"
    )

    for dir in "${dirs[@]}"; do
        if [[ "$DRY_RUN" == false ]]; then
            mkdir -p "$dir"
        fi
    done
    success "Backup directories ready"
}

# Dump Seafile MariaDB database
backup_seafile_db() {
    log "Backing up Seafile database..."
    local dump_file="${BACKUP_ROOT}/databases/seafile_${TIMESTAMP}.sql"

    if [[ "$DRY_RUN" == true ]]; then
        echo "  Would dump Seafile MariaDB to ${dump_file}"
        return
    fi

    # The k3s pod (homelab-k8s apps/seafile, since the phase 7 move; root
    # password from its own env) or the Compose container when it runs (before
    # the move, or after a rollback). Neither running is a failure.
    local rc=0
    if [[ "$(docker inspect -f '{{.State.Running}}' seafile-db 2>/dev/null)" == true ]]; then
        docker exec seafile-db mysqldump -u root -p"${SEAFILE_DB_PASS}" \
            --all-databases --single-transaction --quick --lock-tables=false \
            > "${dump_file}" 2>/dev/null || rc=$?
    elif [[ "$("${KUBECTL[@]}" -n seafile get deploy seafile-db -o jsonpath='{.status.readyReplicas}' 2>/dev/null)" == 1 ]]; then
        "${KUBECTL[@]}" -n seafile exec deploy/seafile-db -- sh -c \
            'exec mariadb-dump -uroot -p"$MARIADB_ROOT_PASSWORD" --all-databases --single-transaction --quick --lock-tables=false' \
            > "${dump_file}" 2>/dev/null || rc=$?
    else
        rc=1
        error "seafile-db runs neither in Compose nor in k3s"
    fi
    if [[ $rc -ne 0 ]]; then
        error "Failed to dump Seafile database"
        return 1
    fi

    gzip -f "${dump_file}"
    success "Seafile database backed up: ${dump_file}.gz"
}

# Dump Tallied PostgreSQL database: the Compose tallied-db while it runs,
# the CloudNativePG tallied/tallied-db-1 since phase 8 (backup_app_pg below).
backup_tallied_db() { backup_app_pg Tallied tallied tallied-db tallied tallied tallied; }

# Dump the tallied-db cluster's roles (pg_dumpall --globals-only): pg_dump
# leaves them out, and Tallied needs its per-household tld_* roles and the
# tallied_app / tallied_sql_runner_* logins. Password hashes are included
# (like the rest of databases/, a secret file). Restore these before the
# tallied dump (in CNPG: skip the postgres and streaming_replica lines, the
# operator makes those). The other Postgres clusters hold only their owner role.
backup_tallied_globals() {
    log "Backing up Tallied Postgres roles..."
    local dump_file="${BACKUP_ROOT}/databases/tallied_globals_${TIMESTAMP}.sql"
    local src cmd
    if [[ "$(docker inspect -f '{{.State.Running}}' tallied-db 2>/dev/null)" == true ]]; then
        src="Compose tallied-db"
        cmd=(docker exec tallied-db pg_dumpall -U tallied --globals-only)
    elif "${KUBECTL[@]}" -n tallied get pod tallied-db-1 >/dev/null 2>&1; then
        src="k3s tallied/tallied-db-1"
        cmd=("${KUBECTL[@]}" -n tallied exec tallied-db-1 -c postgres -- pg_dumpall -U postgres --globals-only)
    else
        error "Tallied roles: neither tallied-db (Compose) nor tallied/tallied-db-1 (k3s) is running"
        return 1
    fi

    if [[ "$DRY_RUN" == true ]]; then
        echo "  Would dump Tallied roles (${src}, pg_dumpall --globals-only) to ${dump_file}"
        return
    fi

    "${cmd[@]}" > "${dump_file}" 2>/dev/null || {
        error "Failed to dump Tallied Postgres roles (${src})"
        return 1
    }

    gzip -f "${dump_file}"
    success "Tallied Postgres roles backed up from ${src}: ${dump_file}.gz"
}

# Dump an app database that may live in Compose or in k3s (CloudNativePG,
# phase 4 of the k3s move: tasks, cookbook, energy-monitor since 2026-12-08).
# Whichever copy is live is dumped: the Compose DB container when it is
# running (also after a rollback), otherwise the CNPG instance pod
# <app>-db-1 in namespace <app>, as its postgres superuser. Either way the
# file is databases/<series>_<timestamp>.sql.gz, the series that
# offsite-backup.sh and the restore drill read.
#   backup_app_pg <label> <series> <compose db container> <namespace> <db> <owner>
KUBECTL=(/usr/local/bin/kubectl --kubeconfig "${HOME}/.kube/config")
backup_app_pg() {
    local label="$1" series="$2" container="$3" ns="$4" db="$5" owner="$6"
    log "Backing up ${label} database..."
    local dump_file="${BACKUP_ROOT}/databases/${series}_${TIMESTAMP}.sql"
    local src cmd
    if [[ "$(docker inspect -f '{{.State.Running}}' "$container" 2>/dev/null)" == true ]]; then
        src="Compose ${container}"
        cmd=(docker exec "$container" pg_dump -U "$owner" "$db")
    elif "${KUBECTL[@]}" -n "$ns" get pod "${ns}-db-1" >/dev/null 2>&1; then
        src="k3s ${ns}/${ns}-db-1"
        cmd=("${KUBECTL[@]}" -n "$ns" exec "${ns}-db-1" -c postgres -- pg_dump -U postgres "$db")
    else
        error "${label} database: neither ${container} (Compose) nor ${ns}/${ns}-db-1 (k3s) is running"
        return 1
    fi

    if [[ "$DRY_RUN" == true ]]; then
        echo "  Would dump ${label} PostgreSQL (${src}) to ${dump_file}"
        return
    fi

    "${cmd[@]}" > "${dump_file}" 2>/dev/null || {
        error "Failed to dump ${label} database (${src})"
        return 1
    }

    gzip -f "${dump_file}"
    success "${label} database backed up from ${src}: ${dump_file}.gz"
}

backup_tasks_db()          { backup_app_pg Tasks tasks tasks-db tasks tasks tasks; }
# Recipes, lists, products; users' Anthropic keys are encrypted
backup_cookbook_db()       { backup_app_pg Cookbook cookbook cookbook-db cookbook cookbook cookbook; }
backup_energy_monitor_db() { backup_app_pg "Energy Monitor" energy_monitor energy-monitor-db energy-monitor panel_tool panel_tool; }

# Dump Dependency-Track PostgreSQL database (all DT state: projects,
# findings, audit decisions, alert rules, encrypted secrets). The KEK that
# decrypts those secrets is in the deptrack-data PVC (backup_k3s_volumes).
# In k3s since 2026-12-07 (CloudNativePG deptrack/deptrack-db-1).
backup_deptrack_db() { backup_app_pg Dependency-Track deptrack deptrack-db deptrack dtrack dtrack; }

# k3s databases (CloudNativePG, one cluster per app; MCheli/homelab-k8s
# docs/postgres.md): each app's CronJob writes a nightly pg_dump at 01:30 UTC to
# K3S_PG_DUMPS/<namespace>/<db>_<timestamp>.sql.gz and keeps 7. Mirrored to
# latest/k3s-pg-dumps/ (the dated snapshots keep older nights). A namespace
# whose newest dump is older than 26 h is a failure: that is how a failed dump
# job alerts (missing heartbeat).
K3S_PG_DUMPS="/data/k3s-pg-dumps"
backup_k3s_pg_dumps() {
    log "Backing up k3s Postgres dumps..."
    local dest="${BACKUP_ROOT}/latest/k3s-pg-dumps" dir ns newest age_h stale=0

    if [[ ! -d "${K3S_PG_DUMPS}" ]]; then
        log "  ${K3S_PG_DUMPS} not found, skipping"
        return 0
    fi
    if [[ "$DRY_RUN" == true ]]; then
        echo "  Would mirror ${K3S_PG_DUMPS}/ to ${dest}/"
        return 0
    fi

    for dir in "${K3S_PG_DUMPS}"/*/; do
        [[ -d "$dir" ]] || continue
        ns=$(basename "$dir")
        newest=$(find "$dir" -maxdepth 1 -type f -name '*.sql.gz' -printf '%T@\n' | sort -rn | head -n 1)
        if [[ -z "$newest" ]]; then
            # A namespace moved today has only its cutover dump until 01:30.
            if [[ -n "$(find "$dir" -maxdepth 1 -type d -name 'cutover-*' -mmin -1560)" ]]; then
                log "  ${ns}: no nightly dump yet (moved in the last 26 h)"
                continue
            fi
            record_failure "k3s Postgres dump: ${ns} has no nightly dump"
            stale=1
            continue
        fi
        age_h=$(( ( $(date +%s) - ${newest%.*} ) / 3600 ))
        if (( age_h >= 26 )); then
            record_failure "k3s Postgres dump: ${ns} newest dump is ${age_h} h old (CronJob ${ns}-db-dump)"
            stale=1
        else
            log "  ${ns}: newest dump ${age_h} h old"
        fi
    done

    mkdir -p "${dest}"
    local rc=0
    safe_rsync rsync -aL --delete "${K3S_PG_DUMPS}/" "${dest}/" 2>&1 || rc=$?
    if [[ $rc -ne 0 && $rc -ne 24 ]]; then
        record_failure "k3s Postgres dumps mirror (rsync exit ${rc})"
    elif [[ $stale -eq 0 ]]; then
        success "k3s Postgres dumps mirrored: ${dest}"
    fi
    return 0
}

# k3s app volumes (local-path PVCs under /data/k3s/storage, MCheli/homelab-k8s,
# phase 5a): files an app keeps outside a database. Mirrored like the Docker
# volumes to latest/k3s-volumes/<namespace>_<pvc>/. The host path comes from
# the PV, so a recreated PVC is followed. A listed PVC that doesn't exist is
# a failure (the app's data would silently stop being backed up).
# The list (namespace/pvc) is shared with offsite-backup.sh's NAS fallback:
# scripts/lib/k3s-volumes.sh
# shellcheck source=lib/k3s-volumes.sh
source "$(dirname "$(readlink -f "$0")")/lib/k3s-volumes.sh"
backup_k3s_volumes() {
    log "Backing up k3s volumes..."
    local dest_root="${BACKUP_ROOT}/latest/k3s-volumes" item ns pvc pv path
    for item in "${K3S_VOLUMES[@]}"; do
        ns="${item%%/*}"; pvc="${item#*/}"
        pv=$("${KUBECTL[@]}" -n "$ns" get pvc "$pvc" -o jsonpath='{.spec.volumeName}' 2>/dev/null) || pv=""
        path=""
        [[ -z "$pv" ]] || path=$("${KUBECTL[@]}" get pv "$pv" -o jsonpath='{.spec.hostPath.path}{.spec.local.path}' 2>/dev/null) || path=""
        if [[ -z "$path" ]]; then
            record_failure "k3s volume ${ns}/${pvc}: PVC or its host path not found"
            continue
        fi
        if [[ "$DRY_RUN" == true ]]; then
            echo "  Would mirror ${path}/ to ${dest_root}/${ns}_${pvc}/"
            continue
        fi
        mkdir -p "${dest_root}/${ns}_${pvc}"
        # Same leading args as backup_docker_volumes: the NOPASSWD rule in
        # /etc/sudoers.d/backup matches `/usr/bin/rsync -aL --delete *`.
        # steamapps/compatdata: ARK's Proton prefix (asa-data), never with -L
        # (its dosdevices/z: -> / recursed the whole host, incident 2026-05-17;
        # see backup_docker_volumes).
        # mirror_rsync: exit 0/24 ok, anything else retried once (NAS checked
        # first); the 2026-12-15 failure was one SMB drop during ARK's .pak.
        if mirror_rsync "k3s volume ${ns}/${pvc}" \
            sudo rsync -aL --delete --safe-links --exclude 'steamapps/compatdata' \
            --bwlimit="${K3S_VOLUME_BWLIMIT}" \
            "${path}/" "${dest_root}/${ns}_${pvc}/"; then
            log "  ${ns}/${pvc}: mirrored"
        else
            record_failure "k3s volume ${ns}/${pvc} (rsync exit ${MIRROR_RC})"
        fi
    done
    success "k3s volumes backed up: ${dest_root}"
}

# Backup Docker volumes
# k3s cluster state (DR gap 12, 2026-12-16): k3s-state-backup.service (root,
# host-apply, 01:45 UTC) writes a consistent copy of the SQLite datastore, the
# server token, the TLS folder and the Secrets no controller owns to
# K3S_STATE_DIR (root:mcheli 0750, files 0640). Mirrored to latest/k3s-state/.
# A copy older than 26 h is a failure (the timer stopped). Restore:
# docs/BACKUP_RESTORE.md. Every Secret is in these files in clear, like .env.
K3S_STATE_DIR="/data/k3s-state-backup"
backup_k3s_state() {
    log "Backing up the k3s cluster state copy..."
    local dest="${BACKUP_ROOT}/latest/k3s-state" age_h f
    for f in state.db token tls.tar secrets.json; do
        if [[ ! -r "${K3S_STATE_DIR}/${f}" ]]; then
            record_failure "k3s state: ${K3S_STATE_DIR}/${f} missing or unreadable (k3s-state-backup.service)"
            return 0
        fi
    done
    age_h=$(( ($(date +%s) - $(stat -c %Y "${K3S_STATE_DIR}/state.db")) / 3600 ))
    if [[ "$DRY_RUN" == true ]]; then
        echo "  Would mirror ${K3S_STATE_DIR}/ (${age_h} h old) to ${dest}/"
        return 0
    fi
    mkdir -p "${dest}"
    local rc=0
    rsync -a --delete --exclude '.tmp.*' "${K3S_STATE_DIR}/" "${dest}/" 2>&1 || rc=$?
    if [[ $rc -ne 0 ]]; then
        record_failure "k3s state mirror (rsync exit ${rc})"
        return 0
    fi
    if [[ $age_h -gt 26 ]]; then
        record_failure "k3s state copy is ${age_h} h old (k3s-state-backup.timer: journalctl -u k3s-state-backup)"
        return 0
    fi
    success "k3s state copied (${age_h} h old)"
}

backup_docker_volumes() {
    log "Backing up Docker volumes..."
    local volumes_dir="${BACKUP_ROOT}/latest/docker-volumes"

    # List of important volumes to backup (arguments, if given, replace it:
    # for a by-hand run of selected volumes)
    local volumes=(
        # Grafana and Prometheus run in k3s since 2026-12-07 (live data:
        # backup_k3s_volumes); these are the rollback copies as of the cutover.
        "83rr-poweredge_grafana_data"
        "83rr-poweredge_prometheus_data"
        # Minecraft, Plex and ARK run in k3s since 2026-12-07 (live data:
        # backup_k3s_volumes); these three are the rollback copies as of the cutover.
        "83rr-poweredge_minecraft_data_local"
        "83rr-poweredge_plex_config"
        "83rr-poweredge_tallied_db_data"
        "83rr-poweredge_tasks_db_data"
        "83rr-poweredge_cookbook_db_data"
        "83rr-poweredge_knowledge_data"         # Knowledge rollback copy as of its 2026-12-07 k3s cutover (live: knowledge/knowledge-data)
        "83rr-poweredge_energy_monitor_db_data"
        "83rr-poweredge_energy_monitor_data"
        "83rr-poweredge_asa_server_files"
        "83rr-poweredge_uptime_kuma_data"       # monitors, notifications, status page (SQLite)
        # ntfy and Dependency-Track run in k3s since 2026-12-07 (live data:
        # backup_k3s_volumes); these two Compose volumes are the rollback copies
        # as of the cutover.
        "83rr-poweredge_ntfy_data"              # ntfy users, access rules, tokens (user.db)
        "83rr-poweredge_deptrack_data"          # Dependency-Track KEK keyset (decrypts DB secrets) + file storage
    )
    if [[ $# -gt 0 ]]; then
        volumes=("$@")
    fi

    if [[ "$DRY_RUN" == true ]]; then
        echo "  Would backup volumes to ${volumes_dir}:"
        for vol in "${volumes[@]}"; do
            echo "    - ${vol}"
        done
        return
    fi

    mkdir -p "${volumes_dir}"

    for vol in "${volumes[@]}"; do
        local vol_path="/var/lib/docker/volumes/${vol}/_data"
        local dest="${volumes_dir}/${vol}"

        if [[ -d "${vol_path}" ]] || sudo test -d "${vol_path}" 2>/dev/null; then
            log "  Backing up volume: ${vol}"
            mkdir -p "${dest}"
            # -L derefs symlinks (CIFS can't store them). The ASA volume
            # carries a Proton/Wine prefix at steamapps/compatdata/<id>/ —
            # purely regenerable Wine state (registry, fake C: drive, fonts,
            # system DLLs). With -L its `dosdevices/z: -> /` recursed the
            # whole filesystem infinitely and OOM-killed the host (incident
            # 2026-05-17); it also holds hundreds of dangling symlinks that
            # make rsync exit 23. The real ARK data (ShooterGame/Saved/...)
            # lives OUTSIDE compatdata, so exclude the whole prefix — same
            # "regenerable cache" rationale as the other excluded asa_* vols.
            # --safe-links + the 8 GiB safe_rsync cap are belt-and-suspenders.
            # NOTE: keep `-aL --delete` as the literal leading args — the
            # NOPASSWD rule in /etc/sudoers.d/backup matches
            # `/usr/bin/rsync -aL --delete *`, so any flag inserted before
            # --delete breaks passwordless sudo for the (mcheli) cron run.
            local rsync_opts=(-aL --delete --safe-links
                --exclude 'steamapps/compatdata')
            # rsync exit 24 = source files vanished mid-copy (benign on live
            # volumes/DBs). mirror_rsync treats 0 and 24 as success and retries
            # anything else once (lib/backup-mirror.sh).
            if ! mirror_rsync "${vol}" sudo rsync "${rsync_opts[@]}" "${vol_path}/" "${dest}/"; then
                record_failure "Docker volume: ${vol} (rsync exit ${MIRROR_RC})"
                continue
            fi
        else
            log "  Volume not found, skipping: ${vol}"
        fi
    done

    success "Docker volumes backed up"
}

# Backup configuration files
backup_configs() {
    log "Backing up configuration files..."
    local config_dir="${BACKUP_ROOT}/latest/config"

    if [[ "$DRY_RUN" == true ]]; then
        echo "  Would backup configs to ${config_dir}"
        return
    fi

    mkdir -p "${config_dir}"

    # Project directory (excludes node_modules, venv, etc.)
    # Use -L to follow symlinks (CIFS doesn't support symlinks)
    # openclaw's plugin-skills/ holds absolute symlinks into the container
    # (/app/dist/..., /home/node/...). They dangle on the host, so -L fails
    # them with code 23, which also makes rsync skip --delete. The links
    # point at image/plugin files, so nothing there needs backing up.
    rsync -aL --delete \
        --exclude 'node_modules' \
        --exclude 'venv' \
        --exclude '.git' \
        --exclude '__pycache__' \
        --exclude '*.pyc' \
        --exclude '.nuxt' \
        --exclude '.output' \
        --exclude '/infrastructure/openclaw/openclaw-home/plugin-skills/' \
        "${PROJECT_DIR}/" "${config_dir}/83rr-poweredge/"

    # Let's Encrypt certificates
    if [[ -d "/home/mcheli/letsencrypt" ]]; then
        rsync -aL --delete "/home/mcheli/letsencrypt/" "${config_dir}/letsencrypt/"
    fi

    # NAS credentials — root-owned (referenced in /etc/fstab). Without these
    # you cannot remount the NAS in DR, which would block reading any of
    # this backup. NOPASSWD rsync is already granted in /etc/sudoers.d/backup.
    # Also save the contents to a password manager off-host as a true offline copy.
    if sudo rsync -aL --delete /root/.nas-credentials "${config_dir}/nas-credentials" 2>/dev/null; then
        chmod 600 "${config_dir}/nas-credentials" 2>/dev/null || true
        success "NAS credentials backed up"
    else
        log "  NAS credentials at /root/.nas-credentials not backed up (sudo rsync failed)"
    fi

    success "Configuration files backed up"
}

# Backup Seafile data
backup_seafile_data() {
    log "Backing up Seafile data..."
    local seafile_dir="${BACKUP_ROOT}/latest/seafile"

    if [[ "$DRY_RUN" == true ]]; then
        echo "  Would backup /storage/seafile to ${seafile_dir}"
        return
    fi

    if [[ -d "/storage/seafile" ]]; then
        mkdir -p "${seafile_dir}"
        # Use sudo for root-owned Seafile data, exclude logs
        sudo rsync -aL --delete \
            --exclude 'logs' \
            "/storage/seafile/" "${seafile_dir}/" 2>/dev/null || {
            error "Failed to backup Seafile data (may need sudo)"
            return 1
        }
        success "Seafile data backed up"
    else
        log "  Seafile data directory not found, skipping"
    fi
}

# Backup AI Context: /data/ai-context mirrored to latest/ai-context/ (notes and
# RAW vaults with their local git history, scripts, configs, logs, sync state),
# plus a consistent copy of basic-memory's SQLite index to
# latest/ai-context-db/memory.db.gz. The live memory.db* files and the
# downloaded embedding model are excluded from the mirror (the DB has its own
# copy; the model is re-downloaded on start). Owned by the deploy user, so no
# sudo. Records its own failures so the mirror and the DB copy are independent.
backup_ai_context() {
    log "Backing up AI Context..."
    local dest="${BACKUP_ROOT}/latest/ai-context"
    local db_dir="${BACKUP_ROOT}/latest/ai-context-db"
    local tmp_host="${BM_STATE_HOST}/${BM_TMP_REL}/memory.db"
    local tmp_container="/state/${BM_TMP_REL}/memory.db"

    if [[ "$DRY_RUN" == true ]]; then
        echo "  Would mirror ${AI_CONTEXT_DIR} to ${dest}"
        echo "  Would copy ${BM_CONTAINER}:${BM_DB_CONTAINER} (SQLite backup API) to ${db_dir}/memory.db.gz"
        return
    fi

    if [[ ! -d "${AI_CONTEXT_DIR}" ]]; then
        log "  ${AI_CONTEXT_DIR} not found, skipping"
        return 0
    fi

    mkdir -p "${dest}" "${db_dir}"

    # mirror_rsync: 0/24 ok, a single retry otherwise (the vaults are live:
    # git auto-commit, house-transcriber).
    local rsync_opts=(-aL --delete --safe-links
        --exclude '/state/basic-memory/config/memory.db'
        --exclude '/state/basic-memory/config/memory.db-wal'
        --exclude '/state/basic-memory/config/memory.db-shm'
        --exclude '/state/basic-memory/config/fastembed_cache/'
        --exclude "/state/basic-memory/${BM_TMP_REL}/")
    if ! mirror_rsync "AI Context mirror" rsync "${rsync_opts[@]}" "${AI_CONTEXT_DIR}/" "${dest}/"; then
        record_failure "AI Context mirror (rsync exit ${MIRROR_RC})"
    else
        success "AI Context mirrored: ${dest}"
    fi

    # basic-memory index: from the Compose container when it runs (rollback),
    # else from the k3s Deployment. Neither present: a failure (the index
    # would silently stop being backed up).
    local bm_exec
    if [[ "$(docker inspect -f '{{.State.Running}}' "${BM_CONTAINER}" 2>/dev/null)" == true ]]; then
        bm_exec=(docker exec -i "${BM_CONTAINER}")
    elif "${KUBECTL[@]}" -n "${BM_K3S_NS}" get deploy basic-memory -o jsonpath='{.status.readyReplicas}' 2>/dev/null | grep -qx 1; then
        bm_exec=("${KUBECTL[@]}" -n "${BM_K3S_NS}" exec -i deploy/basic-memory -c basic-memory --)
    else
        record_failure "basic-memory database copy: neither the ${BM_CONTAINER} container nor the k3s Deployment is running"
        return 0
    fi

    # sqlite3 isn't on the host; the container's Python has the SQLite
    # backup API (same result as `sqlite3 db ".backup dest"`), then a
    # quick_check on the copy.
    if ! "${bm_exec[@]}" python3 - "${BM_DB_CONTAINER}" "${tmp_container}" <<'PY'
import os, sqlite3, sys
src, dst = sys.argv[1], sys.argv[2]
os.makedirs(os.path.dirname(dst), exist_ok=True)
if os.path.exists(dst):
    os.remove(dst)
s = sqlite3.connect(src, timeout=60)
d = sqlite3.connect(dst)
s.backup(d)
s.close()
check = d.execute("PRAGMA quick_check").fetchone()[0]
tables = d.execute("SELECT count(*) FROM sqlite_master WHERE type='table'").fetchone()[0]
d.close()
if check != "ok":
    sys.exit("quick_check failed: " + check)
print(f"  memory.db copy ok ({tables} tables, {os.path.getsize(dst)} bytes)")
PY
    then
        rm -f -- "${tmp_host}"
        record_failure "basic-memory database copy (SQLite backup)"
        return 0
    fi

    # Write to .partial and rename: a failed gzip never replaces last
    # night's good copy, and the hardlinked snapshots keep the old inode.
    if gzip -c "${tmp_host}" > "${db_dir}/memory.db.gz.partial" \
        && mv -f "${db_dir}/memory.db.gz.partial" "${db_dir}/memory.db.gz"; then
        success "basic-memory database backed up: ${db_dir}/memory.db.gz"
    else
        rm -f -- "${db_dir}/memory.db.gz.partial"
        record_failure "basic-memory database copy (gzip to NAS)"
    fi
    rm -f -- "${tmp_host}"
    return 0
}

# Create dated snapshot
create_snapshot() {
    local snapshot_type="$1"
    local dest_dir="${BACKUP_ROOT}/${snapshot_type}/${DATE}"

    log "Creating ${snapshot_type} snapshot..."

    if [[ "$DRY_RUN" == true ]]; then
        echo "  Would create snapshot at ${dest_dir}"
        return
    fi

    # Use hard links to save space (like rsnapshot)
    if [[ -d "${BACKUP_ROOT}/latest" ]]; then
        mkdir -p "${dest_dir}"
        cp -al "${BACKUP_ROOT}/latest/"* "${dest_dir}/" 2>/dev/null || true
        success "${snapshot_type^} snapshot created: ${dest_dir}"
    fi
}

# Print every path the retention policy would prune, one per line.
# cleanup_old_backups uses this for both the real run and --dry-run, so the
# dry run always shows exactly what a real run would delete.
# Listing errors are logged, never fatal, and never add paths to the list.
list_prunable_backups() {
    local dbdir="${BACKUP_ROOT}/databases"
    local ts_re='[0-9]{4}-[0-9]{2}-[0-9]{2}_[0-9]{2}-[0-9]{2}-[0-9]{2}'

    # Snapshots. Note on find semantics: -mtime +N matches only entries at least
    # N+1 full days old, so on disk you will see N+1 to N+2 snapshots per tier.
    local tier keep_days
    for tier in daily weekly monthly; do
        case "$tier" in
            daily)   keep_days=${DAILY_KEEP} ;;
            weekly)  keep_days=$((WEEKLY_KEEP * 7)) ;;
            monthly) keep_days=$((MONTHLY_KEEP * 30)) ;;
        esac
        [[ -d "${BACKUP_ROOT}/${tier}" ]] || continue
        find "${BACKUP_ROOT}/${tier}" -mindepth 1 -maxdepth 1 -type d -mtime +"${keep_days}" -print \
            || error "Could not list ${tier}/ snapshots (continuing)"
    done

    [[ -d "${dbdir}" ]] || return 0

    # Database dumps: keep the newest DB_DUMPS_KEEP_PER_SERVICE per service.
    # Service name = filename minus the trailing _YYYY-MM-DD_HH-MM-SS.sql.gz.
    # The exact-name regex means a service never counts another service's
    # dumps (e.g. "tasks" vs a future "tasks_archive"), and hand-named files
    # such as seafile_before-upgrade.sql.gz are never touched.
    local svc
    while IFS= read -r svc; do
        [[ -n "$svc" ]] || continue
        find "${dbdir}" -maxdepth 1 -type f -regextype posix-extended \
                -regex ".*/${svc}_${ts_re}\.sql\.gz" -printf '%T@ %p\n' \
            | sort -rn | tail -n +$((DB_DUMPS_KEEP_PER_SERVICE + 1)) | cut -d' ' -f2- \
            || error "Could not list ${svc} dumps (continuing)"
    done < <(find "${dbdir}" -maxdepth 1 -type f -regextype posix-extended \
                -regex ".*/[A-Za-z0-9_]+_${ts_re}\.sql\.gz" -printf '%f\n' \
                | sed -E "s/_${ts_re}\.sql\.gz\$//" | sort -u)

    # Partial (uncompressed) dumps left by failed runs
    find "${dbdir}" -maxdepth 1 -type f -name '*.sql' -mtime +"$((DB_PARTIAL_KEEP_DAYS - 1))" -print \
        || error "Could not list partial *.sql dumps (continuing)"

    return 0
}

# Cleanup old backups based on retention policy
cleanup_old_backups() {
    log "Cleaning up old backups..."
    log "  Policy: snapshots older than ${DAILY_KEEP}d daily / $((WEEKLY_KEEP * 7))d weekly / $((MONTHLY_KEEP * 30))d monthly; newest ${DB_DUMPS_KEEP_PER_SERVICE} dumps per service; *.sql partials older than ${DB_PARTIAL_KEEP_DAYS}d"

    local -a prunable=()
    mapfile -t prunable < <(list_prunable_backups)

    local p rel count=0 failed=0
    for p in "${prunable[@]}"; do
        [[ -n "$p" ]] || continue
        rel="${p#"${BACKUP_ROOT}"/}"
        # Belt and braces: never rm -rf anything outside the backup root.
        if [[ "$p" != "${BACKUP_ROOT}/"* || "$rel" == "$p" || -z "$rel" ]]; then
            error "Refusing to remove path outside ${BACKUP_ROOT}: ${p}"
            failed=$((failed + 1))
            continue
        fi
        if [[ "$DRY_RUN" == true ]]; then
            echo "  Would remove ${rel}"
            count=$((count + 1))
        elif rm -rf -- "$p"; then
            log "  Removed ${rel}"
            count=$((count + 1))
        else
            error "Could not remove ${rel} (continuing)"
            failed=$((failed + 1))
        fi
    done

    if [[ "$DRY_RUN" == true ]]; then
        echo "  Would remove ${count} item(s) in total"
        return
    fi

    if [[ "$failed" -gt 0 ]]; then
        error "Cleanup removed ${count} item(s); ${failed} could not be removed"
    else
        success "Old backups cleaned up (${count} item(s) removed)"
    fi
}

# Emit a heartbeat doc to OpenSearch so we can alert on its absence.
# A monitor in OpenSearch fires if no heartbeat appears in 26h. This is
# the single canonical "did the backup run successfully?" signal.
emit_heartbeat() {
    if [[ "$DRY_RUN" == true ]]; then
        echo "  Would emit backup heartbeat to OpenSearch"
        return
    fi

    # Hit OpenSearch via its docker network endpoint
    local now_iso=$(date -u +"%Y-%m-%dT%H:%M:%S.000Z")
    local payload="{\"@timestamp\":\"${now_iso}\",\"container_name\":\"backup-heartbeat\",\"event_type\":\"backup_completed\",\"level\":\"INFO\",\"msg\":\"83rr-poweredge backup completed successfully\",\"backup_size\":\"$(du -sb "${BACKUP_ROOT}" 2>/dev/null | cut -f1 || echo 0)\"}"

    # OpenSearch in k3s (NodePort 30162) since 2026-12-07.
    if curl -sf -m 20 -X POST \
        "${OPENSEARCH_URL:-http://192.168.1.179:30162}/logs-homelab-$(date +%Y.%m.%d)/_doc" \
        -H 'Content-Type: application/json' \
        -d "${payload}" >/dev/null 2>&1; then
        success "Heartbeat emitted to OpenSearch"
    else
        log "Could not emit heartbeat (OpenSearch unreachable?) — non-fatal"
    fi
}

# Calculate backup size
report_backup_size() {
    log "Calculating backup size..."

    if [[ "$DRY_RUN" == true ]]; then
        return
    fi

    local total_size=$(du -sh "${BACKUP_ROOT}" 2>/dev/null | cut -f1)
    local latest_size=$(du -sh "${BACKUP_ROOT}/latest" 2>/dev/null | cut -f1)

    echo ""
    echo "=========================================="
    echo "Backup Summary"
    echo "=========================================="
    echo "Latest backup size: ${latest_size}"
    echo "Total backup size:  ${total_size}"
    echo "Backup location:    ${BACKUP_ROOT}"
    echo "=========================================="
}

# Main backup routine
main() {
    echo ""
    log "=========================================="
    log "Starting 83RR PowerEdge Backup"
    log "=========================================="
    echo ""

    # Per-step record readable without access to /home/mcheli (Tasks #457):
    # /data/backup-status/backup-steps.log and one OpenSearch "backup-run" doc
    # per run (scripts/lib/backup-steps.sh). Not for --dry-run.
    if [[ "$DRY_RUN" == false ]]; then
        steps_init "${ONLY:-nightly}"
    fi

    # Pre-flight checks
    step_begin "NAS mount";         check_nas_mount;   step_end
    step_begin "Backup directories"; setup_backup_dirs; step_end

    # By-hand run of the AI Context part only: no snapshot, cleanup or
    # heartbeat (the nightly run does those).
    if [[ "$ONLY" == "ai-context" ]]; then
        step_begin "AI Context"; backup_ai_context; step_end
        K3S_VOLUMES=("knowledge/knowledge-data")
        step_begin "k3s volumes"; backup_k3s_volumes; step_end
        if [[ ${BACKUP_FAILURES} -gt 0 ]]; then
            error "AI Context backup FAILED (${BACKUP_FAILURES}):${FAILED_ITEMS}"
            exit 1
        fi
        log "AI Context backup completed successfully"
        return 0
    fi

    if [[ "$ONLY" == "k3s-state" ]]; then
        step_begin "k3s cluster state"; backup_k3s_state; step_end
        if [[ ${BACKUP_FAILURES} -gt 0 ]]; then
            error "k3s state backup FAILED (${BACKUP_FAILURES}):${FAILED_ITEMS}"
            exit 1
        fi
        log "k3s state backup completed successfully"
        return 0
    fi

    # Database backups (do these first while services are running)
    step_begin "Seafile DB dump";            backup_seafile_db        || record_failure "Seafile DB dump";             step_end
    step_begin "Tallied DB dump";            backup_tallied_db        || record_failure "Tallied DB dump";             step_end
    step_begin "Tallied Postgres roles dump"; backup_tallied_globals  || record_failure "Tallied Postgres roles dump"; step_end
    step_begin "Tasks DB dump";              backup_tasks_db          || record_failure "Tasks DB dump";               step_end
    step_begin "Cookbook DB dump";           backup_cookbook_db       || record_failure "Cookbook DB dump";            step_end
    step_begin "Energy Monitor DB dump";     backup_energy_monitor_db || record_failure "Energy Monitor DB dump";      step_end
    step_begin "Dependency-Track DB dump";   backup_deptrack_db       || record_failure "Dependency-Track DB dump";    step_end

    # File backups
    step_begin "Configuration files"; backup_configs      || record_failure "Configuration files"; step_end
    step_begin "Seafile data";        backup_seafile_data || record_failure "Seafile data";        step_end
    step_begin "AI Context";          backup_ai_context;     step_end
    step_begin "k3s Postgres dumps";  backup_k3s_pg_dumps;   step_end
    step_begin "k3s volumes";         backup_k3s_volumes;    step_end
    step_begin "k3s cluster state";   backup_k3s_state;      step_end
    step_begin "Docker volumes";      backup_docker_volumes; step_end

    # Create daily snapshot
    step_begin "Daily snapshot"; create_snapshot "daily"; step_end

    # Create weekly snapshot on Sundays
    if [[ $(date +%u) -eq 7 ]]; then
        step_begin "Weekly snapshot"; create_snapshot "weekly"; step_end
    fi

    # Create monthly snapshot on 1st of month
    if [[ $(date +%d) -eq 01 ]]; then
        step_begin "Monthly snapshot"; create_snapshot "monthly"; step_end
    fi

    # Cleanup old backups
    step_begin "Cleanup"; cleanup_old_backups; step_end

    # Report
    step_begin "Size report"; report_backup_size; step_end

    # Fail loudly: if anything failed, do NOT emit the success heartbeat —
    # its absence is what trips the OpenSearch alert.
    if [[ ${BACKUP_FAILURES} -gt 0 ]]; then
        echo ""
        log "=========================================="
        error "Backup completed WITH ${BACKUP_FAILURES} FAILURE(S):${FAILED_ITEMS}"
        error "Success heartbeat SUPPRESSED — OpenSearch absence monitor will alert."
        log "=========================================="
        exit 1
    fi

    # Emit heartbeat (after everything else succeeds)
    emit_heartbeat

    echo ""
    log "=========================================="
    log "Backup completed successfully!"
    log "=========================================="
}

# Run main
main "$@"
