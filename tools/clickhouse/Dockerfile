# The toolchain ClickHouse is built with, after its own fasttest image
# (ci/docker/fasttest/Dockerfile in ClickHouse): clang 23 from apt.llvm.org,
# cmake, ninja, and the Rust nightly its corrosion setup pins. Used by
# tools/clickhouse-bench.sh to build ClickHouse and to run it.
FROM ubuntu@sha256:562111b88caa79c71391c0c4d3c2114a7d5c35915c20561fd893cb1e07929e6b

ENV DEBIAN_FRONTEND=noninteractive LLVM_VERSION=23
ARG LLVM_APT_VERSION="1:23.1.2~"
ARG RUST_TOOLCHAIN=nightly-2026-11-02
ARG RUSTUP_VERSION=1.28.1

RUN apt-get update \
    && apt-get install --yes --no-install-recommends ca-certificates curl gnupg lsb-release \
    && curl -fsSL https://apt.llvm.org/llvm-snapshot.gpg.key | gpg --dearmor > /etc/apt/trusted.gpg.d/apt.llvm.org.gpg \
    && echo "deb https://apt.llvm.org/noble/ llvm-toolchain-noble-${LLVM_VERSION} main" > /etc/apt/sources.list.d/llvm.list \
    && apt-get update \
    && apt-get satisfy --yes --no-install-recommends "llvm-${LLVM_VERSION} (>= ${LLVM_APT_VERSION})" \
    && apt-get install --yes --no-install-recommends \
        clang-${LLVM_VERSION} \
        lld-${LLVM_VERSION} \
        llvm-${LLVM_VERSION}-dev \
        libclang-rt-${LLVM_VERSION}-dev \
        cmake \
        ninja-build \
        build-essential \
        git \
        file \
        python3 \
        nasm \
        yasm \
        zstd \
        xz-utils \
    && apt-get clean \
    && rm -rf /var/lib/apt/lists/*

ENV RUSTUP_HOME=/rust/rustup CARGO_HOME=/rust/cargo PATH="/rust/cargo/bin:${PATH}"
RUN curl -fsSL -o /tmp/rustup-init "https://static.rust-lang.org/rustup/archive/${RUSTUP_VERSION}/$(uname -m)-unknown-linux-gnu/rustup-init" \
    && chmod +x /tmp/rustup-init \
    && /tmp/rustup-init -y --no-modify-path --profile minimal --default-toolchain none \
    && rm /tmp/rustup-init \
    && rustup toolchain install ${RUST_TOOLCHAIN} --profile minimal --component rust-src \
    && rustup default ${RUST_TOOLCHAIN} \
    && rustup target add x86_64-unknown-linux-musl aarch64-unknown-linux-musl \
    && chmod -R a+rwX /rust
