#!/usr/bin/env bash
# Runs ON the server: back up the Cookbook database, bring Cookbook and its public demo onto the
# newest image, verify both. Both run in k3s since 2026-12-07/08 (MCheli/homelab-k8s apps/cookbook
# and apps/cookbook-demo); Argo CD Image Updater picks up new images on its own within ~2 minutes,
# this is the by-hand path with a backup and checks. Migrations run in the entrypoint; the demo
# also reseeds Claudius.
set -euo pipefail
cd ~/83rr-poweredge
STAMP=$(date +%F-%H%M)
mkdir -p ~/cookbook-backups

echo "== backup"
kubectl -n cookbook exec cookbook-db-1 -c postgres -- pg_dump -U postgres cookbook | gzip > ~/cookbook-backups/cookbook-$STAMP.sql.gz
ls -la ~/cookbook-backups/cookbook-$STAMP.sql.gz

echo "== roll out"
scripts/k3s-roll.sh ghcr.io/mcheli/cookbook cookbook cookbook-demo

echo "== pods"
kubectl -n cookbook get pods; kubectl -n cookbook-demo get pods
echo "== log tails"
kubectl -n cookbook logs deploy/cookbook --tail 15 | grep -v "GET /api/health" || true
kubectl -n cookbook-demo logs deploy/cookbook-demo --tail 15 | grep -v "GET /api/health" || true

echo "== public checks"
curl -s -o /dev/null -w "cookbook health %{http_code}\n" https://cookbook.markcheli.com/api/health
curl -s https://cookbook.markcheli.com/api/auth/config; echo
curl -s https://cookbook.markcheli.com/api/recipes | python3 -c 'import json,sys; print("public recipes:", len(json.load(sys.stdin)))'
curl -s -o /dev/null -w "demo health %{http_code}\n" https://cookbook-demo.markcheli.com/api/health
curl -s https://cookbook-demo.markcheli.com/api/auth/config; echo
curl -s -o /dev/null -w "demo write %{http_code} (expect 403)\n" -X POST \
  -H 'Content-Type: application/json' -d '{"name":"x"}' https://cookbook-demo.markcheli.com/api/me/api-keys
