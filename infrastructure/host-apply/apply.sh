#!/bin/bash
# host-apply — apply the root-level host config kept in this repo's
# infrastructure/host-apply/managed/ to 83rr-poweredge. See README.md here.
#
# Installed as /usr/local/sbin/host-apply by install.sh; host-apply.timer runs it
# every 5 minutes through scripts/cron-notify.sh (ntfy alert on failure).
#
#   host-apply              # apply origin/main if its SHA is new (root)
#   host-apply --dry-run    # show what origin/main would change; changes nothing
#                           # on the host (it only fetches into the checkout)
#
# Per run:
#   1. fetch origin/main into a root-owned checkout (/opt/host-apply, public
#      HTTPS, no token); same SHA as the last successful apply -> nothing to do
#   2. refuse the SHA unless it descends from the last applied one and the
#      public GitHub API (unauthenticated) says commit.verification.verified
#   3. from that SHA's managed/ (git archive, not the working tree):
#        packages.txt         apt-get install the missing ones; never removes
#        sudoers.d/<name>     /etc/sudoers.d/<name>, 0440 root:root, visudo -cf
#                             first, visudo -c after; a bad file is not installed
#        bin/<name>           /usr/local/lib/host-apply/bin/<name>, 0755
#                             root:root (programs the managed units run; a root
#                             unit never runs anything from a user-writable path)
#        systemd/<unit>       /etc/systemd/system/<unit>, 0644 root:root, then
#                             daemon-reload
#        systemd-enable.txt   units to enable --now (only units from systemd/)
#   4. only files it installed itself (the manifest, /var/lib/host-apply/manifest)
#      are ever replaced or removed; an existing file it didn't install is left
#      alone and the run fails. A file dropped from the repo is removed only if
#      the manifest lists it.
#   5. the SHA is recorded as applied only when every step succeeded, so a
#      failure is retried on the next run (and cron-notify alerts once).
#
# Logs: stdout (the journal: journalctl -u host-apply) and /var/log/host-apply.log.
#   6. then refreshes its own files from the same SHA (this script after a
#      bash -n check, its units, logrotate file and cron-notify.sh copy)
#   7. checks out that SHA in the checkout's working tree (also put back on a
#      "no changes" run if it differs): user cron jobs run repo scripts from there
#
# Exit: 0 ok / nothing to do, 1 a step failed or the SHA was refused, 2 usage.
#
# The HOST_APPLY_* variables below exist for the unit test
# (scripts/test_host_apply.py), which points every path into a temp dir.
set -uo pipefail
umask 022

REPO_SLUG="MCheli/83rr-poweredge"
REPO_URL="${HOST_APPLY_REPO_URL:-https://github.com/${REPO_SLUG}.git}"
API_URL="${HOST_APPLY_API_URL:-https://api.github.com/repos/${REPO_SLUG}/commits}"
BRANCH=main
CHECKOUT="${HOST_APPLY_CHECKOUT:-/opt/host-apply}"
STATE_DIR="${HOST_APPLY_STATE_DIR:-/var/lib/host-apply}"
LOG_FILE="${HOST_APPLY_LOG:-/var/log/host-apply.log}"
LOCK_FILE="${HOST_APPLY_LOCK:-/run/host-apply.lock}"
SUDOERS_DIR="${HOST_APPLY_SUDOERS_DIR:-/etc/sudoers.d}"
SYSTEMD_DIR="${HOST_APPLY_SYSTEMD_DIR:-/etc/systemd/system}"
BIN_DIR="${HOST_APPLY_BIN_DIR:-/usr/local/lib/host-apply/bin}"
SELF_REL=infrastructure/host-apply
MANAGED_REL="${SELF_REL}/managed"
NOTIFY_REL=scripts/cron-notify.sh
# Prefix for the runner's own files (self-update); empty on the host.
ROOT="${HOST_APPLY_ROOT:-}"
MANIFEST="${STATE_DIR}/manifest"
LAST_SHA_FILE="${STATE_DIR}/last-applied-sha"

DRY_RUN=false
case "${1:-}" in
    "") ;;
    --dry-run|-n) DRY_RUN=true ;;
    -h|--help) sed -n '2,37p' "$0"; exit 0 ;;
    *) echo "unknown option: $1 (use --dry-run or nothing)" >&2; exit 2 ;;
esac

if [[ $EUID -ne 0 && "${HOST_APPLY_TEST:-}" != 1 ]]; then
    echo "host-apply: run as root (sudo host-apply [--dry-run])" >&2
    exit 1
fi

TAG=host-apply
$DRY_RUN && TAG="host-apply (dry-run)"
log() {
    local line
    line="$(date -u '+%Y-%m-%dT%H:%M:%SZ') ${TAG}: $*"
    echo "$line"
    # The log file is written by real runs only: a dry run is for the terminal.
    $DRY_RUN || echo "$line" >> "$LOG_FILE" 2>/dev/null || true
}
ERRORS=0
err() { log "ERROR: $*"; ERRORS=$((ERRORS + 1)); }
CHANGES=0
did() { CHANGES=$((CHANGES + 1)); log "$*"; }

if ! $DRY_RUN; then
    mkdir -p "$STATE_DIR"
    chmod 0700 "$STATE_DIR"
    touch "$MANIFEST"
fi

exec 9>"$LOCK_FILE"
if ! flock -n 9; then
    log "another run holds ${LOCK_FILE}; skipping"
    exit 0
fi

git_c() { git -C "$CHECKOUT" "$@"; }

# --- 1. fetch ---------------------------------------------------------------
if [[ ! -d "${CHECKOUT}/.git" ]]; then
    log "creating the checkout ${CHECKOUT} (${REPO_URL})"
    mkdir -p "$CHECKOUT" && chmod 0755 "$CHECKOUT"
    if ! { git init -q "$CHECKOUT" && git_c remote add origin "$REPO_URL"; }; then
        err "git init of ${CHECKOUT} failed"
        exit 1
    fi
fi
if [[ "$(git_c remote get-url origin)" != "$REPO_URL" ]]; then
    err "${CHECKOUT}'s origin is $(git_c remote get-url origin), expected ${REPO_URL}; refusing"
    exit 1
fi
if ! git_c fetch -q --no-tags origin "+refs/heads/${BRANCH}:refs/remotes/origin/${BRANCH}"; then
    err "git fetch origin ${BRANCH} failed"
    exit 1
fi
SHA=$(git_c rev-parse --verify -q "refs/remotes/origin/${BRANCH}^{commit}") || { err "no origin/${BRANCH} after fetch"; exit 1; }
LAST=""
[[ -s "$LAST_SHA_FILE" ]] && LAST=$(<"$LAST_SHA_FILE")

if [[ "$SHA" == "$LAST" ]] && ! $DRY_RUN; then
    # The working tree is the verified, applied SHA, and mcheli's cron jobs run
    # scripts from it (the AI Context jobs, infrastructure/cron/crontab): put it
    # back if a checkout failed earlier or a tracked file was changed by hand.
    if [[ "$(git_c rev-parse -q --verify HEAD 2>/dev/null)" != "$SHA" ]] ||
       [[ -n "$(git_c status --porcelain --untracked-files=no 2>/dev/null)" ]]; then
        if git_c -c advice.detachedHead=false checkout -q --detach --force "$SHA"; then
            log "working tree of ${CHECKOUT} put back to the applied ${SHA:0:12}"
        else
            err "could not put the working tree of ${CHECKOUT} back to ${SHA:0:12}"
            exit 1
        fi
    fi
    log "no changes (origin/${BRANCH} ${SHA:0:12} is already applied)"
    exit 0
fi
log "origin/${BRANCH} is ${SHA} (last applied: ${LAST:-none})"

# --- 2. is this SHA ours to apply? -----------------------------------------
if [[ -n "$LAST" ]] && ! git_c merge-base --is-ancestor "$LAST" "$SHA" 2>/dev/null; then
    err "${SHA:0:12} does not descend from the last applied ${LAST:0:12} (history rewritten?); refusing"
    exit 1
fi
api=$(curl -fsS --max-time 20 -H 'Accept: application/vnd.github+json' \
        -H 'X-GitHub-Api-Version: 2022-11-28' "${API_URL}/${SHA}") || {
    err "GitHub API lookup of ${SHA:0:12} failed; not applying"
    exit 1
}
api_sha=$(jq -r '.sha // empty' <<<"$api")
verified=$(jq -r '.commit.verification.verified // false' <<<"$api")
reason=$(jq -r '.commit.verification.reason // "unknown"' <<<"$api")
if [[ "$api_sha" != "$SHA" || "$verified" != true ]]; then
    err "commit ${SHA:0:12} is not verified by GitHub (verified=${verified}, reason=${reason}); refusing"
    exit 1
fi
log "commit ${SHA:0:12} verified by GitHub (reason=${reason})"

# --- 3. the managed tree at that SHA ---------------------------------------
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
SRC="${TMP}/${MANAGED_REL}"
if git_c cat-file -e "${SHA}:${SELF_REL}" 2>/dev/null; then
    git_c archive "$SHA" -- "$SELF_REL" "$NOTIFY_REL" | tar -x -C "$TMP" || { err "git archive failed"; exit 1; }
fi
mkdir -p "${SRC}/sudoers.d" "${SRC}/systemd" "${SRC}/bin"

# manifest lines: "<kind> <name>", kinds: sudoers, bin, systemd, enabled
in_manifest() { grep -qxF "$1 $2" "$MANIFEST" 2>/dev/null; }
manifest_add() {
    in_manifest "$1" "$2" && return 0
    $DRY_RUN && return 0
    echo "$1 $2" >> "$MANIFEST"
}
manifest_del() {
    $DRY_RUN && return 0
    local tmp="${MANIFEST}.new"
    grep -vxF "$1 $2" "$MANIFEST" > "$tmp" || true
    mv -f "$tmp" "$MANIFEST"
}
manifest_names() { [[ -f "$MANIFEST" ]] && awk -v k="$1" '$1 == k {print $2}' "$MANIFEST"; }

# list_dir DIR -> the plain files in DIR (dotfiles such as .gitkeep skipped)
list_dir() { find "$1" -mindepth 1 -maxdepth 1 -type f ! -name '.*' -printf '%f\n' | LC_ALL=C sort; }
# list_file FILE -> its lines without comments and blanks
list_file() {
  [[ -f "$1" ]] || return 0
  sed 's/#.*//' "$1" | tr -s '[:space:]' '\n' | grep -v '^$' || true
}

# install_file SRC DEST MODE -> atomic, root:root (temp name starts with "."
# so sudo's includedir never reads a half-written file)
install_file() {
    local tmp
    tmp="$(dirname "$2")/.host-apply.$(basename "$2").tmp"
    install -m "$3" "$1" "$tmp" && chown root:root "$tmp" && mv -f "$tmp" "$2"
}

# --- 3a. packages (install only) --------------------------------------------
missing=()
for pkg in $(list_file "${SRC}/packages.txt"); do
    if [[ ! "$pkg" =~ ^[a-z0-9][a-z0-9+.-]+$ ]]; then
        err "packages.txt: bad package name '${pkg}'"
        continue
    fi
    dpkg-query -W -f='${Status}' "$pkg" 2>/dev/null | grep -q 'install ok installed' || missing+=("$pkg")
done
if ((${#missing[@]})); then
    did "packages to install: ${missing[*]}"
    if ! $DRY_RUN; then
        if DEBIAN_FRONTEND=noninteractive apt-get update -q >/dev/null &&
           DEBIAN_FRONTEND=noninteractive apt-get install -y -q --no-install-recommends "${missing[@]}"; then
            log "packages installed: ${missing[*]}"
        else
            err "apt-get install ${missing[*]} failed"
        fi
    fi
fi

# --- 3b. sudoers.d -----------------------------------------------------------
sudoers_changed=false
mapfile -t want_sudoers < <(list_dir "${SRC}/sudoers.d")
for name in "${want_sudoers[@]}"; do
    src="${SRC}/sudoers.d/${name}" dest="${SUDOERS_DIR}/${name}"
    # sudo's includedir skips names with a "." or ending in "~": refuse them
    # rather than install a file that silently does nothing.
    if [[ ! "$name" =~ ^[A-Za-z0-9_-]+$ ]]; then
        err "sudoers.d/${name}: name must match [A-Za-z0-9_-]+ (sudo ignores names with a dot); not installed"
        continue
    fi
    if [[ -e "$dest" ]] && ! in_manifest sudoers "$name"; then
        err "sudoers.d/${name}: ${dest} exists and was not installed by host-apply; left alone, not installed"
        continue
    fi
    if ! out=$(visudo -cf "$src" 2>&1); then
        err "sudoers.d/${name}: visudo -cf failed, not installed: ${out//$'\n'/ }"
        continue
    fi
    if [[ -e "$dest" ]] && cmp -s "$src" "$dest" &&
       [[ "$(stat -c '%a %U:%G' "$dest")" == "440 root:root" ]]; then
        manifest_add sudoers "$name"
        continue
    fi
    if $DRY_RUN; then
        did "would install ${dest} (0440 root:root)"
        continue
    fi
    backup=""
    if [[ -e "$dest" ]]; then
        backup="${SUDOERS_DIR}/.host-apply.${name}.bak"
        cp -p "$dest" "$backup"
    fi
    if ! install_file "$src" "$dest" 0440; then
        err "sudoers.d/${name}: install to ${dest} failed"
        [[ -n "$backup" ]] && rm -f "$backup"
        continue
    fi
    manifest_add sudoers "$name"
    if out=$(visudo -c 2>&1); then
        did "installed ${dest} (0440 root:root, visudo -c ok)"
        sudoers_changed=true
        [[ -n "$backup" ]] && rm -f "$backup"
    else
        if [[ -n "$backup" ]]; then mv -f "$backup" "$dest"; else rm -f "$dest"; manifest_del sudoers "$name"; fi
        err "sudoers.d/${name}: visudo -c failed with it installed; put back the previous state: ${out//$'\n'/ }"
    fi
done
for name in $(manifest_names sudoers); do
    printf '%s\n' "${want_sudoers[@]}" | grep -qxF "$name" && continue
    dest="${SUDOERS_DIR}/${name}"
    if [[ -e "$dest" ]] && $DRY_RUN; then
        did "would remove ${dest} (gone from the repo; host-apply had installed it)"
    elif [[ -e "$dest" ]]; then
        if rm -f "$dest"; then
            did "removed ${dest} (gone from the repo; host-apply had installed it)"
            sudoers_changed=true
        else
            err "could not remove ${dest}"
            continue
        fi
    fi
    manifest_del sudoers "$name"
done
if $sudoers_changed && ! $DRY_RUN; then
    if out=$(visudo -c 2>&1); then
        log "visudo -c: ok"
    else
        err "visudo -c fails after this run: ${out//$'\n'/ }"
    fi
fi

# --- 3c. bin: programs for the managed units (before the units that run them) --
mapfile -t want_bins < <(list_dir "${SRC}/bin")
if ((${#want_bins[@]})) && ! $DRY_RUN && [[ ! -d "$BIN_DIR" ]]; then
    if ! { install -d -m 0755 "$BIN_DIR" && chown root:root "$BIN_DIR"; }; then
        err "could not create ${BIN_DIR}"
    fi
fi
for name in "${want_bins[@]}"; do
    src="${SRC}/bin/${name}" dest="${BIN_DIR}/${name}"
    if [[ ! "$name" =~ ^[A-Za-z0-9_-]+$ ]]; then
        err "bin/${name}: name must match [A-Za-z0-9_-]+; not installed"
        continue
    fi
    if [[ -e "$dest" ]] && ! in_manifest bin "$name"; then
        err "bin/${name}: ${dest} exists and was not installed by host-apply; left alone, not installed"
        continue
    fi
    if [[ -e "$dest" ]] && cmp -s "$src" "$dest" &&
       [[ "$(stat -c '%a %U:%G' "$dest")" == "755 root:root" ]]; then
        manifest_add bin "$name"
        continue
    fi
    if $DRY_RUN; then
        did "would install ${dest} (0755 root:root)"
        continue
    fi
    if install_file "$src" "$dest" 0755; then
        manifest_add bin "$name"
        did "installed ${dest} (0755 root:root)"
    else
        err "bin/${name}: install to ${dest} failed"
    fi
done
for name in $(manifest_names bin); do
    printf '%s\n' "${want_bins[@]}" | grep -qxF "$name" && continue
    dest="${BIN_DIR}/${name}"
    if [[ -e "$dest" ]] && $DRY_RUN; then
        did "would remove ${dest} (gone from the repo; host-apply had installed it)"
    elif [[ -e "$dest" ]]; then
        if rm -f "$dest"; then
            did "removed ${dest} (gone from the repo; host-apply had installed it)"
        else
            err "could not remove ${dest}"
            continue
        fi
    fi
    manifest_del bin "$name"
done

# --- 3d. systemd units --------------------------------------------------------
units_changed=()
reload=false
mapfile -t want_units < <(list_dir "${SRC}/systemd")
for unit in "${want_units[@]}"; do
    src="${SRC}/systemd/${unit}" dest="${SYSTEMD_DIR}/${unit}"
    if [[ ! "$unit" =~ ^[A-Za-z0-9@_.:-]+\.(service|timer|path|socket|target|mount|automount)$ ]]; then
        err "systemd/${unit}: not a unit file name; not installed"
        continue
    fi
    if [[ "$unit" == host-apply.* ]]; then
        err "systemd/${unit}: host-apply's own units come from install.sh; not installed"
        continue
    fi
    if [[ -e "$dest" ]] && ! in_manifest systemd "$unit"; then
        err "systemd/${unit}: ${dest} exists and was not installed by host-apply; left alone, not installed"
        continue
    fi
    if [[ -e "$dest" ]] && cmp -s "$src" "$dest"; then
        manifest_add systemd "$unit"
        continue
    fi
    if $DRY_RUN; then
        did "would install ${dest} (0644 root:root)"
        continue
    fi
    if install_file "$src" "$dest" 0644; then
        manifest_add systemd "$unit"
        did "installed ${dest} (0644 root:root)"
        units_changed+=("$unit")
        reload=true
    else
        err "systemd/${unit}: install to ${dest} failed"
    fi
done

# Units to enable: listed in systemd-enable.txt and installed by host-apply.
want_enabled=()
for unit in $(list_file "${SRC}/systemd-enable.txt"); do
    if printf '%s\n' "${want_units[@]}" | grep -qxF "$unit" && in_manifest systemd "$unit"; then
        want_enabled+=("$unit")
    elif $DRY_RUN && printf '%s\n' "${want_units[@]}" | grep -qxF "$unit"; then
        want_enabled+=("$unit")
    else
        err "systemd-enable.txt: ${unit} is not a unit host-apply installs from systemd/; not enabled"
    fi
done
# Disable what left the enable list, then remove what left the repo.
for unit in $(manifest_names enabled); do
    printf '%s\n' "${want_enabled[@]}" | grep -qxF "$unit" && continue
    if $DRY_RUN; then
        did "would disable --now ${unit} (no longer in systemd-enable.txt)"
    elif systemctl disable --now "$unit"; then
        did "disabled and stopped ${unit} (no longer in systemd-enable.txt)"
        manifest_del enabled "$unit"
    else
        err "systemctl disable --now ${unit} failed"
    fi
done
for unit in $(manifest_names systemd); do
    printf '%s\n' "${want_units[@]}" | grep -qxF "$unit" && continue
    dest="${SYSTEMD_DIR}/${unit}"
    if [[ -e "$dest" ]] && $DRY_RUN; then
        did "would remove ${dest} (gone from the repo; host-apply had installed it)"
    elif [[ -e "$dest" ]]; then
        if rm -f "$dest"; then
            did "removed ${dest} (gone from the repo; host-apply had installed it)"
            reload=true
        else
            err "could not remove ${dest}"
            continue
        fi
    fi
    manifest_del systemd "$unit"
done
if $reload && ! $DRY_RUN; then
    systemctl daemon-reload || err "systemctl daemon-reload failed"
fi
for unit in "${want_enabled[@]}"; do
    if ! in_manifest enabled "$unit" && $DRY_RUN; then
        did "would enable --now ${unit}"
    elif ! in_manifest enabled "$unit"; then
        if systemctl enable --now "$unit"; then
            did "enabled and started ${unit}"
            manifest_add enabled "$unit"
        else
            err "systemctl enable --now ${unit} failed"
        fi
    elif printf '%s\n' "${units_changed[@]}" | grep -qxF "$unit"; then
        # Changed and already enabled: pick up the new definition.
        if systemctl try-restart "$unit"; then
            did "restarted ${unit} (unit file changed)"
        else
            err "systemctl try-restart ${unit} failed"
        fi
    fi
done

# --- 4. record ------------------------------------------------------------------
if $DRY_RUN; then
    for pair in "apply.sh:/usr/local/sbin/host-apply" "host-apply.service:/etc/systemd/system/host-apply.service" \
                "host-apply.timer:/etc/systemd/system/host-apply.timer" "host-apply.logrotate:/etc/logrotate.d/host-apply"; do
        f="${TMP}/${SELF_REL}/${pair%%:*}" d="${ROOT}${pair#*:}"
        [[ -f "$f" ]] && ! cmp -s "$f" "$d" && did "would self-update ${d}"
    done
    [[ -f "${TMP}/${NOTIFY_REL}" ]] && ! cmp -s "${TMP}/${NOTIFY_REL}" "${ROOT}/usr/local/lib/host-apply/cron-notify.sh" &&
        did "would self-update ${ROOT}/usr/local/lib/host-apply/cron-notify.sh"
    log "dry run of ${SHA:0:12} done: ${CHANGES} change(s) planned, ${ERRORS} error(s); nothing was changed"
    ((ERRORS == 0)) || exit 1
    exit 0
fi
if ((ERRORS)); then
    log "apply of ${SHA} FAILED: ${ERRORS} error(s), ${CHANGES} change(s) made; not recorded as applied, retried next run"
    exit 1
fi
# --- 5. the runner's own files (take effect from the next run) ---------------
self_update() {
    local src="${TMP}/$1" dest="${ROOT}$2" mode=$3
    [[ -f "$src" ]] || return 0
    [[ -e "$dest" ]] && cmp -s "$src" "$dest" && return 0
    if [[ "$dest" == *.sh || "$dest" == */sbin/* ]] && ! bash -n "$src"; then
        err "self-update: ${1} fails bash -n; ${dest} kept"
        return 0
    fi
    mkdir -p "$(dirname "$dest")"
    if install_file "$src" "$dest" "$mode"; then
        did "self-update: installed ${dest} from ${1}"
        [[ "$dest" == */systemd/system/* ]] && self_reload=true
    else
        err "self-update: install of ${dest} failed"
    fi
}
if ((ERRORS == 0)); then
    self_reload=false
    self_update "${SELF_REL}/apply.sh" /usr/local/sbin/host-apply 0755
    self_update "$NOTIFY_REL" /usr/local/lib/host-apply/cron-notify.sh 0755
    self_update "${SELF_REL}/host-apply.service" /etc/systemd/system/host-apply.service 0644
    self_update "${SELF_REL}/host-apply.timer" /etc/systemd/system/host-apply.timer 0644
    self_update "${SELF_REL}/host-apply.logrotate" /etc/logrotate.d/host-apply 0644
    if $self_reload; then systemctl daemon-reload || err "systemctl daemon-reload failed"; fi
fi
if ((ERRORS)); then
    log "apply of ${SHA} FAILED in the self-update: not recorded as applied, retried next run"
    exit 1
fi

echo "$SHA" > "${LAST_SHA_FILE}.new" && mv -f "${LAST_SHA_FILE}.new" "$LAST_SHA_FILE"
git_c -c advice.detachedHead=false checkout -q --detach --force "$SHA" 2>/dev/null ||
    log "note: could not update the checkout's working tree (the apply itself used git archive)"
log "applied ${SHA}: ${CHANGES} change(s)"
exit 0
