# META
source_lines=137
stages=DESUGAR,MARK
# SOURCE
-- An interface's S-expression with its variable ids renamed by first
-- appearance, so that two checks of one module that minted different ids give
-- one text.
--
-- A type variable id and an effect variable id are numbers from two process
-- counters (an authority variable takes its id from the effect counter), and a
-- frozen interface holds them raw (`types/interface_sexp.mdk`): the same module
-- checked after another, or with a body edited, gets other numbers for the same
-- schemes.  What an importer observes of the interface is the schemes up to that
-- renaming.  The nodes that hold an id are listed here by tag and shape; a node
-- this does not know keeps its numbers, so the text of an interface with such a
-- node differs between two checks and is never equal by accident of renaming.

import support.ordmap.{OrdMap, omEmpty, omInsert, omLookup}
import support.sexp_value.{SExp(..)}

-- The tag of a list of effect-counter ids that has no node of its own in the
-- file format.  No name a program declares starts with `#`.
export
effIdsTag : String
effIdsTag = "#eids"

-- The ids renamed so far in one namespace, and how many.
data Renamed = Renamed (OrdMap String) Int

-- [tree] with each type variable id written `t<n>` and each effect or
-- authority variable id `e<n>`, numbered in the order the walk meets them.
export
canonicalIds : SExp -> SExp
canonicalIds tree =
  let ty = Ref (Renamed omEmpty 0)
  let eff = Ref (Renamed omEmpty 0)
  canon ty eff tree

canon : Ref Renamed -> Ref Renamed -> SExp -> SExp
canon _ _ (SAtom text) = SAtom text
canon ty eff (SList ((SAtom tag) :: fields)) = match idNode ty eff tag fields
  Some renamed => SList (SAtom tag :: renamed)
  None => SList (SAtom tag :: canonEach ty eff fields)
canon ty eff (SList items) = SList (canonEach ty eff items)

-- The fields of a node tagged [tag] that holds ids, renamed; `None` for any
-- other node, and for one whose shape is not the tag's.
idNode : Ref Renamed -> Ref Renamed -> String -> List SExp -> Option (List SExp)
idNode ty _ "tv" [SAtom id, lvl]
  | isId id = Some [named ty "t" id, lvl]
idNode _ eff "ev" [SAtom id, lvl]
  | isId id = Some [named eff "e" id, lvl]
idNode ty eff "ej" [SAtom id, lvl, members]
  | isId id =
    let name = named eff "e" id
    Some [name, lvl, canon ty eff members]
idNode ty eff "el" [SAtom id, row]
  | isId id =
    let name = named eff "e" id
    Some [name, canon ty eff row]
idNode ty eff "av" [SAtom id, lvl, top, pat, name]
  | isId id =
    let renamed = named eff "e" id
    Some [renamed, lvl, canon ty eff top, pat, name]
idNode ty eff "forall" [SList ids, SList effs, SList auths, residuals, row, t]
  | allIds ids && allIds effs && allIds auths =
    let tyIds = renameAll ty "t" ids
    let effIds = renameAll eff "e" effs
    let authIds = renameAll eff "e" auths
    Some (tyIds :: effIds :: authIds :: canonEach ty eff [residuals, row, t])
idNode ty eff "obl" [iface, SList ids, args]
  | allIds ids =
    let tyIds = renameAll ty "t" ids
    Some [iface, tyIds, canon ty eff args]
idNode ty eff "record" [SList ids, SList auths, result, fields, index]
  | allIds ids && allIds auths =
    let tyIds = renameAll ty "t" ids
    let authIds = renameAll eff "e" auths
    Some (tyIds :: authIds :: canonEach ty eff [result, fields, index])
idNode ty eff "slot" [iface, args, SList ids]
  | allIds ids =
    let known = canon ty eff args
    Some [iface, known, renameAll ty "t" ids]
idNode ty eff "mslot" [slot, positions, SList rows, SList auths]
  | allIds rows && allIds auths =
    let predicate = canon ty eff slot
    let rowIds = renameAll eff "e" rows
    Some [predicate, positions, rowIds, renameAll eff "e" auths]
idNode _ eff tag [SList ids]
  | tag == effIdsTag && allIds ids = Some [renameAll eff "e" ids]
idNode _ _ _ _ = None

-- [items] in order: a rename depends on what came before it.
canonEach : Ref Renamed -> Ref Renamed -> List SExp -> List SExp
canonEach ty eff items = go items
  where
    go [] = []
    go (item :: rest) =
      let first = canon ty eff item
      first :: go rest

renameAll : Ref Renamed -> String -> List SExp -> SExp
renameAll seen prefix ids = SList (renameEach seen prefix ids)

renameEach : Ref Renamed -> String -> List SExp -> List SExp
renameEach seen prefix items = go items
  where
    go [] = []
    go ((SAtom id) :: rest) =
      let first = named seen prefix id
      first :: go rest
    go (other :: rest) = other :: go rest

-- The name of the raw id [id] in [seen]'s namespace, a new one at its first
-- appearance.  A negative number is not an id but a mark, and stays.
named : Ref Renamed -> String -> String -> SExp
named seen prefix id =
  let (Renamed known next) = !seen
  if isMark id then
    SAtom id
  else match omLookup id known
    Some name => SAtom name
    None =>
      let name = prefix ++ intToString next
      seen := Renamed (omInsert id name known) (next + 1)
      SAtom name

isId : String -> Bool
isId text = isSome (stringToInt text)

isMark : String -> Bool
isMark text = match stringToInt text
  Some n => n < 0
  None => False

allIds : List SExp -> Bool
allIds items = all isIdAtom items

isIdAtom : SExp -> Bool
isIdAtom (SAtom text) = isId text
isIdAtom (SList _) = False
# DESUGAR
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omInsert" false) (mem "omLookup" false))))
(DUse false (UseGroup ("support" "sexp_value") ((mem "SExp" true))))
(DTypeSig true "effIdsTag" (TyCon "String"))
(DFunDef false "effIdsTag" () (ELit (LString "#eids")))
(DData Private "Renamed" () ((variant "Renamed" (ConPos (TyApp (TyCon "OrdMap") (TyCon "String")) (TyCon "Int")))) ())
(DTypeSig true "canonicalIds" (TyFun (TyCon "SExp") (TyCon "SExp")))
(DFunDef false "canonicalIds" ((PVar "tree")) (EBlock (DoLet false false (PVar "ty") (EApp (EVar "Ref") (EApp (EApp (EVar "Renamed") (EVar "omEmpty")) (ELit (LInt 0))))) (DoLet false false (PVar "eff") (EApp (EVar "Ref") (EApp (EApp (EVar "Renamed") (EVar "omEmpty")) (ELit (LInt 0))))) (DoExpr (EApp (EApp (EApp (EVar "canon") (EVar "ty")) (EVar "eff")) (EVar "tree")))))
(DTypeSig false "canon" (TyFun (TyApp (TyCon "Ref") (TyCon "Renamed")) (TyFun (TyApp (TyCon "Ref") (TyCon "Renamed")) (TyFun (TyCon "SExp") (TyCon "SExp")))))
(DFunDef false "canon" (PWild PWild (PCon "SAtom" (PVar "text"))) (EApp (EVar "SAtom") (EVar "text")))
(DFunDef false "canon" ((PVar "ty") (PVar "eff") (PCon "SList" (PCons (PCon "SAtom" (PVar "tag")) (PVar "fields")))) (EMatch (EApp (EApp (EApp (EApp (EVar "idNode") (EVar "ty")) (EVar "eff")) (EVar "tag")) (EVar "fields")) (arm (PCon "Some" (PVar "renamed")) () (EApp (EVar "SList") (EBinOp "::" (EApp (EVar "SAtom") (EVar "tag")) (EVar "renamed")))) (arm (PCon "None") () (EApp (EVar "SList") (EBinOp "::" (EApp (EVar "SAtom") (EVar "tag")) (EApp (EApp (EApp (EVar "canonEach") (EVar "ty")) (EVar "eff")) (EVar "fields")))))))
(DFunDef false "canon" ((PVar "ty") (PVar "eff") (PCon "SList" (PVar "items"))) (EApp (EVar "SList") (EApp (EApp (EApp (EVar "canonEach") (EVar "ty")) (EVar "eff")) (EVar "items"))))
(DTypeSig false "idNode" (TyFun (TyApp (TyCon "Ref") (TyCon "Renamed")) (TyFun (TyApp (TyCon "Ref") (TyCon "Renamed")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "SExp")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "SExp"))))))))
(DFunDef false "idNode" ((PVar "ty") PWild (PLit (LString "tv")) (PList (PCon "SAtom" (PVar "id")) (PVar "lvl"))) (EIf (EApp (EVar "isId") (EVar "id")) (EApp (EVar "Some") (EListLit (EApp (EApp (EApp (EVar "named") (EVar "ty")) (ELit (LString "t"))) (EVar "id")) (EVar "lvl"))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "idNode" (PWild (PVar "eff") (PLit (LString "ev")) (PList (PCon "SAtom" (PVar "id")) (PVar "lvl"))) (EIf (EApp (EVar "isId") (EVar "id")) (EApp (EVar "Some") (EListLit (EApp (EApp (EApp (EVar "named") (EVar "eff")) (ELit (LString "e"))) (EVar "id")) (EVar "lvl"))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "idNode" ((PVar "ty") (PVar "eff") (PLit (LString "ej")) (PList (PCon "SAtom" (PVar "id")) (PVar "lvl") (PVar "members"))) (EIf (EApp (EVar "isId") (EVar "id")) (EBlock (DoLet false false (PVar "name") (EApp (EApp (EApp (EVar "named") (EVar "eff")) (ELit (LString "e"))) (EVar "id"))) (DoExpr (EApp (EVar "Some") (EListLit (EVar "name") (EVar "lvl") (EApp (EApp (EApp (EVar "canon") (EVar "ty")) (EVar "eff")) (EVar "members")))))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "idNode" ((PVar "ty") (PVar "eff") (PLit (LString "el")) (PList (PCon "SAtom" (PVar "id")) (PVar "row"))) (EIf (EApp (EVar "isId") (EVar "id")) (EBlock (DoLet false false (PVar "name") (EApp (EApp (EApp (EVar "named") (EVar "eff")) (ELit (LString "e"))) (EVar "id"))) (DoExpr (EApp (EVar "Some") (EListLit (EVar "name") (EApp (EApp (EApp (EVar "canon") (EVar "ty")) (EVar "eff")) (EVar "row")))))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "idNode" ((PVar "ty") (PVar "eff") (PLit (LString "av")) (PList (PCon "SAtom" (PVar "id")) (PVar "lvl") (PVar "top") (PVar "pat") (PVar "name"))) (EIf (EApp (EVar "isId") (EVar "id")) (EBlock (DoLet false false (PVar "renamed") (EApp (EApp (EApp (EVar "named") (EVar "eff")) (ELit (LString "e"))) (EVar "id"))) (DoExpr (EApp (EVar "Some") (EListLit (EVar "renamed") (EVar "lvl") (EApp (EApp (EApp (EVar "canon") (EVar "ty")) (EVar "eff")) (EVar "top")) (EVar "pat") (EVar "name"))))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "idNode" ((PVar "ty") (PVar "eff") (PLit (LString "forall")) (PList (PCon "SList" (PVar "ids")) (PCon "SList" (PVar "effs")) (PCon "SList" (PVar "auths")) (PVar "residuals") (PVar "row") (PVar "t"))) (EIf (EBinOp "&&" (EBinOp "&&" (EApp (EVar "allIds") (EVar "ids")) (EApp (EVar "allIds") (EVar "effs"))) (EApp (EVar "allIds") (EVar "auths"))) (EBlock (DoLet false false (PVar "tyIds") (EApp (EApp (EApp (EVar "renameAll") (EVar "ty")) (ELit (LString "t"))) (EVar "ids"))) (DoLet false false (PVar "effIds") (EApp (EApp (EApp (EVar "renameAll") (EVar "eff")) (ELit (LString "e"))) (EVar "effs"))) (DoLet false false (PVar "authIds") (EApp (EApp (EApp (EVar "renameAll") (EVar "eff")) (ELit (LString "e"))) (EVar "auths"))) (DoExpr (EApp (EVar "Some") (EBinOp "::" (EVar "tyIds") (EBinOp "::" (EVar "effIds") (EBinOp "::" (EVar "authIds") (EApp (EApp (EApp (EVar "canonEach") (EVar "ty")) (EVar "eff")) (EListLit (EVar "residuals") (EVar "row") (EVar "t"))))))))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "idNode" ((PVar "ty") (PVar "eff") (PLit (LString "obl")) (PList (PVar "iface") (PCon "SList" (PVar "ids")) (PVar "args"))) (EIf (EApp (EVar "allIds") (EVar "ids")) (EBlock (DoLet false false (PVar "tyIds") (EApp (EApp (EApp (EVar "renameAll") (EVar "ty")) (ELit (LString "t"))) (EVar "ids"))) (DoExpr (EApp (EVar "Some") (EListLit (EVar "iface") (EVar "tyIds") (EApp (EApp (EApp (EVar "canon") (EVar "ty")) (EVar "eff")) (EVar "args")))))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "idNode" ((PVar "ty") (PVar "eff") (PLit (LString "record")) (PList (PCon "SList" (PVar "ids")) (PCon "SList" (PVar "auths")) (PVar "result") (PVar "fields") (PVar "index"))) (EIf (EBinOp "&&" (EApp (EVar "allIds") (EVar "ids")) (EApp (EVar "allIds") (EVar "auths"))) (EBlock (DoLet false false (PVar "tyIds") (EApp (EApp (EApp (EVar "renameAll") (EVar "ty")) (ELit (LString "t"))) (EVar "ids"))) (DoLet false false (PVar "authIds") (EApp (EApp (EApp (EVar "renameAll") (EVar "eff")) (ELit (LString "e"))) (EVar "auths"))) (DoExpr (EApp (EVar "Some") (EBinOp "::" (EVar "tyIds") (EBinOp "::" (EVar "authIds") (EApp (EApp (EApp (EVar "canonEach") (EVar "ty")) (EVar "eff")) (EListLit (EVar "result") (EVar "fields") (EVar "index")))))))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "idNode" ((PVar "ty") (PVar "eff") (PLit (LString "slot")) (PList (PVar "iface") (PVar "args") (PCon "SList" (PVar "ids")))) (EIf (EApp (EVar "allIds") (EVar "ids")) (EBlock (DoLet false false (PVar "known") (EApp (EApp (EApp (EVar "canon") (EVar "ty")) (EVar "eff")) (EVar "args"))) (DoExpr (EApp (EVar "Some") (EListLit (EVar "iface") (EVar "known") (EApp (EApp (EApp (EVar "renameAll") (EVar "ty")) (ELit (LString "t"))) (EVar "ids")))))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "idNode" ((PVar "ty") (PVar "eff") (PLit (LString "mslot")) (PList (PVar "slot") (PVar "positions") (PCon "SList" (PVar "rows")) (PCon "SList" (PVar "auths")))) (EIf (EBinOp "&&" (EApp (EVar "allIds") (EVar "rows")) (EApp (EVar "allIds") (EVar "auths"))) (EBlock (DoLet false false (PVar "predicate") (EApp (EApp (EApp (EVar "canon") (EVar "ty")) (EVar "eff")) (EVar "slot"))) (DoLet false false (PVar "rowIds") (EApp (EApp (EApp (EVar "renameAll") (EVar "eff")) (ELit (LString "e"))) (EVar "rows"))) (DoExpr (EApp (EVar "Some") (EListLit (EVar "predicate") (EVar "positions") (EVar "rowIds") (EApp (EApp (EApp (EVar "renameAll") (EVar "eff")) (ELit (LString "e"))) (EVar "auths")))))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "idNode" (PWild (PVar "eff") (PVar "tag") (PList (PCon "SList" (PVar "ids")))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "tag") (EVar "effIdsTag")) (EApp (EVar "allIds") (EVar "ids"))) (EApp (EVar "Some") (EListLit (EApp (EApp (EApp (EVar "renameAll") (EVar "eff")) (ELit (LString "e"))) (EVar "ids")))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "idNode" (PWild PWild PWild PWild) (EVar "None"))
(DTypeSig false "canonEach" (TyFun (TyApp (TyCon "Ref") (TyCon "Renamed")) (TyFun (TyApp (TyCon "Ref") (TyCon "Renamed")) (TyFun (TyApp (TyCon "List") (TyCon "SExp")) (TyApp (TyCon "List") (TyCon "SExp"))))))
(DFunDef false "canonEach" ((PVar "ty") (PVar "eff") (PVar "items")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PVar "item") (PVar "rest"))) (EBlock (DoLet false false (PVar "first") (EApp (EApp (EApp (EVar "canon") (EVar "ty")) (EVar "eff")) (EVar "item"))) (DoExpr (EBinOp "::" (EVar "first") (EApp (EVar "go") (EVar "rest")))))))) (EApp (EVar "go") (EVar "items"))))
(DTypeSig false "renameAll" (TyFun (TyApp (TyCon "Ref") (TyCon "Renamed")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "SExp")) (TyCon "SExp")))))
(DFunDef false "renameAll" ((PVar "seen") (PVar "prefix") (PVar "ids")) (EApp (EVar "SList") (EApp (EApp (EApp (EVar "renameEach") (EVar "seen")) (EVar "prefix")) (EVar "ids"))))
(DTypeSig false "renameEach" (TyFun (TyApp (TyCon "Ref") (TyCon "Renamed")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "SExp")) (TyApp (TyCon "List") (TyCon "SExp"))))))
(DFunDef false "renameEach" ((PVar "seen") (PVar "prefix") (PVar "items")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PCon "SAtom" (PVar "id")) (PVar "rest"))) (EBlock (DoLet false false (PVar "first") (EApp (EApp (EApp (EVar "named") (EVar "seen")) (EVar "prefix")) (EVar "id"))) (DoExpr (EBinOp "::" (EVar "first") (EApp (EVar "go") (EVar "rest")))))) (clause ((PCons (PVar "other") (PVar "rest"))) (EBinOp "::" (EVar "other") (EApp (EVar "go") (EVar "rest")))))) (EApp (EVar "go") (EVar "items"))))
(DTypeSig false "named" (TyFun (TyApp (TyCon "Ref") (TyCon "Renamed")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "SExp")))))
(DFunDef false "named" ((PVar "seen") (PVar "prefix") (PVar "id")) (EBlock (DoLet false false (PCon "Renamed" (PVar "known") (PVar "next")) (EUnOp "!" (EVar "seen"))) (DoExpr (EIf (EApp (EVar "isMark") (EVar "id")) (EApp (EVar "SAtom") (EVar "id")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "id")) (EVar "known")) (arm (PCon "Some" (PVar "name")) () (EApp (EVar "SAtom") (EVar "name"))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "name") (EBinOp "++" (EVar "prefix") (EApp (EVar "intToString") (EVar "next")))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "seen")) (EApp (EApp (EVar "Renamed") (EApp (EApp (EApp (EVar "omInsert") (EVar "id")) (EVar "name")) (EVar "known"))) (EBinOp "+" (EVar "next") (ELit (LInt 1)))))) (DoExpr (EApp (EVar "SAtom") (EVar "name"))))))))))
(DTypeSig false "isId" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isId" ((PVar "text")) (EApp (EVar "isSome") (EApp (EVar "stringToInt") (EVar "text"))))
(DTypeSig false "isMark" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isMark" ((PVar "text")) (EMatch (EApp (EVar "stringToInt") (EVar "text")) (arm (PCon "Some" (PVar "n")) () (EBinOp "<" (EVar "n") (ELit (LInt 0)))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "allIds" (TyFun (TyApp (TyCon "List") (TyCon "SExp")) (TyCon "Bool")))
(DFunDef false "allIds" ((PVar "items")) (EApp (EApp (EVar "all") (EVar "isIdAtom")) (EVar "items")))
(DTypeSig false "isIdAtom" (TyFun (TyCon "SExp") (TyCon "Bool")))
(DFunDef false "isIdAtom" ((PCon "SAtom" (PVar "text"))) (EApp (EVar "isId") (EVar "text")))
(DFunDef false "isIdAtom" ((PCon "SList" PWild)) (EVar "False"))
# MARK
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omInsert" false) (mem "omLookup" false))))
(DUse false (UseGroup ("support" "sexp_value") ((mem "SExp" true))))
(DTypeSig true "effIdsTag" (TyCon "String"))
(DFunDef false "effIdsTag" () (ELit (LString "#eids")))
(DData Private "Renamed" () ((variant "Renamed" (ConPos (TyApp (TyCon "OrdMap") (TyCon "String")) (TyCon "Int")))) ())
(DTypeSig true "canonicalIds" (TyFun (TyCon "SExp") (TyCon "SExp")))
(DFunDef false "canonicalIds" ((PVar "tree")) (EBlock (DoLet false false (PVar "ty") (EApp (EVar "Ref") (EApp (EApp (EVar "Renamed") (EVar "omEmpty")) (ELit (LInt 0))))) (DoLet false false (PVar "eff") (EApp (EVar "Ref") (EApp (EApp (EVar "Renamed") (EVar "omEmpty")) (ELit (LInt 0))))) (DoExpr (EApp (EApp (EApp (EVar "canon") (EVar "ty")) (EVar "eff")) (EVar "tree")))))
(DTypeSig false "canon" (TyFun (TyApp (TyCon "Ref") (TyCon "Renamed")) (TyFun (TyApp (TyCon "Ref") (TyCon "Renamed")) (TyFun (TyCon "SExp") (TyCon "SExp")))))
(DFunDef false "canon" (PWild PWild (PCon "SAtom" (PVar "text"))) (EApp (EVar "SAtom") (EVar "text")))
(DFunDef false "canon" ((PVar "ty") (PVar "eff") (PCon "SList" (PCons (PCon "SAtom" (PVar "tag")) (PVar "fields")))) (EMatch (EApp (EApp (EApp (EApp (EVar "idNode") (EVar "ty")) (EVar "eff")) (EVar "tag")) (EVar "fields")) (arm (PCon "Some" (PVar "renamed")) () (EApp (EVar "SList") (EBinOp "::" (EApp (EVar "SAtom") (EVar "tag")) (EVar "renamed")))) (arm (PCon "None") () (EApp (EVar "SList") (EBinOp "::" (EApp (EVar "SAtom") (EVar "tag")) (EApp (EApp (EApp (EVar "canonEach") (EVar "ty")) (EVar "eff")) (EVar "fields")))))))
(DFunDef false "canon" ((PVar "ty") (PVar "eff") (PCon "SList" (PVar "items"))) (EApp (EVar "SList") (EApp (EApp (EApp (EVar "canonEach") (EVar "ty")) (EVar "eff")) (EVar "items"))))
(DTypeSig false "idNode" (TyFun (TyApp (TyCon "Ref") (TyCon "Renamed")) (TyFun (TyApp (TyCon "Ref") (TyCon "Renamed")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "SExp")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "SExp"))))))))
(DFunDef false "idNode" ((PVar "ty") PWild (PLit (LString "tv")) (PList (PCon "SAtom" (PVar "id")) (PVar "lvl"))) (EIf (EApp (EVar "isId") (EVar "id")) (EApp (EVar "Some") (EListLit (EApp (EApp (EApp (EVar "named") (EVar "ty")) (ELit (LString "t"))) (EVar "id")) (EVar "lvl"))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "idNode" (PWild (PVar "eff") (PLit (LString "ev")) (PList (PCon "SAtom" (PVar "id")) (PVar "lvl"))) (EIf (EApp (EVar "isId") (EVar "id")) (EApp (EVar "Some") (EListLit (EApp (EApp (EApp (EVar "named") (EVar "eff")) (ELit (LString "e"))) (EVar "id")) (EVar "lvl"))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "idNode" ((PVar "ty") (PVar "eff") (PLit (LString "ej")) (PList (PCon "SAtom" (PVar "id")) (PVar "lvl") (PVar "members"))) (EIf (EApp (EVar "isId") (EVar "id")) (EBlock (DoLet false false (PVar "name") (EApp (EApp (EApp (EVar "named") (EVar "eff")) (ELit (LString "e"))) (EVar "id"))) (DoExpr (EApp (EVar "Some") (EListLit (EVar "name") (EVar "lvl") (EApp (EApp (EApp (EVar "canon") (EVar "ty")) (EVar "eff")) (EVar "members")))))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "idNode" ((PVar "ty") (PVar "eff") (PLit (LString "el")) (PList (PCon "SAtom" (PVar "id")) (PVar "row"))) (EIf (EApp (EVar "isId") (EVar "id")) (EBlock (DoLet false false (PVar "name") (EApp (EApp (EApp (EVar "named") (EVar "eff")) (ELit (LString "e"))) (EVar "id"))) (DoExpr (EApp (EVar "Some") (EListLit (EVar "name") (EApp (EApp (EApp (EVar "canon") (EVar "ty")) (EVar "eff")) (EVar "row")))))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "idNode" ((PVar "ty") (PVar "eff") (PLit (LString "av")) (PList (PCon "SAtom" (PVar "id")) (PVar "lvl") (PVar "top") (PVar "pat") (PVar "name"))) (EIf (EApp (EVar "isId") (EVar "id")) (EBlock (DoLet false false (PVar "renamed") (EApp (EApp (EApp (EVar "named") (EVar "eff")) (ELit (LString "e"))) (EVar "id"))) (DoExpr (EApp (EVar "Some") (EListLit (EVar "renamed") (EVar "lvl") (EApp (EApp (EApp (EVar "canon") (EVar "ty")) (EVar "eff")) (EVar "top")) (EVar "pat") (EVar "name"))))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "idNode" ((PVar "ty") (PVar "eff") (PLit (LString "forall")) (PList (PCon "SList" (PVar "ids")) (PCon "SList" (PVar "effs")) (PCon "SList" (PVar "auths")) (PVar "residuals") (PVar "row") (PVar "t"))) (EIf (EBinOp "&&" (EBinOp "&&" (EApp (EVar "allIds") (EVar "ids")) (EApp (EVar "allIds") (EVar "effs"))) (EApp (EVar "allIds") (EVar "auths"))) (EBlock (DoLet false false (PVar "tyIds") (EApp (EApp (EApp (EVar "renameAll") (EVar "ty")) (ELit (LString "t"))) (EVar "ids"))) (DoLet false false (PVar "effIds") (EApp (EApp (EApp (EVar "renameAll") (EVar "eff")) (ELit (LString "e"))) (EVar "effs"))) (DoLet false false (PVar "authIds") (EApp (EApp (EApp (EVar "renameAll") (EVar "eff")) (ELit (LString "e"))) (EVar "auths"))) (DoExpr (EApp (EVar "Some") (EBinOp "::" (EVar "tyIds") (EBinOp "::" (EVar "effIds") (EBinOp "::" (EVar "authIds") (EApp (EApp (EApp (EVar "canonEach") (EVar "ty")) (EVar "eff")) (EListLit (EVar "residuals") (EVar "row") (EVar "t"))))))))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "idNode" ((PVar "ty") (PVar "eff") (PLit (LString "obl")) (PList (PVar "iface") (PCon "SList" (PVar "ids")) (PVar "args"))) (EIf (EApp (EVar "allIds") (EVar "ids")) (EBlock (DoLet false false (PVar "tyIds") (EApp (EApp (EApp (EVar "renameAll") (EVar "ty")) (ELit (LString "t"))) (EVar "ids"))) (DoExpr (EApp (EVar "Some") (EListLit (EVar "iface") (EVar "tyIds") (EApp (EApp (EApp (EVar "canon") (EVar "ty")) (EVar "eff")) (EVar "args")))))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "idNode" ((PVar "ty") (PVar "eff") (PLit (LString "record")) (PList (PCon "SList" (PVar "ids")) (PCon "SList" (PVar "auths")) (PVar "result") (PVar "fields") (PVar "index"))) (EIf (EBinOp "&&" (EApp (EVar "allIds") (EVar "ids")) (EApp (EVar "allIds") (EVar "auths"))) (EBlock (DoLet false false (PVar "tyIds") (EApp (EApp (EApp (EVar "renameAll") (EVar "ty")) (ELit (LString "t"))) (EVar "ids"))) (DoLet false false (PVar "authIds") (EApp (EApp (EApp (EVar "renameAll") (EVar "eff")) (ELit (LString "e"))) (EVar "auths"))) (DoExpr (EApp (EVar "Some") (EBinOp "::" (EVar "tyIds") (EBinOp "::" (EVar "authIds") (EApp (EApp (EApp (EVar "canonEach") (EVar "ty")) (EVar "eff")) (EListLit (EVar "result") (EVar "fields") (EMethodRef "index")))))))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "idNode" ((PVar "ty") (PVar "eff") (PLit (LString "slot")) (PList (PVar "iface") (PVar "args") (PCon "SList" (PVar "ids")))) (EIf (EApp (EVar "allIds") (EVar "ids")) (EBlock (DoLet false false (PVar "known") (EApp (EApp (EApp (EVar "canon") (EVar "ty")) (EVar "eff")) (EVar "args"))) (DoExpr (EApp (EVar "Some") (EListLit (EVar "iface") (EVar "known") (EApp (EApp (EApp (EVar "renameAll") (EVar "ty")) (ELit (LString "t"))) (EVar "ids")))))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "idNode" ((PVar "ty") (PVar "eff") (PLit (LString "mslot")) (PList (PVar "slot") (PVar "positions") (PCon "SList" (PVar "rows")) (PCon "SList" (PVar "auths")))) (EIf (EBinOp "&&" (EApp (EVar "allIds") (EVar "rows")) (EApp (EVar "allIds") (EVar "auths"))) (EBlock (DoLet false false (PVar "predicate") (EApp (EApp (EApp (EVar "canon") (EVar "ty")) (EVar "eff")) (EVar "slot"))) (DoLet false false (PVar "rowIds") (EApp (EApp (EApp (EVar "renameAll") (EVar "eff")) (ELit (LString "e"))) (EVar "rows"))) (DoExpr (EApp (EVar "Some") (EListLit (EVar "predicate") (EVar "positions") (EVar "rowIds") (EApp (EApp (EApp (EVar "renameAll") (EVar "eff")) (ELit (LString "e"))) (EVar "auths")))))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "idNode" (PWild (PVar "eff") (PVar "tag") (PList (PCon "SList" (PVar "ids")))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "tag") (EVar "effIdsTag")) (EApp (EVar "allIds") (EVar "ids"))) (EApp (EVar "Some") (EListLit (EApp (EApp (EApp (EVar "renameAll") (EVar "eff")) (ELit (LString "e"))) (EVar "ids")))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "idNode" (PWild PWild PWild PWild) (EVar "None"))
(DTypeSig false "canonEach" (TyFun (TyApp (TyCon "Ref") (TyCon "Renamed")) (TyFun (TyApp (TyCon "Ref") (TyCon "Renamed")) (TyFun (TyApp (TyCon "List") (TyCon "SExp")) (TyApp (TyCon "List") (TyCon "SExp"))))))
(DFunDef false "canonEach" ((PVar "ty") (PVar "eff") (PVar "items")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PVar "item") (PVar "rest"))) (EBlock (DoLet false false (PVar "first") (EApp (EApp (EApp (EVar "canon") (EVar "ty")) (EVar "eff")) (EVar "item"))) (DoExpr (EBinOp "::" (EVar "first") (EApp (EVar "go") (EVar "rest")))))))) (EApp (EVar "go") (EVar "items"))))
(DTypeSig false "renameAll" (TyFun (TyApp (TyCon "Ref") (TyCon "Renamed")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "SExp")) (TyCon "SExp")))))
(DFunDef false "renameAll" ((PVar "seen") (PVar "prefix") (PVar "ids")) (EApp (EVar "SList") (EApp (EApp (EApp (EVar "renameEach") (EVar "seen")) (EVar "prefix")) (EVar "ids"))))
(DTypeSig false "renameEach" (TyFun (TyApp (TyCon "Ref") (TyCon "Renamed")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "SExp")) (TyApp (TyCon "List") (TyCon "SExp"))))))
(DFunDef false "renameEach" ((PVar "seen") (PVar "prefix") (PVar "items")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PCon "SAtom" (PVar "id")) (PVar "rest"))) (EBlock (DoLet false false (PVar "first") (EApp (EApp (EApp (EVar "named") (EVar "seen")) (EVar "prefix")) (EVar "id"))) (DoExpr (EBinOp "::" (EVar "first") (EApp (EVar "go") (EVar "rest")))))) (clause ((PCons (PVar "other") (PVar "rest"))) (EBinOp "::" (EVar "other") (EApp (EVar "go") (EVar "rest")))))) (EApp (EVar "go") (EVar "items"))))
(DTypeSig false "named" (TyFun (TyApp (TyCon "Ref") (TyCon "Renamed")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "SExp")))))
(DFunDef false "named" ((PVar "seen") (PVar "prefix") (PVar "id")) (EBlock (DoLet false false (PCon "Renamed" (PVar "known") (PVar "next")) (EUnOp "!" (EVar "seen"))) (DoExpr (EIf (EApp (EVar "isMark") (EVar "id")) (EApp (EVar "SAtom") (EVar "id")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "id")) (EVar "known")) (arm (PCon "Some" (PVar "name")) () (EApp (EVar "SAtom") (EVar "name"))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "name") (EBinOp "++" (EVar "prefix") (EApp (EVar "intToString") (EVar "next")))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "seen")) (EApp (EApp (EVar "Renamed") (EApp (EApp (EApp (EVar "omInsert") (EVar "id")) (EVar "name")) (EVar "known"))) (EBinOp "+" (EVar "next") (ELit (LInt 1)))))) (DoExpr (EApp (EVar "SAtom") (EVar "name"))))))))))
(DTypeSig false "isId" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isId" ((PVar "text")) (EApp (EVar "isSome") (EApp (EVar "stringToInt") (EVar "text"))))
(DTypeSig false "isMark" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isMark" ((PVar "text")) (EMatch (EApp (EVar "stringToInt") (EVar "text")) (arm (PCon "Some" (PVar "n")) () (EBinOp "<" (EVar "n") (ELit (LInt 0)))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "allIds" (TyFun (TyApp (TyCon "List") (TyCon "SExp")) (TyCon "Bool")))
(DFunDef false "allIds" ((PVar "items")) (EApp (EApp (EDictApp "all") (EVar "isIdAtom")) (EVar "items")))
(DTypeSig false "isIdAtom" (TyFun (TyCon "SExp") (TyCon "Bool")))
(DFunDef false "isIdAtom" ((PCon "SAtom" (PVar "text"))) (EApp (EVar "isId") (EVar "text")))
(DFunDef false "isIdAtom" ((PCon "SList" PWild)) (EVar "False"))
