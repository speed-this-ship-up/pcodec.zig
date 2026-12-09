/-!
# Pco Format Constants, Number Types, Versions, and Wire Invariants

Formalizes `src/constants.zig`, `src/number.zig` (enum metadata),
`src/meta/format_version.zig`, and `OffsetRead` width classes from
`src/decompress/latent.zig`.
-/

namespace Pcodec

-- ── Wire field widths (`src/constants.zig`) ────────────────────────────────

def bitsToEncodeAnsSizeLog : Nat := 4
def bitsToEncodeModeVariant : Nat := 4
def bitsToEncodeDeltaEncodingVariant : Nat := 4
def bitsToEncodeDeltaEncodingOrder : Nat := 3
def bitsToEncodeDeltaConvQuantization : Nat := 5
def bitsToEncodeDeltaConvNWeights : Nat := 5
def bitsToEncodeDeltaLookbackWindowNLog : Nat := 5
def bitsToEncodeDeltaLookbackStateNLog : Nat := 4
def bitsToEncodeNBins : Nat := 15
def bitsToEncodeQuantizeK : Nat := 8
def bitsToEncodeDictLen : Nat := 25

-- ── Format invariants (`src/constants.zig`) ────────────────────────────────

def ansInterleaving : Nat := 4
def fullBatchN : Nat := 256
def maxEntries : Nat := 1 <<< 24
def maxAnsBits : Nat := 14
def maxConsecutiveDeltaOrder : Nat := 7
def maxConv1DeltaOrder : Nat := 32
def maxConv1DeltaQuantization : Nat := (1 <<< bitsToEncodeDeltaConvQuantization) - 1
def maxDeltaLookbackWindowNLog : Nat := 24
def maxLatentBits : Nat := 64
def overshootPadding : Nat := 16

def maxBatchLatentVarSize : Nat :=
  (fullBatchN * (maxAnsBits + maxLatentBits) + 7) / 8 + overshootPadding

/-- Compile-time assertions from `src/constants.zig:72-79`. -/
theorem comptime_invariants :
    ansInterleaving * maxAnsBits ≤ 57 ∧
    (1 <<< bitsToEncodeDeltaEncodingOrder) > maxConsecutiveDeltaOrder ∧
    (1 <<< bitsToEncodeDeltaConvNWeights) ≥ maxConv1DeltaOrder ∧
    (1 <<< bitsToEncodeDictLen) > maxEntries ∧
    (1 <<< bitsToEncodeNBins) > (1 <<< maxAnsBits) := by
  decide

/-- Single 64-bit load fits all 4 interleaved tANS reads from any byte offset `shift < 8`. -/
theorem ans_interleaved_fits_u64 (shift : Nat) (hshift : shift < 8) :
    shift + ansInterleaving * maxAnsBits ≤ 64 := by
  unfold ansInterleaving maxAnsBits
  omega

/-- `maxBatchLatentVarSize` equals 2512 bytes. -/
theorem maxBatchLatentVarSize_val : maxBatchLatentVarSize = 2512 := by
  decide

-- ── Latent and Number types (`src/number.zig`) ─────────────────────────────

inductive LatentType where
  | u8 | u16 | u32 | u64
  deriving DecidableEq, Repr

namespace LatentType

def tag : LatentType → Nat
  | .u8 => 0
  | .u16 => 1
  | .u32 => 2
  | .u64 => 3

def bits : LatentType → Nat
  | .u8 => 8
  | .u16 => 16
  | .u32 => 32
  | .u64 => 64

def byteSize : LatentType → Nat
  | .u8 => 1
  | .u16 => 2
  | .u32 => 4
  | .u64 => 8

theorem bits_eq_shift (l : LatentType) : l.bits = 8 <<< l.tag := by
  cases l <;> rfl

theorem byteSize_eq_shift (l : LatentType) : l.byteSize = 1 <<< l.tag := by
  cases l <;> rfl

theorem bits_eq_eight_mul_byteSize (l : LatentType) : l.bits = 8 * l.byteSize := by
  cases l <;> rfl

/-- `bitsToEncodeOffsetBits(L) = log2(bits(L)) + 1` (`src/bits.zig:35-37`). -/
def bitsToEncodeOffsetBits : LatentType → Nat
  | .u8 => 4
  | .u16 => 5
  | .u32 => 6
  | .u64 => 7

/-- Every valid offset width `0..=bits(L)` fits in `bitsToEncodeOffsetBits(L)` bits. -/
theorem offsetBits_fits (l : LatentType) :
    l.bits < 1 <<< l.bitsToEncodeOffsetBits := by
  cases l <;> decide

end LatentType

inductive NumberType where
  | u32 | u64 | i32 | i64 | f32 | f64 | u16 | i16 | f16 | u8 | i8
  deriving DecidableEq, Repr

namespace NumberType

def toByte : NumberType → UInt8
  | .u32 => 1
  | .u64 => 2
  | .i32 => 3
  | .i64 => 4
  | .f32 => 5
  | .f64 => 6
  | .u16 => 7
  | .i16 => 8
  | .f16 => 9
  | .u8  => 10
  | .i8  => 11

def fromByte (b : UInt8) : Option NumberType :=
  match b.toNat with
  | 1  => some .u32
  | 2  => some .u64
  | 3  => some .i32
  | 4  => some .i64
  | 5  => some .f32
  | 6  => some .f64
  | 7  => some .u16
  | 8  => some .i16
  | 9  => some .f16
  | 10 => some .u8
  | 11 => some .i8
  | _  => none

def latentType : NumberType → LatentType
  | .u8 | .i8 => .u8
  | .u16 | .i16 | .f16 => .u16
  | .u32 | .i32 | .f32 => .u32
  | .u64 | .i64 | .f64 => .u64

def isFloat : NumberType → Bool
  | .f16 | .f32 | .f64 => true
  | _ => false

def isSignedInt : NumberType → Bool
  | .i8 | .i16 | .i32 | .i64 => true
  | _ => false

def isUnsignedInt : NumberType → Bool
  | .u8 | .u16 | .u32 | .u64 => true
  | _ => false

def precisionBits : NumberType → Nat
  | .f16 => 10
  | .f32 => 23
  | .f64 => 52
  | _ => 0

theorem fromByte_toByte (t : NumberType) : fromByte (toByte t) = some t := by
  cases t <;> rfl

theorem toByte_fromByte {b : UInt8} {t : NumberType} (h : fromByte b = some t) :
    toByte t = b := by
  cases b with
  | ofBitVec bv =>
    have hb : bv.toNat < 256 := bv.isLt
    unfold fromByte at h
    simp only [UInt8.toNat] at h
    split at h <;> cases h <;> (apply UInt8.eq_of_toBitVec_eq; apply BitVec.eq_of_toNat_eq; simp_all [toByte])

/-- The standalone termination byte `0` is never a valid `NumberType`. -/
theorem fromByte_zero : fromByte 0 = none := rfl

theorem fromByte_none_iff (b : UInt8) :
    fromByte b = none ↔ b.toNat = 0 ∨ b.toNat > 11 := by
  unfold fromByte
  constructor
  · intro h
    by_cases h0 : b.toNat = 0
    · exact Or.inl h0
    · by_cases h11 : b.toNat ≤ 11
      · have : b.toNat = 1 ∨ b.toNat = 2 ∨ b.toNat = 3 ∨ b.toNat = 4 ∨ b.toNat = 5 ∨
               b.toNat = 6 ∨ b.toNat = 7 ∨ b.toNat = 8 ∨ b.toNat = 9 ∨ b.toNat = 10 ∨ b.toNat = 11 := by omega
        rcases this with h1 | h1 | h1 | h1 | h1 | h1 | h1 | h1 | h1 | h1 | h1 <;> simp [h1] at h
      · exact Or.inr (by omega)
  · intro h
    rcases h with h0 | h12
    · simp [h0]
    · split <;> first | omega | rfl

end NumberType

-- ── FormatVersion (`src/meta/format_version.zig`) ──────────────────────────

structure FormatVersion where
  major : UInt8
  minor : UInt8
  deriving DecidableEq, Repr

namespace FormatVersion

def extensionBit : UInt8 := 0x80
def extensionRevision : UInt8 := 1
def current : FormatVersion := ⟨4, 1⟩
def extended : FormatVersion := ⟨4, extensionBit ||| extensionRevision⟩

def isExtended (v : FormatVersion) : Bool :=
  v.major == current.major && (v.minor &&& extensionBit != 0)

def isKnownRevision (b : UInt8) : Bool :=
  let rev := b &&& (~~~extensionBit)
  rev ≥ 1 && rev ≤ extensionRevision

def supportsDeltaVariants (v : FormatVersion) : Bool :=
  v.major ≥ 3

def usedOldGcds (v : FormatVersion) : Bool :=
  v.major == 0

theorem current_not_extended : current.isExtended = false := by decide
theorem extended_is_extended : extended.isExtended = true := by decide
theorem extended_known_revision : isKnownRevision extended.minor = true := by decide
theorem rev0_rejected : isKnownRevision extensionBit = false := by decide

end FormatVersion

-- ── OffsetRead classes (`src/decompress/latent.zig:77-139`) ────────────────

inductive OffsetRead where
  | none
  | bits7
  | bits14
  | bits19
  | bits25
  | bits57
  | bits64
  | sparse57
  | sparse64
  deriving DecidableEq, Repr

namespace OffsetRead

def choose (maxOffsetBits : Nat) : OffsetRead :=
  if maxOffsetBits == 0 then .none
  else if maxOffsetBits ≤ 7 then .bits7
  else if maxOffsetBits ≤ 14 then .bits14
  else if maxOffsetBits ≤ 19 then .bits19
  else if maxOffsetBits ≤ 25 then .bits25
  else if maxOffsetBits ≤ 57 then .bits57
  else .bits64

def groupLen : OffsetRead → Nat
  | .bits7 => 8
  | .bits14 => 4
  | .bits19 => 3
  | .bits25 => 2
  | _ => 1

def maxWidth : OffsetRead → Nat
  | .none => 0
  | .bits7 => 7
  | .bits14 => 14
  | .bits19 => 19
  | .bits25 => 25
  | .bits57 | .sparse57 => 57
  | .bits64 | .sparse64 => 64

/-- Every single-load offset class fits `groupLen` consecutive offsets of width
    `maxWidth` plus up to 7 leading bit-offset bits inside one 64-bit load
    (`src/decompress/latent.zig:1028-1033`). -/
theorem single_load_group_fits_u64 (r : OffsetRead)
    (hr : r ≠ .bits64 ∧ r ≠ .sparse64) :
    r.groupLen * r.maxWidth + 7 ≤ 64 := by
  cases r <;> simp_all [groupLen, maxWidth]

/-- `readOffsetsSimdNarrow` 16-byte load bounds (`src/decompress/latent.zig:894-955`):
    - `bits7`: 8 offsets of ≤ 7 bits + 7 leading bits ≤ 63 < 128, each spans ≤ 2 bytes.
    - `bits14/19/25`: 4 offsets of ≤ 25 bits + 7 leading bits ≤ 107 ≤ 128, each spans ≤ 4 bytes. -/
theorem simd_narrow_bits7_fits_u16 (shift width : Nat) (hs : shift < 8) (hw : width ≤ 7) :
    shift + width ≤ 16 := by omega

theorem simd_narrow_bits25_fits_u32 (shift width : Nat) (hs : shift < 8) (hw : width ≤ 25) :
    shift + width ≤ 32 := by omega

theorem simd_narrow_4x25_fits_16bytes (shift : Nat) (hs : shift < 8) :
    shift + 4 * 25 ≤ 128 := by omega

/-- `choose` always selects a class whose `maxWidth` covers `w` (for `w ≤ 64`). -/
theorem choose_covers (w : Nat) (hw : w ≤ 64) : w ≤ (choose w).maxWidth := by
  unfold choose
  split
  · simp_all [maxWidth]
  · split
    · simp_all [maxWidth]
    · split
      · simp_all [maxWidth]
      · split
        · simp_all [maxWidth]
        · split
          · simp_all [maxWidth]
          · split <;> simp_all [maxWidth]

end OffsetRead

/-- `BitWriter.groupFor` (`src/io/bit_writer.zig:409-416`) always produces a group
    whose total bit width is at most 56 when `maxWidth ≤ 56`. -/
def bitWriterGroupFor (maxWidth : Nat) : Nat :=
  if maxWidth ≤ 7 then 8
  else if maxWidth ≤ 14 then 4
  else if maxWidth ≤ 28 then 2
  else 1

theorem bitWriterGroupFor_fits_56 (maxWidth : Nat) (h : maxWidth ≤ 56) :
    bitWriterGroupFor maxWidth * maxWidth ≤ 56 := by
  unfold bitWriterGroupFor
  split <;> try omega
  split <;> try omega
  split <;> omega

end Pcodec
