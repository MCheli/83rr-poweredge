#!/usr/bin/env bash
# Retire Webmin on the R630 (docs/SECURITY_PLAN.md P0-5). Nothing in this repo
# uses Webmin; everything it did is done with docker compose, the Makefile and
# the scripts here. Needs sudo, so it is run by hand:
#
#   sudo scripts/one-time/webmin-disable.sh            # read-only report, changes nothing (default)
#   sudo scripts/one-time/webmin-disable.sh --check    # same as the default
#   sudo scripts/one-time/webmin-disable.sh --disable  # stop + disable the service (reversible)
#   sudo scripts/one-time/webmin-disable.sh --purge    # ... and apt purge the package + /etc/webmin
#
# The default run prints the service state, whether anything still listens on
# its port, and how many distinct client addresses miniserv.log has seen (LAN vs
# non-LAN), so the decision to retire it is made on what the log shows. Nothing
# changes unless --disable or --purge is given explicitly.
# Re-enable after --disable: sudo systemctl enable --now webmin
set -euo pipefail

MODE="check"
case "${1:-}" in
  ""|--check) MODE="check" ;;
  --disable) MODE="disable" ;;
  --purge) MODE="purge" ;;
  *) echo "usage: $0 [--check|--disable|--purge]" >&2; exit 2 ;;
esac

if [[ $EUID -ne 0 ]]; then
  echo "run with sudo" >&2
  exit 1
fi

LAN_PREFIX="${LAN_PREFIX:-192.168.1.}"
LOG=/var/webmin/miniserv.log
LAN_RE="^${LAN_PREFIX//./\\.}"

report() {
  echo "== webmin service"
  systemctl is-enabled webmin 2>/dev/null || true
  systemctl is-active webmin 2>/dev/null || true
  echo "== listening sockets owned by miniserv"
  ss -Hlntup 2>/dev/null | grep -c miniserv || true
  if [[ -r "$LOG" ]]; then
    echo "== miniserv.log client addresses (distinct)"
    local clients
    clients=$(mktemp)
    # first field of each access line is the client address
    awk '{print $1}' "$LOG" | grep -E '^[0-9a-fA-F.:]+$' | sort -u > "$clients" || true
    echo "  LAN ($LAN_PREFIX*): $(grep -c "$LAN_RE" "$clients" || true)"
    echo "  other:             $(grep -vc "$LAN_RE" "$clients" || true)"
    if grep -vq "$LAN_RE" "$clients"; then
      echo "  non-LAN addresses seen (review before deciding):"
      grep -v "$LAN_RE" "$clients" | sed 's/^/    /'
    fi
    rm -f "$clients"
  else
    echo "== $LOG not readable or absent"
  fi
}

report
if [[ "$MODE" == "check" ]]; then
  echo
  echo "Read-only run: nothing changed. Re-run with --disable (reversible) or --purge to retire Webmin."
  exit 0
fi

echo
echo "== stopping and disabling webmin"
systemctl disable --now webmin
systemctl is-active webmin 2>/dev/null || true

if [[ "$MODE" == "purge" ]]; then
  echo "== purging the package (config under /etc/webmin goes with it)"
  apt-get purge -y webmin
  apt-get autoremove -y
fi

echo
echo "== after"
report
echo "Done. Check that nothing else listens on the Webmin port and that the ufw rule for it can go."
