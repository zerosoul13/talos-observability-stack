#!/usr/bin/env bash

set -euo pipefail

# Colors
GREEN='\033[0;32m'
RED='\033[0;31m'
NC='\033[0m'

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/talos-native-lib.sh
source "${SCRIPT_DIR}/talos-native-lib.sh"

# Configuration (override with environment variables for a different local layout)
CLUSTER_NAME="${TALOS_CLUSTER_NAME:-talos-local}"
KUBE_CONTEXT="admin@${CLUSTER_NAME}"

log_info() { echo -e "${GREEN}[INFO]${NC} $1"; }
log_error() { echo -e "${RED}[ERROR]${NC} $1"; }

main() {
    if ! command -v talosctl >/dev/null 2>&1; then
        log_error "talosctl is not installed. Install talosctl: curl -sL https://talos.dev/install | sh"
        exit 1
    fi

    local node_ip endpoint
    node_ip="$(talos_controlplane_ip "${CLUSTER_NAME}")"
    endpoint="$(talos_api_endpoint "${CLUSTER_NAME}")"

    log_info "Exporting kubeconfig for Talos context '${CLUSTER_NAME}' (node ${node_ip}, endpoints ${endpoint})..."
    if ! talos_export_kubeconfig "${CLUSTER_NAME}" "${node_ip}" "${endpoint}"; then
        log_error "Failed to export kubeconfig for Talos context '${CLUSTER_NAME}'."
        log_error "Check that the Talos cluster and its talosconfig entry exist, or recreate it with: make destroy-infra && make deploy-infra"
        exit 1
    fi

    if command -v kubectl >/dev/null 2>&1; then
        if ! kubectl config use-context "${KUBE_CONTEXT}" >/dev/null 2>&1; then
            log_error "Failed to select kubeconfig context '${KUBE_CONTEXT}'."
            exit 1
        fi
        log_info "Kubeconfig updated at ${HOME}/.kube/config"
        log_info "Current context: $(kubectl config current-context 2>/dev/null || true)"
        if ! ensure_kube_api_reachable "${CLUSTER_NAME}" "${KUBE_CONTEXT}"; then
            exit 1
        fi
        log_info "Kubernetes API reachable at $(kubeconfig_current_server)"
    else
        log_error "kubectl is not installed. Install kubectl to use the exported kubeconfig."
        exit 1
    fi
}

main "$@"
