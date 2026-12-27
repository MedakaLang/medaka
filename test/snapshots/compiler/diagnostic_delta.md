# META
source_lines=144
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/diagnostic_delta.mdk — which diagnostics an edit brought, which it took
-- away, and which stayed.
--
-- Two diagnostics are the same one when file, code and severity agree and the place of
-- the one before, moved by the edit, is the place of the one after.  Messages are not
-- compared, since a rename rewrites names inside them.  A
-- diagnostic whose own text was edited has no such place.  When one with the same words
-- stands in the file after the edit, whether it is the same is not known, and both are
-- `Unclear`.

import driver.diagnostic_value.{Diag(..), Severity(..), diagIdText, repeatOf}
import frontend.ast.{Loc(..)}
import hash_map.{HashMap, get as hmGet, insertInPlace as hmSet, new as hmNew}
import list.{findMap, partition, reverse}

-- A diagnostic of one place: a mistake that shows at several has a finding for each
-- (`eachPlace`), since an edit can bring or take away one of them.
public export data Finding = Finding { fdFile : String, fdDiag : Diag }

-- How many mistakes [findings] are: a place that repeats one is not another.
export
mistakes : List Finding -> Int
mistakes findings =
  let (repeats, firsts) = partition (f => isSome (repeatOf f.fdDiag)) findings
  let known = hmNew ()
  let keyAt f at = "\{f.fdFile}\t\{placeKey at}"
  each (f => hmSet (keyAt f (locOf f)) () known) firsts
  -- The first place may not be among [findings].
  let isUnknown f =
    let key = keyAt f (repeatOf f.fdDiag)
    let unknown = isNone (hmGet key known)
    hmSet key () known
    unknown
  length firsts + count isUnknown repeats

public export data Unclear = Unclear {
  ucBefore : List Finding,
  ucAfter : List Finding,
}

-- [dlKept] pairs a diagnostic before the edit with the same one after it.
public export data Delta = Delta {
  dlNew : List Finding,
  dlGone : List Finding,
  dlKept : List (Finding, Finding),
  dlUnclear : List Unclear,
}

-- [move] is where a place of a file before the edit may be after it: nowhere when its
-- own text was edited beyond telling.
export
deltaOf : (String -> Loc -> List Loc) -> List Finding -> List Finding -> Delta
deltaOf move before after =
  let order = Ref []
  let groups = hmNew ()
  let file isBefore f =
    let key = wordsOf f
    let (bs, as') = match hmGet key groups
      Some pair => pair
      None =>
        order := key :: !order
        ([], [])
    hmSet key (if isBefore then (f :: bs, as') else (bs, f :: as')) groups
  each (file True) before
  each (file False) after
  reverse !order
    |> filterMap (key => hmGet key groups)
    |> map ((bs, as') => matchGroup move (reverse bs) (reverse as'))
    |> joinDeltas

wordsOf : Finding -> String
wordsOf f =
  let (Diag severity code _ _ _ _ _) = f.fdDiag
  "\{f.fdFile}\t\{diagIdText code}\t\{severityMark severity}"

severityMark : Severity -> String
severityMark SevError = "error"
severityMark SevWarning = "warning"

joinDeltas : List Delta -> Delta
joinDeltas deltas = Delta {
  dlNew = flatMap (d => d.dlNew) deltas,
  dlGone = flatMap (d => d.dlGone) deltas,
  dlKept = flatMap (d => d.dlKept) deltas,
  dlUnclear = flatMap (d => d.dlUnclear) deltas,
}

-- One group of diagnostics that differ in nothing but their place.
matchGroup : (String -> Loc -> List Loc) ->
  List Finding ->
  List Finding ->
  Delta
matchGroup move before after =
  let waiting = hmNew ()
  each
    (f =>
      let key = placeKey (locOf f)
      hmSet key (f :: optionOr [] (hmGet key waiting)) waiting)
    after
  let kept = Ref []
  let lost = Ref []
  each
    (b =>
      let targets = match locOf b
        None => [None]
        Some loc => map Some (move b.fdFile loc)
      match findMap (t => takeWaiting waiting (placeKey t)) targets
        Some a => kept := (b, a) :: !kept
        None => lost := (b, isEmpty targets) :: !lost)
    before
  let extra = filter (leftWaiting waiting) after
  let (edited, gone) = partition snd (reverse !lost)
  let unclear =
    if isEmpty edited || isEmpty extra then
      []
    else
      [Unclear { ucBefore = map fst edited, ucAfter = extra }]
  Delta {
    dlNew = if isEmpty unclear then extra else [],
    dlGone = map fst (if isEmpty unclear then edited ++ gone else gone),
    dlKept = reverse !kept,
    dlUnclear = unclear,
  }

locOf : Finding -> Option Loc
locOf f =
  let (Diag _ _ _ loc _ _ _) = f.fdDiag
  loc

placeKey : Option Loc -> String
placeKey None = "-"
placeKey (Some (Loc _ sl sc el ec)) = "\{sl}:\{sc}:\{el}:\{ec}"

takeWaiting : HashMap String (List Finding) -> String -> Option Finding
takeWaiting waiting key = match hmGet key waiting
  Some (f :: rest) =>
    hmSet key rest waiting
    Some f
  _ => None

-- Whether [f] is still unmatched.  Findings at one place in one group are equal, so each
-- place gives back as many as are left there.
leftWaiting : HashMap String (List Finding) -> Finding -> Bool
leftWaiting waiting f = isSome (takeWaiting waiting (placeKey (locOf f)))
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "diagnostic_value") ((mem "Diag" true) (mem "Severity" true) (mem "diagIdText" false) (mem "repeatOf" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" true))))
(DUse false (UseGroup ("hash_map") ((mem "HashMap" false) (mem "get" false "hmGet") (mem "insertInPlace" false "hmSet") (mem "new" false "hmNew"))))
(DUse false (UseGroup ("list") ((mem "findMap" false) (mem "partition" false) (mem "reverse" false))))
(DData Public "Finding" () ((variant "Finding" (ConNamed (field "fdFile" (TyCon "String")) (field "fdDiag" (TyCon "Diag"))))) ())
(DTypeSig true "mistakes" (TyFun (TyApp (TyCon "List") (TyCon "Finding")) (TyCon "Int")))
(DFunDef false "mistakes" ((PVar "findings")) (EBlock (DoLet false false (PTuple (PVar "repeats") (PVar "firsts")) (EApp (EApp (EVar "partition") (ELam ((PVar "f")) (EApp (EVar "isSome") (EApp (EVar "repeatOf") (EFieldAccess (EVar "f") "fdDiag"))))) (EVar "findings"))) (DoLet false false (PVar "known") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false true (PVar "keyAt") (ELam ((PVar "f")) (ELam ((PVar "at")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "f") "fdFile"))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EApp (EVar "placeKey") (EVar "at")))) (ELit (LString "")))))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "f")) (EApp (EApp (EApp (EVar "hmSet") (EApp (EApp (EVar "keyAt") (EVar "f")) (EApp (EVar "locOf") (EVar "f")))) (ELit LUnit)) (EVar "known")))) (EVar "firsts"))) (DoLet false true (PVar "isUnknown") (ELam ((PVar "f")) (EBlock (DoLet false false (PVar "key") (EApp (EApp (EVar "keyAt") (EVar "f")) (EApp (EVar "repeatOf") (EFieldAccess (EVar "f") "fdDiag")))) (DoLet false false (PVar "unknown") (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EVar "key")) (EVar "known")))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "key")) (ELit LUnit)) (EVar "known"))) (DoExpr (EVar "unknown"))))) (DoExpr (EBinOp "+" (EApp (EVar "length") (EVar "firsts")) (EApp (EApp (EVar "count") (EVar "isUnknown")) (EVar "repeats"))))))
(DData Public "Unclear" () ((variant "Unclear" (ConNamed (field "ucBefore" (TyApp (TyCon "List") (TyCon "Finding"))) (field "ucAfter" (TyApp (TyCon "List") (TyCon "Finding")))))) ())
(DData Public "Delta" () ((variant "Delta" (ConNamed (field "dlNew" (TyApp (TyCon "List") (TyCon "Finding"))) (field "dlGone" (TyApp (TyCon "List") (TyCon "Finding"))) (field "dlKept" (TyApp (TyCon "List") (TyTuple (TyCon "Finding") (TyCon "Finding")))) (field "dlUnclear" (TyApp (TyCon "List") (TyCon "Unclear")))))) ())
(DTypeSig true "deltaOf" (TyFun (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyApp (TyCon "List") (TyCon "Loc")))) (TyFun (TyApp (TyCon "List") (TyCon "Finding")) (TyFun (TyApp (TyCon "List") (TyCon "Finding")) (TyCon "Delta")))))
(DFunDef false "deltaOf" ((PVar "move") (PVar "before") (PVar "after")) (EBlock (DoLet false false (PVar "order") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "groups") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false true (PVar "file") (ELam ((PVar "isBefore")) (ELam ((PVar "f")) (EBlock (DoLet false false (PVar "key") (EApp (EVar "wordsOf") (EVar "f"))) (DoLet false false (PTuple (PVar "bs") (PVar "as'")) (EMatch (EApp (EApp (EVar "hmGet") (EVar "key")) (EVar "groups")) (arm (PCon "Some" (PVar "pair")) () (EVar "pair")) (arm (PCon "None") () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "order")) (EBinOp "::" (EVar "key") (EUnOp "!" (EVar "order"))))) (DoExpr (ETuple (EListLit) (EListLit))))))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "key")) (EIf (EVar "isBefore") (ETuple (EBinOp "::" (EVar "f") (EVar "bs")) (EVar "as'")) (ETuple (EVar "bs") (EBinOp "::" (EVar "f") (EVar "as'"))))) (EVar "groups"))))))) (DoExpr (EApp (EApp (EVar "each") (EApp (EVar "file") (EVar "True"))) (EVar "before"))) (DoExpr (EApp (EApp (EVar "each") (EApp (EVar "file") (EVar "False"))) (EVar "after"))) (DoExpr (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EApp (EVar "reverse") (EUnOp "!" (EVar "order"))) (EApp (EVar "filterMap") (ELam ((PVar "key")) (EApp (EApp (EVar "hmGet") (EVar "key")) (EVar "groups"))))) (EApp (EVar "map") (ELam ((PTuple (PVar "bs") (PVar "as'"))) (EApp (EApp (EApp (EVar "matchGroup") (EVar "move")) (EApp (EVar "reverse") (EVar "bs"))) (EApp (EVar "reverse") (EVar "as'")))))) (EVar "joinDeltas")))))
(DTypeSig false "wordsOf" (TyFun (TyCon "Finding") (TyCon "String")))
(DFunDef false "wordsOf" ((PVar "f")) (EBlock (DoLet false false (PCon "Diag" (PVar "severity") (PVar "code") PWild PWild PWild PWild PWild) (EFieldAccess (EVar "f") "fdDiag")) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "f") "fdFile"))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EApp (EVar "diagIdText") (EVar "code")))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EApp (EVar "severityMark") (EVar "severity")))) (ELit (LString ""))))))
(DTypeSig false "severityMark" (TyFun (TyCon "Severity") (TyCon "String")))
(DFunDef false "severityMark" ((PCon "SevError")) (ELit (LString "error")))
(DFunDef false "severityMark" ((PCon "SevWarning")) (ELit (LString "warning")))
(DTypeSig false "joinDeltas" (TyFun (TyApp (TyCon "List") (TyCon "Delta")) (TyCon "Delta")))
(DFunDef false "joinDeltas" ((PVar "deltas")) (ERecordCreate "Delta" ((fa "dlNew" (EApp (EApp (EVar "flatMap") (ELam ((PVar "d")) (EFieldAccess (EVar "d") "dlNew"))) (EVar "deltas"))) (fa "dlGone" (EApp (EApp (EVar "flatMap") (ELam ((PVar "d")) (EFieldAccess (EVar "d") "dlGone"))) (EVar "deltas"))) (fa "dlKept" (EApp (EApp (EVar "flatMap") (ELam ((PVar "d")) (EFieldAccess (EVar "d") "dlKept"))) (EVar "deltas"))) (fa "dlUnclear" (EApp (EApp (EVar "flatMap") (ELam ((PVar "d")) (EFieldAccess (EVar "d") "dlUnclear"))) (EVar "deltas"))))))
(DTypeSig false "matchGroup" (TyFun (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyApp (TyCon "List") (TyCon "Loc")))) (TyFun (TyApp (TyCon "List") (TyCon "Finding")) (TyFun (TyApp (TyCon "List") (TyCon "Finding")) (TyCon "Delta")))))
(DFunDef false "matchGroup" ((PVar "move") (PVar "before") (PVar "after")) (EBlock (DoLet false false (PVar "waiting") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "f")) (EBlock (DoLet false false (PVar "key") (EApp (EVar "placeKey") (EApp (EVar "locOf") (EVar "f")))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "key")) (EBinOp "::" (EVar "f") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "key")) (EVar "waiting"))))) (EVar "waiting")))))) (EVar "after"))) (DoLet false false (PVar "kept") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "lost") (EApp (EVar "Ref") (EListLit))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "b")) (EBlock (DoLet false false (PVar "targets") (EMatch (EApp (EVar "locOf") (EVar "b")) (arm (PCon "None") () (EListLit (EVar "None"))) (arm (PCon "Some" (PVar "loc")) () (EApp (EApp (EVar "map") (EVar "Some")) (EApp (EApp (EVar "move") (EFieldAccess (EVar "b") "fdFile")) (EVar "loc")))))) (DoExpr (EMatch (EApp (EApp (EVar "findMap") (ELam ((PVar "t")) (EApp (EApp (EVar "takeWaiting") (EVar "waiting")) (EApp (EVar "placeKey") (EVar "t"))))) (EVar "targets")) (arm (PCon "Some" (PVar "a")) () (EApp (EApp (EVar "$setRef") (EVar "kept")) (EBinOp "::" (ETuple (EVar "b") (EVar "a")) (EUnOp "!" (EVar "kept"))))) (arm (PCon "None") () (EApp (EApp (EVar "$setRef") (EVar "lost")) (EBinOp "::" (ETuple (EVar "b") (EApp (EVar "isEmpty") (EVar "targets"))) (EUnOp "!" (EVar "lost")))))))))) (EVar "before"))) (DoLet false false (PVar "extra") (EApp (EApp (EVar "filter") (EApp (EVar "leftWaiting") (EVar "waiting"))) (EVar "after"))) (DoLet false false (PTuple (PVar "edited") (PVar "gone")) (EApp (EApp (EVar "partition") (EVar "snd")) (EApp (EVar "reverse") (EUnOp "!" (EVar "lost"))))) (DoLet false false (PVar "unclear") (EIf (EBinOp "||" (EApp (EVar "isEmpty") (EVar "edited")) (EApp (EVar "isEmpty") (EVar "extra"))) (EListLit) (EListLit (ERecordCreate "Unclear" ((fa "ucBefore" (EApp (EApp (EVar "map") (EVar "fst")) (EVar "edited"))) (fa "ucAfter" (EVar "extra"))))))) (DoExpr (ERecordCreate "Delta" ((fa "dlNew" (EIf (EApp (EVar "isEmpty") (EVar "unclear")) (EVar "extra") (EListLit))) (fa "dlGone" (EApp (EApp (EVar "map") (EVar "fst")) (EIf (EApp (EVar "isEmpty") (EVar "unclear")) (EBinOp "++" (EVar "edited") (EVar "gone")) (EVar "gone")))) (fa "dlKept" (EApp (EVar "reverse") (EUnOp "!" (EVar "kept")))) (fa "dlUnclear" (EVar "unclear")))))))
(DTypeSig false "locOf" (TyFun (TyCon "Finding") (TyApp (TyCon "Option") (TyCon "Loc"))))
(DFunDef false "locOf" ((PVar "f")) (EBlock (DoLet false false (PCon "Diag" PWild PWild PWild (PVar "loc") PWild PWild PWild) (EFieldAccess (EVar "f") "fdDiag")) (DoExpr (EVar "loc"))))
(DTypeSig false "placeKey" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "String")))
(DFunDef false "placeKey" ((PCon "None")) (ELit (LString "-")))
(DFunDef false "placeKey" ((PCon "Some" (PCon "Loc" PWild (PVar "sl") (PVar "sc") (PVar "el") (PVar "ec")))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "sl"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EVar "sc"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EVar "el"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EVar "ec"))) (ELit (LString ""))))
(DTypeSig false "takeWaiting" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Finding"))) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Finding")))))
(DFunDef false "takeWaiting" ((PVar "waiting") (PVar "key")) (EMatch (EApp (EApp (EVar "hmGet") (EVar "key")) (EVar "waiting")) (arm (PCon "Some" (PCons (PVar "f") (PVar "rest"))) () (EBlock (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "key")) (EVar "rest")) (EVar "waiting"))) (DoExpr (EApp (EVar "Some") (EVar "f"))))) (arm PWild () (EVar "None"))))
(DTypeSig false "leftWaiting" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Finding"))) (TyFun (TyCon "Finding") (TyCon "Bool"))))
(DFunDef false "leftWaiting" ((PVar "waiting") (PVar "f")) (EApp (EVar "isSome") (EApp (EApp (EVar "takeWaiting") (EVar "waiting")) (EApp (EVar "placeKey") (EApp (EVar "locOf") (EVar "f"))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "diagnostic_value") ((mem "Diag" true) (mem "Severity" true) (mem "diagIdText" false) (mem "repeatOf" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" true))))
(DUse false (UseGroup ("hash_map") ((mem "HashMap" false) (mem "get" false "hmGet") (mem "insertInPlace" false "hmSet") (mem "new" false "hmNew"))))
(DUse false (UseGroup ("list") ((mem "findMap" false) (mem "partition" false) (mem "reverse" false))))
(DData Public "Finding" () ((variant "Finding" (ConNamed (field "fdFile" (TyCon "String")) (field "fdDiag" (TyCon "Diag"))))) ())
(DTypeSig true "mistakes" (TyFun (TyApp (TyCon "List") (TyCon "Finding")) (TyCon "Int")))
(DFunDef false "mistakes" ((PVar "findings")) (EBlock (DoLet false false (PTuple (PVar "repeats") (PVar "firsts")) (EApp (EApp (EVar "partition") (ELam ((PVar "f")) (EApp (EVar "isSome") (EApp (EVar "repeatOf") (EFieldAccess (EVar "f") "fdDiag"))))) (EVar "findings"))) (DoLet false false (PVar "known") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false true (PVar "keyAt") (ELam ((PVar "f")) (ELam ((PVar "at")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "f") "fdFile"))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EApp (EVar "placeKey") (EVar "at")))) (ELit (LString "")))))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "f")) (EApp (EApp (EApp (EVar "hmSet") (EApp (EApp (EVar "keyAt") (EVar "f")) (EApp (EVar "locOf") (EVar "f")))) (ELit LUnit)) (EVar "known")))) (EVar "firsts"))) (DoLet false true (PVar "isUnknown") (ELam ((PVar "f")) (EBlock (DoLet false false (PVar "key") (EApp (EApp (EVar "keyAt") (EVar "f")) (EApp (EVar "repeatOf") (EFieldAccess (EVar "f") "fdDiag")))) (DoLet false false (PVar "unknown") (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EVar "key")) (EVar "known")))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "key")) (ELit LUnit)) (EVar "known"))) (DoExpr (EVar "unknown"))))) (DoExpr (EBinOp "+" (EApp (EMethodRef "length") (EVar "firsts")) (EApp (EApp (EDictApp "count") (EVar "isUnknown")) (EVar "repeats"))))))
(DData Public "Unclear" () ((variant "Unclear" (ConNamed (field "ucBefore" (TyApp (TyCon "List") (TyCon "Finding"))) (field "ucAfter" (TyApp (TyCon "List") (TyCon "Finding")))))) ())
(DData Public "Delta" () ((variant "Delta" (ConNamed (field "dlNew" (TyApp (TyCon "List") (TyCon "Finding"))) (field "dlGone" (TyApp (TyCon "List") (TyCon "Finding"))) (field "dlKept" (TyApp (TyCon "List") (TyTuple (TyCon "Finding") (TyCon "Finding")))) (field "dlUnclear" (TyApp (TyCon "List") (TyCon "Unclear")))))) ())
(DTypeSig true "deltaOf" (TyFun (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyApp (TyCon "List") (TyCon "Loc")))) (TyFun (TyApp (TyCon "List") (TyCon "Finding")) (TyFun (TyApp (TyCon "List") (TyCon "Finding")) (TyCon "Delta")))))
(DFunDef false "deltaOf" ((PVar "move") (PVar "before") (PVar "after")) (EBlock (DoLet false false (PVar "order") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "groups") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false true (PVar "file") (ELam ((PVar "isBefore")) (ELam ((PVar "f")) (EBlock (DoLet false false (PVar "key") (EApp (EVar "wordsOf") (EVar "f"))) (DoLet false false (PTuple (PVar "bs") (PVar "as'")) (EMatch (EApp (EApp (EVar "hmGet") (EVar "key")) (EVar "groups")) (arm (PCon "Some" (PVar "pair")) () (EVar "pair")) (arm (PCon "None") () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "order")) (EBinOp "::" (EVar "key") (EUnOp "!" (EVar "order"))))) (DoExpr (ETuple (EListLit) (EListLit))))))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "key")) (EIf (EVar "isBefore") (ETuple (EBinOp "::" (EVar "f") (EVar "bs")) (EVar "as'")) (ETuple (EVar "bs") (EBinOp "::" (EVar "f") (EVar "as'"))))) (EVar "groups"))))))) (DoExpr (EApp (EApp (EDictApp "each") (EApp (EVar "file") (EVar "True"))) (EVar "before"))) (DoExpr (EApp (EApp (EDictApp "each") (EApp (EVar "file") (EVar "False"))) (EVar "after"))) (DoExpr (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EApp (EVar "reverse") (EUnOp "!" (EVar "order"))) (EApp (EMethodRef "filterMap") (ELam ((PVar "key")) (EApp (EApp (EVar "hmGet") (EVar "key")) (EVar "groups"))))) (EApp (EMethodRef "map") (ELam ((PTuple (PVar "bs") (PVar "as'"))) (EApp (EApp (EApp (EVar "matchGroup") (EVar "move")) (EApp (EVar "reverse") (EVar "bs"))) (EApp (EVar "reverse") (EVar "as'")))))) (EVar "joinDeltas")))))
(DTypeSig false "wordsOf" (TyFun (TyCon "Finding") (TyCon "String")))
(DFunDef false "wordsOf" ((PVar "f")) (EBlock (DoLet false false (PCon "Diag" (PVar "severity") (PVar "code") PWild PWild PWild PWild PWild) (EFieldAccess (EVar "f") "fdDiag")) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "f") "fdFile"))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EApp (EVar "diagIdText") (EVar "code")))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EApp (EVar "severityMark") (EVar "severity")))) (ELit (LString ""))))))
(DTypeSig false "severityMark" (TyFun (TyCon "Severity") (TyCon "String")))
(DFunDef false "severityMark" ((PCon "SevError")) (ELit (LString "error")))
(DFunDef false "severityMark" ((PCon "SevWarning")) (ELit (LString "warning")))
(DTypeSig false "joinDeltas" (TyFun (TyApp (TyCon "List") (TyCon "Delta")) (TyCon "Delta")))
(DFunDef false "joinDeltas" ((PVar "deltas")) (ERecordCreate "Delta" ((fa "dlNew" (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "d")) (EFieldAccess (EVar "d") "dlNew"))) (EVar "deltas"))) (fa "dlGone" (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "d")) (EFieldAccess (EVar "d") "dlGone"))) (EVar "deltas"))) (fa "dlKept" (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "d")) (EFieldAccess (EVar "d") "dlKept"))) (EVar "deltas"))) (fa "dlUnclear" (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "d")) (EFieldAccess (EVar "d") "dlUnclear"))) (EVar "deltas"))))))
(DTypeSig false "matchGroup" (TyFun (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyApp (TyCon "List") (TyCon "Loc")))) (TyFun (TyApp (TyCon "List") (TyCon "Finding")) (TyFun (TyApp (TyCon "List") (TyCon "Finding")) (TyCon "Delta")))))
(DFunDef false "matchGroup" ((PVar "move") (PVar "before") (PVar "after")) (EBlock (DoLet false false (PVar "waiting") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "f")) (EBlock (DoLet false false (PVar "key") (EApp (EVar "placeKey") (EApp (EVar "locOf") (EVar "f")))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "key")) (EBinOp "::" (EVar "f") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "key")) (EVar "waiting"))))) (EVar "waiting")))))) (EVar "after"))) (DoLet false false (PVar "kept") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "lost") (EApp (EVar "Ref") (EListLit))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "b")) (EBlock (DoLet false false (PVar "targets") (EMatch (EApp (EVar "locOf") (EVar "b")) (arm (PCon "None") () (EListLit (EVar "None"))) (arm (PCon "Some" (PVar "loc")) () (EApp (EApp (EMethodRef "map") (EVar "Some")) (EApp (EApp (EVar "move") (EFieldAccess (EVar "b") "fdFile")) (EVar "loc")))))) (DoExpr (EMatch (EApp (EApp (EVar "findMap") (ELam ((PVar "t")) (EApp (EApp (EVar "takeWaiting") (EVar "waiting")) (EApp (EVar "placeKey") (EVar "t"))))) (EVar "targets")) (arm (PCon "Some" (PVar "a")) () (EApp (EApp (EVar "$setRef") (EVar "kept")) (EBinOp "::" (ETuple (EVar "b") (EVar "a")) (EUnOp "!" (EVar "kept"))))) (arm (PCon "None") () (EApp (EApp (EVar "$setRef") (EVar "lost")) (EBinOp "::" (ETuple (EVar "b") (EApp (EMethodRef "isEmpty") (EVar "targets"))) (EUnOp "!" (EVar "lost")))))))))) (EVar "before"))) (DoLet false false (PVar "extra") (EApp (EApp (EMethodRef "filter") (EApp (EVar "leftWaiting") (EVar "waiting"))) (EVar "after"))) (DoLet false false (PTuple (PVar "edited") (PVar "gone")) (EApp (EApp (EVar "partition") (EVar "snd")) (EApp (EVar "reverse") (EUnOp "!" (EVar "lost"))))) (DoLet false false (PVar "unclear") (EIf (EBinOp "||" (EApp (EMethodRef "isEmpty") (EVar "edited")) (EApp (EMethodRef "isEmpty") (EVar "extra"))) (EListLit) (EListLit (ERecordCreate "Unclear" ((fa "ucBefore" (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "edited"))) (fa "ucAfter" (EVar "extra"))))))) (DoExpr (ERecordCreate "Delta" ((fa "dlNew" (EIf (EApp (EMethodRef "isEmpty") (EVar "unclear")) (EVar "extra") (EListLit))) (fa "dlGone" (EApp (EApp (EMethodRef "map") (EVar "fst")) (EIf (EApp (EMethodRef "isEmpty") (EVar "unclear")) (EBinOp "++" (EVar "edited") (EVar "gone")) (EVar "gone")))) (fa "dlKept" (EApp (EVar "reverse") (EUnOp "!" (EVar "kept")))) (fa "dlUnclear" (EVar "unclear")))))))
(DTypeSig false "locOf" (TyFun (TyCon "Finding") (TyApp (TyCon "Option") (TyCon "Loc"))))
(DFunDef false "locOf" ((PVar "f")) (EBlock (DoLet false false (PCon "Diag" PWild PWild PWild (PVar "loc") PWild PWild PWild) (EFieldAccess (EVar "f") "fdDiag")) (DoExpr (EVar "loc"))))
(DTypeSig false "placeKey" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "String")))
(DFunDef false "placeKey" ((PCon "None")) (ELit (LString "-")))
(DFunDef false "placeKey" ((PCon "Some" (PCon "Loc" PWild (PVar "sl") (PVar "sc") (PVar "el") (PVar "ec")))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "sl"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EVar "sc"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EVar "el"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EVar "ec"))) (ELit (LString ""))))
(DTypeSig false "takeWaiting" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Finding"))) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Finding")))))
(DFunDef false "takeWaiting" ((PVar "waiting") (PVar "key")) (EMatch (EApp (EApp (EVar "hmGet") (EVar "key")) (EVar "waiting")) (arm (PCon "Some" (PCons (PVar "f") (PVar "rest"))) () (EBlock (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "key")) (EVar "rest")) (EVar "waiting"))) (DoExpr (EApp (EVar "Some") (EVar "f"))))) (arm PWild () (EVar "None"))))
(DTypeSig false "leftWaiting" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Finding"))) (TyFun (TyCon "Finding") (TyCon "Bool"))))
(DFunDef false "leftWaiting" ((PVar "waiting") (PVar "f")) (EApp (EVar "isSome") (EApp (EApp (EVar "takeWaiting") (EVar "waiting")) (EApp (EVar "placeKey") (EApp (EVar "locOf") (EVar "f"))))))
