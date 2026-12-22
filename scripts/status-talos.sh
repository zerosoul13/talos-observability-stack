#!/usr/bin/env bash

set -euo pipefail

# Colors for output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m' # No Color

# Configuration
CLUSTER_NAME="${TALOS_CLUSTER_NAME:-talos-local}"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/talos-native-lib.sh
source "${SCRIPT_DIR}/talos-native-lib.sh"

# Helper functions
log_info() { echo -e "${GREEN}[INFO]${NC} $1"; }
log_warn() { echo -e "${YELLOW}[WARN]${NC} $1"; }
log_error() { echo -e "${RED}[ERROR]${NC} $1"; }

log_section() {
    echo
    echo -e "${BLUE}================================================================${NC}"
    echo -e "${BLUE}$1${NC}"
    echo -e "${BLUE}================================================================${NC}"
}

port_open() {
    local port=$1
    if command -v nc >/dev/null 2>&1; then
        nc -z -w2 127.0.0.1 "${port}" >/dev/null 2>&1
    else
        timeout 2 bash -c "exec 3<>/dev/tcp/127.0.0.1/${port}" >/dev/null 2>&1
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

check_docker_containers() {
    log_section "Docker Container Status"

    if ! command -v docker >/dev/null 2>&1; then
        log_error "docker not installed"
        return 0
    fi

    local all_names=()
    local container_names=()
    local name
    mapfile -t all_names < <(docker ps -a --format '{{.Names}}' 2>/dev/null || true)
    for name in "${all_names[@]}"; do
        if [ -n "${name}" ] && is_cluster_container "${name}"; then
            container_names+=("${name}")
        fi
    done

    local running_names=()
    mapfile -t running_names < <(docker ps --format '{{.Names}}' 2>/dev/null || true)

    local running=0
    local rname cname
    for cname in "${container_names[@]}"; do
        for rname in "${running_names[@]}"; do
            if [ "${cname}" = "${rname}" ]; then
                running=$((running + 1))
                break
            fi
        done
    done

    local total="${#container_names[@]}"
    local stopped=$(( total - running ))

    if [ "${total}" -eq 0 ]; then
        log_warn "No Docker containers found for cluster '${CLUSTER_NAME}'"
        return 0
    fi

    echo -e "  ${GREEN}✓${NC} Containers for '${CLUSTER_NAME}':"
    echo
    docker ps -a --format "table {{.Names}}\t{{.Status}}\t{{.Ports}}" 2>/dev/null | \
        awk -F '\t' -v c="${CLUSTER_NAME}" '
            NR == 1 { print; next }
            $1 ~ ("^" c "-(controlplane|worker)-[0-9]+$") { print }
        ' || true

    echo
    echo "Summary: ${running} running, ${stopped} stopped (${total} total)"
}

check_docker_network() {
    log_section "Docker Network Status"

    if ! command -v docker >/dev/null 2>&1; then
        return 0
    fi

    local networks
    networks="$(docker network ls --filter "name=${CLUSTER_NAME}" --format '{{.Name}}' 2>/dev/null || true)"
    if [ -n "${networks}" ]; then
        echo -e "  ${GREEN}✓${NC} Networks for '${CLUSTER_NAME}':"
        echo "${networks}" | sed 's/^/    - /'
    else
        echo -e "  ${YELLOW}⚠${NC} No Docker networks matched '${CLUSTER_NAME}'"
    fi
}

check_talos_health() {
    log_section "Talos Health"

    if ! command -v talosctl >/dev/null 2>&1; then
        log_error "talosctl not installed"
        return 0
    fi

    if ! cluster_exists; then
        log_warn "Cluster '${CLUSTER_NAME}' not found (no matching Docker containers or Talos nodes)"
        return 0
    fi

    echo "Cluster Info:"
    talosctl cluster show --name "${CLUSTER_NAME}" 2>/dev/null | sed 's/^/  /' || true
    echo

    local node_ip endpoint
    node_ip="$(talos_controlplane_ip "${CLUSTER_NAME}")"
    endpoint="$(talos_api_endpoint "${CLUSTER_NAME}")"

    echo "Talos Health:"
    if talosctl --context "${CLUSTER_NAME}" \
        --endpoints "${endpoint}" --nodes "${node_ip}" \
        health 2>/dev/null | sed 's/^/  /'; then
        echo -e "  ${GREEN}✓${NC} Talos API health check passed"
    else
        echo -e "  ${RED}✗${NC} Talos API health check failed"
    fi
}

check_kubernetes_cluster() {
    log_section "Kubernetes Cluster Status"

    if ! command -v kubectl >/dev/null 2>&1; then
        log_error "kubectl not installed"
        return 0
    fi

    if ! kubectl cluster-info >/dev/null 2>&1; then
        log_error "Cannot connect to Kubernetes cluster"
        echo "  Make sure kubeconfig is configured correctly"
        return 0
    fi

    echo "Cluster Information:"
    kubectl cluster-info 2>/dev/null | head -n 2

    echo
    echo "Node Status:"
    kubectl get nodes -o wide || true

    echo
    echo "System Pods Status:"
    kubectl get pods -n kube-system || true

    echo
    echo "Namespaces:"
    kubectl get namespaces || true
}

check_resource_usage() {
    log_section "Resource Usage"

    if ! command -v docker >/dev/null 2>&1; then
        return 0
    fi

    local all_names=()
    local containers=()
    local name
    mapfile -t all_names < <(docker ps --format '{{.Names}}' 2>/dev/null || true)
    for name in "${all_names[@]}"; do
        if [ -n "${name}" ] && is_cluster_container "${name}"; then
            containers+=("${name}")
        fi
    done

    if [ "${#containers[@]}" -eq 0 ]; then
        log_warn "No running containers matched '${CLUSTER_NAME}'"
        return 0
    fi

    echo "Docker Container Stats:"
    docker stats --no-stream \
        --format "table {{.Name}}\t{{.CPUPerc}}\t{{.MemUsage}}\t{{.MemPerc}}\t{{.NetIO}}\t{{.BlockIO}}" \
        "${containers[@]}" 2>/dev/null || log_warn "Could not retrieve container stats"
}

check_exposed_ports() {
    log_section "Exposed Ports"

    echo -e "  Kubernetes API: https://127.0.0.1:6443"
    echo -e "  Talos API:      https://127.0.0.1:50000"
    echo -e "  Grafana/Prometheus are reached via port-forward (make grafana-dashboard / make prometheus-ui)"
    echo

    for port in 6443 50000; do
        if port_open "${port}"; then
            echo -e "  ${GREEN}✓${NC} Port ${port} - Listening"
        else
            echo -e "  ${RED}✗${NC} Port ${port} - Not Listening"
        fi
    done
}

print_summary() {
    log_section "Summary"

    local issues=0

    if command -v kubectl >/dev/null 2>&1 && kubectl cluster-info >/dev/null 2>&1; then
        echo -e "  ${GREEN}✓${NC} Cluster is operational"
    else
        echo -e "  ${RED}✗${NC} Cluster is not operational"
        issues=$((issues + 1))
    fi

    echo
    if [ "${issues}" -eq 0 ]; then
        log_info "All systems operational!"
        echo
        echo "Useful Commands:"
        echo "  kubectl get nodes"
        echo "  kubectl get pods -A"
        echo "  make verify                  # Verify observability stack and Alloy"
        echo "  make bootstrap               # Create/reuse cluster and deploy stack"
        echo "  make deploy-observability    # Deploy monitoring stack"
    else
        log_error "Cluster has ${issues} issues"
        echo
        echo "Troubleshooting:"
        echo "  1. Check Docker containers: docker ps -a --filter name=${CLUSTER_NAME}"
        echo "  2. Destroy and recreate: make destroy-infra && make bootstrap"
    fi
}

main() {
    log_info "Checking Talos Kubernetes Cluster Status..."

    check_docker_containers
    check_docker_network
    check_talos_health
    check_kubernetes_cluster
    check_resource_usage
    check_exposed_ports
    print_summary

    echo
}

main "$@"
