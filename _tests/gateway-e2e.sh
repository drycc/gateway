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

# Scenario registry. The chart always serves HTTPS: port 443 carries the
# platform certificate (self-signed by default, ACME when selected) and port 80
# only redirects to HTTPS and carries ACME challenges. Core covers the install
# (including cert-manager, which reconciles the chart's Issuer and
# Certificate), the Gateway API programming assertions, and HTTP-to-HTTPS plus
# HTTPS routing. Extended adds upgrade (route add/remove idempotency) then tls
# (the ACME issuer wiring; kind substitutes a test-only selfSigned Issuer
# because it has no public ingress). upgrade runs before tls so the
# substitution is never reverted by a later helm upgrade.
# Scenario names map to scenario_<name> functions below.
CORE_SCENARIOS=(install programming http-routing)
EXTENDED_SCENARIOS=(upgrade tls external)

scenario_install() {
  install_gateway_crds
  install_envoy_gateway
  install_gateway_class
  install_cert_manager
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
  wait_for 300 certificate_ready \
    || fail "Certificate/drycc-tls did not reach Ready=True within 300s"
  log "Certificate/drycc-tls Ready=True"
  wait_for 60 tls_secret_present \
    || fail "Secret/drycc-tls with tls.crt and tls.key not present within 60s"
  log "Secret/drycc-tls present with tls.crt and tls.key"
  wait_for 300 listenerset_accepted_with_echo_listener \
    || fail "ListenerSet/drycc-listenerset not Accepted=True with both HTTP and HTTPS echo listeners within 300s"
  log "ListenerSet/drycc-listenerset Accepted=True with http-80 and https-443 echo listeners"
  wait_for 300 gateway_https_listener_programmed \
    || fail "Gateway/drycc-gateway listener https-443 not Programmed=True within 300s"
  log "Gateway/drycc-gateway https-443 listener Programmed=True"
  wait_for 300 listenerset_https_listener_programmed \
    || fail "ListenerSet listener https-443-e2e-echo not Programmed with attached routes within 300s"
  log "ListenerSet/drycc-listenerset https-443-e2e-echo Programmed with attached routes"
  wait_for 300 httproute_https_parent_ready \
    || fail "HTTPRoute/e2e-echo https-443-e2e-echo parent not Accepted=True and ResolvedRefs=True within 300s"
  log "HTTPRoute/e2e-echo https parent Accepted=True ResolvedRefs=True"
  wait_for 300 httproute_redirect_parent_ready \
    || fail "HTTPRoute/e2e-echo-https-redirect http-80-e2e-echo parent not Accepted=True and ResolvedRefs=True within 300s"
  log "HTTPRoute/e2e-echo-https-redirect http parent Accepted=True ResolvedRefs=True"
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
  # Positive: the echo hostname is redirected from plaintext to HTTPS. Port 80
  # carries no backendRefs for platform routes.
  assert_http_redirects_to_https echo.example.test "http-routing"
  # Negative: an unknown hostname must be rejected with 404.
  assert_http_404 nope.example.test "http-routing"
  # Positive: the HTTPS listener returns the exact backend body. -k accepts
  # the self-signed certificate.
  port_forward_envoy_tls
  assert_https_body echo.example.test "$expected" "http-routing"
}

# scenario_upgrade: route add/remove idempotency. It is self-contained: the
# base install helpers are idempotent, so E2E_ONLY=upgrade works on a fresh
# cluster as well as after the core scenarios. The self-signed issuer issues
# immediately, so every round also asserts that the Certificate stays Ready
# and the HTTPS data plane keeps serving.
#
# Each round adds a second app (e2e-echo-2) with helm upgrade, asserts its
# service and redirect routes are Accepted/ResolvedRefs, the Gateway stays
# Programmed, and live traffic works for both apps (HTTP 301 to HTTPS over
# port 80, backend body over port 443); then removes it again, asserts both
# routes are gone (NotFound), the surviving app keeps its Helm release label
# and programming, and the removed hostname now 404s. The add/remove pair runs
# twice to prove repeated upgrades cause no ownership or programming
# regression.
scenario_upgrade() {
  install_gateway_crds
  install_envoy_gateway
  install_gateway_class
  install_cert_manager
  install_chart
  install_echo_backend
  install_echo_backend_2

  wait_gateway_programmed "after base install "
  wait_for 300 certificate_ready \
    || fail "Certificate/drycc-tls not Ready=True after base install within 300s"
  wait_for 300 envoy_dataplane_ready \
    || fail "Envoy data-plane Deployment/Service not Ready after base install within 300s"
  local expected expected2
  expected=$(echo_expected_text)
  expected2=$(echo_expected_text echo-2.yaml)

  local round
  for round in 1 2; do
    log "upgrade round $round: add e2e-echo-2"
    upgrade_chart "$REPO_ROOT/_tests/values-upgrade.yaml"
    wait_gateway_programmed "after adding e2e-echo-2 (round $round) "
    wait_for 300 certificate_ready \
      || fail "Certificate/drycc-tls not Ready=True after adding e2e-echo-2 (round $round) within 300s"
    wait_for 300 httproute_parents_ready e2e-echo-2 \
      || fail "HTTPRoute/e2e-echo-2 parents not all Accepted=True and ResolvedRefs=True within 300s (round $round add)"
    wait_for 300 httproute_redirect_parent_ready e2e-echo-2-https-redirect \
      || fail "HTTPRoute/e2e-echo-2-https-redirect parent not Accepted=True and ResolvedRefs=True within 300s (round $round add)"
    log "HTTPRoute/e2e-echo-2 service and redirect parents Accepted=True ResolvedRefs=True (round $round)"
    port_forward_envoy
    assert_http_redirects_to_https echo2.example.test "upgrade round $round add"
    assert_http_redirects_to_https echo.example.test "upgrade round $round add (surviving app)"
    port_forward_envoy_tls
    assert_https_body echo2.example.test "$expected2" "upgrade round $round add"
    assert_https_body echo.example.test "$expected" "upgrade round $round add (surviving app)"

    log "upgrade round $round: remove e2e-echo-2"
    upgrade_chart "$REPO_ROOT/_tests/values.yaml"
    wait_gateway_programmed "after removing e2e-echo-2 (round $round) "
    wait_for 300 certificate_ready \
      || fail "Certificate/drycc-tls not Ready=True after removing e2e-echo-2 (round $round) within 300s"
    wait_for 300 httproute_absent e2e-echo-2 \
      || fail "HTTPRoute/e2e-echo-2 still present within 300s after removal (round $round)"
    wait_for 300 httproute_absent e2e-echo-2-https-redirect \
      || fail "HTTPRoute/e2e-echo-2-https-redirect still present within 300s after removal (round $round)"
    log "HTTPRoute/e2e-echo-2 and its redirect route deleted (round $round)"
    wait_for 300 httproute_parents_ready e2e-echo \
      || fail "HTTPRoute/e2e-echo parents not all Accepted=True and ResolvedRefs=True within 300s (round $round remove)"
    wait_for 300 httproute_redirect_parent_ready \
      || fail "HTTPRoute/e2e-echo-https-redirect parent not Accepted=True and ResolvedRefs=True within 300s (round $round remove)"
    wait_for 60 httproute_owned_by_release e2e-echo \
      || fail "HTTPRoute/e2e-echo lost the gateway release label within 60s (round $round remove)"
    log "HTTPRoute/e2e-echo service and redirect routes Accepted/ResolvedRefs and owned by release gateway (round $round)"
    port_forward_envoy
    assert_http_404 echo2.example.test "upgrade round $round remove"
    assert_http_redirects_to_https echo.example.test "upgrade round $round remove"
    port_forward_envoy_tls
    assert_https_body echo.example.test "$expected" "upgrade round $round remove"
  done
}

# scenario_tls: the ACME issuer wiring and live HTTPS routing. It is
# self-contained: the base install helpers are idempotent, so E2E_ONLY=tls
# works on a fresh cluster as well as after the core scenarios. Order matters:
# cert-manager's Gateway API support needs the Gateway API CRDs, and the
# chart's Certificate/Issuer need cert-manager's CRDs. The default profile
# already serves HTTPS with the self-signed issuer; this scenario locks the
# ACME issuer path, and kind substitutes a test-only issuer because it has no
# public ingress.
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
    || fail "Certificate/drycc-tls did not reach Ready=True within 300s"
  log "Certificate/drycc-tls Ready=True"
  wait_for 60 tls_secret_present \
    || fail "Secret/drycc-tls with tls.crt and tls.key not present within 60s"
  log "Secret/drycc-tls present with tls.crt and tls.key"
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
  wait_for 300 httproute_redirect_parent_ready \
    || fail "HTTPRoute/e2e-echo-https-redirect http-80-e2e-echo parent not Accepted=True and ResolvedRefs=True within 300s"
  log "HTTPRoute/e2e-echo-https-redirect http parent Accepted=True ResolvedRefs=True"
  wait_for 300 envoy_dataplane_ready \
    || fail "Envoy data-plane Deployment/Service not Ready after TLS install within 300s"

  local expected
  expected=$(echo_expected_text)
  port_forward_envoy
  assert_http_redirects_to_https echo.example.test "tls"
  port_forward_envoy_tls
  # -k accepts the test-only selfSigned certificate; --resolve pins the
  # hostname to the forwarded port.
  assert_https_body echo.example.test "$expected" "tls"
}

# scenario_external: operator-provided certificate mode. Runs last in the
# extended profile because it replaces the chart's Certificate/Issuer with an
# unmanaged Certificate issued by the harness and would otherwise be reverted.
scenario_external() {
  install_gateway_crds
  install_envoy_gateway
  install_gateway_class
  install_cert_manager
  install_chart_external
  # The ACME scenario may have left the test-only Issuer behind; external mode
  # must render no chart-owned Issuer. Remove the harness artifact before
  # asserting absence (on a fresh E2E_ONLY=external run it does not exist).
  kubectl -n "$GATEWAY_NAMESPACE" delete issuer drycc-issuer --ignore-not-found
  create_external_certificate
  install_echo_backend

  wait_for 300 certificate_ready \
    || fail "Certificate/drycc-tls did not reach Ready=True within 300s"
  log "Certificate/drycc-tls Ready=True"
  wait_for 60 tls_secret_present \
    || fail "Secret/drycc-tls with tls.crt and tls.key not present within 60s"
  log "Secret/drycc-tls present with tls.crt and tls.key"
  wait_for 60 chart_issuer_absent \
    || fail "Issuer/drycc-issuer still present in external mode"
  log "external mode renders no chart-owned Issuer"
  wait_for 300 gateway_accepted_programmed \
    || fail "Gateway/drycc-gateway not Accepted=True and Programmed=True in external mode within 300s"
  wait_for 300 gateway_https_listener_programmed \
    || fail "Gateway/drycc-gateway https-443 listener not Programmed in external mode within 300s"
  wait_for 300 listenerset_https_listener_programmed \
    || fail "ListenerSet https-443-e2e-echo listener not Programmed in external mode within 300s"
  wait_for 300 httproute_https_parent_ready \
    || fail "HTTPRoute/e2e-echo https parent not Accepted/ResolvedRefs in external mode within 300s"
  wait_for 300 httproute_redirect_parent_ready \
    || fail "HTTPRoute/e2e-echo-https-redirect http parent not Accepted/ResolvedRefs in external mode within 300s"
  wait_for 300 envoy_dataplane_ready \
    || fail "Envoy data-plane not Ready in external mode within 300s"

  local expected
  expected=$(echo_expected_text)
  port_forward_envoy
  assert_http_redirects_to_https echo.example.test "external"
  port_forward_envoy_tls
  assert_https_body echo.example.test "$expected" "external"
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
