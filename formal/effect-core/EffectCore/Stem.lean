/-
  Effect Core.  Path patterns with a stem, and exact paths.

  `d/st*` holds every path spelled under `d` whose next component begins with
  `st`.  It is what the checker knows of a name that an unseen text lengthens: a
  path within `data/*`, followed by any text, may be `data` itself and then more
  letters, and is within `data*` (`lengthened_steps`, by `lex_lengthen`).

  An exact path holds every spelling of one path: `./a`, `a/` and `a` are one.
-/
import EffectCore.Path
namespace EffectCore.Path

theorem dropDots_append_name (xs : List Str) {c : Str} (hc : c ≠ dots) (r : List Str) :
    dropDots (xs ++ c :: r) = dropDots xs ++ c :: r := by
  induction xs with
  | nil => simp [dropDots, hc]
  | cons x xs ih =>
    by_cases hx : x = dots
    · simpa [dropDots, hx] using ih
    · simp [dropDots, hx]

theorem dropDots_append_ne {xs : List Str} (h : dropDots xs ≠ []) (ys : List Str) :
    dropDots (xs ++ ys) = dropDots xs ++ ys := by
  induction xs with
  | nil => exact absurd rfl h
  | cons x xs ih =>
    by_cases hx : x = dots
    · simp only [dropDots, hx, ite_true] at h
      simpa [dropDots, hx] using ih h
    · simp [dropDots, hx]

theorem dropDots_append_nil {xs : List Str} (h : dropDots xs = []) (ys : List Str) :
    dropDots (xs ++ ys) = dropDots ys := by
  induction xs with
  | nil => rfl
  | cons x xs ih =>
    by_cases hx : x = dots
    · simp only [dropDots, hx, ite_true] at h
      simpa [dropDots, hx] using ih h
    · simp [dropDots, hx] at h

theorem lex_append_name (abs : Bool) (xs : List Str) {c : Str} (hc : c ≠ dots) (r : List Str) :
    lex abs (xs ++ c :: r) = lex abs xs ++ c :: r := by
  cases abs
  · rfl
  · exact dropDots_append_name xs hc r

/-- A component that stays where the components before it end is replaced by
    another, which is no `..`, and more may follow. -/
theorem lex_replace_last {abs : Bool} {xs : List Str} {b : Str} {P : List Str} {c : Str}
    (h : lex abs (xs ++ [b]) = P ++ [c]) {b' : Str} (hd : b ≠ dots → b' ≠ dots) (F : List Str) :
    b = c ∧ lex abs (xs ++ b' :: F) = P ++ b' :: F := by
  cases abs
  · obtain ⟨h1, h2⟩ := List.append_inj' (show xs ++ [b] = P ++ [c] from h) rfl
    exact ⟨by simpa using h2, by rw [h1]; rfl⟩
  · simp only [lex, ite_true] at h ⊢
    by_cases hx : dropDots xs = []
    · rw [dropDots_append_nil hx] at h ⊢
      by_cases hb : b = dots
      · simp [dropDots, hb] at h
      · have hP : P = [] ∧ b = c := by
          simp only [dropDots, hb, ite_false] at h
          cases P with
          | nil => exact ⟨rfl, by simpa using h⟩
          | cons p ps => simp at h
        exact ⟨hP.2, by simp [dropDots, hd hb, hP.1]⟩
    · rw [dropDots_append_ne hx] at h ⊢
      obtain ⟨h1, h2⟩ := List.append_inj' h rfl
      exact ⟨by simpa using h2, by rw [h1]⟩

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

/-- A name followed by any text is a component that begins with the name, and
    maybe more components. -/
theorem comps_name {b : Str} (hs : '/' ∉ b) (h1 : b ≠ []) (h2 : b ≠ ['.']) (y : Str) :
    ∃ p F, comps (b ++ y) = (b ++ p) :: F ∧ (b ≠ dots → b ++ p ≠ dots) := by
  obtain ⟨p, ps, _, hl⟩ := pieces_lengthen hs y
  refine ⟨p, ps.filter (fun q => q != [] && q != ['.']), ?_, ?_⟩
  · have hne : b ++ p ≠ [] := by simp [h1]
    have hnd : b ++ p ≠ ['.'] := by
      intro e
      cases b with
      | nil => exact h1 rfl
      | cons a as =>
        simp only [List.cons_append, List.cons.injEq, List.append_eq_nil_iff] at e
        exact h2 (by rw [e.1, e.2.1])
    simp [comps, hl, hne, hnd]
  · intro hd e
    match b, h1, h2, hd with
    | [a], _, h2, _ =>
      simp only [dots, List.cons_append, List.nil_append, List.cons.injEq] at e
      exact h2 (by rw [e.1])
    | a :: a2 :: as, _, _, hd =>
      simp only [dots, List.cons_append, List.cons.injEq, List.append_eq_nil_iff] at e
      exact hd (by rw [e.1, e.2.1, e.2.2.1]; rfl)

/-- What follows a text lengthens one component of it or none, and leaves those
    before that one as they are. -/
theorem lex_lengthen {abs : Bool} {x : Str} {P : List Str} {c : Str} {r : List Str}
    (h : lex abs (comps x) = P ++ c :: r) (y : Str) :
    ∃ c' r', lex abs (comps (x ++ y)) = P ++ c' :: r' ∧ c <+: c' := by
  have hx := comps_split x []
  rw [List.append_nil, List.append_nil] at hx
  have hxy := comps_split x y
  have hsl := split_noSlash x
  generalize (split x).1 = D at hx hxy
  generalize (split x).2 = b at hx hxy hsl
  by_cases hb : b = [] ∨ b = ['.']
  · have hb0 : comps b = [] := by rcases hb with e | e <;> subst e <;> decide
    rw [hb0, List.append_nil] at hx
    rw [← hx] at hxy
    obtain ⟨w, hw⟩ := lex_prefix abs (comps x) (comps (b ++ y))
    exact ⟨c, r ++ w, by rw [hxy, ← hw, h]; simp, List.prefix_refl c⟩
  · simp only [not_or] at hb
    obtain ⟨p, F, hF, hd⟩ := comps_name hsl hb.1 hb.2 y
    have hb1 : comps b = [b] := by simp [comps, pieces_noSlash hsl, hb.1, hb.2]
    rw [hb1] at hx
    rw [hF] at hxy
    by_cases hr : r = []
    · subst hr
      rw [hx] at h
      obtain ⟨hbc, hl⟩ := lex_replace_last h hd F
      subst hbc
      exact ⟨b ++ p, F, by rw [hxy, hl], List.prefix_append _ _⟩
    · have hdl : lex abs (comps D) = P ++ c :: r.dropLast := by
        have : lex abs (comps D) = (P ++ c :: r).dropLast := by
          rw [← h, hx, ← lex_dropLast, List.dropLast_concat]
        rw [this, List.dropLast_append_of_ne_nil (by simp), List.dropLast_cons_of_ne_nil hr]
      obtain ⟨w, hw⟩ := lex_prefix abs (comps D) ((b ++ p) :: F)
      exact ⟨c, r.dropLast ++ w, by rw [hxy, ← hw, hdl]; simp, List.prefix_refl c⟩

/-- Whether components begin with those of `d` and then one that begins with `st`,
    and hold no `..` from that one on. -/
def steps (d st : Str) (cs : List Str) : Bool :=
  (lex (dirAbs d) (comps d)).isPrefixOf cs &&
    match cs.drop (lex (dirAbs d) (comps d)).length with
    | c :: rest => st.isPrefixOf c && !hasDots (c :: rest)
    | [] => false

theorem steps_iff {d st : Str} {cs : List Str} (h : steps d st cs = true) :
    ∃ c rest, cs = lex (dirAbs d) (comps d) ++ c :: rest ∧ st <+: c := by
  simp only [steps, Bool.and_eq_true] at h
  obtain ⟨h1, h2⟩ := h
  obtain ⟨y, hy⟩ := List.isPrefixOf_iff_prefix.mp h1
  rw [← hy, List.drop_left] at h2
  split at h2
  · rename_i c rest
    simp only [Bool.and_eq_true] at h2
    exact ⟨c, rest, hy.symm, List.isPrefixOf_iff_prefix.mp h2.1⟩
  · cases h2

/-- Whether a text is spelled under `d` by a component that begins with `st`. -/
def ledStem (d st t : Str) : Prop :=
  t ≠ [] ∧ isAbs t = dirAbs d ∧
    ∃ c rest, lex (dirAbs d) (comps t) = lex (dirAbs d) (comps d) ++ c :: rest ∧ st <+: c

/-- Whether two texts spell one path: both begin at the root or neither does, and
    their components are the same.  The empty text spells no path. -/
def same (s t : Str) : Bool :=
  s != [] && t != [] && isAbs t == isAbs s && lex (isAbs s) (comps t) == lex (isAbs s) (comps s)

theorem same_iff {s t : Str} : same s t = true ↔
    s ≠ [] ∧ t ≠ [] ∧ isAbs t = isAbs s ∧ lex (isAbs s) (comps t) = lex (isAbs s) (comps s) := by
  simp only [same, Bool.and_eq_true, bne_iff_ne, ne_eq, beq_iff_eq, and_assoc]

theorem same_self {t : Str} (h : t ≠ []) : same t t = true := same_iff.mpr ⟨h, h, rfl, rfl⟩

theorem same_trans {s t u : Str} (h1 : same s t = true) (h2 : same t u = true) : same s u = true := by
  obtain ⟨a1, _, a3, a4⟩ := same_iff.mp h1
  obtain ⟨_, b2, b3, b4⟩ := same_iff.mp h2
  rw [a3] at b3 b4
  exact same_iff.mpr ⟨a1, b2, b3, b4.trans a4⟩

/-- Two spellings of one path, each followed by a `/` and one text, spell one path. -/
theorem same_slash {s x : Str} (h : same s x = true) (y : Str) :
    same (s ++ '/' :: y) (x ++ '/' :: y) = true := by
  obtain ⟨h1, h2, h3, h4⟩ := same_iff.mp h
  refine same_iff.mpr ⟨by simp, by simp, by rw [isAbs_append h1, isAbs_append h2, h3], ?_⟩
  rw [isAbs_append h1, comps_append_slash, comps_append_slash]
  cases hb : isAbs s with
  | false =>
    rw [hb] at h4
    have h4' : comps x = comps s := h4
    rw [h4']
  | true =>
    rw [hb] at h4
    have h4' : dropDots (comps x) = dropDots (comps s) := h4
    show dropDots _ = dropDots _
    by_cases hn : dropDots (comps s) = []
    · rw [dropDots_append_nil hn, dropDots_append_nil (h4'.trans hn)]
    · rw [dropDots_append_ne hn, dropDots_append_ne (by rw [h4']; exact hn), h4']

/-- Another spelling of a path spelled under a directory is spelled under it. -/
theorem same_led {d s t : Str} (hs : led d s = true) (h : same s t = true) : led d t = true := by
  obtain ⟨_, h2, rest, hr⟩ := led_iff.mp hs
  obtain ⟨_, b2, b3, b4⟩ := same_iff.mp h
  rw [h2] at b3 b4
  exact led_iff.mpr ⟨b2, b3, rest, b4.trans hr⟩

/-- Whether the checker takes an exact text to be within `d/st*`. -/
def withinStem (d st t : Str) : Bool :=
  t != [] && isAbs t == dirAbs d && steps d st (lex (dirAbs d) (comps t))

theorem withinStem_led {d st t : Str} (h : withinStem d st t = true) : ledStem d st t := by
  simp only [withinStem, Bool.and_eq_true, bne_iff_ne, ne_eq, beq_iff_eq] at h
  exact ⟨h.1.1, h.1.2, steps_iff h.2⟩

theorem same_ledStem {d st s t : Str} (hs : ledStem d st s) (h : same s t = true) :
    ledStem d st t := by
  obtain ⟨_, h2, c, rest, hr, hc⟩ := hs
  obtain ⟨_, b2, b3, b4⟩ := same_iff.mp h
  rw [h2] at b3 b4
  exact ⟨b2, b3, c, rest, b4.trans hr, hc⟩

/-- Whether the checker takes `e/*` to be within `d/st*`. -/
def underStem (d st e : Str) : Bool :=
  dirAbs e == dirAbs d && steps d st (lex (dirAbs d) (comps e))

theorem underStem_led {d st e t : Str} (hu : underStem d st e = true) (h : led e t = true) :
    ledStem d st t := by
  simp only [underStem, Bool.and_eq_true, beq_iff_eq] at hu
  obtain ⟨ha, hs⟩ := hu
  obtain ⟨c, rest, he, hc⟩ := steps_iff hs
  obtain ⟨h1, h2, more, hm⟩ := led_iff.mp h
  rw [ha] at h2 hm
  exact ⟨h1, h2, c, rest ++ more, by rw [hm, he]; simp, hc⟩

/-- Whether two texts name one directory. -/
def sameDir (d e : Str) : Bool :=
  dirAbs e == dirAbs d && lex (dirAbs d) (comps e) == lex (dirAbs d) (comps d)

theorem ledStem_led {d st t : Str} (h : ledStem d st t) : led d t = true := by
  obtain ⟨h1, h2, c, rest, hr, _⟩ := h
  exact led_iff.mpr ⟨h1, h2, c :: rest, hr⟩

/-- A stem in the same directory that begins with the other holds no more. -/
theorem sameDir_ledStem {d e st su t : Str} (hd : sameDir d e = true) (hs : st <+: su)
    (h : ledStem e su t) : ledStem d st t := by
  simp only [sameDir, Bool.and_eq_true, beq_iff_eq] at hd
  obtain ⟨h1, h2, c, rest, hr, hc⟩ := h
  rw [hd.1] at h2 hr
  exact ⟨h1, h2, c, rest, by rw [hr, hd.2], hs.trans hc⟩

/-- Every text that begins with `s` is spelled in the directory of `s` by a name
    that begins as the last one of `s` does, where that is a name or the text holds
    no `..`. -/
theorem split_ledStem {s t : Str} (h1 : (split s).2 ≠ []) (h2 : (split s).2 ≠ ['.'])
    (h3 : (split s).2 ≠ dots ∨ hasDots (comps t) = false) (h : s <+: t) : ledStem (split s).1 (split s).2 t := by
  have hne : s ≠ [] := by
    intro e
    subst e
    exact h1 (by simp [split])
  obtain ⟨ht, ha, _⟩ := led_iff.mp (led_split hne h)
  obtain ⟨y, rfl⟩ := h
  obtain ⟨p, F, hF, hd⟩ := comps_name (split_noSlash s) h1 h2 y
  have hn : (split s).2 ++ p ≠ dots := by
    rcases h3 with h3 | h3
    · exact hd h3
    · rw [comps_split s y, hF, hasDots_append, Bool.or_eq_false_iff] at h3
      simpa [hasDots] using (by simpa [hasDots] using h3.2 : _ ∧ _).1
  refine ⟨ht, ha, (split s).2 ++ p, F, ?_, List.prefix_append _ _⟩
  rw [comps_split s y, hF, lex_append_name _ _ hn]

/-- A text within `d/st*` is still within it whatever follows. -/
theorem ledStem_append {d st x : Str} (h : ledStem d st x) (y : Str) : ledStem d st (x ++ y) := by
  obtain ⟨h1, h2, c, rest, hr, hc⟩ := h
  obtain ⟨c', r', hl, hc'⟩ := lex_lengthen hr y
  exact ⟨by simp [h1], by rw [isAbs_append h1]; exact h2, c', r', hl, hc.trans hc'⟩

/-- Whether a `..` follows a name in a path: the checker does not know where such a
    path leads, since the name may be a link. -/
def pops (d : Str) : Bool := hasDots (dropDots (comps d))

/-- A directory's text with the empty and `.` components at its end left out. -/
def trim (d : Str) : Str := go d.length d
where
  go : Nat → Str → Str
    | 0, t => t
    | n + 1, t =>
      if '/' ∈ t ∧ ((split t).2 = [] ∨ (split t).2 = ['.']) then go n (split t).1 else t

theorem trim_go (n : Nat) (t : Str) :
    comps (trim.go n t) = comps t ∧ dirAbs (trim.go n t) = dirAbs t := by
  induction n generalizing t with
  | zero => exact ⟨rfl, rfl⟩
  | succ n ih =>
    simp only [trim.go]
    split
    · rename_i h
      obtain ⟨hm, hb⟩ := h
      have hne : t ≠ [] := by
        intro e
        subst e
        simp at hm
      have h1 := comps_split t []
      rw [List.append_nil, List.append_nil] at h1
      have h0 : comps (split t).2 = [] := by rcases hb with e | e <;> rw [e] <;> decide
      rw [h0, List.append_nil] at h1
      have h2 : dirAbs (split t).1 = dirAbs t := by
        rw [dirAbs_of_ne_nil hne]
        exact (led_iff.mp (led_split hne (List.prefix_refl t))).2.1.symm
      exact ⟨(ih _).1.trans h1.symm, (ih _).2.trans h2⟩
    · exact ⟨rfl, rfl⟩

/-- A text spelled under `d`, followed by any text, is spelled in the directory that
    holds `d` by a name that begins with that of `d`. -/
theorem led_lengthened {d x : Str} (hd : endsInName (trim d) = true) (h : led d x = true) (y : Str) :
    ledStem (split (trim d)).1 (split (trim d)).2 (x ++ y) := by
  obtain ⟨htc, hta⟩ : comps (trim d) = comps d ∧ dirAbs (trim d) = dirAbs d := trim_go _ _
  generalize trim d = e at hd htc hta
  simp only [endsInName, Bool.and_eq_true, bne_iff_ne, ne_eq] at hd
  obtain ⟨⟨h1, h2⟩, h3⟩ := hd
  have hne : e ≠ [] := by
    intro he
    subst he
    exact h1 (by simp [split])
  have habs : dirAbs (split e).1 = dirAbs d := by
    rw [← hta, dirAbs_of_ne_nil hne]
    exact (led_iff.mp (led_split hne (List.prefix_refl e))).2.1.symm
  have hcd : comps d = comps (split e).1 ++ [(split e).2] := by
    have := comps_split e []
    rw [List.append_nil, List.append_nil] at this
    rw [← htc, this]
    simp [comps, pieces_noSlash (split_noSlash e), h1, h2]
  obtain ⟨hx, ha, rest, hr⟩ := led_iff.mp h
  rw [hcd, lex_append_name _ _ h3, List.append_assoc, List.singleton_append] at hr
  obtain ⟨c', r', hl, hc⟩ := lex_lengthen hr y
  exact ⟨by simp [hx], by rw [isAbs_append hx, ha, habs], c', r', by rw [habs]; exact hl, hc⟩

/-- A text spelled under the root or under the working directory stays there
    whatever follows it. -/
theorem led_open {d x : Str} (hd : lex (dirAbs d) (comps d) = []) (h : led d x = true) (y : Str) :
    led d (x ++ y) = true := by
  obtain ⟨hx, ha, _⟩ := led_iff.mp h
  exact led_iff.mpr ⟨by simp [hx], by rw [isAbs_append hx]; exact ha, _, by rw [hd]; rfl⟩

end EffectCore.Path
