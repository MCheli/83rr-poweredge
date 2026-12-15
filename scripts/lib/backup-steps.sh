# shellcheck shell=bash
# backup-steps.sh: a per-run step record for backup.sh that people and agents
# without access to /home/mcheli can read (Tasks #457). Sourced by backup.sh.
#
# Two outputs, both written by mcheli without root:
#   1. ${BACKUP_STATUS_DIR}/backup-steps.log (default /data/backup-status),
#      directory 0755 and file 0644: one line per step, then one END line per
#      run. Trimmed to the last BACKUP_STEPS_KEEP_LINES lines.
#   2. One OpenSearch doc per run (container_name "backup-run", event_type
#      "backup_run", the same index and NodePort as the success heartbeat):
#      result, exit code, the failed steps and their messages. Needs jq;
#      skipped (with a log line) without it or when OpenSearch is unreachable.
#
# Only the script's own failure messages are recorded (step names, volume and
# namespace names, rsync exit codes), never a command's output: nothing here
# can carry a password or token. Nothing in this file may fail the backup:
# every write is best-effort.
#
# Use (backup.sh):
#   steps_init <mode>            once, before the first step (sets the EXIT trap)
#   step_begin "<name>"          before a step
#   step_end                     after it: ok, or failed with the messages
#                                record_failure added since step_begin
# The EXIT trap writes a step that began and never ended as "aborted" (set -e
# or an exit inside it) and the run's END line, then sends the OpenSearch doc.
# Reads BACKUP_FAILURES and FAILED_ITEMS (backup.sh's failure tracking).

BACKUP_STATUS_DIR="${BACKUP_STATUS_DIR:-/data/backup-status}"
BACKUP_STEPS_LOG="${BACKUP_STATUS_DIR}/backup-steps.log"
BACKUP_STEPS_KEEP_LINES="${BACKUP_STEPS_KEEP_LINES:-5000}"
BACKUP_STEPS_OPENSEARCH="${BACKUP_STEPS_OPENSEARCH:-${OPENSEARCH_URL:-http://192.168.1.179:30162}}"

STEPS_RUN_ID=""
STEPS_MODE=""
STEPS_RUN_START=0
STEP_NAME=""
STEP_START=0
STEP_ITEMS_OFFSET=0
STEPS_FAILED_NAMES=()
STEPS_ERRORS=()

# One line, no tabs or double quotes, at most 300 characters.
_steps_clean() {
    local s="$1"
    s="${s//$'\n'/ }"; s="${s//$'\t'/ }"; s="${s//\"/\'}"
    printf '%s' "${s:0:300}"
}

_steps_write() {
    [[ -n "${STEPS_RUN_ID}" ]] || return 0   # no steps_init (--dry-run): record nothing
    {
        umask 022
        mkdir -p "${BACKUP_STATUS_DIR}" && chmod 0755 "${BACKUP_STATUS_DIR}" &&
            printf '%s run=%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "${STEPS_RUN_ID}" "$1" >> "${BACKUP_STEPS_LOG}" &&
            chmod 0644 "${BACKUP_STEPS_LOG}"
    } 2>/dev/null || true
}

steps_init() {
    STEPS_MODE="$1"
    STEPS_RUN_START=$(date +%s)
    STEPS_RUN_ID=$(date -u +%Y%m%dT%H%M%SZ)
    _steps_write "step=START result=ok mode=${STEPS_MODE} pid=$$"
    trap '_steps_on_exit $?' EXIT
}

step_begin() {
    STEP_NAME="$(_steps_clean "$1")"
    STEP_START=$(date +%s)
    STEP_ITEMS_OFFSET=${#FAILED_ITEMS}
}

# Messages record_failure added since step_begin: each one into STEPS_ERRORS,
# all of them joined with "; " into STEP_ERRORS (no subshell: arrays persist).
STEP_ERRORS=""
_steps_collect_errors() {
    local added="${FAILED_ITEMS:${STEP_ITEMS_OFFSET}}" line out=""
    while IFS= read -r line; do
        line="${line#  - }"
        [[ -n "$line" ]] || continue
        STEPS_ERRORS+=("${STEP_NAME}: $(_steps_clean "$line")")
        out="${out:+${out}; }${line}"
    done <<< "${added}"
    STEP_ERRORS="$(_steps_clean "$out")"
}

# step_end [aborted EXIT_CODE]
step_end() {
    [[ -n "${STEP_NAME}" ]] || return 0
    local secs=$(( $(date +%s) - STEP_START )) errors result=ok extra=""
    _steps_collect_errors
    errors="${STEP_ERRORS}"
    if [[ "${1:-}" == aborted ]]; then
        result=aborted
        extra=" exit=${2:-?}"
        [[ -n "$errors" ]] || errors="the script stopped inside this step (exit ${2:-?}); details only in logs/backup.log"
        STEPS_ERRORS+=("${STEP_NAME}: ${errors}")
    elif [[ -n "$errors" ]]; then
        result=failed
    fi
    [[ "$result" == ok ]] || STEPS_FAILED_NAMES+=("${STEP_NAME}")
    _steps_write "step=\"${STEP_NAME}\" result=${result} secs=${secs}${extra}${errors:+ error=\"${errors}\"}"
    STEP_NAME=""
}

_steps_on_exit() {
    local rc="$1" result=ok failed="" level=INFO msg
    trap - EXIT
    set +e
    [[ -z "${STEP_NAME}" ]] || step_end aborted "$rc"
    if (( ${#STEPS_FAILED_NAMES[@]} > 0 )); then
        failed=$(IFS=','; printf '%s' "${STEPS_FAILED_NAMES[*]}")
    fi
    if [[ "$rc" -ne 0 ]]; then
        result=failed; level=WARNING
    fi
    _steps_write "step=END result=${result} exit=${rc} secs=$(( $(date +%s) - STEPS_RUN_START )) failures=${BACKUP_FAILURES:-0}${failed:+ failed_steps=\"${failed}\"}"
    if [[ -f "${BACKUP_STEPS_LOG}" ]]; then
        local n
        n=$(wc -l < "${BACKUP_STEPS_LOG}" 2>/dev/null || echo 0)
        if (( n > BACKUP_STEPS_KEEP_LINES )); then
            { tail -n "${BACKUP_STEPS_KEEP_LINES}" "${BACKUP_STEPS_LOG}" > "${BACKUP_STEPS_LOG}.tmp" &&
                chmod 0644 "${BACKUP_STEPS_LOG}.tmp" &&
                mv -f "${BACKUP_STEPS_LOG}.tmp" "${BACKUP_STEPS_LOG}"; } 2>/dev/null || true
        fi
    fi
    if [[ "${result}" == ok ]]; then
        msg="83rr-poweredge backup run ok (${STEPS_MODE})"
    else
        msg="83rr-poweredge backup run FAILED (${STEPS_MODE}, exit ${rc})${failed:+: ${failed}}"
    fi
    _steps_send_doc "$rc" "$result" "$level" "$msg"
    exit "$rc"
}

_steps_send_doc() {
    if [[ "${BACKUP_STEPS_OPENSEARCH}" == off ]]; then
        return 0
    fi
    if ! command -v jq >/dev/null 2>&1; then
        echo "[$(date '+%Y-%m-%d %H:%M:%S')] backup-steps: jq not found, run summary not sent to OpenSearch"
        return 0
    fi
    local doc failed_json='[]' errors_json='[]'
    if (( ${#STEPS_FAILED_NAMES[@]} > 0 )); then
        failed_json=$(printf '%s\n' "${STEPS_FAILED_NAMES[@]}" | jq -Rnc '[inputs]' 2>/dev/null) || failed_json='[]'
    fi
    if (( ${#STEPS_ERRORS[@]} > 0 )); then
        errors_json=$(printf '%s\n' "${STEPS_ERRORS[@]}" | jq -Rnc '[inputs]' 2>/dev/null) || errors_json='[]'
    fi
    doc=$(jq -cn \
        --arg ts "$(date -u +%Y-%m-%dT%H:%M:%S.000Z)" --arg run "${STEPS_RUN_ID}" \
        --arg mode "${STEPS_MODE}" --arg result "$2" --arg level "$3" --arg msg "$4" \
        --argjson exit_code "$1" --argjson failures "${BACKUP_FAILURES:-0}" \
        --argjson secs "$(( $(date +%s) - STEPS_RUN_START ))" \
        --argjson failed_steps "${failed_json}" --argjson errors "${errors_json}" \
        '{"@timestamp": $ts, container_name: "backup-run", event_type: "backup_run",
          level: $level, msg: $msg, run_id: $run, mode: $mode, result: $result,
          exit_code: $exit_code, failures: $failures, duration_s: $secs,
          failed_steps: $failed_steps, errors: $errors}' 2>/dev/null) || return 0
    if curl -sf -m 20 -X POST \
        "${BACKUP_STEPS_OPENSEARCH}/logs-homelab-$(date +%Y.%m.%d)/_doc" \
        -H 'Content-Type: application/json' -d "${doc}" >/dev/null 2>&1; then
        echo "[$(date '+%Y-%m-%d %H:%M:%S')] backup-steps: run summary sent to OpenSearch (container_name backup-run)"
    else
        echo "[$(date '+%Y-%m-%d %H:%M:%S')] backup-steps: run summary not sent (OpenSearch unreachable?), non-fatal; ${BACKUP_STEPS_LOG} has it"
    fi
}
