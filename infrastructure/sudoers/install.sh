#!/bin/bash
# install.sh — install the host sudoers drop-ins kept in this folder on
# 83rr-poweredge. Idempotent. See infrastructure/sudoers/README.md.
#
# Usage (on the server, from the repo checkout):
#   sudo infrastructure/sudoers/install.sh           # install
#   sudo infrastructure/sudoers/install.sh --check   # status only, changes nothing
#
# What it does:
#   - no-mail -> /etc/sudoers.d/no-mail (root:root 440), only after
#     visudo -cf accepts it; then visudo -c on the whole configuration
set -euo pipefail

SRC_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DEST=/etc/sudoers.d/no-mail

case "${1:-}" in
    "") ;;
    --check)
        if [[ -e "$DEST" ]] && cmp -s "${SRC_DIR}/no-mail" "$DEST"; then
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

if ! visudo -cf "${SRC_DIR}/no-mail" >/dev/null; then
    echo "  no-mail failed visudo -cf; not installed" >&2
    exit 1
fi
install -o root -g root -m 0440 "${SRC_DIR}/no-mail" "${DEST}.new"
mv -f "${DEST}.new" "$DEST"
if visudo -c >/dev/null; then
    echo "  ${DEST}: installed; visudo -c: ok"
else
    rm -f "$DEST"
    echo "  visudo -c failed with ${DEST}; removed it again" >&2
    exit 1
fi
