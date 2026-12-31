# META
source_lines=179
stages=DESUGAR,MARK
# SOURCE
-- The names a Core program holds: those a lowering could have asked other units for a
-- row of, and those of the constructors, records and fields it was lowered against.

import frontend.ast.{Pat(..), RecPatField(..)}
import ir.core_ir.{
  CArm(..), CBind(..), CClause(..), CExpr(..), CField(..), CGuard(..),
  CStmt(..), CImplEntry(..), CProgram(..), entryParts, LinkedUnfolding(..),
  UnfoldTarget(..)
}
import ir.core_opt_unfold.{tableHeadNames}
import ir.core_walk.{foldExpr}
import hash_map.{HashMap, new, get, insertInPlace, keys as hashKeys}
import list.{sort}

import tools.unit_read_keys.{isCopyName, isOwnedName, bareName, capital}

-- The Core names of other modules, and the names of copies a pass made, that
-- the lowering of a unit could have read a row or an emitter fact of.  Every reader
-- of those asks by a name its program holds, so they are the names the unit's program held before the
-- passes, after the optimising ones and at the end ([programs]), those in the
-- bodies of other units it read ([binds], [entries]), the binders the renaming
-- pass asked about ([binders]), and the head of each unfolding, of those the
-- unit sees ([unfoldings]), whose target is among the names so found: a call
-- of the target becomes a call of the head.
export
namesRead : List LinkedUnfolding ->
  List CProgram ->
  List CBind ->
  List CImplEntry ->
  List String ->
  List String
namesRead unfoldings programs binds entries binders =
  let seen : HashMap String Unit = new ()
  let note =
    (_ : Unit) e => match e
      CVar name _ => insertInPlace name () seen
      CMethod name _ => insertInPlace name () seen
      CDict name _ => insertInPlace name () seen
      _ => ()
  let ofBind =
    (CBind _ clauses _ _) =>
      each ((CClause _ body) => foldExpr note () body) clauses
  let ofEntry =
    entry =>
      let (_, body) = entryParts entry
      foldExpr note () body
  each
    ((CProgram own _ _ impls _ _) =>
      each ofBind own
      each ofEntry impls)
    programs
  each ofBind binds
  each ofEntry entries
  each (name => insertInPlace name () seen) binders
  forwarded unfoldings seen
  sort (filter (name => isOwnedName name || isCopyName name) (hashKeys seen))

-- [seen] with the head of every unfolding of [unfoldings] whose target it
-- holds: a top-level binding's name, an impl entry's method.
forwarded : List LinkedUnfolding -> HashMap String Unit -> Unit
forwarded unfoldings seen = go ()
  where
    go () =
      let added =
        fold
          (count (row : LinkedUnfolding) =>
            let target = match row.luTarget
              TopLevel name => name
              ImplEntry method _ => method
            if isSome (get target seen) then
              fold
                (inner head =>
                  if isSome (get head seen) then
                    inner
                  else
                    insertInPlace head () seen
                    inner + 1)
                count
                (tableHeadNames (Some row.luUnfolding))
            else
              count)
          0
          unfoldings
      if added > 0 then go ()

-- The constructor and record names [programs], [binds] and [entries] hold,
-- in expressions and in patterns, and the field names of a record no node
-- names, each as a module declares it: what a
-- unit is lowered against of the type declarations it sees.  A variable is a
-- constructor when its name starts with a capital.
export
typesNamed : List CProgram -> List CBind -> List CImplEntry -> List String
typesNamed programs binds entries =
  let seen : HashMap String Unit = new ()
  let name = (n : String) => if n /= "" then insertInPlace n () seen
  -- a record's fields are read with the record, under its name where the
  -- node has one
  let record =
    (n : String) fields => if n == "" then each name fields else name n
  let ofPat = patNamed name
  let ofGuard =
    g => match g
      CGBind p _ => ofPat p
      CGBool _ => ()
  let ofArm =
    arm => match arm
      CArm p guards _ =>
        ofPat p
        each ofGuard guards
      CArmAlt p guards _ =>
        ofPat p
        each ofGuard guards
  let labels = fields => map ((CField f _ _) => f) fields
  let note =
    (_ : Unit) e => match e
      CVar n _ => if capital (bareName n) then name n
      CRecord n fields => record n (labels fields)
      CFieldAccess _ f n _ => record n [f]
      CRecordUpdate n _ fields => record n (labels fields)
      CVariantUpdate n _ fields => record n (labels fields)
      CLam pats _ => each ofPat pats
      CLet _ p _ _ => ofPat p
      CMatch _ arms => each ofArm arms
      CDecision _ arms _ => each ofArm arms
      CLetGroup group _ =>
        each
          ((CBind _ clauses _ _) =>
            each ((CClause pats _) => each ofPat pats) clauses)
          group
      CBlock stmts =>
        each
          (stmt => match stmt
            CSLet _ p _ => ofPat p
            _ => ())
          stmts
      _ => ()
  let ofBind =
    (CBind _ clauses _ _) =>
      each
        ((CClause pats body) =>
          each ofPat pats
          foldExpr note () body)
        clauses
  let ofEntry =
    entry =>
      let (pats, body) = entryParts entry
      each ofPat pats
      foldExpr note () body
  each
    ((CProgram own _ _ impls _ _) =>
      each ofBind own
      each ofEntry impls)
    programs
  each ofBind binds
  each ofEntry entries
  hashKeys seen

-- Give [name] each constructor and record name the pattern holds, and the
-- field names of a record pattern that names no record.
patNamed : (String -> Unit) -> Pat -> Unit
patNamed name (PCon c _ ps) =
  name c
  each (patNamed name) ps
patNamed name (PCons a b) =
  patNamed name a
  patNamed name b
patNamed name (PTuple ps | PList ps | POr ps) = each (patNamed name) ps
patNamed name (PAs _ _ _ p) = patNamed name p
patNamed name (PRec n _ fields _) =
  name n
  each
    ((RecPatField f _ _ sub) =>
      if n == "" then name f
      match sub
        Some p => patNamed name p
        None => ())
    fields
patNamed name (PAnn p _ | PLoc _ p) = patNamed name p
patNamed _ (PVar _ _ _ | PWild | PLit _ | PRng _ _ _) = ()
# DESUGAR
(DUse false (UseGroup ("frontend" "ast") ((mem "Pat" true) (mem "RecPatField" true))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CArm" true) (mem "CBind" true) (mem "CClause" true) (mem "CExpr" true) (mem "CField" true) (mem "CGuard" true) (mem "CStmt" true) (mem "CImplEntry" true) (mem "CProgram" true) (mem "entryParts" false) (mem "LinkedUnfolding" true) (mem "UnfoldTarget" true))))
(DUse false (UseGroup ("ir" "core_opt_unfold") ((mem "tableHeadNames" false))))
(DUse false (UseGroup ("ir" "core_walk") ((mem "foldExpr" false))))
(DUse false (UseGroup ("hash_map") ((mem "HashMap" false) (mem "new" false) (mem "get" false) (mem "insertInPlace" false) (mem "keys" false "hashKeys"))))
(DUse false (UseGroup ("list") ((mem "sort" false))))
(DUse false (UseGroup ("tools" "unit_read_keys") ((mem "isCopyName" false) (mem "isOwnedName" false) (mem "bareName" false) (mem "capital" false))))
(DTypeSig true "namesRead" (TyFun (TyApp (TyCon "List") (TyCon "LinkedUnfolding")) (TyFun (TyApp (TyCon "List") (TyCon "CProgram")) (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyFun (TyApp (TyCon "List") (TyCon "CImplEntry")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "namesRead" ((PVar "unfoldings") (PVar "programs") (PVar "binds") (PVar "entries") (PVar "binders")) (EBlock (DoLet false false (PVar "seen") (EAnnot (EApp (EVar "new") (ELit LUnit)) (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")))) (DoLet false false (PVar "note") (ELam ((PAs "$annot$0$" PWild) (PVar "e")) (ELet false PWild (EAnnot (EVar "$annot$0$") (TyCon "Unit")) (EMatch (EVar "e") (arm (PCon "CVar" (PVar "name") PWild) () (EApp (EApp (EApp (EVar "insertInPlace") (EVar "name")) (ELit LUnit)) (EVar "seen"))) (arm (PCon "CMethod" (PVar "name") PWild) () (EApp (EApp (EApp (EVar "insertInPlace") (EVar "name")) (ELit LUnit)) (EVar "seen"))) (arm (PCon "CDict" (PVar "name") PWild) () (EApp (EApp (EApp (EVar "insertInPlace") (EVar "name")) (ELit LUnit)) (EVar "seen"))) (arm PWild () (ELit LUnit)))))) (DoLet false false (PVar "ofBind") (ELam ((PCon "CBind" PWild (PVar "clauses") PWild PWild)) (EApp (EApp (EVar "each") (ELam ((PCon "CClause" PWild (PVar "body"))) (EApp (EApp (EApp (EVar "foldExpr") (EVar "note")) (ELit LUnit)) (EVar "body")))) (EVar "clauses")))) (DoLet false false (PVar "ofEntry") (ELam ((PVar "entry")) (EBlock (DoLet false false (PTuple PWild (PVar "body")) (EApp (EVar "entryParts") (EVar "entry"))) (DoExpr (EApp (EApp (EApp (EVar "foldExpr") (EVar "note")) (ELit LUnit)) (EVar "body")))))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PCon "CProgram" (PVar "own") PWild PWild (PVar "impls") PWild PWild)) (EBlock (DoExpr (EApp (EApp (EVar "each") (EVar "ofBind")) (EVar "own"))) (DoExpr (EApp (EApp (EVar "each") (EVar "ofEntry")) (EVar "impls")))))) (EVar "programs"))) (DoExpr (EApp (EApp (EVar "each") (EVar "ofBind")) (EVar "binds"))) (DoExpr (EApp (EApp (EVar "each") (EVar "ofEntry")) (EVar "entries"))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "name")) (EApp (EApp (EApp (EVar "insertInPlace") (EVar "name")) (ELit LUnit)) (EVar "seen")))) (EVar "binders"))) (DoExpr (EApp (EApp (EVar "forwarded") (EVar "unfoldings")) (EVar "seen"))) (DoExpr (EApp (EVar "sort") (EApp (EApp (EVar "filter") (ELam ((PVar "name")) (EBinOp "||" (EApp (EVar "isOwnedName") (EVar "name")) (EApp (EVar "isCopyName") (EVar "name"))))) (EApp (EVar "hashKeys") (EVar "seen")))))))
(DTypeSig false "forwarded" (TyFun (TyApp (TyCon "List") (TyCon "LinkedUnfolding")) (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyCon "Unit"))))
(DFunDef false "forwarded" ((PVar "unfoldings") (PVar "seen")) (ELetGroup ((lgb "go" (clause ((PLit LUnit)) (EBlock (DoLet false false (PVar "added") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "count") (PVar "row")) (ELet false PWild (EAnnot (EVar "row") (TyCon "LinkedUnfolding")) (EBlock (DoLet false false (PVar "target") (EMatch (EFieldAccess (EVar "row") "luTarget") (arm (PCon "TopLevel" (PVar "name")) () (EVar "name")) (arm (PCon "ImplEntry" (PVar "method") PWild) () (EVar "method")))) (DoExpr (EIf (EApp (EVar "isSome") (EApp (EApp (EVar "get") (EVar "target")) (EVar "seen"))) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "inner") (PVar "head")) (EIf (EApp (EVar "isSome") (EApp (EApp (EVar "get") (EVar "head")) (EVar "seen"))) (EVar "inner") (EBlock (DoExpr (EApp (EApp (EApp (EVar "insertInPlace") (EVar "head")) (ELit LUnit)) (EVar "seen"))) (DoExpr (EBinOp "+" (EVar "inner") (ELit (LInt 1)))))))) (EVar "count")) (EApp (EVar "tableHeadNames") (EApp (EVar "Some") (EFieldAccess (EVar "row") "luUnfolding")))) (EVar "count"))))))) (ELit (LInt 0))) (EVar "unfoldings"))) (DoExpr (EIf (EBinOp ">" (EVar "added") (ELit (LInt 0))) (EApp (EVar "go") (ELit LUnit)) (ELit LUnit))))))) (EApp (EVar "go") (ELit LUnit))))
(DTypeSig true "typesNamed" (TyFun (TyApp (TyCon "List") (TyCon "CProgram")) (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyFun (TyApp (TyCon "List") (TyCon "CImplEntry")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "typesNamed" ((PVar "programs") (PVar "binds") (PVar "entries")) (EBlock (DoLet false false (PVar "seen") (EAnnot (EApp (EVar "new") (ELit LUnit)) (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")))) (DoLet false false (PVar "name") (ELam ((PVar "n")) (ELet false PWild (EAnnot (EVar "n") (TyCon "String")) (EIf (EBinOp "/=" (EVar "n") (ELit (LString ""))) (EApp (EApp (EApp (EVar "insertInPlace") (EVar "n")) (ELit LUnit)) (EVar "seen")) (ELit LUnit))))) (DoLet false false (PVar "record") (ELam ((PVar "n") (PVar "fields")) (ELet false PWild (EAnnot (EVar "n") (TyCon "String")) (EIf (EBinOp "==" (EVar "n") (ELit (LString ""))) (EApp (EApp (EVar "each") (EVar "name")) (EVar "fields")) (EApp (EVar "name") (EVar "n")))))) (DoLet false false (PVar "ofPat") (EApp (EVar "patNamed") (EVar "name"))) (DoLet false false (PVar "ofGuard") (ELam ((PVar "g")) (EMatch (EVar "g") (arm (PCon "CGBind" (PVar "p") PWild) () (EApp (EVar "ofPat") (EVar "p"))) (arm (PCon "CGBool" PWild) () (ELit LUnit))))) (DoLet false false (PVar "ofArm") (ELam ((PVar "arm")) (EMatch (EVar "arm") (arm (PCon "CArm" (PVar "p") (PVar "guards") PWild) () (EBlock (DoExpr (EApp (EVar "ofPat") (EVar "p"))) (DoExpr (EApp (EApp (EVar "each") (EVar "ofGuard")) (EVar "guards"))))) (arm (PCon "CArmAlt" (PVar "p") (PVar "guards") PWild) () (EBlock (DoExpr (EApp (EVar "ofPat") (EVar "p"))) (DoExpr (EApp (EApp (EVar "each") (EVar "ofGuard")) (EVar "guards")))))))) (DoLet false false (PVar "labels") (ELam ((PVar "fields")) (EApp (EApp (EVar "map") (ELam ((PCon "CField" (PVar "f") PWild PWild)) (EVar "f"))) (EVar "fields")))) (DoLet false false (PVar "note") (ELam ((PAs "$annot$0$" PWild) (PVar "e")) (ELet false PWild (EAnnot (EVar "$annot$0$") (TyCon "Unit")) (EMatch (EVar "e") (arm (PCon "CVar" (PVar "n") PWild) () (EIf (EApp (EVar "capital") (EApp (EVar "bareName") (EVar "n"))) (EApp (EVar "name") (EVar "n")) (ELit LUnit))) (arm (PCon "CRecord" (PVar "n") (PVar "fields")) () (EApp (EApp (EVar "record") (EVar "n")) (EApp (EVar "labels") (EVar "fields")))) (arm (PCon "CFieldAccess" PWild (PVar "f") (PVar "n") PWild) () (EApp (EApp (EVar "record") (EVar "n")) (EListLit (EVar "f")))) (arm (PCon "CRecordUpdate" (PVar "n") PWild (PVar "fields")) () (EApp (EApp (EVar "record") (EVar "n")) (EApp (EVar "labels") (EVar "fields")))) (arm (PCon "CVariantUpdate" (PVar "n") PWild (PVar "fields")) () (EApp (EApp (EVar "record") (EVar "n")) (EApp (EVar "labels") (EVar "fields")))) (arm (PCon "CLam" (PVar "pats") PWild) () (EApp (EApp (EVar "each") (EVar "ofPat")) (EVar "pats"))) (arm (PCon "CLet" PWild (PVar "p") PWild PWild) () (EApp (EVar "ofPat") (EVar "p"))) (arm (PCon "CMatch" PWild (PVar "arms")) () (EApp (EApp (EVar "each") (EVar "ofArm")) (EVar "arms"))) (arm (PCon "CDecision" PWild (PVar "arms") PWild) () (EApp (EApp (EVar "each") (EVar "ofArm")) (EVar "arms"))) (arm (PCon "CLetGroup" (PVar "group") PWild) () (EApp (EApp (EVar "each") (ELam ((PCon "CBind" PWild (PVar "clauses") PWild PWild)) (EApp (EApp (EVar "each") (ELam ((PCon "CClause" (PVar "pats") PWild)) (EApp (EApp (EVar "each") (EVar "ofPat")) (EVar "pats")))) (EVar "clauses")))) (EVar "group"))) (arm (PCon "CBlock" (PVar "stmts")) () (EApp (EApp (EVar "each") (ELam ((PVar "stmt")) (EMatch (EVar "stmt") (arm (PCon "CSLet" PWild (PVar "p") PWild) () (EApp (EVar "ofPat") (EVar "p"))) (arm PWild () (ELit LUnit))))) (EVar "stmts"))) (arm PWild () (ELit LUnit)))))) (DoLet false false (PVar "ofBind") (ELam ((PCon "CBind" PWild (PVar "clauses") PWild PWild)) (EApp (EApp (EVar "each") (ELam ((PCon "CClause" (PVar "pats") (PVar "body"))) (EBlock (DoExpr (EApp (EApp (EVar "each") (EVar "ofPat")) (EVar "pats"))) (DoExpr (EApp (EApp (EApp (EVar "foldExpr") (EVar "note")) (ELit LUnit)) (EVar "body")))))) (EVar "clauses")))) (DoLet false false (PVar "ofEntry") (ELam ((PVar "entry")) (EBlock (DoLet false false (PTuple (PVar "pats") (PVar "body")) (EApp (EVar "entryParts") (EVar "entry"))) (DoExpr (EApp (EApp (EVar "each") (EVar "ofPat")) (EVar "pats"))) (DoExpr (EApp (EApp (EApp (EVar "foldExpr") (EVar "note")) (ELit LUnit)) (EVar "body")))))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PCon "CProgram" (PVar "own") PWild PWild (PVar "impls") PWild PWild)) (EBlock (DoExpr (EApp (EApp (EVar "each") (EVar "ofBind")) (EVar "own"))) (DoExpr (EApp (EApp (EVar "each") (EVar "ofEntry")) (EVar "impls")))))) (EVar "programs"))) (DoExpr (EApp (EApp (EVar "each") (EVar "ofBind")) (EVar "binds"))) (DoExpr (EApp (EApp (EVar "each") (EVar "ofEntry")) (EVar "entries"))) (DoExpr (EApp (EVar "hashKeys") (EVar "seen")))))
(DTypeSig false "patNamed" (TyFun (TyFun (TyCon "String") (TyCon "Unit")) (TyFun (TyCon "Pat") (TyCon "Unit"))))
(DFunDef false "patNamed" ((PVar "name") (PCon "PCon" (PVar "c") PWild (PVar "ps"))) (EBlock (DoExpr (EApp (EVar "name") (EVar "c"))) (DoExpr (EApp (EApp (EVar "each") (EApp (EVar "patNamed") (EVar "name"))) (EVar "ps")))))
(DFunDef false "patNamed" ((PVar "name") (PCon "PCons" (PVar "a") (PVar "b"))) (EBlock (DoExpr (EApp (EApp (EVar "patNamed") (EVar "name")) (EVar "a"))) (DoExpr (EApp (EApp (EVar "patNamed") (EVar "name")) (EVar "b")))))
(DFunDef false "patNamed" ((PVar "name") (POr (PCon "PTuple" (PVar "ps")) (PCon "PList" (PVar "ps")) (PCon "POr" (PVar "ps")))) (EApp (EApp (EVar "each") (EApp (EVar "patNamed") (EVar "name"))) (EVar "ps")))
(DFunDef false "patNamed" ((PVar "name") (PCon "PAs" PWild PWild PWild (PVar "p"))) (EApp (EApp (EVar "patNamed") (EVar "name")) (EVar "p")))
(DFunDef false "patNamed" ((PVar "name") (PCon "PRec" (PVar "n") PWild (PVar "fields") PWild)) (EBlock (DoExpr (EApp (EVar "name") (EVar "n"))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PCon "RecPatField" (PVar "f") PWild PWild (PVar "sub"))) (EBlock (DoExpr (EIf (EBinOp "==" (EVar "n") (ELit (LString ""))) (EApp (EVar "name") (EVar "f")) (ELit LUnit))) (DoExpr (EMatch (EVar "sub") (arm (PCon "Some" (PVar "p")) () (EApp (EApp (EVar "patNamed") (EVar "name")) (EVar "p"))) (arm (PCon "None") () (ELit LUnit))))))) (EVar "fields")))))
(DFunDef false "patNamed" ((PVar "name") (POr (PCon "PAnn" (PVar "p") PWild) (PCon "PLoc" PWild (PVar "p")))) (EApp (EApp (EVar "patNamed") (EVar "name")) (EVar "p")))
(DFunDef false "patNamed" (PWild (POr (PCon "PVar" PWild PWild PWild) (PCon "PWild") (PCon "PLit" PWild) (PCon "PRng" PWild PWild PWild))) (ELit LUnit))
# MARK
(DUse false (UseGroup ("frontend" "ast") ((mem "Pat" true) (mem "RecPatField" true))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CArm" true) (mem "CBind" true) (mem "CClause" true) (mem "CExpr" true) (mem "CField" true) (mem "CGuard" true) (mem "CStmt" true) (mem "CImplEntry" true) (mem "CProgram" true) (mem "entryParts" false) (mem "LinkedUnfolding" true) (mem "UnfoldTarget" true))))
(DUse false (UseGroup ("ir" "core_opt_unfold") ((mem "tableHeadNames" false))))
(DUse false (UseGroup ("ir" "core_walk") ((mem "foldExpr" false))))
(DUse false (UseGroup ("hash_map") ((mem "HashMap" false) (mem "new" false) (mem "get" false) (mem "insertInPlace" false) (mem "keys" false "hashKeys"))))
(DUse false (UseGroup ("list") ((mem "sort" false))))
(DUse false (UseGroup ("tools" "unit_read_keys") ((mem "isCopyName" false) (mem "isOwnedName" false) (mem "bareName" false) (mem "capital" false))))
(DTypeSig true "namesRead" (TyFun (TyApp (TyCon "List") (TyCon "LinkedUnfolding")) (TyFun (TyApp (TyCon "List") (TyCon "CProgram")) (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyFun (TyApp (TyCon "List") (TyCon "CImplEntry")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "namesRead" ((PVar "unfoldings") (PVar "programs") (PVar "binds") (PVar "entries") (PVar "binders")) (EBlock (DoLet false false (PVar "seen") (EAnnot (EApp (EVar "new") (ELit LUnit)) (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")))) (DoLet false false (PVar "note") (ELam ((PAs "$annot$0$" PWild) (PVar "e")) (ELet false PWild (EAnnot (EVar "$annot$0$") (TyCon "Unit")) (EMatch (EVar "e") (arm (PCon "CVar" (PVar "name") PWild) () (EApp (EApp (EApp (EVar "insertInPlace") (EVar "name")) (ELit LUnit)) (EVar "seen"))) (arm (PCon "CMethod" (PVar "name") PWild) () (EApp (EApp (EApp (EVar "insertInPlace") (EVar "name")) (ELit LUnit)) (EVar "seen"))) (arm (PCon "CDict" (PVar "name") PWild) () (EApp (EApp (EApp (EVar "insertInPlace") (EVar "name")) (ELit LUnit)) (EVar "seen"))) (arm PWild () (ELit LUnit)))))) (DoLet false false (PVar "ofBind") (ELam ((PCon "CBind" PWild (PVar "clauses") PWild PWild)) (EApp (EApp (EDictApp "each") (ELam ((PCon "CClause" PWild (PVar "body"))) (EApp (EApp (EApp (EVar "foldExpr") (EVar "note")) (ELit LUnit)) (EVar "body")))) (EVar "clauses")))) (DoLet false false (PVar "ofEntry") (ELam ((PVar "entry")) (EBlock (DoLet false false (PTuple PWild (PVar "body")) (EApp (EVar "entryParts") (EVar "entry"))) (DoExpr (EApp (EApp (EApp (EVar "foldExpr") (EVar "note")) (ELit LUnit)) (EVar "body")))))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PCon "CProgram" (PVar "own") PWild PWild (PVar "impls") PWild PWild)) (EBlock (DoExpr (EApp (EApp (EDictApp "each") (EVar "ofBind")) (EVar "own"))) (DoExpr (EApp (EApp (EDictApp "each") (EVar "ofEntry")) (EVar "impls")))))) (EVar "programs"))) (DoExpr (EApp (EApp (EDictApp "each") (EVar "ofBind")) (EVar "binds"))) (DoExpr (EApp (EApp (EDictApp "each") (EVar "ofEntry")) (EVar "entries"))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "name")) (EApp (EApp (EApp (EVar "insertInPlace") (EVar "name")) (ELit LUnit)) (EVar "seen")))) (EVar "binders"))) (DoExpr (EApp (EApp (EVar "forwarded") (EVar "unfoldings")) (EVar "seen"))) (DoExpr (EApp (EVar "sort") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "name")) (EBinOp "||" (EApp (EVar "isOwnedName") (EVar "name")) (EApp (EVar "isCopyName") (EVar "name"))))) (EApp (EVar "hashKeys") (EVar "seen")))))))
(DTypeSig false "forwarded" (TyFun (TyApp (TyCon "List") (TyCon "LinkedUnfolding")) (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")) (TyCon "Unit"))))
(DFunDef false "forwarded" ((PVar "unfoldings") (PVar "seen")) (ELetGroup ((lgb "go" (clause ((PLit LUnit)) (EBlock (DoLet false false (PVar "added") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "count") (PVar "row")) (ELet false PWild (EAnnot (EVar "row") (TyCon "LinkedUnfolding")) (EBlock (DoLet false false (PVar "target") (EMatch (EFieldAccess (EVar "row") "luTarget") (arm (PCon "TopLevel" (PVar "name")) () (EVar "name")) (arm (PCon "ImplEntry" (PVar "method") PWild) () (EVar "method")))) (DoExpr (EIf (EApp (EVar "isSome") (EApp (EApp (EVar "get") (EVar "target")) (EVar "seen"))) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "inner") (PVar "head")) (EIf (EApp (EVar "isSome") (EApp (EApp (EVar "get") (EVar "head")) (EVar "seen"))) (EVar "inner") (EBlock (DoExpr (EApp (EApp (EApp (EVar "insertInPlace") (EVar "head")) (ELit LUnit)) (EVar "seen"))) (DoExpr (EBinOp "+" (EVar "inner") (ELit (LInt 1)))))))) (EDictApp "count")) (EApp (EVar "tableHeadNames") (EApp (EVar "Some") (EFieldAccess (EVar "row") "luUnfolding")))) (EDictApp "count"))))))) (ELit (LInt 0))) (EVar "unfoldings"))) (DoExpr (EIf (EBinOp ">" (EVar "added") (ELit (LInt 0))) (EApp (EVar "go") (ELit LUnit)) (ELit LUnit))))))) (EApp (EVar "go") (ELit LUnit))))
(DTypeSig true "typesNamed" (TyFun (TyApp (TyCon "List") (TyCon "CProgram")) (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyFun (TyApp (TyCon "List") (TyCon "CImplEntry")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "typesNamed" ((PVar "programs") (PVar "binds") (PVar "entries")) (EBlock (DoLet false false (PVar "seen") (EAnnot (EApp (EVar "new") (ELit LUnit)) (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Unit")))) (DoLet false false (PVar "name") (ELam ((PVar "n")) (ELet false PWild (EAnnot (EVar "n") (TyCon "String")) (EIf (EBinOp "/=" (EVar "n") (ELit (LString ""))) (EApp (EApp (EApp (EVar "insertInPlace") (EVar "n")) (ELit LUnit)) (EVar "seen")) (ELit LUnit))))) (DoLet false false (PVar "record") (ELam ((PVar "n") (PVar "fields")) (ELet false PWild (EAnnot (EVar "n") (TyCon "String")) (EIf (EBinOp "==" (EVar "n") (ELit (LString ""))) (EApp (EApp (EDictApp "each") (EVar "name")) (EVar "fields")) (EApp (EVar "name") (EVar "n")))))) (DoLet false false (PVar "ofPat") (EApp (EVar "patNamed") (EVar "name"))) (DoLet false false (PVar "ofGuard") (ELam ((PVar "g")) (EMatch (EVar "g") (arm (PCon "CGBind" (PVar "p") PWild) () (EApp (EVar "ofPat") (EVar "p"))) (arm (PCon "CGBool" PWild) () (ELit LUnit))))) (DoLet false false (PVar "ofArm") (ELam ((PVar "arm")) (EMatch (EVar "arm") (arm (PCon "CArm" (PVar "p") (PVar "guards") PWild) () (EBlock (DoExpr (EApp (EVar "ofPat") (EVar "p"))) (DoExpr (EApp (EApp (EDictApp "each") (EVar "ofGuard")) (EVar "guards"))))) (arm (PCon "CArmAlt" (PVar "p") (PVar "guards") PWild) () (EBlock (DoExpr (EApp (EVar "ofPat") (EVar "p"))) (DoExpr (EApp (EApp (EDictApp "each") (EVar "ofGuard")) (EVar "guards")))))))) (DoLet false false (PVar "labels") (ELam ((PVar "fields")) (EApp (EApp (EMethodRef "map") (ELam ((PCon "CField" (PVar "f") PWild PWild)) (EVar "f"))) (EVar "fields")))) (DoLet false false (PVar "note") (ELam ((PAs "$annot$0$" PWild) (PVar "e")) (ELet false PWild (EAnnot (EVar "$annot$0$") (TyCon "Unit")) (EMatch (EVar "e") (arm (PCon "CVar" (PVar "n") PWild) () (EIf (EApp (EVar "capital") (EApp (EVar "bareName") (EVar "n"))) (EApp (EVar "name") (EVar "n")) (ELit LUnit))) (arm (PCon "CRecord" (PVar "n") (PVar "fields")) () (EApp (EApp (EVar "record") (EVar "n")) (EApp (EVar "labels") (EVar "fields")))) (arm (PCon "CFieldAccess" PWild (PVar "f") (PVar "n") PWild) () (EApp (EApp (EVar "record") (EVar "n")) (EListLit (EVar "f")))) (arm (PCon "CRecordUpdate" (PVar "n") PWild (PVar "fields")) () (EApp (EApp (EVar "record") (EVar "n")) (EApp (EVar "labels") (EVar "fields")))) (arm (PCon "CVariantUpdate" (PVar "n") PWild (PVar "fields")) () (EApp (EApp (EVar "record") (EVar "n")) (EApp (EVar "labels") (EVar "fields")))) (arm (PCon "CLam" (PVar "pats") PWild) () (EApp (EApp (EDictApp "each") (EVar "ofPat")) (EVar "pats"))) (arm (PCon "CLet" PWild (PVar "p") PWild PWild) () (EApp (EVar "ofPat") (EVar "p"))) (arm (PCon "CMatch" PWild (PVar "arms")) () (EApp (EApp (EDictApp "each") (EVar "ofArm")) (EVar "arms"))) (arm (PCon "CDecision" PWild (PVar "arms") PWild) () (EApp (EApp (EDictApp "each") (EVar "ofArm")) (EVar "arms"))) (arm (PCon "CLetGroup" (PVar "group") PWild) () (EApp (EApp (EDictApp "each") (ELam ((PCon "CBind" PWild (PVar "clauses") PWild PWild)) (EApp (EApp (EDictApp "each") (ELam ((PCon "CClause" (PVar "pats") PWild)) (EApp (EApp (EDictApp "each") (EVar "ofPat")) (EVar "pats")))) (EVar "clauses")))) (EVar "group"))) (arm (PCon "CBlock" (PVar "stmts")) () (EApp (EApp (EDictApp "each") (ELam ((PVar "stmt")) (EMatch (EVar "stmt") (arm (PCon "CSLet" PWild (PVar "p") PWild) () (EApp (EVar "ofPat") (EVar "p"))) (arm PWild () (ELit LUnit))))) (EVar "stmts"))) (arm PWild () (ELit LUnit)))))) (DoLet false false (PVar "ofBind") (ELam ((PCon "CBind" PWild (PVar "clauses") PWild PWild)) (EApp (EApp (EDictApp "each") (ELam ((PCon "CClause" (PVar "pats") (PVar "body"))) (EBlock (DoExpr (EApp (EApp (EDictApp "each") (EVar "ofPat")) (EVar "pats"))) (DoExpr (EApp (EApp (EApp (EVar "foldExpr") (EVar "note")) (ELit LUnit)) (EVar "body")))))) (EVar "clauses")))) (DoLet false false (PVar "ofEntry") (ELam ((PVar "entry")) (EBlock (DoLet false false (PTuple (PVar "pats") (PVar "body")) (EApp (EVar "entryParts") (EVar "entry"))) (DoExpr (EApp (EApp (EDictApp "each") (EVar "ofPat")) (EVar "pats"))) (DoExpr (EApp (EApp (EApp (EVar "foldExpr") (EVar "note")) (ELit LUnit)) (EVar "body")))))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PCon "CProgram" (PVar "own") PWild PWild (PVar "impls") PWild PWild)) (EBlock (DoExpr (EApp (EApp (EDictApp "each") (EVar "ofBind")) (EVar "own"))) (DoExpr (EApp (EApp (EDictApp "each") (EVar "ofEntry")) (EVar "impls")))))) (EVar "programs"))) (DoExpr (EApp (EApp (EDictApp "each") (EVar "ofBind")) (EVar "binds"))) (DoExpr (EApp (EApp (EDictApp "each") (EVar "ofEntry")) (EVar "entries"))) (DoExpr (EApp (EVar "hashKeys") (EVar "seen")))))
(DTypeSig false "patNamed" (TyFun (TyFun (TyCon "String") (TyCon "Unit")) (TyFun (TyCon "Pat") (TyCon "Unit"))))
(DFunDef false "patNamed" ((PVar "name") (PCon "PCon" (PVar "c") PWild (PVar "ps"))) (EBlock (DoExpr (EApp (EVar "name") (EVar "c"))) (DoExpr (EApp (EApp (EDictApp "each") (EApp (EVar "patNamed") (EVar "name"))) (EVar "ps")))))
(DFunDef false "patNamed" ((PVar "name") (PCon "PCons" (PVar "a") (PVar "b"))) (EBlock (DoExpr (EApp (EApp (EVar "patNamed") (EVar "name")) (EVar "a"))) (DoExpr (EApp (EApp (EVar "patNamed") (EVar "name")) (EVar "b")))))
(DFunDef false "patNamed" ((PVar "name") (POr (PCon "PTuple" (PVar "ps")) (PCon "PList" (PVar "ps")) (PCon "POr" (PVar "ps")))) (EApp (EApp (EDictApp "each") (EApp (EVar "patNamed") (EVar "name"))) (EVar "ps")))
(DFunDef false "patNamed" ((PVar "name") (PCon "PAs" PWild PWild PWild (PVar "p"))) (EApp (EApp (EVar "patNamed") (EVar "name")) (EVar "p")))
(DFunDef false "patNamed" ((PVar "name") (PCon "PRec" (PVar "n") PWild (PVar "fields") PWild)) (EBlock (DoExpr (EApp (EVar "name") (EVar "n"))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PCon "RecPatField" (PVar "f") PWild PWild (PVar "sub"))) (EBlock (DoExpr (EIf (EBinOp "==" (EVar "n") (ELit (LString ""))) (EApp (EVar "name") (EVar "f")) (ELit LUnit))) (DoExpr (EMatch (EMethodRef "sub") (arm (PCon "Some" (PVar "p")) () (EApp (EApp (EVar "patNamed") (EVar "name")) (EVar "p"))) (arm (PCon "None") () (ELit LUnit))))))) (EVar "fields")))))
(DFunDef false "patNamed" ((PVar "name") (POr (PCon "PAnn" (PVar "p") PWild) (PCon "PLoc" PWild (PVar "p")))) (EApp (EApp (EVar "patNamed") (EVar "name")) (EVar "p")))
(DFunDef false "patNamed" (PWild (POr (PCon "PVar" PWild PWild PWild) (PCon "PWild") (PCon "PLit" PWild) (PCon "PRng" PWild PWild PWild))) (ELit LUnit))
