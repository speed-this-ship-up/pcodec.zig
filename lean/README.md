# Formal Verification of `pcodec.zig` in Lean 4

Machine-checked Lean 4 formalization and proofs for the Zig implementation of Pco (`pcodec.zig`).

- **Toolchain:** `leanprover/lean4:v4.36.0` (pure Lean 4 standard library; zero external dependencies).
- **Scale:** 9 library modules + root aggregator + axiom audit (~7,300 lines, **254 proved theorems**).
- **Status:** Clean `lake build` (**0 errors, 0 warnings, 0 `sorry`, 0 custom axioms**).

---

## Verification Commands (Docker)

Choose the prebuilt Lean `4.36.0` image for your architecture (or the multi-arch tag `press-any-key-to-continue.soyayaos.com/soyayaos/lean:4.36.0`):

- **x86-64 (`amd64`):** `press-any-key-to-continue.soyayaos.com/soyayaos/lean:4.36.0-amd64`
- **ARM64 (`arm64`):** `press-any-key-to-continue.soyayaos.com/soyayaos/lean:4.36.0-arm64`

Run from the repository root:

```sh
# x86-64:
IMAGE=press-any-key-to-continue.soyayaos.com/soyayaos/lean:4.36.0-amd64
# or ARM64:
# IMAGE=press-any-key-to-continue.soyayaos.com/soyayaos/lean:4.36.0-arm64

# Full clean build
docker run --rm -u "$(id -u):$(id -g)" \
  -v ./lean:/work \
  -w /work "$IMAGE" \
  sh -c 'lake clean && lake build'

# Axiom audit across 64 flagship theorems
docker run --rm -u "$(id -u):$(id -g)" \
  -v ./lean:/work \
  -w /work "$IMAGE" \
  lake env lean audit_axioms.lean
```

---

## Module Architecture & Traceability to Zig Source

| Lean Module | Lines | Theorems | Zig Source Covered | Flagship Proved Results |
|---|---:|---:|---|---|
| `Pcodec/Constants.lean` | 328 | 21 | `src/constants.zig`, `src/meta/format_version.zig`, `src/number.zig`, `src/io/bit_writer.zig`, `src/decompress/latent.zig` | `comptime_invariants`, `ans_interleaved_fits_u64` (`shift + 4*14 ≤ 64`), `maxBatchLatentVarSize_val = 2512`, `NumberType.fromByte_toByte` bijection over all 11 types, `FormatVersion` extension checks, `OffsetRead` SIMD width classes (`single_load_group_fits_u64`, `choose_covers`). |
| `Pcodec/Bits.lean` | 1,121 | 45 | `src/bits.zig`, `src/io/bit_reader.zig`, `src/io/bit_writer.zig`, `src/compress/bin_optimization.zig`, `src/decompress/latent.zig` | `lowestBitsFast_aarch64_eq_x86`, branchless `lowestBits_toNat`, `gatherMask64_eq_lowestBits` (`latent.zig:1004`), `offsetBitsU32Avx2_exact` (IEEE-754 exponent extraction exact for all `u32`, `bin_optimization.zig:103-118`), `joinGroup2_bits` / `joinGroup4_bits`, `readUint64_eq_spec` (dual overlapping 8B loads), `readUint57_eq_spec`, `writeShort_correct`, `writeLong_correct` (incl. `advance == 8` carry trick `bit_writer.zig:425-437`), **`bit_writer_reader_roundtrip`** (with `finishByte` / `drainEmptyByte`). |
| `Pcodec/Number.lean` | 727 | 42 | `src/number.zig`, `src/mode/float_mult.zig` | `signed_roundtrip`, `signedToLatent_order_i{8,16,32,64}`, `float_roundtrip_f{16,32,64}`, `float_order_f{16,32,64}` (exact IEEE-754 total-order preservation), `float_unsigned_form_f{16,32,64}` (`number.zig` vs `float_mult.zig` equivalence), unified **`toLatentOrdered_roundtrip`** & `fromLatentOrdered_roundtrip` across all 11 `NumberType`s, `FloatFormat.intFloat_roundtrip_big` & `intFloat_roundtrip_small_latent`, `avx2_f64_two_pow_52_or_exact` (`float_mult.zig:326-331`). |
| `Pcodec/Modes.lean` | 687 | 18 | `src/mode/{classic,int_mult,float_mult,float_quant,dict}.zig`, `src/decompress/chunk.zig` | `classic_roundtrip`, **`fastDiv_exact`** (full Granlund–Montgomery magic division proof for arbitrary bit width `W` and all non-power-of-two divisors `d`), `intMult_avx2_mul64_general` & `base32`, `intMult_roundtrip`, `intMult_pow2_roundtrip_u64`, `triple_xor_median_u64`, **`floatQuant_roundtrip_f{16,32,64}`** (bit-for-bit across all bit patterns & valid `k`), **`floatMult_roundtrip`** (universal over any deterministic `fmul`), `floatMult_joinNoAdj_eq`, **`floatMult_joinOne_eq_formula`**, **`dict_bounds_proven_sound`** (`chunk.zig:194-205`), `dict_join_roundtrip`. |
| `Pcodec/Deltas.lean` | 896 | 27 | `src/delta/{center,consecutive,conv1,lookback,grid}.zig`, `src/meta/chunk_meta.zig`, `src/decompress/chunk.zig` | **`consecutive_roundtrip`** (arbitrary order `k`), batch compositionality (`consecutiveDecode_append`), `encodeOrder{2,3}_eq_diff{2,3}`, `decodeOrder{2,3}Fused_eq_consecutiveDecode`, `sumsWithin4_exact` (Hillis–Steele SIMD prefix scan), **`conv1_roundtrip`** (arbitrary order), **`decodeOrder6_eq_general`** (transposed partial-prediction pipeline `conv1.zig:197-242`), **`validateConv1_no_overflow`** (`chunk_meta.zig:208-225`), **`lookback_bounds_proven_sound`**, **`lookback_roundtrip`**, **`grid_roundtrip`** (`.plane` and `.med`), **`grid_plane_stride1_fast_eq_seq`** (`grid.zig:260-281`). |
| `Pcodec/Ans.lean` | 883 | 19 | `src/ans.zig`, `src/compress/table.zig`, `src/compress/latent_compressor.zig`, `src/decompress/latent.zig` | `chooseStride_odd`, **`oddInverse_mul`** (4-step Newton/Hensel lifting mod `2^32`), **`spread_inverse_bijection`** & **`buildDecoderFromBins_eq_spread`** (single-pass inverse-stride decoder builder == forward spreading), `node_one_word_pack_eq` (`ans.zig:221-229`), **`fse_delta_nb_bits_exact`** (`ans.zig:325-331, 366-369`), **`ans_step_roundtrip`**, `ans_stream_roundtrip`, **`ans_interleaved4_roundtrip`** (4-way interleaved tANS), **`compressionTable_binarySearch_exact`** (`table.zig:45-168`). |
| `Pcodec/Checksum.lean` | 1,012 | 54 | `src/checksum.zig` | **`crc32c_check_vector`** (`crc32c("123456789") = 0xE3069283`), GF(2) linearity & **`crcBytes_split`**, `crcByte_eq_table0`, **`updateTable_eq_crcBytes`** (slice-by-8 equivalence for arbitrary byte streams), **`makeShiftMat_exact`** & **`shiftBy_eq_crcZeros`** (GF(2) matrix squaring for `shift_128` and `shift_1024`), **`sse42_stripe3_combine_exact`** (3-way SSE4.2), **`armv8_stripe4_combine_exact`** (4-way ARMv8), **`shiftPoly_exact`** (reflected GF(2) binary exponentiation for `vpclmul_table`, `sse42_comb_consts`, `pmull_table`, `armv8_hybrid_consts`). |
| `Pcodec/Container.lean` | 730 | 16 | `src/chunk_index.zig`, `src/chunk_config.zig`, `src/decisions.zig`, `src/work_memory.zig` | **`ValidIndex.chunkOf_exact`** (exactness & uniqueness of chunk lookup), **`builder_produces_validIndex`**, **`equalPagesSizes_exact`** (minimal page count, exact sum, `1 ≤ p ≤ maxPageN`, balance `|p_i - p_j| ≤ 1`), **`decisionLog_dag_sound`** & **`decisionLog_schedule_invariant`** (depth-1 acyclic DAG, thread-count & schedule-order determinism), **`releaseExtent_preserves_invariants`** (sortedness, strict non-touching coalescing, exact byte conservation, `len ≤ old + 1`). |
| `Pcodec/Pipeline.lean` | 823 | 12 | `src/compress/latent_compressor.zig`, `src/decompress/{chunk,latent,join}.zig`, `src/standalone.zig` | **`latentVar_bitstream_roundtrip`** (dynamic-width `BitReader` + 4-way tANS + `binSearch` + `BitWriter` + `drainEmptyByte`), `delta_roundtrip` (all 5 deltas), `mode_roundtrip_one`/`page` (all 5 modes × 11 types), **`pcodec_end_to_end_lossless_roundtrip`**, **`pcodec_decoder_safety`**. |

---

## Axiom Audit & Trust Base

`audit_axioms.lean` checks 64 key theorems across all 9 modules:

- **Zero `sorryAx`**, zero `axiom` declarations, zero `unsafe`, zero `implemented_by`, zero `native_decide`, zero `partial`.
- **Pure kernel proofs** (`propext`, `Classical.choice`, `Quot.sound` only — no `bv_decide`):
  - All of `Pcodec.Constants`, `Pcodec.Bits` (including `bit_writer_reader_roundtrip` and `offsetBitsU32Avx2_exact`), `Pcodec.Deltas` (all 5 delta encodings + `decodeOrder6` + `validateConv1_no_overflow`), `Pcodec.Ans` (all of `oddInverse`, `spread_inverse_bijection`, `fse_delta_nb_bits_exact`, `ans_interleaved4_roundtrip`, `compressionTable_binarySearch_exact`), `Pcodec.Container` (all of `ChunkIndex`, `PagingSpec`, `DecisionLog`, `WorkMemory`), `Pcodec.Modes.fastDiv_exact`, `Pcodec.Modes.intMult_roundtrip`, `Pcodec.Pipeline.LatentBinTable.latentVar_bitstream_roundtrip`, and `Pcodec.Pipeline.pcodec_decoder_safety`.
- **SAT-verified bitvector reflection (`bv_decide`)**:
  - Used for fixed-width bit-level identities in `Pcodec.Number` (IEEE-754 float-latent bijections/total order), `Pcodec.Modes` (`floatQuant` bit masks and `bv64_split32`), `Pcodec.Ans.node_one_word_pack_eq`, and `Pcodec.Checksum` (32-bit XOR/shift identities). In Lean 4.36.0, `bv_decide` emits reflection axioms `._native.bv_decide.ax_*` backed by CaDiCaL LRAT proof checking.

### Scope Boundaries (What Is Modeled vs. Out of Scope)

The Lean 4 formalization models the exact mathematical algorithms, wire constants, bit layouts, fast paths, and validation invariants of `pcodec.zig`. It does **not** perform binary/ISA-level verification of Zig's LLVM codegen, inline assembly (`src/arch/x86_64.zig`, `src/arch/aarch64.zig`), OS I/O, or Zig allocator pointer aliasing (though the algebraic identities and loop invariants underlying the SIMD/assembly kernels — AVX2 64-bit split multiply, AVX2 `f64` `2^52` bit injection, AVX2 `u32` offset-bit extraction, Hillis–Steele prefix scan, transposed order-6 Conv1, slice-by-8, 3-way SSE4.2 / 4-way ARMv8 CRC-32C combiners, and `shiftPoly` CLMUL/PMULL constants — are all formally proved).
