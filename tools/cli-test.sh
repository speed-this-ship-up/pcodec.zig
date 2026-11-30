#!/bin/sh
# End-to-end test of the `pcodec` command-line tool: what the unit tests of
# its parts cannot see. Exit codes, what a failed or killed run leaves
# behind, outputs that are not regular files, permissions, files with data
# after their end.
#
#   tools/cli-test.sh [path of pcodec]     (default tmp/zig-out/bin/pcodec)
set -eu

HERE=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
ROOT=$(CDPATH= cd -- "$HERE/.." && pwd)
PCODEC=${1:-$ROOT/tmp/zig-out/bin/pcodec}
[ -x "$PCODEC" ] || { echo "missing $PCODEC; build it first" >&2; exit 2; }
mkdir -p "$ROOT/tmp"
WORK=$(mktemp -d "$ROOT/tmp/XXXXXX-cli-test")
trap 'rm -rf "$WORK"' EXIT INT TERM
cd "$WORK"

checks=0
fails=0
ok() { checks=$((checks + 1)); }
fail() { checks=$((checks + 1)); fails=$((fails + 1)); echo "FAIL: $1"; }
# expect_status <status> <what> <command...>: the command exits with it.
expect_status() {
  want=$1; what=$2; shift 2
  set +e; "$@" > out.txt 2> err.txt; got=$?; set -e
  if [ "$got" -eq "$want" ]; then ok; else fail "$what: exit $got, expected $want: $(cat err.txt)"; fi
}
# Nothing but the named files may be in the directory `d`.
expect_only() {
  what=$1; shift
  left=$(ls -A d | sort | tr '\n' ' ')
  want=$(printf '%s\n' "$@" | sort | tr '\n' ' ')
  if [ "$left" = "$want" ]; then ok; else fail "$what: directory holds [$left], expected [$want]"; fi
}
mode_of() { stat -c %a "$1"; }

# 100000 doubles, a ramp with a little noise in the low bytes.
LC_ALL=C awk 'BEGIN { for (i = 0; i < 100000; i++) printf "%c%c%c%c%c%c%c%c", i % 251, (i * 7) % 256, 0, 0, i % 256, int(i / 256) % 256, 0x40, 0x40 }' > nums.bin
[ "$(wc -c < nums.bin)" -eq 800000 ] || { echo "this awk cannot write binary data" >&2; exit 2; }
mkdir d

# Round trip, and the same bytes for any number of threads.
expect_status 0 "compress" "$PCODEC" compress --dtype f64 --chunk-n 7000 nums.bin d/a.pco
expect_status 0 "compress on 8 threads" "$PCODEC" compress --dtype f64 --chunk-n 7000 --threads 8 nums.bin d/b.pco
if cmp -s d/a.pco d/b.pco; then ok; else fail "1 and 8 threads wrote different files"; fi
expect_status 0 "decompress" "$PCODEC" decompress d/a.pco d/back.bin
if cmp -s nums.bin d/back.bin; then ok; else fail "round trip changed the numbers"; fi
expect_only "after successful runs" a.pco b.pco back.bin
expect_status 0 "inspect" "$PCODEC" inspect d/a.pco
if grep -q '^total: 100000 numbers in 15 chunk' out.txt; then ok; else fail "inspect total: $(tail -1 out.txt)"; fi
rm d/b.pco d/back.bin

# Bad usage is status 2, a bad file status 1, and neither leaves a file.
expect_status 2 "level 13" "$PCODEC" compress --dtype f64 --level 13 nums.bin d/x.pco
expect_status 2 "float mode for integers" "$PCODEC" compress --dtype i32 --mode fmult:0.1 nums.bin d/x.pco
expect_status 2 "chunk size 0" "$PCODEC" compress --dtype f64 --chunk-n 0 nums.bin d/x.pco
expect_status 2 "no arguments" "$PCODEC"
expect_status 1 "missing input" "$PCODEC" compress --dtype f64 nowhere.bin d/x.pco
head -c 799999 nums.bin > ragged.bin
expect_status 1 "input of 7 odd bytes" "$PCODEC" compress --dtype f64 ragged.bin d/x.pco
head -c "$(($(wc -c < d/a.pco) / 2))" d/a.pco > cut.pco
expect_status 1 "truncated file" "$PCODEC" decompress cut.pco d/x.bin
expect_only "after failed runs" a.pco

# A damaged file is still described as far as it goes.
expect_status 1 "inspect of a truncated file" "$PCODEC" inspect cut.pco
if grep -q '^standalone version' out.txt; then ok; else fail "inspect printed nothing for a truncated file"; fi

# Data after the end of a file is an error, not silence: two files joined
# would lose the second half of their numbers.
cat d/a.pco d/a.pco > joined.pco
expect_status 1 "decompress of two joined files" "$PCODEC" decompress joined.pco d/x.bin
if grep -q 'files joined together' err.txt; then ok; else fail "joined files: $(cat err.txt)"; fi
expect_status 1 "inspect of two joined files" "$PCODEC" inspect joined.pco
if grep -q '^total: 100000 numbers' out.txt; then ok; else fail "inspect of joined files shows no total"; fi
expect_only "after joined files" a.pco

# Decisions taken over from chunk to chunk: the same bytes on any number of
# threads over many groups of chunks, and the same numbers back with or
# without them.
expect_status 0 "compress 67 chunks" "$PCODEC" compress --dtype f64 --chunk-n 1500 nums.bin d/many.pco
expect_status 0 "compress 67 chunks on 8 threads" "$PCODEC" compress --dtype f64 --chunk-n 1500 --threads 8 nums.bin d/many8.pco
if cmp -s d/many.pco d/many8.pco; then ok; else fail "1 and 8 threads wrote different files of 67 chunks"; fi
expect_status 0 "compress deciding every chunk" "$PCODEC" compress --dtype f64 --chunk-n 1500 --decide-every-chunk nums.bin d/every.pco
expect_status 0 "decompress what was decided every chunk" "$PCODEC" decompress d/every.pco d/back.bin
if cmp -s nums.bin d/back.bin; then ok; else fail "deciding every chunk changed the numbers"; fi
rm d/many.pco d/many8.pco d/every.pco d/back.bin

# The chunk index: written unless --no-index, shown by inspect, and used by
# --first, --count and --threads; a pipe, which has no positions, and a
# file without it are read from the start.
expect_status 0 "compress without the index" "$PCODEC" compress --dtype f64 --chunk-n 7000 --no-index nums.bin d/plain.pco
if [ "$(wc -c < d/a.pco)" -eq $(( $(wc -c < d/plain.pco) + 16 * 16 + 20 )) ]; then ok; else fail "the index of 15 chunks is not 276 bytes"; fi
expect_status 0 "inspect with the index" "$PCODEC" inspect d/a.pco
if grep -q '^chunk index: 276 bytes' out.txt; then ok; else fail "inspect: $(tail -n 1 out.txt)"; fi
expect_status 0 "inspect without the index" "$PCODEC" inspect d/plain.pco
if grep -q '^chunk index: none' out.txt; then ok; else fail "inspect without: $(tail -n 1 out.txt)"; fi
for file in a plain; do
  for range in "0 1" "6999 2" "7000 7000" "12345 30000" "99990 100" "100000 5" "0 100000"; do
    first=${range% *}
    count=${range#* }
    expect_status 0 "numbers $first+$count of $file" "$PCODEC" decompress --first "$first" --count "$count" --threads 3 "d/$file.pco" d/range.bin
    tail -c +$((first * 8 + 1)) nums.bin | head -c $((count * 8)) > want.bin
    if cmp -s want.bin d/range.bin; then ok; else fail "numbers $first+$count of $file differ"; fi
  done
done
expect_status 0 "decompress on 4 threads" "$PCODEC" decompress --threads 4 d/a.pco d/back.bin
if cmp -s nums.bin d/back.bin; then ok; else fail "4 threads changed the numbers"; fi
mkfifo pipe
cat d/a.pco > pipe &
writer=$!
expect_status 0 "a range from a pipe" "$PCODEC" decompress --first 12345 --count 30000 --threads 2 pipe d/range.bin
# A run that failed before it opened the pipe would leave the writer
# waiting for ever.
kill "$writer" 2> /dev/null || true
wait "$writer" 2> /dev/null || true
tail -c +$((12345 * 8 + 1)) nums.bin | head -c $((30000 * 8)) > want.bin
if cmp -s want.bin d/range.bin; then ok; else fail "a range from a pipe differs"; fi
# A byte of the index damaged: the whole file is refused, read either way.
size=$(wc -c < d/a.pco)
{ head -c $((size - 30)) d/a.pco; printf '\125'; tail -c +$((size - 28)) d/a.pco; } > damaged.pco
if cmp -s d/a.pco damaged.pco; then fail "the damage changed nothing"; else ok; fi
expect_status 1 "decompress with a damaged index" "$PCODEC" decompress damaged.pco d/x.bin
expect_status 1 "decompress on threads with a damaged index" "$PCODEC" decompress --threads 2 damaged.pco d/x.bin
rm d/plain.pco d/range.bin d/back.bin
expect_only "after the index" a.pco

# Permissions: those of the file replaced, else those of the input.
chmod 600 nums.bin
expect_status 0 "compress of a private input" "$PCODEC" compress --dtype f64 nums.bin d/private.pco
[ "$(mode_of d/private.pco)" = 600 ] && ok || fail "output of a 600 input has mode $(mode_of d/private.pco)"
chmod 644 nums.bin
expect_status 0 "replacing a private output" "$PCODEC" compress --dtype f64 nums.bin d/private.pco
[ "$(mode_of d/private.pco)" = 600 ] && ok || fail "replaced 600 output has mode $(mode_of d/private.pco)"
rm d/private.pco

# A pipe and a symbolic link stay what they are.
mkfifo d/pipe
cat d/pipe > piped.bin &
reader=$!
expect_status 0 "decompress into a pipe" "$PCODEC" decompress d/a.pco d/pipe
wait "$reader"
[ -p d/pipe ] && ok || fail "the pipe was replaced by a file"
if cmp -s nums.bin piped.bin; then ok; else fail "numbers through the pipe differ"; fi
rm d/pipe
: > target.bin
ln -s ../target.bin d/link
expect_status 0 "decompress into a symbolic link" "$PCODEC" decompress d/a.pco d/link
[ -L d/link ] && ok || fail "the symbolic link was replaced by a file"
if cmp -s nums.bin target.bin; then ok; else fail "numbers through the link differ"; fi
rm d/link
expect_status 0 "decompress into /dev/null" "$PCODEC" decompress d/a.pco /dev/null
expect_only "after special outputs" a.pco

# A failed write names the output and its cause, and leaves nothing: on a
# full device, and past the limit of the file size.
if [ -c /dev/full ]; then
  expect_status 1 "decompress into a full device" "$PCODEC" decompress d/a.pco /dev/full
  if grep -q '/dev/full: NoSpaceLeft' err.txt; then ok; else fail "full device: $(cat err.txt)"; fi
fi
set +e; ( ulimit -f 16; exec "$PCODEC" decompress d/a.pco d/big.bin ) > out.txt 2> err.txt; status=$?; set -e
[ "$status" -eq 1 ] && ok || fail "write past the file size limit: exit $status, expected 1"
if grep -q 'd/big.bin: FileTooBig' err.txt; then ok; else fail "file size limit: $(cat err.txt)"; fi
expect_only "after failed writes" a.pco

# A run that is terminated takes its temporary file along.
if [ "$(uname -s)" = Linux ]; then
  i=0; while [ "$i" -lt 60 ]; do cat nums.bin; i=$((i + 1)); done > big.bin
  "$PCODEC" compress --dtype f64 --level 12 big.bin d/killed.pco &
  pid=$!
  # Until its temporary file is there, then the signal.
  tries=0
  while [ "$(ls -A d | wc -l)" -lt 2 ] && kill -0 "$pid" 2> /dev/null && [ "$tries" -lt 500 ]; do tries=$((tries + 1)); sleep 0.01; done
  if kill -TERM "$pid" 2> /dev/null; then
    set +e; wait "$pid"; status=$?; set -e
    [ "$status" -eq 143 ] && ok || fail "terminated run exited with $status, expected 143"
    expect_only "after a terminated run" a.pco
  else
    wait "$pid" || true
    rm -f d/killed.pco
    echo "note: the run finished before it could be terminated; not checked"
  fi
fi

# The standard input and output, written -.
expect_status 0 "compress from a pipe to a pipe" sh -c "cat nums.bin | '$PCODEC' compress --dtype f64 --chunk-n 7000 - - > d/piped.pco"
expect_status 0 "decompress from a pipe to a pipe" sh -c "cat d/piped.pco | '$PCODEC' decompress - - > d/piped.bin"
if cmp -s nums.bin d/piped.bin; then ok; else fail "the round trip through pipes changed the numbers"; fi
expect_status 0 "decompress a file to the standard output" sh -c "'$PCODEC' decompress --first 5 --count 10 d/a.pco - > d/part.bin"
if tail -c +41 nums.bin | head -c 80 | cmp -s - d/part.bin; then ok; else fail "a range to the standard output"; fi
expect_status 0 "inspect the standard input" sh -c "'$PCODEC' inspect - < d/a.pco > /dev/null"
rm d/piped.pco d/piped.bin d/part.bin

# A NumPy file: the type from its header, the numbers after it.
npy_header() {
  dict="{'descr': '$1', 'fortran_order': False, 'shape': ($2,), }"
  len=$(( ${#dict} + 1 ))
  pad=$(( (64 - (10 + len) % 64) % 64 ))
  len=$(( len + pad ))
  printf '\223NUMPY\001\000'
  printf "$(printf '\\%03o\\%03o' $((len % 256)) $((len / 256)))"
  printf '%s' "$dict"
  awk -v n="$pad" 'BEGIN { for (i = 0; i < n; i++) printf " " }'
  printf '\n'
}
{ npy_header '<f8' 100000; cat nums.bin; } > nums.npy
expect_status 0 "compress a .npy file" "$PCODEC" compress --chunk-n 7000 nums.npy d/n.pco
expect_status 0 "decompress it" "$PCODEC" decompress d/n.pco d/n.bin
if cmp -s nums.bin d/n.bin; then ok; else fail "the .npy round trip changed the numbers"; fi
expect_status 1 "a .npy file of another type than --dtype" "$PCODEC" compress --dtype i64 nums.npy d/x.pco
if grep -q 'holds f64 numbers, not i64' err.txt; then ok; else fail "the type mismatch message: $(cat err.txt)"; fi
{ npy_header '<f8' 100001; cat nums.bin; } > short.npy
expect_status 1 "a .npy file shorter than its shape" "$PCODEC" compress short.npy d/x.pco
expect_status 0 "a .npy file through a pipe" sh -c "cat nums.npy | '$PCODEC' compress --input-format npy - - > d/np.pco"
rm d/n.pco d/n.bin d/np.pco

# A column of a CSV file, by name, with a header.
LC_ALL=C awk 'BEGIN { print "id;name;\"count, total\""; for (i = 0; i < 5000; i++) printf "%d;\"n %d\";%d\r\n", i, i, i * 3 - 7000 }' > table.csv
expect_status 0 "compress a CSV column by name" "$PCODEC" compress --dtype i32 --delimiter ';' --column 'count, total' table.csv d/t.pco
expect_status 0 "decompress it" "$PCODEC" decompress d/t.pco d/t.bin
LC_ALL=C awk 'BEGIN { for (i = 0; i < 5000; i++) print i * 3 - 7000 }' > want.txt
od -An -v -t d4 d/t.bin | tr -s ' ' '\n' | sed '/^$/d' > got.txt
if cmp -s want.txt got.txt; then ok; else fail "the CSV column came back different"; fi
printf 'a\n1\n2\nthree\n' > bad.csv
expect_status 1 "a CSV field that is not a number" "$PCODEC" compress --dtype i32 bad.csv d/x.pco
if grep -q "record 4: 'three' is not a i32" err.txt; then ok; else fail "the CSV message: $(cat err.txt)"; fi
rm d/t.pco d/t.bin
expect_only "after the formats" a.pco

# A damaged file: the message names the reason, the chunk and the byte.
expect_status 0 "compress with checksums" "$PCODEC" compress --dtype f64 --chunk-n 7000 --checksum nums.bin d/c.pco
size=$(wc -c < d/c.pco)
printf '\377' | dd of=d/c.pco bs=1 seek=$((size / 2)) conv=notrunc 2> /dev/null
expect_status 1 "decompress a damaged file" "$PCODEC" decompress d/c.pco d/x.bin
if grep -q 'in chunk [0-9]* at byte [0-9]*' err.txt; then ok; else fail "the place of the damage: $(cat err.txt)"; fi
head -c $((size / 3)) d/c.pco > d/short.pco
expect_status 1 "decompress a truncated file" "$PCODEC" decompress d/short.pco d/x.bin
if grep -q '(input_ends) in chunk [0-9]* at byte [0-9]*' err.txt; then ok; else fail "the place of the end: $(cat err.txt)"; fi
rm d/c.pco d/short.pco
expect_only "after damaged files" a.pco

# Media: bit for bit, and a damaged container is an error.
{ printf 'P5\n# a test\n64 48\n255\n'; head -c 3072 nums.bin; printf 'trailer'; } > image.pgm
expect_status 0 "media-compress" "$PCODEC" media-compress image.pgm d/image.pcom
expect_status 0 "media-decompress" "$PCODEC" media-decompress d/image.pcom d/image.pgm
if cmp -s image.pgm d/image.pgm; then ok; else fail "media round trip changed the file"; fi
# Byte 9 is the byte order of the samples, 1 for an image; 8-bit samples
# have none, so only the checksum of the header can tell.
{ head -c 8 d/image.pcom; printf '\000'; tail -c +10 d/image.pcom; } > damaged.pcom
if cmp -s d/image.pcom damaged.pcom; then fail "the damage changed nothing"; else ok; fi
expect_status 1 "media-decompress of a damaged header" "$PCODEC" media-decompress damaged.pcom d/x.pgm
expect_only "after media" a.pco image.pcom image.pgm

echo "checks: $checks, failures: $fails"
[ "$fails" -eq 0 ]
