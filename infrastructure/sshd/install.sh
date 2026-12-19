#!/bin/bash
# install.sh — install the sshd drop-in kept in this folder on 83rr-poweredge.
# Idempotent. See infrastructure/sshd/README.md.
#
# Usage (on the server, from the repo checkout):
#   sudo infrastructure/sshd/install.sh           # install
#   sudo infrastructure/sshd/install.sh --check   # status only, changes nothing
#
# What it does:
#   - 10-hardening.conf -> /etc/ssh/sshd_config.d/10-hardening.conf
#     (root:root 644), then `sshd -t` on the whole configuration; if that
#     fails the previous state is put back and sshd is not touched
#   - `systemctl reload ssh` when the service runs (open sessions stay open)
set -euo pipefail

SRC_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SRC="${SRC_DIR}/10-hardening.conf"
DEST=/etc/ssh/sshd_config.d/10-hardening.conf

case "${1:-}" in
    "") ;;
    --check)
        if [[ -e "$DEST" ]] && cmp -s "$SRC" "$DEST"; then
            echo "  ${DEST}: installed, matches the repo"
        elif [[ -e "$DEST" ]]; then
            echo "  ${DEST}: installed, DIFFERS from the repo"
        else
            echo "  ${DEST}: not installed"
        fi
        exit 0 ;;
    *) echo "unknown option: $1 (use --check or nothing)" >&2; exit 2 ;;
esac

[[ $EUID -eq 0 ]] || { echo "run with sudo" >&2; exit 1; }

if [[ -e "$DEST" ]] && cmp -s "$SRC" "$DEST"; then
    echo "  ${DEST}: already installed, matches the repo"
    exit 0
fi

backup=""
if [[ -e "$DEST" ]]; then
    backup="${DEST}.bak"
    cp -p "$DEST" "$backup"
fi
install -o root -g root -m 0644 "$SRC" "${DEST}.new"
mv -f "${DEST}.new" "$DEST"

# sshd -t wants its privilege separation directory, which is missing when the
# socket-activated service has not started since boot.
mkdir -p /run/sshd
if ! sshd -t; then
    if [[ -n "$backup" ]]; then mv -f "$backup" "$DEST"; else rm -f "$DEST"; fi
    echo "  sshd -t failed with the new ${DEST}; put back the previous state, sshd not reloaded" >&2
    exit 1
fi
[[ -n "$backup" ]] && rm -f "$backup"

if systemctl is-active --quiet ssh; then
    systemctl reload ssh
    echo "  ${DEST}: installed; sshd -t ok; ssh reloaded"
else
    echo "  ${DEST}: installed; sshd -t ok; ssh.service not running (socket-activated): the next start reads it"
fi
