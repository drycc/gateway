#!/usr/bin/env bash
# Static render gate: helm lint and helm template both values sets and assert
# the Gateway API wiring. Standard library only: no venv, pip, or PyPI access
# is required on the exec agent.
set -euo pipefail

for cmd in python3 helm; do
  if ! command -v "$cmd" > /dev/null 2>&1; then
    echo "FAIL: required command not found: $cmd" >&2
    exit 1
  fi
done

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
work_dir="$(mktemp -d "${TMPDIR:-/tmp}/gateway-render.XXXXXX")"
cleanup() { rm -rf "$work_dir"; }
trap cleanup EXIT

cd "$repo_root"
python3 -m unittest _tests/test_render_assertions.py -v

for mode in default cert-manager; do
  values="_tests/render-values.yaml"
  if [ "$mode" = "cert-manager" ]; then
    values="_tests/render-values-tls.yaml"
  fi
  helm lint charts/gateway -f "$values"
  rendered="$work_dir/rendered-$mode.yaml"
  helm template drycc-gateway charts/gateway -f "$values" > "$rendered"
  python3 _tests/render-assertions.py --mode "$mode" "$rendered"
  echo "render assertions passed: $mode"
done

echo "render gate passed (default, cert-manager)"