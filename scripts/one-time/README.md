# One-Time Scripts

Scripts run once for a specific change. They are not part of routine operation and need root.
(The 2026 data-disk setup and Docker-to-data-disk migration scripts were removed after the k3s move;
git history has them.)

### Seafile Upgrade
- **`seafile_conf_migrate.py`**: edits `seahub_settings.py` / `seafile.conf` for one hop of the
  11.0 → 12.0 → 13.0 upgrade (`--step 12`, `--step 13`; both done in November 2026). It shows a diff with
  secrets masked and writes nothing without `--apply`. With `--apply` it keeps a `<file>.pre-<step>` copy.
  Idempotent. Kept for reference with `docs/seafile-upgrade-2026-11.md`.

### Host hardening
- **`webmin-disable.sh`** (2026-12-05, `docs/SECURITY_PLAN.md` P0-5): retires Webmin, which nothing in
  this repo uses. `sudo scripts/one-time/webmin-disable.sh` (or `--check`) is read-only (service state,
  listener count, distinct LAN vs non-LAN client addresses in its own log) and changes nothing; `--disable`
  stops and disables the service (reversible with `systemctl enable --now webmin`); `--purge` also removes
  the package.

### Root batch for Mark (2026-12-11)
- **`mark-sudo-batch-2026-12-11.sh`**: the root-only steps from the 2026-12-11 agent follow-up list, as one run.
  `sudo scripts/one-time/mark-sudo-batch-2026-12-11.sh --dry-run` prints what it would do and changes nothing;
  without the flag it does it. Each step is idempotent, a failing step doesn't stop the others, and a summary
  closes the run (exit code non-zero if a step failed):
  (a) `apt-get install --only-upgrade fwupd linux-firmware` (held back), then says whether a reboot is needed
  (it never reboots); (b) retires Webmin with `webmin-disable.sh --purge` (the ufw rule for 10000/tcp is only
  reported); (c) installs `infrastructure/sudoers/claude-weekly-sweep` (adds read-only `smartctl --scan` /
  `-H -A` to the weekly check's apt-get and ufw rules, Tasks #268; `visudo -cf` first, `visudo -c` after, the
  old file kept as `/root/claude-weekly-sweep.pre-2026-12-11`); (d) `multicast dns register = no` in
  `smb.conf` and an smbd restart (avahi's legacy-unicast warnings, Tasks #264; `infrastructure/samba/README.md`).
