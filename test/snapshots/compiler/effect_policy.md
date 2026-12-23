# META
source_lines=274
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
import list.{findMap}
import support.util.{sortUniqS, joinWith, reverseL, filterList, contains}
import support.ordmap.{
  OrdMap, omEmpty, omFromPairs, omFromNames, omLookup, omHasKey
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
-- name → callees restricted to top-level names.  Keyed; on a repeated name the
-- first binding wins, as a first-match scan would.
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
collectEVars (ELit _ | ESection _ | EStringInterp _ | EGuards _ | EMapLit _ _ | ESetLit _ _ | EAsPat _ _ | EOrPat _ | EVarAt _ _ | ERef _ _ | EMethodAt _ _ _ | EDictAt _ _ _ | EDoOrigin _ _ | ENumLit _ _ _ | EWideLit _ _ _ _) =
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
collectStmt (DoFieldAssign _ _ e) = collectEVars e

concatMapCP : (a -> List b) -> List a -> List b
concatMapCP _ [] = []
concatMapCP f (x :: xs) = f x ++ concatMapCP f xs

-- The names a declaration puts at the top level: a function, an extern, or an
-- interface's methods.
topNames : Decl -> List String
topNames (DFunDef _ n _ _ _ _) = [n]
topNames (DExtern (ExternDecl { edName = n, ... })) = [n]
topNames (DInterface { methods, ... }) =
  map ((IfaceMethod n _ _ _) => n) methods
topNames (DAttrib _ d) = topNames d
topNames _ = []

-- (name, body-EVars) for each top-level DFunDef (externs have no body).
fnBody : Decl -> Option (String, List String)
fnBody (DFunDef _ n _ body _ _) = Some (n, collectEVars body)
fnBody (DAttrib _ d) = fnBody d
fnBody _ = None

export
buildCallGraph : List Decl -> CallGraph
buildCallGraph decls =
  let tops = omFromNames (flatMap topNames decls) omEmpty
  let bodies = collectOpts (map fnBody decls)
  omFromPairs (reverseL (map (restrictBody tops) bodies)) omEmpty

restrictBody : OrdMap Unit -> (String, List String) -> (String, List String)
restrictBody tops (n, refs) = (n, filterList (r => omHasKey r tops) refs)

collectOpts : List (Option a) -> List a
collectOpts [] = []
collectOpts (None :: rest) = collectOpts rest
collectOpts ((Some x) :: rest) = x :: collectOpts rest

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
-- atom of that label which [granted] does not admit.  One whose authority is
-- settled comes first, since one that still names a parameter may be admitted
-- at the call.
export
refusedLike : List (String, Param) ->
  (FrozenAtom -> List EffParamTy) ->
  FrozenAtom ->
  List (Atom -> Bool)
refusedLike domains granted culprit =
  let admitted atom = match freezeAtoms domains [atom]
    [frozen] => match permitAmong domains frozen (granted frozen)
      Permitted => True
      _ => False
    _ => False
  let refused atom = ofLabel culprit atom && not (admitted atom)
  [atom => isEmpty (authVars (atomAuth atom)) && refused atom, refused]

-- ── the via-chain ───────────────────────────────────────────────────────────
-- From `start`, repeatedly hop to a callee that performs an atom the first of
-- `wanted` to match any callee accepts, the lexicographically-smallest of them,
-- stopping at a leaf or a revisit.  Called only to explain a refusal.
export
viaChain : CallGraph ->
  EffectTable ->
  String ->
  List (Atom -> Bool) ->
  List String
viaChain callGraph effTable start wanted = go start [start]
  where
    go fn visited =
      let callees = match omLookup fn callGraph
        None => []
        Some s => s
      match findMap (firstPerforming effTable (sortUniqS callees)) wanted
        None => [fn]
        Some c =>
          -- Bound: runs only while rendering a refusal's via-chain, and `visited` is one call-graph path that ends at the first revisit.
          -- lint-disable-next-line rule-list-as-set
          if contains c visited then [fn, c] else fn :: go c (c :: visited)

firstPerforming : EffectTable -> List String -> (Atom -> Bool) -> Option String
firstPerforming effTable names accepts =
  find (name => any accepts (optionOr [] (omLookup name effTable))) names
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "EffParamTy" true) (mem "TyConOrigin" true) (mem "Decl" true) (mem "ExternDecl" true) (mem "Expr" true) (mem "Arm" true) (mem "Guard" true) (mem "DoStmt" true) (mem "LetBind" true) (mem "FunClause" true) (mem "FieldAssign" true) (mem "IfaceMethod" true))))
(DUse false (UseGroup ("types" "effect_authority") ((mem "authVars" false) (mem "authvarDefaultName" false))))
(DUse false (UseGroup ("types" "effect_rows") ((mem "effLabelOrigin" false) (mem "atomLabelOf" false) (mem "atomLabel" false) (mem "atomAuth" false) (mem "atomsUnion" false) (mem "Atom" true) (mem "effrowLabels" false))))
(DUse false (UseGroup ("types" "repr") ((mem "Scheme" true) (mem "Mono" true) (mem "normalize" false))))
(DUse false (UseGroup ("types" "effect_domain") ((mem "Param" false))))
(DUse false (UseGroup ("types" "capability_manifest") ((mem "EntryKey" true) (mem "ManifestRequest" true) (mem "InvocationProtocol" true) (mem "CapabilityManifest" true) (mem "FrozenAtom" true))))
(DUse false (UseGroup ("types" "manifest_publish") ((mem "freezeAtoms" false))))
(DUse false (UseGroup ("types" "capability_policy") ((mem "manifestAllowed" false) (mem "permitAmong" false) (mem "permitFrozen" false) (mem "qualifiedLabel" false))))
(DUse true (UseGroup ("types" "capability_policy") ((mem "PolicyVerdict" true) (mem "Permit" true) (mem "allOk" false))))
(DUse false (UseGroup ("list") ((mem "findMap" false))))
(DUse false (UseGroup ("support" "util") ((mem "sortUniqS" false) (mem "joinWith" false) (mem "reverseL" false) (mem "filterList" false) (mem "contains" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromPairs" false) (mem "omFromNames" false) (mem "omLookup" false) (mem "omHasKey" false))))
(DTypeSig true "policyRefusals" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param"))) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "EffParamTy"))) (TyCon "PolicyVerdict")))))
(DFunDef false "policyRefusals" ((PVar "domains") (PVar "atoms") (PVar "policy")) (EApp (EApp (EApp (EVar "manifestAllowed") (EVar "domains")) (ERecordCreate "CapabilityManifest" ((fa "request" (ERecordCreate "ManifestRequest" ((fa "entry" (ERecordCreate "EntryKey" ((fa "moduleId" (ELit (LString ""))) (fa "binding" (ELit (LString "legacy")))))) (fa "protocol" (EVar "HostInvocation"))))) (fa "atoms" (EApp (EApp (EVar "freezeAtoms") (EVar "domains")) (EVar "atoms")))))) (EVar "policy")))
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
(DFunDef false "collectEVars" ((POr (PCon "ELit" PWild) (PCon "ESection" PWild) (PCon "EStringInterp" PWild) (PCon "EGuards" PWild) (PCon "EMapLit" PWild PWild) (PCon "ESetLit" PWild PWild) (PCon "EAsPat" PWild PWild) (PCon "EOrPat" PWild) (PCon "EVarAt" PWild PWild) (PCon "ERef" PWild PWild) (PCon "EMethodAt" PWild PWild PWild) (PCon "EDictAt" PWild PWild PWild) (PCon "EDoOrigin" PWild PWild) (PCon "ENumLit" PWild PWild PWild) (PCon "EWideLit" PWild PWild PWild PWild))) (EListLit))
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
(DFunDef false "collectStmt" ((PCon "DoFieldAssign" PWild PWild (PVar "e"))) (EApp (EVar "collectEVars") (EVar "e")))
(DTypeSig false "concatMapCP" (TyFun (TyFun (TyVar "a") (TyApp (TyCon "List") (TyVar "b"))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "b")))))
(DFunDef false "concatMapCP" (PWild (PList)) (EListLit))
(DFunDef false "concatMapCP" ((PVar "f") (PCons (PVar "x") (PVar "xs"))) (EBinOp "++" (EApp (EVar "f") (EVar "x")) (EApp (EApp (EVar "concatMapCP") (EVar "f")) (EVar "xs"))))
(DTypeSig false "topNames" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "topNames" ((PCon "DFunDef" PWild (PVar "n") PWild PWild PWild PWild)) (EListLit (EVar "n")))
(DFunDef false "topNames" ((PCon "DExtern" (PRec "ExternDecl" ((rf "edName" (PVar "n"))) true))) (EListLit (EVar "n")))
(DFunDef false "topNames" ((PRec "DInterface" ((rf "methods" None)) true)) (EApp (EApp (EVar "map") (ELam ((PCon "IfaceMethod" (PVar "n") PWild PWild PWild)) (EVar "n"))) (EVar "methods")))
(DFunDef false "topNames" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "topNames") (EVar "d")))
(DFunDef false "topNames" (PWild) (EListLit))
(DTypeSig false "fnBody" (TyFun (TyCon "Decl") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "fnBody" ((PCon "DFunDef" PWild (PVar "n") PWild (PVar "body") PWild PWild)) (EApp (EVar "Some") (ETuple (EVar "n") (EApp (EVar "collectEVars") (EVar "body")))))
(DFunDef false "fnBody" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "fnBody") (EVar "d")))
(DFunDef false "fnBody" (PWild) (EVar "None"))
(DTypeSig true "buildCallGraph" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "CallGraph")))
(DFunDef false "buildCallGraph" ((PVar "decls")) (EBlock (DoLet false false (PVar "tops") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "flatMap") (EVar "topNames")) (EVar "decls"))) (EVar "omEmpty"))) (DoLet false false (PVar "bodies") (EApp (EVar "collectOpts") (EApp (EApp (EVar "map") (EVar "fnBody")) (EVar "decls")))) (DoExpr (EApp (EApp (EVar "omFromPairs") (EApp (EVar "reverseL") (EApp (EApp (EVar "map") (EApp (EVar "restrictBody") (EVar "tops"))) (EVar "bodies")))) (EVar "omEmpty")))))
(DTypeSig false "restrictBody" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))) (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "restrictBody" ((PVar "tops") (PTuple (PVar "n") (PVar "refs"))) (ETuple (EVar "n") (EApp (EApp (EVar "filterList") (ELam ((PVar "r")) (EApp (EApp (EVar "omHasKey") (EVar "r")) (EVar "tops")))) (EVar "refs"))))
(DTypeSig false "collectOpts" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyVar "a"))) (TyApp (TyCon "List") (TyVar "a"))))
(DFunDef false "collectOpts" ((PList)) (EListLit))
(DFunDef false "collectOpts" ((PCons (PCon "None") (PVar "rest"))) (EApp (EVar "collectOpts") (EVar "rest")))
(DFunDef false "collectOpts" ((PCons (PCon "Some" (PVar "x")) (PVar "rest"))) (EBinOp "::" (EVar "x") (EApp (EVar "collectOpts") (EVar "rest"))))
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
(DTypeSig true "refusedLike" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param"))) (TyFun (TyFun (TyCon "FrozenAtom") (TyApp (TyCon "List") (TyCon "EffParamTy"))) (TyFun (TyCon "FrozenAtom") (TyApp (TyCon "List") (TyFun (TyCon "Atom") (TyCon "Bool")))))))
(DFunDef false "refusedLike" ((PVar "domains") (PVar "granted") (PVar "culprit")) (EBlock (DoLet false true (PVar "admitted") (ELam ((PVar "atom")) (EMatch (EApp (EApp (EVar "freezeAtoms") (EVar "domains")) (EListLit (EVar "atom"))) (arm (PList (PVar "frozen")) () (EMatch (EApp (EApp (EApp (EVar "permitAmong") (EVar "domains")) (EVar "frozen")) (EApp (EVar "granted") (EVar "frozen"))) (arm (PCon "Permitted") () (EVar "True")) (arm PWild () (EVar "False")))) (arm PWild () (EVar "False"))))) (DoLet false true (PVar "refused") (ELam ((PVar "atom")) (EBinOp "&&" (EApp (EApp (EVar "ofLabel") (EVar "culprit")) (EVar "atom")) (EApp (EVar "not") (EApp (EVar "admitted") (EVar "atom")))))) (DoExpr (EListLit (ELam ((PVar "atom")) (EBinOp "&&" (EApp (EVar "isEmpty") (EApp (EVar "authVars") (EApp (EVar "atomAuth") (EVar "atom")))) (EApp (EVar "refused") (EVar "atom")))) (EVar "refused")))))
(DTypeSig true "viaChain" (TyFun (TyCon "CallGraph") (TyFun (TyCon "EffectTable") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyFun (TyCon "Atom") (TyCon "Bool"))) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "viaChain" ((PVar "callGraph") (PVar "effTable") (PVar "start") (PVar "wanted")) (ELetGroup ((lgb "go" (clause ((PVar "fn") (PVar "visited")) (EBlock (DoLet false false (PVar "callees") (EMatch (EApp (EApp (EVar "omLookup") (EVar "fn")) (EVar "callGraph")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "s")) () (EVar "s")))) (DoExpr (EMatch (EApp (EApp (EVar "findMap") (EApp (EApp (EVar "firstPerforming") (EVar "effTable")) (EApp (EVar "sortUniqS") (EVar "callees")))) (EVar "wanted")) (arm (PCon "None") () (EListLit (EVar "fn"))) (arm (PCon "Some" (PVar "c")) () (EIf (EApp (EApp (EVar "contains") (EVar "c")) (EVar "visited")) (EListLit (EVar "fn") (EVar "c")) (EBinOp "::" (EVar "fn") (EApp (EApp (EVar "go") (EVar "c")) (EBinOp "::" (EVar "c") (EVar "visited")))))))))))) (EApp (EApp (EVar "go") (EVar "start")) (EListLit (EVar "start")))))
(DTypeSig false "firstPerforming" (TyFun (TyCon "EffectTable") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyFun (TyCon "Atom") (TyCon "Bool")) (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "firstPerforming" ((PVar "effTable") (PVar "names") (PVar "accepts")) (EApp (EApp (EVar "find") (ELam ((PVar "name")) (EApp (EApp (EVar "any") (EVar "accepts")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "effTable")))))) (EVar "names")))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "EffParamTy" true) (mem "TyConOrigin" true) (mem "Decl" true) (mem "ExternDecl" true) (mem "Expr" true) (mem "Arm" true) (mem "Guard" true) (mem "DoStmt" true) (mem "LetBind" true) (mem "FunClause" true) (mem "FieldAssign" true) (mem "IfaceMethod" true))))
(DUse false (UseGroup ("types" "effect_authority") ((mem "authVars" false) (mem "authvarDefaultName" false))))
(DUse false (UseGroup ("types" "effect_rows") ((mem "effLabelOrigin" false) (mem "atomLabelOf" false) (mem "atomLabel" false) (mem "atomAuth" false) (mem "atomsUnion" false) (mem "Atom" true) (mem "effrowLabels" false))))
(DUse false (UseGroup ("types" "repr") ((mem "Scheme" true) (mem "Mono" true) (mem "normalize" false))))
(DUse false (UseGroup ("types" "effect_domain") ((mem "Param" false))))
(DUse false (UseGroup ("types" "capability_manifest") ((mem "EntryKey" true) (mem "ManifestRequest" true) (mem "InvocationProtocol" true) (mem "CapabilityManifest" true) (mem "FrozenAtom" true))))
(DUse false (UseGroup ("types" "manifest_publish") ((mem "freezeAtoms" false))))
(DUse false (UseGroup ("types" "capability_policy") ((mem "manifestAllowed" false) (mem "permitAmong" false) (mem "permitFrozen" false) (mem "qualifiedLabel" false))))
(DUse true (UseGroup ("types" "capability_policy") ((mem "PolicyVerdict" true) (mem "Permit" true) (mem "allOk" false))))
(DUse false (UseGroup ("list") ((mem "findMap" false))))
(DUse false (UseGroup ("support" "util") ((mem "sortUniqS" false) (mem "joinWith" false) (mem "reverseL" false) (mem "filterList" false) (mem "contains" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromPairs" false) (mem "omFromNames" false) (mem "omLookup" false) (mem "omHasKey" false))))
(DTypeSig true "policyRefusals" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param"))) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "EffParamTy"))) (TyCon "PolicyVerdict")))))
(DFunDef false "policyRefusals" ((PVar "domains") (PVar "atoms") (PVar "policy")) (EApp (EApp (EApp (EVar "manifestAllowed") (EVar "domains")) (ERecordCreate "CapabilityManifest" ((fa "request" (ERecordCreate "ManifestRequest" ((fa "entry" (ERecordCreate "EntryKey" ((fa "moduleId" (ELit (LString ""))) (fa "binding" (ELit (LString "legacy")))))) (fa "protocol" (EVar "HostInvocation"))))) (fa "atoms" (EApp (EApp (EVar "freezeAtoms") (EVar "domains")) (EVar "atoms")))))) (EVar "policy")))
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
(DFunDef false "collectEVars" ((POr (PCon "ELit" PWild) (PCon "ESection" PWild) (PCon "EStringInterp" PWild) (PCon "EGuards" PWild) (PCon "EMapLit" PWild PWild) (PCon "ESetLit" PWild PWild) (PCon "EAsPat" PWild PWild) (PCon "EOrPat" PWild) (PCon "EVarAt" PWild PWild) (PCon "ERef" PWild PWild) (PCon "EMethodAt" PWild PWild PWild) (PCon "EDictAt" PWild PWild PWild) (PCon "EDoOrigin" PWild PWild) (PCon "ENumLit" PWild PWild PWild) (PCon "EWideLit" PWild PWild PWild PWild))) (EListLit))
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
(DFunDef false "collectStmt" ((PCon "DoFieldAssign" PWild PWild (PVar "e"))) (EApp (EVar "collectEVars") (EVar "e")))
(DTypeSig false "concatMapCP" (TyFun (TyFun (TyVar "a") (TyApp (TyCon "List") (TyVar "b"))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "b")))))
(DFunDef false "concatMapCP" (PWild (PList)) (EListLit))
(DFunDef false "concatMapCP" ((PVar "f") (PCons (PVar "x") (PVar "xs"))) (EBinOp "++" (EApp (EVar "f") (EVar "x")) (EApp (EApp (EVar "concatMapCP") (EVar "f")) (EVar "xs"))))
(DTypeSig false "topNames" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "topNames" ((PCon "DFunDef" PWild (PVar "n") PWild PWild PWild PWild)) (EListLit (EVar "n")))
(DFunDef false "topNames" ((PCon "DExtern" (PRec "ExternDecl" ((rf "edName" (PVar "n"))) true))) (EListLit (EVar "n")))
(DFunDef false "topNames" ((PRec "DInterface" ((rf "methods" None)) true)) (EApp (EApp (EMethodRef "map") (ELam ((PCon "IfaceMethod" (PVar "n") PWild PWild PWild)) (EVar "n"))) (EVar "methods")))
(DFunDef false "topNames" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "topNames") (EVar "d")))
(DFunDef false "topNames" (PWild) (EListLit))
(DTypeSig false "fnBody" (TyFun (TyCon "Decl") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "fnBody" ((PCon "DFunDef" PWild (PVar "n") PWild (PVar "body") PWild PWild)) (EApp (EVar "Some") (ETuple (EVar "n") (EApp (EVar "collectEVars") (EVar "body")))))
(DFunDef false "fnBody" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "fnBody") (EVar "d")))
(DFunDef false "fnBody" (PWild) (EVar "None"))
(DTypeSig true "buildCallGraph" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "CallGraph")))
(DFunDef false "buildCallGraph" ((PVar "decls")) (EBlock (DoLet false false (PVar "tops") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EDictApp "flatMap") (EVar "topNames")) (EVar "decls"))) (EVar "omEmpty"))) (DoLet false false (PVar "bodies") (EApp (EVar "collectOpts") (EApp (EApp (EMethodRef "map") (EVar "fnBody")) (EVar "decls")))) (DoExpr (EApp (EApp (EVar "omFromPairs") (EApp (EVar "reverseL") (EApp (EApp (EMethodRef "map") (EApp (EVar "restrictBody") (EVar "tops"))) (EVar "bodies")))) (EVar "omEmpty")))))
(DTypeSig false "restrictBody" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))) (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "restrictBody" ((PVar "tops") (PTuple (PVar "n") (PVar "refs"))) (ETuple (EVar "n") (EApp (EApp (EVar "filterList") (ELam ((PVar "r")) (EApp (EApp (EVar "omHasKey") (EVar "r")) (EVar "tops")))) (EVar "refs"))))
(DTypeSig false "collectOpts" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyVar "a"))) (TyApp (TyCon "List") (TyVar "a"))))
(DFunDef false "collectOpts" ((PList)) (EListLit))
(DFunDef false "collectOpts" ((PCons (PCon "None") (PVar "rest"))) (EApp (EVar "collectOpts") (EVar "rest")))
(DFunDef false "collectOpts" ((PCons (PCon "Some" (PVar "x")) (PVar "rest"))) (EBinOp "::" (EVar "x") (EApp (EVar "collectOpts") (EVar "rest"))))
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
(DTypeSig true "refusedLike" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param"))) (TyFun (TyFun (TyCon "FrozenAtom") (TyApp (TyCon "List") (TyCon "EffParamTy"))) (TyFun (TyCon "FrozenAtom") (TyApp (TyCon "List") (TyFun (TyCon "Atom") (TyCon "Bool")))))))
(DFunDef false "refusedLike" ((PVar "domains") (PVar "granted") (PVar "culprit")) (EBlock (DoLet false true (PVar "admitted") (ELam ((PVar "atom")) (EMatch (EApp (EApp (EVar "freezeAtoms") (EVar "domains")) (EListLit (EVar "atom"))) (arm (PList (PVar "frozen")) () (EMatch (EApp (EApp (EApp (EVar "permitAmong") (EVar "domains")) (EVar "frozen")) (EApp (EVar "granted") (EVar "frozen"))) (arm (PCon "Permitted") () (EVar "True")) (arm PWild () (EVar "False")))) (arm PWild () (EVar "False"))))) (DoLet false true (PVar "refused") (ELam ((PVar "atom")) (EBinOp "&&" (EApp (EApp (EVar "ofLabel") (EVar "culprit")) (EVar "atom")) (EApp (EVar "not") (EApp (EVar "admitted") (EVar "atom")))))) (DoExpr (EListLit (ELam ((PVar "atom")) (EBinOp "&&" (EApp (EMethodRef "isEmpty") (EApp (EVar "authVars") (EApp (EVar "atomAuth") (EVar "atom")))) (EApp (EVar "refused") (EVar "atom")))) (EVar "refused")))))
(DTypeSig true "viaChain" (TyFun (TyCon "CallGraph") (TyFun (TyCon "EffectTable") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyFun (TyCon "Atom") (TyCon "Bool"))) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "viaChain" ((PVar "callGraph") (PVar "effTable") (PVar "start") (PVar "wanted")) (ELetGroup ((lgb "go" (clause ((PVar "fn") (PVar "visited")) (EBlock (DoLet false false (PVar "callees") (EMatch (EApp (EApp (EVar "omLookup") (EVar "fn")) (EVar "callGraph")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "s")) () (EVar "s")))) (DoExpr (EMatch (EApp (EApp (EVar "findMap") (EApp (EApp (EVar "firstPerforming") (EVar "effTable")) (EApp (EVar "sortUniqS") (EVar "callees")))) (EVar "wanted")) (arm (PCon "None") () (EListLit (EVar "fn"))) (arm (PCon "Some" (PVar "c")) () (EIf (EApp (EApp (EVar "contains") (EVar "c")) (EVar "visited")) (EListLit (EVar "fn") (EVar "c")) (EBinOp "::" (EVar "fn") (EApp (EApp (EVar "go") (EVar "c")) (EBinOp "::" (EVar "c") (EVar "visited")))))))))))) (EApp (EApp (EVar "go") (EVar "start")) (EListLit (EVar "start")))))
(DTypeSig false "firstPerforming" (TyFun (TyCon "EffectTable") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyFun (TyCon "Atom") (TyCon "Bool")) (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "firstPerforming" ((PVar "effTable") (PVar "names") (PVar "accepts")) (EApp (EApp (EDictApp "find") (ELam ((PVar "name")) (EApp (EApp (EDictApp "any") (EVar "accepts")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "effTable")))))) (EVar "names")))
