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
| `k3s-state-backup.timer` / `.service` + `bin/k3s-state-backup` | Daily at 01:45 UTC (`Persistent=true`), before `backup.sh`: a consistent copy of the k3s SQLite datastore (SQLite online backup API, `quick_check`), the server token, `tls.tar` and `secrets.json` (every Secret no controller owns) into `/data/k3s-state-backup` (root:mcheli 0750, files 0640) for the NAS and R2 copies. Root through the root copy of `cron-notify.sh` (ntfy on failure), sandboxed (writes only that folder, the datastore folder for SQLite's `-shm`, and `logs/textfile/`). Never prints a value. DR gap 12, approved by Mark on 2026-12-16. Restore: `docs/BACKUP_RESTORE.md`. `sudo systemctl start k3s-state-backup.service` runs it now. |
| `mnt-critical.automount` / `.mount` | The NAS share `Critical` read-only at `/mnt/critical` (same CIFS login as `/mnt/nas`), mounted on access, so `offsite-backup.sh` can send Home Assistant's newest backups (`ha_backup_home`) off-site. DR gap 2, approved by Mark on 2026-12-16. |

## Safety checks, in order

1. **Nothing new, nothing done.** If `origin/main` is the SHA last applied successfully, the run logs "no changes" and stops before any other step.
2. **History only moves forward.** The new SHA must descend from the last applied one (`git merge-base --is-ancestor`), otherwise the run refuses it.
3. **GitHub must say it's verified.** It sends an unauthenticated `GET https://api.github.com/repos/MCheli/83rr-poweredge/commits/<sha>`. Unless `commit.verification.verified` is `true` (and the returned `sha` matches), it applies nothing. `main`'s ruleset already requires signed commits and PRs; this check makes the server refuse anything else too.
4. **It only touches its own files.** `/var/lib/host-apply/manifest` lists every file host-apply installed. If a file of the same name already exists and isn't in the manifest (for example `/etc/sudoers.d/claude-agent`, `no-mail`, `README`), host-apply leaves it alone and fails the run. When a file leaves the repo, host-apply removes it from the host only if the manifest lists it.
5. **The source is the commit, not the working tree.** The files come from `git archive <sha>`, so the checkout's working tree is never read for the apply.
6. **Done only when everything worked.** If any step fails, the SHA is not recorded and the next run (5 minutes later) tries again. Successful steps stay applied: each step is idempotent.
7. **Self-update.** After a fully successful apply, the runner refreshes its own files (above) from the same SHA. A new `apply.sh` must pass `bash -n` first, so a syntax error can't stop the timer. To change the runner, change this folder by PR. A managed file that only the *new* runner accepts (e.g. a new unit type) must come in a later PR than the runner change: the old runner refuses it, the apply fails, and so the self-update never happens (2026-12-16: `.automount`).

**Trust model.** This makes "a verified commit on `main`" equal to root on the R630, the same as a sudoers file Mark installs by hand. In practice, a commit is verified when it was merged through GitHub (squash merges are signed by GitHub), and `main` only takes PRs (ruleset "main-standard"). The check proves the commit came through GitHub. It doesn't prove who reviewed it.

**Alerts.** The service runs the runner through `cron-notify.sh`, the same wrapper every cron job uses. The first failure sends one ntfy push to topic `homelab` ("cron job failed: host-apply"), and the next success sends "recovered". The token is read (with grep, never sourced) from `/home/mcheli/83rr-poweredge/.env` (`NTFY_PUBLISH_TOKEN`).

## How to make a host change

1. Open a PR that adds, edits or removes a file under `infrastructure/host-apply/managed/`. CI runs shellcheck on the runner and `scripts/test_host_apply.py`.
2. Merge it (`gh-safe-merge MCheli/83rr-poweredge <PR> --squash`).
3. Within about 5 minutes the server applies it. Watch: `sudo tail -f /var/log/host-apply.log`.

Example, a sudoers drop-in:

```bash
cat > infrastructure/host-apply/managed/sudoers.d/my-rule <<'EOF'
# why this rule exists
someuser ALL=(root) NOPASSWD: /usr/bin/some-command --exact-args
EOF
visudo -cf infrastructure/host-apply/managed/sudoers.d/my-rule   # check it locally
```

Moving an existing hand-installed file (for example `claude-weekly-sweep`) under host-apply needs one root step: delete the host copy, then let host-apply install its own. Until then the name clash fails every run, by design.

## How to check it

```bash
systemctl status host-apply.timer                 # active (waiting), next run
sudo tail -n 20 /var/log/host-apply.log          # what each run did, with the SHA
journalctl -u host-apply --since -1h             # the same, plus cron-notify's lines
sudo cat /var/lib/host-apply/last-applied-sha /var/lib/host-apply/manifest
sudo host-apply --dry-run                        # what origin/main would change now
sudo systemctl start host-apply.service          # run now instead of waiting
sudo infrastructure/host-apply/install.sh --check
```

## Install (once, root)

```bash
sudo infrastructure/host-apply/install.sh         # from any checkout of this repo
sudo systemctl start host-apply.service           # first run (or wait for the timer)
```

**Remove:** `sudo systemctl disable --now host-apply.timer`, then delete the files in the table at the top. The files host-apply installed (listed in the manifest) stay on the host until you remove them yourself.
