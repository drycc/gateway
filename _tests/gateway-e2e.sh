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
#   KIND_VERSION           pinned kind release (default: v0.32.0)
#   EG_CHARTS_URL          OCI registry for Envoy Gateway charts
#                          (default: oci://docker.io/envoyproxy)
#   ENVOY_GATEWAY_VERSION  pinned Envoy Gateway release (default: v1.10.0)
#   ECHO_IMAGE             pinned echo backend image preloaded into kind
#   EG_CONTROLLER_IMAGE    EG control-plane image preloaded into kind
#   EG_ENVOY_IMAGE         Envoy data-plane image preloaded into kind
#                          (see _tests/README.md for defaults)
#   CERT_MANAGER_VERSION   pinned cert-manager release (default: v1.21.3)
#   CM_CHARTS_URL          OCI registry for the cert-manager chart
#                          (default: oci://quay.io/jetstack/charts)
#   PORT_FORWARD_TLS_LOCAL_PORT  local port for the HTTPS forward (default 18443)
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
export REPO_ROOT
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

# Scenario registry. Core covers the Envoy Gateway install, the Gateway API
# programming assertions, and live HTTP routing through Envoy. Extended adds
# upgrade (route add/remove idempotency) then tls (cert-manager issuance +
# HTTPS routing). upgrade runs before tls so the test-only selfSigned Issuer
# the tls scenario substitutes is never reverted by a later helm upgrade.
# Scenario names map to scenario_<name> functions below.
CORE_SCENARIOS=(install programming http-routing)
EXTENDED_SCENARIOS=(upgrade tls)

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

scenario_http_routing() {
  local expected
  expected=$(echo_expected_text)
  port_forward_envoy
  # Positive: the echo hostname must return the exact backend body.
  assert_http_body echo.example.test "$expected" "http-routing"
  # Negative: an unknown hostname must be rejected with 404.
  assert_http_404 nope.example.test "http-routing"
}

# scenario_upgrade: route add/remove idempotency. It is self-contained: the
# base install helpers are idempotent, so E2E_ONLY=upgrade works on a fresh
# cluster as well as after the core scenarios. It runs before tls in the
# extended profile so the chart upgrades here (cert-manager off) never revert
# the test-only selfSigned Issuer the tls scenario substitutes later.
#
# Each round adds a second app (e2e-echo-2) with helm upgrade, asserts its
# HTTPRoute is Accepted/ResolvedRefs, the Gateway stays Programmed, and live
# traffic reaches both apps; then removes it again, asserts the route is gone
# (NotFound), the surviving app keeps its Helm release label and programming,
# and the removed hostname now 404s. The add/remove pair runs twice to prove
# repeated upgrades cause no ownership or programming regression.
scenario_upgrade() {
  install_gateway_crds
  install_envoy_gateway
  install_gateway_class
  install_chart
  install_echo_backend
  install_echo_backend_2

  wait_gateway_programmed "after base install "
  wait_for 300 envoy_dataplane_ready \
    || fail "Envoy data-plane Deployment/Service not Ready after base install within 300s"
  local expected expected2
  expected=$(echo_expected_text)
  expected2=$(echo_expected_text echo-2.yaml)
  port_forward_envoy

  local round
  for round in 1 2; do
    log "upgrade round $round: add e2e-echo-2"
    upgrade_chart "$REPO_ROOT/_tests/values-upgrade.yaml"
    wait_gateway_programmed "after adding e2e-echo-2 (round $round) "
    wait_for 300 httproute_parents_ready e2e-echo-2 \
      || fail "HTTPRoute/e2e-echo-2 parents not all Accepted=True and ResolvedRefs=True within 300s (round $round add)"
    log "HTTPRoute/e2e-echo-2 all parents Accepted=True ResolvedRefs=True (round $round)"
    assert_http_body echo2.example.test "$expected2" "upgrade round $round add"
    assert_http_body echo.example.test "$expected" "upgrade round $round add (surviving app)"

    log "upgrade round $round: remove e2e-echo-2"
    upgrade_chart "$REPO_ROOT/_tests/values.yaml"
    wait_gateway_programmed "after removing e2e-echo-2 (round $round) "
    wait_for 300 httproute_absent e2e-echo-2 \
      || fail "HTTPRoute/e2e-echo-2 still present within 300s after removal (round $round)"
    log "HTTPRoute/e2e-echo-2 deleted (round $round)"
    wait_for 300 httproute_parents_ready e2e-echo \
      || fail "HTTPRoute/e2e-echo parents not all Accepted=True and ResolvedRefs=True within 300s (round $round remove)"
    wait_for 60 httproute_owned_by_release e2e-echo \
      || fail "HTTPRoute/e2e-echo lost the gateway release label within 60s (round $round remove)"
    log "HTTPRoute/e2e-echo still Accepted/ResolvedRefs and owned by release gateway (round $round)"
    assert_http_body echo.example.test "$expected" "upgrade round $round remove"
    assert_http_404 echo2.example.test "upgrade round $round remove"
  done
}

# scenario_tls: cert-manager issuance and live HTTPS routing. It is
# self-contained: the base install helpers are idempotent, so E2E_ONLY=tls
# works on a fresh cluster as well as after the core scenarios. Order matters:
# cert-manager's Gateway API support needs the Gateway API CRDs, and the
# chart's Certificate/Issuer need cert-manager's CRDs.
scenario_tls() {
  install_gateway_crds
  install_envoy_gateway
  install_gateway_class
  install_cert_manager
  install_chart_tls
  install_echo_backend
  # TEST-ONLY: kind cannot satisfy ACME HTTP01, so swap the chart's ACME
  # Issuer for a selfSigned one under the same name. Production keeps ACME.
  use_test_issuer

  wait_for 300 certificate_ready \
    || fail "Certificate/drycc-auto-tls did not reach Ready=True within 300s"
  log "Certificate/drycc-auto-tls Ready=True"
  wait_for 60 tls_secret_present \
    || fail "Secret/drycc-auto-tls with tls.crt and tls.key not present within 60s"
  log "Secret/drycc-auto-tls present with tls.crt and tls.key"
  wait_for 300 gateway_accepted_programmed \
    || fail "Gateway/drycc-gateway not Accepted=True and Programmed=True after TLS install within 300s"
  wait_for 300 gateway_https_listener_programmed \
    || fail "Gateway/drycc-gateway listener https-443 not Programmed=True after TLS install within 300s"
  log "Gateway/drycc-gateway https-443 listener Programmed=True"
  wait_for 300 listenerset_https_listener_programmed \
    || fail "ListenerSet listener https-443-e2e-echo not Programmed with attached routes within 300s"
  log "ListenerSet/drycc-listenerset https-443-e2e-echo Programmed with attached routes"
  wait_for 300 httproute_https_parent_ready \
    || fail "HTTPRoute/e2e-echo https-443-e2e-echo parent not Accepted=True and ResolvedRefs=True within 300s"
  log "HTTPRoute/e2e-echo https parent Accepted=True ResolvedRefs=True"
  wait_for 300 envoy_dataplane_ready \
    || fail "Envoy data-plane Deployment/Service not Ready after TLS install within 300s"

  local expected body
  expected=$(echo_expected_text)
  port_forward_envoy_tls
  # Positive: the echo hostname over HTTPS must return the exact backend body.
  # -k accepts the test-only selfSigned certificate; --resolve pins the
  # hostname to the forwarded port. If the forward died, restart and retry once.
  if ! body=$(curl -fsSk --max-time 10 \
    --resolve "echo.example.test:$PORT_FORWARD_TLS_LOCAL_PORT:127.0.0.1" \
    "https://echo.example.test:$PORT_FORWARD_TLS_LOCAL_PORT/" 2> "$E2E_TMP/echo-tls-curl.err"); then
    warn "HTTPS echo request failed; restarting TLS port-forward and retrying"
    port_forward_envoy_tls
    body=$(curl -fsSk --max-time 10 \
      --resolve "echo.example.test:$PORT_FORWARD_TLS_LOCAL_PORT:127.0.0.1" \
      "https://echo.example.test:$PORT_FORWARD_TLS_LOCAL_PORT/" 2> "$E2E_TMP/echo-tls-curl.err") \
      || fail "HTTPS GET / for echo.example.test failed: $(cat "$E2E_TMP/echo-tls-curl.err")"
  fi
  if [ "$body" != "$expected" ]; then
    fail "HTTPS echo body mismatch for echo.example.test: expected '$expected', got '$body'"
  fi
  log "HTTPS echo.example.test returned the echo body '$expected'"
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
