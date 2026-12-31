# META
source_lines=186
stages=DESUGAR,MARK
# SOURCE
-- tc_mark_sets: what the mark pass reads: which names of a scope are methods, constrained
-- functions or standalone values that shadow one, and the marking of a module and of the
-- prelude derived from them.  The pass itself is `tc_mark`.
--
-- Closure rule: this module imports no other `tc_*` module.

import frontend.ast.{NameRef(..), Ns, Ident(..), EvId(..), Decl(..)}
import types.repr.{IfaceRef(..)}
import support.ordmap.{OrdMap}

-- What the program's module scopes answer, by module id: a bare name's class at
-- rungs 2 to 5, an alias key's binding, and the declaration a spelling names,
-- typed as `MarkSets` holds them, since this module cannot name
-- `frontend.name_scope.NameScope`.  [saNamespace] is the declaration a spelling
-- names in one namespace, which resolve's origin stamp writes, a constructor or
-- record head at `NsCtor`; [saPrelude] is
-- the same answer from the prelude rung alone over the prelude a drive checks
-- the program after, for the runtime catalog, which no module's scope holds.
-- [saSpellings] are the spellings a module's scope binds in a namespace other than the
-- values'.  [saRuntime] is the runtime catalog the prelude rung answers its externs from.
public export data ScopeAnswers = ScopeAnswers {
  saScopeClass : String -> String -> ScopeClass,
  saAliasKey : String -> String -> AliasKeyBinding,
  saReference : String -> String -> Option NameRef,
  saNamespace : String -> Ns -> String -> Option NameRef,
  saSpellings : String -> Ns -> List String,
  saPrelude : List Decl -> PreludeAnswer,
  saRuntime : List Decl,
}

-- What the prelude rung binds a spelling to in a namespace.  The same alias as
-- `frontend.resolve_origins.ScopeAnswer`: `frontend` may not import `types`, so each side
-- declares its own.
export type PreludeAnswer = Ns -> String -> Option NameRef

-- The drive's scope answers, or the gap that left a drive without them: a
-- function of its own so a test can read the text, since a `test` cannot catch
-- the panic `driveScopeAnswers` raises on the gap.
export
scopeAnswersIn : Option ScopeAnswers -> Result String ScopeAnswers
scopeAnswersIn =
  okOr
    "drive entered with no scope answers (no `withRejected` filled its inputs)"

-- The drive's scope answers; a drive that never filled them is refused, since
-- marking and stamping without them would answer every name with none.
export
driveScopeAnswers : Option ScopeAnswers -> ScopeAnswers
driveScopeAnswers answers = match scopeAnswersIn answers
  Ok found => found
  Err gap => panic gap

-- ── scope-aware arg-position prepass (emit path; D3a shadow guard) ───────────
-- The three name sets carried through the scope-threaded rewrite (rp = return-
-- position methods, dn = constrained-fn dict names, an = arg-position methods).
-- #2189: rp/dn/an are OrdMap-backed SETS, not `List String` scanned by
-- `contains` — the same treatment bound already gets below, and for the same
-- reason: they grow with the program while the rewrite visits every EVar.
-- The fourth field is called once per `EDictAt` the rewrite mints, with the callee
-- name and the minted evidence id; `noDictHook` for every marker except the
-- schedule's group-recursive one, which pushes the application's goal from it.
-- The fifth field answers whether a use of a name that takes no dictionary
-- needs a grant identity (`mintGrantOnly`).
public export data ArgRw =
  ArgRw (String -> Bool) (OrdMap Unit) (String -> Bool) (String -> EvId -> Unit) (String -> Bool)

-- `markGroupClauses` rewrites a module's method occurrences to `EMethodAt` and its
-- `=>`-constrained function occurrences to `EDictAt`.  The method names are gathered
-- over the whole loaded graph, so they are filtered here to `SHADOW-SEMANTICS.md` S1's
-- `nameable in M` (§1.0; ruling #1375) with the module's own decls: an interface the
-- module cannot name must not claim its occurrences of a same-named imported
-- standalone.  The filter sits at the consuming module; keyed on the definer instead
-- it would fail closed.  The dict names are `=>`-constrained functions, not interface
-- methods, and are not filtered: dropping one under-applies a dict-passed callee.
--
-- The mark inputs for ONE module, minus the dict-name set: the return-position /
-- method-constraint names and the arg-dispatch names, each
-- filtered to what is nameable in the module (the S1 filter below).  Computed once
-- per module by `checkBodyImpl` and applied to each binding group as the schedule
-- reaches it (`markGroupClauses`); the dict-name set is the one input the schedule
-- grows, so it lives beside this in `ModuleMarking`, not in it.
--
-- Each is asked name by name: the names of the graph's methods number with its modules,
-- and a module writes few of them.
public export data MarkCtx = MarkCtx {
  mcRp : String -> Bool,
  mcAn : String -> Bool,
}

-- #2705 (M2 phase 2): the name sets the mark pass consumes, computed ONCE per driver
-- entry from the whole (stamped) graph, by the check drivers' preamble and by
-- `elaborateModules` alike — solving is not optional, so both drivers mark, and
-- they must mark the same tree the same way.
--
-- `msReturnMarks` holds the return-position and method-constrained methods and the
-- graph-wide standalone shadows; `moduleMarkCtx` scopes them to the module it marks.
-- `msArgMarks` is the arg-dispatch NAME
-- set (names only — the indices are answered by the identity-keyed
-- `argDispatchIdxByIdRef`, written here so a marked tree can be inferred by
-- whichever driver marked it). `msPreludeDictNames` holds the dictionary functions
-- available from the implicit prelude.
public export data MarkSets = MarkSets {
  msReturnMarks : OrdMap Unit,
  msArgMarks : OrdMap Unit,
  msPreludeDictNames : OrdMap Unit,
  -- What a module's scope binds a bare name to at rungs 2 to 5, by module id
  -- and name (`frontend/name_scope.mdk`).
  msScopeClass : String -> String -> ScopeClass,
  -- What a module's scope binds an alias key to, by module id and key: a dotted
  -- spelling `A.n`, or the local `k` of `import m.{n as k}` (SHADOW-SEMANTICS L10).
  msAliasKey : String -> String -> AliasKeyBinding,
  -- The declaration a module's scope binds a spelling, bare or dotted, to, by
  -- module id and spelling: the stamp's answer for an occurrence no local or own
  -- top-level binder holds.  Nothing when the scope binds none or two.
  msReference : String -> String -> Option NameRef,
  -- The declaration a module's scope binds a spelling to in one namespace, by
  -- module id: the stamp's answer for a constructor or record head, at `NsCtor`.
  -- Nothing when the scope binds none or two; a head no constructor binds is
  -- rejected by resolve.
  msNamespace : String -> Ns -> String -> Option NameRef,
  -- The spellings a module's scope binds in one namespace, by module id
  -- (`ScopeAnswers.saSpellings`).
  msSpellings : String -> Ns -> List String,
  -- Whether the module graph declares the identity: a value, interface method
  -- or constructor of the module it names, private declarations included.
  msDeclared : Ident -> Bool,
}

-- An alias key's binding in a module's scope: a value, one interface method by
-- its identity, two or more declarations (the methods among them by identity,
-- then the declaring module of each value among them), or no answer (the scope
-- binds nothing there, or the drive installed no scopes).
public export data AliasKeyBinding =
  | AliasKeyValue
  | AliasKeyMethod Ident
  | AliasKeyAmbiguous (List Ident) (List String)
  | AliasKeyUnknown
  deriving (Eq, Debug)

-- A bare name's binding at rungs 2 to 5 of the ladder (docs/spec/SHADOW-SEMANTICS.md
-- L2): a value, an interface method, or neither (unbound there, or ambiguous).
public export data ScopeClass =
  | ScopeValue
  | ScopeMethod
  | ScopeOther
  deriving (Eq, Debug)

-- The prelude-only half of `markSetsOf`'s inputs.  Every field is a pure value
-- of coreDecls alone, holding only `String`/`Int`/`IfaceRef` rows -- see
-- `PreludePreamble` for why nothing decl-shaped may live here.
public export data PreludeMarkFacts = PreludeMarkFacts {
  pmfReturnPos : List String,
  pmfMethodConstraints : List String,
  pmfArgDispatch : List (String, Int),
  pmfArgDispatchById : List ((IfaceRef, String), Int),
  pmfConstrainedNames : List String,
}

-- ── Marking on the schedule (ARCH §E) ────────────────────────────────────────
-- Marking is the `EVar` → `EDictAt`/`EMethodAt` rewrite; every input it needs is
-- declaration-level EXCEPT the promoted set — the unsignatured functions that infer
-- a constraint and so gain a leading dict parameter — which only inference can
-- supply.  A whole-tree pre-pass therefore had to be re-run once per layer of a
-- promoted call chain.  Instead `checkBodyImpl`
-- marks each binding group as the schedule reaches it, after its callees have
-- generalized: a callee promoted in an earlier group (or module — the loader orders
-- modules dependency-first) is already in the set when its caller's group is marked,
-- so one sweep marks what the fixpoint's closing sweep marked.  The one place a
-- callee has NOT generalized when its caller is marked is its own group; those
-- occurrences are rewritten when the group closes (`markRecursiveOccurrences`),
-- carrying the goal inference would have pushed for them.
--
-- One module's marking state: the mark context (`moduleMarkCtx`), the binding-id
-- scope resolve's `stampTopScope` minted for the module, and the dict-name set —
-- the module's own signatures, its selected imports, and the functions its
-- earlier groups promoted (`markRecursiveOccurrences`).
public export data ModuleMarking = ModuleMarking {
  mmCtx : MarkCtx,
  mmTop : OrdMap NameRef,
  mmDictSet : Ref (OrdMap Unit),
  -- the value names the module defines at top level or imports: a use of one is
  -- that binding, never a catalog extern of the same spelling
  mmUserNames : OrdMap Unit,
  -- the externs among the names the module declares or imports
  mmExterns : OrdMap Unit,
}
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "NameRef" true) (mem "Ns" false) (mem "Ident" true) (mem "EvId" true) (mem "Decl" true))))
(DUse false (UseGroup ("types" "repr") ((mem "IfaceRef" true))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false))))
(DData Public "ScopeAnswers" () ((variant "ScopeAnswers" (ConNamed (field "saScopeClass" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "ScopeClass")))) (field "saAliasKey" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "AliasKeyBinding")))) (field "saReference" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "NameRef"))))) (field "saNamespace" (TyFun (TyCon "String") (TyFun (TyCon "Ns") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "NameRef")))))) (field "saSpellings" (TyFun (TyCon "String") (TyFun (TyCon "Ns") (TyApp (TyCon "List") (TyCon "String"))))) (field "saPrelude" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "PreludeAnswer"))) (field "saRuntime" (TyApp (TyCon "List") (TyCon "Decl")))))) ())
(DTypeAlias true "PreludeAnswer" () (TyFun (TyCon "Ns") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "NameRef")))))
(DTypeSig true "scopeAnswersIn" (TyFun (TyApp (TyCon "Option") (TyCon "ScopeAnswers")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ScopeAnswers"))))
(DFunDef false "scopeAnswersIn" () (EApp (EVar "okOr") (ELit (LString "drive entered with no scope answers (no `withRejected` filled its inputs)"))))
(DTypeSig true "driveScopeAnswers" (TyFun (TyApp (TyCon "Option") (TyCon "ScopeAnswers")) (TyCon "ScopeAnswers")))
(DFunDef false "driveScopeAnswers" ((PVar "answers")) (EMatch (EApp (EVar "scopeAnswersIn") (EVar "answers")) (arm (PCon "Ok" (PVar "found")) () (EVar "found")) (arm (PCon "Err" (PVar "gap")) () (EApp (EVar "panic") (EVar "gap")))))
(DData Public "ArgRw" () ((variant "ArgRw" (ConPos (TyFun (TyCon "String") (TyCon "Bool")) (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyCon "String") (TyFun (TyCon "EvId") (TyCon "Unit"))) (TyFun (TyCon "String") (TyCon "Bool"))))) ())
(DData Public "MarkCtx" () ((variant "MarkCtx" (ConNamed (field "mcRp" (TyFun (TyCon "String") (TyCon "Bool"))) (field "mcAn" (TyFun (TyCon "String") (TyCon "Bool")))))) ())
(DData Public "MarkSets" () ((variant "MarkSets" (ConNamed (field "msReturnMarks" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "msArgMarks" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "msPreludeDictNames" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "msScopeClass" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "ScopeClass")))) (field "msAliasKey" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "AliasKeyBinding")))) (field "msReference" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "NameRef"))))) (field "msNamespace" (TyFun (TyCon "String") (TyFun (TyCon "Ns") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "NameRef")))))) (field "msSpellings" (TyFun (TyCon "String") (TyFun (TyCon "Ns") (TyApp (TyCon "List") (TyCon "String"))))) (field "msDeclared" (TyFun (TyCon "Ident") (TyCon "Bool")))))) ())
(DData Public "AliasKeyBinding" () ((variant "AliasKeyValue" (ConPos)) (variant "AliasKeyMethod" (ConPos (TyCon "Ident"))) (variant "AliasKeyAmbiguous" (ConPos (TyApp (TyCon "List") (TyCon "Ident")) (TyApp (TyCon "List") (TyCon "String")))) (variant "AliasKeyUnknown" (ConPos))) ())
(DImpl true "Eq" ((TyCon "AliasKeyBinding")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "AliasKeyValue") (PCon "AliasKeyValue")) () (EVar "True")) (arm (PTuple (PCon "AliasKeyMethod" (PVar "$der$a0")) (PCon "AliasKeyMethod" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "AliasKeyAmbiguous" (PVar "$der$a0") (PVar "$der$a1")) (PCon "AliasKeyAmbiguous" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple (PCon "AliasKeyUnknown") (PCon "AliasKeyUnknown")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "AliasKeyBinding")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "AliasKeyValue") () (ELit (LString "AliasKeyValue"))) (arm (PCon "AliasKeyMethod" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "AliasKeyMethod ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "AliasKeyAmbiguous" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "AliasKeyAmbiguous ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1"))))) (arm (PCon "AliasKeyUnknown") () (ELit (LString "AliasKeyUnknown")))))))
(DData Public "ScopeClass" () ((variant "ScopeValue" (ConPos)) (variant "ScopeMethod" (ConPos)) (variant "ScopeOther" (ConPos))) ())
(DImpl true "Eq" ((TyCon "ScopeClass")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "ScopeValue") (PCon "ScopeValue")) () (EVar "True")) (arm (PTuple (PCon "ScopeMethod") (PCon "ScopeMethod")) () (EVar "True")) (arm (PTuple (PCon "ScopeOther") (PCon "ScopeOther")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "ScopeClass")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "ScopeValue") () (ELit (LString "ScopeValue"))) (arm (PCon "ScopeMethod") () (ELit (LString "ScopeMethod"))) (arm (PCon "ScopeOther") () (ELit (LString "ScopeOther")))))))
(DData Public "PreludeMarkFacts" () ((variant "PreludeMarkFacts" (ConNamed (field "pmfReturnPos" (TyApp (TyCon "List") (TyCon "String"))) (field "pmfMethodConstraints" (TyApp (TyCon "List") (TyCon "String"))) (field "pmfArgDispatch" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int")))) (field "pmfArgDispatchById" (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "IfaceRef") (TyCon "String")) (TyCon "Int")))) (field "pmfConstrainedNames" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DData Public "ModuleMarking" () ((variant "ModuleMarking" (ConNamed (field "mmCtx" (TyCon "MarkCtx")) (field "mmTop" (TyApp (TyCon "OrdMap") (TyCon "NameRef"))) (field "mmDictSet" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Unit")))) (field "mmUserNames" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "mmExterns" (TyApp (TyCon "OrdMap") (TyCon "Unit")))))) ())
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "NameRef" true) (mem "Ns" false) (mem "Ident" true) (mem "EvId" true) (mem "Decl" true))))
(DUse false (UseGroup ("types" "repr") ((mem "IfaceRef" true))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false))))
(DData Public "ScopeAnswers" () ((variant "ScopeAnswers" (ConNamed (field "saScopeClass" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "ScopeClass")))) (field "saAliasKey" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "AliasKeyBinding")))) (field "saReference" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "NameRef"))))) (field "saNamespace" (TyFun (TyCon "String") (TyFun (TyCon "Ns") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "NameRef")))))) (field "saSpellings" (TyFun (TyCon "String") (TyFun (TyCon "Ns") (TyApp (TyCon "List") (TyCon "String"))))) (field "saPrelude" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "PreludeAnswer"))) (field "saRuntime" (TyApp (TyCon "List") (TyCon "Decl")))))) ())
(DTypeAlias true "PreludeAnswer" () (TyFun (TyCon "Ns") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "NameRef")))))
(DTypeSig true "scopeAnswersIn" (TyFun (TyApp (TyCon "Option") (TyCon "ScopeAnswers")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "ScopeAnswers"))))
(DFunDef false "scopeAnswersIn" () (EApp (EVar "okOr") (ELit (LString "drive entered with no scope answers (no `withRejected` filled its inputs)"))))
(DTypeSig true "driveScopeAnswers" (TyFun (TyApp (TyCon "Option") (TyCon "ScopeAnswers")) (TyCon "ScopeAnswers")))
(DFunDef false "driveScopeAnswers" ((PVar "answers")) (EMatch (EApp (EVar "scopeAnswersIn") (EVar "answers")) (arm (PCon "Ok" (PVar "found")) () (EVar "found")) (arm (PCon "Err" (PVar "gap")) () (EApp (EVar "panic") (EVar "gap")))))
(DData Public "ArgRw" () ((variant "ArgRw" (ConPos (TyFun (TyCon "String") (TyCon "Bool")) (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyCon "String") (TyFun (TyCon "EvId") (TyCon "Unit"))) (TyFun (TyCon "String") (TyCon "Bool"))))) ())
(DData Public "MarkCtx" () ((variant "MarkCtx" (ConNamed (field "mcRp" (TyFun (TyCon "String") (TyCon "Bool"))) (field "mcAn" (TyFun (TyCon "String") (TyCon "Bool")))))) ())
(DData Public "MarkSets" () ((variant "MarkSets" (ConNamed (field "msReturnMarks" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "msArgMarks" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "msPreludeDictNames" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "msScopeClass" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "ScopeClass")))) (field "msAliasKey" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "AliasKeyBinding")))) (field "msReference" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "NameRef"))))) (field "msNamespace" (TyFun (TyCon "String") (TyFun (TyCon "Ns") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "NameRef")))))) (field "msSpellings" (TyFun (TyCon "String") (TyFun (TyCon "Ns") (TyApp (TyCon "List") (TyCon "String"))))) (field "msDeclared" (TyFun (TyCon "Ident") (TyCon "Bool")))))) ())
(DData Public "AliasKeyBinding" () ((variant "AliasKeyValue" (ConPos)) (variant "AliasKeyMethod" (ConPos (TyCon "Ident"))) (variant "AliasKeyAmbiguous" (ConPos (TyApp (TyCon "List") (TyCon "Ident")) (TyApp (TyCon "List") (TyCon "String")))) (variant "AliasKeyUnknown" (ConPos))) ())
(DImpl true "Eq" ((TyCon "AliasKeyBinding")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "AliasKeyValue") (PCon "AliasKeyValue")) () (EVar "True")) (arm (PTuple (PCon "AliasKeyMethod" (PVar "$der$a0")) (PCon "AliasKeyMethod" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "AliasKeyAmbiguous" (PVar "$der$a0") (PVar "$der$a1")) (PCon "AliasKeyAmbiguous" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple (PCon "AliasKeyUnknown") (PCon "AliasKeyUnknown")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "AliasKeyBinding")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "AliasKeyValue") () (ELit (LString "AliasKeyValue"))) (arm (PCon "AliasKeyMethod" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "AliasKeyMethod ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "AliasKeyAmbiguous" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "AliasKeyAmbiguous ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1"))))) (arm (PCon "AliasKeyUnknown") () (ELit (LString "AliasKeyUnknown")))))))
(DData Public "ScopeClass" () ((variant "ScopeValue" (ConPos)) (variant "ScopeMethod" (ConPos)) (variant "ScopeOther" (ConPos))) ())
(DImpl true "Eq" ((TyCon "ScopeClass")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "ScopeValue") (PCon "ScopeValue")) () (EVar "True")) (arm (PTuple (PCon "ScopeMethod") (PCon "ScopeMethod")) () (EVar "True")) (arm (PTuple (PCon "ScopeOther") (PCon "ScopeOther")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "ScopeClass")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "ScopeValue") () (ELit (LString "ScopeValue"))) (arm (PCon "ScopeMethod") () (ELit (LString "ScopeMethod"))) (arm (PCon "ScopeOther") () (ELit (LString "ScopeOther")))))))
(DData Public "PreludeMarkFacts" () ((variant "PreludeMarkFacts" (ConNamed (field "pmfReturnPos" (TyApp (TyCon "List") (TyCon "String"))) (field "pmfMethodConstraints" (TyApp (TyCon "List") (TyCon "String"))) (field "pmfArgDispatch" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int")))) (field "pmfArgDispatchById" (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "IfaceRef") (TyCon "String")) (TyCon "Int")))) (field "pmfConstrainedNames" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DData Public "ModuleMarking" () ((variant "ModuleMarking" (ConNamed (field "mmCtx" (TyCon "MarkCtx")) (field "mmTop" (TyApp (TyCon "OrdMap") (TyCon "NameRef"))) (field "mmDictSet" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Unit")))) (field "mmUserNames" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "mmExterns" (TyApp (TyCon "OrdMap") (TyCon "Unit")))))) ())
