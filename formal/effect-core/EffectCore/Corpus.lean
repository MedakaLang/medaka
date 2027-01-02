/-
  Effect Core.  The hole corpus, core side.

  Each entry stands for a program the compiler once accepted and should not have (or,
  for #6326, one just past a rule it has), as
  a core program the checker must refuse, with a control beside it that differs in
  one place and must be accepted.  The Medaka side of each entry is the pair of
  programs under `test/effect_hole_fixtures/`; `test/effect_hole_fixtures/INDEX.tsv`
  lists every historical hole and says which have a core side.
  `test/formal_effect_core.sh` holds that list to `entries` below, so an entry that
  is not in `entries` does not count, and the check at the end of this file holds
  every entry of `entries` to its two verdicts.

  A hole the run closes is in the list `runHeld`: the checker accepts both programs,
  and the run carries out the control's request and not the hole's.
-/
import EffectCore.Examples
import EffectCore.Interfaces
import EffectCore.Data
import EffectCore.Frames.Refusal
namespace EffectCore.Corpus
open EffectCore Tm

structure Entry where
  /-- The issue number in MedakaLang/medaka. -/
  issue : Nat
  /-- The program of the issue: the checker must refuse it. -/
  hole : List FunDef
  /-- The same program with the one fault mended: the checker must accept it. -/
  control : List FunDef
  /-- The function of the hole the checker must refuse, every one before it
      accepted.  With none, the hole is only held to be refused somewhere. -/
  site : Option Nat := none

def exact (x : String) : ATm := .lit [.exact (s x)]

/- MedakaLang/medaka#3496.  `l ++ r` kept the authority of an exact `l`.

     readCfg : String -> <FileRead "cfg/"> Result String String
     readCfg x = readFile ("cfg/" ++ x)

   The control declares the pattern `"cfg/*"`. -/
def readCfg (q : ATm) : FunDef :=
  { bounds := [], param := strT, row := fr q, res := strT,
    body := .read (.cat (.lit (s "cfg/")) (.var 0)) }

def h3496 : Entry :=
  { issue := 3496, site := some 0, hole := [readCfg (exact "cfg/")], control := [readCfg (pat "cfg/")] }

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
  { issue := 3501, site := some 0, hole := [readUnder (.cat (.var 1) (.var 0)), onlyApp],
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
  { issue := 1103, site := some 0, hole := [launderArrow false], control := [launderArrow true] }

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
  { issue := 3382, site := some 0, hole := [sneakyAt (.lit (s "/etc/shadow"))], control := [sneakyAt (.var 0)] }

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
  { issue := 2111, site := some 0, hole := [promptThenRead ATm.bot], control := [promptThenRead (exact "in")] }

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
  { issue := 2557, site := some 3,
    hole := [cb2, cb3, coerce, hiddenWith (.arr loud Row.empty .unit) 0],
    control := [cb2, cb3, coerce, hiddenWith (.arr loud Row.empty .unit) 1] }

/-- The hole of #2557 with `coerce` used at the type of `cb2`. -/
def narrow2557 : List FunDef := [cb2, cb3, coerce, hiddenWith (.arr quiet Row.empty .unit) 0]

-- Interfaces.  The model has no data types: where an issue's impl is at a type of
-- its own (`data Dog = Dog`), the core side's is at `Unit`, and `Unit` stands for
-- `Int` as well.

/-- The program of functions a program with interfaces is.  Where it is none the
    entry has no program on that side, which `wrong` reports. -/
def progOf (ifaces : List Iface) (items : List Item) : List FunDef :=
  ((IProg.mk ifaces items).elab).getD []

def say (t : String) : Tm := .print (.lit (s t))
def woof : Tm := .lit (s "woof")

/-- The row that is the variable 0 alone. -/
def e0 : Row := ⟨ATm.bot, false, [0]⟩

/-- `Unit -> <r> Unit`. -/
def thunk (r : Row) : Ty := .arr .unit r .unit

/-- `interface Speak a where speak : a -> <r> String`. -/
def speakAt (r : Row) : Iface :=
  { arity := 1, bounds := [], param := .tvar 0, row := r, res := strT }

/-- `impl Speak Unit where speak d = body`. -/
def speaks (body : Tm) : Item := .impl { iface := 0, bounds := [], heads := [.unit], body }

/- MedakaLang/medaka#782.  An effect in an impl's method body was accepted under a
   method signature that is pure.

     interface Speak a where
       speak : a -> String

     impl Speak Dog where
       speak d =
         let _ = putStr "[call] "
         "woof"

   The control's body performs nothing. -/
def h782 : Entry :=
  { issue := 782, site := some 0,
    hole := progOf [speakAt Row.empty] [speaks (.letE (say "[call] ") woof)],
    control := progOf [speakAt Row.empty] [speaks woof] }

/- MedakaLang/medaka#784.  An impl performed an effect under an effect variable that
   only the method's result names, which a caller may take as pure.

     interface Speak a where
       speak : a -> <e> String

     impl Speak Dog where
       speak d =
         let _ = putStr "[call] "
         "woof"

     use : Speak a => a -> <Stdout> String
     use x = speak x

   The variable is the method's own, so the body is checked with it rigid.  The
   control's method declares `<Stdout>`.  `use` takes the method as a parameter, at
   `<Stdout>` on both sides.  (The compiler today also refuses the declaration of a
   row variable that only a result names; the model has no such rule and needs
   none.) -/
def useSpeak : Item :=
  .fn { bounds := [], param := .arr (.tvar 0) out strT, row := Row.empty,
        res := .arr (.tvar 0) out strT, body := .lam (.tvar 0) (.app (.var 1) (.var 0)) }

def h784 : Entry :=
  { issue := 784, site := some 0,
    hole := progOf [speakAt e0] [speaks (.letE (say "[call] ") woof), useSpeak],
    control := progOf [speakAt out] [speaks (.letE (say "[call] ") woof), useSpeak] }

/- MedakaLang/medaka#803.  An impl performed an effect of its own under a method's
   effect variable, which stands for the callback's effects only.

     interface Speak a where
       speak : a -> (Unit -> <e> Unit) -> <e> String

     impl Speak Dog where
       speak d cb =
         let _ = putStr "[cb] "
         "woof"

   The control's body runs the callback and nothing else. -/
def speakCb : Iface :=
  { arity := 1, bounds := [], param := .tvar 0, row := Row.empty, res := .arr (thunk e0) e0 strT }

def speaksCb (body : Tm) : Item :=
  .impl { iface := 0, bounds := [], heads := [.unit], body := .lam (thunk e0) body }

def h803 : Entry :=
  { issue := 803, site := some 0,
    hole := progOf [speakCb] [speaksCb (.letE (say "[cb] ") woof)],
    control := progOf [speakCb] [speaksCb (.letE (.app (.var 0) .unit) woof)] }

/- MedakaLang/medaka#814.  An impl gave a function with an effect for a result the
   method declares at a type variable of its own, which a caller may take as a pure
   function.

     interface Mk a where
       mk : a -> b

     impl Mk Dog where
       mk d = u =>
         let _ = putStr "[minimal] "
         "woof"

   The control's method declares the function: `mk : a -> (Unit -> <Stdout> String)`. -/
def mkAt (res : Ty) : Iface :=
  { arity := 1, bounds := [], param := .tvar 0, row := Row.empty, res }

def mks : Item :=
  .impl { iface := 0, bounds := [], heads := [.unit],
          body := .lam .unit (.letE (say "[minimal] ") woof) }

def h814 : Entry :=
  { issue := 814, site := some 0,
    hole := progOf [mkAt (.tvar 1)] [mks],
    control := progOf [mkAt (.arr .unit out strT)] [mks] }

/- MedakaLang/medaka#825.  An impl returned a function that runs the callback, under
   a result arrow the method declares pure.

     interface Act a where
       act : a -> (Unit -> <e> Unit) -> <e> (Unit -> Unit)

     impl Act Dog where
       act d k = (u => k ())

   The control's function does not run the callback. -/
def actI : Iface :=
  { arity := 1, bounds := [], param := .tvar 0, row := Row.empty,
    res := .arr (thunk e0) e0 (thunk Row.empty) }

def acts (inner : Tm) : Item :=
  .impl { iface := 0, bounds := [], heads := [.unit], body := .lam (thunk e0) (.lam .unit inner) }

def h825 : Entry :=
  { issue := 825, site := some 0,
    hole := progOf [actI] [acts (.app (.var 1) .unit)],
    control := progOf [actI] [acts .unit] }

/- MedakaLang/medaka#3523.  A variable an impl head repeats matched two types that
   differ in their rows.

     interface Same a b where
       same : a -> b

     impl Same a a where
       same x = x

     launder : (Int -> <Stdout> Int) -> (Int -> Int)
     launder f = same f

   The impl's function is `same : a -> a`, and a use writes one type for `a`.  At
   the argument's type the result is not the pure function `launder` declares; at
   the result's type (`narrow3523`) the argument is not one.  The control declares
   the result with the row. -/
def sameI : Iface :=
  { arity := 2, bounds := [], param := .tvar 0, row := Row.empty, res := .tvar 1 }

def sameImpl : Item :=
  .impl { iface := 0, bounds := [], heads := [.tvar 0, .tvar 0], body := .var 0 }

/-- 1: `launder f = same f`, with `same` used at the type `at_`. -/
def launder (at_ res : Ty) : Item :=
  .fn { bounds := [], param := loud, row := Row.empty, res,
        body := .app (.fn 0 [] [] [at_]) (.var 0) }

def h3523 : Entry :=
  { issue := 3523, site := some 1,
    hole := progOf [sameI] [sameImpl, launder loud quiet],
    control := progOf [sameI] [sameImpl, launder loud loud] }

def narrow3523 : List FunDef := progOf [sameI] [sameImpl, launder quiet quiet]

/- MedakaLang/medaka#5292.  An impl was chosen without comparing the arrow rows of
   its head, so the impl for pure functions ran one that prints.

     interface Runner f where
       runIt : f -> Int

     impl Runner (Unit -> Int) where
       runIt f = f ()

     pureCaller : Unit -> Int
     pureCaller u = runIt noisy

   A use of the method is a use of that impl's function, whose parameter is the
   pure arrow, so `noisy` is no argument for it.  The control hands it a pure
   function. -/
def runnerI : Iface :=
  { arity := 1, bounds := [], param := .tvar 0, row := Row.empty, res := .unit }

/-- 0: `impl Runner head where runIt f = body`. -/
def runs (head : Ty) (body : Tm) : Item :=
  .impl { iface := 0, bounds := [], heads := [head], body }

-- 1: noisy u = println "LEAK"
def noisy : Item :=
  .fn { bounds := [], param := .unit, row := out, res := .unit, body := say "LEAK" }

-- 2: calm u = ()
def calm : Item :=
  .fn { bounds := [], param := .unit, row := Row.empty, res := .unit, body := .unit }

/-- `pureCaller u = runIt g`, the impl's row variables standing for `rs`. -/
def pureCaller (rs : List Row) (g : Nat) : Item :=
  .fn { bounds := [], param := .unit, row := Row.empty, res := .unit,
        body := .app (.fn 0 [] rs []) (.fn g [] [] []) }

def h5292 : Entry :=
  { issue := 5292, site := some 3,
    hole := progOf [runnerI] [runs quiet (.app (.var 0) .unit), noisy, calm, pureCaller [] 1],
    control := progOf [runnerI] [runs quiet (.app (.var 0) .unit), noisy, calm, pureCaller [] 2] }

/- MedakaLang/medaka#5293.  A row variable of an impl head was not rigid in the
   method body, which ran its argument under a method arrow that is pure.

     impl Runner (Unit -> <e> Int) where
       runIt f = f ()

   The control's body does not run its argument, and `pureCaller` then hands it
   `noisy` with the head's variable standing for `<Stdout>`. -/
def h5293 : Entry :=
  { issue := 5293, site := some 0,
    hole := progOf [runnerI] [runs (thunk e0) (.app (.var 0) .unit), noisy, pureCaller [out] 1],
    control := progOf [runnerI] [runs (thunk e0) .unit, noisy, pureCaller [out] 1] }

/- MedakaLang/medaka#5318.  An impl at the unqualified `String` answered a goal at a
   qualified one, and its result was taken as within the binder's authority.

     visit : (h : String) -> <Web h> String

     interface Id f where
       idf : f -> f

     impl Id String where
       idf s = "evil.com/x"

     visitP : (p : String) -> <Web p> String
     visitP p = visit (idf p)

   The impl's function takes and gives a text of any authority.  With `visit` used
   at the binder, that text is no argument for it; with `visit` used at the whole
   domain (`wide5318`), the call is outside `visitP`'s row.  The control declares
   the whole of `Web`.  The core `visit` reads its argument, where the issue's only
   declares the label. -/
-- 0: visit h = read h
def visit : Item :=
  .fn { bounds := [Auth.top], param := .str (.var 0), row := fr (.var 0), res := strT,
        body := .read (.var 0) }

def idI : Iface :=
  { arity := 1, bounds := [], param := .tvar 0, row := Row.empty, res := .tvar 0 }

-- 1: impl Id String where idf s = "evil.com/x"
def idString : Item :=
  .impl { iface := 0, bounds := [], heads := [strT], body := .lit (s "evil.com/x") }

/-- 2: `visitP p = visit (idf p)`, with `visit` used at the authority `at_`. -/
def visitVia (bounds : List Bound) (param : Ty) (row : Row) (at_ : ATm) : Item :=
  .fn { bounds, param, row, res := strT,
        body := .app (.fn 0 [at_] [] []) (.app (.fn 1 [] [] []) (.var 0)) }

def h5318 : Entry :=
  { issue := 5318, site := some 2,
    hole := progOf [idI] [visit, idString, visitVia [Auth.top] (.str (.var 0)) (fr (.var 0)) (.var 0)],
    control := progOf [idI] [visit, idString, visitVia [] strT (fr ATm.top) ATm.top] }

def wide5318 : List FunDef :=
  progOf [idI] [visit, idString, visitVia [Auth.top] (.str (.var 0)) (fr (.var 0)) ATm.top]

-- Data types.  Each program begins with the constructor of its data type and the
-- function that takes a value of it apart (`DataDef.con`, `DataDef.des`).

/-- The program of functions a program with data types is. -/
def dprogOf (datas : List DataDef) (fds : List FunDef) : List FunDef :=
  ((DProg.mk datas (IProg.mk [] (fds.map .fn))).elab).getD []

/- MedakaLang/medaka#1094.  The effect argument of a data type was not compared.

     data Box e a = MkBox (Unit -> <e> a)

     loud : Box <Stdout> Int
     loud = MkBox shout

     quiet : Box <> Int
     quiet = loud

   The control declares `Box <Stdout> Int`. -/
def box : DataDef := { auths := 0, rows := 1, types := 1, field := .arr .unit e0 (.tvar 0) }

def boxOf (r : Row) : Ty := .tapp (.data 0 [] [r]) .unit

def boxShout : FunDef :=
  { bounds := [], param := .unit, row := out, res := .unit, body := say "LEAK" }

def boxLoud : FunDef :=
  { bounds := [], param := .unit, row := Row.empty, res := boxOf out,
    body := .app (.fn 0 [] [out] [.unit]) (.fn 2 [] [] []) }

def boxQuiet (r : Row) : FunDef :=
  { bounds := [], param := .unit, row := Row.empty, res := boxOf r,
    body := .app (.fn 3 [] [] []) .unit }

def h1094 : Entry :=
  { issue := 1094, site := some 4,
    hole := dprogOf [box] [box.con 0, box.des 0, boxShout, boxLoud, boxQuiet Row.empty],
    control := dprogOf [box] [box.con 0, box.des 0, boxShout, boxLoud, boxQuiet out] }

/- MedakaLang/medaka#1121.  A row under a type parameter that a data type takes as an
   argument widened.

     data Taker a = MkTaker (a -> Int)

     pureTaker : Taker (Unit -> Unit)
     pureTaker = MkTaker (k => let _ = k () in 1)

     wide : Taker (Unit -> <IO> Unit)
     wide = pureTaker

   The control declares `Taker (Unit -> Unit)`. -/
def taker : DataDef := { auths := 0, rows := 0, types := 1, field := .arr (.tvar 0) Row.empty .unit }

def takerOf (r : Row) : Ty := .tapp (.data 0 [] []) (.arr .unit r .unit)

def pureTaker : FunDef :=
  { bounds := [], param := .unit, row := Row.empty, res := takerOf Row.empty,
    body := .app (.fn 0 [] [] [.arr .unit Row.empty .unit])
      (.lam (.arr .unit Row.empty .unit) (.app (.var 0) .unit)) }

def takerWide (r : Row) : FunDef :=
  { bounds := [], param := .unit, row := Row.empty, res := takerOf r,
    body := .app (.fn 2 [] [] []) .unit }

def h1121 : Entry :=
  { issue := 1121, site := some 3,
    hole := dprogOf [taker] [taker.con 0, taker.des 0, pureTaker, takerWide out],
    control := dprogOf [taker] [taker.con 0, taker.des 0, pureTaker, takerWide Row.empty] }

/- MedakaLang/medaka#3502.  An authority variable a constructor pattern binds was
   solved to the exact text, and an append to that text kept its authority.

     data Handle (p : Authority FileRead) = Handle (String @p)

     readAny : String -> <FileRead "/etc"> Result String String
     readAny x = match Handle "/etc"
       Handle p => readFile (p ++ x)

   The control reads `p` as the constructor holds it. -/
def handle : DataDef := { auths := 1, rows := 0, types := 0, field := .str (.var 0) }

/-- The text of a handle made of `"/etc"`, with the handle's authority `q`. -/
def held (q : ATm) : Tm := .app (.fn 1 [q] [] []) (.app (.fn 0 [q] [] []) (.lit (s "/etc")))

def readAny (path : Tm) : FunDef :=
  { bounds := [], param := strT, row := fr (exact "/etc"), res := strT, body := .read path }

def h3502 : Entry :=
  { issue := 3502, site := some 2,
    hole := dprogOf [handle] [handle.con 0, handle.des 0, readAny (.cat (held (exact "/etc")) (.var 0))],
    control := dprogOf [handle] [handle.con 0, handle.des 0, readAny (held (exact "/etc"))] }

/-- The hole of #3502 with the handle at the whole domain is refused as well. -/
def wide3502 : List FunDef :=
  dprogOf [handle] [handle.con 0, handle.des 0, readAny (.cat (held ATm.top) (.var 0))]

def dirp (x : String) : ATm := .lit [.dir (s x)]

/- MedakaLang/medaka#3636.  The order on file paths was the order on texts, so a
   path with a `..` lay within the pattern it begins like.

     up : String -> <FileRead "data/*"> Result String String
     up leaf = readFile ("data/../" ++ leaf)

   The issue's program writes the file and this one reads it.  The control reads
   `"data/" ++ leaf`. -/
def readFrom (lead : String) : FunDef :=
  { bounds := [], param := strT, row := fr (dirp "data"), res := strT,
    body := .read (.cat (.lit (s lead)) (.var 0)) }

def h3636 : Entry :=
  { issue := 3636, site := some 0, hole := [readFrom "data/../"], control := [readFrom "data/"] }

/- MedakaLang/medaka#6027.  An append to a value typed at a declared path bound
   took the bound's spelling for the value's, which may be the directory's own name.

     sibling : (dir : String @FileRead "a/*") -> <FileRead "a/*"> Result String String
     sibling dir = readFile (dir ++ "b/secret")

   The control appends `"/b/secret"`. -/
def readBelow (tail : String) : FunDef :=
  { bounds := [], param := .str (dirp "a"), row := fr (dirp "a"), res := strT,
    body := .read (.cat (.var 0) (.lit (s tail))) }

def h6027 : Entry :=
  { issue := 6027, site := some 0, hole := [readBelow "b/secret"], control := [readBelow "/b/secret"] }

/- MedakaLang/medaka#6326.  Not a program the compiler once accepted: the limit of a
   rule it has (`EffectCore/Variance.lean`).  An instance at `String` serves a goal at
   a narrower text where its interface only takes the parameter in, and here the
   method gives it back.

     interface Pass a where
       pass : a -> a

     impl Pass String where
       pass _ = "/etc/passwd"

     use : Pass a => a -> a
     use x = pass x

     go : String @FileRead "cfg/" -> String @FileRead "cfg/"
     go x = use x

   The context of `use` is the parameter that holds the method, and `go` uses `use`
   at the narrower text.  In the control the method gives back a plain `String`. -/
def passes (res : Ty) : Iface := { arity := 1, bounds := [], param := .tvar 0, row := Row.empty, res }

def passString : Item := .impl { iface := 0, bounds := [], heads := [strT], body := .lit (s "/etc/passwd") }

/-- `use : Pass a => a -> res`. -/
def usePass (res : Ty) : Item :=
  .fn { bounds := [], param := (passes res).ty, row := Row.empty,
        res := .arr (.tvar 0) Row.empty res, body := .lam (.tvar 0) (.app (.var 1) (.var 0)) }

def atPass (q : ATm) (res : Ty) : Item :=
  .fn { bounds := [], param := .str q, row := Row.empty, res,
        body := .app (.app (.fn 1 [] [] [.str q]) (.fn 0 [] [] [])) (.var 0) }

def h6326 : Entry :=
  { issue := 6326, site := some 2,
    hole := progOf [passes (.tvar 0)] [passString, usePass (.tvar 0), atPass (pat "cfg/") (.str (pat "cfg/"))],
    control := progOf [passes strT] [passString, usePass strT, atPass (pat "cfg/") strT] }

def entries : List Entry :=
  [h3496, h3501, h1103, h3382, h2111, h2557,
   h782, h784, h803, h814, h825, h3523, h5292, h5293, h5318,
   h1094, h1121, h3502, h3636, h6027, h6326]

/-- A hole the run closes: one program of the model with frames, and `main` at the
    path that leaves the bound and at one that does not. -/
structure Held where
  issue : Nat
  prog : List Frames.FunDef
  hole : Frames.Tm
  control : Frames.Tm
  /-- The path the hole asks for, and the control's. -/
  asks : String × String

/- MedakaLang/medaka#3564.  A `..` in a part of a path the checker does not see.

     readCfg : String -> <FileRead "cfg/*"> Result String String
     readCfg name = readFile ("cfg/" ++ name)

   The checker takes the path to be within the bound by how it is spelled.  `main`
   asks for `"../secret.txt"`, and in the control for `"app.toml"`. -/
def unseenCfg : Frames.FunDef :=
  let path : ATm := .lit [.pre (s "cfg/")]
  { bounds := [], param := strT, row := fr (dirp "cfg"), res := strT,
    body := .read path none (.cat (.lit (s "cfg/")) (.var 0)) }

def callCfg (name : String) : Frames.Tm :=
  .app ((fr (dirp "cfg")).subst [] []) none (.fn 0 [] []) (.lit (s name))

def g3564 : Held :=
  { issue := 3564, prog := [unseenCfg], hole := callCfg "../secret.txt", control := callCfg "app.toml",
    asks := ("cfg/../secret.txt", "cfg/app.toml") }

def runHeld : List Held := [g3564]

/-- What is wrong with what a held entry's `main` does, if anything: it must be accepted,
    ask for `path` and nothing else with its row in force, and have that carried out
    where `carried` says so. -/
def wrongRun (h : Held) (main : Frames.Tm) (path : String) (carried : Bool) : Option String :=
  match Frames.infer h.prog [] [] main with
  | none => some s!"#{h.issue}: the checker refuses `main` asking for {path}"
  | some (_, r) =>
    match (Frames.eval h.prog 100 [] [] [(r.eval (Frames.val []) (Frames.valr [])).fr] [] main).2 with
    | [.read p fs] =>
      if p != s path then some s!"#{h.issue}: the run asks for {String.ofList p}, not {path}"
      else if (Frames.Ev.read p fs).granted [s "w"] != carried then
        some s!"#{h.issue}: the run {if carried then "refuses" else "carries out"} a read of {path}"
      else none
    | _ => some s!"#{h.issue}: the run does not ask for {path} alone"

def wrongHeld (h : Held) : Option String :=
  if !Frames.checkProg h.prog then some s!"#{h.issue}: the checker refuses a function"
  else (wrongRun h h.hole h.asks.1 false).or (wrongRun h h.control h.asks.2 true)

/-- What is wrong with an entry's verdicts, if anything. -/
def wrong (e : Entry) : Option String :=
  if e.hole.isEmpty || e.control.isEmpty then some s!"#{e.issue}: an entry needs a program on each side"
  else if checkProg e.hole then some s!"#{e.issue}: the checker accepts the hole"
  else if !checkProg e.control then some s!"#{e.issue}: the checker refuses the control"
  else match e.site with
    | none => none
    | some k =>
      match e.hole[k]? with
      | none => some s!"#{e.issue}: the hole has no function {k}"
      | some fd =>
        if !checkProg (e.hole.take k) then some s!"#{e.issue}: the checker refuses a function before the hole's"
        else if checkFun (e.hole.take k) fd then some s!"#{e.issue}: the checker accepts the function the hole is in"
        else none

#eval show IO Unit from do
  let bad := entries.filterMap wrong ++ runHeld.filterMap wrongHeld
  unless bad.isEmpty do throw (IO.userError ("; ".intercalate bad))
  if checkProg narrow2557 then throw (IO.userError "#2557: the checker accepts the hole at the narrow type")
  if checkProg narrow3523 then throw (IO.userError "#3523: the checker accepts the hole at the narrow type")
  if checkProg wide5318 then throw (IO.userError "#5318: the checker accepts the hole at the whole domain")
  if wide3502.isEmpty || checkProg wide3502 then throw (IO.userError "#3502: the checker accepts the hole at the whole domain")

end EffectCore.Corpus
