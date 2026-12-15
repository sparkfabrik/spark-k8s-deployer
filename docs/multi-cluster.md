# Deploying to several clusters

Shared setup configures access automatically when the current environment has one
ready cluster. For an environment with several clusters, set `SPARK_K8S_TARGET` on
each deploy job. The application controls the order with `needs`.

```yaml
.deploy:
  script:
    - !reference [.spark-k8s-require-cluster, script]
    - helm upgrade --install myapp ./chart -n "$KUBE_NAMESPACE"

deploy-west1:
  extends: .deploy
  variables: { SPARK_K8S_TARGET: example-west1 }

deploy-west4:
  extends: .deploy
  needs: [deploy-west1] # The application chooses to deploy to the primary first.
  variables: { SPARK_K8S_TARGET: example-west4 }
```

Use the shared CI setup and a deployer image that supports routing v2. With a
v1 publication, `SPARK_K8S_TARGET` is optional and must match the cluster
resolved for the ref.

## Switch clusters in one job

With routing v2 and an authenticated `gcloud`, call `use-target` before each
operation. The command creates a fresh kubeconfig and exports its path and
`KUBE_NAMESPACE` into the job shell when you evaluate its output. On failure it
prints `exit 1` to stdout, so `eval "$(/scripts/use-target "$name")"` also fails.

```bash
targets=$(/scripts/list-targets --json) || exit "$?"
names=$(printf '%s\n' "$targets" | jq -r '.targets[].name') || exit "$?"
for name in $names; do
  target_env=$(/scripts/use-target "$name") || exit "$?"
  eval "$target_env"
  helm upgrade --install myapp ./chart -n "$KUBE_NAMESPACE" || exit "$?"
done
```

The loop follows the list's primary-first order and stops at the first error.
Set `SPARK_K8S_DEFER_KUBECONFIG` to `"1"` to skip automatic kubeconfig setup
in a job that uses `use-target`.

## List clusters and diagnose errors

Run `/scripts/list-targets` to see each cluster's name, readiness, and namespace.
The list marks the primary as `(primary)` and shows it first, followed by the
other clusters in configured order. Pass `--json` for scripts. If any cluster is
unready, the command prints the list and exits `1`. A named ready cluster
can still be used.

### No cluster selected

Shared setup prints this message and continues.

```text
Environment 'prod' runs on 2 clusters: example-west1 (primary), example-west4.
This job selects none, so no cluster is configured. Build and test steps continue.
To deploy, set SPARK_K8S_TARGET to one of these clusters in the deploy job.
```

When the sole cluster is unready, build and test steps also continue in this
state. In an environment with multiple clusters, explicitly selecting an unready
cluster fails setup. `use-target` always rejects an unready cluster.

Shared setup replaces any inherited `KUBECONFIG` with a file whose server URL is
invalid and unsets `KUBERNETES_SERVICE_HOST` and `KUBERNETES_SERVICE_PORT`.
Bare `kubectl` and `helm` commands that contact Kubernetes fail. The
`prepare-namespace`, `create-ns-and-developer-role-bindings` and `helm-init`
helpers also fail. Evaluating a successful `use-target` restores access.

Cluster-dependent jobs using the shared guard get this diagnostic.

```text
This job needs a cluster, but environment 'prod' runs on 2 clusters and none is selected.
Set SPARK_K8S_TARGET to one of: example-west1 (primary), example-west4.
See https://github.com/sparkfabrik/spark-k8s-deployer/blob/master/docs/multi-cluster.md
```

If the guard lacks the environment or cluster list, it asks you to run shared
setup with a compatible deployer image and set `SPARK_K8S_TARGET`.

### Unknown cluster

```text
Cluster 'example-east1' is not part of environment 'prod'.
Set SPARK_K8S_TARGET to one of: example-west1 (primary), example-west4.
```

For `use-target`, pass one of the listed names as the argument. With a v1
publication, set `SPARK_K8S_TARGET` to the resolved cluster name.

### Unready cluster

```text
Cluster 'example-west4' of environment 'prod' is not ready yet.
Retry once it is published as ready, or deploy to another cluster: example-west1 (primary).
```

If every cluster is unready, the message ends with
`No cluster of this environment is ready yet.`

### Other errors

- **Invalid publication or failed access check (exit `1`).** The command
  reports the problem with the routing, credentials, context, or namespace.
  A schema version 4 publication requires its matching marker. Job images
  without `yq4` or `jq` skip this check, as they skip cluster resolution.
  Without `yq4`,
  marker-like input that mentions `SPARK_GEN_CONFIG_JSON` and cannot be
  recognized as a marker fails the job.
- **Unclaimed ref (exit `3`).** The branch or tag does not resolve to an
  environment, or the pipeline has neither a branch nor a tag.
- **Routing unavailable (exit `4`).** The commands require a routing v2
  publication. Single-cluster v1 jobs can use shared setup.
