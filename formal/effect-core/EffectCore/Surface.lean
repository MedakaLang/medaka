/-
  Effect Core.  A core program written as Medaka source.

  `FileRead` of the model is a user label of the `Prefix` domain, `Store`, in a program
  of the text order, so that a pattern is a text here as it is there, and is `FileRead`
  in one of the path order (`Order`); the model's `read` is the function `load`
  and its `print` is `say`.  A function of the model with an authority variable is
  one whose parameter is a binder, `(x0 : String)`, or a data type at its authority
  parameter, where the variable is written `p0`; its row variable is `e0`.
  An interface is `K<k>` with the method `m<k>`; a function with a context takes
  the method as its first parameter in the model and writes `K<k> a0 =>` here.
  A data type is `D<d>`, with the constructor `MkD<d>` and a function `unD<d>` that
  takes a value apart by its one pattern; its authority parameter is `p0`, its
  row parameter `e0`, and an argument is written in that order before the types;
  the whole domain as an authority argument is `*`.
  Annotations the surface does not write (a lambda's parameter type, what a use of
  a function instantiates its variables with) are dropped: the compiler infers them.
-/
import EffectCore.Data
namespace EffectCore.Surface
open EffectCore

/-- Which order the patterns of a program are of: texts, or paths. -/
class Order where
  paths : Bool

def quote (t : Str) : String := "\"" ++ String.ofList t ++ "\""

/-- The members no other member covers, each once. -/
def prune (a : Auth) : Auth := a.norm

/-- A directory's path with a stem in it, as a pattern writes them. -/
def stemS (d st : Str) : String := quote (d ++ ['/'] ++ st ++ ['*'])

/-- What follows the label for one pattern: nothing for the whole domain. -/
def patS : Pat → String
  | .exact t => " " ++ quote t
  | .pre [] => ""
  | .pre t => " " ++ quote (t ++ ['*'])
  | .dir d => " " ++ stemS d []
  | .stem d st => " " ++ stemS d st
  | .file t => " " ++ quote t

variable [o : Order]

/-- The label of the model's reads. -/
def label : String := if o.paths then "FileRead" else "Store"

/-- The name of the authority variable where a type is written: a function's is its
    binder `x0`, a data type's its parameter `p0`. -/
def avar (inData : Bool) : String := if inData then "p0" else "x0"

def atoms (inData : Bool) (r : Row) : List String :=
  (prune r.fr.lits).map (fun p => label ++ patS p) ++
    (if r.fr.vars.isEmpty then [] else [label ++ " " ++ avar inData]) ++
    (if r.out then ["Stdout"] else [])

/-- A row with the space that follows it, or nothing for the empty row. -/
def rowS (inData : Bool) (r : Row) : String :=
  let body := ", ".intercalate (atoms inData r)
  if r.tail.isEmpty then (if body.isEmpty then "" else "<" ++ body ++ "> ")
  else if body.isEmpty then "<e0> "
  else "<" ++ body ++ " | e0> "

/-- A row as an argument of a data type: the empty one is written too. -/
def rowArgS (inData : Bool) (r : Row) : String :=
  let body := ", ".intercalate (atoms inData r)
  if r.tail.isEmpty then "<" ++ body ++ ">"
  else if body.isEmpty then "<e0>"
  else "<" ++ body ++ " | e0>"

/-- An authority as an argument of a data type: the variable, or one pattern. -/
def authArgS (inData : Bool) (q : ATm) : String :=
  if !q.vars.isEmpty then (if q.lits.isEmpty then avar inData else "?")
  else match prune q.lits with
    -- The whole domain is `*`: the text `"*"` is a pattern, which the compiler
    -- sets below it.
    | [.pre []] => "*"
    | [.exact t] => quote t
    | [.pre t] => quote (t ++ ['*'])
    | [.dir d] => stemS d []
    | [.stem d st] => stemS d st
    | [.file t] => quote t
    | _ => "?"

def strS (inData : Bool) (q : ATm) : String :=
  if !q.vars.isEmpty then (if inData && q.lits.isEmpty then "String @p0" else "String @?")
  else match prune q.lits with
    | [.pre []] => "String"
    | [p] => "String @" ++ label ++ patS p
    | _ => "String @?"

mutual
partial def tyV (inData : Bool) (paren : Bool) : Ty → String
  | .unit => "Unit"
  | .str q => strS inData q
  | .arr a r b =>
    let t := tyV inData true a ++ " -> " ++ rowS inData r ++ tyV inData false b
    if paren then "(" ++ t ++ ")" else t
  | .tvar k => "a" ++ toString k
  | t =>
    match t.dataArgs with
    | some (d, as, rs, ts) =>
      "D" ++ toString d ++ String.join (as.map fun q => " " ++ authArgS inData q) ++
        String.join (rs.map fun r => " " ++ rowArgS inData r) ++
        String.join (ts.map fun a => " " ++ argS inData a)
    | none => "?"

/-- A type as an argument: in parentheses unless it is one word. -/
partial def argS (inData : Bool) (t : Ty) : String :=
  let x := tyV inData true t
  match t with
  | .str _ => if x = "String" then x else "(" ++ x ++ ")"
  | .tapp .. => "(" ++ x ++ ")"
  | .data _ as rs => if as.isEmpty && rs.isEmpty then x else "(" ++ x ++ ")"
  | _ => x
end

def tyS (paren : Bool) (t : Ty) : String := tyV false paren t

/-- A signature.  A function whose parameter is a text its row may name writes it
    as a binder, `(x0 : String)`; any other function with an authority variable
    names it `p0`, as a data type does. -/
def sigS (name : String) (fd : FunDef) : String :=
  match fd.param, fd.bounds with
  | .str (.var 0), [b] =>
    let p := match prune b.auth with
      -- `L*`: the binder ranges over patterns.
      | [.pre []] => if b.range == .any then "(x0 : String)" else "(x0 : String @" ++ label ++ "*)"
      | [p] => "(x0 : String @" ++ label ++ patS p ++ ")"
      | _ => "(x0 : String @?)"
    name ++ " : " ++ p ++ " -> " ++ rowS false fd.row ++ tyS false fd.res
  | t, _ => name ++ " : " ++ tyV true true t ++ " -> " ++ rowS true fd.row ++ tyV true false fd.res

/-- The name of the variable `i` binders up, with `d` binders in scope. -/
def var (d i : Nat) : String := "x" ++ toString (d - 1 - i)

/-- How a term's names are written. -/
structure Names where
  /-- The name a use of the function `g` has. -/
  fn : Nat → String := fun g => "f" ++ toString g
  /-- Whether the function `g` takes its first argument from a context: a use does
      not write that argument. -/
  given : Nat → Bool := fun _ => false
  /-- In a function with a context, the method: its outermost variable holds it. -/
  method : Option String := none

def atomic (N : Names) : Tm → Bool
  | .var _ | .unit | .lit _ | .fn .. => true
  | .app (.fn g _ _ _) _ => N.given g
  | _ => false

mutual
/-- On one line, with no parentheses of its own unless it is a lambda. -/
partial def bare (N : Names) (d : Nat) : Tm → String
  | .var i => if d - 1 - i = 0 then N.method.getD (var d i) else var d i
  | .unit => "()"
  | .lit t => quote t
  | .fn f _ _ _ => N.fn f
  | .cat a b => inl N d a ++ " ++ " ++ inl N d b
  | .lam _ b => "(x" ++ toString d ++ " => " ++ bare N (d + 1) b ++ ")"
  | .app f a =>
    match f with
    | .fn g _ _ _ => if N.given g then N.fn g else N.fn g ++ " " ++ inl N d a
    | _ => spine N d f ++ " " ++ inl N d a
  | .letE a b => "(x" ++ toString d ++ " => " ++ bare N (d + 1) b ++ ") " ++ inl N d a
  | .ite c a b => "if " ++ inl N d c ++ " == \"\" then " ++ bare N d a ++ " else " ++ bare N d b
  | .read a => "load " ++ inl N d a
  | .print a => "say " ++ inl N d a

/-- On one line, as an operand. -/
partial def inl (N : Names) (d : Nat) (t : Tm) : String :=
  match t with
  | .lam .. => bare N d t
  | _ => if atomic N t then bare N d t else "(" ++ bare N d t ++ ")"

/-- The function side of an application. -/
partial def spine (N : Names) (d : Nat) : Tm → String
  | .app f a =>
    match f with
    | .fn g _ _ _ => if N.given g then N.fn g else N.fn g ++ " " ++ inl N d a
    | _ => spine N d f ++ " " ++ inl N d a
  | t => inl N d t
end

/-- Whether a body is written as a block: it binds, or a branch of it does. -/
def needsBlock : Tm → Bool
  | .letE .. => true
  | .ite _ a b => needsBlock a || needsBlock b
  | _ => false

def pad (n : Nat) : String := String.ofList (List.replicate n ' ')

mutual
/-- The lines of a block indented by `ind`. -/
partial def block (N : Names) (ind d : Nat) (t : Tm) : List String :=
  match t with
  | .letE a b => (pad ind ++ "let x" ++ toString d ++ " = " ++ rhs N ind d a) :: block N ind (d + 1) b
  | .ite c a b =>
    if needsBlock t then
      [pad ind ++ "if " ++ inl N d c ++ " == \"\" then"] ++ block N (ind + 2) d a ++
        [pad ind ++ "else"] ++ block N (ind + 2) d b
    else [pad ind ++ rhs N ind d t]
  | _ => [pad ind ++ rhs N ind d t]

/-- An expression that starts on a line indented by `ind`.  A lambda that is the
    whole of it, or its last argument, may take a block as its body. -/
partial def rhs (N : Names) (ind d : Nat) (t : Tm) : String :=
  match t with
  | .lam _ b => if needsBlock b then lamBlock N ind d b else bare N d t
  | .app f (.lam _ b) => if needsBlock b then spine N d f ++ " " ++ lamBlock N ind d b else bare N d t
  | _ => bare N d t

partial def lamBlock (N : Names) (ind d : Nat) (b : Tm) : String :=
  "(x" ++ toString d ++ " =>\n" ++ "\n".intercalate (block N (ind + 2) (d + 1) b) ++ ")"
end

/-- A definition `name x<d-1> = body`, indented by `ind`, with `d` variables in scope. -/
def bodyS (N : Names) (ind d : Nat) (name : String) (body : Tm) : String :=
  let head := pad ind ++ name ++ " x" ++ toString (d - 1) ++ " ="
  if needsBlock body then head ++ "\n" ++ "\n".intercalate (block N (ind + 2) d body)
  else head ++ " " ++ rhs N ind d body

/-- The two functions that ask for something.  Of a program run by an engine in an empty
    directory `load` is the empty text, as the model's `read` is, whether the file is missing
    or the read is refused, and where it is refused asks for its bytes too, which the
    log then shows; `say` asks for the write of nothing, which the runtime's log
    (`MEDAKA_PERFORMED_LOG`) has a line for on each engine.  A label of the text order is the
    program's own, and no runtime is asked for it. -/
def prelude : String :=
  (if o.paths then "" else "effect Store Prefix\n\n") ++
  "load : (path : String) -> <" ++ label ++ " path> String\n" ++
  (if o.paths then "load path = match readFile path\n  Ok text => text\n  Err e =>\n    let _ = if stringSlice 0 12 e == \"ENOTCAPABLE:\" then readFileBytes path else Err \"\"\n    \"\"\n\n" else "load _ = \"\"\n\n") ++
  "say : String -> <Stdout> Unit\nsay _ = flushStdout ()\n"

/-- What an engine runs: each of the drivers `ds`, in order. -/
def drivesS (ds : List String) : String :=
  "\nexport\ndrives : Unit -> <" ++ label ++ ", Stdout> Unit\ndrives _ =\n" ++
  String.join (ds.map fun d => "  let _ = " ++ d ++ " ()\n") ++ "  ()\n"

/-- What a program declares. -/
inductive Decl where
  | fn (name : String) (fd : FunDef)
  /-- The data type `d`, with the function that takes its values apart. -/
  | data (d : Nat) (dd : DataDef)
  /-- The interface `k`. -/
  | iface (k : Nat) (I : Iface)
  /-- An impl of the interface `k` at a head, as the function it defines. -/
  | impl (k : Nat) (head : Ty) (fd : FunDef)
  /-- A function whose first parameter is the method of the interface `k`, and whose
      body is a lambda: the rest is what the source writes after the context. -/
  | given (name : String) (k : Nat) (fd : FunDef)

/-- A data type, and the function that takes a value of it apart. -/
def dataS (d : Nat) (dd : DataDef) : String :=
  let D := "D" ++ toString d
  let ps := (if dd.auths = 0 then "" else " (p0 : Authority " ++ label ++ ")") ++
    (if dd.rows = 0 then "" else " (e0 : Effect)") ++
    String.join ((List.range dd.types).map fun k => " a" ++ toString k)
  "data " ++ D ++ ps ++ " = Mk" ++ D ++ " " ++ argS true dd.field ++ "\n\n" ++
    "un" ++ D ++ " : " ++ tyV true true (dd.self d) ++ " -> " ++ tyV true false dd.field ++ "\n" ++
    "un" ++ D ++ " (Mk" ++ D ++ " x1) = x1\n"

def declS (N : Names) : Decl → String
  | .fn name fd => sigS name fd ++ "\n" ++ bodyS N 0 1 name fd.body ++ "\n"
  | .data d dd => dataS d dd
  | .iface k I =>
    "interface K" ++ toString k ++ " a0 where\n  m" ++ toString k ++ " : " ++ tyS false I.ty ++ "\n"
  | .impl k head fd =>
    "impl K" ++ toString k ++ " " ++ tyS true head ++ " where\n" ++
      bodyS N 2 1 ("m" ++ toString k) fd.body ++ "\n"
  | .given name k fd =>
    let inner := match fd.body with
      | .lam _ b => b
      | b => b
    name ++ " : K" ++ toString k ++ " a0 => " ++ tyS false fd.res ++ "\n" ++
      bodyS { N with method := some ("m" ++ toString k) } 0 2 name inner ++ "\n"

/-- The program as a source file. -/
def programS (N : Names) (ds : List Decl) : String :=
  prelude ++ "\n" ++ "\n".intercalate (ds.map (declS N))

end EffectCore.Surface
