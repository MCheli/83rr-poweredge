#!/bin/bash
# k8s-edge-parity.sh — prove the k3s edge nginx answers like the Docker nginx
# (phase 8 of the k3s move). Sends the same requests to two doors of the same
# host and compares, request by request: the status, the headers nginx and
# the apps set (Location, HSTS, X-Frame-Options, CSP, ...) and the sha256 of
# the body.
#
#   scripts/k8s-edge-parity.sh [IP A_HTTPS A_HTTP B_HTTPS B_HTTP]
#
# Defaults: 192.168.1.179, A = 443/80 (the Docker nginx, or whatever holds
# 80/443), B = 30241/30240 (the edge's staging NodePorts, externalTrafficPolicy
# Local). Run it from a LAN machine (the Mac mini): both doors then see the same
# LAN client address, so the *.ops allow lists and memory.ops's Mac-mini-only
# rule answer alike. Hostnames come from infrastructure/nginx/conf.d/production.conf
# (every server_name), plus a fixed list of special paths below.
#
# Exit 0 when status and headers match everywhere. Bodies are compared too;
# pages that render per request (a CSRF token, a timestamp) differ by nature,
# so body differences are listed and counted separately (SAME_BODY_ONLY lists
# requests whose body must match, the static and nginx-generated answers).
#
# From the server itself both doors work, but the edge's NodePort sees the
# host as 10.42.0.1 (masqueraded) while the Docker nginx sees 192.168.1.179,
# so there every *.ops vhost differs (403 vs 200) by construction; compare
# those from a LAN machine.
set -uo pipefail
cd "${REPO:-$(dirname "$0")/..}" || exit 1
shasum() { if command -v sha256sum >/dev/null; then sha256sum; else command shasum -a 256; fi; }
IP=${1:-192.168.1.179}; A_S=${2:-443}; A_P=${3:-80}; B_S=${4:-30241}; B_P=${5:-30240}
CONF=infrastructure/nginx/conf.d/production.conf
W=$(mktemp -d); trap 'rm -rf "$W"' EXIT

HEADERS='^(location|strict-transport-security|x-frame-options|x-content-type-options|x-xss-protection|referrer-policy|content-security-policy|content-type|www-authenticate|permissions-policy|cache-control|access-control-allow-origin):'

hosts=$(awk '/server_name/{f=1} f{print} /;/{f=0}' "$CONF" | tr -s ' ;\t' '\n' | grep -E '^[a-z0-9.-]+\.[a-z]+$' | sort -u)

# scheme host path [method extra-curl-args...]: one line per request
reqs() {
    local h
    for h in $hosts; do
        echo "https $h /"
        echo "http $h /"
        echo "https $h /health"
    done
    cat <<'EOF'
http www.markcheli.com /health
http www.markcheli.com /nginx_status
https www.markcheli.com /favicon.ico
https www.markcheli.com /api/health
https www.markcheli.com /api/
https www.markcheli.com /brotli POST br
https flask.markcheli.com /health
https markcheli.com /some/path?q=1
https videos.markcheli.com /identity
https videos.markcheli.com /player/proxy/poll
https videos.markcheli.com /library/sections
https money.markcheli.com /api/v1/health
https money-demo.markcheli.com /api/v1/health
https tasks.markcheli.com /.well-known/oauth-authorization-server
https tasks.markcheli.com /mcp
https tasks-demo.markcheli.com /api/health
https cookbook.markcheli.com /api/health
https knowledge.markcheli.com /ambient
https knowledge.markcheli.com /api/health
https mcp.markcheli.com /mcp
https mcp.markcheli.com /.well-known/oauth-authorization-server
https files.markcheli.com /notification/ping
https files.markcheli.com /seafhttp/
https status.markcheli.com /status/homelab
https ntfy.markcheli.com /v1/health
https memory.ops.markcheli.com /mcp
https dashboard.ops.markcheli.com /api/health
https logs.ops.markcheli.com /api/status
https prometheus.ops.markcheli.com /-/healthy
https report.ops.markcheli.com /health
https deptrack.ops.markcheli.com /api/version
https energy.ops.markcheli.com /health
https openclaw.ops.markcheli.com /healthz
https unknown.example.com /
EOF
}

# Requests whose body must be identical (static files, nginx's own answers).
SAME_BODY_ONLY='^(https www.markcheli.com /favicon.ico|https markcheli.com |https unknown.example.com |http [a-z.-]+ /(health)?$|https mcp.markcheli.com /$|https videos.markcheli.com /player|https www.markcheli.com /brotli)'

fetch() {  # door scheme host path method enc -> "status|headers-hash|body-hash" + files
    local door=$1 scheme=$2 host=$3 path=$4 method=${5:-GET} enc=${6:-}
    local port tag; tag=$(printf '%s %s %s %s' "$door" "$scheme" "$host" "$path" | shasum | cut -c1-12)
    if [ "$scheme" = https ]; then port=$([ "$door" = A ] && echo "$A_S" || echo "$B_S")
    else port=$([ "$door" = A ] && echo "$A_P" || echo "$B_P"); fi
    local args=(-s -k -m 15 -o "$W/$tag.body" -D "$W/$tag.hdr" -X "$method"
        --resolve "$host:$port:$IP" -H 'User-Agent: k8s-edge-parity')
    [ -n "$enc" ] && args+=(-H "Content-Encoding: $enc" --data-binary 'x')
    local status; status=$(curl "${args[@]}" -w '%{http_code}' "$scheme://$host:$port$path" 2>/dev/null)
    # :port in Location differs by door; normalise it away
    tr -d '\r' < "$W/$tag.hdr" | grep -iE "$HEADERS" |
        awk '{i = index($0, ":"); print tolower(substr($0, 1, i - 1)) substr($0, i)}' |
        sed -E "s#(https?://[^/:]+):($A_S|$A_P|$B_S|$B_P)#\1#" | sort > "$W/$tag.h"
    echo "$status|$(shasum < "$W/$tag.h" | cut -c1-12)|$(shasum < "$W/$tag.body" | cut -c1-12)|$tag"
}

total=0; bad=0; bodydiff=0; bodybad=0
while read -r scheme host path method enc; do
    [ -z "$scheme" ] && continue
    method=${method:-GET}; [ "$method" = POST ] || enc=""
    total=$((total+1))
    a=$(fetch A "$scheme" "$host" "$path" "$method" "$enc")
    b=$(fetch B "$scheme" "$host" "$path" "$method" "$enc")
    IFS='|' read -r as ah ab at <<< "$a"; IFS='|' read -r bs bh bb bt <<< "$b"
    label="$scheme $host $path"
    if [ "$as" != "$bs" ] || [ "$ah" != "$bh" ]; then
        bad=$((bad+1))
        echo "DIFF  $label: status $as vs $bs"
        diff "$W/$at.h" "$W/$bt.h" | sed 's/^/        /' | head -10
    elif [ "$ab" != "$bb" ]; then
        if echo "$label" | grep -qE "$SAME_BODY_ONLY"; then
            bodybad=$((bodybad+1)); echo "BODY  $label: $as, body differs (must match)"
        else
            bodydiff=$((bodydiff+1)); echo "body  $label: $as, body differs (per-request page)"
        fi
    else
        echo "same  $label: $as"
    fi
done < <(reqs)
echo "---"
echo "$total requests: $((total-bad)) same status+headers, $bad different; bodies: $bodybad must-match differ, $bodydiff per-request pages differ"
[ "$bad" = 0 ] && [ "$bodybad" = 0 ]
