#!/usr/bin/env bash
# Shared helpers for the BNK (Host) on OpenShift pipeline.
# Sourced by validate.sh, download.sh and generate.sh.
set -euo pipefail
# pipefail: never end a pipe with a command that stops reading early ("head",
# "grep -q"): the writer gets SIGPIPE and the job fails with exit code 141.
# Use "sed -n 1p" / "sed -n '1,Np'", or test a captured variable instead.

log()  { printf '\n\033[1;34m==> %s\033[0m\n' "$*"; }
warn() { printf '\033[1;33mWARNING: %s\033[0m\n' "$*" >&2; }
die()  { printf '\033[1;31mERROR: %s\033[0m\n' "$*" >&2; exit 1; }

is_true() { case "${1:-}" in true|TRUE|True|1|yes) return 0 ;; *) return 1 ;; esac; }

# BNK_REPO_PATH (CI/CD variable) = <host>/<group> of this repository (bnk.git).
# The deployment repository sits next to it: <BNK_REPO_PATH>/bnk-deployment.
BNK_REPO_PATH="${BNK_REPO_PATH:-}"
BNK_REPO_PATH="${BNK_REPO_PATH//[[:space:]]/}"   # whitespace pasted with the value
DEPLOYMENT_REPO="${BNK_REPO_PATH}/bnk-deployment"

# On OpenShift the job runs as an arbitrary non-root UID whose HOME is often
# not writable: keep Helm state in the build directory (outside the
# published artifact paths, since it holds registry credentials).
CI_STATE_DIR="${CI_PROJECT_DIR:-$PWD}/.ci-state"
mkdir -p "$CI_STATE_DIR"
chmod 700 "$CI_STATE_DIR"
export HELM_CONFIG_HOME="${HELM_CONFIG_HOME:-$CI_STATE_DIR/helm/config}"
export HELM_CACHE_HOME="${HELM_CACHE_HOME:-$CI_STATE_DIR/helm/cache}"
export HELM_DATA_HOME="${HELM_DATA_HOME:-$CI_STATE_DIR/helm/data}"
export HELM_REGISTRY_CONFIG="${HELM_REGISTRY_CONFIG:-$HELM_CONFIG_HOME/registry/config.json}"

# Tools every job needs; jobs pass extra ones to ensure_tools (e.g. openssl).
CI_BASE_TOOLS=(curl jq yq helm tar base64)

# apk package that provides a command.
apk_pkg() {
  case "$1" in
    yq) echo yq-go ;;
    base64) echo coreutils ;;
    *) echo "$1" ;;
  esac
}

missing_tools() {
  local t
  for t in "$@"; do command -v "$t" >/dev/null 2>&1 || echo "$t"; done
}

# Check the CLI tools a job needs ($@ = extra commands besides CI_BASE_TOOLS).
# Tools missing from ci_image are installed from the image's signed Alpine
# packages: as root with a normal "apk add"; as non-root (OpenShift arbitrary
# UID, where "apk add" fails with "Unable to lock database") with apk user
# mode into $CI_STATE_DIR/tools, which is added to PATH.
ensure_tools() {
  local tools=("${CI_BASE_TOOLS[@]}" "$@") missing pkgs=() t
  local root="$CI_STATE_DIR/tools"
  if [ -d "$root/usr/bin" ]; then
    export PATH="$root/usr/bin:$root/bin:$PATH"
    # Only usr/lib: lib/ holds the package's musl, which must not replace the image's.
    export LD_LIBRARY_PATH="$root/usr/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
  fi
  mapfile -t missing < <(missing_tools "${tools[@]}")
  if [ "${#missing[@]}" -gt 0 ] && command -v apk >/dev/null 2>&1; then
    for t in "${missing[@]}"; do pkgs+=("$(apk_pkg "$t")"); done
    if [ "$(id -u)" = 0 ]; then
      log "Installing missing tools with apk: ${pkgs[*]}"
      apk add --no-cache --quiet "${pkgs[@]}"
    else
      log "Installing missing tools with apk (rootless, into ${root#"$(repo_root)"/}): ${pkgs[*]}"
      # apk 3 needs --usermode to run as non-root; apk 2 has no such option.
      local usermode=()
      [[ "$(apk --help 2>&1)" == *--usermode* ]] && usermode=(--usermode)
      # "errors updating directory permissions" is expected without root and harmless.
      apk add "${usermode[@]}" --initdb --root "$root" \
        --keys-dir /etc/apk/keys --repositories-file /etc/apk/repositories \
        --no-cache --no-scripts --quiet "${pkgs[@]}" 2>&1 \
        | { grep -v 'errors updating directory permissions' >&2 || true; } || true
      export PATH="$root/usr/bin:$root/bin:$PATH"
      export LD_LIBRARY_PATH="$root/usr/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
    fi
    mapfile -t missing < <(missing_tools "${tools[@]}")
  fi
  [ "${#missing[@]}" -eq 0 ] \
    || die "missing tools in image ${CI_JOB_IMAGE:-}: ${missing[*]}. Use a ci_image that contains them, or an Alpine-based one that can reach its package repositories."
  # The F5 docs require the Mike Farah variant of yq.
  grep -qi mikefarah <<<"$(yq --version 2>&1)" || die "yq must be the Mike Farah variant (https://github.com/mikefarah/yq)"
}

# A CI/CD variable can be of type "File" (value = path) or "Variable" (value =
# content). Print the content in both cases.
read_secret() {
  local val="${!1:-}"
  [ -n "$val" ] || return 1
  if [ -f "$val" ]; then cat "$val"; else printf '%s' "$val"; fi
}

# F5 Artifact Registry (fixed address, not an input).
FAR_REGISTRY="repo.f5.com"

# A private artifact registry is used when CNE_REPO is not F5 Artifact Registry.
uses_private_registry() { [ "${CNE_REPO%%/*}" != "${FAR_REGISTRY}" ]; }

# Host part (registry) of CNE_REPO, e.g. registry.company.com/f5-big-ip-cne -> registry.company.com
private_registry_host() { printf '%s' "${CNE_REPO%%/*}"; }

# "F5 BIG-IP Cloud-Native Edition directory" (e.g. f5-big-ip-cne)
cne_dir() { printf '%s' "${CI_PROJECT_DIR:-$PWD}/${CNE_DIR:-f5-big-ip-cne}"; }

# "release-manifest directory": created by extracting
# f5-bigip-k8s-manifest-<VERSION>.tgz inside the CNE directory.
release_dir() { printf '%s' "$(cne_dir)/${CNE_CHART}-${CNE_RELEASE_MANIFEST_VERSION}"; }

# Release manifest file inside the release-manifest directory.
release_manifest() { printf '%s' "$(release_dir)/bigip-k8s-manifest-${CNE_RELEASE_MANIFEST_VERSION}.yaml"; }

# GitOps tree generated for ArgoCD (layout of the deployment repository).
gitops_dir() { printf '%s' "$(cne_dir)/gitops"; }

# use_vault_secrets: values the publish job writes to Vault, one JSON object
# (KV v2 data) per secret: <vault_dir>/<name>.json -> <mount>/<kv_path>/<name>.
vault_dir() { printf '%s' "$(cne_dir)/vault"; }

# ---------------------------------------------------------------------------
# HashiCorp Vault HTTP API (curl + jq; no vault CLI needed).
# The token and request bodies are kept in files (never in command arguments
# or the job log). VAULT_CACERT (optional CI/CD variable, File type): CA
# bundle of the Vault server.
# ---------------------------------------------------------------------------
VAULT_RESP="$CI_STATE_DIR/vault-response.json"
VAULT_TOKEN_HEADER="$CI_STATE_DIR/vault-token.header"

# vault_api METHOD API_PATH [BODY_FILE] -> prints the HTTP status; body in $VAULT_RESP
vault_api() {
  local args=(-sS -o "$VAULT_RESP" -w '%{http_code}' -X "$1" -H "X-Vault-Request: true")
  [ -s "$VAULT_TOKEN_HEADER" ] && args+=(-H "@$VAULT_TOKEN_HEADER")
  [ -n "${VAULT_NAMESPACE:-}" ] && args+=(-H "X-Vault-Namespace: ${VAULT_NAMESPACE}")
  [ -n "${VAULT_CACERT:-}" ] && args+=(--cacert "$VAULT_CACERT")
  [ $# -ge 3 ] && args+=(-H "Content-Type: application/json" --data-binary "@$3")
  : > "$VAULT_RESP"; chmod 600 "$VAULT_RESP"
  curl "${args[@]}" "${VAULT_ADDR%/}/v1/$2" || echo 000
}
vault_errors() { jq -r '(.errors // []) | join("; ")' "$VAULT_RESP" 2>/dev/null || true; }

# Log in with the GitLab ID token (id_tokens: VAULT_ID_TOKEN) and a JWT role.
vault_login() {
  [ -n "${VAULT_ID_TOKEN:-}" ] || die "VAULT_ID_TOKEN is not set (id_tokens of the job in .gitlab-ci.yml)"
  local req code; req="$(mktemp)"; chmod 600 "$req"
  jq -n '{role: env.VAULT_JWT_ROLE, jwt: env.VAULT_ID_TOKEN}' > "$req"
  rm -f "$VAULT_TOKEN_HEADER"
  code="$(vault_api POST "auth/${VAULT_JWT_AUTH_PATH}/login" "$req")"; rm -f "$req"
  [ "$code" = 200 ] || die "Vault login to ${VAULT_ADDR} (auth/${VAULT_JWT_AUTH_PATH}, role ${VAULT_JWT_ROLE}) failed: HTTP ${code} $(vault_errors)"
  ( umask 077; printf 'X-Vault-Token: %s\n' "$(jq -r .auth.client_token "$VAULT_RESP")" > "$VAULT_TOKEN_HEADER" )
  : > "$VAULT_RESP"
  log "Logged in to Vault ${VAULT_ADDR} (role ${VAULT_JWT_ROLE})"
}

kv_api_path() { printf '%s/data/%s/%s' "${VAULT_KV_MOUNT}" "${VAULT_KV_PATH}" "$1"; }

# kv_get NAME OUT_FILE -> 0 and the data (JSON object) in OUT_FILE, 1 if absent.
kv_get() {
  local code; code="$(vault_api GET "$(kv_api_path "$1")")"
  case "$code" in
    200) ( umask 077; jq '.data.data // {}' "$VAULT_RESP" > "$2" ); : > "$VAULT_RESP"; return 0 ;;
    404) return 1 ;;
    *) die "Vault read of $(kv_api_path "$1") failed: HTTP ${code} $(vault_errors)" ;;
  esac
}

# kv_put NAME DATA_FILE (JSON object): writes a new version.
kv_put() {
  local req code; req="$(mktemp)"; chmod 600 "$req"
  jq '{data: .}' "$2" > "$req"
  code="$(vault_api POST "$(kv_api_path "$1")" "$req")"; rm -f "$req"
  [ "$code" = 200 ] || [ "$code" = 204 ] || die "Vault write of $(kv_api_path "$1") failed: HTTP ${code} $(vault_errors)"
}

# kv_put_if_changed NAME DATA_FILE: only writes when the content differs, so
# KV versions (and the operator's re-syncs) only change on real changes.
kv_put_if_changed() {
  local cur; cur="$(mktemp)"; chmod 600 "$cur"
  if kv_get "$1" "$cur" && [ "$(jq -S . "$cur")" = "$(jq -S . "$2")" ]; then
    echo "  unchanged  ${VAULT_KV_MOUNT}/${VAULT_KV_PATH}/$1"
  else
    kv_put "$1" "$2"
    echo "  written    ${VAULT_KV_MOUNT}/${VAULT_KV_PATH}/$1"
  fi
  rm -f "$cur"
}

# True when every value of the JSON object in $1 is a PEM block.
kv_valid_pem() { jq -e 'length > 0 and all(.[]; type == "string" and test("-----BEGIN "))' "$1" >/dev/null 2>&1; }

repo_root() { printf '%s' "${CI_PROJECT_DIR:-$PWD}"; }

# ---------------------------------------------------------------------------
# Files downloaded from MyF5. They are never committed to git: they come from
# masked CI/CD variables (type Variable or File):
#   F5_FAR_AUTH_KEY  F5 Artifact Registry service-account key: f5-far-auth-key.tgz
#                    encoded in Base64 (base64 -i f5-far-auth-key.tgz), or the
#                    contents of the cne_pull_64.json inside that archive.
#                    Only needed with F5 Artifact Registry (not a private registry).
#   F5_LICENSE_KEY   License key (JWT), the contents of the .jwt file from MyF5.
# ---------------------------------------------------------------------------

# "Move and extract the archive file for your F5 Artifact Registry
# service-account key": write cne_pull_64.json (to $1, by default to the CNE
# directory, where the F5 docs expect it).
write_far_key() {
  local out="${1:-}" val tmp key
  if [ -z "$out" ]; then mkdir -p "$(cne_dir)"; out="$(cne_dir)/cne_pull_64.json"; fi
  val="$(read_secret F5_FAR_AUTH_KEY)" \
    || die "The F5_FAR_AUTH_KEY CI/CD variable is required with F5 Artifact Registry: f5-far-auth-key.tgz from MyF5 encoded in Base64 (base64 -i f5-far-auth-key.tgz), or the contents of the cne_pull_64.json inside it."
  val="${val//[[:space:]]/}"
  tmp="$(mktemp -d)"; chmod 700 "$tmp"
  # A Base64-encoded archive decodes to gzip data; cne_pull_64.json decodes to JSON.
  if printf '%s' "$val" | base64 -d > "$tmp/decoded" 2>/dev/null && gzip -t "$tmp/decoded" 2>/dev/null; then
    if ! tar -xzf "$tmp/decoded" -C "$tmp" 2>/dev/null; then
      rm -rf "$tmp"; die "F5_FAR_AUTH_KEY decodes to a gzip file that is not a valid f5-far-auth-key.tgz."
    fi
    key="$(find "$tmp" -type f -name cne_pull_64.json | sed -n 1p)"
    if [ -z "$key" ]; then rm -rf "$tmp"; die "F5_FAR_AUTH_KEY: cne_pull_64.json not found inside the archive."; fi
    ( umask 077; tr -d '[:space:]' < "$key" > "$out" )
  else
    ( umask 077; printf '%s' "$val" > "$out" )
  fi
  rm -rf "$tmp"
  # cne_pull_64.json is a Base64-encoded JSON object.
  if ! base64 -d < "$out" 2>/dev/null | jq -e 'type == "object"' >/dev/null 2>&1; then
    rm -f "$out"
    die "F5_FAR_AUTH_KEY is neither f5-far-auth-key.tgz encoded in Base64 nor the contents of cne_pull_64.json (a Base64-encoded JSON key)."
  fi
  chmod 600 "$out"
}

# Print the license key (JWT) from F5_LICENSE_KEY.
license_jwt() {
  local v
  v="$(read_secret F5_LICENSE_KEY)" \
    || die "The F5_LICENSE_KEY CI/CD variable is required: the license key (JWT) downloaded from MyF5, i.e. the contents of the .jwt file (e.g. SFA-XXXXXXX-F5-subscription.jwt)."
  v="${v//[[:space:]]/}"
  [[ "$v" =~ ^[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]*$ ]] \
    || die "F5_LICENSE_KEY does not look like a JWT license key (three dot-separated Base64url parts)."
  printf '%s' "$v"
}

# "Log in to F5 Artifact Registry with Helm" (docs: Before you begin)
helm_login_far() {
  local dir; dir="$(cne_dir)"
  log "Logging in to F5 Artifact Registry (${FAR_REGISTRY}) with Helm"
  helm registry login "${FAR_REGISTRY}" \
    --username _json_key_base64 \
    --password-stdin < "$dir/cne_pull_64.json"
}

# "Log in to your private artifact registry with Helm"
helm_login_private() {
  uses_private_registry || return 0
  is_true "${PRIVATE_REGISTRY_REQUIRES_AUTH}" || return 0
  [ -n "${PRIVATE_REGISTRY_USERNAME:-}" ] && [ -n "${PRIVATE_REGISTRY_PASSWORD:-}" ] \
    || die "PRIVATE_REGISTRY_USERNAME / PRIVATE_REGISTRY_PASSWORD CI/CD variables are required to log in to $(private_registry_host)"
  local insecure=()
  is_true "${PRIVATE_REGISTRY_TLS_VERIFY}" || insecure=(--insecure)
  log "Logging in to private artifact registry ($(private_registry_host)) with Helm"
  printf '%s' "$PRIVATE_REGISTRY_PASSWORD" | helm registry login "$(private_registry_host)" \
    "${insecure[@]}" --username "$PRIVATE_REGISTRY_USERNAME" --password-stdin
}

# "get-cne-chart-version.sh" equivalent used inside the pipeline.
# $1 = chart name (charts/<name>) or path (utils/f5-cert-gen); $2 = manifest file
chart_version() {
  local chart_path manifest="$2"
  case "$1" in */*) chart_path="$1" ;; *) chart_path="charts/$1" ;; esac
  CHART_PATH="$chart_path" yq -r '
      .releases[]
      | select(.version == env(CNE_RELEASE_MANIFEST_VERSION))
      | .helm_charts[]
      | select(.name == env(CHART_PATH))
      | .version' "$manifest"
}
