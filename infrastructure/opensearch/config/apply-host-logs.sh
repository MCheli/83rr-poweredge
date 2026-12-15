#!/bin/bash
# apply-host-logs.sh: create or update the OpenSearch index template and ISM
# policy for the host log files Fluent Bit ships into logs-host-* (MCheli/homelab-k8s
# apps/fluent-bit, tag host.*). Idempotent; any account on the server can run it
# (it only talks HTTP to OpenSearch's NodePort, which answers the server).
#
#   infrastructure/opensearch/config/apply-host-logs.sh            # apply
#   infrastructure/opensearch/config/apply-host-logs.sh --check    # show what's live
#
# Run it before Fluent Bit first writes logs-host-*: the template and the ISM
# policy's ism_template only apply to indices created after them.
set -euo pipefail
OS="${OPENSEARCH_URL:-http://192.168.1.179:30162}"
DIR="$(cd "$(dirname "$0")" && pwd)"
POLICY=homelab-host-logs
TEMPLATE=logs-host

if [[ "${1:-}" == "--check" ]]; then
    curl -fsS "${OS}/_index_template/${TEMPLATE}" | jq -c '.index_templates[0].index_template.index_patterns'
    curl -fsS "${OS}/_plugins/_ism/policies/${POLICY}" | jq -c '{id: ._id, version: ._version, patterns: .policy.ism_template}'
    curl -fsS "${OS}/_cat/indices/logs-host-*?h=index,health,docs.count,store.size" || true
    exit 0
fi

echo "index template ${TEMPLATE}:"
curl -fsS -X PUT "${OS}/_index_template/${TEMPLATE}" -H 'Content-Type: application/json' \
    -d @"${DIR}/index_template_logs_host.json"
echo

# ISM: a new policy is a plain PUT; replacing one needs its seq_no and primary_term.
echo "ISM policy ${POLICY}:"
existing=$(curl -sS -o /dev/null -w '%{http_code}' "${OS}/_plugins/_ism/policies/${POLICY}")
if [[ "$existing" == 200 ]]; then
    meta=$(curl -fsS "${OS}/_plugins/_ism/policies/${POLICY}")
    seq=$(jq -r '._seq_no' <<<"$meta")
    term=$(jq -r '._primary_term' <<<"$meta")
    curl -fsS -X PUT "${OS}/_plugins/_ism/policies/${POLICY}?if_seq_no=${seq}&if_primary_term=${term}" \
        -H 'Content-Type: application/json' -d @"${DIR}/ism_policy_logs_host.json"
else
    curl -fsS -X PUT "${OS}/_plugins/_ism/policies/${POLICY}" \
        -H 'Content-Type: application/json' -d @"${DIR}/ism_policy_logs_host.json"
fi
echo
