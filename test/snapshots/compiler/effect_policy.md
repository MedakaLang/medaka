# META
source_lines=324
stages=DESUGAR,MARK
# SOURCE
-- compiler/types/effect_policy.mdk — does an entry's invocation summary fit a
-- policy?  A policy is a list of (label, written parameter) entries, the shape
-- a target profile's rows carry.  The verdict (`policyRefusals`) is decided
-- from the atoms and the grants alone; the call-chain explanation
-- (`viaChain`) is a separate entry point, called only on a refusal.
import frontend.ast.{
  EffParamTy(..),
  TyConOrigin(..),
  Decl(..),
  ExternDecl(..),
  Expr(..),
  Arm(..),
  letBindName,
  Guard(..),
  DoStmt(..),
  LetBind(..),
  FunClause(..),
  FieldAssign(..),
  IfaceMethod(..),
}
import types.effect_authority.{authVars, authvarDefaultName}
import types.effect_rows.{
  effLabelOrigin,
  atomLabelOf,
  atomLabel,
  atomAuth,
  atomsUnion,
  Atom(..),
  effrowLabels,
}
import types.repr.{Scheme(..), Mono(..), normalize}
import types.effect_domain.{Param}
import types.capability_manifest.{
  EntryKey(..), ManifestRequest(..), InvocationProtocol(..),
  CapabilityManifest(..), FrozenAtom(..)
}
import types.manifest_publish.{freezeAtoms}
import types.capability_policy.{
  manifestAllowed, permitAmong, permitFrozen, qualifiedLabel
}
export import types.capability_policy.{PolicyVerdict(..), Permit(..), allOk}
import list.{partition, sortBy}
import support.util.{sortUniqS, joinWith, reverseL, filterList, listLen}
import support.ordmap.{
  OrdMap, omEmpty, omFromPairs, omHasKey, omInsert, omLookup
}

-- The legacy atom API enters the same cell-free policy judgment.
export
policyRefusals : List (String, Param) ->
  List Atom ->
  List (String, EffParamTy) ->
  PolicyVerdict
policyRefusals domains atoms policy =
  manifestAllowed
    domains
    CapabilityManifest {
      request = ManifestRequest {
        entry = EntryKey { moduleId = "", binding = "legacy" },
        protocol = HostInvocation,
      },
      atoms = freezeAtoms domains atoms,
      unanswered = [],
      answered = [],
    }
    policy

export
permitOf : List (String, Param) -> Atom -> List (String, EffParamTy) -> Permit
permitOf domains atom policy = match freezeAtoms domains [atom]
  [frozen] => permitFrozen domains frozen policy
  _ => Forbidden

-- Why an atom's authority is unresolved: the variables it still names.
export
unresolvedWhy : Atom -> String
unresolvedWhy a =
  let names =
    map (v => "`" ++ authvarDefaultName v ++ "`") (authVars (atomAuth a))
  match names
    [one] => "authority variable \{one}"
    _ => "authority variables \{joinWith ", " names}"

-- `"mod.Name"` for a module-declared label, the bare name for a builtin.
export
qualifiedKey : Atom -> String
qualifiedKey a = match effLabelOrigin (atomLabelOf a)
  OriginModule m => "\"\{m}.\{atomLabel a}\""
  _ => atomLabel a

-- ── the call graph ──────────────────────────────────────────────────────────
-- name → callees restricted to top-level names, each name as the program's scopes
-- tell it apart (`scopeUnitNames`).
export type CallGraph = OrdMap (List String)

-- name → the atoms calling it performs, for every effectful fn.
export type EffectTable = OrdMap (List Atom)

-- collectEVars: every EVar name referenced in an expression (conservative —
-- includes non-call uses, safe for the chain heuristic).  The desugared tree
-- has no EGuards/ESection/EBlock surface sugar, so those arms are omitted
-- (already lowered).
collectEVars : Expr -> List String
collectEVars (EVar n) = [n]
collectEVars (ELoc _ e) = collectEVars e
collectEVars (EMethodRef n) = [n]
collectEVars (EDictApp n) = [n]
collectEVars (EApp f x) = collectEVars f ++ collectEVars x
collectEVars (ELam _ body) = collectEVars body
collectEVars (ELet _ _ _ v body) = collectEVars v ++ collectEVars body
collectEVars (ELetGroup binds body) =
  concatMapCP collectBind binds ++ collectEVars body
collectEVars (EMatch e arms) = collectEVars e ++ concatMapCP collectArm arms
collectEVars (EIf c t f) = collectEVars c ++ collectEVars t ++ collectEVars f
collectEVars (EBinOp _ a b _) = collectEVars a ++ collectEVars b
collectEVars (EUnOp _ e _) = collectEVars e
collectEVars (EInfix _ a b) = collectEVars a ++ collectEVars b
collectEVars (EAnnot e _) = collectEVars e
collectEVars (EDoOrigin _ e) = collectEVars e
collectEVars (EHeadAnnot e _) = collectEVars e
collectEVars (EFieldAccess e _ _) = collectEVars e
collectEVars (ERecordCreate _ _ flds) = concatMapCP collectFieldAssign flds
collectEVars (ERecordUpdate e flds _) =
  collectEVars e ++ concatMapCP collectFieldAssign flds
collectEVars (EVariantUpdate _ _ e flds) =
  collectEVars e ++ concatMapCP collectFieldAssign flds
collectEVars (ETuple es) = concatMapCP collectEVars es
collectEVars (EListLit es) = concatMapCP collectEVars es
collectEVars (EArrayLit es) = concatMapCP collectEVars es
collectEVars (ERangeList a b _) = collectEVars a ++ collectEVars b
collectEVars (ERangeArray a b _) = collectEVars a ++ collectEVars b
collectEVars (ESlice a b c _) =
  collectEVars a ++ collectEVars b ++ collectEVars c
collectEVars (EIndex a b) = collectEVars a ++ collectEVars b
collectEVars (EBlock stmts) = concatMapCP collectStmt stmts
collectEVars (EDo _ stmts) = concatMapCP collectStmt stmts
collectEVars (ELit _ | ESection _ | EStringInterp _ | EGuards _ | EMapLit _ _ | ESetLit _ _ | EAsPat _ _ | EOrPat _ | EVarAt _ _ | ERef _ _ | EMethodAt _ _ _ | EDictAt _ _ _ | ENumLit _ _ _ | EWideLit _ _ _ _) =
  []

collectBind : LetBind -> List String
collectBind (LetBind _ clauses _ _) = concatMapCP collectClause clauses

collectClause : FunClause -> List String
collectClause (FunClause _ body) = collectEVars body

collectArm : Arm -> List String
collectArm (Arm _ guards body) =
  concatMapCP collectGuard guards ++ collectEVars body

collectGuard : Guard -> List String
collectGuard (GBool e) = collectEVars e
collectGuard (GBind _ e) = collectEVars e

collectFieldAssign : FieldAssign -> List String
collectFieldAssign (FieldAssign _ e) = collectEVars e

collectStmt : DoStmt -> List String
collectStmt (DoExpr e) = collectEVars e
collectStmt (DoBind _ e) = collectEVars e
collectStmt (DoLet _ _ _ e _) = collectEVars e
collectStmt (DoAssign _ e) = collectEVars e

concatMapCP : (a -> List b) -> List a -> List b
concatMapCP _ [] = []
concatMapCP f (x :: xs) = f x ++ concatMapCP f xs

-- The names a declaration puts at the top level: a function, an extern, or an
-- interface's methods.
export
topNames : Decl -> List String
topNames (DFunDef _ n _ _ _ _) = [n]
topNames (DExtern (ExternDecl { edName = n, ... })) = [n]
topNames (DInterface { methods, ... }) =
  map ((IfaceMethod n _ _ _) => n) methods
topNames (DLetGroup _ binds) = map letBindName binds
topNames (DAttrib _ d) = topNames d
topNames _ = []

-- (name, body-EVars) for each clause a declaration gives a top-level name (externs
-- have no body).
clauseBodies : Decl -> List (String, List String)
clauseBodies (DFunDef _ n _ body _ _) = [(n, collectEVars body)]
clauseBodies (DLetGroup _ binds) =
  map (bind => (letBindName bind, collectBind bind)) binds
clauseBodies (DAttrib _ d) = clauseBodies d
clauseBodies _ = []

-- The calls the bodies of [decls] make to the names in [tops], those of every clause
-- of a name together.
export
buildCallGraph : OrdMap Unit -> List Decl -> CallGraph
buildCallGraph tops decls =
  let addClause graph (n, refs) =
    let calls = filterList (r => omHasKey r tops) refs
    omInsert n (calls ++ optionOr [] (omLookup n graph)) graph
  fold addClause omEmpty (concatMapCP clauseBodies decls)

-- ── effectful callees ───────────────────────────────────────────────────────
-- (name, effect-atoms) for every fn whose CALL performs a non-empty effect set:
-- the chain below follows what calling a callee performs, not what a host
-- could reach through it.
export
fnEffectsTable : List (String, Scheme) -> EffectTable
fnEffectsTable schemes = omFromPairs (reverseL (effectfulPairs schemes)) omEmpty

effectfulPairs : List (String, Scheme) -> List (String, List Atom)
effectfulPairs [] = []
effectfulPairs ((name, sch) :: rest) = match callPerformed sch
  [] => effectfulPairs rest
  effs => (name, effs) :: effectfulPairs rest

-- What applying a binding performs: its forcing row and the rows along its
-- result spine, an effect index returned included.
callPerformed : Scheme -> List Atom
callPerformed (Forall _ _ _ _ force mono) =
  atomsUnion (effrowLabels force) (resultSpineRows mono)

resultSpineRows : Mono -> List Atom
resultSpineRows m = match normalize m
  TFun _ row res => atomsUnion (effrowLabels row) (resultSpineRows res)
  TEff row => effrowLabels row
  TVar _ | TCon _ _ | TRigid _ | TApp _ _ | TQual _ _ | TAuth _ => []

-- Whether [atom] is of the label [culprit] is, the declaring module included.
export
ofLabel : FrozenAtom -> Atom -> Bool
ofLabel culprit atom = qualifiedKey atom == frozenKey culprit

frozenKey : FrozenAtom -> String
frozenKey atom = match atom.origin
  OriginModule _ => "\"\{qualifiedLabel atom}\""
  _ => atom.label

-- What a callee on the way to [culprit], an atom a policy refuses, performs: an
-- atom of that label which [granted] does not admit.
export
refusedLike : List (String, Param) ->
  (FrozenAtom -> List EffParamTy) ->
  FrozenAtom ->
  Atom ->
  Bool
refusedLike domains granted culprit atom =
  let admitted = match freezeAtoms domains [atom]
    [frozen] => match permitAmong domains frozen (granted frozen)
      Permitted => True
      _ => False
    _ => False
  ofLabel culprit atom && not admitted

-- ── the via-chain ───────────────────────────────────────────────────────────
-- The route from `start` to a function whose own body performs `wanted`, one
-- test for each atom refused: at each step the callee that best explains it
-- (`byWitness`), or the next best where that one's calls lead only back into the
-- route.  A function's body performs it when it calls one of [primitives] that
-- does, or when no callee does.  Called only to explain a refusal.
export
viaChain : OrdMap Unit ->
  CallGraph ->
  EffectTable ->
  String ->
  List (Atom -> Bool) ->
  List String
viaChain primitives callGraph effTable start wanted = match (visit
  start
  (omInsert start () omEmpty))
  (Some route, _) => route
  -- Every function reached calls back into the route and none calls a
  -- primitive by name.
  (None, _) => unexplained start (omInsert start () omEmpty)
  where
    calleesOf fn = sortUniqS (optionOr [] (omLookup fn callGraph))
    -- The route from [fn], if one leads to such a body, and what was visited:
    -- a function that led nowhere once is not tried again.
    visit fn seen =
      let (prims, own) =
        partition (name => omHasKey name primitives) (calleesOf fn)
      match byWitness effTable wanted own
        [] => (Some [fn], seen)
        callees =>
          let (route, after) = firstRoute callees seen
          if isNone route
            && not (isEmpty (byWitness effTable wanted prims)) then
            (Some [fn], after)
          else
            (map (fn :: _) route, after)
    firstRoute [] seen = (None, seen)
    firstRoute (name :: rest) seen
      | omHasKey name seen = firstRoute rest seen
      | otherwise = match visit name (omInsert name () seen)
        (Some route, after) => (Some route, after)
        (None, after) => firstRoute rest after
    unexplained fn seen =
      match (find
        (name => not (omHasKey name seen))
        (byWitness effTable wanted (calleesOf fn)))
        Some name => fn :: unexplained name (omInsert name () seen)
        None => [fn]

-- Those of [names] that perform any of [wanted], the best explanation first:
-- the one that performs the most of it; then the one that performs the most of
-- it with a settled authority, since one that still names a parameter may be
-- admitted at the call; then the one that performs the earliest of it; then in
-- the order given.
byWitness : EffectTable -> List (Atom -> Bool) -> List String -> List String
byWitness effTable wanted names =
  let settled atom = isEmpty (authVars (atomAuth atom))
  let rank name =
    let atoms = optionOr [] (omLookup name effTable)
    let performed = map (accepts => any accepts atoms) wanted
    let fixed = map (accepts => any accepts (filterList settled atoms)) wanted
    (count performed, count fixed, 0 - leadingFalse performed)
  let ranked = map (name => (rank name, name)) names
  let performing = filterList (entry => fst3 (fst entry) > 0) ranked
  map snd (sortBy (a b => compare (fst b) (fst a)) performing)

count : List Bool -> Int
count flags = listLen (filterList identity flags)

leadingFalse : List Bool -> Int
leadingFalse (False :: rest) = 1 + leadingFalse rest
leadingFalse _ = 0

fst3 : (a, b, c) -> a
fst3 (a, _, _) = a
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "EffParamTy" true) (mem "TyConOrigin" true) (mem "Decl" true) (mem "ExternDecl" true) (mem "Expr" true) (mem "Arm" true) (mem "letBindName" false) (mem "Guard" true) (mem "DoStmt" true) (mem "LetBind" true) (mem "FunClause" true) (mem "FieldAssign" true) (mem "IfaceMethod" true))))
(DUse false (UseGroup ("types" "effect_authority") ((mem "authVars" false) (mem "authvarDefaultName" false))))
(DUse false (UseGroup ("types" "effect_rows") ((mem "effLabelOrigin" false) (mem "atomLabelOf" false) (mem "atomLabel" false) (mem "atomAuth" false) (mem "atomsUnion" false) (mem "Atom" true) (mem "effrowLabels" false))))
(DUse false (UseGroup ("types" "repr") ((mem "Scheme" true) (mem "Mono" true) (mem "normalize" false))))
(DUse false (UseGroup ("types" "effect_domain") ((mem "Param" false))))
(DUse false (UseGroup ("types" "capability_manifest") ((mem "EntryKey" true) (mem "ManifestRequest" true) (mem "InvocationProtocol" true) (mem "CapabilityManifest" true) (mem "FrozenAtom" true))))
(DUse false (UseGroup ("types" "manifest_publish") ((mem "freezeAtoms" false))))
(DUse false (UseGroup ("types" "capability_policy") ((mem "manifestAllowed" false) (mem "permitAmong" false) (mem "permitFrozen" false) (mem "qualifiedLabel" false))))
(DUse true (UseGroup ("types" "capability_policy") ((mem "PolicyVerdict" true) (mem "Permit" true) (mem "allOk" false))))
(DUse false (UseGroup ("list") ((mem "partition" false) (mem "sortBy" false))))
(DUse false (UseGroup ("support" "util") ((mem "sortUniqS" false) (mem "joinWith" false) (mem "reverseL" false) (mem "filterList" false) (mem "listLen" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromPairs" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omLookup" false))))
(DTypeSig true "policyRefusals" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param"))) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "EffParamTy"))) (TyCon "PolicyVerdict")))))
(DFunDef false "policyRefusals" ((PVar "domains") (PVar "atoms") (PVar "policy")) (EApp (EApp (EApp (EVar "manifestAllowed") (EVar "domains")) (ERecordCreate "CapabilityManifest" ((fa "request" (ERecordCreate "ManifestRequest" ((fa "entry" (ERecordCreate "EntryKey" ((fa "moduleId" (ELit (LString ""))) (fa "binding" (ELit (LString "legacy")))))) (fa "protocol" (EVar "HostInvocation"))))) (fa "atoms" (EApp (EApp (EVar "freezeAtoms") (EVar "domains")) (EVar "atoms"))) (fa "unanswered" (EListLit)) (fa "answered" (EListLit))))) (EVar "policy")))
(DTypeSig true "permitOf" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param"))) (TyFun (TyCon "Atom") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "EffParamTy"))) (TyCon "Permit")))))
(DFunDef false "permitOf" ((PVar "domains") (PVar "atom") (PVar "policy")) (EMatch (EApp (EApp (EVar "freezeAtoms") (EVar "domains")) (EListLit (EVar "atom"))) (arm (PList (PVar "frozen")) () (EApp (EApp (EApp (EVar "permitFrozen") (EVar "domains")) (EVar "frozen")) (EVar "policy"))) (arm PWild () (EVar "Forbidden"))))
(DTypeSig true "unresolvedWhy" (TyFun (TyCon "Atom") (TyCon "String")))
(DFunDef false "unresolvedWhy" ((PVar "a")) (EBlock (DoLet false false (PVar "names") (EApp (EApp (EVar "map") (ELam ((PVar "v")) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "authvarDefaultName") (EVar "v"))) (ELit (LString "`"))))) (EApp (EVar "authVars") (EApp (EVar "atomAuth") (EVar "a"))))) (DoExpr (EMatch (EVar "names") (arm (PList (PVar "one")) () (EBinOp "++" (EBinOp "++" (ELit (LString "authority variable ")) (EApp (EVar "$core.display") (EVar "one"))) (ELit (LString "")))) (arm PWild () (EBinOp "++" (EBinOp "++" (ELit (LString "authority variables ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EVar "names")))) (ELit (LString ""))))))))
(DTypeSig true "qualifiedKey" (TyFun (TyCon "Atom") (TyCon "String")))
(DFunDef false "qualifiedKey" ((PVar "a")) (EMatch (EApp (EVar "effLabelOrigin") (EApp (EVar "atomLabelOf") (EVar "a"))) (arm (PCon "OriginModule" (PVar "m")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "\"")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EApp (EVar "atomLabel") (EVar "a")))) (ELit (LString "\"")))) (arm PWild () (EApp (EVar "atomLabel") (EVar "a")))))
(DTypeAlias true "CallGraph" () (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))))
(DTypeAlias true "EffectTable" () (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Atom"))))
(DTypeSig false "collectEVars" (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "collectEVars" ((PCon "EVar" (PVar "n"))) (EListLit (EVar "n")))
(DFunDef false "collectEVars" ((PCon "ELoc" PWild (PVar "e"))) (EApp (EVar "collectEVars") (EVar "e")))
(DFunDef false "collectEVars" ((PCon "EMethodRef" (PVar "n"))) (EListLit (EVar "n")))
(DFunDef false "collectEVars" ((PCon "EDictApp" (PVar "n"))) (EListLit (EVar "n")))
(DFunDef false "collectEVars" ((PCon "EApp" (PVar "f") (PVar "x"))) (EBinOp "++" (EApp (EVar "collectEVars") (EVar "f")) (EApp (EVar "collectEVars") (EVar "x"))))
(DFunDef false "collectEVars" ((PCon "ELam" PWild (PVar "body"))) (EApp (EVar "collectEVars") (EVar "body")))
(DFunDef false "collectEVars" ((PCon "ELet" PWild PWild PWild (PVar "v") (PVar "body"))) (EBinOp "++" (EApp (EVar "collectEVars") (EVar "v")) (EApp (EVar "collectEVars") (EVar "body"))))
(DFunDef false "collectEVars" ((PCon "ELetGroup" (PVar "binds") (PVar "body"))) (EBinOp "++" (EApp (EApp (EVar "concatMapCP") (EVar "collectBind")) (EVar "binds")) (EApp (EVar "collectEVars") (EVar "body"))))
(DFunDef false "collectEVars" ((PCon "EMatch" (PVar "e") (PVar "arms"))) (EBinOp "++" (EApp (EVar "collectEVars") (EVar "e")) (EApp (EApp (EVar "concatMapCP") (EVar "collectArm")) (EVar "arms"))))
(DFunDef false "collectEVars" ((PCon "EIf" (PVar "c") (PVar "t") (PVar "f"))) (EBinOp "++" (EBinOp "++" (EApp (EVar "collectEVars") (EVar "c")) (EApp (EVar "collectEVars") (EVar "t"))) (EApp (EVar "collectEVars") (EVar "f"))))
(DFunDef false "collectEVars" ((PCon "EBinOp" PWild (PVar "a") (PVar "b") PWild)) (EBinOp "++" (EApp (EVar "collectEVars") (EVar "a")) (EApp (EVar "collectEVars") (EVar "b"))))
(DFunDef false "collectEVars" ((PCon "EUnOp" PWild (PVar "e") PWild)) (EApp (EVar "collectEVars") (EVar "e")))
(DFunDef false "collectEVars" ((PCon "EInfix" PWild (PVar "a") (PVar "b"))) (EBinOp "++" (EApp (EVar "collectEVars") (EVar "a")) (EApp (EVar "collectEVars") (EVar "b"))))
(DFunDef false "collectEVars" ((PCon "EAnnot" (PVar "e") PWild)) (EApp (EVar "collectEVars") (EVar "e")))
(DFunDef false "collectEVars" ((PCon "EDoOrigin" PWild (PVar "e"))) (EApp (EVar "collectEVars") (EVar "e")))
(DFunDef false "collectEVars" ((PCon "EHeadAnnot" (PVar "e") PWild)) (EApp (EVar "collectEVars") (EVar "e")))
(DFunDef false "collectEVars" ((PCon "EFieldAccess" (PVar "e") PWild PWild)) (EApp (EVar "collectEVars") (EVar "e")))
(DFunDef false "collectEVars" ((PCon "ERecordCreate" PWild PWild (PVar "flds"))) (EApp (EApp (EVar "concatMapCP") (EVar "collectFieldAssign")) (EVar "flds")))
(DFunDef false "collectEVars" ((PCon "ERecordUpdate" (PVar "e") (PVar "flds") PWild)) (EBinOp "++" (EApp (EVar "collectEVars") (EVar "e")) (EApp (EApp (EVar "concatMapCP") (EVar "collectFieldAssign")) (EVar "flds"))))
(DFunDef false "collectEVars" ((PCon "EVariantUpdate" PWild PWild (PVar "e") (PVar "flds"))) (EBinOp "++" (EApp (EVar "collectEVars") (EVar "e")) (EApp (EApp (EVar "concatMapCP") (EVar "collectFieldAssign")) (EVar "flds"))))
(DFunDef false "collectEVars" ((PCon "ETuple" (PVar "es"))) (EApp (EApp (EVar "concatMapCP") (EVar "collectEVars")) (EVar "es")))
(DFunDef false "collectEVars" ((PCon "EListLit" (PVar "es"))) (EApp (EApp (EVar "concatMapCP") (EVar "collectEVars")) (EVar "es")))
(DFunDef false "collectEVars" ((PCon "EArrayLit" (PVar "es"))) (EApp (EApp (EVar "concatMapCP") (EVar "collectEVars")) (EVar "es")))
(DFunDef false "collectEVars" ((PCon "ERangeList" (PVar "a") (PVar "b") PWild)) (EBinOp "++" (EApp (EVar "collectEVars") (EVar "a")) (EApp (EVar "collectEVars") (EVar "b"))))
(DFunDef false "collectEVars" ((PCon "ERangeArray" (PVar "a") (PVar "b") PWild)) (EBinOp "++" (EApp (EVar "collectEVars") (EVar "a")) (EApp (EVar "collectEVars") (EVar "b"))))
(DFunDef false "collectEVars" ((PCon "ESlice" (PVar "a") (PVar "b") (PVar "c") PWild)) (EBinOp "++" (EBinOp "++" (EApp (EVar "collectEVars") (EVar "a")) (EApp (EVar "collectEVars") (EVar "b"))) (EApp (EVar "collectEVars") (EVar "c"))))
(DFunDef false "collectEVars" ((PCon "EIndex" (PVar "a") (PVar "b"))) (EBinOp "++" (EApp (EVar "collectEVars") (EVar "a")) (EApp (EVar "collectEVars") (EVar "b"))))
(DFunDef false "collectEVars" ((PCon "EBlock" (PVar "stmts"))) (EApp (EApp (EVar "concatMapCP") (EVar "collectStmt")) (EVar "stmts")))
(DFunDef false "collectEVars" ((PCon "EDo" PWild (PVar "stmts"))) (EApp (EApp (EVar "concatMapCP") (EVar "collectStmt")) (EVar "stmts")))
(DFunDef false "collectEVars" ((POr (PCon "ELit" PWild) (PCon "ESection" PWild) (PCon "EStringInterp" PWild) (PCon "EGuards" PWild) (PCon "EMapLit" PWild PWild) (PCon "ESetLit" PWild PWild) (PCon "EAsPat" PWild PWild) (PCon "EOrPat" PWild) (PCon "EVarAt" PWild PWild) (PCon "ERef" PWild PWild) (PCon "EMethodAt" PWild PWild PWild) (PCon "EDictAt" PWild PWild PWild) (PCon "ENumLit" PWild PWild PWild) (PCon "EWideLit" PWild PWild PWild PWild))) (EListLit))
(DTypeSig false "collectBind" (TyFun (TyCon "LetBind") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "collectBind" ((PCon "LetBind" PWild (PVar "clauses") PWild PWild)) (EApp (EApp (EVar "concatMapCP") (EVar "collectClause")) (EVar "clauses")))
(DTypeSig false "collectClause" (TyFun (TyCon "FunClause") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "collectClause" ((PCon "FunClause" PWild (PVar "body"))) (EApp (EVar "collectEVars") (EVar "body")))
(DTypeSig false "collectArm" (TyFun (TyCon "Arm") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "collectArm" ((PCon "Arm" PWild (PVar "guards") (PVar "body"))) (EBinOp "++" (EApp (EApp (EVar "concatMapCP") (EVar "collectGuard")) (EVar "guards")) (EApp (EVar "collectEVars") (EVar "body"))))
(DTypeSig false "collectGuard" (TyFun (TyCon "Guard") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "collectGuard" ((PCon "GBool" (PVar "e"))) (EApp (EVar "collectEVars") (EVar "e")))
(DFunDef false "collectGuard" ((PCon "GBind" PWild (PVar "e"))) (EApp (EVar "collectEVars") (EVar "e")))
(DTypeSig false "collectFieldAssign" (TyFun (TyCon "FieldAssign") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "collectFieldAssign" ((PCon "FieldAssign" PWild (PVar "e"))) (EApp (EVar "collectEVars") (EVar "e")))
(DTypeSig false "collectStmt" (TyFun (TyCon "DoStmt") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "collectStmt" ((PCon "DoExpr" (PVar "e"))) (EApp (EVar "collectEVars") (EVar "e")))
(DFunDef false "collectStmt" ((PCon "DoBind" PWild (PVar "e"))) (EApp (EVar "collectEVars") (EVar "e")))
(DFunDef false "collectStmt" ((PCon "DoLet" PWild PWild PWild (PVar "e") PWild)) (EApp (EVar "collectEVars") (EVar "e")))
(DFunDef false "collectStmt" ((PCon "DoAssign" PWild (PVar "e"))) (EApp (EVar "collectEVars") (EVar "e")))
(DTypeSig false "concatMapCP" (TyFun (TyFun (TyVar "a") (TyApp (TyCon "List") (TyVar "b"))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "b")))))
(DFunDef false "concatMapCP" (PWild (PList)) (EListLit))
(DFunDef false "concatMapCP" ((PVar "f") (PCons (PVar "x") (PVar "xs"))) (EBinOp "++" (EApp (EVar "f") (EVar "x")) (EApp (EApp (EVar "concatMapCP") (EVar "f")) (EVar "xs"))))
(DTypeSig true "topNames" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "topNames" ((PCon "DFunDef" PWild (PVar "n") PWild PWild PWild PWild)) (EListLit (EVar "n")))
(DFunDef false "topNames" ((PCon "DExtern" (PRec "ExternDecl" ((rf "edName" (PVar "n"))) true))) (EListLit (EVar "n")))
(DFunDef false "topNames" ((PRec "DInterface" ((rf "methods" None)) true)) (EApp (EApp (EVar "map") (ELam ((PCon "IfaceMethod" (PVar "n") PWild PWild PWild)) (EVar "n"))) (EVar "methods")))
(DFunDef false "topNames" ((PCon "DLetGroup" PWild (PVar "binds"))) (EApp (EApp (EVar "map") (EVar "letBindName")) (EVar "binds")))
(DFunDef false "topNames" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "topNames") (EVar "d")))
(DFunDef false "topNames" (PWild) (EListLit))
(DTypeSig false "clauseBodies" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "clauseBodies" ((PCon "DFunDef" PWild (PVar "n") PWild (PVar "body") PWild PWild)) (EListLit (ETuple (EVar "n") (EApp (EVar "collectEVars") (EVar "body")))))
(DFunDef false "clauseBodies" ((PCon "DLetGroup" PWild (PVar "binds"))) (EApp (EApp (EVar "map") (ELam ((PVar "bind")) (ETuple (EApp (EVar "letBindName") (EVar "bind")) (EApp (EVar "collectBind") (EVar "bind"))))) (EVar "binds")))
(DFunDef false "clauseBodies" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "clauseBodies") (EVar "d")))
(DFunDef false "clauseBodies" (PWild) (EListLit))
(DTypeSig true "buildCallGraph" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "CallGraph"))))
(DFunDef false "buildCallGraph" ((PVar "tops") (PVar "decls")) (EBlock (DoLet false true (PVar "addClause") (ELam ((PVar "graph")) (ELam ((PTuple (PVar "n") (PVar "refs"))) (EBlock (DoLet false false (PVar "calls") (EApp (EApp (EVar "filterList") (ELam ((PVar "r")) (EApp (EApp (EVar "omHasKey") (EVar "r")) (EVar "tops")))) (EVar "refs"))) (DoExpr (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (EBinOp "++" (EVar "calls") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "n")) (EVar "graph"))))) (EVar "graph"))))))) (DoExpr (EApp (EApp (EApp (EVar "fold") (EVar "addClause")) (EVar "omEmpty")) (EApp (EApp (EVar "concatMapCP") (EVar "clauseBodies")) (EVar "decls"))))))
(DTypeSig true "fnEffectsTable" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme"))) (TyCon "EffectTable")))
(DFunDef false "fnEffectsTable" ((PVar "schemes")) (EApp (EApp (EVar "omFromPairs") (EApp (EVar "reverseL") (EApp (EVar "effectfulPairs") (EVar "schemes")))) (EVar "omEmpty")))
(DTypeSig false "effectfulPairs" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Atom"))))))
(DFunDef false "effectfulPairs" ((PList)) (EListLit))
(DFunDef false "effectfulPairs" ((PCons (PTuple (PVar "name") (PVar "sch")) (PVar "rest"))) (EMatch (EApp (EVar "callPerformed") (EVar "sch")) (arm (PList) () (EApp (EVar "effectfulPairs") (EVar "rest"))) (arm (PVar "effs") () (EBinOp "::" (ETuple (EVar "name") (EVar "effs")) (EApp (EVar "effectfulPairs") (EVar "rest"))))))
(DTypeSig false "callPerformed" (TyFun (TyCon "Scheme") (TyApp (TyCon "List") (TyCon "Atom"))))
(DFunDef false "callPerformed" ((PCon "Forall" PWild PWild PWild PWild (PVar "force") (PVar "mono"))) (EApp (EApp (EVar "atomsUnion") (EApp (EVar "effrowLabels") (EVar "force"))) (EApp (EVar "resultSpineRows") (EVar "mono"))))
(DTypeSig false "resultSpineRows" (TyFun (TyCon "Mono") (TyApp (TyCon "List") (TyCon "Atom"))))
(DFunDef false "resultSpineRows" ((PVar "m")) (EMatch (EApp (EVar "normalize") (EVar "m")) (arm (PCon "TFun" PWild (PVar "row") (PVar "res")) () (EApp (EApp (EVar "atomsUnion") (EApp (EVar "effrowLabels") (EVar "row"))) (EApp (EVar "resultSpineRows") (EVar "res")))) (arm (PCon "TEff" (PVar "row")) () (EApp (EVar "effrowLabels") (EVar "row"))) (arm (POr (PCon "TVar" PWild) (PCon "TCon" PWild PWild) (PCon "TRigid" PWild) (PCon "TApp" PWild PWild) (PCon "TQual" PWild PWild) (PCon "TAuth" PWild)) () (EListLit))))
(DTypeSig true "ofLabel" (TyFun (TyCon "FrozenAtom") (TyFun (TyCon "Atom") (TyCon "Bool"))))
(DFunDef false "ofLabel" ((PVar "culprit") (PVar "atom")) (EBinOp "==" (EApp (EVar "qualifiedKey") (EVar "atom")) (EApp (EVar "frozenKey") (EVar "culprit"))))
(DTypeSig false "frozenKey" (TyFun (TyCon "FrozenAtom") (TyCon "String")))
(DFunDef false "frozenKey" ((PVar "atom")) (EMatch (EFieldAccess (EVar "atom") "origin") (arm (PCon "OriginModule" PWild) () (EBinOp "++" (EBinOp "++" (ELit (LString "\"")) (EApp (EVar "$core.display") (EApp (EVar "qualifiedLabel") (EVar "atom")))) (ELit (LString "\"")))) (arm PWild () (EFieldAccess (EVar "atom") "label"))))
(DTypeSig true "refusedLike" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param"))) (TyFun (TyFun (TyCon "FrozenAtom") (TyApp (TyCon "List") (TyCon "EffParamTy"))) (TyFun (TyCon "FrozenAtom") (TyFun (TyCon "Atom") (TyCon "Bool"))))))
(DFunDef false "refusedLike" ((PVar "domains") (PVar "granted") (PVar "culprit") (PVar "atom")) (EBlock (DoLet false false (PVar "admitted") (EMatch (EApp (EApp (EVar "freezeAtoms") (EVar "domains")) (EListLit (EVar "atom"))) (arm (PList (PVar "frozen")) () (EMatch (EApp (EApp (EApp (EVar "permitAmong") (EVar "domains")) (EVar "frozen")) (EApp (EVar "granted") (EVar "frozen"))) (arm (PCon "Permitted") () (EVar "True")) (arm PWild () (EVar "False")))) (arm PWild () (EVar "False")))) (DoExpr (EBinOp "&&" (EApp (EApp (EVar "ofLabel") (EVar "culprit")) (EVar "atom")) (EApp (EVar "not") (EVar "admitted"))))))
(DTypeSig true "viaChain" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CallGraph") (TyFun (TyCon "EffectTable") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyFun (TyCon "Atom") (TyCon "Bool"))) (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "viaChain" ((PVar "primitives") (PVar "callGraph") (PVar "effTable") (PVar "start") (PVar "wanted")) (ELetGroup ((lgb "calleesOf" (clause ((PVar "fn")) (EApp (EVar "sortUniqS") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "fn")) (EVar "callGraph")))))) (lgb "visit" (clause ((PVar "fn") (PVar "seen")) (EBlock (DoLet false false (PTuple (PVar "prims") (PVar "own")) (EApp (EApp (EVar "partition") (ELam ((PVar "name")) (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "primitives")))) (EApp (EVar "calleesOf") (EVar "fn")))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "byWitness") (EVar "effTable")) (EVar "wanted")) (EVar "own")) (arm (PList) () (ETuple (EApp (EVar "Some") (EListLit (EVar "fn"))) (EVar "seen"))) (arm (PVar "callees") () (EBlock (DoLet false false (PTuple (PVar "route") (PVar "after")) (EApp (EApp (EVar "firstRoute") (EVar "callees")) (EVar "seen"))) (DoExpr (EIf (EBinOp "&&" (EApp (EVar "isNone") (EVar "route")) (EApp (EVar "not") (EApp (EVar "isEmpty") (EApp (EApp (EApp (EVar "byWitness") (EVar "effTable")) (EVar "wanted")) (EVar "prims"))))) (ETuple (EApp (EVar "Some") (EListLit (EVar "fn"))) (EVar "after")) (ETuple (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "::" (EVar "fn") (EVar "$sec$s")))) (EVar "route")) (EVar "after"))))))))))) (lgb "firstRoute" (clause ((PList) (PVar "seen")) (ETuple (EVar "None") (EVar "seen"))) (clause ((PCons (PVar "name") (PVar "rest")) (PVar "seen")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "seen")) (EApp (EApp (EVar "firstRoute") (EVar "rest")) (EVar "seen")) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "visit") (EVar "name")) (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (ELit LUnit)) (EVar "seen"))) (arm (PTuple (PCon "Some" (PVar "route")) (PVar "after")) () (ETuple (EApp (EVar "Some") (EVar "route")) (EVar "after"))) (arm (PTuple (PCon "None") (PVar "after")) () (EApp (EApp (EVar "firstRoute") (EVar "rest")) (EVar "after")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))) (lgb "unexplained" (clause ((PVar "fn") (PVar "seen")) (EMatch (EApp (EApp (EVar "find") (ELam ((PVar "name")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "seen"))))) (EApp (EApp (EApp (EVar "byWitness") (EVar "effTable")) (EVar "wanted")) (EApp (EVar "calleesOf") (EVar "fn")))) (arm (PCon "Some" (PVar "name")) () (EBinOp "::" (EVar "fn") (EApp (EApp (EVar "unexplained") (EVar "name")) (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (ELit LUnit)) (EVar "seen"))))) (arm (PCon "None") () (EListLit (EVar "fn"))))))) (EMatch (EApp (EApp (EVar "visit") (EVar "start")) (EApp (EApp (EApp (EVar "omInsert") (EVar "start")) (ELit LUnit)) (EVar "omEmpty"))) (arm (PTuple (PCon "Some" (PVar "route")) PWild) () (EVar "route")) (arm (PTuple (PCon "None") PWild) () (EApp (EApp (EVar "unexplained") (EVar "start")) (EApp (EApp (EApp (EVar "omInsert") (EVar "start")) (ELit LUnit)) (EVar "omEmpty")))))))
(DTypeSig false "byWitness" (TyFun (TyCon "EffectTable") (TyFun (TyApp (TyCon "List") (TyFun (TyCon "Atom") (TyCon "Bool"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "byWitness" ((PVar "effTable") (PVar "wanted") (PVar "names")) (EBlock (DoLet false true (PVar "settled") (ELam ((PVar "atom")) (EApp (EVar "isEmpty") (EApp (EVar "authVars") (EApp (EVar "atomAuth") (EVar "atom")))))) (DoLet false true (PVar "rank") (ELam ((PVar "name")) (EBlock (DoLet false false (PVar "atoms") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "effTable")))) (DoLet false false (PVar "performed") (EApp (EApp (EVar "map") (ELam ((PVar "accepts")) (EApp (EApp (EVar "any") (EVar "accepts")) (EVar "atoms")))) (EVar "wanted"))) (DoLet false false (PVar "fixed") (EApp (EApp (EVar "map") (ELam ((PVar "accepts")) (EApp (EApp (EVar "any") (EVar "accepts")) (EApp (EApp (EVar "filterList") (EVar "settled")) (EVar "atoms"))))) (EVar "wanted"))) (DoExpr (ETuple (EApp (EVar "count") (EVar "performed")) (EApp (EVar "count") (EVar "fixed")) (EBinOp "-" (ELit (LInt 0)) (EApp (EVar "leadingFalse") (EVar "performed")))))))) (DoLet false false (PVar "ranked") (EApp (EApp (EVar "map") (ELam ((PVar "name")) (ETuple (EApp (EVar "rank") (EVar "name")) (EVar "name")))) (EVar "names"))) (DoLet false false (PVar "performing") (EApp (EApp (EVar "filterList") (ELam ((PVar "entry")) (EBinOp ">" (EApp (EVar "fst3") (EApp (EVar "fst") (EVar "entry"))) (ELit (LInt 0))))) (EVar "ranked"))) (DoExpr (EApp (EApp (EVar "map") (EVar "snd")) (EApp (EApp (EVar "sortBy") (ELam ((PVar "a") (PVar "b")) (EApp (EApp (EVar "compare") (EApp (EVar "fst") (EVar "b"))) (EApp (EVar "fst") (EVar "a"))))) (EVar "performing"))))))
(DTypeSig false "count" (TyFun (TyApp (TyCon "List") (TyCon "Bool")) (TyCon "Int")))
(DFunDef false "count" ((PVar "flags")) (EApp (EVar "listLen") (EApp (EApp (EVar "filterList") (EVar "identity")) (EVar "flags"))))
(DTypeSig false "leadingFalse" (TyFun (TyApp (TyCon "List") (TyCon "Bool")) (TyCon "Int")))
(DFunDef false "leadingFalse" ((PCons (PCon "False") (PVar "rest"))) (EBinOp "+" (ELit (LInt 1)) (EApp (EVar "leadingFalse") (EVar "rest"))))
(DFunDef false "leadingFalse" (PWild) (ELit (LInt 0)))
(DTypeSig false "fst3" (TyFun (TyTuple (TyVar "a") (TyVar "b") (TyVar "c")) (TyVar "a")))
(DFunDef false "fst3" ((PTuple (PVar "a") PWild PWild)) (EVar "a"))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "EffParamTy" true) (mem "TyConOrigin" true) (mem "Decl" true) (mem "ExternDecl" true) (mem "Expr" true) (mem "Arm" true) (mem "letBindName" false) (mem "Guard" true) (mem "DoStmt" true) (mem "LetBind" true) (mem "FunClause" true) (mem "FieldAssign" true) (mem "IfaceMethod" true))))
(DUse false (UseGroup ("types" "effect_authority") ((mem "authVars" false) (mem "authvarDefaultName" false))))
(DUse false (UseGroup ("types" "effect_rows") ((mem "effLabelOrigin" false) (mem "atomLabelOf" false) (mem "atomLabel" false) (mem "atomAuth" false) (mem "atomsUnion" false) (mem "Atom" true) (mem "effrowLabels" false))))
(DUse false (UseGroup ("types" "repr") ((mem "Scheme" true) (mem "Mono" true) (mem "normalize" false))))
(DUse false (UseGroup ("types" "effect_domain") ((mem "Param" false))))
(DUse false (UseGroup ("types" "capability_manifest") ((mem "EntryKey" true) (mem "ManifestRequest" true) (mem "InvocationProtocol" true) (mem "CapabilityManifest" true) (mem "FrozenAtom" true))))
(DUse false (UseGroup ("types" "manifest_publish") ((mem "freezeAtoms" false))))
(DUse false (UseGroup ("types" "capability_policy") ((mem "manifestAllowed" false) (mem "permitAmong" false) (mem "permitFrozen" false) (mem "qualifiedLabel" false))))
(DUse true (UseGroup ("types" "capability_policy") ((mem "PolicyVerdict" true) (mem "Permit" true) (mem "allOk" false))))
(DUse false (UseGroup ("list") ((mem "partition" false) (mem "sortBy" false))))
(DUse false (UseGroup ("support" "util") ((mem "sortUniqS" false) (mem "joinWith" false) (mem "reverseL" false) (mem "filterList" false) (mem "listLen" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromPairs" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omLookup" false))))
(DTypeSig true "policyRefusals" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param"))) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "EffParamTy"))) (TyCon "PolicyVerdict")))))
(DFunDef false "policyRefusals" ((PVar "domains") (PVar "atoms") (PVar "policy")) (EApp (EApp (EApp (EVar "manifestAllowed") (EVar "domains")) (ERecordCreate "CapabilityManifest" ((fa "request" (ERecordCreate "ManifestRequest" ((fa "entry" (ERecordCreate "EntryKey" ((fa "moduleId" (ELit (LString ""))) (fa "binding" (ELit (LString "legacy")))))) (fa "protocol" (EVar "HostInvocation"))))) (fa "atoms" (EApp (EApp (EVar "freezeAtoms") (EVar "domains")) (EVar "atoms"))) (fa "unanswered" (EListLit)) (fa "answered" (EListLit))))) (EVar "policy")))
(DTypeSig true "permitOf" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param"))) (TyFun (TyCon "Atom") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "EffParamTy"))) (TyCon "Permit")))))
(DFunDef false "permitOf" ((PVar "domains") (PVar "atom") (PVar "policy")) (EMatch (EApp (EApp (EVar "freezeAtoms") (EVar "domains")) (EListLit (EVar "atom"))) (arm (PList (PVar "frozen")) () (EApp (EApp (EApp (EVar "permitFrozen") (EVar "domains")) (EVar "frozen")) (EVar "policy"))) (arm PWild () (EVar "Forbidden"))))
(DTypeSig true "unresolvedWhy" (TyFun (TyCon "Atom") (TyCon "String")))
(DFunDef false "unresolvedWhy" ((PVar "a")) (EBlock (DoLet false false (PVar "names") (EApp (EApp (EMethodRef "map") (ELam ((PVar "v")) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "authvarDefaultName") (EVar "v"))) (ELit (LString "`"))))) (EApp (EVar "authVars") (EApp (EVar "atomAuth") (EVar "a"))))) (DoExpr (EMatch (EVar "names") (arm (PList (PVar "one")) () (EBinOp "++" (EBinOp "++" (ELit (LString "authority variable ")) (EApp (EVar "$core.display") (EVar "one"))) (ELit (LString "")))) (arm PWild () (EBinOp "++" (EBinOp "++" (ELit (LString "authority variables ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EVar "names")))) (ELit (LString ""))))))))
(DTypeSig true "qualifiedKey" (TyFun (TyCon "Atom") (TyCon "String")))
(DFunDef false "qualifiedKey" ((PVar "a")) (EMatch (EApp (EVar "effLabelOrigin") (EApp (EVar "atomLabelOf") (EVar "a"))) (arm (PCon "OriginModule" (PVar "m")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "\"")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EApp (EVar "atomLabel") (EVar "a")))) (ELit (LString "\"")))) (arm PWild () (EApp (EVar "atomLabel") (EVar "a")))))
(DTypeAlias true "CallGraph" () (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))))
(DTypeAlias true "EffectTable" () (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Atom"))))
(DTypeSig false "collectEVars" (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "collectEVars" ((PCon "EVar" (PVar "n"))) (EListLit (EVar "n")))
(DFunDef false "collectEVars" ((PCon "ELoc" PWild (PVar "e"))) (EApp (EVar "collectEVars") (EVar "e")))
(DFunDef false "collectEVars" ((PCon "EMethodRef" (PVar "n"))) (EListLit (EVar "n")))
(DFunDef false "collectEVars" ((PCon "EDictApp" (PVar "n"))) (EListLit (EVar "n")))
(DFunDef false "collectEVars" ((PCon "EApp" (PVar "f") (PVar "x"))) (EBinOp "++" (EApp (EVar "collectEVars") (EVar "f")) (EApp (EVar "collectEVars") (EVar "x"))))
(DFunDef false "collectEVars" ((PCon "ELam" PWild (PVar "body"))) (EApp (EVar "collectEVars") (EVar "body")))
(DFunDef false "collectEVars" ((PCon "ELet" PWild PWild PWild (PVar "v") (PVar "body"))) (EBinOp "++" (EApp (EVar "collectEVars") (EVar "v")) (EApp (EVar "collectEVars") (EVar "body"))))
(DFunDef false "collectEVars" ((PCon "ELetGroup" (PVar "binds") (PVar "body"))) (EBinOp "++" (EApp (EApp (EVar "concatMapCP") (EVar "collectBind")) (EVar "binds")) (EApp (EVar "collectEVars") (EVar "body"))))
(DFunDef false "collectEVars" ((PCon "EMatch" (PVar "e") (PVar "arms"))) (EBinOp "++" (EApp (EVar "collectEVars") (EVar "e")) (EApp (EApp (EVar "concatMapCP") (EVar "collectArm")) (EVar "arms"))))
(DFunDef false "collectEVars" ((PCon "EIf" (PVar "c") (PVar "t") (PVar "f"))) (EBinOp "++" (EBinOp "++" (EApp (EVar "collectEVars") (EVar "c")) (EApp (EVar "collectEVars") (EVar "t"))) (EApp (EVar "collectEVars") (EVar "f"))))
(DFunDef false "collectEVars" ((PCon "EBinOp" PWild (PVar "a") (PVar "b") PWild)) (EBinOp "++" (EApp (EVar "collectEVars") (EVar "a")) (EApp (EVar "collectEVars") (EVar "b"))))
(DFunDef false "collectEVars" ((PCon "EUnOp" PWild (PVar "e") PWild)) (EApp (EVar "collectEVars") (EVar "e")))
(DFunDef false "collectEVars" ((PCon "EInfix" PWild (PVar "a") (PVar "b"))) (EBinOp "++" (EApp (EVar "collectEVars") (EVar "a")) (EApp (EVar "collectEVars") (EVar "b"))))
(DFunDef false "collectEVars" ((PCon "EAnnot" (PVar "e") PWild)) (EApp (EVar "collectEVars") (EVar "e")))
(DFunDef false "collectEVars" ((PCon "EDoOrigin" PWild (PVar "e"))) (EApp (EVar "collectEVars") (EVar "e")))
(DFunDef false "collectEVars" ((PCon "EHeadAnnot" (PVar "e") PWild)) (EApp (EVar "collectEVars") (EVar "e")))
(DFunDef false "collectEVars" ((PCon "EFieldAccess" (PVar "e") PWild PWild)) (EApp (EVar "collectEVars") (EVar "e")))
(DFunDef false "collectEVars" ((PCon "ERecordCreate" PWild PWild (PVar "flds"))) (EApp (EApp (EVar "concatMapCP") (EVar "collectFieldAssign")) (EVar "flds")))
(DFunDef false "collectEVars" ((PCon "ERecordUpdate" (PVar "e") (PVar "flds") PWild)) (EBinOp "++" (EApp (EVar "collectEVars") (EVar "e")) (EApp (EApp (EVar "concatMapCP") (EVar "collectFieldAssign")) (EVar "flds"))))
(DFunDef false "collectEVars" ((PCon "EVariantUpdate" PWild PWild (PVar "e") (PVar "flds"))) (EBinOp "++" (EApp (EVar "collectEVars") (EVar "e")) (EApp (EApp (EVar "concatMapCP") (EVar "collectFieldAssign")) (EVar "flds"))))
(DFunDef false "collectEVars" ((PCon "ETuple" (PVar "es"))) (EApp (EApp (EVar "concatMapCP") (EVar "collectEVars")) (EVar "es")))
(DFunDef false "collectEVars" ((PCon "EListLit" (PVar "es"))) (EApp (EApp (EVar "concatMapCP") (EVar "collectEVars")) (EVar "es")))
(DFunDef false "collectEVars" ((PCon "EArrayLit" (PVar "es"))) (EApp (EApp (EVar "concatMapCP") (EVar "collectEVars")) (EVar "es")))
(DFunDef false "collectEVars" ((PCon "ERangeList" (PVar "a") (PVar "b") PWild)) (EBinOp "++" (EApp (EVar "collectEVars") (EVar "a")) (EApp (EVar "collectEVars") (EVar "b"))))
(DFunDef false "collectEVars" ((PCon "ERangeArray" (PVar "a") (PVar "b") PWild)) (EBinOp "++" (EApp (EVar "collectEVars") (EVar "a")) (EApp (EVar "collectEVars") (EVar "b"))))
(DFunDef false "collectEVars" ((PCon "ESlice" (PVar "a") (PVar "b") (PVar "c") PWild)) (EBinOp "++" (EBinOp "++" (EApp (EVar "collectEVars") (EVar "a")) (EApp (EVar "collectEVars") (EVar "b"))) (EApp (EVar "collectEVars") (EVar "c"))))
(DFunDef false "collectEVars" ((PCon "EIndex" (PVar "a") (PVar "b"))) (EBinOp "++" (EApp (EVar "collectEVars") (EVar "a")) (EApp (EVar "collectEVars") (EVar "b"))))
(DFunDef false "collectEVars" ((PCon "EBlock" (PVar "stmts"))) (EApp (EApp (EVar "concatMapCP") (EVar "collectStmt")) (EVar "stmts")))
(DFunDef false "collectEVars" ((PCon "EDo" PWild (PVar "stmts"))) (EApp (EApp (EVar "concatMapCP") (EVar "collectStmt")) (EVar "stmts")))
(DFunDef false "collectEVars" ((POr (PCon "ELit" PWild) (PCon "ESection" PWild) (PCon "EStringInterp" PWild) (PCon "EGuards" PWild) (PCon "EMapLit" PWild PWild) (PCon "ESetLit" PWild PWild) (PCon "EAsPat" PWild PWild) (PCon "EOrPat" PWild) (PCon "EVarAt" PWild PWild) (PCon "ERef" PWild PWild) (PCon "EMethodAt" PWild PWild PWild) (PCon "EDictAt" PWild PWild PWild) (PCon "ENumLit" PWild PWild PWild) (PCon "EWideLit" PWild PWild PWild PWild))) (EListLit))
(DTypeSig false "collectBind" (TyFun (TyCon "LetBind") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "collectBind" ((PCon "LetBind" PWild (PVar "clauses") PWild PWild)) (EApp (EApp (EVar "concatMapCP") (EVar "collectClause")) (EVar "clauses")))
(DTypeSig false "collectClause" (TyFun (TyCon "FunClause") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "collectClause" ((PCon "FunClause" PWild (PVar "body"))) (EApp (EVar "collectEVars") (EVar "body")))
(DTypeSig false "collectArm" (TyFun (TyCon "Arm") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "collectArm" ((PCon "Arm" PWild (PVar "guards") (PVar "body"))) (EBinOp "++" (EApp (EApp (EVar "concatMapCP") (EVar "collectGuard")) (EVar "guards")) (EApp (EVar "collectEVars") (EVar "body"))))
(DTypeSig false "collectGuard" (TyFun (TyCon "Guard") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "collectGuard" ((PCon "GBool" (PVar "e"))) (EApp (EVar "collectEVars") (EVar "e")))
(DFunDef false "collectGuard" ((PCon "GBind" PWild (PVar "e"))) (EApp (EVar "collectEVars") (EVar "e")))
(DTypeSig false "collectFieldAssign" (TyFun (TyCon "FieldAssign") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "collectFieldAssign" ((PCon "FieldAssign" PWild (PVar "e"))) (EApp (EVar "collectEVars") (EVar "e")))
(DTypeSig false "collectStmt" (TyFun (TyCon "DoStmt") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "collectStmt" ((PCon "DoExpr" (PVar "e"))) (EApp (EVar "collectEVars") (EVar "e")))
(DFunDef false "collectStmt" ((PCon "DoBind" PWild (PVar "e"))) (EApp (EVar "collectEVars") (EVar "e")))
(DFunDef false "collectStmt" ((PCon "DoLet" PWild PWild PWild (PVar "e") PWild)) (EApp (EVar "collectEVars") (EVar "e")))
(DFunDef false "collectStmt" ((PCon "DoAssign" PWild (PVar "e"))) (EApp (EVar "collectEVars") (EVar "e")))
(DTypeSig false "concatMapCP" (TyFun (TyFun (TyVar "a") (TyApp (TyCon "List") (TyVar "b"))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "b")))))
(DFunDef false "concatMapCP" (PWild (PList)) (EListLit))
(DFunDef false "concatMapCP" ((PVar "f") (PCons (PVar "x") (PVar "xs"))) (EBinOp "++" (EApp (EVar "f") (EVar "x")) (EApp (EApp (EVar "concatMapCP") (EVar "f")) (EVar "xs"))))
(DTypeSig true "topNames" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "topNames" ((PCon "DFunDef" PWild (PVar "n") PWild PWild PWild PWild)) (EListLit (EVar "n")))
(DFunDef false "topNames" ((PCon "DExtern" (PRec "ExternDecl" ((rf "edName" (PVar "n"))) true))) (EListLit (EVar "n")))
(DFunDef false "topNames" ((PRec "DInterface" ((rf "methods" None)) true)) (EApp (EApp (EMethodRef "map") (ELam ((PCon "IfaceMethod" (PVar "n") PWild PWild PWild)) (EVar "n"))) (EVar "methods")))
(DFunDef false "topNames" ((PCon "DLetGroup" PWild (PVar "binds"))) (EApp (EApp (EMethodRef "map") (EVar "letBindName")) (EVar "binds")))
(DFunDef false "topNames" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "topNames") (EVar "d")))
(DFunDef false "topNames" (PWild) (EListLit))
(DTypeSig false "clauseBodies" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "clauseBodies" ((PCon "DFunDef" PWild (PVar "n") PWild (PVar "body") PWild PWild)) (EListLit (ETuple (EVar "n") (EApp (EVar "collectEVars") (EVar "body")))))
(DFunDef false "clauseBodies" ((PCon "DLetGroup" PWild (PVar "binds"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "bind")) (ETuple (EApp (EVar "letBindName") (EVar "bind")) (EApp (EVar "collectBind") (EVar "bind"))))) (EVar "binds")))
(DFunDef false "clauseBodies" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "clauseBodies") (EVar "d")))
(DFunDef false "clauseBodies" (PWild) (EListLit))
(DTypeSig true "buildCallGraph" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "CallGraph"))))
(DFunDef false "buildCallGraph" ((PVar "tops") (PVar "decls")) (EBlock (DoLet false true (PVar "addClause") (ELam ((PVar "graph")) (ELam ((PTuple (PVar "n") (PVar "refs"))) (EBlock (DoLet false false (PVar "calls") (EApp (EApp (EVar "filterList") (ELam ((PVar "r")) (EApp (EApp (EVar "omHasKey") (EVar "r")) (EVar "tops")))) (EVar "refs"))) (DoExpr (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (EBinOp "++" (EVar "calls") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "n")) (EVar "graph"))))) (EVar "graph"))))))) (DoExpr (EApp (EApp (EApp (EMethodRef "fold") (EVar "addClause")) (EVar "omEmpty")) (EApp (EApp (EVar "concatMapCP") (EVar "clauseBodies")) (EVar "decls"))))))
(DTypeSig true "fnEffectsTable" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme"))) (TyCon "EffectTable")))
(DFunDef false "fnEffectsTable" ((PVar "schemes")) (EApp (EApp (EVar "omFromPairs") (EApp (EVar "reverseL") (EApp (EVar "effectfulPairs") (EVar "schemes")))) (EVar "omEmpty")))
(DTypeSig false "effectfulPairs" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Atom"))))))
(DFunDef false "effectfulPairs" ((PList)) (EListLit))
(DFunDef false "effectfulPairs" ((PCons (PTuple (PVar "name") (PVar "sch")) (PVar "rest"))) (EMatch (EApp (EVar "callPerformed") (EVar "sch")) (arm (PList) () (EApp (EVar "effectfulPairs") (EVar "rest"))) (arm (PVar "effs") () (EBinOp "::" (ETuple (EVar "name") (EVar "effs")) (EApp (EVar "effectfulPairs") (EVar "rest"))))))
(DTypeSig false "callPerformed" (TyFun (TyCon "Scheme") (TyApp (TyCon "List") (TyCon "Atom"))))
(DFunDef false "callPerformed" ((PCon "Forall" PWild PWild PWild PWild (PVar "force") (PVar "mono"))) (EApp (EApp (EVar "atomsUnion") (EApp (EVar "effrowLabels") (EVar "force"))) (EApp (EVar "resultSpineRows") (EVar "mono"))))
(DTypeSig false "resultSpineRows" (TyFun (TyCon "Mono") (TyApp (TyCon "List") (TyCon "Atom"))))
(DFunDef false "resultSpineRows" ((PVar "m")) (EMatch (EApp (EVar "normalize") (EVar "m")) (arm (PCon "TFun" PWild (PVar "row") (PVar "res")) () (EApp (EApp (EVar "atomsUnion") (EApp (EVar "effrowLabels") (EVar "row"))) (EApp (EVar "resultSpineRows") (EVar "res")))) (arm (PCon "TEff" (PVar "row")) () (EApp (EVar "effrowLabels") (EVar "row"))) (arm (POr (PCon "TVar" PWild) (PCon "TCon" PWild PWild) (PCon "TRigid" PWild) (PCon "TApp" PWild PWild) (PCon "TQual" PWild PWild) (PCon "TAuth" PWild)) () (EListLit))))
(DTypeSig true "ofLabel" (TyFun (TyCon "FrozenAtom") (TyFun (TyCon "Atom") (TyCon "Bool"))))
(DFunDef false "ofLabel" ((PVar "culprit") (PVar "atom")) (EBinOp "==" (EApp (EVar "qualifiedKey") (EVar "atom")) (EApp (EVar "frozenKey") (EVar "culprit"))))
(DTypeSig false "frozenKey" (TyFun (TyCon "FrozenAtom") (TyCon "String")))
(DFunDef false "frozenKey" ((PVar "atom")) (EMatch (EFieldAccess (EVar "atom") "origin") (arm (PCon "OriginModule" PWild) () (EBinOp "++" (EBinOp "++" (ELit (LString "\"")) (EApp (EVar "$core.display") (EApp (EVar "qualifiedLabel") (EVar "atom")))) (ELit (LString "\"")))) (arm PWild () (EFieldAccess (EVar "atom") "label"))))
(DTypeSig true "refusedLike" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param"))) (TyFun (TyFun (TyCon "FrozenAtom") (TyApp (TyCon "List") (TyCon "EffParamTy"))) (TyFun (TyCon "FrozenAtom") (TyFun (TyCon "Atom") (TyCon "Bool"))))))
(DFunDef false "refusedLike" ((PVar "domains") (PVar "granted") (PVar "culprit") (PVar "atom")) (EBlock (DoLet false false (PVar "admitted") (EMatch (EApp (EApp (EVar "freezeAtoms") (EVar "domains")) (EListLit (EVar "atom"))) (arm (PList (PVar "frozen")) () (EMatch (EApp (EApp (EApp (EVar "permitAmong") (EVar "domains")) (EVar "frozen")) (EApp (EVar "granted") (EVar "frozen"))) (arm (PCon "Permitted") () (EVar "True")) (arm PWild () (EVar "False")))) (arm PWild () (EVar "False")))) (DoExpr (EBinOp "&&" (EApp (EApp (EVar "ofLabel") (EVar "culprit")) (EVar "atom")) (EApp (EVar "not") (EVar "admitted"))))))
(DTypeSig true "viaChain" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "CallGraph") (TyFun (TyCon "EffectTable") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyFun (TyCon "Atom") (TyCon "Bool"))) (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "viaChain" ((PVar "primitives") (PVar "callGraph") (PVar "effTable") (PVar "start") (PVar "wanted")) (ELetGroup ((lgb "calleesOf" (clause ((PVar "fn")) (EApp (EVar "sortUniqS") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "fn")) (EVar "callGraph")))))) (lgb "visit" (clause ((PVar "fn") (PVar "seen")) (EBlock (DoLet false false (PTuple (PVar "prims") (PVar "own")) (EApp (EApp (EVar "partition") (ELam ((PVar "name")) (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "primitives")))) (EApp (EVar "calleesOf") (EVar "fn")))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "byWitness") (EVar "effTable")) (EVar "wanted")) (EVar "own")) (arm (PList) () (ETuple (EApp (EVar "Some") (EListLit (EVar "fn"))) (EVar "seen"))) (arm (PVar "callees") () (EBlock (DoLet false false (PTuple (PVar "route") (PVar "after")) (EApp (EApp (EVar "firstRoute") (EVar "callees")) (EVar "seen"))) (DoExpr (EIf (EBinOp "&&" (EApp (EVar "isNone") (EVar "route")) (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EApp (EApp (EApp (EVar "byWitness") (EVar "effTable")) (EVar "wanted")) (EVar "prims"))))) (ETuple (EApp (EVar "Some") (EListLit (EVar "fn"))) (EVar "after")) (ETuple (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "::" (EVar "fn") (EVar "$sec$s")))) (EVar "route")) (EVar "after"))))))))))) (lgb "firstRoute" (clause ((PList) (PVar "seen")) (ETuple (EVar "None") (EVar "seen"))) (clause ((PCons (PVar "name") (PVar "rest")) (PVar "seen")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "seen")) (EApp (EApp (EVar "firstRoute") (EVar "rest")) (EVar "seen")) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "visit") (EVar "name")) (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (ELit LUnit)) (EVar "seen"))) (arm (PTuple (PCon "Some" (PVar "route")) (PVar "after")) () (ETuple (EApp (EVar "Some") (EVar "route")) (EVar "after"))) (arm (PTuple (PCon "None") (PVar "after")) () (EApp (EApp (EVar "firstRoute") (EVar "rest")) (EVar "after")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))) (lgb "unexplained" (clause ((PVar "fn") (PVar "seen")) (EMatch (EApp (EApp (EDictApp "find") (ELam ((PVar "name")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "seen"))))) (EApp (EApp (EApp (EVar "byWitness") (EVar "effTable")) (EVar "wanted")) (EApp (EVar "calleesOf") (EVar "fn")))) (arm (PCon "Some" (PVar "name")) () (EBinOp "::" (EVar "fn") (EApp (EApp (EVar "unexplained") (EVar "name")) (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (ELit LUnit)) (EVar "seen"))))) (arm (PCon "None") () (EListLit (EVar "fn"))))))) (EMatch (EApp (EApp (EVar "visit") (EVar "start")) (EApp (EApp (EApp (EVar "omInsert") (EVar "start")) (ELit LUnit)) (EVar "omEmpty"))) (arm (PTuple (PCon "Some" (PVar "route")) PWild) () (EVar "route")) (arm (PTuple (PCon "None") PWild) () (EApp (EApp (EVar "unexplained") (EVar "start")) (EApp (EApp (EApp (EVar "omInsert") (EVar "start")) (ELit LUnit)) (EVar "omEmpty")))))))
(DTypeSig false "byWitness" (TyFun (TyCon "EffectTable") (TyFun (TyApp (TyCon "List") (TyFun (TyCon "Atom") (TyCon "Bool"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "byWitness" ((PVar "effTable") (PVar "wanted") (PVar "names")) (EBlock (DoLet false true (PVar "settled") (ELam ((PVar "atom")) (EApp (EMethodRef "isEmpty") (EApp (EVar "authVars") (EApp (EVar "atomAuth") (EVar "atom")))))) (DoLet false true (PVar "rank") (ELam ((PVar "name")) (EBlock (DoLet false false (PVar "atoms") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "effTable")))) (DoLet false false (PVar "performed") (EApp (EApp (EMethodRef "map") (ELam ((PVar "accepts")) (EApp (EApp (EDictApp "any") (EVar "accepts")) (EVar "atoms")))) (EVar "wanted"))) (DoLet false false (PVar "fixed") (EApp (EApp (EMethodRef "map") (ELam ((PVar "accepts")) (EApp (EApp (EDictApp "any") (EVar "accepts")) (EApp (EApp (EVar "filterList") (EVar "settled")) (EVar "atoms"))))) (EVar "wanted"))) (DoExpr (ETuple (EApp (EVar "count") (EVar "performed")) (EApp (EVar "count") (EVar "fixed")) (EBinOp "-" (ELit (LInt 0)) (EApp (EVar "leadingFalse") (EVar "performed")))))))) (DoLet false false (PVar "ranked") (EApp (EApp (EMethodRef "map") (ELam ((PVar "name")) (ETuple (EApp (EVar "rank") (EVar "name")) (EVar "name")))) (EVar "names"))) (DoLet false false (PVar "performing") (EApp (EApp (EVar "filterList") (ELam ((PVar "entry")) (EBinOp ">" (EApp (EVar "fst3") (EApp (EVar "fst") (EVar "entry"))) (ELit (LInt 0))))) (EVar "ranked"))) (DoExpr (EApp (EApp (EMethodRef "map") (EVar "snd")) (EApp (EApp (EVar "sortBy") (ELam ((PVar "a") (PVar "b")) (EApp (EApp (EMethodRef "compare") (EApp (EVar "fst") (EVar "b"))) (EApp (EVar "fst") (EVar "a"))))) (EVar "performing"))))))
(DTypeSig false "count" (TyFun (TyApp (TyCon "List") (TyCon "Bool")) (TyCon "Int")))
(DFunDef false "count" ((PVar "flags")) (EApp (EVar "listLen") (EApp (EApp (EVar "filterList") (EVar "identity")) (EVar "flags"))))
(DTypeSig false "leadingFalse" (TyFun (TyApp (TyCon "List") (TyCon "Bool")) (TyCon "Int")))
(DFunDef false "leadingFalse" ((PCons (PCon "False") (PVar "rest"))) (EBinOp "+" (ELit (LInt 1)) (EApp (EVar "leadingFalse") (EVar "rest"))))
(DFunDef false "leadingFalse" (PWild) (ELit (LInt 0)))
(DTypeSig false "fst3" (TyFun (TyTuple (TyVar "a") (TyVar "b") (TyVar "c")) (TyVar "a")))
(DFunDef false "fst3" ((PTuple (PVar "a") PWild PWild)) (EVar "a"))
