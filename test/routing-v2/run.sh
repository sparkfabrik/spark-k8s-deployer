#!/usr/bin/env bash
set -uo pipefail

TEST_DIR="$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd -P "${TEST_DIR}/../.." && pwd)"
SCRIPTS="${ROOT_DIR}/scripts"
WORK="$(mktemp -d)" || exit 1
mkdir "${WORK}/shell-only" "${WORK}/.kube"
trap 'rmdir -- "${WORK}/.kube"; rm -f -- "${WORK}/shell-only/"*; rmdir -- "${WORK}/shell-only"; rm -f -- "${WORK}/"*; rmdir -- "${WORK}"' EXIT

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

DIGEST="sha256:$(printf '%064d' 1)"
MARKER="${WORK}/marker"
printf 'version: 2\nsource: SPARK_GEN_CONFIG_JSON\ndigest: %s\n' "${DIGEST}" >"${MARKER}"
sed 's/1$/2/' "${MARKER}" >"${WORK}/stale-marker"

CONFIG="${WORK}/config"
jq -n --arg digest "${DIGEST}" '
  def target($suffix; $primary):
    {name: "example-west\($suffix)", primary: $primary, ready: true,
     project_id: "example-project", location: "europe-west\($suffix)",
     namespace: "example-prod", dns_endpoint: "gke-example.europe-west\($suffix).gke.goog",
     use_dns_endpoint: true};
  {routing: {version: 2, digest: $digest, envs: [
    {env: "dev", refs: ["**", "refs/tags/dev-*"], targets: [target(1; true)]},
    {env: "prod", refs: ["main", "refs/tags/v*"], default: false,
     targets: [target(2; false), target(1; true), target(3; false)]},
    {env: "fallback", refs: [], default: true, targets: [target(1; true)]}
  ]}}' >"${CONFIG}"

SCHEMA_PATH="${PATH}"
for tool in bash yq4 dirname readlink mktemp rm rmdir grep; do
  ln -s "$(command -v "${tool}")" "${WORK}/shell-only/${tool}"
done

# On success assert the JSON, on failure assert silence on stdout and the diagnostic.
assert_resolution() {
  local description="${1}" expected="${2}" check="${3}"
  local output rc
  output="$(PATH="${RESOLVER_PATH}" SPARK_GEN_CONFIG_JSON="${4}" SPARK_K8S_CONFIG="${5}" \
    CI_COMMIT_BRANCH="${6}" CI_COMMIT_TAG="${7:-}" CI_COMMIT_REF_NAME=main CI_PIPELINE_SOURCE=merge_request_event \
    "${SCRIPTS}/resolve-targets" 2>"${WORK}/errors")"
  rc=$?

  if [ "${rc}" -ne "${expected}" ]; then
    report "${description}" "expected exit ${expected}, got ${rc}" "$(cat "${WORK}/errors")" "${output}"
  elif [ "${rc}" -eq 0 ]; then
    if jq -es "length == 1 and (.[0] | ${check})" <<<"${output}" >/dev/null; then
      report "${description}"
    else
      report "${description}" "unexpected JSON: ${output}"
    fi
  elif [ -n "${output}" ] || ! grep -Eq -- "${check}" "${WORK}/errors"; then
    report "${description}" "expected no stdout and stderr matching ${check}" "$(cat "${WORK}/errors")" "${output}"
  else
    report "${description}"
  fi
}

run_resolver_cases() {
  local pending
  pending="$(jq -c '(.routing.envs[1].targets[] | select(.primary == false)) |=
    (.ready = false | .project_id = "" | .location = "" | .dns_endpoint = "")' "${CONFIG}")"
  assert_resolution "three targets, primary first and secondaries in declared order" 0 \
    '.env == "prod" and .multi and ([.targets[].name] == ["example-west1", "example-west2", "example-west3"])
      and .targets[0] == {name:"example-west1",primary:true,project_id:"example-project",location:"europe-west1",
        namespace:"example-prod",dns_endpoint:"gke-example.europe-west1.gke.goog",use_dns_endpoint:true}
      and all(.targets[]; has("ready") | not)' \
    "${CONFIG}" "${MARKER}" main

  assert_resolution "two targets and a normalized tag" 0 \
    '.env == "prod" and .multi and ([.targets[].name] == ["example-west1", "example-west2"])' \
    "$(jq -c '.routing.envs[1].targets |= .[:2]' "${CONFIG}")" "$(cat "${MARKER}")" '' v2

  assert_resolution "one target in a multi-target project reports multi=false" 0 \
    '.env == "dev" and (.multi == false) and (.targets | length == 1)' \
    "${CONFIG}" "${MARKER}" feature/one

  assert_resolution "an all-single-target project can retain its v1 file" 0 \
    '.env == "dev" and (.multi == false) and (.targets | length == 1)' \
    "$(jq -c 'del(.routing.envs[1])' "${CONFIG}")" "${ROOT_DIR}/test/cluster-resolver/fixtures/basic.yaml" feature/one

  assert_resolution "an unclaimed tag uses the default without matching a same-named branch" 0 \
    '.env == "fallback" and (.multi == false)' "${CONFIG}" "${MARKER}" '' main

  assert_resolution "an unclaimed tag with no default skips" 3 'claimed by no environment' \
    "$(jq -c 'del(.routing.envs[2])' "${CONFIG}")" "${MARKER}" '' unexpected

  assert_resolution "a merge request without branch or tag does not use the default" 3 'no branch or tag' \
    "${CONFIG}" "${MARKER}" ''

  assert_resolution "a tie between explicit claims fails" 1 'equal rank' \
    "$(jq -c '.routing.envs[0].refs += ["main"]' "${CONFIG}")" "${MARKER}" main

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

  assert_resolution "the winning unready environment names all unready targets and blocks fallback" 1 \
    "Environment 'prod' has unready targets: example-west2, example-west3" \
    "${pending}" "${MARKER}" main

  assert_resolution "an unready sibling environment does not block the matched environment" 0 '.env == "dev"' \
    "${pending}" "${MARKER}" feature/one

  assert_resolution "a ready DNS target requires an endpoint" 1 'schema|valid targets' \
    "$(jq -c '.routing.envs[1].targets[0].dns_endpoint = ""' "${CONFIG}")" "${MARKER}" main

  assert_resolution "readiness must be a boolean" 1 'schema|valid targets' \
    "$(jq -c '.routing.envs[1].targets[0].ready = "true"' "${CONFIG}")" "${MARKER}" main

  assert_resolution "unknown routing version fails" 1 'Unsupported or missing routing version' \
    "$(jq -c '.routing.version = 9' "${CONFIG}")" "${MARKER}" main

  assert_resolution "digest mismatch fails before version validation or ref resolution" 1 'digest does not match' \
    "$(jq -c '.routing.version = 9' "${CONFIG}")" "${WORK}/stale-marker" ''

  assert_resolution "a marker missing its digest fails" 1 'digest does not match' \
    "${CONFIG}" $'version: 2\nsource: SPARK_GEN_CONFIG_JSON' main

  assert_resolution "a multi-target project requires the marker even for a single-target ref" 1 'requires a matching.*marker' \
    "${CONFIG}" '' feature/one

  assert_resolution "no routing allows the legacy path without a marker" 4 'No routing v2 section' \
    '{"k8s":{}}' "${ROOT_DIR}/test/cluster-resolver/fixtures/basic.yaml" main

  assert_resolution "no routing fails closed with a marker" 1 'marker requires a matching routing section' \
    '{"k8s":{}}' "${MARKER}" main

  assert_resolution "an unset generator variable fails closed with a marker" 1 'marker requires a matching routing section' \
    '' "${MARKER}" main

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
done
export PATH="${WORK}:${PATH}"

assert_no_kube() {
  local description="${1}" expected="${2}" diagnostic="${3}"
  shift 3
  local output rc
  : >"${ROUTING_TEST_CALLS}"
  output="$("$@" 2>"${WORK}/errors")"
  rc=$?
  if [ "${rc}" -eq "${expected}" ] && [ -z "${output}" ] && [ ! -s "${ROUTING_TEST_CALLS}" ] &&
    { if [ -n "${diagnostic}" ]; then grep -Eq -- "${diagnostic}" "${WORK}/errors"; else [ ! -s "${WORK}/errors" ]; fi; }; then
    report "${description}"
  else
    report "${description}" "exit ${rc}, expected ${expected}" "${output}" "$(cat "${WORK}/errors" "${ROUTING_TEST_CALLS}")"
  fi
}

printf '\nLegacy marker guards\n'
assert_no_kube "resolve-cluster emits nothing and returns 5 for a marker" 5 '' \
  env SPARK_K8S_CONFIG="${MARKER}" CI_COMMIT_BRANCH=main "${SCRIPTS}/resolve-cluster"

TEMPLATE="${ROOT_DIR}/templates/functions/spark-k8s-cluster-resolver.yml"
setup_body="$(yq4 '.[".spark-k8s-cluster-resolver"].before_script[0]' "${TEMPLATE}" |
  sed "s|/scripts/resolve-cluster|${SCRIPTS}/resolve-cluster|g")"
require_body="$(yq4 '.[".spark-k8s-require-cluster"].script[0]' "${TEMPLATE}")"
kubeconfig_body="$(yq4 '.[".gke-kubeconfig"].before_script[]' "${ROOT_DIR}/templates/functions/gke-kubeconfig.yml")"

: >"${ROUTING_TEST_CALLS}"
# shellcheck disable=SC2016
if setup_output="$(SPARK_K8S_CONFIG="${MARKER}" K8S_CLUSTER_NAME=example-old GCP_PROJECT_ID=example-project \
  sh -ec "${setup_body}"'
    test "$SPARK_K8S_CLUSTER_RESOLVED" = marker
    test -z "${K8S_CLUSTER_NAME:-}${GCP_PROJECT_ID:-}"
  ' 2>&1)" && [ ! -s "${ROUTING_TEST_CALLS}" ]; then
  report "shared POSIX setup clears stale cluster values and continues with marker state"
else
  report "shared POSIX setup" "${setup_output}" "$(cat "${ROUTING_TEST_CALLS}")"
fi

assert_no_kube "the shared legacy guard refuses marker state" 1 'Routing v2 marker' \
  env SPARK_K8S_CLUSTER_RESOLVED=marker sh -ec "${require_body}"$'\nhelm upgrade --install example'
for entry in deploy helm-init destroy kubectl; do
  assert_no_kube "${entry} refuses marker state before any Kubernetes command" 1 'Routing v2 marker' \
    env SPARK_K8S_CLUSTER_RESOLVED=marker SPARK_K8S_CONFIG='' bash "${SCRIPTS}/${entry}"
  assert_no_kube "${entry} also detects a marker when shared setup was bypassed" 1 'Routing v2 marker' \
    env SPARK_K8S_CLUSTER_RESOLVED='' SPARK_K8S_CONFIG="${MARKER}" bash "${SCRIPTS}/${entry}"
done

: >"${ROUTING_TEST_CALLS}"
if setup_output="$(SPARK_K8S_CLUSTER_RESOLVED=marker K8S_CLUSTER_NAME=example-old bash -ec "${kubeconfig_body}" 2>&1)" &&
  [ ! -s "${ROUTING_TEST_CALLS}" ]; then
  report "shared GKE setup skips marker state with stale cluster variables"
else
  report "shared GKE setup" "${setup_output}" "$(cat "${ROUTING_TEST_CALLS}")"
fi

for job in stop-environment rollback-release; do
  first_reference="$(yq4 '.[keys[0]].script[0] | join(".")' "${ROOT_DIR}/templates/jobs/${job}.yml")"
  if [ "${first_reference}" = '.spark-k8s-require-cluster.script' ]; then
    report "${job} runs the marker guard before its Helm commands"
  else
    report "${job}" "unexpected first script step: ${first_reference}"
  fi
done

printf '\nTarget kubeconfig\n'
TARGET="$(jq -c '.routing.envs[1].targets[1] | del(.ready)' "${CONFIG}")"
TARGET_PATH="${WORK}/target config"
INHERITED="${WORK}/original config"
printf 'original\n' >"${INHERITED}"

assert_no_kube "missing arguments fail" 1 'Usage:' "${SCRIPTS}/target-kubeconfig"
assert_no_kube "an extra argument fails" 1 'Usage:' "${SCRIPTS}/target-kubeconfig" "${TARGET}" "${TARGET_PATH}" extra
assert_no_kube "invalid JSON fails" 1 'Expected one target JSON' "${SCRIPTS}/target-kubeconfig" '{' "${TARGET_PATH}"
assert_no_kube "two targets in the argument fail" 1 'Expected one target JSON' \
  "${SCRIPTS}/target-kubeconfig" "${TARGET} ${TARGET}" "${TARGET_PATH}"
assert_no_kube "a missing namespace fails" 1 'Expected one target JSON' \
  "${SCRIPTS}/target-kubeconfig" "$(jq -c 'del(.namespace)' <<<"${TARGET}")" "${TARGET_PATH}"
assert_no_kube "a non-boolean endpoint flag fails" 1 'Expected one target JSON' \
  "${SCRIPTS}/target-kubeconfig" "$(jq -c '.use_dns_endpoint = "true"' <<<"${TARGET}")" "${TARGET_PATH}"
assert_no_kube "a DNS target without its endpoint fails" 1 'Expected one target JSON' \
  "${SCRIPTS}/target-kubeconfig" "$(jq -c '.dns_endpoint = ""' <<<"${TARGET}")" "${TARGET_PATH}"
assert_no_kube "the default kubeconfig path is rejected" 1 'default kubeconfig' \
  env HOME="${WORK}" "${SCRIPTS}/target-kubeconfig" "${TARGET}" "${WORK}/.kube/config"
assert_no_kube "an inherited path is rejected even in a list" 1 'inherited KUBECONFIG' \
  env KUBECONFIG="${WORK}/other:${INHERITED}" "${SCRIPTS}/target-kubeconfig" "${TARGET}" "${INHERITED}"
assert_no_kube "a missing destination directory fails" 1 'directory must exist' \
  "${SCRIPTS}/target-kubeconfig" "${TARGET}" "${WORK}/missing/config"

for mode in dns ip; do
  target_json="${TARGET}"
  expected_dns=' --dns-endpoint'
  if [ "${mode}" = ip ]; then
    target_json="$(jq -c '.use_dns_endpoint = false | .dns_endpoint = ""' <<<"${TARGET}")"
    expected_dns=''
  fi
  printf 'stale\n' >"${TARGET_PATH}"
  : >"${ROUTING_TEST_CALLS}"
  if KUBECONFIG="${INHERITED}" ROUTING_TEST_FAILURE='' "${SCRIPTS}/target-kubeconfig" "${target_json}" "${TARGET_PATH}" \
    2>"${WORK}/errors" && [ "$(cat "${INHERITED}")" = original ] &&
    [ "$(stat -c '%a' "${TARGET_PATH}")" = 600 ] &&
    grep -qxF "gcloud container clusters get-credentials example-west1 --project example-project --location europe-west1${expected_dns}" "${ROUTING_TEST_CALLS}" &&
    grep -qxF "kubectl get serviceaccount default --namespace=example-prod" "${ROUTING_TEST_CALLS}" &&
    grep -qxF "kubectl auth can-i get pods --namespace=example-prod" "${ROUTING_TEST_CALLS}" &&
    grep -qxF "namespace: example-prod" "${TARGET_PATH}"; then
    report "writes a fresh namespace-scoped ${mode} kubeconfig using an isolated path"
  else
    report "${mode} kubeconfig" "$(cat "${WORK}/errors" "${ROUTING_TEST_CALLS}")"
  fi
done

for failure in credentials current-context cluster dns namespace auth set-context; do
  printf 'previous\n' >"${TARGET_PATH}"
  if KUBECONFIG="${INHERITED}" ROUTING_TEST_FAILURE="${failure}" \
    "${SCRIPTS}/target-kubeconfig" "${TARGET}" "${TARGET_PATH}" 2>"${WORK}/errors"; then
    report "${failure} failure" "expected non-zero"
  elif [ ! -s "${WORK}/errors" ] || [ "$(cat "${TARGET_PATH}")" != previous ] ||
    [ "$(cat "${INHERITED}")" != original ] || compgen -G "${TARGET_PATH}.*" >/dev/null; then
    report "${failure} failure" "expected a diagnostic and no changes to either file or temporary files"
  else
    report "${failure} failure preserves existing configuration"
  fi
done

printf '\n%s passed, %s failed\n' "${PASSED}" "${FAILED}"
[ "${FAILED}" -eq 0 ]
