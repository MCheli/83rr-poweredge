#!/usr/bin/env bash
# Runs ON the server: back up the Tasks database, bring Tasks and its public demo onto the newest
# image, verify both. Both run in k3s since 2026-12-07/08 (MCheli/homelab-k8s apps/tasks and
# apps/tasks-demo); Argo CD Image Updater picks up new images on its own within ~2 minutes, this is
# the by-hand path with a backup and checks. Migrations run in the entrypoint; the demo also
# reseeds Claudius.
set -euo pipefail
cd ~/83rr-poweredge
STAMP=$(date +%F-%H%M)
mkdir -p ~/tasks-backups

echo "== backup"
kubectl -n tasks exec tasks-db-1 -c postgres -- pg_dump -U postgres tasks | gzip > ~/tasks-backups/tasks-$STAMP.sql.gz
ls -la ~/tasks-backups/tasks-$STAMP.sql.gz

echo "== roll out"
scripts/k3s-roll.sh ghcr.io/mcheli/tasks tasks tasks-demo

echo "== pods"
kubectl -n tasks get pods; kubectl -n tasks-demo get pods
echo "== log tails"
kubectl -n tasks logs deploy/tasks --tail 15 | grep -v "GET /api/health" || true
kubectl -n tasks-demo logs deploy/tasks-demo --tail 15 | grep -v "GET /api/health" || true

echo "== public checks"
curl -s -o /dev/null -w "tasks health %{http_code}\n" https://tasks.markcheli.com/api/health
curl -s https://tasks.markcheli.com/api/auth/config; echo
curl -s -o /dev/null -w "demo health %{http_code}\n" https://tasks-demo.markcheli.com/api/health
curl -s https://tasks-demo.markcheli.com/api/auth/config; echo
curl -s -o /dev/null -w "demo write %{http_code} (expect 403)\n" -X POST \
  -H 'Content-Type: application/json' -d '{"name":"x"}' https://tasks-demo.markcheli.com/api/api-keys
