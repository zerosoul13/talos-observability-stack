# Talos Grafana Alloy Platform

**A local-demo Grafana Alloy testing platform on Talos Linux with a self-monitoring observability stack.**

> **Local demo only:** this stack is an ephemeral single-node-class lab for exercising the Grafana Alloy Operator and a Prometheus/Loki/Grafana stack. It is not hardened or sized for production. See [Local demo limits](docs/LOCAL_DEMO_LIMITS.md) before relying on it.

## 🎯 What is This?

A complete, ready-to-go **Grafana Alloy** platform that allows you to test and explore Alloy's capabilities without complexity. Deploy a full observability stack in under 5 minutes and immediately see Alloy in action collecting metrics and logs from Prometheus, Loki, and Grafana **monitoring themselves**.

### Key Highlights

✅ **Grafana Alloy Operator** - Full CRD-based Alloy deployment and management  

✅ **Self-Monitoring Demo** - Custom Alloy collectors monitoring the observability stack itself  

✅ **Reproducible Local Cluster** - Talos Linux + Kubernetes v1.31.1 (1 controlplane + 1 worker in Docker)

✅ **Zero Complexity** - No ingress setup, no DNS hacks, just pure Alloy power  

✅ **5-Minute Setup** - From zero to full stack with self-monitoring

## 🚀 Quick Start

### Prerequisites

- **Docker Desktop or Docker Engine** (20.10+) — on WSL2, Docker Desktop WSL integration or Docker Engine inside WSL2
- **kubectl** (1.28+)
- **helm** (3.12+)
- **talosctl** - Install with: `curl -sL https://talos.dev/install | sh`
- **jq** (used by deployment readiness checks)
- **make** (optional; the scripts under `scripts/` can also be run directly)

**System Requirements (allocated to Docker/WSL2):**
- Minimum (with default node sizing): 16GB RAM, 8 CPU cores
- Recommended: 16GB+ RAM, 8+ CPU cores

`scripts/deploy-talos-native.sh` sizes each Talos node explicitly: 8192 MiB RAM and 4.0 CPUs for the control plane, and `TALOS_MEMORY_WORKERS` (default 8192 MiB) / `TALOS_CPUS_WORKERS` (default 4.0) for workers. Override with `TALOS_MEMORY`, `TALOS_MEMORY_WORKERS`, `TALOS_CPUS`, and `TALOS_CPUS_WORKERS`; node sizing only applies at cluster creation, so recreate an existing cluster (`make destroy-infra && make deploy-infra`) after changing it. Talos advertises the host's memory to Kubernetes rather than the Docker container cap, so the old 2 GiB `talosctl` defaults let the scheduler oversubscribe the single untainted worker and cause cluster-wide probe timeouts and stalled startups.

On WSL2, make sure `.wslconfig` grants enough memory/CPU (for example `memory=16GB` and `processors=8`, or lower `TALOS_MEMORY`/`TALOS_CPUS` on a smaller host, keeping at least 8 GiB for the worker running the platform and Graphite stacks) and that the Docker daemon is reachable from the WSL distro (`docker info`).

### Deploy in One Command (Idempotent)

```bash
# Check dependencies -> create/reuse Talos cluster -> deploy observability stack
# -> install Alloy operator + collectors -> verify readiness
make bootstrap
```

`make bootstrap` is safe to re-run: an existing healthy `talos-local` cluster is reused (stale or unreachable clusters are recreated), Kubernetes manifests are applied idempotently, and the Helm release is installed or upgraded with `helm upgrade --install`. The individual steps remain available:

```bash
make check-deps             # Verify host tools and Docker daemon
make deploy-infra           # Create or reuse the Talos cluster (3-5 minutes first time)
make deploy-observability   # Deploy Prometheus, Loki, Grafana, and Grafana Alloy
make verify                 # Check nodes, workloads, pinned images, and Alloy CR readiness
```

### Pinned Platform Images

| Component | Image | Where |
|-----------|-------|-------|
| Prometheus | `prom/prometheus:v3.17.0` | `infrastructure/observability/prometheus-deployment.yaml` |
| Loki | `grafana/loki:3.7.11` | `infrastructure/observability/loki-deployment.yaml` |
| Grafana | `grafana/grafana:13.3.3` | `infrastructure/observability/grafana-deployment.yaml` |
| Alloy / k8s-monitoring chart | `k8s-monitoring` `3.5.5` (includes `alloy-operator` `0.3.11` and chart-pinned images) | `infrastructure/observability/alloy-helm-install.sh` |

### Access Your Stack

```bash
# Open Grafana Dashboard
make grafana-dashboard
# Navigate to http://localhost:3000
# Login: admin / admin

# Open Prometheus UI
make prometheus-ui
# Navigate to http://localhost:9090
```

That's it! You now have a complete Alloy platform with self-monitoring running.

### Local Demo Limits

This cluster is intended for local demos and Alloy testing only: 1 controlplane + 1 worker, ephemeral `emptyDir` storage for Prometheus/Loki/Grafana (data is lost on pod restart), privileged PodSecurity in the `monitoring` namespace, default `admin / admin` credentials, no ingress/TLS, and no high availability. The full list, WSL2 notes, and teardown steps are in [docs/LOCAL_DEMO_LIMITS.md](docs/LOCAL_DEMO_LIMITS.md).

## 🎨 Architecture

### The Platform

```
┌─────────────────────────────────────────────────────────────┐
│                    Talos Kubernetes Cluster                 │
│                     (Native Docker Mode)                     │
└─────────────────────────────────────────────────────────────┘
                              │
                              ▼
┌─────────────────────────────────────────────────────────────┐
│                 Grafana Alloy Operator                       │
│          (Manages all Alloy Custom Resources)                │
└─────────────────────────────────────────────────────────────┘
                              │
        ┌─────────────────────┼─────────────────────┐
        ▼                     ▼                     ▼
┌──────────────┐    ┌──────────────┐    ┌──────────────┐
│ Alloy Metrics│    │ Alloy Logs   │    │Alloy Singleton│
│ (StatefulSet)│    │ (DaemonSet)  │    │ (Deployment) │
└──────────────┘    └──────────────┘    └──────────────┘
        │                     │                     │
        └─────────────────────┼─────────────────────┘
                              ▼
┌─────────────────────────────────────────────────────────────┐
│              Custom Alloy Self-Monitoring                    │
│  • prometheus-observability (scrapes Prometheus)             │
│  • loki-exporter (scrapes Loki)                             │
│  • grafana-exporter (scrapes Grafana)                       │
│                                                              │
│  All metrics labeled as "integrations/unix"                  │
└─────────────────────────────────────────────────────────────┘
                              │
        ┌─────────────────────┼─────────────────────┐
        ▼                     ▼                     ▼
┌──────────────┐    ┌──────────────┐    ┌──────────────┐
│  Prometheus  │    │     Loki     │    │   Grafana    │
│   (Metrics)  │    │    (Logs)    │    │ (Dashboards) │
└──────────────┘    └──────────────┘    └──────────────┘
```

### Alloy Components Deployed

| Component | Type | Purpose |
|-----------|------|---------|
| **Alloy Operator** | Deployment | Manages Alloy CRs and lifecycle |
| **Alloy Metrics** | StatefulSet | Collects cluster and pod metrics |
| **Alloy Logs** | DaemonSet | Collects logs from all nodes |
| **Alloy Singleton** | Deployment | Handles cluster-wide events |
| **Alloy Node Exporter** | DaemonSet | Node-level system metrics |
| **Kube State Metrics** | Deployment | Kubernetes object metrics |

### Custom Self-Monitoring Alloy Collectors

Three custom Alloy instances demonstrate advanced Alloy configuration:

#### 1. Prometheus Self-Monitoring
```yaml
# File: infrastructure/observability/prometheus-observability.yaml
apiVersion: collectors.grafana.com/v1alpha1
kind: Alloy
metadata:
  name: prometheus-observability
spec:
  alloy:
    configMap:
      content: |-
        # Discovers Prometheus pods
        # Scrapes /metrics endpoint
        # Relabels to job="integrations/unix"
        # Sends to Prometheus remote_write
```

#### 2. Loki Self-Monitoring
```yaml
# File: infrastructure/observability/loki-observability.yaml
apiVersion: collectors.grafana.com/v1alpha1
kind: Alloy
metadata:
  name: loki-exporter
spec:
  alloy:
    configMap:
      content: |-
        # Discovers Loki pods
        # Scrapes /metrics endpoint
        # Relabels to job="integrations/unix"
        # Sends to Prometheus remote_write
```

#### 3. Grafana Self-Monitoring
```yaml
# File: infrastructure/observability/grafana-observability.yaml
apiVersion: collectors.grafana.com/v1alpha1
kind: Alloy
metadata:
  name: grafana-exporter
spec:
  alloy:
    configMap:
      content: |-
        # Discovers Grafana pods
        # Scrapes /metrics endpoint
        # Relabels to job="integrations/unix"
        # Sends to Prometheus remote_write
```

## 📊 Exploring Alloy in Action

### View All Alloy Instances

```bash
# See all Alloy custom resources
kubectl get alloys -n monitoring

# Expected output:
# NAME                       AGE
# alloy-logs                 5m
# alloy-metrics              5m
# alloy-singleton            5m
# grafana-exporter           3m
# loki-exporter              3m
# prometheus-observability   3m
```

### Check Self-Monitoring Metrics in Grafana

1. Open Grafana: `make grafana-dashboard`
2. Go to **Explore** → **Prometheus**
3. Query: `{job="integrations/unix"}`
4. See metrics from Prometheus, Loki, and Grafana!

### View Alloy Logs

```bash
# All Alloy instances
make logs-alloy

# Specific Alloy instance
kubectl logs -n monitoring -l app.kubernetes.io/name=alloy-metrics -f
```

### Inspect Alloy Configuration

```bash
# View Prometheus self-monitoring config
kubectl get alloy prometheus-observability -n monitoring -o yaml

# View the actual Alloy config
kubectl get alloy prometheus-observability -n monitoring \
  -o jsonpath='{.spec.alloy.configMap.content}'
```

## 🛠️ Common Commands

### Cluster Management
```bash
make bootstrap              # Idempotent clean-host flow (deps -> cluster -> stack -> verify)
make check-deps             # Check host tools and Docker daemon
make deploy-infra           # Create or reuse Talos cluster
make destroy-infra          # Destroy Talos cluster
make status                 # Show cluster status
make health                 # Check cluster health
make verify                 # Verify stack, pinned images, and Alloy readiness
make restart                # Destroy and redeploy cluster
```

### Observability Stack
```bash
make deploy-observability   # Deploy/refresh full stack + self-monitoring (idempotent)
make verify                 # Verify workloads, pinned images, and Alloy CRs
make destroy-observability  # Destroy observability stack
make monitoring-status      # Show all monitoring components
```

### Access Services
```bash
make grafana-dashboard      # Port-forward to Grafana (localhost:3000)
make prometheus-ui          # Port-forward to Prometheus (localhost:9090)
```

### View Logs
```bash
make logs-prometheus        # Prometheus logs
make logs-loki              # Loki logs
make logs-alloy             # All Alloy instances logs
```

### Kubernetes Queries
```bash
make nodes                  # List cluster nodes
make pods                   # List all pods
make services               # List all services
make events                 # Recent cluster events
```

## 📁 Project Structure

```
talos-observability-stack/
├── infrastructure/
│   └── observability/                    # All observability configs
│       ├── alloy-values.yaml             # Main Alloy Helm values
│       ├── alloy-helm-install.sh         # Alloy deployment script (path-safe)
│       ├── prometheus-*.yaml             # Prometheus manifests (pinned image)
│       ├── loki-*.yaml                   # Loki manifests (pinned image)
│       ├── grafana-*.yaml                # Grafana manifests (pinned image)
│       ├── prometheus-observability.yaml  # ⭐ Demo: Prometheus self-monitoring
│       ├── loki-observability.yaml        # ⭐ Demo: Loki self-monitoring
│       └── grafana-observability.yaml     # ⭐ Demo: Grafana self-monitoring
├── scripts/
│   ├── bootstrap-local.sh               # One-command idempotent clean-host bootstrap
│   ├── check-deps.sh                    # Host dependency checks
│   ├── deploy-talos-native.sh           # Cluster create/reuse
│   ├── destroy-talos-native.sh          # Cluster teardown
│   ├── deploy-observability.sh          # Stack + self-monitoring deployment
│   ├── verify-local.sh                  # Readiness/image verification
│   ├── destroy-observability.sh         # Stack teardown
│   └── status-talos.sh                  # Health checks
├── docs/                                # Documentation
│   ├── Architecture.md                  # System design
│   ├── Observability-Stack.md           # Monitoring details
│   ├── LOCAL_DEMO_LIMITS.md             # Local-demo constraints and teardown
│   ├── DEVELOPER_GUIDE.md               # Developer workflows
│   └── ProductRoadmap.md                # Future features
├── Makefile                             # Convenience commands
└── README.md                            # This file
```

## 🎓 Learning Alloy

This platform is perfect for learning and testing Grafana Alloy because:

### 1. See Real Alloy Configurations
All Alloy configs are in Kubernetes CRs you can inspect:
```bash
kubectl get alloys -n monitoring -o yaml
```

### 2. Experiment with Custom Collectors
The three self-monitoring collectors are templates you can modify:
- Edit the YAML files in `infrastructure/observability/`
- Apply changes: `kubectl apply -f <file>`
- See results immediately in Grafana

### 3. Understand Alloy Architecture
- **Operator Pattern**: See how Alloy Operator manages instances
- **DaemonSet**: Node-level collection with `alloy-logs`
- **StatefulSet**: Cluster metrics with `alloy-metrics`
- **Deployment**: Singleton tasks with `alloy-singleton`

### 4. Prometheus Remote Write
All custom collectors demonstrate Prometheus remote_write:
```
prometheus.remote_write "target" {
  endpoint {
    url = "http://prometheus.monitoring.svc.cluster.local:9090/api/v1/write"
  }
}
```

## 🔧 Customization

### Add Your Own Alloy Collector

Create a new Alloy CR:

```yaml
# my-custom-collector.yaml
apiVersion: collectors.grafana.com/v1alpha1
kind: Alloy
metadata:
  name: my-collector
  namespace: monitoring
spec:
  alloy:
    configMap:
      content: |-
        discovery.kubernetes "my_targets" {
          role = "pod"
          selectors {
            role = "pod"
            label = "app=my-app"
          }
        }

        prometheus.scrape "my_app" {
          targets    = discovery.kubernetes.my_targets.targets
          forward_to = [prometheus.remote_write.prom.receiver]
        }

        prometheus.remote_write "prom" {
          endpoint {
            url = "http://prometheus.monitoring.svc.cluster.local:9090/api/v1/write"
          }
        }
```

Deploy it:
```bash
kubectl apply -f my-custom-collector.yaml
```

### Modify Alloy Configuration

Edit the main Alloy values:
```bash
vim infrastructure/observability/alloy-values.yaml
```

Redeploy:
```bash
make deploy-observability
```
This re-applies Kubernetes manifests and runs `helm upgrade --install` for Alloy, so no destructive teardown is required.

## 🐛 Troubleshooting

### Alloy Pods Not Running

```bash
# Check Alloy operator
kubectl get pods -n monitoring -l app.kubernetes.io/name=alloy-operator

# Check Alloy instances
kubectl get alloys -n monitoring

# View specific Alloy status
kubectl describe alloy alloy-metrics -n monitoring
```

### No Self-Monitoring Metrics

```bash
# Verify custom Alloy collectors exist
kubectl get alloys -n monitoring | grep -E "prometheus-observability|loki-exporter|grafana-exporter"

# Check collector logs
kubectl logs -n monitoring -l app.kubernetes.io/instance=prometheus-observability

# Verify Prometheus is receiving data
kubectl port-forward -n monitoring svc/prometheus 9090:9090
# Open http://localhost:9090
# Query: {job="integrations/unix"}
```

### Pods Stuck in Pending

```bash
# Check PodSecurity namespace labels
kubectl get namespace monitoring -o yaml | grep pod-security

# Should see: pod-security.kubernetes.io/enforce=privileged
# If not, the deployment script will fix this automatically
```

### Re-running or clean-host failures

```bash
# Safe to re-run: reuses the cluster and upgrades releases in place
make bootstrap

# If the cluster is unhealthy, recreate it, then re-run the stack
make destroy-infra
make bootstrap

# Full verification output (nodes, workloads, pinned images, Alloy CRs)
make verify
```

If `make check-deps` fails on WSL2, start Docker Desktop (with WSL integration enabled) or the Docker daemon inside WSL2, confirm `docker info` succeeds, and check `.wslconfig` has enough memory/CPU for Talos nodes. See [docs/LOCAL_DEMO_LIMITS.md](docs/LOCAL_DEMO_LIMITS.md).

### Kubernetes API unreachable (`dial tcp 10.5.0.2:6443: i/o timeout`) after a recreate

`talosctl kubeconfig` writes the control-plane node IP (`https://10.5.0.2:6443`)
as the API server. On WSL2 with Docker Desktop that bridge IP is often not
routable from the WSL distro, even when the cluster is healthy; the reachable
endpoint is the Docker-published localhost port (`docker port
talos-local-controlplane-1 6443/tcp`). `make kubeconfig` now verifies the API
with `/readyz` and falls back to that published endpoint (rewriting the
kubeconfig cluster server) instead of leaving a broken kubeconfig. If it still
fails, the cluster itself may be down or out of resources:

```bash
docker ps -a --filter name=talos-local
docker inspect --format '{{.Name}} memory={{.HostConfig.Memory}} nanocpus={{.HostConfig.NanoCpus}}' \
  talos-local-controlplane-1 talos-local-worker-1
docker stats --no-stream talos-local-controlplane-1 talos-local-worker-1
kubectl config current-context
kubectl config view --minify -o jsonpath='{.clusters[0].cluster.server}{"\n"}'
docker port talos-local-controlplane-1 6443/tcp
talosctl --context talos-local --nodes 10.5.0.2 health
```

- If the containers are missing, exited, or the host cannot give each node the
  configured 8192 MiB / 4 CPUs, recreate the cluster (`make destroy-infra &&
  make deploy-infra`, lowering `TALOS_MEMORY`/`TALOS_CPUS` or raising
  `.wslconfig` limits as needed) and confirm `make deploy-infra` reaches
  `Talos Cluster Ready!`.
- If the containers are up but the node IP times out, run `make kubeconfig`
  (on a revision with the published-endpoint fallback) and confirm
  `kubectl get nodes -o wide` works.
- `make status` now shows the actual published Kubernetes API and Talos API
  ports plus which kubeconfig server is configured.

## 📚 Documentation

- **[Architecture](docs/Architecture.md)** - System design and components
- **[Observability Stack](docs/Observability-Stack.md)** - Monitoring setup details
- **[Local Demo Limits](docs/LOCAL_DEMO_LIMITS.md)** - Ephemeral topology, pinned versions, WSL2 notes, teardown
- **[Developer Guide](docs/DEVELOPER_GUIDE.md)** - Development workflows
- **[Product Roadmap](docs/ProductRoadmap.md)** - Planned features

## 🎯 Use Cases

### For Grafana Alloy Users
- **Test Alloy configurations** in a safe local environment
- **Learn Alloy's CR-based deployment** model
- **Experiment with different collectors** (DaemonSet, StatefulSet, Deployment)
- **Understand Prometheus remote_write** integration

### For Platform Engineers
- **Evaluate Alloy** for production use
- **Test custom collectors** before production deployment
- **Prototype monitoring solutions** quickly
- **Validate Alloy Operator** behavior

### For Developers
- **Local Kubernetes development** with full observability
- **Test application metrics** collection
- **Debug log collection** issues
- **Validate Prometheus annotations**

## 🌟 What Makes This Special?

1. **Alloy-First Design**: Built specifically to showcase Grafana Alloy
2. **Self-Monitoring**: Observability stack monitors itself out-of-the-box
3. **Production-Ready**: Talos Linux provides a real Kubernetes environment
4. **Zero Complexity**: No ingress, no DNS, no external dependencies
5. **Educational**: Learn by exploring real Alloy configurations
6. **Fast Iteration**: Destroy and redeploy in under 3 minutes

## 🤝 Contributing

This is a learning and testing platform. Feel free to:
- Add more custom Alloy collectors
- Extend the self-monitoring capabilities
- Create additional dashboards
- Share your Alloy configurations

## 📝 License

MIT

## 🙏 Acknowledgments

Built with:
- [Grafana Alloy](https://grafana.com/docs/alloy/) - Unified observability collector
- [Talos Linux](https://www.talos.dev/) - Secure Kubernetes OS
- [Prometheus](https://prometheus.io/) - Metrics and monitoring
- [Loki](https://grafana.com/oss/loki/) - Log aggregation
- [Grafana](https://grafana.com/) - Observability visualization
- [Kubernetes](https://kubernetes.io/) - Container orchestration

---

**Ready to explore Grafana Alloy?**

```bash
make bootstrap
make grafana-dashboard
```

Happy monitoring! 🎉

## 🔁 GitOps with Argo CD (opt-in)

The local demo cluster can optionally run an Argo CD GitOps loop: pinned Argo CD
(chart `10.20.12` / Argo CD `v3.6.6`), a root app-of-apps with automated sync,
prune, self-heal, and sync waves, plus AppProjects for the platform and the
Graphite stack. It is an additional opt-in path — the default Talos bootstrap
and the Podman/Docker Compose deployment in `graphite-rs-stack` are unchanged.

```bash
make bootstrap            # existing default Talos cluster + observability + Alloy
make gitops-bootstrap     # opt-in: install pinned Argo CD + apply root app-of-apps
make argocd-port-forward  # UI at http://localhost:8080 (admin / argocd-initial-admin-secret)
make gitops-verify
make gitops-prove         # acceptance: pushes + reverts a marker on main and proves auto-sync
```

Argo CD UI access (local demo, plain HTTP):

```bash
kubectl -n argocd port-forward svc/argocd-server 8080:80
# open http://localhost:8080, username admin
kubectl -n argocd get secret argocd-initial-admin-secret \
  -o jsonpath='{.data.password}' | base64 -d; echo
```

See **[docs/GITOPS.md](docs/GITOPS.md)** for the repository layout, app
projects, sync-wave order, acceptance proof, and teardown. Manifest layout lives
in [`infrastructure/gitops/`](infrastructure/gitops/README.md).
