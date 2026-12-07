#!/bin/bash
# k8s-image.sh — build one of the images the server builds itself and push it
# to the local registry that k3s pulls from (MCheli/homelab-k8s apps/registry,
# 127.0.0.1:5000; task #292). Runs on the server as mcheli: Docker builds and
# pushes, no sudo, no cost.
#
#   scripts/k8s-image.sh homelab-mcp         # infrastructure/homelab-mcp
#   scripts/k8s-image.sh obsidian-headless   # infrastructure/ai-context/Dockerfile.obsidian-headless
#   scripts/k8s-image.sh nginx-edge          # infrastructure/nginx/Dockerfile.edge
#   make k8s-image i=<name>                  # same thing
#
# The tag is the first 12 characters of the Docker image id, so an unchanged
# build gives the same tag. Afterwards set `newTag` for the image in homelab-k8s
# (apps/homelab-mcp, apps/obsidian-sync or apps/edge kustomization.yaml) by PR;
# Argo CD rolls the pod. Rebuild after a base-image CVE the same way
# (PULL=1 refreshes the base image first).
set -euo pipefail
cd "$(dirname "$0")/.."
REG=localhost:5000

case "${1:-}" in
    homelab-mcp)       ctx=infrastructure/homelab-mcp; file=$ctx/Dockerfile; app=apps/homelab-mcp ;;
    obsidian-headless) ctx=infrastructure/ai-context; file=$ctx/Dockerfile.obsidian-headless; app=apps/obsidian-sync ;;
    nginx-edge)        ctx=infrastructure/nginx; file=$ctx/Dockerfile.edge; app=apps/edge ;;
    *) sed -n '2,17p' "$0"; exit 2 ;;
esac
name=$1

curl -sf -m 5 "http://$REG/v2/" >/dev/null || { echo "registry not answering on $REG (kubectl -n registry get pods)"; exit 1; }
docker build -q ${PULL:+--pull} -f "$file" -t "$name:local" "$ctx" >/dev/null
id=$(docker image inspect "$name:local" -f '{{.Id}}' | cut -c8-19)
docker tag "$name:local" "$REG/$name:$id"
docker push -q "$REG/$name:$id" >/dev/null
curl -sf -m 5 "http://$REG/v2/$name/tags/list" | grep -q "\"$id\"" || { echo "push not visible in the registry"; exit 1; }
echo "$REG/$name:$id pushed; set newTag: \"$id\" for $name in homelab-k8s $app/kustomization.yaml"
