#!/bin/bash
# /etc/nut/pre-shutdown.sh — managed by 83rr-poweredge infrastructure/nut/install.sh
# Runs as root before the R630 halts for a power cut, from two places:
#   - upssched-cmd at 5 minutes on battery (as `sudo -n`, rule in
#     /etc/sudoers.d/nut-pre-shutdown), BEFORE `upsmon -c fsd`: FSD sends the
#     Synology NAS into safe mode at once, so /mnt/nas has to go first;
#   - upsmon's SHUTDOWNCMD, just before `/sbin/shutdown -h +0` (the low-battery
#     path goes straight to FSD without the 5-minute handler).
# Safe to run twice: a second run within STAMP_FRESH seconds of a finished one
# skips the world saves, and the unmount is a no-op once /mnt/nas is gone.
# Concurrent runs wait for each other (flock).
#
# Steps:
#   /mnt/nas   CIFS share on the NAS (fstab, soft,nofail). umount (20 s), then
#              lazy umount as the fallback; never blocks. Unmounted first, while
#              the NAS is still up. Mount state is read from /proc/mounts, which
#              never touches the (maybe dead) share.
#   asa        RCON Broadcast + SaveWorld, then wait until the .ark file is
#              rewritten (about 4 s on 2026-11-25, 3 s on 2026-12-16). The pod's
#              own preStop hook (homelab-k8s apps/asa) saves too, but only if
#              k3s gets to stop the pod before the halt; this does not rely on it.
#   minecraft  RCON say + `save-all flush` (synchronous). SIGTERM at shutdown
#              then stops it the normal way.
# Both game servers run in k3s since 2026-12-07 (namespaces asa, minecraft):
# the RCON commands go through `k3s kubectl exec`, or `docker exec` when the
# Compose container runs instead (after a rollback).
# Since 2026-12-16 both games are OFF by default (scaled to 0; the games
# portal, games.markcheli.com, scales them to 1 on demand). A game scaled to 0
# has no pod and nothing to save: it is skipped with "off (scaled to 0)".
# Nothing is stopped or scaled here: scaling to 0 would keep a game off when
# the R630 boots after the outage even if someone was playing.
#
# Hard cap: DEADLINE seconds for the whole script (both callers also wrap it
# in `timeout 120`). Every step is best effort: a missing container, docker,
# RCON or umount error is logged and skipped, and the script always exits 0
# so the shutdown goes ahead.
#
# Install (with the rest of infrastructure/nut/):
#   sudo infrastructure/nut/install.sh
set -u

DEADLINE=110
TAG=nut-pre-shutdown
NAS_MOUNT=/mnt/nas
UMOUNT_WAIT=20
LOCK=/run/lock/nut-pre-shutdown.lock
STAMP=/run/nut-pre-shutdown.done
STAMP_FRESH=600
ARK_SAVE=/home/gameserver/server-files/ShooterGame/Saved/SavedArks/TheIsland_WP/TheIsland_WP.ark
ARK_SAVE_WAIT=60
MSG="Power outage: the server is shutting down now. World saved."
START=$SECONDS

log() { logger -t "$TAG" -- "$*" 2>/dev/null || true; }

# left [CAP]: seconds left before DEADLINE, at most CAP and at least 1
# (`timeout 0` would mean no timeout at all)
left() {
    local rest=$(( DEADLINE - (SECONDS - START) ))
    (( rest < 1 )) && rest=1
    if [[ -n "${1:-}" ]] && (( rest > $1 )); then rest=$1; fi
    echo "$rest"
}

K3S_KUBECTL=(/usr/local/bin/k3s kubectl)
# Where game server NAME runs: "docker" (the Compose container, after a
# rollback), "k3s" (the Deployment NAME in namespace NAME has a Ready pod;
# both servers moved to k3s on 2026-12-07) or nothing.
where() {
    if [[ "$(timeout "$(left 10)" docker inspect -f '{{.State.Running}}' "$1" 2>/dev/null)" == true ]]; then
        echo docker
    elif [[ "$(timeout "$(left 10)" "${K3S_KUBECTL[@]}" -n "$1" get deploy "$1" -o jsonpath='{.status.readyReplicas}' 2>/dev/null)" == 1 ]]; then
        echo k3s
    fi
}
running() { [[ -n "$(where "$1")" ]]; }
# why_not_running NAME: the log reason when NAME has no Ready pod.
why_not_running() {
    local want
    want=$(timeout "$(left 10)" "${K3S_KUBECTL[@]}" -n "$1" get deploy "$1" -o jsonpath='{.spec.replicas}' 2>/dev/null) ||
        { echo "no Deployment (or k3s unreachable)"; return; }
    if [[ "$want" == 0 ]]; then echo "off (scaled to 0)"; else echo "pod not Ready (still starting?)"; fi
}
# gexec SECONDS NAME CMD...: run CMD in the game server, wherever it runs,
# killed after SECONDS.
gexec() {
    local t=$1 name=$2; shift 2
    case "$(where "$name")" in
        docker) timeout "$t" docker exec "$name" "$@" ;;
        k3s)    timeout "$t" "${K3S_KUBECTL[@]}" -n "$name" exec "deploy/$name" -- "$@" ;;
        *)      return 1 ;;
    esac
}

nas_mounted() {
    awk -v m="$NAS_MOUNT" '$2 == m { found = 1 } END { exit !found }' /proc/mounts
}

unmount_nas() {
    if ! nas_mounted; then log "${NAS_MOUNT}: not mounted, skipped"; return; fi
    if timeout "$(left "$UMOUNT_WAIT")" umount "$NAS_MOUNT" 2>/dev/null; then
        log "${NAS_MOUNT}: unmounted"
        return
    fi
    if nas_mounted && timeout "$(left 5)" umount -l "$NAS_MOUNT" 2>/dev/null; then
        log "${NAS_MOUNT}: busy or unreachable, lazily unmounted"
    elif nas_mounted; then
        log "${NAS_MOUNT}: unmount failed, left mounted"
    else
        log "${NAS_MOUNT}: unmounted"
    fi
}

save_ark() {
    local before after t
    if ! running asa; then log "asa: $(why_not_running asa), skipped"; return; fi
    before=$(gexec "$(left 10)" asa stat -c %Y "$ARK_SAVE" 2>/dev/null || echo 0)
    gexec "$(left 10)" asa asa-ctrl rcon --exec "Broadcast $MSG" >/dev/null 2>&1 || true
    if ! gexec "$(left 30)" asa asa-ctrl rcon --exec SaveWorld >/dev/null 2>&1; then
        log "asa: SaveWorld failed or timed out"
        return
    fi
    t=$SECONDS
    while (( SECONDS - t < ARK_SAVE_WAIT )) && (( SECONDS - START < DEADLINE )); do
        after=$(gexec "$(left 5)" asa stat -c %Y "$ARK_SAVE" 2>/dev/null || echo 0)
        if [[ "$after" != 0 && "$after" != "$before" ]]; then
            log "asa: world saved ($(( SECONDS - t )) s after SaveWorld)"
            return
        fi
        sleep 2
    done
    log "asa: SaveWorld sent but the save file did not change within ${ARK_SAVE_WAIT} s"
}

save_minecraft() {
    if ! running minecraft; then log "minecraft: $(why_not_running minecraft), skipped"; return; fi
    gexec "$(left 10)" minecraft rcon-cli say "$MSG" >/dev/null 2>&1 || true
    if gexec "$(left 45)" minecraft rcon-cli save-all flush >/dev/null 2>&1; then
        log "minecraft: world saved (save-all flush)"
    else
        log "minecraft: save-all flush failed or timed out"
    fi
}

# Wait for a run already in progress (if any), but never past the deadline.
if { exec 9>"$LOCK"; } 2>/dev/null; then
    flock -w "$(left)" 9 2>/dev/null || log "lock wait timed out, going ahead"
fi

log "UPS shutdown: unmounting ${NAS_MOUNT} and saving game worlds before halting (cap ${DEADLINE} s)"
unmount_nas
if [[ -e "$STAMP" ]] &&
   (( $(date +%s) - $(stat -c %Y "$STAMP" 2>/dev/null || echo 0) < STAMP_FRESH )); then
    log "worlds already saved by an earlier run, skipped"
elif command -v docker >/dev/null 2>&1 || [[ -x "${K3S_KUBECTL[0]}" ]]; then
    save_ark
    save_minecraft
    touch "$STAMP" 2>/dev/null || true
else
    log "neither docker nor k3s found, nothing to save"
fi
log "done in $(( SECONDS - START )) s, handing over to shutdown"
exit 0
