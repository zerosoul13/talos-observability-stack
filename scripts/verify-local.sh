#!/usr/bin/env bash

set -euo pipefail

# Colors
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
RED='\033[0;31m'
BLUE='\033[0;34m'
NC='\033[0m'

NAMESPACE="${MONITORING_NAMESPACE:-monitoring}"
failures=0

section() {
    echo -e "\n${BLUE}================================================================${NC}"
    echo -e "${BLUE}$1${NC}"
    echo -e "${BLUE}================================================================${NC}"
}

pass() { echo -e "${GREEN}[PASS]${NC} $1"; }
fail() { echo -e "${RED}[FAIL]${NC} $1"; failures=$((failures + 1)); }
warn() { echo -e "${YELLOW}[WARN]${NC} $1"; }

section "Cluster nodes"
if kubectl get nodes -o wide; then :; else fail "kubectl get nodes failed"; fi
if kubectl wait --for=condition=Ready nodes --all --timeout=240s >/dev/null 2>&1; then
    pass "All cluster nodes are Ready"
else
    fail "Not all cluster nodes are Ready"
fi

section "Monitoring workloads"
kubectl get pods -n "${NAMESPACE}" -o wide || fail "kubectl get pods failed"

for deployment in prometheus loki grafana; do
    if kubectl rollout status "deployment/${deployment}" -n "${NAMESPACE}" --timeout=180s >/dev/null 2>&1; then
        pass "Deployment/${deployment} is available"
    else
        fail "Deployment/${deployment} is not available"
    fi
done

section "Pinned platform images"
images="$(kubectl get deployments -n "${NAMESPACE}" -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.spec.template.spec.containers[*].image}{"\n"}{end}' 2>/dev/null || true)"
if [ -n "${images}" ]; then
    echo "${images}"
    if echo "${images}" | grep -q ':latest'; then
        fail "At least one deployment image is still using :latest"
    else
        pass "No platform deployment image uses :latest"
    fi
else
    fail "Could not read deployment images from namespace ${NAMESPACE}"
fi

section "Grafana Alloy operator and custom resources"
if helm status alloy -n "${NAMESPACE}" >/dev/null 2>&1; then
    pass "Helm release 'alloy' is installed in namespace ${NAMESPACE}"
else
    fail "Helm release 'alloy' was not found in namespace ${NAMESPACE}"
fi

if kubectl wait --for=condition=Ready pod -l app.kubernetes.io/name=alloy-operator -n "${NAMESPACE}" --timeout=180s >/dev/null 2>&1; then
    pass "Alloy operator pod is Ready"
else
    fail "Alloy operator pod is not Ready"
fi

alloys_json="$(kubectl get alloys -n "${NAMESPACE}" -o json 2>/dev/null || echo '{"items":[]}')"
total_alloys="$(jq -r '.items | length' <<<"${alloys_json}" 2>/dev/null || echo 0)"
ready_alloys="$(jq -r '[.items[] | select([.status.conditions[]? | select(.type=="Ready" and .status=="True")] | length > 0)] | length' <<<"${alloys_json}" 2>/dev/null || echo 0)"
kubectl get alloys -n "${NAMESPACE}" || true

echo "Alloy CRs Ready: ${ready_alloys}/${total_alloys} (expected at least 6: 3 chart collectors + 3 self-monitoring collectors)"
if [ "${total_alloys}" -ge 6 ] && [ "${ready_alloys}" -eq "${total_alloys}" ]; then
    pass "All ${total_alloys} Alloy custom resources are Ready"
else
    fail "Alloy custom resources are not all Ready (${ready_alloys}/${total_alloys})"
fi

section "Summary"
if [ "${failures}" -eq 0 ]; then
    echo -e "${GREEN}[PASS]${NC} Local observability deployment verified."
    exit 0
else
    echo -e "${RED}[FAIL]${NC} ${failures} verification check(s) failed."
    exit 1
fi
