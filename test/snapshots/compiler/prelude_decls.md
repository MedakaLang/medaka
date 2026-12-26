# META
source_lines=351
stages=DESUGAR,MARK
# SOURCE
-- The prelude's desugared declarations as a file.
--
-- `PreludeDecls` holds the declarations `desugar` produced for `runtime.mdk`
-- and for `core.mdk`, with the binder ordinals each carries.  A reader that
-- takes the trees into a process whose binder counter stands elsewhere moves
-- them by one offset (`types.prelude_elab.relocDecls`): the first minted
-- ordinal of the run it holds less the file's, so each tree records where its
-- run starts and how long it is.  A tree that mints no binder records `0 0`;
-- a run that is not contiguous cannot be relocated by one offset and is never
-- written (`preludeDeclsOf`).
--
-- File grammar: the header line, then the counters line, then one line per
-- tree (runtime, then core), each one list of declarations.
--   (medaka-decls <version> (sources ((<path> <hash>) ...)) (compiler <id>)
--     (digest <hex>))
--   (counters <Nr> <B0r> <Nc> <B0c>)
-- The framing is `types.prelude_elab`'s: the digest is the SHA-256 of the bytes
-- after the header line, counters line included, and is checked before any of
-- them is decoded.  The body is taken off the bytes by the cursor readers of
-- `frontend.ast_codec`, never built as an `SExp`.

import frontend.ast.{Decl}
import frontend.ast_codec.{declsSExp, readDecls, decodeDecls}
import string as S
import support.sexp_value.{
  SExp(..), SexpError(..), atomInt, cursorAtEnd, cursorOf, cursorOffset,
  renderSExp
}
import types.interface_frame.{
  InterfaceFault(..), KeyGate, checkedFramed, failure, firstLine, framedFile,
  framedHeader, gated, keyFields, noGate, openHeaderLine, readKeyFields, refuse,
  renderFramedFault, sha256Hex, verifyDigest
}
import types.prelude_elab.{BinderRun(..), binderRunIs, binderSpan}
import types.prelude_interface.{InterfaceKey(..), interfaceKeyOf, keysMatch}

-- ── the value ───────────────────────────────────────────────────────────────

-- One text's declarations, with the count of the binder ordinals they minted
-- and the first of them.
public export data PreludeTree = PreludeTree {
  ptDecls : List Decl,
  ptBinders : Int,
  ptBase : Int,
}

public export data PreludeDecls = PreludeDecls {
  pdRuntime : PreludeTree,
  pdCore : PreludeTree,
}

treeOf : List Decl -> BinderRun -> PreludeTree
treeOf decls run = PreludeTree {
  ptDecls = decls,
  ptBinders = run.brCount,
  ptBase = run.brFirst,
}

treeRun : PreludeTree -> BinderRun
treeRun tree = BinderRun { brFirst = tree.ptBase, brCount = tree.ptBinders }

-- The value for the two trees, or why it cannot be written.
export
preludeDeclsOf : List Decl -> List Decl -> Result String PreludeDecls
preludeDeclsOf runtime core = match (binderSpan runtime, binderSpan core)
  (Some rr, Some cr) => Ok PreludeDecls {
    pdRuntime = treeOf runtime rr,
    pdCore = treeOf core cr,
  }
  (None, _) => Err "the binder ordinals of runtime.mdk are not one run"
  (_, None) => Err "the binder ordinals of core.mdk are not one run"

-- ── the file ────────────────────────────────────────────────────────────────

-- Distinct from every other framed file's version.
declsFormatVersion : Int
declsFormatVersion = 10

-- The key a decls file is validated against: the interface file's key with
-- this file's own format version.
export
declsKeyOf : InterfaceKey -> InterfaceKey
declsKeyOf key = InterfaceKey {
  ikFormat = declsFormatVersion,
  ikSources = key.ikSources,
  ikCompiler = key.ikCompiler,
}

countersNode : PreludeDecls -> SExp
countersNode pd = SList [
  SAtom "counters",
  SAtom (intToString pd.pdRuntime.ptBinders),
  SAtom (intToString pd.pdRuntime.ptBase),
  SAtom (intToString pd.pdCore.ptBinders),
  SAtom (intToString pd.pdCore.ptBase),
]

-- The whole file for [pd] under [key]; the key's own format field is not
-- written, the header always carries `declsFormatVersion`.
export
encodeDeclsFile : InterfaceKey -> PreludeDecls -> String
encodeDeclsFile key pd =
  let covered =
    "\{renderSExp (countersNode pd)}\n\{renderSExp (declsSExp pd.pdRuntime.ptDecls)}\n\{renderSExp (declsSExp pd.pdCore.ptDecls)}\n"
  framedFile "medaka-decls" declsFormatVersion (keyFields key) covered

export
renderDeclsFault : InterfaceFault -> String
renderDeclsFault fault =
  renderFramedFault "prelude declarations" declsFormatVersion fault

-- The key a file's header claims and the bytes its digest covers, after its
-- version, header and digest are checked, without decoding them.
export
readDeclsFramed : String -> Result InterfaceFault (InterfaceKey, String)
readDeclsFramed = readDeclsFramedGated noGate

-- `readDeclsFramed` for a file [gate] has to find fresh: a stale key is refused
-- before the digest is checked.
export
readDeclsFramedGated : KeyGate ->
  String ->
  Result InterfaceFault (InterfaceKey, String)
readDeclsFramedGated = checkedFramed "medaka-decls" declsFormatVersion

-- The key a file's header claims, after its version, header and digest are
-- checked, without decoding the body.
export
readDeclsKey : String -> Result InterfaceFault InterfaceKey
readDeclsKey text = map fst (readDeclsFramed text)

-- The value of a file, or why it is refused: the version first, then the
-- header, then the digest, then the counters line, then the body.  The key is
-- the one the header carries.
export
readDeclsFile : String -> Result InterfaceFault (InterfaceKey, PreludeDecls)
readDeclsFile text = do
  (key, covered) <- readDeclsFramed text
  pd <- decodeDeclsBody covered
  Ok (key, pd)

-- The value of the bytes a file's digest covers (`readDeclsFramed`): the
-- counters line, then the two trees.
export
decodeDeclsBody : String -> Result InterfaceFault PreludeDecls
decodeDeclsBody covered = do
  (node, rest) <- firstLine "counters" "no counters line" covered
  counters <- mapErr Malformed (countersOf node)
  decodeBody counters rest

-- The value of the bytes a file's digest covers when it is also one a reader
-- may seed from: its counters describe its trees.  The loader and `interface
-- verify` both decide acceptance here.
export
acceptedDeclsBody : String -> Result InterfaceFault PreludeDecls
acceptedDeclsBody covered = do
  pd <- decodeDeclsBody covered
  if describes pd then
    Ok pd
  else
    refuse "counters" "the binder counters disagree with the trees"

-- Whether each tree's minted binder ordinals are exactly the run its counters
-- claim, each once.  The digest covers the counters line, so only a writer that
-- lied passes the digest and fails here; a lie would shift every id minted after
-- the tree.
describes : PreludeDecls -> Bool
describes pd =
  binderRunIs (treeRun pd.pdRuntime) pd.pdRuntime.ptDecls
    && binderRunIs (treeRun pd.pdCore) pd.pdCore.ptDecls

-- The runs the counters line claims for the runtime and the core tree.
countersOf : SExp -> Result SexpError (BinderRun, BinderRun)
countersOf (SList [SAtom "counters", a, b, c, d]) = do
  rn <- atomInt "counters" a
  rb <- atomInt "counters" b
  cn <- atomInt "counters" c
  cb <- atomInt "counters" d
  Ok (
    BinderRun { brFirst = rb, brCount = rn },
    BinderRun { brFirst = cb, brCount = cn },
  )
countersOf _ = Err SexpError {
  seOffset = 0,
  sePath = "counters",
  seWhat = "expected a counters line of four numbers",
}

decodeBody : (BinderRun, BinderRun) ->
  String ->
  Result InterfaceFault PreludeDecls
decodeBody (rr, cr) body
  | negativeRun rr || negativeRun cr = refuse "counters" "a counter is negative"
  | otherwise =
    let cur = cursorOf body
    match readDecls cur
      Err e => failure e
      Ok runtime => match readDecls cur
        Err e => failure e
        Ok core =>
          if cursorAtEnd cur then
            Ok PreludeDecls {
              pdRuntime = treeOf runtime rr,
              pdCore = treeOf core cr,
            }
          else
            failure SexpError {
              seOffset = cursorOffset cur,
              sePath = "",
              seWhat = "trailing text after the core declarations",
            }

negativeRun : BinderRun -> Bool
negativeRun run = run.brFirst < 0 || run.brCount < 0

-- A library module's located parser output, before the loader rewrites any
-- imports, in three parts of which a reader takes one: its imports, its heads
-- (`frontend.decl_heads`, the imports among them) and the whole.  Parsing depends
-- only on the source bytes and the parser version.
--
--   (medaka-module-syntax <version> (sources ((<module> <hash>))) (compiler <id>)
--     (heads <bytes> <hex>) (whole <bytes> <hex>) (digest <hex>))
--   <imports>
--   <heads>
--   <whole>
--
-- Each part is one list of declarations on a line of its own.  The frame's digest
-- covers the imports line, and the header's `heads` and `whole` fields are the
-- byte offset each of the other two starts at, counted from the end of the
-- header line, and its digest.  So a reader cuts out, hashes and decodes the
-- part it takes and no other.
export
moduleDeclsTag : String
moduleDeclsTag = "medaka-module-syntax"

moduleDeclsVersion : Int
moduleDeclsVersion = 3

export
moduleDeclsKey : String -> String -> String -> InterfaceKey
moduleDeclsKey mid digest compiler =
  interfaceKeyOf moduleDeclsVersion [(mid, digest)] compiler

-- The part of a module's saved syntax a reader takes.
public export data SyntaxPart =
  -- its `import` declarations, in order
  | ImportsPart
  -- `frontend.decl_heads.moduleHeads` of the whole
  | HeadsPart
  | WholePart

-- The file of the three parts under [key]: [imports], [heads] and [whole], which
-- its one caller cuts from one parse (`driver.interface_files.savedSyntaxFile`).
export
encodeModuleDecls : InterfaceKey ->
  List Decl ->
  List Decl ->
  List Decl ->
  String
encodeModuleDecls key imports heads whole =
  let importsLine = partLine imports
  let headsLine = partLine heads
  let wholeLine = partLine whole
  let headsAt = S.byteLength importsLine
  let header =
    framedHeader
      moduleDeclsTag
      moduleDeclsVersion
      (keyFields key
        ++ [
          partField "heads" headsAt headsLine,
          partField "whole" (headsAt + S.byteLength headsLine) wholeLine,
        ])
      (sha256Hex importsLine)
  "\{renderSExp header}\n\{importsLine}\{headsLine}\{wholeLine}"

partLine : List Decl -> String
partLine decls = "\{renderSExp (declsSExp decls)}\n"

partField : String -> Int -> String -> SExp
partField name at covered =
  SList [SAtom name, SAtom (intToString at), SAtom (sha256Hex covered)]

-- The key the file [text] claims and [part] of its declarations.  The version
-- is checked first, then the header, then [gate] on the key, then the digest
-- of [part]: a file the gate calls stale has no part hashed or decoded.
export
readModulePart : SyntaxPart ->
  KeyGate ->
  String ->
  Result InterfaceFault (InterfaceKey, List Decl)
readModulePart part gate text = do
  (fields, digest, body) <- openHeaderLine
    moduleDeclsTag
    moduleDeclsVersion
    4
    text
  (key, parts) <- mapErr Malformed (readKeyFields moduleDeclsVersion fields)
  _ <- gated gate key
  (headsAt, headsDigest, wholeAt, wholeDigest) <- partsOf parts
  let end = S.byteLength text - body
  if headsAt < 0 || wholeAt < headsAt || end < wholeAt then
    refuse "header" "the parts do not lie in the file"
  else do
    let (from, to, claimed) = match part
      ImportsPart => (0, headsAt, digest)
      HeadsPart => (headsAt, wholeAt, headsDigest)
      WholePart => (wholeAt, end, wholeDigest)
    let covered = stringSliceBytes (body + from) (body + to) text
    _ <- verifyDigest claimed covered
    decls <- mapErr Malformed (decodeDecls covered)
    Ok (key, decls)

partsOf : List SExp -> Result InterfaceFault (Int, String, Int, String)
partsOf [SList [SAtom "heads", headsAt, SAtom headsDigest], SList [SAtom "whole", wholeAt, SAtom wholeDigest]] = mapErr
  Malformed
  (do
    h <- atomInt "header/heads" headsAt
    w <- atomInt "header/whole" wholeAt
    Ok (h, headsDigest, w, wholeDigest))
partsOf _ = refuse "header" "expected where the heads and the whole lie"

-- Every part of the file [text] read, for a verdict on the file and not on
-- the part one reader takes.
export
checkModuleParts : KeyGate -> String -> Result InterfaceFault Unit
checkModuleParts gate text = do
  _ <- readModulePart ImportsPart gate text
  _ <- readModulePart HeadsPart gate text
  _ <- readModulePart WholePart gate text
  Ok ()

export
readModuleDecls : KeyGate ->
  String ->
  Result InterfaceFault (InterfaceKey, List Decl)
readModuleDecls = readModulePart WholePart

-- A newer text of the same module is an ordinary parser-cache miss. A file
-- installed under another module's name is a misplaced artifact.
export
moduleDeclsGate : String -> String -> String -> KeyGate
moduleDeclsGate mid digest compiler key = match key.ikSources
  [(name, _)] if name == mid =>
    keysMatch (moduleDeclsKey mid digest compiler) key
  _ => Some "module"

export
renderModuleDeclsFault : InterfaceFault -> String
renderModuleDeclsFault =
  renderFramedFault "module declarations" moduleDeclsVersion
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" false))))
(DUse false (UseGroup ("frontend" "ast_codec") ((mem "declsSExp" false) (mem "readDecls" false) (mem "decodeDecls" false))))
(DUse false (UseAlias ("string") "S"))
(DUse false (UseGroup ("support" "sexp_value") ((mem "SExp" true) (mem "SexpError" true) (mem "atomInt" false) (mem "cursorAtEnd" false) (mem "cursorOf" false) (mem "cursorOffset" false) (mem "renderSExp" false))))
(DUse false (UseGroup ("types" "interface_frame") ((mem "InterfaceFault" true) (mem "KeyGate" false) (mem "checkedFramed" false) (mem "failure" false) (mem "firstLine" false) (mem "framedFile" false) (mem "framedHeader" false) (mem "gated" false) (mem "keyFields" false) (mem "noGate" false) (mem "openHeaderLine" false) (mem "readKeyFields" false) (mem "refuse" false) (mem "renderFramedFault" false) (mem "sha256Hex" false) (mem "verifyDigest" false))))
(DUse false (UseGroup ("types" "prelude_elab") ((mem "BinderRun" true) (mem "binderRunIs" false) (mem "binderSpan" false))))
(DUse false (UseGroup ("types" "prelude_interface") ((mem "InterfaceKey" true) (mem "interfaceKeyOf" false) (mem "keysMatch" false))))
(DData Public "PreludeTree" () ((variant "PreludeTree" (ConNamed (field "ptDecls" (TyApp (TyCon "List") (TyCon "Decl"))) (field "ptBinders" (TyCon "Int")) (field "ptBase" (TyCon "Int"))))) ())
(DData Public "PreludeDecls" () ((variant "PreludeDecls" (ConNamed (field "pdRuntime" (TyCon "PreludeTree")) (field "pdCore" (TyCon "PreludeTree"))))) ())
(DTypeSig false "treeOf" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "BinderRun") (TyCon "PreludeTree"))))
(DFunDef false "treeOf" ((PVar "decls") (PVar "run")) (ERecordCreate "PreludeTree" ((fa "ptDecls" (EVar "decls")) (fa "ptBinders" (EFieldAccess (EVar "run") "brCount")) (fa "ptBase" (EFieldAccess (EVar "run") "brFirst")))))
(DTypeSig false "treeRun" (TyFun (TyCon "PreludeTree") (TyCon "BinderRun")))
(DFunDef false "treeRun" ((PVar "tree")) (ERecordCreate "BinderRun" ((fa "brFirst" (EFieldAccess (EVar "tree") "ptBase")) (fa "brCount" (EFieldAccess (EVar "tree") "ptBinders")))))
(DTypeSig true "preludeDeclsOf" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "PreludeDecls")))))
(DFunDef false "preludeDeclsOf" ((PVar "runtime") (PVar "core")) (EMatch (ETuple (EApp (EVar "binderSpan") (EVar "runtime")) (EApp (EVar "binderSpan") (EVar "core"))) (arm (PTuple (PCon "Some" (PVar "rr")) (PCon "Some" (PVar "cr"))) () (EApp (EVar "Ok") (ERecordCreate "PreludeDecls" ((fa "pdRuntime" (EApp (EApp (EVar "treeOf") (EVar "runtime")) (EVar "rr"))) (fa "pdCore" (EApp (EApp (EVar "treeOf") (EVar "core")) (EVar "cr"))))))) (arm (PTuple (PCon "None") PWild) () (EApp (EVar "Err") (ELit (LString "the binder ordinals of runtime.mdk are not one run")))) (arm (PTuple PWild (PCon "None")) () (EApp (EVar "Err") (ELit (LString "the binder ordinals of core.mdk are not one run"))))))
(DTypeSig false "declsFormatVersion" (TyCon "Int"))
(DFunDef false "declsFormatVersion" () (ELit (LInt 10)))
(DTypeSig true "declsKeyOf" (TyFun (TyCon "InterfaceKey") (TyCon "InterfaceKey")))
(DFunDef false "declsKeyOf" ((PVar "key")) (ERecordCreate "InterfaceKey" ((fa "ikFormat" (EVar "declsFormatVersion")) (fa "ikSources" (EFieldAccess (EVar "key") "ikSources")) (fa "ikCompiler" (EFieldAccess (EVar "key") "ikCompiler")))))
(DTypeSig false "countersNode" (TyFun (TyCon "PreludeDecls") (TyCon "SExp")))
(DFunDef false "countersNode" ((PVar "pd")) (EApp (EVar "SList") (EListLit (EApp (EVar "SAtom") (ELit (LString "counters"))) (EApp (EVar "SAtom") (EApp (EVar "intToString") (EFieldAccess (EFieldAccess (EVar "pd") "pdRuntime") "ptBinders"))) (EApp (EVar "SAtom") (EApp (EVar "intToString") (EFieldAccess (EFieldAccess (EVar "pd") "pdRuntime") "ptBase"))) (EApp (EVar "SAtom") (EApp (EVar "intToString") (EFieldAccess (EFieldAccess (EVar "pd") "pdCore") "ptBinders"))) (EApp (EVar "SAtom") (EApp (EVar "intToString") (EFieldAccess (EFieldAccess (EVar "pd") "pdCore") "ptBase"))))))
(DTypeSig true "encodeDeclsFile" (TyFun (TyCon "InterfaceKey") (TyFun (TyCon "PreludeDecls") (TyCon "String"))))
(DFunDef false "encodeDeclsFile" ((PVar "key") (PVar "pd")) (EBlock (DoLet false false (PVar "covered") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "renderSExp") (EApp (EVar "countersNode") (EVar "pd"))))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EApp (EVar "renderSExp") (EApp (EVar "declsSExp") (EFieldAccess (EFieldAccess (EVar "pd") "pdRuntime") "ptDecls"))))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EApp (EVar "renderSExp") (EApp (EVar "declsSExp") (EFieldAccess (EFieldAccess (EVar "pd") "pdCore") "ptDecls"))))) (ELit (LString "\n")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "framedFile") (ELit (LString "medaka-decls"))) (EVar "declsFormatVersion")) (EApp (EVar "keyFields") (EVar "key"))) (EVar "covered")))))
(DTypeSig true "renderDeclsFault" (TyFun (TyCon "InterfaceFault") (TyCon "String")))
(DFunDef false "renderDeclsFault" ((PVar "fault")) (EApp (EApp (EApp (EVar "renderFramedFault") (ELit (LString "prelude declarations"))) (EVar "declsFormatVersion")) (EVar "fault")))
(DTypeSig true "readDeclsFramed" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "InterfaceFault")) (TyTuple (TyCon "InterfaceKey") (TyCon "String")))))
(DFunDef false "readDeclsFramed" () (EApp (EVar "readDeclsFramedGated") (EVar "noGate")))
(DTypeSig true "readDeclsFramedGated" (TyFun (TyCon "KeyGate") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "InterfaceFault")) (TyTuple (TyCon "InterfaceKey") (TyCon "String"))))))
(DFunDef false "readDeclsFramedGated" () (EApp (EApp (EVar "checkedFramed") (ELit (LString "medaka-decls"))) (EVar "declsFormatVersion")))
(DTypeSig true "readDeclsKey" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "InterfaceFault")) (TyCon "InterfaceKey"))))
(DFunDef false "readDeclsKey" ((PVar "text")) (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EVar "readDeclsFramed") (EVar "text"))))
(DTypeSig true "readDeclsFile" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "InterfaceFault")) (TyTuple (TyCon "InterfaceKey") (TyCon "PreludeDecls")))))
(DFunDef false "readDeclsFile" ((PVar "text")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readDeclsFramed") (EVar "text"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "key") (PVar "covered")) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "decodeDeclsBody") (EVar "covered"))) (ELam ((PVar "pd")) (EApp (EVar "Ok") (ETuple (EVar "key") (EVar "pd"))))))))))
(DTypeSig true "decodeDeclsBody" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "InterfaceFault")) (TyCon "PreludeDecls"))))
(DFunDef false "decodeDeclsBody" ((PVar "covered")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "firstLine") (ELit (LString "counters"))) (ELit (LString "no counters line"))) (EVar "covered"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "node") (PVar "rest")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "Malformed")) (EApp (EVar "countersOf") (EVar "node")))) (ELam ((PVar "counters")) (EApp (EApp (EVar "decodeBody") (EVar "counters")) (EVar "rest")))))))))
(DTypeSig true "acceptedDeclsBody" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "InterfaceFault")) (TyCon "PreludeDecls"))))
(DFunDef false "acceptedDeclsBody" ((PVar "covered")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "decodeDeclsBody") (EVar "covered"))) (ELam ((PVar "pd")) (EIf (EApp (EVar "describes") (EVar "pd")) (EApp (EVar "Ok") (EVar "pd")) (EApp (EApp (EVar "refuse") (ELit (LString "counters"))) (ELit (LString "the binder counters disagree with the trees")))))))
(DTypeSig false "describes" (TyFun (TyCon "PreludeDecls") (TyCon "Bool")))
(DFunDef false "describes" ((PVar "pd")) (EBinOp "&&" (EApp (EApp (EVar "binderRunIs") (EApp (EVar "treeRun") (EFieldAccess (EVar "pd") "pdRuntime"))) (EFieldAccess (EFieldAccess (EVar "pd") "pdRuntime") "ptDecls")) (EApp (EApp (EVar "binderRunIs") (EApp (EVar "treeRun") (EFieldAccess (EVar "pd") "pdCore"))) (EFieldAccess (EFieldAccess (EVar "pd") "pdCore") "ptDecls"))))
(DTypeSig false "countersOf" (TyFun (TyCon "SExp") (TyApp (TyApp (TyCon "Result") (TyCon "SexpError")) (TyTuple (TyCon "BinderRun") (TyCon "BinderRun")))))
(DFunDef false "countersOf" ((PCon "SList" (PList (PCon "SAtom" (PLit (LString "counters"))) (PVar "a") (PVar "b") (PVar "c") (PVar "d")))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "atomInt") (ELit (LString "counters"))) (EVar "a"))) (ELam ((PVar "rn")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "atomInt") (ELit (LString "counters"))) (EVar "b"))) (ELam ((PVar "rb")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "atomInt") (ELit (LString "counters"))) (EVar "c"))) (ELam ((PVar "cn")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "atomInt") (ELit (LString "counters"))) (EVar "d"))) (ELam ((PVar "cb")) (EApp (EVar "Ok") (ETuple (ERecordCreate "BinderRun" ((fa "brFirst" (EVar "rb")) (fa "brCount" (EVar "rn")))) (ERecordCreate "BinderRun" ((fa "brFirst" (EVar "cb")) (fa "brCount" (EVar "cn")))))))))))))))
(DFunDef false "countersOf" (PWild) (EApp (EVar "Err") (ERecordCreate "SexpError" ((fa "seOffset" (ELit (LInt 0))) (fa "sePath" (ELit (LString "counters"))) (fa "seWhat" (ELit (LString "expected a counters line of four numbers")))))))
(DTypeSig false "decodeBody" (TyFun (TyTuple (TyCon "BinderRun") (TyCon "BinderRun")) (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "InterfaceFault")) (TyCon "PreludeDecls")))))
(DFunDef false "decodeBody" ((PTuple (PVar "rr") (PVar "cr")) (PVar "body")) (EIf (EBinOp "||" (EApp (EVar "negativeRun") (EVar "rr")) (EApp (EVar "negativeRun") (EVar "cr"))) (EApp (EApp (EVar "refuse") (ELit (LString "counters"))) (ELit (LString "a counter is negative"))) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "cur") (EApp (EVar "cursorOf") (EVar "body"))) (DoExpr (EMatch (EApp (EVar "readDecls") (EVar "cur")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "failure") (EVar "e"))) (arm (PCon "Ok" (PVar "runtime")) () (EMatch (EApp (EVar "readDecls") (EVar "cur")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "failure") (EVar "e"))) (arm (PCon "Ok" (PVar "core")) () (EIf (EApp (EVar "cursorAtEnd") (EVar "cur")) (EApp (EVar "Ok") (ERecordCreate "PreludeDecls" ((fa "pdRuntime" (EApp (EApp (EVar "treeOf") (EVar "runtime")) (EVar "rr"))) (fa "pdCore" (EApp (EApp (EVar "treeOf") (EVar "core")) (EVar "cr")))))) (EApp (EVar "failure") (ERecordCreate "SexpError" ((fa "seOffset" (EApp (EVar "cursorOffset") (EVar "cur"))) (fa "sePath" (ELit (LString ""))) (fa "seWhat" (ELit (LString "trailing text after the core declarations"))))))))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "negativeRun" (TyFun (TyCon "BinderRun") (TyCon "Bool")))
(DFunDef false "negativeRun" ((PVar "run")) (EBinOp "||" (EBinOp "<" (EFieldAccess (EVar "run") "brFirst") (ELit (LInt 0))) (EBinOp "<" (EFieldAccess (EVar "run") "brCount") (ELit (LInt 0)))))
(DTypeSig true "moduleDeclsTag" (TyCon "String"))
(DFunDef false "moduleDeclsTag" () (ELit (LString "medaka-module-syntax")))
(DTypeSig false "moduleDeclsVersion" (TyCon "Int"))
(DFunDef false "moduleDeclsVersion" () (ELit (LInt 3)))
(DTypeSig true "moduleDeclsKey" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "InterfaceKey")))))
(DFunDef false "moduleDeclsKey" ((PVar "mid") (PVar "digest") (PVar "compiler")) (EApp (EApp (EApp (EVar "interfaceKeyOf") (EVar "moduleDeclsVersion")) (EListLit (ETuple (EVar "mid") (EVar "digest")))) (EVar "compiler")))
(DData Public "SyntaxPart" () ((variant "ImportsPart" (ConPos)) (variant "HeadsPart" (ConPos)) (variant "WholePart" (ConPos))) ())
(DTypeSig true "encodeModuleDecls" (TyFun (TyCon "InterfaceKey") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "String"))))))
(DFunDef false "encodeModuleDecls" ((PVar "key") (PVar "imports") (PVar "heads") (PVar "whole")) (EBlock (DoLet false false (PVar "importsLine") (EApp (EVar "partLine") (EVar "imports"))) (DoLet false false (PVar "headsLine") (EApp (EVar "partLine") (EVar "heads"))) (DoLet false false (PVar "wholeLine") (EApp (EVar "partLine") (EVar "whole"))) (DoLet false false (PVar "headsAt") (EApp (EVar "S.byteLength") (EVar "importsLine"))) (DoLet false false (PVar "header") (EApp (EApp (EApp (EApp (EVar "framedHeader") (EVar "moduleDeclsTag")) (EVar "moduleDeclsVersion")) (EBinOp "++" (EApp (EVar "keyFields") (EVar "key")) (EListLit (EApp (EApp (EApp (EVar "partField") (ELit (LString "heads"))) (EVar "headsAt")) (EVar "headsLine")) (EApp (EApp (EApp (EVar "partField") (ELit (LString "whole"))) (EBinOp "+" (EVar "headsAt") (EApp (EVar "S.byteLength") (EVar "headsLine")))) (EVar "wholeLine"))))) (EApp (EVar "sha256Hex") (EVar "importsLine")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "renderSExp") (EVar "header")))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EVar "importsLine"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "headsLine"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "wholeLine"))) (ELit (LString ""))))))
(DTypeSig false "partLine" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "String")))
(DFunDef false "partLine" ((PVar "decls")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "renderSExp") (EApp (EVar "declsSExp") (EVar "decls"))))) (ELit (LString "\n"))))
(DTypeSig false "partField" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "SExp")))))
(DFunDef false "partField" ((PVar "name") (PVar "at") (PVar "covered")) (EApp (EVar "SList") (EListLit (EApp (EVar "SAtom") (EVar "name")) (EApp (EVar "SAtom") (EApp (EVar "intToString") (EVar "at"))) (EApp (EVar "SAtom") (EApp (EVar "sha256Hex") (EVar "covered"))))))
(DTypeSig true "readModulePart" (TyFun (TyCon "SyntaxPart") (TyFun (TyCon "KeyGate") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "InterfaceFault")) (TyTuple (TyCon "InterfaceKey") (TyApp (TyCon "List") (TyCon "Decl"))))))))
(DFunDef false "readModulePart" ((PVar "part") (PVar "gate") (PVar "text")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "openHeaderLine") (EVar "moduleDeclsTag")) (EVar "moduleDeclsVersion")) (ELit (LInt 4))) (EVar "text"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "fields") (PVar "digest") (PVar "body")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "Malformed")) (EApp (EApp (EVar "readKeyFields") (EVar "moduleDeclsVersion")) (EVar "fields")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "key") (PVar "parts")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "gated") (EVar "gate")) (EVar "key"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "partsOf") (EVar "parts"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "headsAt") (PVar "headsDigest") (PVar "wholeAt") (PVar "wholeDigest")) () (ELet false (PVar "end") (EBinOp "-" (EApp (EVar "S.byteLength") (EVar "text")) (EVar "body")) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "<" (EVar "headsAt") (ELit (LInt 0))) (EBinOp "<" (EVar "wholeAt") (EVar "headsAt"))) (EBinOp "<" (EVar "end") (EVar "wholeAt"))) (EApp (EApp (EVar "refuse") (ELit (LString "header"))) (ELit (LString "the parts do not lie in the file"))) (ELet false (PTuple (PVar "from") (PVar "to") (PVar "claimed")) (EMatch (EVar "part") (arm (PCon "ImportsPart") () (ETuple (ELit (LInt 0)) (EVar "headsAt") (EVar "digest"))) (arm (PCon "HeadsPart") () (ETuple (EVar "headsAt") (EVar "wholeAt") (EVar "headsDigest"))) (arm (PCon "WholePart") () (ETuple (EVar "wholeAt") (EVar "end") (EVar "wholeDigest")))) (ELet false (PVar "covered") (EApp (EApp (EApp (EVar "stringSliceBytes") (EBinOp "+" (EVar "body") (EVar "from"))) (EBinOp "+" (EVar "body") (EVar "to"))) (EVar "text")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "verifyDigest") (EVar "claimed")) (EVar "covered"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "Malformed")) (EApp (EVar "decodeDecls") (EVar "covered")))) (ELam ((PVar "decls")) (EApp (EVar "Ok") (ETuple (EVar "key") (EVar "decls"))))))))))))))))))))))))))
(DTypeSig false "partsOf" (TyFun (TyApp (TyCon "List") (TyCon "SExp")) (TyApp (TyApp (TyCon "Result") (TyCon "InterfaceFault")) (TyTuple (TyCon "Int") (TyCon "String") (TyCon "Int") (TyCon "String")))))
(DFunDef false "partsOf" ((PList (PCon "SList" (PList (PCon "SAtom" (PLit (LString "heads"))) (PVar "headsAt") (PCon "SAtom" (PVar "headsDigest")))) (PCon "SList" (PList (PCon "SAtom" (PLit (LString "whole"))) (PVar "wholeAt") (PCon "SAtom" (PVar "wholeDigest")))))) (EApp (EApp (EVar "mapErr") (EVar "Malformed")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "atomInt") (ELit (LString "header/heads"))) (EVar "headsAt"))) (ELam ((PVar "h")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "atomInt") (ELit (LString "header/whole"))) (EVar "wholeAt"))) (ELam ((PVar "w")) (EApp (EVar "Ok") (ETuple (EVar "h") (EVar "headsDigest") (EVar "w") (EVar "wholeDigest")))))))))
(DFunDef false "partsOf" (PWild) (EApp (EApp (EVar "refuse") (ELit (LString "header"))) (ELit (LString "expected where the heads and the whole lie"))))
(DTypeSig true "checkModuleParts" (TyFun (TyCon "KeyGate") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "InterfaceFault")) (TyCon "Unit")))))
(DFunDef false "checkModuleParts" ((PVar "gate") (PVar "text")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "readModulePart") (EVar "ImportsPart")) (EVar "gate")) (EVar "text"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "readModulePart") (EVar "HeadsPart")) (EVar "gate")) (EVar "text"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "readModulePart") (EVar "WholePart")) (EVar "gate")) (EVar "text"))) (ELam (PWild) (EApp (EVar "Ok") (ELit LUnit)))))))))
(DTypeSig true "readModuleDecls" (TyFun (TyCon "KeyGate") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "InterfaceFault")) (TyTuple (TyCon "InterfaceKey") (TyApp (TyCon "List") (TyCon "Decl")))))))
(DFunDef false "readModuleDecls" () (EApp (EVar "readModulePart") (EVar "WholePart")))
(DTypeSig true "moduleDeclsGate" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "KeyGate")))))
(DFunDef false "moduleDeclsGate" ((PVar "mid") (PVar "digest") (PVar "compiler") (PVar "key")) (EMatch (EFieldAccess (EVar "key") "ikSources") (arm (PList (PTuple (PVar "name") PWild)) ((GBool (EBinOp "==" (EVar "name") (EVar "mid")))) (EApp (EApp (EVar "keysMatch") (EApp (EApp (EApp (EVar "moduleDeclsKey") (EVar "mid")) (EVar "digest")) (EVar "compiler"))) (EVar "key"))) (arm PWild () (EApp (EVar "Some") (ELit (LString "module"))))))
(DTypeSig true "renderModuleDeclsFault" (TyFun (TyCon "InterfaceFault") (TyCon "String")))
(DFunDef false "renderModuleDeclsFault" () (EApp (EApp (EVar "renderFramedFault") (ELit (LString "module declarations"))) (EVar "moduleDeclsVersion")))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" false))))
(DUse false (UseGroup ("frontend" "ast_codec") ((mem "declsSExp" false) (mem "readDecls" false) (mem "decodeDecls" false))))
(DUse false (UseAlias ("string") "S"))
(DUse false (UseGroup ("support" "sexp_value") ((mem "SExp" true) (mem "SexpError" true) (mem "atomInt" false) (mem "cursorAtEnd" false) (mem "cursorOf" false) (mem "cursorOffset" false) (mem "renderSExp" false))))
(DUse false (UseGroup ("types" "interface_frame") ((mem "InterfaceFault" true) (mem "KeyGate" false) (mem "checkedFramed" false) (mem "failure" false) (mem "firstLine" false) (mem "framedFile" false) (mem "framedHeader" false) (mem "gated" false) (mem "keyFields" false) (mem "noGate" false) (mem "openHeaderLine" false) (mem "readKeyFields" false) (mem "refuse" false) (mem "renderFramedFault" false) (mem "sha256Hex" false) (mem "verifyDigest" false))))
(DUse false (UseGroup ("types" "prelude_elab") ((mem "BinderRun" true) (mem "binderRunIs" false) (mem "binderSpan" false))))
(DUse false (UseGroup ("types" "prelude_interface") ((mem "InterfaceKey" true) (mem "interfaceKeyOf" false) (mem "keysMatch" false))))
(DData Public "PreludeTree" () ((variant "PreludeTree" (ConNamed (field "ptDecls" (TyApp (TyCon "List") (TyCon "Decl"))) (field "ptBinders" (TyCon "Int")) (field "ptBase" (TyCon "Int"))))) ())
(DData Public "PreludeDecls" () ((variant "PreludeDecls" (ConNamed (field "pdRuntime" (TyCon "PreludeTree")) (field "pdCore" (TyCon "PreludeTree"))))) ())
(DTypeSig false "treeOf" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "BinderRun") (TyCon "PreludeTree"))))
(DFunDef false "treeOf" ((PVar "decls") (PVar "run")) (ERecordCreate "PreludeTree" ((fa "ptDecls" (EVar "decls")) (fa "ptBinders" (EFieldAccess (EVar "run") "brCount")) (fa "ptBase" (EFieldAccess (EVar "run") "brFirst")))))
(DTypeSig false "treeRun" (TyFun (TyCon "PreludeTree") (TyCon "BinderRun")))
(DFunDef false "treeRun" ((PVar "tree")) (ERecordCreate "BinderRun" ((fa "brFirst" (EFieldAccess (EVar "tree") "ptBase")) (fa "brCount" (EFieldAccess (EVar "tree") "ptBinders")))))
(DTypeSig true "preludeDeclsOf" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "PreludeDecls")))))
(DFunDef false "preludeDeclsOf" ((PVar "runtime") (PVar "core")) (EMatch (ETuple (EApp (EVar "binderSpan") (EVar "runtime")) (EApp (EVar "binderSpan") (EVar "core"))) (arm (PTuple (PCon "Some" (PVar "rr")) (PCon "Some" (PVar "cr"))) () (EApp (EVar "Ok") (ERecordCreate "PreludeDecls" ((fa "pdRuntime" (EApp (EApp (EVar "treeOf") (EVar "runtime")) (EVar "rr"))) (fa "pdCore" (EApp (EApp (EVar "treeOf") (EVar "core")) (EVar "cr"))))))) (arm (PTuple (PCon "None") PWild) () (EApp (EVar "Err") (ELit (LString "the binder ordinals of runtime.mdk are not one run")))) (arm (PTuple PWild (PCon "None")) () (EApp (EVar "Err") (ELit (LString "the binder ordinals of core.mdk are not one run"))))))
(DTypeSig false "declsFormatVersion" (TyCon "Int"))
(DFunDef false "declsFormatVersion" () (ELit (LInt 10)))
(DTypeSig true "declsKeyOf" (TyFun (TyCon "InterfaceKey") (TyCon "InterfaceKey")))
(DFunDef false "declsKeyOf" ((PVar "key")) (ERecordCreate "InterfaceKey" ((fa "ikFormat" (EVar "declsFormatVersion")) (fa "ikSources" (EFieldAccess (EVar "key") "ikSources")) (fa "ikCompiler" (EFieldAccess (EVar "key") "ikCompiler")))))
(DTypeSig false "countersNode" (TyFun (TyCon "PreludeDecls") (TyCon "SExp")))
(DFunDef false "countersNode" ((PVar "pd")) (EApp (EVar "SList") (EListLit (EApp (EVar "SAtom") (ELit (LString "counters"))) (EApp (EVar "SAtom") (EApp (EVar "intToString") (EFieldAccess (EFieldAccess (EVar "pd") "pdRuntime") "ptBinders"))) (EApp (EVar "SAtom") (EApp (EVar "intToString") (EFieldAccess (EFieldAccess (EVar "pd") "pdRuntime") "ptBase"))) (EApp (EVar "SAtom") (EApp (EVar "intToString") (EFieldAccess (EFieldAccess (EVar "pd") "pdCore") "ptBinders"))) (EApp (EVar "SAtom") (EApp (EVar "intToString") (EFieldAccess (EFieldAccess (EVar "pd") "pdCore") "ptBase"))))))
(DTypeSig true "encodeDeclsFile" (TyFun (TyCon "InterfaceKey") (TyFun (TyCon "PreludeDecls") (TyCon "String"))))
(DFunDef false "encodeDeclsFile" ((PVar "key") (PVar "pd")) (EBlock (DoLet false false (PVar "covered") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "renderSExp") (EApp (EVar "countersNode") (EVar "pd"))))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EApp (EVar "renderSExp") (EApp (EVar "declsSExp") (EFieldAccess (EFieldAccess (EVar "pd") "pdRuntime") "ptDecls"))))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EApp (EVar "renderSExp") (EApp (EVar "declsSExp") (EFieldAccess (EFieldAccess (EVar "pd") "pdCore") "ptDecls"))))) (ELit (LString "\n")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "framedFile") (ELit (LString "medaka-decls"))) (EVar "declsFormatVersion")) (EApp (EVar "keyFields") (EVar "key"))) (EVar "covered")))))
(DTypeSig true "renderDeclsFault" (TyFun (TyCon "InterfaceFault") (TyCon "String")))
(DFunDef false "renderDeclsFault" ((PVar "fault")) (EApp (EApp (EApp (EVar "renderFramedFault") (ELit (LString "prelude declarations"))) (EVar "declsFormatVersion")) (EVar "fault")))
(DTypeSig true "readDeclsFramed" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "InterfaceFault")) (TyTuple (TyCon "InterfaceKey") (TyCon "String")))))
(DFunDef false "readDeclsFramed" () (EApp (EVar "readDeclsFramedGated") (EVar "noGate")))
(DTypeSig true "readDeclsFramedGated" (TyFun (TyCon "KeyGate") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "InterfaceFault")) (TyTuple (TyCon "InterfaceKey") (TyCon "String"))))))
(DFunDef false "readDeclsFramedGated" () (EApp (EApp (EVar "checkedFramed") (ELit (LString "medaka-decls"))) (EVar "declsFormatVersion")))
(DTypeSig true "readDeclsKey" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "InterfaceFault")) (TyCon "InterfaceKey"))))
(DFunDef false "readDeclsKey" ((PVar "text")) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EVar "readDeclsFramed") (EVar "text"))))
(DTypeSig true "readDeclsFile" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "InterfaceFault")) (TyTuple (TyCon "InterfaceKey") (TyCon "PreludeDecls")))))
(DFunDef false "readDeclsFile" ((PVar "text")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readDeclsFramed") (EVar "text"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "key") (PVar "covered")) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "decodeDeclsBody") (EVar "covered"))) (ELam ((PVar "pd")) (EApp (EVar "Ok") (ETuple (EVar "key") (EVar "pd"))))))))))
(DTypeSig true "decodeDeclsBody" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "InterfaceFault")) (TyCon "PreludeDecls"))))
(DFunDef false "decodeDeclsBody" ((PVar "covered")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "firstLine") (ELit (LString "counters"))) (ELit (LString "no counters line"))) (EVar "covered"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "node") (PVar "rest")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "Malformed")) (EApp (EVar "countersOf") (EVar "node")))) (ELam ((PVar "counters")) (EApp (EApp (EVar "decodeBody") (EVar "counters")) (EVar "rest")))))))))
(DTypeSig true "acceptedDeclsBody" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "InterfaceFault")) (TyCon "PreludeDecls"))))
(DFunDef false "acceptedDeclsBody" ((PVar "covered")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "decodeDeclsBody") (EVar "covered"))) (ELam ((PVar "pd")) (EIf (EApp (EVar "describes") (EVar "pd")) (EApp (EVar "Ok") (EVar "pd")) (EApp (EApp (EVar "refuse") (ELit (LString "counters"))) (ELit (LString "the binder counters disagree with the trees")))))))
(DTypeSig false "describes" (TyFun (TyCon "PreludeDecls") (TyCon "Bool")))
(DFunDef false "describes" ((PVar "pd")) (EBinOp "&&" (EApp (EApp (EVar "binderRunIs") (EApp (EVar "treeRun") (EFieldAccess (EVar "pd") "pdRuntime"))) (EFieldAccess (EFieldAccess (EVar "pd") "pdRuntime") "ptDecls")) (EApp (EApp (EVar "binderRunIs") (EApp (EVar "treeRun") (EFieldAccess (EVar "pd") "pdCore"))) (EFieldAccess (EFieldAccess (EVar "pd") "pdCore") "ptDecls"))))
(DTypeSig false "countersOf" (TyFun (TyCon "SExp") (TyApp (TyApp (TyCon "Result") (TyCon "SexpError")) (TyTuple (TyCon "BinderRun") (TyCon "BinderRun")))))
(DFunDef false "countersOf" ((PCon "SList" (PList (PCon "SAtom" (PLit (LString "counters"))) (PVar "a") (PVar "b") (PVar "c") (PVar "d")))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "atomInt") (ELit (LString "counters"))) (EVar "a"))) (ELam ((PVar "rn")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "atomInt") (ELit (LString "counters"))) (EVar "b"))) (ELam ((PVar "rb")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "atomInt") (ELit (LString "counters"))) (EVar "c"))) (ELam ((PVar "cn")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "atomInt") (ELit (LString "counters"))) (EVar "d"))) (ELam ((PVar "cb")) (EApp (EVar "Ok") (ETuple (ERecordCreate "BinderRun" ((fa "brFirst" (EVar "rb")) (fa "brCount" (EVar "rn")))) (ERecordCreate "BinderRun" ((fa "brFirst" (EVar "cb")) (fa "brCount" (EVar "cn")))))))))))))))
(DFunDef false "countersOf" (PWild) (EApp (EVar "Err") (ERecordCreate "SexpError" ((fa "seOffset" (ELit (LInt 0))) (fa "sePath" (ELit (LString "counters"))) (fa "seWhat" (ELit (LString "expected a counters line of four numbers")))))))
(DTypeSig false "decodeBody" (TyFun (TyTuple (TyCon "BinderRun") (TyCon "BinderRun")) (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "InterfaceFault")) (TyCon "PreludeDecls")))))
(DFunDef false "decodeBody" ((PTuple (PVar "rr") (PVar "cr")) (PVar "body")) (EIf (EBinOp "||" (EApp (EVar "negativeRun") (EVar "rr")) (EApp (EVar "negativeRun") (EVar "cr"))) (EApp (EApp (EVar "refuse") (ELit (LString "counters"))) (ELit (LString "a counter is negative"))) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "cur") (EApp (EVar "cursorOf") (EVar "body"))) (DoExpr (EMatch (EApp (EVar "readDecls") (EVar "cur")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "failure") (EVar "e"))) (arm (PCon "Ok" (PVar "runtime")) () (EMatch (EApp (EVar "readDecls") (EVar "cur")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "failure") (EVar "e"))) (arm (PCon "Ok" (PVar "core")) () (EIf (EApp (EVar "cursorAtEnd") (EVar "cur")) (EApp (EVar "Ok") (ERecordCreate "PreludeDecls" ((fa "pdRuntime" (EApp (EApp (EVar "treeOf") (EVar "runtime")) (EVar "rr"))) (fa "pdCore" (EApp (EApp (EVar "treeOf") (EVar "core")) (EVar "cr")))))) (EApp (EVar "failure") (ERecordCreate "SexpError" ((fa "seOffset" (EApp (EVar "cursorOffset") (EVar "cur"))) (fa "sePath" (ELit (LString ""))) (fa "seWhat" (ELit (LString "trailing text after the core declarations"))))))))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "negativeRun" (TyFun (TyCon "BinderRun") (TyCon "Bool")))
(DFunDef false "negativeRun" ((PVar "run")) (EBinOp "||" (EBinOp "<" (EFieldAccess (EVar "run") "brFirst") (ELit (LInt 0))) (EBinOp "<" (EFieldAccess (EVar "run") "brCount") (ELit (LInt 0)))))
(DTypeSig true "moduleDeclsTag" (TyCon "String"))
(DFunDef false "moduleDeclsTag" () (ELit (LString "medaka-module-syntax")))
(DTypeSig false "moduleDeclsVersion" (TyCon "Int"))
(DFunDef false "moduleDeclsVersion" () (ELit (LInt 3)))
(DTypeSig true "moduleDeclsKey" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "InterfaceKey")))))
(DFunDef false "moduleDeclsKey" ((PVar "mid") (PVar "digest") (PVar "compiler")) (EApp (EApp (EApp (EVar "interfaceKeyOf") (EVar "moduleDeclsVersion")) (EListLit (ETuple (EVar "mid") (EVar "digest")))) (EVar "compiler")))
(DData Public "SyntaxPart" () ((variant "ImportsPart" (ConPos)) (variant "HeadsPart" (ConPos)) (variant "WholePart" (ConPos))) ())
(DTypeSig true "encodeModuleDecls" (TyFun (TyCon "InterfaceKey") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "String"))))))
(DFunDef false "encodeModuleDecls" ((PVar "key") (PVar "imports") (PVar "heads") (PVar "whole")) (EBlock (DoLet false false (PVar "importsLine") (EApp (EVar "partLine") (EVar "imports"))) (DoLet false false (PVar "headsLine") (EApp (EVar "partLine") (EVar "heads"))) (DoLet false false (PVar "wholeLine") (EApp (EVar "partLine") (EVar "whole"))) (DoLet false false (PVar "headsAt") (EApp (EVar "S.byteLength") (EVar "importsLine"))) (DoLet false false (PVar "header") (EApp (EApp (EApp (EApp (EVar "framedHeader") (EVar "moduleDeclsTag")) (EVar "moduleDeclsVersion")) (EBinOp "++" (EApp (EVar "keyFields") (EVar "key")) (EListLit (EApp (EApp (EApp (EVar "partField") (ELit (LString "heads"))) (EVar "headsAt")) (EVar "headsLine")) (EApp (EApp (EApp (EVar "partField") (ELit (LString "whole"))) (EBinOp "+" (EVar "headsAt") (EApp (EVar "S.byteLength") (EVar "headsLine")))) (EVar "wholeLine"))))) (EApp (EVar "sha256Hex") (EVar "importsLine")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "renderSExp") (EVar "header")))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EVar "importsLine"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "headsLine"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "wholeLine"))) (ELit (LString ""))))))
(DTypeSig false "partLine" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "String")))
(DFunDef false "partLine" ((PVar "decls")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "renderSExp") (EApp (EVar "declsSExp") (EVar "decls"))))) (ELit (LString "\n"))))
(DTypeSig false "partField" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "SExp")))))
(DFunDef false "partField" ((PVar "name") (PVar "at") (PVar "covered")) (EApp (EVar "SList") (EListLit (EApp (EVar "SAtom") (EVar "name")) (EApp (EVar "SAtom") (EApp (EVar "intToString") (EVar "at"))) (EApp (EVar "SAtom") (EApp (EVar "sha256Hex") (EVar "covered"))))))
(DTypeSig true "readModulePart" (TyFun (TyCon "SyntaxPart") (TyFun (TyCon "KeyGate") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "InterfaceFault")) (TyTuple (TyCon "InterfaceKey") (TyApp (TyCon "List") (TyCon "Decl"))))))))
(DFunDef false "readModulePart" ((PVar "part") (PVar "gate") (PVar "text")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "openHeaderLine") (EVar "moduleDeclsTag")) (EVar "moduleDeclsVersion")) (ELit (LInt 4))) (EVar "text"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "fields") (PVar "digest") (PVar "body")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "Malformed")) (EApp (EApp (EVar "readKeyFields") (EVar "moduleDeclsVersion")) (EVar "fields")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "key") (PVar "parts")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "gated") (EVar "gate")) (EVar "key"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "partsOf") (EVar "parts"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "headsAt") (PVar "headsDigest") (PVar "wholeAt") (PVar "wholeDigest")) () (ELet false (PVar "end") (EBinOp "-" (EApp (EVar "S.byteLength") (EVar "text")) (EVar "body")) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "<" (EVar "headsAt") (ELit (LInt 0))) (EBinOp "<" (EVar "wholeAt") (EVar "headsAt"))) (EBinOp "<" (EVar "end") (EVar "wholeAt"))) (EApp (EApp (EVar "refuse") (ELit (LString "header"))) (ELit (LString "the parts do not lie in the file"))) (ELet false (PTuple (PVar "from") (PVar "to") (PVar "claimed")) (EMatch (EVar "part") (arm (PCon "ImportsPart") () (ETuple (ELit (LInt 0)) (EVar "headsAt") (EVar "digest"))) (arm (PCon "HeadsPart") () (ETuple (EVar "headsAt") (EVar "wholeAt") (EVar "headsDigest"))) (arm (PCon "WholePart") () (ETuple (EVar "wholeAt") (EVar "end") (EVar "wholeDigest")))) (ELet false (PVar "covered") (EApp (EApp (EApp (EVar "stringSliceBytes") (EBinOp "+" (EVar "body") (EVar "from"))) (EBinOp "+" (EVar "body") (EVar "to"))) (EVar "text")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "verifyDigest") (EVar "claimed")) (EVar "covered"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "Malformed")) (EApp (EVar "decodeDecls") (EVar "covered")))) (ELam ((PVar "decls")) (EApp (EVar "Ok") (ETuple (EVar "key") (EVar "decls"))))))))))))))))))))))))))
(DTypeSig false "partsOf" (TyFun (TyApp (TyCon "List") (TyCon "SExp")) (TyApp (TyApp (TyCon "Result") (TyCon "InterfaceFault")) (TyTuple (TyCon "Int") (TyCon "String") (TyCon "Int") (TyCon "String")))))
(DFunDef false "partsOf" ((PList (PCon "SList" (PList (PCon "SAtom" (PLit (LString "heads"))) (PVar "headsAt") (PCon "SAtom" (PVar "headsDigest")))) (PCon "SList" (PList (PCon "SAtom" (PLit (LString "whole"))) (PVar "wholeAt") (PCon "SAtom" (PVar "wholeDigest")))))) (EApp (EApp (EVar "mapErr") (EVar "Malformed")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "atomInt") (ELit (LString "header/heads"))) (EVar "headsAt"))) (ELam ((PVar "h")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "atomInt") (ELit (LString "header/whole"))) (EVar "wholeAt"))) (ELam ((PVar "w")) (EApp (EVar "Ok") (ETuple (EVar "h") (EVar "headsDigest") (EVar "w") (EVar "wholeDigest")))))))))
(DFunDef false "partsOf" (PWild) (EApp (EApp (EVar "refuse") (ELit (LString "header"))) (ELit (LString "expected where the heads and the whole lie"))))
(DTypeSig true "checkModuleParts" (TyFun (TyCon "KeyGate") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "InterfaceFault")) (TyCon "Unit")))))
(DFunDef false "checkModuleParts" ((PVar "gate") (PVar "text")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "readModulePart") (EVar "ImportsPart")) (EVar "gate")) (EVar "text"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "readModulePart") (EVar "HeadsPart")) (EVar "gate")) (EVar "text"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "readModulePart") (EVar "WholePart")) (EVar "gate")) (EVar "text"))) (ELam (PWild) (EApp (EVar "Ok") (ELit LUnit)))))))))
(DTypeSig true "readModuleDecls" (TyFun (TyCon "KeyGate") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "InterfaceFault")) (TyTuple (TyCon "InterfaceKey") (TyApp (TyCon "List") (TyCon "Decl")))))))
(DFunDef false "readModuleDecls" () (EApp (EVar "readModulePart") (EVar "WholePart")))
(DTypeSig true "moduleDeclsGate" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "KeyGate")))))
(DFunDef false "moduleDeclsGate" ((PVar "mid") (PVar "digest") (PVar "compiler") (PVar "key")) (EMatch (EFieldAccess (EVar "key") "ikSources") (arm (PList (PTuple (PVar "name") PWild)) ((GBool (EBinOp "==" (EVar "name") (EVar "mid")))) (EApp (EApp (EVar "keysMatch") (EApp (EApp (EApp (EVar "moduleDeclsKey") (EVar "mid")) (EVar "digest")) (EVar "compiler"))) (EVar "key"))) (arm PWild () (EApp (EVar "Some") (ELit (LString "module"))))))
(DTypeSig true "renderModuleDeclsFault" (TyFun (TyCon "InterfaceFault") (TyCon "String")))
(DFunDef false "renderModuleDeclsFault" () (EApp (EApp (EVar "renderFramedFault") (ELit (LString "module declarations"))) (EVar "moduleDeclsVersion")))
