#!/bin/bash
# install.sh — install the host apply job (host-apply) on 83rr-poweredge. Idempotent.
# See infrastructure/host-apply/README.md. Needed once: after that, host-apply
# refreshes its own files from each verified main it applies.
#
# Usage (on the server, from any checkout of this repo):
#   sudo infrastructure/host-apply/install.sh           # install + enable the timer
#   sudo infrastructure/host-apply/install.sh --check   # status only, changes nothing
set -euo pipefail

SRC_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "${SRC_DIR}/../.." && pwd)"
declare -A FILES=(
    ["${SRC_DIR}/apply.sh"]=/usr/local/sbin/host-apply
    ["${REPO_DIR}/scripts/cron-notify.sh"]=/usr/local/lib/host-apply/cron-notify.sh
    ["${SRC_DIR}/host-apply.service"]=/etc/systemd/system/host-apply.service
    ["${SRC_DIR}/host-apply.timer"]=/etc/systemd/system/host-apply.timer
    ["${SRC_DIR}/host-apply.logrotate"]=/etc/logrotate.d/host-apply
)
mode_of() { case "$1" in */sbin/*|*.sh) echo 0755 ;; *) echo 0644 ;; esac; }

case "${1:-}" in
    "") ;;
    --check)
        for src in "${!FILES[@]}"; do
            dest="${FILES[$src]}"
            if [[ -e "$dest" ]] && cmp -s "$src" "$dest"; then
                echo "  ${dest}: installed, matches this checkout"
            elif [[ -e "$dest" ]]; then
                echo "  ${dest}: installed, DIFFERS from this checkout"
            else
                echo "  ${dest}: not installed"
            fi
        done
        echo "  timer: $(systemctl is-active host-apply.timer 2>/dev/null || true)"
        exit 0 ;;
    *) echo "unknown option: $1 (use --check or nothing)" >&2; exit 2 ;;
esac

[[ $EUID -eq 0 ]] || { echo "run with sudo" >&2; exit 1; }
bash -n "${SRC_DIR}/apply.sh"

install -d -o root -g root -m 0755 /usr/local/lib/host-apply
install -d -o root -g root -m 0700 /var/lib/host-apply
for src in "${!FILES[@]}"; do
    install -o root -g root -m "$(mode_of "${FILES[$src]}")" "$src" "${FILES[$src]}"
    echo "  installed ${FILES[$src]}"
done
touch /var/log/host-apply.log
chmod 0640 /var/log/host-apply.log
chown root:adm /var/log/host-apply.log
systemctl daemon-reload
systemctl enable --now host-apply.timer
echo "  timer: $(systemctl is-active host-apply.timer)"
echo "  first run now: sudo systemctl start host-apply.service; then: sudo tail /var/log/host-apply.log"
