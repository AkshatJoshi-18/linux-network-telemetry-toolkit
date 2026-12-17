# Linux Network Telemetry & Automated Troubleshooting Toolkit

A production-structured DevOps observability and automated network diagnostics toolkit for Linux hosts. Combines a lightweight **Python + Bash telemetry agent**, a **Prometheus & Grafana observability stack** with alerting rules, an **automated CLI outage diagnostic tool (`netdiag.sh`)**, and a **`tc netem` chaos/outage simulator** inside a reproducible Docker Compose fleet.

---

## Architecture

```mermaid
flowchart LR
    subgraph Fleet["Simulated Linux Fleet (Docker Compose)"]
        N1["node-1 Telemetry Agent<br/>Python FastAPI + collect_net_stats.sh<br/>:8001 -> :8000"]
        N2["node-2 Telemetry Agent<br/>Python FastAPI + collect_net_stats.sh<br/>:8002 -> :8000"]
        IP["iperf3-server<br/>Bandwidth Target :5201"]
        N1 -- "ICMP / TCP Probes" --> N2
        N1 -- "ICMP Probes" --> IP
        N2 -- "ICMP Probes" --> IP
    end

    subgraph Observability["Observability & Alerting"]
        PROM["Prometheus :9090<br/>Scrape interval: 5s<br/>Alert Rules Evaluation"]
        GRAF["Grafana :3000<br/>Auto-provisioned Datasource<br/>& Network Telemetry Dashboard"]
        PROM -- "Scrapes /metrics" --> N1
        PROM -- "Scrapes /metrics" --> N2
        GRAF -- "PromQL Queries" --> PROM
    end

    ENG["SRE / DevOps Engineer"] -- "cli/netdiag.sh<br/>DNS / TCP / Ping / iperf3 / iproute2" --> N1
    ENG -- "scripts/simulate-outage.sh<br/>tc netem latency/loss or stop" --> N1
    ENG -- "REST JSON<br/>/api/v1/health & /api/v1/network/summary" --> N1
```

---

## Repository Structure

```text
linux-network-telemetry-toolkit/
├── agent/
│   ├── app.py                   # FastAPI telemetry service + Prometheus exporter
│   ├── collect_net_stats.sh     # Bash collector reading /proc/net/dev & ss / /proc/net/tcp
│   ├── Dockerfile               # Lean multi-stage Python 3.12 + iproute2 image
│   └── requirements.txt
├── cli/
│   └── netdiag.sh               # Automated CLI troubleshooting tool (PASS/WARN/FAIL + JSON)
├── monitoring/
│   ├── prometheus/
│   │   ├── prometheus.yml       # Multi-node scrape config (node-1, node-2)
│   │   └── alert_rules.yml      # Network & agent alerting rules
│   └── grafana/
│       └── provisioning/
│           ├── datasources/
│           │   └── prometheus.yml
│           └── dashboards/
│               ├── dashboards.yml
│               └── network-telemetry.json
├── scripts/
│   ├── simulate-outage.sh       # tc netem fault injection & container outage script
│   └── test-toolkit.sh          # Static & live validation script
├── docker-compose.yml
├── .gitignore
└── README.md
```

---

## Features

### 1. Lightweight Python & Bash Telemetry Agent (`agent/`)
- **Hybrid Collection**: `agent/collect_net_stats.sh` reads `/proc/net/dev` and `ss -tan` (with `/proc/net/tcp` fallback) for low-overhead kernel stats, while `agent/app.py` enriches them with throughput delta calculations, concurrent ICMP `ping` probes, and `psutil` host CPU/memory/uptime metrics.
- **Metrics Exposed**:
  - Interface throughput (`rx_bytes_per_sec`, `tx_bytes_per_sec`, `rx_packets_per_sec`, `tx_packets_per_sec`)
  - Interface drops & errors (`rx_dropped`, `tx_dropped`, `rx_errors`, `tx_errors`)
  - TCP socket states (`ESTABLISHED`, `TIME_WAIT`, `CLOSE_WAIT`, `LISTEN`, `SYN_SENT`, `SYN_RECV`)
  - Per-target ICMP RTT (`min`, `avg`, `max`) and packet loss percentage
- **REST & Exporter Endpoints**:
  - `GET /metrics` — Prometheus exposition format
  - `GET /api/v1/health` — Agent liveness and last collection timestamp
  - `GET /api/v1/network/summary` — Structured JSON snapshot of all host & network telemetry

### 2. Observability Stack (`monitoring/` & `docker-compose.yml`)
- **Multi-node scraping**: `node-1` (`localhost:8001`) and `node-2` (`localhost:8002`) cross-probe each other and `iperf3-server`.
- **Pre-built Grafana Dashboard**: Auto-provisioned at startup (`Linux Network Telemetry Overview`) with node filtering, throughput graphs, drop/error rates, socket states, ICMP latency/loss panels, and host CPU/memory graphs.

### 3. Automated Network Diagnostics CLI (`cli/netdiag.sh`)
- Automates outage triage in seconds across 5 checks:
  1. **DNS Resolution** (`dig` / `getent hosts` with latency timing)
  2. **TCP Port Handshake** (`nc` / `/dev/tcp` handshake latency)
  3. **ICMP Latency & Packet Loss** (`ping`)
  4. **Bandwidth Test** (`iperf3`)
  5. **Local Interface & Routing Snapshot** (`ip -s link`, `ip route`)
- Outputs a color-coded `PASS`/`WARN`/`FAIL` terminal summary and optional JSON report (`--json`).

---

## Quickstart

### 1. Start the Observability Fleet

```bash
docker compose up -d --build
```

### 2. Access Endpoints & Dashboards

| Service | URL | Credentials |
| :--- | :--- | :--- |
| **Grafana** | http://localhost:3000 | `admin` / `admin` |
| **Prometheus** | http://localhost:9090 | — |
| **Prometheus Alerts** | http://localhost:9090/alerts | — |
| **Agent `node-1` Summary API** | http://localhost:8001/api/v1/network/summary | — |
| **Agent `node-1` Metrics** | http://localhost:8001/metrics | — |
| **Agent `node-2` Health** | http://localhost:8002/api/v1/health | — |

---

## CLI Diagnostic Usage (`cli/netdiag.sh`)

Run diagnostics against the local fleet and export a JSON report:

```bash
./cli/netdiag.sh --target 127.0.0.1 --port 8001 --iperf-server 127.0.0.1 --json
```

### Sample Output

```text
=== Linux Network Diagnostics CLI ===
  Target: 127.0.0.1:8001 | iperf3: 127.0.0.1:5201 | Time: 2026-12-17T00:30:00Z

  [PASS] DNS Resolution           Target 127.0.0.1 is an IP literal (no lookup required)
  [PASS] TCP Handshake            Port 127.0.0.1:8001 reachable (4 ms via nc)
  [PASS] ICMP Latency & Loss      Loss=0% | RTT min/avg/max=0.031/0.042/0.058 ms
  [PASS] Bandwidth (iperf3)       Throughput to 127.0.0.1:5201: 18420.00 Mbps
  [PASS] Interface & Routing      Local interfaces & routing table healthy
         Default route: default via 192.168.1.1 dev eth0
         Route to target: local 127.0.0.1 dev lo src 127.0.0.1 uid 1000
         eth0(UP rx_drop=0 tx_drop=0 rx_err=0 tx_err=0)

--- Summary ---
  PASS: 5 | WARN: 0 | FAIL: 0
  JSON report saved: ./netdiag-report-20261217-003000.json
```

---

## Alert Rules Reference (`monitoring/prometheus/alert_rules.yml`)

| Alert Name | Condition | For | Severity |
| :--- | :--- | :--- | :--- |
| `TelemetryAgentDown` | `up{job="linux-telemetry-agents"} == 0` | `15s` | `critical` |
| `HighInterfacePacketDrops` | `rate(rx_dropped) + rate(tx_dropped) > 1` | `15s` | `warning` |
| `HighInterfaceErrors` | `rate(rx_errors) + rate(tx_errors) > 1` | `30s` | `warning` |
| `HighICMPPacketLoss` | `net_ping_packet_loss_percent > 5` | `15s` | `critical` |
| `PingTargetUnreachable` | `net_ping_target_up == 0` | `15s` | `critical` |
| `HighNetworkLatency` | `net_ping_latency_ms > 100` | `15s` | `warning` |
| `CriticalNetworkLatency` | `net_ping_latency_ms > 250` | `15s` | `critical` |
| `ExcessiveTimeWaitSockets` | `net_socket_states{state="TIME_WAIT"} > 500` | `30s` | `warning` |
| `HighCloseWaitSockets` | `net_socket_states{state="CLOSE_WAIT"} > 100` | `30s` | `warning` |

---

## Outage Simulation Walkthrough

Use `scripts/simulate-outage.sh` to demonstrate live alerting and CLI triage:

1. **Inject 260ms Latency (`tc netem`)**:
   ```bash
   ./scripts/simulate-outage.sh latency 260ms 40ms
   ```
   Wait ~15–25 seconds and open `http://localhost:9090/alerts` — **`HighNetworkLatency`** and **`CriticalNetworkLatency`** will transition from `Pending` to `Firing`, and Grafana's **ICMP Latency (RTT ms)** panel will spike above 250ms.

2. **Inject 25% Packet Loss**:
   ```bash
   ./scripts/simulate-outage.sh loss 25%
   ```
   Triggers **`HighICMPPacketLoss`** and shows degraded packet loss in Grafana.

3. **Simulate Node Failure**:
   ```bash
   ./scripts/simulate-outage.sh down
   ```
   Stops `telemetry-node-2`, firing **`TelemetryAgentDown`** and **`PingTargetUnreachable`**.

4. **Recover Everything**:
   ```bash
   ./scripts/simulate-outage.sh recover
   ```

---

## Validation

Run the built-in validation suite to check Python, Bash, JSON, YAML, and live endpoints:

```bash
./scripts/test-toolkit.sh
```
