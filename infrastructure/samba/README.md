# Samba (host config)

Samba serves two shares on 83rr-poweredge, `storage` (`/storage/share`) and
`media` (`/storage/media`), to `mcheli` only. Its config is
`/etc/samba/smb.conf` and is not kept in this repo. This file records the
changes made to it on purpose.

## No mDNS advertisement (`multicast dns register = no`, 2026-12-11)

**Why:** smbd registers `_smb._tcp` and `_device-info._tcp` (`model=MacSamba`)
with avahi. A device on the LAN asks for them once a minute with a legacy
unicast mDNS query (source port not 5353). The answer, with the SRV, TXT, A
and AAAA records, does not fit in a legacy unicast packet, so avahi logs one
`Record [...] not fitting in legacy unicast packet, dropping.` warning per
record. That came to ~64,000 warnings a week (1,440 a day for each of 8
records; Tasks #264). PR #100 already removed NUT's `_nut._tcp`
advertisement for the same reason.

**Change:** `multicast dns register = no` in `[global]`. smbd then stops
registering those two services with avahi. avahi keeps publishing the host
name (`83rr-poweredge.local`), so `smb://83rr-poweredge.local` and
`smb://192.168.1.179` still work.

**What is lost:** the server no longer shows up by itself in Finder's sidebar
under "Network". Connect with Finder → Go → Connect to Server
(`smb://192.168.1.179`) and save it as a favourite. Nothing in this repo uses
the advertisement: the NAS backup goes the other way, from this host to the NAS
over CIFS.

**Applied by** `scripts/one-time/mark-sudo-batch-2026-12-11.sh`, step (d). The
step keeps `/etc/samba/smb.conf.pre-2026-12-11`, checks the result with
`testparm -s` and restarts smbd. Open SMB sessions reconnect after a few
seconds.

**Verify:**
- `testparm -s --parameter-name="multicast dns register"` prints `No`.
- After an hour, `journalctl -u avahi-daemon --since -1h | grep -c "legacy unicast"`
  prints `0`.

**Roll back:** remove the line from `[global]` (or copy the `.pre-2026-12-11`
file back), then `sudo systemctl restart smbd`.

**Known oddity, not changed:** `smb.conf` ends with an indented second copy of
the `[storage]` and `[media]` sections and a stray `EOF` line, left over from a
heredoc. testparm accepts it (the later definitions win). Tidy it up when
the file is next edited by hand.
