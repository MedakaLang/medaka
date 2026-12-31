# META
source_lines=351
stages=DESUGAR,MARK
# SOURCE
-- lint rule rule-comment-stale-backtick: a backticked name in a comment is declared nowhere, only for tests, or not by the module it is qualified with (#4319). Name the declaration that is live now.

import frontend.ast.{Loc(..), Decl(..)}
import driver.diagnostics.{Severity(..)}
import frontend.lexer.{Comment, Token(..), commentLine, commentText, tokenize}
import frontend.parser.{Positions(..)}
import support.util.{
  allList, anyList, filterList, splitNl, listLen, isEmptyL, isNonEmptyL
}
import support.char.{isAlnum, isLower, isUpper, isDigit}
import string.{
  endsWith, split, startsWith, contains, lastIndexOf, stripPrefix, trim
}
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
  IndexRow(..),
  Ns(..),
  fileRootOf,
  rootRowsNamed,
  rootKnowsWord,
  rootModuleRowsNamed,
}
import tools.lint_shared.{lineLoc, ruleNameCommentStaleBacktick}

export
rule : Rule
rule =
  mkRule
    RuleMeta {
      name = ruleNameCommentStaleBacktick,
      summary =
        "a backticked identifier in a comment names nothing the file's own project, its declared dependencies or the stdlib declares, or a `module.name` names a module that does not declare it, and it occurs in no code line or doctest of the file (#4319)",
      doc =
        "A comment that names a function or value in backticks goes stale when the name is renamed or deleted, and no other gate notices. The rule reads each backticked lowercase identifier in a prose comment and accepts it when it is a declaration of the file's own project (the nearest `medaka.toml` above it, or its own directory), of a project that manifest declares under `[dependencies]` (and theirs in turn), or of the stdlib, a record field or a module-name segment there, a Medaka keyword, or a whole word on some code line or doctest input of the same file. A name only an undeclared project declares is a finding, whatever else the run lints, so a file gets one verdict however it is invoked. A name spelled like no Medaka declaration is skipped: three characters or fewer, a mangled `__` name, a C-runtime, C-library or gate-name prefix, a hex hash, or a word of SQL, LLVM IR, WebAssembly, C or the shell. Anything else names a thing that is gone, or a local of another file: point the comment at the live top-level name, restate the constraint without it, or delete the comment.\n\nTwo more kinds of name are findings. A camelCase name that only `_test` modules declare is one in a comment of any file that is not itself a test, since no other module can import it. So is a qualified `module.name`, where the module part is a module id of the project or its last segments, and that module declares no such name: write the module that declares it, not one that exports it again. A qualified name is skipped when the index cannot vouch for it: a stdlib module, a path that is itself a module, a name declared nowhere under a qualifier of one plain word, a span that stands on a code line of the file, or a file that lies directly in its project's root directory.\n\nBefore:\n  -- see `oldHelper` for the cache key\nAfter:\n  -- see `cacheKey` for the cache key",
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
  let code = memoNew (_ => codeLinesOf (factCodeLines facts) prose)
  let words = memoNew (_ => codeWords (memoGet code))
  let problem =
    span =>
      if isIdentifier span then
        staleName ix file root words span
      else
        staleQualified ix file code span
  flatMap (commentFindings problem) (prose.proseBlocks ++ prose.proseLines)

-- The file's code lines and doctest inputs.  The lines a block comment continues
-- onto are left out: `factCodeLines` keeps them whole, as if they were code.
codeLinesOf : Array String -> ProseComments -> List String
codeLinesOf lines prose =
  let kept = filterList (i => not (has i inBlock)) [0..arrayLength lines]
  map (i => arrayGetUnsafe i lines) kept ++ doctestInputs prose
  where
    inBlock = fromList (flatMap continuationLines prose.proseBlocks)

-- Every whole word on `lines` that could be asked about: four characters or more,
-- starting lowercase.
codeWords : List String -> HashSet String
codeWords lines =
  let words = new ()
  each (l => lineWordsInto l words) lines
  words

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

commentFindings : (String -> Option String) -> Comment -> List Finding
commentFindings problem c =
  if contains "`" (commentText c) then
    flatMap
      ((i, l) =>
        map (finding (commentLine c + i)) (filterMap problem (backticked l)))
      (mapWithIndex (i l => (i, l)) (splitNl (commentText c)))
  else
    []

-- The backticked spans of one comment line.  A line with an odd number of
-- backticks pairs them unreliably (a span wrapped from the line above), so it
-- yields none.
backticked : String -> List String
backticked text =
  let parts = split "`" text
  if isEven (listLen parts) then [] else everyOther (drop 1 parts)

finding : Int -> String -> Finding
finding line message = Finding {
  rule = ruleNameCommentStaleBacktick,
  message = message,
  severity = SevWarning,
  loc = Some (lineLoc "" line),
  fix = noFix,
}

everyOther : List a -> List a
everyOther [] = []
everyOther [x] = [x]
everyOther (x :: _ :: rest) = x :: everyOther rest

isIdentifier : String -> Bool
isIdentifier s =
  let cs = stringToChars s
  arrayLength cs > 0 && isLower (arrayGetUnsafe 0 cs) && all isAlnum cs

-- A test module, or a module kept beside the tests to serve them.
isTestFile : String -> Bool
isTestFile file = endsWith "_test.mdk" file || contains "/test/" file

-- What is wrong with a name.  The questions about the code of the file come last:
-- they read the whole of it.
staleName : ProjectIndex ->
  String ->
  Memo FileRoot ->
  Memo (HashSet String) ->
  String ->
  Option String
staleName ix file root words name =
  if foreignShape name then
    None
  else
    let rows =
      rootRowsNamed ix (memoGet root) NsValue name
        ++ rootRowsNamed ix (memoGet root) NsType name
    if not (goneFrom file name rows)
      || rootKnowsWord ix (memoGet root) name
      || isKeyword name
      || has name (memoGet words) then
      None
    else match rows
      [] =>
        Some
          "`\{name}` in this comment names nothing declared in this file's project or the stdlib"
      row :: _ =>
        Some
          "`\{name}` in this comment is declared only for tests, in `\{row.ixrModule}`"

-- Whether `rows`, the declarations of `name`, leave a comment of `file` nothing to
-- speak of: there are none, or all are in test modules, which no other module can
-- import.  A test's helper with a name of one plain word (`base`) says nothing: the
-- comment uses the word for something else.
goneFrom : String -> String -> List IndexRow -> Bool
goneFrom file name rows =
  isEmptyL rows
    || not (isTestFile file)
      && any isUpper (stringToChars name)
      && allList (row => endsWith "_test" row.ixrModule) rows

-- A span `module.name` where no module so spelled declares the name.  A span that
-- stands on a code line, in a string say, names something of the program's own.
staleQualified : ProjectIndex ->
  String ->
  Memo (List String) ->
  String ->
  Option String
staleQualified ix file code span = match qualifiedName span
  Some (path, name) if isStaleIn ix file path name
    && not (anyList (contains span) (memoGet code)) =>
    Some "`\{span}` in this comment: the module `\{path}` declares no `\{name}`"
  _ => None

-- `(a.b, name)` of the span `a.b.name`: a dotted path whose module part is written
-- in lowercase, as a module id is.
qualifiedName : String -> Option (String, String)
qualifiedName span = do
  dot <- lastIndexOf "." span
  let path = stringSlice 0 dot span
  let name = stringSlice (dot + 1) (stringLength span) span
  if all isIdentifier (split "." path) && isName name then
    Some (path, name)
  else
    None

isName : String -> Bool
isName s =
  let cs = stringToChars s
  arrayLength cs > 0
    && isAlnum (arrayGetUnsafe 0 cs)
    && not (isDigit (arrayGetUnsafe 0 cs))
    && all isAlnum cs

-- Whether the module `path` once held `name`: it declares none now, and either
-- another module of the project does, or `path` is spelled as only a module id is
-- (`core_validate`, `tools.lint`).  A name found nowhere under a qualifier of one
-- plain word is as likely of another language (`repo.getRecords`, `main.users`).
isStaleIn : ProjectIndex -> String -> String -> String -> Bool
isStaleIn ix file path name =
  not (foreignShape name)
    && (match rootModuleRowsNamed ix file path name
      Some ([], elsewhere) =>
        isNonEmptyL elsewhere || contains "_" path || contains "." path
      _ => False)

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
(DUse false (UseGroup ("support" "util") ((mem "allList" false) (mem "anyList" false) (mem "filterList" false) (mem "splitNl" false) (mem "listLen" false) (mem "isEmptyL" false) (mem "isNonEmptyL" false))))
(DUse false (UseGroup ("support" "char") ((mem "isAlnum" false) (mem "isLower" false) (mem "isUpper" false) (mem "isDigit" false))))
(DUse false (UseGroup ("string") ((mem "endsWith" false) (mem "split" false) (mem "startsWith" false) (mem "contains" false) (mem "lastIndexOf" false) (mem "stripPrefix" false) (mem "trim" false))))
(DUse false (UseGroup ("hash_set") ((mem "HashSet" false) (mem "new" false) (mem "fromList" false) (mem "has" false) (mem "insertInPlace" false))))
(DUse false (UseGroup ("list") ((mem "mapWithIndex" false) (mem "drop" false) (mem "filterMap" false))))
(DUse false (UseGroup ("tools" "lint_core") ((mem "Category" true) (mem "FileFacts" false) (mem "Finding" true) (mem "Fixability" true) (mem "Need" true) (mem "ProseComments" true) (mem "Ratchet" true) (mem "Rule" false) (mem "RuleMeta" true) (mem "Scope" true) (mem "StdlibIndex" false) (mem "factCodeLines" false) (mem "factProseComments" false) (mem "mkRule" false) (mem "noFix" false) (mem "projectIndexOf" false) (mem "Memo" false) (mem "memoNew" false) (mem "memoGet" false))))
(DUse false (UseGroup ("tools" "lint_index") ((mem "ProjectIndex" false) (mem "FileRoot" false) (mem "IndexRow" true) (mem "Ns" true) (mem "fileRootOf" false) (mem "rootRowsNamed" false) (mem "rootKnowsWord" false) (mem "rootModuleRowsNamed" false))))
(DUse false (UseGroup ("tools" "lint_shared") ((mem "lineLoc" false) (mem "ruleNameCommentStaleBacktick" false))))
(DTypeSig true "rule" (TyCon "Rule"))
(DFunDef false "rule" () (EApp (EApp (EApp (EVar "mkRule") (ERecordCreate "RuleMeta" ((fa "name" (EVar "ruleNameCommentStaleBacktick")) (fa "summary" (ELit (LString "a backticked identifier in a comment names nothing the file's own project, its declared dependencies or the stdlib declares, or a `module.name` names a module that does not declare it, and it occurs in no code line or doctest of the file (#4319)"))) (fa "doc" (ELit (LString "A comment that names a function or value in backticks goes stale when the name is renamed or deleted, and no other gate notices. The rule reads each backticked lowercase identifier in a prose comment and accepts it when it is a declaration of the file's own project (the nearest `medaka.toml` above it, or its own directory), of a project that manifest declares under `[dependencies]` (and theirs in turn), or of the stdlib, a record field or a module-name segment there, a Medaka keyword, or a whole word on some code line or doctest input of the same file. A name only an undeclared project declares is a finding, whatever else the run lints, so a file gets one verdict however it is invoked. A name spelled like no Medaka declaration is skipped: three characters or fewer, a mangled `__` name, a C-runtime, C-library or gate-name prefix, a hex hash, or a word of SQL, LLVM IR, WebAssembly, C or the shell. Anything else names a thing that is gone, or a local of another file: point the comment at the live top-level name, restate the constraint without it, or delete the comment.\n\nTwo more kinds of name are findings. A camelCase name that only `_test` modules declare is one in a comment of any file that is not itself a test, since no other module can import it. So is a qualified `module.name`, where the module part is a module id of the project or its last segments, and that module declares no such name: write the module that declares it, not one that exports it again. A qualified name is skipped when the index cannot vouch for it: a stdlib module, a path that is itself a module, a name declared nowhere under a qualifier of one plain word, a span that stands on a code line of the file, or a file that lies directly in its project's root directory.\n\nBefore:\n  -- see `oldHelper` for the cache key\nAfter:\n  -- see `cacheKey` for the cache key"))) (fa "category" (EVar "Style")) (fa "scope" (EVar "Internal")) (fa "ratchet" (EVar "Gated")) (fa "defaultSeverity" (EVar "SevWarning")) (fa "fixability" (EVar "NotFixable")) (fa "needs" (EListLit (EVar "NeedsProjectIndex")))))) (EVar "ruleStaleBacktick")) (EVar "None")))
(DTypeSig false "ruleStaleBacktick" (TyFun (TyCon "StdlibIndex") (TyFun (TyCon "String") (TyFun (TyCon "FileFacts") (TyFun (TyCon "Positions") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Finding"))))))))
(DFunDef false "ruleStaleBacktick" ((PVar "idx") (PVar "path") (PVar "facts") PWild PWild) (EBlock (DoLet false false (PVar "prose") (EApp (EVar "factProseComments") (EVar "facts"))) (DoLet false false (PVar "ix") (EApp (EVar "projectIndexOf") (EVar "idx"))) (DoLet false false (PVar "file") (EIf (EBinOp "==" (EFieldAccess (EVar "facts") "ffCanonPath") (ELit (LString ""))) (EVar "path") (EFieldAccess (EVar "facts") "ffCanonPath"))) (DoLet false false (PVar "root") (EApp (EVar "memoNew") (ELam (PWild) (EApp (EApp (EVar "fileRootOf") (EVar "ix")) (EVar "file"))))) (DoLet false false (PVar "code") (EApp (EVar "memoNew") (ELam (PWild) (EApp (EApp (EVar "codeLinesOf") (EApp (EVar "factCodeLines") (EVar "facts"))) (EVar "prose"))))) (DoLet false false (PVar "words") (EApp (EVar "memoNew") (ELam (PWild) (EApp (EVar "codeWords") (EApp (EVar "memoGet") (EVar "code")))))) (DoLet false false (PVar "problem") (ELam ((PVar "span")) (EIf (EApp (EVar "isIdentifier") (EVar "span")) (EApp (EApp (EApp (EApp (EApp (EVar "staleName") (EVar "ix")) (EVar "file")) (EVar "root")) (EVar "words")) (EVar "span")) (EApp (EApp (EApp (EApp (EVar "staleQualified") (EVar "ix")) (EVar "file")) (EVar "code")) (EVar "span"))))) (DoExpr (EApp (EApp (EVar "flatMap") (EApp (EVar "commentFindings") (EVar "problem"))) (EBinOp "++" (EFieldAccess (EVar "prose") "proseBlocks") (EFieldAccess (EVar "prose") "proseLines"))))))
(DTypeSig false "codeLinesOf" (TyFun (TyApp (TyCon "Array") (TyCon "String")) (TyFun (TyCon "ProseComments") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "codeLinesOf" ((PVar "lines") (PVar "prose")) (ELetGroup ((lgb "inBlock" (clause () (EApp (EVar "fromList") (EApp (EApp (EVar "flatMap") (EVar "continuationLines")) (EFieldAccess (EVar "prose") "proseBlocks")))))) (EBlock (DoLet false false (PVar "kept") (EApp (EApp (EVar "filterList") (ELam ((PVar "i")) (EApp (EVar "not") (EApp (EApp (EVar "has") (EVar "i")) (EVar "inBlock"))))) (ERangeList (ELit (LInt 0)) (EApp (EVar "arrayLength") (EVar "lines")) false))) (DoExpr (EBinOp "++" (EApp (EApp (EVar "map") (ELam ((PVar "i")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "lines")))) (EVar "kept")) (EApp (EVar "doctestInputs") (EVar "prose")))))))
(DTypeSig false "codeWords" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "HashSet") (TyCon "String"))))
(DFunDef false "codeWords" ((PVar "lines")) (EBlock (DoLet false false (PVar "words") (EApp (EVar "new") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "l")) (EApp (EApp (EVar "lineWordsInto") (EVar "l")) (EVar "words")))) (EVar "lines"))) (DoExpr (EVar "words"))))
(DTypeSig false "doctestInputs" (TyFun (TyCon "ProseComments") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "doctestInputs" ((PVar "prose")) (EBinOp "++" (EApp (EApp (EVar "filterMap") (ELam ((PVar "c")) (EApp (EApp (EVar "stripPrefix") (ELit (LString "-- > "))) (EApp (EVar "commentText") (EVar "c"))))) (EFieldAccess (EVar "prose") "proseLines")) (EApp (EApp (EVar "flatMap") (EVar "blockInputs")) (EFieldAccess (EVar "prose") "proseBlocks"))))
(DTypeSig false "blockInputs" (TyFun (TyCon "Comment") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "blockInputs" ((PVar "c")) (EApp (EApp (EVar "filterMap") (ELam ((PVar "l")) (EApp (EApp (EVar "stripPrefix") (ELit (LString "> "))) (EApp (EVar "blockLine") (EVar "l"))))) (EApp (EVar "splitNl") (EApp (EVar "commentText") (EVar "c")))))
(DTypeSig false "blockLine" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "blockLine" ((PVar "l")) (EBlock (DoLet false false (PVar "t") (EApp (EVar "trim") (EVar "l"))) (DoExpr (EApp (EVar "trim") (EApp (EApp (EVar "optionOr") (EVar "t")) (EApp (EApp (EVar "stripPrefix") (ELit (LString "{-"))) (EVar "t")))))))
(DTypeSig false "lineWordsInto" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "HashSet") (TyCon "String")) (TyCon "Unit"))))
(DFunDef false "lineWordsInto" ((PVar "line") (PVar "words")) (ELetGroup ((lgb "cs" (clause () (EApp (EVar "stringToChars") (EVar "line")))) (lgb "n" (clause () (EApp (EVar "arrayLength") (EVar "cs")))) (lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (ELit LUnit) (EIf (EApp (EVar "isAlnum") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs"))) (EApp (EApp (EVar "keep") (EVar "i")) (EApp (EVar "wordEnd") (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EIf (EVar "otherwise") (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (lgb "wordEnd" (clause ((PVar "j")) (EIf (EBinOp "&&" (EBinOp "<" (EVar "j") (EVar "n")) (EApp (EVar "isAlnum") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "j")) (EVar "cs")))) (EApp (EVar "wordEnd") (EBinOp "+" (EVar "j") (ELit (LInt 1)))) (EVar "j")))) (lgb "keep" (clause ((PVar "start") (PVar "end")) (EBlock (DoExpr (EIf (EBinOp "&&" (EBinOp ">" (EBinOp "-" (EVar "end") (EVar "start")) (ELit (LInt 3))) (EApp (EVar "isLower") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "start")) (EVar "cs")))) (EApp (EApp (EVar "insertInPlace") (EApp (EApp (EApp (EVar "stringSlice") (EVar "start")) (EVar "end")) (EVar "line"))) (EVar "words")) (ELit LUnit))) (DoExpr (EApp (EVar "go") (EVar "end"))))))) (EApp (EVar "go") (ELit (LInt 0)))))
(DTypeSig false "continuationLines" (TyFun (TyCon "Comment") (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "continuationLines" ((PVar "c")) (EBlock (DoLet false false (PVar "first") (EApp (EVar "commentLine") (EVar "c"))) (DoExpr (ERangeList (EVar "first") (EBinOp "-" (EBinOp "+" (EVar "first") (EApp (EVar "listLen") (EApp (EVar "splitNl") (EApp (EVar "commentText") (EVar "c"))))) (ELit (LInt 1))) false))))
(DTypeSig false "commentFindings" (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))) (TyFun (TyCon "Comment") (TyApp (TyCon "List") (TyCon "Finding")))))
(DFunDef false "commentFindings" ((PVar "problem") (PVar "c")) (EIf (EApp (EApp (EVar "contains") (ELit (LString "`"))) (EApp (EVar "commentText") (EVar "c"))) (EApp (EApp (EVar "flatMap") (ELam ((PTuple (PVar "i") (PVar "l"))) (EApp (EApp (EVar "map") (EApp (EVar "finding") (EBinOp "+" (EApp (EVar "commentLine") (EVar "c")) (EVar "i")))) (EApp (EApp (EVar "filterMap") (EVar "problem")) (EApp (EVar "backticked") (EVar "l")))))) (EApp (EApp (EVar "mapWithIndex") (ELam ((PVar "i") (PVar "l")) (ETuple (EVar "i") (EVar "l")))) (EApp (EVar "splitNl") (EApp (EVar "commentText") (EVar "c"))))) (EListLit)))
(DTypeSig false "backticked" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "backticked" ((PVar "text")) (EBlock (DoLet false false (PVar "parts") (EApp (EApp (EVar "split") (ELit (LString "`"))) (EVar "text"))) (DoExpr (EIf (EApp (EVar "isEven") (EApp (EVar "listLen") (EVar "parts"))) (EListLit) (EApp (EVar "everyOther") (EApp (EApp (EVar "drop") (ELit (LInt 1))) (EVar "parts")))))))
(DTypeSig false "finding" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "Finding"))))
(DFunDef false "finding" ((PVar "line") (PVar "message")) (ERecordCreate "Finding" ((fa "rule" (EVar "ruleNameCommentStaleBacktick")) (fa "message" (EVar "message")) (fa "severity" (EVar "SevWarning")) (fa "loc" (EApp (EVar "Some") (EApp (EApp (EVar "lineLoc") (ELit (LString ""))) (EVar "line")))) (fa "fix" (EVar "noFix")))))
(DTypeSig false "everyOther" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a"))))
(DFunDef false "everyOther" ((PList)) (EListLit))
(DFunDef false "everyOther" ((PList (PVar "x"))) (EListLit (EVar "x")))
(DFunDef false "everyOther" ((PCons (PVar "x") (PCons PWild (PVar "rest")))) (EBinOp "::" (EVar "x") (EApp (EVar "everyOther") (EVar "rest"))))
(DTypeSig false "isIdentifier" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isIdentifier" ((PVar "s")) (EBlock (DoLet false false (PVar "cs") (EApp (EVar "stringToChars") (EVar "s"))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp ">" (EApp (EVar "arrayLength") (EVar "cs")) (ELit (LInt 0))) (EApp (EVar "isLower") (EApp (EApp (EVar "arrayGetUnsafe") (ELit (LInt 0))) (EVar "cs")))) (EApp (EApp (EVar "all") (EVar "isAlnum")) (EVar "cs"))))))
(DTypeSig false "isTestFile" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isTestFile" ((PVar "file")) (EBinOp "||" (EApp (EApp (EVar "endsWith") (ELit (LString "_test.mdk"))) (EVar "file")) (EApp (EApp (EVar "contains") (ELit (LString "/test/"))) (EVar "file"))))
(DTypeSig false "staleName" (TyFun (TyCon "ProjectIndex") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Memo") (TyCon "FileRoot")) (TyFun (TyApp (TyCon "Memo") (TyApp (TyCon "HashSet") (TyCon "String"))) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))))))
(DFunDef false "staleName" ((PVar "ix") (PVar "file") (PVar "root") (PVar "words") (PVar "name")) (EIf (EApp (EVar "foreignShape") (EVar "name")) (EVar "None") (EBlock (DoLet false false (PVar "rows") (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "rootRowsNamed") (EVar "ix")) (EApp (EVar "memoGet") (EVar "root"))) (EVar "NsValue")) (EVar "name")) (EApp (EApp (EApp (EApp (EVar "rootRowsNamed") (EVar "ix")) (EApp (EVar "memoGet") (EVar "root"))) (EVar "NsType")) (EVar "name")))) (DoExpr (EIf (EBinOp "||" (EBinOp "||" (EBinOp "||" (EApp (EVar "not") (EApp (EApp (EApp (EVar "goneFrom") (EVar "file")) (EVar "name")) (EVar "rows"))) (EApp (EApp (EApp (EVar "rootKnowsWord") (EVar "ix")) (EApp (EVar "memoGet") (EVar "root"))) (EVar "name"))) (EApp (EVar "isKeyword") (EVar "name"))) (EApp (EApp (EVar "has") (EVar "name")) (EApp (EVar "memoGet") (EVar "words")))) (EVar "None") (EMatch (EVar "rows") (arm (PList) () (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` in this comment names nothing declared in this file's project or the stdlib"))))) (arm (PCons (PVar "row") PWild) () (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` in this comment is declared only for tests, in `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "row") "ixrModule"))) (ELit (LString "`")))))))))))
(DTypeSig false "goneFrom" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "IndexRow")) (TyCon "Bool")))))
(DFunDef false "goneFrom" ((PVar "file") (PVar "name") (PVar "rows")) (EBinOp "||" (EApp (EVar "isEmptyL") (EVar "rows")) (EBinOp "&&" (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "isTestFile") (EVar "file"))) (EApp (EApp (EVar "any") (EVar "isUpper")) (EApp (EVar "stringToChars") (EVar "name")))) (EApp (EApp (EVar "allList") (ELam ((PVar "row")) (EApp (EApp (EVar "endsWith") (ELit (LString "_test"))) (EFieldAccess (EVar "row") "ixrModule")))) (EVar "rows")))))
(DTypeSig false "staleQualified" (TyFun (TyCon "ProjectIndex") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Memo") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "staleQualified" ((PVar "ix") (PVar "file") (PVar "code") (PVar "span")) (EMatch (EApp (EVar "qualifiedName") (EVar "span")) (arm (PCon "Some" (PTuple (PVar "path") (PVar "name"))) ((GBool (EBinOp "&&" (EApp (EApp (EApp (EApp (EVar "isStaleIn") (EVar "ix")) (EVar "file")) (EVar "path")) (EVar "name")) (EApp (EVar "not") (EApp (EApp (EVar "anyList") (EApp (EVar "contains") (EVar "span"))) (EApp (EVar "memoGet") (EVar "code"))))))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "span"))) (ELit (LString "` in this comment: the module `"))) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "` declares no `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "`"))))) (arm PWild () (EVar "None"))))
(DTypeSig false "qualifiedName" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "qualifiedName" ((PVar "span")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "lastIndexOf") (ELit (LString "."))) (EVar "span"))) (ELam ((PVar "dot")) (ELet false (PVar "path") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EVar "dot")) (EVar "span")) (ELet false (PVar "name") (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "+" (EVar "dot") (ELit (LInt 1)))) (EApp (EVar "stringLength") (EVar "span"))) (EVar "span")) (EIf (EBinOp "&&" (EApp (EApp (EVar "all") (EVar "isIdentifier")) (EApp (EApp (EVar "split") (ELit (LString "."))) (EVar "path"))) (EApp (EVar "isName") (EVar "name"))) (EApp (EVar "Some") (ETuple (EVar "path") (EVar "name"))) (EVar "None")))))))
(DTypeSig false "isName" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isName" ((PVar "s")) (EBlock (DoLet false false (PVar "cs") (EApp (EVar "stringToChars") (EVar "s"))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp ">" (EApp (EVar "arrayLength") (EVar "cs")) (ELit (LInt 0))) (EApp (EVar "isAlnum") (EApp (EApp (EVar "arrayGetUnsafe") (ELit (LInt 0))) (EVar "cs")))) (EApp (EVar "not") (EApp (EVar "isDigit") (EApp (EApp (EVar "arrayGetUnsafe") (ELit (LInt 0))) (EVar "cs"))))) (EApp (EApp (EVar "all") (EVar "isAlnum")) (EVar "cs"))))))
(DTypeSig false "isStaleIn" (TyFun (TyCon "ProjectIndex") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))))
(DFunDef false "isStaleIn" ((PVar "ix") (PVar "file") (PVar "path") (PVar "name")) (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "foreignShape") (EVar "name"))) (EMatch (EApp (EApp (EApp (EApp (EVar "rootModuleRowsNamed") (EVar "ix")) (EVar "file")) (EVar "path")) (EVar "name")) (arm (PCon "Some" (PTuple (PList) (PVar "elsewhere"))) () (EBinOp "||" (EBinOp "||" (EApp (EVar "isNonEmptyL") (EVar "elsewhere")) (EApp (EApp (EVar "contains") (ELit (LString "_"))) (EVar "path"))) (EApp (EApp (EVar "contains") (ELit (LString "."))) (EVar "path")))) (arm PWild () (EVar "False")))))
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
(DUse false (UseGroup ("support" "util") ((mem "allList" false) (mem "anyList" false) (mem "filterList" false) (mem "splitNl" false) (mem "listLen" false) (mem "isEmptyL" false) (mem "isNonEmptyL" false))))
(DUse false (UseGroup ("support" "char") ((mem "isAlnum" false) (mem "isLower" false) (mem "isUpper" false) (mem "isDigit" false))))
(DUse false (UseGroup ("string") ((mem "endsWith" false) (mem "split" false) (mem "startsWith" false) (mem "contains" false) (mem "lastIndexOf" false) (mem "stripPrefix" false) (mem "trim" false))))
(DUse false (UseGroup ("hash_set") ((mem "HashSet" false) (mem "new" false) (mem "fromList" false) (mem "has" false) (mem "insertInPlace" false))))
(DUse false (UseGroup ("list") ((mem "mapWithIndex" false) (mem "drop" false) (mem "filterMap" false))))
(DUse false (UseGroup ("tools" "lint_core") ((mem "Category" true) (mem "FileFacts" false) (mem "Finding" true) (mem "Fixability" true) (mem "Need" true) (mem "ProseComments" true) (mem "Ratchet" true) (mem "Rule" false) (mem "RuleMeta" true) (mem "Scope" true) (mem "StdlibIndex" false) (mem "factCodeLines" false) (mem "factProseComments" false) (mem "mkRule" false) (mem "noFix" false) (mem "projectIndexOf" false) (mem "Memo" false) (mem "memoNew" false) (mem "memoGet" false))))
(DUse false (UseGroup ("tools" "lint_index") ((mem "ProjectIndex" false) (mem "FileRoot" false) (mem "IndexRow" true) (mem "Ns" true) (mem "fileRootOf" false) (mem "rootRowsNamed" false) (mem "rootKnowsWord" false) (mem "rootModuleRowsNamed" false))))
(DUse false (UseGroup ("tools" "lint_shared") ((mem "lineLoc" false) (mem "ruleNameCommentStaleBacktick" false))))
(DTypeSig true "rule" (TyCon "Rule"))
(DFunDef false "rule" () (EApp (EApp (EApp (EVar "mkRule") (ERecordCreate "RuleMeta" ((fa "name" (EVar "ruleNameCommentStaleBacktick")) (fa "summary" (ELit (LString "a backticked identifier in a comment names nothing the file's own project, its declared dependencies or the stdlib declares, or a `module.name` names a module that does not declare it, and it occurs in no code line or doctest of the file (#4319)"))) (fa "doc" (ELit (LString "A comment that names a function or value in backticks goes stale when the name is renamed or deleted, and no other gate notices. The rule reads each backticked lowercase identifier in a prose comment and accepts it when it is a declaration of the file's own project (the nearest `medaka.toml` above it, or its own directory), of a project that manifest declares under `[dependencies]` (and theirs in turn), or of the stdlib, a record field or a module-name segment there, a Medaka keyword, or a whole word on some code line or doctest input of the same file. A name only an undeclared project declares is a finding, whatever else the run lints, so a file gets one verdict however it is invoked. A name spelled like no Medaka declaration is skipped: three characters or fewer, a mangled `__` name, a C-runtime, C-library or gate-name prefix, a hex hash, or a word of SQL, LLVM IR, WebAssembly, C or the shell. Anything else names a thing that is gone, or a local of another file: point the comment at the live top-level name, restate the constraint without it, or delete the comment.\n\nTwo more kinds of name are findings. A camelCase name that only `_test` modules declare is one in a comment of any file that is not itself a test, since no other module can import it. So is a qualified `module.name`, where the module part is a module id of the project or its last segments, and that module declares no such name: write the module that declares it, not one that exports it again. A qualified name is skipped when the index cannot vouch for it: a stdlib module, a path that is itself a module, a name declared nowhere under a qualifier of one plain word, a span that stands on a code line of the file, or a file that lies directly in its project's root directory.\n\nBefore:\n  -- see `oldHelper` for the cache key\nAfter:\n  -- see `cacheKey` for the cache key"))) (fa "category" (EVar "Style")) (fa "scope" (EVar "Internal")) (fa "ratchet" (EVar "Gated")) (fa "defaultSeverity" (EVar "SevWarning")) (fa "fixability" (EVar "NotFixable")) (fa "needs" (EListLit (EVar "NeedsProjectIndex")))))) (EVar "ruleStaleBacktick")) (EVar "None")))
(DTypeSig false "ruleStaleBacktick" (TyFun (TyCon "StdlibIndex") (TyFun (TyCon "String") (TyFun (TyCon "FileFacts") (TyFun (TyCon "Positions") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Finding"))))))))
(DFunDef false "ruleStaleBacktick" ((PVar "idx") (PVar "path") (PVar "facts") PWild PWild) (EBlock (DoLet false false (PVar "prose") (EApp (EVar "factProseComments") (EVar "facts"))) (DoLet false false (PVar "ix") (EApp (EVar "projectIndexOf") (EVar "idx"))) (DoLet false false (PVar "file") (EIf (EBinOp "==" (EFieldAccess (EVar "facts") "ffCanonPath") (ELit (LString ""))) (EVar "path") (EFieldAccess (EVar "facts") "ffCanonPath"))) (DoLet false false (PVar "root") (EApp (EVar "memoNew") (ELam (PWild) (EApp (EApp (EVar "fileRootOf") (EVar "ix")) (EVar "file"))))) (DoLet false false (PVar "code") (EApp (EVar "memoNew") (ELam (PWild) (EApp (EApp (EVar "codeLinesOf") (EApp (EVar "factCodeLines") (EVar "facts"))) (EVar "prose"))))) (DoLet false false (PVar "words") (EApp (EVar "memoNew") (ELam (PWild) (EApp (EVar "codeWords") (EApp (EVar "memoGet") (EVar "code")))))) (DoLet false false (PVar "problem") (ELam ((PVar "span")) (EIf (EApp (EVar "isIdentifier") (EVar "span")) (EApp (EApp (EApp (EApp (EApp (EVar "staleName") (EVar "ix")) (EVar "file")) (EVar "root")) (EVar "words")) (EVar "span")) (EApp (EApp (EApp (EApp (EVar "staleQualified") (EVar "ix")) (EVar "file")) (EVar "code")) (EVar "span"))))) (DoExpr (EApp (EApp (EDictApp "flatMap") (EApp (EVar "commentFindings") (EVar "problem"))) (EBinOp "++" (EFieldAccess (EVar "prose") "proseBlocks") (EFieldAccess (EVar "prose") "proseLines"))))))
(DTypeSig false "codeLinesOf" (TyFun (TyApp (TyCon "Array") (TyCon "String")) (TyFun (TyCon "ProseComments") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "codeLinesOf" ((PVar "lines") (PVar "prose")) (ELetGroup ((lgb "inBlock" (clause () (EApp (EVar "fromList") (EApp (EApp (EDictApp "flatMap") (EVar "continuationLines")) (EFieldAccess (EVar "prose") "proseBlocks")))))) (EBlock (DoLet false false (PVar "kept") (EApp (EApp (EVar "filterList") (ELam ((PVar "i")) (EApp (EVar "not") (EApp (EApp (EVar "has") (EVar "i")) (EVar "inBlock"))))) (ERangeList (ELit (LInt 0)) (EApp (EVar "arrayLength") (EVar "lines")) false))) (DoExpr (EBinOp "++" (EApp (EApp (EMethodRef "map") (ELam ((PVar "i")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "lines")))) (EVar "kept")) (EApp (EVar "doctestInputs") (EVar "prose")))))))
(DTypeSig false "codeWords" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "HashSet") (TyCon "String"))))
(DFunDef false "codeWords" ((PVar "lines")) (EBlock (DoLet false false (PVar "words") (EApp (EVar "new") (ELit LUnit))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "l")) (EApp (EApp (EVar "lineWordsInto") (EVar "l")) (EVar "words")))) (EVar "lines"))) (DoExpr (EVar "words"))))
(DTypeSig false "doctestInputs" (TyFun (TyCon "ProseComments") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "doctestInputs" ((PVar "prose")) (EBinOp "++" (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "c")) (EApp (EApp (EVar "stripPrefix") (ELit (LString "-- > "))) (EApp (EVar "commentText") (EVar "c"))))) (EFieldAccess (EVar "prose") "proseLines")) (EApp (EApp (EDictApp "flatMap") (EVar "blockInputs")) (EFieldAccess (EVar "prose") "proseBlocks"))))
(DTypeSig false "blockInputs" (TyFun (TyCon "Comment") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "blockInputs" ((PVar "c")) (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "l")) (EApp (EApp (EVar "stripPrefix") (ELit (LString "> "))) (EApp (EVar "blockLine") (EVar "l"))))) (EApp (EVar "splitNl") (EApp (EVar "commentText") (EVar "c")))))
(DTypeSig false "blockLine" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "blockLine" ((PVar "l")) (EBlock (DoLet false false (PVar "t") (EApp (EVar "trim") (EVar "l"))) (DoExpr (EApp (EVar "trim") (EApp (EApp (EVar "optionOr") (EVar "t")) (EApp (EApp (EVar "stripPrefix") (ELit (LString "{-"))) (EVar "t")))))))
(DTypeSig false "lineWordsInto" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "HashSet") (TyCon "String")) (TyCon "Unit"))))
(DFunDef false "lineWordsInto" ((PVar "line") (PVar "words")) (ELetGroup ((lgb "cs" (clause () (EApp (EVar "stringToChars") (EVar "line")))) (lgb "n" (clause () (EApp (EVar "arrayLength") (EVar "cs")))) (lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (ELit LUnit) (EIf (EApp (EVar "isAlnum") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs"))) (EApp (EApp (EVar "keep") (EVar "i")) (EApp (EVar "wordEnd") (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EIf (EVar "otherwise") (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (lgb "wordEnd" (clause ((PVar "j")) (EIf (EBinOp "&&" (EBinOp "<" (EVar "j") (EVar "n")) (EApp (EVar "isAlnum") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "j")) (EVar "cs")))) (EApp (EVar "wordEnd") (EBinOp "+" (EVar "j") (ELit (LInt 1)))) (EVar "j")))) (lgb "keep" (clause ((PVar "start") (PVar "end")) (EBlock (DoExpr (EIf (EBinOp "&&" (EBinOp ">" (EBinOp "-" (EVar "end") (EVar "start")) (ELit (LInt 3))) (EApp (EVar "isLower") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "start")) (EVar "cs")))) (EApp (EApp (EVar "insertInPlace") (EApp (EApp (EApp (EVar "stringSlice") (EVar "start")) (EVar "end")) (EVar "line"))) (EVar "words")) (ELit LUnit))) (DoExpr (EApp (EVar "go") (EVar "end"))))))) (EApp (EVar "go") (ELit (LInt 0)))))
(DTypeSig false "continuationLines" (TyFun (TyCon "Comment") (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "continuationLines" ((PVar "c")) (EBlock (DoLet false false (PVar "first") (EApp (EVar "commentLine") (EVar "c"))) (DoExpr (ERangeList (EVar "first") (EBinOp "-" (EBinOp "+" (EVar "first") (EApp (EVar "listLen") (EApp (EVar "splitNl") (EApp (EVar "commentText") (EVar "c"))))) (ELit (LInt 1))) false))))
(DTypeSig false "commentFindings" (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))) (TyFun (TyCon "Comment") (TyApp (TyCon "List") (TyCon "Finding")))))
(DFunDef false "commentFindings" ((PVar "problem") (PVar "c")) (EIf (EApp (EApp (EVar "contains") (ELit (LString "`"))) (EApp (EVar "commentText") (EVar "c"))) (EApp (EApp (EDictApp "flatMap") (ELam ((PTuple (PVar "i") (PVar "l"))) (EApp (EApp (EMethodRef "map") (EApp (EVar "finding") (EBinOp "+" (EApp (EVar "commentLine") (EVar "c")) (EVar "i")))) (EApp (EApp (EMethodRef "filterMap") (EVar "problem")) (EApp (EVar "backticked") (EVar "l")))))) (EApp (EApp (EVar "mapWithIndex") (ELam ((PVar "i") (PVar "l")) (ETuple (EVar "i") (EVar "l")))) (EApp (EVar "splitNl") (EApp (EVar "commentText") (EVar "c"))))) (EListLit)))
(DTypeSig false "backticked" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "backticked" ((PVar "text")) (EBlock (DoLet false false (PVar "parts") (EApp (EApp (EVar "split") (ELit (LString "`"))) (EVar "text"))) (DoExpr (EIf (EApp (EVar "isEven") (EApp (EVar "listLen") (EVar "parts"))) (EListLit) (EApp (EVar "everyOther") (EApp (EApp (EVar "drop") (ELit (LInt 1))) (EVar "parts")))))))
(DTypeSig false "finding" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "Finding"))))
(DFunDef false "finding" ((PVar "line") (PVar "message")) (ERecordCreate "Finding" ((fa "rule" (EVar "ruleNameCommentStaleBacktick")) (fa "message" (EVar "message")) (fa "severity" (EVar "SevWarning")) (fa "loc" (EApp (EVar "Some") (EApp (EApp (EVar "lineLoc") (ELit (LString ""))) (EVar "line")))) (fa "fix" (EVar "noFix")))))
(DTypeSig false "everyOther" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a"))))
(DFunDef false "everyOther" ((PList)) (EListLit))
(DFunDef false "everyOther" ((PList (PVar "x"))) (EListLit (EVar "x")))
(DFunDef false "everyOther" ((PCons (PVar "x") (PCons PWild (PVar "rest")))) (EBinOp "::" (EVar "x") (EApp (EVar "everyOther") (EVar "rest"))))
(DTypeSig false "isIdentifier" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isIdentifier" ((PVar "s")) (EBlock (DoLet false false (PVar "cs") (EApp (EVar "stringToChars") (EVar "s"))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp ">" (EApp (EVar "arrayLength") (EVar "cs")) (ELit (LInt 0))) (EApp (EVar "isLower") (EApp (EApp (EVar "arrayGetUnsafe") (ELit (LInt 0))) (EVar "cs")))) (EApp (EApp (EDictApp "all") (EVar "isAlnum")) (EVar "cs"))))))
(DTypeSig false "isTestFile" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isTestFile" ((PVar "file")) (EBinOp "||" (EApp (EApp (EVar "endsWith") (ELit (LString "_test.mdk"))) (EVar "file")) (EApp (EApp (EVar "contains") (ELit (LString "/test/"))) (EVar "file"))))
(DTypeSig false "staleName" (TyFun (TyCon "ProjectIndex") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Memo") (TyCon "FileRoot")) (TyFun (TyApp (TyCon "Memo") (TyApp (TyCon "HashSet") (TyCon "String"))) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))))))
(DFunDef false "staleName" ((PVar "ix") (PVar "file") (PVar "root") (PVar "words") (PVar "name")) (EIf (EApp (EVar "foreignShape") (EVar "name")) (EVar "None") (EBlock (DoLet false false (PVar "rows") (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "rootRowsNamed") (EVar "ix")) (EApp (EVar "memoGet") (EVar "root"))) (EVar "NsValue")) (EVar "name")) (EApp (EApp (EApp (EApp (EVar "rootRowsNamed") (EVar "ix")) (EApp (EVar "memoGet") (EVar "root"))) (EVar "NsType")) (EVar "name")))) (DoExpr (EIf (EBinOp "||" (EBinOp "||" (EBinOp "||" (EApp (EVar "not") (EApp (EApp (EApp (EVar "goneFrom") (EVar "file")) (EVar "name")) (EVar "rows"))) (EApp (EApp (EApp (EVar "rootKnowsWord") (EVar "ix")) (EApp (EVar "memoGet") (EVar "root"))) (EVar "name"))) (EApp (EVar "isKeyword") (EVar "name"))) (EApp (EApp (EVar "has") (EVar "name")) (EApp (EVar "memoGet") (EVar "words")))) (EVar "None") (EMatch (EVar "rows") (arm (PList) () (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` in this comment names nothing declared in this file's project or the stdlib"))))) (arm (PCons (PVar "row") PWild) () (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` in this comment is declared only for tests, in `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "row") "ixrModule"))) (ELit (LString "`")))))))))))
(DTypeSig false "goneFrom" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "IndexRow")) (TyCon "Bool")))))
(DFunDef false "goneFrom" ((PVar "file") (PVar "name") (PVar "rows")) (EBinOp "||" (EApp (EVar "isEmptyL") (EVar "rows")) (EBinOp "&&" (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "isTestFile") (EVar "file"))) (EApp (EApp (EDictApp "any") (EVar "isUpper")) (EApp (EVar "stringToChars") (EVar "name")))) (EApp (EApp (EVar "allList") (ELam ((PVar "row")) (EApp (EApp (EVar "endsWith") (ELit (LString "_test"))) (EFieldAccess (EVar "row") "ixrModule")))) (EVar "rows")))))
(DTypeSig false "staleQualified" (TyFun (TyCon "ProjectIndex") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Memo") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "staleQualified" ((PVar "ix") (PVar "file") (PVar "code") (PVar "span")) (EMatch (EApp (EVar "qualifiedName") (EVar "span")) (arm (PCon "Some" (PTuple (PVar "path") (PVar "name"))) ((GBool (EBinOp "&&" (EApp (EApp (EApp (EApp (EVar "isStaleIn") (EVar "ix")) (EVar "file")) (EVar "path")) (EVar "name")) (EApp (EVar "not") (EApp (EApp (EVar "anyList") (EApp (EVar "contains") (EVar "span"))) (EApp (EVar "memoGet") (EVar "code"))))))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "span"))) (ELit (LString "` in this comment: the module `"))) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "` declares no `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "`"))))) (arm PWild () (EVar "None"))))
(DTypeSig false "qualifiedName" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "qualifiedName" ((PVar "span")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "lastIndexOf") (ELit (LString "."))) (EVar "span"))) (ELam ((PVar "dot")) (ELet false (PVar "path") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EVar "dot")) (EVar "span")) (ELet false (PVar "name") (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "+" (EVar "dot") (ELit (LInt 1)))) (EApp (EVar "stringLength") (EVar "span"))) (EVar "span")) (EIf (EBinOp "&&" (EApp (EApp (EDictApp "all") (EVar "isIdentifier")) (EApp (EApp (EVar "split") (ELit (LString "."))) (EVar "path"))) (EApp (EVar "isName") (EVar "name"))) (EApp (EVar "Some") (ETuple (EVar "path") (EVar "name"))) (EVar "None")))))))
(DTypeSig false "isName" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isName" ((PVar "s")) (EBlock (DoLet false false (PVar "cs") (EApp (EVar "stringToChars") (EVar "s"))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp ">" (EApp (EVar "arrayLength") (EVar "cs")) (ELit (LInt 0))) (EApp (EVar "isAlnum") (EApp (EApp (EVar "arrayGetUnsafe") (ELit (LInt 0))) (EVar "cs")))) (EApp (EVar "not") (EApp (EVar "isDigit") (EApp (EApp (EVar "arrayGetUnsafe") (ELit (LInt 0))) (EVar "cs"))))) (EApp (EApp (EDictApp "all") (EVar "isAlnum")) (EVar "cs"))))))
(DTypeSig false "isStaleIn" (TyFun (TyCon "ProjectIndex") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))))
(DFunDef false "isStaleIn" ((PVar "ix") (PVar "file") (PVar "path") (PVar "name")) (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "foreignShape") (EVar "name"))) (EMatch (EApp (EApp (EApp (EApp (EVar "rootModuleRowsNamed") (EVar "ix")) (EVar "file")) (EVar "path")) (EVar "name")) (arm (PCon "Some" (PTuple (PList) (PVar "elsewhere"))) () (EBinOp "||" (EBinOp "||" (EApp (EVar "isNonEmptyL") (EVar "elsewhere")) (EApp (EApp (EVar "contains") (ELit (LString "_"))) (EVar "path"))) (EApp (EApp (EVar "contains") (ELit (LString "."))) (EVar "path")))) (arm PWild () (EVar "False")))))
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
