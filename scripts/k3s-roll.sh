#!/usr/bin/env bash
# Runs ON the server: bring k3s apps onto the newest :latest image now and wait
# until they run it. Argo CD Image Updater does this by itself within ~2
# minutes of a push (it replaced Watchtower for apps in k3s, MCheli/homelab-k8s);
# this is the by-hand path the deploy scripts use.
#
# Usage: scripts/k3s-roll.sh <image> <app> [<app>...]
#   image  ghcr.io/mcheli/<name> (no tag)
#   app    namespace = Deployment name (tasks, tasks-demo, ...)
set -euo pipefail
image="$1"; shift
want=$(docker buildx imagetools inspect "${image}:latest" | awk '/^Digest:/ {print $2; exit}')
[[ -n "$want" ]] || { echo "could not read the digest of ${image}:latest" >&2; exit 1; }
echo "newest ${image}:latest = ${want}"

running() { kubectl -n "$1" get deploy "$1" -o jsonpath='{.spec.template.spec.containers[0].image}'; }
behind=()
for app in "$@"; do
  [[ "$(running "$app")" == "${image}@${want}" ]] && echo "$app: already on it" || behind+=("$app")
done
if (( ${#behind[@]} )); then
  # The controller checks every app on start, so a restart means "now".
  kubectl -n argocd rollout restart deploy/argocd-image-updater-controller >/dev/null
  for app in "${behind[@]}"; do
    for _ in $(seq 1 60); do
      [[ "$(running "$app")" == "${image}@${want}" ]] && break
      sleep 5
    done
    [[ "$(running "$app")" == "${image}@${want}" ]] || { echo "$app: still on $(running "$app") after 5 min" >&2; exit 1; }
    echo "$app: updated, waiting for the rollout"
  done
fi
for app in "$@"; do
  kubectl -n "$app" rollout status "deploy/$app" --timeout=300s
done
