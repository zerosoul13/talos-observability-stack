#!/usr/bin/env bash

set -euo pipefail

# Colors
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
RED='\033[0;31m'
NC='\033[0m'

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/talos-native-lib.sh
source "${SCRIPT_DIR}/talos-native-lib.sh"

# Configuration (override with environment variables for a different local layout)
CLUSTER_NAME="${TALOS_CLUSTER_NAME:-talos-local}"
KUBERNETES_VERSION="${TALOS_KUBERNETES_VERSION:-1.31.1}"
WORKERS="${TALOS_WORKERS:-1}"
CONTROLPLANES="${TALOS_CONTROLPLANES:-1}"
# Per-node Docker resources. talosctl's defaults (2048 MiB / 2 CPUs) starve the
# observability + application stacks, and Talos advertises the host's memory to
# Kubernetes rather than the Docker container limit, so the scheduler
# oversubscribes undersized nodes. Size each node explicitly and allow
# overrides for smaller/larger hosts.
MEMORY="${TALOS_MEMORY:-8192}"
MEMORY_WORKERS="${TALOS_MEMORY_WORKERS:-${MEMORY}}"
CPUS="${TALOS_CPUS:-4.0}"
CPUS_WORKERS="${TALOS_CPUS_WORKERS:-${CPUS}}"
RECOMMENDED_MEMORY_MIB=8192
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

# Talos Docker containers are named "<cluster>-<controlplane|worker>-<index>".
# Match the full structured name so similar cluster names are not mistaken for
# this cluster.
is_cluster_container() {
    local name=$1
    local suffix

    case "${name}" in
        "${CLUSTER_NAME}-controlplane-"*)
            suffix="${name#"${CLUSTER_NAME}-controlplane-"}"
            ;;
        "${CLUSTER_NAME}-worker-"*)
            suffix="${name#"${CLUSTER_NAME}-worker-"}"
            ;;
        *)
            return 1
            ;;
    esac

    [[ "${suffix}" =~ ^[0-9]+$ ]]
}

cluster_has_containers() {
    if ! command -v docker >/dev/null 2>&1; then
        return 1
    fi

    local name
    while IFS= read -r name; do
        if [ -n "${name}" ] && is_cluster_container "${name}"; then
            return 0
        fi
    done < <(docker ps -a --format '{{.Names}}' 2>/dev/null || true)

    return 1
}

# `talosctl cluster show` exits 0 even when the cluster does not exist (it prints
# an empty NODES table). Parse the NODES section instead of trusting exit code.
talosctl_cluster_has_nodes() {
    if ! command -v talosctl >/dev/null 2>&1; then
        return 1
    fi

    talosctl cluster show --name "${CLUSTER_NAME}" 2>/dev/null | awk '
        /^NODES:[[:space:]]*$/ { in_nodes = 1; next }
        in_nodes && $1 == "NAME" { header = 1; next }
        in_nodes && header && NF > 0 { found = 1 }
        END { exit(found ? 0 : 1) }
    '
}

cluster_exists() {
    if cluster_has_containers; then
        return 0
    fi

    talosctl_cluster_has_nodes
}

kube_context_reachable() {
    local kube_context=$1

    command -v kubectl >/dev/null 2>&1 && \
        timeout 15 kubectl --context "${kube_context}" --request-timeout=10s cluster-info >/dev/null 2>&1
}

# Warn when an existing cluster's containers are smaller than the stacks need.
# Kubernetes advertises the WSL host's memory (~29 GiB), not the Docker cap, so
# an undersized node causes probe timeouts and stalled rollouts across all pods.
warn_if_nodes_undersized() {
    if ! command -v docker >/dev/null 2>&1; then
        return 0
    fi

    local name mem_bytes mem_mib
    local undersized=false
    while IFS= read -r name; do
        [ -n "${name}" ] || continue
        mem_bytes="$(docker inspect --format '{{.HostConfig.Memory}}' "${name}" 2>/dev/null || echo 0)"
        [[ "${mem_bytes}" =~ ^[0-9]+$ ]] || continue
        [ "${mem_bytes}" -gt 0 ] || continue
        mem_mib=$(( mem_bytes / 1024 / 1024 ))
        if [ "${mem_mib}" -lt "${RECOMMENDED_MEMORY_MIB}" ]; then
            log_warn "Container ${name} is limited to ${mem_mib} MiB RAM (recommended >= ${RECOMMENDED_MEMORY_MIB} MiB)."
            undersized=true
        fi
    done < <(docker ps -a --format '{{.Names}}' 2>/dev/null | while IFS= read -r name; do
        if [ -n "${name}" ] && is_cluster_container "${name}"; then
            printf '%s\n' "${name}"
        fi
    done)

    if [ "${undersized}" = true ]; then
        log_warn "Kubernetes advertises the host's memory while Docker caps the node container; probes will time out and pods will stall."
        log_warn "Recreate the cluster to apply the current defaults (${MEMORY} MiB / ${CPUS} CPU): make destroy-infra && make deploy-infra"
    fi
}

cluster_healthy() {
    local kube_context="admin@${CLUSTER_NAME}"
    local node_ip endpoint

    if kube_context_reachable "${kube_context}"; then
        return 0
    fi

    if command -v talosctl >/dev/null 2>&1; then
        node_ip="$(talos_controlplane_ip "${CLUSTER_NAME}")"
        endpoint="$(talos_api_endpoint "${CLUSTER_NAME}")"
        if timeout 30 talosctl --context "${CLUSTER_NAME}" \
            --endpoints "${endpoint}" --nodes "${node_ip}" \
            health >/dev/null 2>&1; then
            return 0
        fi
    fi

    return 1
}

ensure_kubeconfig() {
    local kube_context="admin@${CLUSTER_NAME}"
    local node_ip endpoint

    # `talosctl cluster create` already merges a working kubeconfig into
    # ~/.kube/config. Skip the redundant re-export when the admin context
    # already reaches the API; re-export when it is missing or stale.
    if kube_context_reachable "${kube_context}"; then
        log_info "Kubeconfig context '${kube_context}' already works; skipping re-export."
    else
        node_ip="$(talos_controlplane_ip "${CLUSTER_NAME}")"
        endpoint="$(talos_api_endpoint "${CLUSTER_NAME}")"
        log_info "Exporting kubeconfig for Talos context '${CLUSTER_NAME}' (node ${node_ip}, endpoints ${endpoint})..."
        if ! talos_export_kubeconfig "${CLUSTER_NAME}" "${node_ip}" "${endpoint}"; then
            log_error "Failed to export kubeconfig for Talos context '${CLUSTER_NAME}'."
            log_error "Check that the Talos cluster and its talosconfig entry exist, or recreate it with: make destroy-infra && make deploy-infra"
            return 1
        fi
    fi

    if ! kubectl config use-context "${kube_context}" >/dev/null 2>&1; then
        log_error "Failed to select kubeconfig context '${kube_context}'."
        return 1
    fi

    if ! kube_context_reachable "${kube_context}"; then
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

    local reuse_cluster=false
    local node_ip endpoint

    if cluster_exists; then
        if cluster_healthy; then
            log_warn "Cluster '${CLUSTER_NAME}' already exists and is healthy; reusing it (idempotent)."
            warn_if_nodes_undersized
            reuse_cluster=true
        else
            log_warn "Cluster '${CLUSTER_NAME}' exists but the API is not reachable; destroying and recreating it."
            if ! TALOS_CLUSTER_NAME="${CLUSTER_NAME}" "${SCRIPT_DIR}/destroy-talos-native.sh"; then
                log_error "Failed to destroy unhealthy cluster '${CLUSTER_NAME}'."
                exit 1
            fi
        fi
    fi

    if [ "${reuse_cluster}" = false ]; then
        log_info "Creating cluster '${CLUSTER_NAME}' (k8s ${KUBERNETES_VERSION}, ${CONTROLPLANES} controlplane ${MEMORY} MiB/${CPUS} CPU + ${WORKERS} worker ${MEMORY_WORKERS} MiB/${CPUS_WORKERS} CPU; this takes 3-5 minutes)..."
        talosctl cluster create \
            --name "${CLUSTER_NAME}" \
            --kubernetes-version "${KUBERNETES_VERSION}" \
            --workers "${WORKERS}" \
            --controlplanes "${CONTROLPLANES}" \
            --memory "${MEMORY}" \
            --memory-workers "${MEMORY_WORKERS}" \
            --cpus "${CPUS}" \
            --cpus-workers "${CPUS_WORKERS}" \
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
    node_ip="$(talos_controlplane_ip "${CLUSTER_NAME}")"
    endpoint="$(talos_api_endpoint "${CLUSTER_NAME}")"
    echo "  kubectl get nodes"
    echo "  kubectl get pods -A"
    echo "  talosctl --context ${CLUSTER_NAME} --endpoints ${endpoint} --nodes ${node_ip} dashboard"
    echo "  talosctl --context ${CLUSTER_NAME} --endpoints ${endpoint} --nodes ${node_ip} health"
    echo
    log_info "Next Steps:"
    echo "  make deploy-observability     # Deploy monitoring stack"
    echo "  make bootstrap                # Or run the whole clean-host flow"
    echo
    log_info "To destroy: make destroy-infra"
    log_info "================================================================"
}

main "$@"
