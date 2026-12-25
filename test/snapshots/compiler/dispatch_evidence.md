# META
source_lines=175
stages=DESUGAR,MARK
# SOURCE
-- dispatch_evidence: what the typechecker decided at one interface dispatch, as data a tool
-- can render: the goal the site posed, and the evidence that answers it (an instance with the
-- evidence of its own premises, a given, a built-in operation, or the reason there is none).
-- Every type is rendered and every identity a name or a route word, so a value outlives the
-- drive that produced it.  `types.tc_dispatch_evidence` is the producer.
--
-- Spec: DICT section 2 (what a dictionary carries), section 3 (the rules a derivation is
-- built from), section 6 C1 (at most one most specific instance).
-- Closure rule: imports `frontend.ast` and the stdlib alone.

import frontend.ast.{ImplSource, Loc}
import string.{join}

-- An interface by its declaration: the module that declares it, absent for one the
-- compiler provides or an occurrence no declaration was resolved for.
public export data InterfaceId = InterfaceId {
  interfaceModule : Option String,
  interfaceName : String,
} deriving (Eq, Debug)

-- What the program wrote at a site.  One node may be several uses: a method call with a
-- method-level constraint is a `MethodUse` and a `MethodConstraint` per constraint.
public export data SiteUse =
  | MethodUse String
  -- the method an operator is sugar for: `eq` for both `==` and `/=`
  | OperatorUse String
  -- an arithmetic operator in a program whose prelude declares no `Num`
  | ArithmeticUse
  | LiteralUse
  -- a callee's constraint, by position in its dictionary parameters
  | CallConstraint String Int
  | MethodConstraint String Int
  deriving (Eq, Debug)

-- An interface applied to rendered types.  A type variable of the declaration around the
-- site has the name its signature or impl head writes.  Any other has a letter, the same in
-- every record of one declaration that it reaches through a given, and otherwise in one
-- site's record alone.  [goalArgs] is empty where the arguments could not be read off
-- the site.  [goalOpen]: some argument mentions a type variable.  [goalTypes] are the
-- types a module declares that the arguments name, each with that module: two modules
-- may declare a type of one name, and [goalArgs] writes the name alone.
public export data Goal = Goal {
  goalInterface : InterfaceId,
  goalArgs : List String,
  goalOpen : Bool,
  goalTypes : List (String, String),
} deriving (Eq, Debug)

-- A goal as a constraint is written: the interface, then its arguments.
export
goalText : Goal -> String
goalText goal = join " " (goal.goalInterface.interfaceName :: goal.goalArgs)

-- An impl as declared.  [implId] is its route word, the key every other table of the
-- compiler names it by.
public export data ImplFacts = ImplFacts {
  implId : String,
  implModule : String,
  implHead : String,
  implRequires : List String,
  implSource : ImplSource,
} deriving (Eq)

-- The impl a method body is written in: its head, and what wrote it.
public export data ImplHead = ImplHead {
  headInterface : InterfaceId,
  headText : String,
  headSource : ImplSource,
} deriving (Eq)

-- The scope a site or a given belongs to, innermost only.
public export data Owner =
  | InModule
  | InBinding String
  | InLocal String
  | InImplMethod ImplHead String
  | InDefaultBody InterfaceId String
  | InProp String
  | InTest String
  deriving (Eq)

-- A predicate in scope that the code inside [givenOwner] may assume.  [givenDeclared]: a
-- signature, an impl's `requires` clause or an interface states it; otherwise it was
-- inferred for a binding with no signature.  [givenPosition] is its place, from 0, among the
-- constraints of [givenOwner], an impl method's own before its impl's `requires`: the index
-- a `CallConstraint` of the owner has.  It is absent for the interface a default body
-- belongs to.
public export data GivenFacts = GivenFacts {
  givenOwner : Owner,
  givenPredicate : Goal,
  givenPosition : Option Int,
  givenDeclared : Bool,
} deriving (Eq)

public export data Evidence =
  | FromInstance InstanceFacts
  -- a dictionary its owner's caller supplies, then the superinterface taken at each step
  -- from the given's predicate to the goal
  | FromGiven GivenFacts (List InterfaceId)
  -- an operation of the target on this type head: no impl is called
  | BuiltIn String
  | NoEvidence NoEvidenceReason
  deriving (Eq)

-- An impl chosen for a goal.  [insCandidates] are the impls whose heads match the goal, the
-- chosen one among them, in declaration order: heads alone decide the choice.  It is
-- absent where the goal was met without comparing impls.  [insRequires] is the evidence
-- of the impl's `requires` clause and [insSupers] that of the interface's direct
-- superinterfaces, each in declaration order.  [insShown]: the evidence of one use has
-- shown this dictionary for this goal before, reading each `requires` before the
-- superinterfaces, and does not repeat its premises: both lists are empty.
public export data InstanceFacts = InstanceFacts {
  insImpl : ImplFacts,
  insCandidates : Option (List ImplFacts),
  insShown : Bool,
  insRequires : List Premise,
  insSupers : List Premise,
} deriving (Eq)

public export data Premise = Premise Goal Evidence deriving (Eq)

public export data NoEvidenceReason =
  -- no impl in scope matches the goal
  | NoInstance
  -- these impls match and none is the most specific, so none is chosen
  | AmbiguousInstances (List ImplFacts)
  -- the goal's interface is unknown: several declare the method's name and nothing decided
  -- between them, or an arithmetic operator has no `Num` to name
  | UndecidedInterface
  -- the typechecker recorded no answer, as it does for a goal its binding's caller owes
  -- and no dictionary carries
  | NoRoute
  -- the dictionary built here does not hold this premise, which says nothing about
  -- whether the premise is true
  | NotCarried
  -- the site has a route, and no instance or given the module sees is the one it names
  | Unexplained
  deriving (Eq)

-- Where the code that runs is written: in the chosen impl, or the interface's default.
public export data MethodBody = SuppliedBody | DefaultBody deriving (Eq, Debug)

-- The dispatches of one module of a check.  A module a check did not reach has none of
-- these; one that writes no dispatch has an empty one.
public export data ModuleDispatches = ModuleDispatches {
  mdModule : String,
  mdSites : List DispatchSite,
}

-- Where the source writes a use.
public export data SitePlace =
  -- the token that dispatches; for a derived impl's body, the interface's name in the
  -- `deriving` clause
  | AtToken Loc
  -- no token names the method: the source writes a notation for it (`x <- e`, `a[i]`, an
  -- interpolated string).  The span is that of an expression near the notation, not the
  -- notation's own.
  | InNotation (Option Loc)
  -- a recursive call inside a binding group, whose span is not recorded
  | Unplaced
  deriving (Eq)

-- One dispatch.  [dsNode] is the ordinal of the tree node in the drive that recorded it,
-- the key of that drive's published evidence.  [dsGoal] is absent where the occurrence's
-- interface was not decided.
public export data DispatchSite = DispatchSite {
  dsModule : String,
  dsNode : Int,
  dsPlace : SitePlace,
  dsOwner : Owner,
  dsUse : SiteUse,
  dsGoal : Option Goal,
  dsEvidence : Evidence,
  dsBody : Option MethodBody,
} deriving (Eq)
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "ImplSource" false) (mem "Loc" false))))
(DUse false (UseGroup ("string") ((mem "join" false))))
(DData Public "InterfaceId" () ((variant "InterfaceId" (ConNamed (field "interfaceModule" (TyApp (TyCon "Option") (TyCon "String"))) (field "interfaceName" (TyCon "String"))))) ())
(DImpl true "Eq" ((TyCon "InterfaceId")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "InterfaceId" ((rf "interfaceModule" (PVar "$der$a0")) (rf "interfaceName" (PVar "$der$a1"))) false) (PRec "InterfaceId" ((rf "interfaceModule" (PVar "$der$b0")) (rf "interfaceName" (PVar "$der$b1"))) false)) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))))))))
(DImpl true "Debug" ((TyCon "InterfaceId")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "InterfaceId" ((rf "interfaceModule" (PVar "$der$a0")) (rf "interfaceName" (PVar "$der$a1"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "InterfaceId {")) (ELit (LString " interfaceModule = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", interfaceName = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString " }"))))))))
(DData Public "SiteUse" () ((variant "MethodUse" (ConPos (TyCon "String"))) (variant "OperatorUse" (ConPos (TyCon "String"))) (variant "ArithmeticUse" (ConPos)) (variant "LiteralUse" (ConPos)) (variant "CallConstraint" (ConPos (TyCon "String") (TyCon "Int"))) (variant "MethodConstraint" (ConPos (TyCon "String") (TyCon "Int")))) ())
(DImpl true "Eq" ((TyCon "SiteUse")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "MethodUse" (PVar "$der$a0")) (PCon "MethodUse" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "OperatorUse" (PVar "$der$a0")) (PCon "OperatorUse" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "ArithmeticUse") (PCon "ArithmeticUse")) () (EVar "True")) (arm (PTuple (PCon "LiteralUse") (PCon "LiteralUse")) () (EVar "True")) (arm (PTuple (PCon "CallConstraint" (PVar "$der$a0") (PVar "$der$a1")) (PCon "CallConstraint" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple (PCon "MethodConstraint" (PVar "$der$a0") (PVar "$der$a1")) (PCon "MethodConstraint" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "SiteUse")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "MethodUse" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "MethodUse ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "OperatorUse" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "OperatorUse ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "ArithmeticUse") () (ELit (LString "ArithmeticUse"))) (arm (PCon "LiteralUse") () (ELit (LString "LiteralUse"))) (arm (PCon "CallConstraint" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "CallConstraint ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1"))))) (arm (PCon "MethodConstraint" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "MethodConstraint ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))))))))
(DData Public "Goal" () ((variant "Goal" (ConNamed (field "goalInterface" (TyCon "InterfaceId")) (field "goalArgs" (TyApp (TyCon "List") (TyCon "String"))) (field "goalOpen" (TyCon "Bool")) (field "goalTypes" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))) ())
(DImpl true "Eq" ((TyCon "Goal")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "Goal" ((rf "goalInterface" (PVar "$der$a0")) (rf "goalArgs" (PVar "$der$a1")) (rf "goalOpen" (PVar "$der$a2")) (rf "goalTypes" (PVar "$der$a3"))) false) (PRec "Goal" ((rf "goalInterface" (PVar "$der$b0")) (rf "goalArgs" (PVar "$der$b1")) (rf "goalOpen" (PVar "$der$b2")) (rf "goalTypes" (PVar "$der$b3"))) false)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))))))))
(DImpl true "Debug" ((TyCon "Goal")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "Goal" ((rf "goalInterface" (PVar "$der$a0")) (rf "goalArgs" (PVar "$der$a1")) (rf "goalOpen" (PVar "$der$a2")) (rf "goalTypes" (PVar "$der$a3"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Goal {")) (ELit (LString " goalInterface = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", goalArgs = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", goalOpen = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString ", goalTypes = "))) (EApp (EVar "$core.debug") (EVar "$der$a3"))) (ELit (LString " }"))))))))
(DTypeSig true "goalText" (TyFun (TyCon "Goal") (TyCon "String")))
(DFunDef false "goalText" ((PVar "goal")) (EApp (EApp (EVar "join") (ELit (LString " "))) (EBinOp "::" (EFieldAccess (EFieldAccess (EVar "goal") "goalInterface") "interfaceName") (EFieldAccess (EVar "goal") "goalArgs"))))
(DData Public "ImplFacts" () ((variant "ImplFacts" (ConNamed (field "implId" (TyCon "String")) (field "implModule" (TyCon "String")) (field "implHead" (TyCon "String")) (field "implRequires" (TyApp (TyCon "List") (TyCon "String"))) (field "implSource" (TyCon "ImplSource"))))) ())
(DImpl true "Eq" ((TyCon "ImplFacts")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "ImplFacts" ((rf "implId" (PVar "$der$a0")) (rf "implModule" (PVar "$der$a1")) (rf "implHead" (PVar "$der$a2")) (rf "implRequires" (PVar "$der$a3")) (rf "implSource" (PVar "$der$a4"))) false) (PRec "ImplFacts" ((rf "implId" (PVar "$der$b0")) (rf "implModule" (PVar "$der$b1")) (rf "implHead" (PVar "$der$b2")) (rf "implRequires" (PVar "$der$b3")) (rf "implSource" (PVar "$der$b4"))) false)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a4")) (EVar "$der$b4"))))))))
(DData Public "ImplHead" () ((variant "ImplHead" (ConNamed (field "headInterface" (TyCon "InterfaceId")) (field "headText" (TyCon "String")) (field "headSource" (TyCon "ImplSource"))))) ())
(DImpl true "Eq" ((TyCon "ImplHead")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "ImplHead" ((rf "headInterface" (PVar "$der$a0")) (rf "headText" (PVar "$der$a1")) (rf "headSource" (PVar "$der$a2"))) false) (PRec "ImplHead" ((rf "headInterface" (PVar "$der$b0")) (rf "headText" (PVar "$der$b1")) (rf "headSource" (PVar "$der$b2"))) false)) () (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))))))))
(DData Public "Owner" () ((variant "InModule" (ConPos)) (variant "InBinding" (ConPos (TyCon "String"))) (variant "InLocal" (ConPos (TyCon "String"))) (variant "InImplMethod" (ConPos (TyCon "ImplHead") (TyCon "String"))) (variant "InDefaultBody" (ConPos (TyCon "InterfaceId") (TyCon "String"))) (variant "InProp" (ConPos (TyCon "String"))) (variant "InTest" (ConPos (TyCon "String")))) ())
(DImpl true "Eq" ((TyCon "Owner")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "InModule") (PCon "InModule")) () (EVar "True")) (arm (PTuple (PCon "InBinding" (PVar "$der$a0")) (PCon "InBinding" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "InLocal" (PVar "$der$a0")) (PCon "InLocal" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "InImplMethod" (PVar "$der$a0") (PVar "$der$a1")) (PCon "InImplMethod" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple (PCon "InDefaultBody" (PVar "$der$a0") (PVar "$der$a1")) (PCon "InDefaultBody" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple (PCon "InProp" (PVar "$der$a0")) (PCon "InProp" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "InTest" (PVar "$der$a0")) (PCon "InTest" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DData Public "GivenFacts" () ((variant "GivenFacts" (ConNamed (field "givenOwner" (TyCon "Owner")) (field "givenPredicate" (TyCon "Goal")) (field "givenPosition" (TyApp (TyCon "Option") (TyCon "Int"))) (field "givenDeclared" (TyCon "Bool"))))) ())
(DImpl true "Eq" ((TyCon "GivenFacts")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "GivenFacts" ((rf "givenOwner" (PVar "$der$a0")) (rf "givenPredicate" (PVar "$der$a1")) (rf "givenPosition" (PVar "$der$a2")) (rf "givenDeclared" (PVar "$der$a3"))) false) (PRec "GivenFacts" ((rf "givenOwner" (PVar "$der$b0")) (rf "givenPredicate" (PVar "$der$b1")) (rf "givenPosition" (PVar "$der$b2")) (rf "givenDeclared" (PVar "$der$b3"))) false)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))))))))
(DData Public "Evidence" () ((variant "FromInstance" (ConPos (TyCon "InstanceFacts"))) (variant "FromGiven" (ConPos (TyCon "GivenFacts") (TyApp (TyCon "List") (TyCon "InterfaceId")))) (variant "BuiltIn" (ConPos (TyCon "String"))) (variant "NoEvidence" (ConPos (TyCon "NoEvidenceReason")))) ())
(DImpl true "Eq" ((TyCon "Evidence")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "FromInstance" (PVar "$der$a0")) (PCon "FromInstance" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "FromGiven" (PVar "$der$a0") (PVar "$der$a1")) (PCon "FromGiven" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple (PCon "BuiltIn" (PVar "$der$a0")) (PCon "BuiltIn" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "NoEvidence" (PVar "$der$a0")) (PCon "NoEvidence" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DData Public "InstanceFacts" () ((variant "InstanceFacts" (ConNamed (field "insImpl" (TyCon "ImplFacts")) (field "insCandidates" (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "ImplFacts")))) (field "insShown" (TyCon "Bool")) (field "insRequires" (TyApp (TyCon "List") (TyCon "Premise"))) (field "insSupers" (TyApp (TyCon "List") (TyCon "Premise")))))) ())
(DImpl true "Eq" ((TyCon "InstanceFacts")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "InstanceFacts" ((rf "insImpl" (PVar "$der$a0")) (rf "insCandidates" (PVar "$der$a1")) (rf "insShown" (PVar "$der$a2")) (rf "insRequires" (PVar "$der$a3")) (rf "insSupers" (PVar "$der$a4"))) false) (PRec "InstanceFacts" ((rf "insImpl" (PVar "$der$b0")) (rf "insCandidates" (PVar "$der$b1")) (rf "insShown" (PVar "$der$b2")) (rf "insRequires" (PVar "$der$b3")) (rf "insSupers" (PVar "$der$b4"))) false)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a4")) (EVar "$der$b4"))))))))
(DData Public "Premise" () ((variant "Premise" (ConPos (TyCon "Goal") (TyCon "Evidence")))) ())
(DImpl true "Eq" ((TyCon "Premise")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Premise" (PVar "$der$a0") (PVar "$der$a1")) (PCon "Premise" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))))))))
(DData Public "NoEvidenceReason" () ((variant "NoInstance" (ConPos)) (variant "AmbiguousInstances" (ConPos (TyApp (TyCon "List") (TyCon "ImplFacts")))) (variant "UndecidedInterface" (ConPos)) (variant "NoRoute" (ConPos)) (variant "NotCarried" (ConPos)) (variant "Unexplained" (ConPos))) ())
(DImpl true "Eq" ((TyCon "NoEvidenceReason")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "NoInstance") (PCon "NoInstance")) () (EVar "True")) (arm (PTuple (PCon "AmbiguousInstances" (PVar "$der$a0")) (PCon "AmbiguousInstances" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "UndecidedInterface") (PCon "UndecidedInterface")) () (EVar "True")) (arm (PTuple (PCon "NoRoute") (PCon "NoRoute")) () (EVar "True")) (arm (PTuple (PCon "NotCarried") (PCon "NotCarried")) () (EVar "True")) (arm (PTuple (PCon "Unexplained") (PCon "Unexplained")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DData Public "MethodBody" () ((variant "SuppliedBody" (ConPos)) (variant "DefaultBody" (ConPos))) ())
(DImpl true "Eq" ((TyCon "MethodBody")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "SuppliedBody") (PCon "SuppliedBody")) () (EVar "True")) (arm (PTuple (PCon "DefaultBody") (PCon "DefaultBody")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "MethodBody")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "SuppliedBody") () (ELit (LString "SuppliedBody"))) (arm (PCon "DefaultBody") () (ELit (LString "DefaultBody")))))))
(DData Public "ModuleDispatches" () ((variant "ModuleDispatches" (ConNamed (field "mdModule" (TyCon "String")) (field "mdSites" (TyApp (TyCon "List") (TyCon "DispatchSite")))))) ())
(DData Public "SitePlace" () ((variant "AtToken" (ConPos (TyCon "Loc"))) (variant "InNotation" (ConPos (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "Unplaced" (ConPos))) ())
(DImpl true "Eq" ((TyCon "SitePlace")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "AtToken" (PVar "$der$a0")) (PCon "AtToken" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "InNotation" (PVar "$der$a0")) (PCon "InNotation" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "Unplaced") (PCon "Unplaced")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DData Public "DispatchSite" () ((variant "DispatchSite" (ConNamed (field "dsModule" (TyCon "String")) (field "dsNode" (TyCon "Int")) (field "dsPlace" (TyCon "SitePlace")) (field "dsOwner" (TyCon "Owner")) (field "dsUse" (TyCon "SiteUse")) (field "dsGoal" (TyApp (TyCon "Option") (TyCon "Goal"))) (field "dsEvidence" (TyCon "Evidence")) (field "dsBody" (TyApp (TyCon "Option") (TyCon "MethodBody")))))) ())
(DImpl true "Eq" ((TyCon "DispatchSite")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "DispatchSite" ((rf "dsModule" (PVar "$der$a0")) (rf "dsNode" (PVar "$der$a1")) (rf "dsPlace" (PVar "$der$a2")) (rf "dsOwner" (PVar "$der$a3")) (rf "dsUse" (PVar "$der$a4")) (rf "dsGoal" (PVar "$der$a5")) (rf "dsEvidence" (PVar "$der$a6")) (rf "dsBody" (PVar "$der$a7"))) false) (PRec "DispatchSite" ((rf "dsModule" (PVar "$der$b0")) (rf "dsNode" (PVar "$der$b1")) (rf "dsPlace" (PVar "$der$b2")) (rf "dsOwner" (PVar "$der$b3")) (rf "dsUse" (PVar "$der$b4")) (rf "dsGoal" (PVar "$der$b5")) (rf "dsEvidence" (PVar "$der$b6")) (rf "dsBody" (PVar "$der$b7"))) false)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a4")) (EVar "$der$b4"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a5")) (EVar "$der$b5"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a6")) (EVar "$der$b6"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a7")) (EVar "$der$b7"))))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "ImplSource" false) (mem "Loc" false))))
(DUse false (UseGroup ("string") ((mem "join" false))))
(DData Public "InterfaceId" () ((variant "InterfaceId" (ConNamed (field "interfaceModule" (TyApp (TyCon "Option") (TyCon "String"))) (field "interfaceName" (TyCon "String"))))) ())
(DImpl true "Eq" ((TyCon "InterfaceId")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "InterfaceId" ((rf "interfaceModule" (PVar "$der$a0")) (rf "interfaceName" (PVar "$der$a1"))) false) (PRec "InterfaceId" ((rf "interfaceModule" (PVar "$der$b0")) (rf "interfaceName" (PVar "$der$b1"))) false)) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))))))))
(DImpl true "Debug" ((TyCon "InterfaceId")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "InterfaceId" ((rf "interfaceModule" (PVar "$der$a0")) (rf "interfaceName" (PVar "$der$a1"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "InterfaceId {")) (ELit (LString " interfaceModule = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", interfaceName = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString " }"))))))))
(DData Public "SiteUse" () ((variant "MethodUse" (ConPos (TyCon "String"))) (variant "OperatorUse" (ConPos (TyCon "String"))) (variant "ArithmeticUse" (ConPos)) (variant "LiteralUse" (ConPos)) (variant "CallConstraint" (ConPos (TyCon "String") (TyCon "Int"))) (variant "MethodConstraint" (ConPos (TyCon "String") (TyCon "Int")))) ())
(DImpl true "Eq" ((TyCon "SiteUse")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "MethodUse" (PVar "$der$a0")) (PCon "MethodUse" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "OperatorUse" (PVar "$der$a0")) (PCon "OperatorUse" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "ArithmeticUse") (PCon "ArithmeticUse")) () (EVar "True")) (arm (PTuple (PCon "LiteralUse") (PCon "LiteralUse")) () (EVar "True")) (arm (PTuple (PCon "CallConstraint" (PVar "$der$a0") (PVar "$der$a1")) (PCon "CallConstraint" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple (PCon "MethodConstraint" (PVar "$der$a0") (PVar "$der$a1")) (PCon "MethodConstraint" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "SiteUse")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "MethodUse" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "MethodUse ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "OperatorUse" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "OperatorUse ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "ArithmeticUse") () (ELit (LString "ArithmeticUse"))) (arm (PCon "LiteralUse") () (ELit (LString "LiteralUse"))) (arm (PCon "CallConstraint" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "CallConstraint ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1"))))) (arm (PCon "MethodConstraint" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "MethodConstraint ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))))))))
(DData Public "Goal" () ((variant "Goal" (ConNamed (field "goalInterface" (TyCon "InterfaceId")) (field "goalArgs" (TyApp (TyCon "List") (TyCon "String"))) (field "goalOpen" (TyCon "Bool")) (field "goalTypes" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))) ())
(DImpl true "Eq" ((TyCon "Goal")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "Goal" ((rf "goalInterface" (PVar "$der$a0")) (rf "goalArgs" (PVar "$der$a1")) (rf "goalOpen" (PVar "$der$a2")) (rf "goalTypes" (PVar "$der$a3"))) false) (PRec "Goal" ((rf "goalInterface" (PVar "$der$b0")) (rf "goalArgs" (PVar "$der$b1")) (rf "goalOpen" (PVar "$der$b2")) (rf "goalTypes" (PVar "$der$b3"))) false)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))))))))
(DImpl true "Debug" ((TyCon "Goal")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "Goal" ((rf "goalInterface" (PVar "$der$a0")) (rf "goalArgs" (PVar "$der$a1")) (rf "goalOpen" (PVar "$der$a2")) (rf "goalTypes" (PVar "$der$a3"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Goal {")) (ELit (LString " goalInterface = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", goalArgs = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", goalOpen = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString ", goalTypes = "))) (EApp (EVar "$core.debug") (EVar "$der$a3"))) (ELit (LString " }"))))))))
(DTypeSig true "goalText" (TyFun (TyCon "Goal") (TyCon "String")))
(DFunDef false "goalText" ((PVar "goal")) (EApp (EApp (EVar "join") (ELit (LString " "))) (EBinOp "::" (EFieldAccess (EFieldAccess (EVar "goal") "goalInterface") "interfaceName") (EFieldAccess (EVar "goal") "goalArgs"))))
(DData Public "ImplFacts" () ((variant "ImplFacts" (ConNamed (field "implId" (TyCon "String")) (field "implModule" (TyCon "String")) (field "implHead" (TyCon "String")) (field "implRequires" (TyApp (TyCon "List") (TyCon "String"))) (field "implSource" (TyCon "ImplSource"))))) ())
(DImpl true "Eq" ((TyCon "ImplFacts")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "ImplFacts" ((rf "implId" (PVar "$der$a0")) (rf "implModule" (PVar "$der$a1")) (rf "implHead" (PVar "$der$a2")) (rf "implRequires" (PVar "$der$a3")) (rf "implSource" (PVar "$der$a4"))) false) (PRec "ImplFacts" ((rf "implId" (PVar "$der$b0")) (rf "implModule" (PVar "$der$b1")) (rf "implHead" (PVar "$der$b2")) (rf "implRequires" (PVar "$der$b3")) (rf "implSource" (PVar "$der$b4"))) false)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a4")) (EVar "$der$b4"))))))))
(DData Public "ImplHead" () ((variant "ImplHead" (ConNamed (field "headInterface" (TyCon "InterfaceId")) (field "headText" (TyCon "String")) (field "headSource" (TyCon "ImplSource"))))) ())
(DImpl true "Eq" ((TyCon "ImplHead")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "ImplHead" ((rf "headInterface" (PVar "$der$a0")) (rf "headText" (PVar "$der$a1")) (rf "headSource" (PVar "$der$a2"))) false) (PRec "ImplHead" ((rf "headInterface" (PVar "$der$b0")) (rf "headText" (PVar "$der$b1")) (rf "headSource" (PVar "$der$b2"))) false)) () (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))))))))
(DData Public "Owner" () ((variant "InModule" (ConPos)) (variant "InBinding" (ConPos (TyCon "String"))) (variant "InLocal" (ConPos (TyCon "String"))) (variant "InImplMethod" (ConPos (TyCon "ImplHead") (TyCon "String"))) (variant "InDefaultBody" (ConPos (TyCon "InterfaceId") (TyCon "String"))) (variant "InProp" (ConPos (TyCon "String"))) (variant "InTest" (ConPos (TyCon "String")))) ())
(DImpl true "Eq" ((TyCon "Owner")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "InModule") (PCon "InModule")) () (EVar "True")) (arm (PTuple (PCon "InBinding" (PVar "$der$a0")) (PCon "InBinding" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "InLocal" (PVar "$der$a0")) (PCon "InLocal" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "InImplMethod" (PVar "$der$a0") (PVar "$der$a1")) (PCon "InImplMethod" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple (PCon "InDefaultBody" (PVar "$der$a0") (PVar "$der$a1")) (PCon "InDefaultBody" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple (PCon "InProp" (PVar "$der$a0")) (PCon "InProp" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "InTest" (PVar "$der$a0")) (PCon "InTest" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DData Public "GivenFacts" () ((variant "GivenFacts" (ConNamed (field "givenOwner" (TyCon "Owner")) (field "givenPredicate" (TyCon "Goal")) (field "givenPosition" (TyApp (TyCon "Option") (TyCon "Int"))) (field "givenDeclared" (TyCon "Bool"))))) ())
(DImpl true "Eq" ((TyCon "GivenFacts")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "GivenFacts" ((rf "givenOwner" (PVar "$der$a0")) (rf "givenPredicate" (PVar "$der$a1")) (rf "givenPosition" (PVar "$der$a2")) (rf "givenDeclared" (PVar "$der$a3"))) false) (PRec "GivenFacts" ((rf "givenOwner" (PVar "$der$b0")) (rf "givenPredicate" (PVar "$der$b1")) (rf "givenPosition" (PVar "$der$b2")) (rf "givenDeclared" (PVar "$der$b3"))) false)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))))))))
(DData Public "Evidence" () ((variant "FromInstance" (ConPos (TyCon "InstanceFacts"))) (variant "FromGiven" (ConPos (TyCon "GivenFacts") (TyApp (TyCon "List") (TyCon "InterfaceId")))) (variant "BuiltIn" (ConPos (TyCon "String"))) (variant "NoEvidence" (ConPos (TyCon "NoEvidenceReason")))) ())
(DImpl true "Eq" ((TyCon "Evidence")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "FromInstance" (PVar "$der$a0")) (PCon "FromInstance" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "FromGiven" (PVar "$der$a0") (PVar "$der$a1")) (PCon "FromGiven" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple (PCon "BuiltIn" (PVar "$der$a0")) (PCon "BuiltIn" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "NoEvidence" (PVar "$der$a0")) (PCon "NoEvidence" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DData Public "InstanceFacts" () ((variant "InstanceFacts" (ConNamed (field "insImpl" (TyCon "ImplFacts")) (field "insCandidates" (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "ImplFacts")))) (field "insShown" (TyCon "Bool")) (field "insRequires" (TyApp (TyCon "List") (TyCon "Premise"))) (field "insSupers" (TyApp (TyCon "List") (TyCon "Premise")))))) ())
(DImpl true "Eq" ((TyCon "InstanceFacts")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "InstanceFacts" ((rf "insImpl" (PVar "$der$a0")) (rf "insCandidates" (PVar "$der$a1")) (rf "insShown" (PVar "$der$a2")) (rf "insRequires" (PVar "$der$a3")) (rf "insSupers" (PVar "$der$a4"))) false) (PRec "InstanceFacts" ((rf "insImpl" (PVar "$der$b0")) (rf "insCandidates" (PVar "$der$b1")) (rf "insShown" (PVar "$der$b2")) (rf "insRequires" (PVar "$der$b3")) (rf "insSupers" (PVar "$der$b4"))) false)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a4")) (EVar "$der$b4"))))))))
(DData Public "Premise" () ((variant "Premise" (ConPos (TyCon "Goal") (TyCon "Evidence")))) ())
(DImpl true "Eq" ((TyCon "Premise")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Premise" (PVar "$der$a0") (PVar "$der$a1")) (PCon "Premise" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))))))))
(DData Public "NoEvidenceReason" () ((variant "NoInstance" (ConPos)) (variant "AmbiguousInstances" (ConPos (TyApp (TyCon "List") (TyCon "ImplFacts")))) (variant "UndecidedInterface" (ConPos)) (variant "NoRoute" (ConPos)) (variant "NotCarried" (ConPos)) (variant "Unexplained" (ConPos))) ())
(DImpl true "Eq" ((TyCon "NoEvidenceReason")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "NoInstance") (PCon "NoInstance")) () (EVar "True")) (arm (PTuple (PCon "AmbiguousInstances" (PVar "$der$a0")) (PCon "AmbiguousInstances" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "UndecidedInterface") (PCon "UndecidedInterface")) () (EVar "True")) (arm (PTuple (PCon "NoRoute") (PCon "NoRoute")) () (EVar "True")) (arm (PTuple (PCon "NotCarried") (PCon "NotCarried")) () (EVar "True")) (arm (PTuple (PCon "Unexplained") (PCon "Unexplained")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DData Public "MethodBody" () ((variant "SuppliedBody" (ConPos)) (variant "DefaultBody" (ConPos))) ())
(DImpl true "Eq" ((TyCon "MethodBody")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "SuppliedBody") (PCon "SuppliedBody")) () (EVar "True")) (arm (PTuple (PCon "DefaultBody") (PCon "DefaultBody")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "MethodBody")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "SuppliedBody") () (ELit (LString "SuppliedBody"))) (arm (PCon "DefaultBody") () (ELit (LString "DefaultBody")))))))
(DData Public "ModuleDispatches" () ((variant "ModuleDispatches" (ConNamed (field "mdModule" (TyCon "String")) (field "mdSites" (TyApp (TyCon "List") (TyCon "DispatchSite")))))) ())
(DData Public "SitePlace" () ((variant "AtToken" (ConPos (TyCon "Loc"))) (variant "InNotation" (ConPos (TyApp (TyCon "Option") (TyCon "Loc")))) (variant "Unplaced" (ConPos))) ())
(DImpl true "Eq" ((TyCon "SitePlace")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "AtToken" (PVar "$der$a0")) (PCon "AtToken" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "InNotation" (PVar "$der$a0")) (PCon "InNotation" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "Unplaced") (PCon "Unplaced")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DData Public "DispatchSite" () ((variant "DispatchSite" (ConNamed (field "dsModule" (TyCon "String")) (field "dsNode" (TyCon "Int")) (field "dsPlace" (TyCon "SitePlace")) (field "dsOwner" (TyCon "Owner")) (field "dsUse" (TyCon "SiteUse")) (field "dsGoal" (TyApp (TyCon "Option") (TyCon "Goal"))) (field "dsEvidence" (TyCon "Evidence")) (field "dsBody" (TyApp (TyCon "Option") (TyCon "MethodBody")))))) ())
(DImpl true "Eq" ((TyCon "DispatchSite")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "DispatchSite" ((rf "dsModule" (PVar "$der$a0")) (rf "dsNode" (PVar "$der$a1")) (rf "dsPlace" (PVar "$der$a2")) (rf "dsOwner" (PVar "$der$a3")) (rf "dsUse" (PVar "$der$a4")) (rf "dsGoal" (PVar "$der$a5")) (rf "dsEvidence" (PVar "$der$a6")) (rf "dsBody" (PVar "$der$a7"))) false) (PRec "DispatchSite" ((rf "dsModule" (PVar "$der$b0")) (rf "dsNode" (PVar "$der$b1")) (rf "dsPlace" (PVar "$der$b2")) (rf "dsOwner" (PVar "$der$b3")) (rf "dsUse" (PVar "$der$b4")) (rf "dsGoal" (PVar "$der$b5")) (rf "dsEvidence" (PVar "$der$b6")) (rf "dsBody" (PVar "$der$b7"))) false)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a4")) (EVar "$der$b4"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a5")) (EVar "$der$b5"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a6")) (EVar "$der$b6"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a7")) (EVar "$der$b7"))))))))
