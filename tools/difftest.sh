#!/bin/sh
# Differential test against the reference implementation of pco.
#
# For every synthetic dataset and a matrix of settings it checks that
#   * what pcodec.zig compresses, the reference decompresses to the input;
#   * what the reference compresses, pcodec.zig decompresses to the input;
# and reports both compressed sizes. The matrix runs with the reference's
# bins (--bins equal-count), where the two compressors are expected to make
# the same decisions; a few settings are repeated with the default bins. Everything runs in one container
# without network access; it needs `zig build -Doptimize=ReleaseFast
# --prefix tmp/zig-out` and `tools/rust-ref/run.sh build` to have run.
#
#   tools/difftest.sh [n]        (numbers per dataset, default 50000)
set -eu

IMAGE='rust:1.98.1-slim@sha256:4cd829461bd5c4d511c32e269da9cb8929223b666519d8004e35fc8d1d771ab7'
HERE=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
ROOT=$(CDPATH= cd -- "$HERE/.." && pwd)
N=${1:-50000}
case "$N" in ''|*[!0-9]*) echo "n must be a number" >&2; exit 2 ;; esac
# PCO_REF_STATE: a reference built elsewhere (see tools/rust-ref/run.sh).
REF="${PCO_REF_STATE:-$ROOT/tmp/rust-ref}/target/release"
ZIG_BIN="$ROOT/tmp/zig-out/bin"
for bin in "$REF/pco-ref" "$ZIG_BIN/pcodec" "$ZIG_BIN/pcodec-bench"; do
  [ -x "$bin" ] || { echo "missing $bin; build it first (see the header of $0)" >&2; exit 2; }
done
WORK=$(mktemp -d "$ROOT/tmp/XXXXXX-difftest")
trap 'rm -rf "$WORK"' EXIT INT TERM

cat > "$WORK/job.sh" <<'JOB'
set -eu
n=$1
fails=0
checks=0
check() { # dataset dtype level mode delta chunk_n [bins]
  ds=$1; dtype=$2; level=$3; mode=$4; delta=$5; chunk=$6; bins=${7:-equal-count}
  tag="$ds level=$level mode=$mode delta=$delta chunk=$chunk bins=$bins"
  checks=$((checks + 1))
  # Without the chunk index, which the reference does not write, so that
  # the two files can be compared; one with it is read below.
  if ! /zig/pcodec compress --dtype "$dtype" --level "$level" --mode "$mode" --delta "$delta" --chunk-n "$chunk" --bins "$bins" --no-index "$ds.bin" z.pco 2>err.txt; then
    echo "FAIL zig compress: $tag: $(cat err.txt)"; fails=$((fails + 1)); return
  fi
  if ! /ref/pco-ref compress "$dtype" "$level" "$mode" "$delta" "$chunk" "$ds.bin" r.pco 2>err.txt; then
    echo "FAIL ref compress: $tag: $(cat err.txt)"; fails=$((fails + 1)); return
  fi
  if ! /ref/pco-ref decompress "$dtype" z.pco zr.bin 2>err.txt || ! cmp -s "$ds.bin" zr.bin; then
    echo "FAIL zig -> ref: $tag: $(cat err.txt)"; fails=$((fails + 1)); return
  fi
  if ! /zig/pcodec decompress --dtype "$dtype" r.pco rz.bin 2>err.txt || ! cmp -s "$ds.bin" rz.bin; then
    echo "FAIL ref -> zig: $tag: $(cat err.txt)"; fails=$((fails + 1)); return
  fi
  zs=$(wc -c < z.pco); rs=$(wc -c < r.pco)
  # The tool always writes the uniform number type into the header and the
  # reference's simple API never does: one byte differs even when every
  # decision of the two compressors agrees.
  same=differ
  if [ "$zs" -eq "$rs" ] && [ "$(cmp -l z.pco r.pco | wc -l)" -le 1 ]; then same=same-payload; fi
  echo "ok   $tag zig=$zs ref=$rs $same"
}
# Not through a pipe: a pipe would hide a list that failed, and the run
# would end with no checks and no failures.
/zig/pcodec-bench list > list.txt
while read -r ds dtype _; do echo "$ds $dtype"; done < list.txt > datasets.txt
while read -r ds dtype; do
  /zig/pcodec-bench gen "$ds" "$n" "$ds.bin"
  # A file with the chunk index after its end: the reference reads it too.
  checks=$((checks + 1))
  if /zig/pcodec compress --dtype "$dtype" --chunk-n 7001 "$ds.bin" zi.pco 2>err.txt \
    && /ref/pco-ref decompress "$dtype" zi.pco zir.bin 2>err.txt && cmp -s "$ds.bin" zir.bin; then
    echo "ok   $ds with the chunk index: read by the reference"
  else
    echo "FAIL $ds with the chunk index: $(cat err.txt)"; fails=$((fails + 1))
  fi
  for level in 0 4 8 12; do check "$ds" "$dtype" "$level" auto auto 262144; done
  for level in 4 8; do check "$ds" "$dtype" "$level" auto auto 262144 cost-balanced; done
  check "$ds" "$dtype" 8 auto lookback 262144 cost-balanced
  check "$ds" "$dtype" 8 classic none 262144
  check "$ds" "$dtype" 8 auto consec:1 262144
  check "$ds" "$dtype" 8 auto consec:7 262144
  check "$ds" "$dtype" 8 auto lookback 262144
  check "$ds" "$dtype" 8 dict none 262144
  check "$ds" "$dtype" 6 auto auto 7001
  case "$dtype" in
    f*) check "$ds" "$dtype" 8 fmult:0.01 auto 262144
        check "$ds" "$dtype" 8 fquant:4 auto 262144 ;;
    *)  check "$ds" "$dtype" 8 imult:100 auto 262144 ;;
  esac
  case "$dtype" in
    *64) ;;
    *) check "$ds" "$dtype" 8 auto conv1:2 262144
       check "$ds" "$dtype" 8 classic conv1:6 262144 ;;
  esac
done < datasets.txt
echo "checks: $checks, failures: $fails"
[ "$checks" -gt 0 ] || { echo "no check ran" >&2; exit 1; }
[ "$fails" -eq 0 ]
JOB

docker run --rm --network none \
  --user "$(id -u):$(id -g)" \
  -v "$REF:/ref:ro" \
  -v "$ZIG_BIN:/zig:ro" \
  -v "$WORK:/work" \
  -w /work \
  "$IMAGE" sh /work/job.sh "$N"
