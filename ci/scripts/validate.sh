#!/usr/bin/env bash
# Cross-input validation that spec:inputs (type/options/regex) cannot express.
source "$(dirname "$0")/lib.sh"

errors=0
err() { printf '\033[1;31mERROR: %s\033[0m\n' "$*" >&2; errors=$((errors + 1)); }

log "Validating pipeline inputs and CI/CD variables"

if [[ "${BNK_REPO_PATH:-}" =~ ^[A-Za-z0-9.-]+(:[0-9]+)?(/[A-Za-z0-9._-]+)+$ ]] && [[ "${BNK_REPO_PATH}" != *.git ]]; then
  log "Repositories: https://${BNK_REPO_PATH}/bnk.git, https://${DEPLOYMENT_REPO}.git"
else
  err "The BNK_REPO_PATH CI/CD variable must be <host>/<group> where bnk.git lives, without https:// and without /bnk.git (e.g. gitlab.example.com/my-group); got '${BNK_REPO_PATH:-}'."
fi

[ -n "${STORAGE_CLASS_NAME}" ] \
  || err "storage_class_name is required (a storage class supporting ReadWriteMany)."

# Files downloaded from MyF5: masked CI/CD variables F5_FAR_AUTH_KEY and
# F5_LICENSE_KEY (see lib.sh). F5 Artifact Registry is contacted unless a
# private registry is used (it must already hold the charts/images).
# Only error messages are captured, never the values.
if ! uses_private_registry; then
  KEY_TMP="$(mktemp)"
  if msg="$(write_far_key "$KEY_TMP" 2>&1)"; then
    log "F5 Artifact Registry key: F5_FAR_AUTH_KEY CI/CD variable"
  else
    err "${msg##*ERROR: }"
  fi
  rm -f "$KEY_TMP"
fi
if msg="$(license_jwt 2>&1 >/dev/null)"; then
  log "License key: F5_LICENSE_KEY CI/CD variable"
else
  err "${msg##*ERROR: }"
fi
# They must not be committed: warn about leftovers (only file names are shown).
ROOT="$(repo_root)"
LEFT="$(find "$ROOT" \( -path "$ROOT/.git" -o -path "$(cne_dir)" -o -path "$CI_STATE_DIR" \) -prune -o -type f \
          \( -name '*.jwt' -o -name 'f5-far-auth-key*.tgz' -o -name 'cne_pull_64.json' \) -print | sed "s|^$ROOT/||")"
[ -z "$LEFT" ] \
  || warn "MyF5 files are committed to this repository and are not used (the pipeline reads F5_FAR_AUTH_KEY / F5_LICENSE_KEY): remove them, and keep in mind they stay in the git history: ${LEFT//$'\n'/ }"

if [ "${TMM_MODE}" = "daemonset" ]; then
  warn "Daemon-set mode: TMM pods are only scheduled on nodes labeled app=f5-tmm; label them before ArgoCD syncs the instance."
  is_true "${GATEWAY_API}" \
    || warn "Daemon-set mode: .spec.product.gatewayAPI will be forced to true (F5 docs)."
else
  [ -n "${WATCH_NAMESPACES// /}" ] \
    || err "Deployment mode requires watch_namespaces (tenant namespaces served by this BNK instance)."
  if is_true "${RESTRICT_TMM_TO_LABELED_NODES}"; then
    warn "restrict_tmm_to_labeled_nodes=true: TMM only runs on nodes labeled app=f5-tmm; label them before ArgoCD syncs the instance."
  fi
  [ "${TMM_REPLICAS}" -ge 1 ] 2>/dev/null || err "tmm_replicas must be >= 1."
fi

if uses_private_registry; then
  log "Private artifact registry: ${CNE_REPO}"
  if is_true "${PRIVATE_REGISTRY_REQUIRES_AUTH}"; then
    [ "${PRIVATE_REGISTRY_PULL_SECRET_NAME}" != "far-pull-secret" ] \
      || err "private_registry_pull_secret_name cannot be far-pull-secret (reserved for F5 Artifact Registry)."
    if ! read_secret PRIVATE_REGISTRY_PULL_SECRET_MANIFEST >/dev/null; then
      [ -n "${PRIVATE_REGISTRY_USERNAME:-}" ] && [ -n "${PRIVATE_REGISTRY_PASSWORD:-}" ] \
        || err "Set PRIVATE_REGISTRY_PULL_SECRET_MANIFEST, or PRIVATE_REGISTRY_USERNAME and PRIVATE_REGISTRY_PASSWORD."
    fi
  fi
else
  log "F5 Artifact Registry: ${CNE_REPO}"
fi

if [ "${NETWORK_MODE}" = "sriov" ]; then
  [ "${SRIOV_CLUSTER_FACING_RESOURCE}" != "${SRIOV_EXTERNAL_FACING_RESOURCE}" ] \
    || warn "Cluster-facing and external-facing SR-IOV resource names are identical."
fi

if is_true "${MAINTENANCE_MODE}"; then
  warn "maintenance_mode=true: enabling it before installation prevents any component from being installed."
fi
if is_true "${DEMO_MODE}"; then
  warn "demo_mode=true forces the deployment size to Tiny."
fi

if is_true "${PUBLISH_TO_DEPLOYMENT_REPO:-false}"; then
  log "Deployment repository: ${DEPLOYMENT_REPO} (${DEPLOYMENT_BRANCH}): core/, instances/${CNE_INSTANCE_NAMESPACE}/, argocd/"
  [ -n "${GIT_USERNAME:-}" ] && [ -n "${GIT_PASSWORD:-}" ] \
    || err "publish_to_deployment_repo=true requires the GIT_USERNAME and GIT_PASSWORD CI/CD variables (write access to ${DEPLOYMENT_REPO})."
fi

if is_true "${USE_VAULT_SECRETS:-false}"; then
  log "Secrets in HashiCorp Vault: ${VAULT_ADDR:-?} (${VAULT_KV_MOUNT}/${VAULT_KV_PATH}), VaultAuth ${VAULT_AUTH_REF}"
  [ -n "${VAULT_ADDR}" ] || err "use_vault_secrets=true requires vault_addr."
  is_true "${PUBLISH_TO_DEPLOYMENT_REPO:-false}" \
    || warn "use_vault_secrets=true but publish_to_deployment_repo=false: nothing is written to Vault (the publish job writes the secrets)."
  [ -z "${VAULT_CACERT:-}" ] || [ -f "${VAULT_CACERT}" ] \
    || err "VAULT_CACERT must be a CI/CD variable of type File (CA bundle of the Vault server)."
  warn "use_vault_secrets=true: the license JWT stays in the deployment repository (License.spec.jwt is a field of the License resource, not a Secret)."
fi

case "${CNE_INSTANCE_NAMESPACE}" in
  core|instances|argocd|f5-cne-core)
    err "cne_instance_namespace cannot be ${CNE_INSTANCE_NAMESPACE} (reserved by the GitOps layout / the CNE core)." ;;
esac

[ "$errors" -eq 0 ] || die "$errors validation error(s)."
log "Inputs OK"
