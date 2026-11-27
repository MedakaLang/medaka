# META
source_lines=127
stages=DESUGAR,MARK
# SOURCE
-- Helpers the tests of the module interface cache share (`module_interface_test`,
-- `module_interface_sexp_test`, `typecheck_test`): a keyed drive over named
-- sources, the fixture chain leaf, mid, entry, and the rendering of a report.
import support.diag_codes.{codeText}
import frontend.ast.{Decl}
import frontend.desugar.{desugar}
import frontend.parser.{parse, parseLocated}
import support.util.{joinNl}
import types.publish.{ModDiags, TcDiag(..), TcReport(..), ppPubScheme}
import types.tc_types.{DriveOutputs(..), GraphCtx}
import frontend.resolve.{ResolveWalk(..), openWalk, resolveGraph}
import types.typecheck.{defaultDriveInputs, checkModulesChainReportForGraph}

-- The drive's value-main argument for a graph whose entry is no value `main`.
export
noValueMain : Bool
noValueMain = False

-- One keyed drive over [mods], (module id, source) in dependency order, under the
-- chain key [chainKey] and the prelude key (seed, seed + 1).  Every module but the
-- last carries its source as its step key; the last is the entry, which never
-- records.  [runtime] and [core] are the prelude's declarations.
export
keyedDrive : Int ->
  String ->
  List Decl ->
  List Decl ->
  List (String, String) ->
  ((TcReport, DriveOutputs), GraphCtx)
keyedDrive seed chainKey runtime core mods =
  checkModulesChainReportForGraph
    defaultDriveInputs
    noValueMain
    chainKey
    (stepKeys mods)
    (resolveGraph
      { openWalk runtime core | rwPreludeKey = Some (seed, seed + 1) }
      (map (m => (fst m, desugar (parseLocated (snd m)))) mods))

-- [keyedDrive] with no prelude declarations.
export
bareDrive : Int ->
  String ->
  List (String, String) ->
  ((TcReport, DriveOutputs), GraphCtx)
bareDrive seed chainKey mods =
  keyedDrive seed chainKey [] (desugar (parse "")) mods

-- Every module's source as its step key but the entry's.
export
stepKeys : List (String, String) -> List (Option String)
stepKeys [] = []
stepKeys [_] = [None]
stepKeys (m :: rest) = Some (snd m) :: stepKeys rest

-- The graph record a drive of one tiny module over a tiny prelude ends in: real
-- cross-run and graph-run records, which typecheck does not export a mint for.
export
graphOf : Unit -> GraphCtx
graphOf _ =
  snd
    (checkModulesChainReportForGraph
      defaultDriveInputs
      noValueMain
      ""
      [None]
      (resolveGraph (openWalk
        []
        (desugar (parse "data Option a = None | Some a"))) [
        ("m", desugar (parseLocated "export data Q = Q Int")),
      ]))

export
leafSrc : String
leafSrc = joinNl [
  "export data Box a = Box a | Empty",
  "export wrap x = Box x",
  "export unwrap : Box Int -> Int",
  "unwrap b = match b",
  "  Box n => n",
  "  Empty => 0",
]

-- [leaf] is the id of the module [midSrc] imports.
export
midSrc : String -> String
midSrc leaf = joinNl [
  "import \{leaf}.{Box(..), wrap}",
  "export twice x = wrap (wrap x)",
]

export
entrySrc : String -> String
entrySrc mid = joinNl ["import \{mid}.{twice}", "entry = twice 1"]

-- One keyed drive over the chain leaf, mid, entry, whose modules are named
-- [p]_leaf, [p]_mid and [p]_entry.  The result is the rendered report, the number
-- of modules the drive served and the graph record it ended in.
export
chainDrive : String ->
  Int ->
  String ->
  String ->
  String ->
  (List String, Int, GraphCtx)
chainDrive p seed chainKey leafText entryText =
  let ((report, outputs), gctx) = bareDrive seed chainKey [
    ("\{p}_leaf", leafText),
    ("\{p}_mid", midSrc "\{p}_leaf"),
    ("\{p}_entry", entryText),
  ]
  (render report, outputs.doServedModules, gctx)

export
render : TcReport -> List String
render r = flatMap renderRow r.trDiagnostics

export
renderRow : ModDiags -> List String
renderRow (mid, (schemes, errs, warns)) =
  map (s => "\{mid}.\{fst s} : \{ppPubScheme (snd s)}") schemes
    ++ map (d => "\{mid} error \{diagCode d}") errs
    ++ map (d => "\{mid} warning \{diagCode d}") warns

export
diagCode : TcDiag -> String
diagCode (TcDiag code _ _ _ _ _) = codeText code
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "diag_codes") ((mem "codeText" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" false))))
(DUse false (UseGroup ("frontend" "desugar") ((mem "desugar" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "parse" false) (mem "parseLocated" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinNl" false))))
(DUse false (UseGroup ("types" "publish") ((mem "ModDiags" false) (mem "TcDiag" true) (mem "TcReport" true) (mem "ppPubScheme" false))))
(DUse false (UseGroup ("types" "tc_types") ((mem "DriveOutputs" true) (mem "GraphCtx" false))))
(DUse false (UseGroup ("frontend" "resolve") ((mem "ResolveWalk" true) (mem "openWalk" false) (mem "resolveGraph" false))))
(DUse false (UseGroup ("types" "typecheck") ((mem "defaultDriveInputs" false) (mem "checkModulesChainReportForGraph" false))))
(DTypeSig true "noValueMain" (TyCon "Bool"))
(DFunDef false "noValueMain" () (EVar "False"))
(DTypeSig true "keyedDrive" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyTuple (TyTuple (TyCon "TcReport") (TyCon "DriveOutputs")) (TyCon "GraphCtx"))))))))
(DFunDef false "keyedDrive" ((PVar "seed") (PVar "chainKey") (PVar "runtime") (PVar "core") (PVar "mods")) (EApp (EApp (EApp (EApp (EApp (EVar "checkModulesChainReportForGraph") (EVar "defaultDriveInputs")) (EVar "noValueMain")) (EVar "chainKey")) (EApp (EVar "stepKeys") (EVar "mods"))) (EApp (EApp (EVar "resolveGraph") (ERecordUpdate (EApp (EApp (EVar "openWalk") (EVar "runtime")) (EVar "core")) ((fa "rwPreludeKey" (EApp (EVar "Some") (ETuple (EVar "seed") (EBinOp "+" (EVar "seed") (ELit (LInt 1))))))))) (EApp (EApp (EVar "map") (ELam ((PVar "m")) (ETuple (EApp (EVar "fst") (EVar "m")) (EApp (EVar "desugar") (EApp (EVar "parseLocated") (EApp (EVar "snd") (EVar "m"))))))) (EVar "mods")))))
(DTypeSig true "bareDrive" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyTuple (TyTuple (TyCon "TcReport") (TyCon "DriveOutputs")) (TyCon "GraphCtx"))))))
(DFunDef false "bareDrive" ((PVar "seed") (PVar "chainKey") (PVar "mods")) (EApp (EApp (EApp (EApp (EApp (EVar "keyedDrive") (EVar "seed")) (EVar "chainKey")) (EListLit)) (EApp (EVar "desugar") (EApp (EVar "parse") (ELit (LString ""))))) (EVar "mods")))
(DTypeSig true "stepKeys" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "stepKeys" ((PList)) (EListLit))
(DFunDef false "stepKeys" ((PList PWild)) (EListLit (EVar "None")))
(DFunDef false "stepKeys" ((PCons (PVar "m") (PVar "rest"))) (EBinOp "::" (EApp (EVar "Some") (EApp (EVar "snd") (EVar "m"))) (EApp (EVar "stepKeys") (EVar "rest"))))
(DTypeSig true "graphOf" (TyFun (TyCon "Unit") (TyCon "GraphCtx")))
(DFunDef false "graphOf" (PWild) (EApp (EVar "snd") (EApp (EApp (EApp (EApp (EApp (EVar "checkModulesChainReportForGraph") (EVar "defaultDriveInputs")) (EVar "noValueMain")) (ELit (LString ""))) (EListLit (EVar "None"))) (EApp (EApp (EVar "resolveGraph") (EApp (EApp (EVar "openWalk") (EListLit)) (EApp (EVar "desugar") (EApp (EVar "parse") (ELit (LString "data Option a = None | Some a")))))) (EListLit (ETuple (ELit (LString "m")) (EApp (EVar "desugar") (EApp (EVar "parseLocated") (ELit (LString "export data Q = Q Int"))))))))))
(DTypeSig true "leafSrc" (TyCon "String"))
(DFunDef false "leafSrc" () (EApp (EVar "joinNl") (EListLit (ELit (LString "export data Box a = Box a | Empty")) (ELit (LString "export wrap x = Box x")) (ELit (LString "export unwrap : Box Int -> Int")) (ELit (LString "unwrap b = match b")) (ELit (LString "  Box n => n")) (ELit (LString "  Empty => 0")))))
(DTypeSig true "midSrc" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "midSrc" ((PVar "leaf")) (EApp (EVar "joinNl") (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "import ")) (EApp (EVar "$core.display") (EVar "leaf"))) (ELit (LString ".{Box(..), wrap}"))) (ELit (LString "export twice x = wrap (wrap x)")))))
(DTypeSig true "entrySrc" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "entrySrc" ((PVar "mid")) (EApp (EVar "joinNl") (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "import ")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString ".{twice}"))) (ELit (LString "entry = twice 1")))))
(DTypeSig true "chainDrive" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "Int") (TyCon "GraphCtx"))))))))
(DFunDef false "chainDrive" ((PVar "p") (PVar "seed") (PVar "chainKey") (PVar "leafText") (PVar "entryText")) (EBlock (DoLet false false (PTuple (PTuple (PVar "report") (PVar "outputs")) (PVar "gctx")) (EApp (EApp (EApp (EVar "bareDrive") (EVar "seed")) (EVar "chainKey")) (EListLit (ETuple (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString "_leaf"))) (EVar "leafText")) (ETuple (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString "_mid"))) (EApp (EVar "midSrc") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString "_leaf"))))) (ETuple (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString "_entry"))) (EVar "entryText"))))) (DoExpr (ETuple (EApp (EVar "render") (EVar "report")) (EFieldAccess (EVar "outputs") "doServedModules") (EVar "gctx")))))
(DTypeSig true "render" (TyFun (TyCon "TcReport") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "render" ((PVar "r")) (EApp (EApp (EVar "flatMap") (EVar "renderRow")) (EFieldAccess (EVar "r") "trDiagnostics")))
(DTypeSig true "renderRow" (TyFun (TyCon "ModDiags") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "renderRow" ((PTuple (PVar "mid") (PTuple (PVar "schemes") (PVar "errs") (PVar "warns")))) (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "map") (ELam ((PVar "s")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EApp (EVar "fst") (EVar "s")))) (ELit (LString " : "))) (EApp (EVar "$core.display") (EApp (EVar "ppPubScheme") (EApp (EVar "snd") (EVar "s"))))) (ELit (LString ""))))) (EVar "schemes")) (EApp (EApp (EVar "map") (ELam ((PVar "d")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString " error "))) (EApp (EVar "$core.display") (EApp (EVar "diagCode") (EVar "d")))) (ELit (LString ""))))) (EVar "errs"))) (EApp (EApp (EVar "map") (ELam ((PVar "d")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString " warning "))) (EApp (EVar "$core.display") (EApp (EVar "diagCode") (EVar "d")))) (ELit (LString ""))))) (EVar "warns"))))
(DTypeSig true "diagCode" (TyFun (TyCon "TcDiag") (TyCon "String")))
(DFunDef false "diagCode" ((PCon "TcDiag" (PVar "code") PWild PWild PWild PWild PWild)) (EApp (EVar "codeText") (EVar "code")))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "diag_codes") ((mem "codeText" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" false))))
(DUse false (UseGroup ("frontend" "desugar") ((mem "desugar" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "parse" false) (mem "parseLocated" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinNl" false))))
(DUse false (UseGroup ("types" "publish") ((mem "ModDiags" false) (mem "TcDiag" true) (mem "TcReport" true) (mem "ppPubScheme" false))))
(DUse false (UseGroup ("types" "tc_types") ((mem "DriveOutputs" true) (mem "GraphCtx" false))))
(DUse false (UseGroup ("frontend" "resolve") ((mem "ResolveWalk" true) (mem "openWalk" false) (mem "resolveGraph" false))))
(DUse false (UseGroup ("types" "typecheck") ((mem "defaultDriveInputs" false) (mem "checkModulesChainReportForGraph" false))))
(DTypeSig true "noValueMain" (TyCon "Bool"))
(DFunDef false "noValueMain" () (EVar "False"))
(DTypeSig true "keyedDrive" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyTuple (TyTuple (TyCon "TcReport") (TyCon "DriveOutputs")) (TyCon "GraphCtx"))))))))
(DFunDef false "keyedDrive" ((PVar "seed") (PVar "chainKey") (PVar "runtime") (PVar "core") (PVar "mods")) (EApp (EApp (EApp (EApp (EApp (EVar "checkModulesChainReportForGraph") (EVar "defaultDriveInputs")) (EVar "noValueMain")) (EVar "chainKey")) (EApp (EVar "stepKeys") (EVar "mods"))) (EApp (EApp (EVar "resolveGraph") (ERecordUpdate (EApp (EApp (EVar "openWalk") (EVar "runtime")) (EVar "core")) ((fa "rwPreludeKey" (EApp (EVar "Some") (ETuple (EVar "seed") (EBinOp "+" (EVar "seed") (ELit (LInt 1))))))))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "m")) (ETuple (EApp (EVar "fst") (EVar "m")) (EApp (EVar "desugar") (EApp (EVar "parseLocated") (EApp (EVar "snd") (EVar "m"))))))) (EVar "mods")))))
(DTypeSig true "bareDrive" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyTuple (TyTuple (TyCon "TcReport") (TyCon "DriveOutputs")) (TyCon "GraphCtx"))))))
(DFunDef false "bareDrive" ((PVar "seed") (PVar "chainKey") (PVar "mods")) (EApp (EApp (EApp (EApp (EApp (EVar "keyedDrive") (EVar "seed")) (EVar "chainKey")) (EListLit)) (EApp (EVar "desugar") (EApp (EVar "parse") (ELit (LString ""))))) (EVar "mods")))
(DTypeSig true "stepKeys" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "stepKeys" ((PList)) (EListLit))
(DFunDef false "stepKeys" ((PList PWild)) (EListLit (EVar "None")))
(DFunDef false "stepKeys" ((PCons (PVar "m") (PVar "rest"))) (EBinOp "::" (EApp (EVar "Some") (EApp (EVar "snd") (EVar "m"))) (EApp (EVar "stepKeys") (EVar "rest"))))
(DTypeSig true "graphOf" (TyFun (TyCon "Unit") (TyCon "GraphCtx")))
(DFunDef false "graphOf" (PWild) (EApp (EVar "snd") (EApp (EApp (EApp (EApp (EApp (EVar "checkModulesChainReportForGraph") (EVar "defaultDriveInputs")) (EVar "noValueMain")) (ELit (LString ""))) (EListLit (EVar "None"))) (EApp (EApp (EVar "resolveGraph") (EApp (EApp (EVar "openWalk") (EListLit)) (EApp (EVar "desugar") (EApp (EVar "parse") (ELit (LString "data Option a = None | Some a")))))) (EListLit (ETuple (ELit (LString "m")) (EApp (EVar "desugar") (EApp (EVar "parseLocated") (ELit (LString "export data Q = Q Int"))))))))))
(DTypeSig true "leafSrc" (TyCon "String"))
(DFunDef false "leafSrc" () (EApp (EVar "joinNl") (EListLit (ELit (LString "export data Box a = Box a | Empty")) (ELit (LString "export wrap x = Box x")) (ELit (LString "export unwrap : Box Int -> Int")) (ELit (LString "unwrap b = match b")) (ELit (LString "  Box n => n")) (ELit (LString "  Empty => 0")))))
(DTypeSig true "midSrc" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "midSrc" ((PVar "leaf")) (EApp (EVar "joinNl") (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "import ")) (EApp (EVar "$core.display") (EVar "leaf"))) (ELit (LString ".{Box(..), wrap}"))) (ELit (LString "export twice x = wrap (wrap x)")))))
(DTypeSig true "entrySrc" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "entrySrc" ((PVar "mid")) (EApp (EVar "joinNl") (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "import ")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString ".{twice}"))) (ELit (LString "entry = twice 1")))))
(DTypeSig true "chainDrive" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "Int") (TyCon "GraphCtx"))))))))
(DFunDef false "chainDrive" ((PVar "p") (PVar "seed") (PVar "chainKey") (PVar "leafText") (PVar "entryText")) (EBlock (DoLet false false (PTuple (PTuple (PVar "report") (PVar "outputs")) (PVar "gctx")) (EApp (EApp (EApp (EVar "bareDrive") (EVar "seed")) (EVar "chainKey")) (EListLit (ETuple (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString "_leaf"))) (EVar "leafText")) (ETuple (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString "_mid"))) (EApp (EVar "midSrc") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString "_leaf"))))) (ETuple (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString "_entry"))) (EVar "entryText"))))) (DoExpr (ETuple (EApp (EVar "render") (EVar "report")) (EFieldAccess (EVar "outputs") "doServedModules") (EVar "gctx")))))
(DTypeSig true "render" (TyFun (TyCon "TcReport") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "render" ((PVar "r")) (EApp (EApp (EDictApp "flatMap") (EVar "renderRow")) (EFieldAccess (EVar "r") "trDiagnostics")))
(DTypeSig true "renderRow" (TyFun (TyCon "ModDiags") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "renderRow" ((PTuple (PVar "mid") (PTuple (PVar "schemes") (PVar "errs") (PVar "warns")))) (EBinOp "++" (EBinOp "++" (EApp (EApp (EMethodRef "map") (ELam ((PVar "s")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EApp (EVar "fst") (EVar "s")))) (ELit (LString " : "))) (EApp (EVar "$core.display") (EApp (EVar "ppPubScheme") (EApp (EVar "snd") (EVar "s"))))) (ELit (LString ""))))) (EVar "schemes")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "d")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString " error "))) (EApp (EVar "$core.display") (EApp (EVar "diagCode") (EVar "d")))) (ELit (LString ""))))) (EVar "errs"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "d")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString " warning "))) (EApp (EVar "$core.display") (EApp (EVar "diagCode") (EVar "d")))) (ELit (LString ""))))) (EVar "warns"))))
(DTypeSig true "diagCode" (TyFun (TyCon "TcDiag") (TyCon "String")))
(DFunDef false "diagCode" ((PCon "TcDiag" (PVar "code") PWild PWild PWild PWild PWild)) (EApp (EVar "codeText") (EVar "code")))
