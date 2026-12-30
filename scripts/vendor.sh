#!/usr/bin/env bash
# Regenerate the vendored manifests from their pinned versions.
#
#   scripts/vendor.sh            rewrite the vendored files in place
#   scripts/vendor.sh --check    change nothing; fail if any file is stale
#
# Set          Version comes from
# calico       gitops/infrastructure/calico/helmrelease.yaml (and vars.yml, asserted equal)
# gateway-api  gitops/infrastructure/nginx-gateway-fabric/ocirepository.yaml
# ceph-csi     scripts/vendor-versions.env
#
# To upgrade: change the version, run this, commit both together. CI runs
# --check on every PR (.github/workflows/vendor-check.yml).
#
# Needs: helm, kubectl, git, curl. Works with macOS's bash 3.2.
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."

case "${1:-}" in
  "") check=false ;;
  --check) check=true ;;
  *) echo "usage: scripts/vendor.sh [--check]" >&2; exit 2 ;;
esac

die() { echo "error: $*" >&2; exit 1; }

# read_pin FILE KEY — the value of the single `KEY: "vX.Y.Z"` line in FILE.
read_pin() {
  local v
  v=$(sed -nE "s/^ *$2: *\"?(v?[0-9]+\.[0-9]+\.[0-9]+)\"? *(#.*)?$/\1/p" "$1")
  [[ $v =~ ^v?[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "expected exactly one '$2: X.Y.Z' in $1, got: '${v}'"
  echo "$v"
}

calico=$(read_pin gitops/infrastructure/calico/helmrelease.yaml version)
calico_ansible=$(read_pin ansible/inventory/group_vars/all/vars.yml calico_version)
ngf=$(read_pin gitops/infrastructure/nginx-gateway-fabric/ocirepository.yaml tag)
# shellcheck source=scripts/vendor-versions.env
. scripts/vendor-versions.env
ceph=${CEPH_CSI_OPERATOR_VERSION:?}

# Ansible primes Calico and Flux adopts it, so both must name one version (ADR-0016).
[ "$calico" = "$calico_ansible" ] ||
  die "Calico versions differ: helmrelease.yaml has $calico, vars.yml has $calico_ansible"

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

# with_header FILE RENDERED_FROM BODY — FILE's own comment header, with its
# "Rendered from" line refreshed, followed by BODY.
with_header() {
  grep -q '^# Rendered from: ' "$1" || die "$1 has no '# Rendered from:' header line"
  sed '/^# Rendered from: /,$d' "$1"
  echo "# Rendered from: $2"
  cat "$3"
}

gen_calico() {
  local f=gitops/crds/calico/crds.yaml
  helm template calico-crds crd.projectcalico.org.v1 \
    --repo https://docs.tigera.io/calico/charts --version "$calico" > "$tmp/calico.body"
  grep -q '^kind: CustomResourceDefinition' "$tmp/calico.body" || die "Calico: no CRDs rendered"
  with_header "$f" "crd.projectcalico.org.v1 $calico" "$tmp/calico.body" > "$tmp/out/$f"
}

gen_gateway_api() {
  local f=gitops/crds/gateway-api/crds.yaml bundle
  kubectl kustomize \
    "https://github.com/nginx/nginx-gateway-fabric/config/crd/gateway-api/standard?ref=v${ngf#v}" > "$tmp/gw.body"
  grep -q '^kind: CustomResourceDefinition' "$tmp/gw.body" || die "Gateway API: no CRDs rendered"
  bundle=$(sed -nE 's/^ *gateway\.networking\.k8s\.io\/bundle-version: *(v[0-9.]+)$/\1/p' "$tmp/gw.body" | sort -u)
  [[ $bundle =~ ^v[0-9.]+$ ]] || die "Gateway API: expected one bundle version, got: '$bundle'"
  with_header "$f" "nginx-gateway-fabric v${ngf#v} (Gateway API bundle $bundle)" "$tmp/gw.body" > "$tmp/out/$f"
}

# Upstream files verbatim, no header: the notes live in the kustomization.yaml.
gen_ceph_csi() {
  local base="https://raw.githubusercontent.com/ceph/ceph-csi-operator/$ceph/deploy/multifile"
  local op=gitops/infrastructure/ceph-csi-operator
  curl -fsSL --retry 3 "$base/crd.yaml" -o "$tmp/out/gitops/crds/ceph-csi/crd.yaml"
  curl -fsSL --retry 3 "$base/operator.yaml" -o "$tmp/out/$op/operator.yaml"
  curl -fsSL --retry 3 "$base/csi-rbac.yaml" -o "$tmp/out/$op/csi-rbac.yaml"
  grep -q "image: quay.io/cephcsi/ceph-csi-operator:$ceph\$" "$tmp/out/$op/operator.yaml" ||
    die "ceph-csi: operator.yaml at $ceph does not run image tag $ceph"
}

files="gitops/crds/calico/crds.yaml
gitops/crds/gateway-api/crds.yaml
gitops/crds/ceph-csi/crd.yaml
gitops/infrastructure/ceph-csi-operator/operator.yaml
gitops/infrastructure/ceph-csi-operator/csi-rbac.yaml"
for f in $files; do mkdir -p "$tmp/out/$(dirname "$f")"; done

echo "Calico $calico | Gateway API from NGF $ngf | ceph-csi-operator $ceph"
# Every set must succeed before anything in the repo is touched.
gen_calico & p1=$!
gen_gateway_api & p2=$!
gen_ceph_csi & p3=$!
failed=false
wait $p1 || failed=true
wait $p2 || failed=true
wait $p3 || failed=true
$failed && die "generation failed; no files were changed"

stale=0
for f in $files; do
  if cmp -s "$f" "$tmp/out/$f"; then
    echo "  current  $f"
  elif $check; then
    echo "  STALE    $f"
    diff -u "$f" "$tmp/out/$f" | head -40 || true
    stale=1
  else
    cat "$tmp/out/$f" > "$f"
    echo "  updated  $f"
  fi
done

if [ $stale = 1 ]; then
  die "vendored files don't match their pinned versions. Run scripts/vendor.sh and commit the result"
fi
