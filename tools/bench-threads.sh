#!/bin/sh
# Speed of `parallel.compress` with 1, 2, 4, ... chunks compressed at the
# same time, up to the number of processors, on a few of the synthetic
# datasets. Needs `zig build -Doptimize=ReleaseFast --prefix tmp/zig-out`.
#
#   tools/bench-threads.sh [megabytes] [level] [iters] [name filter]
#
# Every dataset is `megabytes` of numbers, 512 by default: a call that takes
# a few milliseconds per thread measures the start of the threads and the
# mapping of their working memory more than the compression.
set -eu

HERE=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
ROOT=$(CDPATH= cd -- "$HERE/.." && pwd)
MEGABYTES=${1:-512}
LEVEL=${2:-8}
ITERS=${3:-3}
FILTER=${4:-}
for value in "$MEGABYTES" "$LEVEL" "$ITERS"; do
  case "$value" in ''|*[!0-9]*) echo "megabytes, level and iters must be numbers" >&2; exit 2 ;; esac
done
BENCH="$ROOT/tmp/zig-out/bin/pcodec-bench"
[ -x "$BENCH" ] || { echo "missing $BENCH; build it first (see the header of $0)" >&2; exit 2; }
WORK=$(mktemp -d "$ROOT/tmp/XXXXXX-threads")
trap 'rm -rf "$WORK"' EXIT INT TERM

# 1, 2, 4, ... and the number of processors itself.
PROCESSORS=$(getconf _NPROCESSORS_ONLN)
COUNTS=$(awk -v max="$PROCESSORS" 'BEGIN { for (c = 1; c < max; c *= 2) printf "%d ", c; print max }')

printf '%-16s' dataset
for count in $COUNTS; do printf ' %9s' "x$count"; done
printf '   MB/s; in brackets, times one chunk at a time\n'
for spec in "i64_cents i64 8" "f64_decimal f64 8" "i32_walk i32 4" "u16_image u16 2" "f32_cosine f32 4"; do
  set -- $spec
  case "$1" in *"$FILTER"*) ;; *) continue ;; esac
  "$BENCH" gen "$1" "$((MEGABYTES * 1000000 / $3))" "$WORK/data.bin"
  raw=$(wc -c < "$WORK/data.bin")
  # shellcheck disable=SC2086
  "$BENCH" threads "$2" "$LEVEL" auto auto 262144 "$ITERS" "$WORK/data.bin" $COUNTS | awk -v ds="$1" -v raw="$raw" '
    function field(name,   v) { v = $0; sub(".*\"" name "\":", "", v); sub(/[^0-9].*/, "", v); return v }
    { speed[NR] = raw / 1e6 / (field("compress_ns") / 1e9) }
    END { printf "%-16s", ds; for (i = 1; i <= NR; i++) printf " %9.0f", speed[i]; printf "   [";
          for (i = 1; i <= NR; i++) printf "%s%.1f", (i > 1 ? " " : ""), speed[i] / speed[1]; print "]" }'
done
