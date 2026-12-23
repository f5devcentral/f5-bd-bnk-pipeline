#!/usr/bin/env bash
# Stage "download": every file and Helm chart required by the installation.
#
# Docs pages implemented:
#   - Download the release manifest and create its companion script
#   - Before you begin (CNE_REPO + Helm registry login)
#   - Prepare the CNE core and install FLO (f5-lifecycle-operator and f5-cert-gen charts)
#
# cert-manager is NOT downloaded: OpenShift's bundled cert-manager Operator is
# assumed to be installed. The MyF5 files (f5-far-auth-key.tgz / license JWT)
# come from the F5_FAR_AUTH_KEY / F5_LICENSE_KEY CI/CD variables.
#
# Charts are pulled from F5 Artifact Registry, except when a private artifact
# registry is used: then they are pulled from the private registry (CNE_REPO),
# which must already hold them, as the docs do for air-gapped clusters.
source "$(dirname "$0")/lib.sh"
ensure_tools

CNE="$(cne_dir)"
mkdir -p "$CNE"
cd "$CNE"

# ------------------------------------------------------------ registry login
if uses_private_registry; then
  SRC_REPO="${CNE_REPO}"
  helm_login_private
else
  SRC_REPO="${FAR_REGISTRY}"
  write_far_key
  helm_login_far
fi
log "Charts are pulled from oci://${SRC_REPO}"

# --------------------------------------------- release-manifest chart (pseudo chart)
log "Downloading release-manifest chart ${CNE_CHART} ${CNE_RELEASE_MANIFEST_VERSION}"
helm pull "oci://${SRC_REPO}/release/${CNE_CHART}" --version "${CNE_RELEASE_MANIFEST_VERSION}"

TGZ="${CNE_CHART}-${CNE_RELEASE_MANIFEST_VERSION}.tgz"
[ -f "$TGZ" ] || die "$TGZ not found after helm pull"
TOP="$(tar -tzf "$TGZ" | sed -n 1p | cut -d/ -f1)"
tar zxvf "$TGZ"
RELEASE_DIR="$(release_dir)"
if [ "$CNE/$TOP" != "$RELEASE_DIR" ]; then
  # The docs call the extracted directory f5-bigip-k8s-manifest-<VERSION>;
  # normalise the name in case the archive uses the bare chart name.
  rm -rf "$RELEASE_DIR"
  mv "$CNE/$TOP" "$RELEASE_DIR"
fi
MANIFEST="$(release_manifest)"
if [ ! -f "$MANIFEST" ]; then
  found="$(find "$RELEASE_DIR" -name "bigip-k8s-manifest-*.yaml" | sed -n 1p)"
  [ -n "$found" ] || die "release manifest bigip-k8s-manifest-${CNE_RELEASE_MANIFEST_VERSION}.yaml not found in $TGZ"
  cp "$found" "$MANIFEST"
fi
log "Release manifest: $MANIFEST"

# --------------------------------------- companion script get-cne-chart-version.sh
cat <<'EOF' > "$RELEASE_DIR/get-cne-chart-version.sh"
#!/bin/sh

# To run this script:
# ./get-cne-chart-version.sh <CHART_NAME>
# or
# ./get-cne-chart-version.sh <CHART_FILEPATH>
#
# Example (chart located in the charts directory; specify only the chart name):
# ./get-cne-chart-version.sh cwc
#
# Example (chart located in a directory other than charts; specify the chart's filepath):
# ./get-cne-chart-version.sh utils/f5-cert-gen

# Ensure CNE_RELEASE_MANIFEST_VERSION is set
if [ -z "${CNE_RELEASE_MANIFEST_VERSION:-}" ]; then
  echo "Error: CNE_RELEASE_MANIFEST_VERSION is not set. Please set this environment variable and try again." >&2
  exit 1
fi

case "$1" in
    */*) chart_path="$1" ;;
      *) chart_path="charts/$1" ;;
esac

CHART_PATH="$chart_path" \
  yq -r '
    .releases[]
    | select(.version == env(CNE_RELEASE_MANIFEST_VERSION))
    | .helm_charts[]
    | select(.name == env(CHART_PATH))
    | .version
  ' bigip-k8s-manifest-$CNE_RELEASE_MANIFEST_VERSION.yaml
EOF
chmod +x "$RELEASE_DIR/get-cne-chart-version.sh"

# --------------------------------------------------------------- F5 charts
cd "$RELEASE_DIR"
FLO_VERSION="$(./get-cne-chart-version.sh f5-lifecycle-operator)"
CERTGEN_VERSION="$(./get-cne-chart-version.sh utils/f5-cert-gen)"
[ -n "$FLO_VERSION" ] && [ "$FLO_VERSION" != "null" ] \
  || die "charts/f5-lifecycle-operator not listed for release ${CNE_RELEASE_MANIFEST_VERSION} in $MANIFEST"
[ -n "$CERTGEN_VERSION" ] && [ "$CERTGEN_VERSION" != "null" ] \
  || die "utils/f5-cert-gen not listed for release ${CNE_RELEASE_MANIFEST_VERSION} in $MANIFEST"

log "Downloading f5-lifecycle-operator ${FLO_VERSION}"
helm pull "oci://${SRC_REPO}/charts/f5-lifecycle-operator" --version "$FLO_VERSION"

log "Downloading f5-cert-gen ${CERTGEN_VERSION}"
helm pull "oci://${SRC_REPO}/utils/f5-cert-gen" --version "$CERTGEN_VERSION"
tar zxvf "f5-cert-gen-${CERTGEN_VERSION}.tgz"
# The docs state extraction creates ./cert-gen; normalise if the archive nests it
# (e.g. f5-cert-gen/cert-gen/gen_cert.sh).
if [ ! -f cert-gen/gen_cert.sh ]; then
  GEN="$(tar -tzf "f5-cert-gen-${CERTGEN_VERSION}.tgz" | grep '/gen_cert\.sh$' | sed -n 1p)"
  [ -n "$GEN" ] || die "gen_cert.sh not found in f5-cert-gen-${CERTGEN_VERSION}.tgz"
  rm -rf cert-gen && mv "$(dirname "$GEN")" cert-gen
  TOPDIR="${GEN%%/*}"
  [ "$TOPDIR" = "cert-gen" ] || rm -rf "$TOPDIR"
fi
[ -f cert-gen/gen_cert.sh ] || die "cert-gen/gen_cert.sh not found in f5-cert-gen-${CERTGEN_VERSION}.tgz"

# Record resolved versions for the next jobs.
cat > "$RELEASE_DIR/versions.env" <<EOF
CNE_RELEASE_MANIFEST_VERSION=${CNE_RELEASE_MANIFEST_VERSION}
FLO_VERSION=${FLO_VERSION}
CERTGEN_VERSION=${CERTGEN_VERSION}
EOF

# The service-account key must not be published as an artifact.
rm -f "$CNE/cne_pull_64.json"

log "Downloaded files"
find "$CNE" -maxdepth 2 -type f -name '*.tgz' -o -maxdepth 2 -name '*.yaml' -type f | sort
