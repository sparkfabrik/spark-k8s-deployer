# Deploying to several clusters

Shared setup configures access automatically when the current environment has one
cluster. For an environment with several clusters, set `SPARK_K8S_TARGET` on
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
`KUBE_NAMESPACE` into the job shell when you evaluate its output.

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

Run `/scripts/list-targets` for a readable list with each cluster's name,
primary flag, readiness, and namespace. Pass `--json` for scripts.

- **Missing target.** Build and test setup can continue. A cluster-dependent
  job must set `SPARK_K8S_TARGET` to one of the listed names or call
  `use-target` before accessing Kubernetes.
- **Unknown target or v1 mismatch.** Choose a cluster listed for the current
  environment. With v1, use the resolved cluster name.
- **Unready target.** Wait for the selected cluster to become ready.
  `list-targets` still prints the list and exits `1` when any listed target
  is unready. A named ready target can be used independently.
- **Invalid publication or failed access check (exit `1`).** The command
  reports the problem with the routing, credentials, context, or namespace.
- **Unclaimed ref (exit `3`).** The branch or tag does not resolve to an
  environment, or the pipeline has neither a branch nor a tag.
- **Routing unavailable (exit `4`).** The commands require a routing v2
  publication. Single-cluster v1 jobs can use shared setup.
