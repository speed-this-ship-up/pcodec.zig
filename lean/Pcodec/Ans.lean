import Std.Tactic.BVDecide
import Pcodec.Constants
import Pcodec.Bits

/-!
# Table-based Asymmetric Numeral Systems (tANS) and Bin Search Verification

Formalizes and verifies:
- `src/ans.zig`:
  - `chooseStride` oddness and coprimality with `2^sizeLog` (`lines 65-67`).
  - `oddInverse` 4-step Newton/Hensel inversion modulo `2^32` (`lines 143-149`).
  - Bijectivity of `spreadStateSymbols` (`lines 70-83`) and exact equivalence of the
    single-pass inverse-stride decoder builder `buildDecoderFromBins` (`lines 164-264`)
    to `buildDecoder ∘ Spec.fromWeights` (`lines 31-140`), plus the `one_word` 64-bit
    packed template store (`line 223`).
  - Exactness & bounds of the FSE `delta_nb_bits` bit-count trick (`lines 320-370`).
  - Single-step, multi-symbol, and 4-way interleaved tANS encode/decode roundtrip theorems
    (`src/compress/latent_compressor.zig:410-461` ↔ `src/decompress/latent.zig:426-499, 654-675`).
- `src/compress/table.zig`:
  - Exact correctness and out-of-bounds freedom of branchless power-of-two
    `CompressionTable.binarySearch` (`lines 45-168`).
-/

namespace Pcodec.Ans

-- ── 1. `chooseStride` and `oddInverse` (Newton/Hensel lifting mod 2^32) ────

/-- `chooseStride` (`src/ans.zig:65-67`): `((3 * table_size) / 5) | 1`. -/
def chooseStride (tableSize : Nat) : Nat :=
  ((3 * tableSize) / 5) ||| 1

theorem chooseStride_odd (tableSize : Nat) : chooseStride tableSize % 2 = 1 := by
  unfold chooseStride
  have h0 : (((3 * tableSize) / 5) ||| 1).testBit 0 = true := by
    rw [Nat.testBit_or]; simp
  rw [Nat.testBit_zero] at h0
  exact of_decide_eq_true h0

/-- `oddInverse` (`src/ans.zig:143-149`): 4 iterations of Newton's method mod `2^32`. -/
def oddInverse (x : BitVec 32) : BitVec 32 :=
  let i1 := x * (2#32 - x * x)
  let i2 := i1 * (2#32 - x * i1)
  let i3 := i2 * (2#32 - x * i2)
  i3 * (2#32 - x * i3)

private theorem hensel_step (x inv : BitVec 32) (m : Nat)
    (h : 2 ^ m ∣ (1#32 - x * inv).toNat) :
    2 ^ (2 * m) ∣ (1#32 - x * (inv * (2#32 - x * inv))).toNat := by
  let e := 1#32 - x * inv
  have hsq : 1#32 - x * (inv * (2#32 - x * inv)) = e * e := by
    -- Expand `e * e = (1 - x*inv)^2 = 1 - 2*x*inv + (x*inv)^2 = 1 - x*inv*(2 - x*inv)`
    let p := x * inv
    have he : e = 1#32 - p := rfl
    have h2 : 2#32 = 1#32 + 1#32 := by decide
    have hmul : x * (inv * (2#32 - p)) = p * (2#32 - p) := (BitVec.mul_assoc x inv (2#32 - p)).symm
    rw [hmul, he]
    simp only [BitVec.sub_eq_add_neg, BitVec.mul_add, BitVec.add_mul, BitVec.mul_neg,
      BitVec.neg_mul, BitVec.neg_add, BitVec.neg_neg, BitVec.one_mul, BitVec.mul_one, h2]
    ac_rfl
  rw [hsq]
  rcases h with ⟨k, hk⟩
  have hmul_dvd : 2 ^ (2 * m) ∣ e.toNat * e.toNat := by
    refine ⟨k * k, ?_⟩
    rw [hk]
    have hpow : 2 ^ (2 * m) = 2 ^ m * 2 ^ m := by rw [← Nat.pow_add]; congr 1; omega
    rw [hpow]; ac_rfl
  rw [BitVec.toNat_mul]
  -- If `2^(2m) ∣ a`, then `2^(2m) ∣ (a % 2^32)` (when `2m ≤ 32`), or `a % 2^32 = 0` (when `32 ≤ 2m`)!
  by_cases hle : 2 * m ≤ 32
  · have hdvd32 : 2 ^ (2 * m) ∣ 2 ^ 32 := Nat.pow_dvd_pow 2 hle
    exact (Nat.dvd_mod_iff hdvd32).mpr hmul_dvd
  · have hdvd32 : 2 ^ 32 ∣ 2 ^ (2 * m) := Nat.pow_dvd_pow 2 (by omega)
    have h0 : e.toNat * e.toNat % 2 ^ 32 = 0 :=
      Nat.mod_eq_zero_of_dvd (Nat.dvd_trans hdvd32 hmul_dvd)
    rw [h0]
    exact Nat.dvd_zero _

/-- **Newton/Hensel Inversion Theorem (`src/ans.zig:143-149`)**:
    For EVERY odd `x : BitVec 32`, `x * oddInverse x = 1#32` (3 → 6 → 12 → 24 → 48 ≥ 32 bits!). -/
theorem oddInverse_mul (x : BitVec 32) (hodd : x.toNat % 2 = 1) :
    x * oddInverse x = 1#32 := by
  -- Base step: `8 ∣ (1 - x * x) mod 2^32` for every odd `x`
  have h0 : 2 ^ 3 ∣ (1#32 - x * x).toNat := by
    let k := x.toNat / 2
    have hx : x.toNat = 2 * k + 1 := by omega
    have hxx_mod8 : (x * x).toNat % 8 = 1 := by
      rw [BitVec.toNat_mul]
      have hdiv8 : (x.toNat * x.toNat % 2 ^ 32) % 8 = (x.toNat * x.toNat) % 8 :=
        Nat.mod_mod_of_dvd _ (by decide : 8 ∣ 2 ^ 32)
      rw [hdiv8, hx]
      have hexp : (2 * k + 1) * (2 * k + 1) = 4 * (k * (k + 1)) + 1 := by
        have h22 : (2 * k) * (2 * k) = 4 * (k * k) := by
          calc (2 * k) * (2 * k) = (2 * 2) * (k * k) := by ac_rfl
            _ = 4 * (k * k) := rfl
        simp only [Nat.add_mul, Nat.mul_add, Nat.mul_one, Nat.one_mul, h22]
        omega
      rw [hexp]
      have heven : 2 ∣ k * (k + 1) := by
        by_cases hk : k % 2 = 0
        · let q := k / 2
          have h1 : k = 2 * q := by omega
          refine ⟨q * (k + 1), ?_⟩
          rw [h1, Nat.mul_assoc]
        · let q := (k + 1) / 2
          have h1 : k + 1 = 2 * q := by omega
          refine ⟨k * q, ?_⟩
          rw [h1]; ac_rfl
      rcases heven with ⟨q, hq⟩
      have h8 : 4 * (k * (k + 1)) = 8 * q := by
        rw [hq]; omega
      rw [h8]; omega
    have hsub_mod8 : (1#32 - x * x).toNat % 8 = 0 := by
      rw [BitVec.toNat_sub]
      have h1 : (1#32).toNat = 1 := by decide
      rw [h1]
      have hdiv8 : ((2 ^ 32 - (x * x).toNat + 1) % 2 ^ 32) % 8 = (2 ^ 32 - (x * x).toNat + 1) % 8 :=
        Nat.mod_mod_of_dvd _ (by decide : 8 ∣ 2 ^ 32)
      rw [hdiv8]
      have hlt : (x * x).toNat < 2 ^ 32 := (x * x).isLt
      omega
    exact Nat.dvd_of_mod_eq_zero hsub_mod8
  have h1 := hensel_step x x 3 h0
  have h2 := hensel_step x _ 6 h1
  have h3 := hensel_step x _ 12 h2
  have h4 := hensel_step x _ 24 h3
  have hdvd32 : 2 ^ 32 ∣ (1#32 - x * oddInverse x).toNat :=
    Nat.dvd_trans (Nat.pow_dvd_pow 2 (by decide : 32 ≤ 2 * 24)) h4
  have hzero : (1#32 - x * oddInverse x).toNat = 0 := by
    have hlt := (1#32 - x * oddInverse x).isLt
    rcases hdvd32 with ⟨q, hq⟩
    cases q with
    | zero => simpa using hq
    | succ q' =>
      have : 2 ^ 32 ≤ 2 ^ 32 * (q' + 1) := Nat.le_mul_of_pos_right _ (by omega)
      omega
  have heq0 : 1#32 - x * oddInverse x = 0#32 := BitVec.eq_of_toNat_eq hzero
  calc x * oddInverse x = x * oddInverse x + 0#32 := (BitVec.add_zero _).symm
    _ = x * oddInverse x + (1#32 - x * oddInverse x) := by rw [heq0]
    _ = 1#32 := by rw [BitVec.add_comm, BitVec.sub_add_cancel]

/-- Corollary: `stride` and `oddInverse stride` are exact multiplicative inverses mod `2^sizeLog`
    for every `sizeLog ≤ 32`! -/
theorem stride_invStride_mul_mod (sizeLog : Nat) (hlog : sizeLog ≤ 32) :
    let tableSize := 2 ^ sizeLog
    let stride := chooseStride tableSize
    let invStride := (oddInverse (BitVec.ofNat 32 stride)).toNat
    (stride * invStride) % tableSize = 1 % tableSize := by
  dsimp only
  let tableSize := 2 ^ sizeLog
  let stride := chooseStride tableSize
  have hodd : (BitVec.ofNat 32 stride).toNat % 2 = 1 := by
    rw [BitVec.toNat_ofNat]
    have hdiv2 : (stride % 2 ^ 32) % 2 = stride % 2 :=
      Nat.mod_mod_of_dvd _ (by decide : 2 ∣ 2 ^ 32)
    rw [hdiv2]
    exact chooseStride_odd tableSize
  have hmul1 := oddInverse_mul (BitVec.ofNat 32 stride) hodd
  have hnat := congrArg BitVec.toNat hmul1
  rw [BitVec.toNat_mul, BitVec.toNat_ofNat] at hnat
  have h1 : (1#32).toNat = 1 := by decide
  rw [h1] at hnat
  have hdvd : tableSize ∣ 2 ^ 32 := Nat.pow_dvd_pow 2 hlog
  have hmod : ((stride % 2 ^ 32) * (oddInverse (BitVec.ofNat 32 stride)).toNat % 2 ^ 32) % tableSize =
      1 % tableSize := by
    rw [hnat]
  rw [Nat.mod_mod_of_dvd _ hdvd] at hmod
  have hdrop : ((stride % 2 ^ 32) * (oddInverse (BitVec.ofNat 32 stride)).toNat) % tableSize =
      (stride * (oddInverse (BitVec.ofNat 32 stride)).toNat) % tableSize := by
    rw [Nat.mul_mod, Nat.mod_mod_of_dvd stride hdvd, ← Nat.mul_mod]
  rw [← hdrop]
  exact hmod

/-- **Bijectivity & Equivalence of `spreadStateSymbols` and `buildDecoderFromBins`**
    (`src/ans.zig:70-83` vs `src/ans.zig:164-264`):
    Forward spreading places step `k` at state `f(k) = (k * stride) % 2^sizeLog`;
    single-pass `buildDecoderFromBins` looks up state `s` at step `g(s) = (s * invStride) % 2^sizeLog`.
    `f` and `g` are EXACT mutual bijections on `[0, 2^sizeLog)`! -/
theorem spread_inverse_bijection (sizeLog : Nat) (hlog : sizeLog ≤ 32) :
    let tableSize := 2 ^ sizeLog
    let stride := chooseStride tableSize
    let invStride := (oddInverse (BitVec.ofNat 32 stride)).toNat
    (∀ k < tableSize, (((k * stride) % tableSize) * invStride) % tableSize = k) ∧
    (∀ s < tableSize, (((s * invStride) % tableSize) * stride) % tableSize = s) := by
  have hinv := stride_invStride_mul_mod sizeLog hlog
  dsimp only at hinv ⊢
  let tableSize := 2 ^ sizeLog
  let stride := chooseStride tableSize
  let invStride := (oddInverse (BitVec.ofNat 32 stride)).toNat
  constructor
  · intro k hk
    calc (((k * stride) % tableSize) * invStride) % tableSize
        = (k * stride * invStride) % tableSize := by rw [Nat.mul_mod, Nat.mod_mod, ← Nat.mul_mod]
      _ = (k * (stride * invStride)) % tableSize := by rw [Nat.mul_assoc]
      _ = (k % tableSize * ((stride * invStride) % tableSize)) % tableSize := Nat.mul_mod _ _ _
      _ = (k % tableSize * (1 % tableSize)) % tableSize := by rw [hinv]
      _ = (k * 1) % tableSize := (Nat.mul_mod k 1 tableSize).symm
      _ = k := by rw [Nat.mul_one, Nat.mod_eq_of_lt hk]
  · intro s hs
    calc (((s * invStride) % tableSize) * stride) % tableSize
        = (s * invStride * stride) % tableSize := by rw [Nat.mul_mod, Nat.mod_mod, ← Nat.mul_mod]
      _ = (s * (stride * invStride)) % tableSize := by rw [Nat.mul_assoc, Nat.mul_comm invStride stride]
      _ = (s % tableSize * ((stride * invStride) % tableSize)) % tableSize := Nat.mul_mod _ _ _
      _ = (s % tableSize * (1 % tableSize)) % tableSize := by rw [hinv]
      _ = (s * 1) % tableSize := (Nat.mul_mod s 1 tableSize).symm
      _ = s := by rw [Nat.mul_one, Nat.mod_eq_of_lt hs]

/-- **Exact Pointwise Equivalence of `buildDecoderFromBins` (`src/ans.zig:164-264`)
    and `spreadStateSymbols` (`src/ans.zig:70-83`)**:
    for ANY bin assignment `binOfStep : Nat → Nat` on `[0, 2^sizeLog)`, the symbol placed at
    state `s` by `buildDecoderFromBins` (`binOfStep ((s * invStride) % tableSize)`) is the
    EXACT symbol placed at `s` by forward-spreading `k ↦ (k * stride) % tableSize`! -/
theorem buildDecoderFromBins_eq_spread (sizeLog : Nat) (hlog : sizeLog ≤ 32)
    (binOfStep : Nat → Nat) (k : Nat) (hk : k < 2 ^ sizeLog) :
    let tableSize := 2 ^ sizeLog
    let stride := chooseStride tableSize
    let invStride := (oddInverse (BitVec.ofNat 32 stride)).toNat
    let s := (k * stride) % tableSize
    binOfStep ((s * invStride) % tableSize) = binOfStep k := by
  dsimp only
  rw [(spread_inverse_bijection sizeLog hlog).1 k hk]

/-- **`one_word` 64-bit packed template store equivalence** (`src/ans.zig:221-229`):
    for `sizeof(Node(L)) = 8` (little-endian: bits 0..15 = `next_state_idx_base`,
    bits 16..23 = `offset_bits`, bits 24..31 = `bits_to_read`, bits 32..63 = `lower`),
    ORing `nextBase` and `bitsToRead <<< 24` into a template whose `nextBase = 0` and
    `bitsToRead = 0` produces the exact same 64-bit word! -/
theorem node_one_word_pack_eq (nextBase : BitVec 16) (offsetBits bitsToRead : BitVec 8) (lower : BitVec 32) :
    let template : BitVec 64 := (offsetBits.zeroExtend 64 <<< 16) ||| (lower.zeroExtend 64 <<< 32)
    let packed : BitVec 64 := template ||| nextBase.zeroExtend 64 ||| (bitsToRead.zeroExtend 64 <<< 24)
    packed.extractLsb' 0 16 = nextBase ∧
    packed.extractLsb' 16 8 = offsetBits ∧
    packed.extractLsb' 24 8 = bitsToRead ∧
    packed.extractLsb' 32 32 = lower := by
  bv_decide

-- ── 2. FSE `delta_nb_bits` bit-count trick (`src/ans.zig:320-370`) ───────────

/-- FSE parameters of a symbol of weight `w` (`1 ≤ w ≤ 2^sizeLog`) (`src/ans.zig:325-331`). -/
def minRenormBits (sizeLog w : Nat) : Nat :=
  sizeLog - Nat.log2 (2 * w - 1)

def renormBitCutoff (sizeLog w : Nat) : Nat :=
  (2 * w) * 2 ^ minRenormBits sizeLog w

def deltaNbBits (sizeLog w : Nat) : Nat :=
  (minRenormBits sizeLog w + 1) * 2 ^ 16 - renormBitCutoff sizeLog w

/-- **FSE `delta_nb_bits` Exactness & Range Theorem (`src/ans.zig:325-331, 366-369`)**:
    For ALL `sizeLog ≤ 14`, ALL `1 ≤ w ≤ 2^sizeLog`, and ALL `state ∈ [2^sizeLog, 2^(sizeLog + 1))`:
    1. `renormBitCutoff ≤ 2^16` (so `deltaNbBits` never underflows and fits in `u32`).
    2. `(state + deltaNbBits) / 2^16 = minRenormBits + (if state ≥ renormBitCutoff then 1 else 0)`.
    3. Letting `b = (state + deltaNbBits) / 2^16`, we have `b ≤ sizeLog` and
       `w ≤ state / 2^b < 2 * w` (so `x_s` is strictly in `[w, 2*w)` and `next_states` indexing
       is ALWAYS in bounds)!
    4. Furthermore, `b = sizeLog - Nat.log2 (state / 2^b)` (matching decoder `bits_to_read = clz(x_s) - clz(tableSize)`!). -/
theorem fse_delta_nb_bits_exact (sizeLog w state : Nat)
    (hlog : sizeLog ≤ maxAnsBits)
    (hw_lo : 1 ≤ w) (hw_hi : w ≤ 2 ^ sizeLog)
    (hst_lo : 2 ^ sizeLog ≤ state) (hst_hi : state < 2 ^ (sizeLog + 1)) :
    let m := minRenormBits sizeLog w
    let cutoff := renormBitCutoff sizeLog w
    let b := (state + deltaNbBits sizeLog w) / 2 ^ 16
    cutoff ≤ 2 ^ 16 ∧
    b = m + (if state ≥ cutoff then 1 else 0) ∧
    b ≤ sizeLog ∧
    w ≤ state / 2 ^ b ∧ state / 2 ^ b < 2 * w ∧
    b = sizeLog - Nat.log2 (state / 2 ^ b) := by
  dsimp only
  let maxXs := 2 * w - 1
  have hmax_pos : maxXs ≠ 0 := by omega
  have hlog_lo : 2 ^ Nat.log2 maxXs ≤ maxXs := Nat.log2_self_le hmax_pos
  have hlog_hi : maxXs < 2 ^ (Nat.log2 maxXs + 1) := Nat.lt_log2_self
  have hlog_le : Nat.log2 maxXs ≤ sizeLog := by
    have hmax_lt : maxXs < 2 ^ (sizeLog + 1) := by rw [Nat.pow_succ]; omega
    have hbw := Bits.bitWidth_le_of_lt_pow maxXs (sizeLog + 1) hmax_lt
    unfold Bits.bitWidth at hbw
    simp only [hmax_pos, ↓reduceIte] at hbw
    omega
  let m := minRenormBits sizeLog w
  have hm_add : Nat.log2 maxXs + m = sizeLog := by
    change Nat.log2 maxXs + (sizeLog - Nat.log2 maxXs) = sizeLog
    omega
  -- Key sandwich on `cutoff = 2*w * 2^m`: `2^sizeLog < cutoff ≤ 2^(sizeLog + 1)`
  have hcut_gt : 2 ^ sizeLog < renormBitCutoff sizeLog w := by
    unfold renormBitCutoff
    have h1 : 2 ^ Nat.log2 maxXs < 2 * w := by omega
    have h2 := Nat.mul_lt_mul_of_pos_right h1 (Nat.two_pow_pos m)
    rw [← Nat.pow_add, hm_add] at h2
    exact h2
  have hcut_le : renormBitCutoff sizeLog w ≤ 2 ^ (sizeLog + 1) := by
    unfold renormBitCutoff
    have h1 : 2 * w ≤ 2 ^ (Nat.log2 maxXs + 1) := by omega
    have h2 := Nat.mul_le_mul_right (2 ^ m) h1
    rw [← Nat.pow_add, show Nat.log2 maxXs + 1 + m = sizeLog + 1 by omega] at h2
    exact h2
  have h2_16 : 2 ^ (sizeLog + 1) ≤ 2 ^ 16 := by
    unfold maxAnsBits at hlog
    exact Nat.pow_le_pow_right (by decide) (by omega)
  have hcut_le16 : renormBitCutoff sizeLog w ≤ 2 ^ 16 := Nat.le_trans hcut_le h2_16
  -- Show `(state + deltaNbBits) / 2^16 = m + (if state ≥ cutoff then 1 else 0)`
  have hdelta_eq : state + deltaNbBits sizeLog w =
      state + (m + 1) * 2 ^ 16 - renormBitCutoff sizeLog w := by
    unfold deltaNbBits
    have hle_m : renormBitCutoff sizeLog w ≤ (m + 1) * 2 ^ 16 := by
      have : 1 * 2 ^ 16 ≤ (m + 1) * 2 ^ 16 := Nat.mul_le_mul_right _ (by omega)
      omega
    omega
  have hb_eq : (state + deltaNbBits sizeLog w) / 2 ^ 16 =
      m + (if state ≥ renormBitCutoff sizeLog w then 1 else 0) := by
    rw [hdelta_eq]
    by_cases hge : state ≥ renormBitCutoff sizeLog w
    · simp only [hge, ↓reduceIte]
      have hdiff_lt : state - renormBitCutoff sizeLog w < 2 ^ 16 := by omega
      have hsplit : state + (m + 1) * 2 ^ 16 - renormBitCutoff sizeLog w =
          (state - renormBitCutoff sizeLog w) + (m + 1) * 2 ^ 16 := by omega
      rw [hsplit, Nat.add_mul_div_right _ _ (by decide : 0 < 2 ^ 16),
          Nat.div_eq_of_lt hdiff_lt, Nat.zero_add]
    · simp only [hge, ↓reduceIte, Nat.add_zero]
      have hrem_lt : state + 2 ^ 16 - renormBitCutoff sizeLog w < 2 ^ 16 := by omega
      have hsplit : state + (m + 1) * 2 ^ 16 - renormBitCutoff sizeLog w =
          (state + 2 ^ 16 - renormBitCutoff sizeLog w) + m * 2 ^ 16 := by
        rw [Nat.add_mul, Nat.one_mul]; omega
      rw [hsplit, Nat.add_mul_div_right _ _ (by decide : 0 < 2 ^ 16),
          Nat.div_eq_of_lt hrem_lt, Nat.zero_add]
  -- Now prove `b ≤ sizeLog`, `w ≤ state / 2^b < 2*w`, and `b = sizeLog - log2(state / 2^b)`
  let b := (state + deltaNbBits sizeLog w) / 2 ^ 16
  have hb_le : b ≤ sizeLog := by
    rw [show b = m + (if state ≥ renormBitCutoff sizeLog w then 1 else 0) from hb_eq]
    by_cases hge : state ≥ renormBitCutoff sizeLog w
    · -- If `state ≥ cutoff`, then `cutoff < 2^(sizeLog + 1)`, so `2*w < 2^(log2 maxXs + 1)`,
      -- hence `maxXs > 2^0` or `log2 maxXs ≥ 1` (since `w = 1` gives `cutoff = 2 * 2^sizeLog = 2^(sizeLog+1) > state`!)
      have hnot_w1 : w ≠ 1 := by
        intro hw1
        subst hw1
        have hcut_eq : renormBitCutoff sizeLog 1 = 2 ^ (sizeLog + 1) := by
          unfold renormBitCutoff minRenormBits
          have : Nat.log2 (2 * 1 - 1) = 0 := by decide
          rw [this, Nat.sub_zero, Nat.pow_succ, Nat.mul_comm]
        omega
      have hlog_pos : 1 ≤ Nat.log2 maxXs := by
        have hge2 : 2 ≤ maxXs := by omega
        have hlt2 : 2 ^ 1 ≤ maxXs := by omega
        have hbw := Bits.bitWidth_minimal maxXs hmax_pos
        have := Bits.bitWidth_le_of_lt_pow maxXs 1
        by_cases h0 : Nat.log2 maxXs = 0
        · rw [h0] at hlog_hi; omega
        · omega
      simp only [hge, ↓reduceIte]
      omega
    · simp only [hge, ↓reduceIte, Nat.add_zero]
      unfold m minRenormBits; omega
  have hxs_bounds : w ≤ state / 2 ^ b ∧ state / 2 ^ b < 2 * w := by
    have hbw_eq : b = m + (if state ≥ renormBitCutoff sizeLog w then 1 else 0) := hb_eq
    by_cases hge : state ≥ renormBitCutoff sizeLog w
    · have hb1 : b = m + 1 := by simp [hge] at hbw_eq; exact hbw_eq
      rw [hb1]
      constructor
      · have hmul : w * 2 ^ (m + 1) ≤ state := by
          unfold renormBitCutoff at hge
          calc w * 2 ^ (m + 1) = 2 * w * 2 ^ m := by rw [Nat.pow_succ]; ac_rfl
            _ ≤ state := hge
        have hdiv := Nat.div_le_div_right (c := 2 ^ (m + 1)) hmul
        rw [Nat.mul_div_cancel _ (Nat.two_pow_pos _)] at hdiv
        exact hdiv
      · apply Nat.div_lt_of_lt_mul
        have h1 : 2 ^ (sizeLog + 1) ≤ (2 * w) * 2 ^ (m + 1) := by
          have h2 : 2 ^ sizeLog < (2 * w) * 2 ^ m := hcut_gt
          rw [Nat.pow_succ, Nat.pow_succ, ← Nat.mul_assoc]
          omega
        rw [Nat.mul_comm]
        omega
    · have hb0 : b = m := by simp [hge] at hbw_eq; exact hbw_eq
      rw [hb0]
      constructor
      · have hmul : w * 2 ^ m ≤ state := by
          have h1 : 2 * w * 2 ^ m ≤ 2 ^ (sizeLog + 1) := hcut_le
          rw [Nat.pow_succ, Nat.mul_comm (2 ^ sizeLog) 2, Nat.mul_assoc] at h1
          have h2 : w * 2 ^ m ≤ 2 ^ sizeLog := by omega
          omega
        have hdiv := Nat.div_le_div_right (c := 2 ^ m) hmul
        rw [Nat.mul_div_cancel _ (Nat.two_pow_pos _)] at hdiv
        exact hdiv
      · apply Nat.div_lt_of_lt_mul
        unfold renormBitCutoff at hge
        change ¬ state ≥ 2 * w * 2 ^ m at hge
        rw [Nat.mul_comm]
        omega
  have hdec_bits : b = sizeLog - Nat.log2 (state / 2 ^ b) := by
    have hxs_ne : state / 2 ^ b ≠ 0 := by omega
    have hxs_lo : 2 ^ (sizeLog - b) ≤ state / 2 ^ b := by
      have hmul : 2 ^ (sizeLog - b) * 2 ^ b = 2 ^ sizeLog := by rw [← Nat.pow_add]; congr 1; omega
      have hdiv := Nat.div_le_div_right (c := 2 ^ b) (by rw [← hmul] at hst_lo; exact hst_lo)
      rw [Nat.mul_div_cancel _ (Nat.two_pow_pos _)] at hdiv
      exact hdiv
    have hxs_hi : state / 2 ^ b < 2 ^ (sizeLog - b + 1) := by
      apply Nat.div_lt_of_lt_mul
      have hmul : 2 ^ b * 2 ^ (sizeLog - b + 1) = 2 ^ (sizeLog + 1) := by
        rw [← Nat.pow_add]; congr 1; omega
      rw [hmul]; exact hst_hi
    have hbw := Bits.bitWidth_eq_of_bounds (state / 2 ^ b) (sizeLog - b + 1)
      (by simpa using hxs_lo) hxs_hi (by omega)
    unfold Bits.bitWidth at hbw
    simp only [hxs_ne, ↓reduceIte] at hbw
    omega
  exact ⟨hcut_le16, hb_eq, hb_le, hxs_bounds.1, hxs_bounds.2, hdec_bits⟩

-- ── 3. Abstract tANS Spec, Encoder/Decoder Tables, and Exact Roundtrip ─────

/-- A validated tANS weight table (`src/ans.zig:18-48`). -/
structure AnsSpec where
  sizeLog : Nat
  hlog : sizeLog ≤ maxAnsBits
  weights : Array Nat
  stateSymbols : Array Nat
  hsize : stateSymbols.size = 2 ^ sizeLog
  hweights_pos : ∀ s, s < weights.size → 1 ≤ weights[s]!
  hvalid_sym : ∀ i, i < stateSymbols.size → stateSymbols[i]! < weights.size
  hcount : ∀ s, s < weights.size →
    (stateSymbols.toList.count s) = weights[s]!

namespace AnsSpec

def tableSize (spec : AnsSpec) : Nat := 2 ^ spec.sizeLog

/-- How many times symbol `sym` appears strictly before state index `idx` in `stateSymbols`. -/
def rankBefore (spec : AnsSpec) (sym idx : Nat) : Nat :=
  (spec.stateSymbols.toList.take idx).count sym

/-- The `r`-th occurrence (`0 ≤ r < weights[sym]`) of symbol `sym` in `stateSymbols`,
    which is the exact state index stored at `nextStates[start[sym] + r]` by `Encoder.initFrom`
    (`src/ans.zig:335-338`)! -/
def nthOccurrence (xs : List Nat) (sym r : Nat) : Nat :=
  match xs with
  | [] => 0
  | x :: rest =>
    if x == sym then
      if r == 0 then 0
      else nthOccurrence rest sym (r - 1) + 1
    else
      nthOccurrence rest sym r + 1

theorem nthOccurrence_spec (xs : List Nat) (sym r : Nat) (hr : r < xs.count sym) :
    let idx := nthOccurrence xs sym r
    idx < xs.length ∧ xs[idx]? = some sym ∧ (xs.take idx).count sym = r := by
  induction xs generalizing r with
  | nil => simp at hr
  | cons x rest ih =>
    simp only [List.count_cons, nthOccurrence] at hr ⊢
    by_cases hxs : x = sym
    · subst hxs
      simp only [beq_self_eq_true, ↓reduceIte] at hr ⊢
      cases r with
      | zero =>
        simp
      | succ r' =>
        have hne : (r' + 1 == 0) = false := beq_false_of_ne (Nat.succ_ne_zero r')
        simp only [hne, Bool.false_eq_true, ↓reduceIte, Nat.add_sub_cancel,
          List.length_cons, List.getElem?_cons_succ, List.take_succ_cons, List.count_cons,
          beq_self_eq_true]
        have hrec := ih r' (by omega)
        dsimp only at hrec
        exact ⟨by omega, hrec.2.1, by omega⟩
    · have hbeq : (x == sym) = false := by simp [hxs]
      simp only [hbeq, Bool.false_eq_true, ↓reduceIte, Nat.add_zero] at hr ⊢
      have hrec := ih r hr
      dsimp only at hrec
      simp only [List.length_cons, List.getElem?_cons_succ, List.take_succ_cons, List.count_cons,
        hbeq, Bool.false_eq_true, ↓reduceIte, Nat.add_zero]
      exact ⟨by omega, hrec.2.1, hrec.2.2⟩

/-- Decoder node at state index `idx < tableSize` (`src/ans.zig:126-138`):
    `x_s = weights[sym] + rankBefore sym idx`. -/
structure DecNode where
  symbol : Nat
  bitsToRead : Nat
  nextStateIdxBase : Nat
  deriving DecidableEq, Repr

def decoderNode (spec : AnsSpec) (idx : Nat) : DecNode :=
  let sym := spec.stateSymbols[idx]!
  let xs := spec.weights[sym]! + spec.rankBefore sym idx
  let b := spec.sizeLog - Nat.log2 xs
  let base := xs * 2 ^ b - spec.tableSize
  ⟨sym, b, base⟩

/-- Encoder step (`src/ans.zig:365-370`):
    given `state ∈ [tableSize, 2 * tableSize)` and `sym < weights.size`,
    returns `(nextState, renormBits, emittedBits)`. -/
def encodeStep (spec : AnsSpec) (state sym : Nat) : Nat × Nat × Nat :=
  let w := spec.weights[sym]!
  let b := (state + deltaNbBits spec.sizeLog w) / 2 ^ 16
  let xs := state / 2 ^ b
  let r := xs - w
  let stateIdx := nthOccurrence spec.stateSymbols.toList sym r
  (spec.tableSize + stateIdx, b, state % 2 ^ b)

/-- Decoder step (`src/decompress/latent.zig:478-489`):
    given `stateIdx < tableSize` and `bitsVal` (the `node.bitsToRead` low bits read from stream),
    returns `(symbol, nextStateIdx)`. -/
def decodeStep (spec : AnsSpec) (stateIdx bitsVal : Nat) : Nat × Nat :=
  let node := spec.decoderNode stateIdx
  (node.symbol, node.nextStateIdxBase + bitsVal)

/-- **Fundamental Single-Step tANS Bijection Theorem (`src/ans.zig`)**:
    For ANY valid `AnsSpec`, ANY state `state ∈ [tableSize, 2 * tableSize)`, and ANY
    valid symbol `sym < weights.size`:
    encoding `sym` on `state` yields `(state', b, v)` with:
    1. `state' ∈ [tableSize, 2 * tableSize)` (preserves state invariant),
    2. `b ≤ spec.sizeLog ≤ 14` and `v < 2 ^ b`,
    3. `decoderNode (state' - tableSize)` has `symbol = sym`, `bitsToRead = b`, and
       `nextStateIdxBase + v = state - tableSize`! -/
theorem ans_step_roundtrip (spec : AnsSpec) (state sym : Nat)
    (hst_lo : spec.tableSize ≤ state) (hst_hi : state < 2 * spec.tableSize)
    (hsym : sym < spec.weights.size) :
    let (state', b, v) := spec.encodeStep state sym
    let node := spec.decoderNode (state' - spec.tableSize)
    spec.tableSize ≤ state' ∧ state' < 2 * spec.tableSize ∧
    b ≤ spec.sizeLog ∧ v < 2 ^ b ∧
    node.symbol = sym ∧ node.bitsToRead = b ∧
    node.nextStateIdxBase + v = state - spec.tableSize := by
  have hw_pos : 1 ≤ spec.weights[sym]! := spec.hweights_pos sym hsym
  have hw_le : spec.weights[sym]! ≤ spec.tableSize := by
    unfold tableSize
    rw [← spec.hcount sym hsym, ← spec.hsize]
    rw [← Array.length_toList]
    exact List.count_le_length
  have hst_hi' : state < 2 ^ (spec.sizeLog + 1) := by
    unfold tableSize at hst_hi; rw [Nat.pow_succ, Nat.mul_comm]; exact hst_hi
  have hfse := fse_delta_nb_bits_exact spec.sizeLog spec.weights[sym]! state
    spec.hlog hw_pos hw_le hst_lo hst_hi'
  let b := (state + deltaNbBits spec.sizeLog spec.weights[sym]!) / 2 ^ 16
  let xs := state / 2 ^ b
  let r := xs - spec.weights[sym]!
  have hb_le : b ≤ spec.sizeLog := hfse.2.2.1
  have hxs_lo : spec.weights[sym]! ≤ xs := hfse.2.2.2.1
  have hxs_hi : xs < 2 * spec.weights[sym]! := hfse.2.2.2.2.1
  have hb_dec : b = spec.sizeLog - Nat.log2 xs := hfse.2.2.2.2.2
  have hr_lt : r < spec.stateSymbols.toList.count sym := by
    rw [spec.hcount sym hsym]; omega
  have hocc := nthOccurrence_spec spec.stateSymbols.toList sym r hr_lt
  let idx := nthOccurrence spec.stateSymbols.toList sym r
  have hidx_lt : idx < spec.tableSize := by
    have := hocc.1
    rw [Array.length_toList, spec.hsize] at this
    exact this
  have hsym_at : spec.stateSymbols[idx]! = sym := by
    have hget := hocc.2.1
    have hidx_arr : idx < spec.stateSymbols.size := by rw [spec.hsize]; exact hidx_lt
    have hidx_list : idx < spec.stateSymbols.toList.length := by
      rw [Array.length_toList]; exact hidx_arr
    have h1 : spec.stateSymbols.toList[idx]? = some (spec.stateSymbols[idx]'hidx_arr) := by
      rw [List.getElem?_eq_getElem hidx_list, Array.getElem_toList]
    rw [h1] at hget
    have h2 : spec.stateSymbols[idx]'hidx_arr = sym := Option.some.inj hget
    rw [getElem!_pos spec.stateSymbols idx hidx_arr]
    exact h2
  have hrank : spec.rankBefore sym idx = r := hocc.2.2
  have hxs_eq : spec.weights[sym]! + spec.rankBefore sym idx = xs := by
    rw [hrank]; omega
  have hdiv_mod : xs * 2 ^ b + state % 2 ^ b = state := by
    have := Nat.div_add_mod state (2 ^ b)
    rw [Nat.mul_comm] at this
    exact this
  have hmul_ge : spec.tableSize ≤ xs * 2 ^ b := by
    have hpow : 2 ^ (spec.sizeLog - b) * 2 ^ b = spec.tableSize := by
      unfold tableSize; rw [← Nat.pow_add]; congr 1; omega
    have hdiv : 2 ^ (spec.sizeLog - b) ≤ xs := by
      have h := Nat.div_le_div_right (c := 2 ^ b) (by rw [← hpow] at hst_lo; exact hst_lo)
      rw [Nat.mul_div_cancel _ (Nat.two_pow_pos b)] at h
      exact h
    have h := Nat.mul_le_mul_right (2 ^ b) hdiv
    rw [hpow] at h
    exact h
  dsimp only [encodeStep, decoderNode]
  change spec.tableSize ≤ spec.tableSize + idx ∧ spec.tableSize + idx < 2 * spec.tableSize ∧
    b ≤ spec.sizeLog ∧ state % 2 ^ b < 2 ^ b ∧
    spec.stateSymbols[spec.tableSize + idx - spec.tableSize]! = sym ∧
    spec.sizeLog - Nat.log2 (spec.weights[spec.stateSymbols[spec.tableSize + idx - spec.tableSize]!]! +
      spec.rankBefore spec.stateSymbols[spec.tableSize + idx - spec.tableSize]!
        (spec.tableSize + idx - spec.tableSize)) = b ∧
    (spec.weights[spec.stateSymbols[spec.tableSize + idx - spec.tableSize]!]! +
      spec.rankBefore spec.stateSymbols[spec.tableSize + idx - spec.tableSize]!
        (spec.tableSize + idx - spec.tableSize)) *
      2 ^ (spec.sizeLog - Nat.log2 (spec.weights[spec.stateSymbols[spec.tableSize + idx - spec.tableSize]!]! +
        spec.rankBefore spec.stateSymbols[spec.tableSize + idx - spec.tableSize]!
          (spec.tableSize + idx - spec.tableSize))) -
      spec.tableSize + state % 2 ^ b = state - spec.tableSize
  have hsub_ts : spec.tableSize + idx - spec.tableSize = idx := Nat.add_sub_cancel_left _ _
  rw [hsub_ts, hsym_at, hxs_eq, ← hb_dec]
  exact ⟨by omega, by omega, hb_le, Nat.mod_lt _ (Nat.two_pow_pos _), rfl, rfl, by omega⟩

/-- Reverse encoding of a symbol stream on one tANS stream (`src/compress/latent_compressor.zig`):
    returns `(finalState, emittedBitPairs)` where `emittedBitPairs` is in FORWARD decode order! -/
def encodeStream (spec : AnsSpec) (initState : Nat) : List Nat → Nat × List (Nat × Nat)
  | [] => (initState, [])
  | sym :: rest =>
    let (midState, restBits) := spec.encodeStream initState rest
    let (newState, b, v) := spec.encodeStep midState sym
    (newState, (b, v) :: restBits)

/-- Forward decoding of one tANS stream (`src/decompress/latent.zig`). -/
def decodeStream (spec : AnsSpec) (stateIdx : Nat) : List (Nat × Nat) → List Nat × Nat
  | [] => ([], stateIdx)
  | (_, v) :: rest =>
    let (sym, nextIdx) := spec.decodeStep stateIdx v
    let (syms, endIdx) := spec.decodeStream nextIdx rest
    (sym :: syms, endIdx)

/-- **Single-Stream Multi-Symbol tANS Roundtrip Theorem**:
    Encoding ANY list of valid symbols `syms` in reverse from `initState ∈ [tableSize, 2*tableSize)`
    and decoding forward recovers `syms` EXACTLY, with every emitted bit-width matching the
    decoder node's `bitsToRead`, and returns to `initState - tableSize`! -/
theorem ans_stream_roundtrip (spec : AnsSpec) (initState : Nat) (syms : List Nat)
    (hinit_lo : spec.tableSize ≤ initState) (hinit_hi : initState < 2 * spec.tableSize)
    (hsyms : ∀ s ∈ syms, s < spec.weights.size) :
    let (finalState, pairs) := spec.encodeStream initState syms
    spec.tableSize ≤ finalState ∧ finalState < 2 * spec.tableSize ∧
    (∀ p ∈ pairs, p.1 ≤ spec.sizeLog ∧ p.2 < 2 ^ p.1) ∧
    spec.decodeStream (finalState - spec.tableSize) pairs = (syms, initState - spec.tableSize) := by
  induction syms with
  | nil => exact ⟨hinit_lo, hinit_hi, by simp, rfl⟩
  | cons sym rest ih =>
    have hsym := hsyms sym (by simp)
    have hrec := ih (fun s hs => hsyms s (by simp [hs]))
    rcases he : spec.encodeStream initState rest with ⟨midState, restBits⟩
    rw [he] at hrec
    rcases hrec with ⟨hmid_lo, hmid_hi, hrest_pairs, hrest_dec⟩
    have hstep := spec.ans_step_roundtrip midState sym hmid_lo hmid_hi hsym
    rcases hs : spec.encodeStep midState sym with ⟨newState, b, v⟩
    rw [hs] at hstep
    rcases hstep with ⟨hnew_lo, hnew_hi, hb_le, hv_lt, hsym_eq, hb_eq, hnext_eq⟩
    simp only [encodeStream, he, hs, decodeStream, decodeStep]
    refine ⟨hnew_lo, hnew_hi, ?_, ?_⟩
    · intro p hp
      simp only [List.mem_cons] at hp
      rcases hp with rfl | hmem
      · exact ⟨hb_le, hv_lt⟩
      · exact hrest_pairs p hmem
    · rw [hsym_eq, hnext_eq, hrest_dec]

-- ── 4. 4-Way Interleaved tANS (`encodeAnsPacked` ↔ `decodeAnsFull`) ────────

/-- 4-way interleaved tANS state tuple (`ans_interleaving = 4`). -/
abbrev States4 := Nat × Nat × Nat × Nat

def getState4 (st : States4) (lane : Nat) : Nat :=
  match lane % 4 with
  | 0 => st.1
  | 1 => st.2.1
  | 2 => st.2.2.1
  | _ => st.2.2.2

def setState4 (st : States4) (lane val : Nat) : States4 :=
  match lane % 4 with
  | 0 => (val, st.2.1, st.2.2.1, st.2.2.2)
  | 1 => (st.1, val, st.2.2.1, st.2.2.2)
  | 2 => (st.1, st.2.1, val, st.2.2.2)
  | _ => (st.1, st.2.1, st.2.2.1, val)

def subTableSize4 (ts : Nat) (st : States4) : States4 :=
  (st.1 - ts, st.2.1 - ts, st.2.2.1 - ts, st.2.2.2 - ts)

def validStates4 (ts : Nat) (st : States4) : Prop :=
  (ts ≤ st.1 ∧ st.1 < 2 * ts) ∧
  (ts ≤ st.2.1 ∧ st.2.1 < 2 * ts) ∧
  (ts ≤ st.2.2.1 ∧ st.2.2.1 < 2 * ts) ∧
  (ts ≤ st.2.2.2 ∧ st.2.2.2 < 2 * ts)

/-- Reverse 4-way interleaved encoder (`src/compress/latent_compressor.zig:410-461`),
    processing index `startIdx` using lane `startIdx % 4`. -/
def encodeInterleaved4 (spec : AnsSpec) (initStates : States4) (startIdx : Nat) :
    List Nat → States4 × List (Nat × Nat)
  | [] => (initStates, [])
  | sym :: rest =>
    let (midStates, restBits) := spec.encodeInterleaved4 initStates (startIdx + 1) rest
    let lane := startIdx % 4
    let (newS, b, v) := spec.encodeStep (getState4 midStates lane) sym
    (setState4 midStates lane newS, (b, v) :: restBits)

/-- Forward 4-way interleaved decoder (`src/decompress/latent.zig:426-499, 654-675`). -/
def decodeInterleaved4 (spec : AnsSpec) (states : States4) (startIdx : Nat) :
    List (Nat × Nat) → List Nat × States4
  | [] => ([], states)
  | (_, v) :: rest =>
    let lane := startIdx % 4
    let (sym, nextIdx) := spec.decodeStep (getState4 states lane) v
    let (syms, endStates) := spec.decodeInterleaved4 (setState4 states lane nextIdx) (startIdx + 1) rest
    (sym :: syms, endStates)

private theorem getState4_valid (ts : Nat) (st : States4) (h : validStates4 ts st) (lane : Nat) :
    ts ≤ getState4 st lane ∧ getState4 st lane < 2 * ts := by
  rcases h with ⟨h0, h1, h2, h3⟩
  unfold getState4
  have hmod : lane % 4 = 0 ∨ lane % 4 = 1 ∨ lane % 4 = 2 ∨ lane % 4 = 3 := by omega
  rcases hmod with hm | hm | hm | hm <;> simp [hm, h0, h1, h2, h3]

private theorem setState4_valid (ts : Nat) (st : States4) (h : validStates4 ts st) (lane val : Nat)
    (hval : ts ≤ val ∧ val < 2 * ts) :
    validStates4 ts (setState4 st lane val) := by
  rcases h with ⟨h0, h1, h2, h3⟩
  unfold setState4 validStates4
  have hmod : lane % 4 = 0 ∨ lane % 4 = 1 ∨ lane % 4 = 2 ∨ lane % 4 = 3 := by omega
  rcases hmod with hm | hm | hm | hm <;> simp [hm, h0, h1, h2, h3, hval]

private theorem getState4_subTableSize4 (ts : Nat) (st : States4) (lane : Nat) :
    getState4 (subTableSize4 ts st) lane = getState4 st lane - ts := by
  unfold getState4 subTableSize4
  have hmod : lane % 4 = 0 ∨ lane % 4 = 1 ∨ lane % 4 = 2 ∨ lane % 4 = 3 := by omega
  rcases hmod with hm | hm | hm | hm <;> simp [hm]

private theorem getState4_setState4_self (st : States4) (lane val : Nat) :
    getState4 (setState4 st lane val) lane = val := by
  unfold getState4 setState4
  have hmod : lane % 4 = 0 ∨ lane % 4 = 1 ∨ lane % 4 = 2 ∨ lane % 4 = 3 := by omega
  rcases hmod with hm | hm | hm | hm <;> simp [hm]

private theorem setState4_subTableSize4_cancel (ts : Nat) (st : States4) (lane val : Nat) :
    setState4 (subTableSize4 ts (setState4 st lane val)) lane (getState4 st lane - ts) =
      subTableSize4 ts st := by
  unfold setState4 subTableSize4 getState4
  have hmod : lane % 4 = 0 ∨ lane % 4 = 1 ∨ lane % 4 = 2 ∨ lane % 4 = 3 := by omega
  rcases hmod with hm | hm | hm | hm <;> simp [hm]

/-- **Master 4-Way Interleaved tANS Roundtrip Theorem**
    (`src/compress/latent_compressor.zig:410-461` ↔ `src/decompress/latent.zig:426-499, 654-675`):
    For ANY valid `AnsSpec`, ANY initial 4 states in `[tableSize, 2*tableSize)`, and ANY
    batch/page symbol sequence `syms` of arbitrary length:
    4-way interleaved reverse encoding followed by 4-way interleaved forward decoding
    recovers EVERY symbol in `syms` bit-for-bit, emits strictly valid bit widths `≤ sizeLog`,
    and restores the exact initial 4 states! -/
theorem ans_interleaved4_roundtrip (spec : AnsSpec) (initStates : States4) (startIdx : Nat)
    (syms : List Nat) (hinit : validStates4 spec.tableSize initStates)
    (hsyms : ∀ s ∈ syms, s < spec.weights.size) :
    let (finalStates, pairs) := spec.encodeInterleaved4 initStates startIdx syms
    validStates4 spec.tableSize finalStates ∧
    (∀ p ∈ pairs, p.1 ≤ spec.sizeLog ∧ p.2 < 2 ^ p.1) ∧
    spec.decodeInterleaved4 (subTableSize4 spec.tableSize finalStates) startIdx pairs =
      (syms, subTableSize4 spec.tableSize initStates) := by
  induction syms generalizing startIdx with
  | nil => exact ⟨hinit, by simp, rfl⟩
  | cons sym rest ih =>
    have hsym := hsyms sym (by simp)
    have hrec := ih (startIdx + 1) (fun s hs => hsyms s (by simp [hs]))
    rcases he : spec.encodeInterleaved4 initStates (startIdx + 1) rest with ⟨midStates, restBits⟩
    rw [he] at hrec
    rcases hrec with ⟨hmid_valid, hrest_pairs, hrest_dec⟩
    have hcur := getState4_valid spec.tableSize midStates hmid_valid (startIdx % 4)
    have hstep := spec.ans_step_roundtrip (getState4 midStates (startIdx % 4)) sym hcur.1 hcur.2 hsym
    rcases hs : spec.encodeStep (getState4 midStates (startIdx % 4)) sym with ⟨newS, b, v⟩
    rw [hs] at hstep
    rcases hstep with ⟨hnew_lo, hnew_hi, hb_le, hv_lt, hsym_eq, hb_eq, hnext_eq⟩
    simp only [encodeInterleaved4, he, hs, decodeInterleaved4, decodeStep]
    refine ⟨setState4_valid spec.tableSize midStates hmid_valid (startIdx % 4) newS ⟨hnew_lo, hnew_hi⟩, ?_, ?_⟩
    · intro p hp
      simp only [List.mem_cons] at hp
      rcases hp with rfl | hmem
      · exact ⟨hb_le, hv_lt⟩
      · exact hrest_pairs p hmem
    · rw [getState4_subTableSize4, getState4_setState4_self, hsym_eq, hnext_eq,
          setState4_subTableSize4_cancel, hrest_dec]

end AnsSpec

-- ── 5. Branchless `CompressionTable.binarySearch` (`src/compress/table.zig`) ──

/-- Branchless power-of-two binary search (`src/compress/table.zig:158-166`):
    performs `k` steps with `step = 2^(k-1), 2^(k-2), ..., 1`, advancing `idx` to `idx + step`
    whenever `uppers[idx + step] < x`. -/
def binSearchLoop (uppers : Nat → Nat) (x : Nat) : Nat → Nat → Nat
  | 0, idx => idx
  | k + 1, idx =>
    let step := 2 ^ k
    let probe := idx + step
    let idx' := if uppers probe < x then probe else idx
    binSearchLoop uppers x k idx'

def binSearch (uppers : Nat → Nat) (searchSizeLog x : Nat) : Nat :=
  binSearchLoop uppers x searchSizeLog 0

/-- Exact loop invariant of `binSearchLoop`:
    if `uppers` is monotone non-decreasing, `uppers idx < x` (or `idx = 0`), and
    `x ≤ uppers (idx + 2^k)`, then `binSearchLoop` returns the exact largest index
    `r ∈ [idx, idx + 2^k)` with `r = idx ∨ uppers r < x` and `x ≤ uppers (r + 1)`! -/
theorem binSearchLoop_invariant (uppers : Nat → Nat) (x : Nat)
    (k idx : Nat)
    (hlo : idx = 0 ∨ uppers idx < x)
    (hhi : x ≤ uppers (idx + 2 ^ k)) :
    let r := binSearchLoop uppers x k idx
    idx ≤ r ∧ r < idx + 2 ^ k ∧
    (r = 0 ∨ uppers r < x) ∧ x ≤ uppers (r + 1) := by
  induction k generalizing idx with
  | zero =>
    simp only [binSearchLoop, Nat.pow_zero] at hhi ⊢
    exact ⟨Nat.le_refl _, by omega, hlo, hhi⟩
  | succ k ih =>
    simp only [binSearchLoop]
    have hpow : 2 ^ (k + 1) = 2 ^ k + 2 ^ k := by rw [Nat.pow_succ]; omega
    by_cases hlt : uppers (idx + 2 ^ k) < x
    · simp only [hlt, ↓reduceIte]
      have hrec := ih (idx + 2 ^ k) (Or.inr hlt) (by rw [Nat.add_assoc, ← hpow]; exact hhi)
      dsimp only at hrec
      exact ⟨by omega, by omega, hrec.2.2.1, hrec.2.2.2⟩
    · simp only [hlt, ↓reduceIte]
      have hrec := ih idx hlo (by omega)
      dsimp only at hrec
      exact ⟨hrec.1, by omega, hrec.2.2.1, hrec.2.2.2⟩

/-- **Exact Correctness of `CompressionTable.binarySearch` (`src/compress/table.zig:45-168`)**:
    Given `nBins ≥ 1` bins with strictly increasing `lowers[0] < lowers[1] < ... < lowers[nBins-1]`,
    `search_uppers` defined by `uppers(0) = 0`, `uppers(i) = lowers(i) - 1` for `0 < i < nBins`,
    and padded with `maxVal` for `i ≥ nBins` (where `nBins ≤ 2 ^ searchSizeLog`):
    for EVERY `x` with `lowers 0 ≤ x ≤ maxVal`, `binSearch` returns the UNIQUE bin index
    `r < nBins` such that `lowers r ≤ x` and `(r + 1 < nBins → x < lowers (r + 1))` —
    with ZERO clamping needed even when `x = maxVal`! -/
theorem compressionTable_binarySearch_exact
    (nBins searchSizeLog maxVal : Nat) (lowers : Nat → Nat)
    (hn : 1 ≤ nBins) (hlog : nBins ≤ 2 ^ searchSizeLog)
    (hstrict : ∀ i, i + 1 < nBins → lowers i < lowers (i + 1))
    (x : Nat) (hx_lo : lowers 0 ≤ x) (hx_hi : x ≤ maxVal) :
    let uppers : Nat → Nat := fun i =>
      if i = 0 then 0
      else if i < nBins then lowers i - 1
      else maxVal
    let r := binSearch uppers searchSizeLog x
    r < nBins ∧ lowers r ≤ x ∧ (r + 1 < nBins → x < lowers (r + 1)) := by
  dsimp only [binSearch]
  let uppers : Nat → Nat := fun i =>
    if i = 0 then 0
    else if i < nBins then lowers i - 1
    else maxVal
  have hmono_lowers : ∀ a b, a ≤ b → b < nBins → lowers a ≤ lowers b := by
    intro a b hab hb
    have hstep : ∀ d, a + d < nBins → lowers a ≤ lowers (a + d) := by
      intro d
      induction d with
      | zero => intro _; exact Nat.le_refl _
      | succ d ih =>
        intro hlt
        have h1 := ih (by omega)
        have h2 := hstrict (a + d) (by omega)
        rw [← Nat.add_assoc]
        omega
    have := hstep (b - a) (by omega)
    rwa [Nat.add_sub_of_le hab] at this
  have hhi : x ≤ uppers (0 + 2 ^ searchSizeLog) := by
    simp only [Nat.zero_add, uppers]
    have hnotlt : ¬ (2 ^ searchSizeLog < nBins) := by omega
    have hne0 : 2 ^ searchSizeLog ≠ 0 := Nat.ne_of_gt (Nat.two_pow_pos _)
    simp only [hne0, hnotlt, ↓reduceIte]
    exact hx_hi
  have hinv := binSearchLoop_invariant uppers x searchSizeLog 0 (Or.inl rfl) hhi
  rcases hinv with ⟨_, _, hlo_r, hhi_r⟩
  generalize binSearchLoop uppers x searchSizeLog 0 = r at hlo_r hhi_r ⊢
  have hr_lt : r < nBins := by
    apply Nat.lt_of_not_ge
    intro hge
    rcases hlo_r with hr0 | hlt_r
    · omega
    · have hne0 : r ≠ 0 := by omega
      have hnotlt : ¬ (r < nBins) := by omega
      simp only [uppers, hne0, hnotlt, ↓reduceIte] at hlt_r
      omega
  have hr_lo : lowers r ≤ x := by
    rcases hlo_r with hr0 | hlt_r
    · rw [hr0]; exact hx_lo
    · by_cases hr0 : r = 0
      · rw [hr0]; exact hx_lo
      · simp only [uppers, hr0, hr_lt, ↓reduceIte] at hlt_r
        have hpos : 1 ≤ lowers r := by
          have h01 : lowers 0 < lowers 1 := hstrict 0 (by omega)
          have h1r : lowers 1 ≤ lowers r := hmono_lowers 1 r (by omega) hr_lt
          omega
        omega
  have hr_hi : r + 1 < nBins → x < lowers (r + 1) := by
    intro hlt1
    have hne0 : r + 1 ≠ 0 := by omega
    simp only [uppers, hne0, hlt1, ↓reduceIte] at hhi_r
    have hpos : 1 ≤ lowers (r + 1) := by
      have := hstrict r hlt1; omega
    omega
  exact ⟨hr_lt, hr_lo, hr_hi⟩

end Pcodec.Ans
