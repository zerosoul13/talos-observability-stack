#!/usr/bin/env bash
# Static and render-time validation for BRO-197 stack observability wiring.
#
# Required in this repo: bash, python3.
# Optional (enabled when available / set):
#   HELM_BIN or helm on PATH + K8S_MONITORING_CHART_DIR  -> helm template the
#       pinned k8s-monitoring chart values and assert the rendered Alloy config
#   ALLOY_BIN -> validate the rendered Alloy config with `alloy validate`
#   GRAPHITE_RS_STACK_DIR -> check grafana-stack-dashboards.yaml matches the
#       canonical dashboards in graphite-rs-stack
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
FAILURES=0

pass() { echo "[PASS] $1"; }
fail() { echo "[FAIL] $1"; FAILURES=$((FAILURES + 1)); }
skip() { echo "[SKIP] $1"; }

require_command() {
    if ! command -v "$1" >/dev/null 2>&1; then
        echo "[ERROR] $1 is required. $2" >&2
        exit 1
    fi
}

require_command bash ""
require_command python3 "Install python3."

for script in \
    "${SCRIPT_DIR}/sync-stack-dashboards.sh" \
    "${SCRIPT_DIR}/deploy-observability.sh" \
    "${SCRIPT_DIR}/verify-stack-observability.sh" \
    "${REPO_ROOT}/infrastructure/observability/alloy-helm-install.sh" \
    "${SCRIPT_DIR}/bootstrap-local.sh" \
    "${SCRIPT_DIR}/verify-local.sh"; do
    if bash -n "${script}"; then
        pass "bash -n $(basename "${script}")"
    else
        fail "bash -n $(basename "${script}")"
    fi
done

for script in "${SCRIPT_DIR}/check-stack-observability.py" "${SCRIPT_DIR}/evidence-stack-observability.py"; do
    if python3 -m py_compile "${script}"; then
        pass "python3 -m py_compile $(basename "${script}")"
    else
        fail "python3 -m py_compile $(basename "${script}")"
    fi
done

if python3 "${SCRIPT_DIR}/check-stack-observability.py"; then
    pass "check-stack-observability.py"
else
    fail "check-stack-observability.py"
fi

if [ -n "${GRAPHITE_RS_STACK_DIR:-}" ]; then
    if "${SCRIPT_DIR}/sync-stack-dashboards.sh" --check; then
        pass "grafana-stack-dashboards.yaml matches graphite-rs-stack"
    else
        fail "grafana-stack-dashboards.yaml drift check"
    fi
else
    skip "GRAPHITE_RS_STACK_DIR not set; skipping dashboard drift check"
fi

HELM="${HELM_BIN:-$(command -v helm || true)}"
if [ -n "${K8S_MONITORING_CHART_DIR:-}" ] && [ -n "${HELM}" ] && [ -x "${HELM}" ]; then
    TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/bro197-render.XXXXXX")"
    trap 'rm -rf "${TMP_DIR}"' EXIT
    if "${HELM}" template alloy "${K8S_MONITORING_CHART_DIR}" \
        --namespace monitoring \
        -f "${REPO_ROOT}/infrastructure/observability/alloy-values.yaml" \
        > "${TMP_DIR}/rendered.yaml"; then
        pass "helm template k8s-monitoring 3.5.5 with alloy-values.yaml"
    else
        fail "helm template k8s-monitoring 3.5.5 with alloy-values.yaml"
        exit 1
    fi

    if python3 - "${TMP_DIR}/rendered.yaml" "${TMP_DIR}/config.alloy" <<'PY'
import re
import sys
from pathlib import Path

rendered = Path(sys.argv[1]).read_text()
docs = re.split(r"\n---\n", rendered)
config = None
for doc in docs:
    if "kind: ConfigMap" in doc and "name: alloy-alloy-metrics" in doc:
        body = doc.split("config.alloy: |\n", 1)[1]
        lines = []
        for line in body.splitlines():
            if line.startswith("    "):
                lines.append(line[4:])
            elif line.strip() == "":
                lines.append("")
            else:
                break
        config = "\n".join(lines) + "\n"
        break
if config is None:
    print("[FAIL] rendered chart has no alloy-alloy-metrics ConfigMap")
    sys.exit(1)
Path(sys.argv[2]).write_text(config)

checks = {
    "discovery.kubernetes brownfield_services": 'discovery.kubernetes "brownfield_services"' in config,
    "service role": 'role = "service"' in config,
    "five service/port rules": all(x in config for x in ["ingest;9100", "carbon-relay;9110", "graphite-api;9112", "graphite-web-exporter;9113", "clickhouse;9363"]),
    "go-carbon-rs job": 'replacement   = "go-carbon-rs"' in config,
    "carbon-relay-rs job": 'replacement   = "carbon-relay-rs"' in config,
    "graphite-api-rs job": 'replacement   = "graphite-api-rs"' in config,
    "graphite-web job": 'replacement   = "graphite-web"' in config,
    "clickhouse job": 'replacement   = "clickhouse"' in config,
    "prometheus remote-write receiver": "prometheus.remote_write.prometheus.receiver" in config,
    "prometheus exporter self alloy": 'prometheus.exporter.self "alloy"' in config,
    "platform services job prometheus": 'replacement   = "prometheus"' in config,
    "platform services job grafana": 'replacement   = "grafana"' in config,
    "cadvisor contract job": 'job_name = "integrations/cadvisor"' in config,
    "cadvisor container->name rule": 'source_labels = ["container"]' in config and 'target_label  = "name"' in config,
    "node exporter contract job": 'job_name = "integrations/unix"' in config,
    "node exporter disk/load allow list": "node_load1" in config and "node_disk_read_bytes_total" in config,
}
failed = [name for name, ok in checks.items() if not ok]
for name in checks:
    print(("[PASS] " if checks[name] else "[FAIL] ") + "rendered Alloy config: " + name)
sys.exit(1 if failed else 0)
PY
    then
        pass "rendered Alloy config assertions"
    else
        fail "rendered Alloy config assertions"
    fi

    if [ -n "${ALLOY_BIN:-}" ] && [ -x "${ALLOY_BIN}" ]; then
        if "${ALLOY_BIN}" validate "${TMP_DIR}/config.alloy"; then
            pass "alloy validate rendered config.alloy"
        else
            fail "alloy validate rendered config.alloy"
        fi
    else
        skip "ALLOY_BIN not set; skipping alloy validate"
    fi
else
    skip "K8S_MONITORING_CHART_DIR/helm not available; skipping chart render validation"
fi

if [ "${FAILURES}" -eq 0 ]; then
    echo "[PASS] All stack observability tests passed."
    exit 0
fi
echo "[FAIL] ${FAILURES} stack observability test(s) failed."
exit 1
