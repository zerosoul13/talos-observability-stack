#!/usr/bin/env bash

set -euo pipefail

GREEN='\033[0;32m'
YELLOW='\033[1;33m'
RED='\033[0;31m'
NC='\033[0m' # No Color

missing=0

log_info() { echo -e "${GREEN}[INFO]${NC} $1"; }
log_error() { echo -e "${RED}[ERROR]${NC} $1"; }

version_of() {
    local cmd=$1
    case "${cmd}" in
        docker)   docker --version 2>/dev/null || true ;;
        kubectl)  kubectl version --client 2>/dev/null | head -n 1 || true ;;
        helm)     helm version --short 2>/dev/null | head -n 1 || true ;;
        talosctl) talosctl version --short --client 2>/dev/null | head -n 1 || true ;;
        jq)       jq --version 2>/dev/null | head -n 1 || true ;;
    esac
}

check_command() {
    local cmd=$1
    local hint=$2
    if ! command -v "${cmd}" >/dev/null 2>&1; then
        log_error "${cmd} not found. ${hint}"
        missing=$((missing + 1))
        return 0
    fi
    echo "  ✓ ${cmd}: $(version_of "${cmd}")"
}

log_info "Checking dependencies..."

check_command docker   "Install Docker Desktop or Docker Engine."
check_command kubectl  "Install kubectl: https://kubernetes.io/docs/tasks/tools/"
check_command helm     "Install Helm: https://helm.sh/docs/intro/install/"
check_command talosctl "Install talosctl: curl -sL https://talos.dev/install | sh"
check_command jq       "Install jq: https://jqlang.org/download/"

if command -v docker >/dev/null 2>&1; then
    if docker info >/dev/null 2>&1; then
        echo "  ✓ Docker daemon is running"
    else
        log_error "Docker daemon is not running. Start Docker (or enable Docker integration in WSL2)."
        missing=$((missing + 1))
    fi
fi

if [ "${missing}" -gt 0 ]; then
    log_error "${missing} dependency check(s) failed."
    exit 1
fi

log_info "All dependencies satisfied!"
