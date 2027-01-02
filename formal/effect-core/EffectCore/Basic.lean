/-
  Effect Core.  The authority domain: patterns over texts, the order check and
  the abstraction of `++`.  A pattern is of the text order (an exact text, every
  text that begins with one) or of the path order (`d/*`, `d/st*` and an exact
  path: `EffectCore/Path.lean`, `EffectCore/Stem.lean`).
-/
import EffectCore.Stem

namespace EffectCore

/-- One element of the domain: an exact text, every text that begins with one,
    every path spelled under a directory, every one whose next component there
    begins with a stem, or every spelling of one path.  A signature on a file
    label writes the last three.  A text the checker sees is an exact text, and one
    it sees the beginning of is a text that begins so, whatever the label. -/
inductive Pat where
  | exact (s : Str)
  | pre (s : Str)
  | dir (d : Str)
  | stem (d st : Str)
  | file (s : Str)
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
  | .stem d st, t => Path.ledStem d st t
  | .file s, t => Path.same s t = true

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
  | .pre s, _ => s == []
  | .exact s, .exact t => s == t
  | .exact _, _ => false
  | .dir d, .exact t => Path.within d t
  | .dir d, .pre s => s != [] && (Path.split s).2 != Path.dots && Path.under d (Path.split s).1
  | .dir d, .dir e => Path.under d e
  | .dir d, .stem e _ => Path.under d e
  | .dir d, .file s => Path.within d s
  | .stem d st, .exact t => Path.withinStem d st t
  | .stem d st, .pre s =>
    s != [] && (Path.split s).2 != Path.dots &&
      (Path.underStem d st (Path.split s).1 ||
        (Path.split s).2 != [] && (Path.split s).2 != ['.'] &&
          Path.sameDir d (Path.split s).1 && st.isPrefixOf (Path.split s).2)
  | .stem d st, .dir e => Path.underStem d st e
  | .stem d st, .stem e su =>
    Path.sameDir d e && st.isPrefixOf su || Path.underStem d st e
  | .stem d st, .file s => Path.withinStem d st s
  | .file s, .exact t => Path.same s t
  | .file s, .file t => Path.same s t
  | .file _, _ => false

theorem Pat.covers_sound {q p : Pat} (h : q.covers p = true) (t : Str) (hp : p.den t) : q.den t := by
  cases q with
  | exact s =>
    cases p with
    | exact s' =>
      simp only [Pat.covers, beq_iff_eq] at h
      simp only [Pat.den] at hp ⊢
      subst h
      exact hp
    | pre _ | dir _ | stem _ _ | file _ => simp [Pat.covers] at h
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
    | dir _ | stem _ _ | file _ =>
      simp only [Pat.covers, beq_iff_eq] at h
      subst h
      simp [Pat.den]
  | dir d =>
    simp only [Pat.covers] at h
    cases p with
    | exact s' =>
      simp only [Pat.den] at hp ⊢
      subst hp
      exact Path.admits_led (Path.within_admits h)
    | pre s =>
      simp only [Bool.and_eq_true, bne_iff_ne, ne_eq] at h
      exact Path.under_led h.2 (Path.led_split h.1.1 hp)
    | dir e => exact Path.under_led h hp
    | stem e su => exact Path.under_led h (Path.ledStem_led hp)
    | file s => exact Path.same_led (Path.admits_led (Path.within_admits h)) hp
  | stem d st =>
    simp only [Pat.covers] at h
    cases p with
    | exact s' =>
      simp only [Pat.den] at hp ⊢
      subst hp
      exact Path.withinStem_led h
    | pre s =>
      simp only [Bool.and_eq_true, Bool.or_eq_true, bne_iff_ne, ne_eq,
        List.isPrefixOf_iff_prefix] at h
      obtain ⟨⟨h0, h3⟩, h4⟩ := h
      rcases h4 with hu | ⟨⟨⟨h1, h2⟩, hd⟩, hst⟩
      · exact Path.underStem_led hu (Path.led_split h0 hp)
      · exact Path.sameDir_ledStem hd hst (Path.split_ledStem h1 h2 (Or.inl h3) hp)
    | dir e => exact Path.underStem_led h hp
    | stem e su =>
      simp only [Bool.or_eq_true, Bool.and_eq_true, List.isPrefixOf_iff_prefix] at h
      rcases h with ⟨hd, hst⟩ | hu
      · exact Path.sameDir_ledStem hd hst hp
      · exact Path.underStem_led hu (Path.ledStem_led hp)
    | file s => exact Path.same_ledStem (Path.withinStem_led h) hp
  | file s =>
    cases p with
    | exact t =>
      simp only [Pat.den] at hp ⊢
      subst hp
      exact h
    | file t => exact Path.same_trans h hp
    | pre _ | dir _ | stem _ _ => simp [Pat.covers] at h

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

/-- A pattern for what two patterns both admit, where one holds the other. -/
def Pat.inter (p q : Pat) : Option Pat :=
  if p.covers q then some q else if q.covers p then some p else none

theorem Pat.inter_sound {p q r : Pat} (h : p.inter q = some r) {x : Str} (hx : r.den x) :
    p.den x ∧ q.den x := by
  unfold Pat.inter at h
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
    lengthen: `d*`, in the directory that holds `d`.  The root and the working
    directory have no name to lengthen.  A directory whose path holds a `..` after
    a name, or ends in one, gives the whole domain. -/
def Pat.lengthened (d : Str) : Pat :=
  if Path.lex (Path.dirAbs d) (Path.comps d) = [] then .dir d
  else if !Path.pops d && Path.endsInName (Path.trim d) then
    .stem (Path.split (Path.trim d)).1 (Path.split (Path.trim d)).2
  else .pre []

theorem Pat.lengthened_sound {d x : Str} (h : Path.led d x = true) (y : Str) :
    (Pat.lengthened d).den (x ++ y) := by
  unfold Pat.lengthened
  split
  · rename_i hc
    exact Path.led_open hc h y
  split
  · rename_i hn
    simp only [Bool.and_eq_true] at hn
    exact Path.led_lengthened hn.2 h y
  · simp [Pat.den]

/-- What a text within `p`, followed by a text nothing is known of, is within. -/
def Pat.open : Pat → Pat
  | .exact s => .start s
  | .pre s => .pre s
  | .dir d => .lengthened d
  | .stem d st => if Path.pops d then .pre [] else .stem d st
  | .file s => .lengthened s

/-- Every spelling of a path is spelled under the path. -/
theorem Path.same_led_self {s x : Str} (h : Path.same s x = true) : Path.led s x = true :=
  Path.same_led (Path.admits_led (Path.admits_self (Path.same_iff.mp h).1)) h

theorem Pat.open_sound {p : Pat} {x : Str} (h : p.den x) (y : Str) : p.open.den (x ++ y) := by
  cases p with
  | exact s =>
    simp only [Pat.den] at h
    subst h
    exact Pat.start_sound _ _
  | pre s => exact List.IsPrefix.trans h (List.prefix_append _ _)
  | dir _ => exact Pat.lengthened_sound h y
  | stem _ _ =>
    simp only [Pat.open]
    split
    · simp [Pat.den]
    · exact Path.ledStem_append h y
  | file _ => exact Pat.lengthened_sound (Path.same_led_self h) y

/-- What an exact path spelled `w`, followed by a text the checker does not see, is
    within: the pattern of the directory the whole is spelled in, with the
    name begun there as its stem. -/
def Pat.begun (w : Str) : Pat :=
  if (Path.split w).2 = [] ∨ (Path.split w).2 = ['.'] then .dir (Path.split w).1
  else if (Path.split w).2 = Path.dots then .pre []
  else .stem (Path.split w).1 (Path.split w).2

theorem Pat.begun_sound {w u : Str} (hw : w ≠ []) {y : Str} (h : Path.same (w ++ y) u = true) :
    (Pat.begun w).den u := by
  have hp : w <+: w ++ y := List.prefix_append _ _
  unfold Pat.begun
  split
  · exact Path.same_led (Path.led_split hw hp) h
  · rename_i hb
    simp only [not_or] at hb
    split
    · simp [Pat.den]
    · rename_i hd
      exact Path.same_ledStem (Path.split_ledStem hb.1 hb.2 (Or.inl hd) hp) h

/-- The pattern `p` followed by a text the checker sees to begin with `t`.  Where
    `t` begins with `/` and holds no `..` it ends the last component of what is before
    it, whatever that is, so a path pattern keeps what follows.  An exact path followed
    by a `/` is spelled whole up to where `t` ends, a `..` included.  Any other text
    lengthens the last name (`Pat.open`).  A `..` the checker sees in `t` leads to
    the whole domain, as does a `.` at its front after a path pattern, which the
    text before it may make a `..`. -/
def Pat.then (p : Pat) (t : Str) : Pat :=
  match p, t with
  | .file s, '/' :: _ => .begun (s ++ t)
  | _, _ =>
  if Path.hasDots (Path.comps t) then .pre []
  else match p with
    | .exact _ | .pre _ => p.open
    | .file _ => if Path.dotFirst t then .pre [] else p.open
    | .dir _ | .stem _ _ =>
      if Path.ledNoDots t then p else if Path.dotFirst t then .pre [] else p.open

theorem Pat.then_sound {p : Pat} {x t : Str} (hx : p.den x) (y : Str) :
    (p.then t).den (x ++ (t ++ y)) := by
  have htop : ∀ z, (Pat.pre []).den z := by simp [Pat.den]
  have hop := Pat.open_sound hx (t ++ y)
  unfold Pat.then
  split
  · rename_i z
    refine Pat.begun_sound (y := y) (by simp) ?_
    have := Path.same_slash hx (z ++ y)
    simpa using this
  split
  · exact htop _
  · split
    · exact hop
    · exact hop
    · split
      · exact htop _
      · exact hop
    · split
      · rename_i e
        obtain ⟨z, rfl, _⟩ := Path.ledNoDots_iff.mp e
        exact Path.led_append hx (z ++ y)
      · split
        · exact htop _
        · exact hop
    · split
      · exact Path.ledStem_append hx _
      · split
        · exact htop _
        · exact hop

/-- A text within `p` followed by a text within `q`. -/
def Pat.cat : Pat → Pat → Pat
  | .exact s, .exact t => .exact (s ++ t)
  | .exact s, .pre t => .start (s ++ t)
  | .file s, .exact ('/' :: t) => .file (s ++ '/' :: t)
  | p, .exact t => p.then t
  | p, .pre t => p.then t
  | p, _ => p.open

theorem Pat.cat_sound {p q : Pat} {x y : Str} (hx : p.den x) (hy : q.den y) :
    (p.cat q).den (x ++ y) := by
  unfold Pat.cat
  split
  · simp only [Pat.den] at hx hy ⊢
    rw [hx, hy]
  · simp only [Pat.den] at hx
    subst hx
    obtain ⟨z, rfl⟩ := hy
    rw [← List.append_assoc]
    exact Pat.start_sound _ _
  · simp only [Pat.den] at hy
    subst hy
    exact Path.same_slash hx _
  · simp only [Pat.den] at hy
    subst hy
    simpa using Pat.then_sound (t := y) hx []
  · obtain ⟨z, rfl⟩ := hy
    exact Pat.then_sound hx z
  · exact Pat.open_sound hx y

/-- What an exact text stands for where a pattern is asked: the pattern of the
    text itself and everything beneath it, spelled from the text as written, a
    `..` included.  The empty text names no directory and stands for the whole
    domain. -/
def Pat.close : Pat → Pat
  | .exact e | .file e => if e != [] then .dir e else .pre []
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
  | file e =>
    have he : (e != []) = true := by simpa using (Path.same_iff.mp h).1
    simp only [Pat.close, he, ite_true]
    exact Path.same_led_self h
  | pre _ | dir _ | stem _ _ => exact h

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

/-- Which patterns a variable may stand for: any, or only those a text may be appended
    to.  `(p : String @Store*)` is of `texts` and `(p : String @FileRead*)` of `paths`. -/
inductive Range where
  | any
  | texts
  | paths
  deriving DecidableEq, Repr

/-- Whether a pattern is in a range.  An exact element is in neither of the last two. -/
def Range.has : Range → Pat → Bool
  | .any, _ => true
  | .texts, .pre _ => true
  | .paths, .pre _ | .paths, .dir _ | .paths, .stem _ _ => true
  | _, _ => false

def Range.holds (r : Range) (a : Auth) : Bool := a.all r.has

/-- Whether everything in the first range is in the second. -/
def Range.within : Range → Range → Bool
  | _, .any => true
  | .texts, .paths => true
  | r, s => r == s

theorem Range.within_holds {r s : Range} (h : r.within s = true) {a : Auth} (ha : r.holds a = true) :
    s.holds a = true := by
  simp only [Range.holds, List.all_eq_true] at ha ⊢
  intro p hp
  have := ha p hp
  cases r <;> cases s <;> cases p <;> simp_all [Range.within, Range.has]

/-- Whether each pattern of a range still holds a text within it once a text that
    begins with `t` follows.  A pattern of the text order does, and one of the path order where
    `t` begins with `/`; a `..` in `t` leads out of any. -/
def Range.keeps : Range → Str → Bool
  | .any, _ => false
  | .texts, t => !Path.hasDots (Path.comps t)
  | .paths, t => Path.ledNoDots t

theorem Range.keeps_sound {r : Range} {t : Str} (h : r.keeps t = true) {a : Auth}
    (ha : r.holds a = true) {x : Str} (hx : a.den x) (y : Str) : a.den (x ++ (t ++ y)) := by
  obtain ⟨p, hp, hd⟩ := hx
  refine ⟨p, hp, ?_⟩
  have hr : r.has p = true := List.all_eq_true.mp ha p hp
  cases r with
  | any => simp [Range.keeps] at h
  | texts =>
    cases p with
    | pre s => exact List.IsPrefix.trans hd (List.prefix_append _ _)
    | exact _ | dir _ | stem _ _ | file _ => simp [Range.has] at hr
  | paths =>
    obtain ⟨z, rfl, _⟩ := Path.ledNoDots_iff.mp h
    cases p with
    | pre s => exact List.IsPrefix.trans hd (List.prefix_append _ _)
    | dir d => exact Path.led_append hd (z ++ y)
    | stem d st => exact Path.ledStem_append hd _
    | exact _ | file _ => simp [Range.has] at hr

/-- What a variable is declared with: the authority it stays within, and its range. -/
structure Bound where
  auth : Auth
  range : Range := .any
  deriving DecidableEq, Repr

instance : Coe Auth Bound := ⟨fun a => { auth := a }⟩

/-- A valuation respects the bounds its variables were declared with. -/
def Bounded (B : List Bound) (δ : Nat → Auth) : Prop :=
  ∀ k b, B[k]? = some b → (∀ t, (δ k).den t → b.auth.den t) ∧ b.range.holds (δ k) = true

/-- The order check on terms, under the bounds of the variables in scope. -/
def ATm.le (B : List Bound) (a b : ATm) : Bool :=
  Auth.le a.lits b.lits &&
    a.vars.all (fun k => b.vars.contains k ||
      (match B[k]? with
       | some bd => Auth.le bd.auth b.lits
       | none => false))

theorem ATm.le_sound {B : List Bound} {a b : ATm} (h : ATm.le B a b = true)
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
        exact Or.inl (Auth.le_sound hb t ((hδ k bd hB).1 t hkd))

/-- The patterns two authority terms both write.  A variable is left out: nothing
    says what it shares with the other side. -/
def ATm.inter (a b : ATm) : ATm := .lit (Auth.inter a.lits b.lits)

theorem ATm.inter_sound {a b : ATm} {δ : Nat → Auth} {x : Str}
    (h : ((ATm.inter a b).eval δ).den x) : (a.eval δ).den x ∧ (b.eval δ).den x := by
  have hi : (Auth.inter a.lits b.lits).den x := h
  have := Auth.inter_sound hi
  exact ⟨(ATm.eval_den δ a x).mpr (Or.inl this.1), (ATm.eval_den δ b x).mpr (Or.inl this.2)⟩

/-- Patterns every text within `a` is within: its own, and for each variable the
    bound it was declared with (the whole domain where it has none).  The variables
    `ks` are left out. -/
def ATm.hull (B : List Bound) (a : ATm) (ks : List Nat := []) : Auth :=
  a.lits ++ (a.vars.filter (!ks.contains ·)).flatMap (fun k => ((B[k]?).map (·.auth)).getD Auth.top)

theorem ATm.hull_sound {B : List Bound} {δ : Nat → Auth} (hδ : Bounded B δ) {a : ATm} {x : Str}
    (hx : (a.eval δ).den x) (ks : List Nat := []) :
    (ATm.hull B a ks).den x ∨ ∃ k, k ∈ ks ∧ (δ k).den x := by
  rw [ATm.eval_den] at hx
  rw [ATm.hull, Auth.den_append]
  rcases hx with h | ⟨k, hk, hkd⟩
  · exact Or.inl (Or.inl h)
  by_cases hks : k ∈ ks
  · exact Or.inr ⟨k, hks, hkd⟩
  · left; right
    have hin : (((B[k]?).map (·.auth)).getD Auth.top).den x := by
      cases hB : B[k]? with
      | none => simpa using Auth.top_den x
      | some bd => simpa using (hδ k bd hB).1 x hkd
    obtain ⟨p, hp, hpd⟩ := hin
    exact ⟨p, List.mem_flatMap.mpr ⟨k, by simp [hk, hks], hp⟩, hpd⟩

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

/-- Whether `q` may be left out of an authority that has `p`: `p` covers it, and where `p`
    is of the text order, `q` has no `..` and does not stop on a `.`, which the
    next text may make one.  The text `a/../x` begins with `a/`, and a path pattern asked
    of the two afterwards holds the one and not the other. -/
def Pat.absorbs (p q : Pat) : Bool :=
  p == q || p.covers q && match p, q with
    | .pre (_ :: _), .exact t | .pre (_ :: _), .pre t =>
      !Path.hasDots (Path.comps t) && (Path.split t).2 != ['.']
    | _, _ => true

theorem Pat.absorbs_sound {p q : Pat} (h : p.absorbs q = true) (t : Str) (hd : q.den t) : p.den t := by
  simp only [Pat.absorbs, Bool.or_eq_true, Bool.and_eq_true, beq_iff_eq] at h
  rcases h with h | h
  · exact h ▸ hd
  · exact Pat.covers_sound h.1 t hd

/-- What a pattern stands for where one of a range is asked: itself, or the pattern it
    begins.  A text with a `..`, or that stops on a `.`, begins none but the whole domain. -/
def Range.close : Range → Pat → Pat
  | .any, p => p
  | .texts, .exact e =>
    if Path.hasDots (Path.comps e) || (Path.split e).2 == ['.'] then .pre [] else .pre e
  | .texts, .pre e => .pre e
  | .texts, _ => .pre []
  | .paths, p => p.close

theorem Range.close_has (r : Range) (p : Pat) : r.has (r.close p) = true := by
  cases r with
  | any => rfl
  | texts =>
    cases p with
    | exact e =>
      simp only [Range.close]
      split <;> rfl
    | _ => rfl
  | paths =>
    cases p with
    | exact e | file e =>
      simp only [Range.close, Pat.close]
      split <;> rfl
    | _ => rfl

theorem Range.close_sound (r : Range) {p : Pat} {t : Str} (h : p.den t) : (r.close p).den t := by
  cases r with
  | any => exact h
  | paths => exact Pat.close_sound h
  | texts =>
    cases p with
    | exact e =>
      simp only [Pat.den] at h
      subst h
      simp only [Range.close]
      split
      · exact List.nil_prefix
      · exact List.prefix_refl _
    | pre e => exact h
    | dir _ | stem _ _ | file _ => simp [Range.close, Pat.den]

/-- An authority with no pattern another of its patterns absorbs.  Of two that absorb
    each other, as two spellings of one path do, the first stays. -/
def Auth.norm (a : Auth) : Auth := go [] a
where
  go : Auth → Auth → Auth
    | kept, [] => kept
    | kept, p :: rest =>
      if kept.any (·.absorbs p) then go kept rest
      else go (kept.filter (fun q => !p.absorbs q) ++ [p]) rest

theorem Auth.norm_go (a kept : Auth) (t : Str) (h : Auth.den kept t ∨ Auth.den a t) :
    (Auth.norm.go kept a).den t := by
  induction a generalizing kept with
  | nil =>
    rcases h with h | ⟨_, hp, _⟩
    · exact h
    · cases hp
  | cons p rest ih =>
    simp only [Auth.norm.go]
    split
    · rename_i hc
      obtain ⟨q, hq, hqp⟩ := List.any_eq_true.mp hc
      apply ih
      rcases h with h | ⟨r, hr, hd⟩
      · exact Or.inl h
      · rcases List.mem_cons.mp hr with e | hr
        · subst e
          exact Or.inl ⟨q, hq, Pat.absorbs_sound hqp t hd⟩
        · exact Or.inr ⟨r, hr, hd⟩
    · apply ih
      rcases h with ⟨r, hr, hd⟩ | ⟨r, hr, hd⟩
      · left
        by_cases hc : p.absorbs r = true
        · exact ⟨p, by simp, Pat.absorbs_sound hc t hd⟩
        · exact ⟨r, by simp [hr, hc], hd⟩
      · rcases List.mem_cons.mp hr with e | hr
        · subst e
          exact Or.inl ⟨r, by simp, hd⟩
        · exact Or.inr ⟨r, hr, hd⟩

theorem Auth.norm_sound {a : Auth} {t : Str} (h : a.den t) : a.norm.den t :=
  Auth.norm_go a [] t (Or.inr h)

/-- The most patterns `ATm.cat` writes out one by one. -/
def ATm.catMax : Nat := 1024

/-- The text the checker sees a value within a pattern to begin with.  One it knows by
    its type at a path it sees nothing of. -/
def Pat.lead : Pat → Str
  | .exact t | .pre t => t
  | _ => []

theorem Pat.lead_sound {p : Pat} {y : Str} (h : p.den y) : ∃ z, y = p.lead ++ z := by
  cases p with
  | exact t => exact ⟨[], by simpa [Pat.lead, Pat.den] using h⟩
  | pre t =>
    obtain ⟨z, hz⟩ := h
    exact ⟨z, hz.symm⟩
  | dir _ | stem _ _ | file _ => exact ⟨y, rfl⟩

/-- The variables of `a` that a text within `h` may follow. -/
def ATm.kept (B : List Bound) (a : ATm) (h : Auth) : List Nat :=
  a.vars.filter fun k =>
    match B[k]? with
    | some b => h.all (fun q => b.range.keeps q.lead)
    | .none => false

theorem ATm.kept_sound {B : List Bound} {δ : Nat → Auth} (hδ : Bounded B δ) {a : ATm} {h : Auth}
    {k : Nat} (hk : k ∈ ATm.kept B a h) {x y : Str} (hx : (δ k).den x) (hy : h.den y) :
    (δ k).den (x ++ y) := by
  obtain ⟨q, hq, hqy⟩ := hy
  obtain ⟨z, rfl⟩ := Pat.lead_sound hqy
  simp only [ATm.kept, List.mem_filter] at hk
  cases hB : B[k]? with
  | none => simp [hB] at hk
  | some b =>
    simp only [hB] at hk
    exact Range.keeps_sound (List.all_eq_true.mp hk.2 q hq) (hδ k b hB).2 hx z

/-- A term and some variables beside it. -/
def ATm.withVars (a : ATm) (ks : List Nat) : ATm := ks.foldl (fun acc k => .join acc (.var k)) a

theorem ATm.withVars_den {δ : Nat → Auth} (ks : List Nat) (a : ATm) {x : Str}
    (h : (a.eval δ).den x ∨ ∃ k, k ∈ ks ∧ (δ k).den x) : ((a.withVars ks).eval δ).den x := by
  induction ks generalizing a with
  | nil =>
    rcases h with h | ⟨k, hk, _⟩
    · exact h
    · cases hk
  | cons j ks ih =>
    apply ih (.join a (.var j))
    rcases h with h | ⟨k, hk, hd⟩
    · exact Or.inl ((Auth.den_append _ _ _).mpr (Or.inl h))
    · rcases List.mem_cons.mp hk with e | hk
      · subst e
        exact Or.inl ((Auth.den_append _ _ _).mpr (Or.inr hd))
      · exact Or.inr ⟨k, hk, hd⟩

/-- The authority of `e₁ ++ e₂` from those of its parts.  A side that admits no text
    gives none.  A side that is only the empty text leaves the other side as it is.
    Otherwise a variable on the left stays where its range says that what it stands
    for keeps the suffix (`ATm.kept`).  Any other variable stands for its bound, since it
    may stand for an exact text, and each pattern of the left is extended by
    each of the right; where that would be more than `catMax` patterns, the left
    side's patterns are opened instead, which is every text that begins as one of
    them does.  A pattern another one covers is left out first, so that the limit
    counts what an authority is and not how it is written. -/
def ATm.cat (B : List Bound) (a b : ATm) : ATm :=
  if a.none || b.none then .lit []
  else if a.onlyEmpty then b
  else if b.onlyEmpty then a
  else
    let right := (ATm.hull B b).norm
    let ks := ATm.kept B a right
    let left := (ATm.hull B a ks).norm
    (ATm.lit (if left.length * right.length ≤ ATm.catMax then Auth.cat left right else left.open)).withVars ks

theorem ATm.cat_sound {B : List Bound} {δ : Nat → Auth} (hδ : Bounded B δ) {a b : ATm} {x y : Str}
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
  have hr : (ATm.hull B b).norm.den y := by
    rcases ATm.hull_sound hδ hy with h | ⟨_, h, _⟩
    · exact Auth.norm_sound h
    · cases h
  apply ATm.withVars_den
  rcases ATm.hull_sound hδ hx (ATm.kept B a (ATm.hull B b).norm) with h | ⟨k, hk, hd⟩
  · left
    simp only [ATm.eval]
    split
    · exact Auth.cat_sound (Auth.norm_sound h) hr
    · exact Auth.open_sound (Auth.norm_sound h) y
  · exact Or.inr ⟨k, hk, ATm.kept_sound hδ hk hd hr⟩

end EffectCore
