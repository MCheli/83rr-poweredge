#!/bin/bash
# Roll homelab-mcp (mcp.markcheli.com, the claude.ai connector) back from k3s
# to its Compose container in one command. Since 2026-12-07 it runs in k3s
# (MCheli/homelab-k8s apps/homelab-mcp, NodePort 30142).
#
#   scripts/k8s-rollback-homelab-mcp.sh        # on the server, from anywhere
#   make k8s-rollback a=homelab-mcp            # same thing
#
# 1. scales the k3s Deployment to 0 and waits for the pod to go (one writer of
#    the OAuth store at a time; its Argo CD Application ignores replicas),
# 2. copies the pod's OAuth store (PVC homelab-mcp-data) back into the Compose
#    volume, after saving the volume's own copy under /data/k8s-move/: refresh
#    tokens rotate, so the store as of the cutover would sign claude.ai out,
# 3. starts the Compose container (profile legacy-k8s-moved) and waits for its
#    healthcheck,
# 4. points nginx back at http://homelab-mcp:8000 (nginx -t, reload) and checks
#    the public OAuth metadata.
# Afterwards production.conf differs from git: commit the revert as a PR (or
# `git checkout` the file when rolling forward again).
set -euo pipefail

REPO="$(cd "$(dirname "$0")/.." && pwd)"
cd "$REPO"
KUBECTL=(kubectl --kubeconfig "${HOME}/.kube/config")
DC=(docker compose -f docker-compose.yml -f docker-compose.prod.yml)
VOL=/data/docker/volumes/83rr-poweredge_homelab_mcp_data/_data
CONF=infrastructure/nginx/conf.d/production.conf
log() { echo "$(date -u +%H:%M:%S) $*"; }

log "scaling the k3s Deployment to 0"
"${KUBECTL[@]}" -n homelab-mcp scale deploy/homelab-mcp --replicas=0
"${KUBECTL[@]}" -n homelab-mcp wait --for=delete pod -l app.kubernetes.io/name=homelab-mcp --timeout=120s

pv=$("${KUBECTL[@]}" -n homelab-mcp get pvc homelab-mcp-data -o jsonpath='{.spec.volumeName}' 2>/dev/null || true)
path=""
[[ -z "$pv" ]] || path=$("${KUBECTL[@]}" get pv "$pv" -o jsonpath='{.spec.hostPath.path}{.spec.local.path}')
if [[ -n "$path" ]] && sudo test -d "$path/oauth-proxy"; then
    save="/data/k8s-move/homelab-mcp-data.before-rollback-$(date -u +%Y%m%dT%H%M%S)"
    sudo mkdir -p "$save"
    sudo rsync -aL --delete "$VOL/" "$save/"
    sudo rsync -aL --delete "$path/" "$VOL/"
    log "OAuth store copied back from the PVC (volume's previous copy: $save)"
else
    log "no PVC store found: starting with the volume as it is"
fi

log "starting the Compose container"
"${DC[@]}" --profile legacy-k8s-moved up -d --no-deps homelab-mcp
for _ in $(seq 1 60); do
    [[ "$(docker inspect -f '{{.State.Health.Status}}' homelab-mcp 2>/dev/null)" == healthy ]] && break
    sleep 2
done
log "container health: $(docker inspect -f '{{.State.Health.Status}}' homelab-mcp)"

sed -i 's#set $homelab_mcp_backend http://192.168.1.179:30142;#set $homelab_mcp_backend http://homelab-mcp:8000;#' "$CONF"
docker exec nginx nginx -t
docker exec nginx nginx -s reload
log "nginx back on http://homelab-mcp:8000"

code=$(curl -s -o /dev/null -m 10 -w '%{http_code}' https://mcp.markcheli.com/.well-known/oauth-authorization-server)
log "public OAuth metadata: HTTP $code"
log "done. ${CONF} now differs from git: commit the revert as a PR."
[[ "$code" == 200 ]]
