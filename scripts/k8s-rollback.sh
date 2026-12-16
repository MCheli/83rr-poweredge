#!/bin/bash
# k8s-rollback.sh — roll one app back from k3s to its old Docker Compose
# service (the k3s move, December 2026). Runs on the server as mcheli:
#
#   scripts/k8s-rollback.sh edge      # FIRST for any app nginx serves: docker start nginx
#   scripts/k8s-rollback.sh <app>     # pod(s) to 0 where needed, Compose service up, nginx back
#   make k8s-rollback a=<app>         # same thing
#
# RETIRED 2026-12-16: the old Compose containers, images and Docker volumes
# were deleted on Mark's yes (Tasks #290/#385), so there is no rollback to
# Compose any more: this script refuses to run (a Compose service started now
# would come up on empty volumes). Roll back inside k3s instead (Argo CD
# history, a PR reverting homelab-k8s, or the backups in docs/BACKUP_RESTORE.md).
# The Compose definitions and this script are left for a later cleanup PR.
#
# What it did, while the volumes existed:
#
# Only the Docker nginx reaches Compose containers by name, so for any app with
# a vhost the edge rolls back first (`edge`: Docker's DNAT for 80/443 wins over
# the k3s edge's hostPorts the moment the container starts). The Docker nginx
# serves this repo's infrastructure/nginx/conf.d/production.conf, a copy as of
# the edge move (2026-12-07); vhost changes made since in homelab-k8s
# apps/edge/conf.d/production.conf are not in it. This script rewrites the
# app's backend line(s) in that file, runs nginx -t and reloads; the file then
# differs from git (commit the revert as a PR, or `git checkout` it when rolling
# forward again).
#
# Rolling forward again: stop the Compose service(s), scale the Deployment back
# (`kubectl -n <ns> scale deploy/<name> --replicas=1` where this scaled it to 0),
# `git checkout infrastructure/nginx/conf.d/production.conf`, and for the edge
# `docker stop nginx` (the k3s edge's hostPorts take 80/443 back).
#
set -uo pipefail
if [[ "${K8S_ROLLBACK_FORCE:-}" != "yes-the-volumes-are-gone" ]]; then
    echo "k8s-rollback.sh: retired on 2026-12-16 - the Compose containers, images and Docker volumes were deleted (Tasks #290)." >&2
    echo "Roll back inside k3s instead (Argo CD history / revert the homelab-k8s PR / docs/BACKUP_RESTORE.md)." >&2
    exit 2
fi
cd "$(dirname "$0")/.." || exit 1
DC="docker compose -f docker-compose.yml -f docker-compose.prod.yml --profile legacy-k8s-moved"
DC_AI="docker compose -f infrastructure/ai-context/docker-compose.yml --profile legacy-k8s-moved"
DC_OC="docker compose -f infrastructure/openclaw/docker-compose.yml --profile legacy-k8s-moved"
CONF=infrastructure/nginx/conf.d/production.conf
NODE=192.168.1.179
KUBECTL="kubectl --kubeconfig $HOME/.kube/config"
log() { echo "$(date -u +%T) $*"; }
die() { log "FAILED: $*"; exit 1; }

docker_nginx_up() { [ "$(docker inspect -f '{{.State.Running}}' nginx 2>/dev/null)" = true ]; }
need_docker_nginx() {
    docker_nginx_up || die "the Docker nginx is not the edge; run '$0 edge' first (only it reaches Compose containers by name)"
}

scale0() {  # ns deploy...: to 0 and wait for the pods to go (one writer at a time)
    local ns=$1 d; shift
    for d in "$@"; do
        $KUBECTL -n "$ns" scale "deploy/$d" --replicas=0 >/dev/null || die "scale $ns/$d"
        $KUBECTL -n "$ns" wait --for=delete pod -l "app.kubernetes.io/name=$d" --timeout=240s >/dev/null 2>&1 || true
        log "  k3s $ns/$d scaled to 0"
    done
}

# old new [old new ...]: exact strings in production.conf (every occurrence),
# one nginx -t + reload in the Docker nginx; reverted if the test fails.
nginx_swap() {
    local bak; bak=$(mktemp); cp "$CONF" "$bak"
    while [ $# -ge 2 ]; do
        grep -qF "$1" "$CONF" || grep -qF "$2" "$CONF" || { cp "$bak" "$CONF"; die "nginx line not found: $1"; }
        sed -i "s|$(printf '%s' "$1" | sed 's/[$.]/\\&/g')|$(printf '%s' "$2" | sed 's/[$&]/\\&/g')|g" "$CONF"
        log "  nginx: '$1' -> '$2'"
        shift 2
    done
    if ! docker exec nginx nginx -t >/dev/null 2>&1; then
        docker exec nginx nginx -t; cp "$bak" "$CONF"; rm -f "$bak"; die "nginx -t failed; production.conf reverted"
    fi
    rm -f "$bak"
    docker exec nginx nginx -s reload >/dev/null 2>&1 && log "  nginx reloaded ($CONF now differs from git)"
}
backend() {  # var port compose-url -> "old new": every use of the NodePort (the `set $var`
    # lines and any `server` line; each app has its own port) back to the Compose host
    echo "$NODE:$2; ${3#http://};"
}

# ------------------------------------------------------------------ the edge
edge() {
    docker_nginx_up && { log "the Docker nginx already runs"; return 0; }
    log "ROLLBACK edge: docker start nginx"
    docker start nginx >/dev/null || die "docker start nginx"
    # Ask the container itself: the host's own requests to 127.0.0.1 still go
    # to the edge pod while it keeps its hostPorts; outside traffic and the
    # node address follow Docker's DNAT at once.
    for _ in $(seq 1 20); do
        docker exec nginx curl -sf -m 3 -o /dev/null http://localhost/health && break; sleep 1
    done
    log "  Docker nginx is the edge (www through $NODE: $(curl -sk -o /dev/null -w '%{http_code}' -m 5 --resolve www.markcheli.com:443:$NODE https://www.markcheli.com/))"
}

# ------------------------------------------------------- apps with extra steps
tallied() {  # pods to 0, the host's 5432 back to Docker, Compose services, nginx
    need_docker_nginx
    scale0 tallied tallied-scheduler tallied
    $KUBECTL -n tallied patch svc tallied-db-public --type json -p '[{"op":"remove","path":"/spec/externalIPs"}]' >/dev/null 2>&1
    log "  5432 no longer to k3s (Service tallied-db-public externalIPs removed; Argo CD puts it back unless the app is rolled forward or its sync paused)"
    $DC up -d --no-deps tallied-db tallied tallied-scheduler || die "compose up"
    sleep 10   # the static upstream needs the container's name in Docker DNS
    nginx_swap $(backend tallied_backend 30242 http://tallied:8000)   # the backend and the static upstream
}

fluent_bit() {  # unlabel the node (the DaemonSet's pod goes), docker start fluent-bit
    log "ROLLBACK fluent-bit"
    $KUBECTL label node --all homelab.markcheli.com/fluent-bit- >/dev/null 2>&1
    $KUBECTL -n fluent-bit wait --for=delete pod -l app.kubernetes.io/name=fluent-bit --timeout=60s >/dev/null 2>&1
    $DC up -d --no-deps fluent-bit || die "compose up"
    log "  Compose Fluent Bit ships again (its tail positions are as of the cutover: some lines are sent twice)"
}

seafile() {
    need_docker_nginx
    scale0 seafile seafile-notification seafile seafile-redis seafile-db
    $DC up -d seafile-db seafile-redis seafile seafile-notification || die "compose up"
    nginx_swap $(backend seafile_upstream 30201 http://seafile:80) \
        $(backend seafile_notification_backend 30202 http://seafile-notification:8083)
}

# ------------------------------------------------------------ everything else
# app -> how its Compose side comes back. Fields: compose (main|ai|oc), the
# Compose services (their databases follow through depends_on), Deployments to
# scale to 0 first ("-" = none: stateless, or a database app whose k3s pod may
# keep running against its own CNPG copy), and nginx swaps (old new pairs).
generic() {
    local app=$1 dc svcs scale="-" swaps=()
    case "$app" in
        personal-website) dc=main; svcs=personal-website; swaps=($(backend website_backend 30100 http://personal-website:3000)) ;;
        flask-api)        dc=main; svcs=flask-api; swaps=($(backend flask_backend 30101 http://flask-api:5000)) ;;
        tasks-demo)       dc=main; svcs=tasks-demo; swaps=($(backend tasks_demo_backend 30102 http://tasks-demo:8000)) ;;
        cookbook-demo)    dc=main; svcs=cookbook-demo; swaps=($(backend cookbook_demo_backend 30103 http://cookbook-demo:8000)) ;;
        tallied-demo)     dc=main; svcs=tallied-demo; swaps=($(backend tallied_demo_backend 30104 http://tallied-demo:8000)) ;;
        ntfy)             dc=main; svcs=ntfy; swaps=($(backend ntfy_backend 30105 http://ntfy:80)) ;;
        deptrack)         dc=main; svcs="deptrack-db deptrack-apiserver deptrack-frontend"
                          swaps=($(backend deptrack_api_backend 30107 http://deptrack-apiserver:8080) $(backend deptrack_frontend_backend 30106 http://deptrack-frontend:8080)) ;;
        tasks)            dc=main; svcs=tasks; swaps=($(backend tasks_backend 30120 http://tasks:8000)) ;;
        cookbook)         dc=main; svcs=cookbook; swaps=($(backend cookbook_backend 30121 http://cookbook:8000)) ;;
        energy-monitor)   dc=main; svcs=energy-monitor; swaps=($(backend energy_monitor_backend 30122 http://energy-monitor:8000)) ;;
        knowledge)        dc=main; svcs=knowledge; scale=knowledge; swaps=($(backend knowledge_backend 30141 http://knowledge:8000)) ;;
        basic-memory)     dc=ai; svcs=basic-memory; scale=basic-memory; swaps=($(backend basic_memory_backend 30140 http://basic-memory:8000)) ;;
        prometheus)       dc=main; svcs=prometheus; scale=prometheus; swaps=($(backend prometheus_backend 30160 http://prometheus:9090)) ;;
        grafana)          dc=main; svcs=grafana; scale=grafana; swaps=($(backend grafana_backend 30161 http://grafana:3000)) ;;
        opensearch)       dc=main; svcs=opensearch; scale=opensearch; swaps=($(backend opensearch_backend 30162 http://opensearch:9200)) ;;
        opensearch-dashboards) dc=main; svcs=opensearch-dashboards; scale=opensearch-dashboards; swaps=($(backend osd_backend 30163 http://opensearch-dashboards:5601)) ;;
        uptime-kuma)      dc=main; svcs=uptime-kuma; scale=uptime-kuma; swaps=($(backend kuma_backend 30164 http://uptime-kuma:3001)) ;;
        daily-report)     dc=main; svcs=daily-report; swaps=($(backend daily_report_backend 30165 http://daily-report:8080)) ;;
        node-exporter)    dc=main; svcs=node-exporter ;;
        house-transcriber)
            [ "$($KUBECTL -n house-transcriber get deploy house-transcriber -o jsonpath='{.spec.replicas}')" = 0 ] ||
                die "scale house-transcriber to 0 in MCheli/homelab-k8s first: two instances would append every line twice"
            dc=main; svcs=house-transcriber ;;
        openclaw)         dc=oc; svcs=openclaw; scale=openclaw; swaps=($(backend openclaw_upstream 30200 http://openclaw:18789)) ;;
        minecraft)        dc=main; svcs=minecraft; scale=minecraft ;;
        asa)              dc=main; svcs=asa; scale=asa ;;
        plex)             dc=main; svcs=plex; scale=plex; swaps=($(backend plex_upstream 32400 http://plex:32400)) ;;
        *) sed -n '2,32p' "$0"; die "unknown app: $app" ;;
    esac
    [ ${#swaps[@]} -gt 0 ] && need_docker_nginx
    log "ROLLBACK $app"
    [ "$scale" = - ] || scale0 "$app" $scale
    case "$dc" in main) $DC up -d $svcs ;; ai) $DC_AI up -d $svcs ;; oc) $DC_OC up -d $svcs ;; esac || die "compose up"
    [ ${#swaps[@]} -gt 0 ] && { sleep 5; nginx_swap "${swaps[@]}"; }
    case "$app" in
        basic-memory) log "  also point knowledge and the recent-ai-changes cron line back at it (infrastructure/ai-context/README.md)" ;;
        prometheus)   log "  also the Grafana datasource, daily-report's PROM_URL and the Kuma monitor (http://prometheus:9090)" ;;
        opensearch)   log "  also infrastructure/fluent-bit/fluent-bit.conf and the host scripts (http://opensearch:9200)" ;;
        uptime-kuma)  log "  then re-run scripts/setup_uptime_kuma.py (its monitors probe the NodePorts)" ;;
    esac
    log "done"
}

case "${1:-}" in
    edge|nginx)  edge ;;
    tallied)     tallied ;;
    fluent-bit)  fluent_bit ;;
    seafile)     seafile ;;
    "")          sed -n '2,32p' "$0"; exit 2 ;;
    *)           generic "$1" ;;
esac
