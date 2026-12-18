# Gateway tests

## Static render gate

`test-render.sh` runs `helm lint` and `helm template` on `charts/gateway`
for two values sets and asserts the Gateway API wiring with
`render-assertions.py`:

- `render-values.yaml` (self-signed mode, the default): `gatewayClass: eg`,
  one HTTP app (`e2e-echo`, hostname `echo.example.test`) and one TCP app
  (`e2e-tcp`, port 9000), `global.certificateIssuer: selfSigned`. Both the
  Gateway-level and the ListenerSet `https-443` listeners render
  unconditionally and must carry `tls.mode: Terminate` with a
  `drycc-tls` certificateRef (an HTTPS listener without TLS is marked
  Invalid per-listener by Envoy Gateway). The Issuer must render
  `selfSigned: {}` and no `acme` block.
- `render-values-tls.yaml` (ACME mode): the same apps with
  `global.certificateIssuer: acme`; the Issuer must render the ACME block
  and no `selfSigned`. Both modes assert one service HTTPRoute per app on
  the `https-443-<app>` listener (with backendRefs) plus an
  `<app>-https-redirect` HTTPRoute on the `http-80-<app>` listener carrying
  `RequestRedirect {scheme: https, port: 443, statusCode: 301}` and no
  backendRefs. An unknown `certificateIssuer` value must fail rendering.
- `render-values-external.yaml` (external mode): the same apps with
  `global.certificateIssuer: external`. The chart renders no Issuer or
  Certificate, keeps the `https-443` listeners referencing the pre-created
  `drycc-tls` Secret, and an operator-provided certificate satisfies
  the listener.

### Python dependency

The assertions are **standard library only** and require only `python3` and
`helm` on the runner. They do not use PyYAML, a virtualenv, pip, or PyPI
egress: Helm's output for this chart is a small, regular YAML subset, and
`render-assertions.py` splits documents and inspects indentation-aware blocks.

### Running

```bash
make test-render          # unit tests + lint + both render modes
_tests/test-render.sh     # same, without make
```

The unit tests alone (standard library only):

```bash
python3 -m unittest _tests/test_render_assertions.py -v
```

`render-assertions.py --mode self-signed|acme|external <rendered.yaml>` prints
one violation per line and exits 1 if any assertion fails.

## E2E harness (kind)

`gateway-e2e.sh` is the component E2E orchestrator; `e2e_lib.sh` holds the
shared helpers (`log`, `warn`, `fail`, `require_cmd`, `wait_for`,
`e2e_cluster_name`, `setup_kind`, `cleanup`, `dump_diagnostics`, the
Envoy Gateway install helpers, and the Gateway API status check steps),
mirroring the Passport/Controller harness conventions. The chart always
serves HTTPS: port 443 carries the platform certificate (self-signed by
default, ACME when selected) and port 80 only redirects to HTTPS and
carries ACME challenges. Core covers the install (including cert-manager,
which reconciles the chart's Issuer and Certificate), Gateway API
programming, and HTTP-to-HTTPS plus HTTPS routing; the extended profile
appends `upgrade` (route add/remove idempotency), `tls` (the ACME issuer
wiring; kind substitutes a test-only selfSigned Issuer because it has no
public ingress), then `external` (an operator-provided certificate; the chart
manages no Issuer or Certificate). `upgrade` runs before `tls` so its chart
upgrades never revert the test-only Issuer, and `external` runs last because
it replaces the chart-managed certificate with an unmanaged one.

The `install` scenario matches Workflow `install_gateway`:

1. Render `gateway-crds-helm` (Gateway API **standard** channel + Envoy
   Gateway CRDs) and apply with `kubectl apply --server-side
   --force-conflicts` — the rendered CRDs exceed the 1MB helm release
   Secret limit. The `ListenerSet` CRD is asserted right after the apply;
   a standard channel without it fails the run with the list of CRDs
   actually present (a product gap, never a skip).
2. Preload the EG control-plane image into kind, then install
   `gateway-helm` in `envoy-gateway-system` with `crds.enabled=false`
   and `config.envoyGateway.provider.kubernetes.deploy.type=GatewayNamespace`.
3. Apply `EnvoyProxy/eg` and `GatewayClass/eg` with
   `envoyService.type: ClusterIP` (no MetalLB in kind). EnvoyProxy is
   applied **before** the GatewayClass: EG v1.10.0 evaluates
   `parametersRef` only on GatewayClass events, so a GatewayClass created
   first can stick at `Accepted=False` (`InvalidParameters`).
4. Install cert-manager with `crds.enabled=true` and
   `config.gatewayAPI.enabled=true` before the chart: the chart always
   renders `Certificate/drycc-tls` and `Issuer/drycc-issuer`, and the
   self-signed Issuer must reconcile for the HTTPS listener to program.
5. Preload the managed Envoy data-plane image, then install
   `charts/gateway` with `_tests/values.yaml` (one HTTP app `e2e-echo`,
   hostname `echo.example.test`, `certificateIssuer: selfSigned`) into
   `drycc-gateway`.
6. Preload the pinned `hashicorp/http-echo:0.2.3` image into kind and apply
   `_tests/echo.yaml` (Deployment/Service `e2e-echo:8080` in
   `drycc-gateway`, matching the chart's namespace-local `backendRefs`).

All three images (EG controller, Envoy data plane, echo) are pulled on the
host, saved with `podman save --format docker-archive`, and loaded with
`kind load image-archive`: kind-node registry egress can differ from the
host's (observed live: node DNS for `registry-1.docker.io` times out while
host pulls succeed), so pods must never depend on in-cluster docker.io
pulls. `kind load docker-image` is deliberately not used — it shells out
to the docker CLI even under the podman provider.

The `programming` scenario asserts, with bounded 300s condition waits and
no fixed sleeps: `GatewayClass/eg` Accepted; `Gateway/drycc-gateway`
Accepted and Programmed; `Certificate/drycc-tls` Ready with the
`drycc-tls` Secret carrying `tls.crt`/`tls.key`;
`ListenerSet/drycc-listenerset` Accepted with both the `http-80-e2e-echo`
and `https-443-e2e-echo` listeners; the Gateway-level `https-443` listener
and the ListenerSet's `https-443-e2e-echo` listener Programmed with
attached routes; `HTTPRoute/e2e-echo` on the HTTPS listener and
`HTTPRoute/e2e-echo-https-redirect` on the HTTP listener Accepted and
ResolvedRefs; and the Envoy data-plane Deployment/Service (discovered by
the `gateway.envoyproxy.io/owning-gateway-name=drycc-gateway` label) Ready.

The `http-routing` scenario sends real traffic through the Envoy data
plane. `envoy_service` discovers the data-plane Service by the
`gateway.envoyproxy.io/owning-gateway-name=drycc-gateway` label in
`drycc-gateway` (it fails loudly, naming them, if zero or multiple Services
match, and fails with the captured stderr when kubectl itself fails).
`port_forward_envoy` forwards `18080:80` to that ClusterIP Service in the
background (no MetalLB in kind), records the PID for `cleanup`, and waits
until `/` responds; the forward is restartable because a rollout can kill
it. Plaintext traffic must **not** reach a backend: the request
`curl -H 'Host: echo.example.test' http://127.0.0.1:18080/` must return
`301` with a `Location` on `https://echo.example.test/`
(`assert_http_redirects_to_https`), and an unknown Host
(`nope.example.test`) must return `404` (`assert_http_404`). The scenario
then switches to the TLS forward and `assert_https_body` requires
`curl -fsSk --resolve echo.example.test:18443:127.0.0.1
https://echo.example.test:18443/` to return the exact body the echo
backend was started with — read from the `-text` argument in
`_tests/echo.yaml` (`echo_expected_text`), not a hardcoded copy and not
merely HTTP 200.

The `upgrade` scenario (extended profile) asserts route add/remove
idempotency. It is self-contained: the base install helpers are idempotent,
so `E2E_ONLY=upgrade` works on a fresh cluster as well as after the core
scenarios. It installs the base chart plus a second echo backend
(`_tests/echo-2.yaml`, Deployment/Service `e2e-echo-2:8080`,
`-text=e2e-echo-2`), then runs the add/remove pair **twice**:

1. **Add**: `upgrade_chart` runs `helm upgrade --install gateway
   charts/gateway -f _tests/values-upgrade.yaml --wait --timeout 10m`.
   `values-upgrade.yaml` keeps `e2e-echo` and adds `e2e-echo-2` (HTTP,
   `echo2.example.test`), with `certificateIssuer: selfSigned`. Bounded
   waits assert the Gateway stays Accepted/Programmed
   (`wait_gateway_programmed`), the Certificate stays Ready, and the
   service and redirect routes of both apps are Accepted/ResolvedRefs
   (`httproute_parents_ready`, `httproute_redirect_parent_ready`). Live
   traffic through the Envoy forwards must return `301` for
   `Host: echo2.example.test` and the surviving app on port 80
   (`assert_http_redirects_to_https`) and the exact `e2e-echo-2` /
   `e2e-echo` bodies over TLS (`assert_https_body`).
2. **Remove**: `upgrade_chart` runs the same upgrade with `_tests/values.yaml`
   (the second app dropped). Bounded waits assert `HTTPRoute/e2e-echo-2` is
   gone (`httproute_absent`, true only on NotFound), the Gateway stays
   Programmed, and the surviving `HTTPRoute/e2e-echo` is still
   Accepted/ResolvedRefs and carries the chart's `release=gateway` label
   (`httproute_owned_by_release`) — the ownership half of the idempotency
   check. Live traffic must still redirect and return `e2e-echo` over TLS,
   and the removed `Host: echo2.example.test` must now 404
   (`assert_http_404`), proving the route is gone from the data plane, not
   just the API.

Repeating the pair twice proves successive `helm upgrade`s cause no ownership
or programming regression. The second backend is applied with `kubectl` (not
Helm), so it persists across rounds; only the chart's HTTPRoute and
ListenerSet listener are added and removed.

The `tls` scenario (extended profile) locks the ACME issuer wiring and live
HTTPS routing. The default profile already serves HTTPS with the
self-signed issuer, so this scenario selects `certificateIssuer: acme` and
substitutes a test-only Issuer. It is self-contained: the base install
helpers are idempotent, so `E2E_ONLY=tls` works on a fresh cluster as well
as after the core scenarios. The order is fixed by dependencies:
cert-manager's Gateway API support needs the Gateway API CRDs, and the
chart's `Certificate`/`Issuer` need cert-manager's CRDs.

1. `install_cert_manager` preloads the cert-manager controller, webhook,
   cainjector, and startupapicheck images into kind (the chart runs a
   startupapicheck Job that `helm --wait` blocks on), then installs the chart
   with `crds.enabled=true` and `config.gatewayAPI.enabled=true`. The pinned
   release is **v1.21.3**: `config.gatewayAPI.enabled`
   (`ControllerConfiguration.gatewayAPI`) only exists from cert-manager
   v1.21.0; older releases spell the toggle `enableGatewayAPI`.
2. `install_chart_tls` installs `charts/gateway` with `_tests/values-tls.yaml`
   (the same echo app as `values.yaml` but `certificateIssuer: acme`), so
   the chart renders the ACME `Issuer/drycc-issuer`; the listeners and
   `Certificate/drycc-tls` are part of every install now.
3. `use_test_issuer` is a **test-only** substitution: in ACME mode the
   chart ships an ACME (Let's Encrypt HTTP01) Issuer, but a kind cluster has
   no public ingress and can never satisfy HTTP01. It deletes the chart's `Issuer/drycc-issuer` (and
   any ACME `CertificateRequest`/`Order` already started) and recreates a
   `selfSigned` Issuer under the same name, so the Certificate issues
   immediately. The chart's production defaults are unchanged; a later helm
   upgrade re-creates the ACME Issuer, so the scenario re-runs this after any
   chart (re)install.
4. Bounded waits assert `Certificate/drycc-tls` `Ready=True`, the
   `drycc-tls` Secret carries `tls.crt`/`tls.key`, the Gateway stays
   Accepted/Programmed, the Gateway-level `https-443` listener is
   Programmed (`gateway_https_listener_programmed`), the ListenerSet's
   `https-443-e2e-echo` listener is Programmed with attached routes, and
   the echo HTTPRoute's `https-443-e2e-echo` parent and the
   `e2e-echo-https-redirect` route's `http-80-e2e-echo` parent are
   Accepted/ResolvedRefs. Both HTTPS listeners carry the
   `drycc-tls` certificateRef; the ListenerSet's hostname-specific
   listener is the serving entry point the live HTTPS request exercises.
5. The port-80 forward must answer `301` to HTTPS
   (`assert_http_redirects_to_https`); `port_forward_envoy_tls` then
   forwards `18443:443` to the data-plane ClusterIP Service (replacing the
   HTTP forward), and `assert_https_body` requires
   `curl -fsSk --resolve echo.example.test:18443:127.0.0.1
   https://echo.example.test:18443/` to return the exact echo body
   (`echo_expected_text`). `-k` accepts the test-only selfSigned certificate.

The `external` scenario (extended profile, last) locks the
operator-provided certificate mode. The chart installs with
`certificateIssuer: external`, which renders no Issuer or Certificate; the
harness then issues `Certificate/drycc-tls` through a same-namespace
self-signed Issuer, so the listeners resolve the secret without the chart
owning it. Bounded waits assert the Certificate is Ready, the Secret carries
both PEM fields, the chart-owned `Issuer/drycc-issuer` is absent, both HTTPS
listeners and both routes are Programmed/Accepted, and live traffic returns
the 301 redirect and the exact HTTPS echo body.

### Prerequisites

- `podman`, `kind`, `kubectl`, `helm`, `python3`, and `curl` on `PATH`.
  The host kind is authoritative (Controller/Database convention): any valid
  version is used as-is and recorded, not pinned. Helm v3 and v4 both run the
  chart commands; the CI e2e agent currently provides helm v3.22.1.
  `setup_kind` records the tool versions and fails loudly when a required
  command is missing or helm is not v3/v4.
- The chart release and the echo backends always install into the fixed
  namespace `drycc-gateway`: the `_tests` manifests hardcode it and the
  chart routes use namespace-local `backendRefs`. There is no namespace
  override (matching Storage's fixed `NAMESPACE` convention).
- Rootless podman requires cgroup v2 with user delegation; the preflight
  fails loudly on rootless cgroup v1 instead of deep inside cluster
  creation. The harness always selects the podman provider
  (`KIND_EXPERIMENTAL_PROVIDER=podman`), even on hosts with the docker
  CLI; an inherited provider choice is never overridden. Reused clusters
  also wait for node Ready before scenarios run.

### Running

```bash
make test-e2e             # PROFILE=core
make test-e2e-extended    # PROFILE=extended
_tests/gateway-e2e.sh --list
_tests/gateway-e2e.sh --only install
```

Environment:

- `PROFILE=core|extended` — scenario profile (default `core`).
- `E2E_REUSE=1` — reuse the fixed `drycc-gateway-e2e-dev` cluster;
  its kubeconfig lives under `~/.cache/drycc-gateway-e2e/`.
- `E2E_KEEP=1` — keep the cluster and artifacts after the run.
- `E2E_ONLY=<scenario>` — run one scenario (hyphenated name).
- `EG_CHARTS_URL` — OCI registry for the official Envoy Gateway charts
  (default `oci://docker.io/envoyproxy`). Helm has no registry-mirror
  mechanism; when docker.io is unreachable, set
  `EG_CHARTS_URL=oci://docker.m.daocloud.io/envoyproxy` (same chart
  digests).
- `ENVOY_GATEWAY_VERSION` — Envoy Gateway chart release (default
  `v1.10.0`, matching Workflow `install_gateway`).
- `ECHO_IMAGE` — pinned echo backend image preloaded into kind (default
  `docker.io/hashicorp/http-echo:0.2.3`).
- `EG_CONTROLLER_IMAGE` — EG control-plane/certgen image preloaded into
  kind (default `docker.io/envoyproxy/gateway:$ENVOY_GATEWAY_VERSION`).
- `EG_ENVOY_IMAGE` — managed Envoy data-plane image preloaded into kind
  and set explicitly in the harness `EnvoyProxy/eg` (default
  `docker.io/envoyproxy/envoy:distroless-v1.40.2`, the Envoy release EG
  v1.10.0 defaults to). It is pinned **by tag**, not by EG's built-in
  digest: `podman save` rewrites the image manifest, so a digest-pinned
  reference can never resolve from a preloaded archive. Override it
  together with `ENVOY_GATEWAY_VERSION`.
- `CERT_MANAGER_VERSION` — cert-manager chart release installed in every
  profile and used by the `tls` scenario (default `v1.21.3`;
  `config.gatewayAPI.enabled` requires v1.21+).
- `CM_CHARTS_URL` — OCI registry for the cert-manager chart (default
  `oci://quay.io/jetstack/charts`). Override like `EG_CHARTS_URL` when the
  upstream registry is unreachable.
- `CM_CONTROLLER_IMAGE`, `CM_WEBHOOK_IMAGE`, `CM_CAINJECTOR_IMAGE`,
  `CM_STARTUPAPICHECK_IMAGE` — cert-manager images preloaded into kind
  (default `quay.io/jetstack/cert-manager-<component>:$CERT_MANAGER_VERSION`).
- `PORT_FORWARD_TLS_LOCAL_PORT` — local port for the HTTPS data-plane forward
  (default `18443`).

Each fresh run creates a unique `drycc-gateway-e2e-<pid>-<epoch>` cluster.
`cleanup` deletes only that cluster (never a blanket `kind delete
clusters`), kills any port-forward, and removes only a kubeconfig the
harness created under `$E2E_TMP`; an inherited user `KUBECONFIG` outside
`$E2E_TMP` is preserved. Scenario names use hyphens in `E2E_ONLY` and on
the command line; the orchestrator maps them to `scenario_<underscored>`
functions.

### Harness unit tests

```bash
bash _tests/test_e2e_lib.sh
```

Runs with host bash only: fake `kind`/`kubectl`/`helm`/`podman`
executables record their arguments, so no cluster is created and no image
is pulled. Covers missing-tool failure, cluster naming, cleanup surgery
(including the inherited-KUBECONFIG case), the podman provider/cgroup
preflight, the install helpers (standard-channel render, server-side
apply, the ListenerSet assertion and its loud failure, `EG_CHARTS_URL`,
GatewayNamespace mode, image preloads), the routing helpers
(`envoy_service` label discovery, its zero/multiple-match failures, and
its kubectl-failure diagnostic, `port_forward_envoy` background forward
and readiness wait,
`restart_port_forward` PID replacement, `echo_expected_text` reading the
`-text` body), the TLS helpers (`install_cert_manager` image preloads and
Gateway API flag, `CM_CHARTS_URL`, `install_chart_tls` values,
`use_test_issuer` selfSigned substitution, the Certificate/Secret/
Gateway/ListenerSet/HTTPRoute TLS status steps including
`gateway_https_listener_programmed`, `port_forward_envoy_tls` 18443:443
forward and HTTP-forward replacement), the upgrade helpers
(`upgrade_chart` values and `--wait --timeout 10m`,
`install_echo_backend_2` preload/apply/rollout,
`echo_expected_text` reading a named manifest, the parameterized
`httproute_parents_ready`, `httproute_absent` NotFound-only deletion,
`httproute_owned_by_release` release-label ownership,
`gateway_accepted_programmed`/`wait_gateway_programmed`, and the
`assert_http_redirects_to_https` 301 handling, `assert_https_body` exact
body handling, `httproute_redirect_parent_ready`, and
`assert_http_404` traffic checks), and the orchestrator
`--list`/unknown-scenario behavior.

## Woodpecker pipelines

`.woodpecker/` holds one file per pipeline, so each can target a different
agent label:

| Pipeline | Agent label | Steps | Events |
|---|---|---|---|
| `test-linux.yml` | `type: exec` | `test` (`_tests/test-render.sh`) | `pull_request`, `push`, `tag`, `cron` |
| `e2e-linux.yml` | `type: e2e` | `e2e-smoke` (`PROFILE=core`), `e2e-extended` (`PROFILE=extended`) | smoke: `pull_request`, `push`, `tag`, `cron`; extended: `push`, `tag`, `cron` |
| `chart.yaml` | `type: exec` | `generate-chart` (package and `helm push`) | `push`, `tag` |

The E2E steps run only `_tests/gateway-e2e.sh` with `image: bash` and no
`environment`: the harness needs no publish or registry credentials, and every
image it preloads into kind comes from the public upstream registries in its
documented defaults.

`e2e-linux` declares `depends_on: test-linux`, so the render gate runs first.
`chart.yaml` declares `depends_on: [test-linux, e2e-linux]`: publication waits
for **both** the static render gate and the E2E pipelines. A failing render or
E2E run therefore blocks the chart from being pushed, on `push` and on `tag`.

The CI agents have hard prerequisites; the pipelines assume provisioned
runners and never create or configure one:

- The `type: exec` agent (render gate, chart publication) needs `python3` and
  `helm`. The render gate is standard library only: no venv, pip, or PyPI
  egress is required.
- The `type: e2e` agent needs `podman`, `kind`, `kubectl`, `helm`,
  `python3`, `curl`, and nested-container support (kind nodes run inside
  the agent). Extended runs need more CPU and memory than the core profile.

Publication is intentionally gated on **both** agents passing their gates
(`chart.yaml` `depends_on: [test-linux, e2e-linux]`).

## Verification evidence

Recorded on **2026-12-18** on branch **`feat/all-https-tls`** (this commit),
on a rootless podman host (cgroup v2). Each e2e run created a fresh per-run
kind cluster, deleted by the harness afterwards.

Commands and results:

| Command | Result |
|---|---|
| `_tests/test-render.sh` | PASS (19 unit tests; self-signed + ACME render assertions, unknown issuer rejected) |
| `PROFILE=core _tests/gateway-e2e.sh` | PASS (`install`, `programming`, `http-routing`: self-signed Certificate Ready, HTTP 301 to HTTPS, HTTPS body) |
| `PROFILE=extended _tests/gateway-e2e.sh` | PASS (adds `upgrade`, `tls`: Certificate stays Ready across upgrades, ACME issuer wiring with the test-only Issuer) |

Both e2e runs used rootless podman (`KIND_EXPERIMENTAL_PROVIDER=podman`)
and the host's kind/helm; no image or chart registry overrides were needed
(upstream docker.io and quay.io OCI pulls worked from the host).

Versions observed:

- kind **v0.32.0**; node image **`kindest/node:v1.36.1`** (Kubernetes
  v1.36.1, containerd 2.3.1, Debian 13 node OS)
- helm **v4.2.0+g0646808**; kubectl client **v1.36.1**; podman **5.8.1**
  (rootless, cgroup v2)
- Envoy Gateway **v1.10.0** (`gateway-helm` chart, GatewayNamespace mode);
  control-plane image `docker.io/envoyproxy/gateway:v1.10.0`
- Gateway API **standard channel bundle v1.6.1** (bundled by
  `gateway-crds-helm` v1.10.0); `listenersets.gateway.networking.k8s.io`
  CRD present after apply
- Envoy data plane `docker.io/envoyproxy/envoy:distroless-v1.40.2`
- cert-manager **v1.21.3** (controller, webhook, cainjector, and
  startupapicheck images at the same tag)
- echo backend `docker.io/hashicorp/http-echo:0.2.3` (used by both
  `e2e-echo` and `e2e-echo-2`)
- Gateway chart `gateway-v1.1.0` (appVersion 1.0.0)

Scenario durations, from run log timestamps (host-side image caches were
warm from earlier runs, so preloads were fast):

| Phase | Core run | Extended run |
|---|---|---|
| preflight + cluster create | ~29 s | ~30 s |
| `install` | 19 s | 19 s |
| `programming` | 11 s | 10 s |
| `http-routing` | 2 s | 2 s |
| `upgrade` | — | 18 s |
| `tls` | — | 42 s |

A supplementary `E2E_ONLY=tls E2E_KEEP=1 _tests/gateway-e2e.sh` run (PASS)
captured live Gateway/ListenerSet status showing the Gateway-level
`https-443` listener `Programmed=False` (reason `Invalid`, no TLS block)
while the ListenerSet HTTPS listener served TLS; that run's cluster was
deleted afterwards. The follow-up fix gives the Gateway-level listener the
same `drycc-tls` certificateRef, and the `tls` scenario now asserts
that listener is Programmed (design §11).

### Follow-up hardening evidence

Recorded on **2026-12-06** on branch `fix/gateway-e2e-followups` (commit
`fix(gateway): harden https listener and e2e diagnostics`), on the same
rootless podman host class with warm host-side image caches:

| Command | Result |
|---|---|
| `_tests/test-render.sh` | PASS (14 unit tests; default + cert-manager render assertions, including the Gateway `https-443` TLS wiring) |
| `bash _tests/test_e2e_lib.sh` | PASS (63 checks, including the kubectl-failure diagnostic and `gateway_https_listener_programmed`) |
| `PROFILE=extended _tests/gateway-e2e.sh` | PASS (`install`, `programming`, `http-routing`, `upgrade`, `tls`); exit 0, ~120 s wall |

The extended run created the fresh cluster
`drycc-gateway-e2e-1799255-1796531060`, logged
`Gateway/drycc-gateway https-443 listener Programmed=True` (the new
assertion locking the chart fix), and auto-deleted the cluster afterwards;
the user's unrelated `-dev` clusters were untouched.
