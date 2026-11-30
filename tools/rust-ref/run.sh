#!/bin/sh
# Builds (once) and runs the reference pco harness inside Docker.
#
#   tools/rust-ref/run.sh build
#   tools/rust-ref/run.sh <pco-ref arguments...>
#
# File arguments must be paths below the project's tmp/ directory; inside the
# container that directory is mounted at /work, so pass them relative to it.
#
# PCO_SRC names other sources of pco to build against (another version, a
# fork), and PCO_REF_STATE the directory for that build, so that it does not
# replace the default one in tmp/rust-ref; bench-compare.sh and difftest.sh
# take the same PCO_REF_STATE. Such a build records its own lock file there.
# The image is pinned by digest; the only network access is cargo fetching
# the reference library's dependencies during `build`.
set -eu

IMAGE='rust:1.98.1-slim@sha256:4cd829461bd5c4d511c32e269da9cb8929223b666519d8004e35fc8d1d771ab7'
HERE=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
ROOT=$(CDPATH= cd -- "$HERE/../.." && pwd)
DEFAULT_PCO_SRC="$ROOT/tmp/github.com/pcodec/pcodec"
PCO_SRC=${PCO_SRC:-"$DEFAULT_PCO_SRC"}
STATE=${PCO_REF_STATE:-"$ROOT/tmp/rust-ref"}
# The lock file kept with the project is that of the default sources.
LOCK="$HERE/Cargo.lock"
[ "$PCO_SRC" = "$DEFAULT_PCO_SRC" ] || LOCK="$STATE/Cargo.lock"
BIN="$STATE/target/release/pco-ref"

# The reference is built for the instruction set that pcodec.zig is built
# for by default: x86-64-v3 on x86-64, the build machine's own processor
# elsewhere. PCO_REF_TARGET_CPU overrides it.
case "$(uname -m)" in
  x86_64) TARGET_CPU=x86-64-v3 ;;
  *) TARGET_CPU=native ;;
esac
TARGET_CPU=${PCO_REF_TARGET_CPU:-$TARGET_CPU}

if [ ! -d "$PCO_SRC/pco" ]; then
  echo "reference sources not found at $PCO_SRC (set PCO_SRC)" >&2
  exit 2
fi
mkdir -p "$STATE/target" "$STATE/cargo-home"

if [ "${1:-}" = build ]; then
  # Cargo writes next to the manifest, so the build runs on a copy. The
  # lock file is kept beside the sources: once it exists, builds use exactly
  # the dependency versions it records.
  rm -rf "$STATE/harness"
  mkdir -p "$STATE/harness"
  cp -r "$HERE/Cargo.toml" "$HERE/src" "$STATE/harness/"
  LOCKED=
  if [ -f "$LOCK" ]; then
    cp "$LOCK" "$STATE/harness/"
    LOCKED=--locked
  fi
  docker run --rm \
    --user "$(id -u):$(id -g)" \
    -e CARGO_HOME=/cargo-home \
    -e CARGO_TARGET_DIR=/target \
    -e RUSTFLAGS="-C target-cpu=$TARGET_CPU" \
    -v "$PCO_SRC:/pco:ro" \
    -v "$STATE/harness:/harness" \
    -v "$STATE/target:/target" \
    -v "$STATE/cargo-home:/cargo-home" \
    -w /harness \
    "$IMAGE" cargo build --release $LOCKED
  if [ ! -f "$LOCK" ]; then
    cp "$STATE/harness/Cargo.lock" "$LOCK"
  fi
  exit 0
fi

if [ ! -x "$BIN" ]; then
  echo "pco-ref is not built; run: $0 build" >&2
  exit 2
fi
exec docker run --rm --network none \
  --user "$(id -u):$(id -g)" \
  -v "$STATE/target/release:/bin-ref:ro" \
  -v "$ROOT/tmp:/work" \
  -w /work \
  "$IMAGE" /bin-ref/pco-ref "$@"
