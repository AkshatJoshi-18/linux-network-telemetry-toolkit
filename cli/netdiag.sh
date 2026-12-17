#!/usr/bin/env bash
# Automated Linux Network Diagnostics CLI
# Performs DNS resolution, TCP handshake, ICMP latency/loss, iperf3 bandwidth,
# and local interface/routing snapshot checks with color-coded PASS/WARN/FAIL output
# and optional JSON report export.

set -uo pipefail

TARGET="127.0.0.1"
PORT="8001"
IPERF_SERVER="127.0.0.1"
IPERF_PORT="5201"
IPERF_EXPLICIT=0
JSON_ENABLED=0
JSON_PATH=""
NO_COLOR=0
PING_COUNT=4

PASS_COUNT=0
WARN_COUNT=0
FAIL_COUNT=0

declare -a CHECK_RESULTS_JSON=()

usage() {
    cat <<'EOF'
Usage: netdiag.sh [OPTIONS]

Automated network troubleshooting CLI for latency, reachability, DNS, bandwidth, and routing.

Options:
  --target <host>          Target hostname or IP to diagnose (default: 127.0.0.1)
  --port <port>            TCP port to verify on target (default: 8001)
  --iperf-server <host>    iperf3 server host for bandwidth check (default: 127.0.0.1)
  --iperf-port <port>      iperf3 server port (default: 5201)
  --ping-count <n>         Number of ICMP echo packets (default: 4)
  --json [file]            Export structured JSON report (default: ./netdiag-report-<ts>.json)
  --no-color               Disable ANSI color output
  -h, --help               Show this help message and exit

Examples:
  ./cli/netdiag.sh --target 127.0.0.1 --port 8001 --iperf-server 127.0.0.1
  ./cli/netdiag.sh --target github.com --port 443 --json /tmp/diag.json
EOF
}

parse_args() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --target)
                [[ $# -lt 2 ]] && { echo "Error: --target requires an argument" >&2; exit 2; }
                TARGET="$2"
                shift 2
                ;;
            --port)
                [[ $# -lt 2 ]] && { echo "Error: --port requires an argument" >&2; exit 2; }
                [[ "$2" =~ ^[0-9]+$ ]] || { echo "Error: --port must be numeric" >&2; exit 2; }
                PORT="$2"
                shift 2
                ;;
            --iperf-server)
                [[ $# -lt 2 ]] && { echo "Error: --iperf-server requires an argument" >&2; exit 2; }
                IPERF_SERVER="$2"
                IPERF_EXPLICIT=1
                shift 2
                ;;
            --iperf-port)
                [[ $# -lt 2 ]] && { echo "Error: --iperf-port requires an argument" >&2; exit 2; }
                [[ "$2" =~ ^[0-9]+$ ]] || { echo "Error: --iperf-port must be numeric" >&2; exit 2; }
                IPERF_PORT="$2"
                shift 2
                ;;
            --ping-count)
                [[ $# -lt 2 ]] && { echo "Error: --ping-count requires an argument" >&2; exit 2; }
                [[ "$2" =~ ^[0-9]+$ ]] || { echo "Error: --ping-count must be numeric" >&2; exit 2; }
                PING_COUNT="$2"
                shift 2
                ;;
            --json)
                JSON_ENABLED=1
                if [[ $# -ge 2 && "$2" != -* ]]; then
                    JSON_PATH="$2"
                    shift 2
                else
                    shift 1
                fi
                ;;
            --no-color)
                NO_COLOR=1
                shift 1
                ;;
            -h|--help)
                usage
                exit 0
                ;;
            *)
                echo "Unknown option: $1" >&2
                usage >&2
                exit 2
                ;;
        esac
    done
}

init_colors() {
    if [[ "$NO_COLOR" -eq 1 || ! -t 1 ]]; then
        C_RESET="" C_BOLD="" C_GREEN="" C_YELLOW="" C_RED="" C_CYAN="" C_DIM=""
    else
        C_RESET=$'\033[0m'
        C_BOLD=$'\033[1m'
        C_GREEN=$'\033[0;32m'
        C_YELLOW=$'\033[0;33m'
        C_RED=$'\033[0;31m'
        C_CYAN=$'\033[0;36m'
        C_DIM=$'\033[2m'
    fi
}

now_ms() {
    date +%s%3N 2>/dev/null || echo "$(( $(date +%s) * 1000 ))"
}

json_escape() {
    local s="$1"
    s="${s//\\/\\\\}"
    s="${s//\"/\\\"}"
    s="${s//$'\n'/\\n}"
    s="${s//$'\r'/}"
    s="${s//$'\t'/\\t}"
    printf '%s' "$s"
}

record_check() {
    local name="$1"
    local status="$2"
    local summary="$3"
    local details="${4:-}"
    local badge_color="$C_GREEN"

    case "$status" in
        PASS)
            PASS_COUNT=$((PASS_COUNT + 1))
            badge_color="$C_GREEN"
            ;;
        WARN)
            WARN_COUNT=$((WARN_COUNT + 1))
            badge_color="$C_YELLOW"
            ;;
        FAIL)
            FAIL_COUNT=$((FAIL_COUNT + 1))
            badge_color="$C_RED"
            ;;
    esac

    printf "  [%b%-4s%b] %-24s %s\n" "$badge_color" "$status" "$C_RESET" "$name" "$summary"
    if [[ -n "$details" ]]; then
        while IFS= read -r line; do
            [[ -n "$line" ]] && printf "         %b%s%b\n" "$C_DIM" "$line" "$C_RESET"
        done <<< "$details"
    fi

    CHECK_RESULTS_JSON+=(
        "{\"check\":\"$(json_escape "$name")\",\"status\":\"$(json_escape "$status")\",\"summary\":\"$(json_escape "$summary")\",\"details\":\"$(json_escape "$details")\"}"
    )
}

is_ip_literal() {
    local host="$1"
    [[ "$host" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ || "$host" == *:* ]]
}

check_dns() {
    local start_ms end_ms elapsed_ms resolved="" tool_used=""

    if is_ip_literal "$TARGET"; then
        record_check "DNS Resolution" "PASS" \
            "Target ${TARGET} is an IP literal (no lookup required)"
        return
    fi

    start_ms="$(now_ms)"
    if command -v dig >/dev/null 2>&1; then
        tool_used="dig"
        local dig_out
        dig_out="$(dig +noall +answer +stats +tries=1 +time=2 "$TARGET" 2>/dev/null || true)"
        resolved="$(printf '%s\n' "$dig_out" | awk '$4 == "A" || $4 == "AAAA" {print $5}' | paste -sd, -)"
        if [[ -z "$resolved" ]]; then
            resolved="$(getent hosts "$TARGET" 2>/dev/null | awk '{print $1}' | paste -sd, - || true)"
            tool_used="getent"
        fi
    else
        tool_used="getent"
        resolved="$(getent hosts "$TARGET" 2>/dev/null | awk '{print $1}' | paste -sd, - || true)"
    fi
    end_ms="$(now_ms)"
    elapsed_ms=$((end_ms - start_ms))

    if [[ -z "$resolved" ]]; then
        record_check "DNS Resolution" "FAIL" \
            "Failed to resolve '${TARGET}' via ${tool_used} (${elapsed_ms} ms)"
    elif [[ "$elapsed_ms" -gt 200 ]]; then
        record_check "DNS Resolution" "WARN" \
            "Resolved ${TARGET} -> ${resolved} in ${elapsed_ms} ms (slow >200ms, via ${tool_used})"
    else
        record_check "DNS Resolution" "PASS" \
            "Resolved ${TARGET} -> ${resolved} in ${elapsed_ms} ms (via ${tool_used})"
    fi
}

check_tcp_port() {
    local start_ms end_ms elapsed_ms ok=0 method=""
    start_ms="$(now_ms)"

    if command -v nc >/dev/null 2>&1; then
        method="nc"
        if nc -z -w 3 "$TARGET" "$PORT" >/dev/null 2>&1; then
            ok=1
        fi
    else
        method="/dev/tcp"
        if timeout 3 bash -c "exec 3<>/dev/tcp/${TARGET}/${PORT}; exec 3>&-" >/dev/null 2>&1; then
            ok=1
        fi
    fi

    end_ms="$(now_ms)"
    elapsed_ms=$((end_ms - start_ms))

    if [[ "$ok" -eq 1 ]]; then
        if [[ "$elapsed_ms" -gt 500 ]]; then
            record_check "TCP Handshake" "WARN" \
                "Port ${TARGET}:${PORT} open, slow handshake (${elapsed_ms} ms via ${method})"
        else
            record_check "TCP Handshake" "PASS" \
                "Port ${TARGET}:${PORT} reachable (${elapsed_ms} ms via ${method})"
        fi
    else
        record_check "TCP Handshake" "FAIL" \
            "Connection refused or timed out on ${TARGET}:${PORT} (via ${method})"
    fi
}

check_icmp_ping() {
    if ! command -v ping >/dev/null 2>&1; then
        record_check "ICMP Latency & Loss" "WARN" "'ping' command not found"
        return
    fi

    local ping_out rc loss_pct rtt_line avg_ms min_ms max_ms
    ping_out="$(ping -n -c "$PING_COUNT" -W 2 "$TARGET" 2>&1)"
    rc=$?

    loss_pct="$(printf '%s\n' "$ping_out" | grep -oE '[0-9]+(\.[0-9]+)?% packet loss' | head -n1 | tr -dc '0-9.' || true)"
    rtt_line="$(printf '%s\n' "$ping_out" | grep -E 'min/avg/max' | head -n1 || true)"

    if [[ -z "$loss_pct" ]]; then
        loss_pct=$([[ $rc -eq 0 ]] && echo "0" || echo "100")
    fi

    if [[ -n "$rtt_line" ]]; then
        local stats
        stats="$(printf '%s\n' "$rtt_line" | awk -F'=' '{print $2}' | awk '{print $1}')"
        min_ms="$(printf '%s' "$stats" | cut -d'/' -f1)"
        avg_ms="$(printf '%s' "$stats" | cut -d'/' -f2)"
        max_ms="$(printf '%s' "$stats" | cut -d'/' -f3)"

        local is_high_loss is_high_lat
        is_high_loss="$(awk -v l="$loss_pct" 'BEGIN { print (l > 0) ? 1 : 0 }')"
        is_high_lat="$(awk -v a="$avg_ms" 'BEGIN { print (a > 100) ? 1 : 0 }')"

        if [[ "$loss_pct" == "100" || "$loss_pct" == "100.0" ]]; then
            record_check "ICMP Latency & Loss" "FAIL" \
                "100% packet loss to ${TARGET}"
        elif [[ "$is_high_loss" -eq 1 || "$is_high_lat" -eq 1 ]]; then
            record_check "ICMP Latency & Loss" "WARN" \
                "Loss=${loss_pct}% | RTT min/avg/max=${min_ms}/${avg_ms}/${max_ms} ms"
        else
            record_check "ICMP Latency & Loss" "PASS" \
                "Loss=${loss_pct}% | RTT min/avg/max=${min_ms}/${avg_ms}/${max_ms} ms"
        fi
    else
        record_check "ICMP Latency & Loss" "FAIL" \
            "Target ${TARGET} unreachable via ICMP (loss=${loss_pct}%)"
    fi
}

check_bandwidth_iperf3() {
    local port_open=0
    if command -v nc >/dev/null 2>&1; then
        nc -z -w 2 "$IPERF_SERVER" "$IPERF_PORT" >/dev/null 2>&1 && port_open=1
    else
        timeout 2 bash -c "exec 3<>/dev/tcp/${IPERF_SERVER}/${IPERF_PORT}; exec 3>&-" >/dev/null 2>&1 && port_open=1
    fi

    if [[ "$port_open" -eq 0 ]]; then
        if [[ "$IPERF_EXPLICIT" -eq 1 ]]; then
            record_check "Bandwidth (iperf3)" "FAIL" \
                "iperf3 server ${IPERF_SERVER}:${IPERF_PORT} unreachable"
        else
            record_check "Bandwidth (iperf3)" "WARN" \
                "iperf3 server ${IPERF_SERVER}:${IPERF_PORT} not listening (start compose stack or pass --iperf-server)"
        fi
        return
    fi

    if ! command -v iperf3 >/dev/null 2>&1; then
        record_check "Bandwidth (iperf3)" "WARN" \
            "Port ${IPERF_SERVER}:${IPERF_PORT} open, but local 'iperf3' client is not installed"
        return
    fi

    local iperf_out mbps
    if iperf_out="$(iperf3 -c "$IPERF_SERVER" -p "$IPERF_PORT" -t 3 2>&1)"; then
        mbps="$(printf '%s\n' "$iperf_out" | awk '/receiver$/ { for (i=1; i<=NF; i++) if ($i ~ /bits\/sec/) { val=$(i-1); unit=$i } } END { if (unit ~ /^G/) printf "%.2f", val*1000; else if (unit ~ /^K/) printf "%.2f", val/1000; else if (val != "") printf "%.2f", val }')"
        if [[ -z "$mbps" ]]; then
            record_check "Bandwidth (iperf3)" "PASS" \
                "iperf3 completed against ${IPERF_SERVER}:${IPERF_PORT}"
        elif awk -v m="$mbps" 'BEGIN { exit (m < 10.0 ? 0 : 1) }'; then
            record_check "Bandwidth (iperf3)" "WARN" \
                "Low throughput to ${IPERF_SERVER}:${IPERF_PORT}: ${mbps} Mbps (<10 Mbps)"
        else
            record_check "Bandwidth (iperf3)" "PASS" \
                "Throughput to ${IPERF_SERVER}:${IPERF_PORT}: ${mbps} Mbps"
        fi
    else
        record_check "Bandwidth (iperf3)" "FAIL" \
            "iperf3 test failed against ${IPERF_SERVER}:${IPERF_PORT}"
    fi
}

check_local_interfaces_and_routes() {
    if ! command -v ip >/dev/null 2>&1; then
        record_check "Interface & Routing" "WARN" "'ip' command (iproute2) not found"
        return
    fi

    local iface_summary route_default route_to_target details drop_warn=0
    iface_summary="$(ip -s link show 2>/dev/null | awk '
        /^[0-9]+:/ {
            gsub(/:/, "", $2)
            iface = $2
            state = "UNKNOWN"
            for (i=1; i<=NF; i++) if ($i == "state") state = $(i+1)
            mode = ""
            next
        }
        /RX:/ { mode = "RX"; next }
        /TX:/ { mode = "TX"; next }
        mode == "RX" {
            rx_err = $3; rx_drop = $4; mode = ""
            next
        }
        mode == "TX" {
            tx_err = $3; tx_drop = $4; mode = ""
            if (iface != "lo") {
                printf "%s(%s rx_drop=%s tx_drop=%s rx_err=%s tx_err=%s)\n", iface, state, rx_drop, tx_drop, rx_err, tx_err
            }
        }' | head -n 6)"

    if printf '%s\n' "$iface_summary" | grep -qE 'rx_drop=[1-9]|tx_drop=[1-9]|rx_err=[1-9]|tx_err=[1-9]'; then
        drop_warn=1
    fi

    local route_ip="$TARGET"
    if ! is_ip_literal "$TARGET"; then
        route_ip="$(getent ahostsv4 "$TARGET" 2>/dev/null | awk 'NR==1 {print $1}' || true)"
    fi
    route_default="$(ip route show default 2>/dev/null | head -n1 || echo "none")"
    if [[ -n "$route_ip" ]]; then
        route_to_target="$(ip route get "$route_ip" 2>/dev/null | head -n1 || echo "unavailable")"
    else
        route_to_target="unavailable (DNS unresolved)"
    fi
    details="$(printf "Default route: %s\nRoute to target: %s\n%s" "$route_default" "$route_to_target" "$iface_summary")"

    if [[ "$drop_warn" -eq 1 ]]; then
        record_check "Interface & Routing" "WARN" \
            "Non-zero interface drops/errors detected on local NICs" "$details"
    else
        record_check "Interface & Routing" "PASS" \
            "Local interfaces & routing table healthy" "$details"
    fi
}

write_json_report() {
    local ts out_file overall_status="PASS"
    ts="$(date -u +"%Y-%m-%dT%H:%M:%SZ")"
    if [[ "$FAIL_COUNT" -gt 0 ]]; then
        overall_status="FAIL"
    elif [[ "$WARN_COUNT" -gt 0 ]]; then
        overall_status="WARN"
    fi

    if [[ -z "$JSON_PATH" ]]; then
        out_file="./netdiag-report-$(date -u +"%Y%m%d-%H%M%S").json"
    else
        out_file="$JSON_PATH"
    fi

    local checks_joined
    checks_joined="$(IFS=,; echo "${CHECK_RESULTS_JSON[*]}")"

    mkdir -p "$(dirname "$out_file")"
    cat > "$out_file" <<EOF
{
  "timestamp": "${ts}",
  "target": "$(json_escape "$TARGET")",
  "port": ${PORT},
  "iperf_server": "$(json_escape "$IPERF_SERVER")",
  "iperf_port": ${IPERF_PORT},
  "overall_status": "${overall_status}",
  "summary": {
    "pass": ${PASS_COUNT},
    "warn": ${WARN_COUNT},
    "fail": ${FAIL_COUNT}
  },
  "checks": [${checks_joined}]
}
EOF
    printf "  JSON report saved: %s\n" "$out_file"
}

main() {
    parse_args "$@"
    init_colors

    printf "\n%b=== Linux Network Diagnostics CLI ===%b\n" "$C_BOLD$C_CYAN" "$C_RESET"
    printf "  Target: %s:%s | iperf3: %s:%s | Time: %s\n\n" \
        "$TARGET" "$PORT" "$IPERF_SERVER" "$IPERF_PORT" "$(date -u +"%Y-%m-%dT%H:%M:%SZ")"

    check_dns
    check_tcp_port
    check_icmp_ping
    check_bandwidth_iperf3
    check_local_interfaces_and_routes

    printf "\n%b--- Summary ---%b\n" "$C_BOLD" "$C_RESET"
    printf "  %bPASS: %d%b | %bWARN: %d%b | %bFAIL: %d%b\n" \
        "$C_GREEN" "$PASS_COUNT" "$C_RESET" \
        "$C_YELLOW" "$WARN_COUNT" "$C_RESET" \
        "$C_RED" "$FAIL_COUNT" "$C_RESET"

    if [[ "$JSON_ENABLED" -eq 1 ]]; then
        write_json_report
    fi
    printf "\n"

    if [[ "$FAIL_COUNT" -gt 0 ]]; then
        exit 1
    fi
    exit 0
}

main "$@"
