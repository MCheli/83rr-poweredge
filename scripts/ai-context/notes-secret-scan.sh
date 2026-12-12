#!/usr/bin/env bash
# notes-secret-scan.sh - weekly gitleaks scan of the AI Context notes vault (git history).
#
#   notes-secret-scan.sh [REPO]          # default /data/ai-context/notes
#
# MCheli/notes gets no GitHub workflow: git-autocommit.sh pushes it with a plain
# `git push` (no fetch/rebase), so any commit added on GitHub would break every
# later push, and a scan in the public MCheli/.github repo would put note file
# names into public logs. This scans the vault here instead, with the same pinned
# gitleaks and the shared config as every repo's "security / secrets" check
# (MCheli/.github .gitleaks.toml).
#
# - gitleaks is installed on first run into ~/.local/share/gitleaks/<version>/
#   (release tarball, sha256-checked; no root).
# - The shared config is fetched from MCheli/.github main; the last good copy is
#   kept and used when GitHub can't be reached.
# - Known false positives: fingerprints in /data/ai-context/notes-gitleaksignore
#   (outside the vault, so nothing is ever committed to it). One fingerprint per
#   line, a `#` comment above each saying why.
# - Prints counts and rule / file / line / commit only, never a value (--redact,
#   and the report is reduced before printing). Exit 1 when anything is found,
#   so cron-notify.sh pages once (ntfy "cron job failed: notes-secret-scan").
# - Read-only on the vault: never commits, resets or pushes.
set -u

REPO="${1:-/data/ai-context/notes}"
VERSION="8.30.1"
SHA256="551f6fc83ea457d62a0d98237cbad105af8d557003051f41f3e7ca7b3f2470eb"   # gitleaks_8.30.1_linux_x64.tar.gz
BIN_DIR="${HOME}/.local/share/gitleaks/${VERSION}"
BIN="${BIN_DIR}/gitleaks"
CONF_DIR="${HOME}/.local/share/gitleaks/config"
CONF="${CONF_DIR}/gitleaks.toml"
CONF_URL="https://raw.githubusercontent.com/MCheli/.github/main/.gitleaks.toml"
IGNORE="${NOTES_GITLEAKS_IGNORE:-/data/ai-context/notes-gitleaksignore}"

log() { echo "[$(date '+%Y-%m-%d %H:%M:%S')] notes-secret-scan: $*"; }

if [ ! -d "$REPO/.git" ]; then
    log "$REPO is not a git repo"
    exit 2
fi

if [ ! -x "$BIN" ]; then
    mkdir -p "$BIN_DIR"
    tmp=$(mktemp -d)
    f="gitleaks_${VERSION}_linux_x64.tar.gz"
    if ! curl -fsSL --retry 3 -o "$tmp/$f" "https://github.com/gitleaks/gitleaks/releases/download/v${VERSION}/$f"; then
        log "download of gitleaks ${VERSION} failed"; rm -rf "$tmp"; exit 2
    fi
    if ! echo "${SHA256}  $tmp/$f" | sha256sum -c --quiet -; then
        log "gitleaks ${VERSION} checksum mismatch: not installed"; rm -rf "$tmp"; exit 2
    fi
    tar -xzf "$tmp/$f" -C "$BIN_DIR" gitleaks
    rm -rf "$tmp"
    log "installed gitleaks ${VERSION} in ${BIN_DIR}"
fi

mkdir -p "$CONF_DIR"
if curl -fsSL --retry 2 --max-time 30 -o "${CONF}.new" "$CONF_URL" && grep -q '^\[extend\]' "${CONF}.new"; then
    command mv -f "${CONF}.new" "$CONF"
else
    rm -f "${CONF}.new"
    [ -f "$CONF" ] || { log "no shared config (GitHub unreachable and no cached copy)"; exit 2; }
    log "using the cached config (GitHub unreachable)"
fi

report=$(mktemp)
args=(git --config "$CONF" --redact --no-banner --log-level error --exit-code 1
      --report-format json --report-path "$report")
[ -f "$IGNORE" ] && args+=(--gitleaks-ignore-path "$IGNORE")
"$BIN" "${args[@]}" "$REPO"
rc=$?

python3 - "$report" <<'PY'
import json, os, sys
p = sys.argv[1]
rows = json.load(open(p)) if os.path.getsize(p) else []
print(f"{len(rows)} finding(s) (values never shown)")
for r in rows:
    print(f"  {r.get('RuleID')}  {r.get('File')}:{r.get('StartLine')}  commit {str(r.get('Commit'))[:12]}"
          f"  fingerprint {r.get('Commit')}:{r.get('File')}:{r.get('RuleID')}:{r.get('StartLine')}")
PY
rm -f "$report"

case $rc in
    0) log "clean ($(git -C "$REPO" rev-list --count HEAD) commits scanned)"; exit 0 ;;
    1) log "secrets found: rotate real ones; add false positives' fingerprints to $IGNORE"; exit 1 ;;
    *) log "gitleaks failed ($rc)"; exit 2 ;;
esac
