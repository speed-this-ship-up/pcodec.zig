# The emulators of tools/cross-test.sh: qemu for the 32-bit ARM and the
# big-endian builds, Wine for the Windows one. Built once and kept by
# Docker; the host gets neither.
FROM debian:trixie-slim@sha256:8aa5a7bf5a1955bddbe7d74fcdd0b91ab30e74362a8b73af672b0481b35b44a0
RUN true \
 && apt-get update \
 && apt-get install -y --no-install-recommends qemu-user wine wine64 \
 && rm -rf /var/lib/apt/lists/*
