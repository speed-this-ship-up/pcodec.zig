#!/bin/sh
# Fuzzes every fuzz test of the library for a given time, each test in a
# process of its own, with coverage feedback and a corpus that is kept
# between runs in tmp/fuzz/<architecture>/.
#
#   tools/fuzz.sh [seconds]          (default 900)
#
# A test runs in rounds of about a minute until the time is up; the first
# round, which also compiles the test, may run over. A failure ends
# that test: its log and the input that failed are copied to
# tmp/fuzz/<architecture>/failures/, and the script exits with 1 once every
# test has ended. Replay such an input with
#
#   zig build test-pcodec -Dtest-filter='<test name>' -Dfuzz-input=<file>
#
# ZIG names the compiler (default zig).
set -eu

HERE=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
ROOT=$(CDPATH= cd -- "$HERE/.." && pwd)
SECONDS_TOTAL=${1:-900}
# A first round to learn the speed of a test; then rounds of about this
# many seconds.
FIRST_ROUND=10000
ROUND_SECONDS=60
ZIG=${ZIG:-zig}
case "$SECONDS_TOTAL" in ''|*[!0-9]*) echo "seconds must be a number" >&2; exit 2 ;; esac
STATE="$ROOT/tmp/fuzz/$(uname -m)"
mkdir -p "$STATE/failures"

# Every test whose name begins with "fuzz:" is a fuzz test.
grep -h '^test "fuzz: ' "$ROOT"/src/*.zig "$ROOT"/src/*/*.zig | sed 's/^test "\(.*\)" {$/\1/' > "$STATE/tests.txt"
[ -s "$STATE/tests.txt" ] || { echo "no fuzz test found" >&2; exit 1; }
DEADLINE=$(( $(date +%s) + SECONDS_TOTAL ))

# How many inputs the next round gets, after one of $1 inputs that took $2
# seconds: as many as fit in a minute, or in what is left of the time if
# that is less. The tests run at very different speeds, so a fixed count
# overran the time by ten minutes.
next_round() {
  left=$(( DEADLINE - $(date +%s) ))
  [ "$left" -lt "$ROUND_SECONDS" ] || left=$ROUND_SECONDS
  [ "$left" -gt 1 ] || left=1
  seconds=$2
  [ "$seconds" -gt 0 ] || seconds=1
  next=$(( $1 * left / seconds ))
  [ "$next" -ge 1000 ] || next=1000
  echo "$next"
}

# Fuzzes the test named $1 until the deadline. Its cache, and with it its
# corpus, is a directory named after the test, so that tests added or
# removed leave the others' corpora where they were.
fuzz_test() {
  name=$1
  dir="$STATE/$(printf '%s' "$name" | cksum | cut -d ' ' -f 1)"
  mkdir -p "$dir"
  printf '%s\n' "$name" > "$dir/name.txt"
  rounds=0
  round_n=$FIRST_ROUND
  while [ "$rounds" -eq 0 ] || [ "$(date +%s)" -lt "$DEADLINE" ]; do
    rounds=$((rounds + 1))
    status=0
    started=$(date +%s)
    ZIG_LOCAL_CACHE_DIR="$dir/local" ZIG_GLOBAL_CACHE_DIR="$STATE/global" \
      "$ZIG" build test-pcodec -Doptimize=ReleaseSafe -Dtest-filter="$name" --fuzz="$round_n" \
      --prefix "$dir/prefix" > "$dir/last.log" 2>&1 || status=$?
    round_n=$(next_round "$round_n" "$(( $(date +%s) - started ))")
    # Zig 0.17.1 reports an input that failed, and saves it, but still
    # exits with 0.
    if [ "$status" -ne 0 ] || [ -f "$dir/local/f/crash" ] || grep -q 'input saved to' "$dir/last.log"; then
      stamp=$(date +%Y%m%d-%H%M%S)-$(basename "$dir")
      cp "$dir/last.log" "$STATE/failures/$stamp.log"
      input=
      if [ -f "$dir/local/f/crash" ]; then
        mv "$dir/local/f/crash" "$STATE/failures/$stamp.input"
        input=", input $STATE/failures/$stamp.input"
      fi
      echo "FAIL $name: log $STATE/failures/$stamp.log$input"
      return 1
    fi
  done
  runs=$(grep '^Runs:' "$dir/last.log" | sed 's/.*-> //')
  coverage=$(grep '^Coverage:' "$dir/last.log" | sed 's/.*-> //')
  echo "ok   $name: $rounds rounds, $runs inputs in all, coverage $coverage"
}

pids=
while IFS= read -r name; do
  fuzz_test "$name" &
  pids="$pids $!"
done < "$STATE/tests.txt"
status=0
for pid in $pids; do
  wait "$pid" || status=1
done
exit "$status"
