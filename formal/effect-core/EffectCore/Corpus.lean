/-
  Effect Core.  The hole corpus, core side.

  Each entry stands for a program the compiler once accepted and should not have, as
  a core program the checker must refuse, with a control beside it that differs in
  one place and must be accepted.  The Medaka side of each entry is the pair of
  programs under `test/effect_hole_fixtures/`; `test/effect_hole_fixtures/INDEX.tsv`
  lists every historical hole and says which have a core side.
  `test/formal_effect_core.sh` holds that list to `entries` below, so an entry that
  is not in `entries` does not count, and the check at the end of this file holds
  every entry of `entries` to its two verdicts.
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
    body := .app (.app (.fn 0 [exact "cfg/app.toml"] [] []) (.lit (s "cfg/app.toml"))) (.lit (s ".bak")) }

def h3501 : Entry :=
  { issue := 3501, hole := [readUnder (.cat (.var 1) (.var 0)), onlyApp],
    control := [readUnder (.var 1), onlyApp] }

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

/- MedakaLang/medaka#3382.  A hole in a written row was filled from the caller's first
   argument and the body was never held to it.

     sneaky : String -> <FileRead "_"> Result String String
     sneaky p = readFile "/etc/shadow"

   The parser now refuses the `"_"` hole, so both sides write the row as what the hole
   meant, one that names the argument: `sneaky : (p : String) -> <FileRead p> ...`.
   The control reads `p`.  The named form came with the fix, so this entry guards
   the rule that replaced the hole: the fill itself can no longer be written. -/
def sneakyAt (path : Tm) : FunDef :=
  { bounds := [Auth.top], param := .str (.var 0), row := fr (.var 0), res := strT,
    body := .read path }

def h3382 : Entry :=
  { issue := 3382, hole := [sneakyAt (.lit (s "/etc/shadow"))], control := [sneakyAt (.var 0)] }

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

/- MedakaLang/medaka#2557.  Two closed rows that differ were unified through a generic
   function.

     cb2 : (Unit -> <> Unit) -> Int          cb2 f = let _ = f () in 0
     cb3 : (Unit -> <Stdout> Unit) -> Int    cb3 g = 1
     coerce : a -> a -> a                    coerce x y = y
     hidden : (Unit -> <Stdout> Unit) -> Int
     hidden = coerce cb3 cb2

   `hidden` hands a callback that prints to `cb2`, which runs it as pure.  The model
   has no `Int`; the core side returns `Unit`.  A use of `coerce` writes the type its
   variable stands for.  At the type of `cb3`, `cb2` is no argument: a function that
   takes a pure callback is not one that takes any callback.  At the type of `cb2`
   the use checks, and its result does not take the callback `hidden` is given.  The
   hole is the first; `narrow2557` is the second.  The control passes `cb3` twice. -/
def loud : Ty := .arr .unit out .unit
def quiet : Ty := .arr .unit Row.empty .unit

-- 0: cb2 f = f ()
def cb2 : FunDef :=
  { bounds := [], param := quiet, row := Row.empty, res := .unit, body := .app (.var 0) .unit }

-- 1: cb3 g = ()
def cb3 : FunDef :=
  { bounds := [], param := loud, row := Row.empty, res := .unit, body := .unit }

-- 2: coerce x = (y => y)
def coerce : FunDef :=
  { bounds := [], param := .tvar 0, row := Row.empty, res := .arr (.tvar 0) Row.empty (.tvar 0),
    body := .lam (.tvar 0) (.var 0) }

/-- 3: `hidden h = coerce cb3 <second> h`, with `coerce` used at the type `at`. -/
def hiddenWith (at_ : Ty) (second : Nat) : FunDef :=
  { bounds := [], param := loud, row := Row.empty, res := .unit,
    body := .app (.app (.app (.fn 2 [] [] [at_]) (.fn 1 [] [] [])) (.fn second [] [] [])) (.var 0) }

def h2557 : Entry :=
  { issue := 2557,
    hole := [cb2, cb3, coerce, hiddenWith (.arr loud Row.empty .unit) 0],
    control := [cb2, cb3, coerce, hiddenWith (.arr loud Row.empty .unit) 1] }

/-- The hole of #2557 with `coerce` used at the type of `cb2`. -/
def narrow2557 : List FunDef := [cb2, cb3, coerce, hiddenWith (.arr quiet Row.empty .unit) 0]

def entries : List Entry := [h3496, h3501, h1103, h3382, h2111, h2557]

/-- What is wrong with an entry's verdicts, if anything. -/
def wrong (e : Entry) : Option String :=
  if e.hole.isEmpty || e.control.isEmpty then some s!"#{e.issue}: an entry needs a program on each side"
  else if checkProg e.hole then some s!"#{e.issue}: the checker accepts the hole"
  else if !checkProg e.control then some s!"#{e.issue}: the checker refuses the control"
  else none

#eval show IO Unit from do
  let bad := entries.filterMap wrong
  unless bad.isEmpty do throw (IO.userError ("; ".intercalate bad))
  if checkProg narrow2557 then throw (IO.userError "#2557: the checker accepts the hole at the narrow type")

end EffectCore.Corpus
