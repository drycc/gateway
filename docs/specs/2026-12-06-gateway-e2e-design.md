# Gateway Component E2E and Static Render Gate Design

**Date:** 2026-12-06
**Status:** Implemented

## 1. Purpose

Add two gates to the Gateway repository:

- a cheap static render gate (`helm lint`, `helm template`, object assertions)
  that runs on every pull request; and
- a disposable kind E2E suite that installs Envoy Gateway, the Gateway API
  CRDs, cert-manager, the Gateway chart, and a real backend, then proves that
  the Gateway is programmed and that HTTP/HTTPS traffic actually reaches the
  backend.

The static gate proves the rendered objects are well-formed. The E2E proves the
runtime contract that the chart exists for. Neither replaces the other.

## 2. Why these suites exist

The Gateway repository is chart-only: six templates and `values.yaml`, with no
application code and no tests. Its only CI packages and publishes the chart on
push and tag. That leaves two gaps:

- A template can render an object with the wrong API version, a missing
  `parentRef`, a broken `sectionName`, or a listener that never attaches; the
  publish step happily ships it.
- The chart's value is runtime behavior: Envoy Gateway accepting the
  `GatewayClass`, programming the `Gateway`, attaching `ListenerSet` and
  `HTTPRoute`/`TCPRoute`/`UDPRoute` objects, issuing certificates, and routing
  real traffic. None of that is visible to `helm template`.

The Envoy Gateway migration was accepted with a one-off manual live run
(Workflow design §6). The Controller E2E extended networking profile asserts
that Gateway API objects exist and can be consumed, but its design explicitly
places live routing, certificate issuance, and data-plane correctness out of
scope. There is no repeatable Gateway-owned gate.

## 3. Goals

- A PR-sized static gate runs `helm lint`/`helm template` for the default and
  self-signed (default) and ACME value sets and asserts the API versions, gateway,
  listeners, listener set, and route parent references.
- `make test-e2e` installs the real chart into a disposable kind cluster with
  real Envoy Gateway, Gateway API CRDs, cert-manager, and a real backend.
- Core asserts GatewayClass acceptance, Gateway programming, ListenerSet and
  route status, and a real HTTP request through Envoy to the backend.
- Core asserts self-signed TLS issuance, HTTP-to-HTTPS redirection and HTTPS; extended asserts an upgrade that adds and removes
  routes without losing programming, and idempotent re-application.
- Failures leave diagnostics. The suite is self-contained in this repository.
- Publication depends on both the static gate and the E2E result.

## 4. Non-goals

- Installing the full `drycc/workflow` umbrella chart or deploying an
  application through Controller.
- Public ACME issuance against Let's Encrypt, public DNS, or MetalLB.
- Controller network-usage metering, VictoriaMetrics, or Cilium.
- Multi-cluster, production HA, performance, or disaster recovery.
- Replacing the Workflow live acceptance for a real platform install.

## 5. Anti-goals

- A render-only check presented as end-to-end coverage.
- A slow, flaky E2E on every Gateway PR.
- Asserting only that objects exist while traffic never flows.
- Printing certificate private keys or Secret values.
- Deleting or modifying clusters and resources the run did not create.

## 6. Constraints

- Envoy Gateway v1.10.0, installed in `GatewayNamespace` mode (one data plane
  per Gateway, in the Gateway's namespace).
- Gateway API standard channel CRDs, rendered from the bundled
  `gateway-crds-helm` chart and applied with `kubectl apply --server-side`,
  matching Workflow `install_gateway`.
- cert-manager is required by every profile: the chart always renders its Issuer and Certificate, and the self-signed issuer must reconcile for HTTPS to serve.
- The chart renders `Gateway`, `ListenerSet`, `HTTPRoute`/`TCPRoute`/`UDPRoute`,
  and optionally `Certificate` and `Issuer`. Every route uses
  `gateway.networking.k8s.io/v1`.
- The chart's `apps` list is replaced by the E2E values with a single echo
  backend, so the suite does not need the platform services.
- kind runs on the podman provider; no Docker dependency.
- The E2E runs on the shared `type: e2e` Woodpecker agent used by Controller,
  Database, and Storage. The suite does not provision runners.
- All tracked text is English.

## 7. Approaches considered

| Approach | What it covers | Trade-offs | Decision |
|---|---|---|---|
| **A. Static render gate plus component E2E** | Rendered-object correctness on every PR; real programming, routing, TLS, and upgrade on kind | Two pipelines to maintain; Envoy Gateway and cert-manager dominate E2E runtime | **Chosen** |
| B. Static render gate only | API versions, parentRefs, listener shape | Cannot prove programming, routing, certificate issuance, or upgrade behavior | Rejected as insufficient |
| C. Fold live scenarios into Controller E2E | Reuses Controller's kind harness and networking profile | Couples Gateway's release gate to Controller's pipeline; Controller's design excludes data-plane ownership | Rejected |

A is chosen because Gateway is a small chart whose entire risk is runtime, and
because a static gate alone would have missed every failure mode named in §2.

## 8. Design

### 8.1 Static render gate

Add a PR-facing pipeline with a `test` step:

- `helm lint charts/gateway` with self-signed (default) and ACME values.
- `helm template` with `gatewayClass=eg`, `global.platformDomain=example.test`,
  and a minimal `apps` list, twice: self-signed (default) and
  `global.certificateIssuer=acme`.
- Assertions over the rendered YAML:
  - every `kind: *Route` has `apiVersion: gateway.networking.k8s.io/v1`;
  - `Gateway/drycc-gateway` exists with `gatewayClassName: eg`,
    `allowedListeners.namespaces.from: All`, an `http-80` listener, and an
    `https-443` listeners unconditionally, carrying
    `tls.mode: Terminate` and a `drycc-tls` certificateRef;
  - `ListenerSet/drycc-listenerset` has a `parentRef` to `drycc-gateway` and a
    listener per HTTP app;
  - `HTTPRoute` objects point at the `ListenerSet` with the expected
    `sectionName`; non-HTTP routes point at the `Gateway` with the expected
    `sectionName`;
  - `Certificate/drycc-tls` includes every app
    hostname and `Issuer/drycc-issuer` exists;
  - no template references a hardcoded cluster domain.
- Optional best-effort: `kubeconform -strict -ignore-missing-schemas` for the
  built-in objects. Do not fail the gate on missing external CRD schemas; the
  E2E server-side apply validates the CRDs for real.

The render assertions live in `_tests/render-assertions.py` (stdlib only) so
they are testable and readable, not a long pipeline shell blob.

### 8.2 E2E topology

- One kind cluster per run, `drycc-gateway-e2e-<suffix>`; `E2E_REUSE=1` keeps a
  development cluster.
- `envoy-gateway-system` for the Envoy Gateway controller.
- `drycc-gateway` for the Gateway chart release and the echo backend. The chart
  routes use namespace-local `backendRefs`, so the backend must be in this
  namespace.
- Gateway API standard CRDs and Envoy Gateway CRDs are rendered and applied
  with server-side apply; the Envoy Gateway controller is installed with
  `crds.enabled=false` and `config.envoyGateway.provider.kubernetes.deploy.type=GatewayNamespace`.
- `GatewayClass/eg` and `EnvoyProxy/eg` match Workflow `install_gateway`, except
  that the E2E sets the Envoy service to `ClusterIP` (port-forward is used
  because kind has no LoadBalancer). No MetalLB.
- A tiny echo backend is pinned, preloaded, and exposed as `e2e-echo:8080`.
- The E2E values replace `apps` with one HTTP app:
  `e2e-echo`, hostname `echo.example.test`, service `e2e-echo:8080`.

### 8.3 Harness layout

```text
_tests/
  gateway-e2e.sh        # orchestrator: cluster, CRDs, Envoy Gateway, chart, scenarios, cleanup
  e2e_lib.sh            # logging, waits, image helpers, port-forward, diagnostics
  values.yaml           # one echo app, gatewayClass=eg, platformDomain=example.test
  render-assertions.py  # static render checks
  README.md             # prerequisites, profiles, failure artifacts
```

Orchestration is bash, matching the other Drycc component suites. HTTP
assertions use `curl` with an explicit `Host` header. The suite does not need a
Python HTTP client because there is no browser flow, cookie jar, or token.

### 8.4 Scenario matrix

**Core profile (PR gate)**

1. `install`
   - Create kind, preload images, apply CRDs, install Envoy Gateway, apply
     `GatewayClass/eg` and `EnvoyProxy/eg`.
   - Install the Gateway chart and the echo backend.
   - Assert the Envoy Gateway controller and data-plane Deployment are Ready.
2. `programming`
   - `GatewayClass/eg` is `Accepted`.
   - `Gateway/drycc-gateway` is `Accepted` and `Programmed`.
   - `ListenerSet/drycc-listenerset` is `Accepted`, and its
     `http-80-e2e-echo` listener is `Programmed`/attached.
   - `HTTPRoute/e2e-echo` is `Accepted` with `ResolvedRefs=True`.
3. `http-routing`
   - Discover the Envoy data-plane Service by its
     `gateway.envoyproxy.io/owning-gateway-name=drycc-gateway` label.
   - Port-forward it and assert `GET /` with `Host: echo.example.test`
     returns the echo response.
   - Assert an unknown `Host` returns 404.

**Extended profile (main/tag/cron)**

The implemented extended run order is
`install programming http-routing upgrade tls`: the three core scenarios
run first, then `upgrade`, then `tls`. `upgrade` runs before `tls` because
the chart upgrades it performs (self-signed mode) would otherwise re-create
the chart's ACME Issuer and revert the test-only selfSigned Issuer the `tls`
scenario substitutes.

4. `upgrade`
   - Add a second app through `helm upgrade`; assert its HTTPRoute parents
     are `Accepted`/`ResolvedRefs`, the Gateway stays Programmed, and live
     traffic reaches both apps.
   - Remove it; assert its HTTPRoute is deleted (NotFound), the surviving
     route keeps the Helm release label and programming, the removed
     hostname 404s, and the Gateway stays Programmed.
   - Run the add/remove pair twice; assert no ownership or programming
     regressions across successive upgrades.
5. `tls`
   - Install cert-manager with Gateway API support enabled.
   - Install the chart with `global.certificateIssuer=acme`.
   - Delete the chart's ACME `Issuer/drycc-issuer` and create a `selfSigned`
     Issuer under the same name, for the test cluster only, because kind
     cannot satisfy ACME HTTP01. The chart's production defaults are
     unchanged. The Certificate, its `dnsNames`, the ListenerSet
     `certificateRefs`, and the HTTPS listener remain the chart's own
     objects.
   - Assert `Certificate/drycc-tls` becomes `Ready`, the
     `drycc-tls` Secret exists, the HTTP listener redirects to HTTPS, the Gateway-level `https-443` listener
     is Programmed, and the ListenerSet HTTPS listener is Programmed with
     attached routes.
   - Port-forward the Envoy Service and assert `curl -k` with
     `Host: echo.example.test` succeeds over TLS.

**Optional scenarios (not implemented)**

- `cross-namespace` (optional in core): a second namespace with an allowed
  route to the listener set, proving `allowedRoutes.namespaces.from: All`.
  Not part of the implemented profiles.
- `tcp` (optional extended): a TCP app and TCP echo backend asserting
  `TCPRoute` `Accepted`/`ResolvedRefs` and live TCP bytes. Not part of the
  implemented profiles. UDP remains a separate decision; do not claim UDP
  coverage without a stable backend.

### 8.5 Assertion rules

- Assert real Kubernetes status conditions and real traffic, not just object
  existence.
- Use condition-based waits with bounded timeouts; no fixed sleeps.
- Isolate each scenario with unique hosts and backends; clean up after it.
- Never print Secret values or private keys. Print object names, conditions,
  and status reasons.
- Prefer Envoy Gateway and Gateway API status conditions over controller logs
  for pass/fail.
- `tls`: the suite deletes the chart's ACME `Issuer/drycc-issuer` and creates
  a same-name `selfSigned` Issuer for the test cluster only; the chart's
  production defaults are unchanged. The issuance and HTTPS assertions still
  target the chart's own Certificate, Secret, ListenerSet listener, and live
  traffic — only the Issuer is substituted. The suite also asserts the
  Gateway-level `https-443` listener is Programmed in every profile: the chart gives it the
  same `drycc-tls` certificateRef as the ListenerSet listener, so an
  HTTPS listener without TLS can never regress unnoticed. The redirect route's HTTP parent is asserted too.

### 8.6 Diagnostics and cleanup

- `E2E_KEEP=1` preserves the cluster and artifacts.
- On failure, dump GatewayClass/Gateway/ListenerSet/route status, Envoy
  Gateway and data-plane logs, Events, and `kubectl get all -A`.
- Cleanup deletes only the kind cluster and temporary directory created by the
  run. Never blanket-delete clusters or namespaces.

### 8.7 CI and local entry points

- Migrate `.woodpecker.yml` to a `.woodpecker/` directory so pipelines can use
  different agent labels:
  - `test-linux.yml` (`type: exec`): static render gate on `pull_request`,
    `push`, `tag`, `cron`.
  - `e2e-linux.yml` (`type: e2e`): core on `pull_request`, `push`, `tag`,
    `cron`; extended on `push`, `tag`, `cron`; `depends_on: test-linux`.
  - `chart.yaml`: existing chart packaging/publishing, `depends_on:
    [test-linux, e2e-linux]`.
- `Makefile`: `test-render`, `test-e2e`, `test-e2e-extended`; keep `test`
  style-only if a style target exists.
- Local development uses `E2E_REUSE=1` and optionally `E2E_KEEP=1`.

### 8.8 Cross-component boundary

The Workflow live acceptance (§6 of the Envoy Gateway migration design) still
owns the full platform install: real Controller apps, MetalLB addresses,
platform-component reachability, metrics, and public ACME. This suite proves
the Gateway chart and its Envoy/cert-manager wiring in isolation. It does not
claim the full platform acceptance.

## 9. Decisions made in this design

These are my calls, open to correction:

- Static render gate plus component E2E, owned by Gateway.
- Static gate runs on PRs; E2E core on PRs, extended on main/tag/cron.
- kind with the podman provider and a port-forwarded Envoy `ClusterIP` service;
  no MetalLB and no public ACME.
- The E2E values replace `apps` with one echo backend.
- TLS issuance is tested by replacing the ACME Issuer with a test-only
  self-signed Issuer; the chart's Certificate, listeners, and secret wiring
  stay under test.
- TCP was considered but not implemented; UDP is not claimed without a
  stable backend.
- Publication depends on the static gate and E2E.

## 10. Left to the builder

- Pin the kind node image, echo backend image, Envoy Gateway version, Gateway
  API CRD version, and cert-manager version.
- Decide the exact Envoy data-plane Service discovery label and port.
- `cross-namespace` and `tcp` were considered but not implemented; neither
  is part of the core or extended profiles.
- Decide runner timeout, artifact retention, and whether core runs on every PR
  given the shared `type: e2e` agent.
- Decide whether to add `values.schema.json` for the chart.

## 11. Risks

- **Envoy Gateway install cost and flakiness:** CRD apply, controller startup,
  and data-plane programming are the slow, flaky steps. Mitigate with bounded
  condition waits and diagnostics.
- **ACME in kind:** the chart's Issuer is ACME; testing real issuance needs a
  test-only issuer substitution. Document it clearly so the substitution is
  not mistaken for production behavior.
- **ListenerSet support:** the chart renders `ListenerSet` at
  `gateway.networking.k8s.io/v1`; assert the installed standard-channel CRDs
  include it before installing, or fail loudly.
- **Port-forward lifecycle:** Envoy rolls during install/upgrade; restart the
  forward like the Passport suite does.
- **Shared e2e agent capacity:** Envoy Gateway plus cert-manager is heavier
  than a pure chart render. Keep extended scenarios off PRs.
- **Kubeconform schema drift:** external CRD schemas are versioned with Envoy
  Gateway and Gateway API; treat missing schemas as non-fatal and rely on
  server-side apply in the E2E.
- **Gateway-level HTTPS listener was Invalid (fixed):** the chart's
  Gateway-level `https-443` listener previously rendered without a `tls`
  block, so Envoy Gateway marked that listener `Programmed=False` with
  reason `Invalid` ("Listener must have TLS set when protocol is HTTPS.")
  and the Gateway's `Accepted=True` condition carried reason
  `ListenersNotValid`, while the ListenerSet's `https-443-<app>` listener
  served TLS. The chart now gives the Gateway-level listener the same
  `drycc-tls` certificateRef (`tls.mode: Terminate`) as the ListenerSet
  listener. The render gate asserts that wiring in cert-manager mode, and
  the e2e `tls` scenario asserts the Gateway-level `https-443` listener is
  Programmed (and Accepted when that condition is present), alongside the
  existing ListenerSet HTTPS listener, route HTTPS parent, and live HTTPS
  traffic assertions.

## 12. Rollout

The implemented scenario order is
`install → programming → http-routing → upgrade → tls` (upgrade before tls
so the self-signed chart upgrades never revert the test-only Issuer).

1. Static render gate and PR pipeline.
2. E2E harness, Envoy Gateway install, chart install, core status assertions
   (`install`, `programming`).
3. Real HTTP routing and negative host (`http-routing`).
4. Upgrade/idempotency (`upgrade`); TCP was considered but not implemented.
5. ACME issuer wiring with the test-only selfSigned substitution, HTTPS, and certificate readiness (`tls`).
6. E2E CI, publication gating, evidence record, and design status.