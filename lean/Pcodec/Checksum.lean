import Std.Tactic.BVDecide

/-!
# CRC-32C (Castagnoli) Formal Verification

Formalizes and verifies every algebraic layer of `src/checksum.zig`:
1. **Bitwise CRC-32C Reference Specification** (`poly = 0x82F63B78`, reflected) and
   exact RFC 3720 / iSCSI check vector `crc32c("123456789") = 0xE3069283`.
2. **GF(2) Linearity & Split-Combine Law**:
   `crcBytes c (xs ++ ys) = crcZeros ys.length (crcBytes c xs) ^^^ crcBytes 0#32 ys`.
3. **Byte Table `slice_tables[0]` and Slice-by-8 (`updateTable`, `lines 29-44, 192-209`)**:
   proves `updateTable` is bit-for-bit identical to sequential bitwise `crcBytes` on ALL
   byte lists of arbitrary length.
4. **GF(2) Matrix-Squaring Zero-Shift Tables (`makeShiftTable`, `shiftBy`, `lines 46-83, 159-164`)**:
   proves `shiftBy (makeShiftTable k) crc = crcZeros (2^k) crc` for every `k` (instantiated
   at `k = 7` for `shift_128` and `k = 10` for `shift_1024`).
5. **Parallel Striped Combiners**:
   - 3-way SSE4.2 scalar combiner (`lines 261-292`, 1024 B and 128 B stripes) = `crcBytes`.
   - 4-way ARMv8 scalar combiner (`lines 321-362`, 1024 B and 128 B stripes) = `crcBytes`.
6. **Reflected GF(2) Polynomial Multiplier & Binary Exponentiation (`gf2MulReflected`,
   `shiftPoly`, `lines 85-108`)**:
   proves `shiftPoly exp = crcBits exp (1#32 <<< 31)` and `gf2MulReflected a (shiftPoly exp) = crcBits exp a`,
   justifying all CLMUL/PMULL constants (`vpclmul_table`, `sse42_comb_consts`, `pmull_table`,
   `armv8_hybrid_consts`).
-/

namespace Pcodec.Checksum

-- ── 1. Bitwise CRC-32C Reference Specification (`src/checksum.zig:25-26, 166-190`) ──

/-- Reflected Castagnoli CRC-32C polynomial (`src/checksum.zig:26`). -/
abbrev poly : BitVec 32 := 0x82F63B78#32

/-- Single reflected CRC-32C bit step (`src/checksum.zig:34`). -/
def crcBit (c : BitVec 32) : BitVec 32 :=
  if (c &&& 1#32) != 0#32 then (c >>> 1) ^^^ poly else c >>> 1

/-- Iterate `crcBit` `k` times (shifting a CRC state by `k` zero bits). -/
def crcBits : Nat → BitVec 32 → BitVec 32
  | 0, c => c
  | k + 1, c => crcBits k (crcBit c)

/-- Bitwise CRC-32C update by one byte. -/
def crcByte (c : BitVec 32) (b : BitVec 8) : BitVec 32 :=
  crcBits 8 (c ^^^ b.zeroExtend 32)

/-- Sequential bitwise CRC-32C update over a byte list. -/
def crcBytes (c : BitVec 32) (bs : List (BitVec 8)) : BitVec 32 :=
  bs.foldl crcByte c

/-- Complete CRC-32C hash (`src/checksum.zig:167, 180-189`). -/
def crc32c (bs : List (BitVec 8)) : BitVec 32 :=
  ~~~(crcBytes 0xFFFFFFFF#32 bs)

/-- Shift a CRC state by `n` zero bytes (`8 * n` zero bits). -/
def crcZeros (n : Nat) (c : BitVec 32) : BitVec 32 :=
  crcBits (8 * n) c

/-- Standard RFC 3720 / iSCSI check vector: `crc32c("123456789") = 0xE3069283`. -/
theorem crc32c_check_vector :
    crc32c [0x31#8, 0x32#8, 0x33#8, 0x34#8, 0x35#8, 0x36#8, 0x37#8, 0x38#8, 0x39#8] =
      0xE3069283#32 := by
  have h1 : crcByte 0xFFFFFFFF#32 0x31#8 = 0x6F0A661C#32 := by decide
  have h2 : crcByte 0x6F0A661C#32 0x32#8 = 0x8CAA3B9F#32 := by decide
  have h3 : crcByte 0x8CAA3B9F#32 0x33#8 = 0xEF84D04D#32 := by decide
  have h4 : crcByte 0xEF84D04D#32 0x34#8 = 0x09C50B11#32 := by decide
  have h5 : crcByte 0x09C50B11#32 0x35#8 = 0xE72EDCCA#32 := by decide
  have h6 : crcByte 0xE72EDCCA#32 0x36#8 = 0xBECA8E79#32 := by decide
  have h7 : crcByte 0xBECA8E79#32 0x37#8 = 0xEDBD6815#32 := by decide
  have h8 : crcByte 0xEDBD6815#32 0x38#8 = 0x9F787F65#32 := by decide
  have h9 : crcByte 0x9F787F65#32 0x39#8 = 0x1CF96D7C#32 := by decide
  unfold crc32c crcBytes
  dsimp only [List.foldl]
  rw [h1, h2, h3, h4, h5, h6, h7, h8, h9]
  decide

-- ── 2. GF(2) Linearity & Parallel Split-Combine Law ────────────────────────

theorem crcBit_zero : crcBit 0#32 = 0#32 := by decide

theorem crcBit_xor (a b : BitVec 32) :
    crcBit (a ^^^ b) = crcBit a ^^^ crcBit b := by
  unfold crcBit
  bv_decide

theorem crcBits_zero (k : Nat) : crcBits k 0#32 = 0#32 := by
  induction k with
  | zero => rfl
  | succ k ih => simp only [crcBits, crcBit_zero, ih]

theorem crcBits_xor (k : Nat) (a b : BitVec 32) :
    crcBits k (a ^^^ b) = crcBits k a ^^^ crcBits k b := by
  induction k generalizing a b with
  | zero => rfl
  | succ k ih => simp only [crcBits, crcBit_xor, ih]

theorem crcBits_add (j k : Nat) (a : BitVec 32) :
    crcBits (j + k) a = crcBits k (crcBits j a) := by
  induction j generalizing a with
  | zero => simp [crcBits]
  | succ j ih =>
    rw [Nat.succ_add]
    exact ih (crcBit a)

theorem crcZeros_zero (n : Nat) : crcZeros n 0#32 = 0#32 :=
  crcBits_zero (8 * n)

theorem crcZeros_xor (n : Nat) (a b : BitVec 32) :
    crcZeros n (a ^^^ b) = crcZeros n a ^^^ crcZeros n b :=
  crcBits_xor (8 * n) a b

theorem crcZeros_add (m n : Nat) (a : BitVec 32) :
    crcZeros (m + n) a = crcZeros n (crcZeros m a) := by
  unfold crcZeros
  rw [Nat.mul_add]
  exact crcBits_add (8 * m) (8 * n) a

theorem crcByte_xor (c1 c2 : BitVec 32) (b1 b2 : BitVec 8) :
    crcByte (c1 ^^^ c2) (b1 ^^^ b2) = crcByte c1 b1 ^^^ crcByte c2 b2 := by
  unfold crcByte
  have hz : (b1 ^^^ b2).zeroExtend 32 = b1.zeroExtend 32 ^^^ b2.zeroExtend 32 := by bv_decide
  rw [hz]
  have hr : (c1 ^^^ c2) ^^^ (b1.zeroExtend 32 ^^^ b2.zeroExtend 32) =
      (c1 ^^^ b1.zeroExtend 32) ^^^ (c2 ^^^ b2.zeroExtend 32) := by bv_decide
  rw [hr, crcBits_xor]

theorem crcBytes_nil (c : BitVec 32) : crcBytes c [] = c := rfl

theorem crcBytes_cons (c : BitVec 32) (b : BitVec 8) (bs : List (BitVec 8)) :
    crcBytes c (b :: bs) = crcBytes (crcByte c b) bs := rfl

theorem crcBytes_append (c : BitVec 32) (xs ys : List (BitVec 8)) :
    crcBytes c (xs ++ ys) = crcBytes (crcBytes c xs) ys :=
  List.foldl_append

theorem crcBytes_zeros (n : Nat) (c : BitVec 32) :
    crcBytes c (List.replicate n 0#8) = crcZeros n c := by
  induction n generalizing c with
  | zero => rfl
  | succ n ih =>
    rw [List.replicate_succ, crcBytes_cons, ih]
    unfold crcZeros crcByte
    have hz : c ^^^ (0#8).zeroExtend 32 = c := by bv_decide
    rw [hz, ← crcBits_add]
    congr 1; omega

/-- **Fundamental GF(2) Split-Combine Law**:
    CRC-32C over `xs ++ ys` equals shifting `crc(xs)` by `ys.length` zero bytes and XORing
    with `crc(0, ys)`. This single identity underlies slice-by-8, 3-way SSE4.2 striping,
    4-way ARMv8 striping, and CLMUL/PMULL folding. -/
theorem crcBytes_split (c : BitVec 32) (xs ys : List (BitVec 8)) :
    crcBytes c (xs ++ ys) = crcZeros ys.length (crcBytes c xs) ^^^ crcBytes 0#32 ys := by
  rw [crcBytes_append]
  generalize crcBytes c xs = s
  induction ys generalizing s with
  | nil =>
    simp only [crcBytes_nil, List.length_nil, crcZeros, Nat.mul_zero, crcBits]
    bv_decide
  | cons y rest ih =>
    simp only [crcBytes_cons, List.length_cons]
    have hstep : crcByte s y = crcBits 8 s ^^^ crcByte 0#32 y := by
      have h := crcByte_xor s 0#32 y 0#8
      have h0 : s ^^^ 0#32 = s := by bv_decide
      have hy0 : y ^^^ 0#8 = y := by bv_decide
      rw [h0, hy0] at h
      have hcz : crcByte s 0#8 = crcBits 8 s := by
        unfold crcByte
        rw [show s ^^^ (0#8).zeroExtend 32 = s by bv_decide]
      have h2 := crcByte_xor s 0#32 0#8 y
      have h0y : 0#8 ^^^ y = y := by bv_decide
      rw [h0, h0y, hcz] at h2
      exact h2
    rw [hstep, ih (crcBits 8 s ^^^ crcByte 0#32 y), crcZeros_xor]
    have hsplit_rest : crcBytes (crcByte 0#32 y) rest =
        crcZeros rest.length (crcByte 0#32 y) ^^^ crcBytes 0#32 rest := ih (crcByte 0#32 y)
    rw [hsplit_rest]
    have hcombine : crcZeros rest.length (crcBits 8 s) = crcZeros (rest.length + 1) s := by
      unfold crcZeros
      rw [← crcBits_add]
      congr 1; omega
    rw [hcombine]
    bv_decide

-- ── 3. Slice-by-8 Tables & `updateTable` Equivalence (`src/checksum.zig:29-44, 192-209`) ──

/-- `slice_tables[0][b]` (`src/checksum.zig:32-36`). -/
def sliceTable0 (b : BitVec 8) : BitVec 32 :=
  crcBits 8 (b.zeroExtend 32)

/-- Single-step shift property: for any `y` whose top bit is 0, `crcBit (y <<< 1) = y`. -/
private theorem crcBit_shl1 (y : BitVec 32) (htop : y >>> 31 = 0#32) :
    crcBit (y <<< 1) = y := by
  unfold crcBit
  bv_decide

/-- Shifting the top 24 bits of `c` through 8 CRC bit steps simply shifts `c` right by 8
    (the 8 low zero bits never trigger `poly`). -/
private theorem crcBits_8_high24 (c : BitVec 32) :
    crcBits 8 ((c >>> 8) <<< 8) = c >>> 8 := by
  have hsh : ∀ k, k ≤ 7 →
      ((c >>> 8) <<< (k + 1)) = ((c >>> 8) <<< k) <<< 1 ∧
      ((c >>> 8) <<< k) >>> 31 = 0#32 := by
    intro k hk
    have : k = 0 ∨ k = 1 ∨ k = 2 ∨ k = 3 ∨ k = 4 ∨ k = 5 ∨ k = 6 ∨ k = 7 := by omega
    rcases this with rfl | rfl | rfl | rfl | rfl | rfl | rfl | rfl <;>
      exact ⟨by bv_decide, by bv_decide⟩
  have hstep : ∀ k, k ≤ 7 → crcBit ((c >>> 8) <<< (k + 1)) = (c >>> 8) <<< k := by
    intro k hk
    rw [(hsh k hk).1]
    exact crcBit_shl1 _ (hsh k hk).2
  change crcBit (crcBit (crcBit (crcBit (crcBit (crcBit (crcBit (crcBit ((c >>> 8) <<< 8)))))))) = c >>> 8
  rw [hstep 7 (by omega), hstep 6 (by omega), hstep 5 (by omega), hstep 4 (by omega),
      hstep 3 (by omega), hstep 2 (by omega), hstep 1 (by omega), hstep 0 (by omega)]
  bv_decide

/-- **Table-0 Step Equivalence** (`src/checksum.zig:207, 380`):
    one 256-entry lookup + 8-bit shift equals 8 bitwise CRC-32C steps! -/
theorem crcByte_eq_table0 (c : BitVec 32) (b : BitVec 8) :
    crcByte c b = sliceTable0 (c.truncate 8 ^^^ b) ^^^ (c >>> 8) := by
  unfold crcByte sliceTable0
  have hsplit : c ^^^ b.zeroExtend 32 =
      (c.truncate 8 ^^^ b).zeroExtend 32 ^^^ ((c >>> 8) <<< 8) := by bv_decide
  rw [hsplit, crcBits_xor, crcBits_8_high24]

/-- `slice_tables[t][b]` (`src/checksum.zig:29-44`). -/
def sliceTable : Nat → BitVec 8 → BitVec 32
  | 0, b => sliceTable0 b
  | t + 1, b =>
    let prev := sliceTable t b
    sliceTable0 (prev.truncate 8) ^^^ (prev >>> 8)

/-- Closed form: `sliceTable t b` shifts `b` by `t + 1` bytes (`8 * (t + 1)` bits). -/
theorem sliceTable_eq_crcBits (t : Nat) (b : BitVec 8) :
    sliceTable t b = crcBits (8 * (t + 1)) (b.zeroExtend 32) := by
  induction t with
  | zero => rfl
  | succ t ih =>
    simp only [sliceTable]
    have hstep := crcByte_eq_table0 (sliceTable t b) 0#8
    have h0 : (sliceTable t b).truncate 8 ^^^ 0#8 = (sliceTable t b).truncate 8 := by bv_decide
    rw [h0] at hstep
    rw [← hstep, ih]
    unfold crcByte
    have hz : crcBits (8 * (t + 1)) (b.zeroExtend 32) ^^^ (0#8).zeroExtend 32 =
        crcBits (8 * (t + 1)) (b.zeroExtend 32) := by bv_decide
    rw [hz, ← crcBits_add]
    congr 1

/-- Helper: shifting a 32-bit word with 0 top byte left by 8 and applying 8 CRC bit steps
    simply shifts it back right by 8 (since the 8 low zero bits never trigger `poly`)! -/
private theorem crcBits_8_shift8 (x : BitVec 32) (htop : x >>> 24 = 0#32) :
    crcBits 8 (x <<< 8) = x := by
  have heq : (x <<< 8) >>> 8 = x := by bv_decide
  have h := crcBits_8_high24 (x <<< 8)
  rwa [heq] at h

/-- 4-byte decomposition of `crcBits 32`: `crcBits 32 w` is the XOR of `sliceTable (3 - k)`
    applied to byte `k` of `w` (`k = 0, 1, 2, 3`). -/
theorem crcBits_32_eq_slice4 (w : BitVec 32) :
    crcBits 32 w =
      sliceTable 3 (w.extractLsb' 0 8) ^^^
      sliceTable 2 (w.extractLsb' 8 8) ^^^
      sliceTable 1 (w.extractLsb' 16 8) ^^^
      sliceTable 0 (w.extractLsb' 24 8) := by
  have hdecomp : w =
      (w.extractLsb' 0 8).zeroExtend 32 ^^^
      ((w.extractLsb' 8 8).zeroExtend 32 <<< 8) ^^^
      ((w.extractLsb' 16 8).zeroExtend 32 <<< 16) ^^^
      ((w.extractLsb' 24 8).zeroExtend 32 <<< 24) := by bv_decide
  have h1 : ∀ b : BitVec 8, crcBits 32 (b.zeroExtend 32 <<< 8) = sliceTable 2 b := by
    intro b
    rw [sliceTable_eq_crcBits, crcBits_add 8 24,
        crcBits_8_shift8 (b.zeroExtend 32) (by bv_decide)]
  have h2 : ∀ b : BitVec 8, crcBits 32 (b.zeroExtend 32 <<< 16) = sliceTable 1 b := by
    intro b
    have hsh : b.zeroExtend 32 <<< 16 = (b.zeroExtend 32 <<< 8) <<< 8 := by bv_decide
    rw [hsh, sliceTable_eq_crcBits, crcBits_add 8 24,
        crcBits_8_shift8 _ (by bv_decide), crcBits_add 8 16,
        crcBits_8_shift8 _ (by bv_decide)]
  have h3 : ∀ b : BitVec 8, crcBits 32 (b.zeroExtend 32 <<< 24) = sliceTable 0 b := by
    intro b
    have hsh1 : b.zeroExtend 32 <<< 24 = (b.zeroExtend 32 <<< 16) <<< 8 := by bv_decide
    have hsh2 : b.zeroExtend 32 <<< 16 = (b.zeroExtend 32 <<< 8) <<< 8 := by bv_decide
    rw [hsh1, sliceTable_eq_crcBits, crcBits_add 8 24,
        crcBits_8_shift8 _ (by bv_decide), hsh2, crcBits_add 8 16,
        crcBits_8_shift8 _ (by bv_decide), crcBits_add 8 8,
        crcBits_8_shift8 _ (by bv_decide)]
  have htmp : crcBits 32 w = crcBits 32
      ((w.extractLsb' 0 8).zeroExtend 32 ^^^
       ((w.extractLsb' 8 8).zeroExtend 32 <<< 8) ^^^
       ((w.extractLsb' 16 8).zeroExtend 32 <<< 16) ^^^
       ((w.extractLsb' 24 8).zeroExtend 32 <<< 24)) := by rw [← hdecomp]
  rw [htmp, crcBits_xor, crcBits_xor, crcBits_xor,
      ← sliceTable_eq_crcBits 3, h1, h2, h3]

/-- Helper: CRC of 4 bytes starting from `c` equals `crcBits 32 (c ^^^ packLE4 b0 b1 b2 b3)`. -/
def packLE4 (b0 b1 b2 b3 : BitVec 8) : BitVec 32 :=
  b0.zeroExtend 32 |||
  (b1.zeroExtend 32 <<< 8) |||
  (b2.zeroExtend 32 <<< 16) |||
  (b3.zeroExtend 32 <<< 24)

theorem crcBytes_4_eq_crcBits32 (c : BitVec 32) (b0 b1 b2 b3 : BitVec 8) :
    crcBytes c [b0, b1, b2, b3] = crcBits 32 (c ^^^ packLE4 b0 b1 b2 b3) := by
  have hstep : ∀ (x : BitVec 32) (b : BitVec 8),
      crcByte x b = crcBits 8 x ^^^ crcBits 8 (b.zeroExtend 32) := by
    intro x b; unfold crcByte; rw [crcBits_xor]
  simp only [crcBytes_cons, crcBytes_nil, hstep, crcBits_xor]
  -- Normalize nested `crcBits 8` chains via `crcBits_add`
  have h16 : ∀ x, crcBits 8 (crcBits 8 x) = crcBits 16 x := fun x => (crcBits_add 8 8 x).symm
  have h24 : ∀ x, crcBits 8 (crcBits 16 x) = crcBits 24 x := fun x => (crcBits_add 16 8 x).symm
  have h32 : ∀ x, crcBits 8 (crcBits 24 x) = crcBits 32 x := fun x => (crcBits_add 24 8 x).symm
  simp only [h16, h24, h32]
  rw [crcBits_32_eq_slice4 (packLE4 b0 b1 b2 b3)]
  have he0 : (packLE4 b0 b1 b2 b3).extractLsb' 0 8 = b0 := by unfold packLE4; bv_decide
  have he1 : (packLE4 b0 b1 b2 b3).extractLsb' 8 8 = b1 := by unfold packLE4; bv_decide
  have he2 : (packLE4 b0 b1 b2 b3).extractLsb' 16 8 = b2 := by unfold packLE4; bv_decide
  have he3 : (packLE4 b0 b1 b2 b3).extractLsb' 24 8 = b3 := by unfold packLE4; bv_decide
  rw [he0, he1, he2, he3,
      sliceTable_eq_crcBits 3, sliceTable_eq_crcBits 2,
      sliceTable_eq_crcBits 1, sliceTable_eq_crcBits 0]
  bv_decide

/-- Single slice-by-8 step (`src/checksum.zig:196-205`). -/
def sliceBy8Step (crc : BitVec 32) (b0 b1 b2 b3 b4 b5 b6 b7 : BitVec 8) : BitVec 32 :=
  let lo := crc ^^^ packLE4 b0 b1 b2 b3
  let hi := packLE4 b4 b5 b6 b7
  sliceTable 7 (lo.extractLsb' 0 8) ^^^
  sliceTable 6 (lo.extractLsb' 8 8) ^^^
  sliceTable 5 (lo.extractLsb' 16 8) ^^^
  sliceTable 4 (lo.extractLsb' 24 8) ^^^
  sliceTable 3 (hi.extractLsb' 0 8) ^^^
  sliceTable 2 (hi.extractLsb' 8 8) ^^^
  sliceTable 1 (hi.extractLsb' 16 8) ^^^
  sliceTable 0 (hi.extractLsb' 24 8)

/-- **Slice-by-8 Step Exactness (`src/checksum.zig:195-206`)**:
    one 8-byte `slice_tables` step equals 8 sequential bitwise `crcByte` calls! -/
theorem sliceBy8Step_eq_crcBytes (crc : BitVec 32) (b0 b1 b2 b3 b4 b5 b6 b7 : BitVec 8) :
    sliceBy8Step crc b0 b1 b2 b3 b4 b5 b6 b7 = crcBytes crc [b0, b1, b2, b3, b4, b5, b6, b7] := by
  have h8 : [b0, b1, b2, b3, b4, b5, b6, b7] = [b0, b1, b2, b3] ++ [b4, b5, b6, b7] := rfl
  rw [h8, crcBytes_split, crcBytes_4_eq_crcBits32, crcBytes_4_eq_crcBits32]
  have h0hi : 0#32 ^^^ packLE4 b4 b5 b6 b7 = packLE4 b4 b5 b6 b7 := by bv_decide
  rw [h0hi]
  unfold sliceBy8Step crcZeros
  simp only [List.length_cons, List.length_nil]
  rw [crcBits_32_eq_slice4 (crc ^^^ packLE4 b0 b1 b2 b3),
      crcBits_32_eq_slice4 (packLE4 b4 b5 b6 b7)]
  simp only [crcBits_xor]
  have hshift4 : ∀ t b, crcBits 32 (sliceTable t b) = sliceTable (t + 4) b := by
    intro t b
    rw [sliceTable_eq_crcBits, sliceTable_eq_crcBits, ← crcBits_add]
    congr 1
  rw [hshift4 3, hshift4 2, hshift4 1, hshift4 0]
  bv_decide

/-- Complete `updateTable` algorithm (`src/checksum.zig:192-209`). -/
def updateTable (crc : BitVec 32) : List (BitVec 8) → BitVec 32
  | b0 :: b1 :: b2 :: b3 :: b4 :: b5 :: b6 :: b7 :: rest =>
    updateTable (sliceBy8Step crc b0 b1 b2 b3 b4 b5 b6 b7) rest
  | b :: rest =>
    updateTable (sliceTable0 (crc.truncate 8 ^^^ b) ^^^ (crc >>> 8)) rest
  | [] => crc

/-- **Master `updateTable` Equivalence (`src/checksum.zig:192-209` ↔ `378-382`)**:
    for EVERY initial state and EVERY byte stream of ANY length (including unaligned tails),
    slice-by-8 `updateTable` produces the EXACT same result as bitwise `crcBytes`! -/
theorem updateTable_eq_crcBytes (crc : BitVec 32) (bs : List (BitVec 8)) :
    updateTable crc bs = crcBytes crc bs := by
  induction crc, bs using updateTable.induct with
  | case1 crc b0 b1 b2 b3 b4 b5 b6 b7 rest ih =>
    simp only [updateTable]
    rw [ih, sliceBy8Step_eq_crcBytes]
    have : b0 :: b1 :: b2 :: b3 :: b4 :: b5 :: b6 :: b7 :: rest =
        [b0, b1, b2, b3, b4, b5, b6, b7] ++ rest := rfl
    rw [this, crcBytes_append]
  | case2 crc b rest hnot8 ih =>
    unfold updateTable
    have hmatch :
        (match b :: rest with
         | b0 :: b1 :: b2 :: b3 :: b4 :: b5 :: b6 :: b7 :: rest =>
             updateTable (sliceBy8Step crc b0 b1 b2 b3 b4 b5 b6 b7) rest
         | b :: rest => updateTable (sliceTable0 (crc.truncate 8 ^^^ b) ^^^ (crc >>> 8)) rest
         | [] => crc) =
        updateTable (sliceTable0 (crc.truncate 8 ^^^ b) ^^^ (crc >>> 8)) rest := by
      cases rest with
      | nil => rfl
      | cons b1 r1 => cases r1 with
        | nil => rfl
        | cons b2 r2 => cases r2 with
          | nil => rfl
          | cons b3 r3 => cases r3 with
            | nil => rfl
            | cons b4 r4 => cases r4 with
              | nil => rfl
              | cons b5 r5 => cases r5 with
                | nil => rfl
                | cons b6 r6 => cases r6 with
                  | nil => rfl
                  | cons b7 r7 => exact absurd rfl (hnot8 b1 b2 b3 b4 b5 b6 b7 r7)
    rw [hmatch, ih, ← crcByte_eq_table0]
    rfl
  | case3 crc => rfl

-- ── 4. GF(2) Matrix-Squaring Zero-Shift Tables (`src/checksum.zig:46-83, 159-164`) ──

/-- GF(2) 32×32 matrix-vector product (`src/checksum.zig:46-55`), accumulating over bits `0..n-1`. -/
def gf2MatrixTimesLoop (mat : Nat → BitVec 32) (vec : BitVec 32) : Nat → BitVec 32
  | 0 => 0#32
  | n + 1 =>
    gf2MatrixTimesLoop mat vec n ^^^ (if vec.getLsbD n then mat n else 0#32)

def gf2MatrixTimes (mat : Nat → BitVec 32) (vec : BitVec 32) : BitVec 32 :=
  gf2MatrixTimesLoop mat vec 32

theorem gf2MatrixTimesLoop_xor (mat : Nat → BitVec 32) (u v : BitVec 32) (n : Nat) :
    gf2MatrixTimesLoop mat (u ^^^ v) n =
      gf2MatrixTimesLoop mat u n ^^^ gf2MatrixTimesLoop mat v n := by
  induction n with
  | zero => simp [gf2MatrixTimesLoop]
  | succ n ih =>
    simp only [gf2MatrixTimesLoop, ih, BitVec.getLsbD_xor]
    cases u.getLsbD n <;> cases v.getLsbD n <;> simp <;> bv_decide

theorem gf2MatrixTimes_xor (mat : Nat → BitVec 32) (u v : BitVec 32) :
    gf2MatrixTimes mat (u ^^^ v) = gf2MatrixTimes mat u ^^^ gf2MatrixTimes mat v :=
  gf2MatrixTimesLoop_xor mat u v 32

theorem gf2MatrixTimesLoop_zero (mat : Nat → BitVec 32) (n : Nat) :
    gf2MatrixTimesLoop mat 0#32 n = 0#32 := by
  induction n with
  | zero => rfl
  | succ n ih =>
    simp only [gf2MatrixTimesLoop, ih, BitVec.getLsbD_zero, Bool.false_eq_true, ↓reduceIte]
    decide

theorem gf2MatrixTimes_zero (mat : Nat → BitVec 32) :
    gf2MatrixTimes mat 0#32 = 0#32 :=
  gf2MatrixTimesLoop_zero mat 32

private theorem one32_getLsbD (k : Nat) : (1#32).getLsbD k = decide (k = 0) := by
  cases k with
  | zero => decide
  | succ k' =>
    simp only [BitVec.getLsbD, BitVec.toNat_ofNat]
    change Nat.testBit 1 (k' + 1) = false
    rw [Nat.testBit_succ]; simp

/-- Decomposition of any 32-bit vector into its `n` low basis vectors `1#32 <<< k`. -/
def lowBitsVec (vec : BitVec 32) : Nat → BitVec 32
  | 0 => 0#32
  | n + 1 => lowBitsVec vec n ^^^ (if vec.getLsbD n then 1#32 <<< n else 0#32)

theorem lowBitsVec_getLsbD (vec : BitVec 32) (n i : Nat) (hi : i < 32) :
    (lowBitsVec vec n).getLsbD i = (decide (i < n) && vec.getLsbD i) := by
  induction n with
  | zero => simp [lowBitsVec]
  | succ n ih =>
    simp only [lowBitsVec, BitVec.getLsbD_xor, ih]
    by_cases hlt : i < n
    · have h1 : i < n + 1 := by omega
      have hbit : (if vec.getLsbD n then (1#32 <<< n) else 0#32).getLsbD i = false := by
        cases vec.getLsbD n with
        | false => simp
        | true =>
          simp only [↓reduceIte, BitVec.getLsbD_shiftLeft, hlt, decide_true, Bool.not_true,
            Bool.false_and, Bool.and_false]
      simp [hlt, h1, hbit]
    · by_cases heq : i = n
      · subst heq
        have hlt1 : i < i + 1 := Nat.lt_succ_self i
        have hnotlt : ¬ (i < i) := Nat.lt_irrefl i
        simp only [hnotlt, hlt1, decide_false, decide_true, Bool.false_and, Bool.true_and,
          Bool.false_xor]
        cases hbi : vec.getLsbD i with
        | false => simp
        | true =>
          simp only [↓reduceIte, BitVec.getLsbD_shiftLeft, hnotlt, decide_false, Bool.not_false,
            Nat.sub_self, one32_getLsbD, hi, decide_true, Bool.and_self]
      · have hnot1 : ¬ (i < n + 1) := by omega
        have hbit : (if vec.getLsbD n then (1#32 <<< n) else 0#32).getLsbD i = false := by
          cases vec.getLsbD n with
          | false => simp
          | true =>
            have hne0 : i - n ≠ 0 := by omega
            simp only [↓reduceIte, BitVec.getLsbD_shiftLeft, one32_getLsbD, hne0, decide_false,
              Bool.and_false]
        simp [hlt, hnot1, hbit]

theorem lowBitsVec_32 (vec : BitVec 32) : lowBitsVec vec 32 = vec := by
  apply BitVec.eq_of_getLsbD_eq
  intro i hi
  rw [lowBitsVec_getLsbD vec 32 i hi]
  simp [hi]

/-- **Linear Representation Theorem**:
    if `f : BitVec 32 → BitVec 32` is GF(2)-linear and `mat b = f (1#32 <<< b)` for all `b < 32`,
    then `gf2MatrixTimes mat vec = f vec` for EVERY `vec : BitVec 32`! -/
theorem gf2MatrixTimes_eq_linear (f : BitVec 32 → BitVec 32) (mat : Nat → BitVec 32)
    (hf0 : f 0#32 = 0#32)
    (hfxor : ∀ u v, f (u ^^^ v) = f u ^^^ f v)
    (hmat : ∀ b < 32, mat b = f (1#32 <<< b))
    (vec : BitVec 32) :
    gf2MatrixTimes mat vec = f vec := by
  have hloop : ∀ n ≤ 32, gf2MatrixTimesLoop mat vec n = f (lowBitsVec vec n) := by
    intro n hn
    induction n with
    | zero => simp [gf2MatrixTimesLoop, lowBitsVec, hf0]
    | succ n ih =>
      simp only [gf2MatrixTimesLoop, lowBitsVec, hfxor, ih (by omega)]
      cases vec.getLsbD n with
      | false => simp [hf0]
      | true => simp [hmat n (by omega)]
  unfold gf2MatrixTimes
  rw [hloop 32 (Nat.le_refl 32), lowBitsVec_32]

/-- `gf2MatrixSquare` (`src/checksum.zig:57-61`). -/
def gf2MatrixSquare (mat : Nat → BitVec 32) : Nat → BitVec 32 :=
  fun i => gf2MatrixTimes mat (mat i)

/-- Exact 1-zero-byte transition matrix `mat` (`src/checksum.zig:68-71`). -/
def matOneZeroByte : Nat → BitVec 32 :=
  fun b =>
    let s : BitVec 32 := 1#32 <<< b
    sliceTable0 (s.truncate 8) ^^^ (s >>> 8)

/-- Iterated matrix squaring (`src/checksum.zig:72`): `log2Bytes` squarings yield `2^log2Bytes` zero bytes! -/
def makeShiftMat : Nat → (Nat → BitVec 32)
  | 0 => matOneZeroByte
  | k + 1 => gf2MatrixSquare (makeShiftMat k)

/-- **Matrix-Squaring Exactness Theorem (`src/checksum.zig:65-72`)**:
    after `k` squarings, `gf2MatrixTimes (makeShiftMat k) v = crcZeros (2 ^ k) v`! -/
theorem makeShiftMat_exact (k : Nat) (v : BitVec 32) :
    gf2MatrixTimes (makeShiftMat k) v = crcZeros (2 ^ k) v := by
  induction k generalizing v with
  | zero =>
    apply gf2MatrixTimes_eq_linear (crcZeros 1) matOneZeroByte
      (crcZeros_zero 1) (crcZeros_xor 1)
    intro b _
    unfold matOneZeroByte crcZeros
    have h := crcByte_eq_table0 (1#32 <<< b) 0#8
    rw [BitVec.xor_zero] at h
    rw [← h]
    unfold crcByte
    have hz : (0#8).zeroExtend 32 = 0#32 := rfl
    rw [hz, BitVec.xor_zero]
  | succ k ih =>
    apply gf2MatrixTimes_eq_linear (crcZeros (2 ^ (k + 1))) (gf2MatrixSquare (makeShiftMat k))
      (crcZeros_zero _) (crcZeros_xor _)
    intro b _
    unfold gf2MatrixSquare
    rw [ih (makeShiftMat k b)]
    have hbasis : makeShiftMat k b = gf2MatrixTimes (makeShiftMat k) (1#32 <<< b) := by
      have h1 : ∀ (m : Nat → BitVec 32) (j : Nat), j < 32 →
          gf2MatrixTimes m (1#32 <<< j) = m j := by
        intro m j hj
        have hstep : ∀ n ≤ 32,
            gf2MatrixTimesLoop m (1#32 <<< j) n = if j < n then m j else 0#32 := by
          intro n hn
          induction n with
          | zero => simp [gf2MatrixTimesLoop]
          | succ n ihn =>
            simp only [gf2MatrixTimesLoop, ihn (by omega)]
            by_cases hlt : j < n
            · have hlt1 : j < n + 1 := by omega
              have hne0 : n - j ≠ 0 := by omega
              have hbit : (1#32 <<< j).getLsbD n = false := by
                simp only [BitVec.getLsbD_shiftLeft, one32_getLsbD, hne0, decide_false, Bool.and_false]
              simp only [hlt, hlt1, hbit, Bool.false_eq_true, ↓reduceIte, BitVec.xor_zero]
            · by_cases heq : j = n
              · subst heq
                have hlt1 : j < j + 1 := Nat.lt_succ_self j
                have hnotlt : ¬ (j < j) := Nat.lt_irrefl j
                have hbit : (1#32 <<< j).getLsbD j = true := by
                  simp only [BitVec.getLsbD_shiftLeft, hnotlt, decide_false, Bool.not_false,
                    Nat.sub_self, one32_getLsbD, hj, decide_true, Bool.and_self]
                simp only [hlt, hlt1, hbit, ↓reduceIte, BitVec.zero_xor]
              · have hnot1 : ¬ (j < n + 1) := by omega
                have hlt' : n < j := by omega
                have hbit : (1#32 <<< j).getLsbD n = false := by
                  simp only [BitVec.getLsbD_shiftLeft, hlt', decide_true, Bool.not_true,
                    Bool.false_and, Bool.and_false]
                simp only [hlt, hnot1, hbit, Bool.false_eq_true, ↓reduceIte, BitVec.xor_zero]
        exact (hstep 32 (Nat.le_refl 32)).trans (by simp [hj])
      exact (h1 (makeShiftMat k) b ‹b < 32›).symm
    rw [hbasis, ih (1#32 <<< b), ← crcZeros_add]
    congr 1; rw [Nat.pow_succ]; omega

/-- 4×256 byte-table lookup `shiftBy(&makeShiftTable(k), crc)` (`src/checksum.zig:73-79, 159-164`). -/
def shiftBy (k : Nat) (crc : BitVec 32) : BitVec 32 :=
  let mat := makeShiftMat k
  gf2MatrixTimes mat ((crc.extractLsb' 0 8).zeroExtend 32) ^^^
  gf2MatrixTimes mat ((crc.extractLsb' 8 8).zeroExtend 32 <<< 8) ^^^
  gf2MatrixTimes mat ((crc.extractLsb' 16 8).zeroExtend 32 <<< 16) ^^^
  gf2MatrixTimes mat ((crc.extractLsb' 24 8).zeroExtend 32 <<< 24)

/-- **4×256 `shiftBy` Exactness Theorem (`src/checksum.zig:65-83, 159-164`)**:
    4 byte lookups + 3 XORs equals shifting the CRC-32C state by `2^k` zero bytes! -/
theorem shiftBy_eq_crcZeros (k : Nat) (crc : BitVec 32) :
    shiftBy k crc = crcZeros (2 ^ k) crc := by
  unfold shiftBy
  dsimp only
  rw [← gf2MatrixTimes_xor, ← gf2MatrixTimes_xor, ← gf2MatrixTimes_xor]
  have hdecomp :
      (crc.extractLsb' 0 8).zeroExtend 32 ^^^
      ((crc.extractLsb' 8 8).zeroExtend 32 <<< 8) ^^^
      ((crc.extractLsb' 16 8).zeroExtend 32 <<< 16) ^^^
      ((crc.extractLsb' 24 8).zeroExtend 32 <<< 24) = crc := by bv_decide
  rw [hdecomp, makeShiftMat_exact]

-- ── 5. 3-Way SSE4.2 & 4-Way ARMv8 Striped Combiners (`src/checksum.zig:261-362`) ──

/-- **3-Way SSE4.2 Striped Combiner Exactness (`src/checksum.zig:261-292`)**:
    applies to BOTH 1024-byte stripes (`k = 10`, `shift_1024`) and 128-byte stripes (`k = 7`, `shift_128`). -/
theorem sse42_stripe3_combine_exact (k : Nat) (init : BitVec 32)
    (s0 s1 s2 : List (BitVec 8))
    (hs1 : s1.length = 2 ^ k) (hs2 : s2.length = 2 ^ k) :
    let c0 := crcBytes init s0
    let c1 := crcBytes 0#32 s1
    let c2 := crcBytes 0#32 s2
    shiftBy k (shiftBy k c0 ^^^ c1) ^^^ c2 = crcBytes init (s0 ++ s1 ++ s2) := by
  dsimp only
  rw [crcBytes_split init (s0 ++ s1) s2, crcBytes_split init s0 s1, hs1, hs2,
      shiftBy_eq_crcZeros, shiftBy_eq_crcZeros]

/-- **4-Way ARMv8 Striped Combiner Exactness (`src/checksum.zig:321-362`)**:
    applies to BOTH 1024-byte stripes (`k = 10`, `shift_1024`) and 128-byte stripes (`k = 7`, `shift_128`). -/
theorem armv8_stripe4_combine_exact (k : Nat) (init : BitVec 32)
    (s0 s1 s2 s3 : List (BitVec 8))
    (hs1 : s1.length = 2 ^ k) (hs2 : s2.length = 2 ^ k) (hs3 : s3.length = 2 ^ k) :
    let c0 := crcBytes init s0
    let c1 := crcBytes 0#32 s1
    let c2 := crcBytes 0#32 s2
    let c3 := crcBytes 0#32 s3
    let m01 := shiftBy k c0 ^^^ c1
    let m012 := shiftBy k m01 ^^^ c2
    shiftBy k m012 ^^^ c3 = crcBytes init (s0 ++ s1 ++ s2 ++ s3) := by
  dsimp only
  rw [crcBytes_split init (s0 ++ s1 ++ s2) s3,
      crcBytes_split init (s0 ++ s1) s2,
      crcBytes_split init s0 s1,
      hs1, hs2, hs3,
      shiftBy_eq_crcZeros, shiftBy_eq_crcZeros, shiftBy_eq_crcZeros]

-- ── 6. Reflected GF(2) Polynomial Multiplier & `shiftPoly` (`src/checksum.zig:85-108`) ──

/-- Reflected GF(2) polynomial product loop (`src/checksum.zig:85-94`). -/
def gf2MulLoop (b : BitVec 32) : Nat → BitVec 32 → BitVec 32 → BitVec 32
  | 0, _, res => res
  | rem + 1, cur, res =>
    let bitSet := ((b >>> rem) &&& 1#32) != 0#32
    let res' := if bitSet then res ^^^ cur else res
    gf2MulLoop b rem (crcBit cur) res'

/-- `gf2MulReflected` (`src/checksum.zig:85-94`). -/
def gf2MulReflected (a b : BitVec 32) : BitVec 32 :=
  gf2MulLoop b 32 a 0#32

private theorem gf2MulLoop_res_xor (b : BitVec 32) (n : Nat) (cur res r : BitVec 32) :
    gf2MulLoop b n cur (res ^^^ r) = gf2MulLoop b n cur res ^^^ r := by
  induction n generalizing cur res with
  | zero => rfl
  | succ n ih =>
    simp only [gf2MulLoop]
    cases (((b >>> n) &&& 1#32) != 0#32) with
    | false => exact ih (crcBit cur) res
    | true =>
      have : (res ^^^ r) ^^^ cur = (res ^^^ cur) ^^^ r := by bv_decide
      rw [this]
      exact ih (crcBit cur) (res ^^^ cur)

private theorem gf2MulLoop_crcBit_cur (b : BitVec 32) (n : Nat) (cur res : BitVec 32) :
    gf2MulLoop b n (crcBit cur) (crcBit res) = crcBit (gf2MulLoop b n cur res) := by
  induction n generalizing cur res with
  | zero => rfl
  | succ n ih =>
    simp only [gf2MulLoop]
    cases (((b >>> n) &&& 1#32) != 0#32) with
    | false => exact ih (crcBit cur) res
    | true => rw [← crcBit_xor]; exact ih (crcBit cur) (res ^^^ cur)

theorem gf2MulReflected_crcBit_left (a b : BitVec 32) :
    gf2MulReflected (crcBit a) b = crcBit (gf2MulReflected a b) := by
  unfold gf2MulReflected
  have h := gf2MulLoop_crcBit_cur b 32 a 0#32
  rw [crcBit_zero] at h
  exact h

theorem gf2MulReflected_crcBits_left (n : Nat) (a b : BitVec 32) :
    gf2MulReflected (crcBits n a) b = crcBits n (gf2MulReflected a b) := by
  induction n generalizing a with
  | zero => rfl
  | succ n ih =>
    simp only [crcBits]
    rw [ih (crcBit a), gf2MulReflected_crcBit_left]

private theorem gf2MulLoop_xor_left (b : BitVec 32) (n : Nat) (a1 a2 r1 r2 : BitVec 32) :
    gf2MulLoop b n (a1 ^^^ a2) (r1 ^^^ r2) =
      gf2MulLoop b n a1 r1 ^^^ gf2MulLoop b n a2 r2 := by
  induction n generalizing a1 a2 r1 r2 with
  | zero => rfl
  | succ n ih =>
    simp only [gf2MulLoop, crcBit_xor]
    cases (((b >>> n) &&& 1#32) != 0#32) with
    | false => exact ih (crcBit a1) (crcBit a2) r1 r2
    | true =>
      have : (r1 ^^^ r2) ^^^ (a1 ^^^ a2) = (r1 ^^^ a1) ^^^ (r2 ^^^ a2) := by bv_decide
      rw [this]
      exact ih (crcBit a1) (crcBit a2) (r1 ^^^ a1) (r2 ^^^ a2)

theorem gf2MulReflected_xor_left (a1 a2 b : BitVec 32) :
    gf2MulReflected (a1 ^^^ a2) b = gf2MulReflected a1 b ^^^ gf2MulReflected a2 b := by
  unfold gf2MulReflected
  have h := gf2MulLoop_xor_left b 32 a1 a2 0#32 0#32
  have h0 : 0#32 ^^^ 0#32 = 0#32 := by decide
  rw [h0] at h
  exact h

private theorem gf2MulLoop_xor_right (b1 b2 : BitVec 32) (n : Nat) (cur r1 r2 : BitVec 32) :
    gf2MulLoop (b1 ^^^ b2) n cur (r1 ^^^ r2) =
      gf2MulLoop b1 n cur r1 ^^^ gf2MulLoop b2 n cur r2 := by
  induction n generalizing cur r1 r2 with
  | zero => rfl
  | succ n ih =>
    simp only [gf2MulLoop]
    have hbit : (((b1 ^^^ b2) >>> n) &&& 1#32 != 0#32) =
        (((b1 >>> n) &&& 1#32 != 0#32) ^^ ((b2 >>> n) &&& 1#32 != 0#32)) := by
      have hsh : ((b1 ^^^ b2) >>> n) &&& 1#32 =
          ((b1 >>> n) &&& 1#32) ^^^ ((b2 >>> n) &&& 1#32) := by
        apply BitVec.eq_of_getLsbD_eq
        intro i hi
        simp only [BitVec.getLsbD_and, BitVec.getLsbD_ushiftRight, BitVec.getLsbD_xor]
        cases (1#32).getLsbD i <;> simp
      rw [hsh]
      have hle : ∀ x : BitVec 32, (x &&& 1#32) = 0#32 ∨ (x &&& 1#32) = 1#32 := by
        intro x; bv_decide
      rcases hle (b1 >>> n) with h1 | h1 <;> rcases hle (b2 >>> n) with h2 | h2 <;>
        rw [h1, h2] <;> decide
    rw [hbit]
    cases ((b1 >>> n) &&& 1#32 != 0#32) <;> cases ((b2 >>> n) &&& 1#32 != 0#32)
    · exact ih (crcBit cur) r1 r2
    · have : (r1 ^^^ r2) ^^^ cur = r1 ^^^ (r2 ^^^ cur) := by bv_decide
      simp only [Bool.false_xor, Bool.false_eq_true, ↓reduceIte, this]
      exact ih (crcBit cur) r1 (r2 ^^^ cur)
    · have : (r1 ^^^ r2) ^^^ cur = (r1 ^^^ cur) ^^^ r2 := by bv_decide
      simp only [Bool.true_xor, ↓reduceIte, this]
      exact ih (crcBit cur) (r1 ^^^ cur) r2
    · have : r1 ^^^ r2 = (r1 ^^^ cur) ^^^ (r2 ^^^ cur) := by bv_decide
      simp only [Bool.true_xor, ↓reduceIte, this]
      exact ih (crcBit cur) (r1 ^^^ cur) (r2 ^^^ cur)

theorem gf2MulReflected_xor_right (a b1 b2 : BitVec 32) :
    gf2MulReflected a (b1 ^^^ b2) = gf2MulReflected a b1 ^^^ gf2MulReflected a b2 := by
  unfold gf2MulReflected
  have h := gf2MulLoop_xor_right b1 b2 32 a 0#32 0#32
  have h0 : 0#32 ^^^ 0#32 = 0#32 := by decide
  rw [h0] at h
  exact h

/-- `((b >>> m) &&& 1 != 0) = b.getLsbD m` for `m < 32`. -/
private theorem bit_test_eq_getLsbD (b : BitVec 32) (m : Nat) :
    (((b >>> m) &&& 1#32) != 0#32) = b.getLsbD m := by
  have h1 : (b >>> m) &&& 1#32 = if b.getLsbD m then 1#32 else 0#32 := by
    apply BitVec.eq_of_getLsbD_eq
    intro i hi
    simp only [BitVec.getLsbD_and, BitVec.getLsbD_ushiftRight, one32_getLsbD]
    cases i with
    | zero =>
      cases hb : b.getLsbD m <;> simp
    | succ i' =>
      cases hb : b.getLsbD m <;> simp
  rw [h1]
  cases b.getLsbD m <;> decide

theorem gf2MulReflected_one_right (a : BitVec 32) :
    gf2MulReflected a (1#32 <<< 31) = a := by
  unfold gf2MulReflected
  have hzero_loop : ∀ n cur res, (∀ i < n, (((1#32 <<< 31) >>> i) &&& 1#32 != 0#32) = false) →
      gf2MulLoop (1#32 <<< 31) n cur res = res := by
    intro n cur res hall
    induction n generalizing cur with
    | zero => rfl
    | succ n ih =>
      rw [gf2MulLoop]
      simp only [hall n (Nat.lt_succ_self n), Bool.false_eq_true, ↓reduceIte]
      exact ih (crcBit cur) (fun i hi => hall i (by omega))
  rw [gf2MulLoop]
  have h31 : (((1#32 <<< 31) >>> 31) &&& 1#32 != 0#32) = true := by
    rw [bit_test_eq_getLsbD]; decide
  simp only [h31, ↓reduceIte]
  rw [hzero_loop 31]
  · exact BitVec.zero_xor
  · intro i hi
    rw [bit_test_eq_getLsbD, BitVec.getLsbD_shiftLeft]
    simp [hi]

theorem gf2MulReflected_x_right (a : BitVec 32) :
    gf2MulReflected a (1#32 <<< 30) = crcBit a := by
  unfold gf2MulReflected
  have hzero_loop : ∀ n cur res, (∀ i < n, (((1#32 <<< 30) >>> i) &&& 1#32 != 0#32) = false) →
      gf2MulLoop (1#32 <<< 30) n cur res = res := by
    intro n cur res hall
    induction n generalizing cur with
    | zero => rfl
    | succ n ih =>
      rw [gf2MulLoop]
      simp only [hall n (Nat.lt_succ_self n), Bool.false_eq_true, ↓reduceIte]
      exact ih (crcBit cur) (fun i hi => hall i (by omega))
  rw [gf2MulLoop]
  have h31 : (((1#32 <<< 30) >>> 31) &&& 1#32 != 0#32) = false := by
    rw [bit_test_eq_getLsbD]; decide
  simp only [h31, Bool.false_eq_true, ↓reduceIte]
  rw [gf2MulLoop]
  have h30 : (((1#32 <<< 30) >>> 30) &&& 1#32 != 0#32) = true := by
    rw [bit_test_eq_getLsbD]; decide
  simp only [h30, ↓reduceIte]
  rw [hzero_loop 30]
  · exact BitVec.zero_xor
  · intro i hi
    rw [bit_test_eq_getLsbD, BitVec.getLsbD_shiftLeft]
    simp [hi]

/-- `crcBit (1 <<< (k + 1)) = 1 <<< k` for all `k < 31` (LSB is 0 so `poly` is not XORed). -/
private theorem crcBit_basis_succ (k : Nat) (hk : k < 31) :
    crcBit (1#32 <<< (k + 1)) = 1#32 <<< k := by
  unfold crcBit
  have hlsb : (1#32 <<< (k + 1)) &&& 1#32 = 0#32 := by
    apply BitVec.eq_of_getLsbD_eq
    intro i hi
    simp only [BitVec.getLsbD_and, BitVec.getLsbD_shiftLeft, one32_getLsbD, BitVec.getLsbD_zero]
    cases i with
    | zero => simp
    | succ _ => simp
  rw [hlsb]
  simp only [bne_self_eq_false, Bool.false_eq_true, ↓reduceIte]
  apply BitVec.eq_of_getLsbD_eq
  intro i hi
  simp only [BitVec.getLsbD_ushiftRight, BitVec.getLsbD_shiftLeft, one32_getLsbD]
  by_cases hlt : i < k
  · simp [hlt]; omega
  · by_cases heq : i = k
    · subst heq
      have hnot0 : ¬ (i < i) := Nat.lt_irrefl _
      simp [hnot0, hi]; omega
    · have hne0 : i - k ≠ 0 := by omega
      simp [hlt, hne0]; omega

/-- `crcBits m (1 <<< 31) = 1 <<< (31 - m)` for all `m ≤ 31`. -/
theorem crcBits_basis_top (m : Nat) (hm : m ≤ 31) :
    crcBits m (1#32 <<< 31) = 1#32 <<< (31 - m) := by
  induction m with
  | zero => rfl
  | succ m ih =>
    have hstep : crcBits (m + 1) (1#32 <<< 31) = crcBit (crcBits m (1#32 <<< 31)) := by
      rw [crcBits_add]; rfl
    rw [hstep, ih (by omega)]
    have heq : 31 - m = (31 - (m + 1)) + 1 := by omega
    rw [heq]
    exact crcBit_basis_succ (31 - (m + 1)) (by omega)

/-- Left identity of `gf2MulReflected`: `gf2MulReflected (1 <<< 31) b = b`. -/
theorem gf2MulReflected_one_left (b : BitVec 32) :
    gf2MulReflected (1#32 <<< 31) b = b := by
  have hloop : ∀ n ≤ 32, ∀ res : BitVec 32,
      gf2MulLoop b n (1#32 <<< (n - 1)) res = res ^^^ lowBitsVec b n := by
    intro n hn
    induction n with
    | zero =>
      intro res
      simp only [gf2MulLoop, lowBitsVec, BitVec.xor_zero]
    | succ m ih =>
      intro res
      simp only [gf2MulLoop, Nat.add_sub_cancel, bit_test_eq_getLsbD, lowBitsVec]
      cases m with
      | zero =>
        simp only [gf2MulLoop, lowBitsVec, BitVec.zero_xor]
        cases b.getLsbD 0 <;> simp [BitVec.xor_zero]
      | succ m' =>
        rw [crcBit_basis_succ m' (by omega)]
        have hrec := ih (by omega)
          (if b.getLsbD (m' + 1) then res ^^^ (1#32 <<< (m' + 1)) else res)
        simp only [Nat.add_sub_cancel] at hrec
        rw [hrec]
        cases b.getLsbD (m' + 1) <;> simp only [↓reduceIte, BitVec.xor_zero, Bool.false_eq_true]
        rw [BitVec.xor_assoc, BitVec.xor_comm (1#32 <<< (m' + 1)) _, ← BitVec.xor_assoc]
  unfold gf2MulReflected
  have h32 := hloop 32 (Nat.le_refl 32) 0#32
  rw [lowBitsVec_32, BitVec.zero_xor] at h32
  exact h32

/-- Core algebraic identity: multiplying on the right by `crcBit b` equals `crcBit` of the product!
    Proved purely algebraically from `gf2MulReflected_one_left` and `crcBits_basis_top`. -/
theorem gf2MulReflected_crcBit_right (a b : BitVec 32) :
    gf2MulReflected a (crcBit b) = crcBit (gf2MulReflected a b) := by
  have hbasis : ∀ i < 32,
      gf2MulReflected (1#32 <<< i) (crcBit b) = crcBit (gf2MulReflected (1#32 <<< i) b) := by
    intro i hi
    have hbi : 1#32 <<< i = crcBits (31 - i) (1#32 <<< 31) := by
      rw [crcBits_basis_top (31 - i) (by omega)]
      congr 1; omega
    rw [hbi, gf2MulReflected_crcBits_left, gf2MulReflected_crcBits_left,
        gf2MulReflected_one_left, gf2MulReflected_one_left]
    have hcomm : crcBits (31 - i) (crcBit b) = crcBit (crcBits (31 - i) b) := by
      calc crcBits (31 - i) (crcBit b) = crcBits (1 + (31 - i)) b := (crcBits_add 1 (31 - i) b).symm
        _ = crcBits ((31 - i) + 1) b := by congr 1; omega
        _ = crcBit (crcBits (31 - i) b) := by rw [crcBits_add]; rfl
    exact hcomm
  have hzero : ∀ y, gf2MulReflected 0#32 y = 0#32 := by
    intro y
    unfold gf2MulReflected
    have h0 : ∀ m, gf2MulLoop y m 0#32 0#32 = 0#32 := by
      intro m
      induction m with
      | zero => rfl
      | succ m ihm =>
        simp only [gf2MulLoop, crcBit_zero]
        cases (((y >>> m) &&& 1#32) != 0#32) <;> simp [ihm]
    exact h0 32
  have hloop_a : ∀ n ≤ 32,
      gf2MulReflected (lowBitsVec a n) (crcBit b) =
        crcBit (gf2MulReflected (lowBitsVec a n) b) := by
    intro n hn
    induction n with
    | zero =>
      simp only [lowBitsVec, hzero, crcBit_zero]
    | succ n ih =>
      simp only [lowBitsVec, gf2MulReflected_xor_left, crcBit_xor, ih (by omega)]
      cases a.getLsbD n with
      | false => simp [hzero, crcBit_zero]
      | true =>
        simp only [↓reduceIte]
        rw [hbasis n (by omega)]
  rw [← lowBitsVec_32 a]
  exact hloop_a 32 (Nat.le_refl 32)

theorem gf2MulReflected_crcBits_right (n : Nat) (a b : BitVec 32) :
    gf2MulReflected a (crcBits n b) = crcBits n (gf2MulReflected a b) := by
  induction n generalizing b with
  | zero => rfl
  | succ n ih =>
    simp only [crcBits]
    rw [ih (crcBit b), gf2MulReflected_crcBit_right]

/-- `shiftPoly` binary exponentiation (`src/checksum.zig:98-108`). -/
def shiftPolyLoop (res base : BitVec 32) : Nat → BitVec 32
  | 0 => res
  | e + 1 =>
    let res' := if (e + 1) % 2 = 1 then gf2MulReflected res base else res
    shiftPolyLoop res' (gf2MulReflected base base) ((e + 1) / 2)
termination_by e => e

def shiftPoly (exp : Nat) : BitVec 32 :=
  shiftPolyLoop (1#32 <<< 31) (1#32 <<< 30) exp

theorem shiftPolyLoop_eq (e m k : Nat) :
    shiftPolyLoop (crcBits m (1#32 <<< 31)) (crcBits k (1#32 <<< 31)) e =
      crcBits (m + e * k) (1#32 <<< 31) := by
  induction e using Nat.strongRecOn generalizing m k with
  | _ e ih =>
    cases e with
    | zero => simp [shiftPolyLoop]
    | succ e' =>
      have hpos : e' + 1 > 0 := Nat.succ_pos e'
      have hlt : (e' + 1) / 2 < e' + 1 := Nat.div_lt_self hpos (by decide)
      unfold shiftPolyLoop
      have hsq : gf2MulReflected (crcBits k (1#32 <<< 31)) (crcBits k (1#32 <<< 31)) =
          crcBits (2 * k) (1#32 <<< 31) := by
        rw [gf2MulReflected_crcBits_right, gf2MulReflected_one_right, ← crcBits_add]
        congr 1; omega
      rw [hsq]
      by_cases hodd : (e' + 1) % 2 = 1
      · simp only [hodd, ↓reduceIte]
        have hmul : gf2MulReflected (crcBits m (1#32 <<< 31)) (crcBits k (1#32 <<< 31)) =
            crcBits (m + k) (1#32 <<< 31) := by
          rw [gf2MulReflected_crcBits_right, gf2MulReflected_one_right, ← crcBits_add]
        rw [hmul, ih ((e' + 1) / 2) hlt (m + k) (2 * k)]
        congr 1
        have hdiv : e' + 1 = 2 * ((e' + 1) / 2) + 1 := by omega
        calc m + k + (e' + 1) / 2 * (2 * k)
            = m + (2 * ((e' + 1) / 2) * k + k) := by
                have h2 : (e' + 1) / 2 * (2 * k) = 2 * ((e' + 1) / 2) * k := by ac_rfl
                rw [h2]; omega
          _ = m + (2 * ((e' + 1) / 2) + 1) * k := by rw [Nat.add_mul, Nat.one_mul]
          _ = m + (e' + 1) * k := by rw [← hdiv]
      · simp only [hodd, ↓reduceIte]
        rw [ih ((e' + 1) / 2) hlt m (2 * k)]
        congr 1
        have hdiv : e' + 1 = 2 * ((e' + 1) / 2) := by omega
        calc m + (e' + 1) / 2 * (2 * k)
            = m + 2 * ((e' + 1) / 2) * k := by
                have h2 : (e' + 1) / 2 * (2 * k) = 2 * ((e' + 1) / 2) * k := by ac_rfl
                rw [h2]
          _ = m + (e' + 1) * k := by rw [← hdiv]

/-- **Master `shiftPoly` Exactness Theorem (`src/checksum.zig:98-108`)**:
    for EVERY exponent `exp : Nat`, `shiftPoly exp = crcBits exp (1#32 <<< 31)` (the exact
    reflected polynomial `x^exp mod CRC32C(x)`), and multiplying any CRC state `a` by
    `shiftPoly exp` equals shifting `a` by `exp` zero bits! -/
theorem shiftPoly_exact (exp : Nat) :
    shiftPoly exp = crcBits exp (1#32 <<< 31) ∧
    (∀ a : BitVec 32, gf2MulReflected a (shiftPoly exp) = crcBits exp a) := by
  have h1 : crcBits 0 (1#32 <<< 31) = 1#32 <<< 31 := rfl
  have hx : crcBits 1 (1#32 <<< 31) = 1#32 <<< 30 := by decide
  have hsp : shiftPoly exp = crcBits exp (1#32 <<< 31) := by
    have h := shiftPolyLoop_eq exp 0 1
    rw [h1, hx, Nat.zero_add, Nat.mul_one] at h
    exact h
  refine ⟨hsp, fun a => ?_⟩
  rw [hsp, gf2MulReflected_crcBits_right, gf2MulReflected_one_right]

end Pcodec.Checksum
