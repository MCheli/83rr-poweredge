#!/usr/bin/env bash
# mark-sudo-batch-2026-12-11.sh — the root-only steps from the 2026-12-11 agent
# follow-up list, as one run for Mark. Every step is idempotent: a second run
# changes nothing that is already done.
#
#   sudo scripts/one-time/mark-sudo-batch-2026-12-11.sh --dry-run   # print what it would do, change nothing
#   sudo scripts/one-time/mark-sudo-batch-2026-12-11.sh             # do it
#
# Steps:
#   (a) apt-get install --only-upgrade fwupd linux-firmware (held back by
#       `apt-get upgrade` because the new versions pull in new packages); says
#       whether a reboot is needed afterwards. It never reboots.
#   (b) retire Webmin: scripts/one-time/webmin-disable.sh --purge (stop,
#       disable, apt purge). Skipped when the package is already gone. The ufw
#       rule for 10000/tcp is reported but left for Mark to delete.
#   (c) /etc/sudoers.d/claude-weekly-sweep from infrastructure/sudoers/
#       (adds read-only smartctl --scan / -H -A to the existing apt-get and ufw
#       status rules; Tasks #268). Checked with visudo -cf before it is moved
#       into place, then visudo -c on the whole configuration; the previous
#       file is kept as /root/claude-weekly-sweep.pre-2026-12-11 and restored
#       if the whole configuration fails the check.
#   (d) Samba: `multicast dns register = no` in [global] of /etc/samba/smb.conf
#       (stops avahi's ~64k "not fitting in legacy unicast packet" warnings a
#       week, Tasks #264; infrastructure/samba/README.md), checked with testparm,
#       then smbd restarted (open SMB sessions reconnect).
#
# A failing step is reported and the run goes on with the next one; the exit
# code is non-zero if any step failed. The summary at the end lists each step.
set -uo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
DRY_RUN=0
case "${1:-}" in
    "") ;;
    --dry-run|-n) DRY_RUN=1 ;;
    -h|--help) sed -n '2,/^set -uo/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "usage: $0 [--dry-run]" >&2; exit 2 ;;
esac
[[ $EUID -eq 0 ]] || { echo "run with sudo" >&2; exit 1; }

declare -a SUMMARY=()
FAILED=0
note()   { echo "    $*"; }
header() { echo; echo "== ($1) $2"; }
result() { SUMMARY+=("($1) $2"); }
fail()   { SUMMARY+=("($1) FAILED: $2"); FAILED=1; echo "    FAILED: $2" >&2; }
run() {   # run CMD... (printed; skipped in --dry-run)
    if [[ $DRY_RUN -eq 1 ]]; then
        echo "    would run: $*"
        return 0
    fi
    echo "    + $*"
    "$@"
}

[[ $DRY_RUN -eq 1 ]] && echo "DRY RUN: nothing is changed."

# --- (a) held-back firmware packages ----------------------------------------
step_a() {
    header a "fwupd + linux-firmware (held back)"
    local pkgs=(fwupd linux-firmware) pending=() p reboot_before=no upgradable
    upgradable=$(apt list --upgradable 2>/dev/null)
    [[ -f /var/run/reboot-required ]] && reboot_before=yes
    if [[ $DRY_RUN -eq 1 ]]; then
        note "(dry run: package lists as of the last apt-get update; the real run refreshes them first)"
    else
        apt-get update -qq || { fail a "apt-get update failed"; return; }
    fi
    for p in "${pkgs[@]}"; do
        if grep -q "^${p}/" <<< "$upgradable"; then
            pending+=("$p")
            note "$p: $(grep "^${p}/" <<< "$upgradable" | sed 's/^[^ ]* //')"
        else
            note "$p: up to date"
        fi
    done
    if [[ ${#pending[@]} -eq 0 ]]; then
        result a "fwupd/linux-firmware already up to date; reboot required: ${reboot_before}"
        return
    fi
    if ! DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=l run apt-get install -y --only-upgrade "${pending[@]}"; then
        fail a "apt-get install --only-upgrade ${pending[*]}"
        return
    fi
    if [[ $DRY_RUN -eq 1 ]]; then
        result a "would upgrade ${pending[*]}; reboot required now: ${reboot_before} (linux-firmware usually asks for one)"
        return
    fi
    local reboot_after=no why=""
    if [[ -f /var/run/reboot-required ]]; then
        reboot_after=YES
        why=$(tr '\n' ' ' < /var/run/reboot-required.pkgs 2>/dev/null)
    fi
    result a "upgraded ${pending[*]}; reboot required: ${reboot_after}${why:+ (packages: ${why% })}"
}

# --- (b) Webmin ---------------------------------------------------------------
step_b() {
    header b "retire Webmin"
    local script="${REPO_DIR}/scripts/one-time/webmin-disable.sh"
    [[ -x "$script" ]] || { fail b "${script} missing or not executable"; return; }
    if [[ "$(dpkg-query -W -f='${Status}' webmin 2>/dev/null)" != "install ok installed" ]]; then
        note "webmin package not installed"
        result b "Webmin already removed"
        return
    fi
    if [[ $DRY_RUN -eq 1 ]]; then
        note "current state (webmin-disable.sh --check, read-only):"
        "$script" --check | sed 's/^/      /'
        echo "    would run: ${script} --purge"
        result b "would stop, disable and purge Webmin"
    elif "$script" --purge; then
        if grep -q ':10000 ' <<< "$(ss -Hltn)"; then
            fail b "Webmin purged but something still listens on :10000"
            return
        fi
        result b "Webmin purged; nothing listens on :10000"
    else
        fail b "webmin-disable.sh --purge"
        return
    fi
    local rule
    rule=$(ufw status numbered 2>/dev/null | grep -E '\b10000(/tcp)?\b' || true)
    [[ -z "$rule" ]] || note "ufw still allows 10000/tcp; delete it when you like: ufw status numbered, then ufw delete <n>. Rule: ${rule}"
}

# --- (c) sudoers: claude-weekly-sweep + smartctl ----------------------------------
step_c() {
    header c "sudoers drop-in claude-weekly-sweep (+ read-only smartctl)"
    local src="${REPO_DIR}/infrastructure/sudoers/claude-weekly-sweep"
    local dest=/etc/sudoers.d/claude-weekly-sweep
    local keep=/root/claude-weekly-sweep.pre-2026-12-11
    [[ -f "$src" ]] || { fail c "${src} missing"; return; }
    if ! visudo -cf "$src" >/dev/null; then
        fail c "${src} fails visudo -cf; nothing installed"
        return
    fi
    if [[ -f "$dest" ]] && cmp -s "$src" "$dest"; then
        result c "claude-weekly-sweep already matches the repo"
        return
    fi
    if [[ -f "$dest" ]]; then
        note "changes against the installed file:"
        diff -u "$dest" "$src" | sed 's/^/      /'
    fi
    if [[ $DRY_RUN -eq 1 ]]; then
        echo "    would install ${src} -> ${dest} (root:root 0440), keeping the old one as ${keep}"
        result c "would extend claude-weekly-sweep with smartctl --scan / -H -A"
        return
    fi
    [[ -f "$dest" && ! -f "$keep" ]] && cp -p "$dest" "$keep"
    install -o root -g root -m 0440 "$src" "${dest}.new" && mv -f "${dest}.new" "$dest"
    if visudo -c >/dev/null; then
        result c "claude-weekly-sweep installed (apt-get, ufw status, smartctl read-only); visudo -c ok"
    else
        if [[ -f "$keep" ]]; then cp -p "$keep" "$dest"; else rm -f "$dest"; fi
        fail c "visudo -c failed with the new file; restored the previous state"
    fi
}

# --- (d) Samba: no mDNS advertisement ------------------------------------------
step_d() {
    header d "Samba: multicast dns register = no"
    local conf=/etc/samba/smb.conf keep=/etc/samba/smb.conf.pre-2026-12-11 current
    [[ -f "$conf" ]] || { fail d "${conf} not found"; return; }
    current=$(testparm -s --parameter-name="multicast dns register" 2>/dev/null)
    if [[ "$current" == "No" ]]; then
        result d "Samba already has multicast dns register = no"
        return
    fi
    grep -q '^\[global\]' "$conf" || { fail d "no [global] line in ${conf}"; return; }
    if [[ $DRY_RUN -eq 1 ]]; then
        echo "    would add '   multicast dns register = no' after [global] in ${conf} (copy kept as ${keep}), check it with testparm, restart smbd"
        result d "would stop Samba's mDNS advertisement (currently: ${current:-unknown})"
        return
    fi
    [[ -f "$keep" ]] || cp -p "$conf" "$keep"
    local tmp
    tmp=$(mktemp /etc/samba/.smb.conf.XXXXXX)
    awk '{print} /^\[global\]/ && !done {print "   # Tasks #264: no _smb/_device-info mDNS records (infrastructure/samba/README.md)"; print "   multicast dns register = no"; done=1}' "$conf" > "$tmp"
    if ! testparm -s "$tmp" >/dev/null 2>&1; then
        rm -f "$tmp"
        fail d "testparm rejected the edited smb.conf; nothing changed"
        return
    fi
    chmod --reference="$conf" "$tmp"; chown --reference="$conf" "$tmp"
    mv -f "$tmp" "$conf"
    current=$(testparm -s --parameter-name="multicast dns register" 2>/dev/null)
    [[ "$current" == "No" ]] || { fail d "testparm still reports multicast dns register = ${current}"; return; }
    if run systemctl restart smbd && systemctl is-active --quiet smbd; then
        result d "Samba mDNS advertisement off; smbd restarted and active"
    else
        fail d "smbd did not come back after the restart (journalctl -u smbd; roll back: cp ${keep} ${conf})"
    fi
}

step_a
step_b
step_c
step_d

echo
echo "== summary$([[ $DRY_RUN -eq 1 ]] && echo " (dry run)")"
for line in "${SUMMARY[@]}"; do echo "  $line"; done
exit "$FAILED"
