# syntax=docker/dockerfile:1

# Global build arguments (override via build.sh or CI build-args)
ARG VAULTWARDEN_VERSION=1.37.5
ARG VAULTWARDEN_FEATURES=sqlite,s3
ARG LITESTREAM_VERSION=0.5.18
ARG GO_VERSION=1.27.4
ARG RUST_VERSION=1.99.1
ARG DEBIAN_VERSION=trixie
ARG XX_VERSION=1.10.0
ARG WEB_VAULT_IMAGE=docker.io/vaultwarden/web-vault
ARG WEB_VAULT_DIGEST=sha256:7baaa7d5349742548b6c44e557c1512157b22010cdf314ccc399ffdcacb5eb52

# Stage 1: Cross-compilation helpers for fast native multi-arch Rust builds
FROM --platform=$BUILDPLATFORM tonistiigi/xx:${XX_VERSION} AS xx

# Stage 2: Build static Go Supervisor binary
FROM --platform=$BUILDPLATFORM golang:${GO_VERSION}-alpine AS go-builder
ARG TARGETOS
ARG TARGETARCH
WORKDIR /src
COPY go.mod go.sum ./
RUN go mod download
COPY cmd/ ./cmd/
RUN CGO_ENABLED=0 GOOS=${TARGETOS:-linux} GOARCH=${TARGETARCH:-amd64} \
    go build -ldflags="-s -w" -o /bin/supervisor ./cmd/supervisor

# Stage 3: Extract Litestream binary for target architecture
FROM litestream/litestream:${LITESTREAM_VERSION} AS litestream-bin

# Stage 4: Extract matched web-vault static assets directly by immutable digest
FROM --platform=linux/amd64 ${WEB_VAULT_IMAGE}@${WEB_VAULT_DIGEST} AS web-vault-src

# Stage 5: Compile Vaultwarden from source with native S3 storage (Apache OpenDAL)
FROM --platform=$BUILDPLATFORM rust:${RUST_VERSION}-slim-${DEBIAN_VERSION} AS vw-builder
COPY --from=xx / /

ARG VAULTWARDEN_VERSION
ARG VAULTWARDEN_FEATURES
ARG TARGETARCH
ARG TARGETVARIANT
ARG TARGETPLATFORM

SHELL ["/bin/bash", "-o", "pipefail", "-c"]

ENV DEBIAN_FRONTEND=noninteractive \
    LANG=C.UTF-8 \
    TZ=UTC \
    CARGO_HOME="/root/.cargo" \
    USER="root"

RUN apt-get update && \
    apt-get install -y --no-install-recommends \
        ca-certificates \
        clang \
        git && \
    xx-apt-get install -y --no-install-recommends \
        libssl-dev \
        pkg-config \
        zlib1g-dev \
        xx-c-essentials && \
    rm -rf /var/lib/apt/lists/* && \
    echo "export CARGO_TARGET=$(xx-cargo --print-target-triple)" >> /env-cargo

RUN mkdir -pv "${CARGO_HOME}" && \
    rustup set profile minimal

WORKDIR /src
RUN git clone --depth 1 --branch "${VAULTWARDEN_VERSION}" \
    https://github.com/dani-garcia/vaultwarden.git /src/vaultwarden

WORKDIR /src/vaultwarden

# Install cross-compilation target into the exact toolchain declared in rust-toolchain.toml
RUN . /env-cargo && \
    rustup target add "${CARGO_TARGET}"

RUN --mount=type=cache,id=vw-cargo-registry,target=/root/.cargo/registry \
    --mount=type=cache,id=vw-cargo-git,target=/root/.cargo/git \
    --mount=type=cache,id=vw-target-${TARGETARCH},target=/src/vaultwarden/target \
    . /env-cargo && \
    if xx-info is-cross; then \
        XX_RUSTFLAGS="-Clink-arg=-Wl,-rpath-link,/usr/lib/$(xx-info triple)"; \
    fi && \
    if [ "$(xx-info arch)" = "arm64" ]; then \
        XX_RUSTFLAGS="${XX_RUSTFLAGS:-} -Clink-arg=-Wl,--fix-cortex-a53-843419"; \
    fi && \
    export XX_RUSTFLAGS && \
    PKG_CONFIG="$(command -v "$(xx-info)-pkg-config")" \
    VW_VERSION="${VAULTWARDEN_VERSION}" \
    xx-cargo build --locked --features "${VAULTWARDEN_FEATURES}" --release && \
    mkdir -p /out && \
    cp "/src/vaultwarden/target/${CARGO_TARGET}/release/vaultwarden" /out/vaultwarden && \
    chmod 0755 /out/vaultwarden && \
    xx-verify /out/vaultwarden

# Stage 6: Minimal hardened Debian runtime image
FROM --platform=$TARGETPLATFORM debian:${DEBIAN_VERSION}-slim

# Hardened security defaults & native S3 serverless configuration
ENV DEBIAN_FRONTEND=noninteractive \
    ROCKET_PROFILE=release \
    SHOW_PASSWORD_HINT=false \
    SIGNUPS_ALLOWED=false \
    PORT=8080 \
    INTERNAL_PORT=8081 \
    ROCKET_PORT=8081 \
    ROCKET_ADDRESS=127.0.0.1 \
    IP_HEADER=X-Real-IP \
    WEBSOCKET_ENABLED=false \
    DATA_FOLDER=/data \
    WEB_VAULT_FOLDER=/web-vault \
    I_REALLY_WANT_VOLATILE_STORAGE=true \
    S3_STORAGE_ENABLED=true \
    S3_STORAGE_PATH=vaultwarden-storage \
    S3_STORAGE_CLASS=STANDARD \
    S3_VIRTUAL_HOST_STYLE=false

RUN apt-get update && \
    apt-get install -y --no-install-recommends \
        ca-certificates \
        curl \
        openssl && \
    apt-get clean && \
    rm -rf /var/lib/apt/lists/* && \
    groupadd -g 1000 vaultwarden && \
    useradd -u 1000 -g vaultwarden -s /bin/sh -m vaultwarden && \
    mkdir -p /data /tmp /etc/litestream && \
    touch /etc/litestream.yml && \
    chown -R 1000:1000 /data /tmp /etc/litestream /etc/litestream.yml && \
    chmod 1777 /tmp

WORKDIR /

# Copy Vaultwarden (compiled with sqlite,s3), Web Vault, Litestream, and Go Supervisor
COPY --from=vw-builder /out/vaultwarden /vaultwarden
COPY --from=web-vault-src /web-vault /web-vault
COPY --from=litestream-bin /usr/local/bin/litestream /usr/local/bin/litestream
COPY --from=go-builder /bin/supervisor /entrypoint

# Run as unprivileged user (UID/GID 1000) for least privilege container isolation
USER 1000:1000

EXPOSE 8080

# Container healthcheck for local Docker runtime and orchestrators
HEALTHCHECK --interval=15s --timeout=3s --start-period=5s --retries=3 \
  CMD curl -f http://127.0.0.1:8080/healthz || exit 1

# Entrypoint as Go Supervisor (PID 1)
ENTRYPOINT ["/entrypoint"]
