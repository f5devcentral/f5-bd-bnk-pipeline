# Task: GitLab CI pipeline that deploys F5 BIG-IP Next for Kubernetes (BNK) 2.4 on OpenShift through ArgoCD

Build a GitLab CI pipeline in this repository (`bnk.git`, in the GitLab group given by the `BNK_REPO_PATH` CI/CD variable). It must implement
https://docs.f5.com/bigip-next-for-kubernetes/2.4.0/install/bnk-host-self-managed-flo/
("Install BNK (Host) on a self-managed cluster using F5 Lifecycle Operator", OpenShift variant) as GitOps.

The pipeline turns every installation step into **plain Kubernetes YAML and ArgoCD Applications only**,
with no shell scripts and no manual steps apart from a one-time ArgoCD bootstrap, and commits them to a
deployment repository that ArgoCD watches.

## Environment and hard constraints

- GitLab 17.11+. Use pipeline-level `spec:inputs` for every setting, so "Run pipeline" shows a form.
  Map each input to an environment variable in a top-level `variables:` block.
- Runner: GitLab Runner with the Kubernetes executor on OpenShift.
  - Jobs run as an **arbitrary non-root UID**. `apk add` fails with "Unable to lock database: Permission denied".
  - `HOME` may not be writable.
- Default job image (input `ci_image`): `alpine/k8s:1.30.2` (Alpine 3.20, apk-tools 2.14). It has bash,
  helm, yq (Mike Farah), jq, curl, git, tar, base64 and python3. It lacks openssl and make.
- Global variables: `GIT_SSL_CAINFO: "/etc/gitlab-runner/certs/tls.crt"` and `GIT_STRATEGY: none`.
- First job `clone_external_repository` (stage `clone-stage`, image `alpine/git:latest`):
  - runs `nslookup <host of BNK_REPO_PATH>` in `before_script`;
  - runs `git clone "https://${GIT_USERNAME}:${GIT_PASSWORD}@${BNK_REPO_PATH}/bnk.git" .`;
  - publishes `./` as an artifact (`access: developer`, expires in 2 hours).

  All other jobs take their files from that artifact through `needs`.
- `BNK_REPO_PATH` is a required CI/CD variable (not an input, not secret): `<host>/<group>` where `bnk.git`
  lives, e.g. `gitlab.example.com/my-group`. The clone job checks it first with a POSIX `case`
  (not empty, no `://`, no trailing `/` or `.git`, contains a `/`), and validate.sh with the regex
  `^[A-Za-z0-9.-]+(:[0-9]+)?(/[A-Za-z0-9._-]+)+$`. lib.sh derives
  `DEPLOYMENT_REPO=<BNK_REPO_PATH>/bnk-deployment`.
- `GIT_USERNAME` / `GIT_PASSWORD` are masked CI/CD variables. `GIT_PASSWORD` is a group access token
  with read/write access to both `<group>/bnk` and `<group>/bnk-deployment`.
- Files from MyF5 are **never committed to git**. They come from masked CI/CD variables (type Variable
  or File, both accepted):
  - `F5_FAR_AUTH_KEY`: `f5-far-auth-key.tgz` encoded in Base64 (`base64 -i f5-far-auth-key.tgz`), or
    the contents of the `cne_pull_64.json` inside it. Detect which one: a Base64-encoded archive decodes
    to gzip data. Required only with F5 Artifact Registry.
  - `F5_LICENSE_KEY`: the license JWT (contents of the `.jwt` file). Always required.

  There are no inputs or repository paths for them. Fail clearly if one is missing or malformed.
- OpenShift's bundled cert-manager Operator is a prerequisite. Don't install it.
- TMM nodes are labeled `app=f5-tmm` outside the pipeline, so the pipeline doesn't label nodes.
- Licensing is connected only. Don't support disconnected licensing.
- No mirroring into a private registry. A private registry (`cne_repo` != `repo.f5.com`) must
  already hold the charts and images.

## Repository layout

- `.gitlab-ci.yml`
- `ci/scripts/`: `lib.sh`, `validate.sh`, `download.sh`, `generate.sh`, `publish.sh`
- `ci/templates/`: word-for-word YAML copies from the F5 docs, each starting with a
  `# Source: <docs page> > <section>` comment line. Every documented
  "replace/remove/add" edit is applied in `generate.sh` with yq, so the output can be diffed against the docs.
  - `f5-cne-cluster-issuer.yaml`: self-signed ClusterIssuer, CA Certificate in the cert-manager namespace,
    CA ClusterIssuer `f5-cne-internal-ca`.
  - `f5-lifecycle-operator-override-values.yaml`
  - `otel-certs.yaml`: Certificates `external-otelsvr` and `external-f5ingotelsvr`.
  - `cne-instance.yaml`
  - `f5-cne-cluster-license.yaml`
  - `sriov-network-node-policy.yaml`
  - `sriov-network.yaml`
  - `network-attachment-definition.yaml`
- `README.md`: the full documentation (see the end of this prompt).

There must be no other copies of the scripts or templates.

## Inputs (`spec:inputs`), grouped, with descriptions, regexes and options

- **Release / registry:**
  - `cne_release_manifest_version` (2.4.0), `cne_repo` (repo.f5.com; any other value means a private registry; F5's registry address
    `repo.f5.com` is a constant `FAR_REGISTRY` in lib.sh, not an input),
    `release_manifest_chart` (f5-bigip-k8s-manifest);
  - private registry: `private_registry_requires_auth`, `private_registry_pull_secret_name`
    (must not be far-pull-secret), `private_registry_tls_verify`;
  - `image_pull_policy`.
- **cert-manager:** `cert_manager_namespace` (cert-manager), `create_cluster_issuer`,
  `cluster_issuer_name` (f5-cne-internal-ca).
- **FLO values:** `flo_shared_dssm`, `flo_cpu_limit` / `flo_memory_limit` / `flo_cpu_request` /
  `flo_memory_request`.
- **CNE instance:**
  - `cne_instance_namespace`, `cne_instance_name`, `tmm_mode` (deployment|daemonset; daemonset ->
    `.spec.wholeCluster=true` and forces gatewayAPI=true), `gateway_api`, `watch_namespaces`,
    `tmm_replicas`, `restrict_tmm_to_labeled_nodes`, `deployment_size`, `storage_class_name`;
  - toggles: telemetry logging/metrics, dynamic routing, firewall ACL, core collection,
    env discovery (and its options), demo mode, maintenance mode;
  - `tmm_default_mtu`, `zebos_state`, `tmm_extra_env` (NAME=value;...).
- **HashiCorp Vault** (place this group immediately **before** the network inputs): see the Vault section.
- **MULTUS networks:**
  - `network_mode` (macvlan|sriov, default macvlan), `cluster_facing_network_name` / `external_facing_network_name`;
  - SR-IOV: `create_sriov_node_policies`, `sriov_node_selector`, NIC vendor/device ID, numVfs,
    priority, deviceType, isRdma, PF and resource names for each side;
  - macvlan: masters and mode.
- **Pipeline:** `ci_image`, `artifacts_expire_in` (1 week).
- **Deployment repository:** `publish_to_deployment_repo` (true), `deployment_branch` (main),
  `rotate_cwc_certificates` (false). There is no deployment_repo input: `DEPLOYMENT_REPO` is always
  `<BNK_REPO_PATH>/bnk-deployment` (the project sits next to `bnk.git`).
- **ArgoCD:** `argocd_namespace` (openshift-gitops), `argocd_project` (default).

## Stages and jobs

`clone-stage` -> `validate` (`validate-inputs`) -> `download` -> `generate` (`generate-manifests`) ->
`publish` (`publish-to-deployment-repo`).

`publish-to-deployment-repo`:
- `rules: if $PUBLISH_TO_DEPLOYMENT_REPO == "true"`;
- `resource_group: deployment-repo`;
- `id_tokens: VAULT_ID_TOKEN: aud: <vault_jwt_audience>`.

Artifacts use `access: developer` (they contain secrets).

### lib.sh (sourced by every script)
- `set -euo pipefail`; `log`, `warn` and `die` helpers; `is_true`.
- `CI_STATE_DIR=$CI_PROJECT_DIR/.ci-state` (mode 700, never part of any artifact). Point
  `HELM_CONFIG_HOME`, `HELM_CACHE_HOME`, `HELM_DATA_HOME` and `HELM_REGISTRY_CONFIG` there.
- `ensure_tools [extra...]`:
  - base tools: curl jq yq helm tar base64; require the Mike Farah variant of yq;
  - if any are missing on an Alpine image:
    - as root: `apk add`;
    - as non-root: rootless `apk add --initdb --root $CI_STATE_DIR/tools --keys-dir /etc/apk/keys
      --repositories-file /etc/apk/repositories --no-cache --no-scripts`. Add `--usermode` only if
      `apk --help` mentions it (apk 3); ignore the harmless "errors updating directory permissions";
    - then add `$root/usr/bin:$root/bin` to `PATH` and **only** `$root/usr/lib` to `LD_LIBRARY_PATH`
      (never `lib/`, which holds musl);
    - reuse an existing install;
  - map commands to packages: yq->yq-go, base64->coreutils;
  - on failure, die with the list of missing tools.
- Registry helpers:
  - `uses_private_registry`;
  - `write_far_key [OUT]`: decode `F5_FAR_AUTH_KEY` (Base64 archive -> extract `cne_pull_64.json`;
    otherwise the value is `cne_pull_64.json` itself), strip whitespace, check it decodes to a JSON
    object, mode 600; default OUT is `<cne_dir>/cne_pull_64.json`;
  - `license_jwt`: print the JWT from `F5_LICENSE_KEY` (whitespace stripped, JWT format checked);
  - `helm_login_far` (user `_json_key_base64`, password from stdin);
  - `helm_login_private`.
- Path helpers: `cne_dir` (`$CI_PROJECT_DIR/f5-big-ip-cne`), `release_dir`, `gitops_dir`
  (`<cne_dir>/gitops`), `vault_dir` (`<cne_dir>/vault`).
- Vault HTTP API helpers (see the Vault section).

### validate.sh
- `storage_class_name` is required.
- MyF5 variables: `F5_FAR_AUTH_KEY` only when the public F5 registry is used (decode it into a temp
  file), `F5_LICENSE_KEY` always. Capture only error messages, never the values.
- Warn if MyF5 files (`*.jwt`, `f5-far-auth-key*.tgz`, `cne_pull_64.json`) are committed to the
  repository: they're unused and remain in the git history.
- TMM mode warnings: label the nodes before ArgoCD syncs.
- Private registry credential checks.
- Publishing: if enabled, require `GIT_USERNAME` / `GIT_PASSWORD`.
- `cne_instance_namespace` must not be core, instances, argocd or f5-cne-core.
- Vault:
  - require `vault_addr`;
  - warn if publishing is off (nothing would write Vault);
  - `VAULT_CACERT` must be a File variable;
  - warn that the license JWT stays in git.

### download.sh
- `ensure_tools`. Log in with Helm to the F5 registry, or to the private registry when one is used.
- `helm pull oci://<registry>/release/<chart> --version <ver>` and extract it.
- Normalize the directory to `f5-bigip-k8s-manifest-<ver>` and make sure
  `bigip-k8s-manifest-<ver>.yaml` exists.
- Write the docs' `get-cne-chart-version.sh` (yq over `.releases[].helm_charts[]`). Use it to resolve the
  versions of `charts/f5-lifecycle-operator` and `utils/f5-cert-gen`.
- Pull both charts. Extract f5-cert-gen to `./cert-gen` and normalize nested paths.
- Write `versions.env`. Remove `cne_pull_64.json`.

### generate.sh -> GitOps tree in `$CNE_DIR/gitops/` (artifact), plus `$CNE_DIR/vault/` in Vault mode

`ensure_tools openssl make python3`: F5's `cert-gen/gen_cert.sh` needs all three. It **fails silently**
without `make` and writes Secrets with empty values.

Every namespaced object gets an explicit `metadata.namespace`, because ArgoCD applies without `-n`.
Every object gets an `argocd.argoproj.io/sync-wave`.

Layout:

```
argocd/bnk-root.yaml                 app-of-apps "bnk-root" (path argocd/apps), applied once by hand
argocd/apps/helm-registry.yaml       ArgoCD repository Secret for the OCI Helm registry (wave -1)
argocd/apps/bnk-flo.yaml             Application: FLO Helm chart
argocd/apps/bnk-core.yaml            Application: core/
argocd/apps/bnk-instance-<ns>.yaml   Application: instances/<ns>/
core/00-namespace.yaml               f5-cne-core (wave -3, sync-options Prune=false,Delete=false)
core/01-cluster-issuer.yaml          waves: self-signed -2, CA Certificate -1, CA ClusterIssuer 0
core/02-pull-secret.yaml             (wave -2)
core/03-flo-scc-privileged.yaml      RoleBinding system:openshift:scc:privileged -> ClusterRole
                                     system:openshift:scc:privileged for SA f5-lifecycle-operator (wave -2)
core/04-sriov-network-node-policies.yaml   (sriov + create_sriov_node_policies; wave -2)
core/20-otel-certs.yaml              (wave 2)
core/21-cwc-license-certs.yaml, core/22-cwc-license-client-certs.yaml   (gen_cert.sh; wave 2)
core/30-license.yaml                 License, operationMode "connected" (wave 3, SkipDryRunOnMissingResource=true)
instances/<ns>/00-namespace.yaml     (wave -3, Prune=false,Delete=false)
instances/<ns>/02-pull-secret.yaml   (wave -2)
instances/<ns>/10-networks.yaml      SriovNetworks or macvlan NADs (wave -1)
instances/<ns>/20-cne-instance.yaml  CNEInstance (wave 0, SkipDryRunOnMissingResource=true)
instances/<ns>/PIPELINE-INFO.txt     source commit, pipeline URL, release, instance
README.md                            what is where, one-time bootstrap, uninstall, secrets warning
```

Details:
- **Pull secret:** build `far-pull-secret` exactly as the docs command does. For a private registry, use
  the provided manifest (`PRIVATE_REGISTRY_PULL_SECRET_MANIFEST`) or build a dockerconfigjson.
  Generate no pull secret for a private registry without auth.
- **CNEInstance edits:**
  - set name/namespace, manifestVersion, wholeCluster/gatewayAPI, telemetry, clusterIssuer, size;
  - registry uri / pull secrets / pull policy;
  - networkAttachments [cluster, external], storage class, feature toggles, MTU / ZEBOS env;
  - SR-IOV: `OPENSHIFT_VFIO_RESOURCE_1/2` = resource names;
  - macvlan: delete the VFIO vars and add `TMM_MAPRES_ADDL_VETHS_ON_DP=TRUE`;
  - always add `ENABLE_K8S_ROUTES=true`, then the extra env;
  - daemonset: drop watchNamespaces;
  - deployment: set watchNamespaces and tmmReplicas;
  - drop `.spec.placement` unless restricting to labeled nodes.
- **CWC:**
  - run `gen_cert.sh -s=api-server -a=f5-spk-cwc.f5-cne-core.svc.cluster.local -n=1`;
  - check that every data value base64-decodes to a PEM block, otherwise die.
- **FLO is deployed by ArgoCD, not rendered by the pipeline:**
  - `bnk-flo` Application:
    - source: `repoURL: <registry>/charts` (no `oci://`), `chart: f5-lifecycle-operator`,
      `targetRevision: <FLO version>`;
    - `helm.releaseName: f5-lifecycle-operator`;
    - `helm.valuesObject`: the docs override values (image repo `<registry>/images`, pull policy,
      `containerPlatform: OCP`, sharedDssm, resources, `global.imagePullSecrets`) **plus
      `skipCertMgr: true`**. ArgoCD renders without cluster access, so the chart's lookup for the
      cert-manager CRDs would fail.
  - `ignoreDifferences` on Secret `external-otelsvr-secret` in f5-cne-core, `/data`, plus
    `RespectIgnoreDifferences=true`. The chart creates a placeholder (lookup is always empty in Argo)
    and cert-manager fills it from `otel-certs.yaml`.
  - Before publishing, the pipeline checks the chart with
    `helm template ... --api-versions config.openshift.io/v1 --values <values>` and discards the output.
- **ArgoCD repository Secret** in `argocd_namespace`:
  - label `argocd.argoproj.io/secret-type: repository`;
  - data: name, `type: helm`, `enableOCI: "true"`, url;
  - username/password: `_json_key_base64` + the `cne_pull_64.json` contents, or the private registry
    credentials;
  - `insecure: "true"` when TLS verify is off.
- **All Applications:**
  - `automated: {prune: true, selfHeal: true}`, `syncOptions: [ServerSideApply=true]`
    (the FLO CRDs are over 256 KB);
  - `retry.limit: -1` with backoff 30s x2, max 5m: the cross-app dependencies (namespace, pull secret,
    SCC, CRDs created later by FLO) resolve through retries;
  - finalizer `resources-finalizer.argocd.argoproj.io` **only** on instance apps, never on bnk-core,
    bnk-flo or bnk-root.
- **Final validation:**
  - every file parses;
  - every namespaced object has a namespace;
  - chmod 600.
- **Job log:** print the Applications, networks and CNEInstance, never Secrets or the registry Secret.

### publish.sh
- Push with `GIT_USERNAME` / `GIT_PASSWORD` through an inline credential helper that reads the
  environment: `git -c credential.helper= -c 'credential.helper=!f() { echo "username=${GIT_USERNAME}"; echo "password=${GIT_PASSWORD}"; }; f'`.
  Never put credentials in a URL, `.git/config` or the log.
- Shallow-clone `deployment_branch`, or create it if the repo or branch is empty.
- Set user.name and user.email in the repository config (`HOME` may be read-only).
- Replace `core/`, `instances/<ns>/`, `argocd/bnk-root.yaml` and `README.md`.
- In `argocd/apps/`, replace only the files this run owns: bnk-core, bnk-flo, helm-registry,
  vault-serviceaccount, bnk-instance-<ns>. Leave other instances untouched.
- Remove the previous script-based layout `<ns>/` if it contains `install.sh` and `PIPELINE-INFO.txt`.
- **Keep the CWC certificates already in the repo** (also look in the legacy `<ns>/cwc-license-*.yaml`):
  - copy their `.data` into the new files, both or none;
  - only if they are valid PEM; replace empty or invalid ones;
  - `rotate_cwc_certificates=true` forces new ones.
- Commit only on changes, with a message naming the version, namespace and pipeline, plus a body with
  the source commit and pipeline URL.
- Retry up to 3 times from a **fresh clone** (the update is idempotent). Run the attempt as
  `set +e; (set -e; publish); rc=$?; set -e`: `set -e` is ignored inside `if`/`||`.
- The final error message points at the first ERROR above; don't blame git credentials.

## HashiCorp Vault option (toggle `use_vault_secrets`, default false)

Inputs:
- `vault_addr` (http://vault.openshift-operators.svc.cluster.local:8200), `vault_namespace` (Enterprise/HCP);
- `vault_jwt_auth_path` (jwt), `vault_jwt_role` (bnk-pipeline), `vault_jwt_audience` (vault);
- `vault_kv_mount` (secret), `vault_kv_path` (bnk);
- `vault_auth_ref` (openshift-operators/vault-auth, an existing VaultAuth referenced cross-namespace);
- `vault_service_account` (vault-secrets-operator-controller-manager, the service account of the existing vault-auth);
- `vault_refresh_after` (1h).

Optional File variable `VAULT_CACERT`.

- **generate** (Vault mode):
  - convert the five generated Secrets (both pull secrets, both CWC secrets, the ArgoCD registry
    Secret) to `secrets.hashicorp.com/v1beta1` `VaultStaticSecret`. Keep the same name, namespace
    and annotations;
  - spec:
    - `vaultAuthRef`, optional `namespace`, `mount`, `type: kv-v2`,
      `path: <kv_path>/<secret name>`, `refreshAfter`;
    - `destination`: name, `create: true`, `overwrite: true`, type, labels from the Secret,
      `transformation.excludeRaw: true`;
  - write the decoded values to `$CNE_DIR/vault/<name>.json` (artifact);
  - if `vault_service_account` != default, create that ServiceAccount in f5-cne-core, the instance
    namespace and the ArgoCD namespace;
  - die if any `kind: Secret` remains in the tree. The license JWT stays: it's `License.spec.jwt`.
- **publish** (Vault mode), before the git push:
  - log in with `VAULT_ID_TOKEN` (POST `auth/<path>/login` `{role, jwt}`), using curl + jq only;
  - keep the token in a header file read with `curl -H @file`, and request bodies in mode-600 files;
    never put either on the command line or in the log;
  - write KV v2 entries only when their content changed;
  - CWC certificates come from Vault if valid, else are moved from the deployment repo's plain Secrets,
    else are new; `rotate_cwc_certificates=true` overwrites.
- **Docs:** Vault setup (KV v2, JWT auth trusting GitLab, role with bound_audiences / bound_claims and a
  policy with create/read/update on `<mount>/data/<path>/*`). Cluster setup (VSO installed; VaultAuth
  `allowedNamespaces` and the Vault role covering f5-cne-core, the instance namespaces and the ArgoCD
  namespace; the service account in each). Caveats when switching modes.

## Shell rules (each of these was a real bug)

- With `pipefail`, never end a pipe with something that stops reading early (`head`, `grep -q`).
  The writer gets SIGPIPE and the job dies with exit 141. Use `sed -n 1p` / `sed -n '1,Np'`, or capture
  into a variable and test with `[[ ... == *pattern* ]]`.
- Don't use `cond && cmd` as the last statement of a loop or function: use `if`.
- In yq multi-document streams, `.x = (a // b)` isn't evaluated per document. Use
  `with(select(...); ...)` for each case.
- Never use an apostrophe inside a single-quoted yq expression.
- Never print secrets: registry passwords, tokens, keys, CI variable values (not even "set (N chars)"
  with the value).

## Testing before declaring done

- Run validate, generate and publish in `alpine/k8s:1.30.2` as a non-root UID (podman), for SR-IOV with
  repo.f5.com and for macvlan with a private registry without auth. Repeat runs to catch flaky pipes.
- Diff the generated YAML against the docs templates.
- Verify the CWC certificates: every value is PEM, both secrets share one CA, `openssl verify` passes,
  the SAN contains `f5-spk-cwc.f5-cne-core.svc.cluster.local`.
- Test publish against a local bare repo (git `url.<file>.insteadOf`):
  - empty repo, legacy layout migration, keep/rotate CWC, second instance, no-change run.
- Vault mode against a Vault dev container: JWT auth with a self-signed token, KV v2, a restricted
  policy. Validate the VaultStaticSecrets with `kubeconform -strict` against the VSO CRD schema.

## README.md

Document:
- the pipeline stages;
- the GitOps layout;
- a table mapping each docs step to its resource, Application and sync wave;
- the FLO-in-ArgoCD notes;
- prerequisites, including OpenShift GitOps needing extra RBAC (e.g. cluster-admin for its application
  controller);
- setup and CI/CD variables;
- the one-time bootstrap (register the deployment repo in ArgoCD, `oc apply -f argocd/bnk-root.yaml`);
- the inputs;
- day-2 operations (change, upgrade, add or remove an instance, CWC rotation);
- the Vault option;
- runner requirements;
- a warning that the deployment repo and the artifacts contain secrets.
