#!/bin/sh
# Speed and size of pcodec.zig against the reference implementation of pco
# on the synthetic datasets, both run in the same container on the same
# files. Needs `zig build -Doptimize=ReleaseFast --prefix tmp/zig-out` and
# `tools/rust-ref/run.sh build`.
#
#   tools/bench-compare.sh [n] [level] [iters] [name filter]
#   BENCH_CPU=0-13 tools/bench-compare.sh        (every processor at once)
#   BENCH_INDEX=0 tools/bench-compare.sh         (pcodec.zig without its chunk
#                                                index, as in a database block)
set -eu

IMAGE='rust:1.98.1-slim@sha256:4cd829461bd5c4d511c32e269da9cb8929223b666519d8004e35fc8d1d771ab7'
HERE=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
ROOT=$(CDPATH= cd -- "$HERE/.." && pwd)
N=${1:-1000000}
LEVEL=${2:-8}
ITERS=${3:-7}
FILTER=${4:-}
for value in "$N" "$LEVEL" "$ITERS"; do
  case "$value" in ''|*[!0-9]*) echo "n, level and iters must be numbers" >&2; exit 2 ;; esac
done
# PCO_REF_STATE: a reference built elsewhere (see tools/rust-ref/run.sh).
REF="${PCO_REF_STATE:-$ROOT/tmp/rust-ref}/target/release"
ZIG_BIN="$ROOT/tmp/zig-out/bin"
for bin in "$REF/pco-ref" "$ZIG_BIN/pcodec-bench"; do
  [ -x "$bin" ] || { echo "missing $bin; build it first (see the header of $0)" >&2; exit 2; }
done
WORK=$(mktemp -d "$ROOT/tmp/XXXXXX-bench")
trap 'rm -rf "$WORK"' EXIT INT TERM

# One copy of each measurement runs on every processor of BENCH_CPU at the
# same time, each pinned to its own, and the speeds of the copies are added
# up. BENCH_CPU is one processor by default, which measures a single core
# with the rest of the machine idle; a list such as 0-13 loads the whole
# machine. On a hybrid CPU a single processor should be a performance core.
BENCH_CPU=${BENCH_CPU:-0}
case "${BENCH_INDEX:-1}" in
  0) ZIG_OPTS=--no-index ;;
  1) ZIG_OPTS= ;;
  *) echo "BENCH_INDEX must be 0 or 1" >&2; exit 2 ;;
esac
CPUS=$(printf '%s' "$BENCH_CPU" | awk -F, '{
  for (i = 1; i <= NF; i++) {
    n = split($i, range, "-"); if (n == 1) range[2] = range[1]
    for (cpu = range[1]; cpu <= range[2]; cpu++) printf "%s ", cpu
  } }')
[ -n "$CPUS" ] || { echo "BENCH_CPU must be a list of processors such as 0 or 0-13" >&2; exit 2; }

cat > "$WORK/job.sh" <<'JOB'
set -eu
n=$1; level=$2; iters=$3; filter=$4; cpus=$5; zig_opts=$6
copies=$(printf '%s\n' $cpus | wc -l)
# measure <program and arguments>: prints the compressed size and the
# compression and decompression speeds in MB/s, the speeds summed over the
# copies.
measure() {
  rm -f copy.*
  for cpu in $cpus; do taskset -c "$cpu" "$@" > "copy.$cpu" & done
  wait
  [ "$(cat copy.* | wc -l)" -eq "$copies" ] || { echo "a copy of $1 failed" >&2; exit 1; }
  cat copy.* | awk -v raw="$raw" '
    function field(name,   v) { v = $0; sub(".*\"" name "\":", "", v); sub(/[^0-9].*/, "", v); return v }
    { bytes = field("compressed_bytes")
      comp += raw / 1e6 / (field("compress_ns") / 1e9)
      decomp += raw / 1e6 / (field("decompress_ns") / 1e9) }
    END { print bytes, comp, decomp }'
}
echo "processors: $copies ($cpus); speeds in MB/s, summed over the processors"
printf '%-16s %8s %8s | %10s %10s %6s | %10s %10s %6s\n' dataset 'ratio z' 'ratio r' 'comp z' 'comp r' 'z/r' 'decomp z' 'decomp r' 'z/r'
# Not through a pipe, which would hide a list that failed.
/zig/pcodec-bench list > list.txt
while read -r ds dtype _ <&3; do
  case "$ds" in *"$filter"*) ;; *) continue ;; esac
  /zig/pcodec-bench gen "$ds" "$n" data.bin
  raw=$(wc -c < data.bin)
  z=$(measure /zig/pcodec-bench file "$dtype" "$level" auto auto 262144 "$iters" data.bin $zig_opts)
  r=$(measure /ref/pco-ref bench "$dtype" "$level" auto auto 262144 "$iters" data.bin)
  echo "$ds $raw $z $r" | awk '{
    printf "%-16s %8.3f %8.3f | %10.1f %10.1f %6.2f | %10.1f %10.1f %6.2f\n", $1, $2 / $3, $2 / $6,
      $4, $7, $4 / $7, $5, $8, $5 / $8 }'
done 3< list.txt
JOB

docker run --rm --network none --cpuset-cpus "$BENCH_CPU" \
  --user "$(id -u):$(id -g)" \
  -v "$REF:/ref:ro" \
  -v "$ZIG_BIN:/zig:ro" \
  -v "$WORK:/work" \
  -w /work \
  "$IMAGE" sh /work/job.sh "$N" "$LEVEL" "$ITERS" "$FILTER" "$CPUS" "$ZIG_OPTS"
