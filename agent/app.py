"""Linux Network Telemetry Agent.

Collects real-time Linux network interface counters, TCP socket states,
ICMP latency/packet loss, and host system metrics via a Bash collector script,
/proc interfaces, psutil, and ping, exposing Prometheus metrics and JSON APIs.
"""

from __future__ import annotations

import asyncio
from concurrent.futures import ThreadPoolExecutor
from contextlib import asynccontextmanager
from dataclasses import asdict, dataclass, field
from datetime import datetime, timezone
import json
import logging
import os
from pathlib import Path
import re
import socket
import subprocess
import threading
import time
from typing import Any

from fastapi import FastAPI, Response
from prometheus_client import CONTENT_TYPE_LATEST, CollectorRegistry, generate_latest
from prometheus_client.core import CounterMetricFamily, GaugeMetricFamily
from prometheus_client.registry import Collector
import psutil

APP_VERSION = "1.0.0"

logging.basicConfig(
    level=os.getenv("LOG_LEVEL", "INFO").upper(),
    format="%(asctime)s [%(levelname)s] %(name)s - %(message)s",
)
logger = logging.getLogger("telemetry-agent")

PING_LOSS_RE = re.compile(r"(\d+(?:\.\d+)?)%\s+packet loss")
PING_RTT_RE = re.compile(
    r"(?:rtt|round-trip)\s+min/avg/max(?:/mdev)?\s*=\s*"
    r"([\d.]+)/([\d.]+)/([\d.]+)(?:/([\d.]+))?\s*ms"
)


@dataclass(frozen=True)
class AgentConfig:
    """Runtime configuration loaded from environment variables."""

    node_name: str
    scrape_interval: float
    ping_targets: list[str]
    ping_count: int
    ping_timeout: int
    collect_script: Path

    @classmethod
    def from_env(cls) -> AgentConfig:
        raw_targets = os.getenv("PING_TARGETS", "127.0.0.1")
        targets = [t.strip() for t in raw_targets.split(",") if t.strip()]
        default_script = Path(__file__).resolve().parent / "collect_net_stats.sh"
        script_path = Path(os.getenv("COLLECT_SCRIPT_PATH", str(default_script)))
        return cls(
            node_name=os.getenv("AGENT_NODE_NAME", socket.gethostname()),
            scrape_interval=max(1.0, float(os.getenv("SCRAPE_INTERVAL_SECONDS", "5"))),
            ping_targets=targets,
            ping_count=max(1, int(os.getenv("PING_COUNT", "2"))),
            ping_timeout=max(1, int(os.getenv("PING_TIMEOUT_SECONDS", "2"))),
            collect_script=script_path,
        )


@dataclass
class InterfaceStats:
    """Per-interface cumulative counters and computed throughput rates."""

    interface: str
    rx_bytes: int
    rx_packets: int
    rx_errors: int
    rx_dropped: int
    tx_bytes: int
    tx_packets: int
    tx_errors: int
    tx_dropped: int
    rx_bytes_per_sec: float = 0.0
    tx_bytes_per_sec: float = 0.0
    rx_packets_per_sec: float = 0.0
    tx_packets_per_sec: float = 0.0


@dataclass
class PingResult:
    """ICMP latency and packet loss result for a single target."""

    target: str
    reachable: bool
    packet_loss_percent: float
    min_ms: float | None = None
    avg_ms: float | None = None
    max_ms: float | None = None
    mdev_ms: float | None = None
    error: str | None = None


@dataclass
class TelemetrySnapshot:
    """Point-in-time snapshot of all node telemetry."""

    node: str
    timestamp: str
    collected_monotonic: float
    scrape_duration_seconds: float
    system: dict[str, float] = field(default_factory=dict)
    interfaces: list[InterfaceStats] = field(default_factory=list)
    sockets: dict[str, Any] = field(default_factory=dict)
    latency: list[PingResult] = field(default_factory=list)


def _fallback_collect_proc_net() -> dict[str, Any]:
    """Collect interface and TCP socket stats directly from /proc if Bash script is unavailable."""
    interfaces: list[dict[str, Any]] = []
    proc_dev = Path("/proc/net/dev")
    if proc_dev.exists():
        lines = proc_dev.read_text(encoding="utf-8").splitlines()[2:]
        for line in lines:
            if ":" not in line:
                continue
            iface_part, metrics_part = line.split(":", 1)
            iface = iface_part.strip()
            if not iface or iface == "lo":
                continue
            fields = metrics_part.split()
            if len(fields) < 16:
                continue
            interfaces.append(
                {
                    "interface": iface,
                    "rx_bytes": int(fields[0]),
                    "rx_packets": int(fields[1]),
                    "rx_errors": int(fields[2]),
                    "rx_dropped": int(fields[3]),
                    "tx_bytes": int(fields[8]),
                    "tx_packets": int(fields[9]),
                    "tx_errors": int(fields[10]),
                    "tx_dropped": int(fields[11]),
                }
            )

    state_map = {
        "01": "ESTABLISHED",
        "02": "SYN_SENT",
        "03": "SYN_RECV",
        "06": "TIME_WAIT",
        "08": "CLOSE_WAIT",
        "0A": "LISTEN",
    }
    sockets = {
        "ESTABLISHED": 0,
        "TIME_WAIT": 0,
        "CLOSE_WAIT": 0,
        "LISTEN": 0,
        "SYN_SENT": 0,
        "SYN_RECV": 0,
        "OTHER": 0,
        "TOTAL": 0,
        "source": "proc_net_tcp_py",
    }
    for tcp_path in (Path("/proc/net/tcp"), Path("/proc/net/tcp6")):
        if not tcp_path.exists():
            continue
        for line in tcp_path.read_text(encoding="utf-8").splitlines()[1:]:
            cols = line.split()
            if len(cols) < 4:
                continue
            sockets["TOTAL"] += 1
            key = state_map.get(cols[3].upper(), "OTHER")
            sockets[key] += 1

    return {"interfaces": interfaces, "sockets": sockets}


def run_bash_collector(script_path: Path) -> dict[str, Any]:
    """Execute collect_net_stats.sh and parse its JSON output."""
    if not script_path.exists():
        logger.warning("Collector script %s not found; using /proc fallback", script_path)
        return _fallback_collect_proc_net()

    try:
        proc = subprocess.run(
            ["bash", str(script_path)],
            capture_output=True,
            text=True,
            timeout=5,
            check=True,
        )
        return json.loads(proc.stdout)
    except (subprocess.SubprocessError, json.JSONDecodeError) as exc:
        logger.warning("Bash collector failed (%s); using /proc fallback", exc)
        return _fallback_collect_proc_net()


def probe_ping_target(target: str, count: int, timeout_sec: int) -> PingResult:
    """Measure ICMP RTT and packet loss to a single target host."""
    cmd = [
        "ping",
        "-n",
        "-c",
        str(count),
        "-W",
        str(timeout_sec),
        target,
    ]
    try:
        proc = subprocess.run(
            cmd,
            capture_output=True,
            text=True,
            timeout=(count * timeout_sec) + 3,
            check=False,
        )
        output = f"{proc.stdout}\n{proc.stderr}"
        loss_match = PING_LOSS_RE.search(output)
        packet_loss = float(loss_match.group(1)) if loss_match else (0.0 if proc.returncode == 0 else 100.0)

        rtt_match = PING_RTT_RE.search(output)
        if rtt_match:
            min_ms = float(rtt_match.group(1))
            avg_ms = float(rtt_match.group(2))
            max_ms = float(rtt_match.group(3))
            mdev_ms = float(rtt_match.group(4)) if rtt_match.group(4) else 0.0
            return PingResult(
                target=target,
                reachable=packet_loss < 100.0,
                packet_loss_percent=packet_loss,
                min_ms=min_ms,
                avg_ms=avg_ms,
                max_ms=max_ms,
                mdev_ms=mdev_ms,
            )

        return PingResult(
            target=target,
            reachable=False,
            packet_loss_percent=packet_loss,
            error=output.strip().splitlines()[-1] if output.strip() else "Ping unreachable",
        )
    except Exception as exc:  # noqa: BLE001
        return PingResult(
            target=target,
            reachable=False,
            packet_loss_percent=100.0,
            error=str(exc),
        )


class TelemetryService:
    """Periodically collects host and network telemetry and stores the latest snapshot."""

    def __init__(self, config: AgentConfig) -> None:
        self.config = config
        self._lock = threading.RLock()
        self._snapshot: TelemetrySnapshot | None = None
        self._prev_interfaces: dict[str, tuple[float, InterfaceStats]] = {}
        self._start_time = time.monotonic()
        # Prime psutil CPU percent baseline so first reading is accurate.
        psutil.cpu_percent(interval=None)

    def collect_once(self) -> TelemetrySnapshot:
        """Run one synchronous collection cycle and update the cached snapshot."""
        cycle_start = time.monotonic()
        raw_net = run_bash_collector(self.config.collect_script)
        now_mono = time.monotonic()

        interfaces: list[InterfaceStats] = []
        new_prev: dict[str, tuple[float, InterfaceStats]] = {}
        for item in raw_net.get("interfaces", []):
            stats = InterfaceStats(
                interface=item["interface"],
                rx_bytes=int(item["rx_bytes"]),
                rx_packets=int(item["rx_packets"]),
                rx_errors=int(item["rx_errors"]),
                rx_dropped=int(item["rx_dropped"]),
                tx_bytes=int(item["tx_bytes"]),
                tx_packets=int(item["tx_packets"]),
                tx_errors=int(item["tx_errors"]),
                tx_dropped=int(item["tx_dropped"]),
            )
            prev_entry = self._prev_interfaces.get(stats.interface)
            if prev_entry is not None:
                prev_ts, prev_stats = prev_entry
                dt = max(now_mono - prev_ts, 0.001)
                stats.rx_bytes_per_sec = max(0.0, (stats.rx_bytes - prev_stats.rx_bytes) / dt)
                stats.tx_bytes_per_sec = max(0.0, (stats.tx_bytes - prev_stats.tx_bytes) / dt)
                stats.rx_packets_per_sec = max(0.0, (stats.rx_packets - prev_stats.rx_packets) / dt)
                stats.tx_packets_per_sec = max(0.0, (stats.tx_packets - prev_stats.tx_packets) / dt)

            interfaces.append(stats)
            new_prev[stats.interface] = (now_mono, stats)

        latency_results: list[PingResult] = []
        if self.config.ping_targets:
            workers = min(8, len(self.config.ping_targets))
            with ThreadPoolExecutor(max_workers=workers) as pool:
                futures = [
                    pool.submit(
                        probe_ping_target,
                        target,
                        self.config.ping_count,
                        self.config.ping_timeout,
                    )
                    for target in self.config.ping_targets
                ]
                latency_results = [f.result() for f in futures]

        cpu_pct = psutil.cpu_percent(interval=None)
        mem_pct = psutil.virtual_memory().percent
        host_uptime = max(0.0, time.time() - psutil.boot_time())
        scrape_duration = time.monotonic() - cycle_start

        snapshot = TelemetrySnapshot(
            node=self.config.node_name,
            timestamp=datetime.now(timezone.utc).isoformat(),
            collected_monotonic=now_mono,
            scrape_duration_seconds=round(scrape_duration, 4),
            system={
                "cpu_usage_percent": round(cpu_pct, 2),
                "memory_usage_percent": round(mem_pct, 2),
                "host_uptime_seconds": round(host_uptime, 2),
                "agent_uptime_seconds": round(now_mono - self._start_time, 2),
            },
            interfaces=interfaces,
            sockets=raw_net.get("sockets", {}),
            latency=latency_results,
        )

        with self._lock:
            self._prev_interfaces = new_prev
            self._snapshot = snapshot

        return snapshot

    def get_snapshot(self) -> TelemetrySnapshot:
        """Return the latest snapshot, triggering a collection if none exists yet."""
        with self._lock:
            if self._snapshot is not None:
                return self._snapshot
        return self.collect_once()


class TelemetryPrometheusCollector(Collector):
    """Prometheus collector translating the latest TelemetrySnapshot into metric families."""

    def __init__(self, service: TelemetryService) -> None:
        self.service = service

    def collect(self):
        snap = self.service.get_snapshot()
        node = snap.node

        # Interface cumulative counters
        rx_bytes_total = CounterMetricFamily(
            "net_interface_rx_bytes_total",
            "Total received bytes per network interface",
            labels=["node", "interface"],
        )
        tx_bytes_total = CounterMetricFamily(
            "net_interface_tx_bytes_total",
            "Total transmitted bytes per network interface",
            labels=["node", "interface"],
        )
        rx_packets_total = CounterMetricFamily(
            "net_interface_rx_packets_total",
            "Total received packets per network interface",
            labels=["node", "interface"],
        )
        tx_packets_total = CounterMetricFamily(
            "net_interface_tx_packets_total",
            "Total transmitted packets per network interface",
            labels=["node", "interface"],
        )
        rx_dropped_total = CounterMetricFamily(
            "net_interface_rx_dropped_total",
            "Total received packets dropped per network interface",
            labels=["node", "interface"],
        )
        tx_dropped_total = CounterMetricFamily(
            "net_interface_tx_dropped_total",
            "Total transmitted packets dropped per network interface",
            labels=["node", "interface"],
        )
        rx_errors_total = CounterMetricFamily(
            "net_interface_rx_errors_total",
            "Total receive errors per network interface",
            labels=["node", "interface"],
        )
        tx_errors_total = CounterMetricFamily(
            "net_interface_tx_errors_total",
            "Total transmit errors per network interface",
            labels=["node", "interface"],
        )

        # Interface throughput rates
        rx_bps = GaugeMetricFamily(
            "net_interface_rx_bytes_per_sec",
            "Receive throughput in bytes per second",
            labels=["node", "interface"],
        )
        tx_bps = GaugeMetricFamily(
            "net_interface_tx_bytes_per_sec",
            "Transmit throughput in bytes per second",
            labels=["node", "interface"],
        )
        rx_pps = GaugeMetricFamily(
            "net_interface_rx_packets_per_sec",
            "Receive packet rate in packets per second",
            labels=["node", "interface"],
        )
        tx_pps = GaugeMetricFamily(
            "net_interface_tx_packets_per_sec",
            "Transmit packet rate in packets per second",
            labels=["node", "interface"],
        )

        for iface in snap.interfaces:
            labels = [node, iface.interface]
            rx_bytes_total.add_metric(labels, iface.rx_bytes)
            tx_bytes_total.add_metric(labels, iface.tx_bytes)
            rx_packets_total.add_metric(labels, iface.rx_packets)
            tx_packets_total.add_metric(labels, iface.tx_packets)
            rx_dropped_total.add_metric(labels, iface.rx_dropped)
            tx_dropped_total.add_metric(labels, iface.tx_dropped)
            rx_errors_total.add_metric(labels, iface.rx_errors)
            tx_errors_total.add_metric(labels, iface.tx_errors)
            rx_bps.add_metric(labels, round(iface.rx_bytes_per_sec, 2))
            tx_bps.add_metric(labels, round(iface.tx_bytes_per_sec, 2))
            rx_pps.add_metric(labels, round(iface.rx_packets_per_sec, 2))
            tx_pps.add_metric(labels, round(iface.tx_packets_per_sec, 2))

        yield from (
            rx_bytes_total,
            tx_bytes_total,
            rx_packets_total,
            tx_packets_total,
            rx_dropped_total,
            tx_dropped_total,
            rx_errors_total,
            tx_errors_total,
            rx_bps,
            tx_bps,
            rx_pps,
            tx_pps,
        )

        # TCP socket states
        socket_states = GaugeMetricFamily(
            "net_socket_states",
            "Current TCP socket count by state",
            labels=["node", "state"],
        )
        for state in ("ESTABLISHED", "TIME_WAIT", "CLOSE_WAIT", "LISTEN", "SYN_SENT", "SYN_RECV", "OTHER"):
            socket_states.add_metric([node, state], int(snap.sockets.get(state, 0)))
        yield socket_states

        # ICMP latency & packet loss
        ping_avg = GaugeMetricFamily(
            "net_ping_latency_ms",
            "Average ICMP round-trip latency in milliseconds",
            labels=["node", "target"],
        )
        ping_min = GaugeMetricFamily(
            "net_ping_rtt_min_ms",
            "Minimum ICMP round-trip latency in milliseconds",
            labels=["node", "target"],
        )
        ping_max = GaugeMetricFamily(
            "net_ping_rtt_max_ms",
            "Maximum ICMP round-trip latency in milliseconds",
            labels=["node", "target"],
        )
        ping_loss = GaugeMetricFamily(
            "net_ping_packet_loss_percent",
            "ICMP packet loss percentage to target",
            labels=["node", "target"],
        )
        ping_up = GaugeMetricFamily(
            "net_ping_target_up",
            "ICMP target reachability (1 = reachable, 0 = unreachable)",
            labels=["node", "target"],
        )

        for probe in snap.latency:
            labels = [node, probe.target]
            ping_loss.add_metric(labels, probe.packet_loss_percent)
            ping_up.add_metric(labels, 1 if probe.reachable else 0)
            if probe.avg_ms is not None:
                ping_avg.add_metric(labels, probe.avg_ms)
            if probe.min_ms is not None:
                ping_min.add_metric(labels, probe.min_ms)
            if probe.max_ms is not None:
                ping_max.add_metric(labels, probe.max_ms)

        yield from (ping_avg, ping_min, ping_max, ping_loss, ping_up)

        # Host & agent health metrics
        cpu_gauge = GaugeMetricFamily(
            "host_cpu_usage_percent",
            "Host CPU utilization percentage",
            labels=["node"],
        )
        cpu_gauge.add_metric([node], snap.system.get("cpu_usage_percent", 0.0))

        mem_gauge = GaugeMetricFamily(
            "host_memory_usage_percent",
            "Host memory utilization percentage",
            labels=["node"],
        )
        mem_gauge.add_metric([node], snap.system.get("memory_usage_percent", 0.0))

        uptime_gauge = GaugeMetricFamily(
            "host_uptime_seconds",
            "Host uptime in seconds",
            labels=["node"],
        )
        uptime_gauge.add_metric([node], snap.system.get("host_uptime_seconds", 0.0))

        scrape_dur = GaugeMetricFamily(
            "telemetry_scrape_duration_seconds",
            "Duration of the telemetry collection cycle in seconds",
            labels=["node"],
        )
        scrape_dur.add_metric([node], snap.scrape_duration_seconds)

        agent_up = GaugeMetricFamily(
            "telemetry_agent_up",
            "Telemetry agent availability indicator",
            labels=["node"],
        )
        agent_up.add_metric([node], 1)

        yield from (cpu_gauge, mem_gauge, uptime_gauge, scrape_dur, agent_up)


config = AgentConfig.from_env()
telemetry_service = TelemetryService(config)
registry = CollectorRegistry()
registry.register(TelemetryPrometheusCollector(telemetry_service))


async def _collector_loop(stop_event: asyncio.Event) -> None:
    """Background loop collecting telemetry every scrape_interval seconds."""
    while not stop_event.is_set():
        try:
            await asyncio.to_thread(telemetry_service.collect_once)
        except Exception as exc:  # noqa: BLE001
            logger.exception("Error during telemetry collection cycle: %s", exc)
        try:
            await asyncio.wait_for(stop_event.wait(), timeout=config.scrape_interval)
        except asyncio.TimeoutError:
            continue


@asynccontextmanager
async def lifespan(_app: FastAPI):
    """Manage background collector startup and clean shutdown."""
    logger.info(
        "Starting telemetry agent on node=%s interval=%ss targets=%s",
        config.node_name,
        config.scrape_interval,
        config.ping_targets,
    )
    await asyncio.to_thread(telemetry_service.collect_once)
    stop_event = asyncio.Event()
    task = asyncio.create_task(_collector_loop(stop_event))
    try:
        yield
    finally:
        stop_event.set()
        await task


app = FastAPI(
    title="Linux Network Telemetry Agent",
    version=APP_VERSION,
    description="Lightweight Linux network and system telemetry exporter.",
    lifespan=lifespan,
)


@app.get("/metrics")
def prometheus_metrics() -> Response:
    """Expose collected telemetry in Prometheus exposition format."""
    payload = generate_latest(registry)
    return Response(content=payload, media_type=CONTENT_TYPE_LATEST)


@app.get("/api/v1/health")
def health() -> dict[str, Any]:
    """Return agent health and latest collection metadata."""
    snap = telemetry_service.get_snapshot()
    return {
        "status": "ok",
        "version": APP_VERSION,
        "node": snap.node,
        "last_collected_at": snap.timestamp,
        "scrape_duration_seconds": snap.scrape_duration_seconds,
        "agent_uptime_seconds": snap.system.get("agent_uptime_seconds", 0.0),
    }


@app.get("/api/v1/network/summary")
def network_summary() -> dict[str, Any]:
    """Return structured JSON summary of interface, socket, latency, and system metrics."""
    snap = telemetry_service.get_snapshot()
    return {
        "node": snap.node,
        "timestamp": snap.timestamp,
        "scrape_duration_seconds": snap.scrape_duration_seconds,
        "system": snap.system,
        "interfaces": [asdict(iface) for iface in snap.interfaces],
        "sockets": snap.sockets,
        "latency": [asdict(probe) for probe in snap.latency],
    }


if __name__ == "__main__":
    import uvicorn

    uvicorn.run(
        "app:app",
        host=os.getenv("LISTEN_HOST", "0.0.0.0"),
        port=int(os.getenv("LISTEN_PORT", "8000")),
        log_level=os.getenv("LOG_LEVEL", "info").lower(),
    )
