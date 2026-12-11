# Host sudoers drop-ins

Plain files for `/etc/sudoers.d/` on 83rr-poweredge, installed by
`install.sh` (each one checked with `visudo -cf` first, then `visudo -c` on the
whole configuration; a file that breaks it is removed again). Drop-ins that
belong to one component stay with it (`infrastructure/nut/`,
`infrastructure/fail2ban/`).

| File | Installed as | Why |
|---|---|---|
| `no-mail` | `/etc/sudoers.d/no-mail` | Ubuntu's `/etc/sudoers` sets `mail_badpass`, so each refused `sudo -n` (the Mac mini's checks probe with `sudo -n true`) ran sendmail, and postfix, which has no `main.cf` here, logged `postfix/sendmail: fatal: open /etc/postfix/main.cf` to the journal every time. The denials themselves are still logged by sudo. |
| `claude-weekly-sweep` | `/etc/sudoers.d/claude-weekly-sweep` | The weekly homelab check (Mac mini over ssh): `apt-get update` / `-y upgrade`, `ufw status [verbose]`, and since 2026-12-11 read-only `smartctl --scan` / `smartctl -H -A [-d sat|-d megaraid,N] /dev/sd[a-z]` (Tasks #268). Installed by `scripts/one-time/mark-sudo-batch-2026-12-11.sh` step (c), not by `install.sh`. |

```bash
sudo infrastructure/sudoers/install.sh           # install / refresh
sudo infrastructure/sudoers/install.sh --check   # status only
```

**Verify:** `sudo -n true` as `mcheli` (refused) and then
`journalctl --since -1min | grep -c postfix/sendmail` → `0`.

**Roll back:** `sudo rm /etc/sudoers.d/no-mail`.
