# META
source_lines=243
stages=DESUGAR,MARK
# SOURCE
-- A path's canonical form, and whether a grant's elements admit it.

import list.{drop, last, take}
import support.util.{
  contains, listLen, reverseL, anyList, joinWith, splitOnChar, initList,
  mapOption, startsWith, endsWith, filterList
}

-- The longest path the runtime reads, and `mdk_canon_path` canonicalizes, is
-- one byte short of PATH_MAX.
export
pathMax : Int
pathMax = 4096

-- Components of a path split on `/`, with the empty and `.` ones dropped.
export
pathComponents : String -> List String
pathComponents p = filterList (c => c /= "" && c /= ".") (splitOnChar '/' p)

export
appendComponent : String -> String -> String
appendComponent dir name = if dir == "/" then "/" ++ name else "\{dir}/\{name}"

-- ── Confinement ───────────────────────────────────────────────────────────
-- `mdk_confine` in runtime/medaka_rt.c states the rules and the reason for
-- each; this is the same function for the interpreter, over the same host
-- calls, and the two must stay in step.  Some message when the path is
-- refused, which names [shown].
export
confinePath : String ->
  Bool ->
  List String ->
  String ->
  <FileRead | e> Option String
confinePath shown entry elems path =
  confineForms shown entry elems (map (resolveElement entry) elems) path

-- `confinePath` over elements already resolved.
export
confineForms : String ->
  Bool ->
  List String ->
  List ElementForm ->
  String ->
  <FileRead | e> Option String
confineForms shown entry elems forms path =
  let quoted = map (s => "\"\{s}\"") elems
  let grant = joinWith ", " quoted
  match canonPath entry path
    Some canon if inexactText canon =>
      Some
        "\{shown} resolves through a name that is not UTF-8 or holds U+FFFD, which `--engine eval` cannot compare, so the granted authority [\{grant}] cannot admit it"
    Some canon if anyList (formAdmits entry canon) forms => None
    _ => Some "\{shown} is outside the granted authority [\{grant}]"

-- `canonicalizePath` answers each byte of a name that is not UTF-8 as U+FFFD,
-- so two paths can share one canonical text.  The runtime compares bytes; this
-- function compares text, so a form holding U+FFFD is admitted by no grant.
-- A form without one is exact, and an element whose own form holds one cannot
-- equal or begin it, so the path's form is the only one to test.
inexactText : String -> Bool
inexactText canon = isSome (stringIndexOf "\u{FFFD}" canon)

-- One grant element as the file system reads it, its links followed.  A
-- pattern holds the text an admitted path begins with and, when its stem is
-- empty, its directory, which it also admits.  An exact element holds its
-- canonical form and that form taken as an entry's, which `resolveElement`
-- takes only when asked, and last the place a bound gives it (`formOf`,
-- compiler/eval/confine.mdk).  A part that does not resolve is absent.
public export data ElementForm =
  | AdmitsAll
  | PatternForm (Option String) (Option String)
  | ExactForm (Option String) (Option String) (Option String)

export
resolveElement : Bool -> String -> <FileRead | e> ElementForm
resolveElement entry el =
  if endsWith "*" el then
    let concrete = stringSlice 0 (stringLength el - 1) el
    match reverseL (splitOnChar '/' concrete)
      [""] => AdmitsAll
      stem :: revDir =>
        let dirParts = reverseL revDir
        let d = match dirParts
          [] => "."
          _ =>
            let j = joinWith "/" dirParts
            if j == "" then "/" else j
        match canonPath False d
          Some dir => patternForm dir stem
          None => PatternForm None None
      [] => AdmitsAll
  else
    ExactForm
      (canonPath False el)
      (if entry then canonPath True el else None)
      None

-- The form of a pattern in the canonical directory [dir].
export
patternForm : String -> String -> ElementForm
patternForm dir stem = PatternForm (Some (appendComponent dir stem)) (if stem
  == "" then
  Some dir
else
  None)

-- With `entry`, `canon` was taken as an entry's, and an exact element also
-- admits the entry it names.
export
formAdmits : Bool -> String -> ElementForm -> Bool
formAdmits _ _ AdmitsAll = True
formAdmits _ canon (PatternForm prefix dir) =
  dir == Some canon || begins prefix canon
formAdmits entry canon (ExactForm followed named pointed) =
  followed == Some canon
    || entry && named == Some canon
    || not entry && pointed == Some canon

begins : Option String -> String -> Bool
begins (Some prefix) text = startsWith prefix text
begins None _ = False

-- `/` or `.` followed by the components, joined by `/`.
joinComponents : Bool -> List String -> String
joinComponents absolute cs =
  let base = if absolute then "/" else "."
  match cs
    [] => base
    _ => if absolute then "/" ++ joinWith "/" cs else "./" ++ joinWith "/" cs

-- realpath(3) of an existing path, or None when the path does not exist or
-- realpath fails, which is when `mdk_canon_path` (runtime/medaka_rt.c) finds
-- no canonical form.
resolvePath : String -> <FileRead | e> Option String
resolvePath p = if fileExists p then toOption (canonicalizePath p) else None

-- The path the operating system sees: a C string ends at its first NUL, so the
-- checker must judge that prefix, as `mdk_canon_path` does, and not the whole
-- Medaka string.
cPathText : String -> String
cPathText p = match splitOnChar '\0' p
  first :: _ => first
  [] => p

-- Whether the system takes the last component of [p] as an entry.  After a
-- trailing `/` or `.` it resolves the name before it, links included.
namesEntry : String -> Bool
namesEntry p = match reverseL (splitOnChar '/' p)
  leaf :: _ => leaf /= "" && leaf /= "."
  [] => False

-- The canonical form of a path, or None when it has none.  In entry mode the
-- last component is appended to its directory's canonical form unresolved,
-- when the text ends in a name (`namesEntry`).
export
canonPath : Bool -> String -> <FileRead | e> Option String
canonPath entry whole =
  let p = cPathText whole
  if p == "" || stringByteLength p >= pathMax then
    None
  else
    let absolute = startsWith "/" p
    let cs = pathComponents p
    match reverseL cs
      final :: revInit =>
        if entry && final /= ".." && namesEntry p then
          mapOption
            (d => appendComponent d final)
            (canonPath False (joinComponents absolute (reverseL revInit)))
        else match canonFrom absolute cs (listLen cs)
          Some canon => Some canon
          None => descriptorLink p 40
      [] => canonFrom absolute cs 0

-- The last link on the way from [p] to an open descriptor's file that has no
-- place in the filesystem, in its canonical directory, as `mdk_canon_fd_link`
-- (runtime/medaka_rt.c) gives it and for the reason it states: Linux names a
-- pipe, a socket or an anonymous inode by a link whose target is no path, such
-- as `pipe:[4026]`, which reaches a file though its text names none.  None when [p] does not end at one within [hops] links.
descriptorLink : String -> Int -> <FileRead | e> Option String
descriptorLink _ 0 = None
descriptorLink p hops =
  let parts = splitOnChar '/' p
  let name = optionOr "" (last parts)
  let dir = match joinWith "/" (initList parts)
    "" => if startsWith "/" p then "/" else "."
    d => d
  let inDir =
    if name == "" || name == "." || name == ".." then None else resolvePath dir
  match inDir
    None => None
    Some d =>
      let link = appendComponent d name
      match readLink link
        Err _ => None
        Ok target =>
          let next =
            if startsWith "/" target then target else appendComponent d target
          -- A file removed while one of this process's descriptors holds
          -- it is named by the path it had and ` (deleted)`.  A link of any
          -- other kind whose text is a path is followed.
          let removed =
            startsWith "/" target
              && endsWith " (deleted)" target
              && resolvePath "/proc/self/fd" == Some d
          let written =
            removed
              || isSome (stringIndexOf ":[" target)
              || startsWith "anon_inode:" target
          if written && fileExists link && not (fileExists next) then
            Some link
          else
            descriptorLink next (hops - 1)

-- The realpath of the longest resolving prefix, extended by the rest.
canonFrom : Bool -> List String -> Int -> <FileRead | e> Option String
canonFrom absolute cs k0 = go k0
  where
    go k =
      if k < 0 then
        None
      else match resolvePath (joinComponents absolute (take k cs))
        Some r => extendAbsent r (drop k cs)
        -- a file is there and no name of ours reaches it
        None if fileExists (joinComponents absolute (take k cs)) => None
        None => go (k - 1)

-- The unresolved rest may not climb, and its first component must be absent
-- (lstat fails in the runtime).
extendAbsent : String -> List String -> <FileRead | e> Option String
extendAbsent r [] = Some r
extendAbsent r (first :: rest) =
  if contains ".." (first :: rest) || entryPresent r first then
    None
  else
    Some (fold appendComponent r (first :: rest))

-- Asked of the entry, as the runtime asks: a directory the evaluator may
-- search and not list, which a write grant is under a kernel profile, still
-- answers.
entryPresent : String -> String -> <FileRead | e> Bool
entryPresent dir name = pathEntryExists (appendComponent dir name)
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("list") ((mem "drop" false) (mem "last" false) (mem "take" false))))
(DUse false (UseGroup ("support" "util") ((mem "contains" false) (mem "listLen" false) (mem "reverseL" false) (mem "anyList" false) (mem "joinWith" false) (mem "splitOnChar" false) (mem "initList" false) (mem "mapOption" false) (mem "startsWith" false) (mem "endsWith" false) (mem "filterList" false))))
(DTypeSig true "pathMax" (TyCon "Int"))
(DFunDef false "pathMax" () (ELit (LInt 4096)))
(DTypeSig true "pathComponents" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "pathComponents" ((PVar "p")) (EApp (EApp (EVar "filterList") (ELam ((PVar "c")) (EBinOp "&&" (EBinOp "/=" (EVar "c") (ELit (LString ""))) (EBinOp "/=" (EVar "c") (ELit (LString ".")))))) (EApp (EApp (EVar "splitOnChar") (ELit (LChar "/"))) (EVar "p"))))
(DTypeSig true "appendComponent" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "appendComponent" ((PVar "dir") (PVar "name")) (EIf (EBinOp "==" (EVar "dir") (ELit (LString "/"))) (EBinOp "++" (ELit (LString "/")) (EVar "name")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "")))))
(DTypeSig true "confinePath" (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("FileRead") (Some "e") (TyApp (TyCon "Option") (TyCon "String"))))))))
(DFunDef false "confinePath" ((PVar "shown") (PVar "entry") (PVar "elems") (PVar "path")) (EApp (EApp (EApp (EApp (EApp (EVar "confineForms") (EVar "shown")) (EVar "entry")) (EVar "elems")) (EApp (EApp (EVar "map") (EApp (EVar "resolveElement") (EVar "entry"))) (EVar "elems"))) (EVar "path")))
(DTypeSig true "confineForms" (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "ElementForm")) (TyFun (TyCon "String") (TyEffect ("FileRead") (Some "e") (TyApp (TyCon "Option") (TyCon "String")))))))))
(DFunDef false "confineForms" ((PVar "shown") (PVar "entry") (PVar "elems") (PVar "forms") (PVar "path")) (EBlock (DoLet false false (PVar "quoted") (EApp (EApp (EVar "map") (ELam ((PVar "s")) (EBinOp "++" (EBinOp "++" (ELit (LString "\"")) (EApp (EVar "$core.display") (EVar "s"))) (ELit (LString "\""))))) (EVar "elems"))) (DoLet false false (PVar "grant") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EVar "quoted"))) (DoExpr (EMatch (EApp (EApp (EVar "canonPath") (EVar "entry")) (EVar "path")) (arm (PCon "Some" (PVar "canon")) ((GBool (EApp (EVar "inexactText") (EVar "canon")))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "shown"))) (ELit (LString " resolves through a name that is not UTF-8 or holds U+FFFD, which `--engine eval` cannot compare, so the granted authority ["))) (EApp (EVar "$core.display") (EVar "grant"))) (ELit (LString "] cannot admit it"))))) (arm (PCon "Some" (PVar "canon")) ((GBool (EApp (EApp (EVar "anyList") (EApp (EApp (EVar "formAdmits") (EVar "entry")) (EVar "canon"))) (EVar "forms")))) (EVar "None")) (arm PWild () (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "shown"))) (ELit (LString " is outside the granted authority ["))) (EApp (EVar "$core.display") (EVar "grant"))) (ELit (LString "]")))))))))
(DTypeSig false "inexactText" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "inexactText" ((PVar "canon")) (EApp (EVar "isSome") (EApp (EApp (EVar "stringIndexOf") (ELit (LString "�"))) (EVar "canon"))))
(DData Public "ElementForm" () ((variant "AdmitsAll" (ConPos)) (variant "PatternForm" (ConPos (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String")))) (variant "ExactForm" (ConPos (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String"))))) ())
(DTypeSig true "resolveElement" (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyEffect ("FileRead") (Some "e") (TyCon "ElementForm")))))
(DFunDef false "resolveElement" ((PVar "entry") (PVar "el")) (EIf (EApp (EApp (EVar "endsWith") (ELit (LString "*"))) (EVar "el")) (EBlock (DoLet false false (PVar "concrete") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EBinOp "-" (EApp (EVar "stringLength") (EVar "el")) (ELit (LInt 1)))) (EVar "el"))) (DoExpr (EMatch (EApp (EVar "reverseL") (EApp (EApp (EVar "splitOnChar") (ELit (LChar "/"))) (EVar "concrete"))) (arm (PList (PLit (LString ""))) () (EVar "AdmitsAll")) (arm (PCons (PVar "stem") (PVar "revDir")) () (EBlock (DoLet false false (PVar "dirParts") (EApp (EVar "reverseL") (EVar "revDir"))) (DoLet false false (PVar "d") (EMatch (EVar "dirParts") (arm (PList) () (ELit (LString "."))) (arm PWild () (EBlock (DoLet false false (PVar "j") (EApp (EApp (EVar "joinWith") (ELit (LString "/"))) (EVar "dirParts"))) (DoExpr (EIf (EBinOp "==" (EVar "j") (ELit (LString ""))) (ELit (LString "/")) (EVar "j"))))))) (DoExpr (EMatch (EApp (EApp (EVar "canonPath") (EVar "False")) (EVar "d")) (arm (PCon "Some" (PVar "dir")) () (EApp (EApp (EVar "patternForm") (EVar "dir")) (EVar "stem"))) (arm (PCon "None") () (EApp (EApp (EVar "PatternForm") (EVar "None")) (EVar "None"))))))) (arm (PList) () (EVar "AdmitsAll"))))) (EApp (EApp (EApp (EVar "ExactForm") (EApp (EApp (EVar "canonPath") (EVar "False")) (EVar "el"))) (EIf (EVar "entry") (EApp (EApp (EVar "canonPath") (EVar "True")) (EVar "el")) (EVar "None"))) (EVar "None"))))
(DTypeSig true "patternForm" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "ElementForm"))))
(DFunDef false "patternForm" ((PVar "dir") (PVar "stem")) (EApp (EApp (EVar "PatternForm") (EApp (EVar "Some") (EApp (EApp (EVar "appendComponent") (EVar "dir")) (EVar "stem")))) (EIf (EBinOp "==" (EVar "stem") (ELit (LString ""))) (EApp (EVar "Some") (EVar "dir")) (EVar "None"))))
(DTypeSig true "formAdmits" (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyCon "ElementForm") (TyCon "Bool")))))
(DFunDef false "formAdmits" (PWild PWild (PCon "AdmitsAll")) (EVar "True"))
(DFunDef false "formAdmits" (PWild (PVar "canon") (PCon "PatternForm" (PVar "prefix") (PVar "dir"))) (EBinOp "||" (EBinOp "==" (EVar "dir") (EApp (EVar "Some") (EVar "canon"))) (EApp (EApp (EVar "begins") (EVar "prefix")) (EVar "canon"))))
(DFunDef false "formAdmits" ((PVar "entry") (PVar "canon") (PCon "ExactForm" (PVar "followed") (PVar "named") (PVar "pointed"))) (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "followed") (EApp (EVar "Some") (EVar "canon"))) (EBinOp "&&" (EVar "entry") (EBinOp "==" (EVar "named") (EApp (EVar "Some") (EVar "canon"))))) (EBinOp "&&" (EApp (EVar "not") (EVar "entry")) (EBinOp "==" (EVar "pointed") (EApp (EVar "Some") (EVar "canon"))))))
(DTypeSig false "begins" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "begins" ((PCon "Some" (PVar "prefix")) (PVar "text")) (EApp (EApp (EVar "startsWith") (EVar "prefix")) (EVar "text")))
(DFunDef false "begins" ((PCon "None") PWild) (EVar "False"))
(DTypeSig false "joinComponents" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))))
(DFunDef false "joinComponents" ((PVar "absolute") (PVar "cs")) (EBlock (DoLet false false (PVar "base") (EIf (EVar "absolute") (ELit (LString "/")) (ELit (LString ".")))) (DoExpr (EMatch (EVar "cs") (arm (PList) () (EVar "base")) (arm PWild () (EIf (EVar "absolute") (EBinOp "++" (ELit (LString "/")) (EApp (EApp (EVar "joinWith") (ELit (LString "/"))) (EVar "cs"))) (EBinOp "++" (ELit (LString "./")) (EApp (EApp (EVar "joinWith") (ELit (LString "/"))) (EVar "cs")))))))))
(DTypeSig false "resolvePath" (TyFun (TyCon "String") (TyEffect ("FileRead") (Some "e") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "resolvePath" ((PVar "p")) (EIf (EApp (EVar "fileExists") (EVar "p")) (EApp (EVar "toOption") (EApp (EVar "canonicalizePath") (EVar "p"))) (EVar "None")))
(DTypeSig false "cPathText" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "cPathText" ((PVar "p")) (EMatch (EApp (EApp (EVar "splitOnChar") (ELit (LChar "\0"))) (EVar "p")) (arm (PCons (PVar "first") PWild) () (EVar "first")) (arm (PList) () (EVar "p"))))
(DTypeSig false "namesEntry" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "namesEntry" ((PVar "p")) (EMatch (EApp (EVar "reverseL") (EApp (EApp (EVar "splitOnChar") (ELit (LChar "/"))) (EVar "p"))) (arm (PCons (PVar "leaf") PWild) () (EBinOp "&&" (EBinOp "/=" (EVar "leaf") (ELit (LString ""))) (EBinOp "/=" (EVar "leaf") (ELit (LString "."))))) (arm (PList) () (EVar "False"))))
(DTypeSig true "canonPath" (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyEffect ("FileRead") (Some "e") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "canonPath" ((PVar "entry") (PVar "whole")) (EBlock (DoLet false false (PVar "p") (EApp (EVar "cPathText") (EVar "whole"))) (DoExpr (EIf (EBinOp "||" (EBinOp "==" (EVar "p") (ELit (LString ""))) (EBinOp ">=" (EApp (EVar "stringByteLength") (EVar "p")) (EVar "pathMax"))) (EVar "None") (EBlock (DoLet false false (PVar "absolute") (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "p"))) (DoLet false false (PVar "cs") (EApp (EVar "pathComponents") (EVar "p"))) (DoExpr (EMatch (EApp (EVar "reverseL") (EVar "cs")) (arm (PCons (PVar "final") (PVar "revInit")) () (EIf (EBinOp "&&" (EBinOp "&&" (EVar "entry") (EBinOp "/=" (EVar "final") (ELit (LString "..")))) (EApp (EVar "namesEntry") (EVar "p"))) (EApp (EApp (EVar "mapOption") (ELam ((PVar "d")) (EApp (EApp (EVar "appendComponent") (EVar "d")) (EVar "final")))) (EApp (EApp (EVar "canonPath") (EVar "False")) (EApp (EApp (EVar "joinComponents") (EVar "absolute")) (EApp (EVar "reverseL") (EVar "revInit"))))) (EMatch (EApp (EApp (EApp (EVar "canonFrom") (EVar "absolute")) (EVar "cs")) (EApp (EVar "listLen") (EVar "cs"))) (arm (PCon "Some" (PVar "canon")) () (EApp (EVar "Some") (EVar "canon"))) (arm (PCon "None") () (EApp (EApp (EVar "descriptorLink") (EVar "p")) (ELit (LInt 40))))))) (arm (PList) () (EApp (EApp (EApp (EVar "canonFrom") (EVar "absolute")) (EVar "cs")) (ELit (LInt 0)))))))))))
(DTypeSig false "descriptorLink" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyEffect ("FileRead") (Some "e") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "descriptorLink" (PWild (PLit (LInt 0))) (EVar "None"))
(DFunDef false "descriptorLink" ((PVar "p") (PVar "hops")) (EBlock (DoLet false false (PVar "parts") (EApp (EApp (EVar "splitOnChar") (ELit (LChar "/"))) (EVar "p"))) (DoLet false false (PVar "name") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "last") (EVar "parts")))) (DoLet false false (PVar "dir") (EMatch (EApp (EApp (EVar "joinWith") (ELit (LString "/"))) (EApp (EVar "initList") (EVar "parts"))) (arm (PLit (LString "")) () (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "p")) (ELit (LString "/")) (ELit (LString ".")))) (arm (PVar "d") () (EVar "d")))) (DoLet false false (PVar "inDir") (EIf (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "name") (ELit (LString ""))) (EBinOp "==" (EVar "name") (ELit (LString ".")))) (EBinOp "==" (EVar "name") (ELit (LString "..")))) (EVar "None") (EApp (EVar "resolvePath") (EVar "dir")))) (DoExpr (EMatch (EVar "inDir") (arm (PCon "None") () (EVar "None")) (arm (PCon "Some" (PVar "d")) () (EBlock (DoLet false false (PVar "link") (EApp (EApp (EVar "appendComponent") (EVar "d")) (EVar "name"))) (DoExpr (EMatch (EApp (EVar "readLink") (EVar "link")) (arm (PCon "Err" PWild) () (EVar "None")) (arm (PCon "Ok" (PVar "target")) () (EBlock (DoLet false false (PVar "next") (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "target")) (EVar "target") (EApp (EApp (EVar "appendComponent") (EVar "d")) (EVar "target")))) (DoLet false false (PVar "removed") (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "target")) (EApp (EApp (EVar "endsWith") (ELit (LString " (deleted)"))) (EVar "target"))) (EBinOp "==" (EApp (EVar "resolvePath") (ELit (LString "/proc/self/fd"))) (EApp (EVar "Some") (EVar "d"))))) (DoLet false false (PVar "written") (EBinOp "||" (EBinOp "||" (EVar "removed") (EApp (EVar "isSome") (EApp (EApp (EVar "stringIndexOf") (ELit (LString ":["))) (EVar "target")))) (EApp (EApp (EVar "startsWith") (ELit (LString "anon_inode:"))) (EVar "target")))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EVar "written") (EApp (EVar "fileExists") (EVar "link"))) (EApp (EVar "not") (EApp (EVar "fileExists") (EVar "next")))) (EApp (EVar "Some") (EVar "link")) (EApp (EApp (EVar "descriptorLink") (EVar "next")) (EBinOp "-" (EVar "hops") (ELit (LInt 1))))))))))))))))
(DTypeSig false "canonFrom" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Int") (TyEffect ("FileRead") (Some "e") (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "canonFrom" ((PVar "absolute") (PVar "cs") (PVar "k0")) (ELetGroup ((lgb "go" (clause ((PVar "k")) (EIf (EBinOp "<" (EVar "k") (ELit (LInt 0))) (EVar "None") (EMatch (EApp (EVar "resolvePath") (EApp (EApp (EVar "joinComponents") (EVar "absolute")) (EApp (EApp (EVar "take") (EVar "k")) (EVar "cs")))) (arm (PCon "Some" (PVar "r")) () (EApp (EApp (EVar "extendAbsent") (EVar "r")) (EApp (EApp (EVar "drop") (EVar "k")) (EVar "cs")))) (arm (PCon "None") ((GBool (EApp (EVar "fileExists") (EApp (EApp (EVar "joinComponents") (EVar "absolute")) (EApp (EApp (EVar "take") (EVar "k")) (EVar "cs")))))) (EVar "None")) (arm (PCon "None") () (EApp (EVar "go") (EBinOp "-" (EVar "k") (ELit (LInt 1)))))))))) (EApp (EVar "go") (EVar "k0"))))
(DTypeSig false "extendAbsent" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("FileRead") (Some "e") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "extendAbsent" ((PVar "r") (PList)) (EApp (EVar "Some") (EVar "r")))
(DFunDef false "extendAbsent" ((PVar "r") (PCons (PVar "first") (PVar "rest"))) (EIf (EBinOp "||" (EApp (EApp (EVar "contains") (ELit (LString ".."))) (EBinOp "::" (EVar "first") (EVar "rest"))) (EApp (EApp (EVar "entryPresent") (EVar "r")) (EVar "first"))) (EVar "None") (EApp (EVar "Some") (EApp (EApp (EApp (EVar "fold") (EVar "appendComponent")) (EVar "r")) (EBinOp "::" (EVar "first") (EVar "rest"))))))
(DTypeSig false "entryPresent" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("FileRead") (Some "e") (TyCon "Bool")))))
(DFunDef false "entryPresent" ((PVar "dir") (PVar "name")) (EApp (EVar "pathEntryExists") (EApp (EApp (EVar "appendComponent") (EVar "dir")) (EVar "name"))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("list") ((mem "drop" false) (mem "last" false) (mem "take" false))))
(DUse false (UseGroup ("support" "util") ((mem "contains" false) (mem "listLen" false) (mem "reverseL" false) (mem "anyList" false) (mem "joinWith" false) (mem "splitOnChar" false) (mem "initList" false) (mem "mapOption" false) (mem "startsWith" false) (mem "endsWith" false) (mem "filterList" false))))
(DTypeSig true "pathMax" (TyCon "Int"))
(DFunDef false "pathMax" () (ELit (LInt 4096)))
(DTypeSig true "pathComponents" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "pathComponents" ((PVar "p")) (EApp (EApp (EVar "filterList") (ELam ((PVar "c")) (EBinOp "&&" (EBinOp "/=" (EVar "c") (ELit (LString ""))) (EBinOp "/=" (EVar "c") (ELit (LString ".")))))) (EApp (EApp (EVar "splitOnChar") (ELit (LChar "/"))) (EVar "p"))))
(DTypeSig true "appendComponent" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "appendComponent" ((PVar "dir") (PVar "name")) (EIf (EBinOp "==" (EVar "dir") (ELit (LString "/"))) (EBinOp "++" (ELit (LString "/")) (EVar "name")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "")))))
(DTypeSig true "confinePath" (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("FileRead") (Some "e") (TyApp (TyCon "Option") (TyCon "String"))))))))
(DFunDef false "confinePath" ((PVar "shown") (PVar "entry") (PVar "elems") (PVar "path")) (EApp (EApp (EApp (EApp (EApp (EVar "confineForms") (EVar "shown")) (EVar "entry")) (EVar "elems")) (EApp (EApp (EMethodRef "map") (EApp (EVar "resolveElement") (EVar "entry"))) (EVar "elems"))) (EVar "path")))
(DTypeSig true "confineForms" (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "ElementForm")) (TyFun (TyCon "String") (TyEffect ("FileRead") (Some "e") (TyApp (TyCon "Option") (TyCon "String")))))))))
(DFunDef false "confineForms" ((PVar "shown") (PVar "entry") (PVar "elems") (PVar "forms") (PVar "path")) (EBlock (DoLet false false (PVar "quoted") (EApp (EApp (EMethodRef "map") (ELam ((PVar "s")) (EBinOp "++" (EBinOp "++" (ELit (LString "\"")) (EApp (EVar "$core.display") (EVar "s"))) (ELit (LString "\""))))) (EVar "elems"))) (DoLet false false (PVar "grant") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EVar "quoted"))) (DoExpr (EMatch (EApp (EApp (EVar "canonPath") (EVar "entry")) (EVar "path")) (arm (PCon "Some" (PVar "canon")) ((GBool (EApp (EVar "inexactText") (EVar "canon")))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "shown"))) (ELit (LString " resolves through a name that is not UTF-8 or holds U+FFFD, which `--engine eval` cannot compare, so the granted authority ["))) (EApp (EVar "$core.display") (EVar "grant"))) (ELit (LString "] cannot admit it"))))) (arm (PCon "Some" (PVar "canon")) ((GBool (EApp (EApp (EVar "anyList") (EApp (EApp (EVar "formAdmits") (EVar "entry")) (EVar "canon"))) (EVar "forms")))) (EVar "None")) (arm PWild () (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "shown"))) (ELit (LString " is outside the granted authority ["))) (EApp (EVar "$core.display") (EVar "grant"))) (ELit (LString "]")))))))))
(DTypeSig false "inexactText" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "inexactText" ((PVar "canon")) (EApp (EVar "isSome") (EApp (EApp (EVar "stringIndexOf") (ELit (LString "�"))) (EVar "canon"))))
(DData Public "ElementForm" () ((variant "AdmitsAll" (ConPos)) (variant "PatternForm" (ConPos (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String")))) (variant "ExactForm" (ConPos (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String"))))) ())
(DTypeSig true "resolveElement" (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyEffect ("FileRead") (Some "e") (TyCon "ElementForm")))))
(DFunDef false "resolveElement" ((PVar "entry") (PVar "el")) (EIf (EApp (EApp (EVar "endsWith") (ELit (LString "*"))) (EVar "el")) (EBlock (DoLet false false (PVar "concrete") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EBinOp "-" (EApp (EVar "stringLength") (EVar "el")) (ELit (LInt 1)))) (EVar "el"))) (DoExpr (EMatch (EApp (EVar "reverseL") (EApp (EApp (EVar "splitOnChar") (ELit (LChar "/"))) (EVar "concrete"))) (arm (PList (PLit (LString ""))) () (EVar "AdmitsAll")) (arm (PCons (PVar "stem") (PVar "revDir")) () (EBlock (DoLet false false (PVar "dirParts") (EApp (EVar "reverseL") (EVar "revDir"))) (DoLet false false (PVar "d") (EMatch (EVar "dirParts") (arm (PList) () (ELit (LString "."))) (arm PWild () (EBlock (DoLet false false (PVar "j") (EApp (EApp (EVar "joinWith") (ELit (LString "/"))) (EVar "dirParts"))) (DoExpr (EIf (EBinOp "==" (EVar "j") (ELit (LString ""))) (ELit (LString "/")) (EVar "j"))))))) (DoExpr (EMatch (EApp (EApp (EVar "canonPath") (EVar "False")) (EVar "d")) (arm (PCon "Some" (PVar "dir")) () (EApp (EApp (EVar "patternForm") (EVar "dir")) (EVar "stem"))) (arm (PCon "None") () (EApp (EApp (EVar "PatternForm") (EVar "None")) (EVar "None"))))))) (arm (PList) () (EVar "AdmitsAll"))))) (EApp (EApp (EApp (EVar "ExactForm") (EApp (EApp (EVar "canonPath") (EVar "False")) (EVar "el"))) (EIf (EVar "entry") (EApp (EApp (EVar "canonPath") (EVar "True")) (EVar "el")) (EVar "None"))) (EVar "None"))))
(DTypeSig true "patternForm" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "ElementForm"))))
(DFunDef false "patternForm" ((PVar "dir") (PVar "stem")) (EApp (EApp (EVar "PatternForm") (EApp (EVar "Some") (EApp (EApp (EVar "appendComponent") (EVar "dir")) (EVar "stem")))) (EIf (EBinOp "==" (EVar "stem") (ELit (LString ""))) (EApp (EVar "Some") (EVar "dir")) (EVar "None"))))
(DTypeSig true "formAdmits" (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyCon "ElementForm") (TyCon "Bool")))))
(DFunDef false "formAdmits" (PWild PWild (PCon "AdmitsAll")) (EVar "True"))
(DFunDef false "formAdmits" (PWild (PVar "canon") (PCon "PatternForm" (PVar "prefix") (PVar "dir"))) (EBinOp "||" (EBinOp "==" (EVar "dir") (EApp (EVar "Some") (EVar "canon"))) (EApp (EApp (EVar "begins") (EVar "prefix")) (EVar "canon"))))
(DFunDef false "formAdmits" ((PVar "entry") (PVar "canon") (PCon "ExactForm" (PVar "followed") (PVar "named") (PVar "pointed"))) (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "followed") (EApp (EVar "Some") (EVar "canon"))) (EBinOp "&&" (EVar "entry") (EBinOp "==" (EVar "named") (EApp (EVar "Some") (EVar "canon"))))) (EBinOp "&&" (EApp (EVar "not") (EVar "entry")) (EBinOp "==" (EVar "pointed") (EApp (EVar "Some") (EVar "canon"))))))
(DTypeSig false "begins" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "begins" ((PCon "Some" (PVar "prefix")) (PVar "text")) (EApp (EApp (EVar "startsWith") (EVar "prefix")) (EVar "text")))
(DFunDef false "begins" ((PCon "None") PWild) (EVar "False"))
(DTypeSig false "joinComponents" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))))
(DFunDef false "joinComponents" ((PVar "absolute") (PVar "cs")) (EBlock (DoLet false false (PVar "base") (EIf (EVar "absolute") (ELit (LString "/")) (ELit (LString ".")))) (DoExpr (EMatch (EVar "cs") (arm (PList) () (EVar "base")) (arm PWild () (EIf (EVar "absolute") (EBinOp "++" (ELit (LString "/")) (EApp (EApp (EVar "joinWith") (ELit (LString "/"))) (EVar "cs"))) (EBinOp "++" (ELit (LString "./")) (EApp (EApp (EVar "joinWith") (ELit (LString "/"))) (EVar "cs")))))))))
(DTypeSig false "resolvePath" (TyFun (TyCon "String") (TyEffect ("FileRead") (Some "e") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "resolvePath" ((PVar "p")) (EIf (EApp (EVar "fileExists") (EVar "p")) (EApp (EVar "toOption") (EApp (EVar "canonicalizePath") (EVar "p"))) (EVar "None")))
(DTypeSig false "cPathText" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "cPathText" ((PVar "p")) (EMatch (EApp (EApp (EVar "splitOnChar") (ELit (LChar "\0"))) (EVar "p")) (arm (PCons (PVar "first") PWild) () (EVar "first")) (arm (PList) () (EVar "p"))))
(DTypeSig false "namesEntry" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "namesEntry" ((PVar "p")) (EMatch (EApp (EVar "reverseL") (EApp (EApp (EVar "splitOnChar") (ELit (LChar "/"))) (EVar "p"))) (arm (PCons (PVar "leaf") PWild) () (EBinOp "&&" (EBinOp "/=" (EVar "leaf") (ELit (LString ""))) (EBinOp "/=" (EVar "leaf") (ELit (LString "."))))) (arm (PList) () (EVar "False"))))
(DTypeSig true "canonPath" (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyEffect ("FileRead") (Some "e") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "canonPath" ((PVar "entry") (PVar "whole")) (EBlock (DoLet false false (PVar "p") (EApp (EVar "cPathText") (EVar "whole"))) (DoExpr (EIf (EBinOp "||" (EBinOp "==" (EVar "p") (ELit (LString ""))) (EBinOp ">=" (EApp (EVar "stringByteLength") (EVar "p")) (EVar "pathMax"))) (EVar "None") (EBlock (DoLet false false (PVar "absolute") (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "p"))) (DoLet false false (PVar "cs") (EApp (EVar "pathComponents") (EVar "p"))) (DoExpr (EMatch (EApp (EVar "reverseL") (EVar "cs")) (arm (PCons (PVar "final") (PVar "revInit")) () (EIf (EBinOp "&&" (EBinOp "&&" (EVar "entry") (EBinOp "/=" (EVar "final") (ELit (LString "..")))) (EApp (EVar "namesEntry") (EVar "p"))) (EApp (EApp (EVar "mapOption") (ELam ((PVar "d")) (EApp (EApp (EVar "appendComponent") (EVar "d")) (EVar "final")))) (EApp (EApp (EVar "canonPath") (EVar "False")) (EApp (EApp (EVar "joinComponents") (EVar "absolute")) (EApp (EVar "reverseL") (EVar "revInit"))))) (EMatch (EApp (EApp (EApp (EVar "canonFrom") (EVar "absolute")) (EVar "cs")) (EApp (EVar "listLen") (EVar "cs"))) (arm (PCon "Some" (PVar "canon")) () (EApp (EVar "Some") (EVar "canon"))) (arm (PCon "None") () (EApp (EApp (EVar "descriptorLink") (EVar "p")) (ELit (LInt 40))))))) (arm (PList) () (EApp (EApp (EApp (EVar "canonFrom") (EVar "absolute")) (EVar "cs")) (ELit (LInt 0)))))))))))
(DTypeSig false "descriptorLink" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyEffect ("FileRead") (Some "e") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "descriptorLink" (PWild (PLit (LInt 0))) (EVar "None"))
(DFunDef false "descriptorLink" ((PVar "p") (PVar "hops")) (EBlock (DoLet false false (PVar "parts") (EApp (EApp (EVar "splitOnChar") (ELit (LChar "/"))) (EVar "p"))) (DoLet false false (PVar "name") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "last") (EVar "parts")))) (DoLet false false (PVar "dir") (EMatch (EApp (EApp (EVar "joinWith") (ELit (LString "/"))) (EApp (EVar "initList") (EVar "parts"))) (arm (PLit (LString "")) () (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "p")) (ELit (LString "/")) (ELit (LString ".")))) (arm (PVar "d") () (EVar "d")))) (DoLet false false (PVar "inDir") (EIf (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "name") (ELit (LString ""))) (EBinOp "==" (EVar "name") (ELit (LString ".")))) (EBinOp "==" (EVar "name") (ELit (LString "..")))) (EVar "None") (EApp (EVar "resolvePath") (EVar "dir")))) (DoExpr (EMatch (EVar "inDir") (arm (PCon "None") () (EVar "None")) (arm (PCon "Some" (PVar "d")) () (EBlock (DoLet false false (PVar "link") (EApp (EApp (EVar "appendComponent") (EVar "d")) (EVar "name"))) (DoExpr (EMatch (EApp (EVar "readLink") (EVar "link")) (arm (PCon "Err" PWild) () (EVar "None")) (arm (PCon "Ok" (PVar "target")) () (EBlock (DoLet false false (PVar "next") (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "target")) (EVar "target") (EApp (EApp (EVar "appendComponent") (EVar "d")) (EVar "target")))) (DoLet false false (PVar "removed") (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "target")) (EApp (EApp (EVar "endsWith") (ELit (LString " (deleted)"))) (EVar "target"))) (EBinOp "==" (EApp (EVar "resolvePath") (ELit (LString "/proc/self/fd"))) (EApp (EVar "Some") (EVar "d"))))) (DoLet false false (PVar "written") (EBinOp "||" (EBinOp "||" (EVar "removed") (EApp (EVar "isSome") (EApp (EApp (EVar "stringIndexOf") (ELit (LString ":["))) (EVar "target")))) (EApp (EApp (EVar "startsWith") (ELit (LString "anon_inode:"))) (EVar "target")))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EVar "written") (EApp (EVar "fileExists") (EVar "link"))) (EApp (EVar "not") (EApp (EVar "fileExists") (EVar "next")))) (EApp (EVar "Some") (EVar "link")) (EApp (EApp (EVar "descriptorLink") (EVar "next")) (EBinOp "-" (EVar "hops") (ELit (LInt 1))))))))))))))))
(DTypeSig false "canonFrom" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Int") (TyEffect ("FileRead") (Some "e") (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "canonFrom" ((PVar "absolute") (PVar "cs") (PVar "k0")) (ELetGroup ((lgb "go" (clause ((PVar "k")) (EIf (EBinOp "<" (EVar "k") (ELit (LInt 0))) (EVar "None") (EMatch (EApp (EVar "resolvePath") (EApp (EApp (EVar "joinComponents") (EVar "absolute")) (EApp (EApp (EVar "take") (EVar "k")) (EVar "cs")))) (arm (PCon "Some" (PVar "r")) () (EApp (EApp (EVar "extendAbsent") (EVar "r")) (EApp (EApp (EVar "drop") (EVar "k")) (EVar "cs")))) (arm (PCon "None") ((GBool (EApp (EVar "fileExists") (EApp (EApp (EVar "joinComponents") (EVar "absolute")) (EApp (EApp (EVar "take") (EVar "k")) (EVar "cs")))))) (EVar "None")) (arm (PCon "None") () (EApp (EVar "go") (EBinOp "-" (EVar "k") (ELit (LInt 1)))))))))) (EApp (EVar "go") (EVar "k0"))))
(DTypeSig false "extendAbsent" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("FileRead") (Some "e") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "extendAbsent" ((PVar "r") (PList)) (EApp (EVar "Some") (EVar "r")))
(DFunDef false "extendAbsent" ((PVar "r") (PCons (PVar "first") (PVar "rest"))) (EIf (EBinOp "||" (EApp (EApp (EVar "contains") (ELit (LString ".."))) (EBinOp "::" (EVar "first") (EVar "rest"))) (EApp (EApp (EVar "entryPresent") (EVar "r")) (EVar "first"))) (EVar "None") (EApp (EVar "Some") (EApp (EApp (EApp (EMethodRef "fold") (EVar "appendComponent")) (EVar "r")) (EBinOp "::" (EVar "first") (EVar "rest"))))))
(DTypeSig false "entryPresent" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("FileRead") (Some "e") (TyCon "Bool")))))
(DFunDef false "entryPresent" ((PVar "dir") (PVar "name")) (EApp (EVar "pathEntryExists") (EApp (EApp (EVar "appendComponent") (EVar "dir")) (EVar "name"))))
