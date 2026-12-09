import Pcodec.Constants

/-!
# Container, Paging, Concurrency Determinism, and Memory-Pool Verification

Formalizes and verifies the container and runtime invariants of `pcodec.zig`:
1. **`src/chunk_index.zig`**:
   - `Index.check` monotonicity & framing invariants (`lines 162-182`).
   - Exactness & uniqueness of `Index.chunkOf` binary search (`lines 146-155`).
   - `Builder` → `Index.check` acceptance roundtrip (`lines 56-77`).
2. **`src/chunk_config.zig`**:
   - `PagingSpec.equal_pages_up_to` exact sum, minimality, bounds `1 ≤ page ≤ maxPageN`,
     and balance `|p_i - p_j| ≤ 1` (`lines 111-133`).
3. **`src/decisions.zig`**:
   - `DecisionLog` depth-1 acyclic dependency DAG (`hintSource`), reserve capacity bounds
     (`record`/`ready`/`hint` out-of-bounds freedom), and thread-count/schedule-order
     determinism (`lines 18-79`).
4. **`src/work_memory.zig`**:
   - `Region.release` 4-way extent coalescing preserves sortedness, strict non-adjacency
     (`e[i].end < e[i+1].start`), positive lengths, exact free-byte conservation, and
     length bound `≤ es.length + 1` (`lines 47-117`).
-/

namespace Pcodec.Container

-- ── 1. Standalone Chunk Index (`src/chunk_index.zig`) ──────────────────────

abbrev maxChunkN : Nat := 2 ^ 24
abbrev minChunkSize : Nat := 4

structure IndexEntry where
  offset : Nat
  first : Nat
  deriving DecidableEq, Repr, Inhabited

/-- Checked chunk index invariant (`src/chunk_index.zig:162-182`):
    `entries` has `chunkCount + 1` entries starting at `(headerEnd, 0)`, strictly increasing
    in both offset (by `≥ 4`) and first number (by `1..2^24`), ending right before the
    termination byte at `indexStart - 1`. -/
structure ValidIndex where
  headerEnd : Nat
  indexStart : Nat
  entries : Array IndexEntry
  hsize : 1 ≤ entries.size
  hfirst : entries[0]! = ⟨headerEnd, 0⟩
  hstep : ∀ i, i + 1 < entries.size →
    entries[i]!.offset + minChunkSize ≤ entries[i + 1]!.offset ∧
    entries[i]!.first < entries[i + 1]!.first ∧
    entries[i + 1]!.first - entries[i]!.first ≤ maxChunkN
  hlast : entries[entries.size - 1]!.offset + 1 = indexStart

namespace ValidIndex

def chunkCount (idx : ValidIndex) : Nat :=
  idx.entries.size - 1

def numberCount (idx : ValidIndex) : Nat :=
  idx.entries[idx.chunkCount]!.first

theorem first_strict_mono (idx : ValidIndex) (a b : Nat) (hab : a < b) (hb : b < idx.entries.size) :
    idx.entries[a]!.first < idx.entries[b]!.first := by
  have hstep : ∀ d, a + d + 1 < idx.entries.size →
      idx.entries[a]!.first < idx.entries[a + d + 1]!.first := by
    intro d
    induction d with
    | zero =>
      intro hlt
      exact (idx.hstep a hlt).2.1
    | succ d ih =>
      intro hlt
      have h1 := ih (by omega)
      have h2 := (idx.hstep (a + d + 1) (by omega)).2.1
      have heq : a + (d + 1) + 1 = (a + d + 1) + 1 := by omega
      rw [heq]
      exact Nat.lt_trans h1 h2
  have := hstep (b - a - 1) (by omega)
  have heq : a + (b - a - 1) + 1 = b := by omega
  rw [heq] at this
  exact this

/-- Exact binary search loop of `Index.chunkOf` (`src/chunk_index.zig:146-155`). -/
def chunkOfLoop (entries : Array IndexEntry) (number lo hi : Nat) : Nat :=
  if h : hi - lo > 1 then
    let mid := lo + (hi - lo) / 2
    if entries[mid]!.first ≤ number then
      chunkOfLoop entries number mid hi
    else
      chunkOfLoop entries number lo mid
  else
    lo
termination_by hi - lo

def chunkOf (idx : ValidIndex) (number : Nat) : Nat :=
  chunkOfLoop idx.entries number 0 idx.chunkCount

theorem chunkOfLoop_invariant (entries : Array IndexEntry) (number lo hi : Nat)
    (hlt : lo < hi)
    (hlo : entries[lo]!.first ≤ number)
    (hhi : number < entries[hi]!.first) :
    let c := chunkOfLoop entries number lo hi
    lo ≤ c ∧ c < hi ∧ entries[c]!.first ≤ number ∧ number < entries[c + 1]!.first := by
  unfold chunkOfLoop
  split
  · rename_i hgt
    let mid := lo + (hi - lo) / 2
    have hlo_mid : lo < mid := by omega
    have hmid_hi : mid < hi := by omega
    by_cases hle : entries[mid]!.first ≤ number
    · have hrec := chunkOfLoop_invariant entries number mid hi hmid_hi hle hhi
      dsimp only at hrec ⊢
      change (let c := if entries[mid]!.first ≤ number then chunkOfLoop entries number mid hi
                        else chunkOfLoop entries number lo mid
              lo ≤ c ∧ c < hi ∧ entries[c]!.first ≤ number ∧ number < entries[c + 1]!.first)
      simp only [hle, ↓reduceIte]
      exact ⟨by omega, hrec.2.1, hrec.2.2.1, hrec.2.2.2⟩
    · have hgt_mid : number < entries[mid]!.first := Nat.lt_of_not_ge hle
      have hrec := chunkOfLoop_invariant entries number lo mid hlo_mid hlo hgt_mid
      dsimp only at hrec ⊢
      change (let c := if entries[mid]!.first ≤ number then chunkOfLoop entries number mid hi
                        else chunkOfLoop entries number lo mid
              lo ≤ c ∧ c < hi ∧ entries[c]!.first ≤ number ∧ number < entries[c + 1]!.first)
      simp only [hle, ↓reduceIte]
      exact ⟨hrec.1, by omega, hrec.2.2.1, hrec.2.2.2⟩
  · rename_i hnotgt
    have hhi_eq : hi = lo + 1 := by omega
    rw [hhi_eq] at hhi
    exact ⟨Nat.le_refl _, by omega, hlo, hhi⟩
termination_by hi - lo

/-- **Exactness & Uniqueness of `Index.chunkOf` (`src/chunk_index.zig:146-155`)**:
    for ANY valid index and ANY `number < numberCount`, `chunkOf` returns the UNIQUE chunk
    `c < chunkCount` whose range `[entry(c).first, entry(c+1).first)` contains `number`! -/
theorem chunkOf_exact (idx : ValidIndex) (number : Nat) (hnum : number < idx.numberCount) :
    let c := idx.chunkOf number
    c < idx.chunkCount ∧
    idx.entries[c]!.first ≤ number ∧
    number < idx.entries[c + 1]!.first ∧
    (∀ c', c' < idx.chunkCount →
      idx.entries[c']!.first ≤ number → number < idx.entries[c' + 1]!.first → c' = c) := by
  have hpos_cc : 0 < idx.chunkCount := by
    by_cases h0 : idx.chunkCount = 0
    · unfold numberCount at hnum
      rw [h0, idx.hfirst] at hnum
      simp at hnum
    · omega
  have hlo0 : idx.entries[0]!.first ≤ number := by
    rw [idx.hfirst]; exact Nat.zero_le _
  have hinv := chunkOfLoop_invariant idx.entries number 0 idx.chunkCount hpos_cc hlo0 hnum
  dsimp only at hinv
  change 0 ≤ idx.chunkOf number ∧ idx.chunkOf number < idx.chunkCount ∧
    idx.entries[idx.chunkOf number]!.first ≤ number ∧
    number < idx.entries[idx.chunkOf number + 1]!.first at hinv
  refine ⟨hinv.2.1, hinv.2.2.1, hinv.2.2.2, ?_⟩
  intro c' hc' hle' hlt'
  have hc_lt : idx.chunkOf number < idx.chunkCount := hinv.2.1
  have hcc_sz : idx.chunkCount = idx.entries.size - 1 := rfl
  by_cases hlt_cc : c' < idx.chunkOf number
  · have hstep_le : c' + 1 ≤ idx.chunkOf number := by omega
    have hmono : idx.entries[c' + 1]!.first ≤ idx.entries[idx.chunkOf number]!.first := by
      by_cases heq : c' + 1 = idx.chunkOf number
      · rw [heq]; exact Nat.le_refl _
      · exact Nat.le_of_lt (idx.first_strict_mono (c' + 1) (idx.chunkOf number) (by omega) (by omega))
    omega
  · by_cases hgt_cc : idx.chunkOf number < c'
    · have hmono : idx.entries[idx.chunkOf number + 1]!.first ≤ idx.entries[c']!.first := by
        by_cases heq : idx.chunkOf number + 1 = c'
        · rw [heq]; exact Nat.le_refl _
        · exact Nat.le_of_lt (idx.first_strict_mono (idx.chunkOf number + 1) c' (by omega) (by omega))
      omega
    · omega

end ValidIndex

/-- Functional model of `chunk_index.Builder` (`src/chunk_index.zig:56-77`):
    accumulates `(bytes, n)` for each written chunk and appends the terminal entry. -/
def buildEntriesAux (cur : IndexEntry) : List (Nat × Nat) → List IndexEntry
  | [] => [cur]
  | (bytes, n) :: rest =>
    cur :: buildEntriesAux ⟨cur.offset + bytes, cur.first + n⟩ rest

def buildEntries (headerEnd : Nat) (chunks : List (Nat × Nat)) : List IndexEntry :=
  buildEntriesAux ⟨headerEnd, 0⟩ chunks

private theorem buildEntriesAux_head (cur : IndexEntry) (chunks : List (Nat × Nat)) :
    (buildEntriesAux cur chunks)[0]? = some cur := by
  cases chunks <;> rfl

private theorem buildEntriesAux_length (cur : IndexEntry) (chunks : List (Nat × Nat)) :
    (buildEntriesAux cur chunks).length = chunks.length + 1 := by
  induction chunks generalizing cur with
  | nil => rfl
  | cons p rest ih =>
    simp only [buildEntriesAux, List.length_cons, ih]

private theorem buildEntriesAux_last (cur : IndexEntry) (chunks : List (Nat × Nat)) :
    (buildEntriesAux cur chunks)[chunks.length]? =
      some ⟨cur.offset + (chunks.map Prod.fst).sum, cur.first + (chunks.map Prod.snd).sum⟩ := by
  induction chunks generalizing cur with
  | nil => simp [buildEntriesAux]
  | cons p rest ih =>
    simp only [buildEntriesAux, List.length_cons, List.getElem?_cons_succ,
      List.map_cons, List.sum_cons]
    rw [ih]
    congr 1
    simp only [IndexEntry.mk.injEq]
    omega

private theorem buildEntriesAux_step (cur : IndexEntry) (chunks : List (Nat × Nat))
    (hchunks : ∀ p ∈ chunks, minChunkSize ≤ p.1 ∧ 1 ≤ p.2 ∧ p.2 ≤ maxChunkN) :
    ∀ i, i + 1 < (buildEntriesAux cur chunks).length →
      ∃ e1 e2, (buildEntriesAux cur chunks)[i]? = some e1 ∧
        (buildEntriesAux cur chunks)[i + 1]? = some e2 ∧
        e1.offset + minChunkSize ≤ e2.offset ∧
        e1.first < e2.first ∧
        e2.first - e1.first ≤ maxChunkN := by
  induction chunks generalizing cur with
  | nil => intro i hi; simp [buildEntriesAux] at hi
  | cons p rest ih =>
    intro i hi
    have hp := hchunks p (by simp)
    have hrest : ∀ q ∈ rest, minChunkSize ≤ q.1 ∧ 1 ≤ q.2 ∧ q.2 ≤ maxChunkN :=
      fun q hq => hchunks q (by simp [hq])
    cases i with
    | zero =>
      refine ⟨cur, ⟨cur.offset + p.1, cur.first + p.2⟩, rfl, ?_, by dsimp; omega, by dsimp; omega, by dsimp; omega⟩
      simp only [buildEntriesAux, List.getElem?_cons_succ]
      exact buildEntriesAux_head _ _
    | succ i' =>
      simp only [buildEntriesAux, List.length_cons] at hi
      simp only [buildEntriesAux, List.getElem?_cons_succ]
      exact ih ⟨cur.offset + p.1, cur.first + p.2⟩ hrest i' (by omega)

/-- **`Builder` → `Index.check` Roundtrip (`src/chunk_index.zig:56-77, 162-182`)**:
    any sequence of valid chunks (`bytes ≥ 4`, `1 ≤ n ≤ 2^24`) recorded by `Builder`
    produces a `ValidIndex` with exact `chunkCount = chunks.length`,
    `numberCount = sum n`, and `indexStart = headerEnd + sum bytes + 1`! -/
theorem builder_produces_validIndex (headerEnd : Nat) (chunks : List (Nat × Nat))
    (hchunks : ∀ p ∈ chunks, minChunkSize ≤ p.1 ∧ 1 ≤ p.2 ∧ p.2 ≤ maxChunkN) :
    let arr := (buildEntries headerEnd chunks).toArray
    let indexStart := headerEnd + (chunks.map Prod.fst).sum + 1
    ∃ idx : ValidIndex,
      idx.entries = arr ∧
      idx.headerEnd = headerEnd ∧
      idx.indexStart = indexStart ∧
      idx.chunkCount = chunks.length ∧
      idx.numberCount = (chunks.map Prod.snd).sum := by
  let list := buildEntries headerEnd chunks
  let arr := list.toArray
  let indexStart := headerEnd + (chunks.map Prod.fst).sum + 1
  have hlen : arr.size = chunks.length + 1 := by
    simp only [arr, list, buildEntries, List.size_toArray]
    exact buildEntriesAux_length _ _
  have hget_list : ∀ k (hk : k < list.length), arr[k]! = list[k]'hk := by
    intro k hk
    have hk_arr : k < arr.size := by simpa [arr] using hk
    rw [getElem!_pos arr k hk_arr]
    rfl
  have hfirst_eq : arr[0]! = ⟨headerEnd, 0⟩ := by
    have h0 : 0 < list.length := by
      have : list.length = chunks.length + 1 := buildEntriesAux_length _ _
      omega
    rw [hget_list 0 h0]
    have hh : list[0]? = some ⟨headerEnd, 0⟩ := buildEntriesAux_head ⟨headerEnd, 0⟩ chunks
    rw [List.getElem?_eq_getElem h0] at hh
    exact Option.some.inj hh
  have hstep_ok : ∀ i, i + 1 < arr.size →
      arr[i]!.offset + minChunkSize ≤ arr[i + 1]!.offset ∧
      arr[i]!.first < arr[i + 1]!.first ∧
      arr[i + 1]!.first - arr[i]!.first ≤ maxChunkN := by
    intro i hi
    have hi_list : i + 1 < list.length := by simpa [arr] using hi
    rcases buildEntriesAux_step ⟨headerEnd, 0⟩ chunks hchunks i hi_list with
      ⟨e1, e2, he1, he2, h1, h2, h3⟩
    have hi0 : i < list.length := by omega
    rw [hget_list i hi0, hget_list (i + 1) hi_list]
    change list[i]? = some e1 at he1
    change list[i + 1]? = some e2 at he2
    rw [List.getElem?_eq_getElem hi0] at he1
    rw [List.getElem?_eq_getElem hi_list] at he2
    rw [Option.some.inj he1, Option.some.inj he2]
    exact ⟨h1, h2, h3⟩
  have hlast_entry : arr[chunks.length]! =
      ⟨headerEnd + (chunks.map Prod.fst).sum, (chunks.map Prod.snd).sum⟩ := by
    have hcl : chunks.length < list.length := by
      have : list.length = chunks.length + 1 := buildEntriesAux_length _ _
      omega
    rw [hget_list chunks.length hcl]
    have hl : list[chunks.length]? =
        some ⟨headerEnd + (chunks.map Prod.fst).sum, 0 + (chunks.map Prod.snd).sum⟩ :=
      buildEntriesAux_last ⟨headerEnd, 0⟩ chunks
    rw [List.getElem?_eq_getElem hcl] at hl
    have hinj := Option.some.inj hl
    simpa [Nat.zero_add] using hinj
  have hlast_ok : arr[arr.size - 1]!.offset + 1 = indexStart := by
    have hidx : arr.size - 1 = chunks.length := by omega
    rw [hidx, hlast_entry]
  refine ⟨⟨headerEnd, indexStart, arr, by omega, hfirst_eq, hstep_ok, hlast_ok⟩,
    rfl, rfl, rfl, ?_, ?_⟩
  · unfold ValidIndex.chunkCount; dsimp only; omega
  · unfold ValidIndex.numberCount ValidIndex.chunkCount
    dsimp only
    have hidx : arr.size - 1 = chunks.length := by omega
    rw [hidx, hlast_entry]

-- ── 2. `PagingSpec.equal_pages_up_to` (`src/chunk_config.zig:111-133`) ─────

/-- Exact page-size list produced by `PagingSpec.equal_pages_up_to` (`src/chunk_config.zig:113-121`). -/
def equalPagesSizes (maxPageN n : Nat) : List Nat :=
  if n = 0 then []
  else
    let nPages := (n - 1) / maxPageN + 1
    let low := n / nPages
    let nHigh := n % nPages
    (List.range nPages).map (fun i => if i < nHigh then low + 1 else low)

private theorem sum_equal_pages_aux (k nHigh low : Nat) :
    ((List.range k).map (fun i => if i < nHigh then low + 1 else low)).sum =
      k * low + min k nHigh := by
  induction k with
  | zero => simp
  | succ k ih =>
    rw [List.range_succ, List.map_append, List.sum_append, ih]
    simp only [List.map_cons, List.map_nil, List.sum_cons, List.sum_nil, Nat.add_zero]
    by_cases hlt : k < nHigh
    · simp only [hlt, ↓reduceIte]
      have hmin1 : min k nHigh = k := Nat.min_eq_left (by omega)
      have hmin2 : min (k + 1) nHigh = k + 1 := Nat.min_eq_left (by omega)
      rw [hmin1, hmin2, Nat.add_mul, Nat.one_mul]; omega
    · simp only [hlt, ↓reduceIte]
      have hmin1 : min k nHigh = nHigh := Nat.min_eq_right (by omega)
      have hmin2 : min (k + 1) nHigh = nHigh := Nat.min_eq_right (by omega)
      rw [hmin1, hmin2, Nat.add_mul, Nat.one_mul]; omega

/-- **Exact Paging Theorem (`src/chunk_config.zig:113-121`)**:
    for ALL `maxPageN ≥ 1` and ALL `n ≥ 1`, `equalPagesSizes maxPageN n` produces:
    1. Minimal page count `nPages = (n - 1) / maxPageN + 1` (so `(nPages - 1) * maxPageN < n`),
    2. Exact total `pages.sum = n`,
    3. Every page satisfies `1 ≤ p ≤ maxPageN`,
    4. Balanced pages: any two pages differ by at most 1! -/
theorem equalPagesSizes_exact (maxPageN n : Nat) (hm : 1 ≤ maxPageN) (hn : 1 ≤ n) :
    let pages := equalPagesSizes maxPageN n
    pages.length = (n - 1) / maxPageN + 1 ∧
    (pages.length - 1) * maxPageN < n ∧
    pages.sum = n ∧
    (∀ p ∈ pages, 1 ≤ p ∧ p ≤ maxPageN) ∧
    (∀ p1 ∈ pages, ∀ p2 ∈ pages, p1 ≤ p2 + 1 ∧ p2 ≤ p1 + 1) := by
  have hn0 : n ≠ 0 := by omega
  dsimp only
  unfold equalPagesSizes
  simp only [hn0, ↓reduceIte]
  let nPages := (n - 1) / maxPageN + 1
  let low := n / nPages
  let nHigh := n % nPages
  have hnPages_pos : 0 < nPages := Nat.succ_pos _
  have hlen : ((List.range nPages).map (fun i => if i < nHigh then low + 1 else low)).length = nPages := by
    simp
  have hmin_pages : (nPages - 1) * maxPageN < n := by
    have hdiv := Nat.div_mul_le_self (n - 1) maxPageN
    have hsub : nPages - 1 = (n - 1) / maxPageN := Nat.add_sub_cancel ((n - 1) / maxPageN) 1
    rw [hsub]
    omega
  have hn_le_cap : n ≤ nPages * maxPageN := by
    have hdm := Nat.div_add_mod (n - 1) maxPageN
    have hmod := Nat.mod_lt (n - 1) (by omega : 0 < maxPageN)
    change n ≤ ((n - 1) / maxPageN + 1) * maxPageN
    rw [Nat.add_mul, Nat.one_mul, Nat.mul_comm _ maxPageN]
    omega
  have hsum : ((List.range nPages).map (fun i => if i < nHigh then low + 1 else low)).sum = n := by
    rw [sum_equal_pages_aux]
    have hmod_lt : nHigh < nPages := Nat.mod_lt n hnPages_pos
    rw [Nat.min_eq_right (Nat.le_of_lt hmod_lt)]
    exact Nat.div_add_mod n nPages
  have hlow_pos : 1 ≤ low := by
    -- `nPages ≤ n` because `maxPageN ≥ 1`
    have hnPages_le : nPages ≤ n := by
      have hle : (n - 1) / maxPageN ≤ n - 1 := Nat.div_le_self _ _
      omega
    have h1 : 1 * nPages ≤ n := by omega
    have hdiv := Nat.div_le_div_right (c := nPages) h1
    rw [Nat.mul_div_cancel _ hnPages_pos] at hdiv
    exact hdiv
  have hbounds : ∀ p ∈ (List.range nPages).map (fun i => if i < nHigh then low + 1 else low),
      1 ≤ p ∧ p ≤ maxPageN := by
    intro p hp
    rcases List.mem_map.mp hp with ⟨i, hi, rfl⟩
    by_cases hlt : i < nHigh
    · simp only [hlt, ↓reduceIte]
      constructor
      · omega
      · -- Since `nHigh > 0`, `low * nPages + nHigh = n ≤ maxPageN * nPages`, so `low < maxPageN`!
        have hdm : nPages * low + nHigh = n := Nat.div_add_mod n nPages
        have hlt_mul : nPages * low < nPages * maxPageN := by omega
        have hlow_lt : low < maxPageN := Nat.lt_of_mul_lt_mul_left hlt_mul
        omega
    · simp only [hlt, ↓reduceIte]
      constructor
      · exact hlow_pos
      · have hdm : nPages * low + nHigh = n := Nat.div_add_mod n nPages
        have hle_mul : nPages * low ≤ nPages * maxPageN := by omega
        exact Nat.le_of_mul_le_mul_left hle_mul hnPages_pos
  have hbal : ∀ p1 ∈ (List.range nPages).map (fun i => if i < nHigh then low + 1 else low),
      ∀ p2 ∈ (List.range nPages).map (fun i => if i < nHigh then low + 1 else low),
      p1 ≤ p2 + 1 ∧ p2 ≤ p1 + 1 := by
    intro p1 hp1 p2 hp2
    rcases List.mem_map.mp hp1 with ⟨i1, _, rfl⟩
    rcases List.mem_map.mp hp2 with ⟨i2, _, rfl⟩
    by_cases h1 : i1 < nHigh <;> by_cases h2 : i2 < nHigh <;> simp [h1, h2] <;> omega
  exact ⟨hlen, by rw [hlen]; exact hmin_pages, hsum, hbounds, hbal⟩

-- ── 3. `DecisionLog` Thread-Independent Determinism (`src/decisions.zig`) ──

abbrev decisionGroupN : Nat := 16

def isGroupHead (k : Nat) : Bool :=
  k % decisionGroupN == 0

/-- The unique chunk (if any) whose decision supplies chunk `k`'s hint (`src/decisions.zig:58-71`). -/
def hintSource (k : Nat) : Option Nat :=
  if isGroupHead k || k < decisionGroupN then none
  else some ((k / decisionGroupN - 1) * decisionGroupN)

/-- Number of head slots reserved by `DecisionLog.reserve` (`src/decisions.zig:52`). -/
def reserveGroups (endChunk : Nat) : Nat :=
  (endChunk + decisionGroupN - 1) / decisionGroupN

/-- **DecisionLog Depth-1 Acyclic DAG & Bounds Theorem (`src/decisions.zig:18-79`)**:
    1. Every dependency `hintSource k = some src` points strictly backward (`src < k`).
    2. Every hint source `src` is a group head (`isGroupHead src = true`) with NO dependency
       of its own (`hintSource src = none`), so the dependency graph has depth ≤ 1 (acyclic,
       never deadlocks under any thread scheduling).
    3. `reserve endChunk` allocates enough slots so every `k < endChunk` satisfies
       `k / group_n < reserveGroups endChunk` (and `k / group_n - 1 < reserveGroups endChunk`). -/
theorem decisionLog_dag_sound (k : Nat) :
    (∀ src, hintSource k = some src →
      src < k ∧ isGroupHead src = true ∧ hintSource src = none) ∧
    (∀ endChunk, k < endChunk → k / decisionGroupN < reserveGroups endChunk) := by
  constructor
  · intro src hsrc
    unfold hintSource at hsrc
    by_cases hcond : (isGroupHead k || k < decisionGroupN) = true
    · simp [hcond] at hsrc
    · simp only [hcond, Bool.false_eq_true, ↓reduceIte, Option.some.injEq] at hsrc
      subst hsrc
      have hge : decisionGroupN ≤ k := by
        cases hlt : decide (k < decisionGroupN) with
        | true => simp [hlt] at hcond
        | false =>
          have : ¬ (k < decisionGroupN) := of_decide_eq_false hlt
          omega
      have hlt_src : (k / decisionGroupN - 1) * decisionGroupN < k := by
        unfold decisionGroupN at hge ⊢; omega
      have hhead_src : isGroupHead ((k / decisionGroupN - 1) * decisionGroupN) = true := by
        unfold isGroupHead decisionGroupN
        rw [Nat.mul_mod_left]
        decide
      have hnone_src : hintSource ((k / decisionGroupN - 1) * decisionGroupN) = none := by
        unfold hintSource
        rw [hhead_src]
        rfl
      exact ⟨hlt_src, hhead_src, hnone_src⟩
  · intro endChunk hk
    unfold reserveGroups decisionGroupN
    omega

/-- **Canonical Thread-Independent Chunk Decision Semantics**:
    given any deterministic per-chunk compressor `decideChunk (k : Nat) (hint : Option D) : D`,
    the decision of chunk `k` is uniquely determined by `k` alone — independent of thread count
    or completion order among parallel workers! -/
def canonicalDecision {D : Type} (decideChunk : Nat → Option D → D) (k : Nat) : D :=
  match hintSource k with
  | none => decideChunk k none
  | some src => decideChunk k (some (decideChunk src none))

/-- Any parallel schedule `eval` that respects `hintSource` (every head runs with `none`,
    every non-head waits for its `hintSource` and uses its recorded decision) produces the
    EXACT same decision for every chunk `k` as `canonicalDecision`! -/
theorem decisionLog_schedule_invariant {D : Type}
    (decideChunk : Nat → Option D → D)
    (eval : Nat → D)
    (hrespect : ∀ k, eval k = match hintSource k with
      | none => decideChunk k none
      | some src => decideChunk k (some (eval src))) :
    ∀ k, eval k = canonicalDecision decideChunk k := by
  intro k
  rw [hrespect k]
  unfold canonicalDecision
  cases hsrc : hintSource k with
  | none => rfl
  | some src =>
    dsimp only
    have hsrc_none := ((decisionLog_dag_sound k).1 src hsrc).2.2
    rw [hrespect src, hsrc_none]

-- ── 4. `WorkMemory` Extent Coalescing (`src/work_memory.zig:47-117`) ───────

structure Extent where
  start : Nat
  len : Nat
  deriving DecidableEq, Repr

def Extent.end (e : Extent) : Nat := e.start + e.len

/-- Sorted, positive-length, strictly non-touching free extent list (`src/work_memory.zig:60`):
    for consecutive extents `e1, e2`, `e1.end < e2.start` (no two touch!). -/
def validFreeList : List Extent → Prop
  | [] => True
  | [e] => 0 < e.len
  | e1 :: e2 :: rest => 0 < e1.len ∧ e1.end < e2.start ∧ validFreeList (e2 :: rest)

def totalFree (es : List Extent) : Nat :=
  (es.map Extent.len).sum

/-- A block `[start, start + len)` is disjoint from every free extent in `es`. -/
def disjointFrom (start len : Nat) (es : List Extent) : Prop :=
  ∀ e ∈ es, e.end ≤ start ∨ start + len ≤ e.start

/-- Exact 4-branch coalescing release (`src/work_memory.zig:97-117`):
    inserts `[start, start + len)` into a sorted non-touching free list, merging with
    a touching left neighbor, right neighbor, or both! -/
def releaseExtent (es : List Extent) (start len : Nat) : List Extent :=
  match es with
  | [] => [⟨start, len⟩]
  | e :: rest =>
    if start + len < e.start then
      ⟨start, len⟩ :: e :: rest
    else if start + len == e.start then
      -- joins_next only
      ⟨start, len + e.len⟩ :: rest
    else if e.end == start then
      -- joins_prev: check if the newly extended block also joins_next with head of `rest`!
      match rest with
      | [] => [⟨e.start, e.len + len⟩]
      | e2 :: rest2 =>
        if start + len == e2.start then
          -- joins_prev && joins_next
          ⟨e.start, e.len + len + e2.len⟩ :: rest2
        else
          -- joins_prev only
          ⟨e.start, e.len + len⟩ :: e2 :: rest2
    else
      -- strictly after `e`: recurse into `rest`
      e :: releaseExtent rest start len

private theorem validFreeList_tail (e : Extent) (rest : List Extent)
    (h : validFreeList (e :: rest)) : validFreeList rest := by
  cases rest with
  | nil => trivial
  | cons _ _ => exact h.2.2

private theorem validFreeList_head_pos (e : Extent) (rest : List Extent)
    (h : validFreeList (e :: rest)) : 0 < e.len := by
  cases rest with
  | nil => exact h
  | cons _ _ => exact h.1

private theorem releaseExtent_first_start_ge (es : List Extent) (start len bound : Nat)
    (hbound_es : ∀ e ∈ es, bound < e.start)
    (hbound_s : bound < start) :
    ∀ e ∈ releaseExtent es start len, bound < e.start := by
  induction es with
  | nil =>
    intro e he
    simp only [releaseExtent, List.mem_singleton] at he
    subst he; exact hbound_s
  | cons a rest ih =>
    intro e he
    have ha := hbound_es a (by simp)
    have hrest : ∀ x ∈ rest, bound < x.start := fun x hx => hbound_es x (by simp [hx])
    unfold releaseExtent at he
    split at he
    · simp only [List.mem_cons] at he
      rcases he with rfl | rfl | hr
      · exact hbound_s
      · exact ha
      · exact hrest e hr
    · split at he
      · simp only [List.mem_cons] at he
        rcases he with rfl | hr
        · exact hbound_s
        · exact hrest e hr
      · split at he
        · cases rest with
          | nil =>
            dsimp only at he
            simp only [List.mem_singleton] at he
            subst he; exact ha
          | cons b rest2 =>
            dsimp only at he
            split at he
            · simp only [List.mem_cons] at he
              rcases he with rfl | hr
              · exact ha
              · exact hrest e (by simp [hr])
            · simp only [List.mem_cons] at he
              rcases he with rfl | rfl | hr
              · exact ha
              · exact hrest e (by simp)
              · exact hrest e (by simp [hr])
        · simp only [List.mem_cons] at he
          rcases he with rfl | hr
          · exact ha
          · exact ih hrest e hr

/-- **WorkMemory Coalescing Invariant Theorem (`src/work_memory.zig:47-117`)**:
    releasing any positive block `[start, start + len)` disjoint from a valid free list:
    1. Preserves `validFreeList` (sorted, positive, and NO two free extents touch),
    2. Strictly conserves total free bytes (`totalFree after = totalFree before + len`),
    3. Increases extent count by at most 1 (`length after ≤ length before + 1`, guaranteeing
       `free.len ≤ used_n + 1` so freeing never allocates!). -/
theorem releaseExtent_preserves_invariants (es : List Extent) (start len : Nat)
    (hvalid : validFreeList es) (hlen : 0 < len) (hdisj : disjointFrom start len es) :
    validFreeList (releaseExtent es start len) ∧
    totalFree (releaseExtent es start len) = totalFree es + len ∧
    (releaseExtent es start len).length ≤ es.length + 1 := by
  induction es with
  | nil =>
    refine ⟨hlen, ?_, by simp [releaseExtent]⟩
    simp [releaseExtent, totalFree]
  | cons a rest ih =>
    have ha_pos : 0 < a.len := validFreeList_head_pos a rest hvalid
    have hrest_valid : validFreeList rest := validFreeList_tail a rest hvalid
    have hdisj_a : a.end ≤ start ∨ start + len ≤ a.start := hdisj a (by simp)
    have hdisj_rest : disjointFrom start len rest := fun e he => hdisj e (by simp [he])
    unfold releaseExtent
    split
    · -- Case 1: `start + len < a.start` (insert before `a`, strictly separated)
      rename_i hlt
      refine ⟨⟨hlen, hlt, hvalid⟩, ?_, by simp⟩
      simp only [totalFree, List.map_cons, List.sum_cons]; omega
    · rename_i hnotlt
      split
      · -- Case 2: `start + len == a.start` (`joins_next` with `a`)
        rename_i heq
        have heq' : start + len = a.start := eq_of_beq heq
        have hv : validFreeList (⟨start, len + a.len⟩ :: rest) := by
          cases rest with
          | nil => dsimp only [validFreeList]; omega
          | cons b rest2 =>
            rcases hvalid with ⟨_, hab, hbr⟩
            dsimp only [validFreeList, Extent.end] at hab ⊢
            exact ⟨by omega, by omega, hbr⟩
        refine ⟨hv, ?_, by simp⟩
        simp only [totalFree, List.map_cons, List.sum_cons]; omega
      · rename_i hne_next
        have hne_next' : start + len ≠ a.start := fun h => hne_next (by simp [h])
        have ha_end_le : a.end ≤ start := by
          rcases hdisj_a with h | h
          · exact h
          · omega
        split
        · -- Case 3: `a.end == start` (`joins_prev`, possibly also `joins_next`)
          rename_i hprev
          have hprev' : a.end = start := eq_of_beq hprev
          cases rest with
          | nil =>
            dsimp only
            refine ⟨by show 0 < a.len + len; omega, ?_, by simp⟩
            simp only [totalFree, List.map_cons, List.map_nil, List.sum_cons, List.sum_nil]; omega
          | cons b rest2 =>
            dsimp only
            have hdisj_b : b.end ≤ start ∨ start + len ≤ b.start := hdisj_rest b (by simp)
            rcases hvalid with ⟨_, hab, hbr⟩
            have hle_b : start + len ≤ b.start := by
              rcases hdisj_b with hb | hb
              · simp only [Extent.end] at hab hb hprev'; omega
              · exact hb
            split
            · -- Case 3a: `joins_prev && joins_next`
              rename_i hjoin2
              have hjoin2' : start + len = b.start := eq_of_beq hjoin2
              have hv : validFreeList (⟨a.start, a.len + len + b.len⟩ :: rest2) := by
                cases rest2 with
                | nil => dsimp only [validFreeList]; omega
                | cons c rest3 =>
                  rcases hbr with ⟨_, hbc, hcr⟩
                  dsimp only [validFreeList, Extent.end] at hprev' hbc ⊢
                  exact ⟨by omega, by omega, hcr⟩
              refine ⟨hv, ?_, by simp⟩
              simp only [totalFree, List.map_cons, List.sum_cons]; omega
            · -- Case 3b: `joins_prev` only (`start + len < b.start`)
              rename_i hne2
              have hne2' : start + len ≠ b.start := fun h => hne2 (by simp [h])
              have hv : validFreeList (⟨a.start, a.len + len⟩ :: b :: rest2) := by
                dsimp only [validFreeList, Extent.end] at hprev' ⊢
                exact ⟨by omega, by omega, hbr⟩
              refine ⟨hv, ?_, by simp⟩
              simp only [totalFree, List.map_cons, List.sum_cons]; omega
        · -- Case 4: strictly after `a` (`a.end < start`): recurse into `rest`
          rename_i hne_prev
          have hne_prev' : a.end ≠ start := fun h => hne_prev (by simp [h])
          have ha_lt_start : a.end < start := by omega
          have hrec := ih hrest_valid hdisj_rest
          have hall_gt : ∀ e ∈ rest, a.end < e.start := by
            have hchain : ∀ (xs : List Extent) (b : Nat), validFreeList xs →
                (match xs with | [] => True | x :: _ => b < x.start) →
                ∀ e ∈ xs, b < e.start := by
              intro xs
              induction xs with
              | nil => intro _ _ _ _ he; cases he
              | cons x xs' ihx =>
                intro b hxv hbx e he
                simp only [List.mem_cons] at he
                rcases he with rfl | hmem
                · exact hbx
                · cases xs' with
                  | nil => cases hmem
                  | cons y ys =>
                    rcases hxv with ⟨hxpos, hxy, hyr⟩
                    have hby : b < y.start := by unfold Extent.end at hxy; omega
                    exact ihx b hyr hby e hmem
            apply hchain rest a.end hrest_valid
            cases rest with
            | nil => trivial
            | cons b _ => exact hvalid.2.1
          have hfirst_gt : ∀ e ∈ releaseExtent rest start len, a.end < e.start :=
            releaseExtent_first_start_ge rest start len a.end hall_gt ha_lt_start
          have hv : validFreeList (a :: releaseExtent rest start len) := by
            cases hrel : releaseExtent rest start len with
            | nil => exact ha_pos
            | cons x xs =>
              have hax : a.end < x.start := hfirst_gt x (by rw [hrel]; simp)
              have hx_valid : validFreeList (x :: xs) := by rw [← hrel]; exact hrec.1
              exact ⟨ha_pos, hax, hx_valid⟩
          refine ⟨hv, ?_, ?_⟩
          · have htf := hrec.2.1
            unfold totalFree at htf ⊢
            simp only [List.map_cons, List.sum_cons]; omega
          · simp only [List.length_cons]; have := hrec.2.2; omega

end Pcodec.Container
