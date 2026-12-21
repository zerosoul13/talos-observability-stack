#!/usr/bin/env bash

set -euo pipefail

# Colors for output
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
RED='\033[0;31m'
NC='\033[0m' # No Color

log_info() { echo -e "${GREEN}[INFO]${NC} $1"; }
log_warn() { echo -e "${YELLOW}[WARN]${NC} $1"; }
log_error() { echo -e "${RED}[ERROR]${NC} $1"; }

# Resolve paths relative to this script so the installer works from any checkout path.
SCRIPT_DIR="$( cd "$( dirname "${BASH_SOURCE[0]}" )" && pwd )"
ALLOY_VALUES_FILE="${ALLOY_VALUES_FILE:-${SCRIPT_DIR}/alloy-values.yaml}"
ALLOY_CHART_VERSION="${ALLOY_CHART_VERSION:-3.5.5}"
ALLOY_RELEASE_NAME="${ALLOY_RELEASE_NAME:-alloy}"
ALLOY_NAMESPACE="${ALLOY_NAMESPACE:-monitoring}"

for cmd in helm kubectl; do
    if ! command -v "${cmd}" >/dev/null 2>&1; then
        log_error "${cmd} is not installed."
        if [ "${cmd}" = "helm" ]; then
            log_info "Install Helm: https://helm.sh/docs/intro/install/"
        fi
        exit 1
    fi
done

if [ ! -f "${ALLOY_VALUES_FILE}" ]; then
    log_error "Alloy values file not found: ${ALLOY_VALUES_FILE}"
    log_info "Set ALLOY_VALUES_FILE to override, or restore ${SCRIPT_DIR}/alloy-values.yaml"
    exit 1
fi

log_info "Installing Grafana Alloy via Helm..."
log_info "Using values file: ${ALLOY_VALUES_FILE}"

# Add Grafana Helm repository (idempotent).
if ! helm repo list 2>/dev/null | awk 'NR > 1 && $1 == "grafana" { found = 1 } END { exit(found ? 0 : 1) }'; then
    log_info "Adding Grafana Helm repository..."
    helm repo add grafana https://grafana.github.io/helm-charts
else
    log_warn "Grafana Helm repository already configured; reusing it."
fi

# Update Helm repositories.
log_info "Updating Helm repositories..."
helm repo update

# Install or upgrade Grafana Alloy (idempotent).
log_info "Installing Grafana k8s-monitoring chart (version ${ALLOY_CHART_VERSION})..."
helm upgrade --install "${ALLOY_RELEASE_NAME}" grafana/k8s-monitoring \
  --namespace "${ALLOY_NAMESPACE}" \
  --create-namespace \
  -f "${ALLOY_VALUES_FILE}" \
  --version "${ALLOY_CHART_VERSION}" \
  --atomic \
  --wait \
  --timeout 10m

echo -e "${GREEN}[SUCCESS]${NC} Grafana Alloy installed successfully!"

# Show deployment status
echo -e "\n${GREEN}[INFO]${NC} Alloy deployment status:"
kubectl get pods -n "${ALLOY_NAMESPACE}" -l app.kubernetes.io/name=alloy || true

echo -e "\n${GREEN}[INFO]${NC} To view Alloy logs, run:"
echo -e "  kubectl logs -n ${ALLOY_NAMESPACE} -l app.kubernetes.io/name=alloy -f"
