# Let's Encrypt certificates (`*.ops` and `status`)

How the edge's Let's Encrypt certificates are issued and renewed today (k3s
edge, Cloudflare DNS). The public sites don't use Let's Encrypt: they use the
Cloudflare Origin certificate `wildcard-markcheli` (valid to 2040, renewed by
hand, see CLAUDE.md "Certificates").

## What is issued

| Certificate (edge TLS Secret) | Names | Used by |
|---|---|---|
| `letsencrypt-ops-markcheli` | `*.ops.markcheli.com`, `ops.markcheli.com` | every LAN-only `*.ops` vhost |
| `letsencrypt-status` | `status.markcheli.com` | the status page (LAN clients resolve it to the origin and would otherwise see the Origin CA, which browsers don't trust) |

Both are 90-day certificates from Let's Encrypt, validated with the **DNS-01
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

## Alerts

- A failing run exits non-zero: `cron-notify.sh` pushes it to ntfy, and the
  script posts a `letsencrypt-renew` / `renew_failed` doc that fires the
  OpenSearch monitor `letsencrypt-renew-failed`.
- Grafana rule `hl-cert-expiry` alerts when a certificate has under 14 days
  left (a renewal that silently stopped).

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

## History

An earlier version of this page described certificates issued by hand with
`certbot --manual` TXT records at Squarespace and loaded by Traefik
(`scripts/setup_manual_wildcard_ssl.sh`, since deleted). DNS is on Cloudflare
now, renewal is automatic DNS-01, and since phase 8 of the k3s move
(2026-12-07) the certificates reach nginx as the k3s edge's TLS Secrets.
