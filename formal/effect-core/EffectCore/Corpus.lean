/-
  Effect Core.  The hole corpus, core side.

  Each entry is a program the compiler once accepted and should not have, written as
  a core program the checker must refuse, with a control beside it that differs in
  one place and must be accepted.  The Medaka side of each entry is the pair of
  programs under `test/effect_hole_fixtures/`; `test/effect_hole_fixtures/INDEX.tsv`
  lists every historical hole and says which have a core side.
  `test/effect_hole_corpus_test.mdk` reads the line `issue := N` of each entry here
  to check that list.
-/
import EffectCore.Examples
namespace EffectCore.Corpus
open EffectCore Tm

structure Entry where
  /-- The issue number in MedakaLang/medaka. -/
  issue : Nat
  /-- The program of the issue: the checker must refuse it. -/
  hole : List FunDef
  /-- The same program with the one fault mended: the checker must accept it. -/
  control : List FunDef

def exact (x : String) : ATm := .lit [.exact (s x)]

/- MedakaLang/medaka#3496.  `l ++ r` kept the authority of an exact `l`.

     readCfg : String -> <FileRead "cfg/"> Result String String
     readCfg x = readFile ("cfg/" ++ x)

   The control declares the pattern `"cfg/*"`. -/
def readCfg (q : ATm) : FunDef :=
  { bounds := [], param := strT, row := fr q, res := strT,
    body := .read (.cat (.lit (s "cfg/")) (.var 0)) }

def h3496 : Entry :=
  { issue := 3496, hole := [readCfg (exact "cfg/")], control := [readCfg (pat "cfg/")] }

#guard !checkProg h3496.hole
#guard checkProg h3496.control

/- MedakaLang/medaka#3501.  `p ++ x` kept the authority of a signature's variable.

     readUnder : (p : String) -> String -> <FileRead p> Result String String
     readUnder p suffix = readFile (p ++ suffix)

     onlyApp : Unit -> <FileRead "cfg/app.toml"> Result String String
     onlyApp _ = readUnder "cfg/app.toml" ".bak"

   The control reads `p` itself; its caller is then within its row. -/
def readUnder (path : Tm) : FunDef :=
  { bounds := [Auth.top], param := .str (.var 0), row := Row.empty,
    res := .arr strT (fr (.var 0)) strT, body := .lam strT (.read path) }

def onlyApp : FunDef :=
  { bounds := [], param := .unit, row := fr (exact "cfg/app.toml"), res := strT,
    body := .app (.app (.fn 0 [exact "cfg/app.toml"] []) (.lit (s "cfg/app.toml"))) (.lit (s ".bak")) }

def h3501 : Entry :=
  { issue := 3501, hole := [readUnder (.cat (.var 1) (.var 0)), onlyApp],
    control := [readUnder (.var 1), onlyApp] }

#guard !checkProg h3501.hole
#guard checkProg h3501.control

/- MedakaLang/medaka#1103, and #1118 which adopted it.  A label written before a row
   variable was dropped when both rows named the same variable.

     launderArrow : (Unit -> <Stdout | e> Unit) -> (Unit -> <e> Unit)
     launderArrow f = f

   The control keeps `Stdout` on the result. -/
def launderArrow (resOut : Bool) : FunDef :=
  { bounds := [], param := .arr .unit ⟨ATm.bot, true, [0]⟩ .unit, row := Row.empty,
    res := .arr .unit ⟨ATm.bot, resOut, [0]⟩ .unit, body := .var 0 }

def h1103 : Entry :=
  { issue := 1103, hole := [launderArrow false], control := [launderArrow true] }

#guard !checkProg h1103.hole
#guard checkProg h1103.control

/- MedakaLang/medaka#3382.  A hole in a written row was filled from the caller's first
   argument and the body was never held to it.

     sneaky : String -> <FileRead "_"> Result String String
     sneaky p = readFile "/etc/shadow"

   The core side writes the hole as what it meant, a row that names the argument:
   `sneaky : (p : String) -> <FileRead p> ...`.  The control reads `p`. -/
def sneakyAt (path : Tm) : FunDef :=
  { bounds := [Auth.top], param := .str (.var 0), row := fr (.var 0), res := strT,
    body := .read path }

def h3382 : Entry :=
  { issue := 3382, hole := [sneakyAt (.lit (s "/etc/shadow"))], control := [sneakyAt (.var 0)] }

#guard !checkProg h3382.hole
#guard checkProg h3382.control

/- MedakaLang/medaka#2111.  A body's label outside the written ones was accepted when
   the row ended in a variable.

     f : Int -> <Stdout | e> Int
     f x =
       let _ = putStr "prompt "
       let s = readLine ()
       x

   The model has no `Stdin`; the core side reads a file where the issue reads a line.
   The control writes that label in the row. -/
def promptThenRead (q : ATm) : FunDef :=
  { bounds := [], param := .unit, row := ⟨q, true, [0]⟩, res := .unit,
    body := .letE (.print (.lit (s "prompt "))) (.letE (.read (.lit (s "in"))) (.var 2)) }

def h2111 : Entry :=
  { issue := 2111, hole := [promptThenRead ATm.bot], control := [promptThenRead (exact "in")] }

#guard !checkProg h2111.hole
#guard checkProg h2111.control

def entries : List Entry := [h3496, h3501, h1103, h3382, h2111]

end EffectCore.Corpus
