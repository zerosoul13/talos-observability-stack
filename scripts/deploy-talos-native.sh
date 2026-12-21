#!/usr/bin/env bash

set -euo pipefail

# Colors
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
RED='\033[0;31m'
NC='\033[0m'

# Configuration (override with environment variables for a different local layout)
CLUSTER_NAME="${TALOS_CLUSTER_NAME:-talos-local}"
KUBERNETES_VERSION="${TALOS_KUBERNETES_VERSION:-1.31.1}"
WORKERS="${TALOS_WORKERS:-1}"
CONTROLPLANES="${TALOS_CONTROLPLANES:-1}"
WAIT_TIMEOUT="${TALOS_WAIT_TIMEOUT:-10m}"

log_info() { echo -e "${GREEN}[INFO]${NC} $1"; }
log_warn() { echo -e "${YELLOW}[WARN]${NC} $1"; }
log_error() { echo -e "${RED}[ERROR]${NC} $1"; }

require_command() {
    local cmd=$1
    local hint=$2
    if ! command -v "${cmd}" >/dev/null 2>&1; then
        log_error "${cmd} is not installed. ${hint}"
        exit 1
    fi
}

cluster_exists() {
    if talosctl cluster show --name "${CLUSTER_NAME}" >/dev/null 2>&1; then
        return 0
    fi
    # Fallback for partially-created clusters where metadata is missing but containers exist.
    if docker ps -a --filter "name=${CLUSTER_NAME}" --format '{{.Names}}' 2>/dev/null | grep -q "${CLUSTER_NAME}"; then
        return 0
    fi
    return 1
}

ensure_kubeconfig() {
    local kube_context="admin@${CLUSTER_NAME}"

    if ! kubectl config get-contexts "${kube_context}" >/dev/null 2>&1; then
        log_info "Exporting kubeconfig for Talos context '${CLUSTER_NAME}'..."
        if ! talosctl --context "${CLUSTER_NAME}" kubeconfig --force >/dev/null; then
            log_error "Failed to export kubeconfig for Talos context '${CLUSTER_NAME}'."
            log_error "Check that the Talos cluster and its talosconfig entry exist, or recreate it with: make destroy-infra && make deploy-infra"
            return 1
        fi
    fi

    if kubectl config get-contexts "${kube_context}" >/dev/null 2>&1; then
        kubectl config use-context "${kube_context}" >/dev/null
    fi

    if ! kubectl cluster-info >/dev/null 2>&1; then
        log_error "Kubernetes API is not reachable using context '${kube_context}'."
        log_error "The cluster may be unhealthy. Recreate it with: make destroy-infra && make deploy-infra"
        return 1
    fi
}

wait_for_nodes_ready() {
    log_info "Waiting for cluster nodes to be Ready..."
    if ! kubectl wait --for=condition=Ready nodes --all --timeout="${WAIT_TIMEOUT}"; then
        log_error "Nodes did not become Ready within ${WAIT_TIMEOUT}."
        kubectl get nodes -o wide || true
        return 1
    fi
}

main() {
    log_info "Deploying Talos cluster using native Docker support..."
    echo

    require_command docker "Install Docker Desktop or Docker Engine."
    require_command talosctl "Install talosctl: curl -sL https://talos.dev/install | sh"
    require_command kubectl "Install kubectl."

    if ! docker info >/dev/null 2>&1; then
        log_error "Docker daemon is not reachable. Start Docker (or enable Docker integration in WSL2) and retry."
        exit 1
    fi

    if cluster_exists; then
        log_warn "Cluster '${CLUSTER_NAME}' already exists; reusing it (idempotent)."
    else
        log_info "Creating cluster '${CLUSTER_NAME}' (k8s ${KUBERNETES_VERSION}, ${CONTROLPLANES} controlplane + ${WORKERS} worker; this takes 3-5 minutes)..."
        talosctl cluster create \
            --name "${CLUSTER_NAME}" \
            --kubernetes-version "${KUBERNETES_VERSION}" \
            --workers "${WORKERS}" \
            --controlplanes "${CONTROLPLANES}" \
            --wait \
            --wait-timeout "${WAIT_TIMEOUT}"
        log_info "Cluster created successfully!"
    fi

    echo
    ensure_kubeconfig
    wait_for_nodes_ready
    echo

    # Summary
    log_info "================================================================"
    log_info "Talos Cluster Ready!"
    log_info "================================================================"
    echo
    log_info "Cluster Nodes:"
    kubectl get nodes -o wide
    echo
    log_info "Useful Commands:"
    echo "  kubectl get nodes"
    echo "  kubectl get pods -A"
    echo "  talosctl --context ${CLUSTER_NAME} dashboard"
    echo "  talosctl --context ${CLUSTER_NAME} health"
    echo
    log_info "Next Steps:"
    echo "  make deploy-observability     # Deploy monitoring stack"
    echo "  make bootstrap                # Or run the whole clean-host flow"
    echo
    log_info "To destroy: make destroy-infra"
    log_info "================================================================"
}

main "$@"
