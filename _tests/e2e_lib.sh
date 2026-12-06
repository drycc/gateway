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

# Pinned tool versions. kind v0.32.0 matches the local runner and the
# Passport/Controller harnesses; helm v4 matches the render gate.
KIND_VERSION=${KIND_VERSION:-v0.32.0}

# Container runtime kind talks to; mirrors setup_kind's provider choice.
container_runtime() {
  if [ -n "${KIND_EXPERIMENTAL_PROVIDER:-}" ]; then
    printf '%s\n' "$KIND_EXPERIMENTAL_PROVIDER"
  elif command -v docker > /dev/null 2>&1; then
    printf 'docker\n'
  else
    printf 'podman\n'
  fi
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
  require_cmd podman kind kubectl helm
  # This harness always runs kind on podman, even on hosts that have the
  # docker CLI (a shared agent may have no Docker daemon); never override
  # an inherited provider choice.
  if [ -z "${KIND_EXPERIMENTAL_PROVIDER:-}" ]; then
    export KIND_EXPERIMENTAL_PROVIDER=podman
  fi
  # Preflight: record tool versions and pin kind/helm behavior.
  local kind_actual helm_actual
  kind_actual=$(kind version 2> /dev/null | awk '{print $2}')
  helm_actual=$(helm version --short 2> /dev/null)
  log "preflight: kind=${kind_actual:-unknown} helm=${helm_actual:-unknown} podman=$(podman --version 2> /dev/null) kubectl=$(kubectl version --client 2> /dev/null | head -n 1)"
  if [ "$kind_actual" != "$KIND_VERSION" ]; then
    fail "kind $KIND_VERSION required, found ${kind_actual:-unknown}; install the pinned kind or set KIND_VERSION"
  fi
  case "$helm_actual" in
    v4.*) ;;
    *) fail "helm v4 required, found ${helm_actual:-unknown}" ;;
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

# prepare_environment: cluster preflight only in the skeleton; Task 3
# extends it with image build/load and the Envoy Gateway/chart install.
prepare_environment() {
  setup_kind
}

# dump_diagnostics: bounded failure diagnostics. Skeleton stub; Task 3
# fills in the Envoy Gateway / Gateway API collections. The orchestrator's
# ERR trap (`dump_diagnostics; exit 1`) exits immediately afterwards, so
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
