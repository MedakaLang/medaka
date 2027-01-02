/-
  Effect Core.  A text read as a path: its components, whether the checker
  takes it to be within the pattern `d/*`, what the pattern admits of it by its
  text, the runtime's reading of both over a working directory, and the place
  a text names where no component is a link.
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

/-- Whether the pattern `d/*` is read from the root: its text begins with `/`,
    as it does where `d` is empty. -/
def dirAbs (d : Str) : Bool := isAbs (d ++ ['/'])

theorem dirAbs_of_ne_nil {d : Str} (h : d ≠ []) : dirAbs d = isAbs d := isAbs_append h _

/-- Whether a `..` is among the components. -/
def hasDots (cs : List Str) : Bool := cs.any (· == dots)

theorem hasDots_append (xs ys : List Str) : hasDots (xs ++ ys) = (hasDots xs || hasDots ys) := by
  simp [hasDots, List.any_append]

theorem hasDots_dropLast {cs : List Str} (h : hasDots cs = false) : hasDots cs.dropLast = false := by
  induction cs with
  | nil => rfl
  | cons c cs ih =>
    cases cs with
    | nil => rfl
    | cons c2 cs2 =>
      have h2 : hasDots (c :: c2 :: cs2) = (c == dots || hasDots (c2 :: cs2)) := rfl
      have h3 : hasDots (c :: c2 :: cs2).dropLast = (c == dots || hasDots (c2 :: cs2).dropLast) := rfl
      rw [h2, Bool.or_eq_false_iff] at h
      rw [h3, h.1, ih h.2]
      rfl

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

/-- Components without the `..` that lead them. -/
def dropDots : List Str → List Str
  | [] => []
  | c :: cs => if c = dots then dropDots cs else c :: cs

/-- Components that stay where they start begin with no `..`, so they follow
    whatever is before them unchanged. -/
theorem dropDots_append {ys : List Str} (hy : stays 0 ys = true) (xs : List Str) :
    dropDots (xs ++ ys) = dropDots xs ++ ys := by
  induction xs with
  | nil =>
    cases ys with
    | nil => rfl
    | cons c cs =>
      by_cases hc : c = dots
      · simp [stays, hc] at hy
      · simp [dropDots, hc]
  | cons c cs ih =>
    by_cases hc : c = dots
    · simp [dropDots, hc, ih]
    · simp [dropDots, hc]

/-- The components the checker compares.  It resolves no `..` but one: the
    directory above the root is the root, so a `..` that leads an absolute
    path is dropped.  A `..` that leads a relative path stays, as a component
    no path inside the working directory has. -/
def lex (abs : Bool) (cs : List Str) : List Str := if abs then dropDots cs else cs

theorem lex_append {ys : List Str} (hy : stays 0 ys = true) (abs : Bool) (xs : List Str) :
    lex abs (xs ++ ys) = lex abs xs ++ ys := by
  cases abs
  · rfl
  · simp [lex, dropDots_append hy]

/-- Whether the checker takes a text it sees whole to be within `d/*`: the
    two are read from the same place, the text's components begin with those
    of `d`, a `..` among them compared as any other is, and no `..` follows
    them.  The empty text is within no pattern. -/
def within (d t : Str) : Bool :=
  t != [] && isAbs t == dirAbs d &&
    (lex (dirAbs d) (comps d)).isPrefixOf (lex (dirAbs d) (comps t)) &&
    !hasDots ((lex (dirAbs d) (comps t)).drop (lex (dirAbs d) (comps d)).length)

theorem within_iff {d t : Str} :
    within d t = true ↔
      t ≠ [] ∧ isAbs t = dirAbs d ∧
        ∃ rest, lex (dirAbs d) (comps t) = lex (dirAbs d) (comps d) ++ rest ∧ hasDots rest = false := by
  simp only [within, Bool.and_eq_true, bne_iff_ne, ne_eq, beq_iff_eq, Bool.not_eq_true']
  constructor
  · rintro ⟨⟨⟨h1, h2⟩, h3⟩, h4⟩
    obtain ⟨rest, hr⟩ := List.isPrefixOf_iff_prefix.mp h3
    refine ⟨h1, h2, rest, hr.symm, ?_⟩
    rw [← hr, List.drop_left] at h4
    exact h4
  · rintro ⟨h1, h2, rest, hr, hs⟩
    refine ⟨⟨⟨h1, h2⟩, ?_⟩, ?_⟩
    · exact List.isPrefixOf_iff_prefix.mpr ⟨rest, hr.symm⟩
    · rw [hr, List.drop_left]
      exact hs

/-- What the pattern `d/*` admits of a text by the text alone, whatever the
    working directory is: the text is not empty, the two are read from the
    same place, the text's components begin with those of `d`, and no `..`
    after them removes one of them. -/
def admits (d t : Str) : Bool :=
  t != [] && isAbs t == dirAbs d &&
    (lex (dirAbs d) (comps d)).isPrefixOf (lex (dirAbs d) (comps t)) &&
    stays 0 ((lex (dirAbs d) (comps t)).drop (lex (dirAbs d) (comps d)).length)

theorem admits_iff {d t : Str} :
    admits d t = true ↔
      t ≠ [] ∧ isAbs t = dirAbs d ∧
        ∃ rest, lex (dirAbs d) (comps t) = lex (dirAbs d) (comps d) ++ rest ∧ stays 0 rest = true := by
  simp only [admits, Bool.and_eq_true, bne_iff_ne, ne_eq, beq_iff_eq]
  constructor
  · rintro ⟨⟨⟨h1, h2⟩, h3⟩, h4⟩
    obtain ⟨rest, hr⟩ := List.isPrefixOf_iff_prefix.mp h3
    refine ⟨h1, h2, rest, hr.symm, ?_⟩
    rw [← hr, List.drop_left] at h4
    exact h4
  · rintro ⟨h1, h2, rest, hr, hs⟩
    refine ⟨⟨⟨h1, h2⟩, ?_⟩, ?_⟩
    · exact List.isPrefixOf_iff_prefix.mpr ⟨rest, hr.symm⟩
    · rw [hr, List.drop_left]
      exact hs

/-- What the checker takes to be within a pattern, the pattern admits. -/
theorem within_admits {d t : Str} (h : within d t = true) : admits d t = true := by
  obtain ⟨h1, h2, rest, hr, hs⟩ := within_iff.mp h
  exact admits_iff.mpr ⟨h1, h2, rest, hr, stays_noDots hs 0⟩

/-- A text within a pattern stays within it when a `/` and then components
    with no `..` follow. -/
theorem admits_append {d x : Str} (h : admits d x = true) {y : Str} (hy : hasDots (comps y) = false) :
    admits d (x ++ '/' :: y) = true := by
  obtain ⟨h1, h2, rest, hr, hs⟩ := admits_iff.mp h
  refine admits_iff.mpr ⟨by simp, ?_, rest ++ comps y, ?_, stays_append hs hy⟩
  · rw [isAbs_append h1]
    exact h2
  · rw [comps_append_slash, lex_append (stays_noDots hy 0), hr, List.append_assoc]

/-- Whether the checker takes the pattern `d'/*` to be within `d/*`: the two
    are read from the same place, the components of `d'` begin with those of
    `d`, and no `..` follows them. -/
def under (d d' : Str) : Bool :=
  dirAbs d' == dirAbs d &&
    (lex (dirAbs d) (comps d)).isPrefixOf (lex (dirAbs d) (comps d')) &&
    !hasDots ((lex (dirAbs d) (comps d')).drop (lex (dirAbs d) (comps d)).length)

/-- A pattern within another admits no text the other does not. -/
theorem under_admits {d d' t : Str} (hu : under d d' = true) (h : admits d' t = true) :
    admits d t = true := by
  simp only [under, Bool.and_eq_true, beq_iff_eq, Bool.not_eq_true'] at hu
  obtain ⟨⟨ha, hp⟩, hm⟩ := hu
  obtain ⟨m, hm'⟩ := List.isPrefixOf_iff_prefix.mp hp
  rw [← hm', List.drop_left] at hm
  obtain ⟨h1, h2, rest, hr, hs⟩ := admits_iff.mp h
  rw [ha] at h2 hr
  refine admits_iff.mpr ⟨h1, h2, m ++ rest, ?_, ?_⟩
  · rw [hr, ← hm', List.append_assoc]
  · rw [stays_noDots_append hm]
    exact stays_mono hs (by omega)

/-- A text that is not empty is within the pattern of everything under it:
    what an exact path stands for where a pattern is asked. -/
theorem admits_self {e : Str} (h : e ≠ []) : admits e e = true :=
  admits_iff.mpr ⟨h, (dirAbs_of_ne_nil h).symm, [], by simp, rfl⟩

/-- The names of a path made absolute by its text, as the runtime makes them
    (`mdk_path_text`): the names it starts from and then the components, where
    a `..` that leads the components removes a name it starts from, which is
    no link, and at the root removes nothing.  A `..` after a component stays:
    that component can be a link. -/
def over : List Str → List Str → List Str
  | start, [] => start
  | start, c :: cs => if c = dots then over start.dropLast cs else start ++ c :: cs

/-- The names of a path's absolute text where `cwd` holds those of the working directory. -/
def textAt (cwd : List Str) (abs : Bool) (cs : List Str) : List Str := over (if abs then [] else cwd) cs

theorem over_nil (cs : List Str) : over [] cs = dropDots cs := by
  induction cs with
  | nil => rfl
  | cons c cs ih =>
    by_cases hc : c = dots
    · simp [over, dropDots, hc, ih]
    · simp [over, dropDots, hc]

theorem over_append {ys : List Str} (hy : stays 0 ys = true) (start xs : List Str) :
    over start (xs ++ ys) = over start xs ++ ys := by
  induction xs generalizing start with
  | nil =>
    cases ys with
    | nil => simp [over]
    | cons c cs =>
      by_cases hc : c = dots
      · simp [stays, hc] at hy
      · simp [over, hc]
  | cons c cs ih =>
    by_cases hc : c = dots
    · simp [over, hc, ih]
    · simp [over, hc]

/-- What the pattern `d/*` admits of a text by the text alone in a program
    whose working directory is `cwd`, as the runtime decides it: the text is
    not empty, its absolute names begin with those of `d`, and no `..` after
    them removes one of them. -/
def admitsAt (cwd : List Str) (d t : Str) : Bool :=
  t != [] &&
    (textAt cwd (dirAbs d) (comps d)).isPrefixOf (textAt cwd (isAbs t) (comps t)) &&
    stays 0 ((textAt cwd (isAbs t) (comps t)).drop (textAt cwd (dirAbs d) (comps d)).length)

theorem admitsAt_iff {cwd : List Str} {d t : Str} :
    admitsAt cwd d t = true ↔
      t ≠ [] ∧ ∃ rest, textAt cwd (isAbs t) (comps t) = textAt cwd (dirAbs d) (comps d) ++ rest ∧
        stays 0 rest = true := by
  simp only [admitsAt, Bool.and_eq_true, bne_iff_ne, ne_eq]
  constructor
  · rintro ⟨⟨h1, h3⟩, h4⟩
    obtain ⟨rest, hr⟩ := List.isPrefixOf_iff_prefix.mp h3
    refine ⟨h1, rest, hr.symm, ?_⟩
    rw [← hr, List.drop_left] at h4
    exact h4
  · rintro ⟨h1, rest, hr, hs⟩
    refine ⟨⟨h1, ?_⟩, ?_⟩
    · exact List.isPrefixOf_iff_prefix.mpr ⟨rest, hr.symm⟩
    · rw [hr, List.drop_left]
      exact hs

/-- What a pattern admits whatever the working directory is, the runtime
    admits in each. -/
theorem admits_admitsAt (cwd : List Str) {d t : Str} (h : admits d t = true) :
    admitsAt cwd d t = true := by
  obtain ⟨h1, h2, rest, hr, hs⟩ := admits_iff.mp h
  refine admitsAt_iff.mpr ⟨h1, rest, ?_, hs⟩
  rw [h2]
  cases ha : dirAbs d with
  | true =>
    rw [ha] at hr
    simpa [textAt, over_nil, lex] using hr
  | false =>
    rw [ha] at hr
    simp only [lex, Bool.false_eq_true, ite_false] at hr
    simp only [textAt, Bool.false_eq_true, ite_false]
    rw [hr, over_append hs]

/-- The place components name from a place, where no component is a link:
    each `..` removes the name before it, and at the root removes nothing. -/
def walk : List Str → List Str → List Str
  | st, [] => st
  | st, c :: cs => if c = dots then walk st.dropLast cs else walk (st ++ [c]) cs

theorem walk_noDots {cs : List Str} (h : hasDots cs = false) (st : List Str) :
    walk st cs = st ++ cs := by
  induction cs generalizing st with
  | nil => simp [walk]
  | cons c cs ih =>
    simp only [hasDots, List.any_cons, Bool.or_eq_false_iff, beq_eq_false_iff_ne, ne_eq] at h
    simp only [walk, h.1, ite_false]
    rw [ih (by simpa [hasDots] using h.2)]
    simp

theorem walk_append (st xs ys : List Str) : walk st (xs ++ ys) = walk (walk st xs) ys := by
  induction xs generalizing st with
  | nil => rfl
  | cons c cs ih =>
    by_cases hc : c = dots
    · simp [walk, hc, ih]
    · simp [walk, hc, ih]

/-- Components that stay at or below their start name the same place under
    any place they are walked from. -/
theorem walk_stays {cs acc : List Str} (h : stays acc.length cs = true) (pre : List Str) :
    walk (pre ++ acc) cs = pre ++ walk acc cs := by
  induction cs generalizing acc with
  | nil => rfl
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
        rw [← hacc]
        simp only [walk, hc, ite_true]
        rw [List.dropLast_append_of_ne_nil hne]
        exact ih hlen
    · have hlen : stays (acc ++ [c]).length cs = true := by
        simpa [stays, hc] using h
      simp only [walk, hc, ite_false]
      rw [List.append_assoc]
      exact ih hlen

/-- The runtime's absolute names of a path name the place the path does. -/
theorem walk_over {start : List Str} (hs : hasDots start = false) (cs : List Str) :
    walk [] (over start cs) = walk start cs := by
  induction cs generalizing start with
  | nil => simpa [over, walk] using walk_noDots hs []
  | cons c cs ih =>
    by_cases hc : c = dots
    · simp only [over, walk, hc, ite_true]
      exact ih (hasDots_dropLast hs)
    · simp only [over, hc, ite_false]
      rw [walk_append, walk_noDots hs]
      simp

/-- The place a path names in a program whose working directory is `cwd`,
    where no component is a link. -/
def place (cwd : List Str) (abs : Bool) (cs : List Str) : List Str := walk (if abs then [] else cwd) cs

theorem place_textAt {cwd : List Str} (hc : hasDots cwd = false) (abs : Bool) (cs : List Str) :
    walk [] (textAt cwd abs cs) = place cwd abs cs := by
  cases abs
  · simpa [textAt, place] using walk_over hc cs
  · simpa [textAt, place] using walk_over (start := []) rfl cs

/-- A text names a place at or beneath the directory `d`, where no component
    of either is a link: the place it names is the one `d` names and then
    more names. -/
def beneath (cwd : List Str) (d t : Str) : Prop :=
  ∃ r, place cwd (isAbs t) (comps t) = place cwd (dirAbs d) (comps d) ++ r

/-- What the runtime admits by text names a place at or beneath the
    pattern's directory. -/
theorem admitsAt_beneath {cwd : List Str} (hc : hasDots cwd = false) {d t : Str}
    (h : admitsAt cwd d t = true) : beneath cwd d t := by
  obtain ⟨_, rest, hr, hs⟩ := admitsAt_iff.mp h
  refine ⟨walk [] rest, ?_⟩
  rw [← place_textAt hc, ← place_textAt hc, hr, walk_append]
  simpa using walk_stays (acc := []) (by simpa using hs) (walk [] (textAt cwd (dirAbs d) (comps d)))

/-- A text names a place beneath the directory `d` whose first name there begins
    with `st`, where no component of either is a link. -/
def beneathStem (cwd : List Str) (d st t : Str) : Prop :=
  ∃ c r, place cwd (isAbs t) (comps t) = place cwd (dirAbs d) (comps d) ++ c :: r ∧ st <+: c

/-- What a pattern admits names a place at or beneath its directory, whatever
    the working directory is. -/
theorem admits_beneath {cwd : List Str} (hc : hasDots cwd = false) {d t : Str}
    (h : admits d t = true) : beneath cwd d t :=
  admitsAt_beneath hc (admits_admitsAt cwd h)

theorem within_beneath {cwd : List Str} (hc : hasDots cwd = false) {d t : Str}
    (h : within d t = true) : beneath cwd d t :=
  admits_beneath hc (within_admits h)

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

/-- The runtime admits more than a pattern admits in every working directory:
    a text that climbs out of the working directory and comes back in by its
    name is within `./*` only where the directory has that name. -/
theorem admitsAt_wider : ∃ (cwd : List Str) (d t : Str), admitsAt cwd d t = true ∧ admits d t = false :=
  ⟨[['h']], ['.'], ['.', '.', '/', 'h', '/', 'x'], by decide, by decide⟩

/-- Whether a text is spelled under `d`: it is not empty, it is read from the same
    place and its components begin with those of `d`.  Nothing is said of what follows them, so
    a `..` there may lead out again: this is all the checker knows of a text
    whose end it does not see. -/
def led (d t : Str) : Bool :=
  t != [] && isAbs t == dirAbs d &&
    (lex (dirAbs d) (comps d)).isPrefixOf (lex (dirAbs d) (comps t))

theorem led_iff {d t : Str} :
    led d t = true ↔
      t ≠ [] ∧ isAbs t = dirAbs d ∧
        ∃ rest, lex (dirAbs d) (comps t) = lex (dirAbs d) (comps d) ++ rest := by
  simp only [led, Bool.and_eq_true, bne_iff_ne, ne_eq, beq_iff_eq, List.isPrefixOf_iff_prefix]
  constructor
  · rintro ⟨⟨h0, h1⟩, rest, hr⟩
    exact ⟨h0, h1, rest, hr.symm⟩
  · rintro ⟨h0, h1, rest, hr⟩
    exact ⟨⟨h0, h1⟩, rest, hr.symm⟩

theorem admits_led {d t : Str} (h : admits d t = true) : led d t = true := by
  obtain ⟨h1, h2, rest, hr, _⟩ := admits_iff.mp h
  exact led_iff.mpr ⟨h1, h2, rest, hr⟩

theorem under_led {d d' t : Str} (hu : under d d' = true) (h : led d' t = true) : led d t = true := by
  simp only [under, Bool.and_eq_true, beq_iff_eq] at hu
  obtain ⟨⟨ha, hp⟩, _⟩ := hu
  obtain ⟨m, hm⟩ := List.isPrefixOf_iff_prefix.mp hp
  obtain ⟨h1, h2, rest, hr⟩ := led_iff.mp h
  rw [ha] at h2 hr
  exact led_iff.mpr ⟨h1, h2, m ++ rest, by rw [hr, ← hm, List.append_assoc]⟩

theorem dropDots_prefix (xs ys : List Str) : dropDots xs <+: dropDots (xs ++ ys) := by
  induction xs with
  | nil => exact List.nil_prefix
  | cons c cs ih =>
    by_cases hc : c = dots
    · simpa [dropDots, hc] using ih
    · simp [dropDots, hc]

theorem lex_prefix (abs : Bool) (xs ys : List Str) : lex abs xs <+: lex abs (xs ++ ys) := by
  cases abs
  · exact List.prefix_append _ _
  · simpa [lex] using dropDots_prefix xs ys

/-- What a directory's name, a `/` and any text spell is under the directory. -/
theorem led_slash (d y : Str) : led d (d ++ '/' :: y) = true := by
  have ha : isAbs (d ++ '/' :: y) = dirAbs d := by
    cases d with
    | nil => rfl
    | cons c cs => simp [isAbs, dirAbs]
  obtain ⟨rest, hr⟩ := lex_prefix (dirAbs d) (comps d) (comps y)
  exact led_iff.mpr ⟨by simp, ha, rest, by rw [comps_append_slash, hr]⟩

/-- A text spelled under `d`, followed by a `/` and any text, is spelled under `d`. -/
theorem led_append {d x : Str} (h : led d x = true) (y : Str) :
    led d (x ++ '/' :: y) = true := by
  obtain ⟨hx, h2, rest, hr⟩ := led_iff.mp h
  obtain ⟨more, hm⟩ := lex_prefix (dirAbs d) (comps x) (comps y)
  refine led_iff.mpr ⟨by simp, by rw [isAbs_append hx]; exact h2, rest ++ more, ?_⟩
  rw [comps_append_slash, ← hm, hr, List.append_assoc]

/-- The directory a text is spelled in, and the name it begins there: what is
    before its last `/` and what is after it.  A text with no `/` is a name in
    the working directory. -/
def split : Str → Str × Str
  | t => if '/' ∈ t then (beforeLast t, afterLast t) else (['.'], t)
where
  afterLast : Str → Str
    | [] => []
    | c :: cs => if '/' ∈ cs then afterLast cs else if c = '/' then cs else c :: cs
  beforeLast : Str → Str
    | [] => []
    | c :: cs => if '/' ∈ cs then c :: beforeLast cs else []

theorem split_slash {t : Str} (h : '/' ∈ t) :
    split.beforeLast t ++ '/' :: split.afterLast t = t := by
  induction t with
  | nil => simp at h
  | cons c cs ih =>
    by_cases hs : '/' ∈ cs
    · simp only [split.beforeLast, split.afterLast, hs, ite_true, List.cons_append]
      rw [ih hs]
    · have hc : c = '/' := by
        rcases List.mem_cons.mp h with h | h
        · exact h.symm
        · exact absurd h hs
      simp [split.beforeLast, split.afterLast, hs, hc]

/-- Every text that begins with `s` is spelled under the directory `s` is spelled in. -/
theorem led_split {s t : Str} (hs : s ≠ []) (h : s <+: t) : led (split s).1 t = true := by
  obtain ⟨y, rfl⟩ := h
  by_cases hm : '/' ∈ s
  · have he : s ++ y = split.beforeLast s ++ '/' :: (split.afterLast s ++ y) := by
      have hj := split_slash hm
      have hl : split.beforeLast s ++ '/' :: (split.afterLast s ++ y) =
          (split.beforeLast s ++ '/' :: split.afterLast s) ++ y := by simp
      rw [hl, hj]
    simp only [split, hm, ite_true]
    rw [he]
    exact led_slash _ _
  · simp only [split, hm, ite_false]
    have ha : isAbs (s ++ y) = false := by
      rw [isAbs_append hs]
      cases s with
      | nil => exact absurd rfl hs
      | cons c cs =>
        have : c ≠ '/' := fun e => hm (by simp [e])
        simp [isAbs, this]
    exact led_iff.mpr ⟨by simp [hs], by rw [ha]; decide, comps (s ++ y), by
      have h1 : dirAbs ['.'] = false := by decide
      have h2 : comps ['.'] = [] := by decide
      rw [h1, h2]
      rfl⟩

theorem afterLast_noSlash (t : Str) : '/' ∉ split.afterLast t := by
  induction t with
  | nil => simp [split.afterLast]
  | cons c cs ih =>
    simp only [split.afterLast]
    split
    · exact ih
    · rename_i h
      split
      · exact h
      · rename_i hc
        simp only [List.mem_cons, not_or]
        exact ⟨fun e => hc e.symm, h⟩

theorem split_noSlash (t : Str) : '/' ∉ (split t).2 := by
  simp only [split]
  split
  · exact afterLast_noSlash t
  · rename_i h
    exact h

theorem pieces_noSlash {t : Str} (h : '/' ∉ t) : pieces t = [t] := by
  induction t with
  | nil => rfl
  | cons c cs ih =>
    simp only [List.mem_cons, not_or] at h
    have hc : ¬ c = '/' := fun e => h.1 e.symm
    simp [pieces, hc, ih h.2]

/-- The components of a text and what follows it are those of the directory it is
    spelled in, and then those of the name it begins there and what follows. -/
theorem comps_split (s y : Str) : comps (s ++ y) = comps (split s).1 ++ comps ((split s).2 ++ y) := by
  by_cases hm : '/' ∈ s
  · have hj := split_slash hm
    have he : s ++ y = split.beforeLast s ++ '/' :: (split.afterLast s ++ y) := by
      have hl : split.beforeLast s ++ '/' :: (split.afterLast s ++ y) =
          (split.beforeLast s ++ '/' :: split.afterLast s) ++ y := by simp
      rw [hl, hj]
    simp only [split, hm, ite_true]
    rw [he, comps_append_slash]
  · have h2 : comps ['.'] = [] := by decide
    simp only [split, hm, ite_false, h2, List.nil_append]

/-- What follows a text lengthens its last component or adds to them, so those
    before the last stay. -/
theorem comps_dropLast_prefix (x y : Str) : (comps x).dropLast <+: comps (x ++ y) := by
  have hx := comps_split x []
  rw [List.append_nil, List.append_nil] at hx
  rw [comps_split x y, hx]
  refine List.IsPrefix.trans ?_ (List.prefix_append _ _)
  have h1 : comps (split x).2 = [] ∨ comps (split x).2 = [(split x).2] := by
    simp only [comps, pieces_noSlash (split_noSlash x), List.filter_cons, List.filter_nil]
    split
    · exact Or.inr rfl
    · exact Or.inl rfl
  rcases h1 with h | h
  · rw [h, List.append_nil]
    exact List.dropLast_prefix _
  · rw [h, List.dropLast_concat]
    exact List.prefix_refl _

theorem dropDots_dropLast (cs : List Str) : dropDots cs.dropLast = (dropDots cs).dropLast := by
  induction cs with
  | nil => rfl
  | cons c cs ih =>
    cases cs with
    | nil => by_cases hc : c = dots <;> simp [dropDots, hc]
    | cons c2 cs2 =>
      have h : (c :: c2 :: cs2).dropLast = c :: (c2 :: cs2).dropLast := rfl
      rw [h]
      by_cases hc : c = dots
      · simp only [dropDots, hc, ite_true] at ih ⊢
        exact ih
      · simp [dropDots, hc]

theorem lex_dropLast (abs : Bool) (cs : List Str) : lex abs cs.dropLast = (lex abs cs).dropLast := by
  cases abs
  · rfl
  · exact dropDots_dropLast cs

/-- Whether a text begins with a lone `.`: after a text that ends in `/.` the two
    are a `..`. -/
def dotFirst (t : Str) : Bool := (pieces t).head? == some ['.']

/-- Whether the last component of a directory's text is a name, which a text that
    follows lengthens: not empty, `.` or `..`. -/
def endsInName (d : Str) : Bool := (split d).2 != [] && (split d).2 != ['.'] && (split d).2 != dots

/-- A text spelled under `d`, followed by any text, is spelled under the directory
    that holds `d`. -/
theorem led_lengthened {d x : Str} (hd : endsInName d = true) (h : led d x = true) (y : Str) :
    led (split d).1 (x ++ y) = true := by
  simp only [endsInName, Bool.and_eq_true, bne_iff_ne, ne_eq] at hd
  obtain ⟨⟨h1, h2⟩, h3⟩ := hd
  have hne : d ≠ [] := by
    intro e
    subst e
    exact h1 (by simp [split])
  obtain ⟨hx, ha, rest, hr⟩ := led_iff.mp h
  have habs : dirAbs (split d).1 = dirAbs d := by
    rw [dirAbs_of_ne_nil hne]
    exact (led_iff.mp (led_split hne (List.prefix_refl d))).2.1.symm
  have hcd : comps d = comps (split d).1 ++ [(split d).2] := by
    have := comps_split d []
    rw [List.append_nil, List.append_nil] at this
    rw [this]
    simp [comps, pieces_noSlash (split_noSlash d), h1, h2]
  have hstay : stays 0 [(split d).2] = true := by simp [stays, h3]
  rw [hcd, lex_append hstay, List.append_assoc] at hr
  have hpre : lex (dirAbs d) (comps (split d).1) <+: lex (dirAbs d) (comps x).dropLast := by
    rw [lex_dropLast, hr]
    rw [List.dropLast_append_of_ne_nil (by simp)]
    exact List.prefix_append _ _
  obtain ⟨more, hm⟩ := comps_dropLast_prefix x y
  have hpre2 := hpre.trans (lex_prefix (dirAbs d) (comps x).dropLast more)
  rw [hm] at hpre2
  obtain ⟨tail, ht⟩ := hpre2
  exact led_iff.mpr ⟨by simp [hx], by rw [isAbs_append hx, ha, habs], tail, by rw [habs]; exact ht.symm⟩

/-- A text spelled under the root or under the working directory stays there
    whatever follows it. -/
theorem led_open {d x : Str} (hd : comps d = []) (h : led d x = true) (y : Str) :
    led d (x ++ y) = true := by
  obtain ⟨hx, ha, _⟩ := led_iff.mp h
  have hl : lex (dirAbs d) [] = [] := by cases dirAbs d <;> rfl
  exact led_iff.mpr ⟨by simp [hx], by rw [isAbs_append hx]; exact ha, _, by rw [hd, hl]; rfl⟩

end Path
end EffectCore
