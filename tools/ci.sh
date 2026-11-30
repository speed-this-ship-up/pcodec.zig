#!/bin/sh
# Everything a change must pass, on this machine and on a second machine of
# the other architecture at the same time:
#
#   check      make check: formatting, the tests in Debug, ReleaseSafe and
#              ReleaseFast, on the portable paths and, for the threaded
#              code, under ThreadSanitizer; the build and the tool
#   difftest   each implementation reads what the other writes (Docker)
#   v4         on x86-64, the copy for AVX-512 under Intel SDE, if it is
#              found: SDE_DIR in .env (Docker)
#   cross      on x86-64, i386, armv7, s390x and Windows under emulators,
#              macOS built: tools/cross-test.sh (Docker)
#   fuzz       tools/fuzz.sh, with the corpus kept between runs
#
#   tools/ci.sh            here and on $CI_REMOTE
#   tools/ci.sh --here     here only
#
# CI_REMOTE      ssh host of the second machine; empty for none
# CI_REMOTE_DIR  the copy of the project there, from its home directory
#                (default tmp/pcodec.zig); this tree is copied over it,
#                without .git and tmp/
# CI_REMOTE_ZIG  the compiler there (default zig)
# FUZZ_SECONDS   fuzzing time per machine (default 900)
# ZIG            the compiler here (default zig)
#
# The three CI_REMOTE settings belong to the machine, not to the project:
# they are read from KEY=value lines of .env, which is not committed. The
# environment overrides .env.
#
# Logs go to tmp/ci/<time>/<architecture>/; the script exits with 1 if any
# step failed on either machine.
set -eu

HERE=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
ROOT=$(CDPATH= cd -- "$HERE/.." && pwd)

. "$HERE/dotenv.sh"
dotenv "$ROOT/.env" CI_REMOTE CI_REMOTE_DIR CI_REMOTE_ZIG

ZIG=${ZIG:-zig}
FUZZ_SECONDS=${FUZZ_SECONDS:-900}
CI_REMOTE=${CI_REMOTE:-}
CI_REMOTE_DIR=${CI_REMOTE_DIR:-tmp/pcodec.zig}
CI_REMOTE_ZIG=${CI_REMOTE_ZIG:-zig}
RUN_DIR=${CI_RUN_DIR:-"$ROOT/tmp/ci/$(date +%Y%m%d-%H%M%S)"}
cd "$ROOT"

# The steps on this machine, one log each; every step runs even if one
# before it failed.
run_here() {
  logs="$RUN_DIR/$(uname -m)"
  mkdir -p "$logs"
  failed=0
  step() {
    name=$1
    shift
    started=$(date +%s)
    if "$@" > "$logs/$name.log" 2>&1; then
      result=ok
    else
      result=FAIL
      failed=1
    fi
    printf '%-4s %-8s %5ss  %s\n' "$result" "$name" "$(( $(date +%s) - started ))" "$logs/$name.log"
  }
  step check make check ZIG="$ZIG"
  step ref-build tools/rust-ref/run.sh build
  step difftest tools/difftest.sh
  # The copy for AVX-512, where Intel's emulator is at hand.
  if [ "$(uname -m)" = x86_64 ]; then
    if tools/sde-test.sh --available; then
      step v4 env ZIG="$ZIG" tools/sde-test.sh
    else
      echo "skip v4       no Intel SDE: set SDE_DIR in .env"
    fi
  fi
  if [ "$(uname -m)" = x86_64 ]; then
    step cross env ZIG="$ZIG" tools/cross-test.sh
  fi
  step fuzz env ZIG="$ZIG" tools/fuzz.sh "$FUZZ_SECONDS"
  # What the fuzzer reached, or where its failures are.
  sed 's/^/     /' "$logs/fuzz.log"
  return "$failed"
}

if [ "${1:-}" = --here ] || [ -z "$CI_REMOTE" ]; then
  echo "== $(uname -m) (here)"
  run_here
  exit $?
fi

# The second machine works on a copy of this tree, at the same time.
remote_out="$RUN_DIR/remote.txt"
mkdir -p "$RUN_DIR"
(
  set -e
  rsync -a --delete --exclude /tmp/ --exclude /.git/ --exclude /.env --exclude /.zig-cache/ "$ROOT/" "$CI_REMOTE:$CI_REMOTE_DIR/"
  remote_run="tmp/ci/$(basename "$RUN_DIR")"
  status=0
  ssh "$CI_REMOTE" "cd $CI_REMOTE_DIR && ZIG=$CI_REMOTE_ZIG FUZZ_SECONDS=$FUZZ_SECONDS CI_RUN_DIR=\$PWD/$remote_run tools/ci.sh --here" || status=$?
  rsync -a "$CI_REMOTE:$CI_REMOTE_DIR/$remote_run/" "$RUN_DIR/"
  exit "$status"
) > "$remote_out" 2>&1 &
remote_pid=$!

echo "== $(uname -m) (here)"
here_status=0
run_here || here_status=1
remote_status=0
wait "$remote_pid" || remote_status=1
echo "== $CI_REMOTE"
cat "$remote_out"
echo "logs: $RUN_DIR"
[ "$here_status" -eq 0 ] && [ "$remote_status" -eq 0 ]
