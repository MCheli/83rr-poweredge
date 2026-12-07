#!/usr/bin/env python3
"""Open or end an Uptime Kuma maintenance window for named monitors, so a
planned stop (a k3s move, an upgrade) doesn't push "Down" to Mark's phone.

A monitor in maintenance records MAINTENANCE beats and sends no
notification; ending the window sends no "Up" either. Pausing a monitor
instead would push "Up" when it is resumed.

    venv/bin/python scripts/kuma-maintenance.py start "ARK move" "ARK Server"   # prints the id
    venv/bin/python scripts/kuma-maintenance.py end <id>
    venv/bin/python scripts/kuma-maintenance.py list

Run on the server (Kuma answers the host: its Docker address, or the k3s
NodePort 30164 once it has moved). Credentials from ~/83rr-poweredge/.env
(UPTIME_KUMA_ADMIN_USER / UPTIME_KUMA_ADMIN_PASSWORD), never printed.
"""
import os
import sys
from pathlib import Path

from uptime_kuma_api import MaintenanceStrategy, UptimeKumaApi


def env() -> dict:
    out = {}
    for line in (Path(__file__).resolve().parent.parent / ".env").read_text().splitlines():
        if "=" in line and not line.lstrip().startswith("#"):
            k, _, v = line.partition("=")
            out[k.strip()] = v.strip().strip("\"'")
    return out


def kuma_url() -> str:
    ip = os.popen("docker inspect uptime-kuma --format "
                  "'{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' 2>/dev/null").read().strip()
    return f"http://{ip}:3001" if ip else "http://192.168.1.179:30164"


def main() -> int:
    if len(sys.argv) < 2 or sys.argv[1] not in ("start", "end", "list"):
        print(__doc__)
        return 2
    e = env()
    api = UptimeKumaApi(kuma_url(), wait_events=1)
    api.login(e.get("UPTIME_KUMA_ADMIN_USER", "admin"), e["UPTIME_KUMA_ADMIN_PASSWORD"])
    try:
        cmd = sys.argv[1]
        if cmd == "list":
            for m in api.get_maintenances():
                print(m["id"], m["status"], m["title"])
        elif cmd == "start":
            title, names = sys.argv[2], sys.argv[3:]
            by_name = {m["name"]: m["id"] for m in api.get_monitors()}
            missing = [n for n in names if n not in by_name]
            if not names or missing:
                print(f"unknown monitor(s): {missing or 'none given'}", file=sys.stderr)
                return 1
            r = api.add_maintenance(title=title, strategy=MaintenanceStrategy.MANUAL, active=True,
                                    description="planned stop (scripts/kuma-maintenance.py)")
            mid = r["maintenanceID"]
            api.add_monitor_maintenance(mid, [{"id": by_name[n]} for n in names])
            print(mid)
        else:
            api.delete_maintenance(int(sys.argv[2]))
            print(f"maintenance {sys.argv[2]} ended")
    finally:
        api.disconnect()
    return 0


if __name__ == "__main__":
    sys.exit(main())
