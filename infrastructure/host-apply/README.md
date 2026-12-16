# host-apply: root-level host changes as reviewed code

`host-apply` lets root-level changes on 83rr-poweredge (sudoers drop-ins,
systemd units, apt packages) be made by merging a PR to this repo's `main`.
The server pulls `main` and applies the change itself, so nobody runs an ad hoc
root script. Approved by Mark on 2026-12-11.

| Piece | On the host |
|---|---|
| `apply.sh` | `/usr/local/sbin/host-apply` (the runner, plain bash) |
| `host-apply.service` / `.timer` | `/etc/systemd/system/`, every 5 minutes (`OnCalendar=*:0/5`, `Persistent=true`) |
| `scripts/cron-notify.sh` | `/usr/local/lib/host-apply/cron-notify.sh` (root-owned copy, the failure alert; managed units may run through it too) |
| `host-apply.logrotate` | `/etc/logrotate.d/host-apply` |
| checkout | `/opt/host-apply` (root-owned clone of the public repo over HTTPS, no token) |
| state | `/var/lib/host-apply/` (`last-applied-sha`, `manifest`, `notify/`), mode 0700 |
| log | `/var/log/host-apply.log` and the journal (`journalctl -u host-apply`) |

## What it manages

Only what is under `managed/` here:

| File | Becomes | Rules |
|---|---|---|
| `managed/sudoers.d/<name>` | `/etc/sudoers.d/<name>`, 0440 root:root | name `[A-Za-z0-9_-]+` (sudo skips names with a dot); `visudo -cf` on the file first, `visudo -c` on the whole config after; a failing file is not installed (or the previous version is put back) |
| `managed/bin/<name>` | `/usr/local/lib/host-apply/bin/<name>`, 0755 root:root | programs the managed units run (installed before the units); name `[A-Za-z0-9_-]+`; a root unit must never run anything from a path `mcheli` can write (such as `~/83rr-poweredge/scripts`), so its program goes here |
| `managed/systemd/<unit>` (`.service`, `.timer`, `.path`, `.socket`, `.target`, `.mount`, `.automount`) | `/etc/systemd/system/<unit>`, 0644 root:root | then `systemctl daemon-reload`; names `host-apply.*` are refused (those come from this folder) |
| `managed/systemd-enable.txt` | `systemctl enable --now` for each unit listed | only units from `managed/systemd/`; a line removed = `disable --now`; a changed unit already enabled gets `try-restart` |
| `managed/packages.txt` | `apt-get install` of the missing ones | install only: removing a line never removes a package |

Dotfiles (`.gitkeep`) are ignored.

## What is managed now

| Item | What it does |
|---|---|
| `smart-health.timer` / `.service` + `bin/smart-health` | Hourly (at :17 and 5 min after boot, `Persistent=true`) read-only SMART check of the R630's 8 disks: the 6 Crucial BX500 (`-d sat`, by-id paths) and the 2 OSSDs behind the H330 virtual disk (`-d megaraid,0/1`). Runs as root through the root copy of `cron-notify.sh`, sandboxed (`ProtectSystem=strict`, `ProtectHome=read-only`; it can write only `logs/textfile/` and `/var/lib/smart-health`). Writes `logs/textfile/smart-health.prom` (`homelab_smart_*`, Grafana rules `hl-smart-*`) and `cron-smart-health.prom` (the weekly report's cron list); exits 1, so `systemctl --failed` shows it and one ntfy push goes out, when a disk fails, can't be read or fewer than 8 are read. Approved by Mark on 2026-12-11. `journalctl -u smart-health`; `sudo systemctl start smart-health.service` runs it now. |
| `k3s-state-backup.timer` / `.service` + `bin/k3s-state-backup` | Daily at 01:45 UTC (`Persistent=true`), before `backup.sh`: a consistent copy of the k3s SQLite datastore (SQLite online backup API, `quick_check`), the server token, `tls.tar` and `secrets.json` (every Secret no controller owns) into `/data/k3s-state-backup` (root:mcheli 0750, files 0640) for the NAS and R2 copies. Root through the root copy of `cron-notify.sh` (ntfy on failure), sandboxed (`ProtectSystem=full`, `ProtectHome=read-only` except `logs/textfile/`). Never prints a value. DR gap 12, approved by Mark on 2026-12-16. Restore: `docs/BACKUP_RESTORE.md`. `sudo systemctl start k3s-state-backup.service` runs it now. |
| `mnt-critical.automount` / `.mount` | The NAS share `Critical` read-only at `/mnt/critical` (same CIFS login as `/mnt/nas`), mounted on access, so `offsite-backup.sh` can send Home Assistant's newest backups (`ha_backup_home`) off-site. DR gap 2, approved by Mark on 2026-12-16. |
| `image-cleanup.timer` / `.service` + `bin/image-cleanup` | Sundays 07:10 UTC (`Persistent=true`): removes unused container images so they stop piling up (Image Updater leaves every replaced digest behind; the kubelet's own image GC only starts at 85 % disk). Docker: stopped containers older than 24 h, images no container uses that are older than 7 days (keep list: `restic/restic`, which the off-site backup runs), build cache older than 7 days, anonymous unused volumes (never a named one: no `--all`), unused networks. k3s containerd (`k3s crictl`): images no container uses (running or exited) and no Pod/Deployment/StatefulSet/DaemonSet/CronJob/Job references; pinned images (pause) and images without a registry digest (imported, can't be pulled again) are always kept; if the cluster can't be listed it removes nothing. The local registry keeps its data in PVC `registry-data`, which nothing here touches. Root through the root copy of `cron-notify.sh` (ntfy on failure); output in the journal (`journalctl -u image-cleanup`, shipped to OpenSearch). Approved by Mark on 2026-12-16 (Tasks #290/#385). `sudo /usr/local/lib/host-apply/bin/image-cleanup --dry-run` lists what it would remove; `sudo systemctl start image-cleanup.service` runs it now. |
| `ghcr-docker-login.timer` / `.service` + `bin/ghcr-docker-login` | Hourly at :23 and 5 min after boot (`Persistent=true`): writes the `ghcr.io` entry of `/home/mcheli/.docker/config.json` (what `sbom-scan.sh` and `k3s-roll.sh` pull and inspect private `ghcr.io/mcheli/*` images with) from the cluster Secret `ghcr-credentials/ghcr-pull`, which External Secrets builds from 1Password (vault Agents, "GitHub token - server image pulls (read:packages)"; homelab-k8s `apps/external-secrets-stores/ghcr-pull.yaml`). Replaces the hand-run `docker login ghcr.io` and the old `repo, write:packages` token (Tasks #297/#299, 2026-12-16): rotate the token in 1Password, never on the host. Reads with root's kubeconfig, but reads and writes the file as `mcheli` (setpriv), only when the entry changed, other keys kept; the token never appears in argv or output (it logs a 12-character sha256 prefix). Root through the root copy of `cron-notify.sh` (ntfy on failure), sandboxed (`ProtectSystem=strict`, `ProtectHome=read-only` except `~/.docker` and `logs/textfile/`). `sudo systemctl start ghcr-docker-login.service` runs it now; `journalctl -u ghcr-docker-login`. |
| `sudoers.d/claude-agent` + `claude-agent-account.service` + `bin/claude-agent-account` | The agent login `claude-agent` (k3s agent pods, `ssh r630`) with **full passwordless sudo**, kept by Mark's decision on 2026-12-16 (Tasks #436/#448); set up by hand on 2026-12-11 and moved here so it survives a rebuild. The sudoers file is `claude-agent ALL=(ALL) NOPASSWD:ALL` plus a log of every command in `/var/log/sudo-claude-agent.log`. The oneshot service (at boot and when its unit changes) makes sure the user exists with its own group, a locked password (key login only), the `docker` group and the agent pods' public key in `authorized_keys`; it only adds, never removes. A change to the program alone runs at the next boot or with `sudo systemctl restart claude-agent-account`. |
