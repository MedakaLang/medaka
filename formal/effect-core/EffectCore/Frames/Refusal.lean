/-
  Effect Core, the run-time refusal.

  The checker does not see the end of `"data/" ++ name`, so what it knows of a
  path that a checked program asks for is how the path is spelled (`Pat.den`).
  The run holds the rest: it carries a request out only where every frame in
  force holds the path, read by its text in the working directory
  (`docs/spec/EFFECTS-SEMANTICS.md`, "A file path is confined by the place it
  names").  A request it does not carry out gives the program no file; a read of
  the model gives the empty text in either case, so the trace of `eval` is every
  request made, and `Ev.granted` picks those that were carried out.

  `granted_in_call`: what is carried out under a call names a place its row's
  file elements lead to.  `granted_in_main`: the same of a whole program, which
  runs with the row of `main` in force.  Neither needs the program to check.
  `seen_granted`: what the run refuses of a program that checks has a `..` in it.

  Where no component of a path is a link.  The file system is not in the model.
-/
import EffectCore.Frames.Sound
namespace EffectCore

namespace Path

/-- The absolute names of a text in a program whose working directory is `cwd`. -/
def namesAt (cwd : List Str) (t : Str) : List Str := textAt cwd (isAbs t) (comps t)

/-- What the pattern `d/st*` admits of a text in the working directory `cwd`, as
    the runtime decides it: the text's names begin with those of `d`, the next one
    begins with `st`, and no `..` after that one removes it. -/
def stemAt (cwd : List Str) (d st t : Str) : Bool :=
  t != [] && (textAt cwd (dirAbs d) (comps d)).isPrefixOf (namesAt cwd t) &&
    match (namesAt cwd t).drop (textAt cwd (dirAbs d) (comps d)).length with
    | c :: rest => st.isPrefixOf c && c != dots && stays 0 rest
    | [] => false

/-- A pattern with a stem admits no text that its directory's pattern does not. -/
theorem stemAt_admitsAt {cwd : List Str} {d st t : Str} (h : stemAt cwd d st t = true) :
    admitsAt cwd d t = true := by
  simp only [stemAt, namesAt, Bool.and_eq_true] at h
  obtain ⟨⟨h1, h2⟩, h3⟩ := h
  simp only [admitsAt, Bool.and_eq_true]
  refine ⟨⟨h1, h2⟩, ?_⟩
  split at h3
  · rename_i c rest he
    simp only [Bool.and_eq_true, bne_iff_ne, ne_eq] at h3
    rw [he]
    simp only [stays, h3.1.2, ite_false]
    exact stays_mono h3.2 (by omega)
  · cases h3

/-- What a pattern with a stem admits names a place whose first name beneath the
    directory begins with the stem. -/
theorem stemAt_beneathStem {cwd : List Str} (hc : hasDots cwd = false) {d st t : Str}
    (h : stemAt cwd d st t = true) : beneathStem cwd d st t := by
  simp only [stemAt, namesAt, Bool.and_eq_true] at h
  obtain ⟨⟨_, h2⟩, h3⟩ := h
  obtain ⟨y, hy⟩ := List.isPrefixOf_iff_prefix.mp h2
  rw [← hy, List.drop_left] at h3
  split at h3
  · rename_i c rest
    simp only [Bool.and_eq_true, bne_iff_ne, ne_eq] at h3
    obtain ⟨⟨hp, hd⟩, hs⟩ := h3
    refine ⟨c, walk [] rest, ?_, List.isPrefixOf_iff_prefix.mp hp⟩
    rw [← place_textAt hc, ← place_textAt hc, ← hy, walk_append]
    simp only [walk, hd, ite_false]
    simpa using walk_stays (acc := []) (by simpa using hs)
      (walk [] (textAt cwd (dirAbs d) (comps d)) ++ [c])
  · cases h3

/-- A text with no `..` that is spelled under a directory is one its pattern admits. -/
theorem led_noDots_admits {d t : Str} (h : led d t = true) (ht : hasDots (comps t) = false) :
    admits d t = true := by
  obtain ⟨h1, h2, rest, hr⟩ := led_iff.mp h
  have hl : lex (dirAbs d) (comps t) = comps t := by
    have := lex_append (stays_noDots ht 0) (dirAbs d) []
    simpa [lex, dropDots] using this
  have hd : hasDots rest = false := by
    rw [hl] at hr
    rw [hr, hasDots_append, Bool.or_eq_false_iff] at ht
    exact ht.2
  exact admits_iff.mpr ⟨h1, h2, rest, hr, stays_noDots hd 0⟩

/-- Characters that hold no `/`, in front of a text, lengthen its first piece. -/
theorem pieces_lengthen {st : Str} (hs : '/' ∉ st) (y : Str) :
    ∃ p ps, pieces y = p :: ps ∧ pieces (st ++ y) = (st ++ p) :: ps := by
  induction st with
  | nil =>
    cases hp : pieces y with
    | nil => exact absurd hp (pieces_ne_nil y)
    | cons p ps => exact ⟨p, ps, rfl, by simpa using hp⟩
  | cons c cs ih =>
    simp only [List.mem_cons, not_or] at hs
    obtain ⟨p, ps, h1, h2⟩ := ih hs.2
    have hc : ¬ c = '/' := fun e => hs.1 e.symm
    exact ⟨p, ps, h1, by simp [pieces, hc, h2]⟩

/-- A text with no `..` that begins with `s` is one the pattern `s*` admits,
    where the name `s` begins is not `.` alone. -/
theorem prefix_noDots_stemAt (cwd : List Str) {s t : Str} (hp : s <+: t)
    (hn : (split s).2 ≠ []) (h1 : (split s).2 ≠ ['.'])
    (ht : hasDots (comps t) = false) : stemAt cwd (split s).1 (split s).2 t = true := by
  have hs : s ≠ [] := by
    intro e
    subst e
    exact hn (by simp [split])
  obtain ⟨y, rfl⟩ := hp
  have hst := split_noSlash s
  -- the text's components are the directory's and then a name that begins with the stem
  obtain ⟨p, ps, _, hl⟩ := pieces_lengthen hst y
  have hc : comps ((split s).2 ++ y) =
      ((split s).2 ++ p) :: ps.filter (fun q => q != [] && q != ['.']) := by
    have hne : (split s).2 ++ p ≠ [] := by simp [hn]
    have hnd : (split s).2 ++ p ≠ ['.'] := by
      intro e
      cases hq : (split s).2 with
      | nil => exact hn hq
      | cons a as =>
        rw [hq] at e h1
        simp only [List.cons_append, List.cons.injEq, List.append_eq_nil_iff] at e
        exact h1 (by rw [e.1, e.2.1])
    simp [comps, hl, hne, hnd]
  have hcomps := comps_split s y
  have habs : isAbs (s ++ y) = dirAbs (split s).1 :=
    (led_iff.mp (led_split hs (List.prefix_append s y))).2.1
  rw [hcomps, hasDots_append, Bool.or_eq_false_iff] at ht
  have hnames : namesAt cwd (s ++ y) =
      textAt cwd (dirAbs (split s).1) (comps (split s).1) ++ comps ((split s).2 ++ y) := by
    simp only [namesAt, textAt]
    rw [habs, hcomps, over_append (stays_noDots ht.2 0)]
  have hr := ht.2
  rw [hc] at hr
  simp only [hasDots, List.any_cons, Bool.or_eq_false_iff, beq_eq_false_iff_ne, ne_eq] at hr
  have hrest := stays_noDots (cs := ps.filter (fun q => q != [] && q != ['.']))
    (by simpa [hasDots] using hr.2) 0
  simp only [stemAt, hnames, Bool.and_eq_true]
  refine ⟨⟨by simp [hs], List.isPrefixOf_iff_prefix.mpr (List.prefix_append _ _)⟩, ?_⟩
  rw [List.drop_left, hc]
  simp only [Bool.and_eq_true, bne_iff_ne, ne_eq]
  exact ⟨⟨List.isPrefixOf_iff_prefix.mpr (List.prefix_append _ _), hr.1⟩, hrest⟩

end Path

/-- Whether an element in force holds a path in the working directory `cwd`.  Every
    pattern of a file label is of the path order to the runtime, so one that is
    written as a text is read as the directory and the stem it spells. -/
def Pat.holds (cwd : List Str) : Pat → Str → Bool
  | .exact s, t => s != [] && t != [] && Path.namesAt cwd t == Path.namesAt cwd s
  | .dir d, t => Path.admitsAt cwd d t
  | .pre s, t =>
    if s = [] then true
    else if (Path.split s).2 = [] then Path.admitsAt cwd (Path.split s).1 t
    else Path.stemAt cwd (Path.split s).1 (Path.split s).2 t

def Auth.holds (cwd : List Str) (a : Auth) (t : Str) : Bool := a.any (fun p => p.holds cwd t)

/-- The places an element leads to: the one an exact path names, what is at or
    beneath a pattern's directory, or what is beneath it by a name that begins with the
    pattern's stem.  The whole domain leads anywhere. -/
def Pat.leads (cwd : List Str) : Pat → Str → Prop
  | .exact s, t =>
    Path.place cwd (Path.isAbs t) (Path.comps t) = Path.place cwd (Path.isAbs s) (Path.comps s)
  | .dir d, t => Path.beneath cwd d t
  | .pre s, t => s = [] ∨
      ((Path.split s).2 = [] ∧ Path.beneath cwd (Path.split s).1 t) ∨
      Path.beneathStem cwd (Path.split s).1 (Path.split s).2 t

def Auth.leads (cwd : List Str) (a : Auth) (t : Str) : Prop := ∃ p, p ∈ a ∧ p.leads cwd t

/-- What an element holds is where it leads. -/
theorem Pat.holds_leads {cwd : List Str} (hc : Path.hasDots cwd = false) {p : Pat} {t : Str}
    (h : p.holds cwd t = true) : p.leads cwd t := by
  cases p with
  | exact s =>
    simp only [Pat.holds, Bool.and_eq_true, beq_iff_eq] at h
    simp only [Pat.leads]
    rw [← Path.place_textAt hc, ← Path.place_textAt hc]
    exact congrArg _ h.2
  | dir d => exact Path.admitsAt_beneath hc h
  | pre s =>
    simp only [Pat.holds] at h
    split at h
    · rename_i e
      exact Or.inl e
    · split at h
      · rename_i he
        exact Or.inr (Or.inl ⟨he, Path.admitsAt_beneath hc h⟩)
      · exact Or.inr (Or.inr (Path.stemAt_beneathStem hc h))

theorem Auth.holds_leads {cwd : List Str} (hc : Path.hasDots cwd = false) {a : Auth} {t : Str}
    (h : a.holds cwd t = true) : a.leads cwd t := by
  obtain ⟨p, hp, hh⟩ := List.any_eq_true.mp h
  exact ⟨p, hp, Pat.holds_leads hc hh⟩

/- What the measurement of the runtime does not reach: a lead always spells its own
   stem, and no measured frame is an exact path. -/
example : (Pat.pre "cfg/app".toList).holds ["w".toList] "cfg/app/x".toList = true := by decide
example : (Pat.pre "cfg/app".toList).holds ["w".toList] "cfg/secret".toList = false := by decide
example : (Pat.pre "cfg/app".toList).holds ["w".toList] "cfg".toList = false := by decide
example : (Pat.exact "cfg/app".toList).holds ["w".toList] "./cfg//app/".toList = true := by decide
example : (Pat.exact "cfg/app".toList).holds ["w".toList] "cfg/app/x".toList = false := by decide

/-- Each kind of element leads somewhere and not everywhere. -/
example : ¬ (Pat.exact "cfg/app".toList).leads ["w".toList] "cfg/secret".toList := by
  simp only [Pat.leads]
  decide

example : ¬ (Pat.dir "cfg".toList).leads ["w".toList] "secret".toList := by
  rintro ⟨r, h⟩
  have h' := congrArg (List.take 2) h
  revert h'
  rw [show Path.place ["w".toList] (Path.dirAbs "cfg".toList) (Path.comps "cfg".toList) =
    ["w".toList, "cfg".toList] by decide]
  simp only [List.cons_append, List.nil_append, List.take]
  decide

example : ¬ (Pat.pre "cfg/app".toList).leads ["w".toList] "cfg/secret".toList := by
  rintro (h | ⟨h, _⟩ | ⟨c, r, h, hc⟩)
  · exact absurd h (by decide)
  · exact absurd h (by decide)
  · rw [show Path.place ["w".toList] (Path.isAbs "cfg/secret".toList) (Path.comps "cfg/secret".toList) =
      ["w".toList, "cfg".toList, "secret".toList] by decide,
      show Path.place ["w".toList] (Path.dirAbs (Path.split "cfg/app".toList).1)
        (Path.comps (Path.split "cfg/app".toList).1) = ["w".toList, "cfg".toList] by decide] at h
    simp only [List.cons_append, List.nil_append, List.cons.injEq, true_and] at h
    rw [← h.1] at hc
    exact absurd hc (by decide)

/-- A pattern whose stem is `.` alone, as in `cfg/.*`.  It is set apart because a text
    within it can be spelled through the directory itself: `cfg/./x`. -/
def Pat.dotStem : Pat → Bool
  | .pre s => (Path.split s).2 == ['.']
  | _ => false

/-- Of a path with no `..`, how it is spelled says where it leads: an element it is
    within holds it. -/
theorem Pat.den_holds (cwd : List Str) {p : Pat} {t : Str} (h : p.den t) (ht : t ≠ [])
    (hn : Path.hasDots (Path.comps t) = false) (hs : p.dotStem = false) : p.holds cwd t = true := by
  cases p with
  | exact s =>
    simp only [Pat.den] at h
    subst h
    simp [Pat.holds, ht]
  | dir d => exact Path.admits_admitsAt cwd (Path.led_noDots_admits h hn)
  | pre s =>
    simp only [Pat.dotStem, beq_eq_false_iff_ne, ne_eq] at hs
    simp only [Pat.holds]
    split
    · rfl
    · rename_i hne
      split
      · exact Path.admits_admitsAt cwd (Path.led_noDots_admits (Path.led_split hne h) hn)
      · rename_i hst
        exact Path.prefix_noDots_stemAt cwd h hst hs hn

namespace Frames

/-- Whether a request is carried out in the working directory `cwd`: every frame in
    force holds its path. -/
def Ev.granted (cwd : List Str) : Ev → Bool
  | .read p fs => fs.all (fun F => F.holds cwd p)
  | .print => true

/-- What is carried out while a callee runs, at any depth, names a place the file
    elements of the call's row lead to, whatever the callee asks for.  (`F` is the frame
    the call puts in force; `eval` makes it the file elements of the callee's row.) -/
theorem granted_in_call {cwd : List Str} (hc : Path.hasDots cwd = false) (P : List FunDef) (n : Nat)
    (δ : Nat → Auth) (own : Option ATm) (F : Auth) (fs : List Auth) (vf va : Val) (p : Str)
    (fs' : List Auth) (h : Ev.read p fs' ∈ (apply P n (push δ own F fs) vf va).2)
    (hg : (Ev.read p fs').granted cwd = true) : F.leads cwd p := by
  have hF := (call_frames_in_force P n δ own F fs vf va p fs' h).1
  exact Auth.holds_leads hc (List.all_eq_true.mp hg F hF)

/-- What is carried out while a program runs with `main`'s file elements in force names
    a place they lead to. -/
theorem granted_in_main {cwd : List Str} (hc : Path.hasDots cwd = false) (P : List FunDef) (n : Nat)
    (F : Auth) (main : Tm) (p : Str) (fs' : List Auth)
    (h : Ev.read p fs' ∈ (eval P n [] [] [F] [] main).2)
    (hg : (Ev.read p fs').granted cwd = true) : F.leads cwd p := by
  have hs := under_eval P n [] [] [F] [] main p fs' h
  exact Auth.holds_leads hc (List.all_eq_true.mp hg F (hs.subset (by simp)))

/-- The theorem on refusals.  Where every function of a program checks, `main` checks
    at a row, and the program runs with that row in force, a path it asks for that is
    not empty and has no `..` is refused by no frame, unless a frame has a pattern whose
    stem is `.` alone. -/
theorem seen_granted {P : List FunDef} {main : Tm} {t : Ty} {r : Row}
    (hP : checkProg P = true) (hm : infer P [] [] main = some (t, r)) (cwd : List Str) (n : Nat)
    (p : Str) (fs' : List Auth)
    (h : Ev.read p fs' ∈ (eval P n [] [] [(r.eval (val []) (valr [])).fr] [] main).2)
    (hp : p ≠ []) (hn : Path.hasDots (Path.comps p) = false)
    (hs : ∀ F, F ∈ fs' → ∀ q, q ∈ F → q.dotStem = false) :
    (Ev.read p fs').granted cwd = true := by
  have hB : Bounded [] (val []) := by intro k b hb; simp at hb
  have hW : Wide [(r.eval (val []) (valr [])).fr] (r.eval (val []) (valr [])) := by
    intro F hF q hq
    simp at hF
    subst hF
    exact hq
  have hok := ((fundamental (checkProg_sound hP) (infer_sound hm) [] [] hB [] EnvOK.nil n _ hW).1 _ h).2
  refine List.all_eq_true.mpr fun F hF => ?_
  obtain ⟨q, hq, hd⟩ := hok F hF
  exact List.any_eq_true.mpr ⟨q, hq, Pat.den_holds cwd hd hp hn (hs F hF q hq)⟩

end Frames
end EffectCore
