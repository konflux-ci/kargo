#!/usr/bin/env bash
# Regenerate artifacts.lock.yaml for Hermeto generic prefetch.
# Run from repo root after bumping Helm / tini versions, or after a kargo
# submodule bump changes the pnpm version pinned in kargo/ui/package.json.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUT="${ROOT}/artifacts.lock.yaml"
PACKAGE_JSON="${ROOT}/kargo/ui/package.json"
WORKDIR="$(mktemp -d)"
trap 'rm -rf "${WORKDIR}"' EXIT

# pnpm must match the packageManager pin in kargo/ui/package.json; otherwise it
# tries to download the pinned version, which fails in hermetic builds.
if [[ -z "${PNPM_VERSION:-}" ]]; then
  if [[ ! -f "${PACKAGE_JSON}" ]]; then
    echo "${PACKAGE_JSON} not found; run 'git submodule update --init' or set PNPM_VERSION" >&2
    exit 1
  fi
  package_manager="$(sed -nE 's/.*"packageManager"[[:space:]]*:[[:space:]]*"([^"]*)".*/\1/p' "${PACKAGE_JSON}")"
  # pnpm@X.Y.Z[-prerelease], with an optional Corepack "+sha..." suffix.
  pnpm_re='^pnpm@([0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?)(\+.*)?$'
  if [[ ! "${package_manager}" =~ ${pnpm_re} ]]; then
    echo "Could not read a pnpm version from packageManager in ${PACKAGE_JSON} (got '${package_manager}'); set PNPM_VERSION to override" >&2
    exit 1
  fi
  PNPM_VERSION="${BASH_REMATCH[1]}"
  echo "Using pnpm ${PNPM_VERSION} from packageManager in kargo/ui/package.json"
fi
HELM_VERSION="${HELM_VERSION:-v3.22.1}"
TINI_VERSION="${TINI_VERSION:-v0.19.0}"

sha256_file() {
  sha256sum "$1" | awk '{print $1}'
}

add_artifact() {
  local url="$1" filename="$2" file="$3"
  local sum
  sum="$(sha256_file "${file}")"
  ARTIFACTS+=("${url}|${filename}|${sum}")
}

ARTIFACTS=()

echo "Fetching pnpm ${PNPM_VERSION}..."
curl -fsSL -o "${WORKDIR}/pnpm-${PNPM_VERSION}.tgz" \
  "https://registry.npmjs.org/pnpm/-/pnpm-${PNPM_VERSION}.tgz"
add_artifact \
  "https://registry.npmjs.org/pnpm/-/pnpm-${PNPM_VERSION}.tgz" \
  "pnpm-${PNPM_VERSION}.tgz" \
  "${WORKDIR}/pnpm-${PNPM_VERSION}.tgz"

for arch in amd64 arm64; do
  echo "Fetching Helm ${HELM_VERSION} (${arch})..."
  # Upstream only ships archives; store the tarball and extract at build time
  # (tools stage uses a base image that already provides tar).
  tarname="helm-${HELM_VERSION}-linux-${arch}.tar.gz"
  curl -fsSL -o "${WORKDIR}/${tarname}" "https://get.helm.sh/${tarname}"
  curl -fsSL -o "${WORKDIR}/${tarname}.sha256sum" "https://get.helm.sh/${tarname}.sha256sum"
  expected="$(awk '{print $1}' "${WORKDIR}/${tarname}.sha256sum")"
  actual="$(sha256_file "${WORKDIR}/${tarname}")"
  if [[ "${expected}" != "${actual}" ]]; then
    echo "Helm checksum mismatch for ${tarname}: expected ${expected}, got ${actual}" >&2
    exit 1
  fi
  # Sanity-check archive contains the helm binary
  # Read the complete listing so pipefail does not treat grep's early exit as
  # a tar SIGPIPE failure.
  tar -tzf "${WORKDIR}/${tarname}" | grep "linux-${arch}/helm" >/dev/null
  add_artifact \
    "https://get.helm.sh/${tarname}" \
    "helm-linux-${arch}.tar.gz" \
    "${WORKDIR}/${tarname}"
done

for arch in amd64 arm64; do
  echo "Fetching tini-static ${TINI_VERSION} (${arch})..."
  name="tini-static-${arch}"
  curl -fsSL -o "${WORKDIR}/${name}" \
    "https://github.com/krallin/tini/releases/download/${TINI_VERSION}/${name}"
  add_artifact \
    "https://github.com/krallin/tini/releases/download/${TINI_VERSION}/${name}" \
    "${name}" \
    "${WORKDIR}/${name}"
done

{
  echo '---'
  echo 'metadata:'
  echo '  version: "1.0"'
  echo 'artifacts:'
  for entry in "${ARTIFACTS[@]}"; do
    IFS='|' read -r url filename sum <<<"${entry}"
    echo "  - download_url: \"${url}\""
    echo "    checksum: \"sha256:${sum}\""
    echo "    filename: \"${filename}\""
  done
} >"${OUT}"

echo "Wrote ${OUT}"

# Keep Containerfile ARG PNPM_VERSION in sync with the lock filename.
CONTAINERFILE="${ROOT}/Containerfile"
if ! grep -qE '^ARG PNPM_VERSION=' "${CONTAINERFILE}"; then
  echo "Containerfile missing ARG PNPM_VERSION=..." >&2
  exit 1
fi
tmp="$(mktemp)"
sed -E "s/^ARG PNPM_VERSION=.*/ARG PNPM_VERSION=${PNPM_VERSION}/" \
  "${CONTAINERFILE}" >"${tmp}"
mv "${tmp}" "${CONTAINERFILE}"
echo "Updated Containerfile ARG PNPM_VERSION=${PNPM_VERSION}"
