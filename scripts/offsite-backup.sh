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
#   offsite-backup.sh forget [--prune]   # apply retention (7 daily, 4 weekly, 6 monthly)
#   offsite-backup.sh check          # verify the repository + read 5% of the data
#   offsite-backup.sh restore-test   # restore sample files, compare checksums
#   offsite-backup.sh nightly        # cron: backup, forget (prune + check +
#                                    # restore-test on Sundays), metrics, heartbeat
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
#     ai-context-db,config,seafile,docker-volumes}, every k3s PVC mirror
#     (latest/k3s-volumes), the newest dump of each database in databases/
#     and the newest CloudNativePG dump of every other namespace
#     (latest/k3s-pg-dumps: the demos)
#   - /storage/share, and ~/.secrets, ~/.config/deptrack, ~/.ssh, ~/.kube
# NOT: Plex media (/storage/media), live database data dirs, the ARK install.
#
# Cron (infrastructure/cron/crontab), 05:00 UTC after backup.sh (02:00):
#   0 5 * * * .../scripts/cron-notify.sh offsite-backup .../scripts/offsite-backup.sh nightly >/dev/null 2>&1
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

NAS_MOUNT="/mnt/nas"
NAS_BACKUP="${NAS_MOUNT}/83rr-backup"
# Database dump series in databases/ (backup.sh): the newest of each is backed up.
DB_SERVICES=(seafile tallied tallied_globals tasks cookbook energy_monitor deptrack)
DUMP_MAX_AGE_H=30

# Host path -> container path. Missing optional sources are skipped (a mount
# of a missing path would make docker create it as root).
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
)
# CloudNativePG nightly dumps (backup.sh mirrors /data/k3s-pg-dumps to
# latest/k3s-pg-dumps/<namespace>/): the newest dump of each namespace (and
# Tallied's newest roles dump) is added, except where backup.sh already writes
# that database into databases/ (DB_SERVICES above), so every database is
# off-site exactly once: the demos, and anything moved later.
K3S_DUMPS_COVERED=(tasks cookbook energy-monitor deptrack tallied seafile)

KEEP_DAILY=7
KEEP_WEEKLY=4
KEEP_MONTHLY=6
CHECK_SUBSET="5%"
WAIT_FOR_BACKUP_S=7200      # wait up to 2 h for a running backup.sh
# Optional upload cap in KiB/s (restic --limit-upload), e.g. for a big first
# upload while the home uplink is in use. Empty = no limit.
LIMIT_UPLOAD_KIB="${OFFSITE_LIMIT_UPLOAD_KIB:-}"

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
        [[ -d "$host" ]] || die "source ${host} not found"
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
    local name
    name=$(container_name "${1:-restic}")
    mkdir -p "$CACHE_DIR"
    docker run --rm \
        --name "$name" \
        --hostname "$SNAPSHOT_HOST" \
        --user "$(id -u):$(id -g)" \
        --env-file "$ENV_FILE" \
        -e RESTIC_CACHE_DIR=/cache \
        -v "${CACHE_DIR}:/cache" \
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
        f=$(find "${NAS_BACKUP}/databases" -maxdepth 1 -type f -regextype posix-extended \
                -regex ".*/${svc}_[0-9]{4}-[0-9]{2}-[0-9]{2}_[0-9]{2}-[0-9]{2}-[0-9]{2}\.sql\.gz" \
                -printf '%T@ %p\n' | sort -rn | head -n 1 | cut -d' ' -f2-)
        if [[ -z "$f" ]]; then
            error "no ${svc} dump in ${NAS_BACKUP}/databases"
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
    for dir in "${NAS_BACKUP}/latest/k3s-pg-dumps"/*/; do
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
    local t
    TARGETS=()
    for t in "${NAS_TARGETS[@]}"; do
        if [[ -e "${NAS_BACKUP}/${t}" ]]; then
            TARGETS+=("/src/nas/${t}")
        else
            die "${NAS_BACKUP}/${t} not found (has backup.sh run?)"
        fi
    done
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
    --tag "$SNAPSHOT_TAG"
    # Daily dump file names differ, so group by host+tag (not paths) to find
    # the parent snapshot; otherwise every run would re-read everything.
    --group-by host,tags
    # CIFS inode numbers are not stable across remounts.
    --ignore-inode
    --exclude-caches
    --exclude-file /etc/restic/excludes.txt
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
    mountpoint -q "$NAS_MOUNT" || die "NAS is not mounted at ${NAS_MOUNT}"
    wait_for_nas_backup
    build_mounts
    backup_targets
    log "backing up ${#TARGETS[@]} paths"
    restic unlock    # removes stale locks only
    restic backup "${BACKUP_FLAGS[@]}" "${TARGETS[@]}"
}

cmd_forget() {
    check_env_file
    build_mounts
    local prune=()
    [[ "${1:-}" == "--prune" ]] && prune=(--prune)
    log "forget: keep ${KEEP_DAILY} daily, ${KEEP_WEEKLY} weekly, ${KEEP_MONTHLY} monthly${prune:+ (and prune)}"
    restic forget --host "$SNAPSHOT_HOST" --tag "$SNAPSHOT_TAG" --group-by host,tags \
        --keep-daily "$KEEP_DAILY" --keep-weekly "$KEEP_WEEKLY" --keep-monthly "$KEEP_MONTHLY" \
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
cmd_restore_test() {
    check_env_file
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
    restic ls --json --recursive --host "$SNAPSHOT_HOST" --tag "$SNAPSHOT_TAG" latest \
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
    restic restore --host "$SNAPSHOT_HOST" --tag "$SNAPSHOT_TAG" latest \
        --target /restore "${include[@]}"
    EXTRA_DOCKER_ARGS=()

    local failed=0 src got want
    for f in "${files[@]}"; do
        src="${NAS_BACKUP}${f#/src/nas}"
        if [[ ! -f "${work}${f}" ]]; then
            error "restore-test: ${f} was not restored"
            failed=1
            continue
        fi
        want=$(sha256sum "$src" | cut -d' ' -f1)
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
    snaps_json=$(restic snapshots --json --host "$SNAPSHOT_HOST" --tag "$SNAPSHOT_TAG")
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
        echo "# HELP homelab_offsite_snapshots Snapshots in the off-site restic repository (host ${SNAPSHOT_HOST}, tag ${SNAPSHOT_TAG})."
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
    payload="{\"@timestamp\":\"${now_iso}\",\"container_name\":\"offsite-backup-heartbeat\",\"event_type\":\"offsite_backup_completed\",\"level\":\"INFO\",\"msg\":\"83rr-poweredge off-site backup completed successfully\"}"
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
        *)            usage ;;
    esac
}

cmd="${1:-}"
case "$cmd" in
    init|backup|forget|check|restore-test|snapshots|measure|heartbeat|metrics|nightly) ;;
    *) usage ;;
esac

mkdir -p "${PROJECT_DIR}/logs"
# One run at a time (cron and a by-hand run must not overlap).
exec 9>"$LOCK_FILE"
flock -n 9 || die "another offsite-backup.sh run holds ${LOCK_FILE}"

if [[ "$cmd" == "nightly" ]]; then
    # Newest run only: the log is replaced each night.
    main "$@" 2>&1 | tee "$LOG_FILE"
    exit "${PIPESTATUS[0]}"
fi
main "$@"
