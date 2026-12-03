# pcodec.zig

Lossless compression of numerical sequences in the
[pco](https://github.com/pcodec/pcodec) format, written in Zig.

Pco compresses columns of numbers (floats, timestamps, counters, samples)
far better than general-purpose compressors and decompresses them at
gigabytes per second. This is an independent implementation of the format:
it reads every file the reference implementation has ever written, and the
reference implementation reads what this one writes.

* **Compatible.** Wrapped format versions 0 to 4.1 and standalone versions 0
  to 3; all eleven number types; every mode and delta encoding. Checked
  against the reference implementation in both directions on 323
  combinations of data and settings.
* **Safe on hostile input.** Corrupt, truncated or malicious data is an
  error with a reason, never a crash, a hang or an allocation the data has
  not earned. See [Untrusted input](#untrusted-input).
* **Fast.** On one core it compresses 2.15 times and decompresses 1.91
  times as fast as the reference implementation on x86-64, and 1.87 and
  1.93 times on AArch64 (geometric means over 20 datasets; the AArch64
  comparison was measured before the `asm` pass), with payloads as small
  or smaller without the chunk index (`0.53 %` smaller in the geometric
  mean, up to `7.7 %`). Every dataset is faster on both: compression by
  1.32 to 4.46 times on x86-64 and 1.30 to 4.13 on AArch64, decompression
  by 1.24 to 2.40 times on x86-64 and 1.25 to 4.14 on AArch64, where
  chunks are decoded two at a time (a column of one constant still varies
  from run to run there). With every core of a 14-core AArch64 machine
  loaded it is 1.97 and 1.83 times as fast, and its parallel compressor is
  9.7 to 13.6 times as fast on 14 threads as on one. See
  [docs/benchmarks.md](docs/benchmarks.md).
* **Small.** No dependencies but the Zig standard library. Built for
  size for one processor, the stripped command-line tool is 0.97 MiB and
  the shared library 0.81 MiB (2.45 and 2.09 MiB with all three x86-64
  levels); built for speed for one processor, 1.65 and 1.26 MiB, and
  3.72 and 2.97 MiB with a copy of the codec for each of three x86-64
  levels (below).
* **One binary for every processor.** The tool and the C libraries carry
  the codec compiled for several processor levels and run the highest one
  the processor supports: on x86-64 the baseline, AVX2 and AVX-512, on
  AArch64 Linux any Armv8 and the Neoverse N1 and later. A build for one
  processor is a `-Dcpu` away.

Besides the Zig library there is a command-line tool, a C interface, and
three optional [extensions of the format](docs/format-extensions.md): a 2D
delta encoding for images and grids, checksums, and a container for images
and audio.

Requires Zig 0.17.1. Developed, tested and measured on Linux, on x86-64
(Intel Core Ultra 9 275HX) and on AArch64 (NVIDIA Jetson AGX Thor, Arm
Neoverse V3AE). On both the whole test suite passes in Debug, ReleaseSafe
and ReleaseFast, the two builds write the same bytes, and each reads what
the reference implementation writes and the other way around. The portable
paths, which every other target uses, are tested on x86-64, in builds
without AVX2 and with Zig's own backend, and on AArch64 in a build for a
generic processor. The tests also pass on i386 (32-bit), on armv7 (32-bit
Arm) and on s390x (big-endian) under qemu, and on Windows x86-64 under
Wine, where the tool writes the same bytes as on x86-64 Linux
(`make test-cross`). macOS is built for x86-64 and AArch64 but has not been
run. No other target has been tested.

## Zig

Add the package to `build.zig.zon` and import the module `pcodec`:

```zig
const pcodec = b.dependency("pcodec", .{ .target = target, .optimize = optimize });
exe.root_module.addImport("pcodec", pcodec.module("pcodec"));
```

The examples below are compiled and run as tests
([src/test-examples.zig](src/test-examples.zig)).

### A slice in, a slice out

```zig
const prices = [_]f64{ 101.25, 101.50, 101.50, 101.75, 102.00, 101.75 };

const compressed = try pcodec.standalone.compress(f64, gpa, &prices, &.{}, .{});
defer gpa.free(compressed);

// The limit is not optional: the size of the output is the data's claim.
const restored = try pcodec.standalone.decompress(f64, gpa, compressed, .limited(1_000_000), .{});
defer gpa.free(restored);
```

`decompressInto` writes into a buffer of yours instead and reports how far
it got.

### Settings and failures

```zig
const config: pcodec.ChunkConfig = .{
    .compression_level = 10,                         // 0 to 12, default 8
    .delta_spec = .{ .try_consecutive = 1 },         // default: chosen automatically
    .paging_spec = .{ .equal_pages_up_to = 2000 },   // numbers per chunk
};
const compressed = try pcodec.standalone.compress(i32, gpa, &readings, &config, .{ .chunk_checksums = true });

var diagnostics: pcodec.Diagnostics = .{};
const result = pcodec.standalone.decompress(i32, gpa, damaged, .limited(5000), .{ .diagnostics = &diagnostics });
// error.Corruption, and diagnostics.reason == .checksum_mismatch,
// diagnostics.chunk == 3, diagnostics.byte_offset == where chunk 3 starts
```

Errors are few and named: `Corruption`, `InsufficientData` (the input ends
early), `OutputLimitExceeded` (the file holds more numbers than the limit
given to `decompress`), `InvalidArgument`, `OutOfMemory`, and the failures of
your own reader or writer. The optional `Diagnostics` says which of some
forty reasons it was and, for a failure to decode, where: `byte_offset`
from the start of the input, the very byte where the code that read it knew
it and else the start of the part it was reading (the header, the metadata
of a chunk, a batch of numbers, the chunk index; for a checksum that does
not match, the start of its chunk), and `chunk`, counted from 0, wherever
the chunks are counted (the functions that read whole files or ranges, the
tool and the C interface; a reader of chunks of your own adds the number
with `errors.locateChunk`). Set it back to `.{}` before it is used again,
since a call writes it only when it has something to report.

A chunk chooses its mode and delta encoding on samples of its numbers.
Where the data stays alike, a chunk keeps the delta encoding of an earlier
chunk instead, after a check on its own sample (`reuse_decisions` in the
options, on by default; 6 to 8 % less time). Which chunk it takes it from
depends on the places of the chunks alone, so the bytes do not depend on
the number of threads.

`u8` and `i8` are refused unless `enable_8_bit` is set: pco is for numbers,
and bytes are usually text.

### Several threads

```zig
const compressed = try pcodec.parallel.compress(f32, io, gpa, samples, &config, .{ .max_concurrent_chunks = 4 });
```

Chunks are independent, so they are compressed concurrently through
`std.Io` and written in order; the bytes are those of the single-threaded
call. Every thread takes the next chunk on its own, and finished chunks
have room to wait for the ones before them, so no thread stands idle while
there is work. `parallel.Slots` keeps the threads' working memory from one
call to the next, also after a call that failed. A canceled call returns
`error.Canceled` once its threads have finished the chunks they were at. The
library itself has no threads and no global state.

### The chunk index

A standalone file ends with a chunk index by default: where each chunk
starts and which numbers it holds, 16 bytes per chunk. The reference
implementation ignores it and reads the file as ever
([format](docs/format-extensions.md#chunk-index)). With it the chunks are
decoded on several threads, and a range of numbers is read alone:

```zig
const all = try pcodec.parallel.decompress(f64, io, gpa, bytes, .limited(n), .{ .max_concurrent_chunks = 8 });
var some: [1000]f64 = undefined;
const got = try pcodec.standalone.decompressRange(f64, gpa, bytes, 5_000_000, &some, .{});
```

Without an index both still work: the first on one thread, the second by
decoding the chunks before the range. `CompressOptions.index = false`
leaves the index out; `standalone.readIndex` reads it, and
`parallel.decompressChunks` decodes any run of chunks from their bytes, for
a program that reads the file in parts.

### Inside another format

The *wrapped* format leaves the layout to you, as Parquet or a database
would need it: a header, the metadata of a chunk, and its pages, each
written and read on its own.

```zig
const file: pcodec.wrapped.FileCompressor = .init(.{});
try file.writeHeader(writer);
var chunk = try file.chunkCompressor(u32, gpa, &column, &config, null);
defer chunk.deinit();
try chunk.writeMeta(writer);
for (0..chunk.pageCount()) |page_idx| try chunk.writePage(gpa, page_idx, writer);
```

Reading goes through a `pcodec.Source`, which takes a slice or any
`std.Io.Reader`: `wrapped.FileDecompressor`, then `chunkDecompressor`, then
`pageDecompressor` with the count of numbers of the page, which the wrapping
format must store.

### Working memory

Compressing a chunk takes 6 to 30 bytes of working memory per number at
most: 17 for 64-bit numbers, 10 for 32-bit and 7 for 16- and 8-bit ones,
and up to 30 where a mode splits the numbers into two latent variables
(`int_mult`, `float_mult`) or the lookback delta encoding searches for
repeats.

`standalone` and `parallel` give every thread a `pcodec.WorkMemory`: an
allocator that keeps the memory it takes, hands out what a chunk frees again
(cut to the size asked for, and joined back when freed), and keeps it for
the next chunk. A thread so holds the most one chunk needs at a time, and
maps it once per call; `parallel.Slots` keeps it from one call to the next.
A program that drives the `wrapped` interface chunk after chunk can do the
same: pass one `WorkMemory` to `chunkCompressor` and `writePage`. It is for
one thread at a time.

## Command line

    pcodec compress --dtype f64 prices.bin prices.pco
    pcodec decompress prices.pco prices.bin
    pcodec inspect prices.pco
    pcodec compress table.npy table.pco
    pcodec compress --dtype i64 --column amount orders.csv amounts.pco
    producer | pcodec compress --dtype u32 - - | consumer

Numbers are raw little-endian values of one type. `compress` also reads a
NumPy `.npy` file, whose header gives the type (`--dtype`, if given, must
agree), in any byte order and the order the array is stored in, and one
column of a CSV file: `--column` by number from 0 or by the name in its
header, `--delimiter` one character or `tab`, the header found by itself
(the first record is one if it names the column or holds no number of the
type), fields in double quotes as RFC 4180 has them. A field that is not a
number of the type is an error that names its record. The format comes
from the extension, `.npy` or `.csv`, or from `--input-format`. A file named
`-` is the standard input or output. `compress` takes
`--level`, `--mode`, `--delta`, `--bins`, `--chunk-n`, `--threads`,
`--checksum`, `--no-index` and `--decide-every-chunk`; `decompress` takes `--first` and `--count`
for a range of numbers and `--threads`, which use the chunk index of a file
to read only the chunks needed and to decode several at a time;
`pcodec help` lists them. Input is streamed, so files larger
than memory are fine: compression holds one `--chunk-n` chunk on one
thread or a ring buffer of `threads + 4` chunks on `--threads` (plus up
to three compressed chunks per thread waiting to be written);
decompression holds one chunk, or on `--threads` double-buffered rounds
of up to `2 * step * threads` chunks (`step` is 2 with pair decoding on
AArch64, 1 on x86-64, with the per-round cap between `2^22` and `2^25`
numbers). The output is the same bytes whatever the number of threads.

Output appears under its name only once it is complete, with the
permissions of the file it replaces or else of the input; a run that fails
leaves nothing, and so does one that is interrupted (on Linux). A
destination that is a pipe, a device or a symbolic link is written in
place. A damaged or truncated file is reported with the reason, the chunk
and the byte, as `pcodec: c.pco: Corruption (checksum_mismatch) in chunk 3
at byte 146375`. Nothing is dropped in silence: input bytes that are not a whole
number are an error, and so is data after the end of a `.pco` file, which
is what two files joined into one look like.

    pcodec media-compress photo.ppm photo.pcom
    pcodec media-decompress photo.pcom photo.ppm

`media-compress` stores binary PGM and PPM images and PCM WAV audio, and
`media-decompress` restores the original file bit for bit. Every part of a
`.pcom` file is under a checksum: a damaged one is an error, never another
file.

## C

[include/pcodec.h](include/pcodec.h) declares three ways in, each over
memory the program owns:

* **One call** compresses or decompresses a whole standalone file between
  buffers, on one thread or several.
* **Streaming**, chunk by chunk, through a read or a write function of the
  program's, with a context pointer: a compressor takes the numbers in
  pieces and passes each chunk on, a decompressor returns as many numbers
  as asked for at a time. Neither holds more than a few chunks.
* **The wrapped format**: the file header, the chunk metadata and each page
  separately, for a container format that stores them itself and keeps
  the count of numbers of each page.

`zig build` installs the header, `libpcodec.a` and `libpcodec.so`. Both
define the 31 functions of the header and nothing else, and use the C
library of the program for memory and threads. The archive is linked with
`-lm` and takes one helper, `__truncdfhf2` (the conversion to half floats
on x86-64), from the runtime of the C compiler: it was linked and run with
GCC 14 and with `zig cc`; where a compiler's runtime lacks the helper, use
the shared library. The shared library is built against the glibc of the
build machine; `-Dtarget=x86_64-linux-gnu.2.28` builds one that needs no
newer than 2.28.

```c
pcodec_chunk_config config;
pcodec_chunk_config_init(&config);

size_t cap = 0, len = 0;
pcodec_standalone_max_compressed_size(n, PCODEC_F64, &config, &cap);
unsigned char *file = malloc(cap);
if (pcodec_standalone_compress(nums, n, PCODEC_F64, &config, file, cap, &len) != PCODEC_OK) { /* ... */ }

size_t count = 0;
pcodec_status status = pcodec_standalone_decompress(file, len, PCODEC_F64, back, n, &count);
```

Streaming to and from the program's own functions:

```c
static int put(void *context, const void *bytes, size_t len) {
  return fwrite(bytes, 1, len, context) == len ? 0 : 1;
}
static ptrdiff_t get(void *context, void *buffer, size_t cap) {
  size_t n = fread(buffer, 1, cap, context);
  return n > 0 || feof(context) ? (ptrdiff_t)n : -1;
}

pcodec_writer writer = {out_file, put};
pcodec_compressor *compressor;
pcodec_compressor_new(PCODEC_F64, &config, 0, &writer, &compressor);
while (/* more numbers */) pcodec_compressor_write(compressor, piece, piece_n);
pcodec_compressor_finish(compressor);
pcodec_compressor_free(compressor);

pcodec_reader reader = {in_file, get};
pcodec_decompressor *decompressor;
pcodec_decompressor_new(&reader, &decompressor);
size_t got;
do pcodec_decompressor_read(decompressor, PCODEC_F64, buffer, 4096, &got); while (got > 0);
pcodec_decompressor_free(decompressor);
```

Null pointers, misaligned arrays, overlapping buffers and sizes that
overflow are `PCODEC_INVALID_ARGUMENT`, not undefined behaviour. A
destination that is too small is `PCODEC_DST_TOO_SMALL`, distinct from
`PCODEC_CORRUPT`, `PCODEC_INSUFFICIENT_DATA`, `PCODEC_TYPE_MISMATCH` and
`PCODEC_IO_ERROR`, the failure of the program's own read or write function.
The size bound accounts for the paging. Nothing is enabled behind the
caller's back. `pcodec_last_error` tells more about the last failure on the
calling thread, the way `errno` does: a `pcodec_reason`, its name, the byte
of the input it was noticed at and the chunk.

```c
pcodec_error_info info = {sizeof info};
if (status != PCODEC_OK && pcodec_last_error(&info) == PCODEC_OK)
  fprintf(stderr, "%s in chunk %lld at byte %lld\n", info.reason_name, (long long)info.chunk, (long long)info.byte_offset);
```

Threads are started only when asked for: `config.threads`, which took the
place of reserved bytes so that the structure keeps its size and older
programs get one thread (as `config.omit_index`, for a file embedded in
another format without the chunk index, took the place of another), and the thread count of
`pcodec_standalone_decompress_threads`. The file is the same byte for byte
on any number of threads. The process stays the program's:

* No signal disposition is changed. Zig's `std.Io.Threaded.init` installs
  handlers for `SIGIO` and `SIGPIPE` for the whole process and puts back
  what it found in `deinit` (since Zig 0.16): a library calling it would
  take those signals from the program while it runs, and could restore a
  stale disposition after. The library builds its `std.Io.Threaded`
  without it.
* The library's threads block the asynchronous signals, so that a signal
  meant for the program is not handled on them, and they end with the call
  or the handle that started them.
* The program's read and write functions are called on the thread that
  called the library, with its own signal mask.

## Untrusted input

Decompression is written for data from an adversary.

* **Allocation follows proof.** Nothing is allocated from a length the file
  merely declares. Dictionaries and bins are read in batches, each checked
  against the input that is left. A chunk may claim 16 million numbers in
  four bytes, so the history that the lookback and grid deltas keep is sized
  by what the reader will take, not by that claim: `decompress` bounds it by
  its limit, `decompressInto` by its destination, and
  `chunkDecompressorUpTo` and `pageDecompressorUpTo` by the limit they are
  given. The count hint of the header is believed only within a factor of
  two of the numbers already decoded. `decompress` requires an explicit
  limit on the count of numbers.
* **No panics.** Every length, index and shift that comes from the data is
  checked. Truncated input is `InsufficientData`; everything else that
  cannot be right is `Corruption`.
* **No unbounded work.** Table sizes, orders and counts are capped by the
  format's limits before they are used.

The test suite cuts files at every byte, flips bits throughout, feeds
garbage, fails every allocation in turn, and decodes hand-made files that
claim the most the format allows. A model of the format, a slow reader
written from its description, decodes chunks of random but valid metadata
and random pages bit by bit, and the library must agree with it on every
number or find the same pages corrupt. Three fuzz tests run with coverage
feedback (`make fuzz`): the decoder on damaged files of 8-, 16-, 32- and
64-bit numbers, read from slices and as a stream a few bytes at a time;
the round trip of arbitrary numbers and settings; and the model, with the
fuzzer choosing the metadata and the pages.

One thing pco cannot do is notice damage that still decodes: the format has
no checksum, so a flipped bit usually yields wrong numbers without an error.
The chunk-checksum extension closes that gap for files you write yourself.

## Differences from the reference implementation

The output is compatible, not identical.

* **Bins.** By default the bins of a latent variable are proposed by cost
  where that is cheap, which makes data with repeated values up to 8 %
  smaller at the default level (up to 20 % at low levels) for 1 % of the
  compression time. `bin_spec = .equal_count`, or `--bins equal-count`,
  gives the reference's bins; the two implementations then write the same
  bytes in most cases.
* **Stricter reading.** Some malformed files that the reference
  implementation accepts or panics on are errors here.
* **Fixed along the way.** A convolution delta (`conv1`) over a page
  shorter than its order, or with fewer numbers than the order left for its
  last block of 512, makes the reference compressor panic; here it
  compresses. The reference's histogram gives different bins for the same
  data depending on whether its fallback sort was triggered; here the bins
  depend on the data alone, so every build writes the same file.

## Building and testing

    zig build -Doptimize=ReleaseFast     # the tool, the libraries and the header
    zig build test                       # all tests
    zig build bench -Doptimize=ReleaseFast
    zig build micro -Doptimize=ReleaseFast

The vector and assembly paths are chosen at compile time from the features
of the target: AVX2 on x86-64, NEON and the CRC instructions on AArch64;
everything else uses the portable paths. So the command-line tool and the
C libraries carry a copy of the codec for each level of
`src/cpu_levels.zig`, each compiled for its processor, and use the
highest one the processor supports, found once with CPUID on x86-64 and
from the ID registers on AArch64 Linux: `x86_64`, `x86_64_v3` (AVX2) and
`x86_64_v4` (AVX-512); `generic` and `neoverse_n1` (Armv8.2 with dot
products and LSE atomics). `pcodec version` names the copy that runs, and
`PCODEC_CPU=<level>` picks another one the processor supports, for tests
and measurements. The copy for AVX-512 was checked under Intel's emulator
only (`make test-v4`), as no machine with AVX-512 was at hand: its speed is
not measured. `-Dcpu=` builds a single copy for that processor, and so
does `-Dcopies=false` for the target.

The tests, the benchmarks and the Zig module are built for one processor:
on an x86-64 host `x86_64_v3` by default, on any other host the host's own.
A program that uses the module chooses its own target.

| Option | Meaning |
|---|---|
| `-Dgather=false` / `true` | AVX2 gathers never or always; by default where the processor has fast ones (`src/cpu.zig`) |
| `-Dcopies=false` | the tool and the C libraries with one copy, for the target |
| `-Dllvm=false` | Zig's own backend; the assembly paths are left out. Refused for AArch64: that backend of Zig 0.17.1 runs out of memory on this library |
| `-Dtest-filter=…` | run the tests whose name contains the text |

A program that uses the module in a Debug build is compiled by Zig's own
backend unless it sets `use_llvm`; the library then takes its portable
paths. On AArch64 set `use_llvm`.

The `Makefile` wraps the same steps with caches under `tmp/`; `make help`
lists them. `make check` is what a change must pass: formatting, the tests
in Debug, ReleaseSafe and ReleaseFast and on the portable paths, the tests
of the threaded code under ThreadSanitizer (`make test-race`), the build,
and `tools/cli-test.sh`, which runs the built tool end to end (exit codes,
what a failed or killed run leaves, pipes, permissions), once with the copy
the tool picks and once with each copy the processor runs.

`make ci` runs `make check`, the differential test against the reference
and 15 minutes of fuzzing (`FUZZ_SECONDS`) on this machine and, at the same
time, on a second one of the other architecture, and keeps the logs in
`tmp/ci/`. On x86-64 it also runs `make test-v4` when `.env` names the directory of
Intel's emulator in `SDE_DIR` (Intel gives it out under its own licence):
the tests built for AVX-512, but for those that start threads, which the
emulator cannot follow, and the tool's AVX-512 copy, whose files must be
the AVX2 copy's to the byte. On x86-64 it also runs `make test-cross`: the
tests built for i386, armv7, s390x and Windows, the first as it is and the
others under qemu and Wine in a container, and the tool of each writing, for
every dataset, the file the tool of this machine writes; and the builds for
macOS, which are not run. The second machine is a setting of yours, read from `.env`,
which is not committed: `CI_REMOTE` (an ssh host; none if empty),
`CI_REMOTE_DIR` (the copy of the project there, from its home directory,
default `tmp/pcodec.zig`) and `CI_REMOTE_ZIG` (the compiler there). `make fuzz` alone
runs every fuzz test in a process of its own; the corpus is kept in
`tmp/fuzz/` and grows from run to run, and an input that made a test fail
is saved there, to be replayed with `-Dfuzz-input=<file>`.
`tools/difftest.sh` and `tools/bench-compare.sh` compare with the reference
implementation, which `tools/rust-ref/run.sh build` compiles in a container
from its sources in `tmp/github.com/pcodec/pcodec`;
`BENCH_CPU=0-13 tools/bench-compare.sh` loads every processor at once, and
`tools/bench-threads.sh` measures the parallel compressor by the number of
threads. `PCO_SRC` and `PCO_REF_STATE` build and use another version of
the reference, such as ClickHouse's fork. `tools/clickhouse-bench.sh`
builds ClickHouse with its `PCO` codec on both the Rust pco and pcodec.zig,
runs the codec's tests on both and times writing, merging and reading
columns (docs/benchmarks.md, "ClickHouse itself").

## License

Apache-2.0, as pco itself. See [LICENSE](LICENSE) and [NOTICE](NOTICE).
