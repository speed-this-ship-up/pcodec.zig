import Std.Tactic.BVDecide
import Pcodec.Constants
import Pcodec.Bits

/-!
# Number-to-Latent Bijections and IEEE-754 Integer-Float Mappings

Formalizes and verifies `src/number.zig` and the bit-level IEEE-754 float helpers in
`src/mode/float_mult.zig`:
- Order-preserving bijections `toLatentOrdered` / `fromLatentOrdered` for all 11
  number types (`u8/16/32/64`, `i8/16/32/64`, `f16/f32/f64`), preserving exact signed
  ordering and IEEE-754 `totalOrder` (including `-0.0 < +0.0`, subnormals, `±∞`, NaNs).
- Equivalence between the signed-arithmetic-shift form (`src/number.zig`) and the
  unsigned-negation branchless form (`src/mode/float_mult.zig:213-215, 273-276`).
- Exact `intFloatFromLatent` / `intFloatToLatent` bijection on IEEE-754 integer-valued
  floats (`f16`, `f32`, `f64`), plus the AVX2 `2^52` bit-injection trick in
  `exactFloatFromSmallInt` (`src/mode/float_mult.zig:312-332`).
-/

namespace Pcodec.Number

-- ── 1. Latent midpoint (`src/number.zig:166-168`) ──────────────────────────

/-- The middle of the unsigned latent range: `2^(w - 1)`. -/
def mid (w : Nat) : BitVec w :=
  1#w <<< (w - 1)

/-- XOR with `mid` is identical to wrapping addition and wrapping subtraction by `mid`. -/
theorem xor_mid_eq_add_mid {w : Nat} (hw : 0 < w) (x : BitVec w) :
    x ^^^ mid w = x + mid w := by
  have hmid : (mid w).toNat = 2 ^ (w - 1) := by
    unfold mid
    rw [BitVec.toNat_shiftLeft, Nat.shiftLeft_eq]
    have h1 : 1 < 2 ^ w := Nat.one_lt_two_pow (by omega)
    have hpow : 2 ^ (w - 1) < 2 ^ w := Nat.pow_lt_pow_right (by decide) (by omega)
    simp [Nat.mod_eq_of_lt h1, Nat.mod_eq_of_lt hpow]
  have h2w : 2 ^ w = 2 ^ (w - 1) + 2 ^ (w - 1) := by
    have hs : w - 1 + 1 = w := Nat.sub_add_cancel hw
    calc 2 ^ w = 2 ^ (w - 1 + 1) := by rw [hs]
      _ = 2 ^ (w - 1) * 2 := Nat.pow_succ _ _
      _ = 2 ^ (w - 1) + 2 ^ (w - 1) := by omega
  apply BitVec.eq_of_toNat_eq
  rw [BitVec.toNat_add, hmid]
  by_cases hlt : x.toNat < 2 ^ (w - 1)
  · have hdisj : (x &&& mid w) = 0#w := by
      apply BitVec.eq_of_getLsbD_eq
      intro i
      simp only [BitVec.getLsbD_and, BitVec.getLsbD_zero, mid, BitVec.getLsbD_shiftLeft]
      by_cases hi : i = w - 1
      · subst hi
        have hfalse : x.getLsbD (w - 1) = false := by
          rw [BitVec.getLsbD_eq_getElem?_getD]
          simp only [show w - 1 < w by omega, BitVec.getElem?_eq_getElem, Option.getD_some,
            BitVec.getElem_eq_testBit_toNat]
          exact Nat.testBit_lt_two_pow hlt
        simp [hfalse]
      · by_cases hiw : i < w
        · by_cases hilt : i < w - 1
          · simp [hilt]
          · omega
        · simp [hiw]
    have hadd : x + mid w = x ^^^ mid w := by
      rw [BitVec.add_eq_or_of_and_eq_zero _ _ hdisj]
      apply BitVec.eq_of_getLsbD_eq
      intro i
      have h0 := congrArg (fun v => v.getLsbD i) hdisj
      simp only [BitVec.getLsbD_and, BitVec.getLsbD_zero] at h0
      simp only [BitVec.getLsbD_or, BitVec.getLsbD_xor]
      cases hx : x.getLsbD i <;> cases hm : (mid w).getLsbD i <;> simp_all
    rw [← hadd, BitVec.toNat_add, hmid]
  · have hge : 2 ^ (w - 1) ≤ x.toNat := by omega
    have hsub : (x ^^^ mid w) + mid w = x := by
      have hsub_lt : (x ^^^ mid w).toNat < 2 ^ (w - 1) := by
        have hmsb : (x ^^^ mid w).getLsbD (w - 1) = false := by
          simp only [BitVec.getLsbD_xor, mid, BitVec.getLsbD_shiftLeft, show w - 1 < w by omega,
            decide_true, Bool.true_and, Nat.lt_irrefl, decide_false, Bool.not_false, Nat.sub_self]
          have hx1 : x.getLsbD (w - 1) = true := by
            rw [BitVec.getLsbD_eq_getElem?_getD]
            simp only [show w - 1 < w by omega, BitVec.getElem?_eq_getElem, Option.getD_some,
              BitVec.getElem_eq_testBit_toNat, Nat.testBit_eq_decide_div_mod_eq]
            have hdiv : x.toNat / 2 ^ (w - 1) = 1 := by
              have hxlt : x.toNat < 2 ^ w := x.isLt
              have h1 : 1 * 2 ^ (w - 1) ≤ x.toNat := by omega
              have h2 : x.toNat < 2 * 2 ^ (w - 1) := by omega
              have hd1 := Nat.div_le_div_right (c := 2 ^ (w - 1)) h1
              have hd2 := Nat.div_lt_of_lt_mul (by rw [Nat.mul_comm]; exact h2)
              rw [Nat.mul_div_cancel _ (Nat.two_pow_pos _)] at hd1
              omega
            simp [hdiv]
          have hm1 : (1#w).getLsbD 0 = true := by
            simp [hw, BitVec.getElem_eq_testBit_toNat,
              Nat.mod_eq_of_lt (Nat.one_lt_two_pow (by omega : w ≠ 0))]
          simp [hx1, hm1]
        -- Since MSB is 0 and value < 2^w, value < 2^(w-1)
        by_cases hlt2 : (x ^^^ mid w).toNat < 2 ^ (w - 1)
        · exact hlt2
        · exfalso
          have hge2 : 2 ^ (w - 1) ≤ (x ^^^ mid w).toNat := by omega
          have hxlt : (x ^^^ mid w).toNat < 2 ^ w := (x ^^^ mid w).isLt
          have hdiv : (x ^^^ mid w).toNat / 2 ^ (w - 1) = 1 := by
            have h1 : 1 * 2 ^ (w - 1) ≤ (x ^^^ mid w).toNat := by omega
            have h2 : (x ^^^ mid w).toNat < 2 * 2 ^ (w - 1) := by omega
            have hd1 := Nat.div_le_div_right (c := 2 ^ (w - 1)) h1
            have hd2 := Nat.div_lt_of_lt_mul (by rw [Nat.mul_comm]; exact h2)
            rw [Nat.mul_div_cancel _ (Nat.two_pow_pos _)] at hd1
            omega
          rw [BitVec.getLsbD_eq_getElem?_getD] at hmsb
          simp only [show w - 1 < w by omega, BitVec.getElem?_eq_getElem, Option.getD_some,
            BitVec.getElem_eq_testBit_toNat, Nat.testBit_eq_decide_div_mod_eq, hdiv] at hmsb
          contradiction
      have hdisj : ((x ^^^ mid w) &&& mid w) = 0#w := by
        apply BitVec.eq_of_getLsbD_eq
        intro i
        simp only [BitVec.getLsbD_and, BitVec.getLsbD_zero]
        by_cases hi : i = w - 1
        · subst hi
          have hfalse : (x ^^^ mid w).getLsbD (w - 1) = false := by
            rw [BitVec.getLsbD_eq_getElem?_getD]
            simp only [show w - 1 < w by omega, BitVec.getElem?_eq_getElem, Option.getD_some,
              BitVec.getElem_eq_testBit_toNat]
            exact Nat.testBit_lt_two_pow hsub_lt
          rw [hfalse]
          intro _; rfl
        · simp only [mid, BitVec.getLsbD_shiftLeft]
          by_cases hiw : i < w
          · by_cases hilt : i < w - 1
            · simp [hilt]
            · omega
          · simp [hiw]
      have hor : (x ^^^ mid w) + mid w = (x ^^^ mid w) ^^^ mid w := by
        rw [BitVec.add_eq_or_of_and_eq_zero _ _ hdisj]
        apply BitVec.eq_of_getLsbD_eq
        intro i
        have h0 := congrArg (fun v => v.getLsbD i) hdisj
        simp only [BitVec.getLsbD_and, BitVec.getLsbD_zero] at h0
        simp only [BitVec.getLsbD_or, BitVec.getLsbD_xor]
        cases ha : (x ^^^ mid w).getLsbD i <;> cases hm : (mid w).getLsbD i <;> simp_all
      rw [hor, BitVec.xor_assoc, BitVec.xor_self, BitVec.xor_zero]
    have h2 : mid w + mid w = 0#w := by
      apply BitVec.eq_of_toNat_eq
      rw [BitVec.toNat_add, hmid]
      simp [← h2w]
    have heq : x + mid w = x ^^^ mid w := by
      calc x + mid w = ((x ^^^ mid w) + mid w) + mid w := by rw [hsub]
        _ = (x ^^^ mid w) + (mid w + mid w) := BitVec.add_assoc _ _ _
        _ = x ^^^ mid w := by rw [h2, BitVec.add_zero]
    rw [← heq, BitVec.toNat_add, hmid]

theorem mid_add_mid {w : Nat} (hw : 0 < w) : mid w + mid w = 0#w := by
  have := xor_mid_eq_add_mid hw (mid w)
  rw [BitVec.xor_self] at this
  exact this.symm

theorem xor_mid_eq_sub_mid {w : Nat} (hw : 0 < w) (x : BitVec w) :
    x ^^^ mid w = x - mid w := by
  rw [xor_mid_eq_add_mid hw]
  have hneg : -mid w = mid w := by
    have h := mid_add_mid hw
    calc -mid w = 0#w - mid w := by simp
      _ = (mid w + mid w) - mid w := by rw [h]
      _ = mid w := by rw [BitVec.add_sub_cancel]
  rw [BitVec.sub_eq_add_neg, hneg]

-- ── 2. Signed integer ordered latent mapping (`src/number.zig:174-196`) ────

def signedToLatent {w : Nat} (x : BitVec w) : BitVec w := x ^^^ mid w
def signedFromLatent {w : Nat} (l : BitVec w) : BitVec w := l ^^^ mid w

theorem signed_roundtrip {w : Nat} (x : BitVec w) :
    signedFromLatent (signedToLatent x) = x := by
  unfold signedFromLatent signedToLatent
  rw [BitVec.xor_assoc, BitVec.xor_self, BitVec.xor_zero]

theorem signed_roundtrip_inv {w : Nat} (l : BitVec w) :
    signedToLatent (signedFromLatent l) = l :=
  signed_roundtrip l

theorem signedToLatent_order_i8 (a b : BitVec 8) :
    a.slt b = (signedToLatent a < signedToLatent b) := by
  unfold signedToLatent mid; bv_decide

theorem signedToLatent_order_i16 (a b : BitVec 16) :
    a.slt b = (signedToLatent a < signedToLatent b) := by
  unfold signedToLatent mid; bv_decide

theorem signedToLatent_order_i32 (a b : BitVec 32) :
    a.slt b = (signedToLatent a < signedToLatent b) := by
  unfold signedToLatent mid; bv_decide

theorem signedToLatent_order_i64 (a b : BitVec 64) :
    a.slt b = (signedToLatent a < signedToLatent b) := by
  unfold signedToLatent mid; bv_decide

-- ── 3. IEEE-754 float ordered latent mapping (`src/number.zig:178-203`) ────

/-- `toLatentOrdered` for IEEE-754 floats (`src/number.zig:178-184`):
    flips every bit of a negative float (sign bit 1) and only the sign bit of non-negative ones. -/
def floatToLatent {w : Nat} (raw : BitVec w) : BitVec w :=
  let flipAll := raw.sshiftRight (w - 1)
  raw ^^^ (flipAll ||| mid w)

/-- `fromLatentOrdered` for IEEE-754 floats (`src/number.zig:197-202`). -/
def floatFromLatent {w : Nat} (l : BitVec w) : BitVec w :=
  let signMask := l.sshiftRight (w - 1)
  l ^^^ ((~~~signMask) ||| mid w)

/-- Unsigned-negation form used in `src/mode/float_mult.zig:213-215, 273-276`. -/
def floatToLatentUnsigned {w : Nat} (raw : BitVec w) : BitVec w :=
  raw ^^^ ((0#w - (raw >>> (w - 1))) ||| mid w)

def floatFromLatentUnsigned {w : Nat} (l : BitVec w) : BitVec w :=
  l ^^^ ((~~~(0#w - (l >>> (w - 1)))) ||| mid w)

/-- IEEE 754-2008 `totalOrder` strict comparison on raw IEEE bit patterns (`f16`, `f32`, `f64`):
    - negative (`msb = true`) < non-negative (`msb = false`), so `-0.0 < +0.0`,
    - two non-negatives compare as unsigned integers,
    - two negatives compare in reverse unsigned order (so `-∞ < -max < ... < -0.0`). -/
def ieeeTotalLt {w : Nat} (a b : BitVec w) : Bool :=
  if a.msb != b.msb then a.msb
  else if a.msb then b < a
  else a < b

-- Exact bijections & order preservation for f16, f32, f64 via SAT (`bv_decide`)!

theorem float_roundtrip_f16 (x : BitVec 16) : floatFromLatent (floatToLatent x) = x := by
  unfold floatFromLatent floatToLatent mid; bv_decide

theorem float_roundtrip_inv_f16 (l : BitVec 16) : floatToLatent (floatFromLatent l) = l := by
  unfold floatFromLatent floatToLatent mid; bv_decide

theorem float_order_f16 (a b : BitVec 16) :
    ieeeTotalLt a b = (floatToLatent a < floatToLatent b) := by
  unfold ieeeTotalLt floatToLatent mid; bv_decide

theorem float_unsigned_form_f16 (x : BitVec 16) :
    floatToLatentUnsigned x = floatToLatent x ∧ floatFromLatentUnsigned x = floatFromLatent x := by
  unfold floatToLatentUnsigned floatFromLatentUnsigned floatToLatent floatFromLatent mid; bv_decide

theorem float_roundtrip_f32 (x : BitVec 32) : floatFromLatent (floatToLatent x) = x := by
  unfold floatFromLatent floatToLatent mid; bv_decide

theorem float_roundtrip_inv_f32 (l : BitVec 32) : floatToLatent (floatFromLatent l) = l := by
  unfold floatFromLatent floatToLatent mid; bv_decide

theorem float_order_f32 (a b : BitVec 32) :
    ieeeTotalLt a b = (floatToLatent a < floatToLatent b) := by
  unfold ieeeTotalLt floatToLatent mid; bv_decide

theorem float_unsigned_form_f32 (x : BitVec 32) :
    floatToLatentUnsigned x = floatToLatent x ∧ floatFromLatentUnsigned x = floatFromLatent x := by
  unfold floatToLatentUnsigned floatFromLatentUnsigned floatToLatent floatFromLatent mid; bv_decide

theorem float_roundtrip_f64 (x : BitVec 64) : floatFromLatent (floatToLatent x) = x := by
  unfold floatFromLatent floatToLatent mid; bv_decide

theorem float_roundtrip_inv_f64 (l : BitVec 64) : floatToLatent (floatFromLatent l) = l := by
  unfold floatFromLatent floatToLatent mid; bv_decide

theorem float_order_f64 (a b : BitVec 64) :
    ieeeTotalLt a b = (floatToLatent a < floatToLatent b) := by
  unfold ieeeTotalLt floatToLatent mid; bv_decide

theorem float_unsigned_form_f64 (x : BitVec 64) :
    floatToLatentUnsigned x = floatToLatent x ∧ floatFromLatentUnsigned x = floatFromLatent x := by
  unfold floatToLatentUnsigned floatFromLatentUnsigned floatToLatent floatFromLatent mid; bv_decide

-- ── 4. Unified `toLatentOrdered` / `fromLatentOrdered` over all 11 types ───

def toLatentOrdered (t : NumberType) (x : BitVec t.latentType.bits) : BitVec t.latentType.bits :=
  if t.isFloat then floatToLatent x
  else if t.isSignedInt then signedToLatent x
  else x

def fromLatentOrdered (t : NumberType) (l : BitVec t.latentType.bits) : BitVec t.latentType.bits :=
  if t.isFloat then floatFromLatent l
  else if t.isSignedInt then signedFromLatent l
  else l

/-- **All 11 Pco NumberTypes** satisfy `fromLatentOrdered t (toLatentOrdered t x) = x`. -/
theorem toLatentOrdered_roundtrip (t : NumberType) (x : BitVec t.latentType.bits) :
    fromLatentOrdered t (toLatentOrdered t x) = x := by
  cases t
  · rfl -- u32
  · rfl -- u64
  · exact signed_roundtrip x -- i32
  · exact signed_roundtrip x -- i64
  · exact float_roundtrip_f32 x -- f32
  · exact float_roundtrip_f64 x -- f64
  · rfl -- u16
  · exact signed_roundtrip x -- i16
  · exact float_roundtrip_f16 x -- f16
  · rfl -- u8
  · exact signed_roundtrip x -- i8

/-- Inverse direction for all 11 Pco NumberTypes. -/
theorem fromLatentOrdered_roundtrip (t : NumberType) (l : BitVec t.latentType.bits) :
    toLatentOrdered t (fromLatentOrdered t l) = l := by
  cases t
  · rfl
  · rfl
  · exact signed_roundtrip_inv l
  · exact signed_roundtrip_inv l
  · exact float_roundtrip_inv_f32 l
  · exact float_roundtrip_inv_f64 l
  · rfl
  · exact signed_roundtrip_inv l
  · exact float_roundtrip_inv_f16 l
  · rfl
  · exact signed_roundtrip_inv l

-- ── 5. IEEE-754 integer-float bijection (`src/number.zig:312-335`) ─────────

/-- Exact IEEE-754 format parameters for `f16`, `f32`, `f64`. -/
structure FloatFormat where
  expBits : Nat
  precBits : Nat
  deriving DecidableEq, Repr

namespace FloatFormat

abbrev f16 : FloatFormat := ⟨5, 10⟩
abbrev f32 : FloatFormat := ⟨8, 23⟩
abbrev f64 : FloatFormat := ⟨11, 52⟩

abbrev width (fmt : FloatFormat) : Nat := 1 + fmt.expBits + fmt.precBits
def expBias (fmt : FloatFormat) : Nat := (1 <<< (fmt.expBits - 1)) - 1
def gpi (fmt : FloatFormat) : Nat := 1 <<< (fmt.precBits + 1)

/-- Exact IEEE-754 bit encoding of `gpi = 2^(precBits + 1)`. -/
def gpiBits (fmt : FloatFormat) : Nat :=
  (fmt.expBias + fmt.precBits + 1) <<< fmt.precBits

/-- Exact IEEE-754 encoding of a non-negative integer `n < gpi`. -/
def encodeSmallPosInt (fmt : FloatFormat) (n : Nat) : Nat :=
  if n = 0 then 0
  else
    let e := Nat.log2 n
    let biasedExp := fmt.expBias + e
    let frac := (n - 2 ^ e) <<< (fmt.precBits - e)
    (biasedExp <<< fmt.precBits) ||| frac

/-- Exact integer decoded from a non-negative IEEE-754 float bit pattern `< gpiBits`. -/
def decodeSmallPosInt (fmt : FloatFormat) (bits : Nat) : Nat :=
  if bits = 0 then 0
  else
    let biasedExp := bits >>> fmt.precBits
    let e := biasedExp - fmt.expBias
    let frac := bits % (1 <<< fmt.precBits)
    (1 <<< e) + (frac >>> (fmt.precBits - e))

/-- Predicate that a non-negative IEEE-754 float bit pattern `< gpiBits` represents
    an exact integer (zero, or exponent `0 ≤ e ≤ precBits` with bottom `precBits - e` bits 0). -/
def isSmallPosIntBits (fmt : FloatFormat) (bits : Nat) : Prop :=
  bits = 0 ∨
  (let biasedExp := bits >>> fmt.precBits
   let frac := bits % (1 <<< fmt.precBits)
   fmt.expBias ≤ biasedExp ∧ biasedExp ≤ fmt.expBias + fmt.precBits ∧
   frac % (1 <<< (fmt.precBits - (biasedExp - fmt.expBias))) = 0)

theorem gpiBits_f16 : f16.gpiBits = 0x6800 := by decide
theorem gpiBits_f32 : f32.gpiBits = 0x4b800000 := by decide
theorem gpiBits_f64 : f64.gpiBits = 0x4340000000000000 := by decide

/-- `encodeSmallPosInt` produces bit patterns strictly below `gpiBits` and decodes
    back to the EXACT integer `n` for EVERY `n < gpi` (for `f16`, `f32`, `f64`). -/
theorem decode_encodeSmallPosInt (fmt : FloatFormat) (hfmt : fmt = f16 ∨ fmt = f32 ∨ fmt = f64)
    (n : Nat) (hn : n < fmt.gpi) :
    fmt.encodeSmallPosInt n < fmt.gpiBits ∧
    fmt.decodeSmallPosInt (fmt.encodeSmallPosInt n) = n := by
  have hprec_pos : 0 < fmt.precBits := by rcases hfmt with rfl | rfl | rfl <;> decide
  have hbias_pos : 0 < fmt.expBias := by rcases hfmt with rfl | rfl | rfl <;> decide
  by_cases h0 : n = 0
  · subst h0
    simp only [encodeSmallPosInt, decodeSmallPosInt, ↓reduceIte, and_true]
    rcases hfmt with rfl | rfl | rfl <;> decide
  · unfold encodeSmallPosInt decodeSmallPosInt
    simp only [h0, ↓reduceIte]
    let e := Nat.log2 n
    have he_lo : 2 ^ e ≤ n := Nat.log2_self_le h0
    have he_hi : n < 2 ^ (e + 1) := Nat.lt_log2_self
    have he_le : e ≤ fmt.precBits := by
      have hgpi : fmt.gpi = 2 ^ (fmt.precBits + 1) := by
        simp [gpi, Nat.shiftLeft_eq]
      rw [hgpi] at hn
      apply Nat.le_of_not_gt
      intro hgt
      have : 2 ^ (fmt.precBits + 1) ≤ 2 ^ e := Nat.pow_le_pow_right (by decide) (by omega)
      omega
    have hrem_lt : n - 2 ^ e < 2 ^ e := by
      rw [Nat.pow_succ] at he_hi; omega
    have hfrac_lt : (n - 2 ^ e) * 2 ^ (fmt.precBits - e) < 2 ^ fmt.precBits := by
      have hpow : 2 ^ e * 2 ^ (fmt.precBits - e) = 2 ^ fmt.precBits := by
        rw [← Nat.pow_add]; congr 1; omega
      rw [← hpow]
      exact Nat.mul_lt_mul_of_pos_right hrem_lt (Nat.two_pow_pos _)
    have hfrac_eq : (n - 2 ^ e) <<< (fmt.precBits - e) = (n - 2 ^ e) * 2 ^ (fmt.precBits - e) :=
      Nat.shiftLeft_eq _ _
    have hsh_exp : (fmt.expBias + e) <<< fmt.precBits = (fmt.expBias + e) * 2 ^ fmt.precBits :=
      Nat.shiftLeft_eq _ _
    have hor_eq : ((fmt.expBias + e) <<< fmt.precBits) ||| ((n - 2 ^ e) <<< (fmt.precBits - e)) =
        (fmt.expBias + e) * 2 ^ fmt.precBits + (n - 2 ^ e) * 2 ^ (fmt.precBits - e) := by
      rw [hsh_exp, hfrac_eq]
      apply Nat.eq_of_testBit_eq
      intro i
      rw [Nat.testBit_or]
      have hcomm : (fmt.expBias + e) * 2 ^ fmt.precBits + (n - 2 ^ e) * 2 ^ (fmt.precBits - e) =
          (n - 2 ^ e) * 2 ^ (fmt.precBits - e) + (fmt.expBias + e) * 2 ^ fmt.precBits := Nat.add_comm _ _
      rw [hcomm]
      by_cases hi : i < fmt.precBits
      · have h1 : ((fmt.expBias + e) * 2 ^ fmt.precBits).testBit i = false := by
          rw [Nat.mul_comm, Nat.testBit_two_pow_mul]
          simp [show ¬ (fmt.precBits ≤ i) by omega]
        rw [h1, Bool.false_or]
        have happ := Bits.natToBits_append ((n - 2 ^ e) * 2 ^ (fmt.precBits - e)) (fmt.expBias + e) fmt.precBits 1 hfrac_lt
        have hget := congrArg (fun l => l[i]?) happ
        simp only [Bits.natToBits, List.getElem?_append_left (by simp [hi] : i < (List.ofFn fun j : Fin fmt.precBits => _).length),
          List.getElem?_ofFn, show i < fmt.precBits + 1 by omega, hi, ↓reduceDIte] at hget
        exact (Option.some.inj hget).symm
      · have hge : fmt.precBits ≤ i := by omega
        have h2 : ((n - 2 ^ e) * 2 ^ (fmt.precBits - e)).testBit i = false :=
          Nat.testBit_lt_two_pow (Nat.lt_of_lt_of_le hfrac_lt (Nat.pow_le_pow_right (by decide) hge))
        rw [h2, Bool.or_false]
        have hshift1 : ((n - 2 ^ e) * 2 ^ (fmt.precBits - e) + (fmt.expBias + e) * 2 ^ fmt.precBits) / 2 ^ fmt.precBits =
            fmt.expBias + e := by
          rw [Nat.add_mul_div_right _ _ (Nat.two_pow_pos _), Nat.div_eq_of_lt hfrac_lt, Nat.zero_add]
        have hshift2 : ((fmt.expBias + e) * 2 ^ fmt.precBits) / 2 ^ fmt.precBits = fmt.expBias + e :=
          Nat.mul_div_cancel _ (Nat.two_pow_pos _)
        have htb1 : ((n - 2 ^ e) * 2 ^ (fmt.precBits - e) + (fmt.expBias + e) * 2 ^ fmt.precBits).testBit i =
            (((n - 2 ^ e) * 2 ^ (fmt.precBits - e) + (fmt.expBias + e) * 2 ^ fmt.precBits) / 2 ^ fmt.precBits).testBit (i - fmt.precBits) := by
          rw [Nat.testBit_div_two_pow, show i - fmt.precBits + fmt.precBits = i by omega]
        have htb2 : ((fmt.expBias + e) * 2 ^ fmt.precBits).testBit i =
            (((fmt.expBias + e) * 2 ^ fmt.precBits) / 2 ^ fmt.precBits).testBit (i - fmt.precBits) := by
          rw [Nat.testBit_div_two_pow, show i - fmt.precBits + fmt.precBits = i by omega]
        rw [htb1, htb2, hshift1, hshift2]
    rw [hor_eq]
    have hne0 : (fmt.expBias + e) * 2 ^ fmt.precBits + (n - 2 ^ e) * 2 ^ (fmt.precBits - e) ≠ 0 := by
      have : 1 ≤ (fmt.expBias + e) * 2 ^ fmt.precBits :=
        Nat.mul_pos (by omega) (Nat.two_pow_pos _)
      omega
    have hlt_gpi : (fmt.expBias + e) * 2 ^ fmt.precBits + (n - 2 ^ e) * 2 ^ (fmt.precBits - e) < fmt.gpiBits := by
      unfold gpiBits
      rw [Nat.shiftLeft_eq]
      have h1 : fmt.expBias + e + 1 ≤ fmt.expBias + fmt.precBits + 1 := by omega
      have h2 := Nat.mul_le_mul_right (2 ^ fmt.precBits) h1
      rw [Nat.add_mul, Nat.one_mul] at h2
      omega
    refine ⟨hlt_gpi, ?_⟩
    simp only [hne0, ↓reduceIte]
    have hdiv : ((fmt.expBias + e) * 2 ^ fmt.precBits + (n - 2 ^ e) * 2 ^ (fmt.precBits - e)) >>> fmt.precBits =
        fmt.expBias + e := by
      rw [Nat.shiftRight_eq_div_pow, Nat.add_comm, Nat.add_mul_div_right _ _ (Nat.two_pow_pos _),
          Nat.div_eq_of_lt hfrac_lt, Nat.zero_add]
    have hmod : ((fmt.expBias + e) * 2 ^ fmt.precBits + (n - 2 ^ e) * 2 ^ (fmt.precBits - e)) % (1 <<< fmt.precBits) =
        (n - 2 ^ e) * 2 ^ (fmt.precBits - e) := by
      rw [Nat.shiftLeft_eq, Nat.one_mul, Nat.mul_add_mod_self_right, Nat.mod_eq_of_lt hfrac_lt]
    rw [hdiv, hmod]
    have he_sub : fmt.expBias + e - fmt.expBias = e := by omega
    rw [he_sub, Nat.shiftRight_eq_div_pow, Nat.mul_div_cancel _ (Nat.two_pow_pos _),
        Nat.shiftLeft_eq, Nat.one_mul]
    omega

/-- Branchless sign mask in `number.Float.intFloatFromLatent` (`src/number.zig:316`) equals
    the vector arithmetic-shift sign mask in `intFloatFromLatentVector` (`src/mode/float_mult.zig:291`),
    and decodes sign + magnitude identically to the branching definition in `intFloatToLatent`! -/
theorem intFloat_sign_trick_f16 (l : BitVec 16) :
    let neg := ~~~(0#16 - (l >>> 15))
    let negVec := ~~~(l.sshiftRight 15)
    let absInt := (l ^^^ neg) &&& 0x7FFF#16
    neg = negVec ∧
    (if l.msb then l - 0x8000#16 else 0x7FFF#16 - l) = absInt ∧
    (if l.msb then 0#16 else 0x8000#16) = (neg &&& 0x8000#16) := by
  bv_decide

theorem intFloat_sign_trick_f32 (l : BitVec 32) :
    let neg := ~~~(0#32 - (l >>> 31))
    let negVec := ~~~(l.sshiftRight 31)
    let absInt := (l ^^^ neg) &&& 0x7FFFFFFF#32
    neg = negVec ∧
    (if l.msb then l - 0x80000000#32 else 0x7FFFFFFF#32 - l) = absInt ∧
    (if l.msb then 0#32 else 0x80000000#32) = (neg &&& 0x80000000#32) := by
  bv_decide

theorem intFloat_sign_trick_f64 (l : BitVec 64) :
    let neg := ~~~(0#64 - (l >>> 63))
    let negVec := ~~~(l.sshiftRight 63)
    let absInt := (l ^^^ neg) &&& 0x7FFFFFFFFFFFFFFF#64
    neg = negVec ∧
    (if l.msb then l - 0x8000000000000000#64 else 0x7FFFFFFFFFFFFFFF#64 - l) = absInt ∧
    (if l.msb then 0#64 else 0x8000000000000000#64) = (neg &&& 0x8000000000000000#64) := by
  bv_decide

/-- Bit-level `intFloatFromLatent` (`src/number.zig:312-323`) for `f16`, `f32`, `f64`. -/
def intFloatFromLatent (fmt : FloatFormat) (l : BitVec fmt.width) : BitVec fmt.width :=
  let signMask := mid fmt.width
  let absMask := signMask - 1#fmt.width
  let neg := ~~~(0#fmt.width - (l >>> (fmt.width - 1)))
  let absInt := (l ^^^ neg) &&& absMask
  let absBits : BitVec fmt.width :=
    if absInt.toNat < fmt.gpi then
      BitVec.ofNat fmt.width (fmt.encodeSmallPosInt absInt.toNat)
    else
      absInt + (BitVec.ofNat fmt.width fmt.gpiBits - BitVec.ofNat fmt.width fmt.gpi)
  absBits ||| (neg &&& signMask)

/-- Bit-level `intFloatToLatent` (`src/number.zig:326-335`) for `f16`, `f32`, `f64`. -/
def intFloatToLatent (fmt : FloatFormat) (x : BitVec fmt.width) : BitVec fmt.width :=
  let signMask := mid fmt.width
  let mag := x &&& (~~~signMask)
  let absInt : BitVec fmt.width :=
    if mag.toNat < fmt.gpiBits then
      BitVec.ofNat fmt.width (fmt.decodeSmallPosInt mag.toNat)
    else
      BitVec.ofNat fmt.width fmt.gpi + (mag - BitVec.ofNat fmt.width fmt.gpiBits)
  if !x.msb then signMask + absInt else signMask - 1#fmt.width - absInt

private theorem intFloat_big_bv16 (a : BitVec 16) (h : 0x6800#16 ≤ (a &&& ~~~(1#16 <<< 15))) :
    let l := if !a.msb then (1#16 <<< 15) + (2048#16 + ((a &&& ~~~(1#16 <<< 15)) - 0x6800#16))
             else (1#16 <<< 15) - 1#16 - (2048#16 + ((a &&& ~~~(1#16 <<< 15)) - 0x6800#16))
    let neg := ~~~(0#16 - (l >>> 15))
    let absInt := (l ^^^ neg) &&& ((1#16 <<< 15) - 1#16)
    2048#16 ≤ absInt ∧ ((absInt + (0x6800#16 - 2048#16)) ||| (neg &&& (1#16 <<< 15))) = a := by
  bv_decide

private theorem intFloat_big_bv32 (a : BitVec 32) (h : 0x4b800000#32 ≤ (a &&& ~~~(1#32 <<< 31))) :
    let l := if !a.msb then (1#32 <<< 31) + (16777216#32 + ((a &&& ~~~(1#32 <<< 31)) - 0x4b800000#32))
             else (1#32 <<< 31) - 1#32 - (16777216#32 + ((a &&& ~~~(1#32 <<< 31)) - 0x4b800000#32))
    let neg := ~~~(0#32 - (l >>> 31))
    let absInt := (l ^^^ neg) &&& ((1#32 <<< 31) - 1#32)
    16777216#32 ≤ absInt ∧ ((absInt + (0x4b800000#32 - 16777216#32)) ||| (neg &&& (1#32 <<< 31))) = a := by
  bv_decide

private theorem intFloat_big_bv64 (a : BitVec 64) (h : 0x4340000000000000#64 ≤ (a &&& ~~~(1#64 <<< 63))) :
    let l := if !a.msb then (1#64 <<< 63) + (9007199254740992#64 + ((a &&& ~~~(1#64 <<< 63)) - 0x4340000000000000#64))
             else (1#64 <<< 63) - 1#64 - (9007199254740992#64 + ((a &&& ~~~(1#64 <<< 63)) - 0x4340000000000000#64))
    let neg := ~~~(0#64 - (l >>> 63))
    let absInt := (l ^^^ neg) &&& ((1#64 <<< 63) - 1#64)
    9007199254740992#64 ≤ absInt ∧ ((absInt + (0x4340000000000000#64 - 9007199254740992#64)) ||| (neg &&& (1#64 <<< 63))) = a := by
  bv_decide

private theorem intFloat_msb_bv16 (l e : BitVec 16) (h : e &&& (1#16 <<< 15) = 0#16) :
    (e ||| (~~~(0#16 - (l >>> 15)) &&& (1#16 <<< 15))).msb = !l.msb := by bv_decide

private theorem intFloat_msb_bv32 (l e : BitVec 32) (h : e &&& (1#32 <<< 31) = 0#32) :
    (e ||| (~~~(0#32 - (l >>> 31)) &&& (1#32 <<< 31))).msb = !l.msb := by bv_decide

private theorem intFloat_msb_bv64 (l e : BitVec 64) (h : e &&& (1#64 <<< 63) = 0#64) :
    (e ||| (~~~(0#64 - (l >>> 63)) &&& (1#64 <<< 63))).msb = !l.msb := by bv_decide

private theorem intFloat_reconstruct_bv16 (l : BitVec 16) :
    let absInt := (l ^^^ ~~~(0#16 - (l >>> 15))) &&& ((1#16 <<< 15) - 1#16)
    (if l.msb then (1#16 <<< 15) + absInt else (1#16 <<< 15) - 1#16 - absInt) = l := by bv_decide

private theorem intFloat_reconstruct_bv32 (l : BitVec 32) :
    let absInt := (l ^^^ ~~~(0#32 - (l >>> 31))) &&& ((1#32 <<< 31) - 1#32)
    (if l.msb then (1#32 <<< 31) + absInt else (1#32 <<< 31) - 1#32 - absInt) = l := by bv_decide

private theorem intFloat_reconstruct_bv64 (l : BitVec 64) :
    let absInt := (l ^^^ ~~~(0#64 - (l >>> 63))) &&& ((1#64 <<< 63) - 1#64)
    (if l.msb then (1#64 <<< 63) + absInt else (1#64 <<< 63) - 1#64 - absInt) = l := by bv_decide

/-- Exact roundtrip of `intFloatFromLatent ∘ intFloatToLatent` on EVERY `f64`/`f32`/`f16`
    integer-valued float above `gpiBits` (large integer floats, `±∞`, and every NaN payload)! -/
theorem intFloat_roundtrip_big (fmt : FloatFormat) (hfmt : fmt = f16 ∨ fmt = f32 ∨ fmt = f64)
    (x : BitVec fmt.width) (hbig : fmt.gpiBits ≤ (x &&& (~~~mid fmt.width)).toNat) :
    fmt.intFloatFromLatent (fmt.intFloatToLatent x) = x := by
  rcases hfmt with rfl | rfl | rfl
  · have hbig' : 0x6800#16 ≤ (x &&& ~~~(1#16 <<< 15)) := by
      rw [BitVec.le_def]; exact hbig
    have hres := intFloat_big_bv16 x hbig'
    unfold intFloatFromLatent intFloatToLatent
    have hnot1 : ¬ (x &&& ~~~mid f16.width).toNat < f16.gpiBits := Nat.not_lt.mpr hbig
    have hnot2 : ¬ (((if !x.msb then (1#16 <<< 15) + (2048#16 + ((x &&& ~~~(1#16 <<< 15)) - 0x6800#16))
                      else (1#16 <<< 15) - 1#16 - (2048#16 + ((x &&& ~~~(1#16 <<< 15)) - 0x6800#16))) ^^^
                      ~~~(0#16 - ((if !x.msb then (1#16 <<< 15) + (2048#16 + ((x &&& ~~~(1#16 <<< 15)) - 0x6800#16))
                      else (1#16 <<< 15) - 1#16 - (2048#16 + ((x &&& ~~~(1#16 <<< 15)) - 0x6800#16))) >>> 15))) &&&
                      ((1#16 <<< 15) - 1#16)).toNat < 2048 := by
      have := hres.1; rw [BitVec.le_def] at this; exact Nat.not_lt.mpr this
    dsimp only
    simp only [hnot1, ↓reduceIte]
    change (let l := if !x.msb then (1#16 <<< 15) + (2048#16 + ((x &&& ~~~(1#16 <<< 15)) - 0x6800#16))
                     else (1#16 <<< 15) - 1#16 - (2048#16 + ((x &&& ~~~(1#16 <<< 15)) - 0x6800#16))
            let neg := ~~~(0#16 - (l >>> 15))
            let absInt := (l ^^^ neg) &&& ((1#16 <<< 15) - 1#16)
            (if absInt.toNat < 2048 then BitVec.ofNat 16 (f16.encodeSmallPosInt absInt.toNat)
             else absInt + (0x6800#16 - 2048#16)) ||| (neg &&& (1#16 <<< 15))) = x
    dsimp only
    simp only [hnot2, ↓reduceIte]
    exact hres.2
  · have hbig' : 0x4b800000#32 ≤ (x &&& ~~~(1#32 <<< 31)) := by
      rw [BitVec.le_def]; exact hbig
    have hres := intFloat_big_bv32 x hbig'
    unfold intFloatFromLatent intFloatToLatent
    have hnot1 : ¬ (x &&& ~~~mid f32.width).toNat < f32.gpiBits := Nat.not_lt.mpr hbig
    have hnot2 : ¬ (((if !x.msb then (1#32 <<< 31) + (16777216#32 + ((x &&& ~~~(1#32 <<< 31)) - 0x4b800000#32))
                      else (1#32 <<< 31) - 1#32 - (16777216#32 + ((x &&& ~~~(1#32 <<< 31)) - 0x4b800000#32))) ^^^
                      ~~~(0#32 - ((if !x.msb then (1#32 <<< 31) + (16777216#32 + ((x &&& ~~~(1#32 <<< 31)) - 0x4b800000#32))
                      else (1#32 <<< 31) - 1#32 - (16777216#32 + ((x &&& ~~~(1#32 <<< 31)) - 0x4b800000#32))) >>> 31))) &&&
                      ((1#32 <<< 31) - 1#32)).toNat < 16777216 := by
      have := hres.1; rw [BitVec.le_def] at this; exact Nat.not_lt.mpr this
    dsimp only
    simp only [hnot1, ↓reduceIte]
    change (let l := if !x.msb then (1#32 <<< 31) + (16777216#32 + ((x &&& ~~~(1#32 <<< 31)) - 0x4b800000#32))
                     else (1#32 <<< 31) - 1#32 - (16777216#32 + ((x &&& ~~~(1#32 <<< 31)) - 0x4b800000#32))
            let neg := ~~~(0#32 - (l >>> 31))
            let absInt := (l ^^^ neg) &&& ((1#32 <<< 31) - 1#32)
            (if absInt.toNat < 16777216 then BitVec.ofNat 32 (f32.encodeSmallPosInt absInt.toNat)
             else absInt + (0x4b800000#32 - 16777216#32)) ||| (neg &&& (1#32 <<< 31))) = x
    dsimp only
    simp only [hnot2, ↓reduceIte]
    exact hres.2
  · have hbig' : 0x4340000000000000#64 ≤ (x &&& ~~~(1#64 <<< 63)) := by
      rw [BitVec.le_def]; exact hbig
    have hres := intFloat_big_bv64 x hbig'
    unfold intFloatFromLatent intFloatToLatent
    have hnot1 : ¬ (x &&& ~~~mid f64.width).toNat < f64.gpiBits := Nat.not_lt.mpr hbig
    have hnot2 : ¬ (((if !x.msb then (1#64 <<< 63) + (9007199254740992#64 + ((x &&& ~~~(1#64 <<< 63)) - 0x4340000000000000#64))
                      else (1#64 <<< 63) - 1#64 - (9007199254740992#64 + ((x &&& ~~~(1#64 <<< 63)) - 0x4340000000000000#64))) ^^^
                      ~~~(0#64 - ((if !x.msb then (1#64 <<< 63) + (9007199254740992#64 + ((x &&& ~~~(1#64 <<< 63)) - 0x4340000000000000#64))
                      else (1#64 <<< 63) - 1#64 - (9007199254740992#64 + ((x &&& ~~~(1#64 <<< 63)) - 0x4340000000000000#64))) >>> 63))) &&&
                      ((1#64 <<< 63) - 1#64)).toNat < 9007199254740992 := by
      have := hres.1; rw [BitVec.le_def] at this; exact Nat.not_lt.mpr this
    dsimp only
    simp only [hnot1, ↓reduceIte]
    change (let l := if !x.msb then (1#64 <<< 63) + (9007199254740992#64 + ((x &&& ~~~(1#64 <<< 63)) - 0x4340000000000000#64))
                     else (1#64 <<< 63) - 1#64 - (9007199254740992#64 + ((x &&& ~~~(1#64 <<< 63)) - 0x4340000000000000#64))
            let neg := ~~~(0#64 - (l >>> 63))
            let absInt := (l ^^^ neg) &&& ((1#64 <<< 63) - 1#64)
            (if absInt.toNat < 9007199254740992 then BitVec.ofNat 64 (f64.encodeSmallPosInt absInt.toNat)
             else absInt + (0x4340000000000000#64 - 9007199254740992#64)) ||| (neg &&& (1#64 <<< 63))) = x
    dsimp only
    simp only [hnot2, ↓reduceIte]
    exact hres.2

/-- Exact roundtrip of `intFloatToLatent ∘ intFloatFromLatent` on EVERY small-integer latent
    (`absInt < gpi`, both positive and negative including `+0.0` and `-0.0`!). -/
theorem intFloat_roundtrip_small_latent (fmt : FloatFormat)
    (hfmt : fmt = f16 ∨ fmt = f32 ∨ fmt = f64)
    (l : BitVec fmt.width)
    (hsmall : ((l ^^^ ~~~(0#fmt.width - (l >>> (fmt.width - 1)))) &&& (mid fmt.width - 1#fmt.width)).toNat < fmt.gpi) :
    fmt.intFloatToLatent (fmt.intFloatFromLatent l) = l := by
  unfold intFloatFromLatent intFloatToLatent
  simp only [hsmall, ↓reduceIte]
  let neg := ~~~(0#fmt.width - (l >>> (fmt.width - 1)))
  let absInt := (l ^^^ neg) &&& (mid fmt.width - 1#fmt.width)
  have hdec := fmt.decode_encodeSmallPosInt hfmt absInt.toNat hsmall
  -- `encodeSmallPosInt absInt.toNat < gpiBits < 2^(width - 1)` so its sign bit is 0
  have hgpi_lt_mid : fmt.gpiBits < 2 ^ (fmt.width - 1) := by
    rcases hfmt with rfl | rfl | rfl <;> decide
  have henc_lt_mid : fmt.encodeSmallPosInt absInt.toNat < 2 ^ (fmt.width - 1) :=
    Nat.lt_trans hdec.1 hgpi_lt_mid
  have henc_bv : (BitVec.ofNat fmt.width (fmt.encodeSmallPosInt absInt.toNat)) &&& mid fmt.width = 0#fmt.width := by
    apply BitVec.eq_of_getLsbD_eq
    intro i
    simp only [BitVec.getLsbD_and, BitVec.getLsbD_zero, mid, BitVec.getLsbD_shiftLeft]
    by_cases hi : i = fmt.width - 1
    · subst hi
      have hlt : fmt.width - 1 < fmt.width := by rcases hfmt with rfl | rfl | rfl <;> decide
      have h0 : (BitVec.ofNat fmt.width (fmt.encodeSmallPosInt absInt.toNat)).getLsbD (fmt.width - 1) = false := by
        rw [BitVec.getLsbD_eq_getElem?_getD]
        simp only [hlt, BitVec.getElem?_eq_getElem, Option.getD_some, BitVec.getElem_eq_testBit_toNat,
          BitVec.toNat_ofNat]
        have hlt2 : fmt.encodeSmallPosInt absInt.toNat < 2 ^ fmt.width :=
          Nat.lt_trans henc_lt_mid (Nat.pow_lt_pow_right (by decide) hlt)
        rw [Nat.mod_eq_of_lt hlt2]
        exact Nat.testBit_lt_two_pow henc_lt_mid
      simp [h0]
    · by_cases hiw : i < fmt.width
      · by_cases hilt : i < fmt.width - 1
        · simp [hilt]
        · omega
      · simp [hiw]
  have hmag : ((BitVec.ofNat fmt.width (fmt.encodeSmallPosInt absInt.toNat) ||| (neg &&& mid fmt.width)) &&&
      ~~~mid fmt.width) = BitVec.ofNat fmt.width (fmt.encodeSmallPosInt absInt.toNat) := by
    apply BitVec.eq_of_getLsbD_eq
    intro i
    have h0 := congrArg (fun v => v.getLsbD i) henc_bv
    simp only [BitVec.getLsbD_and, BitVec.getLsbD_zero] at h0
    simp only [BitVec.getLsbD_and, BitVec.getLsbD_or, BitVec.getLsbD_not]
    by_cases hiw : i < fmt.width
    · cases hm : (mid fmt.width).getLsbD i <;> simp_all
    · simp [hiw]
  have hmag_nat : (BitVec.ofNat fmt.width (fmt.encodeSmallPosInt absInt.toNat)).toNat =
      fmt.encodeSmallPosInt absInt.toNat := by
    have hlt2 : fmt.encodeSmallPosInt absInt.toNat < 2 ^ fmt.width :=
      Nat.lt_trans henc_lt_mid (Nat.pow_lt_pow_right (by decide) (by rcases hfmt with rfl | rfl | rfl <;> decide))
    simp [Nat.mod_eq_of_lt hlt2]
  have hmsb : ((BitVec.ofNat fmt.width (fmt.encodeSmallPosInt absInt.toNat) ||| (neg &&& mid fmt.width))).msb = !l.msb := by
    rcases hfmt with rfl | rfl | rfl
    · exact intFloat_msb_bv16 l _ henc_bv
    · exact intFloat_msb_bv32 l _ henc_bv
    · exact intFloat_msb_bv64 l _ henc_bv
  have hlt_mag : ((BitVec.ofNat fmt.width (fmt.encodeSmallPosInt absInt.toNat) ||| (neg &&& mid fmt.width)) &&&
      ~~~mid fmt.width).toNat < fmt.gpiBits := by
    rw [hmag, hmag_nat]; exact hdec.1
  change (let mag := (BitVec.ofNat fmt.width (fmt.encodeSmallPosInt absInt.toNat) ||| (neg &&& mid fmt.width)) &&& ~~~mid fmt.width
          let ai := if mag.toNat < fmt.gpiBits then BitVec.ofNat fmt.width (fmt.decodeSmallPosInt mag.toNat)
                    else BitVec.ofNat fmt.width fmt.gpi + (mag - BitVec.ofNat fmt.width fmt.gpiBits)
          if !(BitVec.ofNat fmt.width (fmt.encodeSmallPosInt absInt.toNat) ||| (neg &&& mid fmt.width)).msb
          then mid fmt.width + ai else mid fmt.width - 1#fmt.width - ai) = l
  dsimp only
  rw [hmag, hmag_nat]
  simp only [hdec.1, hdec.2, ↓reduceIte, BitVec.ofNat_toNat, BitVec.setWidth_eq, hmsb, Bool.not_not]
  rcases hfmt with rfl | rfl | rfl
  · exact intFloat_reconstruct_bv16 l
  · exact intFloat_reconstruct_bv32 l
  · exact intFloat_reconstruct_bv64 l

/-- Exact bit-injection identity for AVX2 `f64` `exactFloatFromSmallInt`
    (`src/mode/float_mult.zig:326-331`): for any `n < 2^52`, ORing `n` with the IEEE-754
    bits of `2^52` (`0x4330_0000_0000_0000`) produces the EXACT IEEE-754 encoding of `2^52 + n`! -/
theorem avx2_f64_two_pow_52_or_exact (n : Nat) (hn : n < 2 ^ 52) :
    (0x4330000000000000 ||| n) = FloatFormat.f64.encodeSmallPosInt (2 ^ 52 + n) := by
  unfold FloatFormat.encodeSmallPosInt FloatFormat.expBias
  have hne : 2 ^ 52 + n ≠ 0 := by omega
  have hlog : Nat.log2 (2 ^ 52 + n) = 52 := by
    have hhi : 2 ^ 52 + n < 2 ^ 53 := by omega
    have hb := Bits.bitWidth_eq_of_bounds (2 ^ 52 + n) 53 (by omega) hhi (by decide)
    unfold Bits.bitWidth at hb
    simp only [hne, ↓reduceIte] at hb
    omega
  simp only [hne, ↓reduceIte, hlog]
  have hsub : 2 ^ 52 + n - 2 ^ 52 = n := by omega
  rw [hsub]
  simp

end FloatFormat
end Pcodec.Number
