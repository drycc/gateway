#!/usr/bin/env bash
# Static render gate: helm lint and helm template both values sets and
# assert the Gateway API wiring. PyYAML is installed into a throwaway venv
# under ${TMPDIR:-/tmp} (never the host user site) and removed on exit.
set -euo pipefail

# Hard prerequisite: the gate installs pinned PyYAML into a throwaway venv.
# Fail clearly on hosts without the venv module (e.g. Debian without
# python3-venv) instead of deep inside venv creation.
if ! python3 -m venv --help > /dev/null 2>&1; then
  echo "FAIL: python3 venv module is required for the render gate" >&2
  exit 1
fi

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
work_dir="$(mktemp -d "${TMPDIR:-/tmp}/gateway-render.XXXXXX")"
cleanup() { rm -rf "$work_dir"; }
trap cleanup EXIT

python3 -m venv "$work_dir/venv"
"$work_dir/venv/bin/pip" install --quiet --disable-pip-version-check "pyyaml==6.0.2"
venv_python="$work_dir/venv/bin/python"

cd "$repo_root"
"$venv_python" -m unittest _tests/test_render_assertions.py -v

for mode in default cert-manager; do
  values="_tests/render-values.yaml"
  if [ "$mode" = "cert-manager" ]; then
    values="_tests/render-values-tls.yaml"
  fi
  helm lint charts/gateway -f "$values"
  rendered="$work_dir/rendered-$mode.yaml"
  helm template drycc-gateway charts/gateway -f "$values" > "$rendered"
  "$venv_python" _tests/render-assertions.py --mode "$mode" "$rendered"
  echo "render assertions passed: $mode"
done

echo "render gate passed (default, cert-manager)"
