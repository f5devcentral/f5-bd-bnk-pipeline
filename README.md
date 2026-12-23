# GitLab pipeline: BIG-IP Next for Kubernetes 2.4 (Host) on OpenShift with ArgoCD

Implements [Install BNK (Host) on a self-managed cluster using FLO](https://docs.f5.com/bigip-next-for-kubernetes/2.4.0/install/bnk-host-self-managed-flo/)
as GitOps. The pipeline turns every installation step into Kubernetes YAML and ArgoCD
Applications, and commits them to a deployment repository. **ArgoCD** then installs BNK: it deploys
the F5 Lifecycle Operator (FLO) Helm chart from the registry and applies the YAML in the documented
order. There are no scripts and no manual steps, apart from a one-time ArgoCD bootstrap.

## Pipeline

| Stage | Job | What it does |
|---|---|---|
| validate | `validate-inputs` | Cross-checks the inputs and the CI/CD variables. |
| download | `download` | Logs in to the registry with Helm and pulls the release-manifest chart (*Download the release manifest*), which resolves the FLO and cert-gen versions, plus the `f5-lifecycle-operator` and `f5-cert-gen` charts. |
| generate | `generate-manifests` | Builds the GitOps tree below. It checks that the FLO chart renders with the generated values, and generates the CWC certificates with F5's `cert-gen`. |
| publish | `publish-to-deployment-repo` | Commits the tree to the deployment repository `<BNK_REPO_PATH>/bnk-deployment` (when `publish_to_deployment_repo=true`, the default). |

## What ArgoCD deploys

```
bnk-deployment/
├── argocd/
│   ├── bnk-root.yaml                 # app-of-apps "bnk-root", applied once (bootstrap)
│   └── apps/
│       ├── helm-registry.yaml        # ArgoCD credentials for the Helm registry (OCI)
│       ├── bnk-flo.yaml              # Application: f5-lifecycle-operator Helm chart
│       ├── bnk-core.yaml             # Application: core/
│       └── bnk-instance-<ns>.yaml    # Application: instances/<ns>/ (one per CNE instance)
├── core/                             # cluster-wide, shared by every CNE instance
└── instances/<ns>/                   # one CNE instance
```

| Docs step | Resource | Application | Sync wave |
|---|---|---|---|
| Create a cluster issuer | `core/01-cluster-issuer.yaml` (self-signed issuer, CA certificate, CA issuer) | `bnk-core` | -2, -1, 0 |
| Create the CNE-core namespace | `core/00-namespace.yaml` | `bnk-core` | -3 |
| Create a pull-secret manifest | `core/02-pull-secret.yaml`, `instances/<ns>/02-pull-secret.yaml` | `bnk-core`, instance | -2 |
| (OpenShift) privileged SCC for FLO | `core/03-flo-scc-privileged.yaml`, the RoleBinding that `oc adm policy add-scc-to-user` creates | `bnk-core` | -2 |
| Install FLO with Helm, with the override values | Helm chart `<registry>/charts/f5-lifecycle-operator`, version from the release manifest | `bnk-flo` | |
| Certificates for the Prometheus-scraping endpoint | `core/20-otel-certs.yaml` | `bnk-core` | 2 |
| TLS credentials for the F5 CWC API | `core/21-cwc-license-certs.yaml`, `core/22-cwc-license-client-certs.yaml` | `bnk-core` | 2 |
| SR-IOV node policies | `core/04-sriov-network-node-policies.yaml` | `bnk-core` | -2 |
| Create the CNE-instance namespace | `instances/<ns>/00-namespace.yaml` | instance | -3 |
| Create MULTUS network attachments | `instances/<ns>/10-networks.yaml` (SriovNetwork or macvlan NetworkAttachmentDefinition) | instance | -1 |
| Create the CNE-instance workloads | `instances/<ns>/20-cne-instance.yaml` | instance | 0 |
| License your cluster (connected) | `core/30-license.yaml` | `bnk-core` | 3 |

The YAML templates in `ci/templates/` are copied word for word from the docs. `ci/scripts/generate.sh`
applies each documented edit with `yq`, so you can diff the generated files against the docs.

How the ordering works:
- Within an Application, ArgoCD applies sync waves in order and waits for each wave to be
  healthy. ArgoCD has built-in health checks for cert-manager resources.
- Across Applications, every Application retries until what it depends on exists. `bnk-flo`
  waits for the namespace, pull secret and SCC from `bnk-core`. The `CNEInstance` waits for its
  CRD from FLO. The `License` waits for its CRD, which FLO creates together with the CNE core once a
  `CNEInstance` exists. Both use `SkipDryRunOnMissingResource`. The first installation therefore
  takes several minutes, with some failed sync attempts before everything is green.

### Notes on the FLO Helm chart in ArgoCD

- ArgoCD renders charts with `helm template`, where the chart's `lookup` calls return nothing.
  - The values therefore set `skipCertMgr: true`, which only skips the chart's "are the
    cert-manager CRDs installed?" check. cert-manager is a prerequisite.
  - The chart creates a placeholder `external-otelsvr-secret`, which cert-manager then fills with
    the real certificate (`core/20-otel-certs.yaml`). `bnk-flo` ignores differences in that
    Secret's data, so ArgoCD doesn't put the placeholder back. This matches `helm install`.
- `bnk-flo` and `bnk-core` have no deletion finalizer. Deleting either Application does **not**
  uninstall FLO or its CRDs, which would delete every CNE instance.
- All Applications use server-side apply. The FLO CRDs are too large for client-side apply.

## Secrets in HashiCorp Vault (optional)

With `use_vault_secrets=true`, the secrets are kept in Vault instead of in the deployment repository:

| Secret | Vault entry (KV v2) | In the repository |
|---|---|---|
| Registry pull secret (`f5-cne-core` and the instance namespace) | `<vault_kv_mount>/<vault_kv_path>/far-pull-secret` (or `<private_registry_pull_secret_name>`) | `VaultStaticSecret` |
| CWC API certificates | `.../cwc-license-certs`, `.../cwc-license-client-certs` | `VaultStaticSecret` |
| ArgoCD Helm registry credentials | `.../bnk-helm-registry` | `VaultStaticSecret` (with the `argocd.argoproj.io/secret-type: repository` label) |

The **Vault Secrets Operator** turns each `VaultStaticSecret` into the Kubernetes Secret, with the same
name, type and labels. It uses the existing VaultAuth `vault_auth_ref`
(default `openshift-operators/vault-auth`).

**How it works:**
- `generate-manifests` writes the values to its artifact (`f5-big-ip-cne/vault/`) and puts
  VaultStaticSecrets into the GitOps tree.
- `publish-to-deployment-repo` logs in to Vault with GitLab's ID token (`id_tokens`, JWT auth) and
  writes the values **before** it pushes. An entry is only written when its content changed.
- CWC certificates come, in order of preference, from Vault, from the deployment repository (when
  you switch an existing deployment to Vault, its certificates are moved), or are newly generated.
  `rotate_cwc_certificates=true` replaces them.

**The license JWT stays in the repository.** It's a field of the `License` resource
(`spec.jwt`), not a Secret.

**Vault setup:**
1. A KV v2 engine at `vault_kv_mount` (default `secret`).
2. A JWT auth method at `vault_jwt_auth_path` (default `jwt`) trusting this GitLab
   (`oidc_discovery_url` / `bound_issuer` = the GitLab URL).
3. A role `vault_jwt_role` (default `bnk-pipeline`):
   - `bound_audiences` = `vault_jwt_audience` (default `vault`);
   - `bound_claims`, for example `{"project_path": "my-group/bnk"}`;
   - a policy with `create`, `read` and `update` on `<vault_kv_mount>/data/<vault_kv_path>/*`.
4. If Vault's certificate isn't from a public CA: a CI/CD variable `VAULT_CACERT` of type **File**
   with the CA bundle.

**Cluster setup:**
1. The Vault Secrets Operator is installed.
2. The VaultAuth `vault_auth_ref` has `allowedNamespaces` that include `f5-cne-core`, every CNE-instance
   namespace and the ArgoCD namespace.
3. The Vault role it uses has `bound_service_account_namespaces` covering the same namespaces, and a
   policy with `read` on `<vault_kv_mount>/data/<vault_kv_path>/*`.
4. The VaultAuth's service account (`vault_service_account`) must exist in each of those namespaces.
   `default` always exists. For any other name, the pipeline creates the ServiceAccount.

**Switching modes:**
- Switching an existing deployment to Vault: ArgoCD deletes the old Secrets (prune) and the
  operator recreates them from Vault, so they may be missing briefly. Check them after the first
  sync. Git history still contains the old Secrets.
- Switching back to `use_vault_secrets=false` generates new CWC certificates.

## Assumptions and prerequisites

* **OpenShift GitOps (ArgoCD)** is installed. `argocd_namespace` defaults to `openshift-gitops`.
  ArgoCD must be able to manage:
  - cluster-scoped resources: CRDs, ClusterRoles, ClusterIssuers;
  - namespaces;
  - the namespaces `f5-cne-core`, `cert_manager_namespace`, the instance namespaces and
    `openshift-sriov-network-operator`.

  The default OpenShift GitOps instance does **not** have all of these permissions out of the box.
  Grant them to its application controller, for example by binding it to the `cluster-admin`
  ClusterRole.
* **cert-manager:** OpenShift's bundled cert-manager (the *cert-manager Operator for Red Hat
  OpenShift*) is already installed. The `f5-cne-internal-ca` cluster issuer from the docs is still
  created, unless `create_cluster_issuer=false`.
* **SR-IOV** (`network_mode=sriov`): the SR-IOV Network Operator is installed.
* **TMM nodes** are labeled `app=f5-tmm` outside this pipeline, for example by MachineSet labels.
  This is required in daemon-set mode, and in deployment mode with `restrict_tmm_to_labeled_nodes`.
* **Licensing is connected**: the cluster reaches F5's licensing server. Disconnected licensing
  needs a manual exchange with F5 and isn't supported.
* **MyF5 files** are provided as masked CI/CD variables, never committed to git (see *Setup*). The
  pipeline warns if MyF5 files are found in the repository.
* **Private registry:** the pipeline doesn't copy anything into it. It must already hold the charts
  and images (*Store charts and images in a private artifact registry*). The pipeline and ArgoCD
  pull the FLO chart from `<cne_repo>/charts`.

## Setup

1. **GitLab 17.11 or later** (pipeline-level `spec:inputs`), and a runner that can reach `repo.f5.com`
   (or your private registry) and the Alpine package repositories (see *Runner requirements*).
2. Download the MyF5 files: the F5 Artifact Registry service-account key `f5-far-auth-key.tgz` and
   the license key (a `.jwt` file, e.g. `SFA-XXXXXXX-F5-subscription.jwt`). Don't commit them: they
   go into CI/CD variables (step 4).
3. Create the **deployment repository** `bnk-deployment` in the same group as this repository
   (`<BNK_REPO_PATH>/bnk-deployment`, e.g. `my-group/bnk-deployment`; the name is fixed) as a
   **private** project.
4. **CI/CD variables** (Settings › CI/CD › Variables). Make them *Masked and hidden*, and *Protected*
   if you only run the pipeline from protected branches. Type *Variable* or *File* both work:

   | Variable | Content |
   |---|---|
   | `BNK_REPO_PATH` | Required, not secret (leave it visible). Where this repository lives, as `<host>/<group>` without `https://` and without `/bnk.git`, e.g. `gitlab.example.com/my-group`. The first job clones `https://<BNK_REPO_PATH>/bnk.git`, and the deployment repository is `https://<BNK_REPO_PATH>/bnk-deployment.git`. |
   | `F5_FAR_AUTH_KEY` | Required with F5 Artifact Registry (not needed with a private registry). `f5-far-auth-key.tgz` encoded in Base64: `base64 -i f5-far-auth-key.tgz \| pbcopy` (macOS) or `base64 -w0 f5-far-auth-key.tgz` (Linux). The contents of the `cne_pull_64.json` inside the archive are accepted too. |
   | `F5_LICENSE_KEY` | Required. The license key: the contents of the `.jwt` file (`pbcopy < SFA-XXXXXXX-F5-subscription.jwt`). |
   | `GIT_USERNAME`, `GIT_PASSWORD` | Used to clone this repository and to push to `<BNK_REPO_PATH>/bnk-deployment`. Use an access token with `read_repository` + `write_repository` that can access both projects, such as a group access token with the Maintainer role. Pushing to a protected `main` needs Maintainer by default. |
   | `PRIVATE_REGISTRY_USERNAME`, `PRIVATE_REGISTRY_PASSWORD` | Private registry only: pull charts, build the pull secret and the ArgoCD registry credentials. |
   | `PRIVATE_REGISTRY_PULL_SECRET_MANIFEST` | Optional, private registry only. Pull-secret manifest provided by your registry. |

5. Run the pipeline from **Build › Pipelines › New pipeline**, which shows a form with every input.
6. **One-time ArgoCD bootstrap:**
   1. Register the deployment repository in ArgoCD (Settings › Repositories) with read-only
      credentials.
   2. Run `oc apply -f argocd/bnk-root.yaml` (from a clone of the deployment repository).

   From then on, ArgoCD deploys every pipeline run automatically. The Helm registry is registered
   by `argocd/apps/helm-registry.yaml`, so the ArgoCD repo-server must be able to reach it.

## Inputs

Every variable or placeholder in the installation steps is an input. Main groups:


* **Release / registry:** `cne_release_manifest_version`, `cne_repo` (any value other than `repo.f5.com` means a private registry), `release_manifest_chart`, `private_registry_requires_auth`, `private_registry_pull_secret_name`, `private_registry_tls_verify`, `image_pull_policy`.
* **cert-manager / cluster issuer:** `cert_manager_namespace`, `create_cluster_issuer`, `cluster_issuer_name`.
* **TMM placement:** `tmm_mode` (`deployment`/`daemonset` → `.spec.wholeCluster`), `restrict_tmm_to_labeled_nodes`, `tmm_replicas`.
* **FLO values:** `flo_shared_dssm`, `flo_cpu_limit`, `flo_memory_limit`, `flo_cpu_request`, `flo_memory_request`.
* **CNEInstance:** `cne_instance_namespace`, `cne_instance_name`, `gateway_api`, `watch_namespaces`, `deployment_size`, `storage_class_name`, telemetry/dynamic routing/firewall ACL/core collection/env discovery/demo/maintenance toggles, `tmm_default_mtu`, `zebos_state`, `tmm_extra_env`.
* **Networks:** `network_mode` (`macvlan`, the default, or `sriov`), `cluster_facing_network_name` / `external_facing_network_name`, `create_sriov_node_policies`, `sriov_*`, `macvlan_*`.
* **Deployment repository:** `publish_to_deployment_repo` (the repository is always `<BNK_REPO_PATH>/bnk-deployment`), `deployment_branch`, `rotate_cwc_certificates`.
* **ArgoCD:** `argocd_namespace` (default `openshift-gitops`), `argocd_project` (default `default`).
* **HashiCorp Vault:** `use_vault_secrets` (default `false`), `vault_addr`, `vault_namespace`, `vault_jwt_auth_path`, `vault_jwt_role`, `vault_jwt_audience`, `vault_kv_mount`, `vault_kv_path`, `vault_auth_ref`, `vault_service_account`, `vault_refresh_after` (see *Secrets in HashiCorp Vault*).

## Day-2 operations

* **Change a setting:** rerun the pipeline with the new inputs. ArgoCD applies the difference.
* **Upgrade:** rerun with a new `cne_release_manifest_version`. The FLO chart version and
  `.spec.manifestVersion` follow the release manifest.
* **Add a CNE instance:** rerun with another `cne_instance_namespace`. Each instance gets its own
  folder and Application. `core/` is shared, and the last run wins.
* **Remove a CNE instance:** delete `argocd/apps/bnk-instance-<ns>.yaml` and `instances/<ns>/` from
  the deployment repository. ArgoCD deletes the instance's resources and keeps the namespace.
* **CWC certificates** are generated once and then kept: `publish` reuses the ones already in the
  deployment repository. Rerun with `rotate_cwc_certificates=true` to replace them.

> **The deployment repository and the artifacts contain secrets**: the registry pull secret, the
> ArgoCD registry credentials, the license JWT and the CWC private keys. With
> `use_vault_secrets=true`, only the license JWT is in the repository; the artifacts still contain all of them. Keep the repository private,
> and keep in mind that git history retains them. The artifacts are restricted with
> `artifacts:access: developer` and expire after `artifacts_expire_in`.

## Runner requirements

Jobs don't need root. The Kubernetes executor on OpenShift runs pods as an arbitrary non-root UID,
so a plain `apk add` fails with `Unable to lock database: Permission denied`.

The jobs need bash, helm, yq (Mike Farah), jq, curl, tar, base64 and git. `generate-manifests`
also needs openssl, make and python3 for F5's `cert-gen/gen_cert.sh`. `ensure_tools` in
`ci/scripts/lib.sh` checks for them. When one is missing from an Alpine-based `ci_image`, it
installs the signed Alpine package without root into `.ci-state/tools/`. The default
`alpine/k8s:1.30.2` lacks openssl and make, so `generate-manifests` installs them this way.

* The runner needs access to `repo.f5.com` (or your private registry), and to the Alpine package
  repositories in `ci_image`'s `/etc/apk/repositories` (`dl-cdn.alpinelinux.org` by default).
* Air-gapped runner: use a `ci_image` that already contains all the tools.
