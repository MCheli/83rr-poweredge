# Grafana provisioning: rollback copy

Grafana runs in k3s since 2026-12-07. Its live provisioning (datasource,
dashboards, alert rules, contact points, notification policy) is in
MCheli/homelab-k8s `apps/grafana/` and is applied by Argo CD; change it there.

These files are what the Compose `grafana` service (profile
`legacy-k8s-moved`, rollback only) would load. They differ from the live
copies only in the addresses: here Prometheus is the NodePort
`http://192.168.1.179:30160` and ntfy `http://192.168.1.179:30105`; in k3s both
are in-cluster names.
