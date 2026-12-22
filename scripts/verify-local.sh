#!/usr/bin/env bash

set -euo pipefail

# Colors
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
RED='\033[0;31m'
BLUE='\033[0;34m'
NC='\033[0m'

NAMESPACE="${MONITORING_NAMESPACE:-monitoring}"
ALLOY_READY_TIMEOUT="${ALLOY_READY_TIMEOUT:-120}"
ALLOY_POLL_INTERVAL="${ALLOY_POLL_INTERVAL:-5}"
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

# Alloy's status conditions are Initialized and Deployed, not Ready. A collector
# is healthy when its Alloy CR has Deployed=True and every workload/pod it owns
# (matched by the chart's app.kubernetes.io/instance label) is Ready.
alloy_collector_report() {
    local alloys_json pods_json workloads_json
    alloys_json="$(kubectl get alloys -n "${NAMESPACE}" -o json 2>/dev/null || echo '{"items":[]}')"
    pods_json="$(kubectl get pods -n "${NAMESPACE}" -o json 2>/dev/null || echo '{"items":[]}')"
    workloads_json="$(kubectl get deployments,statefulsets,daemonsets -n "${NAMESPACE}" -o json 2>/dev/null || echo '{"items":[]}')"

    jq -r --argjson pods "${pods_json}" --argjson workloads "${workloads_json}" '
        def pod_ready:
            any(.status.conditions[]?; .type == "Ready" and .status == "True");
        def workload_ready:
            ((.status.observedGeneration // 0) >= (.metadata.generation // 0)) and
            (if .kind == "Deployment" then
                ((.status.readyReplicas // 0) >= (.spec.replicas // 1)) and
                ((.status.availableReplicas // 0) >= (.spec.replicas // 1))
             elif .kind == "StatefulSet" then
                ((.status.readyReplicas // 0) >= (.spec.replicas // 1))
             elif .kind == "DaemonSet" then
                ((.status.desiredNumberScheduled // 0) > 0) and
                ((.status.numberReady // 0) >= (.status.desiredNumberScheduled // 0))
             else false
             end);
        .items[] as $cr
        | $cr.metadata.name as $name
        | ([$cr.status.conditions[]? | select(.type == "Deployed")][0]) as $deployed
        | ([$pods.items[] | select(
              (.metadata.labels["app.kubernetes.io/name"] // "") == "alloy"
              and (.metadata.labels["app.kubernetes.io/instance"] // "") == $name
          )]) as $cpods
        | ([$workloads.items[] | select(
              (.metadata.labels["app.kubernetes.io/name"] // "") == "alloy"
              and (.metadata.labels["app.kubernetes.io/instance"] // "") == $name
          )]) as $cworkloads
        | ([$cworkloads[] | select(workload_ready)] | length) as $workloads_ready
        | ([$cpods[] | select(pod_ready)] | length) as $pods_ready
        | [
            $name,
            (if $deployed == null then "missing"
             elif ($deployed.status // "") == "True" then "True"
             else ($deployed.status // "Unknown") end),
            (if $deployed == null then "no Deployed condition"
             else (([($deployed.reason // ""), ($deployed.message // "")]
                    | map(select(. != "")) | join(": "))
                   | gsub("[\t\r\n]+"; " ")
                   | if . == "" then "-" else . end)
             end),
            ($cworkloads | length),
            $workloads_ready,
            ($cpods | length),
            $pods_ready,
            (([$cworkloads[]
               | select(workload_ready | not)
               | ((.kind // "Workload") + "/" + (.metadata.name // "?")
                  + " (" + ((.status.readyReplicas // .status.numberReady // 0) | tostring)
                  + "/" + ((.spec.replicas // .status.desiredNumberScheduled // 0) | tostring)
                  + " Ready)")]
              + [$cpods[]
                 | select(pod_ready | not)
                 | ("pod/" + (.metadata.name // "?")
                    + " (" + (.status.phase // "Unknown") + ": "
                    + ([.status.conditions[]? | select(.status != "True")
                        | ((.type // "?") + "=" + (.status // "?"))] | join(", "))
                    + ")")]
             ) | map(gsub("[\t\r\n]+"; " ")) | if length == 0 then "-" else join("; ") end)
          ] | @tsv
    ' <<<"${alloys_json}" 2>/dev/null || true
}

alloy_ready=false
alloy_wait_announced=false
alloy_deadline=$((SECONDS + ALLOY_READY_TIMEOUT))
alloy_report=""
while :; do
    alloy_report="$(alloy_collector_report)"
    total_alloys=0
    healthy_alloys=0
    while IFS=$'\t' read -r cr_name deployed deployed_detail w_total w_ready p_total p_ready problem; do
        [ -z "${cr_name}" ] && continue
        total_alloys=$((total_alloys + 1))
        if [ "${deployed}" = "True" ] && [ "${w_total}" -gt 0 ] && [ "${w_ready}" -eq "${w_total}" ] && [ "${p_total}" -gt 0 ] && [ "${p_ready}" -eq "${p_total}" ]; then
            healthy_alloys=$((healthy_alloys + 1))
        fi
    done <<<"${alloy_report}"

    if [ "${total_alloys}" -ge 6 ] && [ "${healthy_alloys}" -eq "${total_alloys}" ]; then
        alloy_ready=true
        break
    fi
    if [ "${SECONDS}" -ge "${alloy_deadline}" ]; then
        break
    fi
    if [ "${alloy_wait_announced}" = false ]; then
        echo "Waiting up to ${ALLOY_READY_TIMEOUT}s for at least 6 Alloy collectors to be Deployed with Ready workloads and pods..."
        alloy_wait_announced=true
    fi
    sleep "${ALLOY_POLL_INTERVAL}"
done

kubectl get alloys -n "${NAMESPACE}" || true
echo "Alloy collectors healthy: ${healthy_alloys}/${total_alloys} (expected at least 6: 3 chart collectors + 3 self-monitoring collectors)"
if [ "${alloy_ready}" = true ]; then
    pass "All ${total_alloys} Alloy custom resources are Deployed with Ready workloads and pods"
else
    fail "Alloy custom resources are not all healthy (${healthy_alloys}/${total_alloys})"
    if [ "${total_alloys}" -lt 6 ]; then
        echo "  Expected at least 6 Alloy CRs, found ${total_alloys}."
    fi
    echo "  Per-collector status:"
    while IFS=$'\t' read -r cr_name deployed deployed_detail w_total w_ready p_total p_ready problem; do
        [ -z "${cr_name}" ] && continue
        if [ "${deployed}" = "True" ] && [ "${w_total}" -gt 0 ] && [ "${w_ready}" -eq "${w_total}" ] && [ "${p_total}" -gt 0 ] && [ "${p_ready}" -eq "${p_total}" ]; then
            echo "    [ok] ${cr_name}: Deployed=True; workloads ${w_ready}/${w_total} Ready; pods ${p_ready}/${p_total} Ready"
        else
            echo "    [NOT READY] ${cr_name}: Deployed=${deployed} (${deployed_detail}); workloads ${w_ready}/${w_total} Ready; pods ${p_ready}/${p_total} Ready"
            if [ "${w_total}" -eq 0 ]; then
                echo "      no workload found with labels app.kubernetes.io/name=alloy, app.kubernetes.io/instance=${cr_name}"
            fi
            if [ "${p_total}" -eq 0 ]; then
                echo "      no pod found with labels app.kubernetes.io/name=alloy, app.kubernetes.io/instance=${cr_name}"
            fi
            if [ "${problem}" != "-" ]; then
                echo "      not ready: ${problem}"
            fi
        fi
    done <<<"${alloy_report}"
fi

section "Summary"
if [ "${failures}" -eq 0 ]; then
    echo -e "${GREEN}[PASS]${NC} Local observability deployment verified."
    exit 0
else
    echo -e "${RED}[FAIL]${NC} ${failures} verification check(s) failed."
    exit 1
fi
