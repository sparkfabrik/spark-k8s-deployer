#!/usr/bin/env bash

routing_read_json() {
  local config="${1}"
  local query='[.] | select(length == 1) | .[0] | select(tag == "!!map") | pick(["schema_version", "routing"])'

  if [ -f "${config}" ]; then
    yq4 ea -e -p=json -o=json -I=0 "${query}" -- "${config}"
  else
    printf '%s\n' "${config}" | yq4 ea -e -p=json -o=json -I=0 "${query}" -
  fi
}

routing_marker_digest() {
  local config="${1}"
  local query='
    [.] | select(length == 1) | .[0] |
    select(tag == "!!map" and (keys | length) == 3 and
      (.version | tag) == "!!int" and .version == 2 and
      (.source | tag) == "!!str" and .source == "SPARK_GEN_CONFIG_JSON" and
      (.digest | tag) == "!!str") |
    .digest
  '

  if [ -f "${config}" ]; then
    yq4 ea -e -p=yaml -o=json -I=0 "${query}" -- "${config}"
  else
    printf '%s\n' "${config}" | yq4 ea -e -p=yaml -o=json -I=0 "${query}" -
  fi
}

routing_validate_schema() {
  local file="${1}"
  local schema="${DEPLOY_ROOT_DIR}/../schemas/routing-v2.schema.json"
  local output

  if ! command -v jv >/dev/null 2>&1; then
    _resolver_log "Routing v2 schema validation skipped: the jv command is not available."
    return 0
  fi
  if ! output="$(jv "${schema}" "${file}" 2>&1)"; then
    _resolver_log "The routing section does not match the routing v2 schema."
    _resolver_log "${output}"
    return 1
  fi
}

routing_check_envs() {
  local file="${1}"
  local duplicates invalid

  resolver_check_envs "${file}" || return 1
  duplicates="$(yq4 e '[.envs[].env] | group_by(.) | .[] | select(length > 1) | .[0]' "${file}")" || return 1
  if [ -n "${duplicates}" ]; then
    _resolver_log "Routing v2 declares duplicate environment names: ${duplicates}."
    return 1
  fi
  if ! yq4 e -e '[.envs[] | select(.default == true)] | length <= 1' "${file}" >/dev/null; then
    _resolver_log "Routing v2 allows at most one default environment."
    return 1
  fi

  invalid="$(yq4 e '
    .envs | to_entries | .[] |
    select((.value | (tag == "!!map" and
      (.env | (tag == "!!str" and test("^[^[:cntrl:]]+$"))) and
      ((has("default") | not) or (.default | tag) == "!!bool") and
      ([.refs[] | select((tag == "!!str" and test("^[^\\p{Cc}]+$")) | not)] | length == 0) and
      (.targets | (tag == "!!seq" and length >= 1 and length <= 3))
    )) | not) | .key
  ' "${file}")" || return 1
  if [ -n "${invalid}" ]; then
    _resolver_log "Routing v2 requires a valid name, refs list and one to three targets for every environment (invalid entries: ${invalid})."
    return 1
  fi

  invalid="$(yq4 e '
    .envs[] |
    select((.targets | (
      ([.[] | select(.primary == true)] | length == 1) and
      ([.[].name] | unique | length) == length and
      ([.[] | select((
        (.primary | tag == "!!bool") and (.ready | tag == "!!bool") and
        ('"${ROUTING_TARGET_CONNECTION}"')
      ) | not)] | length == 0)
    )) | not) | .env
  ' "${file}")" || return 1
  if [ -n "${invalid}" ]; then
    _resolver_log "Routing v2 requires valid targets with unique names and exactly one primary in each environment (invalid environments: ${invalid})."
    return 1
  fi

  resolver_check_patterns "${file}"
}

resolve_targets() {
  local document='{}' document_version="" has_routing routing digest marker_digest version
  local file multi_target_project ref kind default_index unready env

  if ! command -v yq4 >/dev/null 2>&1; then
    _resolver_log "The yq4 command is required to resolve routing v2."
    return 1
  fi

  if [ -n "${SPARK_GEN_CONFIG_JSON:-}" ]; then
    if ! document="$(routing_read_json "${SPARK_GEN_CONFIG_JSON}")"; then
      _resolver_log "SPARK_GEN_CONFIG_JSON must contain one JSON object."
      return 1
    fi
    document_version="$(yq4 e -p=json -o=yaml '.schema_version | select(tag == "!!int")' - <<<"${document}")" || return 1
    case "${document_version}" in
      2 | 3 | 4) ;;
      *)
        _resolver_log "Unsupported or missing SPARK_GEN_CONFIG_JSON schema_version. Expected 2, 3 or 4."
        return 1
        ;;
    esac
  fi

  has_routing="$(yq4 e -p=json -o=yaml 'has("routing")' - <<<"${document}")" || return 1
  if [ "${document_version}" = 4 ]; then
    if [ "${has_routing}" != true ] || [ -z "${SPARK_K8S_CONFIG:-}" ]; then
      _resolver_log "SPARK_GEN_CONFIG_JSON schema_version 4 requires routing and a matching SPARK_K8S_CONFIG marker."
      return 1
    fi
    if ! marker_digest="$(routing_marker_digest "${SPARK_K8S_CONFIG}" 2>/dev/null)"; then
      _resolver_log "SPARK_K8S_CONFIG must contain a single routing v2 marker with version, source and digest."
      return 1
    fi
  elif [ -n "${SPARK_K8S_CONFIG:-}" ] && resolver_has_marker_yaml "${SPARK_K8S_CONFIG}"; then
    _resolver_log "The routing v2 marker requires SPARK_GEN_CONFIG_JSON schema_version 4 and matching routing."
    return 1
  elif [ "$?" -ne 1 ]; then
    _resolver_log "Unable to check SPARK_K8S_CONFIG for a routing v2 marker."
    return 1
  fi

  if [ "${has_routing}" != true ]; then
    _resolver_log "No routing v2 section in SPARK_GEN_CONFIG_JSON."
    return 4
  fi
  # Encode JSON strings as YAML before passing them to the shared ref accessors.
  # YAML parsing of raw JSON can normalize control characters before validation.
  routing="$(yq4 e -p=json -o=yaml '.routing' - <<<"${document}")" || return 1
  if [ "${document_version}" = 4 ]; then
    digest="$(yq4 e -o=json -I=0 '.digest | select(tag == "!!str")' - <<<"${routing}")" || return 1
    if [ "${marker_digest}" != "${digest}" ]; then
      _resolver_log "The SPARK_K8S_CONFIG marker digest does not match the routing v2 digest."
      return 1
    fi
  fi

  version="$(yq4 e '.version | select(tag == "!!int")' - <<<"${routing}")" || return 1
  if [ "${version}" != 2 ]; then
    _resolver_log "Unsupported or missing routing version. Expected version 2."
    return 1
  fi
  if ! yq4 e -e '.digest | (tag == "!!str" and test("^sha256:[0-9a-fA-F]{64}$"))' - <<<"${routing}" >/dev/null; then
    _resolver_log "The routing v2 digest must be a SHA-256 publication ID."
    return 1
  fi

  resolver_config_file "${routing}" || return 1
  file="${RESOLVER_CONFIG_FILE}"
  routing_validate_schema "${file}" || return 1
  routing_check_envs "${file}" || return 1

  if [ "${document_version}" != 4 ]; then
    multi_target_project="$(yq4 e '[.envs[] | select((.targets | length) > 1)] | length > 0' "${file}")" || return 1
    if [ "${multi_target_project}" = true ]; then
      _resolver_log "Multi-target routing requires SPARK_GEN_CONFIG_JSON schema_version 4 and a matching SPARK_K8S_CONFIG marker."
      return 1
    fi
  fi

  ref="$(resolver_normalized_ref)"
  kind="$(resolver_ref_kind)"
  if [ -z "${ref}" ]; then
    _resolver_log "The pipeline has no branch or tag ref, no environment can be resolved."
    return 3
  fi

  default_index="$(yq4 e '.envs | to_entries | .[] | select(.value.default == true) | .key' "${file}")" || return 1
  resolver_select_env "${file}" "${ref}" "${kind}" "${default_index}" 2 || return $?

  unready="$(yq4 e ".envs[${RESOLVER_SELECTED}].targets | [.[] | select(.ready == false) | .name] | join(\", \")" "${file}")" || return 1
  if [ -n "${unready}" ]; then
    env="$(yq4 e ".envs[${RESOLVER_SELECTED}].env" "${file}")" || return 1
    _resolver_log "Environment '${env}' has unready targets: ${unready}."
    return 1
  fi

  yq4 e -o=json -I=0 "
    .envs[${RESOLVER_SELECTED}] |
    {\"env\": .env, \"multi\": (.targets | length > 1),
      \"targets\": (
        .targets | ([.[] | select(.primary)] + [.[] | select(.primary | not)]) |
        map(pick([\"name\", \"primary\", \"project_id\", \"location\", \"namespace\", \"dns_endpoint\", \"use_dns_endpoint\"]))
      )
    }
  " "${file}"
}
