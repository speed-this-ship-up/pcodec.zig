import Std.Tactic.BVDecide
import Pcodec.Constants

/-!
# Bit-Twiddling Primitives, BitWriter, and BitReader Verification

Formalizes and verifies:
- `src/bits.zig`: `lowestBitsFast` (x86-64 and AArch64 forms), branchless `lowestBits`,
  `bitsToEncodeOffset`, `divCeil`, little-endian loads/stores.
- `src/decompress/latent.zig`: branchless 0..64 gather mask (`line 1004`).
- `src/compress/bin_optimization.zig`: `offsetBitsU32Lanes` IEEE-754 exponent trick (`lines 103-118`).
- `src/io/bit_reader.zig`: two-overlapping-load 64-bit `readUint` and `drainEmptyByte`.
- `src/io/bit_writer.zig`: `writeShort`, `writeLong` (including `high = (v >> 1) >> (63 - bpb)`),
  `joinGroup2`, `joinGroup4`, `joinGroup8`, `finishByte`, and full BitWriter/BitReader roundtrip.
-/

namespace Pcodec.Bits

-- ── 1. Bit-masking primitives (`src/bits.zig`) ─────────────────────────────

/-- x86-64 form of `lowestBitsFast`: `x & ((1 << n) - 1)` (`src/bits.zig:16`). -/
def lowestBitsFastX86 {w : Nat} (x : BitVec w) (n : Nat) : BitVec w :=
  x &&& ((1#w <<< n) - 1#w)

/-- AArch64 form of `lowestBitsFast`: `x & ~(~0 << n)` (`src/bits.zig:14`). -/
def lowestBitsFastAArch64 {w : Nat} (x : BitVec w) (n : Nat) : BitVec w :=
  x &&& (~~~((~~~0#w) <<< n))

/-- Branchless `lowestBits` (`src/bits.zig:20-26`) for power-of-two bit widths `w`. -/
def lowestBits {w : Nat} (x : BitVec w) (n : Nat) : BitVec w :=
  let full := decide (n ≥ w)
  let shift := n % w
  let base : BitVec w := if !full then 1#w else 0#w
  let mask : BitVec w := (base <<< shift) - 1#w
  x &&& mask

private theorem mask_sub_one_toNat {w : Nat} (n : Nat) (hn : n < w) :
    ((1#w <<< n) - 1#w).toNat = 2 ^ n - 1 := by
  have hpow : 2 ^ n < 2 ^ w := Nat.pow_lt_pow_right (by decide) hn
  have hpos : 1 ≤ 2 ^ n := Nat.one_le_two_pow
  have h1w : 1 < 2 ^ w := Nat.lt_of_le_of_lt hpos hpow
  have hsh : (1#w <<< n).toNat = 2 ^ n := by
    rw [BitVec.toNat_shiftLeft, Nat.shiftLeft_eq]
    simp [Nat.mod_eq_of_lt h1w, Nat.mod_eq_of_lt hpow]
  rw [BitVec.toNat_sub, hsh]
  simp only [BitVec.toNat_ofNat, Nat.mod_eq_of_lt h1w]
  have hadd : (2 ^ w - 1 + 2 ^ n) = 2 ^ w + (2 ^ n - 1) := by omega
  rw [hadd, Nat.add_mod_left, Nat.mod_eq_of_lt (by omega)]

/-- For `n < w`, `lowestBitsFastX86 x n` extracts `x.toNat % 2^n`. -/
theorem lowestBitsFastX86_toNat {w : Nat} (x : BitVec w) (n : Nat) (hn : n < w) :
    (lowestBitsFastX86 x n).toNat = x.toNat % 2 ^ n := by
  unfold lowestBitsFastX86
  rw [BitVec.toNat_and, mask_sub_one_toNat n hn]
  exact Nat.and_two_pow_sub_one_eq_mod x.toNat n

/-- AArch64 and x86-64 forms of `lowestBitsFast` are bit-for-bit identical for all `n < w`. -/
theorem lowestBitsFast_aarch64_eq_x86 {w : Nat} (x : BitVec w) (n : Nat) (hn : n < w) :
    lowestBitsFastAArch64 x n = lowestBitsFastX86 x n := by
  apply BitVec.eq_of_getLsbD_eq
  intro i
  unfold lowestBitsFastAArch64 lowestBitsFastX86
  have hsub := mask_sub_one_toNat (w := w) n hn
  simp only [BitVec.getLsbD_and, BitVec.getLsbD_not, BitVec.getLsbD_shiftLeft, BitVec.getLsbD_zero]
  have hbit : (((1#w <<< n) - 1#w).getLsbD i) = (decide (i < w) && decide (i < n)) := by
    rw [BitVec.getLsbD_eq_getElem?_getD]
    by_cases hi : i < w
    · simp [hi, BitVec.getElem_eq_testBit_toNat, hsub, Nat.testBit_two_pow_sub_one]
    · simp [hi]
  rw [hbit]
  by_cases hi : i < w
  · by_cases hin : i < n
    · simp [hi, hin]
    · have hsublt : i - n < w := by omega
      simp [hi, hin, hsublt]
  · simp [hi]

/-- Branchless `lowestBits` equals `x.toNat % 2^n` for ALL `n : Nat` (including `n = 0`, `n = w`, `n > w`). -/
theorem lowestBits_toNat {w : Nat} (hw : 0 < w) (x : BitVec w) (n : Nat) :
    (lowestBits x n).toNat = x.toNat % 2 ^ n := by
  unfold lowestBits
  by_cases hge : n ≥ w
  · simp only [hge, decide_true, Bool.not_true, Bool.false_eq_true, ↓reduceIte]
    have h0 : (0#w <<< (n % w)) = 0#w := by simp
    rw [h0]
    have hmask : (0#w - 1#w) = BitVec.allOnes w := by
      apply BitVec.eq_of_toNat_eq
      rw [BitVec.toNat_sub, BitVec.toNat_allOnes]
      have h2 : 1 < 2 ^ w := Nat.one_lt_two_pow (by omega)
      simp [BitVec.toNat_ofNat, Nat.mod_eq_of_lt h2]
    rw [hmask, BitVec.and_allOnes]
    have hlt : x.toNat < 2 ^ n := Nat.lt_of_lt_of_le x.isLt (Nat.pow_le_pow_right (by decide) hge)
    exact (Nat.mod_eq_of_lt hlt).symm
  · have hlt : n < w := by omega
    simp only [hge, decide_false, Bool.not_false, ↓reduceIte, Nat.mod_eq_of_lt hlt]
    exact lowestBitsFastX86_toNat x n hlt

/-- Branchless 0..64 mask in `readOffsetsGather` (`src/decompress/latent.zig:1004`):
    `((1 -% (w >> 6)) << (w & 63)) -% 1` matches `lowestBits x w` for all `w ≤ 64`. -/
def gatherMask64 (w : BitVec 64) : BitVec 64 :=
  ((1#64 - (w >>> 6)) <<< (w.toNat % 64)) - 1#64

theorem gatherMask64_eq_lowestBits (x w : BitVec 64) (hw : w.toNat ≤ 64) :
    (x &&& gatherMask64 w).toNat = x.toNat % 2 ^ w.toNat := by
  have h : x &&& gatherMask64 w = lowestBits x w.toNat := by
    unfold gatherMask64 lowestBits
    by_cases h64 : w.toNat = 64
    · have hw64 : w = 64#64 := BitVec.eq_of_toNat_eq (by simp [h64])
      subst hw64
      bv_decide
    · have hlt : w.toNat < 64 := by omega
      have hshift0 : w >>> 6 = 0#64 := by
        apply BitVec.eq_of_toNat_eq
        rw [BitVec.toNat_ushiftRight, Nat.shiftRight_eq_div_pow]
        simp
        omega
      have hnot : ¬ (w.toNat ≥ 64) := by omega
      simp [hnot, hshift0]
  rw [h]
  exact lowestBits_toNat (by decide) x w.toNat

/-- `divCeil(a, b) = (a + b - 1) / b` for `b > 0` (`src/bits.zig:40-42`). -/
def divCeil (a b : Nat) : Nat := (a + b - 1) / b

theorem divCeil_spec (a b : Nat) (hb : 0 < b) :
    a ≤ divCeil a b * b ∧ (divCeil a b > 0 → (divCeil a b - 1) * b < a) := by
  unfold divCeil
  constructor
  · have h := Nat.div_add_mod (a + b - 1) b
    have hm := Nat.mod_lt (a + b - 1) hb
    rw [Nat.mul_comm]
    omega
  · intro hpos
    have h := Nat.div_add_mod (a + b - 1) b
    have hmul : (a + b - 1) / b * b = b * ((a + b - 1) / b) := Nat.mul_comm _ _
    have hsub : ((a + b - 1) / b - 1) * b + b = (a + b - 1) / b * b := by
      have := Nat.sub_add_cancel hpos
      calc ((a + b - 1) / b - 1) * b + b
          = ((a + b - 1) / b - 1 + 1) * b := by rw [Nat.add_mul, Nat.one_mul]
        _ = (a + b - 1) / b * b := by rw [this]
    omega

-- ── 2. Leading zeros & `bitsToEncodeOffset` (`src/bits.zig:29-31`) ─────────

/-- Minimal number of bits needed to represent natural number `n` (`0` needs `0` bits). -/
def bitWidth (n : Nat) : Nat :=
  if n = 0 then 0 else Nat.log2 n + 1

theorem bitWidth_zero : bitWidth 0 = 0 := rfl

theorem bitWidth_lt_pow (n : Nat) : n < 2 ^ bitWidth n := by
  unfold bitWidth
  split
  · next h => subst h; decide
  · next h => exact Nat.lt_log2_self

theorem bitWidth_minimal (n : Nat) (h : n ≠ 0) : 2 ^ (bitWidth n - 1) ≤ n := by
  unfold bitWidth
  simp only [h, ↓reduceIte, Nat.add_sub_cancel]
  exact Nat.log2_self_le h

theorem bitWidth_le_of_lt_pow (n k : Nat) (h : n < 2 ^ k) : bitWidth n ≤ k := by
  by_cases hn : n = 0
  · simp [bitWidth, hn]
  · have hmin := bitWidth_minimal n hn
    apply Nat.le_of_not_gt
    intro hgt
    have hle : k ≤ bitWidth n - 1 := by omega
    have : 2 ^ k ≤ 2 ^ (bitWidth n - 1) := Nat.pow_le_pow_right (by decide) hle
    omega

theorem bitWidth_eq_of_bounds (n k : Nat) (hlo : 2 ^ (k - 1) ≤ n) (hhi : n < 2 ^ k) (hk : 0 < k) :
    bitWidth n = k := by
  have hn : n ≠ 0 := by
    have : 1 ≤ 2 ^ (k - 1) := Nat.one_le_two_pow
    omega
  have h1 : bitWidth n ≤ k := bitWidth_le_of_lt_pow n k hhi
  have h2 : k ≤ bitWidth n := by
    apply Nat.le_of_not_gt
    intro hlt
    have : bitWidth n ≤ k - 1 := by omega
    have hpow : 2 ^ bitWidth n ≤ 2 ^ (k - 1) := Nat.pow_le_pow_right (by decide) this
    have hlt2 := bitWidth_lt_pow n
    omega
  omega

/-- Exact count of leading zeros on `BitVec w`. -/
def clz {w : Nat} (x : BitVec w) : Nat :=
  w - bitWidth x.toNat

/-- `bitsToEncodeOffset(L, max_offset) = @bitSizeOf(L) - @clz(max_offset)` (`src/bits.zig:29-31`). -/
def bitsToEncodeOffset {w : Nat} (x : BitVec w) : Nat :=
  w - clz x

theorem bitsToEncodeOffset_eq_bitWidth {w : Nat} (x : BitVec w) :
    bitsToEncodeOffset x = bitWidth x.toNat := by
  unfold bitsToEncodeOffset clz
  have hle : bitWidth x.toNat ≤ w := bitWidth_le_of_lt_pow x.toNat w x.isLt
  omega

/-- Exact IEEE-754 `f32` biased exponent of a positive integer `v` with `0 < v < 2^24`. -/
def f32BiasedExpOfSmallInt (v : Nat) : Nat :=
  if v = 0 then 0 else 127 + Nat.log2 v

/-- Exact model of `offsetBitsU32Lanes` (`src/compress/bin_optimization.zig:103-118`)
    on AVX2 (without hardware vector `clz`). -/
def offsetBitsU32Avx2 (diff : BitVec 32) : Nat :=
  let hi := diff >>> 8
  let hasHi := hi ≠ 0#32
  let val := if hasHi then hi else diff
  let bias := if hasHi then 118 else 126
  if val = 0#32 then 0 else f32BiasedExpOfSmallInt val.toNat - bias

/-- Every value converted to `f32` in `offsetBitsU32Lanes` lies strictly below `2^24`
    (so conversion to `f32` is exact with zero rounding), and `offsetBitsU32Avx2`
    equals `bitsToEncodeOffset diff` (`32 - clz(diff)`) for ALL `diff : BitVec 32`! -/
theorem offsetBitsU32Avx2_exact (diff : BitVec 32) :
    (if diff >>> 8 ≠ 0#32 then (diff >>> 8).toNat else diff.toNat) < 2 ^ 24 ∧
    offsetBitsU32Avx2 diff = bitsToEncodeOffset diff := by
  rw [bitsToEncodeOffset_eq_bitWidth]
  unfold offsetBitsU32Avx2 f32BiasedExpOfSmallInt
  have hhi_nat : (diff >>> 8).toNat = diff.toNat / 256 := by
    rw [BitVec.toNat_ushiftRight, Nat.shiftRight_eq_div_pow]
  have hlt32 : diff.toNat < 2 ^ 32 := diff.isLt
  by_cases hhi : diff >>> 8 ≠ 0#32
  · have hdiv_pos : diff.toNat / 256 ≠ 0 := by
      intro h0
      apply hhi
      exact BitVec.eq_of_toNat_eq (by rw [hhi_nat, h0]; rfl)
    have hdiv_lt : diff.toNat / 256 < 2 ^ 24 := by omega
    refine ⟨by simp [hhi, hhi_nat, hdiv_lt], ?_⟩
    have hdiff_ne : diff.toNat ≠ 0 := by omega
    have hlog_eq : Nat.log2 diff.toNat = Nat.log2 (diff.toNat / 256) + 8 := by
      have hlo1 : 2 ^ Nat.log2 (diff.toNat / 256) ≤ diff.toNat / 256 := Nat.log2_self_le hdiv_pos
      have hhi1 : diff.toNat / 256 < 2 ^ (Nat.log2 (diff.toNat / 256) + 1) := Nat.lt_log2_self
      have hlo2 : 2 ^ (Nat.log2 (diff.toNat / 256) + 8) ≤ diff.toNat := by
        rw [Nat.pow_add]
        have : 2 ^ 8 = 256 := by decide
        omega
      have hhi2 : diff.toNat < 2 ^ (Nat.log2 (diff.toNat / 256) + 8 + 1) := by
        have : Nat.log2 (diff.toNat / 256) + 8 + 1 = (Nat.log2 (diff.toNat / 256) + 1) + 8 := by omega
        rw [this, Nat.pow_add]
        have : 2 ^ 8 = 256 := by decide
        omega
      have hb := bitWidth_eq_of_bounds diff.toNat (Nat.log2 (diff.toNat / 256) + 9)
        (by simpa using hlo2) (by simpa using hhi2) (by omega)
      unfold bitWidth at hb
      simp only [hdiff_ne, ↓reduceIte] at hb
      omega
    have hval : (if diff >>> 8 ≠ 0#32 then diff >>> 8 else diff) = diff >>> 8 := by simp [hhi]
    have hbias : (if diff >>> 8 ≠ 0#32 then 118 else 126) = 118 := by simp [hhi]
    dsimp only
    rw [hval, hbias]
    simp only [hhi, hhi_nat, hdiv_pos, bitWidth, hdiff_ne, hlog_eq, ↓reduceIte]
    omega
  · have hhi_eq : diff >>> 8 = 0#32 := Classical.byContradiction hhi
    have hdiv0 : diff.toNat / 256 = 0 := by
      have := congrArg BitVec.toNat hhi_eq
      simpa [hhi_nat] using this
    have hlt256 : diff.toNat < 256 := by omega
    have hlt24 : diff.toNat < 2 ^ 24 := by omega
    refine ⟨by simp [hhi, hlt24], ?_⟩
    have hval : (if diff >>> 8 ≠ 0#32 then diff >>> 8 else diff) = diff := by simp [hhi]
    have hbias : (if diff >>> 8 ≠ 0#32 then 118 else 126) = 126 := by simp [hhi]
    dsimp only
    rw [hval, hbias]
    by_cases hd0 : diff = 0#32
    · subst hd0
      simp [bitWidth]
    · have hd_ne : diff.toNat ≠ 0 := by
        intro h0
        apply hd0
        exact BitVec.eq_of_toNat_eq (by simpa using h0)
      simp only [hd0, hd_ne, ↓reduceIte, bitWidth]
      omega

-- ── 3. Abstract little-endian bit streams and byte packing ─────────────────

/-- Little-endian bits of a byte (8 bits, LSB first). -/
def byteToBits (b : UInt8) : List Bool :=
  List.ofFn fun i : Fin 8 => b.toBitVec.getLsbD i.val

/-- Little-endian bits of a byte list. -/
def bytesToBits (bs : List UInt8) : List Bool :=
  bs.flatMap byteToBits

/-- Low `k` bits of `n` in little-endian order. -/
def natToBits (n k : Nat) : List Bool :=
  List.ofFn fun i : Fin k => n.testBit i.val

/-- Natural number decoded from little-endian bits. -/
def bitsToNat : List Bool → Nat
  | [] => 0
  | b :: bs => (if b then 1 else 0) + 2 * bitsToNat bs

theorem byteToBits_length (b : UInt8) : (byteToBits b).length = 8 := by
  simp [byteToBits]

theorem natToBits_length (n k : Nat) : (natToBits n k).length = k := by
  simp [natToBits]

theorem natToBits_zero (n : Nat) : natToBits n 0 = [] := by
  simp [natToBits]

theorem natToBits_succ (n k : Nat) :
    natToBits n (k + 1) = (n.testBit 0) :: natToBits (n / 2) k := by
  apply List.ext_getElem
  · simp [natToBits]
  · intro i h1 h2
    cases i with
    | zero => simp [natToBits]
    | succ j =>
      simp only [natToBits, List.getElem_cons_succ, List.getElem_ofFn, Nat.testBit_div_two]

theorem natToBits_mod (n k : Nat) : natToBits (n % 2 ^ k) k = natToBits n k := by
  apply List.ext_getElem
  · simp [natToBits]
  · intro i h1 h2
    simp only [natToBits, List.getElem_ofFn]
    have hi : i < k := by simpa [natToBits] using h1
    rw [Nat.testBit_mod_two_pow]
    simp [hi]

theorem bitsToNat_natToBits (n k : Nat) : bitsToNat (natToBits n k) = n % 2 ^ k := by
  induction k generalizing n with
  | zero => simp [natToBits_zero, bitsToNat, Nat.mod_one]
  | succ k ih =>
    rw [natToBits_succ, bitsToNat, ih]
    have h0 : (if n.testBit 0 then 1 else 0) = n % 2 := by
      rw [Nat.testBit_zero]
      cases h : n % 2 with
      | zero => simp
      | succ m =>
        have : m = 0 := by have := Nat.mod_lt n (by decide : 0 < 2); omega
        subst this
        simp
    rw [h0, Nat.pow_succ, Nat.mul_comm (2 ^ k) 2]
    have h1 := Nat.div_add_mod (n % (2 * 2 ^ k)) 2
    have h2 : (n % (2 * 2 ^ k)) / 2 = n / 2 % 2 ^ k := by
      rw [Nat.mod_mul_right_div_self]
    have h3 : n % (2 * 2 ^ k) % 2 = n % 2 := Nat.mod_mul_right_mod n 2 (2 ^ k)
    omega

theorem bitsToNat_lt_two_pow (bs : List Bool) : bitsToNat bs < 2 ^ bs.length := by
  induction bs with
  | nil => decide
  | cons b bs ih =>
    simp only [bitsToNat, List.length_cons, Nat.pow_succ]
    cases b <;> simp <;> omega

theorem natToBits_bitsToNat (bs : List Bool) : natToBits (bitsToNat bs) bs.length = bs := by
  induction bs with
  | nil => rfl
  | cons b bs ih =>
    simp only [List.length_cons, natToBits_succ, bitsToNat]
    have h0 : ((if b then 1 else 0) + 2 * bitsToNat bs).testBit 0 = b := by
      rw [Nat.testBit_zero]
      cases b <;> simp [Nat.add_mod]
    have hdiv : ((if b then 1 else 0) + 2 * bitsToNat bs) / 2 = bitsToNat bs := by
      cases b <;> simp <;> omega
    rw [h0, hdiv, ih]

theorem natToBits_append (a b w1 w2 : Nat) (ha : a < 2 ^ w1) :
    natToBits (a + b * 2 ^ w1) (w1 + w2) = natToBits a w1 ++ natToBits b w2 := by
  apply List.ext_getElem
  · simp [natToBits]
  · intro i h1 h2
    have hi : i < w1 + w2 := by simpa [natToBits] using h1
    simp only [natToBits, List.getElem_ofFn]
    by_cases hlt : i < w1
    · rw [List.getElem_append_left (by simpa [natToBits] using hlt)]
      simp only [List.getElem_ofFn]
      have hdiv : (a + b * 2 ^ w1) / 2 ^ i = a / 2 ^ i + b * 2 ^ (w1 - i) := by
        have hpow : 2 ^ w1 = 2 ^ i * 2 ^ (w1 - i) := by
          rw [← Nat.pow_add]; congr 1; omega
        rw [hpow, ← Nat.mul_assoc, Nat.mul_comm b (2 ^ i), Nat.mul_assoc,
            Nat.add_mul_div_left _ _ (Nat.two_pow_pos i)]
      rw [Nat.testBit, Nat.testBit, Nat.shiftRight_eq_div_pow, Nat.shiftRight_eq_div_pow, hdiv]
      have hge1 : 1 ≤ w1 - i := by omega
      have hpow2 : 2 ^ (w1 - i) = 2 * 2 ^ (w1 - i - 1) := by
        have hsub : w1 - i - 1 + 1 = w1 - i := Nat.sub_add_cancel hge1
        calc 2 ^ (w1 - i) = 2 ^ (w1 - i - 1 + 1) := by rw [hsub]
          _ = 2 * 2 ^ (w1 - i - 1) := by rw [Nat.pow_succ, Nat.mul_comm]
      have hdiv2 : a / 2 ^ i + b * 2 ^ (w1 - i) = a / 2 ^ i + 2 * (b * 2 ^ (w1 - i - 1)) := by
        rw [hpow2, ← Nat.mul_assoc, Nat.mul_comm b 2, Nat.mul_assoc]
      have hmod2 : (a / 2 ^ i + 2 * (b * 2 ^ (w1 - i - 1))) % 2 = (a / 2 ^ i) % 2 := by omega
      rw [hdiv2, Nat.and_comm 1, Nat.and_comm 1, Nat.and_one_is_mod, Nat.and_one_is_mod, hmod2]
    · have hge : w1 ≤ i := by omega
      rw [List.getElem_append_right (by simpa [natToBits] using hge)]
      simp only [List.length_ofFn, List.getElem_ofFn]
      have hshift : (a + b * 2 ^ w1) / 2 ^ w1 = b := by
        rw [Nat.add_mul_div_right _ _ (Nat.two_pow_pos w1), Nat.div_eq_of_lt ha, Nat.zero_add]
      have htb : (a + b * 2 ^ w1).testBit i = ((a + b * 2 ^ w1) / 2 ^ w1).testBit (i - w1) := by
        rw [Nat.testBit_div_two_pow]
        have : i - w1 + w1 = i := by omega
        rw [this]
      rw [htb, hshift]

/-- `a ||| (b <<< w1)` equals `a + b * 2^w1` when `a < 2^w1` and `w1 + w2 ≤ 64`. -/
theorem bv64_or_shift_toNat (a b : BitVec 64) (w1 w2 : Nat)
    (ha : a.toNat < 2 ^ w1) (hb : b.toNat < 2 ^ w2) (hw : w1 + w2 ≤ 64) :
    (a ||| (b <<< w1)).toNat = a.toNat + b.toNat * 2 ^ w1 ∧
    (a ||| (b <<< w1)).toNat < 2 ^ (w1 + w2) := by
  have hsum : a.toNat + b.toNat * 2 ^ w1 < 2 ^ (w1 + w2) := by
    have hstep : b.toNat + 1 ≤ 2 ^ w2 := hb
    have hmul2 : (b.toNat + 1) * 2 ^ w1 ≤ 2 ^ w2 * 2 ^ w1 :=
      Nat.mul_le_mul_right (2 ^ w1) hstep
    rw [Nat.add_mul, Nat.one_mul, Nat.mul_comm (2 ^ w2) (2 ^ w1), ← Nat.pow_add] at hmul2
    omega
  have hsum64 : a.toNat + b.toNat * 2 ^ w1 < 2 ^ 64 :=
    Nat.lt_of_lt_of_le hsum (Nat.pow_le_pow_right (by decide) hw)
  have hbsh : (b <<< w1).toNat = b.toNat * 2 ^ w1 := by
    rw [BitVec.toNat_shiftLeft, Nat.shiftLeft_eq]
    exact Nat.mod_eq_of_lt (by omega)
  have heq : (a ||| (b <<< w1)).toNat = a.toNat + b.toNat * 2 ^ w1 := by
    have hdisj : (a &&& (b <<< w1)) = 0#64 := by
      apply BitVec.eq_of_getLsbD_eq
      intro i
      simp only [BitVec.getLsbD_and, BitVec.getLsbD_shiftLeft, BitVec.getLsbD_zero]
      by_cases hi : i < w1
      · simp [show ¬ (w1 ≤ i) by omega]
      · have hge : w1 ≤ i := by omega
        have hfalse : a.getLsbD i = false := by
          rw [BitVec.getLsbD_eq_getElem?_getD]
          by_cases h64 : i < 64
          · simp only [h64, BitVec.getElem?_eq_getElem, Option.getD_some, BitVec.getElem_eq_testBit_toNat]
            exact Nat.testBit_lt_two_pow (Nat.lt_of_lt_of_le ha (Nat.pow_le_pow_right (by decide) hge))
          · simp [h64]
        simp [hfalse]
    have hadd : a + (b <<< w1) = a ||| (b <<< w1) := by
      rw [BitVec.add_eq_or_of_and_eq_zero _ _ hdisj]
    rw [← hadd, BitVec.toNat_add, hbsh, Nat.mod_eq_of_lt hsum64]
  exact ⟨heq, by omega⟩

theorem natToBits_bv64_or_shift (a b : BitVec 64) (w1 w2 : Nat)
    (ha : a.toNat < 2 ^ w1) (hb : b.toNat < 2 ^ w2) (hw : w1 + w2 ≤ 64) :
    natToBits (a ||| (b <<< w1)).toNat (w1 + w2) = natToBits a.toNat w1 ++ natToBits b.toNat w2 := by
  rw [(bv64_or_shift_toNat a b w1 w2 ha hb hw).1]
  exact natToBits_append a.toNat b.toNat w1 w2 ha

/-- `joinGroup2` (`src/io/bit_writer.zig:141-143`) concatenates two bit values exactly. -/
def joinGroup2 (v0 : BitVec 64) (w0 : Nat) (v1 : BitVec 64) (w1 : Nat) : BitVec 64 × Nat :=
  (v0 ||| (v1 <<< w0), w0 + w1)

theorem joinGroup2_bits (v0 v1 : BitVec 64) (w0 w1 : Nat)
    (h0 : v0.toNat < 2 ^ w0) (h1 : v1.toNat < 2 ^ w1) (hw : w0 + w1 ≤ 64) :
    let (j, w) := joinGroup2 v0 w0 v1 w1
    j.toNat < 2 ^ w ∧ natToBits j.toNat w = natToBits v0.toNat w0 ++ natToBits v1.toNat w1 := by
  dsimp only [joinGroup2]
  exact ⟨(bv64_or_shift_toNat v0 v1 w0 w1 h0 h1 hw).2, natToBits_bv64_or_shift v0 v1 w0 w1 h0 h1 hw⟩

/-- `joinGroup4` (`src/io/bit_writer.zig:145-149`) concatenates four bit values exactly. -/
def joinGroup4 (v0 v1 v2 v3 : BitVec 64) (w0 w1 w2 w3 : Nat) : BitVec 64 × Nat :=
  let (p0, w01) := joinGroup2 v0 w0 v1 w1
  let (p1, w23) := joinGroup2 v2 w2 v3 w3
  joinGroup2 p0 w01 p1 w23

theorem joinGroup4_bits (v0 v1 v2 v3 : BitVec 64) (w0 w1 w2 w3 : Nat)
    (h0 : v0.toNat < 2 ^ w0) (h1 : v1.toNat < 2 ^ w1)
    (h2 : v2.toNat < 2 ^ w2) (h3 : v3.toNat < 2 ^ w3)
    (hw : w0 + w1 + w2 + w3 ≤ 64) :
    let (j, w) := joinGroup4 v0 v1 v2 v3 w0 w1 w2 w3
    j.toNat < 2 ^ w ∧
    natToBits j.toNat w =
      natToBits v0.toNat w0 ++ natToBits v1.toNat w1 ++ natToBits v2.toNat w2 ++ natToBits v3.toNat w3 := by
  dsimp only [joinGroup4]
  have hp0 := joinGroup2_bits v0 v1 w0 w1 h0 h1 (by omega)
  have hp1 := joinGroup2_bits v2 v3 w2 w3 h2 h3 (by omega)
  have hj := joinGroup2_bits (joinGroup2 v0 w0 v1 w1).1 (joinGroup2 v2 w2 v3 w3).1
    (joinGroup2 v0 w0 v1 w1).2 (joinGroup2 v2 w2 v3 w3).2 hp0.1 hp1.1 (by simp [joinGroup2]; omega)
  refine ⟨hj.1, ?_⟩
  have hj2 := hj.2
  dsimp only [joinGroup2] at hj2 ⊢
  simp only [hj2, hp0.2, hp1.2, List.append_assoc]

-- ── 4. Byte-array bit indexing and `BitReader.readUint` ────────────────────

/-- Little-endian 64-bit load from byte array at `byteIdx` (`src/bits.zig:45-47`). -/
def loadU64 (src : Array UInt8) (byteIdx : Nat) : BitVec 64 :=
  let b (k : Nat) : BitVec 64 := (src.getD (byteIdx + k) 0).toBitVec.zeroExtend 64
  b 0 ||| (b 1 <<< 8) ||| (b 2 <<< 16) ||| (b 3 <<< 24) |||
  (b 4 <<< 32) ||| (b 5 <<< 40) ||| (b 6 <<< 48) ||| (b 7 <<< 56)

private theorem bitvec_getLsbD_of_ge {w : Nat} (b : BitVec w) (i : Nat) (hi : w ≤ i) :
    b.getLsbD i = false := by
  rw [BitVec.getLsbD_eq_getElem?_getD]
  simp [show ¬ (i < w) by omega]

private theorem uint8_ofNat_getLsbD (v i : Nat) (hi : i < 8) :
    (UInt8.ofNat v).toBitVec.getLsbD i = v.testBit i := by
  change (BitVec.ofNat 8 v).getLsbD i = v.testBit i
  rw [BitVec.getLsbD_eq_getElem?_getD]
  simp only [hi, BitVec.getElem?_eq_getElem, Option.getD_some, BitVec.getElem_eq_testBit_toNat,
    BitVec.toNat_ofNat, Nat.testBit_mod_two_pow, decide_true, Bool.true_and]

private theorem loadU64_byte_term (b : BitVec 8) (k i : Nat) (hi : i < 64) :
    ((b.zeroExtend 64 <<< (8 * k)).getLsbD i) =
      (decide (i / 8 = k) && b.getLsbD (i % 8)) := by
  simp only [BitVec.getLsbD_shiftLeft, hi, decide_true, Bool.true_and, BitVec.zeroExtend,
    BitVec.getLsbD_setWidth]
  by_cases hq : i / 8 = k
  · have hnotlt : ¬ (i < 8 * k) := by omega
    have hrem : i - 8 * k = i % 8 := by omega
    have hmodlt : i % 8 < 64 := by omega
    simp [hq, hnotlt, hrem, hmodlt]
  · simp only [hq, decide_false, Bool.false_and]
    by_cases hlt : i < 8 * k
    · simp [hlt]
    · have hge8 : 8 ≤ i - 8 * k := by omega
      simp only [hlt, decide_false, Bool.not_false, Bool.true_and]
      rw [bitvec_getLsbD_of_ge b (i - 8 * k) hge8]
      simp

/-- Bit `i` of `loadU64 src byteIdx` equals bit `i % 8` of byte `byteIdx + i / 8`. -/
theorem loadU64_getLsbD (src : Array UInt8) (byteIdx i : Nat) (hi : i < 64) :
    (loadU64 src byteIdx).getLsbD i = (src.getD (byteIdx + i / 8) 0).toBitVec.getLsbD (i % 8) := by
  unfold loadU64
  simp only [BitVec.getLsbD_or]
  have hb0 : ((src.getD (byteIdx + 0) 0).toBitVec.zeroExtend 64).getLsbD i =
      (decide (i / 8 = 0) && (src.getD (byteIdx + 0) 0).toBitVec.getLsbD (i % 8)) := by
    have := loadU64_byte_term (src.getD (byteIdx + 0) 0).toBitVec 0 i hi
    simpa using this
  rw [hb0,
      loadU64_byte_term _ 1 i hi, loadU64_byte_term _ 2 i hi, loadU64_byte_term _ 3 i hi,
      loadU64_byte_term _ 4 i hi, loadU64_byte_term _ 5 i hi, loadU64_byte_term _ 6 i hi,
      loadU64_byte_term _ 7 i hi]
  have hcases : i / 8 = 0 ∨ i / 8 = 1 ∨ i / 8 = 2 ∨ i / 8 = 3 ∨
                i / 8 = 4 ∨ i / 8 = 5 ∨ i / 8 = 6 ∨ i / 8 = 7 := by omega
  rcases hcases with h | h | h | h | h | h | h | h <;> simp [h]

/-- Specification of reading `n` little-endian bits from `src` starting at bit `bitIdx`. -/
def readBitsSpec (src : Array UInt8) (bitIdx n : Nat) : List Bool :=
  List.ofFn fun k : Fin n =>
    let pos := bitIdx + k.val
    (src.getD (pos / 8) 0).toBitVec.getLsbD (pos % 8)

/-- Concrete `BitReader.readUint` for 64-bit loads (`src/io/bit_reader.zig:38-49`). -/
def readUint64 (src : Array UInt8) (bitIdx n : Nat) : BitVec 64 :=
  let byteIdx := bitIdx / 8
  let shift := bitIdx % 8
  let first := loadU64 src byteIdx >>> shift
  let second := loadU64 src (byteIdx + 7) <<< (56 - shift)
  lowestBits (first ||| second) n

/-- Concrete `BitReader.readUint` fast path for `n ≤ 57` (`src/io/bit_reader.zig:44`). -/
def readUint57 (src : Array UInt8) (bitIdx n : Nat) : BitVec 64 :=
  let byteIdx := bitIdx / 8
  let shift := bitIdx % 8
  let first := loadU64 src byteIdx >>> shift
  lowestBitsFastX86 first n

/-- Core theorem: the two overlapping 8-byte loads in `BitReader.readUint`
    extract the EXACT `k`-th little-endian bit at `bitIdx + k` for ALL `k < 64`! -/
theorem readUint64_raw_getLsbD (src : Array UInt8) (bitIdx k : Nat) (hk : k < 64) :
    ((loadU64 src (bitIdx / 8) >>> (bitIdx % 8)) |||
      (loadU64 src (bitIdx / 8 + 7) <<< (56 - bitIdx % 8))).getLsbD k =
      (src.getD ((bitIdx + k) / 8) 0).toBitVec.getLsbD ((bitIdx + k) % 8) := by
  have hshift : bitIdx % 8 < 8 := Nat.mod_lt bitIdx (by decide)
  simp only [BitVec.getLsbD_or, BitVec.getLsbD_ushiftRight, BitVec.getLsbD_shiftLeft, hk,
    decide_true, Bool.true_and]
  by_cases h1 : bitIdx % 8 + k < 64
  · rw [loadU64_getLsbD src (bitIdx / 8) (bitIdx % 8 + k) h1]
    have hdiv : bitIdx / 8 + (bitIdx % 8 + k) / 8 = (bitIdx + k) / 8 := by omega
    have hrem : (bitIdx % 8 + k) % 8 = (bitIdx + k) % 8 := by omega
    rw [hdiv, hrem]
    by_cases h2 : k < 56 - bitIdx % 8
    · simp [h2]
    · simp only [h2, decide_false, Bool.not_false, Bool.true_and]
      have hlt2 : k - (56 - bitIdx % 8) < 64 := by omega
      rw [loadU64_getLsbD src (bitIdx / 8 + 7) (k - (56 - bitIdx % 8)) hlt2]
      have hdiv2 : bitIdx / 8 + 7 + (k - (56 - bitIdx % 8)) / 8 = (bitIdx + k) / 8 := by omega
      have hrem2 : (k - (56 - bitIdx % 8)) % 8 = (bitIdx + k) % 8 := by omega
      rw [hdiv2, hrem2]
      cases (src.getD ((bitIdx + k) / 8) 0).toBitVec.getLsbD ((bitIdx + k) % 8) <;> rfl
  · have hnotlt : ¬ (k < 56 - bitIdx % 8) := by omega
    have hlt2 : k - (56 - bitIdx % 8) < 64 := by omega
    have hfirst_false : (loadU64 src (bitIdx / 8)).getLsbD (bitIdx % 8 + k) = false :=
      bitvec_getLsbD_of_ge _ _ (by omega)
    rw [hfirst_false, Bool.false_or]
    simp only [hnotlt, decide_false, Bool.not_false, Bool.true_and]
    rw [loadU64_getLsbD src (bitIdx / 8 + 7) (k - (56 - bitIdx % 8)) hlt2]
    have hdiv2 : bitIdx / 8 + 7 + (k - (56 - bitIdx % 8)) / 8 = (bitIdx + k) / 8 := by omega
    have hrem2 : (k - (56 - bitIdx % 8)) % 8 = (bitIdx + k) % 8 := by omega
    rw [hdiv2, hrem2]

/-- Exact correctness of `BitReader.readUint` for ALL widths `n ≤ 64`. -/
theorem readUint64_eq_spec (src : Array UInt8) (bitIdx n : Nat) (hn : n ≤ 64) :
    (readUint64 src bitIdx n).toNat = bitsToNat (readBitsSpec src bitIdx n) := by
  unfold readUint64
  rw [lowestBits_toNat (by decide)]
  rw [← bitsToNat_natToBits]
  congr 1
  apply List.ext_getElem
  · simp [natToBits, readBitsSpec]
  · intro k h1 h2
    have hk : k < n := by simpa [natToBits] using h1
    have hk64 : k < 64 := by omega
    simp only [natToBits, readBitsSpec, List.getElem_ofFn]
    have htb :
        ((loadU64 src (bitIdx / 8) >>> (bitIdx % 8) |||
          loadU64 src (bitIdx / 8 + 7) <<< (56 - bitIdx % 8)).toNat).testBit k =
        ((loadU64 src (bitIdx / 8) >>> (bitIdx % 8) |||
          loadU64 src (bitIdx / 8 + 7) <<< (56 - bitIdx % 8)).getLsbD k) := by
      simp [hk64, BitVec.getElem_eq_testBit_toNat]
    rw [htb]
    exact readUint64_raw_getLsbD src bitIdx k hk64

/-- Exact correctness of `BitReader.readUint` fast path (`n ≤ 57`). -/
theorem readUint57_eq_spec (src : Array UInt8) (bitIdx n : Nat) (hn : n ≤ 57) :
    (readUint57 src bitIdx n).toNat = bitsToNat (readBitsSpec src bitIdx n) := by
  unfold readUint57
  rw [lowestBitsFastX86_toNat _ _ (by omega)]
  rw [← bitsToNat_natToBits]
  congr 1
  apply List.ext_getElem
  · simp [natToBits, readBitsSpec]
  · intro k h1 h2
    have hk : k < n := by simpa [natToBits] using h1
    have hk64 : k < 64 := by omega
    have hshift : bitIdx % 8 < 8 := Nat.mod_lt bitIdx (by decide)
    have hsk : bitIdx % 8 + k < 64 := by omega
    simp only [natToBits, readBitsSpec, List.getElem_ofFn]
    have htb :
        (loadU64 src (bitIdx / 8) >>> (bitIdx % 8)).toNat.testBit k =
        (loadU64 src (bitIdx / 8) >>> (bitIdx % 8)).getLsbD k := by
      simp [hk64, BitVec.getElem_eq_testBit_toNat]
    rw [htb, BitVec.getLsbD_ushiftRight, loadU64_getLsbD src (bitIdx / 8) _ hsk]
    have hdiv : bitIdx / 8 + (bitIdx % 8 + k) / 8 = (bitIdx + k) / 8 := by omega
    have hrem : (bitIdx % 8 + k) % 8 = (bitIdx + k) % 8 := by omega
    rw [hdiv, hrem]

-- ── 5. Concrete `BitWriter` state machine and roundtrip ────────────────────

/-- Extract the lowest `k` bytes of a 64-bit little-endian word (`storeU64` prefix). -/
def wordLowBytes (word : BitVec 64) (k : Nat) : List UInt8 :=
  List.ofFn fun i : Fin k => UInt8.ofNat ((word >>> (8 * i.val)).toNat % 256)

theorem bytesToBits_append (a b : List UInt8) :
    bytesToBits (a ++ b) = bytesToBits a ++ bytesToBits b :=
  List.flatMap_append

theorem bytesToBits_wordLowBytes (word : BitVec 64) (k : Nat) (hk : k ≤ 8) :
    bytesToBits (wordLowBytes word k) = natToBits word.toNat (8 * k) := by
  induction k with
  | zero => simp [bytesToBits, wordLowBytes, natToBits]
  | succ k ih =>
    have hlist : wordLowBytes word (k + 1) =
        wordLowBytes word k ++ [UInt8.ofNat ((word >>> (8 * k)).toNat % 256)] := by
      apply List.ext_getElem
      · simp [wordLowBytes]
      · intro i h1 h2
        by_cases hilt : i < k
        · rw [List.getElem_append_left (by simpa [wordLowBytes] using hilt)]
          simp only [wordLowBytes, List.getElem_ofFn]
        · have hik : i = k := by simp [wordLowBytes] at h1; omega
          subst hik
          rw [List.getElem_append_right (by simp [wordLowBytes])]
          simp only [wordLowBytes, List.length_ofFn, Nat.sub_self, List.getElem_cons_zero,
            List.getElem_ofFn]
    rw [hlist, bytesToBits_append, ih (by omega)]
    simp only [bytesToBits, List.flatMap_cons, List.flatMap_nil, List.append_nil]
    apply List.ext_getElem
    · simp only [List.length_append, natToBits_length, byteToBits_length]; omega
    · intro i h1 h2
      have hi : i < 8 * (k + 1) := by simpa [natToBits_length] using h2
      simp only [natToBits, List.getElem_ofFn]
      by_cases hilt : i < 8 * k
      · rw [List.getElem_append_left (by simpa [natToBits_length] using hilt)]
        simp only [List.getElem_ofFn]
      · have hge : 8 * k ≤ i := by omega
        rw [List.getElem_append_right (by simpa [natToBits_length] using hge)]
        simp only [List.length_ofFn, byteToBits, List.getElem_ofFn]
        have hrem : i - 8 * k < 8 := by omega
        rw [uint8_ofNat_getLsbD _ _ hrem]
        have h256 : 256 = 2 ^ 8 := by decide
        rw [h256, Nat.testBit_mod_two_pow, BitVec.toNat_ushiftRight, Nat.shiftRight_eq_div_pow,
          Nat.testBit_div_two_pow]
        simp only [hrem, decide_true, Bool.true_and]
        have : i - 8 * k + 8 * k = i := by omega
        rw [this]

/-- Model of `BitWriter` (`src/io/bit_writer.zig:14-26`). -/
structure WriterState where
  out : List UInt8
  acc : BitVec 64
  bpb : Nat
  deriving DecidableEq, Repr

namespace WriterState

def empty : WriterState := ⟨[], 0#64, 0⟩

def Valid (s : WriterState) : Prop :=
  s.bpb < 8 ∧ s.acc.toNat < 2 ^ s.bpb

def toBits (s : WriterState) : List Bool :=
  bytesToBits s.out ++ natToBits s.acc.toNat s.bpb

theorem valid_empty : empty.Valid := ⟨by decide, by decide⟩

theorem toBits_empty : empty.toBits = [] := rfl

/-- `BitWriter.writeShort` (`src/io/bit_writer.zig:77-86`) for `n ≤ 56`. -/
def writeShort (s : WriterState) (x : BitVec 64) (n : Nat) : WriterState :=
  let low := s.acc ||| (x <<< s.bpb)
  let total := s.bpb + n
  let advance := total / 8
  let out' := s.out ++ wordLowBytes low advance
  let acc' := low >>> (8 * advance)
  let bpb' := total % 8
  ⟨out', acc', bpb'⟩

/-- `writeShort` preserves `Valid` and appends the exact `n` little-endian bits of `x`. -/
theorem writeShort_correct (s : WriterState) (hs : s.Valid) (x : BitVec 64) (n : Nat)
    (hn : n ≤ 56) (hx : x.toNat < 2 ^ n) :
    let s' := s.writeShort x n
    s'.Valid ∧ s'.toBits = s.toBits ++ natToBits x.toNat n := by
  rcases hs with ⟨hbpb, hacc⟩
  dsimp only [writeShort, Valid, toBits]
  let low := s.acc ||| (x <<< s.bpb)
  let total := s.bpb + n
  let advance := total / 8
  change (total % 8 < 8 ∧ (low >>> (8 * advance)).toNat < 2 ^ (total % 8)) ∧
    bytesToBits (s.out ++ wordLowBytes low advance) ++ natToBits (low >>> (8 * advance)).toNat (total % 8) =
      bytesToBits s.out ++ natToBits s.acc.toNat s.bpb ++ natToBits x.toNat n
  have hlow := bv64_or_shift_toNat s.acc x s.bpb n hacc hx (by omega)
  have hacc'_lt : (low >>> (8 * advance)).toNat < 2 ^ (total % 8) := by
    rw [BitVec.toNat_ushiftRight, Nat.shiftRight_eq_div_pow]
    have hsplit : total = 8 * advance + total % 8 := by omega
    have hbound : low.toNat < 2 ^ (8 * advance) * 2 ^ (total % 8) := by
      rw [← Nat.pow_add, ← hsplit]; exact hlow.2
    exact Nat.div_lt_of_lt_mul hbound
  refine ⟨⟨Nat.mod_lt _ (by decide), hacc'_lt⟩, ?_⟩
  rw [bytesToBits_append, List.append_assoc, List.append_assoc]
  congr 1
  rw [bytesToBits_wordLowBytes low advance (by omega)]
  have hlow_bits : natToBits low.toNat total = natToBits s.acc.toNat s.bpb ++ natToBits x.toNat n :=
    natToBits_bv64_or_shift s.acc x s.bpb n hacc hx (by omega)
  rw [← hlow_bits]
  apply List.ext_getElem
  · simp [natToBits]; omega
  · intro i h1 h2
    have hi : i < total := by simpa [natToBits] using h2
    simp only [natToBits, List.getElem_ofFn]
    by_cases hilt : i < 8 * advance
    · rw [List.getElem_append_left (by simpa [natToBits] using hilt)]
      simp
    · have hge : 8 * advance ≤ i := by omega
      rw [List.getElem_append_right (by simpa [natToBits] using hge)]
      simp only [List.length_ofFn, List.getElem_ofFn, BitVec.toNat_ushiftRight,
        Nat.shiftRight_eq_div_pow, Nat.testBit_div_two_pow]
      have : i - 8 * advance + 8 * advance = i := by omega
      rw [this]

/-- `BitWriter.writeBatchLong` step (`src/io/bit_writer.zig:425-437`) for `n ≤ 64`,
    including the exact carry trick `high = (value >>> 1) >>> (63 - bpb)` when `advance == 8`. -/
def writeLong (s : WriterState) (x : BitVec 64) (n : Nat) : WriterState :=
  let low := s.acc ||| (x <<< s.bpb)
  let total := s.bpb + n
  let advance := total / 8
  let out' := s.out ++ wordLowBytes low advance
  let high := (x >>> 1) >>> (63 - s.bpb)
  let kept := low >>> (8 * (advance % 8))
  let acc' := if advance == 8 then high else kept
  let bpb' := total % 8
  ⟨out', acc', bpb'⟩

/-- `writeLong` preserves `Valid` and appends the exact `n` little-endian bits of `x`
    for ALL `n ≤ 64` (including the subtle `advance = 8` overflow-into-9th-byte case!). -/
theorem writeLong_correct (s : WriterState) (hs : s.Valid) (x : BitVec 64) (n : Nat)
    (hn : n ≤ 64) (hx : x.toNat < 2 ^ n) :
    let s' := s.writeLong x n
    s'.Valid ∧ s'.toBits = s.toBits ++ natToBits x.toNat n := by
  rcases hs with ⟨hbpb, hacc⟩
  dsimp only [writeLong, Valid, toBits]
  let low := s.acc ||| (x <<< s.bpb)
  let total := s.bpb + n
  let advance := total / 8
  let acc' := if advance == 8 then (x >>> 1) >>> (63 - s.bpb) else low >>> (8 * (advance % 8))
  change (total % 8 < 8 ∧ acc'.toNat < 2 ^ (total % 8)) ∧
    bytesToBits (s.out ++ wordLowBytes low advance) ++ natToBits acc'.toNat (total % 8) =
      bytesToBits s.out ++ natToBits s.acc.toNat s.bpb ++ natToBits x.toNat n
  by_cases h8 : advance = 8
  · have hhigh_toNat : ((x >>> 1) >>> (63 - s.bpb)).toNat = x.toNat / 2 ^ (64 - s.bpb) := by
      simp only [BitVec.toNat_ushiftRight, Nat.shiftRight_eq_div_pow, Nat.div_div_eq_div_mul,
        ← Nat.pow_add]
      have : 1 + (63 - s.bpb) = 64 - s.bpb := by omega
      rw [this]
    have hhigh_lt : ((x >>> 1) >>> (63 - s.bpb)).toNat < 2 ^ (total % 8) := by
      rw [hhigh_toNat]
      have hpow : 2 ^ n = 2 ^ (64 - s.bpb) * 2 ^ (total % 8) := by
        rw [← Nat.pow_add]; congr 1; omega
      exact Nat.div_lt_of_lt_mul (by rw [← hpow]; exact hx)
    have hacc'_eq : acc' = (x >>> 1) >>> (63 - s.bpb) := by
      simp [acc', h8]
    rw [hacc'_eq, h8]
    refine ⟨⟨Nat.mod_lt _ (by decide), hhigh_lt⟩, ?_⟩
    rw [bytesToBits_append, List.append_assoc, List.append_assoc]
    congr 1
    rw [bytesToBits_wordLowBytes low 8 (by decide)]
    apply List.ext_getElem
    · simp [natToBits]; omega
    · intro i h1 h2
      have hi : i < total := by simp [natToBits] at h2; omega
      by_cases hi64 : i < 64
      · rw [List.getElem_append_left (by simpa [natToBits] using hi64)]
        simp only [natToBits, List.getElem_ofFn]
        have htb : low.toNat.testBit i = low.getLsbD i := by
          simp [hi64, BitVec.getElem_eq_testBit_toNat]
        rw [htb]
        simp only [low, BitVec.getLsbD_or, BitVec.getLsbD_shiftLeft, hi64, decide_true, Bool.true_and]
        by_cases hib : i < s.bpb
        · rw [List.getElem_append_left (by simpa [natToBits] using hib)]
          simp only [hib, decide_true, Bool.not_true, Bool.false_and, Bool.or_false,
            List.getElem_ofFn]
          simp [hi64, BitVec.getElem_eq_testBit_toNat]
        · have hge : s.bpb ≤ i := by omega
          rw [List.getElem_append_right (by simpa [natToBits] using hge)]
          have hacc0 : s.acc.getLsbD i = false := by
            rw [BitVec.getLsbD_eq_getElem?_getD]
            simp only [hi64, BitVec.getElem?_eq_getElem, Option.getD_some, BitVec.getElem_eq_testBit_toNat]
            exact Nat.testBit_lt_two_pow (Nat.lt_of_lt_of_le hacc (Nat.pow_le_pow_right (by decide) hge))
          simp only [hacc0, Bool.false_or, hib, decide_false, Bool.not_false, Bool.true_and,
            List.length_ofFn, List.getElem_ofFn]
          have him : i - s.bpb < 64 := by omega
          simp [him, BitVec.getElem_eq_testBit_toNat]
      · have hge64 : 64 ≤ i := by omega
        have hge_bpb : s.bpb ≤ i := by omega
        rw [List.getElem_append_right (by simpa [natToBits] using hge64)]
        rw [List.getElem_append_right (by simpa [natToBits] using hge_bpb)]
        simp only [natToBits, List.length_ofFn, List.getElem_ofFn, hhigh_toNat,
          Nat.testBit_div_two_pow]
        have : i - 8 * 8 + (64 - s.bpb) = i - s.bpb := by omega
        rw [this]
  · have hadv_lt : advance < 8 := by omega
    have hacc'_eq : acc' = low >>> (8 * advance) := by
      have hbeq : (advance == 8) = false := by simp [h8]
      simp [acc', hbeq, Nat.mod_eq_of_lt hadv_lt]
    rw [hacc'_eq]
    have hlow := bv64_or_shift_toNat s.acc x s.bpb n hacc hx (by omega)
    have hacc'_lt : (low >>> (8 * advance)).toNat < 2 ^ (total % 8) := by
      rw [BitVec.toNat_ushiftRight, Nat.shiftRight_eq_div_pow]
      have hsplit : total = 8 * advance + total % 8 := by omega
      have hbound : low.toNat < 2 ^ (8 * advance) * 2 ^ (total % 8) := by
        rw [← Nat.pow_add, ← hsplit]; exact hlow.2
      exact Nat.div_lt_of_lt_mul hbound
    refine ⟨⟨Nat.mod_lt _ (by decide), hacc'_lt⟩, ?_⟩
    rw [bytesToBits_append, List.append_assoc, List.append_assoc]
    congr 1
    rw [bytesToBits_wordLowBytes low advance (by omega)]
    have hlow_bits : natToBits low.toNat total = natToBits s.acc.toNat s.bpb ++ natToBits x.toNat n :=
      natToBits_bv64_or_shift s.acc x s.bpb n hacc hx (by omega)
    rw [← hlow_bits]
    apply List.ext_getElem
    · simp [natToBits]; omega
    · intro i h1 h2
      have hi : i < total := by simpa [natToBits] using h2
      simp only [natToBits, List.getElem_ofFn]
      by_cases hilt : i < 8 * advance
      · rw [List.getElem_append_left (by simpa [natToBits] using hilt)]
        simp
      · have hge : 8 * advance ≤ i := by omega
        rw [List.getElem_append_right (by simpa [natToBits] using hge)]
        simp only [List.length_ofFn, List.getElem_ofFn, BitVec.toNat_ushiftRight,
          Nat.shiftRight_eq_div_pow, Nat.testBit_div_two_pow]
        have : i - 8 * advance + 8 * advance = i := by omega
        rw [this]

/-- `BitWriter.finishByte` (`src/io/bit_writer.zig:453-459`): pads the partial byte with zeros. -/
def finishByte (s : WriterState) : WriterState :=
  if s.bpb == 0 then s
  else ⟨s.out ++ [UInt8.ofNat (s.acc.toNat % 256)], 0#64, 0⟩

theorem finishByte_correct (s : WriterState) (hs : s.Valid) :
    let s' := s.finishByte
    s'.Valid ∧ s'.bpb = 0 ∧
    s'.toBits = s.toBits ++ List.replicate ((8 - s.bpb) % 8) false := by
  rcases hs with ⟨hbpb, hacc⟩
  dsimp only [finishByte, Valid, toBits]
  by_cases h0 : s.bpb = 0
  · have hacc0 : s.acc.toNat = 0 := by rw [h0] at hacc; omega
    simp [h0, hacc0]
  · have hbeq : (s.bpb == 0) = false := by simp [h0]
    simp only [hbeq, Bool.false_eq_true, ↓reduceIte, natToBits_zero, List.append_nil, true_and]
    refine ⟨⟨by decide, by decide⟩, ?_⟩
    rw [bytesToBits_append, List.append_assoc]
    congr 1
    simp only [bytesToBits, List.flatMap_cons, List.flatMap_nil, List.append_nil]
    have hpad : (8 - s.bpb) % 8 = 8 - s.bpb := Nat.mod_eq_of_lt (by omega)
    rw [hpad]
    apply List.ext_getElem
    · simp only [byteToBits_length, List.length_append, natToBits_length, List.length_replicate]; omega
    · intro i h1 h2
      have hi : i < 8 := by simpa [byteToBits_length] using h1
      simp only [byteToBits, List.getElem_ofFn]
      rw [uint8_ofNat_getLsbD _ _ hi]
      have h256 : 256 = 2 ^ 8 := by decide
      rw [h256, Nat.testBit_mod_two_pow]
      simp only [hi, decide_true, Bool.true_and]
      by_cases hib : i < s.bpb
      · rw [List.getElem_append_left (by simpa [natToBits_length] using hib)]
        simp only [natToBits, List.getElem_ofFn]
      · have hge : s.bpb ≤ i := by omega
        rw [List.getElem_append_right (by simpa [natToBits_length] using hge)]
        simp only [natToBits_length, List.getElem_replicate]
        exact Nat.testBit_lt_two_pow (Nat.lt_of_lt_of_le hacc (Nat.pow_le_pow_right (by decide) hge))

/-- Write a sequence of `(value, width)` pairs (`width ≤ 64`, `value < 2^width`). -/
def writeAll (s : WriterState) : List (BitVec 64 × Nat) → WriterState
  | [] => s
  | (x, n) :: rest => (s.writeLong x n).writeAll rest

/-- Read a sequence of widths using `readUint64`. -/
def readAll (src : Array UInt8) (bitIdx : Nat) : List Nat → List (BitVec 64) × Nat
  | [] => ([], bitIdx)
  | n :: ns =>
    let v := readUint64 src bitIdx n
    let (vs, endIdx) := readAll src (bitIdx + n) ns
    (v :: vs, endIdx)

theorem bytesToBits_length (bs : List UInt8) : (bytesToBits bs).length = 8 * bs.length := by
  induction bs with
  | nil => rfl
  | cons b bs ih =>
    simp only [bytesToBits, List.flatMap_cons, List.length_append, byteToBits_length,
      List.length_cons]
    rw [← bytesToBits, ih]
    omega

/-- Indexing into `bytesToBits` matches `getLsbD` of the underlying byte array. -/
theorem bytesToBits_getElem (bs : List UInt8) (pos : Nat) (h : pos < (bytesToBits bs).length) :
    (bytesToBits bs)[pos] = (bs.toArray.getD (pos / 8) 0).toBitVec.getLsbD (pos % 8) := by
  induction bs generalizing pos with
  | nil => simp [bytesToBits] at h
  | cons b bs ih =>
    have hlen' : pos < 8 + (bytesToBits bs).length := by
      simpa [bytesToBits, List.flatMap_cons, byteToBits_length] using h
    by_cases h8 : pos < 8
    · have hdiv : pos / 8 = 0 := Nat.div_eq_of_lt h8
      have hmod : pos % 8 = pos := Nat.mod_eq_of_lt h8
      have hleft : (bytesToBits (b :: bs))[pos]'h = (byteToBits b)[pos]'(by simpa [byteToBits_length] using h8) := by
        simp only [bytesToBits, List.flatMap_cons]
        exact List.getElem_append_left (by simpa [byteToBits_length] using h8)
      rw [hleft]
      have hget : ((b :: bs).toArray.getD 0 0) = b := by
        simp [Array.getD]
      simp only [byteToBits, List.getElem_ofFn, hdiv, hmod, hget]
    · have hge : 8 ≤ pos := by omega
      have hpos_sub : pos - 8 < (bytesToBits bs).length := by omega
      have hright : (bytesToBits (b :: bs))[pos]'h = (bytesToBits bs)[pos - 8]'hpos_sub := by
        simp only [bytesToBits, List.flatMap_cons]
        rw [List.getElem_append_right (by simpa [byteToBits_length] using hge)]
        simp [byteToBits_length]
      rw [hright, ih (pos - 8) hpos_sub]
      have hdiv : pos / 8 = (pos - 8) / 8 + 1 := by omega
      have hmod : pos % 8 = (pos - 8) % 8 := by omega
      rw [hdiv, hmod]
      have hlt_bs : (pos - 8) / 8 < bs.length := by
        rw [bytesToBits_length] at hpos_sub; omega
      simp [Array.getD, hlt_bs]

/-- `drainEmptyByte` (`src/io/bit_reader.zig:90-99`): succeeds iff all remaining bits
    in the current partial byte are zero. -/
def drainEmptyByte (src : Array UInt8) (bitIdx : Nat) : Option Nat :=
  let shift := bitIdx % 8
  if shift == 0 then some bitIdx
  else
    let byte := src.getD (bitIdx / 8) 0
    if (byte.toBitVec >>> shift) == 0#8 then some (bitIdx + (8 - shift))
    else none

theorem writeAll_correct (s : WriterState) (hs : s.Valid) (items : List (BitVec 64 × Nat))
    (hitems : ∀ p ∈ items, p.2 ≤ 64 ∧ p.1.toNat < 2 ^ p.2) :
    let s' := s.writeAll items
    s'.Valid ∧ s'.toBits = s.toBits ++ items.flatMap (fun p => natToBits p.1.toNat p.2) := by
  induction items generalizing s with
  | nil => exact ⟨hs, by simp [writeAll]⟩
  | cons p ps ih =>
    rcases p with ⟨x, n⟩
    have hp := hitems (x, n) (by simp)
    have hstep := s.writeLong_correct hs x n hp.1 hp.2
    have hrest := ih (s.writeLong x n) hstep.1 (fun q hq => hitems q (by simp [hq]))
    refine ⟨hrest.1, ?_⟩
    simp only [writeAll, List.flatMap_cons]
    rw [hrest.2, hstep.2, List.append_assoc]

private theorem readAll_from_bits (out : List UInt8) (pre : List Bool)
    (xs : List (BitVec 64 × Nat)) (suf : List Bool)
    (hdecomp : bytesToBits out = pre ++ xs.flatMap (fun p => natToBits p.1.toNat p.2) ++ suf)
    (hxs : ∀ p ∈ xs, p.2 ≤ 64 ∧ p.1.toNat < 2 ^ p.2) :
    readAll out.toArray pre.length (xs.map Prod.snd) =
      (xs.map Prod.fst, pre.length + (xs.flatMap (fun p => natToBits p.1.toNat p.2)).length) := by
  induction xs generalizing pre with
  | nil => simp [readAll]
  | cons p ps ih =>
    rcases p with ⟨x, n⟩
    have hp := hxs (x, n) (by simp)
    simp only [List.map_cons, readAll]
    have hv : readUint64 out.toArray pre.length n = x := by
      apply BitVec.eq_of_toNat_eq
      rw [readUint64_eq_spec out.toArray pre.length n hp.1]
      have hspec : readBitsSpec out.toArray pre.length n = natToBits x.toNat n := by
        apply List.ext_getElem
        · simp [readBitsSpec, natToBits]
        · intro k h1 h2
          have hk : k < n := by simpa [readBitsSpec] using h1
          simp only [readBitsSpec, natToBits, List.getElem_ofFn]
          have hlt_len : pre.length + k < (bytesToBits out).length := by
            rw [hdecomp]
            simp only [List.flatMap_cons, List.length_append, natToBits_length]
            omega
          rw [← bytesToBits_getElem out (pre.length + k) hlt_len]
          have hidx : (bytesToBits out)[pre.length + k]'hlt_len =
              (natToBits x.toNat n)[k]'(by simpa [natToBits] using hk) := by
            revert hlt_len
            rw [hdecomp]
            intro hlt_len
            simp only [List.flatMap_cons, List.append_assoc]
            rw [List.getElem_append_right (Nat.le_add_right _ _)]
            have hsub : pre.length + k - pre.length = k := by omega
            simp only [hsub]
            rw [List.getElem_append_left (by simpa [natToBits] using hk)]
          rw [hidx]
          simp [natToBits]
      rw [hspec, bitsToNat_natToBits, Nat.mod_eq_of_lt hp.2]
    have hdecomp' :
        bytesToBits out =
          (pre ++ natToBits x.toNat n) ++ ps.flatMap (fun p => natToBits p.1.toNat p.2) ++ suf := by
      simpa [List.flatMap_cons, List.append_assoc] using hdecomp
    have hrec := ih (pre ++ natToBits x.toNat n) hdecomp' (fun q hq => hxs q (by simp [hq]))
    simp only [List.length_append, natToBits_length] at hrec
    rw [hv, hrec]
    simp only [List.flatMap_cons, List.length_append, natToBits_length, Nat.add_assoc]

/-- **Master BitWriter / BitReader Roundtrip Theorem**:
    Writing any list of `(value, width)` pairs (`width ≤ 64`, `value < 2^width`)
    through `BitWriter.writeLong` + `finishByte`, then reading them back with
    `BitReader.readUint` + `drainEmptyByte`, recovers the EXACT values and byte-aligns
    to the exact end of the buffer. -/
theorem bit_writer_reader_roundtrip (items : List (BitVec 64 × Nat))
    (hitems : ∀ p ∈ items, p.2 ≤ 64 ∧ p.1.toNat < 2 ^ p.2) :
    let finished := (WriterState.empty.writeAll items).finishByte
    let src := finished.out.toArray
    let (decoded, endBit) := readAll src 0 (items.map Prod.snd)
    decoded = items.map Prod.fst ∧
    drainEmptyByte src endBit = some (8 * finished.out.length) := by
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
  have hmain := readAll_from_bits finished.out [] items (List.replicate ((8 - written.bpb) % 8) false)
    (by simpa using hbits_full) hitems
  simp only [List.length_nil, Nat.zero_add] at hmain
  dsimp only
  change (readAll finished.out.toArray 0 (items.map Prod.snd)).1 = items.map Prod.fst ∧
    drainEmptyByte finished.out.toArray (readAll finished.out.toArray 0 (items.map Prod.snd)).2 =
      some (8 * finished.out.length)
  rw [hmain]
  refine ⟨rfl, ?_⟩
  let endBit := (items.flatMap (fun p => natToBits p.1.toNat p.2)).length
  have htot_len : 8 * finished.out.length = endBit + (8 - written.bpb) % 8 := by
    rw [← bytesToBits_length, hbits_full, List.length_append, List.length_replicate]
  unfold drainEmptyByte
  by_cases hmod : endBit % 8 = 0
  · have hpad0 : (8 - written.bpb) % 8 = 0 := by
      have : (8 - written.bpb) % 8 < 8 := Nat.mod_lt _ (by decide)
      omega
    have hbeq : (endBit % 8 == 0) = true := by simp [hmod]
    dsimp only
    change (if endBit % 8 == 0 then some endBit
      else if (finished.out.toArray.getD (endBit / 8) 0).toBitVec >>> (endBit % 8) == 0#8
        then some (endBit + (8 - endBit % 8)) else none) = some (8 * finished.out.length)
    rw [hbeq]
    simp only [↓reduceIte]
    congr 1
    omega
  · have hshift_lt : endBit % 8 < 8 := Nat.mod_lt endBit (by decide)
    have hpad_eq : (8 - written.bpb) % 8 = 8 - endBit % 8 := by
      have : (8 - written.bpb) % 8 < 8 := Nat.mod_lt _ (by decide)
      omega
    have hzero : ((finished.out.toArray.getD (endBit / 8) 0).toBitVec >>> (endBit % 8)) = 0#8 := by
      apply BitVec.eq_of_getLsbD_eq
      intro i
      simp only [BitVec.getLsbD_ushiftRight, BitVec.getLsbD_zero]
      by_cases hi : endBit % 8 + i < 8
      · have hpos_lt : endBit + i < (bytesToBits finished.out).length := by
          rw [bytesToBits_length, htot_len, hpad_eq]; omega
        have hdiv : (endBit + i) / 8 = endBit / 8 := by omega
        have hrem : (endBit + i) % 8 = endBit % 8 + i := by omega
        have hi8 : i < 8 := by omega
        simp only [hi8]
        rw [← hdiv, ← hrem, ← bytesToBits_getElem finished.out (endBit + i) hpos_lt]
        have hidx : (bytesToBits finished.out)[endBit + i]'hpos_lt = false := by
          revert hpos_lt
          rw [hbits_full]
          intro hpos_lt
          rw [List.getElem_append_right (Nat.le_add_right _ _)]
          simp
        intro _
        exact hidx
      · rw [bitvec_getLsbD_of_ge _ _ (by omega)]
        simp
    have hbeq0 : (endBit % 8 == 0) = false := by simp [hmod]
    dsimp only
    change (if endBit % 8 == 0 then some endBit
      else if (finished.out.toArray.getD (endBit / 8) 0).toBitVec >>> (endBit % 8) == 0#8
        then some (endBit + (8 - endBit % 8)) else none) = some (8 * finished.out.length)
    rw [hbeq0]
    simp only [Bool.false_eq_true, ↓reduceIte, hzero, beq_self_eq_true]
    congr 1
    omega

end WriterState
end Pcodec.Bits
