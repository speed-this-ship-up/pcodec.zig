# Benchmarks

How pcodec.zig compares with the reference implementation of pco on two
machines, on one processor and on all of them, what the numbers do and do
not say, and what each optimization bought.

## Against the reference implementation

| | x86-64 | AArch64 |
|---|---|---|
| Machine | laptop, Intel Core Ultra 9 275HX: 8 performance and 16 efficiency cores | NVIDIA Jetson AGX Thor Developer Kit: 14 Arm Neoverse V3AE cores, 2.6 GHz |
| System | Linux 6.12 | Linux 6.8 (Ubuntu 24.04) |
| pcodec.zig | Zig 0.17.1, `ReleaseFast`, target `x86_64_v3` | Zig 0.17.1, `ReleaseFast`, the machine's own processor (`neoverse_v3ae`) |
| Reference | pco 1.1.0 (commit `c0b80db`), rustc 1.98.1, `opt-level=3`, fat LTO, `target-cpu=x86-64-v3` | the same, `target-cpu=native` |
| Data | 20 synthetic datasets of 1,000,000 numbers (`pcodec-bench list`) | the same |
| Settings | level 8, automatic mode and delta, chunks of 262,144 numbers | the same |
| Timing | best of 11 runs (best of 2 measurements on x86-64 single core; 1 run on multi-core and AArch64); both programs in one container, on the same files | the same |

Speeds are megabytes of uncompressed numbers per second, and × is pcodec.zig
over the reference. `tools/bench-compare.sh` writes the chunk index by
default (`i64_constant` carries an index trailer of about 100 bytes on top of
its 81-byte payload); without the index (`BENCH_INDEX=0`, matching the
reference's containerless stream), payload sizes are 0.53 % smaller in the
geometric mean (none larger, up to 7.7 % smaller). Both builds of pcodec.zig
write the same bytes for any given configuration.

### One processor, x86-64 (Core Ultra 9 275HX, a performance core)

| Dataset | Ratio | Ratio, ref. | Compress | Ref. | × | Decompress | Ref. | × |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| `i64_uniform` | 1.000 | 1.000 | 1157 | 572 | 2.02 | 11813 | 8437 | 1.40 |
| `i64_constant` | 44198.895 | 98765.432 | 13695 | 5455 | 2.51 | 47652 | 33551 | 1.42 |
| `i64_sparse` | 347.781 | 349.299 | 3035 | 1627 | 1.87 | 7641 | 3792 | 2.02 |
| `i64_geometric` | 11.078 | 11.065 | 1971 | 932 | 2.11 | 7783 | 3756 | 2.07 |
| `i64_normal` | 2.906 | 2.906 | 933 | 636 | 1.47 | 7521 | 3772 | 1.99 |
| `i64_timestamps` | 5.333 | 5.333 | 2231 | 804 | 2.77 | 13063 | 10562 | 1.24 |
| `i64_cents` | 3.821 | 3.821 | 920 | 406 | 2.26 | 4078 | 1917 | 2.13 |
| `i32_walk` | 4.788 | 4.789 | 975 | 433 | 2.25 | 4826 | 2011 | 2.40 |
| `u32_pattern` | 150.235 | 147.509 | 183 | 116 | 1.58 | 1743 | 857 | 2.03 |
| `u64_ids` | 4.344 | 4.344 | 247 | 187 | 1.32 | 2775 | 1572 | 1.77 |
| `u16_image` | 4.103 | 4.104 | 551 | 216 | 2.55 | 2117 | 910 | 2.33 |
| `u8_image` | 2.538 | 2.539 | 438 | 98 | 4.46 | 1079 | 467 | 2.31 |
| `i16_audio` | 1.597 | 1.594 | 92 | 41 | 2.26 | 753 | 424 | 1.78 |
| `f64_normal` | 1.152 | 1.152 | 812 | 508 | 1.60 | 5056 | 3288 | 1.54 |
| `f64_decimal` | 2.446 | 2.446 | 751 | 401 | 1.87 | 4340 | 1920 | 2.26 |
| `f64_from_f32` | 2.409 | 2.409 | 769 | 464 | 1.66 | 6567 | 3470 | 1.89 |
| `f64_integers` | 3.047 | 3.047 | 990 | 517 | 1.92 | 13519 | 7728 | 1.75 |
| `f32_cosine` | 19.853 | 18.330 | 942 | 487 | 1.93 | 3485 | 1620 | 2.15 |
| `f32_decimal` | 2.299 | 2.299 | 827 | 256 | 3.23 | 3968 | 1874 | 2.12 |
| `f16_uniform` | 1.331 | 1.331 | 453 | 134 | 3.39 | 2341 | 1012 | 2.31 |

Geometric means: compression **2.15** times the reference (`1.32` to `4.46`),
decompression **1.91** times (`1.24` to `2.40`). Without the chunk index
(`BENCH_INDEX=0`), compression is **2.15** times (`1.34` to `4.41`),
decompression **1.94** times (`1.24` to `2.46`), and compressed payloads are
0.53 % smaller (never larger, up to 7.7 % smaller). Earlier baseline geometric
means were 1.52× / 1.71× before Stages 1–6, 1.96× / 1.85× before the `neon`
architectural pass, and 2.07× / 1.96× (2.06× / 1.94× without index) before
the `asm` pass.

### One processor, AArch64 (Jetson AGX Thor, Neoverse V3AE)

(Comparison against `pco 1.1.0` measured in the `neon` pass; post-`asm`
standalone single-core `pcodec-bench` gains on Neoverse V3AE—including
`+51.5 %` on `i32_walk`, `+51.2 %` on `u16_image`, and `+38.0 %` on
`i64_geometric`—are recorded under `Assembly & microkernel pass (asm)` below.)

| Dataset | Ratio | Ratio, ref. | Compress | Ref. | × | Decompress | Ref. | × |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| `i64_uniform` | 1.000 | 1.000 | 432 | 305 | 1.42 | 5076 | 2036 | 2.49 |
| `i64_constant` | 44198.895 | 98765.432 | 3160 | 2222 | 1.42 | 27039 | 16446 | 1.64 |
| `i64_sparse` | 347.781 | 349.299 | 1367 | 681 | 2.01 | 4945 | 1576 | 3.14 |
| `i64_geometric` | 11.078 | 11.065 | 750 | 416 | 1.80 | 4952 | 1625 | 3.05 |
| `i64_normal` | 2.906 | 2.906 | 383 | 295 | 1.30 | 4475 | 1588 | 2.82 |
| `i64_timestamps` | 5.333 | 5.333 | 887 | 389 | 2.28 | 8389 | 2027 | 4.14 |
| `i64_cents` | 3.821 | 3.821 | 438 | 165 | 2.66 | 2538 | 1092 | 2.32 |
| `i32_walk` | 4.788 | 4.789 | 370 | 212 | 1.75 | 2788 | 1806 | 1.54 |
| `u32_pattern` | 150.235 | 147.509 | 111 | 75 | 1.47 | 1121 | 731 | 1.53 |
| `u64_ids` | 4.344 | 4.344 | 142 | 72 | 1.98 | 1369 | 1094 | 1.25 |
| `u16_image` | 4.103 | 4.104 | 221 | 113 | 1.96 | 1188 | 892 | 1.33 |
| `u8_image` | 2.538 | 2.539 | 225 | 54 | 4.13 | 652 | 459 | 1.42 |
| `i16_audio` | 1.597 | 1.594 | 52 | 28 | 1.88 | 485 | 382 | 1.27 |
| `f64_normal` | 1.152 | 1.152 | 319 | 238 | 1.34 | 2764 | 1654 | 1.67 |
| `f64_decimal` | 2.446 | 2.446 | 340 | 184 | 1.84 | 1794 | 967 | 1.85 |
| `f64_from_f32` | 2.409 | 2.409 | 324 | 225 | 1.44 | 2680 | 1724 | 1.55 |
| `f64_integers` | 3.047 | 3.047 | 420 | 279 | 1.50 | 4400 | 1303 | 3.38 |
| `f32_cosine` | 19.853 | 18.330 | 404 | 247 | 1.64 | 1956 | 1139 | 1.72 |
| `f32_decimal` | 2.299 | 2.299 | 393 | 136 | 2.88 | 1644 | 884 | 1.86 |
| `f16_uniform` | 1.331 | 1.331 | 201 | 82 | 2.44 | 1381 | 1047 | 1.32 |

Geometric means: compression 1.87 times the reference (1.30 to 4.13),
decompression 1.93 times (1.25 to 4.14). Without the chunk index
(`BENCH_INDEX=0`, no pair decoding), every dataset still beats the
reference: 1.87 times (1.30 to 4.15) in compression and 1.80 times (1.04
to 5.05) in decompression. Earlier baselines were 1.57× / 1.49× before
Stages 1–6 (1.55× without the constant column) and 1.82× / 1.93× before
the `neon` pass.

The constant column and `u64_ids` notes below document the earlier state
before pair decoding and later optimization passes:

* **`u64_ids`** originally stood level with the reference at 0.95× (`1202` vs
  `1266` MB/s) because its lookback delta makes two entropy-coded variables
  per number; now it decompresses at `1369` MB/s (1.25×) with pair decoding
  and `1497` MB/s (1.34× against `1116`) without it.
* **The constant column** now decodes at 27.0 GB/s against 16.4 GB/s in the
  indexed table and 26.8 against 5.3 GB/s without index (`schedutil` clocks
  and memory bandwidth still add run-to-run variation).

### The whole machine

A copy of each measurement runs on every processor at once, each pinned to
its own, and the speeds of the copies are added up
(`BENCH_CPU=0-13 tools/bench-compare.sh`). Nothing is shared between the
copies but the caches and the memory behind them.

AArch64, all 14 cores:

| Dataset | Ratio | Ratio, ref. | Compress | Ref. | × | Decompress | Ref. | × |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| `i64_uniform` | 1.000 | 1.000 | 6298 | 4687 | 1.34 | 107692 | 45626 | 2.36 |
| `i64_constant` | 44198.895 | 98765.432 | 36946 | 21040 | 1.76 | 628411 | 117021 | 5.37 |
| `i64_sparse` | 347.781 | 349.299 | 19295 | 8126 | 2.37 | 68575 | 32694 | 2.10 |
| `i64_geometric` | 11.078 | 11.065 | 11041 | 5642 | 1.96 | 66555 | 33024 | 2.02 |
| `i64_normal` | 2.906 | 2.906 | 5579 | 4003 | 1.39 | 57828 | 31918 | 1.81 |
| `i64_timestamps` | 5.333 | 5.333 | 12905 | 5270 | 2.45 | 119941 | 39302 | 3.05 |
| `i64_cents` | 3.821 | 3.821 | 6476 | 2409 | 2.69 | 35806 | 19461 | 1.84 |
| `i32_walk` | 4.788 | 4.789 | 5111 | 2667 | 1.92 | 38694 | 22532 | 1.72 |
| `u32_pattern` | 150.235 | 147.509 | 1538 | 992 | 1.55 | 15596 | 10211 | 1.53 |
| `u64_ids` | 4.344 | 4.344 | 2034 | 1118 | 1.82 | 19817 | 16962 | 1.17 |
| `u16_image` | 4.103 | 4.104 | 3071 | 1455 | 2.11 | 16628 | 11949 | 1.39 |
| `u8_image` | 2.538 | 2.539 | 3272 | 718 | 4.56 | 9126 | 6328 | 1.44 |
| `i16_audio` | 1.597 | 1.594 | 721 | 385 | 1.87 | 6763 | 5423 | 1.25 |
| `f64_normal` | 1.152 | 1.152 | 4884 | 3499 | 1.40 | 39091 | 32198 | 1.21 |
| `f64_decimal` | 2.446 | 2.446 | 4806 | 2740 | 1.75 | 25398 | 13600 | 1.87 |
| `f64_from_f32` | 2.409 | 2.409 | 4676 | 3172 | 1.47 | 37717 | 32190 | 1.17 |
| `f64_integers` | 3.047 | 3.047 | 5982 | 3886 | 1.54 | 61780 | 18230 | 3.39 |
| `f32_cosine` | 19.853 | 18.330 | 5652 | 2968 | 1.90 | 27348 | 15167 | 1.80 |
| `f32_decimal` | 2.299 | 2.299 | 5248 | 1770 | 2.96 | 22954 | 12736 | 1.80 |
| `f16_uniform` | 1.331 | 1.331 | 2787 | 1073 | 2.60 | 19268 | 13753 | 1.40 |

Geometric means: compression 1.97 times the reference (1.34 to 4.56),
decompression 1.83 times (1.17 to 5.37); every dataset is faster in both
directions, up from 1.65× / 1.38× before Stages 1–6 and 1.77× / 1.65×
before `neon` (`i64_timestamps` reaches 120 GB/s and `i64_uniform` 108 GB/s
aggregate decompression).

x86-64, as geometric means:

| Processors | Compression | Decompression |
|---|---|---|
| the 8 performance cores | 2.06 (1.24 to 4.63) | 1.72 (0.95 to 2.45) |
| all 24 | 1.97 (1.02 to 4.35) | 1.57 (0.99 to 2.19) |

On all 24 cores, every dataset compresses faster than the reference (`1.02×` to
`4.35×`, peaking at `43.0 GB/s` on `i64_constant` and `33.8 GB/s` on
`i64_sparse`) and only memory-bandwidth-bound `i64_timestamps` decompression
dips slightly (`0.99×` at `114.1 GB/s`), while on 8 performance cores only
`i64_constant` (`0.95×` at `69.4 GB/s`) is memory-bound and all compute-bound
datasets reach `1.03–2.45×` (aggregate compression lifted from `1.98×` to
`2.06×` and decompression from `1.62×` to `1.72×`). On efficiency cores,
routing away from slow AVX2 gathers to `vpshufb` narrow unpacking and scalar
64-bit loads (including unconditionally skipping `vpgatherdq` for `.bits64`)
cuts 64-bit `read_offsets` to `0.603 ns/element`.

### Threads

`parallel.compress` compresses the chunks of one array on several threads
(`tools/bench-threads.sh`, 512 MB of each dataset, best of 3). Megabytes per
second by the number of threads, and the speedup at the last one:

AArch64, 14 cores:

| Dataset | 1 | 2 | 4 | 8 | 14 | × |
|---|---:|---:|---:|---:|---:|---:|
| `i64_cents` | 524 | 989 | 1526 | 3817 | 5543 | 10.6 |
| `f64_decimal` | 410 | 789 | 1432 | 2657 | 3999 | 9.7 |
| `i32_walk` | 639 | 1254 | 2373 | 4527 | 7432 | 11.6 |
| `u16_image` | 323 | 630 | 1251 | 2353 | 3889 | 12.0 |
| `f32_cosine` | 440 | 832 | 1539 | 3462 | 5986 | 13.6 |

`i32_walk` rises +73 % single-threaded (`369 -> 639 MB/s`) and +53 % on all 14
cores (`4859 -> 7432 MB/s`) and `u16_image` +50 % / +42 % (`215 -> 323 MB/s`,
`2746 -> 3889 MB/s`) from 2-way 64-bit GPR `conv1` prediction and register-only
8-way `binarySearchU16` assembly.

x86-64, 8 performance and 16 efficiency cores:

| Dataset | 1 | 2 | 4 | 8 | 16 | 24 | × |
|---|---:|---:|---:|---:|---:|---:|---:|
| `i64_cents` | 826 | 1832 | 3476 | 5920 | 6227 | 5259 | 6.4 |
| `f64_decimal` | 678 | 1481 | 2815 | 4359 | 4452 | 3607 | 5.3 |
| `i32_walk` | 887 | 1937 | 3788 | 7101 | 9541 | 9078 | 10.2 |
| `u16_image` | 547 | 1110 | 2196 | 4167 | 6498 | 6560 | 12.0 |
| `f32_cosine` | 964 | 1908 | 3718 | 6786 | 9981 | 9457 | 9.8 |

On the laptop the 64-bit datasets stop gaining at 8 threads and the
narrower ones at 16 to 24. Two things were told apart by running the same
work as separate processes, one pinned to each core (`i64_cents`):

* **The machine.** One performance core alone compresses 521 MB/s and one
  efficiency core 458. Eight processes on the eight performance cores reach
  3348 together, 419 each; sixteen on the efficiency cores 3544, 221 each,
  less than half of what one of them does alone; all 24 reach 5295, not the
  sum. So the laptop itself gives ten times one core, not 24. A chunk of
  64-bit numbers is 2 MB with 5 MB or more of working memory, the
  efficiency cores share 4 MB of cache between four, the performance cores
  have 3 MB each, and all cores slow down together when all are busy; which
  of these weighs most was not measured.
* **The library**, until it was changed. Threads in one process reached only
  53 to 74 % of the separate processes. They were as efficient per second of
  processor time, but stood idle for a third of it: a finished chunk kept
  its place until every chunk before it was written, and the thread that
  hands out the chunks was at times compressing one itself, which is what
  `std.Io.async` does when its threads are all busy. Now every thread takes
  the next chunk on its own, and there are two places per thread for
  finished chunks. That is 91 to 93 % of the separate processes on the 8
  performance cores and on the 16 efficiency cores, and the figures above.

With all 24 threads the laptop was also busy with other work during these
runs, which takes cores away and makes that column the least reliable.

A call on a small input scales worse on either machine. Each call starts
its threads' working memory from nothing, which is a few milliseconds of
page faults per thread, and 32 MB at these speeds is done in ten.
`parallel.Slots` keeps that memory between calls; with it the same runs are
2 to 18 % faster, more with more threads.

The command-line tool, on a file of 512 MB (`i64_cents`), reading and writing
included: on AArch64, 1.16 s with 1 thread, 0.72 s with 2, 0.45 s with 4,
and 0.33 s with 7 or 14 threads (down from 1.39 s / 0.45 s before `neon` and
2.0 s before Stages 1–6); on x86-64, 0.59 s with 1 thread, 0.36 s with 2,
0.24 s with 4, and 0.19 s with 8 or 16 threads. `compressFile` streams chunks
through `parallel.compressStreamWith` (a chunk-granularity ring buffer of
`threads + 4` chunk slots with 256 KiB I/O buffers instead of piece-level
barriers, cutting peak RAM ~6×), and every thread count writes the same bytes.
For CSV inputs, a non-generic `CsvScanner` with zero-copy in-buffer unquoted
slices and SIMD delimiter/EOL scanning lets the CLI compress 1,000,000 `f64`
rows on 8 threads in 27.3 ms (single column) or 53.9 ms (selecting column `c`
out of 5 columns) on x86-64, and 56.1 ms / 99.6 ms (7 threads) on AArch64.

### What the numbers leave out

* **Two machines, synthetic data.** The datasets are made to exercise every
  mode and delta encoding, not to stand for anyone's workload.
* **Working memory is reused between runs** in both programs: the reference
  through glibc's allocator, which keeps large blocks once they have been
  freed, pcodec.zig through an arena that the benchmark resets. A program
  that maps fresh pages for every call pays for the page faults instead; see
  below.
* **Decompression writes into a buffer allocated once**, so neither side is
  charged for allocating the result.
* **Noise.** A dataset that decompresses at 5 GB/s or more is done in a
  millisecond or two, and its figure moves by a tenth from run to run on
  either machine; the constant column moves by more. On the AArch64 machine
  the processor chooses its clock by the load (`schedutil`), which a single
  short job does not always bring to full speed.

Reproduce with:

    zig build -Doptimize=ReleaseFast --prefix tmp/zig-out
    tools/rust-ref/run.sh build
    BENCH_CPU=0 tools/bench-compare.sh 1000000 8 11       # one processor
    BENCH_CPU=0-13 tools/bench-compare.sh 1000000 8 11    # all of them
    tools/bench-threads.sh

`tools/difftest.sh` checks in the same container that each program reads what
the other writes: 323 checks across dataset, level, mode, delta, chunk
size, and bin strategy combinations, no failure, on both machines. With
`--bins equal-count` and `--no-index` the two match payloads cleanly outside
dictionary tie-breaks and small-chunk cut points.

### The ClickHouse codec, and blocks of a database column

ClickHouse has a `PCO` compression codec (beta since 26.10, behind
`enable_pco_codec`). Each block of a column is a 2-byte header and a
standalone `.pco` stream, written and read by the Rust pco through a small C
interface (`contrib/pcodec-cmake`). The crate is ClickHouse's fork
(github.com/ClickHouse/pcodec), at commit `35424f0`: upstream `cce362f`,
pco 1.0.2 and 42 commits before 1.1.0, with two commits of its own. They
compile four loops (the reading of offsets, the writing of bits and of
offsets) three times, at the build's level, at x86-64-v3 and at v4, and
pick the widest the processor has at run time; on AArch64 nothing changes.
No algorithm differs from upstream. Its decoder refuses any byte after the
end of the stream, so a file of pcodec.zig is read there only without the
chunk index: `--no-index`, `CompressOptions.index = false`, or
`omit_index` in the C configuration.

A block of MergeTree is formed at a mark once it holds 64 KB
(`min_compress_block_size`) and holds at most 1 MB: 8192 numbers of 64
bits for the default 8192 rows per mark, 16384 of 32 bits, up to 131072
of 64 bits. Every block is a call of its own, so what a call costs besides
its numbers counts. The fork was measured as the reference
(`PCO_SRC=<its sources> PCO_REF_STATE=tmp/rust-ref-ch tools/rust-ref/run.sh
build`, then `BENCH_INDEX=0 PCO_REF_STATE=tmp/rust-ref-ch
tools/bench-compare.sh`), at these sizes and at a million numbers, best of
three runs on one core and of two on all; each program reads what the
other writes (`tools/difftest.sh` against it: 323 checks, no failure, on
both machines). pcodec.zig over the fork, geometric means of the 20
datasets, the slowest dataset in brackets:

| Numbers per call | Compression, x86-64 | Decompression, x86-64 | Compression, AArch64 | Decompression, AArch64 |
|---|---|---|---|---|
| 8192, before | 1.05 (0.82) | 1.68 (0.91) | 1.10 (0.89) | 1.17 (0.95) |
| 8192 | 1.93 (1.38) | 1.95 (1.32) | 1.83 (1.25) | 1.43 (0.92) |
| 32768 | 2.14 (1.23) | 1.98 (1.07) | 1.87 (1.24) | 1.37 (0.90) |
| 131072 | 2.49 (1.44) | 2.10 (1.42) | 1.96 (1.33) | 1.33 (0.94) |
| 1,000,000 | 2.02 (1.25) | 2.00 (1.35) | 1.90 (1.27) | 1.78 (1.04) |

On all 8 performance cores of x86-64 every size and dataset is faster than
the fork up to 131,072 numbers (geometric means 1.96 to 2.64 on compression
and 1.74 to 2.17 on decompression; at a million numbers only memory-bound
`i64_constant` decompression dips to 0.88× while every other dataset stays
above 1.07×). On all 14 cores of AArch64 geometric means are 1.75 to 2.08 on
compression and 1.35 to 1.55 on decompression; `u8_image` and `u16_image`
can dip to 0.87–0.93× on decompression at smaller block sizes, while at a
million numbers every dataset is faster on both machines (1.04× to 6.78×).
Before, 12 datasets compressed slower than the fork at 8192 numbers on x86-64
and 9 on AArch64, and 2 and 4 decompressed slower. Without the index the files
are as small or smaller at every size but one: at a million numbers `u16_image`
is 11 bytes larger than the fork's (of 0.49 MB). The bins chosen by cost
are smaller on the whole (by 7.7 % for `f32_cosine`) but not on every
chunk, and the estimate cannot tell differences of a few bytes apart.

Through the C interface, a block of 8192 numbers of `i64` took 16.5
microseconds to decompress and 313 to compress on a performance core of the
laptop; 9.6 and 281 now, with the host's `malloc` (below).

### ClickHouse itself

`tools/clickhouse-bench.sh` builds ClickHouse from source in Docker
(`tools/clickhouse/Dockerfile`, after ClickHouse's own fast test: clang 23,
Rust nightly-2026-11-02, musl, x86-64-v3) with both implementations of the
codec in one binary: the patch renames the two C functions of the Rust
wrapper and links `tools/clickhouse/pco_dispatch.c`, which hands every call
to them or, with `PCO_IMPL=zig` in the server's environment, to pcodec.zig
(`tools/clickhouse/pco_shim.zig`: the same two functions, behaving as the
wrapper does, on the host's `malloc`). ClickHouse `d63166dd2` of 2026-11-26,
its pco `35424f0`; the laptop, the server on its 8 performance cores.

The codec's tests pass on both: the 8 unit tests of the Rust wrapper
(`contrib/pcodec-cmake/src/lib.rs`, run once against the wrapper and once
against pcodec.zig's functions), and its SQL tests `04512_pco_codec`,
`04513_pco_codec_gating` and `05475_first_applicable_codec_pco`, run as
ClickHouse's test runner runs them, with the same output from both.
`01222_system_codecs` differs from its reference on both alike, by the
codecs this smaller build leaves out (AES, SZ3). A table of every numeric
type written by either is read back by the other.

The benchmark: each dataset of `pcodec-bench` but `f16_uniform` (no type of
ClickHouse is f16 to the codec), 20 million numbers, in a MergeTree table in
insertion order with wide parts and the default block sizes. Written with
`INSERT … SELECT` from a table without compression on one thread (best of
5), merged from its parts with `OPTIMIZE … FINAL`, and read with
`SELECT sum(x)` without projections (the statistics of a part give a sum
without reading the column), on one thread and on all 8 (best of 20); times
from the server's query log, in milliseconds, Rust | pcodec.zig, and × for
how many times faster pcodec.zig is:

| Dataset | Type | Ratio, Rust | Ratio, pcodec.zig | Write | × | Merge | × | Read, 1 thread | × | Read, 8 threads | × |
|---|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| `i64_uniform` | Int64 | 1.000 | 1.000 | 1173.1 \| 676.0 | 1.74 | 1871.3 \| 1183.9 | 1.58 | 25.1 \| 29.7 | 0.84 | 5.5 \| 6.4 | 0.86 |
| `i64_constant` | Int64 | 1170.001 | 1170.001 | 140.9 \| 117.5 | 1.20 | 110.8 \| 55.7 | 1.99 | 12.9 \| 7.8 | 1.65 | 3.3 \| 2.7 | 1.22 |
| `i64_sparse` | Int64 | 3.554 | 3.554 | 24.9 \| 18.8 | 1.32 | 29.9 \| 25.8 | 1.16 | 3.0 \| 2.9 | 1.05 | 1.9 \| 1.9 | 1.03 |
| `i64_geometric` | Int64 | 10.807 | 10.815 | 489.7 \| 240.8 | 2.03 | 836.5 \| 306.9 | 2.73 | 44.1 \| 28.6 | 1.54 | 7.5 \| 5.4 | 1.37 |
| `i64_normal` | Int64 | 2.888 | 2.888 | 1168.2 \| 645.6 | 1.81 | 2281.5 \| 1155.2 | 1.98 | 44.9 \| 33.3 | 1.35 | 7.7 \| 6.3 | 1.23 |
| `i64_timestamps` | Int64 | 5.306 | 5.306 | 1270.3 \| 610.7 | 2.08 | 2324.9 \| 1043.8 | 2.23 | 30.2 \| 21.4 | 1.41 | 5.4 \| 4.3 | 1.24 |
| `i64_cents` | Int64 | 3.791 | 3.792 | 1422.3 \| 738.6 | 1.93 | 2718.0 \| 1293.2 | 2.10 | 77.2 \| 50.1 | 1.54 | 12.0 \| 8.4 | 1.43 |
| `i32_walk` | Int32 | 4.778 | 4.778 | 455.5 \| 203.2 | 2.24 | 875.9 \| 316.9 | 2.76 | 41.2 \| 27.4 | 1.50 | 7.4 \| 5.2 | 1.43 |
| `u32_pattern` | UInt32 | 11.708 | 11.744 | 971.8 \| 623.0 | 1.56 | 2039.8 \| 1249.7 | 1.63 | 89.5 \| 58.4 | 1.53 | 13.7 \| 9.8 | 1.39 |
| `u64_ids` | UInt64 | 1.011 | 1.011 | 1184.5 \| 687.0 | 1.72 | 1996.7 \| 1241.5 | 1.61 | 30.9 \| 32.6 | 0.95 | 6.5 \| 6.8 | 0.95 |
| `u16_image` | UInt16 | 4.078 | 4.078 | 344.7 \| 140.7 | 2.45 | 661.4 \| 193.0 | 3.43 | 38.1 \| 24.8 | 1.53 | 7.0 \| 4.8 | 1.44 |
| `u8_image` | UInt8 | 2.532 | 2.532 | 281.1 \| 92.5 | 3.04 | 520.9 \| 115.0 | 4.53 | 35.9 \| 22.8 | 1.57 | 6.5 \| 4.8 | 1.36 |
| `i16_audio` | Int16 | 1.589 | 1.592 | 1111.2 \| 601.4 | 1.85 | 2312.5 \| 1125.3 | 2.06 | 84.2 \| 60.6 | 1.39 | 12.5 \| 9.3 | 1.35 |
| `f64_normal` | Float64 | 1.147 | 1.147 | 1260.2 \| 733.2 | 1.72 | 2518.4 \| 1355.5 | 1.86 | 62.9 \| 52.9 | 1.19 | 10.7 \| 8.9 | 1.21 |
| `f64_decimal` | Float64 | 2.437 | 2.437 | 1357.0 \| 737.4 | 1.84 | 2757.8 \| 1321.1 | 2.09 | 78.5 \| 52.0 | 1.51 | 12.3 \| 8.7 | 1.42 |
| `f64_from_f32` | Float64 | 2.390 | 2.390 | 1306.4 \| 703.6 | 1.86 | 2558.3 \| 1300.6 | 1.97 | 110.2 \| 37.8 | 2.92 | 15.9 \| 6.5 | 2.45 |
| `f64_integers` | Float64 | 2.982 | 2.982 | 1253.0 \| 695.8 | 1.80 | 2457.7 \| 1203.8 | 2.04 | 63.5 \| 27.6 | 2.30 | 10.1 \| 5.4 | 1.86 |
| `f32_cosine` | Float32 | 19.046 | 19.633 | 402.1 \| 203.7 | 1.97 | 711.2 \| 290.5 | 2.45 | 42.5 \| 27.6 | 1.54 | 7.0 \| 5.4 | 1.29 |
| `f32_decimal` | Float32 | 2.292 | 2.292 | 892.3 \| 381.2 | 2.34 | 1701.4 \| 610.1 | 2.79 | 43.1 \| 28.8 | 1.49 | 7.6 \| 5.5 | 1.39 |

Geometric means of ×: writing **1.88**, merging **2.16**, reading on one
thread **1.46** and on 8 threads **1.33** (up from 1.80 / 2.05 / 1.45 / 1.33
before the `asm` pass); the files of pcodec.zig are 0.9981 times the size of
the Rust ones (`f64_integers` 0.03 % and `u64_ids` 0.08 % larger, the rest equal
or up to 3.0 % smaller). The times include all the rest of
ClickHouse, which is why the factors are below those of the codec alone.
`i64_uniform` does not compress, and most blocks of `u64_ids` (a block is
the 8192 numbers of a mark) do not either: the codec stores them as they
are and is not called to read them, so those reads time ClickHouse alone
and vary from run to run (`i64_uniform` 0.84 and 0.86 here, `u64_ids` 0.95
and 0.95).

Three things it took to get there, each found by the comparison:

* The working memory of pcodec.zig recycled from chunk to chunk
  (`WorkMemory`) costs a region of 64 KB per call, which jemalloc does not
  keep per thread as it does small blocks: the shim takes memory from
  `malloc` directly, and the reads of `u64_ids` and `f64_decimal` went from
  0.84 and 0.95 of the Rust ones to above them.
* Bins by cost turned one block in 25 of `u64_ids` to twice the size, which
  then fell back to being stored raw: 1.003 against 1.011 as the ratio of
  the column. Fixed in the choice of bins (below).
* Two mistakes of measuring: the sum read from statistics, and five seconds
  of every query of the client spent on a lookup of the container's name
  without a network.

Reproduce with (tens of gigabytes in `CH_WORK`, an hour or two the first
time): `CH_WORK=<directory> tools/clickhouse-bench.sh all`.

## What made the difference

Timings of the kernels are from `zig build micro -Doptimize=ReleaseFast`, in
nanoseconds per number on one core: a performance core of the x86-64
machine, and a core of the AArch64 one.

### On x86-64

| Change | Where | Before | After | Effect on a whole run |
|---|---|---:|---:|---|
| Offsets of a batch fetched with AVX2 gathers | `decompress/latent.zig` | 0.41 | 0.13 to 0.26 | decompression 1.1 to 1.3 times faster |
| FloatMult join with explicit vectors and an exact integer-to-double conversion | `mode/float_mult.zig` | 1.50 (`f64`), 2.12 (`f32`) | 0.39, 0.14 | `f64_integers` decompression 9 times, `f64_decimal` 4 times faster |
| Working memory of a chunk reused for the next | `standalone.zig`, `parallel.zig` | | | compression 1.2 to 1.5 times faster |
| Freed working memory handed out again within a chunk (see below) | `work_memory.zig`, `compress/chunk_memory.zig` | | | memory asked for 2 to 5 times less; a call with fresh memory up to 1.24 times faster |
| Histogram of narrow value ranges by counting | `compress/histogram.zig` | 10 passes of 0.4 | 1 pass | compression of 8- and 16-bit data and small deltas 1.3 to 1.6 times faster |
| Partitioning with AVX2 (`vpermd`), sides chosen without the data | `compress/sort_utils.zig` | 0.39 | 0.09 (`u32`), 0.14 (`u64`) | compression of wide-ranging data 1.2 times faster |
| Bins proposed by cost where that is cheap | `compress/train.zig` | | | up to 8 % smaller at level 8, 1 % slower |
| Elementwise loops written over vectors (see below) | `mode/classic.zig`, `mode/int_mult.zig`, `mode/float_quant.zig`, `delta/center.zig` | 0.10 to 0.27 | 0.01 to 0.05, FloatQuant of `f64` 0.17 | decompression of 8- to 32-bit data 1.1 to 1.4 times faster |
| Cumulative sum of the delta decoder by vectors and by groups | `delta/consecutive.zig` | 0.28 | 0.05 (`u8`) to 0.16 (`u64`) | `i64_timestamps` and `i32_walk` decompression 1.25 times faster |
| Table entries of the tANS decoder 8 bytes, not 6 | `ans.zig` | 0.74 | 0.61 (8- and 16-bit) | part of the above |
| Narrow values joined before they are written; wide offsets written from registers | `io/bit_writer.zig` | | | compression 1.02 to 1.2 times faster |
| A constant batch filled once, not for every batch | `decompress/latent.zig` | | | constant column 26 to 43 GB/s |

The last five came out of the work on AArch64 and are not specific to it.
Together they moved the geometric means on x86-64 from 1.41 to 1.52 for
compression and from 1.55 to 1.71 for decompression, with the same bytes
written as before.

### The compiler does not vectorize

Zig 0.17.1 does not turn a loop over a slice into vector code, on either
target: `for (xs) |*x| x.* +%= c` compiles to one addition per element, and a
sum to one accumulator. (A loop that only copies does become `memcpy`.) The
C compiler in the same binary, clang 22.1.8, does vectorize the same loops,
so this is a setting of Zig and not a limit of LLVM.

It is deliberate and meant to be temporary. LLVM 21 and 22 vectorize a
certain loop wrongly ([llvm-project#186922][llvm-186922], reported by the Zig
developers in March 2026), and that bug miscompiled the Zig compiler itself.
Since 0.16.0 Zig runs LLVM without its loop vectorizer; the
[release notes of 0.16.0][zig-0.16-notes] say so under "Loop Vectorization
Disabled to Work Around Regression" and expect the fix to arrive with 0.18,
as it was not taken into the LLVM 22 releases that 0.17 is built on.

So every loop that the first version of this library left to the compiler
ran one element at a time: undoing the centering of a delta, the classic
join, the integer multiplier. They are now written over vectors by hand,
with the lane count from `src/simd.zig` and a scalar loop for what is left
of a slice. That stays right when the vectorizer returns, and what it will
then do to the loops that are scalar on purpose on AArch64 has to be
measured again. The compiler also undoes a manual regrouping of a sum; an
empty assembly block that the value passes through keeps it (`keptWhole`).

[llvm-186922]: https://github.com/llvm/llvm-project/issues/186922
[zig-0.16-notes]: https://ziglang.org/download/0.16.0/release-notes.html#Loop-Vectorization-Disabled-to-Work-Around-Regression

### On AArch64

The Neoverse V3AE core runs about six scalar instructions per cycle but
only about two vector operations, and moves a value between general and
vector registers about twice per cycle. A NEON vector is 128 bits. So
vectors pay when they hold eight or sixteen elements and do little to each;
for 64-bit elements, two to a vector, scalar code is as fast or faster, and
most loops are bound by how many instructions they take per number. What
helped there, in nanoseconds per number on one core:

| Change | Where | Before | After |
|---|---|---:|---:|
| Several narrow offsets taken from one 8-byte load | `decompress/latent.zig` | 0.77 | 0.45 to 0.50 (up to 14 bits) |
| Cumulative sum by vectors (8- and 16-bit) and by groups of four (32- and 64-bit) | `delta/consecutive.zig` | 0.57 | 0.20 (`u8`), 0.33 (`u16`), 0.29 (`u32`, `u64`) |
| Elementwise loops over vectors | `mode/classic.zig` and others | 0.20 (`i16`), 0.33 (int mult) | 0.05, 0.02 to 0.10 |
| Partitioning with NEON (`tbl`) for 32-bit elements | `compress/sort_utils.zig`, `arch/aarch64.zig` | 0.96 | 0.43 |
| Partitioning one element at a time, each stored once, for the others | `compress/sort_utils.zig` | 1.00 (`u64`), 0.79 (`u16`) | 0.62, 0.59 |
| FloatMult join of `f64` in scalar code that crosses register files once | `mode/float_mult.zig` | 2.40 | 1.64 |
| CRC-32C with `crc32cx` | `checksum.zig`, `arch/aarch64.zig` | table lookup per byte | 8 bytes per instruction |

With the bit writer and the constant batch from the table above, these took
the machine from 1.39 to 1.57 times the reference in compression and from
1.36 to 1.55 in decompression (geometric means on one core, the second
without the constant column, whose figure is not stable).

What was tried there and dropped, each after measuring it:

* **NEON for 64-bit elements.** Partitioning two to a vector is 0.85 ns
  against 0.62 for the scalar form; the classic join of `f64` is a third
  slower over vectors than without, the FloatQuant join a sixth.
* **The cumulative sum of 32-bit latents by vectors**: 0.53 ns against 0.29
  for groups of four.
* **One word for the position and width of an offset**, to store once per
  symbol in the tANS pass rather than twice: 4 % faster in that pass on
  AArch64, 6 to 8 % slower on x86-64, and slower in the pass that reads the
  offsets on both.
* **Storing only the tANS state per symbol** and looking the bin up in the
  second pass: 11 % off the first pass. The second pass would then load
  every bin again, by an estimate for as much; it was not built.

Assembly is in two places on AArch64, `tbl` and `crc32cx`, for the same
reason as on x86-64: the language has no way to say them. Everything else
was won by arranging the source so that the compiler emits fewer
instructions and shorter chains.

Three things were left alone or brought little, on both targets:

* **tANS decoding in assembly was not written.** The format interleaves four
  streams that take their bits from one word. A group of four symbols waits
  for a table lookup, then for the chain of bit positions through the four
  streams: about eleven cycles, which is what the compiled loop takes (0.60
  to 0.70 ns per number on x86-64, 1.16 on AArch64, where the loop is also
  at the limit of instructions per cycle). Assembly would follow the same
  chain. It is the largest part of decompressing most data, and where the
  two implementations are level. Five rearrangements of the loop were
  measured on the Neoverse core, which takes twelve cycles a group, and
  none was kept:

  | Change | AArch64 | x86-64 |
  |---|---:|---:|
  | The bit positions of a group as a tree of sums | same | 2 to 9 % slower, 4 % faster for `u64` |
  | The mask of each transition stored in the table | 3 to 6 % slower, same for `u64` | 4 to 10 % slower, 14 % faster for `u64` |
  | Each transition in one 64-bit word: one load instead of four, the next state added from the top bits | 4 % faster for `u32`, 3 % slower for `u64`, same for the rest | 1 % slower for `u32`, 35 to 80 % slower for the rest |
  | The offsets of the batch before read inside the tANS loop, to fill its idle cycles | 10 to 41 % slower than the two loops apart | up to 23 % slower |
  | The fields of the lookback decoder held in registers | same | not measured |

  The merged loop probably loses to its loads and stores: the tANS loop
  already has 29 of them per group of four, the offsets add 20, and the
  lookups the chain waits for queue behind them. Decompressing `u64_ids` takes
  about 7.7 ns per number on that core, of which (measured with the cycle
  counter, which adds its own share) the two tANS variables 1.3 ns each,
  their offsets 0.7 and 1.3 ns (the identifiers' offsets are 64 bits wide,
  read in two loads), and resolving the lookbacks 1.7 ns, a load from up
  to 256 KB back for every number. The reference does the same work in the
  same order, which is why it stays level there.

  What did pay was the offsets of `u64_ids`: the identifiers' variable has
  bins of 63-bit offsets, so every offset was read with two loads, though
  1001 of the 1024 tANS states lie in its bin of width zero. Where the bins
  of width zero hold 7/8 of the states or more, the offsets are now read
  sparsely: those of width zero are skipped on a branch the processor
  predicts (`OffsetRead.sparse57`, `sparse64`). Decompression in MB/s, one
  core, memory mapped anew, two runs each:

  | Dataset | AArch64 before | after | x86-64 before | after |
  |---|---:|---:|---:|---:|
  | `u64_ids` | 1174, 1154 | 1279, 1261 | 2132, 2139 | 2223, 2226 |
  | `u32_pattern` | 772, 772 | 858, 857 | 1345, 1348 | 1399, 1385 |
  | `f32_cosine` | 1470, 1470 | 1802, 1804 | 2870, 2784 | 2918, 2920 |

  The other datasets moved within the spread of repeated runs. Against the
  reference on the Neoverse core (`tools/bench-compare.sh`, three runs)
  `u64_ids` now decompresses at 1.02 to 1.18 times its speed, from 0.87 to
  0.99.
  What paid most is under "Two chunks at a time" below.
* **The choice of lookbacks was not vectorized.** Each latent depends on the
  choice made for the one before it, and AVX2 has neither a vector count of
  leading zeros nor cheap gathers of 16 values; the estimate was a quarter
  fewer micro-operations for four new code paths. It remains the slowest
  part of compression where the lookback delta is chosen (`u32_pattern`,
  `u64_ids`, `i16_audio`).
* **Skipping the lookback trial of the automatic delta choice** (the second
  idea of pco's own list) brought nothing measurable. The trial takes 3 to
  4 % of compression. It is now skipped where it provably cannot win,
  because the first-order delta already costs less than the penalty lookback
  must overcome; that is rare, and the gain is within noise.

### Later optimization rounds (Stages 1–6)

Six further passes focused on allocation overhead, branchless/vectorized
compression kernels, fast division, SIMD sorting for 16-bit and AVX-512
targets, parallel decompression slot reuse, and CLI I/O. Measured with
`pcodec-bench run` on one x86-64 performance core (`1M` best of 11,
`8192` best of 15, `262144` `--fresh-memory` best of 5), comparing before
and after:

| Suite | Compress, geometric mean | Range | Decompress, geometric mean | Range |
|---|---:|---|---:|---|
| 1,000,000 numbers, retained | 1.36× | 1.11× to 1.85× | 1.09× | 1.01× to 1.29× |
| 8,192 numbers, retained | 1.20× | 1.05× to 1.57× | 1.01× | 0.93× to 1.13× |
| 262,144 numbers, fresh memory | 1.29× | 1.05× to 1.83× | 1.07× | 1.00× to 1.25× |

And updated microkernel highlights (`pcodec-micro`):

* **16-bit vector partitioning** (`compress/sort_utils.zig`, `arch/x86_64.zig`,
  `arch/aarch64.zig`): AVX2 `vpshufb` (128-bit) and NEON `tbl` drop
  `partition u16 x4096` from `0.257` to `0.081` ns/element on an x86-64
  performance core (3.2× faster), `0.403` to `0.127` ns on an efficiency
  core, and `0.59` to `0.248` ns on AArch64. `x86_64_v4` also adds 512-bit
  `vpcompressd`/`vpcompressq` stores and AVX-512DQ 64-bit `int_mult`/`float_mult`
  paths (verified under Intel SDE).
* **`IntMult` division and `u64` join** (`mode/int_mult.zig`): Granlund–Montgomery
  unsigned division (`FastDiv`) with vector `divVector` for <=32-bit latents
  replaces hardware integer division in `split` and `chooseBase`; AVX2
  `vpmuludq` 64×32 SIMD `join` cuts `join int_mult i64` on x86-64 from
  `0.185` to `0.114` ns/element.
* **`FloatMult` & `FloatQuant` encoding** (`mode/float_mult.zig`,
  `mode/float_quant.zig`): UB-free SIMD integer conversion + vector `split`
  for `f32`/`f64`, quickselect (`selectNth`) replacing full sort in GCD
  sampling, vectorized histogram/CTZ in `FloatQuant`.
* **ANS table & bit writing** (`compress/table.zig`, `ans.zig`,
  `compress/latent_compressor.zig`, `io/bit_writer.zig`): 8-bit O(1) LUT +
  register-resident 8-at-a-time binary search, 8-byte `SymbolInfo` with
  pre-biased states, 4-stream interleaved reverse tANS encoding, and tree
  reduction in `writeBatchShort`.
* **Delta & memory pooling** (`work_memory.zig`, `delta/consecutive.zig`,
  `delta/grid.zig`, `delta/conv1.zig`, `delta/lookback.zig`, `checksum.zig`,
  `decompress/chunk.zig`, `decompress/latent.zig`): non-page-aligned small
  slabs hitting `malloc` fast paths, O(1) sole-extent free, stack `PageScratch`
  for streaming/C API, hoisted `.dict`/`.lookback` bounds proofs, fused
  `center.toggle`, stack sliding window in `conv1.chooseConfig`, reusable
  `lookback.Workspace` with prefetch and tie-preserving branchless `@max`,
  3-way ILP `crc32q`/`crc32cx` + slice-by-8 fallback, and `DecompressSlots`
  reused across rounds.

### Architectural pass (`neon`, Stages 1–8)

A further eight-stage architectural pass eliminated hot-path indirection,
unwanted branches, cache-line contention, and code bloat across both
architectures:

* **Decompression & `FloatMult` SIMD** (`decompress/latent.zig`, `ans.zig`,
  `mode/float_mult.zig`, `arch/x86_64.zig`): `vpxor` dependency breaking on
  AVX2 gathers, gather-free `vpshufb` narrow offset unpacking
  (`readOffsetsSimdNarrow`) on non-gather AVX2 and hybrid Intel E-cores (while
  keeping the faster 64-bit grouped scalar path on AArch64), per-page hybrid
  CPU detection (`CPUID` leaf `7`/`0x1A`), AVX-512 `vpgatherdd`/`vpgatherdq`
  16/8-lane offset gathers, aligned `Node(L)` layout, and a faster `FloatMult`
  `f64` join dropping `join float_mult f64` from `0.39` to `0.249` ns/element
  on x86-64 (`f64_integers` decompression jumped `+35.7 %` on x86-64 to
  `13,986` MB/s and `+34.6 %` on AArch64 to `4,400` MB/s).
* **Compression hot loop & branchless search** (`compress/latent_compressor.zig`,
  `compress/table.zig`, `io/bit_writer.zig`, `compress/bin_optimization.zig`,
  `compress/histogram.zig`, `compress/sort_utils.zig`): register-local
  `LocalBitBuf` + `Dissected` hot loop (eliminating `*BitWriter` aliasing),
  explicit `cmp` + `cmova` inline assembly (`selectIfAbove`) defeating LLVM's
  branch conversion in `binarySearchU16`, SIMD DP prefix/suffix loops, counting
  histogram fast paths, and 4-way AArch64 `crc32cx` with Horner LUT combine.
* **Parallelism, `WorkMemory`, CLI & binary size** (`parallel.zig`,
  `work_memory.zig`, `c_io.zig`, `c_stream.zig`, `cli/indexed.zig`,
  `cli/main.zig`, `cli/input.zig`, `cli/media.zig`, `build.zig`): O(1) small vs
  large pool split in `WorkMemory`, cache-line padded worker slots (`places_per_thread = 3`),
  early `DecisionLog.publish` right after `choose.decideWith`, chunk-granularity
  streaming (`parallel.compressStreamWith`), 3-stage pipelined indexed CLI
  decompression (`143 -> 54 ms` on 14-core AArch64), non-generic `CsvScanner`,
  `std.debug.no_panic`, and `.small` optimization for the legacy SSE2 `x86_64`
  dispatch slice (cutting stripped multi-level `pcodec` from `4.28` to `3.72` MB
  and `libpcodec.so` from `3.65` to `2.98` MB on x86-64).

### Assembly & microkernel pass (`asm`)

A targeted inline-assembly and microarchitecture pass across both targets (`cpu.zig`,
`arch/x86_64.zig`, `arch/aarch64.zig`, and the hot compression/decompression
kernels) removed compiler spills, serialized scalar dependency chains, and 4 KiB
CRC shift-table lookups, testing every change on an x86-64 P-core (`taskset -c 0`),
an x86-64 E-core (`taskset -c 8`), and Neoverse V3AE (`vtor`, 2.6 GHz):

* **CRC-32C carryless & dual-pipe folding** (`checksum.zig`, `cpu.zig`):
  Runtime detection of `PCLMULQDQ`/`VPCLMULQDQ` (`CPUID`) and ARM `PMULL`/`SVE2`
  (`ID_AA64ISAR0_EL1` / `std.elf.AT.HWCAP2`). On `x86_64_v3`, 4×256-bit AVX2
  `vpclmulqdq` (`crc32cVpclmulAsm`, `128` B/iter + `16` B `vpclmulqdq` +
  direct-memory `crc32q` tail) speeds `crc32c 256 / 4096 / 65536` from
  `0.050 / 0.040 / 0.039` to `0.010 / 0.009 / 0.009` ns/element on a P-core
  (**4.3–5.0×**) and from `0.047 / 0.032 / 0.031` to `0.022 / 0.025 / 0.024` ns
  on an E-core, with a zero-spill 3-way `crc32q` + `vpclmulqdq` fallback
  (`crc32cSse42PclmulAsm`) for AVX2+PCLMUL CPUs without VPCLMULQDQ. On AArch64,
  `crc32cArmv8HybridAsm` runs 4-way NEON `pmull`/`pmull2` over `0..2048` B
  simultaneously with 4-way `crc32cx` over `2048..4096` B in each 4 KiB block
  with `pmull` combine, cutting `crc32c 256 / 4096 / 65536` from
  `0.057 / 0.047 / 0.046` to `0.043 / 0.025 / 0.026` ns/element (**1.33–1.88×**).
* **Register-only `binarySearchU16`** (`compress/table.zig`): `tableBinarySearchU16Asm`
  keeps 4 search indices in GPRs with direct memory `cmp`/`cmova` on x86-64
  (`binary_search 512` `3.67 / 3.79 / 3.83 -> 2.53 / 2.54 / 2.54` ns/element P-core,
  `3.22 / 3.24 / 3.20` ns E-core) and 8-way GPR `ldp`/`csel` on AArch64
  (`10.85 / 8.46 / 9.61 -> 3.14 / 3.14 / 3.18` ns/element, **2.69–3.45×**).
* **`Consecutive` & `Conv1` delta kernels** (`delta/consecutive.zig`, `delta/conv1.zig`):
  NEON `ext`+`add` prefix sums (`consecutiveSumNeonAsm` for `u8`/`u16`) and
  4-group block-parallel `order2`/`order3` cut AArch64 `consecutive1 i16`
  `0.335 -> 0.282` ns, `consecutive3 i16` `1.016 -> 0.529` ns (**1.92×**), and
  `consecutive3 u32/i64` `0.651/0.606 -> 0.474/0.488` ns; 4-way 32-bit GPR
  `order2`/`order3` on x86-64 cuts `consecutive3 u32/f32` to `0.247 / 0.239` ns
  P-core and `0.256` ns E-core (**2.08×**). On AArch64, 2-way 64-bit GPR `madd`
  (`conv1PredictBatchU32Asm`) speeds `conv1 encode i32` from `2.505` to
  `1.609` ns/element (**1.56×**), lifting Neoverse `i32_walk` single-core
  compression +51.5 % (`370 -> 560.5` MB/s) and `u16_image` +51.2 % (`221 -> 334.2` MB/s).
* **Partition DP, modes & unpacking** (`compress/bin_optimization.zig`,
  `mode/float_mult.zig`, `mode/float_quant.zig`, `mode/int_mult.zig`,
  `decompress/latent.zig`, `decompress/chunk.zig`): `solve_partition` uses
  non-NaN `minCostLanes` on x86-64 (`u32 256` `72.68 -> 58.37` ns P-core,
  `152.68 -> 136.69` ns E-core) while preserving `@reduce(.Min)` (`fminnmv`) on
  AArch64; `float_mult` skips the `< 2^52` check on AVX2 `f64` (`0.528 -> 0.409` ns
  P / `1.563 -> 1.127` ns E); AArch64 adds NEON `floatMultSplitNeonAsm`
  (`f32/f64` `1.208/2.386 -> 1.045/1.983` ns), `floatQuantJoinNeonAsm`
  (`0.336/0.557 -> 0.272/0.536` ns), 4-way `umulh` `intMultSplitU64Asm`
  (`0.875 -> 0.735` ns), and NEON `u16` `add v0.4h` in `readOffsetsGroup4Asm`;
  x86-64 skips slow 2×`vpgatherdq` in `readOffsetsWithGather` (`u64 64 bits`
  `1.340 -> 0.603` ns on E-core, **2.22×**). Cold `decompress` paths and
  `readVarTyped` helpers are isolated behind `noinline` boundaries (`decodeAnsFullAsm`
  zero-spill loop).
* **AArch64 single-core (`pcodec-bench run --iters 11`, post-`asm` vs pre-`asm`
  `docs/benchmarks.md` baseline)**: notable compression speedups on `i32_walk`
  `370 -> 560.5` (+51.5 %), `u16_image` `221 -> 334.2` (+51.2 %), `i64_geometric`
  `750 -> 1035.1` (+38.0 %), `f16_uniform` `201 -> 256.8` (+27.8 %), `i64_normal`
  `383 -> 440.6` (+15.0 %), `f64_normal` `319 -> 361.1` (+13.2 %), `f64_from_f32`
  `324 -> 366.2` (+13.0 %; decompression `2680 -> 3066.4`, +14.4 %), `f32_cosine`
  decompression `1956 -> 2235.6` (+14.3 %).
* **Measured and reverted**: 256-bit `ymm` `consecutive` prefix sums and 4-way
  `u64` `order2`/`order3` on x86-64 (regressed Skymont E-cores up to 2×),
  serial `encodeAnsPackedAsm` (slower than LLVM's 4-stream parallel loop),
  `partitionPlaceU64Asm` and `floatMultJoinNeonAsm` on AArch64, and NEON
  `umlal` `conv1PredictBatchU32Asm` (AArch64 NEON lacks 64-bit integer `mul`).

### Two chunks at a time

The tANS step waits on one chain per page: the table lookup of a state,
then the bit positions through the four interleaved streams of its word.
Within a page the format allows no second chain, but two pages of
different chunks are independent, and a core that waits on one chain can
run two side by side ("Interleaved entropy coders", Giesen 2014). On
AArch64 `standalone.decompressInto` therefore decodes the chunks of a file
with an index two at a time, batch by batch (`latent.pair_decoding`):

* **One loop for the tANS symbols of both pages** that stores only the state
  each symbol came from; a second pass per page takes the lower bound and
  the offset width from the table and reads the offsets. The loop alone takes
  0.64 instead of 1.16 ns per symbol; three chains were slower than two, and
  two that also stored bounds and widths were bound by their stores.
* **Only where it gains** (`ChunkCore.pairsWith`): a variable of each chunk
  with a tANS stream whose offsets are narrow or mostly of width zero (dense
  offsets of 57 bits or more take as long to read in the second pass as the
  pair saves); both tables together in 48 KB, three quarters of the
  first-level cache; the lookback windows of both in 256 KB. The first two
  chunks decide for the whole file; the others are read one after another.
* **With threads** (`parallel.zig`) a thread takes two chunks where there
  are at least two per thread; with fewer, one chunk on each thread is
  faster.
* **Errors as before.** Any failure of the pairs reads the file again one
  chunk after another, for the same error, reason, chunk and byte
  (`test-pairs.zig` checks that on damaged files, and that the numbers are
  those of reading in order, for every type, delta and destination length).

The first build of this was up to 40 % slower on the wide 64-bit datasets,
in the benchmark but not in a loop that only decompressed. The cycle
counter told why: as many instructions as before, twice the cycles, all of
them waiting on memory (`STALL_BACKEND_MEM`), on the stores of the
numbers into the destination, and only when compression had run in
between and the destination was no longer in the caches. A build with the
paired code compiled in but never called was as slow, though its loop of
the numbers was the same byte for byte as in the build without: the
hardware prefetcher of these cores learns the streams of the instructions
that make them, and where the code lies decided whether it kept up. So a
batch now asks for the cache lines of its numbers to be written before it
decodes them (`prefetch_output` in `wrapped.zig`), and the paired loop for
the bytes 512 ahead of both pages. A chunk whose batches read no bits, a
constant, is left out: its numbers go to memory as fast as it takes them,
and a line asked for first is first read, which on all cores cost the
constant column 13 %. On x86-64 neither is on, and the speeds stayed within
3 % (the laptop was in use).

Decompression on one core of the AArch64 machine, MB/s, best of three runs
of `pcodec-bench run --n 2000000 --iters 9` each, the two builds taking
turns:

| Dataset | Before | After | |
|---|---:|---:|---:|
| `i64_uniform` | 4052 | 3972 | −2 % |
| `i64_sparse` | 3777 | 4774 | +26 % |
| `i64_geometric` | 3972 | 4522 | +14 % |
| `i64_normal` | 3523 | 4372 | +24 % |
| `i64_timestamps` | 4939 | 6205 | +26 % |
| `i64_cents` | 1847 | 2394 | +30 % |
| `i32_walk` | 2564 | 2736 | +7 % |
| `u32_pattern` | 864 | 997 | +15 % |
| `u64_ids` | 901 | 1179 | +31 % |
| `u16_image` | 952 | 1181 | +24 % |
| `u8_image` | 542 | 648 | +20 % |
| `i16_audio` | 408 | 472 | +16 % |
| `f64_normal` | 2760 | 2837 | +3 % |
| `f64_decimal` | 1650 | 1801 | +9 % |
| `f64_from_f32` | 2290 | 2910 | +27 % |
| `f64_integers` | 2583 | 3035 | +18 % |
| `f32_cosine` | 1809 | 2095 | +16 % |
| `f32_decimal` | 1383 | 1459 | +5 % |
| `f16_uniform` | 1105 | 1343 | +22 % |

The constant column moved between 4 and 23 GB/s in either build. With
fresh memory for every call the gains are the same within a few percent;
on all 14 cores at once they are −2 to +36 %, `f64_normal` and
`f64_integers` level, the constant column within its noise.

Against the reference (`tools/bench-compare.sh 2000000 8 9`, decompression as
the geometric mean of pcodec.zig over the reference; earlier table above was
with `BENCH_CPU=0` at 1M and this row at 2M):

| | Earlier before | Earlier after pair | Current (`neon`) | `u64_ids` current |
|---|---:|---:|---:|---:|
| One core (2M, AArch64) | 1.51 (0.45 to 2.57) | 1.67 (1.10 to 3.11) | 2.13 (1.30 to 6.82) | 1.46 (`1324` MB/s) |
| All 14 cores (1M, AArch64) | 1.39 (0.94 to 2.28) | 1.59 (1.10 to 2.34) | 1.83 (1.17 to 5.37) | 1.17 (`19817` MB/s) |

No dataset decompresses slower than the reference any longer, on one core
or on all; on one core the reference's own speeds moved by up to a factor
of two between the runs (the clock follows the load, see above), so that
row is the rougher one.

### Small blocks

Against Rust reference `pco 1.1.0` without a chunk index
(`BENCH_INDEX=0 BENCH_CPU=0 tools/bench-compare.sh 8192 8 15`):

* **x86-64 (1 P-core)**: compression **2.10×** geometric mean (`1.39×` to `3.21×`,
  up from `1.94×` pre-`asm`), decompression **1.93×** geometric mean (`1.22×` to
  `2.30×`), payloads equal or smaller across all 20 datasets (`0.9987` to `1.0000`).
* **AArch64 (1 Neoverse V3AE core)**: pre-`asm` against `pco 1.1.0` was
  compression **1.79×** geometric mean (`1.17×` to `2.83×`) and decompression
  **1.42×** (`0.97×` to `2.86×`); post-`asm` standalone `pcodec-bench run --n 8192`
  reaches `196.4` MB/s on `i32_walk` comp, `451.3` MB/s on `i64_geometric`, and
  `7644 / 13329 / 28656` MB/s decompressing `i64_uniform / u64_ids / i64_constant`.

What a call costs besides its numbers hardly shows at a million numbers and
decides a block of 8192. Measured by splitting the time of 8192 and 65536
numbers into a part per call and a part per number, and with the profiler:

* **The choice of bins** (`compress/bin_optimization.zig`). The dynamic
  program over the histogram bins compares every first bin with every last
  one: five times 256 bins for a chunk of 8192 numbers, whatever its size,
  two thirds of its compression. It now tries a register of first bins at a
  time, with the offset widths of their groups worked out before, by the
  same operations in the same order, so that the costs and the choices are
  those of the plain loop bit for bit (a test compares the two). Compression
  of 8192 `i64` went from 154 to 257 MB/s on x86-64.
* **A variable of a single bin** (`decompress/latent.zig`,
  `readOffsetsFixed`) has offsets of one width, one after another, read now
  by a running position rather than from the tables of widths and sums, and
  for 64 bits as two plain vector loads at one shift instead of gathers:
  `i64_uniform` decompresses at 22.4 GB/s instead of 10.9 for 8192 numbers,
  11.6 instead of 7.8 for a million, `i64_timestamps` 12 % faster.
* **The decoding table** (`ans.zig`, `buildDecoderFromBins`) is built in one
  pass, each state's symbol from its spreading step, which is the state
  times the inverse of the stride, and its entry from a template of the
  symbol in one store: 1.18 instead of 2.23 microseconds for 1024 states on
  the Neoverse core, 0.76 instead of 0.84 on x86-64.
* **Memory set up per call.** The batch arrays of a page were zeroed and its
  13 KB of scratch copied from a constant; the window of the source zeroed
  4 KB at the end of the input and again at every compaction; each batch
  asked for a view of 2512 bytes, the bound of any variable, so that the
  last 2.5 KB of a block went through the window, where a variable's own
  widest bits are mostly a third of that. A call of 512 numbers takes 1.67
  instead of 1.93 microseconds on the Neoverse core.
* **The C interface** took its working memory from Zig's allocator, which
  maps everything from 64 KB up afresh for every call: half again the time
  of a small decompression went to page faults. It uses the host's `malloc`
  now, which a database that replaces it to track the memory of its queries
  also sees.

* **Two proposals of bins** (`compress/train.zig`, `trainBins`). Bins by
  cost come from a finer histogram merged by shares of the cost, and a
  narrow bin that holds most latents costs so little that it was merged
  with its wide neighbours, which the optimal partitioning cannot split
  again. After a lookback delta half the latents of `u64_ids` are zero and
  the rest anything: a block of 8192 came out at 67803 bytes where the
  reference's 34837, so it fell back to being stored raw. The plain bins
  of equal count are now proposed beside them and the cheaper kept by the
  same cost model; the block is 34831 bytes, `u64_ids` at a million numbers
  39 bytes smaller than the fork's rather than 65 larger. It costs a
  sixteenth of compressing 8192 numbers, less of larger chunks.

Two ideas did not pass:

* **Smaller tANS tables** where the estimate of the symbols' cost does not
  rise (the fork's 256 states for `f16_uniform` came about that way). The
  estimate leaves out what a finite table loses against the entropy, and
  files of six datasets came out a few bytes larger than the fork's, even
  with at least 32 states per bin.
* **Only the states in the tANS loop of a single page**, the bins and
  offsets from the table afterwards, as for two pages: 2 to 10 % slower.

### Gathers and efficiency cores

AVX2 gathers are fast on performance cores and slow on efficiency cores. The
same kernel, nanoseconds per number, with gathers and with the gather-free
path (`readOffsetsSimdNarrow` via AVX2 `vpshufb` for <=25-bit offsets, scalar
for 64-bit):

| Offsets | P-core, no-gather | P-core, gather | E-core, no-gather | E-core, gather |
|---|---:|---:|---:|---:|
| `u16`, 12 bits | 0.27 | 0.14 | 0.34 | 0.50 |
| `u32`, 25 bits | 0.26 | 0.13 | 0.31 | 0.44 |
| `u64`, 40 bits | 0.40 | 0.25 | 0.43 | 0.68 |
| `u64`, 64 bits | 0.69 | 0.44 | 0.85 | 1.30 |

Which path is used is decided on the first call, from the processor
(`cpu.gathersAreFast` / `cpu.isHybrid`): not on Intel processors made of
efficiency cores only, nor on Haswell and Broadwell or AMD before Zen 3,
whose gathers are microcoded; on hybrid Intel processors (`CPUID` leaf `7`
EDX[15]), `PageLatent.init` checks `CPUID` leaf `0x1A` once per page so
performance cores use AVX2 gathers while efficiency cores take the faster
gather-free `vpshufb`/scalar path (30–35 % faster on E-cores). `-Dgather=false`
or `true` fixes the choice when the library is built.
The vector partitioning has no such trade-off: on an efficiency core it is
as fast as the scalar loop for 64-bit (`0.49` ns at `x4096`) and much faster
for 32-bit and 16-bit numbers (`0.22` ns and `0.13` ns at `x4096`).

### Fresh memory

`pcodec-bench run --fresh-memory` takes the working memory of every run
from the general-purpose allocator, which maps large blocks anew each time,
as it does for a program that makes one call (measured on 262,144 numbers,
best of 5, on one x86-64 performance core, compared against `1M` retained):

| Dataset | Retained (1M), MB/s | Fresh (262k), MB/s | Fresh before → after (262k) |
|---|---:|---:|---|
| `i64_normal` | 914 | 586 | 530 → 586 |
| `f64_decimal` | 769 | 466 | 372 → 466 |
| `u8_image` | 447 | 365 | 154 → 365 |
| `i64_timestamps` | 2183 | 1372 | 822 → 1372 |
| `i64_constant` | 12002 | 3318 | 1647 → 3318 |

Within one call the library recycles the working memory of a chunk for the
next one, so most of that cost is paid once per call rather than once per
chunk. Between calls it is up to the allocator the caller passes: an arena
that is reset, or any allocator that keeps freed blocks, avoids it, and so
does `parallel.Slots`.

### Working memory

Every thread compresses its chunks with a `WorkMemory`
(`work_memory.zig`). It used to be an arena, reset between chunks. An arena
frees nothing until it is reset, so a chunk ended up holding the sum of all
it had allocated, though most of it had been freed long before. Inside it
the chunk compressor kept its latents in an arena of its own, whose every
new block is half again as large as all before: latents of 2 MB sat in a
block of 3 MB, the second variable's in one of 7.5 MB. Now memory that is
freed is handed out again, cut to the size asked for and joined back when
it is freed, and the compressor takes its large parts at their own size
(`compress/chunk_memory.zig`).

The most one thread held, chunks of 262144 numbers, in MB: what it asked of
the allocator, which is the same on both machines, and what was resident
(`VmHWM`) on each:

| Dataset | Asked, before | Asked, now | Resident x86-64, before → now | Resident AArch64, before → now |
|---|---:|---:|---:|---:|
| `i64_uniform` | 15.0 | 4.2 | 4.8 → 4.3 | 7.5 → 4.6 |
| `i64_cents` | 25.3 | 7.1 | 8.5 → 7.4 | 12.5 → 7.6 |
| `u64_ids` | 22.1 | 6.4 | 6.5 → 5.9 | 13.1 → 6.2 |
| `f64_decimal` | 34.9 | 6.8 | 8.0 → 7.1 | 13.2 → 7.2 |
| `i32_walk` | 7.7 | 2.6 | 4.0 → 2.9 | 4.9 → 3.1 |
| `u16_image` | 3.8 | 1.9 | 2.4 → 2.0 | 2.9 → 2.1 |
| `i16_audio` | 8.1 | 4.8 | 4.5 → 4.5 | 7.0 → 4.6 |

What is asked for is two to five times less. An arena's blocks were never
touched in full, so the resident memory fell by less: by 0 to 27 % on
x86-64, and by 3 to 53 % on AArch64, a third or more for most datasets. Why
the two machines differ was not looked into. What is left is what the
algorithm needs: the latents, a copy of them while the bins are trained,
and 5 bytes per number while a page is written.

The speed did not change where the memory is kept from chunk to chunk and
from call to call: the geometric mean on one core moved by +0.6 % on x86-64
and +1.3 % on AArch64, and with 8 to 24 threads on x86-64, 7 and 14 on
AArch64, the differences stayed within the spread of repeated runs, which
is 5 % on the laptop and on the Jetson falls into two levels 20 % apart
for both versions alike. A call that maps its memory anew, as one call of
the C interface does, faults in 24 to 51 % fewer pages on x86-64 and is up
to 24 % faster there (`i64_constant`), 8 to 11 % for most 64-bit datasets,
no faster for `u16_image`. On AArch64 such a call faulted as often and took
as long as before, −2 to +6 %.

Decompression now recycles its working memory the same way: the tables of
a chunk, the batches of its pages and, for the lookback delta, its window
of up to 512 KB, which used to be mapped afresh and zeroed for every chunk.
In MB/s, the tool on one core, 2 million numbers, chunks of 262144, memory
mapped anew by each call as it is by one call of the C interface; two runs
each:

| Dataset | x86-64 before | now | AArch64 before | now |
|---|---:|---:|---:|---:|
| `u64_ids` | 1953, 1936 | 2213, 2232 | 865, 856 | 976, 961 |
| `u32_pattern` | 1267, 1279 | 1379, 1382 | 727, 726 | 764, 764 |
| `i16_audio` | 683, 697 | 725, 716 | 392, 391 | 403, 401 |

The datasets without the lookback delta moved within the spread of
repeated runs (on the Jetson, as above, two levels apart). The record of
where an error happened (`errors.Diagnostics`) costs nothing measurable:
it notes where the part being read starts, an offset already at hand.

### Processor levels

The tool and the C libraries carry a copy of the codec per processor level
and run the highest one the processor supports (`src/cpu_levels.zig`).
What a level is worth, compressing 240 MB of `f64_decimal` with the tool
on one core, reading and writing included:

| x86-64 | compression | decompression |
|---|---:|---:|
| copy for `x86_64_v3` (AVX2), picked here | 508 ms | 184 ms |
| copy for `x86_64` | 613 ms | 216 ms |
| earlier build for `x86_64_v3` alone | 503 to 516 ms | 174 to 177 ms |

The AVX2 copy is as fast as a build for AVX2 alone. On the AArch64 machine
the generic Armv8 processor costs 10 % of compression and 4 to 7 % of
decompression against a build for its own cores (`pcodec-bench run`, 20
datasets, geometric mean); a build for the Neoverse N1 (Armv8.2), which
far more machines run, comes within 1 to 2 % of it, and one for the N2
within 0.6 to 1.6 %. So the second AArch64 level is the N1.

At first the N1 copy compressed 17 % slower than the generic one. What the
copies share, the standard library above all, was compiled for the first
level, and LLVM inlines a function on AArch64 only into a caller that has
every feature of the function, tuning features included: the generic
processor has two trace features the N1 model lacks, so small functions of
the standard library were called instead of inlined. Compiled for the
features all levels share, the N1 copy is within 2 to 4 % of the build for
the machine's own cores. On x86-64 LLVM leaves tuning features out of that
comparison.

The copies cost space: stripped (`ReleaseFast`), the multi-level tool grows
from 1.65 to 3.72 MiB and the shared library from 1.26 to 2.97 MiB with three
x86-64 copies (`x86_64` compiled `.small`, `x86_64_v3`, `x86_64_v4`), and
from 1.42 to 2.52 MiB and 1.08 to 2.01 MiB with two AArch64 copies (`generic`,
`neoverse_n1`).

The copy for AVX-512 is checked under Intel's emulator (SDE 10.13,
Sapphire Rapids), as no machine with AVX-512 was at hand: the tests built
for it pass, the tool picks it by itself, and on every dataset it writes
the bytes of the AVX2 copy and reads them back. The compiler uses AVX-512
in it (masks, `vpternlog`, some 290 instructions on 512-bit registers), on
256-bit vectors mostly, as LLVM prefers for these processors. Its speed is
not measured. The emulator cannot follow a thread of Zig's own to its end
and crashes then, at every level; so the tests that start threads are left
out there, and with `--threads 1` the tool no longer starts a thread at
all but compresses in its own. That costs nothing: on one pinned core the
time is the same, and unpinned 240 MB of `f64_decimal` took 549 to 560 ms
instead of 684 to 710, the waiting main thread no longer being in the way.

### Decompression on several threads

With the chunk index the chunks of a file are decoded independently. In
memory (`pcodec-bench threads`, 64 million `i64_cents`, `parallel.decompressInto`)
that scales with the cores:

| Threads | x86-64, MB/s | AArch64, MB/s |
|---:|---:|---:|
| 1 | 3439 | 2429 |
| 2 | 6859 | 4479 |
| 4 | 13106 | 9724 |
| 7 / 8 | 22287 | 16623 |
| 14 / 16 | 27441 | 31794 |
| 24 | 27793 | |

The tool gains substantially too: 512 MB of numbers from a file in memory to
`/dev/null`, best of three. Indexed decompression (`cli/indexed.zig`) now
scales each round to `2 * step * threads` chunks, reuses `DecompressSlots`,
and pipelines `pread(next)`, `decompressChunksWith(cur)`, and `write(prev)`
across double buffers:

| Dataset | 1 thread | 2 | 4 | 8 | 16 |
|---|---:|---:|---:|---:|---:|
| `i64_cents`, x86-64 | 165 ms | 117 | 70 | 47 | 58 |
| `f64_decimal`, x86-64 | 152 ms | 100 | 59 | 51 | 64 |
| `u16_image`, x86-64 | 272 ms | 184 | 100 | 58 | 45 |
| `i64_cents`, AArch64 (1, 2, 4, 7, 14) | 358 ms | 176 | 97 | 57 | 54 |

One thread reads the file as a stream. It used to allocate the numbers of
every chunk anew, and on the AArch64 machine the page faults of that took
more system time than the decoding; with the memory kept from one chunk to
the next the run went from 465 to 330 ms there, and from 274 to 172 ms
(`i64_cents`), 260 to 177 and 361 to 298 on x86-64.

A range of numbers costs one chunk with the index and every chunk before it
without: 1000 numbers out of 64 million `i64_cents` took 1.8 to 2.8 ms
wherever they were with the index, and 146 ms from the middle and 274 ms from
the end without (x86-64, the tool, start of the process included).

### Decisions taken over from chunk to chunk

Choosing the mode and the delta encoding of a chunk takes 12 to 42 % of
its compression time at level 8 (chunks of 262144 numbers, one core):

| Dataset | mode | delta encoding | training the bins | writing |
|---|---:|---:|---:|---:|
| `i64_cents` | 21.5 % | 13.9 % | 19.3 % | 45.0 % |
| `f64_decimal` | 25.5 % | 12.7 % | 29.0 % | 32.5 % |
| `u16_image` | 12.7 % | 16.0 % | 5.6 % | 64.5 % |
| `i32_walk` | 13.7 % | 17.2 % | 6.8 % | 60.3 % |
| `f32_cosine` | 16.9 % | 25.3 % | 8.5 % | 46.8 % |
| `u64_ids` | 6.1 % | 5.7 % | 7.0 % | 21.5 %, the lookback itself 59.6 % |

(The mode column holds the split as well, which every chunk needs.)
Deciding once for a whole file would save 10 to 38 % on these datasets,
which stay alike from chunk to chunk. Taking decisions over has to hold up
where the data changes, and keep the bytes independent of the threads. So
the chunks are counted in groups of 16 (`src/decisions.zig`); the first of
a group decides afresh, and the other chunks of the next group are offered
its decision, which a chunk keeps only if it holds on a sample of its own.

A first version took the mode over too, if the hinted mode and delta
encoding cost within 2 % of what they did where they were chosen. On 512
MB of each dataset, the tool on one core, that saved 8 to 22 % at the same
size. But on a stream of seven kinds of `i64` in turn, 3 million numbers
each, it came out 2 % larger and 6 % slower: a classic mode chosen on
normal noise held up on amounts in cents, which cost about as much per
number that way, though IntMult makes them a quarter smaller.

So the mode is chosen afresh for every chunk, and only the delta encoding
is taken over: where the chunk chose the same mode, the encoding costs
within 2 % of what it did, and neither neighbour (one order up or down,
or no delta against lookback) costs less. That spares mostly the lookback
trial. The tool, one core, 512 MB:

| Dataset | Deciding every chunk | Taking the delta over |
|---|---:|---:|
| `i64_cents` | 996 ms | 935 ms |
| `f64_decimal` | 1099 ms | 1030 ms |
| `u16_image` | 1439 ms | 1331 ms |
| `i32_walk` | 825 ms | 768 ms |
| `f32_cosine` | 910 ms | 835 ms |
| `u64_ids` | 2322 ms | 2292 ms |

Every file is the same size to the byte, and the stream of seven kinds is
the same size as when every chunk decides, in the same time. On 8 to 24
threads, where the laptop is held back by its memory, the two take the
same time. `--decide-every-chunk` and `reuse_decisions = false` decide for
every chunk.

### Fitting the convolution delta

The convolution delta (`--delta conv1:<order>`, never chosen
automatically) fits its weights by least squares on the whole chunk. The
fit builds `order + 1` dot products of the chunk with itself shifted, and
it took the reference's order of additions: one shift at a time, four
partial sums per shift. That is a chain of additions per shift, with the
data read again for every shift. Now one pass over a block of 512 latents
adds up eight shifts at once (`src/delta/conv1.zig`), each still in its
own four partial sums in the same order, so every dot product is the same
to the bit as before and the files are the same as the reference's. The
sum of the latents, a serial chain of its own, is taken in the pass that
centers them: the centered latents are integers below 2^32 in magnitude,
so for up to 2^21 of them (2^37 for 16-bit ones) every partial sum is an
integer a double holds exactly, and any order of the additions gives the
serial sum. Longer chunks are summed serially. Tests check both against
the serial forms, to the bit.

The fit of a chunk of 262144 latents, one core, working memory reused:

| Order | x86-64 before | after | AArch64 before | after |
|---:|---:|---:|---:|---:|
| 2 | 279 µs | 73 µs | 942 µs | 402 µs |
| 6 | 432 µs | 96 µs | 1290 µs | 511 µs |
| 16 | 814 µs | 209 µs | 2396 µs | 1066 µs |
| 32 | 1426 µs | 358 µs | 4217 µs | 1906 µs |

On the Neoverse core the loop runs at the rate of its vector multiplies
and additions, which stay separate because a fused multiply-add would
round differently from the reference. Compressing 4 million numbers at
level 8 with the convolution delta, the same files to the byte:

| Dataset | Order | x86-64 before | after | AArch64 before | after |
|---|---:|---:|---:|---:|---:|
| `u16_image` | 2 | 26.2 ms | 23.1 ms | 53.6 ms | 46.3 ms |
| `u16_image` | 6 | 31.6 ms | 26.4 ms | 65.3 ms | 54.0 ms |
| `u16_image` | 16 | 41.4 ms | 31.7 ms | 89.7 ms | 69.2 ms |
| `i32_walk` | 2 | 27.4 ms | 24.3 ms | 59.4 ms | 51.4 ms |
| `i32_walk` | 6 | 32.5 ms | 27.6 ms | 70.1 ms | 58.6 ms |
| `i32_walk` | 16 | 41.9 ms | 32.9 ms | 95.4 ms | 75.2 ms |
| `f32_cosine` | 2 | 38.2 ms | 35.2 ms | 89.9 ms | 82.5 ms |
| `f32_cosine` | 6 | 44.4 ms | 39.3 ms | 102.5 ms | 90.7 ms |
| `f32_cosine` | 16 | 53.4 ms | 44.4 ms | 127.6 ms | 107.4 ms |

What remains of the convolution delta's cost is encoding the chunk with
the weights, a quarter to a third of the compression time at order 6 and
above.

## Bins by cost

Pco proposes bins of equal count and then merges them optimally. The fifth
idea of its own list is to propose bins of equal `count × offset bits`
instead. Measured on the 20 datasets, as the change of the compression ratio
against bins of equal count:

| Level | Geometric mean | Worst | Best |
|---:|---:|---|---|
| 3 | +1.56 % | 0 | +19.8 % `u16_image` |
| 4 | +1.75 % | −0.08 % `f16_uniform` | +18.6 % `u16_image` |
| 5 | +0.48 % | −0.02 % `i32_walk` | +7.6 % `u16_image` |
| 6 | +0.81 % | −0.60 % `u64_ids` | +11.5 % `u32_pattern` |
| 7 | +1.17 % | −0.53 % `u64_ids` | +15.7 % `u32_pattern` |
| 8 | +0.53 % | 0 | +8.4 % `f32_cosine` |
| 9 | +0.24 % | 0 | +4.6 % `f32_cosine` |
| 10 to 12 | +0.01 to +0.05 % | −0.04 % `u8_image` | +0.9 % `f32_cosine` |

Two effects are at work. At low levels, with few bins, balancing by cost
puts the boundaries where offsets are long. At level 8 and above the gain
comes from data with repeated values: bins of equal count never split a run
of equal values, so such data leaves part of the allowed bins unused, and a
finer histogram fills them.

A histogram four times finer costs two more partitioning passes, 10 to 18 %
of the compression time of wide-ranging data that gains nothing from it. So
the finer histogram is built only where it is cheap, for latents that are
counted rather than partitioned, or where it can pay, when the plain
histogram left more than an eighth of the bins unused. With that the cost is
1 % of compression time at level 8, and the strategy is the default
(`BinSpec.cost_balanced`). `BinSpec.equal_count` gives the bins of the
reference implementation. Below 8 bins (levels 0 to 2) the two are the same:
with a handful of bins the merged ones were worse as often as better.

Estimates made on samples, when a mode or a delta encoding is chosen, always
use bins of equal count: those choices are thus the reference's.

## Size of the binaries

Linux, stripped (`-Dcopies=false` single-level vs default multi-level dispatch, MiB):

| | x86-64, `ReleaseFast` | x86-64, `ReleaseSmall` | AArch64, `ReleaseFast` |
|---|---:|---:|---:|
| `pcodec` command-line tool (single / multi) | 1.65 / 3.72 | 0.97 / 2.45 | 1.42 / 2.52 |
| `libpcodec.so` (single / multi) | 1.26 / 2.97 | 0.81 / 2.09 | 1.08 / 2.01 |
