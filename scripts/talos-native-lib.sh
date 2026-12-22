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

# Host port published for the Kubernetes API server. On Docker Engine in WSL the
# bridge IP written to the kubeconfig (10.5.0.2) is not routable from the shell,
# so the cluster is created with a fixed `--exposed-ports 6443:6443/tcp` and the
# kubeconfig is pinned to https://127.0.0.1:6443.
TALOS_API_HOST_PORT="${TALOS_API_HOST_PORT:-6443}"

# Point the kubeconfig cluster entry for `admin@<cluster>` at the published
# localhost API port. Idempotent: safe to run repeatedly, and must be re-run
# after anything that rewrites the kubeconfig (`talosctl kubeconfig --force`).
talos_pin_kubeconfig_server() {
    local cluster=$1
    local port=${2:-${TALOS_API_HOST_PORT}}
    local kube_cluster server

    kube_cluster="$(kubectl config view --raw \
        -o "jsonpath={.contexts[?(@.name==\"admin@${cluster}\")].context.cluster}" 2>/dev/null || true)"
    kube_cluster="${kube_cluster:-${cluster}}"
    server="https://127.0.0.1:${port}"

    kubectl config set-cluster "${kube_cluster}" --server="${server}" >/dev/null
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
            # --force rewrites the server to the unroutable bridge IP; re-pin it.
            talos_pin_kubeconfig_server "${cluster}"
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
