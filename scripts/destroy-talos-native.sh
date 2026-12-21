#!/usr/bin/env bash

set -euo pipefail

# Colors
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
RED='\033[0;31m'
NC='\033[0m'

CLUSTER_NAME="${TALOS_CLUSTER_NAME:-talos-local}"
KUBE_CONTEXT="admin@${CLUSTER_NAME}"

log_info() { echo -e "${GREEN}[INFO]${NC} $1"; }
log_warn() { echo -e "${YELLOW}[WARN]${NC} $1"; }
log_error() { echo -e "${RED}[ERROR]${NC} $1"; }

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

cleanup_kubeconfig() {
    if ! command -v kubectl >/dev/null 2>&1; then
        log_warn "kubectl not installed; skipping kubeconfig cleanup"
        return 0
    fi

    kubectl config delete-context "${KUBE_CONTEXT}" >/dev/null 2>&1 || true
    kubectl config delete-cluster "${CLUSTER_NAME}" >/dev/null 2>&1 || true
    kubectl config delete-user "${KUBE_CONTEXT}" >/dev/null 2>&1 || true
}

context_matches_cluster() {
    local ctx=$1

    case "${ctx}" in
        "${CLUSTER_NAME}"|"${CLUSTER_NAME}-"*) return 0 ;;
        *) return 1 ;;
    esac
}

cleanup_talosconfig() {
    if ! command -v talosctl >/dev/null 2>&1; then
        log_warn "talosctl not installed; skipping talosconfig cleanup"
        return 0
    fi

    local contexts=()
    local current=""
    local entry name

    while IFS= read -r entry; do
        [ -n "${entry}" ] || continue
        if [[ "${entry}" == \** ]]; then
            name="${entry#\*}"
            current="${name}"
        else
            name="${entry}"
        fi
        contexts+=("${name}")
    done < <(
        talosctl config contexts 2>/dev/null | awk '
            NR > 1 {
                if ($1 == "*") {
                    print "*" $2
                } else {
                    print $1
                }
            }
        ' || true
    )

    if [ "${#contexts[@]}" -eq 0 ]; then
        return 0
    fi

    local matches=()
    local nonmatches=()
    local ctx

    for ctx in "${contexts[@]}"; do
        if context_matches_cluster "${ctx}"; then
            matches+=("${ctx}")
        else
            nonmatches+=("${ctx}")
        fi
    done

    if [ "${#matches[@]}" -eq 0 ]; then
        return 0
    fi

    local current_matches=false
    if [ -n "${current}" ] && context_matches_cluster "${current}"; then
        current_matches=true
    fi

    if [ "${current_matches}" = true ] && [ "${#nonmatches[@]}" -gt 0 ]; then
        # talosctl refuses to remove the current context, so switch to a
        # context for another cluster before removing the matching ones.
        talosctl config context "${nonmatches[0]}" >/dev/null 2>&1 || true
        current_matches=false
    fi

    if [ "${current_matches}" = true ]; then
        # Every configured context belongs to this cluster and the current
        # context is one of them; talosctl cannot remove the current context,
        # so reset the talosconfig to an empty context set.
        local talosconfig="${TALOSCONFIG:-${HOME}/.talos/config}"
        printf 'context: ""\ncontexts: {}\n' > "${talosconfig}"
        log_info "Removed stale talosconfig entries for '${CLUSTER_NAME}*'"
        return 0
    fi

    for ctx in "${matches[@]}"; do
        talosctl config remove -y "${ctx}" >/dev/null 2>&1 || true
    done
    log_info "Removed stale talosconfig entries for '${CLUSTER_NAME}*'"
}

main() {
    log_info "Destroying Talos cluster: ${CLUSTER_NAME}..."

    if cluster_exists; then
        if ! command -v talosctl >/dev/null 2>&1; then
            log_error "talosctl is not installed. Install talosctl: curl -sL https://talos.dev/install | sh"
            exit 1
        fi

        # talosctl handles EVERYTHING - removes containers, networks, volumes
        talosctl cluster destroy --name "${CLUSTER_NAME}"
    else
        log_warn "Cluster '${CLUSTER_NAME}' does not exist; skipping cluster destroy"
    fi

    cleanup_kubeconfig
    cleanup_talosconfig

    if cluster_exists; then
        log_error "Cluster '${CLUSTER_NAME}' still appears to exist after destroy."
        exit 1
    fi

    log_info "Cluster destroyed successfully!"
    log_info "Stale kubeconfig/talosconfig entries cleaned up."
}

main "$@"
