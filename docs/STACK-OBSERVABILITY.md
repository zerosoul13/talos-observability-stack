# Graphite Stack Observability in Kubernetes Mode (BRO-197)

This document describes how the Talos platform's Alloy operator scrapes the
in-cluster Graphite stack into cluster Prometheus and how the platform Grafana
provisions the Graphite stack dashboards. It is the Kubernetes-mode companion
to the Compose metrics contract in
[`zerosoul13/graphite-rs-stack`](https://github.com/zerosoul13/graphite-rs-stack/blob/main/docs/metrics-contract.md).

The Compose deployment stays the default and unchanged (`make demo` / `make up`
in `graphite-rs-stack`). The Kubernetes path is opt-in.

## Scope and architecture

```text
namespace graphite (G4 k8s packaging, G2 ArgoCD app)
  ingest:9100            carbon-relay:9110     graphite-api:9112
  graphite-web-exporter:9113                    clickhouse:9363
            │  Kubernetes Service discovery (Alloy operator / alloy-metrics)
            ▼
namespace monitoring (Talos platform)
  alloy-metrics ──prometheus.remote_write──► Prometheus (cluster, Prometheus only)
  Grafana ── provisions stack dashboards + system-health ──► dashboards
```

- **Prometheus only.** No Mimir or other metrics backend is configured.
- **Single observability layer.** The stack's own Prometheus, Grafana, and Alloy
  containers are Compose-only and are not deployed in Kubernetes mode. The
  platform's Alloy operator, Prometheus, and Grafana are the only observability
  layer.
- **No Compose changes.** All changes for this work are in
  `talos-observability-stack`; the stack dashboards are consumed unchanged from
  `graphite-rs-stack` commit `3b0be50` (`deploy/grafana/dashboards`).

## Alloy operator wiring

`infrastructure/observability/alloy-values.yaml` configures the pinned
`k8s-monitoring` `3.5.5` chart's `alloy-metrics` collector with:

- `discovery.kubernetes "brownfield_services"` (`role = "service"`), which
  discovers Kubernetes Services across namespaces.
- Relabel rules that keep only the five stack Service/port pairs and set the
  same `job` labels as the Compose metrics contract, so the existing dashboards
  work unchanged:

| Service (namespace `graphite`) | Port | `job` label | Scrape cadence |
|---|---|---|---|
| `ingest` | `9100` | `go-carbon-rs` | 5s / timeout 4s |
| `carbon-relay` | `9110` | `carbon-relay-rs` | 5s / timeout 4s |
| `graphite-api` | `9112` | `graphite-api-rs` | 5s / timeout 4s |
| `graphite-web-exporter` | `9113` | `graphite-web` | 5s / timeout 4s |
| `clickhouse` | `9363` | `clickhouse` | 5s / timeout 4s |

- `discovery.relabel "platform_services"` scrapes `prometheus:9090` and
  `grafana:3000` in the release namespace (`monitoring`) as jobs `prometheus`
  and `grafana`.
- `prometheus.exporter.self "alloy"` scrapes Alloy's own metrics as job
  `alloy`.
- Every scrape forwards to `prometheus.remote_write.prometheus.receiver`, the
  chart's `prometheus` destination (`http://prometheus.monitoring.svc.cluster.local:9090/api/v1/write`).
  The platform Prometheus already runs with `--web.enable-remote-write-receiver`.
- Cluster metrics are tuned so the existing `system-health` dashboard panels
  are populated in Kubernetes mode:
  - `clusterMetrics.node-exporter.jobLabel: integrations/unix` and
    `metricsTuning.useIntegrationAllowList: true` (adds disk I/O and load
    metrics).
  - `clusterMetrics.cadvisor.jobLabel: integrations/cadvisor`, with a metric
    relabel rule copying `container` to `name` (the label the dashboard's
    container CPU/memory panels use).
  - Global scrape interval is `15s` so `rate(...[1m])` panels have samples.

## Grafana provisioning

Platform Grafana (`grafana/grafana:13.3.3`) provisions:

| Dashboard UID | Title | Datasource | Source |
|---|---|---|---|
| `graphite-golden` | Graphite Golden Signals | Graphite (`uid: graphite`) | `graphite-rs-stack` |
| `stack-health` | Brownfield Stack Health | Prometheus (`uid: prometheus`) | `graphite-rs-stack` |
| `clickhouse-incoming` | ClickHouse Incoming Data | ClickHouse plugin (`uid: clickhouse`) | `graphite-rs-stack` |
| `system-health` | Brownfield System Health Overview | Prometheus (`uid: prometheus`, `${datasource}` variable) | `graphite-rs-stack` |

Manifests:

- `infrastructure/observability/grafana-stack-dashboards.yaml` — generated
  ConfigMap `grafana-stack-dashboards` containing the four dashboard JSON files
  from `graphite-rs-stack`. Regenerate with `make sync-stack-dashboards`
  (`scripts/sync-stack-dashboards.sh`, `GRAPHITE_RS_STACK_DIR` selects the
  checkout; `--check` verifies drift).
- `infrastructure/observability/grafana-deployment.yaml` — mounts a projected
  volume merging `grafana-dashboards` (platform dashboards) and
  `grafana-stack-dashboards` into `/var/lib/grafana/dashboards`.
- `infrastructure/observability/grafana-datasources.yaml` — adds:
  - `Prometheus` `uid: prometheus` (needed by `stack-health` and the
    `system-health` datasource variable);
  - `Graphite` `uid: graphite` pointing at `$GRAPHITE_DATASOURCE_URL`
    (`http://graphite-web-exporter.graphite.svc.cluster.local:8000`);
  - `ClickHouse` `uid: clickhouse` (`grafana-clickhouse-datasource`) pointing
    at `$CLICKHOUSE_GRAFANA_HOST` / `${CLICKHOUSE_GRAFANA_PORT}` with user
    `${CLICKHOUSE_GRAFANA_USER}` and password from
    `${CLICKHOUSE_GRAFANA_PASSWORD}`.
- Grafana environment:
  - `GF_METRICS_ENABLED=true` so `/metrics` is available to the `grafana` job.
  - `GF_PLUGINS_PREINSTALL_SYNC=grafana-clickhouse-datasource@4.26.0` and
    `GF_PLUGINS_PREINSTALL_AUTO_UPDATE=false` — the pinned ClickHouse
    datasource plugin (same 4.26.0 as the Compose Grafana image) is installed at
    pod start from the Grafana plugin catalog. This needs network access on
    first start; liveness probe initial delay is raised to 90s for the sync
    install.
  - `CLICKHOUSE_GRAFANA_PASSWORD` is read from optional Secret
    `clickhouse-grafana` key `password` in namespace `monitoring`; no
    plaintext credentials are committed to Git. Create it locally from your
    local values when you want the ClickHouse Incoming Data dashboard to query
    ClickHouse, for example:

    ```bash
    kubectl -n monitoring create secret generic clickhouse-grafana \
      --from-literal=password="$CLICKHOUSE_GRAFANA_PASSWORD"
    ```

    The ClickHouse read-only `grafana` user and schema are created by the stack
    deployment's ClickHouse bootstrap (Compose `002-grafana-user.sh`; the k8s
    equivalent is owned by G4). Without the secret Grafana still starts and
    provisions the dashboards, but ClickHouse panels cannot authenticate.

The `deploy-observability.sh` script applies `grafana-stack-dashboards.yaml`
along with the other Grafana manifests, so `make deploy-observability` /
`make bootstrap` provisions the stack dashboards.

## Commands

### Regenerate dashboards from graphite-rs-stack

```bash
# GRAPHITE_RS_STACK_DIR defaults to ../graphite-rs-stack next to this repo.
GRAPHITE_RS_STACK_DIR=/path/to/graphite-rs-stack make sync-stack-dashboards
```

### Static and render-time validation (no cluster required)

```bash
make test-observability
```

The script runs:

1. `bash -n` over the deployment/verification scripts and `py_compile` over the
   Python helpers.
2. `python3 scripts/check-stack-observability.py` — dashboard ConfigMap keys and
   UIDs, datasource references against `grafana-datasources.yaml`, Grafana
   deployment env/volume mounts, Alloy service/port/job mapping rules, and
   `deploy-observability.sh` application of the ConfigMap.
3. Optional dashboard drift check when `GRAPHITE_RS_STACK_DIR` is set.
4. Optional chart render when `K8S_MONITORING_CHART_DIR` (a `k8s-monitoring`
   `3.5.5` chart checkout) and `helm` are available, plus `alloy validate`
   when `ALLOY_BIN` is set:

   ```bash
   HELM_BIN=/path/to/helm \
   K8S_MONITORING_CHART_DIR=/path/to/k8s-monitoring-helm/charts/k8s-monitoring \
   ALLOY_BIN=/path/to/alloy \
   GRAPHITE_RS_STACK_DIR=/path/to/graphite-rs-stack \
   ./scripts/test-stack-observability.sh
   ```

### Live verification (after `make bootstrap` and the Graphite stack are deployed)

Requires the stack in namespace `graphite` (G4/G2 layout). Run:

```bash
make verify-stack-observability
# or:
./scripts/verify-stack-observability.sh
```

It checks:

- Alloy CR `alloy-alloy-metrics` is Ready and its rendered ConfigMap contains
  the service-discovery block for `ingest;9100`, `carbon-relay;9110`,
  `graphite-api;9112`, `graphite-web-exporter;9113`, `clickhouse;9363` and the
  contract job mappings.
- Cluster Prometheus (through the Kubernetes service proxy, no port-forward)
  reports `up == 1` for `carbon-relay-rs`, `go-carbon-rs`, `graphite-api-rs`,
  `graphite-web`, `clickhouse`, plus `prometheus`, `grafana`, and `alloy`.
- Contract series are present (`brownfield_ingest_build_info`,
  `carbon_relay_build_info`, `brownfield_graphite_api_build_info`,
  `graphite_web_up`, `ClickHouse_Info`, etc.).
- Grafana `/api/health` is ok and `/api/search` shows all four dashboard UIDs.
- Namespace `graphite` has no stack-local Prometheus/Grafana/Alloy pods.

Overrides: `MONITORING_NAMESPACE` (default `monitoring`) and
`GRAPHITE_STACK_NAMESPACE` (default `graphite`).

### Dashboard evidence under load

Acceptance for G5 requires dashboard evidence under load. With the stack and
platform deployed and working, run:

```bash
python3 scripts/evidence-stack-observability.py --duration 20 --rate 200
# or: make evidence-stack-observability
```

The script port-forwards `carbon-relay` (2003), `graphite-web-exporter` (8000),
Prometheus (9090), and Grafana (3000) on localhost, sends Carbon plaintext
points to the relay while issuing Graphite render/find queries through
`graphite-web-exporter`, waits for ClickHouse flush and Prometheus scrape, then
writes `reports/k8s-stack-observability-evidence.json` containing:

- load summary (points sent, send errors, HTTP status counts);
- Prometheus results for the `stack-health` / `system-health` core panel
  expressions (`up` per contract job, ingest accepted/rejected rate, relay
  delivery, ingest ClickHouse writes, ClickHouse inserted rows, Graphite API and
  graphite-web HTTP rates, host CPU, container CPU);
- Grafana health, provisioned dashboard list, and per-panel
  `/api/ds/query` results for every Prometheus panel in `stack-health` and
  `system-health`;
- pass/fail assertions; exit code 0 only when all pass.

Grafana credentials default to `admin/admin` (override with `GRAFANA_USER` /
`GRAFANA_PASSWORD`). Local ports can be overridden with `--relay-port`,
`--web-port`, `--prometheus-port`, `--grafana-port`.

**Status in the agent sandbox:** the wiring, dashboards, scripts, and
render-time validation are implemented, but no container tooling (`docker`,
`kubectl`, `helm`, `talosctl`) exists in this sandbox, so the live cluster
verification and load evidence capture have **not** been run here. Run
`make bootstrap`, deploy the stack, then run the two commands above on a host
with Docker/Talos tooling to complete acceptance evidence. Do not treat the
Kubernetes dashboard wiring as live-proven until that evidence file exists.

## Limits and non-goals

- **Prometheus only**; no Mimir, long-term storage, HA, backups, TLS, or
  ingress.
- **Compose remains the default.** `graphite-rs-stack` Compose files, its own
  Prometheus/Grafana/Alloy, and its `make demo` path are untouched.
- **No stack-local observability pods in k8s mode.** Only the platform's
  Prometheus/Grafana/Alloy run.
- **Process-exporter panels in `system-health` are Compose-only.** Kubernetes
  mode supplies host metrics via the chart's node-exporter
  (`job="integrations/unix"`) and per-container metrics via kubelet cAdvisor
  (`job="integrations/cadvisor"`, with `container` copied to `name`), but does
  not run the Compose host `prometheus.exporter.process` exporter. The two
  process CPU/RSS panels and Alloy process CPU/RSS panel therefore stay empty
  in Kubernetes mode until a host process exporter is added.
- **Graphite/ClickHouse dashboards depend on the `graphite` namespace and
  local secrets.** If the stack namespace differs, update
  `GRAPHITE_DATASOURCE_URL` and `CLICKHOUSE_GRAFANA_HOST` in
  `grafana-deployment.yaml` (service discovery itself matches service names
  across namespaces).
- **ClickHouse plugin install requires the plugin catalog** at Grafana pod
  start; offline clusters need a prebuilt Grafana image with the plugin baked
  in (like the Compose image).
- **No proof/capability changes.** This workstream changes no VDC or drop-in
  status.
