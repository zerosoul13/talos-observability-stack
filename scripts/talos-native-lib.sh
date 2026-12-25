#!/usr/bin/env bash
# Shared helpers for scripts that talk to a Talos cluster created by the
# Docker provisioner (`talosctl cluster create`).

# Talos Docker provisioner defaults. The control plane is the first node in the
# cluster network (10.5.0.0/24 by default) and apid listens on port 50000.
TALOS_DEFAULT_CONTROLPLANE_IP="10.5.0.2"
TALOS_DEFAULT_API_PORT="50000"

talos_controlplane_container() {
    printf '%s-controlplane-1' "$1"
}

# Resolve the control-plane node IP from its Docker container. Falls back to
# 10.5.0.2 when Docker is unavailable or the container has no address.
talos_controlplane_ip() {
    local cluster=$1
    local container ip=""
    local ipv4_re='^[0-9]{1,3}(\.[0-9]{1,3}){3}$'
    container="$(talos_controlplane_container "${cluster}")"

    if command -v docker >/dev/null 2>&1; then
        ip="$(docker inspect --format '{{range .NetworkSettings.Networks}}{{if .IPAddress}}{{.IPAddress}} {{end}}{{if .IPAMConfig}}{{if .IPAMConfig.IPv4Address}}{{.IPAMConfig.IPv4Address}} {{end}}{{end}}{{end}}' "${container}" 2>/dev/null | awk '{print $1}' || true)"
    fi

    if [[ ! "${ip}" =~ ${ipv4_re} ]]; then
        ip="${TALOS_DEFAULT_CONTROLPLANE_IP}"
    fi

    printf '%s\n' "${ip}"
}

# Resolve the Talos API endpoint published by the control-plane container.
# The Docker provisioner maps container port 50000/tcp to a random localhost
# port, so inspect the running container rather than assuming 50000.
talos_api_endpoint() {
    local cluster=$1
    local container port=""
    container="$(talos_controlplane_container "${cluster}")"

    if command -v docker >/dev/null 2>&1; then
        port="$(docker port "${container}" 50000/tcp 2>/dev/null | head -n 1 | awk -F: '{print $NF}' || true)"
    fi

    if [[ ! "${port}" =~ ^[0-9]+$ ]] || [ "${port}" -lt 1 ] || [ "${port}" -gt 65535 ]; then
        port="${TALOS_DEFAULT_API_PORT}"
    fi

    printf 'https://127.0.0.1:%s\n' "${port}"
}

# Resolve the Docker-published Kubernetes API endpoint
# (https://127.0.0.1:<mapped 6443/tcp>). On WSL2 with Docker Desktop the
# control-plane bridge IP (10.5.0.2) is often not routable from the WSL distro,
# while the published localhost port is.
talos_kube_api_published_endpoint() {
    local cluster=$1
    local container port=""
    container="$(talos_controlplane_container "${cluster}")"

    if command -v docker >/dev/null 2>&1; then
        port="$(docker port "${container}" 6443/tcp 2>/dev/null | head -n 1 | awk -F: '{print $NF}' || true)"
    fi

    if [[ "${port}" =~ ^[0-9]+$ ]] && [ "${port}" -ge 1 ] && [ "${port}" -le 65535 ]; then
        printf 'https://127.0.0.1:%s\n' "${port}"
        return 0
    fi

    return 1
}

# Print the API server URL configured for the current kubeconfig context.
kubeconfig_current_server() {
    if ! command -v kubectl >/dev/null 2>&1; then
        return 0
    fi

    kubectl config view --minify -o jsonpath='{.clusters[0].cluster.server}' 2>/dev/null || true
}

kubeconfig_cluster_name() {
    if ! command -v kubectl >/dev/null 2>&1; then
        return 0
    fi

    kubectl config view --minify -o jsonpath='{.clusters[0].name}' 2>/dev/null || true
}

# True when kubectl can talk to the Kubernetes API for the given context.
kube_context_reachable() {
    local kube_context=$1

    command -v kubectl >/dev/null 2>&1 && \
        timeout 15 kubectl --context "${kube_context}" --request-timeout=10s \
            get --raw=/readyz >/dev/null 2>&1
}

# True when kubectl can reach an explicit server URL using a context's credentials.
kube_server_reachable() {
    local kube_context=$1
    local server=$2

    [ -n "${server}" ] || return 1
    command -v kubectl >/dev/null 2>&1 && \
        timeout 15 kubectl --context "${kube_context}" --server "${server}" \
            --request-timeout=10s get --raw=/readyz >/dev/null 2>&1
}

# Ensure the current kubeconfig context reaches the Kubernetes API. The server
# URL returned by `talosctl kubeconfig` is the control-plane node IP; where that
# is unreachable (e.g. WSL2/Docker Desktop) fall back to the Docker-published
# localhost port and rewrite the kubeconfig cluster server. On failure, print
# actionable diagnostics instead of leaving a silently broken kubeconfig.
ensure_kube_api_reachable() {
    local cluster=$1
    local kube_context=$2
    local server published cluster_name

    if kube_context_reachable "${kube_context}"; then
        return 0
    fi

    server="$(kubeconfig_current_server)"
    if published="$(talos_kube_api_published_endpoint "${cluster}")" && \
        kube_server_reachable "${kube_context}" "${published}"; then
        cluster_name="$(kubeconfig_cluster_name)"
        if [ -n "${cluster_name}" ]; then
            kubectl config set-cluster "${cluster_name}" --server "${published}" >/dev/null
            if declare -F log_warn >/dev/null 2>&1; then
                log_warn "Kubernetes API ${server:-configured in kubeconfig} is not reachable; switched context '${kube_context}' to the Docker-published endpoint ${published}."
            fi
            kube_context_reachable "${kube_context}"
            return $?
        fi
    fi

    if declare -F log_error >/dev/null 2>&1; then
        log_error "Kubernetes API is not reachable using context '${kube_context}' (kubeconfig server: ${server:-unknown})."
        if [ -n "${published:-}" ]; then
            log_error "The Docker-published endpoint ${published} did not answer either."
        else
            log_error "No Docker-published 6443/tcp endpoint was found for ${cluster}-controlplane-1."
        fi
        if command -v docker >/dev/null 2>&1; then
            log_error "Talos containers:"
            docker ps -a --filter "name=${cluster}" --format 'table {{.Names}}\t{{.Status}}\t{{.Ports}}' >&2 || true
        fi
        log_error "Check container resources and Talos health:"
        log_error "  docker inspect --format '{{.Name}} memory={{.HostConfig.Memory}} nanocpus={{.HostConfig.NanoCpus}}' ${cluster}-controlplane-1 ${cluster}-worker-1"
        log_error "  docker stats --no-stream ${cluster}-controlplane-1 ${cluster}-worker-1"
        log_error "  talosctl --context ${cluster} --endpoints $(talos_api_endpoint "${cluster}" 2>/dev/null || true) --nodes $(talos_controlplane_ip "${cluster}") health"
        log_error "If the containers are missing or stopped, or the host is low on memory/CPU for the configured node sizes, recreate:"
        log_error "  make destroy-infra && make deploy-infra"
    fi
    return 1
}

# Export kubeconfig for a Talos context using the explicit control-plane node
# and Talos API endpoint. Retries a few times so a transient failure (for
# example, apid not quite ready yet) does not abort the deploy.
talos_export_kubeconfig() {
    local cluster=$1
    local node_ip=$2
    local endpoint=$3
    local attempts=${4:-5}
    local delay=${5:-2}
    local attempt

    for ((attempt = 1; attempt <= attempts; attempt++)); do
        if talosctl \
            --context "${cluster}" \
            --endpoints "${endpoint}" \
            --nodes "${node_ip}" \
            kubeconfig --force >/dev/null; then
            return 0
        fi

        if [ "${attempt}" -lt "${attempts}" ]; then
            if declare -F log_warn >/dev/null 2>&1; then
                log_warn "Kubeconfig export attempt ${attempt}/${attempts} failed; retrying in ${delay}s..."
            fi
            sleep "${delay}"
        fi
    done

    return 1
}
