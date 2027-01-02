/-
  Writes Medaka files that ask the compiler which goals an instance serves, with
  the model's answer to each (`EffectCore/Variance.lean`).

  A case is an interface over one parameter, an impl of it at a head that writes
  `String`, and a function that wants it at the same type with `String @Store "a/*"`
  in place of `String`.  The cases are every method type `X -> Y` with the parameter
  in it, `X` and `Y` from ten shapes, at seven heads, and the interface has the
  method in one of three ways: as its own (`own`), as that of its superinterface
  (`super`), or as that of an interface its own method has a context over (`ctx`).

  Each case is written twice, with the same answer: in `g<n>.mdk`, which declares
  everything it uses, and in `h<n>.mdk`, which imports the data types, the interfaces
  and the impls from `l<n>.mdk`.  For each `g<n>` and `h<n>` there is a `.tsv`, a line
  for each case: the line of the file the compiler refuses the case at, counted from 0, the model's answer, `1`
  where the instance serves the goal, and the case's name, with tabs between.

  The model is asked twice: by the rule (`serves`), and by the order on types, of
  each method at the head and at the goal.  The script fails where the two differ.

  Run after a build:  lake env lean --run scripts/ServesCases.lean <directory> <files>
-/
import EffectCore.Variance
import EffectCore.Surface
open EffectCore EffectCore.Surface

/-- The cases are of the text order. -/
instance : Order := ⟨false⟩

/-- `D0 a = MkD0 a`, `D1 a = MkD1 (a -> Unit)`, `D2 a = MkD2 (a -> a)`, `D3 a = MkD3 Unit`:
    a data type that gives its parameter out, one that takes it in, one that does both,
    and one that holds nothing of it. -/
def datas : List DataDef :=
  [⟨0, 0, 1, .tvar 0⟩, ⟨0, 0, 1, .arr (.tvar 0) Row.empty .unit⟩,
   ⟨0, 0, 1, .arr (.tvar 0) Row.empty (.tvar 0)⟩, ⟨0, 0, 1, .unit⟩]

def fn (a b : Ty) : Ty := .arr a Row.empty b
def dataOf (d : Nat) (t : Ty) : Ty := .tapp (.data d [] []) t

/-- The shapes of a method's argument and of its result. -/
def shapes : List Ty :=
  let a := Ty.tvar 0
  [.unit, a, fn a .unit, fn .unit a, fn a a, fn .unit .unit, dataOf 0 a, dataOf 1 a, dataOf 2 a,
   dataOf 3 a]

def Ty.names : Ty → Bool
  | .tvar _ => true
  | .arr a _ b => Ty.names a || Ty.names b
  | .tapp f a => Ty.names f || Ty.names a
  | _ => false

def methodTypes : List Ty :=
  (shapes.flatMap fun x => shapes.map (fn x)).filter Ty.names

/-- The heads, over what stands for `String`. -/
def heads (s : Ty) : List Ty :=
  [s, fn .unit s, fn s .unit, dataOf 0 s, dataOf 1 s, dataOf 2 s, dataOf 3 s]

/-- A value of a type, as source. -/
partial def valueS : Ty → String
  | .unit => "()"
  | .arr _ _ b => "(_ => " ++ valueS b ++ ")"
  | .tapp (.data 0 _ _) t => "(MkD0 " ++ valueS t ++ ")"
  | .tapp (.data 1 _ _) _ => "(MkD1 (_ => ()))"
  | .tapp (.data 2 _ _) _ => "(MkD2 (x => x))"
  | .tapp (.data 3 _ _) _ => "(MkD3 ())"
  | _ => "\"\""

structure Case where
  kind : String
  method : Ty
  head : Ty
  goal : Ty

def cases : List Case :=
  let pairs := (heads (.str ATm.top)).zip (heads (.str (.lit [.pre "a/".toList])))
  ["own", "super", "ctx"].flatMap fun kind =>
    methodTypes.flatMap fun m => pairs.map fun (h, g) => ⟨kind, m, h, g⟩

/-- The methods in the evidence of the case's interface. -/
def Case.evidence (c : Case) : List Ty :=
  let takes := fn (.tvar 0) .unit
  match c.kind with
  | "own" => [c.method]
  | "super" => ((IfaceSig.flat [⟨1, [c.method], []⟩, ⟨1, [takes], [(0, [0])]⟩])[1]?).getD []
  | _ => [fn c.method takes]

/-- The rule's answer and that of the order on types, each of the types with its data
    types replaced by what they hold.  None where a type does not elaborate. -/
def Case.verdicts (c : Case) : Option (Bool × Bool) := do
  let D ← eraseDefs datas
  let ms ← c.evidence.mapM fun m => m.erase D []
  let h ← c.head.erase D []
  let g ← c.goal.erase D []
  some (serves [] ms [h] [g],
    ms.all fun m => Ty.sub [] (m.subst [] [] [h]) (m.subst [] [] [g]))

/-- The case's interfaces and impls, each after `ex`. -/
def Case.decls (c : Case) (i : Nat) (ex : String) : List String :=
  let n := toString i
  let body (m : Ty) := match m with
    | .arr _ _ b => valueS (b.subst [] [] [c.head])
    | _ => "()"
  let other :=
    [s!"{ex}interface S{n} a0 where", s!"  s{n} : {tyS false c.method}",
     s!"{ex}impl S{n} {argS false c.head} where", s!"  s{n} _ = {body c.method}"]
  let own (ctx : String) :=
    [s!"{ex}interface K{n} a0{if c.kind = "super" then s!" requires S{n} a0" else ""} where",
     s!"  m{n} : {ctx}{if c.kind = "own" then tyS false c.method else "a0 -> Unit"}",
     s!"{ex}impl K{n} {argS false c.head} where",
     s!"  m{n} _ = {if c.kind = "own" then body c.method else "()"}"]
  match c.kind with
  | "own" => own ""
  | "super" => other ++ own ""
  | _ => other ++ own s!"S{n} a0 => "

/-- The functions that want the instance; the last line is the use. -/
def Case.uses (c : Case) (i : Nat) : List String :=
  let n := toString i
  [s!"use{n} : K{n} a0 => Ref a0 -> Unit", s!"use{n} _ = ()",
   s!"go{n} : Ref {argS false c.goal} -> Unit", s!"go{n} r = use{n} r"]

def dataDecls (ex : String) : List String :=
  ["data D0 a = MkD0 a", "data D1 a = MkD1 (a -> Unit)", "data D2 a = MkD2 (a -> a)",
   "data D3 a = MkD3 Unit"].map (ex ++ ·)

def header : List String := ["effect Store Prefix", "main = println \"x\""]

def bit (b : Bool) : String := if b then "1" else "0"

def main (args : List String) : IO Unit := do
  match args with
  | [dir, files] =>
    let n := max 1 files.toNat!
    for f in List.range n do
      let mut lines := header ++ dataDecls ""
      let mut table : List String := []
      let mut lib := dataDecls "public export "
      let mut far := s!"import l{f}.*" :: header
      let mut farTable : List String := []
      for (c, i) in cases.zipIdx do
        if i % n = f then
          let name := s!"{c.kind} m : {tyS false c.method} at {tyS false c.head}"
          match c.verdicts with
          | some (rule, order) =>
            if rule != order then
              throw (IO.userError s!"{name}: the rule says {rule} and the order on types {order}")
            lines := lines ++ c.decls i "" ++ c.uses i
            table := table ++ [s!"{lines.length - 1}\t{bit rule}\t{name}"]
            lib := lib ++ c.decls i "export "
            far := far ++ c.uses i
            farTable := farTable ++ [s!"{far.length - 1}\t{bit rule}\t{name}, imported"]
          | none => throw (IO.userError s!"{name}: a type does not elaborate")
      IO.FS.writeFile s!"{dir}/g{f}.mdk" ("\n".intercalate lines ++ "\n")
      IO.FS.writeFile s!"{dir}/g{f}.tsv" ("\n".intercalate table ++ "\n")
      IO.FS.writeFile s!"{dir}/l{f}.mdk" ("\n".intercalate lib ++ "\n")
      IO.FS.writeFile s!"{dir}/h{f}.mdk" ("\n".intercalate far ++ "\n")
      IO.FS.writeFile s!"{dir}/h{f}.tsv" ("\n".intercalate farTable ++ "\n")
  | _ => throw (IO.userError "usage: ServesCases <directory> <files>")
