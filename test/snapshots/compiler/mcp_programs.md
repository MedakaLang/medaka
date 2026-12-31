# META
source_lines=299
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/mcp_programs.mdk — files checked each as a program of its own, in an order
-- in which no file is checked twice, and their diagnostics as one document.

import driver.check_json.{checkJsonFileParts, CheckFiles(..), ppCheckJson}
import driver.interface_files.{
  seedCheckedNotice, servedHeadsUnlessProfile, PreludeInputs, stdlibModuleParser
}
import driver.profile_select.{carryManifestProfile}
import hash_map as H
import json.{
  Json(..), jObject, jArray, render, parse, get, asString, asInt, asArray
}
import list.{head, partition, unique, reverse}
import string as Str
import string.{endsWith}
import support.util.{joinWith, envOr}
import tools.change_check.{declaresMain}
import tools.mcp_changed.{homeOf, placeOf}
import tools.mcp_reply.{ToolReply, toolArgError}
import tools.mcp_summary.{fileLines}
import tools.target_gate.{checkTargetJson, entryTargetRefusal}

-- Each of [paths] checked as a program of its own.
export
checkedEach : PreludeInputs ->
  List String ->
  <IO> Result ToolReply ProgramChecks
checkedEach toolchain paths =
  checkedPrograms toolchain (_ => True) paths [] (_ => True)

-- What the checks of files with no manifest above them made: [pcBody] is the
-- `{"files": [...]}` document as text and [pcNotices] the notices of the
-- checks.  [pcChecked] are the files checked as programs of their own,
-- [pcInside] those a check started in their own directory read, which no check
-- of their own was made for, and [pcLate] those no check reached.  [pcApart]
-- are the files with an error only as programs of their own: each with the
-- program that read it from another directory, and the first error of its own
-- check that no counted check has, one in the file itself before one in a file
-- it reads.  [pcBody] holds nothing of them.
public export data ProgramChecks = ProgramChecks {
  pcBody : String,
  pcNotices : List (String, Json),
  pcChecked : List String,
  pcInside : List String,
  pcApart : List (String, String, String),
  pcLate : List String,
}

-- Each error of the `{"files": [...]}` document as text [document]: the place
-- of its file (`placeOf`), the file's name there, and the diagnostic.
placedErrors : String -> <IO> List (String, String, Json)
placedErrors document = match parse document
  Err _ => []
  Ok doc =>
    flatMap
      (entry =>
        let name = optionOr "" (andThen (get "file" entry) asString)
        let place = placeOf name
        map
          (d => (place, name, d))
          (filter
            (d => andThen (get "severity" d) asInt == Some 1)
            (option [] toList (andThen (get "diagnostics" entry) asArray))))
      (option [] toList (andThen (get "files" doc) asArray))

-- What marks one diagnostic at one place among others.
errorMark : String -> Json -> String
errorMark place d = "\{place}\t\{render d}"

-- The first line of the diagnostic [d] of the file named [name].
firstLine : String -> Json -> String
firstLine name d =
  let entry = jObject [("file", JString name), ("diagnostics", jArray [d])]
  let line = optionOr "" (head (fileLines entry))
  if Str.length line > longestLine then
    "\{Str.take longestLine line}..."
  else
    line

-- The most of a diagnostic's first line that is shown beside the errors.
longestLine : Int
longestLine = 200

-- Whether the file at [path] is where a program starts: it declares `main`, or
-- is a test file.  Any other file is a part of the programs that import it.
export
startsProgram : String -> <IO> Bool
startsProgram path =
  endsWith "_test.mdk" path
    || option False declaresMain (toOption (readFile path))

-- One check made: the file it started at, that file's directory as the system
-- resolves it, whether the file starts a program, whether the check found no
-- error, and the places it read.
data Load = Load {
  ldFile : String,
  ldHome : String,
  ldStarts : Bool,
  ldClean : Bool,
  ldRead : H.HashMap String Unit,
}

-- The files [needed], and the files [further] while [inTime] says so, checked
-- each under its own project's profile.
--
-- A file with no manifest above it reads its imports from the directory of the
-- program that reached it.  So the files [isProgram] admits are checked first,
-- each as a program of its own.  A check started in a file's own directory
-- reads every import as a check of that file alone does: a file such a check
-- read at the place it is at (`placeOf`) was checked there.  Any other file is
-- checked as a program of its own.  When that finds an error in a file that a
-- program read from another directory with no error, the file has two answers.
-- The program's is the one counted, and the other is told beside it
-- ([pcApart]).
export
checkedPrograms : PreludeInputs ->
  (String -> <IO> Bool) ->
  List String ->
  List String ->
  (Unit -> <IO> Bool) ->
  <IO> Result ToolReply ProgramChecks
checkedPrograms toolchain isProgram needed further inTime =
  let notices = Ref []
  let note = msg => notices := msg :: !notices
  let must = distinctPlaces needed
  let more =
    filter
      (file => not (any (== file) must))
      (distinctPlaces (needed ++ further))
  let loads = Ref []
  let late = Ref []
  let inside = Ref []
  let apart = Ref []
  let checkOne starts file =
    let (json, hasErr, paths) = checkPath toolchain note file
    let read = H.new ()
    each (path => H.insertInPlace (placeOf path) () read) paths
    let load = Load {
      ldFile = file,
      ldHome = homeOf file,
      ldStarts = starts,
      ldClean = not hasErr,
      ldRead = read,
    }
    loads := load :: !loads
    Some (file, json, hasErr)
  let whileInTime starts file =
    if inTime () then
      checkOne starts file
    else
      late := file :: !late
      None
  -- A file that starts no program, after the programs were checked.
  let partOne check file =
    let place = placeOf file
    let home = homeOf file
    let readIt load = isSome (H.get place load.ldRead)
    let before = !loads
    if any (load => load.ldHome == home && readIt load) before then
      inside := file :: !inside
      None
    else
      let made = check False file
      let passes load = load.ldStarts && load.ldClean && readIt load
      match (made, find passes before)
        (Some (_, json, True), Some load) =>
          apart := (file, load.ldFile, json) :: !apart
          -- What this check found is not counted, so it vouches for no
          -- file it read.
          loads := before
          None
        _ => made
  let (programs, parts) = partition isProgram must
  let (morePrograms, moreParts) = partition isProgram more
  let first = filterMap (checkOne True) programs
  let second = filterMap (whileInTime True) morePrograms
  let third = filterMap (partOne checkOne) parts
  let fourth = filterMap (partOne whileInTime) moreParts
  let checked =
    map ((file, json, _) => (file, json)) (first ++ second ++ third ++ fourth)
  let body = match checked
    [] => "{\"files\":[]}"
    [(_, json)] => json
    _ => mergedFiles (map snd checked)
  -- An error a counted check has as well is counted, so it is not told
  -- apart: a file whose check alone failed on nothing else has nothing to tell.
  let counted = H.new ()
  each
    ((_, json) =>
      each
        ((place, _, d) => H.insertInPlace (errorMark place d) () counted)
        (placedErrors json))
    checked
  let told (file, program, json) =
    let own = placeOf file
    let left =
      filter
        ((place, _, d) => isNone (H.get (errorMark place d) counted))
        (placedErrors json)
    let (inFile, elsewhere) = partition ((place, _, _) => place == own) left
    match inFile ++ elsewhere
      [] => None
      (_, name, d) :: _ => Some (file, program, firstLine name d)
  let made stale = ProgramChecks {
    pcBody = body,
    pcNotices = stale,
    pcChecked = map fst checked,
    pcInside = reverse !inside,
    pcApart = filterMap told (reverse !apart),
    pcLate = reverse !late,
  }
  match reverse !notices |> unique
    [] => Ok (made [])
    messages =>
      let reason = joinWith "\n" messages
      if envOr "MEDAKA_STRICT" "" /= "" then
        Err (toolArgError reason)
      else
        Ok (made [("staleStdlibInterfaces", JString reason)])

-- [paths] without a second spelling of a place a file is read at (`placeOf`).
distinctPlaces : List String -> <IO> List String
distinctPlaces paths =
  let seen = H.new ()
  filter
    (path =>
      let key = placeOf path
      let isFirst = isNone (H.get key seen)
      H.insertInPlace key () seen
      isFirst)
    paths

checkPath : PreludeInputs ->
  (String -> Unit) ->
  String ->
  <IO> (String, Bool, List String)
checkPath prelude note path =
  bestEffort
    "an unreadable [target] leaves no profile selected, and the load reports the manifest"
    (carryManifestProfile prelude.pnStdlibDir path)
  let files = CheckFiles {
    cfParse = stdlibModuleParser True note prelude,
    cfRead = _ => None,
    cfSeed =
      owned loaded =>
        let (served, notice) = seedCheckedNotice prelude owned loaded
        option () note notice
        served,
    cfHeads = servedHeadsUnlessProfile,
    cfTrace = None,
  }
  let (json, hasErr, drive) = checkJsonFileParts files False prelude path
  let refused =
    if hasErr then
      None
    else
      checkTargetJson entryTargetRefusal prelude path json drive
  let paths = option [] (made => map snd made.cdPaths) drive
  match refused
    Some refusal => (ppCheckJson refusal, True, paths)
    None => (ppCheckJson json, hasErr, paths)

-- Several `{"files": [...]}` documents as one, with one entry for each file.  What a
-- check says of a file can depend on the program that loaded it, since an import may read
-- another file there and only a program's own check warns of the shape of its `main`: the
-- entry holds every diagnostic that some document has.  A file is one entry at
-- each place it is read (`placeOf`): a program a link starts in another
-- directory is another program, and its diagnostics are under the link's path.
mergedFiles : List String -> <IO> String
mergedFiles documents =
  let entries =
    flatMap
      (text => match parse text
        Ok doc => option [] toList (andThen (get "files" doc) asArray)
        Err _ => [])
      documents
  let held = H.new ()
  let seen = H.new ()
  let order = Ref []
  each
    (entry =>
      let name = optionOr "" (andThen (get "file" entry) asString)
      let key = placeOf name
      if isNone (H.get key held) then
        order := (key, name) :: !order
        H.insertInPlace key [] held
      each
        (d =>
          let mark = "\{key}\t\{render d}"
          if isNone (H.get mark seen) then
            H.insertInPlace mark () seen
            H.insertInPlace key (d :: optionOr [] (H.get key held)) held)
        (option [] toList (andThen (get "diagnostics" entry) asArray)))
    entries
  let entryOf (key, name) = jObject [
    ("file", JString name),
    ("diagnostics", jArray (reverse (optionOr [] (H.get key held)))),
  ]
  render (jObject [("files", jArray (map entryOf (reverse !order)))])
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "check_json") ((mem "checkJsonFileParts" false) (mem "CheckFiles" true) (mem "ppCheckJson" false))))
(DUse false (UseGroup ("driver" "interface_files") ((mem "seedCheckedNotice" false) (mem "servedHeadsUnlessProfile" false) (mem "PreludeInputs" false) (mem "stdlibModuleParser" false))))
(DUse false (UseGroup ("driver" "profile_select") ((mem "carryManifestProfile" false))))
(DUse false (UseAlias ("hash_map") "H"))
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "jObject" false) (mem "jArray" false) (mem "render" false) (mem "parse" false) (mem "get" false) (mem "asString" false) (mem "asInt" false) (mem "asArray" false))))
(DUse false (UseGroup ("list") ((mem "head" false) (mem "partition" false) (mem "unique" false) (mem "reverse" false))))
(DUse false (UseAlias ("string") "Str"))
(DUse false (UseGroup ("string") ((mem "endsWith" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinWith" false) (mem "envOr" false))))
(DUse false (UseGroup ("tools" "change_check") ((mem "declaresMain" false))))
(DUse false (UseGroup ("tools" "mcp_changed") ((mem "homeOf" false) (mem "placeOf" false))))
(DUse false (UseGroup ("tools" "mcp_reply") ((mem "ToolReply" false) (mem "toolArgError" false))))
(DUse false (UseGroup ("tools" "mcp_summary") ((mem "fileLines" false))))
(DUse false (UseGroup ("tools" "target_gate") ((mem "checkTargetJson" false) (mem "entryTargetRefusal" false))))
(DTypeSig true "checkedEach" (TyFun (TyCon "PreludeInputs") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "ToolReply")) (TyCon "ProgramChecks"))))))
(DFunDef false "checkedEach" ((PVar "toolchain") (PVar "paths")) (EApp (EApp (EApp (EApp (EApp (EVar "checkedPrograms") (EVar "toolchain")) (ELam (PWild) (EVar "True"))) (EVar "paths")) (EListLit)) (ELam (PWild) (EVar "True"))))
(DData Public "ProgramChecks" () ((variant "ProgramChecks" (ConNamed (field "pcBody" (TyCon "String")) (field "pcNotices" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json")))) (field "pcChecked" (TyApp (TyCon "List") (TyCon "String"))) (field "pcInside" (TyApp (TyCon "List") (TyCon "String"))) (field "pcApart" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String")))) (field "pcLate" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DTypeSig false "placedErrors" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "Json"))))))
(DFunDef false "placedErrors" ((PVar "document")) (EMatch (EApp (EVar "parse") (EVar "document")) (arm (PCon "Err" PWild) () (EListLit)) (arm (PCon "Ok" (PVar "doc")) () (EApp (EApp (EVar "flatMap") (ELam ((PVar "entry")) (EBlock (DoLet false false (PVar "name") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "andThen") (EApp (EApp (EVar "get") (ELit (LString "file"))) (EVar "entry"))) (EVar "asString")))) (DoLet false false (PVar "place") (EApp (EVar "placeOf") (EVar "name"))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PVar "d")) (ETuple (EVar "place") (EVar "name") (EVar "d")))) (EApp (EApp (EVar "filter") (ELam ((PVar "d")) (EBinOp "==" (EApp (EApp (EVar "andThen") (EApp (EApp (EVar "get") (ELit (LString "severity"))) (EVar "d"))) (EVar "asInt")) (EApp (EVar "Some") (ELit (LInt 1)))))) (EApp (EApp (EApp (EVar "option") (EListLit)) (EVar "toList")) (EApp (EApp (EVar "andThen") (EApp (EApp (EVar "get") (ELit (LString "diagnostics"))) (EVar "entry"))) (EVar "asArray"))))))))) (EApp (EApp (EApp (EVar "option") (EListLit)) (EVar "toList")) (EApp (EApp (EVar "andThen") (EApp (EApp (EVar "get") (ELit (LString "files"))) (EVar "doc"))) (EVar "asArray")))))))
(DTypeSig false "errorMark" (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyCon "String"))))
(DFunDef false "errorMark" ((PVar "place") (PVar "d")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "place"))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EApp (EVar "render") (EVar "d")))) (ELit (LString ""))))
(DTypeSig false "firstLine" (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyCon "String"))))
(DFunDef false "firstLine" ((PVar "name") (PVar "d")) (EBlock (DoLet false false (PVar "entry") (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "file")) (EApp (EVar "JString") (EVar "name"))) (ETuple (ELit (LString "diagnostics")) (EApp (EVar "jArray") (EListLit (EVar "d"))))))) (DoLet false false (PVar "line") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "head") (EApp (EVar "fileLines") (EVar "entry"))))) (DoExpr (EIf (EBinOp ">" (EApp (EVar "Str.length") (EVar "line")) (EVar "longestLine")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "Str.take") (EVar "longestLine")) (EVar "line")))) (ELit (LString "..."))) (EVar "line")))))
(DTypeSig false "longestLine" (TyCon "Int"))
(DFunDef false "longestLine" () (ELit (LInt 200)))
(DTypeSig true "startsProgram" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "startsProgram" ((PVar "path")) (EBinOp "||" (EApp (EApp (EVar "endsWith") (ELit (LString "_test.mdk"))) (EVar "path")) (EApp (EApp (EApp (EVar "option") (EVar "False")) (EVar "declaresMain")) (EApp (EVar "toOption") (EApp (EVar "readFile") (EVar "path"))))))
(DData Private "Load" () ((variant "Load" (ConNamed (field "ldFile" (TyCon "String")) (field "ldHome" (TyCon "String")) (field "ldStarts" (TyCon "Bool")) (field "ldClean" (TyCon "Bool")) (field "ldRead" (TyApp (TyApp (TyCon "H.HashMap") (TyCon "String")) (TyCon "Unit")))))) ())
(DTypeSig true "checkedPrograms" (TyFun (TyCon "PreludeInputs") (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Bool"))) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "ToolReply")) (TyCon "ProgramChecks")))))))))
(DFunDef false "checkedPrograms" ((PVar "toolchain") (PVar "isProgram") (PVar "needed") (PVar "further") (PVar "inTime")) (EBlock (DoLet false false (PVar "notices") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "note") (ELam ((PVar "msg")) (EApp (EApp (EVar "$setRef") (EVar "notices")) (EBinOp "::" (EVar "msg") (EUnOp "!" (EVar "notices")))))) (DoLet false false (PVar "must") (EApp (EVar "distinctPlaces") (EVar "needed"))) (DoLet false false (PVar "more") (EApp (EApp (EVar "filter") (ELam ((PVar "file")) (EApp (EVar "not") (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "file")))) (EVar "must"))))) (EApp (EVar "distinctPlaces") (EBinOp "++" (EVar "needed") (EVar "further"))))) (DoLet false false (PVar "loads") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "late") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "inside") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "apart") (EApp (EVar "Ref") (EListLit))) (DoLet false true (PVar "checkOne") (ELam ((PVar "starts")) (ELam ((PVar "file")) (EBlock (DoLet false false (PTuple (PVar "json") (PVar "hasErr") (PVar "paths")) (EApp (EApp (EApp (EVar "checkPath") (EVar "toolchain")) (EVar "note")) (EVar "file"))) (DoLet false false (PVar "read") (EApp (EVar "H.new") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "path")) (EApp (EApp (EApp (EVar "H.insertInPlace") (EApp (EVar "placeOf") (EVar "path"))) (ELit LUnit)) (EVar "read")))) (EVar "paths"))) (DoLet false false (PVar "load") (ERecordCreate "Load" ((fa "ldFile" (EVar "file")) (fa "ldHome" (EApp (EVar "homeOf") (EVar "file"))) (fa "ldStarts" (EVar "starts")) (fa "ldClean" (EApp (EVar "not") (EVar "hasErr"))) (fa "ldRead" (EVar "read"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "loads")) (EBinOp "::" (EVar "load") (EUnOp "!" (EVar "loads"))))) (DoExpr (EApp (EVar "Some") (ETuple (EVar "file") (EVar "json") (EVar "hasErr")))))))) (DoLet false true (PVar "whileInTime") (ELam ((PVar "starts")) (ELam ((PVar "file")) (EIf (EApp (EVar "inTime") (ELit LUnit)) (EApp (EApp (EVar "checkOne") (EVar "starts")) (EVar "file")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "late")) (EBinOp "::" (EVar "file") (EUnOp "!" (EVar "late"))))) (DoExpr (EVar "None"))))))) (DoLet false true (PVar "partOne") (ELam ((PVar "check")) (ELam ((PVar "file")) (EBlock (DoLet false false (PVar "place") (EApp (EVar "placeOf") (EVar "file"))) (DoLet false false (PVar "home") (EApp (EVar "homeOf") (EVar "file"))) (DoLet false true (PVar "readIt") (ELam ((PVar "load")) (EApp (EVar "isSome") (EApp (EApp (EVar "H.get") (EVar "place")) (EFieldAccess (EVar "load") "ldRead"))))) (DoLet false false (PVar "before") (EUnOp "!" (EVar "loads"))) (DoExpr (EIf (EApp (EApp (EVar "any") (ELam ((PVar "load")) (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "load") "ldHome") (EVar "home")) (EApp (EVar "readIt") (EVar "load"))))) (EVar "before")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "inside")) (EBinOp "::" (EVar "file") (EUnOp "!" (EVar "inside"))))) (DoExpr (EVar "None"))) (EBlock (DoLet false false (PVar "made") (EApp (EApp (EVar "check") (EVar "False")) (EVar "file"))) (DoLet false true (PVar "passes") (ELam ((PVar "load")) (EBinOp "&&" (EBinOp "&&" (EFieldAccess (EVar "load") "ldStarts") (EFieldAccess (EVar "load") "ldClean")) (EApp (EVar "readIt") (EVar "load"))))) (DoExpr (EMatch (ETuple (EVar "made") (EApp (EApp (EVar "find") (EVar "passes")) (EVar "before"))) (arm (PTuple (PCon "Some" (PTuple PWild (PVar "json") (PCon "True"))) (PCon "Some" (PVar "load"))) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "apart")) (EBinOp "::" (ETuple (EVar "file") (EFieldAccess (EVar "load") "ldFile") (EVar "json")) (EUnOp "!" (EVar "apart"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "loads")) (EVar "before"))) (DoExpr (EVar "None")))) (arm PWild () (EVar "made"))))))))))) (DoLet false false (PTuple (PVar "programs") (PVar "parts")) (EApp (EApp (EVar "partition") (EVar "isProgram")) (EVar "must"))) (DoLet false false (PTuple (PVar "morePrograms") (PVar "moreParts")) (EApp (EApp (EVar "partition") (EVar "isProgram")) (EVar "more"))) (DoLet false false (PVar "first") (EApp (EApp (EVar "filterMap") (EApp (EVar "checkOne") (EVar "True"))) (EVar "programs"))) (DoLet false false (PVar "second") (EApp (EApp (EVar "filterMap") (EApp (EVar "whileInTime") (EVar "True"))) (EVar "morePrograms"))) (DoLet false false (PVar "third") (EApp (EApp (EVar "filterMap") (EApp (EVar "partOne") (EVar "checkOne"))) (EVar "parts"))) (DoLet false false (PVar "fourth") (EApp (EApp (EVar "filterMap") (EApp (EVar "partOne") (EVar "whileInTime"))) (EVar "moreParts"))) (DoLet false false (PVar "checked") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "file") (PVar "json") PWild)) (ETuple (EVar "file") (EVar "json")))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EVar "first") (EVar "second")) (EVar "third")) (EVar "fourth")))) (DoLet false false (PVar "body") (EMatch (EVar "checked") (arm (PList) () (ELit (LString "{\"files\":[]}"))) (arm (PList (PTuple PWild (PVar "json"))) () (EVar "json")) (arm PWild () (EApp (EVar "mergedFiles") (EApp (EApp (EVar "map") (EVar "snd")) (EVar "checked")))))) (DoLet false false (PVar "counted") (EApp (EVar "H.new") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PTuple PWild (PVar "json"))) (EApp (EApp (EVar "each") (ELam ((PTuple (PVar "place") PWild (PVar "d"))) (EApp (EApp (EApp (EVar "H.insertInPlace") (EApp (EApp (EVar "errorMark") (EVar "place")) (EVar "d"))) (ELit LUnit)) (EVar "counted")))) (EApp (EVar "placedErrors") (EVar "json"))))) (EVar "checked"))) (DoLet false true (PVar "told") (ELam ((PTuple (PVar "file") (PVar "program") (PVar "json"))) (EBlock (DoLet false false (PVar "own") (EApp (EVar "placeOf") (EVar "file"))) (DoLet false false (PVar "left") (EApp (EApp (EVar "filter") (ELam ((PTuple (PVar "place") PWild (PVar "d"))) (EApp (EVar "isNone") (EApp (EApp (EVar "H.get") (EApp (EApp (EVar "errorMark") (EVar "place")) (EVar "d"))) (EVar "counted"))))) (EApp (EVar "placedErrors") (EVar "json")))) (DoLet false false (PTuple (PVar "inFile") (PVar "elsewhere")) (EApp (EApp (EVar "partition") (ELam ((PTuple (PVar "place") PWild PWild)) (EBinOp "==" (EVar "place") (EVar "own")))) (EVar "left"))) (DoExpr (EMatch (EBinOp "++" (EVar "inFile") (EVar "elsewhere")) (arm (PList) () (EVar "None")) (arm (PCons (PTuple PWild (PVar "name") (PVar "d")) PWild) () (EApp (EVar "Some") (ETuple (EVar "file") (EVar "program") (EApp (EApp (EVar "firstLine") (EVar "name")) (EVar "d")))))))))) (DoLet false true (PVar "made") (ELam ((PVar "stale")) (ERecordCreate "ProgramChecks" ((fa "pcBody" (EVar "body")) (fa "pcNotices" (EVar "stale")) (fa "pcChecked" (EApp (EApp (EVar "map") (EVar "fst")) (EVar "checked"))) (fa "pcInside" (EApp (EVar "reverse") (EUnOp "!" (EVar "inside")))) (fa "pcApart" (EApp (EApp (EVar "filterMap") (EVar "told")) (EApp (EVar "reverse") (EUnOp "!" (EVar "apart"))))) (fa "pcLate" (EApp (EVar "reverse") (EUnOp "!" (EVar "late")))))))) (DoExpr (EMatch (EBinOp "|>" (EApp (EVar "reverse") (EUnOp "!" (EVar "notices"))) (EVar "unique")) (arm (PList) () (EApp (EVar "Ok") (EApp (EVar "made") (EListLit)))) (arm (PVar "messages") () (EBlock (DoLet false false (PVar "reason") (EApp (EApp (EVar "joinWith") (ELit (LString "\n"))) (EVar "messages"))) (DoExpr (EIf (EBinOp "/=" (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_STRICT"))) (ELit (LString ""))) (ELit (LString ""))) (EApp (EVar "Err") (EApp (EVar "toolArgError") (EVar "reason"))) (EApp (EVar "Ok") (EApp (EVar "made") (EListLit (ETuple (ELit (LString "staleStdlibInterfaces")) (EApp (EVar "JString") (EVar "reason"))))))))))))))
(DTypeSig false "distinctPlaces" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "distinctPlaces" ((PVar "paths")) (EBlock (DoLet false false (PVar "seen") (EApp (EVar "H.new") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "filter") (ELam ((PVar "path")) (EBlock (DoLet false false (PVar "key") (EApp (EVar "placeOf") (EVar "path"))) (DoLet false false (PVar "isFirst") (EApp (EVar "isNone") (EApp (EApp (EVar "H.get") (EVar "key")) (EVar "seen")))) (DoExpr (EApp (EApp (EApp (EVar "H.insertInPlace") (EVar "key")) (ELit LUnit)) (EVar "seen"))) (DoExpr (EVar "isFirst"))))) (EVar "paths")))))
(DTypeSig false "checkPath" (TyFun (TyCon "PreludeInputs") (TyFun (TyFun (TyCon "String") (TyCon "Unit")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyTuple (TyCon "String") (TyCon "Bool") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "checkPath" ((PVar "prelude") (PVar "note") (PVar "path")) (EBlock (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "an unreadable [target] leaves no profile selected, and the load reports the manifest"))) (EApp (EApp (EVar "carryManifestProfile") (EFieldAccess (EVar "prelude") "pnStdlibDir")) (EVar "path")))) (DoLet false false (PVar "files") (ERecordCreate "CheckFiles" ((fa "cfParse" (EApp (EApp (EApp (EVar "stdlibModuleParser") (EVar "True")) (EVar "note")) (EVar "prelude"))) (fa "cfRead" (ELam (PWild) (EVar "None"))) (fa "cfSeed" (ELam ((PVar "owned") (PVar "loaded")) (EBlock (DoLet false false (PTuple (PVar "served") (PVar "notice")) (EApp (EApp (EApp (EVar "seedCheckedNotice") (EVar "prelude")) (EVar "owned")) (EVar "loaded"))) (DoExpr (EApp (EApp (EApp (EVar "option") (ELit LUnit)) (EVar "note")) (EVar "notice"))) (DoExpr (EVar "served"))))) (fa "cfHeads" (EVar "servedHeadsUnlessProfile")) (fa "cfTrace" (EVar "None"))))) (DoLet false false (PTuple (PVar "json") (PVar "hasErr") (PVar "drive")) (EApp (EApp (EApp (EApp (EVar "checkJsonFileParts") (EVar "files")) (EVar "False")) (EVar "prelude")) (EVar "path"))) (DoLet false false (PVar "refused") (EIf (EVar "hasErr") (EVar "None") (EApp (EApp (EApp (EApp (EApp (EVar "checkTargetJson") (EVar "entryTargetRefusal")) (EVar "prelude")) (EVar "path")) (EVar "json")) (EVar "drive")))) (DoLet false false (PVar "paths") (EApp (EApp (EApp (EVar "option") (EListLit)) (ELam ((PVar "made")) (EApp (EApp (EVar "map") (EVar "snd")) (EFieldAccess (EVar "made") "cdPaths")))) (EVar "drive"))) (DoExpr (EMatch (EVar "refused") (arm (PCon "Some" (PVar "refusal")) () (ETuple (EApp (EVar "ppCheckJson") (EVar "refusal")) (EVar "True") (EVar "paths"))) (arm (PCon "None") () (ETuple (EApp (EVar "ppCheckJson") (EVar "json")) (EVar "hasErr") (EVar "paths")))))))
(DTypeSig false "mergedFiles" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "mergedFiles" ((PVar "documents")) (EBlock (DoLet false false (PVar "entries") (EApp (EApp (EVar "flatMap") (ELam ((PVar "text")) (EMatch (EApp (EVar "parse") (EVar "text")) (arm (PCon "Ok" (PVar "doc")) () (EApp (EApp (EApp (EVar "option") (EListLit)) (EVar "toList")) (EApp (EApp (EVar "andThen") (EApp (EApp (EVar "get") (ELit (LString "files"))) (EVar "doc"))) (EVar "asArray")))) (arm (PCon "Err" PWild) () (EListLit))))) (EVar "documents"))) (DoLet false false (PVar "held") (EApp (EVar "H.new") (ELit LUnit))) (DoLet false false (PVar "seen") (EApp (EVar "H.new") (ELit LUnit))) (DoLet false false (PVar "order") (EApp (EVar "Ref") (EListLit))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "entry")) (EBlock (DoLet false false (PVar "name") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "andThen") (EApp (EApp (EVar "get") (ELit (LString "file"))) (EVar "entry"))) (EVar "asString")))) (DoLet false false (PVar "key") (EApp (EVar "placeOf") (EVar "name"))) (DoExpr (EIf (EApp (EVar "isNone") (EApp (EApp (EVar "H.get") (EVar "key")) (EVar "held"))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "order")) (EBinOp "::" (ETuple (EVar "key") (EVar "name")) (EUnOp "!" (EVar "order"))))) (DoExpr (EApp (EApp (EApp (EVar "H.insertInPlace") (EVar "key")) (EListLit)) (EVar "held")))) (ELit LUnit))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "d")) (EBlock (DoLet false false (PVar "mark") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EApp (EVar "render") (EVar "d")))) (ELit (LString "")))) (DoExpr (EIf (EApp (EVar "isNone") (EApp (EApp (EVar "H.get") (EVar "mark")) (EVar "seen"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "H.insertInPlace") (EVar "mark")) (ELit LUnit)) (EVar "seen"))) (DoExpr (EApp (EApp (EApp (EVar "H.insertInPlace") (EVar "key")) (EBinOp "::" (EVar "d") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "H.get") (EVar "key")) (EVar "held"))))) (EVar "held")))) (ELit LUnit)))))) (EApp (EApp (EApp (EVar "option") (EListLit)) (EVar "toList")) (EApp (EApp (EVar "andThen") (EApp (EApp (EVar "get") (ELit (LString "diagnostics"))) (EVar "entry"))) (EVar "asArray")))))))) (EVar "entries"))) (DoLet false true (PVar "entryOf") (ELam ((PTuple (PVar "key") (PVar "name"))) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "file")) (EApp (EVar "JString") (EVar "name"))) (ETuple (ELit (LString "diagnostics")) (EApp (EVar "jArray") (EApp (EVar "reverse") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "H.get") (EVar "key")) (EVar "held")))))))))) (DoExpr (EApp (EVar "render") (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "files")) (EApp (EVar "jArray") (EApp (EApp (EVar "map") (EVar "entryOf")) (EApp (EVar "reverse") (EUnOp "!" (EVar "order"))))))))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "check_json") ((mem "checkJsonFileParts" false) (mem "CheckFiles" true) (mem "ppCheckJson" false))))
(DUse false (UseGroup ("driver" "interface_files") ((mem "seedCheckedNotice" false) (mem "servedHeadsUnlessProfile" false) (mem "PreludeInputs" false) (mem "stdlibModuleParser" false))))
(DUse false (UseGroup ("driver" "profile_select") ((mem "carryManifestProfile" false))))
(DUse false (UseAlias ("hash_map") "H"))
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "jObject" false) (mem "jArray" false) (mem "render" false) (mem "parse" false) (mem "get" false) (mem "asString" false) (mem "asInt" false) (mem "asArray" false))))
(DUse false (UseGroup ("list") ((mem "head" false) (mem "partition" false) (mem "unique" false) (mem "reverse" false))))
(DUse false (UseAlias ("string") "Str"))
(DUse false (UseGroup ("string") ((mem "endsWith" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinWith" false) (mem "envOr" false))))
(DUse false (UseGroup ("tools" "change_check") ((mem "declaresMain" false))))
(DUse false (UseGroup ("tools" "mcp_changed") ((mem "homeOf" false) (mem "placeOf" false))))
(DUse false (UseGroup ("tools" "mcp_reply") ((mem "ToolReply" false) (mem "toolArgError" false))))
(DUse false (UseGroup ("tools" "mcp_summary") ((mem "fileLines" false))))
(DUse false (UseGroup ("tools" "target_gate") ((mem "checkTargetJson" false) (mem "entryTargetRefusal" false))))
(DTypeSig true "checkedEach" (TyFun (TyCon "PreludeInputs") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "ToolReply")) (TyCon "ProgramChecks"))))))
(DFunDef false "checkedEach" ((PVar "toolchain") (PVar "paths")) (EApp (EApp (EApp (EApp (EApp (EVar "checkedPrograms") (EVar "toolchain")) (ELam (PWild) (EVar "True"))) (EVar "paths")) (EListLit)) (ELam (PWild) (EVar "True"))))
(DData Public "ProgramChecks" () ((variant "ProgramChecks" (ConNamed (field "pcBody" (TyCon "String")) (field "pcNotices" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json")))) (field "pcChecked" (TyApp (TyCon "List") (TyCon "String"))) (field "pcInside" (TyApp (TyCon "List") (TyCon "String"))) (field "pcApart" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String")))) (field "pcLate" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DTypeSig false "placedErrors" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "Json"))))))
(DFunDef false "placedErrors" ((PVar "document")) (EMatch (EApp (EVar "parse") (EVar "document")) (arm (PCon "Err" PWild) () (EListLit)) (arm (PCon "Ok" (PVar "doc")) () (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "entry")) (EBlock (DoLet false false (PVar "name") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EMethodRef "andThen") (EApp (EApp (EVar "get") (ELit (LString "file"))) (EVar "entry"))) (EVar "asString")))) (DoLet false false (PVar "place") (EApp (EVar "placeOf") (EVar "name"))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PVar "d")) (ETuple (EVar "place") (EVar "name") (EVar "d")))) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "d")) (EBinOp "==" (EApp (EApp (EMethodRef "andThen") (EApp (EApp (EVar "get") (ELit (LString "severity"))) (EVar "d"))) (EVar "asInt")) (EApp (EVar "Some") (ELit (LInt 1)))))) (EApp (EApp (EApp (EVar "option") (EListLit)) (EMethodRef "toList")) (EApp (EApp (EMethodRef "andThen") (EApp (EApp (EVar "get") (ELit (LString "diagnostics"))) (EVar "entry"))) (EVar "asArray"))))))))) (EApp (EApp (EApp (EVar "option") (EListLit)) (EMethodRef "toList")) (EApp (EApp (EMethodRef "andThen") (EApp (EApp (EVar "get") (ELit (LString "files"))) (EVar "doc"))) (EVar "asArray")))))))
(DTypeSig false "errorMark" (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyCon "String"))))
(DFunDef false "errorMark" ((PVar "place") (PVar "d")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "place"))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EApp (EVar "render") (EVar "d")))) (ELit (LString ""))))
(DTypeSig false "firstLine" (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyCon "String"))))
(DFunDef false "firstLine" ((PVar "name") (PVar "d")) (EBlock (DoLet false false (PVar "entry") (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "file")) (EApp (EVar "JString") (EVar "name"))) (ETuple (ELit (LString "diagnostics")) (EApp (EVar "jArray") (EListLit (EVar "d"))))))) (DoLet false false (PVar "line") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "head") (EApp (EVar "fileLines") (EVar "entry"))))) (DoExpr (EIf (EBinOp ">" (EApp (EVar "Str.length") (EVar "line")) (EVar "longestLine")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "Str.take") (EVar "longestLine")) (EVar "line")))) (ELit (LString "..."))) (EVar "line")))))
(DTypeSig false "longestLine" (TyCon "Int"))
(DFunDef false "longestLine" () (ELit (LInt 200)))
(DTypeSig true "startsProgram" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "startsProgram" ((PVar "path")) (EBinOp "||" (EApp (EApp (EVar "endsWith") (ELit (LString "_test.mdk"))) (EVar "path")) (EApp (EApp (EApp (EVar "option") (EVar "False")) (EVar "declaresMain")) (EApp (EVar "toOption") (EApp (EVar "readFile") (EVar "path"))))))
(DData Private "Load" () ((variant "Load" (ConNamed (field "ldFile" (TyCon "String")) (field "ldHome" (TyCon "String")) (field "ldStarts" (TyCon "Bool")) (field "ldClean" (TyCon "Bool")) (field "ldRead" (TyApp (TyApp (TyCon "H.HashMap") (TyCon "String")) (TyCon "Unit")))))) ())
(DTypeSig true "checkedPrograms" (TyFun (TyCon "PreludeInputs") (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Bool"))) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "ToolReply")) (TyCon "ProgramChecks")))))))))
(DFunDef false "checkedPrograms" ((PVar "toolchain") (PVar "isProgram") (PVar "needed") (PVar "further") (PVar "inTime")) (EBlock (DoLet false false (PVar "notices") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "note") (ELam ((PVar "msg")) (EApp (EApp (EVar "$setRef") (EVar "notices")) (EBinOp "::" (EVar "msg") (EUnOp "!" (EVar "notices")))))) (DoLet false false (PVar "must") (EApp (EVar "distinctPlaces") (EVar "needed"))) (DoLet false false (PVar "more") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "file")) (EApp (EVar "not") (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "file")))) (EVar "must"))))) (EApp (EVar "distinctPlaces") (EBinOp "++" (EVar "needed") (EVar "further"))))) (DoLet false false (PVar "loads") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "late") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "inside") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "apart") (EApp (EVar "Ref") (EListLit))) (DoLet false true (PVar "checkOne") (ELam ((PVar "starts")) (ELam ((PVar "file")) (EBlock (DoLet false false (PTuple (PVar "json") (PVar "hasErr") (PVar "paths")) (EApp (EApp (EApp (EVar "checkPath") (EVar "toolchain")) (EVar "note")) (EVar "file"))) (DoLet false false (PVar "read") (EApp (EVar "H.new") (ELit LUnit))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "path")) (EApp (EApp (EApp (EVar "H.insertInPlace") (EApp (EVar "placeOf") (EVar "path"))) (ELit LUnit)) (EVar "read")))) (EVar "paths"))) (DoLet false false (PVar "load") (ERecordCreate "Load" ((fa "ldFile" (EVar "file")) (fa "ldHome" (EApp (EVar "homeOf") (EVar "file"))) (fa "ldStarts" (EVar "starts")) (fa "ldClean" (EApp (EVar "not") (EVar "hasErr"))) (fa "ldRead" (EVar "read"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "loads")) (EBinOp "::" (EVar "load") (EUnOp "!" (EVar "loads"))))) (DoExpr (EApp (EVar "Some") (ETuple (EVar "file") (EVar "json") (EVar "hasErr")))))))) (DoLet false true (PVar "whileInTime") (ELam ((PVar "starts")) (ELam ((PVar "file")) (EIf (EApp (EVar "inTime") (ELit LUnit)) (EApp (EApp (EVar "checkOne") (EVar "starts")) (EVar "file")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "late")) (EBinOp "::" (EVar "file") (EUnOp "!" (EVar "late"))))) (DoExpr (EVar "None"))))))) (DoLet false true (PVar "partOne") (ELam ((PVar "check")) (ELam ((PVar "file")) (EBlock (DoLet false false (PVar "place") (EApp (EVar "placeOf") (EVar "file"))) (DoLet false false (PVar "home") (EApp (EVar "homeOf") (EVar "file"))) (DoLet false true (PVar "readIt") (ELam ((PVar "load")) (EApp (EVar "isSome") (EApp (EApp (EVar "H.get") (EVar "place")) (EFieldAccess (EVar "load") "ldRead"))))) (DoLet false false (PVar "before") (EUnOp "!" (EVar "loads"))) (DoExpr (EIf (EApp (EApp (EDictApp "any") (ELam ((PVar "load")) (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "load") "ldHome") (EVar "home")) (EApp (EVar "readIt") (EVar "load"))))) (EVar "before")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "inside")) (EBinOp "::" (EVar "file") (EUnOp "!" (EVar "inside"))))) (DoExpr (EVar "None"))) (EBlock (DoLet false false (PVar "made") (EApp (EApp (EVar "check") (EVar "False")) (EVar "file"))) (DoLet false true (PVar "passes") (ELam ((PVar "load")) (EBinOp "&&" (EBinOp "&&" (EFieldAccess (EVar "load") "ldStarts") (EFieldAccess (EVar "load") "ldClean")) (EApp (EVar "readIt") (EVar "load"))))) (DoExpr (EMatch (ETuple (EVar "made") (EApp (EApp (EDictApp "find") (EVar "passes")) (EVar "before"))) (arm (PTuple (PCon "Some" (PTuple PWild (PVar "json") (PCon "True"))) (PCon "Some" (PVar "load"))) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "apart")) (EBinOp "::" (ETuple (EVar "file") (EFieldAccess (EVar "load") "ldFile") (EVar "json")) (EUnOp "!" (EVar "apart"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "loads")) (EVar "before"))) (DoExpr (EVar "None")))) (arm PWild () (EVar "made"))))))))))) (DoLet false false (PTuple (PVar "programs") (PVar "parts")) (EApp (EApp (EVar "partition") (EVar "isProgram")) (EVar "must"))) (DoLet false false (PTuple (PVar "morePrograms") (PVar "moreParts")) (EApp (EApp (EVar "partition") (EVar "isProgram")) (EVar "more"))) (DoLet false false (PVar "first") (EApp (EApp (EMethodRef "filterMap") (EApp (EVar "checkOne") (EVar "True"))) (EVar "programs"))) (DoLet false false (PVar "second") (EApp (EApp (EMethodRef "filterMap") (EApp (EVar "whileInTime") (EVar "True"))) (EVar "morePrograms"))) (DoLet false false (PVar "third") (EApp (EApp (EMethodRef "filterMap") (EApp (EVar "partOne") (EVar "checkOne"))) (EVar "parts"))) (DoLet false false (PVar "fourth") (EApp (EApp (EMethodRef "filterMap") (EApp (EVar "partOne") (EVar "whileInTime"))) (EVar "moreParts"))) (DoLet false false (PVar "checked") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "file") (PVar "json") PWild)) (ETuple (EVar "file") (EVar "json")))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EVar "first") (EVar "second")) (EVar "third")) (EVar "fourth")))) (DoLet false false (PVar "body") (EMatch (EVar "checked") (arm (PList) () (ELit (LString "{\"files\":[]}"))) (arm (PList (PTuple PWild (PVar "json"))) () (EVar "json")) (arm PWild () (EApp (EVar "mergedFiles") (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "checked")))))) (DoLet false false (PVar "counted") (EApp (EVar "H.new") (ELit LUnit))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PTuple PWild (PVar "json"))) (EApp (EApp (EDictApp "each") (ELam ((PTuple (PVar "place") PWild (PVar "d"))) (EApp (EApp (EApp (EVar "H.insertInPlace") (EApp (EApp (EVar "errorMark") (EVar "place")) (EVar "d"))) (ELit LUnit)) (EVar "counted")))) (EApp (EVar "placedErrors") (EVar "json"))))) (EVar "checked"))) (DoLet false true (PVar "told") (ELam ((PTuple (PVar "file") (PVar "program") (PVar "json"))) (EBlock (DoLet false false (PVar "own") (EApp (EVar "placeOf") (EVar "file"))) (DoLet false false (PVar "left") (EApp (EApp (EMethodRef "filter") (ELam ((PTuple (PVar "place") PWild (PVar "d"))) (EApp (EVar "isNone") (EApp (EApp (EVar "H.get") (EApp (EApp (EVar "errorMark") (EVar "place")) (EVar "d"))) (EVar "counted"))))) (EApp (EVar "placedErrors") (EVar "json")))) (DoLet false false (PTuple (PVar "inFile") (PVar "elsewhere")) (EApp (EApp (EVar "partition") (ELam ((PTuple (PVar "place") PWild PWild)) (EBinOp "==" (EVar "place") (EVar "own")))) (EVar "left"))) (DoExpr (EMatch (EBinOp "++" (EVar "inFile") (EVar "elsewhere")) (arm (PList) () (EVar "None")) (arm (PCons (PTuple PWild (PVar "name") (PVar "d")) PWild) () (EApp (EVar "Some") (ETuple (EVar "file") (EVar "program") (EApp (EApp (EVar "firstLine") (EVar "name")) (EVar "d")))))))))) (DoLet false true (PVar "made") (ELam ((PVar "stale")) (ERecordCreate "ProgramChecks" ((fa "pcBody" (EVar "body")) (fa "pcNotices" (EVar "stale")) (fa "pcChecked" (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "checked"))) (fa "pcInside" (EApp (EVar "reverse") (EUnOp "!" (EVar "inside")))) (fa "pcApart" (EApp (EApp (EMethodRef "filterMap") (EVar "told")) (EApp (EVar "reverse") (EUnOp "!" (EVar "apart"))))) (fa "pcLate" (EApp (EVar "reverse") (EUnOp "!" (EVar "late")))))))) (DoExpr (EMatch (EBinOp "|>" (EApp (EVar "reverse") (EUnOp "!" (EVar "notices"))) (EVar "unique")) (arm (PList) () (EApp (EVar "Ok") (EApp (EVar "made") (EListLit)))) (arm (PVar "messages") () (EBlock (DoLet false false (PVar "reason") (EApp (EApp (EVar "joinWith") (ELit (LString "\n"))) (EVar "messages"))) (DoExpr (EIf (EBinOp "/=" (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_STRICT"))) (ELit (LString ""))) (ELit (LString ""))) (EApp (EVar "Err") (EApp (EVar "toolArgError") (EVar "reason"))) (EApp (EVar "Ok") (EApp (EVar "made") (EListLit (ETuple (ELit (LString "staleStdlibInterfaces")) (EApp (EVar "JString") (EVar "reason"))))))))))))))
(DTypeSig false "distinctPlaces" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "distinctPlaces" ((PVar "paths")) (EBlock (DoLet false false (PVar "seen") (EApp (EVar "H.new") (ELit LUnit))) (DoExpr (EApp (EApp (EMethodRef "filter") (ELam ((PVar "path")) (EBlock (DoLet false false (PVar "key") (EApp (EVar "placeOf") (EVar "path"))) (DoLet false false (PVar "isFirst") (EApp (EVar "isNone") (EApp (EApp (EVar "H.get") (EVar "key")) (EVar "seen")))) (DoExpr (EApp (EApp (EApp (EVar "H.insertInPlace") (EVar "key")) (ELit LUnit)) (EVar "seen"))) (DoExpr (EVar "isFirst"))))) (EVar "paths")))))
(DTypeSig false "checkPath" (TyFun (TyCon "PreludeInputs") (TyFun (TyFun (TyCon "String") (TyCon "Unit")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyTuple (TyCon "String") (TyCon "Bool") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "checkPath" ((PVar "prelude") (PVar "note") (PVar "path")) (EBlock (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "an unreadable [target] leaves no profile selected, and the load reports the manifest"))) (EApp (EApp (EVar "carryManifestProfile") (EFieldAccess (EVar "prelude") "pnStdlibDir")) (EVar "path")))) (DoLet false false (PVar "files") (ERecordCreate "CheckFiles" ((fa "cfParse" (EApp (EApp (EApp (EVar "stdlibModuleParser") (EVar "True")) (EVar "note")) (EVar "prelude"))) (fa "cfRead" (ELam (PWild) (EVar "None"))) (fa "cfSeed" (ELam ((PVar "owned") (PVar "loaded")) (EBlock (DoLet false false (PTuple (PVar "served") (PVar "notice")) (EApp (EApp (EApp (EVar "seedCheckedNotice") (EVar "prelude")) (EVar "owned")) (EVar "loaded"))) (DoExpr (EApp (EApp (EApp (EVar "option") (ELit LUnit)) (EVar "note")) (EVar "notice"))) (DoExpr (EVar "served"))))) (fa "cfHeads" (EVar "servedHeadsUnlessProfile")) (fa "cfTrace" (EVar "None"))))) (DoLet false false (PTuple (PVar "json") (PVar "hasErr") (PVar "drive")) (EApp (EApp (EApp (EApp (EVar "checkJsonFileParts") (EVar "files")) (EVar "False")) (EVar "prelude")) (EVar "path"))) (DoLet false false (PVar "refused") (EIf (EVar "hasErr") (EVar "None") (EApp (EApp (EApp (EApp (EApp (EVar "checkTargetJson") (EVar "entryTargetRefusal")) (EVar "prelude")) (EVar "path")) (EVar "json")) (EVar "drive")))) (DoLet false false (PVar "paths") (EApp (EApp (EApp (EVar "option") (EListLit)) (ELam ((PVar "made")) (EApp (EApp (EMethodRef "map") (EVar "snd")) (EFieldAccess (EVar "made") "cdPaths")))) (EVar "drive"))) (DoExpr (EMatch (EVar "refused") (arm (PCon "Some" (PVar "refusal")) () (ETuple (EApp (EVar "ppCheckJson") (EVar "refusal")) (EVar "True") (EVar "paths"))) (arm (PCon "None") () (ETuple (EApp (EVar "ppCheckJson") (EVar "json")) (EVar "hasErr") (EVar "paths")))))))
(DTypeSig false "mergedFiles" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "mergedFiles" ((PVar "documents")) (EBlock (DoLet false false (PVar "entries") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "text")) (EMatch (EApp (EVar "parse") (EVar "text")) (arm (PCon "Ok" (PVar "doc")) () (EApp (EApp (EApp (EVar "option") (EListLit)) (EMethodRef "toList")) (EApp (EApp (EMethodRef "andThen") (EApp (EApp (EVar "get") (ELit (LString "files"))) (EVar "doc"))) (EVar "asArray")))) (arm (PCon "Err" PWild) () (EListLit))))) (EVar "documents"))) (DoLet false false (PVar "held") (EApp (EVar "H.new") (ELit LUnit))) (DoLet false false (PVar "seen") (EApp (EVar "H.new") (ELit LUnit))) (DoLet false false (PVar "order") (EApp (EVar "Ref") (EListLit))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "entry")) (EBlock (DoLet false false (PVar "name") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EMethodRef "andThen") (EApp (EApp (EVar "get") (ELit (LString "file"))) (EVar "entry"))) (EVar "asString")))) (DoLet false false (PVar "key") (EApp (EVar "placeOf") (EVar "name"))) (DoExpr (EIf (EApp (EVar "isNone") (EApp (EApp (EVar "H.get") (EVar "key")) (EVar "held"))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "order")) (EBinOp "::" (ETuple (EVar "key") (EVar "name")) (EUnOp "!" (EVar "order"))))) (DoExpr (EApp (EApp (EApp (EVar "H.insertInPlace") (EVar "key")) (EListLit)) (EVar "held")))) (ELit LUnit))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "d")) (EBlock (DoLet false false (PVar "mark") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EApp (EVar "render") (EVar "d")))) (ELit (LString "")))) (DoExpr (EIf (EApp (EVar "isNone") (EApp (EApp (EVar "H.get") (EVar "mark")) (EVar "seen"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "H.insertInPlace") (EVar "mark")) (ELit LUnit)) (EVar "seen"))) (DoExpr (EApp (EApp (EApp (EVar "H.insertInPlace") (EVar "key")) (EBinOp "::" (EVar "d") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "H.get") (EVar "key")) (EVar "held"))))) (EVar "held")))) (ELit LUnit)))))) (EApp (EApp (EApp (EVar "option") (EListLit)) (EMethodRef "toList")) (EApp (EApp (EMethodRef "andThen") (EApp (EApp (EVar "get") (ELit (LString "diagnostics"))) (EVar "entry"))) (EVar "asArray")))))))) (EVar "entries"))) (DoLet false true (PVar "entryOf") (ELam ((PTuple (PVar "key") (PVar "name"))) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "file")) (EApp (EVar "JString") (EVar "name"))) (ETuple (ELit (LString "diagnostics")) (EApp (EVar "jArray") (EApp (EVar "reverse") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "H.get") (EVar "key")) (EVar "held")))))))))) (DoExpr (EApp (EVar "render") (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "files")) (EApp (EVar "jArray") (EApp (EApp (EMethodRef "map") (EVar "entryOf")) (EApp (EVar "reverse") (EUnOp "!" (EVar "order"))))))))))))
