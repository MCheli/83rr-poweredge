#!/bin/bash
# k8s-move-uptime-kuma.sh — move Uptime Kuma from Compose to k3s (task #288).
# Run on the server as mcheli from the repo checkout, in this order:
#
#   scripts/k8s-move-uptime-kuma.sh presync     # copy kuma.db into the PVC while Kuma runs
#   scripts/k8s-move-uptime-kuma.sh smoketest   # restore test: integrity_check, monitor count,
#                                               # start the pod on the copy with notifications
#                                               # OFF (no double alerts), check, back to 0
#   scripts/k8s-move-uptime-kuma.sh cutover     # stop Compose Kuma, final copy, checks, start in
#                                               # k3s; rolls back by itself on a failed check
#   scripts/k8s-move-uptime-kuma.sh rollback
#
# Before `cutover`: every LAN monitor in scripts/setup_uptime_kuma.py must
# probe something a pod can reach (NodePorts, 172.24.0.1:9180 for cAdvisor);
# the Compose energy-monitor container is the last Docker name (moves in
# phase 4). After `cutover`: merge the PR that points nginx's
# $kuma_backend at http://192.168.1.179:30164 and puts uptime-kuma under the
# legacy-k8s-moved profile, `git pull`, `docker exec nginx nginx -s reload`,
# then `docker compose ... rm -sf uptime-kuma`; add "uptime-kuma/uptime-kuma-data"
# to K3S_VOLUMES in scripts/backup.sh. Rollback: this script's
# `rollback`, and $kuma_backend back to http://uptime-kuma:3001.
#
# MCheli/homelab-k8s apps/uptime-kuma (NodePort 30164, replicas 0 until here).
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
DC="docker compose -f docker-compose.yml -f docker-compose.prod.yml"
SRC=/data/docker/volumes/83rr-poweredge_uptime_kuma_data/_data
NS=uptime-kuma
NP=http://192.168.1.179:30164
W=/tmp/k8s-move-kuma
mkdir -p "$W"
log() { echo "$(date -u +%T) $*"; }

pvc_path() {
    local pv; pv=$(kubectl -n $NS get pvc uptime-kuma-data -o jsonpath='{.spec.volumeName}')
    [ -n "$pv" ] || return 1
    kubectl get pv "$pv" -o jsonpath='{.spec.hostPath.path}{.spec.local.path}'
}

bind_pvc() {
    [ -n "$(pvc_path 2>/dev/null)" ] && return 0
    kubectl -n $NS run pvc-bind --restart=Never --image=busybox:1.37 \
        --overrides='{"spec":{"securityContext":{"runAsUser":1000,"runAsGroup":1000,"runAsNonRoot":true},"containers":[{"name":"pvc-bind","image":"busybox:1.37","command":["true"],"volumeMounts":[{"name":"d","mountPath":"/d"}],"securityContext":{"allowPrivilegeEscalation":false,"capabilities":{"drop":["ALL"]}}}],"volumes":[{"name":"d","persistentVolumeClaim":{"claimName":"uptime-kuma-data"}}]}}' >/dev/null
    kubectl -n $NS wait --for=jsonpath='{.status.phase}'=Succeeded pod/pvc-bind --timeout=120s >/dev/null
    kubectl -n $NS delete pod pvc-bind --wait=true >/dev/null
}

# Facts about a kuma.db, opened as mcheli (uid 1000, the copy's owner),
# never as root: integrity_check, monitor/notification/status-page counts.
db_facts() {
    python3 - "$1" <<'EOF'
import sqlite3, sys
c = sqlite3.connect(f"file:{sys.argv[1]}?mode=ro", uri=True)
print("integrity_check:", c.execute("PRAGMA integrity_check").fetchone()[0])
for t in ("monitor", "notification", "status_page", "tag", "monitor_notification"):
    print(f"{t}:", c.execute(f"SELECT COUNT(*) FROM {t}").fetchone()[0])
print("monitors:", sorted(r[0] for r in c.execute("SELECT name FROM monitor")))
EOF
}

snapshot_src() {  # consistent copy of the live DB (SQLite backup API) into $W/src.db
    sudo rm -f "$W/src.db"
    sudo python3 -c "import sqlite3,sys; s=sqlite3.connect('file:$SRC/kuma.db?mode=ro', uri=True); d=sqlite3.connect('$W/src.db'); s.backup(d); d.close()"
    sudo chown "$(id -u):$(id -g)" "$W/src.db"
}

rollback() {
    log "ROLLBACK: k3s Kuma to 0, Compose Kuma up"
    kubectl -n $NS scale deploy/uptime-kuma --replicas=0
    kubectl -n $NS wait --for=delete pod -l app.kubernetes.io/name=uptime-kuma --timeout=120s
    $DC --profile legacy-k8s-moved up -d uptime-kuma
}

wait_ready() {
    for _ in $(seq 1 60); do
        [ "$(curl -s -o /dev/null -w '%{http_code}' -m 3 "$NP/api/entry-page")" = 200 ] && return 0
        sleep 3
    done
    return 1
}

case "${1:-}" in
presync)
    bind_pvc
    DST=$(pvc_path); log "PVC dir: $DST"
    sudo rsync -a --delete "$SRC/" "$DST/"
    sudo chown -R 1000:1000 "$DST"
    sudo du -sh "$DST"
    ;;
smoketest)
    DST=$(pvc_path); [ -n "$DST" ] || { log "run presync first"; exit 1; }
    # A consistent copy of the live DB (the presync copy of a running SQLite
    # file can be torn), notifications switched off in it.
    snapshot_src
    db_facts "$W/src.db" | tee "$W/smoke-src.txt"
    # Detach every notification from every monitor in our own copy (the PVC
    # folder is root-only), before it goes in. Setting notification.active=0
    # is NOT enough: Kuma sends to a monitor's notifications regardless (the
    # first smoke test on 2026-12-07 pushed a "cAdvisor Up" that way).
    python3 -c "
import sqlite3
c = sqlite3.connect('$W/src.db')
c.execute('DELETE FROM monitor_notification'); c.execute('UPDATE notification SET active=0, is_default=0'); c.commit()
left = c.execute('SELECT COUNT(*) FROM monitor_notification').fetchone()[0]
print('notifications detached in the copy; monitor_notification rows left:', left)
assert left == 0" \
        || { log "could not detach notifications; not starting the pod"; exit 1; }
    sudo rm -f "$DST"/kuma.db-wal "$DST"/kuma.db-shm
    sudo install -o 1000 -g 1000 -m 0644 "$W/src.db" "$DST/kuma.db"
    kubectl -n $NS scale deploy/uptime-kuma --replicas=1
    if ! wait_ready; then log "pod not ready"; kubectl -n $NS logs deploy/uptime-kuma --tail=30; kubectl -n $NS scale deploy/uptime-kuma --replicas=0; exit 1; fi
    log "k3s Kuma answers on $NP; letting monitors run 90 s"
    sleep 90
    curl -s "$NP/api/status-page/heartbeat/homelab" | python3 -c '
import sys,json
d=json.load(sys.stdin)["heartbeatList"]
up=sum(1 for v in d.values() if v and v[-1]["status"]==1)
print(f"status page: {len(d)} monitors, {up} up in the k3s pod; not up:", [k for k,v in d.items() if not v or v[-1]["status"]!=1])'
    kubectl -n $NS scale deploy/uptime-kuma --replicas=0
    kubectl -n $NS wait --for=delete pod -l app.kubernetes.io/name=uptime-kuma --timeout=120s
    log "smoke test done; pod back at 0 (the copy is replaced at cutover)"
    ;;
cutover)
    DST=$(pvc_path); [ -n "$DST" ] || { log "run presync first"; exit 1; }
    T0=$(date -u +%s)
    $DC stop uptime-kuma
    sudo rsync -a --delete "$SRC/" "$DST/"
    sudo chown -R 1000:1000 "$DST"
    # The source side is read from a copy of the whole folder (kuma.db plus
    # any -wal left behind), owned by mcheli: the Docker volume itself is
    # never opened.
    sudo rsync -a --delete "$SRC/" "$W/src/"; sudo chown -R "$(id -u):$(id -g)" "$W/src"
    # The PVC side likewise (/data/k3s/storage is root-only, mode 700).
    sudo rsync -a --delete "$DST/" "$W/dst/"; sudo chown -R "$(id -u):$(id -g)" "$W/dst"
    db_facts "$W/src/kuma.db" > "$W/before.txt"
    db_facts "$W/dst/kuma.db" > "$W/after.txt"
    if ! diff "$W/before.txt" "$W/after.txt" || ! grep -q "integrity_check: ok" "$W/after.txt"; then
        log "DB check failed"; rollback; exit 1
    fi
    log "kuma.db: integrity ok, counts identical ($(grep '^monitor:' "$W/after.txt"))"
    kubectl -n $NS scale deploy/uptime-kuma --replicas=1
    if ! wait_ready; then log "pod not ready"; rollback; exit 1; fi
    log "k3s Kuma up after $(( $(date -u +%s) - T0 )) s; now switch nginx (see header)"
    ;;
rollback) rollback ;;
*) sed -n '2,24p' "$0"; exit 2 ;;
esac
