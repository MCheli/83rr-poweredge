# sshd drop-in

sshd settings the host keeps beyond Ubuntu's defaults, as one drop-in file.
The main `/etc/ssh/sshd_config` stays the distribution's file.

| File | On the host | Setting | Why |
|---|---|---|---|
| `10-hardening.conf` | `/etc/ssh/sshd_config.d/10-hardening.conf` (0644 root:root) | `X11Forwarding no` | Nobody runs X11 programs on the server; Ubuntu's default is `yes`. |

Ubuntu's `sshd_config` includes `sshd_config.d/*.conf` before its own
settings and sshd keeps the first value it reads, so the drop-in wins.

## Install (root)

```bash
sudo infrastructure/sshd/install.sh           # install, sshd -t, reload
sudo infrastructure/sshd/install.sh --check   # status only
```

The script installs the file, runs `sshd -t` on the whole configuration and
puts the previous state back if that fails; only then does it reload `ssh`.
A reload keeps open sessions. Keep a second session open while you run it.

Check afterwards: `sudo sshd -T | grep -i x11forwarding` → `x11forwarding no`.

Add further settings to the same file by PR, then run the script again.
