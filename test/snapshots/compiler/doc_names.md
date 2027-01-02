# META
source_lines=172
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/doc_names.mdk — `medaka doc --check`: the names a module's doc
-- comments write in backticks, held to what a reader of its page can see.
--
-- A page shows its own headings and signatures, the prelude's (`core` and `runtime`),
-- and the library's modules, which a dotted name opens with.  A backticked name that
-- is none of these leads nowhere.  The pages are read as rendered Markdown, so the
-- check sees what the reader does.

import char.{isAlphaAscii, isLowerAscii}
import support.char.{isIdentChar}
import set as S
import set.{Set}
import list.{get}
import string.{fromChars, lines, split, startsWith, stripPrefix, take, words}

-- A name on a page that the page does not show, and the heading it stands under.
public export data NameFault = NameFault {
  written : String,
  entry : String,
  qualifier : Option String,
} deriving (Eq, Debug)

export
faultText : NameFault -> String
faultText fault = match fault.qualifier
  None =>
    "`\{fault.written}` under `\{fault.entry}` names nothing visible on the page"
  Some q =>
    "`\{fault.written}` under `\{fault.entry}` qualifies with `\{q}`, which is neither a stdlib module nor visible on the page"

-- What every page may name: the language's own words, the library's [modules] with the
-- directories they are in, and what the pages of the [prelude] modules declare.
export
namesEverywhere : List String -> List String -> Set String
namesEverywhere modules prelude =
  S.fromList
    (languageWords
      ++ modules
      ++ flatMap directoryOf modules
      ++ flatMap (declaredOn << pageParts) prelude)

languageWords : List String
languageWords = [
  "match", "if", "then", "else", "let", "in", "data", "type", "impl",
  "interface", "import", "export", "public", "deriving", "where", "do", "defer",
  "extern", "prop", "test", "newtype", "True", "False", "not", "otherwise",
  "main", "Int", "Float", "String", "Bool", "Char", "Unit", "List", "Array",
  "Ref", "Option", "Result", "Effect", "Type"
]

directoryOf : String -> List String
directoryOf moduleId = match split "." moduleId
  [dir, _] => [dir]
  _ => []

-- The faults of the [page] of a module, in the page's order.  [excused] are spans its
-- prose may quote all the same.
export
pageFaults : Set String -> List String -> String -> List NameFault
pageFaults everywhere excused page =
  let parts = pageParts page
  let shown = S.fromList (excused ++ flatMap shownBy parts)
  let known name = S.has name shown || S.has name everywhere
  go known (S.fromList excused) "(module)" parts
  where
    go _ _ _ [] = []
    go known quoted _ ((Heading span) :: rest) = go known quoted span rest
    go known quoted entry ((Code _) :: rest) = go known quoted entry rest
    go known quoted entry ((Prose line) :: rest) =
      filterMap (faultOf known quoted entry) (spansOf line)
        ++ go known quoted entry rest

-- A single name with no lower-case letter is a constant of some other text.
faultOf : (String -> Bool) -> Set String -> String -> String -> Option NameFault
faultOf known quoted entry written
  | S.has written quoted = None
  | otherwise = match split "." written
    [name] if isName name && any isLowerAscii (toList (stringToChars name)) =>
      if known name then
        None
      else
        Some NameFault { written = written, entry = entry, qualifier = None }
    q :: _ :: _ if all isName (split "." written) =>
      if known q then
        None
      else
        Some NameFault { written = written, entry = entry, qualifier = Some q }
    _ => None

isName : String -> Bool
isName s = match toList (stringToChars s)
  [] => False
  c :: rest => (isAlphaAscii c || c == '_') && all isIdentChar rest

-- ── the parts of a page ─────────────────────────────────────────────────────

-- A heading that names an entry, a line of a signature block, and a line of prose.
data Part = Heading String | Code String | Prose String

-- The lines of an example, which is a block with a language, are no part, nor is the
-- line of an interface's implementors: the generator writes it, and it links types of
-- other modules to their pages.
pageParts : String -> List Part
pageParts page = outside (lines page)
  where
    outside [] = []
    outside (l :: rest) = match stripPrefix "```" l
      Some "" => inside Code rest
      Some _ => skipped rest
      None => match headingSpan l
        Some span => Heading span :: outside rest
        None if startsWith "#" l || startsWith "Implemented by: " l =>
          outside rest
        None => Prose l :: outside rest
    inside _ [] = []
    inside part (l :: rest)
      | startsWith "```" l = outside rest
      | otherwise = part l :: inside part rest
    skipped [] = []
    skipped (l :: rest)
      | startsWith "```" l = outside rest
      | otherwise = skipped rest

-- The code span that opens a heading below the page's own.
headingSpan : String -> Option String
headingSpan l = match words l
  hashes :: first :: _ if startsWith "##" hashes && startsWith "`" first =>
    get 1 (split "`" l)
  _ => None

-- The text of each closed `code span` of a line.
spansOf : String -> List String
spansOf l = outside (split "`" l)
  where
    outside (_ :: span :: rest@(_ :: _)) =
      if span == "" then outside rest else span :: outside rest
    outside _ = []

firstWord : String -> String
firstWord s = option "" identity (get 0 (words s))

-- What a page shows to its own prose.
shownBy : Part -> List String
shownBy (Heading span) = [firstWord span]
shownBy (Code l) = namesIn l
shownBy (Prose _) = []

-- What a prelude page declares to every other: its entries, the types and
-- constructors of its signatures, and the methods.
declaredOn : List Part -> List String
declaredOn parts = flatMap declared parts
  where
    declared (Heading span) = [firstWord span]
    declared (Code l) = filter startsUpper (namesIn l) ++ methodOf l
    declared (Prose _) = []

startsUpper : String -> Bool
startsUpper s = take 1 s >= "A" && take 1 s <= "Z"

methodOf : String -> List String
methodOf l = match stripPrefix "  " l
  Some rest => match namesIn rest
    name :: _ if startsWith "\{name} : " rest => [name]
    _ => []
  None => []

-- The runs of name characters of a line.
namesIn : String -> List String
namesIn l =
  words
    (fromChars
      (map (c => if isIdentChar c then c else ' ') (toList (stringToChars l))))
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("char") ((mem "isAlphaAscii" false) (mem "isLowerAscii" false))))
(DUse false (UseGroup ("support" "char") ((mem "isIdentChar" false))))
(DUse false (UseAlias ("set") "S"))
(DUse false (UseGroup ("set") ((mem "Set" false))))
(DUse false (UseGroup ("list") ((mem "get" false))))
(DUse false (UseGroup ("string") ((mem "fromChars" false) (mem "lines" false) (mem "split" false) (mem "startsWith" false) (mem "stripPrefix" false) (mem "take" false) (mem "words" false))))
(DData Public "NameFault" () ((variant "NameFault" (ConNamed (field "written" (TyCon "String")) (field "entry" (TyCon "String")) (field "qualifier" (TyApp (TyCon "Option") (TyCon "String")))))) ())
(DImpl true "Eq" ((TyCon "NameFault")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "NameFault" ((rf "written" (PVar "$der$a0")) (rf "entry" (PVar "$der$a1")) (rf "qualifier" (PVar "$der$a2"))) false) (PRec "NameFault" ((rf "written" (PVar "$der$b0")) (rf "entry" (PVar "$der$b1")) (rf "qualifier" (PVar "$der$b2"))) false)) () (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))))))))
(DImpl true "Debug" ((TyCon "NameFault")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "NameFault" ((rf "written" (PVar "$der$a0")) (rf "entry" (PVar "$der$a1")) (rf "qualifier" (PVar "$der$a2"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "NameFault {")) (ELit (LString " written = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", entry = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", qualifier = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString " }"))))))))
(DTypeSig true "faultText" (TyFun (TyCon "NameFault") (TyCon "String")))
(DFunDef false "faultText" ((PVar "fault")) (EMatch (EFieldAccess (EVar "fault") "qualifier") (arm (PCon "None") () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EFieldAccess (EVar "fault") "written"))) (ELit (LString "` under `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "fault") "entry"))) (ELit (LString "` names nothing visible on the page")))) (arm (PCon "Some" (PVar "q")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EFieldAccess (EVar "fault") "written"))) (ELit (LString "` under `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "fault") "entry"))) (ELit (LString "` qualifies with `"))) (EApp (EVar "$core.display") (EVar "q"))) (ELit (LString "`, which is neither a stdlib module nor visible on the page"))))))
(DTypeSig true "namesEverywhere" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Set") (TyCon "String")))))
(DFunDef false "namesEverywhere" ((PVar "modules") (PVar "prelude")) (EApp (EVar "S.fromList") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EVar "languageWords") (EVar "modules")) (EApp (EApp (EVar "flatMap") (EVar "directoryOf")) (EVar "modules"))) (EApp (EApp (EVar "flatMap") (EBinOp "<<" (EVar "declaredOn") (EVar "pageParts"))) (EVar "prelude")))))
(DTypeSig false "languageWords" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "languageWords" () (EListLit (ELit (LString "match")) (ELit (LString "if")) (ELit (LString "then")) (ELit (LString "else")) (ELit (LString "let")) (ELit (LString "in")) (ELit (LString "data")) (ELit (LString "type")) (ELit (LString "impl")) (ELit (LString "interface")) (ELit (LString "import")) (ELit (LString "export")) (ELit (LString "public")) (ELit (LString "deriving")) (ELit (LString "where")) (ELit (LString "do")) (ELit (LString "defer")) (ELit (LString "extern")) (ELit (LString "prop")) (ELit (LString "test")) (ELit (LString "newtype")) (ELit (LString "True")) (ELit (LString "False")) (ELit (LString "not")) (ELit (LString "otherwise")) (ELit (LString "main")) (ELit (LString "Int")) (ELit (LString "Float")) (ELit (LString "String")) (ELit (LString "Bool")) (ELit (LString "Char")) (ELit (LString "Unit")) (ELit (LString "List")) (ELit (LString "Array")) (ELit (LString "Ref")) (ELit (LString "Option")) (ELit (LString "Result")) (ELit (LString "Effect")) (ELit (LString "Type"))))
(DTypeSig false "directoryOf" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "directoryOf" ((PVar "moduleId")) (EMatch (EApp (EApp (EVar "split") (ELit (LString "."))) (EVar "moduleId")) (arm (PList (PVar "dir") PWild) () (EListLit (EVar "dir"))) (arm PWild () (EListLit))))
(DTypeSig true "pageFaults" (TyFun (TyApp (TyCon "Set") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "NameFault"))))))
(DFunDef false "pageFaults" ((PVar "everywhere") (PVar "excused") (PVar "page")) (ELetGroup ((lgb "go" (clause (PWild PWild PWild (PList)) (EListLit)) (clause ((PVar "known") (PVar "quoted") PWild (PCons (PCon "Heading" (PVar "span")) (PVar "rest"))) (EApp (EApp (EApp (EApp (EVar "go") (EVar "known")) (EVar "quoted")) (EVar "span")) (EVar "rest"))) (clause ((PVar "known") (PVar "quoted") (PVar "entry") (PCons (PCon "Code" PWild) (PVar "rest"))) (EApp (EApp (EApp (EApp (EVar "go") (EVar "known")) (EVar "quoted")) (EVar "entry")) (EVar "rest"))) (clause ((PVar "known") (PVar "quoted") (PVar "entry") (PCons (PCon "Prose" (PVar "line")) (PVar "rest"))) (EBinOp "++" (EApp (EApp (EVar "filterMap") (EApp (EApp (EApp (EVar "faultOf") (EVar "known")) (EVar "quoted")) (EVar "entry"))) (EApp (EVar "spansOf") (EVar "line"))) (EApp (EApp (EApp (EApp (EVar "go") (EVar "known")) (EVar "quoted")) (EVar "entry")) (EVar "rest")))))) (EBlock (DoLet false false (PVar "parts") (EApp (EVar "pageParts") (EVar "page"))) (DoLet false false (PVar "shown") (EApp (EVar "S.fromList") (EBinOp "++" (EVar "excused") (EApp (EApp (EVar "flatMap") (EVar "shownBy")) (EVar "parts"))))) (DoLet false true (PVar "known") (ELam ((PVar "name")) (EBinOp "||" (EApp (EApp (EVar "S.has") (EVar "name")) (EVar "shown")) (EApp (EApp (EVar "S.has") (EVar "name")) (EVar "everywhere"))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "go") (EVar "known")) (EApp (EVar "S.fromList") (EVar "excused"))) (ELit (LString "(module)"))) (EVar "parts"))))))
(DTypeSig false "faultOf" (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyApp (TyCon "Set") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "NameFault")))))))
(DFunDef false "faultOf" ((PVar "known") (PVar "quoted") (PVar "entry") (PVar "written")) (EIf (EApp (EApp (EVar "S.has") (EVar "written")) (EVar "quoted")) (EVar "None") (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "split") (ELit (LString "."))) (EVar "written")) (arm (PList (PVar "name")) ((GBool (EBinOp "&&" (EApp (EVar "isName") (EVar "name")) (EApp (EApp (EVar "any") (EVar "isLowerAscii")) (EApp (EVar "toList") (EApp (EVar "stringToChars") (EVar "name"))))))) (EIf (EApp (EVar "known") (EVar "name")) (EVar "None") (EApp (EVar "Some") (ERecordCreate "NameFault" ((fa "written" (EVar "written")) (fa "entry" (EVar "entry")) (fa "qualifier" (EVar "None"))))))) (arm (PCons (PVar "q") (PCons PWild PWild)) ((GBool (EApp (EApp (EVar "all") (EVar "isName")) (EApp (EApp (EVar "split") (ELit (LString "."))) (EVar "written"))))) (EIf (EApp (EVar "known") (EVar "q")) (EVar "None") (EApp (EVar "Some") (ERecordCreate "NameFault" ((fa "written" (EVar "written")) (fa "entry" (EVar "entry")) (fa "qualifier" (EApp (EVar "Some") (EVar "q")))))))) (arm PWild () (EVar "None"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "isName" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isName" ((PVar "s")) (EMatch (EApp (EVar "toList") (EApp (EVar "stringToChars") (EVar "s"))) (arm (PList) () (EVar "False")) (arm (PCons (PVar "c") (PVar "rest")) () (EBinOp "&&" (EBinOp "||" (EApp (EVar "isAlphaAscii") (EVar "c")) (EBinOp "==" (EVar "c") (ELit (LChar "_")))) (EApp (EApp (EVar "all") (EVar "isIdentChar")) (EVar "rest"))))))
(DData Private "Part" () ((variant "Heading" (ConPos (TyCon "String"))) (variant "Code" (ConPos (TyCon "String"))) (variant "Prose" (ConPos (TyCon "String")))) ())
(DTypeSig false "pageParts" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Part"))))
(DFunDef false "pageParts" ((PVar "page")) (ELetGroup ((lgb "outside" (clause ((PList)) (EListLit)) (clause ((PCons (PVar "l") (PVar "rest"))) (EMatch (EApp (EApp (EVar "stripPrefix") (ELit (LString "```"))) (EVar "l")) (arm (PCon "Some" (PLit (LString ""))) () (EApp (EApp (EVar "inside") (EVar "Code")) (EVar "rest"))) (arm (PCon "Some" PWild) () (EApp (EVar "skipped") (EVar "rest"))) (arm (PCon "None") () (EMatch (EApp (EVar "headingSpan") (EVar "l")) (arm (PCon "Some" (PVar "span")) () (EBinOp "::" (EApp (EVar "Heading") (EVar "span")) (EApp (EVar "outside") (EVar "rest")))) (arm (PCon "None") ((GBool (EBinOp "||" (EApp (EApp (EVar "startsWith") (ELit (LString "#"))) (EVar "l")) (EApp (EApp (EVar "startsWith") (ELit (LString "Implemented by: "))) (EVar "l"))))) (EApp (EVar "outside") (EVar "rest"))) (arm (PCon "None") () (EBinOp "::" (EApp (EVar "Prose") (EVar "l")) (EApp (EVar "outside") (EVar "rest"))))))))) (lgb "inside" (clause (PWild (PList)) (EListLit)) (clause ((PVar "part") (PCons (PVar "l") (PVar "rest"))) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "```"))) (EVar "l")) (EApp (EVar "outside") (EVar "rest")) (EIf (EVar "otherwise") (EBinOp "::" (EApp (EVar "part") (EVar "l")) (EApp (EApp (EVar "inside") (EVar "part")) (EVar "rest"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))) (lgb "skipped" (clause ((PList)) (EListLit)) (clause ((PCons (PVar "l") (PVar "rest"))) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "```"))) (EVar "l")) (EApp (EVar "outside") (EVar "rest")) (EIf (EVar "otherwise") (EApp (EVar "skipped") (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "outside") (EApp (EVar "lines") (EVar "page")))))
(DTypeSig false "headingSpan" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "headingSpan" ((PVar "l")) (EMatch (EApp (EVar "words") (EVar "l")) (arm (PCons (PVar "hashes") (PCons (PVar "first") PWild)) ((GBool (EBinOp "&&" (EApp (EApp (EVar "startsWith") (ELit (LString "##"))) (EVar "hashes")) (EApp (EApp (EVar "startsWith") (ELit (LString "`"))) (EVar "first"))))) (EApp (EApp (EVar "get") (ELit (LInt 1))) (EApp (EApp (EVar "split") (ELit (LString "`"))) (EVar "l")))) (arm PWild () (EVar "None"))))
(DTypeSig false "spansOf" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "spansOf" ((PVar "l")) (ELetGroup ((lgb "outside" (clause ((PCons PWild (PCons (PVar "span") (PAs "rest" (PCons PWild PWild))))) (EIf (EBinOp "==" (EVar "span") (ELit (LString ""))) (EApp (EVar "outside") (EVar "rest")) (EBinOp "::" (EVar "span") (EApp (EVar "outside") (EVar "rest"))))) (clause (PWild) (EListLit)))) (EApp (EVar "outside") (EApp (EApp (EVar "split") (ELit (LString "`"))) (EVar "l")))))
(DTypeSig false "firstWord" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "firstWord" ((PVar "s")) (EApp (EApp (EApp (EVar "option") (ELit (LString ""))) (EVar "identity")) (EApp (EApp (EVar "get") (ELit (LInt 0))) (EApp (EVar "words") (EVar "s")))))
(DTypeSig false "shownBy" (TyFun (TyCon "Part") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "shownBy" ((PCon "Heading" (PVar "span"))) (EListLit (EApp (EVar "firstWord") (EVar "span"))))
(DFunDef false "shownBy" ((PCon "Code" (PVar "l"))) (EApp (EVar "namesIn") (EVar "l")))
(DFunDef false "shownBy" ((PCon "Prose" PWild)) (EListLit))
(DTypeSig false "declaredOn" (TyFun (TyApp (TyCon "List") (TyCon "Part")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "declaredOn" ((PVar "parts")) (ELetGroup ((lgb "declared" (clause ((PCon "Heading" (PVar "span"))) (EListLit (EApp (EVar "firstWord") (EVar "span")))) (clause ((PCon "Code" (PVar "l"))) (EBinOp "++" (EApp (EApp (EVar "filter") (EVar "startsUpper")) (EApp (EVar "namesIn") (EVar "l"))) (EApp (EVar "methodOf") (EVar "l")))) (clause ((PCon "Prose" PWild)) (EListLit)))) (EApp (EApp (EVar "flatMap") (EVar "declared")) (EVar "parts"))))
(DTypeSig false "startsUpper" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "startsUpper" ((PVar "s")) (EBinOp "&&" (EBinOp ">=" (EApp (EApp (EVar "take") (ELit (LInt 1))) (EVar "s")) (ELit (LString "A"))) (EBinOp "<=" (EApp (EApp (EVar "take") (ELit (LInt 1))) (EVar "s")) (ELit (LString "Z")))))
(DTypeSig false "methodOf" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "methodOf" ((PVar "l")) (EMatch (EApp (EApp (EVar "stripPrefix") (ELit (LString "  "))) (EVar "l")) (arm (PCon "Some" (PVar "rest")) () (EMatch (EApp (EVar "namesIn") (EVar "rest")) (arm (PCons (PVar "name") PWild) ((GBool (EApp (EApp (EVar "startsWith") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " : ")))) (EVar "rest")))) (EListLit (EVar "name"))) (arm PWild () (EListLit)))) (arm (PCon "None") () (EListLit))))
(DTypeSig false "namesIn" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "namesIn" ((PVar "l")) (EApp (EVar "words") (EApp (EVar "fromChars") (EApp (EApp (EVar "map") (ELam ((PVar "c")) (EIf (EApp (EVar "isIdentChar") (EVar "c")) (EVar "c") (ELit (LChar " "))))) (EApp (EVar "toList") (EApp (EVar "stringToChars") (EVar "l")))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("char") ((mem "isAlphaAscii" false) (mem "isLowerAscii" false))))
(DUse false (UseGroup ("support" "char") ((mem "isIdentChar" false))))
(DUse false (UseAlias ("set") "S"))
(DUse false (UseGroup ("set") ((mem "Set" false))))
(DUse false (UseGroup ("list") ((mem "get" false))))
(DUse false (UseGroup ("string") ((mem "fromChars" false) (mem "lines" false) (mem "split" false) (mem "startsWith" false) (mem "stripPrefix" false) (mem "take" false) (mem "words" false))))
(DData Public "NameFault" () ((variant "NameFault" (ConNamed (field "written" (TyCon "String")) (field "entry" (TyCon "String")) (field "qualifier" (TyApp (TyCon "Option") (TyCon "String")))))) ())
(DImpl true "Eq" ((TyCon "NameFault")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "NameFault" ((rf "written" (PVar "$der$a0")) (rf "entry" (PVar "$der$a1")) (rf "qualifier" (PVar "$der$a2"))) false) (PRec "NameFault" ((rf "written" (PVar "$der$b0")) (rf "entry" (PVar "$der$b1")) (rf "qualifier" (PVar "$der$b2"))) false)) () (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))))))))
(DImpl true "Debug" ((TyCon "NameFault")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "NameFault" ((rf "written" (PVar "$der$a0")) (rf "entry" (PVar "$der$a1")) (rf "qualifier" (PVar "$der$a2"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "NameFault {")) (ELit (LString " written = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", entry = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", qualifier = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString " }"))))))))
(DTypeSig true "faultText" (TyFun (TyCon "NameFault") (TyCon "String")))
(DFunDef false "faultText" ((PVar "fault")) (EMatch (EFieldAccess (EVar "fault") "qualifier") (arm (PCon "None") () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EFieldAccess (EVar "fault") "written"))) (ELit (LString "` under `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "fault") "entry"))) (ELit (LString "` names nothing visible on the page")))) (arm (PCon "Some" (PVar "q")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EFieldAccess (EVar "fault") "written"))) (ELit (LString "` under `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "fault") "entry"))) (ELit (LString "` qualifies with `"))) (EApp (EVar "$core.display") (EVar "q"))) (ELit (LString "`, which is neither a stdlib module nor visible on the page"))))))
(DTypeSig true "namesEverywhere" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Set") (TyCon "String")))))
(DFunDef false "namesEverywhere" ((PVar "modules") (PVar "prelude")) (EApp (EVar "S.fromList") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EVar "languageWords") (EVar "modules")) (EApp (EApp (EDictApp "flatMap") (EVar "directoryOf")) (EVar "modules"))) (EApp (EApp (EDictApp "flatMap") (EBinOp "<<" (EVar "declaredOn") (EVar "pageParts"))) (EVar "prelude")))))
(DTypeSig false "languageWords" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "languageWords" () (EListLit (ELit (LString "match")) (ELit (LString "if")) (ELit (LString "then")) (ELit (LString "else")) (ELit (LString "let")) (ELit (LString "in")) (ELit (LString "data")) (ELit (LString "type")) (ELit (LString "impl")) (ELit (LString "interface")) (ELit (LString "import")) (ELit (LString "export")) (ELit (LString "public")) (ELit (LString "deriving")) (ELit (LString "where")) (ELit (LString "do")) (ELit (LString "defer")) (ELit (LString "extern")) (ELit (LString "prop")) (ELit (LString "test")) (ELit (LString "newtype")) (ELit (LString "True")) (ELit (LString "False")) (ELit (LString "not")) (ELit (LString "otherwise")) (ELit (LString "main")) (ELit (LString "Int")) (ELit (LString "Float")) (ELit (LString "String")) (ELit (LString "Bool")) (ELit (LString "Char")) (ELit (LString "Unit")) (ELit (LString "List")) (ELit (LString "Array")) (ELit (LString "Ref")) (ELit (LString "Option")) (ELit (LString "Result")) (ELit (LString "Effect")) (ELit (LString "Type"))))
(DTypeSig false "directoryOf" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "directoryOf" ((PVar "moduleId")) (EMatch (EApp (EApp (EVar "split") (ELit (LString "."))) (EVar "moduleId")) (arm (PList (PVar "dir") PWild) () (EListLit (EVar "dir"))) (arm PWild () (EListLit))))
(DTypeSig true "pageFaults" (TyFun (TyApp (TyCon "Set") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "NameFault"))))))
(DFunDef false "pageFaults" ((PVar "everywhere") (PVar "excused") (PVar "page")) (ELetGroup ((lgb "go" (clause (PWild PWild PWild (PList)) (EListLit)) (clause ((PVar "known") (PVar "quoted") PWild (PCons (PCon "Heading" (PVar "span")) (PVar "rest"))) (EApp (EApp (EApp (EApp (EVar "go") (EVar "known")) (EVar "quoted")) (EVar "span")) (EVar "rest"))) (clause ((PVar "known") (PVar "quoted") (PVar "entry") (PCons (PCon "Code" PWild) (PVar "rest"))) (EApp (EApp (EApp (EApp (EVar "go") (EVar "known")) (EVar "quoted")) (EVar "entry")) (EVar "rest"))) (clause ((PVar "known") (PVar "quoted") (PVar "entry") (PCons (PCon "Prose" (PVar "line")) (PVar "rest"))) (EBinOp "++" (EApp (EApp (EMethodRef "filterMap") (EApp (EApp (EApp (EVar "faultOf") (EVar "known")) (EVar "quoted")) (EVar "entry"))) (EApp (EVar "spansOf") (EVar "line"))) (EApp (EApp (EApp (EApp (EVar "go") (EVar "known")) (EVar "quoted")) (EVar "entry")) (EVar "rest")))))) (EBlock (DoLet false false (PVar "parts") (EApp (EVar "pageParts") (EVar "page"))) (DoLet false false (PVar "shown") (EApp (EVar "S.fromList") (EBinOp "++" (EVar "excused") (EApp (EApp (EDictApp "flatMap") (EVar "shownBy")) (EVar "parts"))))) (DoLet false true (PVar "known") (ELam ((PVar "name")) (EBinOp "||" (EApp (EApp (EVar "S.has") (EVar "name")) (EVar "shown")) (EApp (EApp (EVar "S.has") (EVar "name")) (EVar "everywhere"))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "go") (EVar "known")) (EApp (EVar "S.fromList") (EVar "excused"))) (ELit (LString "(module)"))) (EVar "parts"))))))
(DTypeSig false "faultOf" (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyApp (TyCon "Set") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "NameFault")))))))
(DFunDef false "faultOf" ((PVar "known") (PVar "quoted") (PVar "entry") (PVar "written")) (EIf (EApp (EApp (EVar "S.has") (EVar "written")) (EVar "quoted")) (EVar "None") (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "split") (ELit (LString "."))) (EVar "written")) (arm (PList (PVar "name")) ((GBool (EBinOp "&&" (EApp (EVar "isName") (EVar "name")) (EApp (EApp (EDictApp "any") (EVar "isLowerAscii")) (EApp (EMethodRef "toList") (EApp (EVar "stringToChars") (EVar "name"))))))) (EIf (EApp (EVar "known") (EVar "name")) (EVar "None") (EApp (EVar "Some") (ERecordCreate "NameFault" ((fa "written" (EVar "written")) (fa "entry" (EVar "entry")) (fa "qualifier" (EVar "None"))))))) (arm (PCons (PVar "q") (PCons PWild PWild)) ((GBool (EApp (EApp (EDictApp "all") (EVar "isName")) (EApp (EApp (EVar "split") (ELit (LString "."))) (EVar "written"))))) (EIf (EApp (EVar "known") (EVar "q")) (EVar "None") (EApp (EVar "Some") (ERecordCreate "NameFault" ((fa "written" (EVar "written")) (fa "entry" (EVar "entry")) (fa "qualifier" (EApp (EVar "Some") (EVar "q")))))))) (arm PWild () (EVar "None"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "isName" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isName" ((PVar "s")) (EMatch (EApp (EMethodRef "toList") (EApp (EVar "stringToChars") (EVar "s"))) (arm (PList) () (EVar "False")) (arm (PCons (PVar "c") (PVar "rest")) () (EBinOp "&&" (EBinOp "||" (EApp (EVar "isAlphaAscii") (EVar "c")) (EBinOp "==" (EVar "c") (ELit (LChar "_")))) (EApp (EApp (EDictApp "all") (EVar "isIdentChar")) (EVar "rest"))))))
(DData Private "Part" () ((variant "Heading" (ConPos (TyCon "String"))) (variant "Code" (ConPos (TyCon "String"))) (variant "Prose" (ConPos (TyCon "String")))) ())
(DTypeSig false "pageParts" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Part"))))
(DFunDef false "pageParts" ((PVar "page")) (ELetGroup ((lgb "outside" (clause ((PList)) (EListLit)) (clause ((PCons (PVar "l") (PVar "rest"))) (EMatch (EApp (EApp (EVar "stripPrefix") (ELit (LString "```"))) (EVar "l")) (arm (PCon "Some" (PLit (LString ""))) () (EApp (EApp (EVar "inside") (EVar "Code")) (EVar "rest"))) (arm (PCon "Some" PWild) () (EApp (EVar "skipped") (EVar "rest"))) (arm (PCon "None") () (EMatch (EApp (EVar "headingSpan") (EVar "l")) (arm (PCon "Some" (PVar "span")) () (EBinOp "::" (EApp (EVar "Heading") (EVar "span")) (EApp (EVar "outside") (EVar "rest")))) (arm (PCon "None") ((GBool (EBinOp "||" (EApp (EApp (EVar "startsWith") (ELit (LString "#"))) (EVar "l")) (EApp (EApp (EVar "startsWith") (ELit (LString "Implemented by: "))) (EVar "l"))))) (EApp (EVar "outside") (EVar "rest"))) (arm (PCon "None") () (EBinOp "::" (EApp (EVar "Prose") (EVar "l")) (EApp (EVar "outside") (EVar "rest"))))))))) (lgb "inside" (clause (PWild (PList)) (EListLit)) (clause ((PVar "part") (PCons (PVar "l") (PVar "rest"))) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "```"))) (EVar "l")) (EApp (EVar "outside") (EVar "rest")) (EIf (EVar "otherwise") (EBinOp "::" (EApp (EVar "part") (EVar "l")) (EApp (EApp (EVar "inside") (EVar "part")) (EVar "rest"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))) (lgb "skipped" (clause ((PList)) (EListLit)) (clause ((PCons (PVar "l") (PVar "rest"))) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "```"))) (EVar "l")) (EApp (EVar "outside") (EVar "rest")) (EIf (EVar "otherwise") (EApp (EVar "skipped") (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "outside") (EApp (EVar "lines") (EVar "page")))))
(DTypeSig false "headingSpan" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "headingSpan" ((PVar "l")) (EMatch (EApp (EVar "words") (EVar "l")) (arm (PCons (PVar "hashes") (PCons (PVar "first") PWild)) ((GBool (EBinOp "&&" (EApp (EApp (EVar "startsWith") (ELit (LString "##"))) (EVar "hashes")) (EApp (EApp (EVar "startsWith") (ELit (LString "`"))) (EVar "first"))))) (EApp (EApp (EVar "get") (ELit (LInt 1))) (EApp (EApp (EVar "split") (ELit (LString "`"))) (EVar "l")))) (arm PWild () (EVar "None"))))
(DTypeSig false "spansOf" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "spansOf" ((PVar "l")) (ELetGroup ((lgb "outside" (clause ((PCons PWild (PCons (PVar "span") (PAs "rest" (PCons PWild PWild))))) (EIf (EBinOp "==" (EVar "span") (ELit (LString ""))) (EApp (EVar "outside") (EVar "rest")) (EBinOp "::" (EVar "span") (EApp (EVar "outside") (EVar "rest"))))) (clause (PWild) (EListLit)))) (EApp (EVar "outside") (EApp (EApp (EVar "split") (ELit (LString "`"))) (EVar "l")))))
(DTypeSig false "firstWord" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "firstWord" ((PVar "s")) (EApp (EApp (EApp (EVar "option") (ELit (LString ""))) (EVar "identity")) (EApp (EApp (EVar "get") (ELit (LInt 0))) (EApp (EVar "words") (EVar "s")))))
(DTypeSig false "shownBy" (TyFun (TyCon "Part") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "shownBy" ((PCon "Heading" (PVar "span"))) (EListLit (EApp (EVar "firstWord") (EVar "span"))))
(DFunDef false "shownBy" ((PCon "Code" (PVar "l"))) (EApp (EVar "namesIn") (EVar "l")))
(DFunDef false "shownBy" ((PCon "Prose" PWild)) (EListLit))
(DTypeSig false "declaredOn" (TyFun (TyApp (TyCon "List") (TyCon "Part")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "declaredOn" ((PVar "parts")) (ELetGroup ((lgb "declared" (clause ((PCon "Heading" (PVar "span"))) (EListLit (EApp (EVar "firstWord") (EVar "span")))) (clause ((PCon "Code" (PVar "l"))) (EBinOp "++" (EApp (EApp (EMethodRef "filter") (EVar "startsUpper")) (EApp (EVar "namesIn") (EVar "l"))) (EApp (EVar "methodOf") (EVar "l")))) (clause ((PCon "Prose" PWild)) (EListLit)))) (EApp (EApp (EDictApp "flatMap") (EVar "declared")) (EVar "parts"))))
(DTypeSig false "startsUpper" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "startsUpper" ((PVar "s")) (EBinOp "&&" (EBinOp ">=" (EApp (EApp (EVar "take") (ELit (LInt 1))) (EVar "s")) (ELit (LString "A"))) (EBinOp "<=" (EApp (EApp (EVar "take") (ELit (LInt 1))) (EVar "s")) (ELit (LString "Z")))))
(DTypeSig false "methodOf" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "methodOf" ((PVar "l")) (EMatch (EApp (EApp (EVar "stripPrefix") (ELit (LString "  "))) (EVar "l")) (arm (PCon "Some" (PVar "rest")) () (EMatch (EApp (EVar "namesIn") (EVar "rest")) (arm (PCons (PVar "name") PWild) ((GBool (EApp (EApp (EVar "startsWith") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " : ")))) (EVar "rest")))) (EListLit (EVar "name"))) (arm PWild () (EListLit)))) (arm (PCon "None") () (EListLit))))
(DTypeSig false "namesIn" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "namesIn" ((PVar "l")) (EApp (EVar "words") (EApp (EVar "fromChars") (EApp (EApp (EMethodRef "map") (ELam ((PVar "c")) (EIf (EApp (EVar "isIdentChar") (EVar "c")) (EVar "c") (ELit (LChar " "))))) (EApp (EMethodRef "toList") (EApp (EVar "stringToChars") (EVar "l")))))))
