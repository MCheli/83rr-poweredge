#!/bin/bash
# k8s-move-p7.sh — move OpenClaw, Minecraft, ARK, Plex and Seafile from Compose
# to k3s (phase 7; MCheli/homelab-k8s apps/<app>, staged there at replicas 0).
# Run on the server as mcheli (passwordless sudo during the move):
#
#   scripts/k8s-move-p7.sh secrets  APP   # k8s Secret(s) from .env; checksums vs the container
#   scripts/k8s-move-p7.sh presync  APP   # copy the data into the PVC while Compose runs
#   scripts/k8s-move-p7.sh cutover  APP   # stop Compose, final sync, compare, start the pod,
#                                         # check, switch nginx; rolls back by itself on a failure
#   scripts/k8s-move-p7.sh rollback APP   # pod to 0, Compose service up, nginx back
#   scripts/k8s-move-p7.sh check    APP   # the function checks only (both sides)
#
# APP: openclaw | minecraft | asa | plex | seafile
#
# Data: OpenClaw (hostPath, in place) and Seafile's /storage/seafile (hostPath)
# are never copied; Minecraft, ARK and Plex are rsynced into their PVCs
# (presync while running, final sync stopped, sha256 of every file compared);
# Seafile's MariaDB moves by dump and restore with Seafile stopped (exact
# per-table row counts compared). The Compose volumes are never written:
# they are the rollback copies.
#
# Players and viewers first: cutover refuses while anyone is on a game server
# or watching Plex (WAIT=1 makes it wait up to 2 h instead). Game worlds are
# saved over RCON before the container stops.
#
# nginx: the cutover edits infrastructure/nginx/conf.d/production.conf in the
# checkout (upstream -> 192.168.1.179:<port>), runs nginx -t and reloads; the
# PR with the same edit follows, then `git checkout -- <file> && git pull`.
set -uo pipefail
REPO=${REPO:-$HOME/83rr-poweredge}
cd "$REPO" || exit 1
DC="docker compose -f docker-compose.yml -f docker-compose.prod.yml"
DC_OC="docker compose -f infrastructure/openclaw/docker-compose.yml"
CONF=infrastructure/nginx/conf.d/production.conf
NODE=192.168.1.179
W=/tmp/k8s-move-p7
mkdir -p "$W"; chmod 700 "$W"
VOL=/data/docker/volumes
log() { echo "$(date -u +%T) $*"; }
die() { log "FAILED: $*"; exit 1; }

envval() {  # value of KEY in a .env-style file, surrounding quotes removed (as compose does)
    local v; v=$(grep -E "^$1=" "${2:-.env}" | tail -1 | cut -d= -f2-)
    v=${v%\"}; v=${v#\"}; v=${v%\'}; v=${v#\'}; printf '%s' "$v"
}

# ---------------------------------------------------------------- k8s helpers
pvc_path() {
    local pv; pv=$(kubectl -n "$1" get pvc "$2" -o jsonpath='{.spec.volumeName}' 2>/dev/null)
    [ -n "$pv" ] || return 1
    kubectl get pv "$pv" -o jsonpath='{.spec.hostPath.path}{.spec.local.path}'
}
bind_pvc() {  # ns pvc: a throwaway pod binds a WaitForFirstConsumer claim
    [ -n "$(pvc_path "$1" "$2" 2>/dev/null)" ] && return 0
    kubectl -n "$1" run pvc-bind --restart=Never --image=busybox:1.37 \
        --overrides='{"spec":{"securityContext":{"runAsUser":1000,"runAsGroup":1000,"runAsNonRoot":true,"seccompProfile":{"type":"RuntimeDefault"}},"containers":[{"name":"pvc-bind","image":"busybox:1.37","command":["true"],"volumeMounts":[{"name":"d","mountPath":"/d"}],"securityContext":{"allowPrivilegeEscalation":false,"capabilities":{"drop":["ALL"]}}}],"volumes":[{"name":"d","persistentVolumeClaim":{"claimName":"'"$2"'"}}]}}' >/dev/null
    kubectl -n "$1" wait --for=jsonpath='{.status.phase}'=Succeeded pod/pvc-bind --timeout=180s >/dev/null
    kubectl -n "$1" delete pod pvc-bind --wait=true >/dev/null
    [ -n "$(pvc_path "$1" "$2")" ]
}
scale() {  # ns deploy n
    kubectl -n "$1" scale "deploy/$2" --replicas="$3" >/dev/null
    if [ "$3" = 0 ]; then
        kubectl -n "$1" wait --for=delete pod -l "app.kubernetes.io/name=$2" --timeout=240s >/dev/null 2>&1 || true
    fi
}
wait_ready() {  # ns deploy timeout_s
    local end=$(( $(date +%s) + $3 ))
    while [ "$(date +%s)" -lt "$end" ]; do
        [ "$(kubectl -n "$1" get deploy "$2" -o jsonpath='{.status.readyReplicas}' 2>/dev/null)" = 1 ] && return 0
        sleep 5
    done
    kubectl -n "$1" get pods -o wide; kubectl -n "$1" logs "deploy/$2" --tail=40 2>&1 | cut -c1-240
    return 1
}
kx() { kubectl -n "$1" exec "deploy/$2" -- "${@:3}"; }

# Secret NAME in NS from "SECRETKEY=ENVKEY" pairs read from FILE, then compare
# the sha256 of each value with the running container's env (CONTAINER VAR).
make_secret() {  # ns name file container "SKEY=EKEY[:CVAR]" ...
    local ns=$1 name=$2 file=$3 ctr=$4; shift 4
    local tmp; tmp=$(mktemp "$W/env.XXXXXX"); chmod 600 "$tmp"
    local p skey ekey cvar
    for p in "$@"; do
        skey=${p%%=*}; ekey=${p#*=}; ekey=${ekey%%:*}
        printf '%s=%s\n' "$skey" "$(envval "$ekey" "$file")" >> "$tmp"
    done
    kubectl -n "$ns" create secret generic "$name" --from-env-file="$tmp" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
    shred -u "$tmp" 2>/dev/null || rm -f "$tmp"
    local bad=0 a b
    for p in "$@"; do
        skey=${p%%=*}; cvar=${p#*:}; [ "$cvar" = "$p" ] && cvar=$skey
        a=$(kubectl -n "$ns" get secret "$name" -o jsonpath="{.data.$skey}" | base64 -d | sha256sum | cut -c1-16)
        b=$(docker exec "$ctr" printenv "$cvar" | tr -d '\n' | sha256sum | cut -c1-16)
        if [ "$a" = "$b" ]; then log "  secret $ns/$name $skey: checksum matches $ctr \$$cvar"
        else log "  secret $ns/$name $skey: MISMATCH with $ctr \$$cvar"; bad=1; fi
    done
    return $bad
}

# ---------------------------------------------------------------- data helpers
sync_into() {  # src dst
    sudo mkdir -p "$2"
    sudo rsync -aHAX --numeric-ids --delete "$1/" "$2/"
}
tree_sums() {  # dir out: sha256 of every regular file, plus counts by type
    sudo sh -c "cd '$1' && find . -type f -print0 | sort -z | xargs -0 -r sha256sum" > "$2"
    sudo sh -c "cd '$1' && printf 'files %s dirs %s links %s\n' \$(find . -type f | wc -l) \$(find . -type d | wc -l) \$(find . -type l | wc -l)" >> "$2"
}
compare_trees() {  # src dst label
    tree_sums "$1" "$W/$3.src.sums"; tree_sums "$2" "$W/$3.dst.sums"
    if cmp -s "$W/$3.src.sums" "$W/$3.dst.sums"; then
        log "  $3: identical ($(tail -1 "$W/$3.dst.sums"), sha256 of every file)"; return 0
    fi
    log "  $3: DIFFERENT"; diff "$W/$3.src.sums" "$W/$3.dst.sums" | head -20; return 1
}

# ---------------------------------------------------------------- nginx
nginx_set() {  # old-line new-line (exact upstream server lines)
    grep -qF "$1" "$CONF" || { grep -qF "$2" "$CONF" && return 0; die "nginx line not found: $1"; }
    cp "$CONF" "$W/production.conf.bak.$(date +%s)"
    sed -i "s|$1|$2|" "$CONF"
    if ! docker exec nginx nginx -t >/dev/null 2>&1; then
        docker exec nginx nginx -t; sed -i "s|$2|$1|" "$CONF"; die "nginx -t failed; reverted"
    fi
    docker exec nginx nginx -s reload >/dev/null 2>&1
    log "  nginx: '$1' -> '$2', reloaded"
}

# ---------------------------------------------------------------- app: openclaw
OC=infrastructure/openclaw
oc_check() {
    local np; np=$(curl -s -o /dev/null -w '%{http_code}' -m 10 "http://$NODE:30200/healthz")
    local pub; pub=$(curl -sk -o /dev/null -w '%{http_code}' -m 10 --resolve openclaw.ops.markcheli.com:443:127.0.0.1 https://openclaw.ops.markcheli.com/)
    log "  openclaw: NodePort /healthz $np; openclaw.ops / via nginx $pub (from the host: 403 = LAN allowlist, nginx answered)"
    [ "$np" = 200 ]
}
oc_trusted_proxy() {  # add 10.42.0.1/32 (NodePort traffic from nginx arrives as cni0)
    local f=$OC/openclaw-home/openclaw.json
    cp -p "$f" "$f.pre-k3s-$(date +%F)"
    python3 - "$f" <<'EOF'
import json, sys
p = sys.argv[1]; d = json.load(open(p))
tp = d["gateway"].setdefault("trustedProxies", [])
if "10.42.0.1/32" not in tp:
    tp.append("10.42.0.1/32")
    json.dump(d, open(p, "w"), indent=2); open(p, "a").write("\n")
print("trustedProxies:", tp)
EOF
}
oc_rollback() {
    log "ROLLBACK openclaw"; scale openclaw openclaw 0
    $DC_OC --profile legacy-k8s-moved up -d openclaw
    nginx_set "server $NODE:30200;" "server openclaw:18789;"
}
oc_cutover() {
    local t0; t0=$(date +%s)
    $DC_OC stop openclaw || die "compose stop"
    oc_trusted_proxy
    scale openclaw openclaw 1
    if ! wait_ready openclaw openclaw 420; then oc_rollback; die "pod not ready"; fi
    nginx_set "server openclaw:18789;" "server $NODE:30200;"
    if ! oc_check; then oc_rollback; die "check"; fi
    kubectl -n openclaw logs deploy/openclaw --since=10m 2>/dev/null | grep -iE 'discord' | grep -viE 'token' | tail -3 | cut -c1-200
    log "openclaw: in k3s after $(( $(date +%s) - t0 )) s"
}

# ---------------------------------------------------------------- app: minecraft
MC_SRC=$VOL/83rr-poweredge_minecraft_data_local/_data
mc_players() {  # prints the online count, from whichever side runs
    local out
    if [ "$(docker inspect -f '{{.State.Running}}' minecraft 2>/dev/null)" = true ]; then out=$(docker exec minecraft rcon-cli list 2>&1)
    else out=$(kx minecraft minecraft rcon-cli list 2>&1); fi
    echo "$out" | sed -n 's/.*There are \([0-9]*\) of.*/\1/p'
}
mc_rollback() { log "ROLLBACK minecraft"; scale minecraft minecraft 0; $DC --profile legacy-k8s-moved up -d minecraft; }
mc_cutover() {
    local dst t0 seed1 seed2 n
    dst=$(pvc_path minecraft minecraft-data) || die "presync first"
    wait_empty mc_players minecraft
    seed1=$(docker exec minecraft rcon-cli seed | tr -d '\r')
    docker exec minecraft rcon-cli say "Server moves now, back in about 2 minutes." >/dev/null
    docker exec minecraft rcon-cli save-all flush >/dev/null || die "save-all"
    log "  minecraft: world saved; $seed1"
    t0=$(date +%s)
    $DC stop minecraft || die "compose stop"
    sync_into "$MC_SRC" "$dst"; sudo chown 1000:1000 "$dst"
    if ! compare_trees "$MC_SRC" "$dst" minecraft; then mc_rollback; die "data compare"; fi
    scale minecraft minecraft 1
    if ! wait_ready minecraft minecraft 900; then mc_rollback; die "pod not ready"; fi
    seed2=$(kx minecraft minecraft rcon-cli seed | tr -d '\r')
    n=$(mc_players)
    log "  minecraft: pod $seed2; players online: ${n:-?}; game-protocol query: $(mc_query)"
    if [ "$seed1" != "$seed2" ] || [ -z "$n" ]; then mc_rollback; die "world/RCON check"; fi
    log "minecraft: in k3s after $(( $(date +%s) - t0 )) s"
}
mc_query() {  # Server List Ping on the public port, through the hostPort DNAT
    python3 - <<'EOF'
import json, socket, struct
def varint(n):
    out = b""
    while True:
        b = n & 0x7F; n >>= 7
        out += bytes([b | (0x80 if n else 0)])
        if not n: return out
def pkt(b): return varint(len(b)) + b
host = "192.168.1.179"
s = socket.create_connection((host, 25565), timeout=10)
s.sendall(pkt(b"\x00" + varint(767) + varint(len(host)) + host.encode() + struct.pack(">H", 25565) + varint(1)) + pkt(b"\x00"))
data = b""
while True:
    c = s.recv(65536)
    if not c: break
    data += c
    try:
        i = data.index(b"{"); d = json.loads(data[i:].decode()); break
    except Exception: continue
print(f"{d['version']['name']}, {d['players']['online']}/{d['players']['max']} players")
EOF
}

# ---------------------------------------------------------------- app: asa
ASA_SAVE=/home/gameserver/server-files/ShooterGame/Saved/SavedArks/TheIsland_WP/TheIsland_WP.ark
asa_players() {  # online count
    local out
    if [ "$(docker inspect -f '{{.State.Running}}' asa 2>/dev/null)" = true ]; then out=$(docker exec asa asa-ctrl rcon --exec ListPlayers 2>&1)
    else out=$(kx asa asa asa-ctrl rcon --exec ListPlayers 2>&1); fi
    if echo "$out" | grep -qi 'no players'; then echo 0; return; fi
    echo "$out" | grep -cE '^[0-9]+\.'
}
asa_src_dirs() { echo "server-files:asa_server_files steam:asa_steam steamcmd:asa_steamcmd cluster-shared:asa_cluster_shared"; }
asa_sync() {  # dst
    local p
    for p in $(asa_src_dirs); do sync_into "$VOL/83rr-poweredge_${p#*:}/_data" "$1/${p%%:*}"; done
}
asa_rollback() { log "ROLLBACK asa"; scale asa asa 0; $DC --profile legacy-k8s-moved up -d asa; }
asa_cutover() {
    local dst t0 before after p
    dst=$(pvc_path asa asa-data) || die "presync first"
    wait_empty asa_players asa
    docker exec asa asa-ctrl rcon --exec "Broadcast Server moves now, back in about 15 minutes." >/dev/null 2>&1
    before=$(docker exec asa stat -c %Y "$ASA_SAVE")
    docker exec asa asa-ctrl rcon --exec SaveWorld >/dev/null 2>&1 || die "SaveWorld"
    for _ in $(seq 1 30); do
        after=$(docker exec asa stat -c %Y "$ASA_SAVE"); [ "$after" != "$before" ] && break; sleep 2
    done
    [ "$after" != "$before" ] || die "save file did not change after SaveWorld"
    sleep 5; log "  asa: world saved ($(date -u -d @"$after" +%T))"
    t0=$(date +%s)
    # ARK ignores SIGTERM; the world is saved, compose's grace (120 s) ends in SIGKILL.
    $DC stop asa || die "compose stop"
    asa_sync "$dst"
    for p in $(asa_src_dirs); do
        compare_trees "$VOL/83rr-poweredge_${p#*:}/_data" "$dst/${p%%:*}" "asa-${p%%:*}" || { asa_rollback; die "data compare"; }
    done
    sudo sha256sum "$dst/server-files/${ASA_SAVE#/home/gameserver/server-files/}" | cut -c1-16 > "$W/asa.save.sha"
    command -v conntrack >/dev/null && sudo conntrack -D -p udp --dport 7777 >/dev/null 2>&1
    scale asa asa 1
    if ! wait_ready asa asa 2700; then asa_rollback; die "pod not ready (7777/udp not bound)"; fi
    asa_check || { asa_rollback; die "check"; }
    log "asa: in k3s after $(( $(date +%s) - t0 )) s"
}
asa_check() {
    local n dnat lg
    n=$(asa_players)
    dnat=$(sudo iptables -t nat -S 2>/dev/null | grep -c -- '-p udp -m udp --dport 7777 -j DNAT')
    lg=$(kx asa asa sh -c 'tail -c 200000 /home/gameserver/server-files/ShooterGame/Saved/Logs/ShooterGame.log' 2>/dev/null | tr -d '\r' | grep -E 'Full Startup|Server: "|has successfully started' | tail -2 | cut -c1-160)
    log "  asa: RCON ListPlayers -> ${n:-?} online; hostPort DNAT rules for 7777: $dnat; log: ${lg:-none}"
    [ -n "$n" ] && [ "$dnat" -ge 1 ]
}

# ---------------------------------------------------------------- app: plex
PLEX_REL="Library/Application Support/Plex Media Server"
PLEX_SRC=$VOL/83rr-poweredge_plex_config/_data
plex_token() {  # from the live Preferences.xml (never printed)
    local dir=$PLEX_SRC; [ "${1:-}" = k3s ] && dir=$(pvc_path plex plex-config)
    sudo cat "$dir/$PLEX_REL/Preferences.xml" | sed -n 's/.*PlexOnlineToken="\([^"]*\)".*/\1/p'
}
plex_get() {  # path [k3s|compose]: GET on 127.0.0.1:32400 with the token in a header (curl -K from stdin)
    printf 'header = "X-Plex-Token: %s"\nheader = "Accept: application/json"\n' "$(plex_token "${2:-compose}")" |
        curl -s -m 20 -K - "http://127.0.0.1:32400$1"
}
plex_sessions() { plex_get /status/sessions "${1:-compose}" | python3 -c 'import sys,json; print(json.load(sys.stdin)["MediaContainer"]["size"])'; }
plex_counts() {  # one line per library section: key title type count
    local side=${1:-compose} keys k
    keys=$(plex_get /library/sections "$side" | python3 -c 'import sys,json; [print(d["key"], d["type"], d["title"].replace(" ","_")) for d in json.load(sys.stdin)["MediaContainer"]["Directory"]]')
    while read -r k t title; do
        printf '%s %s %s %s\n' "$k" "$title" "$t" "$(plex_get "/library/sections/$k/all?X-Plex-Container-Start=0&X-Plex-Container-Size=0" "$side" | python3 -c 'import sys,json; print(json.load(sys.stdin)["MediaContainer"]["totalSize"])')"
    done <<< "$keys"
}
plex_stream() {  # start a stream: first MB of the first movie's file through Plex (direct play), 206 expected
    local side=${1:-compose} sec part
    sec=$(plex_counts "$side" | awk '$3=="movie"{print $1; exit}')
    part=$(plex_get "/library/sections/$sec/all?X-Plex-Container-Start=0&X-Plex-Container-Size=1" "$side" |
        python3 -c 'import sys,json; m=json.load(sys.stdin)["MediaContainer"]["Metadata"][0]; print(m["Media"][0]["Part"][0]["key"])')
    printf 'header = "X-Plex-Token: %s"\nheader = "Range: bytes=0-1048575"\n' "$(plex_token "$side")" |
        curl -s -m 30 -K - -o /dev/null -w '%{http_code} %{size_download}' "http://127.0.0.1:32400$part"
}
plex_public() {  # unauthenticated requests through nginx must be refused (401), /identity open
    printf 'identity %s, library without token %s' \
        "$(curl -sk -o /dev/null -w '%{http_code}' -m 10 --resolve videos.markcheli.com:443:127.0.0.1 https://videos.markcheli.com/identity)" \
        "$(curl -sk -o /dev/null -w '%{http_code}' -m 10 --resolve videos.markcheli.com:443:127.0.0.1 https://videos.markcheli.com/library/sections)"
}
plex_rollback() {
    log "ROLLBACK plex"; scale plex plex 0; $DC --profile legacy-k8s-moved up -d plex
    nginx_set "server $NODE:32400;" "server plex:32400;"
}
plex_cutover() {
    local dst t0 n
    dst=$(pvc_path plex plex-config) || die "presync first"
    wait_empty plex_sessions plex
    plex_counts compose > "$W/plex.counts.before"; log "  plex libraries before: $(tr '\n' ';' < "$W/plex.counts.before")"
    log "  plex stream before: $(plex_stream compose)"
    t0=$(date +%s)
    $DC stop plex || die "compose stop"
    sync_into "$PLEX_SRC" "$dst"
    if ! compare_trees "$PLEX_SRC" "$dst" plex; then plex_rollback; die "data compare"; fi
    scale plex plex 1
    if ! wait_ready plex plex 300; then plex_rollback; die "pod not ready"; fi
    # nginx resolves plex:32400 only while the container exists; the IP works now.
    nginx_set "server plex:32400;" "server $NODE:32400;"
    sleep 5
    plex_counts k3s > "$W/plex.counts.after"
    log "  plex libraries after:  $(tr '\n' ';' < "$W/plex.counts.after")"
    if ! cmp -s "$W/plex.counts.before" "$W/plex.counts.after"; then plex_rollback; die "library counts differ"; fi
    log "  plex stream after: $(plex_stream k3s); public: $(plex_public)"
    case "$(plex_public)" in *"identity 200, library without token 401"*) ;; *) plex_rollback; die "public auth check";; esac
    log "plex: in k3s after $(( $(date +%s) - t0 )) s"
}

# ---------------------------------------------------------------- app: seafile
# Data in place (/storage/seafile, hostPath); MariaDB by dump + restore.
SF_DBS="ccnet_db seafile_db seahub_db"
SF_USER="'seafile'@'%.%.%.%'"
SF_REHEARSAL=/storage/seafile-k3s-rehearsal
db_old() { docker exec -i seafile-db sh -c 'exec mariadb -uroot -p"$MYSQL_ROOT_PASSWORD" "$@"' sh "$@"; }
db_new() { kubectl -n seafile exec -i deploy/seafile-db -- sh -c 'exec mariadb -uroot -p"$MARIADB_ROOT_PASSWORD" "$@"' sh "$@"; }
dump_old() {
    docker exec seafile-db sh -c 'exec mariadb-dump -uroot -p"$MYSQL_ROOT_PASSWORD" --single-transaction --routines --triggers --events --add-drop-database --databases '"$SF_DBS"
}
row_counts() {  # db_old|db_new: exact COUNT(*) of every base table in the three databases
    "$1" -N -e "SELECT CONCAT('SELECT ''', table_schema, '.', table_name, ''', COUNT(*) FROM \`', table_schema, '\`.\`', table_name, '\`;') FROM information_schema.tables WHERE table_schema IN ('ccnet_db','seafile_db','seahub_db') AND table_type='BASE TABLE' ORDER BY table_schema, table_name" |
        "$1" -N
}
sf_restore() {  # dump the Compose DB into the k3s one (drops and recreates the three databases), copy the user
    local f="$W/seafile-dump.sql"
    ( umask 077; dump_old > "$f" ) || return 1
    log "  seafile: dump $(du -h "$f" | cut -f1), $(grep -c '^INSERT' "$f") INSERT lines"
    db_new < "$f" || return 1
    # The seafile account with the same password hash and grants (never printed).
    { echo "DROP USER IF EXISTS $SF_USER;"
      db_old -N -e "SHOW CREATE USER $SF_USER" | sed 's/$/;/'
      db_old -N -e "SHOW GRANTS FOR $SF_USER" | sed 's/$/;/'
      echo "FLUSH PRIVILEGES;"; } | db_new || return 1
    row_counts db_old > "$W/sf.rows.old"; row_counts db_new > "$W/sf.rows.new"
    if cmp -s "$W/sf.rows.old" "$W/sf.rows.new"; then
        log "  seafile DB: $(wc -l < "$W/sf.rows.new") tables, exact row counts identical ($(awk '{s+=$2} END {print s}' "$W/sf.rows.new") rows)"
    else
        log "  seafile DB: row counts DIFFER"; diff "$W/sf.rows.old" "$W/sf.rows.new" | head; return 1
    fi
    [ "$(db_old -N -e "SHOW GRANTS FOR $SF_USER" | sha256sum)" = "$(db_new -N -e "SHOW GRANTS FOR $SF_USER" | sha256sum)" ] &&
        log "  seafile DB: user $SF_USER and grants identical"
}
# Function check against BASE (a URL; the Host header is files.markcheli.com):
# ping, the admin's list of ALL libraries, the AI Context library through its
# read-only repo token, and the sha256 of its README.md downloaded through the
# fileserver (/seafhttp). One line of facts; the caller compares two runs.
sf_check() {
    SF_BASE=$1 python3 - <<'EOF'
import hashlib, json, os, re, ssl, urllib.parse, urllib.request
base = os.environ["SF_BASE"]
env = {}
for line in open(os.path.expanduser("~/83rr-poweredge/.env")):
    k, _, v = line.strip().partition("=")
    env[k] = v.strip("\"'")
ctx = ssl.create_default_context(); ctx.check_hostname = False; ctx.verify_mode = ssl.CERT_NONE
def req(path, token=None, data=None, raw=False):
    url = path if path.startswith("http") else base + path
    h = {"Host": "files.markcheli.com", "X-Forwarded-Proto": "https", "Accept": "application/json"}
    if token: h["Authorization"] = f"Token {token}"
    r = urllib.request.urlopen(urllib.request.Request(url, data=data, headers=h), timeout=60, context=ctx)
    b = r.read()
    return b if raw else json.loads(b)
out = {"ping": req("/api2/ping/", raw=True).decode().strip('"')}
tok = req("/api2/auth-token/", data=urllib.parse.urlencode(
    {"username": env["SEAFILE_ADMIN_EMAIL"], "password": env["SEAFILE_ADMIN_PASSWORD"]}).encode())["token"]
libs = req("/api/v2.1/admin/libraries/?page=1&per_page=1000", tok)["repos"]
out["libraries"] = len(libs)
out["libraries_sha"] = hashlib.sha256(json.dumps(sorted((l["id"], l["name"]) for l in libs)).encode()).hexdigest()[:12]
rt = env["HOMELAB_MCP_SEAFILE_TOKEN"]
info = req("/api/v2.1/via-repo-token/repo-info/", rt)
out["ai_context"] = f'{info.get("repo_name")} files={info.get("file_count")}'
top = req("/api/v2.1/via-repo-token/dir/?path=/", rt)
out["top_entries"] = len(top.get("dirent_list", top if isinstance(top, list) else []))
link = req("/api/v2.1/via-repo-token/download-link/?path=/README.md", rt)
link = link if isinstance(link, str) else link.get("url") or link.get("download_link")
path = re.sub(r"^https?://[^/]+", "", link)
data = req(base + path, raw=True)
out["readme"] = f"{len(data)} bytes sha256 {hashlib.sha256(data).hexdigest()[:16]}"
print(json.dumps(out, sort_keys=True))
EOF
}
SF_PUBLIC=https://127.0.0.1
sf_rollback() {
    log "ROLLBACK seafile"
    local d; for d in seafile-notification seafile seafile-redis seafile-db; do scale seafile "$d" 0; done
    $DC --profile legacy-k8s-moved up -d seafile-db seafile-redis seafile seafile-notification
    nginx_set "server $NODE:30201;" "server seafile:80;"
    nginx_set "set \$seafile_notification_backend http://$NODE:30202;" "set \$seafile_notification_backend http://seafile-notification:8083;"
}
sf_rehearsal_pod() {  # a bare pod (not in git, Argo CD leaves it alone) on the copy of the data
    kubectl -n seafile get deploy seafile -o json | python3 -c '
import json, sys
d = json.load(sys.stdin)["spec"]["template"]
d["metadata"]["labels"]["role"] = "rehearsal"
c = d["spec"]["containers"][0]
c["env"] = [e for e in c["env"] if e["name"] not in ("ENABLE_NOTIFICATION_SERVER", "INNER_NOTIFICATION_SERVER_URL", "NOTIFICATION_SERVER_URL")]
c["env"].append({"name": "ENABLE_NOTIFICATION_SERVER", "value": "false"})
d["spec"]["volumes"] = [{"name": "shared", "hostPath": {"path": "'"$SF_REHEARSAL"'", "type": "Directory"}}]
print(json.dumps({"apiVersion": "v1", "kind": "Pod", "metadata": {"name": "seafile-rehearsal", "namespace": "seafile", "labels": d["metadata"]["labels"]}, "spec": d["spec"]}))' |
        kubectl apply -f - >/dev/null
}
sf_rehearse() {
    log "seafile rehearsal: copy of /storage/seafile, k3s MariaDB restored from a live dump, Compose untouched"
    scale seafile seafile-db 1; wait_ready seafile seafile-db 300 || die "seafile-db not ready"
    scale seafile seafile-redis 1; wait_ready seafile seafile-redis 120 || die "seafile-redis not ready"
    sf_restore || die "restore"
    sudo rsync -aHAX --numeric-ids --delete /storage/seafile/ "$SF_REHEARSAL/"
    compare_trees /storage/seafile/seafile/seafile-data "$SF_REHEARSAL/seafile/seafile-data" seafile-data || log "  (live data moved during the copy; the cutover uses the folder in place)"
    sf_rehearsal_pod
    kubectl -n seafile wait --for=condition=Ready pod/seafile-rehearsal --timeout=600s >/dev/null || { kubectl -n seafile logs seafile-rehearsal --tail=40; die "rehearsal pod not ready"; }
    local ip; ip=$(kubectl -n seafile get pod seafile-rehearsal -o jsonpath='{.status.podIP}')
    log "  live (Compose):  $(sf_check "$SF_PUBLIC")"
    log "  rehearsal (k3s): $(sf_check "http://$NODE:30201")"
    kubectl -n seafile delete pod seafile-rehearsal --wait=true >/dev/null
    scale seafile seafile-redis 0; scale seafile seafile-db 0
    log "seafile rehearsal done; pods back to 0 ($SF_REHEARSAL kept for a re-run; delete after the move)"
}
sf_cutover() {
    local t0 before after
    before=$(sf_check "$SF_PUBLIC") || die "pre-check"
    log "  before: $before"
    t0=$(date +%s)
    $DC stop seafile-notification seafile || die "compose stop"
    scale seafile seafile-db 1; wait_ready seafile seafile-db 300 || { sf_rollback; die "seafile-db not ready"; }
    if ! sf_restore; then sf_rollback; die "restore"; fi
    $DC stop seafile-db seafile-redis
    scale seafile seafile-redis 1
    scale seafile seafile 1
    if ! wait_ready seafile seafile 600; then sf_rollback; die "seafile not ready"; fi
    scale seafile seafile-notification 1
    wait_ready seafile seafile-notification 120 || { sf_rollback; die "notification not ready"; }
    nginx_set "server seafile:80;" "server $NODE:30201;"
    nginx_set "set \$seafile_notification_backend http://seafile-notification:8083;" "set \$seafile_notification_backend http://$NODE:30202;"
    after=$(sf_check "$SF_PUBLIC") || { sf_rollback; die "post-check failed"; }
    log "  after:  $after"
    local np; np=$(curl -sk -o /dev/null -w '%{http_code}' -m 10 --resolve files.markcheli.com:443:127.0.0.1 https://files.markcheli.com/notification/ping)
    log "  /notification/ping via nginx: $np"
    if [ "$before" != "$after" ] || [ "$np" != 200 ]; then sf_rollback; die "checks differ"; fi
    log "seafile: in k3s after $(( $(date +%s) - t0 )) s"
}

# ---------------------------------------------------------------- waiting for empty servers
wait_empty() {  # count-fn app
    local n end=$(( $(date +%s) + 7200 ))
    while :; do
        n=$($1); [ "$n" = 0 ] && { log "  $2: nobody on"; return 0; }
        [ -z "$n" ] && die "$2: could not read the player/viewer count"
        [ "${WAIT:-0}" = 1 ] || die "$2: $n on now; not stopping it (WAIT=1 waits up to 2 h)"
        [ "$(date +%s)" -lt "$end" ] || die "$2: still $n on after 2 h"
        log "  $2: $n on; waiting"; sleep 120
    done
}

# ---------------------------------------------------------------- dispatch
cmd=${1:-}; app=${2:-}
case "$cmd:$app" in
secrets:openclaw)  make_secret openclaw openclaw-env $OC/.env openclaw DISCORD_BOT_TOKEN=DISCORD_BOT_TOKEN ANTHROPIC_API_KEY=ANTHROPIC_API_KEY ;;
secrets:asa)       make_secret asa asa-env .env asa ASA_SERVER_ADMIN_PASSWORD=ASA_SERVER_ADMIN_PASSWORD ASA_SERVER_PASSWORD=ASA_SERVER_PASSWORD ;;
secrets:seafile)
    make_secret seafile seafile-env .env seafile SEAFILE_MYSQL_DB_PASSWORD=SEAFILE_DB_PASSWORD JWT_PRIVATE_KEY=SEAFILE_JWT_PRIVATE_KEY REDIS_PASSWORD=SEAFILE_REDIS_PASSWORD &&
    make_secret seafile seafile-db-env .env seafile-db MARIADB_ROOT_PASSWORD=SEAFILE_DB_ROOT_PASSWORD:MYSQL_ROOT_PASSWORD ;;
secrets:minecraft|secrets:plex) log "$app needs no Secret" ;;
presync:minecraft) bind_pvc minecraft minecraft-data && d=$(pvc_path minecraft minecraft-data) && sync_into "$MC_SRC" "$d" && sudo chown 1000:1000 "$d" && sudo du -sh "$d" ;;
presync:asa)       bind_pvc asa asa-data && d=$(pvc_path asa asa-data) && asa_sync "$d" && sudo du -sh "$d" ;;
presync:plex)      bind_pvc plex plex-config && d=$(pvc_path plex plex-config) && sync_into "$PLEX_SRC" "$d" && sudo du -sh "$d" ;;
presync:openclaw)  log "openclaw: state stays in place (hostPath), nothing to copy" ;;
presync:seafile)   sf_rehearse ;;   # Seafile's presync is the full rehearsal on a copy
cutover:seafile)   sf_cutover ;;
rollback:seafile)  sf_rollback ;;
check:seafile)     log "public: $(sf_check "$SF_PUBLIC")" ;;
cutover:openclaw)  oc_cutover ;;
cutover:minecraft) mc_cutover ;;
cutover:asa)       asa_cutover ;;
cutover:plex)      plex_cutover ;;
rollback:openclaw) oc_rollback ;;
rollback:minecraft) mc_rollback ;;
rollback:asa)      asa_rollback ;;
rollback:plex)     plex_rollback ;;
check:openclaw)    oc_check ;;
check:minecraft)   log "players $(mc_players); query: $(mc_query)" ;;
check:asa)         asa_check ;;
check:plex)        log "sessions $(plex_sessions k3s)"; plex_counts k3s; log "stream $(plex_stream k3s); public: $(plex_public)" ;;
*) sed -n '2,30p' "$0"; exit 2 ;;
esac
