/-
  Effect Core, the run-time file bound.  Programs through the checker and the run,
  with the frames in force at each request (innermost first).
-/
import EffectCore.Frames.Sound
namespace EffectCore.Frames
open EffectCore

def s (x : String) : Str := x.toList
def pat (x : String) : ATm := .lit [.pre (s x)]
def ex (x : String) : ATm := .lit [.exact (s x)]
def strT : Ty := .str ATm.top
def cbRow : Row := ⟨ATm.bot, false, [0]⟩
def cbTy : Ty := .arr .unit cbRow strT

def showAuth (a : Auth) : String :=
  "{" ++ ", ".intercalate (a.map fun
    | .exact t => String.ofList t
    | .pre t => String.ofList t ++ "*"
    | .dir t => String.ofList t ++ "/*"
    | .stem d t => String.ofList d ++ "/" ++ String.ofList t ++ "*"
    | .file t => String.ofList t) ++ "}"

def showEv : Ev → String
  | .read p fs => "read " ++ String.ofList p ++ " under " ++ toString (fs.map showAuth)
  | .print => "print"

/-- The row of a function term where it stands, for the annotation of a call of it. -/
def rowIn (S : List FunDef) (Γ : List Ty) (f : Tm) : Row :=
  match infer S [] Γ f with
  | some (.arr _ r _, _) => r
  | _ => Row.empty

def verdict (P : List FunDef) (main : Tm) : String :=
  if checkProg P then
    match infer P [] [] main with
    | some _ => "accepted; " ++ toString ((eval P 100 [] [] [] [] main).2.map showEv)
    | none => "main refused"
  else "a function is refused"

/-- `main = f (\_ => readFile "data/x")`, the row variable of `f` standing for that read. -/
def callWith (P : List FunDef) : Tm :=
  let f : Tm := .fn 0 [] [⟨ex "data/x", false, []⟩]
  .app (rowIn P [] f) none f (.lam .unit (.read (ex "data/x") none (.lit (s "data/x"))))

-- own : (Unit -> <e> String) -> <FileRead "cfg/*" | e> String
-- own cb = readFile "cfg/a.txt"; cb ()
def ownF (readOwn cbOwn : Option ATm) : FunDef :=
  { bounds := [], param := cbTy, row := ⟨pat "cfg/", false, [0]⟩, res := strT,
    body := .letE (.read (ex "cfg/a.txt") readOwn (.lit (s "cfg/a.txt")))
      (.app cbRow cbOwn (.var 1) .unit) }

-- accepted: the read carries the function's written "cfg/*"; the callback's read does not
#eval verdict [ownF (some (pat "cfg/")) none] (callWith [ownF (some (pat "cfg/")) none])
-- accepted: no owner frame (what the run looked like before the function's own calls were held)
#eval verdict [ownF none none] (callWith [ownF none none])
-- refused: the owner's elements put on the call of the callback
#eval verdict [ownF none (some (pat "cfg/"))] (callWith [ownF none (some (pat "cfg/"))])
-- refused: an owner the read does not lie within
#eval verdict [ownF (some (pat "data/")) none] (callWith [ownF (some (pat "data/")) none])

-- steps : (Unit -> <e> String) -> <FileRead "cfg/*" | e> String
-- steps cb = (\_ => readFile "cfg/b.txt"; cb ()) ()
-- The read is written in a lambda that also runs the callback.
def stepsLam (readOwn : Option ATm) : Tm :=
  .lam .unit (.letE (.read (ex "cfg/b.txt") readOwn (.lit (s "cfg/b.txt")))
    (.app cbRow none (.var 2) .unit))

def stepsF (readOwn : Option ATm) : FunDef :=
  { bounds := [], param := cbTy, row := ⟨pat "cfg/", false, [0]⟩, res := strT,
    body := .app (rowIn [] [cbTy] (stepsLam readOwn)) none (stepsLam readOwn) .unit }

-- accepted without the owner: no frame but the read's own element holds it to "cfg/*"
#eval verdict [stepsF none] (callWith [stepsF none])
-- accepted with the owner written on the read inside the lambda: the same theorem covers it
#eval verdict [stepsF (some (pat "cfg/"))] (callWith [stepsF (some (pat "cfg/"))])

#print axioms program_sound
#print axioms call_frames_in_force

end EffectCore.Frames
