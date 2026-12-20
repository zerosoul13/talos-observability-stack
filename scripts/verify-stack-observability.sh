#!/usr/bin/env bash
# Verify BRO-197 Kubernetes observability wiring on a live Talos cluster.
#
# Checks:
#   * Alloy operator CR is Ready and rendered Alloy config contains the
#     Kubernetes service discovery rules for the five Graphite endpoints;
#   * the cluster Prometheus has up == 1 targets for the five stack contract
#     jobs (carbon-relay-rs, go-carbon-rs, graphite-api-rs, graphite-web,
#     clickhouse) and the platform jobs (prometheus, grafana, alloy);
#   * contract series are landing in cluster Prometheus;
#   * the platform Grafana is healthy and provisions the four stack dashboards;
#   * the `graphite` namespace does not run its own Prometheus/Grafana/Alloy.
#
# Requires: kubectl, jq. The Graphite stack (BRO-196) must already be deployed
# and scraped for the target checks to pass.
set -euo pipefail

GREEN='\033[0;32m'
YELLOW='\033[1;33m'
RED='\033[0;31m'
BLUE='\033[0;34m'
NC='\033[0m'

MONITORING_NAMESPACE="${MONITORING_NAMESPACE:-monitoring}"
GRAPHITE_STACK_NAMESPACE="${GRAPHITE_STACK_NAMESPACE:-graphite}"
STACK_JOBS=(carbon-relay-rs go-carbon-rs graphite-api-rs graphite-web clickhouse)
PLATFORM_JOBS=(prometheus grafana alloy)
STACK_DASHBOARDS=(graphite-golden stack-health clickhouse-incoming system-health)

failures=0
passes=0
skips=0

section() {
    echo -e "\n${BLUE}================================================================${NC}"
    echo -e "${BLUE}$1${NC}"
    echo -e "${BLUE}================================================================${NC}"
}
pass() { echo -e "${GREEN}[PASS]${NC} $1"; passes=$((passes + 1)); }
fail() { echo -e "${RED}[FAIL]${NC} $1"; failures=$((failures + 1)); }
warn() { echo -e "${YELLOW}[WARN]${NC} $1"; }
skip() { echo -e "${YELLOW}[SKIP]${NC} $1"; skips=$((skips + 1)); }

require_command() {
    local cmd=$1
    if ! command -v "${cmd}" >/dev/null 2>&1; then
        echo -e "${RED}[ERROR]${NC} ${cmd} is not installed. $2" >&2
        exit 1
    fi
}

require_command kubectl "Install kubectl: https://kubernetes.io/docs/tasks/tools/"
require_command jq "Install jq: https://jqlang.org/download/"

section "Cluster connectivity"
if kubectl cluster-info >/dev/null 2>&1; then
    pass "Kubernetes API is reachable"
else
    fail "Kubernetes API is not reachable"
    exit 1
fi

section "Alloy operator wiring"
alloy_cr_json="$(kubectl get alloy -n "${MONITORING_NAMESPACE}" alloy-alloy-metrics -o json 2>/dev/null || true)"
if [ -n "${alloy_cr_json}" ]; then
    ready="$(jq -r '[.status.conditions[]? | select(.type=="Ready" and .status=="True")] | length' <<<"${alloy_cr_json}" 2>/dev/null || echo 0)"
    if [ "${ready}" -ge 1 ]; then
        pass "Alloy CR alloy-alloy-metrics is Ready"
    else
        fail "Alloy CR alloy-alloy-metrics is not Ready"
    fi
else
    fail "Alloy CR alloy-alloy-metrics not found in namespace ${MONITORING_NAMESPACE}"
fi

alloy_cfg="$(kubectl get configmap -n "${MONITORING_NAMESPACE}" alloy-alloy-metrics -o jsonpath='{.data.config\.alloy}' 2>/dev/null || true)"
if [ -z "${alloy_cfg}" ]; then
    fail "ConfigMap alloy-alloy-metrics has no config.alloy"
else
    if grep -q 'discovery.kubernetes "brownfield_services"' <<<"${alloy_cfg}" \
        && grep -q 'role = "service"' <<<"${alloy_cfg}"; then
        pass "Alloy config uses discovery.kubernetes role=service"
    else
        fail "Alloy config does not contain the Kubernetes service discovery block"
    fi
    for entry in "ingest;9100" "carbon-relay;9110" "graphite-api;9112" "graphite-web-exporter;9113" "clickhouse;9363"; do
        if grep -q "${entry}" <<<"${alloy_cfg}"; then
            pass "Alloy discovery keeps ${entry}"
        else
            fail "Alloy discovery is missing ${entry}"
        fi
    done
    for mapping in \
        "replacement   = \"go-carbon-rs\"" \
        "replacement   = \"carbon-relay-rs\"" \
        "replacement   = \"graphite-api-rs\"" \
        "replacement   = \"graphite-web\"" \
        "replacement   = \"clickhouse\""; do
        if grep -qF "${mapping}" <<<"${alloy_cfg}"; then
            pass "Alloy maps target job label: ${mapping#replacement   = }"
        else
            fail "Alloy config is missing job mapping: ${mapping}"
        fi
    done
    if grep -q 'prometheus.remote_write.prometheus.receiver' <<<"${alloy_cfg}"; then
        pass "Alloy forwards scrapes to cluster Prometheus remote-write receiver"
    else
        fail "Alloy config does not reference prometheus.remote_write.prometheus.receiver"
    fi
fi

section "Cluster Prometheus scrape targets"
prom_query() {
    local expr="$1"
    local encoded
    encoded="$(jq -rn --arg v "${expr}" '$v|@uri')"
    kubectl get --raw "/api/v1/namespaces/${MONITORING_NAMESPACE}/services/http:prometheus:9090/proxy/api/v1/query?query=${encoded}" 2>/dev/null
}

check_job_up() {
    local job="$1"
    local json count down instances
    json="$(prom_query "up{job=\"${job}\"}")" || true
    if ! jq -e '.status == "success"' >/dev/null 2>&1 <<<"${json}"; then
        fail "Prometheus query failed for job=${job}"
        return
    fi
    count="$(jq -r '.data.result | length' <<<"${json}")"
    if [ "${count}" -eq 0 ]; then
        fail "No Prometheus targets discovered for job=${job}"
        return
    fi
    down="$(jq -r '[.data.result[] | select(.value[1] != "1")] | length' <<<"${json}")"
    instances="$(jq -r '[.data.result[] | "\(.metric.instance // .metric.job)=\(.value[1])"] | join(", ")' <<<"${json}")"
    if [ "${down}" -eq 0 ]; then
        pass "job=${job} has ${count} target(s), all up (${instances})"
    else
        fail "job=${job} has ${down}/${count} target(s) down (${instances})"
    fi
}

for job in "${STACK_JOBS[@]}" "${PLATFORM_JOBS[@]}"; do
    check_job_up "${job}"
done

check_series() {
    local label="$1" expr="$2" json count
    json="$(prom_query "${expr}")" || true
    if ! jq -e '.status == "success"' >/dev/null 2>&1 <<<"${json}"; then
        fail "Prometheus query failed for ${label}"
        return
    fi
    count="$(jq -r '.data.result | length' <<<"${json}")"
    if [ "${count}" -gt 0 ]; then
        pass "series present: ${label}"
    else
        fail "series missing in cluster Prometheus: ${label}"
    fi
}

section "Contract series in cluster Prometheus"
check_series "go-carbon-rs build info" 'brownfield_ingest_build_info{job="go-carbon-rs"}'
check_series "go-carbon-rs accepted points" 'brownfield_ingest_points_accepted_total'
check_series "carbon-relay-rs build info" 'carbon_relay_build_info{job="carbon-relay-rs"}'
check_series "carbon-relay-rs accepted points" 'carbon_relay_points_accepted_total'
check_series "graphite-api-rs build info" 'brownfield_graphite_api_build_info{job="graphite-api-rs"}'
check_series "graphite-api-rs HTTP requests" 'brownfield_graphite_api_http_requests_total'
check_series "graphite-web exporter probe" 'graphite_web_up{job="graphite-web"}'
check_series "clickhouse Prometheus endpoint" 'ClickHouse_Info{job="clickhouse"}'
check_series "prometheus build info" 'prometheus_build_info{job="prometheus"}'
check_series "grafana metrics" 'grafana_build_info{job="grafana"}'
check_series "alloy self metrics" 'alloy_build_info{job="alloy"}'

section "Platform Grafana dashboards"
grafana_get() {
    local path="$1"
    kubectl get --raw "/api/v1/namespaces/${MONITORING_NAMESPACE}/services/http:grafana:3000/proxy${path}" 2>/dev/null
}

health_json="$(grafana_get "/api/health")" || true
if jq -e '.database == "ok"' >/dev/null 2>&1 <<<"${health_json}"; then
    pass "Grafana /api/health reports database ok"
else
    fail "Grafana /api/health did not report database ok"
fi

search_json="$(grafana_get "/api/search?type=dash-db")" || true
if jq -e 'type == "array"' >/dev/null 2>&1 <<<"${search_json}"; then
    for uid in "${STACK_DASHBOARDS[@]}"; do
        if jq -e --arg uid "${uid}" 'any(.[]; .uid == $uid)' >/dev/null 2>&1 <<<"${search_json}"; then
            title="$(jq -r --arg uid "${uid}" '.[] | select(.uid == $uid) | .title' <<<"${search_json}" | head -n 1)"
            pass "Grafana provisions dashboard uid=${uid} (${title})"
        else
            fail "Grafana is missing dashboard uid=${uid}"
        fi
    done
else
    fail "Grafana /api/search did not return a dashboard list"
fi

section "Single observability layer in k8s mode"
if kubectl get namespace "${GRAPHITE_STACK_NAMESPACE}" >/dev/null 2>&1; then
    embedded="$(kubectl get pods -n "${GRAPHITE_STACK_NAMESPACE}" -o json 2>/dev/null \
        | jq -r '.items[] | select((.metadata.labels.app // "") == "prometheus" or (.metadata.labels.app // "") == "grafana" or (.metadata.labels.app // "") == "alloy" or (.metadata.name | test("^(prometheus|grafana|alloy)(-|$)"))) | .metadata.name' 2>/dev/null || true)"
    if [ -z "${embedded}" ]; then
        pass "namespace ${GRAPHITE_STACK_NAMESPACE} runs no stack-local Prometheus/Grafana/Alloy pods"
    else
        fail "namespace ${GRAPHITE_STACK_NAMESPACE} appears to run stack-local observability pods: ${embedded}"
    fi
else
    skip "namespace ${GRAPHITE_STACK_NAMESPACE} does not exist yet (stack not deployed)"
fi

section "Summary"
echo "passed=${passes} failed=${failures} skipped=${skips}"
if [ "${failures}" -eq 0 ]; then
    echo -e "${GREEN}[PASS]${NC} Stack observability wiring verified."
    exit 0
else
    echo -e "${RED}[FAIL]${NC} ${failures} check(s) failed."
    exit 1
fi
