/-
  Effect Core.  A text read as a path: its components, what the pattern `d/*`
  admits of it by its text, and the place it names where no component is a link.
-/

namespace EffectCore

abbrev Str := List Char
namespace Path

/-- The pieces of a text between its `/`. -/
def pieces : Str → List Str
  | [] => [[]]
  | c :: cs =>
    if c = '/' then [] :: pieces cs
    else match pieces cs with
      | [] => [[c]]
      | p :: ps => (c :: p) :: ps

theorem pieces_ne_nil (t : Str) : pieces t ≠ [] := by
  cases t with
  | nil => simp [pieces]
  | cons c cs =>
    by_cases h : c = '/'
    · simp [pieces, h]
    · cases hp : pieces cs <;> simp [pieces, h, hp]

/-- A `/` ends a piece: the pieces on its two sides are the pieces of the whole. -/
theorem pieces_append_slash (x y : Str) : pieces (x ++ '/' :: y) = pieces x ++ pieces y := by
  induction x with
  | nil => simp [pieces]
  | cons c cs ih =>
    by_cases h : c = '/'
    · simp [pieces, h, ih]
    · cases hp : pieces cs with
      | nil => exact absurd hp (pieces_ne_nil cs)
      | cons p ps => simp [pieces, h, ih, hp]

/-- The component that names the directory above. -/
def dots : Str := ['.', '.']

/-- The components of a path: its pieces but the empty ones and `.`. -/
def comps (t : Str) : List Str := (pieces t).filter fun p => p != [] && p != ['.']

theorem comps_append_slash (x y : Str) : comps (x ++ '/' :: y) = comps x ++ comps y := by
  simp [comps, pieces_append_slash, List.filter_append]

theorem comps_nil : comps [] = [] := by simp [comps, pieces]

/-- A text that ends in `/` has the components of what is before the `/`. -/
theorem comps_slash_end (x : Str) : comps (x ++ ['/']) = comps x := by
  rw [comps_append_slash, comps_nil, List.append_nil]

def isAbs (t : Str) : Bool := t.head? == some '/'

theorem isAbs_append {x : Str} (h : x ≠ []) (y : Str) : isAbs (x ++ y) = isAbs x := by
  cases x with
  | nil => exact absurd rfl h
  | cons c cs => simp [isAbs]

/-- Whether a `..` is among the components. -/
def hasDots (cs : List Str) : Bool := cs.any (· == dots)

theorem hasDots_append (xs ys : List Str) : hasDots (xs ++ ys) = (hasDots xs || hasDots ys) := by
  simp [hasDots, List.any_append]

/-- Whether a run of components stays at or below where it starts: no `..`
    removes a component the run did not add.  `n` is how many it has added. -/
def stays : Nat → List Str → Bool
  | _, [] => true
  | n, c :: cs =>
    if c = dots then
      match n with
      | 0 => false
      | n + 1 => stays n cs
    else stays (n + 1) cs

theorem stays_noDots {cs : List Str} (h : hasDots cs = false) (n : Nat) : stays n cs = true := by
  induction cs generalizing n with
  | nil => rfl
  | cons c cs ih =>
    simp only [hasDots, List.any_cons, Bool.or_eq_false_iff, beq_eq_false_iff_ne, ne_eq] at h
    simp only [stays, h.1, ite_false]
    exact ih (by simpa [hasDots] using h.2) (n + 1)

/-- Components with no `..` are so many added. -/
theorem stays_noDots_append {m : List Str} (h : hasDots m = false) (n : Nat) (r : List Str) :
    stays n (m ++ r) = stays (n + m.length) r := by
  induction m generalizing n with
  | nil => simp
  | cons c cs ih =>
    simp only [hasDots, List.any_cons, Bool.or_eq_false_iff, beq_eq_false_iff_ne, ne_eq] at h
    simp only [List.cons_append, stays, h.1, ite_false, List.length_cons]
    rw [ih (by simpa [hasDots] using h.2) (n + 1)]
    congr 1
    omega

theorem stays_mono {n k : Nat} {cs : List Str} (h : stays n cs = true) (hk : n ≤ k) :
    stays k cs = true := by
  induction cs generalizing n k with
  | nil => rfl
  | cons c cs ih =>
    by_cases hc : c = dots
    · cases n with
      | zero => simp [stays, hc] at h
      | succ n =>
        cases k with
        | zero => omega
        | succ k =>
          simp only [stays, hc, ite_true] at h ⊢
          exact ih h (by omega)
    · simp only [stays, hc, ite_false] at h ⊢
      exact ih h (by omega)

theorem stays_append {n : Nat} {xs ys : List Str} (h : stays n xs = true) (hy : hasDots ys = false) :
    stays n (xs ++ ys) = true := by
  induction xs generalizing n with
  | nil => exact stays_noDots hy n
  | cons c cs ih =>
    by_cases hc : c = dots
    · cases n with
      | zero => simp [stays, hc] at h
      | succ n =>
        simp only [List.cons_append, stays, hc, ite_true] at h ⊢
        exact ih h
    · simp only [List.cons_append, stays, hc, ite_false] at h ⊢
      exact ih h

/-- What the pattern `d/*` admits of a text by the text alone, as the runtime
    reads it: the text is not empty, it is absolute where the pattern is, its
    components begin with those of `d`, which hold no `..`, and no `..` after
    them removes a component of `d`. -/
def admits (d t : Str) : Bool :=
  t != [] && isAbs t == isAbs (d ++ ['/']) && !hasDots (comps d) &&
    (comps d).isPrefixOf (comps t) && stays 0 ((comps t).drop (comps d).length)

theorem admits_iff {d t : Str} :
    admits d t = true ↔
      t ≠ [] ∧ isAbs t = isAbs (d ++ ['/']) ∧ hasDots (comps d) = false ∧
        ∃ rest, comps t = comps d ++ rest ∧ stays 0 rest = true := by
  simp only [admits, Bool.and_eq_true, bne_iff_ne, ne_eq, beq_iff_eq, Bool.not_eq_true']
  constructor
  · rintro ⟨⟨⟨⟨h1, h2⟩, h3⟩, h4⟩, h5⟩
    obtain ⟨rest, hr⟩ := List.isPrefixOf_iff_prefix.mp h4
    refine ⟨h1, h2, h3, rest, hr.symm, ?_⟩
    rw [← hr, List.drop_left] at h5
    exact h5
  · rintro ⟨h1, h2, h3, rest, hr, hs⟩
    refine ⟨⟨⟨⟨h1, h2⟩, h3⟩, ?_⟩, ?_⟩
    · exact List.isPrefixOf_iff_prefix.mpr ⟨rest, hr.symm⟩
    · rw [hr, List.drop_left]
      exact hs

/-- The checker's question of a text it sees whole: within `d/*` when its
    components begin with those of `d` and none is `..`. -/
def within (d t : Str) : Bool :=
  t != [] && isAbs t == isAbs (d ++ ['/']) && (comps d).isPrefixOf (comps t) && !hasDots (comps t)

/-- What the checker takes to be within a pattern, the runtime admits. -/
theorem within_admits {d t : Str} (h : within d t = true) : admits d t = true := by
  simp only [within, Bool.and_eq_true, bne_iff_ne, ne_eq, beq_iff_eq, Bool.not_eq_true'] at h
  obtain ⟨⟨⟨h1, h2⟩, h3⟩, h4⟩ := h
  obtain ⟨rest, hr⟩ := List.isPrefixOf_iff_prefix.mp h3
  rw [← hr, hasDots_append, Bool.or_eq_false_iff] at h4
  exact admits_iff.mpr ⟨h1, h2, h4.1, rest, hr.symm, stays_noDots h4.2 0⟩

/-- A text within a pattern stays within it when a `/` and then components
    with no `..` follow. -/
theorem admits_append {d x : Str} (h : admits d x = true) {y : Str} (hy : hasDots (comps y) = false) :
    admits d (x ++ '/' :: y) = true := by
  obtain ⟨h1, h2, h3, rest, hr, hs⟩ := admits_iff.mp h
  refine admits_iff.mpr ⟨by simp, ?_, h3, rest ++ comps y, ?_, stays_append hs hy⟩
  · rw [isAbs_append h1]
    exact h2
  · rw [comps_append_slash, hr, List.append_assoc]

/-- A narrower pattern's texts are the wider one's. -/
theorem admits_widen {d d' t : Str} (ha : isAbs (d' ++ ['/']) = isAbs (d ++ ['/']))
    (hp : comps d <+: comps d') (h : admits d' t = true) : admits d t = true := by
  obtain ⟨h1, h2, h3, rest, hr, hs⟩ := admits_iff.mp h
  obtain ⟨m, hm⟩ := hp
  rw [← hm, hasDots_append, Bool.or_eq_false_iff] at h3
  refine admits_iff.mpr ⟨h1, h2.trans ha, h3.1, m ++ rest, ?_, ?_⟩
  · rw [hr, ← hm, List.append_assoc]
  · rw [stays_noDots_append h3.2]
    exact stays_mono hs (by omega)

/-- The place components name from a place `st`, where no component is a
    link: each `..` removes the component before it.  `none` where a `..`
    would climb above the start. -/
def walk : List Str → List Str → Option (List Str)
  | st, [] => some st
  | st, c :: cs =>
    if c = dots then (if st = [] then none else walk st.dropLast cs)
    else walk (st ++ [c]) cs

theorem walk_noDots {cs : List Str} (h : hasDots cs = false) (st : List Str) :
    walk st cs = some (st ++ cs) := by
  induction cs generalizing st with
  | nil => simp [walk]
  | cons c cs ih =>
    simp only [hasDots, List.any_cons, Bool.or_eq_false_iff, beq_eq_false_iff_ne, ne_eq] at h
    simp only [walk, h.1, ite_false]
    rw [ih (by simpa [hasDots] using h.2)]
    simp

theorem walk_append (st xs ys : List Str) :
    walk st (xs ++ ys) = (walk st xs).bind fun st' => walk st' ys := by
  induction xs generalizing st with
  | nil => simp [walk]
  | cons c cs ih =>
    by_cases hc : c = dots
    · by_cases hs : st = []
      · simp [walk, hc, hs]
      · simp [walk, hc, hs, ih]
    · simp [walk, hc, ih]

/-- Components that stay at or below their start name a place under any
    place they are walked from. -/
theorem walk_stays {cs acc : List Str} (h : stays acc.length cs = true) (pre : List Str) :
    ∃ r, walk acc cs = some r ∧ walk (pre ++ acc) cs = some (pre ++ r) := by
  induction cs generalizing acc with
  | nil => exact ⟨acc, rfl, rfl⟩
  | cons c cs ih =>
    by_cases hc : c = dots
    · cases hacc : acc with
      | nil => simp [stays, hc, hacc] at h
      | cons a as =>
        have hne : acc ≠ [] := by simp [hacc]
        have hlen : stays acc.dropLast.length cs = true := by
          have : acc.length = acc.dropLast.length + 1 := by
            rw [List.length_dropLast, hacc]
            simp
          rw [this] at h
          simpa [stays, hc] using h
        obtain ⟨r, hr1, hr2⟩ := ih hlen
        refine ⟨r, ?_, ?_⟩
        · rw [← hacc]
          simp [walk, hc, hne, hr1]
        · rw [← hacc]
          have hne' : pre ++ acc ≠ [] := by simp [hne]
          simp only [walk, hc, ite_true, hne', ite_false]
          rw [List.dropLast_append_of_ne_nil hne]
          exact hr2
    · have hlen : stays (acc ++ [c]).length cs = true := by
        simpa [stays, hc] using h
      obtain ⟨r, hr1, hr2⟩ := ih hlen
      refine ⟨r, by simp [walk, hc, hr1], ?_⟩
      simp only [walk, hc, ite_false]
      rw [List.append_assoc]
      exact hr2

/-- A text names a place at or beneath the directory `d` where no component
    of either is a link: read from where the pattern is read from, it comes to
    `d`'s own components and then more. -/
def beneath (d t : Str) : Prop :=
  isAbs t = isAbs (d ++ ['/']) ∧ ∃ r, walk [] (comps t) = some (comps d ++ r)

/-- What the pattern admits by text names a place at or beneath its directory. -/
theorem admits_beneath {d t : Str} (h : admits d t = true) : beneath d t := by
  obtain ⟨_, h2, h3, rest, hr, hs⟩ := admits_iff.mp h
  refine ⟨h2, ?_⟩
  obtain ⟨r, _, hr2⟩ := walk_stays (acc := []) (by simpa using hs) (comps d)
  refine ⟨r, ?_⟩
  rw [hr, walk_append, walk_noDots h3]
  simpa using hr2

theorem within_beneath {d t : Str} (h : within d t = true) : beneath d t :=
  admits_beneath (within_admits h)

/-- A text that is not empty is within the pattern of everything under it:
    what an exact path stands for where a pattern is asked. -/
theorem admits_self {e : Str} (h : e ≠ []) (hd : hasDots (comps e) = false) : admits e e = true :=
  admits_iff.mpr ⟨h, (isAbs_append h _).symm, hd, [], by simp, rfl⟩

/-- Whether a text begins with `/` and holds no `..` after it. -/
def ledNoDots : Str → Bool
  | c :: y => c == '/' && !hasDots (comps y)
  | [] => false

theorem ledNoDots_iff {t : Str} :
    ledNoDots t = true ↔ ∃ y, t = '/' :: y ∧ hasDots (comps y) = false := by
  cases t with
  | nil => simp [ledNoDots]
  | cons c y =>
    simp only [ledNoDots, Bool.and_eq_true, beq_iff_eq, Bool.not_eq_true']
    constructor
    · rintro ⟨rfl, h⟩
      exact ⟨y, rfl, h⟩
    · rintro ⟨z, h, hd⟩
      cases h
      exact ⟨rfl, hd⟩

end Path
end EffectCore
