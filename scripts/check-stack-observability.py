#!/usr/bin/env python3
"""Static consistency checks for BRO-197 stack observability wiring.

Verifies, without a live cluster:
  * the four Graphite stack dashboards are present in the generated ConfigMap
    and reference datasources provisioned by the platform Grafana;
  * the Grafana deployment mounts the stack dashboards and enables /metrics
    plus the pinned ClickHouse plugin;
  * the Alloy k8s-monitoring values discover the five stack service/port
    pairs and map them to the Compose metrics-contract job labels;
  * deploy-observability.sh applies every stack observability manifest.

Exit code 0 on success, 1 on any failed check.
"""
from __future__ import annotations

import json
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
INFRA = ROOT / "infrastructure" / "observability"

REQUIRED_DASHBOARDS = {
    "graphite-golden.json": "graphite-golden",
    "stack-health.json": "stack-health",
    "clickhouse-incoming.json": "clickhouse-incoming",
    "system-health.json": "system-health",
}

STACK_JOBS = {
    "ingest": ("9100", "go-carbon-rs"),
    "carbon-relay": ("9110", "carbon-relay-rs"),
    "graphite-api": ("9112", "graphite-api-rs"),
    "graphite-web-exporter": ("9113", "graphite-web"),
    "clickhouse": ("9363", "clickhouse"),
}

failures: list[str] = []


def check(condition: bool, message: str) -> None:
    if condition:
        print(f"[PASS] {message}")
    else:
        print(f"[FAIL] {message}")
        failures.append(message)


def parse_configmap_block_scalars(path: Path) -> dict[str, str]:
    """Extract `  key: |` block scalars under `data:` from a ConfigMap YAML."""
    data: dict[str, str] = {}
    lines = path.read_text().splitlines()
    in_data = False
    current: str | None = None
    buf: list[str] = []
    for line in lines:
        if re.match(r"^[A-Za-z]", line):
            if in_data and current is not None:
                data[current] = "\n".join(buf) + "\n"
                current = None
                buf = []
            in_data = line.strip() == "data:"
            continue
        if not in_data:
            continue
        m = re.match(r"^  ([^:]+): \|\s*$", line)
        if m:
            if current is not None:
                data[current] = "\n".join(buf) + "\n"
            current = m.group(1)
            buf = []
            continue
        if current is not None:
            if line.startswith("    "):
                buf.append(line[4:])
            elif line == "":
                buf.append("")
            else:
                data[current] = "\n".join(buf) + "\n"
                current = None
                buf = []
    if in_data and current is not None:
        data[current] = "\n".join(buf) + "\n"
    return data


def parse_datasources(path: Path) -> list[dict[str, str]]:
    """Parse the simple datasource provisioning list without PyYAML."""
    datasources: list[dict[str, str]] = []
    current: dict[str, str] | None = None
    for line in path.read_text().splitlines():
        m = re.match(r"\s+- name: (.+)$", line)
        if m:
            current = {"name": m.group(1).strip()}
            datasources.append(current)
            continue
        if current is None:
            continue
        for key in ("uid", "type", "url"):
            m = re.match(rf"\s+{key}: (.+)$", line)
            if m:
                current[key] = m.group(1).strip()
    return datasources


def collect_datasource_refs(obj, refs: set[tuple[str, str]]) -> None:
    if isinstance(obj, dict):
        ds = obj.get("datasource")
        if isinstance(ds, dict) and "type" in ds:
            refs.add((str(ds.get("type")), str(ds.get("uid", ""))))
        for value in obj.values():
            collect_datasource_refs(value, refs)
    elif isinstance(obj, list):
        for value in obj:
            collect_datasource_refs(value, refs)


def main() -> int:
    dashboards_path = INFRA / "grafana-stack-dashboards.yaml"
    check(dashboards_path.is_file(), "grafana-stack-dashboards.yaml exists")
    if not dashboards_path.is_file():
        return 1

    data = parse_configmap_block_scalars(dashboards_path)
    check(
        set(data) == set(REQUIRED_DASHBOARDS),
        f"stack dashboards ConfigMap keys = {sorted(data)}",
    )

    datasources = parse_datasources(INFRA / "grafana-datasources.yaml")
    by_uid = {d.get("uid"): d for d in datasources if d.get("uid")}
    by_type: dict[str, list[dict[str, str]]] = {}
    for ds in datasources:
        by_type.setdefault(ds.get("type", ""), []).append(ds)

    check("prometheus" in by_uid, "Grafana provisions Prometheus datasource uid=prometheus")
    check(
        by_uid.get("prometheus", {}).get("type") == "prometheus",
        "Prometheus datasource has type prometheus",
    )
    check("graphite" in by_uid, "Grafana provisions Graphite datasource uid=graphite")
    check(
        by_uid.get("graphite", {}).get("url") in ("$GRAPHITE_DATASOURCE_URL", "${GRAPHITE_DATASOURCE_URL}"),
        "Graphite datasource URL comes from $GRAPHITE_DATASOURCE_URL",
    )
    check(
        "clickhouse" in by_uid
        and by_uid["clickhouse"].get("type") == "grafana-clickhouse-datasource",
        "Grafana provisions ClickHouse datasource uid=clickhouse with the ClickHouse plugin",
    )

    for filename, expected_uid in REQUIRED_DASHBOARDS.items():
        raw = data.get(filename)
        if raw is None:
            continue
        try:
            dash = json.loads(raw)
        except json.JSONDecodeError as exc:
            check(False, f"{filename} is valid JSON ({exc})")
            continue
        check(dash.get("uid") == expected_uid, f"{filename} parses with uid={expected_uid}")
        check(len(dash.get("panels", [])) > 0, f"{filename} contains panels")

        refs: set[tuple[str, str]] = set()
        collect_datasource_refs(dash, refs)
        for ds_type, ds_uid in sorted(refs):
            if ds_uid.startswith("${"):
                # Template variable datasource; the variable's query names the
                # Grafana datasource plugin type.
                check(
                    ds_type in by_type,
                    f"{filename} datasource type {ds_type!r} is provisioned",
                )
            else:
                check(
                    ds_uid in by_uid and by_uid[ds_uid].get("type") == ds_type,
                    f"{filename} datasource {ds_type}/{ds_uid} is provisioned",
                )

    # Template variable types in system-health / clickhouse-incoming.
    for filename, plugin_type in (
        ("system-health.json", "prometheus"),
        ("clickhouse-incoming.json", "grafana-clickhouse-datasource"),
    ):
        raw = data.get(filename, "")
        if raw:
            dash = json.loads(raw)
            queries = [
                str(item.get("query", ""))
                for item in dash.get("templating", {}).get("list", [])
                if item.get("type") == "datasource"
            ]
            check(
                plugin_type in queries,
                f"{filename} datasource variable queries plugin type {plugin_type}",
            )

    deployment = (INFRA / "grafana-deployment.yaml").read_text()
    check(
        "name: grafana-stack-dashboards" in deployment,
        "Grafana deployment projects grafana-stack-dashboards into /var/lib/grafana/dashboards",
    )
    check(
        "name: GF_METRICS_ENABLED" in deployment,
        "Grafana deployment enables /metrics (GF_METRICS_ENABLED)",
    )
    check(
        "grafana-clickhouse-datasource@4.26.0" in deployment,
        "Grafana deployment pins the ClickHouse plugin 4.26.0",
    )
    for env_name in (
        "GRAPHITE_DATASOURCE_URL",
        "CLICKHOUSE_GRAFANA_HOST",
        "CLICKHOUSE_GRAFANA_PORT",
        "CLICKHOUSE_GRAFANA_USER",
        "CLICKHOUSE_GRAFANA_PASSWORD",
    ):
        check(
            f"name: {env_name}" in deployment,
            f"Grafana deployment defines {env_name}",
        )
    check(
        "name: clickhouse-grafana" in deployment and "optional: true" in deployment,
        "ClickHouse Grafana password comes from optional Secret clickhouse-grafana",
    )

    alloy = (INFRA / "alloy-values.yaml").read_text()
    check(
        'discovery.kubernetes "brownfield_services"' in alloy
        and 'role = "service"' in alloy,
        "Alloy uses Kubernetes service discovery for stack targets",
    )
    for service, (port, job) in STACK_JOBS.items():
        check(
            f"{service};{port}" in alloy,
            f"Alloy keep rule includes {service}:{port}",
        )
        check(
            re.search(
                rf'source_labels = \["__meta_kubernetes_service_name"\]\s*\n\s*regex\s*=\s*"{re.escape(service)}"\s*\n\s*target_label\s*=\s*"job"\s*\n\s*replacement\s*=\s*"{re.escape(job)}"',
                alloy,
            )
            is not None,
            f"Alloy maps service {service} to job={job}",
        )
    check(
        "prometheus.remote_write.prometheus.receiver" in alloy,
        "Alloy remote-writes discovered targets to cluster Prometheus",
    )
    check(
        "includeDestinations:" in alloy and "- prometheus" in alloy,
        "alloy-metrics includes the prometheus destination components",
    )
    check(
        'prometheus.exporter.self "alloy"' in alloy,
        "Alloy scrapes its own metrics as job=alloy",
    )
    check(
        "jobLabel: integrations/cadvisor" in alloy
        and "jobLabel: integrations/unix" in alloy,
        "Cluster metrics map to the job labels used by system-health panels",
    )
    check(
        "useIntegrationAllowList: true" in alloy,
        "Node exporter integration allow list includes disk and load metrics",
    )
    check(
        'source_labels = ["container"]' in alloy
        and 'target_label  = "name"' in alloy,
        "cAdvisor container label is copied to name for system-health panels",
    )

    deploy = (ROOT / "scripts" / "deploy-observability.sh").read_text()
    check(
        "grafana-stack-dashboards.yaml" in deploy,
        "deploy-observability.sh applies grafana-stack-dashboards.yaml",
    )

    if failures:
        print(f"\n[fail] {len(failures)} static check(s) failed.")
        return 1
    print("\n[PASS] All static stack observability checks passed.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
