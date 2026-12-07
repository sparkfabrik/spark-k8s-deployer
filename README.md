# Spark k8s deployer image

This images is intended to be used to build and deploy applications to a k8s cluster, from
within gitlab-ci.

This image includes:

- Docker client 20.10.7
- Docker-compose v2.23.1
- Google cloud sdk 422.0.0
- Helm 3.11.2 (helm3 binary)
- Deploy scripts on `scripts`
- Flux 0.26.2
- YQ4 4.14.2
- Stern 1.24.0
- AWS-cli 1.16.305
- Kubeconform v0.8.0

## Kubernetes Authentication

The deployer supports two authentication paths for cluster access.

### Legacy: token-based (KUBE_URL / KUBE_TOKEN)

Set the following CI/CD variables to use static token credentials:

| Variable         | Description                   |
| ---------------- | ----------------------------- |
| `KUBE_URL`       | Kubernetes API server URL     |
| `KUBE_TOKEN`     | Service account token         |
| `KUBE_CA_PEM`    | (Optional) CA certificate PEM |
| `KUBE_NAMESPACE` | Target namespace              |

### WIF + GKE (Workload Identity Federation)

When `ENABLE_GCP_WIF=1` and `K8S_CLUSTER_NAME` is set, the `.gke-kubeconfig` template
generates a namespace-scoped kubeconfig using WIF-authenticated gcloud credentials.
No static credentials are required.

This path is automatically activated when using the platform generator with a `wif` block
(see board#4348), which injects all required variables.

The `.gke-kubeconfig` template is self-contained and remotely includable independently
of the deployer image. It requires `.gcp-wif` to have run first (gcloud must be
authenticated before kubeconfig generation).

| Variable               | Description                                                                           |
| ---------------------- | ------------------------------------------------------------------------------------- |
| `ENABLE_GCP_WIF`       | Set to `"1"` to enable WIF authentication                                             |
| `K8S_CLUSTER_NAME`     | GKE cluster name                                                                      |
| `K8S_LOCATION`         | GKE cluster location (region or zone)                                                 |
| `GCP_PROJECT_ID`       | GCP project ID                                                                        |
| `KUBE_NAMESPACE`       | Target namespace (kubeconfig is scoped to this namespace)                             |
| `K8S_USE_DNS_ENDPOINT` | Set to `"1"` to pass `--dns-endpoint` (for private clusters with DNS endpoint access) |
| `WIF_*`                | WIF pool/provider/SA variables injected by the generator                              |

> **Note:** The resulting kubeconfig is namespace-scoped: `kubectl get pods` defaults to
> `$KUBE_NAMESPACE`. The `.gke-kubeconfig` step runs after `setup-gitlab-agent`, so the
> gcloud context always overrides the agent context when both are configured.

### GitLab Agent

The GitLab Agent path (`setup-gitlab-agent`) is also supported. Set `DISABLE_GITLAB_AGENT=1`
to skip agent setup. When WIF+GKE is configured, `.gke-kubeconfig` runs after the agent
setup and its context takes precedence.

### Multi-cluster: runtime ref-to-cluster resolution

A project can deploy to more than one cluster without naming any of them in its
pipeline. The target is picked at runtime from the git ref by
`.spark-k8s-cluster-resolver`, which then exports the variables
`.gke-kubeconfig` already consumes, so the kubeconfig step runs unchanged.

The routing document is injected as a CI/CD variable of type **File**,
`$SPARK_K8S_CONFIG`, and carries exactly one of two shapes: `envs`, one entry
per environment, resolved by how specific a pattern is, or `clusters`, one entry
per cluster with a default, resolved by list order. The environment shape is
what the platform generator emits for a project that declares environments; the
cluster shape is what every other project still receives, and it behaves exactly
as it always has.

#### The environment shape

```yaml
envs:
  - env: prod
    namespace: example-prod
    name: example-prod
    project_id: example-prod-project
    location: europe-west1
    refs: [main, "refs/tags/v*"]
    dns_endpoint: gke-....gke.goog
    use_dns_endpoint: true
  - env: dev
    namespace: example-dev
    name: example-dev
    project_id: example-dev-project
    location: europe-west1
    refs: ["**"]
  - env: sandbox
    namespace: example-sandbox
    name: example-dev
    project_id: example-dev-project
    location: europe-west1
    refs: []
```

| Key                | Required | Description                                                                                                                       |
| ------------------ | -------- | --------------------------------------------------------------------------------------------------------------------------------- |
| `env`              | yes      | Environment name, as the project declares it. Logged, never exported                                                              |
| `namespace`        | yes      | Kubernetes namespace of the environment, exported as `KUBE_NAMESPACE`                                                             |
| `name`             | yes      | GKE cluster name, exported as `K8S_CLUSTER_NAME`                                                                                  |
| `project_id`       | yes      | GCP project ID, exported as `GCP_PROJECT_ID`                                                                                      |
| `location`         | yes      | Cluster region or zone, exported as `K8S_LOCATION`                                                                                |
| `refs`             | yes      | List of ref patterns this environment claims. May be empty, which means it never deploys automatically                            |
| `dns_endpoint`     | no       | DNS endpoint of the control plane, exported as `SPARK_K8S_CLUSTER_DNS_ENDPOINT`                                                   |
| `use_dns_endpoint` | no       | Sets `K8S_USE_DNS_ENDPOINT`. Only `true` and `false` are accepted; when absent it is inferred from the presence of `dns_endpoint` |

There is no `default` key, and unknown keys are rejected. Two environments may
share a cluster; only the namespace has to differ.

**The most specific match wins, never the list order.** Every pattern of every
environment is tried against the ref and the strongest match decides:

1. A literal beats a glob, and a glob beats a regex.
2. Between two globs, the one with more literal characters wins. They are
   counted as written, the `refs/` prefix included and `*` and `?` excluded, so
   `release/1.*` scores 10 against the 8 of `release/*`, and `refs/tags/v*`
   scores 11 against the 1 of `v*`.
3. Still equal: fewer `**` wins, then fewer `*`.
4. Two literals, or two regexes, always rank equal.

Reordering the list therefore cannot change where a ref deploys. Two
environments matching at equal rank fail the job, naming both patterns: the
generator rejects a project that could produce one, by refusing the same pattern
in two environments and a regex in more than one.

A catch-all is the explicit `**`, which has no literal character and so ranks
below everything else. It matches branches only, so tags need their own
`refs/tags/**` entry. A ref no environment claims resolves nothing: the resolver
exits 3 and the job skips, the same path merge request pipelines take.

| Pipeline ref              | Resolved | Why                                                        |
| ------------------------- | -------- | ---------------------------------------------------------- |
| branch `main`             | prod     | literal                                                    |
| branch `release/1.9`      | lts      | `release/1.*` has more literal characters than `release/*` |
| branch `feature/login/ui` | dev      | only `**` claims it                                        |
| tag `v2.0.0`              | prod     | `refs/tags/v*`; a bare `**` matches branches only          |
| tag `release/2.3`         | nothing  | no pattern addresses that tag, the job skips               |

#### The cluster shape

```yaml
clusters:
  - name: example-dev
    project_id: example-dev-project
    location: europe-west1
    default: true
    refs: []
    dns_endpoint: gke-....gke.goog
  - name: example-prod
    project_id: example-prod-project
    location: europe-west1
    default: false
    refs: [main]
    dns_endpoint: gke-....gke.goog
    use_dns_endpoint: true
```

| Key                | Required | Description                                                                                                                       |
| ------------------ | -------- | --------------------------------------------------------------------------------------------------------------------------------- |
| `name`             | yes      | GKE cluster name, exported as `K8S_CLUSTER_NAME`                                                                                  |
| `project_id`       | yes      | GCP project ID, exported as `GCP_PROJECT_ID`                                                                                      |
| `location`         | yes      | Cluster region or zone, exported as `K8S_LOCATION`                                                                                |
| `default`          | yes      | Marks the cluster used when no pattern matches. Exactly one entry carries `true`                                                  |
| `refs`             | yes      | List of ref patterns this cluster owns, empty when it owns none                                                                   |
| `dns_endpoint`     | no       | DNS endpoint of the control plane, exported as `SPARK_K8S_CLUSTER_DNS_ENDPOINT`                                                   |
| `use_dns_endpoint` | no       | Sets `K8S_USE_DNS_ENDPOINT`. Only `true` and `false` are accepted; when absent it is inferred from the presence of `dns_endpoint` |

Every key above is required on **every** entry unless the table says otherwise,
and unknown keys are rejected. `name` and `project_id` are pattern-constrained,
to a DNS label and to a GCP project id respectively.

A top level `version` key is accepted and must be `1` when present, but the
generator no longer emits it: the format version lives in the schema `$id`, and
a document declares a version only once a second one exists. A document
declaring any other version is rejected.

`KUBE_NAMESPACE` is not part of the cluster shape and must still be provided by
the project. Only the environment shape exports it.

#### How a ref is matched

The ref is normalized before matching: `refs/tags/<tag>` when `CI_COMMIT_TAG` is
set, `refs/heads/<branch>` otherwise. `CI_COMMIT_REF_NAME` is never used, so a
tag named `main` cannot match a branch rule.

The `clusters` list is scanned **bottom-up** and the first entry with a matching
pattern wins, so the last declared match wins, gitignore style. There is no
specificity scoring. When nothing matches, the `default: true` entry is used.
The `envs` list is resolved by specificity instead, as described above; pattern
syntax is the same for both shapes.

Patterns are globs by default:

| Pattern        | Matches                                                                                       |
| -------------- | --------------------------------------------------------------------------------------------- |
| `main`         | the `main` branch, because a pattern without a leading `refs/` is prefixed with `refs/heads/` |
| `feature/*`    | `feature/login`, but not `feature/login/sso`: `*` does not cross a slash                      |
| `feature/**`   | `feature/login` and `feature/login/sso`: `**` crosses slashes                                 |
| `refs/tags/v*` | the tag `v1`, and no branch                                                                   |

Bracket expressions (`[abc]`) are not supported and match literally.

A pattern wrapped in slashes is a regular expression, following GitLab's own
convention. The PCRE shorthands `\d`, `\D`, `\w`, `\W`, `\s` and `\S` are
supported; any other backslash shorthand, and any `(?...)` group, fails the
resolution rather than silently matching nothing.

The regex form matches a different target than the glob form, and this asymmetry
is deliberate: a glob is prefixed with `refs/heads/` when it does not name a ref
namespace, while a user-written regex cannot be rewritten that way without
breaking unanchored patterns.

- A regex that does **not** mention `refs/` matches the **short branch name**,
  and only on branch pipelines. `/^release-\d+$/` matches the branch
  `release-12` and never a tag named `release-12`.
- A regex that **does** mention `refs/` matches the **normalized ref**.
  `/^refs\/tags\/v\d+$/` matches the tag `v3`. Mentioning means `refs/` at the
  start of the pattern or after a non-word character, so `/^prefs\/x$/` still
  matches the short branch name `prefs/x`.

#### Pipelines that resolve nothing

Merge request pipelines have neither `CI_COMMIT_TAG` nor `CI_COMMIT_BRANCH`, so
there is no ref to resolve and the default cluster is deliberately **not** used.
On the environment shape a ref no environment claims takes the same path, since
there is no default entry at all. In both cases the resolver exports nothing,
exits 3 and cluster-dependent jobs skip. Reference
`.spark-k8s-require-cluster` as the first line of such a job's `script`:

```yaml
deploy:
  stage: deploy
  script:
    - !reference [.spark-k8s-require-cluster, script]
    - helm upgrade --install ...
```

That guard belongs in the job, never in a global `before_script`: GitLab
concatenates `before_script` and `script` into one shell script, so an `exit 0`
in the global chain would end every job in the pipeline successfully without
running its script.

#### Schema validation

The cluster configuration is validated against
`schemas/cluster-config.schema.json` before it is parsed, and any violation
fails the job with the exact location of the problem:

```
The cluster configuration does not match /schemas/cluster-config.schema.json:
- at '/clusters/1': missing property 'refs'
- at '/clusters': max 1 items required to match contains schema, but matched 2 items at 0 1
```

That schema is owned by the platform generator and synced into this repository
by an automatic pull request. It describes what the generator emits, so it is
stricter than the resolver: a document carries `clusters` or `envs` and never
both, unknown keys are rejected, a cluster entry requires `name`, `project_id`,
`location`, `default` and `refs` with exactly one `default: true`, and an
environment entry requires `env`, `namespace`, `name`, `project_id`, `location`
and `refs`. See `schemas/README.md`.

Validation uses `jv`, which the deployer image ships. It has to understand
draft 2020-12, because the exactly-one-default rule is expressed with
`contains` plus `minContains`/`maxContains`: a draft-07 validator parses that
schema happily and ignores those keywords, which would let a two-default
document through.

There is no variable to turn validation off, and none to point the resolver at a
different schema: the copy shipped with the image is the only one it reads. The
test suite reaches the resolver through a test-only wrapper for the fixtures that
exercise documents nobody should emit.

#### Interaction with the GitLab Agent

While `$SPARK_K8S_CONFIG` is set the resolver owns the cluster choice and
`setup-gitlab-agent` does not run, so the two paths are mutually exclusive. The
resolver exports `DISABLE_GITLAB_AGENT=1`, and `setup-gitlab-agent` also returns
early on its own, which covers jobs that override the whole `before_script`.
Agent variables left over from a previous setup produce a warning in the job log
and are ignored.

#### When it does not run

- `$SPARK_K8S_CONFIG` unset: nothing happens, single-cluster behavior is
  untouched and existing projects see no change.
- Job image without the deployer scripts, without `bash` or without `yq4`, for
  example a Kaniko image inheriting the global `before_script`: the resolver
  skips without failing, exactly like `.gke-kubeconfig` does when `gcloud` is
  missing. The single-value `K8S_CLUSTER_NAME`, `GCP_PROJECT_ID`,
  `K8S_LOCATION` and `K8S_USE_DNS_ENDPOINT` variables are left untouched, so
  such a job keeps deploying to the cluster they describe.
- Job image without `jv`, or a checkout without the synced schema copy: the
  resolver skips schema validation with a warning and falls back to its own
  structural checks. The generator validates every document it emits at the
  source, so this degrades rather than opens a hole.

A configuration error, on the other hand, fails the job: a schema violation,
invalid YAML, an unsupported `version`, both shapes or neither in one document,
an empty `clusters` or `envs` list, more than one default, a `refs` that is not
a list (`refs: main` instead of `refs: [main]`) or missing from an environment,
a selected entry without `name`, `project_id`, `location` or, on the
environment shape, `namespace`, an unsupported regex construct, a ref that
matches nothing when no default is declared, or two environments claiming the
ref at equal rank.

While `$SPARK_K8S_CONFIG` is set the resolver owns `K8S_CLUSTER_NAME`,
`GCP_PROJECT_ID`, `K8S_LOCATION` and `K8S_USE_DNS_ENDPOINT`: it clears them
before resolving, so a ref that owns no cluster cannot inherit them from plain
CI/CD variables and reach the wrong cluster. Projects that do not use the
resolver keep whatever they set.

`KUBE_NAMESPACE` is **not** cleared, because the shape of the document is
unknown until the resolver has run: a cluster shape document and every skip path
need the project variable to survive. The environment shape overwrites it on
every successful resolution, and a ref that resolves nothing skips the job
through `.spark-k8s-require-cluster` before the stale value can be used.

#### Stop and rollback jobs

`.stop-deployment-template` and `.helm-rollback-template` resolve the cluster
too, so `helm uninstall` and `helm rollback` never run against a stale
kubeconfig. They reference `.gitlab-helper-functions`, `.gcp-wif`,
`.spark-k8s-cluster-resolver` and `.gke-kubeconfig`. Projects using
`.gitlab-ci-template.yml` already include all four; a project that includes
either job template on its own must add those four includes, or pipeline
creation fails on an unresolved `!reference`.

#### Tests

The cluster resolver suite covers ref normalization, pattern matching, defaults
and configuration errors. The routing v2 suite also tests marker handling and
mocks `gcloud` and `kubectl` for kubeconfig preflight. Run both suites with the
`yq4`, `jv` and `jq` shipped in the deployer image.

```bash
make test-cluster-resolver
```

`test/cluster-resolver/vectors.json` is shared with the platform generator byte
for byte: both repositories run their resolver against the same scenarios. The
suite turns every scenario into an environment shape document with invented
connection data, validates it against the schema copy, and runs each case with
the list in the declared order and reversed, because specificity must decide the
outcome and the order must not.

The same suite carries the schema gate. Every fixture is checked against the
synced schema copy in both directions: a fixture that must validate has to
validate, and a fixture that must be rejected has to be rejected. A fixture in
neither list fails the suite, so one added later cannot slip past unclassified.
That is what makes a breaking schema change surface as a red pipeline on the
sync pull request instead of as a failed deploy afterwards, and it means a sync
pull request is not a blind merge: whoever lands a breaking change updates the
fixtures in the same pull request.

Fixtures that are deliberately looser than the schema, because they test what
the resolver does with a document nobody should emit, are validated against
`test/cluster-resolver/schemas/tolerance.schema.json` instead. The eval-safety
fixture is one of them: `name` is pattern-constrained in the real schema, so a
cluster name carrying shell metacharacters is rejected by validation long before
it reaches the resolver in production, which is the correct outcome and the
reason that test needs the permissive schema to reach the code it covers.

### Routing v2

`/scripts/resolve-targets` resolves a Git ref to an environment with one to three
targets. It reads the top-level `routing` section of the `SPARK_GEN_CONFIG_JSON`
File variable and validates it against [the routing v2 schema](schemas/routing-v2.schema.json)
when `jv` is available. The resolver also checks names, target counts, primary
selection and ref patterns in the shell. Ref patterns cannot contain control
characters.

The v1 environment shape's specificity rules apply. If no explicit pattern
matches, the optional `default: true` environment claims the ref. Pipelines with
neither a branch nor a tag skip resolution. The selected environment can deploy
once all of its targets are ready.

`SPARK_GEN_CONFIG_JSON` versions `2` and `3` support one target per environment
and can keep the v1 configuration for existing deploy jobs. Version `4` requires
both routing and a matching `SPARK_K8S_CONFIG` marker. The marker is one YAML
object with `version: 2`, `source: SPARK_GEN_CONFIG_JSON` and a `digest` that
exactly matches `routing.digest`.

| Exit code | Result                                                                                                                                                                                 |
| --------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `0`       | Prints one JSON object with `env`, `multi` and `targets`. The primary target comes first, followed by the other targets in declared order. `multi` describes the selected environment. |
| `1`       | Invalid routing or marker, tied claims, or an unready target in the selected environment.                                                                                              |
| `3`       | No branch or tag, or no environment claims the ref.                                                                                                                                    |
| `4`       | Routing is absent and legacy fallback is allowed.                                                                                                                                      |

`/scripts/target-kubeconfig <target-json> <kubeconfig-path>` takes one target
object from the resolver. Authenticate `gcloud` with Workload Identity Federation
before calling it. Give each target a separate path in an existing job-local
directory. The helper uses the target's endpoint mode and checks the GKE
context, the namespace's default ServiceAccount and permission to get Pods.
It writes a fresh, namespace-scoped kubeconfig after every check succeeds.

Set `SPARK_K8S_DEFER_KUBECONFIG` to `"1"` in jobs that create their own per-target
kubeconfigs. This skips credential generation and current-context setup in
`.gke-kubeconfig`, even when `K8S_CLUSTER_NAME` is set.

```bash
plan=$(/scripts/resolve-targets) || exit "$?"
target=$(printf '%s\n' "$plan" | jq -c '.targets[0]') || exit "$?"
/scripts/target-kubeconfig "$target" ./primary.kubeconfig
```

On a marker, `/scripts/resolve-cluster` exits `5` without export lines.
Shared setup continues with `SPARK_K8S_CLUSTER_RESOLVED=marker` and skips
kubeconfig generation. Legacy deployer scripts, stop and rollback jobs check
the raw marker before authentication or Kubernetes calls, even if `yq4` or the
resolver is unavailable. Use `.spark-k8s-reject-marker` before authentication
in custom legacy jobs and keep `.spark-k8s-require-cluster` at the start of
their scripts. Update all deploy jobs to marker-aware templates and images
before enabling multi-target routing.
