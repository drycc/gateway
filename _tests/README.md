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
`e2e_cluster_name`, `setup_kind`, `cleanup`, `dump_diagnostics`), mirroring
the Passport/Controller harness conventions. The skeleton ships only a
read-only `smoke` scenario; the Envoy Gateway install, routing, TLS, and
upgrade scenarios land in Task 3.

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
_tests/gateway-e2e.sh --only smoke
```

Environment:

- `PROFILE=core|extended` — scenario profile (default `core`).
- `E2E_REUSE=1` — reuse the fixed `drycc-gateway-e2e-dev` cluster;
  its kubeconfig lives under `~/.cache/drycc-gateway-e2e/`.
- `E2E_KEEP=1` — keep the cluster and artifacts after the run.
- `E2E_ONLY=<scenario>` — run one scenario (hyphenated name).
- `DEV_REGISTRY` — image registry coordinates (default
  `registry.drycc.cc`).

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
executables record their arguments, so no cluster is created. Covers
missing-tool failure, cluster naming, cleanup surgery (including the
inherited-KUBECONFIG case), the podman provider/cgroup preflight, and the
orchestrator `--list`/unknown-scenario behavior.
