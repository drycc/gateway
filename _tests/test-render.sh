#!/usr/bin/env bash
# Static render gate: helm lint and helm template both issuer modes and assert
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

for mode in self-signed acme external; do
  values="_tests/render-values.yaml"
  if [ "$mode" = "acme" ]; then
    values="_tests/render-values-tls.yaml"
  elif [ "$mode" = "external" ]; then
    values="_tests/render-values-external.yaml"
  fi
  helm lint charts/gateway -f "$values"
  rendered="$work_dir/rendered-$mode.yaml"
  helm template drycc-gateway charts/gateway -f "$values" > "$rendered"
  python3 _tests/render-assertions.py --mode "$mode" "$rendered"
  echo "render assertions passed: $mode"
done

# An unknown issuer value must fail rendering instead of silently falling back
# to one of the two supported issuers.
if helm template drycc-gateway charts/gateway -f _tests/render-values.yaml \
    --set global.certificateIssuer=bogus > "$work_dir/bogus.yaml" 2> "$work_dir/bogus.err"; then
  echo "FAIL: global.certificateIssuer=bogus must fail rendering" >&2
  exit 1
fi
if ! grep -q "certificateIssuer" "$work_dir/bogus.err"; then
  echo "FAIL: the bogus-issuer error must name global.certificateIssuer" >&2
  cat "$work_dir/bogus.err" >&2
  exit 1
fi
echo "render rejected unknown issuer value"

echo "render gate passed (self-signed, acme, external)"