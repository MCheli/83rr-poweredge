#!/bin/bash
# k8s-nodeport-guard — keep Docker containers away from k3s services that
# have no auth of their own. Installed as /usr/local/sbin/k8s-nodeport-guard
# by infrastructure/nodeport-guard/install.sh; run at boot and every minute by
# k8s-nodeport-guard.timer. Idempotent. README.md in the same folder.
#
# Why here: traffic from a Docker container to a NodePort is masqueraded to
# the cni0 address (10.42.0.1) before it reaches the pod, so a NetworkPolicy
# can't tell nginx from any other container. In mangle PREROUTING the packet
# still carries the container's own address, before kube-proxy's DNAT.
#
# The chain K8S-NODEPORT-GUARD (mangle table) drops NEW connections from the
# Docker networks (172.16.0.0/12) except nginx's own addresses to
#   - the guarded NodePorts (GUARDED_PORTS) on any host address, and
#   - pod and service addresses directly (10.42.0.0/16, 10.43.0.0/16): Docker
#     containers reach k3s only through NodePorts (docs/ports.md in
#     MCheli/homelab-k8s).
# The host itself (cron jobs), pods and the LAN are not matched here; the
# LAN is refused by the app's NetworkPolicy.
#
# nginx's addresses change when its container is recreated; the timer picks
# up the new ones within a minute.
#
# Usage: k8s-nodeport-guard [--dry-run | --remove | --status]
#   --dry-run  install the chain with counting rules only (no DROP)
#   --remove   delete the chain and its jump (back to no filtering)
set -euo pipefail

CHAIN=K8S-NODEPORT-GUARD
# basic-memory (notes MCP, no auth): only nginx (memory.ops) among Docker.
# OpenClaw's control UI (30200, phase 7): under Compose only nginx shared a
# network with it (nginx-openclaw, proxy-only); keep it that way.
# energy-monitor (30122, no login of its own; task #355): only nginx
# (energy.ops) among Docker.
GUARDED_PORTS="30122 30140 30200"
DOCKER_NETS=172.16.0.0/12
POD_CIDR=10.42.0.0/16
SVC_CIDR=10.43.0.0/16

IPT="iptables -w 10 -t mangle"

mode="${1:-apply}"
case "$mode" in
    apply|--dry-run|--remove|--status) ;;
    *) echo "usage: $0 [--dry-run|--remove|--status]" >&2; exit 2 ;;
esac

if [[ "$mode" == --status ]]; then
    $IPT -S PREROUTING | grep -- "-j ${CHAIN}" || echo "no jump from PREROUTING"
    $IPT -L "$CHAIN" -v -n 2>/dev/null || echo "chain ${CHAIN} not present"
    exit 0
fi

[[ $EUID -eq 0 ]] || { echo "run as root" >&2; exit 1; }

if [[ "$mode" == --remove ]]; then
    while $IPT -C PREROUTING -j "$CHAIN" 2>/dev/null; do
        $IPT -D PREROUTING -j "$CHAIN"
    done
    $IPT -F "$CHAIN" 2>/dev/null || true
    $IPT -X "$CHAIN" 2>/dev/null || true
    echo "removed ${CHAIN}"
    exit 0
fi

action=DROP
[[ "$mode" == --dry-run ]] && action=RETURN

nginx_ips=$(docker inspect nginx -f '{{range .NetworkSettings.Networks}}{{.IPAddress}} {{end}}' 2>/dev/null || true)

rules=$(mktemp)
trap 'rm -f "$rules"' EXIT
{
    echo "*mangle"
    # Declaring the chain flushes it (iptables-restore --noflush), so the
    # whole rule set is replaced in one commit.
    echo ":${CHAIN} - [0:0]"
    echo "-A ${CHAIN} -m conntrack ! --ctstate NEW -j RETURN"
    echo "-A ${CHAIN} ! -s ${DOCKER_NETS} -j RETURN"
    for ip in $nginx_ips; do
        [[ "$ip" =~ ^[0-9.]+$ ]] && echo "-A ${CHAIN} -s ${ip}/32 -j RETURN"
    done
    echo "-A ${CHAIN} -p tcp -m addrtype --dst-type LOCAL -m multiport --dports ${GUARDED_PORTS// /,} -j ${action}"
    echo "-A ${CHAIN} -d ${POD_CIDR} -j ${action}"
    echo "-A ${CHAIN} -d ${SVC_CIDR} -j ${action}"
    echo "COMMIT"
} > "$rules"

iptables-restore -w 10 --noflush < "$rules"
$IPT -C PREROUTING -j "$CHAIN" 2>/dev/null || $IPT -I PREROUTING 1 -j "$CHAIN"
