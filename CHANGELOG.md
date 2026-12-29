# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.0.0/),
and this project adheres
to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Added

- [2026.12.11] - Shared setup configures the environment's only cluster automatically. Jobs can set `SPARK_K8S_TARGET` to choose a cluster in a multi-cluster environment.
- [2026.12.11] - `list-targets` lists the current environment's clusters and their readiness.
- [2026.12.11] - `use-target <name>` switches a job to a named cluster with a fresh, namespace-scoped GKE kubeconfig.
- [2026.10.27] - Renovate updates the `google-cloud-cli` tag and digest, and the `mkcert` version and commit, together.
- [2026.10.26] - The deployer image is published for `linux/amd64` and `linux/arm64`.
- [2026.10.26] - The published deployer image carries SBOM and provenance attestations.
- [2026.10.26] - The image workflow has a `lint` job that runs `actionlint` and `docker build --check`.
- [2026.10.26] - Any Dockerfile build-check warning fails the image build.
- [2026.10.26] - The image smoke test checks that each platform image runs on its own architecture.
- [2026.09.21] - The cluster resolver accepts a second shape of `$SPARK_K8S_CONFIG`, an `envs` list with one entry per environment, next to the existing `clusters` list; a document carries exactly one of the two. On the `envs` shape every pattern of every environment is tried and the most specific match wins, never the list order: a literal beats a glob, a glob beats a regex, and between globs more literal characters win, then fewer `**`, then fewer `*`. There is no default entry, so a catch-all is an explicit `**` and a ref no environment claims resolves nothing and skips the job with exit code 3; two environments matching at equal rank fail the job. The resolved entry also exports `KUBE_NAMESPACE`, which the `clusters` shape leaves to the project. `test/cluster-resolver/vectors.json` is shared byte for byte with the platform generator, and the suite runs every scenario with the list in the declared order and reversed.
- [2026.09.03] - The deployer image ships `kubeconform`, pinned to v0.8.0 and verified against the release checksum before install.
- [2026.08.31] - The cluster resolver validates `$SPARK_K8S_CONFIG` against `schemas/cluster-config.schema.json` before parsing it and fails the job on any violation, reporting the offending JSON Pointer. The schema is owned by the platform generator and synced into this repository by an automatic pull request; see `schemas/README.md`. The deployer image ships the `jv` validator, pinned by `JV_VERSION` and built in the existing Go stage, because validation needs draft 2020-12 support: the exactly-one-default rule uses `contains` with `minContains`/`maxContains`, which a draft-07 validator ignores instead of enforcing. A missing validator or an unsynced schema copy degrades to the resolver's own structural checks with a warning; there is no variable that turns validation off or points the resolver at a different schema.
- [2026.08.31] - The cluster resolver test suite gained a schema gate: every fixture is checked against the synced schema copy in both directions, a fixture in neither list fails the suite, and the `cluster-resolver` GitHub Actions job installs the same pinned `jv`. A breaking schema change therefore fails the sync pull request rather than a later deploy.
- [2026.08.27] - New GitLab CI template `templates/functions/spark-k8s-cluster-resolver.yml` (`.spark-k8s-cluster-resolver`) that picks the target cluster at runtime from the git ref, out of the cluster list injected as the File type CI/CD variable `SPARK_K8S_CONFIG`, and exports `K8S_CLUSTER_NAME`, `GCP_PROJECT_ID`, `K8S_LOCATION` and `K8S_USE_DNS_ENDPOINT` for `.gke-kubeconfig`. The `clusters` list is scanned bottom-up, the last declared match wins and an unmatched ref falls back to the `default: true` entry. Patterns are globs, where `*` does not cross a slash and `**` does, or regular expressions when wrapped in slashes. Refs are normalized to `refs/heads/<branch>` or `refs/tags/<tag>`, so a tag never matches a branch rule. Wired into `.global-setup` before `.default-setup`. While `SPARK_K8S_CONFIG` is set the resolver owns the exported `K8S_*` variables and clears them before resolving, so a ref that owns no cluster cannot inherit them from plain CI/CD variables. It is a no-op when `SPARK_K8S_CONFIG` is unset, and skips without failing in job images that ship neither the deployer scripts, nor `bash`, nor `yq4`.
- [2026.08.27] - New `.spark-k8s-require-cluster` script reference that ends a cluster-dependent job successfully when no cluster owns the current ref, which is the case on merge request pipelines.
- [2026.08.27] - New cluster resolver test suite under `test/cluster-resolver`, runnable with `make test-cluster-resolver`, plus a `cluster-resolver` GitHub Actions job that lints the resolver scripts with `shellcheck` and runs the suite on every push and pull request.
- [2026.08.13] - The deployer image ships `just`, pinned to 1.58.0 and verified against the release SHA256 before install. A recent version is required because it rejects justfile forms that older versions silently accept.
- [2026.08.13] - The package e2e (`.sparkfabrik-pkg-e2e-test`) now loads the generated root justfile with `just --list` after the project is generated, through the new `.sparkfabrik-pkg-e2e-test-validate-justfile` step. `test -f` and `grep -q` pass on a justfile that `just` refuses to load, so a broken recipe attribute in a package fragment (a comment between an attribute and its recipe) shipped green; this fails the pipeline instead, and covers the whole class of justfile syntax errors, in the project file or an imported package fragment.
- [2026.05.08] - New portable GitLab CI template `templates/functions/gke-kubeconfig.yml` (`.gke-kubeconfig`) that generates a namespace-scoped GKE kubeconfig using WIF-authenticated gcloud credentials. Activated when `ENABLE_GCP_WIF=1` and `K8S_CLUSTER_NAME` is set. Supports `K8S_USE_DNS_ENDPOINT=1` for private clusters. Runs after `setup-gitlab-agent` so the gcloud context always takes precedence. Remotely includable, no Docker image dependency.

### Fixed

- [2026.12.29] - `.gcp-wif` removes its temporary token and credential files when the job ends, and no longer fails jobs that run with `set -u`.
- [2026.12.13] - Schema version 4 publications require a matching routing marker before cluster setup.
- [2026.12.13] - Parserless jobs reject unrecognized marker text instead of falling back to v1.
- [2026.12.13] - A failed `use-target` fails the job when evaluated in one line.
- [2026.12.13] - Jobs without a selected routing v2 cluster block inherited and in-cluster Kubernetes access.

- [2026.12.11] - Stop and rollback jobs reject an unresolved routing v2 marker before authentication, including in job images without the resolver or `yq4`.
- [2026.12.11] - Routing v2 rejects incompatible generator documents, multi-document markers, tied environment claims and ref patterns with control characters.
- [2026.11.20] - `helm-init` no longer stops on `dev`, `develop` and `review-*` refs when Kubernetes refuses the `project-<id>-viewer-binding` or `project-<id>-developer-binding` RoleBinding for lack of RBAC permissions: it prints a warning naming the binding and goes on to add the Helm repositories, and team access must then be granted outside the deploy job. Any other failure still stops the job.
- [2026.11.20] - A team RoleBinding with no users or groups configured is deleted instead of applied without subjects; a delete refused for lack of RBAC permissions prints a warning and the deploy continues.
- [2026.11.20] - `prepare-namespace` creates the namespace only when it cannot read it, so an identity that can read its existing namespace no longer logs `namespaces is forbidden`.
- [2026.11.19] - `kube-linter version` in the deployer image reports the release version instead of `development`.
- [2026.09.28] - `.stop-deployment-template` sets `GIT_STRATEGY: empty`, so the environment stop job no longer clones the repository. When GitLab ran the `on_stop` job automatically after a review branch was deleted, the checkout failed with `fatal: couldn't find remote ref refs/heads/<branch>`, the Helm release stayed on the cluster and the GitLab environment stayed in `stopping`. The job only runs `helm uninstall` and its `before_script` helpers read nothing from the checkout. Requires GitLab Runner 17.3 or later.
- [2026.09.04] - `.spark-k8s-cluster-resolver` no longer clears `K8S_CLUSTER_NAME`, `GCP_PROJECT_ID`, `K8S_LOCATION` and `K8S_USE_DNS_ENDPOINT` when it skips. With `SPARK_K8S_CONFIG` set, a job image without `/scripts/resolve-cluster`, `bash` or `yq4` unset the variables and then skipped, so `.gke-kubeconfig` found no cluster and the job kept the GitLab Agent context or failed. The variables are now cleared only when the resolver actually runs, so a job that cannot resolve keeps deploying to the cluster the single-value variables describe. The cluster resolver test suite runs the extracted `before_script` under `sh` and asserts the variables survive every skip path and are cleared when the resolver runs.
- [2026.07.30] - `.cloudsql-database-dump` now runs `gcloud sql export sql` asynchronously and tracks the Cloud SQL operation until it reaches `DONE`, instead of waiting synchronously. The synchronous call gave up after about ten minutes and failed the job even when the export completed on the Google Cloud side, which was easy to hit because the dump is always gzip compressed. Two optional variables size the tracking loop, `OPERATION_WAIT_TIMEOUT` (default 300 seconds per wait) and `OPERATION_WAIT_MAX_RETRIES` (default 12), and the job now carries a `timeout: 2h` so GitLab does not stop it before the wait budget runs out.
- [2026.06.18] - `.gke-kubeconfig` now skips gracefully (without failing the job) when `gcloud` is not available in the job image or is not authenticated, instead of exiting non-zero. This prevents build and test jobs that inherit the global `before_script` but do not need cluster access from failing when `K8S_CLUSTER_NAME` is set as a global CI/CD variable. Generation is gated on `K8S_CLUSTER_NAME` alone and is no longer coupled to `ENABLE_GCP_WIF`, so any gcloud authentication method (WIF, runner service account, service account key) is supported. It still fails fast when `gcloud` is authenticated but a required variable is missing or `get-credentials` fails.

### Changed

- [2026.12.13] - A v1 job fails when `SPARK_K8S_TARGET` differs from the resolved cluster.
- [2026.12.13] - An unready sole target leaves the cluster unselected during automatic setup.

- [2026.12.11] - Shared setup recognizes the routing v2 marker and legacy Kubernetes mutation jobs fail when it is present.
- [2026.11.19] - The deployer image is based on `google-cloud-cli` 594.0.0-alpine (was 550.0.0-alpine).
- [2026.11.19] - The Go build stage uses `golang` 1.27-alpine (was 1.25-alpine).
- [2026.11.19] - The deployer image ships `docker buildx` 0.39.0 (was 0.25.0).
- [2026.11.19] - The deployer image ships `helm` 3.22.1 (was 3.18.4).
- [2026.11.19] - The deployer image ships `yq4` v4.54.3 (was v4.49.2).
- [2026.11.19] - The deployer image ships `stern` 1.35.0 (was 1.33.1).
- [2026.11.19] - The deployer image ships `just` 1.59.0 (was 1.58.0).
- [2026.11.19] - The deployer image ships `kube-linter` 0.8.3 (was 0.7.6).
- [2026.11.19] - The deployer image ships `awscli` 1.46.3 (was 1.32.14).
- [2026.11.12] - The main template sets `workflow:auto_cancel:on_new_commit: interruptible`, so a new commit on the same ref cancels only the jobs of older pipelines that set `interruptible: true`.
- [2026.11.12] - `.sparkfabrik-pkg-e2e-test`, `.check-changelog-base`, `.drupal-phpqa-template`, `.drupalci-template`, `.build_helm_chart`, `.helmcharts_yamllint`, `.check_version` and `lighthouse` set `interruptible: true`.
- [2026.10.27] - On `master`, nothing is pushed to the registry, not even an untagged per-platform image, before the workflow and Dockerfile lint and the cluster resolver test suite pass.
- [2026.10.26] - Publishing fails when a published tag does not list exactly `linux/amd64` and `linux/arm64`.
- [2026.10.26] - The deployer image is not published from `master` when either platform build, its smoke test, the workflow and Dockerfile lint or the cluster resolver test suite fails.
- [2026.08.27] - `setup-gitlab-agent` returns early while `SPARK_K8S_CONFIG` is set, so the cluster resolver and the GitLab Agent path are mutually exclusive. Agent variables set alongside the resolver are reported in the job log and ignored.
- [2026.08.27] - `.stop-deployment-template` and `.helm-rollback-template` no longer override `before_script` with an empty list: they now reference `.gitlab-helper-functions`, `.gcp-wif`, `.spark-k8s-cluster-resolver` and `.gke-kubeconfig`, and guard their script with `.spark-k8s-require-cluster`. Projects that include either job template on its own must also include those function templates.
- [2025.10.23] - add support for additional docker registry via `ADDITIONAL_DOCKER_REGISTRY` variable.

### Removed

- [2026.10.26] - The deployer image no longer exports the `JUST_SHA256` and `KUBECONFORM_SHA256` environment variables.

### Security

- [2026.10.27] - The deployer image pins its `golang` and `google-cloud-cli` base images by manifest digest.
- [2026.10.27] - The `mkcert` build fails when its tag no longer points to the pinned commit.
- [2026.10.26] - Every binary the deployer image downloads (docker, docker-compose, buildx, helm, yq4, flux, stern, just, kubeconform) is verified against a pinned SHA256 for its architecture before install.
- [2026.10.26] - `mkcert` is built from its `MKCERT_VERSION` tag instead of the default branch.
- [2026.10.26] - The `cluster-resolver` GitHub Actions job verifies the `yq4` binary against the amd64 checksum pinned in the `Dockerfile` before installing it.
- [2026.10.26] - The image workflow pins every action to a commit.
- [2026.10.26] - The image workflow scans the amd64 and arm64 images separately.
- [2026.10.26] - The image workflow runs with a read-only `GITHUB_TOKEN` except in the jobs that push the image or upload scan results.
