# META
source_lines=565
stages=DESUGAR,MARK
# SOURCE
-- What other languages call the names of this prelude and library.
--
-- Agents reach for the names of the languages they were trained on.  `resolve`
-- answers a name written in a program from these tables, ahead of any
-- edit-distance guess: an exact foreign name is better evidence than a near
-- spelling.  `medaka doc` publishes the same rows in the library inventory, so a
-- search for `nub` finds `list.unique`.  A row is data and is written once, here.

import string.{capitalize, split}

-- The Haskell names Medaka deliberately renamed, one table per namespace.
export
haskellTypeAliases : List (String, String)
haskellTypeAliases = [
  ("Functor", "Mappable"),
  ("Monad", "Thenable"),
  ("Maybe", "Option"),
  ("Either", "Result"),
]

export
haskellValueAliases : List (String, String)
haskellValueAliases = [
  ("fmap", "map"),
  ("return", "pure"),
  ("show", "debug"),
  ("mappend", "append"),
  ("mempty", "empty"),
  ("foldr", "foldRight"),
  ("foldl", "fold"),
  ("foldl'", "fold"),
  ("foldM", "foldThen"),
  ("foldlM", "foldThen"),
  ("liftA2", "map2"),
  ("liftM2", "map2"),
  ("concatMap", "flatMap"),
  ("concat", "flat"),
  ("mapM_", "each"),
  ("forM_", "each"),
  ("traverse_", "each"),
  ("fromMaybe", "optionOr"),
  ("isJust", "isSome"),
  ("isNothing", "isNone"),
  ("print", "println"),
  ("error", "panic"),
  ("undefined", "panic"),
  ("id", "identity"),
  ("null", "isEmpty"),
  ("maybe", "option"),
  ("either", "result"),
  ("isLeft", "isErr"),
  ("isRight", "isOk"),
  ("fromJust", "optionOrPanic"),
  ("mapM", "traverse"),
  ("forM", "traverse"),
  ("even", "isEven"),
  ("odd", "isOdd"),
  ("ord", "charCode"),
  ("chr", "charFromCode"),
  ("fromIntegral", "intToFloat"),
  ("ceiling", "ceil"),
  ("exitWith", "exit"),
  ("getLine", "readLine"),
  ("getContents", "readAll"),
  ("getArgs", "args"),
  ("maybeToList", "toList"),
]

-- A prelude value as Python, JavaScript, Rust, Scala, Elm, OCaml or the shell names
-- it, or under the name `validation` gives its own conversion of that shape.
-- The answer is the bare did-you-mean: no one language owns these names.
export
foreignValueAliases : List (String, String)
foreignValueAliases = [
  ("len", "length"),
  ("strlen", "stringLength"),
  ("str", "display"),
  ("toString", "display"),
  ("input", "readLine"),
  ("puts", "println"),
  ("echo", "println"),
  ("die", "panic"),
  ("environ", "environment"),
  ("flatten", "flat"),
  ("foldLeft", "fold"),
  ("fold_left", "fold"),
  ("contains", "elem"),
  ("member", "elem"),
  ("mem", "elem"),
  ("exists", "any"),
  ("every", "all"),
  ("forAll", "all"),
  ("for_all", "all"),
  ("iter", "each"),
  ("concat_map", "flatMap"),
  ("find_opt", "find"),
  ("cmp", "compare"),
  ("repr", "debug"),
  ("to_string", "display"),
  ("string_of_int", "intToString"),
  ("string_of_float", "floatToString"),
  ("float_of_int", "intToFloat"),
  ("int_of_float", "floatToInt"),
  ("print_endline", "println"),
  ("print_string", "putStr"),
  ("failwith", "panic"),
  ("lookupEnv", "getEnv"),
  ("fromCharCode", "charFromCode"),
  ("is_ok", "isOk"),
  ("ok_or", "okOr"),
  ("mapLeft", "mapErr"),
  ("unwrap_or_else", "optionOrElse"),
  ("unwrapOrElse", "optionOrElse"),
  ("unwrap", "optionOrPanic"),
  ("unwrapOr", "optionOr"),
  ("unwrap_or", "optionOr"),
  ("getOrElse", "optionOr"),
  ("withDefault", "optionOr"),
  ("toResult", "okOr"),
  ("fromResult", "toOption"),
  ("optionToList", "toList"),
  ("true", "True"),
  ("false", "False"),
]

-- The same for a type of the prelude.
export
foreignTypeAliases : List (String, String)
foreignTypeAliases = [
  ("Integer", "Int"),
  ("Double", "Float"),
  ("Boolean", "Bool"),
  ("Str", "String"),
  ("Text", "String"),
]

-- A type of the language under the lower-case name another language gives it, and what
-- to write for it.  A lower-case name in a type is a type variable, so a row speaks
-- only where such a variable is an error.
lowerTypes : List (String, String)
lowerTypes = [
  ("int", "`Int`"),
  ("integer", "`Int`"),
  ("long", "`Int`"),
  ("isize", "`Int`"),
  ("usize", "`Int`"),
  ("number", "`Int`, or `Float` for one with a fraction"),
  ("i32", "`Int`, or `I32` for exactly 32 bits"),
  ("i64", "`Int`, or `I64` for exactly 64 bits"),
  ("u8", "`U8`"),
  ("byte", "`U8`"),
  ("u16", "`U16`"),
  ("u32", "`U32`"),
  ("u64", "`U64`"),
  ("float", "`Float`"),
  ("double", "`Float`"),
  ("f32", "`Float`"),
  ("f64", "`Float`"),
  ("string", "`String`"),
  ("str", "`String`"),
  ("bool", "`Bool`"),
  ("boolean", "`Bool`"),
  ("char", "`Char`"),
  ("unit", "`Unit`"),
  ("void", "`Unit`"),
]

{- | What to write for the type variable [name], where it is spelled as a type of
   another language. -}
export
lowerTypeHelp : String -> Option String
lowerTypeHelp name =
  find (row => fst row == name) lowerTypes
    |> map (row =>
      "a lowercase name in a type is a type variable, and the type is \{snd row}")

-- An interface of the prelude under the name another language gives it.
export
interfaceAliases : List (String, String)
interfaceAliases = [
  ("Show", "Debug"),
  ("Functor", "Mappable"),
  ("Monad", "Thenable"),
  ("PartialEq", "Eq"),
  ("PartialOrd", "Ord"),
  ("Hash", "Hashable"),
]

-- A value another language's library has under one name and this one has under
-- another, in a module rather than the prelude: the name written, the library's
-- name, and the modules it is meant in.  A row answers only where one of those
-- modules exports the library's name, and the answer names that module: a
-- module that exports the same name for another type (`parse` of `json`) is not
-- what the writer of `parseInt` was after.
export
libraryRenames : List (String, (String, List String))
libraryRenames = [
  ("isAlpha", ("isAlphaAscii", ["char"])),
  ("isalpha", ("isAlphaAscii", ["char"])),
  ("isLetter", ("isAlphaAscii", ["char"])),
  ("isAlphabetic", ("isAlphaAscii", ["char"])),
  ("isAlphaNum", ("isAlphaNumAscii", ["char"])),
  ("isAlnum", ("isAlphaNumAscii", ["char"])),
  ("isalnum", ("isAlphaNumAscii", ["char"])),
  ("isAlphanumeric", ("isAlphaNumAscii", ["char"])),
  ("isAlphaNumeric", ("isAlphaNumAscii", ["char"])),
  ("isLetterOrDigit", ("isAlphaNumAscii", ["char"])),
  ("isNumeric", ("isDigit", ["char"])),
  ("isWhitespace", ("isSpace", ["char"])),
  ("isUpper", ("isUpperAscii", ["char"])),
  ("isupper", ("isUpperAscii", ["char"])),
  ("isLower", ("isLowerAscii", ["char"])),
  ("islower", ("isLowerAscii", ["char"])),
  ("isPunctuation", ("isPunctAscii", ["char"])),
  ("isPunct", ("isPunctAscii", ["char"])),
  ("isdigit", ("isDigit", ["char"])),
  ("isspace", ("isSpace", ["char"])),
  ("upper", ("toUpper", ["string"])),
  ("toUpperCase", ("toUpper", ["string"])),
  ("lower", ("toLower", ["string"])),
  ("toLowerCase", ("toLower", ["string"])),
  ("strip", ("trim", ["string"])),
  ("lstrip", ("trimLeft", ["string"])),
  ("trimStart", ("trimLeft", ["string"])),
  ("rstrip", ("trimRight", ["string"])),
  ("trimEnd", ("trimRight", ["string"])),
  ("trim_start", ("trimLeft", ["string"])),
  ("trim_end", ("trimRight", ["string"])),
  ("to_uppercase", ("toUpper", ["string"])),
  ("uppercase", ("toUpper", ["string"])),
  ("to_lowercase", ("toLower", ["string"])),
  ("lowercase", ("toLower", ["string"])),
  ("split_whitespace", ("words", ["string"])),
  ("padStart", ("padLeft", ["string"])),
  ("rjust", ("padLeft", ["string"])),
  ("padEnd", ("padRight", ["string"])),
  ("ljust", ("padRight", ["string"])),
  ("starts_with", ("startsWith", ["string"])),
  ("ends_with", ("endsWith", ["string"])),
  ("startswith", ("startsWith", ["string"])),
  ("isPrefixOf", ("startsWith", ["list", "string"])),
  ("endswith", ("endsWith", ["string"])),
  ("isSuffixOf", ("endsWith", ["list", "string"])),
  ("isInfixOf", ("contains", ["string"])),
  ("includes", ("contains", ["string"])),
  ("substring", ("sliceClamped", ["string"])),
  ("substr", ("sliceClamped", ["string"])),
  ("splitOn", ("split", ["list", "string"])),
  ("splitlines", ("lines", ["string"])),
  ("parseInt", ("parse", ["int"])),
  ("int_of_string", ("parse", ["int"])),
  ("parseFloat", ("parse", ["float"])),
  ("float_of_string", ("parse", ["float"])),
  ("replace", ("replaceAll", ["string"])),
  ("joinWith", ("join", ["string"])),
  ("listDirectory", ("listDir", ["fs"])),
  ("readDir", ("listDir", ["fs"])),
  ("readdir", ("listDir", ["fs"])),
  ("listdir", ("listDir", ["fs"])),
  ("options", ("spawnOptions", ["process"])),
  ("defaultOptions", ("spawnOptions", ["process"])),
  ("defaultSpawnOptions", ("spawnOptions", ["process"])),
  ("getField", ("get", ["json"])),
  ("hd", ("head", ["list"])),
  ("tl", ("tail", ["list"])),
  ("rev", ("reverse", ["list"])),
  ("nth", ("get", ["list"])),
  ("mapi", ("mapWithIndex", ["array", "list"])),
  ("position", ("findIndex", ["array", "list"])),
  ("find_index", ("findIndex", ["array", "list"])),
  ("skip", ("drop", ["list"])),
  ("skipWhile", ("dropWhile", ["list"])),
  ("skip_while", ("dropWhile", ["list"])),
  ("drop_while", ("dropWhile", ["list"])),
  ("take_while", ("takeWhile", ["list"])),
  ("split_at", ("splitAt", ["list"])),
  ("max_by", ("maximumBy", ["list"])),
  ("min_by", ("minimumBy", ["list"])),
  ("maxBy", ("maximumOn", ["list"])),
  ("minBy", ("minimumOn", ["list"])),
  ("sort_by", ("sortBy", ["list"])),
  ("sort_by_key", ("sortOn", ["list"])),
  ("group_by", ("groupBy", ["list"])),
  ("chunk", ("chunks", ["list"])),
  ("chunked", ("chunks", ["list"])),
  ("frequencies", ("tally", ["list"])),
  ("enumerate", ("indexed", ["list"])),
  ("zipWithIndex", ("indexed", ["list"])),
  ("imap", ("mapWithIndex", ["array", "list"])),
  ("sorted", ("sort", ["array", "list"])),
  ("reversed", ("reverse", ["array", "list", "string"])),
  ("uniq", ("unique", ["list"])),
  ("nub", ("unique", ["list"])),
  ("nubBy", ("uniqueBy", ["list"])),
  ("distinct", ("unique", ["list"])),
  ("dedup", ("unique", ["list"])),
  ("catMaybes", ("somes", ["list"])),
  ("mapMaybe", ("filterMap", ["list"])),
  ("lefts", ("errs", ["list"])),
  ("rights", ("oks", ["list"])),
  ("scanl", ("scan", ["list", "seq"])),
  ("scanLeft", ("scan", ["list", "seq"])),
  ("mapAccumL", ("mapAccum", ["list"])),
  ("mapAccumR", ("mapAccumRight", ["list"])),
  ("foldlWithKey", ("foldWithKey", ["map"])),
  ("foldrWithKey", ("foldRightWithKey", ["map"])),
  ("scanr", ("scanRight", ["list"])),
  ("chunksOf", ("chunks", ["list"])),
  ("mod", ("floorMod", ["int"])),
  ("yieldNow", ("yield", ["async"])),
]

export
haskellCtorAliases : List (String, String)
haskellCtorAliases = [
  ("Just", "Some"),
  ("Nothing", "None"),
  ("Left", "Err"),
  ("Right", "Ok"),
  ("LT", "Lt"),
  ("EQ", "Eq"),
  ("GT", "Gt"),
]

-- A constructor as a language other than Haskell names it.
export
foreignCtorAliases : List (String, String)
foreignCtorAliases = [("Less", "Lt"), ("Equal", "Eq"), ("Greater", "Gt")]

-- What other languages call a container's operations, beside what this
-- library calls them.  A row answers only for a module that exports its
-- right-hand name, so one foreign name can have a row per spelling the
-- library uses: `len` is `size` where a module has `size`, and `length` where
-- it has that.
memberAliases : List (String, String)
memberAliases = [
  ("put", "insert"),
  ("add", "insert"),
  ("set", "insert"),
  ("lookup", "get"),
  ("find", "get"),
  ("findWithDefault", "getOr"),
  ("member", "has"),
  ("contains", "has"),
  ("containsKey", "has"),
  ("remove", "delete"),
  ("erase", "delete"),
  ("toList", "entries"),
  ("items", "entries"),
  ("assocs", "entries"),
  ("elems", "values"),
  ("mem", "has"),
  ("length", "size"),
  ("len", "size"),
  ("len", "length"),
  ("size", "length"),
  ("size", "fileSize"),
  ("nth", "get"),
  ("at", "get"),
  ("elemAt", "get"),
  ("indexOf", "elemIndex"),
  ("merge", "union"),
  ("getOrElse", "getOr"),
  ("getOrDefault", "getOr"),
  ("set", "setInPlace"),
  ("fromString", "encodeUtf8"),
  ("encode", "encodeUtf8"),
  ("toString", "decodeUtf8"),
  ("decode", "decodeUtf8"),
  ("loads", "parse"),
  ("fromString", "parse"),
  ("decode", "parse"),
  ("dumps", "render"),
  ("stringify", "render"),
  ("toString", "render"),
  ("encode", "render"),
  ("prettyPrint", "pretty"),
  ("field", "get"),
  ("toInt", "asInt"),
  ("asStr", "asString"),
  ("mkdir", "makeDirAll"),
  ("mkdirs", "makeDirAll"),
  ("makedirs", "makeDirAll"),
  ("copy", "copyFile"),
  ("cp", "copyFile"),
  ("walk", "walkFiles"),
  ("rmtree", "removeTree"),
  ("tempDir", "withTempDir"),
  ("mktemp", "withTempDir"),
  ("exec", "run"),
  ("system", "run"),
  ("call", "run"),
  ("output", "run"),
  ("check_output", "run"),
  ("shell", "run"),
  ("spawn", "start"),
  ("popen", "start"),
  ("kill", "signal"),
  ("ext", "extname"),
  ("isabs", "isAbsolute"),
  ("parent", "dirname"),
  ("name", "basename"),
  ("replace", "replaceAll"),
  ("replace", "replaceFirst"),
  ("mustCompile", "compileOrPanic"),
]

-- A name written against one module for what another module does, possibly under
-- another name: (the module written, the name written) and how it is called here.  A
-- same-named export elsewhere may be another function, or take other arguments, so
-- the answer shows a call.
memberCalls : List ((String, String), String)
memberCalls = [
  (("string", "toInt"), parseIntCall),
  (("string", "parseInt"), parseIntCall),
  (("string", "toFloat"), parseFloatCall),
  (("string", "parseFloat"), parseFloatCall),
  (("json", "getString"), jsonFieldCall "asString" "a `String`"),
  (("json", "getInt"), jsonFieldCall "asInt" "an `Int`"),
  (("json", "getBool"), jsonFieldCall "asBool" "a `Bool`"),
  (("json", "getFloat"), jsonFieldCall "asFloat" "a `Float`"),
  (("fs", "mkfifo"), mkfifoCall),
  (("list", "cartesian"), everyPairCall),
  (("list", "cartesianProduct"), everyPairCall),
  (
    ("async", "spawn"),
    "`Scope.spawn owner task` of `import async.scope` starts a task in the scope `owner`, which `scope (owner => …)` opens",
  ),
]

jsonFieldCall : String -> String -> String
jsonFieldCall reader result =
  "`andThen (Json.get \"name\" j) Json.\{reader}` of `import json` reads \{result} from a field"

mkfifoCall : String
mkfifoCall = "`runCommand \"mkfifo\" [path]` makes a named pipe"

everyPairCall : String
everyPairCall = "`map2 (x y => (x, y)) xs ys` pairs each `x` with each `y`"

-- A name with no module before it for what the library does in another way, and how
-- that is written.
valueCalls : List (String, String)
valueCalls = [
  ("mkfifo", mkfifoCall),
  ("cartesian", everyPairCall),
  ("cartesianProduct", everyPairCall),
]

parseIntCall : String
parseIntCall = "`Int.parse s` of `import int` reads an `Int` from a `String`"

parseFloatCall : String
parseFloatCall =
  "`Float.parse s` of `import float` reads a `Float` from a `String`"

{- | How what the name [written] means in module [mid] is called, when another
   module holds it. -}
export
callElsewhere : String -> String -> Option String
callElsewhere mid written =
  map snd (find (row => fst row == (mid, written)) memberCalls)

{- | How what the name [written], with no module before it, means is called. -}
export
callFor : String -> Option String
callFor written = map snd (find (row => fst row == written) valueCalls)

-- What a name written has that the one suggested for it may not say: (the name
-- written, the one suggested) and the note.
suggestionNotes : List ((String, String), String)
suggestionNotes = [
  (
    ("replace", "replaceAll"),
    "`replaceFirst` replaces the first occurrence alone",
  ),
]

{- | The note on suggesting [sug] for [written]. -}
export
suggestionNote : String -> String -> Option String
suggestionNote written sug =
  map snd (find (row => fst row == (written, sug)) suggestionNotes)

{- | Another language's name for an export of module `mid`, each with the name
   the module would export: the rows that answer a name written against that
   module.  A row holds only where the module exports its right-hand name. -}
export
exportAliases : String -> List (String, String)
exportAliases mid =
  haskellValueAliases
    ++ haskellCtorAliases
    ++ foreignCtorAliases
    ++ haskellTypeAliases
    ++ memberAliases
    ++ renamesMeantIn mid

{- | A name written in snake case, as Python, Rust and OCaml write names, in the camel
   case of this library.

   > camelCase "to_upper"
   Some "toUpper"
   > camelCase "toUpper"
   None -}
export
camelCase : String -> Option String
camelCase name = match split "_" name
  first :: rest@(_ :: _) if isLowerWord first && all (/= "") rest =>
    Some "\{first}\{stringConcat (map capitalize rest)}"
  _ => None

isLowerWord : String -> Bool
isLowerWord word =
  let first = stringSlice 0 1 word
  first >= "a" && first <= "z"

{- | The library's name for [written], of an export of a module, and the modules it is
   meant in where the name means another thing in others.  A name of another language's
   library comes before the same name spelled in camel case. -}
export
libraryName : String -> Option (String, Option (List String))
libraryName written = match renamed written
  None => andThen (camelCase written) (name =>
    orElse (renamed name) (Some (name, None)))
  found => found
  where
    renamed name =
      map
        (row => (fst (snd row), Some (snd (snd row))))
        (find (row => fst row == name) libraryRenames)

{- | The names some module may export for what [written] means in `exportAliases`. -}
export
aliasTargets : String -> List String
aliasTargets written =
  let camel = toList (camelCase written)
  haskellValueAliases
      ++ memberAliases
      ++ map ((name, (sug, _)) => (name, sug)) libraryRenames
    |> filter (row => elem (fst row) (written :: camel))
    |> map snd
    |> (camel ++ _)

{- | The rows whose right-hand name is the prelude's. -}
export
preludeAliases : List (String, String)
preludeAliases =
  haskellValueAliases
    ++ foreignValueAliases
    ++ haskellCtorAliases
    ++ foreignCtorAliases
    ++ haskellTypeAliases
    ++ foreignTypeAliases
    ++ interfaceAliases

-- The rows of `libraryRenames` meant in module [mid], as (name written, the
-- library's name).
renamesMeantIn : String -> List (String, String)
renamesMeantIn mid = flatMap (renameMeantIn mid) libraryRenames

renameMeantIn : String ->
  (String, (String, List String)) ->
  List (String, String)
renameMeantIn mid (written, (sug, homes)) =
  if elem mid homes then [(written, sug)] else []
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("string") ((mem "capitalize" false) (mem "split" false))))
(DTypeSig true "haskellTypeAliases" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "haskellTypeAliases" () (EListLit (ETuple (ELit (LString "Functor")) (ELit (LString "Mappable"))) (ETuple (ELit (LString "Monad")) (ELit (LString "Thenable"))) (ETuple (ELit (LString "Maybe")) (ELit (LString "Option"))) (ETuple (ELit (LString "Either")) (ELit (LString "Result")))))
(DTypeSig true "haskellValueAliases" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "haskellValueAliases" () (EListLit (ETuple (ELit (LString "fmap")) (ELit (LString "map"))) (ETuple (ELit (LString "return")) (ELit (LString "pure"))) (ETuple (ELit (LString "show")) (ELit (LString "debug"))) (ETuple (ELit (LString "mappend")) (ELit (LString "append"))) (ETuple (ELit (LString "mempty")) (ELit (LString "empty"))) (ETuple (ELit (LString "foldr")) (ELit (LString "foldRight"))) (ETuple (ELit (LString "foldl")) (ELit (LString "fold"))) (ETuple (ELit (LString "foldl'")) (ELit (LString "fold"))) (ETuple (ELit (LString "foldM")) (ELit (LString "foldThen"))) (ETuple (ELit (LString "foldlM")) (ELit (LString "foldThen"))) (ETuple (ELit (LString "liftA2")) (ELit (LString "map2"))) (ETuple (ELit (LString "liftM2")) (ELit (LString "map2"))) (ETuple (ELit (LString "concatMap")) (ELit (LString "flatMap"))) (ETuple (ELit (LString "concat")) (ELit (LString "flat"))) (ETuple (ELit (LString "mapM_")) (ELit (LString "each"))) (ETuple (ELit (LString "forM_")) (ELit (LString "each"))) (ETuple (ELit (LString "traverse_")) (ELit (LString "each"))) (ETuple (ELit (LString "fromMaybe")) (ELit (LString "optionOr"))) (ETuple (ELit (LString "isJust")) (ELit (LString "isSome"))) (ETuple (ELit (LString "isNothing")) (ELit (LString "isNone"))) (ETuple (ELit (LString "print")) (ELit (LString "println"))) (ETuple (ELit (LString "error")) (ELit (LString "panic"))) (ETuple (ELit (LString "undefined")) (ELit (LString "panic"))) (ETuple (ELit (LString "id")) (ELit (LString "identity"))) (ETuple (ELit (LString "null")) (ELit (LString "isEmpty"))) (ETuple (ELit (LString "maybe")) (ELit (LString "option"))) (ETuple (ELit (LString "either")) (ELit (LString "result"))) (ETuple (ELit (LString "isLeft")) (ELit (LString "isErr"))) (ETuple (ELit (LString "isRight")) (ELit (LString "isOk"))) (ETuple (ELit (LString "fromJust")) (ELit (LString "optionOrPanic"))) (ETuple (ELit (LString "mapM")) (ELit (LString "traverse"))) (ETuple (ELit (LString "forM")) (ELit (LString "traverse"))) (ETuple (ELit (LString "even")) (ELit (LString "isEven"))) (ETuple (ELit (LString "odd")) (ELit (LString "isOdd"))) (ETuple (ELit (LString "ord")) (ELit (LString "charCode"))) (ETuple (ELit (LString "chr")) (ELit (LString "charFromCode"))) (ETuple (ELit (LString "fromIntegral")) (ELit (LString "intToFloat"))) (ETuple (ELit (LString "ceiling")) (ELit (LString "ceil"))) (ETuple (ELit (LString "exitWith")) (ELit (LString "exit"))) (ETuple (ELit (LString "getLine")) (ELit (LString "readLine"))) (ETuple (ELit (LString "getContents")) (ELit (LString "readAll"))) (ETuple (ELit (LString "getArgs")) (ELit (LString "args"))) (ETuple (ELit (LString "maybeToList")) (ELit (LString "toList")))))
(DTypeSig true "foreignValueAliases" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "foreignValueAliases" () (EListLit (ETuple (ELit (LString "len")) (ELit (LString "length"))) (ETuple (ELit (LString "strlen")) (ELit (LString "stringLength"))) (ETuple (ELit (LString "str")) (ELit (LString "display"))) (ETuple (ELit (LString "toString")) (ELit (LString "display"))) (ETuple (ELit (LString "input")) (ELit (LString "readLine"))) (ETuple (ELit (LString "puts")) (ELit (LString "println"))) (ETuple (ELit (LString "echo")) (ELit (LString "println"))) (ETuple (ELit (LString "die")) (ELit (LString "panic"))) (ETuple (ELit (LString "environ")) (ELit (LString "environment"))) (ETuple (ELit (LString "flatten")) (ELit (LString "flat"))) (ETuple (ELit (LString "foldLeft")) (ELit (LString "fold"))) (ETuple (ELit (LString "fold_left")) (ELit (LString "fold"))) (ETuple (ELit (LString "contains")) (ELit (LString "elem"))) (ETuple (ELit (LString "member")) (ELit (LString "elem"))) (ETuple (ELit (LString "mem")) (ELit (LString "elem"))) (ETuple (ELit (LString "exists")) (ELit (LString "any"))) (ETuple (ELit (LString "every")) (ELit (LString "all"))) (ETuple (ELit (LString "forAll")) (ELit (LString "all"))) (ETuple (ELit (LString "for_all")) (ELit (LString "all"))) (ETuple (ELit (LString "iter")) (ELit (LString "each"))) (ETuple (ELit (LString "concat_map")) (ELit (LString "flatMap"))) (ETuple (ELit (LString "find_opt")) (ELit (LString "find"))) (ETuple (ELit (LString "cmp")) (ELit (LString "compare"))) (ETuple (ELit (LString "repr")) (ELit (LString "debug"))) (ETuple (ELit (LString "to_string")) (ELit (LString "display"))) (ETuple (ELit (LString "string_of_int")) (ELit (LString "intToString"))) (ETuple (ELit (LString "string_of_float")) (ELit (LString "floatToString"))) (ETuple (ELit (LString "float_of_int")) (ELit (LString "intToFloat"))) (ETuple (ELit (LString "int_of_float")) (ELit (LString "floatToInt"))) (ETuple (ELit (LString "print_endline")) (ELit (LString "println"))) (ETuple (ELit (LString "print_string")) (ELit (LString "putStr"))) (ETuple (ELit (LString "failwith")) (ELit (LString "panic"))) (ETuple (ELit (LString "lookupEnv")) (ELit (LString "getEnv"))) (ETuple (ELit (LString "fromCharCode")) (ELit (LString "charFromCode"))) (ETuple (ELit (LString "is_ok")) (ELit (LString "isOk"))) (ETuple (ELit (LString "ok_or")) (ELit (LString "okOr"))) (ETuple (ELit (LString "mapLeft")) (ELit (LString "mapErr"))) (ETuple (ELit (LString "unwrap_or_else")) (ELit (LString "optionOrElse"))) (ETuple (ELit (LString "unwrapOrElse")) (ELit (LString "optionOrElse"))) (ETuple (ELit (LString "unwrap")) (ELit (LString "optionOrPanic"))) (ETuple (ELit (LString "unwrapOr")) (ELit (LString "optionOr"))) (ETuple (ELit (LString "unwrap_or")) (ELit (LString "optionOr"))) (ETuple (ELit (LString "getOrElse")) (ELit (LString "optionOr"))) (ETuple (ELit (LString "withDefault")) (ELit (LString "optionOr"))) (ETuple (ELit (LString "toResult")) (ELit (LString "okOr"))) (ETuple (ELit (LString "fromResult")) (ELit (LString "toOption"))) (ETuple (ELit (LString "optionToList")) (ELit (LString "toList"))) (ETuple (ELit (LString "true")) (ELit (LString "True"))) (ETuple (ELit (LString "false")) (ELit (LString "False")))))
(DTypeSig true "foreignTypeAliases" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "foreignTypeAliases" () (EListLit (ETuple (ELit (LString "Integer")) (ELit (LString "Int"))) (ETuple (ELit (LString "Double")) (ELit (LString "Float"))) (ETuple (ELit (LString "Boolean")) (ELit (LString "Bool"))) (ETuple (ELit (LString "Str")) (ELit (LString "String"))) (ETuple (ELit (LString "Text")) (ELit (LString "String")))))
(DTypeSig false "lowerTypes" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "lowerTypes" () (EListLit (ETuple (ELit (LString "int")) (ELit (LString "`Int`"))) (ETuple (ELit (LString "integer")) (ELit (LString "`Int`"))) (ETuple (ELit (LString "long")) (ELit (LString "`Int`"))) (ETuple (ELit (LString "isize")) (ELit (LString "`Int`"))) (ETuple (ELit (LString "usize")) (ELit (LString "`Int`"))) (ETuple (ELit (LString "number")) (ELit (LString "`Int`, or `Float` for one with a fraction"))) (ETuple (ELit (LString "i32")) (ELit (LString "`Int`, or `I32` for exactly 32 bits"))) (ETuple (ELit (LString "i64")) (ELit (LString "`Int`, or `I64` for exactly 64 bits"))) (ETuple (ELit (LString "u8")) (ELit (LString "`U8`"))) (ETuple (ELit (LString "byte")) (ELit (LString "`U8`"))) (ETuple (ELit (LString "u16")) (ELit (LString "`U16`"))) (ETuple (ELit (LString "u32")) (ELit (LString "`U32`"))) (ETuple (ELit (LString "u64")) (ELit (LString "`U64`"))) (ETuple (ELit (LString "float")) (ELit (LString "`Float`"))) (ETuple (ELit (LString "double")) (ELit (LString "`Float`"))) (ETuple (ELit (LString "f32")) (ELit (LString "`Float`"))) (ETuple (ELit (LString "f64")) (ELit (LString "`Float`"))) (ETuple (ELit (LString "string")) (ELit (LString "`String`"))) (ETuple (ELit (LString "str")) (ELit (LString "`String`"))) (ETuple (ELit (LString "bool")) (ELit (LString "`Bool`"))) (ETuple (ELit (LString "boolean")) (ELit (LString "`Bool`"))) (ETuple (ELit (LString "char")) (ELit (LString "`Char`"))) (ETuple (ELit (LString "unit")) (ELit (LString "`Unit`"))) (ETuple (ELit (LString "void")) (ELit (LString "`Unit`")))))
(DTypeSig true "lowerTypeHelp" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "lowerTypeHelp" ((PVar "name")) (EBinOp "|>" (EApp (EApp (EVar "find") (ELam ((PVar "row")) (EBinOp "==" (EApp (EVar "fst") (EVar "row")) (EVar "name")))) (EVar "lowerTypes")) (EApp (EVar "map") (ELam ((PVar "row")) (EBinOp "++" (EBinOp "++" (ELit (LString "a lowercase name in a type is a type variable, and the type is ")) (EApp (EVar "$core.display") (EApp (EVar "snd") (EVar "row")))) (ELit (LString "")))))))
(DTypeSig true "interfaceAliases" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "interfaceAliases" () (EListLit (ETuple (ELit (LString "Show")) (ELit (LString "Debug"))) (ETuple (ELit (LString "Functor")) (ELit (LString "Mappable"))) (ETuple (ELit (LString "Monad")) (ELit (LString "Thenable"))) (ETuple (ELit (LString "PartialEq")) (ELit (LString "Eq"))) (ETuple (ELit (LString "PartialOrd")) (ELit (LString "Ord"))) (ETuple (ELit (LString "Hash")) (ELit (LString "Hashable")))))
(DTypeSig true "libraryRenames" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "libraryRenames" () (EListLit (ETuple (ELit (LString "isAlpha")) (ETuple (ELit (LString "isAlphaAscii")) (EListLit (ELit (LString "char"))))) (ETuple (ELit (LString "isalpha")) (ETuple (ELit (LString "isAlphaAscii")) (EListLit (ELit (LString "char"))))) (ETuple (ELit (LString "isLetter")) (ETuple (ELit (LString "isAlphaAscii")) (EListLit (ELit (LString "char"))))) (ETuple (ELit (LString "isAlphabetic")) (ETuple (ELit (LString "isAlphaAscii")) (EListLit (ELit (LString "char"))))) (ETuple (ELit (LString "isAlphaNum")) (ETuple (ELit (LString "isAlphaNumAscii")) (EListLit (ELit (LString "char"))))) (ETuple (ELit (LString "isAlnum")) (ETuple (ELit (LString "isAlphaNumAscii")) (EListLit (ELit (LString "char"))))) (ETuple (ELit (LString "isalnum")) (ETuple (ELit (LString "isAlphaNumAscii")) (EListLit (ELit (LString "char"))))) (ETuple (ELit (LString "isAlphanumeric")) (ETuple (ELit (LString "isAlphaNumAscii")) (EListLit (ELit (LString "char"))))) (ETuple (ELit (LString "isAlphaNumeric")) (ETuple (ELit (LString "isAlphaNumAscii")) (EListLit (ELit (LString "char"))))) (ETuple (ELit (LString "isLetterOrDigit")) (ETuple (ELit (LString "isAlphaNumAscii")) (EListLit (ELit (LString "char"))))) (ETuple (ELit (LString "isNumeric")) (ETuple (ELit (LString "isDigit")) (EListLit (ELit (LString "char"))))) (ETuple (ELit (LString "isWhitespace")) (ETuple (ELit (LString "isSpace")) (EListLit (ELit (LString "char"))))) (ETuple (ELit (LString "isUpper")) (ETuple (ELit (LString "isUpperAscii")) (EListLit (ELit (LString "char"))))) (ETuple (ELit (LString "isupper")) (ETuple (ELit (LString "isUpperAscii")) (EListLit (ELit (LString "char"))))) (ETuple (ELit (LString "isLower")) (ETuple (ELit (LString "isLowerAscii")) (EListLit (ELit (LString "char"))))) (ETuple (ELit (LString "islower")) (ETuple (ELit (LString "isLowerAscii")) (EListLit (ELit (LString "char"))))) (ETuple (ELit (LString "isPunctuation")) (ETuple (ELit (LString "isPunctAscii")) (EListLit (ELit (LString "char"))))) (ETuple (ELit (LString "isPunct")) (ETuple (ELit (LString "isPunctAscii")) (EListLit (ELit (LString "char"))))) (ETuple (ELit (LString "isdigit")) (ETuple (ELit (LString "isDigit")) (EListLit (ELit (LString "char"))))) (ETuple (ELit (LString "isspace")) (ETuple (ELit (LString "isSpace")) (EListLit (ELit (LString "char"))))) (ETuple (ELit (LString "upper")) (ETuple (ELit (LString "toUpper")) (EListLit (ELit (LString "string"))))) (ETuple (ELit (LString "toUpperCase")) (ETuple (ELit (LString "toUpper")) (EListLit (ELit (LString "string"))))) (ETuple (ELit (LString "lower")) (ETuple (ELit (LString "toLower")) (EListLit (ELit (LString "string"))))) (ETuple (ELit (LString "toLowerCase")) (ETuple (ELit (LString "toLower")) (EListLit (ELit (LString "string"))))) (ETuple (ELit (LString "strip")) (ETuple (ELit (LString "trim")) (EListLit (ELit (LString "string"))))) (ETuple (ELit (LString "lstrip")) (ETuple (ELit (LString "trimLeft")) (EListLit (ELit (LString "string"))))) (ETuple (ELit (LString "trimStart")) (ETuple (ELit (LString "trimLeft")) (EListLit (ELit (LString "string"))))) (ETuple (ELit (LString "rstrip")) (ETuple (ELit (LString "trimRight")) (EListLit (ELit (LString "string"))))) (ETuple (ELit (LString "trimEnd")) (ETuple (ELit (LString "trimRight")) (EListLit (ELit (LString "string"))))) (ETuple (ELit (LString "trim_start")) (ETuple (ELit (LString "trimLeft")) (EListLit (ELit (LString "string"))))) (ETuple (ELit (LString "trim_end")) (ETuple (ELit (LString "trimRight")) (EListLit (ELit (LString "string"))))) (ETuple (ELit (LString "to_uppercase")) (ETuple (ELit (LString "toUpper")) (EListLit (ELit (LString "string"))))) (ETuple (ELit (LString "uppercase")) (ETuple (ELit (LString "toUpper")) (EListLit (ELit (LString "string"))))) (ETuple (ELit (LString "to_lowercase")) (ETuple (ELit (LString "toLower")) (EListLit (ELit (LString "string"))))) (ETuple (ELit (LString "lowercase")) (ETuple (ELit (LString "toLower")) (EListLit (ELit (LString "string"))))) (ETuple (ELit (LString "split_whitespace")) (ETuple (ELit (LString "words")) (EListLit (ELit (LString "string"))))) (ETuple (ELit (LString "padStart")) (ETuple (ELit (LString "padLeft")) (EListLit (ELit (LString "string"))))) (ETuple (ELit (LString "rjust")) (ETuple (ELit (LString "padLeft")) (EListLit (ELit (LString "string"))))) (ETuple (ELit (LString "padEnd")) (ETuple (ELit (LString "padRight")) (EListLit (ELit (LString "string"))))) (ETuple (ELit (LString "ljust")) (ETuple (ELit (LString "padRight")) (EListLit (ELit (LString "string"))))) (ETuple (ELit (LString "starts_with")) (ETuple (ELit (LString "startsWith")) (EListLit (ELit (LString "string"))))) (ETuple (ELit (LString "ends_with")) (ETuple (ELit (LString "endsWith")) (EListLit (ELit (LString "string"))))) (ETuple (ELit (LString "startswith")) (ETuple (ELit (LString "startsWith")) (EListLit (ELit (LString "string"))))) (ETuple (ELit (LString "isPrefixOf")) (ETuple (ELit (LString "startsWith")) (EListLit (ELit (LString "list")) (ELit (LString "string"))))) (ETuple (ELit (LString "endswith")) (ETuple (ELit (LString "endsWith")) (EListLit (ELit (LString "string"))))) (ETuple (ELit (LString "isSuffixOf")) (ETuple (ELit (LString "endsWith")) (EListLit (ELit (LString "list")) (ELit (LString "string"))))) (ETuple (ELit (LString "isInfixOf")) (ETuple (ELit (LString "contains")) (EListLit (ELit (LString "string"))))) (ETuple (ELit (LString "includes")) (ETuple (ELit (LString "contains")) (EListLit (ELit (LString "string"))))) (ETuple (ELit (LString "substring")) (ETuple (ELit (LString "sliceClamped")) (EListLit (ELit (LString "string"))))) (ETuple (ELit (LString "substr")) (ETuple (ELit (LString "sliceClamped")) (EListLit (ELit (LString "string"))))) (ETuple (ELit (LString "splitOn")) (ETuple (ELit (LString "split")) (EListLit (ELit (LString "list")) (ELit (LString "string"))))) (ETuple (ELit (LString "splitlines")) (ETuple (ELit (LString "lines")) (EListLit (ELit (LString "string"))))) (ETuple (ELit (LString "parseInt")) (ETuple (ELit (LString "parse")) (EListLit (ELit (LString "int"))))) (ETuple (ELit (LString "int_of_string")) (ETuple (ELit (LString "parse")) (EListLit (ELit (LString "int"))))) (ETuple (ELit (LString "parseFloat")) (ETuple (ELit (LString "parse")) (EListLit (ELit (LString "float"))))) (ETuple (ELit (LString "float_of_string")) (ETuple (ELit (LString "parse")) (EListLit (ELit (LString "float"))))) (ETuple (ELit (LString "replace")) (ETuple (ELit (LString "replaceAll")) (EListLit (ELit (LString "string"))))) (ETuple (ELit (LString "joinWith")) (ETuple (ELit (LString "join")) (EListLit (ELit (LString "string"))))) (ETuple (ELit (LString "listDirectory")) (ETuple (ELit (LString "listDir")) (EListLit (ELit (LString "fs"))))) (ETuple (ELit (LString "readDir")) (ETuple (ELit (LString "listDir")) (EListLit (ELit (LString "fs"))))) (ETuple (ELit (LString "readdir")) (ETuple (ELit (LString "listDir")) (EListLit (ELit (LString "fs"))))) (ETuple (ELit (LString "listdir")) (ETuple (ELit (LString "listDir")) (EListLit (ELit (LString "fs"))))) (ETuple (ELit (LString "options")) (ETuple (ELit (LString "spawnOptions")) (EListLit (ELit (LString "process"))))) (ETuple (ELit (LString "defaultOptions")) (ETuple (ELit (LString "spawnOptions")) (EListLit (ELit (LString "process"))))) (ETuple (ELit (LString "defaultSpawnOptions")) (ETuple (ELit (LString "spawnOptions")) (EListLit (ELit (LString "process"))))) (ETuple (ELit (LString "getField")) (ETuple (ELit (LString "get")) (EListLit (ELit (LString "json"))))) (ETuple (ELit (LString "hd")) (ETuple (ELit (LString "head")) (EListLit (ELit (LString "list"))))) (ETuple (ELit (LString "tl")) (ETuple (ELit (LString "tail")) (EListLit (ELit (LString "list"))))) (ETuple (ELit (LString "rev")) (ETuple (ELit (LString "reverse")) (EListLit (ELit (LString "list"))))) (ETuple (ELit (LString "nth")) (ETuple (ELit (LString "get")) (EListLit (ELit (LString "list"))))) (ETuple (ELit (LString "mapi")) (ETuple (ELit (LString "mapWithIndex")) (EListLit (ELit (LString "array")) (ELit (LString "list"))))) (ETuple (ELit (LString "position")) (ETuple (ELit (LString "findIndex")) (EListLit (ELit (LString "array")) (ELit (LString "list"))))) (ETuple (ELit (LString "find_index")) (ETuple (ELit (LString "findIndex")) (EListLit (ELit (LString "array")) (ELit (LString "list"))))) (ETuple (ELit (LString "skip")) (ETuple (ELit (LString "drop")) (EListLit (ELit (LString "list"))))) (ETuple (ELit (LString "skipWhile")) (ETuple (ELit (LString "dropWhile")) (EListLit (ELit (LString "list"))))) (ETuple (ELit (LString "skip_while")) (ETuple (ELit (LString "dropWhile")) (EListLit (ELit (LString "list"))))) (ETuple (ELit (LString "drop_while")) (ETuple (ELit (LString "dropWhile")) (EListLit (ELit (LString "list"))))) (ETuple (ELit (LString "take_while")) (ETuple (ELit (LString "takeWhile")) (EListLit (ELit (LString "list"))))) (ETuple (ELit (LString "split_at")) (ETuple (ELit (LString "splitAt")) (EListLit (ELit (LString "list"))))) (ETuple (ELit (LString "max_by")) (ETuple (ELit (LString "maximumBy")) (EListLit (ELit (LString "list"))))) (ETuple (ELit (LString "min_by")) (ETuple (ELit (LString "minimumBy")) (EListLit (ELit (LString "list"))))) (ETuple (ELit (LString "maxBy")) (ETuple (ELit (LString "maximumOn")) (EListLit (ELit (LString "list"))))) (ETuple (ELit (LString "minBy")) (ETuple (ELit (LString "minimumOn")) (EListLit (ELit (LString "list"))))) (ETuple (ELit (LString "sort_by")) (ETuple (ELit (LString "sortBy")) (EListLit (ELit (LString "list"))))) (ETuple (ELit (LString "sort_by_key")) (ETuple (ELit (LString "sortOn")) (EListLit (ELit (LString "list"))))) (ETuple (ELit (LString "group_by")) (ETuple (ELit (LString "groupBy")) (EListLit (ELit (LString "list"))))) (ETuple (ELit (LString "chunk")) (ETuple (ELit (LString "chunks")) (EListLit (ELit (LString "list"))))) (ETuple (ELit (LString "chunked")) (ETuple (ELit (LString "chunks")) (EListLit (ELit (LString "list"))))) (ETuple (ELit (LString "frequencies")) (ETuple (ELit (LString "tally")) (EListLit (ELit (LString "list"))))) (ETuple (ELit (LString "enumerate")) (ETuple (ELit (LString "indexed")) (EListLit (ELit (LString "list"))))) (ETuple (ELit (LString "zipWithIndex")) (ETuple (ELit (LString "indexed")) (EListLit (ELit (LString "list"))))) (ETuple (ELit (LString "imap")) (ETuple (ELit (LString "mapWithIndex")) (EListLit (ELit (LString "array")) (ELit (LString "list"))))) (ETuple (ELit (LString "sorted")) (ETuple (ELit (LString "sort")) (EListLit (ELit (LString "array")) (ELit (LString "list"))))) (ETuple (ELit (LString "reversed")) (ETuple (ELit (LString "reverse")) (EListLit (ELit (LString "array")) (ELit (LString "list")) (ELit (LString "string"))))) (ETuple (ELit (LString "uniq")) (ETuple (ELit (LString "unique")) (EListLit (ELit (LString "list"))))) (ETuple (ELit (LString "nub")) (ETuple (ELit (LString "unique")) (EListLit (ELit (LString "list"))))) (ETuple (ELit (LString "nubBy")) (ETuple (ELit (LString "uniqueBy")) (EListLit (ELit (LString "list"))))) (ETuple (ELit (LString "distinct")) (ETuple (ELit (LString "unique")) (EListLit (ELit (LString "list"))))) (ETuple (ELit (LString "dedup")) (ETuple (ELit (LString "unique")) (EListLit (ELit (LString "list"))))) (ETuple (ELit (LString "catMaybes")) (ETuple (ELit (LString "somes")) (EListLit (ELit (LString "list"))))) (ETuple (ELit (LString "mapMaybe")) (ETuple (ELit (LString "filterMap")) (EListLit (ELit (LString "list"))))) (ETuple (ELit (LString "lefts")) (ETuple (ELit (LString "errs")) (EListLit (ELit (LString "list"))))) (ETuple (ELit (LString "rights")) (ETuple (ELit (LString "oks")) (EListLit (ELit (LString "list"))))) (ETuple (ELit (LString "scanl")) (ETuple (ELit (LString "scan")) (EListLit (ELit (LString "list")) (ELit (LString "seq"))))) (ETuple (ELit (LString "scanLeft")) (ETuple (ELit (LString "scan")) (EListLit (ELit (LString "list")) (ELit (LString "seq"))))) (ETuple (ELit (LString "mapAccumL")) (ETuple (ELit (LString "mapAccum")) (EListLit (ELit (LString "list"))))) (ETuple (ELit (LString "mapAccumR")) (ETuple (ELit (LString "mapAccumRight")) (EListLit (ELit (LString "list"))))) (ETuple (ELit (LString "foldlWithKey")) (ETuple (ELit (LString "foldWithKey")) (EListLit (ELit (LString "map"))))) (ETuple (ELit (LString "foldrWithKey")) (ETuple (ELit (LString "foldRightWithKey")) (EListLit (ELit (LString "map"))))) (ETuple (ELit (LString "scanr")) (ETuple (ELit (LString "scanRight")) (EListLit (ELit (LString "list"))))) (ETuple (ELit (LString "chunksOf")) (ETuple (ELit (LString "chunks")) (EListLit (ELit (LString "list"))))) (ETuple (ELit (LString "mod")) (ETuple (ELit (LString "floorMod")) (EListLit (ELit (LString "int"))))) (ETuple (ELit (LString "yieldNow")) (ETuple (ELit (LString "yield")) (EListLit (ELit (LString "async")))))))
(DTypeSig true "haskellCtorAliases" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "haskellCtorAliases" () (EListLit (ETuple (ELit (LString "Just")) (ELit (LString "Some"))) (ETuple (ELit (LString "Nothing")) (ELit (LString "None"))) (ETuple (ELit (LString "Left")) (ELit (LString "Err"))) (ETuple (ELit (LString "Right")) (ELit (LString "Ok"))) (ETuple (ELit (LString "LT")) (ELit (LString "Lt"))) (ETuple (ELit (LString "EQ")) (ELit (LString "Eq"))) (ETuple (ELit (LString "GT")) (ELit (LString "Gt")))))
(DTypeSig true "foreignCtorAliases" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "foreignCtorAliases" () (EListLit (ETuple (ELit (LString "Less")) (ELit (LString "Lt"))) (ETuple (ELit (LString "Equal")) (ELit (LString "Eq"))) (ETuple (ELit (LString "Greater")) (ELit (LString "Gt")))))
(DTypeSig false "memberAliases" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "memberAliases" () (EListLit (ETuple (ELit (LString "put")) (ELit (LString "insert"))) (ETuple (ELit (LString "add")) (ELit (LString "insert"))) (ETuple (ELit (LString "set")) (ELit (LString "insert"))) (ETuple (ELit (LString "lookup")) (ELit (LString "get"))) (ETuple (ELit (LString "find")) (ELit (LString "get"))) (ETuple (ELit (LString "findWithDefault")) (ELit (LString "getOr"))) (ETuple (ELit (LString "member")) (ELit (LString "has"))) (ETuple (ELit (LString "contains")) (ELit (LString "has"))) (ETuple (ELit (LString "containsKey")) (ELit (LString "has"))) (ETuple (ELit (LString "remove")) (ELit (LString "delete"))) (ETuple (ELit (LString "erase")) (ELit (LString "delete"))) (ETuple (ELit (LString "toList")) (ELit (LString "entries"))) (ETuple (ELit (LString "items")) (ELit (LString "entries"))) (ETuple (ELit (LString "assocs")) (ELit (LString "entries"))) (ETuple (ELit (LString "elems")) (ELit (LString "values"))) (ETuple (ELit (LString "mem")) (ELit (LString "has"))) (ETuple (ELit (LString "length")) (ELit (LString "size"))) (ETuple (ELit (LString "len")) (ELit (LString "size"))) (ETuple (ELit (LString "len")) (ELit (LString "length"))) (ETuple (ELit (LString "size")) (ELit (LString "length"))) (ETuple (ELit (LString "size")) (ELit (LString "fileSize"))) (ETuple (ELit (LString "nth")) (ELit (LString "get"))) (ETuple (ELit (LString "at")) (ELit (LString "get"))) (ETuple (ELit (LString "elemAt")) (ELit (LString "get"))) (ETuple (ELit (LString "indexOf")) (ELit (LString "elemIndex"))) (ETuple (ELit (LString "merge")) (ELit (LString "union"))) (ETuple (ELit (LString "getOrElse")) (ELit (LString "getOr"))) (ETuple (ELit (LString "getOrDefault")) (ELit (LString "getOr"))) (ETuple (ELit (LString "set")) (ELit (LString "setInPlace"))) (ETuple (ELit (LString "fromString")) (ELit (LString "encodeUtf8"))) (ETuple (ELit (LString "encode")) (ELit (LString "encodeUtf8"))) (ETuple (ELit (LString "toString")) (ELit (LString "decodeUtf8"))) (ETuple (ELit (LString "decode")) (ELit (LString "decodeUtf8"))) (ETuple (ELit (LString "loads")) (ELit (LString "parse"))) (ETuple (ELit (LString "fromString")) (ELit (LString "parse"))) (ETuple (ELit (LString "decode")) (ELit (LString "parse"))) (ETuple (ELit (LString "dumps")) (ELit (LString "render"))) (ETuple (ELit (LString "stringify")) (ELit (LString "render"))) (ETuple (ELit (LString "toString")) (ELit (LString "render"))) (ETuple (ELit (LString "encode")) (ELit (LString "render"))) (ETuple (ELit (LString "prettyPrint")) (ELit (LString "pretty"))) (ETuple (ELit (LString "field")) (ELit (LString "get"))) (ETuple (ELit (LString "toInt")) (ELit (LString "asInt"))) (ETuple (ELit (LString "asStr")) (ELit (LString "asString"))) (ETuple (ELit (LString "mkdir")) (ELit (LString "makeDirAll"))) (ETuple (ELit (LString "mkdirs")) (ELit (LString "makeDirAll"))) (ETuple (ELit (LString "makedirs")) (ELit (LString "makeDirAll"))) (ETuple (ELit (LString "copy")) (ELit (LString "copyFile"))) (ETuple (ELit (LString "cp")) (ELit (LString "copyFile"))) (ETuple (ELit (LString "walk")) (ELit (LString "walkFiles"))) (ETuple (ELit (LString "rmtree")) (ELit (LString "removeTree"))) (ETuple (ELit (LString "tempDir")) (ELit (LString "withTempDir"))) (ETuple (ELit (LString "mktemp")) (ELit (LString "withTempDir"))) (ETuple (ELit (LString "exec")) (ELit (LString "run"))) (ETuple (ELit (LString "system")) (ELit (LString "run"))) (ETuple (ELit (LString "call")) (ELit (LString "run"))) (ETuple (ELit (LString "output")) (ELit (LString "run"))) (ETuple (ELit (LString "check_output")) (ELit (LString "run"))) (ETuple (ELit (LString "shell")) (ELit (LString "run"))) (ETuple (ELit (LString "spawn")) (ELit (LString "start"))) (ETuple (ELit (LString "popen")) (ELit (LString "start"))) (ETuple (ELit (LString "kill")) (ELit (LString "signal"))) (ETuple (ELit (LString "ext")) (ELit (LString "extname"))) (ETuple (ELit (LString "isabs")) (ELit (LString "isAbsolute"))) (ETuple (ELit (LString "parent")) (ELit (LString "dirname"))) (ETuple (ELit (LString "name")) (ELit (LString "basename"))) (ETuple (ELit (LString "replace")) (ELit (LString "replaceAll"))) (ETuple (ELit (LString "replace")) (ELit (LString "replaceFirst"))) (ETuple (ELit (LString "mustCompile")) (ELit (LString "compileOrPanic")))))
(DTypeSig false "memberCalls" (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "String")) (TyCon "String"))))
(DFunDef false "memberCalls" () (EListLit (ETuple (ETuple (ELit (LString "string")) (ELit (LString "toInt"))) (EVar "parseIntCall")) (ETuple (ETuple (ELit (LString "string")) (ELit (LString "parseInt"))) (EVar "parseIntCall")) (ETuple (ETuple (ELit (LString "string")) (ELit (LString "toFloat"))) (EVar "parseFloatCall")) (ETuple (ETuple (ELit (LString "string")) (ELit (LString "parseFloat"))) (EVar "parseFloatCall")) (ETuple (ETuple (ELit (LString "json")) (ELit (LString "getString"))) (EApp (EApp (EVar "jsonFieldCall") (ELit (LString "asString"))) (ELit (LString "a `String`")))) (ETuple (ETuple (ELit (LString "json")) (ELit (LString "getInt"))) (EApp (EApp (EVar "jsonFieldCall") (ELit (LString "asInt"))) (ELit (LString "an `Int`")))) (ETuple (ETuple (ELit (LString "json")) (ELit (LString "getBool"))) (EApp (EApp (EVar "jsonFieldCall") (ELit (LString "asBool"))) (ELit (LString "a `Bool`")))) (ETuple (ETuple (ELit (LString "json")) (ELit (LString "getFloat"))) (EApp (EApp (EVar "jsonFieldCall") (ELit (LString "asFloat"))) (ELit (LString "a `Float`")))) (ETuple (ETuple (ELit (LString "fs")) (ELit (LString "mkfifo"))) (EVar "mkfifoCall")) (ETuple (ETuple (ELit (LString "list")) (ELit (LString "cartesian"))) (EVar "everyPairCall")) (ETuple (ETuple (ELit (LString "list")) (ELit (LString "cartesianProduct"))) (EVar "everyPairCall")) (ETuple (ETuple (ELit (LString "async")) (ELit (LString "spawn"))) (ELit (LString "`Scope.spawn owner task` of `import async.scope` starts a task in the scope `owner`, which `scope (owner => …)` opens")))))
(DTypeSig false "jsonFieldCall" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "jsonFieldCall" ((PVar "reader") (PVar "result")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`andThen (Json.get \"name\" j) Json.")) (EApp (EVar "$core.display") (EVar "reader"))) (ELit (LString "` of `import json` reads "))) (EApp (EVar "$core.display") (EVar "result"))) (ELit (LString " from a field"))))
(DTypeSig false "mkfifoCall" (TyCon "String"))
(DFunDef false "mkfifoCall" () (ELit (LString "`runCommand \"mkfifo\" [path]` makes a named pipe")))
(DTypeSig false "everyPairCall" (TyCon "String"))
(DFunDef false "everyPairCall" () (ELit (LString "`map2 (x y => (x, y)) xs ys` pairs each `x` with each `y`")))
(DTypeSig false "valueCalls" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "valueCalls" () (EListLit (ETuple (ELit (LString "mkfifo")) (EVar "mkfifoCall")) (ETuple (ELit (LString "cartesian")) (EVar "everyPairCall")) (ETuple (ELit (LString "cartesianProduct")) (EVar "everyPairCall"))))
(DTypeSig false "parseIntCall" (TyCon "String"))
(DFunDef false "parseIntCall" () (ELit (LString "`Int.parse s` of `import int` reads an `Int` from a `String`")))
(DTypeSig false "parseFloatCall" (TyCon "String"))
(DFunDef false "parseFloatCall" () (ELit (LString "`Float.parse s` of `import float` reads a `Float` from a `String`")))
(DTypeSig true "callElsewhere" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "callElsewhere" ((PVar "mid") (PVar "written")) (EApp (EApp (EVar "map") (EVar "snd")) (EApp (EApp (EVar "find") (ELam ((PVar "row")) (EBinOp "==" (EApp (EVar "fst") (EVar "row")) (ETuple (EVar "mid") (EVar "written"))))) (EVar "memberCalls"))))
(DTypeSig true "callFor" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "callFor" ((PVar "written")) (EApp (EApp (EVar "map") (EVar "snd")) (EApp (EApp (EVar "find") (ELam ((PVar "row")) (EBinOp "==" (EApp (EVar "fst") (EVar "row")) (EVar "written")))) (EVar "valueCalls"))))
(DTypeSig false "suggestionNotes" (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "String")) (TyCon "String"))))
(DFunDef false "suggestionNotes" () (EListLit (ETuple (ETuple (ELit (LString "replace")) (ELit (LString "replaceAll"))) (ELit (LString "`replaceFirst` replaces the first occurrence alone")))))
(DTypeSig true "suggestionNote" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "suggestionNote" ((PVar "written") (PVar "sug")) (EApp (EApp (EVar "map") (EVar "snd")) (EApp (EApp (EVar "find") (ELam ((PVar "row")) (EBinOp "==" (EApp (EVar "fst") (EVar "row")) (ETuple (EVar "written") (EVar "sug"))))) (EVar "suggestionNotes"))))
(DTypeSig true "exportAliases" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "exportAliases" ((PVar "mid")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EVar "haskellValueAliases") (EVar "haskellCtorAliases")) (EVar "foreignCtorAliases")) (EVar "haskellTypeAliases")) (EVar "memberAliases")) (EApp (EVar "renamesMeantIn") (EVar "mid"))))
(DTypeSig true "camelCase" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "camelCase" ((PVar "name")) (EMatch (EApp (EApp (EVar "split") (ELit (LString "_"))) (EVar "name")) (arm (PCons (PVar "first") (PAs "rest" (PCons PWild PWild))) ((GBool (EBinOp "&&" (EApp (EVar "isLowerWord") (EVar "first")) (EApp (EApp (EVar "all") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (ELit (LString ""))))) (EVar "rest"))))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "first"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "stringConcat") (EApp (EApp (EVar "map") (EVar "capitalize")) (EVar "rest"))))) (ELit (LString ""))))) (arm PWild () (EVar "None"))))
(DTypeSig false "isLowerWord" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isLowerWord" ((PVar "word")) (EBlock (DoLet false false (PVar "first") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (ELit (LInt 1))) (EVar "word"))) (DoExpr (EBinOp "&&" (EBinOp ">=" (EVar "first") (ELit (LString "a"))) (EBinOp "<=" (EVar "first") (ELit (LString "z")))))))
(DTypeSig true "libraryName" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "libraryName" ((PVar "written")) (ELetGroup ((lgb "renamed" (clause ((PVar "name")) (EApp (EApp (EVar "map") (ELam ((PVar "row")) (ETuple (EApp (EVar "fst") (EApp (EVar "snd") (EVar "row"))) (EApp (EVar "Some") (EApp (EVar "snd") (EApp (EVar "snd") (EVar "row"))))))) (EApp (EApp (EVar "find") (ELam ((PVar "row")) (EBinOp "==" (EApp (EVar "fst") (EVar "row")) (EVar "name")))) (EVar "libraryRenames")))))) (EMatch (EApp (EVar "renamed") (EVar "written")) (arm (PCon "None") () (EApp (EApp (EVar "andThen") (EApp (EVar "camelCase") (EVar "written"))) (ELam ((PVar "name")) (EApp (EApp (EVar "orElse") (EApp (EVar "renamed") (EVar "name"))) (EApp (EVar "Some") (ETuple (EVar "name") (EVar "None"))))))) (arm (PVar "found") () (EVar "found")))))
(DTypeSig true "aliasTargets" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "aliasTargets" ((PVar "written")) (EBlock (DoLet false false (PVar "camel") (EApp (EVar "toList") (EApp (EVar "camelCase") (EVar "written")))) (DoExpr (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EBinOp "++" (EBinOp "++" (EVar "haskellValueAliases") (EVar "memberAliases")) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "name") (PTuple (PVar "sug") PWild))) (ETuple (EVar "name") (EVar "sug")))) (EVar "libraryRenames"))) (EApp (EVar "filter") (ELam ((PVar "row")) (EApp (EApp (EVar "elem") (EApp (EVar "fst") (EVar "row"))) (EBinOp "::" (EVar "written") (EVar "camel")))))) (EApp (EVar "map") (EVar "snd"))) (ELam ((PVar "$sec$s")) (EBinOp "++" (EVar "camel") (EVar "$sec$s")))))))
(DTypeSig true "preludeAliases" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "preludeAliases" () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EVar "haskellValueAliases") (EVar "foreignValueAliases")) (EVar "haskellCtorAliases")) (EVar "foreignCtorAliases")) (EVar "haskellTypeAliases")) (EVar "foreignTypeAliases")) (EVar "interfaceAliases")))
(DTypeSig false "renamesMeantIn" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "renamesMeantIn" ((PVar "mid")) (EApp (EApp (EVar "flatMap") (EApp (EVar "renameMeantIn") (EVar "mid"))) (EVar "libraryRenames")))
(DTypeSig false "renameMeantIn" (TyFun (TyCon "String") (TyFun (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "renameMeantIn" ((PVar "mid") (PTuple (PVar "written") (PTuple (PVar "sug") (PVar "homes")))) (EIf (EApp (EApp (EVar "elem") (EVar "mid")) (EVar "homes")) (EListLit (ETuple (EVar "written") (EVar "sug"))) (EListLit)))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("string") ((mem "capitalize" false) (mem "split" false))))
(DTypeSig true "haskellTypeAliases" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "haskellTypeAliases" () (EListLit (ETuple (ELit (LString "Functor")) (ELit (LString "Mappable"))) (ETuple (ELit (LString "Monad")) (ELit (LString "Thenable"))) (ETuple (ELit (LString "Maybe")) (ELit (LString "Option"))) (ETuple (ELit (LString "Either")) (ELit (LString "Result")))))
(DTypeSig true "haskellValueAliases" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "haskellValueAliases" () (EListLit (ETuple (ELit (LString "fmap")) (ELit (LString "map"))) (ETuple (ELit (LString "return")) (ELit (LString "pure"))) (ETuple (ELit (LString "show")) (ELit (LString "debug"))) (ETuple (ELit (LString "mappend")) (ELit (LString "append"))) (ETuple (ELit (LString "mempty")) (ELit (LString "empty"))) (ETuple (ELit (LString "foldr")) (ELit (LString "foldRight"))) (ETuple (ELit (LString "foldl")) (ELit (LString "fold"))) (ETuple (ELit (LString "foldl'")) (ELit (LString "fold"))) (ETuple (ELit (LString "foldM")) (ELit (LString "foldThen"))) (ETuple (ELit (LString "foldlM")) (ELit (LString "foldThen"))) (ETuple (ELit (LString "liftA2")) (ELit (LString "map2"))) (ETuple (ELit (LString "liftM2")) (ELit (LString "map2"))) (ETuple (ELit (LString "concatMap")) (ELit (LString "flatMap"))) (ETuple (ELit (LString "concat")) (ELit (LString "flat"))) (ETuple (ELit (LString "mapM_")) (ELit (LString "each"))) (ETuple (ELit (LString "forM_")) (ELit (LString "each"))) (ETuple (ELit (LString "traverse_")) (ELit (LString "each"))) (ETuple (ELit (LString "fromMaybe")) (ELit (LString "optionOr"))) (ETuple (ELit (LString "isJust")) (ELit (LString "isSome"))) (ETuple (ELit (LString "isNothing")) (ELit (LString "isNone"))) (ETuple (ELit (LString "print")) (ELit (LString "println"))) (ETuple (ELit (LString "error")) (ELit (LString "panic"))) (ETuple (ELit (LString "undefined")) (ELit (LString "panic"))) (ETuple (ELit (LString "id")) (ELit (LString "identity"))) (ETuple (ELit (LString "null")) (ELit (LString "isEmpty"))) (ETuple (ELit (LString "maybe")) (ELit (LString "option"))) (ETuple (ELit (LString "either")) (ELit (LString "result"))) (ETuple (ELit (LString "isLeft")) (ELit (LString "isErr"))) (ETuple (ELit (LString "isRight")) (ELit (LString "isOk"))) (ETuple (ELit (LString "fromJust")) (ELit (LString "optionOrPanic"))) (ETuple (ELit (LString "mapM")) (ELit (LString "traverse"))) (ETuple (ELit (LString "forM")) (ELit (LString "traverse"))) (ETuple (ELit (LString "even")) (ELit (LString "isEven"))) (ETuple (ELit (LString "odd")) (ELit (LString "isOdd"))) (ETuple (ELit (LString "ord")) (ELit (LString "charCode"))) (ETuple (ELit (LString "chr")) (ELit (LString "charFromCode"))) (ETuple (ELit (LString "fromIntegral")) (ELit (LString "intToFloat"))) (ETuple (ELit (LString "ceiling")) (ELit (LString "ceil"))) (ETuple (ELit (LString "exitWith")) (ELit (LString "exit"))) (ETuple (ELit (LString "getLine")) (ELit (LString "readLine"))) (ETuple (ELit (LString "getContents")) (ELit (LString "readAll"))) (ETuple (ELit (LString "getArgs")) (ELit (LString "args"))) (ETuple (ELit (LString "maybeToList")) (ELit (LString "toList")))))
(DTypeSig true "foreignValueAliases" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "foreignValueAliases" () (EListLit (ETuple (ELit (LString "len")) (ELit (LString "length"))) (ETuple (ELit (LString "strlen")) (ELit (LString "stringLength"))) (ETuple (ELit (LString "str")) (ELit (LString "display"))) (ETuple (ELit (LString "toString")) (ELit (LString "display"))) (ETuple (ELit (LString "input")) (ELit (LString "readLine"))) (ETuple (ELit (LString "puts")) (ELit (LString "println"))) (ETuple (ELit (LString "echo")) (ELit (LString "println"))) (ETuple (ELit (LString "die")) (ELit (LString "panic"))) (ETuple (ELit (LString "environ")) (ELit (LString "environment"))) (ETuple (ELit (LString "flatten")) (ELit (LString "flat"))) (ETuple (ELit (LString "foldLeft")) (ELit (LString "fold"))) (ETuple (ELit (LString "fold_left")) (ELit (LString "fold"))) (ETuple (ELit (LString "contains")) (ELit (LString "elem"))) (ETuple (ELit (LString "member")) (ELit (LString "elem"))) (ETuple (ELit (LString "mem")) (ELit (LString "elem"))) (ETuple (ELit (LString "exists")) (ELit (LString "any"))) (ETuple (ELit (LString "every")) (ELit (LString "all"))) (ETuple (ELit (LString "forAll")) (ELit (LString "all"))) (ETuple (ELit (LString "for_all")) (ELit (LString "all"))) (ETuple (ELit (LString "iter")) (ELit (LString "each"))) (ETuple (ELit (LString "concat_map")) (ELit (LString "flatMap"))) (ETuple (ELit (LString "find_opt")) (ELit (LString "find"))) (ETuple (ELit (LString "cmp")) (ELit (LString "compare"))) (ETuple (ELit (LString "repr")) (ELit (LString "debug"))) (ETuple (ELit (LString "to_string")) (ELit (LString "display"))) (ETuple (ELit (LString "string_of_int")) (ELit (LString "intToString"))) (ETuple (ELit (LString "string_of_float")) (ELit (LString "floatToString"))) (ETuple (ELit (LString "float_of_int")) (ELit (LString "intToFloat"))) (ETuple (ELit (LString "int_of_float")) (ELit (LString "floatToInt"))) (ETuple (ELit (LString "print_endline")) (ELit (LString "println"))) (ETuple (ELit (LString "print_string")) (ELit (LString "putStr"))) (ETuple (ELit (LString "failwith")) (ELit (LString "panic"))) (ETuple (ELit (LString "lookupEnv")) (ELit (LString "getEnv"))) (ETuple (ELit (LString "fromCharCode")) (ELit (LString "charFromCode"))) (ETuple (ELit (LString "is_ok")) (ELit (LString "isOk"))) (ETuple (ELit (LString "ok_or")) (ELit (LString "okOr"))) (ETuple (ELit (LString "mapLeft")) (ELit (LString "mapErr"))) (ETuple (ELit (LString "unwrap_or_else")) (ELit (LString "optionOrElse"))) (ETuple (ELit (LString "unwrapOrElse")) (ELit (LString "optionOrElse"))) (ETuple (ELit (LString "unwrap")) (ELit (LString "optionOrPanic"))) (ETuple (ELit (LString "unwrapOr")) (ELit (LString "optionOr"))) (ETuple (ELit (LString "unwrap_or")) (ELit (LString "optionOr"))) (ETuple (ELit (LString "getOrElse")) (ELit (LString "optionOr"))) (ETuple (ELit (LString "withDefault")) (ELit (LString "optionOr"))) (ETuple (ELit (LString "toResult")) (ELit (LString "okOr"))) (ETuple (ELit (LString "fromResult")) (ELit (LString "toOption"))) (ETuple (ELit (LString "optionToList")) (ELit (LString "toList"))) (ETuple (ELit (LString "true")) (ELit (LString "True"))) (ETuple (ELit (LString "false")) (ELit (LString "False")))))
(DTypeSig true "foreignTypeAliases" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "foreignTypeAliases" () (EListLit (ETuple (ELit (LString "Integer")) (ELit (LString "Int"))) (ETuple (ELit (LString "Double")) (ELit (LString "Float"))) (ETuple (ELit (LString "Boolean")) (ELit (LString "Bool"))) (ETuple (ELit (LString "Str")) (ELit (LString "String"))) (ETuple (ELit (LString "Text")) (ELit (LString "String")))))
(DTypeSig false "lowerTypes" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "lowerTypes" () (EListLit (ETuple (ELit (LString "int")) (ELit (LString "`Int`"))) (ETuple (ELit (LString "integer")) (ELit (LString "`Int`"))) (ETuple (ELit (LString "long")) (ELit (LString "`Int`"))) (ETuple (ELit (LString "isize")) (ELit (LString "`Int`"))) (ETuple (ELit (LString "usize")) (ELit (LString "`Int`"))) (ETuple (ELit (LString "number")) (ELit (LString "`Int`, or `Float` for one with a fraction"))) (ETuple (ELit (LString "i32")) (ELit (LString "`Int`, or `I32` for exactly 32 bits"))) (ETuple (ELit (LString "i64")) (ELit (LString "`Int`, or `I64` for exactly 64 bits"))) (ETuple (ELit (LString "u8")) (ELit (LString "`U8`"))) (ETuple (ELit (LString "byte")) (ELit (LString "`U8`"))) (ETuple (ELit (LString "u16")) (ELit (LString "`U16`"))) (ETuple (ELit (LString "u32")) (ELit (LString "`U32`"))) (ETuple (ELit (LString "u64")) (ELit (LString "`U64`"))) (ETuple (ELit (LString "float")) (ELit (LString "`Float`"))) (ETuple (ELit (LString "double")) (ELit (LString "`Float`"))) (ETuple (ELit (LString "f32")) (ELit (LString "`Float`"))) (ETuple (ELit (LString "f64")) (ELit (LString "`Float`"))) (ETuple (ELit (LString "string")) (ELit (LString "`String`"))) (ETuple (ELit (LString "str")) (ELit (LString "`String`"))) (ETuple (ELit (LString "bool")) (ELit (LString "`Bool`"))) (ETuple (ELit (LString "boolean")) (ELit (LString "`Bool`"))) (ETuple (ELit (LString "char")) (ELit (LString "`Char`"))) (ETuple (ELit (LString "unit")) (ELit (LString "`Unit`"))) (ETuple (ELit (LString "void")) (ELit (LString "`Unit`")))))
(DTypeSig true "lowerTypeHelp" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "lowerTypeHelp" ((PVar "name")) (EBinOp "|>" (EApp (EApp (EDictApp "find") (ELam ((PVar "row")) (EBinOp "==" (EApp (EVar "fst") (EVar "row")) (EVar "name")))) (EVar "lowerTypes")) (EApp (EMethodRef "map") (ELam ((PVar "row")) (EBinOp "++" (EBinOp "++" (ELit (LString "a lowercase name in a type is a type variable, and the type is ")) (EApp (EVar "$core.display") (EApp (EVar "snd") (EVar "row")))) (ELit (LString "")))))))
(DTypeSig true "interfaceAliases" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "interfaceAliases" () (EListLit (ETuple (ELit (LString "Show")) (ELit (LString "Debug"))) (ETuple (ELit (LString "Functor")) (ELit (LString "Mappable"))) (ETuple (ELit (LString "Monad")) (ELit (LString "Thenable"))) (ETuple (ELit (LString "PartialEq")) (ELit (LString "Eq"))) (ETuple (ELit (LString "PartialOrd")) (ELit (LString "Ord"))) (ETuple (ELit (LString "Hash")) (ELit (LString "Hashable")))))
(DTypeSig true "libraryRenames" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "libraryRenames" () (EListLit (ETuple (ELit (LString "isAlpha")) (ETuple (ELit (LString "isAlphaAscii")) (EListLit (ELit (LString "char"))))) (ETuple (ELit (LString "isalpha")) (ETuple (ELit (LString "isAlphaAscii")) (EListLit (ELit (LString "char"))))) (ETuple (ELit (LString "isLetter")) (ETuple (ELit (LString "isAlphaAscii")) (EListLit (ELit (LString "char"))))) (ETuple (ELit (LString "isAlphabetic")) (ETuple (ELit (LString "isAlphaAscii")) (EListLit (ELit (LString "char"))))) (ETuple (ELit (LString "isAlphaNum")) (ETuple (ELit (LString "isAlphaNumAscii")) (EListLit (ELit (LString "char"))))) (ETuple (ELit (LString "isAlnum")) (ETuple (ELit (LString "isAlphaNumAscii")) (EListLit (ELit (LString "char"))))) (ETuple (ELit (LString "isalnum")) (ETuple (ELit (LString "isAlphaNumAscii")) (EListLit (ELit (LString "char"))))) (ETuple (ELit (LString "isAlphanumeric")) (ETuple (ELit (LString "isAlphaNumAscii")) (EListLit (ELit (LString "char"))))) (ETuple (ELit (LString "isAlphaNumeric")) (ETuple (ELit (LString "isAlphaNumAscii")) (EListLit (ELit (LString "char"))))) (ETuple (ELit (LString "isLetterOrDigit")) (ETuple (ELit (LString "isAlphaNumAscii")) (EListLit (ELit (LString "char"))))) (ETuple (ELit (LString "isNumeric")) (ETuple (ELit (LString "isDigit")) (EListLit (ELit (LString "char"))))) (ETuple (ELit (LString "isWhitespace")) (ETuple (ELit (LString "isSpace")) (EListLit (ELit (LString "char"))))) (ETuple (ELit (LString "isUpper")) (ETuple (ELit (LString "isUpperAscii")) (EListLit (ELit (LString "char"))))) (ETuple (ELit (LString "isupper")) (ETuple (ELit (LString "isUpperAscii")) (EListLit (ELit (LString "char"))))) (ETuple (ELit (LString "isLower")) (ETuple (ELit (LString "isLowerAscii")) (EListLit (ELit (LString "char"))))) (ETuple (ELit (LString "islower")) (ETuple (ELit (LString "isLowerAscii")) (EListLit (ELit (LString "char"))))) (ETuple (ELit (LString "isPunctuation")) (ETuple (ELit (LString "isPunctAscii")) (EListLit (ELit (LString "char"))))) (ETuple (ELit (LString "isPunct")) (ETuple (ELit (LString "isPunctAscii")) (EListLit (ELit (LString "char"))))) (ETuple (ELit (LString "isdigit")) (ETuple (ELit (LString "isDigit")) (EListLit (ELit (LString "char"))))) (ETuple (ELit (LString "isspace")) (ETuple (ELit (LString "isSpace")) (EListLit (ELit (LString "char"))))) (ETuple (ELit (LString "upper")) (ETuple (ELit (LString "toUpper")) (EListLit (ELit (LString "string"))))) (ETuple (ELit (LString "toUpperCase")) (ETuple (ELit (LString "toUpper")) (EListLit (ELit (LString "string"))))) (ETuple (ELit (LString "lower")) (ETuple (ELit (LString "toLower")) (EListLit (ELit (LString "string"))))) (ETuple (ELit (LString "toLowerCase")) (ETuple (ELit (LString "toLower")) (EListLit (ELit (LString "string"))))) (ETuple (ELit (LString "strip")) (ETuple (ELit (LString "trim")) (EListLit (ELit (LString "string"))))) (ETuple (ELit (LString "lstrip")) (ETuple (ELit (LString "trimLeft")) (EListLit (ELit (LString "string"))))) (ETuple (ELit (LString "trimStart")) (ETuple (ELit (LString "trimLeft")) (EListLit (ELit (LString "string"))))) (ETuple (ELit (LString "rstrip")) (ETuple (ELit (LString "trimRight")) (EListLit (ELit (LString "string"))))) (ETuple (ELit (LString "trimEnd")) (ETuple (ELit (LString "trimRight")) (EListLit (ELit (LString "string"))))) (ETuple (ELit (LString "trim_start")) (ETuple (ELit (LString "trimLeft")) (EListLit (ELit (LString "string"))))) (ETuple (ELit (LString "trim_end")) (ETuple (ELit (LString "trimRight")) (EListLit (ELit (LString "string"))))) (ETuple (ELit (LString "to_uppercase")) (ETuple (ELit (LString "toUpper")) (EListLit (ELit (LString "string"))))) (ETuple (ELit (LString "uppercase")) (ETuple (ELit (LString "toUpper")) (EListLit (ELit (LString "string"))))) (ETuple (ELit (LString "to_lowercase")) (ETuple (ELit (LString "toLower")) (EListLit (ELit (LString "string"))))) (ETuple (ELit (LString "lowercase")) (ETuple (ELit (LString "toLower")) (EListLit (ELit (LString "string"))))) (ETuple (ELit (LString "split_whitespace")) (ETuple (ELit (LString "words")) (EListLit (ELit (LString "string"))))) (ETuple (ELit (LString "padStart")) (ETuple (ELit (LString "padLeft")) (EListLit (ELit (LString "string"))))) (ETuple (ELit (LString "rjust")) (ETuple (ELit (LString "padLeft")) (EListLit (ELit (LString "string"))))) (ETuple (ELit (LString "padEnd")) (ETuple (ELit (LString "padRight")) (EListLit (ELit (LString "string"))))) (ETuple (ELit (LString "ljust")) (ETuple (ELit (LString "padRight")) (EListLit (ELit (LString "string"))))) (ETuple (ELit (LString "starts_with")) (ETuple (ELit (LString "startsWith")) (EListLit (ELit (LString "string"))))) (ETuple (ELit (LString "ends_with")) (ETuple (ELit (LString "endsWith")) (EListLit (ELit (LString "string"))))) (ETuple (ELit (LString "startswith")) (ETuple (ELit (LString "startsWith")) (EListLit (ELit (LString "string"))))) (ETuple (ELit (LString "isPrefixOf")) (ETuple (ELit (LString "startsWith")) (EListLit (ELit (LString "list")) (ELit (LString "string"))))) (ETuple (ELit (LString "endswith")) (ETuple (ELit (LString "endsWith")) (EListLit (ELit (LString "string"))))) (ETuple (ELit (LString "isSuffixOf")) (ETuple (ELit (LString "endsWith")) (EListLit (ELit (LString "list")) (ELit (LString "string"))))) (ETuple (ELit (LString "isInfixOf")) (ETuple (ELit (LString "contains")) (EListLit (ELit (LString "string"))))) (ETuple (ELit (LString "includes")) (ETuple (ELit (LString "contains")) (EListLit (ELit (LString "string"))))) (ETuple (ELit (LString "substring")) (ETuple (ELit (LString "sliceClamped")) (EListLit (ELit (LString "string"))))) (ETuple (ELit (LString "substr")) (ETuple (ELit (LString "sliceClamped")) (EListLit (ELit (LString "string"))))) (ETuple (ELit (LString "splitOn")) (ETuple (ELit (LString "split")) (EListLit (ELit (LString "list")) (ELit (LString "string"))))) (ETuple (ELit (LString "splitlines")) (ETuple (ELit (LString "lines")) (EListLit (ELit (LString "string"))))) (ETuple (ELit (LString "parseInt")) (ETuple (ELit (LString "parse")) (EListLit (ELit (LString "int"))))) (ETuple (ELit (LString "int_of_string")) (ETuple (ELit (LString "parse")) (EListLit (ELit (LString "int"))))) (ETuple (ELit (LString "parseFloat")) (ETuple (ELit (LString "parse")) (EListLit (ELit (LString "float"))))) (ETuple (ELit (LString "float_of_string")) (ETuple (ELit (LString "parse")) (EListLit (ELit (LString "float"))))) (ETuple (ELit (LString "replace")) (ETuple (ELit (LString "replaceAll")) (EListLit (ELit (LString "string"))))) (ETuple (ELit (LString "joinWith")) (ETuple (ELit (LString "join")) (EListLit (ELit (LString "string"))))) (ETuple (ELit (LString "listDirectory")) (ETuple (ELit (LString "listDir")) (EListLit (ELit (LString "fs"))))) (ETuple (ELit (LString "readDir")) (ETuple (ELit (LString "listDir")) (EListLit (ELit (LString "fs"))))) (ETuple (ELit (LString "readdir")) (ETuple (ELit (LString "listDir")) (EListLit (ELit (LString "fs"))))) (ETuple (ELit (LString "listdir")) (ETuple (ELit (LString "listDir")) (EListLit (ELit (LString "fs"))))) (ETuple (ELit (LString "options")) (ETuple (ELit (LString "spawnOptions")) (EListLit (ELit (LString "process"))))) (ETuple (ELit (LString "defaultOptions")) (ETuple (ELit (LString "spawnOptions")) (EListLit (ELit (LString "process"))))) (ETuple (ELit (LString "defaultSpawnOptions")) (ETuple (ELit (LString "spawnOptions")) (EListLit (ELit (LString "process"))))) (ETuple (ELit (LString "getField")) (ETuple (ELit (LString "get")) (EListLit (ELit (LString "json"))))) (ETuple (ELit (LString "hd")) (ETuple (ELit (LString "head")) (EListLit (ELit (LString "list"))))) (ETuple (ELit (LString "tl")) (ETuple (ELit (LString "tail")) (EListLit (ELit (LString "list"))))) (ETuple (ELit (LString "rev")) (ETuple (ELit (LString "reverse")) (EListLit (ELit (LString "list"))))) (ETuple (ELit (LString "nth")) (ETuple (ELit (LString "get")) (EListLit (ELit (LString "list"))))) (ETuple (ELit (LString "mapi")) (ETuple (ELit (LString "mapWithIndex")) (EListLit (ELit (LString "array")) (ELit (LString "list"))))) (ETuple (ELit (LString "position")) (ETuple (ELit (LString "findIndex")) (EListLit (ELit (LString "array")) (ELit (LString "list"))))) (ETuple (ELit (LString "find_index")) (ETuple (ELit (LString "findIndex")) (EListLit (ELit (LString "array")) (ELit (LString "list"))))) (ETuple (ELit (LString "skip")) (ETuple (ELit (LString "drop")) (EListLit (ELit (LString "list"))))) (ETuple (ELit (LString "skipWhile")) (ETuple (ELit (LString "dropWhile")) (EListLit (ELit (LString "list"))))) (ETuple (ELit (LString "skip_while")) (ETuple (ELit (LString "dropWhile")) (EListLit (ELit (LString "list"))))) (ETuple (ELit (LString "drop_while")) (ETuple (ELit (LString "dropWhile")) (EListLit (ELit (LString "list"))))) (ETuple (ELit (LString "take_while")) (ETuple (ELit (LString "takeWhile")) (EListLit (ELit (LString "list"))))) (ETuple (ELit (LString "split_at")) (ETuple (ELit (LString "splitAt")) (EListLit (ELit (LString "list"))))) (ETuple (ELit (LString "max_by")) (ETuple (ELit (LString "maximumBy")) (EListLit (ELit (LString "list"))))) (ETuple (ELit (LString "min_by")) (ETuple (ELit (LString "minimumBy")) (EListLit (ELit (LString "list"))))) (ETuple (ELit (LString "maxBy")) (ETuple (ELit (LString "maximumOn")) (EListLit (ELit (LString "list"))))) (ETuple (ELit (LString "minBy")) (ETuple (ELit (LString "minimumOn")) (EListLit (ELit (LString "list"))))) (ETuple (ELit (LString "sort_by")) (ETuple (ELit (LString "sortBy")) (EListLit (ELit (LString "list"))))) (ETuple (ELit (LString "sort_by_key")) (ETuple (ELit (LString "sortOn")) (EListLit (ELit (LString "list"))))) (ETuple (ELit (LString "group_by")) (ETuple (ELit (LString "groupBy")) (EListLit (ELit (LString "list"))))) (ETuple (ELit (LString "chunk")) (ETuple (ELit (LString "chunks")) (EListLit (ELit (LString "list"))))) (ETuple (ELit (LString "chunked")) (ETuple (ELit (LString "chunks")) (EListLit (ELit (LString "list"))))) (ETuple (ELit (LString "frequencies")) (ETuple (ELit (LString "tally")) (EListLit (ELit (LString "list"))))) (ETuple (ELit (LString "enumerate")) (ETuple (ELit (LString "indexed")) (EListLit (ELit (LString "list"))))) (ETuple (ELit (LString "zipWithIndex")) (ETuple (ELit (LString "indexed")) (EListLit (ELit (LString "list"))))) (ETuple (ELit (LString "imap")) (ETuple (ELit (LString "mapWithIndex")) (EListLit (ELit (LString "array")) (ELit (LString "list"))))) (ETuple (ELit (LString "sorted")) (ETuple (ELit (LString "sort")) (EListLit (ELit (LString "array")) (ELit (LString "list"))))) (ETuple (ELit (LString "reversed")) (ETuple (ELit (LString "reverse")) (EListLit (ELit (LString "array")) (ELit (LString "list")) (ELit (LString "string"))))) (ETuple (ELit (LString "uniq")) (ETuple (ELit (LString "unique")) (EListLit (ELit (LString "list"))))) (ETuple (ELit (LString "nub")) (ETuple (ELit (LString "unique")) (EListLit (ELit (LString "list"))))) (ETuple (ELit (LString "nubBy")) (ETuple (ELit (LString "uniqueBy")) (EListLit (ELit (LString "list"))))) (ETuple (ELit (LString "distinct")) (ETuple (ELit (LString "unique")) (EListLit (ELit (LString "list"))))) (ETuple (ELit (LString "dedup")) (ETuple (ELit (LString "unique")) (EListLit (ELit (LString "list"))))) (ETuple (ELit (LString "catMaybes")) (ETuple (ELit (LString "somes")) (EListLit (ELit (LString "list"))))) (ETuple (ELit (LString "mapMaybe")) (ETuple (ELit (LString "filterMap")) (EListLit (ELit (LString "list"))))) (ETuple (ELit (LString "lefts")) (ETuple (ELit (LString "errs")) (EListLit (ELit (LString "list"))))) (ETuple (ELit (LString "rights")) (ETuple (ELit (LString "oks")) (EListLit (ELit (LString "list"))))) (ETuple (ELit (LString "scanl")) (ETuple (ELit (LString "scan")) (EListLit (ELit (LString "list")) (ELit (LString "seq"))))) (ETuple (ELit (LString "scanLeft")) (ETuple (ELit (LString "scan")) (EListLit (ELit (LString "list")) (ELit (LString "seq"))))) (ETuple (ELit (LString "mapAccumL")) (ETuple (ELit (LString "mapAccum")) (EListLit (ELit (LString "list"))))) (ETuple (ELit (LString "mapAccumR")) (ETuple (ELit (LString "mapAccumRight")) (EListLit (ELit (LString "list"))))) (ETuple (ELit (LString "foldlWithKey")) (ETuple (ELit (LString "foldWithKey")) (EListLit (ELit (LString "map"))))) (ETuple (ELit (LString "foldrWithKey")) (ETuple (ELit (LString "foldRightWithKey")) (EListLit (ELit (LString "map"))))) (ETuple (ELit (LString "scanr")) (ETuple (ELit (LString "scanRight")) (EListLit (ELit (LString "list"))))) (ETuple (ELit (LString "chunksOf")) (ETuple (ELit (LString "chunks")) (EListLit (ELit (LString "list"))))) (ETuple (ELit (LString "mod")) (ETuple (ELit (LString "floorMod")) (EListLit (ELit (LString "int"))))) (ETuple (ELit (LString "yieldNow")) (ETuple (ELit (LString "yield")) (EListLit (ELit (LString "async")))))))
(DTypeSig true "haskellCtorAliases" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "haskellCtorAliases" () (EListLit (ETuple (ELit (LString "Just")) (ELit (LString "Some"))) (ETuple (ELit (LString "Nothing")) (ELit (LString "None"))) (ETuple (ELit (LString "Left")) (ELit (LString "Err"))) (ETuple (ELit (LString "Right")) (ELit (LString "Ok"))) (ETuple (ELit (LString "LT")) (ELit (LString "Lt"))) (ETuple (ELit (LString "EQ")) (ELit (LString "Eq"))) (ETuple (ELit (LString "GT")) (ELit (LString "Gt")))))
(DTypeSig true "foreignCtorAliases" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "foreignCtorAliases" () (EListLit (ETuple (ELit (LString "Less")) (ELit (LString "Lt"))) (ETuple (ELit (LString "Equal")) (ELit (LString "Eq"))) (ETuple (ELit (LString "Greater")) (ELit (LString "Gt")))))
(DTypeSig false "memberAliases" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "memberAliases" () (EListLit (ETuple (ELit (LString "put")) (ELit (LString "insert"))) (ETuple (ELit (LString "add")) (ELit (LString "insert"))) (ETuple (ELit (LString "set")) (ELit (LString "insert"))) (ETuple (ELit (LString "lookup")) (ELit (LString "get"))) (ETuple (ELit (LString "find")) (ELit (LString "get"))) (ETuple (ELit (LString "findWithDefault")) (ELit (LString "getOr"))) (ETuple (ELit (LString "member")) (ELit (LString "has"))) (ETuple (ELit (LString "contains")) (ELit (LString "has"))) (ETuple (ELit (LString "containsKey")) (ELit (LString "has"))) (ETuple (ELit (LString "remove")) (ELit (LString "delete"))) (ETuple (ELit (LString "erase")) (ELit (LString "delete"))) (ETuple (ELit (LString "toList")) (ELit (LString "entries"))) (ETuple (ELit (LString "items")) (ELit (LString "entries"))) (ETuple (ELit (LString "assocs")) (ELit (LString "entries"))) (ETuple (ELit (LString "elems")) (ELit (LString "values"))) (ETuple (ELit (LString "mem")) (ELit (LString "has"))) (ETuple (ELit (LString "length")) (ELit (LString "size"))) (ETuple (ELit (LString "len")) (ELit (LString "size"))) (ETuple (ELit (LString "len")) (ELit (LString "length"))) (ETuple (ELit (LString "size")) (ELit (LString "length"))) (ETuple (ELit (LString "size")) (ELit (LString "fileSize"))) (ETuple (ELit (LString "nth")) (ELit (LString "get"))) (ETuple (ELit (LString "at")) (ELit (LString "get"))) (ETuple (ELit (LString "elemAt")) (ELit (LString "get"))) (ETuple (ELit (LString "indexOf")) (ELit (LString "elemIndex"))) (ETuple (ELit (LString "merge")) (ELit (LString "union"))) (ETuple (ELit (LString "getOrElse")) (ELit (LString "getOr"))) (ETuple (ELit (LString "getOrDefault")) (ELit (LString "getOr"))) (ETuple (ELit (LString "set")) (ELit (LString "setInPlace"))) (ETuple (ELit (LString "fromString")) (ELit (LString "encodeUtf8"))) (ETuple (ELit (LString "encode")) (ELit (LString "encodeUtf8"))) (ETuple (ELit (LString "toString")) (ELit (LString "decodeUtf8"))) (ETuple (ELit (LString "decode")) (ELit (LString "decodeUtf8"))) (ETuple (ELit (LString "loads")) (ELit (LString "parse"))) (ETuple (ELit (LString "fromString")) (ELit (LString "parse"))) (ETuple (ELit (LString "decode")) (ELit (LString "parse"))) (ETuple (ELit (LString "dumps")) (ELit (LString "render"))) (ETuple (ELit (LString "stringify")) (ELit (LString "render"))) (ETuple (ELit (LString "toString")) (ELit (LString "render"))) (ETuple (ELit (LString "encode")) (ELit (LString "render"))) (ETuple (ELit (LString "prettyPrint")) (ELit (LString "pretty"))) (ETuple (ELit (LString "field")) (ELit (LString "get"))) (ETuple (ELit (LString "toInt")) (ELit (LString "asInt"))) (ETuple (ELit (LString "asStr")) (ELit (LString "asString"))) (ETuple (ELit (LString "mkdir")) (ELit (LString "makeDirAll"))) (ETuple (ELit (LString "mkdirs")) (ELit (LString "makeDirAll"))) (ETuple (ELit (LString "makedirs")) (ELit (LString "makeDirAll"))) (ETuple (ELit (LString "copy")) (ELit (LString "copyFile"))) (ETuple (ELit (LString "cp")) (ELit (LString "copyFile"))) (ETuple (ELit (LString "walk")) (ELit (LString "walkFiles"))) (ETuple (ELit (LString "rmtree")) (ELit (LString "removeTree"))) (ETuple (ELit (LString "tempDir")) (ELit (LString "withTempDir"))) (ETuple (ELit (LString "mktemp")) (ELit (LString "withTempDir"))) (ETuple (ELit (LString "exec")) (ELit (LString "run"))) (ETuple (ELit (LString "system")) (ELit (LString "run"))) (ETuple (ELit (LString "call")) (ELit (LString "run"))) (ETuple (ELit (LString "output")) (ELit (LString "run"))) (ETuple (ELit (LString "check_output")) (ELit (LString "run"))) (ETuple (ELit (LString "shell")) (ELit (LString "run"))) (ETuple (ELit (LString "spawn")) (ELit (LString "start"))) (ETuple (ELit (LString "popen")) (ELit (LString "start"))) (ETuple (ELit (LString "kill")) (ELit (LString "signal"))) (ETuple (ELit (LString "ext")) (ELit (LString "extname"))) (ETuple (ELit (LString "isabs")) (ELit (LString "isAbsolute"))) (ETuple (ELit (LString "parent")) (ELit (LString "dirname"))) (ETuple (ELit (LString "name")) (ELit (LString "basename"))) (ETuple (ELit (LString "replace")) (ELit (LString "replaceAll"))) (ETuple (ELit (LString "replace")) (ELit (LString "replaceFirst"))) (ETuple (ELit (LString "mustCompile")) (ELit (LString "compileOrPanic")))))
(DTypeSig false "memberCalls" (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "String")) (TyCon "String"))))
(DFunDef false "memberCalls" () (EListLit (ETuple (ETuple (ELit (LString "string")) (ELit (LString "toInt"))) (EVar "parseIntCall")) (ETuple (ETuple (ELit (LString "string")) (ELit (LString "parseInt"))) (EVar "parseIntCall")) (ETuple (ETuple (ELit (LString "string")) (ELit (LString "toFloat"))) (EVar "parseFloatCall")) (ETuple (ETuple (ELit (LString "string")) (ELit (LString "parseFloat"))) (EVar "parseFloatCall")) (ETuple (ETuple (ELit (LString "json")) (ELit (LString "getString"))) (EApp (EApp (EVar "jsonFieldCall") (ELit (LString "asString"))) (ELit (LString "a `String`")))) (ETuple (ETuple (ELit (LString "json")) (ELit (LString "getInt"))) (EApp (EApp (EVar "jsonFieldCall") (ELit (LString "asInt"))) (ELit (LString "an `Int`")))) (ETuple (ETuple (ELit (LString "json")) (ELit (LString "getBool"))) (EApp (EApp (EVar "jsonFieldCall") (ELit (LString "asBool"))) (ELit (LString "a `Bool`")))) (ETuple (ETuple (ELit (LString "json")) (ELit (LString "getFloat"))) (EApp (EApp (EVar "jsonFieldCall") (ELit (LString "asFloat"))) (ELit (LString "a `Float`")))) (ETuple (ETuple (ELit (LString "fs")) (ELit (LString "mkfifo"))) (EVar "mkfifoCall")) (ETuple (ETuple (ELit (LString "list")) (ELit (LString "cartesian"))) (EVar "everyPairCall")) (ETuple (ETuple (ELit (LString "list")) (ELit (LString "cartesianProduct"))) (EVar "everyPairCall")) (ETuple (ETuple (ELit (LString "async")) (ELit (LString "spawn"))) (ELit (LString "`Scope.spawn owner task` of `import async.scope` starts a task in the scope `owner`, which `scope (owner => …)` opens")))))
(DTypeSig false "jsonFieldCall" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "jsonFieldCall" ((PVar "reader") (PVar "result")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`andThen (Json.get \"name\" j) Json.")) (EApp (EVar "$core.display") (EVar "reader"))) (ELit (LString "` of `import json` reads "))) (EApp (EVar "$core.display") (EVar "result"))) (ELit (LString " from a field"))))
(DTypeSig false "mkfifoCall" (TyCon "String"))
(DFunDef false "mkfifoCall" () (ELit (LString "`runCommand \"mkfifo\" [path]` makes a named pipe")))
(DTypeSig false "everyPairCall" (TyCon "String"))
(DFunDef false "everyPairCall" () (ELit (LString "`map2 (x y => (x, y)) xs ys` pairs each `x` with each `y`")))
(DTypeSig false "valueCalls" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "valueCalls" () (EListLit (ETuple (ELit (LString "mkfifo")) (EVar "mkfifoCall")) (ETuple (ELit (LString "cartesian")) (EVar "everyPairCall")) (ETuple (ELit (LString "cartesianProduct")) (EVar "everyPairCall"))))
(DTypeSig false "parseIntCall" (TyCon "String"))
(DFunDef false "parseIntCall" () (ELit (LString "`Int.parse s` of `import int` reads an `Int` from a `String`")))
(DTypeSig false "parseFloatCall" (TyCon "String"))
(DFunDef false "parseFloatCall" () (ELit (LString "`Float.parse s` of `import float` reads a `Float` from a `String`")))
(DTypeSig true "callElsewhere" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "callElsewhere" ((PVar "mid") (PVar "written")) (EApp (EApp (EMethodRef "map") (EVar "snd")) (EApp (EApp (EDictApp "find") (ELam ((PVar "row")) (EBinOp "==" (EApp (EVar "fst") (EVar "row")) (ETuple (EVar "mid") (EVar "written"))))) (EVar "memberCalls"))))
(DTypeSig true "callFor" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "callFor" ((PVar "written")) (EApp (EApp (EMethodRef "map") (EVar "snd")) (EApp (EApp (EDictApp "find") (ELam ((PVar "row")) (EBinOp "==" (EApp (EVar "fst") (EVar "row")) (EVar "written")))) (EVar "valueCalls"))))
(DTypeSig false "suggestionNotes" (TyApp (TyCon "List") (TyTuple (TyTuple (TyCon "String") (TyCon "String")) (TyCon "String"))))
(DFunDef false "suggestionNotes" () (EListLit (ETuple (ETuple (ELit (LString "replace")) (ELit (LString "replaceAll"))) (ELit (LString "`replaceFirst` replaces the first occurrence alone")))))
(DTypeSig true "suggestionNote" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "suggestionNote" ((PVar "written") (PVar "sug")) (EApp (EApp (EMethodRef "map") (EVar "snd")) (EApp (EApp (EDictApp "find") (ELam ((PVar "row")) (EBinOp "==" (EApp (EVar "fst") (EVar "row")) (ETuple (EVar "written") (EVar "sug"))))) (EVar "suggestionNotes"))))
(DTypeSig true "exportAliases" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "exportAliases" ((PVar "mid")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EVar "haskellValueAliases") (EVar "haskellCtorAliases")) (EVar "foreignCtorAliases")) (EVar "haskellTypeAliases")) (EVar "memberAliases")) (EApp (EVar "renamesMeantIn") (EVar "mid"))))
(DTypeSig true "camelCase" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "camelCase" ((PVar "name")) (EMatch (EApp (EApp (EVar "split") (ELit (LString "_"))) (EVar "name")) (arm (PCons (PVar "first") (PAs "rest" (PCons PWild PWild))) ((GBool (EBinOp "&&" (EApp (EVar "isLowerWord") (EVar "first")) (EApp (EApp (EDictApp "all") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (ELit (LString ""))))) (EVar "rest"))))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "first"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "stringConcat") (EApp (EApp (EMethodRef "map") (EVar "capitalize")) (EVar "rest"))))) (ELit (LString ""))))) (arm PWild () (EVar "None"))))
(DTypeSig false "isLowerWord" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isLowerWord" ((PVar "word")) (EBlock (DoLet false false (PVar "first") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (ELit (LInt 1))) (EVar "word"))) (DoExpr (EBinOp "&&" (EBinOp ">=" (EVar "first") (ELit (LString "a"))) (EBinOp "<=" (EVar "first") (ELit (LString "z")))))))
(DTypeSig true "libraryName" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "libraryName" ((PVar "written")) (ELetGroup ((lgb "renamed" (clause ((PVar "name")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "row")) (ETuple (EApp (EVar "fst") (EApp (EVar "snd") (EVar "row"))) (EApp (EVar "Some") (EApp (EVar "snd") (EApp (EVar "snd") (EVar "row"))))))) (EApp (EApp (EDictApp "find") (ELam ((PVar "row")) (EBinOp "==" (EApp (EVar "fst") (EVar "row")) (EVar "name")))) (EVar "libraryRenames")))))) (EMatch (EApp (EVar "renamed") (EVar "written")) (arm (PCon "None") () (EApp (EApp (EMethodRef "andThen") (EApp (EVar "camelCase") (EVar "written"))) (ELam ((PVar "name")) (EApp (EApp (EMethodRef "orElse") (EApp (EVar "renamed") (EVar "name"))) (EApp (EVar "Some") (ETuple (EVar "name") (EVar "None"))))))) (arm (PVar "found") () (EVar "found")))))
(DTypeSig true "aliasTargets" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "aliasTargets" ((PVar "written")) (EBlock (DoLet false false (PVar "camel") (EApp (EMethodRef "toList") (EApp (EVar "camelCase") (EVar "written")))) (DoExpr (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EBinOp "++" (EBinOp "++" (EVar "haskellValueAliases") (EVar "memberAliases")) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "name") (PTuple (PVar "sug") PWild))) (ETuple (EVar "name") (EVar "sug")))) (EVar "libraryRenames"))) (EApp (EMethodRef "filter") (ELam ((PVar "row")) (EApp (EApp (EDictApp "elem") (EApp (EVar "fst") (EVar "row"))) (EBinOp "::" (EVar "written") (EVar "camel")))))) (EApp (EMethodRef "map") (EVar "snd"))) (ELam ((PVar "$sec$s")) (EBinOp "++" (EVar "camel") (EVar "$sec$s")))))))
(DTypeSig true "preludeAliases" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "preludeAliases" () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EVar "haskellValueAliases") (EVar "foreignValueAliases")) (EVar "haskellCtorAliases")) (EVar "foreignCtorAliases")) (EVar "haskellTypeAliases")) (EVar "foreignTypeAliases")) (EVar "interfaceAliases")))
(DTypeSig false "renamesMeantIn" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "renamesMeantIn" ((PVar "mid")) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "renameMeantIn") (EVar "mid"))) (EVar "libraryRenames")))
(DTypeSig false "renameMeantIn" (TyFun (TyCon "String") (TyFun (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "renameMeantIn" ((PVar "mid") (PTuple (PVar "written") (PTuple (PVar "sug") (PVar "homes")))) (EIf (EApp (EApp (EDictApp "elem") (EVar "mid")) (EVar "homes")) (EListLit (ETuple (EVar "written") (EVar "sug"))) (EListLit)))
