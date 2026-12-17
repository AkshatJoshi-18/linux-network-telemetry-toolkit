#!/usr/bin/env bash
# Simulate live network degradation and node outages against the Docker Compose fleet
# using `tc netem` (latency / packet loss) or container stop/start.

set -euo pipefail

NODE1_CONTAINER="${NODE1_CONTAINER:-telemetry-node-1}"
NODE2_CONTAINER="${NODE2_CONTAINER:-telemetry-node-2}"
IFACE="${IFACE:-eth0}"

usage() {
    cat <<'EOF'
Usage: simulate-outage.sh <command> [args]

Commands:
  latency [delay_ms] [jitter_ms]   Inject egress latency on node-1 (default: 260ms 40ms)
  loss [percent]                   Inject egress packet loss on node-1 (default: 25%)
  degrade                          Inject combined latency (180ms) + packet loss (15%) on node-1
  down                             Stop node-2 container to trigger TelemetryAgentDown & PingTargetUnreachable
  recover                          Clear all tc netem rules and ensure all containers are running
  status                           Display active tc qdisc rules and container states

Examples:
  ./scripts/simulate-outage.sh latency 260ms 40ms
  ./scripts/simulate-outage.sh loss 25%
  ./scripts/simulate-outage.sh down
  ./scripts/simulate-outage.sh recover
EOF
}

require_running_container() {
    local name="$1"
    if ! docker inspect -f '{{.State.Running}}' "$name" 2>/dev/null | grep -q "true"; then
        echo "Error: Container '${name}' is not running. Start the stack with: docker compose up -d" >&2
        exit 1
    fi
}

cmd_latency() {
    local delay="${1:-260ms}"
    local jitter="${2:-40ms}"
    require_running_container "$NODE1_CONTAINER"
    echo "[*] Injecting tc netem delay (${delay} +/- ${jitter}) on ${NODE1_CONTAINER}:${IFACE}..."
    docker exec -u 0 "$NODE1_CONTAINER" tc qdisc replace dev "$IFACE" root netem delay "$delay" "$jitter"
    echo "[+] Latency fault active. Check Prometheus Alerts (http://localhost:9090/alerts) in ~15-30s."
}

cmd_loss() {
    local loss="${1:-25%}"
    require_running_container "$NODE1_CONTAINER"
    echo "[*] Injecting tc netem packet loss (${loss}) on ${NODE1_CONTAINER}:${IFACE}..."
    docker exec -u 0 "$NODE1_CONTAINER" tc qdisc replace dev "$IFACE" root netem loss "$loss"
    echo "[+] Packet loss fault active. Check Prometheus Alerts (http://localhost:9090/alerts) in ~15-30s."
}

cmd_degrade() {
    require_running_container "$NODE1_CONTAINER"
    echo "[*] Injecting combined latency (180ms 30ms) + packet loss (15%) on ${NODE1_CONTAINER}:${IFACE}..."
    docker exec -u 0 "$NODE1_CONTAINER" tc qdisc replace dev "$IFACE" root netem delay 180ms 30ms loss 15%
    echo "[+] Link degradation active."
}

cmd_down() {
    echo "[*] Stopping ${NODE2_CONTAINER} to simulate host/agent outage..."
    docker stop "$NODE2_CONTAINER" >/dev/null
    echo "[+] ${NODE2_CONTAINER} stopped. TelemetryAgentDown and PingTargetUnreachable will fire in ~15-20s."
}

cmd_recover() {
    echo "[*] Ensuring ${NODE2_CONTAINER} is running..."
    docker start "$NODE2_CONTAINER" >/dev/null 2>&1 || true

    for c in "$NODE1_CONTAINER" "$NODE2_CONTAINER"; do
        if docker inspect -f '{{.State.Running}}' "$c" 2>/dev/null | grep -q "true"; then
            docker exec -u 0 "$c" tc qdisc del dev "$IFACE" root >/dev/null 2>&1 || true
            echo "[+] Cleared tc netem rules on ${c}:${IFACE}"
        fi
    done
    echo "[+] Recovery complete."
}

cmd_status() {
    echo "=== Container Status ==="
    docker ps -a --filter "name=telemetry-" --filter "name=iperf3-server" \
        --format "table {{.Names}}\t{{.Status}}\t{{.Ports}}"

    echo ""
    echo "=== Active tc qdisc Rules ==="
    for c in "$NODE1_CONTAINER" "$NODE2_CONTAINER"; do
        if docker inspect -f '{{.State.Running}}' "$c" 2>/dev/null | grep -q "true"; then
            echo "--- ${c} (${IFACE}) ---"
            docker exec -u 0 "$c" tc qdisc show dev "$IFACE" || true
        else
            echo "--- ${c} (not running) ---"
        fi
    done
}

main() {
    if [[ $# -lt 1 ]]; then
        usage
        exit 1
    fi

    local subcmd="$1"
    shift
    case "$subcmd" in
        latency) cmd_latency "$@" ;;
        loss)    cmd_loss "$@" ;;
        degrade) cmd_degrade ;;
        down)    cmd_down ;;
        recover|reset) cmd_recover ;;
        status)  cmd_status ;;
        -h|--help) usage ;;
        *)
            echo "Unknown command: ${subcmd}" >&2
            usage >&2
            exit 1
            ;;
    esac
}

main "$@"
