#!/usr/bin/env bash
set -uo pipefail

TEST_DIR="$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd -P "${TEST_DIR}/../.." && pwd)"
SCRIPTS="${ROOT_DIR}/scripts"
unset SPARK_GEN_CONFIG_JSON SPARK_K8S_CONFIG SPARK_K8S_DEFER_KUBECONFIG SPARK_K8S_TARGET SPARK_K8S_ROUTING_V2_CHECKED \
  SPARK_K8S_AVAILABLE_TARGETS SPARK_K8S_ROUTING_ENV SPARK_K8S_KUBECONFIG_READY
WORK="$(mktemp -d)" || exit 1
export TMPDIR="${WORK}"
mkdir "${WORK}/shell-only" "${WORK}/no-parser" "${WORK}/with-parser" "${WORK}/broken-parser" "${WORK}/broken-text" "${WORK}/.kube" "${WORK}/kubeconfigs"
cleanup() {
  local dir
  for dir in "${WORK}/kubeconfigs/"*/; do
    if [ -d "${dir}" ]; then
      rm -f -- "${dir}/config"
      rmdir -- "${dir}"
    fi
  done
  for dir in "${WORK}/.kube" "${WORK}/kubeconfigs" "${WORK}/shell-only" "${WORK}/no-parser" "${WORK}/with-parser" "${WORK}/broken-parser" "${WORK}/broken-text" "${WORK}"; do
    rm -f -- "${dir:?}/"*
    rmdir -- "${dir}"
  done
}
trap cleanup EXIT

PASSED=0
FAILED=0

report() {
  local description="${1}"
  shift
  if [ "$#" -eq 0 ]; then
    PASSED=$((PASSED + 1))
    printf '  ok    %s\n' "${description}"
  else
    FAILED=$((FAILED + 1))
    printf '  FAIL  %s\n' "${description}"
    printf '        %s\n' "$@"
  fi
}

message_at_end() {
  [[ "${1}" == "${2}" || "${1}" == *$'\n'"${2}" ]]
}

MACHINE_TARGETS='example-west1, example-west2, example-west3'
TARGET_CHOICES='example-west1 (primary), example-west2, example-west3'
SETUP_MESSAGE="$(cat <<EOF
Environment 'prod' runs on 3 clusters: ${TARGET_CHOICES}.
This job selects none, so no cluster is configured. Build and test steps continue.
To deploy, set SPARK_K8S_TARGET to one of these clusters in the deploy job.
EOF
)"
MUTATION_MESSAGE="$(cat <<EOF
This job needs a cluster, but environment 'prod' runs on 3 clusters and none is selected.
Set SPARK_K8S_TARGET to one of: ${TARGET_CHOICES}.
See https://github.com/sparkfabrik/spark-k8s-deployer/blob/master/docs/multi-cluster.md
EOF
)"
FALLBACK_MESSAGE="$(cat <<'EOF'
This job needs a cluster, but none is selected.
Run shared cluster setup with a compatible deployer image and set SPARK_K8S_TARGET to the cluster name.
See https://github.com/sparkfabrik/spark-k8s-deployer/blob/master/docs/multi-cluster.md
EOF
)"

DIGEST="sha256:$(printf '%064d' 1)"
MARKER="${WORK}/marker"
BLOCK_SCALAR_CONFIG="${TEST_DIR}/fixtures/v1-block-scalar-ref.yaml"
printf 'version: 2\nsource: SPARK_GEN_CONFIG_JSON\ndigest: %s\n' "${DIGEST}" >"${MARKER}"
printf 'version:\n  2\nsource:\n  SPARK_GEN_CONFIG_JSON\ndigest:\n  %s\n' "${DIGEST}" >"${WORK}/multiline-marker"
sed 's/1$/2/' "${MARKER}" >"${WORK}/stale-marker"
printf '\n---\nclusters: []\n' >"${WORK}/trailing-document"
cat "${MARKER}" "${WORK}/trailing-document" >"${WORK}/marker-stream"
printf '"source": "SPARK_GEN_CONFIG_JSON" # published route\n"version": 2\n' >"${WORK}/quoted-marker"
echo "{digest: ${DIGEST}, version: 2, source: SPARK_GEN_CONFIG_JSON}" >"${WORK}/flow-marker"
printf '#!/bin/sh\nexit 1\n' >"${WORK}/broken-parser/yq4"
printf '#!/bin/sh\nexit 2\n' >"${WORK}/broken-text/awk"
chmod +x "${WORK}/broken-parser/yq4" "${WORK}/broken-text/awk"

CONFIG="${WORK}/config"
jq -n --arg digest "${DIGEST}" '
  def target($suffix; $primary):
    {name: "example-west\($suffix)", primary: $primary, ready: true,
     project_id: "example-project", location: "europe-west\($suffix)",
     namespace: "example-prod", dns_endpoint: "gke-example.europe-west\($suffix).gke.goog",
     use_dns_endpoint: true};
  {schema_version: 4, routing: {version: 2, digest: $digest, envs: [
    {env: "dev", refs: ["**", "refs/tags/dev-*"], targets: [target(1; true)]},
    {env: "prod", refs: ["main", "refs/tags/v*"], default: false,
     targets: [target(2; false), target(1; true), target(3; false)]},
    {env: "fallback", refs: [], default: true, targets: [target(1; true)]}
  ]}}' >"${CONFIG}"

SCHEMA_PATH="${PATH}"
for tool in bash yq4 dirname readlink mktemp rm rmdir grep awk cat; do
  ln -s "$(command -v "${tool}")" "${WORK}/shell-only/${tool}"
done
for tool in bash sh dirname readlink awk cat grep date mktemp chmod rm; do
  ln -s "$(command -v "${tool}")" "${WORK}/no-parser/${tool}"
done

# A matched environment with pending targets has a listing and an error status.
assert_resolution() {
  local description="${1}" expected="${2}" check="${3}"
  local output rc
  output="$(PATH="${RESOLVER_PATH}" SPARK_GEN_CONFIG_JSON="${4}" SPARK_K8S_CONFIG="${5}" \
    CI_COMMIT_BRANCH="${6}" CI_COMMIT_TAG="${7:-}" CI_COMMIT_REF_NAME=main CI_PIPELINE_SOURCE=merge_request_event \
    "${SCRIPTS}/list-targets" --json 2>"${WORK}/errors")"
  rc=$?

  if [ "${rc}" -ne "${expected}" ]; then
    report "${description}" "expected exit ${expected}, got ${rc}" "$(cat "${WORK}/errors")" "${output}"
  elif [ "${rc}" -eq 0 ] || [ -n "${8:-}" ]; then
    if jq -es "length == 1 and (.[0] | ${check})" <<<"${output}" >/dev/null &&
      { [ -z "${8:-}" ] || message_at_end "$(cat "${WORK}/errors")" "${8}"; }; then
      report "${description}"
    else
      report "${description}" "unexpected output" "${output}" "$(cat "${WORK}/errors")"
    fi
  elif [ -n "${output}" ] || ! grep -Eq -- "${check}" "${WORK}/errors"; then
    report "${description}" "expected no stdout and stderr matching ${check}" "$(cat "${WORK}/errors")" "${output}"
  else
    report "${description}"
  fi
}

run_resolver_cases() {
  local pending tie pending_message
  pending="$(jq -c '(.routing.envs[1].targets[] | select(.primary == false)) |=
    (.ready = false | .project_id = "" | .location = "" | .dns_endpoint = "")' "${CONFIG}")"
  assert_resolution "three targets, primary first and secondaries in declared order" 0 \
    '.env == "prod" and .multi and ([.targets[].name] == ["example-west1", "example-west2", "example-west3"])
      and .targets[0] == {name:"example-west1",primary:true,ready:true,namespace:"example-prod"}' \
    "${CONFIG}" "${MARKER}" main

  assert_resolution "two targets and a normalized tag" 0 \
    '.env == "prod" and .multi and ([.targets[].name] == ["example-west1", "example-west2"])' \
    "$(jq -c '.routing.envs[1].targets |= .[:2]' "${CONFIG}")" "$(cat "${MARKER}")" '' v2

  assert_resolution "one target in a multi-target project reports multi=false" 0 \
    '.env == "dev" and (.multi == false) and (.targets | length == 1)' \
    "${CONFIG}" "${MARKER}" feature/one

  assert_resolution "an all-single-target project can retain its v1 file" 0 \
    '.env == "dev" and (.multi == false) and (.targets | length == 1)' \
    "$(jq -c '.schema_version = 3 | del(.routing.envs[1])' "${CONFIG}")" "${ROOT_DIR}/test/cluster-resolver/fixtures/basic.yaml" feature/one

  assert_resolution "v2 with a matching marker can resolve a single-target publication snapshot" 0 \
    '.env == "dev" and (.multi == false)' \
    "$(jq -c 'del(.routing.envs[1])' "${CONFIG}")" "${WORK}/flow-marker" feature/one

  assert_resolution "a parsed multiline marker can resolve a matching v2 publication" 0 \
    '.env == "prod" and .multi' "${CONFIG}" "${WORK}/multiline-marker" main

  assert_resolution "an unclaimed tag uses the default without matching a same-named branch" 0 \
    '.env == "fallback" and (.multi == false)' "${CONFIG}" "${MARKER}" '' main

  assert_resolution "an unclaimed tag with no default skips" 3 'claimed by no environment' \
    "$(jq -c 'del(.routing.envs[2])' "${CONFIG}")" "${MARKER}" '' unexpected

  assert_resolution "a merge request without branch or tag does not use the default" 3 'no branch or tag' \
    "${CONFIG}" "${MARKER}" ''

  assert_resolution "a tie between explicit claims fails" 1 'equal rank' \
    "$(jq -c '.routing.envs[0].refs += ["main"]' "${CONFIG}")" "${MARKER}" main

  tie="$(jq -c '.routing.envs[0].env = "null" | .routing.envs[0].refs = ["main"]' "${CONFIG}")"
  assert_resolution "an env named null ties with prod when declared first" 1 \
    "environment 'null'.*environment 'prod'.*equal rank" "${tie}" "${MARKER}" main
  assert_resolution "an env named null ties with prod when declared last" 1 \
    "environment 'prod'.*environment 'null'.*equal rank" \
    "$(jq -c '.routing.envs |= reverse' <<<"${tie}")" "${MARKER}" main

  assert_resolution "duplicate environment names fail" 1 'duplicate environment names' \
    "$(jq -c '.routing.envs[0].env = "prod"' "${CONFIG}")" "${MARKER}" main

  assert_resolution "duplicate target names fail" 1 'unique names' \
    "$(jq -c '.routing.envs[1].targets[0].name = "example-west1"' "${CONFIG}")" "${MARKER}" main

  assert_resolution "zero targets fail" 1 'schema|one to three targets' \
    "$(jq -c '.routing.envs[1].targets = []' "${CONFIG}")" "${MARKER}" main

  assert_resolution "more than three targets fail" 1 'schema|one to three targets' \
    "$(jq -c '.routing.envs[1].targets += [.routing.envs[1].targets[2] | .name = "example-west4"]' "${CONFIG}")" "${MARKER}" main

  assert_resolution "no primary fails" 1 'schema|exactly one primary' \
    "$(jq -c '.routing.envs[1].targets[1].primary = false' "${CONFIG}")" "${MARKER}" main

  assert_resolution "a missing primary flag fails" 1 'schema|exactly one primary' \
    "$(jq -c 'del(.routing.envs[1].targets[0].primary)' "${CONFIG}")" "${MARKER}" main

  assert_resolution "two primaries fail" 1 'schema|exactly one primary' \
    "$(jq -c '.routing.envs[1].targets[0].primary = true' "${CONFIG}")" "${MARKER}" main

  assert_resolution "two defaults fail" 1 'schema|at most one default' \
    "$(jq -c '.routing.envs[0].default = true' "${CONFIG}")" "${MARKER}" main

  pending_message="$(cat <<'EOF'
Cluster 'example-west2' of environment 'prod' is not ready yet.
Retry once it is published as ready, or deploy to another cluster: example-west1 (primary).
Cluster 'example-west3' of environment 'prod' is not ready yet.
Retry once it is published as ready, or deploy to another cluster: example-west1 (primary).
EOF
)"
  assert_resolution "the winning unready environment names all unready targets and blocks fallback" 1 \
    '.env == "prod" and ([.targets[] | select(.ready | not) | .name] == ["example-west2", "example-west3"])' \
    "${pending}" "${MARKER}" main '' "${pending_message}"

  assert_resolution "an unready sibling environment does not block the matched environment" 0 '.env == "dev"' \
    "${pending}" "${MARKER}" feature/one

  assert_resolution "a ready DNS target requires an endpoint" 1 'schema|valid targets' \
    "$(jq -c '.routing.envs[1].targets[0].dns_endpoint = ""' "${CONFIG}")" "${MARKER}" main

  assert_resolution "readiness must be a boolean" 1 'schema|valid targets' \
    "$(jq -c '.routing.envs[1].targets[0].ready = "true"' "${CONFIG}")" "${MARKER}" main

  assert_resolution "unknown routing version fails" 1 'Unsupported or missing routing version' \
    "$(jq -c '.routing.version = 9' "${CONFIG}")" "${MARKER}" main

  assert_resolution "an unsupported outer version fails with a valid marker" 1 'Unsupported or missing.*schema_version' \
    "$(jq -c '.schema_version = 999' "${CONFIG}")" "${MARKER}" main

  assert_resolution "a present generator document requires an outer version" 1 'Unsupported or missing.*schema_version' \
    "$(jq -c 'del(.schema_version)' "${CONFIG}")" "${MARKER}" main

  assert_resolution "digest mismatch fails before version validation or ref resolution" 1 'digest does not match' \
    "$(jq -c '.routing.version = 9' "${CONFIG}")" "${WORK}/stale-marker" ''

  assert_resolution "a marker missing its digest fails" 1 'must contain a single routing v2 marker' \
    "${CONFIG}" $'version: 2\nsource: SPARK_GEN_CONFIG_JSON' main

  assert_resolution "a marker followed by another YAML document fails" 1 'must contain a single routing v2 marker' \
    "${CONFIG}" "${WORK}/marker-stream" main

  assert_resolution "a marker with an extra field fails" 1 'must contain a single routing v2 marker' \
    "${CONFIG}" "$(cat "${MARKER}"; printf 'extra: true\n')" main

  assert_resolution "a marker with malformed YAML fails" 1 'must contain a single routing v2 marker' \
    "${CONFIG}" "$(cat "${MARKER}"; printf 'extra: [\n')" main

  assert_resolution "a multi-target project requires the marker even for a single-target ref" 1 'requires routing and a matching.*marker' \
    "${CONFIG}" '' feature/one

  assert_resolution "a version 4 publication requires a marker even with only single-target environments" 1 'requires routing and a matching.*marker' \
    "$(jq -c 'del(.routing.envs[1])' "${CONFIG}")" '' feature/one

  assert_resolution "an outer version 2 document without routing allows the legacy path" 4 'No routing v2 section' \
    '{"schema_version":2,"k8s":{}}' "${ROOT_DIR}/test/cluster-resolver/fixtures/basic.yaml" main

  assert_resolution "marker-like text inside a v1 ref allows the legacy path" 4 'No routing v2 section' \
    '{"schema_version":2,"k8s":{}}' "${BLOCK_SCALAR_CONFIG}" main

  assert_resolution "an outer version 3 document without routing allows the legacy path" 4 'No routing v2 section' \
    '{"schema_version":3,"k8s":{}}' "${ROOT_DIR}/test/cluster-resolver/fixtures/basic.yaml" main

  assert_resolution "an unset generator variable allows the legacy path without a marker" 4 'No routing v2 section' \
    '' "${ROOT_DIR}/test/cluster-resolver/fixtures/basic.yaml" main

  assert_resolution "a version 4 document with no routing fails even without a marker" 1 'requires routing and a matching.*marker' \
    '{"schema_version":4,"k8s":{}}' '' main

  assert_resolution "a version 4 document with no routing fails with a marker" 1 'requires routing and a matching.*marker' \
    '{"schema_version":4,"k8s":{}}' "${MARKER}" main

  assert_resolution "an ordinary document cannot be paired with a marker" 1 'marker requires.*schema_version 4' \
    "$(jq -c '.schema_version = 3 | del(.routing.envs[1])' "${CONFIG}")" "${MARKER}" main

  assert_resolution "an ordinary document cannot carry multi-target routing" 1 'Multi-target routing requires.*schema_version 4' \
    "$(jq -c '.schema_version = 2' "${CONFIG}")" '' main

  assert_resolution "an unset generator variable fails closed with a marker" 1 'marker requires.*schema_version 4' \
    '' "${MARKER}" main

  assert_resolution "NUL in a ref pattern is rejected before shell matching" 1 'schema|refs list' \
    "$(jq -c '.routing.envs[1].refs = ["ma\u0000in"]' "${CONFIG}")" "${MARKER}" main

  assert_resolution "C1 control characters are rejected in ref patterns" 1 'schema|refs list' \
    "$(jq -c '.routing.envs[1].refs = ["ma\u0085in"]' "${CONFIG}")" "${MARKER}" main

  assert_resolution "malformed JSON fails" 1 'must contain one JSON object' '{"routing":' "${MARKER}" main
  assert_resolution "two JSON documents fail" 1 'must contain one JSON object' '{} {}' '' main
}

printf 'Routing v2 (standard PATH)\n'
RESOLVER_PATH="${SCHEMA_PATH}"
run_resolver_cases
printf '\nRouting v2 (without jv)\n'
RESOLVER_PATH="${WORK}/shell-only"
run_resolver_cases

# The only Kubernetes and gcloud commands the tests can reach are these mocks.
export ROUTING_TEST_CALLS="${WORK}/calls"
for tool in gcloud kubectl helm; do
  ln -s "${TEST_DIR}/mock-command" "${WORK}/${tool}"
  ln -s "${TEST_DIR}/mock-command" "${WORK}/no-parser/${tool}"
done
# The deployer image path: the same shell tools and mocks plus a JSON parser.
for entry in "${WORK}/no-parser/"*; do
  ln -s "$(readlink "${entry}")" "${WORK}/with-parser/${entry##*/}"
done
ln -s "$(command -v jq)" "${WORK}/with-parser/jq"
export PATH="${WORK}:${PATH}"

assert_no_kube() {
  local exact=0 expected_output=""
  if [ "${1}" = --exit-output ]; then
    expected_output='exit 1'
    shift
  fi
  if [ "${1}" = --message ]; then
    exact=1
    shift
  fi
  local description="${1}" expected="${2}" diagnostic="${3}"
  shift 3
  local output rc
  : >"${ROUTING_TEST_CALLS}"
  output="$("$@" 2>"${WORK}/errors")"
  rc=$?
  if [ "${rc}" -eq "${expected}" ] && [ "${output}" = "${expected_output}" ] && [ ! -s "${ROUTING_TEST_CALLS}" ] &&
    {
      if [ "${exact}" = 1 ]; then
        message_at_end "$(cat "${WORK}/errors")" "${diagnostic}"
      elif [ -n "${diagnostic}" ]; then
        grep -Eq -- "${diagnostic}" "${WORK}/errors"
      else
        [ ! -s "${WORK}/errors" ]
      fi
    }; then
    report "${description}"
  else
    report "${description}" "exit ${rc}, expected ${expected}" "${output}" "$(cat "${WORK}/errors" "${ROUTING_TEST_CALLS}")"
  fi
}

printf '\nLegacy marker guards\n'
MISSING_MARKER='schema_version 4 requires routing and a matching SPARK_K8S_CONFIG marker'
LEGACY_CONFIG="${ROOT_DIR}/test/cluster-resolver/fixtures/basic.yaml"
assert_no_kube "resolve-cluster rejects v4 paired with v1" 1 "${MISSING_MARKER}" \
  env SPARK_GEN_CONFIG_JSON="${CONFIG}" SPARK_K8S_CONFIG="${LEGACY_CONFIG}" CI_COMMIT_BRANCH=main "${SCRIPTS}/resolve-cluster"
assert_no_kube "resolve-cluster rejects v4 with SPARK_K8S_CONFIG unset" 1 "${MISSING_MARKER}" \
  env -u SPARK_K8S_CONFIG SPARK_GEN_CONFIG_JSON="${CONFIG}" CI_COMMIT_BRANCH=main "${SCRIPTS}/resolve-cluster"
assert_no_kube "a marker without a generator document fails closed" 1 'marker requires.*schema_version 4' \
  env SPARK_GEN_CONFIG_JSON='' SPARK_K8S_CONFIG="${MARKER}" CI_COMMIT_BRANCH=main "${SCRIPTS}/resolve-cluster"

if legacy_output="$(SPARK_K8S_CONFIG="${ROOT_DIR}/test/cluster-resolver/fixtures/basic.yaml" \
  CI_COMMIT_BRANCH=main CI_COMMIT_TAG='' "${SCRIPTS}/resolve-cluster" 2>&1)" &&
  block_scalar_output="$(SPARK_K8S_CONFIG="${BLOCK_SCALAR_CONFIG}" CI_COMMIT_BRANCH=main CI_COMMIT_TAG='' \
    "${SCRIPTS}/resolve-cluster" 2>&1)" &&
  [ "${block_scalar_output}" = "${legacy_output}" ] &&
  grep -qxF "export K8S_CLUSTER_NAME='example-prod'" <<<"${legacy_output}"; then
  report "resolve-cluster resolves main with the same v1 exports despite marker-like text in a ref"
else
  report "resolve-cluster with marker-like text in a block scalar ref" "${legacy_output}" "${block_scalar_output:-}"
fi

TEMPLATE="${ROOT_DIR}/templates/functions/spark-k8s-cluster-resolver.yml"
setup_body="$(yq4 'explode(.) | .[".spark-k8s-cluster-resolver"].before_script[]' "${TEMPLATE}" |
  sed "s|/scripts/resolve-cluster|${SCRIPTS}/resolve-cluster|g")"
require_body="$(yq4 'explode(.) | .[".spark-k8s-require-cluster"].script[]' "${TEMPLATE}")"
kubeconfig_body="$(yq4 '.[".gke-kubeconfig"].before_script[]' "${ROOT_DIR}/templates/functions/gke-kubeconfig.yml")"

: >"${ROUTING_TEST_CALLS}"
# shellcheck disable=SC2016
if setup_output="$(SPARK_K8S_CONFIG="${MARKER}" SPARK_GEN_CONFIG_JSON="${CONFIG}" SPARK_K8S_TARGET='' \
  CI_COMMIT_BRANCH=main CI_COMMIT_TAG='' K8S_CLUSTER_NAME=example-old GCP_PROJECT_ID=example-project \
  KUBECONFIG="${WORK}/inherited.kubeconfig" KUBERNETES_SERVICE_HOST=example.invalid KUBERNETES_SERVICE_PORT=443 \
  MACHINE_TARGETS="${MACHINE_TARGETS}" sh -ec "${setup_body}"'
    test "$SPARK_K8S_CLUSTER_RESOLVED" = marker
    test -z "${K8S_CLUSTER_NAME:-}${GCP_PROJECT_ID:-}"
    test "$SPARK_K8S_AVAILABLE_TARGETS" = "$MACHINE_TARGETS"
    test "$SPARK_K8S_ROUTING_ENV" = prod
    test "$KUBECONFIG" != "${TMPDIR}/inherited.kubeconfig"
    grep -qxF "    server: https://127.0.0.1:invalid" "$KUBECONFIG"
    test -z "${KUBERNETES_SERVICE_HOST+x}${KUBERNETES_SERVICE_PORT+x}"
  ' 2>"${WORK}/errors")" && [ -z "${setup_output}" ] && [ ! -s "${ROUTING_TEST_CALLS}" ] &&
  message_at_end "$(cat "${WORK}/errors")" "${SETUP_MESSAGE}"; then
  report "shared POSIX setup clears stale cluster values and continues with marker state"
else
  report "shared POSIX setup" "${setup_output}" "$(cat "${WORK}/errors" "${ROUTING_TEST_CALLS}")"
fi

cat >"${WORK}/old-resolver" <<'EOF'
#!/bin/sh
printf '%s\n' 'example-west2, example-west1, example-west3'
exit 5
EOF
chmod +x "${WORK}/old-resolver"
old_setup_body="${setup_body//"${SCRIPTS}/resolve-cluster"/"${WORK}/old-resolver"}"
# shellcheck disable=SC2016
assert_no_kube --message "shared setup with an older resolver keeps the machine list and uses the guard fallback" \
  1 "${FALLBACK_MESSAGE}" env SPARK_K8S_CONFIG="${MARKER}" SPARK_K8S_ROUTING_ENV=stale \
  sh -ec '{'$'\n'"${old_setup_body}"'
    test "$SPARK_K8S_CLUSTER_RESOLVED" = marker
    test "$SPARK_K8S_AVAILABLE_TARGETS" = "example-west2, example-west1, example-west3"
    test -z "$SPARK_K8S_ROUTING_ENV"
  } >/dev/null
  '"${require_body}"

assert_no_kube --message "the shared legacy guard refuses marker state" 1 "${FALLBACK_MESSAGE}" \
  env SPARK_K8S_CLUSTER_RESOLVED=marker sh -ec "${require_body}"$'\nhelm upgrade --install example'
assert_no_kube --message "the shared legacy guard refuses a raw marker despite resolved state" 1 "${FALLBACK_MESSAGE}" \
  env PATH="${WORK}/no-parser" SPARK_K8S_CLUSTER_RESOLVED=1 SPARK_K8S_CONFIG="${MARKER}" \
  sh -ec "${require_body}"$'\nhelm upgrade --install example'
assert_no_kube --message "the shared legacy guard parses a multiline marker despite resolved state" 1 "${FALLBACK_MESSAGE}" \
  env SPARK_K8S_CLUSTER_RESOLVED=1 SPARK_K8S_CONFIG="${WORK}/multiline-marker" \
  sh -ec "${require_body}"$'\nhelm upgrade --install example'
MARKER_ERROR='Unable to check SPARK_K8S_CONFIG'
for config in "${WORK}/multiline-marker" "${BLOCK_SCALAR_CONFIG}"; do
  assert_no_kube "the shared legacy guard rejects ambiguous ${config##*/} without yq4" 1 "${MARKER_ERROR}" \
    env PATH="${WORK}/no-parser" SPARK_K8S_CLUSTER_RESOLVED=1 SPARK_K8S_CONFIG="${config}" sh -ec "${require_body}"
  # shellcheck disable=SC2016
  assert_no_kube "the Bash legacy guard rejects ambiguous ${config##*/} without yq4" 1 "${MARKER_ERROR}" \
    env PATH="${WORK}/no-parser" SPARK_K8S_CLUSTER_RESOLVED=1 SPARK_K8S_CONFIG="${config}" \
    bash -ec 'source "$1"; require_legacy_cluster' bash "${SCRIPTS}/src/functions.bash"
  assert_no_kube "GKE setup rejects ambiguous ${config##*/} without yq4" 1 "${MARKER_ERROR}" \
    env PATH="${WORK}/no-parser" K8S_CLUSTER_NAME=example-old SPARK_K8S_CONFIG="${config}" bash -ec "${kubeconfig_body}"
done
for config in "" "${LEGACY_CONFIG}"; do
  assert_no_kube "the shared legacy guard rejects v4 without its marker (${config##*/})" 1 "${MISSING_MARKER}" \
    env PATH="${WORK}/with-parser" SPARK_K8S_CONFIG="${config}" SPARK_GEN_CONFIG_JSON="${CONFIG}" sh -ec "${require_body}"
  # shellcheck disable=SC2016
  assert_no_kube "the Bash legacy guard rejects v4 without its marker (${config##*/})" 1 "${MISSING_MARKER}" \
    env PATH="${WORK}/with-parser" SPARK_K8S_CONFIG="${config}" SPARK_GEN_CONFIG_JSON="${CONFIG}" \
    bash -ec 'source "$1"; require_legacy_cluster' bash "${SCRIPTS}/src/functions.bash"
  assert_no_kube "GKE setup rejects v4 without its marker even when deferred (${config##*/})" 1 "${MISSING_MARKER}" \
    env PATH="${WORK}/with-parser" SPARK_K8S_CONFIG="${config}" SPARK_GEN_CONFIG_JSON="${CONFIG}" \
    SPARK_K8S_DEFER_KUBECONFIG=1 bash -ec "${kubeconfig_body}"
done
# Keep setup's informational output separate from the shell assertions.
quiet_setup=$'{\n'"${setup_body}"$'\n} >/dev/null\n'
for legacy_version in 3 40; do
  # shellcheck disable=SC2016
  assert_no_kube "parserless shared setup and guards preserve schema version ${legacy_version}" 0 '' \
    env PATH="${WORK}/no-parser" SPARK_GEN_CONFIG_JSON="{\"schema_version\":${legacy_version}}" \
    SPARK_K8S_CONFIG="${LEGACY_CONFIG}" K8S_CLUSTER_NAME=example-old \
    bash -ec "${quiet_setup}"$'\n''
      test "$SPARK_K8S_CLUSTER_RESOLVED" = 0
      test "$K8S_CLUSTER_NAME" = example-old
      source "$1"
      require_legacy_cluster
      SPARK_K8S_CLUSTER_RESOLVED=1
    '$'\n'"${require_body}" bash "${SCRIPTS}/src/functions.bash"
done

printf '%s\n' '{"schema_version" :  4,"routing":{}}' >"${WORK}/compact-v4.json"
assert_no_kube "parserless shared setup skips the v4 check like cluster resolution" 0 '' \
  env PATH="${WORK}/no-parser" SPARK_GEN_CONFIG_JSON="${WORK}/compact-v4.json" \
  SPARK_K8S_CONFIG='' sh -ec "${quiet_setup}"
# shellcheck disable=SC2016
assert_no_kube --message "parserless shared setup still enters marker state with a v4 publication marker" 1 "${FALLBACK_MESSAGE}" \
  env PATH="${WORK}/no-parser" SPARK_GEN_CONFIG_JSON="${WORK}/compact-v4.json" SPARK_K8S_CONFIG="${MARKER}" \
  sh -ec "${quiet_setup}"$'\n''test "$SPARK_K8S_CLUSTER_RESOLVED" = marker'$'\n'"${require_body}"

assert_no_kube "the shared legacy guard fails when the text check cannot classify input" 1 'Unable to check SPARK_K8S_CONFIG' \
  env PATH="${WORK}/broken-text:${WORK}/no-parser" SPARK_K8S_CLUSTER_RESOLVED=1 SPARK_K8S_CONFIG="${MARKER}" \
  sh -ec "${require_body}"$'\nhelm upgrade --install example'
for helper in prepare-namespace create-ns-and-developer-role-bindings helm-init; do
  # shellcheck disable=SC2016
  assert_no_kube --message "the sourced ${helper} fails before making any client calls in marker state" 1 "${FALLBACK_MESSAGE}" \
    env SPARK_K8S_CLUSTER_RESOLVED=marker bash -ec 'source "$1"; "$2"' bash "${SCRIPTS}/src/functions.bash" "${helper}"
done
for entry in deploy helm-init destroy kubectl; do
  assert_no_kube --message "${entry} refuses marker state before any Kubernetes command" 1 "${FALLBACK_MESSAGE}" \
    env SPARK_K8S_CLUSTER_RESOLVED=marker SPARK_K8S_CONFIG='' bash "${SCRIPTS}/${entry}"
  assert_no_kube --message "${entry} lists the available targets before any Kubernetes command" 1 "${MUTATION_MESSAGE}" \
    env SPARK_K8S_CLUSTER_RESOLVED=marker SPARK_K8S_ROUTING_ENV=prod SPARK_K8S_AVAILABLE_TARGETS="${MACHINE_TARGETS}" \
    bash "${SCRIPTS}/${entry}"
  assert_no_kube --message "${entry} also detects a marker when shared setup was bypassed" 1 "${FALLBACK_MESSAGE}" \
    env SPARK_K8S_CLUSTER_RESOLVED='' SPARK_K8S_CONFIG="${MARKER}" bash "${SCRIPTS}/${entry}"
  assert_no_kube --message "${entry} detects a quoted incomplete marker without yq4 and with resolved state" 1 "${FALLBACK_MESSAGE}" \
    env PATH="${WORK}/no-parser" SPARK_K8S_CLUSTER_RESOLVED=1 SPARK_K8S_CONFIG="${WORK}/quoted-marker" bash "${SCRIPTS}/${entry}"
  assert_no_kube "${entry} refuses input when yq4 fails" 1 'Unable to check SPARK_K8S_CONFIG' \
    env PATH="${WORK}/broken-parser:${WORK}/no-parser" SPARK_K8S_CLUSTER_RESOLVED=1 \
    SPARK_K8S_CONFIG="$(cat "${WORK}/flow-marker")" bash "${SCRIPTS}/${entry}"
  assert_no_kube "${entry} fails when the text check cannot classify input" 1 'Unable to check SPARK_K8S_CONFIG' \
    env PATH="${WORK}/broken-text:${WORK}/no-parser" SPARK_K8S_CLUSTER_RESOLVED=1 SPARK_K8S_CONFIG="${MARKER}" \
    bash "${SCRIPTS}/${entry}"
done

: >"${ROUTING_TEST_CALLS}"
if setup_output="$(SPARK_K8S_CLUSTER_RESOLVED=marker K8S_CLUSTER_NAME=example-old bash -ec "${kubeconfig_body}" 2>&1)" &&
  [ ! -s "${ROUTING_TEST_CALLS}" ] &&
  grep -qxF "GKE kubeconfig generation skipped because no cluster is selected." <<<"${setup_output}"; then
  report "shared GKE setup skips marker state with stale cluster variables"
else
  report "shared GKE setup" "${setup_output}" "$(cat "${ROUTING_TEST_CALLS}")"
fi

kubeconfig_env=(
  SPARK_K8S_CONFIG="${BLOCK_SCALAR_CONFIG}" SPARK_K8S_CLUSTER_RESOLVED=1
  K8S_CLUSTER_NAME=example-old K8S_LOCATION=europe-west1 GCP_PROJECT_ID=example-project
  K8S_USE_DNS_ENDPOINT=0 KUBE_NAMESPACE=example-prod KUBECONFIG="${WORK}/template.kubeconfig"
)
: >"${ROUTING_TEST_CALLS}"
if setup_output="$(env "${kubeconfig_env[@]}" SPARK_K8S_DEFER_KUBECONFIG=1 bash -ec "${kubeconfig_body}" 2>&1)" &&
  [ ! -s "${ROUTING_TEST_CALLS}" ] && [ ! -e "${WORK}/template.kubeconfig" ]; then
  report "GKE setup skips gcloud and kubectl when kubeconfig generation is deferred"
else
  report "GKE deferred setup" "${setup_output}" "$(cat "${ROUTING_TEST_CALLS}")"
fi

: >"${ROUTING_TEST_CALLS}"
if setup_output="$(env "${kubeconfig_env[@]}" bash -ec "${kubeconfig_body}" 2>&1)" &&
  grep -qxF 'gcloud container clusters get-credentials example-old --location europe-west1 --project example-project' "${ROUTING_TEST_CALLS}" &&
  grep -qxF 'kubectl config set-context --current --namespace=example-prod' "${ROUTING_TEST_CALLS}" &&
  grep -qxF 'namespace: example-prod' "${WORK}/template.kubeconfig"; then
  report "GKE setup fetches credentials for a v1 file with marker-like text in a ref"
else
  report "GKE default setup" "${setup_output}" "$(cat "${ROUTING_TEST_CALLS}")"
fi

render_job_steps() {
  local job_file="${1}" phase="${2}" steps step section key include
  steps="$(JOB_PHASE="${phase}" yq4 -o=json -I=0 '.[keys[0]].[strenv(JOB_PHASE)]' "${job_file}")" || return 1
  while IFS= read -r step; do
    if [ "$(jq -r type <<<"${step}")" = array ]; then
      section="$(jq -r '.[0]' <<<"${step}")"
      key="$(jq -r '.[1]' <<<"${step}")"
      case "${section}" in
        .spark-k8s-*) include="${TEMPLATE}" ;;
        .gitlab-helper-functions | .gcp-wif | .gke-kubeconfig)
          include="${ROOT_DIR}/templates/functions/${section#.}.yml"
          ;;
        *) return 1 ;;
      esac
      STEP_SECTION="${section}" STEP_KEY="${key}" \
        yq4 'explode(.) | .[strenv(STEP_SECTION)].[strenv(STEP_KEY)][]' "${include}" || return 1
    else
      jq -r '.' <<<"${step}" || return 1
    fi
  done < <(jq -c '.[]' <<<"${steps}")
}

run_job() {
  local command_path="${1}" config="${2}" body="${3}" wif="${4}"
  PATH="${command_path}" SPARK_K8S_CONFIG="${config}" SPARK_K8S_CLUSTER_RESOLVED=0 \
    K8S_CLUSTER_NAME=example-old K8S_LOCATION=europe-west1 GCP_PROJECT_ID=example-project \
    KUBE_NAMESPACE=example-prod KUBECONFIG="${WORK}/legacy.kubeconfig" CI_COMMIT_BRANCH=main \
    STOP_RELEASE_NAME=example ROLLBACK_RELEASE_NAME=example CI_ENVIRONMENT_NAME=prod \
    ENABLE_GCP_WIF="${wif}" GITLAB_OIDC_TOKEN=test GCP_WIF_PROJECT_ID=example-project \
    GCP_WIF_POOL=example GCP_WIF_PROVIDER=example GCP_WIF_SERVICE_ACCOUNT_EMAIL=ci@example.net \
    bash -ec "${body}"
}

assert_job_marker() {
  local description="${1}" diagnostic="${2}" output rc
  shift 2
  : >"${ROUTING_TEST_CALLS}"
  output="$(run_job "$@" 1 2>&1)"
  rc=$?
  if [ "${rc}" -eq 1 ] && [ ! -s "${ROUTING_TEST_CALLS}" ] && message_at_end "${output}" "${diagnostic}"; then
    report "${description}"
  else
    report "${description}" "expected exit 1 before authentication or Kubernetes calls, got ${rc}" \
      "${output}" "$(cat "${ROUTING_TEST_CALLS}")"
  fi
}

for job in stop-environment rollback-release; do
  job_file="${ROOT_DIR}/templates/jobs/${job}.yml"
  before_script="$(render_job_steps "${job_file}" before_script)" || exit 1
  job_script="$(render_job_steps "${job_file}" script)" || exit 1
  job_body="${before_script}"$'\n'"${job_script}"
  missing_resolver="${job_body//\/scripts\/resolve-cluster/${WORK}/missing-resolver}"
  missing_parser="${job_body//\/scripts\/resolve-cluster/${SCRIPTS}/resolve-cluster}"
  overridden="SPARK_K8S_CLUSTER_RESOLVED=1"$'\n'"${kubeconfig_body}"$'\n'"${job_script}"

  SPARK_GEN_CONFIG_JSON="${CONFIG}" assert_job_marker "${job} lists the available targets before WIF" "${MUTATION_MESSAGE}" \
    "${PATH}" "${MARKER}" "${missing_parser}"
  assert_job_marker "${job} rejects the marker before WIF with no resolver" "${FALLBACK_MESSAGE}" \
    "${PATH}" "${MARKER}" "${missing_resolver}"
  assert_job_marker "${job} rejects the marker before WIF with no parser" "${FALLBACK_MESSAGE}" \
    "${WORK}/no-parser" "${WORK}/quoted-marker" "${missing_parser}"
  assert_job_marker "${job} rejects input before WIF with a broken parser and no resolver" 'Unable to check SPARK_K8S_CONFIG for a routing v2 marker.' \
    "${WORK}/broken-parser:${WORK}/no-parser" "${MARKER}" "${missing_resolver}"
  assert_job_marker "${job} fails cluster resolution before WIF with a broken parser" 'Cluster resolution failed.' \
    "${WORK}/broken-parser:${WORK}/no-parser" "${MARKER}" "${missing_parser}"
  assert_job_marker "${job} rejects the raw marker with overridden setup and resolved state" "${FALLBACK_MESSAGE}" \
    "${WORK}/no-parser" "$(cat "${WORK}/flow-marker")" "${overridden}"

  : >"${ROUTING_TEST_CALLS}"
  if output="$(run_job "${WORK}/no-parser" "${LEGACY_CONFIG}" "${missing_parser}" 0 2>&1)" &&
    grep -q 'skipping this job' <<<"${output}" &&
    grep -q 'gcloud container clusters get-credentials example-old' "${ROUTING_TEST_CALLS}" &&
    ! grep -q '^helm ' "${ROUTING_TEST_CALLS}"; then
    report "${job} preserves the v1 tool-missing fallback"
  else
    report "${job} v1 fallback" "${output}" "$(cat "${ROUTING_TEST_CALLS}")"
  fi
  : >"${WORK}/legacy.kubeconfig"
done

printf '\nPer-cluster access\n'
PENDING="$(jq -c '.routing.envs[1].targets[0].ready = false' "${CONFIG}")"
V2_ENV=(env SPARK_GEN_CONFIG_JSON="${CONFIG}" SPARK_K8S_CONFIG="${MARKER}" CI_COMMIT_BRANCH=main CI_COMMIT_TAG='')
V1_ENV=(env SPARK_K8S_CONFIG="${LEGACY_CONFIG}" CI_COMMIT_BRANCH=main CI_COMMIT_TAG='')

REORDERED="$(jq -c '.routing.envs[1].targets |= reverse' "${CONFIG}")"
output="$("${V2_ENV[@]}" SPARK_GEN_CONFIG_JSON="${REORDERED}" "${SCRIPTS}/resolve-cluster" 2>"${WORK}/errors")"
rc=$?
if [ "${rc}" -eq 5 ] &&
  printf '%s' "${output}" | jq -eRs 'split(", ") == ["example-west1", "example-west3", "example-west2"]' >/dev/null; then
  report "exit 5 stdout is a parseable list of names in primary-first configured order"
else
  report "exit 5 machine list" "exit ${rc}" "${output}" "$(cat "${WORK}/errors")"
fi

assert_no_kube --message "v2 selector rejects a cluster outside the matched environment" 1 \
  "Cluster 'example-west4' is not part of environment 'prod'."$'\n'"Set SPARK_K8S_TARGET to one of: ${TARGET_CHOICES}." \
  "${V2_ENV[@]}" SPARK_K8S_TARGET=example-west4 "${SCRIPTS}/resolve-cluster"
assert_no_kube --message "v2 selector treats * as a literal unknown target name" 1 \
  "Cluster '*' is not part of environment 'prod'."$'\n'"Set SPARK_K8S_TARGET to one of: ${TARGET_CHOICES}." \
  "${V2_ENV[@]}" SPARK_K8S_TARGET='*' "${SCRIPTS}/resolve-cluster"
PENDING_MESSAGE="Cluster 'example-west2' of environment 'prod' is not ready yet."$'\n'\
"Retry once it is published as ready, or deploy to another cluster: example-west1 (primary), example-west3."
assert_no_kube --message "v2 selector rejects an unready cluster" 1 "${PENDING_MESSAGE}" \
  "${V2_ENV[@]}" SPARK_GEN_CONFIG_JSON="${PENDING}" SPARK_K8S_TARGET=example-west2 "${SCRIPTS}/resolve-cluster"
SOLE_UNREADY="$(jq -c '.routing.envs[0].targets[0].ready = false' "${CONFIG}")"
for requested in "" example-west1; do
  # shellcheck disable=SC2016
  assert_no_kube --message "an unready sole target allows setup and fails at the guard (request: ${requested:-automatic})" 1 \
    "This job needs a cluster, but the only cluster 'example-west1' in environment 'dev' is not ready yet."$'\n'\
"See https://github.com/sparkfabrik/spark-k8s-deployer/blob/master/docs/multi-cluster.md" \
    "${V2_ENV[@]}" SPARK_GEN_CONFIG_JSON="${SOLE_UNREADY}" CI_COMMIT_BRANCH=feature/one SPARK_K8S_TARGET="${requested}" \
    sh -ec "${setup_body}"$'\n''test "$SPARK_K8S_CLUSTER_RESOLVED" = marker'$'\n'"${require_body}"
done
assert_no_kube "resolve-cluster rejects a stale routing digest" 1 'digest does not match' \
  "${V2_ENV[@]}" SPARK_K8S_CONFIG="${WORK}/stale-marker" "${SCRIPTS}/resolve-cluster"
assert_no_kube "an unclaimed v2 ref returns 3 before selecting a target" 3 'claimed by no environment' \
  "${V2_ENV[@]}" SPARK_GEN_CONFIG_JSON="$(jq -c 'del(.routing.envs[2])' "${CONFIG}")" \
  CI_COMMIT_BRANCH='' CI_COMMIT_TAG=unexpected SPARK_K8S_TARGET=example-west2 "${SCRIPTS}/resolve-cluster"
assert_no_kube "a v1 target mismatch fails before exporting" 1 "does not match the resolved cluster 'example-prod'" \
  "${V1_ENV[@]}" SPARK_K8S_TARGET=example-west2 "${SCRIPTS}/resolve-cluster"

if original="$("${V1_ENV[@]}" "${SCRIPTS}/resolve-cluster")" &&
  matching="$("${V1_ENV[@]}" SPARK_K8S_TARGET=example-prod "${SCRIPTS}/resolve-cluster")" &&
  [ "${original}" = "${matching}" ]; then
  report "a matching v1 target emits the same exports"
else
  report "a matching v1 target emits the same exports" "${original:-}" "${matching:-}"
fi

if exports="$("${V2_ENV[@]}" CI_COMMIT_BRANCH=feature/one SPARK_K8S_CONFIG="${WORK}/multiline-marker" "${SCRIPTS}/resolve-cluster")" &&
  grep -qxF "export K8S_CLUSTER_NAME='example-west1'" <<<"${exports}" &&
  grep -qxF "export KUBE_NAMESPACE='example-prod'" <<<"${exports}"; then
  report "automatic selection exports the sole target of the matched environment"
else
  report "automatic selection exports the sole target" "${exports:-}"
fi

: >"${ROUTING_TEST_CALLS}"
output="$("${V2_ENV[@]}" sh -ec "${setup_body}"$'\n'"${require_body}"$'\nhelm upgrade --install example' 2>&1)"
rc=$?
if [ "${rc}" -eq 1 ] && [ ! -s "${ROUTING_TEST_CALLS}" ] &&
  message_at_end "${output}" "${MUTATION_MESSAGE}"; then
  report "the mutation guard lists the targets of an ambiguous environment"
else
  report "the mutation guard lists targets" "${output}" "$(cat "${ROUTING_TEST_CALLS}")"
fi

: >"${ROUTING_TEST_CALLS}"
# shellcheck disable=SC2016
if output="$("${V2_ENV[@]}" CI_COMMIT_BRANCH='' CI_COMMIT_TAG='' K8S_CLUSTER_NAME=example-old \
  bash -ec "${setup_body}"$'\n'"${kubeconfig_body}"'
    test "$SPARK_K8S_CLUSTER_RESOLVED" = 0
    test -z "${K8S_CLUSTER_NAME:-}"
  '$'\n'"${require_body}"$'\nhelm upgrade --install example' 2>&1)" &&
  [ ! -s "${ROUTING_TEST_CALLS}" ] && grep -qF 'skipping this job' <<<"${output}"; then
  report "shared kubeconfig and mutation setup skip an unclaimed v2 ref"
else
  report "shared setup skips an unclaimed v2 ref" "${output}" "$(cat "${ROUTING_TEST_CALLS}")"
fi

awk '/^```yaml$/ { snippet = 1; next } snippet && /^```$/ { exit } snippet { print }' \
  "${ROOT_DIR}/docs/multi-cluster.md" >"${WORK}/docs-pipeline.yml"
doc_script="$(render_job_steps "${WORK}/docs-pipeline.yml" script)" || exit 1
: >"${ROUTING_TEST_CALLS}"
if output="$("${V2_ENV[@]}" CI_COMMIT_BRANCH='' CI_COMMIT_TAG='' KUBECONFIG="${WORK}/inherited.kubeconfig" \
  bash -ec "${setup_body}"$'\n'"${kubeconfig_body}"$'\n'"${doc_script}" 2>&1)" &&
  [ ! -s "${ROUTING_TEST_CALLS}" ] && grep -qF 'skipping this job' <<<"${output}"; then
  report "the documented deploy job skips Helm on an unclaimed ref"
else
  report "the documented deploy job skips Helm on an unclaimed ref" "${output}" "$(cat "${ROUTING_TEST_CALLS}")"
fi

: >"${ROUTING_TEST_CALLS}"
output="$("${V2_ENV[@]}" SPARK_K8S_TARGET=example-west1 SPARK_K8S_DEFER_KUBECONFIG=1 \
  SPARK_K8S_KUBECONFIG_READY=1 KUBECONFIG="${WORK}/inherited.kubeconfig" \
  bash -ec "${setup_body}"$'\n'"${kubeconfig_body}"$'\n'"${require_body}"$'\nhelm upgrade --install example' 2>&1)"
rc=$?
if [ "${rc}" -eq 1 ] && [ ! -s "${ROUTING_TEST_CALLS}" ] &&
  grep -qF 'SPARK_K8S_DEFER_KUBECONFIG=1' <<<"${output}" &&
  grep -qF 'No kubeconfig was set up for the routing v2 target.' <<<"${output}"; then
  report "the mutation guard rejects a selected target when GKE setup is deferred"
else
  report "the mutation guard rejects deferred GKE setup" "${output}" "$(cat "${ROUTING_TEST_CALLS}")"
fi

assert_no_kube "the kubectl wrapper rejects a selected target without kubeconfig setup" 1 'No kubeconfig was set up' \
  "${V2_ENV[@]}" SPARK_K8S_CLUSTER_RESOLVED=1 SPARK_K8S_ROUTING_V2_CHECKED=1 \
  KUBECONFIG="${WORK}/inherited.kubeconfig" bash "${SCRIPTS}/kubectl" config current-context

: >"${ROUTING_TEST_CALLS}"
# shellcheck disable=SC2016
if output="$("${V2_ENV[@]}" SPARK_K8S_TARGET=example-west1 SPARK_GEN_CONFIG_JSON="${PENDING}" \
  KUBECONFIG="${WORK}/selected.kubeconfig" bash -ec "${setup_body}"$'\n'"${kubeconfig_body}"$'\n'"${require_body}"'
    test "$SPARK_K8S_CLUSTER_RESOLVED" = 1
    test "$SPARK_K8S_KUBECONFIG_READY" = 1
    test "$DISABLE_GITLAB_AGENT" = 1
    test "$SPARK_K8S_CLUSTER_DNS_ENDPOINT" = gke-example.europe-west1.gke.goog
  ' 2>&1)" &&
  grep -qxF 'gcloud container clusters get-credentials example-west1 --location europe-west1 --project example-project --dns-endpoint' "${ROUTING_TEST_CALLS}" &&
  grep -qxF 'kubectl config set-context --current --namespace=example-prod' "${ROUTING_TEST_CALLS}" &&
  grep -qxF 'namespace: example-prod' "${WORK}/selected.kubeconfig"; then
  report "shared setup and GKE kubeconfig configure a named ready target with a pending sibling"
else
  report "shared setup and GKE kubeconfig configure a named target" "${output}" "$(cat "${ROUTING_TEST_CALLS}")"
fi

assert_no_kube "list-targets rejects extra arguments" 1 'Usage:' "${SCRIPTS}/list-targets" --json extra
expected_listing="$(cat <<'EOF'
Environment: prod
example-west1 (primary) (ready: true, namespace: example-prod)
example-west3 (ready: true, namespace: example-prod)
example-west2 (ready: true, namespace: example-prod)
EOF
)"
if output="$("${V2_ENV[@]}" SPARK_GEN_CONFIG_JSON="${REORDERED}" "${SCRIPTS}/list-targets")" &&
  [ "${output}" = "${expected_listing}" ]; then
  report "list-targets marks the primary followed by other clusters in configured order"
else
  report "human-readable listing" "${output}"
fi

assert_no_kube --exit-output "use-target requires a name" 1 'Usage:' "${SCRIPTS}/use-target"
assert_no_kube --exit-output "use-target rejects extra arguments" 1 'Usage:' "${SCRIPTS}/use-target" example-west1 example-west2
assert_no_kube --exit-output --message "use-target rejects unknown names before credentials" 1 \
  "Cluster 'example-west4' is not part of environment 'prod'."$'\n'"Set SPARK_K8S_TARGET to one of: ${TARGET_CHOICES}." \
  "${V2_ENV[@]}" "${SCRIPTS}/use-target" example-west4
assert_no_kube --exit-output --message "use-target rejects a glob before credentials" 1 \
  "Cluster 'example-west*' is not part of environment 'prod'."$'\n'"Set SPARK_K8S_TARGET to one of: ${TARGET_CHOICES}." \
  "${V2_ENV[@]}" "${SCRIPTS}/use-target" 'example-west*'
assert_no_kube --exit-output --message "use-target refuses an unready cluster before credentials" 1 "${PENDING_MESSAGE}" \
  "${V2_ENV[@]}" SPARK_GEN_CONFIG_JSON="${PENDING}" "${SCRIPTS}/use-target" example-west2
# shellcheck disable=SC2016
assert_no_kube --message "one-line use-target failure aborts under set -eo pipefail" 1 "${PENDING_MESSAGE}" \
  "${V2_ENV[@]}" SPARK_GEN_CONFIG_JSON="${PENDING}" bash -eo pipefail -c \
  'eval "$("$1" example-west2)"; echo "continued"' bash "${SCRIPTS}/use-target"
assert_no_kube --exit-output "use-target rejects an unclaimed ref" 3 'no branch or tag' \
  "${V2_ENV[@]}" CI_COMMIT_BRANCH='' "${SCRIPTS}/use-target" example-west1
INHERITED="${WORK}/original config"
printf 'original\n' >"${INHERITED}"
printf 'default\n' >"${WORK}/.kube/config"
assert_no_kube --exit-output "use-target requires routing" 4 'No routing v2 section' \
  "${V1_ENV[@]}" SPARK_GEN_CONFIG_JSON='' HOME="${WORK}" kubeconfig_dir="${WORK}/.kube" \
  "${SCRIPTS}/use-target" example-prod
if [ -f "${WORK}/.kube/config" ] && [ "$(cat "${WORK}/.kube/config")" = default ]; then
  report "use-target leaves an inherited kubeconfig directory alone on early failure"
else
  report "use-target leaves an inherited kubeconfig directory alone on early failure" "inherited config was removed or changed"
fi
: >"${ROUTING_TEST_CALLS}"
# shellcheck disable=SC2016
if output="$("${V2_ENV[@]}" \
  SPARK_GEN_CONFIG_JSON="$(jq -c '.routing.envs[1].targets[0] |= (.use_dns_endpoint = false | .dns_endpoint = "" | .namespace = "example-secondary")' "${CONFIG}")" \
  HOME="${WORK}" TMPDIR="${WORK}/kubeconfigs" KUBECONFIG="${INHERITED}" bash -ec '
    exports="$("$1" example-west1)"
    eval "$exports"
    first="$KUBECONFIG"
    test "$K8S_CLUSTER_NAME" = example-west1
    test "$K8S_USE_DNS_ENDPOINT" = 1
    test "$KUBE_NAMESPACE" = example-prod
    test "$(stat -c "%a" "$first")" = 600
    grep -qxF "current-context: gke_example-project_europe-west1_example-west1" "$first"
    grep -qxF "namespace: example-prod" "$first"

    exports="$("$1" example-west2)"
    eval "$exports"
    test "$first" != "$KUBECONFIG"
    test "$K8S_CLUSTER_NAME" = example-west2
    test "$K8S_LOCATION" = europe-west2
    test "$GCP_PROJECT_ID" = example-project
    test "$K8S_USE_DNS_ENDPOINT" = 0
    test -z "$SPARK_K8S_CLUSTER_DNS_ENDPOINT"
    test "$DISABLE_GITLAB_AGENT" = 1
    test "$SPARK_K8S_CLUSTER_RESOLVED" = 1
    test "$SPARK_K8S_KUBECONFIG_READY" = 1
    test "$KUBE_NAMESPACE" = example-secondary
    test "$(stat -c "%a" "$KUBECONFIG")" = 600
    grep -qxF "current-context: gke_example-project_europe-west2_example-west2" "$KUBECONFIG"
    grep -qxF "namespace: example-secondary" "$KUBECONFIG"
    grep -qxF "namespace: example-prod" "$first"
    test "$(bash "$2" config current-context)" = gke_example-project_europe-west2_example-west2
  ' bash "${SCRIPTS}/use-target" "${SCRIPTS}/kubectl" 2>&1)" &&
  [ "$(cat "${INHERITED}")" = original ] && [ "$(cat "${WORK}/.kube/config")" = default ] &&
  grep -qxF 'gcloud container clusters get-credentials example-west1 --project example-project --location europe-west1 --dns-endpoint' "${ROUTING_TEST_CALLS}" &&
  grep -qxF 'gcloud container clusters get-credentials example-west2 --project example-project --location europe-west2' "${ROUTING_TEST_CALLS}"; then
  report "use-target switches between two private kubeconfigs in the same shell"
else
  report "use-target switches between two private kubeconfigs" "${output}" "$(cat "${ROUTING_TEST_CALLS}")"
fi

mkdir "${WORK}/failed-kubeconfigs"
for failure in credentials current-context cluster dns namespace auth set-context; do
  output="$("${V2_ENV[@]}" TMPDIR="${WORK}/failed-kubeconfigs" KUBECONFIG="${INHERITED}" \
    ROUTING_TEST_FAILURE="${failure}" "${SCRIPTS}/use-target" example-west1 2>"${WORK}/errors")"
  rc=$?
  if [ "${rc}" -eq 1 ] && [ "${output}" = "exit 1" ] && [ -s "${WORK}/errors" ] &&
    [ "$(cat "${INHERITED}")" = original ] && ! compgen -G "${WORK}/failed-kubeconfigs/*" >/dev/null; then
    report "${failure} failure preserves existing configuration"
  else
    report "${failure} failure" "exit ${rc}" "${output}" "$(cat "${WORK}/errors")"
  fi
done
rmdir "${WORK}/failed-kubeconfigs"

printf '\n%s passed, %s failed\n' "${PASSED}" "${FAILED}"
[ "${FAILED}" -eq 0 ]
