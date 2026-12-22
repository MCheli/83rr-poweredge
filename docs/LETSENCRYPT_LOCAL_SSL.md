# Let's Encrypt certificates (`*.ops`, `status` and the NAS)

How the edge's Let's Encrypt certificates, and the NAS's DSM certificate, are
issued and renewed today (k3s edge, Cloudflare DNS). The public sites don't use Let's Encrypt: they use the
Cloudflare Origin certificate `wildcard-markcheli` (valid to 2040, renewed by
hand, see CLAUDE.md "Certificates").

## What is issued

| Certificate (edge TLS Secret) | Names | Used by |
|---|---|---|
| `letsencrypt-ops-markcheli` | `*.ops.markcheli.com`, `ops.markcheli.com` | every LAN-only `*.ops` vhost |
| `letsencrypt-status` | `status.markcheli.com` | the status page (LAN clients resolve it to the origin and would otherwise see the Origin CA, which browsers don't trust) |
| (lineage `nas.ops.markcheli.com`, no edge Secret) | `nas.ops.markcheli.com` | the Synology NAS's DSM (443/5001, Log Center's log receiving), loaded over the DSM API: see "NAS certificate" below |

All are 90-day certificates from Let's Encrypt, validated with the **DNS-01
challenge through the Cloudflare API** (DNS for `markcheli.com` is on
Cloudflare), so the LAN-only names never need to be reachable from the
internet.

## How renewal works

1. **cron** (`infrastructure/cron/crontab`, user `mcheli`, 03:00 UTC daily):
   `scripts/cron-notify.sh letsencrypt-renew scripts/renew-letsencrypt-certs.sh`,
   output appended to `~/letsencrypt/logs/renewal.log`.
2. **`scripts/renew-letsencrypt-certs.sh`** runs `certbot renew` with the
   `dns-cloudflare` plugin, the Cloudflare credentials in
   `~/.secrets/cloudflare.ini` (never in git) and certbot's directories under
   `~/letsencrypt/{config,work,logs}` (no root needed). certbot only renews a
   certificate within 30 days of expiry; other runs are no-ops.
3. The script copies the live certificates to
   `infrastructure/nginx/certs/letsencrypt-{ops-markcheli,status}.{crt,key}`
   (gitignored) and refreshes the edge's TLS Secrets of the same names
   (`kubectl -n edge create secret tls ... --dry-run=client -o yaml | kubectl apply -f -`).
4. The edge pod (homelab-k8s `apps/edge/deployment.yaml`) mounts the Secrets;
   its `reloader` sidecar runs `nginx -t` and reloads nginx when they change
   (a certificate that fails the test is refused and logged `RELOAD REFUSED`).
5. If the Docker nginx runs (a Compose rollback, Tasks #290), the script
   also tests and reloads it.
6. Last, if the lineage `nas.ops.markcheli.com` exists,
   `scripts/nas-dsm-cert-deploy.py` loads it into the NAS (below).

`certbot renew` renews every lineage in the config dir; if one fails, the
script still copies and loads the others, then exits 1. A NAS step failure
likewise never stops the edge's certificates, but fails the run.

## Alerts

- A failing run exits non-zero: `cron-notify.sh` pushes it to ntfy, and the
  script posts one `letsencrypt-renew` / `renew_failed` doc whose `msg` names
  the failed step (certbot, the NAS deploy's own failure line, or the step that
  stopped the script); the OpenSearch monitor `letsencrypt-renew-failed` puts
  that line first in its push. Monitor changes reach OpenSearch only through
  `infrastructure/opensearch/config/alerting/apply-monitors.py` (dry run first).
- Grafana rule `hl-cert-expiry` alerts when a certificate has under 14 days
  left (a renewal that silently stopped). For the NAS it reads what the NAS
  really serves (`emit_alert_metrics.sh`, `cert="nas.ops.markcheli.com"`, read
  live at most every 5 minutes, last value kept while the NAS is unreachable),
  so it also catches a certificate DSM or someone else swapped in.

## Checks

```bash
# What the edge serves (from the server or the LAN)
echo | openssl s_client -connect 192.168.1.179:443 -servername server.ops.markcheli.com 2>/dev/null \
  | openssl x509 -noout -issuer -enddate -ext subjectAltName
echo | openssl s_client -connect 192.168.1.179:443 -servername status.markcheli.com 2>/dev/null \
  | openssl x509 -noout -issuer -enddate

# The Secrets exist (never print their data)
kubectl -n edge get secret letsencrypt-ops-markcheli letsencrypt-status

# The last renewal runs (as mcheli)
tail -n 50 ~/letsencrypt/logs/renewal.log
make k8s-logs a=edge d=nginx    # container "reloader": reloads / RELOAD REFUSED
```

## Issuing a new certificate

Adding a name (another single-name certificate like `status`) is a one-off
`certbot certonly` as `mcheli` with the same plugin and directories, then a
copy/Secret step in `renew-letsencrypt-certs.sh` and the Secret mounted in the
edge Deployment (PR to homelab-k8s):

```bash
certbot certonly --dns-cloudflare \
  --dns-cloudflare-credentials ~/.secrets/cloudflare.ini \
  --config-dir ~/letsencrypt/config --work-dir ~/letsencrypt/work --logs-dir ~/letsencrypt/logs \
  -d '<name>.markcheli.com'
```

New `*.ops` hostnames need no new certificate: the wildcard covers them (add a
DNS-only record pointing at the LAN IP with `scripts/cloudflare_dns_manager.py
create` and the vhost with `allow 192.168.1.0/24; deny all;`).

## NAS certificate (`nas.ops.markcheli.com`, since 2026-12)

The NAS (192.168.1.201, DSM 7.4) serves `nas.ops.markcheli.com` (DNS-only
record to the LAN address) on 443 and 5001. DSM's own Let's Encrypt renewal
only does HTTP-01, which can't reach a LAN-only name, and the acme.sh task that
renewed it from the NAS (DSM Task Scheduler "ACME Cert Renewal", root) stopped
after the DSM 7.4 upgrade (last certificate Oct 1 2026; agent task #551). Mark
agreed on 2026-12-22 that the server takes it over, and at his word ("Turn it
off") the DSM task was **disabled** the same day (15:00 UTC): only its Enabled
flag, through `SYNO.Core.TaskScheduler` `set_enable` v2 (the call DSM's own task
list sends). Name, owner, schedule and script are unchanged, it wasn't run or
deleted, and it can be switched back on in DSM > Control Panel > Task Scheduler
(tick Enabled, Save). DSM still lists a computed "next run" for it.

- **Issue** (once, as `mcheli`; a dry run first goes to staging and saves nothing):

  ```bash
  ~/83rr-poweredge/venv/bin/certbot certonly --dns-cloudflare \
    --dns-cloudflare-credentials ~/.secrets/cloudflare.ini --dns-cloudflare-propagation-seconds 30 \
    --key-type ecdsa --cert-name nas.ops.markcheli.com -d nas.ops.markcheli.com \
    --config-dir ~/letsencrypt/config --work-dir ~/letsencrypt/work --logs-dir ~/letsencrypt/logs
  ```

  From then on `certbot renew` (03:00 UTC) renews it with the others.
- **Load**: `scripts/nas-dsm-cert-deploy.py` (scripts/README.md #32), run last
  by the renewal script every night. It compares the fingerprint the NAS serves
  on 443 and 5001 with the lineage's and only logs in to DSM when they differ:
  then it imports key, certificate and intermediate over the existing DSM entry
  described `nas.ops.markcheli.com` (same id, so the services bound to it stay:
  DSM Desktop, the FQDN, Log Center's log receiving; `as_default` kept), waits
  until both ports serve the new certificate and checks the entry kept its id,
  default flag and services. DSM restarts its web server on import (a few
  seconds); that happens about every 60 days.
- **Login**: DSM user `claude-agent` (1Password Agents "Synology NAS - agent
  login (logs and settings)"), synced by External Secrets into the Secret
  `nas-credentials/nas-dsm-login` (homelab-k8s
  `apps/external-secrets-stores/nas-dsm-login.yaml`); the program reads it with
  mcheli's kubeconfig, never from a file. HTTPS with certificate verification
  (the NAS's own certificate must be valid, which is the point).
- **Someone else's newer certificate**: if the NAS serves a certificate for the
  name that expires after ours and verifies normally (trusted chain, host name,
  dates), e.g. a hand import in DSM or the old acme.sh task switched back on, the run
  logs "the NAS serves a newer valid certificate that something else installed;
  leaving it" and exits 0 without logging in. Ours takes over again once it
  renews and is the later one. A later certificate that doesn't verify fails.
- **Look** (read-only): `scripts/nas-dsm-cert-deploy.py --compare-only` (no
  login) or `--check` (login, list: entry id, default, services, expiry, what a
  run would do).
- **Failures**: the run's `renew_failed` push carries the program's last line,
  `nas-cert: FAILED (exit N): <reason>` (exit codes in scripts/README.md #32).
  2 = lineage refused (expired, wrong key or name, untrusted, or the NAS serves a
  later certificate for the name that doesn't verify), 3 = NAS unreachable, 4 = login (DSM code,
  e.g. 400 wrong password, 407 IP auto-blocked), 5 = DSM API error or not
  exactly one entry, 6 = the new certificate didn't appear within 3 minutes, 7 =
  the entry's id, default flag or services changed (check DSM > Security >
  Certificate > Settings by hand).
- **Roll back** (stop the server touching the NAS): delete the lineage as
  `mcheli` (`certbot delete --cert-name nas.ops.markcheli.com` with the
  `--config-dir/--work-dir/--logs-dir` above), and the renewal script skips the
  NAS step; or revert the 83rr-poweredge PR. DSM keeps the last imported
  certificate (valid up to 90 days); renew it some other way before then (DSM >
  Security > Certificate > Import by hand, or a repaired acme.sh on the NAS with
  its task "ACME Cert Renewal" enabled again: its deploy hook replaces the same entry). The Secret goes with a revert of the
  homelab-k8s PR (`deletionPolicy: Retain` keeps it until
  `kubectl delete namespace nas-credentials`).
- **Check** what the NAS serves:

  ```bash
  echo | openssl s_client -connect nas.ops.markcheli.com:5001 -servername nas.ops.markcheli.com 2>/dev/null \
    | openssl x509 -noout -issuer -enddate -fingerprint -sha256
  ```

## History

An earlier version of this page described certificates issued by hand with
`certbot --manual` TXT records at Squarespace and loaded by Traefik
(`scripts/setup_manual_wildcard_ssl.sh`, since deleted). DNS is on Cloudflare
now, renewal is automatic DNS-01, and since phase 8 of the k3s move
(2026-12-07) the certificates reach nginx as the k3s edge's TLS Secrets.
