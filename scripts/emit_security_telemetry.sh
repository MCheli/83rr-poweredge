#!/bin/bash
# =============================================================================
# Security telemetry emitter  (cron: every 10 min, as mcheli)
# =============================================================================
# Ships two signals into logs-homelab-* so OpenSearch monitors can alert:
#
#   1. event_type=security_unexpected_port
#        A TCP port is LISTENing that is not in the known-good allowlist.
#        Catches a new/rogue service or a misconfigured container publish.
#
#   2. event_type=security_external_db_conn
#        An ESTABLISHED connection to a sensitive backend port (OpenSearch
#        9200/9300, Postgres 5432, Grafana 3000) from a peer that is NOT
#        loopback and NOT the docker bridge range (172.16.0.0/12). On a
#        correctly firewalled host these backends are only reached via the
#        docker network / nginx, so any such row is worth a look.
#        Exception: 5432 is public on purpose (Tallied tld_* roles). Its rows
#        are still emitted, but security-external-db-conn no longer pages on
#        them (pg-tld-login and the fail2ban monitors cover Postgres).
#
# Read-only (ss); no sudo needed for socket/port enumeration. Emits via the
# same in-container OpenSearch endpoint used by backup.sh. All failures are non-fatal (best-effort telemetry).
#
# Cron:
#   */10 * * * * /home/mcheli/83rr-poweredge/scripts/emit_security_telemetry.sh >> /home/mcheli/83rr-poweredge/logs/security_telemetry.log 2>&1
# =============================================================================
set -uo pipefail

# Known-good LISTEN ports. Everything here is an intentionally-running
# service (see CLAUDE.md / docker-compose). A port NOT in this set fires
# the unexpected-port alert. Update deliberately when adding a service.
# 3493: NUT upsd (host service, infrastructure/nut), on loopback + the LAN IP
# for the Synology NAS's UPS client; ufw admits only the NAS (2026-11-25).
# 9113, 9180: the NGINX exporter and cAdvisor, published on the Docker
# gateway 172.24.0.1 only, for Prometheus in k3s (2026-12-07).
# k3s (since 2026-12-07, MCheli/homelab-k8s docs/runbook.md): 6443 API server
# and 10250 kubelet (all interfaces, client-certificate auth), 6444 supervisor,
# 10010 containerd streams, 10248/10249/10256/10257/10258/10259 health and
# metrics of kubelet, kube-proxy and the controllers (loopback, except 10256).
# NodePorts hold no socket and never show up here.
ALLOWED_PORTS=" 22 53 80 139 443 445 1900 3000 3493 5353 5432 6443 6444 7777 9113 9180 9200 9300 9600 9650 10000 10010 10248 10249 10250 10256 10257 10258 10259 11520 25565 32400 32410 32412 32413 32414 32469 32919 137 138 "

SENSITIVE_PORTS="9200 9300 5432 3000"

ts() { date -u +"%Y-%m-%dT%H:%M:%S.000Z"; }
INDEX="logs-homelab-$(date +%Y.%m.%d)"

emit() {
  # $1 = JSON object (single line)
  # OpenSearch in k3s (NodePort 30162) since 2026-12-07.
  curl -s -m 20 -X POST \
    "${OPENSEARCH_URL:-http://192.168.1.179:30162}/${INDEX}/_doc" \
    -H 'Content-Type: application/json' -d "$1" >/dev/null 2>&1 || true
}

# Plex runs in k3s with hostNetwork since 2026-12-07, so its helper sockets
# (Media Server 32401, Tuner Service 32600, Script Host on a random port; all
# loopback) show up on the host. They are known good when the socket is bound
# to loopback, its process is named Plex* and that process lives in a k3s pod
# (kubepods cgroup). Plex runs as uid 1000 (mcheli), so `ss -p` sees it
# without sudo.
# The same holds for 5000: the local image registry (MCheli/homelab-k8s
# apps/registry, hostNetwork, bound to 127.0.0.1 only, process `registry`,
# uid 1000) that scripts/k8s-image.sh pushes to (2026-12-07), and for 5001, its
# debug server (loopback since 2026-12-09; 5001 was in ALLOWED_PORTS for the
# Compose flask-api dev port until then). Neither port is in ALLOWED_PORTS, so
# a socket on any other address still alerts.
k3s_loopback() {  # port process-name-regex; every socket must match
  local lines line pid
  lines=$(ss -tlnpH "( sport = :$1 )" 2>/dev/null)
  [ -n "$lines" ] || return 1
  while read -r line; do
    case "$line" in
      *" 127.0.0.1:$1 "*|*" [::1]:$1 "*) ;;
      *) return 1 ;;
    esac
    [[ "$line" =~ users:\(\(\"($2)\",pid=([0-9]+), ]] || return 1
    pid=${BASH_REMATCH[2]}
    grep -q kubepods "/proc/${pid}/cgroup" 2>/dev/null || return 1
  done <<< "$lines"
}

# ---- 1. Unexpected listening TCP ports --------------------------------------
ss -tlnH 2>/dev/null | awk '{print $4}' | sed -E 's/.*:([0-9]+)$/\1/' | sort -un | while read -r port; do
  [ -z "$port" ] && continue
  k3s_loopback "$port" 'Plex[^"]*' && continue
  case "$port" in 5000|5001) k3s_loopback "$port" registry && continue ;; esac
  case "$ALLOWED_PORTS" in
    *" $port "*) : ;;  # known good
    *)
      emit "{\"@timestamp\":\"$(ts)\",\"container_name\":\"security-telemetry\",\"event_type\":\"security_unexpected_port\",\"level\":\"WARNING\",\"metric_name\":\"unexpected_listen_port\",\"port\":${port},\"msg\":\"Unexpected LISTEN port ${port} (not in allowlist)\"}"
      ;;
  esac
done

# ---- 2. Non-local connections to sensitive backend ports --------------------
for sp in $SENSITIVE_PORTS; do
  ss -tnH state established "( sport = :$sp )" 2>/dev/null | awk '{print $4" "$3}' | while read -r local peer; do
    peer_ip="${peer%:*}"
    case "$peer_ip" in
      127.0.0.1|::1|"") continue ;;                 # loopback
      172.1[6-9].*|172.2[0-9].*|172.3[01].*) continue ;;  # docker bridge 172.16/12
    esac
    emit "{\"@timestamp\":\"$(ts)\",\"container_name\":\"security-telemetry\",\"event_type\":\"security_external_db_conn\",\"level\":\"ERROR\",\"metric_name\":\"sensitive_port_peer\",\"port\":${sp},\"peer\":\"${peer_ip}\",\"msg\":\"Established connection to sensitive port ${sp} from non-local peer ${peer_ip}\"}"
  done
done
