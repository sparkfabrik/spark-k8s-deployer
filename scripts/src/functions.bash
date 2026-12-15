#!/usr/bin/env bash

# This file contains only functions.
# Nothing should be executed nor defined here.
# Including this file in a script will make all functions available
# but will not change the environment.

print-banner() {
  if [ -n "${1:-}" ]; then
    echo "----- ${1} -----"
  fi
}

print_job_info() {
  print-banner "JOB INFO"
  local PAD_LEN VAR_NAME
  PAD_LEN=${PAD_LEN:-40}
  for VAR_NAME in "HOSTNAME" "CI_JOB_NAME" "CI_JOB_NAME_SLUG" \
    "CI_COMMIT_AUTHOR" "CI_RUNNER_EXECUTABLE_ARCH" \
    "CI_RUNNER_DESCRIPTION"; do
    printf "%-${PAD_LEN}s \e[1m%s\e[0m\n" "${VAR_NAME}:" "${!VAR_NAME}"
  done

  print-banner "END JOB INFO"
}

print_debug_sleep_help() {
  print-banner "DEBUG SLEEP HELP"
  echo "If DEBUG_JOB_SLEEP is 1 and CI_JOB_NAME_SLUG matches DEBUG_JOB_SLEEP_JOB_NAME, the job will sleep for the specified duration."
  echo "To activate it, you can set the variables as follows:"
  echo "DEBUG_JOB_SLEEP=1 DEBUG_JOB_SLEEP_JOB_NAME=${CI_JOB_NAME_SLUG} DEBUG_JOB_SLEEP_DURATION=3600"
  print-banner "END DEBUG SLEEP HELP"
}

require_legacy_cluster() {
  local publication_status=0
  (
    # A custom before_script may have skipped shared cluster resolution.
    # shellcheck source=scripts/src/cluster-resolver.bash
    source "${BASH_SOURCE[0]%/*}/cluster-resolver.bash"
    resolver_check_publication
  ) || publication_status=$?
  if [ "${publication_status}" -ne 0 ] && [ "${publication_status}" -ne 1 ]; then
    printf '%s\n' "Unable to check SPARK_K8S_CONFIG for a routing v2 marker." >&2
    return 1
  fi

  if [ "${SPARK_K8S_ROUTING_V2_CHECKED:-}" = 1 ]; then
    if [ "${SPARK_K8S_CLUSTER_RESOLVED:-}" != 1 ]; then
      printf '%s\n' "No cluster owns the current ref." >&2
      return 1
    fi
    if [ "${SPARK_K8S_KUBECONFIG_READY:-}" != 1 ]; then
      printf '%s\n' "No kubeconfig was set up for the routing v2 target. Run .gke-kubeconfig or use-target before accessing Kubernetes." >&2
      return 1
    fi
    return 0
  fi

  if [ "${SPARK_K8S_CLUSTER_RESOLVED:-}" = marker ] || [ "${publication_status}" -eq 0 ]; then
    if [ -n "${SPARK_K8S_ROUTING_ENV:-}" ] && [ -n "${SPARK_K8S_AVAILABLE_TARGETS:-}" ]; then
      local primary count
      primary="${SPARK_K8S_AVAILABLE_TARGETS%%,*}"
      count="$(awk -F, '{print NF}' <<<"${SPARK_K8S_AVAILABLE_TARGETS}")"
      if [ "${count}" -eq 1 ]; then
        printf "This job needs a cluster, but the only cluster '%s' in environment '%s' is not ready yet.\n" \
          "${primary}" "${SPARK_K8S_ROUTING_ENV}" >&2
      else
        printf "This job needs a cluster, but environment '%s' runs on %s clusters and none is selected.\n" \
          "${SPARK_K8S_ROUTING_ENV}" "${count}" >&2
        printf 'Set SPARK_K8S_TARGET to one of: %s (primary)%s.\n' \
          "${primary}" "${SPARK_K8S_AVAILABLE_TARGETS#"${primary}"}" >&2
      fi
    else
      printf '%s\n' "This job needs a cluster, but none is selected." \
        "Run shared cluster setup with a compatible deployer image and set SPARK_K8S_TARGET to the cluster name." >&2
    fi
    printf '%s\n' "See https://github.com/sparkfabrik/spark-k8s-deployer/blob/master/docs/multi-cluster.md" >&2
    return 1
  fi
}

create_kubeconfig() {
  print-banner "CREATING KUBECONFIG"
  local KUBE_CONTEXT_NAME="${CI_ENVIRONMENT_SLUG}"
  KUBECONFIG="$(pwd)/kubeconfig"
  export KUBECONFIG
  export KUBE_CLUSTER_OPTIONS=
  if [[ -n "${KUBE_CA_PEM}" ]]; then
    echo "Using KUBE_CA_PEM..."
    echo "${KUBE_CA_PEM}" >"$(pwd)/kube.ca.pem"
    KUBE_CLUSTER_OPTIONS="--certificate-authority=$(pwd)/kube.ca.pem"
    export KUBE_CLUSTER_OPTIONS
  fi
  kubectl config set-cluster "${KUBE_CONTEXT_NAME}" --server="${KUBE_URL}" \
    "${KUBE_CLUSTER_OPTIONS}"
  kubectl config set-credentials "${KUBE_CONTEXT_NAME}" --token="${KUBE_TOKEN}" \
    "${KUBE_CLUSTER_OPTIONS}"
  kubectl config set-context "${KUBE_CONTEXT_NAME}" \
    --cluster="${KUBE_CONTEXT_NAME}" --user="${KUBE_CONTEXT_NAME}" \
    --namespace="${KUBE_NAMESPACE}"
  kubectl config use-context "${KUBE_CONTEXT_NAME}"
  print-banner "END CREATING KUBECONFIG"
}

ensure_deploy_variables() {
  local LEGACY_DEPLOY_VARIABLES VAR_NAME
  LEGACY_DEPLOY_VARIABLES=("KUBE_NAMESPACE" "KUBE_URL" "KUBE_TOKEN" "CI_ENVIRONMENT_SLUG" "CI_ENVIRONMENT_URL")
  for VAR_NAME in "${LEGACY_DEPLOY_VARIABLES[@]}"; do
    if [[ -z "${!VAR_NAME}" ]]; then
      echo "Missing ${VAR_NAME}."
      exit 1
    fi
  done
}

ping_kube() {
  if kubectl version >/dev/null; then
    echo "Kubernetes is online!"
    echo ""
  else
    echo "Cannot connect to Kubernetes."
    return 1
  fi
}

prepare-namespace() {
  if [ "${SPARK_K8S_CLUSTER_RESOLVED:-}" = marker ]; then
    require_legacy_cluster || return 1
  fi
  if [ -z "${KUBE_NAMESPACE}" ]; then
    echo "KUBE_NAMESPACE is missing."
    exit 1
  fi
  echo "Current KUBE_NAMESPACE=${KUBE_NAMESPACE}"
  # An identity scoped to an existing namespace may read it but not create
  # namespaces, so only try to create it when it cannot be read.
  if kubectl get ns "$KUBE_NAMESPACE" >/dev/null 2>&1; then
    echo "Namespace ${KUBE_NAMESPACE} already exists."
  else
    kubectl create ns "$KUBE_NAMESPACE" || true
  fi
}

# Run a kubectl command on a team RoleBinding and tolerate only an RBAC refusal.
# Arguments: binding name, what to do with it (apply or delete), the text to
# send on stdin, then the command and its arguments.
# Kubernetes refuses a binding when the deploy identity is not allowed to manage
# RoleBindings, or does not hold the permissions of the bound ClusterRole. That
# refusal prints a warning and returns 0, because team access must then be
# managed outside the deploy job. Any other failure (a malformed manifest, an
# admission webhook, an expired token) prints the error and fails as before.
run-team-role-binding-kubectl() {
  local RB_NAME="${1}" ACTION="${2}" STDIN="${3}" ERR STATUS
  shift 3
  # Keep stdout on the job log and capture stderr only.
  if { ERR=$(printf '%s\n' "${STDIN}" | "$@" 2>&1 1>&3 3>&-); } 3>&1; then
    # A successful command can still print warnings: keep them in the job log.
    if [ -n "${ERR}" ]; then echo "${ERR}" >&2; fi
    return 0
  else
    STATUS=$?
  fi
  echo "${ERR}" >&2
  if grep -qE 'is forbidden: [Uu]ser .*( cannot | is attempting to grant RBAC permissions not currently held)' <<<"${ERR}"; then
    echo "Warning: Kubernetes refused to ${ACTION} RoleBinding ${RB_NAME} in namespace ${KUBE_NAMESPACE} for lack of RBAC permissions." >&2
    echo "Warning: manage team access another way; the deploy continues." >&2
    return 0
  fi
  echo "Error: could not ${ACTION} RoleBinding ${RB_NAME} in namespace ${KUBE_NAMESPACE}." >&2
  return "${STATUS}"
}

# Apply one team RoleBinding, or delete it when it has no subjects, so emptying
# the subject lists still revokes access.
# Arguments: binding role (viewer or developer), manifest, number of subjects.
apply-team-role-binding() {
  local PROJECT_ROLE="${1}" RB="${2}" SUBJECTS_COUNT="${3}"
  local RB_NAME="project-${CI_PROJECT_ID}-${PROJECT_ROLE}-binding"
  if [ "${SUBJECTS_COUNT}" -eq 0 ]; then
    echo "No ${PROJECT_ROLE} users or groups configured: removing RoleBinding ${RB_NAME} if it exists."
    run-team-role-binding-kubectl "${RB_NAME}" delete "" \
      kubectl delete rolebinding "${RB_NAME}" -n "${KUBE_NAMESPACE}" --ignore-not-found
    return
  fi
  echo "$RB"
  run-team-role-binding-kubectl "${RB_NAME}" apply "${RB}" kubectl apply -f -
}

create-ns-and-developer-role-bindings() {
  prepare-namespace || return $?
  if [ -z "${CI_COMMIT_REF_SLUG}" ]; then
    echo "CI_COMMIT_REF_SLUG is missing."
    exit 1
  fi
  ALLOWED_PATTERN=${ALLOWED_PATTERN_OVERRIDE:-'^(dev|develop|(review-.*))$'}
  if ! [[ ${CI_COMMIT_REF_SLUG} =~ $ALLOWED_PATTERN ]]; then
    echo "Not in Dev/Review branch: not handling team access via RBAC"
    echo "Used pattern is: ${ALLOWED_PATTERN}"
    return 0
  fi
  if [ -z "${CI_PROJECT_ID}" ]; then
    echo "CI_PROJECT_ID is missing."
    exit 1
  fi
  VIEWER_RB=$(PROJECT_ROLE=viewer envsubst <"$DEPLOY_ROOT_DIR/templates/rbac/rolebinding.yaml")
  DEVELOPER_RB=$(PROJECT_ROLE=developer envsubst <"$DEPLOY_ROOT_DIR/templates/rbac/rolebinding.yaml")
  IFS=',' read -r -a VIEWER_U <<<"${DEV_VIEWER_USERS}"
  IFS=',' read -r -a VIEWER_G <<<"${DEV_VIEWER_GROUPS}"
  IFS=',' read -r -a DEVELOPER_U <<<"${DEV_DEVELOPER_USERS}"
  IFS=',' read -r -a DEVELOPER_G <<<"${DEV_DEVELOPER_GROUPS}"
  for SUBJECT in "${VIEWER_U[@]}"; do
    VIEWER_RB+=$'\n'$(SUBJECT_TYPE=User SUBJECT_NAME=${SUBJECT} envsubst <"$DEPLOY_ROOT_DIR/templates/rbac/rolebinding-subject.yaml")
  done
  for SUBJECT in "${VIEWER_G[@]}"; do
    VIEWER_RB+=$'\n'$(SUBJECT_TYPE="Group" SUBJECT_NAME="${SUBJECT}" envsubst <"$DEPLOY_ROOT_DIR/templates/rbac/rolebinding-subject.yaml")
  done
  for SUBJECT in "${DEVELOPER_U[@]}"; do
    DEVELOPER_RB+=$'\n'$(SUBJECT_TYPE=User SUBJECT_NAME=${SUBJECT} envsubst <"$DEPLOY_ROOT_DIR/templates/rbac/rolebinding-subject.yaml")
  done
  for SUBJECT in "${DEVELOPER_G[@]}"; do
    DEVELOPER_RB+=$'\n'$(SUBJECT_TYPE="Group" SUBJECT_NAME="${SUBJECT}" envsubst <"$DEPLOY_ROOT_DIR/templates/rbac/rolebinding-subject.yaml")
  done
  apply-team-role-binding viewer "$VIEWER_RB" $((${#VIEWER_U[@]} + ${#VIEWER_G[@]}))
  apply-team-role-binding developer "$DEVELOPER_RB" $((${#DEVELOPER_U[@]} + ${#DEVELOPER_G[@]}))
}

helm-init() {
  if [ "${SPARK_K8S_CLUSTER_RESOLVED:-}" = marker ]; then
    require_legacy_cluster || return 1
  fi
  print-banner "HELM INIT"
  helm version
  helm repo add "stable" "https://charts.helm.sh/stable"
  helm repo add "sparkfabrik" "${SPARKFABRIK_CHART_REPO_URL:-https://storage.googleapis.com/spark-helm-charts}"
  helm repo update
  print-banner "HELM INIT"
}

_gitlab-agent-print-vars() {
  local PAD_LEN VAR_NAME
  PAD_LEN=${PAD_LEN:-40}
  printf "\e[1mConfigured Gitlab Agent related variables in order of precedence:\e[0m\n"
  for VAR_NAME in "KUBE_NAMESPACE" "SPARK_K8S_CONFIG" "DISABLE_GITLAB_AGENT" \
    "GITLAB_AGENT_PROJECT" "GITLAB_AGENT_ID" \
    "DEVELOP_GITLAB_AGENT_PROJECT" "DEVELOP_GITLAB_AGENT_ID" \
    "PRODUCTION_GITLAB_AGENT_PROJECT" "PRODUCTION_GITLAB_AGENT_ID" \
    "NON_DEVELOP_BRANCHES_REGEX"; do
    # SPARK_K8S_CONFIG may hold the whole configuration inline, so only its presence is printed.
    if [ "${VAR_NAME}" = "SPARK_K8S_CONFIG" ]; then
      if [ -z "${SPARK_K8S_CONFIG:-}" ]; then
        printf "%-${PAD_LEN}s \e[1m%s\e[0m\n" "${VAR_NAME}:" "not set"
      elif [ -f "${SPARK_K8S_CONFIG}" ]; then
        printf "%-${PAD_LEN}s \e[1m%s\e[0m\n" "${VAR_NAME}:" "set (file)"
      else
        printf "%-${PAD_LEN}s \e[1m%s\e[0m\n" "${VAR_NAME}:" "set (inline)"
      fi
      continue
    fi
    printf "%-${PAD_LEN}s \e[1m%s\e[0m\n" "${VAR_NAME}:" "${!VAR_NAME}"
  done
}

_gitlab-agent-print-workflow() {
  # Flow description:
  # 0. SPARK_K8S_CONFIG (the cluster resolver owns the cluster choice)
  # 1. GITLAB_AGENT_PROJECT and GITLAB_AGENT_ID (no branch dependency)
  # 2. BRANCH = NON_DEVELOP_BRANCHES_REGEX ? DEVELOP_GITLAB_AGENT_PROJECT and DEVELOP_GITLAB_AGENT_ID : PRODUCTION_GITLAB_AGENT_PROJECT and PRODUCTION_GITLAB_AGENT_ID

  if [ -n "${SPARK_K8S_CONFIG:-}" ]; then
    echo "The deployment will not use the GitLab Agent because the cluster resolver is active (SPARK_K8S_CONFIG is set)."
  elif [ "${DISABLE_GITLAB_AGENT:-0}" = "1" ]; then
    echo "The deployment will not use the GitLab Agent because it is disabled by using the DISABLE_GITLAB_AGENT environment variable."
  elif [ -n "${GITLAB_AGENT_PROJECT:-}" ] && [ -n "${GITLAB_AGENT_ID:-}" ]; then
    echo "You have configured a specific GitLab Agent project and ID. It will be used for the deployment."
  elif echo "${CI_COMMIT_REF_SLUG}" | grep -qvE "^(${NON_DEVELOP_BRANCHES_REGEX})$"; then
    echo "Your branch '${CI_COMMIT_REF_SLUG}' does not match the '${NON_DEVELOP_BRANCHES_REGEX}' regex, it means that we handle it as a development branch."
    echo "The DEVELOP_GITLAB_AGENT_PROJECT and DEVELOP_GITLAB_AGENT_ID variables will be used, if they are present."
  elif echo "${CI_COMMIT_REF_SLUG}" | grep -qE "^(${NON_DEVELOP_BRANCHES_REGEX})$"; then
    echo "Your branch '${CI_COMMIT_REF_SLUG}' matches the '${NON_DEVELOP_BRANCHES_REGEX}' regex, it means that we handle it as a production branch."
    echo "The PRODUCTION_GITLAB_AGENT_PROJECT and PRODUCTION_GITLAB_AGENT_ID variables will be used, if present."
  elif [ "${CI_SERVER_VERSION_MAJOR}" -ge "17" ]; then
    echo "The GitLab Agent is not configured correctly. Please check the variables and the workflow."
  else
    echo "The GitLab Agent is not configured. We use the environment based cluster configuration."
  fi
}

_setup-gitlab-agent-kubernetes-context() {
  if [ "${1:-}" = "" ]; then
    echo "Missing the GitLab Agent host project name."
    exit 1
  fi
  if [ "${2:-}" = "" ]; then
    echo "Missing the GitLab Agent ID."
    exit 1
  fi

  echo "Switching Kubernetes context to use the context provided by the GitLab Agent."
  echo "The used GitLab Agent ID is: ${2}"

  kubectl config use-context "${1}:${2}"

  echo "Setting the namespace to: ${KUBE_NAMESPACE:-default}"
  kubectl config set-context --current --namespace="${KUBE_NAMESPACE:-default}"
}

setup-gitlab-agent() {
  print-banner "SETUP GITLAB AGENT"
  _gitlab-agent-print-vars
  _gitlab-agent-print-workflow
  print-banner "END SETUP GITLAB AGENT"

  # The resolver owns the cluster choice. Needed besides DISABLE_GITLAB_AGENT=1 because
  # scripts/helm-init calls this again for jobs that override the whole before_script.
  if [ "${SPARK_K8S_CLUSTER_RESOLVED:-}" = marker ] || [ -n "${SPARK_K8S_CONFIG:-}" ]; then
    return
  fi

  # If the GitLab Agent is disabled, return early.
  if [ "${DISABLE_GITLAB_AGENT:-0}" = "1" ]; then
    return
  fi

  # If the GitLab Agent variables are configured to a specific project and ID, use them.
  if [ -n "${GITLAB_AGENT_PROJECT:-}" ] && [ -n "${GITLAB_AGENT_ID:-}" ]; then
    _setup-gitlab-agent-kubernetes-context "${GITLAB_AGENT_PROJECT}" "${GITLAB_AGENT_ID}"
    return
  fi

  # If the current branch is non-production and the development variables are set, use the develop GitLab Agent.
  # Please note the `-v` in the grep command that is used to invert the match.
  if echo "${CI_COMMIT_REF_SLUG}" | grep -qvE "^(${NON_DEVELOP_BRANCHES_REGEX})$"; then
    if [ -z "${DEVELOP_GITLAB_AGENT_PROJECT:-}" ] || [ -z "${DEVELOP_GITLAB_AGENT_ID:-}" ]; then
      return
    fi

    _setup-gitlab-agent-kubernetes-context "${DEVELOP_GITLAB_AGENT_PROJECT}" "${DEVELOP_GITLAB_AGENT_ID}"
    return
  fi

  # If the current branch is a production ones and the production variables are set, use the production GitLab Agent.
  if echo "${CI_COMMIT_REF_SLUG}" | grep -qE "^(${NON_DEVELOP_BRANCHES_REGEX})$"; then
    if [ -z "${PRODUCTION_GITLAB_AGENT_PROJECT:-}" ] || [ -z "${PRODUCTION_GITLAB_AGENT_ID:-}" ]; then
      return
    fi

    _setup-gitlab-agent-kubernetes-context "${PRODUCTION_GITLAB_AGENT_PROJECT}" "${PRODUCTION_GITLAB_AGENT_ID}"
    return
  fi
}
