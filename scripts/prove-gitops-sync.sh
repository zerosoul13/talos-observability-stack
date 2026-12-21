#!/usr/bin/env bash
#
# Acceptance proof for the local GitOps loop (BRO-194 / G2):
# pushes a marker change to the GitOps-tracked branch, waits for Argo CD to
# auto-sync it into the cluster, then reverts and proves the revert also syncs.
#
# IMPORTANT: This script intentionally commits and pushes to the tracked
# branch (default `main`) of talos-observability-stack. Run it only from a
# clean checkout of that branch with push access. It restores the marker with
# `git revert` and pushes the revert by default; use --no-revert to keep the
# test commit.
#
# See docs/GITOPS.md.

set -euo pipefail

GREEN='\033[0;32m'
YELLOW='\033[1;33m'
RED='\033[0;31m'
BLUE='\033[0;34m'
NC='\033[0m'

log_info() { echo -e "${GREEN}[INFO]${NC} $1"; }
log_warn() { echo -e "${YELLOW}[WARN]${NC} $1"; }
log_error() { echo -e "${RED}[ERROR]${NC} $1"; }
log_step() {
    echo -e "\n${BLUE}===================================================${NC}"
    echo -e "${BLUE}$1${NC}"
    echo -e "${BLUE}===================================================${NC}\n"
}

SCRIPT_DIR="$( cd "$( dirname "${BASH_SOURCE[0]}" )" && pwd )"
REPO_ROOT="$( cd "${SCRIPT_DIR}/.." && pwd )"

PROOF_FILE="${GITOPS_PROOF_FILE:-${REPO_ROOT}/infrastructure/gitops/cluster/gitops-sync-proof-configmap.yaml}"
ARGOCD_NAMESPACE="${ARGOCD_NAMESPACE:-argocd}"
CONFIGMAP_NAME="${GITOPS_PROOF_CONFIGMAP:-gitops-sync-proof}"
TARGET_BRANCH="${GITOPS_TARGET_REVISION:-main}"
TIMEOUT_SECONDS="${PROOF_TIMEOUT_SECONDS:-240}"
POLL_SECONDS="${PROOF_POLL_SECONDS:-5}"
CHECK_SELF_HEAL=false
KEEP_CHANGE=false

usage() {
    cat <<EOF
Usage: $0 [--check-self-heal] [--no-revert] [--help]

Commits a unique marker to ${PROOF_FILE} on '${TARGET_BRANCH}', pushes it,
waits for Argo CD to auto-sync ConfigMap ${ARGOCD_NAMESPACE}/${CONFIGMAP_NAME},
then pushes a git revert and verifies the revert auto-syncs.

Options:
  --check-self-heal  After the marker syncs, delete the ConfigMap and prove
                     Argo CD self-heal recreates it with the same marker.
  --no-revert        Keep the proof commit on ${TARGET_BRANCH} (you must revert
                     manually afterwards).
  --help             Show this help.

Environment overrides:
  GITOPS_TARGET_REVISION        Branch tracked by the root app (default: main)
  GITOPS_PROOF_FILE             Proof ConfigMap manifest path
  PROOF_TIMEOUT_SECONDS         Per-sync wait timeout (default: 240)
  PROOF_POLL_SECONDS            Poll interval (default: 5)

Prerequisites: clean checkout on the tracked branch, push access, kubectl
access to the cluster, root Application already bootstrapped (make gitops-bootstrap).
EOF
}

for arg in "$@"; do
    case "${arg}" in
        --check-self-heal)
            CHECK_SELF_HEAL=true
            ;;
        --no-revert)
            KEEP_CHANGE=true
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            log_error "Unknown option: ${arg} (use --help)"
            exit 1
            ;;
    esac
done

for cmd in kubectl git sed; do
    if ! command -v "${cmd}" >/dev/null 2>&1; then
        log_error "${cmd} is not installed."
        exit 1
    fi
done

live_marker() {
    kubectl -n "${ARGOCD_NAMESPACE}" get configmap "${CONFIGMAP_NAME}" -o jsonpath='{.data.marker}' 2>/dev/null || true
}

wait_for_marker() {
    local expected=$1
    local deadline=$(( $(date +%s) + TIMEOUT_SECONDS ))
    local observed=""
    while [ "$(date +%s)" -lt "${deadline}" ]; do
        observed="$(live_marker)"
        if [ "${observed}" = "${expected}" ]; then
            return 0
        fi
        sleep "${POLL_SECONDS}"
    done
    return 1
}

root_status() {
    kubectl -n "${ARGOCD_NAMESPACE}" get application root \
        -o jsonpath='sync={.status.sync.status} health={.status.health.status} revision={.status.sync.revision}' 2>/dev/null || true
}

log_step "GitOps auto-sync proof (branch: ${TARGET_BRANCH})"

if ! kubectl cluster-info >/dev/null 2>&1; then
    log_error "Kubernetes API is not reachable with the current kubeconfig."
    exit 1
fi
if ! kubectl -n "${ARGOCD_NAMESPACE}" get application root >/dev/null 2>&1; then
    log_error "Root Application not found in namespace '${ARGOCD_NAMESPACE}'. Run ./scripts/bootstrap-argocd.sh first."
    exit 1
fi
if [ ! -f "${PROOF_FILE}" ]; then
    log_error "Proof manifest not found: ${PROOF_FILE}"
    exit 1
fi

current_branch="$(git -C "${REPO_ROOT}" rev-parse --abbrev-ref HEAD)"
if [ "${current_branch}" != "${TARGET_BRANCH}" ]; then
    log_error "Checkout is on branch '${current_branch}', but the proof pushes to '${TARGET_BRANCH}'."
    log_info "Check out '${TARGET_BRANCH}' (and pull) before running this proof, or set GITOPS_TARGET_REVISION to match."
    exit 1
fi
if [ -n "$(git -C "${REPO_ROOT}" status --porcelain)" ]; then
    log_error "Working tree is not clean. Commit or stash changes before running the proof."
    git -C "${REPO_ROOT}" status --short
    exit 1
fi

log_info "Fetching origin/${TARGET_BRANCH} and fast-forwarding..."
git -C "${REPO_ROOT}" fetch origin "${TARGET_BRANCH}" >/dev/null
if ! git -C "${REPO_ROOT}" pull --ff-only origin "${TARGET_BRANCH}" >/dev/null; then
    log_error "Could not fast-forward '${TARGET_BRANCH}'. Reconcile the branch manually and retry."
    exit 1
fi

previous_marker="$(sed -nE 's/^  marker: "([^"]*)"$/\1/p' "${PROOF_FILE}" | head -n1)"
if [ -z "${previous_marker}" ]; then
    log_error "Could not read data.marker from ${PROOF_FILE}"
    exit 1
fi
log_info "Git marker before proof: '${previous_marker}'"

live_before="$(live_marker)"
if [ "${live_before}" != "${previous_marker}" ]; then
    log_warn "Live marker '${live_before}' differs from Git marker '${previous_marker}'; waiting for convergence first..."
    if ! wait_for_marker "${previous_marker}"; then
        log_error "Cluster did not converge to Git marker '${previous_marker}' within ${TIMEOUT_SECONDS}s. Run ./scripts/verify-gitops.sh."
        exit 1
    fi
fi
log_info "Live marker matches Git before proof: '${live_before}'"

new_marker="proof-$(date -u +%Y%m%dT%H%M%SZ)-$$"
log_step "1/3 Pushing Git change: marker -> '${new_marker}'"
sed -i -E "s|^  marker: \"[^\"]*\"$|  marker: \"${new_marker}\"|" "${PROOF_FILE}"
if ! grep -q "marker: \"${new_marker}\"" "${PROOF_FILE}"; then
    git -C "${REPO_ROOT}" checkout -- "${PROOF_FILE}"
    log_error "Failed to update data.marker in ${PROOF_FILE}"
    exit 1
fi
if [ "$(git -C "${REPO_ROOT}" diff --numstat -- "${PROOF_FILE}" | wc -l)" -eq 0 ]; then
    git -C "${REPO_ROOT}" checkout -- "${PROOF_FILE}"
    log_error "Proof change produced no diff."
    exit 1
fi
git -C "${REPO_ROOT}" add "${PROOF_FILE}"
git -C "${REPO_ROOT}" commit -q -m "test(gitops): prove Git auto-sync marker ${new_marker} (BRO-194)"
commit_sha="$(git -C "${REPO_ROOT}" rev-parse --short HEAD)"
push_epoch="$(date +%s)"
if ! git -C "${REPO_ROOT}" push origin "${TARGET_BRANCH}" >/dev/null 2>&1; then
    log_warn "Push failed; rolling back the local proof commit."
    git -C "${REPO_ROOT}" reset --hard HEAD~1 >/dev/null
    log_error "Could not push to origin/${TARGET_BRANCH}. Check git credentials/access and retry."
    exit 1
fi
log_info "Pushed ${commit_sha} to origin/${TARGET_BRANCH}. Waiting up to ${TIMEOUT_SECONDS}s for Argo CD auto-sync (poll interval 30-40s)..."

if ! wait_for_marker "${new_marker}"; then
    log_error "AUTO-SYNC PROOF FAILED: ConfigMap ${ARGOCD_NAMESPACE}/${CONFIGMAP_NAME} did not show marker '${new_marker}' within ${TIMEOUT_SECONDS}s."
    log_info "Root Application status: $(root_status)"
    log_warn "Proof commit ${commit_sha} is still on origin/${TARGET_BRANCH}. Revert it manually:"
    echo "  git revert --no-edit ${commit_sha} && git push origin ${TARGET_BRANCH}"
    exit 1
fi
sync_seconds=$(( $(date +%s) - push_epoch ))
log_info "AUTO-SYNC PROVEN: ConfigMap ${ARGOCD_NAMESPACE}/${CONFIGMAP_NAME} data.marker='${new_marker}' observed ${sync_seconds}s after push (commit ${commit_sha})."
log_info "Root Application status: $(root_status)"

if [ "${CHECK_SELF_HEAL}" = true ]; then
    log_step "2a/3 Checking self-heal (delete ConfigMap, expect Argo CD to recreate it)"
    heal_epoch="$(date +%s)"
    kubectl -n "${ARGOCD_NAMESPACE}" delete configmap "${CONFIGMAP_NAME}" --ignore-not-found >/dev/null
    if ! wait_for_marker "${new_marker}"; then
        log_error "SELF-HEAL PROOF FAILED: ConfigMap was not recreated with marker '${new_marker}' within ${TIMEOUT_SECONDS}s."
        exit 1
    fi
    heal_seconds=$(( $(date +%s) - heal_epoch ))
    log_info "SELF-HEAL PROVEN: ConfigMap recreated with marker '${new_marker}' ${heal_seconds}s after deletion."
fi

if [ "${KEEP_CHANGE}" = true ]; then
    log_step "2/3 Keeping proof commit (--no-revert)"
    log_warn "Proof commit ${commit_sha} remains on origin/${TARGET_BRANCH}. Restore with:"
    echo "  git revert --no-edit ${commit_sha} && git push origin ${TARGET_BRANCH}"
    exit 0
fi

log_step "2/3 Reverting the proof change in Git"
git -C "${REPO_ROOT}" revert --no-edit HEAD >/dev/null
revert_sha="$(git -C "${REPO_ROOT}" rev-parse --short HEAD)"
revert_epoch="$(date +%s)"
if ! git -C "${REPO_ROOT}" push origin "${TARGET_BRANCH}" >/dev/null 2>&1; then
    log_error "Created local revert ${revert_sha} but could not push it to origin/${TARGET_BRANCH}."
    log_info "Push it manually: git -C ${REPO_ROOT} push origin ${TARGET_BRANCH}"
    exit 1
fi
log_info "Pushed revert ${revert_sha}. Waiting up to ${TIMEOUT_SECONDS}s for Argo CD to restore marker '${previous_marker}'..."

if ! wait_for_marker "${previous_marker}"; then
    log_error "REVERT SYNC FAILED: ConfigMap ${ARGOCD_NAMESPACE}/${CONFIGMAP_NAME} did not return to marker '${previous_marker}' within ${TIMEOUT_SECONDS}s."
    log_info "Root Application status: $(root_status)"
    exit 1
fi
revert_seconds=$(( $(date +%s) - revert_epoch ))
log_info "REVERT SYNC PROVEN: marker restored to '${previous_marker}' ${revert_seconds}s after pushing revert ${revert_sha}."

log_step "3/3 Result"
log_info "PASS: Git change auto-synced into the cluster and the revert auto-synced back."
log_info "Root Application status: $(root_status)"
