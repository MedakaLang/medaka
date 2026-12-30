# META
source_lines=314
stages=DESUGAR,MARK
# SOURCE
-- compiler/ir/record_fields.mdk - record nodes in declared field order: a record
-- pattern as a constructor pattern, and the fields of a literal, an update and an
-- access at their ordinals.

import ir.match_decision.{treeFailSite}
import frontend.ast.{
  unplaced, noBinderId, Loc(..), Pat(..), RecPatField(..), Addr(..)
}
import ir.core_walk.{
  mapBindClauses, mapChildren, mapField, mapImplClause, mapProgram, mapStmt
}
import ir.core_ir.{
  CExpr(..), CArm(..), CGuard(..), CStmt(..), CField(..), CClause(..),
  CProgram(..)
}
import list.{sortBy, isSortedBy}
import support.ordmap.{OrdMap, omEmpty, omInsert, omLookup, omFromPairs}
import support.util.{contains, listLen, allList, anyList, reverseL}
import ir.match_tree.{decisionOver}

-- the single pattern rewrite: a record pattern becomes a positional constructor
-- pattern over the type's declared field order; recurse into EVERY nested form.
rewritePat : RecOrders -> Pat -> Pat
rewritePat fo (PRec name org recFields _) = match recLabelsOf fo name
  Some labels => PCon name org (map (recPatForLabel fo recFields) labels)
  None => PRec name org (map (rewriteRecPatField fo) recFields) False
-- no declared order found (e.g. an anonymous record with no `data`): leave the
-- PRec untouched — the emitter's existing gap-path reports it, no silent miscompile.

rewritePat fo (PCon c org args) = PCon c org (map (rewritePat fo) args)
rewritePat fo (PCons h t) = PCons (rewritePat fo h) (rewritePat fo t)
rewritePat fo (PTuple ps) = PTuple (map (rewritePat fo) ps)
rewritePat fo (PList ps) = PList (map (rewritePat fo) ps)
rewritePat fo (PLoc _ p) = rewritePat fo p
rewritePat fo (PAs x l bid p) = PAs x l bid (rewritePat fo p)
rewritePat _ (p@(PVar _ _ _ | PWild | PLit _ | POr _ | PRng _ _ _ | PAnn _ _)) =
  p

-- the sub-pattern bound to declared field `label`: the named field's sub-pattern
-- (recursively rewritten), `PVar label` for a pun, or `PWild` when the field is
-- not named in the pattern (open `..` / subset).
recPatForLabel : RecOrders -> List RecPatField -> String -> Pat
recPatForLabel fo recFields label = match findRecField label recFields
  Some (RecPatField _ fl _ (Some sub)) => rewritePat fo sub
  Some (RecPatField _ fl bid None) => PVar label fl bid
  None => PWild

findRecField : String -> List RecPatField -> Option RecPatField
findRecField _ [] = None
findRecField label ((RecPatField l fl bid sub) :: rest)
  | l == label = Some (RecPatField l fl bid sub)
  | otherwise = findRecField label rest

rewriteRecPatField : RecOrders -> RecPatField -> RecPatField
rewriteRecPatField fo (RecPatField l fl bid (Some sub)) =
  RecPatField l fl bid (Some (rewritePat fo sub))
rewriteRecPatField _ (RecPatField l fl bid None) = RecPatField l fl bid None

-- ── apply the rewrite to every pattern position the lowered Core IR carries ───
-- Walks the whole program (groups + impls), rewriting every pattern and — for a
-- CDecision — RECOMPILING its decision tree from the rewritten arms (the tree was
-- built from the original PRec arms, which canonPat wildcarded; the rewritten PCon
-- arms compile to a proper constructor switch with no needs-guard fall-through).
export
rewriteProgramRecPats : List (String, List String) -> CProgram -> CProgram
rewriteProgramRecPats orders prog =
  let fo = recOrdersOf orders
  mapProgram
    (mapBindClauses (rewriteClauseRP fo))
    (mapImplClause (rewriteClausePartsRP fo))
    prog

rewriteClauseRP : RecOrders -> CClause -> CClause
rewriteClauseRP fo (CClause pats body) =
  CClause (map (rewritePat fo) pats) (rewriteExprRP fo body)

rewriteClausePartsRP : RecOrders -> List Pat -> CExpr -> (List Pat, CExpr)
rewriteClausePartsRP fo pats body =
  (map (rewritePat fo) pats, rewriteExprRP fo body)

rewriteExprRP : RecOrders -> CExpr -> CExpr
rewriteExprRP fo (CLam pats body) =
  CLam (map (rewritePat fo) pats) (rewriteExprRP fo body)
rewriteExprRP fo (CLet r pat e1 e2) =
  CLet r (rewritePat fo pat) (rewriteExprRP fo e1) (rewriteExprRP fo e2)
rewriteExprRP fo (CLetGroup binds body) =
  CLetGroup
    (map (mapBindClauses (rewriteClauseRP fo)) binds)
    (rewriteExprRP fo body)
rewriteExprRP fo (CMatch scrut arms) =
  CMatch (rewriteExprRP fo scrut) (map (rewriteArmRP fo) arms)
rewriteExprRP fo (CDecision scrut arms tree) =
  let arms2 = map (rewriteArmRP fo) arms
  decisionOver (treeFailSite tree) (rewriteExprRP fo scrut) arms2
rewriteExprRP fo (CRecord name fields) =
  normalizeRecordOrder fo name (map (rewriteFieldRP fo) fields)
rewriteExprRP fo (CFieldAccess ex f n _) =
  stampFieldAccess fo (rewriteExprRP fo ex) f n
rewriteExprRP fo (CRecordUpdate name base fields) =
  normalizeRecordUpdate
    fo
    name
    (rewriteExprRP fo base)
    (map (rewriteFieldRP fo) fields)
rewriteExprRP fo (CVariantUpdate con base fields) =
  normalizeVariantUpdate
    fo
    con
    (rewriteExprRP fo base)
    (map (rewriteFieldRP fo) fields)
rewriteExprRP fo (CBlock stmts) = CBlock (map (rewriteStmtRP fo) stmts)
rewriteExprRP fo (e@(CLit _ | CVar _ _ | CApp _ _ _ | CIf _ _ _ | CBinPrim _ _ _ _ _ | CUnOp _ _ _ _ | CTuple _ | CList _ | CArray _ | CRangeList _ _ _ | CRangeArray _ _ _ | CMethod _ _ | CDict _ _ | CStatic _)) =
  mapChildren (rewriteExprRP fo) e

rewriteArmRP : RecOrders -> CArm -> CArm
rewriteArmRP fo (CArm pat guards body) =
  CArm
    (rewritePat fo pat)
    (map (rewriteGuardRP fo) guards)
    (rewriteExprRP fo body)
rewriteArmRP fo (CArmAlt pat guards owner) =
  CArmAlt (rewritePat fo pat) (map (rewriteGuardRP fo) guards) owner

rewriteGuardRP : RecOrders -> CGuard -> CGuard
rewriteGuardRP fo (CGBool e) = CGBool (rewriteExprRP fo e)
rewriteGuardRP fo (CGBind p e) = CGBind (rewritePat fo p) (rewriteExprRP fo e)

rewriteStmtRP : RecOrders -> CStmt -> CStmt
rewriteStmtRP fo (CSLet r pat e) =
  CSLet r (rewritePat fo pat) (rewriteExprRP fo e)
rewriteStmtRP fo (stmt@(CSExpr _ | CSAssign _ _)) =
  mapStmt (rewriteExprRP fo) stmt

rewriteFieldRP : RecOrders -> CField -> CField
rewriteFieldRP fo = mapField (rewriteExprRP fo)

-- ── #1513, #1518: every record node carries each field's declared ordinal ────
-- A record cell is stored POSITIONALLY in the DECLARED field order, and every
-- reader (field access, update, variant update, the `PRec`->`PCon` rewrite above)
-- indexes by it.  This pass is where that order is decided, once: it stamps the
-- ordinal on every `CField` of `CRecord`/`CRecordUpdate`/`CVariantUpdate` and on
-- every `CFieldAccess`, and resolves the record a node belongs to.  Both emitters
-- read the ordinal and keep no field-order table of their own.  An ordinal of -1
-- is an unstamped node (`core_validate` refuses it).
--
-- Field expressions are never reordered as NODES: a literal or update written out
-- of declared order binds each expression to a temporary in written order first and
-- the record node then refers to the temporaries in declared order, so a field
-- expression with an effect still runs when the source says (language-design.md,
-- written order, exactly once).  A node already in declared order is rebuilt
-- byte-identically apart from the ordinals.  A node whose labels cannot be matched
-- against the declaration is left unstamped rather than guessed at.

-- (record name -> declared labels) first entry wins; (label -> owning record and
-- its labels) is the FIRST record in declaration order that owns the label.
data RecOrders = RecOrders (OrdMap (List String)) (OrdMap (String, List String))

recOrdersOf : List (String, List String) -> RecOrders
recOrdersOf fo =
  let rev = reverseL fo
  RecOrders (omFromPairs rev omEmpty) (recLabelOwners rev omEmpty)

recLabelOwners : List (String, List String) ->
  OrdMap (String, List String) ->
  OrdMap (String, List String)
recLabelOwners [] acc = acc
recLabelOwners ((name, labels) :: rest) acc =
  recLabelOwners rest (insertOwner (name, labels) labels acc)

insertOwner : (String, List String) ->
  List String ->
  OrdMap (String, List String) ->
  OrdMap (String, List String)
insertOwner _ [] acc = acc
insertOwner owner (l :: rest) acc =
  insertOwner owner rest (omInsert l owner acc)

recLabelsOf : RecOrders -> String -> Option (List String)
recLabelsOf (RecOrders byName _) name = omLookup name byName

recOwnerOfLabel : RecOrders -> String -> Option (String, List String)
recOwnerOfLabel (RecOrders _ byLabel) label = omLookup label byLabel

-- the record a node names when that record is declared and owns `label`; else the
-- first record that owns `label`.
resolveRecord : RecOrders -> String -> String -> Option (String, List String)
resolveRecord fo name label = match recLabelsOf fo name
  Some labels =>
    if contains label labels then
      Some (name, labels)
    else
      recOwnerOfLabel fo label
  None => recOwnerOfLabel fo label

labelOrdinal : String -> List String -> Int
labelOrdinal label labels = labelOrdinalFrom 0 label labels

labelOrdinalFrom : Int -> String -> List String -> Int
labelOrdinalFrom _ _ [] = -1
labelOrdinalFrom i label (l :: rest) =
  if l == label then i else labelOrdinalFrom (i + 1) label rest

-- `.value` is a record's field only where the typechecker stamped the read with
-- a record that declares `value`.  Everywhere else it is the `Ref` read, which
-- stays unstamped: no other record that declares `value` is looked for.
stampFieldAccess : RecOrders -> CExpr -> String -> String -> CExpr
stampFieldAccess fo ex "value" n = match recLabelsOf fo n
  Some labels if contains "value" labels =>
    CFieldAccess ex "value" n (labelOrdinal "value" labels)
  _ => CFieldAccess ex "value" "" (-1)
stampFieldAccess fo ex f n = match resolveRecord fo n f
  Some (name, labels) => CFieldAccess ex f name (labelOrdinal f labels)
  None => CFieldAccess ex f n (-1)

normalizeRecordOrder : RecOrders -> String -> List CField -> CExpr
normalizeRecordOrder fo name fields = match recLabelsOf fo name
  None => CRecord name fields
  Some labels =>
    let written = map cFieldLabel fields
    if not (isPermutationOf written labels) then
      CRecord name fields
    else if written == labels then
      CRecord name (map (stampField labels) fields)
    else
      bindFieldTemps fields (CRecord name (map (recTempField labels) labels))

-- An update: the record is resolved like a field access (by the first written
-- label); `base` is bound first, then the overrides in written order, when the
-- written order is not the declared order.
normalizeRecordUpdate : RecOrders -> String -> CExpr -> List CField -> CExpr
normalizeRecordUpdate _ name base [] = CRecordUpdate name base []
normalizeRecordUpdate fo name base (fields@((CField k0 _ _) :: _)) =
  match resolveRecord fo name k0
    None => CRecordUpdate name base fields
    Some (rname, labels) => stampUpdate (CRecordUpdate rname) labels base fields

normalizeVariantUpdate : RecOrders -> String -> CExpr -> List CField -> CExpr
normalizeVariantUpdate fo con base fields = match recLabelsOf fo con
  None => CVariantUpdate con base fields
  Some labels => stampUpdate (CVariantUpdate con) labels base fields

stampUpdate : (CExpr -> List CField -> CExpr) ->
  List String ->
  CExpr ->
  List CField ->
  CExpr
stampUpdate mk labels base fields =
  let stamped = map (stampField labels) fields
  if anyList (f => cFieldOrdinal f < 0) stamped then
    mk base fields
  else if isSortedBy (a b => cFieldOrdinal a < cFieldOrdinal b) stamped then
    mk base stamped
  else
    bindUpdateTemps
      stamped
      (mk
        (CVar updateBaseTemp AGlobal)
        (map recTempFieldOf (sortByOrdinal stamped)))
      base

sortByOrdinal : List CField -> List CField
sortByOrdinal fs =
  sortBy (a b => compare (cFieldOrdinal a) (cFieldOrdinal b)) fs

-- every declared label appears exactly once among the written ones, and vice versa.
-- Lengths equal + every declared label written => a permutation, because the
-- typechecker already rejects a literal that names the same field twice
-- (T-REPEATED-FIELD) or one the record does not declare (T-UNKNOWN-FIELD).
isPermutationOf : List String -> List String -> Bool
isPermutationOf written labels =
  listLen written == listLen labels && allList (l => contains l written) labels

cFieldLabel : CField -> String
cFieldLabel (CField k _ _) = k

cFieldOrdinal : CField -> Int
cFieldOrdinal (CField _ o _) = o

stampField : List String -> CField -> CField
stampField labels (CField k _ e) = CField k (labelOrdinal k labels) e

-- `$rf$<label>` cannot collide with a user binder (`$` is not an identifier
-- character) and is unique within one node because its labels are.  A nested
-- node's temporaries shadow only inside the field expression that contains it,
-- which is closed before the outer node reads its own temporaries back.
recTempName : String -> String
recTempName label = "$rf$" ++ label

updateBaseTemp : String
updateBaseTemp = "$rf$base"

recTempField : List String -> String -> CField
recTempField labels label =
  CField label (labelOrdinal label labels) (CVar (recTempName label) AGlobal)

recTempFieldOf : CField -> CField
recTempFieldOf (CField k o _) = CField k o (CVar (recTempName k) AGlobal)

bindFieldTemps : List CField -> CExpr -> CExpr
bindFieldTemps [] body = body
bindFieldTemps ((CField k _ ex) :: rest) body =
  CLet
    False
    (PVar (recTempName k) unplaced noBinderId)
    ex
    (bindFieldTemps rest body)

bindUpdateTemps : List CField -> CExpr -> CExpr -> CExpr
bindUpdateTemps fields body base =
  CLet
    False
    (PVar updateBaseTemp unplaced noBinderId)
    base
    (bindFieldTemps fields body)
# DESUGAR
(DUse false (UseGroup ("ir" "match_decision") ((mem "treeFailSite" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "unplaced" false) (mem "noBinderId" false) (mem "Loc" true) (mem "Pat" true) (mem "RecPatField" true) (mem "Addr" true))))
(DUse false (UseGroup ("ir" "core_walk") ((mem "mapBindClauses" false) (mem "mapChildren" false) (mem "mapField" false) (mem "mapImplClause" false) (mem "mapProgram" false) (mem "mapStmt" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CExpr" true) (mem "CArm" true) (mem "CGuard" true) (mem "CStmt" true) (mem "CField" true) (mem "CClause" true) (mem "CProgram" true))))
(DUse false (UseGroup ("list") ((mem "sortBy" false) (mem "isSortedBy" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omInsert" false) (mem "omLookup" false) (mem "omFromPairs" false))))
(DUse false (UseGroup ("support" "util") ((mem "contains" false) (mem "listLen" false) (mem "allList" false) (mem "anyList" false) (mem "reverseL" false))))
(DUse false (UseGroup ("ir" "match_tree") ((mem "decisionOver" false))))
(DTypeSig false "rewritePat" (TyFun (TyCon "RecOrders") (TyFun (TyCon "Pat") (TyCon "Pat"))))
(DFunDef false "rewritePat" ((PVar "fo") (PCon "PRec" (PVar "name") (PVar "org") (PVar "recFields") PWild)) (EMatch (EApp (EApp (EVar "recLabelsOf") (EVar "fo")) (EVar "name")) (arm (PCon "Some" (PVar "labels")) () (EApp (EApp (EApp (EVar "PCon") (EVar "name")) (EVar "org")) (EApp (EApp (EVar "map") (EApp (EApp (EVar "recPatForLabel") (EVar "fo")) (EVar "recFields"))) (EVar "labels")))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "PRec") (EVar "name")) (EVar "org")) (EApp (EApp (EVar "map") (EApp (EVar "rewriteRecPatField") (EVar "fo"))) (EVar "recFields"))) (EVar "False")))))
(DFunDef false "rewritePat" ((PVar "fo") (PCon "PCon" (PVar "c") (PVar "org") (PVar "args"))) (EApp (EApp (EApp (EVar "PCon") (EVar "c")) (EVar "org")) (EApp (EApp (EVar "map") (EApp (EVar "rewritePat") (EVar "fo"))) (EVar "args"))))
(DFunDef false "rewritePat" ((PVar "fo") (PCon "PCons" (PVar "h") (PVar "t"))) (EApp (EApp (EVar "PCons") (EApp (EApp (EVar "rewritePat") (EVar "fo")) (EVar "h"))) (EApp (EApp (EVar "rewritePat") (EVar "fo")) (EVar "t"))))
(DFunDef false "rewritePat" ((PVar "fo") (PCon "PTuple" (PVar "ps"))) (EApp (EVar "PTuple") (EApp (EApp (EVar "map") (EApp (EVar "rewritePat") (EVar "fo"))) (EVar "ps"))))
(DFunDef false "rewritePat" ((PVar "fo") (PCon "PList" (PVar "ps"))) (EApp (EVar "PList") (EApp (EApp (EVar "map") (EApp (EVar "rewritePat") (EVar "fo"))) (EVar "ps"))))
(DFunDef false "rewritePat" ((PVar "fo") (PCon "PLoc" PWild (PVar "p"))) (EApp (EApp (EVar "rewritePat") (EVar "fo")) (EVar "p")))
(DFunDef false "rewritePat" ((PVar "fo") (PCon "PAs" (PVar "x") (PVar "l") (PVar "bid") (PVar "p"))) (EApp (EApp (EApp (EApp (EVar "PAs") (EVar "x")) (EVar "l")) (EVar "bid")) (EApp (EApp (EVar "rewritePat") (EVar "fo")) (EVar "p"))))
(DFunDef false "rewritePat" (PWild (PAs "p" (POr (PCon "PVar" PWild PWild PWild) (PCon "PWild") (PCon "PLit" PWild) (PCon "POr" PWild) (PCon "PRng" PWild PWild PWild) (PCon "PAnn" PWild PWild)))) (EVar "p"))
(DTypeSig false "recPatForLabel" (TyFun (TyCon "RecOrders") (TyFun (TyApp (TyCon "List") (TyCon "RecPatField")) (TyFun (TyCon "String") (TyCon "Pat")))))
(DFunDef false "recPatForLabel" ((PVar "fo") (PVar "recFields") (PVar "label")) (EMatch (EApp (EApp (EVar "findRecField") (EVar "label")) (EVar "recFields")) (arm (PCon "Some" (PCon "RecPatField" PWild (PVar "fl") PWild (PCon "Some" (PVar "sub")))) () (EApp (EApp (EVar "rewritePat") (EVar "fo")) (EVar "sub"))) (arm (PCon "Some" (PCon "RecPatField" PWild (PVar "fl") (PVar "bid") (PCon "None"))) () (EApp (EApp (EApp (EVar "PVar") (EVar "label")) (EVar "fl")) (EVar "bid"))) (arm (PCon "None") () (EVar "PWild"))))
(DTypeSig false "findRecField" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "RecPatField")) (TyApp (TyCon "Option") (TyCon "RecPatField")))))
(DFunDef false "findRecField" (PWild (PList)) (EVar "None"))
(DFunDef false "findRecField" ((PVar "label") (PCons (PCon "RecPatField" (PVar "l") (PVar "fl") (PVar "bid") (PVar "sub")) (PVar "rest"))) (EIf (EBinOp "==" (EVar "l") (EVar "label")) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EVar "RecPatField") (EVar "l")) (EVar "fl")) (EVar "bid")) (EVar "sub"))) (EIf (EVar "otherwise") (EApp (EApp (EVar "findRecField") (EVar "label")) (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "rewriteRecPatField" (TyFun (TyCon "RecOrders") (TyFun (TyCon "RecPatField") (TyCon "RecPatField"))))
(DFunDef false "rewriteRecPatField" ((PVar "fo") (PCon "RecPatField" (PVar "l") (PVar "fl") (PVar "bid") (PCon "Some" (PVar "sub")))) (EApp (EApp (EApp (EApp (EVar "RecPatField") (EVar "l")) (EVar "fl")) (EVar "bid")) (EApp (EVar "Some") (EApp (EApp (EVar "rewritePat") (EVar "fo")) (EVar "sub")))))
(DFunDef false "rewriteRecPatField" (PWild (PCon "RecPatField" (PVar "l") (PVar "fl") (PVar "bid") (PCon "None"))) (EApp (EApp (EApp (EApp (EVar "RecPatField") (EVar "l")) (EVar "fl")) (EVar "bid")) (EVar "None")))
(DTypeSig true "rewriteProgramRecPats" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyFun (TyCon "CProgram") (TyCon "CProgram"))))
(DFunDef false "rewriteProgramRecPats" ((PVar "orders") (PVar "prog")) (EBlock (DoLet false false (PVar "fo") (EApp (EVar "recOrdersOf") (EVar "orders"))) (DoExpr (EApp (EApp (EApp (EVar "mapProgram") (EApp (EVar "mapBindClauses") (EApp (EVar "rewriteClauseRP") (EVar "fo")))) (EApp (EVar "mapImplClause") (EApp (EVar "rewriteClausePartsRP") (EVar "fo")))) (EVar "prog")))))
(DTypeSig false "rewriteClauseRP" (TyFun (TyCon "RecOrders") (TyFun (TyCon "CClause") (TyCon "CClause"))))
(DFunDef false "rewriteClauseRP" ((PVar "fo") (PCon "CClause" (PVar "pats") (PVar "body"))) (EApp (EApp (EVar "CClause") (EApp (EApp (EVar "map") (EApp (EVar "rewritePat") (EVar "fo"))) (EVar "pats"))) (EApp (EApp (EVar "rewriteExprRP") (EVar "fo")) (EVar "body"))))
(DTypeSig false "rewriteClausePartsRP" (TyFun (TyCon "RecOrders") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "CExpr") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "CExpr"))))))
(DFunDef false "rewriteClausePartsRP" ((PVar "fo") (PVar "pats") (PVar "body")) (ETuple (EApp (EApp (EVar "map") (EApp (EVar "rewritePat") (EVar "fo"))) (EVar "pats")) (EApp (EApp (EVar "rewriteExprRP") (EVar "fo")) (EVar "body"))))
(DTypeSig false "rewriteExprRP" (TyFun (TyCon "RecOrders") (TyFun (TyCon "CExpr") (TyCon "CExpr"))))
(DFunDef false "rewriteExprRP" ((PVar "fo") (PCon "CLam" (PVar "pats") (PVar "body"))) (EApp (EApp (EVar "CLam") (EApp (EApp (EVar "map") (EApp (EVar "rewritePat") (EVar "fo"))) (EVar "pats"))) (EApp (EApp (EVar "rewriteExprRP") (EVar "fo")) (EVar "body"))))
(DFunDef false "rewriteExprRP" ((PVar "fo") (PCon "CLet" (PVar "r") (PVar "pat") (PVar "e1") (PVar "e2"))) (EApp (EApp (EApp (EApp (EVar "CLet") (EVar "r")) (EApp (EApp (EVar "rewritePat") (EVar "fo")) (EVar "pat"))) (EApp (EApp (EVar "rewriteExprRP") (EVar "fo")) (EVar "e1"))) (EApp (EApp (EVar "rewriteExprRP") (EVar "fo")) (EVar "e2"))))
(DFunDef false "rewriteExprRP" ((PVar "fo") (PCon "CLetGroup" (PVar "binds") (PVar "body"))) (EApp (EApp (EVar "CLetGroup") (EApp (EApp (EVar "map") (EApp (EVar "mapBindClauses") (EApp (EVar "rewriteClauseRP") (EVar "fo")))) (EVar "binds"))) (EApp (EApp (EVar "rewriteExprRP") (EVar "fo")) (EVar "body"))))
(DFunDef false "rewriteExprRP" ((PVar "fo") (PCon "CMatch" (PVar "scrut") (PVar "arms"))) (EApp (EApp (EVar "CMatch") (EApp (EApp (EVar "rewriteExprRP") (EVar "fo")) (EVar "scrut"))) (EApp (EApp (EVar "map") (EApp (EVar "rewriteArmRP") (EVar "fo"))) (EVar "arms"))))
(DFunDef false "rewriteExprRP" ((PVar "fo") (PCon "CDecision" (PVar "scrut") (PVar "arms") (PVar "tree"))) (EBlock (DoLet false false (PVar "arms2") (EApp (EApp (EVar "map") (EApp (EVar "rewriteArmRP") (EVar "fo"))) (EVar "arms"))) (DoExpr (EApp (EApp (EApp (EVar "decisionOver") (EApp (EVar "treeFailSite") (EVar "tree"))) (EApp (EApp (EVar "rewriteExprRP") (EVar "fo")) (EVar "scrut"))) (EVar "arms2")))))
(DFunDef false "rewriteExprRP" ((PVar "fo") (PCon "CRecord" (PVar "name") (PVar "fields"))) (EApp (EApp (EApp (EVar "normalizeRecordOrder") (EVar "fo")) (EVar "name")) (EApp (EApp (EVar "map") (EApp (EVar "rewriteFieldRP") (EVar "fo"))) (EVar "fields"))))
(DFunDef false "rewriteExprRP" ((PVar "fo") (PCon "CFieldAccess" (PVar "ex") (PVar "f") (PVar "n") PWild)) (EApp (EApp (EApp (EApp (EVar "stampFieldAccess") (EVar "fo")) (EApp (EApp (EVar "rewriteExprRP") (EVar "fo")) (EVar "ex"))) (EVar "f")) (EVar "n")))
(DFunDef false "rewriteExprRP" ((PVar "fo") (PCon "CRecordUpdate" (PVar "name") (PVar "base") (PVar "fields"))) (EApp (EApp (EApp (EApp (EVar "normalizeRecordUpdate") (EVar "fo")) (EVar "name")) (EApp (EApp (EVar "rewriteExprRP") (EVar "fo")) (EVar "base"))) (EApp (EApp (EVar "map") (EApp (EVar "rewriteFieldRP") (EVar "fo"))) (EVar "fields"))))
(DFunDef false "rewriteExprRP" ((PVar "fo") (PCon "CVariantUpdate" (PVar "con") (PVar "base") (PVar "fields"))) (EApp (EApp (EApp (EApp (EVar "normalizeVariantUpdate") (EVar "fo")) (EVar "con")) (EApp (EApp (EVar "rewriteExprRP") (EVar "fo")) (EVar "base"))) (EApp (EApp (EVar "map") (EApp (EVar "rewriteFieldRP") (EVar "fo"))) (EVar "fields"))))
(DFunDef false "rewriteExprRP" ((PVar "fo") (PCon "CBlock" (PVar "stmts"))) (EApp (EVar "CBlock") (EApp (EApp (EVar "map") (EApp (EVar "rewriteStmtRP") (EVar "fo"))) (EVar "stmts"))))
(DFunDef false "rewriteExprRP" ((PVar "fo") (PAs "e" (POr (PCon "CLit" PWild) (PCon "CVar" PWild PWild) (PCon "CApp" PWild PWild PWild) (PCon "CIf" PWild PWild PWild) (PCon "CBinPrim" PWild PWild PWild PWild PWild) (PCon "CUnOp" PWild PWild PWild PWild) (PCon "CTuple" PWild) (PCon "CList" PWild) (PCon "CArray" PWild) (PCon "CRangeList" PWild PWild PWild) (PCon "CRangeArray" PWild PWild PWild) (PCon "CMethod" PWild PWild) (PCon "CDict" PWild PWild) (PCon "CStatic" PWild)))) (EApp (EApp (EVar "mapChildren") (EApp (EVar "rewriteExprRP") (EVar "fo"))) (EVar "e")))
(DTypeSig false "rewriteArmRP" (TyFun (TyCon "RecOrders") (TyFun (TyCon "CArm") (TyCon "CArm"))))
(DFunDef false "rewriteArmRP" ((PVar "fo") (PCon "CArm" (PVar "pat") (PVar "guards") (PVar "body"))) (EApp (EApp (EApp (EVar "CArm") (EApp (EApp (EVar "rewritePat") (EVar "fo")) (EVar "pat"))) (EApp (EApp (EVar "map") (EApp (EVar "rewriteGuardRP") (EVar "fo"))) (EVar "guards"))) (EApp (EApp (EVar "rewriteExprRP") (EVar "fo")) (EVar "body"))))
(DFunDef false "rewriteArmRP" ((PVar "fo") (PCon "CArmAlt" (PVar "pat") (PVar "guards") (PVar "owner"))) (EApp (EApp (EApp (EVar "CArmAlt") (EApp (EApp (EVar "rewritePat") (EVar "fo")) (EVar "pat"))) (EApp (EApp (EVar "map") (EApp (EVar "rewriteGuardRP") (EVar "fo"))) (EVar "guards"))) (EVar "owner")))
(DTypeSig false "rewriteGuardRP" (TyFun (TyCon "RecOrders") (TyFun (TyCon "CGuard") (TyCon "CGuard"))))
(DFunDef false "rewriteGuardRP" ((PVar "fo") (PCon "CGBool" (PVar "e"))) (EApp (EVar "CGBool") (EApp (EApp (EVar "rewriteExprRP") (EVar "fo")) (EVar "e"))))
(DFunDef false "rewriteGuardRP" ((PVar "fo") (PCon "CGBind" (PVar "p") (PVar "e"))) (EApp (EApp (EVar "CGBind") (EApp (EApp (EVar "rewritePat") (EVar "fo")) (EVar "p"))) (EApp (EApp (EVar "rewriteExprRP") (EVar "fo")) (EVar "e"))))
(DTypeSig false "rewriteStmtRP" (TyFun (TyCon "RecOrders") (TyFun (TyCon "CStmt") (TyCon "CStmt"))))
(DFunDef false "rewriteStmtRP" ((PVar "fo") (PCon "CSLet" (PVar "r") (PVar "pat") (PVar "e"))) (EApp (EApp (EApp (EVar "CSLet") (EVar "r")) (EApp (EApp (EVar "rewritePat") (EVar "fo")) (EVar "pat"))) (EApp (EApp (EVar "rewriteExprRP") (EVar "fo")) (EVar "e"))))
(DFunDef false "rewriteStmtRP" ((PVar "fo") (PAs "stmt" (POr (PCon "CSExpr" PWild) (PCon "CSAssign" PWild PWild)))) (EApp (EApp (EVar "mapStmt") (EApp (EVar "rewriteExprRP") (EVar "fo"))) (EVar "stmt")))
(DTypeSig false "rewriteFieldRP" (TyFun (TyCon "RecOrders") (TyFun (TyCon "CField") (TyCon "CField"))))
(DFunDef false "rewriteFieldRP" ((PVar "fo")) (EApp (EVar "mapField") (EApp (EVar "rewriteExprRP") (EVar "fo"))))
(DData Private "RecOrders" () ((variant "RecOrders" (ConPos (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))) ())
(DTypeSig false "recOrdersOf" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyCon "RecOrders")))
(DFunDef false "recOrdersOf" ((PVar "fo")) (EBlock (DoLet false false (PVar "rev") (EApp (EVar "reverseL") (EVar "fo"))) (DoExpr (EApp (EApp (EVar "RecOrders") (EApp (EApp (EVar "omFromPairs") (EVar "rev")) (EVar "omEmpty"))) (EApp (EApp (EVar "recLabelOwners") (EVar "rev")) (EVar "omEmpty"))))))
(DTypeSig false "recLabelOwners" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "recLabelOwners" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "recLabelOwners" ((PCons (PTuple (PVar "name") (PVar "labels")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "recLabelOwners") (EVar "rest")) (EApp (EApp (EApp (EVar "insertOwner") (ETuple (EVar "name") (EVar "labels"))) (EVar "labels")) (EVar "acc"))))
(DTypeSig false "insertOwner" (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "insertOwner" (PWild (PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "insertOwner" ((PVar "owner") (PCons (PVar "l") (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "insertOwner") (EVar "owner")) (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EVar "l")) (EVar "owner")) (EVar "acc"))))
(DTypeSig false "recLabelsOf" (TyFun (TyCon "RecOrders") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "recLabelsOf" ((PCon "RecOrders" (PVar "byName") PWild) (PVar "name")) (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "byName")))
(DTypeSig false "recOwnerOfLabel" (TyFun (TyCon "RecOrders") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "recOwnerOfLabel" ((PCon "RecOrders" PWild (PVar "byLabel")) (PVar "label")) (EApp (EApp (EVar "omLookup") (EVar "label")) (EVar "byLabel")))
(DTypeSig false "resolveRecord" (TyFun (TyCon "RecOrders") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "resolveRecord" ((PVar "fo") (PVar "name") (PVar "label")) (EMatch (EApp (EApp (EVar "recLabelsOf") (EVar "fo")) (EVar "name")) (arm (PCon "Some" (PVar "labels")) () (EIf (EApp (EApp (EVar "contains") (EVar "label")) (EVar "labels")) (EApp (EVar "Some") (ETuple (EVar "name") (EVar "labels"))) (EApp (EApp (EVar "recOwnerOfLabel") (EVar "fo")) (EVar "label")))) (arm (PCon "None") () (EApp (EApp (EVar "recOwnerOfLabel") (EVar "fo")) (EVar "label")))))
(DTypeSig false "labelOrdinal" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Int"))))
(DFunDef false "labelOrdinal" ((PVar "label") (PVar "labels")) (EApp (EApp (EApp (EVar "labelOrdinalFrom") (ELit (LInt 0))) (EVar "label")) (EVar "labels")))
(DTypeSig false "labelOrdinalFrom" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Int")))))
(DFunDef false "labelOrdinalFrom" (PWild PWild (PList)) (EUnOp "-" (ELit (LInt 1))))
(DFunDef false "labelOrdinalFrom" ((PVar "i") (PVar "label") (PCons (PVar "l") (PVar "rest"))) (EIf (EBinOp "==" (EVar "l") (EVar "label")) (EVar "i") (EApp (EApp (EApp (EVar "labelOrdinalFrom") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "label")) (EVar "rest"))))
(DTypeSig false "stampFieldAccess" (TyFun (TyCon "RecOrders") (TyFun (TyCon "CExpr") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "CExpr"))))))
(DFunDef false "stampFieldAccess" ((PVar "fo") (PVar "ex") (PLit (LString "value")) (PVar "n")) (EMatch (EApp (EApp (EVar "recLabelsOf") (EVar "fo")) (EVar "n")) (arm (PCon "Some" (PVar "labels")) ((GBool (EApp (EApp (EVar "contains") (ELit (LString "value"))) (EVar "labels")))) (EApp (EApp (EApp (EApp (EVar "CFieldAccess") (EVar "ex")) (ELit (LString "value"))) (EVar "n")) (EApp (EApp (EVar "labelOrdinal") (ELit (LString "value"))) (EVar "labels")))) (arm PWild () (EApp (EApp (EApp (EApp (EVar "CFieldAccess") (EVar "ex")) (ELit (LString "value"))) (ELit (LString ""))) (EUnOp "-" (ELit (LInt 1)))))))
(DFunDef false "stampFieldAccess" ((PVar "fo") (PVar "ex") (PVar "f") (PVar "n")) (EMatch (EApp (EApp (EApp (EVar "resolveRecord") (EVar "fo")) (EVar "n")) (EVar "f")) (arm (PCon "Some" (PTuple (PVar "name") (PVar "labels"))) () (EApp (EApp (EApp (EApp (EVar "CFieldAccess") (EVar "ex")) (EVar "f")) (EVar "name")) (EApp (EApp (EVar "labelOrdinal") (EVar "f")) (EVar "labels")))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "CFieldAccess") (EVar "ex")) (EVar "f")) (EVar "n")) (EUnOp "-" (ELit (LInt 1)))))))
(DTypeSig false "normalizeRecordOrder" (TyFun (TyCon "RecOrders") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CField")) (TyCon "CExpr")))))
(DFunDef false "normalizeRecordOrder" ((PVar "fo") (PVar "name") (PVar "fields")) (EMatch (EApp (EApp (EVar "recLabelsOf") (EVar "fo")) (EVar "name")) (arm (PCon "None") () (EApp (EApp (EVar "CRecord") (EVar "name")) (EVar "fields"))) (arm (PCon "Some" (PVar "labels")) () (EBlock (DoLet false false (PVar "written") (EApp (EApp (EVar "map") (EVar "cFieldLabel")) (EVar "fields"))) (DoExpr (EIf (EApp (EVar "not") (EApp (EApp (EVar "isPermutationOf") (EVar "written")) (EVar "labels"))) (EApp (EApp (EVar "CRecord") (EVar "name")) (EVar "fields")) (EIf (EBinOp "==" (EVar "written") (EVar "labels")) (EApp (EApp (EVar "CRecord") (EVar "name")) (EApp (EApp (EVar "map") (EApp (EVar "stampField") (EVar "labels"))) (EVar "fields"))) (EApp (EApp (EVar "bindFieldTemps") (EVar "fields")) (EApp (EApp (EVar "CRecord") (EVar "name")) (EApp (EApp (EVar "map") (EApp (EVar "recTempField") (EVar "labels"))) (EVar "labels")))))))))))
(DTypeSig false "normalizeRecordUpdate" (TyFun (TyCon "RecOrders") (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "CField")) (TyCon "CExpr"))))))
(DFunDef false "normalizeRecordUpdate" (PWild (PVar "name") (PVar "base") (PList)) (EApp (EApp (EApp (EVar "CRecordUpdate") (EVar "name")) (EVar "base")) (EListLit)))
(DFunDef false "normalizeRecordUpdate" ((PVar "fo") (PVar "name") (PVar "base") (PAs "fields" (PCons (PCon "CField" (PVar "k0") PWild PWild) PWild))) (EMatch (EApp (EApp (EApp (EVar "resolveRecord") (EVar "fo")) (EVar "name")) (EVar "k0")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "CRecordUpdate") (EVar "name")) (EVar "base")) (EVar "fields"))) (arm (PCon "Some" (PTuple (PVar "rname") (PVar "labels"))) () (EApp (EApp (EApp (EApp (EVar "stampUpdate") (EApp (EVar "CRecordUpdate") (EVar "rname"))) (EVar "labels")) (EVar "base")) (EVar "fields")))))
(DTypeSig false "normalizeVariantUpdate" (TyFun (TyCon "RecOrders") (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "CField")) (TyCon "CExpr"))))))
(DFunDef false "normalizeVariantUpdate" ((PVar "fo") (PVar "con") (PVar "base") (PVar "fields")) (EMatch (EApp (EApp (EVar "recLabelsOf") (EVar "fo")) (EVar "con")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "CVariantUpdate") (EVar "con")) (EVar "base")) (EVar "fields"))) (arm (PCon "Some" (PVar "labels")) () (EApp (EApp (EApp (EApp (EVar "stampUpdate") (EApp (EVar "CVariantUpdate") (EVar "con"))) (EVar "labels")) (EVar "base")) (EVar "fields")))))
(DTypeSig false "stampUpdate" (TyFun (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "CField")) (TyCon "CExpr"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "CField")) (TyCon "CExpr"))))))
(DFunDef false "stampUpdate" ((PVar "mk") (PVar "labels") (PVar "base") (PVar "fields")) (EBlock (DoLet false false (PVar "stamped") (EApp (EApp (EVar "map") (EApp (EVar "stampField") (EVar "labels"))) (EVar "fields"))) (DoExpr (EIf (EApp (EApp (EVar "anyList") (ELam ((PVar "f")) (EBinOp "<" (EApp (EVar "cFieldOrdinal") (EVar "f")) (ELit (LInt 0))))) (EVar "stamped")) (EApp (EApp (EVar "mk") (EVar "base")) (EVar "fields")) (EIf (EApp (EApp (EVar "isSortedBy") (ELam ((PVar "a") (PVar "b")) (EBinOp "<" (EApp (EVar "cFieldOrdinal") (EVar "a")) (EApp (EVar "cFieldOrdinal") (EVar "b"))))) (EVar "stamped")) (EApp (EApp (EVar "mk") (EVar "base")) (EVar "stamped")) (EApp (EApp (EApp (EVar "bindUpdateTemps") (EVar "stamped")) (EApp (EApp (EVar "mk") (EApp (EApp (EVar "CVar") (EVar "updateBaseTemp")) (EVar "AGlobal"))) (EApp (EApp (EVar "map") (EVar "recTempFieldOf")) (EApp (EVar "sortByOrdinal") (EVar "stamped"))))) (EVar "base")))))))
(DTypeSig false "sortByOrdinal" (TyFun (TyApp (TyCon "List") (TyCon "CField")) (TyApp (TyCon "List") (TyCon "CField"))))
(DFunDef false "sortByOrdinal" ((PVar "fs")) (EApp (EApp (EVar "sortBy") (ELam ((PVar "a") (PVar "b")) (EApp (EApp (EVar "compare") (EApp (EVar "cFieldOrdinal") (EVar "a"))) (EApp (EVar "cFieldOrdinal") (EVar "b"))))) (EVar "fs")))
(DTypeSig false "isPermutationOf" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool"))))
(DFunDef false "isPermutationOf" ((PVar "written") (PVar "labels")) (EBinOp "&&" (EBinOp "==" (EApp (EVar "listLen") (EVar "written")) (EApp (EVar "listLen") (EVar "labels"))) (EApp (EApp (EVar "allList") (ELam ((PVar "l")) (EApp (EApp (EVar "contains") (EVar "l")) (EVar "written")))) (EVar "labels"))))
(DTypeSig false "cFieldLabel" (TyFun (TyCon "CField") (TyCon "String")))
(DFunDef false "cFieldLabel" ((PCon "CField" (PVar "k") PWild PWild)) (EVar "k"))
(DTypeSig false "cFieldOrdinal" (TyFun (TyCon "CField") (TyCon "Int")))
(DFunDef false "cFieldOrdinal" ((PCon "CField" PWild (PVar "o") PWild)) (EVar "o"))
(DTypeSig false "stampField" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CField") (TyCon "CField"))))
(DFunDef false "stampField" ((PVar "labels") (PCon "CField" (PVar "k") PWild (PVar "e"))) (EApp (EApp (EApp (EVar "CField") (EVar "k")) (EApp (EApp (EVar "labelOrdinal") (EVar "k")) (EVar "labels"))) (EVar "e")))
(DTypeSig false "recTempName" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "recTempName" ((PVar "label")) (EBinOp "++" (ELit (LString "$rf$")) (EVar "label")))
(DTypeSig false "updateBaseTemp" (TyCon "String"))
(DFunDef false "updateBaseTemp" () (ELit (LString "$rf$base")))
(DTypeSig false "recTempField" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyCon "CField"))))
(DFunDef false "recTempField" ((PVar "labels") (PVar "label")) (EApp (EApp (EApp (EVar "CField") (EVar "label")) (EApp (EApp (EVar "labelOrdinal") (EVar "label")) (EVar "labels"))) (EApp (EApp (EVar "CVar") (EApp (EVar "recTempName") (EVar "label"))) (EVar "AGlobal"))))
(DTypeSig false "recTempFieldOf" (TyFun (TyCon "CField") (TyCon "CField")))
(DFunDef false "recTempFieldOf" ((PCon "CField" (PVar "k") (PVar "o") PWild)) (EApp (EApp (EApp (EVar "CField") (EVar "k")) (EVar "o")) (EApp (EApp (EVar "CVar") (EApp (EVar "recTempName") (EVar "k"))) (EVar "AGlobal"))))
(DTypeSig false "bindFieldTemps" (TyFun (TyApp (TyCon "List") (TyCon "CField")) (TyFun (TyCon "CExpr") (TyCon "CExpr"))))
(DFunDef false "bindFieldTemps" ((PList) (PVar "body")) (EVar "body"))
(DFunDef false "bindFieldTemps" ((PCons (PCon "CField" (PVar "k") PWild (PVar "ex")) (PVar "rest")) (PVar "body")) (EApp (EApp (EApp (EApp (EVar "CLet") (EVar "False")) (EApp (EApp (EApp (EVar "PVar") (EApp (EVar "recTempName") (EVar "k"))) (EVar "unplaced")) (EVar "noBinderId"))) (EVar "ex")) (EApp (EApp (EVar "bindFieldTemps") (EVar "rest")) (EVar "body"))))
(DTypeSig false "bindUpdateTemps" (TyFun (TyApp (TyCon "List") (TyCon "CField")) (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyCon "CExpr")))))
(DFunDef false "bindUpdateTemps" ((PVar "fields") (PVar "body") (PVar "base")) (EApp (EApp (EApp (EApp (EVar "CLet") (EVar "False")) (EApp (EApp (EApp (EVar "PVar") (EVar "updateBaseTemp")) (EVar "unplaced")) (EVar "noBinderId"))) (EVar "base")) (EApp (EApp (EVar "bindFieldTemps") (EVar "fields")) (EVar "body"))))
# MARK
(DUse false (UseGroup ("ir" "match_decision") ((mem "treeFailSite" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "unplaced" false) (mem "noBinderId" false) (mem "Loc" true) (mem "Pat" true) (mem "RecPatField" true) (mem "Addr" true))))
(DUse false (UseGroup ("ir" "core_walk") ((mem "mapBindClauses" false) (mem "mapChildren" false) (mem "mapField" false) (mem "mapImplClause" false) (mem "mapProgram" false) (mem "mapStmt" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CExpr" true) (mem "CArm" true) (mem "CGuard" true) (mem "CStmt" true) (mem "CField" true) (mem "CClause" true) (mem "CProgram" true))))
(DUse false (UseGroup ("list") ((mem "sortBy" false) (mem "isSortedBy" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omInsert" false) (mem "omLookup" false) (mem "omFromPairs" false))))
(DUse false (UseGroup ("support" "util") ((mem "contains" false) (mem "listLen" false) (mem "allList" false) (mem "anyList" false) (mem "reverseL" false))))
(DUse false (UseGroup ("ir" "match_tree") ((mem "decisionOver" false))))
(DTypeSig false "rewritePat" (TyFun (TyCon "RecOrders") (TyFun (TyCon "Pat") (TyCon "Pat"))))
(DFunDef false "rewritePat" ((PVar "fo") (PCon "PRec" (PVar "name") (PVar "org") (PVar "recFields") PWild)) (EMatch (EApp (EApp (EVar "recLabelsOf") (EVar "fo")) (EVar "name")) (arm (PCon "Some" (PVar "labels")) () (EApp (EApp (EApp (EVar "PCon") (EVar "name")) (EVar "org")) (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "recPatForLabel") (EVar "fo")) (EVar "recFields"))) (EVar "labels")))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "PRec") (EVar "name")) (EVar "org")) (EApp (EApp (EMethodRef "map") (EApp (EVar "rewriteRecPatField") (EVar "fo"))) (EVar "recFields"))) (EVar "False")))))
(DFunDef false "rewritePat" ((PVar "fo") (PCon "PCon" (PVar "c") (PVar "org") (PVar "args"))) (EApp (EApp (EApp (EVar "PCon") (EVar "c")) (EVar "org")) (EApp (EApp (EMethodRef "map") (EApp (EVar "rewritePat") (EVar "fo"))) (EVar "args"))))
(DFunDef false "rewritePat" ((PVar "fo") (PCon "PCons" (PVar "h") (PVar "t"))) (EApp (EApp (EVar "PCons") (EApp (EApp (EVar "rewritePat") (EVar "fo")) (EVar "h"))) (EApp (EApp (EVar "rewritePat") (EVar "fo")) (EVar "t"))))
(DFunDef false "rewritePat" ((PVar "fo") (PCon "PTuple" (PVar "ps"))) (EApp (EVar "PTuple") (EApp (EApp (EMethodRef "map") (EApp (EVar "rewritePat") (EVar "fo"))) (EVar "ps"))))
(DFunDef false "rewritePat" ((PVar "fo") (PCon "PList" (PVar "ps"))) (EApp (EVar "PList") (EApp (EApp (EMethodRef "map") (EApp (EVar "rewritePat") (EVar "fo"))) (EVar "ps"))))
(DFunDef false "rewritePat" ((PVar "fo") (PCon "PLoc" PWild (PVar "p"))) (EApp (EApp (EVar "rewritePat") (EVar "fo")) (EVar "p")))
(DFunDef false "rewritePat" ((PVar "fo") (PCon "PAs" (PVar "x") (PVar "l") (PVar "bid") (PVar "p"))) (EApp (EApp (EApp (EApp (EVar "PAs") (EVar "x")) (EVar "l")) (EVar "bid")) (EApp (EApp (EVar "rewritePat") (EVar "fo")) (EVar "p"))))
(DFunDef false "rewritePat" (PWild (PAs "p" (POr (PCon "PVar" PWild PWild PWild) (PCon "PWild") (PCon "PLit" PWild) (PCon "POr" PWild) (PCon "PRng" PWild PWild PWild) (PCon "PAnn" PWild PWild)))) (EVar "p"))
(DTypeSig false "recPatForLabel" (TyFun (TyCon "RecOrders") (TyFun (TyApp (TyCon "List") (TyCon "RecPatField")) (TyFun (TyCon "String") (TyCon "Pat")))))
(DFunDef false "recPatForLabel" ((PVar "fo") (PVar "recFields") (PVar "label")) (EMatch (EApp (EApp (EVar "findRecField") (EVar "label")) (EVar "recFields")) (arm (PCon "Some" (PCon "RecPatField" PWild (PVar "fl") PWild (PCon "Some" (PVar "sub")))) () (EApp (EApp (EVar "rewritePat") (EVar "fo")) (EMethodRef "sub"))) (arm (PCon "Some" (PCon "RecPatField" PWild (PVar "fl") (PVar "bid") (PCon "None"))) () (EApp (EApp (EApp (EVar "PVar") (EVar "label")) (EVar "fl")) (EVar "bid"))) (arm (PCon "None") () (EVar "PWild"))))
(DTypeSig false "findRecField" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "RecPatField")) (TyApp (TyCon "Option") (TyCon "RecPatField")))))
(DFunDef false "findRecField" (PWild (PList)) (EVar "None"))
(DFunDef false "findRecField" ((PVar "label") (PCons (PCon "RecPatField" (PVar "l") (PVar "fl") (PVar "bid") (PVar "sub")) (PVar "rest"))) (EIf (EBinOp "==" (EVar "l") (EVar "label")) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EVar "RecPatField") (EVar "l")) (EVar "fl")) (EVar "bid")) (EMethodRef "sub"))) (EIf (EVar "otherwise") (EApp (EApp (EVar "findRecField") (EVar "label")) (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "rewriteRecPatField" (TyFun (TyCon "RecOrders") (TyFun (TyCon "RecPatField") (TyCon "RecPatField"))))
(DFunDef false "rewriteRecPatField" ((PVar "fo") (PCon "RecPatField" (PVar "l") (PVar "fl") (PVar "bid") (PCon "Some" (PVar "sub")))) (EApp (EApp (EApp (EApp (EVar "RecPatField") (EVar "l")) (EVar "fl")) (EVar "bid")) (EApp (EVar "Some") (EApp (EApp (EVar "rewritePat") (EVar "fo")) (EMethodRef "sub")))))
(DFunDef false "rewriteRecPatField" (PWild (PCon "RecPatField" (PVar "l") (PVar "fl") (PVar "bid") (PCon "None"))) (EApp (EApp (EApp (EApp (EVar "RecPatField") (EVar "l")) (EVar "fl")) (EVar "bid")) (EVar "None")))
(DTypeSig true "rewriteProgramRecPats" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyFun (TyCon "CProgram") (TyCon "CProgram"))))
(DFunDef false "rewriteProgramRecPats" ((PVar "orders") (PVar "prog")) (EBlock (DoLet false false (PVar "fo") (EApp (EVar "recOrdersOf") (EVar "orders"))) (DoExpr (EApp (EApp (EApp (EVar "mapProgram") (EApp (EVar "mapBindClauses") (EApp (EVar "rewriteClauseRP") (EVar "fo")))) (EApp (EVar "mapImplClause") (EApp (EVar "rewriteClausePartsRP") (EVar "fo")))) (EVar "prog")))))
(DTypeSig false "rewriteClauseRP" (TyFun (TyCon "RecOrders") (TyFun (TyCon "CClause") (TyCon "CClause"))))
(DFunDef false "rewriteClauseRP" ((PVar "fo") (PCon "CClause" (PVar "pats") (PVar "body"))) (EApp (EApp (EVar "CClause") (EApp (EApp (EMethodRef "map") (EApp (EVar "rewritePat") (EVar "fo"))) (EVar "pats"))) (EApp (EApp (EVar "rewriteExprRP") (EVar "fo")) (EVar "body"))))
(DTypeSig false "rewriteClausePartsRP" (TyFun (TyCon "RecOrders") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "CExpr") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "CExpr"))))))
(DFunDef false "rewriteClausePartsRP" ((PVar "fo") (PVar "pats") (PVar "body")) (ETuple (EApp (EApp (EMethodRef "map") (EApp (EVar "rewritePat") (EVar "fo"))) (EVar "pats")) (EApp (EApp (EVar "rewriteExprRP") (EVar "fo")) (EVar "body"))))
(DTypeSig false "rewriteExprRP" (TyFun (TyCon "RecOrders") (TyFun (TyCon "CExpr") (TyCon "CExpr"))))
(DFunDef false "rewriteExprRP" ((PVar "fo") (PCon "CLam" (PVar "pats") (PVar "body"))) (EApp (EApp (EVar "CLam") (EApp (EApp (EMethodRef "map") (EApp (EVar "rewritePat") (EVar "fo"))) (EVar "pats"))) (EApp (EApp (EVar "rewriteExprRP") (EVar "fo")) (EVar "body"))))
(DFunDef false "rewriteExprRP" ((PVar "fo") (PCon "CLet" (PVar "r") (PVar "pat") (PVar "e1") (PVar "e2"))) (EApp (EApp (EApp (EApp (EVar "CLet") (EVar "r")) (EApp (EApp (EVar "rewritePat") (EVar "fo")) (EVar "pat"))) (EApp (EApp (EVar "rewriteExprRP") (EVar "fo")) (EVar "e1"))) (EApp (EApp (EVar "rewriteExprRP") (EVar "fo")) (EVar "e2"))))
(DFunDef false "rewriteExprRP" ((PVar "fo") (PCon "CLetGroup" (PVar "binds") (PVar "body"))) (EApp (EApp (EVar "CLetGroup") (EApp (EApp (EMethodRef "map") (EApp (EVar "mapBindClauses") (EApp (EVar "rewriteClauseRP") (EVar "fo")))) (EVar "binds"))) (EApp (EApp (EVar "rewriteExprRP") (EVar "fo")) (EVar "body"))))
(DFunDef false "rewriteExprRP" ((PVar "fo") (PCon "CMatch" (PVar "scrut") (PVar "arms"))) (EApp (EApp (EVar "CMatch") (EApp (EApp (EVar "rewriteExprRP") (EVar "fo")) (EVar "scrut"))) (EApp (EApp (EMethodRef "map") (EApp (EVar "rewriteArmRP") (EVar "fo"))) (EVar "arms"))))
(DFunDef false "rewriteExprRP" ((PVar "fo") (PCon "CDecision" (PVar "scrut") (PVar "arms") (PVar "tree"))) (EBlock (DoLet false false (PVar "arms2") (EApp (EApp (EMethodRef "map") (EApp (EVar "rewriteArmRP") (EVar "fo"))) (EVar "arms"))) (DoExpr (EApp (EApp (EApp (EVar "decisionOver") (EApp (EVar "treeFailSite") (EVar "tree"))) (EApp (EApp (EVar "rewriteExprRP") (EVar "fo")) (EVar "scrut"))) (EVar "arms2")))))
(DFunDef false "rewriteExprRP" ((PVar "fo") (PCon "CRecord" (PVar "name") (PVar "fields"))) (EApp (EApp (EApp (EVar "normalizeRecordOrder") (EVar "fo")) (EVar "name")) (EApp (EApp (EMethodRef "map") (EApp (EVar "rewriteFieldRP") (EVar "fo"))) (EVar "fields"))))
(DFunDef false "rewriteExprRP" ((PVar "fo") (PCon "CFieldAccess" (PVar "ex") (PVar "f") (PVar "n") PWild)) (EApp (EApp (EApp (EApp (EVar "stampFieldAccess") (EVar "fo")) (EApp (EApp (EVar "rewriteExprRP") (EVar "fo")) (EVar "ex"))) (EVar "f")) (EVar "n")))
(DFunDef false "rewriteExprRP" ((PVar "fo") (PCon "CRecordUpdate" (PVar "name") (PVar "base") (PVar "fields"))) (EApp (EApp (EApp (EApp (EVar "normalizeRecordUpdate") (EVar "fo")) (EVar "name")) (EApp (EApp (EVar "rewriteExprRP") (EVar "fo")) (EVar "base"))) (EApp (EApp (EMethodRef "map") (EApp (EVar "rewriteFieldRP") (EVar "fo"))) (EVar "fields"))))
(DFunDef false "rewriteExprRP" ((PVar "fo") (PCon "CVariantUpdate" (PVar "con") (PVar "base") (PVar "fields"))) (EApp (EApp (EApp (EApp (EVar "normalizeVariantUpdate") (EVar "fo")) (EVar "con")) (EApp (EApp (EVar "rewriteExprRP") (EVar "fo")) (EVar "base"))) (EApp (EApp (EMethodRef "map") (EApp (EVar "rewriteFieldRP") (EVar "fo"))) (EVar "fields"))))
(DFunDef false "rewriteExprRP" ((PVar "fo") (PCon "CBlock" (PVar "stmts"))) (EApp (EVar "CBlock") (EApp (EApp (EMethodRef "map") (EApp (EVar "rewriteStmtRP") (EVar "fo"))) (EVar "stmts"))))
(DFunDef false "rewriteExprRP" ((PVar "fo") (PAs "e" (POr (PCon "CLit" PWild) (PCon "CVar" PWild PWild) (PCon "CApp" PWild PWild PWild) (PCon "CIf" PWild PWild PWild) (PCon "CBinPrim" PWild PWild PWild PWild PWild) (PCon "CUnOp" PWild PWild PWild PWild) (PCon "CTuple" PWild) (PCon "CList" PWild) (PCon "CArray" PWild) (PCon "CRangeList" PWild PWild PWild) (PCon "CRangeArray" PWild PWild PWild) (PCon "CMethod" PWild PWild) (PCon "CDict" PWild PWild) (PCon "CStatic" PWild)))) (EApp (EApp (EVar "mapChildren") (EApp (EVar "rewriteExprRP") (EVar "fo"))) (EVar "e")))
(DTypeSig false "rewriteArmRP" (TyFun (TyCon "RecOrders") (TyFun (TyCon "CArm") (TyCon "CArm"))))
(DFunDef false "rewriteArmRP" ((PVar "fo") (PCon "CArm" (PVar "pat") (PVar "guards") (PVar "body"))) (EApp (EApp (EApp (EVar "CArm") (EApp (EApp (EVar "rewritePat") (EVar "fo")) (EVar "pat"))) (EApp (EApp (EMethodRef "map") (EApp (EVar "rewriteGuardRP") (EVar "fo"))) (EVar "guards"))) (EApp (EApp (EVar "rewriteExprRP") (EVar "fo")) (EVar "body"))))
(DFunDef false "rewriteArmRP" ((PVar "fo") (PCon "CArmAlt" (PVar "pat") (PVar "guards") (PVar "owner"))) (EApp (EApp (EApp (EVar "CArmAlt") (EApp (EApp (EVar "rewritePat") (EVar "fo")) (EVar "pat"))) (EApp (EApp (EMethodRef "map") (EApp (EVar "rewriteGuardRP") (EVar "fo"))) (EVar "guards"))) (EVar "owner")))
(DTypeSig false "rewriteGuardRP" (TyFun (TyCon "RecOrders") (TyFun (TyCon "CGuard") (TyCon "CGuard"))))
(DFunDef false "rewriteGuardRP" ((PVar "fo") (PCon "CGBool" (PVar "e"))) (EApp (EVar "CGBool") (EApp (EApp (EVar "rewriteExprRP") (EVar "fo")) (EVar "e"))))
(DFunDef false "rewriteGuardRP" ((PVar "fo") (PCon "CGBind" (PVar "p") (PVar "e"))) (EApp (EApp (EVar "CGBind") (EApp (EApp (EVar "rewritePat") (EVar "fo")) (EVar "p"))) (EApp (EApp (EVar "rewriteExprRP") (EVar "fo")) (EVar "e"))))
(DTypeSig false "rewriteStmtRP" (TyFun (TyCon "RecOrders") (TyFun (TyCon "CStmt") (TyCon "CStmt"))))
(DFunDef false "rewriteStmtRP" ((PVar "fo") (PCon "CSLet" (PVar "r") (PVar "pat") (PVar "e"))) (EApp (EApp (EApp (EVar "CSLet") (EVar "r")) (EApp (EApp (EVar "rewritePat") (EVar "fo")) (EVar "pat"))) (EApp (EApp (EVar "rewriteExprRP") (EVar "fo")) (EVar "e"))))
(DFunDef false "rewriteStmtRP" ((PVar "fo") (PAs "stmt" (POr (PCon "CSExpr" PWild) (PCon "CSAssign" PWild PWild)))) (EApp (EApp (EVar "mapStmt") (EApp (EVar "rewriteExprRP") (EVar "fo"))) (EVar "stmt")))
(DTypeSig false "rewriteFieldRP" (TyFun (TyCon "RecOrders") (TyFun (TyCon "CField") (TyCon "CField"))))
(DFunDef false "rewriteFieldRP" ((PVar "fo")) (EApp (EVar "mapField") (EApp (EVar "rewriteExprRP") (EVar "fo"))))
(DData Private "RecOrders" () ((variant "RecOrders" (ConPos (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))) ())
(DTypeSig false "recOrdersOf" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyCon "RecOrders")))
(DFunDef false "recOrdersOf" ((PVar "fo")) (EBlock (DoLet false false (PVar "rev") (EApp (EVar "reverseL") (EVar "fo"))) (DoExpr (EApp (EApp (EVar "RecOrders") (EApp (EApp (EVar "omFromPairs") (EVar "rev")) (EVar "omEmpty"))) (EApp (EApp (EVar "recLabelOwners") (EVar "rev")) (EVar "omEmpty"))))))
(DTypeSig false "recLabelOwners" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "recLabelOwners" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "recLabelOwners" ((PCons (PTuple (PVar "name") (PVar "labels")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "recLabelOwners") (EVar "rest")) (EApp (EApp (EApp (EVar "insertOwner") (ETuple (EVar "name") (EVar "labels"))) (EVar "labels")) (EVar "acc"))))
(DTypeSig false "insertOwner" (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "insertOwner" (PWild (PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "insertOwner" ((PVar "owner") (PCons (PVar "l") (PVar "rest")) (PVar "acc")) (EApp (EApp (EApp (EVar "insertOwner") (EVar "owner")) (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EVar "l")) (EVar "owner")) (EVar "acc"))))
(DTypeSig false "recLabelsOf" (TyFun (TyCon "RecOrders") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "recLabelsOf" ((PCon "RecOrders" (PVar "byName") PWild) (PVar "name")) (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "byName")))
(DTypeSig false "recOwnerOfLabel" (TyFun (TyCon "RecOrders") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "recOwnerOfLabel" ((PCon "RecOrders" PWild (PVar "byLabel")) (PVar "label")) (EApp (EApp (EVar "omLookup") (EVar "label")) (EVar "byLabel")))
(DTypeSig false "resolveRecord" (TyFun (TyCon "RecOrders") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "resolveRecord" ((PVar "fo") (PVar "name") (PVar "label")) (EMatch (EApp (EApp (EVar "recLabelsOf") (EVar "fo")) (EVar "name")) (arm (PCon "Some" (PVar "labels")) () (EIf (EApp (EApp (EVar "contains") (EVar "label")) (EVar "labels")) (EApp (EVar "Some") (ETuple (EVar "name") (EVar "labels"))) (EApp (EApp (EVar "recOwnerOfLabel") (EVar "fo")) (EVar "label")))) (arm (PCon "None") () (EApp (EApp (EVar "recOwnerOfLabel") (EVar "fo")) (EVar "label")))))
(DTypeSig false "labelOrdinal" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Int"))))
(DFunDef false "labelOrdinal" ((PVar "label") (PVar "labels")) (EApp (EApp (EApp (EVar "labelOrdinalFrom") (ELit (LInt 0))) (EVar "label")) (EVar "labels")))
(DTypeSig false "labelOrdinalFrom" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Int")))))
(DFunDef false "labelOrdinalFrom" (PWild PWild (PList)) (EUnOp "-" (ELit (LInt 1))))
(DFunDef false "labelOrdinalFrom" ((PVar "i") (PVar "label") (PCons (PVar "l") (PVar "rest"))) (EIf (EBinOp "==" (EVar "l") (EVar "label")) (EVar "i") (EApp (EApp (EApp (EVar "labelOrdinalFrom") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "label")) (EVar "rest"))))
(DTypeSig false "stampFieldAccess" (TyFun (TyCon "RecOrders") (TyFun (TyCon "CExpr") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "CExpr"))))))
(DFunDef false "stampFieldAccess" ((PVar "fo") (PVar "ex") (PLit (LString "value")) (PVar "n")) (EMatch (EApp (EApp (EVar "recLabelsOf") (EVar "fo")) (EVar "n")) (arm (PCon "Some" (PVar "labels")) ((GBool (EApp (EApp (EVar "contains") (ELit (LString "value"))) (EVar "labels")))) (EApp (EApp (EApp (EApp (EVar "CFieldAccess") (EVar "ex")) (ELit (LString "value"))) (EVar "n")) (EApp (EApp (EVar "labelOrdinal") (ELit (LString "value"))) (EVar "labels")))) (arm PWild () (EApp (EApp (EApp (EApp (EVar "CFieldAccess") (EVar "ex")) (ELit (LString "value"))) (ELit (LString ""))) (EUnOp "-" (ELit (LInt 1)))))))
(DFunDef false "stampFieldAccess" ((PVar "fo") (PVar "ex") (PVar "f") (PVar "n")) (EMatch (EApp (EApp (EApp (EVar "resolveRecord") (EVar "fo")) (EVar "n")) (EVar "f")) (arm (PCon "Some" (PTuple (PVar "name") (PVar "labels"))) () (EApp (EApp (EApp (EApp (EVar "CFieldAccess") (EVar "ex")) (EVar "f")) (EVar "name")) (EApp (EApp (EVar "labelOrdinal") (EVar "f")) (EVar "labels")))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "CFieldAccess") (EVar "ex")) (EVar "f")) (EVar "n")) (EUnOp "-" (ELit (LInt 1)))))))
(DTypeSig false "normalizeRecordOrder" (TyFun (TyCon "RecOrders") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CField")) (TyCon "CExpr")))))
(DFunDef false "normalizeRecordOrder" ((PVar "fo") (PVar "name") (PVar "fields")) (EMatch (EApp (EApp (EVar "recLabelsOf") (EVar "fo")) (EVar "name")) (arm (PCon "None") () (EApp (EApp (EVar "CRecord") (EVar "name")) (EVar "fields"))) (arm (PCon "Some" (PVar "labels")) () (EBlock (DoLet false false (PVar "written") (EApp (EApp (EMethodRef "map") (EVar "cFieldLabel")) (EVar "fields"))) (DoExpr (EIf (EApp (EVar "not") (EApp (EApp (EVar "isPermutationOf") (EVar "written")) (EVar "labels"))) (EApp (EApp (EVar "CRecord") (EVar "name")) (EVar "fields")) (EIf (EBinOp "==" (EVar "written") (EVar "labels")) (EApp (EApp (EVar "CRecord") (EVar "name")) (EApp (EApp (EMethodRef "map") (EApp (EVar "stampField") (EVar "labels"))) (EVar "fields"))) (EApp (EApp (EVar "bindFieldTemps") (EVar "fields")) (EApp (EApp (EVar "CRecord") (EVar "name")) (EApp (EApp (EMethodRef "map") (EApp (EVar "recTempField") (EVar "labels"))) (EVar "labels")))))))))))
(DTypeSig false "normalizeRecordUpdate" (TyFun (TyCon "RecOrders") (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "CField")) (TyCon "CExpr"))))))
(DFunDef false "normalizeRecordUpdate" (PWild (PVar "name") (PVar "base") (PList)) (EApp (EApp (EApp (EVar "CRecordUpdate") (EVar "name")) (EVar "base")) (EListLit)))
(DFunDef false "normalizeRecordUpdate" ((PVar "fo") (PVar "name") (PVar "base") (PAs "fields" (PCons (PCon "CField" (PVar "k0") PWild PWild) PWild))) (EMatch (EApp (EApp (EApp (EVar "resolveRecord") (EVar "fo")) (EVar "name")) (EVar "k0")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "CRecordUpdate") (EVar "name")) (EVar "base")) (EVar "fields"))) (arm (PCon "Some" (PTuple (PVar "rname") (PVar "labels"))) () (EApp (EApp (EApp (EApp (EVar "stampUpdate") (EApp (EVar "CRecordUpdate") (EVar "rname"))) (EVar "labels")) (EVar "base")) (EVar "fields")))))
(DTypeSig false "normalizeVariantUpdate" (TyFun (TyCon "RecOrders") (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "CField")) (TyCon "CExpr"))))))
(DFunDef false "normalizeVariantUpdate" ((PVar "fo") (PVar "con") (PVar "base") (PVar "fields")) (EMatch (EApp (EApp (EVar "recLabelsOf") (EVar "fo")) (EVar "con")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "CVariantUpdate") (EVar "con")) (EVar "base")) (EVar "fields"))) (arm (PCon "Some" (PVar "labels")) () (EApp (EApp (EApp (EApp (EVar "stampUpdate") (EApp (EVar "CVariantUpdate") (EVar "con"))) (EVar "labels")) (EVar "base")) (EVar "fields")))))
(DTypeSig false "stampUpdate" (TyFun (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "CField")) (TyCon "CExpr"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "CField")) (TyCon "CExpr"))))))
(DFunDef false "stampUpdate" ((PVar "mk") (PVar "labels") (PVar "base") (PVar "fields")) (EBlock (DoLet false false (PVar "stamped") (EApp (EApp (EMethodRef "map") (EApp (EVar "stampField") (EVar "labels"))) (EVar "fields"))) (DoExpr (EIf (EApp (EApp (EVar "anyList") (ELam ((PVar "f")) (EBinOp "<" (EApp (EVar "cFieldOrdinal") (EVar "f")) (ELit (LInt 0))))) (EVar "stamped")) (EApp (EApp (EVar "mk") (EVar "base")) (EVar "fields")) (EIf (EApp (EApp (EVar "isSortedBy") (ELam ((PVar "a") (PVar "b")) (EBinOp "<" (EApp (EVar "cFieldOrdinal") (EVar "a")) (EApp (EVar "cFieldOrdinal") (EVar "b"))))) (EVar "stamped")) (EApp (EApp (EVar "mk") (EVar "base")) (EVar "stamped")) (EApp (EApp (EApp (EVar "bindUpdateTemps") (EVar "stamped")) (EApp (EApp (EVar "mk") (EApp (EApp (EVar "CVar") (EVar "updateBaseTemp")) (EVar "AGlobal"))) (EApp (EApp (EMethodRef "map") (EVar "recTempFieldOf")) (EApp (EVar "sortByOrdinal") (EVar "stamped"))))) (EVar "base")))))))
(DTypeSig false "sortByOrdinal" (TyFun (TyApp (TyCon "List") (TyCon "CField")) (TyApp (TyCon "List") (TyCon "CField"))))
(DFunDef false "sortByOrdinal" ((PVar "fs")) (EApp (EApp (EVar "sortBy") (ELam ((PVar "a") (PVar "b")) (EApp (EApp (EMethodRef "compare") (EApp (EVar "cFieldOrdinal") (EVar "a"))) (EApp (EVar "cFieldOrdinal") (EVar "b"))))) (EVar "fs")))
(DTypeSig false "isPermutationOf" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool"))))
(DFunDef false "isPermutationOf" ((PVar "written") (PVar "labels")) (EBinOp "&&" (EBinOp "==" (EApp (EVar "listLen") (EVar "written")) (EApp (EVar "listLen") (EVar "labels"))) (EApp (EApp (EVar "allList") (ELam ((PVar "l")) (EApp (EApp (EVar "contains") (EVar "l")) (EVar "written")))) (EVar "labels"))))
(DTypeSig false "cFieldLabel" (TyFun (TyCon "CField") (TyCon "String")))
(DFunDef false "cFieldLabel" ((PCon "CField" (PVar "k") PWild PWild)) (EVar "k"))
(DTypeSig false "cFieldOrdinal" (TyFun (TyCon "CField") (TyCon "Int")))
(DFunDef false "cFieldOrdinal" ((PCon "CField" PWild (PVar "o") PWild)) (EVar "o"))
(DTypeSig false "stampField" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CField") (TyCon "CField"))))
(DFunDef false "stampField" ((PVar "labels") (PCon "CField" (PVar "k") PWild (PVar "e"))) (EApp (EApp (EApp (EVar "CField") (EVar "k")) (EApp (EApp (EVar "labelOrdinal") (EVar "k")) (EVar "labels"))) (EVar "e")))
(DTypeSig false "recTempName" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "recTempName" ((PVar "label")) (EBinOp "++" (ELit (LString "$rf$")) (EVar "label")))
(DTypeSig false "updateBaseTemp" (TyCon "String"))
(DFunDef false "updateBaseTemp" () (ELit (LString "$rf$base")))
(DTypeSig false "recTempField" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyCon "CField"))))
(DFunDef false "recTempField" ((PVar "labels") (PVar "label")) (EApp (EApp (EApp (EVar "CField") (EVar "label")) (EApp (EApp (EVar "labelOrdinal") (EVar "label")) (EVar "labels"))) (EApp (EApp (EVar "CVar") (EApp (EVar "recTempName") (EVar "label"))) (EVar "AGlobal"))))
(DTypeSig false "recTempFieldOf" (TyFun (TyCon "CField") (TyCon "CField")))
(DFunDef false "recTempFieldOf" ((PCon "CField" (PVar "k") (PVar "o") PWild)) (EApp (EApp (EApp (EVar "CField") (EVar "k")) (EVar "o")) (EApp (EApp (EVar "CVar") (EApp (EVar "recTempName") (EVar "k"))) (EVar "AGlobal"))))
(DTypeSig false "bindFieldTemps" (TyFun (TyApp (TyCon "List") (TyCon "CField")) (TyFun (TyCon "CExpr") (TyCon "CExpr"))))
(DFunDef false "bindFieldTemps" ((PList) (PVar "body")) (EVar "body"))
(DFunDef false "bindFieldTemps" ((PCons (PCon "CField" (PVar "k") PWild (PVar "ex")) (PVar "rest")) (PVar "body")) (EApp (EApp (EApp (EApp (EVar "CLet") (EVar "False")) (EApp (EApp (EApp (EVar "PVar") (EApp (EVar "recTempName") (EVar "k"))) (EVar "unplaced")) (EVar "noBinderId"))) (EVar "ex")) (EApp (EApp (EVar "bindFieldTemps") (EVar "rest")) (EVar "body"))))
(DTypeSig false "bindUpdateTemps" (TyFun (TyApp (TyCon "List") (TyCon "CField")) (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyCon "CExpr")))))
(DFunDef false "bindUpdateTemps" ((PVar "fields") (PVar "body") (PVar "base")) (EApp (EApp (EApp (EApp (EVar "CLet") (EVar "False")) (EApp (EApp (EApp (EVar "PVar") (EVar "updateBaseTemp")) (EVar "unplaced")) (EVar "noBinderId"))) (EVar "base")) (EApp (EApp (EVar "bindFieldTemps") (EVar "fields")) (EVar "body"))))
