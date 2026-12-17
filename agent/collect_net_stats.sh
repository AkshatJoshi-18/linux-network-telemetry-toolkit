#!/usr/bin/env bash
# Lightweight host-level Linux network telemetry collector.
# Reads /proc/net/dev for per-interface counters and parses TCP socket states
# via `ss` (with /proc/net/tcp fallback), emitting structured JSON to stdout.

set -euo pipefail

INCLUDE_LOOPBACK="${INCLUDE_LOOPBACK:-0}"

collect_interfaces_json() {
    awk -v include_lo="${INCLUDE_LOOPBACK}" '
    BEGIN {
        first = 1
        printf "["
    }
    NR > 2 {
        sub(/:/, " ")
        iface = $1
        if (iface == "" || (include_lo != "1" && iface == "lo")) {
            next
        }
        rx_bytes   = $2 + 0
        rx_packets = $3 + 0
        rx_errors  = $4 + 0
        rx_dropped = $5 + 0
        tx_bytes   = $10 + 0
        tx_packets = $11 + 0
        tx_errors  = $12 + 0
        tx_dropped = $13 + 0

        if (!first) {
            printf ","
        }
        first = 0
        printf "{\"interface\":\"%s\",\"rx_bytes\":%d,\"rx_packets\":%d,\"rx_errors\":%d,\"rx_dropped\":%d,\"tx_bytes\":%d,\"tx_packets\":%d,\"tx_errors\":%d,\"tx_dropped\":%d}",
            iface, rx_bytes, rx_packets, rx_errors, rx_dropped, tx_bytes, tx_packets, tx_errors, tx_dropped
    }
    END {
        printf "]"
    }' /proc/net/dev
}

collect_sockets_json() {
    if command -v ss >/dev/null 2>&1; then
        ss -tan 2>/dev/null | awk '
        BEGIN {
            est = 0; tw = 0; cw = 0; lst = 0; syn_s = 0; syn_r = 0; other = 0; total = 0
        }
        NR > 1 {
            state = $1
            total++
            if (state == "ESTAB") est++
            else if (state == "TIME-WAIT") tw++
            else if (state == "CLOSE-WAIT") cw++
            else if (state == "LISTEN") lst++
            else if (state == "SYN-SENT") syn_s++
            else if (state == "SYN-RECV") syn_r++
            else other++
        }
        END {
            printf "{\"ESTABLISHED\":%d,\"TIME_WAIT\":%d,\"CLOSE_WAIT\":%d,\"LISTEN\":%d,\"SYN_SENT\":%d,\"SYN_RECV\":%d,\"OTHER\":%d,\"TOTAL\":%d,\"source\":\"ss\"}",
                est, tw, cw, lst, syn_s, syn_r, other, total
        }'
    else
        local tcp_files=("/proc/net/tcp")
        if [[ -r /proc/net/tcp6 ]]; then
            tcp_files+=("/proc/net/tcp6")
        fi
        awk '
        BEGIN {
            est = 0; tw = 0; cw = 0; lst = 0; syn_s = 0; syn_r = 0; other = 0; total = 0
        }
        FNR > 1 {
            st = $4
            total++
            if (st == "01") est++
            else if (st == "06") tw++
            else if (st == "08") cw++
            else if (st == "0A") lst++
            else if (st == "02") syn_s++
            else if (st == "03") syn_r++
            else other++
        }
        END {
            printf "{\"ESTABLISHED\":%d,\"TIME_WAIT\":%d,\"CLOSE_WAIT\":%d,\"LISTEN\":%d,\"SYN_SENT\":%d,\"SYN_RECV\":%d,\"OTHER\":%d,\"TOTAL\":%d,\"source\":\"proc_net_tcp\"}",
                est, tw, cw, lst, syn_s, syn_r, other, total
        }' "${tcp_files[@]}"
    fi
}

main() {
    local ts interfaces sockets
    ts="$(date -u +"%Y-%m-%dT%H:%M:%SZ")"
    interfaces="$(collect_interfaces_json)"
    sockets="$(collect_sockets_json)"

    printf '{"timestamp":"%s","interfaces":%s,"sockets":%s}\n' \
        "${ts}" "${interfaces}" "${sockets}"
}

main "$@"
