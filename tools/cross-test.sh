#!/bin/sh
# The library and the tool on platforms that neither machine of `make ci`
# is: i386 (32-bit), armv7 (32-bit Arm, whose NEON flushes subnormal floats),
# s390x (big-endian) and Windows on x86-64. For each it checks that
#   * the tests of the library pass;
#   * the tool writes, for every dataset, the bytes the tool of this machine
#     writes, and reads them back to the same numbers.
# i386 runs as it is on an x86-64 kernel; armv7 and s390x run under qemu and
# Windows under Wine, in a container built from tools/cross/Dockerfile: the
# host gets neither emulator. macOS (x86-64 and AArch64) is only built, the
# tool, the C libraries and the tests: no Mac is at hand to run them.
#
#   tools/cross-test.sh [n]     (numbers per dataset, default 50000)
#
# Needs Docker and `make build`. ZIG names the compiler (default zig).
set -eu

HERE=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
ROOT=$(CDPATH= cd -- "$HERE/.." && pwd)
ZIG=${ZIG:-zig}
N=${1:-50000}
case "$N" in ''|*[!0-9]*) echo "n must be a number" >&2; exit 2 ;; esac
[ "$(uname -m)" = x86_64 ] || { echo "the cross tests run on an x86-64 host" >&2; exit 2; }
TOOL="$ROOT/tmp/zig-out/bin"
for bin in "$TOOL/pcodec" "$TOOL/pcodec-bench"; do
  [ -x "$bin" ] || { echo "missing $bin; run make build first" >&2; exit 2; }
done
IMAGE=pcodec-cross:1
RUN="x86-linux-musl arm-linux-musleabihf s390x-linux-musl x86_64-windows-gnu"
BUILD_ONLY="x86_64-macos aarch64-macos"
WORK=$(mktemp -d "$ROOT/tmp/XXXXXX-cross")
trap 'rm -rf "$WORK"' EXIT INT TERM
mkdir -p "$WORK/cache/local" "$WORK/cache/global"
build() {
  target=$1
  shift
  echo "== build $target: $*"
  ZIG_LOCAL_CACHE_DIR="$WORK/cache/local" ZIG_GLOBAL_CACHE_DIR="$WORK/cache/global" \
    "$ZIG" build "$@" -Dtarget="$target" -Doptimize=ReleaseSafe --prefix "$WORK/$target"
}
for target in $RUN; do build "$target" cli test-pcodec-bin; done
# Everything `zig build` installs, and the tests compiled.
for target in $BUILD_ONLY; do build "$target" install test-pcodec-bin; done
rm -rf "$WORK/cache"

# The files of this machine's tool, which every platform must write too.
mkdir "$WORK/data"
"$TOOL/pcodec-bench" list > "$WORK/data/list.txt"
while read -r ds dtype _; do
  "$TOOL/pcodec-bench" gen "$ds" "$N" "$WORK/data/$ds.bin"
  "$TOOL/pcodec" compress --dtype "$dtype" "$WORK/data/$ds.bin" "$WORK/data/$ds.pco"
done < "$WORK/data/list.txt"

docker build -q -t "$IMAGE" "$HERE/cross" > /dev/null

cat > "$WORK/job.sh" <<'JOB'
set -eu
mkdir -p "$HOME"
fails=0
# run <target> <program> <arguments>: under the emulator of the target.
run() {
  target=$1
  shift
  case "$target" in
    x86-*) "$@" ;;
    arm-*) qemu-arm "$@" ;;
    s390x-*) qemu-s390x "$@" ;;
    *windows*) wine "$@" ;;
  esac
}
for target in $TARGETS; do
  bin=/work/$target/bin
  exe=
  case "$target" in *windows*) exe=.exe ;; esac
  echo "== $target: the tests of the library"
  mkdir -p "/work/run-$target"
  cd "/work/run-$target"
  if run "$target" "$bin/test-pcodec$exe" > tests.txt 2>&1 && grep -q ' 0 failed' tests.txt; then
    tail -n 2 tests.txt | head -n 1
  else
    grep -v '\.\.\.OK$\|\.\.\.SKIP$' tests.txt | tail -n 30
    echo "FAIL $target: the tests"
    fails=$((fails + 1))
  fi
  echo "== $target: the tool, every dataset"
  # Relative paths: Wine maps the current directory, not the root.
  cd /work/data
  bad=0
  while read -r ds dtype _; do
    if ! run "$target" "$bin/pcodec$exe" compress --dtype "$dtype" "$ds.bin" "/work/run-$target/out.pco" \
      || ! cmp -s "/work/run-$target/out.pco" "$ds.pco" \
      || ! run "$target" "$bin/pcodec$exe" decompress "$ds.pco" "/work/run-$target/back.bin" \
      || ! cmp -s "/work/run-$target/back.bin" "$ds.bin"; then
      echo "FAIL $target: $ds"
      bad=$((bad + 1))
    fi
  done < list.txt
  [ "$bad" -eq 0 ] && echo "same bytes and numbers for every dataset" || fails=$((fails + 1))
done
echo "platforms with failures: $fails"
[ "$fails" -eq 0 ]
JOB

# Wine keeps its prefix in the home directory, which the container lacks.
docker run --rm --network none \
  --user "$(id -u):$(id -g)" \
  -e HOME=/work/home -e WINEPREFIX=/work/home/wine -e WINEDEBUG=-all \
  -e TARGETS="$RUN" \
  -v "$WORK:/work" \
  -w /work \
  "$IMAGE" sh /work/job.sh
echo "built only, not run: $BUILD_ONLY"
