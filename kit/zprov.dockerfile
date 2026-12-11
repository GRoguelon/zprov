# Image for the zprov Docker Sandboxes kit (kit/zprov.yaml): the static
# Linux binary from a GitHub release, at /usr/local/bin/zprov.

FROM --platform=$BUILDPLATFORM debian:trixie-slim AS build
ARG ZPROV_VERSION
ARG TARGETARCH
RUN apt-get update \
 && apt-get install -y --no-install-recommends ca-certificates curl \
 && rm -rf /var/lib/apt/lists/*
# Release archives hold one directory, zprov-<version>-<arch>-linux/, with
# the binary at its top next to README.md, LICENSE, CHANGELOG.md, llms.txt.
RUN set -eu; \
    test -n "${ZPROV_VERSION}" || { echo "ZPROV_VERSION is required" >&2; exit 1; }; \
    case "${TARGETARCH}" in \
      amd64) arch=x86_64 ;; \
      arm64) arch=aarch64 ;; \
      *) echo "unsupported architecture: ${TARGETARCH}" >&2; exit 1 ;; \
    esac; \
    name="zprov-${ZPROV_VERSION}-${arch}-linux"; \
    curl -fsSL -o /tmp/zprov.tar.gz \
      "https://github.com/GRoguelon/zprov/releases/download/v${ZPROV_VERSION}/${name}.tar.gz"; \
    tar -xzf /tmp/zprov.tar.gz -C /tmp "${name}/zprov"; \
    install -D -m 0755 "/tmp/${name}/zprov" /out/usr/local/bin/zprov

FROM scratch
COPY --from=build /out/ /
