# Local Demo Limits

This repository provides a **local-demo** environment for exercising the Grafana Alloy Operator on a local Talos Kubernetes cluster with Prometheus, Loki, and Grafana. It is the opt-in local Talos path; it is **not** a production deployment and it is not a general-purpose Kubernetes distribution.

## Scope

- **Purpose:** local development, demos, and Alloy configuration experiments.
- **Cluster:** Talos local cluster created with `talosctl cluster create` using the Docker provisioner.
- **Topology:** 1 controlplane + 1 worker, Kubernetes `1.31.1`, cluster name `talos-local`.
- **Metrics:** Prometheus only (no Mimir / long-term remote storage).
- **Logs:** single-replica Loki with local filesystem storage.

## Hard Limits

| Area | Limit / behavior |
|------|------------------|
| Topology | Single controlplane and single worker; no high availability, no control-plane redundancy. |
| Storage | Prometheus, Loki, and Grafana use `emptyDir` volumes. There are no PersistentVolumeClaims and no backups; data is lost when pods are deleted or restarted. |
| Replicas | Prometheus, Loki, and Grafana each run 1 replica. |
| Security | `monitoring` namespace is labeled `pod-security.kubernetes.io/enforce=privileged` (required for node-exporter host access). Grafana uses `admin / admin` and anonymous admin access; Prometheus and Loki have no authentication; no TLS or ingress is configured. |
| Exposure | Services are reached with `kubectl port-forward` on localhost only. Nothing should be exposed to untrusted networks. |
| Resources | Assumes at least 8GB RAM and 4 CPU cores allocated to Docker (16GB / 8 cores recommended). Talos nodes run as Docker containers. |
| Durability | Destroying the cluster (`make destroy-infra`) removes all cluster state and observability data. |
| Platform support | Developed and intended for Linux hosts and WSL2. macOS/Windows behavior depends on the Docker Desktop VM and is not the primary target. |

## Pinned Versions

Platform images are pinned to explicit tags to avoid `:latest` drift:

| Component | Version | Source |
|-----------|---------|--------|
| Kubernetes | `1.31.1` | `scripts/deploy-talos-native.sh` (`TALOS_KUBERNETES_VERSION`) |
| Prometheus | `prom/prometheus:v3.17.0` | `infrastructure/observability/prometheus-deployment.yaml` |
| Loki | `grafana/loki:3.7.11` | `infrastructure/observability/loki-deployment.yaml` |
| Grafana | `grafana/grafana:13.3.3` | `infrastructure/observability/grafana-deployment.yaml` |
| Grafana ClickHouse datasource plugin | `grafana-clickhouse-datasource@4.26.0` | `infrastructure/observability/grafana-deployment.yaml` (`GF_PLUGINS_PREINSTALL_SYNC`, installed at pod start) |
| Grafana k8s-monitoring chart | `3.5.5` | `infrastructure/observability/alloy-helm-install.sh` (`ALLOY_CHART_VERSION`) |
| Alloy Operator chart (dependency) | `0.3.11` | pulled by `k8s-monitoring` `3.5.5` |
| Alloy Operator image | chart default (`appVersion` of pinned chart) | set by the pinned `alloy-operator` chart |

When updating an image tag:

1. Verify the tag exists and is a stable release in the upstream registry.
2. Update the manifest and the table above.
3. Test on a fresh host with `make bootstrap` and `make verify`.
4. Confirm `make verify` reports that no platform deployment image uses `:latest`.

## Clean-Host Bootstrap

### Prerequisites

- Docker Desktop or Docker Engine 20.10+ with the daemon running (`docker info` succeeds)
- `kubectl`
- `helm` 3.12+
- `talosctl` (`curl -sL https://talos.dev/install | sh`)
- `jq`
- `make` (optional; scripts can be run directly)

### WSL2 notes

- Enable Docker Desktop WSL integration for the distro, or run Docker Engine inside WSL2. `docker info` must work inside the WSL distro.
- Ensure `.wslconfig` grants enough memory and CPU, for example:

  ```ini
  [wsl2]
  memory=8GB
  processors=4
  ```

  Restart WSL (`wsl --shutdown` from Windows) after changing `.wslconfig`.
- Ports `6443` (Kubernetes API) and `50000` (Talos API) are bound on `127.0.0.1` by the Docker provisioner.
- If Docker is not running or unreachable, `make check-deps` fails before changing anything.

### Command sequence

```bash
# From the repository root on a clean host:
make bootstrap

# Verify independently (also run at the end of bootstrap):
make verify
```

`make bootstrap` runs:

1. `scripts/check-deps.sh` — verifies `docker` + daemon, `kubectl`, `helm`, `talosctl`, `jq`.
2. `scripts/deploy-talos-native.sh` — creates the `talos-local` cluster (`talosctl cluster create --kubernetes-version 1.31.1 --workers 1 --controlplanes 1 --wait`) or reuses an existing healthy cluster; selects context `admin@talos-local` and waits for nodes to be Ready.
3. `scripts/deploy-observability.sh` — applies the `monitoring` namespace and Prometheus/Loki/Grafana manifests, installs/upgrades the Alloy operator chart with `helm upgrade --install`, waits for pods and Alloy custom resources, and applies the three self-monitoring Alloy collectors.
4. `scripts/verify-local.sh` — checks node readiness, workload rollouts, absence of `:latest` platform images, Helm release, Alloy operator pod, and Alloy CR readiness.

### Idempotency expectations

Re-running `make bootstrap` is safe:

- Existing `talos-local` cluster is reused when healthy; it is not recreated or destroyed.
- Kubernetes manifests use `kubectl apply`; ready deployments are skipped.
- Alloy uses `helm upgrade --install` (same chart version and values file); Helm repository add is skipped when already present.
- Alloy self-monitoring resources are re-applied idempotently.
- `scripts/alloy-helm-install.sh` resolves `alloy-values.yaml` relative to its own location, so it works from any checkout directory and from any current working directory.

### Teardown

```bash
make destroy-observability   # removes stack resources (prompts unless --force)
make destroy-infra           # runs: talosctl cluster destroy --name talos-local
```

## Graphite Stack Observability in Kubernetes Mode (BRO-197)

The platform's Alloy operator, Prometheus, and Grafana are the single
observability layer for the in-cluster Graphite stack (`graphite` namespace);
the stack's own Prometheus/Grafana/Alloy containers remain Compose-only. See
[`STACK-OBSERVABILITY.md`](STACK-OBSERVABILITY.md) for the wiring and commands.
Additional local-demo limits:

- Prometheus only; no Mimir or long-term storage.
- The Grafana ClickHouse datasource plugin (`4.26.0`) is installed from the
  Grafana plugin catalog when the Grafana pod starts, so first boot needs
  network access. Offline hosts need a prebuilt image with the plugin baked in.
- The ClickHouse Incoming Data dashboard needs the local Kubernetes Secret
  `clickhouse-grafana` (key `password`) in the `monitoring` namespace and the
  read-only ClickHouse `grafana` user created by the stack deployment; no
  credentials are committed to Git.
- Graphite/ClickHouse datasource URLs assume the stack namespace is `graphite`
  (the G2/G4 GitOps layout). Update `GRAPHITE_DATASOURCE_URL` and
  `CLICKHOUSE_GRAFANA_HOST` in `grafana-deployment.yaml` for a different
  namespace.
- The Compose host process exporter is not deployed in Kubernetes mode, so the
  process CPU/RSS panels of `system-health` stay empty; host metrics come from
  the chart's node-exporter and container metrics from kubelet cAdvisor.
- Live verification (`scripts/verify-stack-observability.sh`) and load evidence
  (`scripts/evidence-stack-observability.py`) need a live Talos cluster with
  the Graphite stack deployed; they cannot run without Docker/Talos tooling.

## Verification Boundaries

- Readiness is verified by `scripts/verify-local.sh` against the live Kubernetes API.
- Docker `emptyDir` storage means metrics/logs are diagnostic only during a session; do not treat them as durable.
- The repository ships manifests and scripts for the local demo only; any HA, persistent-storage, TLS, authentication, backup, or multi-node requirements need separate design and validation.
