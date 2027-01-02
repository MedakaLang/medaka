/-
  Effect Core.  The authority domain: patterns over texts, the order check and
  the abstraction of `++`.  A pattern is of the text order (an exact text, every
  text that begins with one) or of the path order (`d/*`, `EffectCore/Path.lean`).
-/
import EffectCore.Path

namespace EffectCore

/-- One element of the domain: an exact text, every text that begins with one,
    or every path spelled under a directory. -/
inductive Pat where
  | exact (s : Str)
  | pre (s : Str)
  | dir (d : Str)
  deriving DecidableEq, Repr

/-- A concrete authority: what any member admits. `[]` admits nothing. -/
abbrev Auth := List Pat

/-- What the checker knows of a text within a pattern.  Of a path pattern that is
    how the text is spelled (`Path.led`) and not where it leads: the checker does
    not see the end of `"data/" ++ name`, which may hold a `..`.  Where such a
    text leads is for the run to hold (`EffectCore/Frames/Refusal.lean`). -/
def Pat.den : Pat → Str → Prop
  | .exact s, t => t = s
  | .pre s, t => s <+: t
  | .dir d, t => Path.led d t = true

def Auth.den (a : Auth) (t : Str) : Prop := ∃ p, p ∈ a ∧ p.den t

/-- The whole domain. -/
def Auth.top : Auth := [.pre []]

theorem Auth.top_den (t : Str) : Auth.top.den t :=
  ⟨.pre [], by simp [Auth.top], by simp [Pat.den]⟩

theorem Auth.den_append (a b : Auth) (t : Str) : (a ++ b).den t ↔ a.den t ∨ b.den t := by
  constructor
  · rintro ⟨p, hp, hd⟩
    rcases List.mem_append.mp hp with h | h
    · exact Or.inl ⟨p, h, hd⟩
    · exact Or.inr ⟨p, h, hd⟩
  · rintro (⟨p, hp, hd⟩ | ⟨p, hp, hd⟩)
    · exact ⟨p, List.mem_append.mpr (Or.inl hp), hd⟩
    · exact ⟨p, List.mem_append.mpr (Or.inr hp), hd⟩

/-- `covers q p`: everything `p` admits, `q` admits.  A path pattern holds an
    exact text the checker sees to be within it (`Path.within`, which a `..`
    that leads out fails), a path pattern the checker takes to be within it
    (`Path.under`), and a text pattern spelled in such a directory: `data/x*`
    is within `data/*`.  Only the whole domain of the text order holds a pattern
    of the path order.  A text that stops on a `..` may have it closed by what
    follows (`a/..` and `/x`), so what begins with it is within itself and the
    whole domain alone. -/
def Pat.covers : Pat → Pat → Bool
  | .pre s, .pre t => s.isPrefixOf t && (s == [] || s == t || (Path.split t).2 != Path.dots)
  | .pre s, .exact t => s.isPrefixOf t
  | .pre s, .dir _ => s == []
  | .exact s, .exact t => s == t
  | .exact _, .pre _ => false
  | .exact _, .dir _ => false
  | .dir d, .exact t => Path.within d t
  | .dir d, .pre s => s != [] && (Path.split s).2 != Path.dots && Path.under d (Path.split s).1
  | .dir d, .dir d' => Path.under d d'

theorem Pat.covers_sound {q p : Pat} (h : q.covers p = true) (t : Str) (hp : p.den t) : q.den t := by
  cases q with
  | exact s =>
    cases p with
    | exact s' =>
      simp only [Pat.covers, beq_iff_eq] at h
      simp only [Pat.den] at hp ⊢
      subst h
      exact hp
    | pre _ => simp [Pat.covers] at h
    | dir _ => simp [Pat.covers] at h
  | pre s =>
    cases p with
    | exact s' =>
      simp only [Pat.covers] at h
      simp only [Pat.den] at hp ⊢
      subst hp
      exact List.isPrefixOf_iff_prefix.mp h
    | pre s' =>
      simp only [Pat.covers, Bool.and_eq_true] at h
      simp only [Pat.den] at hp ⊢
      exact List.IsPrefix.trans (List.isPrefixOf_iff_prefix.mp h.1) hp
    | dir _ =>
      simp only [Pat.covers, beq_iff_eq] at h
      subst h
      simp [Pat.den]
  | dir d =>
    cases p with
    | exact s' =>
      simp only [Pat.covers] at h
      simp only [Pat.den] at hp ⊢
      subst hp
      exact Path.admits_led (Path.within_admits h)
    | pre s =>
      simp only [Pat.covers, Bool.and_eq_true, bne_iff_ne, ne_eq] at h
      exact Path.under_led h.2 (Path.led_split h.1.1 hp)
    | dir d' =>
      simp only [Pat.covers] at h
      simp only [Pat.den] at hp ⊢
      exact Path.under_led h hp

/-- A text the checker sees whole and takes to be within a path pattern names a
    place at or beneath its directory, where no component is a link, whatever the
    working directory is: it needs nothing of the run. -/
theorem Pat.seen_beneath {cwd : List Str} (hc : Path.hasDots cwd = false) {d t : Str}
    (h : (Pat.dir d).covers (.exact t) = true) : Path.beneath cwd d t :=
  Path.within_beneath hc h

def Auth.le (a b : Auth) : Bool := a.all (fun p => b.any (fun q => q.covers p))

theorem Auth.le_sound {a b : Auth} (h : a.le b = true) (t : Str) (ha : a.den t) : b.den t := by
  obtain ⟨p, hp, hd⟩ := ha
  have := List.all_eq_true.mp h p hp
  obtain ⟨q, hq, hc⟩ := List.any_eq_true.mp this
  exact ⟨q, hq, Pat.covers_sound hc t hd⟩

/-- A pattern for what two patterns both admit, when they admit a text in common. -/
def Pat.inter : Pat → Pat → Option Pat
  | .exact s, .exact t => if s = t then some (.exact s) else none
  | .exact s, .pre t => if t.isPrefixOf s then some (.exact s) else none
  | .pre s, .exact t => if s.isPrefixOf t then some (.exact t) else none
  | .pre s, .pre t =>
    if s.isPrefixOf t then some (.pre t) else if t.isPrefixOf s then some (.pre s) else none
  | .exact t, .dir d => if Path.within d t then some (.exact t) else none
  | .dir d, .exact t => if Path.within d t then some (.exact t) else none
  | .pre s, .dir d =>
    if s = [] then some (.dir d)
    else if (Pat.dir d).covers (.pre s) then some (.pre s) else none
  | .dir d, .pre s =>
    if s = [] then some (.dir d)
    else if (Pat.dir d).covers (.pre s) then some (.pre s) else none
  | .dir d, .dir d' =>
    if (Pat.dir d).covers (.dir d') then some (.dir d')
    else if (Pat.dir d').covers (.dir d) then some (.dir d) else none

theorem Pat.inter_sound {p q r : Pat} (h : p.inter q = some r) {x : Str} (hx : r.den x) :
    p.den x ∧ q.den x := by
  cases p with
  | exact s =>
    cases q with
    | exact t =>
      simp only [Pat.inter] at h
      split at h
      · rename_i e
        cases h
        subst e
        exact ⟨hx, hx⟩
      · cases h
    | pre t =>
      simp only [Pat.inter] at h
      split at h
      · rename_i e
        cases h
        simp only [Pat.den] at hx ⊢
        subst hx
        exact ⟨rfl, List.isPrefixOf_iff_prefix.mp e⟩
      · cases h
    | dir d =>
      simp only [Pat.inter] at h
      split at h
      · rename_i e
        cases h
        simp only [Pat.den] at hx ⊢
        subst hx
        exact ⟨rfl, Path.admits_led (Path.within_admits e)⟩
      · cases h
  | pre s =>
    cases q with
    | exact t =>
      simp only [Pat.inter] at h
      split at h
      · rename_i e
        cases h
        simp only [Pat.den] at hx ⊢
        subst hx
        exact ⟨List.isPrefixOf_iff_prefix.mp e, rfl⟩
      · cases h
    | pre t =>
      simp only [Pat.inter] at h
      split at h
      · rename_i e
        cases h
        simp only [Pat.den] at hx ⊢
        exact ⟨List.IsPrefix.trans (List.isPrefixOf_iff_prefix.mp e) hx, hx⟩
      · split at h
        · rename_i e
          cases h
          simp only [Pat.den] at hx ⊢
          exact ⟨hx, List.IsPrefix.trans (List.isPrefixOf_iff_prefix.mp e) hx⟩
        · cases h
    | dir d =>
      simp only [Pat.inter] at h
      split at h
      · rename_i e
        cases h
        subst e
        exact ⟨by simp [Pat.den], hx⟩
      · split at h
        · rename_i e
          cases h
          exact ⟨hx, Pat.covers_sound e x hx⟩
        · cases h
  | dir d =>
    cases q with
    | exact t =>
      simp only [Pat.inter] at h
      split at h
      · rename_i e
        cases h
        simp only [Pat.den] at hx ⊢
        subst hx
        exact ⟨Path.admits_led (Path.within_admits e), rfl⟩
      · cases h
    | pre s =>
      simp only [Pat.inter] at h
      split at h
      · rename_i e
        cases h
        subst e
        exact ⟨hx, by simp [Pat.den]⟩
      · split at h
        · rename_i e
          cases h
          exact ⟨Pat.covers_sound e x hx, hx⟩
        · cases h
    | dir d' =>
      simp only [Pat.inter] at h
      split at h
      · rename_i e
        cases h
        exact ⟨Pat.covers_sound e x hx, hx⟩
      · split at h
        · rename_i e
          cases h
          exact ⟨hx, Pat.covers_sound e x hx⟩
        · cases h

/-- What two authorities both admit. -/
def Auth.inter (a b : Auth) : Auth := a.flatMap fun p => b.filterMap fun q => p.inter q

theorem Auth.inter_sound {a b : Auth} {x : Str} (h : (Auth.inter a b).den x) : a.den x ∧ b.den x := by
  obtain ⟨r, hr, hx⟩ := h
  obtain ⟨p, hp, hr'⟩ := List.mem_flatMap.mp hr
  obtain ⟨q, hq, hpq⟩ := List.mem_filterMap.mp hr'
  have := Pat.inter_sound hpq hx
  exact ⟨⟨p, hp, this.1⟩, ⟨q, hq, this.2⟩⟩

/-- What the text `s`, followed by a text the checker does not see, is within.
    Where `s` stops on a lone `.` after a `/`, which names a directory until a name
    is added to it, the text is in that directory. -/
def Pat.start (s : Str) : Pat :=
  if (Path.split s).2 = ['.'] ∧ '/' ∈ s then .pre ((Path.split s).1 ++ ['/']) else .pre s

theorem Pat.start_sound (s y : Str) : (Pat.start s).den (s ++ y) := by
  unfold Pat.start
  split
  · rename_i h
    obtain ⟨hd, hm⟩ := h
    have hj := Path.split_slash hm
    simp only [Path.split, hm, ite_true] at hd ⊢
    rw [hd] at hj
    refine ⟨'.' :: y, ?_⟩
    calc Path.split.beforeLast s ++ ['/'] ++ '.' :: y
        = Path.split.beforeLast s ++ ['/', '.'] ++ y := by simp
      _ = s ++ y := by rw [hj]
  · exact List.prefix_append _ _

/-- What a text spelled under `d`, followed by a text with no `/` first, is
    within.  The text may be the directory's own name, which the next characters
    lengthen, so it is in the directory that holds `d`.  The root and the working
    directory have no name to lengthen.  A directory whose text does not end in a
    name (`..`) gives the whole domain. -/
def Pat.lengthened (d : Str) : Pat :=
  if Path.comps d = [] then .dir d
  else if Path.endsInName d then .dir (Path.split d).1
  else .pre []

theorem Pat.lengthened_sound {d x : Str} (h : (Pat.dir d).den x) (y : Str) :
    (Pat.lengthened d).den (x ++ y) := by
  unfold Pat.lengthened
  split
  · rename_i hc
    exact Path.led_open hc h y
  split
  · rename_i hn
    exact Path.led_lengthened hn h y
  · simp [Pat.den]

/-- What a text within `p`, followed by a text nothing is known of, is within. -/
def Pat.open : Pat → Pat
  | .exact s => .start s
  | .pre s => .pre s
  | .dir d => .lengthened d

theorem Pat.open_sound {p : Pat} {x : Str} (h : p.den x) (y : Str) : p.open.den (x ++ y) := by
  cases p with
  | exact s =>
    simp only [Pat.den] at h
    subst h
    exact Pat.start_sound _ _
  | pre s => exact List.IsPrefix.trans h (List.prefix_append _ _)
  | dir _ => exact Pat.lengthened_sound h y

/-- A text within `p` followed by a text within `q`.  A pattern keeps what is
    appended to it unless the checker sees a `..` there, which leads to the whole
    domain.  A path pattern asks also that the appended text is seen to begin with
    `/`, which ends the last component of what is before it, whatever that is.  Else
    it gives the pattern of the directory above (`Pat.lengthened`), or the whole
    domain where the appended text begins with a `.` that the text before it may
    make a `..`. -/
def Pat.cat : Pat → Pat → Pat
  | .exact s, .exact t => .exact (s ++ t)
  | .exact s, .pre t => .start (s ++ t)
  | .exact s, .dir _ => .start s
  | .pre s, .exact t => if Path.hasDots (Path.comps t) then .pre [] else .pre s
  | .pre s, .pre t => if Path.hasDots (Path.comps t) then .pre [] else .pre s
  | .pre s, .dir _ => .pre s
  | .dir d, .exact t =>
    if Path.ledNoDots t then .dir d
    else if Path.hasDots (Path.comps t) || Path.dotFirst t then .pre [] else .lengthened d
  | .dir d, .pre t =>
    if Path.ledNoDots t then .dir d
    else if Path.hasDots (Path.comps t) || Path.dotFirst t then .pre [] else .lengthened d
  | .dir d, .dir _ => .lengthened d

theorem Pat.cat_sound {p q : Pat} {x y : Str} (hx : p.den x) (hy : q.den y) :
    (p.cat q).den (x ++ y) := by
  cases p with
  | exact s =>
    simp only [Pat.den] at hx
    subst hx
    cases q with
    | exact t =>
      simp only [Pat.den] at hy
      subst hy
      rfl
    | pre t =>
      obtain ⟨z, rfl⟩ := hy
      rw [← List.append_assoc]
      exact Pat.start_sound _ _
    | dir _ => exact Pat.start_sound _ _
  | pre s =>
    have hp : (Pat.pre s).den (x ++ y) := List.IsPrefix.trans hx (List.prefix_append _ _)
    have htop : (Pat.pre []).den (x ++ y) := by simp [Pat.den]
    cases q with
    | dir _ => exact hp
    | exact t =>
      simp only [Pat.cat]
      split
      · exact htop
      · exact hp
    | pre t =>
      simp only [Pat.cat]
      split
      · exact htop
      · exact hp
  | dir d =>
    cases q with
    | exact t =>
      simp only [Pat.den] at hy
      subst hy
      simp only [Pat.cat]
      split
      · rename_i e
        obtain ⟨z, rfl, _⟩ := Path.ledNoDots_iff.mp e
        exact Path.led_append hx z
      · split
        · simp [Pat.den]
        · exact Pat.lengthened_sound hx _
    | pre t =>
      simp only [Pat.cat]
      split
      · rename_i e
        obtain ⟨z, rfl, _⟩ := Path.ledNoDots_iff.mp e
        obtain ⟨w, rfl⟩ := hy
        exact Path.led_append hx (z ++ w)
      · split
        · simp [Pat.den]
        · exact Pat.lengthened_sound hx _
    | dir _ => exact Pat.lengthened_sound hx _

/-- What an exact text stands for where a pattern is asked: the pattern of the
    text itself and everything beneath it, spelled from the text as written, a
    `..` included.  The empty text names no directory and stands for the whole
    domain. -/
def Pat.close : Pat → Pat
  | .exact e => if e != [] then .dir e else .pre []
  | p => p

theorem Pat.close_sound {p : Pat} {t : Str} (h : p.den t) : p.close.den t := by
  cases p with
  | exact e =>
    simp only [Pat.den] at h
    subst h
    simp only [Pat.close]
    split
    · rename_i c
      simp only [bne_iff_ne, ne_eq] at c
      exact Path.admits_led (Path.admits_self c)
    · simp [Pat.den]
  | pre _ => exact h
  | dir _ => exact h

def Auth.cat (a b : Auth) : Auth := a.flatMap (fun p => b.map (fun q => p.cat q))

theorem Auth.cat_sound {a b : Auth} {x y : Str} (hx : a.den x) (hy : b.den y) :
    (a.cat b).den (x ++ y) := by
  obtain ⟨p, hp, hpx⟩ := hx
  obtain ⟨q, hq, hqy⟩ := hy
  refine ⟨p.cat q, ?_, Pat.cat_sound hpx hqy⟩
  simp only [Auth.cat, List.mem_flatMap, List.mem_map]
  exact ⟨p, hp, q, hq, rfl⟩

def Auth.open (a : Auth) : Auth := a.map Pat.open

theorem Auth.open_sound {a : Auth} {x : Str} (hx : a.den x) (y : Str) : a.open.den (x ++ y) := by
  obtain ⟨p, hp, hpx⟩ := hx
  exact ⟨p.open, List.mem_map.mpr ⟨p, hp, rfl⟩, Pat.open_sound hpx y⟩

/-- An authority as a type writes it: literals, variables (a binder's, by index) and joins. -/
inductive ATm where
  | lit (a : Auth)
  | var (k : Nat)
  | join (a b : ATm)
  deriving DecidableEq, Repr

def ATm.top : ATm := .lit Auth.top
def ATm.bot : ATm := .lit []

/-- The authority a term stands for once each variable has one. -/
def ATm.eval (δ : Nat → Auth) : ATm → Auth
  | .lit a => a
  | .var k => δ k
  | .join a b => a.eval δ ++ b.eval δ

def ATm.lits : ATm → Auth
  | .lit a => a
  | .var _ => []
  | .join a b => a.lits ++ b.lits

def ATm.vars : ATm → List Nat
  | .lit _ => []
  | .var k => [k]
  | .join a b => a.vars ++ b.vars

theorem ATm.eval_den (δ : Nat → Auth) (q : ATm) (t : Str) :
    (q.eval δ).den t ↔ q.lits.den t ∨ ∃ k, k ∈ q.vars ∧ (δ k).den t := by
  induction q with
  | lit a => simp [ATm.eval, ATm.lits, ATm.vars]
  | var k => simp [ATm.eval, ATm.lits, ATm.vars, Auth.den]
  | join a b iha ihb =>
    simp only [ATm.eval, ATm.lits, ATm.vars, Auth.den_append, iha, ihb, List.mem_append]
    constructor
    · rintro ((h | ⟨k, hk, h⟩) | (h | ⟨k, hk, h⟩))
      · exact Or.inl (Or.inl h)
      · exact Or.inr ⟨k, Or.inl hk, h⟩
      · exact Or.inl (Or.inr h)
      · exact Or.inr ⟨k, Or.inr hk, h⟩
    · rintro ((h | h) | ⟨k, hk | hk, h⟩)
      · exact Or.inl (Or.inl h)
      · exact Or.inr (Or.inl h)
      · exact Or.inl (Or.inr ⟨k, hk, h⟩)
      · exact Or.inr (Or.inr ⟨k, hk, h⟩)

/-- A valuation respects the bounds its variables were declared with. -/
def Bounded (B : List Auth) (δ : Nat → Auth) : Prop :=
  ∀ k b, B[k]? = some b → ∀ t, (δ k).den t → b.den t

/-- The order check on terms, under the bounds of the variables in scope. -/
def ATm.le (B : List Auth) (a b : ATm) : Bool :=
  Auth.le a.lits b.lits &&
    a.vars.all (fun k => b.vars.contains k ||
      (match B[k]? with
       | some bd => Auth.le bd b.lits
       | none => false))

theorem ATm.le_sound {B : List Auth} {a b : ATm} (h : ATm.le B a b = true)
    {δ : Nat → Auth} (hδ : Bounded B δ) (t : Str) (ha : (a.eval δ).den t) : (b.eval δ).den t := by
  simp only [ATm.le, Bool.and_eq_true] at h
  obtain ⟨hl, hv⟩ := h
  rw [ATm.eval_den] at ha ⊢
  rcases ha with ha | ⟨k, hk, hkd⟩
  · exact Or.inl (Auth.le_sound hl t ha)
  · have := List.all_eq_true.mp hv k hk
    simp only [Bool.or_eq_true] at this
    rcases this with hc | hb
    · exact Or.inr ⟨k, by simpa using hc, hkd⟩
    · cases hB : B[k]? with
      | none => simp [hB] at hb
      | some bd =>
        simp only [hB] at hb
        exact Or.inl (Auth.le_sound hb t (hδ k bd hB t hkd))

/-- The patterns two authority terms both write.  A variable is left out: nothing
    says what it shares with the other side. -/
def ATm.inter (a b : ATm) : ATm := .lit (Auth.inter a.lits b.lits)

theorem ATm.inter_sound {a b : ATm} {δ : Nat → Auth} {x : Str}
    (h : ((ATm.inter a b).eval δ).den x) : (a.eval δ).den x ∧ (b.eval δ).den x := by
  have hi : (Auth.inter a.lits b.lits).den x := h
  have := Auth.inter_sound hi
  exact ⟨(ATm.eval_den δ a x).mpr (Or.inl this.1), (ATm.eval_den δ b x).mpr (Or.inl this.2)⟩

/-- Patterns every text within `a` is within: its own, and for each variable the
    bound it was declared with (the whole domain where it has none). -/
def ATm.hull (B : List Auth) (a : ATm) : Auth :=
  a.lits ++ a.vars.flatMap (fun k => (B[k]?).getD Auth.top)

theorem ATm.hull_sound {B : List Auth} {δ : Nat → Auth} (hδ : Bounded B δ) {a : ATm} {x : Str}
    (hx : (a.eval δ).den x) : (ATm.hull B a).den x := by
  rw [ATm.eval_den] at hx
  rw [ATm.hull, Auth.den_append]
  rcases hx with h | ⟨k, hk, hkd⟩
  · exact Or.inl h
  · right
    have hin : ((B[k]?).getD Auth.top).den x := by
      cases hB : B[k]? with
      | none => simpa using Auth.top_den x
      | some bd => simpa using hδ k bd hB x hkd
    obtain ⟨p, hp, hpd⟩ := hin
    exact ⟨p, List.mem_flatMap.mpr ⟨k, hk, hp⟩, hpd⟩

/-- A term with no variable stands for its patterns. -/
theorem ATm.lits_den {a : ATm} (h : a.vars = []) {δ : Nat → Auth} {x : Str}
    (hx : (a.eval δ).den x) : a.lits.den x := by
  rw [ATm.eval_den] at hx
  rcases hx with h' | ⟨k, hk, _⟩
  · exact h'
  · rw [h] at hk; cases hk

/-- Whether the term admits the empty text and no other. -/
def ATm.onlyEmpty (a : ATm) : Bool :=
  a.vars.isEmpty && !a.lits.isEmpty && a.lits.all (fun p => p == .exact [])

theorem ATm.onlyEmpty_den {a : ATm} (h : a.onlyEmpty = true) {δ : Nat → Auth} {x : Str}
    (hx : (a.eval δ).den x) : x = [] := by
  simp only [ATm.onlyEmpty, Bool.and_eq_true, List.isEmpty_iff, List.all_eq_true, beq_iff_eq] at h
  obtain ⟨p, hp, hd⟩ := ATm.lits_den h.1.1 hx
  rw [h.2 p hp] at hd
  exact hd

/-- Whether the term admits no text. -/
def ATm.none (a : ATm) : Bool :=
  a.vars.isEmpty && a.lits.isEmpty

theorem ATm.none_den {a : ATm} (h : a.none = true) {δ : Nat → Auth} {x : Str}
    (hx : (a.eval δ).den x) : False := by
  simp only [ATm.none, Bool.and_eq_true, List.isEmpty_iff] at h
  obtain ⟨p, hp, _⟩ := ATm.lits_den h.1 hx
  rw [h.2] at hp
  cases hp

/-- The most patterns `ATm.cat` writes out one by one. -/
def ATm.catMax : Nat := 1024

/-- The authority of `e₁ ++ e₂` from those of its parts.  A side that admits no text
    gives none.  A side that is only the empty text leaves the other side as it is.
    Otherwise a variable stands for its bound (it is not kept, since nothing says
    what it stands for is a pattern), and each pattern of the left is extended by
    each of the right; where that would be more than `catMax` patterns, the left
    side's patterns are opened instead, which is every text that begins as one of
    them does.  The limit counts a pattern once for each time it is written. -/
def ATm.cat (B : List Auth) (a b : ATm) : ATm :=
  if a.none || b.none then .lit []
  else if a.onlyEmpty then b
  else if b.onlyEmpty then a
  else if (ATm.hull B a).length * (ATm.hull B b).length ≤ ATm.catMax then
    .lit (Auth.cat (ATm.hull B a) (ATm.hull B b))
  else .lit (ATm.hull B a).open

theorem ATm.cat_sound {B : List Auth} {δ : Nat → Auth} (hδ : Bounded B δ) {a b : ATm} {x y : Str}
    (hx : (a.eval δ).den x) (hy : (b.eval δ).den y) :
    ((ATm.cat B a b).eval δ).den (x ++ y) := by
  unfold ATm.cat
  split
  · rename_i h
    simp only [Bool.or_eq_true] at h
    rcases h with h | h
    · exact (ATm.none_den h hx).elim
    · exact (ATm.none_den h hy).elim
  split
  · rename_i h
    rw [ATm.onlyEmpty_den h hx]
    simpa using hy
  split
  · rename_i h
    rw [ATm.onlyEmpty_den h hy, List.append_nil]
    exact hx
  split
  · simp only [ATm.eval]
    exact Auth.cat_sound (ATm.hull_sound hδ hx) (ATm.hull_sound hδ hy)
  · simp only [ATm.eval]
    exact Auth.open_sound (ATm.hull_sound hδ hx) y

end EffectCore
