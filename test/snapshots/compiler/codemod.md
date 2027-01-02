# META
source_lines=392
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/codemod.mdk — `medaka codemod`: named rewrites of a file's
-- syntax tree, printed by the formatter that keeps comments
-- (`tools.fmt.formatRewritten`).  A new codemod is a constructor function and an
-- entry in `allCodemods`.
--
-- A codemod is one of two kinds.  `codemodSource` prints the rewritten declarations of a
-- `PerDecl` one over the positions the source was parsed with, so such a codemod may only
-- change types in place; one that adds, removes or reorders a declaration, a variant or
-- an operand of a chain is a `WholeText` one, which answers the file's new text itself
-- (`tools/codemod_decl.mdk`).
--
-- A declaration with a comment the printer cannot place is kept as its source
-- text, which would drop the rewrite.  `codemodSource` answers `KeptAsWritten`
-- then, and no part of the file is rewritten.
--
-- The walk over types is `frontend/ast.mdk`'s `mapTyInDecl`, whose result says
-- whether anything changed.

import frontend.ast.{
  Ty(..), Loc, Decl(..), mapTyInDecl, EffAtomTy(..), effAtomSurface
}
import frontend.parser.{
  parseResult,
  ParseError,
  parseSourceSyntaxPairs,
}
import frontend.lexer.{tokenizeWithOffsetPairs}
import frontend.parse_result.{parsedDecls}
import tools.codemod_decl.{DeclFault(..), deleteDecls, replaceDecl}
import tools.fmt.{formatRewritten}
import support.util.{
  escStr,
  reverseL,
  listLen,
  lookupAssoc,
  splitOnChar,
  joinNl,
  anyList,
  dedupBy,
  startsWith,
}

-- ── public types ───────────────────────────────────────────────────────────

-- What a codemod run does with the rewritten text.  `CmDry` is the default and
-- writes nothing, so idempotence is a plain exit-code check; only `CmWrite`
-- mutates, and only for files that actually change.  The flags that select one
-- are parsed by the verb in `compiler/tools/codemod_verb.mdk`.
public export data CodeMode = CmDry | CmWrite | CmStdout

-- What a codemod does to a file: a transform of each declaration, whose Bool says
-- whether it changed, or one of the text, whose first error is the file's.
-- lint-disable-next-line rule-clone-type
public export data Rewrite =
  | PerDecl (Decl -> (Decl, Bool))
  | WholeText (String -> Result DeclFault String)

-- A registered codemod.  `mk` parses the codemod-specific CLI arguments and
-- returns EITHER an error message OR the rewrite.  `warn`, given the same args plus a
-- file's decls, returns advisory stderr lines the transform can't express (the
-- pure transform can't do IO) — e.g. "you asked to strip a label a `DEffect`
-- here declares".  Most codemods leave `warn` returning `[]`.
public export data Codemod = Codemod {
  name : String,
  descr : String,
  argHelp : String,
  mk : List String -> Result String Rewrite,
  warn : List String -> List Decl -> List String,
}

-- Why a file could not be rewritten: it does not parse, the declaration at a line has a
-- comment that its rewritten text cannot keep in place, or a declaration named is not one
-- to take out.  Each is a failure, and leaves the file as it is.
public export data CodemodFault =
  | Unparsed ParseError
  | KeptAsWritten Int
  | Undeclared DeclFault

-- ── registry ────────────────────────────────────────────────────────────────
-- Adding a codemod = one mkX/warnX pair + one entry here.
allCodemods : List Codemod
allCodemods = [effectLabelsCodemod, deleteDeclCodemod, replaceDeclCodemod]

deleteDeclCodemod : Codemod
deleteDeclCodemod = Codemod {
  name = "delete-decl",
  descr =
    "delete a top-level declaration: its signature, clauses, attributes and the comment above it",
  argHelp = "--name f,g   (each file named must declare every one)",
  mk = mkDeleteDecl,
  warn = _ _ => [],
}

replaceDeclCodemod : Codemod
replaceDeclCodemod = Codemod {
  name = "replace-decl",
  descr =
    "put a text in the place of a top-level declaration, its comment and signature included",
  argHelp = "--name f   --text <source>   (the file must declare it)",
  mk = mkReplaceDecl,
  warn = _ _ => [],
}

mkDeleteDecl : List String -> Result String Rewrite
mkDeleteDecl ["--name", names] = match filter (/= "") (splitOnChar ',' names)
  [] => Err "--name needs the name of a declaration"
  wanted => Ok (WholeText (deleteDecls wanted))
mkDeleteDecl args = Err (declArgsFault "--name f,g" ["--name"] args)

mkReplaceDecl : List String -> Result String Rewrite
mkReplaceDecl ["--name", name, "--text", text] = replacing name text
mkReplaceDecl ["--text", text, "--name", name] = replacing name text
mkReplaceDecl args =
  Err (declArgsFault "--name f --text <source>" ["--name", "--text"] args)

replacing : String -> String -> Result String Rewrite
replacing _ "" =
  Err "--text is empty; `medaka codemod delete-decl` deletes a declaration"
replacing name text = Ok (WholeText (replaceDecl name text))

-- [args] are a flag and its value by turns.
declArgsFault : String -> List String -> List String -> String
declArgsFault wanted known args = go args
  where
    go (flag :: _ :: rest) =
      if elem flag known then go rest else "unknown argument '\{flag}'"
    go _ = "needs \{wanted}, each once"

effectLabelsCodemod : Codemod
effectLabelsCodemod = Codemod {
  name = "effect-labels",
  descr = "strip and/or rename effect-row labels (e.g. <Rand>, <Net>, …)",
  argHelp = "--strip L1,L2   --rename Old=New   (repeatable)",
  mk = mkEffectLabels,
  warn = warnEffectLabels,
}

-- ── accessors (the CLI uses these; never the record fields) ──────────────────
codemodName : Codemod -> String
codemodName (Codemod { name, ... }) = name

codemodDescr : Codemod -> String
codemodDescr (Codemod { descr, ... }) = descr

codemodArgHelp : Codemod -> String
codemodArgHelp (Codemod { argHelp, ... }) = argHelp

export
codemodMk : Codemod -> List String -> Result String Rewrite
codemodMk (Codemod { mk, ... }) args = mk args

export
codemodWarnDecls : Codemod -> List String -> List Decl -> List String
codemodWarnDecls (Codemod { warn, ... }) args decls = warn args decls

export
findCodemod : String -> Option Codemod
findCodemod name = find (c => codemodName c == name) allCodemods

-- Registry listing for the bare `medaka codemod` invocation.
export
codemodListing : String
codemodListing = joinNl (map codemodListingLine allCodemods)

codemodListingLine : Codemod -> String
codemodListingLine c =
  "  \{codemodName c} — \{codemodDescr c}\n    \{codemodArgHelp c}"

-- ── pure core ────────────────────────────────────────────────────────────────
-- The new text of a file, or `None` when the codemod leaves it as it is.
export
rewriteText : Rewrite -> String -> Result CodemodFault (Option String)
rewriteText (PerDecl xf) src = codemodSource xf src
rewriteText (WholeText edit) src = match edit src
  Err (SourceUnparsed e) => Err (Unparsed e)
  Err why => Err (Undeclared why)
  Ok out => Ok (if out == src then None else Some out)

-- Parse `src`, run the transform over every decl (OR-folding the change flags),
-- and — ONLY when something changed — re-render through the comment-preserving
-- formatter.  `None` = nothing changed (the caller MUST NOT write: this keeps a
-- codemod from doubling as `fmt` and keeps it off non-fmt-clean or #51 float
-- files that carry no target label).
export
codemodSource : (Decl -> (Decl, Bool)) ->
  String ->
  Result CodemodFault (Option String)
codemodSource xf src = do
  _ <- mapErr Unparsed (parseResult src)
  let (toks, pairs) = tokenizeWithOffsetPairs src
  let parsed =
    optionOrPanic "parse error" (parseSourceSyntaxPairs src toks pairs)
  let rewritten = map xf (parsedDecls parsed)
  if any snd rewritten then
    mapErr KeptAsWritten (map Some (formatRewritten src parsed rewritten))
  else
    Ok None

-- ── the `effect-labels` transform ────────────────────────────────────────────
-- Per-label action, parsed from `--strip`/`--rename`.  Not an `Option String`
-- clone: the table is looked up with `lookupAssoc`, so `Option String` would make
-- `applyAtom` read `Option (Option String)`, where `Some None` (label present,
-- strip it) and `None` (label absent, leave it) are one typo apart.
-- lint-disable-next-line rule-clone-type
data EffAction = ADrop | ARename String

mkEffectLabels : List String -> Result String Rewrite
mkEffectLabels args = match parseEffectArgs args []
  Err msg => Err msg
  Ok [] => Err "need at least one --strip <labels> or --rename Old=New"
  Ok acts => Ok (PerDecl (mapTyInDecl (effTyNode acts)))

-- Parse the codemod-specific args into a (label -> action) table.  `--strip`
-- and `--rename` each consume a following value (the CLI's generic flag/value
-- splitter has already paired them).
parseEffectArgs : List String ->
  List (String, EffAction) ->
  Result String (List (String, EffAction))
parseEffectArgs [] acc = Ok (reverseL acc)
parseEffectArgs ("--strip" :: v :: rest) acc =
  parseEffectArgs rest (prependDrops (splitOnChar ',' v) acc)
parseEffectArgs ("--rename" :: v :: rest) acc = match splitOnChar '=' v
  [old, nw] =>
    if old == "" || nw == "" then
      Err "--rename expects Old=New, got '\{v}'"
    else
      parseEffectArgs rest ((old, ARename nw) :: acc)
  _ => Err "--rename expects Old=New, got '\{v}'"
parseEffectArgs ["--strip"] _ =
  Err "--strip requires a value (e.g. --strip Rand,Net)"
parseEffectArgs ["--rename"] _ =
  Err "--rename requires a value (e.g. --rename Old=New)"
parseEffectArgs (x :: _) _ = Err "unknown argument '\{x}'"

prependDrops : List String ->
  List (String, EffAction) ->
  List (String, EffAction)
prependDrops [] acc = acc
prependDrops (n :: ns) acc =
  if n == "" then prependDrops ns acc else prependDrops ns ((n, ADrop) :: acc)

-- Apply the action table at one Ty node.  `TyEffect` and `TyRow` (#997, a
-- bare row atom) are affected; everything else passes through unchanged.
-- (The child type, if any, was already rewritten by mapTyFull's post-order
-- recursion.)
effTyNode : List (String, EffAction) -> Ty -> (Ty, Bool)
effTyNode acts (TyEffect es tail t) = rewriteRow acts es tail t
effTyNode acts (TyRow es tail l) = rewriteBareRow acts es tail l
effTyNode _ ty = (ty, False)

rewriteRow : List (String, EffAction) ->
  List EffAtomTy ->
  List String ->
  Ty ->
  (Ty, Bool)
rewriteRow acts es tail t =
  let (deduped, changed) = rewriteAtoms acts es
  match deduped
    [] => match tail
      -- fully-stripped, no tail → an unannotated (pure) arrow: drop the node.
      [] => if changed then (t, True) else (TyEffect [] [] t, False)
      -- an open row with no atoms still prints (`<v>`) and round-trips.
      _ => (TyEffect [] tail t, changed)
    _ => (TyEffect deduped tail t, changed)

-- Same action-table rewrite as `rewriteRow`, for a bare row atom (#997):
-- there is no wrapped type to fall back to when the row strips to empty, so
-- (unlike `rewriteRow`'s `None` case above) an empty closed bare row stays a
-- `TyRow [] []` rather than being dropped — there is no other Ty to become.
rewriteBareRow : List (String, EffAction) ->
  List EffAtomTy ->
  List String ->
  Option Loc ->
  (Ty, Bool)
rewriteBareRow acts es tail l =
  let (deduped, changed) = rewriteAtoms acts es
  (TyRow deduped tail l, changed)

rewriteAtoms : List (String, EffAction) ->
  List EffAtomTy ->
  (List EffAtomTy, Bool)
rewriteAtoms acts es =
  let stepped = map (applyAtom acts) es
  let anyChanged = anyList sndB stepped
  let kept = collectKept stepped
  let deduped = dedupeAtoms kept
  let dedupChanged = listLen deduped /= listLen kept
  (deduped, anyChanged || dedupChanged)

applyAtom : List (String, EffAction) -> EffAtomTy -> (Option EffAtomTy, Bool)
applyAtom acts a = match lookupAssoc a.eatLabel acts
  None => (Some a, False)
  Some ADrop => (None, True)
  Some (ARename nw) => (Some EffAtomTy { a | eatLabel = nw }, True)

sndB : (a, Bool) -> Bool
sndB (_, b) = b

collectKept : List (Option EffAtomTy, Bool) -> List EffAtomTy
collectKept [] = []
collectKept ((None, _) :: rest) = collectKept rest
collectKept ((Some a, _) :: rest) = a :: collectKept rest

-- Order-preserving dedupe (keep first) — a rename can make two atoms identical.
-- Routed through the canonical O(n·log n) `support.util.dedupBy`, not a
-- private O(n²) `List`-as-a-set scan.  Both the label and the payload are
-- unconstrained Strings, so the label is length-prefixed and the `Option` is
-- tagged — the encoding is injective, matching the equality exactly.
dedupeAtoms : List EffAtomTy -> List EffAtomTy
dedupeAtoms xs = dedupBy atomKey xs

-- The written spelling is injective over (label, parameter), so it is the key.
atomKey : EffAtomTy -> String
atomKey a = effAtomSurface escStr a

-- Advisory warnings: a `DEffect` that DECLARES a targeted label is left
-- untouched (the codemod only rewrites row USES), so flag it for the operator.
warnEffectLabels : List String -> List Decl -> List String
warnEffectLabels args decls = match parseEffectArgs args []
  Err _ => []
  Ok acts => flatMap (declEffectWarn acts) decls

declEffectWarn : List (String, EffAction) -> Decl -> List String
declEffectWarn acts (DEffect _ name _ _ _ _) = match lookupAssoc name acts
  None => []
  Some _ => [
    "'effect \{name}' is declared here but effect-labels targets \{name}; the declaration is left untouched",
  ]
declEffectWarn acts (DAttrib _ d) = declEffectWarn acts d
declEffectWarn _ _ = []

-- `medaka codemod --help`.
export
codemodHelpText : String
codemodHelpText = stringConcat [
  "medaka codemod — Apply a named source-preserving AST transform\n", "\n",
  "Usage:\n", "  medaka codemod <name> [flags] [--write|--stdout] <paths...>\n",
  "\n",
  "  (default)  dry-run: prints \"would rewrite: <file>\" per changed file,\n",
  "             exits 1 if any file would change. Never writes.\n",
  "  --write    rewrite only the files that actually change\n",
  "  --stdout   print one file's result (single file only)\n", "\n",
  "Any other --flag consumes the next token as its value, passed to the\n",
  "named codemod. Run `medaka codemod` with no arguments to list the\n",
  "available codemods.\n", "\n",
  "`medaka codemod <name> --help` prints this text and the codemods with\n",
  "their flags.\n"
]

-- The arguments after the codemod's name, as (mode, codemod flags, paths).
-- `--write` and `--stdout` are modes; any other `--flag` is the codemod's own
-- and takes the token after it as its value (`--strip <v>`, `--rename <v>`);
-- everything else is a target path.
export
splitCodemodArgv : List String ->
  CodeMode ->
  List String ->
  List String ->
  Result String (CodeMode, List String, List String)
splitCodemodArgv [] mode cargs paths = Ok (mode, reverseL cargs, reverseL paths)
splitCodemodArgv ("--write" :: _) CmStdout _ _ = codemodModesClash
splitCodemodArgv ("--stdout" :: _) CmWrite _ _ = codemodModesClash
splitCodemodArgv ("--write" :: rest) _ cargs paths =
  splitCodemodArgv rest CmWrite cargs paths
splitCodemodArgv ("--stdout" :: rest) _ cargs paths =
  splitCodemodArgv rest CmStdout cargs paths
-- A codemod's flag names are its own, with no roster to consult, so the `=`
-- form is split by shape: `--strip=Log` is `--strip` then `Log`, as the space
-- form gives, and takes no further token.  Unsplit, it would read as a flag
-- named `--strip=Log` whose value is the path after it.
splitCodemodArgv (tok :: rest) mode cargs paths =
  if startsWith "--" tok then match codemodFlagEq tok
    Some (nm, v) => splitCodemodArgv rest mode (v :: nm :: cargs) paths
    None => match rest
      v :: rest2 => splitCodemodArgv rest2 mode (v :: tok :: cargs) paths
      [] => Err "medaka codemod: flag `\{tok}` requires a value"
  else
    splitCodemodArgv rest mode cargs (tok :: paths)

codemodModesClash : Result String a
codemodModesClash =
  Err "medaka codemod: --stdout --write are mutually exclusive; pass one"

-- The two halves of a `--flag=value` token.  A leading `=` (`--=v`) names no
-- flag, and is left for the codemod's own `mk` to reject by name.
codemodFlagEq : String -> Option (String, String)
codemodFlagEq tok = do
  i <- stringIndexOf "=" tok
  if i <= 2 then
    None
  else
    Some (stringSlice 0 i tok, stringSlice (i + 1) (stringLength tok) tok)
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Ty" true) (mem "Loc" false) (mem "Decl" true) (mem "mapTyInDecl" false) (mem "EffAtomTy" true) (mem "effAtomSurface" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "parseResult" false) (mem "ParseError" false) (mem "parseSourceSyntaxPairs" false))))
(DUse false (UseGroup ("frontend" "lexer") ((mem "tokenizeWithOffsetPairs" false))))
(DUse false (UseGroup ("frontend" "parse_result") ((mem "parsedDecls" false))))
(DUse false (UseGroup ("tools" "codemod_decl") ((mem "DeclFault" true) (mem "deleteDecls" false) (mem "replaceDecl" false))))
(DUse false (UseGroup ("tools" "fmt") ((mem "formatRewritten" false))))
(DUse false (UseGroup ("support" "util") ((mem "escStr" false) (mem "reverseL" false) (mem "listLen" false) (mem "lookupAssoc" false) (mem "splitOnChar" false) (mem "joinNl" false) (mem "anyList" false) (mem "dedupBy" false) (mem "startsWith" false))))
(DData Public "CodeMode" () ((variant "CmDry" (ConPos)) (variant "CmWrite" (ConPos)) (variant "CmStdout" (ConPos))) ())
(DData Public "Rewrite" () ((variant "PerDecl" (ConPos (TyFun (TyCon "Decl") (TyTuple (TyCon "Decl") (TyCon "Bool"))))) (variant "WholeText" (ConPos (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "DeclFault")) (TyCon "String")))))) ())
(DData Public "Codemod" () ((variant "Codemod" (ConNamed (field "name" (TyCon "String")) (field "descr" (TyCon "String")) (field "argHelp" (TyCon "String")) (field "mk" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Rewrite")))) (field "warn" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String")))))))) ())
(DData Public "CodemodFault" () ((variant "Unparsed" (ConPos (TyCon "ParseError"))) (variant "KeptAsWritten" (ConPos (TyCon "Int"))) (variant "Undeclared" (ConPos (TyCon "DeclFault")))) ())
(DTypeSig false "allCodemods" (TyApp (TyCon "List") (TyCon "Codemod")))
(DFunDef false "allCodemods" () (EListLit (EVar "effectLabelsCodemod") (EVar "deleteDeclCodemod") (EVar "replaceDeclCodemod")))
(DTypeSig false "deleteDeclCodemod" (TyCon "Codemod"))
(DFunDef false "deleteDeclCodemod" () (ERecordCreate "Codemod" ((fa "name" (ELit (LString "delete-decl"))) (fa "descr" (ELit (LString "delete a top-level declaration: its signature, clauses, attributes and the comment above it"))) (fa "argHelp" (ELit (LString "--name f,g   (each file named must declare every one)"))) (fa "mk" (EVar "mkDeleteDecl")) (fa "warn" (ELam (PWild PWild) (EListLit))))))
(DTypeSig false "replaceDeclCodemod" (TyCon "Codemod"))
(DFunDef false "replaceDeclCodemod" () (ERecordCreate "Codemod" ((fa "name" (ELit (LString "replace-decl"))) (fa "descr" (ELit (LString "put a text in the place of a top-level declaration, its comment and signature included"))) (fa "argHelp" (ELit (LString "--name f   --text <source>   (the file must declare it)"))) (fa "mk" (EVar "mkReplaceDecl")) (fa "warn" (ELam (PWild PWild) (EListLit))))))
(DTypeSig false "mkDeleteDecl" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Rewrite"))))
(DFunDef false "mkDeleteDecl" ((PList (PLit (LString "--name")) (PVar "names"))) (EMatch (EApp (EApp (EVar "filter") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (ELit (LString ""))))) (EApp (EApp (EVar "splitOnChar") (ELit (LChar ","))) (EVar "names"))) (arm (PList) () (EApp (EVar "Err") (ELit (LString "--name needs the name of a declaration")))) (arm (PVar "wanted") () (EApp (EVar "Ok") (EApp (EVar "WholeText") (EApp (EVar "deleteDecls") (EVar "wanted")))))))
(DFunDef false "mkDeleteDecl" ((PVar "args")) (EApp (EVar "Err") (EApp (EApp (EApp (EVar "declArgsFault") (ELit (LString "--name f,g"))) (EListLit (ELit (LString "--name")))) (EVar "args"))))
(DTypeSig false "mkReplaceDecl" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Rewrite"))))
(DFunDef false "mkReplaceDecl" ((PList (PLit (LString "--name")) (PVar "name") (PLit (LString "--text")) (PVar "text"))) (EApp (EApp (EVar "replacing") (EVar "name")) (EVar "text")))
(DFunDef false "mkReplaceDecl" ((PList (PLit (LString "--text")) (PVar "text") (PLit (LString "--name")) (PVar "name"))) (EApp (EApp (EVar "replacing") (EVar "name")) (EVar "text")))
(DFunDef false "mkReplaceDecl" ((PVar "args")) (EApp (EVar "Err") (EApp (EApp (EApp (EVar "declArgsFault") (ELit (LString "--name f --text <source>"))) (EListLit (ELit (LString "--name")) (ELit (LString "--text")))) (EVar "args"))))
(DTypeSig false "replacing" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Rewrite")))))
(DFunDef false "replacing" (PWild (PLit (LString ""))) (EApp (EVar "Err") (ELit (LString "--text is empty; `medaka codemod delete-decl` deletes a declaration"))))
(DFunDef false "replacing" ((PVar "name") (PVar "text")) (EApp (EVar "Ok") (EApp (EVar "WholeText") (EApp (EApp (EVar "replaceDecl") (EVar "name")) (EVar "text")))))
(DTypeSig false "declArgsFault" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))))
(DFunDef false "declArgsFault" ((PVar "wanted") (PVar "known") (PVar "args")) (ELetGroup ((lgb "go" (clause ((PCons (PVar "flag") (PCons PWild (PVar "rest")))) (EIf (EApp (EApp (EVar "elem") (EVar "flag")) (EVar "known")) (EApp (EVar "go") (EVar "rest")) (EBinOp "++" (EBinOp "++" (ELit (LString "unknown argument '")) (EApp (EVar "$core.display") (EVar "flag"))) (ELit (LString "'"))))) (clause (PWild) (EBinOp "++" (EBinOp "++" (ELit (LString "needs ")) (EApp (EVar "$core.display") (EVar "wanted"))) (ELit (LString ", each once")))))) (EApp (EVar "go") (EVar "args"))))
(DTypeSig false "effectLabelsCodemod" (TyCon "Codemod"))
(DFunDef false "effectLabelsCodemod" () (ERecordCreate "Codemod" ((fa "name" (ELit (LString "effect-labels"))) (fa "descr" (ELit (LString "strip and/or rename effect-row labels (e.g. <Rand>, <Net>, …)"))) (fa "argHelp" (ELit (LString "--strip L1,L2   --rename Old=New   (repeatable)"))) (fa "mk" (EVar "mkEffectLabels")) (fa "warn" (EVar "warnEffectLabels")))))
(DTypeSig false "codemodName" (TyFun (TyCon "Codemod") (TyCon "String")))
(DFunDef false "codemodName" ((PRec "Codemod" ((rf "name" None)) true)) (EVar "name"))
(DTypeSig false "codemodDescr" (TyFun (TyCon "Codemod") (TyCon "String")))
(DFunDef false "codemodDescr" ((PRec "Codemod" ((rf "descr" None)) true)) (EVar "descr"))
(DTypeSig false "codemodArgHelp" (TyFun (TyCon "Codemod") (TyCon "String")))
(DFunDef false "codemodArgHelp" ((PRec "Codemod" ((rf "argHelp" None)) true)) (EVar "argHelp"))
(DTypeSig true "codemodMk" (TyFun (TyCon "Codemod") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Rewrite")))))
(DFunDef false "codemodMk" ((PRec "Codemod" ((rf "mk" None)) true) (PVar "args")) (EApp (EVar "mk") (EVar "args")))
(DTypeSig true "codemodWarnDecls" (TyFun (TyCon "Codemod") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "codemodWarnDecls" ((PRec "Codemod" ((rf "warn" None)) true) (PVar "args") (PVar "decls")) (EApp (EApp (EVar "warn") (EVar "args")) (EVar "decls")))
(DTypeSig true "findCodemod" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Codemod"))))
(DFunDef false "findCodemod" ((PVar "name")) (EApp (EApp (EVar "find") (ELam ((PVar "c")) (EBinOp "==" (EApp (EVar "codemodName") (EVar "c")) (EVar "name")))) (EVar "allCodemods")))
(DTypeSig true "codemodListing" (TyCon "String"))
(DFunDef false "codemodListing" () (EApp (EVar "joinNl") (EApp (EApp (EVar "map") (EVar "codemodListingLine")) (EVar "allCodemods"))))
(DTypeSig false "codemodListingLine" (TyFun (TyCon "Codemod") (TyCon "String")))
(DFunDef false "codemodListingLine" ((PVar "c")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EApp (EVar "codemodName") (EVar "c")))) (ELit (LString " — "))) (EApp (EVar "$core.display") (EApp (EVar "codemodDescr") (EVar "c")))) (ELit (LString "\n    "))) (EApp (EVar "$core.display") (EApp (EVar "codemodArgHelp") (EVar "c")))) (ELit (LString ""))))
(DTypeSig true "rewriteText" (TyFun (TyCon "Rewrite") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "CodemodFault")) (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "rewriteText" ((PCon "PerDecl" (PVar "xf")) (PVar "src")) (EApp (EApp (EVar "codemodSource") (EVar "xf")) (EVar "src")))
(DFunDef false "rewriteText" ((PCon "WholeText" (PVar "edit")) (PVar "src")) (EMatch (EApp (EVar "edit") (EVar "src")) (arm (PCon "Err" (PCon "SourceUnparsed" (PVar "e"))) () (EApp (EVar "Err") (EApp (EVar "Unparsed") (EVar "e")))) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "Err") (EApp (EVar "Undeclared") (EVar "why")))) (arm (PCon "Ok" (PVar "out")) () (EApp (EVar "Ok") (EIf (EBinOp "==" (EVar "out") (EVar "src")) (EVar "None") (EApp (EVar "Some") (EVar "out")))))))
(DTypeSig true "codemodSource" (TyFun (TyFun (TyCon "Decl") (TyTuple (TyCon "Decl") (TyCon "Bool"))) (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "CodemodFault")) (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "codemodSource" ((PVar "xf") (PVar "src")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "Unparsed")) (EApp (EVar "parseResult") (EVar "src")))) (ELam (PWild) (ELet false (PTuple (PVar "toks") (PVar "pairs")) (EApp (EVar "tokenizeWithOffsetPairs") (EVar "src")) (ELet false (PVar "parsed") (EApp (EApp (EVar "optionOrPanic") (ELit (LString "parse error"))) (EApp (EApp (EApp (EVar "parseSourceSyntaxPairs") (EVar "src")) (EVar "toks")) (EVar "pairs"))) (ELet false (PVar "rewritten") (EApp (EApp (EVar "map") (EVar "xf")) (EApp (EVar "parsedDecls") (EVar "parsed"))) (EIf (EApp (EApp (EVar "any") (EVar "snd")) (EVar "rewritten")) (EApp (EApp (EVar "mapErr") (EVar "KeptAsWritten")) (EApp (EApp (EVar "map") (EVar "Some")) (EApp (EApp (EApp (EVar "formatRewritten") (EVar "src")) (EVar "parsed")) (EVar "rewritten")))) (EApp (EVar "Ok") (EVar "None")))))))))
(DData Private "EffAction" () ((variant "ADrop" (ConPos)) (variant "ARename" (ConPos (TyCon "String")))) ())
(DTypeSig false "mkEffectLabels" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Rewrite"))))
(DFunDef false "mkEffectLabels" ((PVar "args")) (EMatch (EApp (EApp (EVar "parseEffectArgs") (EVar "args")) (EListLit)) (arm (PCon "Err" (PVar "msg")) () (EApp (EVar "Err") (EVar "msg"))) (arm (PCon "Ok" (PList)) () (EApp (EVar "Err") (ELit (LString "need at least one --strip <labels> or --rename Old=New")))) (arm (PCon "Ok" (PVar "acts")) () (EApp (EVar "Ok") (EApp (EVar "PerDecl") (EApp (EVar "mapTyInDecl") (EApp (EVar "effTyNode") (EVar "acts"))))))))
(DTypeSig false "parseEffectArgs" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "EffAction"))) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "EffAction")))))))
(DFunDef false "parseEffectArgs" ((PList) (PVar "acc")) (EApp (EVar "Ok") (EApp (EVar "reverseL") (EVar "acc"))))
(DFunDef false "parseEffectArgs" ((PCons (PLit (LString "--strip")) (PCons (PVar "v") (PVar "rest"))) (PVar "acc")) (EApp (EApp (EVar "parseEffectArgs") (EVar "rest")) (EApp (EApp (EVar "prependDrops") (EApp (EApp (EVar "splitOnChar") (ELit (LChar ","))) (EVar "v"))) (EVar "acc"))))
(DFunDef false "parseEffectArgs" ((PCons (PLit (LString "--rename")) (PCons (PVar "v") (PVar "rest"))) (PVar "acc")) (EMatch (EApp (EApp (EVar "splitOnChar") (ELit (LChar "="))) (EVar "v")) (arm (PList (PVar "old") (PVar "nw")) () (EIf (EBinOp "||" (EBinOp "==" (EVar "old") (ELit (LString ""))) (EBinOp "==" (EVar "nw") (ELit (LString "")))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "--rename expects Old=New, got '")) (EApp (EVar "$core.display") (EVar "v"))) (ELit (LString "'")))) (EApp (EApp (EVar "parseEffectArgs") (EVar "rest")) (EBinOp "::" (ETuple (EVar "old") (EApp (EVar "ARename") (EVar "nw"))) (EVar "acc"))))) (arm PWild () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "--rename expects Old=New, got '")) (EApp (EVar "$core.display") (EVar "v"))) (ELit (LString "'")))))))
(DFunDef false "parseEffectArgs" ((PList (PLit (LString "--strip"))) PWild) (EApp (EVar "Err") (ELit (LString "--strip requires a value (e.g. --strip Rand,Net)"))))
(DFunDef false "parseEffectArgs" ((PList (PLit (LString "--rename"))) PWild) (EApp (EVar "Err") (ELit (LString "--rename requires a value (e.g. --rename Old=New)"))))
(DFunDef false "parseEffectArgs" ((PCons (PVar "x") PWild) PWild) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "unknown argument '")) (EApp (EVar "$core.display") (EVar "x"))) (ELit (LString "'")))))
(DTypeSig false "prependDrops" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "EffAction"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "EffAction"))))))
(DFunDef false "prependDrops" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "prependDrops" ((PCons (PVar "n") (PVar "ns")) (PVar "acc")) (EIf (EBinOp "==" (EVar "n") (ELit (LString ""))) (EApp (EApp (EVar "prependDrops") (EVar "ns")) (EVar "acc")) (EApp (EApp (EVar "prependDrops") (EVar "ns")) (EBinOp "::" (ETuple (EVar "n") (EVar "ADrop")) (EVar "acc")))))
(DTypeSig false "effTyNode" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "EffAction"))) (TyFun (TyCon "Ty") (TyTuple (TyCon "Ty") (TyCon "Bool")))))
(DFunDef false "effTyNode" ((PVar "acts") (PCon "TyEffect" (PVar "es") (PVar "tail") (PVar "t"))) (EApp (EApp (EApp (EApp (EVar "rewriteRow") (EVar "acts")) (EVar "es")) (EVar "tail")) (EVar "t")))
(DFunDef false "effTyNode" ((PVar "acts") (PCon "TyRow" (PVar "es") (PVar "tail") (PVar "l"))) (EApp (EApp (EApp (EApp (EVar "rewriteBareRow") (EVar "acts")) (EVar "es")) (EVar "tail")) (EVar "l")))
(DFunDef false "effTyNode" (PWild (PVar "ty")) (ETuple (EVar "ty") (EVar "False")))
(DTypeSig false "rewriteRow" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "EffAction"))) (TyFun (TyApp (TyCon "List") (TyCon "EffAtomTy")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Ty") (TyTuple (TyCon "Ty") (TyCon "Bool")))))))
(DFunDef false "rewriteRow" ((PVar "acts") (PVar "es") (PVar "tail") (PVar "t")) (EBlock (DoLet false false (PTuple (PVar "deduped") (PVar "changed")) (EApp (EApp (EVar "rewriteAtoms") (EVar "acts")) (EVar "es"))) (DoExpr (EMatch (EVar "deduped") (arm (PList) () (EMatch (EVar "tail") (arm (PList) () (EIf (EVar "changed") (ETuple (EVar "t") (EVar "True")) (ETuple (EApp (EApp (EApp (EVar "TyEffect") (EListLit)) (EListLit)) (EVar "t")) (EVar "False")))) (arm PWild () (ETuple (EApp (EApp (EApp (EVar "TyEffect") (EListLit)) (EVar "tail")) (EVar "t")) (EVar "changed"))))) (arm PWild () (ETuple (EApp (EApp (EApp (EVar "TyEffect") (EVar "deduped")) (EVar "tail")) (EVar "t")) (EVar "changed")))))))
(DTypeSig false "rewriteBareRow" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "EffAction"))) (TyFun (TyApp (TyCon "List") (TyCon "EffAtomTy")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyTuple (TyCon "Ty") (TyCon "Bool")))))))
(DFunDef false "rewriteBareRow" ((PVar "acts") (PVar "es") (PVar "tail") (PVar "l")) (EBlock (DoLet false false (PTuple (PVar "deduped") (PVar "changed")) (EApp (EApp (EVar "rewriteAtoms") (EVar "acts")) (EVar "es"))) (DoExpr (ETuple (EApp (EApp (EApp (EVar "TyRow") (EVar "deduped")) (EVar "tail")) (EVar "l")) (EVar "changed")))))
(DTypeSig false "rewriteAtoms" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "EffAction"))) (TyFun (TyApp (TyCon "List") (TyCon "EffAtomTy")) (TyTuple (TyApp (TyCon "List") (TyCon "EffAtomTy")) (TyCon "Bool")))))
(DFunDef false "rewriteAtoms" ((PVar "acts") (PVar "es")) (EBlock (DoLet false false (PVar "stepped") (EApp (EApp (EVar "map") (EApp (EVar "applyAtom") (EVar "acts"))) (EVar "es"))) (DoLet false false (PVar "anyChanged") (EApp (EApp (EVar "anyList") (EVar "sndB")) (EVar "stepped"))) (DoLet false false (PVar "kept") (EApp (EVar "collectKept") (EVar "stepped"))) (DoLet false false (PVar "deduped") (EApp (EVar "dedupeAtoms") (EVar "kept"))) (DoLet false false (PVar "dedupChanged") (EBinOp "/=" (EApp (EVar "listLen") (EVar "deduped")) (EApp (EVar "listLen") (EVar "kept")))) (DoExpr (ETuple (EVar "deduped") (EBinOp "||" (EVar "anyChanged") (EVar "dedupChanged"))))))
(DTypeSig false "applyAtom" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "EffAction"))) (TyFun (TyCon "EffAtomTy") (TyTuple (TyApp (TyCon "Option") (TyCon "EffAtomTy")) (TyCon "Bool")))))
(DFunDef false "applyAtom" ((PVar "acts") (PVar "a")) (EMatch (EApp (EApp (EVar "lookupAssoc") (EFieldAccess (EVar "a") "eatLabel")) (EVar "acts")) (arm (PCon "None") () (ETuple (EApp (EVar "Some") (EVar "a")) (EVar "False"))) (arm (PCon "Some" (PCon "ADrop")) () (ETuple (EVar "None") (EVar "True"))) (arm (PCon "Some" (PCon "ARename" (PVar "nw"))) () (ETuple (EApp (EVar "Some") (EVariantUpdate "EffAtomTy" (EVar "a") ((fa "eatLabel" (EVar "nw"))))) (EVar "True")))))
(DTypeSig false "sndB" (TyFun (TyTuple (TyVar "a") (TyCon "Bool")) (TyCon "Bool")))
(DFunDef false "sndB" ((PTuple PWild (PVar "b"))) (EVar "b"))
(DTypeSig false "collectKept" (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Option") (TyCon "EffAtomTy")) (TyCon "Bool"))) (TyApp (TyCon "List") (TyCon "EffAtomTy"))))
(DFunDef false "collectKept" ((PList)) (EListLit))
(DFunDef false "collectKept" ((PCons (PTuple (PCon "None") PWild) (PVar "rest"))) (EApp (EVar "collectKept") (EVar "rest")))
(DFunDef false "collectKept" ((PCons (PTuple (PCon "Some" (PVar "a")) PWild) (PVar "rest"))) (EBinOp "::" (EVar "a") (EApp (EVar "collectKept") (EVar "rest"))))
(DTypeSig false "dedupeAtoms" (TyFun (TyApp (TyCon "List") (TyCon "EffAtomTy")) (TyApp (TyCon "List") (TyCon "EffAtomTy"))))
(DFunDef false "dedupeAtoms" ((PVar "xs")) (EApp (EApp (EVar "dedupBy") (EVar "atomKey")) (EVar "xs")))
(DTypeSig false "atomKey" (TyFun (TyCon "EffAtomTy") (TyCon "String")))
(DFunDef false "atomKey" ((PVar "a")) (EApp (EApp (EVar "effAtomSurface") (EVar "escStr")) (EVar "a")))
(DTypeSig false "warnEffectLabels" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "warnEffectLabels" ((PVar "args") (PVar "decls")) (EMatch (EApp (EApp (EVar "parseEffectArgs") (EVar "args")) (EListLit)) (arm (PCon "Err" PWild) () (EListLit)) (arm (PCon "Ok" (PVar "acts")) () (EApp (EApp (EVar "flatMap") (EApp (EVar "declEffectWarn") (EVar "acts"))) (EVar "decls")))))
(DTypeSig false "declEffectWarn" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "EffAction"))) (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "declEffectWarn" ((PVar "acts") (PCon "DEffect" PWild (PVar "name") PWild PWild PWild PWild)) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "name")) (EVar "acts")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" PWild) () (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "'effect ")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "' is declared here but effect-labels targets "))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "; the declaration is left untouched")))))))
(DFunDef false "declEffectWarn" ((PVar "acts") (PCon "DAttrib" PWild (PVar "d"))) (EApp (EApp (EVar "declEffectWarn") (EVar "acts")) (EVar "d")))
(DFunDef false "declEffectWarn" (PWild PWild) (EListLit))
(DTypeSig true "codemodHelpText" (TyCon "String"))
(DFunDef false "codemodHelpText" () (EApp (EVar "stringConcat") (EListLit (ELit (LString "medaka codemod — Apply a named source-preserving AST transform\n")) (ELit (LString "\n")) (ELit (LString "Usage:\n")) (ELit (LString "  medaka codemod <name> [flags] [--write|--stdout] <paths...>\n")) (ELit (LString "\n")) (ELit (LString "  (default)  dry-run: prints \"would rewrite: <file>\" per changed file,\n")) (ELit (LString "             exits 1 if any file would change. Never writes.\n")) (ELit (LString "  --write    rewrite only the files that actually change\n")) (ELit (LString "  --stdout   print one file's result (single file only)\n")) (ELit (LString "\n")) (ELit (LString "Any other --flag consumes the next token as its value, passed to the\n")) (ELit (LString "named codemod. Run `medaka codemod` with no arguments to list the\n")) (ELit (LString "available codemods.\n")) (ELit (LString "\n")) (ELit (LString "`medaka codemod <name> --help` prints this text and the codemods with\n")) (ELit (LString "their flags.\n")))))
(DTypeSig true "splitCodemodArgv" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CodeMode") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "CodeMode") (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))))
(DFunDef false "splitCodemodArgv" ((PList) (PVar "mode") (PVar "cargs") (PVar "paths")) (EApp (EVar "Ok") (ETuple (EVar "mode") (EApp (EVar "reverseL") (EVar "cargs")) (EApp (EVar "reverseL") (EVar "paths")))))
(DFunDef false "splitCodemodArgv" ((PCons (PLit (LString "--write")) PWild) (PCon "CmStdout") PWild PWild) (EVar "codemodModesClash"))
(DFunDef false "splitCodemodArgv" ((PCons (PLit (LString "--stdout")) PWild) (PCon "CmWrite") PWild PWild) (EVar "codemodModesClash"))
(DFunDef false "splitCodemodArgv" ((PCons (PLit (LString "--write")) (PVar "rest")) PWild (PVar "cargs") (PVar "paths")) (EApp (EApp (EApp (EApp (EVar "splitCodemodArgv") (EVar "rest")) (EVar "CmWrite")) (EVar "cargs")) (EVar "paths")))
(DFunDef false "splitCodemodArgv" ((PCons (PLit (LString "--stdout")) (PVar "rest")) PWild (PVar "cargs") (PVar "paths")) (EApp (EApp (EApp (EApp (EVar "splitCodemodArgv") (EVar "rest")) (EVar "CmStdout")) (EVar "cargs")) (EVar "paths")))
(DFunDef false "splitCodemodArgv" ((PCons (PVar "tok") (PVar "rest")) (PVar "mode") (PVar "cargs") (PVar "paths")) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "--"))) (EVar "tok")) (EMatch (EApp (EVar "codemodFlagEq") (EVar "tok")) (arm (PCon "Some" (PTuple (PVar "nm") (PVar "v"))) () (EApp (EApp (EApp (EApp (EVar "splitCodemodArgv") (EVar "rest")) (EVar "mode")) (EBinOp "::" (EVar "v") (EBinOp "::" (EVar "nm") (EVar "cargs")))) (EVar "paths"))) (arm (PCon "None") () (EMatch (EVar "rest") (arm (PCons (PVar "v") (PVar "rest2")) () (EApp (EApp (EApp (EApp (EVar "splitCodemodArgv") (EVar "rest2")) (EVar "mode")) (EBinOp "::" (EVar "v") (EBinOp "::" (EVar "tok") (EVar "cargs")))) (EVar "paths"))) (arm (PList) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka codemod: flag `")) (EApp (EVar "$core.display") (EVar "tok"))) (ELit (LString "` requires a value")))))))) (EApp (EApp (EApp (EApp (EVar "splitCodemodArgv") (EVar "rest")) (EVar "mode")) (EVar "cargs")) (EBinOp "::" (EVar "tok") (EVar "paths")))))
(DTypeSig false "codemodModesClash" (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyVar "a")))
(DFunDef false "codemodModesClash" () (EApp (EVar "Err") (ELit (LString "medaka codemod: --stdout --write are mutually exclusive; pass one"))))
(DTypeSig false "codemodFlagEq" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "codemodFlagEq" ((PVar "tok")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "stringIndexOf") (ELit (LString "="))) (EVar "tok"))) (ELam ((PVar "i")) (EIf (EBinOp "<=" (EVar "i") (ELit (LInt 2))) (EVar "None") (EApp (EVar "Some") (ETuple (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EVar "i")) (EVar "tok")) (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EVar "stringLength") (EVar "tok"))) (EVar "tok"))))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Ty" true) (mem "Loc" false) (mem "Decl" true) (mem "mapTyInDecl" false) (mem "EffAtomTy" true) (mem "effAtomSurface" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "parseResult" false) (mem "ParseError" false) (mem "parseSourceSyntaxPairs" false))))
(DUse false (UseGroup ("frontend" "lexer") ((mem "tokenizeWithOffsetPairs" false))))
(DUse false (UseGroup ("frontend" "parse_result") ((mem "parsedDecls" false))))
(DUse false (UseGroup ("tools" "codemod_decl") ((mem "DeclFault" true) (mem "deleteDecls" false) (mem "replaceDecl" false))))
(DUse false (UseGroup ("tools" "fmt") ((mem "formatRewritten" false))))
(DUse false (UseGroup ("support" "util") ((mem "escStr" false) (mem "reverseL" false) (mem "listLen" false) (mem "lookupAssoc" false) (mem "splitOnChar" false) (mem "joinNl" false) (mem "anyList" false) (mem "dedupBy" false) (mem "startsWith" false))))
(DData Public "CodeMode" () ((variant "CmDry" (ConPos)) (variant "CmWrite" (ConPos)) (variant "CmStdout" (ConPos))) ())
(DData Public "Rewrite" () ((variant "PerDecl" (ConPos (TyFun (TyCon "Decl") (TyTuple (TyCon "Decl") (TyCon "Bool"))))) (variant "WholeText" (ConPos (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "DeclFault")) (TyCon "String")))))) ())
(DData Public "Codemod" () ((variant "Codemod" (ConNamed (field "name" (TyCon "String")) (field "descr" (TyCon "String")) (field "argHelp" (TyCon "String")) (field "mk" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Rewrite")))) (field "warn" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String")))))))) ())
(DData Public "CodemodFault" () ((variant "Unparsed" (ConPos (TyCon "ParseError"))) (variant "KeptAsWritten" (ConPos (TyCon "Int"))) (variant "Undeclared" (ConPos (TyCon "DeclFault")))) ())
(DTypeSig false "allCodemods" (TyApp (TyCon "List") (TyCon "Codemod")))
(DFunDef false "allCodemods" () (EListLit (EVar "effectLabelsCodemod") (EVar "deleteDeclCodemod") (EVar "replaceDeclCodemod")))
(DTypeSig false "deleteDeclCodemod" (TyCon "Codemod"))
(DFunDef false "deleteDeclCodemod" () (ERecordCreate "Codemod" ((fa "name" (ELit (LString "delete-decl"))) (fa "descr" (ELit (LString "delete a top-level declaration: its signature, clauses, attributes and the comment above it"))) (fa "argHelp" (ELit (LString "--name f,g   (each file named must declare every one)"))) (fa "mk" (EVar "mkDeleteDecl")) (fa "warn" (ELam (PWild PWild) (EListLit))))))
(DTypeSig false "replaceDeclCodemod" (TyCon "Codemod"))
(DFunDef false "replaceDeclCodemod" () (ERecordCreate "Codemod" ((fa "name" (ELit (LString "replace-decl"))) (fa "descr" (ELit (LString "put a text in the place of a top-level declaration, its comment and signature included"))) (fa "argHelp" (ELit (LString "--name f   --text <source>   (the file must declare it)"))) (fa "mk" (EVar "mkReplaceDecl")) (fa "warn" (ELam (PWild PWild) (EListLit))))))
(DTypeSig false "mkDeleteDecl" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Rewrite"))))
(DFunDef false "mkDeleteDecl" ((PList (PLit (LString "--name")) (PVar "names"))) (EMatch (EApp (EApp (EMethodRef "filter") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (ELit (LString ""))))) (EApp (EApp (EVar "splitOnChar") (ELit (LChar ","))) (EVar "names"))) (arm (PList) () (EApp (EVar "Err") (ELit (LString "--name needs the name of a declaration")))) (arm (PVar "wanted") () (EApp (EVar "Ok") (EApp (EVar "WholeText") (EApp (EVar "deleteDecls") (EVar "wanted")))))))
(DFunDef false "mkDeleteDecl" ((PVar "args")) (EApp (EVar "Err") (EApp (EApp (EApp (EVar "declArgsFault") (ELit (LString "--name f,g"))) (EListLit (ELit (LString "--name")))) (EVar "args"))))
(DTypeSig false "mkReplaceDecl" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Rewrite"))))
(DFunDef false "mkReplaceDecl" ((PList (PLit (LString "--name")) (PVar "name") (PLit (LString "--text")) (PVar "text"))) (EApp (EApp (EVar "replacing") (EVar "name")) (EVar "text")))
(DFunDef false "mkReplaceDecl" ((PList (PLit (LString "--text")) (PVar "text") (PLit (LString "--name")) (PVar "name"))) (EApp (EApp (EVar "replacing") (EVar "name")) (EVar "text")))
(DFunDef false "mkReplaceDecl" ((PVar "args")) (EApp (EVar "Err") (EApp (EApp (EApp (EVar "declArgsFault") (ELit (LString "--name f --text <source>"))) (EListLit (ELit (LString "--name")) (ELit (LString "--text")))) (EVar "args"))))
(DTypeSig false "replacing" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Rewrite")))))
(DFunDef false "replacing" (PWild (PLit (LString ""))) (EApp (EVar "Err") (ELit (LString "--text is empty; `medaka codemod delete-decl` deletes a declaration"))))
(DFunDef false "replacing" ((PVar "name") (PVar "text")) (EApp (EVar "Ok") (EApp (EVar "WholeText") (EApp (EApp (EVar "replaceDecl") (EVar "name")) (EVar "text")))))
(DTypeSig false "declArgsFault" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))))
(DFunDef false "declArgsFault" ((PVar "wanted") (PVar "known") (PVar "args")) (ELetGroup ((lgb "go" (clause ((PCons (PVar "flag") (PCons PWild (PVar "rest")))) (EIf (EApp (EApp (EDictApp "elem") (EVar "flag")) (EVar "known")) (EApp (EVar "go") (EVar "rest")) (EBinOp "++" (EBinOp "++" (ELit (LString "unknown argument '")) (EApp (EVar "$core.display") (EVar "flag"))) (ELit (LString "'"))))) (clause (PWild) (EBinOp "++" (EBinOp "++" (ELit (LString "needs ")) (EApp (EVar "$core.display") (EVar "wanted"))) (ELit (LString ", each once")))))) (EApp (EVar "go") (EVar "args"))))
(DTypeSig false "effectLabelsCodemod" (TyCon "Codemod"))
(DFunDef false "effectLabelsCodemod" () (ERecordCreate "Codemod" ((fa "name" (ELit (LString "effect-labels"))) (fa "descr" (ELit (LString "strip and/or rename effect-row labels (e.g. <Rand>, <Net>, …)"))) (fa "argHelp" (ELit (LString "--strip L1,L2   --rename Old=New   (repeatable)"))) (fa "mk" (EVar "mkEffectLabels")) (fa "warn" (EVar "warnEffectLabels")))))
(DTypeSig false "codemodName" (TyFun (TyCon "Codemod") (TyCon "String")))
(DFunDef false "codemodName" ((PRec "Codemod" ((rf "name" None)) true)) (EVar "name"))
(DTypeSig false "codemodDescr" (TyFun (TyCon "Codemod") (TyCon "String")))
(DFunDef false "codemodDescr" ((PRec "Codemod" ((rf "descr" None)) true)) (EVar "descr"))
(DTypeSig false "codemodArgHelp" (TyFun (TyCon "Codemod") (TyCon "String")))
(DFunDef false "codemodArgHelp" ((PRec "Codemod" ((rf "argHelp" None)) true)) (EVar "argHelp"))
(DTypeSig true "codemodMk" (TyFun (TyCon "Codemod") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Rewrite")))))
(DFunDef false "codemodMk" ((PRec "Codemod" ((rf "mk" None)) true) (PVar "args")) (EApp (EVar "mk") (EVar "args")))
(DTypeSig true "codemodWarnDecls" (TyFun (TyCon "Codemod") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "codemodWarnDecls" ((PRec "Codemod" ((rf "warn" None)) true) (PVar "args") (PVar "decls")) (EApp (EApp (EVar "warn") (EVar "args")) (EVar "decls")))
(DTypeSig true "findCodemod" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Codemod"))))
(DFunDef false "findCodemod" ((PVar "name")) (EApp (EApp (EDictApp "find") (ELam ((PVar "c")) (EBinOp "==" (EApp (EVar "codemodName") (EVar "c")) (EVar "name")))) (EVar "allCodemods")))
(DTypeSig true "codemodListing" (TyCon "String"))
(DFunDef false "codemodListing" () (EApp (EVar "joinNl") (EApp (EApp (EMethodRef "map") (EVar "codemodListingLine")) (EVar "allCodemods"))))
(DTypeSig false "codemodListingLine" (TyFun (TyCon "Codemod") (TyCon "String")))
(DFunDef false "codemodListingLine" ((PVar "c")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EApp (EVar "codemodName") (EVar "c")))) (ELit (LString " — "))) (EApp (EVar "$core.display") (EApp (EVar "codemodDescr") (EVar "c")))) (ELit (LString "\n    "))) (EApp (EVar "$core.display") (EApp (EVar "codemodArgHelp") (EVar "c")))) (ELit (LString ""))))
(DTypeSig true "rewriteText" (TyFun (TyCon "Rewrite") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "CodemodFault")) (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "rewriteText" ((PCon "PerDecl" (PVar "xf")) (PVar "src")) (EApp (EApp (EVar "codemodSource") (EVar "xf")) (EVar "src")))
(DFunDef false "rewriteText" ((PCon "WholeText" (PVar "edit")) (PVar "src")) (EMatch (EApp (EVar "edit") (EVar "src")) (arm (PCon "Err" (PCon "SourceUnparsed" (PVar "e"))) () (EApp (EVar "Err") (EApp (EVar "Unparsed") (EVar "e")))) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "Err") (EApp (EVar "Undeclared") (EVar "why")))) (arm (PCon "Ok" (PVar "out")) () (EApp (EVar "Ok") (EIf (EBinOp "==" (EVar "out") (EVar "src")) (EVar "None") (EApp (EVar "Some") (EVar "out")))))))
(DTypeSig true "codemodSource" (TyFun (TyFun (TyCon "Decl") (TyTuple (TyCon "Decl") (TyCon "Bool"))) (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "CodemodFault")) (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "codemodSource" ((PVar "xf") (PVar "src")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "Unparsed")) (EApp (EVar "parseResult") (EVar "src")))) (ELam (PWild) (ELet false (PTuple (PVar "toks") (PVar "pairs")) (EApp (EVar "tokenizeWithOffsetPairs") (EVar "src")) (ELet false (PVar "parsed") (EApp (EApp (EVar "optionOrPanic") (ELit (LString "parse error"))) (EApp (EApp (EApp (EVar "parseSourceSyntaxPairs") (EVar "src")) (EVar "toks")) (EVar "pairs"))) (ELet false (PVar "rewritten") (EApp (EApp (EMethodRef "map") (EVar "xf")) (EApp (EVar "parsedDecls") (EVar "parsed"))) (EIf (EApp (EApp (EDictApp "any") (EVar "snd")) (EVar "rewritten")) (EApp (EApp (EVar "mapErr") (EVar "KeptAsWritten")) (EApp (EApp (EMethodRef "map") (EVar "Some")) (EApp (EApp (EApp (EVar "formatRewritten") (EVar "src")) (EVar "parsed")) (EVar "rewritten")))) (EApp (EVar "Ok") (EVar "None")))))))))
(DData Private "EffAction" () ((variant "ADrop" (ConPos)) (variant "ARename" (ConPos (TyCon "String")))) ())
(DTypeSig false "mkEffectLabels" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Rewrite"))))
(DFunDef false "mkEffectLabels" ((PVar "args")) (EMatch (EApp (EApp (EVar "parseEffectArgs") (EVar "args")) (EListLit)) (arm (PCon "Err" (PVar "msg")) () (EApp (EVar "Err") (EVar "msg"))) (arm (PCon "Ok" (PList)) () (EApp (EVar "Err") (ELit (LString "need at least one --strip <labels> or --rename Old=New")))) (arm (PCon "Ok" (PVar "acts")) () (EApp (EVar "Ok") (EApp (EVar "PerDecl") (EApp (EVar "mapTyInDecl") (EApp (EVar "effTyNode") (EVar "acts"))))))))
(DTypeSig false "parseEffectArgs" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "EffAction"))) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "EffAction")))))))
(DFunDef false "parseEffectArgs" ((PList) (PVar "acc")) (EApp (EVar "Ok") (EApp (EVar "reverseL") (EVar "acc"))))
(DFunDef false "parseEffectArgs" ((PCons (PLit (LString "--strip")) (PCons (PVar "v") (PVar "rest"))) (PVar "acc")) (EApp (EApp (EVar "parseEffectArgs") (EVar "rest")) (EApp (EApp (EVar "prependDrops") (EApp (EApp (EVar "splitOnChar") (ELit (LChar ","))) (EVar "v"))) (EVar "acc"))))
(DFunDef false "parseEffectArgs" ((PCons (PLit (LString "--rename")) (PCons (PVar "v") (PVar "rest"))) (PVar "acc")) (EMatch (EApp (EApp (EVar "splitOnChar") (ELit (LChar "="))) (EVar "v")) (arm (PList (PVar "old") (PVar "nw")) () (EIf (EBinOp "||" (EBinOp "==" (EVar "old") (ELit (LString ""))) (EBinOp "==" (EVar "nw") (ELit (LString "")))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "--rename expects Old=New, got '")) (EApp (EVar "$core.display") (EVar "v"))) (ELit (LString "'")))) (EApp (EApp (EVar "parseEffectArgs") (EVar "rest")) (EBinOp "::" (ETuple (EVar "old") (EApp (EVar "ARename") (EVar "nw"))) (EVar "acc"))))) (arm PWild () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "--rename expects Old=New, got '")) (EApp (EVar "$core.display") (EVar "v"))) (ELit (LString "'")))))))
(DFunDef false "parseEffectArgs" ((PList (PLit (LString "--strip"))) PWild) (EApp (EVar "Err") (ELit (LString "--strip requires a value (e.g. --strip Rand,Net)"))))
(DFunDef false "parseEffectArgs" ((PList (PLit (LString "--rename"))) PWild) (EApp (EVar "Err") (ELit (LString "--rename requires a value (e.g. --rename Old=New)"))))
(DFunDef false "parseEffectArgs" ((PCons (PVar "x") PWild) PWild) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "unknown argument '")) (EApp (EVar "$core.display") (EVar "x"))) (ELit (LString "'")))))
(DTypeSig false "prependDrops" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "EffAction"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "EffAction"))))))
(DFunDef false "prependDrops" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "prependDrops" ((PCons (PVar "n") (PVar "ns")) (PVar "acc")) (EIf (EBinOp "==" (EVar "n") (ELit (LString ""))) (EApp (EApp (EVar "prependDrops") (EVar "ns")) (EVar "acc")) (EApp (EApp (EVar "prependDrops") (EVar "ns")) (EBinOp "::" (ETuple (EVar "n") (EVar "ADrop")) (EVar "acc")))))
(DTypeSig false "effTyNode" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "EffAction"))) (TyFun (TyCon "Ty") (TyTuple (TyCon "Ty") (TyCon "Bool")))))
(DFunDef false "effTyNode" ((PVar "acts") (PCon "TyEffect" (PVar "es") (PVar "tail") (PVar "t"))) (EApp (EApp (EApp (EApp (EVar "rewriteRow") (EVar "acts")) (EVar "es")) (EVar "tail")) (EVar "t")))
(DFunDef false "effTyNode" ((PVar "acts") (PCon "TyRow" (PVar "es") (PVar "tail") (PVar "l"))) (EApp (EApp (EApp (EApp (EVar "rewriteBareRow") (EVar "acts")) (EVar "es")) (EVar "tail")) (EVar "l")))
(DFunDef false "effTyNode" (PWild (PVar "ty")) (ETuple (EVar "ty") (EVar "False")))
(DTypeSig false "rewriteRow" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "EffAction"))) (TyFun (TyApp (TyCon "List") (TyCon "EffAtomTy")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Ty") (TyTuple (TyCon "Ty") (TyCon "Bool")))))))
(DFunDef false "rewriteRow" ((PVar "acts") (PVar "es") (PVar "tail") (PVar "t")) (EBlock (DoLet false false (PTuple (PVar "deduped") (PVar "changed")) (EApp (EApp (EVar "rewriteAtoms") (EVar "acts")) (EVar "es"))) (DoExpr (EMatch (EVar "deduped") (arm (PList) () (EMatch (EVar "tail") (arm (PList) () (EIf (EVar "changed") (ETuple (EVar "t") (EVar "True")) (ETuple (EApp (EApp (EApp (EVar "TyEffect") (EListLit)) (EListLit)) (EVar "t")) (EVar "False")))) (arm PWild () (ETuple (EApp (EApp (EApp (EVar "TyEffect") (EListLit)) (EVar "tail")) (EVar "t")) (EVar "changed"))))) (arm PWild () (ETuple (EApp (EApp (EApp (EVar "TyEffect") (EVar "deduped")) (EVar "tail")) (EVar "t")) (EVar "changed")))))))
(DTypeSig false "rewriteBareRow" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "EffAction"))) (TyFun (TyApp (TyCon "List") (TyCon "EffAtomTy")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyTuple (TyCon "Ty") (TyCon "Bool")))))))
(DFunDef false "rewriteBareRow" ((PVar "acts") (PVar "es") (PVar "tail") (PVar "l")) (EBlock (DoLet false false (PTuple (PVar "deduped") (PVar "changed")) (EApp (EApp (EVar "rewriteAtoms") (EVar "acts")) (EVar "es"))) (DoExpr (ETuple (EApp (EApp (EApp (EVar "TyRow") (EVar "deduped")) (EVar "tail")) (EVar "l")) (EVar "changed")))))
(DTypeSig false "rewriteAtoms" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "EffAction"))) (TyFun (TyApp (TyCon "List") (TyCon "EffAtomTy")) (TyTuple (TyApp (TyCon "List") (TyCon "EffAtomTy")) (TyCon "Bool")))))
(DFunDef false "rewriteAtoms" ((PVar "acts") (PVar "es")) (EBlock (DoLet false false (PVar "stepped") (EApp (EApp (EMethodRef "map") (EApp (EVar "applyAtom") (EVar "acts"))) (EVar "es"))) (DoLet false false (PVar "anyChanged") (EApp (EApp (EVar "anyList") (EVar "sndB")) (EVar "stepped"))) (DoLet false false (PVar "kept") (EApp (EVar "collectKept") (EVar "stepped"))) (DoLet false false (PVar "deduped") (EApp (EVar "dedupeAtoms") (EVar "kept"))) (DoLet false false (PVar "dedupChanged") (EBinOp "/=" (EApp (EVar "listLen") (EVar "deduped")) (EApp (EVar "listLen") (EVar "kept")))) (DoExpr (ETuple (EVar "deduped") (EBinOp "||" (EVar "anyChanged") (EVar "dedupChanged"))))))
(DTypeSig false "applyAtom" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "EffAction"))) (TyFun (TyCon "EffAtomTy") (TyTuple (TyApp (TyCon "Option") (TyCon "EffAtomTy")) (TyCon "Bool")))))
(DFunDef false "applyAtom" ((PVar "acts") (PVar "a")) (EMatch (EApp (EApp (EVar "lookupAssoc") (EFieldAccess (EVar "a") "eatLabel")) (EVar "acts")) (arm (PCon "None") () (ETuple (EApp (EVar "Some") (EVar "a")) (EVar "False"))) (arm (PCon "Some" (PCon "ADrop")) () (ETuple (EVar "None") (EVar "True"))) (arm (PCon "Some" (PCon "ARename" (PVar "nw"))) () (ETuple (EApp (EVar "Some") (EVariantUpdate "EffAtomTy" (EVar "a") ((fa "eatLabel" (EVar "nw"))))) (EVar "True")))))
(DTypeSig false "sndB" (TyFun (TyTuple (TyVar "a") (TyCon "Bool")) (TyCon "Bool")))
(DFunDef false "sndB" ((PTuple PWild (PVar "b"))) (EVar "b"))
(DTypeSig false "collectKept" (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "Option") (TyCon "EffAtomTy")) (TyCon "Bool"))) (TyApp (TyCon "List") (TyCon "EffAtomTy"))))
(DFunDef false "collectKept" ((PList)) (EListLit))
(DFunDef false "collectKept" ((PCons (PTuple (PCon "None") PWild) (PVar "rest"))) (EApp (EVar "collectKept") (EVar "rest")))
(DFunDef false "collectKept" ((PCons (PTuple (PCon "Some" (PVar "a")) PWild) (PVar "rest"))) (EBinOp "::" (EVar "a") (EApp (EVar "collectKept") (EVar "rest"))))
(DTypeSig false "dedupeAtoms" (TyFun (TyApp (TyCon "List") (TyCon "EffAtomTy")) (TyApp (TyCon "List") (TyCon "EffAtomTy"))))
(DFunDef false "dedupeAtoms" ((PVar "xs")) (EApp (EApp (EVar "dedupBy") (EVar "atomKey")) (EVar "xs")))
(DTypeSig false "atomKey" (TyFun (TyCon "EffAtomTy") (TyCon "String")))
(DFunDef false "atomKey" ((PVar "a")) (EApp (EApp (EVar "effAtomSurface") (EVar "escStr")) (EVar "a")))
(DTypeSig false "warnEffectLabels" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "warnEffectLabels" ((PVar "args") (PVar "decls")) (EMatch (EApp (EApp (EVar "parseEffectArgs") (EVar "args")) (EListLit)) (arm (PCon "Err" PWild) () (EListLit)) (arm (PCon "Ok" (PVar "acts")) () (EApp (EApp (EDictApp "flatMap") (EApp (EVar "declEffectWarn") (EVar "acts"))) (EVar "decls")))))
(DTypeSig false "declEffectWarn" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "EffAction"))) (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "declEffectWarn" ((PVar "acts") (PCon "DEffect" PWild (PVar "name") PWild PWild PWild PWild)) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "name")) (EVar "acts")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" PWild) () (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "'effect ")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "' is declared here but effect-labels targets "))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "; the declaration is left untouched")))))))
(DFunDef false "declEffectWarn" ((PVar "acts") (PCon "DAttrib" PWild (PVar "d"))) (EApp (EApp (EVar "declEffectWarn") (EVar "acts")) (EVar "d")))
(DFunDef false "declEffectWarn" (PWild PWild) (EListLit))
(DTypeSig true "codemodHelpText" (TyCon "String"))
(DFunDef false "codemodHelpText" () (EApp (EVar "stringConcat") (EListLit (ELit (LString "medaka codemod — Apply a named source-preserving AST transform\n")) (ELit (LString "\n")) (ELit (LString "Usage:\n")) (ELit (LString "  medaka codemod <name> [flags] [--write|--stdout] <paths...>\n")) (ELit (LString "\n")) (ELit (LString "  (default)  dry-run: prints \"would rewrite: <file>\" per changed file,\n")) (ELit (LString "             exits 1 if any file would change. Never writes.\n")) (ELit (LString "  --write    rewrite only the files that actually change\n")) (ELit (LString "  --stdout   print one file's result (single file only)\n")) (ELit (LString "\n")) (ELit (LString "Any other --flag consumes the next token as its value, passed to the\n")) (ELit (LString "named codemod. Run `medaka codemod` with no arguments to list the\n")) (ELit (LString "available codemods.\n")) (ELit (LString "\n")) (ELit (LString "`medaka codemod <name> --help` prints this text and the codemods with\n")) (ELit (LString "their flags.\n")))))
(DTypeSig true "splitCodemodArgv" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CodeMode") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "CodeMode") (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))))
(DFunDef false "splitCodemodArgv" ((PList) (PVar "mode") (PVar "cargs") (PVar "paths")) (EApp (EVar "Ok") (ETuple (EVar "mode") (EApp (EVar "reverseL") (EVar "cargs")) (EApp (EVar "reverseL") (EVar "paths")))))
(DFunDef false "splitCodemodArgv" ((PCons (PLit (LString "--write")) PWild) (PCon "CmStdout") PWild PWild) (EVar "codemodModesClash"))
(DFunDef false "splitCodemodArgv" ((PCons (PLit (LString "--stdout")) PWild) (PCon "CmWrite") PWild PWild) (EVar "codemodModesClash"))
(DFunDef false "splitCodemodArgv" ((PCons (PLit (LString "--write")) (PVar "rest")) PWild (PVar "cargs") (PVar "paths")) (EApp (EApp (EApp (EApp (EVar "splitCodemodArgv") (EVar "rest")) (EVar "CmWrite")) (EVar "cargs")) (EVar "paths")))
(DFunDef false "splitCodemodArgv" ((PCons (PLit (LString "--stdout")) (PVar "rest")) PWild (PVar "cargs") (PVar "paths")) (EApp (EApp (EApp (EApp (EVar "splitCodemodArgv") (EVar "rest")) (EVar "CmStdout")) (EVar "cargs")) (EVar "paths")))
(DFunDef false "splitCodemodArgv" ((PCons (PVar "tok") (PVar "rest")) (PVar "mode") (PVar "cargs") (PVar "paths")) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "--"))) (EVar "tok")) (EMatch (EApp (EVar "codemodFlagEq") (EVar "tok")) (arm (PCon "Some" (PTuple (PVar "nm") (PVar "v"))) () (EApp (EApp (EApp (EApp (EVar "splitCodemodArgv") (EVar "rest")) (EVar "mode")) (EBinOp "::" (EVar "v") (EBinOp "::" (EVar "nm") (EVar "cargs")))) (EVar "paths"))) (arm (PCon "None") () (EMatch (EVar "rest") (arm (PCons (PVar "v") (PVar "rest2")) () (EApp (EApp (EApp (EApp (EVar "splitCodemodArgv") (EVar "rest2")) (EVar "mode")) (EBinOp "::" (EVar "v") (EBinOp "::" (EVar "tok") (EVar "cargs")))) (EVar "paths"))) (arm (PList) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka codemod: flag `")) (EApp (EVar "$core.display") (EVar "tok"))) (ELit (LString "` requires a value")))))))) (EApp (EApp (EApp (EApp (EVar "splitCodemodArgv") (EVar "rest")) (EVar "mode")) (EVar "cargs")) (EBinOp "::" (EVar "tok") (EVar "paths")))))
(DTypeSig false "codemodModesClash" (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyVar "a")))
(DFunDef false "codemodModesClash" () (EApp (EVar "Err") (ELit (LString "medaka codemod: --stdout --write are mutually exclusive; pass one"))))
(DTypeSig false "codemodFlagEq" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "codemodFlagEq" ((PVar "tok")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "stringIndexOf") (ELit (LString "="))) (EVar "tok"))) (ELam ((PVar "i")) (EIf (EBinOp "<=" (EVar "i") (ELit (LInt 2))) (EVar "None") (EApp (EVar "Some") (ETuple (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EVar "i")) (EVar "tok")) (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EVar "stringLength") (EVar "tok"))) (EVar "tok"))))))))
