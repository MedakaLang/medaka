/-
  Effect Core.  The types a term does not write, found by inference.

  The surface writes no type on a lambda's parameter and none at a use of a function
  whose signature has variables; the checker (`infer`) reads both from the term.
  `solve` finds them.  Each becomes a type whose authorities and rows are unknown,
  the comparisons the checker would make become lower bounds on the unknowns, and
  the least solution is written into the term.  A type a use writes for a type
  variable keeps its shape: only the authorities and rows in it are unknown.  A
  local `let` of a lambda, of a function's name or of a variable is first written once
  for each of its uses (`dup`, within the limits it states), so each use has its own
  type.

  Nothing here is proved and nothing proved depends on it.  The term `solve` returns
  goes to the checker, which alone says whether the function is accepted: a solution
  larger than it had to be, or a `let` past `dup`'s limits, can only lose an
  acceptance.  That term is the function's body up to the copies `dup` makes, which
  are of values, and the grouping of a run of appends (`regroup`): neither changes a
  run.  `Gen.judge` runs each driver on these terms
  as well as on the bodies printed, and `test/formal_agreement.sh` fails on a
  difference, and on a driver whose run leaves its row though the model accepts it
  and every function it can reach.
-/
import EffectCore.Soundness
namespace EffectCore.Solve
open EffectCore

/-- An unknown is a variable from this index up; a function's own variables are below. -/
def U : Nat := 1000

/-- The type variables a type names. -/
def tvars : Ty → List Nat
  | .tvar k => [k]
  | .arr a _ b => tvars a ++ tvars b
  | .tapp f a => tvars f ++ tvars a
  | _ => []

/-- The row variables a type names. -/
def rowVars : Ty → List Nat
  | .arr a r b => rowVars a ++ r.tail ++ rowVars b
  | .data _ _ rs => rs.flatMap (·.tail)
  | .tapp f a => rowVars f ++ rowVars a
  | _ => []

/-- One more than the largest of some variables. -/
def span (ks : List Nat) : Nat := ks.foldl (fun n k => max n (k + 1)) 0

-- A local `let` of a function, once for each use.

/-- How often the variable `k` is used. -/
def uses : Nat → Tm → Nat
  | k, .var i => if i = k then 1 else 0
  | k, .lam _ b => uses (k + 1) b
  | k, .app f a => uses k f + uses k a
  | k, .letE a b => uses k a + uses (k + 1) b
  | k, .cat a b => uses k a + uses k b
  | k, .ite c a b => uses k c + uses k a + uses k b
  | k, .read a => uses k a
  | k, .print a => uses k a
  | _, _ => 0

/-- The term under `n` more binders: a variable from `d` up is `n` further out. -/
def shift (n : Nat) : Nat → Tm → Tm
  | d, .var i => .var (if i ≥ d then i + n else i)
  | d, .lam t b => .lam t (shift n (d + 1) b)
  | d, .app f a => .app (shift n d f) (shift n d a)
  | d, .letE a b => .letE (shift n d a) (shift n (d + 1) b)
  | d, .cat a b => .cat (shift n d a) (shift n d b)
  | d, .ite c a b => .ite (shift n d c) (shift n d a) (shift n d b)
  | d, .read a => .read (shift n d a)
  | d, .print a => .print (shift n d a)
  | _, t => t

/-- The body of a `let` whose value now stands `n` times: use number `m` of the bound
    variable reads its own copy, and a variable from outside is `n - 1` further out. -/
def spread (n : Nat) : Nat → Tm → StateM Nat Tm
  | d, .var i =>
    if i = d then do
      let m ← modifyGet fun m => (m, m + 1)
      return .var (d + m)
    else return .var (if i > d then i + (n - 1) else i)
  | d, .lam t b => return .lam t (← spread n (d + 1) b)
  | d, .app f a => do
    let f' ← spread n d f
    return .app f' (← spread n d a)
  | d, .letE a b => do
    let a' ← spread n d a
    return .letE a' (← spread n (d + 1) b)
  | d, .cat a b => do
    let a' ← spread n d a
    return .cat a' (← spread n d b)
  | d, .ite c a b => do
    let c' ← spread n d c
    let a' ← spread n d a
    return .ite c' a' (← spread n d b)
  | d, .read a => return .read (← spread n d a)
  | d, .print a => return .print (← spread n d a)
  | _, t => pure t

/-- The size of a term. -/
def nodes : Tm → Nat
  | .lam _ b => nodes b + 1
  | .app f a => nodes f + nodes a + 1
  | .letE a b => nodes a + nodes b + 1
  | .cat a b => nodes a + nodes b + 1
  | .ite c a b => nodes c + nodes a + nodes b + 1
  | .read a => nodes a + 1
  | .print a => nodes a + 1
  | _ => 1

/-- A `let` of a lambda, of a function's name or of a variable that is used more than
    once becomes one `let` for each use.  The checker gives a variable one type;
    Medaka gives a local function a type at each use, and is met this way.  The value
    is one that runs nothing, so the copies ask for nothing and the term's runs are
    the same.  A `let` used more than 64 times, or whose copies would come to more
    than 5,000 nodes, is left as it is: the checker then gives it one type, and may
    refuse what Medaka accepts. -/
def dup : Tm → Tm
  | .letE a b =>
    let a' := dup a
    let b' := dup b
    let n := uses 0 b'
    let isValue := match a' with
      | .lam .. => true
      | .fn .. => true
      | .var _ => true
      | _ => false
    if isValue && n ≥ 2 && n ≤ 64 && n * nodes a' ≤ 5000 then
      (List.range n).foldr (fun j acc => .letE (shift j 0 a') acc) ((spread n 0 b').run 0).1
    else .letE a' b'
  | .lam t b => .lam t (dup b)
  | .app f a => .app (dup f) (dup a)
  | .cat a b => .cat (dup a) (dup b)
  | .ite c a b => .ite (dup c) (dup a) (dup b)
  | .read a => .read (dup a)
  | .print a => .print (dup a)
  | t => t

-- A run of appends.

/-- `a ++ b` with a run of appends in `a` grouped to the right. -/
def append : Tm → Tm → Tm
  | .cat a b, c => .cat a (append b c)
  | a, b => .cat a b

/-- The term with each run of appends grouped to the right: `(a ++ b) ++ c` is
    `a ++ (b ++ c)`.  The compiler reads a run as one however it is grouped, and the
    checker each append by itself, from the authority of its two sides: it knows
    that `dir ++ ("/" ++ name)` goes on past a `/`, and not that `(dir ++ "/") ++ name`
    does. -/
def regroup : Tm → Tm
  | .lam t b => .lam t (regroup b)
  | .app f a => .app (regroup f) (regroup a)
  | .letE a b => .letE (regroup a) (regroup b)
  | .cat a b => append (regroup a) (regroup b)
  | .ite c a b => .ite (regroup c) (regroup a) (regroup b)
  | .read a => .read (regroup a)
  | .print a => .print (regroup a)
  | t => t

-- A local function nothing uses.

/-- The term with each variable above `d` one binder nearer: what stood under a
    binder that is taken away, when nothing names it. -/
def lower : Nat → Tm → Tm
  | d, .var i => .var (if i > d then i - 1 else i)
  | d, .lam t b => .lam t (lower (d + 1) b)
  | d, .app f a => .app (lower d f) (lower d a)
  | d, .letE a b => .letE (lower d a) (lower (d + 1) b)
  | d, .cat a b => .cat (lower d a) (lower d b)
  | d, .ite c a b => .ite (lower d c) (lower d a) (lower d b)
  | d, .read a => .read (lower d a)
  | d, .print a => .print (lower d a)
  | _, t => t

/-- Whether a term names a function `p` holds of. -/
def namesFn (p : Nat → Bool) : Tm → Bool
  | .fn g _ _ _ => p g
  | .lam _ b => namesFn p b
  | .app f a => namesFn p f || namesFn p a
  | .letE a b => namesFn p a || namesFn p b
  | .cat a b => namesFn p a || namesFn p b
  | .ite c a b => namesFn p c || namesFn p a || namesFn p b
  | .read a => namesFn p a
  | .print a => namesFn p a
  | _ => false

/-- The term without the local functions nothing uses that name a method (`p` says
    which functions are an impl's): a `let` of such a lambda whose variable the rest
    never names is the rest.  Such a lambda is never applied, so no run enters it.
    The checker judges it all the same, and Medaka does not judge all of it: the
    instance a method inside it names is settled where the local function is used.
    A local function that names no method stays, and is judged.  `Gen.judge` says
    when a refusal is in the functions taken out only. -/
def live (p : Nat → Bool) : Tm → Tm
  | .letE a b =>
    let a' := live p a
    let b' := live p b
    let isLam := match a' with
      | .lam .. => true
      | _ => false
    if isLam && namesFn p a' && uses 0 b' = 0 then lower 0 b' else .letE a' b'
  | .lam t b => .lam t (live p b)
  | .app f a => .app (live p f) (live p a)
  | .cat a b => .cat (live p a) (live p b)
  | .ite c a b => .ite (live p c) (live p a) (live p b)
  | .read a => .read (live p a)
  | .print a => .print (live p a)
  | t => t

-- Bounds.

inductive C where
  /-- An authority within another. -/
  | a (lo hi : ATm)
  /-- A row within another. -/
  | r (lo hi : Row)
  /-- The unknown `out` holds what `x ++ y` may be. -/
  | cat (x y : ATm) (out : Nat)

structure St where
  nA : Nat := 0
  nR : Nat := 0
  cs : List C := []
  /-- The unknown authorities in the types a use writes for type variables, and in those of
      the parameters of lambdas. -/
  inTypes : List Nat := []
  inParams : List Nat := []
  /-- The unknowns that stand for patterns of a range only. -/
  ranges : List (Nat × Range) := []

abbrev M := StateM St

def newA : M ATm := modifyGet fun s => (.var (U + s.nA), { s with nA := s.nA + 1 })
/-- What `m` gives, and the unknown authorities it makes. -/
def making {α : Type} (m : M α) : M (α × List Nat) := do
  let first := (← get).nA
  let a ← m
  return (a, (List.range ((← get).nA - first)).map (first + ·))
def newIn (r : Range) : M ATm := do
  if r ≠ .any then modify fun s => { s with ranges := (s.nA, r) :: s.ranges }
  newA
def newR : M Row := modifyGet fun s => (⟨ATm.bot, false, [U + s.nR]⟩, { s with nR := s.nR + 1 })
def emit (c : C) : M Unit := modify fun s => { s with cs := c :: s.cs }

/-- A type of the shape of `t`, every authority and row in it unknown. -/
def fresh : Ty → M Ty
  | .unit => pure .unit
  | .tvar k => pure (.tvar k)
  | .str _ => return .str (← newA)
  | .arr a _ b => do
    let a' ← fresh a
    let r ← newR
    let b' ← fresh b
    return .arr a' r b'
  -- A program is elaborated before it comes here (`Gen.Case.elab`): no data type is left.
  | t => pure t

/-- One type within another, as bounds on what is unknown in them. -/
def within : Bool → Ty → Ty → M Unit
  | true, .str q1, .str q2 => emit (.a q1 q2)
  | false, .str q1, .str q2 => emit (.a q2 q1)
  | true, .arr a1 r1 b1, .arr a2 r2 b2 => do
    within false a1 a2
    emit (.r r1 r2)
    within true b1 b2
  | false, .arr a1 r1 b1, .arr a2 r2 b2 => do
    within true a1 a2
    emit (.r r2 r1)
    within false b1 b2
  | _, _, _ => pure ()

/-- The term with an unknown type at each lambda and each use of a function, the
    type and the row the checker would give it, and the bounds its comparisons make.
    The types the term carries on the way in give only shapes. -/
def gen (S : List FunDef) : List Ty → Tm → M (Tm × Ty × Row)
  | Γ, .var i => pure (.var i, Γ.getD i .unit, Row.empty)
  | _, .unit => pure (.unit, .unit, Row.empty)
  | _, .lit s => pure (.lit s, .str (.lit [.exact s]), Row.empty)
  | Γ, .cat a b => do
    let (a', ta, ra) ← gen S Γ a
    let (b', tb, rb) ← gen S Γ b
    let k := (← get).nA
    let u ← newA
    match ta, tb with
    | .str qa, .str qb => emit (.cat qa qb k)
    | _, _ => pure ()
    return (.cat a' b', .str u, ra.join rb)
  | Γ, .lam t b => do
    let (t', made) ← making (fresh t)
    modify fun s => { s with inParams := s.inParams ++ made }
    let (b', tb, rb) ← gen S (t' :: Γ) b
    return (.lam t' b', .arr t' rb tb, Row.empty)
  | Γ, .app f a => do
    let (f', tf, r1) ← gen S Γ f
    let (a', ta, r2) ← gen S Γ a
    match tf with
    | .arr t1 r0 t2 =>
      within true ta t1
      return (.app f' a', t2, (r1.join r2).join r0)
    | _ => return (.app f' a', .unit, r1.join r2)
  | Γ, .letE a b => do
    let (a', ta, ra) ← gen S Γ a
    let (b', tb, rb) ← gen S (ta :: Γ) b
    return (.letE a' b', tb, ra.join rb)
  | Γ, .ite c a b => do
    let (c', _, rc) ← gen S Γ c
    let (a', ta, ra) ← gen S Γ a
    let (b', tb, rb) ← gen S Γ b
    let t ← fresh ta
    within true ta t
    within true tb t
    return (.ite c' a' b', t, (rc.join ra).join rb)
  | _, .fn g as rs ts => do
    match S[g]? with
    | some fd =>
      let sig : Ty := .arr fd.param fd.row fd.res
      let as' ← fd.bounds.mapM fun b => newIn b.range
      let rs' ← (List.range (span (rowVars sig))).mapM fun _ => newR
      let (ts', made) ← making ((List.range (span (tvars sig))).mapM fun k => fresh (ts.getD k .unit))
      modify fun s => { s with inTypes := s.inTypes ++ made }
      return (.fn g as' rs' ts', sig.subst as' rs' ts', Row.empty)
    | none => return (.fn g as rs ts, .unit, Row.empty)
  | Γ, .read a => do
    let (a', ta, r) ← gen S Γ a
    let q := match ta with
      | .str q => q
      | _ => ATm.bot
    return (.read a', .str ATm.top, r.join ⟨q, false, []⟩)
  | Γ, .print a => do
    let (a', _, r) ← gen S Γ a
    return (.print a', .unit, r.join ⟨ATm.bot, true, []⟩)

-- The least solution.

/-- An authority with each pattern and each variable written once. -/
def normA (a : ATm) : ATm :=
  a.vars.eraseDups.foldl (fun acc k => .join acc (.var k)) (.lit a.lits.eraseDups)

def normR (r : Row) : Row := ⟨normA r.fr, r.out, r.tail.eraseDups⟩

/-- What each unknown is so far.  No unknown is left in a value. -/
structure Sol where
  sa : Array ATm
  sr : Array Row
  ranges : List (Nat × Range) := []
  deriving DecidableEq

def Sol.atm (s : Sol) : ATm → ATm
  | .lit a => .lit a
  | .var k => if k ≥ U then s.sa.getD (k - U) ATm.bot else .var k
  | .join a b => .join (s.atm a) (s.atm b)

def Sol.row (s : Sol) (r : Row) : Row :=
  let sols := (r.tail.filter (· ≥ U)).map fun k => s.sr.getD (k - U) Row.empty
  normR ⟨sols.foldl (fun acc x => .join acc x.fr) (s.atm r.fr),
         r.out || sols.any (·.out),
         r.tail.filter (· < U) ++ sols.flatMap (·.tail)⟩

def Sol.ty (s : Sol) : Ty → Ty
  | .unit => .unit
  | .tvar k => .tvar k
  | .str q => .str (normA (s.atm q))
  | .arr a r b => .arr (s.ty a) (s.row r) (s.ty b)
  | t => t

def Sol.tm (s : Sol) : Tm → Tm
  | .lam t b => .lam (s.ty t) (s.tm b)
  | .fn g as rs ts => .fn g (as.map fun a => normA (s.atm a)) (rs.map s.row) (ts.map s.ty)
  | .app f a => .app (s.tm f) (s.tm a)
  | .letE a b => .letE (s.tm a) (s.tm b)
  | .cat a b => .cat (s.tm a) (s.tm b)
  | .ite c a b => .ite (s.tm c) (s.tm a) (s.tm b)
  | .read a => .read (s.tm a)
  | .print a => .print (s.tm a)
  | t => t

/-- The text a pattern writes. -/
def text : Pat → Str
  | .exact s => s
  | .pre s => s
  | .dir _ | .stem _ _ | .file _ => []

/-- The longest text that begins both. -/
def common : Str → Str → Str
  | a :: s, b :: t => if a = b then a :: common s t else []
  | _, _ => []

/-- The literal patterns as the one pattern that begins them all.  A value that a
    text may be appended to without end (`f (f (f "b"))` where `f` appends) has no
    least solution among finite lists of patterns; this one is above them all, and
    a value raised to it can be raised again only by a shorter beginning. -/
def widen (a : ATm) : ATm :=
  match a.lits.map text with
  | s :: t :: rest =>
    a.vars.foldl (fun acc k => .join acc (.var k)) (.lit [.pre ((t :: rest).foldl common s)])
  | _ => a

/-- A value of more patterns than this is taken as one that will not settle. -/
def many : Nat := 16

/-- A term with each of its patterns closed to one of a range (`Range.close`).  A
    variable of that range stays; any other may stand for an exact text, and is its
    bound, closed. -/
def closeIn (B : List Bound) (r : Range) (v : ATm) : ATm :=
  let (kept, open_) := v.vars.partition fun k => (ATm.var k).inRange B r
  (ATm.lit (v.lits.map r.close ++ 
    open_.flatMap fun k => ((B[k]?.map (·.auth)).getD Auth.top).map r.close)).withVars kept

/-- The unknown raised by `v`: to the join, or past it when `wide` or when the join
    has too many patterns.  One that stands for patterns is raised by `v` closed. -/
def Sol.raiseA (B : List Bound) (s : Sol) (wide : Bool) (k : Nat) (v : ATm) : Sol :=
  let v := match s.ranges.lookup (k - U) with
    | some r => closeIn B r v
    | none => v
  { s with sa := s.sa.modify (k - U) fun x =>
      let j := normA (.join x v)
      if wide || j.lits.length > many then widen j else j }

/-- Each bound once: an unknown on the upper side is raised by what the lower side
    is so far.  A bound with no unknown above it is the checker's to judge. -/
def step (B : List Bound) (cs : List C) (wide : Bool) (s : Sol) : Sol :=
  cs.foldl (fun s c =>
    match c with
    | .a lo hi =>
      let v := normA (s.atm lo)
      if ATm.le B v (s.atm hi) then s
      else (hi.vars.filter (· ≥ U)).foldl (fun s k => s.raiseA B wide k v) s
    | .r lo hi =>
      let v := s.row lo
      if Row.le B v (s.row hi) then s
      else
        match hi.tail.filter (· ≥ U) with
        | [] => (hi.fr.vars.filter (· ≥ U)).foldl (fun s k => s.raiseA B wide k v.fr) s
        | ks => ks.foldl (fun s k => { s with sr := s.sr.modify (k - U) fun x =>
            let j := normR (x.join v)
            if wide || j.fr.lits.length > many then { j with fr := widen j.fr } else j }) s
    | .cat x y out =>
      -- `ATm.cat` grows with its sides, so the bounds are raised to a least solution.
      let v := ATm.cat B (normA (s.atm x)) (normA (s.atm y))
      if ATm.le B v (s.sa.getD out ATm.bot) then s else s.raiseA B wide (out + U) v) s

def iterate (B : List Bound) (cs : List C) (wide : Bool) : Nat → Sol → Sol
  | 0, s => s
  | n + 1, s =>
    let s' := step B cs wide s
    if s' = s then s else iterate B cs wide n s'

/-- The function with the types its body does not write filled in.  The unknowns are
    raised until they settle; one that has not after twelve rounds is then raised
    past the join (`widen`).  Those `loose` picks begin at the whole domain. -/
def solveFrom (loose : St → List Nat) (S : List FunDef) (fd : FunDef) : FunDef :=
  let act : M Tm := do
    let (b, tb, rb) ← gen S [fd.param] (dup (regroup fd.body))
    within true tb fd.res
    emit (.r rb fd.row)
    return b
  let (b, st) := act.run {}
  let cs := st.cs.reverse
  let s := iterate fd.bounds cs false 12
    ⟨(Array.range st.nA).map fun k => if (loose st).contains k then ATm.top else ATm.bot,
     Array.replicate st.nR Row.empty, st.ranges⟩
  let s := iterate fd.bounds cs true 400 s
  { fd with body := s.tm b }

/-- The function with the least solution filled in. -/
def solve : List FunDef → FunDef → FunDef := solveFrom (fun _ => [])

/-- Whether the checker accepts a solution with the texts of type variables, of lambdas'
    parameters or of both at the whole domain.  The compiler takes a text that goes through
    a generic function or a lambda within an append for one not seen.  More can be known of a
    text than helps it: after `"a/b"`, a text not seen stays within `a/b*`, and `"/.."` does
    not (`"a/b" ++ same "/.."`, which the run refuses). -/
def unseenOk (S : List FunDef) (fd : FunDef) : Bool :=
  [St.inTypes, St.inParams, fun st => st.inTypes ++ st.inParams].any
    fun loose => checkFun S (solveFrom loose S fd)

end EffectCore.Solve
