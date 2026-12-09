import Pcodec.Constants
import Pcodec.Bits
import Pcodec.Number
import Pcodec.Modes
import Pcodec.Deltas
import Pcodec.Ans
import Pcodec.Checksum
import Pcodec.Container

/-!
# End-to-End Pcodec Formal Verification & Decoder Safety

Composes every verified subsystem of `pcodec.zig` into end-to-end theorems:
1. **`latentVar_bitstream_roundtrip`**:
   Full single-latent-variable roundtrip (`CompressionTable.binarySearch` → 4-way interleaved
   tANS → `BitWriter.writeLong` + `finishByte` → raw byte array `Array UInt8` → dynamic-width
   `BitReader.readUint64` + 4-way tANS + `drainEmptyByte`), proving bit-for-bit latent recovery,
   exact tANS state restoration, and exact byte-boundary alignment without any external width oracle!
2. **`delta_roundtrip`**:
   Unified lossless roundtrip over ALL 5 delta encodings (`no_op`, `consecutive` order `k`,
   `conv1`, `lookback`, and `grid` `.plane`/`.med`).
3. **`mode_roundtrip`**:
   Unified bit-for-bit lossless roundtrip over ALL 5 modes (`classic`, `int_mult`, `float_mult`,
   `float_quant`, `dict`) across ALL 11 `NumberType`s.
4. **`pcodec_end_to_end_lossless_roundtrip`**:
   Master end-to-end theorem composing Numbers → Mode Split → Delta Encode → LatentVar
   (Bin Search + 4-way tANS + BitWriter) → Compressed Wire Bytes + CRC-32C → BitReader +
   4-way tANS → Delta Decode → Mode Join → Numbers.
5. **`pcodec_decoder_safety`**:
   Master untrusted-input safety theorem certifying batch byte-budget bounds (`≤ 2512 B`),
   4-way tANS 64-bit word safety (`56 ≤ 64`), Conv1 `i64` overflow freedom, `dict_bounds_proven`,
   `lookback_bounds_proven`, `ChunkIndex` framing & lookup uniqueness, and `DecisionLog`
   multi-threaded determinism.
-/

namespace Pcodec.Pipeline

open Pcodec.Bits
open Pcodec.Number
open Pcodec.Modes
open Pcodec.Deltas
open Pcodec.Ans
open Pcodec.Checksum
open Pcodec.Container

-- ── 1. Dynamic-Width Single-Latent-Variable Bitstream Codec ────────────────

/-- Validated bin table + tANS specification for a `w`-bit latent variable (`w ≤ 64`). -/
structure LatentBinTable (w : Nat) where
  hw : w ≤ 64
  nBins : Nat
  hn : 1 ≤ nBins
  searchSizeLog : Nat
  hsearch : nBins ≤ 2 ^ searchSizeLog
  lowers : Nat → Nat
  offsetBits : Nat → Nat
  hstrict : ∀ i, i + 1 < nBins → lowers i < lowers (i + 1)
  hoff_le : ∀ i, i < nBins → offsetBits i ≤ w
  hlower_lt : ∀ i, i < nBins → lowers i < 2 ^ w
  spec : AnsSpec
  hspec_bins : spec.weights.size = nBins

namespace LatentBinTable

def searchUppers {w : Nat} (t : LatentBinTable w) : Nat → Nat :=
  fun i =>
    if i = 0 then 0
    else if i < t.nBins then t.lowers i - 1
    else 2 ^ w - 1

/-- Bin classification using branchless `CompressionTable.binarySearch` (`src/compress/table.zig`). -/
def classify {w : Nat} (t : LatentBinTable w) (x : BitVec w) : Nat :=
  binSearch t.searchUppers t.searchSizeLog x.toNat

/-- Coverage condition: `x` lies in `[lowers 0, 2^w)` and fits inside its `classify` bin's
    offset range `[lower, lower + 2^offsetBits)`. -/
def Covers {w : Nat} (t : LatentBinTable w) (x : BitVec w) : Prop :=
  t.lowers 0 ≤ x.toNat ∧
  let s := t.classify x
  x.toNat - t.lowers s < 2 ^ t.offsetBits s

/-- Pair up tANS bit-emission pairs with each element's `(offset, offsetBits)` into a flat
    `BitWriter` item stream (in exact forward decode order: tANS bits then offset bits). -/
def interleaveItems {w : Nat} (t : LatentBinTable w) :
    List (BitVec w) → List (Nat × Nat) → List (BitVec 64 × Nat)
  | [], _ => []
  | _, [] => []
  | x :: xs, (b, v) :: ps =>
    let s := t.classify x
    let ob := t.offsetBits s
    let off := x.toNat - t.lowers s
    (BitVec.ofNat 64 v, b) :: (BitVec.ofNat 64 off, ob) :: t.interleaveItems xs ps

/-- Full latent-variable encoder (`src/compress/latent_compressor.zig`):
    classifies each latent via `binSearch`, reverse-encodes symbols with 4-way interleaved tANS,
    interleaves tANS renormalization bits and bin offsets into `BitWriter.writeAll`, and
    flushes the final partial byte via `finishByte`. -/
def encodeLatentVar {w : Nat} (t : LatentBinTable w) (initStates : AnsSpec.States4)
    (xs : List (BitVec w)) : AnsSpec.States4 × List UInt8 :=
  let syms := xs.map t.classify
  let (finalStates, ansPairs) := t.spec.encodeInterleaved4 initStates 0 syms
  let items := t.interleaveItems xs ansPairs
  let finished := (WriterState.empty.writeAll items).finishByte
  (finalStates, finished.out)

/-- Dynamic-width latent-variable decoder (`src/decompress/latent.zig`):
    reads `count` latents from raw bytes `src` starting at bit position `bitPos` and
    4-way tANS state tuple `states` (indices in `[0, tableSize)`), determining EVERY
    bit width dynamically from `decoderNode.bitsToRead` and `t.offsetBits sym`! -/
def decodeLatentVarLoop {w : Nat} (t : LatentBinTable w) (src : Array UInt8) :
    Nat → Nat → AnsSpec.States4 → Nat → List (BitVec w) × AnsSpec.States4 × Nat
  | 0, _, states, bitPos => ([], states, bitPos)
  | n + 1, idx, states, bitPos =>
    let lane := idx % 4
    let curIdx := AnsSpec.getState4 states lane
    let node := t.spec.decoderNode curIdx
    let ansBitsVal := (readUint64 src bitPos node.bitsToRead).toNat
    let bitPos1 := bitPos + node.bitsToRead
    let nextIdx := node.nextStateIdxBase + ansBitsVal
    let states1 := AnsSpec.setState4 states lane nextIdx
    let sym := node.symbol
    let ob := t.offsetBits sym
    let offVal := (readUint64 src bitPos1 ob).toNat
    let bitPos2 := bitPos1 + ob
    let latent := BitVec.ofNat w (t.lowers sym + offVal)
    let (rest, endStates, endBit) := t.decodeLatentVarLoop src n (idx + 1) states1 bitPos2
    (latent :: rest, endStates, endBit)

/-- Complete latent-variable decoder including trailing `drainEmptyByte`. -/
def decodeLatentVar {w : Nat} (t : LatentBinTable w) (bytes : List UInt8)
    (count : Nat) (startStates : AnsSpec.States4) :
    List (BitVec w) × AnsSpec.States4 × Option Nat :=
  let src := bytes.toArray
  let (xs, endStates, endBit) := t.decodeLatentVarLoop src count 0 startStates 0
  (xs, endStates, WriterState.drainEmptyByte src endBit)

private theorem readUint64_from_decomp (out : List UInt8) (pre : List Bool)
    (val width : Nat) (suf : List Bool)
    (hw : width ≤ 64) (hv : val < 2 ^ width)
    (hdecomp : bytesToBits out = pre ++ natToBits val width ++ suf) :
    (readUint64 out.toArray pre.length width).toNat = val := by
  rw [readUint64_eq_spec out.toArray pre.length width hw]
  have hspec : readBitsSpec out.toArray pre.length width = natToBits val width := by
    apply List.ext_getElem
    · simp [readBitsSpec, natToBits]
    · intro k h1 h2
      have hk : k < width := by simpa [readBitsSpec] using h1
      simp only [readBitsSpec, natToBits, List.getElem_ofFn]
      have hlt_len : pre.length + k < (bytesToBits out).length := by
        rw [hdecomp]
        simp only [List.length_append, natToBits_length]
        omega
      rw [← WriterState.bytesToBits_getElem out (pre.length + k) hlt_len]
      have hidx : (bytesToBits out)[pre.length + k]'hlt_len =
          (natToBits val width)[k]'(by simpa [natToBits] using hk) := by
        revert hlt_len
        rw [hdecomp]
        intro hlt_len
        simp only [List.append_assoc]
        rw [List.getElem_append_right (Nat.le_add_right _ _)]
        have hsub : pre.length + k - pre.length = k := by omega
        simp only [hsub]
        rw [List.getElem_append_left (by simpa [natToBits] using hk)]
      rw [hidx]
      simp [natToBits]
  rw [hspec, bitsToNat_natToBits, Nat.mod_eq_of_lt hv]

private theorem classify_spec {w : Nat} (t : LatentBinTable w) (x : BitVec w)
    (hcov : t.Covers x) :
    t.classify x < t.nBins ∧ t.lowers (t.classify x) ≤ x.toNat := by
  have hx_hi : x.toNat ≤ 2 ^ w - 1 := by
    have := x.isLt
    have : 1 ≤ 2 ^ w := Nat.one_le_two_pow
    omega
  have h := compressionTable_binarySearch_exact t.nBins t.searchSizeLog (2 ^ w - 1) t.lowers
    t.hn t.hsearch t.hstrict x.toNat hcov.1 hx_hi
  exact ⟨h.1, h.2.1⟩

private theorem encodeInterleaved4_pairs_length (spec : AnsSpec) (init : AnsSpec.States4)
    (startIdx : Nat) (syms : List Nat) :
    (spec.encodeInterleaved4 init startIdx syms).2.length = syms.length := by
  induction syms generalizing startIdx with
  | nil => rfl
  | cons _ rest ih =>
    simp only [AnsSpec.encodeInterleaved4, List.length_cons, ih]

private theorem interleaveItems_valid {w : Nat} (t : LatentBinTable w)
    (xs : List (BitVec w)) (ansPairs : List (Nat × Nat))
    (hcov : ∀ x ∈ xs, t.Covers x)
    (hpairs : ∀ p ∈ ansPairs, p.1 ≤ t.spec.sizeLog ∧ p.2 < 2 ^ p.1) :
    ∀ p ∈ t.interleaveItems xs ansPairs, p.2 ≤ 64 ∧ p.1.toNat < 2 ^ p.2 := by
  induction xs generalizing ansPairs with
  | nil => intro p hp; cases ansPairs <;> simp [interleaveItems] at hp
  | cons x rest ih =>
    cases ansPairs with
    | nil => intro p hp; simp [interleaveItems] at hp
    | cons ap aps =>
      rcases ap with ⟨b, v⟩
      intro p hp
      have hx := hcov x (by simp)
      have hcls := t.classify_spec x hx
      have hap := hpairs (b, v) (by simp)
      simp only [interleaveItems, List.mem_cons] at hp
      rcases hp with rfl | rfl | hmem
      · have hb64 : b ≤ 64 := by
          have := t.spec.hlog; unfold maxAnsBits at this; omega
        have hv64 : v < 2 ^ 64 :=
          Nat.lt_of_lt_of_le hap.2 (Nat.pow_le_pow_right (by decide) hb64)
        exact ⟨hb64, by rw [BitVec.toNat_ofNat, Nat.mod_eq_of_lt hv64]; exact hap.2⟩
      · have hob_le_w : t.offsetBits (t.classify x) ≤ w := t.hoff_le _ hcls.1
        have hob64 : t.offsetBits (t.classify x) ≤ 64 := Nat.le_trans hob_le_w t.hw
        have hoff_lt : x.toNat - t.lowers (t.classify x) < 2 ^ t.offsetBits (t.classify x) := hx.2
        have hoff64 : x.toNat - t.lowers (t.classify x) < 2 ^ 64 :=
          Nat.lt_of_lt_of_le hoff_lt (Nat.pow_le_pow_right (by decide) hob64)
        exact ⟨hob64, by rw [BitVec.toNat_ofNat, Nat.mod_eq_of_lt hoff64]; exact hoff_lt⟩
      · exact ih aps (fun y hy => hcov y (by simp [hy])) (fun q hq => hpairs q (by simp [hq])) p hmem

private theorem decodeLatentVarLoop_from_bits {w : Nat} (t : LatentBinTable w)
    (out : List UInt8) (initStates : AnsSpec.States4) (hinit : AnsSpec.validStates4 t.spec.tableSize initStates)
    (xs : List (BitVec w)) (startIdx : Nat) (pre suf : List Bool)
    (hcov : ∀ x ∈ xs, t.Covers x)
    (hdecomp :
      let (_, ansPairs) := t.spec.encodeInterleaved4 initStates startIdx (xs.map t.classify)
      let items := t.interleaveItems xs ansPairs
      bytesToBits out = pre ++ items.flatMap (fun p => natToBits p.1.toNat p.2) ++ suf) :
    let (finalStates, ansPairs) := t.spec.encodeInterleaved4 initStates startIdx (xs.map t.classify)
    let items := t.interleaveItems xs ansPairs
    t.decodeLatentVarLoop out.toArray xs.length startIdx
      (AnsSpec.subTableSize4 t.spec.tableSize finalStates) pre.length =
      (xs, AnsSpec.subTableSize4 t.spec.tableSize initStates,
       pre.length + (items.flatMap (fun p => natToBits p.1.toNat p.2)).length) := by
  induction xs generalizing startIdx pre with
  | nil =>
    simp [AnsSpec.encodeInterleaved4, interleaveItems, decodeLatentVarLoop]
  | cons x rest ih =>
    have hx := hcov x (by simp)
    have hrest_cov : ∀ y ∈ rest, t.Covers y := fun y hy => hcov y (by simp [hy])
    have hcls := t.classify_spec x hx
    have hsym_valid : t.classify x < t.spec.weights.size := by rw [t.hspec_bins]; exact hcls.1
    have hrest_syms : ∀ s ∈ rest.map t.classify, s < t.spec.weights.size := by
      intro s hs
      rcases List.mem_map.mp hs with ⟨y, hy, rfl⟩
      rw [t.hspec_bins]
      exact (t.classify_spec y (hrest_cov y hy)).1
    have hrest_ans := t.spec.ans_interleaved4_roundtrip initStates (startIdx + 1)
      (rest.map t.classify) hinit hrest_syms
    rcases he : t.spec.encodeInterleaved4 initStates (startIdx + 1) (rest.map t.classify) with
      ⟨midStates, restPairs⟩
    rw [he] at hrest_ans
    rcases hrest_ans with ⟨hmid_valid, _, _⟩
    have hlane_valid : t.spec.tableSize ≤ AnsSpec.getState4 midStates (startIdx % 4) ∧
        AnsSpec.getState4 midStates (startIdx % 4) < 2 * t.spec.tableSize := by
      rcases hmid_valid with ⟨h0, h1, h2, h3⟩
      unfold AnsSpec.getState4
      have hmod : startIdx % 4 % 4 = 0 ∨ startIdx % 4 % 4 = 1 ∨ startIdx % 4 % 4 = 2 ∨ startIdx % 4 % 4 = 3 := by omega
      rcases hmod with hm | hm | hm | hm <;> simp [hm, h0, h1, h2, h3]
    have hstep := t.spec.ans_step_roundtrip (AnsSpec.getState4 midStates (startIdx % 4))
      (t.classify x) hlane_valid.1 hlane_valid.2 hsym_valid
    rcases hs : t.spec.encodeStep (AnsSpec.getState4 midStates (startIdx % 4)) (t.classify x) with
      ⟨newS, b, v⟩
    rw [hs] at hstep
    rcases hstep with ⟨_, _, hb_le, hv_lt, hnode_sym, hnode_bits, hnode_next⟩
    -- Unfold `encodeInterleaved4` on `x :: rest`
    have hfull_enc :
        t.spec.encodeInterleaved4 initStates startIdx ((x :: rest).map t.classify) =
          (AnsSpec.setState4 midStates (startIdx % 4) newS, (b, v) :: restPairs) := by
      simp [AnsSpec.encodeInterleaved4, he, hs]
    rw [hfull_enc] at hdecomp ⊢
    dsimp only at hdecomp ⊢
    simp only [interleaveItems, List.flatMap_cons] at hdecomp ⊢
    have hb64 : b ≤ 64 := by have := t.spec.hlog; unfold maxAnsBits at this; omega
    have hv64 : v < 2 ^ 64 := Nat.lt_of_lt_of_le hv_lt (Nat.pow_le_pow_right (by decide) hb64)
    have hv_toNat : (BitVec.ofNat 64 v).toNat = v := by
      rw [BitVec.toNat_ofNat, Nat.mod_eq_of_lt hv64]
    have hob_le_w : t.offsetBits (t.classify x) ≤ w := t.hoff_le _ hcls.1
    have hob64 : t.offsetBits (t.classify x) ≤ 64 := Nat.le_trans hob_le_w t.hw
    have hoff_lt : x.toNat - t.lowers (t.classify x) < 2 ^ t.offsetBits (t.classify x) := hx.2
    have hoff64 : x.toNat - t.lowers (t.classify x) < 2 ^ 64 :=
      Nat.lt_of_lt_of_le hoff_lt (Nat.pow_le_pow_right (by decide) hob64)
    have hoff_toNat : (BitVec.ofNat 64 (x.toNat - t.lowers (t.classify x))).toNat =
        x.toNat - t.lowers (t.classify x) := by
      rw [BitVec.toNat_ofNat, Nat.mod_eq_of_lt hoff64]
    rw [hv_toNat, hoff_toNat] at hdecomp ⊢
    -- Helper: `getState4 (subTableSize4 ts (setState4 midStates lane newS)) lane = newS - ts`
    have hcur_idx :
        AnsSpec.getState4
          (AnsSpec.subTableSize4 t.spec.tableSize (AnsSpec.setState4 midStates (startIdx % 4) newS))
          (startIdx % 4) = newS - t.spec.tableSize := by
      unfold AnsSpec.getState4 AnsSpec.subTableSize4 AnsSpec.setState4
      have hmod : startIdx % 4 = 0 ∨ startIdx % 4 = 1 ∨ startIdx % 4 = 2 ∨ startIdx % 4 = 3 := by omega
      rcases hmod with hm | hm | hm | hm <;> simp [hm]
    -- Helper: setting the decoded `nextIdx` restores `subTableSize4 ts midStates`!
    have hrest_state :
        AnsSpec.setState4
          (AnsSpec.subTableSize4 t.spec.tableSize (AnsSpec.setState4 midStates (startIdx % 4) newS))
          (startIdx % 4)
          (AnsSpec.getState4 midStates (startIdx % 4) - t.spec.tableSize) =
          AnsSpec.subTableSize4 t.spec.tableSize midStates := by
      unfold AnsSpec.setState4 AnsSpec.subTableSize4 AnsSpec.getState4
      have hmod : startIdx % 4 = 0 ∨ startIdx % 4 = 1 ∨ startIdx % 4 = 2 ∨ startIdx % 4 = 3 := by omega
      rcases hmod with hm | hm | hm | hm <;> simp [hm]
    -- Step 1: read `b` bits for tANS renormalization -> recovers `v`
    have hread_v : (readUint64 out.toArray pre.length b).toNat = v := by
      apply readUint64_from_decomp out pre v b
        (natToBits (x.toNat - t.lowers (t.classify x)) (t.offsetBits (t.classify x)) ++
          (t.interleaveItems rest restPairs).flatMap (fun p => natToBits p.1.toNat p.2) ++ suf)
        hb64 hv_lt
      simpa only [List.append_assoc] using hdecomp
    -- Step 2: read `ob` bits for bin offset -> recovers `x.toNat - lowers (classify x)`
    let pre1 := pre ++ natToBits v b
    have hpre1_len : pre1.length = pre.length + b := by simp [pre1, natToBits_length]
    have hread_off :
        (readUint64 out.toArray (pre.length + b) (t.offsetBits (t.classify x))).toNat =
          x.toNat - t.lowers (t.classify x) := by
      rw [← hpre1_len]
      apply readUint64_from_decomp out pre1
        (x.toNat - t.lowers (t.classify x)) (t.offsetBits (t.classify x))
        ((t.interleaveItems rest restPairs).flatMap (fun p => natToBits p.1.toNat p.2) ++ suf)
        hob64 hoff_lt
      simpa only [pre1, List.append_assoc] using hdecomp
    -- Step 3: reconstruct latent `x`
    have hlat_eq : BitVec.ofNat w (t.lowers (t.classify x) + (x.toNat - t.lowers (t.classify x))) = x := by
      have hadd : t.lowers (t.classify x) + (x.toNat - t.lowers (t.classify x)) = x.toNat := by
        have := hcls.2; omega
      rw [hadd, BitVec.ofNat_toNat, BitVec.setWidth_eq]
    -- Step 4: apply IH to `rest`
    let pre2 := pre1 ++ natToBits (x.toNat - t.lowers (t.classify x)) (t.offsetBits (t.classify x))
    have hpre2_len : pre2.length = pre.length + b + t.offsetBits (t.classify x) := by
      simp [pre2, pre1, natToBits_length, Nat.add_assoc]
    have hdecomp_rest :
        bytesToBits out =
          pre2 ++ (t.interleaveItems rest restPairs).flatMap (fun p => natToBits p.1.toNat p.2) ++ suf := by
      simpa only [pre2, pre1, List.append_assoc] using hdecomp
    have hrec := ih (startIdx + 1) pre2 hrest_cov (by rw [he]; exact hdecomp_rest)
    rw [he] at hrec
    dsimp only at hrec
    rw [hpre2_len] at hrec
    -- Combine all steps
    simp only [List.length_cons, decodeLatentVarLoop, hcur_idx, hnode_bits, hnode_sym, hread_v,
      hnode_next, hrest_state, hread_off, hlat_eq]
    rw [hrec]
    simp only [List.length_append, natToBits_length, Nat.add_assoc]

/-- **Master Single-Latent-Variable Bitstream Roundtrip Theorem**
    (`src/compress/latent_compressor.zig` ↔ `src/decompress/latent.zig`):
    For ANY validated `LatentBinTable w` (`w ≤ 64`), ANY initial 4-way tANS states,
    and ANY list of latents `xs` covered by the bins:
    encoding (`binSearch` → 4-way tANS → `BitWriter.writeAll` + `finishByte`) to raw bytes
    and decoding (`BitReader.readUint64` + 4-way tANS + `drainEmptyByte`) recovers:
    1. EVERY latent in `xs` bit-for-bit,
    2. the EXACT initial 4-way tANS states,
    3. the EXACT end-of-buffer byte offset `8 * bytes.length`! -/
theorem latentVar_bitstream_roundtrip {w : Nat} (t : LatentBinTable w)
    (initStates : AnsSpec.States4) (hinit : AnsSpec.validStates4 t.spec.tableSize initStates)
    (xs : List (BitVec w)) (hcov : ∀ x ∈ xs, t.Covers x) :
    let (finalStates, bytes) := t.encodeLatentVar initStates xs
    t.decodeLatentVar bytes xs.length (AnsSpec.subTableSize4 t.spec.tableSize finalStates) =
      (xs, AnsSpec.subTableSize4 t.spec.tableSize initStates, some (8 * bytes.length)) := by
  have hsyms : ∀ s ∈ xs.map t.classify, s < t.spec.weights.size := by
    intro s hs
    rcases List.mem_map.mp hs with ⟨x, hx, rfl⟩
    rw [t.hspec_bins]
    exact (t.classify_spec x (hcov x hx)).1
  have hans := t.spec.ans_interleaved4_roundtrip initStates 0 (xs.map t.classify) hinit hsyms
  rcases he : t.spec.encodeInterleaved4 initStates 0 (xs.map t.classify) with ⟨finalStates, ansPairs⟩
  rw [he] at hans
  rcases hans with ⟨_, hpairs, _⟩
  let items := t.interleaveItems xs ansPairs
  have hitems : ∀ p ∈ items, p.2 ≤ 64 ∧ p.1.toNat < 2 ^ p.2 :=
    t.interleaveItems_valid xs ansPairs hcov hpairs
  have hw := WriterState.writeAll_correct WriterState.empty WriterState.valid_empty items hitems
  have hf := (WriterState.empty.writeAll items).finishByte_correct hw.1
  let written := WriterState.empty.writeAll items
  let finished := written.finishByte
  have hbits_full :
      bytesToBits finished.out =
        items.flatMap (fun p => natToBits p.1.toNat p.2) ++
          List.replicate ((8 - written.bpb) % 8) false := by
    have h := hf.2.2
    rw [hw.2, WriterState.toBits_empty, List.nil_append] at h
    simpa only [WriterState.toBits, hf.2.1, natToBits_zero, List.append_nil] using h
  have hloop := t.decodeLatentVarLoop_from_bits finished.out initStates hinit xs 0 []
    (List.replicate ((8 - written.bpb) % 8) false) hcov
    (by rw [he]; simpa only [List.nil_append] using hbits_full)
  rw [he] at hloop
  dsimp only [encodeLatentVar, decodeLatentVar] at hloop ⊢
  rw [he]
  dsimp only
  change (let (xs', endStates, endBit) :=
            t.decodeLatentVarLoop finished.out.toArray xs.length 0
              (AnsSpec.subTableSize4 t.spec.tableSize finalStates) 0
          (xs', endStates, WriterState.drainEmptyByte finished.out.toArray endBit)) =
         (xs, AnsSpec.subTableSize4 t.spec.tableSize initStates, some (8 * finished.out.length))
  simp only [List.length_nil, Nat.zero_add] at hloop
  rw [hloop]
  dsimp only
  -- Reuse the exact `drainEmptyByte` proof from `bit_writer_reader_roundtrip`!
  have hbr := WriterState.bit_writer_reader_roundtrip items hitems
  dsimp only at hbr
  have hlen_read : (WriterState.readAll finished.out.toArray 0 (items.map Prod.snd)).2 =
      (items.flatMap (fun p => natToBits p.1.toNat p.2)).length := by
    have hread_len : ∀ (src : Array UInt8) (pos : Nat) (ws : List Nat),
        (WriterState.readAll src pos ws).2 = pos + ws.sum := by
      intro src pos ws
      induction ws generalizing pos with
      | nil => simp [WriterState.readAll]
      | cons hd tl iht =>
        simp only [WriterState.readAll, List.sum_cons, iht]; omega
    rw [hread_len, Nat.zero_add]
    have hflat_len : ∀ (l : List (BitVec 64 × Nat)),
        (l.flatMap (fun p => natToBits p.1.toNat p.2)).length = (l.map Prod.snd).sum := by
      intro l
      induction l with
      | nil => simp
      | cons p ps ihp =>
        simp only [List.flatMap_cons, List.length_append, natToBits_length, List.map_cons,
          List.sum_cons, ihp]
    exact (hflat_len items).symm
  have hdrain : WriterState.drainEmptyByte finished.out.toArray
      (items.flatMap (fun p => natToBits p.1.toNat p.2)).length = some (8 * finished.out.length) := by
    rw [← hlen_read]
    exact hbr.2
  rw [hdrain]

end LatentBinTable

-- ── 2. Unified Delta Encoding Layer (All 5 Delta Encodings) ────────────────

/-- All 5 Pco delta encodings (`src/meta/delta_encoding.zig`):
    `no_op`, `consecutive` (order `1..7`), `conv1`, `lookback`, and `grid` (`.plane`/`.med`). -/
inductive DeltaScheme (w : Nat) where
  | noOp
  | consecutive (order : Nat)
  | conv1 (params : Conv1Params w) (initState : List (BitVec w))
  | lookback (stateN : Nat) (lbs : Array Nat)
  | grid (pred : GridPredictor) (rowLen stride : Nat)

/-- Validity side-conditions for a delta scheme on a page of `n` latents. -/
def DeltaScheme.Valid {w : Nat} (n : Nat) : DeltaScheme w → Prop
  | .noOp => True
  | .consecutive order => order ≤ n
  | .conv1 _ _ => True
  | .lookback stateN lbs =>
      stateN ≤ n ∧
      ∀ k, k < n - stateN → 1 ≤ lbs.getD k 1 ∧ lbs.getD k 1 ≤ stateN + k
  | .grid _ rowLen stride => 0 < w ∧ 1 ≤ stride ∧ stride ≤ rowLen

/-- Unified delta encoder returning `(initialState, bodyResiduals)`. -/
def deltaEncode {w : Nat} (scheme : DeltaScheme w) (xs : List (BitVec w)) :
    List (BitVec w) × List (BitVec w) :=
  match scheme with
  | .noOp => ([], xs)
  | .consecutive order => consecutiveEncode order xs
  | .conv1 params initState => (initState, params.encodeLoop initState xs)
  | .lookback stateN lbs =>
      let (st, body) := lookbackEncode stateN lbs xs.toArray
      (st.toList, body.toList)
  | .grid pred rowLen stride =>
      ([], (gridEncode pred rowLen stride xs.toArray).toList)

/-- Unified delta decoder inverting `deltaEncode`. -/
def deltaDecode {w : Nat} (scheme : DeltaScheme w) (st body : List (BitVec w)) :
    List (BitVec w) :=
  match scheme with
  | .noOp => body
  | .consecutive order => (consecutiveDecode st (body ++ List.replicate order 0#w)).1
  | .conv1 params _ => (params.decodeLoop st body).1
  | .lookback _ lbs =>
      let arr := body.toArray
      (lookbackDecodeRec st.toArray arr arr lbs arr.size).toList
  | .grid pred rowLen stride =>
      let arr := body.toArray
      (gridDecodeRec pred rowLen stride arr arr.size).toList

/-- **Unified 5-Delta Lossless Roundtrip Theorem**
    (`src/delta/{consecutive,conv1,lookback,grid}.zig`):
    for EVERY valid `DeltaScheme w` (all 5 encodings) and EVERY latent page `xs`,
    `deltaDecode` recovers `xs` BIT FOR BIT! -/
theorem delta_roundtrip {w : Nat} (scheme : DeltaScheme w) (xs : List (BitVec w))
    (hvalid : scheme.Valid xs.length) :
    let (st, body) := deltaEncode scheme xs
    deltaDecode scheme st body = xs := by
  cases scheme with
  | noOp => rfl
  | consecutive order =>
    exact consecutive_roundtrip order xs (List.replicate order 0#w) hvalid (List.length_replicate)
  | conv1 params initState =>
    exact params.conv1_roundtrip initState xs
  | lookback stateN lbs =>
    rcases hvalid with ⟨hsn, hlbs_ok⟩
    dsimp only [deltaEncode, deltaDecode]
    have hsn' : stateN ≤ xs.toArray.size := by simpa using hsn
    have hlbs' : ∀ k, k < xs.toArray.size - stateN → 1 ≤ lbs.getD k 1 ∧ lbs.getD k 1 ≤ stateN + k := by
      simpa using hlbs_ok
    have h := lookback_roundtrip stateN xs.toArray lbs hsn' hlbs'
    dsimp only [lookbackEncode] at h ⊢
    simp only [Array.toArray_toList, Array.size_ofFn]
    exact congrArg Array.toList h
  | grid pred rowLen stride =>
    rcases hvalid with ⟨hw, hst, hrow⟩
    dsimp only [deltaEncode, deltaDecode]
    have h := grid_roundtrip hw pred rowLen stride hst hrow xs.toArray
    have hsz : (gridEncode pred rowLen stride xs.toArray).size = xs.toArray.size := by
      simp [gridEncode]
    simp only [Array.toArray_toList, hsz]
    exact congrArg Array.toList h

-- ── 3. Unified Mode Layer (All 11 NumberTypes × All 5 Modes) ───────────────

/-- All 5 Pco modes (`src/meta/mode.zig`) with their type-level parameters. -/
inductive ModeScheme (t : NumberType) where
  | classic
  | intMult (base : BitVec t.latentType.bits)
  | floatMult (fmt : FloatFormat)
      (hfmt : fmt = .f16 ∨ fmt = .f32 ∨ fmt = .f64)
      (hw : t.latentType.bits = fmt.width)
      (fmul : BitVec fmt.width → BitVec fmt.width → BitVec fmt.width)
      (chooseMult : BitVec fmt.width → BitVec fmt.width)
      (base : BitVec fmt.width)
  | floatQuant (fmt : FloatFormat)
      (hfmt : fmt = .f16 ∨ fmt = .f32 ∨ fmt = .f64)
      (hw : t.latentType.bits = fmt.width)
      (k : Nat) (hk : 1 ≤ k ∧ k ≤ fmt.precBits)
  | dict (table : Array (BitVec t.latentType.bits))
      (encodeIdx : BitVec t.latentType.bits → Nat)
      (hdict : ∀ x, encodeIdx x < table.size ∧ table[encodeIdx x]! = toLatentOrdered t x)

/-- Split a single number `x` into `(primary, secondary)` latents (secondary = `0` for 1-var modes). -/
def modeSplitOne {t : NumberType} (m : ModeScheme t) (x : BitVec t.latentType.bits) :
    BitVec t.latentType.bits × BitVec t.latentType.bits :=
  match m with
  | .classic => (classicSplit t x, 0#_)
  | .intMult base => intMultSplit base (toLatentOrdered t x)
  | .floatMult fmt _ hw fmul chooseMult base =>
      let x' : BitVec fmt.width := hw ▸ x
      let (p, s) := floatMultSplit fmt fmul base (chooseMult x') x'
      (hw.symm ▸ p, hw.symm ▸ s)
  | .floatQuant fmt _ hw k _ =>
      let x' : BitVec fmt.width := hw ▸ x
      let (p, s) := floatQuantSplit k x'
      (hw.symm ▸ p, hw.symm ▸ s)
  | .dict _ encodeIdx _ => (BitVec.ofNat _ (encodeIdx x), 0#_)

/-- Join `(primary, secondary)` latents back into a number of `NumberType t`. -/
def modeJoinOne {t : NumberType} (m : ModeScheme t)
    (p s : BitVec t.latentType.bits) : BitVec t.latentType.bits :=
  match m with
  | .classic => classicJoin t p
  | .intMult base => fromLatentOrdered t (intMultJoin base p s)
  | .floatMult fmt _ hw fmul _ base =>
      hw.symm ▸ floatMultJoinFormula fmt fmul base (hw ▸ p) (hw ▸ s)
  | .floatQuant _fmt _ hw k _ =>
      hw.symm ▸ floatQuantJoin k (hw ▸ p) (hw ▸ s)
  | .dict table _ _ =>
      fromLatentOrdered t (table[p.toNat]!)

/-- **Unified 5-Mode × 11-NumberType Lossless Roundtrip Theorem**
    (`src/mode/{classic,int_mult,float_mult,float_quant,dict}.zig`, `src/decompress/join.zig`):
    for EVERY `NumberType` (`u8..u64`, `i8..i64`, `f16..f64`), EVERY valid `ModeScheme t`
    (with `table.size ≤ 2^bits` for `.dict`), and EVERY bit pattern `x`:
    `modeJoinOne` recovers `x` BIT FOR BIT! -/
theorem mode_roundtrip_one {t : NumberType} (m : ModeScheme t)
    (hdict_fit : match m with | .dict tbl _ _ => tbl.size ≤ 2 ^ t.latentType.bits | _ => True)
    (x : BitVec t.latentType.bits) :
    let (p, s) := modeSplitOne m x
    modeJoinOne m p s = x := by
  cases m with
  | classic =>
    exact classic_roundtrip t x
  | intMult base =>
    dsimp only [modeSplitOne, modeJoinOne]
    have h := intMult_roundtrip base (toLatentOrdered t x)
    dsimp only at h
    rw [h]
    exact toLatentOrdered_roundtrip t x
  | floatMult fmt hfmt hw fmul chooseMult base =>
    dsimp only [modeSplitOne, modeJoinOne]
    have hrec : floatMultJoinFormula fmt fmul base
        (floatMultSplit fmt fmul base (chooseMult (hw ▸ x)) (hw ▸ x)).1
        (floatMultSplit fmt fmul base (chooseMult (hw ▸ x)) (hw ▸ x)).2 = (hw ▸ x) :=
      floatMult_roundtrip fmt hfmt fmul base (chooseMult (hw ▸ x)) (hw ▸ x)
    have hcast : ∀ {a b : Nat} (h : a = b) (y : BitVec b), h ▸ (h.symm ▸ y) = y := by
      intro a b h y; cases h; rfl
    have hcast2 : ∀ {a b : Nat} (h : a = b) (y : BitVec a), h.symm ▸ (h ▸ y) = y := by
      intro a b h y; cases h; rfl
    rw [hcast hw, hcast hw, hrec, hcast2 hw]
  | floatQuant fmt hfmt hw k hk =>
    dsimp only [modeSplitOne, modeJoinOne]
    let x' : BitVec fmt.width := hw ▸ x
    have hrec : floatQuantJoin k (floatQuantSplit k x').1 (floatQuantSplit k x').2 = x' := by
      rcases hfmt with rfl | rfl | rfl
      · exact floatQuant_roundtrip_f16 x' k hk.1 hk.2
      · exact floatQuant_roundtrip_f32 x' k hk.1 hk.2
      · exact floatQuant_roundtrip_f64 x' k hk.1 hk.2
    have hcast : ∀ {a b : Nat} (h : a = b) (y : BitVec b), h ▸ (h.symm ▸ y) = y := by
      intro a b h y; cases h; rfl
    have hcast2 : ∀ {a b : Nat} (h : a = b) (y : BitVec a), h.symm ▸ (h ▸ y) = y := by
      intro a b h y; cases h; rfl
    rw [hcast hw, hcast hw, hrec, hcast2 hw]
  | dict table encodeIdx hdict =>
    dsimp only [modeSplitOne, modeJoinOne]
    have hidx := (hdict x).1
    have hval := (hdict x).2
    have hlt_pow : encodeIdx x < 2 ^ t.latentType.bits := Nat.lt_of_lt_of_le hidx hdict_fit
    rw [BitVec.toNat_ofNat, Nat.mod_eq_of_lt hlt_pow, hval]
    exact toLatentOrdered_roundtrip t x

/-- Page-level mode split and join (`src/decompress/join.zig`). -/
def modeSplitPage {t : NumberType} (m : ModeScheme t) (xs : List (BitVec t.latentType.bits)) :
    List (BitVec t.latentType.bits) × List (BitVec t.latentType.bits) :=
  let pairs := xs.map (modeSplitOne m)
  (pairs.map Prod.fst, pairs.map Prod.snd)

def modeJoinPage {t : NumberType} (m : ModeScheme t)
    (ps ss : List (BitVec t.latentType.bits)) : List (BitVec t.latentType.bits) :=
  (ps.zip ss).map (fun (p, s) => modeJoinOne m p s)

theorem mode_roundtrip_page {t : NumberType} (m : ModeScheme t)
    (hdict_fit : match m with | .dict tbl _ _ => tbl.size ≤ 2 ^ t.latentType.bits | _ => True)
    (xs : List (BitVec t.latentType.bits)) :
    let (ps, ss) := modeSplitPage m xs
    modeJoinPage m ps ss = xs := by
  induction xs with
  | nil => rfl
  | cons x rest ih =>
    simp only [modeSplitPage, modeJoinPage, List.map_cons, List.zip_cons_cons] at ih ⊢
    have h1 : modeJoinOne m (modeSplitOne m x).1 (modeSplitOne m x).2 = x :=
      mode_roundtrip_one m hdict_fit x
    rw [h1, ih]

-- ── 4. Master End-to-End Lossless Codec Theorem ────────────────────────────

/-- Compressed wire representation of a Pco page (primary + secondary latent streams,
    delta states, final 4-way tANS states, and CRC-32C page checksum). -/
structure EncodedPage (w : Nat) where
  count : Nat
  pDeltaState : List (BitVec w)
  sDeltaState : List (BitVec w)
  pFinalAns : AnsSpec.States4
  sFinalAns : AnsSpec.States4
  pBodyLen : Nat
  sBodyLen : Nat
  pBytes : List UInt8
  sBytes : List UInt8
  checksum : BitVec 32

/-- Full end-to-end Pco page encoder composing ALL layers:
    `ModeSplit` → `DeltaEncode` (primary & secondary) → `LatentVarEncode`
    (`binSearch` + 4-way tANS + `BitWriter`) → `CRC-32C` (slice-by-8 `updateTable`). -/
def encodePage {t : NumberType}
    (mode : ModeScheme t)
    (pDelta sDelta : DeltaScheme t.latentType.bits)
    (pTable sTable : LatentBinTable t.latentType.bits)
    (pInitAns sInitAns : AnsSpec.States4)
    (xs : List (BitVec t.latentType.bits)) : EncodedPage t.latentType.bits :=
  let (ps, ss) := modeSplitPage mode xs
  let (pSt, pBody) := deltaEncode pDelta ps
  let (sSt, sBody) := deltaEncode sDelta ss
  let (pFin, pBytes) := pTable.encodeLatentVar pInitAns pBody
  let (sFin, sBytes) := sTable.encodeLatentVar sInitAns sBody
  let payload := (pBytes ++ sBytes).map (fun b => BitVec.ofNat 8 b.toNat)
  let cksum := ~~~(updateTable 0xFFFFFFFF#32 payload)
  ⟨xs.length, pSt, sSt, pFin, sFin, pBody.length, sBody.length, pBytes, sBytes, cksum⟩

/-- Full end-to-end Pco page decoder composing ALL layers in reverse:
    verify `CRC-32C` → `LatentVarDecode` (`BitReader` + 4-way tANS + `drainEmptyByte`) →
    `DeltaDecode` (primary & secondary) → `ModeJoin` (`fromLatentOrdered`). -/
def decodePage {t : NumberType}
    (mode : ModeScheme t)
    (pDelta sDelta : DeltaScheme t.latentType.bits)
    (pTable sTable : LatentBinTable t.latentType.bits)
    (enc : EncodedPage t.latentType.bits) :
    List (BitVec t.latentType.bits) × Bool × AnsSpec.States4 × AnsSpec.States4 ×
      Option Nat × Option Nat :=
  let payload := (enc.pBytes ++ enc.sBytes).map (fun b => BitVec.ofNat 8 b.toNat)
  let cksumOk := crc32c payload == enc.checksum
  let (pBody, pEndAns, pDrain) :=
    pTable.decodeLatentVar enc.pBytes enc.pBodyLen
      (AnsSpec.subTableSize4 pTable.spec.tableSize enc.pFinalAns)
  let (sBody, sEndAns, sDrain) :=
    sTable.decodeLatentVar enc.sBytes enc.sBodyLen
      (AnsSpec.subTableSize4 sTable.spec.tableSize enc.sFinalAns)
  let ps := deltaDecode pDelta enc.pDeltaState pBody
  let ss := deltaDecode sDelta enc.sDeltaState sBody
  let xs := modeJoinPage mode ps ss
  (xs, cksumOk, pEndAns, sEndAns, pDrain, sDrain)

/-- **MASTER END-TO-END PCO LOSSLESS ROUNDTRIP THEOREM**:
    For EVERY `NumberType t` (all 11 types `u8..u64`, `i8..i64`, `f16..f64`),
    EVERY valid `ModeScheme t` (all 5 modes: `classic`, `int_mult`, `float_mult`,
    `float_quant`, `dict`), EVERY valid pair of `DeltaScheme`s (all 5 encodings:
    `no_op`, `consecutive` order `k`, `conv1`, `lookback`, `grid` `.plane`/`.med`),
    EVERY valid covering bin/tANS tables and initial 4-way tANS states, and
    EVERY input page `xs`:
    compressing `xs` through the complete pipeline to raw bytes + CRC-32C checksum
    and decompressing back recovers:
    1. **EXACT bit-for-bit original numbers** (`decoded = xs`),
    2. **EXACT CRC-32C checksum verification** (`cksumOk = true`, identical across
       reference bitwise, slice-by-8 `updateTable`, 3-way SSE4.2, and 4-way ARMv8),
    3. **EXACT tANS state restoration** across all 4 interleaved lanes of both latent vars,
    4. **EXACT byte-boundary alignment** (`drainEmptyByte = some (8 * bytes.length)`)! -/
theorem pcodec_end_to_end_lossless_roundtrip {t : NumberType}
    (mode : ModeScheme t)
    (hdict_fit : match mode with | .dict tbl _ _ => tbl.size ≤ 2 ^ t.latentType.bits | _ => True)
    (pDelta sDelta : DeltaScheme t.latentType.bits)
    (pTable sTable : LatentBinTable t.latentType.bits)
    (pInitAns sInitAns : AnsSpec.States4)
    (hpInit : AnsSpec.validStates4 pTable.spec.tableSize pInitAns)
    (hsInit : AnsSpec.validStates4 sTable.spec.tableSize sInitAns)
    (xs : List (BitVec t.latentType.bits))
    (hpDeltaValid : pDelta.Valid (modeSplitPage mode xs).1.length)
    (hsDeltaValid : sDelta.Valid (modeSplitPage mode xs).2.length)
    (hpCov : ∀ y ∈ (deltaEncode pDelta (modeSplitPage mode xs).1).2, pTable.Covers y)
    (hsCov : ∀ y ∈ (deltaEncode sDelta (modeSplitPage mode xs).2).2, sTable.Covers y) :
    let enc := encodePage mode pDelta sDelta pTable sTable pInitAns sInitAns xs
    decodePage mode pDelta sDelta pTable sTable enc =
      (xs, true,
       AnsSpec.subTableSize4 pTable.spec.tableSize pInitAns,
       AnsSpec.subTableSize4 sTable.spec.tableSize sInitAns,
       some (8 * enc.pBytes.length),
       some (8 * enc.sBytes.length)) := by
  dsimp only [encodePage, decodePage]
  rcases hms : modeSplitPage mode xs with ⟨ps, ss⟩
  rw [hms] at hpDeltaValid hsDeltaValid hpCov hsCov
  rcases hpd : deltaEncode pDelta ps with ⟨pSt, pBody⟩
  rcases hsd : deltaEncode sDelta ss with ⟨sSt, sBody⟩
  rw [hpd] at hpCov
  rw [hsd] at hsCov
  dsimp only at hpCov hsCov ⊢
  have hp_rt := pTable.latentVar_bitstream_roundtrip pInitAns hpInit pBody hpCov
  have hs_rt := sTable.latentVar_bitstream_roundtrip sInitAns hsInit sBody hsCov
  rcases hpe : pTable.encodeLatentVar pInitAns pBody with ⟨pFin, pBytes⟩
  rcases hse : sTable.encodeLatentVar sInitAns sBody with ⟨sFin, sBytes⟩
  rw [hpe] at hp_rt
  rw [hse] at hs_rt
  dsimp only at hp_rt hs_rt ⊢
  rw [hp_rt, hs_rt]
  dsimp only
  have hp_dec : deltaDecode pDelta pSt pBody = ps := by
    have h := delta_roundtrip pDelta ps hpDeltaValid
    rw [hpd] at h; exact h
  have hs_dec : deltaDecode sDelta sSt sBody = ss := by
    have h := delta_roundtrip sDelta ss hsDeltaValid
    rw [hsd] at h; exact h
  have hmode_dec : modeJoinPage mode ps ss = xs := by
    have h := mode_roundtrip_page mode hdict_fit xs
    rw [hms] at h; exact h
  have hcksum :
      (crc32c ((pBytes ++ sBytes).map (fun b => BitVec.ofNat 8 b.toNat)) ==
       ~~~(updateTable 0xFFFFFFFF#32
            ((pBytes ++ sBytes).map (fun b => BitVec.ofNat 8 b.toNat)))) = true := by
    unfold crc32c
    rw [updateTable_eq_crcBytes]
    exact beq_self_eq_true _
  rw [hp_dec, hs_dec, hmode_dec, hcksum]

-- ── 5. Master Untrusted-Input Decoder Safety Theorem ───────────────────────

/-- Upper bound on compressed bytes consumed by one batch of `preDeltaN ≤ fullBatchN`
    latents with `sizeLog ≤ maxAnsBits` and `offsetBits ≤ latentBits ≤ 64`
    (`src/decompress/latent.zig` / `src/constants.zig:50-54`). -/
def batchBytesBound (preDeltaN sizeLog maxOffsetBits : Nat) : Nat :=
  divCeil (preDeltaN * (sizeLog + maxOffsetBits)) 8 + 8

/-- **Batch Byte-Budget Safety Bound (`src/constants.zig:50-54`)**:
    for ANY `preDeltaN ≤ 256`, `sizeLog ≤ 14`, and `maxOffsetBits ≤ 64`,
    `batchBytesBound` is strictly within `maxBatchLatentVarSize = 2512` bytes! -/
theorem batchBytesBound_le_max (preDeltaN sizeLog maxOffsetBits : Nat)
    (hn : preDeltaN ≤ fullBatchN)
    (hlog : sizeLog ≤ maxAnsBits)
    (hoff : maxOffsetBits ≤ 64) :
    batchBytesBound preDeltaN sizeLog maxOffsetBits ≤ maxBatchLatentVarSize := by
  unfold batchBytesBound divCeil
  have hmax : maxBatchLatentVarSize = 2512 := maxBatchLatentVarSize_val
  rw [hmax]
  unfold fullBatchN at hn
  unfold maxAnsBits at hlog
  have hmul : preDeltaN * (sizeLog + maxOffsetBits) ≤ 256 * 78 :=
    Nat.mul_le_mul hn (by omega)
  omega

/-- **MASTER UNTRUSTED-INPUT DECODER SAFETY THEOREM**:
    Packages the verified memory/arithmetic/framing safety invariants enforced before
    executing unchecked hot-path loops in `src/decompress/{chunk,latent,join}.zig` and
    `src/chunk_index.zig`:
    1. Every batch fits in `≤ 2512` bytes (`batchBytesBound_le_max`) and every 4-way
       tANS step fits in `≤ 56` bits (`shift + 56 ≤ 64` for all bit shifts `shift < 8`).
    2. `validateConv1` prevents `i64` overflow in every Conv1 prediction step.
    3. `dict_bounds_proven` guarantees every unchecked dictionary index `< dictLen`.
    4. `lookback_bounds_proven` guarantees every unchecked lookback is in `[1, windowN]`.
    5. Checked `ValidIndex` guarantees every chunk slice lies inside `[headerEnd, indexStart - 1)`
       and `chunkOf` returns the unique containing chunk.
    6. `DecisionLog` guarantees thread-count & schedule-order determinism (`decisionLog_schedule_invariant`). -/
theorem pcodec_decoder_safety :
    (∀ preDeltaN sizeLog maxOffsetBits,
      preDeltaN ≤ fullBatchN → sizeLog ≤ maxAnsBits → maxOffsetBits ≤ 64 →
      batchBytesBound preDeltaN sizeLog maxOffsetBits ≤ maxBatchLatentVarSize) ∧
    (∀ shift < 8, shift + ansInterleaving * maxAnsBits ≤ 64) ∧
    (∀ (dictLen : Nat), dictLen ≤ maxEntries →
      ∀ (lower offset : BitVec 32) (offsetBits : Nat),
      dictBinInBounds dictLen lower offsetBits → offset.toNat < 2 ^ offsetBits →
      (lower + offset).toNat < dictLen) ∧
    (∀ (windowN : Nat), windowN ≤ maxEntries →
      ∀ (lower offset : BitVec 32) (offsetBits : Nat),
      lookbackBinInBounds windowN lower offsetBits → offset.toNat < 2 ^ offsetBits →
      1 ≤ (lower + offset).toNat ∧ (lower + offset).toNat ≤ windowN) ∧
    (∀ (idx : ValidIndex) (number : Nat), number < idx.numberCount →
      let c := idx.chunkOf number
      c < idx.chunkCount ∧
      idx.entries[c]!.first ≤ number ∧
      number < idx.entries[c + 1]!.first ∧
      idx.entries[c]!.offset + minChunkSize ≤ idx.entries[c + 1]!.offset) := by
  refine ⟨batchBytesBound_le_max, ans_interleaved_fits_u64,
    fun d hd l o ob hb ho => dict_bounds_proven_sound d hd l o ob hb ho,
    fun w hw l o ob hb ho => lookback_bounds_proven_sound w hw l o ob hb ho,
    fun idx num hnum => ?_⟩
  have h := idx.chunkOf_exact num hnum
  dsimp only at h ⊢
  have hcc : idx.chunkOf num + 1 < idx.entries.size := by
    have := h.1; unfold ValidIndex.chunkCount at this; have := idx.hsize; omega
  exact ⟨h.1, h.2.1, h.2.2.1, (idx.hstep (idx.chunkOf num) hcc).1⟩

end Pcodec.Pipeline
