# Containerfile for Konflux build of Kargo

# Build arguments
ARG KARGO_VERSION

####################################################################################################
# ui-builder
####################################################################################################
FROM registry.access.redhat.com/hi/nodejs:26@sha256:bbb8b8e08db30da71f64638c56e9e076fbfffc470a27c23f57c817b03df7cd0b AS ui-builder

ARG PNPM_VERSION=11.13.1
USER 0
RUN npm install --global /cachi2/output/deps/generic/pnpm-${PNPM_VERSION}.tgz

WORKDIR /ui
# Hermeto injects .npmrc (file:// registry) for rewritten lockfile tarball names
COPY kargo/ui/package.json kargo/ui/pnpm-lock.yaml kargo/ui/pnpm-workspace.yaml kargo/ui/.npmrc ./

RUN pnpm install
COPY kargo/ui .

ARG KARGO_VERSION
RUN NODE_ENV='production' VERSION=${KARGO_VERSION} pnpm run build

####################################################################################################
# back-end-builder
####################################################################################################
FROM registry.access.redhat.com/hi/go:1.27@sha256:3ef26f53f0f56788f9da89d4637c300c0abce373c1003fcded53f7718df9e128 AS back-end-builder

ARG KARGO_VERSION
ARG CGO_ENABLED=0

ENV GOTOOLCHAIN=local

WORKDIR /kargo

# Copy Go module manifests first for layer caching (multi-module workspace)
COPY kargo/pkg/x/client/go.mod pkg/x/client/
COPY kargo/pkg/x/promotion/stepconfig/go.mod pkg/x/promotion/stepconfig/
COPY kargo/go.mod kargo/go.sum ./

# Download dependencies
RUN go mod download

# Copy source code
COPY kargo/api/ api/
COPY kargo/pkg/ pkg/
COPY kargo/db/ db/
COPY kargo/cmd/ cmd/
COPY --from=ui-builder /ui/build pkg/server/ui/

USER 0

# Build credential-helper
RUN go build \
      -trimpath \
      -ldflags "-w -s" \
      -o bin/credential-helper \
      ./cmd/credential-helper

# Build main controlplane binary
ARG VERSION_PACKAGE=github.com/akuity/kargo/pkg/x/version
ARG GIT_COMMIT
ARG GIT_TREE_STATE
RUN go build \
      -trimpath \
      -ldflags "-w -X ${VERSION_PACKAGE}.version=${KARGO_VERSION} -X ${VERSION_PACKAGE}.buildDate=$(date -u +'%Y-%m-%dT%H:%M:%SZ') -X ${VERSION_PACKAGE}.gitCommit=${GIT_COMMIT} -X ${VERSION_PACKAGE}.gitTreeState=${GIT_TREE_STATE}" \
      -o bin/kargo \
      ./cmd/controlplane

####################################################################################################
# tools
# Prefetched via Hermeto generic artifacts (see artifacts.lock.yaml).
# Use 'builder' version of core-runtime so 'dnf' is available for installing
# the tools and assembling the Git runtime payload.
####################################################################################################
FROM registry.access.redhat.com/hi/core-runtime:latest-builder@sha256:0b1cb132602c345749400c4126505c0874043c0dc22d14066aea4521bdf30d72 AS tools

ARG TARGETOS=linux
ARG TARGETARCH=amd64

# Make failures in the tar pipeline fail the build.
SHELL ["/bin/bash", "-o", "pipefail", "-c"]

USER 0
WORKDIR /tools

# Version pinned by Hermeto via rpms.lock.yaml (prefetch), not Containerfile.
# hadolint ignore=DL3041
RUN dnf install -y tar gzip && \
    dnf clean all

# Install Git, GPG, and their complete RPM dependency closure into a separate
# root. Copy the resulting filesystem rather than hardcoding each tool's
# executable or library paths; this preserves architecture-specific
# dependencies and links.
# Version pinned by Hermeto via rpms.lock.yaml (prefetch), not Containerfile.
# hadolint ignore=DL3041
RUN mkdir -p /pkg-root/etc/pki /pkg-runtime && \
    cp -a /etc/pki/rpm-gpg /pkg-root/etc/pki/ && \
    case "${TARGETARCH}" in \
      amd64|x86_64) repo_id=public-hummingbird-x86_64-rpms ;; \
      arm64|aarch64) repo_id=public-hummingbird-aarch64-rpms ;; \
      *) echo "unsupported TARGETARCH=${TARGETARCH}" >&2; exit 1 ;; \
    esac && \
    dnf --installroot=/pkg-root \
      --use-host-config \
      --setopt="${repo_id}.gpgkey=file:///etc/pki/rpm-gpg/RPM-GPG-KEY-hummingbird-release" \
      --setopt=install_weak_deps=False \
      --setopt=keepcache=False \
      install -y git-core gnupg2 && \
    dnf clean all && \
    tar -C /pkg-root -cf - \
      --exclude='./bin' \
      --exclude='./sbin' \
      --exclude='./lib' \
      --exclude='./lib64' \
      --exclude='./dev' \
      --exclude='./proc' \
      --exclude='./sys' \
      --exclude='./run' \
      --exclude='./etc/passwd' \
      --exclude='./etc/group' \
      --exclude='./etc/shadow' \
      --exclude='./etc/gshadow' \
      --exclude='./etc/subuid' \
      --exclude='./etc/subgid' \
      --exclude='./etc/yum.repos.d' \
      --exclude='./var/lib/rpm' \
      --exclude='./var/lib/dnf' \
      --exclude='./var/cache/dnf' \
      . | \
      tar -C /pkg-runtime -xf -


# Normalize to artifact naming (Go arch). Fail loud if prefetch missing.
RUN case "${TARGETARCH}" in \
      amd64|x86_64) arch=amd64 ;; \
      arm64|aarch64) arch=arm64 ;; \
      *) echo "unsupported TARGETARCH=${TARGETARCH}" >&2; exit 1 ;; \
    esac && \
    helm_tgz="/cachi2/output/deps/generic/helm-${TARGETOS}-${arch}.tar.gz" && \
    test -f "${helm_tgz}" && \
    tar -xzf "${helm_tgz}" -C /tmp && \
    cp "/tmp/${TARGETOS}-${arch}/helm" /tools/helm && \
    chmod +x /tools/helm

####################################################################################################
# final
####################################################################################################
FROM registry.access.redhat.com/hi/core-runtime:latest@sha256:b89211eabec2378de257b754643579aabb9b87bc67ed8411dcef0b9ef8142d68 AS final

ARG KARGO_VERSION
ARG TARGETARCH=amd64

USER 0

COPY --from=back-end-builder /kargo/bin/ /usr/local/bin/
COPY --from=tools /tools/ /usr/local/bin/
COPY --from=tools /pkg-runtime/ /
RUN git --version && test -x /usr/bin/git && test -d "$(git --exec-path)" && \
    gpg --version && test -x /usr/bin/gpg
RUN case "${TARGETARCH}" in \
      amd64|x86_64) arch=amd64 ;; \
      arm64|aarch64) arch=arm64 ;; \
      *) echo "unsupported TARGETARCH=${TARGETARCH}" >&2; exit 1 ;; \
    esac && \
    tini="/cachi2/output/deps/generic/tini-static-${arch}" && \
    test -f "${tini}" && \
    cp "${tini}" /sbin/tini && \
    chmod +x /sbin/tini

LABEL org.opencontainers.image.licenses=Apache-2.0 \
    org.opencontainers.image.description="Kargo is a Kubernetes-native continuous promotion platform for GitOps workflows." \
    org.opencontainers.image.documentation=https://kargo.io/ \
    org.opencontainers.image.source=https://github.com/akuity/kargo \
    org.opencontainers.image.title=kargo \
    org.opencontainers.image.vendor=Konflux \
    org.opencontainers.image.version=${KARGO_VERSION} \
    com.redhat.component=kargo \
    description="Kargo is a Kubernetes-native continuous promotion platform for GitOps workflows." \
    distribution-scope=public \
    io.k8s.description="Kargo is a Kubernetes-native continuous promotion platform for GitOps workflows." \
    name=kargo \
    release=${KARGO_VERSION} \
    url=https://github.com/akuity/kargo \
    vendor="Red Hat, Inc." \
    version=${KARGO_VERSION} \
    maintainer="Konflux DevProd Team <konflux-devprod@redhat.com>"

USER 65532:65532

ENTRYPOINT ["/sbin/tini", "--"]
CMD ["/usr/local/bin/kargo"]
