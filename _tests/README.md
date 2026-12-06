# Gateway tests

## Static render gate

`test-render.sh` renders `charts/gateway` with `helm template` for two
values sets and asserts the Gateway API wiring with `render-assertions.py`:

- `render-values.yaml` (default mode): `gatewayClass: eg`, one HTTP app
  (`e2e-echo`, hostname `echo.example.test`) and one TCP app (`e2e-tcp`,
  port 9000), cert-manager disabled.
- `render-values-tls.yaml` (cert-manager mode): the same apps with
  `global.certManagerEnabled: true`.

### Python dependency

The assertions require PyYAML, pinned to **pyyaml==6.0.2**. The test
runner creates a temporary virtualenv under `${TMPDIR:-/tmp}`, installs
the pinned version there, and removes it on exit. Nothing is installed
into the host user site.

### Running

```bash
make test-render          # unit tests + both render modes
_tests/test-render.sh     # same, without make
```

The unit tests alone (any Python with PyYAML available):

```bash
python3 -m unittest _tests/test_render_assertions.py -v
```

`render-assertions.py --mode default|cert-manager <rendered.yaml>` prints
one violation per line and exits 1 if any assertion fails.

## E2E harness (kind)

`gateway-e2e.sh` is the component E2E orchestrator; `e2e_lib.sh` holds the
shared helpers (`log`, `warn`, `fail`, `require_cmd`, `wait_for`,
`e2e_cluster_name`, `setup_kind`, `cleanup`, `dump_diagnostics`, the
Envoy Gateway install helpers, and the Gateway API status check steps),
mirroring the Passport/Controller harness conventions. The core profile
runs `install`, `programming`, then `http-routing`; TLS and upgrade
scenarios land in later tasks.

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
4. Preload the managed Envoy data-plane image, then install
   `charts/gateway` with `_tests/values.yaml` (one HTTP app
   `e2e-echo`, hostname `echo.example.test`) into `drycc-gateway`.
5. Preload the pinned `hashicorp/http-echo:0.2.3` image into kind and apply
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
Accepted and Programmed; `ListenerSet/drycc-listenerset` Accepted with the
`http-80-e2e-echo` listener; `HTTPRoute/e2e-echo` parents all Accepted and
ResolvedRefs; and the Envoy data-plane Deployment/Service (discovered by
the `gateway.envoyproxy.io/owning-gateway-name=drycc-gateway` label) Ready.

The `http-routing` scenario sends real HTTP through the Envoy data plane.
`envoy_service` discovers the data-plane Service by the
`gateway.envoyproxy.io/owning-gateway-name=drycc-gateway` label in
`drycc-gateway` (it fails loudly, naming them, if zero or multiple Services
match). `port_forward_envoy` forwards `18080:80` to that ClusterIP Service
in the background (no MetalLB in kind), records the PID for `cleanup`, and
waits until `/` responds. The forward is restartable: a rollout can kill it,
so `restart_port_forward` kills/reaps the old PID and starts a fresh forward
before the assertions retry. The positive request
`curl -fsS -H 'Host: echo.example.test' http://127.0.0.1:18080/` must return
the exact body the echo backend was started with — read from the `-text`
argument in `_tests/echo.yaml` (`echo_expected_text`), not a hardcoded copy
and not merely HTTP 200. The negative request with an unknown Host
(`nope.example.test`) must return `404`
(`curl -s -o /dev/null -w '%{http_code}'`); any other code fails with the
code and response body.

### Prerequisites

- `podman`, `kind` (pinned **v0.32.0**, override with `KIND_VERSION`),
  `kubectl`, and `helm` v4 on `PATH`. `setup_kind` records their versions
  and fails loudly when a pin is not met.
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
- `DEV_REGISTRY` — image registry coordinates (default
  `registry.drycc.cc`).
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
(`envoy_service` label discovery and its zero/multiple-match failures,
`port_forward_envoy` background forward and readiness wait,
`restart_port_forward` PID replacement, `echo_expected_text` reading the
`-text` body), and the orchestrator `--list`/unknown-scenario behavior.
