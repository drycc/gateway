#!/usr/bin/env bash
# Shared helpers for the Gateway E2E suite.
#
# This file is sourced by gateway-e2e.sh. It intentionally does not enable
# `set -e`; the orchestrator owns shell options.

if [ -z "${E2E_TMP:-}" ]; then
  E2E_TMP=$(mktemp -d "${TMPDIR:-/tmp}/drycc-gateway-e2e.XXXXXX")
  # shellcheck disable=SC2034  # read by gateway-e2e.sh --list
  E2E_TMP_OWNED=1
fi
mkdir -p "$E2E_TMP/bin"

log() { printf '\033[32m==> %s\033[0m\n' "$*"; }
warn() { printf '\033[33mWARN: %s\033[0m\n' "$*" >&2; }
fail() {
  printf '\033[31mFAIL: %s\033[0m\n' "$*" >&2
  dump_diagnostics
  exit 1
}

require_cmd() {
  local name
  for name in "$@"; do
    if ! command -v "$name" > /dev/null 2>&1; then
      fail "required command not found: $name"
    fi
  done
}

# wait_for <timeout-seconds> <command...>
wait_for() {
  local timeout=$1
  shift
  local deadline=$((SECONDS + timeout))
  until "$@"; do
    if [ "$SECONDS" -ge "$deadline" ]; then
      return 1
    fi
    sleep 2
  done
}

# e2e_cluster_name: fixed name for reuse runs, unique per-invocation otherwise.
e2e_cluster_name() {
  if [ "${E2E_REUSE:-0}" = "1" ]; then
    printf 'drycc-gateway-e2e-dev\n'
  else
    printf 'drycc-gateway-e2e-%s-%s\n' "$$" "$(date +%s)"
  fi
}

# Fixed namespace the drycc gateway chart and the echo backend are installed
# in; the _tests manifests hardcode it and chart routes use namespace-local
# backendRefs. Not configurable (Storage's fixed NAMESPACE convention).
GATEWAY_NAMESPACE=drycc-gateway

# Envoy Gateway release pinned to Workflow install_gateway. EG_CHARTS_URL
# makes the OCI chart registry configurable: point it at a mirror such as
# oci://docker.m.daocloud.io/envoyproxy (same chart digests) when docker.io
# is unreachable. Helm has no registry-mirror mechanism.
ENVOY_GATEWAY_VERSION=${ENVOY_GATEWAY_VERSION:-v1.10.0}
EG_CHARTS_URL=${EG_CHARTS_URL:-oci://docker.io/envoyproxy}

# Pinned echo backend image; preloaded into kind by install_echo_backend.
ECHO_IMAGE=${ECHO_IMAGE:-docker.io/hashicorp/http-echo:0.2.3}

# Images for the EG control plane (also used by the chart's certgen hook
# Job) and the managed Envoy data plane. They are preloaded into kind
# because cluster-node registry egress can differ from the host's (observed
# live: node DNS for registry-1.docker.io times out while host pulls work).
# EG_ENVOY_IMAGE pins the same Envoy release as EG's built-in
# DefaultEnvoyProxyImage but by tag: podman save rewrites the manifest, so a
# digest-pinned reference can never resolve from a preloaded archive. The
# harness EnvoyProxy sets this image explicitly. Override EG_ENVOY_IMAGE
# together with ENVOY_GATEWAY_VERSION.
EG_CONTROLLER_IMAGE=${EG_CONTROLLER_IMAGE:-docker.io/envoyproxy/gateway:$ENVOY_GATEWAY_VERSION}
EG_ENVOY_IMAGE=${EG_ENVOY_IMAGE:-docker.io/envoyproxy/envoy:distroless-v1.40.2}

# cert-manager release pinned for the tls scenario. v1.21+ is required:
# ControllerConfiguration.gatewayAPI (config.gatewayAPI.enabled) only exists
# from v1.21.0; older releases spell the toggle enableGatewayAPI. CM_CHARTS_URL
# makes the OCI chart registry configurable like EG_CHARTS_URL.
CERT_MANAGER_VERSION=${CERT_MANAGER_VERSION:-v1.21.3}
CM_CHARTS_URL=${CM_CHARTS_URL:-oci://quay.io/jetstack/charts}

# cert-manager images preloaded into kind for the same egress reason as the EG
# images: the controller, webhook, and cainjector Deployments plus the
# startupapicheck Job the chart runs by default (helm --wait waits for it).
CM_CONTROLLER_IMAGE=${CM_CONTROLLER_IMAGE:-quay.io/jetstack/cert-manager-controller:$CERT_MANAGER_VERSION}
CM_WEBHOOK_IMAGE=${CM_WEBHOOK_IMAGE:-quay.io/jetstack/cert-manager-webhook:$CERT_MANAGER_VERSION}
CM_CAINJECTOR_IMAGE=${CM_CAINJECTOR_IMAGE:-quay.io/jetstack/cert-manager-cainjector:$CERT_MANAGER_VERSION}
CM_STARTUPAPICHECK_IMAGE=${CM_STARTUPAPICHECK_IMAGE:-quay.io/jetstack/cert-manager-startupapicheck:$CERT_MANAGER_VERSION}

# ------------------------------------------------------- install helpers

# kind_load_retry <archive>: kind load image-archive with bounded retries
# (Controller/Passport harness convention).
kind_load_retry() {
  local archive=$1
  local attempt
  for attempt in 1 2 3; do
    if kind load image-archive "$archive" --name "$CLUSTER"; then
      return 0
    fi
    warn "kind load failed, retry $attempt/3"
    sleep 3
  done
  return 1
}

# kind_load_image <image>: pull on the host if absent, then load into this
# run's kind cluster so pods never depend on in-cluster registry egress.
# `kind load docker-image` shells out to the docker CLI for the host-side
# inspect/save even under the podman provider, so save a docker-archive
# with podman and load that instead.
kind_load_image() {
  local image=$1
  log "preload image $image into kind cluster $CLUSTER"
  podman image exists "$image" || podman pull "$image"
  local archive
  archive="$E2E_TMP/$(printf '%s' "$image" | tr '/:@' '___').tar"
  podman save --format docker-archive -o "$archive" "$image" > /dev/null
  kind_load_retry "$archive"
  rm -f "$archive"
}

install_gateway_crds() {
  log "render Gateway API standard-channel + Envoy Gateway CRDs (EG $ENVOY_GATEWAY_VERSION)"
  helm template envoy-gateway-crds "$EG_CHARTS_URL/gateway-crds-helm" \
    --version "$ENVOY_GATEWAY_VERSION" \
    --set crds.gatewayAPI.enabled=true \
    --set crds.gatewayAPI.channel=standard \
    --set crds.envoyGateway.enabled=true \
    > "$E2E_TMP/gateway-crds.yaml"
  # Rendered CRDs exceed the 1MB helm release Secret limit, so they are
  # applied with server-side apply, not helm-installed (Workflow pattern).
  kubectl apply --server-side --force-conflicts -f "$E2E_TMP/gateway-crds.yaml"
  # The chart programs a ListenerSet; a standard channel without that CRD
  # is a product gap, not a harness skip. Stop and report what is present.
  if ! kubectl get crd listenersets.gateway.networking.k8s.io > /dev/null 2>&1; then
    warn "Gateway API CRDs present after apply:"
    kubectl get crd -o name | grep 'gateway.networking.k8s.io' >&2 || true
    fail "ListenerSet CRD missing from the standard channel bundled by EG $ENVOY_GATEWAY_VERSION"
  fi
  log "ListenerSet CRD present"
}

install_envoy_gateway() {
  log "install Envoy Gateway $ENVOY_GATEWAY_VERSION (GatewayNamespace mode)"
  # The certgen hook Job and the controller run this image; preload it so
  # the install never waits on in-cluster docker.io egress.
  kind_load_image "$EG_CONTROLLER_IMAGE"
  # The chart's bundled crds/ subchart is install-only and never upgrades
  # CRDs; install_gateway_crds owns the CRDs, so it stays disabled.
  helm upgrade --install envoy-gateway "$EG_CHARTS_URL/gateway-helm" \
    --version "$ENVOY_GATEWAY_VERSION" \
    -n envoy-gateway-system --create-namespace \
    --set crds.enabled=false \
    --set config.envoyGateway.provider.kubernetes.deploy.type=GatewayNamespace \
    --wait --timeout 300s
}

install_gateway_class() {
  log "apply EnvoyProxy/eg and GatewayClass/eg (ClusterIP data-plane Service)"
  # No MetalLB in kind: the data-plane Service is ClusterIP and later
  # scenarios reach it through port-forward. EnvoyProxy is applied BEFORE
  # the GatewayClass: EG v1.10.0 evaluates parametersRef only on
  # GatewayClass events, so a GatewayClass created first can stick at
  # Accepted=False (InvalidParameters) until it is touched again.
  # container.image pins the data plane by tag (see EG_ENVOY_IMAGE) so the
  # preloaded archive resolves without in-cluster registry egress.
  kubectl apply --server-side -f - << EOF
apiVersion: gateway.envoyproxy.io/v1alpha1
kind: EnvoyProxy
metadata:
  name: eg
  namespace: envoy-gateway-system
spec:
  provider:
    type: Kubernetes
    kubernetes:
      envoyDeployment:
        replicas: 1
        container:
          image: $EG_ENVOY_IMAGE
          resources:
            requests: {cpu: 100m, memory: 128Mi}
            limits: {cpu: 500m, memory: 512Mi}
      envoyService:
        type: ClusterIP
---
apiVersion: gateway.networking.k8s.io/v1
kind: GatewayClass
metadata:
  name: eg
spec:
  controllerName: gateway.envoyproxy.io/gatewayclass-controller
  parametersRef:
    group: gateway.envoyproxy.io
    kind: EnvoyProxy
    name: eg
    namespace: envoy-gateway-system
EOF
}

install_chart() {
  log "install charts/gateway into $GATEWAY_NAMESPACE"
  # The chart always renders its Certificate/Issuer and HTTPS listeners, so
  # cert-manager must already be installed (install_cert_manager runs first).
  # Installing the chart also creates the Gateway, which spawns the Envoy data
  # plane; preload its image for the same egress reason as the controller.
  kind_load_image "$EG_ENVOY_IMAGE"
  helm upgrade --install gateway "$REPO_ROOT/charts/gateway" \
    -n "$GATEWAY_NAMESPACE" --create-namespace \
    -f "$REPO_ROOT/_tests/values.yaml"
}

install_echo_backend() {
  kind_load_image "$ECHO_IMAGE"
  kubectl apply -f "$REPO_ROOT/_tests/echo.yaml"
  kubectl -n "$GATEWAY_NAMESPACE" rollout status deployment/e2e-echo --timeout=300s
}

# install_echo_backend_2 installs the second echo backend the upgrade scenario
# adds. It reuses the same pinned image (already preloaded by the base install)
# and serves a distinct -text body so the two apps are distinguishable.
install_echo_backend_2() {
  kind_load_image "$ECHO_IMAGE"
  kubectl apply -f "$REPO_ROOT/_tests/echo-2.yaml"
  kubectl -n "$GATEWAY_NAMESPACE" rollout status deployment/e2e-echo-2 --timeout=300s
}

# install_cert_manager installs cert-manager with Gateway API support. The
# controller watches Gateway resources when gatewayAPI.enabled=true, so the
# Gateway API CRDs must already exist (install_gateway_crds runs first). Its
# CRDs must exist before the chart's Certificate/Issuer are created, so this
# runs before install_chart_tls.
install_cert_manager() {
  log "install cert-manager $CERT_MANAGER_VERSION (Gateway API support)"
  kind_load_image "$CM_CONTROLLER_IMAGE"
  kind_load_image "$CM_WEBHOOK_IMAGE"
  kind_load_image "$CM_CAINJECTOR_IMAGE"
  kind_load_image "$CM_STARTUPAPICHECK_IMAGE"
  helm upgrade --install cert-manager "$CM_CHARTS_URL/cert-manager" \
    --version "$CERT_MANAGER_VERSION" \
    -n cert-manager --create-namespace \
    --set crds.enabled=true \
    --set config.gatewayAPI.enabled=true \
    --wait --timeout 300s
}

# install_chart_tls installs the chart with the ACME issuer selected
# (values-tls.yaml). The default profile already serves HTTPS with the
# self-signed issuer; this variant locks the ACME issuer wiring for the
# extended tls scenario. It is an idempotent upgrade --install.
install_chart_tls() {
  log "install charts/gateway into $GATEWAY_NAMESPACE with the ACME issuer"
  kind_load_image "$EG_ENVOY_IMAGE"
  helm upgrade --install gateway "$REPO_ROOT/charts/gateway" \
    -n "$GATEWAY_NAMESPACE" --create-namespace \
    -f "$REPO_ROOT/_tests/values-tls.yaml"
}

# install_chart_external installs the chart with an operator-provided
# certificate selected (values-external.yaml). The chart renders no Issuer or
# Certificate; the harness creates one through cert-manager first (or after,
# on a fresh cluster) so the listener has a Secret.
install_chart_external() {
  log "install charts/gateway into $GATEWAY_NAMESPACE with an external certificate"
  kind_load_image "$EG_ENVOY_IMAGE"
  helm upgrade --install gateway "$REPO_ROOT/charts/gateway" \
    -n "$GATEWAY_NAMESPACE" --create-namespace \
    -f "$REPO_ROOT/_tests/values-external.yaml"
}

# create_external_certificate: issue the certificate the external-mode chart
# expects through cert-manager. The Certificate is named drycc-tls so the
# chart's listeners resolve it, but it is not owned by the Helm release; the
# chart must not manage it.
create_external_certificate() {
  log "create Issuer/e2e-external and Certificate/drycc-tls for external mode"
  kubectl apply -f - << EOF
apiVersion: cert-manager.io/v1
kind: Issuer
metadata:
  name: e2e-external
  namespace: $GATEWAY_NAMESPACE
spec:
  selfSigned: {}
---
apiVersion: cert-manager.io/v1
kind: Certificate
metadata:
  name: drycc-tls
  namespace: $GATEWAY_NAMESPACE
spec:
  dnsNames:
  - echo.example.test
  issuerRef:
    kind: Issuer
    name: e2e-external
  secretName: drycc-tls
EOF
}

# chart_issuer_absent: external mode must not render the chart-owned Issuer.
chart_issuer_absent() {
  local out
  out=$(kubectl -n "$GATEWAY_NAMESPACE" get issuer drycc-issuer 2>&1) && return 1
  printf '%s' "$out" | grep -q 'NotFound'
}

# upgrade_chart <values-file>: helm upgrade --install the chart with the given
# values file, waiting for the release to converge. The upgrade scenario uses
# it to add the second app (values-upgrade.yaml) and to remove it again
# (values.yaml); --wait blocks until the rendered resources are ready so the
# subsequent status/traffic assertions observe a settled release.
upgrade_chart() {
  local values=$1
  log "upgrade charts/gateway in $GATEWAY_NAMESPACE with $(basename "$values")"
  helm upgrade --install gateway "$REPO_ROOT/charts/gateway" \
    -n "$GATEWAY_NAMESPACE" --create-namespace \
    -f "$values" --wait --timeout 10m
}

# use_test_issuer: TEST-ONLY issuer substitution for the ACME scenario. When
# the chart selects the ACME Issuer, a kind cluster has no public ingress, so
# HTTP01 can never complete. Delete the chart's Issuer/drycc-issuer (and any
# CertificateRequest/Order the ACME issuer already started) and recreate a
# selfSigned Issuer under the same name so Certificate/drycc-tls issues
# immediately. This never touches the chart's production defaults; production
# keeps the ACME issuer. A later helm upgrade re-creates the ACME Issuer, so
# callers re-run this after any chart (re)install.
use_test_issuer() {
  log "replace ACME Issuer/drycc-issuer with a test-only selfSigned Issuer"
  kubectl -n "$GATEWAY_NAMESPACE" delete issuer drycc-issuer --ignore-not-found
  kubectl -n "$GATEWAY_NAMESPACE" delete certificaterequest,order \
    -l cert-manager.io/certificate-name=drycc-tls --ignore-not-found
  kubectl apply -f - << EOF
apiVersion: cert-manager.io/v1
kind: Issuer
metadata:
  name: drycc-issuer
  namespace: $GATEWAY_NAMESPACE
spec:
  selfSigned: {}
EOF
}

# ------------------------------------------- Gateway API status check steps
# Each helper is one bounded poll step for wait_for: silent, non-zero until
# the condition holds. Conditions are read with jsonpath or python3 over
# `kubectl -o json`; there are no fixed sleeps.

gatewayclass_accepted() {
  [ "$(kubectl get gatewayclass eg \
    -o jsonpath='{.status.conditions[?(@.type=="Accepted")].status}' 2> /dev/null)" = "True" ]
}

gateway_accepted_programmed() {
  local accepted programmed
  accepted=$(kubectl -n "$GATEWAY_NAMESPACE" get gateway drycc-gateway \
    -o jsonpath='{.status.conditions[?(@.type=="Accepted")].status}' 2> /dev/null)
  programmed=$(kubectl -n "$GATEWAY_NAMESPACE" get gateway drycc-gateway \
    -o jsonpath='{.status.conditions[?(@.type=="Programmed")].status}' 2> /dev/null)
  [ "$accepted" = "True" ] && [ "$programmed" = "True" ]
}

# wait_gateway_programmed <context> [timeout]: bounded wait (default 300s) for
# the Gateway to stay Accepted=True and Programmed=True after a chart change.
# The context names the step (e.g. "after adding e2e-echo-2 ") in the failure
# message. The upgrade scenario calls it after every add/remove so a
# programming regression fails loudly rather than silently.
wait_gateway_programmed() {
  local context=$1 timeout=${2:-300}
  wait_for "$timeout" gateway_accepted_programmed \
    || fail "Gateway/drycc-gateway not Accepted=True and Programmed=True ${context}within ${timeout}s"
}

# listenerset_accepted_with_echo_listener: the ListenerSet is Accepted and
# carries both the HTTP and HTTPS listeners for the echo app. Plaintext
# traffic reaches Envoy through the redirect route on the HTTP listener, and
# the service route only attaches to the HTTPS listener.
listenerset_accepted_with_echo_listener() {
  kubectl -n "$GATEWAY_NAMESPACE" get listenerset drycc-listenerset -o json 2> /dev/null \
    | python3 -c '
import json, sys
ls = json.load(sys.stdin)
conds = ls.get("status", {}).get("conditions", [])
if not any(c["type"] == "Accepted" and c["status"] == "True" for c in conds):
    sys.exit(1)
names = [l["name"] for l in ls.get("spec", {}).get("listeners", [])]
sys.exit(0 if "http-80-e2e-echo" in names and "https-443-e2e-echo" in names else 1)
'
}

# httproute_parents_ready [name]: every parent of the named HTTPRoute (default
# e2e-echo) is Accepted and ResolvedRefs. The upgrade scenario asserts the
# added e2e-echo-2 route with the same step.
httproute_parents_ready() {
  local name=${1:-e2e-echo}
  kubectl -n "$GATEWAY_NAMESPACE" get httproute "$name" -o json 2> /dev/null \
    | python3 -c '
import json, sys
route = json.load(sys.stdin)
parents = route.get("status", {}).get("parents", [])
if not parents:
    sys.exit(1)
for parent in parents:
    conds = {c["type"]: c["status"] for c in parent.get("conditions", [])}
    if conds.get("Accepted") != "True" or conds.get("ResolvedRefs") != "True":
        sys.exit(1)
'
}

# httproute_absent <name>: true only when the API reports the HTTPRoute
# NotFound. A present route or any other API error keeps the bounded wait
# polling, so a transient failure can never falsely assert deletion.
httproute_absent() {
  local name=$1 out
  out=$(kubectl -n "$GATEWAY_NAMESPACE" get httproute "$name" 2>&1) && return 1
  printf '%s' "$out" | grep -q 'NotFound'
}

# httproute_owned_by_release <name>: the route still carries the chart's
# release label (release=gateway), proving Helm — not another actor — owns it
# after an upgrade. This is the ownership half of the idempotency assertion.
httproute_owned_by_release() {
  local name=$1
  [ "$(kubectl -n "$GATEWAY_NAMESPACE" get httproute "$name" \
    -o jsonpath='{.metadata.labels.release}' 2> /dev/null)" = "gateway" ]
}

# certificate_ready: Certificate/drycc-tls has Ready=True. With the
# test-only selfSigned Issuer this converges quickly; a bounded wait still
# guards against a webhook or controller that never issues.
certificate_ready() {
  [ "$(kubectl -n "$GATEWAY_NAMESPACE" get certificate drycc-tls \
    -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2> /dev/null)" = "True" ]
}

# tls_secret_present: the issued Secret exists and carries both PEM fields.
# Envoy Gateway only programs the HTTPS listener once this Secret resolves.
tls_secret_present() {
  local crt key
  crt=$(kubectl -n "$GATEWAY_NAMESPACE" get secret drycc-tls \
    -o jsonpath='{.data.tls\.crt}' 2> /dev/null) || return 1
  key=$(kubectl -n "$GATEWAY_NAMESPACE" get secret drycc-tls \
    -o jsonpath='{.data.tls\.key}' 2> /dev/null) || return 1
  [ -n "$crt" ] && [ -n "$key" ]
}

# gateway_https_listener_programmed: the Gateway-level https-443 listener is
# Programmed=True (and Accepted=True when that condition is present). The
# chart gives this listener the same drycc-tls certificateRef as the
# ListenerSet's HTTPS listener; without TLS, Envoy Gateway marks it Invalid
# per-listener. This locks the chart's Gateway-level TLS wiring.
gateway_https_listener_programmed() {
  kubectl -n "$GATEWAY_NAMESPACE" get gateway drycc-gateway -o json 2> /dev/null \
    | python3 -c '
import json, sys
gw = json.load(sys.stdin)
for l in gw.get("status", {}).get("listeners", []):
    if l["name"] == "https-443":
        lc = {c["type"]: c["status"] for c in l.get("conditions", [])}
        if lc.get("Programmed") != "True":
            sys.exit(1)
        if "Accepted" in lc and lc["Accepted"] != "True":
            sys.exit(1)
        sys.exit(0)
sys.exit(1)
'
}

# listenerset_https_listener_programmed: the ListenerSet is Accepted and its
# https-443-e2e-echo listener is Programmed with at least one attached route.
# This is the hostname-specific serving entry point for TLS traffic (it
# carries the drycc-tls certificateRef); the Gateway-level https-443
# listener carries the same certificate and is asserted separately by
# gateway_https_listener_programmed.
listenerset_https_listener_programmed() {
  kubectl -n "$GATEWAY_NAMESPACE" get listenerset drycc-listenerset -o json 2> /dev/null \
    | python3 -c '
import json, sys
ls = json.load(sys.stdin)
conds = ls.get("status", {}).get("conditions", [])
if not any(c["type"] == "Accepted" and c["status"] == "True" for c in conds):
    sys.exit(1)
for l in ls.get("status", {}).get("listeners", []):
    if l["name"] == "https-443-e2e-echo":
        lc = {c["type"]: c["status"] for c in l.get("conditions", [])}
        if lc.get("Programmed") == "True" and l.get("attachedRoutes", 0) >= 1:
            sys.exit(0)
sys.exit(1)
'
}

# httproute_https_parent_ready: the echo HTTPRoute's https-443-e2e-echo parent
# is Accepted and ResolvedRefs, proving the route attached to the TLS listener.
httproute_https_parent_ready() {
  kubectl -n "$GATEWAY_NAMESPACE" get httproute e2e-echo -o json 2> /dev/null \
    | python3 -c '
import json, sys
route = json.load(sys.stdin)
for parent in route.get("status", {}).get("parents", []):
    if parent.get("parentRef", {}).get("sectionName") == "https-443-e2e-echo":
        conds = {c["type"]: c["status"] for c in parent.get("conditions", [])}
        if conds.get("Accepted") == "True" and conds.get("ResolvedRefs") == "True":
            sys.exit(0)
sys.exit(1)
'
}

# httproute_redirect_parent_ready [name]: the app's <name>-https-redirect route
# parent on the http-80-<name> listener is Accepted and ResolvedRefs. The
# redirect route never carries backendRefs; the render gate asserts its filter
# shape, and this step proves Envoy accepted its attachment.
httproute_redirect_parent_ready() {
  local name=${1:-e2e-echo-https-redirect}
  local app=${name%-https-redirect}
  local section="http-80-$app"
  kubectl -n "$GATEWAY_NAMESPACE" get httproute "$name" -o json 2> /dev/null \
    | python3 -c '
import json, sys
name, section = sys.argv[1], sys.argv[2]
route = json.load(sys.stdin)
for parent in route.get("status", {}).get("parents", []):
    if parent.get("parentRef", {}).get("sectionName") == section:
        conds = {c["type"]: c["status"] for c in parent.get("conditions", [])}
        if conds.get("Accepted") == "True" and conds.get("ResolvedRefs") == "True":
            sys.exit(0)
sys.exit(1)
' "$name" "$section"
}

# The Envoy data plane is discovered by the owning-gateway label, never by a
# guessed name. Ready means: Deployment Available and the Service has at
# least one ready endpoint address.
envoy_dataplane_ready() {
  local selector='gateway.envoyproxy.io/owning-gateway-name=drycc-gateway'
  local deploy svc
  deploy=$(kubectl -n "$GATEWAY_NAMESPACE" get deployment -l "$selector" -o name 2> /dev/null)
  [ -n "$deploy" ] || return 1
  svc=$(kubectl -n "$GATEWAY_NAMESPACE" get service -l "$selector" -o name 2> /dev/null)
  [ -n "$svc" ] || return 1
  kubectl -n "$GATEWAY_NAMESPACE" wait --for=condition=Available "$deploy" --timeout=5s \
    > /dev/null 2>&1 || return 1
  kubectl -n "$GATEWAY_NAMESPACE" get endpoints -l "$selector" -o json 2> /dev/null \
    | python3 -c '
import json, sys
items = json.load(sys.stdin).get("items", [])
for ep in items:
    for subset in ep.get("subsets", []):
        if subset.get("addresses"):
            sys.exit(0)
sys.exit(1)
'
}

# --------------------------------------------------------- routing helpers

# Local port the Envoy data-plane Service port 80 is forwarded to. The
# http-routing scenario reaches the ClusterIP Service through this forward
# (no MetalLB in kind).
PORT_FORWARD_LOCAL_PORT=${PORT_FORWARD_LOCAL_PORT:-18080}

# envoy_service: print the data-plane Service name discovered by the
# owning-gateway label in the Gateway namespace, never a guessed name. A
# kubectl failure fails with its stderr (never collapsed into "no match");
# zero or multiple matching Services fail loudly, naming what was found.
envoy_service() {
  local selector='gateway.envoyproxy.io/owning-gateway-name=drycc-gateway'
  local names
  if ! names=$(kubectl -n "$GATEWAY_NAMESPACE" get service -l "$selector" \
    -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' \
    2> "$E2E_TMP/envoy-service.err"); then
    fail "kubectl get service failed: $(cat "$E2E_TMP/envoy-service.err")"
  fi
  case "$names" in
    '')
      fail "no Envoy data-plane Service matches $selector in namespace $GATEWAY_NAMESPACE"
      ;;
    *$'\n'*)
      fail "multiple Envoy data-plane Services match $selector in namespace $GATEWAY_NAMESPACE: $(printf '%s' "$names" | tr '\n' ' ')"
      ;;
  esac
  printf '%s\n' "$names"
}

# echo_expected_text [manifest]: the exact body an echo backend serves, read
# from the -text argument in the named _tests manifest (default echo.yaml) so
# the assertion can never drift from what the backend was actually started
# with. The upgrade scenario reads echo-2.yaml for the second app.
echo_expected_text() {
  local manifest=${1:-echo.yaml}
  local text
  text=$(sed -n 's/^[[:space:]]*- -text=//p' "$REPO_ROOT/_tests/$manifest")
  [ -n "$text" ] || fail "no -text argument found in $REPO_ROOT/_tests/$manifest"
  printf '%s\n' "$text"
}

# envoy_http_responding: one bounded poll step, true when the forwarded port
# answers any HTTP response (even 404). curl without -f succeeds on any
# response code; a dead forward fails to connect (non-zero).
envoy_http_responding() {
  curl -s -o /dev/null --max-time 2 "http://127.0.0.1:$PORT_FORWARD_LOCAL_PORT/"
}

# port_forward_envoy: forward local PORT_FORWARD_LOCAL_PORT to the
# data-plane Service port 80 in the background, record the PID for cleanup,
# and wait until / responds. Restartable via restart_port_forward. Replaces an
# earlier TLS forward so the harness keeps a single forward at a time.
port_forward_envoy() {
  require_cmd curl
  local svc
  svc=$(envoy_service)
  stop_port_forward
  log "port-forward service/$svc $PORT_FORWARD_LOCAL_PORT:80 in $GATEWAY_NAMESPACE"
  kubectl -n "$GATEWAY_NAMESPACE" port-forward "service/$svc" \
    "$PORT_FORWARD_LOCAL_PORT:80" > "$E2E_TMP/port-forward.log" 2>&1 &
  PORT_FORWARD_PID=$!
  wait_for 60 envoy_http_responding \
    || fail "port-forward to service/$svc did not answer on 127.0.0.1:$PORT_FORWARD_LOCAL_PORT within 60s"
}

# restart_port_forward: kill and reap a (possibly already dead) forward, then
# start a fresh one and wait for / to respond. A rollout can kill the
# forward; callers restart before re-asserting.
restart_port_forward() {
  stop_port_forward
  port_forward_envoy
}

# stop_port_forward: kill and reap the current forward (if any) and clear the
# PID slot. The harness keeps a single forward at a time; scenarios run
# sequentially, so the TLS forward replaces the HTTP one.
stop_port_forward() {
  if [ -n "${PORT_FORWARD_PID:-}" ]; then
    kill "$PORT_FORWARD_PID" 2> /dev/null || true
    wait "$PORT_FORWARD_PID" 2> /dev/null || true
    PORT_FORWARD_PID=
  fi
}

# assert_http_404 <hostname> <context>: a hostname with no programmed route
# must be rejected with 404 through the forwarded Envoy HTTP port. Restarts the
# forward once if it cannot connect. The upgrade scenario uses it to prove a
# removed app's hostname is gone from the data plane, not just the API.
assert_http_404() {
  local hostname=$1 context=$2
  local code body
  code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 \
    -H "Host: $hostname" "http://127.0.0.1:$PORT_FORWARD_LOCAL_PORT/") || code=000
  if [ "$code" = "000" ]; then
    warn "$context: could not connect; restarting port-forward and retrying"
    restart_port_forward
    code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 \
      -H "Host: $hostname" "http://127.0.0.1:$PORT_FORWARD_LOCAL_PORT/") || code=000
  fi
  if [ "$code" != "404" ]; then
    body=$(curl -s --max-time 10 -H "Host: $hostname" \
      "http://127.0.0.1:$PORT_FORWARD_LOCAL_PORT/" 2> /dev/null || true)
    fail "$context: Host $hostname expected HTTP 404, got $code (body: $body)"
  fi
  log "$context: Host $hostname returned 404"
}

# assert_http_redirects_to_https <hostname> <context>: the forwarded HTTP port
# must answer 301 with a Location on the same host over HTTPS. Platform routes
# carry no backendRefs on port 80, so any other response means either the
# redirect route is missing or a backend is still attached to the HTTP
# listener. Restarts the forward once if it cannot connect.
assert_http_redirects_to_https() {
  local hostname=$1 context=$2
  local result code target expected
  expected="https://$hostname/"
  result=$(curl -s -o /dev/null -w '%{http_code} %{redirect_url}' --max-time 10 \
    -H "Host: $hostname" "http://127.0.0.1:$PORT_FORWARD_LOCAL_PORT/" \
    2> "$E2E_TMP/http-redirect.err") || result="000 "
  code=${result%% *}
  target=${result#* }
  if [ "$code" = "000" ]; then
    warn "$context: could not connect; restarting port-forward and retrying"
    restart_port_forward
    result=$(curl -s -o /dev/null -w '%{http_code} %{redirect_url}' --max-time 10 \
      -H "Host: $hostname" "http://127.0.0.1:$PORT_FORWARD_LOCAL_PORT/" \
      2> "$E2E_TMP/http-redirect.err") || result="000 "
    code=${result%% *}
    target=${result#* }
  fi
  if [ "$code" != "301" ]; then
    fail "$context: Host $hostname expected HTTP 301, got $code"
  fi
  case "$target" in
    "$expected" | "${expected}"*) ;;
    *)
      fail "$context: Host $hostname expected a redirect to $expected, got '$target'"
      ;;
  esac
  log "$context: Host $hostname redirected to $target"
}

# assert_https_body <hostname> <expected> <context>: GET / through the
# forwarded TLS port with SNI/Host <hostname> must return exactly <expected>.
# -k accepts the platform certificate (self-signed in the default profile);
# --resolve pins the hostname to the forwarded port. Restarts the TLS forward
# once if the connection died during a rollout.
assert_https_body() {
  local hostname=$1 expected=$2 context=$3
  local body
  if ! body=$(curl -fsSk --max-time 10 \
    --resolve "$hostname:$PORT_FORWARD_TLS_LOCAL_PORT:127.0.0.1" \
    "https://$hostname:$PORT_FORWARD_TLS_LOCAL_PORT/" 2> "$E2E_TMP/https-curl.err"); then
    warn "$context: HTTPS request failed; restarting TLS port-forward and retrying"
    port_forward_envoy_tls
    body=$(curl -fsSk --max-time 10 \
      --resolve "$hostname:$PORT_FORWARD_TLS_LOCAL_PORT:127.0.0.1" \
      "https://$hostname:$PORT_FORWARD_TLS_LOCAL_PORT/" 2> "$E2E_TMP/https-curl.err") \
      || fail "$context: HTTPS GET / with Host $hostname failed: $(cat "$E2E_TMP/https-curl.err")"
  fi
  if [ "$body" != "$expected" ]; then
    fail "$context: HTTPS body mismatch for $hostname: expected '$expected', got '$body'"
  fi
  log "$context: HTTPS $hostname returned '$expected'"
}

# Local port the Envoy data-plane Service port 443 is forwarded to. The tls
# scenario reaches the ClusterIP Service's HTTPS listener through this forward
# (no MetalLB in kind).
PORT_FORWARD_TLS_LOCAL_PORT=${PORT_FORWARD_TLS_LOCAL_PORT:-18443}

# envoy_https_responding: one bounded poll step, true when the forwarded TLS
# port answers any HTTPS response (even 404). -k accepts the test-only
# selfSigned certificate. The probe MUST send SNI echo.example.test: Envoy's
# HTTPS filter chain is hostname-specific (the ListenerSet listener), so a
# bare https://127.0.0.1/ with no SNI matches no filter chain and is closed.
# A dead forward or unprogrammed listener fails to connect/handshake (non-zero).
envoy_https_responding() {
  curl -sk -o /dev/null --max-time 2 \
    --resolve "echo.example.test:$PORT_FORWARD_TLS_LOCAL_PORT:127.0.0.1" \
    "https://echo.example.test:$PORT_FORWARD_TLS_LOCAL_PORT/"
}

# port_forward_envoy_tls: forward local PORT_FORWARD_TLS_LOCAL_PORT to the
# data-plane Service port 443 in the background, record the PID for cleanup,
# and wait until the TLS port responds. Replaces any earlier (HTTP) forward.
port_forward_envoy_tls() {
  require_cmd curl
  local svc
  svc=$(envoy_service)
  stop_port_forward
  log "port-forward service/$svc $PORT_FORWARD_TLS_LOCAL_PORT:443 in $GATEWAY_NAMESPACE"
  kubectl -n "$GATEWAY_NAMESPACE" port-forward "service/$svc" \
    "$PORT_FORWARD_TLS_LOCAL_PORT:443" > "$E2E_TMP/port-forward-tls.log" 2>&1 &
  PORT_FORWARD_PID=$!
  wait_for 60 envoy_https_responding \
    || fail "TLS port-forward to service/$svc did not answer on 127.0.0.1:$PORT_FORWARD_TLS_LOCAL_PORT within 60s"
}

# Rootless podman needs cgroup v2 (with user delegation) for kind nodes;
# fail loudly here instead of deep inside `kind create cluster`.
check_podman_prerequisites() {
  local rootless cgroup_version
  rootless=$(podman info --format '{{.Host.Security.Rootless}}' 2> /dev/null) \
    || fail "podman info failed; check that podman is usable for this user (rootless socket/service)"
  cgroup_version=$(podman info --format '{{.Host.CgroupsVersion}}' 2> /dev/null) || cgroup_version=
  if [ -z "$cgroup_version" ]; then
    # Older podman releases spell the template field without the "s".
    cgroup_version=$(podman info --format '{{.Host.CgroupVersion}}' 2> /dev/null) || cgroup_version=
  fi
  [ -n "$cgroup_version" ] || fail "could not determine the podman cgroup version"
  log "podman: rootless=$rootless cgroup=$cgroup_version"
  if [ "$rootless" = "true" ] && [ "$cgroup_version" != "v2" ]; then
    fail "rootless podman requires cgroup v2 for kind (found $cgroup_version); enable the unified cgroup hierarchy and user delegation"
  fi
}

setup_kind() {
  require_cmd podman kind kubectl helm curl python3
  # This harness always runs kind on podman, even on hosts that have the
  # docker CLI (a shared agent may have no Docker daemon); never override
  # an inherited provider choice.
  if [ -z "${KIND_EXPERIMENTAL_PROVIDER:-}" ]; then
    export KIND_EXPERIMENTAL_PROVIDER=podman
  fi
  # Preflight: record tool versions. The host kind is authoritative
  # (Controller/Database convention): any valid version is used as-is and
  # recorded, not pinned. Helm v3 and v4 both run this chart's commands.
  local kind_actual helm_actual
  kind_actual=$(kind version 2> /dev/null | awk '{print $2}')
  helm_actual=$(helm version --short 2> /dev/null)
  log "preflight: kind=${kind_actual:-unknown} helm=${helm_actual:-unknown} podman=$(podman --version 2> /dev/null) kubectl=$(kubectl version --client 2> /dev/null | head -n 1)"
  case "$helm_actual" in
    v3.* | v4.*) ;;
    *) fail "helm v3 or v4 required, found ${helm_actual:-unknown}" ;;
  esac
  check_podman_prerequisites
  if [ "${E2E_REUSE:-0}" = "1" ] && kind get clusters 2> /dev/null | grep -qx "$CLUSTER"; then
    log "reuse kind cluster $CLUSTER"
    kubectl wait --for=condition=Ready nodes --all --timeout=180s
    return
  fi
  log "create kind cluster $CLUSTER"
  log "runner: cpus=$(nproc 2> /dev/null || echo unknown) mem_kb=$(awk '/MemTotal/ {print $2}' /proc/meminfo 2> /dev/null || echo unknown)"
  local config="$E2E_TMP/kind-$CLUSTER.yaml"
  cat > "$config" << EOF
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
nodes:
- role: control-plane
EOF
  kind create cluster --name "$CLUSTER" --config "$config" --kubeconfig "$KUBECONFIG" \
    || fail "kind cluster creation failed; check the runner CPU/memory/disk"
  kubectl wait --for=condition=Ready nodes --all --timeout=180s
}

# prepare_environment: cluster preflight only. The Envoy Gateway/chart
# install lives in the `install` scenario so `E2E_ONLY=programming` can run
# against an uninstalled cluster (the TDD red path) or a reused one.
prepare_environment() {
  setup_kind
}

# dump_diagnostics: bounded failure diagnostics. The orchestrator's ERR
# trap (`dump_diagnostics; exit 1`) exits immediately afterwards, so
# disabling errexit here never lets a failing run continue.
dump_diagnostics() {
  trap - ERR
  set +e
  local dir="$E2E_TMP/diagnostics"
  mkdir -p "$dir"
  printf '\n===== diagnostics (%s) =====\n' "$dir" >&2
  if [ -n "${CLUSTER:-}" ] && command -v kubectl > /dev/null 2>&1 \
    && [ -f "${KUBECONFIG:-}" ]; then
    kubectl get nodes -o wide > "$dir/nodes.txt" 2>&1
    tail -n 20 "$dir/nodes.txt" >&2
    kubectl get gatewayclass -o yaml > "$dir/gatewayclasses.yaml" 2>&1
    kubectl get gateway,listenerset,httproute -A -o yaml > "$dir/gateway-api.yaml" 2>&1
    kubectl -n envoy-gateway-system get pods -o wide > "$dir/eg-pods.txt" 2>&1
    kubectl -n envoy-gateway-system logs deployment/envoy-gateway --tail=100 \
      > "$dir/eg-logs.txt" 2>&1
    kubectl -n "$GATEWAY_NAMESPACE" get pods,deploy,svc,endpoints -o wide \
      > "$dir/namespace-resources.txt" 2>&1
    kubectl -n cert-manager get pods -o wide > "$dir/cert-manager-pods.txt" 2>&1
    kubectl -n cert-manager logs deployment/cert-manager --tail=100 \
      > "$dir/cert-manager-logs.txt" 2>&1
    kubectl -n "$GATEWAY_NAMESPACE" get certificate,issuer,certificaterequest,order -o yaml \
      > "$dir/tls-resources.yaml" 2>&1
    tail -n 20 "$dir/eg-pods.txt" >&2
    tail -n 20 "$dir/namespace-resources.txt" >&2
    tail -n 20 "$dir/cert-manager-pods.txt" >&2
  fi
}

cleanup() {
  set +e
  if [ -n "${PORT_FORWARD_PID:-}" ]; then
    kill "$PORT_FORWARD_PID" 2> /dev/null
    PORT_FORWARD_PID=
  fi
  if [ "${E2E_KEEP:-0}" != "1" ] && [ "${E2E_REUSE:-0}" != "1" ] && [ -n "${CLUSTER:-}" ]; then
    # Delete only the cluster this run created; never `kind delete clusters`.
    kind delete cluster --name "$CLUSTER" --kubeconfig "${KUBECONFIG:-}" 2> /dev/null
    # Remove only a kubeconfig this harness created under $E2E_TMP; an
    # inherited KUBECONFIG belongs to the developer and must survive.
    case "${KUBECONFIG:-}" in
      "$E2E_TMP"/*) rm -f "$KUBECONFIG" ;;
    esac
  fi
  if [ "${E2E_KEEP:-0}" != "1" ] && [ -n "${E2E_TMP:-}" ]; then
    rm -rf "$E2E_TMP"
  fi
}
