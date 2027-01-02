# META
source_lines=260
stages=DESUGAR,MARK
# SOURCE
-- The standard library's modules grouped by purpose, for the reference that
-- `medaka doc --out` writes (`tools/doc.mdk`): the groups of its index, in the
-- order a newcomer meets them, and the import lines at the top of each page.
--
-- A module with no row here is listed under `ungroupedTitle`, and
-- `doc_groups_test.mdk` fails until it has one.

import frontend.import_qualifier.{moduleQualifier}
import list.{last}
import string.{join, padRight, stripSuffix}

{- | A group of the index: its heading, a sentence about all of its modules or
   "", and a row for each module.

   A row is a module's id and the members its page shows an import of, as they
   are written between the braces. A module a program does not import has none. -}
public export data ModuleGroup = ModuleGroup {
  title : String,
  note : String,
  modules : List (String, List String),
}

-- The heading of the modules the library has for its own use.
supportTitle : String
supportTitle = "Support modules"

{- | The heading a module with no row in `moduleGroups` is listed under. -}
export
ungroupedTitle : String
ungroupedTitle = "Other modules"

export
moduleGroups : List ModuleGroup
moduleGroups = [
  ModuleGroup {
    title = "Always in scope",
    note = "Every file can use these names without an import.",
    modules = [("core", []), ("runtime", [])],
  },
  ModuleGroup {
    title = "Text",
    note = "",
    modules = [
      ("string", ["split"]),
      ("char", ["isDigit"]),
      ("regex", ["compile", "isMatch"]),
      ("parser", ["Parser", "run"]),
      ("grapheme", ["boundaries"]),
      ("diff", ["unified"]),
    ],
  },
  ModuleGroup {
    title = "Collections",
    note = "",
    modules = [
      ("list", ["unique"]),
      ("map", ["Map", "insert"]),
      ("set", ["Set", "insert"]),
      ("array", ["sort"]),
      ("vector", ["Vector", "pushInPlace"]),
      ("hash_map", ["HashMap", "insertInPlace"]),
      ("hash_set", ["HashSet", "insertInPlace"]),
      ("deque", ["Deque", "pushBack"]),
      ("heap", ["Heap", "push"]),
      ("keyed_heap", ["KeyedHeap", "insert"]),
      ("non_empty", ["NonEmpty", "singleton"]),
      ("seq", ["Seq", "unfold"]),
      ("graph", ["topologicalSort"]),
    ],
  },
  ModuleGroup {
    title = "Files and directories",
    note = "",
    modules = [
      ("fs", ["walkFiles"]),
      ("path", ["extname"]),
      ("temp", ["withFileIn"]),
      ("file", ["withReader"]),
      ("file_mode", ["isPrivateMode"]),
      ("io_error", ["Kind(..)", "IoError"]),
    ],
  },
  ModuleGroup {
    title = "Command-line programs and processes",
    note = "",
    modules = [
      ("args", ["spec", "parse"]),
      ("env", ["getOr"]),
      ("io", ["eprintln"]),
      ("log", ["Logger", "info"]),
      ("term", ["colorEnabled"]),
      ("term.style", ["paint"]),
      ("process", ["run"]),
      ("signal", ["withCancel"]),
    ],
  },
  ModuleGroup {
    title = "Data formats",
    note = "",
    modules = [
      ("json", ["Json(..)", "parse"]),
      ("json.decoder", ["Decoder", "field"]),
      ("json.encoder", ["object"]),
      ("csv", ["parse"]),
      ("toml", ["parse"]),
      ("validation", ["Validation(..)", "toResult"]),
    ],
  },
  ModuleGroup {
    title = "Numbers",
    note = "",
    modules = [
      ("int", ["gcd"]),
      ("float", ["toFixed"]),
      ("math", ["median"]),
      ("random", ["shuffle"]),
      ("random.generator", ["fromSeed"]),
      ("u8", ["truncate"]),
      ("u16", ["truncate"]),
      ("u32", ["truncate"]),
      ("u64", ["truncate"]),
      ("i32", ["truncate"]),
      ("i64", ["toBits"]),
    ],
  },
  ModuleGroup {
    title = "Dates and times",
    note = "",
    modules = [
      ("time", ["now"]),
      ("time.date", ["Date", "parseIso"]),
      ("time.time_of_day", ["TimeOfDay", "fromHms"]),
      ("time.date_time", ["DateTime", "parseIso"]),
      ("time.offset", ["Offset", "fromMinutes"]),
      ("time.duration", ["Duration", "seconds"]),
      ("time.instant", ["elapsed"]),
    ],
  },
  ModuleGroup {
    title = "Concurrency",
    note = "",
    modules = [
      ("async", ["Async", "concurrent"]),
      ("async.scope", ["scope", "spawn"]),
      ("async.channel", ["Channel", "send"]),
      ("async.task", ["join"]),
      ("async.cancel_token", ["CancelToken", "cancel"]),
      ("async.deadline", ["Deadline", "after"]),
      ("process_async", ["startUntil"]),
      ("stdio_async", ["readUntil"]),
    ],
  },
  ModuleGroup {
    title = "Network",
    note = "",
    modules = [
      ("http", ["Request", "parseRequest"]),
      ("net", ["connect"]),
      ("net_async", ["serve"]),
      ("net.ip_addr", ["IpAddr", "isPrivate"]),
      ("net.ip_prefix", ["IpPrefix", "contains"]),
      ("net.socket_addr", ["SocketAddr", "parse"]),
    ],
  },
  ModuleGroup {
    title = "Testing",
    note = "",
    modules = [("test", ["expectEqual"]), ("benchmark", ["run"])],
  },
  ModuleGroup {
    title = "Bytes, encodings and hashes",
    note = "",
    modules = [
      ("bytes", ["Bytes", "encodeUtf8"]),
      ("mut_bytes", ["MutBytes", "setInPlace"]),
      ("byte_builder", ["Builder", "buildBytes"]),
      ("byte_parser", ["ByteParser", "run"]),
      ("hex", ["encode"]),
      ("base64", ["encode"]),
      ("base32", ["encode"]),
      ("percent", ["encodeString"]),
      ("crypto.sha256", ["digest"]),
      ("crypto.sha256_fast", ["digest"]),
      ("crypto.hmac", ["sha256"]),
      ("crypto.sha1", ["digest"]),
      ("checksum.crc32", ["digest"]),
      ("checksum.crc32c", ["digest"]),
    ],
  },
  ModuleGroup {
    title = supportTitle,
    note = supportNote,
    modules = [
      ("fs_host", []),
      ("env_host", []),
      ("grapheme_data", []),
      ("checksum.crc_table", ["CrcTable", "fromPolynomial"]),
      ("test_process", ["expectSpawnOk"]),
    ],
  },
]

supportNote : String
supportNote =
  "These were written for the library itself and its tests. Programs rarely import one."

{- | The members an import of [name] is shown with, when it is a module of the
   standard library that has a row. -}
export
membersShown : String -> Option (List String)
membersShown name =
  moduleGroups
    |> flatMap (g => g.modules)
    |> find ((m, _) => m == name)
    |> map snd

{- | Whether [name] is a module the library keeps for itself. -}
export
isSupport : String -> Bool
isSupport name =
  moduleGroups
    |> filter (g => g.title == supportTitle)
    |> any (g => any ((m, _) => m == name) g.modules)

{- | What the page of a library module says about importing it, as Markdown
   blocks: for a module with a row, the two forms of import and how each writes
   a name. -}
export
importNotes : String -> List String
importNotes name =
  let support =
    "This is a support module, written for the library itself and its tests."
  match membersShown name
    Some (shown@(_ :: _)) =>
      (if isSupport name then ["\{support} Programs rarely import it."] else [])
        ++ ["Import it in either form:", importForms name shown]
    _ => if isSupport name then [support] else []

-- Each form on a line of its own, with a comment saying how the last member shown
-- is written after it.  The fence has no label, as a signature's has none: an
-- import alone is not a program to run.
importForms : String -> List String -> String
importForms name shown =
  let whole = "import \{name}"
  let picked = "import \{name}.{\{join ", " shown}}"
  let member = optionOr "" (last shown |> map withoutConstructors)
  let width = max (stringLength whole) (stringLength picked)
  let row (written, use) = "\{padRight width ' ' written}  -- \{use}"
  join
    "\n"
    (["```"]
      ++ map row [
        (whole, "\{moduleQualifier name}.\{member}"),
        (picked, member),
      ]
      ++ ["```"])

-- `Json(..)` is written `Json` once it is imported.
withoutConstructors : String -> String
withoutConstructors member = optionOr member (stripSuffix "(..)" member)
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "import_qualifier") ((mem "moduleQualifier" false))))
(DUse false (UseGroup ("list") ((mem "last" false))))
(DUse false (UseGroup ("string") ((mem "join" false) (mem "padRight" false) (mem "stripSuffix" false))))
(DData Public "ModuleGroup" () ((variant "ModuleGroup" (ConNamed (field "title" (TyCon "String")) (field "note" (TyCon "String")) (field "modules" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))) ())
(DTypeSig false "supportTitle" (TyCon "String"))
(DFunDef false "supportTitle" () (ELit (LString "Support modules")))
(DTypeSig true "ungroupedTitle" (TyCon "String"))
(DFunDef false "ungroupedTitle" () (ELit (LString "Other modules")))
(DTypeSig true "moduleGroups" (TyApp (TyCon "List") (TyCon "ModuleGroup")))
(DFunDef false "moduleGroups" () (EListLit (ERecordCreate "ModuleGroup" ((fa "title" (ELit (LString "Always in scope"))) (fa "note" (ELit (LString "Every file can use these names without an import."))) (fa "modules" (EListLit (ETuple (ELit (LString "core")) (EListLit)) (ETuple (ELit (LString "runtime")) (EListLit)))))) (ERecordCreate "ModuleGroup" ((fa "title" (ELit (LString "Text"))) (fa "note" (ELit (LString ""))) (fa "modules" (EListLit (ETuple (ELit (LString "string")) (EListLit (ELit (LString "split")))) (ETuple (ELit (LString "char")) (EListLit (ELit (LString "isDigit")))) (ETuple (ELit (LString "regex")) (EListLit (ELit (LString "compile")) (ELit (LString "isMatch")))) (ETuple (ELit (LString "parser")) (EListLit (ELit (LString "Parser")) (ELit (LString "run")))) (ETuple (ELit (LString "grapheme")) (EListLit (ELit (LString "boundaries")))) (ETuple (ELit (LString "diff")) (EListLit (ELit (LString "unified")))))))) (ERecordCreate "ModuleGroup" ((fa "title" (ELit (LString "Collections"))) (fa "note" (ELit (LString ""))) (fa "modules" (EListLit (ETuple (ELit (LString "list")) (EListLit (ELit (LString "unique")))) (ETuple (ELit (LString "map")) (EListLit (ELit (LString "Map")) (ELit (LString "insert")))) (ETuple (ELit (LString "set")) (EListLit (ELit (LString "Set")) (ELit (LString "insert")))) (ETuple (ELit (LString "array")) (EListLit (ELit (LString "sort")))) (ETuple (ELit (LString "vector")) (EListLit (ELit (LString "Vector")) (ELit (LString "pushInPlace")))) (ETuple (ELit (LString "hash_map")) (EListLit (ELit (LString "HashMap")) (ELit (LString "insertInPlace")))) (ETuple (ELit (LString "hash_set")) (EListLit (ELit (LString "HashSet")) (ELit (LString "insertInPlace")))) (ETuple (ELit (LString "deque")) (EListLit (ELit (LString "Deque")) (ELit (LString "pushBack")))) (ETuple (ELit (LString "heap")) (EListLit (ELit (LString "Heap")) (ELit (LString "push")))) (ETuple (ELit (LString "keyed_heap")) (EListLit (ELit (LString "KeyedHeap")) (ELit (LString "insert")))) (ETuple (ELit (LString "non_empty")) (EListLit (ELit (LString "NonEmpty")) (ELit (LString "singleton")))) (ETuple (ELit (LString "seq")) (EListLit (ELit (LString "Seq")) (ELit (LString "unfold")))) (ETuple (ELit (LString "graph")) (EListLit (ELit (LString "topologicalSort")))))))) (ERecordCreate "ModuleGroup" ((fa "title" (ELit (LString "Files and directories"))) (fa "note" (ELit (LString ""))) (fa "modules" (EListLit (ETuple (ELit (LString "fs")) (EListLit (ELit (LString "walkFiles")))) (ETuple (ELit (LString "path")) (EListLit (ELit (LString "extname")))) (ETuple (ELit (LString "temp")) (EListLit (ELit (LString "withFileIn")))) (ETuple (ELit (LString "file")) (EListLit (ELit (LString "withReader")))) (ETuple (ELit (LString "file_mode")) (EListLit (ELit (LString "isPrivateMode")))) (ETuple (ELit (LString "io_error")) (EListLit (ELit (LString "Kind(..)")) (ELit (LString "IoError")))))))) (ERecordCreate "ModuleGroup" ((fa "title" (ELit (LString "Command-line programs and processes"))) (fa "note" (ELit (LString ""))) (fa "modules" (EListLit (ETuple (ELit (LString "args")) (EListLit (ELit (LString "spec")) (ELit (LString "parse")))) (ETuple (ELit (LString "env")) (EListLit (ELit (LString "getOr")))) (ETuple (ELit (LString "io")) (EListLit (ELit (LString "eprintln")))) (ETuple (ELit (LString "log")) (EListLit (ELit (LString "Logger")) (ELit (LString "info")))) (ETuple (ELit (LString "term")) (EListLit (ELit (LString "colorEnabled")))) (ETuple (ELit (LString "term.style")) (EListLit (ELit (LString "paint")))) (ETuple (ELit (LString "process")) (EListLit (ELit (LString "run")))) (ETuple (ELit (LString "signal")) (EListLit (ELit (LString "withCancel")))))))) (ERecordCreate "ModuleGroup" ((fa "title" (ELit (LString "Data formats"))) (fa "note" (ELit (LString ""))) (fa "modules" (EListLit (ETuple (ELit (LString "json")) (EListLit (ELit (LString "Json(..)")) (ELit (LString "parse")))) (ETuple (ELit (LString "json.decoder")) (EListLit (ELit (LString "Decoder")) (ELit (LString "field")))) (ETuple (ELit (LString "json.encoder")) (EListLit (ELit (LString "object")))) (ETuple (ELit (LString "csv")) (EListLit (ELit (LString "parse")))) (ETuple (ELit (LString "toml")) (EListLit (ELit (LString "parse")))) (ETuple (ELit (LString "validation")) (EListLit (ELit (LString "Validation(..)")) (ELit (LString "toResult")))))))) (ERecordCreate "ModuleGroup" ((fa "title" (ELit (LString "Numbers"))) (fa "note" (ELit (LString ""))) (fa "modules" (EListLit (ETuple (ELit (LString "int")) (EListLit (ELit (LString "gcd")))) (ETuple (ELit (LString "float")) (EListLit (ELit (LString "toFixed")))) (ETuple (ELit (LString "math")) (EListLit (ELit (LString "median")))) (ETuple (ELit (LString "random")) (EListLit (ELit (LString "shuffle")))) (ETuple (ELit (LString "random.generator")) (EListLit (ELit (LString "fromSeed")))) (ETuple (ELit (LString "u8")) (EListLit (ELit (LString "truncate")))) (ETuple (ELit (LString "u16")) (EListLit (ELit (LString "truncate")))) (ETuple (ELit (LString "u32")) (EListLit (ELit (LString "truncate")))) (ETuple (ELit (LString "u64")) (EListLit (ELit (LString "truncate")))) (ETuple (ELit (LString "i32")) (EListLit (ELit (LString "truncate")))) (ETuple (ELit (LString "i64")) (EListLit (ELit (LString "toBits")))))))) (ERecordCreate "ModuleGroup" ((fa "title" (ELit (LString "Dates and times"))) (fa "note" (ELit (LString ""))) (fa "modules" (EListLit (ETuple (ELit (LString "time")) (EListLit (ELit (LString "now")))) (ETuple (ELit (LString "time.date")) (EListLit (ELit (LString "Date")) (ELit (LString "parseIso")))) (ETuple (ELit (LString "time.time_of_day")) (EListLit (ELit (LString "TimeOfDay")) (ELit (LString "fromHms")))) (ETuple (ELit (LString "time.date_time")) (EListLit (ELit (LString "DateTime")) (ELit (LString "parseIso")))) (ETuple (ELit (LString "time.offset")) (EListLit (ELit (LString "Offset")) (ELit (LString "fromMinutes")))) (ETuple (ELit (LString "time.duration")) (EListLit (ELit (LString "Duration")) (ELit (LString "seconds")))) (ETuple (ELit (LString "time.instant")) (EListLit (ELit (LString "elapsed")))))))) (ERecordCreate "ModuleGroup" ((fa "title" (ELit (LString "Concurrency"))) (fa "note" (ELit (LString ""))) (fa "modules" (EListLit (ETuple (ELit (LString "async")) (EListLit (ELit (LString "Async")) (ELit (LString "concurrent")))) (ETuple (ELit (LString "async.scope")) (EListLit (ELit (LString "scope")) (ELit (LString "spawn")))) (ETuple (ELit (LString "async.channel")) (EListLit (ELit (LString "Channel")) (ELit (LString "send")))) (ETuple (ELit (LString "async.task")) (EListLit (ELit (LString "join")))) (ETuple (ELit (LString "async.cancel_token")) (EListLit (ELit (LString "CancelToken")) (ELit (LString "cancel")))) (ETuple (ELit (LString "async.deadline")) (EListLit (ELit (LString "Deadline")) (ELit (LString "after")))) (ETuple (ELit (LString "process_async")) (EListLit (ELit (LString "startUntil")))) (ETuple (ELit (LString "stdio_async")) (EListLit (ELit (LString "readUntil")))))))) (ERecordCreate "ModuleGroup" ((fa "title" (ELit (LString "Network"))) (fa "note" (ELit (LString ""))) (fa "modules" (EListLit (ETuple (ELit (LString "http")) (EListLit (ELit (LString "Request")) (ELit (LString "parseRequest")))) (ETuple (ELit (LString "net")) (EListLit (ELit (LString "connect")))) (ETuple (ELit (LString "net_async")) (EListLit (ELit (LString "serve")))) (ETuple (ELit (LString "net.ip_addr")) (EListLit (ELit (LString "IpAddr")) (ELit (LString "isPrivate")))) (ETuple (ELit (LString "net.ip_prefix")) (EListLit (ELit (LString "IpPrefix")) (ELit (LString "contains")))) (ETuple (ELit (LString "net.socket_addr")) (EListLit (ELit (LString "SocketAddr")) (ELit (LString "parse")))))))) (ERecordCreate "ModuleGroup" ((fa "title" (ELit (LString "Testing"))) (fa "note" (ELit (LString ""))) (fa "modules" (EListLit (ETuple (ELit (LString "test")) (EListLit (ELit (LString "expectEqual")))) (ETuple (ELit (LString "benchmark")) (EListLit (ELit (LString "run")))))))) (ERecordCreate "ModuleGroup" ((fa "title" (ELit (LString "Bytes, encodings and hashes"))) (fa "note" (ELit (LString ""))) (fa "modules" (EListLit (ETuple (ELit (LString "bytes")) (EListLit (ELit (LString "Bytes")) (ELit (LString "encodeUtf8")))) (ETuple (ELit (LString "mut_bytes")) (EListLit (ELit (LString "MutBytes")) (ELit (LString "setInPlace")))) (ETuple (ELit (LString "byte_builder")) (EListLit (ELit (LString "Builder")) (ELit (LString "buildBytes")))) (ETuple (ELit (LString "byte_parser")) (EListLit (ELit (LString "ByteParser")) (ELit (LString "run")))) (ETuple (ELit (LString "hex")) (EListLit (ELit (LString "encode")))) (ETuple (ELit (LString "base64")) (EListLit (ELit (LString "encode")))) (ETuple (ELit (LString "base32")) (EListLit (ELit (LString "encode")))) (ETuple (ELit (LString "percent")) (EListLit (ELit (LString "encodeString")))) (ETuple (ELit (LString "crypto.sha256")) (EListLit (ELit (LString "digest")))) (ETuple (ELit (LString "crypto.sha256_fast")) (EListLit (ELit (LString "digest")))) (ETuple (ELit (LString "crypto.hmac")) (EListLit (ELit (LString "sha256")))) (ETuple (ELit (LString "crypto.sha1")) (EListLit (ELit (LString "digest")))) (ETuple (ELit (LString "checksum.crc32")) (EListLit (ELit (LString "digest")))) (ETuple (ELit (LString "checksum.crc32c")) (EListLit (ELit (LString "digest")))))))) (ERecordCreate "ModuleGroup" ((fa "title" (EVar "supportTitle")) (fa "note" (EVar "supportNote")) (fa "modules" (EListLit (ETuple (ELit (LString "fs_host")) (EListLit)) (ETuple (ELit (LString "env_host")) (EListLit)) (ETuple (ELit (LString "grapheme_data")) (EListLit)) (ETuple (ELit (LString "checksum.crc_table")) (EListLit (ELit (LString "CrcTable")) (ELit (LString "fromPolynomial")))) (ETuple (ELit (LString "test_process")) (EListLit (ELit (LString "expectSpawnOk"))))))))))
(DTypeSig false "supportNote" (TyCon "String"))
(DFunDef false "supportNote" () (ELit (LString "These were written for the library itself and its tests. Programs rarely import one.")))
(DTypeSig true "membersShown" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "membersShown" ((PVar "name")) (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EVar "moduleGroups") (EApp (EVar "flatMap") (ELam ((PVar "g")) (EFieldAccess (EVar "g") "modules")))) (EApp (EVar "find") (ELam ((PTuple (PVar "m") PWild)) (EBinOp "==" (EVar "m") (EVar "name"))))) (EApp (EVar "map") (EVar "snd"))))
(DTypeSig true "isSupport" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isSupport" ((PVar "name")) (EBinOp "|>" (EBinOp "|>" (EVar "moduleGroups") (EApp (EVar "filter") (ELam ((PVar "g")) (EBinOp "==" (EFieldAccess (EVar "g") "title") (EVar "supportTitle"))))) (EApp (EVar "any") (ELam ((PVar "g")) (EApp (EApp (EVar "any") (ELam ((PTuple (PVar "m") PWild)) (EBinOp "==" (EVar "m") (EVar "name")))) (EFieldAccess (EVar "g") "modules"))))))
(DTypeSig true "importNotes" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "importNotes" ((PVar "name")) (EBlock (DoLet false false (PVar "support") (ELit (LString "This is a support module, written for the library itself and its tests."))) (DoExpr (EMatch (EApp (EVar "membersShown") (EVar "name")) (arm (PCon "Some" (PAs "shown" (PCons PWild PWild))) () (EBinOp "++" (EIf (EApp (EVar "isSupport") (EVar "name")) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "support"))) (ELit (LString " Programs rarely import it.")))) (EListLit)) (EListLit (ELit (LString "Import it in either form:")) (EApp (EApp (EVar "importForms") (EVar "name")) (EVar "shown"))))) (arm PWild () (EIf (EApp (EVar "isSupport") (EVar "name")) (EListLit (EVar "support")) (EListLit)))))))
(DTypeSig false "importForms" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))))
(DFunDef false "importForms" ((PVar "name") (PVar "shown")) (EBlock (DoLet false false (PVar "whole") (EBinOp "++" (EBinOp "++" (ELit (LString "import ")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "")))) (DoLet false false (PVar "picked") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "import ")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ".{"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString ", "))) (EVar "shown")))) (ELit (LString "}")))) (DoLet false false (PVar "member") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EBinOp "|>" (EApp (EVar "last") (EVar "shown")) (EApp (EVar "map") (EVar "withoutConstructors"))))) (DoLet false false (PVar "width") (EApp (EApp (EVar "max") (EApp (EVar "stringLength") (EVar "whole"))) (EApp (EVar "stringLength") (EVar "picked")))) (DoLet false true (PVar "row") (ELam ((PTuple (PVar "written") (PVar "use"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "padRight") (EVar "width")) (ELit (LChar " "))) (EVar "written")))) (ELit (LString "  -- "))) (EApp (EVar "$core.display") (EVar "use"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "join") (ELit (LString "\n"))) (EBinOp "++" (EBinOp "++" (EListLit (ELit (LString "```"))) (EApp (EApp (EVar "map") (EVar "row")) (EListLit (ETuple (EVar "whole") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "moduleQualifier") (EVar "name")))) (ELit (LString "."))) (EApp (EVar "$core.display") (EVar "member"))) (ELit (LString "")))) (ETuple (EVar "picked") (EVar "member"))))) (EListLit (ELit (LString "```"))))))))
(DTypeSig false "withoutConstructors" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "withoutConstructors" ((PVar "member")) (EApp (EApp (EVar "optionOr") (EVar "member")) (EApp (EApp (EVar "stripSuffix") (ELit (LString "(..)"))) (EVar "member"))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "import_qualifier") ((mem "moduleQualifier" false))))
(DUse false (UseGroup ("list") ((mem "last" false))))
(DUse false (UseGroup ("string") ((mem "join" false) (mem "padRight" false) (mem "stripSuffix" false))))
(DData Public "ModuleGroup" () ((variant "ModuleGroup" (ConNamed (field "title" (TyCon "String")) (field "note" (TyCon "String")) (field "modules" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))) ())
(DTypeSig false "supportTitle" (TyCon "String"))
(DFunDef false "supportTitle" () (ELit (LString "Support modules")))
(DTypeSig true "ungroupedTitle" (TyCon "String"))
(DFunDef false "ungroupedTitle" () (ELit (LString "Other modules")))
(DTypeSig true "moduleGroups" (TyApp (TyCon "List") (TyCon "ModuleGroup")))
(DFunDef false "moduleGroups" () (EListLit (ERecordCreate "ModuleGroup" ((fa "title" (ELit (LString "Always in scope"))) (fa "note" (ELit (LString "Every file can use these names without an import."))) (fa "modules" (EListLit (ETuple (ELit (LString "core")) (EListLit)) (ETuple (ELit (LString "runtime")) (EListLit)))))) (ERecordCreate "ModuleGroup" ((fa "title" (ELit (LString "Text"))) (fa "note" (ELit (LString ""))) (fa "modules" (EListLit (ETuple (ELit (LString "string")) (EListLit (ELit (LString "split")))) (ETuple (ELit (LString "char")) (EListLit (ELit (LString "isDigit")))) (ETuple (ELit (LString "regex")) (EListLit (ELit (LString "compile")) (ELit (LString "isMatch")))) (ETuple (ELit (LString "parser")) (EListLit (ELit (LString "Parser")) (ELit (LString "run")))) (ETuple (ELit (LString "grapheme")) (EListLit (ELit (LString "boundaries")))) (ETuple (ELit (LString "diff")) (EListLit (ELit (LString "unified")))))))) (ERecordCreate "ModuleGroup" ((fa "title" (ELit (LString "Collections"))) (fa "note" (ELit (LString ""))) (fa "modules" (EListLit (ETuple (ELit (LString "list")) (EListLit (ELit (LString "unique")))) (ETuple (ELit (LString "map")) (EListLit (ELit (LString "Map")) (ELit (LString "insert")))) (ETuple (ELit (LString "set")) (EListLit (ELit (LString "Set")) (ELit (LString "insert")))) (ETuple (ELit (LString "array")) (EListLit (ELit (LString "sort")))) (ETuple (ELit (LString "vector")) (EListLit (ELit (LString "Vector")) (ELit (LString "pushInPlace")))) (ETuple (ELit (LString "hash_map")) (EListLit (ELit (LString "HashMap")) (ELit (LString "insertInPlace")))) (ETuple (ELit (LString "hash_set")) (EListLit (ELit (LString "HashSet")) (ELit (LString "insertInPlace")))) (ETuple (ELit (LString "deque")) (EListLit (ELit (LString "Deque")) (ELit (LString "pushBack")))) (ETuple (ELit (LString "heap")) (EListLit (ELit (LString "Heap")) (ELit (LString "push")))) (ETuple (ELit (LString "keyed_heap")) (EListLit (ELit (LString "KeyedHeap")) (ELit (LString "insert")))) (ETuple (ELit (LString "non_empty")) (EListLit (ELit (LString "NonEmpty")) (ELit (LString "singleton")))) (ETuple (ELit (LString "seq")) (EListLit (ELit (LString "Seq")) (ELit (LString "unfold")))) (ETuple (ELit (LString "graph")) (EListLit (ELit (LString "topologicalSort")))))))) (ERecordCreate "ModuleGroup" ((fa "title" (ELit (LString "Files and directories"))) (fa "note" (ELit (LString ""))) (fa "modules" (EListLit (ETuple (ELit (LString "fs")) (EListLit (ELit (LString "walkFiles")))) (ETuple (ELit (LString "path")) (EListLit (ELit (LString "extname")))) (ETuple (ELit (LString "temp")) (EListLit (ELit (LString "withFileIn")))) (ETuple (ELit (LString "file")) (EListLit (ELit (LString "withReader")))) (ETuple (ELit (LString "file_mode")) (EListLit (ELit (LString "isPrivateMode")))) (ETuple (ELit (LString "io_error")) (EListLit (ELit (LString "Kind(..)")) (ELit (LString "IoError")))))))) (ERecordCreate "ModuleGroup" ((fa "title" (ELit (LString "Command-line programs and processes"))) (fa "note" (ELit (LString ""))) (fa "modules" (EListLit (ETuple (ELit (LString "args")) (EListLit (ELit (LString "spec")) (ELit (LString "parse")))) (ETuple (ELit (LString "env")) (EListLit (ELit (LString "getOr")))) (ETuple (ELit (LString "io")) (EListLit (ELit (LString "eprintln")))) (ETuple (ELit (LString "log")) (EListLit (ELit (LString "Logger")) (ELit (LString "info")))) (ETuple (ELit (LString "term")) (EListLit (ELit (LString "colorEnabled")))) (ETuple (ELit (LString "term.style")) (EListLit (ELit (LString "paint")))) (ETuple (ELit (LString "process")) (EListLit (ELit (LString "run")))) (ETuple (ELit (LString "signal")) (EListLit (ELit (LString "withCancel")))))))) (ERecordCreate "ModuleGroup" ((fa "title" (ELit (LString "Data formats"))) (fa "note" (ELit (LString ""))) (fa "modules" (EListLit (ETuple (ELit (LString "json")) (EListLit (ELit (LString "Json(..)")) (ELit (LString "parse")))) (ETuple (ELit (LString "json.decoder")) (EListLit (ELit (LString "Decoder")) (ELit (LString "field")))) (ETuple (ELit (LString "json.encoder")) (EListLit (ELit (LString "object")))) (ETuple (ELit (LString "csv")) (EListLit (ELit (LString "parse")))) (ETuple (ELit (LString "toml")) (EListLit (ELit (LString "parse")))) (ETuple (ELit (LString "validation")) (EListLit (ELit (LString "Validation(..)")) (ELit (LString "toResult")))))))) (ERecordCreate "ModuleGroup" ((fa "title" (ELit (LString "Numbers"))) (fa "note" (ELit (LString ""))) (fa "modules" (EListLit (ETuple (ELit (LString "int")) (EListLit (ELit (LString "gcd")))) (ETuple (ELit (LString "float")) (EListLit (ELit (LString "toFixed")))) (ETuple (ELit (LString "math")) (EListLit (ELit (LString "median")))) (ETuple (ELit (LString "random")) (EListLit (ELit (LString "shuffle")))) (ETuple (ELit (LString "random.generator")) (EListLit (ELit (LString "fromSeed")))) (ETuple (ELit (LString "u8")) (EListLit (ELit (LString "truncate")))) (ETuple (ELit (LString "u16")) (EListLit (ELit (LString "truncate")))) (ETuple (ELit (LString "u32")) (EListLit (ELit (LString "truncate")))) (ETuple (ELit (LString "u64")) (EListLit (ELit (LString "truncate")))) (ETuple (ELit (LString "i32")) (EListLit (ELit (LString "truncate")))) (ETuple (ELit (LString "i64")) (EListLit (ELit (LString "toBits")))))))) (ERecordCreate "ModuleGroup" ((fa "title" (ELit (LString "Dates and times"))) (fa "note" (ELit (LString ""))) (fa "modules" (EListLit (ETuple (ELit (LString "time")) (EListLit (ELit (LString "now")))) (ETuple (ELit (LString "time.date")) (EListLit (ELit (LString "Date")) (ELit (LString "parseIso")))) (ETuple (ELit (LString "time.time_of_day")) (EListLit (ELit (LString "TimeOfDay")) (ELit (LString "fromHms")))) (ETuple (ELit (LString "time.date_time")) (EListLit (ELit (LString "DateTime")) (ELit (LString "parseIso")))) (ETuple (ELit (LString "time.offset")) (EListLit (ELit (LString "Offset")) (ELit (LString "fromMinutes")))) (ETuple (ELit (LString "time.duration")) (EListLit (ELit (LString "Duration")) (ELit (LString "seconds")))) (ETuple (ELit (LString "time.instant")) (EListLit (ELit (LString "elapsed")))))))) (ERecordCreate "ModuleGroup" ((fa "title" (ELit (LString "Concurrency"))) (fa "note" (ELit (LString ""))) (fa "modules" (EListLit (ETuple (ELit (LString "async")) (EListLit (ELit (LString "Async")) (ELit (LString "concurrent")))) (ETuple (ELit (LString "async.scope")) (EListLit (ELit (LString "scope")) (ELit (LString "spawn")))) (ETuple (ELit (LString "async.channel")) (EListLit (ELit (LString "Channel")) (ELit (LString "send")))) (ETuple (ELit (LString "async.task")) (EListLit (ELit (LString "join")))) (ETuple (ELit (LString "async.cancel_token")) (EListLit (ELit (LString "CancelToken")) (ELit (LString "cancel")))) (ETuple (ELit (LString "async.deadline")) (EListLit (ELit (LString "Deadline")) (ELit (LString "after")))) (ETuple (ELit (LString "process_async")) (EListLit (ELit (LString "startUntil")))) (ETuple (ELit (LString "stdio_async")) (EListLit (ELit (LString "readUntil")))))))) (ERecordCreate "ModuleGroup" ((fa "title" (ELit (LString "Network"))) (fa "note" (ELit (LString ""))) (fa "modules" (EListLit (ETuple (ELit (LString "http")) (EListLit (ELit (LString "Request")) (ELit (LString "parseRequest")))) (ETuple (ELit (LString "net")) (EListLit (ELit (LString "connect")))) (ETuple (ELit (LString "net_async")) (EListLit (ELit (LString "serve")))) (ETuple (ELit (LString "net.ip_addr")) (EListLit (ELit (LString "IpAddr")) (ELit (LString "isPrivate")))) (ETuple (ELit (LString "net.ip_prefix")) (EListLit (ELit (LString "IpPrefix")) (ELit (LString "contains")))) (ETuple (ELit (LString "net.socket_addr")) (EListLit (ELit (LString "SocketAddr")) (ELit (LString "parse")))))))) (ERecordCreate "ModuleGroup" ((fa "title" (ELit (LString "Testing"))) (fa "note" (ELit (LString ""))) (fa "modules" (EListLit (ETuple (ELit (LString "test")) (EListLit (ELit (LString "expectEqual")))) (ETuple (ELit (LString "benchmark")) (EListLit (ELit (LString "run")))))))) (ERecordCreate "ModuleGroup" ((fa "title" (ELit (LString "Bytes, encodings and hashes"))) (fa "note" (ELit (LString ""))) (fa "modules" (EListLit (ETuple (ELit (LString "bytes")) (EListLit (ELit (LString "Bytes")) (ELit (LString "encodeUtf8")))) (ETuple (ELit (LString "mut_bytes")) (EListLit (ELit (LString "MutBytes")) (ELit (LString "setInPlace")))) (ETuple (ELit (LString "byte_builder")) (EListLit (ELit (LString "Builder")) (ELit (LString "buildBytes")))) (ETuple (ELit (LString "byte_parser")) (EListLit (ELit (LString "ByteParser")) (ELit (LString "run")))) (ETuple (ELit (LString "hex")) (EListLit (ELit (LString "encode")))) (ETuple (ELit (LString "base64")) (EListLit (ELit (LString "encode")))) (ETuple (ELit (LString "base32")) (EListLit (ELit (LString "encode")))) (ETuple (ELit (LString "percent")) (EListLit (ELit (LString "encodeString")))) (ETuple (ELit (LString "crypto.sha256")) (EListLit (ELit (LString "digest")))) (ETuple (ELit (LString "crypto.sha256_fast")) (EListLit (ELit (LString "digest")))) (ETuple (ELit (LString "crypto.hmac")) (EListLit (ELit (LString "sha256")))) (ETuple (ELit (LString "crypto.sha1")) (EListLit (ELit (LString "digest")))) (ETuple (ELit (LString "checksum.crc32")) (EListLit (ELit (LString "digest")))) (ETuple (ELit (LString "checksum.crc32c")) (EListLit (ELit (LString "digest")))))))) (ERecordCreate "ModuleGroup" ((fa "title" (EVar "supportTitle")) (fa "note" (EVar "supportNote")) (fa "modules" (EListLit (ETuple (ELit (LString "fs_host")) (EListLit)) (ETuple (ELit (LString "env_host")) (EListLit)) (ETuple (ELit (LString "grapheme_data")) (EListLit)) (ETuple (ELit (LString "checksum.crc_table")) (EListLit (ELit (LString "CrcTable")) (ELit (LString "fromPolynomial")))) (ETuple (ELit (LString "test_process")) (EListLit (ELit (LString "expectSpawnOk"))))))))))
(DTypeSig false "supportNote" (TyCon "String"))
(DFunDef false "supportNote" () (ELit (LString "These were written for the library itself and its tests. Programs rarely import one.")))
(DTypeSig true "membersShown" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "membersShown" ((PVar "name")) (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EVar "moduleGroups") (EApp (EDictApp "flatMap") (ELam ((PVar "g")) (EFieldAccess (EVar "g") "modules")))) (EApp (EDictApp "find") (ELam ((PTuple (PVar "m") PWild)) (EBinOp "==" (EVar "m") (EVar "name"))))) (EApp (EMethodRef "map") (EVar "snd"))))
(DTypeSig true "isSupport" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isSupport" ((PVar "name")) (EBinOp "|>" (EBinOp "|>" (EVar "moduleGroups") (EApp (EMethodRef "filter") (ELam ((PVar "g")) (EBinOp "==" (EFieldAccess (EVar "g") "title") (EVar "supportTitle"))))) (EApp (EDictApp "any") (ELam ((PVar "g")) (EApp (EApp (EDictApp "any") (ELam ((PTuple (PVar "m") PWild)) (EBinOp "==" (EVar "m") (EVar "name")))) (EFieldAccess (EVar "g") "modules"))))))
(DTypeSig true "importNotes" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "importNotes" ((PVar "name")) (EBlock (DoLet false false (PVar "support") (ELit (LString "This is a support module, written for the library itself and its tests."))) (DoExpr (EMatch (EApp (EVar "membersShown") (EVar "name")) (arm (PCon "Some" (PAs "shown" (PCons PWild PWild))) () (EBinOp "++" (EIf (EApp (EVar "isSupport") (EVar "name")) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "support"))) (ELit (LString " Programs rarely import it.")))) (EListLit)) (EListLit (ELit (LString "Import it in either form:")) (EApp (EApp (EVar "importForms") (EVar "name")) (EVar "shown"))))) (arm PWild () (EIf (EApp (EVar "isSupport") (EVar "name")) (EListLit (EVar "support")) (EListLit)))))))
(DTypeSig false "importForms" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))))
(DFunDef false "importForms" ((PVar "name") (PVar "shown")) (EBlock (DoLet false false (PVar "whole") (EBinOp "++" (EBinOp "++" (ELit (LString "import ")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "")))) (DoLet false false (PVar "picked") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "import ")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ".{"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString ", "))) (EVar "shown")))) (ELit (LString "}")))) (DoLet false false (PVar "member") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EBinOp "|>" (EApp (EVar "last") (EVar "shown")) (EApp (EMethodRef "map") (EVar "withoutConstructors"))))) (DoLet false false (PVar "width") (EApp (EApp (EMethodRef "max") (EApp (EVar "stringLength") (EVar "whole"))) (EApp (EVar "stringLength") (EVar "picked")))) (DoLet false true (PVar "row") (ELam ((PTuple (PVar "written") (PVar "use"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "padRight") (EVar "width")) (ELit (LChar " "))) (EVar "written")))) (ELit (LString "  -- "))) (EApp (EVar "$core.display") (EVar "use"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "join") (ELit (LString "\n"))) (EBinOp "++" (EBinOp "++" (EListLit (ELit (LString "```"))) (EApp (EApp (EMethodRef "map") (EVar "row")) (EListLit (ETuple (EVar "whole") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "moduleQualifier") (EVar "name")))) (ELit (LString "."))) (EApp (EVar "$core.display") (EVar "member"))) (ELit (LString "")))) (ETuple (EVar "picked") (EVar "member"))))) (EListLit (ELit (LString "```"))))))))
(DTypeSig false "withoutConstructors" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "withoutConstructors" ((PVar "member")) (EApp (EApp (EVar "optionOr") (EVar "member")) (EApp (EApp (EVar "stripSuffix") (ELit (LString "(..)"))) (EVar "member"))))
