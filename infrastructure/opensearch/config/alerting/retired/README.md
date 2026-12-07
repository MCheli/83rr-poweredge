# Retired monitors

Monitor definitions removed from OpenSearch, kept here so they can be restored.
`apply-monitors.py` only reads `../monitors/*.json`, so nothing in this folder is
applied.

| Monitor | Retired | Why | Replaced by |
|---|---|---|---|
| `watchtower-update-failure` | 2026-12-07 | Watchtower retired in phase 8 of the k3s move: every `ghcr.io/mcheli/*` app runs in k3s and Argo CD Image Updater deploys new images (its own errors show in `argocd-image-updater-controller`'s log; a pod that fails after an update alerts through `hl-pod-restarting` / `hl-pod-not-ready`). | Argo CD Image Updater + the Grafana pod rules |
| `host-disk-pressure` | 2026-12-04 | Root disk was alerted twice since 2026-11-25. This monitor read the `metric` documents of the `emit_host_metrics.sh` cron stopgap (both retired; the script is in `scripts/archive/`). | Grafana rules `hl-disk-85` / `hl-disk-95` (`infrastructure/monitoring/grafana/provisioning/alerting/rules.yaml`), which also cover `/data`, `/storage` and `/mnt/nas` |

The live definition as exported before deletion (with its OpenSearch id) is on
the server in `~/backups/opensearch-monitors/`.

**Restore:** move the JSON back to `../monitors/`, run `apply-monitors.py`, and
put the `host-metrics` line back into `infrastructure/cron/crontab` with
`scripts/archive/emit_host_metrics.sh` moved back to `scripts/` (the monitor
has no data without it).
