# Talos GitOps loop (opt-in Argo CD)

Opt-in GitOps layer for the local Talos demo cluster (`BRO-194` / G2). The
existing Podman/Docker Compose deployment in `graphite-rs-stack` stays the
default and is unchanged; this path adds Argo CD and an app-of-apps loop for
local demos. Prometheus-only metrics (no Mimir).

Full operator guide (bootstrap, port-forward access, sync-wave order,
acceptance proof, teardown): [`docs/GITOPS.md`](../../docs/GITOPS.md).

## Layout

```
infrastructure/gitops/
├── argocd/values.yaml              # pinned Argo CD Helm chart values (chart 10.20.12 -> Argo CD v3.6.6)
├── root-app.yaml                   # root Application (app-of-apps); applied once by scripts/bootstrap-argocd.sh
└── cluster/                        # synced by root from `main` (plain directory app)
    ├── gitops-sync-proof-configmap.yaml   # wave -2: proof marker ConfigMap in argocd namespace
    ├── platform-project.yaml              # wave -1: AppProject `platform`
    ├── graphite-project.yaml              # wave -1: AppProject `graphite`
    ├── platform-observability-app.yaml    # wave  0: Application `platform-observability`
    └── graphite-stack-app.yaml            # wave  1: Application `graphite-stack`
```

Scripts (repository root `scripts/`):

| Script | Purpose |
| --- | --- |
| `scripts/bootstrap-argocd.sh` | Idempotent install of pinned Argo CD + apply of the root Application |
| `scripts/verify-gitops.sh` | Read-mostly checks: Argo CD workloads, config, AppProjects, root + child Applications, proof ConfigMap |
| `scripts/prove-gitops-sync.sh` | Acceptance proof: commit/push a marker to `main`, wait for auto-sync, revert, verify revert syncs (`--check-self-heal` also proves self-heal) |

## Cross-repo contract

| Application | Project | Repository | Revision | Path | Destination namespace |
| --- | --- | --- | --- | --- | --- |
| `platform-observability` | `platform` | `zerosoul13/talos-observability-stack` | `main` | `infrastructure/observability` (excluding `*-values.yaml`) | `monitoring` |
| `graphite-stack` | `graphite` | `zerosoul13/graphite-rs-stack` | `main` | `deploy/k8s/overlays/local` | `graphite` |

Both child Applications use automated sync with `prune: true` and
`selfHeal: true`. Image digest updates committed to
`deploy/k8s/overlays/local/images.env` on `main` (G3) are consumed by the local
overlay's ConfigMap/replacements; G4's manifests expect a pre-created
`graphite-secrets` Secret in `graphite`. The
platform Application includes the three `Alloy` CRs, so run the default Talos
bootstrap (`make bootstrap`) before the GitOps bootstrap to have the Alloy
operator CRDs installed.

## Quick commands

```bash
make bootstrap           # existing default Talos cluster + observability + Alloy
make gitops-bootstrap    # opt-in Argo CD + root app-of-apps
make argocd-port-forward # http://localhost:8080 (admin / argocd-initial-admin-secret)
make gitops-verify
make gitops-prove        # intentionally pushes and reverts a marker commit on main
```
