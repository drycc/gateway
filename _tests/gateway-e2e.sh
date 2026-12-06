#!/usr/bin/env bash
# Gateway component E2E orchestrator (kind).
#
# Usage:
#   _tests/gateway-e2e.sh --list
#   _tests/gateway-e2e.sh [--only <scenario>]
#
# Environment:
#   PROFILE=core|extended  scenario profile (default: core)
#   E2E_REUSE=1            reuse a fixed kind cluster for development
#   E2E_KEEP=1             keep the cluster and artifacts when the run fails
#   E2E_ONLY=<scenario>    run one scenario
#   DEV_REGISTRY           image registry coordinates (see _tests/README.md)
#   KIND_VERSION           pinned kind release (default: v0.32.0)
#   EG_CHARTS_URL          OCI registry for Envoy Gateway charts
#                          (default: oci://docker.io/envoyproxy)
#   ENVOY_GATEWAY_VERSION  pinned Envoy Gateway release (default: v1.10.0)
#   ECHO_IMAGE             pinned echo backend image preloaded into kind
#   EG_CONTROLLER_IMAGE    EG control-plane image preloaded into kind
#   EG_ENVOY_IMAGE         Envoy data-plane image preloaded into kind
#                          (see _tests/README.md for defaults)
#
# Scenario names use hyphens everywhere the user sees them; they map to
# scenario_<underscored> shell functions below.
set -Eeuo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO_ROOT=$(cd "$SCRIPT_DIR/.." && pwd)
# shellcheck source=/dev/null
source "$SCRIPT_DIR/e2e_lib.sh"

PROFILE=${PROFILE:-core}
E2E_REUSE=${E2E_REUSE:-0}
E2E_KEEP=${E2E_KEEP:-0}
E2E_ONLY=${E2E_ONLY:-}
DEV_REGISTRY=${DEV_REGISTRY:-registry.drycc.cc}
export DEV_REGISTRY REPO_ROOT
export PROFILE E2E_REUSE E2E_KEEP E2E_ONLY

CLUSTER=${CLUSTER:-$(e2e_cluster_name)}
if [ "$E2E_REUSE" = "1" ]; then
  mkdir -p "$HOME/.cache/drycc-gateway-e2e"
  export KUBECONFIG=${KUBECONFIG:-$HOME/.cache/drycc-gateway-e2e/kubeconfig-$CLUSTER}
else
  export KUBECONFIG=${KUBECONFIG:-$E2E_TMP/kubeconfig}
fi
export CLUSTER KUBECONFIG
export PATH="$E2E_TMP/bin:$PATH"

# Scenario registry. Core covers the Envoy Gateway install and the Gateway
# API programming assertions; routing, TLS, and upgrade scenarios land in
# later tasks. Scenario names map to scenario_<name> functions below.
CORE_SCENARIOS=(install programming)
EXTENDED_SCENARIOS=()

scenario_install() {
  install_gateway_crds
  install_envoy_gateway
  install_gateway_class
  install_chart
  install_echo_backend
}

scenario_programming() {
  wait_for 300 gatewayclass_accepted \
    || fail "GatewayClass/eg did not reach Accepted=True within 300s"
  log "GatewayClass/eg Accepted=True"
  wait_for 300 gateway_accepted_programmed \
    || fail "Gateway/drycc-gateway did not reach Accepted=True and Programmed=True within 300s"
  log "Gateway/drycc-gateway Accepted=True Programmed=True"
  wait_for 300 listenerset_accepted_with_echo_listener \
    || fail "ListenerSet/drycc-listenerset not Accepted=True with listener http-80-e2e-echo within 300s"
  log "ListenerSet/drycc-listenerset Accepted=True with http-80-e2e-echo"
  wait_for 300 httproute_parents_ready \
    || fail "HTTPRoute/e2e-echo parents not all Accepted=True and ResolvedRefs=True within 300s"
  log "HTTPRoute/e2e-echo all parents Accepted=True ResolvedRefs=True"
  wait_for 300 envoy_dataplane_ready \
    || fail "Envoy data-plane Deployment/Service for drycc-gateway not Ready within 300s"
  log "Envoy data-plane Deployment/Service Ready"
}

selected_scenarios() {
  local all=("${CORE_SCENARIOS[@]+"${CORE_SCENARIOS[@]}"}")
  if [ "$PROFILE" = "extended" ]; then
    all+=("${EXTENDED_SCENARIOS[@]+"${EXTENDED_SCENARIOS[@]}"}")
  fi
  if [ -n "$E2E_ONLY" ]; then
    printf '%s\n' "$E2E_ONLY"
    return
  fi
  printf '%s\n' "${all[@]+"${all[@]}"}"
}

run_scenario() {
  local name=$1
  local function_name="scenario_${name//-/_}"
  if ! declare -F "$function_name" > /dev/null; then
    fail "unknown scenario: $name"
  fi
  log "scenario $name"
  "$function_name"
  log "PASS $name"
}

main() {
  if [ "${1:-}" = "--list" ]; then
    selected_scenarios
    # --list never creates a cluster; drop only a temp dir this run owns.
    if [ "${E2E_TMP_OWNED:-0}" = "1" ]; then
      rm -rf "$E2E_TMP"
    fi
    return
  fi
  if [ "${1:-}" = "--only" ]; then
    E2E_ONLY=${2:?scenario name required}
    export E2E_ONLY
  fi

  trap cleanup EXIT
  # dump_diagnostics disables errexit while collecting; exit immediately so
  # a failing command cannot let the run continue past the first failure.
  trap 'dump_diagnostics; exit 1' ERR

  local scenario
  while IFS= read -r scenario; do
    [ -n "$scenario" ] || continue
    if ! declare -F "scenario_${scenario//-/_}" > /dev/null; then
      fail "unknown scenario: $scenario"
    fi
  done < <(selected_scenarios)

  prepare_environment

  while IFS= read -r scenario; do
    [ -n "$scenario" ] || continue
    run_scenario "$scenario"
  done < <(selected_scenarios)
}

main "$@"
