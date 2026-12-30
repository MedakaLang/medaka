/-
  Effect Core.  A core program written as Medaka source.

  `FileRead` of the model is a user label of the `Prefix` domain, `Store`, so that a
  pattern is a text here as it is there; the model's `read` is the function `load`
  and its `print` is `say`.  A function of the model with an authority variable is
  one whose parameter is a binder, `(x0 : String)`, and its row variable is `e0`.
  An interface is `K<k>` with the method `m<k>`; a function with a context takes
  the method as its first parameter in the model and writes `K<k> a0 =>` here.
  Annotations the surface does not write (a lambda's parameter type, what a use of
  a function instantiates its variables with) are dropped: the compiler infers them.
-/
import EffectCore.Interfaces
namespace EffectCore.Surface
open EffectCore

def quote (t : Str) : String := "\"" ++ String.ofList t ++ "\""

/-- The members no other member covers, each once. -/
def prune (a : Auth) : Auth :=
  let d := a.eraseDups
  d.filter fun p => !d.any fun q => q != p && q.covers p

/-- What follows the label for one pattern: nothing for the whole domain. -/
def patS : Pat → String
  | .exact t => " " ++ quote t
  | .pre [] => ""
  | .pre t => " " ++ quote (t ++ ['*'])

def atoms (r : Row) : List String :=
  (prune r.fr.lits).map (fun p => "Store" ++ patS p) ++
    (if r.fr.vars.isEmpty then [] else ["Store x0"]) ++
    (if r.out then ["Stdout"] else [])

/-- A row with the space that follows it, or nothing for the empty row. -/
def rowS (r : Row) : String :=
  let body := ", ".intercalate (atoms r)
  if r.tail.isEmpty then (if body.isEmpty then "" else "<" ++ body ++ "> ")
  else if body.isEmpty then "<e0> "
  else "<" ++ body ++ " | e0> "

def strS (q : ATm) : String :=
  if !q.vars.isEmpty then "String @?"
  else match prune q.lits with
    | [.pre []] => "String"
    | [p] => "String @Store" ++ patS p
    | _ => "String @?"

def tyS (paren : Bool) : Ty → String
  | .unit => "Unit"
  | .str q => strS q
  | .arr a r b =>
    let t := tyS true a ++ " -> " ++ rowS r ++ tyS false b
    if paren then "(" ++ t ++ ")" else t
  | .tvar k => "a" ++ toString k

def sigS (name : String) (fd : FunDef) : String :=
  let p := match fd.param, fd.bounds with
    | .str (.var 0), [b] =>
      (match prune b with
       | [.pre []] => "(x0 : String)"
       | [p] => "(x0 : String @Store" ++ patS p ++ ")"
       | _ => "(x0 : String @?)")
    | t, _ => tyS true t
  name ++ " : " ++ p ++ " -> " ++ rowS fd.row ++ tyS false fd.res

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

def prelude : String :=
  "effect Store Prefix\n\n" ++
  "load : (path : String) -> <Store path> String\nload _ = \"\"\n\n" ++
  "say : String -> <Stdout> Unit\nsay _ = ()\n"

/-- What a program declares. -/
inductive Decl where
  | fn (name : String) (fd : FunDef)
  /-- The interface `k`. -/
  | iface (k : Nat) (I : Iface)
  /-- An impl of the interface `k` at a head, as the function it defines. -/
  | impl (k : Nat) (head : Ty) (fd : FunDef)
  /-- A function whose first parameter is the method of the interface `k`, and whose
      body is a lambda: the rest is what the source writes after the context. -/
  | given (name : String) (k : Nat) (fd : FunDef)

def declS (N : Names) : Decl → String
  | .fn name fd => sigS name fd ++ "\n" ++ bodyS N 0 1 name fd.body ++ "\n"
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
