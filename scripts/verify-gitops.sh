#!/usr/bin/env bash
#
# Read-mostly verification for the local Argo CD GitOps loop (BRO-194 / G2).
# Checks the pinned Argo CD install, both AppProjects, the root app-of-apps and
# its two child Applications (platform-observability, graphite-stack), and the
# sync-proof ConfigMap. Exits non-zero when any check fails.
#
# See docs/GITOPS.md.

set -euo pipefail

GREEN='\033[0;32m'
YELLOW='\033[1;33m'
RED='\033[0;31m'
BLUE='\033[0;34m'
NC='\033[0m'

ARGOCD_NAMESPACE="argocd"
FAILURES=0

log_info() { echo -e "${GREEN}[INFO]${NC} $1"; }
log_warn() { echo -e "${YELLOW}[WARN]${NC} $1"; }
log_error() { echo -e "${RED}[FAIL]${NC} $1"; }
log_pass() { echo -e "${GREEN}[PASS]${NC} $1"; }
log_step() {
    echo -e "\n${BLUE}===================================================${NC}"
    echo -e "${BLUE}$1${NC}"
    echo -e "${BLUE}===================================================${NC}\n"
}

for arg in "$@"; do
    case "${arg}" in
        -h|--help)
            echo "Usage: $0 [--help]"
            echo "Verifies the local Argo CD install, AppProjects, root app-of-apps, child apps, and sync-proof ConfigMap."
            exit 0
            ;;
        *)
            log_error "Unknown option: ${arg} (use --help)"
            exit 1
            ;;
    esac
done

fail() {
    log_error "$1"
    FAILURES=$((FAILURES + 1))
}

for cmd in kubectl jq; do
    if ! command -v "${cmd}" >/dev/null 2>&1; then
        log_error "${cmd} is not installed."
        exit 1
    fi
done

if ! kubectl cluster-info >/dev/null 2>&1; then
    log_error "Kubernetes API is not reachable with the current kubeconfig."
    exit 1
fi

jsonpath() {
    # Run a kubectl jsonpath query; prints empty string on missing object.
    kubectl -n "${ARGOCD_NAMESPACE}" get "$1" "$2" -o jsonpath="$3" 2>/dev/null || true
}

log_step "1/6 Argo CD namespace and workloads"
if kubectl -n "${ARGOCD_NAMESPACE}" get namespace "${ARGOCD_NAMESPACE}" >/dev/null 2>&1; then
    log_pass "namespace/${ARGOCD_NAMESPACE} exists"
else
    fail "namespace/${ARGOCD_NAMESPACE} is missing (run make gitops-bootstrap)"
fi

if kubectl -n "${ARGOCD_NAMESPACE}" wait --for=condition=Available deployment/argocd-server --timeout=120s >/dev/null 2>&1; then
    log_pass "deployment/argocd-server is Available"
else
    fail "deployment/argocd-server is not Available"
fi
if kubectl -n "${ARGOCD_NAMESPACE}" wait --for=condition=Available deployment/argocd-repo-server --timeout=120s >/dev/null 2>&1; then
    log_pass "deployment/argocd-repo-server is Available"
else
    fail "deployment/argocd-repo-server is not Available"
fi
if kubectl -n "${ARGOCD_NAMESPACE}" get statefulset argocd-application-controller >/dev/null 2>&1; then
    if kubectl -n "${ARGOCD_NAMESPACE}" rollout status statefulset/argocd-application-controller --timeout=120s >/dev/null 2>&1; then
        log_pass "statefulset/argocd-application-controller is ready"
    else
        fail "statefulset/argocd-application-controller is not ready"
    fi
else
    if kubectl -n "${ARGOCD_NAMESPACE}" rollout status deployment/argocd-application-controller --timeout=120s >/dev/null 2>&1; then
        log_pass "deployment/argocd-application-controller is ready"
    else
        fail "deployment/argocd-application-controller is not ready"
    fi
fi

images="$(jsonpath deployment argocd-server '{.spec.template.spec.containers[*].image}')"
if [ -n "${images}" ]; then
    log_info "argocd-server image(s): ${images}"
fi

log_step "2/6 Pinned local-demo Argo CD configuration"
reconcile_timeout="$(jsonpath configmap argocd-cm '{.data.timeout\.reconciliation}')"
if [ "${reconcile_timeout}" = "30s" ]; then
    log_pass "argocd-cm timeout.reconciliation=${reconcile_timeout}"
else
    fail "argocd-cm timeout.reconciliation='${reconcile_timeout}' (expected '30s')"
fi
server_insecure="$(jsonpath configmap argocd-cmd-params-cm '{.data.server\.insecure}')"
if [ "${server_insecure}" = "true" ]; then
    log_pass "argocd-cmd-params-cm server.insecure=${server_insecure} (HTTP port-forward on 8080)"
else
    fail "argocd-cmd-params-cm server.insecure='${server_insecure}' (expected 'true')"
fi

log_step "3/6 AppProjects"
for project in platform graphite; do
    if kubectl -n "${ARGOCD_NAMESPACE}" get appproject "${project}" >/dev/null 2>&1; then
        repos="$(jsonpath appproject "${project}" '{.spec.sourceRepos}')"
        log_pass "AppProject/${project} exists; sourceRepos=${repos}"
    else
        fail "AppProject/${project} is missing"
    fi
done

check_application() {
    local name=$1
    local expected_project=$2
    local json
    if ! kubectl -n "${ARGOCD_NAMESPACE}" get application "${name}" >/dev/null 2>&1; then
        fail "Application/${name} is missing"
        return
    fi
    json="$(kubectl -n "${ARGOCD_NAMESPACE}" get application "${name}" -o json)"
    local project sync_status health_status revision
    project="$(printf '%s' "${json}" | jq -r '.spec.project')"
    sync_status="$(printf '%s' "${json}" | jq -r '.status.sync.status // "Unknown"')"
    health_status="$(printf '%s' "${json}" | jq -r '.status.health.status // "Unknown"')"
    revision="$(printf '%s' "${json}" | jq -r '.status.sync.revision // "unknown"')"
    if [ "${project}" != "${expected_project}" ]; then
        fail "Application/${name} project='${project}' (expected '${expected_project}')"
    fi
    if printf '%s' "${json}" | jq -e '.spec.syncPolicy.automated.prune == true and .spec.syncPolicy.automated.selfHeal == true' >/dev/null; then
        log_pass "Application/${name} automated prune+selfHeal enabled"
    else
        fail "Application/${name} does not enable automated prune+selfHeal"
    fi
    if [ "${sync_status}" = "Synced" ] && [ "${health_status}" = "Healthy" ]; then
        log_pass "Application/${name} Synced/Healthy (revision ${revision})"
    else
        fail "Application/${name} status sync=${sync_status} health=${health_status} revision=${revision}"
    fi
}

log_step "4/6 Root app-of-apps"
check_application root default
root_sync_wave_count="$(kubectl -n "${ARGOCD_NAMESPACE}" get application root -o json 2>/dev/null | jq -r '[.status.resources[]? | select(.kind == "Application" or .kind == "AppProject" or .kind == "ConfigMap")] | length' || echo 0)"
log_info "root managed resources of interest visible in status.resources: ${root_sync_wave_count}"

log_step "5/6 Child Applications"
check_application platform-observability platform
check_application graphite-stack graphite
if kubectl get namespace graphite >/dev/null 2>&1; then
    if kubectl -n graphite get secret graphite-secrets >/dev/null 2>&1; then
        log_pass "namespace/graphite and prerequisite secret/graphite-secrets exist"
    else
        fail "secret/graphite/graphite-secrets is missing (pre-create it per graphite-rs-stack docs/k8s.md; Graphite pods reference it via secretKeyRef)"
    fi
else
    fail "namespace/graphite is missing (graphite-stack Application should create it)"
fi

log_step "6/6 Sync-proof ConfigMap"
marker="$(jsonpath configmap gitops-sync-proof '{.data.marker}')"
if [ -n "${marker}" ]; then
    log_pass "ConfigMap/${ARGOCD_NAMESPACE}/gitops-sync-proof marker='${marker}'"
else
    fail "ConfigMap/${ARGOCD_NAMESPACE}/gitops-sync-proof is missing or has no data.marker"
fi

echo
if [ "${FAILURES}" -gt 0 ]; then
    echo -e "${RED}Verification failed: ${FAILURES} check(s) failed.${NC}"
    exit 1
fi

echo -e "${GREEN}GitOps verification passed.${NC}"
echo
log_info "Argo CD UI:"
echo "  kubectl -n ${ARGOCD_NAMESPACE} port-forward svc/argocd-server 8080:80"
echo "  open http://localhost:8080  (username: admin)"
echo "  kubectl -n ${ARGOCD_NAMESPACE} get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d; echo"
echo
log_info "Prove Git-change auto-sync: ./scripts/prove-gitops-sync.sh"
