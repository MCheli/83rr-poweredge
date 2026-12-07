#!/bin/bash
# install.sh — install the k8s NodePort guard on 83rr-poweredge. Idempotent.
# See infrastructure/nodeport-guard/README.md.
#
# Usage (on the server, from the repo checkout):
#   sudo infrastructure/nodeport-guard/install.sh           # install + enable
#   sudo infrastructure/nodeport-guard/install.sh --check   # status only, changes nothing
set -euo pipefail

SRC_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
declare -A FILES=(
    [k8s-nodeport-guard.sh]=/usr/local/sbin/k8s-nodeport-guard
    [k8s-nodeport-guard.service]=/etc/systemd/system/k8s-nodeport-guard.service
    [k8s-nodeport-guard.timer]=/etc/systemd/system/k8s-nodeport-guard.timer
)

case "${1:-}" in
    "") ;;
    --check)
        for src in "${!FILES[@]}"; do
            dest="${FILES[$src]}"
            if [[ -e "$dest" ]] && cmp -s "${SRC_DIR}/${src}" "$dest"; then
                echo "  ${dest}: installed, matches the repo"
            elif [[ -e "$dest" ]]; then
                echo "  ${dest}: installed, DIFFERS from the repo"
            else
                echo "  ${dest}: not installed"
            fi
        done
        echo "  timer: $(systemctl is-active k8s-nodeport-guard.timer 2>/dev/null || true)"
        exit 0 ;;
    *) echo "unknown option: $1 (use --check or nothing)" >&2; exit 2 ;;
esac

[[ $EUID -eq 0 ]] || { echo "run with sudo" >&2; exit 1; }

install -o root -g root -m 0755 "${SRC_DIR}/k8s-nodeport-guard.sh" /usr/local/sbin/k8s-nodeport-guard
install -o root -g root -m 0644 "${SRC_DIR}/k8s-nodeport-guard.service" /etc/systemd/system/k8s-nodeport-guard.service
install -o root -g root -m 0644 "${SRC_DIR}/k8s-nodeport-guard.timer" /etc/systemd/system/k8s-nodeport-guard.timer
systemctl daemon-reload
systemctl start k8s-nodeport-guard.service
systemctl enable --now k8s-nodeport-guard.timer
echo "  installed; chain:"
/usr/local/sbin/k8s-nodeport-guard --status
