#!/usr/bin/env python3
"""Create or update OpenSearch alerting monitors from monitors/*.json, matched by name.

- Default: for each file, PUT over the live monitor with the same name (keeping its id,
  so alert history stays attached), or POST it if there is none. Never deletes.
- --dry-run: change nothing; run every monitor once through
  _plugins/_alerting/monitors/_execute?dryrun=true and print, per trigger, whether it
  fired and the rendered ntfy message (or the error). Use it to check queries and
  trigger scripts compile before applying.
- Positional names limit it to those monitors, e.g. `nginx-5xx-burst container-died`.
- --ssh HOST runs the curl commands on HOST over ssh (e.g. from the Mac mini:
  --ssh 83rr-poweredge), since OpenSearch's NodePort (30162) doesn't answer LAN
  devices. Without it, run on the server from the repo root.

  python3 infrastructure/opensearch/config/alerting/apply-monitors.py [--dry-run] [--ssh HOST] [name ...]
"""
import glob
import json
import os
import shlex
import subprocess
import sys
from collections import Counter

HERE = os.path.dirname(os.path.abspath(__file__))
SSH = None
# OpenSearch in k3s (NodePort 30162, answers the host, not LAN devices).
OS_URL = os.environ.get("OPENSEARCH_URL", "http://192.168.1.179:30162")


def os_api(method, path, body=None):
    cmd = ["curl", "-s", "-m", "60", "-X", method,
           f"{OS_URL}{path}", "-H", "Content-Type: application/json"]
    if body is not None:
        cmd += ["--data-binary", "@-"]
    if SSH:
        cmd = ["ssh", SSH, shlex.join(cmd)]
    out = subprocess.run(cmd, input=json.dumps(body) if body is not None else None,
                         capture_output=True, text=True, check=True).stdout
    return json.loads(out) if out else {}


def live_by_name():
    hits = os_api("POST", "/_plugins/_alerting/monitors/_search",
                  {"size": 200, "query": {"match_all": {}}})["hits"]["hits"]
    names = [h["_source"].get("monitor", h["_source"])["name"] for h in hits]
    dupes = sorted(n for n, c in Counter(names).items() if c > 1)
    if dupes:
        print(f"WARNING: duplicate live monitor names {dupes}; only one of each gets updated. "
              "Delete the extras in OpenSearch Dashboards > Alerting.", file=sys.stderr)
    return dict(zip(names, hits))


def dry_run(name, monitor):
    r = os_api("POST", "/_plugins/_alerting/monitors/_execute?dryrun=true", monitor)
    ok = True
    if r.get("error") or (r.get("input_results") or {}).get("error"):
        print(f"{name}: FAILED {r.get('error') or r['input_results']['error']}")
        return False
    for res in r["input_results"]["results"]:
        print(f"{name}: input hits={res['hits']['total']['value']}")
    for trig in r.get("trigger_results", {}).values():
        err = trig.get("error")
        print(f"  trigger {trig['name']}: {'ERROR ' + str(err) if err else ('FIRED' if trig.get('triggered') else 'not triggered')}")
        ok = ok and not err
        for a in trig.get("action_results", {}).values():
            if a.get("error"):
                print(f"    action ERROR: {a['error']}")
                ok = False
                continue
            msg = (a.get("output") or {}).get("message", "")
            try:
                n = json.loads(msg)   # the ntfy publish body must stay valid JSON
                print(f"    priority {n.get('priority')} tags {n.get('tags')}\n    title: {n.get('title')}")
                print("    " + n.get("message", "").replace("\n", "\n    "))
            except ValueError as e:
                print(f"    rendered message is NOT valid JSON ({e}):\n{msg}")
                ok = False
    return ok


def main():
    global SSH
    args = sys.argv[1:]
    if "-h" in args or "--help" in args:
        print(__doc__.strip())
        return
    if "--ssh" in args:
        i = args.index("--ssh")
        if i + 1 >= len(args) or args[i + 1].startswith("--"):
            sys.exit("--ssh needs a host, e.g. --ssh 83rr-poweredge")
        SSH = args[i + 1]
        del args[i:i + 2]
    dry = "--dry-run" in args
    # A mistyped flag or name must stop here: without --dry-run and names this applies every monitor.
    unknown = [a for a in args if a.startswith("-") and a != "--dry-run"]
    if unknown:
        sys.exit(f"unknown option {' '.join(unknown)}; nothing was applied (see --help)")
    names = [a for a in args if not a.startswith("-")]
    files = sorted(glob.glob(os.path.join(HERE, "monitors", "*.json")))
    missing = sorted(set(names) - {os.path.basename(f)[:-5] for f in files})
    if missing:
        sys.exit(f"no monitors/*.json named {' '.join(missing)}; nothing was applied")
    if names:
        files = [f for f in files if os.path.basename(f)[:-5] in names]
    live = {} if dry else live_by_name()
    failed = False
    for f in files:
        m = json.load(open(f, encoding="utf-8"))
        name = m["name"]
        if dry:
            failed |= not dry_run(name, m)
            continue
        h = live.get(name)
        if h:
            r = os_api("PUT", f"/_plugins/_alerting/monitors/{h['_id']}"
                       f"?if_seq_no={h['_seq_no']}&if_primary_term={h['_primary_term']}", m)
        else:
            r = os_api("POST", "/_plugins/_alerting/monitors", m)
        print(f"{name}: {'updated' if h else 'created'} {r.get('_id', 'FAILED ' + json.dumps(r)[:300])}")
        failed |= "_id" not in r
    sys.exit(1 if failed else 0)


if __name__ == "__main__":
    main()
