#!/bin/sh
# ClickHouse's PCO codec on its own pco (the Rust wrapper of ClickHouse's fork
# of pcodec) and on pcodec.zig, in one ClickHouse binary built from source in
# Docker: the codec's unit tests and SQL tests on both, then a benchmark of
# writing, merging and reading the datasets of pcodec-bench.
#
#   tools/clickhouse-bench.sh all      everything below, in order
#   tools/clickhouse-bench.sh image    the image to build and run in (tools/clickhouse/Dockerfile)
#   tools/clickhouse-bench.sh source   a copy of ClickHouse with the submodules it needs, patched
#   tools/clickhouse-bench.sh shim     pcodec.zig's implementation of the codec's C functions
#   tools/clickhouse-bench.sh build    ClickHouse
#   tools/clickhouse-bench.sh unit     the unit tests of the Rust wrapper, on both
#   tools/clickhouse-bench.sh test     ClickHouse's SQL tests of the codec on both, and
#                                      each reading what the other wrote
#   tools/clickhouse-bench.sh bench    the benchmark on both; writes results/bench.md
#
# One binary serves both: the patch renames the two C functions of the Rust
# wrapper (contrib/pcodec-cmake) and links tools/clickhouse/pco_dispatch.c,
# which hands each call to it or to pcodec.zig (tools/clickhouse/pco_shim.zig)
# by PCO_IMPL in the environment of the server.
#
# Settings, from the environment:
#   CH_SRC       a checkout of ClickHouse to copy (default tmp/github.com/ClickHouse);
#                the submodules are fetched from GitHub
#   CH_WORK      the copy, the build and the results; tens of gigabytes
#                (default tmp/clickhouse-bench)
#   CH_JOBS      compile jobs (default: one per 3 GB of available memory,
#                at most one per processor)
#   CH_MEMORY    the most memory the build may take, in MB (default: what is
#                available less 2 GB): the build fails, not the machine's
#                other programs
#   BENCH_N      numbers per dataset (default 20000000)
#   BENCH_CPUS   processors of the server (default 0-7)
#   BENCH_ITERS  runs of each timed write, the best kept (default 5)
#   BENCH_READS  runs of each timed read, the best kept (default 20)
#   BENCH_FILTER only the datasets whose name contains it
#   ZIG          the Zig compiler (default zig)
set -eu

HERE=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
ROOT=$(CDPATH= cd -- "$HERE/.." && pwd)
CH_SRC=${CH_SRC:-"$ROOT/tmp/github.com/ClickHouse"}
WORK=${CH_WORK:-"$ROOT/tmp/clickhouse-bench"}
BENCH_N=${BENCH_N:-20000000}
BENCH_CPUS=${BENCH_CPUS:-0-7}
BENCH_ITERS=${BENCH_ITERS:-5}
BENCH_READS=${BENCH_READS:-20}
ZIG=${ZIG:-zig}
IMAGE=pcodec-clickhouse-builder
SRC="$WORK/ClickHouse"
BUILD="$WORK/build"
RESULTS="$WORK/results"
SERVER=pcodec-clickhouse-bench
USER_ID="$(id -u):$(id -g)"

die() { echo "clickhouse-bench: $*" >&2; exit 1; }
# Made here, not by Docker, which would make them for root.
mkdir -p "$WORK" "$RESULTS" "$WORK/datasets"

# What a build of the codec needs, after ClickHouse's fast test
# (ci/jobs/fast_test.py); the fork of pcodec; and the sources the other
# members of the Rust workspace point at, which cargo reads even for the
# members that are not built.
SUBMODULES="contrib/sysroot contrib/magic_enum contrib/abseil-cpp contrib/boost contrib/zlib-ng
  contrib/libxml2 contrib/fmtlib contrib/cctz contrib/libdivide contrib/double-conversion
  contrib/llvm-project contrib/lz4 contrib/zstd contrib/zxc contrib/gdeflate contrib/re2
  contrib/sparsehash-c11 contrib/croaring contrib/miniselect contrib/xz contrib/zmij
  contrib/fast_float contrib/NuRaft contrib/jemalloc contrib/replxx contrib/wyhash
  contrib/c-ares contrib/morton-nd contrib/xxHash contrib/simdjson contrib/liburing
  contrib/libfiu contrib/yaml-cpp contrib/corrosion contrib/StringZilla contrib/rust_vendor
  contrib/clickstack contrib/musl contrib/heks contrib/sql-console contrib/optimized-routines
  contrib/arrow contrib/thrift contrib/flatbuffers contrib/snappy contrib/crc32c
  contrib/pcodec contrib/wasmtime contrib/delta-kernel-rs contrib/chdig"

# The target ClickHouse is built for by default, and pcodec.zig with it: musl,
# x86-64-v3, and on AArch64 its ARMv8.2 profile.
case "$(uname -m)" in
  x86_64) ZIG_TARGET=x86_64-linux-musl; ZIG_CPU=x86_64_v3 ;;
  aarch64) ZIG_TARGET=aarch64-linux-musl; ZIG_CPU=generic+v8_2a+dotprod+ssbs+rcpc+bf16+crc+aes+sha2 ;;
  *) die "unsupported machine $(uname -m)" ;;
esac

# Compile jobs: ClickHouse's translation units take up to 3 GB each.
jobs() {
  if [ -n "${CH_JOBS:-}" ]; then echo "$CH_JOBS"; return; fi
  avail_kb=$(awk '/^MemAvailable:/ {print $2}' /proc/meminfo)
  n=$((avail_kb / 3145728))
  cpus=$(getconf _NPROCESSORS_ONLN)
  [ "$n" -gt "$cpus" ] && n=$cpus
  [ "$n" -lt 1 ] && n=1
  echo "$n"
}

step_image() {
  docker build -t "$IMAGE" "$HERE/clickhouse"
}

step_source() {
  if [ ! -d "$SRC/.git" ]; then
    [ -e "$CH_SRC/.git" ] || die "no ClickHouse checkout at $CH_SRC (set CH_SRC)"
    git clone --quiet --depth 1 --no-local "file://$(CDPATH= cd -- "$CH_SRC" && pwd)" "$SRC"
  fi
  git -C "$SRC" submodule sync --quiet
  # shellcheck disable=SC2086
  git -C "$SRC" submodule init -- $SUBMODULES >/dev/null
  # shellcheck disable=SC2086
  git -C "$SRC" submodule update --depth 1 --single-branch --jobs 8 -- $SUBMODULES
  patch_source
  echo "ClickHouse $(git -C "$SRC" rev-parse --short HEAD), pco $(git -C "$SRC/contrib/pcodec" rev-parse --short HEAD)"
}

patch_source() {
  dir="$SRC/contrib/pcodec-cmake"
  grep -q 'clickhouse_add_rust_member(_ch_rust_pco FEATURE pco)' "$dir/CMakeLists.txt" ||
    grep -q '_ch_pco_dispatch' "$dir/CMakeLists.txt" ||
    die "contrib/pcodec-cmake/CMakeLists.txt is not what this script patches"
  sed -i 's/fn pco_compress(/fn rust_pco_compress(/; s/fn pco_decompress(/fn rust_pco_decompress(/' "$dir/src/lib.rs"
  grep -q 'fn rust_pco_compress(' "$dir/src/lib.rs" || die "the Rust wrapper's functions were not renamed"
  cp "$HERE/clickhouse/pco_dispatch.c" "$dir/pco_dispatch.c"
  cat > "$dir/CMakeLists.txt" <<'EOF'
option (ENABLE_PCO "Enable pco (pcodec) compression codec" ${ENABLE_LIBRARIES})
if (NOT ENABLE_PCO)
    message(STATUS "Not using pco")
    return()
endif()

clickhouse_add_rust_member(_ch_rust_pco FEATURE pco)
target_include_directories(_ch_rust_pco INTERFACE include)

# pcodec.zig's tools/clickhouse-bench.sh: the codec's two functions go through
# a dispatcher, to the Rust wrapper or, with PCO_IMPL=zig, to pcodec.zig.
add_library(_ch_pco_dispatch STATIC pco_dispatch.c)
target_include_directories(_ch_pco_dispatch PUBLIC include)
target_link_libraries(_ch_pco_dispatch PUBLIC _ch_rust_pco "${PCODEC_ZIG_LIBRARY}")
add_library(ch_rust::pco ALIAS _ch_pco_dispatch)
EOF
}

# pcodec.zig's pco_compress and pco_decompress, as a static library: with
# the prefix zig_ for the dispatcher of ClickHouse, and with their own names
# for the unit tests of the Rust wrapper. Position-independent: ClickHouse is
# a static PIE.
step_shim() {
  for variant in ch:zig_ plain:; do
    dir="$WORK/shim/${variant%%:*}"
    mkdir -p "$dir"
    printf 'pub const gather: ?bool = null;\npub const c_exports: bool = false;\n' > "$dir/build_options.zig"
    printf 'pub const prefix = "%s";\n' "${variant#*:}" > "$dir/shim_options.zig"
    ZIG_LOCAL_CACHE_DIR="$WORK/zig-cache" ZIG_GLOBAL_CACHE_DIR="$WORK/zig-cache" \
      "$ZIG" build-lib -O ReleaseFast -target "$ZIG_TARGET" -mcpu "$ZIG_CPU" -lc -fPIC \
      --dep pcodec --dep shim_options -Mroot="$HERE/clickhouse/pco_shim.zig" \
      --dep build_options -Mpcodec="$ROOT/src/root.zig" \
      -Mbuild_options="$dir/build_options.zig" -Mshim_options="$dir/shim_options.zig" \
      --name pco_shim -femit-bin="$dir/libpco_shim.a"
  done
}

in_image() {
  docker run --rm --user "$USER_ID" -e HOME=/tmp "$@"
}

step_build() {
  [ -f "$WORK/shim/ch/libpco_shim.a" ] || die "build the shim first: $0 shim"
  mkdir -p "$BUILD"
  n=$(jobs)
  memory=${CH_MEMORY:-$(awk '/^MemAvailable:/ {print int($2 / 1024) - 2048}' /proc/meminfo)}
  echo "building with $n jobs in at most $memory MB"
  in_image --memory "${memory}m" --memory-swap "${memory}m" -v "$SRC:/ch" -v "$BUILD:/build" -v "$WORK/shim/ch:/shim:ro" "$IMAGE" sh -c "
    set -e
    cmake -S /ch -B /build -G Ninja \
      -DCMAKE_C_COMPILER=clang-23 -DCMAKE_CXX_COMPILER=clang++-23 -DCMAKE_BUILD_TYPE=Release \
      -DENABLE_LIBRARIES=0 -DENABLE_TESTS=0 -DENABLE_UTILS=0 -DENABLE_THINLTO=0 \
      -DENABLE_NURAFT=1 -DENABLE_SIMDJSON=1 -DENABLE_JEMALLOC=1 -DENABLE_LIBURING=1 \
      -DENABLE_YAML_CPP=1 -DENABLE_RUST=1 -DENABLE_PARQUET=1 -DENABLE_PCO=1 \
      -DENABLE_CLICKHOUSE_SELF_EXTRACTING=0 -DCOMPILER_CACHE=disabled \
      -DPCODEC_ZIG_LIBRARY=/shim/libpco_shim.a > /build/cmake.log
    ninja -C /build -j $n clickhouse > /build/ninja.log
  " || die "the build failed; see $BUILD/cmake.log and $BUILD/ninja.log"
  ls -l "$BUILD/programs/clickhouse"
}

# The tests of the Rust wrapper, as they are, and the same tests against
# pcodec.zig's functions.
step_unit() {
  lib="$SRC/contrib/pcodec-cmake/src/lib.rs"
  # The original wrapper, before the renaming of the patch.
  git -C "$SRC" show HEAD:contrib/pcodec-cmake/src/lib.rs > "$WORK/lib.rs.orig"
  start=$(grep -n '^#\[cfg(test)\]' "$WORK/lib.rs.orig" | tail -n 1 | cut -d: -f1)
  [ -n "$start" ] || die "no tests in $lib"
  for impl in rust zig; do
    crate="$WORK/unit/$impl"
    mkdir -p "$crate/src"
    cat > "$crate/Cargo.toml" <<EOF
[package]
name = "pco-wrapper-tests-$impl"
version = "0.0.0"
edition = "2021"
publish = false

[workspace]

[dependencies]
pco = { path = "/pco/pco" }
half = "2"
EOF
  done
  cp "$WORK/lib.rs.orig" "$WORK/unit/rust/src/lib.rs"
  {
    cat <<'EOF'
//! The tests of ClickHouse's Rust wrapper of pco (contrib/pcodec-cmake),
//! against pcodec.zig's pco_compress and pco_decompress (tools/clickhouse/pco_shim.zig).
#![allow(unused_imports)]
use pco::ChunkConfig;

const PCO_OK: i32 = 0;
const PCO_WONT_FIT: i32 = 1;
const PCO_ERROR: i32 = -1;

extern "C" {
    fn pco_compress(number_type: u8, src: *const u8, n_values: u64, compression_level: i32, dst: *mut u8, dst_capacity: u64, out_size: *mut u64) -> i32;
    fn pco_decompress(element_width: u32, expected_number_type: u8, src: *const u8, src_size: u64, dst: *mut u8, n_values: u64, dst_capacity: u64) -> i32;
}

EOF
    sed -n "$start,\$p" "$WORK/lib.rs.orig"
  } > "$WORK/unit/zig/src/lib.rs"
  cat > "$WORK/unit/zig/build.rs" <<'EOF'
fn main() {
    println!("cargo:rustc-link-search=native=/shim");
    println!("cargo:rustc-link-lib=static=pco_shim");
    println!("cargo:rerun-if-changed=/shim/libpco_shim.a");
}
EOF
  mkdir -p "$WORK/cargo-home" "$WORK/unit/target"
  for impl in rust zig; do
    echo "== the Rust wrapper's tests on $impl"
    in_image -e CARGO_HOME=/cargo-home -e CARGO_TARGET_DIR="/target/$impl" \
      -v "$SRC/contrib/pcodec:/pco:ro" -v "$WORK/shim/plain:/shim:ro" -v "$WORK/unit/$impl:/work" \
      -v "$WORK/cargo-home:/cargo-home" -v "$WORK/unit/target:/target" -w /work "$IMAGE" \
      cargo test --release --quiet 2>&1 | tee "$RESULTS/unit-$impl.txt" | grep -E '^test |test result'
  done
}

# The server of PCO_IMPL=$1 on the data of $2, in the background.
start_server() {
  impl=$1
  data=$2
  mkdir -p "$data/log"
  # Named localhost: without a network the client's lookup of the
  # container's own name waits five seconds for a DNS that is not there.
  docker run -d --rm --name "$SERVER" --hostname localhost --network none --cpuset-cpus "$BENCH_CPUS" --user "$USER_ID" \
    -e PCO_IMPL="$impl" -v "$BUILD/programs:/ch:ro" -v "$data:/data" -v "$WORK/datasets:/datasets:ro" \
    -v "$SRC/tests/queries/0_stateless:/tests:ro" -w /data "$IMAGE" \
    /ch/clickhouse server -- --path=/data/ --tmp_path=/data/tmp/ --user_files_path=/data/user_files/ \
    --listen_host=127.0.0.1 --logger.console=0 --logger.log=/data/log/server.log \
    --logger.errorlog=/data/log/server.err.log \
    --query_log.database=system --query_log.table=query_log --query_log.flush_interval_milliseconds=1000 >/dev/null
  i=0
  until client -q 'SELECT 1' >/dev/null 2>&1; do
    i=$((i + 1))
    [ "$i" -lt 120 ] || die "the server of $impl did not start; see $data/log"
    sleep 1
  done
}

stop_server() {
  docker stop "$SERVER" >/dev/null 2>&1 || true
}

# A query to the server; client_in passes its standard input on, client
# does not, so that it reads nothing of a loop's input.
client() {
  docker exec "$SERVER" /ch/clickhouse client --enable_pco_codec=1 "$@"
}

client_in() {
  docker exec -i "$SERVER" /ch/clickhouse client --enable_pco_codec=1 "$@"
}

# ClickHouse's own tests of the codec, run as its test runner runs a .sql
# test (the client checks the errors a query is marked to expect): the output
# must be the reference and nothing may go to the standard error. Then each
# implementation reads a table the other wrote.
CODEC_TESTS="04512_pco_codec 04513_pco_codec_gating 05475_first_applicable_codec_pco 01222_system_codecs"

step_test() {
  : > "$RESULTS/sql-tests.txt"
  for impl in rust zig; do
    stop_server
    rm -rf "$WORK/server-test-$impl"
    start_server "$impl" "$WORK/server-test-$impl"
    for t in $CODEC_TESTS; do
      client -q "CREATE DATABASE IF NOT EXISTS t_$t"
      out="$RESULTS/sql-$impl-$t.txt"
      docker exec -i "$SERVER" /ch/clickhouse client --send_logs_level=warning --multiquery --database "t_$t" \
        < "$SRC/tests/queries/0_stateless/$t.sql" > "$out" 2> "$out.err" || true
      if cmp -s "$out" "$SRC/tests/queries/0_stateless/$t.reference" && [ ! -s "$out.err" ]; then verdict=ok; else verdict=FAIL; fi
      echo "$impl $t $verdict" | tee -a "$RESULTS/sql-tests.txt"
    done
    stop_server
  done
  for t in $CODEC_TESTS; do
    if cmp -s "$RESULTS/sql-rust-$t.txt" "$RESULTS/sql-zig-$t.txt"; then same=same; else same=DIFFERENT; fi
    echo "rust and zig give the $same output for $t" | tee -a "$RESULTS/sql-tests.txt"
  done
  cross_read
}

# A table of every numeric type written by one implementation and read by the other.
cross_read() {
  data="$WORK/server-cross"
  rm -rf "$data"
  schema='id UInt64, i8 Int8 CODEC(PCO), i16 Int16 CODEC(PCO), i32 Int32 CODEC(PCO), i64 Int64 CODEC(PCO),
    u8 UInt8 CODEC(PCO), u16 UInt16 CODEC(PCO), u32 UInt32 CODEC(PCO), u64 UInt64 CODEC(PCO),
    f32 Float32 CODEC(PCO), f64 Float64 CODEC(PCO), d Date CODEC(PCO), dt DateTime CODEC(PCO), dec Decimal64(4) CODEC(PCO)'
  fill='number, toInt8(number % 251 - 125), toInt16(number % 60001 - 30000), toInt32(number * 7 - 11),
    toInt64(number * 1000003 - 5), toUInt8(number % 256), toUInt16(number * 17 % 65000), toUInt32(number * 13),
    toUInt64(number * 1000000007), toFloat32(number) / 32, sin(number) * 1000, toDate(18000 + number % 9000),
    toDateTime(1600000000 + number * 3), toDecimal64(number % 100000, 4)'
  check='SELECT count(), groupBitXor(cityHash64(*)) FROM t'
  for writer in rust zig; do
    case $writer in rust) reader=zig ;; zig) reader=rust ;; esac
    stop_server
    start_server "$writer" "$data"
    client -q "DROP TABLE IF EXISTS t SYNC"
    client -q "CREATE TABLE t ($schema) ENGINE = MergeTree ORDER BY id SETTINGS min_bytes_for_wide_part = 0"
    client -q "INSERT INTO t SELECT $fill FROM numbers(300000)"
    # The same rows without the codec.
    client -q "DROP TABLE IF EXISTS plain SYNC"
    client -q "CREATE TABLE plain ($(echo "$schema" | sed 's/ CODEC(PCO)//g')) ENGINE = MergeTree ORDER BY id"
    client -q "INSERT INTO plain SELECT $fill FROM numbers(300000)"
    want=$(client -q "SELECT count(), groupBitXor(cityHash64(*)) FROM plain")
    wrote=$(client -q "$check")
    stop_server
    start_server "$reader" "$data"
    got=$(client -q "$check")
    stop_server
    if [ "$want" = "$wrote" ] && [ "$want" = "$got" ]; then verdict=ok; else verdict="FAIL ($want / $wrote / $got)"; fi
    echo "written by $writer, read by $reader: $verdict" | tee -a "$RESULTS/sql-tests.txt"
  done
}

# The type of ClickHouse for each number type of pcodec-bench; f16 has none
# the codec takes.
ch_type() {
  case $1 in
    i64) echo Int64 ;; u64) echo UInt64 ;; i32) echo Int32 ;; u32) echo UInt32 ;;
    i16) echo Int16 ;; u16) echo UInt16 ;; u8) echo UInt8 ;; f64) echo Float64 ;; f32) echo Float32 ;;
    *) echo ;;
  esac
}

step_bench() {
  bench="$ROOT/tmp/zig-out/bin/pcodec-bench"
  [ -x "$bench" ] || die "missing $bench: zig build -Doptimize=ReleaseFast --prefix tmp/zig-out"
  mkdir -p "$WORK/datasets"
  "$bench" list > "$WORK/datasets/list.txt"
  while read -r ds dtype _; do
    [ -n "$(ch_type "$dtype")" ] || continue
    [ -f "$WORK/datasets/$ds.bin" ] || "$bench" gen "$ds" "$BENCH_N" "$WORK/datasets/$ds.bin"
  done < "$WORK/datasets/list.txt"
  for impl in rust zig; do
    stop_server
    rm -rf "$WORK/server-bench-$impl"
    start_server "$impl" "$WORK/server-bench-$impl"
    : > "$RESULTS/bench-$impl.txt"
    while read -r ds dtype _; do
      type=$(ch_type "$dtype")
      [ -n "$type" ] || continue
      case "$ds" in *"${BENCH_FILTER:-}"*) ;; *) continue ;; esac
      table="SETTINGS min_bytes_for_wide_part = 0"
      client -q "CREATE TABLE src_$ds (x $type CODEC(NONE)) ENGINE = MergeTree ORDER BY tuple() $table"
      client_in -q "INSERT INTO src_$ds FORMAT RowBinary" < "$WORK/datasets/$ds.bin"
      want=$(client -q "SELECT groupBitXor(cityHash64(x)) FROM src_$ds")
      i=0
      while [ "$i" -lt "$BENCH_ITERS" ]; do
        client -q "DROP TABLE IF EXISTS pco_$ds SYNC"
        client -q "CREATE TABLE pco_$ds (x $type CODEC(PCO)) ENGINE = MergeTree ORDER BY tuple() $table"
        # The parts of a write are merged when asked to: merging them in the
        # background while the next query is timed was noise.
        client -q "SYSTEM STOP MERGES pco_$ds"
        client -q "INSERT INTO pco_$ds SELECT x FROM src_$ds SETTINGS max_threads = 1, max_insert_threads = 1, log_comment = 'write $ds'"
        i=$((i + 1))
      done
      client -q "SYSTEM START MERGES pco_$ds"
      client -q "OPTIMIZE TABLE pco_$ds FINAL SETTINGS log_comment = 'merge $ds'"
      got=$(client -q "SELECT groupBitXor(cityHash64(x)) FROM pco_$ds")
      [ "$want" = "$got" ] || die "$impl: $ds does not read back as written"
      # Without projections: the statistics of a part answer a sum without
      # reading the column.
      read='optimize_use_projections = 0, optimize_use_implicit_projections = 0'
      i=0
      while [ "$i" -lt "$BENCH_READS" ]; do
        client -q "SELECT sum(x) FROM pco_$ds SETTINGS $read, max_threads = 1, log_comment = 'read1 $ds'" >/dev/null
        client -q "SELECT sum(x) FROM pco_$ds SETTINGS $read, log_comment = 'readN $ds'" >/dev/null
        i=$((i + 1))
      done
      size=$(client -q "SELECT sum(data_compressed_bytes), sum(data_uncompressed_bytes) FROM system.parts WHERE database = currentDatabase() AND table = 'pco_$ds' AND active")
      echo "$ds $type $size" >> "$RESULTS/bench-$impl.txt"
      client -q "DROP TABLE src_$ds SYNC"
    done < "$WORK/datasets/list.txt"
    client -q "SYSTEM FLUSH LOGS"
    client -q "SELECT log_comment, min(dateDiff('microsecond', query_start_time_microseconds, event_time_microseconds))
      FROM system.query_log WHERE type = 'QueryFinish' AND log_comment != '' GROUP BY log_comment
      FORMAT TabSeparated" > "$RESULTS/times-$impl.txt"
    stop_server
  done
  report > "$RESULTS/bench.md"
  cat "$RESULTS/bench.md"
}

# The table: size and the best times of each implementation, and how many
# times faster pcodec.zig is.
report() {
  awk -v n="$BENCH_N" -v iters="$BENCH_ITERS" -v reads="$BENCH_READS" -v cpus="$BENCH_CPUS" '
    FILENAME ~ /bench-rust/ { size["rust", $1] = $3; raw[$1] = $4; type[$1] = $2; order[++k] = $1; next }
    FILENAME ~ /bench-zig/ { size["zig", $1] = $3; next }
    FILENAME ~ /times-rust/ { split($0, f, "\t"); split(f[1], c, " "); t["rust", c[1], c[2]] = f[2]; next }
    FILENAME ~ /times-zig/ { split($0, f, "\t"); split(f[1], c, " "); t["zig", c[1], c[2]] = f[2]; next }
    function ms(us) { return sprintf("%.1f", us / 1000) }
    function ratio(kind, ds,   r, z) { r = t["rust", kind, ds]; z = t["zig", kind, ds]; return z > 0 ? r / z : 0 }
    END {
      printf "%d numbers per dataset; best of %d writes and of %d reads; processors %s of the server.\n", n, iters, reads, cpus
      printf "Times in milliseconds, Rust | pcodec.zig, and x: how many times faster pcodec.zig is.\n\n"
      printf "| Dataset | Type | Ratio, Rust | Ratio, pcodec.zig | Write, 1 thread | x | Merge | x | Read, 1 thread | x | Read, all threads | x |\n"
      printf "|---|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|\n"
      for (i = 1; i <= k; i++) {
        ds = order[i]
        printf "| `%s` | %s | %.3f | %.3f | %s \\| %s | %.2f | %s \\| %s | %.2f | %s \\| %s | %.2f | %s \\| %s | %.2f |\n", ds, type[ds],
          raw[ds] / size["rust", ds], raw[ds] / size["zig", ds],
          ms(t["rust", "write", ds]), ms(t["zig", "write", ds]), ratio("write", ds),
          ms(t["rust", "merge", ds]), ms(t["zig", "merge", ds]), ratio("merge", ds),
          ms(t["rust", "read1", ds]), ms(t["zig", "read1", ds]), ratio("read1", ds),
          ms(t["rust", "readN", ds]), ms(t["zig", "readN", ds]), ratio("readN", ds)
        lw += log(ratio("write", ds)); lm += log(ratio("merge", ds)); l1 += log(ratio("read1", ds)); ln += log(ratio("readN", ds))
        lz += log(size["rust", ds] / size["zig", ds])
      }
      printf "\nGeometric means of x: write %.2f, merge %.2f, read on 1 thread %.2f, on all %.2f; files of pcodec.zig %.4f times the size of Rust'\''s.\n",
        exp(lw / k), exp(lm / k), exp(l1 / k), exp(ln / k), exp(-lz / k)
    }' "$RESULTS/bench-rust.txt" "$RESULTS/bench-zig.txt" "$RESULTS/times-rust.txt" "$RESULTS/times-zig.txt"
}

# A server left behind by a failure is stopped.
trap stop_server EXIT

case "${1:-}" in
  image) step_image ;;
  source) step_source ;;
  shim) step_shim ;;
  build) step_build ;;
  unit) step_unit ;;
  test) step_test ;;
  bench) step_bench ;;
  report) report ;;
  all) step_image; step_source; step_shim; step_build; step_unit; step_test; step_bench ;;
  *) sed -n '2,32p' "$0" | sed 's/^# \{0,1\}//'; exit 2 ;;
esac
