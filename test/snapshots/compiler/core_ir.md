# META
source_lines=1294
stages=DESUGAR,MARK
# SOURCE
import types.symbol_origins.{CoreSymbolOrigins, SymbolOrigin(..)}
import frontend.route.{instanceRoute, foldRoutes}
import types.capability_manifest.{CapabilityManifest}
-- Core IR — STAGE2-DESIGN §2.1.  A serializable, backend-neutral intermediate
-- representation lowered from the elaborated (desugared + typed + dict-routed)
-- AST.  The Stage-2 design's load-bearing discipline (Axis 1, Condition 1) is
-- that this IR lives ABOVE any ISA: bytecode/LLVM are *lowerings* of it, never
-- the IR itself, so the lexical-addressing, decision-tree-match and dict-routing
-- work transfers to whichever backend consumes it.
--
-- What makes this a Core IR rather than a copy of `ast.mdk`'s `Expr`:
--   • DESUGARED — only the core node set survives (sugar already lowered by
--     desugar.mdk: sections, comprehensions, do/blocks, guards→if/fallthrough).
--   • PRIMITIVE — surface operators that are really sugar are lowered away here:
--     `&&`/`||`→`CIf` (short-circuit preserved), `|>`→`CApp`, `>>`/`<<`→`CLam`.
--     Only the genuinely-primitive binops survive as `CBinPrim` (arith, compare,
--     `::`, `++`).
--   • LEXICALLY ADDRESSED — every variable carries its resolved `Addr` (the
--     `(frame,slot)` from STAGE2-DESIGN §2.0).  Slice-1 carries it structurally;
--     the slot-indexing consume-half (eval over array frames) is 2.0's parked
--     supervised rework, so today's `ceval` still resolves by name — exactly the
--     status of the `EVarAt` EMIT half in `ast.mdk`.
--   • DICTS EXPLICIT — typeclass dispatch is the structural `CMethod`/`CDict`
--     carrying the typechecker's resolved `Route`s (immutable here — the AST's
--     `Ref Route` mutable cell is read out at lowering time).  These are the
--     "dictionaries already explicit" the design names as the foundation both
--     backends share.  (Emitted/evaluated from slice 5 on; present now so the IR
--     type is complete.)
--   • EFFECTS FULLY ERASED — the frozen-IR contract for effect-polymorphism
--     (STAGE2-DESIGN §2.3).  Effects are TYPE-level only: they live inside `Ty`
--     (`TyEffect`, `ast.mdk`) and the typechecker's `EffRow`/`Effvar` arrows
--     (`typecheck.mdk`), never as standalone expression nodes, and the language
--     has NO runtime effect construct (no perform/handle/resume — Phase 146 is a
--     typecheck-time discipline: open-row inference, propagation, escape,
--     laundering).  So effects erase WITH types at lowering
--     (`lower (EAnnot e _) = lower e` in core_ir_lower.mdk) and the runtime has
--     nothing to witness.  Representation after erasure, stated as a freeze:
--     an effect-polymorphic function is represented IDENTICALLY to a monomorphic
--     one — no effect node, no effect parameter, no effect-directed dispatch.
--     This is the exact OPPOSITE of typeclass polymorphism: a `=>` constraint
--     carries a runtime witness (the `CMethod`/`CDict` dict above); a `<e>`
--     effect row carries NONE.  Dispatch is type-head directed, not effect
--     directed, so erasure cannot perturb a `Route`.  (Verified by equivalence:
--     a combinator instantiated at an effectful row and at the pure row evaluates
--     identically across tree-walker / Core IR / bytecode VM — fixture
--     `test/eval_fixtures/effect_poly.mdk`; the Core IR dump carries 0 effect
--     tokens.)
--
-- Validation (the net-new-IR oracle problem, §2.1): there is no OCaml reference
-- for Core IR.  It is validated by EQUIVALENCE — lower the elaborated AST to Core
-- IR, evaluate the IR (core_ir_eval.mdk), and diff stdout/pp_value against the
-- AST tree-walker over the whole fixture corpus.  Core IR is correct iff
-- evaluating it matches evaluating the AST.

import frontend.ast.{
  Lit(..),
  Loc(..),
  Pat(..),
  RecPatField(..),
  Addr,
  Route(..),
  BinderId(..),
  noDeclLoc,
  noBinderId,
}
import support.ordmap.{
  OrdMap, omEmpty, omFromPairs, omInsert, omLookup, omMapValues, omKeys, omSize,
  omHasKey
}
import ir.extern_types.{ExternDeclFact}
import types.runtime_types.{BinderRow(..), RuntimeType(..)}
import support.util.{lenKey, lookupAssoc, reverseL, splitOnChar, startsWith}

-- ── expressions ────────────────────────────────────────────────────────────
public export data CExpr =
  | CLit Lit
  -- a variable, carrying its resolved lexical address (slice-1: by-name lookup,
  -- address unconsumed — see header).  `AGlobal` = top-level / extern / ctor.
  | CVar String Addr
  -- an application: the head, its arguments (never empty) and how the call is
  -- made.  A spine is one node: the head is never itself an application.
  | CApp CExpr (List CExpr) CallSite
  | CLam (List Pat) CExpr
  -- rec? pat = rhs in body
  | CLet Bool Pat CExpr CExpr
  -- a `where` / let-group: mutually-recursive coalesced bindings, then a body
  | CLetGroup (List CBind) CExpr
  | CMatch CExpr (List CArm)
  -- a `match` compiled to a DECISION TREE (the §2.1 decision-tree match
  -- compilation, driven by the same Maranget pattern-matrix analysis as
  -- exhaust.mdk): the scrutinee, the original arms (indexed by the tree's
  -- leaves — re-matched to recover bindings + run guards + bodies), and the
  -- compiled tree.  Lowering emits this in place of `CMatch` for every match
  -- whose arm patterns are tree-able; matches that use record/range patterns
  -- fall back to the ordered-arm `CMatch` above.  Semantically equal — the tree
  -- only changes HOW the arm is selected (each scrutinee field's head tested
  -- once across all arms, instead of re-tested per clause).
  | CDecision CExpr (List CArm) CTree
  | CIf CExpr CExpr CExpr
  -- a primitive binary operator that survives lowering: arithmetic (`+`…),
  -- comparison (`==`,`<`…), `::`, `++`.  (`&&`/`||`/`|>`/`>>`/`<<` are lowered
  -- to CIf/CApp/CLam and never appear here.)  The 4th field is the scalar-type
  -- tag stamped by typecheck for a MONOMORPHIC concrete-primitive arithmetic
  -- operand ("Float"/"Int"; "" = unstamped → today's structural/dict path).  The
  -- native emitter reads it (emitBin → fieldNameToLTy → LTFloat) to pick the
  -- primitive without a structural read of the operands
  -- (SHARED-FLOAT-RESIDUAL-DESIGN §3(C)).
  -- A fixed-width tag ("U8"/"U16"/"U32", `ast.fixedWidthMask`) is not only a hint:
  -- every engine MUST reduce an arithmetic result modulo 2^n on it.
  -- The 5th field is the trap site of an overflow or zero-divisor abort: the start
  -- of the left operand, the span `types/expr_loc.exprStartLoc` names.  An
  -- engine that cannot print a location ignores it.
  | CBinPrim String CExpr CExpr String Loc
  -- The 3rd field of a unary node is the operand's scalar tag, as CBinPrim's 4th is.
  -- A unary trap names the operator expression, after its operand has evaluated.
  | CUnOp String CExpr String Loc
  | CTuple (List CExpr)
  | CList (List CExpr)
  -- record create / field access / update (slice 3)
  -- Every record node carries each field's DECLARED ordinal, stamped by
  -- `core_ir_lower`; an emitter stores and loads by it and keeps no field-order
  -- table.  A `CRecord`'s fields are listed in declared order (ordinal = position).
  | CRecord String (List CField)
  -- field access `r.f`; 3rd = the resolved record name ("" = unknown), 4th = the
  -- field's declared ordinal.  The label `value` is the `Ref` read (`!r`, `r.value`;
  -- the typechecker refuses `.value` on a record) and is always -1 (unstamped),
  -- even when a record declares a field `value`; every other label is stamped.
  | CFieldAccess CExpr String String Int
  -- functional record update `{ base | f = v … }`.  1st = the receiver's record
  -- name, resolved by `core_ir_lower`.  The overrides are listed in strictly
  -- ascending ordinal order; one written out of declared order is bound to
  -- temporaries in written order first, so each override runs once, as written.
  | CRecordUpdate String CExpr (List CField)
  -- named-field variant (constructor) update: `Con { base | f = v … }` (§2.3)
  | CVariantUpdate String CExpr (List CField)
  -- array / range
  | CArray (List CExpr)
  | CRangeList CExpr CExpr Bool
  | CRangeArray CExpr CExpr Bool
  -- a bare sequential block (desugar's EBlock — imperative IO / let-sequencing)
  | CBlock (List CStmt)
  -- typeclass dispatch, dicts explicit (slice 5; Route read out of the AST's
  -- mutable cell at lowering time so the IR is immutable):
  --   CMethod = a method occurrence: its name and its `MethodEvidence`.
  --   CDict   = a constrained-function occurrence, one Route per `=>` constraint.
  | CMethod String MethodEvidence
  | CDict String (List Route)
  -- a marker over an expression that is immutable data fixed at compile time.
  -- Invariant: the wrapped expression is closed (reads no local), has no effect
  -- and contains no `CStatic`.  Every engine evaluates `CStatic e` as `e`.
  | CStatic CExpr

-- The evidence a method occurrence carries, exactly as elaboration published it
-- (`route_key.evMethodRoutesIn`): the interface word (`""` when the occurrence
-- denotes no interface method, so no engine may narrow by interface), the
-- selected denotation's pre-use arity, the dispatch answer, the selected
-- instance's prerequisite dictionaries, and the method's own context dictionaries.
public export data MethodEvidence = MethodEvidence {
  meIface : String,
  meArity : Int,
  meDispatch : Route,
  mePrereqs : List Route,
  meContext : List Route,
}

-- Every given dictionary name [routes] read, in order: a given's own name, the givens
-- a dictionary built at the site nests in its requires and supers, the given a
-- projection reads.  A dictionary the site holds twice is read once.
export
givenNames : List Route -> List String
givenNames routes = reverseL (foldRoutes noteGiven [] routes)
  where
    noteGiven names (RDict d) = d :: names
    noteGiven names (RDictFwd d) = d :: names
    noteGiven names (RKey _ _ _ _) = names
    noteGiven names (RProj _ _) = names
    noteGiven names RNone = names
    noteGiven names (RScalar _) = names

-- [r] is answered by a dictionary that is only known at run time: a given, or a
-- projection out of one.  Accepts any projection without checking its root;
-- core_validate.givenRooted recurses through RProj to check it.
export
isGivenRooted : Route -> Bool
isGivenRooted (RDict _) = True
isGivenRooted (RDictFwd _) = True
isGivenRooted (RProj _ _) = True
isGivenRooted (RKey _ _ _ _) = False
isGivenRooted RNone = False
isGivenRooted (RScalar _) = False

-- The canonical key of the instance [r] selects statically, if it selects one.
export
instanceWord : Route -> Option String
instanceWord (RKey _ word _ _) = Some word
instanceWord _ = None

-- The dictionary of the instance an occurrence selects statically: its word, the
-- prerequisites the occurrence supplies and the supers its dispatch carries.  An
-- inherited default receives it as its receiver.  Evidence that selects no
-- instance statically is its own dispatch answer.
export
receiverEvidence : MethodEvidence -> Route
receiverEvidence (MethodEvidence _ _ (RKey _ word _ sups) prereqs _) =
  instanceRoute word prereqs sups
receiverEvidence ev = ev.meDispatch

-- How an application is made, from its head's defined arity k and its n
-- arguments.  `core_ir_lower.stampCallModes` decides it for every application a
-- lowering returns, and `core_validate.validateCalls` refuses one that disagrees
-- with `core_ir_lower.definedArityOf`.  Every argument is evaluated, left to
-- right, before the head is applied to any of them, whatever the mode.
public export data CallMode =
  -- n == k
  | CallExact
  -- n < k; the parameters still missing, k - n
  | CallPartial Int
  -- n > k; the arguments applied to the head's result, n - k
  | CallOver Int
  -- the head has no static arity: a local closure, a lambda, a method reached
  -- through a runtime dictionary, a field read, an extern
  | CallDynamic

-- An application's mode and its tail flag.  `core_ir_lower.markTailSites` sets
-- the flag on an application in tail position that is not a partial one, and
-- `core_validate.validateTails` refuses a program that disagrees.  For
-- `CallOver` the flag means the final application of the result is the tail
-- call.  The flag is positional only: whether an emitter turns it into a jump
-- is the emitter's decision.
public export data CallSite = CallSite CallMode Bool Loc

-- An application whose mode is not decided yet.  A lowering's `stampCallModes`
-- decides every mode it returns, and an emitter's own rewrites read none.  A
-- head that is an application is merged into the new node, and no arguments
-- leave the head as it is.
export
mkApp : CExpr -> List CExpr -> CExpr
mkApp f [] = f
mkApp (CApp f args (CallSite _ _ loc)) more =
  CApp f (args ++ more) (CallSite CallDynamic False loc)
mkApp f args = CApp f args undecidedCall

export
undecidedCall : CallSite
undecidedCall = CallSite CallDynamic False noDeclLoc

-- the leading `$dict_*` parameters dict-passing prepended to a default's clause.
-- Lives here, not in `core_ir_lower`, so an analysis that only counts them does
-- not import the lowering and, through it, the interpreter.
export
leadingDictParams : List Pat -> Int
leadingDictParams ((PVar x _ _) :: rest) =
  if startsWith "$dict" x then 1 + leadingDictParams rest else 0
leadingDictParams _ = 0

-- The clause an impl entry's body is: its parameter patterns and its body.
export
entryParts : CImplEntry -> (List Pat, CExpr)
entryParts (CImplEntry _ _ _ (CImplTagged _ _ _ _ _ pats body)) = (pats, body)
entryParts (CImplEntry _ _ _ (CImplDefault _ _ _ _ _ pats body)) = (pats, body)

-- The expression an impl entry's body evaluates.
export
entryBody : CImplEntry -> CExpr
entryBody ent = snd (entryParts ent)

-- The method an impl entry defines.
export
entryMethod : CImplEntry -> String
entryMethod (CImplEntry m _ _ _) = m

-- The interface an impl entry belongs to.
export
entryIface : CImplEntry -> String
entryIface (CImplEntry _ _ _ (CImplTagged _ _ iface _ _ _ _)) = iface
entryIface (CImplEntry _ _ _ (CImplDefault iface _ _ _ _ _ _)) = iface

-- The head tag of the type an impl entry's instance is for.
export
entryTag : CImplEntry -> String
entryTag (CImplEntry _ _ _ (CImplTagged tag _ _ _ _ _ _)) = tag
entryTag (CImplEntry _ _ _ (CImplDefault _ tag _ _ _ _ _)) = tag

-- The canonical full-type key the entry's instance is filed under.
export
entryKey : CImplEntry -> String
entryKey (CImplEntry _ _ _ (CImplTagged _ key _ _ _ _ _)) = key
entryKey (CImplEntry _ _ _ (CImplDefault _ _ key _ _ _ _)) = key

-- The parameters an impl entry takes after its leading dictionaries: the arity
-- a call at its route is stamped against, and the one a package records for it.
export
entryValueArity : CImplEntry -> Int
entryValueArity entry =
  let (pats, _) = entryParts entry
  length pats - leadingDictParams pats

-- Injective (`lenKey`): the routing identity two entries share only when they
-- are one impl, exactly what an `RKey` route names.
export
entryIdentity : CImplEntry -> String
entryIdentity (CImplEntry _ _ _ (CImplTagged tag key iface _ _ _ _)) =
  lenKey tag ++ lenKey key ++ iface
entryIdentity (CImplEntry _ _ _ (CImplDefault iface tag key _ _ _ _)) =
  "\{lenKey tag}\{lenKey key}default \{iface}"

-- a record field assignment `field = expr`: label, declared ordinal (-1 = unstamped), expr
public export data CField = CField String Int CExpr

-- a match arm: pattern, guard qualifiers (fall through to next arm), body
public export data CArm =
  | CArm Pat (List CGuard) CExpr
  -- one further candidate of an or-pattern arm: its own or-pattern-free pattern
  -- and guards, sharing the body of the `CArm` at the given index of the same
  -- arm list (an earlier entry).  It binds the names that arm's pattern binds,
  -- under the same binder ids, so the shared body reads the same variables.
  | CArmAlt Pat (List CGuard) Int

public export data CGuard = CGBool CExpr | CGBind Pat CExpr

-- ── decision tree (§2.1 decision-tree match compilation) ───────────────────
-- A `CMatch`'s ordered arms re-test the scrutinee's fields once per clause; the
-- decision tree tests each field's head exactly once and routes to the matching
-- arm.  Driven by the SAME Maranget pattern matrix (specialize / default /
-- head-ctors) the exhaust stage uses — only the OUTPUT differs (a tree, not a
-- usefulness verdict).  Leaves carry an arm INDEX rather than inlined bindings:
-- the evaluator re-matches that one arm's pattern against the scrutinee to
-- recover its variable bindings (a single per-arm walk, vs the per-clause
-- re-walk the ordered arms do), so the tree itself only drives DISCRIMINATION
-- and needs no occurrence/binding bookkeeping.  Guard fall-through is preserved
-- by CTGuard: a failed guard resumes the ordered semantics over the matrix rows
-- below the guarded clause (its `fail` subtree, compiled at the same column
-- context, so it reads the same live sub-values).
public export data CTree =
  -- no arm matches → runtime error (mirrors falling off the ordered arms), raised
  -- as the site says
  | CTFail FailSite
  -- arm i matched unconditionally → re-match it for bindings, eval its body
  | CTLeaf Int
  -- arm i matched but is guarded → eval its guards; on guard failure → CTree
  | CTGuard Int CTree
  -- test the focus value's head: first matching branch wins (heads are
  -- disjoint), else the default subtree
  | CTSwitch (List CTBranch) CTree
  -- the focus column is all-wildcard (nothing to test) → discard it, continue
  | CTDrop CTree

-- Which runtime error a decision tree's miss raises, and where.  `NoArm` is an
-- explicit `match` falling off its arms (E-NONEXHAUSTIVE-MATCH, at the `match`
-- keyword); `LetRefuted` is a refutable `let` whose pattern missed (E-LET-REFUTE,
-- at the `let` keyword); `VariantMiss` is a named-field update `Con {..}` of a value
-- built by another constructor (E-VARIANT-UPDATE, at the update's base, naming the
-- constructor the update requires).  The placeholder span `noDeclLoc` means no location.
-- Two kinds of miss, not a success and a failure, so not a `Result`.
-- lint-disable-next-line rule-clone-type
public export data FailSite =
  | NoArm Loc
  | LetRefuted Loc
  | VariantMiss Loc String

-- one switch branch: the head to test the focus value against, and the subtree
-- taken when it matches (the head's fields become the new leading columns).
public export data CTBranch = CTBranch CHead CTree

-- a constructor / literal "head" a switch tests a runtime Value against.  It
-- carries just enough to (a) statically partition the pattern matrix and (b)
-- dynamically test + decompose the Value via eval.mdk's `matchPat` — so the
-- evaluator needs NO new value-decomposition code (lists are VList, tuples are
-- VTuple, bools VBool, unit VUnit — `matchPat` already knows each).
public export data CHead =
  | HCon String Int
  -- a named constructor (incl. True/False), with its arity
  | HTuple Int
  -- a tuple of the given arity
  | HCons
  -- list cons (arity 2: head element, tail list)
  | HNil
  -- empty list
  | HUnit
  -- the unit value
  | HLit Lit  -- a literal (Int/Float/String/Char), arity 0

-- one block statement (mirrors ast.DoStmt, post-desugar core subset)
public export data CStmt =
  | CSExpr CExpr
  -- `let [rec] pat = e`; the flag is `rec`, as on `CLet`
  | CSLet Bool Pat CExpr
  | CSAssign String CExpr

-- a let-group / top-level function binding: a name with one or more coalesced
-- clauses (multi-clause dispatch + guard fall-through stay structural — the
-- decision-tree compilation of these into a single match is a later 2.1 step).
-- The `Loc` is the first clause's site, which a call that no clause or guard
-- accepts reports; a synthesized binding carries `noDeclLoc`.  The `BinderId`
-- names the function's row in the program's binder table (`DeclFacts`), which
-- gives the type its body returns: the source function's own id (a coalesced
-- top-level function's first clause), or one `core_ir_lower` minted for a
-- binding it made up.
public export data CBind = CBind String (List CClause) Loc BinderId

-- a binding the compiler makes up, which has no source site.
export
synthBind : String -> List CClause -> CBind
synthBind name clauses = CBind name clauses noDeclLoc noBinderId

-- Trap-site literals carry a file and four range coordinates. Native and Wasm
-- pack the start into an Int; the VM interns the full range in its object. The
-- `$` makes it unspellable, so no user binder can hold or capture it.
export
siteSentinelName : String
siteSentinelName = "$site"

-- The heads the checker wraps around the body of a binding whose row is closed
-- and names a narrow authority the runtime holds calls to (`fileBoundExpr`,
-- `types/tc_elab.mdk`), each with the number the runtime knows the bound's kind
-- by (`enum mdk_bound_kind`, `runtime/medaka_runtime.h`).
export
runtimeBoundHeads : List (String, Int)
runtimeBoundHeads = [
  ("$withFileReadBound", 0),
  ("$withFileWriteBound", 1),
  ("$withExecBound", 2),
  ("$withNetBound", 3),
]

export
runtimeBoundKind : String -> Option Int
runtimeBoundKind name = lookupAssoc name runtimeBoundHeads

export
isRuntimeBoundHead : String -> Bool
isRuntimeBoundHead name = isSome (runtimeBoundKind name)

-- The head of `$isIntNum <method>`, whether the dictionary the method occurrence
-- dispatches through is `Num Int`'s (`core_opt_num_sites`).  An emitter reads the
-- occurrence's evidence and never its slot.
export
intNumTestName : String
intNumTestName = "$isIntNum"

-- The key of the prelude's `Num Int` instance.
export
intNumKey : String
intNumKey = "core::Num|Int|"

-- The key of the prelude's `Num Float` instance.
export
floatNumKey : String
floatNumKey = "core::Num|Float|"

-- A location that stands for entry [index] of the site table [table]: where a
-- body one unit hands another says its trap sites are.  The table is the
-- owning unit's, so the body's text holds no line of the module it came from
-- and a unit that inlines it is not lowered again when those lines move
-- (`tools.emit_units`).  The file of such a location starts with `@`, which no
-- source path does.
export
siteRef : String -> Int -> Loc
siteRef table index = Loc ("@" ++ table) index 0 0 0

-- The table and index a location stands for when it is a `siteRef`.
export
siteRefOf : Loc -> Option (String, Int)
siteRefOf (Loc file index _ _ _) =
  if startsWith "@" file then
    Some (stringSlice 1 (stringLength file) file, index)
  else
    None
public export data CClause = CClause (List Pat) CExpr

-- ── typeclass impls (slice 5) ───────────────────────────────────────────────
-- A lowered typeclass method binding — one impl-method clause, or one instance's
-- entry for an interface default it inherits.  The dispatch decision (concrete type-head
-- tag, dispatch positions, specificity score) is computed at lowering time from the
-- AST's iface + impl decls — exactly as eval.mdk's `declImplEntries` does — so the IR
-- stays Ty-free; only the method body is lowered to `CExpr`.  core_ir_eval turns each
-- entry into a tagged `VTypedImpl` and coalesces same-named candidates into the one
-- `VMulti` the arg-tag dispatcher (`applyValue`) consumes — identical to the AST
-- walker.  One entry PER CLAUSE (multi-clause impl methods coalesce into a VMulti
-- whose clauses fall through, mirroring the AST path).
-- CImplEntry: method name, specificity score, the method's declared value arity
-- (the arrows of its interface signature; an untyped lowering that cannot see
-- the interface gives the entry's own value arity), body.
-- CImplBody:
--   CImplTagged = a method the impl SUPPLIES (concrete type-head tag, the canonical
--     full-type impl key [for type-arg-distinct same-head dispatch, mirrors
--     eval.mdk's VTypedImpl `k`], the interface word (`route_key.ifaceWordOf`, the
--     same qualified word `CImplDefault` and `CMethod` carry), the emitted-symbol
--     words, dispatch positions, the clause's patterns, its lowered body).
--   CImplDefault = a slot the impl INHERITS from its interface's default body, one
--     entry per `InheritedDefault` row of the disposition table
--     (`types/disposition.mdk`): the interface word (`route_key.ifaceWordOf`,
--     the same word the instance's key carries in its first field), the
--     instance's head tag and canonical key, the dispatch positions, and the
--     default's body specialized to the instance (`core_ir_lower.specializeRow`:
--     a call on the receiver to another method of the interface goes straight to
--     the instance's own entry).  Its parameters are the default's method-level
--     dictionaries, then the RECEIVER -- the dictionary that selected this entry,
--     which every engine passes where a supplied method takes its instance's
--     `requires` -- then the value arguments.  It dispatches exactly like
--     the instance's own `CImplTagged` entries; an engine never chooses between two
--     defaults, because every inherited slot has its own entry.
public export data CImplEntry = CImplEntry String Int Int CImplBody
public export data CImplBody =
  | CImplTagged String String String ImplSym (List Int) (List Pat) CExpr
  | CImplDefault String String String ImplSym (List Int) (List Pat) CExpr

-- The emitted-symbol words of an impl entry, stamped once by
-- `core_ir_lower.stampImplSymbols` and read by both emitters, which only prefix
-- and join them.  Fields: the symbol tag (the encoded head tag when the entry is
-- the sole impl of (method, head), else the encoded canonical key -- the `<tag>` of
-- `mdk_impl_<tag>_<method>`), then, for an inherited
-- default only, the encoded interface word and the encoded instance key that
-- spell `mdk_default_<iface>_<method>_<key>`; both are "" on a supplied method.
-- `noImplSym` is the unstamped sentinel, which `core_validate` refuses.
public export data ImplSym = ImplSym String String String

export
noImplSym : ImplSym
noImplSym = ImplSym "" "" ""

-- ── programs ───────────────────────────────────────────────────────────────
-- The method-context table, the fifth field of `CProgram`: per interface method of the lowered declarations whose
-- own `=>` context has a slot, keyed by `ifaceMethodArityKey`, the
-- number of constraints in that context that mention a type variable.  It is read
-- off the declared signature, not the typechecker's evidence, so
-- `core_validate.validateMethodContexts` can hold a `CMethod`'s method routes and an
-- impl entry's leading dictionaries to it.

-- The identity-keyed lookup word for an interface method (#1450, #1668): the
-- interface's DECLARATION word and the method name, spliced.  It keys the
-- method-context table above and the lowering's declared-arity table, and both
-- backends read it.  `ifaceWordOf` never answers `""` (it falls back to the bare
-- interface name), so this word is never the absence-matches-absence hazard
-- `ifaceIdentity` carries.  `#` cannot occur in either half.
export
ifaceMethodArityKey : String -> String -> String
ifaceMethodArityKey ifaceWord mname = "\{ifaceWord}#\{mname}"

-- A lowered program: top-level function groups (coalesced multi-clause), the
-- constructor table (name → arity, for building VCon makers), the ctor→type map
-- eval needs for runtime type tags, (slice 5) the lowered typeclass
-- impl/default entries, the method-context table and the declaration facts.
-- Slice-1 programs carry an empty impl list.
public export data CProgram =
  CProgram (List CBind) (List (String, Int)) (List (String, String)) (List CImplEntry) (List (String, Int)) DeclFacts

-- The declaration facts a dictionary built at a site is held to
-- (`core_validate.validateDispatchEvidence`): each instance's `requires` count,
-- keyed by its canonical key word (`core_ir_lower.instanceReqCounts`), and each of
-- those instances' interfaces' direct superinterface count, keyed by interface
-- word (`disposition.ifaceSuperCount`).  A dictionary stores the supers, then the
-- requires.  Only an emitting lowering fills them; every other lowering carries
-- `noDeclFacts`.
--
-- `factBinders` is the program's binder table: one row per `BinderId` that a
-- binder pattern or a `CBind` in the program carries, in ordinal order, as the
-- typechecker published it (`types.runtime_types`) or as lowering minted it for a
-- binder of its own.  A binder pattern is a `PVar`, a `PAs`, or a record-pattern
-- pun; a `CBind`'s row also gives the type its body returns (`brReturns`).  The
-- table is a snapshot, so the program is self-contained: a consumer never reads
-- the typechecker's published table.  `core_validate.validateBinderStamps` refuses
-- a binder with no row and a function with no return type.
-- Signature facts use declaration identity; callback positions count only value
-- parameters, before dictionary passing adds leading parameters.
public export data MethodResultFact = MethodResultFact {
  iface : String,
  method : String,
  returnsHead : Bool,
  callbackPositions : List Int,
  valueArity : Int,
} deriving (Eq, Debug)

-- The entry properties physical emitters need. Lowering projects these from the
-- typechecker's published outcome, so Core does not depend on its representation.
public export data EntryFact = EntryFact {
  entryMainIsUnit : Bool,
  entryMainIsFloat : Bool,
}

-- A function or global value of a linked library, by its Core name: the module
-- that owns it, its physical arity (dictionaries, then values; 0 for a global
-- value) and how many of those parameters are leading dictionaries.
public export data LinkedBinding = LinkedBinding {
  lbName : String,
  lbOwner : String,
  lbArity : Int,
  lbDicts : Int,
} deriving (Eq, Debug)

-- One method of a linked instance and the value parameters its entry takes
-- after its leading dictionaries.
public export data LinkedMethod = LinkedMethod {
  lmMethod : String,
  lmArity : Int,
} deriving (Eq, Debug)

-- A dictionary a linked library owns: its instance key, its interface word,
-- the field counts of its dictionary `[hash | supers | slots | requires]`, and
-- each method entry it holds.
public export data LinkedInstance = LinkedInstance {
  liKey : String,
  liIface : String,
  liSupers : Int,
  liRequires : Int,
  liSlots : Int,
  liMethods : List LinkedMethod,
} deriving (Eq, Debug)

-- What a call of a trivial definition unfolds to (`core_opt_unfold`).
public export data Unfolding =
  -- a literal value: zero parameters
  | Literal Lit
  -- a nullary constructor, by its Core name: zero parameters
  | NullaryCtor String
  -- the one argument itself
  | Identity
  -- the head applied to the arguments, of which there are the arity
  | Forward Int UnfoldHead Loc
  -- Slot, inclusive Int lower bound, then the arity, head and forwarding site.
  | ForwardAtLeast Int Int Int UnfoldHead Loc
  -- The head receives one literal after the wrapper parameters.
  | ForwardWithLiteral Lit Int UnfoldHead Loc

-- A head an unfolding may carry: a name, or a method or constrained-function
-- occurrence, each as the Core node of that name holds it.
public export data UnfoldHead =
  | HeadVar String Addr
  | HeadMethod String MethodEvidence
  | HeadDict String (List Route)

-- A definition an unfolding stands for: a top-level binding by its Core name,
-- an impl entry by its method and its instance's route word.
public export data UnfoldTarget = TopLevel String | ImplEntry String String

-- A trivial definition of a linked library with its unfolding.
public export data LinkedUnfolding = LinkedUnfolding {
  luTarget : UnfoldTarget,
  luUnfolding : Unfolding,
}

-- What a program lowered without a library's bodies reads of that library: the
-- rows stand where the library's `CBind`s and impl entries would, for every
-- reader that needs an arity, a dictionary count, an instance or an unfolding.
-- The program's own binding of the same name wins over a row.  `linkedTables`
-- holds the rows' lookup tables, so a reader that runs once per pass does not
-- rebuild them; `linkedRowsOf` is the one constructor that builds them.
public export data LinkedRows = LinkedRows {
  linkedBindings : List LinkedBinding,
  linkedInstances : List LinkedInstance,
  linkedUnfoldings : List LinkedUnfolding,
  linkedTables : LinkedTables,
  -- The module the program is, when it is one unit of several, each emitted as
  -- its own object (`unitRows`): an instance it does not declare belongs to
  -- another unit, which may come after it, its symbols are named without
  -- regard to what the other units hold, and a function a pass makes in it
  -- carries its name (`unitTag`).
  linkedUnit : Option String,
  -- The functions and impl entries the units before this one expose, as their
  -- owners optimised them (`exposeBodies`).  A pass that copies a callee's
  -- body reads a callee its program does not hold from here, as GHC reads an
  -- unfolding from an interface (`linkedBody`, `linkedEntryBody`).
  linkedExposed : ExposedBodies,
}

-- The bodies other units expose to a unit: a function by its Core name, an
-- instance's entries of one method by `entryArityKey`, in clause order.  The
-- type is abstract, so `linkedBody` and `linkedEntryBody` are the only readers
-- of a body and each read is noted where the rows carry a note (`notingReads`).
-- A unit's key holds the bodies its lowering asked for, found or not, and no
-- other (`tools.emit_units`): a body read any other way would be one the key
-- does not hold.
export data ExposedBodies = ExposedBodies {
  exFunctions : OrdMap CBind,
  exEntries : OrdMap (List CImplEntry),
  exReads : Option BodyReads,
}

-- The names asked of `linkedBody`, the keys asked of `linkedEntryBody` and the
-- binders noted by `noteBinderAsked`.
data BodyReads = BodyReads {
  readFunctions : Ref (OrdMap Unit),
  readEntries : Ref (OrdMap Unit),
  readBinders : Ref (OrdMap Unit),
}

noBodies : ExposedBodies
noBodies = ExposedBodies {
  exFunctions = omEmpty,
  exEntries = omEmpty,
  exReads = None,
}

-- The rows' tables: each binding's physical arity and leading dictionary count
-- by Core name, each linked method entry's value arity by its group key
-- (`entryArityKey`), and each method's least entry value arity.
public export data LinkedTables = LinkedTables {
  ltArities : OrdMap Int,
  ltDicts : OrdMap Int,
  ltEntries : OrdMap Int,
  ltLeast : OrdMap Int,
}

-- [bindings], [instances] and [unfoldings] as linked rows, with their tables.
-- A name a later row repeats takes that row's counts.
export
linkedRowsOf : List LinkedBinding ->
  List LinkedInstance ->
  List LinkedUnfolding ->
  LinkedRows
linkedRowsOf bindings instances unfoldings =
  let byName =
    omFromPairs (map ((b : LinkedBinding) => (b.lbName, b)) bindings) omEmpty
  LinkedRows {
    linkedBindings = bindings,
    linkedInstances = instances,
    linkedUnfoldings = unfoldings,
    linkedTables = LinkedTables {
      ltArities = omMapValues ((b : LinkedBinding) => b.lbArity) byName,
      ltDicts = omMapValues ((b : LinkedBinding) => b.lbDicts) byName,
      ltEntries = omFromPairs (flatMap linkedEntryRows instances) omEmpty,
      ltLeast = fold leastLinkedArity omEmpty instances,
    },
    linkedUnit = None,
    linkedExposed = noBodies,
  }

-- [rows] with the functions [binds] and the impl entries [entries] exposed.
export
exposeBodies : LinkedRows -> List CBind -> List CImplEntry -> LinkedRows
exposeBodies rows binds entries =
  let exposed = rows.linkedExposed
  { rows |
    linkedExposed = { exposed |
      exFunctions =
        omFromPairs
          (map ((b@(CBind name _ _ _)) => (name, b)) binds)
          exposed.exFunctions,
      exEntries =
        fold
          (acc ent =>
            let key = entryArityKey (entryMethod ent) (entryKey ent)
            omInsert key (optionOr [] (omLookup key acc) ++ [ent]) acc)
          exposed.exEntries
          entries,
    },
  }

-- [rows] noting every body asked of them from here on.
export
notingReads : LinkedRows -> LinkedRows
notingReads rows =
  let exposed = rows.linkedExposed
  { rows |
    linkedExposed = { exposed |
      exReads = Some BodyReads {
        readFunctions = Ref omEmpty,
        readEntries = Ref omEmpty,
        readBinders = Ref omEmpty,
      },
    },
  }

-- The function names and the entry keys asked of [rows] since `notingReads`,
-- each in order; none of either where the rows carry no note.
export
bodyReads : LinkedRows -> (List String, List String)
bodyReads rows = match rows.linkedExposed.exReads
  Some reads => (omKeys !reads.readFunctions, omKeys !reads.readEntries)
  None => ([], [])

-- The bodies [rows] gave since `notingReads`: each function asked for that a
-- unit exposes, and the entries under each key asked for.
export
bodiesRead : LinkedRows -> (List CBind, List CImplEntry)
bodiesRead rows =
  let exposed = rows.linkedExposed
  let (functions, entries) = bodyReads rows
  (
    filterMap (name => omLookup name exposed.exFunctions) functions,
    flatMap (key => optionOr [] (omLookup key exposed.exEntries)) entries,
  )

-- Note that a pass asked whether the local binder [name] spells a head of an
-- unfolding the rows hold (`core_opt_unfold.renameCapturingLocals`).  That
-- pass reads every unfolding a unit sees, where every other reader of a row
-- asks by a name the program holds: the binders it asks about are what a
-- unit's key holds of the heads (`tools.emit_units`).
export
noteBinderAsked : LinkedRows -> String -> Unit
noteBinderAsked rows name =
  noteRead
    (map (reads => (reads : BodyReads).readBinders) rows.linkedExposed.exReads)
    name

-- The binders noted by `noteBinderAsked` since `notingReads`, in name order.
export
bindersAsked : LinkedRows -> List String
bindersAsked rows = match rows.linkedExposed.exReads
  Some reads => omKeys !reads.readBinders
  None => []

-- The body another unit exposes for the function [f], when one does.
export
linkedBody : LinkedRows -> String -> Option CBind
linkedBody rows f =
  let exposed = rows.linkedExposed
  noteRead (map (reads => (reads : BodyReads).readFunctions) exposed.exReads) f
  omLookup f exposed.exFunctions

-- The entries another unit exposes under the key [key] (`entryArityKey`), in
-- clause order, when one does.
export
linkedEntryBody : LinkedRows -> String -> Option (List CImplEntry)
linkedEntryBody rows key =
  let exposed = rows.linkedExposed
  noteRead (map (reads => (reads : BodyReads).readEntries) exposed.exReads) key
  omLookup key exposed.exEntries

-- Whether a reader may skip its reads: no unit exposes a body, and the reads
-- are not noted.  A reader that skips them under `notingReads` would leave
-- out of the note the names it would have asked for, and a body that came to
-- be exposed under one of them would then go unseen by the note's user.
export
exposesNothing : LinkedRows -> Bool
exposesNothing rows =
  isNone rows.linkedExposed.exReads
    && omSize rows.linkedExposed.exFunctions == 0
    && omSize rows.linkedExposed.exEntries == 0

noteRead : Option (Ref (OrdMap Unit)) -> String -> Unit
noteRead None _ = ()
noteRead (Some asked) name =
  if omHasKey name !asked then () else asked := omInsert name () !asked

-- [rows] for the unit that module [mid] is (`LinkedRows.linkedUnit`).
export
unitRows : String -> LinkedRows -> LinkedRows
unitRows mid rows = { rows | linkedUnit = Some mid }

-- What the name of a function a pass makes ends with: nothing in a whole
-- program, and the unit's module in a unit.  Two units that make a copy of
-- one function each define their own, as two GHC modules each define their
-- own specialization of an imported function.
export
unitTag : LinkedRows -> String
unitTag rows = match rows.linkedUnit
  Some mid => "$unit$\{mid}"
  None => ""

-- Later bindings shadow earlier counts just as in linkedRowsOf. The package
-- supplies the instance tables for every input in the session.
export
extendLinkedBindings : LinkedRows -> List LinkedBinding -> LinkedRows
extendLinkedBindings rows bindings =
  let add tables row =
    let (arities, dicts) = tables
    let b : LinkedBinding = row
    (omInsert b.lbName b.lbArity arities, omInsert b.lbName b.lbDicts dicts)
  let tables = rows.linkedTables
  let (arities, dicts) = fold add (tables.ltArities, tables.ltDicts) bindings
  { rows |
    linkedBindings = rows.linkedBindings ++ bindings,
    linkedTables = { tables | ltArities = arities, ltDicts = dicts },
  }

-- [rows] with [instances] after its own. A key or method a later row repeats
-- takes that row's counts, as in `linkedRowsOf`.
export
extendLinkedInstances : LinkedRows -> List LinkedInstance -> LinkedRows
extendLinkedInstances rows instances =
  let tables = rows.linkedTables
  { rows |
    linkedInstances = rows.linkedInstances ++ instances,
    linkedTables = { tables |
      ltEntries =
        omFromPairs (flatMap linkedEntryRows instances) tables.ltEntries,
      ltLeast = fold leastLinkedArity tables.ltLeast instances,
    },
  }

export
noLinkedRows : LinkedRows
noLinkedRows = linkedRowsOf [] [] []

-- The table key of an impl group: its method and its instance key, injectively.
export
entryArityKey : String -> String -> String
entryArityKey method key = lenKey method ++ key

-- The word of the interface an instance key names: the key's first field
-- (`route_key.implRouteKeyWord`), which `CImplTagged` and `CImplDefault` also
-- carry.
export
ifaceWordOfKey : String -> String
ifaceWordOfKey key = match splitOnChar '|' key
  w :: _ => w
  [] => key

-- Each method of a linked instance by its group key, with its value arity.
linkedEntryRows : LinkedInstance -> List (String, Int)
linkedEntryRows inst =
  map
    ((m : LinkedMethod) => (entryArityKey m.lmMethod inst.liKey, m.lmArity))
    inst.liMethods

leastLinkedArity : OrdMap Int -> LinkedInstance -> OrdMap Int
leastLinkedArity acc inst =
  fold
    (least (m : LinkedMethod) =>
      omInsert
        m.lmMethod
        (match omLookup m.lmMethod least
          Some k => min k m.lmArity
          None => m.lmArity)
        least)
    acc
    inst.liMethods

-- `factInitOrder` is the typechecker's per-module initialisation order
-- (`ProgramFacts.pfInitOrders`) in lowered Core names: one row per module, in
-- drive order, each listing the module's value binds Core holds.  `None` means
-- the program was not typechecked, so no order was carried.
-- `factLinked` holds the rows of the libraries the program links instead of
-- lowering (`noLinkedRows` when it lowered everything it runs).
-- `factConstructors` is the plan of the program's constructor lists, when its
-- lowering made one (`ir.constructor_facts.withConstructorPlan`).  A unit's
-- lists hold every constructor of every module it sees, and each pass and each
-- backend plan reads their facts.
public export data DeclFacts = DeclFacts {
  factSymbolOrigins : Option CoreSymbolOrigins,
  factInitOrder : Option (List (String, List String)),
  factManifests : List CapabilityManifest,
  factRequires : List (String, Int),
  factSupers : List (String, Int),
  factBinders : List BinderRow,
  factMethodResults : List MethodResultFact,
  factEntryOutcome : Option EntryFact,
  factExterns : OrdMap ExternDeclFact,
  factLinked : LinkedRows,
  factConstructors : Option PlannedConstructors,
}

-- A program's constructor tables as one plan (`ir.constructor_facts`): the
-- arity, the type and the position in it of each constructor, each type's
-- constructors in order, and the types in the order the program names them.
public export data ConstructorFacts = ConstructorFacts {
  arities : OrdMap Int,
  owners : OrdMap String,
  rosters : OrdMap (List String),
  ordinals : OrdMap Int,
  typeOrder : List String,
}

-- Constructor facts with the two lists of a `CProgram` they were planned from.
-- They are the facts of any program that holds equal lists, and of no other.
public export data PlannedConstructors = PlannedConstructors {
  plannedArities : List (String, Int),
  plannedTypes : List (String, String),
  plannedFacts : ConstructorFacts,
}

export
noDeclFacts : DeclFacts
noDeclFacts = DeclFacts {
  factSymbolOrigins = None,
  factInitOrder = None,
  factRequires = [],
  factSupers = [],
  factBinders = [],
  factMethodResults = [],
  factEntryOutcome = None,
  factExterns = omEmpty,
  factManifests = [],
  factLinked = noLinkedRows,
  factConstructors = None,
}

-- [facts] carrying [rows], with each linked instance's `requires` count and its
-- interface's super count added to `factRequires` and `factSupers`, so every
-- reader of those tables holds a dictionary of a linked instance to the same
-- counts.  A key or word the program's own facts already count keeps its count.
export
withLinkedRows : LinkedRows -> DeclFacts -> DeclFacts
withLinkedRows rows facts =
  let requireCounts = omFromPairs facts.factRequires omEmpty
  let superCounts = omFromPairs facts.factSupers omEmpty
  { facts |
    factLinked = rows,
    factRequires =
      facts.factRequires
        ++ newPairs
          requireCounts
          (map
            ((i : LinkedInstance) => (i.liKey, i.liRequires))
            rows.linkedInstances),
    factSupers =
      facts.factSupers
        ++ newPairs
          superCounts
          (map
            ((i : LinkedInstance) => (i.liIface, i.liSupers))
            rows.linkedInstances),
  }

-- The pairs of [rows] whose key neither [known] nor an earlier pair has.
newPairs : OrdMap Int -> List (String, Int) -> List (String, Int)
newPairs _ [] = []
newPairs known ((k, n) :: rest) = match omLookup k known
  Some _ => newPairs known rest
  None => (k, n) :: newPairs (omInsert k n known) rest

-- Whether the Core function [name] is the source `main` of some module, by its
-- origin row: a `main` in any module is never initialised (spec rule I4).
export
isModuleMain : DeclFacts -> String -> Bool
isModuleMain facts name = match originOf facts name
  Some (ModuleOrigin _ "main") => True
  _ => False

-- The module whose source declares the Core function [name]: the id of its
-- `ModuleOrigin`, and `""` for every other origin and for a function with none.
export
originModule : DeclFacts -> String -> String
originModule facts name = match originOf facts name
  Some (ModuleOrigin mid _) => mid
  _ => ""

-- The origin of the Core function [name], when the facts record one.
export
originOf : DeclFacts -> String -> Option SymbolOrigin
originOf facts name = do
  symbols <- facts.factSymbolOrigins
  omLookup name symbols.functions

-- The id of the module whose source declares the impl filed under the instance
-- key [key], when the facts record one.
export
implOwner : DeclFacts -> String -> Option String
implOwner facts key = do
  symbols <- facts.factSymbolOrigins
  omLookup key symbols.impls

-- ── binder walk ──────────────────────────────────────────────────────────────
-- One traversal of every binder in a program, in a fixed order, with the id each
-- is given by [visit]: first every binder pattern, then every named function
-- (`CBind`), each in program order.  It serves lowering (which mints and
-- snapshots), the s-expression printer (which lists the ids in walk order) and
-- the parser (which hands them back in the same order), so the three cannot
-- disagree about which occurrence is which.
--
-- [visit] gets what kind of binder it is, the binder's name and its id.
export type BinderVisit = BinderSite -> String -> BinderId -> BinderId

-- A binder pattern carries the expression a `let` binds it to (`None` for a
-- parameter, an arm pattern or anything nested in a pattern); a function carries
-- its clauses.  These are two kinds of binder, not a success and a failure, so
-- `Result` cannot stand in for it.
-- lint-disable-next-line rule-clone-type
public export data BinderSite =
  | PatternBinder (Option CExpr)
  | FunctionBinder (List CClause)

-- Which binders one walk visits.  The function pass rebuilds the same tree but
-- leaves every pattern as it is.
data BinderPass = PatternPass | FunctionPass

-- The runtime type a bound expression states for itself, if it does.  An integer
-- literal does not: it is written the same at every numeric type.
export
obviousRuntimeType : CExpr -> Option RuntimeType
obviousRuntimeType (CLit (LInt _)) = None
obviousRuntimeType (CLit l) = Some (litRuntimeType l)
obviousRuntimeType (CTuple _) = Some RTCon
obviousRuntimeType (CList _) = Some RTCon
obviousRuntimeType (CStatic e) = obviousRuntimeType e
obviousRuntimeType _ = None

-- The expression a `CStatic` marks; any other expression as it is.
export
unwrapStatic : CExpr -> CExpr
unwrapStatic (CStatic e) = e
unwrapStatic e = e

-- An Int in [-i31Bound, i31Bound) is an unboxed Wasm i31 immediate; one
-- outside it boxes.  The Wasm backend's literal emission and the static-data
-- marker both depend on this range, so they must agree on it.  The marker
-- takes the open interval (-i31Bound, i31Bound): one value narrower, which is
-- conservative.
export
i31Bound : Int
i31Bound = 1073741824

export
litRuntimeType : Lit -> RuntimeType
litRuntimeType (LInt _) = RTInt
litRuntimeType (LFloat _) = RTFloat
litRuntimeType (LString _) = RTString
litRuntimeType (LChar _) = RTChar
litRuntimeType (LByte _) = RTU8
litRuntimeType (LBool _) = RTBool
litRuntimeType LUnit = RTUnit
litRuntimeType (LU64 _ _) = RTU64
litRuntimeType (LI64 _ _) = RTI64

export
mapProgramBinders : BinderVisit -> CProgram -> CProgram
mapProgramBinders f prog =
  mapProgramPass FunctionPass f (mapProgramPass PatternPass f prog)

mapProgramPass : BinderPass -> BinderVisit -> CProgram -> CProgram
mapProgramPass pass f (CProgram binds ctorArs ctorTypes impls mctx facts) =
  let w = BinderWalk pass f
  CProgram
    (map (mapBindBinders w) binds)
    ctorArs
    ctorTypes
    (map (mapEntryBinders w) impls)
    mctx
    facts

data BinderWalk = BinderWalk BinderPass BinderVisit

-- [prog] with [rows] as its binder table.
export
withBinderRows : List BinderRow -> CProgram -> CProgram
withBinderRows rows (CProgram groups ctorArs ctorTypes impls mctx facts) = CProgram
  groups
  ctorArs
  ctorTypes
  impls
  mctx
  DeclFacts {
    factSymbolOrigins = facts.factSymbolOrigins,
    factInitOrder = facts.factInitOrder,
    factRequires = facts.factRequires,
    factSupers = facts.factSupers,
    factBinders = rows,
    factMethodResults = facts.factMethodResults,
    factEntryOutcome = facts.factEntryOutcome,
    factExterns = facts.factExterns,
    factManifests = facts.factManifests,
    factLinked = facts.factLinked,
    factConstructors = facts.factConstructors,
  }

-- Every binder id of [prog], in walk order.
export
programBinderIds : CProgram -> List BinderId
programBinderIds prog =
  let seen = Ref []
  let _ =
    mapProgramBinders
      (_ _ bid =>
        seen := bid :: !seen
        bid)
      prog
  reverseL !seen

mapEntryBinders : BinderWalk -> CImplEntry -> CImplEntry
mapEntryBinders f (CImplEntry m s d (CImplTagged tag key iface sym pos pats body)) =
  let pats2 = map (mapPatBinders f None) pats
  CImplEntry
    m
    s
    d
    (CImplTagged tag key iface sym pos pats2 (mapExprBinders f body))
mapEntryBinders f (CImplEntry m s d (CImplDefault w tag key sym pos pats body)) =
  let pats2 = map (mapPatBinders f None) pats
  CImplEntry
    m
    s
    d
    (CImplDefault w tag key sym pos pats2 (mapExprBinders f body))

mapBindBinders : BinderWalk -> CBind -> CBind
mapBindBinders w (CBind name clauses site bid) =
  let clauses2 = map (mapClauseBinders w) clauses
  let bid2 = match w
    BinderWalk FunctionPass f => f (FunctionBinder clauses2) name bid
    BinderWalk PatternPass _ => bid
  CBind name clauses2 site bid2

mapClauseBinders : BinderWalk -> CClause -> CClause
mapClauseBinders f (CClause pats body) =
  let pats2 = map (mapPatBinders f None) pats
  CClause pats2 (mapExprBinders f body)

mapPatBinders : BinderWalk -> Option CExpr -> Pat -> Pat
mapPatBinders (BinderWalk FunctionPass _) _ p = p
mapPatBinders (BinderWalk PatternPass f) hint (PVar x l bid) =
  PVar x l (f (PatternBinder hint) x bid)
mapPatBinders _ _ PWild = PWild
mapPatBinders _ _ (PLit l) = PLit l
mapPatBinders f _ (PCon c org ps) = PCon c org (map (mapPatBinders f None) ps)
mapPatBinders f _ (PCons a b) =
  let a2 = mapPatBinders f None a
  PCons a2 (mapPatBinders f None b)
mapPatBinders f _ (PTuple ps) = PTuple (map (mapPatBinders f None) ps)
mapPatBinders f _ (PList ps) = PList (map (mapPatBinders f None) ps)
mapPatBinders (w@(BinderWalk _ f)) _ (PAs x l bid p) =
  let bid2 = f (PatternBinder None) x bid
  PAs x l bid2 (mapPatBinders w None p)
mapPatBinders _ _ (PRng lo hi incl) = PRng lo hi incl
mapPatBinders f _ (POr ps) = POr (map (mapPatBinders f None) ps)
mapPatBinders f _ (PRec name org fields rest) =
  PRec name org (map (mapRecFieldBinders f) fields) rest
mapPatBinders f own (PLoc _ p) = mapPatBinders f own p
mapPatBinders f _ (PAnn p t) = PAnn (mapPatBinders f None p) t

mapRecFieldBinders : BinderWalk -> RecPatField -> RecPatField
mapRecFieldBinders (BinderWalk _ f) (RecPatField n l bid None) =
  RecPatField n l (f (PatternBinder None) n bid) None
mapRecFieldBinders f (RecPatField n l bid (Some p)) =
  RecPatField n l bid (Some (mapPatBinders f None p))

mapExprBinders : BinderWalk -> CExpr -> CExpr
mapExprBinders _ (CLit l) = CLit l
mapExprBinders _ (CVar x addr) = CVar x addr
mapExprBinders f (CApp h args site) =
  let h2 = mapExprBinders f h
  CApp h2 (map (mapExprBinders f) args) site
mapExprBinders f (CLam pats body) =
  let pats2 = map (mapPatBinders f None) pats
  CLam pats2 (mapExprBinders f body)
mapExprBinders f (CLet recF pat rhs body) =
  let pat2 = mapPatBinders f (Some rhs) pat
  let rhs2 = mapExprBinders f rhs
  CLet recF pat2 rhs2 (mapExprBinders f body)
mapExprBinders f (CLetGroup binds body) =
  let binds2 = map (mapBindBinders f) binds
  CLetGroup binds2 (mapExprBinders f body)
mapExprBinders f (CMatch scrut arms) =
  let scrut2 = mapExprBinders f scrut
  CMatch scrut2 (map (mapArmBinders f) arms)
mapExprBinders f (CDecision scrut arms tree) =
  let scrut2 = mapExprBinders f scrut
  CDecision scrut2 (map (mapArmBinders f) arms) tree
mapExprBinders f (CIf c t e) =
  let c2 = mapExprBinders f c
  let t2 = mapExprBinders f t
  CIf c2 t2 (mapExprBinders f e)
mapExprBinders f (CBinPrim op l r tag site) =
  let l2 = mapExprBinders f l
  CBinPrim op l2 (mapExprBinders f r) tag site
mapExprBinders f (CUnOp op x tag loc) = CUnOp op (mapExprBinders f x) tag loc
mapExprBinders f (CTuple es) = CTuple (map (mapExprBinders f) es)
mapExprBinders f (CList es) = CList (map (mapExprBinders f) es)
mapExprBinders f (CRecord name fields) =
  CRecord name (map (mapFieldBinders f) fields)
mapExprBinders f (CFieldAccess x label name ord) =
  CFieldAccess (mapExprBinders f x) label name ord
mapExprBinders f (CRecordUpdate name base fields) =
  let base2 = mapExprBinders f base
  CRecordUpdate name base2 (map (mapFieldBinders f) fields)
mapExprBinders f (CVariantUpdate con base fields) =
  let base2 = mapExprBinders f base
  CVariantUpdate con base2 (map (mapFieldBinders f) fields)
mapExprBinders f (CArray es) = CArray (map (mapExprBinders f) es)
mapExprBinders f (CRangeList lo hi incl) =
  let lo2 = mapExprBinders f lo
  CRangeList lo2 (mapExprBinders f hi) incl
mapExprBinders f (CRangeArray lo hi incl) =
  let lo2 = mapExprBinders f lo
  CRangeArray lo2 (mapExprBinders f hi) incl
mapExprBinders f (CBlock stmts) = CBlock (map (mapStmtBinders f) stmts)
mapExprBinders _ (CMethod name ev) = CMethod name ev
mapExprBinders _ (CDict name rs) = CDict name rs
mapExprBinders f (CStatic e) = CStatic (mapExprBinders f e)

mapFieldBinders : BinderWalk -> CField -> CField
mapFieldBinders f (CField k o e) = CField k o (mapExprBinders f e)

mapArmBinders : BinderWalk -> CArm -> CArm
mapArmBinders f (CArm pat guards body) =
  let pat2 = mapPatBinders f None pat
  let guards2 = map (mapGuardBinders f) guards
  CArm pat2 guards2 (mapExprBinders f body)
mapArmBinders f (CArmAlt pat guards owner) =
  let pat2 = mapPatBinders f None pat
  CArmAlt pat2 (map (mapGuardBinders f) guards) owner

mapGuardBinders : BinderWalk -> CGuard -> CGuard
mapGuardBinders f (CGBool c) = CGBool (mapExprBinders f c)
mapGuardBinders f (CGBind pat e) =
  let pat2 = mapPatBinders f None pat
  CGBind pat2 (mapExprBinders f e)

mapStmtBinders : BinderWalk -> CStmt -> CStmt
mapStmtBinders f (CSExpr e) = CSExpr (mapExprBinders f e)
mapStmtBinders f (CSLet recF pat e) =
  let pat2 = mapPatBinders f (Some e) pat
  CSLet recF pat2 (mapExprBinders f e)
mapStmtBinders f (CSAssign x e) = CSAssign x (mapExprBinders f e)
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("types" "symbol_origins") ((mem "CoreSymbolOrigins" false) (mem "SymbolOrigin" true))))
(DUse false (UseGroup ("frontend" "route") ((mem "instanceRoute" false) (mem "foldRoutes" false))))
(DUse false (UseGroup ("types" "capability_manifest") ((mem "CapabilityManifest" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Lit" true) (mem "Loc" true) (mem "Pat" true) (mem "RecPatField" true) (mem "Addr" false) (mem "Route" true) (mem "BinderId" true) (mem "noDeclLoc" false) (mem "noBinderId" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromPairs" false) (mem "omInsert" false) (mem "omLookup" false) (mem "omMapValues" false) (mem "omKeys" false) (mem "omSize" false) (mem "omHasKey" false))))
(DUse false (UseGroup ("ir" "extern_types") ((mem "ExternDeclFact" false))))
(DUse false (UseGroup ("types" "runtime_types") ((mem "BinderRow" true) (mem "RuntimeType" true))))
(DUse false (UseGroup ("support" "util") ((mem "lenKey" false) (mem "lookupAssoc" false) (mem "reverseL" false) (mem "splitOnChar" false) (mem "startsWith" false))))
(DData Public "CExpr" () ((variant "CLit" (ConPos (TyCon "Lit"))) (variant "CVar" (ConPos (TyCon "String") (TyCon "Addr"))) (variant "CApp" (ConPos (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "CExpr")) (TyCon "CallSite"))) (variant "CLam" (ConPos (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "CExpr"))) (variant "CLet" (ConPos (TyCon "Bool") (TyCon "Pat") (TyCon "CExpr") (TyCon "CExpr"))) (variant "CLetGroup" (ConPos (TyApp (TyCon "List") (TyCon "CBind")) (TyCon "CExpr"))) (variant "CMatch" (ConPos (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "CArm")))) (variant "CDecision" (ConPos (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "CArm")) (TyCon "CTree"))) (variant "CIf" (ConPos (TyCon "CExpr") (TyCon "CExpr") (TyCon "CExpr"))) (variant "CBinPrim" (ConPos (TyCon "String") (TyCon "CExpr") (TyCon "CExpr") (TyCon "String") (TyCon "Loc"))) (variant "CUnOp" (ConPos (TyCon "String") (TyCon "CExpr") (TyCon "String") (TyCon "Loc"))) (variant "CTuple" (ConPos (TyApp (TyCon "List") (TyCon "CExpr")))) (variant "CList" (ConPos (TyApp (TyCon "List") (TyCon "CExpr")))) (variant "CRecord" (ConPos (TyCon "String") (TyApp (TyCon "List") (TyCon "CField")))) (variant "CFieldAccess" (ConPos (TyCon "CExpr") (TyCon "String") (TyCon "String") (TyCon "Int"))) (variant "CRecordUpdate" (ConPos (TyCon "String") (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "CField")))) (variant "CVariantUpdate" (ConPos (TyCon "String") (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "CField")))) (variant "CArray" (ConPos (TyApp (TyCon "List") (TyCon "CExpr")))) (variant "CRangeList" (ConPos (TyCon "CExpr") (TyCon "CExpr") (TyCon "Bool"))) (variant "CRangeArray" (ConPos (TyCon "CExpr") (TyCon "CExpr") (TyCon "Bool"))) (variant "CBlock" (ConPos (TyApp (TyCon "List") (TyCon "CStmt")))) (variant "CMethod" (ConPos (TyCon "String") (TyCon "MethodEvidence"))) (variant "CDict" (ConPos (TyCon "String") (TyApp (TyCon "List") (TyCon "Route")))) (variant "CStatic" (ConPos (TyCon "CExpr")))) ())
(DData Public "MethodEvidence" () ((variant "MethodEvidence" (ConNamed (field "meIface" (TyCon "String")) (field "meArity" (TyCon "Int")) (field "meDispatch" (TyCon "Route")) (field "mePrereqs" (TyApp (TyCon "List") (TyCon "Route"))) (field "meContext" (TyApp (TyCon "List") (TyCon "Route")))))) ())
(DTypeSig true "givenNames" (TyFun (TyApp (TyCon "List") (TyCon "Route")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "givenNames" ((PVar "routes")) (ELetGroup ((lgb "noteGiven" (clause ((PVar "names") (PCon "RDict" (PVar "d"))) (EBinOp "::" (EVar "d") (EVar "names"))) (clause ((PVar "names") (PCon "RDictFwd" (PVar "d"))) (EBinOp "::" (EVar "d") (EVar "names"))) (clause ((PVar "names") (PCon "RKey" PWild PWild PWild PWild)) (EVar "names")) (clause ((PVar "names") (PCon "RProj" PWild PWild)) (EVar "names")) (clause ((PVar "names") (PCon "RNone")) (EVar "names")) (clause ((PVar "names") (PCon "RScalar" PWild)) (EVar "names")))) (EApp (EVar "reverseL") (EApp (EApp (EApp (EVar "foldRoutes") (EVar "noteGiven")) (EListLit)) (EVar "routes")))))
(DTypeSig true "isGivenRooted" (TyFun (TyCon "Route") (TyCon "Bool")))
(DFunDef false "isGivenRooted" ((PCon "RDict" PWild)) (EVar "True"))
(DFunDef false "isGivenRooted" ((PCon "RDictFwd" PWild)) (EVar "True"))
(DFunDef false "isGivenRooted" ((PCon "RProj" PWild PWild)) (EVar "True"))
(DFunDef false "isGivenRooted" ((PCon "RKey" PWild PWild PWild PWild)) (EVar "False"))
(DFunDef false "isGivenRooted" ((PCon "RNone")) (EVar "False"))
(DFunDef false "isGivenRooted" ((PCon "RScalar" PWild)) (EVar "False"))
(DTypeSig true "instanceWord" (TyFun (TyCon "Route") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "instanceWord" ((PCon "RKey" PWild (PVar "word") PWild PWild)) (EApp (EVar "Some") (EVar "word")))
(DFunDef false "instanceWord" (PWild) (EVar "None"))
(DTypeSig true "receiverEvidence" (TyFun (TyCon "MethodEvidence") (TyCon "Route")))
(DFunDef false "receiverEvidence" ((PCon "MethodEvidence" PWild PWild (PCon "RKey" PWild (PVar "word") PWild (PVar "sups")) (PVar "prereqs") PWild)) (EApp (EApp (EApp (EVar "instanceRoute") (EVar "word")) (EVar "prereqs")) (EVar "sups")))
(DFunDef false "receiverEvidence" ((PVar "ev")) (EFieldAccess (EVar "ev") "meDispatch"))
(DData Public "CallMode" () ((variant "CallExact" (ConPos)) (variant "CallPartial" (ConPos (TyCon "Int"))) (variant "CallOver" (ConPos (TyCon "Int"))) (variant "CallDynamic" (ConPos))) ())
(DData Public "CallSite" () ((variant "CallSite" (ConPos (TyCon "CallMode") (TyCon "Bool") (TyCon "Loc")))) ())
(DTypeSig true "mkApp" (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyCon "CExpr"))))
(DFunDef false "mkApp" ((PVar "f") (PList)) (EVar "f"))
(DFunDef false "mkApp" ((PCon "CApp" (PVar "f") (PVar "args") (PCon "CallSite" PWild PWild (PVar "loc"))) (PVar "more")) (EApp (EApp (EApp (EVar "CApp") (EVar "f")) (EBinOp "++" (EVar "args") (EVar "more"))) (EApp (EApp (EApp (EVar "CallSite") (EVar "CallDynamic")) (EVar "False")) (EVar "loc"))))
(DFunDef false "mkApp" ((PVar "f") (PVar "args")) (EApp (EApp (EApp (EVar "CApp") (EVar "f")) (EVar "args")) (EVar "undecidedCall")))
(DTypeSig true "undecidedCall" (TyCon "CallSite"))
(DFunDef false "undecidedCall" () (EApp (EApp (EApp (EVar "CallSite") (EVar "CallDynamic")) (EVar "False")) (EVar "noDeclLoc")))
(DTypeSig true "leadingDictParams" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int")))
(DFunDef false "leadingDictParams" ((PCons (PCon "PVar" (PVar "x") PWild PWild) (PVar "rest"))) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "$dict"))) (EVar "x")) (EBinOp "+" (ELit (LInt 1)) (EApp (EVar "leadingDictParams") (EVar "rest"))) (ELit (LInt 0))))
(DFunDef false "leadingDictParams" (PWild) (ELit (LInt 0)))
(DTypeSig true "entryParts" (TyFun (TyCon "CImplEntry") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "CExpr"))))
(DFunDef false "entryParts" ((PCon "CImplEntry" PWild PWild PWild (PCon "CImplTagged" PWild PWild PWild PWild PWild (PVar "pats") (PVar "body")))) (ETuple (EVar "pats") (EVar "body")))
(DFunDef false "entryParts" ((PCon "CImplEntry" PWild PWild PWild (PCon "CImplDefault" PWild PWild PWild PWild PWild (PVar "pats") (PVar "body")))) (ETuple (EVar "pats") (EVar "body")))
(DTypeSig true "entryBody" (TyFun (TyCon "CImplEntry") (TyCon "CExpr")))
(DFunDef false "entryBody" ((PVar "ent")) (EApp (EVar "snd") (EApp (EVar "entryParts") (EVar "ent"))))
(DTypeSig true "entryMethod" (TyFun (TyCon "CImplEntry") (TyCon "String")))
(DFunDef false "entryMethod" ((PCon "CImplEntry" (PVar "m") PWild PWild PWild)) (EVar "m"))
(DTypeSig true "entryIface" (TyFun (TyCon "CImplEntry") (TyCon "String")))
(DFunDef false "entryIface" ((PCon "CImplEntry" PWild PWild PWild (PCon "CImplTagged" PWild PWild (PVar "iface") PWild PWild PWild PWild))) (EVar "iface"))
(DFunDef false "entryIface" ((PCon "CImplEntry" PWild PWild PWild (PCon "CImplDefault" (PVar "iface") PWild PWild PWild PWild PWild PWild))) (EVar "iface"))
(DTypeSig true "entryTag" (TyFun (TyCon "CImplEntry") (TyCon "String")))
(DFunDef false "entryTag" ((PCon "CImplEntry" PWild PWild PWild (PCon "CImplTagged" (PVar "tag") PWild PWild PWild PWild PWild PWild))) (EVar "tag"))
(DFunDef false "entryTag" ((PCon "CImplEntry" PWild PWild PWild (PCon "CImplDefault" PWild (PVar "tag") PWild PWild PWild PWild PWild))) (EVar "tag"))
(DTypeSig true "entryKey" (TyFun (TyCon "CImplEntry") (TyCon "String")))
(DFunDef false "entryKey" ((PCon "CImplEntry" PWild PWild PWild (PCon "CImplTagged" PWild (PVar "key") PWild PWild PWild PWild PWild))) (EVar "key"))
(DFunDef false "entryKey" ((PCon "CImplEntry" PWild PWild PWild (PCon "CImplDefault" PWild PWild (PVar "key") PWild PWild PWild PWild))) (EVar "key"))
(DTypeSig true "entryValueArity" (TyFun (TyCon "CImplEntry") (TyCon "Int")))
(DFunDef false "entryValueArity" ((PVar "entry")) (EBlock (DoLet false false (PTuple (PVar "pats") PWild) (EApp (EVar "entryParts") (EVar "entry"))) (DoExpr (EBinOp "-" (EApp (EVar "length") (EVar "pats")) (EApp (EVar "leadingDictParams") (EVar "pats"))))))
(DTypeSig true "entryIdentity" (TyFun (TyCon "CImplEntry") (TyCon "String")))
(DFunDef false "entryIdentity" ((PCon "CImplEntry" PWild PWild PWild (PCon "CImplTagged" (PVar "tag") (PVar "key") (PVar "iface") PWild PWild PWild PWild))) (EBinOp "++" (EBinOp "++" (EApp (EVar "lenKey") (EVar "tag")) (EApp (EVar "lenKey") (EVar "key"))) (EVar "iface")))
(DFunDef false "entryIdentity" ((PCon "CImplEntry" PWild PWild PWild (PCon "CImplDefault" (PVar "iface") (PVar "tag") (PVar "key") PWild PWild PWild PWild))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "lenKey") (EVar "tag")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "lenKey") (EVar "key")))) (ELit (LString "default "))) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString ""))))
(DData Public "CField" () ((variant "CField" (ConPos (TyCon "String") (TyCon "Int") (TyCon "CExpr")))) ())
(DData Public "CArm" () ((variant "CArm" (ConPos (TyCon "Pat") (TyApp (TyCon "List") (TyCon "CGuard")) (TyCon "CExpr"))) (variant "CArmAlt" (ConPos (TyCon "Pat") (TyApp (TyCon "List") (TyCon "CGuard")) (TyCon "Int")))) ())
(DData Public "CGuard" () ((variant "CGBool" (ConPos (TyCon "CExpr"))) (variant "CGBind" (ConPos (TyCon "Pat") (TyCon "CExpr")))) ())
(DData Public "CTree" () ((variant "CTFail" (ConPos (TyCon "FailSite"))) (variant "CTLeaf" (ConPos (TyCon "Int"))) (variant "CTGuard" (ConPos (TyCon "Int") (TyCon "CTree"))) (variant "CTSwitch" (ConPos (TyApp (TyCon "List") (TyCon "CTBranch")) (TyCon "CTree"))) (variant "CTDrop" (ConPos (TyCon "CTree")))) ())
(DData Public "FailSite" () ((variant "NoArm" (ConPos (TyCon "Loc"))) (variant "LetRefuted" (ConPos (TyCon "Loc"))) (variant "VariantMiss" (ConPos (TyCon "Loc") (TyCon "String")))) ())
(DData Public "CTBranch" () ((variant "CTBranch" (ConPos (TyCon "CHead") (TyCon "CTree")))) ())
(DData Public "CHead" () ((variant "HCon" (ConPos (TyCon "String") (TyCon "Int"))) (variant "HTuple" (ConPos (TyCon "Int"))) (variant "HCons" (ConPos)) (variant "HNil" (ConPos)) (variant "HUnit" (ConPos)) (variant "HLit" (ConPos (TyCon "Lit")))) ())
(DData Public "CStmt" () ((variant "CSExpr" (ConPos (TyCon "CExpr"))) (variant "CSLet" (ConPos (TyCon "Bool") (TyCon "Pat") (TyCon "CExpr"))) (variant "CSAssign" (ConPos (TyCon "String") (TyCon "CExpr")))) ())
(DData Public "CBind" () ((variant "CBind" (ConPos (TyCon "String") (TyApp (TyCon "List") (TyCon "CClause")) (TyCon "Loc") (TyCon "BinderId")))) ())
(DTypeSig true "synthBind" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CClause")) (TyCon "CBind"))))
(DFunDef false "synthBind" ((PVar "name") (PVar "clauses")) (EApp (EApp (EApp (EApp (EVar "CBind") (EVar "name")) (EVar "clauses")) (EVar "noDeclLoc")) (EVar "noBinderId")))
(DTypeSig true "siteSentinelName" (TyCon "String"))
(DFunDef false "siteSentinelName" () (ELit (LString "$site")))
(DTypeSig true "runtimeBoundHeads" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))))
(DFunDef false "runtimeBoundHeads" () (EListLit (ETuple (ELit (LString "$withFileReadBound")) (ELit (LInt 0))) (ETuple (ELit (LString "$withFileWriteBound")) (ELit (LInt 1))) (ETuple (ELit (LString "$withExecBound")) (ELit (LInt 2))) (ETuple (ELit (LString "$withNetBound")) (ELit (LInt 3)))))
(DTypeSig true "runtimeBoundKind" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Int"))))
(DFunDef false "runtimeBoundKind" ((PVar "name")) (EApp (EApp (EVar "lookupAssoc") (EVar "name")) (EVar "runtimeBoundHeads")))
(DTypeSig true "isRuntimeBoundHead" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isRuntimeBoundHead" ((PVar "name")) (EApp (EVar "isSome") (EApp (EVar "runtimeBoundKind") (EVar "name"))))
(DTypeSig true "intNumTestName" (TyCon "String"))
(DFunDef false "intNumTestName" () (ELit (LString "$isIntNum")))
(DTypeSig true "intNumKey" (TyCon "String"))
(DFunDef false "intNumKey" () (ELit (LString "core::Num|Int|")))
(DTypeSig true "floatNumKey" (TyCon "String"))
(DFunDef false "floatNumKey" () (ELit (LString "core::Num|Float|")))
(DTypeSig true "siteRef" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "Loc"))))
(DFunDef false "siteRef" ((PVar "table") (PVar "index")) (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EBinOp "++" (ELit (LString "@")) (EVar "table"))) (EVar "index")) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))))
(DTypeSig true "siteRefOf" (TyFun (TyCon "Loc") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Int")))))
(DFunDef false "siteRefOf" ((PCon "Loc" (PVar "file") (PVar "index") PWild PWild PWild)) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "@"))) (EVar "file")) (EApp (EVar "Some") (ETuple (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 1))) (EApp (EVar "stringLength") (EVar "file"))) (EVar "file")) (EVar "index"))) (EVar "None")))
(DData Public "CClause" () ((variant "CClause" (ConPos (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "CExpr")))) ())
(DData Public "CImplEntry" () ((variant "CImplEntry" (ConPos (TyCon "String") (TyCon "Int") (TyCon "Int") (TyCon "CImplBody")))) ())
(DData Public "CImplBody" () ((variant "CImplTagged" (ConPos (TyCon "String") (TyCon "String") (TyCon "String") (TyCon "ImplSym") (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "CExpr"))) (variant "CImplDefault" (ConPos (TyCon "String") (TyCon "String") (TyCon "String") (TyCon "ImplSym") (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "CExpr")))) ())
(DData Public "ImplSym" () ((variant "ImplSym" (ConPos (TyCon "String") (TyCon "String") (TyCon "String")))) ())
(DTypeSig true "noImplSym" (TyCon "ImplSym"))
(DFunDef false "noImplSym" () (EApp (EApp (EApp (EVar "ImplSym") (ELit (LString ""))) (ELit (LString ""))) (ELit (LString ""))))
(DTypeSig true "ifaceMethodArityKey" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "ifaceMethodArityKey" ((PVar "ifaceWord") (PVar "mname")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "ifaceWord"))) (ELit (LString "#"))) (EApp (EVar "$core.display") (EVar "mname"))) (ELit (LString ""))))
(DData Public "CProgram" () ((variant "CProgram" (ConPos (TyApp (TyCon "List") (TyCon "CBind")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyApp (TyCon "List") (TyCon "CImplEntry")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyCon "DeclFacts")))) ())
(DData Public "MethodResultFact" () ((variant "MethodResultFact" (ConNamed (field "iface" (TyCon "String")) (field "method" (TyCon "String")) (field "returnsHead" (TyCon "Bool")) (field "callbackPositions" (TyApp (TyCon "List") (TyCon "Int"))) (field "valueArity" (TyCon "Int"))))) ())
(DImpl true "Eq" ((TyCon "MethodResultFact")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "MethodResultFact" ((rf "iface" (PVar "$der$a0")) (rf "method" (PVar "$der$a1")) (rf "returnsHead" (PVar "$der$a2")) (rf "callbackPositions" (PVar "$der$a3")) (rf "valueArity" (PVar "$der$a4"))) false) (PRec "MethodResultFact" ((rf "iface" (PVar "$der$b0")) (rf "method" (PVar "$der$b1")) (rf "returnsHead" (PVar "$der$b2")) (rf "callbackPositions" (PVar "$der$b3")) (rf "valueArity" (PVar "$der$b4"))) false)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a4")) (EVar "$der$b4"))))))))
(DImpl true "Debug" ((TyCon "MethodResultFact")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "MethodResultFact" ((rf "iface" (PVar "$der$a0")) (rf "method" (PVar "$der$a1")) (rf "returnsHead" (PVar "$der$a2")) (rf "callbackPositions" (PVar "$der$a3")) (rf "valueArity" (PVar "$der$a4"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "MethodResultFact {")) (ELit (LString " iface = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", method = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", returnsHead = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString ", callbackPositions = "))) (EApp (EVar "$core.debug") (EVar "$der$a3"))) (ELit (LString ", valueArity = "))) (EApp (EVar "$core.debug") (EVar "$der$a4"))) (ELit (LString " }"))))))))
(DData Public "EntryFact" () ((variant "EntryFact" (ConNamed (field "entryMainIsUnit" (TyCon "Bool")) (field "entryMainIsFloat" (TyCon "Bool"))))) ())
(DData Public "LinkedBinding" () ((variant "LinkedBinding" (ConNamed (field "lbName" (TyCon "String")) (field "lbOwner" (TyCon "String")) (field "lbArity" (TyCon "Int")) (field "lbDicts" (TyCon "Int"))))) ())
(DImpl true "Eq" ((TyCon "LinkedBinding")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "LinkedBinding" ((rf "lbName" (PVar "$der$a0")) (rf "lbOwner" (PVar "$der$a1")) (rf "lbArity" (PVar "$der$a2")) (rf "lbDicts" (PVar "$der$a3"))) false) (PRec "LinkedBinding" ((rf "lbName" (PVar "$der$b0")) (rf "lbOwner" (PVar "$der$b1")) (rf "lbArity" (PVar "$der$b2")) (rf "lbDicts" (PVar "$der$b3"))) false)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))))))))
(DImpl true "Debug" ((TyCon "LinkedBinding")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "LinkedBinding" ((rf "lbName" (PVar "$der$a0")) (rf "lbOwner" (PVar "$der$a1")) (rf "lbArity" (PVar "$der$a2")) (rf "lbDicts" (PVar "$der$a3"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "LinkedBinding {")) (ELit (LString " lbName = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", lbOwner = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", lbArity = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString ", lbDicts = "))) (EApp (EVar "$core.debug") (EVar "$der$a3"))) (ELit (LString " }"))))))))
(DData Public "LinkedMethod" () ((variant "LinkedMethod" (ConNamed (field "lmMethod" (TyCon "String")) (field "lmArity" (TyCon "Int"))))) ())
(DImpl true "Eq" ((TyCon "LinkedMethod")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "LinkedMethod" ((rf "lmMethod" (PVar "$der$a0")) (rf "lmArity" (PVar "$der$a1"))) false) (PRec "LinkedMethod" ((rf "lmMethod" (PVar "$der$b0")) (rf "lmArity" (PVar "$der$b1"))) false)) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))))))))
(DImpl true "Debug" ((TyCon "LinkedMethod")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "LinkedMethod" ((rf "lmMethod" (PVar "$der$a0")) (rf "lmArity" (PVar "$der$a1"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "LinkedMethod {")) (ELit (LString " lmMethod = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", lmArity = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString " }"))))))))
(DData Public "LinkedInstance" () ((variant "LinkedInstance" (ConNamed (field "liKey" (TyCon "String")) (field "liIface" (TyCon "String")) (field "liSupers" (TyCon "Int")) (field "liRequires" (TyCon "Int")) (field "liSlots" (TyCon "Int")) (field "liMethods" (TyApp (TyCon "List") (TyCon "LinkedMethod")))))) ())
(DImpl true "Eq" ((TyCon "LinkedInstance")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "LinkedInstance" ((rf "liKey" (PVar "$der$a0")) (rf "liIface" (PVar "$der$a1")) (rf "liSupers" (PVar "$der$a2")) (rf "liRequires" (PVar "$der$a3")) (rf "liSlots" (PVar "$der$a4")) (rf "liMethods" (PVar "$der$a5"))) false) (PRec "LinkedInstance" ((rf "liKey" (PVar "$der$b0")) (rf "liIface" (PVar "$der$b1")) (rf "liSupers" (PVar "$der$b2")) (rf "liRequires" (PVar "$der$b3")) (rf "liSlots" (PVar "$der$b4")) (rf "liMethods" (PVar "$der$b5"))) false)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a4")) (EVar "$der$b4"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a5")) (EVar "$der$b5"))))))))
(DImpl true "Debug" ((TyCon "LinkedInstance")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "LinkedInstance" ((rf "liKey" (PVar "$der$a0")) (rf "liIface" (PVar "$der$a1")) (rf "liSupers" (PVar "$der$a2")) (rf "liRequires" (PVar "$der$a3")) (rf "liSlots" (PVar "$der$a4")) (rf "liMethods" (PVar "$der$a5"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "LinkedInstance {")) (ELit (LString " liKey = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", liIface = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", liSupers = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString ", liRequires = "))) (EApp (EVar "$core.debug") (EVar "$der$a3"))) (ELit (LString ", liSlots = "))) (EApp (EVar "$core.debug") (EVar "$der$a4"))) (ELit (LString ", liMethods = "))) (EApp (EVar "$core.debug") (EVar "$der$a5"))) (ELit (LString " }"))))))))
(DData Public "Unfolding" () ((variant "Literal" (ConPos (TyCon "Lit"))) (variant "NullaryCtor" (ConPos (TyCon "String"))) (variant "Identity" (ConPos)) (variant "Forward" (ConPos (TyCon "Int") (TyCon "UnfoldHead") (TyCon "Loc"))) (variant "ForwardAtLeast" (ConPos (TyCon "Int") (TyCon "Int") (TyCon "Int") (TyCon "UnfoldHead") (TyCon "Loc"))) (variant "ForwardWithLiteral" (ConPos (TyCon "Lit") (TyCon "Int") (TyCon "UnfoldHead") (TyCon "Loc")))) ())
(DData Public "UnfoldHead" () ((variant "HeadVar" (ConPos (TyCon "String") (TyCon "Addr"))) (variant "HeadMethod" (ConPos (TyCon "String") (TyCon "MethodEvidence"))) (variant "HeadDict" (ConPos (TyCon "String") (TyApp (TyCon "List") (TyCon "Route"))))) ())
(DData Public "UnfoldTarget" () ((variant "TopLevel" (ConPos (TyCon "String"))) (variant "ImplEntry" (ConPos (TyCon "String") (TyCon "String")))) ())
(DData Public "LinkedUnfolding" () ((variant "LinkedUnfolding" (ConNamed (field "luTarget" (TyCon "UnfoldTarget")) (field "luUnfolding" (TyCon "Unfolding"))))) ())
(DData Public "LinkedRows" () ((variant "LinkedRows" (ConNamed (field "linkedBindings" (TyApp (TyCon "List") (TyCon "LinkedBinding"))) (field "linkedInstances" (TyApp (TyCon "List") (TyCon "LinkedInstance"))) (field "linkedUnfoldings" (TyApp (TyCon "List") (TyCon "LinkedUnfolding"))) (field "linkedTables" (TyCon "LinkedTables")) (field "linkedUnit" (TyApp (TyCon "Option") (TyCon "String"))) (field "linkedExposed" (TyCon "ExposedBodies"))))) ())
(DData Abstract "ExposedBodies" () ((variant "ExposedBodies" (ConNamed (field "exFunctions" (TyApp (TyCon "OrdMap") (TyCon "CBind"))) (field "exEntries" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "CImplEntry")))) (field "exReads" (TyApp (TyCon "Option") (TyCon "BodyReads")))))) ())
(DData Private "BodyReads" () ((variant "BodyReads" (ConNamed (field "readFunctions" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Unit")))) (field "readEntries" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Unit")))) (field "readBinders" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Unit"))))))) ())
(DTypeSig false "noBodies" (TyCon "ExposedBodies"))
(DFunDef false "noBodies" () (ERecordCreate "ExposedBodies" ((fa "exFunctions" (EVar "omEmpty")) (fa "exEntries" (EVar "omEmpty")) (fa "exReads" (EVar "None")))))
(DData Public "LinkedTables" () ((variant "LinkedTables" (ConNamed (field "ltArities" (TyApp (TyCon "OrdMap") (TyCon "Int"))) (field "ltDicts" (TyApp (TyCon "OrdMap") (TyCon "Int"))) (field "ltEntries" (TyApp (TyCon "OrdMap") (TyCon "Int"))) (field "ltLeast" (TyApp (TyCon "OrdMap") (TyCon "Int")))))) ())
(DTypeSig true "linkedRowsOf" (TyFun (TyApp (TyCon "List") (TyCon "LinkedBinding")) (TyFun (TyApp (TyCon "List") (TyCon "LinkedInstance")) (TyFun (TyApp (TyCon "List") (TyCon "LinkedUnfolding")) (TyCon "LinkedRows")))))
(DFunDef false "linkedRowsOf" ((PVar "bindings") (PVar "instances") (PVar "unfoldings")) (EBlock (DoLet false false (PVar "byName") (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EVar "map") (ELam ((PVar "b")) (ELet false PWild (EAnnot (EVar "b") (TyCon "LinkedBinding")) (ETuple (EFieldAccess (EVar "b") "lbName") (EVar "b"))))) (EVar "bindings"))) (EVar "omEmpty"))) (DoExpr (ERecordCreate "LinkedRows" ((fa "linkedBindings" (EVar "bindings")) (fa "linkedInstances" (EVar "instances")) (fa "linkedUnfoldings" (EVar "unfoldings")) (fa "linkedTables" (ERecordCreate "LinkedTables" ((fa "ltArities" (EApp (EApp (EVar "omMapValues") (ELam ((PVar "b")) (ELet false PWild (EAnnot (EVar "b") (TyCon "LinkedBinding")) (EFieldAccess (EVar "b") "lbArity")))) (EVar "byName"))) (fa "ltDicts" (EApp (EApp (EVar "omMapValues") (ELam ((PVar "b")) (ELet false PWild (EAnnot (EVar "b") (TyCon "LinkedBinding")) (EFieldAccess (EVar "b") "lbDicts")))) (EVar "byName"))) (fa "ltEntries" (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EVar "flatMap") (EVar "linkedEntryRows")) (EVar "instances"))) (EVar "omEmpty"))) (fa "ltLeast" (EApp (EApp (EApp (EVar "fold") (EVar "leastLinkedArity")) (EVar "omEmpty")) (EVar "instances")))))) (fa "linkedUnit" (EVar "None")) (fa "linkedExposed" (EVar "noBodies")))))))
(DTypeSig true "exposeBodies" (TyFun (TyCon "LinkedRows") (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyFun (TyApp (TyCon "List") (TyCon "CImplEntry")) (TyCon "LinkedRows")))))
(DFunDef false "exposeBodies" ((PVar "rows") (PVar "binds") (PVar "entries")) (EBlock (DoLet false false (PVar "exposed") (EFieldAccess (EVar "rows") "linkedExposed")) (DoExpr (ERecordUpdate (EVar "rows") ((fa "linkedExposed" (ERecordUpdate (EVar "exposed") ((fa "exFunctions" (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EVar "map") (ELam ((PAs "b" (PCon "CBind" (PVar "name") PWild PWild PWild))) (ETuple (EVar "name") (EVar "b")))) (EVar "binds"))) (EFieldAccess (EVar "exposed") "exFunctions"))) (fa "exEntries" (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "ent")) (EBlock (DoLet false false (PVar "key") (EApp (EApp (EVar "entryArityKey") (EApp (EVar "entryMethod") (EVar "ent"))) (EApp (EVar "entryKey") (EVar "ent")))) (DoExpr (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EBinOp "++" (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "key")) (EVar "acc"))) (EListLit (EVar "ent")))) (EVar "acc")))))) (EFieldAccess (EVar "exposed") "exEntries")) (EVar "entries")))))))))))
(DTypeSig true "notingReads" (TyFun (TyCon "LinkedRows") (TyCon "LinkedRows")))
(DFunDef false "notingReads" ((PVar "rows")) (EBlock (DoLet false false (PVar "exposed") (EFieldAccess (EVar "rows") "linkedExposed")) (DoExpr (ERecordUpdate (EVar "rows") ((fa "linkedExposed" (ERecordUpdate (EVar "exposed") ((fa "exReads" (EApp (EVar "Some") (ERecordCreate "BodyReads" ((fa "readFunctions" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "readEntries" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "readBinders" (EApp (EVar "Ref") (EVar "omEmpty")))))))))))))))
(DTypeSig true "bodyReads" (TyFun (TyCon "LinkedRows") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "bodyReads" ((PVar "rows")) (EMatch (EFieldAccess (EFieldAccess (EVar "rows") "linkedExposed") "exReads") (arm (PCon "Some" (PVar "reads")) () (ETuple (EApp (EVar "omKeys") (EUnOp "!" (EFieldAccess (EVar "reads") "readFunctions"))) (EApp (EVar "omKeys") (EUnOp "!" (EFieldAccess (EVar "reads") "readEntries"))))) (arm (PCon "None") () (ETuple (EListLit) (EListLit)))))
(DTypeSig true "bodiesRead" (TyFun (TyCon "LinkedRows") (TyTuple (TyApp (TyCon "List") (TyCon "CBind")) (TyApp (TyCon "List") (TyCon "CImplEntry")))))
(DFunDef false "bodiesRead" ((PVar "rows")) (EBlock (DoLet false false (PVar "exposed") (EFieldAccess (EVar "rows") "linkedExposed")) (DoLet false false (PTuple (PVar "functions") (PVar "entries")) (EApp (EVar "bodyReads") (EVar "rows"))) (DoExpr (ETuple (EApp (EApp (EVar "filterMap") (ELam ((PVar "name")) (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EVar "exposed") "exFunctions")))) (EVar "functions")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "key")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "key")) (EFieldAccess (EVar "exposed") "exEntries"))))) (EVar "entries"))))))
(DTypeSig true "noteBinderAsked" (TyFun (TyCon "LinkedRows") (TyFun (TyCon "String") (TyCon "Unit"))))
(DFunDef false "noteBinderAsked" ((PVar "rows") (PVar "name")) (EApp (EApp (EVar "noteRead") (EApp (EApp (EVar "map") (ELam ((PVar "reads")) (EFieldAccess (EAnnot (EVar "reads") (TyCon "BodyReads")) "readBinders"))) (EFieldAccess (EFieldAccess (EVar "rows") "linkedExposed") "exReads"))) (EVar "name")))
(DTypeSig true "bindersAsked" (TyFun (TyCon "LinkedRows") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "bindersAsked" ((PVar "rows")) (EMatch (EFieldAccess (EFieldAccess (EVar "rows") "linkedExposed") "exReads") (arm (PCon "Some" (PVar "reads")) () (EApp (EVar "omKeys") (EUnOp "!" (EFieldAccess (EVar "reads") "readBinders")))) (arm (PCon "None") () (EListLit))))
(DTypeSig true "linkedBody" (TyFun (TyCon "LinkedRows") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "CBind")))))
(DFunDef false "linkedBody" ((PVar "rows") (PVar "f")) (EBlock (DoLet false false (PVar "exposed") (EFieldAccess (EVar "rows") "linkedExposed")) (DoExpr (EApp (EApp (EVar "noteRead") (EApp (EApp (EVar "map") (ELam ((PVar "reads")) (EFieldAccess (EAnnot (EVar "reads") (TyCon "BodyReads")) "readFunctions"))) (EFieldAccess (EVar "exposed") "exReads"))) (EVar "f"))) (DoExpr (EApp (EApp (EVar "omLookup") (EVar "f")) (EFieldAccess (EVar "exposed") "exFunctions")))))
(DTypeSig true "linkedEntryBody" (TyFun (TyCon "LinkedRows") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "CImplEntry"))))))
(DFunDef false "linkedEntryBody" ((PVar "rows") (PVar "key")) (EBlock (DoLet false false (PVar "exposed") (EFieldAccess (EVar "rows") "linkedExposed")) (DoExpr (EApp (EApp (EVar "noteRead") (EApp (EApp (EVar "map") (ELam ((PVar "reads")) (EFieldAccess (EAnnot (EVar "reads") (TyCon "BodyReads")) "readEntries"))) (EFieldAccess (EVar "exposed") "exReads"))) (EVar "key"))) (DoExpr (EApp (EApp (EVar "omLookup") (EVar "key")) (EFieldAccess (EVar "exposed") "exEntries")))))
(DTypeSig true "exposesNothing" (TyFun (TyCon "LinkedRows") (TyCon "Bool")))
(DFunDef false "exposesNothing" ((PVar "rows")) (EBinOp "&&" (EBinOp "&&" (EApp (EVar "isNone") (EFieldAccess (EFieldAccess (EVar "rows") "linkedExposed") "exReads")) (EBinOp "==" (EApp (EVar "omSize") (EFieldAccess (EFieldAccess (EVar "rows") "linkedExposed") "exFunctions")) (ELit (LInt 0)))) (EBinOp "==" (EApp (EVar "omSize") (EFieldAccess (EFieldAccess (EVar "rows") "linkedExposed") "exEntries")) (ELit (LInt 0)))))
(DTypeSig false "noteRead" (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Unit")))) (TyFun (TyCon "String") (TyCon "Unit"))))
(DFunDef false "noteRead" ((PCon "None") PWild) (ELit LUnit))
(DFunDef false "noteRead" ((PCon "Some" (PVar "asked")) (PVar "name")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "name")) (EUnOp "!" (EVar "asked"))) (ELit LUnit) (EApp (EApp (EVar "$setRef") (EVar "asked")) (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (ELit LUnit)) (EUnOp "!" (EVar "asked"))))))
(DTypeSig true "unitRows" (TyFun (TyCon "String") (TyFun (TyCon "LinkedRows") (TyCon "LinkedRows"))))
(DFunDef false "unitRows" ((PVar "mid") (PVar "rows")) (ERecordUpdate (EVar "rows") ((fa "linkedUnit" (EApp (EVar "Some") (EVar "mid"))))))
(DTypeSig true "unitTag" (TyFun (TyCon "LinkedRows") (TyCon "String")))
(DFunDef false "unitTag" ((PVar "rows")) (EMatch (EFieldAccess (EVar "rows") "linkedUnit") (arm (PCon "Some" (PVar "mid")) () (EBinOp "++" (EBinOp "++" (ELit (LString "$unit$")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString "")))) (arm (PCon "None") () (ELit (LString "")))))
(DTypeSig true "extendLinkedBindings" (TyFun (TyCon "LinkedRows") (TyFun (TyApp (TyCon "List") (TyCon "LinkedBinding")) (TyCon "LinkedRows"))))
(DFunDef false "extendLinkedBindings" ((PVar "rows") (PVar "bindings")) (EBlock (DoLet false true (PVar "add") (ELam ((PVar "tables")) (ELam ((PVar "row")) (EBlock (DoLet false false (PTuple (PVar "arities") (PVar "dicts")) (EVar "tables")) (DoLet false false (PVar "b") (EAnnot (EVar "row") (TyCon "LinkedBinding"))) (DoExpr (ETuple (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "b") "lbName")) (EFieldAccess (EVar "b") "lbArity")) (EVar "arities")) (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "b") "lbName")) (EFieldAccess (EVar "b") "lbDicts")) (EVar "dicts")))))))) (DoLet false false (PVar "tables") (EFieldAccess (EVar "rows") "linkedTables")) (DoLet false false (PTuple (PVar "arities") (PVar "dicts")) (EApp (EApp (EApp (EVar "fold") (EVar "add")) (ETuple (EFieldAccess (EVar "tables") "ltArities") (EFieldAccess (EVar "tables") "ltDicts"))) (EVar "bindings"))) (DoExpr (ERecordUpdate (EVar "rows") ((fa "linkedBindings" (EBinOp "++" (EFieldAccess (EVar "rows") "linkedBindings") (EVar "bindings"))) (fa "linkedTables" (ERecordUpdate (EVar "tables") ((fa "ltArities" (EVar "arities")) (fa "ltDicts" (EVar "dicts"))))))))))
(DTypeSig true "extendLinkedInstances" (TyFun (TyCon "LinkedRows") (TyFun (TyApp (TyCon "List") (TyCon "LinkedInstance")) (TyCon "LinkedRows"))))
(DFunDef false "extendLinkedInstances" ((PVar "rows") (PVar "instances")) (EBlock (DoLet false false (PVar "tables") (EFieldAccess (EVar "rows") "linkedTables")) (DoExpr (ERecordUpdate (EVar "rows") ((fa "linkedInstances" (EBinOp "++" (EFieldAccess (EVar "rows") "linkedInstances") (EVar "instances"))) (fa "linkedTables" (ERecordUpdate (EVar "tables") ((fa "ltEntries" (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EVar "flatMap") (EVar "linkedEntryRows")) (EVar "instances"))) (EFieldAccess (EVar "tables") "ltEntries"))) (fa "ltLeast" (EApp (EApp (EApp (EVar "fold") (EVar "leastLinkedArity")) (EFieldAccess (EVar "tables") "ltLeast")) (EVar "instances")))))))))))
(DTypeSig true "noLinkedRows" (TyCon "LinkedRows"))
(DFunDef false "noLinkedRows" () (EApp (EApp (EApp (EVar "linkedRowsOf") (EListLit)) (EListLit)) (EListLit)))
(DTypeSig true "entryArityKey" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "entryArityKey" ((PVar "method") (PVar "key")) (EBinOp "++" (EApp (EVar "lenKey") (EVar "method")) (EVar "key")))
(DTypeSig true "ifaceWordOfKey" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "ifaceWordOfKey" ((PVar "key")) (EMatch (EApp (EApp (EVar "splitOnChar") (ELit (LChar "|"))) (EVar "key")) (arm (PCons (PVar "w") PWild) () (EVar "w")) (arm (PList) () (EVar "key"))))
(DTypeSig false "linkedEntryRows" (TyFun (TyCon "LinkedInstance") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int")))))
(DFunDef false "linkedEntryRows" ((PVar "inst")) (EApp (EApp (EVar "map") (ELam ((PVar "m")) (ELet false PWild (EAnnot (EVar "m") (TyCon "LinkedMethod")) (ETuple (EApp (EApp (EVar "entryArityKey") (EFieldAccess (EVar "m") "lmMethod")) (EFieldAccess (EVar "inst") "liKey")) (EFieldAccess (EVar "m") "lmArity"))))) (EFieldAccess (EVar "inst") "liMethods")))
(DTypeSig false "leastLinkedArity" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyCon "LinkedInstance") (TyApp (TyCon "OrdMap") (TyCon "Int")))))
(DFunDef false "leastLinkedArity" ((PVar "acc") (PVar "inst")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "least") (PVar "m")) (ELet false PWild (EAnnot (EVar "m") (TyCon "LinkedMethod")) (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "m") "lmMethod")) (EMatch (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "m") "lmMethod")) (EVar "least")) (arm (PCon "Some" (PVar "k")) () (EApp (EApp (EVar "min") (EVar "k")) (EFieldAccess (EVar "m") "lmArity"))) (arm (PCon "None") () (EFieldAccess (EVar "m") "lmArity")))) (EVar "least"))))) (EVar "acc")) (EFieldAccess (EVar "inst") "liMethods")))
(DData Public "DeclFacts" () ((variant "DeclFacts" (ConNamed (field "factSymbolOrigins" (TyApp (TyCon "Option") (TyCon "CoreSymbolOrigins"))) (field "factInitOrder" (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))) (field "factManifests" (TyApp (TyCon "List") (TyCon "CapabilityManifest"))) (field "factRequires" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int")))) (field "factSupers" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int")))) (field "factBinders" (TyApp (TyCon "List") (TyCon "BinderRow"))) (field "factMethodResults" (TyApp (TyCon "List") (TyCon "MethodResultFact"))) (field "factEntryOutcome" (TyApp (TyCon "Option") (TyCon "EntryFact"))) (field "factExterns" (TyApp (TyCon "OrdMap") (TyCon "ExternDeclFact"))) (field "factLinked" (TyCon "LinkedRows")) (field "factConstructors" (TyApp (TyCon "Option") (TyCon "PlannedConstructors")))))) ())
(DData Public "ConstructorFacts" () ((variant "ConstructorFacts" (ConNamed (field "arities" (TyApp (TyCon "OrdMap") (TyCon "Int"))) (field "owners" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "rosters" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String")))) (field "ordinals" (TyApp (TyCon "OrdMap") (TyCon "Int"))) (field "typeOrder" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DData Public "PlannedConstructors" () ((variant "PlannedConstructors" (ConNamed (field "plannedArities" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int")))) (field "plannedTypes" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (field "plannedFacts" (TyCon "ConstructorFacts"))))) ())
(DTypeSig true "noDeclFacts" (TyCon "DeclFacts"))
(DFunDef false "noDeclFacts" () (ERecordCreate "DeclFacts" ((fa "factSymbolOrigins" (EVar "None")) (fa "factInitOrder" (EVar "None")) (fa "factRequires" (EListLit)) (fa "factSupers" (EListLit)) (fa "factBinders" (EListLit)) (fa "factMethodResults" (EListLit)) (fa "factEntryOutcome" (EVar "None")) (fa "factExterns" (EVar "omEmpty")) (fa "factManifests" (EListLit)) (fa "factLinked" (EVar "noLinkedRows")) (fa "factConstructors" (EVar "None")))))
(DTypeSig true "withLinkedRows" (TyFun (TyCon "LinkedRows") (TyFun (TyCon "DeclFacts") (TyCon "DeclFacts"))))
(DFunDef false "withLinkedRows" ((PVar "rows") (PVar "facts")) (EBlock (DoLet false false (PVar "requireCounts") (EApp (EApp (EVar "omFromPairs") (EFieldAccess (EVar "facts") "factRequires")) (EVar "omEmpty"))) (DoLet false false (PVar "superCounts") (EApp (EApp (EVar "omFromPairs") (EFieldAccess (EVar "facts") "factSupers")) (EVar "omEmpty"))) (DoExpr (ERecordUpdate (EVar "facts") ((fa "factLinked" (EVar "rows")) (fa "factRequires" (EBinOp "++" (EFieldAccess (EVar "facts") "factRequires") (EApp (EApp (EVar "newPairs") (EVar "requireCounts")) (EApp (EApp (EVar "map") (ELam ((PVar "i")) (ELet false PWild (EAnnot (EVar "i") (TyCon "LinkedInstance")) (ETuple (EFieldAccess (EVar "i") "liKey") (EFieldAccess (EVar "i") "liRequires"))))) (EFieldAccess (EVar "rows") "linkedInstances"))))) (fa "factSupers" (EBinOp "++" (EFieldAccess (EVar "facts") "factSupers") (EApp (EApp (EVar "newPairs") (EVar "superCounts")) (EApp (EApp (EVar "map") (ELam ((PVar "i")) (ELet false PWild (EAnnot (EVar "i") (TyCon "LinkedInstance")) (ETuple (EFieldAccess (EVar "i") "liIface") (EFieldAccess (EVar "i") "liSupers"))))) (EFieldAccess (EVar "rows") "linkedInstances"))))))))))
(DTypeSig false "newPairs" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))))))
(DFunDef false "newPairs" (PWild (PList)) (EListLit))
(DFunDef false "newPairs" ((PVar "known") (PCons (PTuple (PVar "k") (PVar "n")) (PVar "rest"))) (EMatch (EApp (EApp (EVar "omLookup") (EVar "k")) (EVar "known")) (arm (PCon "Some" PWild) () (EApp (EApp (EVar "newPairs") (EVar "known")) (EVar "rest"))) (arm (PCon "None") () (EBinOp "::" (ETuple (EVar "k") (EVar "n")) (EApp (EApp (EVar "newPairs") (EApp (EApp (EApp (EVar "omInsert") (EVar "k")) (EVar "n")) (EVar "known"))) (EVar "rest"))))))
(DTypeSig true "isModuleMain" (TyFun (TyCon "DeclFacts") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "isModuleMain" ((PVar "facts") (PVar "name")) (EMatch (EApp (EApp (EVar "originOf") (EVar "facts")) (EVar "name")) (arm (PCon "Some" (PCon "ModuleOrigin" PWild (PLit (LString "main")))) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig true "originModule" (TyFun (TyCon "DeclFacts") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "originModule" ((PVar "facts") (PVar "name")) (EMatch (EApp (EApp (EVar "originOf") (EVar "facts")) (EVar "name")) (arm (PCon "Some" (PCon "ModuleOrigin" (PVar "mid") PWild)) () (EVar "mid")) (arm PWild () (ELit (LString "")))))
(DTypeSig true "originOf" (TyFun (TyCon "DeclFacts") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "SymbolOrigin")))))
(DFunDef false "originOf" ((PVar "facts") (PVar "name")) (EApp (EApp (EVar "$core.andThen") (EFieldAccess (EVar "facts") "factSymbolOrigins")) (ELam ((PVar "symbols")) (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EVar "symbols") "functions")))))
(DTypeSig true "implOwner" (TyFun (TyCon "DeclFacts") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "implOwner" ((PVar "facts") (PVar "key")) (EApp (EApp (EVar "$core.andThen") (EFieldAccess (EVar "facts") "factSymbolOrigins")) (ELam ((PVar "symbols")) (EApp (EApp (EVar "omLookup") (EVar "key")) (EFieldAccess (EVar "symbols") "impls")))))
(DTypeAlias true "BinderVisit" () (TyFun (TyCon "BinderSite") (TyFun (TyCon "String") (TyFun (TyCon "BinderId") (TyCon "BinderId")))))
(DData Public "BinderSite" () ((variant "PatternBinder" (ConPos (TyApp (TyCon "Option") (TyCon "CExpr")))) (variant "FunctionBinder" (ConPos (TyApp (TyCon "List") (TyCon "CClause"))))) ())
(DData Private "BinderPass" () ((variant "PatternPass" (ConPos)) (variant "FunctionPass" (ConPos))) ())
(DTypeSig true "obviousRuntimeType" (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyCon "RuntimeType"))))
(DFunDef false "obviousRuntimeType" ((PCon "CLit" (PCon "LInt" PWild))) (EVar "None"))
(DFunDef false "obviousRuntimeType" ((PCon "CLit" (PVar "l"))) (EApp (EVar "Some") (EApp (EVar "litRuntimeType") (EVar "l"))))
(DFunDef false "obviousRuntimeType" ((PCon "CTuple" PWild)) (EApp (EVar "Some") (EVar "RTCon")))
(DFunDef false "obviousRuntimeType" ((PCon "CList" PWild)) (EApp (EVar "Some") (EVar "RTCon")))
(DFunDef false "obviousRuntimeType" ((PCon "CStatic" (PVar "e"))) (EApp (EVar "obviousRuntimeType") (EVar "e")))
(DFunDef false "obviousRuntimeType" (PWild) (EVar "None"))
(DTypeSig true "unwrapStatic" (TyFun (TyCon "CExpr") (TyCon "CExpr")))
(DFunDef false "unwrapStatic" ((PCon "CStatic" (PVar "e"))) (EVar "e"))
(DFunDef false "unwrapStatic" ((PVar "e")) (EVar "e"))
(DTypeSig true "i31Bound" (TyCon "Int"))
(DFunDef false "i31Bound" () (ELit (LInt 1073741824)))
(DTypeSig true "litRuntimeType" (TyFun (TyCon "Lit") (TyCon "RuntimeType")))
(DFunDef false "litRuntimeType" ((PCon "LInt" PWild)) (EVar "RTInt"))
(DFunDef false "litRuntimeType" ((PCon "LFloat" PWild)) (EVar "RTFloat"))
(DFunDef false "litRuntimeType" ((PCon "LString" PWild)) (EVar "RTString"))
(DFunDef false "litRuntimeType" ((PCon "LChar" PWild)) (EVar "RTChar"))
(DFunDef false "litRuntimeType" ((PCon "LByte" PWild)) (EVar "RTU8"))
(DFunDef false "litRuntimeType" ((PCon "LBool" PWild)) (EVar "RTBool"))
(DFunDef false "litRuntimeType" ((PCon "LUnit")) (EVar "RTUnit"))
(DFunDef false "litRuntimeType" ((PCon "LU64" PWild PWild)) (EVar "RTU64"))
(DFunDef false "litRuntimeType" ((PCon "LI64" PWild PWild)) (EVar "RTI64"))
(DTypeSig true "mapProgramBinders" (TyFun (TyCon "BinderVisit") (TyFun (TyCon "CProgram") (TyCon "CProgram"))))
(DFunDef false "mapProgramBinders" ((PVar "f") (PVar "prog")) (EApp (EApp (EApp (EVar "mapProgramPass") (EVar "FunctionPass")) (EVar "f")) (EApp (EApp (EApp (EVar "mapProgramPass") (EVar "PatternPass")) (EVar "f")) (EVar "prog"))))
(DTypeSig false "mapProgramPass" (TyFun (TyCon "BinderPass") (TyFun (TyCon "BinderVisit") (TyFun (TyCon "CProgram") (TyCon "CProgram")))))
(DFunDef false "mapProgramPass" ((PVar "pass") (PVar "f") (PCon "CProgram" (PVar "binds") (PVar "ctorArs") (PVar "ctorTypes") (PVar "impls") (PVar "mctx") (PVar "facts"))) (EBlock (DoLet false false (PVar "w") (EApp (EApp (EVar "BinderWalk") (EVar "pass")) (EVar "f"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CProgram") (EApp (EApp (EVar "map") (EApp (EVar "mapBindBinders") (EVar "w"))) (EVar "binds"))) (EVar "ctorArs")) (EVar "ctorTypes")) (EApp (EApp (EVar "map") (EApp (EVar "mapEntryBinders") (EVar "w"))) (EVar "impls"))) (EVar "mctx")) (EVar "facts")))))
(DData Private "BinderWalk" () ((variant "BinderWalk" (ConPos (TyCon "BinderPass") (TyCon "BinderVisit")))) ())
(DTypeSig true "withBinderRows" (TyFun (TyApp (TyCon "List") (TyCon "BinderRow")) (TyFun (TyCon "CProgram") (TyCon "CProgram"))))
(DFunDef false "withBinderRows" ((PVar "rows") (PCon "CProgram" (PVar "groups") (PVar "ctorArs") (PVar "ctorTypes") (PVar "impls") (PVar "mctx") (PVar "facts"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CProgram") (EVar "groups")) (EVar "ctorArs")) (EVar "ctorTypes")) (EVar "impls")) (EVar "mctx")) (ERecordCreate "DeclFacts" ((fa "factSymbolOrigins" (EFieldAccess (EVar "facts") "factSymbolOrigins")) (fa "factInitOrder" (EFieldAccess (EVar "facts") "factInitOrder")) (fa "factRequires" (EFieldAccess (EVar "facts") "factRequires")) (fa "factSupers" (EFieldAccess (EVar "facts") "factSupers")) (fa "factBinders" (EVar "rows")) (fa "factMethodResults" (EFieldAccess (EVar "facts") "factMethodResults")) (fa "factEntryOutcome" (EFieldAccess (EVar "facts") "factEntryOutcome")) (fa "factExterns" (EFieldAccess (EVar "facts") "factExterns")) (fa "factManifests" (EFieldAccess (EVar "facts") "factManifests")) (fa "factLinked" (EFieldAccess (EVar "facts") "factLinked")) (fa "factConstructors" (EFieldAccess (EVar "facts") "factConstructors"))))))
(DTypeSig true "programBinderIds" (TyFun (TyCon "CProgram") (TyApp (TyCon "List") (TyCon "BinderId"))))
(DFunDef false "programBinderIds" ((PVar "prog")) (EBlock (DoLet false false (PVar "seen") (EApp (EVar "Ref") (EListLit))) (DoLet false false PWild (EApp (EApp (EVar "mapProgramBinders") (ELam (PWild PWild (PVar "bid")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "seen")) (EBinOp "::" (EVar "bid") (EUnOp "!" (EVar "seen"))))) (DoExpr (EVar "bid"))))) (EVar "prog"))) (DoExpr (EApp (EVar "reverseL") (EUnOp "!" (EVar "seen"))))))
(DTypeSig false "mapEntryBinders" (TyFun (TyCon "BinderWalk") (TyFun (TyCon "CImplEntry") (TyCon "CImplEntry"))))
(DFunDef false "mapEntryBinders" ((PVar "f") (PCon "CImplEntry" (PVar "m") (PVar "s") (PVar "d") (PCon "CImplTagged" (PVar "tag") (PVar "key") (PVar "iface") (PVar "sym") (PVar "pos") (PVar "pats") (PVar "body")))) (EBlock (DoLet false false (PVar "pats2") (EApp (EApp (EVar "map") (EApp (EApp (EVar "mapPatBinders") (EVar "f")) (EVar "None"))) (EVar "pats"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "CImplEntry") (EVar "m")) (EVar "s")) (EVar "d")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CImplTagged") (EVar "tag")) (EVar "key")) (EVar "iface")) (EVar "sym")) (EVar "pos")) (EVar "pats2")) (EApp (EApp (EVar "mapExprBinders") (EVar "f")) (EVar "body")))))))
(DFunDef false "mapEntryBinders" ((PVar "f") (PCon "CImplEntry" (PVar "m") (PVar "s") (PVar "d") (PCon "CImplDefault" (PVar "w") (PVar "tag") (PVar "key") (PVar "sym") (PVar "pos") (PVar "pats") (PVar "body")))) (EBlock (DoLet false false (PVar "pats2") (EApp (EApp (EVar "map") (EApp (EApp (EVar "mapPatBinders") (EVar "f")) (EVar "None"))) (EVar "pats"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "CImplEntry") (EVar "m")) (EVar "s")) (EVar "d")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CImplDefault") (EVar "w")) (EVar "tag")) (EVar "key")) (EVar "sym")) (EVar "pos")) (EVar "pats2")) (EApp (EApp (EVar "mapExprBinders") (EVar "f")) (EVar "body")))))))
(DTypeSig false "mapBindBinders" (TyFun (TyCon "BinderWalk") (TyFun (TyCon "CBind") (TyCon "CBind"))))
(DFunDef false "mapBindBinders" ((PVar "w") (PCon "CBind" (PVar "name") (PVar "clauses") (PVar "site") (PVar "bid"))) (EBlock (DoLet false false (PVar "clauses2") (EApp (EApp (EVar "map") (EApp (EVar "mapClauseBinders") (EVar "w"))) (EVar "clauses"))) (DoLet false false (PVar "bid2") (EMatch (EVar "w") (arm (PCon "BinderWalk" (PCon "FunctionPass") (PVar "f")) () (EApp (EApp (EApp (EVar "f") (EApp (EVar "FunctionBinder") (EVar "clauses2"))) (EVar "name")) (EVar "bid"))) (arm (PCon "BinderWalk" (PCon "PatternPass") PWild) () (EVar "bid")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "CBind") (EVar "name")) (EVar "clauses2")) (EVar "site")) (EVar "bid2")))))
(DTypeSig false "mapClauseBinders" (TyFun (TyCon "BinderWalk") (TyFun (TyCon "CClause") (TyCon "CClause"))))
(DFunDef false "mapClauseBinders" ((PVar "f") (PCon "CClause" (PVar "pats") (PVar "body"))) (EBlock (DoLet false false (PVar "pats2") (EApp (EApp (EVar "map") (EApp (EApp (EVar "mapPatBinders") (EVar "f")) (EVar "None"))) (EVar "pats"))) (DoExpr (EApp (EApp (EVar "CClause") (EVar "pats2")) (EApp (EApp (EVar "mapExprBinders") (EVar "f")) (EVar "body"))))))
(DTypeSig false "mapPatBinders" (TyFun (TyCon "BinderWalk") (TyFun (TyApp (TyCon "Option") (TyCon "CExpr")) (TyFun (TyCon "Pat") (TyCon "Pat")))))
(DFunDef false "mapPatBinders" ((PCon "BinderWalk" (PCon "FunctionPass") PWild) PWild (PVar "p")) (EVar "p"))
(DFunDef false "mapPatBinders" ((PCon "BinderWalk" (PCon "PatternPass") (PVar "f")) (PVar "hint") (PCon "PVar" (PVar "x") (PVar "l") (PVar "bid"))) (EApp (EApp (EApp (EVar "PVar") (EVar "x")) (EVar "l")) (EApp (EApp (EApp (EVar "f") (EApp (EVar "PatternBinder") (EVar "hint"))) (EVar "x")) (EVar "bid"))))
(DFunDef false "mapPatBinders" (PWild PWild (PCon "PWild")) (EVar "PWild"))
(DFunDef false "mapPatBinders" (PWild PWild (PCon "PLit" (PVar "l"))) (EApp (EVar "PLit") (EVar "l")))
(DFunDef false "mapPatBinders" ((PVar "f") PWild (PCon "PCon" (PVar "c") (PVar "org") (PVar "ps"))) (EApp (EApp (EApp (EVar "PCon") (EVar "c")) (EVar "org")) (EApp (EApp (EVar "map") (EApp (EApp (EVar "mapPatBinders") (EVar "f")) (EVar "None"))) (EVar "ps"))))
(DFunDef false "mapPatBinders" ((PVar "f") PWild (PCon "PCons" (PVar "a") (PVar "b"))) (EBlock (DoLet false false (PVar "a2") (EApp (EApp (EApp (EVar "mapPatBinders") (EVar "f")) (EVar "None")) (EVar "a"))) (DoExpr (EApp (EApp (EVar "PCons") (EVar "a2")) (EApp (EApp (EApp (EVar "mapPatBinders") (EVar "f")) (EVar "None")) (EVar "b"))))))
(DFunDef false "mapPatBinders" ((PVar "f") PWild (PCon "PTuple" (PVar "ps"))) (EApp (EVar "PTuple") (EApp (EApp (EVar "map") (EApp (EApp (EVar "mapPatBinders") (EVar "f")) (EVar "None"))) (EVar "ps"))))
(DFunDef false "mapPatBinders" ((PVar "f") PWild (PCon "PList" (PVar "ps"))) (EApp (EVar "PList") (EApp (EApp (EVar "map") (EApp (EApp (EVar "mapPatBinders") (EVar "f")) (EVar "None"))) (EVar "ps"))))
(DFunDef false "mapPatBinders" ((PAs "w" (PCon "BinderWalk" PWild (PVar "f"))) PWild (PCon "PAs" (PVar "x") (PVar "l") (PVar "bid") (PVar "p"))) (EBlock (DoLet false false (PVar "bid2") (EApp (EApp (EApp (EVar "f") (EApp (EVar "PatternBinder") (EVar "None"))) (EVar "x")) (EVar "bid"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "PAs") (EVar "x")) (EVar "l")) (EVar "bid2")) (EApp (EApp (EApp (EVar "mapPatBinders") (EVar "w")) (EVar "None")) (EVar "p"))))))
(DFunDef false "mapPatBinders" (PWild PWild (PCon "PRng" (PVar "lo") (PVar "hi") (PVar "incl"))) (EApp (EApp (EApp (EVar "PRng") (EVar "lo")) (EVar "hi")) (EVar "incl")))
(DFunDef false "mapPatBinders" ((PVar "f") PWild (PCon "POr" (PVar "ps"))) (EApp (EVar "POr") (EApp (EApp (EVar "map") (EApp (EApp (EVar "mapPatBinders") (EVar "f")) (EVar "None"))) (EVar "ps"))))
(DFunDef false "mapPatBinders" ((PVar "f") PWild (PCon "PRec" (PVar "name") (PVar "org") (PVar "fields") (PVar "rest"))) (EApp (EApp (EApp (EApp (EVar "PRec") (EVar "name")) (EVar "org")) (EApp (EApp (EVar "map") (EApp (EVar "mapRecFieldBinders") (EVar "f"))) (EVar "fields"))) (EVar "rest")))
(DFunDef false "mapPatBinders" ((PVar "f") (PVar "own") (PCon "PLoc" PWild (PVar "p"))) (EApp (EApp (EApp (EVar "mapPatBinders") (EVar "f")) (EVar "own")) (EVar "p")))
(DFunDef false "mapPatBinders" ((PVar "f") PWild (PCon "PAnn" (PVar "p") (PVar "t"))) (EApp (EApp (EVar "PAnn") (EApp (EApp (EApp (EVar "mapPatBinders") (EVar "f")) (EVar "None")) (EVar "p"))) (EVar "t")))
(DTypeSig false "mapRecFieldBinders" (TyFun (TyCon "BinderWalk") (TyFun (TyCon "RecPatField") (TyCon "RecPatField"))))
(DFunDef false "mapRecFieldBinders" ((PCon "BinderWalk" PWild (PVar "f")) (PCon "RecPatField" (PVar "n") (PVar "l") (PVar "bid") (PCon "None"))) (EApp (EApp (EApp (EApp (EVar "RecPatField") (EVar "n")) (EVar "l")) (EApp (EApp (EApp (EVar "f") (EApp (EVar "PatternBinder") (EVar "None"))) (EVar "n")) (EVar "bid"))) (EVar "None")))
(DFunDef false "mapRecFieldBinders" ((PVar "f") (PCon "RecPatField" (PVar "n") (PVar "l") (PVar "bid") (PCon "Some" (PVar "p")))) (EApp (EApp (EApp (EApp (EVar "RecPatField") (EVar "n")) (EVar "l")) (EVar "bid")) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "mapPatBinders") (EVar "f")) (EVar "None")) (EVar "p")))))
(DTypeSig false "mapExprBinders" (TyFun (TyCon "BinderWalk") (TyFun (TyCon "CExpr") (TyCon "CExpr"))))
(DFunDef false "mapExprBinders" (PWild (PCon "CLit" (PVar "l"))) (EApp (EVar "CLit") (EVar "l")))
(DFunDef false "mapExprBinders" (PWild (PCon "CVar" (PVar "x") (PVar "addr"))) (EApp (EApp (EVar "CVar") (EVar "x")) (EVar "addr")))
(DFunDef false "mapExprBinders" ((PVar "f") (PCon "CApp" (PVar "h") (PVar "args") (PVar "site"))) (EBlock (DoLet false false (PVar "h2") (EApp (EApp (EVar "mapExprBinders") (EVar "f")) (EVar "h"))) (DoExpr (EApp (EApp (EApp (EVar "CApp") (EVar "h2")) (EApp (EApp (EVar "map") (EApp (EVar "mapExprBinders") (EVar "f"))) (EVar "args"))) (EVar "site")))))
(DFunDef false "mapExprBinders" ((PVar "f") (PCon "CLam" (PVar "pats") (PVar "body"))) (EBlock (DoLet false false (PVar "pats2") (EApp (EApp (EVar "map") (EApp (EApp (EVar "mapPatBinders") (EVar "f")) (EVar "None"))) (EVar "pats"))) (DoExpr (EApp (EApp (EVar "CLam") (EVar "pats2")) (EApp (EApp (EVar "mapExprBinders") (EVar "f")) (EVar "body"))))))
(DFunDef false "mapExprBinders" ((PVar "f") (PCon "CLet" (PVar "recF") (PVar "pat") (PVar "rhs") (PVar "body"))) (EBlock (DoLet false false (PVar "pat2") (EApp (EApp (EApp (EVar "mapPatBinders") (EVar "f")) (EApp (EVar "Some") (EVar "rhs"))) (EVar "pat"))) (DoLet false false (PVar "rhs2") (EApp (EApp (EVar "mapExprBinders") (EVar "f")) (EVar "rhs"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "CLet") (EVar "recF")) (EVar "pat2")) (EVar "rhs2")) (EApp (EApp (EVar "mapExprBinders") (EVar "f")) (EVar "body"))))))
(DFunDef false "mapExprBinders" ((PVar "f") (PCon "CLetGroup" (PVar "binds") (PVar "body"))) (EBlock (DoLet false false (PVar "binds2") (EApp (EApp (EVar "map") (EApp (EVar "mapBindBinders") (EVar "f"))) (EVar "binds"))) (DoExpr (EApp (EApp (EVar "CLetGroup") (EVar "binds2")) (EApp (EApp (EVar "mapExprBinders") (EVar "f")) (EVar "body"))))))
(DFunDef false "mapExprBinders" ((PVar "f") (PCon "CMatch" (PVar "scrut") (PVar "arms"))) (EBlock (DoLet false false (PVar "scrut2") (EApp (EApp (EVar "mapExprBinders") (EVar "f")) (EVar "scrut"))) (DoExpr (EApp (EApp (EVar "CMatch") (EVar "scrut2")) (EApp (EApp (EVar "map") (EApp (EVar "mapArmBinders") (EVar "f"))) (EVar "arms"))))))
(DFunDef false "mapExprBinders" ((PVar "f") (PCon "CDecision" (PVar "scrut") (PVar "arms") (PVar "tree"))) (EBlock (DoLet false false (PVar "scrut2") (EApp (EApp (EVar "mapExprBinders") (EVar "f")) (EVar "scrut"))) (DoExpr (EApp (EApp (EApp (EVar "CDecision") (EVar "scrut2")) (EApp (EApp (EVar "map") (EApp (EVar "mapArmBinders") (EVar "f"))) (EVar "arms"))) (EVar "tree")))))
(DFunDef false "mapExprBinders" ((PVar "f") (PCon "CIf" (PVar "c") (PVar "t") (PVar "e"))) (EBlock (DoLet false false (PVar "c2") (EApp (EApp (EVar "mapExprBinders") (EVar "f")) (EVar "c"))) (DoLet false false (PVar "t2") (EApp (EApp (EVar "mapExprBinders") (EVar "f")) (EVar "t"))) (DoExpr (EApp (EApp (EApp (EVar "CIf") (EVar "c2")) (EVar "t2")) (EApp (EApp (EVar "mapExprBinders") (EVar "f")) (EVar "e"))))))
(DFunDef false "mapExprBinders" ((PVar "f") (PCon "CBinPrim" (PVar "op") (PVar "l") (PVar "r") (PVar "tag") (PVar "site"))) (EBlock (DoLet false false (PVar "l2") (EApp (EApp (EVar "mapExprBinders") (EVar "f")) (EVar "l"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "CBinPrim") (EVar "op")) (EVar "l2")) (EApp (EApp (EVar "mapExprBinders") (EVar "f")) (EVar "r"))) (EVar "tag")) (EVar "site")))))
(DFunDef false "mapExprBinders" ((PVar "f") (PCon "CUnOp" (PVar "op") (PVar "x") (PVar "tag") (PVar "loc"))) (EApp (EApp (EApp (EApp (EVar "CUnOp") (EVar "op")) (EApp (EApp (EVar "mapExprBinders") (EVar "f")) (EVar "x"))) (EVar "tag")) (EVar "loc")))
(DFunDef false "mapExprBinders" ((PVar "f") (PCon "CTuple" (PVar "es"))) (EApp (EVar "CTuple") (EApp (EApp (EVar "map") (EApp (EVar "mapExprBinders") (EVar "f"))) (EVar "es"))))
(DFunDef false "mapExprBinders" ((PVar "f") (PCon "CList" (PVar "es"))) (EApp (EVar "CList") (EApp (EApp (EVar "map") (EApp (EVar "mapExprBinders") (EVar "f"))) (EVar "es"))))
(DFunDef false "mapExprBinders" ((PVar "f") (PCon "CRecord" (PVar "name") (PVar "fields"))) (EApp (EApp (EVar "CRecord") (EVar "name")) (EApp (EApp (EVar "map") (EApp (EVar "mapFieldBinders") (EVar "f"))) (EVar "fields"))))
(DFunDef false "mapExprBinders" ((PVar "f") (PCon "CFieldAccess" (PVar "x") (PVar "label") (PVar "name") (PVar "ord"))) (EApp (EApp (EApp (EApp (EVar "CFieldAccess") (EApp (EApp (EVar "mapExprBinders") (EVar "f")) (EVar "x"))) (EVar "label")) (EVar "name")) (EVar "ord")))
(DFunDef false "mapExprBinders" ((PVar "f") (PCon "CRecordUpdate" (PVar "name") (PVar "base") (PVar "fields"))) (EBlock (DoLet false false (PVar "base2") (EApp (EApp (EVar "mapExprBinders") (EVar "f")) (EVar "base"))) (DoExpr (EApp (EApp (EApp (EVar "CRecordUpdate") (EVar "name")) (EVar "base2")) (EApp (EApp (EVar "map") (EApp (EVar "mapFieldBinders") (EVar "f"))) (EVar "fields"))))))
(DFunDef false "mapExprBinders" ((PVar "f") (PCon "CVariantUpdate" (PVar "con") (PVar "base") (PVar "fields"))) (EBlock (DoLet false false (PVar "base2") (EApp (EApp (EVar "mapExprBinders") (EVar "f")) (EVar "base"))) (DoExpr (EApp (EApp (EApp (EVar "CVariantUpdate") (EVar "con")) (EVar "base2")) (EApp (EApp (EVar "map") (EApp (EVar "mapFieldBinders") (EVar "f"))) (EVar "fields"))))))
(DFunDef false "mapExprBinders" ((PVar "f") (PCon "CArray" (PVar "es"))) (EApp (EVar "CArray") (EApp (EApp (EVar "map") (EApp (EVar "mapExprBinders") (EVar "f"))) (EVar "es"))))
(DFunDef false "mapExprBinders" ((PVar "f") (PCon "CRangeList" (PVar "lo") (PVar "hi") (PVar "incl"))) (EBlock (DoLet false false (PVar "lo2") (EApp (EApp (EVar "mapExprBinders") (EVar "f")) (EVar "lo"))) (DoExpr (EApp (EApp (EApp (EVar "CRangeList") (EVar "lo2")) (EApp (EApp (EVar "mapExprBinders") (EVar "f")) (EVar "hi"))) (EVar "incl")))))
(DFunDef false "mapExprBinders" ((PVar "f") (PCon "CRangeArray" (PVar "lo") (PVar "hi") (PVar "incl"))) (EBlock (DoLet false false (PVar "lo2") (EApp (EApp (EVar "mapExprBinders") (EVar "f")) (EVar "lo"))) (DoExpr (EApp (EApp (EApp (EVar "CRangeArray") (EVar "lo2")) (EApp (EApp (EVar "mapExprBinders") (EVar "f")) (EVar "hi"))) (EVar "incl")))))
(DFunDef false "mapExprBinders" ((PVar "f") (PCon "CBlock" (PVar "stmts"))) (EApp (EVar "CBlock") (EApp (EApp (EVar "map") (EApp (EVar "mapStmtBinders") (EVar "f"))) (EVar "stmts"))))
(DFunDef false "mapExprBinders" (PWild (PCon "CMethod" (PVar "name") (PVar "ev"))) (EApp (EApp (EVar "CMethod") (EVar "name")) (EVar "ev")))
(DFunDef false "mapExprBinders" (PWild (PCon "CDict" (PVar "name") (PVar "rs"))) (EApp (EApp (EVar "CDict") (EVar "name")) (EVar "rs")))
(DFunDef false "mapExprBinders" ((PVar "f") (PCon "CStatic" (PVar "e"))) (EApp (EVar "CStatic") (EApp (EApp (EVar "mapExprBinders") (EVar "f")) (EVar "e"))))
(DTypeSig false "mapFieldBinders" (TyFun (TyCon "BinderWalk") (TyFun (TyCon "CField") (TyCon "CField"))))
(DFunDef false "mapFieldBinders" ((PVar "f") (PCon "CField" (PVar "k") (PVar "o") (PVar "e"))) (EApp (EApp (EApp (EVar "CField") (EVar "k")) (EVar "o")) (EApp (EApp (EVar "mapExprBinders") (EVar "f")) (EVar "e"))))
(DTypeSig false "mapArmBinders" (TyFun (TyCon "BinderWalk") (TyFun (TyCon "CArm") (TyCon "CArm"))))
(DFunDef false "mapArmBinders" ((PVar "f") (PCon "CArm" (PVar "pat") (PVar "guards") (PVar "body"))) (EBlock (DoLet false false (PVar "pat2") (EApp (EApp (EApp (EVar "mapPatBinders") (EVar "f")) (EVar "None")) (EVar "pat"))) (DoLet false false (PVar "guards2") (EApp (EApp (EVar "map") (EApp (EVar "mapGuardBinders") (EVar "f"))) (EVar "guards"))) (DoExpr (EApp (EApp (EApp (EVar "CArm") (EVar "pat2")) (EVar "guards2")) (EApp (EApp (EVar "mapExprBinders") (EVar "f")) (EVar "body"))))))
(DFunDef false "mapArmBinders" ((PVar "f") (PCon "CArmAlt" (PVar "pat") (PVar "guards") (PVar "owner"))) (EBlock (DoLet false false (PVar "pat2") (EApp (EApp (EApp (EVar "mapPatBinders") (EVar "f")) (EVar "None")) (EVar "pat"))) (DoExpr (EApp (EApp (EApp (EVar "CArmAlt") (EVar "pat2")) (EApp (EApp (EVar "map") (EApp (EVar "mapGuardBinders") (EVar "f"))) (EVar "guards"))) (EVar "owner")))))
(DTypeSig false "mapGuardBinders" (TyFun (TyCon "BinderWalk") (TyFun (TyCon "CGuard") (TyCon "CGuard"))))
(DFunDef false "mapGuardBinders" ((PVar "f") (PCon "CGBool" (PVar "c"))) (EApp (EVar "CGBool") (EApp (EApp (EVar "mapExprBinders") (EVar "f")) (EVar "c"))))
(DFunDef false "mapGuardBinders" ((PVar "f") (PCon "CGBind" (PVar "pat") (PVar "e"))) (EBlock (DoLet false false (PVar "pat2") (EApp (EApp (EApp (EVar "mapPatBinders") (EVar "f")) (EVar "None")) (EVar "pat"))) (DoExpr (EApp (EApp (EVar "CGBind") (EVar "pat2")) (EApp (EApp (EVar "mapExprBinders") (EVar "f")) (EVar "e"))))))
(DTypeSig false "mapStmtBinders" (TyFun (TyCon "BinderWalk") (TyFun (TyCon "CStmt") (TyCon "CStmt"))))
(DFunDef false "mapStmtBinders" ((PVar "f") (PCon "CSExpr" (PVar "e"))) (EApp (EVar "CSExpr") (EApp (EApp (EVar "mapExprBinders") (EVar "f")) (EVar "e"))))
(DFunDef false "mapStmtBinders" ((PVar "f") (PCon "CSLet" (PVar "recF") (PVar "pat") (PVar "e"))) (EBlock (DoLet false false (PVar "pat2") (EApp (EApp (EApp (EVar "mapPatBinders") (EVar "f")) (EApp (EVar "Some") (EVar "e"))) (EVar "pat"))) (DoExpr (EApp (EApp (EApp (EVar "CSLet") (EVar "recF")) (EVar "pat2")) (EApp (EApp (EVar "mapExprBinders") (EVar "f")) (EVar "e"))))))
(DFunDef false "mapStmtBinders" ((PVar "f") (PCon "CSAssign" (PVar "x") (PVar "e"))) (EApp (EApp (EVar "CSAssign") (EVar "x")) (EApp (EApp (EVar "mapExprBinders") (EVar "f")) (EVar "e"))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("types" "symbol_origins") ((mem "CoreSymbolOrigins" false) (mem "SymbolOrigin" true))))
(DUse false (UseGroup ("frontend" "route") ((mem "instanceRoute" false) (mem "foldRoutes" false))))
(DUse false (UseGroup ("types" "capability_manifest") ((mem "CapabilityManifest" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Lit" true) (mem "Loc" true) (mem "Pat" true) (mem "RecPatField" true) (mem "Addr" false) (mem "Route" true) (mem "BinderId" true) (mem "noDeclLoc" false) (mem "noBinderId" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromPairs" false) (mem "omInsert" false) (mem "omLookup" false) (mem "omMapValues" false) (mem "omKeys" false) (mem "omSize" false) (mem "omHasKey" false))))
(DUse false (UseGroup ("ir" "extern_types") ((mem "ExternDeclFact" false))))
(DUse false (UseGroup ("types" "runtime_types") ((mem "BinderRow" true) (mem "RuntimeType" true))))
(DUse false (UseGroup ("support" "util") ((mem "lenKey" false) (mem "lookupAssoc" false) (mem "reverseL" false) (mem "splitOnChar" false) (mem "startsWith" false))))
(DData Public "CExpr" () ((variant "CLit" (ConPos (TyCon "Lit"))) (variant "CVar" (ConPos (TyCon "String") (TyCon "Addr"))) (variant "CApp" (ConPos (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "CExpr")) (TyCon "CallSite"))) (variant "CLam" (ConPos (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "CExpr"))) (variant "CLet" (ConPos (TyCon "Bool") (TyCon "Pat") (TyCon "CExpr") (TyCon "CExpr"))) (variant "CLetGroup" (ConPos (TyApp (TyCon "List") (TyCon "CBind")) (TyCon "CExpr"))) (variant "CMatch" (ConPos (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "CArm")))) (variant "CDecision" (ConPos (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "CArm")) (TyCon "CTree"))) (variant "CIf" (ConPos (TyCon "CExpr") (TyCon "CExpr") (TyCon "CExpr"))) (variant "CBinPrim" (ConPos (TyCon "String") (TyCon "CExpr") (TyCon "CExpr") (TyCon "String") (TyCon "Loc"))) (variant "CUnOp" (ConPos (TyCon "String") (TyCon "CExpr") (TyCon "String") (TyCon "Loc"))) (variant "CTuple" (ConPos (TyApp (TyCon "List") (TyCon "CExpr")))) (variant "CList" (ConPos (TyApp (TyCon "List") (TyCon "CExpr")))) (variant "CRecord" (ConPos (TyCon "String") (TyApp (TyCon "List") (TyCon "CField")))) (variant "CFieldAccess" (ConPos (TyCon "CExpr") (TyCon "String") (TyCon "String") (TyCon "Int"))) (variant "CRecordUpdate" (ConPos (TyCon "String") (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "CField")))) (variant "CVariantUpdate" (ConPos (TyCon "String") (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "CField")))) (variant "CArray" (ConPos (TyApp (TyCon "List") (TyCon "CExpr")))) (variant "CRangeList" (ConPos (TyCon "CExpr") (TyCon "CExpr") (TyCon "Bool"))) (variant "CRangeArray" (ConPos (TyCon "CExpr") (TyCon "CExpr") (TyCon "Bool"))) (variant "CBlock" (ConPos (TyApp (TyCon "List") (TyCon "CStmt")))) (variant "CMethod" (ConPos (TyCon "String") (TyCon "MethodEvidence"))) (variant "CDict" (ConPos (TyCon "String") (TyApp (TyCon "List") (TyCon "Route")))) (variant "CStatic" (ConPos (TyCon "CExpr")))) ())
(DData Public "MethodEvidence" () ((variant "MethodEvidence" (ConNamed (field "meIface" (TyCon "String")) (field "meArity" (TyCon "Int")) (field "meDispatch" (TyCon "Route")) (field "mePrereqs" (TyApp (TyCon "List") (TyCon "Route"))) (field "meContext" (TyApp (TyCon "List") (TyCon "Route")))))) ())
(DTypeSig true "givenNames" (TyFun (TyApp (TyCon "List") (TyCon "Route")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "givenNames" ((PVar "routes")) (ELetGroup ((lgb "noteGiven" (clause ((PVar "names") (PCon "RDict" (PVar "d"))) (EBinOp "::" (EVar "d") (EVar "names"))) (clause ((PVar "names") (PCon "RDictFwd" (PVar "d"))) (EBinOp "::" (EVar "d") (EVar "names"))) (clause ((PVar "names") (PCon "RKey" PWild PWild PWild PWild)) (EVar "names")) (clause ((PVar "names") (PCon "RProj" PWild PWild)) (EVar "names")) (clause ((PVar "names") (PCon "RNone")) (EVar "names")) (clause ((PVar "names") (PCon "RScalar" PWild)) (EVar "names")))) (EApp (EVar "reverseL") (EApp (EApp (EApp (EVar "foldRoutes") (EVar "noteGiven")) (EListLit)) (EVar "routes")))))
(DTypeSig true "isGivenRooted" (TyFun (TyCon "Route") (TyCon "Bool")))
(DFunDef false "isGivenRooted" ((PCon "RDict" PWild)) (EVar "True"))
(DFunDef false "isGivenRooted" ((PCon "RDictFwd" PWild)) (EVar "True"))
(DFunDef false "isGivenRooted" ((PCon "RProj" PWild PWild)) (EVar "True"))
(DFunDef false "isGivenRooted" ((PCon "RKey" PWild PWild PWild PWild)) (EVar "False"))
(DFunDef false "isGivenRooted" ((PCon "RNone")) (EVar "False"))
(DFunDef false "isGivenRooted" ((PCon "RScalar" PWild)) (EVar "False"))
(DTypeSig true "instanceWord" (TyFun (TyCon "Route") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "instanceWord" ((PCon "RKey" PWild (PVar "word") PWild PWild)) (EApp (EVar "Some") (EVar "word")))
(DFunDef false "instanceWord" (PWild) (EVar "None"))
(DTypeSig true "receiverEvidence" (TyFun (TyCon "MethodEvidence") (TyCon "Route")))
(DFunDef false "receiverEvidence" ((PCon "MethodEvidence" PWild PWild (PCon "RKey" PWild (PVar "word") PWild (PVar "sups")) (PVar "prereqs") PWild)) (EApp (EApp (EApp (EVar "instanceRoute") (EVar "word")) (EVar "prereqs")) (EVar "sups")))
(DFunDef false "receiverEvidence" ((PVar "ev")) (EFieldAccess (EVar "ev") "meDispatch"))
(DData Public "CallMode" () ((variant "CallExact" (ConPos)) (variant "CallPartial" (ConPos (TyCon "Int"))) (variant "CallOver" (ConPos (TyCon "Int"))) (variant "CallDynamic" (ConPos))) ())
(DData Public "CallSite" () ((variant "CallSite" (ConPos (TyCon "CallMode") (TyCon "Bool") (TyCon "Loc")))) ())
(DTypeSig true "mkApp" (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyCon "CExpr"))))
(DFunDef false "mkApp" ((PVar "f") (PList)) (EVar "f"))
(DFunDef false "mkApp" ((PCon "CApp" (PVar "f") (PVar "args") (PCon "CallSite" PWild PWild (PVar "loc"))) (PVar "more")) (EApp (EApp (EApp (EVar "CApp") (EVar "f")) (EBinOp "++" (EVar "args") (EVar "more"))) (EApp (EApp (EApp (EVar "CallSite") (EVar "CallDynamic")) (EVar "False")) (EVar "loc"))))
(DFunDef false "mkApp" ((PVar "f") (PVar "args")) (EApp (EApp (EApp (EVar "CApp") (EVar "f")) (EVar "args")) (EVar "undecidedCall")))
(DTypeSig true "undecidedCall" (TyCon "CallSite"))
(DFunDef false "undecidedCall" () (EApp (EApp (EApp (EVar "CallSite") (EVar "CallDynamic")) (EVar "False")) (EVar "noDeclLoc")))
(DTypeSig true "leadingDictParams" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Int")))
(DFunDef false "leadingDictParams" ((PCons (PCon "PVar" (PVar "x") PWild PWild) (PVar "rest"))) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "$dict"))) (EVar "x")) (EBinOp "+" (ELit (LInt 1)) (EApp (EVar "leadingDictParams") (EVar "rest"))) (ELit (LInt 0))))
(DFunDef false "leadingDictParams" (PWild) (ELit (LInt 0)))
(DTypeSig true "entryParts" (TyFun (TyCon "CImplEntry") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "CExpr"))))
(DFunDef false "entryParts" ((PCon "CImplEntry" PWild PWild PWild (PCon "CImplTagged" PWild PWild PWild PWild PWild (PVar "pats") (PVar "body")))) (ETuple (EVar "pats") (EVar "body")))
(DFunDef false "entryParts" ((PCon "CImplEntry" PWild PWild PWild (PCon "CImplDefault" PWild PWild PWild PWild PWild (PVar "pats") (PVar "body")))) (ETuple (EVar "pats") (EVar "body")))
(DTypeSig true "entryBody" (TyFun (TyCon "CImplEntry") (TyCon "CExpr")))
(DFunDef false "entryBody" ((PVar "ent")) (EApp (EVar "snd") (EApp (EVar "entryParts") (EVar "ent"))))
(DTypeSig true "entryMethod" (TyFun (TyCon "CImplEntry") (TyCon "String")))
(DFunDef false "entryMethod" ((PCon "CImplEntry" (PVar "m") PWild PWild PWild)) (EVar "m"))
(DTypeSig true "entryIface" (TyFun (TyCon "CImplEntry") (TyCon "String")))
(DFunDef false "entryIface" ((PCon "CImplEntry" PWild PWild PWild (PCon "CImplTagged" PWild PWild (PVar "iface") PWild PWild PWild PWild))) (EVar "iface"))
(DFunDef false "entryIface" ((PCon "CImplEntry" PWild PWild PWild (PCon "CImplDefault" (PVar "iface") PWild PWild PWild PWild PWild PWild))) (EVar "iface"))
(DTypeSig true "entryTag" (TyFun (TyCon "CImplEntry") (TyCon "String")))
(DFunDef false "entryTag" ((PCon "CImplEntry" PWild PWild PWild (PCon "CImplTagged" (PVar "tag") PWild PWild PWild PWild PWild PWild))) (EVar "tag"))
(DFunDef false "entryTag" ((PCon "CImplEntry" PWild PWild PWild (PCon "CImplDefault" PWild (PVar "tag") PWild PWild PWild PWild PWild))) (EVar "tag"))
(DTypeSig true "entryKey" (TyFun (TyCon "CImplEntry") (TyCon "String")))
(DFunDef false "entryKey" ((PCon "CImplEntry" PWild PWild PWild (PCon "CImplTagged" PWild (PVar "key") PWild PWild PWild PWild PWild))) (EVar "key"))
(DFunDef false "entryKey" ((PCon "CImplEntry" PWild PWild PWild (PCon "CImplDefault" PWild PWild (PVar "key") PWild PWild PWild PWild))) (EVar "key"))
(DTypeSig true "entryValueArity" (TyFun (TyCon "CImplEntry") (TyCon "Int")))
(DFunDef false "entryValueArity" ((PVar "entry")) (EBlock (DoLet false false (PTuple (PVar "pats") PWild) (EApp (EVar "entryParts") (EVar "entry"))) (DoExpr (EBinOp "-" (EApp (EMethodRef "length") (EVar "pats")) (EApp (EVar "leadingDictParams") (EVar "pats"))))))
(DTypeSig true "entryIdentity" (TyFun (TyCon "CImplEntry") (TyCon "String")))
(DFunDef false "entryIdentity" ((PCon "CImplEntry" PWild PWild PWild (PCon "CImplTagged" (PVar "tag") (PVar "key") (PVar "iface") PWild PWild PWild PWild))) (EBinOp "++" (EBinOp "++" (EApp (EVar "lenKey") (EVar "tag")) (EApp (EVar "lenKey") (EVar "key"))) (EVar "iface")))
(DFunDef false "entryIdentity" ((PCon "CImplEntry" PWild PWild PWild (PCon "CImplDefault" (PVar "iface") (PVar "tag") (PVar "key") PWild PWild PWild PWild))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "lenKey") (EVar "tag")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "lenKey") (EVar "key")))) (ELit (LString "default "))) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString ""))))
(DData Public "CField" () ((variant "CField" (ConPos (TyCon "String") (TyCon "Int") (TyCon "CExpr")))) ())
(DData Public "CArm" () ((variant "CArm" (ConPos (TyCon "Pat") (TyApp (TyCon "List") (TyCon "CGuard")) (TyCon "CExpr"))) (variant "CArmAlt" (ConPos (TyCon "Pat") (TyApp (TyCon "List") (TyCon "CGuard")) (TyCon "Int")))) ())
(DData Public "CGuard" () ((variant "CGBool" (ConPos (TyCon "CExpr"))) (variant "CGBind" (ConPos (TyCon "Pat") (TyCon "CExpr")))) ())
(DData Public "CTree" () ((variant "CTFail" (ConPos (TyCon "FailSite"))) (variant "CTLeaf" (ConPos (TyCon "Int"))) (variant "CTGuard" (ConPos (TyCon "Int") (TyCon "CTree"))) (variant "CTSwitch" (ConPos (TyApp (TyCon "List") (TyCon "CTBranch")) (TyCon "CTree"))) (variant "CTDrop" (ConPos (TyCon "CTree")))) ())
(DData Public "FailSite" () ((variant "NoArm" (ConPos (TyCon "Loc"))) (variant "LetRefuted" (ConPos (TyCon "Loc"))) (variant "VariantMiss" (ConPos (TyCon "Loc") (TyCon "String")))) ())
(DData Public "CTBranch" () ((variant "CTBranch" (ConPos (TyCon "CHead") (TyCon "CTree")))) ())
(DData Public "CHead" () ((variant "HCon" (ConPos (TyCon "String") (TyCon "Int"))) (variant "HTuple" (ConPos (TyCon "Int"))) (variant "HCons" (ConPos)) (variant "HNil" (ConPos)) (variant "HUnit" (ConPos)) (variant "HLit" (ConPos (TyCon "Lit")))) ())
(DData Public "CStmt" () ((variant "CSExpr" (ConPos (TyCon "CExpr"))) (variant "CSLet" (ConPos (TyCon "Bool") (TyCon "Pat") (TyCon "CExpr"))) (variant "CSAssign" (ConPos (TyCon "String") (TyCon "CExpr")))) ())
(DData Public "CBind" () ((variant "CBind" (ConPos (TyCon "String") (TyApp (TyCon "List") (TyCon "CClause")) (TyCon "Loc") (TyCon "BinderId")))) ())
(DTypeSig true "synthBind" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CClause")) (TyCon "CBind"))))
(DFunDef false "synthBind" ((PVar "name") (PVar "clauses")) (EApp (EApp (EApp (EApp (EVar "CBind") (EVar "name")) (EVar "clauses")) (EVar "noDeclLoc")) (EVar "noBinderId")))
(DTypeSig true "siteSentinelName" (TyCon "String"))
(DFunDef false "siteSentinelName" () (ELit (LString "$site")))
(DTypeSig true "runtimeBoundHeads" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))))
(DFunDef false "runtimeBoundHeads" () (EListLit (ETuple (ELit (LString "$withFileReadBound")) (ELit (LInt 0))) (ETuple (ELit (LString "$withFileWriteBound")) (ELit (LInt 1))) (ETuple (ELit (LString "$withExecBound")) (ELit (LInt 2))) (ETuple (ELit (LString "$withNetBound")) (ELit (LInt 3)))))
(DTypeSig true "runtimeBoundKind" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Int"))))
(DFunDef false "runtimeBoundKind" ((PVar "name")) (EApp (EApp (EVar "lookupAssoc") (EVar "name")) (EVar "runtimeBoundHeads")))
(DTypeSig true "isRuntimeBoundHead" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isRuntimeBoundHead" ((PVar "name")) (EApp (EVar "isSome") (EApp (EVar "runtimeBoundKind") (EVar "name"))))
(DTypeSig true "intNumTestName" (TyCon "String"))
(DFunDef false "intNumTestName" () (ELit (LString "$isIntNum")))
(DTypeSig true "intNumKey" (TyCon "String"))
(DFunDef false "intNumKey" () (ELit (LString "core::Num|Int|")))
(DTypeSig true "floatNumKey" (TyCon "String"))
(DFunDef false "floatNumKey" () (ELit (LString "core::Num|Float|")))
(DTypeSig true "siteRef" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "Loc"))))
(DFunDef false "siteRef" ((PVar "table") (PVar "index")) (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EBinOp "++" (ELit (LString "@")) (EVar "table"))) (EMethodRef "index")) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))))
(DTypeSig true "siteRefOf" (TyFun (TyCon "Loc") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Int")))))
(DFunDef false "siteRefOf" ((PCon "Loc" (PVar "file") (PVar "index") PWild PWild PWild)) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "@"))) (EVar "file")) (EApp (EVar "Some") (ETuple (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 1))) (EApp (EVar "stringLength") (EVar "file"))) (EVar "file")) (EMethodRef "index"))) (EVar "None")))
(DData Public "CClause" () ((variant "CClause" (ConPos (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "CExpr")))) ())
(DData Public "CImplEntry" () ((variant "CImplEntry" (ConPos (TyCon "String") (TyCon "Int") (TyCon "Int") (TyCon "CImplBody")))) ())
(DData Public "CImplBody" () ((variant "CImplTagged" (ConPos (TyCon "String") (TyCon "String") (TyCon "String") (TyCon "ImplSym") (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "CExpr"))) (variant "CImplDefault" (ConPos (TyCon "String") (TyCon "String") (TyCon "String") (TyCon "ImplSym") (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "CExpr")))) ())
(DData Public "ImplSym" () ((variant "ImplSym" (ConPos (TyCon "String") (TyCon "String") (TyCon "String")))) ())
(DTypeSig true "noImplSym" (TyCon "ImplSym"))
(DFunDef false "noImplSym" () (EApp (EApp (EApp (EVar "ImplSym") (ELit (LString ""))) (ELit (LString ""))) (ELit (LString ""))))
(DTypeSig true "ifaceMethodArityKey" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "ifaceMethodArityKey" ((PVar "ifaceWord") (PVar "mname")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "ifaceWord"))) (ELit (LString "#"))) (EApp (EVar "$core.display") (EVar "mname"))) (ELit (LString ""))))
(DData Public "CProgram" () ((variant "CProgram" (ConPos (TyApp (TyCon "List") (TyCon "CBind")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyApp (TyCon "List") (TyCon "CImplEntry")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyCon "DeclFacts")))) ())
(DData Public "MethodResultFact" () ((variant "MethodResultFact" (ConNamed (field "iface" (TyCon "String")) (field "method" (TyCon "String")) (field "returnsHead" (TyCon "Bool")) (field "callbackPositions" (TyApp (TyCon "List") (TyCon "Int"))) (field "valueArity" (TyCon "Int"))))) ())
(DImpl true "Eq" ((TyCon "MethodResultFact")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "MethodResultFact" ((rf "iface" (PVar "$der$a0")) (rf "method" (PVar "$der$a1")) (rf "returnsHead" (PVar "$der$a2")) (rf "callbackPositions" (PVar "$der$a3")) (rf "valueArity" (PVar "$der$a4"))) false) (PRec "MethodResultFact" ((rf "iface" (PVar "$der$b0")) (rf "method" (PVar "$der$b1")) (rf "returnsHead" (PVar "$der$b2")) (rf "callbackPositions" (PVar "$der$b3")) (rf "valueArity" (PVar "$der$b4"))) false)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a4")) (EVar "$der$b4"))))))))
(DImpl true "Debug" ((TyCon "MethodResultFact")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "MethodResultFact" ((rf "iface" (PVar "$der$a0")) (rf "method" (PVar "$der$a1")) (rf "returnsHead" (PVar "$der$a2")) (rf "callbackPositions" (PVar "$der$a3")) (rf "valueArity" (PVar "$der$a4"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "MethodResultFact {")) (ELit (LString " iface = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", method = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", returnsHead = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString ", callbackPositions = "))) (EApp (EVar "$core.debug") (EVar "$der$a3"))) (ELit (LString ", valueArity = "))) (EApp (EVar "$core.debug") (EVar "$der$a4"))) (ELit (LString " }"))))))))
(DData Public "EntryFact" () ((variant "EntryFact" (ConNamed (field "entryMainIsUnit" (TyCon "Bool")) (field "entryMainIsFloat" (TyCon "Bool"))))) ())
(DData Public "LinkedBinding" () ((variant "LinkedBinding" (ConNamed (field "lbName" (TyCon "String")) (field "lbOwner" (TyCon "String")) (field "lbArity" (TyCon "Int")) (field "lbDicts" (TyCon "Int"))))) ())
(DImpl true "Eq" ((TyCon "LinkedBinding")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "LinkedBinding" ((rf "lbName" (PVar "$der$a0")) (rf "lbOwner" (PVar "$der$a1")) (rf "lbArity" (PVar "$der$a2")) (rf "lbDicts" (PVar "$der$a3"))) false) (PRec "LinkedBinding" ((rf "lbName" (PVar "$der$b0")) (rf "lbOwner" (PVar "$der$b1")) (rf "lbArity" (PVar "$der$b2")) (rf "lbDicts" (PVar "$der$b3"))) false)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))))))))
(DImpl true "Debug" ((TyCon "LinkedBinding")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "LinkedBinding" ((rf "lbName" (PVar "$der$a0")) (rf "lbOwner" (PVar "$der$a1")) (rf "lbArity" (PVar "$der$a2")) (rf "lbDicts" (PVar "$der$a3"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "LinkedBinding {")) (ELit (LString " lbName = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", lbOwner = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", lbArity = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString ", lbDicts = "))) (EApp (EVar "$core.debug") (EVar "$der$a3"))) (ELit (LString " }"))))))))
(DData Public "LinkedMethod" () ((variant "LinkedMethod" (ConNamed (field "lmMethod" (TyCon "String")) (field "lmArity" (TyCon "Int"))))) ())
(DImpl true "Eq" ((TyCon "LinkedMethod")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "LinkedMethod" ((rf "lmMethod" (PVar "$der$a0")) (rf "lmArity" (PVar "$der$a1"))) false) (PRec "LinkedMethod" ((rf "lmMethod" (PVar "$der$b0")) (rf "lmArity" (PVar "$der$b1"))) false)) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))))))))
(DImpl true "Debug" ((TyCon "LinkedMethod")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "LinkedMethod" ((rf "lmMethod" (PVar "$der$a0")) (rf "lmArity" (PVar "$der$a1"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "LinkedMethod {")) (ELit (LString " lmMethod = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", lmArity = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString " }"))))))))
(DData Public "LinkedInstance" () ((variant "LinkedInstance" (ConNamed (field "liKey" (TyCon "String")) (field "liIface" (TyCon "String")) (field "liSupers" (TyCon "Int")) (field "liRequires" (TyCon "Int")) (field "liSlots" (TyCon "Int")) (field "liMethods" (TyApp (TyCon "List") (TyCon "LinkedMethod")))))) ())
(DImpl true "Eq" ((TyCon "LinkedInstance")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "LinkedInstance" ((rf "liKey" (PVar "$der$a0")) (rf "liIface" (PVar "$der$a1")) (rf "liSupers" (PVar "$der$a2")) (rf "liRequires" (PVar "$der$a3")) (rf "liSlots" (PVar "$der$a4")) (rf "liMethods" (PVar "$der$a5"))) false) (PRec "LinkedInstance" ((rf "liKey" (PVar "$der$b0")) (rf "liIface" (PVar "$der$b1")) (rf "liSupers" (PVar "$der$b2")) (rf "liRequires" (PVar "$der$b3")) (rf "liSlots" (PVar "$der$b4")) (rf "liMethods" (PVar "$der$b5"))) false)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a4")) (EVar "$der$b4"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a5")) (EVar "$der$b5"))))))))
(DImpl true "Debug" ((TyCon "LinkedInstance")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "LinkedInstance" ((rf "liKey" (PVar "$der$a0")) (rf "liIface" (PVar "$der$a1")) (rf "liSupers" (PVar "$der$a2")) (rf "liRequires" (PVar "$der$a3")) (rf "liSlots" (PVar "$der$a4")) (rf "liMethods" (PVar "$der$a5"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "LinkedInstance {")) (ELit (LString " liKey = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", liIface = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", liSupers = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString ", liRequires = "))) (EApp (EVar "$core.debug") (EVar "$der$a3"))) (ELit (LString ", liSlots = "))) (EApp (EVar "$core.debug") (EVar "$der$a4"))) (ELit (LString ", liMethods = "))) (EApp (EVar "$core.debug") (EVar "$der$a5"))) (ELit (LString " }"))))))))
(DData Public "Unfolding" () ((variant "Literal" (ConPos (TyCon "Lit"))) (variant "NullaryCtor" (ConPos (TyCon "String"))) (variant "Identity" (ConPos)) (variant "Forward" (ConPos (TyCon "Int") (TyCon "UnfoldHead") (TyCon "Loc"))) (variant "ForwardAtLeast" (ConPos (TyCon "Int") (TyCon "Int") (TyCon "Int") (TyCon "UnfoldHead") (TyCon "Loc"))) (variant "ForwardWithLiteral" (ConPos (TyCon "Lit") (TyCon "Int") (TyCon "UnfoldHead") (TyCon "Loc")))) ())
(DData Public "UnfoldHead" () ((variant "HeadVar" (ConPos (TyCon "String") (TyCon "Addr"))) (variant "HeadMethod" (ConPos (TyCon "String") (TyCon "MethodEvidence"))) (variant "HeadDict" (ConPos (TyCon "String") (TyApp (TyCon "List") (TyCon "Route"))))) ())
(DData Public "UnfoldTarget" () ((variant "TopLevel" (ConPos (TyCon "String"))) (variant "ImplEntry" (ConPos (TyCon "String") (TyCon "String")))) ())
(DData Public "LinkedUnfolding" () ((variant "LinkedUnfolding" (ConNamed (field "luTarget" (TyCon "UnfoldTarget")) (field "luUnfolding" (TyCon "Unfolding"))))) ())
(DData Public "LinkedRows" () ((variant "LinkedRows" (ConNamed (field "linkedBindings" (TyApp (TyCon "List") (TyCon "LinkedBinding"))) (field "linkedInstances" (TyApp (TyCon "List") (TyCon "LinkedInstance"))) (field "linkedUnfoldings" (TyApp (TyCon "List") (TyCon "LinkedUnfolding"))) (field "linkedTables" (TyCon "LinkedTables")) (field "linkedUnit" (TyApp (TyCon "Option") (TyCon "String"))) (field "linkedExposed" (TyCon "ExposedBodies"))))) ())
(DData Abstract "ExposedBodies" () ((variant "ExposedBodies" (ConNamed (field "exFunctions" (TyApp (TyCon "OrdMap") (TyCon "CBind"))) (field "exEntries" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "CImplEntry")))) (field "exReads" (TyApp (TyCon "Option") (TyCon "BodyReads")))))) ())
(DData Private "BodyReads" () ((variant "BodyReads" (ConNamed (field "readFunctions" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Unit")))) (field "readEntries" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Unit")))) (field "readBinders" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Unit"))))))) ())
(DTypeSig false "noBodies" (TyCon "ExposedBodies"))
(DFunDef false "noBodies" () (ERecordCreate "ExposedBodies" ((fa "exFunctions" (EVar "omEmpty")) (fa "exEntries" (EVar "omEmpty")) (fa "exReads" (EVar "None")))))
(DData Public "LinkedTables" () ((variant "LinkedTables" (ConNamed (field "ltArities" (TyApp (TyCon "OrdMap") (TyCon "Int"))) (field "ltDicts" (TyApp (TyCon "OrdMap") (TyCon "Int"))) (field "ltEntries" (TyApp (TyCon "OrdMap") (TyCon "Int"))) (field "ltLeast" (TyApp (TyCon "OrdMap") (TyCon "Int")))))) ())
(DTypeSig true "linkedRowsOf" (TyFun (TyApp (TyCon "List") (TyCon "LinkedBinding")) (TyFun (TyApp (TyCon "List") (TyCon "LinkedInstance")) (TyFun (TyApp (TyCon "List") (TyCon "LinkedUnfolding")) (TyCon "LinkedRows")))))
(DFunDef false "linkedRowsOf" ((PVar "bindings") (PVar "instances") (PVar "unfoldings")) (EBlock (DoLet false false (PVar "byName") (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EMethodRef "map") (ELam ((PVar "b")) (ELet false PWild (EAnnot (EVar "b") (TyCon "LinkedBinding")) (ETuple (EFieldAccess (EVar "b") "lbName") (EVar "b"))))) (EVar "bindings"))) (EVar "omEmpty"))) (DoExpr (ERecordCreate "LinkedRows" ((fa "linkedBindings" (EVar "bindings")) (fa "linkedInstances" (EVar "instances")) (fa "linkedUnfoldings" (EVar "unfoldings")) (fa "linkedTables" (ERecordCreate "LinkedTables" ((fa "ltArities" (EApp (EApp (EVar "omMapValues") (ELam ((PVar "b")) (ELet false PWild (EAnnot (EVar "b") (TyCon "LinkedBinding")) (EFieldAccess (EVar "b") "lbArity")))) (EVar "byName"))) (fa "ltDicts" (EApp (EApp (EVar "omMapValues") (ELam ((PVar "b")) (ELet false PWild (EAnnot (EVar "b") (TyCon "LinkedBinding")) (EFieldAccess (EVar "b") "lbDicts")))) (EVar "byName"))) (fa "ltEntries" (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EDictApp "flatMap") (EVar "linkedEntryRows")) (EVar "instances"))) (EVar "omEmpty"))) (fa "ltLeast" (EApp (EApp (EApp (EMethodRef "fold") (EVar "leastLinkedArity")) (EVar "omEmpty")) (EVar "instances")))))) (fa "linkedUnit" (EVar "None")) (fa "linkedExposed" (EVar "noBodies")))))))
(DTypeSig true "exposeBodies" (TyFun (TyCon "LinkedRows") (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyFun (TyApp (TyCon "List") (TyCon "CImplEntry")) (TyCon "LinkedRows")))))
(DFunDef false "exposeBodies" ((PVar "rows") (PVar "binds") (PVar "entries")) (EBlock (DoLet false false (PVar "exposed") (EFieldAccess (EVar "rows") "linkedExposed")) (DoExpr (ERecordUpdate (EVar "rows") ((fa "linkedExposed" (ERecordUpdate (EVar "exposed") ((fa "exFunctions" (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EMethodRef "map") (ELam ((PAs "b" (PCon "CBind" (PVar "name") PWild PWild PWild))) (ETuple (EVar "name") (EVar "b")))) (EVar "binds"))) (EFieldAccess (EVar "exposed") "exFunctions"))) (fa "exEntries" (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "ent")) (EBlock (DoLet false false (PVar "key") (EApp (EApp (EVar "entryArityKey") (EApp (EVar "entryMethod") (EVar "ent"))) (EApp (EVar "entryKey") (EVar "ent")))) (DoExpr (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EBinOp "++" (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "key")) (EVar "acc"))) (EListLit (EVar "ent")))) (EVar "acc")))))) (EFieldAccess (EVar "exposed") "exEntries")) (EVar "entries")))))))))))
(DTypeSig true "notingReads" (TyFun (TyCon "LinkedRows") (TyCon "LinkedRows")))
(DFunDef false "notingReads" ((PVar "rows")) (EBlock (DoLet false false (PVar "exposed") (EFieldAccess (EVar "rows") "linkedExposed")) (DoExpr (ERecordUpdate (EVar "rows") ((fa "linkedExposed" (ERecordUpdate (EVar "exposed") ((fa "exReads" (EApp (EVar "Some") (ERecordCreate "BodyReads" ((fa "readFunctions" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "readEntries" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "readBinders" (EApp (EVar "Ref") (EVar "omEmpty")))))))))))))))
(DTypeSig true "bodyReads" (TyFun (TyCon "LinkedRows") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "bodyReads" ((PVar "rows")) (EMatch (EFieldAccess (EFieldAccess (EVar "rows") "linkedExposed") "exReads") (arm (PCon "Some" (PVar "reads")) () (ETuple (EApp (EVar "omKeys") (EUnOp "!" (EFieldAccess (EVar "reads") "readFunctions"))) (EApp (EVar "omKeys") (EUnOp "!" (EFieldAccess (EVar "reads") "readEntries"))))) (arm (PCon "None") () (ETuple (EListLit) (EListLit)))))
(DTypeSig true "bodiesRead" (TyFun (TyCon "LinkedRows") (TyTuple (TyApp (TyCon "List") (TyCon "CBind")) (TyApp (TyCon "List") (TyCon "CImplEntry")))))
(DFunDef false "bodiesRead" ((PVar "rows")) (EBlock (DoLet false false (PVar "exposed") (EFieldAccess (EVar "rows") "linkedExposed")) (DoLet false false (PTuple (PVar "functions") (PVar "entries")) (EApp (EVar "bodyReads") (EVar "rows"))) (DoExpr (ETuple (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "name")) (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EVar "exposed") "exFunctions")))) (EVar "functions")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "key")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "key")) (EFieldAccess (EVar "exposed") "exEntries"))))) (EVar "entries"))))))
(DTypeSig true "noteBinderAsked" (TyFun (TyCon "LinkedRows") (TyFun (TyCon "String") (TyCon "Unit"))))
(DFunDef false "noteBinderAsked" ((PVar "rows") (PVar "name")) (EApp (EApp (EVar "noteRead") (EApp (EApp (EMethodRef "map") (ELam ((PVar "reads")) (EFieldAccess (EAnnot (EVar "reads") (TyCon "BodyReads")) "readBinders"))) (EFieldAccess (EFieldAccess (EVar "rows") "linkedExposed") "exReads"))) (EVar "name")))
(DTypeSig true "bindersAsked" (TyFun (TyCon "LinkedRows") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "bindersAsked" ((PVar "rows")) (EMatch (EFieldAccess (EFieldAccess (EVar "rows") "linkedExposed") "exReads") (arm (PCon "Some" (PVar "reads")) () (EApp (EVar "omKeys") (EUnOp "!" (EFieldAccess (EVar "reads") "readBinders")))) (arm (PCon "None") () (EListLit))))
(DTypeSig true "linkedBody" (TyFun (TyCon "LinkedRows") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "CBind")))))
(DFunDef false "linkedBody" ((PVar "rows") (PVar "f")) (EBlock (DoLet false false (PVar "exposed") (EFieldAccess (EVar "rows") "linkedExposed")) (DoExpr (EApp (EApp (EVar "noteRead") (EApp (EApp (EMethodRef "map") (ELam ((PVar "reads")) (EFieldAccess (EAnnot (EVar "reads") (TyCon "BodyReads")) "readFunctions"))) (EFieldAccess (EVar "exposed") "exReads"))) (EVar "f"))) (DoExpr (EApp (EApp (EVar "omLookup") (EVar "f")) (EFieldAccess (EVar "exposed") "exFunctions")))))
(DTypeSig true "linkedEntryBody" (TyFun (TyCon "LinkedRows") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "CImplEntry"))))))
(DFunDef false "linkedEntryBody" ((PVar "rows") (PVar "key")) (EBlock (DoLet false false (PVar "exposed") (EFieldAccess (EVar "rows") "linkedExposed")) (DoExpr (EApp (EApp (EVar "noteRead") (EApp (EApp (EMethodRef "map") (ELam ((PVar "reads")) (EFieldAccess (EAnnot (EVar "reads") (TyCon "BodyReads")) "readEntries"))) (EFieldAccess (EVar "exposed") "exReads"))) (EVar "key"))) (DoExpr (EApp (EApp (EVar "omLookup") (EVar "key")) (EFieldAccess (EVar "exposed") "exEntries")))))
(DTypeSig true "exposesNothing" (TyFun (TyCon "LinkedRows") (TyCon "Bool")))
(DFunDef false "exposesNothing" ((PVar "rows")) (EBinOp "&&" (EBinOp "&&" (EApp (EVar "isNone") (EFieldAccess (EFieldAccess (EVar "rows") "linkedExposed") "exReads")) (EBinOp "==" (EApp (EVar "omSize") (EFieldAccess (EFieldAccess (EVar "rows") "linkedExposed") "exFunctions")) (ELit (LInt 0)))) (EBinOp "==" (EApp (EVar "omSize") (EFieldAccess (EFieldAccess (EVar "rows") "linkedExposed") "exEntries")) (ELit (LInt 0)))))
(DTypeSig false "noteRead" (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Unit")))) (TyFun (TyCon "String") (TyCon "Unit"))))
(DFunDef false "noteRead" ((PCon "None") PWild) (ELit LUnit))
(DFunDef false "noteRead" ((PCon "Some" (PVar "asked")) (PVar "name")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "name")) (EUnOp "!" (EVar "asked"))) (ELit LUnit) (EApp (EApp (EVar "$setRef") (EVar "asked")) (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (ELit LUnit)) (EUnOp "!" (EVar "asked"))))))
(DTypeSig true "unitRows" (TyFun (TyCon "String") (TyFun (TyCon "LinkedRows") (TyCon "LinkedRows"))))
(DFunDef false "unitRows" ((PVar "mid") (PVar "rows")) (ERecordUpdate (EVar "rows") ((fa "linkedUnit" (EApp (EVar "Some") (EVar "mid"))))))
(DTypeSig true "unitTag" (TyFun (TyCon "LinkedRows") (TyCon "String")))
(DFunDef false "unitTag" ((PVar "rows")) (EMatch (EFieldAccess (EVar "rows") "linkedUnit") (arm (PCon "Some" (PVar "mid")) () (EBinOp "++" (EBinOp "++" (ELit (LString "$unit$")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString "")))) (arm (PCon "None") () (ELit (LString "")))))
(DTypeSig true "extendLinkedBindings" (TyFun (TyCon "LinkedRows") (TyFun (TyApp (TyCon "List") (TyCon "LinkedBinding")) (TyCon "LinkedRows"))))
(DFunDef false "extendLinkedBindings" ((PVar "rows") (PVar "bindings")) (EBlock (DoLet false true (PVar "add") (ELam ((PVar "tables")) (ELam ((PVar "row")) (EBlock (DoLet false false (PTuple (PVar "arities") (PVar "dicts")) (EVar "tables")) (DoLet false false (PVar "b") (EAnnot (EVar "row") (TyCon "LinkedBinding"))) (DoExpr (ETuple (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "b") "lbName")) (EFieldAccess (EVar "b") "lbArity")) (EVar "arities")) (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "b") "lbName")) (EFieldAccess (EVar "b") "lbDicts")) (EVar "dicts")))))))) (DoLet false false (PVar "tables") (EFieldAccess (EVar "rows") "linkedTables")) (DoLet false false (PTuple (PVar "arities") (PVar "dicts")) (EApp (EApp (EApp (EMethodRef "fold") (EMethodRef "add")) (ETuple (EFieldAccess (EVar "tables") "ltArities") (EFieldAccess (EVar "tables") "ltDicts"))) (EVar "bindings"))) (DoExpr (ERecordUpdate (EVar "rows") ((fa "linkedBindings" (EBinOp "++" (EFieldAccess (EVar "rows") "linkedBindings") (EVar "bindings"))) (fa "linkedTables" (ERecordUpdate (EVar "tables") ((fa "ltArities" (EVar "arities")) (fa "ltDicts" (EVar "dicts"))))))))))
(DTypeSig true "extendLinkedInstances" (TyFun (TyCon "LinkedRows") (TyFun (TyApp (TyCon "List") (TyCon "LinkedInstance")) (TyCon "LinkedRows"))))
(DFunDef false "extendLinkedInstances" ((PVar "rows") (PVar "instances")) (EBlock (DoLet false false (PVar "tables") (EFieldAccess (EVar "rows") "linkedTables")) (DoExpr (ERecordUpdate (EVar "rows") ((fa "linkedInstances" (EBinOp "++" (EFieldAccess (EVar "rows") "linkedInstances") (EVar "instances"))) (fa "linkedTables" (ERecordUpdate (EVar "tables") ((fa "ltEntries" (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EDictApp "flatMap") (EVar "linkedEntryRows")) (EVar "instances"))) (EFieldAccess (EVar "tables") "ltEntries"))) (fa "ltLeast" (EApp (EApp (EApp (EMethodRef "fold") (EVar "leastLinkedArity")) (EFieldAccess (EVar "tables") "ltLeast")) (EVar "instances")))))))))))
(DTypeSig true "noLinkedRows" (TyCon "LinkedRows"))
(DFunDef false "noLinkedRows" () (EApp (EApp (EApp (EVar "linkedRowsOf") (EListLit)) (EListLit)) (EListLit)))
(DTypeSig true "entryArityKey" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "entryArityKey" ((PVar "method") (PVar "key")) (EBinOp "++" (EApp (EVar "lenKey") (EVar "method")) (EVar "key")))
(DTypeSig true "ifaceWordOfKey" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "ifaceWordOfKey" ((PVar "key")) (EMatch (EApp (EApp (EVar "splitOnChar") (ELit (LChar "|"))) (EVar "key")) (arm (PCons (PVar "w") PWild) () (EVar "w")) (arm (PList) () (EVar "key"))))
(DTypeSig false "linkedEntryRows" (TyFun (TyCon "LinkedInstance") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int")))))
(DFunDef false "linkedEntryRows" ((PVar "inst")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "m")) (ELet false PWild (EAnnot (EVar "m") (TyCon "LinkedMethod")) (ETuple (EApp (EApp (EVar "entryArityKey") (EFieldAccess (EVar "m") "lmMethod")) (EFieldAccess (EVar "inst") "liKey")) (EFieldAccess (EVar "m") "lmArity"))))) (EFieldAccess (EVar "inst") "liMethods")))
(DTypeSig false "leastLinkedArity" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyCon "LinkedInstance") (TyApp (TyCon "OrdMap") (TyCon "Int")))))
(DFunDef false "leastLinkedArity" ((PVar "acc") (PVar "inst")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "least") (PVar "m")) (ELet false PWild (EAnnot (EVar "m") (TyCon "LinkedMethod")) (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "m") "lmMethod")) (EMatch (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "m") "lmMethod")) (EVar "least")) (arm (PCon "Some" (PVar "k")) () (EApp (EApp (EMethodRef "min") (EVar "k")) (EFieldAccess (EVar "m") "lmArity"))) (arm (PCon "None") () (EFieldAccess (EVar "m") "lmArity")))) (EVar "least"))))) (EVar "acc")) (EFieldAccess (EVar "inst") "liMethods")))
(DData Public "DeclFacts" () ((variant "DeclFacts" (ConNamed (field "factSymbolOrigins" (TyApp (TyCon "Option") (TyCon "CoreSymbolOrigins"))) (field "factInitOrder" (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))) (field "factManifests" (TyApp (TyCon "List") (TyCon "CapabilityManifest"))) (field "factRequires" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int")))) (field "factSupers" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int")))) (field "factBinders" (TyApp (TyCon "List") (TyCon "BinderRow"))) (field "factMethodResults" (TyApp (TyCon "List") (TyCon "MethodResultFact"))) (field "factEntryOutcome" (TyApp (TyCon "Option") (TyCon "EntryFact"))) (field "factExterns" (TyApp (TyCon "OrdMap") (TyCon "ExternDeclFact"))) (field "factLinked" (TyCon "LinkedRows")) (field "factConstructors" (TyApp (TyCon "Option") (TyCon "PlannedConstructors")))))) ())
(DData Public "ConstructorFacts" () ((variant "ConstructorFacts" (ConNamed (field "arities" (TyApp (TyCon "OrdMap") (TyCon "Int"))) (field "owners" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "rosters" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String")))) (field "ordinals" (TyApp (TyCon "OrdMap") (TyCon "Int"))) (field "typeOrder" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DData Public "PlannedConstructors" () ((variant "PlannedConstructors" (ConNamed (field "plannedArities" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int")))) (field "plannedTypes" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (field "plannedFacts" (TyCon "ConstructorFacts"))))) ())
(DTypeSig true "noDeclFacts" (TyCon "DeclFacts"))
(DFunDef false "noDeclFacts" () (ERecordCreate "DeclFacts" ((fa "factSymbolOrigins" (EVar "None")) (fa "factInitOrder" (EVar "None")) (fa "factRequires" (EListLit)) (fa "factSupers" (EListLit)) (fa "factBinders" (EListLit)) (fa "factMethodResults" (EListLit)) (fa "factEntryOutcome" (EVar "None")) (fa "factExterns" (EVar "omEmpty")) (fa "factManifests" (EListLit)) (fa "factLinked" (EVar "noLinkedRows")) (fa "factConstructors" (EVar "None")))))
(DTypeSig true "withLinkedRows" (TyFun (TyCon "LinkedRows") (TyFun (TyCon "DeclFacts") (TyCon "DeclFacts"))))
(DFunDef false "withLinkedRows" ((PVar "rows") (PVar "facts")) (EBlock (DoLet false false (PVar "requireCounts") (EApp (EApp (EVar "omFromPairs") (EFieldAccess (EVar "facts") "factRequires")) (EVar "omEmpty"))) (DoLet false false (PVar "superCounts") (EApp (EApp (EVar "omFromPairs") (EFieldAccess (EVar "facts") "factSupers")) (EVar "omEmpty"))) (DoExpr (ERecordUpdate (EVar "facts") ((fa "factLinked" (EVar "rows")) (fa "factRequires" (EBinOp "++" (EFieldAccess (EVar "facts") "factRequires") (EApp (EApp (EVar "newPairs") (EVar "requireCounts")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "i")) (ELet false PWild (EAnnot (EVar "i") (TyCon "LinkedInstance")) (ETuple (EFieldAccess (EVar "i") "liKey") (EFieldAccess (EVar "i") "liRequires"))))) (EFieldAccess (EVar "rows") "linkedInstances"))))) (fa "factSupers" (EBinOp "++" (EFieldAccess (EVar "facts") "factSupers") (EApp (EApp (EVar "newPairs") (EVar "superCounts")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "i")) (ELet false PWild (EAnnot (EVar "i") (TyCon "LinkedInstance")) (ETuple (EFieldAccess (EVar "i") "liIface") (EFieldAccess (EVar "i") "liSupers"))))) (EFieldAccess (EVar "rows") "linkedInstances"))))))))))
(DTypeSig false "newPairs" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))))))
(DFunDef false "newPairs" (PWild (PList)) (EListLit))
(DFunDef false "newPairs" ((PVar "known") (PCons (PTuple (PVar "k") (PVar "n")) (PVar "rest"))) (EMatch (EApp (EApp (EVar "omLookup") (EVar "k")) (EVar "known")) (arm (PCon "Some" PWild) () (EApp (EApp (EVar "newPairs") (EVar "known")) (EVar "rest"))) (arm (PCon "None") () (EBinOp "::" (ETuple (EVar "k") (EVar "n")) (EApp (EApp (EVar "newPairs") (EApp (EApp (EApp (EVar "omInsert") (EVar "k")) (EVar "n")) (EVar "known"))) (EVar "rest"))))))
(DTypeSig true "isModuleMain" (TyFun (TyCon "DeclFacts") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "isModuleMain" ((PVar "facts") (PVar "name")) (EMatch (EApp (EApp (EVar "originOf") (EVar "facts")) (EVar "name")) (arm (PCon "Some" (PCon "ModuleOrigin" PWild (PLit (LString "main")))) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig true "originModule" (TyFun (TyCon "DeclFacts") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "originModule" ((PVar "facts") (PVar "name")) (EMatch (EApp (EApp (EVar "originOf") (EVar "facts")) (EVar "name")) (arm (PCon "Some" (PCon "ModuleOrigin" (PVar "mid") PWild)) () (EVar "mid")) (arm PWild () (ELit (LString "")))))
(DTypeSig true "originOf" (TyFun (TyCon "DeclFacts") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "SymbolOrigin")))))
(DFunDef false "originOf" ((PVar "facts") (PVar "name")) (EApp (EApp (EVar "$core.andThen") (EFieldAccess (EVar "facts") "factSymbolOrigins")) (ELam ((PVar "symbols")) (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EVar "symbols") "functions")))))
(DTypeSig true "implOwner" (TyFun (TyCon "DeclFacts") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "implOwner" ((PVar "facts") (PVar "key")) (EApp (EApp (EVar "$core.andThen") (EFieldAccess (EVar "facts") "factSymbolOrigins")) (ELam ((PVar "symbols")) (EApp (EApp (EVar "omLookup") (EVar "key")) (EFieldAccess (EVar "symbols") "impls")))))
(DTypeAlias true "BinderVisit" () (TyFun (TyCon "BinderSite") (TyFun (TyCon "String") (TyFun (TyCon "BinderId") (TyCon "BinderId")))))
(DData Public "BinderSite" () ((variant "PatternBinder" (ConPos (TyApp (TyCon "Option") (TyCon "CExpr")))) (variant "FunctionBinder" (ConPos (TyApp (TyCon "List") (TyCon "CClause"))))) ())
(DData Private "BinderPass" () ((variant "PatternPass" (ConPos)) (variant "FunctionPass" (ConPos))) ())
(DTypeSig true "obviousRuntimeType" (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyCon "RuntimeType"))))
(DFunDef false "obviousRuntimeType" ((PCon "CLit" (PCon "LInt" PWild))) (EVar "None"))
(DFunDef false "obviousRuntimeType" ((PCon "CLit" (PVar "l"))) (EApp (EVar "Some") (EApp (EVar "litRuntimeType") (EVar "l"))))
(DFunDef false "obviousRuntimeType" ((PCon "CTuple" PWild)) (EApp (EVar "Some") (EVar "RTCon")))
(DFunDef false "obviousRuntimeType" ((PCon "CList" PWild)) (EApp (EVar "Some") (EVar "RTCon")))
(DFunDef false "obviousRuntimeType" ((PCon "CStatic" (PVar "e"))) (EApp (EVar "obviousRuntimeType") (EVar "e")))
(DFunDef false "obviousRuntimeType" (PWild) (EVar "None"))
(DTypeSig true "unwrapStatic" (TyFun (TyCon "CExpr") (TyCon "CExpr")))
(DFunDef false "unwrapStatic" ((PCon "CStatic" (PVar "e"))) (EVar "e"))
(DFunDef false "unwrapStatic" ((PVar "e")) (EVar "e"))
(DTypeSig true "i31Bound" (TyCon "Int"))
(DFunDef false "i31Bound" () (ELit (LInt 1073741824)))
(DTypeSig true "litRuntimeType" (TyFun (TyCon "Lit") (TyCon "RuntimeType")))
(DFunDef false "litRuntimeType" ((PCon "LInt" PWild)) (EVar "RTInt"))
(DFunDef false "litRuntimeType" ((PCon "LFloat" PWild)) (EVar "RTFloat"))
(DFunDef false "litRuntimeType" ((PCon "LString" PWild)) (EVar "RTString"))
(DFunDef false "litRuntimeType" ((PCon "LChar" PWild)) (EVar "RTChar"))
(DFunDef false "litRuntimeType" ((PCon "LByte" PWild)) (EVar "RTU8"))
(DFunDef false "litRuntimeType" ((PCon "LBool" PWild)) (EVar "RTBool"))
(DFunDef false "litRuntimeType" ((PCon "LUnit")) (EVar "RTUnit"))
(DFunDef false "litRuntimeType" ((PCon "LU64" PWild PWild)) (EVar "RTU64"))
(DFunDef false "litRuntimeType" ((PCon "LI64" PWild PWild)) (EVar "RTI64"))
(DTypeSig true "mapProgramBinders" (TyFun (TyCon "BinderVisit") (TyFun (TyCon "CProgram") (TyCon "CProgram"))))
(DFunDef false "mapProgramBinders" ((PVar "f") (PVar "prog")) (EApp (EApp (EApp (EVar "mapProgramPass") (EVar "FunctionPass")) (EVar "f")) (EApp (EApp (EApp (EVar "mapProgramPass") (EVar "PatternPass")) (EVar "f")) (EVar "prog"))))
(DTypeSig false "mapProgramPass" (TyFun (TyCon "BinderPass") (TyFun (TyCon "BinderVisit") (TyFun (TyCon "CProgram") (TyCon "CProgram")))))
(DFunDef false "mapProgramPass" ((PVar "pass") (PVar "f") (PCon "CProgram" (PVar "binds") (PVar "ctorArs") (PVar "ctorTypes") (PVar "impls") (PVar "mctx") (PVar "facts"))) (EBlock (DoLet false false (PVar "w") (EApp (EApp (EVar "BinderWalk") (EVar "pass")) (EVar "f"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CProgram") (EApp (EApp (EMethodRef "map") (EApp (EVar "mapBindBinders") (EVar "w"))) (EVar "binds"))) (EVar "ctorArs")) (EVar "ctorTypes")) (EApp (EApp (EMethodRef "map") (EApp (EVar "mapEntryBinders") (EVar "w"))) (EVar "impls"))) (EVar "mctx")) (EVar "facts")))))
(DData Private "BinderWalk" () ((variant "BinderWalk" (ConPos (TyCon "BinderPass") (TyCon "BinderVisit")))) ())
(DTypeSig true "withBinderRows" (TyFun (TyApp (TyCon "List") (TyCon "BinderRow")) (TyFun (TyCon "CProgram") (TyCon "CProgram"))))
(DFunDef false "withBinderRows" ((PVar "rows") (PCon "CProgram" (PVar "groups") (PVar "ctorArs") (PVar "ctorTypes") (PVar "impls") (PVar "mctx") (PVar "facts"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CProgram") (EVar "groups")) (EVar "ctorArs")) (EVar "ctorTypes")) (EVar "impls")) (EVar "mctx")) (ERecordCreate "DeclFacts" ((fa "factSymbolOrigins" (EFieldAccess (EVar "facts") "factSymbolOrigins")) (fa "factInitOrder" (EFieldAccess (EVar "facts") "factInitOrder")) (fa "factRequires" (EFieldAccess (EVar "facts") "factRequires")) (fa "factSupers" (EFieldAccess (EVar "facts") "factSupers")) (fa "factBinders" (EVar "rows")) (fa "factMethodResults" (EFieldAccess (EVar "facts") "factMethodResults")) (fa "factEntryOutcome" (EFieldAccess (EVar "facts") "factEntryOutcome")) (fa "factExterns" (EFieldAccess (EVar "facts") "factExterns")) (fa "factManifests" (EFieldAccess (EVar "facts") "factManifests")) (fa "factLinked" (EFieldAccess (EVar "facts") "factLinked")) (fa "factConstructors" (EFieldAccess (EVar "facts") "factConstructors"))))))
(DTypeSig true "programBinderIds" (TyFun (TyCon "CProgram") (TyApp (TyCon "List") (TyCon "BinderId"))))
(DFunDef false "programBinderIds" ((PVar "prog")) (EBlock (DoLet false false (PVar "seen") (EApp (EVar "Ref") (EListLit))) (DoLet false false PWild (EApp (EApp (EVar "mapProgramBinders") (ELam (PWild PWild (PVar "bid")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "seen")) (EBinOp "::" (EVar "bid") (EUnOp "!" (EVar "seen"))))) (DoExpr (EVar "bid"))))) (EVar "prog"))) (DoExpr (EApp (EVar "reverseL") (EUnOp "!" (EVar "seen"))))))
(DTypeSig false "mapEntryBinders" (TyFun (TyCon "BinderWalk") (TyFun (TyCon "CImplEntry") (TyCon "CImplEntry"))))
(DFunDef false "mapEntryBinders" ((PVar "f") (PCon "CImplEntry" (PVar "m") (PVar "s") (PVar "d") (PCon "CImplTagged" (PVar "tag") (PVar "key") (PVar "iface") (PVar "sym") (PVar "pos") (PVar "pats") (PVar "body")))) (EBlock (DoLet false false (PVar "pats2") (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "mapPatBinders") (EVar "f")) (EVar "None"))) (EVar "pats"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "CImplEntry") (EVar "m")) (EVar "s")) (EVar "d")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CImplTagged") (EVar "tag")) (EVar "key")) (EVar "iface")) (EVar "sym")) (EVar "pos")) (EVar "pats2")) (EApp (EApp (EVar "mapExprBinders") (EVar "f")) (EVar "body")))))))
(DFunDef false "mapEntryBinders" ((PVar "f") (PCon "CImplEntry" (PVar "m") (PVar "s") (PVar "d") (PCon "CImplDefault" (PVar "w") (PVar "tag") (PVar "key") (PVar "sym") (PVar "pos") (PVar "pats") (PVar "body")))) (EBlock (DoLet false false (PVar "pats2") (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "mapPatBinders") (EVar "f")) (EVar "None"))) (EVar "pats"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "CImplEntry") (EVar "m")) (EVar "s")) (EVar "d")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CImplDefault") (EVar "w")) (EVar "tag")) (EVar "key")) (EVar "sym")) (EVar "pos")) (EVar "pats2")) (EApp (EApp (EVar "mapExprBinders") (EVar "f")) (EVar "body")))))))
(DTypeSig false "mapBindBinders" (TyFun (TyCon "BinderWalk") (TyFun (TyCon "CBind") (TyCon "CBind"))))
(DFunDef false "mapBindBinders" ((PVar "w") (PCon "CBind" (PVar "name") (PVar "clauses") (PVar "site") (PVar "bid"))) (EBlock (DoLet false false (PVar "clauses2") (EApp (EApp (EMethodRef "map") (EApp (EVar "mapClauseBinders") (EVar "w"))) (EVar "clauses"))) (DoLet false false (PVar "bid2") (EMatch (EVar "w") (arm (PCon "BinderWalk" (PCon "FunctionPass") (PVar "f")) () (EApp (EApp (EApp (EVar "f") (EApp (EVar "FunctionBinder") (EVar "clauses2"))) (EVar "name")) (EVar "bid"))) (arm (PCon "BinderWalk" (PCon "PatternPass") PWild) () (EVar "bid")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "CBind") (EVar "name")) (EVar "clauses2")) (EVar "site")) (EVar "bid2")))))
(DTypeSig false "mapClauseBinders" (TyFun (TyCon "BinderWalk") (TyFun (TyCon "CClause") (TyCon "CClause"))))
(DFunDef false "mapClauseBinders" ((PVar "f") (PCon "CClause" (PVar "pats") (PVar "body"))) (EBlock (DoLet false false (PVar "pats2") (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "mapPatBinders") (EVar "f")) (EVar "None"))) (EVar "pats"))) (DoExpr (EApp (EApp (EVar "CClause") (EVar "pats2")) (EApp (EApp (EVar "mapExprBinders") (EVar "f")) (EVar "body"))))))
(DTypeSig false "mapPatBinders" (TyFun (TyCon "BinderWalk") (TyFun (TyApp (TyCon "Option") (TyCon "CExpr")) (TyFun (TyCon "Pat") (TyCon "Pat")))))
(DFunDef false "mapPatBinders" ((PCon "BinderWalk" (PCon "FunctionPass") PWild) PWild (PVar "p")) (EVar "p"))
(DFunDef false "mapPatBinders" ((PCon "BinderWalk" (PCon "PatternPass") (PVar "f")) (PVar "hint") (PCon "PVar" (PVar "x") (PVar "l") (PVar "bid"))) (EApp (EApp (EApp (EVar "PVar") (EVar "x")) (EVar "l")) (EApp (EApp (EApp (EVar "f") (EApp (EVar "PatternBinder") (EVar "hint"))) (EVar "x")) (EVar "bid"))))
(DFunDef false "mapPatBinders" (PWild PWild (PCon "PWild")) (EVar "PWild"))
(DFunDef false "mapPatBinders" (PWild PWild (PCon "PLit" (PVar "l"))) (EApp (EVar "PLit") (EVar "l")))
(DFunDef false "mapPatBinders" ((PVar "f") PWild (PCon "PCon" (PVar "c") (PVar "org") (PVar "ps"))) (EApp (EApp (EApp (EVar "PCon") (EVar "c")) (EVar "org")) (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "mapPatBinders") (EVar "f")) (EVar "None"))) (EVar "ps"))))
(DFunDef false "mapPatBinders" ((PVar "f") PWild (PCon "PCons" (PVar "a") (PVar "b"))) (EBlock (DoLet false false (PVar "a2") (EApp (EApp (EApp (EVar "mapPatBinders") (EVar "f")) (EVar "None")) (EVar "a"))) (DoExpr (EApp (EApp (EVar "PCons") (EVar "a2")) (EApp (EApp (EApp (EVar "mapPatBinders") (EVar "f")) (EVar "None")) (EVar "b"))))))
(DFunDef false "mapPatBinders" ((PVar "f") PWild (PCon "PTuple" (PVar "ps"))) (EApp (EVar "PTuple") (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "mapPatBinders") (EVar "f")) (EVar "None"))) (EVar "ps"))))
(DFunDef false "mapPatBinders" ((PVar "f") PWild (PCon "PList" (PVar "ps"))) (EApp (EVar "PList") (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "mapPatBinders") (EVar "f")) (EVar "None"))) (EVar "ps"))))
(DFunDef false "mapPatBinders" ((PAs "w" (PCon "BinderWalk" PWild (PVar "f"))) PWild (PCon "PAs" (PVar "x") (PVar "l") (PVar "bid") (PVar "p"))) (EBlock (DoLet false false (PVar "bid2") (EApp (EApp (EApp (EVar "f") (EApp (EVar "PatternBinder") (EVar "None"))) (EVar "x")) (EVar "bid"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "PAs") (EVar "x")) (EVar "l")) (EVar "bid2")) (EApp (EApp (EApp (EVar "mapPatBinders") (EVar "w")) (EVar "None")) (EVar "p"))))))
(DFunDef false "mapPatBinders" (PWild PWild (PCon "PRng" (PVar "lo") (PVar "hi") (PVar "incl"))) (EApp (EApp (EApp (EVar "PRng") (EVar "lo")) (EVar "hi")) (EVar "incl")))
(DFunDef false "mapPatBinders" ((PVar "f") PWild (PCon "POr" (PVar "ps"))) (EApp (EVar "POr") (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "mapPatBinders") (EVar "f")) (EVar "None"))) (EVar "ps"))))
(DFunDef false "mapPatBinders" ((PVar "f") PWild (PCon "PRec" (PVar "name") (PVar "org") (PVar "fields") (PVar "rest"))) (EApp (EApp (EApp (EApp (EVar "PRec") (EVar "name")) (EVar "org")) (EApp (EApp (EMethodRef "map") (EApp (EVar "mapRecFieldBinders") (EVar "f"))) (EVar "fields"))) (EVar "rest")))
(DFunDef false "mapPatBinders" ((PVar "f") (PVar "own") (PCon "PLoc" PWild (PVar "p"))) (EApp (EApp (EApp (EVar "mapPatBinders") (EVar "f")) (EVar "own")) (EVar "p")))
(DFunDef false "mapPatBinders" ((PVar "f") PWild (PCon "PAnn" (PVar "p") (PVar "t"))) (EApp (EApp (EVar "PAnn") (EApp (EApp (EApp (EVar "mapPatBinders") (EVar "f")) (EVar "None")) (EVar "p"))) (EVar "t")))
(DTypeSig false "mapRecFieldBinders" (TyFun (TyCon "BinderWalk") (TyFun (TyCon "RecPatField") (TyCon "RecPatField"))))
(DFunDef false "mapRecFieldBinders" ((PCon "BinderWalk" PWild (PVar "f")) (PCon "RecPatField" (PVar "n") (PVar "l") (PVar "bid") (PCon "None"))) (EApp (EApp (EApp (EApp (EVar "RecPatField") (EVar "n")) (EVar "l")) (EApp (EApp (EApp (EVar "f") (EApp (EVar "PatternBinder") (EVar "None"))) (EVar "n")) (EVar "bid"))) (EVar "None")))
(DFunDef false "mapRecFieldBinders" ((PVar "f") (PCon "RecPatField" (PVar "n") (PVar "l") (PVar "bid") (PCon "Some" (PVar "p")))) (EApp (EApp (EApp (EApp (EVar "RecPatField") (EVar "n")) (EVar "l")) (EVar "bid")) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "mapPatBinders") (EVar "f")) (EVar "None")) (EVar "p")))))
(DTypeSig false "mapExprBinders" (TyFun (TyCon "BinderWalk") (TyFun (TyCon "CExpr") (TyCon "CExpr"))))
(DFunDef false "mapExprBinders" (PWild (PCon "CLit" (PVar "l"))) (EApp (EVar "CLit") (EVar "l")))
(DFunDef false "mapExprBinders" (PWild (PCon "CVar" (PVar "x") (PVar "addr"))) (EApp (EApp (EVar "CVar") (EVar "x")) (EVar "addr")))
(DFunDef false "mapExprBinders" ((PVar "f") (PCon "CApp" (PVar "h") (PVar "args") (PVar "site"))) (EBlock (DoLet false false (PVar "h2") (EApp (EApp (EVar "mapExprBinders") (EVar "f")) (EVar "h"))) (DoExpr (EApp (EApp (EApp (EVar "CApp") (EVar "h2")) (EApp (EApp (EMethodRef "map") (EApp (EVar "mapExprBinders") (EVar "f"))) (EVar "args"))) (EVar "site")))))
(DFunDef false "mapExprBinders" ((PVar "f") (PCon "CLam" (PVar "pats") (PVar "body"))) (EBlock (DoLet false false (PVar "pats2") (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "mapPatBinders") (EVar "f")) (EVar "None"))) (EVar "pats"))) (DoExpr (EApp (EApp (EVar "CLam") (EVar "pats2")) (EApp (EApp (EVar "mapExprBinders") (EVar "f")) (EVar "body"))))))
(DFunDef false "mapExprBinders" ((PVar "f") (PCon "CLet" (PVar "recF") (PVar "pat") (PVar "rhs") (PVar "body"))) (EBlock (DoLet false false (PVar "pat2") (EApp (EApp (EApp (EVar "mapPatBinders") (EVar "f")) (EApp (EVar "Some") (EVar "rhs"))) (EVar "pat"))) (DoLet false false (PVar "rhs2") (EApp (EApp (EVar "mapExprBinders") (EVar "f")) (EVar "rhs"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "CLet") (EVar "recF")) (EVar "pat2")) (EVar "rhs2")) (EApp (EApp (EVar "mapExprBinders") (EVar "f")) (EVar "body"))))))
(DFunDef false "mapExprBinders" ((PVar "f") (PCon "CLetGroup" (PVar "binds") (PVar "body"))) (EBlock (DoLet false false (PVar "binds2") (EApp (EApp (EMethodRef "map") (EApp (EVar "mapBindBinders") (EVar "f"))) (EVar "binds"))) (DoExpr (EApp (EApp (EVar "CLetGroup") (EVar "binds2")) (EApp (EApp (EVar "mapExprBinders") (EVar "f")) (EVar "body"))))))
(DFunDef false "mapExprBinders" ((PVar "f") (PCon "CMatch" (PVar "scrut") (PVar "arms"))) (EBlock (DoLet false false (PVar "scrut2") (EApp (EApp (EVar "mapExprBinders") (EVar "f")) (EVar "scrut"))) (DoExpr (EApp (EApp (EVar "CMatch") (EVar "scrut2")) (EApp (EApp (EMethodRef "map") (EApp (EVar "mapArmBinders") (EVar "f"))) (EVar "arms"))))))
(DFunDef false "mapExprBinders" ((PVar "f") (PCon "CDecision" (PVar "scrut") (PVar "arms") (PVar "tree"))) (EBlock (DoLet false false (PVar "scrut2") (EApp (EApp (EVar "mapExprBinders") (EVar "f")) (EVar "scrut"))) (DoExpr (EApp (EApp (EApp (EVar "CDecision") (EVar "scrut2")) (EApp (EApp (EMethodRef "map") (EApp (EVar "mapArmBinders") (EVar "f"))) (EVar "arms"))) (EVar "tree")))))
(DFunDef false "mapExprBinders" ((PVar "f") (PCon "CIf" (PVar "c") (PVar "t") (PVar "e"))) (EBlock (DoLet false false (PVar "c2") (EApp (EApp (EVar "mapExprBinders") (EVar "f")) (EVar "c"))) (DoLet false false (PVar "t2") (EApp (EApp (EVar "mapExprBinders") (EVar "f")) (EVar "t"))) (DoExpr (EApp (EApp (EApp (EVar "CIf") (EVar "c2")) (EVar "t2")) (EApp (EApp (EVar "mapExprBinders") (EVar "f")) (EVar "e"))))))
(DFunDef false "mapExprBinders" ((PVar "f") (PCon "CBinPrim" (PVar "op") (PVar "l") (PVar "r") (PVar "tag") (PVar "site"))) (EBlock (DoLet false false (PVar "l2") (EApp (EApp (EVar "mapExprBinders") (EVar "f")) (EVar "l"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "CBinPrim") (EVar "op")) (EVar "l2")) (EApp (EApp (EVar "mapExprBinders") (EVar "f")) (EVar "r"))) (EVar "tag")) (EVar "site")))))
(DFunDef false "mapExprBinders" ((PVar "f") (PCon "CUnOp" (PVar "op") (PVar "x") (PVar "tag") (PVar "loc"))) (EApp (EApp (EApp (EApp (EVar "CUnOp") (EVar "op")) (EApp (EApp (EVar "mapExprBinders") (EVar "f")) (EVar "x"))) (EVar "tag")) (EVar "loc")))
(DFunDef false "mapExprBinders" ((PVar "f") (PCon "CTuple" (PVar "es"))) (EApp (EVar "CTuple") (EApp (EApp (EMethodRef "map") (EApp (EVar "mapExprBinders") (EVar "f"))) (EVar "es"))))
(DFunDef false "mapExprBinders" ((PVar "f") (PCon "CList" (PVar "es"))) (EApp (EVar "CList") (EApp (EApp (EMethodRef "map") (EApp (EVar "mapExprBinders") (EVar "f"))) (EVar "es"))))
(DFunDef false "mapExprBinders" ((PVar "f") (PCon "CRecord" (PVar "name") (PVar "fields"))) (EApp (EApp (EVar "CRecord") (EVar "name")) (EApp (EApp (EMethodRef "map") (EApp (EVar "mapFieldBinders") (EVar "f"))) (EVar "fields"))))
(DFunDef false "mapExprBinders" ((PVar "f") (PCon "CFieldAccess" (PVar "x") (PVar "label") (PVar "name") (PVar "ord"))) (EApp (EApp (EApp (EApp (EVar "CFieldAccess") (EApp (EApp (EVar "mapExprBinders") (EVar "f")) (EVar "x"))) (EVar "label")) (EVar "name")) (EVar "ord")))
(DFunDef false "mapExprBinders" ((PVar "f") (PCon "CRecordUpdate" (PVar "name") (PVar "base") (PVar "fields"))) (EBlock (DoLet false false (PVar "base2") (EApp (EApp (EVar "mapExprBinders") (EVar "f")) (EVar "base"))) (DoExpr (EApp (EApp (EApp (EVar "CRecordUpdate") (EVar "name")) (EVar "base2")) (EApp (EApp (EMethodRef "map") (EApp (EVar "mapFieldBinders") (EVar "f"))) (EVar "fields"))))))
(DFunDef false "mapExprBinders" ((PVar "f") (PCon "CVariantUpdate" (PVar "con") (PVar "base") (PVar "fields"))) (EBlock (DoLet false false (PVar "base2") (EApp (EApp (EVar "mapExprBinders") (EVar "f")) (EVar "base"))) (DoExpr (EApp (EApp (EApp (EVar "CVariantUpdate") (EVar "con")) (EVar "base2")) (EApp (EApp (EMethodRef "map") (EApp (EVar "mapFieldBinders") (EVar "f"))) (EVar "fields"))))))
(DFunDef false "mapExprBinders" ((PVar "f") (PCon "CArray" (PVar "es"))) (EApp (EVar "CArray") (EApp (EApp (EMethodRef "map") (EApp (EVar "mapExprBinders") (EVar "f"))) (EVar "es"))))
(DFunDef false "mapExprBinders" ((PVar "f") (PCon "CRangeList" (PVar "lo") (PVar "hi") (PVar "incl"))) (EBlock (DoLet false false (PVar "lo2") (EApp (EApp (EVar "mapExprBinders") (EVar "f")) (EVar "lo"))) (DoExpr (EApp (EApp (EApp (EVar "CRangeList") (EVar "lo2")) (EApp (EApp (EVar "mapExprBinders") (EVar "f")) (EVar "hi"))) (EVar "incl")))))
(DFunDef false "mapExprBinders" ((PVar "f") (PCon "CRangeArray" (PVar "lo") (PVar "hi") (PVar "incl"))) (EBlock (DoLet false false (PVar "lo2") (EApp (EApp (EVar "mapExprBinders") (EVar "f")) (EVar "lo"))) (DoExpr (EApp (EApp (EApp (EVar "CRangeArray") (EVar "lo2")) (EApp (EApp (EVar "mapExprBinders") (EVar "f")) (EVar "hi"))) (EVar "incl")))))
(DFunDef false "mapExprBinders" ((PVar "f") (PCon "CBlock" (PVar "stmts"))) (EApp (EVar "CBlock") (EApp (EApp (EMethodRef "map") (EApp (EVar "mapStmtBinders") (EVar "f"))) (EVar "stmts"))))
(DFunDef false "mapExprBinders" (PWild (PCon "CMethod" (PVar "name") (PVar "ev"))) (EApp (EApp (EVar "CMethod") (EVar "name")) (EVar "ev")))
(DFunDef false "mapExprBinders" (PWild (PCon "CDict" (PVar "name") (PVar "rs"))) (EApp (EApp (EVar "CDict") (EVar "name")) (EVar "rs")))
(DFunDef false "mapExprBinders" ((PVar "f") (PCon "CStatic" (PVar "e"))) (EApp (EVar "CStatic") (EApp (EApp (EVar "mapExprBinders") (EVar "f")) (EVar "e"))))
(DTypeSig false "mapFieldBinders" (TyFun (TyCon "BinderWalk") (TyFun (TyCon "CField") (TyCon "CField"))))
(DFunDef false "mapFieldBinders" ((PVar "f") (PCon "CField" (PVar "k") (PVar "o") (PVar "e"))) (EApp (EApp (EApp (EVar "CField") (EVar "k")) (EVar "o")) (EApp (EApp (EVar "mapExprBinders") (EVar "f")) (EVar "e"))))
(DTypeSig false "mapArmBinders" (TyFun (TyCon "BinderWalk") (TyFun (TyCon "CArm") (TyCon "CArm"))))
(DFunDef false "mapArmBinders" ((PVar "f") (PCon "CArm" (PVar "pat") (PVar "guards") (PVar "body"))) (EBlock (DoLet false false (PVar "pat2") (EApp (EApp (EApp (EVar "mapPatBinders") (EVar "f")) (EVar "None")) (EVar "pat"))) (DoLet false false (PVar "guards2") (EApp (EApp (EMethodRef "map") (EApp (EVar "mapGuardBinders") (EVar "f"))) (EVar "guards"))) (DoExpr (EApp (EApp (EApp (EVar "CArm") (EVar "pat2")) (EVar "guards2")) (EApp (EApp (EVar "mapExprBinders") (EVar "f")) (EVar "body"))))))
(DFunDef false "mapArmBinders" ((PVar "f") (PCon "CArmAlt" (PVar "pat") (PVar "guards") (PVar "owner"))) (EBlock (DoLet false false (PVar "pat2") (EApp (EApp (EApp (EVar "mapPatBinders") (EVar "f")) (EVar "None")) (EVar "pat"))) (DoExpr (EApp (EApp (EApp (EVar "CArmAlt") (EVar "pat2")) (EApp (EApp (EMethodRef "map") (EApp (EVar "mapGuardBinders") (EVar "f"))) (EVar "guards"))) (EVar "owner")))))
(DTypeSig false "mapGuardBinders" (TyFun (TyCon "BinderWalk") (TyFun (TyCon "CGuard") (TyCon "CGuard"))))
(DFunDef false "mapGuardBinders" ((PVar "f") (PCon "CGBool" (PVar "c"))) (EApp (EVar "CGBool") (EApp (EApp (EVar "mapExprBinders") (EVar "f")) (EVar "c"))))
(DFunDef false "mapGuardBinders" ((PVar "f") (PCon "CGBind" (PVar "pat") (PVar "e"))) (EBlock (DoLet false false (PVar "pat2") (EApp (EApp (EApp (EVar "mapPatBinders") (EVar "f")) (EVar "None")) (EVar "pat"))) (DoExpr (EApp (EApp (EVar "CGBind") (EVar "pat2")) (EApp (EApp (EVar "mapExprBinders") (EVar "f")) (EVar "e"))))))
(DTypeSig false "mapStmtBinders" (TyFun (TyCon "BinderWalk") (TyFun (TyCon "CStmt") (TyCon "CStmt"))))
(DFunDef false "mapStmtBinders" ((PVar "f") (PCon "CSExpr" (PVar "e"))) (EApp (EVar "CSExpr") (EApp (EApp (EVar "mapExprBinders") (EVar "f")) (EVar "e"))))
(DFunDef false "mapStmtBinders" ((PVar "f") (PCon "CSLet" (PVar "recF") (PVar "pat") (PVar "e"))) (EBlock (DoLet false false (PVar "pat2") (EApp (EApp (EApp (EVar "mapPatBinders") (EVar "f")) (EApp (EVar "Some") (EVar "e"))) (EVar "pat"))) (DoExpr (EApp (EApp (EApp (EVar "CSLet") (EVar "recF")) (EVar "pat2")) (EApp (EApp (EVar "mapExprBinders") (EVar "f")) (EVar "e"))))))
(DFunDef false "mapStmtBinders" ((PVar "f") (PCon "CSAssign" (PVar "x") (PVar "e"))) (EApp (EApp (EVar "CSAssign") (EVar "x")) (EApp (EApp (EVar "mapExprBinders") (EVar "f")) (EVar "e"))))
