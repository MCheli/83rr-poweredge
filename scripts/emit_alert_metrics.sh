#!/bin/bash
# emit_alert_metrics.sh — host facts Prometheus can't scrape itself, written
# as node-exporter textfile metrics for the Grafana alert rules
# (docs/OBSERVABILITY.md#alerting):
#
#   homelab_cert_not_after_timestamp_seconds{cert}   every ssl_certificate that
#       nginx's production.conf serves (file in infrastructure/nginx/certs),
#       plus cert="nas.ops.markcheli.com": what the NAS's DSM serves on 443, read
#       live (loaded by nas-dsm-cert-deploy.py, agent task #551)
#   homelab_cert_probe_last_success_timestamp_seconds{cert}   when that live
#       read last worked (the expiry above is the last value read)
#   homelab_ups_up                       1 = upsc answered for ups@localhost
#   homelab_ups_on_battery               1 = ups.status has OB
#   homelab_ups_low_battery              1 = ups.status has LB
#   homelab_ups_battery_charge_percent   battery.charge
#   homelab_ups_battery_runtime_seconds  battery.runtime
#   homelab_ups_load_percent             ups.load
#
# Output: logs/textfile/homelab-alerts.prom (atomic rename). The Grafana rule
# "alert metrics stale" fires if this file stops being refreshed.
# Read-only: no secrets, no sudo (upsc needs no login; the NAS probe only reads
# the certificate the NAS serves).
#
# Schedule via cron every minute (wrapped by cron-notify.sh):
#   * * * * * /home/mcheli/83rr-poweredge/scripts/cron-notify.sh alert-metrics \
#     /home/mcheli/83rr-poweredge/scripts/emit_alert_metrics.sh \
#     >> /home/mcheli/83rr-poweredge/logs/alert_metrics.log 2>&1

set -uo pipefail

PROJECT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
TEXTFILE_DIR="${TEXTFILE_DIR:-${PROJECT_DIR}/logs/textfile}"
NGINX_CONF="${PROJECT_DIR}/infrastructure/nginx/conf.d/production.conf"
CERT_DIR="${PROJECT_DIR}/infrastructure/nginx/certs"
UPS="${UPS:-ups@localhost}"
# The NAS's certificate: probed at most every NAS_CERT_INTERVAL seconds, at most
# NAS_CERT_TIMEOUT seconds each (DNS included); the cache keeps the last value
# read, so a NAS that is down or slow neither delays this script much nor hides
# a coming expiry. Cache line: <notAfter> <last success> <last attempt>.
NAS_CERT_HOST="${NAS_CERT_HOST:-nas.ops.markcheli.com}"        # SNI and label
NAS_CERT_CONNECT="${NAS_CERT_CONNECT:-${NAS_CERT_HOST}:443}"    # address:port
NAS_CERT_INTERVAL="${NAS_CERT_INTERVAL:-300}"
NAS_CERT_TIMEOUT="${NAS_CERT_TIMEOUT:-5}"
NAS_CERT_CACHE="${TEXTFILE_DIR}/nas-cert.cache"
OUT="${TEXTFILE_DIR}/homelab-alerts.prom"

[[ -d "$TEXTFILE_DIR" ]] || { echo "no textfile dir ${TEXTFILE_DIR}" >&2; exit 1; }
tmp=$(mktemp "${TEXTFILE_DIR}/.homelab-alerts.XXXXXX") || exit 1
trap 'rm -f "$tmp"' EXIT

{
    echo "# HELP homelab_cert_not_after_timestamp_seconds Expiry (notAfter) of a certificate nginx (or the NAS) serves."
    echo "# TYPE homelab_cert_not_after_timestamp_seconds gauge"
    # /etc/nginx/certs/<name>.crt in the container = infrastructure/nginx/certs/<name>.crt here
    # shellcheck disable=SC2013  # file names, no spaces
    for name in $(sed -n 's#^[[:space:]]*ssl_certificate[[:space:]]\+/etc/nginx/certs/\([^;[:space:]]*\);.*#\1#p' "$NGINX_CONF" | sort -u); do
        f="${CERT_DIR}/${name}"
        end=$(openssl x509 -noout -enddate -in "$f" 2>/dev/null | cut -d= -f2-) || continue
        [[ -n "$end" ]] || continue
        ts=$(date -d "$end" +%s 2>/dev/null) || continue
        echo "homelab_cert_not_after_timestamp_seconds{cert=\"${name}\"} ${ts}"
    done

    nas_end="" nas_ok="" nas_try=0
    [[ -f "$NAS_CERT_CACHE" ]] && read -r nas_end nas_ok nas_try < "$NAS_CERT_CACHE"
    now=$(date +%s)
    if [[ ! "$nas_try" =~ ^[0-9]+$ ]] || (( now - nas_try >= NAS_CERT_INTERVAL )); then
        nas_try=$now
        end=$(timeout "$NAS_CERT_TIMEOUT" openssl s_client -connect "$NAS_CERT_CONNECT" \
                  -servername "$NAS_CERT_HOST" </dev/null 2>/dev/null \
              | openssl x509 -noout -enddate 2>/dev/null | cut -d= -f2-)
        if [[ -n "$end" ]] && ts=$(date -d "$end" +%s 2>/dev/null); then
            nas_end=$ts nas_ok=$now
        fi
        printf '%s %s %s\n' "${nas_end:--}" "${nas_ok:--}" "$nas_try" > "${NAS_CERT_CACHE}.tmp" \
            && command mv -f "${NAS_CERT_CACHE}.tmp" "$NAS_CERT_CACHE"
    fi
    if [[ "$nas_end" =~ ^[0-9]+$ ]]; then
        echo "homelab_cert_not_after_timestamp_seconds{cert=\"${NAS_CERT_HOST}\"} ${nas_end}"
    fi
    if [[ "$nas_ok" =~ ^[0-9]+$ ]]; then
        echo "# HELP homelab_cert_probe_last_success_timestamp_seconds When a live certificate read last worked."
        echo "# TYPE homelab_cert_probe_last_success_timestamp_seconds gauge"
        echo "homelab_cert_probe_last_success_timestamp_seconds{cert=\"${NAS_CERT_HOST}\"} ${nas_ok}"
    fi

    ups=$(upsc "$UPS" 2>/dev/null)
    up=0; [[ -n "$ups" ]] && up=1
    val() { awk -F': ' -v k="$1" '$1 == k {print $2; exit}' <<<"$ups"; }
    status=$(val ups.status)
    ob=0; [[ " $status " == *" OB "* ]] && ob=1
    lb=0; [[ " $status " == *" LB "* ]] && lb=1
    echo "# HELP homelab_ups_up 1 if upsc answered for the UPS."
    echo "# TYPE homelab_ups_up gauge"
    echo "homelab_ups_up ${up}"
    if [[ $up -eq 1 ]]; then
        echo "# HELP homelab_ups_on_battery 1 if the UPS runs on battery (ups.status OB)."
        echo "# TYPE homelab_ups_on_battery gauge"
        echo "homelab_ups_on_battery ${ob}"
        echo "# HELP homelab_ups_low_battery 1 if the UPS reports low battery (ups.status LB)."
        echo "# TYPE homelab_ups_low_battery gauge"
        echo "homelab_ups_low_battery ${lb}"
        for pair in battery.charge:homelab_ups_battery_charge_percent \
                    battery.runtime:homelab_ups_battery_runtime_seconds \
                    ups.load:homelab_ups_load_percent; do
            v=$(val "${pair%%:*}")
            [[ "$v" =~ ^[0-9.]+$ ]] || continue
            echo "# HELP ${pair#*:} NUT ${pair%%:*} of ${UPS}."
            echo "# TYPE ${pair#*:} gauge"
            echo "${pair#*:} ${v}"
        done
    fi
} > "$tmp"

chmod 644 "$tmp"
command mv -f "$tmp" "$OUT"
trap - EXIT
