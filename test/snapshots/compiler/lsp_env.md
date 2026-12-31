# META
source_lines=254
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/lsp_env.mdk — the names a checked document can write, each with the
-- scheme its drive gave it (`HoverEnv`), and the scheme of the name written at a place.

import types.tc_mono.{headMonoNode}
import driver.diagnostics.{internalFrontWalk}
import driver.interface_files.{PreludeInputs}
import frontend.ast.{TyConOrigin(..), locLine, Decl, Loc(..)}
import frontend.desugar.{desugarStamped}
import frontend.parser.{parseWithPositionsOpt, Positions}
import frontend.resolve.{fileDriveName, resolveFile}
import list.{head, maximumBy, findMap, reverse, lookup}
import support.ordmap.{OrdMap}
import tools.lint_scope.{
  Binder, BinderKind(..), FileScopes, bindersNamed, binderOf, buildScopes,
  isLocalBinder
}
import tools.lsp_names.{RecordType(..)}
import tools.name_places.{NamePlace(..), isUpperName}
import tools.source_tokens.{Tok}
import types.publish.{
  PubScheme, PartialAnalysis, ScopeNames, TcReport, ppPubScheme, pubSchemeIn
}
import types.repr.{Mono(..), Scheme(..)}
import types.target_profile.{selectedProfile}
import types.type_spelling.{TypeScope, scopeOfFile}
import types.typecheck.{driveInputsFor, checkOneReportK, entrySplit}

-- The env of a document over the prelude alone.  A hover or a completion lands on a name
-- of the prelude as readily as on one of the document, so both are in it, kept apart: a
-- lookup asks the document's own schemes first.
-- [userRaw] is a located parse: a local is found by the place of its binder, which an
-- unlocated parse does not have.
export
docEnv : PreludeInputs -> String -> List Decl -> HoverEnv
docEnv prelude docId userRaw =
  -- Hover, completion and inlay hints report no faults, so the env is built
  -- with the internal-extern guard off whatever the buffer's file is trusted for.
  let walk = internalFrontWalk [] prelude.pnRuntimeSrc prelude.pnCoreSrc
  let resolved =
    resolveFile walk (fileDriveName docId) (desugarStamped docId "" userRaw)
  reportEnv
    docId
    (checkOneReportK (driveInputsFor !selectedProfile False []) False resolved)

-- The single-document env of a drive's report: its own schemes and the
-- prelude's (see `docEnv`), with the locals and seed of its partial analysis.
export
reportEnv : String -> TcReport -> HoverEnv
reportEnv docId report =
  let (preludeSchemes, entry) = entrySplit report
  let env = hoverEnvOf entry.schemes preludeSchemes report.trPartial
  { env | heTypeScope = scopeOfFile docId env.heTypeScope }

-- The lookup tiers one drive gave a document: the entry's own schemes, then the
-- prelude's (a project's are in its seed), then the locals and the import seed
-- its `PartialAnalysis` holds, with the names an import binds and the capitalised
-- names the document can write.
public export data HoverEnv = HoverEnv {
  heSchemes : List (String, PubScheme),
  hePrelude : List (String, PubScheme),
  heLocals : List (String, PubScheme, Option Loc),
  heSeed : List (String, PubScheme),
  heImported : OrdMap Unit,
  heTypeScope : TypeScope,
  heNames : Unit -> ScopeNames,
}

export
hoverEnvOf : List (String, PubScheme) ->
  List (String, PubScheme) ->
  PartialAnalysis ->
  HoverEnv
hoverEnvOf schemes prelude pa = HoverEnv {
  heSchemes = schemes,
  hePrelude = prelude,
  heLocals = pa.paLocals,
  heSeed = pa.paSeed,
  heImported = pa.paImported,
  heTypeScope = pa.paTypeScope,
  heNames = pa.paNames,
}

-- The scheme found for a name, by the tier that answered: the env, a local, the import
-- seed.  Each scheme carries the context it was published with.
public export data HoverHit =
  | EnvHit PubScheme
  | LocalHit PubScheme
  | SeedHit PubScheme

-- An identifier under a cursor: its text and place, and as the source writes it,
-- with the qualifier in front when it has one.
-- [wnHead] marks the first name of a line, outside braces: where a clause of a
-- `where` or `let` helper is named.
public export data WrittenName = WrittenName {
  wnText : String,
  wnLoc : Loc,
  wnQualified : Option String,
  wnHead : Bool,
  wnSort : NameSort,
}

-- What kind of thing a name stands for where it is written.  A field, after a `.` that no
-- qualifier is before or as a label, has no scheme here.
public export data NameSort =
  | SortValue
  | SortConstructor
  | SortType
  | SortField
  | SortQualifier
  deriving (Eq)

nameSort : Tok -> NamePlace -> NameSort
nameSort tok place =
  let upper = isUpperName tok.tkText
  match place
    _ if tok.tkQualifier => SortQualifier
    PlaceType | PlaceTypeHead => SortType
    PlaceField => SortField
    PlaceImport if upper => SortType
    _ if upper => SortConstructor
    _ => SortValue

-- The name that covers the (0-based) line and column or ends there, or None on a
-- string's text, a comment, an operator or a blank.  No two names touch.
export
writtenNameAt : List (Tok, NamePlace) -> (Int, Int) -> Option WrittenName
writtenNameAt tokens = nameCovering (writtenNames tokens)

nameCovering : List WrittenName -> (Int, Int) -> Option WrittenName
nameCovering names (line, col) =
  findMap
    (name => match name.wnLoc
      Loc _ l c _ ec if l == line + 1 && c <= col && col <= ec => Some name
      _ => None)
    names

writtenNames : List (Tok, NamePlace) -> List WrittenName
writtenNames tokens = go None 0 [] tokens
  where
    go _ _ names [] = reverse names
    go before above names ((tok, place) :: rest) =
      let line = locLine tok.tkLoc
      let qualifier = if tok.tkAfterDot && not tok.tkPath then before else None
      let name = WrittenName {
        wnText = tok.tkText,
        wnLoc = tok.tkLoc,
        wnQualified = map (q => "\{q}.\{tok.tkText}") qualifier,
        wnHead = above < line && not tok.tkInBrace,
        wnSort =
          if tok.tkAfterDot && not tok.tkPath && isNone qualifier then
            SortField
          else
            nameSort tok place,
      }
      let next = if tok.tkQualifier then Some tok.tkText else None
      go next line (name :: names) rest

-- The lexical scopes of a buffer that parses.
export
scopesOf : Option (List Decl, Positions) -> Option FileScopes
scopesOf = map ((decls, _) => buildScopes decls)

-- The scheme of the binding a name refers to where it stands.  A name a local
-- binder of the buffer binds has that binder's scheme, or none when the drive
-- captured none for it: another binding of the same spelling is not its type.
-- Any other name is a global, looked up as it is written.  A type, a variable of one and
-- a label have no scheme.
export
hoverSchemeAt : Option FileScopes -> HoverEnv -> WrittenName -> Option HoverHit
hoverSchemeAt scopes env name = match name.wnQualified
  _ if name.wnSort == SortField || name.wnSort == SortType => None
  _ if isUpperName name.wnText =>
    if name.wnSort == SortConstructor then
      (env.heNames ()).snCtors
        |> lookup (optionOr name.wnText name.wnQualified)
        |> map EnvHit
    else
      None
  Some qualified => globalScheme qualified env
  None => match flatMap (localBinderAt name) scopes
    Some binder => map LocalHit (binderScheme binder env.heLocals)
    None => globalScheme name.wnText env

-- The env carries neither the import seed's names nor `runtime.mdk`'s externs.
globalScheme : String -> HoverEnv -> Option HoverHit
globalScheme name env = match lookup name (env.heSchemes ++ env.hePrelude)
  Some p => Some (EnvHit p)
  None => map SeedHit (lookup name env.heSeed)

localBinderAt : WrittenName -> FileScopes -> Option Binder
localBinderAt name scopes = match binderOf scopes name.wnLoc
  Some binder =>
    if isLocalBinder binder && binder.binderName == name.wnText then
      Some binder
    else
      None
  None => if name.wnHead then clauseBinder name scopes else None

-- The helper whose later clause [name] heads, a place the scope model holds no
-- site for: layout puts it under the first clause, so it is the last binder of the
-- name above it in its own column.
clauseBinder : WrittenName -> FileScopes -> Option Binder
clauseBinder name scopes =
  let (Loc _ line col _ _) = name.wnLoc
  let above b = match b.binderSpan
    Loc _ l c _ _ => b.binderKind == BWhere && c == col && l < line
  maximumBy
    (a b => compare (locLine a.binderSpan) (locLine b.binderSpan))
    (filter above (bindersNamed scopes name.wnText))

-- The scheme the drive captured where [binder] stands.
export
binderScheme : Binder ->
  List (String, PubScheme, Option Loc) ->
  Option PubScheme
binderScheme binder locals =
  findMap
    ((name, scheme, loc) => match loc
      Some at if name == binder.binderName && sameStart at binder.binderSpan =>
        Some scheme
      _ => None)
    locals

sameStart : Loc -> Loc -> Bool
sameStart (Loc _ l1 c1 _ _) (Loc _ l2 c2 _ _) = l1 == l2 && c1 == c2

-- Render a hit with the context it was published with: an own binding never
-- takes the prelude's context, and a prelude binding takes its own.
export
ppHoverScheme : TypeScope -> HoverHit -> String
ppHoverScheme scope (EnvHit p) = ppPubScheme (pubSchemeIn scope p)
ppHoverScheme scope (LocalHit p) = ppPubScheme (pubSchemeIn scope p)
ppHoverScheme scope (SeedHit p) = ppPubScheme (pubSchemeIn scope p)

-- The type of the value [tok] names, without its arguments, when it may be a record's.
export
recordTypeOf : Option FileScopes -> HoverEnv -> Tok -> Option RecordType
recordTypeOf scopes env tok = do
  name <- head (writtenNames [(tok, PlaceValue)])
  hit <- hoverSchemeAt scopes env name
  recordOf hit

export
recordOf : HoverHit -> Option RecordType
recordOf (EnvHit p | LocalHit p | SeedHit p) =
  let (Forall _ _ _ _ _ t) = p.psScheme
  match headMonoNode t
    TCon name (OriginModule declarer) => Some (DeclaredIn declarer name)
    TCon name _ => Some (Written name)
    _ => None

export
scopesOfSource : String -> Option FileScopes
scopesOfSource text = scopesOf (parseWithPositionsOpt text)
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("types" "tc_mono") ((mem "headMonoNode" false))))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "internalFrontWalk" false))))
(DUse false (UseGroup ("driver" "interface_files") ((mem "PreludeInputs" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "TyConOrigin" true) (mem "locLine" false) (mem "Decl" false) (mem "Loc" true))))
(DUse false (UseGroup ("frontend" "desugar") ((mem "desugarStamped" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "parseWithPositionsOpt" false) (mem "Positions" false))))
(DUse false (UseGroup ("frontend" "resolve") ((mem "fileDriveName" false) (mem "resolveFile" false))))
(DUse false (UseGroup ("list") ((mem "head" false) (mem "maximumBy" false) (mem "findMap" false) (mem "reverse" false) (mem "lookup" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false))))
(DUse false (UseGroup ("tools" "lint_scope") ((mem "Binder" false) (mem "BinderKind" true) (mem "FileScopes" false) (mem "bindersNamed" false) (mem "binderOf" false) (mem "buildScopes" false) (mem "isLocalBinder" false))))
(DUse false (UseGroup ("tools" "lsp_names") ((mem "RecordType" true))))
(DUse false (UseGroup ("tools" "name_places") ((mem "NamePlace" true) (mem "isUpperName" false))))
(DUse false (UseGroup ("tools" "source_tokens") ((mem "Tok" false))))
(DUse false (UseGroup ("types" "publish") ((mem "PubScheme" false) (mem "PartialAnalysis" false) (mem "ScopeNames" false) (mem "TcReport" false) (mem "ppPubScheme" false) (mem "pubSchemeIn" false))))
(DUse false (UseGroup ("types" "repr") ((mem "Mono" true) (mem "Scheme" true))))
(DUse false (UseGroup ("types" "target_profile") ((mem "selectedProfile" false))))
(DUse false (UseGroup ("types" "type_spelling") ((mem "TypeScope" false) (mem "scopeOfFile" false))))
(DUse false (UseGroup ("types" "typecheck") ((mem "driveInputsFor" false) (mem "checkOneReportK" false) (mem "entrySplit" false))))
(DTypeSig true "docEnv" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "HoverEnv")))))
(DFunDef false "docEnv" ((PVar "prelude") (PVar "docId") (PVar "userRaw")) (EBlock (DoLet false false (PVar "walk") (EApp (EApp (EApp (EVar "internalFrontWalk") (EListLit)) (EFieldAccess (EVar "prelude") "pnRuntimeSrc")) (EFieldAccess (EVar "prelude") "pnCoreSrc"))) (DoLet false false (PVar "resolved") (EApp (EApp (EApp (EVar "resolveFile") (EVar "walk")) (EApp (EVar "fileDriveName") (EVar "docId"))) (EApp (EApp (EApp (EVar "desugarStamped") (EVar "docId")) (ELit (LString ""))) (EVar "userRaw")))) (DoExpr (EApp (EApp (EVar "reportEnv") (EVar "docId")) (EApp (EApp (EApp (EVar "checkOneReportK") (EApp (EApp (EApp (EVar "driveInputsFor") (EUnOp "!" (EVar "selectedProfile"))) (EVar "False")) (EListLit))) (EVar "False")) (EVar "resolved"))))))
(DTypeSig true "reportEnv" (TyFun (TyCon "String") (TyFun (TyCon "TcReport") (TyCon "HoverEnv"))))
(DFunDef false "reportEnv" ((PVar "docId") (PVar "report")) (EBlock (DoLet false false (PTuple (PVar "preludeSchemes") (PVar "entry")) (EApp (EVar "entrySplit") (EVar "report"))) (DoLet false false (PVar "env") (EApp (EApp (EApp (EVar "hoverEnvOf") (EFieldAccess (EVar "entry") "schemes")) (EVar "preludeSchemes")) (EFieldAccess (EVar "report") "trPartial"))) (DoExpr (ERecordUpdate (EVar "env") ((fa "heTypeScope" (EApp (EApp (EVar "scopeOfFile") (EVar "docId")) (EFieldAccess (EVar "env") "heTypeScope"))))))))
(DData Public "HoverEnv" () ((variant "HoverEnv" (ConNamed (field "heSchemes" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "PubScheme")))) (field "hePrelude" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "PubScheme")))) (field "heLocals" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "PubScheme") (TyApp (TyCon "Option") (TyCon "Loc"))))) (field "heSeed" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "PubScheme")))) (field "heImported" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "heTypeScope" (TyCon "TypeScope")) (field "heNames" (TyFun (TyCon "Unit") (TyCon "ScopeNames")))))) ())
(DTypeSig true "hoverEnvOf" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "PubScheme"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "PubScheme"))) (TyFun (TyCon "PartialAnalysis") (TyCon "HoverEnv")))))
(DFunDef false "hoverEnvOf" ((PVar "schemes") (PVar "prelude") (PVar "pa")) (ERecordCreate "HoverEnv" ((fa "heSchemes" (EVar "schemes")) (fa "hePrelude" (EVar "prelude")) (fa "heLocals" (EFieldAccess (EVar "pa") "paLocals")) (fa "heSeed" (EFieldAccess (EVar "pa") "paSeed")) (fa "heImported" (EFieldAccess (EVar "pa") "paImported")) (fa "heTypeScope" (EFieldAccess (EVar "pa") "paTypeScope")) (fa "heNames" (EFieldAccess (EVar "pa") "paNames")))))
(DData Public "HoverHit" () ((variant "EnvHit" (ConPos (TyCon "PubScheme"))) (variant "LocalHit" (ConPos (TyCon "PubScheme"))) (variant "SeedHit" (ConPos (TyCon "PubScheme")))) ())
(DData Public "WrittenName" () ((variant "WrittenName" (ConNamed (field "wnText" (TyCon "String")) (field "wnLoc" (TyCon "Loc")) (field "wnQualified" (TyApp (TyCon "Option") (TyCon "String"))) (field "wnHead" (TyCon "Bool")) (field "wnSort" (TyCon "NameSort"))))) ())
(DData Public "NameSort" () ((variant "SortValue" (ConPos)) (variant "SortConstructor" (ConPos)) (variant "SortType" (ConPos)) (variant "SortField" (ConPos)) (variant "SortQualifier" (ConPos))) ())
(DImpl true "Eq" ((TyCon "NameSort")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "SortValue") (PCon "SortValue")) () (EVar "True")) (arm (PTuple (PCon "SortConstructor") (PCon "SortConstructor")) () (EVar "True")) (arm (PTuple (PCon "SortType") (PCon "SortType")) () (EVar "True")) (arm (PTuple (PCon "SortField") (PCon "SortField")) () (EVar "True")) (arm (PTuple (PCon "SortQualifier") (PCon "SortQualifier")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DTypeSig false "nameSort" (TyFun (TyCon "Tok") (TyFun (TyCon "NamePlace") (TyCon "NameSort"))))
(DFunDef false "nameSort" ((PVar "tok") (PVar "place")) (EBlock (DoLet false false (PVar "upper") (EApp (EVar "isUpperName") (EFieldAccess (EVar "tok") "tkText"))) (DoExpr (EMatch (EVar "place") (arm PWild ((GBool (EFieldAccess (EVar "tok") "tkQualifier"))) (EVar "SortQualifier")) (arm (POr (PCon "PlaceType") (PCon "PlaceTypeHead")) () (EVar "SortType")) (arm (PCon "PlaceField") () (EVar "SortField")) (arm (PCon "PlaceImport") ((GBool (EVar "upper"))) (EVar "SortType")) (arm PWild ((GBool (EVar "upper"))) (EVar "SortConstructor")) (arm PWild () (EVar "SortValue"))))))
(DTypeSig true "writtenNameAt" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Tok") (TyCon "NamePlace"))) (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyApp (TyCon "Option") (TyCon "WrittenName")))))
(DFunDef false "writtenNameAt" ((PVar "tokens")) (EApp (EVar "nameCovering") (EApp (EVar "writtenNames") (EVar "tokens"))))
(DTypeSig false "nameCovering" (TyFun (TyApp (TyCon "List") (TyCon "WrittenName")) (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyApp (TyCon "Option") (TyCon "WrittenName")))))
(DFunDef false "nameCovering" ((PVar "names") (PTuple (PVar "line") (PVar "col"))) (EApp (EApp (EVar "findMap") (ELam ((PVar "name")) (EMatch (EFieldAccess (EVar "name") "wnLoc") (arm (PCon "Loc" PWild (PVar "l") (PVar "c") PWild (PVar "ec")) ((GBool (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "l") (EBinOp "+" (EVar "line") (ELit (LInt 1)))) (EBinOp "<=" (EVar "c") (EVar "col"))) (EBinOp "<=" (EVar "col") (EVar "ec"))))) (EApp (EVar "Some") (EVar "name"))) (arm PWild () (EVar "None"))))) (EVar "names")))
(DTypeSig false "writtenNames" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Tok") (TyCon "NamePlace"))) (TyApp (TyCon "List") (TyCon "WrittenName"))))
(DFunDef false "writtenNames" ((PVar "tokens")) (ELetGroup ((lgb "go" (clause (PWild PWild (PVar "names") (PList)) (EApp (EVar "reverse") (EVar "names"))) (clause ((PVar "before") (PVar "above") (PVar "names") (PCons (PTuple (PVar "tok") (PVar "place")) (PVar "rest"))) (EBlock (DoLet false false (PVar "line") (EApp (EVar "locLine") (EFieldAccess (EVar "tok") "tkLoc"))) (DoLet false false (PVar "qualifier") (EIf (EBinOp "&&" (EFieldAccess (EVar "tok") "tkAfterDot") (EApp (EVar "not") (EFieldAccess (EVar "tok") "tkPath"))) (EVar "before") (EVar "None"))) (DoLet false false (PVar "name") (ERecordCreate "WrittenName" ((fa "wnText" (EFieldAccess (EVar "tok") "tkText")) (fa "wnLoc" (EFieldAccess (EVar "tok") "tkLoc")) (fa "wnQualified" (EApp (EApp (EVar "map") (ELam ((PVar "q")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "q"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EFieldAccess (EVar "tok") "tkText"))) (ELit (LString ""))))) (EVar "qualifier"))) (fa "wnHead" (EBinOp "&&" (EBinOp "<" (EVar "above") (EVar "line")) (EApp (EVar "not") (EFieldAccess (EVar "tok") "tkInBrace")))) (fa "wnSort" (EIf (EBinOp "&&" (EBinOp "&&" (EFieldAccess (EVar "tok") "tkAfterDot") (EApp (EVar "not") (EFieldAccess (EVar "tok") "tkPath"))) (EApp (EVar "isNone") (EVar "qualifier"))) (EVar "SortField") (EApp (EApp (EVar "nameSort") (EVar "tok")) (EVar "place"))))))) (DoLet false false (PVar "next") (EIf (EFieldAccess (EVar "tok") "tkQualifier") (EApp (EVar "Some") (EFieldAccess (EVar "tok") "tkText")) (EVar "None"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "go") (EVar "next")) (EVar "line")) (EBinOp "::" (EVar "name") (EVar "names"))) (EVar "rest"))))))) (EApp (EApp (EApp (EApp (EVar "go") (EVar "None")) (ELit (LInt 0))) (EListLit)) (EVar "tokens"))))
(DTypeSig true "scopesOf" (TyFun (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Positions"))) (TyApp (TyCon "Option") (TyCon "FileScopes"))))
(DFunDef false "scopesOf" () (EApp (EVar "map") (ELam ((PTuple (PVar "decls") PWild)) (EApp (EVar "buildScopes") (EVar "decls")))))
(DTypeSig true "hoverSchemeAt" (TyFun (TyApp (TyCon "Option") (TyCon "FileScopes")) (TyFun (TyCon "HoverEnv") (TyFun (TyCon "WrittenName") (TyApp (TyCon "Option") (TyCon "HoverHit"))))))
(DFunDef false "hoverSchemeAt" ((PVar "scopes") (PVar "env") (PVar "name")) (EMatch (EFieldAccess (EVar "name") "wnQualified") (arm PWild ((GBool (EBinOp "||" (EBinOp "==" (EFieldAccess (EVar "name") "wnSort") (EVar "SortField")) (EBinOp "==" (EFieldAccess (EVar "name") "wnSort") (EVar "SortType"))))) (EVar "None")) (arm PWild ((GBool (EApp (EVar "isUpperName") (EFieldAccess (EVar "name") "wnText")))) (EIf (EBinOp "==" (EFieldAccess (EVar "name") "wnSort") (EVar "SortConstructor")) (EBinOp "|>" (EBinOp "|>" (EFieldAccess (EApp (EFieldAccess (EVar "env") "heNames") (ELit LUnit)) "snCtors") (EApp (EVar "lookup") (EApp (EApp (EVar "optionOr") (EFieldAccess (EVar "name") "wnText")) (EFieldAccess (EVar "name") "wnQualified")))) (EApp (EVar "map") (EVar "EnvHit"))) (EVar "None"))) (arm (PCon "Some" (PVar "qualified")) () (EApp (EApp (EVar "globalScheme") (EVar "qualified")) (EVar "env"))) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "flatMap") (EApp (EVar "localBinderAt") (EVar "name"))) (EVar "scopes")) (arm (PCon "Some" (PVar "binder")) () (EApp (EApp (EVar "map") (EVar "LocalHit")) (EApp (EApp (EVar "binderScheme") (EVar "binder")) (EFieldAccess (EVar "env") "heLocals")))) (arm (PCon "None") () (EApp (EApp (EVar "globalScheme") (EFieldAccess (EVar "name") "wnText")) (EVar "env")))))))
(DTypeSig false "globalScheme" (TyFun (TyCon "String") (TyFun (TyCon "HoverEnv") (TyApp (TyCon "Option") (TyCon "HoverHit")))))
(DFunDef false "globalScheme" ((PVar "name") (PVar "env")) (EMatch (EApp (EApp (EVar "lookup") (EVar "name")) (EBinOp "++" (EFieldAccess (EVar "env") "heSchemes") (EFieldAccess (EVar "env") "hePrelude"))) (arm (PCon "Some" (PVar "p")) () (EApp (EVar "Some") (EApp (EVar "EnvHit") (EVar "p")))) (arm (PCon "None") () (EApp (EApp (EVar "map") (EVar "SeedHit")) (EApp (EApp (EVar "lookup") (EVar "name")) (EFieldAccess (EVar "env") "heSeed"))))))
(DTypeSig false "localBinderAt" (TyFun (TyCon "WrittenName") (TyFun (TyCon "FileScopes") (TyApp (TyCon "Option") (TyCon "Binder")))))
(DFunDef false "localBinderAt" ((PVar "name") (PVar "scopes")) (EMatch (EApp (EApp (EVar "binderOf") (EVar "scopes")) (EFieldAccess (EVar "name") "wnLoc")) (arm (PCon "Some" (PVar "binder")) () (EIf (EBinOp "&&" (EApp (EVar "isLocalBinder") (EVar "binder")) (EBinOp "==" (EFieldAccess (EVar "binder") "binderName") (EFieldAccess (EVar "name") "wnText"))) (EApp (EVar "Some") (EVar "binder")) (EVar "None"))) (arm (PCon "None") () (EIf (EFieldAccess (EVar "name") "wnHead") (EApp (EApp (EVar "clauseBinder") (EVar "name")) (EVar "scopes")) (EVar "None")))))
(DTypeSig false "clauseBinder" (TyFun (TyCon "WrittenName") (TyFun (TyCon "FileScopes") (TyApp (TyCon "Option") (TyCon "Binder")))))
(DFunDef false "clauseBinder" ((PVar "name") (PVar "scopes")) (EBlock (DoLet false false (PCon "Loc" PWild (PVar "line") (PVar "col") PWild PWild) (EFieldAccess (EVar "name") "wnLoc")) (DoLet false true (PVar "above") (ELam ((PVar "b")) (EMatch (EFieldAccess (EVar "b") "binderSpan") (arm (PCon "Loc" PWild (PVar "l") (PVar "c") PWild PWild) () (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "b") "binderKind") (EVar "BWhere")) (EBinOp "==" (EVar "c") (EVar "col"))) (EBinOp "<" (EVar "l") (EVar "line"))))))) (DoExpr (EApp (EApp (EVar "maximumBy") (ELam ((PVar "a") (PVar "b")) (EApp (EApp (EVar "compare") (EApp (EVar "locLine") (EFieldAccess (EVar "a") "binderSpan"))) (EApp (EVar "locLine") (EFieldAccess (EVar "b") "binderSpan"))))) (EApp (EApp (EVar "filter") (EVar "above")) (EApp (EApp (EVar "bindersNamed") (EVar "scopes")) (EFieldAccess (EVar "name") "wnText")))))))
(DTypeSig true "binderScheme" (TyFun (TyCon "Binder") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "PubScheme") (TyApp (TyCon "Option") (TyCon "Loc")))) (TyApp (TyCon "Option") (TyCon "PubScheme")))))
(DFunDef false "binderScheme" ((PVar "binder") (PVar "locals")) (EApp (EApp (EVar "findMap") (ELam ((PTuple (PVar "name") (PVar "scheme") (PVar "loc"))) (EMatch (EVar "loc") (arm (PCon "Some" (PVar "at")) ((GBool (EBinOp "&&" (EBinOp "==" (EVar "name") (EFieldAccess (EVar "binder") "binderName")) (EApp (EApp (EVar "sameStart") (EVar "at")) (EFieldAccess (EVar "binder") "binderSpan"))))) (EApp (EVar "Some") (EVar "scheme"))) (arm PWild () (EVar "None"))))) (EVar "locals")))
(DTypeSig false "sameStart" (TyFun (TyCon "Loc") (TyFun (TyCon "Loc") (TyCon "Bool"))))
(DFunDef false "sameStart" ((PCon "Loc" PWild (PVar "l1") (PVar "c1") PWild PWild) (PCon "Loc" PWild (PVar "l2") (PVar "c2") PWild PWild)) (EBinOp "&&" (EBinOp "==" (EVar "l1") (EVar "l2")) (EBinOp "==" (EVar "c1") (EVar "c2"))))
(DTypeSig true "ppHoverScheme" (TyFun (TyCon "TypeScope") (TyFun (TyCon "HoverHit") (TyCon "String"))))
(DFunDef false "ppHoverScheme" ((PVar "scope") (PCon "EnvHit" (PVar "p"))) (EApp (EVar "ppPubScheme") (EApp (EApp (EVar "pubSchemeIn") (EVar "scope")) (EVar "p"))))
(DFunDef false "ppHoverScheme" ((PVar "scope") (PCon "LocalHit" (PVar "p"))) (EApp (EVar "ppPubScheme") (EApp (EApp (EVar "pubSchemeIn") (EVar "scope")) (EVar "p"))))
(DFunDef false "ppHoverScheme" ((PVar "scope") (PCon "SeedHit" (PVar "p"))) (EApp (EVar "ppPubScheme") (EApp (EApp (EVar "pubSchemeIn") (EVar "scope")) (EVar "p"))))
(DTypeSig true "recordTypeOf" (TyFun (TyApp (TyCon "Option") (TyCon "FileScopes")) (TyFun (TyCon "HoverEnv") (TyFun (TyCon "Tok") (TyApp (TyCon "Option") (TyCon "RecordType"))))))
(DFunDef false "recordTypeOf" ((PVar "scopes") (PVar "env") (PVar "tok")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "head") (EApp (EVar "writtenNames") (EListLit (ETuple (EVar "tok") (EVar "PlaceValue")))))) (ELam ((PVar "name")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "hoverSchemeAt") (EVar "scopes")) (EVar "env")) (EVar "name"))) (ELam ((PVar "hit")) (EApp (EVar "recordOf") (EVar "hit")))))))
(DTypeSig true "recordOf" (TyFun (TyCon "HoverHit") (TyApp (TyCon "Option") (TyCon "RecordType"))))
(DFunDef false "recordOf" ((POr (PCon "EnvHit" (PVar "p")) (PCon "LocalHit" (PVar "p")) (PCon "SeedHit" (PVar "p")))) (EBlock (DoLet false false (PCon "Forall" PWild PWild PWild PWild PWild (PVar "t")) (EFieldAccess (EVar "p") "psScheme")) (DoExpr (EMatch (EApp (EVar "headMonoNode") (EVar "t")) (arm (PCon "TCon" (PVar "name") (PCon "OriginModule" (PVar "declarer"))) () (EApp (EVar "Some") (EApp (EApp (EVar "DeclaredIn") (EVar "declarer")) (EVar "name")))) (arm (PCon "TCon" (PVar "name") PWild) () (EApp (EVar "Some") (EApp (EVar "Written") (EVar "name")))) (arm PWild () (EVar "None"))))))
(DTypeSig true "scopesOfSource" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "FileScopes"))))
(DFunDef false "scopesOfSource" ((PVar "text")) (EApp (EVar "scopesOf") (EApp (EVar "parseWithPositionsOpt") (EVar "text"))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("types" "tc_mono") ((mem "headMonoNode" false))))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "internalFrontWalk" false))))
(DUse false (UseGroup ("driver" "interface_files") ((mem "PreludeInputs" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "TyConOrigin" true) (mem "locLine" false) (mem "Decl" false) (mem "Loc" true))))
(DUse false (UseGroup ("frontend" "desugar") ((mem "desugarStamped" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "parseWithPositionsOpt" false) (mem "Positions" false))))
(DUse false (UseGroup ("frontend" "resolve") ((mem "fileDriveName" false) (mem "resolveFile" false))))
(DUse false (UseGroup ("list") ((mem "head" false) (mem "maximumBy" false) (mem "findMap" false) (mem "reverse" false) (mem "lookup" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false))))
(DUse false (UseGroup ("tools" "lint_scope") ((mem "Binder" false) (mem "BinderKind" true) (mem "FileScopes" false) (mem "bindersNamed" false) (mem "binderOf" false) (mem "buildScopes" false) (mem "isLocalBinder" false))))
(DUse false (UseGroup ("tools" "lsp_names") ((mem "RecordType" true))))
(DUse false (UseGroup ("tools" "name_places") ((mem "NamePlace" true) (mem "isUpperName" false))))
(DUse false (UseGroup ("tools" "source_tokens") ((mem "Tok" false))))
(DUse false (UseGroup ("types" "publish") ((mem "PubScheme" false) (mem "PartialAnalysis" false) (mem "ScopeNames" false) (mem "TcReport" false) (mem "ppPubScheme" false) (mem "pubSchemeIn" false))))
(DUse false (UseGroup ("types" "repr") ((mem "Mono" true) (mem "Scheme" true))))
(DUse false (UseGroup ("types" "target_profile") ((mem "selectedProfile" false))))
(DUse false (UseGroup ("types" "type_spelling") ((mem "TypeScope" false) (mem "scopeOfFile" false))))
(DUse false (UseGroup ("types" "typecheck") ((mem "driveInputsFor" false) (mem "checkOneReportK" false) (mem "entrySplit" false))))
(DTypeSig true "docEnv" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "HoverEnv")))))
(DFunDef false "docEnv" ((PVar "prelude") (PVar "docId") (PVar "userRaw")) (EBlock (DoLet false false (PVar "walk") (EApp (EApp (EApp (EVar "internalFrontWalk") (EListLit)) (EFieldAccess (EVar "prelude") "pnRuntimeSrc")) (EFieldAccess (EVar "prelude") "pnCoreSrc"))) (DoLet false false (PVar "resolved") (EApp (EApp (EApp (EVar "resolveFile") (EVar "walk")) (EApp (EVar "fileDriveName") (EVar "docId"))) (EApp (EApp (EApp (EVar "desugarStamped") (EVar "docId")) (ELit (LString ""))) (EVar "userRaw")))) (DoExpr (EApp (EApp (EVar "reportEnv") (EVar "docId")) (EApp (EApp (EApp (EVar "checkOneReportK") (EApp (EApp (EApp (EVar "driveInputsFor") (EUnOp "!" (EVar "selectedProfile"))) (EVar "False")) (EListLit))) (EVar "False")) (EVar "resolved"))))))
(DTypeSig true "reportEnv" (TyFun (TyCon "String") (TyFun (TyCon "TcReport") (TyCon "HoverEnv"))))
(DFunDef false "reportEnv" ((PVar "docId") (PVar "report")) (EBlock (DoLet false false (PTuple (PVar "preludeSchemes") (PVar "entry")) (EApp (EVar "entrySplit") (EVar "report"))) (DoLet false false (PVar "env") (EApp (EApp (EApp (EVar "hoverEnvOf") (EFieldAccess (EVar "entry") "schemes")) (EVar "preludeSchemes")) (EFieldAccess (EVar "report") "trPartial"))) (DoExpr (ERecordUpdate (EVar "env") ((fa "heTypeScope" (EApp (EApp (EVar "scopeOfFile") (EVar "docId")) (EFieldAccess (EVar "env") "heTypeScope"))))))))
(DData Public "HoverEnv" () ((variant "HoverEnv" (ConNamed (field "heSchemes" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "PubScheme")))) (field "hePrelude" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "PubScheme")))) (field "heLocals" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "PubScheme") (TyApp (TyCon "Option") (TyCon "Loc"))))) (field "heSeed" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "PubScheme")))) (field "heImported" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "heTypeScope" (TyCon "TypeScope")) (field "heNames" (TyFun (TyCon "Unit") (TyCon "ScopeNames")))))) ())
(DTypeSig true "hoverEnvOf" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "PubScheme"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "PubScheme"))) (TyFun (TyCon "PartialAnalysis") (TyCon "HoverEnv")))))
(DFunDef false "hoverEnvOf" ((PVar "schemes") (PVar "prelude") (PVar "pa")) (ERecordCreate "HoverEnv" ((fa "heSchemes" (EVar "schemes")) (fa "hePrelude" (EVar "prelude")) (fa "heLocals" (EFieldAccess (EVar "pa") "paLocals")) (fa "heSeed" (EFieldAccess (EVar "pa") "paSeed")) (fa "heImported" (EFieldAccess (EVar "pa") "paImported")) (fa "heTypeScope" (EFieldAccess (EVar "pa") "paTypeScope")) (fa "heNames" (EFieldAccess (EVar "pa") "paNames")))))
(DData Public "HoverHit" () ((variant "EnvHit" (ConPos (TyCon "PubScheme"))) (variant "LocalHit" (ConPos (TyCon "PubScheme"))) (variant "SeedHit" (ConPos (TyCon "PubScheme")))) ())
(DData Public "WrittenName" () ((variant "WrittenName" (ConNamed (field "wnText" (TyCon "String")) (field "wnLoc" (TyCon "Loc")) (field "wnQualified" (TyApp (TyCon "Option") (TyCon "String"))) (field "wnHead" (TyCon "Bool")) (field "wnSort" (TyCon "NameSort"))))) ())
(DData Public "NameSort" () ((variant "SortValue" (ConPos)) (variant "SortConstructor" (ConPos)) (variant "SortType" (ConPos)) (variant "SortField" (ConPos)) (variant "SortQualifier" (ConPos))) ())
(DImpl true "Eq" ((TyCon "NameSort")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "SortValue") (PCon "SortValue")) () (EVar "True")) (arm (PTuple (PCon "SortConstructor") (PCon "SortConstructor")) () (EVar "True")) (arm (PTuple (PCon "SortType") (PCon "SortType")) () (EVar "True")) (arm (PTuple (PCon "SortField") (PCon "SortField")) () (EVar "True")) (arm (PTuple (PCon "SortQualifier") (PCon "SortQualifier")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DTypeSig false "nameSort" (TyFun (TyCon "Tok") (TyFun (TyCon "NamePlace") (TyCon "NameSort"))))
(DFunDef false "nameSort" ((PVar "tok") (PVar "place")) (EBlock (DoLet false false (PVar "upper") (EApp (EVar "isUpperName") (EFieldAccess (EVar "tok") "tkText"))) (DoExpr (EMatch (EVar "place") (arm PWild ((GBool (EFieldAccess (EVar "tok") "tkQualifier"))) (EVar "SortQualifier")) (arm (POr (PCon "PlaceType") (PCon "PlaceTypeHead")) () (EVar "SortType")) (arm (PCon "PlaceField") () (EVar "SortField")) (arm (PCon "PlaceImport") ((GBool (EVar "upper"))) (EVar "SortType")) (arm PWild ((GBool (EVar "upper"))) (EVar "SortConstructor")) (arm PWild () (EVar "SortValue"))))))
(DTypeSig true "writtenNameAt" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Tok") (TyCon "NamePlace"))) (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyApp (TyCon "Option") (TyCon "WrittenName")))))
(DFunDef false "writtenNameAt" ((PVar "tokens")) (EApp (EVar "nameCovering") (EApp (EVar "writtenNames") (EVar "tokens"))))
(DTypeSig false "nameCovering" (TyFun (TyApp (TyCon "List") (TyCon "WrittenName")) (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyApp (TyCon "Option") (TyCon "WrittenName")))))
(DFunDef false "nameCovering" ((PVar "names") (PTuple (PVar "line") (PVar "col"))) (EApp (EApp (EVar "findMap") (ELam ((PVar "name")) (EMatch (EFieldAccess (EVar "name") "wnLoc") (arm (PCon "Loc" PWild (PVar "l") (PVar "c") PWild (PVar "ec")) ((GBool (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "l") (EBinOp "+" (EVar "line") (ELit (LInt 1)))) (EBinOp "<=" (EVar "c") (EVar "col"))) (EBinOp "<=" (EVar "col") (EVar "ec"))))) (EApp (EVar "Some") (EVar "name"))) (arm PWild () (EVar "None"))))) (EVar "names")))
(DTypeSig false "writtenNames" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Tok") (TyCon "NamePlace"))) (TyApp (TyCon "List") (TyCon "WrittenName"))))
(DFunDef false "writtenNames" ((PVar "tokens")) (ELetGroup ((lgb "go" (clause (PWild PWild (PVar "names") (PList)) (EApp (EVar "reverse") (EVar "names"))) (clause ((PVar "before") (PVar "above") (PVar "names") (PCons (PTuple (PVar "tok") (PVar "place")) (PVar "rest"))) (EBlock (DoLet false false (PVar "line") (EApp (EVar "locLine") (EFieldAccess (EVar "tok") "tkLoc"))) (DoLet false false (PVar "qualifier") (EIf (EBinOp "&&" (EFieldAccess (EVar "tok") "tkAfterDot") (EApp (EVar "not") (EFieldAccess (EVar "tok") "tkPath"))) (EVar "before") (EVar "None"))) (DoLet false false (PVar "name") (ERecordCreate "WrittenName" ((fa "wnText" (EFieldAccess (EVar "tok") "tkText")) (fa "wnLoc" (EFieldAccess (EVar "tok") "tkLoc")) (fa "wnQualified" (EApp (EApp (EMethodRef "map") (ELam ((PVar "q")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "q"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EFieldAccess (EVar "tok") "tkText"))) (ELit (LString ""))))) (EVar "qualifier"))) (fa "wnHead" (EBinOp "&&" (EBinOp "<" (EVar "above") (EVar "line")) (EApp (EVar "not") (EFieldAccess (EVar "tok") "tkInBrace")))) (fa "wnSort" (EIf (EBinOp "&&" (EBinOp "&&" (EFieldAccess (EVar "tok") "tkAfterDot") (EApp (EVar "not") (EFieldAccess (EVar "tok") "tkPath"))) (EApp (EVar "isNone") (EVar "qualifier"))) (EVar "SortField") (EApp (EApp (EVar "nameSort") (EVar "tok")) (EVar "place"))))))) (DoLet false false (PVar "next") (EIf (EFieldAccess (EVar "tok") "tkQualifier") (EApp (EVar "Some") (EFieldAccess (EVar "tok") "tkText")) (EVar "None"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "go") (EVar "next")) (EVar "line")) (EBinOp "::" (EVar "name") (EVar "names"))) (EVar "rest"))))))) (EApp (EApp (EApp (EApp (EVar "go") (EVar "None")) (ELit (LInt 0))) (EListLit)) (EVar "tokens"))))
(DTypeSig true "scopesOf" (TyFun (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Positions"))) (TyApp (TyCon "Option") (TyCon "FileScopes"))))
(DFunDef false "scopesOf" () (EApp (EMethodRef "map") (ELam ((PTuple (PVar "decls") PWild)) (EApp (EVar "buildScopes") (EVar "decls")))))
(DTypeSig true "hoverSchemeAt" (TyFun (TyApp (TyCon "Option") (TyCon "FileScopes")) (TyFun (TyCon "HoverEnv") (TyFun (TyCon "WrittenName") (TyApp (TyCon "Option") (TyCon "HoverHit"))))))
(DFunDef false "hoverSchemeAt" ((PVar "scopes") (PVar "env") (PVar "name")) (EMatch (EFieldAccess (EVar "name") "wnQualified") (arm PWild ((GBool (EBinOp "||" (EBinOp "==" (EFieldAccess (EVar "name") "wnSort") (EVar "SortField")) (EBinOp "==" (EFieldAccess (EVar "name") "wnSort") (EVar "SortType"))))) (EVar "None")) (arm PWild ((GBool (EApp (EVar "isUpperName") (EFieldAccess (EVar "name") "wnText")))) (EIf (EBinOp "==" (EFieldAccess (EVar "name") "wnSort") (EVar "SortConstructor")) (EBinOp "|>" (EBinOp "|>" (EFieldAccess (EApp (EFieldAccess (EVar "env") "heNames") (ELit LUnit)) "snCtors") (EApp (EVar "lookup") (EApp (EApp (EVar "optionOr") (EFieldAccess (EVar "name") "wnText")) (EFieldAccess (EVar "name") "wnQualified")))) (EApp (EMethodRef "map") (EVar "EnvHit"))) (EVar "None"))) (arm (PCon "Some" (PVar "qualified")) () (EApp (EApp (EVar "globalScheme") (EVar "qualified")) (EVar "env"))) (arm (PCon "None") () (EMatch (EApp (EApp (EDictApp "flatMap") (EApp (EVar "localBinderAt") (EVar "name"))) (EVar "scopes")) (arm (PCon "Some" (PVar "binder")) () (EApp (EApp (EMethodRef "map") (EVar "LocalHit")) (EApp (EApp (EVar "binderScheme") (EVar "binder")) (EFieldAccess (EVar "env") "heLocals")))) (arm (PCon "None") () (EApp (EApp (EVar "globalScheme") (EFieldAccess (EVar "name") "wnText")) (EVar "env")))))))
(DTypeSig false "globalScheme" (TyFun (TyCon "String") (TyFun (TyCon "HoverEnv") (TyApp (TyCon "Option") (TyCon "HoverHit")))))
(DFunDef false "globalScheme" ((PVar "name") (PVar "env")) (EMatch (EApp (EApp (EVar "lookup") (EVar "name")) (EBinOp "++" (EFieldAccess (EVar "env") "heSchemes") (EFieldAccess (EVar "env") "hePrelude"))) (arm (PCon "Some" (PVar "p")) () (EApp (EVar "Some") (EApp (EVar "EnvHit") (EVar "p")))) (arm (PCon "None") () (EApp (EApp (EMethodRef "map") (EVar "SeedHit")) (EApp (EApp (EVar "lookup") (EVar "name")) (EFieldAccess (EVar "env") "heSeed"))))))
(DTypeSig false "localBinderAt" (TyFun (TyCon "WrittenName") (TyFun (TyCon "FileScopes") (TyApp (TyCon "Option") (TyCon "Binder")))))
(DFunDef false "localBinderAt" ((PVar "name") (PVar "scopes")) (EMatch (EApp (EApp (EVar "binderOf") (EVar "scopes")) (EFieldAccess (EVar "name") "wnLoc")) (arm (PCon "Some" (PVar "binder")) () (EIf (EBinOp "&&" (EApp (EVar "isLocalBinder") (EVar "binder")) (EBinOp "==" (EFieldAccess (EVar "binder") "binderName") (EFieldAccess (EVar "name") "wnText"))) (EApp (EVar "Some") (EVar "binder")) (EVar "None"))) (arm (PCon "None") () (EIf (EFieldAccess (EVar "name") "wnHead") (EApp (EApp (EVar "clauseBinder") (EVar "name")) (EVar "scopes")) (EVar "None")))))
(DTypeSig false "clauseBinder" (TyFun (TyCon "WrittenName") (TyFun (TyCon "FileScopes") (TyApp (TyCon "Option") (TyCon "Binder")))))
(DFunDef false "clauseBinder" ((PVar "name") (PVar "scopes")) (EBlock (DoLet false false (PCon "Loc" PWild (PVar "line") (PVar "col") PWild PWild) (EFieldAccess (EVar "name") "wnLoc")) (DoLet false true (PVar "above") (ELam ((PVar "b")) (EMatch (EFieldAccess (EVar "b") "binderSpan") (arm (PCon "Loc" PWild (PVar "l") (PVar "c") PWild PWild) () (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "b") "binderKind") (EVar "BWhere")) (EBinOp "==" (EVar "c") (EVar "col"))) (EBinOp "<" (EVar "l") (EVar "line"))))))) (DoExpr (EApp (EApp (EVar "maximumBy") (ELam ((PVar "a") (PVar "b")) (EApp (EApp (EMethodRef "compare") (EApp (EVar "locLine") (EFieldAccess (EVar "a") "binderSpan"))) (EApp (EVar "locLine") (EFieldAccess (EVar "b") "binderSpan"))))) (EApp (EApp (EMethodRef "filter") (EVar "above")) (EApp (EApp (EVar "bindersNamed") (EVar "scopes")) (EFieldAccess (EVar "name") "wnText")))))))
(DTypeSig true "binderScheme" (TyFun (TyCon "Binder") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "PubScheme") (TyApp (TyCon "Option") (TyCon "Loc")))) (TyApp (TyCon "Option") (TyCon "PubScheme")))))
(DFunDef false "binderScheme" ((PVar "binder") (PVar "locals")) (EApp (EApp (EVar "findMap") (ELam ((PTuple (PVar "name") (PVar "scheme") (PVar "loc"))) (EMatch (EVar "loc") (arm (PCon "Some" (PVar "at")) ((GBool (EBinOp "&&" (EBinOp "==" (EVar "name") (EFieldAccess (EVar "binder") "binderName")) (EApp (EApp (EVar "sameStart") (EVar "at")) (EFieldAccess (EVar "binder") "binderSpan"))))) (EApp (EVar "Some") (EVar "scheme"))) (arm PWild () (EVar "None"))))) (EVar "locals")))
(DTypeSig false "sameStart" (TyFun (TyCon "Loc") (TyFun (TyCon "Loc") (TyCon "Bool"))))
(DFunDef false "sameStart" ((PCon "Loc" PWild (PVar "l1") (PVar "c1") PWild PWild) (PCon "Loc" PWild (PVar "l2") (PVar "c2") PWild PWild)) (EBinOp "&&" (EBinOp "==" (EVar "l1") (EVar "l2")) (EBinOp "==" (EVar "c1") (EVar "c2"))))
(DTypeSig true "ppHoverScheme" (TyFun (TyCon "TypeScope") (TyFun (TyCon "HoverHit") (TyCon "String"))))
(DFunDef false "ppHoverScheme" ((PVar "scope") (PCon "EnvHit" (PVar "p"))) (EApp (EVar "ppPubScheme") (EApp (EApp (EVar "pubSchemeIn") (EVar "scope")) (EVar "p"))))
(DFunDef false "ppHoverScheme" ((PVar "scope") (PCon "LocalHit" (PVar "p"))) (EApp (EVar "ppPubScheme") (EApp (EApp (EVar "pubSchemeIn") (EVar "scope")) (EVar "p"))))
(DFunDef false "ppHoverScheme" ((PVar "scope") (PCon "SeedHit" (PVar "p"))) (EApp (EVar "ppPubScheme") (EApp (EApp (EVar "pubSchemeIn") (EVar "scope")) (EVar "p"))))
(DTypeSig true "recordTypeOf" (TyFun (TyApp (TyCon "Option") (TyCon "FileScopes")) (TyFun (TyCon "HoverEnv") (TyFun (TyCon "Tok") (TyApp (TyCon "Option") (TyCon "RecordType"))))))
(DFunDef false "recordTypeOf" ((PVar "scopes") (PVar "env") (PVar "tok")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "head") (EApp (EVar "writtenNames") (EListLit (ETuple (EVar "tok") (EVar "PlaceValue")))))) (ELam ((PVar "name")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "hoverSchemeAt") (EVar "scopes")) (EVar "env")) (EVar "name"))) (ELam ((PVar "hit")) (EApp (EVar "recordOf") (EVar "hit")))))))
(DTypeSig true "recordOf" (TyFun (TyCon "HoverHit") (TyApp (TyCon "Option") (TyCon "RecordType"))))
(DFunDef false "recordOf" ((POr (PCon "EnvHit" (PVar "p")) (PCon "LocalHit" (PVar "p")) (PCon "SeedHit" (PVar "p")))) (EBlock (DoLet false false (PCon "Forall" PWild PWild PWild PWild PWild (PVar "t")) (EFieldAccess (EVar "p") "psScheme")) (DoExpr (EMatch (EApp (EVar "headMonoNode") (EVar "t")) (arm (PCon "TCon" (PVar "name") (PCon "OriginModule" (PVar "declarer"))) () (EApp (EVar "Some") (EApp (EApp (EVar "DeclaredIn") (EVar "declarer")) (EVar "name")))) (arm (PCon "TCon" (PVar "name") PWild) () (EApp (EVar "Some") (EApp (EVar "Written") (EVar "name")))) (arm PWild () (EVar "None"))))))
(DTypeSig true "scopesOfSource" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "FileScopes"))))
(DFunDef false "scopesOfSource" ((PVar "text")) (EApp (EVar "scopesOf") (EApp (EVar "parseWithPositionsOpt") (EVar "text"))))
