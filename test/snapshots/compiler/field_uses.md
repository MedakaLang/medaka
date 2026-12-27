# META
source_lines=157
stages=DESUGAR,MARK
# SOURCE
-- Which uses of a field's name read the record whose field is renamed, where the index
-- cannot tell: two records of one name are in reach, and the type before the `.`
-- decides.  The compiler is asked.  With the declaration renamed, a use that still has
-- the old name and reads that record is an error, and so is a use that was given the new
-- name and reads another.  A round turns those errors into choices, and the caller
-- checks again until none is left.
--
-- The errors are a guide and not the proof.  Where the type before the `.` is known,
-- the error says `no field` and is at that value.  Where it is known only later, the
-- use is first taken for the one record that has the name, and the error is a mismatch
-- at the code that says otherwise, further along the line.  A use is found from either
-- by its place, which the compiler does not promise.  The proof is the last check: in a
-- project that had no error, a renamed project with none reads every field from the
-- record it read before, since a use with the wrong name of the two is an error.

import driver.diagnostic_value.{Diag(..)}
import frontend.ast.{Loc(..)}
import hash_map.{HashMap, get as hmGet, insertInPlace as hmSet, new as hmNew}
import hash_map as H
import list.{reverse, take}
import string.{startsWith}
import tools.agent_symbols.{Site(..)}
import tools.diagnostic_delta.{Finding(..)}

-- What the compiler says of the project with a set of edits made.  [fcErrors] are the
-- errors it would then have.  [fcWhyNot] says why its answer decides nothing: the
-- project has errors without the edits.  [fcUnread] are the files the edits reach
-- whose types the check did not look at, so that no error of theirs is known: a use
-- in one of them stays undecided.
public export data FieldCheck = FieldCheck {
  fcErrors : List Finding,
  fcWhyNot : Option String,
  fcUnread : List String,
}

-- [Settled] is a use that was renamed and then read another record: it keeps its name
-- whatever a later error says.
public export data Choice = Kept | Renamed | Settled deriving (Eq)

-- A table of the choice for each use, by its place.
export type Choices = HashMap String Choice

-- Every use keeps its name until an error says otherwise.
export
undecidedAll : List Site -> Choices
undecidedAll sites =
  let table = hmNew ()
  each (s => hmSet (placeOf s) Kept table) sites
  table

-- The uses to rename, in the order of [sites].
export
renamedAmong : Choices -> List Site -> List Site
renamedAmong choices = filter (s => hmGet (placeOf s) choices == Some Renamed)

-- Takes the errors of a check of the project in which the uses [Renamed] have the new
-- name, and changes the choices they call for.  The result is how many changed: at
-- none, another check would say the same.  [startOf] is where a use starts in the
-- text that was checked, a line and a column, which is where the errors are.
--
-- An unknown field of the old name is a use to rename, and one of the new name a use
-- that was renamed and reads another record.  An error that is no unknown field may
-- be either, so it turns one use: a kept one is renamed, a renamed one settled.  It is
-- heard only in a file with none of those two, where it cannot be what follows from
-- one.  No use is turned twice in a round.
export
settle : String ->
  String ->
  (Site -> (Int, Int)) ->
  List Site ->
  Choices ->
  List Finding ->
  Int
settle old new startOf sites choices errors =
  let having isIn =
    byFile
      (filter (s => isIn (optionOr Settled (hmGet (placeOf s) choices))) sites)
  let kept = having (== Kept)
  let renamed = having (== Renamed)
  let open = having (/= Settled)
  let unknownField name f =
    let (Diag _ _ message _ _ _ _) = f.fdDiag
    startsWith "no field `\{name}" message
  let about name = unknownField "\{name}`"
  let turned = hmNew ()
  let turn s = match hmGet (placeOf s) choices
    Some choice if isNone (hmGet (placeOf s) turned) =>
      hmSet (placeOf s) () turned
      hmSet (placeOf s) (if choice == Kept then Renamed else Settled) choices
    _ => ()
  let known = filter (f => about old f || about new f) errors
  let files = hmNew ()
  each (f => hmSet f.fdFile () files) known
  each
    (f => each turn (usesAt startOf (if about old f then kept else renamed) f))
    known
  each
    (f => each turn (useNear startOf open f))
    (filter
      (f => isNone (hmGet f.fdFile files) && not (unknownField "" f))
      errors)
  H.size turned

placeOf : Site -> String
placeOf (Site path (Loc _ line col _ _)) = "\{path}\t\{line}:\{col}"

byFile : List Site -> HashMap String (List Site)
byFile sites =
  let table = hmNew ()
  each
    ((site@(Site path _)) =>
      hmSet path (site :: optionOr [] (hmGet path table)) table)
    (reverse sites)
  table

-- The uses an unknown field is about, among [candidates]: the one read from the value
-- the error is at; else those inside the error, a record that is built or updated; else
-- the nearest before it on its line, and else those of the nearest line before it,
-- since a pattern's error is at the code the pattern guards.
usesAt : (Site -> (Int, Int)) ->
  HashMap String (List Site) ->
  Finding ->
  List Site
usesAt startOf candidates f = match f.fdDiag
  Diag _ _ _ (Some (Loc _ sl sc el ec)) _ _ _ =>
    let here = optionOr [] (hmGet f.fdFile candidates)
    let inside =
      filter (s => startOf s >= (sl, sc) && startOf s < (el, ec)) here
    let above = filter (s => fst (startOf s) < sl) here
    let lineAbove = match reverse above
      [] => []
      last :: _ => filter (s => fst (startOf s) == fst (startOf last)) above
    optionOr
      []
      (find
        (xs => not (isEmpty xs))
        [inside, useNear startOf candidates f, lineAbove])
  _ => []

-- The one use an error is nearest to: the one read from the value it is at, else the
-- last that starts before it on its first line, else the first after it there.
useNear : (Site -> (Int, Int)) ->
  HashMap String (List Site) ->
  Finding ->
  List Site
useNear startOf candidates f = match f.fdDiag
  Diag _ _ _ (Some (Loc _ sl sc el ec)) _ _ _ =>
    let here = optionOr [] (hmGet f.fdFile candidates)
    let onLine = filter (s => fst (startOf s) == sl) here
    match (
      filter (s => startOf s == (el, ec + 1)) here,
      reverse (filter (s => snd (startOf s) < sc) onLine),
    )
      (read :: _, _) => [read]
      (_, last :: _) => [last]
      _ => take 1 onLine
  _ => []
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "diagnostic_value") ((mem "Diag" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" true))))
(DUse false (UseGroup ("hash_map") ((mem "HashMap" false) (mem "get" false "hmGet") (mem "insertInPlace" false "hmSet") (mem "new" false "hmNew"))))
(DUse false (UseAlias ("hash_map") "H"))
(DUse false (UseGroup ("list") ((mem "reverse" false) (mem "take" false))))
(DUse false (UseGroup ("string") ((mem "startsWith" false))))
(DUse false (UseGroup ("tools" "agent_symbols") ((mem "Site" true))))
(DUse false (UseGroup ("tools" "diagnostic_delta") ((mem "Finding" true))))
(DData Public "FieldCheck" () ((variant "FieldCheck" (ConNamed (field "fcErrors" (TyApp (TyCon "List") (TyCon "Finding"))) (field "fcWhyNot" (TyApp (TyCon "Option") (TyCon "String"))) (field "fcUnread" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DData Public "Choice" () ((variant "Kept" (ConPos)) (variant "Renamed" (ConPos)) (variant "Settled" (ConPos))) ())
(DImpl true "Eq" ((TyCon "Choice")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Kept") (PCon "Kept")) () (EVar "True")) (arm (PTuple (PCon "Renamed") (PCon "Renamed")) () (EVar "True")) (arm (PTuple (PCon "Settled") (PCon "Settled")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DTypeAlias true "Choices" () (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Choice")))
(DTypeSig true "undecidedAll" (TyFun (TyApp (TyCon "List") (TyCon "Site")) (TyCon "Choices")))
(DFunDef false "undecidedAll" ((PVar "sites")) (EBlock (DoLet false false (PVar "table") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "s")) (EApp (EApp (EApp (EVar "hmSet") (EApp (EVar "placeOf") (EVar "s"))) (EVar "Kept")) (EVar "table")))) (EVar "sites"))) (DoExpr (EVar "table"))))
(DTypeSig true "renamedAmong" (TyFun (TyCon "Choices") (TyFun (TyApp (TyCon "List") (TyCon "Site")) (TyApp (TyCon "List") (TyCon "Site")))))
(DFunDef false "renamedAmong" ((PVar "choices")) (EApp (EVar "filter") (ELam ((PVar "s")) (EBinOp "==" (EApp (EApp (EVar "hmGet") (EApp (EVar "placeOf") (EVar "s"))) (EVar "choices")) (EApp (EVar "Some") (EVar "Renamed"))))))
(DTypeSig true "settle" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyFun (TyCon "Site") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyFun (TyApp (TyCon "List") (TyCon "Site")) (TyFun (TyCon "Choices") (TyFun (TyApp (TyCon "List") (TyCon "Finding")) (TyCon "Int"))))))))
(DFunDef false "settle" ((PVar "old") (PVar "new") (PVar "startOf") (PVar "sites") (PVar "choices") (PVar "errors")) (EBlock (DoLet false true (PVar "having") (ELam ((PVar "isIn")) (EApp (EVar "byFile") (EApp (EApp (EVar "filter") (ELam ((PVar "s")) (EApp (EVar "isIn") (EApp (EApp (EVar "optionOr") (EVar "Settled")) (EApp (EApp (EVar "hmGet") (EApp (EVar "placeOf") (EVar "s"))) (EVar "choices")))))) (EVar "sites"))))) (DoLet false false (PVar "kept") (EApp (EVar "having") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "Kept"))))) (DoLet false false (PVar "renamed") (EApp (EVar "having") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "Renamed"))))) (DoLet false false (PVar "open") (EApp (EVar "having") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (EVar "Settled"))))) (DoLet false true (PVar "unknownField") (ELam ((PVar "name")) (ELam ((PVar "f")) (EBlock (DoLet false false (PCon "Diag" PWild PWild (PVar "message") PWild PWild PWild PWild) (EFieldAccess (EVar "f") "fdDiag")) (DoExpr (EApp (EApp (EVar "startsWith") (EBinOp "++" (EBinOp "++" (ELit (LString "no field `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "")))) (EVar "message"))))))) (DoLet false true (PVar "about") (ELam ((PVar "name")) (EApp (EVar "unknownField") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "`")))))) (DoLet false false (PVar "turned") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false true (PVar "turn") (ELam ((PVar "s")) (EMatch (EApp (EApp (EVar "hmGet") (EApp (EVar "placeOf") (EVar "s"))) (EVar "choices")) (arm (PCon "Some" (PVar "choice")) ((GBool (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EApp (EVar "placeOf") (EVar "s"))) (EVar "turned"))))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EApp (EVar "placeOf") (EVar "s"))) (ELit LUnit)) (EVar "turned"))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EApp (EVar "placeOf") (EVar "s"))) (EIf (EBinOp "==" (EVar "choice") (EVar "Kept")) (EVar "Renamed") (EVar "Settled"))) (EVar "choices"))))) (arm PWild () (ELit LUnit))))) (DoLet false false (PVar "known") (EApp (EApp (EVar "filter") (ELam ((PVar "f")) (EBinOp "||" (EApp (EApp (EVar "about") (EVar "old")) (EVar "f")) (EApp (EApp (EVar "about") (EVar "new")) (EVar "f"))))) (EVar "errors"))) (DoLet false false (PVar "files") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "f")) (EApp (EApp (EApp (EVar "hmSet") (EFieldAccess (EVar "f") "fdFile")) (ELit LUnit)) (EVar "files")))) (EVar "known"))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "f")) (EApp (EApp (EVar "each") (EVar "turn")) (EApp (EApp (EApp (EVar "usesAt") (EVar "startOf")) (EIf (EApp (EApp (EVar "about") (EVar "old")) (EVar "f")) (EVar "kept") (EVar "renamed"))) (EVar "f"))))) (EVar "known"))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "f")) (EApp (EApp (EVar "each") (EVar "turn")) (EApp (EApp (EApp (EVar "useNear") (EVar "startOf")) (EVar "open")) (EVar "f"))))) (EApp (EApp (EVar "filter") (ELam ((PVar "f")) (EBinOp "&&" (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EFieldAccess (EVar "f") "fdFile")) (EVar "files"))) (EApp (EVar "not") (EApp (EApp (EVar "unknownField") (ELit (LString ""))) (EVar "f")))))) (EVar "errors")))) (DoExpr (EApp (EVar "H.size") (EVar "turned")))))
(DTypeSig false "placeOf" (TyFun (TyCon "Site") (TyCon "String")))
(DFunDef false "placeOf" ((PCon "Site" (PVar "path") (PCon "Loc" PWild (PVar "line") (PVar "col") PWild PWild))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EVar "line"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EVar "col"))) (ELit (LString ""))))
(DTypeSig false "byFile" (TyFun (TyApp (TyCon "List") (TyCon "Site")) (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Site")))))
(DFunDef false "byFile" ((PVar "sites")) (EBlock (DoLet false false (PVar "table") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PAs "site" (PCon "Site" (PVar "path") PWild))) (EApp (EApp (EApp (EVar "hmSet") (EVar "path")) (EBinOp "::" (EVar "site") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "path")) (EVar "table"))))) (EVar "table")))) (EApp (EVar "reverse") (EVar "sites")))) (DoExpr (EVar "table"))))
(DTypeSig false "usesAt" (TyFun (TyFun (TyCon "Site") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Site"))) (TyFun (TyCon "Finding") (TyApp (TyCon "List") (TyCon "Site"))))))
(DFunDef false "usesAt" ((PVar "startOf") (PVar "candidates") (PVar "f")) (EMatch (EFieldAccess (EVar "f") "fdDiag") (arm (PCon "Diag" PWild PWild PWild (PCon "Some" (PCon "Loc" PWild (PVar "sl") (PVar "sc") (PVar "el") (PVar "ec"))) PWild PWild PWild) () (EBlock (DoLet false false (PVar "here") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EFieldAccess (EVar "f") "fdFile")) (EVar "candidates")))) (DoLet false false (PVar "inside") (EApp (EApp (EVar "filter") (ELam ((PVar "s")) (EBinOp "&&" (EBinOp ">=" (EApp (EVar "startOf") (EVar "s")) (ETuple (EVar "sl") (EVar "sc"))) (EBinOp "<" (EApp (EVar "startOf") (EVar "s")) (ETuple (EVar "el") (EVar "ec")))))) (EVar "here"))) (DoLet false false (PVar "above") (EApp (EApp (EVar "filter") (ELam ((PVar "s")) (EBinOp "<" (EApp (EVar "fst") (EApp (EVar "startOf") (EVar "s"))) (EVar "sl")))) (EVar "here"))) (DoLet false false (PVar "lineAbove") (EMatch (EApp (EVar "reverse") (EVar "above")) (arm (PList) () (EListLit)) (arm (PCons (PVar "last") PWild) () (EApp (EApp (EVar "filter") (ELam ((PVar "s")) (EBinOp "==" (EApp (EVar "fst") (EApp (EVar "startOf") (EVar "s"))) (EApp (EVar "fst") (EApp (EVar "startOf") (EVar "last")))))) (EVar "above"))))) (DoExpr (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "find") (ELam ((PVar "xs")) (EApp (EVar "not") (EApp (EVar "isEmpty") (EVar "xs"))))) (EListLit (EVar "inside") (EApp (EApp (EApp (EVar "useNear") (EVar "startOf")) (EVar "candidates")) (EVar "f")) (EVar "lineAbove"))))))) (arm PWild () (EListLit))))
(DTypeSig false "useNear" (TyFun (TyFun (TyCon "Site") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Site"))) (TyFun (TyCon "Finding") (TyApp (TyCon "List") (TyCon "Site"))))))
(DFunDef false "useNear" ((PVar "startOf") (PVar "candidates") (PVar "f")) (EMatch (EFieldAccess (EVar "f") "fdDiag") (arm (PCon "Diag" PWild PWild PWild (PCon "Some" (PCon "Loc" PWild (PVar "sl") (PVar "sc") (PVar "el") (PVar "ec"))) PWild PWild PWild) () (EBlock (DoLet false false (PVar "here") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EFieldAccess (EVar "f") "fdFile")) (EVar "candidates")))) (DoLet false false (PVar "onLine") (EApp (EApp (EVar "filter") (ELam ((PVar "s")) (EBinOp "==" (EApp (EVar "fst") (EApp (EVar "startOf") (EVar "s"))) (EVar "sl")))) (EVar "here"))) (DoExpr (EMatch (ETuple (EApp (EApp (EVar "filter") (ELam ((PVar "s")) (EBinOp "==" (EApp (EVar "startOf") (EVar "s")) (ETuple (EVar "el") (EBinOp "+" (EVar "ec") (ELit (LInt 1))))))) (EVar "here")) (EApp (EVar "reverse") (EApp (EApp (EVar "filter") (ELam ((PVar "s")) (EBinOp "<" (EApp (EVar "snd") (EApp (EVar "startOf") (EVar "s"))) (EVar "sc")))) (EVar "onLine")))) (arm (PTuple (PCons (PVar "read") PWild) PWild) () (EListLit (EVar "read"))) (arm (PTuple PWild (PCons (PVar "last") PWild)) () (EListLit (EVar "last"))) (arm PWild () (EApp (EApp (EVar "take") (ELit (LInt 1))) (EVar "onLine"))))))) (arm PWild () (EListLit))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "diagnostic_value") ((mem "Diag" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" true))))
(DUse false (UseGroup ("hash_map") ((mem "HashMap" false) (mem "get" false "hmGet") (mem "insertInPlace" false "hmSet") (mem "new" false "hmNew"))))
(DUse false (UseAlias ("hash_map") "H"))
(DUse false (UseGroup ("list") ((mem "reverse" false) (mem "take" false))))
(DUse false (UseGroup ("string") ((mem "startsWith" false))))
(DUse false (UseGroup ("tools" "agent_symbols") ((mem "Site" true))))
(DUse false (UseGroup ("tools" "diagnostic_delta") ((mem "Finding" true))))
(DData Public "FieldCheck" () ((variant "FieldCheck" (ConNamed (field "fcErrors" (TyApp (TyCon "List") (TyCon "Finding"))) (field "fcWhyNot" (TyApp (TyCon "Option") (TyCon "String"))) (field "fcUnread" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DData Public "Choice" () ((variant "Kept" (ConPos)) (variant "Renamed" (ConPos)) (variant "Settled" (ConPos))) ())
(DImpl true "Eq" ((TyCon "Choice")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Kept") (PCon "Kept")) () (EVar "True")) (arm (PTuple (PCon "Renamed") (PCon "Renamed")) () (EVar "True")) (arm (PTuple (PCon "Settled") (PCon "Settled")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DTypeAlias true "Choices" () (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Choice")))
(DTypeSig true "undecidedAll" (TyFun (TyApp (TyCon "List") (TyCon "Site")) (TyCon "Choices")))
(DFunDef false "undecidedAll" ((PVar "sites")) (EBlock (DoLet false false (PVar "table") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "s")) (EApp (EApp (EApp (EVar "hmSet") (EApp (EVar "placeOf") (EVar "s"))) (EVar "Kept")) (EVar "table")))) (EVar "sites"))) (DoExpr (EVar "table"))))
(DTypeSig true "renamedAmong" (TyFun (TyCon "Choices") (TyFun (TyApp (TyCon "List") (TyCon "Site")) (TyApp (TyCon "List") (TyCon "Site")))))
(DFunDef false "renamedAmong" ((PVar "choices")) (EApp (EMethodRef "filter") (ELam ((PVar "s")) (EBinOp "==" (EApp (EApp (EVar "hmGet") (EApp (EVar "placeOf") (EVar "s"))) (EVar "choices")) (EApp (EVar "Some") (EVar "Renamed"))))))
(DTypeSig true "settle" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyFun (TyCon "Site") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyFun (TyApp (TyCon "List") (TyCon "Site")) (TyFun (TyCon "Choices") (TyFun (TyApp (TyCon "List") (TyCon "Finding")) (TyCon "Int"))))))))
(DFunDef false "settle" ((PVar "old") (PVar "new") (PVar "startOf") (PVar "sites") (PVar "choices") (PVar "errors")) (EBlock (DoLet false true (PVar "having") (ELam ((PVar "isIn")) (EApp (EVar "byFile") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "s")) (EApp (EVar "isIn") (EApp (EApp (EVar "optionOr") (EVar "Settled")) (EApp (EApp (EVar "hmGet") (EApp (EVar "placeOf") (EVar "s"))) (EVar "choices")))))) (EVar "sites"))))) (DoLet false false (PVar "kept") (EApp (EVar "having") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "Kept"))))) (DoLet false false (PVar "renamed") (EApp (EVar "having") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "Renamed"))))) (DoLet false false (PVar "open") (EApp (EVar "having") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (EVar "Settled"))))) (DoLet false true (PVar "unknownField") (ELam ((PVar "name")) (ELam ((PVar "f")) (EBlock (DoLet false false (PCon "Diag" PWild PWild (PVar "message") PWild PWild PWild PWild) (EFieldAccess (EVar "f") "fdDiag")) (DoExpr (EApp (EApp (EVar "startsWith") (EBinOp "++" (EBinOp "++" (ELit (LString "no field `")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "")))) (EVar "message"))))))) (DoLet false true (PVar "about") (ELam ((PVar "name")) (EApp (EVar "unknownField") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "`")))))) (DoLet false false (PVar "turned") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false true (PVar "turn") (ELam ((PVar "s")) (EMatch (EApp (EApp (EVar "hmGet") (EApp (EVar "placeOf") (EVar "s"))) (EVar "choices")) (arm (PCon "Some" (PVar "choice")) ((GBool (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EApp (EVar "placeOf") (EVar "s"))) (EVar "turned"))))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EApp (EVar "placeOf") (EVar "s"))) (ELit LUnit)) (EVar "turned"))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EApp (EVar "placeOf") (EVar "s"))) (EIf (EBinOp "==" (EVar "choice") (EVar "Kept")) (EVar "Renamed") (EVar "Settled"))) (EVar "choices"))))) (arm PWild () (ELit LUnit))))) (DoLet false false (PVar "known") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "f")) (EBinOp "||" (EApp (EApp (EVar "about") (EVar "old")) (EVar "f")) (EApp (EApp (EVar "about") (EVar "new")) (EVar "f"))))) (EVar "errors"))) (DoLet false false (PVar "files") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "f")) (EApp (EApp (EApp (EVar "hmSet") (EFieldAccess (EVar "f") "fdFile")) (ELit LUnit)) (EVar "files")))) (EVar "known"))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "f")) (EApp (EApp (EDictApp "each") (EVar "turn")) (EApp (EApp (EApp (EVar "usesAt") (EVar "startOf")) (EIf (EApp (EApp (EVar "about") (EVar "old")) (EVar "f")) (EVar "kept") (EVar "renamed"))) (EVar "f"))))) (EVar "known"))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "f")) (EApp (EApp (EDictApp "each") (EVar "turn")) (EApp (EApp (EApp (EVar "useNear") (EVar "startOf")) (EVar "open")) (EVar "f"))))) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "f")) (EBinOp "&&" (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EFieldAccess (EVar "f") "fdFile")) (EVar "files"))) (EApp (EVar "not") (EApp (EApp (EVar "unknownField") (ELit (LString ""))) (EVar "f")))))) (EVar "errors")))) (DoExpr (EApp (EVar "H.size") (EVar "turned")))))
(DTypeSig false "placeOf" (TyFun (TyCon "Site") (TyCon "String")))
(DFunDef false "placeOf" ((PCon "Site" (PVar "path") (PCon "Loc" PWild (PVar "line") (PVar "col") PWild PWild))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EVar "line"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EVar "col"))) (ELit (LString ""))))
(DTypeSig false "byFile" (TyFun (TyApp (TyCon "List") (TyCon "Site")) (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Site")))))
(DFunDef false "byFile" ((PVar "sites")) (EBlock (DoLet false false (PVar "table") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PAs "site" (PCon "Site" (PVar "path") PWild))) (EApp (EApp (EApp (EVar "hmSet") (EVar "path")) (EBinOp "::" (EVar "site") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "path")) (EVar "table"))))) (EVar "table")))) (EApp (EVar "reverse") (EVar "sites")))) (DoExpr (EVar "table"))))
(DTypeSig false "usesAt" (TyFun (TyFun (TyCon "Site") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Site"))) (TyFun (TyCon "Finding") (TyApp (TyCon "List") (TyCon "Site"))))))
(DFunDef false "usesAt" ((PVar "startOf") (PVar "candidates") (PVar "f")) (EMatch (EFieldAccess (EVar "f") "fdDiag") (arm (PCon "Diag" PWild PWild PWild (PCon "Some" (PCon "Loc" PWild (PVar "sl") (PVar "sc") (PVar "el") (PVar "ec"))) PWild PWild PWild) () (EBlock (DoLet false false (PVar "here") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EFieldAccess (EVar "f") "fdFile")) (EVar "candidates")))) (DoLet false false (PVar "inside") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "s")) (EBinOp "&&" (EBinOp ">=" (EApp (EVar "startOf") (EVar "s")) (ETuple (EVar "sl") (EVar "sc"))) (EBinOp "<" (EApp (EVar "startOf") (EVar "s")) (ETuple (EVar "el") (EVar "ec")))))) (EVar "here"))) (DoLet false false (PVar "above") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "s")) (EBinOp "<" (EApp (EVar "fst") (EApp (EVar "startOf") (EVar "s"))) (EVar "sl")))) (EVar "here"))) (DoLet false false (PVar "lineAbove") (EMatch (EApp (EVar "reverse") (EVar "above")) (arm (PList) () (EListLit)) (arm (PCons (PVar "last") PWild) () (EApp (EApp (EMethodRef "filter") (ELam ((PVar "s")) (EBinOp "==" (EApp (EVar "fst") (EApp (EVar "startOf") (EVar "s"))) (EApp (EVar "fst") (EApp (EVar "startOf") (EVar "last")))))) (EVar "above"))))) (DoExpr (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EDictApp "find") (ELam ((PVar "xs")) (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EVar "xs"))))) (EListLit (EVar "inside") (EApp (EApp (EApp (EVar "useNear") (EVar "startOf")) (EVar "candidates")) (EVar "f")) (EVar "lineAbove"))))))) (arm PWild () (EListLit))))
(DTypeSig false "useNear" (TyFun (TyFun (TyCon "Site") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Site"))) (TyFun (TyCon "Finding") (TyApp (TyCon "List") (TyCon "Site"))))))
(DFunDef false "useNear" ((PVar "startOf") (PVar "candidates") (PVar "f")) (EMatch (EFieldAccess (EVar "f") "fdDiag") (arm (PCon "Diag" PWild PWild PWild (PCon "Some" (PCon "Loc" PWild (PVar "sl") (PVar "sc") (PVar "el") (PVar "ec"))) PWild PWild PWild) () (EBlock (DoLet false false (PVar "here") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EFieldAccess (EVar "f") "fdFile")) (EVar "candidates")))) (DoLet false false (PVar "onLine") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "s")) (EBinOp "==" (EApp (EVar "fst") (EApp (EVar "startOf") (EVar "s"))) (EVar "sl")))) (EVar "here"))) (DoExpr (EMatch (ETuple (EApp (EApp (EMethodRef "filter") (ELam ((PVar "s")) (EBinOp "==" (EApp (EVar "startOf") (EVar "s")) (ETuple (EVar "el") (EBinOp "+" (EVar "ec") (ELit (LInt 1))))))) (EVar "here")) (EApp (EVar "reverse") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "s")) (EBinOp "<" (EApp (EVar "snd") (EApp (EVar "startOf") (EVar "s"))) (EVar "sc")))) (EVar "onLine")))) (arm (PTuple (PCons (PVar "read") PWild) PWild) () (EListLit (EVar "read"))) (arm (PTuple PWild (PCons (PVar "last") PWild)) () (EListLit (EVar "last"))) (arm PWild () (EApp (EApp (EVar "take") (ELit (LInt 1))) (EVar "onLine"))))))) (arm PWild () (EListLit))))
