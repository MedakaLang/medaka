# META
source_lines=395
stages=DESUGAR,MARK
# SOURCE
-- compiler/frontend/import_qualifier.mdk — the qualifier an import binds.
--
-- An import binds its module's own name, in CamelCase, as a qualifier:
-- `import hash_map.{get}` makes `HashMap.insert` writable beside `get`
-- (docs/spec/SYNTAX.md, "Imports").  `import m as A` names its qualifier
-- itself and derives none.
--
-- A derived qualifier is bound the way an alias is.  For each import whose
-- qualifier the file writes, the program gains `import m as Q` after it, so
-- every later stage sees the one alias form.  An import whose qualifier is
-- never written adds nothing, which keeps a file that uses no qualifier
-- byte-identical through desugar.
--
-- Two imports may derive one qualifier (`path` and `support.path`): both
-- aliases are bound, and resolve reports a name both modules export as
-- ambiguous at its use, as it does for two `as` imports of one alias.  A
-- qualifier an `as` of the file writes is that module's alone: no import derives
-- it (docs/spec/SHADOW-SEMANTICS.md, L10(b)).
import frontend.ast.{
  Arm(..),
  Constraint(..),
  Decl(..),
  bareDecl,
  DeriveRef(..),
  DoStmt(..),
  EffAtomTy(..),
  Expr(..),
  ExternDecl(..),
  Field(..),
  FunClause(..),
  Guard(..),
  GuardArm(..),
  IfaceMethod(..),
  ImplMethod(..),
  LetBind(..),
  Loc(..),
  MethodDefault(..),
  Pat(..),
  PropParam(..),
  RecPatField(..),
  Require(..),
  Super(..),
  Ty(..),
  UsePath(..),
  ConPayload(..),
  Variant(..),
  stripLocE,
}
import frontend.ast_walk.{childExprs}
import frontend.visibility.{importPathOf}
import support.ordmap.{
  OrdMap, omEmpty, omFromNames, omHasKey, omInsert, omKeys, omSize
}
import support.path.{baseOf, stripMdk}
import support.util.{initList, joinDot, splitOnChar, startsWith}

-- The qualifier the module [mid] is written with: the last segment of its id,
-- each `_`-separated word capitalized and the words joined.  The id of a module
-- keyed by its file is the file's path (`moduleKey`, frontend/ast.mdk), whose
-- last segment is the file's name.
--
-- > moduleQualifier "hash_map"
-- "HashMap"
-- > moduleQualifier "crypto.sha256"
-- "Sha256"
-- > moduleQualifier "/project/time/day_span.mdk"
-- "DaySpan"
export
moduleQualifier : String -> String
moduleQualifier mid =
  stringConcat (map capitalized (splitOnChar '_' (lastSegment mid)))

lastSegment : String -> String
lastSegment mid
  | startsWith "/" mid = stripMdk (baseOf mid)
  | otherwise = match stringLastIndexOf "." mid
    Some i => stringSlice (i + 1) (stringLength mid) mid
    None => mid

capitalized : String -> String
capitalized "" = ""
capitalized w =
  stringToUpper (stringSlice 0 1 w) ++ stringSlice 1 (stringLength w) w

-- The segments of the module an import reads.  `import a.b` takes the name `b`
-- from the module `a`; a one-segment path is the module itself.
export
importedModule : UsePath -> List String
importedModule (UseName (ns@(_ :: _ :: _))) = initList ns
importedModule (UseName ns) = ns
importedModule (UseGroup ns _) = ns
importedModule (UseWild ns) = ns
importedModule (UseAlias ns _) = ns

-- The dotted path an import declaration writes.  `import a.b` gives `a.b`, which
-- names no module when the line reads the name `b` of `a`.
export
writtenModule : Decl -> Option String
writtenModule d = match bareDecl d
  DUse _ (UseName ns) _ => Some (joinDot ns)
  DUse _ path _ => Some (joinDot (importedModule path))
  _ => None

-- The qualifier an import derives, or `None` for an `as` import.
export
derivedQualifier : UsePath -> Option String
derivedQualifier (UseAlias _ _) = None
derivedQualifier path = match importedModule path
  [] => None
  ns => Some (moduleQualifier (joinDot ns))

-- The `import m as Q` that binds the module at [ns] under its own qualifier,
-- placed at [site].
export
qualifierImport : List String -> Loc -> Decl
qualifierImport ns site =
  DUse False (UseAlias ns (moduleQualifier (joinDot ns))) site

-- The qualifier an import among [paths] binds by derivation: none under a spelling
-- that an `as` among them writes.
export
boundQualifier : List UsePath -> UsePath -> Option String
boundQualifier paths =
  let written = omFromNames (filterMap aliasOf paths) omEmpty
  path => match derivedQualifier path
    Some q if not (omHasKey q written) => Some q
    _ => None

aliasOf : UsePath -> Option String
aliasOf (UseAlias _ a) = Some a
aliasOf _ = None

-- The qualifiers the top-level imports of [prog] derive and bind.
export
derivedQualifiers : List Decl -> List String
derivedQualifiers prog =
  let paths = filterMap importPathOf prog
  filterMap (boundQualifier paths) paths

-- [prog] with `import m as Q` after each import whose derived qualifier `Q`
-- the declarations of [prog] write.
export
bindUsedQualifiers : List Decl -> List Decl
bindUsedQualifiers prog = bindQualifiersUsedBy prog prog

-- The `import m as Q` declarations that bind the derived qualifiers of
-- [prog]'s imports which [users] write and [prog] does not bind already.  A
-- doctest example is parsed apart from the module it documents, so the
-- qualifiers it writes are bound through this.
export
qualifierAliases : List Decl -> List Decl -> List Decl
qualifierAliases users prog =
  let written = writtenAliases prog
  filter (isAliasOutside written) (bindQualifiersUsedBy users prog)

isAliasOutside : OrdMap Unit -> Decl -> Bool
isAliasOutside written (DUse _ (UseAlias ns a) _) =
  not (omHasKey (aliasKey ns a) written)
isAliasOutside _ _ = False

-- The derived qualifiers of [prog]'s imports that [prog] writes, each once.
export
usedQualifiers : List Decl -> List String
usedQualifiers prog = omKeys (qualifiersWrittenBy prog prog)

-- The derived qualifiers of [prog]'s imports that [users] write.
qualifiersWrittenBy : List Decl -> List Decl -> OrdMap Unit
qualifiersWrittenBy users prog = match derivedQualifiers prog
  [] => omEmpty
  derived => omFromNames (usedHeads (omFromNames derived omEmpty) users) omEmpty

-- [prog] with `import m as Q` after each import whose derived qualifier `Q`
-- the declarations of [users] write.
bindQualifiersUsedBy : List Decl -> List Decl -> List Decl
bindQualifiersUsedBy users prog =
  let used = qualifiersWrittenBy users prog
  if omSize used == 0 then prog else withAliases used (writtenAliases prog) prog

-- The `module as alias` pairs [prog] already binds, so a derived alias equal
-- to a written one is not bound a second time.
writtenAliases : List Decl -> OrdMap Unit
writtenAliases prog = fold noteAlias omEmpty prog
  where
    noteAlias seen (DUse _ (UseAlias ns a) _) = omInsert (aliasKey ns a) () seen
    noteAlias seen (DAttrib _ d) = noteAlias seen d
    noteAlias seen _ = seen

aliasKey : List String -> String -> String
aliasKey ns a = "\{joinDot ns} as \{a}"

withAliases : OrdMap Unit -> OrdMap Unit -> List Decl -> List Decl
withAliases _ _ [] = []
withAliases used seen (d :: rest) = match bareDecl d
  DUse _ path loc => match usedAliasOf used seen path
    Some (ns, q) =>
      d
        :: DUse False (UseAlias ns q) (aliasSite loc)
        :: withAliases used (omInsert (aliasKey ns q) () seen) rest
    None => d :: withAliases used seen rest
  _ => d :: withAliases used seen rest

-- Where a derived alias sits: the start of its import, with no width.
-- `isAliasMethodImport` (frontend/visibility.mdk) tells a written import from
-- the one typecheck adds beside an alias by module path and span, so the alias
-- may not take the span of the import it derives from.
aliasSite : Loc -> Loc
aliasSite (Loc file line col _ _) = Loc file line col line col

usedAliasOf : OrdMap Unit ->
  OrdMap Unit ->
  UsePath ->
  Option (List String, String)
usedAliasOf used seen path = do
  q <- derivedQualifier path
  let ns = importedModule path
  if omHasKey q used && not (omHasKey (aliasKey ns q) seen) then
    Some (ns, q)
  else
    None

-- ── which qualifiers a program writes ─────────────────────────────────────
-- A qualifier is written in two shapes.  `Q.name` parses as a field access on
-- the variable `Q`.  `Q.Name`, in constructor, pattern, type, `impl`-head and
-- constraint position, is folded by the parser into the one dotted name
-- `Q.Name`.  Every position that holds either shape is walked; the walk is
-- over the candidates [cands] only, so a file writing no derived qualifier
-- allocates nothing here.

-- The candidates [decls] write, each once per occurrence.
usedHeads : OrdMap Unit -> List Decl -> List String
usedHeads cands decls = fold (declHeads cands) [] decls

-- [acc] with the head of the dotted name [n], when it is a candidate.
noteName : OrdMap Unit -> List String -> String -> List String
noteName cands acc n = match stringIndexOf "." n
  Some i =>
    let head = stringSlice 0 i n
    if omHasKey head cands then head :: acc else acc
  None => acc

declHeads : OrdMap Unit -> List String -> Decl -> List String
declHeads cands acc decl = go decl
  where
    go (DTypeSig _ _ t _) = tyHeads cands acc t
    go (DExtern (ExternDecl { edTy, ... })) = tyHeads cands acc edTy
    go (DFunDef _ _ ps e _ _) = exprHeads cands (patsHeads cands acc ps) e
    go (DData { dataCtors, dataDerives, ... }) =
      fold
        (deriveHeads cands)
        (fold (variantHeads cands) acc dataCtors)
        dataDerives
    go (DUse _ _ _) = acc
    go (DEffect _ _ _ _ _ _) = acc
    go (DProp _ _ params _ body) =
      exprHeads cands (fold (propParamHeads cands) acc params) body
    go (DTest _ _ _ body) = exprHeads cands acc body
    go (DInterface { supers, methods, ... }) =
      fold (ifaceMethodHeads cands) (fold (superHeads cands) acc supers) methods
    go (DImpl { iface, tys, reqs, methods, ... }) =
      fold
        (implMethodHeads cands)
        (fold
          (requireHeads cands)
          (fold (tyHeads cands) (noteName cands acc iface) tys)
          reqs)
        methods
    go (DTypeAlias { tyAliasRhs, ... }) = tyHeads cands acc tyAliasRhs
    go (DNewtype { newtypeFieldTy, newtypeDerives, ... }) =
      fold (deriveHeads cands) (tyHeads cands acc newtypeFieldTy) newtypeDerives
    go (DLetGroup _ binds) = fold (letBindHeads cands) acc binds
    go (DAttrib _ d) = go d

variantHeads : OrdMap Unit -> List String -> Variant -> List String
variantHeads cands acc (Variant _ (ConPos tys)) = fold (tyHeads cands) acc tys
variantHeads cands acc (Variant _ (ConNamed fields _)) =
  fold (acc1 (Field _ t) => tyHeads cands acc1 t) acc fields

deriveHeads : OrdMap Unit -> List String -> DeriveRef -> List String
deriveHeads cands acc (DeriveRef n _) = noteName cands acc n

propParamHeads : OrdMap Unit -> List String -> PropParam -> List String
propParamHeads cands acc (PropParam _ _ _ t) = tyHeads cands acc t

superHeads : OrdMap Unit -> List String -> Super -> List String
superHeads cands acc (Super { superHead, ... }) = noteName cands acc superHead

requireHeads : OrdMap Unit -> List String -> Require -> List String
requireHeads cands acc (Require { requireHead, requireArgs, ... }) =
  fold (tyHeads cands) (noteName cands acc requireHead) requireArgs

ifaceMethodHeads : OrdMap Unit -> List String -> IfaceMethod -> List String
ifaceMethodHeads cands acc (IfaceMethod _ t None _) = tyHeads cands acc t
ifaceMethodHeads cands acc (IfaceMethod _ t (Some (MethodDefault clauses)) _) =
  fold (clauseHeads cands) (tyHeads cands acc t) clauses

implMethodHeads : OrdMap Unit -> List String -> ImplMethod -> List String
implMethodHeads cands acc (ImplMethod _ ps e) =
  exprHeads cands (patsHeads cands acc ps) e

letBindHeads : OrdMap Unit -> List String -> LetBind -> List String
letBindHeads cands acc (LetBind _ clauses _ _) =
  fold (clauseHeads cands) acc clauses

clauseHeads : OrdMap Unit -> List String -> FunClause -> List String
clauseHeads cands acc (FunClause ps body) =
  exprHeads cands (patsHeads cands acc ps) body

-- The patterns of a clause whose body is a `childExprs` child of the group.
clausePatHeads : OrdMap Unit -> List String -> FunClause -> List String
clausePatHeads cands acc (FunClause ps _) = patsHeads cands acc ps

exprHeads : OrdMap Unit -> List String -> Expr -> List String
exprHeads cands acc e =
  fold (exprHeads cands) (nodeHeads cands acc e) (childExprs e)

-- What one node writes outside its sub-expressions: its own name, and the
-- patterns and types it holds.
nodeHeads : OrdMap Unit -> List String -> Expr -> List String
nodeHeads cands acc (EVar n) = noteName cands acc n
nodeHeads cands acc (EFieldAccess head _ _) = match stripLocE head
  EVar q if omHasKey q cands => q :: acc
  _ => acc
nodeHeads cands acc (ELam ps _) = patsHeads cands acc ps
nodeHeads cands acc (ELet _ _ p _ _) = patHeads cands acc p
nodeHeads cands acc (EMatch _ arms) = fold (armHeads cands) acc arms
nodeHeads cands acc (ELetGroup binds _) =
  fold
    (acc1 (LetBind _ clauses _ _) => fold (clausePatHeads cands) acc1 clauses)
    acc
    binds
nodeHeads cands acc (EAnnot _ t) = tyHeads cands acc t
nodeHeads cands acc (EHeadAnnot _ t) = tyHeads cands acc t
nodeHeads cands acc (EBlock stmts) = fold (stmtHeads cands) acc stmts
nodeHeads cands acc (EDo _ stmts) = fold (stmtHeads cands) acc stmts
nodeHeads cands acc (EGuards arms) =
  fold (acc1 (GuardArm gs _) => fold (guardHeads cands) acc1 gs) acc arms
nodeHeads cands acc (ERecordCreate n _ _) = noteName cands acc n
nodeHeads cands acc (EVariantUpdate n _ _ _) = noteName cands acc n
nodeHeads _ acc (ELit _ | EApp _ _ | EIf _ _ _ | EBinOp _ _ _ _ | EUnOp _ _ _ | EInfix _ _ _ | ETuple _ | EListLit _ | EArrayLit _ | ERangeList _ _ _ | ERangeArray _ _ _ | ESlice _ _ _ _ | ESection _ | EIndex _ _ | EStringInterp _ | ERecordUpdate _ _ _ | EMapLit _ _ | ESetLit _ _ | EAsPat _ _ | EOrPat _ | EMethodRef _ | EDictApp _ | EVarAt _ _ | ERef _ _ | EMethodAt _ _ _ | EDictAt _ _ _ | ELoc _ _ | EDoOrigin _ _ | ENumLit _ _ _ | EWideLit _ _ _ _) =
  acc

armHeads : OrdMap Unit -> List String -> Arm -> List String
armHeads cands acc (Arm p gs _) =
  fold (guardHeads cands) (patHeads cands acc p) gs

guardHeads : OrdMap Unit -> List String -> Guard -> List String
guardHeads _ acc (GBool _) = acc
guardHeads cands acc (GBind p _) = patHeads cands acc p

stmtHeads : OrdMap Unit -> List String -> DoStmt -> List String
stmtHeads cands acc (DoBind p _) = patHeads cands acc p
stmtHeads cands acc (DoLet _ _ p _ _) = patHeads cands acc p
stmtHeads _ acc (DoExpr _ | DoAssign _ _) = acc

patsHeads : OrdMap Unit -> List String -> List Pat -> List String
patsHeads cands acc ps = fold (patHeads cands) acc ps

patHeads : OrdMap Unit -> List String -> Pat -> List String
patHeads cands acc (PCon n _ ps) = patsHeads cands (noteName cands acc n) ps
patHeads cands acc (PRec n _ fields _) =
  fold (recFieldHeads cands) (noteName cands acc n) fields
patHeads cands acc (PCons a b) = patHeads cands (patHeads cands acc a) b
patHeads cands acc (PTuple ps) = patsHeads cands acc ps
patHeads cands acc (PList ps) = patsHeads cands acc ps
patHeads cands acc (POr ps) = patsHeads cands acc ps
patHeads cands acc (PAs _ _ _ p | PLoc _ p) = patHeads cands acc p
patHeads cands acc (PAnn p t) = tyHeads cands (patHeads cands acc p) t
patHeads _ acc (PVar _ _ _ | PWild | PLit _ | PRng _ _ _) = acc

recFieldHeads : OrdMap Unit -> List String -> RecPatField -> List String
recFieldHeads cands acc (RecPatField _ _ _ (Some p)) = patHeads cands acc p
recFieldHeads _ acc (RecPatField _ _ _ None) = acc

tyHeads : OrdMap Unit -> List String -> Ty -> List String
tyHeads cands acc (TyCon { tyConName, ... }) = noteName cands acc tyConName
tyHeads _ acc (TyVar _) = acc
tyHeads cands acc (TyApp a b) = tyHeads cands (tyHeads cands acc a) b
tyHeads cands acc (TyFun a b) = tyHeads cands (tyHeads cands acc a) b
tyHeads cands acc (TyTuple ts) = fold (tyHeads cands) acc ts
tyHeads cands acc (TyEffect atoms _ t) =
  tyHeads cands (fold (effAtomHeads cands) acc atoms) t
tyHeads cands acc (TyConstrained cs t) =
  tyHeads cands (fold (constraintHeads cands) acc cs) t
tyHeads cands acc (TyNamed _ t _) = tyHeads cands acc t
tyHeads cands acc (TyQual t _ _) = tyHeads cands acc t
tyHeads cands acc (TyRow atoms _ _) = fold (effAtomHeads cands) acc atoms
tyHeads _ acc (TyAuth _ _) = acc

effAtomHeads : OrdMap Unit -> List String -> EffAtomTy -> List String
effAtomHeads cands acc (EffAtomTy { eatLabel, ... }) =
  noteName cands acc eatLabel

constraintHeads : OrdMap Unit -> List String -> Constraint -> List String
constraintHeads cands acc (Constraint { constraintHead, constraintArgs, ... }) =
  fold (tyHeads cands) (noteName cands acc constraintHead) constraintArgs
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Arm" true) (mem "Constraint" true) (mem "Decl" true) (mem "bareDecl" false) (mem "DeriveRef" true) (mem "DoStmt" true) (mem "EffAtomTy" true) (mem "Expr" true) (mem "ExternDecl" true) (mem "Field" true) (mem "FunClause" true) (mem "Guard" true) (mem "GuardArm" true) (mem "IfaceMethod" true) (mem "ImplMethod" true) (mem "LetBind" true) (mem "Loc" true) (mem "MethodDefault" true) (mem "Pat" true) (mem "PropParam" true) (mem "RecPatField" true) (mem "Require" true) (mem "Super" true) (mem "Ty" true) (mem "UsePath" true) (mem "ConPayload" true) (mem "Variant" true) (mem "stripLocE" false))))
(DUse false (UseGroup ("frontend" "ast_walk") ((mem "childExprs" false))))
(DUse false (UseGroup ("frontend" "visibility") ((mem "importPathOf" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromNames" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omKeys" false) (mem "omSize" false))))
(DUse false (UseGroup ("support" "path") ((mem "baseOf" false) (mem "stripMdk" false))))
(DUse false (UseGroup ("support" "util") ((mem "initList" false) (mem "joinDot" false) (mem "splitOnChar" false) (mem "startsWith" false))))
(DTypeSig true "moduleQualifier" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "moduleQualifier" ((PVar "mid")) (EApp (EVar "stringConcat") (EApp (EApp (EVar "map") (EVar "capitalized")) (EApp (EApp (EVar "splitOnChar") (ELit (LChar "_"))) (EApp (EVar "lastSegment") (EVar "mid"))))))
(DTypeSig false "lastSegment" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "lastSegment" ((PVar "mid")) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "mid")) (EApp (EVar "stripMdk") (EApp (EVar "baseOf") (EVar "mid"))) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "stringLastIndexOf") (ELit (LString "."))) (EVar "mid")) (arm (PCon "Some" (PVar "i")) () (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EVar "stringLength") (EVar "mid"))) (EVar "mid"))) (arm (PCon "None") () (EVar "mid"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "capitalized" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "capitalized" ((PLit (LString ""))) (ELit (LString "")))
(DFunDef false "capitalized" ((PVar "w")) (EBinOp "++" (EApp (EVar "stringToUpper") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (ELit (LInt 1))) (EVar "w"))) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 1))) (EApp (EVar "stringLength") (EVar "w"))) (EVar "w"))))
(DTypeSig true "importedModule" (TyFun (TyCon "UsePath") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "importedModule" ((PCon "UseName" (PAs "ns" (PCons PWild (PCons PWild PWild))))) (EApp (EVar "initList") (EVar "ns")))
(DFunDef false "importedModule" ((PCon "UseName" (PVar "ns"))) (EVar "ns"))
(DFunDef false "importedModule" ((PCon "UseGroup" (PVar "ns") PWild)) (EVar "ns"))
(DFunDef false "importedModule" ((PCon "UseWild" (PVar "ns"))) (EVar "ns"))
(DFunDef false "importedModule" ((PCon "UseAlias" (PVar "ns") PWild)) (EVar "ns"))
(DTypeSig true "writtenModule" (TyFun (TyCon "Decl") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "writtenModule" ((PVar "d")) (EMatch (EApp (EVar "bareDecl") (EVar "d")) (arm (PCon "DUse" PWild (PCon "UseName" (PVar "ns")) PWild) () (EApp (EVar "Some") (EApp (EVar "joinDot") (EVar "ns")))) (arm (PCon "DUse" PWild (PVar "path") PWild) () (EApp (EVar "Some") (EApp (EVar "joinDot") (EApp (EVar "importedModule") (EVar "path"))))) (arm PWild () (EVar "None"))))
(DTypeSig true "derivedQualifier" (TyFun (TyCon "UsePath") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "derivedQualifier" ((PCon "UseAlias" PWild PWild)) (EVar "None"))
(DFunDef false "derivedQualifier" ((PVar "path")) (EMatch (EApp (EVar "importedModule") (EVar "path")) (arm (PList) () (EVar "None")) (arm (PVar "ns") () (EApp (EVar "Some") (EApp (EVar "moduleQualifier") (EApp (EVar "joinDot") (EVar "ns")))))))
(DTypeSig true "qualifierImport" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Loc") (TyCon "Decl"))))
(DFunDef false "qualifierImport" ((PVar "ns") (PVar "site")) (EApp (EApp (EApp (EVar "DUse") (EVar "False")) (EApp (EApp (EVar "UseAlias") (EVar "ns")) (EApp (EVar "moduleQualifier") (EApp (EVar "joinDot") (EVar "ns"))))) (EVar "site")))
(DTypeSig true "boundQualifier" (TyFun (TyApp (TyCon "List") (TyCon "UsePath")) (TyFun (TyCon "UsePath") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "boundQualifier" ((PVar "paths")) (EBlock (DoLet false false (PVar "written") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "filterMap") (EVar "aliasOf")) (EVar "paths"))) (EVar "omEmpty"))) (DoExpr (ELam ((PVar "path")) (EMatch (EApp (EVar "derivedQualifier") (EVar "path")) (arm (PCon "Some" (PVar "q")) ((GBool (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "q")) (EVar "written"))))) (EApp (EVar "Some") (EVar "q"))) (arm PWild () (EVar "None")))))))
(DTypeSig false "aliasOf" (TyFun (TyCon "UsePath") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "aliasOf" ((PCon "UseAlias" PWild (PVar "a"))) (EApp (EVar "Some") (EVar "a")))
(DFunDef false "aliasOf" (PWild) (EVar "None"))
(DTypeSig true "derivedQualifiers" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "derivedQualifiers" ((PVar "prog")) (EBlock (DoLet false false (PVar "paths") (EApp (EApp (EVar "filterMap") (EVar "importPathOf")) (EVar "prog"))) (DoExpr (EApp (EApp (EVar "filterMap") (EApp (EVar "boundQualifier") (EVar "paths"))) (EVar "paths")))))
(DTypeSig true "bindUsedQualifiers" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl"))))
(DFunDef false "bindUsedQualifiers" ((PVar "prog")) (EApp (EApp (EVar "bindQualifiersUsedBy") (EVar "prog")) (EVar "prog")))
(DTypeSig true "qualifierAliases" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl")))))
(DFunDef false "qualifierAliases" ((PVar "users") (PVar "prog")) (EBlock (DoLet false false (PVar "written") (EApp (EVar "writtenAliases") (EVar "prog"))) (DoExpr (EApp (EApp (EVar "filter") (EApp (EVar "isAliasOutside") (EVar "written"))) (EApp (EApp (EVar "bindQualifiersUsedBy") (EVar "users")) (EVar "prog"))))))
(DTypeSig false "isAliasOutside" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "Decl") (TyCon "Bool"))))
(DFunDef false "isAliasOutside" ((PVar "written") (PCon "DUse" PWild (PCon "UseAlias" (PVar "ns") (PVar "a")) PWild)) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EApp (EApp (EVar "aliasKey") (EVar "ns")) (EVar "a"))) (EVar "written"))))
(DFunDef false "isAliasOutside" (PWild PWild) (EVar "False"))
(DTypeSig true "usedQualifiers" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "usedQualifiers" ((PVar "prog")) (EApp (EVar "omKeys") (EApp (EApp (EVar "qualifiersWrittenBy") (EVar "prog")) (EVar "prog"))))
(DTypeSig false "qualifiersWrittenBy" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "OrdMap") (TyCon "Unit")))))
(DFunDef false "qualifiersWrittenBy" ((PVar "users") (PVar "prog")) (EMatch (EApp (EVar "derivedQualifiers") (EVar "prog")) (arm (PList) () (EVar "omEmpty")) (arm (PVar "derived") () (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "usedHeads") (EApp (EApp (EVar "omFromNames") (EVar "derived")) (EVar "omEmpty"))) (EVar "users"))) (EVar "omEmpty")))))
(DTypeSig false "bindQualifiersUsedBy" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl")))))
(DFunDef false "bindQualifiersUsedBy" ((PVar "users") (PVar "prog")) (EBlock (DoLet false false (PVar "used") (EApp (EApp (EVar "qualifiersWrittenBy") (EVar "users")) (EVar "prog"))) (DoExpr (EIf (EBinOp "==" (EApp (EVar "omSize") (EVar "used")) (ELit (LInt 0))) (EVar "prog") (EApp (EApp (EApp (EVar "withAliases") (EVar "used")) (EApp (EVar "writtenAliases") (EVar "prog"))) (EVar "prog"))))))
(DTypeSig false "writtenAliases" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "OrdMap") (TyCon "Unit"))))
(DFunDef false "writtenAliases" ((PVar "prog")) (ELetGroup ((lgb "noteAlias" (clause ((PVar "seen") (PCon "DUse" PWild (PCon "UseAlias" (PVar "ns") (PVar "a")) PWild)) (EApp (EApp (EApp (EVar "omInsert") (EApp (EApp (EVar "aliasKey") (EVar "ns")) (EVar "a"))) (ELit LUnit)) (EVar "seen"))) (clause ((PVar "seen") (PCon "DAttrib" PWild (PVar "d"))) (EApp (EApp (EVar "noteAlias") (EVar "seen")) (EVar "d"))) (clause ((PVar "seen") PWild) (EVar "seen")))) (EApp (EApp (EApp (EVar "fold") (EVar "noteAlias")) (EVar "omEmpty")) (EVar "prog"))))
(DTypeSig false "aliasKey" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "aliasKey" ((PVar "ns") (PVar "a")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "joinDot") (EVar "ns")))) (ELit (LString " as "))) (EApp (EVar "$core.display") (EVar "a"))) (ELit (LString ""))))
(DTypeSig false "withAliases" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl"))))))
(DFunDef false "withAliases" (PWild PWild (PList)) (EListLit))
(DFunDef false "withAliases" ((PVar "used") (PVar "seen") (PCons (PVar "d") (PVar "rest"))) (EMatch (EApp (EVar "bareDecl") (EVar "d")) (arm (PCon "DUse" PWild (PVar "path") (PVar "loc")) () (EMatch (EApp (EApp (EApp (EVar "usedAliasOf") (EVar "used")) (EVar "seen")) (EVar "path")) (arm (PCon "Some" (PTuple (PVar "ns") (PVar "q"))) () (EBinOp "::" (EVar "d") (EBinOp "::" (EApp (EApp (EApp (EVar "DUse") (EVar "False")) (EApp (EApp (EVar "UseAlias") (EVar "ns")) (EVar "q"))) (EApp (EVar "aliasSite") (EVar "loc"))) (EApp (EApp (EApp (EVar "withAliases") (EVar "used")) (EApp (EApp (EApp (EVar "omInsert") (EApp (EApp (EVar "aliasKey") (EVar "ns")) (EVar "q"))) (ELit LUnit)) (EVar "seen"))) (EVar "rest"))))) (arm (PCon "None") () (EBinOp "::" (EVar "d") (EApp (EApp (EApp (EVar "withAliases") (EVar "used")) (EVar "seen")) (EVar "rest")))))) (arm PWild () (EBinOp "::" (EVar "d") (EApp (EApp (EApp (EVar "withAliases") (EVar "used")) (EVar "seen")) (EVar "rest"))))))
(DTypeSig false "aliasSite" (TyFun (TyCon "Loc") (TyCon "Loc")))
(DFunDef false "aliasSite" ((PCon "Loc" (PVar "file") (PVar "line") (PVar "col") PWild PWild)) (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "file")) (EVar "line")) (EVar "col")) (EVar "line")) (EVar "col")))
(DTypeSig false "usedAliasOf" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "UsePath") (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))))))
(DFunDef false "usedAliasOf" ((PVar "used") (PVar "seen") (PVar "path")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "derivedQualifier") (EVar "path"))) (ELam ((PVar "q")) (ELet false (PVar "ns") (EApp (EVar "importedModule") (EVar "path")) (EIf (EBinOp "&&" (EApp (EApp (EVar "omHasKey") (EVar "q")) (EVar "used")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EApp (EApp (EVar "aliasKey") (EVar "ns")) (EVar "q"))) (EVar "seen")))) (EApp (EVar "Some") (ETuple (EVar "ns") (EVar "q"))) (EVar "None"))))))
(DTypeSig false "usedHeads" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "usedHeads" ((PVar "cands") (PVar "decls")) (EApp (EApp (EApp (EVar "fold") (EApp (EVar "declHeads") (EVar "cands"))) (EListLit)) (EVar "decls")))
(DTypeSig false "noteName" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "noteName" ((PVar "cands") (PVar "acc") (PVar "n")) (EMatch (EApp (EApp (EVar "stringIndexOf") (ELit (LString "."))) (EVar "n")) (arm (PCon "Some" (PVar "i")) () (EBlock (DoLet false false (PVar "head") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EVar "i")) (EVar "n"))) (DoExpr (EIf (EApp (EApp (EVar "omHasKey") (EVar "head")) (EVar "cands")) (EBinOp "::" (EVar "head") (EVar "acc")) (EVar "acc"))))) (arm (PCon "None") () (EVar "acc"))))
(DTypeSig false "declHeads" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "declHeads" ((PVar "cands") (PVar "acc") (PVar "decl")) (ELetGroup ((lgb "go" (clause ((PCon "DTypeSig" PWild PWild (PVar "t") PWild)) (EApp (EApp (EApp (EVar "tyHeads") (EVar "cands")) (EVar "acc")) (EVar "t"))) (clause ((PCon "DExtern" (PRec "ExternDecl" ((rf "edTy" None)) true))) (EApp (EApp (EApp (EVar "tyHeads") (EVar "cands")) (EVar "acc")) (EVar "edTy"))) (clause ((PCon "DFunDef" PWild PWild (PVar "ps") (PVar "e") PWild PWild)) (EApp (EApp (EApp (EVar "exprHeads") (EVar "cands")) (EApp (EApp (EApp (EVar "patsHeads") (EVar "cands")) (EVar "acc")) (EVar "ps"))) (EVar "e"))) (clause ((PRec "DData" ((rf "dataCtors" None) (rf "dataDerives" None)) true)) (EApp (EApp (EApp (EVar "fold") (EApp (EVar "deriveHeads") (EVar "cands"))) (EApp (EApp (EApp (EVar "fold") (EApp (EVar "variantHeads") (EVar "cands"))) (EVar "acc")) (EVar "dataCtors"))) (EVar "dataDerives"))) (clause ((PCon "DUse" PWild PWild PWild)) (EVar "acc")) (clause ((PCon "DEffect" PWild PWild PWild PWild PWild PWild)) (EVar "acc")) (clause ((PCon "DProp" PWild PWild (PVar "params") PWild (PVar "body"))) (EApp (EApp (EApp (EVar "exprHeads") (EVar "cands")) (EApp (EApp (EApp (EVar "fold") (EApp (EVar "propParamHeads") (EVar "cands"))) (EVar "acc")) (EVar "params"))) (EVar "body"))) (clause ((PCon "DTest" PWild PWild PWild (PVar "body"))) (EApp (EApp (EApp (EVar "exprHeads") (EVar "cands")) (EVar "acc")) (EVar "body"))) (clause ((PRec "DInterface" ((rf "supers" None) (rf "methods" None)) true)) (EApp (EApp (EApp (EVar "fold") (EApp (EVar "ifaceMethodHeads") (EVar "cands"))) (EApp (EApp (EApp (EVar "fold") (EApp (EVar "superHeads") (EVar "cands"))) (EVar "acc")) (EVar "supers"))) (EVar "methods"))) (clause ((PRec "DImpl" ((rf "iface" None) (rf "tys" None) (rf "reqs" None) (rf "methods" None)) true)) (EApp (EApp (EApp (EVar "fold") (EApp (EVar "implMethodHeads") (EVar "cands"))) (EApp (EApp (EApp (EVar "fold") (EApp (EVar "requireHeads") (EVar "cands"))) (EApp (EApp (EApp (EVar "fold") (EApp (EVar "tyHeads") (EVar "cands"))) (EApp (EApp (EApp (EVar "noteName") (EVar "cands")) (EVar "acc")) (EVar "iface"))) (EVar "tys"))) (EVar "reqs"))) (EVar "methods"))) (clause ((PRec "DTypeAlias" ((rf "tyAliasRhs" None)) true)) (EApp (EApp (EApp (EVar "tyHeads") (EVar "cands")) (EVar "acc")) (EVar "tyAliasRhs"))) (clause ((PRec "DNewtype" ((rf "newtypeFieldTy" None) (rf "newtypeDerives" None)) true)) (EApp (EApp (EApp (EVar "fold") (EApp (EVar "deriveHeads") (EVar "cands"))) (EApp (EApp (EApp (EVar "tyHeads") (EVar "cands")) (EVar "acc")) (EVar "newtypeFieldTy"))) (EVar "newtypeDerives"))) (clause ((PCon "DLetGroup" PWild (PVar "binds"))) (EApp (EApp (EApp (EVar "fold") (EApp (EVar "letBindHeads") (EVar "cands"))) (EVar "acc")) (EVar "binds"))) (clause ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "go") (EVar "d"))))) (EApp (EVar "go") (EVar "decl"))))
(DTypeSig false "variantHeads" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Variant") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "variantHeads" ((PVar "cands") (PVar "acc") (PCon "Variant" PWild (PCon "ConPos" (PVar "tys")))) (EApp (EApp (EApp (EVar "fold") (EApp (EVar "tyHeads") (EVar "cands"))) (EVar "acc")) (EVar "tys")))
(DFunDef false "variantHeads" ((PVar "cands") (PVar "acc") (PCon "Variant" PWild (PCon "ConNamed" (PVar "fields") PWild))) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc1") (PCon "Field" PWild (PVar "t"))) (EApp (EApp (EApp (EVar "tyHeads") (EVar "cands")) (EVar "acc1")) (EVar "t")))) (EVar "acc")) (EVar "fields")))
(DTypeSig false "deriveHeads" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "DeriveRef") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "deriveHeads" ((PVar "cands") (PVar "acc") (PCon "DeriveRef" (PVar "n") PWild)) (EApp (EApp (EApp (EVar "noteName") (EVar "cands")) (EVar "acc")) (EVar "n")))
(DTypeSig false "propParamHeads" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "PropParam") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "propParamHeads" ((PVar "cands") (PVar "acc") (PCon "PropParam" PWild PWild PWild (PVar "t"))) (EApp (EApp (EApp (EVar "tyHeads") (EVar "cands")) (EVar "acc")) (EVar "t")))
(DTypeSig false "superHeads" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Super") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "superHeads" ((PVar "cands") (PVar "acc") (PRec "Super" ((rf "superHead" None)) true)) (EApp (EApp (EApp (EVar "noteName") (EVar "cands")) (EVar "acc")) (EVar "superHead")))
(DTypeSig false "requireHeads" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Require") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "requireHeads" ((PVar "cands") (PVar "acc") (PRec "Require" ((rf "requireHead" None) (rf "requireArgs" None)) true)) (EApp (EApp (EApp (EVar "fold") (EApp (EVar "tyHeads") (EVar "cands"))) (EApp (EApp (EApp (EVar "noteName") (EVar "cands")) (EVar "acc")) (EVar "requireHead"))) (EVar "requireArgs")))
(DTypeSig false "ifaceMethodHeads" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "IfaceMethod") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "ifaceMethodHeads" ((PVar "cands") (PVar "acc") (PCon "IfaceMethod" PWild (PVar "t") (PCon "None") PWild)) (EApp (EApp (EApp (EVar "tyHeads") (EVar "cands")) (EVar "acc")) (EVar "t")))
(DFunDef false "ifaceMethodHeads" ((PVar "cands") (PVar "acc") (PCon "IfaceMethod" PWild (PVar "t") (PCon "Some" (PCon "MethodDefault" (PVar "clauses"))) PWild)) (EApp (EApp (EApp (EVar "fold") (EApp (EVar "clauseHeads") (EVar "cands"))) (EApp (EApp (EApp (EVar "tyHeads") (EVar "cands")) (EVar "acc")) (EVar "t"))) (EVar "clauses")))
(DTypeSig false "implMethodHeads" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "ImplMethod") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "implMethodHeads" ((PVar "cands") (PVar "acc") (PCon "ImplMethod" PWild (PVar "ps") (PVar "e"))) (EApp (EApp (EApp (EVar "exprHeads") (EVar "cands")) (EApp (EApp (EApp (EVar "patsHeads") (EVar "cands")) (EVar "acc")) (EVar "ps"))) (EVar "e")))
(DTypeSig false "letBindHeads" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "LetBind") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "letBindHeads" ((PVar "cands") (PVar "acc") (PCon "LetBind" PWild (PVar "clauses") PWild PWild)) (EApp (EApp (EApp (EVar "fold") (EApp (EVar "clauseHeads") (EVar "cands"))) (EVar "acc")) (EVar "clauses")))
(DTypeSig false "clauseHeads" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "FunClause") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "clauseHeads" ((PVar "cands") (PVar "acc") (PCon "FunClause" (PVar "ps") (PVar "body"))) (EApp (EApp (EApp (EVar "exprHeads") (EVar "cands")) (EApp (EApp (EApp (EVar "patsHeads") (EVar "cands")) (EVar "acc")) (EVar "ps"))) (EVar "body")))
(DTypeSig false "clausePatHeads" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "FunClause") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "clausePatHeads" ((PVar "cands") (PVar "acc") (PCon "FunClause" (PVar "ps") PWild)) (EApp (EApp (EApp (EVar "patsHeads") (EVar "cands")) (EVar "acc")) (EVar "ps")))
(DTypeSig false "exprHeads" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "exprHeads" ((PVar "cands") (PVar "acc") (PVar "e")) (EApp (EApp (EApp (EVar "fold") (EApp (EVar "exprHeads") (EVar "cands"))) (EApp (EApp (EApp (EVar "nodeHeads") (EVar "cands")) (EVar "acc")) (EVar "e"))) (EApp (EVar "childExprs") (EVar "e"))))
(DTypeSig false "nodeHeads" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "nodeHeads" ((PVar "cands") (PVar "acc") (PCon "EVar" (PVar "n"))) (EApp (EApp (EApp (EVar "noteName") (EVar "cands")) (EVar "acc")) (EVar "n")))
(DFunDef false "nodeHeads" ((PVar "cands") (PVar "acc") (PCon "EFieldAccess" (PVar "head") PWild PWild)) (EMatch (EApp (EVar "stripLocE") (EVar "head")) (arm (PCon "EVar" (PVar "q")) ((GBool (EApp (EApp (EVar "omHasKey") (EVar "q")) (EVar "cands")))) (EBinOp "::" (EVar "q") (EVar "acc"))) (arm PWild () (EVar "acc"))))
(DFunDef false "nodeHeads" ((PVar "cands") (PVar "acc") (PCon "ELam" (PVar "ps") PWild)) (EApp (EApp (EApp (EVar "patsHeads") (EVar "cands")) (EVar "acc")) (EVar "ps")))
(DFunDef false "nodeHeads" ((PVar "cands") (PVar "acc") (PCon "ELet" PWild PWild (PVar "p") PWild PWild)) (EApp (EApp (EApp (EVar "patHeads") (EVar "cands")) (EVar "acc")) (EVar "p")))
(DFunDef false "nodeHeads" ((PVar "cands") (PVar "acc") (PCon "EMatch" PWild (PVar "arms"))) (EApp (EApp (EApp (EVar "fold") (EApp (EVar "armHeads") (EVar "cands"))) (EVar "acc")) (EVar "arms")))
(DFunDef false "nodeHeads" ((PVar "cands") (PVar "acc") (PCon "ELetGroup" (PVar "binds") PWild)) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc1") (PCon "LetBind" PWild (PVar "clauses") PWild PWild)) (EApp (EApp (EApp (EVar "fold") (EApp (EVar "clausePatHeads") (EVar "cands"))) (EVar "acc1")) (EVar "clauses")))) (EVar "acc")) (EVar "binds")))
(DFunDef false "nodeHeads" ((PVar "cands") (PVar "acc") (PCon "EAnnot" PWild (PVar "t"))) (EApp (EApp (EApp (EVar "tyHeads") (EVar "cands")) (EVar "acc")) (EVar "t")))
(DFunDef false "nodeHeads" ((PVar "cands") (PVar "acc") (PCon "EHeadAnnot" PWild (PVar "t"))) (EApp (EApp (EApp (EVar "tyHeads") (EVar "cands")) (EVar "acc")) (EVar "t")))
(DFunDef false "nodeHeads" ((PVar "cands") (PVar "acc") (PCon "EBlock" (PVar "stmts"))) (EApp (EApp (EApp (EVar "fold") (EApp (EVar "stmtHeads") (EVar "cands"))) (EVar "acc")) (EVar "stmts")))
(DFunDef false "nodeHeads" ((PVar "cands") (PVar "acc") (PCon "EDo" PWild (PVar "stmts"))) (EApp (EApp (EApp (EVar "fold") (EApp (EVar "stmtHeads") (EVar "cands"))) (EVar "acc")) (EVar "stmts")))
(DFunDef false "nodeHeads" ((PVar "cands") (PVar "acc") (PCon "EGuards" (PVar "arms"))) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc1") (PCon "GuardArm" (PVar "gs") PWild)) (EApp (EApp (EApp (EVar "fold") (EApp (EVar "guardHeads") (EVar "cands"))) (EVar "acc1")) (EVar "gs")))) (EVar "acc")) (EVar "arms")))
(DFunDef false "nodeHeads" ((PVar "cands") (PVar "acc") (PCon "ERecordCreate" (PVar "n") PWild PWild)) (EApp (EApp (EApp (EVar "noteName") (EVar "cands")) (EVar "acc")) (EVar "n")))
(DFunDef false "nodeHeads" ((PVar "cands") (PVar "acc") (PCon "EVariantUpdate" (PVar "n") PWild PWild PWild)) (EApp (EApp (EApp (EVar "noteName") (EVar "cands")) (EVar "acc")) (EVar "n")))
(DFunDef false "nodeHeads" (PWild (PVar "acc") (POr (PCon "ELit" PWild) (PCon "EApp" PWild PWild) (PCon "EIf" PWild PWild PWild) (PCon "EBinOp" PWild PWild PWild PWild) (PCon "EUnOp" PWild PWild PWild) (PCon "EInfix" PWild PWild PWild) (PCon "ETuple" PWild) (PCon "EListLit" PWild) (PCon "EArrayLit" PWild) (PCon "ERangeList" PWild PWild PWild) (PCon "ERangeArray" PWild PWild PWild) (PCon "ESlice" PWild PWild PWild PWild) (PCon "ESection" PWild) (PCon "EIndex" PWild PWild) (PCon "EStringInterp" PWild) (PCon "ERecordUpdate" PWild PWild PWild) (PCon "EMapLit" PWild PWild) (PCon "ESetLit" PWild PWild) (PCon "EAsPat" PWild PWild) (PCon "EOrPat" PWild) (PCon "EMethodRef" PWild) (PCon "EDictApp" PWild) (PCon "EVarAt" PWild PWild) (PCon "ERef" PWild PWild) (PCon "EMethodAt" PWild PWild PWild) (PCon "EDictAt" PWild PWild PWild) (PCon "ELoc" PWild PWild) (PCon "EDoOrigin" PWild PWild) (PCon "ENumLit" PWild PWild PWild) (PCon "EWideLit" PWild PWild PWild PWild))) (EVar "acc"))
(DTypeSig false "armHeads" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Arm") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "armHeads" ((PVar "cands") (PVar "acc") (PCon "Arm" (PVar "p") (PVar "gs") PWild)) (EApp (EApp (EApp (EVar "fold") (EApp (EVar "guardHeads") (EVar "cands"))) (EApp (EApp (EApp (EVar "patHeads") (EVar "cands")) (EVar "acc")) (EVar "p"))) (EVar "gs")))
(DTypeSig false "guardHeads" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Guard") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "guardHeads" (PWild (PVar "acc") (PCon "GBool" PWild)) (EVar "acc"))
(DFunDef false "guardHeads" ((PVar "cands") (PVar "acc") (PCon "GBind" (PVar "p") PWild)) (EApp (EApp (EApp (EVar "patHeads") (EVar "cands")) (EVar "acc")) (EVar "p")))
(DTypeSig false "stmtHeads" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "DoStmt") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "stmtHeads" ((PVar "cands") (PVar "acc") (PCon "DoBind" (PVar "p") PWild)) (EApp (EApp (EApp (EVar "patHeads") (EVar "cands")) (EVar "acc")) (EVar "p")))
(DFunDef false "stmtHeads" ((PVar "cands") (PVar "acc") (PCon "DoLet" PWild PWild (PVar "p") PWild PWild)) (EApp (EApp (EApp (EVar "patHeads") (EVar "cands")) (EVar "acc")) (EVar "p")))
(DFunDef false "stmtHeads" (PWild (PVar "acc") (POr (PCon "DoExpr" PWild) (PCon "DoAssign" PWild PWild))) (EVar "acc"))
(DTypeSig false "patsHeads" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "patsHeads" ((PVar "cands") (PVar "acc") (PVar "ps")) (EApp (EApp (EApp (EVar "fold") (EApp (EVar "patHeads") (EVar "cands"))) (EVar "acc")) (EVar "ps")))
(DTypeSig false "patHeads" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Pat") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "patHeads" ((PVar "cands") (PVar "acc") (PCon "PCon" (PVar "n") PWild (PVar "ps"))) (EApp (EApp (EApp (EVar "patsHeads") (EVar "cands")) (EApp (EApp (EApp (EVar "noteName") (EVar "cands")) (EVar "acc")) (EVar "n"))) (EVar "ps")))
(DFunDef false "patHeads" ((PVar "cands") (PVar "acc") (PCon "PRec" (PVar "n") PWild (PVar "fields") PWild)) (EApp (EApp (EApp (EVar "fold") (EApp (EVar "recFieldHeads") (EVar "cands"))) (EApp (EApp (EApp (EVar "noteName") (EVar "cands")) (EVar "acc")) (EVar "n"))) (EVar "fields")))
(DFunDef false "patHeads" ((PVar "cands") (PVar "acc") (PCon "PCons" (PVar "a") (PVar "b"))) (EApp (EApp (EApp (EVar "patHeads") (EVar "cands")) (EApp (EApp (EApp (EVar "patHeads") (EVar "cands")) (EVar "acc")) (EVar "a"))) (EVar "b")))
(DFunDef false "patHeads" ((PVar "cands") (PVar "acc") (PCon "PTuple" (PVar "ps"))) (EApp (EApp (EApp (EVar "patsHeads") (EVar "cands")) (EVar "acc")) (EVar "ps")))
(DFunDef false "patHeads" ((PVar "cands") (PVar "acc") (PCon "PList" (PVar "ps"))) (EApp (EApp (EApp (EVar "patsHeads") (EVar "cands")) (EVar "acc")) (EVar "ps")))
(DFunDef false "patHeads" ((PVar "cands") (PVar "acc") (PCon "POr" (PVar "ps"))) (EApp (EApp (EApp (EVar "patsHeads") (EVar "cands")) (EVar "acc")) (EVar "ps")))
(DFunDef false "patHeads" ((PVar "cands") (PVar "acc") (POr (PCon "PAs" PWild PWild PWild (PVar "p")) (PCon "PLoc" PWild (PVar "p")))) (EApp (EApp (EApp (EVar "patHeads") (EVar "cands")) (EVar "acc")) (EVar "p")))
(DFunDef false "patHeads" ((PVar "cands") (PVar "acc") (PCon "PAnn" (PVar "p") (PVar "t"))) (EApp (EApp (EApp (EVar "tyHeads") (EVar "cands")) (EApp (EApp (EApp (EVar "patHeads") (EVar "cands")) (EVar "acc")) (EVar "p"))) (EVar "t")))
(DFunDef false "patHeads" (PWild (PVar "acc") (POr (PCon "PVar" PWild PWild PWild) (PCon "PWild") (PCon "PLit" PWild) (PCon "PRng" PWild PWild PWild))) (EVar "acc"))
(DTypeSig false "recFieldHeads" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "RecPatField") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "recFieldHeads" ((PVar "cands") (PVar "acc") (PCon "RecPatField" PWild PWild PWild (PCon "Some" (PVar "p")))) (EApp (EApp (EApp (EVar "patHeads") (EVar "cands")) (EVar "acc")) (EVar "p")))
(DFunDef false "recFieldHeads" (PWild (PVar "acc") (PCon "RecPatField" PWild PWild PWild (PCon "None"))) (EVar "acc"))
(DTypeSig false "tyHeads" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "tyHeads" ((PVar "cands") (PVar "acc") (PRec "TyCon" ((rf "tyConName" None)) true)) (EApp (EApp (EApp (EVar "noteName") (EVar "cands")) (EVar "acc")) (EVar "tyConName")))
(DFunDef false "tyHeads" (PWild (PVar "acc") (PCon "TyVar" PWild)) (EVar "acc"))
(DFunDef false "tyHeads" ((PVar "cands") (PVar "acc") (PCon "TyApp" (PVar "a") (PVar "b"))) (EApp (EApp (EApp (EVar "tyHeads") (EVar "cands")) (EApp (EApp (EApp (EVar "tyHeads") (EVar "cands")) (EVar "acc")) (EVar "a"))) (EVar "b")))
(DFunDef false "tyHeads" ((PVar "cands") (PVar "acc") (PCon "TyFun" (PVar "a") (PVar "b"))) (EApp (EApp (EApp (EVar "tyHeads") (EVar "cands")) (EApp (EApp (EApp (EVar "tyHeads") (EVar "cands")) (EVar "acc")) (EVar "a"))) (EVar "b")))
(DFunDef false "tyHeads" ((PVar "cands") (PVar "acc") (PCon "TyTuple" (PVar "ts"))) (EApp (EApp (EApp (EVar "fold") (EApp (EVar "tyHeads") (EVar "cands"))) (EVar "acc")) (EVar "ts")))
(DFunDef false "tyHeads" ((PVar "cands") (PVar "acc") (PCon "TyEffect" (PVar "atoms") PWild (PVar "t"))) (EApp (EApp (EApp (EVar "tyHeads") (EVar "cands")) (EApp (EApp (EApp (EVar "fold") (EApp (EVar "effAtomHeads") (EVar "cands"))) (EVar "acc")) (EVar "atoms"))) (EVar "t")))
(DFunDef false "tyHeads" ((PVar "cands") (PVar "acc") (PCon "TyConstrained" (PVar "cs") (PVar "t"))) (EApp (EApp (EApp (EVar "tyHeads") (EVar "cands")) (EApp (EApp (EApp (EVar "fold") (EApp (EVar "constraintHeads") (EVar "cands"))) (EVar "acc")) (EVar "cs"))) (EVar "t")))
(DFunDef false "tyHeads" ((PVar "cands") (PVar "acc") (PCon "TyNamed" PWild (PVar "t") PWild)) (EApp (EApp (EApp (EVar "tyHeads") (EVar "cands")) (EVar "acc")) (EVar "t")))
(DFunDef false "tyHeads" ((PVar "cands") (PVar "acc") (PCon "TyQual" (PVar "t") PWild PWild)) (EApp (EApp (EApp (EVar "tyHeads") (EVar "cands")) (EVar "acc")) (EVar "t")))
(DFunDef false "tyHeads" ((PVar "cands") (PVar "acc") (PCon "TyRow" (PVar "atoms") PWild PWild)) (EApp (EApp (EApp (EVar "fold") (EApp (EVar "effAtomHeads") (EVar "cands"))) (EVar "acc")) (EVar "atoms")))
(DFunDef false "tyHeads" (PWild (PVar "acc") (PCon "TyAuth" PWild PWild)) (EVar "acc"))
(DTypeSig false "effAtomHeads" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "EffAtomTy") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "effAtomHeads" ((PVar "cands") (PVar "acc") (PRec "EffAtomTy" ((rf "eatLabel" None)) true)) (EApp (EApp (EApp (EVar "noteName") (EVar "cands")) (EVar "acc")) (EVar "eatLabel")))
(DTypeSig false "constraintHeads" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Constraint") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "constraintHeads" ((PVar "cands") (PVar "acc") (PRec "Constraint" ((rf "constraintHead" None) (rf "constraintArgs" None)) true)) (EApp (EApp (EApp (EVar "fold") (EApp (EVar "tyHeads") (EVar "cands"))) (EApp (EApp (EApp (EVar "noteName") (EVar "cands")) (EVar "acc")) (EVar "constraintHead"))) (EVar "constraintArgs")))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Arm" true) (mem "Constraint" true) (mem "Decl" true) (mem "bareDecl" false) (mem "DeriveRef" true) (mem "DoStmt" true) (mem "EffAtomTy" true) (mem "Expr" true) (mem "ExternDecl" true) (mem "Field" true) (mem "FunClause" true) (mem "Guard" true) (mem "GuardArm" true) (mem "IfaceMethod" true) (mem "ImplMethod" true) (mem "LetBind" true) (mem "Loc" true) (mem "MethodDefault" true) (mem "Pat" true) (mem "PropParam" true) (mem "RecPatField" true) (mem "Require" true) (mem "Super" true) (mem "Ty" true) (mem "UsePath" true) (mem "ConPayload" true) (mem "Variant" true) (mem "stripLocE" false))))
(DUse false (UseGroup ("frontend" "ast_walk") ((mem "childExprs" false))))
(DUse false (UseGroup ("frontend" "visibility") ((mem "importPathOf" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromNames" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omKeys" false) (mem "omSize" false))))
(DUse false (UseGroup ("support" "path") ((mem "baseOf" false) (mem "stripMdk" false))))
(DUse false (UseGroup ("support" "util") ((mem "initList" false) (mem "joinDot" false) (mem "splitOnChar" false) (mem "startsWith" false))))
(DTypeSig true "moduleQualifier" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "moduleQualifier" ((PVar "mid")) (EApp (EVar "stringConcat") (EApp (EApp (EMethodRef "map") (EVar "capitalized")) (EApp (EApp (EVar "splitOnChar") (ELit (LChar "_"))) (EApp (EVar "lastSegment") (EVar "mid"))))))
(DTypeSig false "lastSegment" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "lastSegment" ((PVar "mid")) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "mid")) (EApp (EVar "stripMdk") (EApp (EVar "baseOf") (EVar "mid"))) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "stringLastIndexOf") (ELit (LString "."))) (EVar "mid")) (arm (PCon "Some" (PVar "i")) () (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EVar "stringLength") (EVar "mid"))) (EVar "mid"))) (arm (PCon "None") () (EVar "mid"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "capitalized" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "capitalized" ((PLit (LString ""))) (ELit (LString "")))
(DFunDef false "capitalized" ((PVar "w")) (EBinOp "++" (EApp (EVar "stringToUpper") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (ELit (LInt 1))) (EVar "w"))) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 1))) (EApp (EVar "stringLength") (EVar "w"))) (EVar "w"))))
(DTypeSig true "importedModule" (TyFun (TyCon "UsePath") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "importedModule" ((PCon "UseName" (PAs "ns" (PCons PWild (PCons PWild PWild))))) (EApp (EVar "initList") (EVar "ns")))
(DFunDef false "importedModule" ((PCon "UseName" (PVar "ns"))) (EVar "ns"))
(DFunDef false "importedModule" ((PCon "UseGroup" (PVar "ns") PWild)) (EVar "ns"))
(DFunDef false "importedModule" ((PCon "UseWild" (PVar "ns"))) (EVar "ns"))
(DFunDef false "importedModule" ((PCon "UseAlias" (PVar "ns") PWild)) (EVar "ns"))
(DTypeSig true "writtenModule" (TyFun (TyCon "Decl") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "writtenModule" ((PVar "d")) (EMatch (EApp (EVar "bareDecl") (EVar "d")) (arm (PCon "DUse" PWild (PCon "UseName" (PVar "ns")) PWild) () (EApp (EVar "Some") (EApp (EVar "joinDot") (EVar "ns")))) (arm (PCon "DUse" PWild (PVar "path") PWild) () (EApp (EVar "Some") (EApp (EVar "joinDot") (EApp (EVar "importedModule") (EVar "path"))))) (arm PWild () (EVar "None"))))
(DTypeSig true "derivedQualifier" (TyFun (TyCon "UsePath") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "derivedQualifier" ((PCon "UseAlias" PWild PWild)) (EVar "None"))
(DFunDef false "derivedQualifier" ((PVar "path")) (EMatch (EApp (EVar "importedModule") (EVar "path")) (arm (PList) () (EVar "None")) (arm (PVar "ns") () (EApp (EVar "Some") (EApp (EVar "moduleQualifier") (EApp (EVar "joinDot") (EVar "ns")))))))
(DTypeSig true "qualifierImport" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Loc") (TyCon "Decl"))))
(DFunDef false "qualifierImport" ((PVar "ns") (PVar "site")) (EApp (EApp (EApp (EVar "DUse") (EVar "False")) (EApp (EApp (EVar "UseAlias") (EVar "ns")) (EApp (EVar "moduleQualifier") (EApp (EVar "joinDot") (EVar "ns"))))) (EVar "site")))
(DTypeSig true "boundQualifier" (TyFun (TyApp (TyCon "List") (TyCon "UsePath")) (TyFun (TyCon "UsePath") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "boundQualifier" ((PVar "paths")) (EBlock (DoLet false false (PVar "written") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "filterMap") (EVar "aliasOf")) (EVar "paths"))) (EVar "omEmpty"))) (DoExpr (ELam ((PVar "path")) (EMatch (EApp (EVar "derivedQualifier") (EVar "path")) (arm (PCon "Some" (PVar "q")) ((GBool (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "q")) (EVar "written"))))) (EApp (EVar "Some") (EVar "q"))) (arm PWild () (EVar "None")))))))
(DTypeSig false "aliasOf" (TyFun (TyCon "UsePath") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "aliasOf" ((PCon "UseAlias" PWild (PVar "a"))) (EApp (EVar "Some") (EVar "a")))
(DFunDef false "aliasOf" (PWild) (EVar "None"))
(DTypeSig true "derivedQualifiers" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "derivedQualifiers" ((PVar "prog")) (EBlock (DoLet false false (PVar "paths") (EApp (EApp (EMethodRef "filterMap") (EVar "importPathOf")) (EVar "prog"))) (DoExpr (EApp (EApp (EMethodRef "filterMap") (EApp (EVar "boundQualifier") (EVar "paths"))) (EVar "paths")))))
(DTypeSig true "bindUsedQualifiers" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl"))))
(DFunDef false "bindUsedQualifiers" ((PVar "prog")) (EApp (EApp (EVar "bindQualifiersUsedBy") (EVar "prog")) (EVar "prog")))
(DTypeSig true "qualifierAliases" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl")))))
(DFunDef false "qualifierAliases" ((PVar "users") (PVar "prog")) (EBlock (DoLet false false (PVar "written") (EApp (EVar "writtenAliases") (EVar "prog"))) (DoExpr (EApp (EApp (EMethodRef "filter") (EApp (EVar "isAliasOutside") (EVar "written"))) (EApp (EApp (EVar "bindQualifiersUsedBy") (EVar "users")) (EVar "prog"))))))
(DTypeSig false "isAliasOutside" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "Decl") (TyCon "Bool"))))
(DFunDef false "isAliasOutside" ((PVar "written") (PCon "DUse" PWild (PCon "UseAlias" (PVar "ns") (PVar "a")) PWild)) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EApp (EApp (EVar "aliasKey") (EVar "ns")) (EVar "a"))) (EVar "written"))))
(DFunDef false "isAliasOutside" (PWild PWild) (EVar "False"))
(DTypeSig true "usedQualifiers" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "usedQualifiers" ((PVar "prog")) (EApp (EVar "omKeys") (EApp (EApp (EVar "qualifiersWrittenBy") (EVar "prog")) (EVar "prog"))))
(DTypeSig false "qualifiersWrittenBy" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "OrdMap") (TyCon "Unit")))))
(DFunDef false "qualifiersWrittenBy" ((PVar "users") (PVar "prog")) (EMatch (EApp (EVar "derivedQualifiers") (EVar "prog")) (arm (PList) () (EVar "omEmpty")) (arm (PVar "derived") () (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "usedHeads") (EApp (EApp (EVar "omFromNames") (EVar "derived")) (EVar "omEmpty"))) (EVar "users"))) (EVar "omEmpty")))))
(DTypeSig false "bindQualifiersUsedBy" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl")))))
(DFunDef false "bindQualifiersUsedBy" ((PVar "users") (PVar "prog")) (EBlock (DoLet false false (PVar "used") (EApp (EApp (EVar "qualifiersWrittenBy") (EVar "users")) (EVar "prog"))) (DoExpr (EIf (EBinOp "==" (EApp (EVar "omSize") (EVar "used")) (ELit (LInt 0))) (EVar "prog") (EApp (EApp (EApp (EVar "withAliases") (EVar "used")) (EApp (EVar "writtenAliases") (EVar "prog"))) (EVar "prog"))))))
(DTypeSig false "writtenAliases" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "OrdMap") (TyCon "Unit"))))
(DFunDef false "writtenAliases" ((PVar "prog")) (ELetGroup ((lgb "noteAlias" (clause ((PVar "seen") (PCon "DUse" PWild (PCon "UseAlias" (PVar "ns") (PVar "a")) PWild)) (EApp (EApp (EApp (EVar "omInsert") (EApp (EApp (EVar "aliasKey") (EVar "ns")) (EVar "a"))) (ELit LUnit)) (EVar "seen"))) (clause ((PVar "seen") (PCon "DAttrib" PWild (PVar "d"))) (EApp (EApp (EVar "noteAlias") (EVar "seen")) (EVar "d"))) (clause ((PVar "seen") PWild) (EVar "seen")))) (EApp (EApp (EApp (EMethodRef "fold") (EVar "noteAlias")) (EVar "omEmpty")) (EVar "prog"))))
(DTypeSig false "aliasKey" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "aliasKey" ((PVar "ns") (PVar "a")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "joinDot") (EVar "ns")))) (ELit (LString " as "))) (EApp (EVar "$core.display") (EVar "a"))) (ELit (LString ""))))
(DTypeSig false "withAliases" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Decl"))))))
(DFunDef false "withAliases" (PWild PWild (PList)) (EListLit))
(DFunDef false "withAliases" ((PVar "used") (PVar "seen") (PCons (PVar "d") (PVar "rest"))) (EMatch (EApp (EVar "bareDecl") (EVar "d")) (arm (PCon "DUse" PWild (PVar "path") (PVar "loc")) () (EMatch (EApp (EApp (EApp (EVar "usedAliasOf") (EVar "used")) (EVar "seen")) (EVar "path")) (arm (PCon "Some" (PTuple (PVar "ns") (PVar "q"))) () (EBinOp "::" (EVar "d") (EBinOp "::" (EApp (EApp (EApp (EVar "DUse") (EVar "False")) (EApp (EApp (EVar "UseAlias") (EVar "ns")) (EVar "q"))) (EApp (EVar "aliasSite") (EVar "loc"))) (EApp (EApp (EApp (EVar "withAliases") (EVar "used")) (EApp (EApp (EApp (EVar "omInsert") (EApp (EApp (EVar "aliasKey") (EVar "ns")) (EVar "q"))) (ELit LUnit)) (EVar "seen"))) (EVar "rest"))))) (arm (PCon "None") () (EBinOp "::" (EVar "d") (EApp (EApp (EApp (EVar "withAliases") (EVar "used")) (EVar "seen")) (EVar "rest")))))) (arm PWild () (EBinOp "::" (EVar "d") (EApp (EApp (EApp (EVar "withAliases") (EVar "used")) (EVar "seen")) (EVar "rest"))))))
(DTypeSig false "aliasSite" (TyFun (TyCon "Loc") (TyCon "Loc")))
(DFunDef false "aliasSite" ((PCon "Loc" (PVar "file") (PVar "line") (PVar "col") PWild PWild)) (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "file")) (EVar "line")) (EVar "col")) (EVar "line")) (EVar "col")))
(DTypeSig false "usedAliasOf" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "UsePath") (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))))))
(DFunDef false "usedAliasOf" ((PVar "used") (PVar "seen") (PVar "path")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "derivedQualifier") (EVar "path"))) (ELam ((PVar "q")) (ELet false (PVar "ns") (EApp (EVar "importedModule") (EVar "path")) (EIf (EBinOp "&&" (EApp (EApp (EVar "omHasKey") (EVar "q")) (EVar "used")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EApp (EApp (EVar "aliasKey") (EVar "ns")) (EVar "q"))) (EVar "seen")))) (EApp (EVar "Some") (ETuple (EVar "ns") (EVar "q"))) (EVar "None"))))))
(DTypeSig false "usedHeads" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "usedHeads" ((PVar "cands") (PVar "decls")) (EApp (EApp (EApp (EMethodRef "fold") (EApp (EVar "declHeads") (EVar "cands"))) (EListLit)) (EVar "decls")))
(DTypeSig false "noteName" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "noteName" ((PVar "cands") (PVar "acc") (PVar "n")) (EMatch (EApp (EApp (EVar "stringIndexOf") (ELit (LString "."))) (EVar "n")) (arm (PCon "Some" (PVar "i")) () (EBlock (DoLet false false (PVar "head") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EVar "i")) (EVar "n"))) (DoExpr (EIf (EApp (EApp (EVar "omHasKey") (EVar "head")) (EVar "cands")) (EBinOp "::" (EVar "head") (EVar "acc")) (EVar "acc"))))) (arm (PCon "None") () (EVar "acc"))))
(DTypeSig false "declHeads" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "declHeads" ((PVar "cands") (PVar "acc") (PVar "decl")) (ELetGroup ((lgb "go" (clause ((PCon "DTypeSig" PWild PWild (PVar "t") PWild)) (EApp (EApp (EApp (EVar "tyHeads") (EVar "cands")) (EVar "acc")) (EVar "t"))) (clause ((PCon "DExtern" (PRec "ExternDecl" ((rf "edTy" None)) true))) (EApp (EApp (EApp (EVar "tyHeads") (EVar "cands")) (EVar "acc")) (EVar "edTy"))) (clause ((PCon "DFunDef" PWild PWild (PVar "ps") (PVar "e") PWild PWild)) (EApp (EApp (EApp (EVar "exprHeads") (EVar "cands")) (EApp (EApp (EApp (EVar "patsHeads") (EVar "cands")) (EVar "acc")) (EVar "ps"))) (EVar "e"))) (clause ((PRec "DData" ((rf "dataCtors" None) (rf "dataDerives" None)) true)) (EApp (EApp (EApp (EMethodRef "fold") (EApp (EVar "deriveHeads") (EVar "cands"))) (EApp (EApp (EApp (EMethodRef "fold") (EApp (EVar "variantHeads") (EVar "cands"))) (EVar "acc")) (EVar "dataCtors"))) (EVar "dataDerives"))) (clause ((PCon "DUse" PWild PWild PWild)) (EVar "acc")) (clause ((PCon "DEffect" PWild PWild PWild PWild PWild PWild)) (EVar "acc")) (clause ((PCon "DProp" PWild PWild (PVar "params") PWild (PVar "body"))) (EApp (EApp (EApp (EVar "exprHeads") (EVar "cands")) (EApp (EApp (EApp (EMethodRef "fold") (EApp (EVar "propParamHeads") (EVar "cands"))) (EVar "acc")) (EVar "params"))) (EVar "body"))) (clause ((PCon "DTest" PWild PWild PWild (PVar "body"))) (EApp (EApp (EApp (EVar "exprHeads") (EVar "cands")) (EVar "acc")) (EVar "body"))) (clause ((PRec "DInterface" ((rf "supers" None) (rf "methods" None)) true)) (EApp (EApp (EApp (EMethodRef "fold") (EApp (EVar "ifaceMethodHeads") (EVar "cands"))) (EApp (EApp (EApp (EMethodRef "fold") (EApp (EVar "superHeads") (EVar "cands"))) (EVar "acc")) (EVar "supers"))) (EVar "methods"))) (clause ((PRec "DImpl" ((rf "iface" None) (rf "tys" None) (rf "reqs" None) (rf "methods" None)) true)) (EApp (EApp (EApp (EMethodRef "fold") (EApp (EVar "implMethodHeads") (EVar "cands"))) (EApp (EApp (EApp (EMethodRef "fold") (EApp (EVar "requireHeads") (EVar "cands"))) (EApp (EApp (EApp (EMethodRef "fold") (EApp (EVar "tyHeads") (EVar "cands"))) (EApp (EApp (EApp (EVar "noteName") (EVar "cands")) (EVar "acc")) (EVar "iface"))) (EVar "tys"))) (EVar "reqs"))) (EVar "methods"))) (clause ((PRec "DTypeAlias" ((rf "tyAliasRhs" None)) true)) (EApp (EApp (EApp (EVar "tyHeads") (EVar "cands")) (EVar "acc")) (EVar "tyAliasRhs"))) (clause ((PRec "DNewtype" ((rf "newtypeFieldTy" None) (rf "newtypeDerives" None)) true)) (EApp (EApp (EApp (EMethodRef "fold") (EApp (EVar "deriveHeads") (EVar "cands"))) (EApp (EApp (EApp (EVar "tyHeads") (EVar "cands")) (EVar "acc")) (EVar "newtypeFieldTy"))) (EVar "newtypeDerives"))) (clause ((PCon "DLetGroup" PWild (PVar "binds"))) (EApp (EApp (EApp (EMethodRef "fold") (EApp (EVar "letBindHeads") (EVar "cands"))) (EVar "acc")) (EVar "binds"))) (clause ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "go") (EVar "d"))))) (EApp (EVar "go") (EVar "decl"))))
(DTypeSig false "variantHeads" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Variant") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "variantHeads" ((PVar "cands") (PVar "acc") (PCon "Variant" PWild (PCon "ConPos" (PVar "tys")))) (EApp (EApp (EApp (EMethodRef "fold") (EApp (EVar "tyHeads") (EVar "cands"))) (EVar "acc")) (EVar "tys")))
(DFunDef false "variantHeads" ((PVar "cands") (PVar "acc") (PCon "Variant" PWild (PCon "ConNamed" (PVar "fields") PWild))) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc1") (PCon "Field" PWild (PVar "t"))) (EApp (EApp (EApp (EVar "tyHeads") (EVar "cands")) (EVar "acc1")) (EVar "t")))) (EVar "acc")) (EVar "fields")))
(DTypeSig false "deriveHeads" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "DeriveRef") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "deriveHeads" ((PVar "cands") (PVar "acc") (PCon "DeriveRef" (PVar "n") PWild)) (EApp (EApp (EApp (EVar "noteName") (EVar "cands")) (EVar "acc")) (EVar "n")))
(DTypeSig false "propParamHeads" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "PropParam") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "propParamHeads" ((PVar "cands") (PVar "acc") (PCon "PropParam" PWild PWild PWild (PVar "t"))) (EApp (EApp (EApp (EVar "tyHeads") (EVar "cands")) (EVar "acc")) (EVar "t")))
(DTypeSig false "superHeads" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Super") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "superHeads" ((PVar "cands") (PVar "acc") (PRec "Super" ((rf "superHead" None)) true)) (EApp (EApp (EApp (EVar "noteName") (EVar "cands")) (EVar "acc")) (EVar "superHead")))
(DTypeSig false "requireHeads" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Require") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "requireHeads" ((PVar "cands") (PVar "acc") (PRec "Require" ((rf "requireHead" None) (rf "requireArgs" None)) true)) (EApp (EApp (EApp (EMethodRef "fold") (EApp (EVar "tyHeads") (EVar "cands"))) (EApp (EApp (EApp (EVar "noteName") (EVar "cands")) (EVar "acc")) (EVar "requireHead"))) (EVar "requireArgs")))
(DTypeSig false "ifaceMethodHeads" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "IfaceMethod") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "ifaceMethodHeads" ((PVar "cands") (PVar "acc") (PCon "IfaceMethod" PWild (PVar "t") (PCon "None") PWild)) (EApp (EApp (EApp (EVar "tyHeads") (EVar "cands")) (EVar "acc")) (EVar "t")))
(DFunDef false "ifaceMethodHeads" ((PVar "cands") (PVar "acc") (PCon "IfaceMethod" PWild (PVar "t") (PCon "Some" (PCon "MethodDefault" (PVar "clauses"))) PWild)) (EApp (EApp (EApp (EMethodRef "fold") (EApp (EVar "clauseHeads") (EVar "cands"))) (EApp (EApp (EApp (EVar "tyHeads") (EVar "cands")) (EVar "acc")) (EVar "t"))) (EVar "clauses")))
(DTypeSig false "implMethodHeads" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "ImplMethod") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "implMethodHeads" ((PVar "cands") (PVar "acc") (PCon "ImplMethod" PWild (PVar "ps") (PVar "e"))) (EApp (EApp (EApp (EVar "exprHeads") (EVar "cands")) (EApp (EApp (EApp (EVar "patsHeads") (EVar "cands")) (EVar "acc")) (EVar "ps"))) (EVar "e")))
(DTypeSig false "letBindHeads" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "LetBind") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "letBindHeads" ((PVar "cands") (PVar "acc") (PCon "LetBind" PWild (PVar "clauses") PWild PWild)) (EApp (EApp (EApp (EMethodRef "fold") (EApp (EVar "clauseHeads") (EVar "cands"))) (EVar "acc")) (EVar "clauses")))
(DTypeSig false "clauseHeads" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "FunClause") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "clauseHeads" ((PVar "cands") (PVar "acc") (PCon "FunClause" (PVar "ps") (PVar "body"))) (EApp (EApp (EApp (EVar "exprHeads") (EVar "cands")) (EApp (EApp (EApp (EVar "patsHeads") (EVar "cands")) (EVar "acc")) (EVar "ps"))) (EVar "body")))
(DTypeSig false "clausePatHeads" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "FunClause") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "clausePatHeads" ((PVar "cands") (PVar "acc") (PCon "FunClause" (PVar "ps") PWild)) (EApp (EApp (EApp (EVar "patsHeads") (EVar "cands")) (EVar "acc")) (EVar "ps")))
(DTypeSig false "exprHeads" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "exprHeads" ((PVar "cands") (PVar "acc") (PVar "e")) (EApp (EApp (EApp (EMethodRef "fold") (EApp (EVar "exprHeads") (EVar "cands"))) (EApp (EApp (EApp (EVar "nodeHeads") (EVar "cands")) (EVar "acc")) (EVar "e"))) (EApp (EVar "childExprs") (EVar "e"))))
(DTypeSig false "nodeHeads" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "nodeHeads" ((PVar "cands") (PVar "acc") (PCon "EVar" (PVar "n"))) (EApp (EApp (EApp (EVar "noteName") (EVar "cands")) (EVar "acc")) (EVar "n")))
(DFunDef false "nodeHeads" ((PVar "cands") (PVar "acc") (PCon "EFieldAccess" (PVar "head") PWild PWild)) (EMatch (EApp (EVar "stripLocE") (EVar "head")) (arm (PCon "EVar" (PVar "q")) ((GBool (EApp (EApp (EVar "omHasKey") (EVar "q")) (EVar "cands")))) (EBinOp "::" (EVar "q") (EVar "acc"))) (arm PWild () (EVar "acc"))))
(DFunDef false "nodeHeads" ((PVar "cands") (PVar "acc") (PCon "ELam" (PVar "ps") PWild)) (EApp (EApp (EApp (EVar "patsHeads") (EVar "cands")) (EVar "acc")) (EVar "ps")))
(DFunDef false "nodeHeads" ((PVar "cands") (PVar "acc") (PCon "ELet" PWild PWild (PVar "p") PWild PWild)) (EApp (EApp (EApp (EVar "patHeads") (EVar "cands")) (EVar "acc")) (EVar "p")))
(DFunDef false "nodeHeads" ((PVar "cands") (PVar "acc") (PCon "EMatch" PWild (PVar "arms"))) (EApp (EApp (EApp (EMethodRef "fold") (EApp (EVar "armHeads") (EVar "cands"))) (EVar "acc")) (EVar "arms")))
(DFunDef false "nodeHeads" ((PVar "cands") (PVar "acc") (PCon "ELetGroup" (PVar "binds") PWild)) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc1") (PCon "LetBind" PWild (PVar "clauses") PWild PWild)) (EApp (EApp (EApp (EMethodRef "fold") (EApp (EVar "clausePatHeads") (EVar "cands"))) (EVar "acc1")) (EVar "clauses")))) (EVar "acc")) (EVar "binds")))
(DFunDef false "nodeHeads" ((PVar "cands") (PVar "acc") (PCon "EAnnot" PWild (PVar "t"))) (EApp (EApp (EApp (EVar "tyHeads") (EVar "cands")) (EVar "acc")) (EVar "t")))
(DFunDef false "nodeHeads" ((PVar "cands") (PVar "acc") (PCon "EHeadAnnot" PWild (PVar "t"))) (EApp (EApp (EApp (EVar "tyHeads") (EVar "cands")) (EVar "acc")) (EVar "t")))
(DFunDef false "nodeHeads" ((PVar "cands") (PVar "acc") (PCon "EBlock" (PVar "stmts"))) (EApp (EApp (EApp (EMethodRef "fold") (EApp (EVar "stmtHeads") (EVar "cands"))) (EVar "acc")) (EVar "stmts")))
(DFunDef false "nodeHeads" ((PVar "cands") (PVar "acc") (PCon "EDo" PWild (PVar "stmts"))) (EApp (EApp (EApp (EMethodRef "fold") (EApp (EVar "stmtHeads") (EVar "cands"))) (EVar "acc")) (EVar "stmts")))
(DFunDef false "nodeHeads" ((PVar "cands") (PVar "acc") (PCon "EGuards" (PVar "arms"))) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc1") (PCon "GuardArm" (PVar "gs") PWild)) (EApp (EApp (EApp (EMethodRef "fold") (EApp (EVar "guardHeads") (EVar "cands"))) (EVar "acc1")) (EVar "gs")))) (EVar "acc")) (EVar "arms")))
(DFunDef false "nodeHeads" ((PVar "cands") (PVar "acc") (PCon "ERecordCreate" (PVar "n") PWild PWild)) (EApp (EApp (EApp (EVar "noteName") (EVar "cands")) (EVar "acc")) (EVar "n")))
(DFunDef false "nodeHeads" ((PVar "cands") (PVar "acc") (PCon "EVariantUpdate" (PVar "n") PWild PWild PWild)) (EApp (EApp (EApp (EVar "noteName") (EVar "cands")) (EVar "acc")) (EVar "n")))
(DFunDef false "nodeHeads" (PWild (PVar "acc") (POr (PCon "ELit" PWild) (PCon "EApp" PWild PWild) (PCon "EIf" PWild PWild PWild) (PCon "EBinOp" PWild PWild PWild PWild) (PCon "EUnOp" PWild PWild PWild) (PCon "EInfix" PWild PWild PWild) (PCon "ETuple" PWild) (PCon "EListLit" PWild) (PCon "EArrayLit" PWild) (PCon "ERangeList" PWild PWild PWild) (PCon "ERangeArray" PWild PWild PWild) (PCon "ESlice" PWild PWild PWild PWild) (PCon "ESection" PWild) (PCon "EIndex" PWild PWild) (PCon "EStringInterp" PWild) (PCon "ERecordUpdate" PWild PWild PWild) (PCon "EMapLit" PWild PWild) (PCon "ESetLit" PWild PWild) (PCon "EAsPat" PWild PWild) (PCon "EOrPat" PWild) (PCon "EMethodRef" PWild) (PCon "EDictApp" PWild) (PCon "EVarAt" PWild PWild) (PCon "ERef" PWild PWild) (PCon "EMethodAt" PWild PWild PWild) (PCon "EDictAt" PWild PWild PWild) (PCon "ELoc" PWild PWild) (PCon "EDoOrigin" PWild PWild) (PCon "ENumLit" PWild PWild PWild) (PCon "EWideLit" PWild PWild PWild PWild))) (EVar "acc"))
(DTypeSig false "armHeads" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Arm") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "armHeads" ((PVar "cands") (PVar "acc") (PCon "Arm" (PVar "p") (PVar "gs") PWild)) (EApp (EApp (EApp (EMethodRef "fold") (EApp (EVar "guardHeads") (EVar "cands"))) (EApp (EApp (EApp (EVar "patHeads") (EVar "cands")) (EVar "acc")) (EVar "p"))) (EVar "gs")))
(DTypeSig false "guardHeads" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Guard") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "guardHeads" (PWild (PVar "acc") (PCon "GBool" PWild)) (EVar "acc"))
(DFunDef false "guardHeads" ((PVar "cands") (PVar "acc") (PCon "GBind" (PVar "p") PWild)) (EApp (EApp (EApp (EVar "patHeads") (EVar "cands")) (EVar "acc")) (EVar "p")))
(DTypeSig false "stmtHeads" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "DoStmt") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "stmtHeads" ((PVar "cands") (PVar "acc") (PCon "DoBind" (PVar "p") PWild)) (EApp (EApp (EApp (EVar "patHeads") (EVar "cands")) (EVar "acc")) (EVar "p")))
(DFunDef false "stmtHeads" ((PVar "cands") (PVar "acc") (PCon "DoLet" PWild PWild (PVar "p") PWild PWild)) (EApp (EApp (EApp (EVar "patHeads") (EVar "cands")) (EVar "acc")) (EVar "p")))
(DFunDef false "stmtHeads" (PWild (PVar "acc") (POr (PCon "DoExpr" PWild) (PCon "DoAssign" PWild PWild))) (EVar "acc"))
(DTypeSig false "patsHeads" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "patsHeads" ((PVar "cands") (PVar "acc") (PVar "ps")) (EApp (EApp (EApp (EMethodRef "fold") (EApp (EVar "patHeads") (EVar "cands"))) (EVar "acc")) (EVar "ps")))
(DTypeSig false "patHeads" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Pat") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "patHeads" ((PVar "cands") (PVar "acc") (PCon "PCon" (PVar "n") PWild (PVar "ps"))) (EApp (EApp (EApp (EVar "patsHeads") (EVar "cands")) (EApp (EApp (EApp (EVar "noteName") (EVar "cands")) (EVar "acc")) (EVar "n"))) (EVar "ps")))
(DFunDef false "patHeads" ((PVar "cands") (PVar "acc") (PCon "PRec" (PVar "n") PWild (PVar "fields") PWild)) (EApp (EApp (EApp (EMethodRef "fold") (EApp (EVar "recFieldHeads") (EVar "cands"))) (EApp (EApp (EApp (EVar "noteName") (EVar "cands")) (EVar "acc")) (EVar "n"))) (EVar "fields")))
(DFunDef false "patHeads" ((PVar "cands") (PVar "acc") (PCon "PCons" (PVar "a") (PVar "b"))) (EApp (EApp (EApp (EVar "patHeads") (EVar "cands")) (EApp (EApp (EApp (EVar "patHeads") (EVar "cands")) (EVar "acc")) (EVar "a"))) (EVar "b")))
(DFunDef false "patHeads" ((PVar "cands") (PVar "acc") (PCon "PTuple" (PVar "ps"))) (EApp (EApp (EApp (EVar "patsHeads") (EVar "cands")) (EVar "acc")) (EVar "ps")))
(DFunDef false "patHeads" ((PVar "cands") (PVar "acc") (PCon "PList" (PVar "ps"))) (EApp (EApp (EApp (EVar "patsHeads") (EVar "cands")) (EVar "acc")) (EVar "ps")))
(DFunDef false "patHeads" ((PVar "cands") (PVar "acc") (PCon "POr" (PVar "ps"))) (EApp (EApp (EApp (EVar "patsHeads") (EVar "cands")) (EVar "acc")) (EVar "ps")))
(DFunDef false "patHeads" ((PVar "cands") (PVar "acc") (POr (PCon "PAs" PWild PWild PWild (PVar "p")) (PCon "PLoc" PWild (PVar "p")))) (EApp (EApp (EApp (EVar "patHeads") (EVar "cands")) (EVar "acc")) (EVar "p")))
(DFunDef false "patHeads" ((PVar "cands") (PVar "acc") (PCon "PAnn" (PVar "p") (PVar "t"))) (EApp (EApp (EApp (EVar "tyHeads") (EVar "cands")) (EApp (EApp (EApp (EVar "patHeads") (EVar "cands")) (EVar "acc")) (EVar "p"))) (EVar "t")))
(DFunDef false "patHeads" (PWild (PVar "acc") (POr (PCon "PVar" PWild PWild PWild) (PCon "PWild") (PCon "PLit" PWild) (PCon "PRng" PWild PWild PWild))) (EVar "acc"))
(DTypeSig false "recFieldHeads" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "RecPatField") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "recFieldHeads" ((PVar "cands") (PVar "acc") (PCon "RecPatField" PWild PWild PWild (PCon "Some" (PVar "p")))) (EApp (EApp (EApp (EVar "patHeads") (EVar "cands")) (EVar "acc")) (EVar "p")))
(DFunDef false "recFieldHeads" (PWild (PVar "acc") (PCon "RecPatField" PWild PWild PWild (PCon "None"))) (EVar "acc"))
(DTypeSig false "tyHeads" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "tyHeads" ((PVar "cands") (PVar "acc") (PRec "TyCon" ((rf "tyConName" None)) true)) (EApp (EApp (EApp (EVar "noteName") (EVar "cands")) (EVar "acc")) (EVar "tyConName")))
(DFunDef false "tyHeads" (PWild (PVar "acc") (PCon "TyVar" PWild)) (EVar "acc"))
(DFunDef false "tyHeads" ((PVar "cands") (PVar "acc") (PCon "TyApp" (PVar "a") (PVar "b"))) (EApp (EApp (EApp (EVar "tyHeads") (EVar "cands")) (EApp (EApp (EApp (EVar "tyHeads") (EVar "cands")) (EVar "acc")) (EVar "a"))) (EVar "b")))
(DFunDef false "tyHeads" ((PVar "cands") (PVar "acc") (PCon "TyFun" (PVar "a") (PVar "b"))) (EApp (EApp (EApp (EVar "tyHeads") (EVar "cands")) (EApp (EApp (EApp (EVar "tyHeads") (EVar "cands")) (EVar "acc")) (EVar "a"))) (EVar "b")))
(DFunDef false "tyHeads" ((PVar "cands") (PVar "acc") (PCon "TyTuple" (PVar "ts"))) (EApp (EApp (EApp (EMethodRef "fold") (EApp (EVar "tyHeads") (EVar "cands"))) (EVar "acc")) (EVar "ts")))
(DFunDef false "tyHeads" ((PVar "cands") (PVar "acc") (PCon "TyEffect" (PVar "atoms") PWild (PVar "t"))) (EApp (EApp (EApp (EVar "tyHeads") (EVar "cands")) (EApp (EApp (EApp (EMethodRef "fold") (EApp (EVar "effAtomHeads") (EVar "cands"))) (EVar "acc")) (EVar "atoms"))) (EVar "t")))
(DFunDef false "tyHeads" ((PVar "cands") (PVar "acc") (PCon "TyConstrained" (PVar "cs") (PVar "t"))) (EApp (EApp (EApp (EVar "tyHeads") (EVar "cands")) (EApp (EApp (EApp (EMethodRef "fold") (EApp (EVar "constraintHeads") (EVar "cands"))) (EVar "acc")) (EVar "cs"))) (EVar "t")))
(DFunDef false "tyHeads" ((PVar "cands") (PVar "acc") (PCon "TyNamed" PWild (PVar "t") PWild)) (EApp (EApp (EApp (EVar "tyHeads") (EVar "cands")) (EVar "acc")) (EVar "t")))
(DFunDef false "tyHeads" ((PVar "cands") (PVar "acc") (PCon "TyQual" (PVar "t") PWild PWild)) (EApp (EApp (EApp (EVar "tyHeads") (EVar "cands")) (EVar "acc")) (EVar "t")))
(DFunDef false "tyHeads" ((PVar "cands") (PVar "acc") (PCon "TyRow" (PVar "atoms") PWild PWild)) (EApp (EApp (EApp (EMethodRef "fold") (EApp (EVar "effAtomHeads") (EVar "cands"))) (EVar "acc")) (EVar "atoms")))
(DFunDef false "tyHeads" (PWild (PVar "acc") (PCon "TyAuth" PWild PWild)) (EVar "acc"))
(DTypeSig false "effAtomHeads" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "EffAtomTy") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "effAtomHeads" ((PVar "cands") (PVar "acc") (PRec "EffAtomTy" ((rf "eatLabel" None)) true)) (EApp (EApp (EApp (EVar "noteName") (EVar "cands")) (EVar "acc")) (EVar "eatLabel")))
(DTypeSig false "constraintHeads" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Constraint") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "constraintHeads" ((PVar "cands") (PVar "acc") (PRec "Constraint" ((rf "constraintHead" None) (rf "constraintArgs" None)) true)) (EApp (EApp (EApp (EMethodRef "fold") (EApp (EVar "tyHeads") (EVar "cands"))) (EApp (EApp (EApp (EVar "noteName") (EVar "cands")) (EVar "acc")) (EVar "constraintHead"))) (EVar "constraintArgs")))
