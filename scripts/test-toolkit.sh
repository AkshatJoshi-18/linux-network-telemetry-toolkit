#!/usr/bin/env bash
# End-to-end validation suite for linux-network-telemetry-toolkit:
# 1. Static syntax & schema checks (Python, Bash, JSON, YAML)
# 2. Live integration checks if Docker Compose services are running

set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

echo "=== 1. Static Syntax & Config Validation ==="

echo "[*] Checking Python syntax (agent/app.py)..."
python3 -m py_compile agent/app.py

echo "[*] Checking Bash syntax..."
bash -n agent/collect_net_stats.sh
bash -n cli/netdiag.sh
bash -n scripts/simulate-outage.sh
bash -n scripts/test-toolkit.sh

echo "[*] Checking Bash collector dry-run..."
bash agent/collect_net_stats.sh | python3 -c "import json, sys; data = json.load(sys.stdin); assert 'interfaces' in data and 'sockets' in data"

echo "[*] Validating Grafana dashboard JSON..."
jq empty monitoring/grafana/provisioning/dashboards/network-telemetry.json

echo "[*] Validating YAML files..."
YAML_PYTHON="python3"
if ! python3 -c "import yaml" >/dev/null 2>&1 && [[ -x /usr/bin/python3 ]] && /usr/bin/python3 -c "import yaml" >/dev/null 2>&1; then
    YAML_PYTHON="/usr/bin/python3"
fi
"$YAML_PYTHON" - <<'PY'
from pathlib import Path
import sys

yaml_files = [
    Path("docker-compose.yml"),
    Path("monitoring/prometheus/prometheus.yml"),
    Path("monitoring/prometheus/alert_rules.yml"),
    Path("monitoring/grafana/provisioning/datasources/prometheus.yml"),
    Path("monitoring/grafana/provisioning/dashboards/dashboards.yml"),
]

try:
    import yaml  # type: ignore
except ImportError:
    print("PyYAML not installed; skipping Python YAML parse (will use docker compose config if available).")
    sys.exit(0)

for path in yaml_files:
    with path.open("r", encoding="utf-8") as fh:
        yaml.safe_load(fh)
    print(f"  OK: {path}")
PY

if command -v docker >/dev/null 2>&1 && docker compose version >/dev/null 2>&1; then
    echo "[*] Validating docker-compose.yml via 'docker compose config'..."
    docker compose config -q
fi

echo ""
echo "=== 2. Live Stack Integration Checks (optional) ==="
if curl -fsS http://127.0.0.1:8001/api/v1/health >/dev/null 2>&1; then
    echo "[+] node-1 /api/v1/health:"
    curl -fsS http://127.0.0.1:8001/api/v1/health | jq .

    echo "[+] node-1 /api/v1/network/summary (keys):"
    curl -fsS http://127.0.0.1:8001/api/v1/network/summary | jq 'keys'

    echo "[+] node-1 /metrics sample:"
    curl -fsS http://127.0.0.1:8001/metrics | grep -E '^(net_socket_states|net_ping_latency_ms|telemetry_agent_up)' | head -n 10

    echo "[+] Prometheus targets status:"
    curl -fsS http://127.0.0.1:9090/api/v1/targets | jq '.data.activeTargets[] | {job: .labels.job, instance: .labels.instance, health: .health}'

    echo "[+] Grafana health:"
    curl -fsS http://127.0.0.1:3000/api/health | jq .

    echo "[+] Running CLI diagnostics against node-1..."
    ./cli/netdiag.sh --target 127.0.0.1 --port 8001 --iperf-server 127.0.0.1 --no-color || true
else
    echo "[i] Telemetry stack is not currently running on localhost:8001. Run 'docker compose up -d --build' to test live endpoints."
fi

echo ""
echo "All checks completed."
