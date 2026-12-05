# One-Time Setup Scripts

This directory contains scripts that are designed to be run once during initial setup or major infrastructure changes. These scripts should not be run repeatedly.

## Scripts in this directory:

### Disk Management
- **`setup_data_disk.sh`** - Initial setup of second disk for data storage
- **`migrate_docker_to_data_disk.sh`** - Migrate Docker data to the new disk
- **`restart_and_verify_docker.sh`** - Restart services after Docker migration
- **`cleanup_docker_backup.sh`** - Clean up Docker backup directories after migration

### Seafile Upgrade
- **`seafile_conf_migrate.py`**: edits `seahub_settings.py` / `seafile.conf` for one hop of the
  11.0 → 12.0 → 13.0 Docker upgrade (`--step 12`, `--step 13`). It shows a diff with secrets masked and
  writes nothing without `--apply`. With `--apply` it keeps a `<file>.pre-<step>` copy. Idempotent. Run it only
  as part of `docs/seafile-upgrade-2026-11.md`:
  `sudo python3 scripts/one-time/seafile_conf_migrate.py --step 12 [--apply]`

### Host hardening
- **`webmin-disable.sh`** (2026-12-05, `docs/SECURITY_PLAN.md` P0-5): retires Webmin, which nothing in
  this repo uses. `sudo scripts/one-time/webmin-disable.sh` (or `--check`) is read-only (service state,
  listener count, distinct LAN vs non-LAN client addresses in its own log) and changes nothing; `--disable`
  stops and disables the service (reversible with `systemctl enable --now webmin`); `--purge` also removes
  the package.

## Usage Warning

⚠️ **These scripts are for one-time use only!** Running them multiple times could cause issues or data loss.

## Execution Order

If setting up from scratch, run in this order:
1. `setup_data_disk.sh` (with sudo)
2. `migrate_docker_to_data_disk.sh` (with sudo)
3. `restart_and_verify_docker.sh` (with sudo)
4. `cleanup_docker_backup.sh` (with sudo) - only after verifying migration success

## Prerequisites

- All scripts require sudo access
- Docker must be installed and running (except for setup_data_disk.sh)
- Second disk (/dev/sdb) must be available for setup_data_disk.sh