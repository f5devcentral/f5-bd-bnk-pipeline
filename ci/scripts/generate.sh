#!/usr/bin/env bash
# Stage "generate": turn every installation step of the F5 docs into plain
# Kubernetes YAML that ArgoCD applies, in the documented order, without any
# script or manual step.
#
# Output ($CNE_DIR/gitops/, the layout of the deployment repository):
#
#   argocd/bnk-root.yaml               App-of-apps; applied once to ArgoCD (bootstrap)
#   argocd/apps/helm-registry.yaml     ArgoCD credentials for the Helm registry (OCI)
#   argocd/apps/bnk-flo.yaml           Application -> f5-lifecycle-operator Helm chart
#   argocd/apps/bnk-core.yaml          Application -> core/
#   argocd/apps/bnk-instance-<ns>.yaml Application -> instances/<ns>/
#   core/                              Cluster-wide part, shared by all CNE instances:
#                                      cluster issuer, f5-cne-core namespace, pull secret,
#                                      SCC, otel/CWC certificates, SR-IOV node policies, license
#   instances/<ns>/                    One CNE instance: namespace, pull secret, networks,
#                                      CNEInstance
#
# The order of the docs is kept with ArgoCD sync waves; resources whose CRD
# is created later (CNEInstance, License) use SkipDryRunOnMissingResource and
# the Applications retry until the CRD exists.
#
# Templates in ci/templates/ are verbatim copies of the YAML in the F5 docs.
# Every "replace/remove/add" instruction of the docs is applied below with yq.
source "$(dirname "$0")/lib.sh"
# openssl, make and python3: F5's cert-gen/gen_cert.sh (CWC certificates).
ensure_tools openssl make python3

SCRIPTS="$(cd "$(dirname "$0")" && pwd)"
TEMPLATES="$(cd "$SCRIPTS/../templates" && pwd)"
CNE="$(cne_dir)"
RELEASE_DIR="$(release_dir)"
[ -d "$RELEASE_DIR" ] || die "release-manifest directory $RELEASE_DIR not found (download job artifacts missing?)"
# shellcheck disable=SC1091
source "$RELEASE_DIR/versions.env"
cd "$RELEASE_DIR"

CORE_NS=f5-cne-core
OUT="$(gitops_dir)"
CORE="$OUT/core"
INST="$OUT/instances/${CNE_INSTANCE_NAMESPACE}"
APPS="$OUT/argocd/apps"
rm -rf "$OUT"
mkdir -p "$CORE" "$INST" "$APPS"

strip_comment_header() { sed '1{/^# Source:/d}' "$1"; }

# argo WAVE [SYNC_OPTIONS] - add ArgoCD annotations to every document on stdin.
argo() {
  WAVE="$1" OPTS="${2:-}" yq '
      select(. != null)
    | .metadata.annotations["argocd.argoproj.io/sync-wave"] = strenv(WAVE)
    | with(select(strenv(OPTS) != ""); .metadata.annotations["argocd.argoproj.io/sync-options"] = strenv(OPTS))
    '
}
# in_ns NAMESPACE - set .metadata.namespace on every document on stdin.
in_ns() { NS="$1" yq 'select(. != null) | .metadata.namespace = strenv(NS)'; }

# ------------------------------------------------------------ derived values
if [ "${TMM_MODE}" = "daemonset" ]; then WHOLE_CLUSTER=true; else WHOLE_CLUSTER=false; fi
if [ "$WHOLE_CLUSTER" = "true" ]; then EFFECTIVE_GATEWAY_API=true; else EFFECTIVE_GATEWAY_API="${GATEWAY_API}"; fi

if [ "${NETWORK_MODE}" = "sriov" ]; then
  CLUSTER_NET="${CLUSTER_FACING_NETWORK_NAME:-${CNE_INSTANCE_NAMESPACE}-cluster-facing}"
  EXTERNAL_NET="${EXTERNAL_FACING_NETWORK_NAME:-${CNE_INSTANCE_NAMESPACE}-external-facing}"
else
  CLUSTER_NET="${CLUSTER_FACING_NETWORK_NAME:-cluster-facing}"
  EXTERNAL_NET="${EXTERNAL_FACING_NETWORK_NAME:-external-facing}"
fi

# Pull secret: far-pull-secret (F5 AR), <name> (private + auth), none (private, no auth)
if uses_private_registry; then
  if is_true "${PRIVATE_REGISTRY_REQUIRES_AUTH}"; then
    PULL_SECRET_NAME="${PRIVATE_REGISTRY_PULL_SECRET_NAME}"
  else
    PULL_SECRET_NAME=""
  fi
  IMAGES_REPO="${CNE_REPO}/images"
  REGISTRY_URI="${CNE_REPO}"
else
  PULL_SECRET_NAME="far-pull-secret"
  IMAGES_REPO="${FAR_REGISTRY}/images"
  REGISTRY_URI="${FAR_REGISTRY}"
fi

export CLUSTER_ISSUER_NAME CERT_MANAGER_NAMESPACE PULL_SECRET_NAME IMAGES_REPO REGISTRY_URI \
  IMAGE_PULL_POLICY FLO_SHARED_DSSM FLO_CPU_LIMIT FLO_MEMORY_LIMIT FLO_CPU_REQUEST FLO_MEMORY_REQUEST \
  CNE_INSTANCE_NAME CNE_INSTANCE_NAMESPACE CNE_RELEASE_MANIFEST_VERSION WHOLE_CLUSTER \
  EFFECTIVE_GATEWAY_API DEPLOYMENT_SIZE STORAGE_CLASS_NAME TELEMETRY_LOGGING_ENABLED \
  TELEMETRY_METRICS_ENABLED DYNAMIC_ROUTING_ENABLED FIREWALL_ACL_ENABLED CORE_COLLECTION_ENABLED \
  ENV_DISCOVERY_ENABLED ENV_DISCOVERY_STOP_ON_FAIL ENV_DISCOVERY_RUN_AFTER_SUCCESS TMM_DEFAULT_MTU \
  ZEBOS_STATE DEMO_MODE MAINTENANCE_MODE TMM_REPLICAS CLUSTER_NET EXTERNAL_NET \
  SRIOV_CLUSTER_FACING_RESOURCE SRIOV_EXTERNAL_FACING_RESOURCE

# Sync waves (lower first; ArgoCD waits for each wave to be healthy).
#  -3 namespaces
#  -2 pull secrets, SCC binding, SR-IOV node policies, self-signed issuer
#  -1 CA certificate                  0 CA cluster issuer
#   2 otel + CWC certificates
#   3 license (CRD created by FLO with the CNE core)
#  F5 Lifecycle Operator: its own Application (bnk-flo, Helm chart); it
#  retries until bnk-core has created the namespace, pull secret and SCC.
#  instance: -3 namespace, -2 pull secret, -1 networks, 0 CNEInstance

# ==========================================================================
# 1. Namespaces (docs: kubectl create namespace ...)
# ==========================================================================
log "Namespaces"
for pair in "$CORE:$CORE_NS" "$INST:$CNE_INSTANCE_NAMESPACE"; do
  NS="${pair#*:}" yq -n '.apiVersion = "v1" | .kind = "Namespace" | .metadata.name = strenv(NS)' \
    | argo -3 "Prune=false,Delete=false" > "${pair%%:*}/00-namespace.yaml"
done

# ==========================================================================
# 2. Cluster issuer (docs: Install and configure cert-manager > Create a cluster issuer)
#    OpenShift's bundled cert-manager must already be installed.
# ==========================================================================
if is_true "${CREATE_CLUSTER_ISSUER}"; then
  log "core/01-cluster-issuer.yaml"
  strip_comment_header "$TEMPLATES/f5-cne-cluster-issuer.yaml" | yq '
      (select(.kind == "Certificate") | .metadata.namespace) = strenv(CERT_MANAGER_NAMESPACE)
    | (select(.kind == "ClusterIssuer" and .metadata.name == "f5-cne-internal-ca") | .metadata.name) = strenv(CLUSTER_ISSUER_NAME)
    | .metadata.annotations["argocd.argoproj.io/sync-wave"] = "0"
    | with(select(.kind == "Certificate"); .metadata.annotations["argocd.argoproj.io/sync-wave"] = "-1")
    | with(select(.kind == "ClusterIssuer" and .spec.selfSigned != null); .metadata.annotations["argocd.argoproj.io/sync-wave"] = "-2")
    ' > "$CORE/01-cluster-issuer.yaml"
fi

# ==========================================================================
# 3. Pull secret (docs: Create a pull-secret manifest), in f5-cne-core and in
#    the CNE-instance namespace.
# ==========================================================================
if [ -n "$PULL_SECRET_NAME" ]; then
  log "Pull secret ${PULL_SECRET_NAME}"
  PULL_SECRET_TMP="$(mktemp)"
  if ! uses_private_registry; then
    write_far_key
    # Exactly the command from the docs (run from the release-manifest directory).
    cat <<EOF > "$PULL_SECRET_TMP"
---
apiVersion: v1
kind: Secret
metadata:
  name: far-pull-secret
data:
  .dockerconfigjson: $(echo '{"auths": {"'"${FAR_REGISTRY}"'": {"auth": "'$(echo "_json_key_base64:$(cat ../cne_pull_64.json)" | base64 -w 0)'"}}}' \
    | base64 -w 0)
type: kubernetes.io/dockerconfigjson
EOF
    rm -f "$CNE/cne_pull_64.json"
  elif read_secret PRIVATE_REGISTRY_PULL_SECRET_MANIFEST >/dev/null; then
    # Manifest provided by the private registry; enforce the configured name.
    read_secret PRIVATE_REGISTRY_PULL_SECRET_MANIFEST \
      | yq '.metadata.name = strenv(PULL_SECRET_NAME) | del(.metadata.namespace)' > "$PULL_SECRET_TMP"
  else
    # "If your registry can't provide you with a pull-secret manifest, see
    #  Pull an Image from a Private Registry" -> build the dockerconfigjson.
    REG_HOST="$(private_registry_host)"
    AUTH="$(printf '%s:%s' "$PRIVATE_REGISTRY_USERNAME" "$PRIVATE_REGISTRY_PASSWORD" | base64 -w 0)"
    DOCKERCFG="$(jq -cn --arg h "$REG_HOST" --arg a "$AUTH" '{auths: {($h): {auth: $a}}}' | base64 -w 0)"
    cat <<EOF > "$PULL_SECRET_TMP"
apiVersion: v1
kind: Secret
metadata:
  name: ${PULL_SECRET_NAME}
data:
  .dockerconfigjson: ${DOCKERCFG}
type: kubernetes.io/dockerconfigjson
EOF
  fi
  in_ns "$CORE_NS" < "$PULL_SECRET_TMP" | argo -2 > "$CORE/02-pull-secret.yaml"
  in_ns "$CNE_INSTANCE_NAMESPACE" < "$PULL_SECRET_TMP" | argo -2 > "$INST/02-pull-secret.yaml"
  rm -f "$PULL_SECRET_TMP"
fi

# ==========================================================================
# 4. (OpenShift) privileged SCC for the f5-lifecycle-operator service account.
#    Same RoleBinding that "oc adm policy add-scc-to-user privileged
#    -n f5-cne-core -z f5-lifecycle-operator" creates.
# ==========================================================================
log "core/03-flo-scc-privileged.yaml"
cat <<EOF | argo -2 > "$CORE/03-flo-scc-privileged.yaml"
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: system:openshift:scc:privileged
  namespace: ${CORE_NS}
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: ClusterRole
  name: system:openshift:scc:privileged
subjects:
- kind: ServiceAccount
  name: f5-lifecycle-operator
  namespace: ${CORE_NS}
EOF

# ==========================================================================
# 5. F5 Lifecycle Operator: installed by ArgoCD from the Helm registry
#    ("helm install" equivalent) with the override values of the docs.
#    -> argocd/apps/bnk-flo.yaml (built in section 12)
#    -> argocd/apps/helm-registry.yaml (ArgoCD credentials for the registry)
# ==========================================================================
log "F5 Lifecycle Operator ${FLO_VERSION} (Helm chart deployed by ArgoCD)"
if uses_private_registry; then CHART_REGISTRY="${CNE_REPO}"; else CHART_REGISTRY="${FAR_REGISTRY}"; fi
export CHART_REPO="${CHART_REGISTRY}/charts" FLO_VERSION
FLO_VALUES="$(mktemp)"
strip_comment_header "$TEMPLATES/f5-lifecycle-operator-override-values.yaml" | yq '
    .image.repository = strenv(IMAGES_REPO)
  | .image.pullPolicy = strenv(IMAGE_PULL_POLICY)
  | .containerPlatform = "OCP"
  | .sharedDssm = env(FLO_SHARED_DSSM)
  | .resources.limits.cpu = strenv(FLO_CPU_LIMIT)
  | .resources.limits.memory = strenv(FLO_MEMORY_LIMIT)
  | .resources.requests.cpu = strenv(FLO_CPU_REQUEST)
  | .resources.requests.memory = strenv(FLO_MEMORY_REQUEST)
  | .global.imagePullSecrets = (
      (strenv(PULL_SECRET_NAME) | select(. != "") | [{"name": .}]) // []
    )
  # ArgoCD renders charts without cluster access ("lookup" returns nothing):
  # skip the "are the cert-manager CRDs installed?" lookup of the chart. cert-manager
  # is a prerequisite, and the cluster issuer is synced before FLO.
  | .skipCertMgr = true
  ' > "$FLO_VALUES"

# Check the chart renders with these values (schema, required values) now,
# rather than in ArgoCD. The output is discarded.
FLO_RENDERED="$(helm template f5-lifecycle-operator "f5-lifecycle-operator-${FLO_VERSION}.tgz" \
  --namespace "$CORE_NS" --api-versions config.openshift.io/v1 --values "$FLO_VALUES")" \
  || die "f5-lifecycle-operator ${FLO_VERSION} does not render with the generated values"
[[ "$FLO_RENDERED" == *"kind: Deployment"* ]] \
  || die "f5-lifecycle-operator ${FLO_VERSION} rendered no Deployment with the generated values"
unset FLO_RENDERED

# ArgoCD repository credentials for the OCI Helm registry holding the chart.
export REG_USER="" REG_PASS="" REG_INSECURE=false
if ! uses_private_registry; then
  write_far_key
  REG_USER="_json_key_base64"
  REG_PASS="$(tr -d '[:space:]' < "$CNE/cne_pull_64.json")"
  rm -f "$CNE/cne_pull_64.json"
elif is_true "${PRIVATE_REGISTRY_REQUIRES_AUTH}"; then
  REG_USER="${PRIVATE_REGISTRY_USERNAME}"
  REG_PASS="${PRIVATE_REGISTRY_PASSWORD}"
fi
is_true "${PRIVATE_REGISTRY_TLS_VERIFY}" || { uses_private_registry && REG_INSECURE=true; }

# ==========================================================================
# 6. Certificates for the Prometheus-scraping endpoint (docs: otel-certs.yaml)
# ==========================================================================
log "core/20-otel-certs.yaml"
strip_comment_header "$TEMPLATES/otel-certs.yaml" \
  | yq '.spec.issuerRef.name = strenv(CLUSTER_ISSUER_NAME)' \
  | in_ns "$CORE_NS" | argo 2 > "$CORE/20-otel-certs.yaml"

# ==========================================================================
# 7. CWC API TLS credentials (f5-cert-gen chart, extracted by the download job)
#    The publish job keeps the certificates already in the deployment
#    repository, so they are not rotated on every run.
# ==========================================================================
log "core/21-cwc-license-certs.yaml, core/22-cwc-license-client-certs.yaml (cert-gen/gen_cert.sh)"
[ -f cert-gen/gen_cert.sh ] || die "cert-gen/gen_cert.sh not found (f5-cert-gen chart missing from download artifacts)"
rm -f cwc-license-certs.yaml cwc-license-client-certs.yaml
sh cert-gen/gen_cert.sh \
  -s=api-server \
  -a=f5-spk-cwc.f5-cne-core.svc.cluster.local \
  -n=1
for pair in cwc-license-certs.yaml:21 cwc-license-client-certs.yaml:22; do
  f="${pair%%:*}"
  [ -s "$f" ] || die "gen_cert.sh did not create $f"
  # gen_cert.sh does not stop on errors: check every value is a PEM block.
  # (Decode into a variable: "| grep -q" can SIGPIPE base64 under pipefail.)
  for key in $(yq -N '.data | keys | .[]' "$f"); do
    pem="$(KEY="$key" yq -N '.data[strenv(KEY)] // ""' "$f" | base64 -d 2>/dev/null || true)"
    [[ "$pem" == *"-----BEGIN "* ]] \
      || die "gen_cert.sh produced an empty or invalid ${key} in $f (see its output above)"
  done
  unset pem
  in_ns "$CORE_NS" < "$f" | argo 2 > "$CORE/${pair#*:}-$f"
  rm -f "$f"
done

# ==========================================================================
# 8. SR-IOV node policies (cluster-wide, openshift-sriov-network-operator)
# ==========================================================================
if [ "${NETWORK_MODE}" = "sriov" ] && is_true "${CREATE_SRIOV_NODE_POLICIES}"; then
  log "core/04-sriov-network-node-policies.yaml"
  export SEL_KEY="${SRIOV_NODE_SELECTOR%%=*}" SEL_VAL="${SRIOV_NODE_SELECTOR#*=}" \
    SRIOV_NIC_VENDOR SRIOV_NIC_DEVICE_ID SRIOV_NUM_VFS SRIOV_PRIORITY SRIOV_DEVICE_TYPE SRIOV_IS_RDMA
  for side in CLUSTER EXTERNAL; do
    pf_var="SRIOV_${side}_FACING_PF"; res_var="SRIOV_${side}_FACING_RESOURCE"
    PF="${!pf_var}" RES="${!res_var}" \
    POLICY_NAME="$(printf '%s' "${!res_var}" | tr '_' '-' | tr '[:upper:]' '[:lower:]')" \
    yq '
        .metadata.name = strenv(POLICY_NAME)
      | .spec.deviceType = strenv(SRIOV_DEVICE_TYPE)
      | .spec.isRdma = env(SRIOV_IS_RDMA)
      | .spec.nicSelector.deviceID = strenv(SRIOV_NIC_DEVICE_ID)
      | .spec.nicSelector.vendor = strenv(SRIOV_NIC_VENDOR)
      | .spec.nicSelector.pfNames = [strenv(PF)]
      | .spec.nodeSelector = {strenv(SEL_KEY): strenv(SEL_VAL)}
      | .spec.numVfs = env(SRIOV_NUM_VFS)
      | .spec.priority = env(SRIOV_PRIORITY)
      | .spec.resourceName = strenv(RES)
      ' <(strip_comment_header "$TEMPLATES/sriov-network-node-policy.yaml") \
      | argo -2 | { echo '---'; cat; }
  done > "$CORE/04-sriov-network-node-policies.yaml"
fi

# ==========================================================================
# 9. MULTUS network attachments of the CNE instance
# ==========================================================================
log "instances/${CNE_INSTANCE_NAMESPACE}/10-networks.yaml (${NETWORK_MODE})"
for side in CLUSTER EXTERNAL; do
  name_var="${side}_NET"
  if [ "${NETWORK_MODE}" = "sriov" ]; then
    res_var="SRIOV_${side}_FACING_RESOURCE"
    NAME="${!name_var}" RES="${!res_var}" yq '
        .metadata.name = strenv(NAME)
      | .spec.networkNamespace = strenv(CNE_INSTANCE_NAMESPACE)
      | .spec.resourceName = strenv(RES)
      ' <(strip_comment_header "$TEMPLATES/sriov-network.yaml")
  else
    master_var="MACVLAN_${side}_FACING_MASTER"
    CONFIG="$(jq -nc --arg n "${!name_var}" --arg m "${!master_var}" --arg mode "$MACVLAN_MODE" \
      '{cniVersion: "0.3.1", name: $n, type: "macvlan", master: $m, mode: $mode, ipam: {}}')" \
    NAME="${!name_var}" yq '
        .metadata.name = strenv(NAME)
      | .metadata.namespace = strenv(CNE_INSTANCE_NAMESPACE)
      | .spec.config = strenv(CONFIG)
      | .spec.config style="single"
      ' <(strip_comment_header "$TEMPLATES/network-attachment-definition.yaml")
  fi | argo -1 | { echo '---'; cat; }
done > "$INST/10-networks.yaml"

# ==========================================================================
# 10. CNEInstance (docs: Create a manifest for the CNE-instance workloads)
# ==========================================================================
log "instances/${CNE_INSTANCE_NAMESPACE}/20-cne-instance.yaml"
export WATCH_NS_JSON TMM_EXTRA_ENV_JSON
WATCH_NS_JSON="$(jq -nc --arg s "${WATCH_NAMESPACES}" \
  '$s | split(",") | map(gsub("^\\s+|\\s+$"; "")) | map(select(length > 0))')"
TMM_EXTRA_ENV_JSON="$(jq -nc --arg s "${TMM_EXTRA_ENV}" \
  '$s | split(";") | map(select(length > 0)) | map(capture("^(?<name>[^=]+)=(?<value>.*)$"))')"
export ADDITIONAL_TMM_ENV_JSON
if [ "${NETWORK_MODE}" = "sriov" ]; then
  # OPENSHIFT_VFIO_RESOURCE_<INDEX> follow the order of .spec.networkAttachments
  ADDITIONAL_TMM_ENV_JSON='[]'
else
  ADDITIONAL_TMM_ENV_JSON='[{"name":"TMM_MAPRES_ADDL_VETHS_ON_DP","value":"TRUE"}]'
fi
export IS_SRIOV=false; [ "${NETWORK_MODE}" = "sriov" ] && IS_SRIOV=true
export RESTRICT_TMM=false
if [ "$WHOLE_CLUSTER" != "true" ] && is_true "${RESTRICT_TMM_TO_LABELED_NODES}"; then RESTRICT_TMM=true; fi

strip_comment_header "$TEMPLATES/cne-instance.yaml" | yq '
    .metadata.name = strenv(CNE_INSTANCE_NAME)
  | .metadata.namespace = strenv(CNE_INSTANCE_NAMESPACE)
  | .spec.manifestVersion = strenv(CNE_RELEASE_MANIFEST_VERSION)
  | .spec.wholeCluster = env(WHOLE_CLUSTER)
  | .spec.product.gatewayAPI = env(EFFECTIVE_GATEWAY_API)
  | .spec.telemetry.loggingSubsystem.enabled = env(TELEMETRY_LOGGING_ENABLED)
  | .spec.telemetry.metricSubsystem.enabled = env(TELEMETRY_METRICS_ENABLED)
  | .spec.certificate.clusterIssuer = strenv(CLUSTER_ISSUER_NAME)
  | .spec.deploymentSize = strenv(DEPLOYMENT_SIZE)
  | .spec.registry.uri = strenv(REGISTRY_URI)
  | .spec.registry.imagePullSecrets = ((strenv(PULL_SECRET_NAME) | select(. != "") | [{"name": .}]) // [])
  | .spec.registry.imagePullPolicy = strenv(IMAGE_PULL_POLICY)
  | .spec.networkAttachments = [strenv(CLUSTER_NET), strenv(EXTERNAL_NET)]
  | .spec.storageClassName = strenv(STORAGE_CLASS_NAME)
  | .spec.dynamicRouting.enabled = env(DYNAMIC_ROUTING_ENABLED)
  | .spec.firewallACL.enabled = env(FIREWALL_ACL_ENABLED)
  | .spec.coreCollection.enabled = env(CORE_COLLECTION_ENABLED)
  | .spec.advanced.envDiscovery.enabled = env(ENV_DISCOVERY_ENABLED)
  | .spec.advanced.envDiscovery.stopOnFail = env(ENV_DISCOVERY_STOP_ON_FAIL)
  | .spec.advanced.envDiscovery.runAfterSuccess = env(ENV_DISCOVERY_RUN_AFTER_SUCCESS)
  | .spec.advanced.demoMode.enabled = env(DEMO_MODE)
  | .spec.advanced.maintenanceMode.enabled = env(MAINTENANCE_MODE)
  | (.spec.advanced.cneController.env[] | select(.name == "TMM_DEFAULT_MTU") | .value) = strenv(TMM_DEFAULT_MTU)
  | (.spec.advanced.tmm.env[] | select(.name == "TMM_DEFAULT_MTU") | .value) = strenv(TMM_DEFAULT_MTU)
  | (.spec.advanced.tmm.env[] | select(.name == "ZEBOS_STATE") | .value) = strenv(ZEBOS_STATE)
  | (.spec.advanced.tmm.env[] | select(.name == "OPENSHIFT_VFIO_RESOURCE_1") | .value) = strenv(SRIOV_CLUSTER_FACING_RESOURCE)
  | (.spec.advanced.tmm.env[] | select(.name == "OPENSHIFT_VFIO_RESOURCE_2") | .value) = strenv(SRIOV_EXTERNAL_FACING_RESOURCE)

  # Daemon-set mode: remove watchNamespaces and the (ignored) node selector.
  # Deployment mode: list tenant namespaces, set tmmReplicas.
  | (select(env(WHOLE_CLUSTER) == true) | del(.spec.watchNamespaces)) // .
  | (select(env(WHOLE_CLUSTER) == false) | .spec.watchNamespaces = env(WATCH_NS_JSON) | .spec.tmmReplicas = env(TMM_REPLICAS)) // .
  # Did not label TMM nodes / daemon-set mode -> remove the node selector.
  | (select(env(RESTRICT_TMM) == false) | del(.spec.placement)) // .

  # No SR-IOV operator: delete OPENSHIFT_VFIO_RESOURCE_<INDEX>, add TMM_MAPRES_ADDL_VETHS_ON_DP.
  | (select(env(IS_SRIOV) == false) | del(.spec.advanced.tmm.env[] | select(.name | test("^OPENSHIFT_VFIO_RESOURCE_")))) // .
  | .spec.advanced.tmm.env += env(ADDITIONAL_TMM_ENV_JSON)
  # OpenShift: ENABLE_K8S_ROUTES=true
  | .spec.advanced.tmm.env += [{"name": "ENABLE_K8S_ROUTES", "value": "true"}]
  # Additional user-supplied TMM env vars (e.g. TMM_ENFORCE_SINGLE_NUMA_NODE)
  | .spec.advanced.tmm.env += env(TMM_EXTRA_ENV_JSON)
  # Normalise YAML style (block lists, unquoted keys, quoted env values)
  | (.spec | ...) style=""
  | .spec.networkAttachments style=""
  | .spec.advanced.tmm.env[].value style="double"
  | .spec.advanced.cneController.env[].value style="double"
  ' | argo 0 "SkipDryRunOnMissingResource=true" > "$INST/20-cne-instance.yaml"

# ==========================================================================
# 11. Cluster license (docs: Create a manifest for the cluster license).
#     Connected mode. Its CRD is created by FLO together with the CNE core.
# ==========================================================================
log "core/30-license.yaml"
log "License key from the F5_LICENSE_KEY CI/CD variable"
F5_LICENSE_JWT_VALUE="$(license_jwt)"
export F5_LICENSE_JWT_VALUE
strip_comment_header "$TEMPLATES/f5-cne-cluster-license.yaml" | yq '
    .spec.operationMode = "connected"
  | .spec.operationMode style="double"
  | .spec.jwt = strenv(F5_LICENSE_JWT_VALUE)
  | .spec.jwt style="double"
  ' | in_ns "$CORE_NS" | argo 3 "SkipDryRunOnMissingResource=true" > "$CORE/30-license.yaml"
unset F5_LICENSE_JWT_VALUE

# ==========================================================================
# 12. ArgoCD Applications
# ==========================================================================
log "argocd/ (Applications)"
export ARGOCD_NAMESPACE ARGOCD_PROJECT CORE_NS
export REPO_URL="https://${DEPLOYMENT_REPO}.git" REVISION="${DEPLOYMENT_BRANCH}"
# app NAME PATH DEST_NS [finalizer]
app() {
  NAME="$1" APP_PATH="$2" DEST_NS="$3" FINALIZER="${4:-}" yq -n '
      .apiVersion = "argoproj.io/v1alpha1"
    | .kind = "Application"
    | .metadata.name = strenv(NAME)
    | .metadata.namespace = strenv(ARGOCD_NAMESPACE)
    | with(select(strenv(FINALIZER) != ""); .metadata.finalizers = [strenv(FINALIZER)])
    | .spec.project = strenv(ARGOCD_PROJECT)
    | .spec.source.repoURL = strenv(REPO_URL)
    | .spec.source.targetRevision = strenv(REVISION)
    | .spec.source.path = strenv(APP_PATH)
    | .spec.destination.server = "https://kubernetes.default.svc"
    | .spec.destination.namespace = strenv(DEST_NS)
    | .spec.syncPolicy.automated = {"prune": true, "selfHeal": true}
    | .spec.syncPolicy.syncOptions = ["ServerSideApply=true"]
    | .spec.syncPolicy.retry.limit = -1
    | .spec.syncPolicy.retry.backoff = {"duration": "30s", "factor": 2, "maxDuration": "5m"}
    '
}
# Core: no finalizer, deleting the Application never uninstalls FLO/CRDs.
app bnk-core core "$CORE_NS" > "$APPS/bnk-core.yaml"

# F5 Lifecycle Operator: Helm chart from the OCI registry, installed by ArgoCD.
# No finalizer: deleting the Application does not delete the CRDs (and with
# them every CNEInstance). The chart creates a placeholder
# external-otelsvr-secret when the Secret does not exist yet (Helm lookup,
# always empty in ArgoCD); cert-manager then issues the real certificate into
# it (core/20-otel-certs.yaml), so ArgoCD must not put the placeholder back.
export FLO_VALUES
app bnk-flo "" "$CORE_NS" | yq '
    del(.spec.source.path)
  | .spec.source.repoURL = strenv(CHART_REPO)
  | .spec.source.chart = "f5-lifecycle-operator"
  | .spec.source.targetRevision = strenv(FLO_VERSION)
  | .spec.source.helm.releaseName = "f5-lifecycle-operator"
  | .spec.source.helm.valuesObject = load(strenv(FLO_VALUES))
  | .spec.syncPolicy.syncOptions += ["RespectIgnoreDifferences=true"]
  | .spec.ignoreDifferences = [{"kind": "Secret", "name": "external-otelsvr-secret",
                                "namespace": strenv(CORE_NS), "jsonPointers": ["/data"]}]
  ' > "$APPS/bnk-flo.yaml"
rm -f "$FLO_VALUES"

# ArgoCD repository for the Helm registry (OCI), with its credentials.
# Synced by the root Application before the Applications (wave -1).
yq -n '
    .apiVersion = "v1"
  | .kind = "Secret"
  | .metadata.name = "bnk-helm-registry"
  | .metadata.namespace = strenv(ARGOCD_NAMESPACE)
  | .metadata.labels["argocd.argoproj.io/secret-type"] = "repository"
  | .metadata.annotations["argocd.argoproj.io/sync-wave"] = "-1"
  | .type = "Opaque"
  | .data.name = ("bnk-helm-registry" | @base64)
  | .data.type = ("helm" | @base64)
  | .data.enableOCI = ("true" | @base64)
  | .data.url = (strenv(CHART_REPO) | @base64)
  | with(select(strenv(REG_USER) != "");
      .data.username = (strenv(REG_USER) | @base64) | .data.password = (strenv(REG_PASS) | @base64))
  | with(select(strenv(REG_INSECURE) == "true"); .data.insecure = ("true" | @base64))
  ' > "$APPS/helm-registry.yaml"
unset REG_PASS
# Instance: deleting its Application (file) uninstalls the CNE instance.
app "bnk-instance-${CNE_INSTANCE_NAMESPACE}" "instances/${CNE_INSTANCE_NAMESPACE}" "$CNE_INSTANCE_NAMESPACE" \
  resources-finalizer.argocd.argoproj.io > "$APPS/bnk-instance-${CNE_INSTANCE_NAMESPACE}.yaml"
# Root app-of-apps: applied once by hand (bootstrap), then manages argocd/apps.
app bnk-root argocd/apps "$ARGOCD_NAMESPACE" > "$OUT/argocd/bnk-root.yaml"

if is_true "${USE_VAULT_SECRETS:-false}"; then
  SECRETS_NOTE="**Secrets are in HashiCorp Vault** (\`${VAULT_KV_MOUNT}/${VAULT_KV_PATH}/*\`, synced by the Vault Secrets Operator through VaultStaticSecrets). The license JWT (\`core/30-license.yaml\`) is still in this repository: keep it private."
else
  SECRETS_NOTE="**This repository contains secrets** (registry pull secret, license JWT, CWC private keys): keep it private."
fi
cat > "$OUT/README.md" <<EOF
# BIG-IP Next for Kubernetes on OpenShift: GitOps repository

Generated by the BNK pipeline (\`${CI_PROJECT_PATH:-bnk}\`). **Do not edit by hand**: each pipeline run
replaces \`core/\`, \`argocd/\` and its own \`instances/<namespace>/\` folder.

| Path | Content | ArgoCD Application |
|---|---|---|
| \`argocd/bnk-root.yaml\` | App-of-apps that manages everything in \`argocd/apps/\` | \`bnk-root\` (applied once) |
| \`argocd/apps/bnk-flo.yaml\` | F5 Lifecycle Operator Helm chart \`${CHART_REPO}/f5-lifecycle-operator:${FLO_VERSION}\` with the override values of the docs | \`bnk-flo\` |
| \`argocd/apps/helm-registry.yaml\` | ArgoCD repository credentials for \`${CHART_REPO}\` (OCI Helm registry) | managed by \`bnk-root\` |
| \`core/\` | Cluster issuer, \`${CORE_NS}\` namespace, pull secret, SCC, otel/CWC certificates, SR-IOV node policies, license | \`bnk-core\` |
| \`instances/<namespace>/\` | One CNE instance: namespace, pull secret, networks, \`CNEInstance\` | \`bnk-instance-<namespace>\` |

## One-time setup

1. Prerequisites on the cluster: OpenShift GitOps (ArgoCD), the cert-manager Operator for Red Hat
   OpenShift, the SR-IOV Network Operator (SR-IOV mode), a ReadWriteMany storage class, and the TMM
   nodes labeled \`app=f5-tmm\`.
2. ArgoCD must be able to create cluster-scoped resources (CRDs, ClusterRoles, ClusterIssuers,
   SR-IOV policies) and resources in \`${CORE_NS}\`, \`${CERT_MANAGER_NAMESPACE}\`, the instance
   namespaces and \`openshift-sriov-network-operator\`.
3. Register this repository in ArgoCD (Settings > Repositories) with read-only credentials.
   The Helm registry (\`${CHART_REPO}\`) is registered automatically from \`argocd/apps/helm-registry.yaml\`,
   and the ArgoCD repo-server must be able to reach it.
4. \`oc apply -f argocd/bnk-root.yaml\`

After that, every pipeline run is deployed by ArgoCD automatically. Applications retry until
the CRDs created by F5 Lifecycle Operator exist, so the first sync takes several minutes.

## Uninstalling a CNE instance

Delete \`argocd/apps/bnk-instance-<namespace>.yaml\` and \`instances/<namespace>/\` from this
repository. ArgoCD deletes the instance's resources. The namespace itself is kept.

${SECRETS_NOTE}
EOF

cat > "$INST/PIPELINE-INFO.txt" <<EOF
Generated by the BNK pipeline. Do not edit by hand: the next run replaces this folder.

Source project:   ${CI_PROJECT_PATH:-}
Source commit:    ${CI_COMMIT_SHA:-}
Pipeline:         ${CI_PIPELINE_URL:-}
Release:          ${CNE_RELEASE_MANIFEST_VERSION} (F5 Lifecycle Operator ${FLO_VERSION})
Instance:         ${CNE_INSTANCE_NAME} (namespace ${CNE_INSTANCE_NAMESPACE}, ${TMM_MODE} mode, ${NETWORK_MODE})
EOF

# ==========================================================================
# 12b. (use_vault_secrets) Secrets -> VaultStaticSecrets
#      The values go to $(vault_dir)/<name>.json, written to Vault by the
#      publish job; the repository only gets VaultStaticSecret resources (same
#      name, namespace and sync wave), synced by the Vault Secrets Operator.
# ==========================================================================
VAULT_OUT="$(vault_dir)"
rm -rf "$VAULT_OUT"
if is_true "${USE_VAULT_SECRETS:-false}"; then
  log "Vault: VaultStaticSecrets (${VAULT_KV_MOUNT}/${VAULT_KV_PATH}, VaultAuth ${VAULT_AUTH_REF})"
  mkdir -p "$VAULT_OUT"; chmod 700 "$VAULT_OUT"
  export VAULT_AUTH_REF VAULT_NAMESPACE VAULT_KV_MOUNT VAULT_KV_PATH VAULT_REFRESH_AFTER

  # to_vault SECRET_FILE: replace the Secret by a VaultStaticSecret; the Vault
  # entry is named after the Secret (both pull secrets share one entry).
  to_vault() {
    local f="$1" name
    [ "$(yq -N '.kind' "$f")" = "Secret" ] || die "to_vault: ${f#"$OUT"/} is not a single Secret"
    name="$(yq -N '.metadata.name' "$f")"
    ( umask 077; yq -o json '.data // {} | with_entries(.value |= @base64d)' "$f" > "$VAULT_OUT/${name}.json" )
    SRC="$f" VNAME="$name" yq -n '
        load(strenv(SRC)) as $s
      | .apiVersion = "secrets.hashicorp.com/v1beta1"
      | .kind = "VaultStaticSecret"
      | .metadata.name = $s.metadata.name
      | .metadata.namespace = $s.metadata.namespace
      | .metadata.annotations = $s.metadata.annotations
      | .spec.vaultAuthRef = strenv(VAULT_AUTH_REF)
      | with(select(strenv(VAULT_NAMESPACE) != ""); .spec.namespace = strenv(VAULT_NAMESPACE))
      | .spec.mount = strenv(VAULT_KV_MOUNT)
      | .spec.type = "kv-v2"
      | .spec.path = strenv(VAULT_KV_PATH) + "/" + strenv(VNAME)
      | .spec.refreshAfter = strenv(VAULT_REFRESH_AFTER)
      | .spec.destination.name = $s.metadata.name
      | .spec.destination.create = true
      | .spec.destination.overwrite = true
      | .spec.destination.type = ($s.type // "Opaque")
      | with(select($s.metadata.labels != null); .spec.destination.labels = $s.metadata.labels)
      | .spec.destination.transformation.excludeRaw = true
      ' > "$f.vss"
    mv "$f.vss" "$f"
    echo "  ${f#"$OUT"/} -> ${VAULT_KV_MOUNT}/${VAULT_KV_PATH}/${name}"
  }
  for f in "$CORE/02-pull-secret.yaml" "$INST/02-pull-secret.yaml" \
           "$CORE/21-cwc-license-certs.yaml" "$CORE/22-cwc-license-client-certs.yaml" \
           "$APPS/helm-registry.yaml"; do
    if [ -f "$f" ]; then to_vault "$f"; fi
  done

  # The VaultAuth service account must exist in each namespace that uses it.
  if [ "${VAULT_SERVICE_ACCOUNT}" != "default" ]; then
    for pair in "$CORE/01-vault-serviceaccount.yaml:$CORE_NS" \
                "$INST/01-vault-serviceaccount.yaml:$CNE_INSTANCE_NAMESPACE" \
                "$APPS/vault-serviceaccount.yaml:$ARGOCD_NAMESPACE"; do
      SA="$VAULT_SERVICE_ACCOUNT" NS="${pair##*:}" yq -n '
          .apiVersion = "v1" | .kind = "ServiceAccount"
        | .metadata.name = strenv(SA) | .metadata.namespace = strenv(NS)' \
        | argo -2 > "${pair%:*}"
    done
  fi
  # Nothing secret may be left in the GitOps tree, except the license JWT
  # (License.spec.jwt is a field of the License resource, not a Secret).
  left="$(grep -rl '^kind: Secret$' "$OUT" || true)"
  [ -z "$left" ] || die "Secrets left in the GitOps tree with use_vault_secrets=true: ${left//$'\n'/ }"
fi

# ==========================================================================
# 13. Validate
# ==========================================================================
log "Validating generated YAML"
while IFS= read -r f; do
  yq -e 'true' "$f" >/dev/null || die "${f#"$OUT"/} is not valid YAML"
  # Every namespaced object must carry its namespace (ArgoCD applies without -n).
  missing="$(yq -N 'select(.metadata.namespace == null and
      (.kind | test("^(Namespace|ClusterIssuer|ClusterRole|ClusterRoleBinding|CustomResourceDefinition)$") | not))
      | .kind + "/" + .metadata.name' "$f")"
  [ -z "$missing" ] || die "${f#"$OUT"/}: no namespace on ${missing//$'\n'/, }"
  echo "  ok  ${f#"$OUT"/}"
done < <(find "$OUT" -name '*.yaml' | sort)
find "$OUT" -type f -exec chmod 600 {} +

log "Generated GitOps tree in ${OUT#"${CI_PROJECT_DIR:-$PWD}"/}"
find "$OUT" -type f | sed "s#^$OUT/#  #" | sort
for f in "$APPS"/bnk-*.yaml "$INST/10-networks.yaml" "$INST/20-cne-instance.yaml"; do
  printf '\n----- %s -----\n' "${f#"$OUT"/}"; cat "$f"
done
