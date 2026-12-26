# Post-Reboot Verification Checklist

**Purpose**: verify the server after a reboot or a power cut (the UPS shuts the R630 down after 5 minutes on battery; Home Assistant wakes it with Wake-on-LAN when mains is back).
**Updated**: December 7, 2026 (k3s; everything runs in the cluster, Docker runs nothing).

## Quick check

```bash
ssh 83rr-poweredge
cd ~/83rr-poweredge
make status        # Argo CD apps not Synced/Healthy, pods not Running, disk, memory
make health        # public URLs, workloads, monitoring endpoints, Prometheus targets
make test          # the full test
```

Give k3s 5-10 minutes after boot: the CloudNativePG clusters, OpenSearch and the game servers start last. A pod can show `CrashLoopBackOff` once while its database comes up; check again before acting.

## 1. Host

- [ ] `uptime && date && df -h / /data /storage && free -h`
- [ ] `/storage` (RAID) mounted: Docker and k3s wait for it (`infrastructure/systemd/docker-wait-storage.conf`); Seafile and Plex mount folders under it
- [ ] NAS mounted: `mount | grep /mnt/nas`; the nightly backup fails without it. If the NAS was off, nothing to do once it is on: `nas-mount-retry.timer` mounts it within about 2 minutes of the NAS answering (`journalctl -t nas-mount-retry`). Since 2026-12-26 a power cut powers the NAS off: Home Assistant wakes it after a short one; after one that emptied the UPS, press its button (`infrastructure/nut/README.md`)
- [ ] UPS back on mains: `upsc ups ups.status` shows `OL`

## 2. k3s and Argo CD

- [ ] `systemctl is-active k3s` → `active`; `kubectl get nodes` → `Ready`
- [ ] `kubectl -n argocd get applications` → every app `Synced` / `Healthy`
- [ ] `kubectl get clusters.postgresql.cnpg.io -A` → every cluster "Cluster in healthy state"
- [ ] `kubectl get pods -A | grep -vE 'Running|Completed'` → only the header
- [ ] Local registry: `curl -s localhost:5000/v2/_catalog` lists nginx-edge (and old tags of the retired homelab-mcp and obsidian-headless images, until they are deleted) (the pods start from containerd's copy anyway; the registry matters when an image was lost)

## 3. Edge and sites

- [ ] `make nginx-test` passes
- [ ] Public URLs: `make health` (or https://status.markcheli.com shows everything up)
- [ ] The edge holds 80/443: `sudo iptables -t nat -S CNI-HOSTPORT-DNAT | grep -E 'dports (80|443)'` (needs root) or simply a 200 from https://www.markcheli.com
- [ ] `docker ps` is empty (a Compose container that starts by itself would take 80/443 from the edge: every Compose service is under the `legacy-k8s-moved` profile, so none should)

## 4. Games and media

- [ ] Minecraft: `nc -vz 192.168.1.179 25565`; `kubectl -n minecraft logs deploy/minecraft --tail=5`
- [ ] ARK: `kubectl -n asa get pods` Ready (it takes a few minutes to bind 7777/udp); Kuma's "ARK Server" push monitor turns green
- [ ] Plex: https://videos.markcheli.com/identity answers 200

## 5. Monitoring and logs

- [ ] Prometheus targets all up (`make health` lists them)
- [ ] Logs arriving: `scripts/logq.sh errors 1` returns (and OpenSearch Dashboards shows today's `logs-homelab-*`)
- [ ] ntfy works: `scripts/alert-test.sh` (one push to the phone)
- [ ] Firewall guards back: `sudo k8s-nodeport-guard --status`, `sudo fail2ban-client status` (needs root)

## 6. Backups

- [ ] The next nightly run (02:00 UTC) succeeds: no ntfy alert, `tail -20 logs/backup.log`
- [ ] If the power cut hit during a backup, run it by hand: `scripts/backup.sh` (as mcheli; it uses its own narrow sudo rule for the NAS mount and rsync)

## If something is wrong

- One app down: `kubectl -n APP describe pod ...`, `make k8s-logs a=APP`, then `make k8s-restart a=APP`.
- Argo CD app OutOfSync after boot: hard refresh (`kubectl -n argocd annotate application APP argocd.argoproj.io/refresh=hard --overwrite`).
- Every site down: `kubectl -n edge get pods`, `make k8s-logs a=edge`; a stuck edge pod blocks its own hostPorts for the next one (delete the old pod).
- k3s itself won't start: `sudo journalctl -u k3s -b` (Mark), and MCheli/homelab-k8s `docs/runbook.md`.
