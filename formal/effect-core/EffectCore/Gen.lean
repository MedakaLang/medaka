/-
  Effect Core.  Generated programs for measuring the compiler against the model.

  A case is built from a seed: two to five functions, each with a body generated
  to fit simple types (unit, text, function).  The row and the result type a
  function declares are the ones the model infers for its body when every
  comparison in it is taken as passed (`lax`).  So a signature can already lie
  where a body passes a value its callee's signature does not take: about three
  cases in ten whose signatures were left alone are refused by the model.  In
  nearly one case in two, one signature is also narrowed (a mutation).

  Each function gets two drivers: it applied to arguments that keep what its
  signature says, under the row that signature gives the call.  A driver whose
  run asks for something outside its row shows that a signature in the case
  lies.

  The model's verdict on a function is `accepts`: whether `checkFun` passes its
  body with the types inference finds for what the surface does not write, a
  lambda's parameter and what a use of a function instantiates (`Solve.solve`).
  A refusal can still be the inference finding types larger than they had to be,
  or a local `let` past the limits `Solve.dup` states; `test/formal_agreement.sh`
  has a case the compiler accepts read by hand.

  Nothing here is proved, and nothing proved depends on it.
-/
import EffectCore.Surface
import EffectCore.Examples
import EffectCore.Solve
namespace EffectCore.Gen
open EffectCore

-- A small generator of numbers.

structure Rng where
  state : UInt64

abbrev G := StateM Rng

def below (n : Nat) : G Nat := modifyGet fun (r : Rng) =>
  let x : UInt64 := r.state * 6364136223846793005 + 1442695040888963407
  ((x >>> 33).toNat % (max n 1), ⟨x⟩)

def chance (num den : Nat) : G Bool := do return (← below den) < num

def pick {α : Type} [Inhabited α] (xs : List α) : G α := do
  return xs[(← below xs.length)]!

def weighted {α : Type} [Inhabited α] (xs : List (Nat × α)) : G α := do
  let k ← below (xs.foldl (fun n x => n + x.1) 0)
  let rec go : List (Nat × α) → Nat → α
    | [], _ => default
    | (w, x) :: rest, k => if k < w then x else go rest (k - w)
  return go xs k

instance : Inhabited Pat := ⟨.pre []⟩
instance : Inhabited Tm := ⟨.unit⟩
instance : Inhabited Ty := ⟨.unit⟩
instance : Inhabited FunDef := ⟨⟨[], .unit, Row.empty, .unit, .unit⟩⟩

-- Simple types, and the model's inference without its comparisons.

inductive Sh where
  | unit
  | str
  | arr (a b : Sh)
  deriving DecidableEq, Inhabited

def sh : Ty → Sh
  | .unit => .unit
  | .str _ => .str
  | .arr a _ b => .arr (sh a) (sh b)

/-- `infer` with every comparison taken as passed: the type and the row a term
    would have if what it passes where were accepted. -/
def lax (S : List FunDef) (B : List Auth) : List Ty → Tm → Option (Ty × Row)
  | Γ, .var i => (Γ[i]?).map (·, Row.empty)
  | _, .unit => some (.unit, Row.empty)
  | _, .lit t => some (.str (.lit [.exact t]), Row.empty)
  | Γ, .cat a b =>
    match lax S B Γ a, lax S B Γ b with
    | some (.str qa, ra), some (.str qb, rb) => some (.str (ATm.cat B qa qb), ra.join rb)
    | _, _ => none
  | Γ, .lam t b =>
    match lax S B (t :: Γ) b with
    | some (tb, rb) => some (.arr t rb tb, Row.empty)
    | none => none
  | Γ, .app f a =>
    match lax S B Γ f, lax S B Γ a with
    | some (.arr _ r0 t2, r1), some (_, r2) => some (t2, (r1.join r2).join r0)
    | _, _ => none
  | Γ, .letE a b =>
    match lax S B Γ a with
    | some (ta, ra) =>
      match lax S B (ta :: Γ) b with
      | some (tb, rb) => some (tb, ra.join rb)
      | none => none
    | none => none
  | Γ, .ite c a b =>
    match lax S B Γ c, lax S B Γ a, lax S B Γ b with
    | some (_, rc), some (ta, ra), some (tb, rb) =>
      some ((Ty.lub B ta tb).getD ta, (rc.join ra).join rb)
    | _, _, _ => none
  | _, .fn f as rs => (S[f]?).map fun fd => ((Ty.arr fd.param fd.row fd.res).subst as rs, Row.empty)
  | Γ, .read a =>
    match lax S B Γ a with
    | some (.str q, r) => some (.str ATm.top, r.join ⟨q, false, []⟩)
    | _ => none
  | Γ, .print a =>
    match lax S B Γ a with
    | some (_, r) => some (.unit, r.join ⟨ATm.bot, true, []⟩)
    | none => none

-- Terms.

structure Ctx where
  S : List FunDef
  B : List Auth
  Γ : List Ty

/-- Where a term stands, which decides how the surface can lay it out. -/
inductive Pos where
  | block
  | rhs
  | inline
  deriving DecidableEq

/-- The ways to apply a value of a type to one or more arguments. -/
def spines : Ty → List (List Ty × Ty)
  | .arr a _ b => ([a], b) :: (spines b).map fun (as, r) => (a :: as, r)
  | _ => []

inductive Head where
  | var (i : Nat) (args : List Ty)
  | fn (g : Nat) (n : Nat)
  deriving Inhabited

def heads (c : Ctx) (target : Ty) : List Head :=
  let ofVar (i : Nat) : List Head :=
    (spines c.Γ[i]!).filterMap fun (as, r) => if sh r = sh target then some (.var i as) else none
  let ofFn (g : Nat) : List Head :=
    let fd := c.S[g]!
    (spines (.arr fd.param fd.row fd.res)).filterMap fun (as, r) =>
      if sh r = sh target then some (.fn g as.length) else none
  let fns := (List.range c.S.length).flatMap ofFn
  -- The newest function twice: it is the one a mutation may have touched.
  (List.range c.Γ.length).flatMap ofVar ++ fns ++ (if c.S.isEmpty then [] else ofFn (c.S.length - 1))

/-- What a use of `fd` instantiates its variables with, from the type of its argument. -/
def instOf (fd : FunDef) (ta : Option Ty) : List ATm × List Row :=
  let as := if fd.bounds.isEmpty then [] else
    match ta with
    | some (.str q) => [q]
    | _ => [ATm.top]
  let rs := match fd.param, ta with
    | .arr _ r _, some (.arr _ r' _) => if r.tail.isEmpty then [] else [r']
    | .arr _ r _, _ => if r.tail.isEmpty then [] else [Row.empty]
    | _, _ => []
  (as, rs)

def texts : List String :=
  ["cfg/", "cfg/a", "cfg/app.toml", "data/x", "a", "", "etc/pw", "b", "cfg", "/a", "..", "cfg/../etc/pw",
   "../", "cfg/", "cfg/a"]

def letTypes : List Ty := [.unit, strT, strT, strT, .arr .unit Row.empty strT, .arr strT Row.empty strT]

mutual
partial def leaf (c : Ctx) (target : Ty) : G Tm := do
  let vars := (List.range c.Γ.length).filter fun i => sh c.Γ[i]! = sh target
  if (← chance 2 3) && !vars.isEmpty then return .var (← pick vars)
  match target with
  | .unit => return .unit
  | .str _ => return .lit (← pick texts).toList
  | .arr a _ b => return .lam a (← leaf { c with Γ := a :: c.Γ } b)

partial def gen (c : Ctx) (n : Nat) (pos : Pos) (target : Ty) : G Tm := do
  if n = 0 then return (← leaf c target)
  let hs := heads c target
  let opts : List (Nat × Nat) :=
    [(2, 0), (1, 2)] ++ (if hs.isEmpty then [] else [(6, 1)]) ++
      (if pos = .block then [(5, 3)] else []) ++
      (match target with
       | .str _ => [(2, 4), (3, 5)]
       | .unit => [(3, 6)]
       | .arr .. => [(5, 7)])
  match ← weighted opts with
  | 0 => leaf c target
  | 1 => genApp c n pos (← pick hs)
  | 2 =>
    let cnd ← gen c (n - 1) .inline strT
    let bp := if pos = .block then Pos.block else .inline
    return .ite cnd (← gen c (n - 1) bp target) (← gen c (n - 1) bp target)
  | 3 =>
    let ta ← pick letTypes
    let a ← gen c (n - 1) .rhs ta
    let tv := ((lax c.S c.B c.Γ a).map (·.1)).getD ta
    return .letE a (← gen { c with Γ := tv :: c.Γ } (n - 1) .block target)
  | 4 => return .cat (← gen c (n - 1) .inline strT) (← gen c (n - 1) .inline strT)
  | 5 => return .read (← gen c (n - 1) .inline strT)
  | 6 => return .print (← gen c (n - 1) .inline strT)
  | _ =>
    match target with
    | .arr a _ b =>
      let bp := if pos = .inline then Pos.inline else .block
      return .lam a (← gen { c with Γ := a :: c.Γ } (n - 1) bp b)
    | _ => leaf c target

partial def genArgs (c : Ctx) (n : Nat) (pos : Pos) (f : Tm) : List Ty → G Tm
  | [] => return f
  | [t] => do
    return .app f (← gen c (n - 1) (if pos = .inline then .inline else .rhs) t)
  | t :: ts => do
    genArgs c n pos (.app f (← gen c (n - 1) .inline t)) ts

partial def genApp (c : Ctx) (n : Nat) (pos : Pos) (h : Head) : G Tm := do
  match h with
  | .var i args => genArgs c n pos (.var i) args
  | .fn g k =>
    let fd := c.S[g]!
    let a ← gen c (n - 1) (if k = 1 && pos ≠ .inline then .rhs else .inline) fd.param
    let (as, rs) := instOf fd ((lax c.S c.B c.Γ a).map (·.1))
    let rest := match (spines ((Ty.arr fd.param fd.row fd.res).subst as rs)).find? (·.1.length = k) with
      | some (ts, _) => ts.drop 1
      | none => []
    genArgs c n pos (.app (.fn g as rs) a) rest
end

-- Signatures.

/-- A pattern a signature can write.  The exact empty text has no spelling there,
    so it is written as the whole domain. -/
def writable (a : Auth) : Auth :=
  a.map fun p => match p with
    | .exact [] => .pre []
    | p => p

/-- An authority in the one form a signature writes: its patterns, then its variable. -/
def normATm (q : ATm) : ATm :=
  let ls : ATm := .lit (Surface.prune (writable q.lits))
  if q.vars.isEmpty then ls else .join ls (.var 0)

def normRow (r : Row) : Row := ⟨normATm r.fr, r.out, r.tail.eraseDups⟩

/-- The type a signature declares for an inferred one.  A qualifier the surface
    cannot write, or one in two, widens to the whole domain. -/
def declTy (t : Ty) : G Ty := do
  match t with
  | .unit => return .unit
  | .str q =>
    if q.vars.isEmpty && (← chance 1 2) then
      match Surface.prune (writable q.lits) with
      | [p] => return .str (.lit [p])
      | _ => return strT
    else return strT
  | .arr a r b => return .arr a (normRow r) (← declTy b)

/-- The same with every qualifier widened. -/
def plainTy : Ty → Ty
  | .unit => .unit
  | .str _ => strT
  | .arr a r b => .arr a (normRow r) (plainTy b)

inductive PK where
  | str | qual | bind | bindB | unit | cbU | cbS | fnClosed | cbPure | cbOut | fnTop
  deriving Inhabited, Repr

def paramOf : PK → List Auth × Ty
  | .str => ([], strT)
  | .qual => ([], .str (pat "cfg/"))
  | .bind => ([Auth.top], .str (.var 0))
  | .bindB => ([[.pre (s "cfg/")]], .str (.var 0))
  | .unit => ([], .unit)
  | .cbU => ([], .arr .unit ⟨ATm.bot, false, [0]⟩ .unit)
  | .cbS => ([], .arr .unit ⟨ATm.bot, false, [0]⟩ strT)
  | .fnClosed => ([], .arr strT (fr (pat "cfg/")) strT)
  | .cbPure => ([], .arr .unit Row.empty .unit)
  | .cbOut => ([], .arr .unit ⟨ATm.bot, true, [0]⟩ .unit)
  | .fnTop => ([], .arr strT (fr ATm.top) strT)

def paramKinds : List (Nat × PK) :=
  [(4, .str), (2, .qual), (4, .bind), (3, .bindB), (2, .unit), (3, .cbU), (3, .cbS),
   (2, .fnClosed), (1, .cbPure), (1, .cbOut), (1, .fnTop)]

def resultTypes : List (Nat × Ty) :=
  [(4, .unit), (6, strT), (2, .arr strT Row.empty strT), (2, .arr .unit Row.empty strT),
   (1, .arr .unit Row.empty .unit), (1, .arr (.str (pat "cfg/")) Row.empty strT)]

def genFun (S : List FunDef) (pk : PK) (res : Ty) (size : Nat) (bounded : Bool := true) : G FunDef := do
  let (bounds, param) := paramOf pk
  let body ← gen ⟨S, bounds, [param]⟩ size .block res
  let (t, r) := (lax S bounds [param] body).getD (res, Row.empty)
  return { bounds, param, row := normRow r, res := ← (if bounded then declTy t else pure (plainTy t)), body }

-- Mutations: one signature narrowed.

def Ty.rows : Ty → Nat
  | .arr _ _ b => 1 + Ty.rows b
  | _ => 0

def Ty.mapRow (k : Nat) (f : Row → Row) : Ty → Ty
  | .arr a r b => if k = 0 then .arr a (f r) b else .arr a r (Ty.mapRow (k - 1) f b)
  | t => t

def Ty.rowAt (k : Nat) : Ty → Row
  | .arr _ r b => if k = 0 then r else Ty.rowAt (k - 1) b
  | _ => Row.empty

def Ty.mapFinal (f : Ty → Ty) : Ty → Ty
  | .arr a r b => .arr a r (Ty.mapFinal f b)
  | t => f t

/-- The rows of a signature, the function's own first. -/
def rowAt (fd : FunDef) (k : Nat) : Row := if k = 0 then fd.row else Ty.rowAt (k - 1) fd.res

def mapRow (fd : FunDef) (k : Nat) (f : Row → Row) : FunDef :=
  if k = 0 then { fd with row := f fd.row } else { fd with res := Ty.mapRow (k - 1) f fd.res }

def withLits (r : Row) (ls : Auth) : Row :=
  ⟨if r.fr.vars.isEmpty then .lit ls else .join (.lit ls) (.var 0), r.out, r.tail⟩

def narrowPat (i : Nat) : Pat → Pat
  | .pre [] => .pre (s "cfg/")
  | .pre t => [Pat.exact t, .exact (t ++ ['a']), .pre (t ++ ['a'])][i % 3]!
  | .exact t => .exact (t ++ ['x'])

inductive Mut where
  | dropOut | dropLit | narrowLit | dropVar | dropTail | qualRes | swapRows | toVar
  deriving Inhabited, Repr, DecidableEq

def Mut.name : Mut → String
  | .dropOut => "drop-stdout"
  | .dropLit => "drop-pattern"
  | .narrowLit => "narrow-pattern"
  | .dropVar => "drop-binder"
  | .dropTail => "drop-row-variable"
  | .qualRes => "qualify-result"
  | .swapRows => "swap-rows"
  | .toVar => "pattern-to-binder"

/-- The mutation applied to the row `k` (or to the result), if it changes anything. -/
def applyMut (m : Mut) (fd : FunDef) (k : Nat) (i : Nat) : Option FunDef :=
  let r := rowAt fd k
  let ls := r.fr.lits
  match m with
  | .dropOut => if r.out then some (mapRow fd k fun r => { r with out := false }) else none
  | .dropLit => if ls.isEmpty then none else some (mapRow fd k fun r => withLits r (ls.eraseIdx (i % ls.length)))
  | .narrowLit =>
    if ls.isEmpty then none
    else some (mapRow fd k fun r => withLits r (ls.set (i % ls.length) (narrowPat i ls[i % ls.length]!)))
  | .dropVar => if r.fr.vars.isEmpty then none else some (mapRow fd k fun r => ⟨.lit r.fr.lits, r.out, r.tail⟩)
  | .dropTail => if r.tail.isEmpty then none else some (mapRow fd k fun r => { r with tail := [] })
  | .qualRes =>
    let res := Ty.mapFinal (fun t => match t with
      | .str _ => .str (if i % 2 = 0 then pat "cfg/" else .lit [.exact (s "cfg/a")])
      | t => t) fd.res
    if res = fd.res then none else some { fd with res }
  | .swapRows =>
    if Ty.rows fd.res = 0 || fd.row = Ty.rowAt 0 fd.res then none
    else some { fd with row := Ty.rowAt 0 fd.res, res := Ty.mapRow 0 (fun _ => fd.row) fd.res }
  | .toVar =>
    if fd.bounds.isEmpty || !r.fr.vars.isEmpty || ls.isEmpty then none
    else some (mapRow fd k fun r => ⟨.join (.lit []) (.var 0), r.out, r.tail⟩)

def muts : List Mut := [.dropOut, .dropLit, .narrowLit, .dropVar, .dropTail, .qualRes, .swapRows, .toVar]

/-- One of the mutations that apply. -/
def mutate (fd : FunDef) (bounded : Bool := true) : G (Option (Mut × FunDef)) := do
  let i ← below 7
  let rows := 1 + Ty.rows fd.res
  let all : List (Nat × (Mut × FunDef)) := (muts.filter fun m => bounded || m != .qualRes).flatMap fun m =>
    (List.range (if m = .qualRes || m = .swapRows then 1 else rows)).filterMap fun k =>
      (applyMut m fd k i).map fun fd' => ((if m = .qualRes then 1 else 3), (m, fd'))
  if all.isEmpty then return none else return some (← weighted all)

-- Drivers: each function applied to arguments that keep what its signature says.

/-- A closed argument of a type: a text within its qualifier, a function within
    its row.  `alt` picks the other of two. -/
def honestArg (bounds : List Auth) (alt : Bool) : Ty → Tm
  | .unit => .unit
  | .str q =>
    match (if q.vars.isEmpty then q.lits else bounds.headD Auth.top) with
    | [.exact t] => .lit t
    | [.pre []] => .lit (if alt then [] else s "data/q")
    | [.pre t] => .lit (t ++ (if alt then [] else ['q']))
    | _ => .lit (s "data/q")
  | .arr a r b =>
    let free := !r.tail.isEmpty
    let body : Tm := match b with
      | .unit => if (r.out || free) && !alt then .print (.lit (s "z")) else .unit
      | .str _ =>
        if alt then .lit (s "r")
        else match r.fr.lits with
          | [.pre []] => (match a with
            | .str _ => .read (.var 0)
            | _ => .read (.lit (s "data/z")))
          | [.pre t] => .read (.lit (t ++ ['z']))
          | [.exact t] => .read (.lit t)
          | _ => if free then .read (.lit (s "data/z")) else .lit (s "r")
      | .arr .. => .unit
    .lam a body

/-- The function `i` applied to honest arguments until its result is no function. -/
def driver (P : List FunDef) (i : Nat) (alt : Bool) : Tm :=
  let fd := P[i]!
  let a := honestArg fd.bounds alt fd.param
  let (as, rs) := instOf fd ((lax P [] [] a).map (·.1))
  let rec go : Nat → Tm → Ty → Tm
    | fuel + 1, f, .arr a _ b => go fuel (.app f (honestArg [] alt a)) b
    | _, f, _ => f
  go 8 (.app (.fn i as rs) a) (fd.res.subst as rs)

def driverDef (P : List FunDef) (i : Nat) (alt : Bool) : FunDef :=
  let body := driver P i alt
  let (t, r) := (lax P [] [.unit] body).getD (.unit, Row.empty)
  { bounds := [], param := .unit, row := normRow r, res := plainTy t, body }

-- Programs.

structure Case where
  /-- The functions, then two drivers for each. -/
  P : List FunDef
  /-- How many of `P` are functions. -/
  n : Nat
  mutation : String
  deriving Inhabited

def Case.names (c : Case) : List String :=
  (List.range c.n).map (fun i => "f" ++ toString i) ++
    (List.range c.n).flatMap fun i => ["d" ++ toString i ++ "a", "d" ++ toString i ++ "b"]

def genCase (bounded : Bool) : G Case := do
  let n := 2 + (← below 4)
  let mutAt ← if (← chance 1 2) then (some <$> below n) else pure none
  let mut S : List FunDef := []
  let mut mutation := "-"
  for i in [0:n] do
    let kinds := paramKinds.filter fun (_, k) => bounded || !(k matches .bindB | .qual)
    let results := resultTypes.filter fun (_, t) => bounded || t != .arr (.str (pat "cfg/")) Row.empty strT
    let fd ← genFun S (← weighted kinds) (← weighted results) (2 + (← below 4)) bounded
    if mutAt = some i then
      match ← mutate fd bounded with
      | some (m, fd') =>
        S := S ++ [fd']
        mutation := m.name ++ "@f" ++ toString i
      | none => S := S ++ [fd]
    else S := S ++ [fd]
  let drivers := (List.range n).flatMap fun i => [driverDef S i false, driverDef S i true]
  return ⟨S ++ drivers, n, mutation⟩

-- Verdicts.

/-- Whether the model accepts the function `i`, with the types inference finds for
    what its body does not write. -/
def accepts (P : List FunDef) (i : Nat) : Bool :=
  let S := P.take i
  checkFun S (Solve.solve S P[i]!)

/-- The most characters of a text that `run` keeps. -/
def cap : Nat := 4096

/-- Whether a pattern admits the text of a request `run` made.  A text of `cap`
    characters may be the beginning of a longer one, which no exact pattern admits. -/
def Pat.admits : Pat → Str → Bool
  | .exact t, p => t == p && p.length < cap
  | .pre t, p => t.isPrefixOf p

/-- Whether a request is outside a row with no variable. -/
def outside (r : Row) : Ev → Bool
  | .read p => !r.fr.lits.any (Pat.admits · p)
  | .print => !r.out

/-- What a run came to, as far as two runs are compared. -/
def outcome : Res → String
  | .ok .unit => "unit"
  | .ok (.str s) => "text " ++ String.ofList s
  | .ok (.clo ..) => "function"
  | .ok (.fclo _) => "function"
  | .timeout => "timeout"
  | .stuck => "stuck"

instance : Inhabited Res := ⟨.stuck⟩

/-- The most steps `run` takes, and the most characters its requests ask for. -/
def limit : Nat := 1000000
def asking : Nat := 1000000

/-- What `run` keeps count of: whether a text was cut, the steps taken, and the
    characters of the requests made (one more for each request). -/
structure Meter where
  cut : Bool := false
  steps : Nat := 0
  asked : Nat := 0

def Meter.long (m : Meter) : Bool := m.steps ≥ limit || m.asked ≥ asking

/-- `eval`, with every text kept to its first `cap` characters, at most `limit`
    steps and at most `asking` characters of requests.  A text can double at each
    call of a function and a call can make three more, and a few functions
    applied to each other give a text no machine holds, a run no machine
    finishes or more requests than it can keep.  An `if` asks only whether a text
    is empty, and a request is inside a row by the beginning of its text: a
    prefix pattern reads no further, and `Pat.admits` lets no exact pattern admit
    a text that may have been cut.  So a request this run finds inside its row is
    inside it in `eval`'s run; one it finds outside can be inside there only
    where a pattern is as long as `cap`, and that is a failure of the script to
    read, not a hole hidden.  A run stopped at a limit has made the requests
    `eval`'s run makes first.  Where no text was cut and the run was not stopped,
    the two are the same run, and `judge` holds them to that. -/
partial def run (P : List FunDef) (n : Nat) (env : List Val) (e : Tm) : StateM Meter (Res × List Ev) := do
  let m ← get
  if n = 0 || m.long then return (.timeout, [])
  set { m with steps := m.steps + 1 }
  let n := n - 1
  match e with
  | .var i =>
    match env[i]? with
    | some v => pure (.ok v, [])
    | none => pure (.stuck, [])
  | .unit => pure (.ok .unit, [])
  | .lit s => pure (.ok (.str s), [])
  | .cat a b => do
    match ← run P n env a with
    | (.ok (.str x), t1) =>
      match ← run P n env b with
      | (.ok (.str y), t2) =>
        let s := x ++ y
        if s.length > cap then modify fun m => { m with cut := true }
        pure (.ok (.str (s.take cap)), t1 ++ t2)
      | (.ok _, t2) => pure (.stuck, t1 ++ t2)
      | (r, t2) => pure (r, t1 ++ t2)
    | (.ok _, t1) => pure (.stuck, t1)
    | (r, t1) => pure (r, t1)
  | .lam _ b => pure (.ok (.clo env b), [])
  | .app f a => do
    match ← run P n env f with
    | (.ok vf, t1) =>
      match ← run P n env a with
      | (.ok va, t2) =>
        match vf with
        | .clo env' b =>
          let (r, t3) ← run P n (va :: env') b
          pure (r, t1 ++ t2 ++ t3)
        | .fclo g =>
          match P[g]? with
          | some fd =>
            let (r, t3) ← run P n [va] fd.body
            pure (r, t1 ++ t2 ++ t3)
          | none => pure (.stuck, t1 ++ t2)
        | _ => pure (.stuck, t1 ++ t2)
      | (r, t2) => pure (r, t1 ++ t2)
    | (r, t1) => pure (r, t1)
  | .letE a b => do
    match ← run P n env a with
    | (.ok va, t1) =>
      let (r, t2) ← run P n (va :: env) b
      pure (r, t1 ++ t2)
    | (r, t1) => pure (r, t1)
  | .ite c a b => do
    match ← run P n env c with
    | (.ok (.str s), t1) =>
      let (r, t2) ← if s = [] then run P n env a else run P n env b
      pure (r, t1 ++ t2)
    | (.ok _, t1) => pure (.stuck, t1)
    | (r, t1) => pure (r, t1)
  | .fn f _ _ => pure (.ok (.fclo f), [])
  | .read a => do
    match ← run P n env a with
    | (.ok (.str p), t1) =>
      modify fun m => { m with asked := m.asked + p.length + 1 }
      pure (.ok (.str []), t1 ++ [.read p])
    | (.ok _, t1) => pure (.stuck, t1)
    | (r, t1) => pure (r, t1)
  | .print a => do
    match ← run P n env a with
    | (.ok (.str _), t1) =>
      modify fun m => { m with asked := m.asked + 1 }
      pure (.ok .unit, t1 ++ [.print])
    | (.ok _, t1) => pure (.stuck, t1)
    | (r, t1) => pure (r, t1)

/-- The functions a term names. -/
def named : Tm → List Nat
  | .fn g _ _ => [g]
  | .lam _ b => named b
  | .app f a => named f ++ named a
  | .letE a b => named a ++ named b
  | .cat a b => named a ++ named b
  | .ite c a b => named c ++ named a ++ named b
  | .read a => named a
  | .print a => named a
  | _ => []

/-- The functions a run of `P[i]` can reach: the ones its body names, and the ones
    they name.  A function of a case names only earlier ones. -/
def reach (P : List FunDef) (i : Nat) : List Nat :=
  (List.range i).reverse.foldl (fun s j => if s.contains j then s ++ named P[j]!.body else s)
    (named P[i]!.body)

structure Verdict where
  /-- The first of `P` the model refuses. -/
  refused : Option Nat
  /-- The first driver whose run asks for something outside its row. -/
  escapes : Option Nat
  /-- Whether a read is among the requests outside a row, and whether a print is. -/
  reads : Bool
  prints : Bool
  /-- `ran`; or `cut` when a text of a run was cut, `long` when a run was stopped at
      a limit; or what went wrong in the judging: `stuck` (a run did not
      come to a value), `copies-differ` (a driver runs otherwise on the terms the
      checker was given than on the bodies printed), `runs-differ` (with no text
      cut and no run stopped, `run` is not `eval`), `accepted-escape` (a driver's
      run leaves its row though the model accepts the driver and every function
      it can reach). -/
  state : String

def judge (c : Case) : Verdict :=
  let all := List.range c.P.length
  let ds := all.drop c.n
  let on (Q : List FunDef) (i : Nat) := (run Q 100000 [.unit] Q[i]!.body).run {}
  -- The terms the checker is given, and its answer on each.
  let solved := all.map fun i => Solve.solve (c.P.take i) c.P[i]!
  let oks := all.map fun i => checkFun (c.P.take i) solved[i]!
  let runs := ds.map fun i => (i, on c.P i)
  let leaves (i : Nat) (t : List Ev) (p : Ev → Bool) := t.any fun ev => p ev && outside c.P[i]!.row ev
  let out (p : Ev → Bool) := runs.any fun (i, r) => leaves i r.1.2 p
  let state :=
    if runs.any (fun (_, r) => !r.2.long && (match r.1.1 with
      | .ok _ => false
      | _ => true)) then "stuck"
    else if runs.any (fun (i, r) =>
      let r' := on solved i
      !r.2.long && !r'.2.long && (outcome r.1.1 != outcome r'.1.1 || r.1.2 != r'.1.2)) then "copies-differ"
    else if runs.any (fun (i, r) =>
      !r.2.cut && !r.2.long &&
        (let e := eval c.P 100000 [.unit] c.P[i]!.body
         outcome r.1.1 != outcome e.1 || r.1.2 != e.2)) then "runs-differ"
    else if runs.any (fun (i, r) =>
      leaves i r.1.2 (fun _ => true) && oks[i]! && (reach c.P i).all (oks[·]!)) then "accepted-escape"
    else if runs.any (·.2.2.long) then "long"
    else if runs.any (·.2.2.cut) then "cut"
    else "ran"
  { refused := all.find? fun i => !oks[i]!
    escapes := (runs.find? fun (i, r) => leaves i r.1.2 (fun _ => true)).map (·.1)
    reads := out fun ev => ev matches .read _
    prints := out fun ev => ev matches .print
    state }

def seeded (seed : Nat) : Rng :=
  ⟨(seed * 2654435761 + 88172645463325252).toUInt64⟩

/-- The case of a seed, and its source. -/
def build (seed : Nat) (bounded : Bool := true) : Case × String :=
  let (c, _) := (genCase bounded).run (seeded seed)
  (c, Surface.programS (c.names.zip c.P))

/-- The line of a case in the table of cases. -/
def lineOf (seed : Nat) (c : Case) : String :=
  let v := judge c
  let names := c.names
  let nameOf (o : Option Nat) : String := match o with
    | some i => names[i]!
    | none => "-"
  "\t".intercalate
    ["p" ++ toString seed, if v.refused.isNone then "accept" else "refuse", nameOf v.refused,
     c.mutation, if v.escapes.isNone then "inside" else "escapes",
     nameOf v.escapes ++ (if v.reads then "/read" else "") ++ (if v.prints then "/print" else ""),
     v.state]

end EffectCore.Gen
