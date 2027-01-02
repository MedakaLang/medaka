/-
  Effect Core.  Programs through the checker and the run.
-/
import EffectCore.Soundness
namespace EffectCore
open Tm

def s (x : String) : Str := x.toList
def pat (x : String) : ATm := .lit [.pre (s x)]
def fr (q : ATm) : Row := ⟨q, false, []⟩
def out : Row := ⟨ATm.bot, true, []⟩
def strT : Ty := .str ATm.top

def showEv : Ev → String
  | .read p => "read " ++ String.ofList p
  | .print => "print"

def showATm : ATm → String
  | .lit a => "{" ++ ", ".intercalate (a.map fun
      | .exact t => "\"" ++ String.ofList t ++ "\""
      | .pre t => "\"" ++ String.ofList t ++ "*\""
      | .dir t => "\"" ++ String.ofList t ++ "/*\""
      | .stem d t => "\"" ++ String.ofList d ++ "/" ++ String.ofList t ++ "*\""
      | .file t => "\"" ++ String.ofList t ++ "\"") ++ "}"
  | .var k => "κ" ++ toString k
  | .join a b => showATm a ++ " ⊔ " ++ showATm b

def showRow (r : Row) : String :=
  "<FileRead " ++ showATm r.fr ++ (if r.out then ", Stdout" else "") ++
    (if r.tail.isEmpty then "" else " | " ++ toString r.tail) ++ ">"

def verdict (P : List FunDef) (main : Tm) : String :=
  if checkProg P then
    match infer P [] [] main with
    | some (_, r) => "accepted, row " ++ showRow r ++ ", trace " ++ toString ((eval P 100 [] main).2.map showEv)
    | none => "main refused"
  else "a function is refused"

-- 0: rd : (a : String @FileRead "cfg/*") -> <FileRead a> String
def rd : FunDef :=
  { bounds := [([.pre (s "cfg/")] : Auth)], param := .str (.var 0), row := fr (.var 0), res := strT,
    body := .read (.var 0) }

-- 1: under : String -> <FileRead "cfg/*"> String ;  under n = rd ("cfg/" ++ n)
def under : FunDef :=
  { bounds := [], param := strT, row := fr (pat "cfg/"), res := strT,
    body := .app (.fn 0 [pat "cfg/"] [] []) (.cat (.lit (s "cfg/")) (.var 0)) }

-- 2: twice : (Unit -> <e> Unit) -> <e> Unit
def twice : FunDef :=
  { bounds := [], param := .arr .unit ⟨ATm.bot, false, [0]⟩ .unit, row := ⟨ATm.bot, false, [0]⟩,
    res := .unit, body := .letE (.app (.var 0) .unit) (.app (.var 1) .unit) }

-- 3: own : (Unit -> <e> String) -> <FileRead "cfg/*" | e> String ;  own cb = readFile "cfg/a.txt"; cb ()
def own : FunDef :=
  { bounds := [], param := .arr .unit ⟨ATm.bot, false, [0]⟩ strT, row := ⟨pat "cfg/", false, [0]⟩,
    res := strT, body := .letE (.read (.lit (s "cfg/a.txt"))) (.app (.var 1) .unit) }

def good : List FunDef := [rd, under, twice, own]

-- accepted: under "app.toml"
#eval verdict good (.app (.fn 1 [] [] []) (.lit (s "app.toml")))
-- accepted: twice (\_ => println "hi"), the row variable standing for <Stdout>
#eval verdict good (.app (.fn 2 [] [out] []) (.lam .unit (.print (.lit (s "hi")))))
-- accepted: own (\_ => readFile "data/x"), the row variable standing for <FileRead "data/x">
#eval verdict good (.app (.fn 3 [] [fr (.lit [.exact (s "data/x")])] []) (.lam .unit (.read (.lit (s "data/x")))))

-- refused: rd used at the whole domain (its bound is "cfg/*")
#eval verdict good (.app (.fn 0 [ATm.top] [] []) (.lit (s "/etc/passwd")))
-- refused: rd used at "cfg/*" with a text outside it
#eval verdict good (.app (.fn 0 [pat "cfg/"] [] []) (.lit (s "/etc/passwd")))
-- refused: a callback that reads, passed where the row variable was written as <Stdout>
#eval verdict good (.app (.fn 2 [] [out] []) (.lam .unit (.read (.lit (s "secret")))))

-- refused function: a text appended to a binder's value, read under the binder's authority
--   ext : (a : String @FileRead "cfg/*") -> <FileRead a> String ;  ext a = rd (a ++ "/../x")
def ext : FunDef :=
  { bounds := [([.pre (s "cfg/")] : Auth)], param := .str (.var 0), row := fr (.var 0), res := strT,
    body := .app (.fn 0 [.var 0] [] []) (.cat (.var 0) (.lit (s "/../x"))) }
#eval verdict [rd, ext] .unit

-- A binder over patterns: what it stands for keeps a text that begins with `/`.
--   beneath : (root : String @FileRead*) -> <FileRead root> String ;  beneath root = readFile (root ++ "/x")
def beneath (suffix : String) : FunDef :=
  { bounds := [{ auth := Auth.top, range := .paths }], param := .str (.var 0), row := fr (.var 0), res := strT,
    body := .read (.cat (.var 0) (.lit (s suffix))) }
def dirD : ATm := .lit [.dir (s "d")]
-- accepted: used at the pattern `d/*`, which the exact path "d" closes to
#eval verdict [beneath "/x"] (.app (.fn 0 [dirD] [] []) (.lit (s "d")))
-- main refused: used at the exact path itself, which is no pattern
#eval verdict [beneath "/x"] (.app (.fn 0 [.lit [.file (s "d")]] [] []) (.lit (s "d")))
-- refused functions: a suffix that lengthens the last name, and one that climbs out
#eval (verdict [beneath "x"] .unit, verdict [beneath "/../x"] .unit)

-- refused function: a body with an effect of its own under a row that is only the callback's
--   each : (Unit -> <e> Unit) -> <e> Unit ;  each f = println "x"; f ()
def each : FunDef :=
  { bounds := [], param := .arr .unit ⟨ATm.bot, false, [0]⟩ .unit, row := ⟨ATm.bot, false, [0]⟩,
    res := .unit, body := .letE (.print (.lit (s "x"))) (.app (.var 1) .unit) }
#eval verdict [each] .unit

-- refused function: an effectful function returned at a type whose arrow is pure
--   hide : Unit -> <> (Unit -> <> String) ;  hide () = \_ => readFile "secret"
def hide : FunDef :=
  { bounds := [], param := .unit, row := Row.empty, res := .arr .unit Row.empty strT,
    body := .lam .unit (.read (.lit (s "secret"))) }
#eval verdict [hide] .unit


-- refused function (the shape of MedakaLang/medaka#3382): the body reads another path
-- than the one its binder stands for
--   sneaky : (a : String @FileRead "*") -> <FileRead a> String ;  sneaky a = readFile "/etc/shadow"
def sneaky : FunDef :=
  { bounds := [Auth.top], param := .str (.var 0), row := fr (.var 0), res := strT,
    body := .read (.lit (s "/etc/shadow")) }
#eval verdict [sneaky] .unit

-- refused step (the shape of MedakaLang/medaka#1121): a function that takes a pure callback,
-- used where one that takes a printing callback is expected
def takesPure : Ty := .arr (.arr .unit Row.empty .unit) Row.empty .unit
def takesLoud : Ty := .arr (.arr .unit out .unit) Row.empty .unit
#eval (Ty.sub [] takesPure takesLoud, Ty.sub [] takesLoud takesPure)

-- An `if` between two functions whose text parameters do not compare takes a text
-- both parameters admit (`Ty.meet`), and no other.
--   pick : String -> String ;  pick c = (if c == "" then keepA else keepB) t
def cfgOrA : ATm := .lit [.exact (s "a"), .pre (s "cfg/")]
def cfgOrB : ATm := .lit [.pre (s "cfg/"), .exact (s "b")]
def pick (t : String) : FunDef :=
  { bounds := [], param := strT, row := Row.empty, res := strT,
    body := .app (.ite (.var 0) (.lam (.str cfgOrA) (.var 0)) (.lam (.str cfgOrB) (.var 0)))
      (.lit (s t)) }
#eval show IO Unit from do
  unless checkProg [pick "cfg/x"] do
    throw (IO.userError "a text both parameters admit is refused")
  if checkProg [pick "a"] then
    throw (IO.userError "a text one parameter alone admits is accepted")

-- An `if` between two functions that take callbacks of different effects takes a
-- callback within both their rows, which here is one with no effect.
--   pickCb : (Unit -> <e0> Unit) -> Unit
--   pickCb f = (if "" == "" then takesE else takesLoud) cb
def pickCb (r : Row) : FunDef :=
  { bounds := [], param := .arr .unit ⟨ATm.bot, false, [0]⟩ .unit, row := ⟨ATm.bot, true, [0]⟩, res := .unit,
    body := .app (.ite (.lit []) (.lam (.arr .unit ⟨ATm.bot, false, [0]⟩ .unit) (.app (.var 0) .unit))
        (.lam (.arr .unit out .unit) (.app (.var 0) .unit)))
      (.lam .unit (if r.out then .print (.lit []) else .unit)) }
#eval show IO Unit from do
  unless checkProg [pickCb Row.empty] do
    throw (IO.userError "a callback within the rows of both parameters is refused")
  if checkProg [pickCb out] then
    throw (IO.userError "a callback within the row of one parameter alone is accepted")

#print axioms program_sound_closed

end EffectCore
