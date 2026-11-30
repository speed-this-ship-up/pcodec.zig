#!/bin/sh
# The copy of the codec for AVX-512 (x86_64_v4), on a processor that may
# not have it: under Intel's Software Development Emulator, in a container.
#
#   tools/sde-test.sh [n]          (numbers per dataset, default 50000)
#   tools/sde-test.sh --available  (exit 0 if the emulator is found)
#
# Needs the emulator for Linux (Intel gives it out under its own licence,
# so it is not fetched here): SDE_DIR, from the environment or .env, names
# the directory of its `sde64`. Also Docker and `make build`. It checks
# that
#   * the tests of the library, compiled for x86_64_v4, pass, but for
#     those that start threads: when a thread of Zig's own ends, the
#     emulator crashes, whatever the processor level;
#   * the tool picks its x86_64_v4 copy there by itself;
#   * that copy writes, for every dataset, the bytes the x86_64_v3 copy
#     writes, and reads them back.
#
# ZIG names the compiler (default zig).
set -eu

IMAGE='rust:1.98.1-slim@sha256:4cd829461bd5c4d511c32e269da9cb8929223b666519d8004e35fc8d1d771ab7'
HERE=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
ROOT=$(CDPATH= cd -- "$HERE/.." && pwd)
. "$HERE/dotenv.sh"
dotenv "$ROOT/.env" SDE_DIR
ZIG=${ZIG:-zig}

# The directory of `sde64`, or nothing.
find_sde() {
  dir=${SDE_DIR:-}
  case "$dir" in "~"/*) dir="$HOME/${dir#"~/"}" ;; esac
  [ -n "$dir" ] && [ -x "$dir/sde64" ] && (CDPATH= cd -- "$dir" && pwd -P)
  return 0
}
SDE_DIR=$(find_sde)
if [ "${1:-}" = --available ]; then
  [ -n "$SDE_DIR" ]
  exit $?
fi
N=${1:-50000}
case "$N" in ''|*[!0-9]*) echo "n must be a number" >&2; exit 2 ;; esac
[ "$(uname -m)" = x86_64 ] || { echo "AVX-512 is for x86-64 hosts" >&2; exit 2; }
[ -n "$SDE_DIR" ] || { echo "Intel SDE not found: set SDE_DIR in .env to the directory of sde64" >&2; exit 2; }
TOOL="$ROOT/tmp/zig-out/bin"
for bin in "$TOOL/pcodec" "$TOOL/pcodec-bench"; do
  [ -x "$bin" ] || { echo "missing $bin; run make build first" >&2; exit 2; }
done
WORK=$(mktemp -d "$ROOT/tmp/XXXXXX-sde")
trap 'rm -rf "$WORK"' EXIT INT TERM

# The tests, for the processor the emulator plays.
mkdir -p "$WORK/cache/local" "$WORK/cache/global"
ZIG_LOCAL_CACHE_DIR="$WORK/cache/local" ZIG_GLOBAL_CACHE_DIR="$WORK/cache/global" \
  "$ZIG" build test-pcodec-bin -Dcpu=x86_64_v4 -Doptimize=ReleaseSafe -Dtest-threads=false --prefix "$WORK/v4"
rm -rf "$WORK/cache"

cat > "$WORK/job.sh" <<'JOB'
set -eu
n=$1
sde() { /sde/sde64 -spr -- "$@"; }
echo "== the tests of the library, built for x86_64_v4"
(cd /work && sde /work/v4/bin/test-pcodec 2>&1 | tail -n 3)
echo "== the copy the tool picks"
picked=$(sde /tool/pcodec version)
echo "$picked"
case "$picked" in *"(x86_64_v4)") ;; *) echo "FAIL: the tool did not pick its x86_64_v4 copy"; exit 1 ;; esac
fails=0
checks=0
/tool/pcodec-bench list > /work/list.txt
while read -r ds dtype _; do
  /tool/pcodec-bench gen "$ds" "$n" "/work/$ds.bin"
  PCODEC_CPU=x86_64_v3 /tool/pcodec compress --dtype "$dtype" "/work/$ds.bin" /work/v3.pco
  checks=$((checks + 1))
  if ! PCODEC_CPU=x86_64_v4 sde /tool/pcodec compress --dtype "$dtype" "/work/$ds.bin" /work/v4.pco \
    || ! cmp -s /work/v3.pco /work/v4.pco \
    || ! PCODEC_CPU=x86_64_v4 sde /tool/pcodec decompress /work/v4.pco /work/back.bin \
    || ! cmp -s "/work/$ds.bin" /work/back.bin; then
    echo "FAIL $ds"; fails=$((fails + 1))
  fi
done < /work/list.txt
echo "datasets: $checks, failures: $fails"
[ "$checks" -gt 0 ] && [ "$fails" -eq 0 ]
JOB

# The emulator follows the program with ptrace.
docker run --rm --network none \
  --user "$(id -u):$(id -g)" \
  --cap-add SYS_PTRACE --security-opt seccomp=unconfined \
  -v "$SDE_DIR:/sde:ro" \
  -v "$TOOL:/tool:ro" \
  -v "$WORK:/work" \
  -w /work \
  "$IMAGE" sh /work/job.sh "$N"
