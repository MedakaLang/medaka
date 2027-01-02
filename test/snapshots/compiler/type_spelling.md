# META
source_lines=176
stages=DESUGAR,MARK
# SOURCE
-- type_spelling: how a diagnostic or a signature writes the name of a type.  Two modules
-- may each declare a `Config`, and a program its own `Option`; the name is printed bare
-- where the reader takes it for the type it is, and with its module (`core.Option`)
-- where not.  An effect label that shares its spelling with another of the same row is
-- told apart by `renderAtoms` (compiler/types/effect_rows.mdk).

import frontend.ast.{
  Ident(..), NameRef(..), Ty(..), TyConOrigin(..), identOriginOf, sameTyConHead
}
import types.repr.{Mono(..), Scheme(..), VecObl(..), normalize, qualifiedLabel}
import types.effect_domain.{Param(..), domainKey, orderKey, orderLabel}
import types.effect_rows.{Atom(..), EffLabel(..), EffRow(..), effrowNorm}
import list.{drop, head, sortOn, take}
import support.ordmap.{
  OrdMap, omEmpty, omFromNames, omHasKey, omInsert, omKeys, omLookup
}
import support.util.{anyList, filterList, listLen}

-- The place a type is printed for.
export data TypeScope = TypeScope {
  -- Does the bare name mean another declaration there than the one at this origin?
  meansAnother : String -> TyConOrigin -> Bool,
  -- The module the printed file is, where it was checked as a file of no module.
  fileModule : Option String,
  -- The label a qualifier there writes a literal of this element's domain under.
  domainLabel : Param -> Option String,
}

-- A place whose names are not known: every bare name means what it is printed for.
export
anyScope : TypeScope
anyScope = TypeScope {
  meansAnother = _ _ => False,
  fileModule = None,
  domainLabel = orderLabel,
}

-- [scope] for the types of the file that is the module [mid].
export
scopeOfFile : String -> TypeScope -> TypeScope
scopeOfFile mid scope = { scope | fileModule = Some mid }

-- The names of a module, given what each bare type name means in it and the labels it
-- can write, each with the top of its domain.
export
typeScopeOf : (String -> Option NameRef) ->
  (Unit -> List (String, Param)) ->
  TypeScope
typeScopeOf meaning labels =
  let another n o = match (meaning n, identOriginOf o)
    (Some (Global (Ident _ meant _)), Some origin) => meant /= origin
    _ => False
  { anyScope | meansAnother = another, domainLabel = labelAmong labels }

-- The label a literal in the domain of [p] is written under in [scope]; None for one
-- written with no label, and where no label in scope has that domain.
export
labelIn : TypeScope -> Param -> Option String
labelIn scope p = scope.domainLabel p

-- The label among [labels] that reads a literal in the domain of [p]: the built-in one
-- of its order where that is there, as no spelling is kept of the label an authority
-- was written under.  None for text and for a set, which are written with no label.
labelAmong : (Unit -> List (String, Param)) -> Param -> Option String
labelAmong _ (PUnit | PPrefix _ | PSet _) = None
labelAmong labels p =
  let reading =
    filterList
      ((_, top) => domainKey top == domainKey p && orderKey top == orderKey p)
      (labels ())
  let usual = orderLabel p
  map
    fst
    (orElse
      (find ((l, _) => Some l == usual) reading)
      (head (sortOn fst reading)))

-- [ts], the types of one message or one signature, with the names a reader would take
-- for another type qualified by their module: a name [scope] gives another meaning, and
-- one that two different types of [ts] share.  Every other name stays bare.
export
qualifyTypes : TypeScope -> List Mono -> List Mono
qualifyTypes scope ts = match mistakenNames scope (fold typeOrigins omEmpty ts)
  [] => ts
  names => map (withQualified (omFromNames names omEmpty)) ts

-- Every type constructor a written type names, with its declaration.
export
writtenHeads : Ty -> List (String, TyConOrigin)
writtenHeads (TyCon { tyConName = n, tyConOrigin = o }) = [(n, o)]
writtenHeads (TyFun a b) = writtenHeads a ++ writtenHeads b
writtenHeads (TyApp a b) = writtenHeads a ++ writtenHeads b
writtenHeads (TyTuple ts) = flatMap writtenHeads ts
writtenHeads (TyEffect _ _ t) = writtenHeads t
writtenHeads (TyConstrained _ t) = writtenHeads t
writtenHeads (TyNamed _ t _) = writtenHeads t
writtenHeads (TyQual t _ _) = writtenHeads t
writtenHeads (TyRow _ _ _ | TyAuth _ _ | TyVar _) = []

-- The names of [origins], each with the declarations it stands for, that a reader
-- would take for another type.
mistakenNames : TypeScope -> OrdMap (List TyConOrigin) -> List String
mistakenNames scope origins =
  let mistaken n = match omLookup n origins
    Some [o] => scope.meansAnother n o
    Some (_ :: _ :: _) => True
    _ => False
  filterList mistaken (omKeys origins)

noteOrigin : String ->
  TyConOrigin ->
  OrdMap (List TyConOrigin) ->
  OrdMap (List TyConOrigin)
noteOrigin n o acc =
  let seen = optionOr [] (omLookup n acc)
  if anyList (known => sameTyConHead n known n o) seen then
    acc
  else
    omInsert n (o :: seen) acc

-- The distinct declarations each type name of a type stands for, added to [acc].
typeOrigins : OrdMap (List TyConOrigin) -> Mono -> OrdMap (List TyConOrigin)
typeOrigins acc t = match normalize t
  TApp f x => typeOrigins (typeOrigins acc f) x
  TFun d _ r => typeOrigins (typeOrigins acc d) r
  TQual inner _ => typeOrigins acc inner
  TCon n o => noteOrigin n o acc
  TVar _ | TRigid _ | TEff _ | TAuth _ => acc

-- The result is only printed: a `TRigid` prints as the name it holds.
withQualified : OrdMap Unit -> Mono -> Mono
withQualified names t = match normalize t
  TApp f x => TApp (withQualified names f) (withQualified names x)
  TFun d row r => TFun (withQualified names d) row (withQualified names r)
  TQual inner q => TQual (withQualified names inner) q
  TCon n o => if omHasKey n names then TRigid (qualifiedLabel o n) else t
  TVar _ | TRigid _ | TEff _ | TAuth _ => t

-- A scheme and its context as a reader whose names [scope] knows sees them
-- (`qualifyTypes`).
export
qualifyScheme : TypeScope -> List VecObl -> Scheme -> (List VecObl, Scheme)
qualifyScheme scope cons (s@(Forall tvs evs avs residual force t)) =
  match qualifyTypes scope (t :: flatMap (o => o.voArgs) cons)
    body :: args => match scope.fileModule
      None => (withArgs cons args, Forall tvs evs avs residual force body)
      Some mid => (
        withArgs cons (map (inFileOf mid) args),
        Forall tvs evs avs residual (rowInFileOf mid force) (inFileOf mid body),
      )
    [] => (cons, s)

-- [t] with the labels of the file itself given to the module [mid] the file is.
inFileOf : String -> Mono -> Mono
inFileOf mid t = match normalize t
  TApp f x => TApp (inFileOf mid f) (inFileOf mid x)
  TFun d row r => TFun (inFileOf mid d) (rowInFileOf mid row) (inFileOf mid r)
  TQual inner q => TQual (inFileOf mid inner) q
  TEff row => TEff (rowInFileOf mid row)
  TVar _ | TCon _ _ | TRigid _ | TAuth _ => t

rowInFileOf : String -> EffRow -> EffRow
rowInFileOf mid row =
  let placed atom = match atom
    Atom (EffLabel name (OriginModule "__user__")) q =>
      Atom (EffLabel name (OriginModule mid)) q
    _ => atom
  let (EffRow atoms tail) = effrowNorm row
  EffRow (map placed atoms) tail

-- [cons] with their arguments replaced, in order, by [args].
withArgs : List VecObl -> List Mono -> List VecObl
withArgs [] _ = []
withArgs (o :: rest) args =
  let n = listLen o.voArgs
  { o | voArgs = take n args } :: withArgs rest (drop n args)
# DESUGAR
(DUse false (UseGroup ("frontend" "ast") ((mem "Ident" true) (mem "NameRef" true) (mem "Ty" true) (mem "TyConOrigin" true) (mem "identOriginOf" false) (mem "sameTyConHead" false))))
(DUse false (UseGroup ("types" "repr") ((mem "Mono" true) (mem "Scheme" true) (mem "VecObl" true) (mem "normalize" false) (mem "qualifiedLabel" false))))
(DUse false (UseGroup ("types" "effect_domain") ((mem "Param" true) (mem "domainKey" false) (mem "orderKey" false) (mem "orderLabel" false))))
(DUse false (UseGroup ("types" "effect_rows") ((mem "Atom" true) (mem "EffLabel" true) (mem "EffRow" true) (mem "effrowNorm" false))))
(DUse false (UseGroup ("list") ((mem "drop" false) (mem "head" false) (mem "sortOn" false) (mem "take" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromNames" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omKeys" false) (mem "omLookup" false))))
(DUse false (UseGroup ("support" "util") ((mem "anyList" false) (mem "filterList" false) (mem "listLen" false))))
(DData Abstract "TypeScope" () ((variant "TypeScope" (ConNamed (field "meansAnother" (TyFun (TyCon "String") (TyFun (TyCon "TyConOrigin") (TyCon "Bool")))) (field "fileModule" (TyApp (TyCon "Option") (TyCon "String"))) (field "domainLabel" (TyFun (TyCon "Param") (TyApp (TyCon "Option") (TyCon "String"))))))) ())
(DTypeSig true "anyScope" (TyCon "TypeScope"))
(DFunDef false "anyScope" () (ERecordCreate "TypeScope" ((fa "meansAnother" (ELam (PWild PWild) (EVar "False"))) (fa "fileModule" (EVar "None")) (fa "domainLabel" (EVar "orderLabel")))))
(DTypeSig true "scopeOfFile" (TyFun (TyCon "String") (TyFun (TyCon "TypeScope") (TyCon "TypeScope"))))
(DFunDef false "scopeOfFile" ((PVar "mid") (PVar "scope")) (ERecordUpdate (EVar "scope") ((fa "fileModule" (EApp (EVar "Some") (EVar "mid"))))))
(DTypeSig true "typeScopeOf" (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "NameRef"))) (TyFun (TyFun (TyCon "Unit") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param")))) (TyCon "TypeScope"))))
(DFunDef false "typeScopeOf" ((PVar "meaning") (PVar "labels")) (EBlock (DoLet false true (PVar "another") (ELam ((PVar "n")) (ELam ((PVar "o")) (EMatch (ETuple (EApp (EVar "meaning") (EVar "n")) (EApp (EVar "identOriginOf") (EVar "o"))) (arm (PTuple (PCon "Some" (PCon "Global" (PCon "Ident" PWild (PVar "meant") PWild))) (PCon "Some" (PVar "origin"))) () (EBinOp "/=" (EVar "meant") (EVar "origin"))) (arm PWild () (EVar "False")))))) (DoExpr (ERecordUpdate (EVar "anyScope") ((fa "meansAnother" (EVar "another")) (fa "domainLabel" (EApp (EVar "labelAmong") (EVar "labels"))))))))
(DTypeSig true "labelIn" (TyFun (TyCon "TypeScope") (TyFun (TyCon "Param") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "labelIn" ((PVar "scope") (PVar "p")) (EApp (EFieldAccess (EVar "scope") "domainLabel") (EVar "p")))
(DTypeSig false "labelAmong" (TyFun (TyFun (TyCon "Unit") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param")))) (TyFun (TyCon "Param") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "labelAmong" (PWild (POr (PCon "PUnit") (PCon "PPrefix" PWild) (PCon "PSet" PWild))) (EVar "None"))
(DFunDef false "labelAmong" ((PVar "labels") (PVar "p")) (EBlock (DoLet false false (PVar "reading") (EApp (EApp (EVar "filterList") (ELam ((PTuple PWild (PVar "top"))) (EBinOp "&&" (EBinOp "==" (EApp (EVar "domainKey") (EVar "top")) (EApp (EVar "domainKey") (EVar "p"))) (EBinOp "==" (EApp (EVar "orderKey") (EVar "top")) (EApp (EVar "orderKey") (EVar "p")))))) (EApp (EVar "labels") (ELit LUnit)))) (DoLet false false (PVar "usual") (EApp (EVar "orderLabel") (EVar "p"))) (DoExpr (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EApp (EVar "orElse") (EApp (EApp (EVar "find") (ELam ((PTuple (PVar "l") PWild)) (EBinOp "==" (EApp (EVar "Some") (EVar "l")) (EVar "usual")))) (EVar "reading"))) (EApp (EVar "head") (EApp (EApp (EVar "sortOn") (EVar "fst")) (EVar "reading"))))))))
(DTypeSig true "qualifyTypes" (TyFun (TyCon "TypeScope") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyCon "Mono")))))
(DFunDef false "qualifyTypes" ((PVar "scope") (PVar "ts")) (EMatch (EApp (EApp (EVar "mistakenNames") (EVar "scope")) (EApp (EApp (EApp (EVar "fold") (EVar "typeOrigins")) (EVar "omEmpty")) (EVar "ts"))) (arm (PList) () (EVar "ts")) (arm (PVar "names") () (EApp (EApp (EVar "map") (EApp (EVar "withQualified") (EApp (EApp (EVar "omFromNames") (EVar "names")) (EVar "omEmpty")))) (EVar "ts")))))
(DTypeSig true "writtenHeads" (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TyConOrigin")))))
(DFunDef false "writtenHeads" ((PRec "TyCon" ((rf "tyConName" (PVar "n")) (rf "tyConOrigin" (PVar "o"))) false)) (EListLit (ETuple (EVar "n") (EVar "o"))))
(DFunDef false "writtenHeads" ((PCon "TyFun" (PVar "a") (PVar "b"))) (EBinOp "++" (EApp (EVar "writtenHeads") (EVar "a")) (EApp (EVar "writtenHeads") (EVar "b"))))
(DFunDef false "writtenHeads" ((PCon "TyApp" (PVar "a") (PVar "b"))) (EBinOp "++" (EApp (EVar "writtenHeads") (EVar "a")) (EApp (EVar "writtenHeads") (EVar "b"))))
(DFunDef false "writtenHeads" ((PCon "TyTuple" (PVar "ts"))) (EApp (EApp (EVar "flatMap") (EVar "writtenHeads")) (EVar "ts")))
(DFunDef false "writtenHeads" ((PCon "TyEffect" PWild PWild (PVar "t"))) (EApp (EVar "writtenHeads") (EVar "t")))
(DFunDef false "writtenHeads" ((PCon "TyConstrained" PWild (PVar "t"))) (EApp (EVar "writtenHeads") (EVar "t")))
(DFunDef false "writtenHeads" ((PCon "TyNamed" PWild (PVar "t") PWild)) (EApp (EVar "writtenHeads") (EVar "t")))
(DFunDef false "writtenHeads" ((PCon "TyQual" (PVar "t") PWild PWild)) (EApp (EVar "writtenHeads") (EVar "t")))
(DFunDef false "writtenHeads" ((POr (PCon "TyRow" PWild PWild PWild) (PCon "TyAuth" PWild PWild) (PCon "TyVar" PWild))) (EListLit))
(DTypeSig false "mistakenNames" (TyFun (TyCon "TypeScope") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "TyConOrigin"))) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "mistakenNames" ((PVar "scope") (PVar "origins")) (EBlock (DoLet false true (PVar "mistaken") (ELam ((PVar "n")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "n")) (EVar "origins")) (arm (PCon "Some" (PList (PVar "o"))) () (EApp (EApp (EFieldAccess (EVar "scope") "meansAnother") (EVar "n")) (EVar "o"))) (arm (PCon "Some" (PCons PWild (PCons PWild PWild))) () (EVar "True")) (arm PWild () (EVar "False"))))) (DoExpr (EApp (EApp (EVar "filterList") (EVar "mistaken")) (EApp (EVar "omKeys") (EVar "origins"))))))
(DTypeSig false "noteOrigin" (TyFun (TyCon "String") (TyFun (TyCon "TyConOrigin") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "TyConOrigin"))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "TyConOrigin")))))))
(DFunDef false "noteOrigin" ((PVar "n") (PVar "o") (PVar "acc")) (EBlock (DoLet false false (PVar "seen") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "n")) (EVar "acc")))) (DoExpr (EIf (EApp (EApp (EVar "anyList") (ELam ((PVar "known")) (EApp (EApp (EApp (EApp (EVar "sameTyConHead") (EVar "n")) (EVar "known")) (EVar "n")) (EVar "o")))) (EVar "seen")) (EVar "acc") (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (EBinOp "::" (EVar "o") (EVar "seen"))) (EVar "acc"))))))
(DTypeSig false "typeOrigins" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "TyConOrigin"))) (TyFun (TyCon "Mono") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "TyConOrigin"))))))
(DFunDef false "typeOrigins" ((PVar "acc") (PVar "t")) (EMatch (EApp (EVar "normalize") (EVar "t")) (arm (PCon "TApp" (PVar "f") (PVar "x")) () (EApp (EApp (EVar "typeOrigins") (EApp (EApp (EVar "typeOrigins") (EVar "acc")) (EVar "f"))) (EVar "x"))) (arm (PCon "TFun" (PVar "d") PWild (PVar "r")) () (EApp (EApp (EVar "typeOrigins") (EApp (EApp (EVar "typeOrigins") (EVar "acc")) (EVar "d"))) (EVar "r"))) (arm (PCon "TQual" (PVar "inner") PWild) () (EApp (EApp (EVar "typeOrigins") (EVar "acc")) (EVar "inner"))) (arm (PCon "TCon" (PVar "n") (PVar "o")) () (EApp (EApp (EApp (EVar "noteOrigin") (EVar "n")) (EVar "o")) (EVar "acc"))) (arm (POr (PCon "TVar" PWild) (PCon "TRigid" PWild) (PCon "TEff" PWild) (PCon "TAuth" PWild)) () (EVar "acc"))))
(DTypeSig false "withQualified" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "Mono") (TyCon "Mono"))))
(DFunDef false "withQualified" ((PVar "names") (PVar "t")) (EMatch (EApp (EVar "normalize") (EVar "t")) (arm (PCon "TApp" (PVar "f") (PVar "x")) () (EApp (EApp (EVar "TApp") (EApp (EApp (EVar "withQualified") (EVar "names")) (EVar "f"))) (EApp (EApp (EVar "withQualified") (EVar "names")) (EVar "x")))) (arm (PCon "TFun" (PVar "d") (PVar "row") (PVar "r")) () (EApp (EApp (EApp (EVar "TFun") (EApp (EApp (EVar "withQualified") (EVar "names")) (EVar "d"))) (EVar "row")) (EApp (EApp (EVar "withQualified") (EVar "names")) (EVar "r")))) (arm (PCon "TQual" (PVar "inner") (PVar "q")) () (EApp (EApp (EVar "TQual") (EApp (EApp (EVar "withQualified") (EVar "names")) (EVar "inner"))) (EVar "q"))) (arm (PCon "TCon" (PVar "n") (PVar "o")) () (EIf (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "names")) (EApp (EVar "TRigid") (EApp (EApp (EVar "qualifiedLabel") (EVar "o")) (EVar "n"))) (EVar "t"))) (arm (POr (PCon "TVar" PWild) (PCon "TRigid" PWild) (PCon "TEff" PWild) (PCon "TAuth" PWild)) () (EVar "t"))))
(DTypeSig true "qualifyScheme" (TyFun (TyCon "TypeScope") (TyFun (TyApp (TyCon "List") (TyCon "VecObl")) (TyFun (TyCon "Scheme") (TyTuple (TyApp (TyCon "List") (TyCon "VecObl")) (TyCon "Scheme"))))))
(DFunDef false "qualifyScheme" ((PVar "scope") (PVar "cons") (PAs "s" (PCon "Forall" (PVar "tvs") (PVar "evs") (PVar "avs") (PVar "residual") (PVar "force") (PVar "t")))) (EMatch (EApp (EApp (EVar "qualifyTypes") (EVar "scope")) (EBinOp "::" (EVar "t") (EApp (EApp (EVar "flatMap") (ELam ((PVar "o")) (EFieldAccess (EVar "o") "voArgs"))) (EVar "cons")))) (arm (PCons (PVar "body") (PVar "args")) () (EMatch (EFieldAccess (EVar "scope") "fileModule") (arm (PCon "None") () (ETuple (EApp (EApp (EVar "withArgs") (EVar "cons")) (EVar "args")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Forall") (EVar "tvs")) (EVar "evs")) (EVar "avs")) (EVar "residual")) (EVar "force")) (EVar "body")))) (arm (PCon "Some" (PVar "mid")) () (ETuple (EApp (EApp (EVar "withArgs") (EVar "cons")) (EApp (EApp (EVar "map") (EApp (EVar "inFileOf") (EVar "mid"))) (EVar "args"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Forall") (EVar "tvs")) (EVar "evs")) (EVar "avs")) (EVar "residual")) (EApp (EApp (EVar "rowInFileOf") (EVar "mid")) (EVar "force"))) (EApp (EApp (EVar "inFileOf") (EVar "mid")) (EVar "body"))))))) (arm (PList) () (ETuple (EVar "cons") (EVar "s")))))
(DTypeSig false "inFileOf" (TyFun (TyCon "String") (TyFun (TyCon "Mono") (TyCon "Mono"))))
(DFunDef false "inFileOf" ((PVar "mid") (PVar "t")) (EMatch (EApp (EVar "normalize") (EVar "t")) (arm (PCon "TApp" (PVar "f") (PVar "x")) () (EApp (EApp (EVar "TApp") (EApp (EApp (EVar "inFileOf") (EVar "mid")) (EVar "f"))) (EApp (EApp (EVar "inFileOf") (EVar "mid")) (EVar "x")))) (arm (PCon "TFun" (PVar "d") (PVar "row") (PVar "r")) () (EApp (EApp (EApp (EVar "TFun") (EApp (EApp (EVar "inFileOf") (EVar "mid")) (EVar "d"))) (EApp (EApp (EVar "rowInFileOf") (EVar "mid")) (EVar "row"))) (EApp (EApp (EVar "inFileOf") (EVar "mid")) (EVar "r")))) (arm (PCon "TQual" (PVar "inner") (PVar "q")) () (EApp (EApp (EVar "TQual") (EApp (EApp (EVar "inFileOf") (EVar "mid")) (EVar "inner"))) (EVar "q"))) (arm (PCon "TEff" (PVar "row")) () (EApp (EVar "TEff") (EApp (EApp (EVar "rowInFileOf") (EVar "mid")) (EVar "row")))) (arm (POr (PCon "TVar" PWild) (PCon "TCon" PWild PWild) (PCon "TRigid" PWild) (PCon "TAuth" PWild)) () (EVar "t"))))
(DTypeSig false "rowInFileOf" (TyFun (TyCon "String") (TyFun (TyCon "EffRow") (TyCon "EffRow"))))
(DFunDef false "rowInFileOf" ((PVar "mid") (PVar "row")) (EBlock (DoLet false true (PVar "placed") (ELam ((PVar "atom")) (EMatch (EVar "atom") (arm (PCon "Atom" (PCon "EffLabel" (PVar "name") (PCon "OriginModule" (PLit (LString "__user__")))) (PVar "q")) () (EApp (EApp (EVar "Atom") (EApp (EApp (EVar "EffLabel") (EVar "name")) (EApp (EVar "OriginModule") (EVar "mid")))) (EVar "q"))) (arm PWild () (EVar "atom"))))) (DoLet false false (PCon "EffRow" (PVar "atoms") (PVar "tail")) (EApp (EVar "effrowNorm") (EVar "row"))) (DoExpr (EApp (EApp (EVar "EffRow") (EApp (EApp (EVar "map") (EVar "placed")) (EVar "atoms"))) (EVar "tail")))))
(DTypeSig false "withArgs" (TyFun (TyApp (TyCon "List") (TyCon "VecObl")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyCon "VecObl")))))
(DFunDef false "withArgs" ((PList) PWild) (EListLit))
(DFunDef false "withArgs" ((PCons (PVar "o") (PVar "rest")) (PVar "args")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "listLen") (EFieldAccess (EVar "o") "voArgs"))) (DoExpr (EBinOp "::" (ERecordUpdate (EVar "o") ((fa "voArgs" (EApp (EApp (EVar "take") (EVar "n")) (EVar "args"))))) (EApp (EApp (EVar "withArgs") (EVar "rest")) (EApp (EApp (EVar "drop") (EVar "n")) (EVar "args")))))))
# MARK
(DUse false (UseGroup ("frontend" "ast") ((mem "Ident" true) (mem "NameRef" true) (mem "Ty" true) (mem "TyConOrigin" true) (mem "identOriginOf" false) (mem "sameTyConHead" false))))
(DUse false (UseGroup ("types" "repr") ((mem "Mono" true) (mem "Scheme" true) (mem "VecObl" true) (mem "normalize" false) (mem "qualifiedLabel" false))))
(DUse false (UseGroup ("types" "effect_domain") ((mem "Param" true) (mem "domainKey" false) (mem "orderKey" false) (mem "orderLabel" false))))
(DUse false (UseGroup ("types" "effect_rows") ((mem "Atom" true) (mem "EffLabel" true) (mem "EffRow" true) (mem "effrowNorm" false))))
(DUse false (UseGroup ("list") ((mem "drop" false) (mem "head" false) (mem "sortOn" false) (mem "take" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromNames" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omKeys" false) (mem "omLookup" false))))
(DUse false (UseGroup ("support" "util") ((mem "anyList" false) (mem "filterList" false) (mem "listLen" false))))
(DData Abstract "TypeScope" () ((variant "TypeScope" (ConNamed (field "meansAnother" (TyFun (TyCon "String") (TyFun (TyCon "TyConOrigin") (TyCon "Bool")))) (field "fileModule" (TyApp (TyCon "Option") (TyCon "String"))) (field "domainLabel" (TyFun (TyCon "Param") (TyApp (TyCon "Option") (TyCon "String"))))))) ())
(DTypeSig true "anyScope" (TyCon "TypeScope"))
(DFunDef false "anyScope" () (ERecordCreate "TypeScope" ((fa "meansAnother" (ELam (PWild PWild) (EVar "False"))) (fa "fileModule" (EVar "None")) (fa "domainLabel" (EVar "orderLabel")))))
(DTypeSig true "scopeOfFile" (TyFun (TyCon "String") (TyFun (TyCon "TypeScope") (TyCon "TypeScope"))))
(DFunDef false "scopeOfFile" ((PVar "mid") (PVar "scope")) (ERecordUpdate (EVar "scope") ((fa "fileModule" (EApp (EVar "Some") (EVar "mid"))))))
(DTypeSig true "typeScopeOf" (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "NameRef"))) (TyFun (TyFun (TyCon "Unit") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param")))) (TyCon "TypeScope"))))
(DFunDef false "typeScopeOf" ((PVar "meaning") (PVar "labels")) (EBlock (DoLet false true (PVar "another") (ELam ((PVar "n")) (ELam ((PVar "o")) (EMatch (ETuple (EApp (EVar "meaning") (EVar "n")) (EApp (EVar "identOriginOf") (EVar "o"))) (arm (PTuple (PCon "Some" (PCon "Global" (PCon "Ident" PWild (PVar "meant") PWild))) (PCon "Some" (PVar "origin"))) () (EBinOp "/=" (EVar "meant") (EVar "origin"))) (arm PWild () (EVar "False")))))) (DoExpr (ERecordUpdate (EVar "anyScope") ((fa "meansAnother" (EVar "another")) (fa "domainLabel" (EApp (EVar "labelAmong") (EVar "labels"))))))))
(DTypeSig true "labelIn" (TyFun (TyCon "TypeScope") (TyFun (TyCon "Param") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "labelIn" ((PVar "scope") (PVar "p")) (EApp (EFieldAccess (EVar "scope") "domainLabel") (EVar "p")))
(DTypeSig false "labelAmong" (TyFun (TyFun (TyCon "Unit") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Param")))) (TyFun (TyCon "Param") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "labelAmong" (PWild (POr (PCon "PUnit") (PCon "PPrefix" PWild) (PCon "PSet" PWild))) (EVar "None"))
(DFunDef false "labelAmong" ((PVar "labels") (PVar "p")) (EBlock (DoLet false false (PVar "reading") (EApp (EApp (EVar "filterList") (ELam ((PTuple PWild (PVar "top"))) (EBinOp "&&" (EBinOp "==" (EApp (EVar "domainKey") (EVar "top")) (EApp (EVar "domainKey") (EVar "p"))) (EBinOp "==" (EApp (EVar "orderKey") (EVar "top")) (EApp (EVar "orderKey") (EVar "p")))))) (EApp (EVar "labels") (ELit LUnit)))) (DoLet false false (PVar "usual") (EApp (EVar "orderLabel") (EVar "p"))) (DoExpr (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EApp (EMethodRef "orElse") (EApp (EApp (EDictApp "find") (ELam ((PTuple (PVar "l") PWild)) (EBinOp "==" (EApp (EVar "Some") (EVar "l")) (EVar "usual")))) (EVar "reading"))) (EApp (EVar "head") (EApp (EApp (EVar "sortOn") (EVar "fst")) (EVar "reading"))))))))
(DTypeSig true "qualifyTypes" (TyFun (TyCon "TypeScope") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyCon "Mono")))))
(DFunDef false "qualifyTypes" ((PVar "scope") (PVar "ts")) (EMatch (EApp (EApp (EVar "mistakenNames") (EVar "scope")) (EApp (EApp (EApp (EMethodRef "fold") (EVar "typeOrigins")) (EVar "omEmpty")) (EVar "ts"))) (arm (PList) () (EVar "ts")) (arm (PVar "names") () (EApp (EApp (EMethodRef "map") (EApp (EVar "withQualified") (EApp (EApp (EVar "omFromNames") (EVar "names")) (EVar "omEmpty")))) (EVar "ts")))))
(DTypeSig true "writtenHeads" (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "TyConOrigin")))))
(DFunDef false "writtenHeads" ((PRec "TyCon" ((rf "tyConName" (PVar "n")) (rf "tyConOrigin" (PVar "o"))) false)) (EListLit (ETuple (EVar "n") (EVar "o"))))
(DFunDef false "writtenHeads" ((PCon "TyFun" (PVar "a") (PVar "b"))) (EBinOp "++" (EApp (EVar "writtenHeads") (EVar "a")) (EApp (EVar "writtenHeads") (EVar "b"))))
(DFunDef false "writtenHeads" ((PCon "TyApp" (PVar "a") (PVar "b"))) (EBinOp "++" (EApp (EVar "writtenHeads") (EVar "a")) (EApp (EVar "writtenHeads") (EVar "b"))))
(DFunDef false "writtenHeads" ((PCon "TyTuple" (PVar "ts"))) (EApp (EApp (EDictApp "flatMap") (EVar "writtenHeads")) (EVar "ts")))
(DFunDef false "writtenHeads" ((PCon "TyEffect" PWild PWild (PVar "t"))) (EApp (EVar "writtenHeads") (EVar "t")))
(DFunDef false "writtenHeads" ((PCon "TyConstrained" PWild (PVar "t"))) (EApp (EVar "writtenHeads") (EVar "t")))
(DFunDef false "writtenHeads" ((PCon "TyNamed" PWild (PVar "t") PWild)) (EApp (EVar "writtenHeads") (EVar "t")))
(DFunDef false "writtenHeads" ((PCon "TyQual" (PVar "t") PWild PWild)) (EApp (EVar "writtenHeads") (EVar "t")))
(DFunDef false "writtenHeads" ((POr (PCon "TyRow" PWild PWild PWild) (PCon "TyAuth" PWild PWild) (PCon "TyVar" PWild))) (EListLit))
(DTypeSig false "mistakenNames" (TyFun (TyCon "TypeScope") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "TyConOrigin"))) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "mistakenNames" ((PVar "scope") (PVar "origins")) (EBlock (DoLet false true (PVar "mistaken") (ELam ((PVar "n")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "n")) (EVar "origins")) (arm (PCon "Some" (PList (PVar "o"))) () (EApp (EApp (EFieldAccess (EVar "scope") "meansAnother") (EVar "n")) (EVar "o"))) (arm (PCon "Some" (PCons PWild (PCons PWild PWild))) () (EVar "True")) (arm PWild () (EVar "False"))))) (DoExpr (EApp (EApp (EVar "filterList") (EVar "mistaken")) (EApp (EVar "omKeys") (EVar "origins"))))))
(DTypeSig false "noteOrigin" (TyFun (TyCon "String") (TyFun (TyCon "TyConOrigin") (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "TyConOrigin"))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "TyConOrigin")))))))
(DFunDef false "noteOrigin" ((PVar "n") (PVar "o") (PVar "acc")) (EBlock (DoLet false false (PVar "seen") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "n")) (EVar "acc")))) (DoExpr (EIf (EApp (EApp (EVar "anyList") (ELam ((PVar "known")) (EApp (EApp (EApp (EApp (EVar "sameTyConHead") (EVar "n")) (EVar "known")) (EVar "n")) (EVar "o")))) (EVar "seen")) (EVar "acc") (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (EBinOp "::" (EVar "o") (EVar "seen"))) (EVar "acc"))))))
(DTypeSig false "typeOrigins" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "TyConOrigin"))) (TyFun (TyCon "Mono") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "TyConOrigin"))))))
(DFunDef false "typeOrigins" ((PVar "acc") (PVar "t")) (EMatch (EApp (EVar "normalize") (EVar "t")) (arm (PCon "TApp" (PVar "f") (PVar "x")) () (EApp (EApp (EVar "typeOrigins") (EApp (EApp (EVar "typeOrigins") (EVar "acc")) (EVar "f"))) (EVar "x"))) (arm (PCon "TFun" (PVar "d") PWild (PVar "r")) () (EApp (EApp (EVar "typeOrigins") (EApp (EApp (EVar "typeOrigins") (EVar "acc")) (EVar "d"))) (EVar "r"))) (arm (PCon "TQual" (PVar "inner") PWild) () (EApp (EApp (EVar "typeOrigins") (EVar "acc")) (EVar "inner"))) (arm (PCon "TCon" (PVar "n") (PVar "o")) () (EApp (EApp (EApp (EVar "noteOrigin") (EVar "n")) (EVar "o")) (EVar "acc"))) (arm (POr (PCon "TVar" PWild) (PCon "TRigid" PWild) (PCon "TEff" PWild) (PCon "TAuth" PWild)) () (EVar "acc"))))
(DTypeSig false "withQualified" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "Mono") (TyCon "Mono"))))
(DFunDef false "withQualified" ((PVar "names") (PVar "t")) (EMatch (EApp (EVar "normalize") (EVar "t")) (arm (PCon "TApp" (PVar "f") (PVar "x")) () (EApp (EApp (EVar "TApp") (EApp (EApp (EVar "withQualified") (EVar "names")) (EVar "f"))) (EApp (EApp (EVar "withQualified") (EVar "names")) (EVar "x")))) (arm (PCon "TFun" (PVar "d") (PVar "row") (PVar "r")) () (EApp (EApp (EApp (EVar "TFun") (EApp (EApp (EVar "withQualified") (EVar "names")) (EVar "d"))) (EVar "row")) (EApp (EApp (EVar "withQualified") (EVar "names")) (EVar "r")))) (arm (PCon "TQual" (PVar "inner") (PVar "q")) () (EApp (EApp (EVar "TQual") (EApp (EApp (EVar "withQualified") (EVar "names")) (EVar "inner"))) (EVar "q"))) (arm (PCon "TCon" (PVar "n") (PVar "o")) () (EIf (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "names")) (EApp (EVar "TRigid") (EApp (EApp (EVar "qualifiedLabel") (EVar "o")) (EVar "n"))) (EVar "t"))) (arm (POr (PCon "TVar" PWild) (PCon "TRigid" PWild) (PCon "TEff" PWild) (PCon "TAuth" PWild)) () (EVar "t"))))
(DTypeSig true "qualifyScheme" (TyFun (TyCon "TypeScope") (TyFun (TyApp (TyCon "List") (TyCon "VecObl")) (TyFun (TyCon "Scheme") (TyTuple (TyApp (TyCon "List") (TyCon "VecObl")) (TyCon "Scheme"))))))
(DFunDef false "qualifyScheme" ((PVar "scope") (PVar "cons") (PAs "s" (PCon "Forall" (PVar "tvs") (PVar "evs") (PVar "avs") (PVar "residual") (PVar "force") (PVar "t")))) (EMatch (EApp (EApp (EVar "qualifyTypes") (EVar "scope")) (EBinOp "::" (EVar "t") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "o")) (EFieldAccess (EVar "o") "voArgs"))) (EVar "cons")))) (arm (PCons (PVar "body") (PVar "args")) () (EMatch (EFieldAccess (EVar "scope") "fileModule") (arm (PCon "None") () (ETuple (EApp (EApp (EVar "withArgs") (EVar "cons")) (EVar "args")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Forall") (EVar "tvs")) (EVar "evs")) (EVar "avs")) (EVar "residual")) (EVar "force")) (EVar "body")))) (arm (PCon "Some" (PVar "mid")) () (ETuple (EApp (EApp (EVar "withArgs") (EVar "cons")) (EApp (EApp (EMethodRef "map") (EApp (EVar "inFileOf") (EVar "mid"))) (EVar "args"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Forall") (EVar "tvs")) (EVar "evs")) (EVar "avs")) (EVar "residual")) (EApp (EApp (EVar "rowInFileOf") (EVar "mid")) (EVar "force"))) (EApp (EApp (EVar "inFileOf") (EVar "mid")) (EVar "body"))))))) (arm (PList) () (ETuple (EVar "cons") (EVar "s")))))
(DTypeSig false "inFileOf" (TyFun (TyCon "String") (TyFun (TyCon "Mono") (TyCon "Mono"))))
(DFunDef false "inFileOf" ((PVar "mid") (PVar "t")) (EMatch (EApp (EVar "normalize") (EVar "t")) (arm (PCon "TApp" (PVar "f") (PVar "x")) () (EApp (EApp (EVar "TApp") (EApp (EApp (EVar "inFileOf") (EVar "mid")) (EVar "f"))) (EApp (EApp (EVar "inFileOf") (EVar "mid")) (EVar "x")))) (arm (PCon "TFun" (PVar "d") (PVar "row") (PVar "r")) () (EApp (EApp (EApp (EVar "TFun") (EApp (EApp (EVar "inFileOf") (EVar "mid")) (EVar "d"))) (EApp (EApp (EVar "rowInFileOf") (EVar "mid")) (EVar "row"))) (EApp (EApp (EVar "inFileOf") (EVar "mid")) (EVar "r")))) (arm (PCon "TQual" (PVar "inner") (PVar "q")) () (EApp (EApp (EVar "TQual") (EApp (EApp (EVar "inFileOf") (EVar "mid")) (EVar "inner"))) (EVar "q"))) (arm (PCon "TEff" (PVar "row")) () (EApp (EVar "TEff") (EApp (EApp (EVar "rowInFileOf") (EVar "mid")) (EVar "row")))) (arm (POr (PCon "TVar" PWild) (PCon "TCon" PWild PWild) (PCon "TRigid" PWild) (PCon "TAuth" PWild)) () (EVar "t"))))
(DTypeSig false "rowInFileOf" (TyFun (TyCon "String") (TyFun (TyCon "EffRow") (TyCon "EffRow"))))
(DFunDef false "rowInFileOf" ((PVar "mid") (PVar "row")) (EBlock (DoLet false true (PVar "placed") (ELam ((PVar "atom")) (EMatch (EVar "atom") (arm (PCon "Atom" (PCon "EffLabel" (PVar "name") (PCon "OriginModule" (PLit (LString "__user__")))) (PVar "q")) () (EApp (EApp (EVar "Atom") (EApp (EApp (EVar "EffLabel") (EVar "name")) (EApp (EVar "OriginModule") (EVar "mid")))) (EVar "q"))) (arm PWild () (EVar "atom"))))) (DoLet false false (PCon "EffRow" (PVar "atoms") (PVar "tail")) (EApp (EVar "effrowNorm") (EVar "row"))) (DoExpr (EApp (EApp (EVar "EffRow") (EApp (EApp (EMethodRef "map") (EVar "placed")) (EVar "atoms"))) (EVar "tail")))))
(DTypeSig false "withArgs" (TyFun (TyApp (TyCon "List") (TyCon "VecObl")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyCon "VecObl")))))
(DFunDef false "withArgs" ((PList) PWild) (EListLit))
(DFunDef false "withArgs" ((PCons (PVar "o") (PVar "rest")) (PVar "args")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "listLen") (EFieldAccess (EVar "o") "voArgs"))) (DoExpr (EBinOp "::" (ERecordUpdate (EVar "o") ((fa "voArgs" (EApp (EApp (EVar "take") (EVar "n")) (EVar "args"))))) (EApp (EApp (EVar "withArgs") (EVar "rest")) (EApp (EApp (EVar "drop") (EVar "n")) (EVar "args")))))))
