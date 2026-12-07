#!/usr/bin/env bash
# alert-test.sh — prove both alert paths still reach ntfy (topic homelab).
# Sends one test through OpenSearch alerting (a one-off monitor run, same path as a real alert)
# and one through Uptime Kuma's own ntfy provider, then checks both landed in ntfy's message
# cache. Run weekly by the Mac mini's homelab-weekly-check (act.sh alert-test). Reads no secrets
# itself: the token lives in the OpenSearch channel and in Kuma's notification config.
# Exit 0 = both delivered; non-zero = alerting is broken, say so loudly.
set -u
cd "$(dirname "$0")/.." || exit 2
start=$(date +%s)
fail=0

python3 infrastructure/opensearch/config/alerting/wire-ntfy.py --test-only || fail=1

# Uptime Kuma runs in k3s since 2026-12-07 (MCheli/homelab-k8s apps/uptime-kuma); the pod
# can't write /app, so the helper goes to /tmp and finds Kuma's modules through NODE_PATH.
kx() { kubectl -n uptime-kuma exec -i deploy/uptime-kuma -c uptime-kuma -- "$@"; }
kx sh -c 'cat > /tmp/kuma-ntfy.js' < infrastructure/ntfy/kuma-ntfy.js &&
  kx sh -c 'cd /app && NODE_PATH=/app/node_modules node /tmp/kuma-ntfy.js test' </dev/null || fail=1
kx rm -f /tmp/kuma-ntfy.js </dev/null

sleep 2
d=$(mktemp -d); trap 'rm -rf "$d"' EXIT
# ntfy runs in k3s (MCheli/homelab-k8s apps/ntfy); take cache.db with its WAL.
kubectl -n ntfy exec deploy/ntfy -- tar -C /var/lib/ntfy -cf - cache.db $(kubectl -n ntfy exec deploy/ntfy -- ls /var/lib/ntfy | grep -E '^cache\.db-(wal|shm)$') \
  | tar -C "$d" -xf - || { echo "cannot read ntfy cache"; exit 1; }
python3 - "$d/cache.db" "$start" <<'EOF' || fail=1
import sqlite3, sys
c = sqlite3.connect(sys.argv[1]); since = int(sys.argv[2]) - 5
def seen(where):
    return c.execute(f"SELECT count(*) FROM messages WHERE topic='homelab' AND time >= ? AND {where}", (since,)).fetchone()[0]
os_ok = seen("title LIKE '%OpenSearch alert test%'")
kuma_ok = seen("message LIKE '%Uptime Kuma alert test%'")
print(f"ntfy received: opensearch={'yes' if os_ok else 'NO'} uptime-kuma={'yes' if kuma_ok else 'NO'}")
sys.exit(0 if os_ok and kuma_ok else 1)
EOF
[ $fail = 0 ] && echo "ALERT TEST OK" || echo "ALERT TEST FAILED"
exit $fail
