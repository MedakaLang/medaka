/-
  Effect Core.  A core program written as Medaka source.

  `FileRead` of the model is a user label of the `Prefix` domain, `Store`, so that a
  pattern is a text here as it is there; the model's `read` is the function `load`
  and its `print` is `say`.  A function of the model with an authority variable is
  one whose parameter is a binder, `(x0 : String)`, and its row variable is `e0`.
  Annotations the surface does not write (a lambda's parameter type, what a use of
  a function instantiates its variables with) are dropped: the compiler infers them.
-/
import EffectCore.Soundness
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

def atomic : Tm → Bool
  | .var _ | .unit | .lit _ | .fn .. => true
  | _ => false

mutual
/-- On one line, with no parentheses of its own unless it is a lambda. -/
partial def bare (d : Nat) : Tm → String
  | .var i => var d i
  | .unit => "()"
  | .lit t => quote t
  | .fn f _ _ _ => "f" ++ toString f
  | .cat a b => inl d a ++ " ++ " ++ inl d b
  | .lam _ b => "(x" ++ toString d ++ " => " ++ bare (d + 1) b ++ ")"
  | .app f a => spine d f ++ " " ++ inl d a
  | .letE a b => "(x" ++ toString d ++ " => " ++ bare (d + 1) b ++ ") " ++ inl d a
  | .ite c a b => "if " ++ inl d c ++ " == \"\" then " ++ bare d a ++ " else " ++ bare d b
  | .read a => "load " ++ inl d a
  | .print a => "say " ++ inl d a

/-- On one line, as an operand. -/
partial def inl (d : Nat) (t : Tm) : String :=
  match t with
  | .lam .. => bare d t
  | _ => if atomic t then bare d t else "(" ++ bare d t ++ ")"

/-- The function side of an application. -/
partial def spine (d : Nat) : Tm → String
  | .app f a => spine d f ++ " " ++ inl d a
  | t => inl d t
end

/-- Whether a body is written as a block: it binds, or a branch of it does. -/
def needsBlock : Tm → Bool
  | .letE .. => true
  | .ite _ a b => needsBlock a || needsBlock b
  | _ => false

def pad (n : Nat) : String := String.ofList (List.replicate n ' ')

mutual
/-- The lines of a block indented by `ind`. -/
partial def block (ind d : Nat) (t : Tm) : List String :=
  match t with
  | .letE a b => (pad ind ++ "let x" ++ toString d ++ " = " ++ rhs ind d a) :: block ind (d + 1) b
  | .ite c a b =>
    if needsBlock t then
      [pad ind ++ "if " ++ inl d c ++ " == \"\" then"] ++ block (ind + 2) d a ++
        [pad ind ++ "else"] ++ block (ind + 2) d b
    else [pad ind ++ rhs ind d t]
  | _ => [pad ind ++ rhs ind d t]

/-- An expression that starts on a line indented by `ind`.  A lambda that is the
    whole of it, or its last argument, may take a block as its body. -/
partial def rhs (ind d : Nat) (t : Tm) : String :=
  match t with
  | .lam _ b => if needsBlock b then lamBlock ind d b else bare d t
  | .app f (.lam _ b) => if needsBlock b then spine d f ++ " " ++ lamBlock ind d b else bare d t
  | _ => bare d t

partial def lamBlock (ind d : Nat) (b : Tm) : String :=
  "(x" ++ toString d ++ " =>\n" ++ "\n".intercalate (block (ind + 2) (d + 1) b) ++ ")"
end

def defS (name : String) (fd : FunDef) : String :=
  if needsBlock fd.body then name ++ " x0 =\n" ++ "\n".intercalate (block 2 1 fd.body)
  else name ++ " x0 = " ++ rhs 0 1 fd.body

def prelude : String :=
  "effect Store Prefix\n\n" ++
  "load : (path : String) -> <Store path> String\nload _ = \"\"\n\n" ++
  "say : String -> <Stdout> Unit\nsay _ = ()\n"

/-- The program as a source file, each function under its name.  A use of the
    function `i` is written `f<i>`, so the first names are those. -/
def programS (P : List (String × FunDef)) : String :=
  prelude ++ "\n" ++ "\n".intercalate (P.map fun (name, fd) => sigS name fd ++ "\n" ++ defS name fd ++ "\n")

end EffectCore.Surface
