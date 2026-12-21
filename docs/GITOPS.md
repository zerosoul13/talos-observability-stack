# GitOps with Argo CD on the local Talos cluster (opt-in)

This guide covers the **opt-in** Argo CD GitOps loop added for BRO-194 (G2).
It is an additional local-demo option, not a replacement:

- The Podman/Docker Compose deployment in `zerosoul13/graphite-rs-stack` stays
  the default and is unchanged.
- The default Talos path in this repository (`make bootstrap`) stays valid and
  unchanged.
- Metrics remain Prometheus-only (no Mimir).
- No drop-in or proof-capability statuses change under this workstream.

> **Local demo only.** Argo CD is installed with a ClusterIP service, plain
> HTTP, no ingress/TLS, no SSO, and single replicas, matching the local demo
> limits in [LOCAL_DEMO_LIMITS.md](LOCAL_DEMO_LIMITS.md).

## What gets installed

| Item | Pinned value | Where |
| --- | --- | --- |
| Argo CD Helm chart | `argo-cd` `10.20.12` (ships Argo CD `v3.6.6`) from `https://argoproj.github.io/argo-helm` | `infrastructure/gitops/argocd/values.yaml`, `scripts/bootstrap-argocd.sh` |
| Namespace | `argocd` | chart install |
| Reconciliation poll | `timeout.reconciliation: 30s`, `timeout.reconciliation.jitter: 10s` | `values.yaml` (`argocd-cm`) |
| Server HTTP | `server.insecure: "true"` so `kubectl port-forward` is plain HTTP | `values.yaml` (`argocd-cmd-params-cm`) |
| Optional controllers | Dex disabled, notifications disabled | `values.yaml` |
| Root Application | `root` in `argocd` namespace, app-of-apps | `infrastructure/gitops/root-app.yaml` |

## Repository layout

```
infrastructure/gitops/
├── argocd/values.yaml              # Helm values for the pinned chart
├── root-app.yaml                   # root app-of-apps (applied once by bootstrap)
└── cluster/                        # root Application's source path on `main`
    ├── gitops-sync-proof-configmap.yaml   # sync wave -2
    ├── platform-project.yaml              # sync wave -1
    ├── graphite-project.yaml              # sync wave -1
    ├── platform-observability-app.yaml    # sync wave  0
    └── graphite-stack-app.yaml            # sync wave  1
```

The root Application watches `infrastructure/gitops/cluster` on `main` with
automated sync, `prune: true`, and `selfHeal: true`. Sync waves order the
rollout:

| Wave | Resource | Effect |
| --- | --- | --- |
| `-2` | ConfigMap `argocd/gitops-sync-proof` | Non-disruptive target for the auto-sync proof |
| `-1` | AppProjects `platform`, `graphite` | Projects exist before any Application references them |
| `0` | Application `platform-observability` | Platform observability stack from `infrastructure/observability` |
| `1` | Application `graphite-stack` | Opt-in Graphite stack from `graphite-rs-stack` |

### AppProjects

| Project | Allowed source repo | Destination namespace | Cluster-scoped allowlist |
| --- | --- | --- | --- |
| `platform` | `zerosoul13/talos-observability-stack` | `monitoring` | `ClusterRole`, `ClusterRoleBinding` (`rbac.authorization.k8s.io`) |
| `graphite` | `zerosoul13/graphite-rs-stack` | `graphite` | `Namespace` (`""`), `ClusterRole`, `ClusterRoleBinding` |

Both projects allow all namespaced resources (`group: "*"`, `kind: "*"`) inside
their single destination namespace and nothing else.

### Child Applications

| Application | Project | Repo / revision | Path | Destination | Notes |
| --- | --- | --- | --- | --- | --- |
| `platform-observability` | `platform` | `zerosoul13/talos-observability-stack` @ `main` | `infrastructure/observability` | `monitoring` | `directory.exclude: "*-values.yaml"` skips the Helm values files; includes Prometheus/Loki/Grafana manifests and the three `Alloy` CRs |
| `graphite-stack` | `graphite` | `zerosoul13/graphite-rs-stack` @ `main` | `deploy/k8s/overlays/local` | `graphite` | Opt-in G4 GitOps overlay (six stack workloads; stack-local Prometheus/Grafana removed per G5); G3 `images.env` digests are injected via ConfigMap `gitops-images` + Kustomize replacements |

Both child Applications enable automated sync with `prune: true` and
`selfHeal: true`, plus `CreateNamespace=true`.

**Prerequisite for `platform-observability`:** run the default Talos bootstrap
(`make bootstrap`) first. It installs the Grafana Alloy operator and its CRDs;
the platform Application also manages the three `Alloy` custom resources in
`infrastructure/observability`. The manifest directory itself has no CRDs.

**Prerequisites for `graphite-stack` being Healthy:**

- The `graphite-rs-stack` path `deploy/k8s/overlays/local`
  (`deploy/k8s/overlays/local/kustomization.yaml`, G4 packaging BRO-196) must
  exist on `main`, and G3 (BRO-195) digest updates must be committed to
  `deploy/k8s/overlays/local/images.env`.
- G4's manifests reference a `graphite-secrets` Secret in namespace
  `graphite`. Pre-create it from the stack's local secrets flow (see
  `graphite-rs-stack/docs/k8s.md`) before expecting the Graphite pods to start;
  Argo CD does not render or create that Secret. The platform Grafana
  ClickHouse panels also use `monitoring/clickhouse-grafana` (G4
  `make k8s-observability-secret`).

Until these are in place, `platform-observability` and the root proof ConfigMap
still sync, but the root Application reports the Graphite child as unhealthy or
out of sync.

## Prerequisites

On the host with the Talos cluster and kubeconfig (the existing default path):

- `docker`, `talosctl`, `kubectl`, `helm`, `jq` (see the main README)
- `git` with push access to `zerosoul13/talos-observability-stack` for the
  auto-sync proof (the proof intentionally pushes to `main`)
- The default Talos stack already bootstrapped and verified:

```bash
make bootstrap      # cluster + Prometheus/Loki/Grafana + Alloy
make verify
```

## Bootstrap (opt-in)

```bash
make gitops-bootstrap
# equivalent: ./scripts/bootstrap-argocd.sh
```

The script is idempotent (`helm upgrade --install` + `kubectl apply`). It:

1. verifies `helm`, `kubectl`, and a reachable cluster;
2. registers the `argoproj` Helm repo and installs chart `10.20.12` with
   `infrastructure/gitops/argocd/values.yaml` (pinned, `--atomic --wait`);
3. waits for the `applications.argoproj.io` and `appprojects.argoproj.io` CRDs
   and the Argo CD server/repo-server/application-controller rollouts;
4. applies `infrastructure/gitops/root-app.yaml` to the cluster.

The root Application reconciles on its own; allow roughly 30–40 seconds for
the first sync (30s poll plus jitter).

To validate a feature branch before merging `main`, set
`GITOPS_TARGET_REVISION=<branch>` on both bootstrap and proof:

```bash
GITOPS_TARGET_REVISION=bro-194-g2-argocd-gitops ./scripts/bootstrap-argocd.sh
```

The script rewrites only `targetRevision` in the applied copy; the file in Git
stays `main`. Remember to re-run with the default (`main`) after merge.

## Port-forward access

Argo CD is exposed through a ClusterIP service and plain HTTP for the local
demo.

```bash
make argocd-port-forward
# or:
kubectl -n argocd port-forward svc/argocd-server 8080:80
```

Then open <http://localhost:8080>. Username: `admin`.

Initial admin password:

```bash
kubectl -n argocd get secret argocd-initial-admin-secret \
  -o jsonpath='{.data.password}' | base64 -d; echo
```

Optional `argocd` CLI login (if installed):

```bash
argocd login localhost:8080 --plaintext --insecure \
  --username admin \
  --password "$(kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d)"
```

Existing platform access is unchanged: Grafana via
`kubectl -n monitoring port-forward svc/grafana 3000:3000`
(`make grafana-dashboard`), Prometheus via
`kubectl -n monitoring port-forward svc/prometheus 9090:9090`
(`make prometheus-ui`).

## Verify

```bash
make gitops-verify
# equivalent: ./scripts/verify-gitops.sh
```

The script checks Argo CD workloads, the pinned config (`timeout.reconciliation=30s`,
`server.insecure=true`), both AppProjects, the root and child Applications
(automated prune+selfHeal enabled; Synced/Healthy), and the proof ConfigMap,
then prints the port-forward commands. It exits non-zero on any failed check.

Useful ad-hoc commands:

```bash
kubectl -n argocd get applications.argoproj.io,appprojects.argoproj.io -o wide
kubectl -n argocd get application root -o jsonpath='{.status.sync.status} {.status.health.status}{"\n"}'
kubectl -n argocd get events --sort-by=.lastTimestamp | tail -20
```

## Acceptance proof: a Git change auto-syncs into the cluster

`scripts/prove-gitops-sync.sh` proves the acceptance criterion end to end. It
deliberately commits and pushes to `main`:

1. verifies a clean checkout on the tracked branch (`main`) and fast-forwards it;
2. reads the current `data.marker` in
   `infrastructure/gitops/cluster/gitops-sync-proof-configmap.yaml` and confirms
   the live ConfigMap matches it;
3. edits only that marker to a unique value, commits, and pushes to `main`;
4. polls `kubectl -n argocd get configmap gitops-sync-proof -o jsonpath='{.data.marker}'`
   until the new value appears (timeout `PROOF_TIMEOUT_SECONDS`, default 240s);
5. pushes a `git revert` commit and waits until the old marker is restored;
6. prints elapsed seconds, the commit SHAs, and the root Application status.

```bash
make gitops-prove
# equivalent: ./scripts/prove-gitops-sync.sh
```

To also prove self-heal (delete the ConfigMap and wait for Argo CD to recreate
it with the same marker):

```bash
make gitops-prove-self-heal
# equivalent: ./scripts/prove-gitops-sync.sh --check-self-heal
```

Capture the exact commands and output for sign-off, for example:

```bash
./scripts/verify-gitops.sh 2>&1 | tee reports/gitops-verify.log
./scripts/prove-gitops-sync.sh --check-self-heal 2>&1 | tee reports/gitops-sync-proof.log
```

Expected proof lines include:

- `AUTO-SYNC PROVEN: ConfigMap argocd/gitops-sync-proof data.marker='proof-...' observed <N>s after push (commit <sha>).`
- `SELF-HEAL PROVEN: ConfigMap recreated with marker 'proof-...' <N>s after deletion.` (with `--check-self-heal`)
- `REVERT SYNC PROVEN: marker restored to 'initial' <N>s after pushing revert <sha>.`
- `PASS: Git change auto-synced into the cluster and the revert auto-synced back.`

`--no-revert` leaves the proof commit on `main`; revert it manually as printed
by the script.

## Teardown

Remove just the Argo CD layer while leaving workloads alone. Argo CD's
`resources-finalizer.argocd.argoproj.io` deletes managed resources when an
Application is deleted, so strip the finalizers first and then delete the
Application objects:

```bash
for app in platform-observability graphite-stack root; do
  kubectl -n argocd patch application "${app}" --type=merge \
    -p '{"metadata":{"finalizers":null}}'
done
kubectl -n argocd delete application platform-observability graphite-stack root --ignore-not-found
kubectl -n argocd delete appproject platform graphite --ignore-not-found
helm uninstall argocd -n argocd
```

Full teardown deletes the child Applications normally (their finalizer cascades
to the managed namespaced resources, including `monitoring` observability and
the `graphite` stack namespace) before removing Argo CD:

```bash
kubectl -n argocd delete application root
kubectl -n argocd delete appproject platform graphite
helm uninstall argocd -n argocd
```

The default cluster/observability teardown remains `make destroy-observability`
and `make destroy-infra`.

## Status and scope notes

- **Implemented in this repository:** pinned Argo CD bootstrap, root app-of-apps
  with automated sync/prune/self-heal and sync waves, `platform` and `graphite`
  AppProjects, child Applications, port-forward docs, verification and
  auto-sync proof scripts.
- **Verified without a cluster:** manifest/values rendering, schema validation,
  and bash script lint/mocks (see the BRO-194 report for exact commands).
- **Unproven in the agent sandbox:** live Argo CD install and the
  cluster-side auto-sync proof require the host/cluster execution path
  (Docker + `talosctl` + `kubectl`); run the proof above on the host and attach
  output. The Graphite child Application additionally depends on G4
  (`deploy/k8s/overlays/local` in `graphite-rs-stack`) and the pre-created
  `graphite-secrets` Secret in `graphite`.
