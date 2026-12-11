#!/usr/bin/env python3
"""
Comprehensive infrastructure health test suite
Tests all services, containers, URLs, and functionality to ensure system is working correctly.

This script should be run:
- Before any git commits
- After deployment changes
- When verifying system health
- During troubleshooting sessions
"""

import os
import sys
import time
import json
import subprocess
from datetime import datetime, timezone
from pathlib import Path
import requests
import urllib3
from dotenv import load_dotenv

# OpenSearch runs in k3s since 2026-12-07 (MCheli/homelab-k8s apps/opensearch);
# its NodePort answers the host and Docker, not LAN devices.
OPENSEARCH_URL = os.environ.get("OPENSEARCH_URL", "http://192.168.1.179:30162")

# Disable SSL warnings for self-signed certificates
urllib3.disable_warnings(urllib3.exceptions.InsecureRequestWarning)

class InfrastructureHealthTest:
    def __init__(self):
        load_dotenv()

        # Test configuration
        self.public_services = {
            'personal-website': {
                'url': 'https://www.markcheli.com',
                'expected_content': 'Mark Cheli',
                'description': 'Personal website'
            },
            'flask-api': {
                'url': 'https://flask.markcheli.com/health',
                'expected_content': 'healthy',
                'description': 'Flask API health endpoint'
            },
            'cookbook': {
                'url': 'https://cookbook.markcheli.com/api/health',
                'expected_content': 'ok',
                'description': 'Cookbook app (FastAPI + Vue)'
            },
            'cookbook-recipes': {
                'url': 'https://cookbook.markcheli.com/r/garlic-butter-shrimp',
                'expected_content': 'application/ld+json',
                'description': 'Cookbook public recipe page with schema.org data'
            },
            'plex': {
                # /web is the public login page; "/" returns 401 since
                # 2026-10-18 (Plex no longer trusts nginx traffic as LAN).
                'url': 'https://videos.markcheli.com/web/index.html',
                'expected_content': 'plex',
                'description': 'Plex Media Server'
            },
            'seafile': {
                'url': 'https://files.markcheli.com',
                'expected_content': 'seafile',
                'description': 'Seafile file sync and share'
            },
            'seafile-notification': {
                'url': 'https://files.markcheli.com/notification/ping',
                'expected_content': 'pong',
                'description': 'Seafile notification server (desktop sync push)'
            },
            'home-assistant': {
                'url': 'https://home.markcheli.com',
                'expected_content': 'Home Assistant',
                'description': 'Home Assistant (proxied by nginx)'
            },
            'tallied': {
                # App UI is Google SSO; the unauthenticated API health endpoint
                # is the meaningful liveness check.
                'url': 'https://money.markcheli.com/api/v1/health',
                'expected_content': '"status":"ok"',
                'description': 'Tallied personal finance API health'
            },
            'tasks': {
                'url': 'https://tasks.markcheli.com/api/health',
                'expected_content': '"status":"ok"',
                'description': 'Tasks API health'
            },
            'tasks-demo': {
                'url': 'https://tasks-demo.markcheli.com/api/auth/config',
                'expected_content': '"demo_mode":true',
                'description': 'Tasks public demo (read-only, made-up data)'
            },
            'cookbook-demo': {
                'url': 'https://cookbook-demo.markcheli.com/api/auth/config',
                'expected_content': '"demo_mode":true',
                'description': 'Cookbook public demo (read-only, made-up data)'
            },
            'tallied-demo': {
                'url': 'https://money-demo.markcheli.com/api/v1/health',
                'expected_content': '"status":"ok"',
                'description': 'Tallied public demo API health (read-only, made-up data)'
            },
            'knowledge': {
                # App UI is Google SSO; the unauthenticated health endpoint reports
                # liveness and the index status.
                'url': 'https://knowledge.markcheli.com/api/health',
                'expected_content': '"status"',
                'description': 'Knowledge (notes vault reader) API health'
            },
            'session-dispatch': {
                # k3s since 2026-12-08 (NodePort 30144), the claude.ai Session dispatch
                # connector (replaced homelab-mcp's bus_* tools). Every MCP call needs a
                # token; the public OAuth metadata shows the app answers.
                'url': 'https://dispatch.markcheli.com/.well-known/oauth-authorization-server',
                'expected_content': '"issuer"',
                'description': 'session-dispatch (claude.ai connector) OAuth metadata'
            },
            'imessage-mcp': {
                # claude.ai "iMessage" connector (NodePort 30143); only the MCP/OAuth
                # paths are public, so check the OAuth metadata like session-dispatch.
                'url': 'https://imessage.markcheli.com/.well-known/oauth-authorization-server',
                'expected_content': '"issuer"',
                'description': 'imessage-mcp (claude.ai connector) OAuth metadata'
            },
            'control': {
                # claude.ai "83rr control" connector, served by control-page (NodePort 30220).
                'url': 'https://control.markcheli.com/.well-known/oauth-authorization-server',
                'expected_content': '"issuer"',
                'description': '83rr control (claude.ai connector) OAuth metadata'
            },
            'mcp-directory': {
                # Static page listing the connectors (NodePort 30145).
                'url': 'https://mcp.markcheli.com/',
                'expected_content': 'MCP connectors',
                'description': 'MCP connector directory page'
            },
            'server-site': {
                # Static architecture page (NodePort 30221).
                'url': 'https://server.markcheli.com/',
                'expected_content': 'Home Server Architecture',
                'description': 'Server architecture page'
            },
            'knowledge-demo': {
                # Knowledge in demo mode (NodePort 30108), made-up vault rebuilt on start.
                'url': 'https://knowledge-demo.markcheli.com/api/health',
                'expected_content': '"status":"ok"',
                'description': 'Knowledge public demo API health (made-up vault)'
            },
            'ntfy': {
                # k3s since 2026-12-07 (NodePort 30105); the alert path to the phone.
                'url': 'https://ntfy.markcheli.com/v1/health',
                'expected_content': '"healthy":true',
                'description': 'ntfy push server health'
            },
            'uptime-kuma': {
                # "/" is a deliberate nginx 302 to the public status page.
                'url': 'https://status.markcheli.com/status/homelab',
                'expected_content': 'homelab status',
                'description': 'Uptime Kuma public status page'
            }
        }

        # Basic-auth credentials for the "Ops Services" nginx gate
        # (infrastructure/nginx/.htpasswd, gitignored, baked into the nginx
        # image). Optional: if set in .env / the environment, gated services are
        # tested end-to-end (expect 200 + content); otherwise the test verifies
        # the gate itself (401 + Basic challenge from nginx).
        self.ops_auth = None
        ops_user = os.getenv('OPS_BASIC_AUTH_USER')
        ops_password = os.getenv('OPS_BASIC_AUTH_PASSWORD')
        if ops_user and ops_password:
            self.ops_auth = (ops_user, ops_password)

        # LAN-only services (skip if not on LAN)
        # 'auth_gate': nginx auth_basic realm configured for that vhost in
        # infrastructure/nginx/conf.d/production.conf (commit b5158c3).
        self.lan_services = {
            'opensearch-dashboards': {
                'url': 'https://logs.ops.markcheli.com',
                'expected_content': 'OpenSearch',
                'description': 'OpenSearch Dashboards',
                'auth_gate': 'Ops Services'
            },
            'opensearch-api': {
                'url': 'https://opensearch.ops.markcheli.com',
                'expected_content': 'cluster_name',
                'description': 'OpenSearch REST API',
                'auth_gate': 'Ops Services'
            },
            'grafana': {
                'url': 'https://dashboard.ops.markcheli.com',
                'expected_content': 'Grafana',
                'description': 'Grafana monitoring dashboard'
            },
            'prometheus': {
                'url': 'https://prometheus.ops.markcheli.com',
                'expected_content': 'Prometheus',
                'description': 'Prometheus metrics database',
                'auth_gate': 'Ops Services'
            },
            'daily-report': {
                'url': 'https://report.ops.markcheli.com/health',
                'expected_content': '"status": "ok"',
                'description': 'Daily report preview service health'
            },
            'energy-monitor': {
                'url': 'https://energy.ops.markcheli.com/api/health',
                'expected_content': '"ok": true',
                'description': 'Energy monitor panel tool health'
            },
            'openclaw': {
                'url': 'https://openclaw.ops.markcheli.com',
                'expected_content': 'OpenClaw',
                'description': 'OpenClaw control UI'
            },
            'deptrack': {
                # k3s since 2026-12-07: /api -> apiserver (NodePort 30107),
                # / -> frontend (30106). /api/version needs no login.
                'url': 'https://deptrack.ops.markcheli.com/api/version',
                'expected_content': '"version"',
                'description': 'Dependency-Track API version'
            }
        }

        # Hostnames that must resolve. *.ops records are DNS-only and must
        # point at the LAN IP (LOCAL_IP in .env).
        self.dns_domains = [
            'www.markcheli.com',
            'flask.markcheli.com',
            'cookbook.markcheli.com',
            'videos.markcheli.com',
            'files.markcheli.com',
            'home.markcheli.com',
            'money.markcheli.com',
            'tasks.markcheli.com',
            'tasks-demo.markcheli.com',
            'cookbook-demo.markcheli.com',
            'money-demo.markcheli.com',
            'knowledge.markcheli.com',
            'knowledge-demo.markcheli.com',
            'dispatch.markcheli.com',
            'imessage.markcheli.com',
            'control.markcheli.com',
            'mcp.markcheli.com',
            'server.markcheli.com',
            'status.markcheli.com',
            'ntfy.markcheli.com',
            'minecraft.markcheli.com',
            'dashboard.ops.markcheli.com',
            'prometheus.ops.markcheli.com',
            'logs.ops.markcheli.com',
            'opensearch.ops.markcheli.com',
            'report.ops.markcheli.com',
            'energy.ops.markcheli.com',
            'openclaw.ops.markcheli.com',
            'deptrack.ops.markcheli.com',
            'server.ops.markcheli.com',
            'argocd.ops.markcheli.com',
            'memory.ops.markcheli.com',
            'dispatch.ops.markcheli.com'
        ]

        # Docker containers expected to run: none. Everything is in k3s
        # (expected_k3s below); the Compose definitions are rollback copies
        # (profile legacy-k8s-moved, until Tasks #290) and must stay stopped.
        # A running container is reported as a rollback in progress.
        self.expected_containers = {}

        # Apps in k3s (MCheli/homelab-k8s): namespace -> Deployment name(s)
        # (the old Compose container_name) and its CloudNativePG cluster, if any.
        self.expected_k3s = {
            'personal-website': {'deployment': 'personal-website', 'cnpg': None},
            'flask-api': {'deployment': 'flask-api', 'cnpg': None},
            'tasks-demo': {'deployment': 'tasks-demo', 'cnpg': 'tasks-demo-db'},
            'cookbook-demo': {'deployment': 'cookbook-demo', 'cnpg': 'cookbook-demo-db'},
            'tallied-demo': {'deployment': 'tallied-demo', 'cnpg': 'tallied-demo-db'},
            'ntfy': {'deployment': 'ntfy', 'cnpg': None},
            'house-transcriber': {'deployment': 'house-transcriber', 'cnpg': None},
            'deptrack': {'deployment': ['deptrack-apiserver', 'deptrack-frontend'], 'cnpg': 'deptrack-db'},
            # AI Context notes stack (phase 5b, 2026-12-07)
            'basic-memory': {'deployment': 'basic-memory', 'cnpg': None},
            'knowledge': {'deployment': 'knowledge', 'cnpg': None},
            # claude.ai connectors of the per-app MCP split (homelab-mcp retired)
            'session-dispatch': {'deployment': 'session-dispatch', 'cnpg': None},
            'imessage-mcp': {'deployment': 'imessage-mcp', 'cnpg': None},
            'mcp-directory': {'deployment': 'mcp-directory', 'cnpg': None},
            # Knowledge demo (made-up vault, emptyDir, reset nightly)
            'knowledge-demo': {'deployment': 'knowledge-demo', 'cnpg': None},
            # Static architecture page and its LAN-only preview
            'server-site': {'deployment': ['server-site', 'server-site-preview'], 'cnpg': None},
            # Observability (phase 6, 2026-12-07; Uptime Kuma since that evening, #288).
            'uptime-kuma': {'deployment': 'uptime-kuma', 'cnpg': None},
            'prometheus': {'deployment': 'prometheus', 'cnpg': None},
            'node-exporter': {'daemonset': 'node-exporter', 'cnpg': None},
            'grafana': {'deployment': 'grafana', 'cnpg': None},
            'opensearch': {'deployment': 'opensearch', 'cnpg': None},
            'opensearch-dashboards': {'deployment': 'opensearch-dashboards', 'cnpg': None},
            'daily-report': {'deployment': 'daily-report', 'cnpg': None},
            # Media, games and Seafile (phase 7, 2026-12-07/08).
            'openclaw': {'deployment': 'openclaw', 'cnpg': None},
            'minecraft': {'deployment': 'minecraft', 'cnpg': None},
            'asa': {'deployment': 'asa', 'cnpg': None},
            'plex': {'deployment': 'plex', 'cnpg': None},
            'seafile': {'deployment': ['seafile', 'seafile-db', 'seafile-redis', 'seafile-notification'], 'cnpg': None},
            # Phase 8 (2026-12-07): Tallied with its public Postgres.
            'tallied': {'deployment': ['tallied', 'tallied-scheduler'], 'cnpg': 'tallied-db'},
            # Production apps with their databases (phase 4, 2026-12-08)
            'tasks': {'deployment': 'tasks', 'cnpg': 'tasks-db'},
            'cookbook': {'deployment': 'cookbook', 'cnpg': 'cookbook-db'},
            'energy-monitor': {'deployment': 'energy-monitor', 'cnpg': 'energy-monitor-db'},
            # Phase 8 (2026-12-07): the edge nginx (+ exporter sidecar) and Fluent Bit
            'edge': {'deployment': 'nginx', 'cnpg': None},
            'fluent-bit': {'daemonset': 'fluent-bit', 'cnpg': None},
            # Phase 9 (2026-12-07): the read-only control page and the local
            # registry for the server-built images (#292).
            # control-actions (Dec 2026) holds the write rights for the page's actions.
            'control-page': {'deployment': ['control-page', 'control-actions'], 'cnpg': None},
            'registry': {'deployment': 'registry', 'cnpg': None},
        }

        self.results = []
        self.failures = []

    def log_test(self, test_name, status, message, details=None):
        """Log test result"""
        result = {
            'test': test_name,
            'status': status,
            'message': message,
            'timestamp': datetime.now(timezone.utc).isoformat(),
            'details': details
        }
        self.results.append(result)

        status_icon = "✅" if status == "PASS" else "❌" if status == "FAIL" else "⚠️"
        print(f"{status_icon} {test_name}: {message}")

        if status == "FAIL":
            self.failures.append(result)
            if details:
                print(f"   Details: {details}")

    def run_command(self, command):
        """Execute a command locally (an argument list, no shell)"""
        try:
            result = subprocess.run(command, capture_output=True, text=True, timeout=30)
            return result.returncode == 0, result.stdout, result.stderr
        except subprocess.TimeoutExpired:
            return False, "", "Command timed out"
        except Exception as e:
            return False, "", str(e)

    def test_dns_resolution(self):
        """Test DNS resolution for all services"""
        print("\n🔍 Testing DNS Resolution")
        print("=" * 50)

        import socket
        local_ip = os.getenv('LOCAL_IP')
        unresolved = []
        wrong_lan_ip = []
        for domain in self.dns_domains:
            try:
                addrs = sorted({ai[4][0] for ai in socket.getaddrinfo(domain, None, socket.AF_INET)})
            except socket.gaierror:
                print(f"❌ {domain} failed to resolve")
                unresolved.append(domain)
                continue
            if domain.endswith('.ops.markcheli.com') and local_ip and local_ip not in addrs:
                print(f"❌ {domain} resolves to {', '.join(addrs)} (expected LAN IP {local_ip})")
                wrong_lan_ip.append(domain)
            else:
                print(f"✅ {domain} resolves")

        if unresolved:
            self.log_test("DNS Resolution", "FAIL", f"Unresolvable: {', '.join(unresolved)}")
        else:
            self.log_test("DNS Resolution", "PASS", f"All {len(self.dns_domains)} hostnames resolve")

        if local_ip and wrong_lan_ip:
            self.log_test("DNS LAN Records", "FAIL", f"*.ops not pointing at LOCAL_IP: {', '.join(wrong_lan_ip)}")
        elif local_ip:
            self.log_test("DNS LAN Records", "PASS", "All *.ops records point at LOCAL_IP")

    def test_container_health(self):
        """Test Docker container status"""
        print("\n🐳 Testing Container Health")
        print("=" * 50)

        success, output, error = self.run_command(
            ["docker", "ps", "--format", "{{.Names}},{{.Status}},{{.Image}}"])

        if not success:
            self.log_test("Container Health", "FAIL", "Could not connect to server or get container status", error)
            return

        running_containers = {}
        for line in output.strip().split('\n'):
            if line:
                parts = line.split(',')
                if len(parts) >= 2:
                    name = parts[0]
                    status = parts[1]
                    running_containers[name] = status

        # Check expected containers
        for container, criteria in self.expected_containers.items():
            if container in running_containers:
                status = running_containers[container]
                if criteria['status'] == 'running' and 'Up' in status:
                    if criteria['health'] == 'healthy' and 'healthy' not in status.lower():
                        self.log_test(f"Container: {container}", "WARN", f"Running but not healthy: {status}")
                    else:
                        self.log_test(f"Container: {container}", "PASS", f"Running: {status}")
                else:
                    self.log_test(f"Container: {container}", "FAIL", f"Not running: {status}")
            else:
                self.log_test(f"Container: {container}", "FAIL", "Container not found")

        # Anything running in Docker that isn't expected is a rollback in
        # progress (or a scratch container): worth a look, not a failure.
        extra = sorted(set(running_containers) - set(self.expected_containers))
        if extra:
            self.log_test("Docker", "WARN", f"Running outside k3s (rollback?): {', '.join(extra)}")
        elif not self.expected_containers:
            self.log_test("Docker", "PASS", "Nothing runs in Docker (everything is in k3s)")

    def test_k3s_workloads(self):
        """Test the k3s apps: Deployments ready, CloudNativePG clusters healthy, Argo CD synced"""
        print("\n☸️  Testing k3s Workloads")
        print("=" * 50)

        ok, out, err = self.run_command(
            ["kubectl", "get", "deployments,daemonsets,clusters.postgresql.cnpg.io", "-A", "-o", "json"])
        if not ok:
            self.log_test("k3s", "FAIL", "kubectl failed (run on the server; KUBECONFIG=~/.kube/config)", err.strip()[:200])
            return
        items = json.loads(out).get('items', [])
        deployments = {(i['metadata']['namespace'], i['metadata']['name']): i for i in items if i['kind'] == 'Deployment'}
        daemonsets = {(i['metadata']['namespace'], i['metadata']['name']): i for i in items if i['kind'] == 'DaemonSet'}
        clusters = {(i['metadata']['namespace'], i['metadata']['name']): i for i in items if i['kind'] == 'Cluster'}

        for ns, want in self.expected_k3s.items():
            if want.get('daemonset'):
                ds = daemonsets.get((ns, want['daemonset']))
                if ds is None:
                    self.log_test(f"k3s: {ns}", "FAIL", "DaemonSet not found")
                    continue
                st = ds.get('status', {})
                ready, desired = st.get('numberReady', 0), st.get('desiredNumberScheduled', 0)
                self.log_test(f"k3s: {ns}", "PASS" if desired > 0 and ready >= desired else "FAIL",
                              f"{ready}/{desired} ready (DaemonSet)")
                continue
            names = want['deployment'] if isinstance(want['deployment'], list) else [want['deployment']]
            for name in names:
                label = f"k3s: {ns}" if name == ns else f"k3s: {ns}/{name}"
                d = deployments.get((ns, name))
                if d is None:
                    self.log_test(label, "FAIL", "Deployment not found")
                    continue
                ready = d.get('status', {}).get('readyReplicas', 0) or 0
                desired = d.get('spec', {}).get('replicas', 1)
                status = "PASS" if desired > 0 and ready >= desired else "FAIL"
                self.log_test(label, status, f"{ready}/{desired} ready")
            if want['cnpg']:
                c = clusters.get((ns, want['cnpg']))
                phase = (c or {}).get('status', {}).get('phase', 'not found')
                status = "PASS" if phase == 'Cluster in healthy state' else "FAIL"
                self.log_test(f"k3s: {ns}/{want['cnpg']}", status, phase)

        ok, out, err = self.run_command(
            ["kubectl", "-n", "argocd", "get", "applications.argoproj.io", "-o", "json"])
        if not ok:
            self.log_test("Argo CD", "FAIL", "Could not list Applications", err.strip()[:200])
            return
        bad = [f"{a['metadata']['name']} ({a.get('status', {}).get('sync', {}).get('status')}/"
               f"{a.get('status', {}).get('health', {}).get('status')})"
               for a in json.loads(out).get('items', [])
               if a.get('status', {}).get('sync', {}).get('status') != 'Synced'
               or a.get('status', {}).get('health', {}).get('status') != 'Healthy']
        if bad:
            self.log_test("Argo CD", "FAIL", f"Not Synced/Healthy: {', '.join(bad)}")
        else:
            self.log_test("Argo CD", "PASS", "All Applications Synced and Healthy")

    def test_opensearch_functionality(self):
        """Test OpenSearch cluster health and log ingestion"""
        print("\n🔎 Testing OpenSearch Functionality")
        print("=" * 50)

        # Test cluster health
        # OpenSearch in k3s since 2026-12-07: its NodePort answers the host.
        success, output, error = self.run_command(["curl", "-s", "-m", "20", f"{OPENSEARCH_URL}/_cluster/health"])
        if success:
            try:
                health_data = json.loads(output)
                if health_data.get('status') in ['green', 'yellow']:
                    self.log_test("OpenSearch Cluster", "PASS", f"Cluster status: {health_data.get('status')}")
                else:
                    self.log_test("OpenSearch Cluster", "FAIL", f"Cluster unhealthy: {health_data.get('status')}")
            except json.JSONDecodeError:
                self.log_test("OpenSearch Cluster", "FAIL", "Could not parse cluster health response")
        else:
            self.log_test("OpenSearch Cluster", "FAIL", "Could not check cluster health", error)

        # Test log indices exist
        success, output, error = self.run_command(["curl", "-s", "-m", "20", f"{OPENSEARCH_URL}/_cat/indices?h=index"])
        log_indices = [line for line in output.splitlines() if 'logs-homelab' in line] if success else []
        if log_indices:
            indices_count = len(log_indices)
            self.log_test("OpenSearch Indices", "PASS", f"Found {indices_count} log indices")

            # Test recent log ingestion
            today_index = f"logs-homelab-{datetime.now().strftime('%Y.%m.%d')}"
            success, output, error = self.run_command(["curl", "-s", "-m", "20", f"{OPENSEARCH_URL}/{today_index}/_count"])
            if success:
                try:
                    count_data = json.loads(output)
                    log_count = count_data.get('count', 0)
                    if log_count > 0:
                        self.log_test("Log Ingestion", "PASS", f"Today's logs: {log_count} entries")
                    else:
                        self.log_test("Log Ingestion", "WARN", "No logs found for today")
                except json.JSONDecodeError:
                    self.log_test("Log Ingestion", "WARN", "Could not check log count")
        else:
            self.log_test("OpenSearch Indices", "WARN", "No log indices found (logging not configured)")

    def test_web_service(self, name, config, timeout=10):
        """Test individual web service with proper SSL certificate validation"""
        url = config['url']
        expected_content = config.get('expected_content', '')
        auth_gate = config.get('auth_gate')
        auth = self.ops_auth if auth_gate else None

        # Plain-HTTP endpoints (host-published ports) have no certificate to check
        if not url.startswith('https://'):
            try:
                response = requests.get(url, timeout=timeout, allow_redirects=True)
            except requests.exceptions.RequestException as e:
                self.log_test(f"Web Service: {name}", "FAIL", f"Connection error: {str(e)}")
                return
        else:
            response = None

        # First test with SSL verification enabled
        try:
            if response is None:
                response = requests.get(url, timeout=timeout, verify=True, allow_redirects=True, auth=auth)
                self.log_test(f"SSL Certificate: {name}", "PASS", "Valid SSL certificate")
        except requests.exceptions.SSLError as ssl_error:
            self.log_test(f"SSL Certificate: {name}", "FAIL", f"Invalid SSL certificate: {str(ssl_error)}")

            # Try without SSL verification to test basic connectivity. The certificate just
            # failed, so the credentials stay home: an unverified peer never gets them.
            try:
                # nosemgrep: disabled-cert-validation -- connectivity probe after the verified request already FAILed; sends no credentials
                response = requests.get(url, timeout=timeout, verify=False, allow_redirects=True)
                auth = None  # judge an auth-gated service by its basic-auth challenge, below
                self.log_test(f"Basic Connectivity: {name}", "WARN", "Service accessible but SSL certificate invalid")
            except Exception as e:
                self.log_test(f"Basic Connectivity: {name}", "FAIL", f"Service not accessible: {str(e)}")
                return
        except requests.exceptions.ConnectionError as e:
            self.log_test(f"Web Service: {name}", "FAIL", f"Connection error: {str(e)}")
            return
        except requests.exceptions.Timeout:
            self.log_test(f"Web Service: {name}", "FAIL", f"Request timeout ({timeout}s)")
            return
        except Exception as e:
            self.log_test(f"Web Service: {name}", "FAIL", f"Unexpected error: {str(e)}")
            return

        # Test HTTP response
        if auth_gate and auth is None:
            # No credentials available: verify the deliberate nginx basic-auth
            # gate is what answered (not an upstream/app 401).
            challenge = response.headers.get('WWW-Authenticate', '')
            server = response.headers.get('Server', '').lower()
            if (response.status_code == 401 and challenge.startswith('Basic')
                    and f'realm="{auth_gate}"' in challenge and server == 'nginx'):
                self.log_test(f"Web Service: {name}", "PASS",
                              f"Auth-gated: 401 Basic realm=\"{auth_gate}\" from nginx "
                              f"(set OPS_BASIC_AUTH_USER/OPS_BASIC_AUTH_PASSWORD to test upstream)")
            else:
                self.log_test(f"Web Service: {name}", "FAIL",
                              f"Expected nginx basic-auth challenge, got HTTP {response.status_code} "
                              f"(WWW-Authenticate: {challenge or 'none'}, Server: {server or 'none'})")
            return
        elif response.status_code not in [200, 302]:
            self.log_test(f"Web Service: {name}", "FAIL", f"HTTP error: {response.status_code}")
            return
        else:
            self.log_test(f"Web Service: {name}", "PASS", f"HTTP response: {response.status_code}")

        # Check content if response is successful
        if response.status_code == 200 and expected_content:
            if expected_content.lower() in response.text.lower():
                self.log_test(f"Content Check: {name}", "PASS", f"Found expected content: '{expected_content}'")
            else:
                self.log_test(f"Content Check: {name}", "WARN", f"Expected content '{expected_content}' not found")

        # Check response time
        if response.elapsed.total_seconds() > 5:
            self.log_test(f"Performance: {name}", "WARN", f"Slow response: {response.elapsed.total_seconds():.2f}s")
        else:
            self.log_test(f"Performance: {name}", "PASS", f"Response time: {response.elapsed.total_seconds():.2f}s")

    def test_web_services(self):
        """Test all web services"""
        print("\n🌐 Testing Web Services (Public)")
        print("=" * 50)

        for name, config in self.public_services.items():
            self.test_web_service(name, config)

        print("\n🏠 Testing Web Services (LAN-only)")
        print("=" * 50)

        for name, config in self.lan_services.items():
            self.test_web_service(name, config, timeout=5)  # Shorter timeout for LAN services

    def test_minecraft_connectivity(self):
        """Test Minecraft server TCP connectivity"""
        print("\n🎮 Testing Minecraft Server")
        print("=" * 50)

        # k3s since 2026-12-07 (homelab-k8s apps/minecraft): the pod takes 25565
        # as a hostPort (an iptables DNAT, no host socket), so connect to the
        # host's LAN address the way players' traffic arrives.
        import socket
        host, minecraft_port = "192.168.1.179", 25565
        try:
            sock = socket.create_connection((host, minecraft_port), timeout=5)
            sock.close()
            self.log_test("Minecraft Port 25565", "PASS", f"TCP connection to {host}:{minecraft_port} successful")
        except socket.timeout:
            self.log_test("Minecraft Port 25565", "FAIL", f"TCP connection to {host}:{minecraft_port} timed out")
        except OSError as e:
            self.log_test("Minecraft Port 25565", "FAIL", f"TCP connection to {host}:{minecraft_port} failed: {e}")

    def test_backup_integrity(self):
        """Test backup directory and recent backups"""
        print("\n💾 Testing Backup Integrity")
        print("=" * 50)

        # scripts/backup.sh (cron, daily 02:00) writes to the NAS at
        # /mnt/nas/83rr-backup and, only on full success, posts a
        # "backup-heartbeat" doc to OpenSearch. That heartbeat is the canonical
        # "backup OK" signal (OpenSearch monitor alerts after 26h without one).
        backup_root = Path("/mnt/nas/83rr-backup")
        success, _, _ = self.run_command(["mountpoint", "-q", "/mnt/nas"])
        if success and backup_root.is_dir():
            self.log_test("Backup NAS Mount", "PASS", f"NAS mounted, {backup_root} present")
        elif success:
            self.log_test("Backup NAS Mount", "WARN", f"NAS mounted but {backup_root} missing")
        else:
            self.log_test("Backup NAS Mount", "WARN", "NAS not mounted at /mnt/nas (backup.sh will try to mount it)")

        query = ["curl", "-s", "-m", "20",
                 f"{OPENSEARCH_URL}/logs-homelab-*/_search?size=1&sort=@timestamp:desc"
                 "&q=container_name:backup-heartbeat&_source=@timestamp"]
        success, output, error = self.run_command(query)
        if not success:
            self.log_test("Backup Heartbeat", "WARN", "Could not query OpenSearch for backup heartbeat", error)
        else:
            try:
                hits = json.loads(output).get('hits', {}).get('hits', [])
            except json.JSONDecodeError:
                hits = None
            if hits is None:
                self.log_test("Backup Heartbeat", "WARN", "Could not parse backup heartbeat query response")
            elif not hits:
                self.log_test("Backup Heartbeat", "FAIL", "No backup heartbeat found in OpenSearch")
            else:
                ts = hits[0]['_source']['@timestamp']
                last = datetime.fromisoformat(ts.replace('Z', '+00:00'))
                age_h = (datetime.now(timezone.utc) - last).total_seconds() / 3600
                if age_h <= 26:
                    self.log_test("Backup Heartbeat", "PASS", f"Last successful backup {age_h:.1f}h ago ({ts})")
                else:
                    self.log_test("Backup Heartbeat", "FAIL",
                                  f"Last successful backup {age_h:.1f}h ago ({ts}) - over 26h, see logs/backup.log")

    def test_git_status(self):
        """Test git repository status"""
        print("\n📝 Testing Git Repository Status")
        print("=" * 50)

        try:
            # Check for uncommitted changes
            result = subprocess.run(['git', 'status', '--porcelain'], capture_output=True, text=True)
            if result.returncode == 0:
                if result.stdout.strip():
                    self.log_test("Git Status", "WARN", "Uncommitted changes detected")
                else:
                    self.log_test("Git Status", "PASS", "Working directory clean")
            else:
                self.log_test("Git Status", "WARN", "Could not check git status")

            # Check if we're ahead of remote
            result = subprocess.run(['git', 'status', '-b', '--porcelain'], capture_output=True, text=True)
            if result.returncode == 0 and result.stdout:
                first_line = result.stdout.split('\n')[0]
                if 'ahead' in first_line:
                    self.log_test("Git Sync", "WARN", "Local commits not pushed to remote")
                else:
                    self.log_test("Git Sync", "PASS", "Repository synced with remote")
        except Exception as e:
            self.log_test("Git Status", "WARN", f"Git check failed: {str(e)}")

    def run_all_tests(self):
        """Run complete infrastructure health test suite"""
        print("🏥 Infrastructure Health Test Suite")
        print("=" * 70)
        print(f"Started: {datetime.now(timezone.utc).strftime('%Y-%m-%d %H:%M:%S UTC')}")
        print("=" * 70)

        # Run all test categories
        self.test_dns_resolution()
        self.test_container_health()
        self.test_k3s_workloads()
        self.test_opensearch_functionality()
        self.test_web_services()
        self.test_minecraft_connectivity()
        self.test_backup_integrity()
        self.test_git_status()

        # Summary
        print("\n📊 Test Results Summary")
        print("=" * 70)

        total_tests = len(self.results)
        passed_tests = len([r for r in self.results if r['status'] == 'PASS'])
        failed_tests = len([r for r in self.results if r['status'] == 'FAIL'])
        warned_tests = len([r for r in self.results if r['status'] == 'WARN'])

        print(f"Total Tests: {total_tests}")
        print(f"✅ Passed: {passed_tests}")
        print(f"⚠️  Warnings: {warned_tests}")
        print(f"❌ Failed: {failed_tests}")

        if failed_tests > 0:
            print(f"\n❌ CRITICAL FAILURES ({failed_tests}):")
            for failure in self.failures:
                print(f"   • {failure['test']}: {failure['message']}")

        # Overall status
        if failed_tests == 0:
            if warned_tests == 0:
                print(f"\n🎉 ALL SYSTEMS OPERATIONAL")
                return True
            else:
                print(f"\n✅ SYSTEMS OPERATIONAL (with {warned_tests} warnings)")
                return True
        else:
            print(f"\n🚨 SYSTEM ISSUES DETECTED - {failed_tests} critical failures")
            return False

def main():
    """Main test execution"""
    if len(sys.argv) > 1 and sys.argv[1] in ['-h', '--help']:
        print(__doc__)
        print("\nUsage:")
        print("  python scripts/test_infrastructure.py           # Run all tests")
        print("  python scripts/test_infrastructure.py --help    # Show this help")
        return

    # Ensure we're in the project root
    if not Path('.env').exists():
        print("❌ Error: Run this script from the project root directory")
        sys.exit(1)

    # Run tests
    tester = InfrastructureHealthTest()
    success = tester.run_all_tests()

    # Exit with appropriate code
    sys.exit(0 if success else 1)

if __name__ == "__main__":
    main()