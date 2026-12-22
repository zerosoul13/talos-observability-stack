#!/usr/bin/env bash

set -euo pipefail

# Colors
GREEN='\033[0;32m'
BLUE='\033[0;34m'
NC='\033[0m'

SCRIPT_DIR="$( cd "$( dirname "${BASH_SOURCE[0]}" )" && pwd )"

SKIP_VERIFY=false
for arg in "$@"; do
    case "${arg}" in
        --skip-verify)
            SKIP_VERIFY=true
            ;;
        -h|--help)
            echo "Usage: $0 [--skip-verify]"
            echo "  One-command, idempotent local bootstrap:"
            echo "  1. check host dependencies"
            echo "  2. create or reuse the Talos local cluster (k8s 1.31.1, 1 controlplane + 1 worker)"
            echo "  3. deploy Prometheus, Loki, Grafana, and Grafana Alloy (operator + collectors)"
            echo "  4. verify readiness and pinned images"
            echo ""
            echo "Environment overrides: TALOS_CLUSTER_NAME, TALOS_KUBERNETES_VERSION, TALOS_WORKERS, TALOS_CONTROLPLANES, TALOS_MEMORY, TALOS_MEMORY_WORKERS, TALOS_CPUS, TALOS_CPUS_WORKERS, TALOS_WAIT_TIMEOUT"
            exit 0
            ;;
        *)
            echo "Unknown option: $arg (use --help)" >&2
            exit 1
            ;;
    esac
done

log_step() {
    echo -e "\n${BLUE}================================================================${NC}"
    echo -e "${BLUE}$1${NC}"
    echo -e "${BLUE}================================================================${NC}\n"
}

log_step "Talos local observability bootstrap (idempotent: safe to re-run)"
echo -e "${GREEN}[INFO]${NC} Steps: check dependencies -> create/reuse cluster -> observability stack -> Alloy operator -> verify"

log_step "1/4 Checking host dependencies"
"${SCRIPT_DIR}/check-deps.sh"

log_step "2/4 Creating/reusing Talos local cluster"
"${SCRIPT_DIR}/deploy-talos-native.sh"

log_step "3/4 Deploying observability stack and Grafana Alloy"
"${SCRIPT_DIR}/deploy-observability.sh"

if [ "${SKIP_VERIFY}" = false ]; then
    log_step "4/4 Verifying deployment"
    "${SCRIPT_DIR}/verify-local.sh"
else
    log_step "4/4 Verification skipped (--skip-verify)"
fi

log_step "Bootstrap complete"
echo -e "${GREEN}[INFO]${NC} Next: make grafana-dashboard (http://localhost:3000, admin/admin) or make prometheus-ui"
echo -e "${GREEN}[INFO]${NC} Teardown: make destroy-observability && make destroy-infra"
echo -e "${GREEN}[INFO]${NC} Local-demo limits: docs/LOCAL_DEMO_LIMITS.md"
