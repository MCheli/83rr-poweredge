# shellcheck shell=bash
# k3s-volumes.sh: the stateful k3s PVCs the backups copy, as namespace/pvc.
# Sourced by scripts/backup.sh (mirrors each to the NAS as
# latest/k3s-volumes/<namespace>_<pvc>/) and scripts/offsite-backup.sh (reads
# them straight from /data/k3s/storage when the NAS is missing). Add every new
# PVC that holds state here (CLAUDE.md "ALWAYS" 5).
# shellcheck disable=SC2034  # used by the scripts that source this file
K3S_VOLUMES=(
    "ntfy/ntfy-data"                 # ntfy users, access rules, tokens (user.db), message cache
    "deptrack/deptrack-data"         # Dependency-Track KEK keyset (decrypts the secrets in its DB)
    "knowledge/knowledge-data"       # Knowledge app.sqlite (users, grants, API keys, layouts); index.sqlite regenerable
    # homelab-mcp/homelab-mcp-data left with homelab-mcp's retirement (MCP split,
    # Tasks #315); its last mirror stays in k3s-volumes/ until Tasks #290.
    # Observability (phase 6, 2026-12-07), mirrored live as the Compose volumes were:
    "prometheus/prometheus-data"     # 30-day TSDB
    "grafana/grafana-data"           # grafana.db (users, alert state, silences, annotations)
    # Media and games (phase 7, 2026-12-07), mirrored live as the Compose volumes were:
    "minecraft/minecraft-data"       # the Minecraft world, server config, plugins
    "asa/asa-data"                   # ARK: server-files (install + ShooterGame/Saved) and steam*; Proton prefix excluded
    "plex/plex-config"               # Plex database, preferences, metadata (off-site too, minus caches)
    # Not here, as before the move: opensearch/opensearch-data (90 days of logs;
    # monitors, template, pipeline and ISM policy are in the repo).
    # Phase 4 (2026-12-08):
    "energy-monitor/energy-monitor-data"  # panel.log + UI snapshots (was the energy_monitor_data volume)
    "uptime-kuma/uptime-kuma-data"   # kuma.db: monitors, notifications, status page (SQLite)
    # Per-app MCP split (2026-12-08, Tasks #315):
    "session-dispatch/session-dispatch-data"  # Session dispatch connector OAuth store (oauth.db, SQLite; hashed tokens)
    "imessage-mcp/imessage-mcp-data"          # iMessage connector OAuth store (oauth.db, SQLite; hashed tokens)
    # 83rr control (2026-12-07):
    "control-page/control-actions-data"       # control-actions audit log (audit.db, SQLite) + replay-guard nonces
    "control-page/control-page-history"       # control page history: alerts, deploys, restarts beyond ntfy's 72 h (SQLite)
)
