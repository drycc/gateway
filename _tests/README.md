# Gateway static render tests

`test-render.sh` renders `charts/gateway` with `helm template` for two
values sets and asserts the Gateway API wiring with `render-assertions.py`:

- `render-values.yaml` (default mode): `gatewayClass: eg`, one HTTP app
  (`e2e-echo`, hostname `echo.example.test`) and one TCP app (`e2e-tcp`,
  port 9000), cert-manager disabled.
- `render-values-tls.yaml` (cert-manager mode): the same apps with
  `global.certManagerEnabled: true`.

## Python dependency

The assertions require PyYAML, pinned to **pyyaml==6.0.2**. The test
runner creates a temporary virtualenv under `${TMPDIR:-/tmp}`, installs
the pinned version there, and removes it on exit. Nothing is installed
into the host user site.

## Running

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
