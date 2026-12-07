# 83RR PowerEdge Infrastructure Makefile
# Simplifies common development and operations tasks

.PHONY: help up down restart logs status build clean test health \
        nginx-reload nginx-test prometheus-reload grafana-reload \
        venv deps shell backup deploy pull purge-cache \
        k8s-status k8s-logs k8s-restart k8s-psql k8s-dump k8s-rollback \
        deploy-tasks deploy-cookbook

# Production compose files. A bare `docker compose` also loads
# docker-compose.override.yml (local development), which never belongs on the
# server. Only `make up-dev` uses it.
DC := docker compose -f docker-compose.yml -f docker-compose.prod.yml

# Apps that run in k3s (MCheli/homelab-k8s). Their Compose services stay under
# the profile legacy-k8s-moved for rollback only; naming one in `docker compose
# up/pull/restart` would start the old container, so the Compose targets refuse
# them. Namespace = Deployment = the old container_name, except deptrack
# (Deployments deptrack-apiserver and deptrack-frontend; Compose services
# listed in K8S_COMPOSE_deptrack).
K8S_APPS := personal-website flask-api tasks-demo cookbook-demo tallied-demo ntfy house-transcriber deptrack \
            basic-memory obsidian-sync-notes obsidian-sync-raw knowledge homelab-mcp \
            prometheus node-exporter grafana opensearch opensearch-dashboards daily-report \
            openclaw minecraft asa plex seafile \
            tasks cookbook energy-monitor uptime-kuma \
            tallied edge fluent-bit
K8S_COMPOSE_deptrack := deptrack-db deptrack-apiserver deptrack-frontend
# Seafile's namespace holds four Deployments named like these Compose services.
K8S_COMPOSE_seafile := seafile-db seafile-redis seafile seafile-notification
# Phase 7 (media, games, Seafile): rollback through scripts/k8s-move-p7.sh,
# which also scales the pod to 0 first and points nginx back.
K8S_P7 := openclaw minecraft asa plex seafile
# Compose databases of apps whose data moved to CloudNativePG (phase 4); the
# app's rollback starts its DB through depends_on.
K8S_COMPOSE_DBS := tasks-db cookbook-db energy-monitor-db
# AI Context stack (phase 5b): single writers over the vaults, SQLite files or
# the OAuth store, so their Argo CD Applications ignore replicas and a rollback
# scales the pod to 0 before the Compose service starts (never both at once).
K8S_HAND_SCALED := basic-memory obsidian-sync-notes obsidian-sync-raw knowledge prometheus grafana \
                   opensearch opensearch-dashboards
# Those that live in the standalone ai-context compose file.
K8S_AI_CONTEXT := basic-memory obsidian-sync-notes obsidian-sync-raw
DC_AI := docker compose -f infrastructure/ai-context/docker-compose.yml
# Phase 8: the edge (Compose nginx, its exporter, cAdvisor, Fluent Bit) and
# Tallied. Rollbacks through scripts/k8s-move-p8.sh (k8s-rollback a=edge|tallied|fluent-bit).
K8S_COMPOSE_P8 := nginx nginx-exporter cadvisor fluent-bit tallied tallied-db tallied-scheduler
K8S_COMPOSE_SERVICES := $(filter-out deptrack seafile,$(K8S_APPS)) $(K8S_COMPOSE_deptrack) $(K8S_COMPOSE_seafile) $(K8S_COMPOSE_DBS) $(K8S_COMPOSE_P8)
KUBECTL := kubectl --kubeconfig $(HOME)/.kube/config
# The k3s app (namespace) a Compose service belongs to.
k8s_app_of = $(if $(filter $(1),$(K8S_COMPOSE_deptrack)),deptrack,$(if $(filter $(1),$(K8S_COMPOSE_seafile)),seafile,$(if $(filter $(1),nginx nginx-exporter cadvisor),edge,$(if $(filter $(1),tallied-db tallied-scheduler),tallied,$(1)))))

define refuse_k8s
	@if [ -n "$(filter $(s),$(K8S_COMPOSE_SERVICES))" ]; then \
		echo "$(s) runs in k3s (MCheli/homelab-k8s); use: make k8s-restart a=$(call k8s_app_of,$(s)) / make k8s-logs a=$(call k8s_app_of,$(s))"; \
		echo "Its Compose service is only for rollback: make k8s-rollback a=$(call k8s_app_of,$(s))"; exit 1; fi
endef

# Default target
help:
	@echo "83RR PowerEdge Infrastructure - Available Commands"
	@echo ""
	@echo "Deployment:"
	@echo "  make up              - Start all services (production)"
	@echo "  make up-dev          - Start all services (development)"
	@echo "  make down            - Stop all services"
	@echo "  make restart         - Restart all services"
	@echo "  make restart s=NAME  - Restart specific service"
	@echo "  make deploy s=NAME   - Pull, restart, and purge cache for service"
	@echo "  make pull s=NAME     - Pull latest image for service"
	@echo "  make purge-cache s=NAME - Purge Cloudflare cache for service"
	@echo "  make deploy-tasks / deploy-cookbook - k3s: DB backup, newest image now, checks"
	@echo ""
	@echo "Building:"
	@echo "  make build           - Build all services"
	@echo "  make build s=NAME    - Build specific service"
	@echo "  make build-no-cache  - Build all services without cache"
	@echo ""
	@echo "Monitoring:"
	@echo "  make status          - Show container status"
	@echo "  make logs            - Follow all logs"
	@echo "  make logs s=NAME     - Follow specific service logs"
	@echo "  make health          - Run health checks on all services"
	@echo ""
	@echo "NGINX:"
	@echo "  make nginx-test      - Test NGINX configuration"
	@echo "  make nginx-reload    - Reload NGINX configuration"
	@echo ""
	@echo "Monitoring Stack:"
	@echo "  make prometheus-reload  - Reload Prometheus configuration (k3s, lifecycle API)"
	@echo "  make grafana-reload     - Restart the Grafana pod (k3s) to reload provisioning"
	@echo ""
	@echo "Python:"
	@echo "  make venv            - Create Python virtual environment"
	@echo "  make deps            - Install Python dependencies"
	@echo ""
	@echo "Kubernetes (k3s; apps: $(K8S_APPS)):"
	@echo "  make k8s-status          - Argo CD apps, Deployments, Postgres clusters"
	@echo "  make k8s-logs a=APP      - Follow an app's logs (deptrack: add d=deptrack-apiserver)"
	@echo "  make k8s-restart a=APP   - Restart its Deployments (demos reseed on start)"
	@echo "  make k8s-psql a=APP      - psql as postgres in an app's CNPG database"
	@echo "  make k8s-dump a=APP      - Run the nightly pg_dump job now"
	@echo "  make k8s-rollback a=APP  - Start the old Compose service (then edit nginx)"
	@echo ""
	@echo "Utilities:"
	@echo "  make shell s=NAME    - Open shell in container"
	@echo "  make clean           - Remove stopped containers and unused images"
	@echo "  make clean-all       - Remove all unused Docker resources"
	@echo "  make test            - Run infrastructure tests"
	@echo ""
	@echo "Examples:"
	@echo "  make restart s=nginx"
	@echo "  make logs s=seafile"
	@echo "  make build s=personal-website"

# =============================================================================
# Deployment Commands
# =============================================================================

up:
	$(DC) up -d

up-dev:
	docker compose up -d

down:
	$(DC) down

restart:
ifdef s
	$(refuse_k8s)
	$(DC) restart $(s)
else
	$(DC) down
	$(DC) up -d
endif

# Pull latest image for a service
pull:
ifndef s
	@echo "Error: Specify service with s=NAME"
	@echo "Example: make pull s=cookbook"
	@exit 1
endif
	$(refuse_k8s)
	$(DC) pull $(s)

# Purge Cloudflare cache for a service
purge-cache:
ifndef s
	@echo "Error: Specify service with s=NAME"
	@echo "Example: make purge-cache s=cookbook"
	@echo "Available: cookbook, personal-website, flask-api, tallied"
	@exit 1
endif
	@. venv/bin/activate && python scripts/cloudflare_cache_purge.py $(s)

# k3s apps that have a by-hand deploy with a DB backup and checks
# (Image Updater rolls new images on its own within ~2 minutes)
deploy-tasks:
	scripts/tasks-deploy.sh
deploy-cookbook:
	scripts/cookbook-deploy.sh

# Full deploy: pull image, restart service, purge cache
deploy:
ifndef s
	@echo "Error: Specify service with s=NAME"
	@echo "Example: make deploy s=cookbook"
	@exit 1
endif
	$(refuse_k8s)
	@echo "=== Deploying $(s) ==="
	@echo ""
	@echo "Step 1: Pulling latest image..."
	$(DC) pull $(s)
	@echo ""
	@echo "Step 2: Restarting service..."
	$(DC) up -d $(s)
	@echo ""
	@echo "Step 3: Purging Cloudflare cache..."
	@. venv/bin/activate && python scripts/cloudflare_cache_purge.py $(s) || echo "Warning: Cache purge failed (token may need Cache Purge permission)"
	@echo ""
	@echo "Step 4: Verifying deployment..."
	@sleep 2
	@docker ps --format "table {{.Names}}\t{{.Status}}" | grep $(s) || true
	@echo ""
	@echo "=== Deploy complete ==="

# =============================================================================
# Building Commands
# =============================================================================

build:
ifdef s
	$(DC) build $(s)
else
	$(DC) build
endif

build-no-cache:
ifdef s
	$(DC) build --no-cache $(s)
else
	$(DC) build --no-cache
endif

# =============================================================================
# Monitoring Commands
# =============================================================================

status:
	@echo "=== Container Status ==="
	@docker ps --format "table {{.Names}}\t{{.Status}}\t{{.Ports}}" | head -20
	@echo ""
	@echo "=== Disk Usage ==="
	@df -h / | tail -1
	@echo ""
	@echo "=== Memory Usage ==="
	@free -h | head -2

logs:
ifdef s
	$(DC) logs -f --tail=100 $(s)
else
	$(DC) logs -f --tail=50
endif

health:
	@echo "=== Service Health Checks ==="
	@echo ""
	@echo "NGINX:"
	@curl -sf http://localhost/health && echo " [OK]" || echo " [FAIL]"
	@echo ""
	@echo "Personal Website (www.markcheli.com):"
	@curl -sf -o /dev/null -w "%{http_code}" https://www.markcheli.com && echo " [OK]" || echo " [FAIL]"
	@echo ""
	@echo "Flask API (flask.markcheli.com):"
	@curl -sf https://flask.markcheli.com/health && echo " [OK]" || echo " [FAIL]"
	@echo ""
	@echo "Apps and demos (k3s):"
	@for u in https://tasks.markcheli.com/api/health https://cookbook.markcheli.com/api/health https://energy.ops.markcheli.com/api/health https://tasks-demo.markcheli.com/api/health https://cookbook-demo.markcheli.com/api/health https://money-demo.markcheli.com/api/v1/health; do \
		printf "  %s " "$$u"; curl -sf -o /dev/null -w "%{http_code}" "$$u" && echo " [OK]" || echo " [FAIL]"; done
	@echo ""
	@echo "k3s Deployments not fully ready:"
	@$(KUBECTL) get deploy -A --no-headers 2>/dev/null | awk '{split($$3,r,"/"); if (r[1]!=r[2]) {print "  " $$1 "/" $$2 " " $$3; bad=1}} END {if (!bad) print "  none [OK]"}' || echo "  kubectl failed [FAIL]"
	@echo ""
	@echo "Prometheus:"
	@curl -sf http://192.168.1.179:30160/-/healthy && echo " [OK]" || echo " [FAIL]"
	@echo ""
	@echo "Grafana:"
	@curl -sf -o /dev/null http://192.168.1.179:30161/api/health && echo " [OK]" || echo " [FAIL]"
	@echo ""
	@echo "OpenSearch:"
	@curl -sf http://192.168.1.179:30162/_cluster/health | grep -q '"status"' && echo " [OK]" || echo " [FAIL]"
	@echo ""
	@echo "=== Prometheus Targets ==="
	@curl -sf http://192.168.1.179:30160/api/v1/targets 2>/dev/null | \
		python3 -c "import sys,json; d=json.load(sys.stdin); [print(f\"  {t['labels'].get('job','?'):20} {t['health']}\") for t in d.get('data',{}).get('activeTargets',[])]" 2>/dev/null || echo "  Unable to fetch targets"

# =============================================================================
# NGINX Commands
# =============================================================================

# The edge nginx runs in k3s since phase 8 (MCheli/homelab-k8s apps/edge). Its
# config is a ConfigMap there (edit by PR); the reloader sidecar tests and
# reloads on its own. These run the same commands in the pod by hand.
nginx-test:
	$(KUBECTL) -n edge exec deploy/nginx -c nginx -- nginx -t -c /etc/nginx/main/nginx.conf

nginx-reload:
	$(KUBECTL) -n edge exec deploy/nginx -c nginx -- nginx -s reload -c /etc/nginx/main/nginx.conf

# =============================================================================
# Monitoring Stack Commands
# =============================================================================

# Prometheus and Grafana run in k3s since 2026-12-07: their config is a
# ConfigMap in MCheli/homelab-k8s (apps/prometheus, apps/grafana), and a merged
# change rolls the pod by itself. These targets only force a reload.
prometheus-reload:
	curl -sf -X POST http://192.168.1.179:30160/-/reload && echo "Prometheus config reloaded"

grafana-reload:
	$(KUBECTL) -n grafana rollout restart deploy/grafana
	$(KUBECTL) -n grafana rollout status deploy/grafana --timeout=180s

# =============================================================================
# Kubernetes (k3s) Commands
# Manifests live in MCheli/homelab-k8s; Argo CD deploys what is on its main.
# These targets only observe and restart; config changes go through that repo.
# =============================================================================

define need_app
	@if [ -z "$(a)" ]; then echo "Error: specify the app with a=NAME ($(K8S_APPS))"; exit 1; fi
endef

k8s-status:
	@echo "=== Argo CD Applications ==="
	@$(KUBECTL) -n argocd get applications.argoproj.io
	@echo ""
	@echo "=== Deployments ==="
	@$(KUBECTL) get deploy -A | grep -v -E '^kube-system '
	@echo ""
	@echo "=== Postgres clusters (CloudNativePG) ==="
	@$(KUBECTL) get clusters.postgresql.cnpg.io -A

# d=DEPLOYMENT picks one when the namespace has several (deptrack: d=deptrack-apiserver).
# Workload whose logs `k8s-logs a=APP` follows when it isn't deploy/APP.
K8S_LOGS_edge := deploy/nginx -c nginx
K8S_LOGS_fluent-bit := ds/fluent-bit
k8s-logs:
	$(need_app)
	$(KUBECTL) -n $(a) logs -f --tail=100 $(or $(if $(d),deploy/$(d)),$(K8S_LOGS_$(a)),deploy/$(a))

# Every Deployment in the app's namespace (or only d=DEPLOYMENT).
k8s-restart:
	$(need_app)
	@for dep in $(if $(d),deployment/$(d),$$($(KUBECTL) -n $(a) get deploy -o name)); do \
		$(KUBECTL) -n $(a) rollout restart $$dep && \
		$(KUBECTL) -n $(a) rollout status $$dep --timeout=600s || exit 1; done

k8s-psql:
	$(need_app)
	$(KUBECTL) -n $(a) exec -it $(a)-db-1 -c postgres -- psql -U postgres -d $$($(KUBECTL) -n $(a) get clusters.postgresql.cnpg.io $(a)-db -o jsonpath='{.spec.bootstrap.initdb.database}')

k8s-dump:
	$(need_app)
	$(KUBECTL) -n $(a) delete job manual-dump --ignore-not-found
	$(KUBECTL) -n $(a) create job manual-dump --from=cronjob/$(a)-db-dump
	$(KUBECTL) -n $(a) wait --for=condition=complete job/manual-dump --timeout=300s
	$(KUBECTL) -n $(a) logs job/manual-dump
	$(KUBECTL) -n $(a) delete job manual-dump

# Rollback to Compose (data of a database app as of its cutover). nginx must be
# pointed back by hand: the comment above the app's backend line in
# infrastructure/nginx/conf.d/production.conf names the old upstream.
k8s-rollback:
	$(need_app)
	@if [ "$(a)" = homelab-mcp ]; then scripts/k8s-rollback-homelab-mcp.sh; exit $$?; fi
	@if [ "$(a)" = uptime-kuma ]; then scripts/k8s-move-uptime-kuma.sh rollback; exit $$?; fi
	@if [ "$(a)" = edge ] || [ "$(a)" = nginx ]; then scripts/k8s-move-p8.sh edge-rollback; exit $$?; fi
	@if [ "$(a)" = tallied ]; then scripts/k8s-move-p8.sh tallied-rollback; exit $$?; fi
	@if [ "$(a)" = fluent-bit ]; then scripts/k8s-move-p8.sh fluent-bit-rollback; exit $$?; fi
	@if [ -n "$(filter $(a),$(K8S_P7))" ]; then scripts/k8s-move-p7.sh rollback $(a); exit $$?; fi
	@if [ "$(a)" = house-transcriber ] && [ "$$($(KUBECTL) -n $(a) get deploy $(a) -o jsonpath='{.spec.replicas}')" != 0 ]; then \
		echo "Scale house-transcriber to 0 in MCheli/homelab-k8s first: two instances would append every line twice."; exit 1; fi
	$(if $(filter $(a),$(K8S_HAND_SCALED)),$(KUBECTL) -n $(a) scale deploy/$(a) --replicas=0 && $(KUBECTL) -n $(a) wait --for=delete pod -l app.kubernetes.io/name=$(a) --timeout=120s)
	$(if $(filter $(a),$(K8S_AI_CONTEXT)),$(DC_AI),$(DC)) --profile legacy-k8s-moved up -d $(or $(K8S_COMPOSE_$(a)),$(a))
	@echo ""
	@echo "Now edit production.conf: set the $(a) backend back to its Compose upstream (see the comment there), then:"
	@echo "  make nginx-test && make nginx-reload"
	@echo "(basic-memory: also point knowledge/homelab-mcp and the recent-ai-changes cron line back; infrastructure/ai-context/README.md)"

# =============================================================================
# Python Commands
# =============================================================================

venv:
	python3 -m venv venv
	@echo "Virtual environment created. Activate with: source venv/bin/activate"

deps:
	. venv/bin/activate && pip install -r requirements.txt

# =============================================================================
# Utility Commands
# =============================================================================

shell:
ifndef s
	@echo "Error: Specify service with s=NAME"
	@echo "Example: make shell s=nginx"
	@exit 1
endif
	docker exec -it $(s) /bin/sh || docker exec -it $(s) /bin/bash

clean:
	docker container prune -f
	docker image prune -f

clean-all:
	@echo "WARNING: This will remove all unused Docker resources!"
	@read -p "Are you sure? [y/N] " confirm && [ "$$confirm" = "y" ] || exit 1
	docker system prune -a -f

test:
	@echo "Running infrastructure tests..."
	. venv/bin/activate && python scripts/test_infrastructure.py

# =============================================================================
# Quick Access Commands
# =============================================================================

# Open Grafana in browser (macOS)
open-grafana:
	open https://dashboard.ops.markcheli.com

# Open logs dashboard in browser (macOS)
open-logs:
	open https://logs.ops.markcheli.com

# Open Prometheus in browser (macOS)
open-prometheus:
	open https://prometheus.ops.markcheli.com

# Show recent git commits
git-log:
	git log --oneline -10

# Quick git status
git-status:
	git status -s
