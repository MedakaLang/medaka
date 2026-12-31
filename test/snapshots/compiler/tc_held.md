# META
source_lines=159
stages=DESUGAR,MARK
# SOURCE
-- tc_held: what inference holds until a type is known or a scope closes: field reads,
-- literals and joins that wait for their type, file-bound candidates, and the effects and
-- escapes of an open scope.  Data only: `tc_deferred`, `tc_joins` and
-- `tc_effects` settle them.
--
-- Closure rule: this module imports no other `tc_*` module.

import frontend.ast.{BinderId(..), Arm(..), Expr(..), Loc(..), Pat(..)}
import types.repr.{Mono(..), Tyvar(..)}
import support.ordmap.{OrdMap, omEmpty}
import types.effect_rows.{Atom(..), EffRow(..), Effvar(..)}
import types.effect_authority.{Authvar(..)}
import types.effect_domain.{PathRefusal(..)}
import types.evidence.{ScopeId(..)}

-- A list with its length and what stands on it, for a channel that is read in windows: a
-- reader takes a mark (`wMark`) and later the entries pushed since (`wWindow`).  Only
-- `wPush`, `wRest` and `wRestore` write the cells, so the length never drifts from the list.
--
-- [resting] are stretches of the channel whose settled entries `wLive` passes over, the
-- newest first and none overlapping another.
public export data Windowed a = Windowed {
  items : Ref (List a),
  n : Ref Int,
  resting : Ref (List (Resting a)),
}

-- The entries a channel gained between the marks [rsFrom] and [rsTo]: [rsLive] are those
-- a local boundary can still act on, and [rsOlder] is the channel below [rsFrom].  The
-- others rest while each variable of [rsOn] is free and at a level deeper than the
-- boundary that reads them.
public export data Resting a = Resting {
  rsFrom : Int,
  rsTo : Int,
  rsLive : List a,
  rsOlder : List a,
  rsOn : List (Ref Tyvar),
}

-- One concrete atom that unification absorbed into a shared tail.  The tail's cell is kept
-- and not its id: a later link can move the variable, and the boundary checks need what the
-- tail is when they ask.
public export data AbsorptionEvent = AbsorptionEvent {
  atom : Atom,  -- the concrete atom absorbed into a shared tail
  cell : Ref Effvar,  -- resolve the absorbing tail live at query time
  loc : Option Loc,  -- the enclosing construct's span at the unify, for the diagnostic seam (None-safe)
}

-- The construct that demands a value join's alternatives agree.
public export data JoinContext =
  | JoinIf
  | JoinElselessIf
  | JoinList
  | JoinCons
  | JoinArray
  | JoinMatch
  | JoinArgument
  | JoinClause
  | JoinAppend

-- One binder awaiting the drain: its id, source name, type cell, for a
-- function binder the declared parameter count its return type is read after,
-- and whether the binder's function has a declared type signature.
public export data PendingBinder =
  PendingBinder BinderId String Mono (Option Int) Bool

-- The places of the literals of one type variable, joined in constant time as
-- variables are.
public export data LitLocs = LitAt Loc | LitJoin LitLocs LitLocs

-- A field read `r.f`, or a record update `{ r | f = v }`, held for the type of
-- `r`: the receiver's type, the types its resolution unifies through (a read's
-- result variable; an update's assigned values), whether it is a `.value`
-- read, and the action that resolves it against the receiver as it then is.
-- A `.value` read has an answer for a receiver that never gets a type, the
-- `Ref` read; anything else held is then ambiguous.
public export data HeldFieldRead =
  HeldFieldRead Mono (List Mono) Bool (Unit -> Unit)

-- The members of a module's closed groups that hold a variable no scheme quantifies.
-- `lmMonos` holds their types, newest first.  `lmIds` holds the ids of their variables
-- that no scheme quantifies and no error explains, and `lmCells` the variables
-- themselves, as `liveMemberIds` last read them: a variable bound since is still in
-- both, and what it was bound to is in neither.
public export data LiveMembers = LiveMembers {
  lmMonos : List Mono,
  lmCells : List (Ref Tyvar),
  lmIds : OrdMap Unit,
}

export
noLiveMembers : LiveMembers
noLiveMembers = LiveMembers { lmMonos = [], lmCells = [], lmIds = omEmpty }

-- One place a text authority still open was read as a whole path or program
-- label: the binding, the order, where, and whether the binding has a written
-- type, None until the scope the reading is in closes.  A place kept where
-- two qualifiers were equated is a reading once [wrAwaited] has taken its
-- domain's top (`readConfirmed`).  [wrWhy] is None for those; a text no
-- pattern holds where a path is compared, passed where a pattern is taken,
-- is kept the same way with the reason.
public export data WholeLabelRead = WholeLabelRead {
  wrFn : String,
  wrOrder : String,
  -- the label the variable's binder names, where it names one
  wrLabel : String,
  wrWhy : Option PathRefusal,
  wrLoc : Option Loc,
  wrDeclared : Option Bool,
  wrAwaited : Option (Ref Authvar),
}

-- One finding of the escape walk: the member, where it is reported, the
-- report, and the atoms its body performs beyond its signature's row.
public export data PendingEscape = PendingEscape {
  peMember : String,
  peLoc : Option Loc,
  peMessage : String,
  peExtras : List Atom,
}

-- What the match checks judge: the arms a match writes, or the pattern of a `let` or a
-- lambda parameter, whose warning has no match to add an arm to.  Two kinds of subject,
-- not a success and a failure, so `Result` would misname both.
-- lint-disable-next-line rule-clone-type
public export data CheckedArms = MatchArms (List Arm) | BinderPat Pat

-- An expression whose file bound waits for a row to be settled, with the scope
-- it was met in.  [FunctionInSlot] is a function-valued expression, the type it is
-- used at and its own; [CalledAtRow] is a callee, the row of the arrow it
-- is applied at, and whether the call is made while a top-level value is forced
-- (`dcForcing`); [FunctionBody] is the body of a function of so many parameters and
-- the function's type; [ForcedBody] is the body of a top-level value and
-- the row forcing it performs; [InstanceOf] is a name, its scheme's body and the
-- type it is used at; [ComposedOf] is a composition, its two functions' types and
-- its own.  [PackedFlow] is no expression's bound but a type flowing from [Mono] to
-- [Mono], upper first, that may change the bound of a function inside a container.
public export data FileBoundCandidate =
  | FunctionInSlot Expr Mono Mono ScopeId
  | InstanceOf Expr Mono Mono ScopeId
  | ComposedOf Expr (List Mono) Mono ScopeId
  | CalledAtRow Expr EffRow ScopeId Bool
  | FunctionBody Expr Int Mono ScopeId
  | ForcedBody Expr EffRow ScopeId
  | PackedFlow (Option Loc) Mono Mono

-- A call made inside a function's body: the callee, the row of the arrow it is
-- applied at, the scope the call was met in, and the body.
public export data OwnCall = OwnCall Expr EffRow ScopeId Expr

-- One open effect scope: the file-value channel as it stood at the open, and
-- the length of each obligation channel then and of the goals held for a written context,
-- so the close reads the goals the scope recorded.
public export data OpenEffectScope = OpenEffectScope {
  oesFlows : (List (Option Loc, Mono, Mono), Int),
  oesImplObls : Int,
  oesObls : Int,
  oesHeld : Int,
}
# DESUGAR
(DUse false (UseGroup ("frontend" "ast") ((mem "BinderId" true) (mem "Arm" true) (mem "Expr" true) (mem "Loc" true) (mem "Pat" true))))
(DUse false (UseGroup ("types" "repr") ((mem "Mono" true) (mem "Tyvar" true))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false))))
(DUse false (UseGroup ("types" "effect_rows") ((mem "Atom" true) (mem "EffRow" true) (mem "Effvar" true))))
(DUse false (UseGroup ("types" "effect_authority") ((mem "Authvar" true))))
(DUse false (UseGroup ("types" "effect_domain") ((mem "PathRefusal" true))))
(DUse false (UseGroup ("types" "evidence") ((mem "ScopeId" true))))
(DData Public "Windowed" ("a") ((variant "Windowed" (ConNamed (field "items" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyVar "a")))) (field "n" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "resting" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyApp (TyCon "Resting") (TyVar "a")))))))) ())
(DData Public "Resting" ("a") ((variant "Resting" (ConNamed (field "rsFrom" (TyCon "Int")) (field "rsTo" (TyCon "Int")) (field "rsLive" (TyApp (TyCon "List") (TyVar "a"))) (field "rsOlder" (TyApp (TyCon "List") (TyVar "a"))) (field "rsOn" (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Tyvar"))))))) ())
(DData Public "AbsorptionEvent" () ((variant "AbsorptionEvent" (ConNamed (field "atom" (TyCon "Atom")) (field "cell" (TyApp (TyCon "Ref") (TyCon "Effvar"))) (field "loc" (TyApp (TyCon "Option") (TyCon "Loc")))))) ())
(DData Public "JoinContext" () ((variant "JoinIf" (ConPos)) (variant "JoinElselessIf" (ConPos)) (variant "JoinList" (ConPos)) (variant "JoinCons" (ConPos)) (variant "JoinArray" (ConPos)) (variant "JoinMatch" (ConPos)) (variant "JoinArgument" (ConPos)) (variant "JoinClause" (ConPos)) (variant "JoinAppend" (ConPos))) ())
(DData Public "PendingBinder" () ((variant "PendingBinder" (ConPos (TyCon "BinderId") (TyCon "String") (TyCon "Mono") (TyApp (TyCon "Option") (TyCon "Int")) (TyCon "Bool")))) ())
(DData Public "LitLocs" () ((variant "LitAt" (ConPos (TyCon "Loc"))) (variant "LitJoin" (ConPos (TyCon "LitLocs") (TyCon "LitLocs")))) ())
(DData Public "HeldFieldRead" () ((variant "HeldFieldRead" (ConPos (TyCon "Mono") (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool") (TyFun (TyCon "Unit") (TyCon "Unit"))))) ())
(DData Public "LiveMembers" () ((variant "LiveMembers" (ConNamed (field "lmMonos" (TyApp (TyCon "List") (TyCon "Mono"))) (field "lmCells" (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Tyvar")))) (field "lmIds" (TyApp (TyCon "OrdMap") (TyCon "Unit")))))) ())
(DTypeSig true "noLiveMembers" (TyCon "LiveMembers"))
(DFunDef false "noLiveMembers" () (ERecordCreate "LiveMembers" ((fa "lmMonos" (EListLit)) (fa "lmCells" (EListLit)) (fa "lmIds" (EVar "omEmpty")))))
(DData Public "WholeLabelRead" () ((variant "WholeLabelRead" (ConNamed (field "wrFn" (TyCon "String")) (field "wrOrder" (TyCon "String")) (field "wrLabel" (TyCon "String")) (field "wrWhy" (TyApp (TyCon "Option") (TyCon "PathRefusal"))) (field "wrLoc" (TyApp (TyCon "Option") (TyCon "Loc"))) (field "wrDeclared" (TyApp (TyCon "Option") (TyCon "Bool"))) (field "wrAwaited" (TyApp (TyCon "Option") (TyApp (TyCon "Ref") (TyCon "Authvar"))))))) ())
(DData Public "PendingEscape" () ((variant "PendingEscape" (ConNamed (field "peMember" (TyCon "String")) (field "peLoc" (TyApp (TyCon "Option") (TyCon "Loc"))) (field "peMessage" (TyCon "String")) (field "peExtras" (TyApp (TyCon "List") (TyCon "Atom")))))) ())
(DData Public "CheckedArms" () ((variant "MatchArms" (ConPos (TyApp (TyCon "List") (TyCon "Arm")))) (variant "BinderPat" (ConPos (TyCon "Pat")))) ())
(DData Public "FileBoundCandidate" () ((variant "FunctionInSlot" (ConPos (TyCon "Expr") (TyCon "Mono") (TyCon "Mono") (TyCon "ScopeId"))) (variant "InstanceOf" (ConPos (TyCon "Expr") (TyCon "Mono") (TyCon "Mono") (TyCon "ScopeId"))) (variant "ComposedOf" (ConPos (TyCon "Expr") (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Mono") (TyCon "ScopeId"))) (variant "CalledAtRow" (ConPos (TyCon "Expr") (TyCon "EffRow") (TyCon "ScopeId") (TyCon "Bool"))) (variant "FunctionBody" (ConPos (TyCon "Expr") (TyCon "Int") (TyCon "Mono") (TyCon "ScopeId"))) (variant "ForcedBody" (ConPos (TyCon "Expr") (TyCon "EffRow") (TyCon "ScopeId"))) (variant "PackedFlow" (ConPos (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Mono") (TyCon "Mono")))) ())
(DData Public "OwnCall" () ((variant "OwnCall" (ConPos (TyCon "Expr") (TyCon "EffRow") (TyCon "ScopeId") (TyCon "Expr")))) ())
(DData Public "OpenEffectScope" () ((variant "OpenEffectScope" (ConNamed (field "oesFlows" (TyTuple (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Mono") (TyCon "Mono"))) (TyCon "Int"))) (field "oesImplObls" (TyCon "Int")) (field "oesObls" (TyCon "Int")) (field "oesHeld" (TyCon "Int"))))) ())
# MARK
(DUse false (UseGroup ("frontend" "ast") ((mem "BinderId" true) (mem "Arm" true) (mem "Expr" true) (mem "Loc" true) (mem "Pat" true))))
(DUse false (UseGroup ("types" "repr") ((mem "Mono" true) (mem "Tyvar" true))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false))))
(DUse false (UseGroup ("types" "effect_rows") ((mem "Atom" true) (mem "EffRow" true) (mem "Effvar" true))))
(DUse false (UseGroup ("types" "effect_authority") ((mem "Authvar" true))))
(DUse false (UseGroup ("types" "effect_domain") ((mem "PathRefusal" true))))
(DUse false (UseGroup ("types" "evidence") ((mem "ScopeId" true))))
(DData Public "Windowed" ("a") ((variant "Windowed" (ConNamed (field "items" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyVar "a")))) (field "n" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "resting" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyApp (TyCon "Resting") (TyVar "a")))))))) ())
(DData Public "Resting" ("a") ((variant "Resting" (ConNamed (field "rsFrom" (TyCon "Int")) (field "rsTo" (TyCon "Int")) (field "rsLive" (TyApp (TyCon "List") (TyVar "a"))) (field "rsOlder" (TyApp (TyCon "List") (TyVar "a"))) (field "rsOn" (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Tyvar"))))))) ())
(DData Public "AbsorptionEvent" () ((variant "AbsorptionEvent" (ConNamed (field "atom" (TyCon "Atom")) (field "cell" (TyApp (TyCon "Ref") (TyCon "Effvar"))) (field "loc" (TyApp (TyCon "Option") (TyCon "Loc")))))) ())
(DData Public "JoinContext" () ((variant "JoinIf" (ConPos)) (variant "JoinElselessIf" (ConPos)) (variant "JoinList" (ConPos)) (variant "JoinCons" (ConPos)) (variant "JoinArray" (ConPos)) (variant "JoinMatch" (ConPos)) (variant "JoinArgument" (ConPos)) (variant "JoinClause" (ConPos)) (variant "JoinAppend" (ConPos))) ())
(DData Public "PendingBinder" () ((variant "PendingBinder" (ConPos (TyCon "BinderId") (TyCon "String") (TyCon "Mono") (TyApp (TyCon "Option") (TyCon "Int")) (TyCon "Bool")))) ())
(DData Public "LitLocs" () ((variant "LitAt" (ConPos (TyCon "Loc"))) (variant "LitJoin" (ConPos (TyCon "LitLocs") (TyCon "LitLocs")))) ())
(DData Public "HeldFieldRead" () ((variant "HeldFieldRead" (ConPos (TyCon "Mono") (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool") (TyFun (TyCon "Unit") (TyCon "Unit"))))) ())
(DData Public "LiveMembers" () ((variant "LiveMembers" (ConNamed (field "lmMonos" (TyApp (TyCon "List") (TyCon "Mono"))) (field "lmCells" (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Tyvar")))) (field "lmIds" (TyApp (TyCon "OrdMap") (TyCon "Unit")))))) ())
(DTypeSig true "noLiveMembers" (TyCon "LiveMembers"))
(DFunDef false "noLiveMembers" () (ERecordCreate "LiveMembers" ((fa "lmMonos" (EListLit)) (fa "lmCells" (EListLit)) (fa "lmIds" (EVar "omEmpty")))))
(DData Public "WholeLabelRead" () ((variant "WholeLabelRead" (ConNamed (field "wrFn" (TyCon "String")) (field "wrOrder" (TyCon "String")) (field "wrLabel" (TyCon "String")) (field "wrWhy" (TyApp (TyCon "Option") (TyCon "PathRefusal"))) (field "wrLoc" (TyApp (TyCon "Option") (TyCon "Loc"))) (field "wrDeclared" (TyApp (TyCon "Option") (TyCon "Bool"))) (field "wrAwaited" (TyApp (TyCon "Option") (TyApp (TyCon "Ref") (TyCon "Authvar"))))))) ())
(DData Public "PendingEscape" () ((variant "PendingEscape" (ConNamed (field "peMember" (TyCon "String")) (field "peLoc" (TyApp (TyCon "Option") (TyCon "Loc"))) (field "peMessage" (TyCon "String")) (field "peExtras" (TyApp (TyCon "List") (TyCon "Atom")))))) ())
(DData Public "CheckedArms" () ((variant "MatchArms" (ConPos (TyApp (TyCon "List") (TyCon "Arm")))) (variant "BinderPat" (ConPos (TyCon "Pat")))) ())
(DData Public "FileBoundCandidate" () ((variant "FunctionInSlot" (ConPos (TyCon "Expr") (TyCon "Mono") (TyCon "Mono") (TyCon "ScopeId"))) (variant "InstanceOf" (ConPos (TyCon "Expr") (TyCon "Mono") (TyCon "Mono") (TyCon "ScopeId"))) (variant "ComposedOf" (ConPos (TyCon "Expr") (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Mono") (TyCon "ScopeId"))) (variant "CalledAtRow" (ConPos (TyCon "Expr") (TyCon "EffRow") (TyCon "ScopeId") (TyCon "Bool"))) (variant "FunctionBody" (ConPos (TyCon "Expr") (TyCon "Int") (TyCon "Mono") (TyCon "ScopeId"))) (variant "ForcedBody" (ConPos (TyCon "Expr") (TyCon "EffRow") (TyCon "ScopeId"))) (variant "PackedFlow" (ConPos (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Mono") (TyCon "Mono")))) ())
(DData Public "OwnCall" () ((variant "OwnCall" (ConPos (TyCon "Expr") (TyCon "EffRow") (TyCon "ScopeId") (TyCon "Expr")))) ())
(DData Public "OpenEffectScope" () ((variant "OpenEffectScope" (ConNamed (field "oesFlows" (TyTuple (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Mono") (TyCon "Mono"))) (TyCon "Int"))) (field "oesImplObls" (TyCon "Int")) (field "oesObls" (TyCon "Int")) (field "oesHeld" (TyCon "Int"))))) ())
