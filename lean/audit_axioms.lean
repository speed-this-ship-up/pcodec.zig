import Pcodec

/-!
# Axiom & Soundness Audit for `Pcodec`

Run inside `press-any-key-to-continue.soyayaos.com/soyayaos/lean:4.36.0-{amd64,arm64}` (or local Lean 4.36.0) after `lake build`:
```sh
lake env lean audit_axioms.lean
```
Verifies that every major theorem depends ONLY on Lean's standard foundational axioms
(`propext`, `Classical.choice`, `Quot.sound`) plus `Lean.ofReduceBool` / `Lean.trustCompiler`
where `bv_decide` (SAT-checked bitvector decision procedure) is invoked — and NEVER `sorryAx`
or any custom axiom.
-/

-- Constants
#print axioms Pcodec.comptime_invariants
#print axioms Pcodec.ans_interleaved_fits_u64
#print axioms Pcodec.maxBatchLatentVarSize_val
#print axioms Pcodec.NumberType.fromByte_toByte

-- Bit I/O
#print axioms Pcodec.Bits.lowestBitsFast_aarch64_eq_x86
#print axioms Pcodec.Bits.gatherMask64_eq_lowestBits
#print axioms Pcodec.Bits.offsetBitsU32Avx2_exact
#print axioms Pcodec.Bits.readUint64_eq_spec
#print axioms Pcodec.Bits.WriterState.bit_writer_reader_roundtrip

-- Number / Float Bijections
#print axioms Pcodec.Number.toLatentOrdered_roundtrip
#print axioms Pcodec.Number.fromLatentOrdered_roundtrip
#print axioms Pcodec.Number.float_order_f16
#print axioms Pcodec.Number.float_order_f32
#print axioms Pcodec.Number.float_order_f64
#print axioms Pcodec.Number.FloatFormat.intFloat_roundtrip_big
#print axioms Pcodec.Number.FloatFormat.intFloat_roundtrip_small_latent
#print axioms Pcodec.Number.FloatFormat.avx2_f64_two_pow_52_or_exact

-- Modes & FastDiv
#print axioms Pcodec.Modes.classic_roundtrip
#print axioms Pcodec.Modes.fastDiv_exact
#print axioms Pcodec.Modes.intMult_avx2_mul64_general
#print axioms Pcodec.Modes.intMult_roundtrip
#print axioms Pcodec.Modes.floatQuant_roundtrip_f16
#print axioms Pcodec.Modes.floatQuant_roundtrip_f32
#print axioms Pcodec.Modes.floatQuant_roundtrip_f64
#print axioms Pcodec.Modes.floatMult_roundtrip
#print axioms Pcodec.Modes.floatMult_joinOne_eq_formula
#print axioms Pcodec.Modes.dict_bounds_proven_sound

-- Deltas
#print axioms Pcodec.Deltas.consecutive_roundtrip
#print axioms Pcodec.Deltas.decodeOrder2Fused_eq_consecutiveDecode
#print axioms Pcodec.Deltas.decodeOrder3Fused_eq_consecutiveDecode
#print axioms Pcodec.Deltas.sumsWithin4_exact
#print axioms Pcodec.Deltas.Conv1Params.conv1_roundtrip
#print axioms Pcodec.Deltas.Conv1Params.decodeOrder6_eq_general
#print axioms Pcodec.Deltas.Conv1Params.validateConv1_no_overflow
#print axioms Pcodec.Deltas.lookback_bounds_proven_sound
#print axioms Pcodec.Deltas.lookback_roundtrip
#print axioms Pcodec.Deltas.grid_roundtrip
#print axioms Pcodec.Deltas.grid_plane_stride1_fast_eq_seq

-- tANS & Bin Search
#print axioms Pcodec.Ans.oddInverse_mul
#print axioms Pcodec.Ans.spread_inverse_bijection
#print axioms Pcodec.Ans.buildDecoderFromBins_eq_spread
#print axioms Pcodec.Ans.node_one_word_pack_eq
#print axioms Pcodec.Ans.fse_delta_nb_bits_exact
#print axioms Pcodec.Ans.AnsSpec.ans_step_roundtrip
#print axioms Pcodec.Ans.AnsSpec.ans_interleaved4_roundtrip
#print axioms Pcodec.Ans.compressionTable_binarySearch_exact

-- CRC-32C
#print axioms Pcodec.Checksum.crc32c_check_vector
#print axioms Pcodec.Checksum.crcBytes_split
#print axioms Pcodec.Checksum.updateTable_eq_crcBytes
#print axioms Pcodec.Checksum.shiftBy_eq_crcZeros
#print axioms Pcodec.Checksum.sse42_stripe3_combine_exact
#print axioms Pcodec.Checksum.armv8_stripe4_combine_exact
#print axioms Pcodec.Checksum.shiftPoly_exact

-- Container / Runtime
#print axioms Pcodec.Container.ValidIndex.chunkOf_exact
#print axioms Pcodec.Container.builder_produces_validIndex
#print axioms Pcodec.Container.equalPagesSizes_exact
#print axioms Pcodec.Container.decisionLog_dag_sound
#print axioms Pcodec.Container.decisionLog_schedule_invariant
#print axioms Pcodec.Container.releaseExtent_preserves_invariants

-- Master End-to-End Theorems
#print axioms Pcodec.Pipeline.LatentBinTable.latentVar_bitstream_roundtrip
#print axioms Pcodec.Pipeline.delta_roundtrip
#print axioms Pcodec.Pipeline.mode_roundtrip_one
#print axioms Pcodec.Pipeline.pcodec_end_to_end_lossless_roundtrip
#print axioms Pcodec.Pipeline.pcodec_decoder_safety
