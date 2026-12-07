#!/bin/bash
# Let's Encrypt Certificate Renewal Script
# Renews *.ops.markcheli.com wildcard certificate and reloads NGINX (the k3s
# edge through its TLS Secrets, the Docker nginx if it runs)

set -e

# Emit a failure doc on any error so OpenSearch alerting fires.
emit_failure_doc() {
    local exit_code=$?
    [ "$exit_code" -eq 0 ] && return
    local now_iso=$(date -u +"%Y-%m-%dT%H:%M:%S.000Z")
    curl -s -m 20 -X POST \
        "${OPENSEARCH_URL:-http://192.168.1.179:30162}/logs-homelab-$(date +%Y.%m.%d)/_doc" \
        -H 'Content-Type: application/json' \
        -d "{\"@timestamp\":\"${now_iso}\",\"container_name\":\"letsencrypt-renew\",\"event_type\":\"renew_failed\",\"level\":\"ERROR\",\"msg\":\"LE cert renewal failed (exit ${exit_code})\"}" \
        >/dev/null 2>&1 || true
}
trap emit_failure_doc EXIT ERR

# Configuration - use environment variables or defaults
PROJECT_ROOT="${PROJECT_ROOT:-$(cd "$(dirname "$0")/.." && pwd)}"
LETSENCRYPT_DIR="${LETSENCRYPT_DIR:-$HOME/letsencrypt}"
CLOUDFLARE_CREDENTIALS="${CLOUDFLARE_CREDENTIALS:-$HOME/.secrets/cloudflare.ini}"
DOMAIN="${DOMAIN:-ops.markcheli.com}"

# Activate virtual environment
cd "$PROJECT_ROOT"
if [ -d "venv" ]; then
    source venv/bin/activate
fi

# Renew certificate (certbot will only renew if within 30 days of expiration)
certbot renew \
    --dns-cloudflare \
    --dns-cloudflare-credentials "$CLOUDFLARE_CREDENTIALS" \
    --config-dir "$LETSENCRYPT_DIR/config" \
    --work-dir "$LETSENCRYPT_DIR/work" \
    --logs-dir "$LETSENCRYPT_DIR/logs" \
    --quiet

# Copy renewed certificates to NGINX directory. These files are gitignored on
# purpose (renewal rewrites them), so this never creates git drift.
cp "$LETSENCRYPT_DIR/config/live/$DOMAIN/fullchain.pem" \
   "$PROJECT_ROOT/infrastructure/nginx/certs/letsencrypt-ops-markcheli.crt"

cp "$LETSENCRYPT_DIR/config/live/$DOMAIN/privkey.pem" \
   "$PROJECT_ROOT/infrastructure/nginx/certs/letsencrypt-ops-markcheli.key"

# status.markcheli.com is a separate single-name cert (LAN clients resolve
# to origin and would otherwise see the untrusted CloudFlare Origin CA).
# Mirror the renewed copy if certbot rolled it.
if [ -f "$LETSENCRYPT_DIR/config/live/status.markcheli.com/fullchain.pem" ]; then
    cp "$LETSENCRYPT_DIR/config/live/status.markcheli.com/fullchain.pem" \
       "$PROJECT_ROOT/infrastructure/nginx/certs/letsencrypt-status.crt"
    cp "$LETSENCRYPT_DIR/config/live/status.markcheli.com/privkey.pem" \
       "$PROJECT_ROOT/infrastructure/nginx/certs/letsencrypt-status.key"
fi

# The edge nginx in k3s (MCheli/homelab-k8s apps/edge, since phase 8 of the
# k3s move) reads the certificates from kubernetes.io/tls Secrets: refresh
# them from the same files. Its reloader sidecar runs `nginx -t` and reloads
# within about a minute (a certificate that fails the test is never loaded).
KUBECTL=(/usr/local/bin/kubectl --kubeconfig "${HOME}/.kube/config")
if "${KUBECTL[@]}" get namespace edge >/dev/null 2>&1; then
    for name in letsencrypt-ops-markcheli letsencrypt-status; do
        "${KUBECTL[@]}" -n edge create secret tls "$name" \
            --cert="$PROJECT_ROOT/infrastructure/nginx/certs/$name.crt" \
            --key="$PROJECT_ROOT/infrastructure/nginx/certs/$name.key" \
            --dry-run=client -o yaml | "${KUBECTL[@]}" apply -f - >/dev/null
    done
    echo "edge (k3s): Let's Encrypt Secrets refreshed"
fi

# The Docker nginx, while it runs (before the switch, or after a rollback).
if [ "$(docker inspect -f '{{.State.Running}}' nginx 2>/dev/null)" = true ]; then
    docker exec nginx nginx -t
    docker exec nginx nginx -s reload
fi

echo "Certificate renewal completed successfully at $(date)"

# Emit success heartbeat to OpenSearch so we can alert on its absence.
NOW_ISO=$(date -u +"%Y-%m-%dT%H:%M:%S.000Z")
# OpenSearch in k3s (NodePort 30162) since 2026-12-07.
curl -s -m 20 -X POST \
    "${OPENSEARCH_URL:-http://192.168.1.179:30162}/logs-homelab-$(date +%Y.%m.%d)/_doc" \
    -H 'Content-Type: application/json' \
    -d "{\"@timestamp\":\"${NOW_ISO}\",\"container_name\":\"letsencrypt-renew\",\"event_type\":\"renew_completed\",\"level\":\"INFO\",\"msg\":\"LE cert renewal cycle completed\"}" \
    >/dev/null 2>&1 || true
