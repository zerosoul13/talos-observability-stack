#!/usr/bin/env bash
#
# Opt-in bootstrap for the local Argo CD GitOps loop (BRO-194 / G2).
#
# Installs a pinned Argo CD Helm chart into the `argocd` namespace and applies
# the root app-of-apps Application from infrastructure/gitops/root-app.yaml.
# Idempotent: safe to re-run (helm upgrade --install + kubectl apply).
#
# This is an additional, opt-in path for local demos. The default Podman/Docker
# Compose deployment in graphite-rs-stack is unchanged, and the existing Talos
# observability bootstrap (`make bootstrap`) is unchanged. See docs/GITOPS.md.

set -euo pipefail

GREEN='\033[0;32m'
YELLOW='\033[1;33m'
RED='\033[0;31m'
BLUE='\033[0;34m'
NC='\033[0m'

log_info() { echo -e "${GREEN}[INFO]${NC} $1"; }
log_warn() { echo -e "${YELLOW}[WARN]${NC} $1"; }
log_error() { echo -e "${RED}[ERROR]${NC} $1"; }
log_step() {
    echo -e "\n${BLUE}===================================================${NC}"
    echo -e "${BLUE}$1${NC}"
    echo -e "${BLUE}===================================================${NC}\n"
}

SCRIPT_DIR="$( cd "$( dirname "${BASH_SOURCE[0]}" )" && pwd )"
REPO_ROOT="$( cd "${SCRIPT_DIR}/.." && pwd )"
GITOPS_DIR="${REPO_ROOT}/infrastructure/gitops"

ARGOCD_NAMESPACE="argocd"
ARGOCD_RELEASE_NAME="${ARGOCD_RELEASE_NAME:-argocd}"
ARGOCD_HELM_REPO_NAME="${ARGOCD_HELM_REPO_NAME:-argoproj}"
ARGOCD_HELM_REPO_URL="${ARGOCD_HELM_REPO_URL:-https://argoproj.github.io/argo-helm}"
# Pinned chart version; see infrastructure/gitops/argocd/values.yaml.
ARGOCD_CHART_VERSION="${ARGOCD_CHART_VERSION:-10.20.12}"
ARGOCD_VALUES_FILE="${ARGOCD_VALUES_FILE:-${GITOPS_DIR}/argocd/values.yaml}"
GITOPS_ROOT_APP_FILE="${GITOPS_ROOT_APP_FILE:-${GITOPS_DIR}/root-app.yaml}"
# Root Application's targetRevision is `main` in Git. Set this env var to test
# a feature branch before merge; the script only rewrites that one field in
# the applied copy (the file in Git stays `main`).
GITOPS_TARGET_REVISION="${GITOPS_TARGET_REVISION:-main}"
ARGOCD_WAIT_TIMEOUT="${ARGOCD_WAIT_TIMEOUT:-10m}"

usage() {
    cat <<EOF
Usage: $0 [--help]

Opt-in local Argo CD install + root app-of-apps apply.

Environment overrides:
  ARGOCD_CHART_VERSION     Helm chart version to install (default: 10.20.12)
  ARGOCD_VALUES_FILE       Helm values file (default: infrastructure/gitops/argocd/values.yaml)
  GITOPS_ROOT_APP_FILE     Root Application manifest (default: infrastructure/gitops/root-app.yaml)
  GITOPS_TARGET_REVISION   Git revision the root app watches (default: main)
  ARGOCD_WAIT_TIMEOUT      Helm --wait timeout (default: 10m)

Prerequisites: a reachable Talos cluster kubeconfig, helm, kubectl.
Run the default Talos bootstrap + observability stack first ('make bootstrap')
so the Grafana Alloy operator and its CRDs exist before the platform
Application syncs the Alloy custom resources.

Access after bootstrap (local demo, plain HTTP):
  kubectl -n ${ARGOCD_NAMESPACE} port-forward svc/argocd-server 8080:80
  http://localhost:8080  (username: admin)
  kubectl -n ${ARGOCD_NAMESPACE} get secret argocd-initial-admin-secret \\
    -o jsonpath='{.data.password}' | base64 -d; echo
EOF
}

for arg in "$@"; do
    case "${arg}" in
        -h|--help)
            usage
            exit 0
            ;;
        *)
            log_error "Unknown option: ${arg} (use --help)"
            exit 1
            ;;
    esac
done

require_command() {
    local cmd=$1
    local hint=$2
    if ! command -v "${cmd}" >/dev/null 2>&1; then
        log_error "${cmd} is not installed. ${hint}"
        exit 1
    fi
}

log_step "Argo CD bootstrap (pinned chart ${ARGOCD_CHART_VERSION}, idempotent)"

require_command helm "Install Helm: https://helm.sh/docs/intro/install/"
require_command kubectl "Install kubectl: https://kubernetes.io/docs/tasks/tools/"

if ! kubectl cluster-info >/dev/null 2>&1; then
    log_error "Kubernetes API is not reachable with the current kubeconfig."
    log_info "Create/export the Talos cluster first, for example: make bootstrap (or make deploy-infra)."
    exit 1
fi

if [ ! -f "${ARGOCD_VALUES_FILE}" ]; then
    log_error "Argo CD values file not found: ${ARGOCD_VALUES_FILE}"
    exit 1
fi
if [ ! -f "${GITOPS_ROOT_APP_FILE}" ]; then
    log_error "Root Application manifest not found: ${GITOPS_ROOT_APP_FILE}"
    exit 1
fi

log_step "1/4 Installing/upgrading Argo CD (chart ${ARGOCD_HELM_REPO_NAME}/argo-cd ${ARGOCD_CHART_VERSION})"
if ! helm repo add "${ARGOCD_HELM_REPO_NAME}" "${ARGOCD_HELM_REPO_URL}" --force-update >/dev/null; then
    log_error "Failed to register the Helm repository ${ARGOCD_HELM_REPO_URL}"
    exit 1
fi
if ! helm repo update "${ARGOCD_HELM_REPO_NAME}" >/dev/null 2>&1; then
    log_warn "Targeted repo update failed; trying a full helm repo update..."
    helm repo update >/dev/null
fi

log_info "Using values file: ${ARGOCD_VALUES_FILE}"
helm upgrade --install "${ARGOCD_RELEASE_NAME}" "${ARGOCD_HELM_REPO_NAME}/argo-cd" \
    --namespace "${ARGOCD_NAMESPACE}" \
    --create-namespace \
    --version "${ARGOCD_CHART_VERSION}" \
    -f "${ARGOCD_VALUES_FILE}" \
    --atomic \
    --wait \
    --timeout "${ARGOCD_WAIT_TIMEOUT}"

log_step "2/4 Waiting for Argo CD CRDs and server"
for crd in applications.argoproj.io appprojects.argoproj.io; do
    log_info "Waiting for CRD ${crd} to be established..."
    kubectl wait --for=condition=Established "crd/${crd}" --timeout=120s
done
kubectl -n "${ARGOCD_NAMESPACE}" rollout status deployment/argocd-server --timeout=300s
kubectl -n "${ARGOCD_NAMESPACE}" rollout status deployment/argocd-repo-server --timeout=300s
if kubectl -n "${ARGOCD_NAMESPACE}" get statefulset argocd-application-controller >/dev/null 2>&1; then
    kubectl -n "${ARGOCD_NAMESPACE}" rollout status statefulset/argocd-application-controller --timeout=300s
else
    kubectl -n "${ARGOCD_NAMESPACE}" rollout status deployment/argocd-application-controller --timeout=300s
fi

log_step "3/4 Applying the root app-of-apps Application (revision: ${GITOPS_TARGET_REVISION})"
if [ "${GITOPS_TARGET_REVISION}" = "main" ]; then
    kubectl apply -f "${GITOPS_ROOT_APP_FILE}"
else
    log_info "Rewriting targetRevision to '${GITOPS_TARGET_REVISION}' in the applied copy only."
    sed "s|targetRevision: main|targetRevision: ${GITOPS_TARGET_REVISION}|" "${GITOPS_ROOT_APP_FILE}" | kubectl apply -f -
fi

log_step "4/4 Status"
kubectl -n "${ARGOCD_NAMESPACE}" get applications.argoproj.io,appprojects.argoproj.io -o wide || true

echo
log_info "Argo CD bootstrap complete."
log_info "Root app status (it reconciles from Git; allow up to ~30-40s for the first sync):"
echo "  kubectl -n ${ARGOCD_NAMESPACE} get application root -o wide"
echo
log_info "Argo CD UI via port-forward (local demo, plain HTTP):"
echo "  kubectl -n ${ARGOCD_NAMESPACE} port-forward svc/argocd-server 8080:80"
echo "  open http://localhost:8080   (username: admin)"
echo "  Initial admin password:"
echo "    kubectl -n ${ARGOCD_NAMESPACE} get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d; echo"
echo
log_info "Verify and prove auto-sync (see docs/GITOPS.md):"
echo "  ./scripts/verify-gitops.sh"
echo "  ./scripts/prove-gitops-sync.sh"
