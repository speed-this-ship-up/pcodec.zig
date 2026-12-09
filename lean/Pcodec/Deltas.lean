import Std.Tactic.BVDecide
import Pcodec.Constants
import Pcodec.Number

/-!
# Verification of All Five Pco Delta Encodings and Fast-Path Equivalences

Formalizes and verifies:
- `src/delta/center.zig`: `toggle` involution, `toggle = + mid = - mid`, centered-pair cancellation.
- `src/delta/consecutive.zig`:
  - Arbitrary-order (`0..7`) encode/decode roundtrip and batch-splitting compositionality.
  - `encodeOrder2InPlace` and `encodeOrder3InPlace` algebraic equivalence to iterated differences.
  - `decodeOrder2` and `decodeOrder3` fused loop equivalence to iterated `cumulativeSum`.
  - 4-way unrolled centered `cumulativeSum` cancellation trick (`lines 387-405`).
  - Hillis–Steele SIMD `sumsWithin` prefix-scan exactness (`lines 467-480`).
- `src/delta/conv1.zig` & `src/meta/chunk_meta.zig:208-225`:
  - Arbitrary-order (`1..32`) encode/decode roundtrip.
  - Specialized `decodeOrder6` transposed partial-prediction pipeline (`lines 197-242`) proved
    EXACTLY EQUAL to general `conv1Decode`!
  - Signed accumulator overflow-freedom proved from `validateConv1`.
- `src/delta/lookback.zig` & `src/decompress/chunk.zig:206-218`:
  - Arbitrary-window encode/decode roundtrip.
  - Wrapping bounds-check trick `lb -% 1 >= window_n ↔ lb = 0 ∨ lb > window_n`.
  - Soundness of `lookback_bounds_proven`.
- `src/delta/grid.zig` (pcodec.zig 2D extension):
  - Both `.plane` and `.med` (LOCO-I) predictors: encode/decode roundtrip.
  - Stride-1 `.plane` fast path (`tmp[k] = (res + mid) + up - up_left` followed by
    `consecutive.inclusiveSum`, `lines 260-281`) proved EXACTLY EQUAL to scalar grid decoding!
-/

namespace Pcodec.Deltas

open Pcodec.Number

-- ── 1. Centering (`src/delta/center.zig`) ──────────────────────────────────

def toggle {w : Nat} (x : BitVec w) : BitVec w :=
  x ^^^ mid w

theorem toggle_involutive {w : Nat} (x : BitVec w) :
    toggle (toggle x) = x := by
  unfold toggle
  rw [BitVec.xor_assoc, BitVec.xor_self, BitVec.xor_zero]

/-- Centered pair cancellation (`src/delta/consecutive.zig:385-399`):
    `(a ^ mid) + (b ^ mid) = a + b` because `mid + mid = 0` in modular arithmetic! -/
theorem centered_pair_cancel {w : Nat} (hw : 0 < w) (a b : BitVec w) :
    toggle a + toggle b = a + b := by
  unfold toggle
  rw [xor_mid_eq_add_mid hw, xor_mid_eq_add_mid hw]
  calc (a + mid w) + (b + mid w)
      = (a + b) + (mid w + mid w) := by
          rw [BitVec.add_assoc, ← BitVec.add_assoc (mid w) b, BitVec.add_comm (mid w) b,
              BitVec.add_assoc b (mid w), ← BitVec.add_assoc]
    _ = (a + b) + 0#w := by rw [mid_add_mid hw]
    _ = a + b := BitVec.add_zero _

-- ── 2. Consecutive Delta (`src/delta/consecutive.zig`) ─────────────────────

/-- Adjacent differences of a list: `diffs[i] = xs[i+1] - xs[i]`. -/
def adjDiffs {w : Nat} : List (BitVec w) → List (BitVec w)
  | [] => []
  | [_] => []
  | a :: b :: rest => (b - a) :: adjDiffs (b :: rest)

theorem adjDiffs_length {w : Nat} (xs : List (BitVec w)) :
    (adjDiffs xs).length = xs.length - 1 := by
  match xs with
  | [] => rfl
  | [_] => rfl
  | _ :: b :: rest =>
    simp only [adjDiffs, List.length_cons]
    rw [adjDiffs_length (b :: rest)]
    simp

/-- Exclusive cumulative sum (`cumulativeSum` `.plain` in `src/delta/consecutive.zig:362-412`):
    outputs `[start, start + d0, start + d0 + d1, ...]` and returns final `moment`. -/
def cumSumPlain {w : Nat} (start : BitVec w) : List (BitVec w) → List (BitVec w) × BitVec w
  | [] => ([], start)
  | d :: ds =>
    let (out, fin) := cumSumPlain (start + d) ds
    (start :: out, fin)

/-- Exclusive cumulative sum of centered deltas (`cumulativeSum` `.centered`). -/
def cumSumCentered {w : Nat} (start : BitVec w) (ds : List (BitVec w)) : List (BitVec w) × BitVec w :=
  cumSumPlain start (ds.map toggle)

/-- Inclusive prefix sum (`inclusiveSum` in `src/delta/consecutive.zig:416-451`). -/
def inclusiveSum {w : Nat} (start : BitVec w) : List (BitVec w) → List (BitVec w) × BitVec w
  | [] => ([], start)
  | d :: ds =>
    let m := start + d
    let (out, fin) := inclusiveSum m ds
    (m :: out, fin)

theorem cumSumPlain_length {w : Nat} (start : BitVec w) (ds : List (BitVec w)) :
    (cumSumPlain start ds).1.length = ds.length := by
  induction ds generalizing start with
  | nil => rfl
  | cons d ds ih => simp [cumSumPlain, ih]

theorem inclusiveSum_length {w : Nat} (start : BitVec w) (ds : List (BitVec w)) :
    (inclusiveSum start ds).1.length = ds.length := by
  induction ds generalizing start with
  | nil => rfl
  | cons d ds ih => simp [inclusiveSum, ih]

/-- **Batch-splitting compositionality**: decoding two batches sequentially with carried moment
    produces the EXACT same output and final moment as decoding their concatenation! -/
theorem cumSumPlain_append {w : Nat} (start : BitVec w) (ds1 ds2 : List (BitVec w)) :
    let (o1, m1) := cumSumPlain start ds1
    let (o2, m2) := cumSumPlain m1 ds2
    cumSumPlain start (ds1 ++ ds2) = (o1 ++ o2, m2) := by
  induction ds1 generalizing start with
  | nil => simp [cumSumPlain]
  | cons d ds ih =>
    simp only [List.cons_append, cumSumPlain]
    have h := ih (start + d)
    simp only [h]

/-- Order-1 exact recovery: `cumSumPlain x0 (adjDiffs (x0 :: xs) ++ [pad])` recovers `x0 :: xs`! -/
theorem cumSumPlain_adjDiffs {w : Nat} (x0 : BitVec w) (xs : List (BitVec w)) (pad : BitVec w) :
    (cumSumPlain x0 (adjDiffs (x0 :: xs) ++ [pad])).1 = x0 :: xs := by
  induction xs generalizing x0 with
  | nil => simp [adjDiffs, cumSumPlain]
  | cons x1 rest ih =>
    simp only [adjDiffs, List.cons_append, cumSumPlain]
    have hadd : x0 + (x1 - x0) = x1 := by rw [BitVec.add_comm, BitVec.sub_add_cancel]
    rw [hadd, ih x1]

/-- Arbitrary-order consecutive encoder (`src/delta/consecutive.zig:20-77`):
    returns `(moments, body)` where `moments.length = order` and `body.length = xs.length - order`,
    with `body` centered via `toggle`. -/
def consecutiveEncode {w : Nat} : Nat → List (BitVec w) → List (BitVec w) × List (BitVec w)
  | 0, xs => ([], xs.map toggle)
  | k + 1, xs =>
    let m0 := xs.headD 0#w
    let (ms, body) := consecutiveEncode k (adjDiffs xs)
    (m0 :: ms, body)

/-- Arbitrary-order consecutive decoder (`src/delta/consecutive.zig:194-206`):
    applies `cumSumCentered` with the deepest moment, then `cumSumPlain` upward to `moments[0]`. -/
def consecutiveDecodePlain {w : Nat} : List (BitVec w) → List (BitVec w) → List (BitVec w) × List (BitVec w)
  | [], ds => (ds, [])
  | m :: ms, ds =>
    let (inner, ms') := consecutiveDecodePlain ms ds
    let (out, m') := cumSumPlain m inner
    (out, m' :: ms')

def consecutiveDecode {w : Nat} (moments ds : List (BitVec w)) : List (BitVec w) × List (BitVec w) :=
  consecutiveDecodePlain moments (ds.map toggle)

/-- **Batch-splitting compositionality for arbitrary order `k`**! -/
theorem consecutiveDecodePlain_append {w : Nat} (ms ds1 ds2 : List (BitVec w)) :
    let (o1, ms1) := consecutiveDecodePlain ms ds1
    let (o2, ms2) := consecutiveDecodePlain ms1 ds2
    consecutiveDecodePlain ms (ds1 ++ ds2) = (o1 ++ o2, ms2) := by
  induction ms generalizing ds1 ds2 with
  | nil => simp [consecutiveDecodePlain]
  | cons m ms ih =>
    have hrec := ih ds1 ds2
    dsimp only at hrec ⊢
    rcases h1 : consecutiveDecodePlain ms ds1 with ⟨i1, ms1⟩
    rcases h2 : consecutiveDecodePlain ms1 ds2 with ⟨i2, ms2⟩
    have happ : consecutiveDecodePlain ms (ds1 ++ ds2) = (i1 ++ i2, ms2) := by
      rw [h1, h2] at hrec; exact hrec
    have hcs := cumSumPlain_append m i1 i2
    rcases hc1 : cumSumPlain m i1 with ⟨o1, m1⟩
    rcases hc2 : cumSumPlain m1 i2 with ⟨o2, m2⟩
    have hcapp : cumSumPlain m (i1 ++ i2) = (o1 ++ o2, m2) := by
      dsimp only at hcs; rw [hc1, hc2] at hcs; exact hcs
    simp only [consecutiveDecodePlain, h1, h2, happ, hc1, hc2, hcapp]

theorem consecutiveDecode_append {w : Nat} (ms ds1 ds2 : List (BitVec w)) :
    let (o1, ms1) := consecutiveDecode ms ds1
    let (o2, ms2) := consecutiveDecode ms1 ds2
    consecutiveDecode ms (ds1 ++ ds2) = (o1 ++ o2, ms2) := by
  unfold consecutiveDecode
  rw [List.map_append]
  exact consecutiveDecodePlain_append ms (ds1.map toggle) (ds2.map toggle)

/-- Prefix-invariance of `cumSumPlain`: the first `n` outputs depend only on the first `n` inputs. -/
theorem cumSumPlain_take {w : Nat} (start : BitVec w) (ds : List (BitVec w)) (n : Nat) :
    ((cumSumPlain start ds).1).take n = (cumSumPlain start (ds.take n)).1 := by
  induction ds generalizing start n with
  | nil => simp [cumSumPlain]
  | cons d ds ih =>
    cases n with
    | zero => simp [cumSumPlain]
    | succ n => simp [cumSumPlain, ih]

private theorem list_split_last {α : Type} (xs : List α) (h : xs ≠ []) :
    ∃ init last, xs = init ++ [last] ∧ init.length + 1 = xs.length := by
  induction xs with
  | nil => contradiction
  | cons a rest ih =>
    cases rest with
    | nil => exact ⟨[], a, rfl, rfl⟩
    | cons b rest' =>
      rcases ih (List.cons_ne_nil b rest') with ⟨init, last, hsplit, hlen⟩
      exact ⟨a :: init, last, by simp [hsplit], by simp [hlen]⟩

/-- **Master Arbitrary-Order Consecutive Delta Roundtrip Theorem**
    (`src/delta/consecutive.zig`):
    For ANY bit width `w`, ANY order `k`, ANY list `xs` with `k ≤ xs.length`, and ANY `k`
    padding elements `pads` (`pads.length = k`), encoding `xs` at order `k` and decoding
    `body ++ pads` with the stored `moments` recovers `xs` EXACTLY! -/
theorem consecutive_roundtrip {w : Nat} (k : Nat) (xs pads : List (BitVec w))
    (hk : k ≤ xs.length) (hpads : pads.length = k) :
    let (moments, body) := consecutiveEncode k xs
    (consecutiveDecode moments (body ++ pads)).1 = xs := by
  induction k generalizing xs pads with
  | zero =>
    have hp0 : pads = [] := List.eq_nil_of_length_eq_zero hpads
    subst hp0
    simp only [consecutiveEncode, consecutiveDecode, consecutiveDecodePlain, List.append_nil,
      List.map_map]
    have hid : (toggle ∘ toggle : BitVec w → BitVec w) = id := funext toggle_involutive
    rw [hid, List.map_id]
  | succ k ih =>
    cases xs with
    | nil => simp at hk
    | cons x0 rest =>
      have hne : pads ≠ [] := by intro h; subst h; simp at hpads
      rcases list_split_last pads hne with ⟨init, last, hsplit, hinit_len⟩
      simp only [List.length_cons] at hk
      have hlen_diff : (adjDiffs (x0 :: rest)).length = rest.length := by
        rw [adjDiffs_length]; simp
      have hrec := ih (adjDiffs (x0 :: rest)) init (by omega) (by omega)
      rcases henc : consecutiveEncode k (adjDiffs (x0 :: rest)) with ⟨ms, body⟩
      rw [henc] at hrec
      dsimp only [consecutiveDecode] at hrec
      have happ := consecutiveDecodePlain_append ms ((body ++ init).map toggle) ([last].map toggle)
      rcases h1 : consecutiveDecodePlain ms ((body ++ init).map toggle) with ⟨o1, ms1⟩
      rcases h2 : consecutiveDecodePlain ms1 ([last].map toggle) with ⟨o2, ms2⟩
      have heq : consecutiveDecodePlain ms ((body ++ init).map toggle ++ [last].map toggle) =
          (o1 ++ o2, ms2) := by
        dsimp only at happ; rw [h1, h2] at happ; exact happ
      have ho1 : o1 = adjDiffs (x0 :: rest) := by rw [h1] at hrec; exact hrec
      have hlen_dec : ∀ (mList ds : List (BitVec w)), (consecutiveDecodePlain mList ds).1.length = ds.length := by
        intro mList ds
        induction mList generalizing ds with
        | nil => rfl
        | cons m ms' ihm => simp only [consecutiveDecodePlain, cumSumPlain_length, ihm]
      have ho2_len : o2.length = 1 := by
        have := hlen_dec ms1 ([last].map toggle); rw [h2] at this; simpa using this
      cases o2 with
      | nil => simp at ho2_len
      | cons q restq =>
        have hnil : restq = [] := List.eq_nil_of_length_eq_zero (by simpa using ho2_len)
        subst hnil
        simp only [consecutiveEncode, henc, List.headD_cons, consecutiveDecode, consecutiveDecodePlain]
        rw [hsplit, ← List.append_assoc, List.map_append, heq, ho1]
        exact cumSumPlain_adjDiffs x0 rest q

/-- `encodeOrder2InPlace` algebraic equivalence (`src/delta/consecutive.zig:79-98`):
    `((x2 - (x1 << 1)) + x0) ^ mid = ((x2 - x1) - (x1 - x0)) ^ mid`. -/
theorem encodeOrder2_eq_diff2 {w : Nat} (x0 x1 x2 : BitVec w) :
    ((x2 - (x1 <<< 1)) + x0) ^^^ mid w = ((x2 - x1) - (x1 - x0)) ^^^ mid w := by
  have hsh : x1 <<< 1 = x1 + x1 := by
    apply BitVec.eq_of_toNat_eq
    rw [BitVec.toNat_shiftLeft, Nat.shiftLeft_eq, BitVec.toNat_add]
    have : x1.toNat * 2 ^ 1 = x1.toNat + x1.toNat := by omega
    rw [this]
  rw [hsh]
  congr 1
  simp only [BitVec.sub_eq_add_neg, BitVec.neg_add, BitVec.neg_neg]
  ac_rfl

/-- `encodeOrder3InPlace` algebraic equivalence (`src/delta/consecutive.zig:100-122`):
    with `t = x1 - x2`, `((x3 - x0) + (t + (t << 1))) ^ mid` equals the exact 3rd finite difference! -/
theorem encodeOrder3_eq_diff3 {w : Nat} (x0 x1 x2 x3 : BitVec w) :
    let t := x1 - x2
    ((x3 - x0) + (t + (t <<< 1))) ^^^ mid w =
      (((x3 - x2) - (x2 - x1)) - ((x2 - x1) - (x1 - x0))) ^^^ mid w := by
  dsimp only
  have hsh : (x1 - x2) <<< 1 = (x1 - x2) + (x1 - x2) := by
    apply BitVec.eq_of_toNat_eq
    rw [BitVec.toNat_shiftLeft, Nat.shiftLeft_eq, BitVec.toNat_add]
    have : (x1 - x2).toNat * 2 ^ 1 = (x1 - x2).toNat + (x1 - x2).toNat := by omega
    rw [this]
  rw [hsh]
  congr 1
  simp only [BitVec.sub_eq_add_neg, BitVec.neg_add, BitVec.neg_neg]
  ac_rfl

/-- Fused `decodeOrder2` loop (`src/delta/consecutive.zig:215-220`) equals 2-pass `consecutiveDecode`! -/
def decodeOrder2Fused {w : Nat} (m0 m1 : BitVec w) : List (BitVec w) → List (BitVec w) × BitVec w × BitVec w
  | [] => ([], m0, m1)
  | raw :: rest =>
    let d2 := toggle raw
    let (out, m0', m1') := decodeOrder2Fused (m0 + m1) (m1 + d2) rest
    (m0 :: out, m0', m1')

theorem decodeOrder2Fused_eq_consecutiveDecode {w : Nat} (m0 m1 : BitVec w) (ds : List (BitVec w)) :
    let (out, m0', m1') := decodeOrder2Fused m0 m1 ds
    consecutiveDecode [m0, m1] ds = (out, [m0', m1']) := by
  induction ds generalizing m0 m1 with
  | nil => rfl
  | cons d ds ih =>
    simp only [decodeOrder2Fused, consecutiveDecode, List.map_cons, consecutiveDecodePlain, cumSumPlain]
    have h := ih (m0 + m1) (m1 + toggle d)
    simp only [consecutiveDecode, consecutiveDecodePlain] at h
    rcases h1 : cumSumPlain (m1 + toggle d) (ds.map toggle) with ⟨i1, f1⟩
    rcases h2 : cumSumPlain (m0 + m1) i1 with ⟨o1, f0⟩
    rw [h1, h2] at h
    rcases hf : decodeOrder2Fused (m0 + m1) (m1 + toggle d) ds with ⟨of, mf0, mf1⟩
    rw [hf] at h
    cases h
    rfl

/-- Fused `decodeOrder3` loop (`src/delta/consecutive.zig:276-282`) equals 3-pass `consecutiveDecode`! -/
def decodeOrder3Fused {w : Nat} (m0 m1 m2 : BitVec w) :
    List (BitVec w) → List (BitVec w) × BitVec w × BitVec w × BitVec w
  | [] => ([], m0, m1, m2)
  | raw :: rest =>
    let d3 := toggle raw
    let (out, m0', m1', m2') := decodeOrder3Fused (m0 + m1) (m1 + m2) (m2 + d3) rest
    (m0 :: out, m0', m1', m2')

theorem decodeOrder3Fused_eq_consecutiveDecode {w : Nat} (m0 m1 m2 : BitVec w) (ds : List (BitVec w)) :
    let (out, m0', m1', m2') := decodeOrder3Fused m0 m1 m2 ds
    consecutiveDecode [m0, m1, m2] ds = (out, [m0', m1', m2']) := by
  induction ds generalizing m0 m1 m2 with
  | nil => rfl
  | cons d ds ih =>
    simp only [decodeOrder3Fused, consecutiveDecode, List.map_cons, consecutiveDecodePlain, cumSumPlain]
    have h := ih (m0 + m1) (m1 + m2) (m2 + toggle d)
    simp only [consecutiveDecode, consecutiveDecodePlain] at h
    rcases h2 : cumSumPlain (m2 + toggle d) (ds.map toggle) with ⟨i2, f2⟩
    rcases h1 : cumSumPlain (m1 + m2) i2 with ⟨i1, f1⟩
    rcases h0 : cumSumPlain (m0 + m1) i1 with ⟨o0, f0⟩
    rw [h2, h1, h0] at h
    rcases hf : decodeOrder3Fused (m0 + m1) (m1 + m2) (m2 + toggle d) ds with ⟨of, mf0, mf1, mf2⟩
    rw [hf] at h
    cases h
    rfl

/-- 4-way unrolled centered `cumulativeSum` step (`src/delta/consecutive.zig:387-400`)
    equals 4 scalar steps of `cumSumCentered`! -/
theorem cumSumCentered_group4_eq {w : Nat} (hw : 0 < w) (m g0 g1 g2 g3 : BitVec w) :
    let d0 := toggle g0
    let d2 := toggle g2
    let firstTwo := g0 + g1
    let lastTwo := g2 + g3
    cumSumCentered m [g0, g1, g2, g3] =
      ([m, m + d0, m + firstTwo, m + (firstTwo + d2)], m + (firstTwo + lastTwo)) := by
  unfold cumSumCentered
  simp only [List.map_cons, List.map_nil, cumSumPlain]
  have h01 : toggle g0 + toggle g1 = g0 + g1 := centered_pair_cancel hw g0 g1
  have h23 : toggle g2 + toggle g3 = g2 + g3 := centered_pair_cancel hw g2 g3
  have hs2 : m + toggle g0 + toggle g1 = m + (g0 + g1) := by rw [BitVec.add_assoc, h01]
  have hs3 : m + (g0 + g1) + toggle g2 = m + ((g0 + g1) + toggle g2) := BitVec.add_assoc _ _ _
  have hs4 : m + (g0 + g1) + toggle g2 + toggle g3 = m + ((g0 + g1) + (g2 + g3)) := by
    rw [BitVec.add_assoc, BitVec.add_assoc, h23]
  rw [hs2, hs4, hs3]

/-- Hillis–Steele SIMD `sumsWithin` for 4 lanes (`src/delta/consecutive.zig:467-480`)
    produces exact inclusive and exclusive prefix sums! -/
theorem sumsWithin4_exact {w : Nat} (carry d0 d1 d2 d3 : BitVec w) :
    -- Stage 1 (distance 1):
    let a0 := d0; let a1 := d1 + d0; let a2 := d2 + d1; let a3 := d3 + d2
    -- Stage 2 (distance 2):
    let s0 := a0; let s1 := a1; let s2 := a2 + a0; let s3 := a3 + a1
    inclusiveSum carry [d0, d1, d2, d3] =
      ([carry + s0, carry + s1, carry + s2, carry + s3], carry + s3) ∧
    cumSumPlain carry [d0, d1, d2, d3] =
      ([carry + (s0 - d0), carry + (s1 - d1), carry + (s2 - d2), carry + (s3 - d3)], carry + s3) := by
  simp only [inclusiveSum, cumSumPlain]
  constructor
  · refine Prod.ext ?_ (by ac_rfl)
    simp only [List.cons.injEq, true_and, and_true]
    refine ⟨by ac_rfl, by ac_rfl, by ac_rfl⟩
  · refine Prod.ext ?_ (by ac_rfl)
    simp only [List.cons.injEq, and_true]
    refine ⟨by rw [BitVec.sub_self, BitVec.add_zero],
            by rw [BitVec.add_comm d1 d0, BitVec.add_sub_cancel],
            by have : (d2 + d1 + d0) - d2 = d0 + d1 := by
                 have hr : d2 + d1 + d0 = (d0 + d1) + d2 := by ac_rfl
                 rw [hr, BitVec.add_sub_cancel]
               rw [this, BitVec.add_assoc],
            by have : (d3 + d2 + (d1 + d0)) - d3 = d0 + d1 + d2 := by
                 have hr : d3 + d2 + (d1 + d0) = (d0 + d1 + d2) + d3 := by ac_rfl
                 rw [hr, BitVec.add_sub_cancel]
               rw [this]; ac_rfl⟩

-- ── 3. Conv1 Delta (`src/delta/conv1.zig`, `src/meta/chunk_meta.zig:208-225`) ──

/-- `Conv1` parameters for latent width `w` with signed accumulator `BitVec (2 * w)`
    (matching `number.Conv(L)`: `u8 -> i16`, `u16 -> i32`, `u32 -> i64`). -/
structure Conv1Params (w : Nat) where
  order : Nat
  weights : List (BitVec (2 * w))
  bias : BitVec (2 * w)
  quant : Nat
  horder : weights.length = order

namespace Conv1Params

/-- `toConv(latent)` zero-extends unsigned latent `L` to signed `Conv(L)` (`src/delta/conv1.zig:47-49`). -/
def toConv {w : Nat} (x : BitVec w) : BitVec (2 * w) :=
  x.setWidth (2 * w)

/-- `nonNegative(sum) >> quant` truncated back to `L` (`src/delta/conv1.zig:51-62, 96`). -/
def finishPredict {w : Nat} (quant : Nat) (sum : BitVec (2 * w)) : BitVec w :=
  let nonNeg : BitVec (2 * w) := if sum.msb then 0#(2 * w) else sum
  (nonNeg >>> quant).setWidth w

/-- Wrapping dot product `bias + ∑ weights[j] * toConv(prev[j])` (`src/delta/conv1.zig:65-97`). -/
def dotSum {w : Nat} (bias : BitVec (2 * w)) (weights : List (BitVec (2 * w))) (prev : List (BitVec w)) :
    BitVec (2 * w) :=
  (weights.zip prev).foldl (fun acc (wt, lat) => acc + wt * toConv lat) bias

def predict {w : Nat} (p : Conv1Params w) (prev : List (BitVec w)) : BitVec w :=
  finishPredict p.quant (dotSum p.bias p.weights prev)

/-- General `Conv1` step-by-step encoding (`src/delta/conv1.zig:119-174`):
    given sliding window `state` (`length = order`) and remaining `xs`, emits `(x - predict state) ^ mid`. -/
def encodeLoop {w : Nat} (p : Conv1Params w) (state : List (BitVec w)) : List (BitVec w) → List (BitVec w)
  | [] => []
  | x :: rest =>
    let pred := p.predict state
    let res := toggle (x - pred)
    let state' := state.drop 1 ++ [x]
    res :: p.encodeLoop state' rest

/-- General `Conv1` step-by-step decoding (`src/delta/conv1.zig:178-192`). -/
def decodeLoop {w : Nat} (p : Conv1Params w) (state : List (BitVec w)) :
    List (BitVec w) → List (BitVec w) × List (BitVec w)
  | [] => ([], state)
  | res :: rest =>
    let decoded := p.predict state + toggle res
    let state' := state.drop 1 ++ [decoded]
    let (out, fin) := p.decodeLoop state' rest
    (decoded :: out, fin)

/-- **Arbitrary-Order `Conv1` Roundtrip Theorem** (any `order`, weights, bias, quantization!):
    encoding then decoding recovers every latent bit-for-bit! -/
theorem conv1_roundtrip {w : Nat} (p : Conv1Params w) (state xs : List (BitVec w)) :
    (p.decodeLoop state (p.encodeLoop state xs)).1 = xs := by
  induction xs generalizing state with
  | nil => rfl
  | cons x rest ih =>
    simp only [encodeLoop, decodeLoop, toggle_involutive]
    have hrec : p.predict state + (x - p.predict state) = x := by
      rw [BitVec.add_comm, BitVec.sub_add_cancel]
    rw [hrec, ih]

/-- **Batch-splitting compositionality** of `Conv1` decoding! -/
theorem conv1_decodeLoop_append {w : Nat} (p : Conv1Params w) (state r1 r2 : List (BitVec w)) :
    let (o1, s1) := p.decodeLoop state r1
    let (o2, s2) := p.decodeLoop s1 r2
    p.decodeLoop state (r1 ++ r2) = (o1 ++ o2, s2) := by
  induction r1 generalizing state with
  | nil => simp [decodeLoop]
  | cons r rs ih =>
    simp only [List.cons_append, decodeLoop]
    have h := ih (state.drop 1 ++ [p.predict state + toggle r])
    dsimp only at h ⊢
    rcases h1 : p.decodeLoop (state.drop 1 ++ [p.predict state + toggle r]) rs with ⟨o1, s1⟩
    rcases h2 : p.decodeLoop s1 r2 with ⟨o2, s2⟩
    have heq : p.decodeLoop (state.drop 1 ++ [p.predict state + toggle r]) (rs ++ r2) = (o1 ++ o2, s2) := by
      rw [h1, h2] at h; exact h
    rw [heq]

-- ── Specialized `decodeOrder6` transposed partial-prediction pipeline (`src/delta/conv1.zig:197-242`) ──

/-- Partial prediction state `next[0..5]` computed from `s[0..5]` and `w[0..5]` (`src/delta/conv1.zig:204-207`). -/
structure Order6State (w : Nat) where
  s0 : BitVec w
  s1 : BitVec w
  s2 : BitVec w
  s3 : BitVec w
  s4 : BitVec w
  s5 : BitVec w
  n0 : BitVec (2 * w)
  n1 : BitVec (2 * w)
  n2 : BitVec (2 * w)
  n3 : BitVec (2 * w)
  n4 : BitVec (2 * w)
  n5 : BitVec (2 * w)

def initOrder6 {w : Nat} (bias w0 w1 w2 w3 w4 w5 : BitVec (2 * w))
    (s0 s1 s2 s3 s4 s5 : BitVec w) : Order6State w :=
  let c0 := toConv s0; let c1 := toConv s1; let c2 := toConv s2
  let c3 := toConv s3; let c4 := toConv s4; let c5 := toConv s5
  { s0, s1, s2, s3, s4, s5,
    n0 := bias + w0 * c0 + w1 * c1 + w2 * c2 + w3 * c3 + w4 * c4 + w5 * c5,
    n1 := bias + w0 * c1 + w1 * c2 + w2 * c3 + w3 * c4 + w4 * c5,
    n2 := bias + w0 * c2 + w1 * c3 + w2 * c4 + w3 * c5,
    n3 := bias + w0 * c3 + w1 * c4 + w2 * c5,
    n4 := bias + w0 * c4 + w1 * c5,
    n5 := bias + w0 * c5 }

/-- Single step of `decodeOrder6` (`src/delta/conv1.zig:231-240`):
    note `weights_rev[k] = weights[5 - k]`, so `next[k]' = next[k+1] + w[5-k] * decoded`! -/
def stepOrder6 {w : Nat} (bias w0 w1 w2 w3 w4 w5 : BitVec (2 * w)) (quant : Nat)
    (st : Order6State w) (res : BitVec w) : BitVec w × Order6State w :=
  let decoded := finishPredict quant st.n0 + toggle res
  let dc := toConv decoded
  let st' : Order6State w :=
    { s0 := st.s1, s1 := st.s2, s2 := st.s3, s3 := st.s4, s4 := st.s5, s5 := decoded,
      n0 := st.n1 + w5 * dc,
      n1 := st.n2 + w4 * dc,
      n2 := st.n3 + w3 * dc,
      n3 := st.n4 + w2 * dc,
      n4 := st.n5 + w1 * dc,
      n5 := bias + w0 * dc }
  (decoded, st')

def decodeOrder6Loop {w : Nat} (bias w0 w1 w2 w3 w4 w5 : BitVec (2 * w)) (quant : Nat)
    (st : Order6State w) : List (BitVec w) → List (BitVec w) × Order6State w
  | [] => ([], st)
  | res :: rest =>
    let (dec, st') := stepOrder6 bias w0 w1 w2 w3 w4 w5 quant st res
    let (out, fin) := decodeOrder6Loop bias w0 w1 w2 w3 w4 w5 quant st' rest
    (dec :: out, fin)

/-- **Exact Equivalence of Specialized `decodeOrder6` to General `conv1Decode`**
    (`src/delta/conv1.zig:197-242`):
    The transposed partial-prediction pipeline with reversed weights `weights_rev` maintains
    the exact invariant `st = initOrder6 ...` at every step, producing BIT-FOR-BIT identical
    decoded latents and final state! -/
theorem decodeOrder6_eq_general {w : Nat} (bias w0 w1 w2 w3 w4 w5 : BitVec (2 * w)) (quant : Nat)
    (s0 s1 s2 s3 s4 s5 : BitVec w) (residuals : List (BitVec w)) :
    let p : Conv1Params w := ⟨6, [w0, w1, w2, w3, w4, w5], bias, quant, rfl⟩
    let (out6, st6) := decodeOrder6Loop bias w0 w1 w2 w3 w4 w5 quant
        (initOrder6 bias w0 w1 w2 w3 w4 w5 s0 s1 s2 s3 s4 s5) residuals
    let (outG, stateG) := p.decodeLoop [s0, s1, s2, s3, s4, s5] residuals
    out6 = outG ∧ [st6.s0, st6.s1, st6.s2, st6.s3, st6.s4, st6.s5] = stateG := by
  induction residuals generalizing s0 s1 s2 s3 s4 s5 with
  | nil => simp [decodeOrder6Loop, decodeLoop, initOrder6]
  | cons res rest ih =>
    simp only [decodeOrder6Loop, stepOrder6, decodeLoop, predict, dotSum, initOrder6,
      List.zip_cons_cons, List.zip_nil_right, List.foldl_cons, List.foldl_nil,
      List.drop_succ_cons, List.drop_zero, List.cons_append, List.nil_append]
    let dec := finishPredict quant (bias + w0 * toConv s0 + w1 * toConv s1 + w2 * toConv s2 +
        w3 * toConv s3 + w4 * toConv s4 + w5 * toConv s5) + toggle res
    have hinv :
        { s0 := s1, s1 := s2, s2 := s3, s3 := s4, s4 := s5, s5 := dec,
          n0 := bias + w0 * toConv s1 + w1 * toConv s2 + w2 * toConv s3 + w3 * toConv s4 + w4 * toConv s5 + w5 * toConv dec,
          n1 := bias + w0 * toConv s2 + w1 * toConv s3 + w2 * toConv s4 + w3 * toConv s5 + w4 * toConv dec,
          n2 := bias + w0 * toConv s3 + w1 * toConv s4 + w2 * toConv s5 + w3 * toConv dec,
          n3 := bias + w0 * toConv s4 + w1 * toConv s5 + w2 * toConv dec,
          n4 := bias + w0 * toConv s5 + w1 * toConv dec,
          n5 := bias + w0 * toConv dec : Order6State w } =
        initOrder6 bias w0 w1 w2 w3 w4 w5 s1 s2 s3 s4 s5 dec := rfl
    have hrec := ih s1 s2 s3 s4 s5 dec
    dsimp only at hrec ⊢
    rcases h6 : decodeOrder6Loop bias w0 w1 w2 w3 w4 w5 quant
        (initOrder6 bias w0 w1 w2 w3 w4 w5 s1 s2 s3 s4 s5 dec) rest with ⟨o6, st6⟩
    rcases hg : Conv1Params.decodeLoop ⟨6, [w0, w1, w2, w3, w4, w5], bias, quant, rfl⟩
        [s1, s2, s3, s4, s5, dec] rest with ⟨oG, stG⟩
    rw [h6, hg] at hrec
    rw [hinv, h6]
    exact ⟨congrArg (dec :: ·) hrec.1, hrec.2⟩

def convExactSum (bias : Int) (weights : List Int) (prev : List Nat) : Int :=
  (weights.zip prev).foldl (fun acc pair => acc + pair.1 * (pair.2 : Int)) bias

/-- **Signed Accumulator Overflow-Freedom Theorem (`src/meta/chunk_meta.zig:208-225`)**:
    When `validateConv1` accepts `(bias, weights)` for latent width `W` (`W ∈ {8, 16, 32}`),
    i.e. `|bias| + 2^W * ∑ |w_j| < 2^(2W - 1)`, then for EVERY unsigned latent vector
    `prev` (`0 ≤ prev_j < 2^W`), the exact mathematical sum `bias + ∑ w_j * prev_j`
    lies strictly inside the signed `2W`-bit range `[-2^(2W - 1), 2^(2W - 1) - 1]`! -/
theorem validateConv1_no_overflow (W : Nat) (bias : Int) (weights : List Int) (prev : List Nat)
    (hprev : ∀ x ∈ prev, x < 2 ^ W)
    (hvalid : bias.natAbs + 2 ^ W * (weights.map Int.natAbs).sum < 2 ^ (2 * W - 1)) :
    let exactSum := convExactSum bias weights prev;
    -(2 ^ (2 * W - 1) : Int) ≤ exactSum ∧ exactSum < (2 ^ (2 * W - 1) : Int) := by
  have hbound : ∀ (acc : Int) (ws : List Int) (ps : List Nat),
      (∀ x ∈ ps, x < 2 ^ W) →
      (convExactSum acc ws ps).natAbs ≤ acc.natAbs + 2 ^ W * (ws.map Int.natAbs).sum := by
    intro acc ws ps hps
    induction ws generalizing acc ps with
    | nil => simp [convExactSum]
    | cons wt ws' ih =>
      cases ps with
      | nil => simp [convExactSum]
      | cons x ps' =>
        simp only [convExactSum, List.zip_cons_cons, List.foldl_cons, List.map_cons, List.sum_cons,
          Nat.mul_add]
        have hx : x < 2 ^ W := hps x (by simp)
        have hstep := ih (acc + wt * (x : Int)) ps' (fun y hy => hps y (by simp [hy]))
        unfold convExactSum at hstep
        have htri : (acc + wt * (x : Int)).natAbs ≤ acc.natAbs + wt.natAbs * x := by
          have h1 : (acc + wt * (x : Int)).natAbs ≤ acc.natAbs + (wt * (x : Int)).natAbs :=
            Int.natAbs_add_le acc (wt * (x : Int))
          have h2 : (wt * (x : Int)).natAbs = wt.natAbs * x := by
            rw [Int.natAbs_mul, Int.natAbs_natCast]
          omega
        have hmul : wt.natAbs * x ≤ 2 ^ W * wt.natAbs := by
          rw [Nat.mul_comm]
          exact Nat.mul_le_mul_right wt.natAbs (Nat.le_of_lt hx)
        omega
  have hb := hbound bias weights prev hprev
  have hlt : (convExactSum bias weights prev).natAbs < 2 ^ (2 * W - 1) :=
    Nat.lt_of_le_of_lt hb hvalid
  have hcast : ((2 ^ (2 * W - 1) : Nat) : Int) = (2 : Int) ^ (2 * W - 1) := by simp
  dsimp only
  omega

end Conv1Params

-- ── 4. Lookback Delta (`src/delta/lookback.zig`, `src/decompress/chunk.zig:206-218`) ──

/-- Lookback bounds-check trick (`src/delta/lookback.zig:353, 400`):
    `lb -% 1 >= windowN` holds iff `lb = 0 ∨ lb > windowN` (when `1 ≤ windowN < 2^32`). -/
theorem lookback_wrapping_bounds_check (lb : BitVec 32) (windowN : Nat)
    (hwin_lo : 1 ≤ windowN) (hwin_hi : windowN < 2 ^ 32) :
    (lb - 1#32).toNat ≥ windowN ↔ lb.toNat = 0 ∨ lb.toNat > windowN := by
  by_cases h0 : lb.toNat = 0
  · have hlb : lb = 0#32 := BitVec.eq_of_toNat_eq (by simpa using h0)
    subst hlb
    have hsub : (0#32 - 1#32).toNat = 2 ^ 32 - 1 := by decide
    rw [hsub]
    omega
  · have hge1 : 1 ≤ lb.toNat := by omega
    have hsub : (lb - 1#32).toNat = lb.toNat - 1 := by
      rw [BitVec.toNat_sub]
      have hlt : lb.toNat < 2 ^ 32 := lb.isLt
      simp only [BitVec.toNat_ofNat]
      have : (2 ^ 32 - 1 % 2 ^ 32 + lb.toNat) = 2 ^ 32 + (lb.toNat - 1) := by omega
      rw [this, Nat.add_mod_left, Nat.mod_eq_of_lt (by omega)]
    rw [hsub]
    omega

/-- `lookback_bounds_proven` check (`src/decompress/chunk.zig:206-218`). -/
def lookbackBinInBounds (windowN : Nat) (lower : BitVec 32) (offsetBits : Nat) : Prop :=
  1 ≤ lower.toNat ∧ offsetBits ≤ 32 ∧ lower.toNat + (2 ^ offsetBits - 1) ≤ windowN

/-- Soundness of skipping runtime lookback bounds checking when `lookback_bounds_proven = true`:
    every decoded lookback `lower + offset` lies strictly in `[1, windowN]` with no wrap-around! -/
theorem lookback_bounds_proven_sound (windowN : Nat) (hwin : windowN ≤ maxEntries)
    (lower offset : BitVec 32) (offsetBits : Nat)
    (hbin : lookbackBinInBounds windowN lower offsetBits)
    (hoff : offset.toNat < 2 ^ offsetBits) :
    1 ≤ (lower + offset).toNat ∧ (lower + offset).toNat ≤ windowN := by
  rcases hbin with ⟨hlo, hbits, hmax⟩
  have hsum_le : lower.toNat + offset.toNat ≤ windowN := by
    have : offset.toNat ≤ 2 ^ offsetBits - 1 := by omega
    omega
  have hsum_lt32 : lower.toNat + offset.toNat < 2 ^ 32 := by
    unfold maxEntries at hwin; omega
  rw [BitVec.toNat_add, Nat.mod_eq_of_lt hsum_lt32]
  omega

/-- Lookback encode (`src/delta/lookback.zig:264-282`) on a page `latents` of length `n`,
    where `stateN ≤ n` and `lookbacks[k]` is the lookback distance for index `stateN + k`. -/
def lookbackEncode {w : Nat} (stateN : Nat) (lookbacks : Array Nat) (latents : Array (BitVec w)) :
    Array (BitVec w) × Array (BitVec w) :=
  let state := latents.extract 0 stateN
  let body := Array.ofFn fun k : Fin (latents.size - stateN) =>
    let i := stateN + k.val
    let lb := lookbacks.getD k.val 1
    let prev := if lb ≤ i then latents.getD (i - lb) 0#w else 0#w
    toggle (latents[i]'(by omega) - prev)
  (state, body)

/-- Lookback decode (`src/delta/lookback.zig:358-415` & `src/test-model.zig:138-150`):
    builds decoded history `hist` starting from `state`. -/
def lookbackDecodeStep {w : Nat} (hist : Array (BitVec w)) (lb : Nat) (res : BitVec w) : Array (BitVec w) :=
  let i := hist.size
  let prev := if lb ≤ i then hist.getD (i - lb) 0#w else 0#w
  hist.push (toggle res + prev)

def lookbackDecode {w : Nat} (state : Array (BitVec w)) (lookbacks : Array Nat)
    (body : Array (BitVec w)) : Array (BitVec w) :=
  Id.run do
    let mut hist := state
    for k in [0:body.size] do
      let lb := lookbacks.getD k 1
      let res := body.getD k 0#w
      hist := lookbackDecodeStep hist lb res
    return hist

/-- Recursive specification of `lookbackDecode` for clean induction. -/
def lookbackDecodeRec {w : Nat} (hist : Array (BitVec w)) (lookbacks body : Array (BitVec w))
    (lbs : Array Nat) (k : Nat) : Array (BitVec w) :=
  match k with
  | 0 => hist
  | k' + 1 =>
    let h' := lookbackDecodeRec hist lookbacks body lbs k'
    lookbackDecodeStep h' (lbs.getD k' 1) (body.getD k' 0#w)

/-- **Lookback Delta Roundtrip Theorem** (`src/delta/lookback.zig`):
    For ANY `stateN ≤ latents.size` and ANY positive lookbacks `1 ≤ lbs[k] ≤ stateN + k`
    (so every lookback points strictly into already-decoded history!), decoding the encoded
    `(state, body)` recovers EVERY latent in `latents` bit-for-bit! -/
theorem lookback_roundtrip {w : Nat} (stateN : Nat) (latents : Array (BitVec w)) (lbs : Array Nat)
    (hstate : stateN ≤ latents.size)
    (hlbs : ∀ k, k < latents.size - stateN → 1 ≤ lbs.getD k 1 ∧ lbs.getD k 1 ≤ stateN + k) :
    let (state, body) := lookbackEncode stateN lbs latents
    lookbackDecodeRec state body body lbs (latents.size - stateN) = latents := by
  dsimp only [lookbackEncode]
  -- Prove stronger invariant: after `k ≤ latents.size - stateN` steps, `hist = latents.extract 0 (stateN + k)`.
  have hinv : ∀ k, k ≤ latents.size - stateN →
      lookbackDecodeRec (latents.extract 0 stateN)
        (Array.ofFn fun j : Fin (latents.size - stateN) =>
          let i := stateN + j.val
          let lb := lbs.getD j.val 1
          let prev := if lb ≤ i then latents.getD (i - lb) 0#w else 0#w
          toggle (latents[i]'(by omega) - prev))
        (Array.ofFn fun j : Fin (latents.size - stateN) =>
          let i := stateN + j.val
          let lb := lbs.getD j.val 1
          let prev := if lb ≤ i then latents.getD (i - lb) 0#w else 0#w
          toggle (latents[i]'(by omega) - prev))
        lbs k = latents.extract 0 (stateN + k) := by
    intro k hk
    induction k with
    | zero => simp [lookbackDecodeRec]
    | succ k' ih =>
      simp only [lookbackDecodeRec, ih (by omega), lookbackDecodeStep]
      have hk'_lt : k' < latents.size - stateN := by omega
      have hlb := hlbs k' hk'_lt
      have hsize : (latents.extract 0 (stateN + k')).size = stateN + k' := by
        simp [Array.size_extract]; omega
      have hprev_eq :
          (if lbs.getD k' 1 ≤ (latents.extract 0 (stateN + k')).size
           then (latents.extract 0 (stateN + k')).getD ((latents.extract 0 (stateN + k')).size - lbs.getD k' 1) 0#w
           else 0#w) =
          (if lbs.getD k' 1 ≤ stateN + k'
           then latents.getD (stateN + k' - lbs.getD k' 1) 0#w
           else 0#w) := by
        rw [hsize]
        simp only [hlb.2, ↓reduceIte]
        have hidx_lt : stateN + k' - lbs.getD k' 1 < stateN + k' := by omega
        have hidx_lt_lat : stateN + k' - lbs.getD k' 1 < latents.size := by omega
        generalize lbs.getD k' 1 = lb at hidx_lt hidx_lt_lat ⊢
        simp [Array.getD, hsize, hidx_lt, hidx_lt_lat, Array.getElem_extract]
      have hbody_get :
          (Array.ofFn fun j : Fin (latents.size - stateN) =>
            let i := stateN + j.val
            let lb := lbs.getD j.val 1
            let prev := if lb ≤ i then latents.getD (i - lb) 0#w else 0#w
            toggle (latents[i]'(by omega) - prev)).getD k' 0#w =
          toggle (latents[stateN + k']'(by omega) -
            (if lbs.getD k' 1 ≤ stateN + k' then latents.getD (stateN + k' - lbs.getD k' 1) 0#w else 0#w)) := by
        simp [Array.getD, hk'_lt]
      rw [hprev_eq, hbody_get, toggle_involutive, BitVec.sub_add_cancel]
      apply Array.ext
      · simp [Array.size_extract]; omega
      · intro idx h1 h2
        have hlen1 : idx < stateN + k' + 1 := by
          simp [Array.size_extract] at h1; omega
        by_cases hilt : idx < stateN + k'
        · rw [Array.getElem_push_lt (by rw [hsize]; exact hilt)]
          simp [Array.getElem_extract]
        · have heq : idx = stateN + k' := by omega
          rw [Array.getElem_push]
          simp [hsize, heq, Array.getElem_extract]
  have hfin := hinv (latents.size - stateN) (Nat.le_refl _)
  have hadd : stateN + (latents.size - stateN) = latents.size := by omega
  rw [hadd] at hfin
  rw [hfin]
  apply Array.ext
  · simp
  · intro i h1 h2; simp

-- ── 5. Grid Delta Extension (`src/delta/grid.zig`) ─────────────────────────

inductive GridPredictor where
  | plane
  | med
  deriving DecidableEq, Repr

/-- Grid predictor (`src/delta/grid.zig:30-42`):
    - `.plane`: `left + up - up_left`
    - `.med` (LOCO-I / JPEG-LS): clamps `plane` between `min(left, up)` and `max(left, up)`. -/
def gridPredict {w : Nat} (pred : GridPredictor) (left up upLeft : BitVec w) : BitVec w :=
  let plane := left + up - upLeft
  match pred with
  | .plane => plane
  | .med =>
    let lo := min left up
    let hi := max left up
    if hi ≤ upLeft then lo
    else if upLeft ≤ lo then hi
    else plane

/-- `neighbour(latents, i, d)` reads `0` before the page (`src/delta/grid.zig:45-47`). -/
def gridNeighbour {w : Nat} (arr : Array (BitVec w)) (i d : Nat) : BitVec w :=
  if d ≤ i then arr.getD (i - d) 0#w else 0#w

/-- Grid encode (`src/delta/grid.zig:70-105`): `res[i] = (x[i] - predict(left, up, upLeft)) + mid`. -/
def gridEncode {w : Nat} (pred : GridPredictor) (rowLen stride : Nat)
    (latents : Array (BitVec w)) : Array (BitVec w) :=
  Array.ofFn fun i : Fin latents.size =>
    let left := gridNeighbour latents i.val stride
    let up := gridNeighbour latents i.val rowLen
    let upLeft := gridNeighbour latents i.val (rowLen + stride)
    (latents[i.val] - gridPredict pred left up upLeft) + mid w

/-- Grid decode (`src/delta/grid.zig:216-319` & `src/test-model.zig:165-181`). -/
def gridDecodeStep {w : Nat} (pred : GridPredictor) (rowLen stride : Nat)
    (hist : Array (BitVec w)) (res : BitVec w) : Array (BitVec w) :=
  let i := hist.size
  let left := gridNeighbour hist i stride
  let up := gridNeighbour hist i rowLen
  let upLeft := gridNeighbour hist i (rowLen + stride)
  hist.push ((res + mid w) + gridPredict pred left up upLeft)

def gridDecodeRec {w : Nat} (pred : GridPredictor) (rowLen stride : Nat)
    (residuals : Array (BitVec w)) : Nat → Array (BitVec w)
  | 0 => #[]
  | k + 1 =>
    let h' := gridDecodeRec pred rowLen stride residuals k
    gridDecodeStep pred rowLen stride h' (residuals.getD k 0#w)

/-- **Grid Delta Extension Roundtrip Theorem** (`src/delta/grid.zig`):
    For BOTH `.plane` and `.med` predictors, ANY latent width `w > 0`, ANY valid
    `1 ≤ stride ≤ rowLen`, and ANY grid `latents`, `gridDecodeRec` recovers `latents`
    BIT FOR BIT! -/
theorem grid_roundtrip {w : Nat} (hw : 0 < w) (pred : GridPredictor) (rowLen stride : Nat)
    (hstride : 1 ≤ stride) (hrow : stride ≤ rowLen) (latents : Array (BitVec w)) :
    gridDecodeRec pred rowLen stride (gridEncode pred rowLen stride latents) latents.size = latents := by
  have hinv : ∀ k, k ≤ latents.size →
      gridDecodeRec pred rowLen stride (gridEncode pred rowLen stride latents) k =
        latents.extract 0 k := by
    intro k hk
    induction k with
    | zero => simp [gridDecodeRec]
    | succ k' ih =>
      simp only [gridDecodeRec, ih (by omega), gridDecodeStep]
      have hk'_lt : k' < latents.size := by omega
      have hsize : (latents.extract 0 k').size = k' := by simp [Array.size_extract]; omega
      have hneigh : ∀ d, 1 ≤ d → gridNeighbour (latents.extract 0 k') k' d = gridNeighbour latents k' d := by
        intro d hd
        unfold gridNeighbour
        by_cases hle : d ≤ k'
        · have hlt1 : k' - d < k' := by omega
          have hlt2 : k' - d < latents.size := by omega
          simp [hle, Array.getD, hsize, hlt1, hlt2, Array.getElem_extract]
        · simp [hle]
      rw [hsize, hneigh stride hstride, hneigh rowLen (by omega), hneigh (rowLen + stride) (by omega)]
      have hres_get : (gridEncode pred rowLen stride latents).getD k' 0#w =
          (latents[k'] - gridPredict pred (gridNeighbour latents k' stride)
            (gridNeighbour latents k' rowLen) (gridNeighbour latents k' (rowLen + stride))) + mid w := by
        simp [gridEncode, Array.getD, hk'_lt]
      rw [hres_get]
      have hcancel :
          ((latents[k'] - gridPredict pred (gridNeighbour latents k' stride)
              (gridNeighbour latents k' rowLen) (gridNeighbour latents k' (rowLen + stride))) + mid w + mid w) +
            gridPredict pred (gridNeighbour latents k' stride)
              (gridNeighbour latents k' rowLen) (gridNeighbour latents k' (rowLen + stride)) = latents[k'] := by
        let p := gridPredict pred (gridNeighbour latents k' stride)
            (gridNeighbour latents k' rowLen) (gridNeighbour latents k' (rowLen + stride))
        change (latents[k'] - p + mid w + mid w) + p = latents[k']
        rw [BitVec.add_assoc (latents[k'] - p) (mid w) (mid w), mid_add_mid hw, BitVec.add_zero, BitVec.sub_add_cancel]
      rw [hcancel]
      apply Array.ext
      · simp [Array.size_extract]
      · intro idx h1 h2
        have hlen1 : idx < k' + 1 := by simp [Array.size_extract] at h1; omega
        by_cases hilt : idx < k'
        · rw [Array.getElem_push_lt (by rw [hsize]; exact hilt)]
          simp [Array.getElem_extract]
        · have heq : idx = k' := by omega
          rw [Array.getElem_push]
          simp [hsize, heq, Array.getElem_extract]
  have hfin := hinv latents.size (Nat.le_refl _)
  rw [hfin]
  apply Array.ext
  · simp
  · intro i h1 h2; simp

/-- Sequential stride-1 `.plane` grid decoding on a slice `(residuals, ups, upLefts)` starting
    from `leftInit`. -/
def gridPlaneStride1Seq {w : Nat} (leftInit : BitVec w) :
    List (BitVec w × BitVec w × BitVec w) → List (BitVec w) × BitVec w
  | [] => ([], leftInit)
  | (res, up, upLeft) :: rest =>
    let decoded := (res + mid w) + (leftInit + up - upLeft)
    let (out, fin) := gridPlaneStride1Seq decoded rest
    (decoded :: out, fin)

/-- **Stride-1 `.plane` Vector + `inclusiveSum` Fast-Path Equivalence** (`src/delta/grid.zig:260-281`):
    splitting each row into a parallel pass `tmp[k] = (res[k] + mid) + up[k] - upLeft[k]`
    followed by `consecutive.inclusiveSum leftInit tmp` is BIT-FOR-BIT identical to
    sequential grid decoding! -/
theorem grid_plane_stride1_fast_eq_seq {w : Nat} (leftInit : BitVec w)
    (row : List (BitVec w × BitVec w × BitVec w)) :
    let tmp := row.map fun (res, up, upLeft) => (res + mid w) + up - upLeft
    inclusiveSum leftInit tmp = gridPlaneStride1Seq leftInit row := by
  induction row generalizing leftInit with
  | nil => rfl
  | cons triple rest ih =>
    rcases triple with ⟨res, up, upLeft⟩
    simp only [List.map_cons, inclusiveSum, gridPlaneStride1Seq]
    have hstep : leftInit + ((res + mid w) + up - upLeft) = (res + mid w) + (leftInit + up - upLeft) := by
      simp only [BitVec.sub_eq_add_neg]
      ac_rfl
    rw [hstep, ih]

end Pcodec.Deltas
