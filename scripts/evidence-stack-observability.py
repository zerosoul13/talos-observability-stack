#!/usr/bin/env python3
"""Capture BRO-197 dashboard evidence under load on a live Talos cluster.

Generates Carbon plaintext load against the in-cluster Graphite stack through
kubectl port-forward, drives Graphite HTTP query traffic, then captures:
  * Prometheus query results for the stack-health / system-health core panels;
  * the provisioned Grafana dashboards and per-panel /api/ds/query results;
  * assertion pass/fail results and the raw sample summary in a JSON report.

Requirements: kubectl, python3 (stdlib only), and a deployed Graphite stack
(namespace `graphite` by default) plus the Talos observability platform
(namespace `monitoring`). Grafana credentials default to admin/admin and can be
overridden with GRAFANA_USER / GRAFANA_PASSWORD.

Example:
  python3 scripts/evidence-stack-observability.py --duration 20
"""
from __future__ import annotations

import argparse
import base64
import json
import math
import os
import random
import shutil
import socket
import subprocess
import sys
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path

STACK_DASHBOARDS = {
    "graphite-golden": "Graphite Golden Signals",
    "stack-health": "Brownfield Stack Health",
    "clickhouse-incoming": "ClickHouse Incoming Data",
    "system-health": "Brownfield System Health Overview",
}

CORE_PROM_QUERIES = [
    ("contract targets up", 'up{job=~"prometheus|alloy|carbon-relay-rs|go-carbon-rs|graphite-api-rs|clickhouse|graphite-web|grafana"}'),
    ("contract target health %", '100 * sum(up{job=~"prometheus|carbon-relay-rs|go-carbon-rs|graphite-api-rs|clickhouse|graphite-web|grafana"}) / count(up{job=~"prometheus|carbon-relay-rs|go-carbon-rs|graphite-api-rs|clickhouse|graphite-web|grafana"})'),
    ("graphite-web upstream probe", 'graphite_web_up{job="graphite-web"}'),
    ("alloy self scrape", 'up{job="alloy"}'),
    ("ingest accepted rate", "sum(rate(brownfield_ingest_points_accepted_total[1m]))"),
    ("ingest rejected rate by reason", "sum by (reason) (rate(brownfield_ingest_points_rejected_total[1m]))"),
    ("relay accepted rate by protocol", "sum by (protocol) (rate(carbon_relay_points_accepted_total[1m]))"),
    ("relay sent rate", "sum(rate(carbon_relay_points_sent_total[1m]))"),
    ("ingest clickhouse rows written rate", "sum(rate(brownfield_ingest_clickhouse_rows_written_total[1m]))"),
    ("clickhouse inserted rows rate", "sum(rate(ClickHouseProfileEvents_InsertedRows[1m]))"),
    ("graphite-api HTTP request rate", "sum(rate(brownfield_graphite_api_http_requests_total[1m]))"),
    ("graphite-web HTTP request rate", "sum(rate(graphite_web_http_requests_total[1m]))"),
    ("host CPU busy %", '100 * (1 - avg(rate(node_cpu_seconds_total{mode="idle",job=~"alloy-host|integrations/unix"}[1m])))'),
    ("container CPU by name", 'sum by (name) (rate(container_cpu_usage_seconds_total{job=~"alloy-containers|integrations/cadvisor"}[1m]))'),
]

# Panel expressions expected to show live traffic while load is running.
LOAD_EVIDENCE_KEYS = [
    "ingest accepted rate",
    "relay accepted rate by protocol",
    "ingest clickhouse rows written rate",
    "graphite-api HTTP request rate",
    "graphite-web HTTP request rate",
]


def log(message: str) -> None:
    print(message, flush=True)


def run(cmd: list[str], check: bool = False) -> subprocess.CompletedProcess:
    return subprocess.run(cmd, text=True, capture_output=True, check=check)


class PortForward:
    def __init__(self, namespace: str, service: str, local_port: int, remote_port: int):
        self.namespace = namespace
        self.service = service
        self.local_port = local_port
        self.remote_port = remote_port
        self.proc: subprocess.Popen | None = None

    def start(self) -> None:
        cmd = [
            "kubectl", "-n", self.namespace, "port-forward",
            f"svc/{self.service}", f"{self.local_port}:{self.remote_port}",
            "--address", "127.0.0.1",
        ]
        self.proc = subprocess.Popen(cmd, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True)
        deadline = time.time() + 20
        while time.time() < deadline:
            if self.proc.poll() is not None:
                err = self.proc.stderr.read() if self.proc.stderr else ""
                raise RuntimeError(f"port-forward failed for {self.service}: {err.strip()}")
            with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as sock:
                sock.settimeout(0.5)
                if sock.connect_ex(("127.0.0.1", self.local_port)) == 0:
                    return
            time.sleep(0.25)
        raise RuntimeError(f"timed out waiting for port-forward {self.service}:{self.local_port}")

    def stop(self) -> None:
        if self.proc is not None:
            self.proc.terminate()
            try:
                self.proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                self.proc.kill()
            self.proc = None


def http_get(url: str, timeout: float = 10.0, auth: str | None = None) -> tuple[int, bytes]:
    req = urllib.request.Request(url)
    if auth:
        req.add_header("Authorization", auth)
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            return resp.status, resp.read()
    except urllib.error.HTTPError as exc:
        return exc.code, exc.read()


def http_post_json(url: str, payload: dict, timeout: float = 30.0, auth: str | None = None) -> tuple[int, bytes]:
    data = json.dumps(payload).encode()
    req = urllib.request.Request(url, data=data, method="POST")
    req.add_header("Content-Type", "application/json")
    if auth:
        req.add_header("Authorization", auth)
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            return resp.status, resp.read()
    except urllib.error.HTTPError as exc:
        return exc.code, exc.read()


def prom_query(port: int, expr: str) -> dict:
    params = urllib.parse.urlencode({"query": expr})
    status, body = http_get(f"http://127.0.0.1:{port}/api/v1/query?{params}")
    if status != 200:
        return {"status": "error", "http_status": status, "error": body.decode(errors="replace")[:300]}
    try:
        return json.loads(body)
    except json.JSONDecodeError as exc:
        return {"status": "error", "error": str(exc)}


def flatten_result(result: dict) -> list[dict]:
    rows = []
    for item in result.get("data", {}).get("result", []) or []:
        metric = item.get("metric", {}) or {}
        if "value" in item:
            raw = item["value"][1]
        elif "values" in item and item["values"]:
            raw = item["values"][-1][1]
        else:
            continue
        try:
            numeric = float(raw)
        except (TypeError, ValueError):
            numeric = None
        rows.append({"metric": metric, "value": raw, "numeric": numeric})
    return rows


def bool_reached(rows: list[dict]) -> bool:
    for row in rows:
        val = row["numeric"]
        if val is not None and math.isfinite(val) and val > 0:
            return True
    return False


def generate_load(relay_port: int, web_port: int, duration: float, rate: int, stop_event: threading.Event) -> dict:
    stats = {
        "sent_points": 0,
        "send_errors": 0,
        "http_requests": 0,
        "http_ok": 0,
        "http_errors": 0,
        "http_status_counts": {},
        "render_ok": 0,
        "find_ok": 0,
    }
    base_ts = int(time.time()) - 5

    def sender() -> None:
        sock = None
        deadline = time.time() + duration
        batch_interval = 0.1
        batch_size = max(1, int(rate * batch_interval))
        counter = 0
        while time.time() < deadline and not stop_event.is_set():
            try:
                if sock is None:
                    sock = socket.create_connection(("127.0.0.1", relay_port), timeout=3)
                lines = []
                now = int(time.time())
                for _ in range(batch_size):
                    value = round(random.uniform(1.0, 100.0), 3)
                    lines.append(f"k8s.observability.evidence.{counter % 200} {now} {value}\n")
                    counter += 1
                sock.sendall("".join(lines).encode())
                stats["sent_points"] += batch_size
            except OSError:
                stats["send_errors"] += 1
                try:
                    if sock is not None:
                        sock.close()
                except OSError:
                    pass
                sock = None
            time.sleep(batch_interval)
        if sock is not None:
            try:
                sock.close()
            except OSError:
                pass

    def querier() -> None:
        deadline = time.time() + duration
        n = 0
        while time.time() < deadline and not stop_event.is_set():
            n += 1
            ts = int(time.time()) - 1
            paths = [
                ("render", f"/render?target=k8s.observability.evidence.*&format=json&from=-5min&until=now"),
                ("find", "/metrics/find?query=k8s.observability.*&format=json"),
            ]
            for kind, path in paths:
                url = f"http://127.0.0.1:{web_port}{path}&_={n}"
                try:
                    status, _ = http_get(url, timeout=5)
                except Exception:
                    status = 0
                stats["http_requests"] += 1
                stats["http_status_counts"][str(status)] = stats["http_status_counts"].get(str(status), 0) + 1
                if status == 200:
                    stats["http_ok"] += 1
                    if kind == "render":
                        stats["render_ok"] += 1
                    else:
                        stats["find_ok"] += 1
                else:
                    stats["http_errors"] += 1
            time.sleep(0.5)

    threads = [
        threading.Thread(target=sender, daemon=True),
        threading.Thread(target=querier, daemon=True),
    ]
    for thread in threads:
        thread.start()
    for thread in threads:
        thread.join(timeout=duration + 10)
    return stats


def collect_dashboard_evidence(
    grafana_port: int,
    auth: str,
    settle_seconds: float,
) -> dict:
    base = f"http://127.0.0.1:{grafana_port}"
    health_status, health_body = http_get(f"{base}/api/health", auth=auth)
    health = {}
    if health_status == 200:
        try:
            health = json.loads(health_body)
        except json.JSONDecodeError:
            health = {"raw": health_body.decode(errors="replace")[:300]}

    search_status, search_body = http_get(f"{base}/api/search?type=dash-db", auth=auth)
    search = []
    if search_status == 200:
        try:
            search = json.loads(search_body)
        except json.JSONDecodeError:
            search = []

    provisioned = {}
    if isinstance(search, list):
        for item in search:
            if isinstance(item, dict) and item.get("uid") in STACK_DASHBOARDS:
                provisioned[item["uid"]] = item.get("title")

    now_ms = int(time.time() * 1000)
    dashboards = []
    for uid, expected_title in STACK_DASHBOARDS.items():
        entry = {
            "uid": uid,
            "expected_title": expected_title,
            "provisioned": uid in provisioned,
            "title": provisioned.get(uid),
            "prometheus_panels_query": 0,
            "prometheus_panels_with_data": 0,
            "prometheus_panels_empty": 0,
            "empty_panels": [],
            "error": None,
        }
        if uid not in provisioned:
            dashboards.append(entry)
            continue
        status, body = http_get(f"{base}/api/dashboards/uid/{uid}", auth=auth)
        if status != 200:
            entry["error"] = f"GET dashboard failed: HTTP {status}"
            dashboards.append(entry)
            continue
        try:
            dashboard = json.loads(body).get("dashboard", {})
        except json.JSONDecodeError as exc:
            entry["error"] = str(exc)
            dashboards.append(entry)
            continue

        expr_panels: list[tuple[str, list[str]]] = []
        for panel in dashboard.get("panels", []) or []:
            title = panel.get("title", "?")
            exprs = []
            for target in panel.get("targets", []) or []:
                expr = target.get("expr")
                if expr:
                    exprs.append(str(expr))
            if exprs:
                expr_panels.append((title, exprs))

        # Skip non-Prometheus dashboards for panel queries; their presence is
        # still reported above. stack-health/system-health are Prometheus only.
        if uid in ("stack-health", "system-health"):
            for title, exprs in expr_panels:
                entry["prometheus_panels_query"] += 1
                queries = []
                for idx, expr in enumerate(exprs):
                    queries.append(
                        {
                            "refId": chr(ord("A") + idx),
                            "datasource": {"type": "prometheus", "uid": "prometheus"},
                            "expr": expr,
                            "instant": True,
                            "range": False,
                            "intervalMs": 15000,
                            "maxDataPoints": 100,
                        }
                    )
                payload = {
                    "from": str(now_ms - 300_000),
                    "to": str(now_ms),
                    "queries": queries,
                }
                qstatus, qbody = http_post_json(f"{base}/api/ds/query", payload, auth=auth)
                has_data = False
                if qstatus == 200:
                    try:
                        parsed = json.loads(qbody)
                        for result in (parsed.get("results") or {}).values():
                            for frame in result.get("frames", []) or []:
                                schema = frame.get("schema", {}) or {}
                                fields = schema.get("fields", []) or []
                                has_value = any(
                                    field.get("name") in ("Value", "value")
                                    for field in fields
                                ) or bool(fields)
                                data = frame.get("data", {}) or {}
                                values = data.get("values", []) or []
                                if has_value and any(v for v in values):
                                    has_data = True
                    except json.JSONDecodeError:
                        has_data = False
                if has_data:
                    entry["prometheus_panels_with_data"] += 1
                else:
                    entry["prometheus_panels_empty"] += 1
                    entry["empty_panels"].append(title)
        dashboards.append(entry)

    return {
        "health_status": health_status,
        "health": health,
        "search_status": search_status,
        "dashboards": dashboards,
        "settle_seconds": settle_seconds,
    }


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--monitoring-namespace", default=os.environ.get("MONITORING_NAMESPACE", "monitoring"))
    parser.add_argument("--stack-namespace", default=os.environ.get("GRAPHITE_STACK_NAMESPACE", "graphite"))
    parser.add_argument("--relay-service", default="carbon-relay")
    parser.add_argument("--web-service", default="graphite-web-exporter")
    parser.add_argument("--relay-port", type=int, default=12003)
    parser.add_argument("--web-port", type=int, default=18000)
    parser.add_argument("--prometheus-port", type=int, default=19090)
    parser.add_argument("--grafana-port", type=int, default=13000)
    parser.add_argument("--duration", type=float, default=20.0)
    parser.add_argument("--rate", type=int, default=200, help="Carbon plaintext points per second")
    parser.add_argument("--settle-seconds", type=float, default=10.0)
    parser.add_argument("--skip-load", action="store_true", help="Skip load generation and only capture current tiles")
    parser.add_argument(
        "--out",
        default=str(Path(__file__).resolve().parent.parent / "reports" / "k8s-stack-observability-evidence.json"),
    )
    args = parser.parse_args()

    if shutil.which("kubectl") is None:
        log("[ERROR] kubectl is required")
        return 1

    user = os.environ.get("GRAFANA_USER", "admin")
    password = os.environ.get("GRAFANA_PASSWORD", "admin")
    auth = "Basic " + base64.b64encode(f"{user}:{password}".encode()).decode()

    forwards = [
        PortForward(args.stack_namespace, args.relay_service, args.relay_port, 2003),
        PortForward(args.stack_namespace, args.web_service, args.web_port, 8000),
        PortForward(args.monitoring_namespace, "prometheus", args.prometheus_port, 9090),
        PortForward(args.monitoring_namespace, "grafana", args.grafana_port, 3000),
    ]

    report: dict = {
        "generated_at": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
        "issue": "BRO-197",
        "monitoring_namespace": args.monitoring_namespace,
        "stack_namespace": args.stack_namespace,
        "duration_seconds": args.duration if not args.skip_load else 0,
        "rate_points_per_second": args.rate if not args.skip_load else 0,
        "load": {},
        "prometheus": {},
        "grafana": {},
        "checks": [],
    }
    failures: list[str] = []

    try:
        for forward in forwards:
            log(f"[INFO] port-forward {forward.namespace}/svc/{forward.service} -> 127.0.0.1:{forward.local_port}")
            forward.start()

        if args.skip_load:
            load_stats = {"skipped": True}
        else:
            log(f"[INFO] generating load: {args.rate} points/s for {args.duration:g}s to {args.relay_service}:2003, HTTP queries to {args.web_service}:8000")
            stop_event = threading.Event()
            load_stats = generate_load(args.relay_port, args.web_port, args.duration, args.rate, stop_event)
        report["load"] = load_stats

        log(f"[INFO] waiting {args.settle_seconds:g}s for ClickHouse flush and Prometheus scrape")
        time.sleep(args.settle_seconds)

        prom_results: dict[str, dict] = {}
        for label, expr in CORE_PROM_QUERIES:
            result = prom_query(args.prometheus_port, expr)
            rows = flatten_result(result)
            prom_results[label] = {
                "expr": expr,
                "status": result.get("status"),
                "series_count": len(rows),
                "rows": rows[:20],
                "reached": bool_reached(rows),
            }
        report["prometheus"] = prom_results

        def add_check(name: str, ok: bool, detail: str) -> None:
            report["checks"].append({"name": name, "ok": ok, "detail": detail})
            if ok:
                log(f"[PASS] {name}: {detail}")
            else:
                failures.append(name)
                log(f"[FAIL] {name}: {detail}")

        for job in ("carbon-relay-rs", "go-carbon-rs", "graphite-api-rs", "graphite-web", "clickhouse", "prometheus", "grafana", "alloy"):
            rows = flatten_result(prom_query(args.prometheus_port, f'up{{job="{job}"}}'))
            up_vals = [r for r in rows if r["numeric"] == 1.0]
            add_check(
                f"up job={job}",
                len(rows) > 0 and len(up_vals) == len(rows),
                f"targets={len(rows)} up={len(up_vals)}",
            )

        load_ran = not args.skip_load and load_stats.get("sent_points", 0) > 0
        for key in LOAD_EVIDENCE_KEYS:
            entry = prom_results[key]
            if load_ran:
                add_check(
                    f"load evidence: {key}",
                    bool(entry["reached"]),
                    f"series={entry['series_count']} expr={entry['expr']}",
                )
            else:
                add_check(f"load evidence: {key}", entry["series_count"] > 0, f"series={entry['series_count']}")

        if load_ran:
            add_check(
                "load sender delivered points",
                load_stats.get("sent_points", 0) > 0 and load_stats.get("send_errors", 0) == 0,
                f"sent={load_stats.get('sent_points')} send_errors={load_stats.get('send_errors')}",
            )
            add_check(
                "Graphite HTTP query traffic",
                load_stats.get("http_ok", 0) > 0,
                f"http_requests={load_stats.get('http_requests')} ok={load_stats.get('http_ok')} statuses={load_stats.get('http_status_counts')}",
            )

        grafana = collect_dashboard_evidence(args.grafana_port, auth, args.settle_seconds)
        report["grafana"] = grafana
        add_check(
            "Grafana health",
            grafana["health_status"] == 200 and grafana["health"].get("database") == "ok",
            f"http_status={grafana['health_status']} database={grafana['health'].get('database')}",
        )
        for entry in grafana["dashboards"]:
            add_check(
                f"dashboard provisioned uid={entry['uid']}",
                entry["provisioned"],
                f"title={entry['title']!r}",
            )
            if entry["uid"] in ("stack-health", "system-health") and entry["provisioned"]:
                ok = (
                    entry["error"] is None
                    and entry["prometheus_panels_query"] > 0
                    and entry["prometheus_panels_with_data"] > 0
                )
                add_check(
                    f"dashboard panels return data uid={entry['uid']}",
                    ok,
                    f"panels={entry['prometheus_panels_query']} with_data={entry['prometheus_panels_with_data']} "
                    f"empty={entry['prometheus_panels_empty']} empty_titles={entry['empty_panels'][:10]}",
                )
    except Exception as exc:  # noqa: BLE001 - evidence script must report failures
        log(f"[ERROR] {exc}")
        failures.append(str(exc))
    finally:
        for forward in forwards:
            forward.stop()

    report["summary"] = {
        "passed": sum(1 for c in report["checks"] if c["ok"]),
        "failed": len(failures),
        "failures": failures,
    }
    out_path = Path(args.out)
    out_path.parent.mkdir(parents=True, exist_ok=True)
    out_path.write_text(json.dumps(report, indent=2, sort_keys=False) + "\n")
    log(f"\n[INFO] wrote evidence to {out_path}")
    log(f"[INFO] summary: passed={report['summary']['passed']} failed={report['summary']['failed']}")
    if failures:
        log("[FAIL] evidence checks failed: " + "; ".join(failures))
        return 1
    log("[PASS] stack observability dashboard evidence captured under load.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
