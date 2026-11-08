# META
source_lines=285
stages=DESUGAR,MARK
# SOURCE
-- lint rule rule-comment-stale-backtick: a backticked identifier in a comment names nothing the project or the stdlib declares (#4319).

import frontend.ast.{Loc(..), Decl(..)}
import driver.diagnostics.{Severity(..)}
import frontend.lexer.{Comment, Token(..), commentLine, commentText, tokenize}
import frontend.parser.{Positions(..)}
import support.util.{anyList, filterList, splitNl, listLen, isEmptyL}
import support.char.{isAlnum, isLower, isDigit}
import string.{split, startsWith, contains, stripPrefix, trim}
import hash_set.{HashSet, new, fromList, has, insertInPlace}
import list.{mapWithIndex, drop, filterMap}
import tools.lint_core.{
  Category(..),
  FileFacts,
  Finding(..),
  Fixability(..),
  Need(..),
  ProseComments(..),
  Ratchet(..),
  Rule,
  RuleMeta(..),
  Scope(..),
  StdlibIndex,
  factCodeLines,
  factProseComments,
  mkRule,
  noFix,
  projectIndexOf,
  Memo,
  memoNew,
  memoGet,
}
import tools.lint_index.{
  ProjectIndex,
  FileRoot,
  Ns(..),
  fileRootOf,
  rootRowsNamed,
  rootKnowsWord,
}
import tools.lint_shared.{ruleNameCommentStaleBacktick}

export
rule : Rule
rule =
  mkRule
    RuleMeta {
      name = ruleNameCommentStaleBacktick,
      summary =
        "a backticked identifier in a comment names nothing the file's own project, its declared dependencies or the stdlib declares, and occurs in no code line or doctest of the file (#4319)",
      doc =
        "A comment that names a function or value in backticks goes stale when the name is renamed or deleted, and no other gate notices. The rule reads each backticked lowercase identifier in a prose comment and accepts it when it is a declaration of the file's own project (the nearest `medaka.toml` above it, or its own directory), of a project that manifest declares under `[dependencies]` (and theirs in turn), or of the stdlib, a record field or a module-name segment there, a Medaka keyword, or a whole word on some code line or doctest input of the same file. A name only an undeclared project declares is a finding, whatever else the run lints, so a file gets one verdict however it is invoked. A name spelled like no Medaka declaration is skipped: three characters or fewer, a mangled `__` name, a C-runtime, C-library or gate-name prefix, a hex hash, or a word of SQL, LLVM IR, WebAssembly, C or the shell. Anything else names a thing that is gone, or a local of another file: point the comment at the live top-level name, restate the constraint without it, or delete the comment.\n\nBefore:\n  -- see `oldHelper` for the cache key\nAfter:\n  -- see `cacheKey` for the cache key",
      category = Style,
      scope = Internal,
      ratchet = Gated,
      defaultSeverity = SevWarning,
      fixability = NotFixable,
      needs = [NeedsProjectIndex],
    }
    ruleStaleBacktick
    None

ruleStaleBacktick : StdlibIndex ->
  String ->
  FileFacts ->
  Positions ->
  List Decl ->
  List Finding
ruleStaleBacktick idx path facts _ _ =
  let prose = factProseComments facts
  let ix = projectIndexOf idx
  let file = if facts.ffCanonPath == "" then path else facts.ffCanonPath
  let root = memoNew (_ => fileRootOf ix file)
  let code = memoNew (_ => codeWords (factCodeLines facts) prose)
  flatMap
    (commentFindings (isStale ix root code))
    (prose.proseBlocks ++ prose.proseLines)

-- Every whole word on the file's code lines and doctest inputs, built for the
-- first name the index does not resolve.  The lines a block comment continues
-- onto are skipped: `factCodeLines` keeps them whole, as if they were code.
-- Only a word that could be asked about is kept: four characters or more,
-- starting lowercase.
codeWords : Array String -> ProseComments -> HashSet String
codeWords lines prose = go 0
  where
    inBlock = fromList (flatMap continuationLines prose.proseBlocks)
    words = new ()
    go i
      | i >= arrayLength lines =
        wordsOfLines (doctestInputs prose) words
        words
      | has i inBlock = go (i + 1)
      | otherwise =
        lineWordsInto (arrayGetUnsafe i lines) words
        go (i + 1)

wordsOfLines : List String -> HashSet String -> Unit
wordsOfLines [] _ = ()
wordsOfLines (l :: rest) words =
  lineWordsInto l words
  wordsOfLines rest words

-- The inputs of the file's doctests, `-- > e` or `> e` inside a block comment.
-- `medaka test` runs them, so a name one binds or uses is as live as code.
doctestInputs : ProseComments -> List String
doctestInputs prose =
  filterMap (c => stripPrefix "-- > " (commentText c)) prose.proseLines
    ++ flatMap blockInputs prose.proseBlocks

blockInputs : Comment -> List String
blockInputs c =
  filterMap (l => stripPrefix "> " (blockLine l)) (splitNl (commentText c))

blockLine : String -> String
blockLine l =
  let t = trim l
  trim (optionOr t (stripPrefix "{-" t))

-- A word is a maximal run of identifier characters (`isAlnum` counts `_` and
-- the apostrophe).
lineWordsInto : String -> HashSet String -> Unit
lineWordsInto line words = go 0
  where
    cs = stringToChars line
    n = arrayLength cs
    go i
      | i >= n = ()
      | isAlnum (arrayGetUnsafe i cs) = keep i (wordEnd (i + 1))
      | otherwise = go (i + 1)
    wordEnd j =
      if j < n && isAlnum (arrayGetUnsafe j cs) then wordEnd (j + 1) else j
    keep start end =
      if end - start > 3 && isLower (arrayGetUnsafe start cs) then
        insertInPlace (stringSlice start end line) words
      go end

continuationLines : Comment -> List Int
continuationLines c =
  let first = commentLine c
  [first..first + listLen (splitNl (commentText c)) - 1]

commentFindings : (String -> Bool) -> Comment -> List Finding
commentFindings stale c =
  if contains "`" (commentText c) then
    flatMap
      ((i, l) => lineFindings stale (commentLine c + i) l)
      (mapWithIndex (i l => (i, l)) (splitNl (commentText c)))
  else
    []

lineFindings : (String -> Bool) -> Int -> String -> List Finding
lineFindings stale line text =
  map (finding line) (filterList stale (candidates text))

finding : Int -> String -> Finding
finding line name = Finding {
  rule = ruleNameCommentStaleBacktick,
  message =
    "`\{name}` in this comment names nothing declared in this file's project or the stdlib",
  severity = SevWarning,
  loc = Some (Loc "" line 1 line 1),
  fix = noFix,
}

-- The backticked identifiers of one comment line.  A line with an odd number of
-- backticks pairs them unreliably (a span wrapped from the line above), so it
-- yields none.
candidates : String -> List String
candidates text = if contains "`" text then backticked (split "`" text) else []

backticked : List String -> List String
backticked parts =
  if isEven (listLen parts) then
    []
  else
    filterList isIdentifier (everyOther (drop 1 parts))

everyOther : List a -> List a
everyOther [] = []
everyOther [x] = [x]
everyOther (x :: _ :: rest) = x :: everyOther rest

isIdentifier : String -> Bool
isIdentifier s =
  let cs = stringToChars s
  arrayLength cs > 0 && isLower (arrayGetUnsafe 0 cs) && all isAlnum cs

-- `root` is the file's own project root in the index (`fileRootOf`), whose
-- scope holds its declared dependencies too: a name that only an undeclared
-- project of the run declares is as stale here as one nobody declares.
isStale : ProjectIndex ->
  Memo FileRoot ->
  Memo (HashSet String) ->
  String ->
  Bool
isStale ix root code name =
  not (foreignShape name)
    && isEmptyL (rootRowsNamed ix (memoGet root) NsValue name)
    && isEmptyL (rootRowsNamed ix (memoGet root) NsType name)
    && not (rootKnowsWord ix (memoGet root) name)
    && not (isKeyword name)
    && not (has name (memoGet code))

-- Names that are not Medaka declarations by their spelling: a placeholder of
-- at most three characters (`x`, `acc`), a mangled name (`core__map`), a
-- symbol of the C runtime or a C library (`mdk_alloc`), a gate name
-- (`diff_compiler_fmt`), a hash in hex with a digit in it (`eb92cdff`), or a
-- word of SQL, of the LLVM or WebAssembly text formats, of C or of the shell.
foreignShape : String -> Bool
foreignShape name =
  stringLength name <= 3
    || contains "__" name
    || anyList (p => startsWith p name) foreignPrefixes
    || isHexHash name
    || has name foreignWords

foreignPrefixes : List String
foreignPrefixes = ["mdk_", "secp256k1_", "diff_compiler_"]

isHexHash : String -> Bool
isHexHash name =
  let cs = stringToChars name
  all (c => isDigit c || c >= 'a' && c <= 'f') cs && any isDigit cs

foreignWords : HashSet String
foreignWords = fromList [
  "sqlite3",
  "sqlite_master",
  "rootpage",
  "integrity_check",
  "substr",
  "ltrim",
  "rtrim",
  "null",
  "true",
  "false",
  "case",
  "enum",
  "musttail",
  "icmp",
  "fcmp",
  "fneg",
  "frem",
  "getelementptr",
  "ptrtoint",
  "noreturn",
  "unreachable",
  "declare",
  "define",
  "external",
  "void",
  "return_call",
  "br_table",
  "i31ref",
  "divsd",
  "fmod",
  "getenv",
  "exec",
  "execvp",
  "libsecp256k1",
  "clang",
  "python3",
  "bash",
  "make",
  "mkdir",
  "echo",
  "grep",
  "sed",
  "awk",
  "xargs",
  "curl",
  "valgrind",
  "gunzip",
  "timeout",
  "perl",
]

-- Whether `name` lexes as a reserved word rather than an identifier.
isKeyword : String -> Bool
isKeyword name = not (anyList isIdentToken (tokenize name))

isIdentToken : Token -> Bool
isIdentToken (TIdent _) = True
isIdentToken _ = False
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" true) (mem "Decl" true))))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "Severity" true))))
(DUse false (UseGroup ("frontend" "lexer") ((mem "Comment" false) (mem "Token" true) (mem "commentLine" false) (mem "commentText" false) (mem "tokenize" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "Positions" true))))
(DUse false (UseGroup ("support" "util") ((mem "anyList" false) (mem "filterList" false) (mem "splitNl" false) (mem "listLen" false) (mem "isEmptyL" false))))
(DUse false (UseGroup ("support" "char") ((mem "isAlnum" false) (mem "isLower" false) (mem "isDigit" false))))
(DUse false (UseGroup ("string") ((mem "split" false) (mem "startsWith" false) (mem "contains" false) (mem "stripPrefix" false) (mem "trim" false))))
(DUse false (UseGroup ("hash_set") ((mem "HashSet" false) (mem "new" false) (mem "fromList" false) (mem "has" false) (mem "insertInPlace" false))))
(DUse false (UseGroup ("list") ((mem "mapWithIndex" false) (mem "drop" false) (mem "filterMap" false))))
(DUse false (UseGroup ("tools" "lint_core") ((mem "Category" true) (mem "FileFacts" false) (mem "Finding" true) (mem "Fixability" true) (mem "Need" true) (mem "ProseComments" true) (mem "Ratchet" true) (mem "Rule" false) (mem "RuleMeta" true) (mem "Scope" true) (mem "StdlibIndex" false) (mem "factCodeLines" false) (mem "factProseComments" false) (mem "mkRule" false) (mem "noFix" false) (mem "projectIndexOf" false) (mem "Memo" false) (mem "memoNew" false) (mem "memoGet" false))))
(DUse false (UseGroup ("tools" "lint_index") ((mem "ProjectIndex" false) (mem "FileRoot" false) (mem "Ns" true) (mem "fileRootOf" false) (mem "rootRowsNamed" false) (mem "rootKnowsWord" false))))
(DUse false (UseGroup ("tools" "lint_shared") ((mem "ruleNameCommentStaleBacktick" false))))
(DTypeSig true "rule" (TyCon "Rule"))
(DFunDef false "rule" () (EApp (EApp (EApp (EVar "mkRule") (ERecordCreate "RuleMeta" ((fa "name" (EVar "ruleNameCommentStaleBacktick")) (fa "summary" (ELit (LString "a backticked identifier in a comment names nothing the file's own project, its declared dependencies or the stdlib declares, and occurs in no code line or doctest of the file (#4319)"))) (fa "doc" (ELit (LString "A comment that names a function or value in backticks goes stale when the name is renamed or deleted, and no other gate notices. The rule reads each backticked lowercase identifier in a prose comment and accepts it when it is a declaration of the file's own project (the nearest `medaka.toml` above it, or its own directory), of a project that manifest declares under `[dependencies]` (and theirs in turn), or of the stdlib, a record field or a module-name segment there, a Medaka keyword, or a whole word on some code line or doctest input of the same file. A name only an undeclared project declares is a finding, whatever else the run lints, so a file gets one verdict however it is invoked. A name spelled like no Medaka declaration is skipped: three characters or fewer, a mangled `__` name, a C-runtime, C-library or gate-name prefix, a hex hash, or a word of SQL, LLVM IR, WebAssembly, C or the shell. Anything else names a thing that is gone, or a local of another file: point the comment at the live top-level name, restate the constraint without it, or delete the comment.\n\nBefore:\n  -- see `oldHelper` for the cache key\nAfter:\n  -- see `cacheKey` for the cache key"))) (fa "category" (EVar "Style")) (fa "scope" (EVar "Internal")) (fa "ratchet" (EVar "Gated")) (fa "defaultSeverity" (EVar "SevWarning")) (fa "fixability" (EVar "NotFixable")) (fa "needs" (EListLit (EVar "NeedsProjectIndex")))))) (EVar "ruleStaleBacktick")) (EVar "None")))
(DTypeSig false "ruleStaleBacktick" (TyFun (TyCon "StdlibIndex") (TyFun (TyCon "String") (TyFun (TyCon "FileFacts") (TyFun (TyCon "Positions") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Finding"))))))))
(DFunDef false "ruleStaleBacktick" ((PVar "idx") (PVar "path") (PVar "facts") PWild PWild) (EBlock (DoLet false false (PVar "prose") (EApp (EVar "factProseComments") (EVar "facts"))) (DoLet false false (PVar "ix") (EApp (EVar "projectIndexOf") (EVar "idx"))) (DoLet false false (PVar "file") (EIf (EBinOp "==" (EFieldAccess (EVar "facts") "ffCanonPath") (ELit (LString ""))) (EVar "path") (EFieldAccess (EVar "facts") "ffCanonPath"))) (DoLet false false (PVar "root") (EApp (EVar "memoNew") (ELam (PWild) (EApp (EApp (EVar "fileRootOf") (EVar "ix")) (EVar "file"))))) (DoLet false false (PVar "code") (EApp (EVar "memoNew") (ELam (PWild) (EApp (EApp (EVar "codeWords") (EApp (EVar "factCodeLines") (EVar "facts"))) (EVar "prose"))))) (DoExpr (EApp (EApp (EVar "flatMap") (EApp (EVar "commentFindings") (EApp (EApp (EApp (EVar "isStale") (EVar "ix")) (EVar "root")) (EVar "code")))) (EBinOp "++" (EFieldAccess (EVar "prose") "proseBlocks") (EFieldAccess (EVar "prose") "proseLines"))))))
(DTypeSig false "codeWords" (TyFun (TyApp (TyCon "Array") (TyCon "String")) (TyFun (TyCon "ProseComments") (TyApp (TyCon "HashSet") (TyCon "String")))))
(DFunDef false "codeWords" ((PVar "lines") (PVar "prose")) (ELetGroup ((lgb "inBlock" (clause () (EApp (EVar "fromList") (EApp (EApp (EVar "flatMap") (EVar "continuationLines")) (EFieldAccess (EVar "prose") "proseBlocks"))))) (lgb "words" (clause () (EApp (EVar "new") (ELit LUnit)))) (lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "lines"))) (EBlock (DoExpr (EApp (EApp (EVar "wordsOfLines") (EApp (EVar "doctestInputs") (EVar "prose"))) (EVar "words"))) (DoExpr (EVar "words"))) (EIf (EApp (EApp (EVar "has") (EVar "i")) (EVar "inBlock")) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EBlock (DoExpr (EApp (EApp (EVar "lineWordsInto") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "lines"))) (EVar "words"))) (DoExpr (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))))) (EApp (EVar "__fallthrough__") (ELit LUnit)))))))) (EApp (EVar "go") (ELit (LInt 0)))))
(DTypeSig false "wordsOfLines" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "HashSet") (TyCon "String")) (TyCon "Unit"))))
(DFunDef false "wordsOfLines" ((PList) PWild) (ELit LUnit))
(DFunDef false "wordsOfLines" ((PCons (PVar "l") (PVar "rest")) (PVar "words")) (EBlock (DoExpr (EApp (EApp (EVar "lineWordsInto") (EVar "l")) (EVar "words"))) (DoExpr (EApp (EApp (EVar "wordsOfLines") (EVar "rest")) (EVar "words")))))
(DTypeSig false "doctestInputs" (TyFun (TyCon "ProseComments") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "doctestInputs" ((PVar "prose")) (EBinOp "++" (EApp (EApp (EVar "filterMap") (ELam ((PVar "c")) (EApp (EApp (EVar "stripPrefix") (ELit (LString "-- > "))) (EApp (EVar "commentText") (EVar "c"))))) (EFieldAccess (EVar "prose") "proseLines")) (EApp (EApp (EVar "flatMap") (EVar "blockInputs")) (EFieldAccess (EVar "prose") "proseBlocks"))))
(DTypeSig false "blockInputs" (TyFun (TyCon "Comment") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "blockInputs" ((PVar "c")) (EApp (EApp (EVar "filterMap") (ELam ((PVar "l")) (EApp (EApp (EVar "stripPrefix") (ELit (LString "> "))) (EApp (EVar "blockLine") (EVar "l"))))) (EApp (EVar "splitNl") (EApp (EVar "commentText") (EVar "c")))))
(DTypeSig false "blockLine" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "blockLine" ((PVar "l")) (EBlock (DoLet false false (PVar "t") (EApp (EVar "trim") (EVar "l"))) (DoExpr (EApp (EVar "trim") (EApp (EApp (EVar "optionOr") (EVar "t")) (EApp (EApp (EVar "stripPrefix") (ELit (LString "{-"))) (EVar "t")))))))
(DTypeSig false "lineWordsInto" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "HashSet") (TyCon "String")) (TyCon "Unit"))))
(DFunDef false "lineWordsInto" ((PVar "line") (PVar "words")) (ELetGroup ((lgb "cs" (clause () (EApp (EVar "stringToChars") (EVar "line")))) (lgb "n" (clause () (EApp (EVar "arrayLength") (EVar "cs")))) (lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (ELit LUnit) (EIf (EApp (EVar "isAlnum") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs"))) (EApp (EApp (EVar "keep") (EVar "i")) (EApp (EVar "wordEnd") (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EIf (EVar "otherwise") (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EVar "__fallthrough__") (ELit LUnit))))))) (lgb "wordEnd" (clause ((PVar "j")) (EIf (EBinOp "&&" (EBinOp "<" (EVar "j") (EVar "n")) (EApp (EVar "isAlnum") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "j")) (EVar "cs")))) (EApp (EVar "wordEnd") (EBinOp "+" (EVar "j") (ELit (LInt 1)))) (EVar "j")))) (lgb "keep" (clause ((PVar "start") (PVar "end")) (EBlock (DoExpr (EIf (EBinOp "&&" (EBinOp ">" (EBinOp "-" (EVar "end") (EVar "start")) (ELit (LInt 3))) (EApp (EVar "isLower") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "start")) (EVar "cs")))) (EApp (EApp (EVar "insertInPlace") (EApp (EApp (EApp (EVar "stringSlice") (EVar "start")) (EVar "end")) (EVar "line"))) (EVar "words")) (ELit LUnit))) (DoExpr (EApp (EVar "go") (EVar "end"))))))) (EApp (EVar "go") (ELit (LInt 0)))))
(DTypeSig false "continuationLines" (TyFun (TyCon "Comment") (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "continuationLines" ((PVar "c")) (EBlock (DoLet false false (PVar "first") (EApp (EVar "commentLine") (EVar "c"))) (DoExpr (ERangeList (EVar "first") (EBinOp "-" (EBinOp "+" (EVar "first") (EApp (EVar "listLen") (EApp (EVar "splitNl") (EApp (EVar "commentText") (EVar "c"))))) (ELit (LInt 1))) false))))
(DTypeSig false "commentFindings" (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyCon "Comment") (TyApp (TyCon "List") (TyCon "Finding")))))
(DFunDef false "commentFindings" ((PVar "stale") (PVar "c")) (EIf (EApp (EApp (EVar "contains") (ELit (LString "`"))) (EApp (EVar "commentText") (EVar "c"))) (EApp (EApp (EVar "flatMap") (ELam ((PTuple (PVar "i") (PVar "l"))) (EApp (EApp (EApp (EVar "lineFindings") (EVar "stale")) (EBinOp "+" (EApp (EVar "commentLine") (EVar "c")) (EVar "i"))) (EVar "l")))) (EApp (EApp (EVar "mapWithIndex") (ELam ((PVar "i") (PVar "l")) (ETuple (EVar "i") (EVar "l")))) (EApp (EVar "splitNl") (EApp (EVar "commentText") (EVar "c"))))) (EListLit)))
(DTypeSig false "lineFindings" (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Finding"))))))
(DFunDef false "lineFindings" ((PVar "stale") (PVar "line") (PVar "text")) (EApp (EApp (EVar "map") (EApp (EVar "finding") (EVar "line"))) (EApp (EApp (EVar "filterList") (EVar "stale")) (EApp (EVar "candidates") (EVar "text")))))
(DTypeSig false "finding" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "Finding"))))
(DFunDef false "finding" ((PVar "line") (PVar "name")) (ERecordCreate "Finding" ((fa "rule" (EVar "ruleNameCommentStaleBacktick")) (fa "message" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` in this comment names nothing declared in this file's project or the stdlib")))) (fa "severity" (EVar "SevWarning")) (fa "loc" (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (ELit (LString ""))) (EVar "line")) (ELit (LInt 1))) (EVar "line")) (ELit (LInt 1))))) (fa "fix" (EVar "noFix")))))
(DTypeSig false "candidates" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "candidates" ((PVar "text")) (EIf (EApp (EApp (EVar "contains") (ELit (LString "`"))) (EVar "text")) (EApp (EVar "backticked") (EApp (EApp (EVar "split") (ELit (LString "`"))) (EVar "text"))) (EListLit)))
(DTypeSig false "backticked" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "backticked" ((PVar "parts")) (EIf (EApp (EVar "isEven") (EApp (EVar "listLen") (EVar "parts"))) (EListLit) (EApp (EApp (EVar "filterList") (EVar "isIdentifier")) (EApp (EVar "everyOther") (EApp (EApp (EVar "drop") (ELit (LInt 1))) (EVar "parts"))))))
(DTypeSig false "everyOther" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a"))))
(DFunDef false "everyOther" ((PList)) (EListLit))
(DFunDef false "everyOther" ((PList (PVar "x"))) (EListLit (EVar "x")))
(DFunDef false "everyOther" ((PCons (PVar "x") (PCons PWild (PVar "rest")))) (EBinOp "::" (EVar "x") (EApp (EVar "everyOther") (EVar "rest"))))
(DTypeSig false "isIdentifier" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isIdentifier" ((PVar "s")) (EBlock (DoLet false false (PVar "cs") (EApp (EVar "stringToChars") (EVar "s"))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp ">" (EApp (EVar "arrayLength") (EVar "cs")) (ELit (LInt 0))) (EApp (EVar "isLower") (EApp (EApp (EVar "arrayGetUnsafe") (ELit (LInt 0))) (EVar "cs")))) (EApp (EApp (EVar "all") (EVar "isAlnum")) (EVar "cs"))))))
(DTypeSig false "isStale" (TyFun (TyCon "ProjectIndex") (TyFun (TyApp (TyCon "Memo") (TyCon "FileRoot")) (TyFun (TyApp (TyCon "Memo") (TyApp (TyCon "HashSet") (TyCon "String"))) (TyFun (TyCon "String") (TyCon "Bool"))))))
(DFunDef false "isStale" ((PVar "ix") (PVar "root") (PVar "code") (PVar "name")) (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "foreignShape") (EVar "name"))) (EApp (EVar "isEmptyL") (EApp (EApp (EApp (EApp (EVar "rootRowsNamed") (EVar "ix")) (EApp (EVar "memoGet") (EVar "root"))) (EVar "NsValue")) (EVar "name")))) (EApp (EVar "isEmptyL") (EApp (EApp (EApp (EApp (EVar "rootRowsNamed") (EVar "ix")) (EApp (EVar "memoGet") (EVar "root"))) (EVar "NsType")) (EVar "name")))) (EApp (EVar "not") (EApp (EApp (EApp (EVar "rootKnowsWord") (EVar "ix")) (EApp (EVar "memoGet") (EVar "root"))) (EVar "name")))) (EApp (EVar "not") (EApp (EVar "isKeyword") (EVar "name")))) (EApp (EVar "not") (EApp (EApp (EVar "has") (EVar "name")) (EApp (EVar "memoGet") (EVar "code"))))))
(DTypeSig false "foreignShape" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "foreignShape" ((PVar "name")) (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "<=" (EApp (EVar "stringLength") (EVar "name")) (ELit (LInt 3))) (EApp (EApp (EVar "contains") (ELit (LString "__"))) (EVar "name"))) (EApp (EApp (EVar "anyList") (ELam ((PVar "p")) (EApp (EApp (EVar "startsWith") (EVar "p")) (EVar "name")))) (EVar "foreignPrefixes"))) (EApp (EVar "isHexHash") (EVar "name"))) (EApp (EApp (EVar "has") (EVar "name")) (EVar "foreignWords"))))
(DTypeSig false "foreignPrefixes" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "foreignPrefixes" () (EListLit (ELit (LString "mdk_")) (ELit (LString "secp256k1_")) (ELit (LString "diff_compiler_"))))
(DTypeSig false "isHexHash" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isHexHash" ((PVar "name")) (EBlock (DoLet false false (PVar "cs") (EApp (EVar "stringToChars") (EVar "name"))) (DoExpr (EBinOp "&&" (EApp (EApp (EVar "all") (ELam ((PVar "c")) (EBinOp "||" (EApp (EVar "isDigit") (EVar "c")) (EBinOp "&&" (EBinOp ">=" (EVar "c") (ELit (LChar "a"))) (EBinOp "<=" (EVar "c") (ELit (LChar "f"))))))) (EVar "cs")) (EApp (EApp (EVar "any") (EVar "isDigit")) (EVar "cs"))))))
(DTypeSig false "foreignWords" (TyApp (TyCon "HashSet") (TyCon "String")))
(DFunDef false "foreignWords" () (EApp (EVar "fromList") (EListLit (ELit (LString "sqlite3")) (ELit (LString "sqlite_master")) (ELit (LString "rootpage")) (ELit (LString "integrity_check")) (ELit (LString "substr")) (ELit (LString "ltrim")) (ELit (LString "rtrim")) (ELit (LString "null")) (ELit (LString "true")) (ELit (LString "false")) (ELit (LString "case")) (ELit (LString "enum")) (ELit (LString "musttail")) (ELit (LString "icmp")) (ELit (LString "fcmp")) (ELit (LString "fneg")) (ELit (LString "frem")) (ELit (LString "getelementptr")) (ELit (LString "ptrtoint")) (ELit (LString "noreturn")) (ELit (LString "unreachable")) (ELit (LString "declare")) (ELit (LString "define")) (ELit (LString "external")) (ELit (LString "void")) (ELit (LString "return_call")) (ELit (LString "br_table")) (ELit (LString "i31ref")) (ELit (LString "divsd")) (ELit (LString "fmod")) (ELit (LString "getenv")) (ELit (LString "exec")) (ELit (LString "execvp")) (ELit (LString "libsecp256k1")) (ELit (LString "clang")) (ELit (LString "python3")) (ELit (LString "bash")) (ELit (LString "make")) (ELit (LString "mkdir")) (ELit (LString "echo")) (ELit (LString "grep")) (ELit (LString "sed")) (ELit (LString "awk")) (ELit (LString "xargs")) (ELit (LString "curl")) (ELit (LString "valgrind")) (ELit (LString "gunzip")) (ELit (LString "timeout")) (ELit (LString "perl")))))
(DTypeSig false "isKeyword" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isKeyword" ((PVar "name")) (EApp (EVar "not") (EApp (EApp (EVar "anyList") (EVar "isIdentToken")) (EApp (EVar "tokenize") (EVar "name")))))
(DTypeSig false "isIdentToken" (TyFun (TyCon "Token") (TyCon "Bool")))
(DFunDef false "isIdentToken" ((PCon "TIdent" PWild)) (EVar "True"))
(DFunDef false "isIdentToken" (PWild) (EVar "False"))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" true) (mem "Decl" true))))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "Severity" true))))
(DUse false (UseGroup ("frontend" "lexer") ((mem "Comment" false) (mem "Token" true) (mem "commentLine" false) (mem "commentText" false) (mem "tokenize" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "Positions" true))))
(DUse false (UseGroup ("support" "util") ((mem "anyList" false) (mem "filterList" false) (mem "splitNl" false) (mem "listLen" false) (mem "isEmptyL" false))))
(DUse false (UseGroup ("support" "char") ((mem "isAlnum" false) (mem "isLower" false) (mem "isDigit" false))))
(DUse false (UseGroup ("string") ((mem "split" false) (mem "startsWith" false) (mem "contains" false) (mem "stripPrefix" false) (mem "trim" false))))
(DUse false (UseGroup ("hash_set") ((mem "HashSet" false) (mem "new" false) (mem "fromList" false) (mem "has" false) (mem "insertInPlace" false))))
(DUse false (UseGroup ("list") ((mem "mapWithIndex" false) (mem "drop" false) (mem "filterMap" false))))
(DUse false (UseGroup ("tools" "lint_core") ((mem "Category" true) (mem "FileFacts" false) (mem "Finding" true) (mem "Fixability" true) (mem "Need" true) (mem "ProseComments" true) (mem "Ratchet" true) (mem "Rule" false) (mem "RuleMeta" true) (mem "Scope" true) (mem "StdlibIndex" false) (mem "factCodeLines" false) (mem "factProseComments" false) (mem "mkRule" false) (mem "noFix" false) (mem "projectIndexOf" false) (mem "Memo" false) (mem "memoNew" false) (mem "memoGet" false))))
(DUse false (UseGroup ("tools" "lint_index") ((mem "ProjectIndex" false) (mem "FileRoot" false) (mem "Ns" true) (mem "fileRootOf" false) (mem "rootRowsNamed" false) (mem "rootKnowsWord" false))))
(DUse false (UseGroup ("tools" "lint_shared") ((mem "ruleNameCommentStaleBacktick" false))))
(DTypeSig true "rule" (TyCon "Rule"))
(DFunDef false "rule" () (EApp (EApp (EApp (EVar "mkRule") (ERecordCreate "RuleMeta" ((fa "name" (EVar "ruleNameCommentStaleBacktick")) (fa "summary" (ELit (LString "a backticked identifier in a comment names nothing the file's own project, its declared dependencies or the stdlib declares, and occurs in no code line or doctest of the file (#4319)"))) (fa "doc" (ELit (LString "A comment that names a function or value in backticks goes stale when the name is renamed or deleted, and no other gate notices. The rule reads each backticked lowercase identifier in a prose comment and accepts it when it is a declaration of the file's own project (the nearest `medaka.toml` above it, or its own directory), of a project that manifest declares under `[dependencies]` (and theirs in turn), or of the stdlib, a record field or a module-name segment there, a Medaka keyword, or a whole word on some code line or doctest input of the same file. A name only an undeclared project declares is a finding, whatever else the run lints, so a file gets one verdict however it is invoked. A name spelled like no Medaka declaration is skipped: three characters or fewer, a mangled `__` name, a C-runtime, C-library or gate-name prefix, a hex hash, or a word of SQL, LLVM IR, WebAssembly, C or the shell. Anything else names a thing that is gone, or a local of another file: point the comment at the live top-level name, restate the constraint without it, or delete the comment.\n\nBefore:\n  -- see `oldHelper` for the cache key\nAfter:\n  -- see `cacheKey` for the cache key"))) (fa "category" (EVar "Style")) (fa "scope" (EVar "Internal")) (fa "ratchet" (EVar "Gated")) (fa "defaultSeverity" (EVar "SevWarning")) (fa "fixability" (EVar "NotFixable")) (fa "needs" (EListLit (EVar "NeedsProjectIndex")))))) (EVar "ruleStaleBacktick")) (EVar "None")))
(DTypeSig false "ruleStaleBacktick" (TyFun (TyCon "StdlibIndex") (TyFun (TyCon "String") (TyFun (TyCon "FileFacts") (TyFun (TyCon "Positions") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Finding"))))))))
(DFunDef false "ruleStaleBacktick" ((PVar "idx") (PVar "path") (PVar "facts") PWild PWild) (EBlock (DoLet false false (PVar "prose") (EApp (EVar "factProseComments") (EVar "facts"))) (DoLet false false (PVar "ix") (EApp (EVar "projectIndexOf") (EVar "idx"))) (DoLet false false (PVar "file") (EIf (EBinOp "==" (EFieldAccess (EVar "facts") "ffCanonPath") (ELit (LString ""))) (EVar "path") (EFieldAccess (EVar "facts") "ffCanonPath"))) (DoLet false false (PVar "root") (EApp (EVar "memoNew") (ELam (PWild) (EApp (EApp (EVar "fileRootOf") (EVar "ix")) (EVar "file"))))) (DoLet false false (PVar "code") (EApp (EVar "memoNew") (ELam (PWild) (EApp (EApp (EVar "codeWords") (EApp (EVar "factCodeLines") (EVar "facts"))) (EVar "prose"))))) (DoExpr (EApp (EApp (EDictApp "flatMap") (EApp (EVar "commentFindings") (EApp (EApp (EApp (EVar "isStale") (EVar "ix")) (EVar "root")) (EVar "code")))) (EBinOp "++" (EFieldAccess (EVar "prose") "proseBlocks") (EFieldAccess (EVar "prose") "proseLines"))))))
(DTypeSig false "codeWords" (TyFun (TyApp (TyCon "Array") (TyCon "String")) (TyFun (TyCon "ProseComments") (TyApp (TyCon "HashSet") (TyCon "String")))))
(DFunDef false "codeWords" ((PVar "lines") (PVar "prose")) (ELetGroup ((lgb "inBlock" (clause () (EApp (EVar "fromList") (EApp (EApp (EDictApp "flatMap") (EVar "continuationLines")) (EFieldAccess (EVar "prose") "proseBlocks"))))) (lgb "words" (clause () (EApp (EVar "new") (ELit LUnit)))) (lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "lines"))) (EBlock (DoExpr (EApp (EApp (EVar "wordsOfLines") (EApp (EVar "doctestInputs") (EVar "prose"))) (EVar "words"))) (DoExpr (EVar "words"))) (EIf (EApp (EApp (EVar "has") (EVar "i")) (EVar "inBlock")) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EBlock (DoExpr (EApp (EApp (EVar "lineWordsInto") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "lines"))) (EVar "words"))) (DoExpr (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))))) (EApp (EVar "__fallthrough__") (ELit LUnit)))))))) (EApp (EVar "go") (ELit (LInt 0)))))
(DTypeSig false "wordsOfLines" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "HashSet") (TyCon "String")) (TyCon "Unit"))))
(DFunDef false "wordsOfLines" ((PList) PWild) (ELit LUnit))
(DFunDef false "wordsOfLines" ((PCons (PVar "l") (PVar "rest")) (PVar "words")) (EBlock (DoExpr (EApp (EApp (EVar "lineWordsInto") (EVar "l")) (EVar "words"))) (DoExpr (EApp (EApp (EVar "wordsOfLines") (EVar "rest")) (EVar "words")))))
(DTypeSig false "doctestInputs" (TyFun (TyCon "ProseComments") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "doctestInputs" ((PVar "prose")) (EBinOp "++" (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "c")) (EApp (EApp (EVar "stripPrefix") (ELit (LString "-- > "))) (EApp (EVar "commentText") (EVar "c"))))) (EFieldAccess (EVar "prose") "proseLines")) (EApp (EApp (EDictApp "flatMap") (EVar "blockInputs")) (EFieldAccess (EVar "prose") "proseBlocks"))))
(DTypeSig false "blockInputs" (TyFun (TyCon "Comment") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "blockInputs" ((PVar "c")) (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "l")) (EApp (EApp (EVar "stripPrefix") (ELit (LString "> "))) (EApp (EVar "blockLine") (EVar "l"))))) (EApp (EVar "splitNl") (EApp (EVar "commentText") (EVar "c")))))
(DTypeSig false "blockLine" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "blockLine" ((PVar "l")) (EBlock (DoLet false false (PVar "t") (EApp (EVar "trim") (EVar "l"))) (DoExpr (EApp (EVar "trim") (EApp (EApp (EVar "optionOr") (EVar "t")) (EApp (EApp (EVar "stripPrefix") (ELit (LString "{-"))) (EVar "t")))))))
(DTypeSig false "lineWordsInto" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "HashSet") (TyCon "String")) (TyCon "Unit"))))
(DFunDef false "lineWordsInto" ((PVar "line") (PVar "words")) (ELetGroup ((lgb "cs" (clause () (EApp (EVar "stringToChars") (EVar "line")))) (lgb "n" (clause () (EApp (EVar "arrayLength") (EVar "cs")))) (lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (ELit LUnit) (EIf (EApp (EVar "isAlnum") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs"))) (EApp (EApp (EVar "keep") (EVar "i")) (EApp (EVar "wordEnd") (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EIf (EVar "otherwise") (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EVar "__fallthrough__") (ELit LUnit))))))) (lgb "wordEnd" (clause ((PVar "j")) (EIf (EBinOp "&&" (EBinOp "<" (EVar "j") (EVar "n")) (EApp (EVar "isAlnum") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "j")) (EVar "cs")))) (EApp (EVar "wordEnd") (EBinOp "+" (EVar "j") (ELit (LInt 1)))) (EVar "j")))) (lgb "keep" (clause ((PVar "start") (PVar "end")) (EBlock (DoExpr (EIf (EBinOp "&&" (EBinOp ">" (EBinOp "-" (EVar "end") (EVar "start")) (ELit (LInt 3))) (EApp (EVar "isLower") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "start")) (EVar "cs")))) (EApp (EApp (EVar "insertInPlace") (EApp (EApp (EApp (EVar "stringSlice") (EVar "start")) (EVar "end")) (EVar "line"))) (EVar "words")) (ELit LUnit))) (DoExpr (EApp (EVar "go") (EVar "end"))))))) (EApp (EVar "go") (ELit (LInt 0)))))
(DTypeSig false "continuationLines" (TyFun (TyCon "Comment") (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "continuationLines" ((PVar "c")) (EBlock (DoLet false false (PVar "first") (EApp (EVar "commentLine") (EVar "c"))) (DoExpr (ERangeList (EVar "first") (EBinOp "-" (EBinOp "+" (EVar "first") (EApp (EVar "listLen") (EApp (EVar "splitNl") (EApp (EVar "commentText") (EVar "c"))))) (ELit (LInt 1))) false))))
(DTypeSig false "commentFindings" (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyCon "Comment") (TyApp (TyCon "List") (TyCon "Finding")))))
(DFunDef false "commentFindings" ((PVar "stale") (PVar "c")) (EIf (EApp (EApp (EVar "contains") (ELit (LString "`"))) (EApp (EVar "commentText") (EVar "c"))) (EApp (EApp (EDictApp "flatMap") (ELam ((PTuple (PVar "i") (PVar "l"))) (EApp (EApp (EApp (EVar "lineFindings") (EVar "stale")) (EBinOp "+" (EApp (EVar "commentLine") (EVar "c")) (EVar "i"))) (EVar "l")))) (EApp (EApp (EVar "mapWithIndex") (ELam ((PVar "i") (PVar "l")) (ETuple (EVar "i") (EVar "l")))) (EApp (EVar "splitNl") (EApp (EVar "commentText") (EVar "c"))))) (EListLit)))
(DTypeSig false "lineFindings" (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Finding"))))))
(DFunDef false "lineFindings" ((PVar "stale") (PVar "line") (PVar "text")) (EApp (EApp (EMethodRef "map") (EApp (EVar "finding") (EVar "line"))) (EApp (EApp (EVar "filterList") (EVar "stale")) (EApp (EVar "candidates") (EVar "text")))))
(DTypeSig false "finding" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "Finding"))))
(DFunDef false "finding" ((PVar "line") (PVar "name")) (ERecordCreate "Finding" ((fa "rule" (EVar "ruleNameCommentStaleBacktick")) (fa "message" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` in this comment names nothing declared in this file's project or the stdlib")))) (fa "severity" (EVar "SevWarning")) (fa "loc" (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (ELit (LString ""))) (EVar "line")) (ELit (LInt 1))) (EVar "line")) (ELit (LInt 1))))) (fa "fix" (EVar "noFix")))))
(DTypeSig false "candidates" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "candidates" ((PVar "text")) (EIf (EApp (EApp (EVar "contains") (ELit (LString "`"))) (EVar "text")) (EApp (EVar "backticked") (EApp (EApp (EVar "split") (ELit (LString "`"))) (EVar "text"))) (EListLit)))
(DTypeSig false "backticked" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "backticked" ((PVar "parts")) (EIf (EApp (EVar "isEven") (EApp (EVar "listLen") (EVar "parts"))) (EListLit) (EApp (EApp (EVar "filterList") (EVar "isIdentifier")) (EApp (EVar "everyOther") (EApp (EApp (EVar "drop") (ELit (LInt 1))) (EVar "parts"))))))
(DTypeSig false "everyOther" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a"))))
(DFunDef false "everyOther" ((PList)) (EListLit))
(DFunDef false "everyOther" ((PList (PVar "x"))) (EListLit (EVar "x")))
(DFunDef false "everyOther" ((PCons (PVar "x") (PCons PWild (PVar "rest")))) (EBinOp "::" (EVar "x") (EApp (EVar "everyOther") (EVar "rest"))))
(DTypeSig false "isIdentifier" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isIdentifier" ((PVar "s")) (EBlock (DoLet false false (PVar "cs") (EApp (EVar "stringToChars") (EVar "s"))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp ">" (EApp (EVar "arrayLength") (EVar "cs")) (ELit (LInt 0))) (EApp (EVar "isLower") (EApp (EApp (EVar "arrayGetUnsafe") (ELit (LInt 0))) (EVar "cs")))) (EApp (EApp (EDictApp "all") (EVar "isAlnum")) (EVar "cs"))))))
(DTypeSig false "isStale" (TyFun (TyCon "ProjectIndex") (TyFun (TyApp (TyCon "Memo") (TyCon "FileRoot")) (TyFun (TyApp (TyCon "Memo") (TyApp (TyCon "HashSet") (TyCon "String"))) (TyFun (TyCon "String") (TyCon "Bool"))))))
(DFunDef false "isStale" ((PVar "ix") (PVar "root") (PVar "code") (PVar "name")) (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "foreignShape") (EVar "name"))) (EApp (EVar "isEmptyL") (EApp (EApp (EApp (EApp (EVar "rootRowsNamed") (EVar "ix")) (EApp (EVar "memoGet") (EVar "root"))) (EVar "NsValue")) (EVar "name")))) (EApp (EVar "isEmptyL") (EApp (EApp (EApp (EApp (EVar "rootRowsNamed") (EVar "ix")) (EApp (EVar "memoGet") (EVar "root"))) (EVar "NsType")) (EVar "name")))) (EApp (EVar "not") (EApp (EApp (EApp (EVar "rootKnowsWord") (EVar "ix")) (EApp (EVar "memoGet") (EVar "root"))) (EVar "name")))) (EApp (EVar "not") (EApp (EVar "isKeyword") (EVar "name")))) (EApp (EVar "not") (EApp (EApp (EVar "has") (EVar "name")) (EApp (EVar "memoGet") (EVar "code"))))))
(DTypeSig false "foreignShape" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "foreignShape" ((PVar "name")) (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "<=" (EApp (EVar "stringLength") (EVar "name")) (ELit (LInt 3))) (EApp (EApp (EVar "contains") (ELit (LString "__"))) (EVar "name"))) (EApp (EApp (EVar "anyList") (ELam ((PVar "p")) (EApp (EApp (EVar "startsWith") (EVar "p")) (EVar "name")))) (EVar "foreignPrefixes"))) (EApp (EVar "isHexHash") (EVar "name"))) (EApp (EApp (EVar "has") (EVar "name")) (EVar "foreignWords"))))
(DTypeSig false "foreignPrefixes" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "foreignPrefixes" () (EListLit (ELit (LString "mdk_")) (ELit (LString "secp256k1_")) (ELit (LString "diff_compiler_"))))
(DTypeSig false "isHexHash" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isHexHash" ((PVar "name")) (EBlock (DoLet false false (PVar "cs") (EApp (EVar "stringToChars") (EVar "name"))) (DoExpr (EBinOp "&&" (EApp (EApp (EDictApp "all") (ELam ((PVar "c")) (EBinOp "||" (EApp (EVar "isDigit") (EVar "c")) (EBinOp "&&" (EBinOp ">=" (EVar "c") (ELit (LChar "a"))) (EBinOp "<=" (EVar "c") (ELit (LChar "f"))))))) (EVar "cs")) (EApp (EApp (EDictApp "any") (EVar "isDigit")) (EVar "cs"))))))
(DTypeSig false "foreignWords" (TyApp (TyCon "HashSet") (TyCon "String")))
(DFunDef false "foreignWords" () (EApp (EVar "fromList") (EListLit (ELit (LString "sqlite3")) (ELit (LString "sqlite_master")) (ELit (LString "rootpage")) (ELit (LString "integrity_check")) (ELit (LString "substr")) (ELit (LString "ltrim")) (ELit (LString "rtrim")) (ELit (LString "null")) (ELit (LString "true")) (ELit (LString "false")) (ELit (LString "case")) (ELit (LString "enum")) (ELit (LString "musttail")) (ELit (LString "icmp")) (ELit (LString "fcmp")) (ELit (LString "fneg")) (ELit (LString "frem")) (ELit (LString "getelementptr")) (ELit (LString "ptrtoint")) (ELit (LString "noreturn")) (ELit (LString "unreachable")) (ELit (LString "declare")) (ELit (LString "define")) (ELit (LString "external")) (ELit (LString "void")) (ELit (LString "return_call")) (ELit (LString "br_table")) (ELit (LString "i31ref")) (ELit (LString "divsd")) (ELit (LString "fmod")) (ELit (LString "getenv")) (ELit (LString "exec")) (ELit (LString "execvp")) (ELit (LString "libsecp256k1")) (ELit (LString "clang")) (ELit (LString "python3")) (ELit (LString "bash")) (ELit (LString "make")) (ELit (LString "mkdir")) (ELit (LString "echo")) (ELit (LString "grep")) (ELit (LString "sed")) (ELit (LString "awk")) (ELit (LString "xargs")) (ELit (LString "curl")) (ELit (LString "valgrind")) (ELit (LString "gunzip")) (ELit (LString "timeout")) (ELit (LString "perl")))))
(DTypeSig false "isKeyword" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isKeyword" ((PVar "name")) (EApp (EVar "not") (EApp (EApp (EVar "anyList") (EVar "isIdentToken")) (EApp (EVar "tokenize") (EVar "name")))))
(DTypeSig false "isIdentToken" (TyFun (TyCon "Token") (TyCon "Bool")))
(DFunDef false "isIdentToken" ((PCon "TIdent" PWild)) (EVar "True"))
(DFunDef false "isIdentToken" (PWild) (EVar "False"))
