# shellcheck shell=bash
# backup-mirror.sh: one rsync mirror with a single retry, for backup.sh's
# k3s volume, Docker volume and AI Context mirrors. Sourced by backup.sh.
#
#   mirror_rsync <label> <command...>
#       Runs <command...> (an rsync, through backup.sh's safe_rsync: memory cap
#       and idle I/O class). Exit 0 and 24 (source files vanished mid-copy,
#       normal on live data) are success. Anything else is retried once after
#       BACKUP_RETRY_DELAY seconds. Before the retry the NAS mount is checked:
#       if it is gone, one `sudo mount /mnt/nas` (allowed by the backup sudoers
#       rule) is tried, and without the mount there is no retry, so nothing is
#       ever written into the empty mount point on the local disk.
#       Returns 0 on success, 1 otherwise; the last rsync exit code is left in
#       MIRROR_RC for the caller's failure message.
#
# Why (2026-12-15): the NAS's SMB link dropped for about a minute at 02:26 UTC
# ("Host is down (112)", rsync exit 11) while ARK's .pak file was copying. The
# k3s volume mirrors had no retry, so the whole night's backup failed while
# every later step worked. The CIFS mount is soft and reconnects by itself;
# the delay gives it that time.
#
# Needs from backup.sh: safe_rsync, log, error.

BACKUP_RETRY_DELAY="${BACKUP_RETRY_DELAY:-30}"
NAS_MOUNT="${NAS_MOUNT:-/mnt/nas}"
# shellcheck disable=SC2034  # read by the caller (backup.sh)
MIRROR_RC=0

# 0 when the NAS is mounted (after one mount attempt if it wasn't).
nas_ensure_mounted() {
    mountpoint -q "${NAS_MOUNT}" && return 0
    error "NAS not mounted at ${NAS_MOUNT}; trying to mount it again"
    sudo mount "${NAS_MOUNT}" 2>&1 || true
    # mount can exit 0 when mount.cifs failed: trust the mount table.
    mountpoint -q "${NAS_MOUNT}"
}

mirror_rsync() {
    local label="$1"
    shift
    local rc=0
    safe_rsync "$@" 2>&1 || rc=$?
    if [[ $rc -ne 0 && $rc -ne 24 ]]; then
        log "  Retrying ${label} in ${BACKUP_RETRY_DELAY}s (rsync exit ${rc})..."
        sleep "${BACKUP_RETRY_DELAY}"
        if nas_ensure_mounted; then
            rc=0
            safe_rsync "$@" 2>&1 || rc=$?
        else
            error "NAS still not mounted: no retry for ${label}"
        fi
    fi
    # shellcheck disable=SC2034  # read by the caller (backup.sh)
    MIRROR_RC=$rc
    [[ $rc -eq 0 || $rc -eq 24 ]]
}
