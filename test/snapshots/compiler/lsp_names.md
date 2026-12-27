# META
source_lines=468
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/lsp_names.mdk — what the name under an editor's cursor is, and where it
-- is declared and used, from the symbol index (`tools/agent_symbols.mdk`) over the
-- project's files with the open documents' texts in place of theirs.
--
-- The index is the one `medaka mcp` answers from, so an editor and an agent are told the
-- same of one name.  A document that does not parse is indexed without the declarations
-- that do not (`tools/source_repair.mdk`): the others keep their answers during an edit.

import frontend.ast.{Loc(..), locLine}
import list.{
  dropEnd, findMap, groupBy, head, reverse, uniqueOn, last, takeWhile, unique
}
import string.{contains, join, split, startsWith, stripPrefix, trim, trimLeft}
import string as S
import support.char.{isIdentChar}
import tools.agent_rename.{nameOf}
import tools.agent_symbols.{
  Answer(..), Detail(..), detailsOf, References(..), Session, Site(..),
  Snapshot, Source(..), Symbol(..), SymbolKind(..), Target(..), allSymbols,
  definitionSite, codeTokens, fieldsBeside, isField, lineAt, moduleSource,
  ordered, pathInSnapshot, projectSources, punnedFields, recordRead, references,
  siteOrder, snapshotOver, sourceText, targetAt, tokenAt, typesNamed, withTwin
}
import tools.file_names.{FileName(..), fileNameAt}
import tools.source_tokens.{Tok(..)}

-- A document of a project and the texts an editor has open.  [prBuffers] and [prFile]
-- name a file by its real path; [prText] is the document as it is, which may not parse,
-- where [prBuffers] holds what of it does.
public export data ProjectDocument = {
  prStdlib : String,
  prRoot : String,
  prFile : String,
  prText : String,
  prBuffers : List (String, String),
}

-- What is under the cursor of [asDocument]: the identifier [asToken] of the file the
-- snapshot names [asPath].  [asReads] are the uses of a field in that file that the
-- index cannot decide, each with the type of the value it is read from, when known.
export data Asked = {
  asSnapshot : Snapshot,
  asPath : String,
  asText : String,
  asToken : Tok,
  asReads : List (Loc, RecordType),
}

{- | The identifier at a zero-based line and UTF-16 column of a document, its end
   included. -}
export
askedAt : Session -> ProjectDocument -> Int -> Int -> <IO> Option Asked
askedAt session document line col = do
  token <- tokenAt document.prText (codeTokens document.prText) line col
  let snapshot = snapshotOfDocument session document
  path <- pathInSnapshot snapshot document.prFile
  Some Asked {
    asSnapshot = snapshot,
    asPath = path,
    asText = document.prText,
    asToken = token,
    asReads = [],
  }

{- | Where the name under the cursor is written. -}
export
askedLoc : Asked -> Loc
askedLoc asked = asked.asToken.tkLoc

{- | The uses, in the document, of the field under the cursor that the index has several
   records for, each with what it is read from, whose type says which: the value of a
   name, or no name but another expression. -}
export
undecidedReads : Asked -> List (Loc, Option Tok)
undecidedReads asked =
  let Asked { asSnapshot = snapshot, asPath = path, asToken = token, ... } =
    asked
  let fields tok = match targetAt snapshot path [] tok
    OneOf _ targets => any isField targets
    _ => False
  let read tok =
    if not (fields tok) then
      None
    else match recordRead snapshot path tok
      Some value if not value.tkAfterDot => Some (tok.tkLoc, Some value)
      _ if tok.tkAfterDot || tok.tkBraced => Some (tok.tkLoc, None)
      _ => None
  match targetAt snapshot path [] token
    Names (OfSymbol _) | OneOf _ _ =>
      codeTokens asked.asText
        |> filter (t => t.tkText == token.tkText)
        |> filterMap read
    _ => []

{- | [asked] with the types of the values `undecidedReads` gave. -}
export
withReads : List (Loc, RecordType) -> Asked -> Asked
withReads reads asked = { asked | asReads = reads }

{- | The project of [document] as the editor has it. -}
export
snapshotOfDocument : Session -> ProjectDocument -> <IO> Snapshot
snapshotOfDocument session document =
  snapshotOver session document.prStdlib document.prRoot document.prBuffers

{- | The project of [document], and the path it knows the document by. -}
export
documentIn : Session -> ProjectDocument -> <IO> Option (Snapshot, String)
documentIn session document =
  let snapshot = snapshotOfDocument session document
  map (path => (snapshot, path)) (pathInSnapshot snapshot document.prFile)

-- A record's type: the type or constructor of this name as the document writes it, its
-- qualifier included, or the type of this name that the module declares.
public export data RecordType = Written String | DeclaredIn String String

{- | The fields of the record type [name]. -}
export
recordFields : Session -> ProjectDocument -> RecordType -> <IO> List String
recordFields session document name =
  let snapshot = snapshotOfDocument session document
  match pathInSnapshot snapshot document.prFile
    None => []
    Some path =>
      fieldsNamedBy snapshot path name |> map (s => s.syName) |> unique

fieldsNamedBy : Snapshot -> String -> RecordType -> List Symbol
fieldsNamedBy snapshot path record =
  let named = match record
    Written name => typesAsWritten snapshot path name
    DeclaredIn declarer name =>
      let declared s = s.syKind == KindType && s.syModule == declarer
      match filter declared (typesNamed snapshot path name)
        -- a file of no project is a module of another name to the checker
        [] => typesAsWritten snapshot path name
        types => types
  flatMap (fieldsBeside snapshot) named

-- When types of one name are in reach, a bare name is the file's own.
typesAsWritten : Snapshot -> String -> String -> List Symbol
typesAsWritten snapshot path name =
  let owners = typesNamed snapshot path name
  let isOwn s = match s.sySite
    Site at _ => at == path
  match filter isOwn owners
    [] => owners
    own => if contains "." name then filter (not << isOwn) owners else own

{- | What an import of the module [spelling] can list. -}
export
moduleMembers : Session ->
  ProjectDocument ->
  String ->
  <IO> List (String, SymbolKind)
moduleMembers session document spelling =
  let snapshot = snapshotOfDocument session document
  optionOr [] (do
    path <- pathInSnapshot snapshot document.prFile
    source <- moduleSource snapshot path spelling
    Some
      (allSymbols snapshot
        |> filter (s =>
          s.syModule == source.scModule
            && s.syPublic
            && s.syKind /= KindField
            && s.syKind /= KindConstructor)
        |> map (s => (s.syName, s.syKind))))

data Meaning =
  | Declares (List Target)
  -- a name of this file alone
  | OfFile FileName
  | OfModule Source
  | NoMeaning

meaningOf : Asked -> Meaning
meaningOf asked =
  let Asked { asSnapshot = snapshot, asPath = path, asToken = token, ... } =
    asked
  match targetAt snapshot path [] token
    Names target => Declares (withTwin snapshot target)
    OneOf _ targets =>
      Declares (ofRecord snapshot path (readAt asked token.tkLoc) targets)
    _ => match fileNameAt asked.asText token
      Some name => OfFile name
      None => match importedModule asked
        Some source => OfModule source
        None => NoMeaning

readAt : Asked -> Loc -> Option RecordType
readAt asked loc =
  findMap
    ((at, record) => if at == loc then Some record else None)
    asked.asReads

-- Those of [targets] that are fields of the record type [record], or all when none is.
ofRecord : Snapshot -> String -> Option RecordType -> List Target -> List Target
ofRecord _ _ None targets = targets
ofRecord snapshot path (Some record) targets =
  match filter (isOfRecord snapshot path record) targets
    [] => targets
    own => own

-- Whether [target] is a field of the type [record], or the type is none that is known.
isOfRecord : Snapshot -> String -> RecordType -> Target -> Bool
isOfRecord snapshot path record target =
  let fields = map (s => s.syOrdinal) (fieldsNamedBy snapshot path record)
  isEmpty fields
    || (match target
      OfSymbol s => any (== s.syOrdinal) fields
      OfLocal _ _ => False)

-- The module whose path the token is in.
importedModule : Asked -> Option Source
importedModule asked =
  if asked.asToken.tkPath then
    codeTokens asked.asText
      |> filter (t =>
        t.tkPath && locLine t.tkLoc == locLine asked.asToken.tkLoc)
      |> moduleOfPath asked asked.asPath
      |> map snd
  else
    None

-- The module the path tokens [path] of an import of the file [file] name, with the last
-- token of its path: `a.b` is the module, or the name `b` of the module `a`.
moduleOfPath : Asked -> String -> List Tok -> Option (Tok, Source)
moduleOfPath asked file path =
  let spelled segments = do
    end <- last segments
    source <- moduleSource
      asked.asSnapshot
      file
      (join "." (map (t => t.tkText) segments))
    Some (end, source)
  orElse (spelled path) (spelled (dropEnd 1 path))

-- Where the project's imports name the module [source], at the end of its path.
importsOf : Asked -> Source -> List Site
importsOf asked source =
  let name = optionOr source.scModule (last (split "." source.scModule))
  flatMap
    (file =>
      if contains name file.scText then
        codeTokens file.scText
          |> filter (t => t.tkPath)
          |> groupBy (a b => locLine a.tkLoc == locLine b.tkLoc)
          |> filterMap (path => moduleOfPath asked file.scPath path)
          |> filter ((_, named) => named.scPath == source.scPath)
          |> map ((end, _) => Site file.scPath end.tkLoc)
      else
        [])
    (projectSources asked.asSnapshot)

{- | Where the name is declared: a function at its signature, or at its first clause
   without one, a method in its interface, a module at its first line.  A pun is where
   its variable is declared, so the answer there is the field it stands for. -}
export
definitionSites : Asked -> List Site
definitionSites asked = match meaningOf asked
  Declares targets =>
    let sites = ordered (filterMap (definitionSite asked.asSnapshot) targets)
    if map siteOrder sites
      == [
        siteOrder (Site asked.asPath asked.asToken.tkLoc),
      ] then match punnedFields asked.asSnapshot asked.asPath asked.asToken
      [] => sites
      fields => filterMap (definitionSite asked.asSnapshot << OfSymbol) fields
    else
      sites
  OfFile name => map (Site asked.asPath) name.fnBound
  OfModule source => [Site source.scPath (Loc "" 1 0 1 0)]
  NoMeaning => []

{- | The one binder the name under the cursor is a place of, in the snapshot it was asked
   of, or why there is none to rename: `None` where no name is. -}
export
renameTarget : Asked -> Result (Option String) (Snapshot, Target)
renameTarget asked =
  let Asked { asSnapshot = snapshot, asPath = path, asToken = token, ... } =
    asked
  let aliased target =
    Err
      (Some
        "it is the name an import gives `\{nameOf target}` here, which only this import says: change it by hand, or rename `\{nameOf target}` where that is written")
  let named target =
    if nameOf target == token.tkText then
      Ok (snapshot, target)
    else
      aliased target
  match targetAt snapshot path [] token
    Names target => named target
    OneOf why targets =>
      let read = ofRecord snapshot path (readAt asked token.tkLoc) targets
      match read
        [target] => named target
        _ => Err (Some why)
    Unbound _ => Err (Some "it has no declaration that is known")
    NoName => match fileNameAt asked.asText token
      Some _ =>
        Err
          (Some
            "it is a type variable or the qualifier of an import, which no declaration makes")
      None if token.tkPath =>
        Err
          (Some "it is a part of a module's name, which is the name of a file")
      None => Err None

{- | The source that declares the name under the cursor and the documentation above it,
   which [docsAbove] reads (`tools/doc.mdk`).  A name that may be several symbols has
   neither, and so has a local. -}
export
describedAt : (String -> List Int -> List String) ->
  Asked ->
  Option (String, String)
describedAt docsAbove asked =
  let targets = match meaningOf asked
    Declares ts => ts
    _ => []
  let site = map siteOrder << definitionSite asked.asSnapshot
  let symbol target = match target
    OfSymbol s => Some s
    OfLocal _ _ => None
  match uniqueOn site targets
    [only] => do
      s <- symbol only
      detail <- head (detailsOf docsAbove asked.asSnapshot [s])
      let text = match s.syKind
        KindField =>
          lineAt asked.asSnapshot detail.dtSite
            |> optionOr ""
            |> S.drop (columnOf detail.dtSite)
            |> fieldText
        KindValue if not (isSigned s.syName detail.dtSignature) => ""
        _ => dropModifiers detail.dtSignature
      if text == "" && detail.dtDoc == "" then
        None
      else
        Some (text, detail.dtDoc)
    _ => None

-- Whether the text that declares a value is its signature, and no clause.
isSigned : String -> String -> Bool
isSigned name text = match stripPrefix name (dropModifiers text)
  Some rest => isSome (stripPrefix ":" (trim rest))
  None => isSome (stripPrefix "extern" text)

columnOf : Site -> Int
columnOf (Site _ (Loc _ _ col _ _)) = col

-- `x : Int` of a line that goes on with other fields.
fieldText : String -> String
fieldText line = trim (go 0 (S.chars line) [])
  where
    go _ [] taken = S.fromChars (reverse taken)
    go depth (c :: rest) taken
      | depth == 0 && (c == ',' || c == '}') = S.fromChars (reverse taken)
      | c == '(' || c == '{' || c == '<' || c == '[' =
        go (depth + 1) rest (c :: taken)
      | c == ')' || c == '}' || c == '>' && not (isArrow taken) || c == ']' =
        go (depth - 1) rest (c :: taken)
      | otherwise = go depth rest (c :: taken)
    isArrow ('-' :: _) = True
    isArrow _ = False

dropModifiers : String -> String
dropModifiers text = match stripPrefix "public export" text
  Some rest => trim rest
  None => optionOr text (map trim (stripPrefix "export" text))

{- | Every use of the name in the project, an import of it included, with its
   declarations when [withDeclaration].  The uses of a field that may be another
   record's are among them, and those of its field too at a pun. -}
export
referenceSites : Bool -> Asked -> List Site
referenceSites withDeclaration asked = match meaningOf asked
  Declares targets =>
    let fields =
      punnedFields asked.asSnapshot asked.asPath asked.asToken |> map OfSymbol
    ordered (flatMap (sitesOf withDeclaration asked) (targets ++ fields))
  OfFile name =>
    let places =
      if withDeclaration then
        name.fnWritten
      else
        filter (loc => not (any (== loc) name.fnBound)) name.fnWritten
    map (Site asked.asPath) places
  OfModule source => importsOf asked source
  NoMeaning => []

{- | The uses and declarations of the name in its own file. -}
export
highlightSites : Asked -> List Site
highlightSites asked =
  filter ((Site path _) => path == asked.asPath) (referenceSites True asked)

sitesOf : Bool -> Asked -> Target -> List Site
sitesOf withDeclaration asked target =
  let snapshot = asked.asSnapshot
  let found = references snapshot withDeclaration target
  let imports = found.rfImports
  let isUse = match target
    OfLocal _ _ if not withDeclaration =>
      isClauseHead snapshot (definitionSite snapshot target) >> not
    _ => _ => True
  filter isUse found.rfSites
    ++ imports
    ++ filterMap (importAlias snapshot) imports
    ++ filter (mayRead asked target) found.rfPossible

-- Whether the place of a field's use may be of [target], by the type of the value there.
mayRead : Asked -> Target -> Site -> Bool
mayRead asked target (Site path loc) =
  path /= asked.asPath
    || option
      True
      (record => isOfRecord asked.asSnapshot path record target)
      (readAt asked loc)

-- Whether a place is the head of a later clause of the helper bound at the first: alone
-- in front on its line, in the same column.  A parameter, and a name bound by `<-` or
-- before `=>`, has no clauses: a line of its body may start with it in that column.
isClauseHead : Snapshot -> Option Site -> Site -> Bool
isClauseHead _ None _ = False
isClauseHead snapshot (Some (Site _ bound)) (Site path loc) =
  let col = columnOf (Site path loc)
  let row site = optionOr "" (lineAt snapshot site)
  let first = row (Site path bound)
  let (Loc _ _ _ _ end) = bound
  let after = trimLeft (S.drop end first)
  col == columnOf (Site path bound)
    && locLine loc > locLine bound
    && trim (S.take col (row (Site path loc))) == ""
    && elem (trim (S.take col first)) ["", "let", "where"]
    && not (startsWith "<-" after || startsWith "=>" after)

{- | The name an import gives the member under the cursor: `f` at `name` of
   `import m.{name as f}`. -}
export
importedAs : Asked -> Option String
importedAs asked = do
  site <- importAlias asked.asSnapshot (Site asked.asPath asked.asToken.tkLoc)
  let (Site _ (Loc _ _ start _ end)) = site
  row <- lineAt asked.asSnapshot site
  Some (S.take (end - start) (S.drop start row))

-- The `f` of `import m.{name as f}`, for the place of `name`.
importAlias : Snapshot -> Site -> Option Site
importAlias snapshot (Site path (Loc _ line _ _ end)) = do
  row <- lineAt snapshot (Site path (Loc "" line 0 line 0))
  rest <- stripPrefix " as " (S.drop end row)
  Some
    (Site
      path
      (Loc "" line (end + 4) line (end + 4 + S.length (takeName rest))))

takeName : String -> String
takeName = S.fromChars << takeWhile isIdentChar << S.chars

{- | The file the snapshot names the document by. -}
export
askedPath : Asked -> String
askedPath asked = asked.asPath

{- | The text the snapshot has of a file it names. -}
export
askedText : Asked -> String -> Option String
askedText asked = sourceText asked.asSnapshot
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" true) (mem "locLine" false))))
(DUse false (UseGroup ("list") ((mem "dropEnd" false) (mem "findMap" false) (mem "groupBy" false) (mem "head" false) (mem "reverse" false) (mem "uniqueOn" false) (mem "last" false) (mem "takeWhile" false) (mem "unique" false))))
(DUse false (UseGroup ("string") ((mem "contains" false) (mem "join" false) (mem "split" false) (mem "startsWith" false) (mem "stripPrefix" false) (mem "trim" false) (mem "trimLeft" false))))
(DUse false (UseAlias ("string") "S"))
(DUse false (UseGroup ("support" "char") ((mem "isIdentChar" false))))
(DUse false (UseGroup ("tools" "agent_rename") ((mem "nameOf" false))))
(DUse false (UseGroup ("tools" "agent_symbols") ((mem "Answer" true) (mem "Detail" true) (mem "detailsOf" false) (mem "References" true) (mem "Session" false) (mem "Site" true) (mem "Snapshot" false) (mem "Source" true) (mem "Symbol" true) (mem "SymbolKind" true) (mem "Target" true) (mem "allSymbols" false) (mem "definitionSite" false) (mem "codeTokens" false) (mem "fieldsBeside" false) (mem "isField" false) (mem "lineAt" false) (mem "moduleSource" false) (mem "ordered" false) (mem "pathInSnapshot" false) (mem "projectSources" false) (mem "punnedFields" false) (mem "recordRead" false) (mem "references" false) (mem "siteOrder" false) (mem "snapshotOver" false) (mem "sourceText" false) (mem "targetAt" false) (mem "tokenAt" false) (mem "typesNamed" false) (mem "withTwin" false))))
(DUse false (UseGroup ("tools" "file_names") ((mem "FileName" true) (mem "fileNameAt" false))))
(DUse false (UseGroup ("tools" "source_tokens") ((mem "Tok" true))))
(DData Public "ProjectDocument" () ((variant "ProjectDocument" (ConNamed (field "prStdlib" (TyCon "String")) (field "prRoot" (TyCon "String")) (field "prFile" (TyCon "String")) (field "prText" (TyCon "String")) (field "prBuffers" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))) ())
(DData Abstract "Asked" () ((variant "Asked" (ConNamed (field "asSnapshot" (TyCon "Snapshot")) (field "asPath" (TyCon "String")) (field "asText" (TyCon "String")) (field "asToken" (TyCon "Tok")) (field "asReads" (TyApp (TyCon "List") (TyTuple (TyCon "Loc") (TyCon "RecordType"))))))) ())
(DTypeSig true "askedAt" (TyFun (TyCon "Session") (TyFun (TyCon "ProjectDocument") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "Asked"))))))))
(DFunDef false "askedAt" ((PVar "session") (PVar "document") (PVar "line") (PVar "col")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "tokenAt") (EFieldAccess (EVar "document") "prText")) (EApp (EVar "codeTokens") (EFieldAccess (EVar "document") "prText"))) (EVar "line")) (EVar "col"))) (ELam ((PVar "token")) (ELet false (PVar "snapshot") (EApp (EApp (EVar "snapshotOfDocument") (EVar "session")) (EVar "document")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "pathInSnapshot") (EVar "snapshot")) (EFieldAccess (EVar "document") "prFile"))) (ELam ((PVar "path")) (EApp (EVar "Some") (ERecordCreate "Asked" ((fa "asSnapshot" (EVar "snapshot")) (fa "asPath" (EVar "path")) (fa "asText" (EFieldAccess (EVar "document") "prText")) (fa "asToken" (EVar "token")) (fa "asReads" (EListLit)))))))))))
(DTypeSig true "askedLoc" (TyFun (TyCon "Asked") (TyCon "Loc")))
(DFunDef false "askedLoc" ((PVar "asked")) (EFieldAccess (EFieldAccess (EVar "asked") "asToken") "tkLoc"))
(DTypeSig true "undecidedReads" (TyFun (TyCon "Asked") (TyApp (TyCon "List") (TyTuple (TyCon "Loc") (TyApp (TyCon "Option") (TyCon "Tok"))))))
(DFunDef false "undecidedReads" ((PVar "asked")) (EBlock (DoLet false false (PRec "Asked" ((rf "asSnapshot" (PVar "snapshot")) (rf "asPath" (PVar "path")) (rf "asToken" (PVar "token"))) true) (EVar "asked")) (DoLet false true (PVar "fields") (ELam ((PVar "tok")) (EMatch (EApp (EApp (EApp (EApp (EVar "targetAt") (EVar "snapshot")) (EVar "path")) (EListLit)) (EVar "tok")) (arm (PCon "OneOf" PWild (PVar "targets")) () (EApp (EApp (EVar "any") (EVar "isField")) (EVar "targets"))) (arm PWild () (EVar "False"))))) (DoLet false true (PVar "read") (ELam ((PVar "tok")) (EIf (EApp (EVar "not") (EApp (EVar "fields") (EVar "tok"))) (EVar "None") (EMatch (EApp (EApp (EApp (EVar "recordRead") (EVar "snapshot")) (EVar "path")) (EVar "tok")) (arm (PCon "Some" (PVar "value")) ((GBool (EApp (EVar "not") (EFieldAccess (EVar "value") "tkAfterDot")))) (EApp (EVar "Some") (ETuple (EFieldAccess (EVar "tok") "tkLoc") (EApp (EVar "Some") (EVar "value"))))) (arm PWild ((GBool (EBinOp "||" (EFieldAccess (EVar "tok") "tkAfterDot") (EFieldAccess (EVar "tok") "tkBraced")))) (EApp (EVar "Some") (ETuple (EFieldAccess (EVar "tok") "tkLoc") (EVar "None")))) (arm PWild () (EVar "None")))))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "targetAt") (EVar "snapshot")) (EVar "path")) (EListLit)) (EVar "token")) (arm (POr (PCon "Names" (PCon "OfSymbol" PWild)) (PCon "OneOf" PWild PWild)) () (EBinOp "|>" (EBinOp "|>" (EApp (EVar "codeTokens") (EFieldAccess (EVar "asked") "asText")) (EApp (EVar "filter") (ELam ((PVar "t")) (EBinOp "==" (EFieldAccess (EVar "t") "tkText") (EFieldAccess (EVar "token") "tkText"))))) (EApp (EVar "filterMap") (EVar "read")))) (arm PWild () (EListLit))))))
(DTypeSig true "withReads" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Loc") (TyCon "RecordType"))) (TyFun (TyCon "Asked") (TyCon "Asked"))))
(DFunDef false "withReads" ((PVar "reads") (PVar "asked")) (ERecordUpdate (EVar "asked") ((fa "asReads" (EVar "reads")))))
(DTypeSig true "snapshotOfDocument" (TyFun (TyCon "Session") (TyFun (TyCon "ProjectDocument") (TyEffect ("IO") None (TyCon "Snapshot")))))
(DFunDef false "snapshotOfDocument" ((PVar "session") (PVar "document")) (EApp (EApp (EApp (EApp (EVar "snapshotOver") (EVar "session")) (EFieldAccess (EVar "document") "prStdlib")) (EFieldAccess (EVar "document") "prRoot")) (EFieldAccess (EVar "document") "prBuffers")))
(DTypeSig true "documentIn" (TyFun (TyCon "Session") (TyFun (TyCon "ProjectDocument") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyCon "Snapshot") (TyCon "String")))))))
(DFunDef false "documentIn" ((PVar "session") (PVar "document")) (EBlock (DoLet false false (PVar "snapshot") (EApp (EApp (EVar "snapshotOfDocument") (EVar "session")) (EVar "document"))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PVar "path")) (ETuple (EVar "snapshot") (EVar "path")))) (EApp (EApp (EVar "pathInSnapshot") (EVar "snapshot")) (EFieldAccess (EVar "document") "prFile"))))))
(DData Public "RecordType" () ((variant "Written" (ConPos (TyCon "String"))) (variant "DeclaredIn" (ConPos (TyCon "String") (TyCon "String")))) ())
(DTypeSig true "recordFields" (TyFun (TyCon "Session") (TyFun (TyCon "ProjectDocument") (TyFun (TyCon "RecordType") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "recordFields" ((PVar "session") (PVar "document") (PVar "name")) (EBlock (DoLet false false (PVar "snapshot") (EApp (EApp (EVar "snapshotOfDocument") (EVar "session")) (EVar "document"))) (DoExpr (EMatch (EApp (EApp (EVar "pathInSnapshot") (EVar "snapshot")) (EFieldAccess (EVar "document") "prFile")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "path")) () (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EApp (EVar "fieldsNamedBy") (EVar "snapshot")) (EVar "path")) (EVar "name")) (EApp (EVar "map") (ELam ((PVar "s")) (EFieldAccess (EVar "s") "syName")))) (EVar "unique")))))))
(DTypeSig false "fieldsNamedBy" (TyFun (TyCon "Snapshot") (TyFun (TyCon "String") (TyFun (TyCon "RecordType") (TyApp (TyCon "List") (TyCon "Symbol"))))))
(DFunDef false "fieldsNamedBy" ((PVar "snapshot") (PVar "path") (PVar "record")) (EBlock (DoLet false false (PVar "named") (EMatch (EVar "record") (arm (PCon "Written" (PVar "name")) () (EApp (EApp (EApp (EVar "typesAsWritten") (EVar "snapshot")) (EVar "path")) (EVar "name"))) (arm (PCon "DeclaredIn" (PVar "declarer") (PVar "name")) () (EBlock (DoLet false true (PVar "declared") (ELam ((PVar "s")) (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "s") "syKind") (EVar "KindType")) (EBinOp "==" (EFieldAccess (EVar "s") "syModule") (EVar "declarer"))))) (DoExpr (EMatch (EApp (EApp (EVar "filter") (EVar "declared")) (EApp (EApp (EApp (EVar "typesNamed") (EVar "snapshot")) (EVar "path")) (EVar "name"))) (arm (PList) () (EApp (EApp (EApp (EVar "typesAsWritten") (EVar "snapshot")) (EVar "path")) (EVar "name"))) (arm (PVar "types") () (EVar "types")))))))) (DoExpr (EApp (EApp (EVar "flatMap") (EApp (EVar "fieldsBeside") (EVar "snapshot"))) (EVar "named")))))
(DTypeSig false "typesAsWritten" (TyFun (TyCon "Snapshot") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Symbol"))))))
(DFunDef false "typesAsWritten" ((PVar "snapshot") (PVar "path") (PVar "name")) (EBlock (DoLet false false (PVar "owners") (EApp (EApp (EApp (EVar "typesNamed") (EVar "snapshot")) (EVar "path")) (EVar "name"))) (DoLet false true (PVar "isOwn") (ELam ((PVar "s")) (EMatch (EFieldAccess (EVar "s") "sySite") (arm (PCon "Site" (PVar "at") PWild) () (EBinOp "==" (EVar "at") (EVar "path")))))) (DoExpr (EMatch (EApp (EApp (EVar "filter") (EVar "isOwn")) (EVar "owners")) (arm (PList) () (EVar "owners")) (arm (PVar "own") () (EIf (EApp (EApp (EVar "contains") (ELit (LString "."))) (EVar "name")) (EApp (EApp (EVar "filter") (EBinOp "<<" (EVar "not") (EVar "isOwn"))) (EVar "owners")) (EVar "own")))))))
(DTypeSig true "moduleMembers" (TyFun (TyCon "Session") (TyFun (TyCon "ProjectDocument") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "SymbolKind"))))))))
(DFunDef false "moduleMembers" ((PVar "session") (PVar "document") (PVar "spelling")) (EBlock (DoLet false false (PVar "snapshot") (EApp (EApp (EVar "snapshotOfDocument") (EVar "session")) (EVar "document"))) (DoExpr (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "pathInSnapshot") (EVar "snapshot")) (EFieldAccess (EVar "document") "prFile"))) (ELam ((PVar "path")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "moduleSource") (EVar "snapshot")) (EVar "path")) (EVar "spelling"))) (ELam ((PVar "source")) (EApp (EVar "Some") (EBinOp "|>" (EBinOp "|>" (EApp (EVar "allSymbols") (EVar "snapshot")) (EApp (EVar "filter") (ELam ((PVar "s")) (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "s") "syModule") (EFieldAccess (EVar "source") "scModule")) (EFieldAccess (EVar "s") "syPublic")) (EBinOp "/=" (EFieldAccess (EVar "s") "syKind") (EVar "KindField"))) (EBinOp "/=" (EFieldAccess (EVar "s") "syKind") (EVar "KindConstructor")))))) (EApp (EVar "map") (ELam ((PVar "s")) (ETuple (EFieldAccess (EVar "s") "syName") (EFieldAccess (EVar "s") "syKind"))))))))))))))
(DData Private "Meaning" () ((variant "Declares" (ConPos (TyApp (TyCon "List") (TyCon "Target")))) (variant "OfFile" (ConPos (TyCon "FileName"))) (variant "OfModule" (ConPos (TyCon "Source"))) (variant "NoMeaning" (ConPos))) ())
(DTypeSig false "meaningOf" (TyFun (TyCon "Asked") (TyCon "Meaning")))
(DFunDef false "meaningOf" ((PVar "asked")) (EBlock (DoLet false false (PRec "Asked" ((rf "asSnapshot" (PVar "snapshot")) (rf "asPath" (PVar "path")) (rf "asToken" (PVar "token"))) true) (EVar "asked")) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "targetAt") (EVar "snapshot")) (EVar "path")) (EListLit)) (EVar "token")) (arm (PCon "Names" (PVar "target")) () (EApp (EVar "Declares") (EApp (EApp (EVar "withTwin") (EVar "snapshot")) (EVar "target")))) (arm (PCon "OneOf" PWild (PVar "targets")) () (EApp (EVar "Declares") (EApp (EApp (EApp (EApp (EVar "ofRecord") (EVar "snapshot")) (EVar "path")) (EApp (EApp (EVar "readAt") (EVar "asked")) (EFieldAccess (EVar "token") "tkLoc"))) (EVar "targets")))) (arm PWild () (EMatch (EApp (EApp (EVar "fileNameAt") (EFieldAccess (EVar "asked") "asText")) (EVar "token")) (arm (PCon "Some" (PVar "name")) () (EApp (EVar "OfFile") (EVar "name"))) (arm (PCon "None") () (EMatch (EApp (EVar "importedModule") (EVar "asked")) (arm (PCon "Some" (PVar "source")) () (EApp (EVar "OfModule") (EVar "source"))) (arm (PCon "None") () (EVar "NoMeaning"))))))))))
(DTypeSig false "readAt" (TyFun (TyCon "Asked") (TyFun (TyCon "Loc") (TyApp (TyCon "Option") (TyCon "RecordType")))))
(DFunDef false "readAt" ((PVar "asked") (PVar "loc")) (EApp (EApp (EVar "findMap") (ELam ((PTuple (PVar "at") (PVar "record"))) (EIf (EBinOp "==" (EVar "at") (EVar "loc")) (EApp (EVar "Some") (EVar "record")) (EVar "None")))) (EFieldAccess (EVar "asked") "asReads")))
(DTypeSig false "ofRecord" (TyFun (TyCon "Snapshot") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "RecordType")) (TyFun (TyApp (TyCon "List") (TyCon "Target")) (TyApp (TyCon "List") (TyCon "Target")))))))
(DFunDef false "ofRecord" (PWild PWild (PCon "None") (PVar "targets")) (EVar "targets"))
(DFunDef false "ofRecord" ((PVar "snapshot") (PVar "path") (PCon "Some" (PVar "record")) (PVar "targets")) (EMatch (EApp (EApp (EVar "filter") (EApp (EApp (EApp (EVar "isOfRecord") (EVar "snapshot")) (EVar "path")) (EVar "record"))) (EVar "targets")) (arm (PList) () (EVar "targets")) (arm (PVar "own") () (EVar "own"))))
(DTypeSig false "isOfRecord" (TyFun (TyCon "Snapshot") (TyFun (TyCon "String") (TyFun (TyCon "RecordType") (TyFun (TyCon "Target") (TyCon "Bool"))))))
(DFunDef false "isOfRecord" ((PVar "snapshot") (PVar "path") (PVar "record") (PVar "target")) (EBlock (DoLet false false (PVar "fields") (EApp (EApp (EVar "map") (ELam ((PVar "s")) (EFieldAccess (EVar "s") "syOrdinal"))) (EApp (EApp (EApp (EVar "fieldsNamedBy") (EVar "snapshot")) (EVar "path")) (EVar "record")))) (DoExpr (EBinOp "||" (EApp (EVar "isEmpty") (EVar "fields")) (EMatch (EVar "target") (arm (PCon "OfSymbol" (PVar "s")) () (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EFieldAccess (EVar "s") "syOrdinal")))) (EVar "fields"))) (arm (PCon "OfLocal" PWild PWild) () (EVar "False")))))))
(DTypeSig false "importedModule" (TyFun (TyCon "Asked") (TyApp (TyCon "Option") (TyCon "Source"))))
(DFunDef false "importedModule" ((PVar "asked")) (EIf (EFieldAccess (EFieldAccess (EVar "asked") "asToken") "tkPath") (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EApp (EVar "codeTokens") (EFieldAccess (EVar "asked") "asText")) (EApp (EVar "filter") (ELam ((PVar "t")) (EBinOp "&&" (EFieldAccess (EVar "t") "tkPath") (EBinOp "==" (EApp (EVar "locLine") (EFieldAccess (EVar "t") "tkLoc")) (EApp (EVar "locLine") (EFieldAccess (EFieldAccess (EVar "asked") "asToken") "tkLoc"))))))) (EApp (EApp (EVar "moduleOfPath") (EVar "asked")) (EFieldAccess (EVar "asked") "asPath"))) (EApp (EVar "map") (EVar "snd"))) (EVar "None")))
(DTypeSig false "moduleOfPath" (TyFun (TyCon "Asked") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Tok")) (TyApp (TyCon "Option") (TyTuple (TyCon "Tok") (TyCon "Source")))))))
(DFunDef false "moduleOfPath" ((PVar "asked") (PVar "file") (PVar "path")) (EBlock (DoLet false true (PVar "spelled") (ELam ((PVar "segments")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "last") (EVar "segments"))) (ELam ((PVar "end")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "moduleSource") (EFieldAccess (EVar "asked") "asSnapshot")) (EVar "file")) (EApp (EApp (EVar "join") (ELit (LString "."))) (EApp (EApp (EVar "map") (ELam ((PVar "t")) (EFieldAccess (EVar "t") "tkText"))) (EVar "segments"))))) (ELam ((PVar "source")) (EApp (EVar "Some") (ETuple (EVar "end") (EVar "source"))))))))) (DoExpr (EApp (EApp (EVar "orElse") (EApp (EVar "spelled") (EVar "path"))) (EApp (EVar "spelled") (EApp (EApp (EVar "dropEnd") (ELit (LInt 1))) (EVar "path")))))))
(DTypeSig false "importsOf" (TyFun (TyCon "Asked") (TyFun (TyCon "Source") (TyApp (TyCon "List") (TyCon "Site")))))
(DFunDef false "importsOf" ((PVar "asked") (PVar "source")) (EBlock (DoLet false false (PVar "name") (EApp (EApp (EVar "optionOr") (EFieldAccess (EVar "source") "scModule")) (EApp (EVar "last") (EApp (EApp (EVar "split") (ELit (LString "."))) (EFieldAccess (EVar "source") "scModule"))))) (DoExpr (EApp (EApp (EVar "flatMap") (ELam ((PVar "file")) (EIf (EApp (EApp (EVar "contains") (EVar "name")) (EFieldAccess (EVar "file") "scText")) (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EApp (EVar "codeTokens") (EFieldAccess (EVar "file") "scText")) (EApp (EVar "filter") (ELam ((PVar "t")) (EFieldAccess (EVar "t") "tkPath")))) (EApp (EVar "groupBy") (ELam ((PVar "a") (PVar "b")) (EBinOp "==" (EApp (EVar "locLine") (EFieldAccess (EVar "a") "tkLoc")) (EApp (EVar "locLine") (EFieldAccess (EVar "b") "tkLoc")))))) (EApp (EVar "filterMap") (ELam ((PVar "path")) (EApp (EApp (EApp (EVar "moduleOfPath") (EVar "asked")) (EFieldAccess (EVar "file") "scPath")) (EVar "path"))))) (EApp (EVar "filter") (ELam ((PTuple PWild (PVar "named"))) (EBinOp "==" (EFieldAccess (EVar "named") "scPath") (EFieldAccess (EVar "source") "scPath"))))) (EApp (EVar "map") (ELam ((PTuple (PVar "end") PWild)) (EApp (EApp (EVar "Site") (EFieldAccess (EVar "file") "scPath")) (EFieldAccess (EVar "end") "tkLoc"))))) (EListLit)))) (EApp (EVar "projectSources") (EFieldAccess (EVar "asked") "asSnapshot"))))))
(DTypeSig true "definitionSites" (TyFun (TyCon "Asked") (TyApp (TyCon "List") (TyCon "Site"))))
(DFunDef false "definitionSites" ((PVar "asked")) (EMatch (EApp (EVar "meaningOf") (EVar "asked")) (arm (PCon "Declares" (PVar "targets")) () (EBlock (DoLet false false (PVar "sites") (EApp (EVar "ordered") (EApp (EApp (EVar "filterMap") (EApp (EVar "definitionSite") (EFieldAccess (EVar "asked") "asSnapshot"))) (EVar "targets")))) (DoExpr (EIf (EBinOp "==" (EApp (EApp (EVar "map") (EVar "siteOrder")) (EVar "sites")) (EListLit (EApp (EVar "siteOrder") (EApp (EApp (EVar "Site") (EFieldAccess (EVar "asked") "asPath")) (EFieldAccess (EFieldAccess (EVar "asked") "asToken") "tkLoc"))))) (EMatch (EApp (EApp (EApp (EVar "punnedFields") (EFieldAccess (EVar "asked") "asSnapshot")) (EFieldAccess (EVar "asked") "asPath")) (EFieldAccess (EVar "asked") "asToken")) (arm (PList) () (EVar "sites")) (arm (PVar "fields") () (EApp (EApp (EVar "filterMap") (EBinOp "<<" (EApp (EVar "definitionSite") (EFieldAccess (EVar "asked") "asSnapshot")) (EVar "OfSymbol"))) (EVar "fields")))) (EVar "sites"))))) (arm (PCon "OfFile" (PVar "name")) () (EApp (EApp (EVar "map") (EApp (EVar "Site") (EFieldAccess (EVar "asked") "asPath"))) (EFieldAccess (EVar "name") "fnBound"))) (arm (PCon "OfModule" (PVar "source")) () (EListLit (EApp (EApp (EVar "Site") (EFieldAccess (EVar "source") "scPath")) (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (ELit (LString ""))) (ELit (LInt 1))) (ELit (LInt 0))) (ELit (LInt 1))) (ELit (LInt 0)))))) (arm (PCon "NoMeaning") () (EListLit))))
(DTypeSig true "renameTarget" (TyFun (TyCon "Asked") (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "Option") (TyCon "String"))) (TyTuple (TyCon "Snapshot") (TyCon "Target")))))
(DFunDef false "renameTarget" ((PVar "asked")) (EBlock (DoLet false false (PRec "Asked" ((rf "asSnapshot" (PVar "snapshot")) (rf "asPath" (PVar "path")) (rf "asToken" (PVar "token"))) true) (EVar "asked")) (DoLet false true (PVar "aliased") (ELam ((PVar "target")) (EApp (EVar "Err") (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "it is the name an import gives `")) (EApp (EVar "$core.display") (EApp (EVar "nameOf") (EVar "target")))) (ELit (LString "` here, which only this import says: change it by hand, or rename `"))) (EApp (EVar "$core.display") (EApp (EVar "nameOf") (EVar "target")))) (ELit (LString "` where that is written"))))))) (DoLet false true (PVar "named") (ELam ((PVar "target")) (EIf (EBinOp "==" (EApp (EVar "nameOf") (EVar "target")) (EFieldAccess (EVar "token") "tkText")) (EApp (EVar "Ok") (ETuple (EVar "snapshot") (EVar "target"))) (EApp (EVar "aliased") (EVar "target"))))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "targetAt") (EVar "snapshot")) (EVar "path")) (EListLit)) (EVar "token")) (arm (PCon "Names" (PVar "target")) () (EApp (EVar "named") (EVar "target"))) (arm (PCon "OneOf" (PVar "why") (PVar "targets")) () (EBlock (DoLet false false (PVar "read") (EApp (EApp (EApp (EApp (EVar "ofRecord") (EVar "snapshot")) (EVar "path")) (EApp (EApp (EVar "readAt") (EVar "asked")) (EFieldAccess (EVar "token") "tkLoc"))) (EVar "targets"))) (DoExpr (EMatch (EVar "read") (arm (PList (PVar "target")) () (EApp (EVar "named") (EVar "target"))) (arm PWild () (EApp (EVar "Err") (EApp (EVar "Some") (EVar "why")))))))) (arm (PCon "Unbound" PWild) () (EApp (EVar "Err") (EApp (EVar "Some") (ELit (LString "it has no declaration that is known"))))) (arm (PCon "NoName") () (EMatch (EApp (EApp (EVar "fileNameAt") (EFieldAccess (EVar "asked") "asText")) (EVar "token")) (arm (PCon "Some" PWild) () (EApp (EVar "Err") (EApp (EVar "Some") (ELit (LString "it is a type variable or the qualifier of an import, which no declaration makes"))))) (arm (PCon "None") ((GBool (EFieldAccess (EVar "token") "tkPath"))) (EApp (EVar "Err") (EApp (EVar "Some") (ELit (LString "it is a part of a module's name, which is the name of a file"))))) (arm (PCon "None") () (EApp (EVar "Err") (EVar "None")))))))))
(DTypeSig true "describedAt" (TyFun (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "String")))) (TyFun (TyCon "Asked") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "describedAt" ((PVar "docsAbove") (PVar "asked")) (EBlock (DoLet false false (PVar "targets") (EMatch (EApp (EVar "meaningOf") (EVar "asked")) (arm (PCon "Declares" (PVar "ts")) () (EVar "ts")) (arm PWild () (EListLit)))) (DoLet false false (PVar "site") (EBinOp "<<" (EApp (EVar "map") (EVar "siteOrder")) (EApp (EVar "definitionSite") (EFieldAccess (EVar "asked") "asSnapshot")))) (DoLet false true (PVar "symbol") (ELam ((PVar "target")) (EMatch (EVar "target") (arm (PCon "OfSymbol" (PVar "s")) () (EApp (EVar "Some") (EVar "s"))) (arm (PCon "OfLocal" PWild PWild) () (EVar "None"))))) (DoExpr (EMatch (EApp (EApp (EVar "uniqueOn") (EVar "site")) (EVar "targets")) (arm (PList (PVar "only")) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "symbol") (EVar "only"))) (ELam ((PVar "s")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "head") (EApp (EApp (EApp (EVar "detailsOf") (EVar "docsAbove")) (EFieldAccess (EVar "asked") "asSnapshot")) (EListLit (EVar "s"))))) (ELam ((PVar "detail")) (ELet false (PVar "text") (EMatch (EFieldAccess (EVar "s") "syKind") (arm (PCon "KindField") () (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EVar "lineAt") (EFieldAccess (EVar "asked") "asSnapshot")) (EFieldAccess (EVar "detail") "dtSite")) (EApp (EVar "optionOr") (ELit (LString "")))) (EApp (EVar "S.drop") (EApp (EVar "columnOf") (EFieldAccess (EVar "detail") "dtSite")))) (EVar "fieldText"))) (arm (PCon "KindValue") ((GBool (EApp (EVar "not") (EApp (EApp (EVar "isSigned") (EFieldAccess (EVar "s") "syName")) (EFieldAccess (EVar "detail") "dtSignature"))))) (ELit (LString ""))) (arm PWild () (EApp (EVar "dropModifiers") (EFieldAccess (EVar "detail") "dtSignature")))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "text") (ELit (LString ""))) (EBinOp "==" (EFieldAccess (EVar "detail") "dtDoc") (ELit (LString "")))) (EVar "None") (EApp (EVar "Some") (ETuple (EVar "text") (EFieldAccess (EVar "detail") "dtDoc")))))))))) (arm PWild () (EVar "None"))))))
(DTypeSig false "isSigned" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "isSigned" ((PVar "name") (PVar "text")) (EMatch (EApp (EApp (EVar "stripPrefix") (EVar "name")) (EApp (EVar "dropModifiers") (EVar "text"))) (arm (PCon "Some" (PVar "rest")) () (EApp (EVar "isSome") (EApp (EApp (EVar "stripPrefix") (ELit (LString ":"))) (EApp (EVar "trim") (EVar "rest"))))) (arm (PCon "None") () (EApp (EVar "isSome") (EApp (EApp (EVar "stripPrefix") (ELit (LString "extern"))) (EVar "text"))))))
(DTypeSig false "columnOf" (TyFun (TyCon "Site") (TyCon "Int")))
(DFunDef false "columnOf" ((PCon "Site" PWild (PCon "Loc" PWild PWild (PVar "col") PWild PWild))) (EVar "col"))
(DTypeSig false "fieldText" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "fieldText" ((PVar "line")) (ELetGroup ((lgb "go" (clause (PWild (PList) (PVar "taken")) (EApp (EVar "S.fromChars") (EApp (EVar "reverse") (EVar "taken")))) (clause ((PVar "depth") (PCons (PVar "c") (PVar "rest")) (PVar "taken")) (EIf (EBinOp "&&" (EBinOp "==" (EVar "depth") (ELit (LInt 0))) (EBinOp "||" (EBinOp "==" (EVar "c") (ELit (LChar ","))) (EBinOp "==" (EVar "c") (ELit (LChar "}"))))) (EApp (EVar "S.fromChars") (EApp (EVar "reverse") (EVar "taken"))) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "c") (ELit (LChar "("))) (EBinOp "==" (EVar "c") (ELit (LChar "{")))) (EBinOp "==" (EVar "c") (ELit (LChar "<")))) (EBinOp "==" (EVar "c") (ELit (LChar "[")))) (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "depth") (ELit (LInt 1)))) (EVar "rest")) (EBinOp "::" (EVar "c") (EVar "taken"))) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "c") (ELit (LChar ")"))) (EBinOp "==" (EVar "c") (ELit (LChar "}")))) (EBinOp "&&" (EBinOp "==" (EVar "c") (ELit (LChar ">"))) (EApp (EVar "not") (EApp (EVar "isArrow") (EVar "taken"))))) (EBinOp "==" (EVar "c") (ELit (LChar "]")))) (EApp (EApp (EApp (EVar "go") (EBinOp "-" (EVar "depth") (ELit (LInt 1)))) (EVar "rest")) (EBinOp "::" (EVar "c") (EVar "taken"))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "go") (EVar "depth")) (EVar "rest")) (EBinOp "::" (EVar "c") (EVar "taken"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (lgb "isArrow" (clause ((PCons (PLit (LChar "-")) PWild)) (EVar "True")) (clause (PWild) (EVar "False")))) (EApp (EVar "trim") (EApp (EApp (EApp (EVar "go") (ELit (LInt 0))) (EApp (EVar "S.chars") (EVar "line"))) (EListLit)))))
(DTypeSig false "dropModifiers" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "dropModifiers" ((PVar "text")) (EMatch (EApp (EApp (EVar "stripPrefix") (ELit (LString "public export"))) (EVar "text")) (arm (PCon "Some" (PVar "rest")) () (EApp (EVar "trim") (EVar "rest"))) (arm (PCon "None") () (EApp (EApp (EVar "optionOr") (EVar "text")) (EApp (EApp (EVar "map") (EVar "trim")) (EApp (EApp (EVar "stripPrefix") (ELit (LString "export"))) (EVar "text")))))))
(DTypeSig true "referenceSites" (TyFun (TyCon "Bool") (TyFun (TyCon "Asked") (TyApp (TyCon "List") (TyCon "Site")))))
(DFunDef false "referenceSites" ((PVar "withDeclaration") (PVar "asked")) (EMatch (EApp (EVar "meaningOf") (EVar "asked")) (arm (PCon "Declares" (PVar "targets")) () (EBlock (DoLet false false (PVar "fields") (EBinOp "|>" (EApp (EApp (EApp (EVar "punnedFields") (EFieldAccess (EVar "asked") "asSnapshot")) (EFieldAccess (EVar "asked") "asPath")) (EFieldAccess (EVar "asked") "asToken")) (EApp (EVar "map") (EVar "OfSymbol")))) (DoExpr (EApp (EVar "ordered") (EApp (EApp (EVar "flatMap") (EApp (EApp (EVar "sitesOf") (EVar "withDeclaration")) (EVar "asked"))) (EBinOp "++" (EVar "targets") (EVar "fields"))))))) (arm (PCon "OfFile" (PVar "name")) () (EBlock (DoLet false false (PVar "places") (EIf (EVar "withDeclaration") (EFieldAccess (EVar "name") "fnWritten") (EApp (EApp (EVar "filter") (ELam ((PVar "loc")) (EApp (EVar "not") (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "loc")))) (EFieldAccess (EVar "name") "fnBound"))))) (EFieldAccess (EVar "name") "fnWritten")))) (DoExpr (EApp (EApp (EVar "map") (EApp (EVar "Site") (EFieldAccess (EVar "asked") "asPath"))) (EVar "places"))))) (arm (PCon "OfModule" (PVar "source")) () (EApp (EApp (EVar "importsOf") (EVar "asked")) (EVar "source"))) (arm (PCon "NoMeaning") () (EListLit))))
(DTypeSig true "highlightSites" (TyFun (TyCon "Asked") (TyApp (TyCon "List") (TyCon "Site"))))
(DFunDef false "highlightSites" ((PVar "asked")) (EApp (EApp (EVar "filter") (ELam ((PCon "Site" (PVar "path") PWild)) (EBinOp "==" (EVar "path") (EFieldAccess (EVar "asked") "asPath")))) (EApp (EApp (EVar "referenceSites") (EVar "True")) (EVar "asked"))))
(DTypeSig false "sitesOf" (TyFun (TyCon "Bool") (TyFun (TyCon "Asked") (TyFun (TyCon "Target") (TyApp (TyCon "List") (TyCon "Site"))))))
(DFunDef false "sitesOf" ((PVar "withDeclaration") (PVar "asked") (PVar "target")) (EBlock (DoLet false false (PVar "snapshot") (EFieldAccess (EVar "asked") "asSnapshot")) (DoLet false false (PVar "found") (EApp (EApp (EApp (EVar "references") (EVar "snapshot")) (EVar "withDeclaration")) (EVar "target"))) (DoLet false false (PVar "imports") (EFieldAccess (EVar "found") "rfImports")) (DoLet false false (PVar "isUse") (EMatch (EVar "target") (arm (PCon "OfLocal" PWild PWild) ((GBool (EApp (EVar "not") (EVar "withDeclaration")))) (EBinOp ">>" (EApp (EApp (EVar "isClauseHead") (EVar "snapshot")) (EApp (EApp (EVar "definitionSite") (EVar "snapshot")) (EVar "target"))) (EVar "not"))) (arm PWild () (ELam (PWild) (EVar "True"))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "filter") (EVar "isUse")) (EFieldAccess (EVar "found") "rfSites")) (EVar "imports")) (EApp (EApp (EVar "filterMap") (EApp (EVar "importAlias") (EVar "snapshot"))) (EVar "imports"))) (EApp (EApp (EVar "filter") (EApp (EApp (EVar "mayRead") (EVar "asked")) (EVar "target"))) (EFieldAccess (EVar "found") "rfPossible"))))))
(DTypeSig false "mayRead" (TyFun (TyCon "Asked") (TyFun (TyCon "Target") (TyFun (TyCon "Site") (TyCon "Bool")))))
(DFunDef false "mayRead" ((PVar "asked") (PVar "target") (PCon "Site" (PVar "path") (PVar "loc"))) (EBinOp "||" (EBinOp "/=" (EVar "path") (EFieldAccess (EVar "asked") "asPath")) (EApp (EApp (EApp (EVar "option") (EVar "True")) (ELam ((PVar "record")) (EApp (EApp (EApp (EApp (EVar "isOfRecord") (EFieldAccess (EVar "asked") "asSnapshot")) (EVar "path")) (EVar "record")) (EVar "target")))) (EApp (EApp (EVar "readAt") (EVar "asked")) (EVar "loc")))))
(DTypeSig false "isClauseHead" (TyFun (TyCon "Snapshot") (TyFun (TyApp (TyCon "Option") (TyCon "Site")) (TyFun (TyCon "Site") (TyCon "Bool")))))
(DFunDef false "isClauseHead" (PWild (PCon "None") PWild) (EVar "False"))
(DFunDef false "isClauseHead" ((PVar "snapshot") (PCon "Some" (PCon "Site" PWild (PVar "bound"))) (PCon "Site" (PVar "path") (PVar "loc"))) (EBlock (DoLet false false (PVar "col") (EApp (EVar "columnOf") (EApp (EApp (EVar "Site") (EVar "path")) (EVar "loc")))) (DoLet false true (PVar "row") (ELam ((PVar "site")) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "lineAt") (EVar "snapshot")) (EVar "site"))))) (DoLet false false (PVar "first") (EApp (EVar "row") (EApp (EApp (EVar "Site") (EVar "path")) (EVar "bound")))) (DoLet false false (PCon "Loc" PWild PWild PWild PWild (PVar "end")) (EVar "bound")) (DoLet false false (PVar "after") (EApp (EVar "trimLeft") (EApp (EApp (EVar "S.drop") (EVar "end")) (EVar "first")))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "col") (EApp (EVar "columnOf") (EApp (EApp (EVar "Site") (EVar "path")) (EVar "bound")))) (EBinOp ">" (EApp (EVar "locLine") (EVar "loc")) (EApp (EVar "locLine") (EVar "bound")))) (EBinOp "==" (EApp (EVar "trim") (EApp (EApp (EVar "S.take") (EVar "col")) (EApp (EVar "row") (EApp (EApp (EVar "Site") (EVar "path")) (EVar "loc"))))) (ELit (LString "")))) (EApp (EApp (EVar "elem") (EApp (EVar "trim") (EApp (EApp (EVar "S.take") (EVar "col")) (EVar "first")))) (EListLit (ELit (LString "")) (ELit (LString "let")) (ELit (LString "where"))))) (EApp (EVar "not") (EBinOp "||" (EApp (EApp (EVar "startsWith") (ELit (LString "<-"))) (EVar "after")) (EApp (EApp (EVar "startsWith") (ELit (LString "=>"))) (EVar "after"))))))))
(DTypeSig true "importedAs" (TyFun (TyCon "Asked") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "importedAs" ((PVar "asked")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "importAlias") (EFieldAccess (EVar "asked") "asSnapshot")) (EApp (EApp (EVar "Site") (EFieldAccess (EVar "asked") "asPath")) (EFieldAccess (EFieldAccess (EVar "asked") "asToken") "tkLoc")))) (ELam ((PVar "site")) (ELet false (PCon "Site" PWild (PCon "Loc" PWild PWild (PVar "start") PWild (PVar "end"))) (EVar "site") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "lineAt") (EFieldAccess (EVar "asked") "asSnapshot")) (EVar "site"))) (ELam ((PVar "row")) (EApp (EVar "Some") (EApp (EApp (EVar "S.take") (EBinOp "-" (EVar "end") (EVar "start"))) (EApp (EApp (EVar "S.drop") (EVar "start")) (EVar "row"))))))))))
(DTypeSig false "importAlias" (TyFun (TyCon "Snapshot") (TyFun (TyCon "Site") (TyApp (TyCon "Option") (TyCon "Site")))))
(DFunDef false "importAlias" ((PVar "snapshot") (PCon "Site" (PVar "path") (PCon "Loc" PWild (PVar "line") PWild PWild (PVar "end")))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "lineAt") (EVar "snapshot")) (EApp (EApp (EVar "Site") (EVar "path")) (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (ELit (LString ""))) (EVar "line")) (ELit (LInt 0))) (EVar "line")) (ELit (LInt 0)))))) (ELam ((PVar "row")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "stripPrefix") (ELit (LString " as "))) (EApp (EApp (EVar "S.drop") (EVar "end")) (EVar "row")))) (ELam ((PVar "rest")) (EApp (EVar "Some") (EApp (EApp (EVar "Site") (EVar "path")) (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (ELit (LString ""))) (EVar "line")) (EBinOp "+" (EVar "end") (ELit (LInt 4)))) (EVar "line")) (EBinOp "+" (EBinOp "+" (EVar "end") (ELit (LInt 4))) (EApp (EVar "S.length") (EApp (EVar "takeName") (EVar "rest"))))))))))))
(DTypeSig false "takeName" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "takeName" () (EBinOp "<<" (EBinOp "<<" (EVar "S.fromChars") (EApp (EVar "takeWhile") (EVar "isIdentChar"))) (EVar "S.chars")))
(DTypeSig true "askedPath" (TyFun (TyCon "Asked") (TyCon "String")))
(DFunDef false "askedPath" ((PVar "asked")) (EFieldAccess (EVar "asked") "asPath"))
(DTypeSig true "askedText" (TyFun (TyCon "Asked") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "askedText" ((PVar "asked")) (EApp (EVar "sourceText") (EFieldAccess (EVar "asked") "asSnapshot")))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" true) (mem "locLine" false))))
(DUse false (UseGroup ("list") ((mem "dropEnd" false) (mem "findMap" false) (mem "groupBy" false) (mem "head" false) (mem "reverse" false) (mem "uniqueOn" false) (mem "last" false) (mem "takeWhile" false) (mem "unique" false))))
(DUse false (UseGroup ("string") ((mem "contains" false) (mem "join" false) (mem "split" false) (mem "startsWith" false) (mem "stripPrefix" false) (mem "trim" false) (mem "trimLeft" false))))
(DUse false (UseAlias ("string") "S"))
(DUse false (UseGroup ("support" "char") ((mem "isIdentChar" false))))
(DUse false (UseGroup ("tools" "agent_rename") ((mem "nameOf" false))))
(DUse false (UseGroup ("tools" "agent_symbols") ((mem "Answer" true) (mem "Detail" true) (mem "detailsOf" false) (mem "References" true) (mem "Session" false) (mem "Site" true) (mem "Snapshot" false) (mem "Source" true) (mem "Symbol" true) (mem "SymbolKind" true) (mem "Target" true) (mem "allSymbols" false) (mem "definitionSite" false) (mem "codeTokens" false) (mem "fieldsBeside" false) (mem "isField" false) (mem "lineAt" false) (mem "moduleSource" false) (mem "ordered" false) (mem "pathInSnapshot" false) (mem "projectSources" false) (mem "punnedFields" false) (mem "recordRead" false) (mem "references" false) (mem "siteOrder" false) (mem "snapshotOver" false) (mem "sourceText" false) (mem "targetAt" false) (mem "tokenAt" false) (mem "typesNamed" false) (mem "withTwin" false))))
(DUse false (UseGroup ("tools" "file_names") ((mem "FileName" true) (mem "fileNameAt" false))))
(DUse false (UseGroup ("tools" "source_tokens") ((mem "Tok" true))))
(DData Public "ProjectDocument" () ((variant "ProjectDocument" (ConNamed (field "prStdlib" (TyCon "String")) (field "prRoot" (TyCon "String")) (field "prFile" (TyCon "String")) (field "prText" (TyCon "String")) (field "prBuffers" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))) ())
(DData Abstract "Asked" () ((variant "Asked" (ConNamed (field "asSnapshot" (TyCon "Snapshot")) (field "asPath" (TyCon "String")) (field "asText" (TyCon "String")) (field "asToken" (TyCon "Tok")) (field "asReads" (TyApp (TyCon "List") (TyTuple (TyCon "Loc") (TyCon "RecordType"))))))) ())
(DTypeSig true "askedAt" (TyFun (TyCon "Session") (TyFun (TyCon "ProjectDocument") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "Asked"))))))))
(DFunDef false "askedAt" ((PVar "session") (PVar "document") (PVar "line") (PVar "col")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "tokenAt") (EFieldAccess (EVar "document") "prText")) (EApp (EVar "codeTokens") (EFieldAccess (EVar "document") "prText"))) (EVar "line")) (EVar "col"))) (ELam ((PVar "token")) (ELet false (PVar "snapshot") (EApp (EApp (EVar "snapshotOfDocument") (EVar "session")) (EVar "document")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "pathInSnapshot") (EVar "snapshot")) (EFieldAccess (EVar "document") "prFile"))) (ELam ((PVar "path")) (EApp (EVar "Some") (ERecordCreate "Asked" ((fa "asSnapshot" (EVar "snapshot")) (fa "asPath" (EVar "path")) (fa "asText" (EFieldAccess (EVar "document") "prText")) (fa "asToken" (EVar "token")) (fa "asReads" (EListLit)))))))))))
(DTypeSig true "askedLoc" (TyFun (TyCon "Asked") (TyCon "Loc")))
(DFunDef false "askedLoc" ((PVar "asked")) (EFieldAccess (EFieldAccess (EVar "asked") "asToken") "tkLoc"))
(DTypeSig true "undecidedReads" (TyFun (TyCon "Asked") (TyApp (TyCon "List") (TyTuple (TyCon "Loc") (TyApp (TyCon "Option") (TyCon "Tok"))))))
(DFunDef false "undecidedReads" ((PVar "asked")) (EBlock (DoLet false false (PRec "Asked" ((rf "asSnapshot" (PVar "snapshot")) (rf "asPath" (PVar "path")) (rf "asToken" (PVar "token"))) true) (EVar "asked")) (DoLet false true (PVar "fields") (ELam ((PVar "tok")) (EMatch (EApp (EApp (EApp (EApp (EVar "targetAt") (EVar "snapshot")) (EVar "path")) (EListLit)) (EVar "tok")) (arm (PCon "OneOf" PWild (PVar "targets")) () (EApp (EApp (EDictApp "any") (EVar "isField")) (EVar "targets"))) (arm PWild () (EVar "False"))))) (DoLet false true (PVar "read") (ELam ((PVar "tok")) (EIf (EApp (EVar "not") (EApp (EVar "fields") (EVar "tok"))) (EVar "None") (EMatch (EApp (EApp (EApp (EVar "recordRead") (EVar "snapshot")) (EVar "path")) (EVar "tok")) (arm (PCon "Some" (PVar "value")) ((GBool (EApp (EVar "not") (EFieldAccess (EVar "value") "tkAfterDot")))) (EApp (EVar "Some") (ETuple (EFieldAccess (EVar "tok") "tkLoc") (EApp (EVar "Some") (EVar "value"))))) (arm PWild ((GBool (EBinOp "||" (EFieldAccess (EVar "tok") "tkAfterDot") (EFieldAccess (EVar "tok") "tkBraced")))) (EApp (EVar "Some") (ETuple (EFieldAccess (EVar "tok") "tkLoc") (EVar "None")))) (arm PWild () (EVar "None")))))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "targetAt") (EVar "snapshot")) (EVar "path")) (EListLit)) (EVar "token")) (arm (POr (PCon "Names" (PCon "OfSymbol" PWild)) (PCon "OneOf" PWild PWild)) () (EBinOp "|>" (EBinOp "|>" (EApp (EVar "codeTokens") (EFieldAccess (EVar "asked") "asText")) (EApp (EMethodRef "filter") (ELam ((PVar "t")) (EBinOp "==" (EFieldAccess (EVar "t") "tkText") (EFieldAccess (EVar "token") "tkText"))))) (EApp (EMethodRef "filterMap") (EVar "read")))) (arm PWild () (EListLit))))))
(DTypeSig true "withReads" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Loc") (TyCon "RecordType"))) (TyFun (TyCon "Asked") (TyCon "Asked"))))
(DFunDef false "withReads" ((PVar "reads") (PVar "asked")) (ERecordUpdate (EVar "asked") ((fa "asReads" (EVar "reads")))))
(DTypeSig true "snapshotOfDocument" (TyFun (TyCon "Session") (TyFun (TyCon "ProjectDocument") (TyEffect ("IO") None (TyCon "Snapshot")))))
(DFunDef false "snapshotOfDocument" ((PVar "session") (PVar "document")) (EApp (EApp (EApp (EApp (EVar "snapshotOver") (EVar "session")) (EFieldAccess (EVar "document") "prStdlib")) (EFieldAccess (EVar "document") "prRoot")) (EFieldAccess (EVar "document") "prBuffers")))
(DTypeSig true "documentIn" (TyFun (TyCon "Session") (TyFun (TyCon "ProjectDocument") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyCon "Snapshot") (TyCon "String")))))))
(DFunDef false "documentIn" ((PVar "session") (PVar "document")) (EBlock (DoLet false false (PVar "snapshot") (EApp (EApp (EVar "snapshotOfDocument") (EVar "session")) (EVar "document"))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PVar "path")) (ETuple (EVar "snapshot") (EVar "path")))) (EApp (EApp (EVar "pathInSnapshot") (EVar "snapshot")) (EFieldAccess (EVar "document") "prFile"))))))
(DData Public "RecordType" () ((variant "Written" (ConPos (TyCon "String"))) (variant "DeclaredIn" (ConPos (TyCon "String") (TyCon "String")))) ())
(DTypeSig true "recordFields" (TyFun (TyCon "Session") (TyFun (TyCon "ProjectDocument") (TyFun (TyCon "RecordType") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "recordFields" ((PVar "session") (PVar "document") (PVar "name")) (EBlock (DoLet false false (PVar "snapshot") (EApp (EApp (EVar "snapshotOfDocument") (EVar "session")) (EVar "document"))) (DoExpr (EMatch (EApp (EApp (EVar "pathInSnapshot") (EVar "snapshot")) (EFieldAccess (EVar "document") "prFile")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "path")) () (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EApp (EVar "fieldsNamedBy") (EVar "snapshot")) (EVar "path")) (EVar "name")) (EApp (EMethodRef "map") (ELam ((PVar "s")) (EFieldAccess (EVar "s") "syName")))) (EVar "unique")))))))
(DTypeSig false "fieldsNamedBy" (TyFun (TyCon "Snapshot") (TyFun (TyCon "String") (TyFun (TyCon "RecordType") (TyApp (TyCon "List") (TyCon "Symbol"))))))
(DFunDef false "fieldsNamedBy" ((PVar "snapshot") (PVar "path") (PVar "record")) (EBlock (DoLet false false (PVar "named") (EMatch (EVar "record") (arm (PCon "Written" (PVar "name")) () (EApp (EApp (EApp (EVar "typesAsWritten") (EVar "snapshot")) (EVar "path")) (EVar "name"))) (arm (PCon "DeclaredIn" (PVar "declarer") (PVar "name")) () (EBlock (DoLet false true (PVar "declared") (ELam ((PVar "s")) (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "s") "syKind") (EVar "KindType")) (EBinOp "==" (EFieldAccess (EVar "s") "syModule") (EVar "declarer"))))) (DoExpr (EMatch (EApp (EApp (EMethodRef "filter") (EVar "declared")) (EApp (EApp (EApp (EVar "typesNamed") (EVar "snapshot")) (EVar "path")) (EVar "name"))) (arm (PList) () (EApp (EApp (EApp (EVar "typesAsWritten") (EVar "snapshot")) (EVar "path")) (EVar "name"))) (arm (PVar "types") () (EVar "types")))))))) (DoExpr (EApp (EApp (EDictApp "flatMap") (EApp (EVar "fieldsBeside") (EVar "snapshot"))) (EVar "named")))))
(DTypeSig false "typesAsWritten" (TyFun (TyCon "Snapshot") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Symbol"))))))
(DFunDef false "typesAsWritten" ((PVar "snapshot") (PVar "path") (PVar "name")) (EBlock (DoLet false false (PVar "owners") (EApp (EApp (EApp (EVar "typesNamed") (EVar "snapshot")) (EVar "path")) (EVar "name"))) (DoLet false true (PVar "isOwn") (ELam ((PVar "s")) (EMatch (EFieldAccess (EVar "s") "sySite") (arm (PCon "Site" (PVar "at") PWild) () (EBinOp "==" (EVar "at") (EVar "path")))))) (DoExpr (EMatch (EApp (EApp (EMethodRef "filter") (EVar "isOwn")) (EVar "owners")) (arm (PList) () (EVar "owners")) (arm (PVar "own") () (EIf (EApp (EApp (EVar "contains") (ELit (LString "."))) (EVar "name")) (EApp (EApp (EMethodRef "filter") (EBinOp "<<" (EVar "not") (EVar "isOwn"))) (EVar "owners")) (EVar "own")))))))
(DTypeSig true "moduleMembers" (TyFun (TyCon "Session") (TyFun (TyCon "ProjectDocument") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "SymbolKind"))))))))
(DFunDef false "moduleMembers" ((PVar "session") (PVar "document") (PVar "spelling")) (EBlock (DoLet false false (PVar "snapshot") (EApp (EApp (EVar "snapshotOfDocument") (EVar "session")) (EVar "document"))) (DoExpr (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "pathInSnapshot") (EVar "snapshot")) (EFieldAccess (EVar "document") "prFile"))) (ELam ((PVar "path")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "moduleSource") (EVar "snapshot")) (EVar "path")) (EVar "spelling"))) (ELam ((PVar "source")) (EApp (EVar "Some") (EBinOp "|>" (EBinOp "|>" (EApp (EVar "allSymbols") (EVar "snapshot")) (EApp (EMethodRef "filter") (ELam ((PVar "s")) (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "s") "syModule") (EFieldAccess (EVar "source") "scModule")) (EFieldAccess (EVar "s") "syPublic")) (EBinOp "/=" (EFieldAccess (EVar "s") "syKind") (EVar "KindField"))) (EBinOp "/=" (EFieldAccess (EVar "s") "syKind") (EVar "KindConstructor")))))) (EApp (EMethodRef "map") (ELam ((PVar "s")) (ETuple (EFieldAccess (EVar "s") "syName") (EFieldAccess (EVar "s") "syKind"))))))))))))))
(DData Private "Meaning" () ((variant "Declares" (ConPos (TyApp (TyCon "List") (TyCon "Target")))) (variant "OfFile" (ConPos (TyCon "FileName"))) (variant "OfModule" (ConPos (TyCon "Source"))) (variant "NoMeaning" (ConPos))) ())
(DTypeSig false "meaningOf" (TyFun (TyCon "Asked") (TyCon "Meaning")))
(DFunDef false "meaningOf" ((PVar "asked")) (EBlock (DoLet false false (PRec "Asked" ((rf "asSnapshot" (PVar "snapshot")) (rf "asPath" (PVar "path")) (rf "asToken" (PVar "token"))) true) (EVar "asked")) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "targetAt") (EVar "snapshot")) (EVar "path")) (EListLit)) (EVar "token")) (arm (PCon "Names" (PVar "target")) () (EApp (EVar "Declares") (EApp (EApp (EVar "withTwin") (EVar "snapshot")) (EVar "target")))) (arm (PCon "OneOf" PWild (PVar "targets")) () (EApp (EVar "Declares") (EApp (EApp (EApp (EApp (EVar "ofRecord") (EVar "snapshot")) (EVar "path")) (EApp (EApp (EVar "readAt") (EVar "asked")) (EFieldAccess (EVar "token") "tkLoc"))) (EVar "targets")))) (arm PWild () (EMatch (EApp (EApp (EVar "fileNameAt") (EFieldAccess (EVar "asked") "asText")) (EVar "token")) (arm (PCon "Some" (PVar "name")) () (EApp (EVar "OfFile") (EVar "name"))) (arm (PCon "None") () (EMatch (EApp (EVar "importedModule") (EVar "asked")) (arm (PCon "Some" (PVar "source")) () (EApp (EVar "OfModule") (EVar "source"))) (arm (PCon "None") () (EVar "NoMeaning"))))))))))
(DTypeSig false "readAt" (TyFun (TyCon "Asked") (TyFun (TyCon "Loc") (TyApp (TyCon "Option") (TyCon "RecordType")))))
(DFunDef false "readAt" ((PVar "asked") (PVar "loc")) (EApp (EApp (EVar "findMap") (ELam ((PTuple (PVar "at") (PVar "record"))) (EIf (EBinOp "==" (EVar "at") (EVar "loc")) (EApp (EVar "Some") (EVar "record")) (EVar "None")))) (EFieldAccess (EVar "asked") "asReads")))
(DTypeSig false "ofRecord" (TyFun (TyCon "Snapshot") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "RecordType")) (TyFun (TyApp (TyCon "List") (TyCon "Target")) (TyApp (TyCon "List") (TyCon "Target")))))))
(DFunDef false "ofRecord" (PWild PWild (PCon "None") (PVar "targets")) (EVar "targets"))
(DFunDef false "ofRecord" ((PVar "snapshot") (PVar "path") (PCon "Some" (PVar "record")) (PVar "targets")) (EMatch (EApp (EApp (EMethodRef "filter") (EApp (EApp (EApp (EVar "isOfRecord") (EVar "snapshot")) (EVar "path")) (EVar "record"))) (EVar "targets")) (arm (PList) () (EVar "targets")) (arm (PVar "own") () (EVar "own"))))
(DTypeSig false "isOfRecord" (TyFun (TyCon "Snapshot") (TyFun (TyCon "String") (TyFun (TyCon "RecordType") (TyFun (TyCon "Target") (TyCon "Bool"))))))
(DFunDef false "isOfRecord" ((PVar "snapshot") (PVar "path") (PVar "record") (PVar "target")) (EBlock (DoLet false false (PVar "fields") (EApp (EApp (EMethodRef "map") (ELam ((PVar "s")) (EFieldAccess (EVar "s") "syOrdinal"))) (EApp (EApp (EApp (EVar "fieldsNamedBy") (EVar "snapshot")) (EVar "path")) (EVar "record")))) (DoExpr (EBinOp "||" (EApp (EMethodRef "isEmpty") (EVar "fields")) (EMatch (EVar "target") (arm (PCon "OfSymbol" (PVar "s")) () (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EFieldAccess (EVar "s") "syOrdinal")))) (EVar "fields"))) (arm (PCon "OfLocal" PWild PWild) () (EVar "False")))))))
(DTypeSig false "importedModule" (TyFun (TyCon "Asked") (TyApp (TyCon "Option") (TyCon "Source"))))
(DFunDef false "importedModule" ((PVar "asked")) (EIf (EFieldAccess (EFieldAccess (EVar "asked") "asToken") "tkPath") (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EApp (EVar "codeTokens") (EFieldAccess (EVar "asked") "asText")) (EApp (EMethodRef "filter") (ELam ((PVar "t")) (EBinOp "&&" (EFieldAccess (EVar "t") "tkPath") (EBinOp "==" (EApp (EVar "locLine") (EFieldAccess (EVar "t") "tkLoc")) (EApp (EVar "locLine") (EFieldAccess (EFieldAccess (EVar "asked") "asToken") "tkLoc"))))))) (EApp (EApp (EVar "moduleOfPath") (EVar "asked")) (EFieldAccess (EVar "asked") "asPath"))) (EApp (EMethodRef "map") (EVar "snd"))) (EVar "None")))
(DTypeSig false "moduleOfPath" (TyFun (TyCon "Asked") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Tok")) (TyApp (TyCon "Option") (TyTuple (TyCon "Tok") (TyCon "Source")))))))
(DFunDef false "moduleOfPath" ((PVar "asked") (PVar "file") (PVar "path")) (EBlock (DoLet false true (PVar "spelled") (ELam ((PVar "segments")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "last") (EVar "segments"))) (ELam ((PVar "end")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "moduleSource") (EFieldAccess (EVar "asked") "asSnapshot")) (EVar "file")) (EApp (EApp (EVar "join") (ELit (LString "."))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "t")) (EFieldAccess (EVar "t") "tkText"))) (EVar "segments"))))) (ELam ((PVar "source")) (EApp (EVar "Some") (ETuple (EVar "end") (EVar "source"))))))))) (DoExpr (EApp (EApp (EMethodRef "orElse") (EApp (EVar "spelled") (EVar "path"))) (EApp (EVar "spelled") (EApp (EApp (EVar "dropEnd") (ELit (LInt 1))) (EVar "path")))))))
(DTypeSig false "importsOf" (TyFun (TyCon "Asked") (TyFun (TyCon "Source") (TyApp (TyCon "List") (TyCon "Site")))))
(DFunDef false "importsOf" ((PVar "asked") (PVar "source")) (EBlock (DoLet false false (PVar "name") (EApp (EApp (EVar "optionOr") (EFieldAccess (EVar "source") "scModule")) (EApp (EVar "last") (EApp (EApp (EVar "split") (ELit (LString "."))) (EFieldAccess (EVar "source") "scModule"))))) (DoExpr (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "file")) (EIf (EApp (EApp (EVar "contains") (EVar "name")) (EFieldAccess (EVar "file") "scText")) (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EApp (EVar "codeTokens") (EFieldAccess (EVar "file") "scText")) (EApp (EMethodRef "filter") (ELam ((PVar "t")) (EFieldAccess (EVar "t") "tkPath")))) (EApp (EVar "groupBy") (ELam ((PVar "a") (PVar "b")) (EBinOp "==" (EApp (EVar "locLine") (EFieldAccess (EVar "a") "tkLoc")) (EApp (EVar "locLine") (EFieldAccess (EVar "b") "tkLoc")))))) (EApp (EMethodRef "filterMap") (ELam ((PVar "path")) (EApp (EApp (EApp (EVar "moduleOfPath") (EVar "asked")) (EFieldAccess (EVar "file") "scPath")) (EVar "path"))))) (EApp (EMethodRef "filter") (ELam ((PTuple PWild (PVar "named"))) (EBinOp "==" (EFieldAccess (EVar "named") "scPath") (EFieldAccess (EVar "source") "scPath"))))) (EApp (EMethodRef "map") (ELam ((PTuple (PVar "end") PWild)) (EApp (EApp (EVar "Site") (EFieldAccess (EVar "file") "scPath")) (EFieldAccess (EVar "end") "tkLoc"))))) (EListLit)))) (EApp (EVar "projectSources") (EFieldAccess (EVar "asked") "asSnapshot"))))))
(DTypeSig true "definitionSites" (TyFun (TyCon "Asked") (TyApp (TyCon "List") (TyCon "Site"))))
(DFunDef false "definitionSites" ((PVar "asked")) (EMatch (EApp (EVar "meaningOf") (EVar "asked")) (arm (PCon "Declares" (PVar "targets")) () (EBlock (DoLet false false (PVar "sites") (EApp (EVar "ordered") (EApp (EApp (EMethodRef "filterMap") (EApp (EVar "definitionSite") (EFieldAccess (EVar "asked") "asSnapshot"))) (EVar "targets")))) (DoExpr (EIf (EBinOp "==" (EApp (EApp (EMethodRef "map") (EVar "siteOrder")) (EVar "sites")) (EListLit (EApp (EVar "siteOrder") (EApp (EApp (EVar "Site") (EFieldAccess (EVar "asked") "asPath")) (EFieldAccess (EFieldAccess (EVar "asked") "asToken") "tkLoc"))))) (EMatch (EApp (EApp (EApp (EVar "punnedFields") (EFieldAccess (EVar "asked") "asSnapshot")) (EFieldAccess (EVar "asked") "asPath")) (EFieldAccess (EVar "asked") "asToken")) (arm (PList) () (EVar "sites")) (arm (PVar "fields") () (EApp (EApp (EMethodRef "filterMap") (EBinOp "<<" (EApp (EVar "definitionSite") (EFieldAccess (EVar "asked") "asSnapshot")) (EVar "OfSymbol"))) (EVar "fields")))) (EVar "sites"))))) (arm (PCon "OfFile" (PVar "name")) () (EApp (EApp (EMethodRef "map") (EApp (EVar "Site") (EFieldAccess (EVar "asked") "asPath"))) (EFieldAccess (EVar "name") "fnBound"))) (arm (PCon "OfModule" (PVar "source")) () (EListLit (EApp (EApp (EVar "Site") (EFieldAccess (EVar "source") "scPath")) (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (ELit (LString ""))) (ELit (LInt 1))) (ELit (LInt 0))) (ELit (LInt 1))) (ELit (LInt 0)))))) (arm (PCon "NoMeaning") () (EListLit))))
(DTypeSig true "renameTarget" (TyFun (TyCon "Asked") (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "Option") (TyCon "String"))) (TyTuple (TyCon "Snapshot") (TyCon "Target")))))
(DFunDef false "renameTarget" ((PVar "asked")) (EBlock (DoLet false false (PRec "Asked" ((rf "asSnapshot" (PVar "snapshot")) (rf "asPath" (PVar "path")) (rf "asToken" (PVar "token"))) true) (EVar "asked")) (DoLet false true (PVar "aliased") (ELam ((PVar "target")) (EApp (EVar "Err") (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "it is the name an import gives `")) (EApp (EVar "$core.display") (EApp (EVar "nameOf") (EVar "target")))) (ELit (LString "` here, which only this import says: change it by hand, or rename `"))) (EApp (EVar "$core.display") (EApp (EVar "nameOf") (EVar "target")))) (ELit (LString "` where that is written"))))))) (DoLet false true (PVar "named") (ELam ((PVar "target")) (EIf (EBinOp "==" (EApp (EVar "nameOf") (EVar "target")) (EFieldAccess (EVar "token") "tkText")) (EApp (EVar "Ok") (ETuple (EVar "snapshot") (EVar "target"))) (EApp (EVar "aliased") (EVar "target"))))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "targetAt") (EVar "snapshot")) (EVar "path")) (EListLit)) (EVar "token")) (arm (PCon "Names" (PVar "target")) () (EApp (EVar "named") (EVar "target"))) (arm (PCon "OneOf" (PVar "why") (PVar "targets")) () (EBlock (DoLet false false (PVar "read") (EApp (EApp (EApp (EApp (EVar "ofRecord") (EVar "snapshot")) (EVar "path")) (EApp (EApp (EVar "readAt") (EVar "asked")) (EFieldAccess (EVar "token") "tkLoc"))) (EVar "targets"))) (DoExpr (EMatch (EVar "read") (arm (PList (PVar "target")) () (EApp (EVar "named") (EVar "target"))) (arm PWild () (EApp (EVar "Err") (EApp (EVar "Some") (EVar "why")))))))) (arm (PCon "Unbound" PWild) () (EApp (EVar "Err") (EApp (EVar "Some") (ELit (LString "it has no declaration that is known"))))) (arm (PCon "NoName") () (EMatch (EApp (EApp (EVar "fileNameAt") (EFieldAccess (EVar "asked") "asText")) (EVar "token")) (arm (PCon "Some" PWild) () (EApp (EVar "Err") (EApp (EVar "Some") (ELit (LString "it is a type variable or the qualifier of an import, which no declaration makes"))))) (arm (PCon "None") ((GBool (EFieldAccess (EVar "token") "tkPath"))) (EApp (EVar "Err") (EApp (EVar "Some") (ELit (LString "it is a part of a module's name, which is the name of a file"))))) (arm (PCon "None") () (EApp (EVar "Err") (EVar "None")))))))))
(DTypeSig true "describedAt" (TyFun (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "String")))) (TyFun (TyCon "Asked") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "describedAt" ((PVar "docsAbove") (PVar "asked")) (EBlock (DoLet false false (PVar "targets") (EMatch (EApp (EVar "meaningOf") (EVar "asked")) (arm (PCon "Declares" (PVar "ts")) () (EVar "ts")) (arm PWild () (EListLit)))) (DoLet false false (PVar "site") (EBinOp "<<" (EApp (EMethodRef "map") (EVar "siteOrder")) (EApp (EVar "definitionSite") (EFieldAccess (EVar "asked") "asSnapshot")))) (DoLet false true (PVar "symbol") (ELam ((PVar "target")) (EMatch (EVar "target") (arm (PCon "OfSymbol" (PVar "s")) () (EApp (EVar "Some") (EVar "s"))) (arm (PCon "OfLocal" PWild PWild) () (EVar "None"))))) (DoExpr (EMatch (EApp (EApp (EVar "uniqueOn") (EVar "site")) (EVar "targets")) (arm (PList (PVar "only")) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "symbol") (EVar "only"))) (ELam ((PVar "s")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "head") (EApp (EApp (EApp (EVar "detailsOf") (EVar "docsAbove")) (EFieldAccess (EVar "asked") "asSnapshot")) (EListLit (EVar "s"))))) (ELam ((PVar "detail")) (ELet false (PVar "text") (EMatch (EFieldAccess (EVar "s") "syKind") (arm (PCon "KindField") () (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EVar "lineAt") (EFieldAccess (EVar "asked") "asSnapshot")) (EFieldAccess (EVar "detail") "dtSite")) (EApp (EVar "optionOr") (ELit (LString "")))) (EApp (EVar "S.drop") (EApp (EVar "columnOf") (EFieldAccess (EVar "detail") "dtSite")))) (EVar "fieldText"))) (arm (PCon "KindValue") ((GBool (EApp (EVar "not") (EApp (EApp (EVar "isSigned") (EFieldAccess (EVar "s") "syName")) (EFieldAccess (EVar "detail") "dtSignature"))))) (ELit (LString ""))) (arm PWild () (EApp (EVar "dropModifiers") (EFieldAccess (EVar "detail") "dtSignature")))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "text") (ELit (LString ""))) (EBinOp "==" (EFieldAccess (EVar "detail") "dtDoc") (ELit (LString "")))) (EVar "None") (EApp (EVar "Some") (ETuple (EVar "text") (EFieldAccess (EVar "detail") "dtDoc")))))))))) (arm PWild () (EVar "None"))))))
(DTypeSig false "isSigned" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "isSigned" ((PVar "name") (PVar "text")) (EMatch (EApp (EApp (EVar "stripPrefix") (EVar "name")) (EApp (EVar "dropModifiers") (EVar "text"))) (arm (PCon "Some" (PVar "rest")) () (EApp (EVar "isSome") (EApp (EApp (EVar "stripPrefix") (ELit (LString ":"))) (EApp (EVar "trim") (EVar "rest"))))) (arm (PCon "None") () (EApp (EVar "isSome") (EApp (EApp (EVar "stripPrefix") (ELit (LString "extern"))) (EVar "text"))))))
(DTypeSig false "columnOf" (TyFun (TyCon "Site") (TyCon "Int")))
(DFunDef false "columnOf" ((PCon "Site" PWild (PCon "Loc" PWild PWild (PVar "col") PWild PWild))) (EVar "col"))
(DTypeSig false "fieldText" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "fieldText" ((PVar "line")) (ELetGroup ((lgb "go" (clause (PWild (PList) (PVar "taken")) (EApp (EVar "S.fromChars") (EApp (EVar "reverse") (EVar "taken")))) (clause ((PVar "depth") (PCons (PVar "c") (PVar "rest")) (PVar "taken")) (EIf (EBinOp "&&" (EBinOp "==" (EVar "depth") (ELit (LInt 0))) (EBinOp "||" (EBinOp "==" (EVar "c") (ELit (LChar ","))) (EBinOp "==" (EVar "c") (ELit (LChar "}"))))) (EApp (EVar "S.fromChars") (EApp (EVar "reverse") (EVar "taken"))) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "c") (ELit (LChar "("))) (EBinOp "==" (EVar "c") (ELit (LChar "{")))) (EBinOp "==" (EVar "c") (ELit (LChar "<")))) (EBinOp "==" (EVar "c") (ELit (LChar "[")))) (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "depth") (ELit (LInt 1)))) (EVar "rest")) (EBinOp "::" (EVar "c") (EVar "taken"))) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "c") (ELit (LChar ")"))) (EBinOp "==" (EVar "c") (ELit (LChar "}")))) (EBinOp "&&" (EBinOp "==" (EVar "c") (ELit (LChar ">"))) (EApp (EVar "not") (EApp (EVar "isArrow") (EVar "taken"))))) (EBinOp "==" (EVar "c") (ELit (LChar "]")))) (EApp (EApp (EApp (EVar "go") (EBinOp "-" (EVar "depth") (ELit (LInt 1)))) (EVar "rest")) (EBinOp "::" (EVar "c") (EVar "taken"))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "go") (EVar "depth")) (EVar "rest")) (EBinOp "::" (EVar "c") (EVar "taken"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (lgb "isArrow" (clause ((PCons (PLit (LChar "-")) PWild)) (EVar "True")) (clause (PWild) (EVar "False")))) (EApp (EVar "trim") (EApp (EApp (EApp (EVar "go") (ELit (LInt 0))) (EApp (EVar "S.chars") (EVar "line"))) (EListLit)))))
(DTypeSig false "dropModifiers" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "dropModifiers" ((PVar "text")) (EMatch (EApp (EApp (EVar "stripPrefix") (ELit (LString "public export"))) (EVar "text")) (arm (PCon "Some" (PVar "rest")) () (EApp (EVar "trim") (EVar "rest"))) (arm (PCon "None") () (EApp (EApp (EVar "optionOr") (EVar "text")) (EApp (EApp (EMethodRef "map") (EVar "trim")) (EApp (EApp (EVar "stripPrefix") (ELit (LString "export"))) (EVar "text")))))))
(DTypeSig true "referenceSites" (TyFun (TyCon "Bool") (TyFun (TyCon "Asked") (TyApp (TyCon "List") (TyCon "Site")))))
(DFunDef false "referenceSites" ((PVar "withDeclaration") (PVar "asked")) (EMatch (EApp (EVar "meaningOf") (EVar "asked")) (arm (PCon "Declares" (PVar "targets")) () (EBlock (DoLet false false (PVar "fields") (EBinOp "|>" (EApp (EApp (EApp (EVar "punnedFields") (EFieldAccess (EVar "asked") "asSnapshot")) (EFieldAccess (EVar "asked") "asPath")) (EFieldAccess (EVar "asked") "asToken")) (EApp (EMethodRef "map") (EVar "OfSymbol")))) (DoExpr (EApp (EVar "ordered") (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EVar "sitesOf") (EVar "withDeclaration")) (EVar "asked"))) (EBinOp "++" (EVar "targets") (EVar "fields"))))))) (arm (PCon "OfFile" (PVar "name")) () (EBlock (DoLet false false (PVar "places") (EIf (EVar "withDeclaration") (EFieldAccess (EVar "name") "fnWritten") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "loc")) (EApp (EVar "not") (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "loc")))) (EFieldAccess (EVar "name") "fnBound"))))) (EFieldAccess (EVar "name") "fnWritten")))) (DoExpr (EApp (EApp (EMethodRef "map") (EApp (EVar "Site") (EFieldAccess (EVar "asked") "asPath"))) (EVar "places"))))) (arm (PCon "OfModule" (PVar "source")) () (EApp (EApp (EVar "importsOf") (EVar "asked")) (EVar "source"))) (arm (PCon "NoMeaning") () (EListLit))))
(DTypeSig true "highlightSites" (TyFun (TyCon "Asked") (TyApp (TyCon "List") (TyCon "Site"))))
(DFunDef false "highlightSites" ((PVar "asked")) (EApp (EApp (EMethodRef "filter") (ELam ((PCon "Site" (PVar "path") PWild)) (EBinOp "==" (EVar "path") (EFieldAccess (EVar "asked") "asPath")))) (EApp (EApp (EVar "referenceSites") (EVar "True")) (EVar "asked"))))
(DTypeSig false "sitesOf" (TyFun (TyCon "Bool") (TyFun (TyCon "Asked") (TyFun (TyCon "Target") (TyApp (TyCon "List") (TyCon "Site"))))))
(DFunDef false "sitesOf" ((PVar "withDeclaration") (PVar "asked") (PVar "target")) (EBlock (DoLet false false (PVar "snapshot") (EFieldAccess (EVar "asked") "asSnapshot")) (DoLet false false (PVar "found") (EApp (EApp (EApp (EVar "references") (EVar "snapshot")) (EVar "withDeclaration")) (EVar "target"))) (DoLet false false (PVar "imports") (EFieldAccess (EVar "found") "rfImports")) (DoLet false false (PVar "isUse") (EMatch (EVar "target") (arm (PCon "OfLocal" PWild PWild) ((GBool (EApp (EVar "not") (EVar "withDeclaration")))) (EBinOp ">>" (EApp (EApp (EVar "isClauseHead") (EVar "snapshot")) (EApp (EApp (EVar "definitionSite") (EVar "snapshot")) (EVar "target"))) (EVar "not"))) (arm PWild () (ELam (PWild) (EVar "True"))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EApp (EMethodRef "filter") (EVar "isUse")) (EFieldAccess (EVar "found") "rfSites")) (EVar "imports")) (EApp (EApp (EMethodRef "filterMap") (EApp (EVar "importAlias") (EVar "snapshot"))) (EVar "imports"))) (EApp (EApp (EMethodRef "filter") (EApp (EApp (EVar "mayRead") (EVar "asked")) (EVar "target"))) (EFieldAccess (EVar "found") "rfPossible"))))))
(DTypeSig false "mayRead" (TyFun (TyCon "Asked") (TyFun (TyCon "Target") (TyFun (TyCon "Site") (TyCon "Bool")))))
(DFunDef false "mayRead" ((PVar "asked") (PVar "target") (PCon "Site" (PVar "path") (PVar "loc"))) (EBinOp "||" (EBinOp "/=" (EVar "path") (EFieldAccess (EVar "asked") "asPath")) (EApp (EApp (EApp (EVar "option") (EVar "True")) (ELam ((PVar "record")) (EApp (EApp (EApp (EApp (EVar "isOfRecord") (EFieldAccess (EVar "asked") "asSnapshot")) (EVar "path")) (EVar "record")) (EVar "target")))) (EApp (EApp (EVar "readAt") (EVar "asked")) (EVar "loc")))))
(DTypeSig false "isClauseHead" (TyFun (TyCon "Snapshot") (TyFun (TyApp (TyCon "Option") (TyCon "Site")) (TyFun (TyCon "Site") (TyCon "Bool")))))
(DFunDef false "isClauseHead" (PWild (PCon "None") PWild) (EVar "False"))
(DFunDef false "isClauseHead" ((PVar "snapshot") (PCon "Some" (PCon "Site" PWild (PVar "bound"))) (PCon "Site" (PVar "path") (PVar "loc"))) (EBlock (DoLet false false (PVar "col") (EApp (EVar "columnOf") (EApp (EApp (EVar "Site") (EVar "path")) (EVar "loc")))) (DoLet false true (PVar "row") (ELam ((PVar "site")) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "lineAt") (EVar "snapshot")) (EVar "site"))))) (DoLet false false (PVar "first") (EApp (EVar "row") (EApp (EApp (EVar "Site") (EVar "path")) (EVar "bound")))) (DoLet false false (PCon "Loc" PWild PWild PWild PWild (PVar "end")) (EVar "bound")) (DoLet false false (PVar "after") (EApp (EVar "trimLeft") (EApp (EApp (EVar "S.drop") (EVar "end")) (EVar "first")))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "col") (EApp (EVar "columnOf") (EApp (EApp (EVar "Site") (EVar "path")) (EVar "bound")))) (EBinOp ">" (EApp (EVar "locLine") (EVar "loc")) (EApp (EVar "locLine") (EVar "bound")))) (EBinOp "==" (EApp (EVar "trim") (EApp (EApp (EVar "S.take") (EVar "col")) (EApp (EVar "row") (EApp (EApp (EVar "Site") (EVar "path")) (EVar "loc"))))) (ELit (LString "")))) (EApp (EApp (EDictApp "elem") (EApp (EVar "trim") (EApp (EApp (EVar "S.take") (EVar "col")) (EVar "first")))) (EListLit (ELit (LString "")) (ELit (LString "let")) (ELit (LString "where"))))) (EApp (EVar "not") (EBinOp "||" (EApp (EApp (EVar "startsWith") (ELit (LString "<-"))) (EVar "after")) (EApp (EApp (EVar "startsWith") (ELit (LString "=>"))) (EVar "after"))))))))
(DTypeSig true "importedAs" (TyFun (TyCon "Asked") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "importedAs" ((PVar "asked")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "importAlias") (EFieldAccess (EVar "asked") "asSnapshot")) (EApp (EApp (EVar "Site") (EFieldAccess (EVar "asked") "asPath")) (EFieldAccess (EFieldAccess (EVar "asked") "asToken") "tkLoc")))) (ELam ((PVar "site")) (ELet false (PCon "Site" PWild (PCon "Loc" PWild PWild (PVar "start") PWild (PVar "end"))) (EVar "site") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "lineAt") (EFieldAccess (EVar "asked") "asSnapshot")) (EVar "site"))) (ELam ((PVar "row")) (EApp (EVar "Some") (EApp (EApp (EVar "S.take") (EBinOp "-" (EVar "end") (EVar "start"))) (EApp (EApp (EVar "S.drop") (EVar "start")) (EVar "row"))))))))))
(DTypeSig false "importAlias" (TyFun (TyCon "Snapshot") (TyFun (TyCon "Site") (TyApp (TyCon "Option") (TyCon "Site")))))
(DFunDef false "importAlias" ((PVar "snapshot") (PCon "Site" (PVar "path") (PCon "Loc" PWild (PVar "line") PWild PWild (PVar "end")))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "lineAt") (EVar "snapshot")) (EApp (EApp (EVar "Site") (EVar "path")) (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (ELit (LString ""))) (EVar "line")) (ELit (LInt 0))) (EVar "line")) (ELit (LInt 0)))))) (ELam ((PVar "row")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "stripPrefix") (ELit (LString " as "))) (EApp (EApp (EVar "S.drop") (EVar "end")) (EVar "row")))) (ELam ((PVar "rest")) (EApp (EVar "Some") (EApp (EApp (EVar "Site") (EVar "path")) (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (ELit (LString ""))) (EVar "line")) (EBinOp "+" (EVar "end") (ELit (LInt 4)))) (EVar "line")) (EBinOp "+" (EBinOp "+" (EVar "end") (ELit (LInt 4))) (EApp (EVar "S.length") (EApp (EVar "takeName") (EVar "rest"))))))))))))
(DTypeSig false "takeName" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "takeName" () (EBinOp "<<" (EBinOp "<<" (EVar "S.fromChars") (EApp (EVar "takeWhile") (EVar "isIdentChar"))) (EVar "S.chars")))
(DTypeSig true "askedPath" (TyFun (TyCon "Asked") (TyCon "String")))
(DFunDef false "askedPath" ((PVar "asked")) (EFieldAccess (EVar "asked") "asPath"))
(DTypeSig true "askedText" (TyFun (TyCon "Asked") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "askedText" ((PVar "asked")) (EApp (EVar "sourceText") (EFieldAccess (EVar "asked") "asSnapshot")))
