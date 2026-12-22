#!/bin/bash
# Let's Encrypt Certificate Renewal Script
# Renews every certbot lineage (*.ops.markcheli.com, status.markcheli.com,
# nas.ops.markcheli.com), reloads NGINX (the k3s edge through its TLS Secrets,
# the Docker nginx if it runs) and loads the NAS's certificate into DSM
# (scripts/nas-dsm-cert-deploy.py, last; agent task #551).
#
# Failure handling: a failing step exits non-zero (cron-notify.sh pushes it)
# and posts ONE renew_failed doc (OpenSearch monitor letsencrypt-renew-failed)
# whose msg names the step. Two steps don't stop the rest: `certbot renew`
# (a lineage that fails to renew, e.g. the NAS's, must not keep the others
# from being loaded) and the NAS deploy (runs last, so a NAS problem never
# stops the edge's certificates). Either one failing still makes the run exit 1
# at the end, with no renew_completed heartbeat.

set -e

STEP="start"
FAIL_MSG=""

# Emit a failure doc on any non-zero exit so OpenSearch alerting fires. EXIT
# only: an ERR trap as well would post twice (once on the failing command,
# again on the exit set -e causes).
emit_failure_doc() {
    local exit_code=$?
    [ "$exit_code" -eq 0 ] && return
    local now_iso msg
    now_iso=$(date -u +"%Y-%m-%dT%H:%M:%S.000Z")
    msg="LE cert renewal failed (exit ${exit_code}): ${FAIL_MSG:-step ${STEP} failed}"
    # JSON-safe: no quotes, backslashes or control characters, bounded length.
    # shellcheck disable=SC1003  # '"\\' is a quote and a backslash, not an escape
    msg=$(printf '%s' "$msg" | tr -d '"\\' | tr '\n\r\t' '   ' | cut -c1-500)
    echo "$msg" >&2
    curl -s -m 20 -X POST \
        "${OPENSEARCH_URL:-http://192.168.1.179:30162}/logs-homelab-$(date +%Y.%m.%d)/_doc" \
        -H 'Content-Type: application/json' \
        -d "{\"@timestamp\":\"${now_iso}\",\"container_name\":\"letsencrypt-renew\",\"event_type\":\"renew_failed\",\"level\":\"ERROR\",\"msg\":\"${msg}\"}" \
        >/dev/null 2>&1 || true
}
trap emit_failure_doc EXIT

# Configuration - use environment variables or defaults
PROJECT_ROOT="${PROJECT_ROOT:-$(cd "$(dirname "$0")/.." && pwd)}"
LETSENCRYPT_DIR="${LETSENCRYPT_DIR:-$HOME/letsencrypt}"
CLOUDFLARE_CREDENTIALS="${CLOUDFLARE_CREDENTIALS:-$HOME/.secrets/cloudflare.ini}"
DOMAIN="${DOMAIN:-ops.markcheli.com}"
NAS_NAME="nas.ops.markcheli.com"

# Activate virtual environment
cd "$PROJECT_ROOT"
if [ -d "venv" ]; then
    # shellcheck source=/dev/null
    source venv/bin/activate
fi

# Renew every lineage (certbot only renews within 30 days of expiry). certbot
# tries every lineage even if one fails, then exits 1: carry on so the ones
# that renewed are still loaded, and fail at the end.
STEP="certbot renew"
certbot_rc=0
certbot renew \
    --dns-cloudflare \
    --dns-cloudflare-credentials "$CLOUDFLARE_CREDENTIALS" \
    --config-dir "$LETSENCRYPT_DIR/config" \
    --work-dir "$LETSENCRYPT_DIR/work" \
    --logs-dir "$LETSENCRYPT_DIR/logs" \
    --quiet || certbot_rc=$?
if [ "$certbot_rc" -ne 0 ]; then
    echo "certbot renew exited ${certbot_rc}; loading the certificates anyway (details: $LETSENCRYPT_DIR/logs/letsencrypt.log)" >&2
fi

STEP="copy the certificates"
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
STEP="refresh the edge's TLS Secrets"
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
STEP="reload the Docker nginx"
if [ "$(docker inspect -f '{{.State.Running}}' nginx 2>/dev/null)" = true ]; then
    docker exec nginx nginx -t
    docker exec nginx nginx -s reload
fi

# The NAS's DSM certificate, last. The program compares what the NAS serves on
# 443/5001 with the lineage and only logs in to DSM when they differ; it prints
# one line per step and ends a failure with "nas-cert: FAILED (exit N): ...".
nas_rc=0
nas_last=""
if [ -f "$LETSENCRYPT_DIR/config/live/$NAS_NAME/cert.pem" ]; then
    STEP="NAS certificate deploy"
    nas_out=$(python3 "$PROJECT_ROOT/scripts/nas-dsm-cert-deploy.py" \
        --lineage "$LETSENCRYPT_DIR/config/live/$NAS_NAME" 2>&1) || nas_rc=$?
    printf '%s\n' "$nas_out"
    nas_last=$(printf '%s\n' "$nas_out" | tail -n 1)
fi

STEP="finish"
if [ "$certbot_rc" -ne 0 ] || [ "$nas_rc" -ne 0 ]; then
    FAIL_MSG=""
    if [ "$certbot_rc" -ne 0 ]; then
        FAIL_MSG="certbot renew exited ${certbot_rc} (a lineage failed to renew; see ~/letsencrypt/logs/letsencrypt.log)"
    fi
    if [ "$nas_rc" -ne 0 ]; then
        FAIL_MSG="${FAIL_MSG:+${FAIL_MSG}; }NAS certificate deploy (nas-dsm-cert-deploy.py) exited ${nas_rc}: ${nas_last}"
    fi
    exit 1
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
