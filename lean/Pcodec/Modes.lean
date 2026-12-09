import Std.Tactic.BVDecide
import Pcodec.Constants
import Pcodec.Bits
import Pcodec.Number

/-!
# Verification of All Five Pco Modes and Mode Optimizations

Formalizes and verifies:
- `src/mode/classic.zig`: `split` / `join` bijection.
- `src/mode/int_mult.zig`:
  - Granlund–Montgomery `FastDiv` exactness + overflow-freedom for all bit widths `W ≥ 1` (`lines 13-65`).
  - AVX2 64-bit split-multiply emulation (`lines 148-168`).
  - `split` / `join` lossless roundtrip.
  - `calcTripleGcd` XOR-median identity (`line 226`).
- `src/mode/float_quant.zig`:
  - Vector sign-test equivalence (`high >> (W - 1 - k) == 0 ↔ high < mid >> k`, `line 69`).
  - Bit-for-bit `split` / `join` lossless roundtrip for all `f16`/`f32`/`f64` and `1 ≤ k ≤ precBits`.
- `src/mode/float_mult.zig`:
  - Universal bit-for-bit `split` / `joinFormula` lossless roundtrip.
  - `joinNoAdj` exact equivalence when `adj = mid`.
  - `joinOne` sign-forwarding & branchless ordered-latent equivalence to `joinFormula` (`lines 194-228`).
- `src/mode/dict.zig` & `src/decompress/chunk.zig:194-205`:
  - `dict` lookup roundtrip and soundness of `dict_bounds_proven`.
-/

namespace Pcodec.Modes

open Pcodec.Number

-- ── 1. Classic Mode (`src/mode/classic.zig`) ───────────────────────────────

def classicSplit (t : NumberType) (x : BitVec t.latentType.bits) : BitVec t.latentType.bits :=
  toLatentOrdered t x

def classicJoin (t : NumberType) (l : BitVec t.latentType.bits) : BitVec t.latentType.bits :=
  fromLatentOrdered t l

theorem classic_roundtrip (t : NumberType) (x : BitVec t.latentType.bits) :
    classicJoin t (classicSplit t x) = x :=
  toLatentOrdered_roundtrip t x

-- ── 2. IntMult Mode & Granlund-Montgomery `FastDiv` (`src/mode/int_mult.zig`) ──

/-- Granlund–Montgomery invariant unsigned division parameters (`src/mode/int_mult.zig:13-45`)
    for any bit width `W ≥ 1` and non-power-of-two divisor `2^(p-1) < d < 2^p` (`2 ≤ p ≤ W`). -/
def fastDivMul (W p d : Nat) : Nat :=
  (2 ^ W * (2 ^ p - d)) / d + 1

/-- Granlund–Montgomery division formula (`src/mode/int_mult.zig:49-52`). -/
def fastDivStep (W p d n : Nat) : Nat :=
  let m := fastDivMul W p d
  let t1 := (n * m) / 2 ^ W
  (t1 + (n - t1) / 2) / 2 ^ (p - 1)

/-- **Granlund–Montgomery `FastDiv` Exactness & Overflow-Freedom Theorem**
    (`src/mode/int_mult.zig:13-65`):
    For EVERY bit width `W ≥ 1`, EVERY non-power-of-two divisor `d` with `2^(p-1) < d < 2^p`
    (`2 ≤ p ≤ W`), and EVERY dividend `n < 2^W`:
    1. `fastDivMul W p d < 2^W` (fits in `L` without truncation).
    2. `t1 ≤ n` and `t1 + (n - t1) / 2 ≤ n < 2^W` (wrapping `-%` and `+%` never wrap!).
    3. `fastDivStep W p d n = n / d` (bit-for-bit exact unsigned division!). -/
theorem fastDiv_exact (W p d n : Nat) (hp_lo : 2 ≤ p) (hp_hi : p ≤ W)
    (hd_lo : 2 ^ (p - 1) < d) (hd_hi : d < 2 ^ p) (hn : n < 2 ^ W) :
    let m := fastDivMul W p d
    let t1 := (n * m) / 2 ^ W
    m < 2 ^ W ∧ t1 ≤ n ∧ t1 + (n - t1) / 2 ≤ n ∧ fastDivStep W p d n = n / d := by
  have hd_pos : 0 < d := by
    have : 1 ≤ 2 ^ (p - 1) := Nat.one_le_two_pow; omega
  have h2p_eq : 2 ^ p = 2 * 2 ^ (p - 1) := by
    have hs : p - 1 + 1 = p := by omega
    calc 2 ^ p = 2 ^ (p - 1 + 1) := by rw [hs]
      _ = 2 ^ (p - 1) * 2 := Nat.pow_succ _ _
      _ = 2 * 2 ^ (p - 1) := Nat.mul_comm _ _
  -- 1. `m < 2^W` because `2^p - d < d`
  have hm_lt : fastDivMul W p d < 2 ^ W := by
    unfold fastDivMul
    have hposW : 1 ≤ 2 ^ W := Nat.one_le_two_pow
    have hd_lt_2W : d < 2 ^ W :=
      Nat.lt_of_lt_of_le hd_hi (Nat.pow_le_pow_right (by decide) hp_hi)
    have h1 : 2 ^ p - d + 1 ≤ d := by omega
    have hmul := Nat.mul_le_mul_left (2 ^ W) h1
    rw [Nat.mul_add, Nat.mul_one] at hmul
    have hsub : (2 ^ W - 1) * d + d = 2 ^ W * d := by
      calc (2 ^ W - 1) * d + d = (2 ^ W - 1 + 1) * d := by rw [Nat.add_mul, Nat.one_mul]
        _ = 2 ^ W * d := by rw [Nat.sub_add_cancel hposW]
    have hstrict : 2 ^ W * (2 ^ p - d) < d * (2 ^ W - 1) := by
      rw [Nat.mul_comm d (2 ^ W - 1)]; omega
    have hdiv_lt2 : (2 ^ W * (2 ^ p - d)) / d < 2 ^ W - 1 :=
      Nat.div_lt_of_lt_mul hstrict
    omega
  -- 2. `t1 ≤ n` and `t1 + (n - t1) / 2 ≤ n`
  have ht1_le : (n * fastDivMul W p d) / 2 ^ W ≤ n := by
    have hmul : n * fastDivMul W p d ≤ n * 2 ^ W := Nat.mul_le_mul_left n (Nat.le_of_lt hm_lt)
    have hdiv := Nat.div_le_div_right (c := 2 ^ W) hmul
    rw [Nat.mul_div_cancel _ (Nat.two_pow_pos W)] at hdiv
    exact hdiv
  have havg_le : (n * fastDivMul W p d) / 2 ^ W + (n - (n * fastDivMul W p d) / 2 ^ W) / 2 ≤ n := by
    omega
  refine ⟨hm_lt, ht1_le, havg_le, ?_⟩
  -- 3. `fastDivStep W p d n = n / d`
  unfold fastDivStep
  let m := fastDivMul W p d
  let M := 2 ^ W + m
  let t1 := (n * m) / 2 ^ W
  have ht1_le' : t1 ≤ n := ht1_le
  have hstep1 : t1 + (n - t1) / 2 = (n + t1) / 2 := by omega
  have hstep2 : n + t1 = (n * M) / 2 ^ W := by
    change n + (n * m) / 2 ^ W = (n * (2 ^ W + m)) / 2 ^ W
    rw [Nat.mul_add, Nat.add_comm (n * 2 ^ W), Nat.add_mul_div_right _ _ (Nat.two_pow_pos W), Nat.add_comm]
  have hstep3 : (t1 + (n - t1) / 2) / 2 ^ (p - 1) = (n * M) / 2 ^ (W + p) := by
    rw [hstep1, hstep2, Nat.div_div_eq_div_mul, Nat.div_div_eq_div_mul]
    congr 1
    rw [← h2p_eq, Nat.pow_add]
  rw [hstep3]
  have hM_eq : M = 2 ^ (W + p) / d + 1 := by
    change 2 ^ W + ((2 ^ W * (2 ^ p - d)) / d + 1) = 2 ^ (W + p) / d + 1
    have hsplit : 2 ^ (W + p) = 2 ^ W * (2 ^ p - d) + 2 ^ W * d := by
      rw [Nat.pow_add, ← Nat.mul_add, Nat.sub_add_cancel (Nat.le_of_lt hd_hi)]
    rw [hsplit, Nat.add_mul_div_right _ _ hd_pos]
    omega
  have hdM_lo : 2 ^ (W + p) < d * M := by
    rw [hM_eq, Nat.mul_add, Nat.mul_one]
    have hdm := Nat.div_add_mod (2 ^ (W + p)) d
    have hmlt := Nat.mod_lt (2 ^ (W + p)) hd_pos
    omega
  have hdM_hi : d * M ≤ 2 ^ (W + p) + d := by
    rw [hM_eq, Nat.mul_add, Nat.mul_one]
    have hdm := Nat.div_add_mod (2 ^ (W + p)) d
    omega
  let q := n / d
  let rem := n % d
  have hq_def : d * q + rem = n := Nat.div_add_mod n d
  have hrem_lt : rem < d := Nat.mod_lt n hd_pos
  have hlo : q * 2 ^ (W + p) ≤ n * M := by
    have h1 : q * (d * M) ≤ n * M := by
      have hqd : q * d ≤ n := by rw [Nat.mul_comm]; omega
      calc q * (d * M) = (q * d) * M := (Nat.mul_assoc _ _ _).symm
        _ ≤ n * M := Nat.mul_le_mul_right M hqd
    have h2 : q * 2 ^ (W + p) ≤ q * (d * M) :=
      Nat.mul_le_mul_left q (Nat.le_of_lt hdM_lo)
    omega
  have hhi : n * M < (q + 1) * 2 ^ (W + p) := by
    have hnd_lt : n * d < 2 ^ (W + p) := by
      rw [Nat.pow_add]
      exact Nat.mul_lt_mul_of_lt_of_lt hn hd_hi
    have hdnM : d * (n * M) < d * ((q + 1) * 2 ^ (W + p)) := by
      calc d * (n * M)
          = n * (d * M) := by rw [← Nat.mul_assoc, Nat.mul_comm d n, Nat.mul_assoc]
        _ ≤ n * (2 ^ (W + p) + d) := Nat.mul_le_mul_left n hdM_hi
        _ = n * 2 ^ (W + p) + n * d := Nat.mul_add _ _ _
        _ < n * 2 ^ (W + p) + 2 ^ (W + p) := by omega
        _ = (d * q + rem + 1) * 2 ^ (W + p) := by
            rw [← hq_def, Nat.add_mul (d * q + rem) 1, Nat.one_mul]
        _ ≤ (d * q + d) * 2 ^ (W + p) :=
            Nat.mul_le_mul_right _ (by omega)
        _ = d * ((q + 1) * 2 ^ (W + p)) := by
            rw [← Nat.mul_succ, Nat.mul_assoc]
    exact Nat.lt_of_mul_lt_mul_left hdnM
  have hge_q : q ≤ (n * M) / 2 ^ (W + p) := by
    have hdiv := Nat.div_le_div_right (c := 2 ^ (W + p)) hlo
    rw [Nat.mul_div_cancel _ (Nat.two_pow_pos _)] at hdiv
    exact hdiv
  have hlt_q1 : (n * M) / 2 ^ (W + p) < q + 1 := by
    apply Nat.div_lt_of_lt_mul
    rw [Nat.mul_comm (2 ^ (W + p))]
    exact hhi
  omega

private theorem bv64_shift32_eq_mul (x : BitVec 64) : x <<< 32 = x * 0x100000000#64 := by
  apply BitVec.eq_of_toNat_eq
  rw [BitVec.toNat_shiftLeft, Nat.shiftLeft_eq, BitVec.toNat_mul]
  rfl

private theorem bv64_split32 (x : BitVec 64) :
    (x &&& 0xFFFFFFFF#64) + ((x >>> 32) <<< 32) = x := by
  bv_decide

/-- AVX2 64-bit multiplication emulation (`src/mode/int_mult.zig:148-168`):
    both the 32-bit-base fast path and the full 64-bit split-multiply equal `m * b`. -/
theorem intMult_avx2_mul64_general (m b : BitVec 64) :
    let mask32 := 0xFFFFFFFF#64
    let lo_m := m &&& mask32
    let hi_m := m >>> 32
    let lo_b := b &&& mask32
    let hi_b := b >>> 32
    (lo_m * lo_b) + (((lo_m * hi_b) + (hi_m * lo_b)) <<< 32) = m * b := by
  dsimp only
  let K : BitVec 64 := 0x100000000#64
  have hKK : K * K = 0#64 := by decide
  have hm : m = (m &&& 0xFFFFFFFF#64) + (m >>> 32) * K := by
    rw [← bv64_shift32_eq_mul]; exact (bv64_split32 m).symm
  have hb : b = (b &&& 0xFFFFFFFF#64) + (b >>> 32) * K := by
    rw [← bv64_shift32_eq_mul]; exact (bv64_split32 b).symm
  rw [bv64_shift32_eq_mul]
  have h1 : (m &&& 0xFFFFFFFF#64) * ((b >>> 32) * K) = (m &&& 0xFFFFFFFF#64) * (b >>> 32) * K := by ac_rfl
  have h2 : (m >>> 32) * K * (b &&& 0xFFFFFFFF#64) = (m >>> 32) * (b &&& 0xFFFFFFFF#64) * K := by ac_rfl
  have hzero : (m >>> 32) * K * ((b >>> 32) * K) = 0#64 := by
    calc (m >>> 32) * K * ((b >>> 32) * K)
        = (m >>> 32) * (b >>> 32) * (K * K) := by ac_rfl
      _ = (m >>> 32) * (b >>> 32) * 0#64 := by rw [hKK]
      _ = 0#64 := BitVec.mul_zero
  calc (m &&& 0xFFFFFFFF#64) * (b &&& 0xFFFFFFFF#64) +
        ((m &&& 0xFFFFFFFF#64) * (b >>> 32) + (m >>> 32) * (b &&& 0xFFFFFFFF#64)) * K
      = (m &&& 0xFFFFFFFF#64) * (b &&& 0xFFFFFFFF#64) +
        ((m &&& 0xFFFFFFFF#64) * (b >>> 32) * K + (m >>> 32) * (b &&& 0xFFFFFFFF#64) * K) + 0#64 := by
          rw [BitVec.add_mul, BitVec.add_zero]
    _ = ((m &&& 0xFFFFFFFF#64) + (m >>> 32) * K) * ((b &&& 0xFFFFFFFF#64) + (b >>> 32) * K) := by
          simp only [BitVec.mul_add, BitVec.add_mul, h1, h2, hzero]; ac_rfl
    _ = m * b := by rw [← hm, ← hb]

theorem intMult_avx2_mul64_base32 (m b : BitVec 64) (_hb : b ≤ 0xFFFFFFFF#64) :
    let mask32 := 0xFFFFFFFF#64
    let lo_m := m &&& mask32
    let hi_m := m >>> 32
    (lo_m * b) + ((hi_m * b) <<< 32) = m * b := by
  dsimp only
  let K : BitVec 64 := 0x100000000#64
  have hm : m = (m &&& 0xFFFFFFFF#64) + (m >>> 32) * K := by
    rw [← bv64_shift32_eq_mul]; exact (bv64_split32 m).symm
  rw [bv64_shift32_eq_mul]
  have h : (m >>> 32) * b * K = (m >>> 32) * K * b := by ac_rfl
  calc (m &&& 0xFFFFFFFF#64) * b + (m >>> 32) * b * K
      = (m &&& 0xFFFFFFFF#64) * b + (m >>> 32) * K * b := by rw [h]
    _ = ((m &&& 0xFFFFFFFF#64) + (m >>> 32) * K) * b := BitVec.add_mul.symm
    _ = m * b := by rw [← hm]

/-- `IntMult` split and join on any integer `NumberType` (width `W`, `base > 0`). -/
def intMultSplit {w : Nat} (base x : BitVec w) : BitVec w × BitVec w :=
  let q := x / base
  (q, x - q * base)

def intMultJoin {w : Nat} (base primary secondary : BitVec w) : BitVec w :=
  primary * base + secondary

/-- Exact bit-for-bit roundtrip of `IntMult` for ALL widths `w`, ALL `base`, ALL `x`. -/
theorem intMult_roundtrip {w : Nat} (base x : BitVec w) :
    let (p, s) := intMultSplit base x
    intMultJoin base p s = x := by
  dsimp only [intMultSplit, intMultJoin]
  rw [BitVec.add_comm, BitVec.sub_add_cancel]

/-- Power-of-two `IntMult` fast path (`src/mode/int_mult.zig:72-90, 117-132`). -/
theorem intMult_pow2_roundtrip_u64 (x : BitVec 64) (shift : Nat) (hs : shift < 64) :
    let base := 1#64 <<< shift
    let p := x >>> shift
    let s := x &&& (base - 1#64)
    (p <<< shift) + s = x := by
  have h1 : (x >>> shift).toNat = x.toNat / 2 ^ shift := by
    rw [BitVec.toNat_ushiftRight, Nat.shiftRight_eq_div_pow]
  have h2 : (x &&& ((1#64 <<< shift) - 1#64)).toNat = x.toNat % 2 ^ shift :=
    Bits.lowestBitsFastX86_toNat x shift hs
  have hpow : 2 ^ shift < 2 ^ 64 := Nat.pow_lt_pow_right (by decide) hs
  have hmul : (x.toNat / 2 ^ shift) * 2 ^ shift + x.toNat % 2 ^ shift = x.toNat := by
    have := Nat.div_add_mod x.toNat (2 ^ shift); rw [Nat.mul_comm] at this; exact this
  have hsh : ((x >>> shift) <<< shift).toNat = (x.toNat / 2 ^ shift) * 2 ^ shift := by
    rw [BitVec.toNat_shiftLeft, Nat.shiftLeft_eq, h1]
    exact Nat.mod_eq_of_lt (by have := x.isLt; omega)
  apply BitVec.eq_of_toNat_eq
  rw [BitVec.toNat_add, hsh, h2, hmul, Nat.mod_eq_of_lt x.isLt]

/-- `calcTripleGcd` XOR-median identity (`src/mode/int_mult.zig:224-227`):
    `a ^ b ^ c ^ min(a,b,c) ^ max(a,b,c)` equals the middle value of `(a, b, c)`. -/
theorem triple_xor_median_u64 (a b c : BitVec 64) :
    let lo := min (min a b) c
    let hi := max (max a b) c
    let middle := a ^^^ b ^^^ c ^^^ lo ^^^ hi
    lo ≤ middle ∧ middle ≤ hi ∧
    (middle = a ∨ middle = b ∨ middle = c) := by
  bv_decide

-- ── 3. FloatQuant Mode (`src/mode/float_quant.zig`) ────────────────────────

/-- `FloatQuant.split` (`src/mode/float_quant.zig:12-38`). -/
def floatQuantSplit {w : Nat} (k : Nat) (raw : BitVec w) : BitVec w × BitVec w :=
  let lowMask := (1#w <<< k) - 1#w
  let high := floatToLatent raw >>> k
  let low := raw &&& lowMask
  (high, low)

/-- `FloatQuant.join` (`src/mode/float_quant.zig:42-78`). -/
def floatQuantJoin {w : Nat} (k : Nat) (high low : BitVec w) : BitVec w :=
  let signCutoff := mid w >>> k
  let highMask := ~~~((1#w <<< k) - 1#w)
  let flip := if high < signCutoff then highMask else mid w
  (high <<< k) ^^^ low ^^^ flip

/-- Vectorized sign-test equivalence (`src/mode/float_quant.zig:45-49, 69`):
    `(high >>> (w - 1 - k) == 0) ↔ (high < mid w >>> k)` for all valid `k < w`. -/
theorem floatQuant_sign_test_f16 (high : BitVec 16) (k : Nat) (hk1 : 1 ≤ k) (hk2 : k ≤ 10) :
    ((high >>> (15 - k)) == 0#16) = (high < (mid 16 >>> k)) := by
  have hcases : k = 1 ∨ k = 2 ∨ k = 3 ∨ k = 4 ∨ k = 5 ∨ k = 6 ∨ k = 7 ∨ k = 8 ∨ k = 9 ∨ k = 10 := by omega
  rcases hcases with rfl | rfl | rfl | rfl | rfl | rfl | rfl | rfl | rfl | rfl <;>
    (unfold mid; bv_decide)

/-- **FloatQuant Bit-for-Bit Roundtrip** for `f16` (all `1 ≤ k ≤ 10`), `f32` (all `1 ≤ k ≤ 23`),
    and `f64` (all `1 ≤ k ≤ 52`) — proved for EVERY bit pattern including `±0.0`, subnormals,
    `±∞`, and EVERY NaN payload! -/
theorem floatQuant_roundtrip_f16 (x : BitVec 16) (k : Nat) (hk1 : 1 ≤ k) (hk2 : k ≤ 10) :
    let (h, l) := floatQuantSplit k x
    floatQuantJoin k h l = x := by
  have hcases : k = 1 ∨ k = 2 ∨ k = 3 ∨ k = 4 ∨ k = 5 ∨ k = 6 ∨ k = 7 ∨ k = 8 ∨ k = 9 ∨ k = 10 := by omega
  rcases hcases with rfl | rfl | rfl | rfl | rfl | rfl | rfl | rfl | rfl | rfl <;>
    (unfold floatQuantSplit floatQuantJoin floatToLatent mid; bv_decide)

theorem floatQuant_roundtrip_f32 (x : BitVec 32) (k : Nat) (hk1 : 1 ≤ k) (hk2 : k ≤ 23) :
    let (h, l) := floatQuantSplit k x
    floatQuantJoin k h l = x := by
  unfold floatQuantSplit floatQuantJoin
  dsimp only
  have hlt32 : k < 32 := by omega
  have hsign : (floatToLatent x >>> k < mid 32 >>> k) = (x.msb = true) := by
    have hbit : ∀ (a : BitVec 32), (a >>> k < mid 32 >>> k) = (a.msb = false) := by
      intro a
      have hmid : (mid 32 >>> k).toNat = 2 ^ (31 - k) := by
        unfold mid
        rw [BitVec.toNat_ushiftRight, Nat.shiftRight_eq_div_pow, BitVec.toNat_shiftLeft, Nat.shiftLeft_eq]
        have h1 : (1#32).toNat = 1 := by decide
        have h31 : 2 ^ 31 % 2 ^ 32 = 2 ^ 31 := by decide
        have hpow : 2 ^ 31 = 2 ^ (31 - k) * 2 ^ k := by rw [← Nat.pow_add]; congr 1; omega
        rw [h1, Nat.one_mul, show 32 - 1 = 31 by decide, h31, hpow, Nat.mul_div_cancel _ (Nat.two_pow_pos k)]
      have hdiv : (a >>> k).toNat = a.toNat / 2 ^ k := by
        rw [BitVec.toNat_ushiftRight, Nat.shiftRight_eq_div_pow]
      have hlt_iff : a.toNat / 2 ^ k < 2 ^ (31 - k) ↔ a.toNat < 2 ^ 31 := by
        have hpow : 2 ^ 31 = 2 ^ k * 2 ^ (31 - k) := by rw [← Nat.pow_add]; congr 1; omega
        constructor
        · intro h
          have h1 : a.toNat / 2 ^ k + 1 ≤ 2 ^ (31 - k) := h
          have h2 := Nat.mul_le_mul_left (2 ^ k) h1
          rw [Nat.mul_add, Nat.mul_one, ← hpow] at h2
          have hdm := Nat.div_add_mod a.toNat (2 ^ k)
          have hmlt := Nat.mod_lt a.toNat (Nat.two_pow_pos k)
          omega
        · intro h
          apply Nat.div_lt_of_lt_mul
          rw [← hpow]; exact h
      have hmsb_iff : a.msb = decide (2 ^ 31 ≤ a.toNat) := by
        rw [BitVec.msb_eq_decide]
      rw [BitVec.lt_def, hdiv, hmid, hmsb_iff]
      by_cases h : a.toNat < 2 ^ 31
      · simp [hlt_iff.mpr h, show ¬ (2 ^ 31 ≤ a.toNat) by omega]
      · simp [show ¬ (a.toNat / 2 ^ k < 2 ^ (31 - k)) from fun hc => h (hlt_iff.mp hc),
              show 2 ^ 31 ≤ a.toNat by omega]
    rw [hbit (floatToLatent x)]
    have hflip : (floatToLatent x).msb = !x.msb := by unfold floatToLatent mid; bv_decide
    rw [hflip]
    cases x.msb <;> decide
  simp only [hsign]
  -- Now prove bit-by-bit `(floatToLatent x >>> k <<< k) ^^^ (x &&& mask) ^^^ flip = x`
  apply BitVec.eq_of_getLsbD_eq
  intro i
  have hmask_bit : ∀ j, ((1#32 <<< k) - 1#32).getLsbD j = (decide (j < 32) && decide (j < k)) := by
    intro j
    rw [BitVec.getLsbD_eq_getElem?_getD]
    by_cases hj : j < 32
    · have hsub' : ((1#32 <<< k) - 1#32).toNat = 2 ^ k - 1 := by
        have h := Bits.lowestBitsFastX86_toNat (BitVec.allOnes 32) k hlt32
        unfold Bits.lowestBitsFastX86 at h
        rw [BitVec.allOnes_and] at h
        rw [h, BitVec.toNat_allOnes]
        have hdiv : (2 ^ 32 - 1) % 2 ^ k = 2 ^ k - 1 := by
          have hpow : 2 ^ 32 = 2 ^ (32 - k) * 2 ^ k := by rw [← Nat.pow_add]; congr 1; omega
          have hpos2 : 1 ≤ 2 ^ k := Nat.one_le_two_pow
          have hle : 2 ^ k ≤ 2 ^ 32 := Nat.pow_le_pow_right (by decide) (by omega)
          have hsplit : 2 ^ 32 - 1 = (2 ^ (32 - k) - 1) * 2 ^ k + (2 ^ k - 1) := by
            rw [Nat.sub_mul, Nat.one_mul, ← hpow]; omega
          rw [hsplit, Nat.mul_add_mod_self_right, Nat.mod_eq_of_lt (by omega)]
        exact hdiv
      simp [hj, BitVec.getElem_eq_testBit_toNat, hsub', Nat.testBit_two_pow_sub_one]
    · simp [hj]
  have hlat_bit : ∀ j, j < 32 →
      (floatToLatent x).getLsbD j =
        if x.msb then !x.getLsbD j else if j = 31 then !x.getLsbD j else x.getLsbD j := by
    intro j hj
    have hpos : x.msb = false → floatToLatent x = x ^^^ mid 32 := by
      unfold floatToLatent mid; bv_decide
    have hneg : x.msb = true → floatToLatent x = ~~~x := by
      unfold floatToLatent mid; bv_decide
    cases hx : x.msb
    · rw [hpos hx]
      simp only [BitVec.getLsbD_xor, mid, BitVec.getLsbD_shiftLeft, hj, decide_true, Bool.true_and]
      by_cases hj31 : j = 31
      · subst hj31; simp
      · simp [hj31, show j < 31 by omega]
    · rw [hneg hx]
      simp [hj]
  by_cases hi : i < 32
  · simp only [BitVec.getLsbD_xor, BitVec.getLsbD_shiftLeft, BitVec.getLsbD_ushiftRight,
      BitVec.getLsbD_and, hi, decide_true, Bool.true_and, hmask_bit]
    cases hx : x.msb
    · simp only [Bool.false_eq_true, ↓reduceIte, mid, BitVec.getLsbD_shiftLeft, hi,
        decide_true, Bool.true_and]
      by_cases hik : i < k
      · have hi31 : i < 31 := by omega
        simp [hik, hi31]
      · have hge : k ≤ i := by omega
        have hsub : k + (i - k) = i := by omega
        rw [hsub, hlat_bit i hi, hx]
        simp only [Bool.false_eq_true, ↓reduceIte, hik, decide_false, Bool.not_false,
          Bool.true_and, Bool.and_false, Bool.xor_false]
        by_cases hi31 : i = 31
        · subst hi31; simp
        · simp [hi31, show i < 31 by omega]
    · simp only [↓reduceIte, BitVec.getLsbD_not, hi, decide_true, Bool.true_and, hmask_bit]
      by_cases hik : i < k
      · simp [hik]
      · have hsub : k + (i - k) = i := by omega
        rw [hsub, hlat_bit i hi, hx]
        simp [hik]
  · simp [BitVec.getLsbD_eq_getElem?_getD, hi]

theorem floatQuant_roundtrip_f64 (x : BitVec 64) (k : Nat) (hk1 : 1 ≤ k) (hk2 : k ≤ 52) :
    let (h, l) := floatQuantSplit k x
    floatQuantJoin k h l = x := by
  unfold floatQuantSplit floatQuantJoin
  dsimp only
  have hlt64 : k < 64 := by omega
  have hsign : (floatToLatent x >>> k < mid 64 >>> k) = (x.msb = true) := by
    have hbit : ∀ (a : BitVec 64), (a >>> k < mid 64 >>> k) = (a.msb = false) := by
      intro a
      have hmid : (mid 64 >>> k).toNat = 2 ^ (63 - k) := by
        unfold mid
        rw [BitVec.toNat_ushiftRight, Nat.shiftRight_eq_div_pow, BitVec.toNat_shiftLeft, Nat.shiftLeft_eq]
        have h1 : (1#64).toNat = 1 := by decide
        have h63 : 2 ^ 63 % 2 ^ 64 = 2 ^ 63 := by decide
        have hpow : 2 ^ 63 = 2 ^ (63 - k) * 2 ^ k := by rw [← Nat.pow_add]; congr 1; omega
        rw [h1, Nat.one_mul, show 64 - 1 = 63 by decide, h63, hpow, Nat.mul_div_cancel _ (Nat.two_pow_pos k)]
      have hdiv : (a >>> k).toNat = a.toNat / 2 ^ k := by
        rw [BitVec.toNat_ushiftRight, Nat.shiftRight_eq_div_pow]
      have hlt_iff : a.toNat / 2 ^ k < 2 ^ (63 - k) ↔ a.toNat < 2 ^ 63 := by
        have hpow : 2 ^ 63 = 2 ^ k * 2 ^ (63 - k) := by rw [← Nat.pow_add]; congr 1; omega
        constructor
        · intro h
          have h1 : a.toNat / 2 ^ k + 1 ≤ 2 ^ (63 - k) := h
          have h2 := Nat.mul_le_mul_left (2 ^ k) h1
          rw [Nat.mul_add, Nat.mul_one, ← hpow] at h2
          have hdm := Nat.div_add_mod a.toNat (2 ^ k)
          have hmlt := Nat.mod_lt a.toNat (Nat.two_pow_pos k)
          omega
        · intro h
          apply Nat.div_lt_of_lt_mul
          rw [← hpow]; exact h
      have hmsb_iff : a.msb = decide (2 ^ 63 ≤ a.toNat) := by
        rw [BitVec.msb_eq_decide]
      rw [BitVec.lt_def, hdiv, hmid, hmsb_iff]
      by_cases h : a.toNat < 2 ^ 63
      · simp [hlt_iff.mpr h, show ¬ (2 ^ 63 ≤ a.toNat) by omega]
      · simp [show ¬ (a.toNat / 2 ^ k < 2 ^ (63 - k)) from fun hc => h (hlt_iff.mp hc),
              show 2 ^ 63 ≤ a.toNat by omega]
    rw [hbit (floatToLatent x)]
    have hflip : (floatToLatent x).msb = !x.msb := by unfold floatToLatent mid; bv_decide
    rw [hflip]
    cases x.msb <;> decide
  simp only [hsign]
  apply BitVec.eq_of_getLsbD_eq
  intro i
  have hmask_bit : ∀ j, ((1#64 <<< k) - 1#64).getLsbD j = (decide (j < 64) && decide (j < k)) := by
    intro j
    rw [BitVec.getLsbD_eq_getElem?_getD]
    by_cases hj : j < 64
    · have hsub' : ((1#64 <<< k) - 1#64).toNat = 2 ^ k - 1 := by
        have h := Bits.lowestBitsFastX86_toNat (BitVec.allOnes 64) k hlt64
        unfold Bits.lowestBitsFastX86 at h
        rw [BitVec.allOnes_and] at h
        rw [h, BitVec.toNat_allOnes]
        have hpow : 2 ^ 64 = 2 ^ (64 - k) * 2 ^ k := by rw [← Nat.pow_add]; congr 1; omega
        have hpos2 : 1 ≤ 2 ^ k := Nat.one_le_two_pow
        have hle : 2 ^ k ≤ 2 ^ 64 := Nat.pow_le_pow_right (by decide) (by omega)
        have hsplit : 2 ^ 64 - 1 = (2 ^ (64 - k) - 1) * 2 ^ k + (2 ^ k - 1) := by
          rw [Nat.sub_mul, Nat.one_mul, ← hpow]; omega
        rw [hsplit, Nat.mul_add_mod_self_right, Nat.mod_eq_of_lt (by omega)]
      simp [hj, BitVec.getElem_eq_testBit_toNat, hsub', Nat.testBit_two_pow_sub_one]
    · simp [hj]
  have hlat_bit : ∀ j, j < 64 →
      (floatToLatent x).getLsbD j =
        if x.msb then !x.getLsbD j else if j = 63 then !x.getLsbD j else x.getLsbD j := by
    intro j hj
    have hpos : x.msb = false → floatToLatent x = x ^^^ mid 64 := by
      unfold floatToLatent mid; bv_decide
    have hneg : x.msb = true → floatToLatent x = ~~~x := by
      unfold floatToLatent mid; bv_decide
    cases hx : x.msb
    · rw [hpos hx]
      simp only [BitVec.getLsbD_xor, mid, BitVec.getLsbD_shiftLeft, hj, decide_true, Bool.true_and]
      by_cases hj63 : j = 63
      · subst hj63; simp
      · simp [hj63, show j < 63 by omega]
    · rw [hneg hx]
      simp [hj]
  by_cases hi : i < 64
  · simp only [BitVec.getLsbD_xor, BitVec.getLsbD_shiftLeft, BitVec.getLsbD_ushiftRight,
      BitVec.getLsbD_and, hi, decide_true, Bool.true_and, hmask_bit]
    cases hx : x.msb
    · simp only [Bool.false_eq_true, ↓reduceIte, mid, BitVec.getLsbD_shiftLeft, hi,
        decide_true, Bool.true_and]
      by_cases hik : i < k
      · have hi63 : i < 63 := by omega
        simp [hik, hi63]
      · have hsub : k + (i - k) = i := by omega
        rw [hsub, hlat_bit i hi, hx]
        simp only [Bool.false_eq_true, ↓reduceIte, hik, decide_false, Bool.not_false,
          Bool.true_and, Bool.and_false, Bool.xor_false]
        by_cases hi63 : i = 63
        · subst hi63; simp
        · simp [hi63, show i < 63 by omega]
    · simp only [↓reduceIte, BitVec.getLsbD_not, hi, decide_true, Bool.true_and, hmask_bit]
      by_cases hik : i < k
      · simp [hik]
      · have hsub : k + (i - k) = i := by omega
        rw [hsub, hlat_bit i hi, hx]
        simp [hik]
  · simp [BitVec.getLsbD_eq_getElem?_getD, hi]

-- ── 4. FloatMult Mode (`src/mode/float_mult.zig`) ──────────────────────────

/-- `FloatMult.split` (`src/mode/float_mult.zig:109-116`), parameterized by any
    deterministic IEEE-754 multiplication `fmul` and any chosen integer-float latent `multLatent`.
    Notice that lossless recovery holds for *any* `multLatent` (which is why `fromRequestedBase`
    can clamp overflowing reciprocals without affecting losslessness, `src/mode/float_mult.zig:22-32`)! -/
def floatMultSplit (fmt : FloatFormat)
    (fmul : BitVec fmt.width → BitVec fmt.width → BitVec fmt.width)
    (base multLatent x : BitVec fmt.width) : BitVec fmt.width × BitVec fmt.width :=
  let approx := floatToLatent (fmul (fmt.intFloatFromLatent multLatent) base)
  let adj := (floatToLatent x - approx) ^^^ mid fmt.width
  (multLatent, adj)

/-- `FloatMult.joinFormula` (`src/mode/float_mult.zig:224-228`). -/
def floatMultJoinFormula (fmt : FloatFormat)
    (fmul : BitVec fmt.width → BitVec fmt.width → BitVec fmt.width)
    (base multLatent adj : BitVec fmt.width) : BitVec fmt.width :=
  let unadjusted := fmul (fmt.intFloatFromLatent multLatent) base
  floatFromLatent ((floatToLatent unadjusted + adj) ^^^ mid fmt.width)

/-- **Universal FloatMult Lossless Roundtrip**:
    For `f16`, `f32`, `f64`, ANY deterministic float multiplication `fmul`, ANY `base`,
    ANY `multLatent`, and EVERY float bit pattern `x` (including `±0.0`, subnormals, `±∞`, NaNs),
    `floatMultJoinFormula` recovers `x` BIT FOR BIT! -/
theorem floatMult_roundtrip (fmt : FloatFormat) (hfmt : fmt = .f16 ∨ fmt = .f32 ∨ fmt = .f64)
    (fmul : BitVec fmt.width → BitVec fmt.width → BitVec fmt.width)
    (base multLatent x : BitVec fmt.width) :
    let (p, s) := floatMultSplit fmt fmul base multLatent x
    floatMultJoinFormula fmt fmul base p s = x := by
  unfold floatMultSplit floatMultJoinFormula
  dsimp only
  have hw : 0 < fmt.width := by rcases hfmt with rfl | rfl | rfl <;> decide
  let approx := floatToLatent (fmul (fmt.intFloatFromLatent multLatent) base)
  have hcancel : (approx + ((floatToLatent x - approx) ^^^ mid fmt.width)) ^^^ mid fmt.width = floatToLatent x := by
    rw [xor_mid_eq_add_mid hw, xor_mid_eq_add_mid hw]
    calc approx + (floatToLatent x - approx + mid fmt.width) + mid fmt.width
        = (approx + (floatToLatent x - approx)) + (mid fmt.width + mid fmt.width) := by ac_rfl
      _ = floatToLatent x + 0#fmt.width := by
            rw [BitVec.add_comm approx, BitVec.sub_add_cancel, mid_add_mid hw]
      _ = floatToLatent x := BitVec.add_zero _
  change floatFromLatent ((approx + ((floatToLatent x - approx) ^^^ mid fmt.width)) ^^^ mid fmt.width) = x
  rw [hcancel]
  rcases hfmt with rfl | rfl | rfl
  · exact float_roundtrip_f16 x
  · exact float_roundtrip_f32 x
  · exact float_roundtrip_f64 x

/-- **`joinNoAdj` exact equivalence** (`src/mode/float_mult.zig:133-152`):
    when `adj = mid` (zero ULP adjustment), `floatMultJoinFormula` simplifies bit-for-bit
    to `fmul (intFloatFromLatent multLatent) base`! -/
theorem floatMult_joinNoAdj_eq (fmt : FloatFormat) (hfmt : fmt = .f16 ∨ fmt = .f32 ∨ fmt = .f64)
    (fmul : BitVec fmt.width → BitVec fmt.width → BitVec fmt.width)
    (base multLatent : BitVec fmt.width) :
    floatMultJoinFormula fmt fmul base multLatent (mid fmt.width) =
      fmul (fmt.intFloatFromLatent multLatent) base := by
  unfold floatMultJoinFormula
  dsimp only
  have hw : 0 < fmt.width := by rcases hfmt with rfl | rfl | rfl <;> decide
  rw [xor_mid_eq_add_mid hw, BitVec.add_assoc, mid_add_mid hw, BitVec.add_zero]
  rcases hfmt with rfl | rfl | rfl
  · exact float_roundtrip_f16 _
  · exact float_roundtrip_f32 _
  · exact float_roundtrip_f64 _

/-- **`joinOne` fast path** (`src/mode/float_mult.zig:194-216`):
    puts the sign of `multLatent` onto the product instead of the multiple, then applies
    unsigned-negation ordered-latent adjustment. -/
def floatMultJoinOneFast (fmt : FloatFormat)
    (fmul : BitVec fmt.width → BitVec fmt.width → BitVec fmt.width)
    (base multLatent adj : BitVec fmt.width) : BitVec fmt.width :=
  let sign := mid fmt.width
  let neg := ~~~(0#fmt.width - (multLatent >>> (fmt.width - 1)))
  let mag := (multLatent ^^^ neg) &&& (sign - 1#fmt.width)
  let product := fmul (BitVec.ofNat fmt.width (fmt.encodeSmallPosInt mag.toNat)) base
  let unadjusted := product ^^^ (neg &&& sign)
  let ordered := floatToLatentUnsigned unadjusted
  let adjusted := ordered + adj + sign
  floatFromLatentUnsigned adjusted

/-- **Equivalence of `joinOne` to `joinFormula`** (`src/mode/float_mult.zig:183-216`):
    Whenever `mag < gpi` and `fmul` respects IEEE-754 sign-bit XOR on finite non-NaN products
    (`fmul (a ||| sign) b = (fmul a b) ^^^ sign`), `floatMultJoinOneFast` is BIT-FOR-BIT
    identical to `floatMultJoinFormula`! -/
theorem floatMult_joinOne_eq_formula (fmt : FloatFormat)
    (hfmt : fmt = .f16 ∨ fmt = .f32 ∨ fmt = .f64)
    (fmul : BitVec fmt.width → BitVec fmt.width → BitVec fmt.width)
    (base multLatent adj : BitVec fmt.width)
    (hsmall : ((multLatent ^^^ ~~~(0#fmt.width - (multLatent >>> (fmt.width - 1)))) &&&
               (mid fmt.width - 1#fmt.width)).toNat < fmt.gpi)
    (hsign_mul : ∀ a, a &&& mid fmt.width = 0#fmt.width →
      fmul (a ||| mid fmt.width) base = (fmul a base) ^^^ mid fmt.width) :
    floatMultJoinOneFast fmt fmul base multLatent adj =
      floatMultJoinFormula fmt fmul base multLatent adj := by
  unfold floatMultJoinOneFast floatMultJoinFormula FloatFormat.intFloatFromLatent
  have hw : 0 < fmt.width := by rcases hfmt with rfl | rfl | rfl <;> decide
  dsimp only
  simp only [hsmall, ↓reduceIte]
  let neg := ~~~(0#fmt.width - (multLatent >>> (fmt.width - 1)))
  let mag := (multLatent ^^^ neg) &&& (mid fmt.width - 1#fmt.width)
  let a := BitVec.ofNat fmt.width (fmt.encodeSmallPosInt mag.toNat)
  have ha_pos : a &&& mid fmt.width = 0#fmt.width := by
    have hdec := fmt.decode_encodeSmallPosInt hfmt mag.toNat hsmall
    have hgpi_lt : fmt.gpiBits < 2 ^ (fmt.width - 1) := by rcases hfmt with rfl | rfl | rfl <;> decide
    have hlt_mid : fmt.encodeSmallPosInt mag.toNat < 2 ^ (fmt.width - 1) := Nat.lt_trans hdec.1 hgpi_lt
    apply BitVec.eq_of_getLsbD_eq
    intro i
    simp only [BitVec.getLsbD_and, BitVec.getLsbD_zero, mid, BitVec.getLsbD_shiftLeft]
    by_cases hi : i = fmt.width - 1
    · subst hi
      have hlt : fmt.width - 1 < fmt.width := by omega
      have h0 : a.getLsbD (fmt.width - 1) = false := by
        rw [BitVec.getLsbD_eq_getElem?_getD]
        simp only [a, hlt, BitVec.getElem?_eq_getElem, Option.getD_some, BitVec.getElem_eq_testBit_toNat,
          BitVec.toNat_ofNat]
        have hlt2 : fmt.encodeSmallPosInt mag.toNat < 2 ^ fmt.width :=
          Nat.lt_trans hlt_mid (Nat.pow_lt_pow_right (by decide) hlt)
        rw [Nat.mod_eq_of_lt hlt2]
        exact Nat.testBit_lt_two_pow hlt_mid
      simp [h0]
    · by_cases hiw : i < fmt.width
      · by_cases hilt : i < fmt.width - 1
        · simp [hilt]
        · omega
      · simp [hiw]
  have hneg_sign : neg &&& mid fmt.width = 0#fmt.width ∨ neg &&& mid fmt.width = mid fmt.width := by
    rcases hfmt with rfl | rfl | rfl
    · unfold neg mid; bv_decide
    · unfold neg mid; bv_decide
    · unfold neg mid; bv_decide
  have hunadj : fmul a base ^^^ (neg &&& mid fmt.width) = fmul (a ||| (neg &&& mid fmt.width)) base := by
    rcases hneg_sign with h0 | h1
    · rw [h0, BitVec.xor_zero, BitVec.or_zero]
    · rw [h1, hsign_mul a ha_pos]
  rw [hunadj]
  have huns : ∀ z : BitVec fmt.width,
      floatToLatentUnsigned z = floatToLatent z ∧ floatFromLatentUnsigned z = floatFromLatent z := by
    rcases hfmt with rfl | rfl | rfl
    · exact float_unsigned_form_f16
    · exact float_unsigned_form_f32
    · exact float_unsigned_form_f64
  rw [(huns _).1, (huns _).2, xor_mid_eq_add_mid hw]

-- ── 5. Dict Mode & `dict_bounds_proven` (`src/mode/dict.zig`, `src/decompress/chunk.zig:194-205`) ──

/-- `dict_bounds_proven` check (`src/decompress/chunk.zig:194-205`). -/
def dictBinInBounds (dictLen : Nat) (lower : BitVec 32) (offsetBits : Nat) : Prop :=
  offsetBits ≤ 32 ∧ lower.toNat + (2 ^ offsetBits - 1) < dictLen

/-- Soundness of skipping runtime `checkBounds` when `dict_bounds_proven = true`:
    for every decoded index `lower + offset` with `offset < 2^offsetBits`, there is no
    32-bit wrap-around and `(lower + offset).toNat < dictLen` (strictly in bounds!). -/
theorem dict_bounds_proven_sound (dictLen : Nat) (hdict : dictLen ≤ maxEntries)
    (lower offset : BitVec 32) (offsetBits : Nat)
    (hbin : dictBinInBounds dictLen lower offsetBits)
    (hoff : offset.toNat < 2 ^ offsetBits) :
    (lower + offset).toNat < dictLen := by
  rcases hbin with ⟨hbits, hmax⟩
  have hsum_lt_dict : lower.toNat + offset.toNat < dictLen := by
    have : offset.toNat ≤ 2 ^ offsetBits - 1 := by omega
    omega
  have hsum_lt_32 : lower.toNat + offset.toNat < 2 ^ 32 := by
    unfold maxEntries at hdict; omega
  rw [BitVec.toNat_add, Nat.mod_eq_of_lt hsum_lt_32]
  exact hsum_lt_dict

/-- `Dict` lookup roundtrip (`src/mode/dict.zig:228-231`). -/
theorem dict_join_roundtrip (t : NumberType) (dict : Array (BitVec t.latentType.bits))
    (x : BitVec t.latentType.bits) (idx : Nat) (hidx : idx < dict.size)
    (hdict : dict[idx] = toLatentOrdered t x) :
    fromLatentOrdered t dict[idx] = x := by
  rw [hdict]
  exact toLatentOrdered_roundtrip t x

end Pcodec.Modes
