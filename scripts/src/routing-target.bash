#!/usr/bin/env bash

# yq4 predicate shared by the routing document and the standalone kubeconfig input.
# The identifiers also become command arguments and part of the GKE context name.
# shellcheck disable=SC2016,SC2034
ROUTING_TARGET_CONNECTION='
  (.ready == false) as $pending |
  (tag == "!!map" and
  (.name | (tag == "!!str" and test("^[a-z][a-z0-9-]{0,62}$"))) and
  (.project_id | (tag == "!!str" and (test("^[a-z][a-z0-9-]{4,28}[a-z0-9]$") or ($pending and . == "")))) and
  (.location | (tag == "!!str" and (test("^[a-z][a-z0-9-]*$") or ($pending and . == "")))) and
  (.namespace | (tag == "!!str" and test("^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$"))) and
  (.use_dns_endpoint | tag == "!!bool") and
  (.dns_endpoint | (tag == "!!str" and test("^([a-zA-Z0-9][a-zA-Z0-9.-]*)?$"))) and
  ($pending or (.use_dns_endpoint | not) or .dns_endpoint != ""))
'
