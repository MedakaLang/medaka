# META
source_lines=109
stages=DESUGAR,MARK
# SOURCE
-- report_sites: where one error text was reported, and whether a new report of it stands
-- in the expression of an earlier one.
--
-- Spec: DIAGNOSTIC-CODES-DESIGN.md; ERROR-QUALITY.md.

import frontend.ast.{Loc(..)}
import map.{Map}
import map as M

-- A report's span with that of the expression it is part of.  Two reports stand in one
-- expression when either span holds the other, or when their expressions are one.  An
-- unlocated report may stand in any.
export type ReportSite = Option (Loc, Loc)

-- The start or end of a span in its file.
type Place = (String, Int, Int)

-- PERF: a new report is asked against all the earlier ones of its text, so they are kept
-- ordered.  Among spans none of which holds another, starts and ends grow together:
-- of those that start no later than a point the last one reaches furthest, and of those
-- that start no earlier the first one ends soonest.  One look at each map answers.
export data ReportSites = ReportSites {
  -- the end of each located span that no other reported one holds, by its start
  rsOuter : Map Place Place,
  -- the end of each that holds no other, by its start
  rsInner : Map Place Place,
  -- the expressions the spans are part of
  rsWholes : Map (Place, Place) Unit,
  rsUnlocated : Bool,
}

export
noSites : ReportSites
noSites = ReportSites {
  rsOuter = M.empty,
  rsInner = M.empty,
  rsWholes = M.empty,
  rsUnlocated = False,
}

export
addSite : ReportSite -> ReportSites -> ReportSites
addSite None sites = { sites | rsUnlocated = True }
addSite (Some (at, whole)) sites =
  let (from, to) = placesOf at
  ReportSites {
    rsOuter =
      if holderIn sites.rsOuter from to then
        sites.rsOuter
      else
        M.insert from to (dropHeld from to sites.rsOuter),
    rsInner =
      if heldIn sites.rsInner from to then
        sites.rsInner
      else
        M.insert from to (dropHolders from to sites.rsInner),
    rsWholes = M.insert (placesOf whole) () sites.rsWholes,
    rsUnlocated = sites.rsUnlocated,
  }

-- Whether [site] stands in one expression with some site of [sites].
export
sharesSite : ReportSite -> ReportSites -> Bool
sharesSite None sites = sites.rsUnlocated || not (M.isEmpty sites.rsWholes)
sharesSite (Some (at, whole)) sites =
  let (from, to) = placesOf at
  sites.rsUnlocated
    || holderIn sites.rsOuter from to
    || heldIn sites.rsInner from to
    || M.has (placesOf whole) sites.rsWholes

placesOf : Loc -> (Place, Place)
placesOf (Loc file line col endLine endCol) =
  ((file, line, col), (file, endLine, endCol))

fileOf : Place -> String
fileOf (file, _, _) = file

-- Whether a span of [spans] holds the one from [from] to [to].
holderIn : Map Place Place -> Place -> Place -> Bool
holderIn spans from to = isSome (holder spans from to)

holder : Map Place Place -> Place -> Place -> Option Place
holder spans from to = match M.getAtMost from spans
  Some (start, end) if fileOf end == fileOf to && end >= to => Some start
  _ => None

-- Whether the span from [from] to [to] holds one of [spans].
heldIn : Map Place Place -> Place -> Place -> Bool
heldIn spans from to = isSome (held spans from to)

held : Map Place Place -> Place -> Place -> Option Place
held spans from to = match M.getAtLeast from spans
  Some (start, end) if fileOf end == fileOf to && end <= to => Some start
  _ => None

dropHeld : Place -> Place -> Map Place Place -> Map Place Place
dropHeld from to = go
  where
    go spans = match held spans from to
      Some start => go (M.delete start spans)
      None => spans

dropHolders : Place -> Place -> Map Place Place -> Map Place Place
dropHolders from to = go
  where
    go spans = match holder spans from to
      Some start => go (M.delete start spans)
      None => spans
# DESUGAR
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" true))))
(DUse false (UseGroup ("map") ((mem "Map" false))))
(DUse false (UseAlias ("map") "M"))
(DTypeAlias true "ReportSite" () (TyApp (TyCon "Option") (TyTuple (TyCon "Loc") (TyCon "Loc"))))
(DTypeAlias false "Place" () (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Int")))
(DData Abstract "ReportSites" () ((variant "ReportSites" (ConNamed (field "rsOuter" (TyApp (TyApp (TyCon "Map") (TyCon "Place")) (TyCon "Place"))) (field "rsInner" (TyApp (TyApp (TyCon "Map") (TyCon "Place")) (TyCon "Place"))) (field "rsWholes" (TyApp (TyApp (TyCon "Map") (TyTuple (TyCon "Place") (TyCon "Place"))) (TyCon "Unit"))) (field "rsUnlocated" (TyCon "Bool"))))) ())
(DTypeSig true "noSites" (TyCon "ReportSites"))
(DFunDef false "noSites" () (ERecordCreate "ReportSites" ((fa "rsOuter" (EVar "M.empty")) (fa "rsInner" (EVar "M.empty")) (fa "rsWholes" (EVar "M.empty")) (fa "rsUnlocated" (EVar "False")))))
(DTypeSig true "addSite" (TyFun (TyCon "ReportSite") (TyFun (TyCon "ReportSites") (TyCon "ReportSites"))))
(DFunDef false "addSite" ((PCon "None") (PVar "sites")) (ERecordUpdate (EVar "sites") ((fa "rsUnlocated" (EVar "True")))))
(DFunDef false "addSite" ((PCon "Some" (PTuple (PVar "at") (PVar "whole"))) (PVar "sites")) (EBlock (DoLet false false (PTuple (PVar "from") (PVar "to")) (EApp (EVar "placesOf") (EVar "at"))) (DoExpr (ERecordCreate "ReportSites" ((fa "rsOuter" (EIf (EApp (EApp (EApp (EVar "holderIn") (EFieldAccess (EVar "sites") "rsOuter")) (EVar "from")) (EVar "to")) (EFieldAccess (EVar "sites") "rsOuter") (EApp (EApp (EApp (EVar "M.insert") (EVar "from")) (EVar "to")) (EApp (EApp (EApp (EVar "dropHeld") (EVar "from")) (EVar "to")) (EFieldAccess (EVar "sites") "rsOuter"))))) (fa "rsInner" (EIf (EApp (EApp (EApp (EVar "heldIn") (EFieldAccess (EVar "sites") "rsInner")) (EVar "from")) (EVar "to")) (EFieldAccess (EVar "sites") "rsInner") (EApp (EApp (EApp (EVar "M.insert") (EVar "from")) (EVar "to")) (EApp (EApp (EApp (EVar "dropHolders") (EVar "from")) (EVar "to")) (EFieldAccess (EVar "sites") "rsInner"))))) (fa "rsWholes" (EApp (EApp (EApp (EVar "M.insert") (EApp (EVar "placesOf") (EVar "whole"))) (ELit LUnit)) (EFieldAccess (EVar "sites") "rsWholes"))) (fa "rsUnlocated" (EFieldAccess (EVar "sites") "rsUnlocated")))))))
(DTypeSig true "sharesSite" (TyFun (TyCon "ReportSite") (TyFun (TyCon "ReportSites") (TyCon "Bool"))))
(DFunDef false "sharesSite" ((PCon "None") (PVar "sites")) (EBinOp "||" (EFieldAccess (EVar "sites") "rsUnlocated") (EApp (EVar "not") (EApp (EVar "M.isEmpty") (EFieldAccess (EVar "sites") "rsWholes")))))
(DFunDef false "sharesSite" ((PCon "Some" (PTuple (PVar "at") (PVar "whole"))) (PVar "sites")) (EBlock (DoLet false false (PTuple (PVar "from") (PVar "to")) (EApp (EVar "placesOf") (EVar "at"))) (DoExpr (EBinOp "||" (EBinOp "||" (EBinOp "||" (EFieldAccess (EVar "sites") "rsUnlocated") (EApp (EApp (EApp (EVar "holderIn") (EFieldAccess (EVar "sites") "rsOuter")) (EVar "from")) (EVar "to"))) (EApp (EApp (EApp (EVar "heldIn") (EFieldAccess (EVar "sites") "rsInner")) (EVar "from")) (EVar "to"))) (EApp (EApp (EVar "M.has") (EApp (EVar "placesOf") (EVar "whole"))) (EFieldAccess (EVar "sites") "rsWholes"))))))
(DTypeSig false "placesOf" (TyFun (TyCon "Loc") (TyTuple (TyCon "Place") (TyCon "Place"))))
(DFunDef false "placesOf" ((PCon "Loc" (PVar "file") (PVar "line") (PVar "col") (PVar "endLine") (PVar "endCol"))) (ETuple (ETuple (EVar "file") (EVar "line") (EVar "col")) (ETuple (EVar "file") (EVar "endLine") (EVar "endCol"))))
(DTypeSig false "fileOf" (TyFun (TyCon "Place") (TyCon "String")))
(DFunDef false "fileOf" ((PTuple (PVar "file") PWild PWild)) (EVar "file"))
(DTypeSig false "holderIn" (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Place")) (TyCon "Place")) (TyFun (TyCon "Place") (TyFun (TyCon "Place") (TyCon "Bool")))))
(DFunDef false "holderIn" ((PVar "spans") (PVar "from") (PVar "to")) (EApp (EVar "isSome") (EApp (EApp (EApp (EVar "holder") (EVar "spans")) (EVar "from")) (EVar "to"))))
(DTypeSig false "holder" (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Place")) (TyCon "Place")) (TyFun (TyCon "Place") (TyFun (TyCon "Place") (TyApp (TyCon "Option") (TyCon "Place"))))))
(DFunDef false "holder" ((PVar "spans") (PVar "from") (PVar "to")) (EMatch (EApp (EApp (EVar "M.getAtMost") (EVar "from")) (EVar "spans")) (arm (PCon "Some" (PTuple (PVar "start") (PVar "end"))) ((GBool (EBinOp "&&" (EBinOp "==" (EApp (EVar "fileOf") (EVar "end")) (EApp (EVar "fileOf") (EVar "to"))) (EBinOp ">=" (EVar "end") (EVar "to"))))) (EApp (EVar "Some") (EVar "start"))) (arm PWild () (EVar "None"))))
(DTypeSig false "heldIn" (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Place")) (TyCon "Place")) (TyFun (TyCon "Place") (TyFun (TyCon "Place") (TyCon "Bool")))))
(DFunDef false "heldIn" ((PVar "spans") (PVar "from") (PVar "to")) (EApp (EVar "isSome") (EApp (EApp (EApp (EVar "held") (EVar "spans")) (EVar "from")) (EVar "to"))))
(DTypeSig false "held" (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Place")) (TyCon "Place")) (TyFun (TyCon "Place") (TyFun (TyCon "Place") (TyApp (TyCon "Option") (TyCon "Place"))))))
(DFunDef false "held" ((PVar "spans") (PVar "from") (PVar "to")) (EMatch (EApp (EApp (EVar "M.getAtLeast") (EVar "from")) (EVar "spans")) (arm (PCon "Some" (PTuple (PVar "start") (PVar "end"))) ((GBool (EBinOp "&&" (EBinOp "==" (EApp (EVar "fileOf") (EVar "end")) (EApp (EVar "fileOf") (EVar "to"))) (EBinOp "<=" (EVar "end") (EVar "to"))))) (EApp (EVar "Some") (EVar "start"))) (arm PWild () (EVar "None"))))
(DTypeSig false "dropHeld" (TyFun (TyCon "Place") (TyFun (TyCon "Place") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Place")) (TyCon "Place")) (TyApp (TyApp (TyCon "Map") (TyCon "Place")) (TyCon "Place"))))))
(DFunDef false "dropHeld" ((PVar "from") (PVar "to")) (ELetGroup ((lgb "go" (clause ((PVar "spans")) (EMatch (EApp (EApp (EApp (EVar "held") (EVar "spans")) (EVar "from")) (EVar "to")) (arm (PCon "Some" (PVar "start")) () (EApp (EVar "go") (EApp (EApp (EVar "M.delete") (EVar "start")) (EVar "spans")))) (arm (PCon "None") () (EVar "spans")))))) (EVar "go")))
(DTypeSig false "dropHolders" (TyFun (TyCon "Place") (TyFun (TyCon "Place") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Place")) (TyCon "Place")) (TyApp (TyApp (TyCon "Map") (TyCon "Place")) (TyCon "Place"))))))
(DFunDef false "dropHolders" ((PVar "from") (PVar "to")) (ELetGroup ((lgb "go" (clause ((PVar "spans")) (EMatch (EApp (EApp (EApp (EVar "holder") (EVar "spans")) (EVar "from")) (EVar "to")) (arm (PCon "Some" (PVar "start")) () (EApp (EVar "go") (EApp (EApp (EVar "M.delete") (EVar "start")) (EVar "spans")))) (arm (PCon "None") () (EVar "spans")))))) (EVar "go")))
# MARK
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" true))))
(DUse false (UseGroup ("map") ((mem "Map" false))))
(DUse false (UseAlias ("map") "M"))
(DTypeAlias true "ReportSite" () (TyApp (TyCon "Option") (TyTuple (TyCon "Loc") (TyCon "Loc"))))
(DTypeAlias false "Place" () (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Int")))
(DData Abstract "ReportSites" () ((variant "ReportSites" (ConNamed (field "rsOuter" (TyApp (TyApp (TyCon "Map") (TyCon "Place")) (TyCon "Place"))) (field "rsInner" (TyApp (TyApp (TyCon "Map") (TyCon "Place")) (TyCon "Place"))) (field "rsWholes" (TyApp (TyApp (TyCon "Map") (TyTuple (TyCon "Place") (TyCon "Place"))) (TyCon "Unit"))) (field "rsUnlocated" (TyCon "Bool"))))) ())
(DTypeSig true "noSites" (TyCon "ReportSites"))
(DFunDef false "noSites" () (ERecordCreate "ReportSites" ((fa "rsOuter" (EVar "M.empty")) (fa "rsInner" (EVar "M.empty")) (fa "rsWholes" (EVar "M.empty")) (fa "rsUnlocated" (EVar "False")))))
(DTypeSig true "addSite" (TyFun (TyCon "ReportSite") (TyFun (TyCon "ReportSites") (TyCon "ReportSites"))))
(DFunDef false "addSite" ((PCon "None") (PVar "sites")) (ERecordUpdate (EVar "sites") ((fa "rsUnlocated" (EVar "True")))))
(DFunDef false "addSite" ((PCon "Some" (PTuple (PVar "at") (PVar "whole"))) (PVar "sites")) (EBlock (DoLet false false (PTuple (PVar "from") (PVar "to")) (EApp (EVar "placesOf") (EVar "at"))) (DoExpr (ERecordCreate "ReportSites" ((fa "rsOuter" (EIf (EApp (EApp (EApp (EVar "holderIn") (EFieldAccess (EVar "sites") "rsOuter")) (EVar "from")) (EVar "to")) (EFieldAccess (EVar "sites") "rsOuter") (EApp (EApp (EApp (EVar "M.insert") (EVar "from")) (EVar "to")) (EApp (EApp (EApp (EVar "dropHeld") (EVar "from")) (EVar "to")) (EFieldAccess (EVar "sites") "rsOuter"))))) (fa "rsInner" (EIf (EApp (EApp (EApp (EVar "heldIn") (EFieldAccess (EVar "sites") "rsInner")) (EVar "from")) (EVar "to")) (EFieldAccess (EVar "sites") "rsInner") (EApp (EApp (EApp (EVar "M.insert") (EVar "from")) (EVar "to")) (EApp (EApp (EApp (EVar "dropHolders") (EVar "from")) (EVar "to")) (EFieldAccess (EVar "sites") "rsInner"))))) (fa "rsWholes" (EApp (EApp (EApp (EVar "M.insert") (EApp (EVar "placesOf") (EVar "whole"))) (ELit LUnit)) (EFieldAccess (EVar "sites") "rsWholes"))) (fa "rsUnlocated" (EFieldAccess (EVar "sites") "rsUnlocated")))))))
(DTypeSig true "sharesSite" (TyFun (TyCon "ReportSite") (TyFun (TyCon "ReportSites") (TyCon "Bool"))))
(DFunDef false "sharesSite" ((PCon "None") (PVar "sites")) (EBinOp "||" (EFieldAccess (EVar "sites") "rsUnlocated") (EApp (EVar "not") (EApp (EVar "M.isEmpty") (EFieldAccess (EVar "sites") "rsWholes")))))
(DFunDef false "sharesSite" ((PCon "Some" (PTuple (PVar "at") (PVar "whole"))) (PVar "sites")) (EBlock (DoLet false false (PTuple (PVar "from") (PVar "to")) (EApp (EVar "placesOf") (EVar "at"))) (DoExpr (EBinOp "||" (EBinOp "||" (EBinOp "||" (EFieldAccess (EVar "sites") "rsUnlocated") (EApp (EApp (EApp (EVar "holderIn") (EFieldAccess (EVar "sites") "rsOuter")) (EVar "from")) (EVar "to"))) (EApp (EApp (EApp (EVar "heldIn") (EFieldAccess (EVar "sites") "rsInner")) (EVar "from")) (EVar "to"))) (EApp (EApp (EVar "M.has") (EApp (EVar "placesOf") (EVar "whole"))) (EFieldAccess (EVar "sites") "rsWholes"))))))
(DTypeSig false "placesOf" (TyFun (TyCon "Loc") (TyTuple (TyCon "Place") (TyCon "Place"))))
(DFunDef false "placesOf" ((PCon "Loc" (PVar "file") (PVar "line") (PVar "col") (PVar "endLine") (PVar "endCol"))) (ETuple (ETuple (EVar "file") (EVar "line") (EVar "col")) (ETuple (EVar "file") (EVar "endLine") (EVar "endCol"))))
(DTypeSig false "fileOf" (TyFun (TyCon "Place") (TyCon "String")))
(DFunDef false "fileOf" ((PTuple (PVar "file") PWild PWild)) (EVar "file"))
(DTypeSig false "holderIn" (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Place")) (TyCon "Place")) (TyFun (TyCon "Place") (TyFun (TyCon "Place") (TyCon "Bool")))))
(DFunDef false "holderIn" ((PVar "spans") (PVar "from") (PVar "to")) (EApp (EVar "isSome") (EApp (EApp (EApp (EVar "holder") (EVar "spans")) (EVar "from")) (EVar "to"))))
(DTypeSig false "holder" (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Place")) (TyCon "Place")) (TyFun (TyCon "Place") (TyFun (TyCon "Place") (TyApp (TyCon "Option") (TyCon "Place"))))))
(DFunDef false "holder" ((PVar "spans") (PVar "from") (PVar "to")) (EMatch (EApp (EApp (EVar "M.getAtMost") (EVar "from")) (EVar "spans")) (arm (PCon "Some" (PTuple (PVar "start") (PVar "end"))) ((GBool (EBinOp "&&" (EBinOp "==" (EApp (EVar "fileOf") (EVar "end")) (EApp (EVar "fileOf") (EVar "to"))) (EBinOp ">=" (EVar "end") (EVar "to"))))) (EApp (EVar "Some") (EVar "start"))) (arm PWild () (EVar "None"))))
(DTypeSig false "heldIn" (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Place")) (TyCon "Place")) (TyFun (TyCon "Place") (TyFun (TyCon "Place") (TyCon "Bool")))))
(DFunDef false "heldIn" ((PVar "spans") (PVar "from") (PVar "to")) (EApp (EVar "isSome") (EApp (EApp (EApp (EVar "held") (EVar "spans")) (EVar "from")) (EVar "to"))))
(DTypeSig false "held" (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Place")) (TyCon "Place")) (TyFun (TyCon "Place") (TyFun (TyCon "Place") (TyApp (TyCon "Option") (TyCon "Place"))))))
(DFunDef false "held" ((PVar "spans") (PVar "from") (PVar "to")) (EMatch (EApp (EApp (EVar "M.getAtLeast") (EVar "from")) (EVar "spans")) (arm (PCon "Some" (PTuple (PVar "start") (PVar "end"))) ((GBool (EBinOp "&&" (EBinOp "==" (EApp (EVar "fileOf") (EVar "end")) (EApp (EVar "fileOf") (EVar "to"))) (EBinOp "<=" (EVar "end") (EVar "to"))))) (EApp (EVar "Some") (EVar "start"))) (arm PWild () (EVar "None"))))
(DTypeSig false "dropHeld" (TyFun (TyCon "Place") (TyFun (TyCon "Place") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Place")) (TyCon "Place")) (TyApp (TyApp (TyCon "Map") (TyCon "Place")) (TyCon "Place"))))))
(DFunDef false "dropHeld" ((PVar "from") (PVar "to")) (ELetGroup ((lgb "go" (clause ((PVar "spans")) (EMatch (EApp (EApp (EApp (EVar "held") (EVar "spans")) (EVar "from")) (EVar "to")) (arm (PCon "Some" (PVar "start")) () (EApp (EVar "go") (EApp (EApp (EVar "M.delete") (EVar "start")) (EVar "spans")))) (arm (PCon "None") () (EVar "spans")))))) (EVar "go")))
(DTypeSig false "dropHolders" (TyFun (TyCon "Place") (TyFun (TyCon "Place") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Place")) (TyCon "Place")) (TyApp (TyApp (TyCon "Map") (TyCon "Place")) (TyCon "Place"))))))
(DFunDef false "dropHolders" ((PVar "from") (PVar "to")) (ELetGroup ((lgb "go" (clause ((PVar "spans")) (EMatch (EApp (EApp (EApp (EVar "holder") (EVar "spans")) (EVar "from")) (EVar "to")) (arm (PCon "Some" (PVar "start")) () (EApp (EVar "go") (EApp (EApp (EVar "M.delete") (EVar "start")) (EVar "spans")))) (arm (PCon "None") () (EVar "spans")))))) (EVar "go")))
