# 83RR PowerEdge Infrastructure Makefile
# Everything runs in k3s, deployed by Argo CD from MCheli/homelab-k8s (private).
# These targets observe, restart, roll back and build; config changes are PRs
# to homelab-k8s. Run them on the server (~/83rr-poweredge) as mcheli.

.PHONY: help status health test venv deps setup lock check-lock test-unit \
        k8s-status k8s-logs k8s-restart k8s-psql k8s-dump k8s-rollback k8s-image \
        deploy-tasks deploy-cookbook purge-cache \
        nginx-test nginx-reload prometheus-reload grafana-reload \
        open-grafana open-logs open-prometheus

KUBECTL := kubectl --kubeconfig $(HOME)/.kube/config
NODE := 192.168.1.179

help:
	@echo "83RR PowerEdge (k3s + Argo CD; manifests in MCheli/homelab-k8s)"
	@echo ""
	@echo "Health:"
	@echo "  make status              - Argo CD apps not Synced/Healthy, pods not Running, disk, memory"
	@echo "  make health              - Public URLs, k3s workloads, Prometheus/Grafana/OpenSearch"
	@echo "  make test                - Full infrastructure test (scripts/test_infrastructure.py)"
	@echo ""
	@echo "Apps (a=APP is the namespace: tasks, cookbook, seafile, edge, ...):"
	@echo "  make k8s-status          - Argo CD apps, Deployments, Postgres clusters"
	@echo "  make k8s-logs a=APP      - Follow an app's logs (d=DEPLOYMENT when it has several)"
	@echo "  make k8s-restart a=APP   - Rolling restart of its Deployments (demos reseed on start)"
	@echo "  make k8s-psql a=APP      - psql as postgres in an app's CloudNativePG database"
	@echo "  make k8s-dump a=APP      - Run the app's nightly pg_dump job now"
	@echo "  make k8s-image i=NAME    - Build + push a server-built image (nginx-edge)"
	@echo "  make k8s-rollback a=APP  - RETIRED 2026-12-16 (Compose volumes deleted, Tasks #290): refuses to run"
	@echo "  make deploy-tasks / deploy-cookbook - DB backup, newest image now, checks"
	@echo "  make purge-cache s=NAME  - Purge Cloudflare's cache for a site (cookbook, personal-website, ...)"
	@echo ""
	@echo "Edge nginx and monitoring (all in k3s):"
	@echo "  make nginx-test / nginx-reload        - nginx -t / reload in the edge pod"
	@echo "  make prometheus-reload / grafana-reload"
	@echo ""
	@echo "Python (venv at ./venv): make setup (uv sync, or pip from requirements.txt without uv),"
	@echo "  make test-unit (host scripts' unit tests), make lock (after editing pyproject.toml)"

# =============================================================================
# Health
# =============================================================================

status:
	@echo "=== Argo CD applications not Synced/Healthy ==="
	@$(KUBECTL) -n argocd get applications.argoproj.io --no-headers | awk '$$2!="Synced" || $$3!="Healthy" {print "  " $$0; bad=1} END {if (!bad) print "  none"}'
	@echo ""
	@echo "=== Pods not Running/Completed ==="
	@$(KUBECTL) get pods -A --no-headers | awk '$$4!="Running" && $$4!="Completed" {print "  " $$1 "/" $$2 " " $$4; bad=1} END {if (!bad) print "  none"}'
	@echo ""
	@echo "=== Disk ==="
	@df -h / /data /storage 2>/dev/null | sed 's/^/  /'
	@echo ""
	@echo "=== Memory ==="
	@free -h | head -2 | sed 's/^/  /'

health:
	@echo "=== Service Health Checks ==="
	@echo ""
	@echo "Public sites and demos (through the edge):"
	@for u in https://www.markcheli.com https://flask.markcheli.com/health https://tasks.markcheli.com/api/health https://cookbook.markcheli.com/api/health https://money.markcheli.com/api/v1/health https://files.markcheli.com/api2/ping/ https://knowledge.markcheli.com/api/health https://ntfy.markcheli.com/v1/health https://tasks-demo.markcheli.com/api/health https://cookbook-demo.markcheli.com/api/health https://money-demo.markcheli.com/api/v1/health https://energy.ops.markcheli.com/api/health; do \
		printf "  %s " "$$u"; curl -sf -o /dev/null -w "%{http_code}" "$$u" && echo " [OK]" || echo " [FAIL]"; done
	@echo ""
	@echo "k3s Deployments not fully ready:"
	@$(KUBECTL) get deploy -A --no-headers 2>/dev/null | awk '{split($$3,r,"/"); if (r[1]!=r[2] && r[2]!=0) {print "  " $$1 "/" $$2 " " $$3; bad=1}} END {if (!bad) print "  none [OK]"}' || echo "  kubectl failed [FAIL]"
	@echo ""
	@printf "Prometheus: "; curl -sf http://$(NODE):30160/-/healthy >/dev/null && echo "[OK]" || echo "[FAIL]"
	@printf "Grafana:    "; curl -sf -o /dev/null http://$(NODE):30161/api/health && echo "[OK]" || echo "[FAIL]"
	@printf "OpenSearch: "; curl -sf http://$(NODE):30162/_cluster/health | grep -q '"status"' && echo "[OK]" || echo "[FAIL]"
	@echo ""
	@echo "=== Prometheus Targets ==="
	@curl -sf http://$(NODE):30160/api/v1/targets 2>/dev/null | \
		python3 -c "import sys,json; d=json.load(sys.stdin); [print(f\"  {t['labels'].get('job','?'):20} {t['health']}\") for t in d.get('data',{}).get('activeTargets',[])]" 2>/dev/null || echo "  Unable to fetch targets"

test:
	@echo "Running infrastructure tests..."
	. venv/bin/activate && python scripts/test_infrastructure.py

# =============================================================================
# k3s apps
# =============================================================================

define need_app
	@if [ -z "$(a)" ]; then echo "Error: specify the app with a=NAME (its namespace; kubectl get ns)"; exit 1; fi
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

# Workload whose logs `k8s-logs a=APP` follows when it isn't deploy/APP.
K8S_LOGS_edge := deploy/nginx -c nginx
K8S_LOGS_fluent-bit := ds/fluent-bit
K8S_LOGS_node-exporter := ds/node-exporter
K8S_LOGS_deptrack := deploy/deptrack-apiserver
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

# Images built here, pushed to the local registry (homelab-k8s apps/registry).
k8s-image:
	@if [ -z "$(i)" ]; then echo "Error: i=nginx-edge"; exit 1; fi
	scripts/k8s-image.sh $(i)

# Back to the old Compose service (data as of its cutover). Works while the
# Compose definitions and Docker volumes exist (until Tasks #290).
k8s-rollback:
	$(need_app)
	scripts/k8s-rollback.sh $(a)

# Tasks and Cookbook: DB backup, then the newest image now (Argo CD Image
# Updater rolls new images by itself within ~2 minutes anyway).
deploy-tasks:
	scripts/tasks-deploy.sh
deploy-cookbook:
	scripts/cookbook-deploy.sh

purge-cache:
ifndef s
	@echo "Error: Specify the site with s=NAME (cookbook, personal-website, flask-api, tallied)"
	@exit 1
endif
	@. venv/bin/activate && python scripts/cloudflare_cache_purge.py $(s)

# =============================================================================
# Edge nginx and monitoring
# =============================================================================

# The edge's config is a ConfigMap in homelab-k8s apps/edge (edit by PR); its
# reloader sidecar tests and reloads on its own. These do the same by hand.
nginx-test:
	$(KUBECTL) -n edge exec deploy/nginx -c nginx -- nginx -t -c /etc/nginx/main/nginx.conf

nginx-reload:
	$(KUBECTL) -n edge exec deploy/nginx -c nginx -- nginx -s reload -c /etc/nginx/main/nginx.conf

# Prometheus and Grafana config live in homelab-k8s (apps/prometheus,
# apps/grafana); a merged change rolls the pod by itself. These only force it.
prometheus-reload:
	curl -sf -X POST http://$(NODE):30160/-/reload && echo "Prometheus config reloaded"

grafana-reload:
	$(KUBECTL) -n grafana rollout restart deploy/grafana
	$(KUBECTL) -n grafana rollout status deploy/grafana --timeout=180s

# =============================================================================
# Python
# =============================================================================

# Dependencies: pyproject.toml, locked in uv.lock. requirements.txt is generated
# from the lock (make lock) for hosts without uv, like the server. Both paths
# keep the venv at ./venv, which cron and the scripts run (venv/bin/python).
UV := $(shell command -v uv 2>/dev/null)
REQ_HEADER := \# generated from uv.lock by `make lock`; edit pyproject.toml instead
UV_EXPORT := uv export --frozen --no-dev --no-hashes --no-emit-project --no-header
UNIT_TESTS := scripts/test_ha_*.py scripts/test_deptrack_*.py scripts/test_host_apply.py scripts/test_image_cleanup.py scripts/test_smart_health.py scripts/test_server_thermals.py scripts/test_memory_errors.py scripts/ai-context/test_*.py scripts/test_crontab.py scripts/test_backup_steps.py scripts/test_backup_mirror.py scripts/test_offsite_backup.py scripts/test_nas_dsm_cert_deploy.py scripts/test_renew_letsencrypt.py scripts/test_cloudflare_ddns.py scripts/test_nas_mount_retry.py scripts/test_nas_ups_poweroff.py scripts/test_nas_dsm_warning_monitor.py
export UV_PROJECT_ENVIRONMENT := venv

setup:
ifneq ($(UV),)
	uv sync --frozen
else
	test -x venv/bin/python || python3 -m venv venv
	venv/bin/pip install -r requirements.txt
endif

lock:
	uv lock
	{ echo '$(REQ_HEADER)'; $(UV_EXPORT); } > requirements.txt

check-lock:
	uv lock --check
	@{ echo '$(REQ_HEADER)'; $(UV_EXPORT); } | diff -u requirements.txt - && echo "requirements.txt matches uv.lock"

test-unit:
ifneq ($(UV),)
	uv run --frozen pytest -q $(UNIT_TESTS)
else
	venv/bin/python -m unittest $(UNIT_TESTS)
endif

# Older names for the same steps.
venv deps: setup

# =============================================================================
# Browser shortcuts (macOS, on the LAN)
# =============================================================================

open-grafana:
	open https://dashboard.ops.markcheli.com

open-logs:
	open https://logs.ops.markcheli.com

open-prometheus:
	open https://prometheus.ops.markcheli.com
