#!/usr/bin/env bash
# Unit tests for _tests/e2e_lib.sh and the gateway-e2e.sh orchestrator.
#
# Runs with host bash only. It must not create a kind cluster or call real
# cluster tools: fake executables live in a temporary PATH directory and
# record their arguments for assertions.
#
# Asserts:
#   - require_cmd fails (non-zero, clear message) for a missing tool and
#     succeeds for present tools.
#   - e2e_cluster_name honors E2E_REUSE: prints the fixed dev name when
#     E2E_REUSE=1, otherwise drycc-gateway-e2e-<pid>-<epoch>.
#   - cleanup deletes only the named cluster (never a blanket
#     `kind delete clusters`) and only $E2E_TMP; a KUBECONFIG inherited
#     from outside $E2E_TMP is never deleted; E2E_KEEP/E2E_REUSE
#     suppress the deletions they must suppress; the port-forward process
#     is killed too.
#   - setup_kind asserts podman/kind/kubectl/helm/curl/python3, records
#     versions, accepts the host kind/helm versions, rejects rootless cgroup v1,
#     selects the podman provider unless one is inherited, creates or reuses
#     the named cluster, and waits for node Ready on both paths.
#   - gateway-e2e.sh --list matches the scenario registry for both
#     PROFILE=core and PROFILE=extended, and unknown scenarios fail.
#   - install_gateway_crds renders the standard channel, applies
#     server-side, honors EG_CHARTS_URL, and fails loudly (reporting the
#     CRDs present) when the ListenerSet CRD is missing;
#     install_envoy_gateway uses GatewayNamespace mode with crds disabled.
#   - envoy_service discovers the data-plane Service by the owning-gateway
#     label, fails loudly on zero or multiple matches (naming them) and on a
#     kubectl failure (with its stderr, never the zero-match message);
#     port_forward_envoy forwards 18080:80 in the background and waits for
#     / to respond; restart_port_forward replaces a dead forward;
#     echo_expected_text reads the -text body from _tests/echo.yaml.
#   - the tls helpers: install_cert_manager preloads its images and installs
#     with Gateway API support (honoring CM_CHARTS_URL); install_chart_tls
#     uses values-tls.yaml; use_test_issuer swaps the ACME Issuer for a
#     selfSigned one; the Certificate/Secret/Gateway/ListenerSet/HTTPRoute
#     TLS status steps (including gateway_https_listener_programmed);
#     port_forward_envoy_tls forwards 18443:443 and replaces the HTTP
#     forward.
#   - the upgrade helpers: upgrade_chart helm-upgrades with a given values
#     file (--wait --timeout 10m); install_echo_backend_2 preloads/applies/
#     waits the second backend; echo_expected_text reads a named manifest;
#     httproute_parents_ready is parameterized by route name; httproute_absent
#     distinguishes NotFound from present/other errors; httproute_owned_by_release
#     checks the chart release label; gateway_accepted_programmed and
#     wait_gateway_programmed; assert_http_redirects_to_https/assert_https_body/assert_http_404 routing
#     checks.

# The tests deliberately set CLUSTER/KUBECONFIG/E2E_*/PATH/FAKE_* inside
# subshells for isolation; the sourced library (cleanup/setup_kind) reads
# them. Suppress the resulting unused-variable and subshell-modification
# notices file-wide rather than annotating every assignment.
# shellcheck disable=SC2030,SC2031,SC2034
set -u

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
LIB="$SCRIPT_DIR/e2e_lib.sh"

PASS=0
FAILED=0

check() {
  local desc=$1
  shift
  if "$@"; then
    printf 'ok - %s\n' "$desc"
    PASS=$((PASS + 1))
  else
    printf 'not ok - %s\n' "$desc" >&2
    FAILED=$((FAILED + 1))
  fi
}

TEST_TMP=$(mktemp -d "${TMPDIR:-/tmp}/gateway-e2e-lib-test.XXXXXX")
cleanup_test_tmp() { rm -rf "$TEST_TMP"; }
trap cleanup_test_tmp EXIT

# Fake `kind` records every invocation so we can prove cleanup is surgical.
FAKE_BIN="$TEST_TMP/fakebin"
KIND_LOG="$TEST_TMP/kind.log"
mkdir -p "$FAKE_BIN"
cat > "$FAKE_BIN/kind" << EOF
#!/usr/bin/env bash
printf 'kind %s\n' "\$*" >> "$KIND_LOG"
EOF
chmod +x "$FAKE_BIN/kind"
export PATH="$FAKE_BIN:$PATH"

# Pin E2E_TMP so sourcing the library does not allocate its own directory.
export E2E_TMP="$TEST_TMP/e2e"
mkdir -p "$E2E_TMP/bin"

if [ ! -f "$LIB" ]; then
  printf 'not ok - %s exists\n' "$LIB" >&2
  exit 1
fi

# shellcheck source=/dev/null
source "$LIB"

# ---------------------------------------------------------------- require_cmd

require_cmd_present_ok() {
  require_cmd sh bash
}

require_cmd_missing_fails() {
  local out status
  out=$(
    E2E_TMP="$TEST_TMP/require-cmd" \
      bash -c "source '$LIB'; require_cmd no-such-tool-e2e-xyz" 2>&1
  )
  status=$?
  [ "$status" -ne 0 ] || return 1
  printf '%s' "$out" | grep -q 'no-such-tool-e2e-xyz' || return 1
}

check "require_cmd succeeds for present commands" require_cmd_present_ok
check "require_cmd exits non-zero naming the missing tool" require_cmd_missing_fails

# ------------------------------------------------------------ e2e_cluster_name

cluster_name_reuse() {
  local name
  name=$(E2E_REUSE=1 e2e_cluster_name)
  [ "$name" = "drycc-gateway-e2e-dev" ]
}

cluster_name_fresh() {
  local name
  name=$(E2E_REUSE=0 e2e_cluster_name)
  case "$name" in
    drycc-gateway-e2e-[0-9]*-[0-9]*) return 0 ;;
    *) return 1 ;;
  esac
}

check "e2e_cluster_name prints the fixed dev name when E2E_REUSE=1" cluster_name_reuse
check "e2e_cluster_name prints drycc-gateway-e2e-<pid>-<epoch> otherwise" cluster_name_fresh

# -------------------------------------------------------------------- wait_for

wait_for_true_ok() {
  wait_for 0 true
}

wait_for_false_times_out() {
  ! wait_for 0 false
}

check "wait_for returns 0 when the command succeeds" wait_for_true_ok
check "wait_for returns 1 when the deadline passes" wait_for_false_times_out

# --------------------------------------------------------------------- cleanup

# cleanup must delete exactly one kind cluster, by name, and remove only
# $E2E_TMP. A decoy outside $E2E_TMP must survive.
cleanup_deletes_named_cluster_and_tmp_only() {
  : > "$KIND_LOG"
  local dir="$TEST_TMP/cleanup-delete"
  mkdir -p "$dir/sub"
  local kc="$dir/kubeconfig"
  touch "$kc"
  local decoy="$TEST_TMP/decoy"
  mkdir -p "$decoy"
  touch "$decoy/keep"

  (
    CLUSTER=drycc-gateway-e2e-4242-1700000000
    KUBECONFIG="$kc"
    E2E_TMP="$dir"
    E2E_REUSE=0
    E2E_KEEP=0
    cleanup
  )

  # Exactly one kind invocation, `delete cluster` with the explicit name.
  [ "$(wc -l < "$KIND_LOG")" -eq 1 ] || return 1
  grep -q '^kind delete cluster --name drycc-gateway-e2e-4242-1700000000 --kubeconfig '"$dir"'/kubeconfig$' "$KIND_LOG" || return 1
  # Never the blanket multi-cluster form.
  grep -q 'delete clusters' "$KIND_LOG" && return 1
  grep -q -- '--all' "$KIND_LOG" && return 1
  # Only $E2E_TMP (including the kubeconfig inside it) was removed.
  [ ! -e "$dir" ] || return 1
  [ -e "$decoy/keep" ] || return 1
}

cleanup_keeps_cluster_and_tmp_when_e2e_keep() {
  : > "$KIND_LOG"
  local dir="$TEST_TMP/cleanup-keep"
  mkdir -p "$dir"

  (
    CLUSTER=drycc-gateway-e2e-keep
    KUBECONFIG=""
    E2E_TMP="$dir"
    E2E_REUSE=0
    E2E_KEEP=1
    cleanup
  )

  [ ! -s "$KIND_LOG" ] || return 1
  [ -d "$dir" ]
}

cleanup_reuse_keeps_cluster_deletes_tmp() {
  : > "$KIND_LOG"
  local dir="$TEST_TMP/cleanup-reuse"
  mkdir -p "$dir"

  (
    CLUSTER=drycc-gateway-e2e-dev
    KUBECONFIG="$HOME/.cache/drycc-gateway-e2e/kubeconfig-drycc-gateway-e2e-dev"
    E2E_TMP="$dir"
    E2E_REUSE=1
    E2E_KEEP=0
    cleanup
  )

  [ ! -s "$KIND_LOG" ] || return 1
  [ ! -e "$dir" ]
}

check "cleanup deletes only the named cluster and \$E2E_TMP" \
  cleanup_deletes_named_cluster_and_tmp_only
check "cleanup keeps cluster and artifacts when E2E_KEEP=1" \
  cleanup_keeps_cluster_and_tmp_when_e2e_keep
check "cleanup keeps the cluster when E2E_REUSE=1" \
  cleanup_reuse_keeps_cluster_deletes_tmp

# cleanup must also kill the port-forward. The fake forward is a child of
# the subshell so `wait` can reap it: SIGTERM gives exit 143.
cleanup_kills_port_forward() {
  : > "$KIND_LOG"
  local dir="$TEST_TMP/cleanup-forward"
  mkdir -p "$dir"
  (
    CLUSTER=drycc-gateway-e2e-forward
    KUBECONFIG=""
    E2E_TMP="$dir"
    E2E_REUSE=0
    E2E_KEEP=0
    sleep 5 &
    local pid=$!
    PORT_FORWARD_PID=$pid
    cleanup
    wait "$pid" 2> /dev/null
    [ "$?" -eq 143 ]
  )
}

check "cleanup kills the port-forward" cleanup_kills_port_forward

# cleanup must never delete an inherited KUBECONFIG: only a kubeconfig the
# harness created under $E2E_TMP may be removed. The fake kind binary keeps
# the cluster deletion observable without a real cluster.
cleanup_preserves_inherited_kubeconfig() {
  : > "$KIND_LOG"
  local dir="$TEST_TMP/cleanup-inherited-tmp"
  local inherited_dir="$TEST_TMP/inherited"
  mkdir -p "$dir" "$inherited_dir"
  local kc="$inherited_dir/kubeconfig"
  printf 'inherited user kubeconfig\n' > "$kc"

  (
    CLUSTER=drycc-gateway-e2e-inherited
    KUBECONFIG="$kc"
    E2E_TMP="$dir"
    E2E_REUSE=0
    E2E_KEEP=0
    cleanup
  )

  # The inherited file survives with its content; only $E2E_TMP is removed.
  [ -f "$kc" ] || return 1
  grep -q 'inherited user kubeconfig' "$kc" || return 1
  [ ! -e "$dir" ] || return 1
  # The cluster deletion still targets exactly the named cluster.
  grep -q '^kind delete cluster --name drycc-gateway-e2e-inherited ' "$KIND_LOG" || return 1
}

cleanup_removes_harness_kubeconfig_under_tmp() {
  : > "$KIND_LOG"
  local dir="$TEST_TMP/cleanup-harness-kc"
  mkdir -p "$dir"
  local kc="$dir/kubeconfig"
  touch "$kc"

  (
    CLUSTER=drycc-gateway-e2e-harness-kc
    KUBECONFIG="$kc"
    E2E_TMP="$dir"
    E2E_REUSE=0
    E2E_KEEP=0
    cleanup
  )

  # The harness-created kubeconfig (and its $E2E_TMP) is gone.
  [ ! -e "$kc" ] || return 1
  [ ! -e "$dir" ]
}

check "cleanup preserves an inherited KUBECONFIG outside \$E2E_TMP" \
  cleanup_preserves_inherited_kubeconfig
check "cleanup removes a harness kubeconfig under \$E2E_TMP" \
  cleanup_removes_harness_kubeconfig_under_tmp

# ------------------------------------------------------------------ setup_kind

# make_setup_sandbox <dir> <kind-log> <kubectl-log> <podman-log>: a PATH
# directory with fake cluster tools plus symlinks to the coreutils
# setup_kind needs. Restricting PATH to this directory makes Docker
# presence deterministic: absent by default, or add a fake `docker` to
# simulate a host that has the CLI.
make_setup_sandbox() {
  local dir=$1 kind_log=$2 kubectl_log=$3 podman_log=$4
  mkdir -p "$dir"
  : > "$kind_log"; : > "$kubectl_log"; : > "$podman_log"
  local tool
  for tool in awk bash cat curl env grep head mkdir nproc python3 tail; do
    ln -sf "$(command -v "$tool")" "$dir/$tool"
  done
  cat > "$dir/kind" << EOF
#!/usr/bin/env bash
printf 'kind %s\n' "\$*" >> "$kind_log"
if [ "\$1" = "version" ]; then
  printf 'kind %s go1.26.3 linux/amd64\n' "\${FAKE_KIND_VERSION:-v0.32.0}"
fi
if [ "\$1" = "get" ] && [ "\$2" = "clusters" ]; then
  printf '%s\n' "\${FAKE_KIND_CLUSTERS:-}"
fi
exit 0
EOF
  cat > "$dir/kubectl" << EOF
#!/usr/bin/env bash
printf 'kubectl %s\n' "\$*" >> "$kubectl_log"
if [ "\$1" = "version" ]; then
  printf 'Client Version: v1.36.1\n'
fi
exit 0
EOF
  cat > "$dir/helm" << 'EOF'
#!/usr/bin/env bash
if [ "$1" = "version" ]; then
  printf '%s\n' "${FAKE_HELM_VERSION:-v4.2.0+g0646808}"
fi
exit 0
EOF
  cat > "$dir/podman" << EOF
#!/usr/bin/env bash
printf 'podman %s\n' "\$*" >> "$podman_log"
if [ "\$1" = "--version" ]; then
  printf 'podman version 5.8.1\n'
fi
if [ "\$1" = "info" ]; then
  if [ "\${FAKE_PODMAN_INFO_FAIL:-0}" = "1" ]; then
    exit 1
  fi
  case "\$3" in
    '{{.Host.Security.Rootless}}') printf '%s\n' "\${FAKE_PODMAN_ROOTLESS:-true}" ;;
    '{{.Host.CgroupsVersion}}')
      if [ "\${FAKE_PODMAN_LEGACY_FIELD:-0}" != "1" ]; then
        printf '%s\n' "\${FAKE_PODMAN_CGROUP:-v2}"
      fi
      ;;
    '{{.Host.CgroupVersion}}') printf '%s\n' "\${FAKE_PODMAN_CGROUP:-v2}" ;;
  esac
fi
exit 0
EOF
  chmod +x "$dir/kind" "$dir/kubectl" "$dir/helm" "$dir/podman"
}

setup_kind_creates_cluster_and_waits_ready() {
  local dir="$TEST_TMP/setup-ok"
  local kind_log="$TEST_TMP/setup-ok-kind.log"
  local kubectl_log="$TEST_TMP/setup-ok-kubectl.log"
  local podman_log="$TEST_TMP/setup-ok-podman.log"
  make_setup_sandbox "$dir" "$kind_log" "$kubectl_log" "$podman_log"
  (
    export PATH="$dir"
    unset KIND_EXPERIMENTAL_PROVIDER
    CLUSTER=drycc-gateway-e2e-setup-ok
    KUBECONFIG="$E2E_TMP/kubeconfig-setup-ok"
    E2E_REUSE=0
    setup_kind || exit 1
    # Docker is absent from the sandbox PATH, so podman must be selected.
    [ "${KIND_EXPERIMENTAL_PROVIDER:-}" = "podman" ]
  ) || return 1
  grep -q '^kind create cluster --name drycc-gateway-e2e-setup-ok --config .* --kubeconfig ' "$kind_log" || return 1
  grep -q '^kubectl wait --for=condition=Ready nodes --all --timeout=180s$' "$kubectl_log" || return 1
  # Preflight recorded the tool versions.
  grep -q '^kind version$' "$kind_log" || return 1
  grep -q '^podman --version$' "$podman_log" || return 1
}

setup_kind_keeps_existing_provider_with_docker() {
  local dir="$TEST_TMP/setup-docker"
  make_setup_sandbox "$dir" "$TEST_TMP/setup-docker-kind.log" \
    "$TEST_TMP/setup-docker-kubectl.log" "$TEST_TMP/setup-docker-podman.log"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$dir/docker"
  chmod +x "$dir/docker"
  (
    export PATH="$dir"
    export KIND_EXPERIMENTAL_PROVIDER=docker
    CLUSTER=drycc-gateway-e2e-setup-docker
    KUBECONFIG="$E2E_TMP/kubeconfig-setup-docker"
    E2E_REUSE=0
    setup_kind || exit 1
    [ "$KIND_EXPERIMENTAL_PROVIDER" = "docker" ]
  )
}

setup_kind_selects_podman_even_with_docker() {
  local dir="$TEST_TMP/setup-docker-unset"
  make_setup_sandbox "$dir" "$TEST_TMP/setup-docker-unset-kind.log" \
    "$TEST_TMP/setup-docker-unset-kubectl.log" "$TEST_TMP/setup-docker-unset-podman.log"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$dir/docker"
  chmod +x "$dir/docker"
  (
    export PATH="$dir"
    unset KIND_EXPERIMENTAL_PROVIDER
    CLUSTER=drycc-gateway-e2e-setup-docker-unset
    KUBECONFIG="$E2E_TMP/kubeconfig-setup-docker-unset"
    E2E_REUSE=0
    setup_kind || exit 1
    # The harness always runs kind on podman, even when the docker CLI
    # exists on the host (a shared agent may have no Docker daemon).
    [ "${KIND_EXPERIMENTAL_PROVIDER:-}" = "podman" ]
  )
}

setup_kind_reuse_waits_ready() {
  local dir="$TEST_TMP/setup-reuse"
  local kind_log="$TEST_TMP/setup-reuse-kind.log"
  local kubectl_log="$TEST_TMP/setup-reuse-kubectl.log"
  make_setup_sandbox "$dir" "$kind_log" "$kubectl_log" \
    "$TEST_TMP/setup-reuse-podman.log"
  (
    export PATH="$dir"
    export FAKE_KIND_CLUSTERS=drycc-gateway-e2e-dev
    CLUSTER=drycc-gateway-e2e-dev
    KUBECONFIG="$HOME/.cache/drycc-gateway-e2e/kubeconfig-drycc-gateway-e2e-dev"
    E2E_REUSE=1
    setup_kind
  ) || return 1
  # The existing cluster is reused, never recreated, and node Ready is
  # still asserted before scenarios run.
  grep -q 'create cluster' "$kind_log" && return 1
  grep -q '^kind get clusters$' "$kind_log" || return 1
  grep -q '^kubectl wait --for=condition=Ready nodes --all --timeout=180s$' "$kubectl_log"
}

setup_kind_accepts_host_kind_version() {
  local dir="$TEST_TMP/setup-hostkind" out status
  make_setup_sandbox "$dir" "$TEST_TMP/setup-hostkind-kind.log" \
    "$TEST_TMP/setup-hostkind-kubectl.log" "$TEST_TMP/setup-hostkind-podman.log"
  out=$(
    export PATH="$dir"
    export FAKE_KIND_VERSION=v0.33.0
    CLUSTER=drycc-gateway-e2e-hostkind
    KUBECONFIG="$E2E_TMP/kubeconfig-hostkind"
    E2E_REUSE=0
    setup_kind 2>&1
  )
  status=$?
  [ "$status" -eq 0 ] || return 1
  printf '%s' "$out" | grep -q 'kind=v0.33.0' || return 1
  grep -q 'create cluster' "$TEST_TMP/setup-hostkind-kind.log"
}

setup_kind_accepts_helm_v3() {
  local dir="$TEST_TMP/setup-helmv3" out status
  make_setup_sandbox "$dir" "$TEST_TMP/setup-helmv3-kind.log" \
    "$TEST_TMP/setup-helmv3-kubectl.log" "$TEST_TMP/setup-helmv3-podman.log"
  out=$(
    export PATH="$dir"
    export FAKE_HELM_VERSION=v3.22.1+gd6c1a0e
    CLUSTER=drycc-gateway-e2e-helmv3
    KUBECONFIG="$E2E_TMP/kubeconfig-helmv3"
    E2E_REUSE=0
    setup_kind 2>&1
  )
  status=$?
  [ "$status" -eq 0 ] || return 1
  printf '%s' "$out" | grep -q 'helm=v3.22.1' || return 1
}

setup_kind_fails_on_rootless_cgroup_v1() {
  local dir="$TEST_TMP/setup-cgv1" out status
  make_setup_sandbox "$dir" "$TEST_TMP/setup-cgv1-kind.log" \
    "$TEST_TMP/setup-cgv1-kubectl.log" "$TEST_TMP/setup-cgv1-podman.log"
  out=$(
    export PATH="$dir"
    export FAKE_PODMAN_ROOTLESS=true
    export FAKE_PODMAN_CGROUP=v1
    CLUSTER=drycc-gateway-e2e-cgv1
    KUBECONFIG="$E2E_TMP/kubeconfig-cgv1"
    E2E_REUSE=0
    setup_kind 2>&1
  )
  status=$?
  [ "$status" -ne 0 ] || return 1
  printf '%s' "$out" | grep -q 'cgroup v2' || return 1
  ! grep -q 'create cluster' "$TEST_TMP/setup-cgv1-kind.log"
}

setup_kind_rootful_cgroup_v1_ok() {
  local dir="$TEST_TMP/setup-rootful"
  local kind_log="$TEST_TMP/setup-rootful-kind.log"
  make_setup_sandbox "$dir" "$kind_log" \
    "$TEST_TMP/setup-rootful-kubectl.log" "$TEST_TMP/setup-rootful-podman.log"
  (
    export PATH="$dir"
    export FAKE_PODMAN_ROOTLESS=false
    export FAKE_PODMAN_CGROUP=v1
    CLUSTER=drycc-gateway-e2e-rootful
    KUBECONFIG="$E2E_TMP/kubeconfig-rootful"
    E2E_REUSE=0
    setup_kind
  ) || return 1
  grep -q '^kind create cluster --name drycc-gateway-e2e-rootful ' "$kind_log"
}

setup_kind_legacy_podman_field_ok() {
  local dir="$TEST_TMP/setup-legacy"
  local kind_log="$TEST_TMP/setup-legacy-kind.log"
  make_setup_sandbox "$dir" "$kind_log" \
    "$TEST_TMP/setup-legacy-kubectl.log" "$TEST_TMP/setup-legacy-podman.log"
  (
    export PATH="$dir"
    export FAKE_PODMAN_LEGACY_FIELD=1
    CLUSTER=drycc-gateway-e2e-legacy
    KUBECONFIG="$E2E_TMP/kubeconfig-legacy"
    E2E_REUSE=0
    setup_kind
  ) || return 1
  grep -q '^kind create cluster --name drycc-gateway-e2e-legacy ' "$kind_log"
}

setup_kind_fails_when_podman_unusable() {
  local dir="$TEST_TMP/setup-podman-fail" out status
  make_setup_sandbox "$dir" "$TEST_TMP/setup-podman-fail-kind.log" \
    "$TEST_TMP/setup-podman-fail-kubectl.log" "$TEST_TMP/setup-podman-fail-podman.log"
  out=$(
    export PATH="$dir"
    export FAKE_PODMAN_INFO_FAIL=1
    CLUSTER=drycc-gateway-e2e-podman-fail
    KUBECONFIG="$E2E_TMP/kubeconfig-podman-fail"
    E2E_REUSE=0
    setup_kind 2>&1
  )
  status=$?
  [ "$status" -ne 0 ] || return 1
  printf '%s' "$out" | grep -q 'podman info failed' || return 1
}

setup_kind_fails_without_podman() {
  local dir="$TEST_TMP/setup-no-podman" out status
  make_setup_sandbox "$dir" "$TEST_TMP/setup-no-podman-kind.log" \
    "$TEST_TMP/setup-no-podman-kubectl.log" "$TEST_TMP/setup-no-podman-podman.log"
  rm -f "$dir/podman"
  out=$(
    export PATH="$dir"
    CLUSTER=drycc-gateway-e2e-no-podman
    KUBECONFIG="$E2E_TMP/kubeconfig-no-podman"
    E2E_REUSE=0
    setup_kind 2>&1
  )
  status=$?
  [ "$status" -ne 0 ] || return 1
  printf '%s' "$out" | grep -q 'podman' || return 1
}

check "setup_kind creates the named cluster, waits Ready, selects podman" \
  setup_kind_creates_cluster_and_waits_ready
check "setup_kind reuse path waits for node Ready without recreating" \
  setup_kind_reuse_waits_ready
check "setup_kind keeps an inherited provider when Docker is present" \
  setup_kind_keeps_existing_provider_with_docker
check "setup_kind selects podman even when Docker is present" \
  setup_kind_selects_podman_even_with_docker
check "setup_kind accepts a host kind version and records it" \
  setup_kind_accepts_host_kind_version
check "setup_kind accepts helm v3 as well as v4" \
  setup_kind_accepts_helm_v3
check "setup_kind fails loudly on rootless podman with cgroup v1" \
  setup_kind_fails_on_rootless_cgroup_v1
check "setup_kind allows rootful podman with cgroup v1" \
  setup_kind_rootful_cgroup_v1_ok
check "setup_kind falls back to the legacy podman cgroup template field" \
  setup_kind_legacy_podman_field_ok
check "setup_kind fails loudly when podman info is unusable" \
  setup_kind_fails_when_podman_unusable
check "setup_kind fails when podman is missing" \
  setup_kind_fails_without_podman

# --------------------------------------------------------- install helpers

# make_install_sandbox <dir>: a restricted PATH directory with fake
# helm/kubectl/podman/kind that record invocations, plus coreutils symlinks.
# kubectl succeeds for `get crd listenersets...` unless FAKE_NO_LISTENERSET=1;
# podman `image exists` succeeds unless FAKE_IMAGE_EXISTS=1 (forces a pull).
make_install_sandbox() {
  local dir=$1
  mkdir -p "$dir"
  local tool
  for tool in awk bash cat env grep head mkdir rm sleep tail tr; do
    ln -sf "$(command -v "$tool")" "$dir/$tool"
  done
  cat > "$dir/helm" << EOF
#!/usr/bin/env bash
printf 'helm %s\n' "\$*" >> "$dir/helm.log"
if [ "\$1" = "template" ]; then
  printf 'rendered-crds\n'
fi
exit 0
EOF
  cat > "$dir/kubectl" << EOF
#!/usr/bin/env bash
printf 'kubectl %s\n' "\$*" >> "$dir/kubectl.log"
case "\$*" in
  *' -f -') cat > "$dir/apply-stdin.yaml" ;;
esac
if [ "\$1" = "get" ] && [ "\$2" = "crd" ] && [ "\${3:-}" = "listenersets.gateway.networking.k8s.io" ]; then
  [ "\${FAKE_NO_LISTENERSET:-0}" = "1" ] && exit 1
  exit 0
fi
if [ "\$1" = "get" ] && [ "\$2" = "crd" ] && [ "\${3:-}" = "-o" ]; then
  printf 'customresourcedefinition.apiextensions.k8s.io/gateways.gateway.networking.k8s.io\n'
fi
exit 0
EOF
  cat > "$dir/podman" << EOF
#!/usr/bin/env bash
printf 'podman %s\n' "\$*" >> "$dir/podman.log"
if [ "\$1" = "image" ] && [ "\$2" = "exists" ]; then
  [ "\${FAKE_IMAGE_EXISTS:-0}" = "1" ] && exit 1
fi
exit 0
EOF
  cat > "$dir/kind" << EOF
#!/usr/bin/env bash
printf 'kind %s\n' "\$*" >> "$dir/kind.log"
exit 0
EOF
  chmod +x "$dir/helm" "$dir/kubectl" "$dir/podman" "$dir/kind"
}

install_crds_applies_server_side_and_checks_listenerset() {
  local dir="$TEST_TMP/install-crds-ok"
  make_install_sandbox "$dir"
  (
    export PATH="$dir"
    CLUSTER=drycc-gateway-e2e-test
    install_gateway_crds
  ) > /dev/null 2>&1 || return 1
  grep -q '^helm template envoy-gateway-crds oci://docker.io/envoyproxy/gateway-crds-helm --version v1.10.0 --set crds.gatewayAPI.enabled=true --set crds.gatewayAPI.channel=standard --set crds.envoyGateway.enabled=true$' "$dir/helm.log" || return 1
  grep -q '^kubectl apply --server-side --force-conflicts -f ' "$dir/kubectl.log" || return 1
  grep -q '^kubectl get crd listenersets.gateway.networking.k8s.io$' "$dir/kubectl.log"
}

install_crds_fails_loudly_without_listenerset() {
  local dir="$TEST_TMP/install-crds-no-ls" out status
  make_install_sandbox "$dir"
  out=$(
    export PATH="$dir"
    export FAKE_NO_LISTENERSET=1
    CLUSTER=drycc-gateway-e2e-test
    install_gateway_crds 2>&1
  )
  status=$?
  [ "$status" -ne 0 ] || return 1
  printf '%s' "$out" | grep -q 'ListenerSet CRD missing' || return 1
  # The failure reports the CRDs actually present.
  printf '%s' "$out" | grep -q 'gateways.gateway.networking.k8s.io'
}

install_crds_honors_eg_charts_url() {
  local dir="$TEST_TMP/install-crds-mirror"
  make_install_sandbox "$dir"
  (
    export PATH="$dir"
    export EG_CHARTS_URL=oci://docker.m.daocloud.io/envoyproxy
    CLUSTER=drycc-gateway-e2e-test
    install_gateway_crds
  ) > /dev/null 2>&1 || return 1
  grep -q '^helm template envoy-gateway-crds oci://docker.m.daocloud.io/envoyproxy/gateway-crds-helm ' "$dir/helm.log"
}

install_envoy_gateway_uses_gateway_namespace_mode() {
  local dir="$TEST_TMP/install-eg"
  make_install_sandbox "$dir"
  (
    export PATH="$dir"
    CLUSTER=drycc-gateway-e2e-test
    install_envoy_gateway
  ) > /dev/null 2>&1 || return 1
  grep -q '^helm upgrade --install envoy-gateway oci://docker.io/envoyproxy/gateway-helm --version v1.10.0 -n envoy-gateway-system --create-namespace --set crds.enabled=false --set config.envoyGateway.provider.kubernetes.deploy.type=GatewayNamespace --wait --timeout 300s$' "$dir/helm.log" || return 1
  # The controller/certgen image is preloaded before the helm install.
  grep -q "^kind load image-archive $E2E_TMP/docker.io_envoyproxy_gateway_v1.10.0.tar --name drycc-gateway-e2e-test$" "$dir/kind.log"
}

install_chart_preloads_envoy_image() {
  local dir="$TEST_TMP/install-chart"
  make_install_sandbox "$dir"
  (
    export PATH="$dir"
    CLUSTER=drycc-gateway-e2e-test
    REPO_ROOT="$TEST_TMP/fake-repo"
    install_chart
  ) > /dev/null 2>&1 || return 1
  grep -q "^helm upgrade --install gateway $TEST_TMP/fake-repo/charts/gateway -n drycc-gateway --create-namespace -f $TEST_TMP/fake-repo/_tests/values.yaml$" "$dir/helm.log" || return 1
  grep -q "^kind load image-archive $E2E_TMP/docker.io_envoyproxy_envoy_distroless-v1.40.2.tar --name drycc-gateway-e2e-test$" "$dir/kind.log"
}

install_echo_backend_preloads_pulls_when_absent() {
  local dir="$TEST_TMP/install-echo"
  make_install_sandbox "$dir"
  (
    export PATH="$dir"
    export FAKE_IMAGE_EXISTS=1
    CLUSTER=drycc-gateway-e2e-test
    REPO_ROOT="$TEST_TMP/fake-repo"
    install_echo_backend
  ) > /dev/null 2>&1 || return 1
  grep -q '^podman pull docker.io/hashicorp/http-echo:0.2.3$' "$dir/podman.log" || return 1
  grep -q '^podman save --format docker-archive -o '"$E2E_TMP"'/docker.io_hashicorp_http-echo_0.2.3.tar docker.io/hashicorp/http-echo:0.2.3$' "$dir/podman.log" || return 1
  grep -q "^kind load image-archive $E2E_TMP/docker.io_hashicorp_http-echo_0.2.3.tar --name drycc-gateway-e2e-test$" "$dir/kind.log" || return 1
  grep -q "^kubectl apply -f $TEST_TMP/fake-repo/_tests/echo.yaml$" "$dir/kubectl.log" || return 1
  grep -q '^kubectl -n drycc-gateway rollout status deployment/e2e-echo --timeout=300s$' "$dir/kubectl.log"
}

install_gateway_class_orders_envoyproxy_first() {
  local dir="$TEST_TMP/install-gwc"
  make_install_sandbox "$dir"
  (
    export PATH="$dir"
    CLUSTER=drycc-gateway-e2e-test
    install_gateway_class
  ) > /dev/null 2>&1 || return 1
  grep -q '^kubectl apply --server-side -f -$' "$dir/kubectl.log" || return 1
  # EnvoyProxy must be applied before the GatewayClass referencing it.
  awk '/^kind: EnvoyProxy/{ep=NR} /^kind: GatewayClass/{gc=NR} END{exit !(ep && gc && ep<gc)}' \
    "$dir/apply-stdin.yaml" || return 1
  grep -q 'image: docker.io/envoyproxy/envoy:distroless-v1.40.2' "$dir/apply-stdin.yaml" || return 1
  grep -q 'type: ClusterIP' "$dir/apply-stdin.yaml"
}

check "install_gateway_crds renders standard channel and applies server-side" \
  install_crds_applies_server_side_and_checks_listenerset
check "install_gateway_crds fails loudly when the ListenerSet CRD is absent" \
  install_crds_fails_loudly_without_listenerset
check "install_gateway_crds honors EG_CHARTS_URL" \
  install_crds_honors_eg_charts_url
check "install_envoy_gateway installs GatewayNamespace mode with crds disabled" \
  install_envoy_gateway_uses_gateway_namespace_mode
check "install_gateway_class applies EnvoyProxy before GatewayClass, ClusterIP, pinned image" \
  install_gateway_class_orders_envoyproxy_first
check "install_chart preloads the Envoy data-plane image and installs the chart" \
  install_chart_preloads_envoy_image
check "install_echo_backend pulls when absent, preloads, applies, waits rollout" \
  install_echo_backend_preloads_pulls_when_absent

# ---------------------------------------------------------- routing helpers

# make_routing_sandbox <dir>: a restricted PATH directory with a fake
# kubectl and curl that model a real port-forward without a cluster.
#
# kubectl `get service` prints FAKE_ENVOY_SERVICE_NAMES. kubectl
# `port-forward` stays alive as a background sleep, appends to
# pf-started.log, installs a SIGTERM trap (append to pf-killed.log, drop the
# ready marker), and only THEN writes pf-ready. The fake curl succeeds only
# while pf-ready exists, so port_forward_envoy's readiness wait cannot
# return before the forward is actually up — mirroring real curl, which only
# answers once kubectl is listening. Without that gate the parent could
# restart/kill the forward before it finished starting (a startup race).
# Start/kill counters let tests prove a forward was replaced without probing
# a reaped PID (PID reuse on a busy host would make `kill -0` unreliable).
make_routing_sandbox() {
  local dir=$1
  mkdir -p "$dir"
  : > "$dir/kubectl.log"; : > "$dir/curl.log"
  : > "$dir/pf-started.log"; : > "$dir/pf-killed.log"; rm -f "$dir/pf-ready"
  local tool
  for tool in bash cat env grep mkdir rm sed sleep tr wc; do
    ln -sf "$(command -v "$tool")" "$dir/$tool"
  done
  cat > "$dir/kubectl" << EOF
#!/usr/bin/env bash
printf 'kubectl %s\n' "\$*" >> "$dir/kubectl.log"
if [ "\$1" = "-n" ] && [ "\$3" = "get" ] && [ "\$4" = "service" ]; then
  if [ "\${FAKE_KUBECTL_SERVICE_FAIL:-0}" = "1" ]; then
    printf 'Unable to connect to the server: dial tcp 127.0.0.1:6443: connect: connection refused\n' >&2
    exit 1
  fi
  printf '%s' "\${FAKE_ENVOY_SERVICE_NAMES:-}"
  exit 0
fi
case "\$*" in
  *port-forward*)
    printf '%s\n' "\$\$" >> "$dir/pf-started.log"
    sleep 30 &
    s=\$!
    trap 'kill "\$s" 2>/dev/null; printf "%s\n" "\$\$" >> "$dir/pf-killed.log"; rm -f "$dir/pf-ready"; exit 143' TERM
    printf 'ready\n' > "$dir/pf-ready"
    wait "\$s"
    ;;
esac
exit 0
EOF
  cat > "$dir/curl" << EOF
#!/usr/bin/env bash
printf 'curl %s\n' "\$*" >> "$dir/curl.log"
if [ -n "\${FAKE_CURL_EXIT:-}" ]; then exit "\$FAKE_CURL_EXIT"; fi
if [ -s "$dir/pf-ready" ] || [ "\${FAKE_CURL_IGNORE_READY:-0}" = "1" ]; then
  case "\$*" in
    *redirect_url*) printf '%s' "\${FAKE_CURL_REDIRECT:-301 https://echo.example.test/}" ;;
    *) printf '%s' "\${FAKE_CURL_BODY:-}" ;;
  esac
  exit 0
fi
exit 7
EOF
  chmod +x "$dir/kubectl" "$dir/curl"
}

envoy_service_single_match_ok() {
  local dir="$TEST_TMP/routing-svc-single" out
  make_routing_sandbox "$dir"
  out=$(
    export PATH="$dir"
    export FAKE_ENVOY_SERVICE_NAMES="envoy-drycc-gateway-abc"
    envoy_service 2> /dev/null
  )
  [ "$out" = "envoy-drycc-gateway-abc" ]
}

envoy_service_no_match_fails() {
  local dir="$TEST_TMP/routing-svc-none" out status
  make_routing_sandbox "$dir"
  out=$(
    export PATH="$dir"
    export FAKE_ENVOY_SERVICE_NAMES=""
    CLUSTER=drycc-gateway-e2e-test
    envoy_service 2>&1
  )
  status=$?
  [ "$status" -ne 0 ] || return 1
  printf '%s' "$out" | grep -q 'no Envoy data-plane Service'
}

envoy_service_multiple_matches_fail_with_names() {
  local dir="$TEST_TMP/routing-svc-multi" out status
  make_routing_sandbox "$dir"
  out=$(
    export PATH="$dir"
    export FAKE_ENVOY_SERVICE_NAMES=$'svc-a\nsvc-b'
    CLUSTER=drycc-gateway-e2e-test
    envoy_service 2>&1
  )
  status=$?
  [ "$status" -ne 0 ] || return 1
  printf '%s' "$out" | grep -q 'multiple' || return 1
  printf '%s' "$out" | grep -q 'svc-a' || return 1
  printf '%s' "$out" | grep -q 'svc-b'
}

# A real kubectl failure (non-zero exit) must fail with the captured stderr,
# never collapse into the "no Service matches" message.
envoy_service_kubectl_failure_fails_with_stderr() {
  local dir="$TEST_TMP/routing-svc-kubectl-fail" out status
  make_routing_sandbox "$dir"
  out=$(
    export PATH="$dir"
    export FAKE_KUBECTL_SERVICE_FAIL=1
    CLUSTER=drycc-gateway-e2e-test
    KUBECONFIG="$dir/no-such-kubeconfig"
    envoy_service 2>&1
  )
  status=$?
  [ "$status" -ne 0 ] || return 1
  printf '%s' "$out" | grep -q 'kubectl get service failed' || return 1
  printf '%s' "$out" | grep -q 'connection refused' || return 1
  ! printf '%s' "$out" | grep -q 'no Envoy data-plane Service'
}

port_forward_envoy_starts_background_and_waits() {
  local dir="$TEST_TMP/routing-pf-start"
  make_routing_sandbox "$dir"
  (
    export PATH="$dir"
    export FAKE_ENVOY_SERVICE_NAMES="envoy-drycc-gateway-abc"
    CLUSTER=drycc-gateway-e2e-test
    port_forward_envoy || exit 1
    [ -n "${PORT_FORWARD_PID:-}" ] || exit 1
    kill -0 "$PORT_FORWARD_PID" 2> /dev/null || exit 1
    kill "$PORT_FORWARD_PID" 2> /dev/null
    wait "$PORT_FORWARD_PID" 2> /dev/null
    exit 0
  ) > /dev/null 2>&1 || return 1
  grep -q 'port-forward service/envoy-drycc-gateway-abc 18080:80' "$dir/kubectl.log" || return 1
  # It waited for / to respond through the forward before returning.
  grep -q '^curl ' "$dir/curl.log"
}

restart_port_forward_replaces_dead_forward() {
  local dir="$TEST_TMP/routing-pf-restart"
  make_routing_sandbox "$dir"
  (
    export PATH="$dir"
    export FAKE_ENVOY_SERVICE_NAMES="envoy-drycc-gateway-abc"
    CLUSTER=drycc-gateway-e2e-test
    port_forward_envoy || exit 1
    restart_port_forward || exit 1
    # Right after the restart (before this test kills the replacement), the
    # original forward must already have been terminated.
    wc -l < "$dir/pf-killed.log" > "$dir/killed-after-restart"
    # The replacement forward is alive.
    kill -0 "$PORT_FORWARD_PID" 2> /dev/null || exit 1
    kill "$PORT_FORWARD_PID" 2> /dev/null
    wait "$PORT_FORWARD_PID" 2> /dev/null
    exit 0
  ) > /dev/null 2>&1 || return 1
  # Two forwards started, and the restart terminated the first. Counters are
  # used instead of `kill -0 "$old"`: a reaped PID can be reused by another
  # process on a busy host, which would flake a liveness probe.
  [ "$(wc -l < "$dir/pf-started.log")" -eq 2 ] || return 1
  [ "$(cat "$dir/killed-after-restart")" -ge 1 ]
}

envoy_http_responding_true_on_any_response() {
  local dir="$TEST_TMP/routing-respond-true"
  make_routing_sandbox "$dir"
  (
    export PATH="$dir"
    export FAKE_CURL_EXIT=0
    envoy_http_responding
  )
}

envoy_http_responding_false_on_connection_failure() {
  local dir="$TEST_TMP/routing-respond-false"
  make_routing_sandbox "$dir"
  (
    export PATH="$dir"
    export FAKE_CURL_EXIT=7
    ! envoy_http_responding
  )
}

echo_expected_text_reads_dash_text_from_yaml() {
  local dir="$TEST_TMP/routing-echo-text"
  mkdir -p "$dir/_tests"
  cat > "$dir/_tests/echo.yaml" << 'YAML'
        args:
        - -text=hello-e2e-body
        - -listen=:8080
YAML
  (
    REPO_ROOT="$dir"
    [ "$(echo_expected_text)" = "hello-e2e-body" ]
  )
}

check "envoy_service returns the single owning-gateway Service name" \
  envoy_service_single_match_ok
check "envoy_service fails loudly when no Service matches" \
  envoy_service_no_match_fails
check "envoy_service fails naming every Service when multiple match" \
  envoy_service_multiple_matches_fail_with_names
check "envoy_service fails with kubectl stderr, not the zero-match message" \
  envoy_service_kubectl_failure_fails_with_stderr
check "port_forward_envoy forwards 18080:80 in background and waits for /" \
  port_forward_envoy_starts_background_and_waits
check "restart_port_forward kills the old forward and starts a new one" \
  restart_port_forward_replaces_dead_forward
check "envoy_http_responding is true when the forward answers" \
  envoy_http_responding_true_on_any_response
check "envoy_http_responding is false on a connection failure" \
  envoy_http_responding_false_on_connection_failure
check "echo_expected_text reads the -text body from _tests/echo.yaml" \
  echo_expected_text_reads_dash_text_from_yaml

# ---------------------------------------------------------------- tls helpers

# install_cert_manager preloads the controller/webhook/cainjector images plus
# the startupapicheck Job image, then installs the chart with Gateway API
# support and CRDs enabled.
install_cert_manager_preloads_and_installs() {
  local dir="$TEST_TMP/install-cm"
  make_install_sandbox "$dir"
  (
    export PATH="$dir"
    CLUSTER=drycc-gateway-e2e-test
    install_cert_manager
  ) > /dev/null 2>&1 || return 1
  grep -q '^helm upgrade --install cert-manager oci://quay.io/jetstack/charts/cert-manager --version v1.21.3 -n cert-manager --create-namespace --set crds.enabled=true --set config.gatewayAPI.enabled=true --wait --timeout 300s$' "$dir/helm.log" || return 1
  local img
  for img in cert-manager-controller cert-manager-webhook cert-manager-cainjector cert-manager-startupapicheck; do
    grep -q "^kind load image-archive $E2E_TMP/quay.io_jetstack_${img}_v1.21.3.tar --name drycc-gateway-e2e-test$" "$dir/kind.log" || return 1
  done
}

install_cert_manager_honors_cm_charts_url() {
  local dir="$TEST_TMP/install-cm-mirror"
  make_install_sandbox "$dir"
  (
    export PATH="$dir"
    export CM_CHARTS_URL=oci://registry.example.test/charts
    CLUSTER=drycc-gateway-e2e-test
    install_cert_manager
  ) > /dev/null 2>&1 || return 1
  grep -q '^helm upgrade --install cert-manager oci://registry.example.test/charts/cert-manager ' "$dir/helm.log"
}

install_chart_tls_installs_tls_values() {
  local dir="$TEST_TMP/install-chart-tls"
  make_install_sandbox "$dir"
  (
    export PATH="$dir"
    CLUSTER=drycc-gateway-e2e-test
    REPO_ROOT="$TEST_TMP/fake-repo"
    install_chart_tls
  ) > /dev/null 2>&1 || return 1
  grep -q "^helm upgrade --install gateway $TEST_TMP/fake-repo/charts/gateway -n drycc-gateway --create-namespace -f $TEST_TMP/fake-repo/_tests/values-tls.yaml$" "$dir/helm.log" || return 1
  grep -q "^kind load image-archive $E2E_TMP/docker.io_envoyproxy_envoy_distroless-v1.40.2.tar --name drycc-gateway-e2e-test$" "$dir/kind.log"
}

# use_test_issuer deletes the chart's ACME Issuer (and any ACME
# CertificateRequest/Order it started) and recreates a selfSigned Issuer under
# the same name. It must never leave an acme: block behind.
use_test_issuer_replaces_acme_with_selfsigned() {
  local dir="$TEST_TMP/use-test-issuer"
  make_install_sandbox "$dir"
  (
    export PATH="$dir"
    CLUSTER=drycc-gateway-e2e-test
    use_test_issuer
  ) > /dev/null 2>&1 || return 1
  grep -q '^kubectl -n drycc-gateway delete issuer drycc-issuer --ignore-not-found$' "$dir/kubectl.log" || return 1
  grep -q '^kubectl -n drycc-gateway delete certificaterequest,order -l cert-manager.io/certificate-name=drycc-tls --ignore-not-found$' "$dir/kubectl.log" || return 1
  grep -q '^kubectl apply -f -$' "$dir/kubectl.log" || return 1
  grep -q 'selfSigned: {}' "$dir/apply-stdin.yaml" || return 1
  grep -q 'name: drycc-issuer' "$dir/apply-stdin.yaml" || return 1
  grep -q 'namespace: drycc-gateway' "$dir/apply-stdin.yaml" || return 1
  grep -q 'kind: Issuer' "$dir/apply-stdin.yaml" || return 1
  ! grep -q 'acme:' "$dir/apply-stdin.yaml"
}

# make_tls_status_sandbox <dir>: a fake kubectl that answers the TLS status
# check steps from FAKE_* variables, plus python3 for the jsonpath-over-json
# helpers. No cluster is contacted.
make_tls_status_sandbox() {
  local dir=$1
  mkdir -p "$dir"
  : > "$dir/kubectl.log"
  local tool
  for tool in bash cat env grep mkdir python3 rm sleep; do
    ln -sf "$(command -v "$tool")" "$dir/$tool"
  done
  cat > "$dir/kubectl" << EOF
#!/usr/bin/env bash
printf 'kubectl %s\n' "\$*" >> "$dir/kubectl.log"
if [ "\$1" = "-n" ] && [ "\$3" = "get" ]; then
  case "\$4" in
    gateway) printf '%s' "\${FAKE_GATEWAY_JSON:-}" ;;
    certificate) printf '%s' "\${FAKE_CERT_READY:-True}" ;;
    secret)
      case "\$7" in
        *crt*) printf '%s' "\${FAKE_TLS_CRT-Y3J0}" ;;
        *key*) printf '%s' "\${FAKE_TLS_KEY-a2V5}" ;;
      esac
      ;;
    listenerset) printf '%s' "\${FAKE_LISTENERSET_JSON:-}" ;;
    httproute) printf '%s' "\${FAKE_HTTPROUTE_JSON:-}" ;;
  esac
fi
exit 0
EOF
  chmod +x "$dir/kubectl"
}

certificate_ready_true_and_false() {
  local dir="$TEST_TMP/tls-cert-ready"
  make_tls_status_sandbox "$dir"
  (
    export PATH="$dir"
    export FAKE_CERT_READY=True
    certificate_ready || exit 1
    export FAKE_CERT_READY=False
    ! certificate_ready
  )
}

tls_secret_present_requires_crt_and_key() {
  local dir="$TEST_TMP/tls-secret"
  make_tls_status_sandbox "$dir"
  (
    export PATH="$dir"
    export FAKE_TLS_CRT=Y3J0 FAKE_TLS_KEY=a2V5
    tls_secret_present || exit 1
    export FAKE_TLS_CRT=""
    ! tls_secret_present || exit 1
    export FAKE_TLS_CRT=Y3J0 FAKE_TLS_KEY=""
    ! tls_secret_present
  )
}

# gateway_https_listener_programmed locks the chart fix: the Gateway-level
# https-443 listener must be Programmed=True (and Accepted=True when that
# condition is present). Programmed=False is the Invalid-listener regression.
gateway_https_listener_programmed_true_and_false() {
  local dir="$TEST_TMP/tls-gw-https-programmed"
  make_tls_status_sandbox "$dir"
  (
    export PATH="$dir"
    export FAKE_GATEWAY_JSON='{"status":{"listeners":[{"name":"http-80","conditions":[{"type":"Programmed","status":"True"}]},{"name":"https-443","conditions":[{"type":"Accepted","status":"True"},{"type":"Programmed","status":"True"}]}]}}'
    gateway_https_listener_programmed || exit 1
    # Programmed=False: the per-listener Invalid regression.
    export FAKE_GATEWAY_JSON='{"status":{"listeners":[{"name":"https-443","conditions":[{"type":"Accepted","status":"True"},{"type":"Programmed","status":"False"}]}]}}'
    ! gateway_https_listener_programmed || exit 1
    # Accepted=False present alongside Programmed=True.
    export FAKE_GATEWAY_JSON='{"status":{"listeners":[{"name":"https-443","conditions":[{"type":"Accepted","status":"False"},{"type":"Programmed","status":"True"}]}]}}'
    ! gateway_https_listener_programmed || exit 1
    # Accepted condition absent: Programmed=True alone suffices.
    export FAKE_GATEWAY_JSON='{"status":{"listeners":[{"name":"https-443","conditions":[{"type":"Programmed","status":"True"}]}]}}'
    gateway_https_listener_programmed || exit 1
    # No https-443 listener in the Gateway status at all.
    export FAKE_GATEWAY_JSON='{"status":{"listeners":[{"name":"http-80","conditions":[{"type":"Programmed","status":"True"}]}]}}'
    ! gateway_https_listener_programmed
  ) || return 1
  grep -q 'get gateway drycc-gateway -o json' "$dir/kubectl.log"
}

listenerset_https_listener_programmed_true_and_false() {
  local dir="$TEST_TMP/tls-ls-programmed"
  make_tls_status_sandbox "$dir"
  (
    export PATH="$dir"
    export FAKE_LISTENERSET_JSON='{"status":{"conditions":[{"type":"Accepted","status":"True"}],"listeners":[{"name":"https-443-e2e-echo","attachedRoutes":1,"conditions":[{"type":"Programmed","status":"True"}]}]}}'
    listenerset_https_listener_programmed || exit 1
    # Not programmed.
    export FAKE_LISTENERSET_JSON='{"status":{"conditions":[{"type":"Accepted","status":"True"}],"listeners":[{"name":"https-443-e2e-echo","attachedRoutes":1,"conditions":[{"type":"Programmed","status":"False"}]}]}}'
    ! listenerset_https_listener_programmed || exit 1
    # No attached route.
    export FAKE_LISTENERSET_JSON='{"status":{"conditions":[{"type":"Accepted","status":"True"}],"listeners":[{"name":"https-443-e2e-echo","attachedRoutes":0,"conditions":[{"type":"Programmed","status":"True"}]}]}}'
    ! listenerset_https_listener_programmed || exit 1
    # ListenerSet not Accepted.
    export FAKE_LISTENERSET_JSON='{"status":{"conditions":[{"type":"Accepted","status":"False"}],"listeners":[{"name":"https-443-e2e-echo","attachedRoutes":1,"conditions":[{"type":"Programmed","status":"True"}]}]}}'
    ! listenerset_https_listener_programmed
  )
}

httproute_https_parent_ready_true_and_false() {
  local dir="$TEST_TMP/tls-route-parent"
  make_tls_status_sandbox "$dir"
  (
    export PATH="$dir"
    export FAKE_HTTPROUTE_JSON='{"status":{"parents":[{"parentRef":{"sectionName":"https-443-e2e-echo"},"conditions":[{"type":"Accepted","status":"True"},{"type":"ResolvedRefs","status":"True"}]}]}}'
    httproute_https_parent_ready || exit 1
    # Only the http parent is present.
    export FAKE_HTTPROUTE_JSON='{"status":{"parents":[{"parentRef":{"sectionName":"http-80-e2e-echo"},"conditions":[{"type":"Accepted","status":"True"},{"type":"ResolvedRefs","status":"True"}]}]}}'
    ! httproute_https_parent_ready || exit 1
    # https parent not Accepted.
    export FAKE_HTTPROUTE_JSON='{"status":{"parents":[{"parentRef":{"sectionName":"https-443-e2e-echo"},"conditions":[{"type":"Accepted","status":"False"},{"type":"ResolvedRefs","status":"True"}]}]}}'
    ! httproute_https_parent_ready
  )
}

# httproute_redirect_parent_ready locks the redirect route: named
# <app>-https-redirect, attached to the http-80-<app> listener with both
# Accepted and ResolvedRefs.
httproute_redirect_parent_ready_true_and_false() {
  local dir="$TEST_TMP/tls-route-redirect-parent"
  make_tls_status_sandbox "$dir"
  (
    export PATH="$dir"
    export FAKE_HTTPROUTE_JSON='{"status":{"parents":[{"parentRef":{"sectionName":"http-80-e2e-echo"},"conditions":[{"type":"Accepted","status":"True"},{"type":"ResolvedRefs","status":"True"}]}]}}'
    httproute_redirect_parent_ready || exit 1
    # The service route's https parent is not the redirect route's parent.
    export FAKE_HTTPROUTE_JSON='{"status":{"parents":[{"parentRef":{"sectionName":"https-443-e2e-echo"},"conditions":[{"type":"Accepted","status":"True"},{"type":"ResolvedRefs","status":"True"}]}]}}'
    ! httproute_redirect_parent_ready || exit 1
    # http parent not Accepted.
    export FAKE_HTTPROUTE_JSON='{"status":{"parents":[{"parentRef":{"sectionName":"http-80-e2e-echo"},"conditions":[{"type":"Accepted","status":"False"},{"type":"ResolvedRefs","status":"True"}]}]}}'
    ! httproute_redirect_parent_ready
  ) || return 1
  grep -q 'get httproute e2e-echo-https-redirect -o json' "$dir/kubectl.log"
}

assert_http_redirects_to_https_ok() {
  local dir="$TEST_TMP/routing-redirect-ok"
  make_routing_sandbox "$dir"
  (
    export PATH="$dir"
    export FAKE_ENVOY_SERVICE_NAMES="envoy-drycc-gateway-abc"
    CLUSTER=drycc-gateway-e2e-test
    port_forward_envoy || exit 1
    export FAKE_CURL_REDIRECT="301 https://echo.example.test/"
    assert_http_redirects_to_https echo.example.test "unit" || exit 1
    kill "$PORT_FORWARD_PID" 2> /dev/null
    wait "$PORT_FORWARD_PID" 2> /dev/null
    exit 0
  ) > /dev/null 2>&1 || return 1
  grep -q 'redirect_url' "$dir/curl.log"
}

assert_http_redirects_to_https_wrong_code_fails() {
  local dir="$TEST_TMP/routing-redirect-code"
  make_routing_sandbox "$dir"
  (
    export PATH="$dir"
    export FAKE_ENVOY_SERVICE_NAMES="envoy-drycc-gateway-abc"
    CLUSTER=drycc-gateway-e2e-test
    port_forward_envoy || exit 1
    export FAKE_CURL_REDIRECT="200 "
    if ( assert_http_redirects_to_https echo.example.test "unit" ) > /dev/null 2>&1; then
      exit 1
    fi
    exit 0
  ) > /dev/null 2>&1
}

assert_http_redirects_to_https_wrong_target_fails() {
  local dir="$TEST_TMP/routing-redirect-target"
  make_routing_sandbox "$dir"
  (
    export PATH="$dir"
    export FAKE_ENVOY_SERVICE_NAMES="envoy-drycc-gateway-abc"
    CLUSTER=drycc-gateway-e2e-test
    port_forward_envoy || exit 1
    export FAKE_CURL_REDIRECT="301 https://wrong.example.test/"
    if ( assert_http_redirects_to_https echo.example.test "unit" ) > /dev/null 2>&1; then
      exit 1
    fi
    exit 0
  ) > /dev/null 2>&1
}

assert_https_body_ok() {
  local dir="$TEST_TMP/routing-https-body"
  make_routing_sandbox "$dir"
  (
    export PATH="$dir"
    export FAKE_ENVOY_SERVICE_NAMES="envoy-drycc-gateway-abc"
    CLUSTER=drycc-gateway-e2e-test
    port_forward_envoy_tls || exit 1
    export FAKE_CURL_BODY="hello-e2e-body"
    assert_https_body echo.example.test hello-e2e-body "unit" || exit 1
    kill "$PORT_FORWARD_PID" 2> /dev/null
    wait "$PORT_FORWARD_PID" 2> /dev/null
    exit 0
  ) > /dev/null 2>&1
}

assert_https_body_mismatch_fails() {
  local dir="$TEST_TMP/routing-https-body-bad"
  make_routing_sandbox "$dir"
  (
    export PATH="$dir"
    export FAKE_ENVOY_SERVICE_NAMES="envoy-drycc-gateway-abc"
    CLUSTER=drycc-gateway-e2e-test
    port_forward_envoy_tls || exit 1
    export FAKE_CURL_BODY="wrong"
    if ( assert_https_body echo.example.test hello-e2e-body "unit" ) > /dev/null 2>&1; then
      exit 1
    fi
    exit 0
  ) > /dev/null 2>&1
}

port_forward_envoy_tls_starts_background_and_waits() {
  local dir="$TEST_TMP/routing-pf-tls"
  make_routing_sandbox "$dir"
  (
    export PATH="$dir"
    export FAKE_ENVOY_SERVICE_NAMES="envoy-drycc-gateway-abc"
    CLUSTER=drycc-gateway-e2e-test
    port_forward_envoy_tls || exit 1
    [ -n "${PORT_FORWARD_PID:-}" ] || exit 1
    kill -0 "$PORT_FORWARD_PID" 2> /dev/null || exit 1
    kill "$PORT_FORWARD_PID" 2> /dev/null
    wait "$PORT_FORWARD_PID" 2> /dev/null
    exit 0
  ) > /dev/null 2>&1 || return 1
  grep -q 'port-forward service/envoy-drycc-gateway-abc 18443:443' "$dir/kubectl.log" || return 1
  grep -q '^curl ' "$dir/curl.log"
}

port_forward_envoy_tls_replaces_http_forward() {
  local dir="$TEST_TMP/routing-pf-tls-replace"
  make_routing_sandbox "$dir"
  (
    export PATH="$dir"
    export FAKE_ENVOY_SERVICE_NAMES="envoy-drycc-gateway-abc"
    CLUSTER=drycc-gateway-e2e-test
    port_forward_envoy || exit 1
    port_forward_envoy_tls || exit 1
    wc -l < "$dir/pf-killed.log" > "$dir/killed-after-tls"
    kill -0 "$PORT_FORWARD_PID" 2> /dev/null || exit 1
    kill "$PORT_FORWARD_PID" 2> /dev/null
    wait "$PORT_FORWARD_PID" 2> /dev/null
    exit 0
  ) > /dev/null 2>&1 || return 1
  [ "$(wc -l < "$dir/pf-started.log")" -eq 2 ] || return 1
  [ "$(cat "$dir/killed-after-tls")" -ge 1 ]
}

install_chart_external_installs_external_values() {
  local dir="$TEST_TMP/install-chart-external"
  make_install_sandbox "$dir"
  (
    export PATH="$dir"
    CLUSTER=drycc-gateway-e2e-test
    REPO_ROOT="$TEST_TMP/fake-repo"
    install_chart_external
  ) > /dev/null 2>&1 || return 1
  grep -q "^helm upgrade --install gateway $TEST_TMP/fake-repo/charts/gateway -n drycc-gateway --create-namespace -f $TEST_TMP/fake-repo/_tests/values-external.yaml$" "$dir/helm.log"
}

check "install_chart_external installs the chart with values-external.yaml" \
  install_chart_external_installs_external_values
check "install_cert_manager preloads its images and installs with Gateway API support" \
  install_cert_manager_preloads_and_installs
check "install_cert_manager honors CM_CHARTS_URL" \
  install_cert_manager_honors_cm_charts_url
check "install_chart_tls installs the chart with values-tls.yaml" \
  install_chart_tls_installs_tls_values
check "use_test_issuer replaces the ACME Issuer with a selfSigned one" \
  use_test_issuer_replaces_acme_with_selfsigned
check "certificate_ready reflects the Ready condition" \
  certificate_ready_true_and_false
check "tls_secret_present requires both tls.crt and tls.key" \
  tls_secret_present_requires_crt_and_key
check "gateway_https_listener_programmed requires the Gateway https-443 listener Programmed" \
  gateway_https_listener_programmed_true_and_false
check "listenerset_https_listener_programmed requires Programmed and attached routes" \
  listenerset_https_listener_programmed_true_and_false
check "httproute_https_parent_ready requires the https parent Accepted/ResolvedRefs" \
  httproute_https_parent_ready_true_and_false
check "httproute_redirect_parent_ready requires the http-80 redirect parent Accepted" \
  httproute_redirect_parent_ready_true_and_false
check "assert_http_redirects_to_https accepts a 301 to the same https host" \
  assert_http_redirects_to_https_ok
check "assert_http_redirects_to_https rejects a non-301 response" \
  assert_http_redirects_to_https_wrong_code_fails
check "assert_http_redirects_to_https rejects a foreign redirect target" \
  assert_http_redirects_to_https_wrong_target_fails
check "assert_https_body returns the exact backend body over TLS" \
  assert_https_body_ok
check "assert_https_body fails on a body mismatch" \
  assert_https_body_mismatch_fails
check "port_forward_envoy_tls forwards 18443:443 in background and waits" \
  port_forward_envoy_tls_starts_background_and_waits
check "port_forward_envoy_tls replaces an earlier HTTP forward" \
  port_forward_envoy_tls_replaces_http_forward

# The TLS readiness probe must send SNI echo.example.test: Envoy's HTTPS
# filter chain is hostname-specific, so a bare https://127.0.0.1/ probe (no
# SNI) matches no filter chain and never answers. Lock the --resolve/SNI in.
envoy_https_responding_sends_sni() {
  local dir="$TEST_TMP/routing-https-sni"
  make_routing_sandbox "$dir"
  (
    export PATH="$dir"
    export FAKE_CURL_EXIT=0
    PORT_FORWARD_TLS_LOCAL_PORT=18443
    envoy_https_responding
  ) || return 1
  grep -q -- '--resolve echo.example.test:18443:127.0.0.1' "$dir/curl.log" || return 1
  grep -q 'https://echo.example.test:18443/' "$dir/curl.log"
}

check "envoy_https_responding probes with SNI echo.example.test (--resolve)" \
  envoy_https_responding_sends_sni

# ---------------------------------------------------------- upgrade helpers

# upgrade_chart helm-upgrades the chart with the given values file and waits
# for convergence (--wait --timeout 10m), into the gateway namespace.
upgrade_chart_uses_values_and_waits() {
  local dir="$TEST_TMP/upgrade-chart"
  make_install_sandbox "$dir"
  (
    export PATH="$dir"
    CLUSTER=drycc-gateway-e2e-test
    REPO_ROOT="$TEST_TMP/fake-repo"
    upgrade_chart "$TEST_TMP/fake-repo/_tests/values-upgrade.yaml"
  ) > /dev/null 2>&1 || return 1
  grep -q "^helm upgrade --install gateway $TEST_TMP/fake-repo/charts/gateway -n drycc-gateway --create-namespace -f $TEST_TMP/fake-repo/_tests/values-upgrade.yaml --wait --timeout 10m$" "$dir/helm.log"
}

# install_echo_backend_2 preloads the pinned echo image, applies echo-2.yaml,
# and waits for the e2e-echo-2 rollout.
install_echo_backend_2_preloads_applies_waits() {
  local dir="$TEST_TMP/install-echo2"
  make_install_sandbox "$dir"
  (
    export PATH="$dir"
    CLUSTER=drycc-gateway-e2e-test
    REPO_ROOT="$TEST_TMP/fake-repo"
    install_echo_backend_2
  ) > /dev/null 2>&1 || return 1
  grep -q "^kind load image-archive $E2E_TMP/docker.io_hashicorp_http-echo_0.2.3.tar --name drycc-gateway-e2e-test$" "$dir/kind.log" || return 1
  grep -q "^kubectl apply -f $TEST_TMP/fake-repo/_tests/echo-2.yaml$" "$dir/kubectl.log" || return 1
  grep -q '^kubectl -n drycc-gateway rollout status deployment/e2e-echo-2 --timeout=300s$' "$dir/kubectl.log"
}

# echo_expected_text reads the -text body from a named manifest, so the second
# backend's assertion can never drift from what it was started with.
echo_expected_text_reads_second_manifest() {
  local dir="$TEST_TMP/routing-echo2-text"
  mkdir -p "$dir/_tests"
  cat > "$dir/_tests/echo-2.yaml" << 'YAML'
        args:
        - -text=e2e-echo-2
        - -listen=:8080
YAML
  (
    REPO_ROOT="$dir"
    [ "$(echo_expected_text echo-2.yaml)" = "e2e-echo-2" ]
  )
}

# make_upgrade_status_sandbox <dir>: a fake kubectl answering the gateway,
# httproute, and listenerset queries the upgrade status steps use. No cluster
# is contacted. FAKE_HTTPROUTE_EXISTS=1 present, 0 NotFound, anything else a
# non-NotFound error (so httproute_absent must keep waiting, not claim gone).
make_upgrade_status_sandbox() {
  local dir=$1
  mkdir -p "$dir"
  : > "$dir/kubectl.log"
  local tool
  for tool in bash cat env grep mkdir python3 rm sleep; do
    ln -sf "$(command -v "$tool")" "$dir/$tool"
  done
  cat > "$dir/kubectl" << EOF
#!/usr/bin/env bash
printf 'kubectl %s\n' "\$*" >> "$dir/kubectl.log"
if [ "\$1" = "-n" ] && [ "\$3" = "get" ]; then
  case "\$4" in
    gateway)
      case "\$*" in
        *Accepted*) printf '%s' "\${FAKE_GW_ACCEPTED:-True}" ;;
        *Programmed*) printf '%s' "\${FAKE_GW_PROGRAMMED:-True}" ;;
      esac
      ;;
    httproute)
      case "\$*" in
        *'labels.release'*) printf '%s' "\${FAKE_RELEASE_LABEL:-gateway}" ;;
        *'-o json') printf '%s' "\${FAKE_HTTPROUTE_JSON:-}" ;;
        *)
          case "\${FAKE_HTTPROUTE_EXISTS:-1}" in
            1) printf 'NAME\n'; exit 0 ;;
            0) printf 'Error from server (NotFound): httproutes.gateway.networking.k8s.io "%s" not found\n' "\$5" >&2; exit 1 ;;
            *) printf 'Unable to connect to the server: connection refused\n' >&2; exit 1 ;;
          esac
          ;;
      esac
      ;;
    listenerset) printf '%s' "\${FAKE_LISTENERSET_JSON:-}" ;;
  esac
fi
exit 0
EOF
  chmod +x "$dir/kubectl"
}

# httproute_parents_ready is parameterized by route name (default e2e-echo);
# the upgrade scenario asserts the added e2e-echo-2 route's parents.
httproute_parents_ready_parameterized() {
  local dir="$TEST_TMP/upgrade-route-parents"
  make_upgrade_status_sandbox "$dir"
  (
    export PATH="$dir"
    export FAKE_HTTPROUTE_JSON='{"status":{"parents":[{"parentRef":{"sectionName":"http-80-e2e-echo-2"},"conditions":[{"type":"Accepted","status":"True"},{"type":"ResolvedRefs","status":"True"}]}]}}'
    httproute_parents_ready e2e-echo-2 || exit 1
    export FAKE_HTTPROUTE_JSON='{"status":{"parents":[{"parentRef":{"sectionName":"http-80-e2e-echo-2"},"conditions":[{"type":"Accepted","status":"False"},{"type":"ResolvedRefs","status":"True"}]}]}}'
    ! httproute_parents_ready e2e-echo-2 || exit 1
    export FAKE_HTTPROUTE_JSON='{"status":{"parents":[]}}'
    ! httproute_parents_ready e2e-echo-2
  ) || return 1
  grep -q 'get httproute e2e-echo-2 -o json' "$dir/kubectl.log"
}

# httproute_absent is true only on NotFound: a present route or a non-NotFound
# API error must keep the bounded wait polling, never falsely claim deletion.
httproute_absent_notfound_vs_present_vs_error() {
  local dir="$TEST_TMP/upgrade-route-absent"
  make_upgrade_status_sandbox "$dir"
  (
    export PATH="$dir"
    export FAKE_HTTPROUTE_EXISTS=0
    httproute_absent e2e-echo-2 || exit 1
    export FAKE_HTTPROUTE_EXISTS=1
    ! httproute_absent e2e-echo-2 || exit 1
    export FAKE_HTTPROUTE_EXISTS=error
    ! httproute_absent e2e-echo-2
  )
}

# httproute_owned_by_release proves the surviving route still carries the
# chart's release label (Helm ownership), not another actor's.
httproute_owned_by_release_checks_label() {
  local dir="$TEST_TMP/upgrade-route-owned"
  make_upgrade_status_sandbox "$dir"
  (
    export PATH="$dir"
    export FAKE_RELEASE_LABEL=gateway
    httproute_owned_by_release e2e-echo || exit 1
    export FAKE_RELEASE_LABEL=other
    ! httproute_owned_by_release e2e-echo
  )
}

gateway_accepted_programmed_true_and_false() {
  local dir="$TEST_TMP/upgrade-gw-cond"
  make_upgrade_status_sandbox "$dir"
  (
    export PATH="$dir"
    export FAKE_GW_ACCEPTED=True FAKE_GW_PROGRAMMED=True
    gateway_accepted_programmed || exit 1
    export FAKE_GW_PROGRAMMED=False
    ! gateway_accepted_programmed || exit 1
    export FAKE_GW_ACCEPTED=False FAKE_GW_PROGRAMMED=True
    ! gateway_accepted_programmed
  )
}

# wait_gateway_programmed succeeds immediately when programmed, and fails
# (naming the context) when not. The failure path uses timeout 0 so the unit
# test never blocks for the production 300s deadline.
wait_gateway_programmed_success_and_failure() {
  local dir="$TEST_TMP/upgrade-gw-wait" status
  make_upgrade_status_sandbox "$dir"
  (
    export PATH="$dir"
    export FAKE_GW_ACCEPTED=True FAKE_GW_PROGRAMMED=True
    wait_gateway_programmed "after add "
  ) > /dev/null 2>&1 || return 1
  (
    export PATH="$dir"
    CLUSTER=drycc-gateway-e2e-test
    KUBECONFIG="$dir/no-such-kubeconfig"
    export FAKE_GW_ACCEPTED=True FAKE_GW_PROGRAMMED=False
    wait_gateway_programmed "after remove " 0
  ) > /dev/null 2>&1
  status=$?
  [ "$status" -ne 0 ]
}

# make_assert_sandbox <dir>: a fake curl that prints FAKE_CURL_BODY for a body
# request and FAKE_CURL_CODE for a -w '%{http_code}' request, exiting
# FAKE_CURL_EXIT. restart_port_forward is stubbed by the caller when needed.
make_assert_sandbox() {
  local dir=$1
  mkdir -p "$dir"
  : > "$dir/curl.log"
  local tool
  for tool in bash cat env grep mkdir rm; do
    ln -sf "$(command -v "$tool")" "$dir/$tool"
  done
  cat > "$dir/curl" << EOF
#!/usr/bin/env bash
printf 'curl %s\n' "\$*" >> "$dir/curl.log"
case "\$*" in
  *'%{http_code}'*) printf '%s' "\${FAKE_CURL_CODE:-404}" ;;
  *) printf '%s' "\${FAKE_CURL_BODY:-}" ;;
esac
exit "\${FAKE_CURL_EXIT:-0}"
EOF
  chmod +x "$dir/curl"
}

assert_http_404_passes_and_fails() {
  local dir="$TEST_TMP/assert-404" status
  make_assert_sandbox "$dir"
  (
    export PATH="$dir"
    PORT_FORWARD_LOCAL_PORT=18080
    E2E_TMP="$dir"
    export FAKE_CURL_CODE=404 FAKE_CURL_EXIT=0
    assert_http_404 echo2.example.test "ctx"
  ) > /dev/null 2>&1 || return 1
  (
    export PATH="$dir"
    PORT_FORWARD_LOCAL_PORT=18080
    E2E_TMP="$dir"
    CLUSTER=drycc-gateway-e2e-test
    KUBECONFIG="$dir/no-such-kubeconfig"
    export FAKE_CURL_CODE=200 FAKE_CURL_EXIT=0
    assert_http_404 echo2.example.test "ctx"
  ) > /dev/null 2>&1
  status=$?
  [ "$status" -ne 0 ]
}

check "upgrade_chart helm-upgrades with the given values file (--wait --timeout 10m)" \
  upgrade_chart_uses_values_and_waits
check "install_echo_backend_2 preloads, applies echo-2.yaml, waits rollout" \
  install_echo_backend_2_preloads_applies_waits
check "echo_expected_text reads the -text body from a named manifest" \
  echo_expected_text_reads_second_manifest
check "httproute_parents_ready is parameterized by route name" \
  httproute_parents_ready_parameterized
check "httproute_absent is true only on NotFound, not present/other errors" \
  httproute_absent_notfound_vs_present_vs_error
check "httproute_owned_by_release checks the chart release label" \
  httproute_owned_by_release_checks_label
check "gateway_accepted_programmed reflects both conditions" \
  gateway_accepted_programmed_true_and_false
check "wait_gateway_programmed succeeds when programmed, fails naming context" \
  wait_gateway_programmed_success_and_failure
check "assert_http_404 passes on 404, fails on any other code" \
  assert_http_404_passes_and_fails

# ------------------------------------------------------------- orchestrator

# The orchestrator must list the registered core scenarios, and must
# reject unknown scenario names with a non-zero exit. E2E_KEEP=1 avoids any
# cluster/artifact deletion while the traps run.
orchestrator_list_ok() {
  local out status
  out=$(E2E_KEEP=1 bash "$SCRIPT_DIR/gateway-e2e.sh" --list 2> /dev/null)
  status=$?
  [ "$status" -eq 0 ] || return 1
  [ "$out" = $'install\nprogramming\nhttp-routing' ]
}

orchestrator_extended_list_ok() {
  local out status
  out=$(E2E_KEEP=1 PROFILE=extended bash "$SCRIPT_DIR/gateway-e2e.sh" --list \
    2> /dev/null)
  status=$?
  [ "$status" -eq 0 ] || return 1
  [ "$out" = $'install\nprogramming\nhttp-routing\nupgrade\ntls\nexternal' ]
}

orchestrator_unknown_scenario_fails() {
  local status
  E2E_KEEP=1 bash "$SCRIPT_DIR/gateway-e2e.sh" --only does-not-exist \
    > /dev/null 2>&1
  status=$?
  [ "$status" -ne 0 ]
}

check "gateway-e2e.sh --list exits 0 listing the core scenarios" \
  orchestrator_list_ok
check "gateway-e2e.sh --list with PROFILE=extended appends the extended scenarios" \
  orchestrator_extended_list_ok
check "gateway-e2e.sh fails for an unknown scenario" \
  orchestrator_unknown_scenario_fails

# ------------------------------------------------------------------- summary

printf '\n%d passed, %d failed\n' "$PASS" "$FAILED"
[ "$FAILED" -eq 0 ]
