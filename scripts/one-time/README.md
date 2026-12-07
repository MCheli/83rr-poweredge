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
