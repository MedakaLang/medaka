/-
  Effect Core.  Generated programs for measuring the compiler against the model.

  A case is built from a seed: two to five units.  A unit is a function, an
  interface with two impls, or a function with a context over an interface made
  before it.  Each body is generated to fit simple types (unit, text, function,
  and in about one function in five a type variable its parameter names).  The
  row and the result type a function declares are the ones the model infers for
  its body when every comparison in it is taken as passed (`lax`); a method's
  are what the bodies of its two impls do.  So a signature can already lie
  where a body passes a value its callee's signature does not take, or where an
  impl at a head with a row variable runs its parameter: about one case in four
  whose signatures were left alone is refused by the model.  In nearly one case
  in two, one signature is also changed (a mutation): a function's, or a
  method's, which changes what both of its impls declare.

  An impl is the function it defines (`Impl.fundef`) and a use of a method names
  that function.  The source writes the method, and the compiler chooses the impl
  by the type of the argument.  A function with a context takes the method as its
  first parameter, which the source does not write.  Every impl of an interface
  declares the method's row, so a choice of impl other than the model's would
  change a verdict only through the head's own type.

  A case in two declares one or two data types before its units (`dataCount`,
  read from the seed, so that a case with none has the functions and the
  signatures this generator gave the seed before it made data types; its
  drivers may differ).  Each has one constructor of one
  field: a thunk, a value, a text of an authority, a reader, a consumer, an
  action, a function that takes a callback, a step, or another data type
  (`dataOf`).  Its constructor and the function that takes a value of it apart
  are functions of the case like any other (`DataDef.con`, `DataDef.des`), and
  a function may take a value of it or return one.  The types a use learns are
  read through the field (`learn`), and the model's verdicts are on the case
  with each data type replaced by its field (`Case.elab`).

  Where a data type has a type parameter, a unit may also be a relay: a function
  from the data type at a function type to that type.  One relay in two has its
  signature changed, mostly at a row of the type argument, where a row may also
  gain a label: a lie where the data type takes values of the parameter in.

  Each function, and each function an impl defines, gets two drivers: it applied
  to arguments that keep what its signature says, under the row that signature
  gives the call.  A result of a data type is taken apart and what it held is
  applied in turn.  A driver whose run asks for something outside its row shows
  that a signature in the case lies.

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
open EffectCore.Solve (tvars rowVars span)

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
instance : Inhabited Iface := ⟨⟨1, [], .unit, Row.empty, .unit⟩⟩
instance : Inhabited DataDef := ⟨⟨0, 0, 0, .unit⟩⟩
instance : Inhabited ATm := ⟨ATm.bot⟩
instance : Inhabited Row := ⟨Row.empty⟩

-- The order the patterns of a case are of (`Surface.Order`).  It is read by what
-- makes a pattern a signature writes, by what picks texts and by the printer: the
-- bodies and the verdicts are made the same way in both.
variable [o : Surface.Order]

/-- A pattern as a signature of the case's order writes it.  In the path order that is
    the directory or the stem a text begun so is spelled by, and an exact path. -/
def ordered : Pat → Pat
  | .pre [] => .pre []
  | .pre t => if o.paths then .begun t else .pre t
  | .exact t => if o.paths then .file t else .exact t
  | p => p

/-- The pattern of a text that begins with `x`. -/
def pat (x : String) : ATm := .lit [ordered (.pre (s x))]

-- Simple types, and the model's inference without its comparisons.

inductive Sh where
  | unit
  | str
  | arr (a b : Sh)
  | tvar (k : Nat)
  | data (d : Nat)
  | tapp (f a : Sh)
  deriving DecidableEq, Inhabited

def sh : Ty → Sh
  | .unit => .unit
  | .str _ => .str
  | .arr a _ b => .arr (sh a) (sh b)
  | .tvar k => .tvar k
  | .data d _ _ => .data d
  | .tapp f a => .tapp (sh f) (sh a)

/-- The join of two types for a signature, where the model's own has none: two
    instances of a data type joined argument by argument.  That is their join only
    where the data type's field is covariant in the argument; elsewhere the
    signature made from it is one more that may lie. -/
def lubD (B : List Bound) (t u : Ty) : Ty :=
  match Ty.lub B t u with
  | some v => v
  | none =>
    let rec go : Ty → Ty → Ty
      | .data d as rs, .data d' as' rs' =>
        if d = d' then .data d (List.zipWith ATm.join as as') (List.zipWith Row.join rs rs') else .data d as rs
      | .tapp f a, .tapp f' a' => .tapp (go f f') ((Ty.lub B a a').getD a)
      | t, _ => t
    go t u

/-- `infer` with every comparison taken as passed: the type and the row a term
    would have if what it passes where were accepted. -/
def lax (S : List FunDef) (B : List Bound) : List Ty → Tm → Option (Ty × Row)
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
      some (lubD B ta tb, (rc.join ra).join rb)
    | _, _, _ => none
  | _, .fn f as rs ts =>
    (S[f]?).map fun fd => ((Ty.arr fd.param fd.row fd.res).subst as rs ts, Row.empty)
  | Γ, .read a =>
    match lax S B Γ a with
    | some (.str q, r) => some (.str ATm.top, r.join ⟨q, false, []⟩)
    | _ => none
  | Γ, .print a =>
    match lax S B Γ a with
    | some (_, r) => some (.unit, r.join ⟨ATm.bot, true, []⟩)
    | none => none

-- Terms.

/-- What an item of a case is, which decides how it is written and how it is used. -/
inductive Shape where
  | fn
  /-- The function an impl of the interface `k` defines, at a head. -/
  | impl (k : Nat) (head : Ty)
  /-- A function with the context `K<k> a0 =>`.  Its parameter is the method, and
      its body a lambda over the parameter the source writes. -/
  | given (k : Nat)
  /-- The constructor of the data type `d`, and the function that takes a value
      of it apart. -/
  | con (d : Nat)
  | des (d : Nat)
  deriving Inhabited

/-- Which of a case's functions is the constructor of the data type `d`. -/
def conIx (shapes : List Shape) (d : Nat) : Option Nat :=
  (List.range shapes.length).find? fun j =>
    match shapes[j]! with
    | .con d' => d' == d
    | _ => false

def desIx (shapes : List Shape) (d : Nat) : Option Nat :=
  (List.range shapes.length).find? fun j =>
    match shapes[j]! with
    | .des d' => d' == d
    | _ => false

structure Ctx where
  S : List FunDef
  B : List Bound
  Γ : List Ty
  /-- What each of `S` is. -/
  shapes : List Shape := []
  /-- In a function with a context, the interface whose method the outermost
      variable holds. -/
  dict : Option Nat := none
  /-- The data types, as declared. -/
  datas : List DataDef := []

/-- What the interface `k` has an instance at: the head of each impl, with the function
    the impl defines, and in a function with that context its own type variable,
    with the variable that holds the method. -/
def instances (c : Ctx) (k : Nat) : List (Ty × Tm) :=
  ((List.range c.S.length).filterMap fun j =>
    match c.shapes.getD j .fn with
    | .impl k' h => if k' = k then some (h, Tm.fn j [] [] []) else none
    | _ => none) ++
  (if c.dict = some k then [(Ty.tvar 0, Tm.var (c.Γ.length - 1))] else [])

/-- The instances a use may take, given what the target makes of the type variable. -/
def fitting (c : Ctx) (k : Nat) (binds : List (Nat × Ty)) : List (Ty × Tm) :=
  (instances c k).filter fun (h, _) =>
    match binds.lookup 0 with
    | some t => sh h = sh t
    | none => true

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

def apps (f : Tm) (args : List Tm) : Tm := args.foldl .app f

/-- `t` with a type for each of its type variables, its authorities and rows as
    they are.  (`Ty.subst` with no authority and no row written erases the
    variables of both.) -/
def atTypes (ts : List Ty) : Ty → Ty
  | .tvar k => ts.getD k (.tvar k)
  | .arr a r b => .arr (atTypes ts a) r (atTypes ts b)
  | .tapp f a => .tapp (atTypes ts f) (atTypes ts a)
  | t => t

/-- What a callee's type variables must be for a type of its to have the shape of
    `target`: nothing when the shapes differ. -/
def shMatch : Ty → Ty → List (Nat × Ty) → Option (List (Nat × Ty))
  | .tvar k, t, bs =>
    match bs.lookup k with
    | some t' => if sh t' = sh t then some bs else none
    | none => some ((k, t) :: bs)
  | .unit, .unit, bs => some bs
  | .str _, .str _, bs => some bs
  | .arr a _ b, .arr a' _ b', bs => (shMatch a a' bs).bind (shMatch b b')
  | .data d _ _, .data d' _ _, bs => if d = d' then some bs else none
  | .tapp f a, .tapp f' a', bs => (shMatch f f' bs).bind (shMatch a a')
  | _, _, _ => none

inductive Head where
  | var (i : Nat) (args : List Ty)
  /-- The function `g` applied to `n` arguments, with what the target's shape
      makes of its type variables. -/
  | fn (g : Nat) (n : Nat) (binds : List (Nat × Ty))
  deriving Inhabited

/-- The ways a variable of a data type gives a value of the shape of `target`: the
    variable, its type, and the arguments its field takes once it is taken apart. -/
def viaData (D : List DataDef) (Γ : List Ty) (target : Ty) : List (Nat × Ty × List Ty) :=
  (List.range Γ.length).flatMap fun i =>
    match fieldAt D Γ[i]! with
    | some f =>
      (if sh f = sh target then [(i, Γ[i]!, [])] else []) ++
        (spines f).filterMap fun (as, r) => if sh r = sh target then some (i, Γ[i]!, as) else none
    | none => []

/-- Whether `leaf` has a value of the type to give.  Of a type variable there is
    one only where a variable of that type is in scope, or one that returns it
    from arguments there are values for.  A value of a data type is its
    constructor on a value of its field. -/
partial def hasLeaf (D : List DataDef) (Γ : List Ty) (fuel : Nat) : Ty → Bool
  | .unit => true
  | .str _ => true
  | .arr a _ b => hasLeaf D (a :: Γ) fuel b
  | .tvar k =>
    Γ.any (fun t => sh t = .tvar k) ||
    (fuel > 0 && Γ.any fun t => (spines t).any fun (as, r) =>
      sh r = .tvar k && !as.isEmpty && as.all (hasLeaf D Γ (fuel - 1))) ||
    (fuel > 0 && (viaData D Γ (.tvar k)).any fun (_, _, as) => as.all (hasLeaf D Γ (fuel - 1)))
  | t =>
    Γ.any (fun u => sh u = sh t) ||
    match fieldAt D t with
    | some f => hasLeaf D Γ fuel f
    | none => false

/-- The uses of a variable or of a function that give a value of the shape of
    `target`, and whose arguments there are values for. -/
def heads (c : Ctx) (target : Ty) : List Head :=
  let ofVar (i : Nat) : List Head :=
    (spines c.Γ[i]!).filterMap fun (as, r) => if sh r = sh target then some (.var i as) else none
  let ofFn (g : Nat) : List Head :=
    let fd := c.S[g]!
    (spines (.arr fd.param fd.row fd.res)).filterMap fun (as, r) =>
      (shMatch r target []).map fun bs => .fn g as.length bs
  let fns := (List.range c.S.length).flatMap ofFn
  -- The newest function twice: it is the one a mutation may have touched.
  let all := (List.range c.Γ.length).flatMap ofVar ++ fns ++ (if c.S.isEmpty then [] else ofFn (c.S.length - 1))
  all.filter fun h =>
    match h with
    | .var _ as => as.all (hasLeaf c.datas c.Γ 2)
    | .fn g n binds =>
      let fd := c.S[g]!
      let sig : Ty := .arr fd.param fd.row fd.res
      match c.shapes.getD g .fn with
      | .given k =>
        -- Its first argument is the method, which the source does not write.  A use
        -- gives one more at least, which settles the instance, and there is one.
        n ≥ 2 && !(fitting c k binds).isEmpty
      | _ =>
        -- A variable the target leaves open is given a type that has values.
        let ts := (List.range (span (tvars sig))).map fun j => (binds.lookup j).getD .unit
        match (spines (atTypes ts sig)).find? (·.1.length = n) with
        | some (ps, _) => ps.all (hasLeaf c.datas c.Γ 2)
        | none => true

/-- What a use learns of a function's variables from the arguments it is given: for
    a row variable the rows that stand in its place, for a type variable the types
    that must be within it (`lo`) and the first it must be within (`hi`), for its
    authority variable the authorities that stand where it is written. -/
structure Binds where
  /-- The bounds of the authority variables in scope, for the join of two types. -/
  B : List Bound := []
  rows : List (Nat × Row) := []
  lo : List (Nat × Ty) := []
  hi : List (Nat × Ty) := []
  auths : List ATm := []

instance : Inhabited Binds := ⟨{}⟩

def Binds.addRow (b : Binds) (k : Nat) (r : Row) : Binds :=
  match b.rows.lookup k with
  | some r' => { b with rows := (k, r'.join r) :: b.rows.filter (·.1 != k) }
  | none => { b with rows := (k, r) :: b.rows }

def Binds.addLo (b : Binds) (k : Nat) (t : Ty) : Binds :=
  match b.lo.lookup k with
  | some t' => { b with lo := (k, (Ty.lub b.B t' t).getD t') :: b.lo.filter (·.1 != k) }
  | none => { b with lo := (k, t) :: b.lo }

def Binds.addHi (b : Binds) (k : Nat) (t : Ty) : Binds :=
  if (b.hi.lookup k).isSome then b else { b with hi := (k, t) :: b.hi }

/-- A declared type against the actual one in its place.  `pos`: the actual type
    stands where one no wider than the declared is taken.  Two instances of a data
    type are compared as their fields. -/
partial def learn (D : List DataDef) : Bool → Ty → Ty → Binds → Binds
  | pos, .tvar k, t, b => if pos then b.addLo k t else b.addHi k t
  | pos, .str q, .str q', b =>
    if pos && !q.vars.isEmpty then { b with auths := b.auths ++ [q'] } else b
  | pos, .arr a r c, .arr a' r' c', b =>
    let b := learn D (!pos) a a' b
    let b := if pos then r.tail.foldl (fun b k => b.addRow k r') b else b
    let b := if pos && !r.fr.vars.isEmpty then { b with auths := b.auths ++ [r'.fr] } else b
    learn D pos c c' b
  | pos, t, t', b =>
    match fieldAt D t, fieldAt D t' with
    | some f, some f' => learn D pos f f' b
    | _, _ => b

/-- What a use writes for a function's variables. -/
structure Inst where
  as : List ATm
  rs : List Row
  ts : List Ty
  deriving Inhabited

/-- The types of the first `n` parameters of a type, and what is left after them. -/
def paramsOf : Nat → Ty → List Ty
  | n + 1, .arr a _ b => a :: paramsOf n b
  | _, _ => []

def resultAfter : Nat → Ty → Ty
  | n + 1, .arr _ _ b => resultAfter n b
  | _, t => t

/-- What a use of `fd` instantiates its variables with, from the types of its
    arguments, and from the type its result is wanted at when there is one.  A
    type variable neither settles takes its type from `dflt`. -/
def instOf (D : List DataDef) (fd : FunDef) (args : List (Option Ty)) (dflt : List Ty := [])
    (want : Option Ty := none) (B : List Bound := []) : Inst :=
  let sig : Ty := .arr fd.param fd.row fd.res
  let rec go : Ty → List (Option Ty) → Binds → Binds
    | .arr a _ b, some t :: rest, bs => go b rest (learn D true a t bs)
    | .arr _ _ b, none :: rest, bs => go b rest bs
    | _, _, bs => bs
  let bs := go sig args { B := B }
  let bs := match want with
    | some w => learn D false (resultAfter args.length sig) w bs
    | none => bs
  let as := if fd.bounds.isEmpty then [] else
    match bs.auths with
    | q :: qs => [Solve.closeIn B ((fd.bounds.head?.map (·.range)).getD .any) (qs.foldl ATm.join q)]
    | [] => [ATm.top]
  { as,
    rs := (List.range (span (rowVars sig))).map fun k => (bs.rows.lookup k).getD Row.empty,
    ts := (List.range (span (tvars sig))).map fun k =>
      ((bs.lo.lookup k).orElse fun _ => bs.hi.lookup k).getD (dflt.getD k .unit) }

def texts : List String :=
  ["cfg/", "cfg/a", "cfg/app.toml", "data/x", "a", "", "etc/pw", "b", "cfg", "/a", "..", "cfg/../etc/pw",
   "../", "cfg/", "cfg/a"] ++
  (if o.paths then ["/", "/a", "./cfg/a", "cfg//a", "cfg/./", ".", "/b/"] else [])

def letTypes : List Ty := [.unit, strT, strT, strT, .arr .unit Row.empty strT, .arr strT Row.empty strT]

/-- What a type variable no target settles may stand for at a use. -/
def tvarTypes : List Ty := [.unit, strT, strT, .arr .unit Row.empty strT]

/-- A data type at arguments that name no variable: the whole domain for an
    authority, the empty row, and one type for each type parameter. -/
def closedOf (d : Nat) (dd : DataDef) (t : Ty := strT) : Ty :=
  (List.range dd.types).foldl (fun u _ => .tapp u t)
    (.data d (List.replicate dd.auths ATm.top) (List.replicate dd.rows Row.empty))

/-- The data types a local `let` may be made at.  The rows and authorities written
    here are filled in from the value. -/
def dataLets (D : List DataDef) : List Ty :=
  (List.range D.length).map fun d => closedOf d D[d]!

/-- The variables in scope typed at a pattern or a binder, in the path order alone: a
    text appended to one is where that order has rules of its own. -/
def placed (c : Ctx) : List Nat :=
  if !o.paths then [] else (List.range c.Γ.length).filter fun i =>
    match c.Γ[i]! with
    | .str q => !q.vars.isEmpty || (!q.lits.isEmpty && q.lits != [.pre []])
    | _ => false

/-- What follows such a variable. -/
def suffixes : List String := ["/x", "/", "x", "/a/b", "/./x", "/../x", "/..", "..", "."]

mutual
partial def leaf (c : Ctx) (target : Ty) (fuel : Nat := 3) : G Tm := do
  -- The variable that holds a method is used only applied, where its argument
  -- settles the instance.
  let vars := (List.range c.Γ.length).filter fun i =>
    sh c.Γ[i]! = sh target && !(c.dict.isSome && i + 1 = c.Γ.length)
  if (← chance 2 3) && !vars.isEmpty then return .var (← pick vars)
  match target with
  | .unit => return .unit
  | .str _ => return .lit (← pick texts).toList
  | .arr a _ b => return .lam a (← leaf { c with Γ := a :: c.Γ } b fuel)
  | .tvar _ =>
    -- A value of a type variable is a variable, a variable applied, or what a
    -- variable of a data type holds.
    if !vars.isEmpty then return .var (← pick vars)
    let viaVar := (heads c target).filterMap fun h => match h with
      | .var i args => some (i, args)
      | _ => none
    match fuel, viaVar with
    | fuel + 1, (i, args) :: _ =>
      let mut t : Tm := .var i
      for a in args do
        t := .app t (← leaf c a fuel)
      return t
    | fuel + 1, [] =>
      match (viaData c.datas c.Γ target).filter fun (_, _, as) => as.all (hasLeaf c.datas c.Γ 1) with
      | (i, t, args) :: _ =>
        match t.dataArgs with
        | some (d, as, rs, ts) =>
          match desIx c.shapes d with
          | some j =>
            let mut e : Tm := .app (.fn j as rs ts) (.var i)
            for a in args do
              e := .app e (← leaf c a fuel)
            return e
          | none => return .unit
        | none => return .unit
      | [] => return .unit
    | _, _ => return .unit
  | t =>
    -- A value of a data type is its constructor on a value of its field, where
    -- there is one of the field; else a variable of the type.
    match t.dataArgs, fieldAt c.datas t with
    | some (d, _, _, ts), some f =>
      if !hasLeaf c.datas c.Γ 2 f && !vars.isEmpty then return .var (← pick vars)
      match conIx c.shapes d with
      | some j =>
        let a ← leaf c f fuel
        let i := instOf c.datas c.S[j]! [(lax c.S c.B c.Γ a).map (·.1)] ts none c.B
        return .app (.fn j i.as i.rs i.ts) a
      | none => return .unit
    | _, _ => return .unit

partial def gen (c : Ctx) (n : Nat) (pos : Pos) (target : Ty) : G Tm := do
  if n = 0 then return (← leaf c target)
  let hs := heads c target
  let opts : List (Nat × Nat) :=
    [(2, 0), (1, 2)] ++ (if hs.isEmpty then [] else [(6, 1)]) ++
      (if pos = .block then [(5, 3)] else []) ++
      (match target with
       | .str _ => [(2, 4), (3, 5)] ++ (if (placed c).isEmpty then [] else [(12, 8)])
       | .unit => [(3, 6)]
       | .arr .. => [(5, 7)]
       | _ => [])
  match ← weighted opts with
  | 0 => leaf c target
  | 1 => genApp c n pos (← pick hs)
  | 2 =>
    let cnd ← gen c (n - 1) .inline strT
    let bp := if pos = .block then Pos.block else .inline
    return .ite cnd (← gen c (n - 1) bp target) (← gen c (n - 1) bp target)
  | 3 =>
    let ta ← pick (letTypes ++ dataLets c.datas)
    let a ← gen c (n - 1) .rhs ta
    let tv := ((lax c.S c.B c.Γ a).map (·.1)).getD ta
    return .letE a (← gen { c with Γ := tv :: c.Γ } (n - 1) .block target)
  | 4 => return .cat (← gen c (n - 1) .inline strT) (← gen c (n - 1) .inline strT)
  | 5 => return .read (← gen c (n - 1) .inline strT)
  | 6 => return .print (← gen c (n - 1) .inline strT)
  | 8 =>
    let v : Tm := .var (← pick (placed c))
    let e : Tm := .cat v (← if (← chance 2 3) then return .lit (← pick suffixes).toList else gen c (n - 1) .inline strT)
    return if (← chance 1 2) then .read e else e
  | _ =>
    match target with
    | .arr a _ b =>
      let bp := if pos = .inline then Pos.inline else .block
      return .lam a (← gen { c with Γ := a :: c.Γ } (n - 1) bp b)
    | _ => leaf c target

/-- One argument for each type; the last may take the rest of a line. -/
partial def genArgs (c : Ctx) (n : Nat) (pos : Pos) : List Ty → G (List Tm)
  | [] => return []
  | [t] => do
    return [← gen c (n - 1) (if pos = .inline then .inline else .rhs) t]
  | t :: ts => do
    let a ← gen c (n - 1) .inline t
    return a :: (← genArgs c n pos ts)

partial def genApp (c : Ctx) (n : Nat) (pos : Pos) (h : Head) : G Tm := do
  match h with
  | .var i args => return apps (.var i) (← genArgs c n pos args)
  | .fn g k binds =>
    let fd := c.S[g]!
    if let .given kI := c.shapes.getD g .fn then
      -- The method is the instance's, and the arguments are made at its type.
      let (h, d) ← pick (fitting c kI binds)
      let ps := match (spines (atTypes [h] fd.res)).find? (·.1.length = k - 1) with
        | some (ps, _) => ps
        | none => []
      return apps (.fn g [] [] [h]) (d :: (← genArgs c n pos ps))
    let sig : Ty := .arr fd.param fd.row fd.res
    -- The types its variables stand for while the arguments are made: what the
    -- target settled, else one drawn.  The use then writes what the arguments give.
    let mut ts : List Ty := []
    for j in [0:span (tvars sig)] do
      match binds.lookup j with
      | some t => ts := ts ++ [t]
      | none => ts := ts ++ [← pick tvarTypes]
    -- The first argument is made at the parameter with the function's own
    -- variables taken out, which mean nothing in the caller: the whole domain
    -- for an authority, no variable in a row.  The others are made at the
    -- signature with what the first gives the function's authority and rows.
    let first ← gen c (n - 1) (if k = 1 && pos ≠ .inline then .rhs else .inline)
      (atTypes ts (fd.param.subst (fd.bounds.map fun _ => ATm.top) [] []))
    let i0 := instOf c.datas fd [(lax c.S c.B c.Γ first).map (·.1)] ts none c.B
    let rest := match (spines (sig.subst i0.as i0.rs ts)).find? (·.1.length = k) with
      | some (ps, _) => ps.drop 1
      | none => []
    let args := first :: (← genArgs c n pos rest)
    let i := instOf c.datas fd (args.map fun a => (lax c.S c.B c.Γ a).map (·.1)) ts none c.B
    return apps (.fn g i.as i.rs i.ts) args
end

-- Signatures.

/-- A pattern a signature can write.  The exact empty text has no spelling there,
    so it is written as the whole domain. -/
def writable (a : Auth) : Auth :=
  a.map fun p => match p with
    | .exact [] => .pre []
    | p => ordered p

/-- An authority in the one form a signature writes: its patterns, then its variable. -/
def normATm (q : ATm) : ATm :=
  let ls : ATm := .lit (Surface.prune (writable q.lits))
  if q.vars.isEmpty then ls else .join ls (.var 0)

def normRow (r : Row) : Row := ⟨normATm r.fr, r.out, r.tail.eraseDups⟩

/-- A type with each qualifier the surface cannot write as the whole domain.  For a
    parameter that is a narrower type than the inferred one, so the signature may lie. -/
def spell : Ty → Ty
  | .str q =>
    if q.vars.isEmpty then
      match Surface.prune (writable q.lits) with
      | [p] => .str (.lit [p])
      | _ => strT
    else strT
  | .arr a r b => .arr (spell a) (normRow r) (spell b)
  | .data d as rs => .data d (as.map spellA) (rs.map normRow)
  | .tapp f a => .tapp (spell f) (spell a)
  | t => t
where
  /-- An authority argument of a data type as a signature writes one: the variable,
      or one pattern. -/
  spellA (q : ATm) : ATm :=
    if !q.vars.isEmpty then .var 0
    else match Surface.prune (writable q.lits) with
      | [p] => .lit [p]
      | _ => ATm.top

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
  | .arr a r b => return .arr (spell a) (normRow r) (← declTy b)
  | .tvar k => return .tvar k
  | t => return spell t

/-- The same with every qualifier widened. -/
def plainTy : Ty → Ty
  | .unit => .unit
  | .str _ => strT
  | .arr a r b => .arr (plainTy a) (normRow r) (plainTy b)
  | .tvar k => .tvar k
  | .data d as rs => .data d (as.map spell.spellA) (rs.map normRow)
  | .tapp f a => .tapp (plainTy f) (plainTy a)

inductive PK where
  | str | qual | qualStem | qualFile | bind | bindB | bindP | unit | cbU | cbS | fnClosed | cbPure | cbOut | fnTop
  | gA | gCb | gCbSame | gThunk
  /-- A value of the data type `d` at the function's own variables. -/
  | dSelf (d : Nat)
  /-- One at arguments that name no variable, which `i` picks. -/
  | dClosed (d : Nat) (i : Nat)
  deriving Inhabited, Repr

/-- The pattern of the one text `x`. -/
def exactly (x : String) : ATm := .lit [ordered (.exact (s x))]

def paramOf (D : List DataDef) : PK → List Bound × Ty
  | .str => ([], strT)
  | .qual => ([], .str (pat "cfg/"))
  | .qualStem => ([], .str (pat "cfg/a"))
  | .qualFile => ([], .str (exactly "cfg/a"))
  | .bind => ([Auth.top], .str (.var 0))
  | .bindB => ([(pat "cfg/").lits], .str (.var 0))
  -- A binder over the patterns of the label.
  | .bindP => ([{ auth := Auth.top, range := if o.paths then .paths else .texts }], .str (.var 0))
  | .unit => ([], .unit)
  | .cbU => ([], .arr .unit ⟨ATm.bot, false, [0]⟩ .unit)
  | .cbS => ([], .arr .unit ⟨ATm.bot, false, [0]⟩ strT)
  | .fnClosed => ([], .arr strT (fr (pat "cfg/")) strT)
  | .cbPure => ([], .arr .unit Row.empty .unit)
  | .cbOut => ([], .arr .unit ⟨ATm.bot, true, [0]⟩ .unit)
  | .fnTop => ([], .arr strT (fr ATm.top) strT)
  | .gA => ([], .tvar 0)
  | .gCb => ([], .arr (.tvar 0) ⟨ATm.bot, false, [0]⟩ (.tvar 1))
  | .gCbSame => ([], .arr (.tvar 0) ⟨ATm.bot, false, [0]⟩ (.tvar 0))
  | .gThunk => ([], .arr .unit ⟨ATm.bot, false, [0]⟩ (.tvar 0))
  | .dSelf d => (List.replicate D[d]!.auths Auth.top, D[d]!.self d)
  | .dClosed d i =>
    let dd := D[d]!
    let auth : ATm := [pat "cfg/", ATm.top, pat "cfg/", exactly "cfg/a"][i % 4]!
    let row : Row := [out, fr (pat "cfg/"), Row.empty, out.join (fr (pat "cfg/")), out][(i / 4) % 5]!
    let ty : Ty := [strT, .str (pat "cfg/"), strT, .unit, .arr .unit out .unit,
                    .arr .unit Row.empty .unit, .arr .unit (fr (pat "cfg/")) strT][(i / 20) % 7]!
    ([], (List.range dd.types).foldl (fun u _ => .tapp u ty)
      (.data d (List.replicate dd.auths auth) (List.replicate dd.rows row)))

def paramKinds : List (Nat × PK) :=
  [(4, .str), (2, .qual), (4, .bind), (3, .bindB), (4, .bindP), (2, .unit), (3, .cbU), (3, .cbS),
   (2, .fnClosed), (1, .cbPure), (1, .cbOut), (1, .fnTop),
   (2, .gA), (2, .gCb), (1, .gCbSame), (1, .gThunk)] ++
  (if o.paths then [(2, .qualStem), (2, .qualFile)] else [])

def resultTypes : List (Nat × Ty) :=
  [(4, .unit), (6, strT), (2, .arr strT Row.empty strT), (2, .arr .unit Row.empty strT),
   (1, .arr .unit Row.empty .unit), (1, .arr (.str (pat "cfg/")) Row.empty strT)]

/-- The results a parameter can lead to.  A function with a type variable gets one
    its parameter makes a value of; the rows written here are filled in from the body. -/
def resultsFor : PK → List (Nat × Ty)
  | .gA =>
    [(3, .tvar 0), (2, .arr (.tvar 0) Row.empty (.tvar 0)), (2, .arr (.tvar 1) Row.empty (.tvar 0)),
     (3, .arr (.arr (.tvar 0) ⟨ATm.bot, false, [0]⟩ (.tvar 1)) Row.empty (.tvar 1)),
     (1, .arr (.arr (.tvar 0) ⟨ATm.bot, false, [0]⟩ .unit) Row.empty .unit)]
  | .gCb => [(4, .arr (.tvar 0) Row.empty (.tvar 1)), (1, .arr (.tvar 0) Row.empty .unit)]
  | .gCbSame => [(3, .arr (.tvar 0) Row.empty (.tvar 0))]
  | .gThunk => [(3, .tvar 0), (2, .arr .unit Row.empty (.tvar 0)), (1, strT)]
  | _ => resultTypes

/-- The parameters a function may have that are of a data type. -/
def dataKinds (D : List DataDef) (i : Nat) : List (Nat × PK) :=
  (List.range D.length).flatMap fun d => [(5, .dSelf d), (4, .dClosed d i)]

/-- The results that are of a data type, or that a parameter of one leads to. -/
def dataResults (D : List DataDef) (pk : PK) : List (Nat × Ty) :=
  let (_, param) := paramOf D pk
  ((List.range D.length).map (fun d => (3, closedOf d D[d]!)) ++
    (match pk with
     | .dSelf d => [(4, D[d]!.self d), (4, .tvar 0)]
     | .dClosed _ _ => [(4, param)]
     | _ => [])).filter fun (_, t) => hasLeaf D [param] 2 t

def genFun (D : List DataDef) (S : List FunDef) (shapes : List Shape) (pk : PK) (res : Ty) (size : Nat)
    (bounded : Bool := true) : G FunDef := do
  let (bounds, param) := paramOf D pk
  let body ← gen { S, B := bounds, Γ := [param], shapes, datas := D } size .block res
  let (t, r) := (lax S bounds [param] body).getD (res, Row.empty)
  return { bounds, param, row := normRow r, res := ← (if bounded then declTy t else pure (plainTy t)), body }

-- Interfaces.

inductive IK where
  | act | text | same | twice | thunk | cb | cbText
  deriving Inhabited, Repr

/-- The result of each kind of method, over the interface's parameter `a0`; the
    method's parameter is `a0`.  The rows written here hold only the method's own
    variable: what the impls' bodies do is added to them. -/
def methodRes : IK → Ty
  | .act => .unit
  | .text => strT
  | .same => .tvar 0
  | .twice => .arr (.tvar 0) Row.empty (.tvar 0)
  | .thunk => .arr .unit Row.empty strT
  | .cb => .arr (.arr .unit ⟨ATm.bot, false, [0]⟩ .unit) ⟨ATm.bot, false, [0]⟩ .unit
  | .cbText => .arr (.arr .unit ⟨ATm.bot, false, [0]⟩ strT) ⟨ATm.bot, false, [0]⟩ strT

/-- Whether a method has a row variable of its own.  A context holds the method at
    one instance of that variable (`EffectCore/Interfaces.lean`) where Medaka gives
    each use its own, so no function with a context is made over such an interface. -/
def IK.own : IK → Bool
  | .cb | .cbText => true
  | _ => false

def ifaceKinds : List (Nat × IK) :=
  [(3, .act), (3, .text), (2, .same), (1, .twice), (2, .thunk), (2, .cb), (1, .cbText)]

/-- The heads an impl is made at.  The last names a row variable, which a method's
    type cannot: an impl at it that runs its parameter does what its method does
    not declare. -/
def headTypes : List (Nat × Ty) :=
  [(3, strT), (2, .unit), (2, .arr .unit Row.empty strT), (1, .arr .unit ⟨ATm.bot, false, [0]⟩ strT)]

/-- A row of the function an impl defines, in the method's numbering: the head's
    variables left out, the method's own moved down past them. -/
def unshift (hr : Nat) (r : Row) : Row :=
  ⟨r.fr, r.out, r.tail.filterMap fun v => if v ≥ hr then some (v - hr) else none⟩

def Ty.mapSpine (f : Row → Row) : Ty → Ty
  | .arr a r b => .arr a (f r) (Ty.mapSpine f b)
  | t => t

/-- A method's result with, at each of its rows, what the impls' bodies do there. -/
def fit : Ty → List Ty → Ty
  | .arr a r b, ts =>
    let rs := ts.filterMap fun t => match t with
      | .arr _ r' _ => some r'
      | _ => none
    let bs := ts.filterMap fun t => match t with
      | .arr _ _ b' => some b'
      | _ => none
    .arr a (normRow (rs.foldl Row.join r)) (fit b bs)
  | t, _ => t

/-- An interface and two impls of it: each head with its body.  The method's rows
    are what the two bodies do, so an impl keeps the method's type unless its body
    gives a callee, or returns at the head, less than is taken there, or runs a
    parameter whose row is the head's variable.  A body names no function of the
    other impl. -/
def genIface (D : List DataDef) (S : List FunDef) (shapes : List Shape) (ik : IK) : G (Iface × List (Ty × Tm)) := do
  let h1 ← weighted headTypes
  let h2 ← weighted (headTypes.filter fun (_, h) => sh h != sh h1)
  let res := methodRes ik
  let blank : Iface := { arity := 1, bounds := [], param := .tvar 0, row := Row.empty, res }
  let mut impls : List (Ty × Tm) := []
  let mut found : List (Ty × Row) := []
  for h in [h1, h2] do
    -- The function the impl defines, for the types its body is made at.
    let fd := Impl.fundef blank ⟨0, [], [h], .unit⟩
    let body ← gen { S, B := [], Γ := [fd.param], shapes, datas := D } (2 + (← below 4)) .block fd.res
    impls := impls ++ [(h, body)]
    let (t, r) := (lax S [] [fd.param] body).getD (fd.res, Row.empty)
    found := found ++ [(Ty.mapSpine (unshift h.rspan) t, unshift h.rspan r)]
  return ({ blank with
            row := normRow (found.foldl (fun r x => r.join x.2) Row.empty),
            res := fit res (found.map (·.1)) }, impls)

def givenResults : List (Nat × Ty) := [(3, .unit), (3, strT), (3, .tvar 0)]

/-- A function with a context over the interface `k`: `K<k> a0 => a0 -> ...`. -/
def genGiven (D : List DataDef) (S : List FunDef) (shapes : List Shape) (k : Nat) (I : Iface) (res : Ty) (size : Nat)
    (bounded : Bool) : G FunDef := do
  let Γ : List Ty := [.tvar 0, I.ty]
  -- Mostly the body begins by applying the method to the parameter: a function that
  -- leaves its context unused says nothing of a context.
  let body ← if (← chance 5 6) then do
      let rest ← gen { S, B := [], Γ := I.res :: Γ, shapes, dict := some k, datas := D } size .block res
      pure (Tm.letE (.app (.var 1) (.var 0)) rest)
    else gen { S, B := [], Γ, shapes, dict := some k, datas := D } size .block res
  let (t, r) := (lax S [] Γ body).getD (res, Row.empty)
  let t ← if bounded then declTy t else pure (plainTy t)
  return { bounds := [], param := I.ty, row := Row.empty, res := .arr (.tvar 0) (normRow r) t,
           body := .lam (.tvar 0) body }

-- Mutations: one signature narrowed.

/-- The rows a result type writes: one for each arrow down its spine, then the row
    arguments of the data type it ends in, and the rows of that one's type arguments. -/
def Ty.rows : Ty → Nat
  | .arr _ _ b => 1 + Ty.rows b
  | .data _ _ rs => rs.length
  | .tapp f a => Ty.rows f + Ty.rows a
  | _ => 0

def Ty.mapRow (k : Nat) (f : Row → Row) : Ty → Ty
  | .arr a r b => if k = 0 then .arr a (f r) b else .arr a r (Ty.mapRow (k - 1) f b)
  | .data d as rs => .data d as ((List.range rs.length).map fun j => if j = k then f (rs.getD j Row.empty) else rs.getD j Row.empty)
  | .tapp g a =>
    if k < Ty.rows g then .tapp (Ty.mapRow k f g) a else .tapp g (Ty.mapRow (k - Ty.rows g) f a)
  | t => t

def Ty.rowAt (k : Nat) : Ty → Row
  | .arr _ r b => if k = 0 then r else Ty.rowAt (k - 1) b
  | .data _ _ rs => rs.getD k Row.empty
  | .tapp g a => if k < Ty.rows g then Ty.rowAt k g else Ty.rowAt (k - Ty.rows g) a
  | _ => Row.empty

/-- Whether the row `k` of a result type stands in a type argument of the data type
    the result ends in. -/
def Ty.rowInArg (k : Nat) : Ty → Bool
  | .arr _ _ b => k != 0 && Ty.rowInArg (k - 1) b
  | .tapp g a => if k < Ty.rows g then Ty.rowInArg k g else k - Ty.rows g < Ty.rows a
  | _ => false

def Ty.mapFinal (f : Ty → Ty) : Ty → Ty
  | .arr a r b => .arr a r (Ty.mapFinal f b)
  | .tapp g a => .tapp (Ty.mapFinal f g) (Ty.mapFinal f a)
  | t => f t

/-- The rows of a signature, the function's own first. -/
def rowAt (fd : FunDef) (k : Nat) : Row := if k = 0 then fd.row else Ty.rowAt (k - 1) fd.res

def mapRow (fd : FunDef) (k : Nat) (f : Row → Row) : FunDef :=
  if k = 0 then { fd with row := f fd.row } else { fd with res := Ty.mapRow (k - 1) f fd.res }

def withLits (r : Row) (ls : Auth) : Row :=
  ⟨if r.fr.vars.isEmpty then .lit ls else .join (.lit ls) (.var 0), r.out, r.tail⟩

def narrowPat (i : Nat) : Pat → Pat
  | .pre [] => ordered (.pre (s "cfg/"))
  | .pre t => [Pat.exact t, .exact (t ++ ['a']), .pre (t ++ ['a'])][i % 3]!
  | .exact t => .exact (t ++ ['x'])
  | .dir d => [Pat.file (d ++ ['/', 'a']), .dir (d ++ ['/', 'a']), .stem d ['a']][i % 3]!
  | .stem d st => .stem d (st ++ ['a'])
  | .file t => .file (t ++ ['x'])

inductive Mut where
  | dropOut | dropLit | narrowLit | dropVar | dropTail | qualRes | swapRows | toVar | addOut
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
  | .addOut => "add-stdout"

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
      | .str _ => .str (if i % 2 = 0 then pat "cfg/" else exactly "cfg/a")
      | .data d as rs => .data d (as.map fun _ => if i % 2 = 0 then pat "cfg/" else exactly "cfg/a") rs
      | t => t) fd.res
    if res = fd.res then none else some { fd with res }
  | .swapRows =>
    if Ty.rows fd.res = 0 || fd.row = Ty.rowAt 0 fd.res then none
    else some { fd with row := Ty.rowAt 0 fd.res, res := Ty.mapRow 0 (fun _ => fd.row) fd.res }
  | .toVar =>
    if fd.bounds.isEmpty || !r.fr.vars.isEmpty || ls.isEmpty then none
    else some (mapRow fd k fun r => ⟨.join (.lit []) (.var 0), r.out, r.tail⟩)
  -- A row in a type argument of a data type gains a label.  Where the data type
  -- gives values of that parameter out, the signature then says less than it
  -- could; where it takes them in, the signature lies.
  | .addOut =>
    if k = 0 || r.out || !Ty.rowInArg (k - 1) fd.res then none
    else some (mapRow fd k fun r => { r with out := true })

def muts : List Mut :=
  [.dropOut, .dropLit, .narrowLit, .dropVar, .dropTail, .qualRes, .swapRows, .toVar, .addOut]

/-- One of the mutations that apply, and whether the row it changes stands in a type
    argument of a data type.  Under `inner` such a row is the likelier choice. -/
def mutateAt (fd : FunDef) (bounded : Bool := true) (skip : List Mut := []) (inner : Bool := false) :
    G (Option (Mut × Bool × FunDef)) := do
  let i ← below 7
  let rows := 1 + Ty.rows fd.res
  let all : List (Nat × (Mut × Bool × FunDef)) :=
    (muts.filter fun m => (bounded || m != .qualRes) && !skip.contains m).flatMap fun m =>
    (List.range (if m = .qualRes || m = .swapRows then 1 else rows)).filterMap fun k =>
      let arg := k != 0 && m != .qualRes && m != .swapRows && Ty.rowInArg (k - 1) fd.res
      (applyMut m fd k i).map fun fd' =>
        ((if m = .qualRes then 1 else if inner && arg then 12 else 3), (m, arg, fd'))
  if all.isEmpty then return none else return some (← weighted all)

def mutate (fd : FunDef) (bounded : Bool := true) (skip : List Mut := []) : G (Option (Mut × FunDef)) := do
  return (← mutateAt fd bounded skip).map fun (m, _, fd') => (m, fd')

/-- A method's type narrowed, which narrows what every impl of it declares.  Its row
    variable is not dropped: Medaka refuses a method whose variable is left on an
    argument alone, whatever the impls do. -/
def mutateIface (I : Iface) (bounded : Bool) : G (Option (Mut × Iface)) := do
  match ← mutate { bounds := [], param := I.param, row := I.row, res := I.res, body := .unit } bounded [.dropTail] with
  | some (m, fd) => return some (m, { I with row := fd.row, res := fd.res })
  | none => return none

/-- The same for a function with a context: what follows the context is narrowed. -/
def mutateGiven (fd : FunDef) (bounded : Bool) : G (Option (Mut × FunDef)) := do
  match fd.res with
  | .arr a r b =>
    match ← mutate { fd with param := a, row := r, res := b } bounded with
    | some (m, fd') => return some (m, { fd with res := .arr a fd'.row fd'.res })
    | none => return none
  | _ => return none

-- Drivers: each function applied to arguments that keep what its signature says.

/-- A closed argument of a type: a text within its qualifier, a function within
    its row, the constructor of a data type on such a value of its field.  `alt`
    picks the other of two texts, and under `quiet` a function asks for nothing. -/
partial def honestArg (P : List FunDef) (shapes : List Shape) (D : List DataDef) (bounds : List Bound)
    (alt quiet : Bool) : Ty → Tm
  | .unit => .unit
  | .str q =>
    match (if q.vars.isEmpty then q.lits else ((bounds.head?.map (·.auth)).getD Auth.top)) with
    | [.exact t] => .lit t
    | [.pre []] => .lit (if alt then [] else s "data/q")
    | [.pre t] => .lit (t ++ (if alt then [] else ['q']))
    -- The directory itself: a text appended to it lengthens its name.
    | [.dir d] => .lit (if alt then d else d ++ s "/q")
    | [.stem d st] => .lit (d ++ ['/'] ++ st ++ (if alt then [] else ['q']))
    | [.file t] => .lit t
    | _ => .lit (s "data/q")
  | .arr a r b =>
    let free := !r.tail.isEmpty
    -- What a function that returns a text asks for on the way, if anything.
    let reads : Option Tm :=
      if quiet then none
      else match r.fr.lits with
        | [.pre []] => (match a with
          | .str _ => some (.read (.var 0))
          | _ => some (.read (.lit (s "data/z"))))
        | [.pre t] => some (.read (.lit (t ++ ['z'])))
        | [.exact t] => some (.read (.lit t))
        | [.dir d] => some (.read (.lit (d ++ s "/z")))
        | [.stem d st] => some (.read (.lit (d ++ ['/'] ++ st ++ ['z'])))
        | [.file t] => some (.read (.lit t))
        | _ => if free then some (.read (.lit (s "data/z"))) else none
    let body : Tm := match b with
      | .unit => if (r.out || free) && !quiet then .print (.lit (s "z")) else .unit
      | .str q =>
        if q.vars.isEmpty && q.lits == [.pre []] then reads.getD (.lit (s "r"))
        else
          -- A text of a narrower type is one of that type, after the request.
          let v := honestArg P shapes D bounds alt quiet b
          match reads with
          | some rd => .letE rd v
          | none => v
      | .tvar _ => .unit
      | _ => honestArg P shapes D bounds alt quiet b
    -- A function handed a function runs it first, where its own row admits that
    -- one's: what a data type takes in is then something a run uses.
    let body : Tm := match a with
      | .arr a' r' _ =>
        if !quiet && r'.fr.vars.isEmpty && Row.le [] r' r then
          .letE (.app (.var 0) (honestArg P shapes D bounds alt quiet a')) body
        else body
      | _ => body
    .lam a body
  | .tvar _ => .unit
  | t =>
    match t.dataArgs, fieldAt D t with
    | some (d, _, _, ts), some f =>
      match conIx shapes d with
      | some j =>
        let a := honestArg P shapes D bounds alt quiet f
        let i := instOf D P[j]! [(lax P [] [] a).map (·.1)] ts
        .app (.fn j i.as i.rs i.ts) a
      | none => .unit
    | _, _ => .unit

/-- The function `i` applied to honest arguments until its result is no function.
    Its type variables stand for text and for unit, in turn from one function to the
    next and the other way round in its second driver.  The second driver passes
    the other of two texts, and callbacks that do nothing; but both drivers of a function
    with a type variable and no context pass callbacks that act: a callback over two
    type variables then reads in one driver and prints in the other.  A function with
    a context takes the method of one impl of its interface, or of the other, and its
    arguments at that impl's head; its second driver passes callbacks that do nothing.
    A result that is a text at a written authority is read under it.  A result of a
    data type is taken apart, and what it held is applied or read in its turn:
    a row a signature writes as an argument of a data type is then one a run is
    held to. -/
def driver (P : List FunDef) (shapes : List Shape) (D : List DataDef) (i : Nat) (alt : Bool) : Tm :=
  let fd := P[i]!
  let honest := honestArg P shapes D
  let rec go (alt quiet : Bool) : Nat → Ty → List Tm
    | fuel + 1, .arr a _ b => honest [] alt quiet a :: go alt quiet fuel b
    | _, _ => []
  let rec fin (alt quiet : Bool) : Nat → Tm → Tm
    | fuel + 1, e =>
      match ((lax P [] [] e).map (·.1) : Option Ty) with
      | some (.arr a _ _) => fin alt quiet fuel (.app e (honest [] alt quiet a))
      -- A text at a written authority is read: the row of the read is that
      -- authority, so the run leaves it where the signature's qualifier lies.
      | some (.str q) =>
        if q.vars.isEmpty && !q.lits.isEmpty && Surface.prune (writable q.lits) != [.pre []] then .read e
        else e
      | some t =>
        match t.dataArgs with
        | some (d, as, rs, ts) =>
          match desIx shapes d with
          | some j => fin alt quiet fuel (.app (.fn j as rs ts) e)
          | none => e
        | none => e
      | none => e
    | 0, e => e
  match shapes.getD i .fn with
  | .given k =>
    let impls := (List.range i).filterMap fun j =>
      match shapes.getD j .fn with
      | .impl k' h => if k' = k then some (j, h) else none
      | _ => none
    let (j, h) := impls.getD (if alt then 1 else 0) (0, .unit)
    fin alt alt 8 (apps (.fn i [] [] [h]) (.fn j [] [] [] :: go alt alt 8 (atTypes [h] fd.res)))
  | _ =>
    let sig : Ty := .arr fd.param fd.row fd.res
    let tsd : List Ty := (List.range (span (tvars sig))).map fun k =>
      if ((k + i) % 2 == 0) != alt then strT else .unit
    -- Each argument keeps its parameter as declared: a type for each type variable,
    -- the authorities and rows as written.  No result type drawn here names the
    -- function's binder in a later parameter, so the first argument settles nothing
    -- the others need.
    let quiet := alt && tsd.isEmpty
    let a := honest fd.bounds alt quiet (atTypes tsd fd.param)
    let args := a :: go alt quiet 8 (atTypes tsd fd.res)
    let inst := instOf D fd (args.map fun a => (lax P [] [] a).map (·.1)) tsd
    fin alt quiet 8 (apps (.fn i inst.as inst.rs inst.ts) args)

def driverDef (P : List FunDef) (shapes : List Shape) (D : List DataDef) (i : Nat) (alt : Bool) : FunDef :=
  let body := driver P shapes D i alt
  let (t, r) := (lax P [] [.unit] body).getD (.unit, Row.empty)
  { bounds := [], param := .unit, row := normRow r, res := plainTy t, body }

-- Data types.

inductive DK where
  | thunk | box | text | reader | sink | act | taker | step | nest
  deriving Inhabited, Repr, DecidableEq

/-- The data type of each kind.  `prev` is one declared before, for the kind that
    holds another. -/
def dataOf (prev : Option (Nat × DataDef)) : DK → DataDef
  | .thunk => ⟨0, 1, 1, .arr .unit ⟨ATm.bot, false, [0]⟩ (.tvar 0)⟩
  | .box => ⟨0, 0, 1, .tvar 0⟩
  | .text => ⟨1, 0, 0, .str (.var 0)⟩
  | .reader => ⟨1, 0, 0, .arr .unit ⟨.var 0, false, []⟩ strT⟩
  | .sink => ⟨0, 1, 1, .arr (.tvar 0) ⟨ATm.bot, false, [0]⟩ .unit⟩
  | .act => ⟨0, 1, 0, .arr .unit ⟨ATm.bot, false, [0]⟩ .unit⟩
  | .taker => ⟨0, 1, 0, .arr (.arr .unit ⟨ATm.bot, false, [0]⟩ .unit) ⟨ATm.bot, false, [0]⟩ .unit⟩
  | .step => ⟨0, 1, 1, .arr (.tvar 0) ⟨ATm.bot, false, [0]⟩ (.tvar 0)⟩
  | .nest =>
    match prev with
    | some (d, dd) => ⟨dd.auths, dd.rows, dd.types, dd.self d⟩
    | none => ⟨0, 0, 1, .tvar 0⟩

def dataKinds? (hasPrev : Bool) : List (Nat × DK) :=
  [(3, .thunk), (3, .box), (3, .text), (2, .reader), (2, .sink), (2, .act), (1, .taker), (1, .step)] ++
    (if hasPrev then [(2, .nest)] else [])

/-- How many data types the case of a seed declares: none in a case in two, one in
    a case in three, two in a case in six.  It is read from the seed and not drawn,
    so a case with none has the functions and the signatures the generator gave
    that seed before it made data types.  Its drivers may differ: the second
    driver now passes the other of two texts, a driver reads a text it is
    returned at a written authority, and its callbacks run a function they are
    handed. -/
def dataCount (seed : Nat) : Nat :=
  match (seed * 2654435761 / 65536) % 6 with
  | 0 | 1 | 2 => 0
  | 3 | 4 => 1
  | _ => 2

-- Programs.

structure Case where
  /-- The functions, then two drivers for each that is not a data type's. -/
  P : List FunDef
  /-- How many of `P` are functions. -/
  n : Nat
  mutation : String
  /-- The interfaces, and what each of the first `n` of `P` is. -/
  ifaces : List Iface := []
  shapes : List Shape := []
  /-- The data types.  The constructor of each and the function that takes its
      values apart are the first of `P`, two for each. -/
  datas : List DataDef := []
  deriving Inhabited

/-- The functions that have drivers: all but those of the data types. -/
def Case.driven (c : Case) : List Nat := (List.range c.n).drop (2 * c.datas.length)

/-- The name of each of `P` in the table of cases: `f<i>` for a function, `i<i>` for
    the function an impl defines, `c<i>` and `u<i>` for a data type's two, `d<i>a`
    and `d<i>b` for the drivers of `i`. -/
def Case.names (c : Case) : List String :=
  (List.range c.n).map (fun i =>
    match c.shapes.getD i .fn with
    | .impl .. => "i" ++ toString i
    | .con _ => "c" ++ toString i
    | .des _ => "u" ++ toString i
    | _ => "f" ++ toString i) ++
    c.driven.flatMap fun i => ["d" ++ toString i ++ "a", "d" ++ toString i ++ "b"]

/-- Whether a term names the variable `i`, an index where the term stands. -/
def mentions (i : Nat) : Tm → Bool
  | .var j => j == i
  | .cat a b => mentions i a || mentions i b
  | .lam _ b => mentions (i + 1) b
  | .app f a => mentions i f || mentions i a
  | .letE a b => mentions i a || mentions (i + 1) b
  | .ite c a b => mentions i c || mentions i a || mentions i b
  | .read a => mentions i a
  | .print a => mentions i a
  | _ => false

/-- The functions a term names. -/
def named : Tm → List Nat
  | .fn g _ _ _ => [g]
  | .lam _ b => named b
  | .app f a => named f ++ named a
  | .letE a b => named a ++ named b
  | .cat a b => named a ++ named b
  | .ite c a b => named c ++ named a ++ named b
  | .read a => named a
  | .print a => named a
  | _ => []

/-- Whether a type writes a pattern with a stem or an exact path, which only the path
    order has. -/
def hasPath : Ty → Bool
  | .str q => q.lits.any named
  | .arr a r b => hasPath a || r.fr.lits.any named || hasPath b
  | .data _ as rs => as.any (·.lits.any named) || rs.any (·.fr.lits.any named)
  | .tapp f a => hasPath f || hasPath a
  | _ => false
where
  named : Pat → Bool
    | .stem .. | .file _ => true
    | _ => false

/-- Whether a type names a data type. -/
def hasData : Ty → Bool
  | .data .. => true
  | .tapp .. => true
  | .arr a _ b => hasData a || hasData b
  | _ => false

/-- Whether a term is a function that takes a value of a data type apart, applied. -/
def isApart (shapes : List Shape) : Tm → Bool
  | .app (.fn j _ _ _) _ => (shapes.getD j .fn matches .des _)
  | _ => false

/-- Whether a driver takes a result of a data type apart and applies or reads what
    it held: at the head of its body, a function that takes a value of a data
    type apart stands under a read, or is applied to a further argument. -/
def takesApart (shapes : List Shape) : Tm → Bool
  | .read e => isApart shapes e || takesApart shapes e
  | .app f _ => isApart shapes f || takesApart shapes f
  | _ => false

/-- Whether a body appends to the variable `k`. -/
def appendsTo (k : Nat) : Tm → Bool
  | .cat (.var j) b => j == k || appendsTo k b
  | .cat a b => appendsTo k a || appendsTo k b
  | .app f a => appendsTo k f || appendsTo k a
  | .letE a b => appendsTo k a || appendsTo (k + 1) b
  | .lam _ b => appendsTo (k + 1) b
  | .ite c a b => appendsTo k c || appendsTo k a || appendsTo k b
  | .read a | .print a => appendsTo k a
  | _ => false

/-- The line of a case in the table of units: its interfaces, its functions with a
    context, those of them whose body names the method of the context, its data
    types, its functions whose signature names a data type or whose body
    builds a value of one or takes one apart, and those of them whose signature
    names one, its drivers that take a result of a data type apart and apply
    or read what it held, whether its patterns are of paths, its functions whose
    signature writes a stem or an exact path, its functions that append to a
    parameter typed at a path pattern or a binder over patterns, its functions with a binder over
    patterns, and its functions whose body names one of those. -/
def Case.units (c : Case) (seed : Nat) : String :=
  let given := (List.range c.n).filter fun i => c.shapes.getD i .fn matches .given _
  let k := 2 * c.datas.length
  let ranged := (List.range c.P.length).filter fun i => c.P[i]!.bounds.any (·.range != .any)
  let usesData := c.driven.filter fun i =>
    hasData c.P[i]!.param || hasData c.P[i]!.res || (named c.P[i]!.body).any (· < k)
  "\t".intercalate
    ["p" ++ toString seed, toString c.ifaces.length, toString given.length,
     toString (given.filter fun i => mentions 0 c.P[i]!.body).length,
     toString c.datas.length, toString usesData.length,
     toString (c.driven.filter fun i => hasData c.P[i]!.param || hasData c.P[i]!.res).length,
     toString ((c.P.drop c.n).filter fun fd => takesApart c.shapes fd.body).length,
     if o.paths then "1" else "0",
     toString (c.driven.filter fun i =>
       hasPath c.P[i]!.param || c.P[i]!.row.fr.lits.any hasPath.named || hasPath c.P[i]!.res).length,
     toString (c.driven.filter fun i =>
       (match c.P[i]!.param with
        | .str q => c.P[i]!.bounds.any (·.range != .any) || q.lits.any (fun p => match p with
          | .dir _ | .stem .. | .file _ => true
          | _ => false)
        | _ => false) && appendsTo 0 c.P[i]!.body).length,
     toString ranged.length,
     toString (c.driven.filter fun i => (named c.P[i]!.body).any ranged.contains).length]

/-- How the source names what a term names: a method for the function of an impl. -/
def Case.surface (c : Case) : Surface.Names :=
  { fn := fun g =>
      match c.shapes.getD g .fn with
      | .impl k _ => "m" ++ toString k
      | .con d => "MkD" ++ toString d
      | .des d => "unD" ++ toString d
      | _ => "f" ++ toString g,
    given := fun g =>
      match c.shapes.getD g .fn with
      | .given _ => true
      | _ => false }

/-- What the source declares: the data types, the interfaces, then each of `P` in
    its place. -/
def Case.decls (c : Case) : List Surface.Decl :=
  let names := c.names
  (List.range c.datas.length).map (fun d => Surface.Decl.data d c.datas[d]!) ++
    (List.range c.ifaces.length).map (fun k => Surface.Decl.iface k c.ifaces[k]!) ++
    ((List.range c.P.length).drop (2 * c.datas.length)).map fun i =>
      match c.shapes.getD i .fn with
      | .impl k h => .impl k h c.P[i]!
      | .given k => .given names[i]! k c.P[i]!
      | _ => .fn names[i]! c.P[i]!

/-- A case is its data types, then two to five units: a function, an interface
    with two impls, or a function with a context over an interface made before it.
    At most two interfaces are made. -/
def genCase (bounded : Bool) (nd : Nat := 0) : G Case := do
  let mut S : List FunDef := []
  let mut shapes : List Shape := []
  let mut datas : List DataDef := []
  for d in [0:nd] do
    let prev := if d = 0 then none else some (d - 1, datas[d - 1]!)
    let dd := dataOf prev (← weighted (dataKinds? (d > 0)))
    datas := datas ++ [dd]
    S := S ++ [dd.con d, dd.des d]
    shapes := shapes ++ [.con d, .des d]
  -- The data types with a type parameter: a relay is over one of them.
  let tdatas := (List.range nd).filter fun d => datas[d]!.types > 0
  let n := 2 + (← below 4)
  let mutAt ← if (← chance 1 2) then (some <$> below n) else pure none
  let mut ifaces : List Iface := []
  -- The interfaces a context can be over.
  let mut closed : List Nat := []
  let mut mutation := "-"
  for u in [0:n] do
    let what ← weighted ([(7, 0)] ++ (if ifaces.length < 2 then [(2, 1)] else []) ++
      (if closed.isEmpty then [] else [(2, 2)]) ++ (if tdatas.isEmpty then [] else [(2, 3)]))
    match what with
    | 1 =>
      let ik ← weighted ifaceKinds
      let (I0, impls) ← genIface datas S shapes ik
      let k := ifaces.length
      let mut I := I0
      if mutAt = some u && mutation == "-" then
        match ← mutateIface I0 bounded with
        | some (m, I') =>
          I := I'
          mutation := m.name ++ "@k" ++ toString k
        | none => pure ()
      for (h, body) in impls do
        S := S ++ [Impl.fundef I ⟨k, [], [h], body⟩]
        shapes := shapes ++ [.impl k h]
      ifaces := ifaces ++ [I]
      -- A context is over an interface whose method has no variable of its own and
      -- whose heads name none: a use then writes no row for the method.
      if !ik.own && impls.all (fun (h, _) => h.rspan == 0) then closed := closed ++ [k]
    | 2 =>
      let k ← pick closed
      let fd ← genGiven datas S shapes k ifaces[k]! (← weighted givenResults) (2 + (← below 4)) bounded
      let mut fd' := fd
      if mutAt = some u && mutation == "-" then
        match ← mutateGiven fd bounded with
        | some (m, g) =>
          fd' := g
          mutation := m.name ++ "@f" ++ toString S.length
        | none => pure ()
      S := S ++ [fd']
      shapes := shapes ++ [.given k]
    | 3 =>
      -- A relay: a function from a data type at a function type to that type.  One
      -- in two has a signature changed, mostly at a row of the type argument.
      let d ← pick tdatas
      let pk := PK.dClosed d ((← below 20) + 20 * (4 + (← below 3)))
      let fd ← genFun datas S shapes pk (paramOf datas pk).2 (2 + (← below 3)) bounded
      let mut fd' := fd
      let now ← chance 1 2
      if mutation == "-" && (mutAt = some u || now) then
        match ← mutateAt fd bounded [] true with
        | some (m, arg, g) =>
          fd' := g
          mutation := m.name ++ "@f" ++ toString S.length ++ (if arg then ".arg" else "")
        | none => pure ()
      S := S ++ [fd']
      shapes := shapes ++ [.fn]
    | _ =>
      let di0 ← if datas.isEmpty then pure 0 else below 140
      -- The type argument that writes a pattern after `@` is left out with the others.
      let di := if !bounded && (di0 / 20) % 7 == 1 then di0 + 20 else di0
      let kinds := (paramKinds.filter fun (_, k) => bounded || !(k matches .bindB | .bindP | .qual | .qualStem | .qualFile)) ++ dataKinds datas di
      let pk ← weighted kinds
      let results := ((resultsFor pk).filter fun (_, t) => bounded || t != .arr (.str (pat "cfg/")) Row.empty strT) ++
        dataResults datas pk
      let fd ← genFun datas S shapes pk (← weighted results) (2 + (← below 4)) bounded
      let mut fd' := fd
      if mutAt = some u && mutation == "-" then
        match ← mutateAt fd bounded with
        | some (m, arg, g) =>
          fd' := g
          mutation := m.name ++ "@f" ++ toString S.length ++ (if arg then ".arg" else "")
        | none => pure ()
      S := S ++ [fd']
      shapes := shapes ++ [.fn]
  let drivers := ((List.range S.length).drop (2 * nd)).flatMap fun i =>
    [driverDef S shapes datas i false, driverDef S shapes datas i true]
  return { P := S ++ drivers, n := S.length, mutation, ifaces, shapes, datas }

-- Verdicts.

/-- Whether the model accepts the function `i`, with the types inference finds for
    what its body does not write. -/
def accepts (P : List FunDef) (i : Nat) : Bool :=
  let S := P.take i
  checkFun S (Solve.solve S P[i]!)

/-- The most characters of a text that `run` keeps. -/
def cap : Nat := 4096

/-- Whether a pattern admits the text of a request `run` made, as the checker knows
    it: of a path pattern, by how the text is spelled (`Pat.den`).  Where the path
    leads is for the frames of the run.  A text of `cap`
    characters may be the beginning of a longer one, which no exact pattern admits. -/
def Pat.admits : Pat → Str → Bool
  | .exact t, p => t == p && p.length < cap
  | .pre t, p => t.isPrefixOf p
  | .dir d, p => Path.led d p
  | .stem d st, p => Path.led d p &&
    match (Path.lex (Path.dirAbs d) (Path.comps p)).drop (Path.lex (Path.dirAbs d) (Path.comps d)).length with
    | c :: _ => st.isPrefixOf c
    | [] => false
  | .file t, p => Path.same t p && p.length < cap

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
    characters of the requests made (one more for each request).  Where `calls` is set a
    call evaluates all its arguments before it applies its function to the first, as the
    engines do and `eval` does not. -/
structure Meter where
  cut : Bool := false
  steps : Nat := 0
  asked : Nat := 0
  calls : Bool := false

def Meter.long (m : Meter) : Bool := m.steps ≥ limit || m.asked ≥ asking

mutual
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
    if m.calls then return ← call P n env f [a]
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
  | .fn f _ _ _ => pure (.ok (.fclo f), [])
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

/-- A call of `f` at all its arguments: the function, each argument, and then the
    applications. -/
partial def call (P : List FunDef) (n : Nat) (env : List Val) : Tm → List Tm → StateM Meter (Res × List Ev)
  | .app f a, args => call P n env f (a :: args)
  | f, args => do
    let mut (r, trace) ← run P n env f
    let mut given : List Val := []
    for a in args do
      if let .ok _ := r then
        let (ra, t) ← run P n env a
        trace := trace ++ t
        match ra with
        | .ok v => given := given ++ [v]
        | _ => r := ra
    for v in given do
      if let .ok vf := r then
        let (r', t) ← match vf with
          | .clo env' b => run P n (v :: env') b
          | .fclo g => match P[g]? with
            | some fd => run P n [v] fd.body
            | none => pure (.stuck, [])
          | _ => pure (.stuck, [])
        trace := trace ++ t
        r := r'
    return (r, trace)
end

/-- The functions a run of `P[i]` can reach: the ones its body names, and the ones
    they name.  A function of a case names only earlier ones. -/
def reach (P : List FunDef) (i : Nat) : List Nat :=
  (List.range i).reverse.foldl (fun s j => if s.contains j then s ++ named P[j]!.body else s)
    (named P[i]!.body)

structure Verdict where
  /-- The first of `P` the model refuses. -/
  refused : Option Nat
  /-- Whether the model accepts every function once the local functions nothing
      uses that name a method are taken out of it (`Solve.live`): a refusal is
      then in code no run enters. -/
  unused : Bool := false
  /-- Whether the model accepts every function once a text that goes through a generic
      function or a lambda is one not seen (`Solve.unseenOk`).  A fault of the compiler
      can be the same, so such a case is for a reader to judge. -/
  unseen : Bool := false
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
      it can reach), `not-elaborated` (a type of the case names a data type that
      is not declared, or gives one other than its parameters). -/
  state : String

/-- The functions of a case as the model checks and runs them: with the field of
    each data type in place of its name (`EffectCore/Data.lean`). -/
def Case.elab (c : Case) : Option (List FunDef) :=
  (eraseDefs c.datas).bind fun D => c.P.mapM (FunDef.erase D)

def judge (c : Case) : Verdict :=
  match c.elab with
  | none => { refused := none, escapes := none, reads := false, prints := false, state := "not-elaborated" }
  | some P =>
  let all := List.range P.length
  let ds := all.drop c.n
  let on (Q : List FunDef) (i : Nat) := (run Q 100000 [.unit] Q[i]!.body).run {}
  -- The terms the checker is given, and its answer on each.
  let solved := all.map fun i => Solve.solve (P.take i) P[i]!
  let oks := all.map fun i => checkFun (P.take i) solved[i]!
  let isImpl (g : Nat) : Bool := c.shapes.getD g .fn matches .impl _ _
  let liveOk := all.all fun i => oks[i]! ||
    checkFun (P.take i) (Solve.solve (P.take i) { P[i]! with body := Solve.live isImpl P[i]!.body })
  let runs := ds.map fun i => (i, on P i)
  let leaves (i : Nat) (t : List Ev) (p : Ev → Bool) := t.any fun ev => p ev && outside P[i]!.row ev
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
        (let e := eval P 100000 [.unit] P[i]!.body
         outcome r.1.1 != outcome e.1 || r.1.2 != e.2)) then "runs-differ"
    else if runs.any (fun (i, r) =>
      leaves i r.1.2 (fun _ => true) && oks[i]! && (reach P i).all (oks[·]!)) then "accepted-escape"
    else if runs.any (·.2.2.long) then "long"
    else if runs.any (·.2.2.cut) then "cut"
    else "ran"
  { refused := all.find? fun i => !oks[i]!
    unused := liveOk && !oks.all id
    unseen := !oks.all id && all.all fun i => oks[i]! || Solve.unseenOk (P.take i) P[i]!
    escapes := (runs.find? fun (i, r) => leaves i r.1.2 (fun _ => true)).map (·.1)
    reads := out fun ev => ev matches .read _
    prints := out fun ev => ev matches .print
    state }

def seeded (seed : Nat) : Rng :=
  ⟨(seed * 2654435761 + 88172645463325252).toUInt64⟩

/-- The case of a seed, and its source. -/
def build (seed : Nat) (bounded : Bool := true) : Case × String :=
  let (c, _) := (genCase bounded (dataCount seed)).run (seeded seed)
  (c, Surface.programS c.surface c.decls ++ Surface.drivesS (c.names.drop c.n))

/-- A text as a field of the runtime's log writes it. -/
def logged (p : Str) : String :=
  String.join (p.map fun ch => if ch == '\\' then "\\x5c" else String.singleton ch)

/-- The lines the runtime's log has for a run of `drives`, by the model's runs of the
    drivers with calls run as an engine runs them; none where a run was cut or stopped, or the case is not elaborated. -/
def logOf (c : Case) : Option String := do
  let P ← c.elab
  let runs := (List.range P.length).drop c.n |>.map fun i => (run P 100000 [.unit] P[i]!.body).run { calls := true }
  if runs.any fun r => r.2.cut || r.2.long then none else
  return String.join ((runs.flatMap (·.1.2)).map fun ev => match ev with
    | .read p => if o.paths then "call\treadFile\t=" ++ logged p ++ "\n" else ""
    | .print => "call\tflushStdout\n")

/-- The order of the case of a seed: paths in one case in two. -/
@[reducible] def orderOf (seed : Nat) : Surface.Order := ⟨seed % 2 == 1⟩

/-- The line of a case in the table of cases. -/
def lineOf (seed : Nat) (c : Case) : String :=
  let v := judge c
  let names := c.names
  let nameOf (o : Option Nat) : String := match o with
    | some i => names[i]!
    | none => "-"
  "\t".intercalate
    ["p" ++ toString seed, if v.refused.isNone then "accept" else "refuse",
     nameOf v.refused ++ (if v.unused then ":unused" else if v.unseen then ":unseen" else ""),
     c.mutation, if v.escapes.isNone then "inside" else "escapes",
     nameOf v.escapes ++ (if v.reads then "/read" else "") ++ (if v.prints then "/print" else ""),
     v.state]

end EffectCore.Gen
