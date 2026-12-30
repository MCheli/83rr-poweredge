#!/usr/bin/env python3
"""Bootstrap Uptime Kuma: create admin if needed, add monitors, wire the ntfy
notification (self-hosted ntfy, topic homelab), build a public status page. Idempotent — safe to re-run.

This file is the source of truth for Kuma's monitors: a re-run overwrites
settings edited in the UI, and monitors that exist only in the UI drop off
the status page. Add new monitors here (the games are GAMES_MONITORS; the
old ARK and Minecraft monitors below stay paused).

Reads creds from ~/83rr-poweredge/.env. Talks to Kuma over Socket.IO via
the uptime-kuma-api package.

Run after `docker compose up -d uptime-kuma`. Requires:
    source venv/bin/activate     # uptime-kuma-api comes with the repo venv (make setup)
"""
import os
import sys
import time
from pathlib import Path

from uptime_kuma_api import Event, MonitorType, NotificationType, UptimeKumaApi
from uptime_kuma_api.api import _check_arguments_monitor, _convert_monitor_input


def load_env() -> dict:
    env_file = Path(__file__).resolve().parent.parent / ".env"
    out: dict[str, str] = {}
    for line in env_file.read_text().splitlines():
        if "=" in line and not line.lstrip().startswith("#"):
            k, _, v = line.partition("=")
            out[k.strip()] = v.strip()
    return out


# Public + LAN endpoints to monitor. (name, url, kind)
# Public ones: ICMP-style HTTP probe with status code 200-399 acceptable.
# LAN-only ones: Kuma container is on the LAN, so it can reach them directly.
# Public monitors hit the actual public URL — that's what visitors care about.
# A few use specific paths that don't 401/404 at the root.
PUBLIC_MONITORS = [
    ("Personal website", "https://www.markcheli.com"),
    ("Cookbook", "https://cookbook.markcheli.com"),
    ("Flask API", "https://flask.markcheli.com/health"),
    ("Plex", "https://videos.markcheli.com/identity"),
    ("Seafile", "https://files.markcheli.com"),
    ("Home Assistant", "https://home.markcheli.com"),
    ("Tallied", "https://money.markcheli.com"),
    ("Tasks", "https://tasks.markcheli.com"),
    # Public demo (made-up vault, reseeded nightly by cron); added 2026-12-08.
    ("Knowledge demo", "https://knowledge-demo.markcheli.com/api/health"),
    # claude.ai connectors: only their MCP/OAuth paths are public ("/" answers
    # 404 on purpose), so probe the unauthenticated OAuth metadata.
    ("iMessage connector", "https://imessage.markcheli.com/.well-known/oauth-authorization-server"),
    ("83rr control connector", "https://control.markcheli.com/.well-known/oauth-authorization-server"),
    ("Session dispatch connector", "https://dispatch.markcheli.com/.well-known/oauth-authorization-server"),
    ("MCP directory", "https://mcp.markcheli.com/"),
    ("Server architecture page", "https://server.markcheli.com/"),
    # The alert path to the phone (a down ntfy can't page about itself; Kuma's
    # status page still shows it).
    ("ntfy", "https://ntfy.markcheli.com/v1/health"),
]

# Games portal (games.markcheli.com, MCheli/homelab-k8s apps/games-portal),
# since 2026-12-16. Probed at its k3s NodePort, so they work before and
# without the public DNS record. /api/status/<game> answers 200 when the game
# is where it should be: off on purpose counts as up, and a game turned on
# gets its start window (ARK 10 min, Minecraft 3); 503 when it isn't (e.g. on
# but not running, or the cluster can't be read). These replace the "ARK
# Server" push and "Minecraft Server" GameDig monitors, which would alarm
# whenever a game is off by choice: those stay defined below but paused.
GAMES_MONITORS = [
    ("Games portal", "http://192.168.1.179:30123/api/health"),
    ("ARK (games portal)", "http://192.168.1.179:30123/api/status/ark"),
    ("Minecraft (games portal)", "http://192.168.1.179:30123/api/status/minecraft"),
]

# Health dashboard (health.markcheli.com, MCheli/homelab-k8s apps/health),
# since 2026-12-17. Probed at its k3s NodePort like the games portal, so it
# works before and without the public DNS record. /api/health touches no
# database: it says the app process answers.
HEALTH_MONITORS = [
    ("Health dashboard", "http://192.168.1.179:30124/api/health"),
]

# External SaaS dependencies — failing one of these means our alerts may not
# arrive even if the homelab is fine. Probed at the public API endpoint.
SAAS_MONITORS = [
    # ntfy.sh relays the APNs wake-ups our self-hosted ntfy uses for iOS pushes
    ("ntfy.sh (iOS push relay)", "https://ntfy.sh/v1/health"),
]

# Retries before a monitor reports DOWN (one retry per minute). LAN monitors
# probe containers by Docker DNS name; right after Watchtower recreates a
# container that name can briefly resolve to the old IP, which another
# container may already hold (2026-11-13 and 11-20: Energy Monitor "404" for
# ~7 min, answered by tallied). 8 retries rides that out; a real LAN outage
# still pages after ~9 min.
PUBLIC_MAXRETRIES = 2
LAN_MAXRETRIES = 8

# LAN monitors probe the *backend* over the docker bridge so we bypass
# nginx basic-auth and the LAN allowlist (Kuma is on the same network as
# the targets). Reports "is the service running" semantics rather than
# "is it reachable through nginx", which is more useful for ops.
LAN_MONITORS = [
    # Moved to k3s: probed at their NodePorts, which answer Docker and pods.
    ("Grafana", "http://192.168.1.179:30161/api/health"),
    ("Prometheus", "http://192.168.1.179:30160/-/healthy"),
    ("OpenSearch Dashboards", "http://192.168.1.179:30163/api/status"),
    ("OpenSearch API", "http://192.168.1.179:30162/_cluster/health"),
    ("Energy Monitor", "http://192.168.1.179:30122/api/health"),
    ("Daily Report", "http://192.168.1.179:30165/health"),
    # Wall display (wall.ops.markcheli.com, homelab-k8s apps/ambient-wall, since
    # 2026-12-23): MCheli/ambient-display's server; its NetworkPolicy admits the
    # Kuma pod and server.py the Host 192.168.1.179:30125.
    ("Wall display", "http://192.168.1.179:30125/healthz"),
    # No cAdvisor monitor since 2026-12-07: the Compose cAdvisor retired and the
    # kubelet's cAdvisor is a Prometheus target (Grafana alerts on a target down).
    # Postgres DBs intentionally not directly monitored — if any DB is
    # unhealthy its dependent app monitor will go down anyway, so DB-level
    # monitors would just produce duplicate alerts.
]


def save_status_page(api: UptimeKumaApi, slug: str, publicGroupList: list, **config_changes) -> dict:
    """Save a status page through Kuma's own socket event.

    uptime-kuma-api 1.2.1's save_status_page() first re-reads the page from
    Kuma's public JSON (/api/status-page/<slug>) and expects an "incident" key;
    Uptime Kuma 2.x returns "incidents", so it raises KeyError before saving
    anything (seen 2026-11-22 on Kuma 2.5.12). This sends the same
    [slug, config, imgDataUrl, publicGroupList] payload the library builds, but
    starts from the config Kuma itself reports so 2.x-only fields
    (autoRefreshInterval, rssTitle, ...) are kept.
    """
    config = api._call("getStatusPage", slug)["config"]
    config.update(config_changes)
    icon = config.get("icon") or "/icon.svg"
    # A tuple goes out as four socket.io arguments; a list arrives as a single
    # array, Kuma logs "No slug?" and never acks (timeout seen 2026-11-22).
    return api._call("saveStatusPage", (slug, config, icon, publicGroupList))


def add_monitor(api: UptimeKumaApi, **common) -> dict:
    """Create a monitor on Uptime Kuma 2.x.

    uptime-kuma-api 1.2.1 predates Kuma 2.0's NOT NULL `conditions` column, so
    api.add_monitor() fails with "SQLITE_CONSTRAINT: NOT NULL constraint failed:
    monitor.conditions" (2026-11-22, Kuma 2.5.12). This builds and validates the
    payload exactly as the library does, then adds the empty condition list the
    Kuma UI sends for a monitor without conditions.

    _build_monitor_data() has no pushToken argument (it makes up a token
    itself, "unexpected keyword argument" seen 2026-12-30), so a push
    monitor's own token is put in after it.
    """
    push_token = common.pop("pushToken", None)
    data = api._build_monitor_data(**common)
    if push_token:
        data["pushToken"] = push_token
    _convert_monitor_input(data)
    _check_arguments_monitor(data)
    data["conditions"] = []
    with api.wait_for_event(Event.MONITOR_LIST):
        return api._call("add", data)

def main() -> int:
    env = load_env()
    user = env.get("UPTIME_KUMA_ADMIN_USER", "admin")
    pw = env.get("UPTIME_KUMA_ADMIN_PASSWORD") or sys.exit(
        "UPTIME_KUMA_ADMIN_PASSWORD not in .env"
    )
    ntfy_token = env.get("NTFY_PUBLISH_TOKEN") or sys.exit("NTFY_PUBLISH_TOKEN not in .env")

    # Talk to Kuma directly (Docker bridge, or its k3s NodePort once it has
    # moved) so we don't depend on nginx / DNS being healthy (this script is
    # the bootstrap, after all).
    kuma_ip = ""
    try:
        kuma_ip = os.popen(
            "docker inspect uptime-kuma --format "
            "'{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' 2>/dev/null"
        ).read().strip()
    except Exception:
        pass
    if kuma_ip:
        kuma_url = f"http://{kuma_ip}:3001"
    else:
        kuma_url = "http://192.168.1.179:30164"   # k3s (MCheli/homelab-k8s apps/uptime-kuma)
    lan_monitors = LAN_MONITORS

    print(f"connecting to {kuma_url}")
    api = UptimeKumaApi(kuma_url, wait_events=2)

    # First-run setup: try setup(), ignore failure if admin already exists.
    try:
        api.setup(user, pw)
        print("first-run setup — admin created")
        time.sleep(1)
    except Exception as e:
        if "already" in str(e).lower() or "setup" in str(e).lower() or "exist" in str(e).lower():
            pass  # admin already exists, fine
        else:
            print(f"setup attempt: {e}")
    api.login(user, pw)
    print("login: ok")

    # Alerts go to the self-hosted ntfy (replaced SendGrid on 2026-10-31, which
    # had run out of credits). Kuma reaches it through its k3s NodePort and
    # authenticates with the write-only "alerts" user's token.
    existing = {n["name"]: n for n in api.get_notifications()}
    sg_name = "ntfy → homelab"
    sg_payload = {
        "type": NotificationType.NTFY,
        "name": sg_name,
        "isDefault": True,
        "applyExisting": True,
        "ntfyserverurl": "http://192.168.1.179:30105",  # ntfy in k3s (NodePort) since 2026-12-07
        "ntfytopic": "homelab",
        "ntfyPriority": 4,
        "ntfyAuthenticationMethod": "accessToken",
        "ntfyaccesstoken": ntfy_token,
    }
    if sg_name in existing:
        api.edit_notification(existing[sg_name]["id"], **sg_payload)
        sg_id = existing[sg_name]["id"]
        print(f"notification updated: {sg_name} (id={sg_id})")
    else:
        sg_id = api.add_notification(**sg_payload)["id"]
        print(f"notification created: {sg_name} (id={sg_id})")

    # Tags: 'public' vs 'lan' vs 'saas' so the status page can group them.
    existing_tags = {t["name"]: t for t in api.get_tags()}
    tag_ids = {}
    for tag, color in [("public", "#0096FF"), ("lan", "#888888"), ("saas", "#A020F0")]:
        if tag in existing_tags:
            tag_ids[tag] = existing_tags[tag]["id"]
        else:
            tag_ids[tag] = api.add_tag(name=tag, color=color)["id"]
        print(f"tag: {tag} (id={tag_ids[tag]})")

    # Monitors. Idempotent on monitor name.
    existing_monitors = {m["name"]: m for m in api.get_monitors()}

    def tag_once(name, mid, tag_id):
        """Tag a monitor unless it already carries that tag. add_monitor_tag
        adds another copy every time, so each re-run used to stack a duplicate
        (Grafana had six 'lan' tags by 2026-11-22). Best-effort."""
        have = {t.get("tag_id") for t in existing_monitors.get(name, {}).get("tags", [])}
        if tag_id in have:
            return
        try:
            api.add_monitor_tag(tag_id=tag_id, monitor_id=mid, value="")
        except Exception:
            pass

    def upsert_raw(name, common, tag_id):
        """Create or update one monitor by name, then tag it."""
        if name in existing_monitors:
            mid = existing_monitors[name]["id"]
            api.edit_monitor(mid, **common)
            print(f"  monitor updated: {name} (id={mid})")
        else:
            mid = add_monitor(api, **common)["monitorID"]
            print(f"  monitor created: {name} (id={mid})")
        tag_once(name, mid, tag_id)
        return mid

    def upsert_monitor(name, url, tag_id, maxretries=PUBLIC_MAXRETRIES,
                       accepted=("200-299", "300-399")):
        common = {
            "type": MonitorType.HTTP,
            "name": name,
            "url": url,
            "interval": 60,
            "retryInterval": 60,
            "maxretries": maxretries,
            "method": "GET",
            "timeout": 30,
            "accepted_statuscodes": list(accepted),
            "ignoreTls": False,
            "notificationIDList": {sg_id: True},
        }
        if name in existing_monitors:
            mid = existing_monitors[name]["id"]
            api.edit_monitor(mid, **common)
            print(f"  monitor updated: {name} (id={mid})")
        else:
            mid = add_monitor(api, **common)["monitorID"]
            print(f"  monitor created: {name} (id={mid})")
        tag_once(name, mid, tag_id)
        return mid

    def upsert_monitor_authed(name, url, tag_id, headers):
        """Variant for monitors that need an Authorization header."""
        common = {
            "type": MonitorType.HTTP,
            "name": name,
            "url": url,
            "interval": 300,
            "retryInterval": 60,
            "maxretries": 2,
            "method": "GET",
            "timeout": 30,
            "accepted_statuscodes": ["200-299", "300-399"],
            "ignoreTls": False,
            "headers": headers,
            "notificationIDList": {sg_id: True},
        }
        if name in existing_monitors:
            mid = existing_monitors[name]["id"]
            api.edit_monitor(mid, **common)
            print(f"  monitor updated: {name} (id={mid})")
        else:
            mid = add_monitor(api, **common)["monitorID"]
            print(f"  monitor created: {name} (id={mid})")
        tag_once(name, mid, tag_id)
        return mid

    print("public monitors:")
    public_ids = [upsert_monitor(n, u, tag_ids["public"]) for n, u in PUBLIC_MONITORS]
    print("lan monitors:")
    lan_ids = [
        upsert_monitor(n, u, tag_ids["lan"], maxretries=LAN_MAXRETRIES)
        for n, u in lan_monitors
    ]
    print("games portal monitors:")
    games_ids = []
    for n, u in GAMES_MONITORS:
        # 2xx only: /api/status answers 503 for "not where it should be".
        games_ids.append(upsert_monitor(n, u, tag_ids["public"], accepted=("200-299",)))
    public_ids.extend(games_ids)
    print("health dashboard monitors:")
    for n, u in HEALTH_MONITORS:
        public_ids.append(upsert_monitor(n, u, tag_ids["public"], accepted=("200-299",)))
    print("game servers (retired, kept paused):")
    game_common = {
        "interval": 60,
        "retryInterval": 60,
        "maxretries": PUBLIC_MAXRETRIES,
        "notificationIDList": {sg_id: True},
        # ARK and Minecraft were first created in the Kuma UI, which stores
        # dns_resolve_type as null. edit_monitor() merges the live record with
        # these fields and then validates dns_resolve_type for every monitor
        # type, so without this it raises "Unknown dns_resolve_type value: None"
        # (2026-11-22). "A" is the library's own default for new monitors.
        "dns_resolve_type": "A",
    }
    # ARK: a push monitor fed every minute by scripts/kuma-push-ark.sh on the
    # host (container running + 7777/udp bound), from 2026-12-07 until
    # 2026-12-16. It was a Docker-container monitor, which needed docker.sock
    # inside Kuma; GameDig's ASA protocol gets 403 from Epic, so it can't be
    # used instead. Since 2026-12-16 both game monitors are paused (the games
    # are off by default; GAMES_MONITORS above watch them through the portal)
    # and the push cron is off. Kept, not deleted, so their history stays and
    # they can come back. An edit leaves a paused monitor paused (Kuma
    # editMonitor restarts only active ones); pause_monitor below keeps it so.
    retired_game_ids = []
    ark_token = env.get("KUMA_ARK_PUSH_TOKEN")
    if ark_token:
        retired_game_ids.append(upsert_raw("ARK Server", {
            **game_common,
            "type": MonitorType.PUSH,
            "name": "ARK Server",
            "pushToken": ark_token,
            # A push is expected every 60 s; down after 90 s without one (or
            # at once when the script pushes status=down), then 2 retries.
            "interval": 90,
        }, tag_ids["public"]))
    else:
        print("  skipped ARK Server: KUMA_ARK_PUSH_TOKEN not in .env")
    retired_game_ids.append(upsert_raw("Minecraft Server", {
        **game_common,
        "type": MonitorType.GAMEDIG,
        "name": "Minecraft Server",
        "game": "minecraft",
        "hostname": "minecraft.markcheli.com",
        "port": 25565,
    }, tag_ids["public"]))
    for mid in retired_game_ids:
        api.pause_monitor(mid)
        print(f"  paused (retired): id={mid}")
    # Pi wall screen: its 4 AM update (MCheli/ambient-display kiosk/pi/nightly.sh)
    # pushes up when it is on the newest version, down when it refused one that
    # GitHub didn't sign or went back from one that didn't work. Down at once,
    # no retries; also down after three days without a word (a night can be
    # skipped after a power cut). Not on the public status page.
    print("Pi wall screen:")
    pi_token = env.get("KUMA_PI_WALL_PUSH_TOKEN")
    if pi_token:
        upsert_raw("Pi wall screen updates", {
            "type": MonitorType.PUSH,
            "name": "Pi wall screen updates",
            "pushToken": pi_token,
            "interval": 3 * 24 * 3600,
            "retryInterval": 60,
            "maxretries": 0,
            "notificationIDList": {sg_id: True},
        }, tag_ids["lan"])
    else:
        print("  skipped: KUMA_PI_WALL_PUSH_TOKEN not in .env")
    print("saas monitors:")
    saas_ids = []
    for n, u in SAAS_MONITORS:
        saas_ids.append(upsert_monitor(n, u, tag_ids["saas"]))

    # Public status page bundling all monitors.
    sp_slug = "homelab"
    pages = {p["slug"]: p for p in api.get_status_pages()}
    sp_payload = {
        "title": "homelab status",
        "description": (
            "Real-time health of public + LAN services running on the "
            "83rr-poweredge homelab. Probed every 60s by Uptime Kuma."
        ),
        "theme": "auto",
        "publicGroupList": [
            {
                "name": "Public services",
                "weight": 1,
                "monitorList": [
                    {"id": mid, "weight": idx} for idx, mid in enumerate(public_ids)
                ],
            },
            {
                "name": "LAN-only services",
                "weight": 2,
                "monitorList": [
                    {"id": mid, "weight": idx} for idx, mid in enumerate(lan_ids)
                ],
            },
            {
                "name": "External SaaS dependencies",
                "weight": 3,
                "monitorList": [
                    {"id": mid, "weight": idx} for idx, mid in enumerate(saas_ids)
                ],
            },
        ],
    }
    if sp_slug in pages:
        save_status_page(api, sp_slug, **sp_payload)
        print(f"status page updated: /{sp_slug}")
    else:
        api.add_status_page(sp_slug, sp_payload["title"])
        save_status_page(api, sp_slug, **sp_payload)
        print(f"status page created: /{sp_slug}")

    api.disconnect()
    print("\nall done. open https://status.markcheli.com/status/homelab")
    return 0


if __name__ == "__main__":
    sys.exit(main())
