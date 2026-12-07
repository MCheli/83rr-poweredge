#!/bin/bash
# k8s-move-p8.sh — phase 8 of the k3s move: the edge nginx and Tallied (with
# its public Postgres) leave Docker Compose (MCheli/homelab-k8s apps/edge,
# apps/tallied). Run on the server as mcheli (passwordless sudo during the move):
#
#   scripts/k8s-move-p8.sh edge-image          # build infrastructure/nginx/Dockerfile.edge, import into k3s
#   scripts/k8s-move-p8.sh edge-secrets        # TLS + htpasswd Secrets in `edge` from the files nginx serves
#   scripts/k8s-move-p8.sh edge-switch         # docker stop nginx: the edge pod's hostPorts take 80/443;
#                                              # checks, rolls back by itself (docker start nginx) on a failure
#   scripts/k8s-move-p8.sh edge-rollback       # docker start nginx (Docker's DNAT wins over the hostPorts again)
#   scripts/k8s-move-p8.sh edge-check [PORT]   # public hosts through 192.168.1.179:PORT (default 443)
#
#   scripts/k8s-move-p8.sh tallied-secrets     # namespace, Secrets (checksums vs the containers), dump folder
#   scripts/k8s-move-p8.sh tallied-rehearse    # live dump + roles restored inside BEGIN ... ROLLBACK, counts
#   scripts/k8s-move-p8.sh f2b-proof           # the lockout against the k3s Postgres, from a scratch address
#   scripts/k8s-move-p8.sh tallied-cutover     # stop the scheduler, cutover restore (exact row counts),
#                                              # pods up, nginx, 5432 to k3s; rolls back by itself on a failure
#   scripts/k8s-move-p8.sh tallied-rollback    # pods to 0, 5432 back, Compose services up, nginx back
#   scripts/k8s-move-p8.sh tallied-check
#
#   scripts/k8s-move-p8.sh fluent-bit-cutover  # stop Compose Fluent Bit, copy its tail positions,
#                                              # label the node for the DaemonSet; rolls back if nothing ships
#   scripts/k8s-move-p8.sh fluent-bit-rollback # unlabel the node, docker start fluent-bit
#   scripts/k8s-move-p8.sh collectors-retire   # stop + remove the cAdvisor and NGINX exporter containers
#   scripts/k8s-move-p8.sh watchtower-retire   # only if no running container still carries its label
#
# Nothing here prints a secret: Secret values are compared by sha256 only.
# Docker volumes are never written (tallied_db_data stays the rollback copy).
set -uo pipefail
REPO=${REPO:-$HOME/83rr-poweredge}
# MCheli/homelab-k8s's scripts/ (pg-cutover-restore.sh, pg-rowcounts.sql); the
# server has no checkout of that private repo, so they are copied here first.
K8S=${K8S:-$HOME/k8s-move-p8/homelab-k8s}
cd "$REPO" || exit 1
DC="docker compose -f docker-compose.yml -f docker-compose.prod.yml"
CONF=infrastructure/nginx/conf.d/production.conf
NODE=192.168.1.179
W=/tmp/k8s-move-p8
mkdir -p "$W"; chmod 700 "$W"
log() { echo "$(date -u +%T) $*"; }
die() { log "FAILED: $*"; exit 1; }

envval() {  # value of KEY in .env, surrounding quotes removed (as compose does)
    local v; v=$(grep -E "^$1=" "${2:-.env}" | tail -1 | cut -d= -f2-)
    v=${v%\"}; v=${v#\"}; v=${v%\'}; v=${v#\'}; printf '%s' "$v"
}
h16() { sha256sum | cut -c1-16; }

wait_ready() {  # ns deploy timeout_s
    local end=$(( $(date +%s) + $3 ))
    while [ "$(date +%s)" -lt "$end" ]; do
        [ "$(kubectl -n "$1" get deploy "$2" -o jsonpath='{.status.readyReplicas}' 2>/dev/null)" = 1 ] && return 0
        sleep 3
    done
    kubectl -n "$1" get pods -o wide; kubectl -n "$1" logs "deploy/$2" --tail=40 2>&1 | cut -c1-240
    return 1
}

# ======================================================================= edge
edge_image() {
    local id
    docker build -q -f infrastructure/nginx/Dockerfile.edge -t nginx-edge:local infrastructure/nginx >/dev/null || die "build"
    id=$(docker image inspect nginx-edge:local -f '{{.Id}}' | cut -c8-19)
    docker tag nginx-edge:local "nginx-edge:$id"
    docker save "nginx-edge:$id" | sudo k3s ctr -n k8s.io images import - >/dev/null || die "import"
    sudo k3s ctr -n k8s.io images ls -q | grep -q "nginx-edge:$id" || die "not in containerd"
    log "nginx-edge:$id imported into k3s; set newTag: \"$id\" in homelab-k8s apps/edge/kustomization.yaml"
}

edge_secrets() {
    local c=infrastructure/nginx/certs n bad=0 a b
    kubectl get ns edge >/dev/null 2>&1 || kubectl create ns edge >/dev/null
    for n in wildcard-markcheli letsencrypt-ops-markcheli letsencrypt-status; do
        kubectl -n edge create secret tls "$n" --cert="$c/$n.crt" --key="$c/$n.key" \
            --dry-run=client -o yaml | kubectl apply -f - >/dev/null
        a=$(kubectl -n edge get secret "$n" -o jsonpath='{.data.tls\.crt}' | base64 -d | h16)
        b=$(h16 < "$c/$n.crt")
        [ "$a" = "$b" ] && log "  edge/$n: certificate matches $c/$n.crt ($(openssl x509 -noout -enddate -in "$c/$n.crt"))" || { log "  edge/$n: MISMATCH"; bad=1; }
    done
    kubectl -n edge create secret generic edge-htpasswd --from-file=htpasswd=infrastructure/nginx/.htpasswd \
        --dry-run=client -o yaml | kubectl apply -f - >/dev/null
    a=$(kubectl -n edge get secret edge-htpasswd -o jsonpath='{.data.htpasswd}' | base64 -d | h16)
    [ "$a" = "$(h16 < infrastructure/nginx/.htpasswd)" ] && log "  edge/edge-htpasswd: matches .htpasswd" || { log "  edge/edge-htpasswd: MISMATCH"; bad=1; }
    return $bad
}

# The public hosts and what they must answer through the edge (from the host,
# whose address is in 192.168.1.0/24, so *.ops answer as for a LAN client).
EDGE_CHECKS="www.markcheli.com/ 200
flask.markcheli.com/health 200
money.markcheli.com/api/v1/health 200
money-demo.markcheli.com/api/v1/health 200
tasks.markcheli.com/ 200
tasks-demo.markcheli.com/ 200
cookbook.markcheli.com/ 200
cookbook-demo.markcheli.com/ 200
knowledge.markcheli.com/api/health 200
mcp.markcheli.com/.well-known/oauth-authorization-server 200
files.markcheli.com/accounts/login/ 200
videos.markcheli.com/identity 200
home.markcheli.com/manifest.json 200
status.markcheli.com/ 302
ntfy.markcheli.com/v1/health 200
dashboard.ops.markcheli.com/api/health 200
report.ops.markcheli.com/ 200
energy.ops.markcheli.com/ 200"

edge_check() {  # port
    local port=${1:-443} fail=0 hp want got
    while read -r hp want; do
        # Through the staging NodePort the host arrives as 10.42.0.1, which
        # every *.ops allow list refuses (403) by construction; those are
        # compared from the LAN (k8s-edge-parity.sh) and checked on 443 after.
        case "$port:$hp" in 443:*) ;; *.ops.markcheli.com/*) continue ;; esac
        got=$(curl -sk -o /dev/null -w '%{http_code}' -m 15 --resolve "${hp%%/*}:$port:$NODE" "https://${hp%%/*}:$port/${hp#*/}")
        if [ "$got" = "$want" ]; then log "  $hp $got"; else log "  $hp $got (want $want)"; fail=1; fi
    done <<< "$EDGE_CHECKS"
    return $fail
}

edge_hostports() {  # are the edge pod's hostPort DNAT rules for 80 and 443 in place?
    local r; r=$(sudo iptables -t nat -S CNI-HOSTPORT-DNAT 2>/dev/null)
    echo "$r" | grep -qE -- '--dports 80(,443)?( |$)|--dports 80,443' && echo "$r" | grep -qE -- '--dports (80,)?443( |$)'
}

edge_rollback() {
    log "ROLLBACK edge: docker start nginx"
    docker start nginx >/dev/null || die "docker start nginx"
    # Ask the container itself: while the edge pod keeps its hostPorts, the
    # host's own requests to 127.0.0.1 go to the pod (Docker's OUTPUT DNAT
    # skips loopback, the hostPort chain doesn't). Outside traffic and the
    # node address follow Docker's DNAT again.
    for _ in $(seq 1 20); do
        docker exec nginx curl -sf -m 3 -o /dev/null http://localhost/health && break; sleep 1
    done
    log "  Docker nginx is the edge again (through $NODE: $(curl -sk -o /dev/null -w '%{http_code}' -m 5 --resolve www.markcheli.com:443:$NODE https://www.markcheli.com/))"
}

edge_switch() {
    local t0 ok
    [ "$(kubectl -n edge get deploy nginx -o jsonpath='{.status.readyReplicas}')" = 1 ] || die "edge pod not ready"
    edge_hostports || die "the edge pod's hostPorts 80/443 are not in CNI-HOSTPORT-DNAT (hostPort PR merged and synced?)"
    log "edge pod ready, hostPort rules present; through the staging NodePort first:"
    edge_check 30241 || die "the edge (staging NodePort) fails a check; not switching"
    t0=$(date +%s.%N)
    docker stop nginx >/dev/null || die "docker stop nginx"
    sudo conntrack -D -p tcp --dport 443 >/dev/null 2>&1; sudo conntrack -D -p tcp --dport 80 >/dev/null 2>&1
    for _ in $(seq 1 30); do
        [ "$(curl -sk -o /dev/null -w '%{http_code}' -m 3 --resolve www.markcheli.com:443:$NODE https://www.markcheli.com/)" = 200 ] && break
        sleep 0.5
    done
    log "  first 200 from the edge $(echo "$(date +%s.%N) - $t0" | bc | cut -c1-5) s after docker stop"
    ok=0; edge_check 443 && ok=1
    if [ $ok = 1 ]; then
        log "edge: k3s holds 80/443 (Docker nginx stopped, kept for rollback)"
    else
        edge_rollback; die "a check failed through the edge; rolled back"
    fi
}

# ===================================================================== tallied
# Secret tallied-env: every variable the Compose tallied service sets, with the
# database host moved to the CNPG service (tallied-db-rw).
TALLIED_ENV="TZ=TZ
FINANCE_CREDENTIAL_KEY=TALLIED_CREDENTIAL_KEY
FINANCE_SECRET_KEY=FINANCE_SECRET_KEY
FINANCE_API_KEY_PEPPER=FINANCE_API_KEY_PEPPER
FINANCE_GOOGLE_CLIENT_ID=FINANCE_GOOGLE_CLIENT_ID
FINANCE_GOOGLE_CLIENT_SECRET=FINANCE_GOOGLE_CLIENT_SECRET
FINANCE_ANTHROPIC_API_KEY=FINANCE_ANTHROPIC_API_KEY
FINANCE_RAPIDAPI_KEY=FINANCE_RAPIDAPI_KEY
FINANCE_EMAIL_WEBHOOK_SECRET=FINANCE_EMAIL_WEBHOOK_SECRET
FINANCE_DB_PUBLIC_HOST=FINANCE_DB_PUBLIC_HOST
FINANCE_DB_PUBLIC_PORT=FINANCE_DB_PUBLIC_PORT
FINANCE_DEV_USER_EMAIL=FINANCE_DEV_USER_EMAIL
FINANCE_DEV_USER_PASSWORD=FINANCE_DEV_USER_PASSWORD
FINANCE_SQL_RUNNER_SECRET=TALLIED_SQL_RUNNER_SECRET"

tallied_secrets() {
    local tmp p skey ekey a b bad=0 url
    kubectl get ns tallied >/dev/null 2>&1 || kubectl create ns tallied >/dev/null
    tmp=$(mktemp "$W/env.XXXXXX"); chmod 600 "$tmp"
    while IFS='=' read -r skey ekey; do printf '%s=%s\n' "$skey" "$(envval "$ekey")" >> "$tmp"; done <<< "$TALLIED_ENV"
    url="postgresql://tallied_app:$(envval TALLIED_APP_DB_PASSWORD)@tallied-db-rw:5432/tallied"
    printf 'DATABASE_URL=%s\nFINANCE_DATABASE_URL=%s\n' "$url" "$url" >> "$tmp"
    kubectl -n tallied create secret generic tallied-env --from-env-file="$tmp" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
    shred -u "$tmp" 2>/dev/null || rm -f "$tmp"
    # Compare with both running containers (the URL with its host moved).
    for ctr in tallied tallied-scheduler; do
        for skey in $(cut -d= -f1 <<< "$TALLIED_ENV") DATABASE_URL FINANCE_DATABASE_URL; do
            [ "$ctr" = tallied-scheduler ] && [ "$skey" = FINANCE_DEMO_URL ] && continue
            a=$(kubectl -n tallied get secret tallied-env -o jsonpath="{.data.$skey}" | base64 -d | h16)
            b=$(docker exec "$ctr" printenv "$skey" | tr -d '\n' | sed 's/@tallied-db:5432/@tallied-db-rw:5432/' | h16)
            [ "$a" = "$b" ] || { log "  tallied-env $skey: MISMATCH with $ctr"; bad=1; }
        done
        [ $bad = 0 ] && log "  tallied-env: all $(( $(wc -l <<< "$TALLIED_ENV") + 2 )) values match $ctr's environment"
    done
    kubectl -n tallied create secret generic tallied-db-owner --type=kubernetes.io/basic-auth \
        --from-literal=username=tallied --from-literal=password="$(envval TALLIED_DB_PASSWORD)" \
        --dry-run=client -o yaml | kubectl apply -f - >/dev/null
    a=$(kubectl -n tallied get secret tallied-db-owner -o jsonpath='{.data.password}' | base64 -d | h16)
    b=$(docker exec tallied-db printenv POSTGRES_PASSWORD | tr -d '\n' | h16)
    [ "$a" = "$b" ] && log "  tallied-db-owner: password matches tallied-db's POSTGRES_PASSWORD" || { log "  tallied-db-owner: MISMATCH"; bad=1; }
    kubectl -n tallied-demo get secret ghcr-pull -o json \
        | python3 -c 'import sys,json; d=json.load(sys.stdin); m=d["metadata"]; [m.pop(k,None) for k in ("namespace","uid","resourceVersion","creationTimestamp","managedFields","annotations","ownerReferences")]; print(json.dumps(d))' \
        | kubectl -n tallied apply -f - >/dev/null && log "  ghcr-pull copied from tallied-demo"
    sudo install -d -o mcheli -g mcheli -m 700 /data/k3s-pg-dumps/tallied && log "  /data/k3s-pg-dumps/tallied ready"
    return $bad
}

tallied_db_pod() { echo tallied-db-1; }
tkx() { kubectl -n tallied exec -i tallied-db-1 -c postgres -- "$@"; }

roles_sql() {  # same filter as homelab-k8s scripts/pg-cutover-restore.sh
    docker exec tallied-db pg_dumpall -U tallied --roles-only \
      | grep -E '^(CREATE ROLE|ALTER ROLE|GRANT) ' \
      | grep -vE "^(CREATE|ALTER) ROLE (postgres|tallied)( |;)" \
      | grep -vE "^GRANT .* TO (postgres|tallied)( |;)" \
      | sed -E "s/ GRANTED BY tallied;\$/ GRANTED BY postgres;/"
}

TALLIED_EXTRA="GRANT CONNECT, CREATE ON DATABASE tallied TO tallied_app;"

tallied_rehearse() {
    local d=$W/rehearse; mkdir -p "$d"; chmod 700 "$d"
    [ "$(tkx psql -U postgres -d tallied -Atc "select count(*) from pg_tables where schemaname not in ('pg_catalog','information_schema')")" = 0 ] \
        || die "tallied-db in k3s already has tables"
    docker exec tallied-db pg_dump -U tallied -d tallied -Fc > "$d/tallied.dump"
    roles_sql > "$d/roles.sql"
    docker exec -i tallied-db psql -U tallied -d tallied -q < "$K8S/scripts/pg-rowcounts.sql" > "$d/rowcounts-docker.txt"
    log "  live dump $(stat -c %s "$d/tallied.dump") bytes, $(grep -c '^CREATE ROLE' "$d/roles.sql") role(s); restoring inside a transaction"
    { echo '\set ON_ERROR_STOP 1'; echo 'BEGIN;'; cat "$d/roles.sql"; echo "$TALLIED_EXTRA"
      docker run --rm -i --entrypoint pg_restore postgres:16.16-alpine -f - < "$d/tallied.dump"
      echo 'ANALYZE;'; cat "$K8S/scripts/pg-rowcounts.sql"; echo 'ROLLBACK;'
    } | tkx psql -U postgres -d tallied -q -X 2>&1 > "$d/rowcounts-cnpg.raw"
    grep -E '^[a-z0-9_]+\.[a-z0-9_]+ [0-9]+$' "$d/rowcounts-cnpg.raw" > "$d/rowcounts-cnpg.txt"
    grep -E 'ERROR' "$d/rowcounts-cnpg.raw" | head -5
    if diff <(sort "$d/rowcounts-docker.txt") <(sort "$d/rowcounts-cnpg.txt") > "$d/diff.txt"; then
        log "  rehearsal: ROW COUNTS MATCH ($(wc -l < "$d/rowcounts-docker.txt") tables, $(awk '{s+=$2} END {print s}' "$d/rowcounts-docker.txt") rows); rolled back"
    else
        log "  rehearsal: counts differ (the app kept writing during the live dump, or a restore error):"; head -20 "$d/diff.txt"; return 1
    fi
    [ "$(tkx psql -U postgres -d tallied -Atc "select count(*) from pg_roles where rolname like 'tld\_%'")" = 0 ] && log "  nothing left behind (no tld_ roles in k3s)"
}

# ------------------------------------------------------------ lockout proof
# A Docker network on TEST-NET-1 (RFC 5737) in routed gateway mode (no
# masquerading; Docker 28+'s default nat mode also drops, in the raw table,
# replies that reach a container address from another interface such as
# cni0): its container reaches the host's NodePort 30243 like an outside client would
# (PREROUTING, mangle then kube-proxy's DNAT, externalTrafficPolicy Local), so
# Postgres sees 192.0.2.10. The pg/fail2ban monitors ignore 192.0.2.0/24, so
# the proof pages nobody; the alert path is shown by running fail2ban-bans
# once without that exclusion (dry run, no notification).
F2B_IP=192.0.2.10
f2b_proof() {
    local jail=postgresql-tallied out n
    sudo fail2ban-client status "$jail" >/dev/null || die "jail $jail not running"
    sudo iptables -w -t mangle -C PREROUTING -p tcp -m multiport --dports 5432,30243 -j "f2b-$jail" 2>/dev/null \
        || die "the ban is not in mangle PREROUTING yet (sudo infrastructure/fail2ban/install.sh)"
    docker network inspect f2b-scratch >/dev/null 2>&1 || docker network create --subnet 192.0.2.0/24 \
        -o com.docker.network.bridge.gateway_mode_ipv4=routed f2b-scratch >/dev/null
    log "  attempts from $F2B_IP to $NODE:30243 (k3s tallied-db), one per second:"
    out=$(docker run --rm --name zz-scratch-f2b --network f2b-scratch --ip "$F2B_IP" \
        --entrypoint sh postgres:16.16-alpine -c '
        psql "host='"$NODE"' port=30243 user=f2bscratch dbname=tallied sslmode=disable connect_timeout=4" -c "select 1" 2>&1 | head -1 | sed "s/^/0 /"
        for i in $(seq 1 40); do
            r=$(PGPASSWORD=wrong-$i psql "host='"$NODE"' port=30243 user=f2bscratch dbname=tallied sslmode=require connect_timeout=4" -c "select 1" 2>&1 | head -1)
            echo "$i $r"
            case "$r" in
                *"authentication failed"*) f=$((${f:-0}+1));;
                *timeout*) [ "${f:-0}" -ge 1 ] && t=$((${t:-0}+1)); [ "${t:-0}" -ge 3 ] && break;;
            esac
            sleep 1
        done')
    echo "$out" | sed 's/^/    /'
    echo "$out" | grep -q "authentication failed" || { f2b_cleanup; die "Postgres never answered from $F2B_IP (path problem, not a ban)"; }
    sleep 2
    sudo fail2ban-client status "$jail" | sed 's/^/    /'
    sudo iptables -w -t mangle -S "f2b-$jail" | sed 's/^/    /'
    n=$(sudo grep -c "host=$F2B_IP " /var/log/pg-auth/tallied-db.log)
    log "  /var/log/pg-auth/tallied-db.log: $n lines for $F2B_IP, e.g.:"
    sudo grep "host=$F2B_IP " /var/log/pg-auth/tallied-db.log | head -2 | sed 's/^/    /'
    echo "$out" | sed -n '/authentication failed/,$p' | grep -q timeout || { f2b_cleanup; die "never locked out"; }
    sudo fail2ban-client status "$jail" | grep -q "$F2B_IP" || { f2b_cleanup; die "not in the jail's ban list"; }
    log "  locked out: the k3s Postgres stopped answering $F2B_IP after the ban"
    sleep 20   # Fluent Bit flush + ingest
    f2b_opensearch
    f2b_cleanup
}
f2b_opensearch() {
    local q
    q='{"size":0,"query":{"bool":{"filter":[{"range":{"@timestamp":{"gte":"now-30m"}}},{"term":{"client_ip":"'$F2B_IP'"}}]}},"aggs":{"c":{"terms":{"field":"container_name"},"aggs":{"e":{"terms":{"field":"event_type"}}}}}}'
    log "  OpenSearch, last 30 min, client_ip $F2B_IP:"
    curl -s -m 20 "http://$NODE:30162/logs-homelab-*/_search" -H 'Content-Type: application/json' -d "$q" \
        | python3 -c 'import sys,json; [print("    %s: %s" % (b["key"], ", ".join("%s %d" % (e["key"], e["doc_count"]) for e in b["e"]["buckets"]))) for b in json.load(sys.stdin)["aggregations"]["c"]["buckets"]]'
    log "  fail2ban-bans without its TEST-NET exclusion (dry run, sends nothing):"
    python3 - "$REPO/infrastructure/opensearch/config/alerting/monitors/fail2ban-bans.json" <<'EOF' | sed 's/^/    /'
import json, subprocess, sys
m = json.load(open(sys.argv[1]))
b = m["inputs"][0]["search"]["query"]["query"]["bool"]
b["must_not"] = [x for x in b.get("must_not", []) if x != {"term": {"client_ip": "192.0.2.0/24"}}]
r = json.loads(subprocess.run(["curl", "-s", "-m", "60", "-X", "POST",
    "http://192.168.1.179:30162/_plugins/_alerting/monitors/_execute?dryrun=true",
    "-H", "Content-Type: application/json", "--data-binary", "@-"],
    input=json.dumps(m), capture_output=True, text=True).stdout)
for t in r.get("trigger_results", {}).values():
    print(f'trigger {t["name"]}: triggered={t["triggered"]} error={t.get("error")}')
    for a in t.get("action_results", {}).values():
        print("  would send:", (a.get("output") or {}).get("message", "")[:300].replace("\n", " | "))
EOF
}
f2b_cleanup() {
    sudo fail2ban-client set postgresql-tallied unbanip "$F2B_IP" >/dev/null 2>&1 && log "  unbanned $F2B_IP"
    docker network rm f2b-scratch >/dev/null 2>&1 && log "  scratch network removed"
}

# ---------------------------------------------------------------- cutover
TALLIED_NGINX_OLD='set $tallied_backend http://tallied:8000;'
TALLIED_NGINX_NEW="set \$tallied_backend http://$NODE:30242;"
nginx_set() {  # old new: only while the Docker nginx is the edge
    [ "$(docker inspect -f '{{.State.Running}}' nginx 2>/dev/null)" = true ] || { log "  (Docker nginx not running; the k3s edge uses the service name)"; return 0; }
    grep -qF "$1" "$CONF" || { grep -qF "$2" "$CONF" && return 0; die "nginx line not found: $1"; }
    cp "$CONF" "$W/production.conf.bak.$(date +%s)"
    sed -i "s|$(printf '%s' "$1" | sed 's/[$.]/\\&/g')|$(printf '%s' "$2" | sed 's/[$&]/\\&/g')|" "$CONF"
    if ! docker exec nginx nginx -t >/dev/null 2>&1; then
        docker exec nginx nginx -t; cp "$(ls -t "$W"/production.conf.bak.* | head -1)" "$CONF"; die "nginx -t failed; reverted"
    fi
    docker exec nginx nginx -s reload >/dev/null 2>&1
    log "  nginx: '$1' -> '$2', reloaded"
}
nginx_set2() {  # old1 new1 old2 new2: both lines, one nginx -t + reload
    [ "$(docker inspect -f '{{.State.Running}}' nginx 2>/dev/null)" = true ] || { log "  (Docker nginx not running; the k3s edge uses the service name)"; return 0; }
    local bak; bak="$W/production.conf.bak.$(date +%s)"; cp "$CONF" "$bak"
    local o n
    for pair in "$1|$2" "$3|$4"; do
        o=${pair%%|*}; n=${pair#*|}
        grep -qF "$o" "$CONF" || grep -qF "$n" "$CONF" || die "nginx line not found: $o"
        sed -i "s|$(printf '%s' "$o" | sed 's/[$.]/\\&/g')|$(printf '%s' "$n" | sed 's/[$&]/\\&/g')|" "$CONF"
    done
    if ! docker exec nginx nginx -t >/dev/null 2>&1; then
        docker exec nginx nginx -t; cp "$bak" "$CONF"; die "nginx -t failed; reverted"
    fi
    docker exec nginx nginx -s reload >/dev/null 2>&1
    log "  nginx: tallied backend and upstream switched, reloaded"
}
pg_public() {  # on|off: the host's 5432 to the k3s Service (externalIPs)
    if [ "$1" = on ]; then
        kubectl -n tallied patch svc tallied-db-public --type merge -p "{\"spec\":{\"externalIPs\":[\"$NODE\"]}}" >/dev/null
    else
        kubectl -n tallied patch svc tallied-db-public --type json -p '[{"op":"remove","path":"/spec/externalIPs"}]' >/dev/null 2>&1 || true
    fi
    log "  5432 -> k3s: $1"
}
tallied_check() {
    local np pub db
    np=$(curl -s -o /dev/null -w '%{http_code}' -m 10 "http://$NODE:30242/api/v1/health")
    pub=$(curl -sk -o /dev/null -w '%{http_code}' -m 10 --resolve money.markcheli.com:443:$NODE https://money.markcheli.com/api/v1/health)
    db=$(tkx psql -U postgres -d tallied -Atc "select count(*) from public.users" 2>/dev/null)
    log "  tallied: NodePort health $np, money.markcheli.com health $pub, users in the k3s DB: ${db:-?}"
    [ "$np" = 200 ] && [ "$pub" = 200 ] && [ -n "$db" ]
}
# The unused static `upstream tallied` must resolve too, or nginx -t fails the
# moment the container stops (it did at the 2026-12-07 cutover).
TALLIED_UP_OLD='    server tallied:8000;'
TALLIED_UP_NEW="    server $NODE:30242;"
tallied_rollback() {
    log "ROLLBACK tallied"
    kubectl -n tallied scale deploy/tallied-scheduler deploy/tallied --replicas=0 >/dev/null
    pg_public off
    $DC --profile legacy-k8s-moved up -d --no-deps tallied-db tallied tallied-scheduler
    sleep 10   # the static upstream needs the container's name in Docker DNS
    nginx_set2 "$TALLIED_UP_NEW" "$TALLIED_UP_OLD" "$TALLIED_NGINX_NEW" "$TALLIED_NGINX_OLD"
}
tallied_cutover() {
    local t0 out
    [ "$(kubectl -n tallied get cluster tallied-db -o jsonpath='{.status.phase}')" = "Cluster in healthy state" ] || die "tallied-db not healthy"
    [ "$(kubectl -n tallied get deploy tallied -o jsonpath='{.spec.replicas}')" = 0 ] || die "tallied deployment not at 0"
    sudo iptables -w -t mangle -C PREROUTING -p tcp -m multiport --dports 5432,30243 -j f2b-postgresql-tallied 2>/dev/null \
        || die "fail2ban's ban is not in mangle PREROUTING (run install.sh and f2b-proof first)"
    t0=$(date +%s)
    log "stop tallied-scheduler (no writes during the dump)"
    docker stop tallied-scheduler >/dev/null || die "stop scheduler"
    printf '%s\n' "$TALLIED_EXTRA" > "$W/tallied-extra.sql"
    if ! out=$("$K8S/scripts/pg-cutover-restore.sh" tallied tallied "$W/tallied-extra.sql" 2>&1); then
        echo "$out"; docker start tallied tallied-scheduler >/dev/null; die "cutover restore failed (Compose app restarted; k3s DB needs a reset before a retry)"
    fi
    echo "$out" | grep -vE '^[a-z0-9_]+\.[a-z0-9_]+ [0-9]+$' | sed 's/^/    /'
    echo "$out" | grep -E '^[a-z0-9_]+\.[a-z0-9_]+ [0-9]+$' > "$W/tallied-rowcounts.txt"
    kubectl -n tallied scale deploy/tallied --replicas=1 >/dev/null
    if ! wait_ready tallied tallied 300; then tallied_rollback; die "pod not ready"; fi
    kubectl -n tallied scale deploy/tallied-scheduler --replicas=1 >/dev/null
    nginx_set2 "$TALLIED_UP_OLD" "$TALLIED_UP_NEW" "$TALLIED_NGINX_OLD" "$TALLIED_NGINX_NEW"
    docker stop tallied-db >/dev/null
    pg_public on
    sleep 3
    if ! tallied_check; then tallied_rollback; die "check"; fi
    log "tallied: in k3s after $(( $(date +%s) - t0 )) s (web app down from the docker stop of tallied until the check)"
}

# ================================================================= fluent-bit
# The DaemonSet (homelab-k8s apps/fluent-bit) runs only on a node with this
# label. Its tail positions (/var/log/flb_*.db in the Compose volume) are
# copied while neither shipper runs, so no line is sent twice or skipped.
FB_LABEL=homelab.markcheli.com/fluent-bit
FB_STATE=/data/k3s/fluent-bit
FB_VOL=/data/docker/volumes/83rr-poweredge_fluent_bit_data/_data
fb_docs() {  # documents indexed in the last 2 minutes
    curl -s -m 20 "http://$NODE:30162/logs-homelab-*/_count" -H 'Content-Type: application/json' \
        -d '{"query":{"range":{"@timestamp":{"gte":"now-2m"}}}}' | python3 -c 'import sys,json; print(json.load(sys.stdin)["count"])'
}
fb_rollback() {
    log "ROLLBACK fluent-bit"
    kubectl label node --all "$FB_LABEL-" >/dev/null 2>&1
    kubectl -n fluent-bit wait --for=delete pod -l app.kubernetes.io/name=fluent-bit --timeout=60s >/dev/null 2>&1
    docker start fluent-bit >/dev/null
}
fb_cutover() {
    local node n
    node=$(kubectl get nodes -o jsonpath='{.items[0].metadata.name}')
    docker stop fluent-bit >/dev/null || die "docker stop fluent-bit"
    sudo install -d -m 755 "$FB_STATE"
    sudo sh -c "cp -a $FB_VOL/flb_*.db* $FB_STATE/" || { docker start fluent-bit; die "copy positions"; }
    log "  tail positions copied: $(sudo sh -c "ls $FB_STATE" | tr '\n' ' ')"
    kubectl label node "$node" "$FB_LABEL=k3s" --overwrite >/dev/null
    for _ in $(seq 1 30); do
        [ "$(kubectl -n fluent-bit get ds fluent-bit -o jsonpath='{.status.numberReady}')" = 1 ] && break; sleep 3
    done
    [ "$(kubectl -n fluent-bit get ds fluent-bit -o jsonpath='{.status.numberReady}')" = 1 ] || { fb_rollback; die "DaemonSet pod not ready"; }
    sleep 60
    n=$(fb_docs)
    kubectl -n fluent-bit logs ds/fluent-bit --since=2m 2>&1 | grep -iE 'error|fail' | grep -v 'retry' | head -5
    log "  documents indexed in the last 2 min: $n"
    [ "${n:-0}" -gt 0 ] || { fb_rollback; die "nothing indexed"; }
    log "fluent-bit: the k3s DaemonSet ships the logs (Compose container stopped, kept for rollback)"
}

# ============================================== Docker collectors, Watchtower
# cAdvisor and the NGINX exporter retire once Prometheus scrapes the kubelet's
# cAdvisor and the edge's exporter sidecar (homelab-k8s apps/prometheus);
# Watchtower once nothing it updates runs in Compose. Containers are stopped
# and removed; their Compose definitions stay as the rollback (cAdvisor and the
# exporter) or are removed in the same PR (Watchtower). Images stay on disk.
retire() {  # container...
    local c
    for c in "$@"; do
        docker inspect "$c" >/dev/null 2>&1 || { log "  $c: not there"; continue; }
        docker stop "$c" >/dev/null && docker rm "$c" >/dev/null && log "  $c: stopped and removed"
    done
}
watchtower_check() {  # anything Watchtower would still update?
    local left
    left=$(docker ps --filter label=com.centurylinklabs.watchtower.enable=true --format '{{.Names}}' | grep -vx watchtower)
    if [ -n "$left" ]; then log "  still Watchtower-managed and running: $left"; return 1; fi
    log "  no running container carries the Watchtower label"
}

# =================================================================== dispatch
case "${1:-}" in
    edge-image)       edge_image ;;
    edge-secrets)     edge_secrets ;;
    edge-check)       edge_check "${2:-443}" ;;
    edge-switch)      edge_switch ;;
    edge-rollback)    edge_rollback ;;
    tallied-secrets)  tallied_secrets ;;
    tallied-rehearse) tallied_rehearse ;;
    f2b-proof)        f2b_proof ;;
    tallied-cutover)  tallied_cutover ;;
    tallied-rollback) tallied_rollback ;;
    tallied-check)    tallied_check ;;
    fluent-bit-cutover)  fb_cutover ;;
    fluent-bit-rollback) fb_rollback ;;
    collectors-retire)   retire cadvisor nginx-exporter ;;
    watchtower-retire)   watchtower_check && retire watchtower ;;
    *) sed -n '2,30p' "$0"; exit 2 ;;
esac
