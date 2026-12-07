#!/bin/bash
# kuma-push-ark.sh — heartbeat for Uptime Kuma's "ARK Server" push monitor.
#
# Cron, every minute (infrastructure/cron/crontab, through cron-notify.sh).
# Since 2026-12-07 this replaces Kuma's Docker-container monitor, which needed
# /var/run/docker.sock mounted into Kuma (not acceptable once Kuma runs in k3s,
# task #288). GameDig's ASA protocol was tried first: Epic's matchmaking API
# answers 403 to GameDig 5.3.3's built-in credentials, so it can't be used.
#
# Same check as before, from the host: the `asa` container is running, plus
# its game port 7777/udp is bound. Up -> push status=up; otherwise push
# status=down with the reason, so Kuma alerts at once instead of after the
# missed-heartbeat timeout. If Kuma can't be reached the script exits 1
# (cron-notify then pushes one "cron job failed" alert to ntfy).
#
# The push goes to nginx on this host as status.markcheli.com (no Cloudflare
# hop), which proxies to Kuma wherever it runs. The token is
# KUMA_ARK_PUSH_TOKEN in the repo .env (scripts/setup_uptime_kuma.py gives the
# monitor the same token); it is never printed.
set -u

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
token=$(grep -E '^KUMA_ARK_PUSH_TOKEN=' "${REPO_DIR}/.env" 2>/dev/null | cut -d= -f2- | tr -d "\"'")
[[ -n "$token" ]] || { echo "KUMA_ARK_PUSH_TOKEN missing from .env" >&2; exit 1; }

running=$(docker inspect -f '{{.State.Running}}' asa 2>/dev/null || echo missing)
if [[ "$running" != true ]]; then
    status=down; msg="container asa: ${running}"
elif ! ss -Hulnp 2>/dev/null | grep -q ':7777 ' && ! ss -Huln | grep -q ':7777 '; then
    status=down; msg="asa running but nothing bound to 7777/udp"
else
    status=up; msg=OK
fi

code=$(curl -s -o /dev/null -w '%{http_code}' -m 15 -G \
    --resolve status.markcheli.com:443:127.0.0.1 \
    --data-urlencode "status=${status}" --data-urlencode "msg=${msg}" \
    -K - <<<"url = \"https://status.markcheli.com/api/push/${token}\"")
if [[ "$code" != 200 ]]; then
    echo "$(date -u +%FT%TZ) push failed (HTTP ${code}); state was ${status}: ${msg}" >&2
    exit 1
fi
[[ "$status" == up ]] || echo "$(date -u +%FT%TZ) pushed DOWN: ${msg}"
exit 0
