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
| Resources | Each Talos node container is created with 8192 MiB RAM and 4.0 CPUs by default (`TALOS_MEMORY`, `TALOS_MEMORY_WORKERS`, `TALOS_CPUS`, `TALOS_CPUS_WORKERS` override; sizing applies at creation only). Allow at least 16GB RAM and 8 CPU cores in Docker/WSL2 for both nodes plus the observability and application stacks. Talos nodes run as Docker containers and Kubernetes advertises the host's memory rather than the Docker cap, so undersized node containers cause probe timeouts and stalled pods. |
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
  memory=16GB
  processors=8
  ```

  Restart WSL (`wsl --shutdown` from Windows) after changing `.wslconfig`.
  The default node sizes (8192 MiB / 4.0 CPUs each) need this much headroom; on
  a smaller host lower `TALOS_MEMORY`/`TALOS_MEMORY_WORKERS` and
  `TALOS_CPUS`/`TALOS_CPUS_WORKERS`, but keep at least 8 GiB on the worker.
- The Docker provisioner maps the Kubernetes API (`6443/tcp`) and Talos API (`50000/tcp`) to localhost ports chosen at cluster creation time; inspect the running containers (`docker ps` / `docker port talos-local-controlplane-1 <port>/tcp`) for the actual mapped ports rather than assuming fixed `6443`/`50000`. On WSL2 with Docker Desktop the control-plane bridge IP (`10.5.0.2:6443`) may not be routable from the distro, so `make kubeconfig` verifies the API via `/readyz` and falls back to rewriting the kubeconfig server to the Docker-published `https://127.0.0.1:<mapped-6443>` endpoint; if neither endpoint answers it prints container status/health diagnostics and exits non-zero.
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
2. `scripts/deploy-talos-native.sh` — detects cluster state from matching Docker containers (or a non-empty `NODES` table from `talosctl cluster show`); creates the `talos-local` cluster with explicit node sizing (`talosctl cluster create --kubernetes-version 1.31.1 --workers 1 --controlplanes 1 --memory 8192 --memory-workers 8192 --cpus 4.0 --cpus-workers 4.0 --wait`, overridable with `TALOS_MEMORY`, `TALOS_MEMORY_WORKERS`, `TALOS_CPUS`, `TALOS_CPUS_WORKERS`); reuses an existing cluster only when its API answers a health check (and warns if its node containers are smaller than 8192 MiB), and destroys/recreates it when containers exist but the API is unreachable; skips the kubeconfig re-export when context `admin@talos-local` already reaches the API, otherwise exports it with the control-plane `--nodes` IP and the container-mapped `--endpoints` URL (retrying transient failures), selects context `admin@talos-local`, verifies API reachability with a fallback to the Docker-published `127.0.0.1:<mapped-6443>` endpoint when the control-plane node IP is not routable (e.g. WSL2/Docker Desktop), and waits for nodes to be Ready.
3. `scripts/deploy-observability.sh` — applies the `monitoring` namespace and Prometheus/Loki/Grafana manifests, installs/upgrades the Alloy operator chart with `helm upgrade --install`, waits for pods and Alloy custom resources, and applies the three self-monitoring Alloy collectors.
4. `scripts/verify-local.sh` — checks node readiness, workload rollouts, absence of `:latest` platform images, Helm release, Alloy operator pod, and Alloy CR readiness.

### Idempotency expectations

Re-running `make bootstrap` is safe:

- Existing `talos-local` cluster is reused only when healthy (its API answers); stale or unreachable clusters are destroyed and recreated.
- Kubernetes manifests use `kubectl apply`; ready deployments are skipped.
- Alloy uses `helm upgrade --install` (same chart version and values file); Helm repository add is skipped when already present.
- Alloy self-monitoring resources are re-applied idempotently.
- `scripts/alloy-helm-install.sh` resolves `alloy-values.yaml` relative to its own location, so it works from any checkout directory and from any current working directory.

### Teardown

```bash
make destroy-observability   # removes stack resources (prompts unless --force)
make destroy-infra           # destroys the cluster (if present) and cleans stale kubeconfig/talosconfig entries
```

## Verification Boundaries

- Readiness is verified by `scripts/verify-local.sh` against the live Kubernetes API.
- Docker `emptyDir` storage means metrics/logs are diagnostic only during a session; do not treat them as durable.
- The repository ships manifests and scripts for the local demo only; any HA, persistent-storage, TLS, authentication, backup, or multi-node requirements need separate design and validation.
