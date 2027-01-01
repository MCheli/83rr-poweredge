# OpenSearch Alerting

Setup for the OpenSearch alerting plugin, which evaluates queries on a
schedule and sends notifications when triggers fire.

## Architecture

```
OpenSearch ───query───▶ Monitor ──fires─▶ Trigger ──sends─▶ Destination
                       (5 min)         (threshold)         (ntfy webhook)
```

- **Monitors** in `monitors/` — one JSON file per monitor. Their actions
  publish to the notification channel `ntfy-homelab` (see "ntfy" below).
- **Destinations** hold a token, so they're created via API after deploy
  (`wire-ntfy.py`), not stored in this repo.
- **Channel notes** below cover ntfy (current) and the Uptime Kuma
  push-webhook idea.
- **Where OpenSearch runs**: k3s since 2026-12-07 (MCheli/homelab-k8s
  `apps/opensearch`), moved with its data directory, so every monitor, the
  `ntfy-homelab` channel, the index template, ingest pipeline and ISM policy came
  along unchanged (checked: 16 monitors, all enabled). The scripts here talk to its
  NodePort `http://192.168.1.179:30162` (`OPENSEARCH_URL` overrides), which answers
  the server but not LAN devices, so run them on the server or with `--ssh
  83rr-poweredge`.

## Apply monitors

`apply-monitors.py` upserts `monitors/*.json` by monitor name: it PUTs over the
live monitor with the same name (same id, so alert history stays attached) or
POSTs a new one. It never deletes. `--dry-run` changes nothing: it runs every
monitor once through `_execute?dryrun=true` and prints, per trigger, whether
it fired and the rendered ntfy message (and fails if a query, trigger script or
template errors, or if the rendered body isn't valid JSON).

```bash
# On the server, from the repo root
python3 infrastructure/opensearch/config/alerting/apply-monitors.py --dry-run
python3 infrastructure/opensearch/config/alerting/apply-monitors.py                  # all
python3 infrastructure/opensearch/config/alerting/apply-monitors.py nginx-5xx-burst   # just one
# From the Mac mini
python3 infrastructure/opensearch/config/alerting/apply-monitors.py --ssh 83rr-poweredge --dry-run
```

`wire-ntfy.py` is separate: it owns the `ntfy-homelab` channel (token) and only
rewrites actions left in the old email-webhook format; it leaves these monitors alone.

### Rollout order for log-format / pipeline changes

The monitors read fields that only exist once the log pipeline produces them
(`host`, `upstream_addr`, `upstream_status`, `upstream_response_time`,
`request_time` from nginx; `compose_project`, `compose_oneoff`, `exit_code`
from Docker events),
so apply in this order:

1. **Index template + ingest pipeline** (new mappings, nginx parsing, the
   stricter `healthcheck` tag). The template only affects indices created after
   it (tomorrow's daily index); the pipeline applies to new documents at once.
   ```bash
   # OpenSearch runs in k3s since 2026-12-07: its NodePort answers the server
   curl -s -X PUT http://192.168.1.179:30162/_index_template/logs-homelab -H 'Content-Type: application/json' -d @infrastructure/opensearch/config/index_template_logs_homelab.json
   curl -s -X PUT http://192.168.1.179:30162/_ingest/pipeline/homelab-logs -H 'Content-Type: application/json' -d @infrastructure/opensearch/config/ingest_pipeline_homelab_logs.json
   ```
2. **nginx log format**: `nginx.conf` (where `log_format` lives) is baked into the image, so a reload doesn't pick it up; rebuild and recreate (a few-second blip on every vhost).
   `docker compose -f docker-compose.yml -f docker-compose.prod.yml build nginx && docker compose -f docker-compose.yml -f docker-compose.prod.yml up -d --no-deps nginx && docker compose exec nginx nginx -t`
3. **Fluent Bit** (Lua filter adds `compose_project` / `compose_oneoff` /
   `exit_code`): `docker compose restart fluent-bit`. Docker events emitted
   while Fluent Bit restarts are lost (the docker_events input has no replay),
   and the *old* `container-died` monitor (any die, any container) pages on
   Fluent Bit's own die. Expect that one page; do it in a quiet window.
4. **Monitors**, straight after the step-3 check so the old `container-died`
   doesn't keep running against the new fields: `apply-monitors.py --dry-run`,
   then `apply-monitors.py`.

Check between steps: an nginx line in Discover should have `host` and
`upstream_addr`, and a `docker container start …` event should have
`compose_project`. Until step 3 is live, `container-died` sees no events
(it requires `compose_project`), so don't apply the monitors early.

`--dry-run` itself is quiet, but dry-running *bucket-level* probe monitors makes
OpenSearch log "Failed to retrieve sample documents for alert …" at ERROR
(~40 lines in 5 min, 2026-11-05). `error-rate-5m` excludes that message from
`opensearch` so experiments don't self-page.

### After an OpenSearch restart (trigger guards, 2026-11-23)

When OpenSearch has just restarted, the first scheduled run of each monitor
can search before the shards are assigned and get no `aggregations` (or no
`hits`). An exception in a trigger script counts as "fired" in the alerting
plugin, so on 2026-11-22 19:41 four monitors sent seven blank pages at once.
Every trigger condition now starts with
`ctx.results.size() > 0 && ctx.results[0].aggregations != null` (or
`.hits != null` for hit-count monitors), so an incomplete search means "not
triggered". `backup-no-heartbeat` is an absence check, so it also requires
`_shards.failed == 0`: a partial search must not look like a missing heartbeat.

### Known log chatter excluded from error-rate-5m (2026-11-23)

From the 14-day alert review (2026-11-09 to 11-22), all normal-priority
error-rate pages were these:

| Source | What it logs | Why it's excluded |
|---|---|---|
| plex | ~1,400 metadata-agent errors in 2 min during its 2 AM maintenance | not actionable; Plex availability is covered by Kuma "Plex" and container-died |
| node-exporter | `error encoding and sending metric family ... broken pipe` | Prometheus closed one slow scrape (02:00 backup, deploys) |
| `*-db` | `terminating connection due to administrator command` | a DB shutting down on a restart or deploy |
| opensearch | `opensearch-performance-analyzer` config errors, `Failed to get ISM policies` | startup chatter after a boot |
| grafana | `Plugin validation failed`, `Refusing to initialize plugin because it's using Angular` | startup chatter after a boot |

Boot-time chatter paged at normal priority because Fluent Bit starts after
the other containers and misses their start events, so the restart gate
(`lc`) saw nothing.

## Destinations

### ntfy push (current, since 2026-10-31)

OpenSearch and Uptime Kuma both alert through the self-hosted ntfy service,
public at `https://ntfy.markcheli.com` so phones can subscribe. Everything
publishes to topic **`homelab`**. Since 2026-12-07 ntfy runs in k3s
(MCheli/homelab-k8s `apps/ntfy`, config `apps/ntfy/server.yml` there); Docker
publishers reach it at `http://192.168.1.179:30105` (the NodePort). The Compose
service and `infrastructure/ntfy/server.yml` are kept for rollback only.

Auth is deny-all; users and tokens live in `user.db` on the `ntfy-data` PVC:

| User | Access | Used by |
|---|---|---|
| `alerts` | write-only `homelab` | its token is `NTFY_PUBLISH_TOKEN` in `.env`; OpenSearch + Kuma send `Authorization: Bearer <token>` |
| `mark` | read-only `homelab` | the ntfy app on Mark's phone (server `https://ntfy.markcheli.com`, subscribe to `homelab`) |
| `claude-reader` | read-only `homelab` | control-page (its alerts feed and the claude.ai control connector at control.markcheli.com; homelab-mcp's `alerts_recent` until its retirement); its token is `NTFY_READ_TOKEN` in `.env` (since 2026-12-05), copied into control-page's Secret as `CONTROL_NTFY_TOKEN` |

```bash
kubectl -n ntfy exec deploy/ntfy -- ntfy user list          # users + access
kubectl -n ntfy exec -it deploy/ntfy -- ntfy user add mark   # prompts for a password
kubectl -n ntfy exec deploy/ntfy -- ntfy access mark homelab ro
kubectl -n ntfy exec deploy/ntfy -- ntfy token list alerts   # rotate: token add / token remove, then update .env and re-run both wire steps
```

**OpenSearch:** `python3 infrastructure/opensearch/config/alerting/wire-ntfy.py`
(re-runnable) creates/updates channel `ntfy-homelab` (webhook
`http://192.168.1.179:30105/`, ntfy's NodePort, Bearer token read from `.env`) and rewrites any
action still in the old email-webhook JSON into an ntfy JSON publish:
`{"topic":"homelab","title":…,"message":…,"priority":…}`. Priority follows the
trigger severity (1→5 … 5→1). `--dry-run` shows the plan; `--test` /
`--test-only` fire a one-off monitor through the channel. (OpenSearch's own
"Send test message" button can't work here: its body isn't ntfy JSON.)

**Uptime Kuma:** notification "ntfy → homelab" (type ntfy, server `http://192.168.1.179:30105`,
access-token auth), linked to every monitor and set as the default for new monitors. `infrastructure/ntfy/kuma-ntfy.js`
does this from inside the container (`wire`, token on stdin) and sends a test
through Kuma's own ntfy provider (`test`).

**Weekly proof it still works:** `scripts/alert-test.sh` sends one test via each
path and checks both landed in ntfy's cache. The Mac mini's weekly homelab
check runs it every week (`act.sh alert-test`) and reports a failure as
"alerting broken".

### Uptime Kuma webhook

Kuma can ingest "Push" monitors via incoming webhooks. The pattern:
1. Create a "Push" monitor in Kuma's UI for the alert family (e.g.,
   "OpenSearch error-rate-5m").
2. Kuma generates a token URL like `https://status.markcheli.com/api/push/<token>?status=up&msg=OK&ping=`.
3. Configure an OpenSearch alerting destination of type `custom_webhook`
   pointing at that URL with `status=down` (or `up` on resolution).
4. Wire monitors to call the destination on trigger.

This lets the status page reflect "OpenSearch says X is broken" even
though Kuma isn't probing X itself.

```bash
curl -s -X POST "http://192.168.1.179:30162/_plugins/_alerting/destinations" \
  -H 'Content-Type: application/json' \
  -d '{
    "name": "kuma-error-rate-push",
    "type": "custom_webhook",
    "custom_webhook": {
      "url": "https://status.markcheli.com/api/push/<token>?status=down&msg=opensearch+detected+errors",
      "method": "GET",
      "header_params": {}
    }
  }'
```

## Monitor templates in monitors/

| File | What | Severity |
|---|---|---|
| `error-rate-5m.json` | ERROR/CRITICAL/FATAL count > 10 in 5 min, per-service (see below) | 2 |
| `nginx-5xx-burst.json` | nginx 5xx > 5 in 5 min (see below) | 1 |
| `container-died.json` | a compose container OOMed, or died and stayed down (see below) | 1 |
| `healthcheck-failure.json` | 3+ failed genuine healthchecks in 5 min (see below) | 2 |
| `auth-bruteforce.json` | nginx status 401 from same client_ip > 30 in 5 min | 2 |
| `watchtower-update-failure.json` | watchtower Failed != 0 in last 1h | 3 |
| `fail2ban-bans.json` | any fail2ban ban (all jails) in the last 6 h; summary | 4 (ntfy 2) |
| `fail2ban-ban-not-working.json` | tallied-db auth failures from one non-LAN IP ≥ 50, or > 200 total, in 10 min | 2 (ntfy 4) |
| `pg-auth-tld-user.json` | tallied-db auth failure naming a `tld_` role, last 10 min | 2 (ntfy 4) |
| `pg-tld-login.json` | `tld_` login to tallied-db from a non-LAN IP, last 60 min | 3 (ntfy 3) |
| `security-external-db-conn.json` | outside peer ESTABLISHED on 9200/9300/3000 (5432 excluded since 2026-11-25) | 1 (ntfy 5) |
| `tallied-bank-link-down.json` | a new `BANK LINK DOWN:` line from tallied-scheduler (a bank behind SimpleFIN needs a new sign-in, or the Apple Card feed from WalletFeed on the iPhone has stopped); `BANK LINK RESTORED:` too (see below) | 3 (ntfy 3); restored 4 (ntfy 2) |
| `nas-dsm-warning.json` | any WARNING/ERROR/CRITICAL line from the NAS (`device-nas`, `logs-host-*`) in the last 5 min, minus known noise (see below) | 2 (ntfy 4) |

### The NAS's own warnings (2026-12-28, agent task #612)

DSM can't send its own emails: it signs in to Gmail with OAuth and Google answers
401 (expired or revoked authorization; DSM's log: "Failed to send email. (Error:
Server Response Code: 401)", Dec 24, 25, 27). Its Log Center already sends every
system log line to the server (syslog, since 2026-12-16; `container_name`
`device-nas` in `logs-host-*`, which no other monitor reads), so
`nas-dsm-warning` pages on the NAS's warning and error lines instead: a drive
failing, a storage pool degraded, a volume filling, a fan stopping. It needs no
change on the NAS and keeps working when the email is fixed.

- Window = interval (5 min, `gt period_end-5m`, `lte period_end`), up to 5 lines
  in the push, newest first, priority 4, throttled to one push an hour while lines
  keep coming.
- Left out: "Failed to automatically renew [nas.ops.markcheli.com]" (DSM's
  built-in renewer trying on the certificate the server imports; the server's own
  renewal alerts), "Server is on battery" and "Server going to Safe Shutdown" (the
  UPS alerts cover a power cut).
- Kept on purpose: "Failed to send email": it means DSM wanted to tell Mark
  something, so the push is the only copy until the Gmail sign-in is fixed.
- Lines are cleaned in a painless script field (`"` -> `'`, `\` -> `/`, control
  characters -> space, 300 characters), because DSM's lines carry tabs and Mustache
  does no JSON escaping.
- Over 2026-12-16..28 it would have fired 4 times (the four failed emails).
- Tests: `scripts/test_nas_dsm_warning_monitor.py` (`make test-unit`); live:
  `apply-monitors.py --dry-run nas-dsm-warning`.

### Tallied bank links and card feeds (2026-12-30)

Tallied's scheduler (MCheli/tallied `backend/app/services/bank_link_health.py`)
logs `BANK LINK DOWN: <bank> since <date>: purchases after <date> are missing
until it is signed in again at SimpleFIN` at WARNING when a bank link is first
reported down (two warned syncs 10+ hours apart, a balance date frozen for more
than 3 days, or every sync failing for 2 days), again every 7 days while it
stays down, and `BANK LINK RESTORED: <bank>` at INFO once when it recovers.
The same scheduler checks the Apple Card feed that the WalletFeed app pushes
from the iPhone (it has no sync job): it logs `BANK LINK DOWN: <card> since
<date>: purchases after <date> may be missing because WalletFeed stopped
sending; open WalletFeed on the iPhone` when no event came for 14 days, or when
a card payment left another account and never appeared on the card within 5
days, with the same once / every 7 days / RESTORED rules.
Tallied keeps what it logged, so scheduler restarts don't repeat a line. The
ingest pipeline's tallied grok puts the text after the logger into `msg`.

`tallied-bank-link-down` reads `container_name: tallied-scheduler` lines whose
`msg` has `BANK LINK` in the window `{{period_end}}` -10 min to -5 min (half-open,
5-minute schedule). The windows tile exactly, the same as `container-died`'s die
window, so each line is judged once and there is no throttle. The 5-minute delay
covers Fluent Bit's flush and ingest lag.

| Trigger | Push | Body |
|---|---|---|
| `bank-link-down` | priority 3 (normal, never 4/5: the alert responder starts sessions for those, and this one needs Mark to sign in at SimpleFIN or open WalletFeed on the iPhone, not an agent), title "Tallied: a bank or card feed has stopped", tag `bank`; the line itself says which remedy | each DOWN line in the window, one per row |
| `bank-link-restored` | priority 2 (no buzz), title "Tallied: a bank or card feed is working again" | each RESTORED line |

Lines are cleaned by a script field (quotes, backslashes and control characters
removed, 400 characters at most) because the body is JSON and Mustache doesn't
escape. Two banks that drop in the same 5 minutes arrive as one push with two
rows. If OpenSearch is down for a window, that window's line is not pushed; the
line comes again 7 days later, and the weekly recap email and the dashboard
banner show the outage anyway.

### Postgres and fail2ban (2026-11-25)

tallied-db's port 5432 is public on purpose (Tallied's per-household `tld_*`
roles); the host's fail2ban jail `postgresql-tallied` bans password guessing on
it (`infrastructure/fail2ban/README.md`). The ingest pipeline reads the new
Postgres prefix (`host=%h user=%u db=%d`) into `client_ip`, `pg_user`, `pg_db`
and sets `event_type` `pg_auth_failure` / `pg_connection_authorized`; fail2ban's
own log arrives as `container_name: fail2ban` with `f2b_jail`, `client_ip` and
`event_type` `fail2ban_ban` / `fail2ban_unban` / `fail2ban_restore` (a re-ban
when fail2ban restarts, not counted as a new ban) / `fail2ban_found` /
`fail2ban_ignore`.

| Monitor | Fires when | ntfy priority | Throttle |
|---|---|---|---|
| `fail2ban-bans` | a ban in the last 6 h (any jail) | 2, no buzz | 6 h: the alert stays active while bans keep coming, so at most one summary per 6 h; lists bans per jail and address, and the top tallied-db failure addresses |
| `fail2ban-ban-not-working` | one non-LAN address ≥ 50 failures in 10 min (the ban should stop it at about 10 to 40, see the fail2ban README for the latency), or > 200 failures in total (distributed) | 4 | 30 min |
| `pg-auth-tld-user` | any failure naming a `tld_` role (LAN included: a scanner doesn't know these names, so it's a stale password or a leaked name) | 4 | 60 min |
| `pg-tld-login` | `connection authorized` for a `tld_` role from a non-LAN address, last 60 min | 3 | 60 min; names role and address so Mark can recognise his own use |

"LAN" here means 127/8, 10/8, 172.16/12 and 192.168.1/24, the same as the
jail's `ignoreip`. Role names in messages pass a `tld_[A-Za-z0-9_]` filter on
the terms aggregation, because the user name is client-chosen and Mustache does
no JSON escaping. `security-external-db-conn` (fed by
`scripts/emit_security_telemetry.sh`) still records 5432 peers but no longer
pages on them; its priority 5 page stays for 9200/9300/3000.
`error-rate-5m` also excludes `pg_hba.conf rejects connection` on `*-db`
(scanner noise, like the other hba/auth lines); the new connection lines are
`LOG`, which the pipeline maps to INFO.

The files' actions already point at `ntfy-homelab`; run `wire-ntfy.py` once
after a fresh deploy so the channel exists. As of 2026-11-05 all 12 files are
live.

### Phone alerts: what each one means (redesign, 2026-11)

A 2026-11-05 audit found 86% of alerts since the ntfy cutover fired within 10
minutes of a container restart (Watchtower, compose up, the demo reseed cron,
backup/SBOM scratch containers). So the noisy monitors now look at restarts
before deciding how loudly to tell you.

**Restart gating** (`nginx-5xx-burst`, `error-rate-5m`, `healthcheck-failure`).
Each monitor runs one search that is "primary condition OR lifecycle events";
filter aggregations split it into `aggregations.p` (the primary hits) and
`aggregations.lc` (start/die/kill/stop/restart/oom events in the last 10 min for
real containers). Alerting only allows one search input per monitor, hence the
single combined search. Two triggers share the condition:

- no restart in the last 10 min: normal priority (5 for 5xx, 4 for the others),
  tag `rotating_light`;
- a restart happened: priority 2 (no buzz), title prefixed `[deploy noise]`,
  first line "During restart of … - likely deploy noise", tags
  `arrows_counterclockwise`, `deploy-noise`.

**A crash loop is not a deploy.** A third filter aggregation, `aggregations.cl`,
lists real containers with 3+ `die` events in the last 15 min. If there is one,
the gate counts as closed: the normal-priority trigger fires and its message
says "Crash-looping: X died N× in 15 min, so this is not deploy noise". Without
this, a container in a restart loop would keep the gate open forever and turn
every other alert into priority 2.

"Real containers" means Docker events with a `compose_project` label, minus
Compose one-offs (`compose_oneoff: True`, i.e. `docker compose run`, and as a
fallback any `*-run-*` name), the reseed-cron demos (`tallied-demo`,
`tasks-demo`), `zz-scratch-*`, `*-test` (incl. `*-nginx-test`), Docker's
auto-names (`adjective_name`), Compose's temporary `<12 hex>_name` renames,
`watchtower` and `uptime-kuma`. The same list is used by `container-died`.

**Every message** carries: a title with the service and count; the time of the
first and last matching event in ET (computed by a Painless script field; Mustache
can't convert time zones), plus the monitor window in UTC; the breakdowns below;
which containers restarted in the last 10 min; a likely cause and what to do; and a
Discover link with the query and time range filled in (also the notification's
tap action and a button, next to a Dashboard button). Log values are cleaned up
by script (quotes, backslashes and control characters removed, length capped)
because Mustache here does no JSON escaping and the message is a JSON body.

| Monitor | Fires when | Suppressed / ignored | Message shows |
|---|---|---|---|
| `nginx-5xx-burst` | > 5 nginx 5xx in 5 min | Home Assistant 502/504 (upstream `192.168.1.121:*` or vhost `home.markcheli.com`); Google sign-in probes on the public demos (below). Restart: priority 2 | status split, vhosts, top 3 paths, clients, upstream |
| `error-rate-5m` | > 10 ERROR/CRITICAL/FATAL lines in 5 min | known scanner noise on `*-db` and plex; Docker die/kill events (they're `container-died`'s job). Restart: priority 2 | top services with their top 3 messages |
| `healthcheck-failure` | ≥ 3 genuine probe failures (5xx, 401, 403 or 404) in 5 min | 2xx/3xx. Restart: priority 2 | per-service status, top probes as "container status path from client UA" |
| `container-died` | (a) an `oom` event in the last 5 min (priority 4, throttled 30 min), (b) a `die` 3-8 min ago with no later `start` (priority 5), or (c) 3+ `die`s of one container in 15 min, a crash loop (priority 4, throttled 30 min) | everything that isn't a "real container" (above) | per container: time, exit code, whether it came back (OOM), die count (crash loop) |

Clients are summarised as "your own devices" (XFF is exactly `173.48.189.52`, the
home's public address: dynamic, so change it here, in `monitors/nginx-5xx-burst.json`
and in `../ingest_pipeline_homelab_logs.json` when `scripts/cloudflare-ddns.py`
reports a new one),
"LAN client" (no XFF, private IP), "internet <ip>", or "internet (bad XFF)" when
the value isn't an IP. Cloudflare appends the address it saw to any XFF the
client sent, so only the last hop is used, and a multi-hop chain is labelled
"client-set XFF" (and never counts as your own devices).

`container-died` is a query-level monitor whose search does the "stayed down"
logic itself: per container, a `bucket_selector` keeps only those whose latest
start is older than their latest die. The die window (`{{period_end}}` -8 min
to -3 min, half-open) moves with the 5-minute schedule and is anchored to the
scheduled period rather than `now`, so windows tile exactly and each death is
judged once; that's why stayed-down has no throttle. "Stayed down 3+ min"
really means "no start between the die and the evaluation": a container that
was down for 6 min but is back by the time the monitor runs stays silent. A
crash loop (die, auto-restart, die …) always has a later start, which is why
it has its own `container-crash-loop` trigger. (Bucket-level monitors were tried: their Mustache context only has
the bucket key, not the per-bucket numbers.) Exit codes: 137 = SIGKILL
(OOM-kill or `docker kill`), 143 = SIGTERM (`docker stop`), 0 = clean exit,
-1 = not recorded.

Containers excluded by name: the demos' nightly reseed restarts, watchtower,
uptime-kuma, and the Compose services of apps that moved to k3s (ntfy,
house-transcriber, deptrack-*, the AI Context stack, and the observability stack:
prometheus, node-exporter, grafana, opensearch, opensearch-dashboards,
daily-report; since 2026-12-07): stopping them at the cutover
is intended, and stopping them did page twice (ntfy, house-transcriber) before
this list existed. In k3s, pod crashes and restarts alert through the Grafana
rules `hl-pod-restarting` / `hl-pod-not-ready`. Add each app's containers here
before its cutover. (A rolled-back container is then not watched by this
monitor; Kuma still probes its URL.)

**healthcheck:true** is set by the ingest pipeline only for a health path plus
one of: an Uptime Kuma UA (no XFF, or XFF starting with our own `173.48.189.52`:
Kuma hairpins through Cloudflare); a loopback client (Docker HEALTHCHECK inside
the container); or, at nginx, a LAN client with no X-Forwarded-For and a probe
UA (curl/wget/python). Since only genuine probes are tagged, the monitor doesn't
filter on XFF again, and a probe getting 404 counts (a route broke). Before 2026-11 any request to `/api/health` counted, so an
internet scanner getting 404/301 paged as a healthcheck failure.

**Home Assistant availability is owned by Uptime Kuma** (monitor "Home
Assistant", 60 s interval with retries), not by `nginx-5xx-burst`. HA runs on
its own box and is restarted by hand; the HA phone app's reconnect loop then
produces dozens of 502s that say nothing Kuma doesn't already know.

**Google sign-in probes on the public demos** (`money-demo`, `tasks-demo`,
`cookbook-demo`, `knowledge-demo`) don't count in `nginx-5xx-burst` since
2026-12-23. The demos have no Google sign-in on purpose, so Tallied answers 501
and the others 503 on `/api/(v1/)auth/google/(login|callback)`, and crawlers
that walk those paths paged 12 times in three days. The exclusion needs all
three to match: demo host, one of those paths, and status 501 or 503. A 500,
502 or 504 on the same paths, any other 5xx on a demo, and the same answers
from the real apps (where they would mean sign-in is broken) still page.

## History

- 2026-10-31: ntfy replaced email alerting (SendGrid, whose free plan had silently stopped sending on 2026-09-04); the old channel, Kuma notification and API key were removed.
- 2026-12-07: OpenSearch moved to k3s (data directory copied with it stopped: 90 log indices / 17.1 M documents, cluster UUID, monitors, channel, template, pipeline and ISM identical). A temporary scheduled monitor through `ntfy-homelab` (scratch topic) proved the path end to end; the scripts here now use the NodePort instead of `docker exec opensearch`.
- 2026-12-30: `tallied-bank-link-down` added (MCheli/tallied SYNC-WARN-002): a bank link that needs a new sign-in pushes at priority 3, its recovery at priority 2.
- 2026-12-30: `tallied-bank-link-down` titles say "a bank or card feed has stopped" / "is working again": the same lines now also come for the WalletFeed Apple Card feed (MCheli/tallied FEED-WALLET-005).
