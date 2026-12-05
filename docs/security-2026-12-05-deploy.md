# Security sweep 2026-12-05: deploy runbook (PR #107)

**What lands:** image bumps (fluent-bit, cadvisor, node-exporter, nginx-exporter, watchtower, minecraft,
uptime-kuma, plex, seafile, seafile-notification), `no-new-privileges` on 29 stateless services, cadvisor's
`/var/run` mount read-only, nginx TLS defaults (`conf.d/00-tls.conf`), homelab-mcp on fastmcp 4.2.7 and the
obsidian-headless image on Alpine 3.25 / npm 12.2.3. Merging deploys nothing: watchtower acts only on the
`ghcr.io/mcheli/*` labels, and none of the bumped images carry one.

**Reverted after the deploy:** the obsidian-headless part. The Alpine 3.25 / npm 12.2.3 image crash-looped
`obsidian-sync-notes` and `obsidian-sync-raw` (better-sqlite3: "Could not locate the bindings file"; npm 12 skips
dependency install scripts by default, so the native binding was never fetched). The operator rolled both back to
the previous image, and the Dockerfile on main is back on `node:22.23.5-alpine3.24` with the bundled npm. Step 5
below reflects that.

**Order:** 0 pre-flight → 1 nginx → 2 stateless image bumps → 3 `no-new-privileges`-only recreates →
4 stateful (backup first: uptime-kuma, plex, seafile) → 5 local builds → 6 after. Stop at any `!!` line.

**Downtime:** a second of 443 when nginx is recreated (step 1); each stateless recreate is a few seconds of that
service; OpenSearch takes ~1–2 min to come back (Dashboards after it); status page ~1 min, Plex ~2 min,
files.markcheli.com ~2–3 min of 502 (step 4). Avoid 02:00 UTC (nightly backup) and 23:40–00:10 UTC (Seafile
log rotation). Book about 60 minutes.

**Rollback of any one service:** the old image is tagged `<name>-rollback` in step 0/2/4 and recorded in the
state file; a compose override pins it back (section 7). The old pins are also in git (the parent of the merge
commit), and `.env` keeps `SEAFILE_IMAGE` / `SEAFILE_NOTIFICATION_IMAGE` for the Seafile pair.

Pins were verified against Docker Hub / GHCR by the author and the independent reviewer on 2026-12-05 (tag → index
digest). Rollback material, as running on 2026-12-05 before the deploy:

| Service | Old pin (index digest) | Old image ID (amd64, running 2026-12-05) |
|---|---|---|
| fluent-bit | `fluent/fluent-bit:5.1.5@sha256:2740f387f6e68fab66d28e4fa6a853387b9cab6ffb4cb78958f69bba4eb0e7b4` | `sha256:71413ebbeb88cb4f3582aacbdbf02c61276de6fd6b5b1bb88c06eb24404638ac` |
| cadvisor | `ghcr.io/google/cadvisor:v0.60.6@sha256:b8e7d1093144fd088f425ff003d75a4aa405de075db78dae3bc563730b1bd07a` | `sha256:d280a05f4391d4707f3d2407114e47083989c8dcfb1c6de976676620c2c0d1dd` |
| node-exporter | `prom/node-exporter:v1.12.1@sha256:1b4e4438faca4dd7e001dd445d161a4a2091b0fededa84093b3a8dfeae1f1be0` | `sha256:9bbbca8f5cb8e9bd1b835e8ec086b6df6d9a458d2d10ef1c97ea4a9a3ae7e54b` |
| nginx-exporter | `nginx/nginx-prometheus-exporter:1.5.3@sha256:85666e7fde7e253f1c6d978f9a961245df4c9cdb7677e1866d9bb28e8f9ee41d` | `sha256:d1441059f2cd8a7fa8d71f9b69e4e9730b9171054af6e39dd5cdebcbfddaa426` |
| watchtower | `ghcr.io/nicholas-fedor/watchtower:1.23.2@sha256:62fb91130ddb493f869cad7e198fa260dd16c5da293ed092cbd5d8781566f7a6` | `sha256:5245f689657a0599fdd59c015ef02f691de48f80278e5ddba11230dd6240ef08` |
| minecraft | `itzg/minecraft-server:java25@sha256:7d4a888284c2f8d468f620f2534de648cb8eacba48df8d4d20b6ad1ef201f3a3` | `sha256:be8a9092799d6967dc0c604d8f0fea46385dc2998b4f6705282b006ddc84311f` |
| uptime-kuma | `louislam/uptime-kuma:2.5.12-slim@sha256:f2a9bc853deb2a6f37df229649f96d62efc3cb24e38b08eee79234f76613d063` | `sha256:148dbc15e3c7987d9965fd0df3071d0d04c8741a8bddf3dfd2c6d6609c7885f8` |
| plex | `plexinc/pms-docker:1.43.5.11079-b3b13e506@sha256:6d778d41daae68f89115aa87a44ae14a96b23e71a2093da173b5a9aac4091336` | `sha256:54297791dce6edfce6eea8e74e1350f312b4a92af511a97a3a94c41e264e769e` |
| seafile | `seafileltd/seafile-mc:13.0.30@sha256:92df4680b5cbf2cdb0c7257942a9bea42b1c297aad9eab6bbd017e53f1ccfc2f` | `sha256:fd87f8e8aaa414d4d95f7eff351495d19a0072d70ac87d395303a4c475ce3be1` |
| seafile-notification | `seafileltd/notification-server:13.0.29@sha256:5b06f58b9e67d7429a4ca5488610501b0ebc5286982c2934183d27543ebd1ccb` | `sha256:10144e6eee56f7ac390778b47c56a566439aaca167877cb11e1dc517dbc9a1ba` |

## Conventions

- Run on 83rr-poweredge as `mcheli` in **bash** (type `bash` first: the login shell is zsh and aliases `cat`).
  Start every block with the PRELUDE; a fresh shell reloads its state from `$S`. Lines starting with `!!` mean stop.
  Every wait is bounded.
- Every recreate is preceded by `dryrun <service>`. If the dry run would **create a volume**, stop: the project
  name or the checkout is wrong and the service would start empty.
- Backups go to `/data/backups/2026-12-05/` and are copied to the NAS (`/mnt/nas/83rr-backup/pre-upgrade-2026-12-05/`)
  with a checksum compare before the service is touched.
- nginx holds static `upstream` blocks for seafile, plex, grafana, prometheus, cadvisor and opensearch-dashboards (the
  other routes re-resolve through `resolver 127.0.0.11`), so each batch ends with `nginx -t` + reload.

```bash
# PRELUDE (bash)
cd ~/83rr-poweredge
BK=/data/backups/2026-12-05; NAS=/mnt/nas/83rr-backup/pre-upgrade-2026-12-05; S=$BK/state.env
mkdir -p "$BK"; [ -f "$S" ] && . "$S"; [ -f ~/rollback-2026-12-05.env ] && . ~/rollback-2026-12-05.env
dc() { docker compose -f docker-compose.yml -f docker-compose.prod.yml ${RB_OVERRIDE:+-f "$RB_OVERRIDE"} "$@"; }
q() { docker exec seafile-db sh -c "exec mariadb -uroot -p\"\$MYSQL_ROOT_PASSWORD\" -N -e \"$1\""; }
SCHEMA_SQL="SELECT table_schema,table_name,column_name,column_type FROM information_schema.columns WHERE table_schema IN ('ccnet_db','seafile_db','seahub_db') ORDER BY 1,2,ordinal_position"
MIGR_SQL="SELECT app,name FROM seahub_db.django_migrations ORDER BY id"
dryrun() { local out; out=$(dc --dry-run up -d --no-deps "$@" 2>&1); printf '%s\n' "$out"
  if printf '%s\n' "$out" | grep -qiE 'volume.*creat'; then echo "!! STOP: the dry run would create a volume"; return 1; fi
  printf '%s\n' "$out" | grep -qiE 'network.*creat' && echo "!! the dry run would create a network: check the project name"
  echo "OK dry run: no new volume"; }
# keep_old <container> <rollback-tag> <old-tag>: tags the running image and records its ID (re-run safe)
keep_old() { local v id; v=OLD_$(printf %s "$1" | tr 'a-z-' 'A-Z_')
  if grep -q "^$v=" "$S" 2>/dev/null; then echo "OK $v already recorded, not overwritten"
  else docker inspect -f '{{.Config.Image}}' "$1" | grep -qF ":$3@" || { echo "!! $1 is not running $3: stop"; return 1; }
       id=$(docker inspect -f '{{.Image}}' "$1") && docker tag "$id" "$2" && echo "$v=$id" >> "$S"; fi
  . "$S"; [ "$(docker image inspect -f '{{.Id}}' "$2" 2>/dev/null)" = "${!v}" ] && echo "OK rollback tag $2 = ${!v}" || echo "!! rollback tag $2 missing or wrong"; }
wait_healthy() { local s i; for i in $(seq 1 $(( $2 / 5 ))); do
    s=$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' "$1" 2>/dev/null)
    case $s in healthy) echo "OK $1 healthy after $((i*5))s"; return 0;;
                running) echo "OK $1 running after $((i*5))s (no healthcheck)"; return 0;; esac; sleep 5; done
  echo "!! $1 not healthy after $2 s (last: $s): see Rollback"; return 1; }
nas_copy() { mountpoint -q /mnt/nas || { echo "!! NAS not mounted: stop (sudo mount /mnt/nas)"; return 1; }
  mkdir -p "$NAS" && cp "$1" "$NAS/" && [ "$(sha256sum < "$1")" = "$(sha256sum < "$NAS/${1##*/}")" ] \
    && echo "OK NAS copy $NAS/${1##*/}" || { echo "!! NAS copy of $1 failed"; return 1; }; }
nnp() { docker inspect -f '{{.HostConfig.SecurityOpt}}' "$1" | grep -q no-new-privileges && echo "OK $1 no-new-privileges" || echo "!! $1 has no no-new-privileges"; }
reload_nginx() { dc exec nginx nginx -t && dc exec nginx nginx -s reload && echo "OK nginx reloaded" || echo "!! nginx -t failed: do not proceed"; }
# recreate <service> [wait-seconds]: dry run, recreate, wait, confirm the flag
recreate() { dryrun "$1" || return 1; dc up -d --no-deps "$1" && wait_healthy "$1" "${2:-120}" && nnp "$1"; }
```

## 0. Pre-flight (no downtime)

```bash
# PRELUDE first
git status --porcelain | grep -v '^??' && echo "!! tracked changes in the checkout: stop"
git pull --ff-only && git log --oneline -1
grep -q 'x-no-new-privs' docker-compose.yml && echo "OK PR #107 merged" || echo "!! PR #107 not in this checkout"
dc config -q && echo "OK compose config"
[ "$(dc config | grep -c 'no-new-privileges:true')" -ge 29 ] && echo "OK no-new-privileges on >= 29 services" || echo "!! anchor did not resolve"
dc config cadvisor | grep -q '/var/run:ro' && echo "OK cadvisor /var/run ro" || echo "!! cadvisor mount"
mountpoint -q /mnt/nas && echo "OK NAS mounted" || echo "!! NAS not mounted"
grep -q '^HEAD0=' "$S" 2>/dev/null || echo "HEAD0=$(git rev-parse HEAD)" >> "$S"
# the TLS file is bind-mounted: test it in the running container before anything else
docker exec nginx ls /etc/nginx/conf.d/00-tls.conf && dc exec nginx nginx -t
# pre-pull every bumped image (cuts each recreate to the container start)
dc pull fluent-bit cadvisor node-exporter nginx-exporter watchtower minecraft uptime-kuma plex seafile seafile-notification
# tag the running images for rollback before anything is recreated
keep_old fluent-bit        fluent/fluent-bit:5.1.5-rollback                       5.1.5
keep_old cadvisor          ghcr.io/google/cadvisor:v0.60.6-rollback               v0.60.6
keep_old node-exporter     prom/node-exporter:v1.12.1-rollback                    v1.12.1
keep_old nginx-exporter    nginx/nginx-prometheus-exporter:1.5.3-rollback         1.5.3
keep_old watchtower        ghcr.io/nicholas-fedor/watchtower:1.23.2-rollback      1.23.2
keep_old minecraft         itzg/minecraft-server:java25-rollback                  java25
keep_old uptime-kuma       louislam/uptime-kuma:2.5.12-slim-rollback              2.5.12-slim
keep_old plex              plexinc/pms-docker:1.43.5.11079-rollback               1.43.5.11079-b3b13e506
keep_old seafile           seafileltd/seafile-mc:13.0.30-rollback                 13.0.30
keep_old seafile-notification seafileltd/notification-server:13.0.29-rollback     13.0.29
command cat "$S"
```

**Gate:** every line `OK`, `nginx -t` says `syntax is ok` / `test is successful`, ten rollback tags recorded.

## 1. nginx: TLS defaults + no-new-privileges

```bash
# PRELUDE first
reload_nginx                                     # 00-tls.conf is live from here (conf.d is bind-mounted)
dryrun nginx && dc up -d --no-deps nginx && wait_healthy nginx 60 && nnp nginx     # ~1 s of 443 downtime
curl -s -o /dev/null -w 'www %{http_code}\n' https://www.markcheli.com/
curl -s -o /dev/null -w 'ops %{http_code}\n' https://dashboard.ops.markcheli.com/api/health
# cipher policy: a non-ECDHE suite must be refused, an ECDHE one and TLS 1.3 accepted (SECLEVEL=0 lets the client offer it)
openssl s_client -connect 127.0.0.1:443 -servername dashboard.ops.markcheli.com -tls1_2 -cipher 'AES128-SHA:@SECLEVEL=0' </dev/null 2>&1 | grep -qE 'handshake failure|no shared cipher' && echo "OK non-ECDHE refused" || echo "!! AES128-SHA was accepted"
openssl s_client -connect 127.0.0.1:443 -servername dashboard.ops.markcheli.com -tls1_2 -cipher 'ECDHE-ECDSA-AES128-GCM-SHA256:ECDHE-RSA-AES128-GCM-SHA256' </dev/null 2>&1 | grep -E '^New, TLSv1.2, Cipher is'
openssl s_client -connect 127.0.0.1:443 -servername www.markcheli.com -tls1_3 </dev/null 2>&1 | grep -E '^New, TLSv1.3, Cipher is'
docker logs --since 5m nginx 2>&1 | grep -iE 'emerg|error' | grep -v ' 404 ' | tail -5     # nothing
```

A plain `-tls1_1` probe proves nothing on Ubuntu 24.04: OpenSSL 3 refuses TLS 1.1 client-side ("no protocols available")
whatever the server does. nginx 1.30 already defaults to TLS 1.2/1.3; the file makes it explicit.

**Rollback (TLS file only):** move it aside, `mv infrastructure/nginx/conf.d/00-tls.conf ~/00-tls.conf.off`, then
`reload_nginx`, and revert the PR's nginx part on main. The flag: section 7.

## 2. Stateless image bumps

```bash
# PRELUDE first
recreate fluent-bit 60
sleep 60; docker logs --since 2m fluent-bit 2>&1 | grep -E '\[(error|warn)\]' | tail -5            # nothing
docker exec opensearch curl -s 'http://localhost:9200/logs-homelab-*/_count?q=@timestamp:%3Enow-3m' | grep -o '"count":[0-9]*'   # > 0: logs still arrive
recreate cadvisor 90
docker exec cadvisor wget -qO- http://localhost:8080/api/v1.3/machine | head -c 120; echo                   # JSON, not an error
recreate node-exporter 60
docker exec node-exporter wget -qO- http://localhost:9100/metrics | grep -c '^deptrack_'                     # textfile metrics still read (> 0)
recreate nginx-exporter 60
recreate watchtower 60
sleep 20; docker logs --since 2m watchtower 2>&1 | head -12
#   expect: "Watchtower 1.24.3 ...", "Using notifications: logger, ntfy", "NTFY API request succeeded"; no "rejected", no restart loop
docker inspect -f '{{.RestartCount}} {{.State.Status}}' watchtower                                          # 0 running
# minecraft: world is in minecraft_data_local (334 MB on 2026-12-05); save and tar it first, the server is stopped meanwhile
docker exec minecraft rcon-cli save-all && sleep 5
dc stop -t 60 minecraft
docker run --rm -v 83rr-poweredge_minecraft_data_local:/d:ro -v "$BK":/b alpine:3 tar czf /b/minecraft_data_local.tgz -C /d .
tar -tzf "$BK/minecraft_data_local.tgz" | grep -q 'level.dat' && echo "OK minecraft tar" || echo "!! minecraft tar has no level.dat"
nas_copy "$BK/minecraft_data_local.tgz"
dryrun minecraft && dc up -d --no-deps minecraft && wait_healthy minecraft 300                                # Paper self-updates on start: 1–3 min
nc -z -w 5 127.0.0.1 25565 && echo "OK 25565 open" || echo "!! 25565 closed"
reload_nginx
docker exec prometheus wget -qO- http://localhost:9090/api/v1/targets | grep -o '"health":"[a-z]*"' | sort | uniq -c   # all up
```

Minecraft has no `no-new-privileges` yet (deliberate, see the compose comment), so `nnp minecraft` is expected to say `!!`
and that is fine.

## 3. `no-new-privileges` only (no image change)

Each is a few seconds of restart for that service. The ghcr.io/mcheli apps get the flag only from a compose `up`
(watchtower keeps the HostConfig of the container it replaces), so they are recreated here too.

```bash
# PRELUDE first
for s in personal-website cookbook cookbook-demo flask-api tallied tallied-scheduler tallied-demo tasks tasks-demo knowledge daily-report ntfy energy-monitor seafile-redis; do recreate "$s" 120 || break; done
recreate prometheus 90 && recreate grafana 120
recreate deptrack-frontend 60 && recreate deptrack-apiserver 300
recreate opensearch 300 && recreate opensearch-dashboards 300
reload_nginx
for s in nginx personal-website cookbook cookbook-demo flask-api opensearch opensearch-dashboards fluent-bit prometheus grafana cadvisor nginx-exporter node-exporter tallied tallied-scheduler tallied-demo tasks tasks-demo knowledge daily-report ntfy energy-monitor deptrack-apiserver deptrack-frontend seafile-redis watchtower; do nnp "$s"; done | grep -c '^OK'    # 26 (+ uptime-kuma in step 4 = 27 of the 29; homelab-mcp and house-transcriber already had it)
for u in https://www.markcheli.com/ https://cookbook.markcheli.com/ https://flask.markcheli.com/health https://money.markcheli.com/api/v1/health https://tasks.markcheli.com/api/health https://knowledge.markcheli.com/api/health https://ntfy.markcheli.com/v1/health https://dashboard.ops.markcheli.com/api/health https://logs.ops.markcheli.com/api/status https://deptrack.ops.markcheli.com/ https://energy.ops.markcheli.com/ https://report.ops.markcheli.com/; do printf '%s ' "$u"; curl -s -o /dev/null -m 15 -w '%{http_code}\n' "$u"; done     # 200s (302 for a login redirect is fine)
docker exec seafile curl -s -o /dev/null -w 'seafile->redis via web %{http_code}\n' http://localhost/api2/ping/     # 200 (seafile uses the recreated redis)
```

## 4. Stateful: backup, then recreate

### 4a. uptime-kuma 2.5.13-slim (status page down ~1 min)

```bash
# PRELUDE first
dc stop -t 30 uptime-kuma                        # consistent SQLite copy (WAL is checkpointed on stop)
docker run --rm -v 83rr-poweredge_uptime_kuma_data:/d:ro -v "$BK":/b alpine:3 tar czf /b/uptime_kuma_data.tgz -C /d .
tar -tzf "$BK/uptime_kuma_data.tgz" | grep -q '^./kuma.db$' && echo "OK kuma tar" || echo "!! kuma tar has no kuma.db"
nas_copy "$BK/uptime_kuma_data.tgz"
recreate uptime-kuma 180
curl -s -o /dev/null -m 15 -w 'status page %{http_code}\n' https://status.markcheli.com/status/homelab        # 200
curl -s -m 15 https://status.markcheli.com/api/status-page/heartbeat/homelab | head -c 200; echo               # JSON with heartbeatList
docker logs --since 3m uptime-kuma 2>&1 | grep -iE 'error|migrat' | tail -5                                   # no errors; no migrations expected for a patch
```

Then send a test notification from the Kuma UI (Settings → Notifications → ntfy → Test) and confirm it reaches the
`homelab` topic.

### 4b. plex 1.43.6.11212 (videos.markcheli.com down ~2 min)

```bash
# PRELUDE first
dc stop -t 60 plex                               # consistent database copy
docker run --rm -v 83rr-poweredge_plex_config:/d:ro -v "$BK":/b alpine:3 tar czf /b/plex_config.tgz --exclude='./Library/Application Support/Plex Media Server/Cache' -C /d .
tar -tzf "$BK/plex_config.tgz" | grep -q 'Plug-in Support/Databases/com.plexapp.plugins.library.db$' && echo "OK plex tar" || echo "!! plex tar has no library db"
nas_copy "$BK/plex_config.tgz"
recreate plex 300 || true                        # Plex migrates its DB in place on first start; 1–2 min
reload_nginx                                     # static `upstream plex`
curl -s -o /dev/null -m 15 -w 'videos %{http_code}\n' https://videos.markcheli.com/web/index.html         # 200
curl -s -o /dev/null -m 15 -w 'player %{http_code}\n' https://videos.markcheli.com/player/                # 403 (deliberately blocked)
curl -s -m 10 http://127.0.0.1:32400/identity | grep -o 'version="[^"]*"'                                   # 1.43.6.11212
docker logs --since 3m plex 2>&1 | grep -iE 'error|fail' | tail -5
```

Plex has no `no-new-privileges` yet (deliberate), so `nnp plex` says `!!`; that is expected.

### 4c. seafile 13.0.32 + seafile-notification 13.0.31 (files.markcheli.com 502 for ~2–3 min)

13.0.31 is upstream's security release, 13.0.32 a Django bump; both are same-major, so the image runs only
`minor-upgrade.sh` (no SQL, no Django migrate). Step 4c records the schema anyway and diffs it afterwards. Pattern:
`docs/seafile-upgrade-13.0.29.md`.

```bash
# PRELUDE first
docker exec seafile cat /shared/seafile/seafile-data/current_version                                       # 13.0.30
docker exec seafile-db sh -c 'exec mariadb-dump -uroot -p"$MYSQL_ROOT_PASSWORD" --single-transaction --routines --triggers --events --databases ccnet_db seafile_db seahub_db' | gzip > "$BK/seafile-3db.sql.gz"
f="$BK/seafile-3db.sql.gz"; gzip -t "$f" && zcat "$f" | tail -1 | grep -q 'Dump completed' && echo "OK $f $(du -h "$f" | cut -f1)" || echo "!! BAD $f"
[ "$(zcat "$f" | grep -cE '^CREATE DATABASE')" = 3 ] && echo "OK 3 databases" || echo "!! dump doesn't hold 3 databases"
q "$SCHEMA_SQL" > "$BK/seafile-schema.txt" && echo "OK schema: $(wc -l < "$BK/seafile-schema.txt") columns"
q "$MIGR_SQL"   > "$BK/seafile-migrations.txt" && echo "OK migrations: $(wc -l < "$BK/seafile-migrations.txt") applied"
docker exec seafile tar -C /shared/seafile -czf - conf > "$BK/seafile-conf.tgz" && tar -tzf "$BK/seafile-conf.tgz" | grep -q seahub_settings.py && echo "OK conf tarball"
nas_copy "$BK/seafile-3db.sql.gz" && nas_copy "$BK/seafile-conf.tgz"
T0=$(date -u +%Y-%m-%dT%H:%M:%SZ); grep -q '^T0=' "$S" || echo "T0=$T0" >> "$S"
dryrun seafile seafile-notification                                                                           # exactly these two, Recreate
dc up -d --no-deps seafile && wait_healthy seafile 300                                                        # 502 from here until healthy
docker exec seafile cat /shared/seafile/seafile-data/current_version                                       # 13.0.32
docker logs --since "$T0" seafile 2>&1 | grep -iE 'upgrade|traceback|error' | tail -10                      # minor-upgrade only, no Traceback
reload_nginx                                                                                                  # static `upstream seafile`
dc up -d --no-deps seafile-notification && wait_healthy seafile-notification 120
curl -s -m 10 -w ' %{http_code}\n' https://files.markcheli.com/api2/ping/                                     # "pong" 200
curl -s -m 10 https://files.markcheli.com/api2/server-info/ | grep -o '"version": "[^"]*"'                   # 13.0.32
curl -s -m 10 -w ' %{http_code}\n' https://files.markcheli.com/notification/ping                              # {"ret": "pong"} 200
curl -s -o /dev/null -m 10 -w 'web %{http_code}\n' https://files.markcheli.com/accounts/login/              # 200
q "$SCHEMA_SQL" | diff - "$BK/seafile-schema.txt" && echo "OK schema unchanged" || echo "!! SCHEMA CHANGED: a rollback must restore the dump (7b)"
q "$MIGR_SQL"   | diff - "$BK/seafile-migrations.txt" && echo "OK no new Django migrations" || echo "!! NEW MIGRATIONS: a rollback must restore the dump (7b)"
docker exec seafile sh -c 'grep -hiE "error|traceback|critical" /shared/seafile/logs/seahub.log' | tail -5   # nothing new (check timestamps)
```

## 5. Local builds

```bash
# PRELUDE first
dc build homelab-mcp && dryrun homelab-mcp && dc up -d --no-deps homelab-mcp && wait_healthy homelab-mcp 120
docker exec homelab-mcp python -c 'import fastmcp; print(fastmcp.__version__)'                                 # 4.2.7
curl -s -m 10 https://mcp.markcheli.com/.well-known/oauth-authorization-server | head -c 200; echo              # JSON
#   then a tools/list through claude.ai (the 83RR connector) once, to confirm the OAuth round-trip
OB="docker compose -f infrastructure/ai-context/docker-compose.yml --profile obsidian"
$OB build && $OB up -d
sleep 30; docker logs --since 2m obsidian-sync-notes 2>&1 | tail -5; docker logs --since 2m obsidian-sync-raw 2>&1 | tail -5   # syncing, no auth error
docker inspect -f '{{.RestartCount}} {{.State.Status}}' obsidian-sync-notes obsidian-sync-raw                      # 0 running, twice
docker exec obsidian-sync-notes ob --version                                                                       # prints a version, no bindings error
docker exec obsidian-sync-notes npm --version                                                                     # 10.9.x (bundled; the npm 12 upgrade was reverted)
```

## 6. After

```bash
# PRELUDE first
docker ps --format '{{.Names}}\t{{.Status}}' | grep -vE 'Up .*\(healthy\)|Up [0-9]' ; echo "(nothing above = all up)"
docker exec prometheus wget -qO- http://localhost:9090/api/v1/targets | grep -o '"health":"[a-z]*"' | sort | uniq -c   # all up
scripts/logq.sh errors 1 | tail -20
curl -s -o /dev/null -m 15 -w 'status %{http_code}\n' https://status.markcheli.com/status/homelab
ls -la "$BK" "$NAS"
```

Optional, to see the Dependency-Track clears now rather than after 03:30 UTC: `scripts/sbom-scan.sh`.
After a week: `docker rmi $(docker images --format '{{.Repository}}:{{.Tag}}' | grep -- '-rollback$')`, keep `$BK`
until the nightly backups have rotated.

## 7. Rollback

**7a. One service back to its old image** (the usual case). The override file is loaded by every `dc` call made
from a shell that ran the PRELUDE; a plain `docker compose up` elsewhere would bring the new pin back, so revert
the pin on main too and remove the file once that is pulled.

```bash
# PRELUDE first. Example: watchtower. Use the matching -rollback tag from step 0.
RB_OVERRIDE=~/rollback-2026-12-05.yml
printf 'services:\n  watchtower:\n    image: ghcr.io/nicholas-fedor/watchtower:1.23.2-rollback\n' > "$RB_OVERRIDE"   # add more services to the same file as needed
echo "RB_OVERRIDE=$RB_OVERRIDE" > ~/rollback-2026-12-05.env
dc config watchtower | grep 'image:'                                                                           # the -rollback tag
dryrun watchtower && dc up -d --no-deps watchtower && wait_healthy watchtower 60
```

To drop `no-new-privileges` from one service instead, add `security_opt: !reset []` under it in the override
(Compose v5.8 on the server supports `!reset`). Seafile can also roll back through `.env`:
`SEAFILE_IMAGE=seafileltd/seafile-mc:13.0.30-rollback` and `SEAFILE_NOTIFICATION_IMAGE=seafileltd/notification-server:13.0.29-rollback`.

**7b. Data restore** (only if step 4 printed `!! SCHEMA CHANGED` / `!! NEW MIGRATIONS`, or the data is wrong):
uptime-kuma and plex: stop the service, `docker run --rm -v <volume>:/d -v "$BK":/b alpine:3 sh -c 'rm -rf /d/* && tar xzf /b/<file>.tgz -C /d'`,
start it on the rollback image (7a). Seafile: section 6b of `docs/seafile-upgrade-13.0.29.md` with
`$BK/seafile-3db.sql.gz` (writes made after the dump are lost).

**Not in this runbook (needs Mark, on the host):** `sudo scripts/one-time/webmin-disable.sh` (read-only report),
then `--disable` or `--purge`.
