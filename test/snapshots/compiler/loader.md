# META
source_lines=2019
stages=DESUGAR,MARK
# SOURCE
-- Parse a root .mdk file's transitive imports and return
-- them in dependency-first (topological) order.
--
-- Simplifications vs the reference (sufficient for the flat, single-root compiler
-- tree; noted so they're not mistaken for completeness):
--   * Nested module paths ARE supported: a dotted module ID `a.b` maps to the
--     nested file `<root>/a/b.mdk`, and a file path's module ID replaces `/`→`.`
--     (mirrors loader.ml file_of_module_id / module_id_of_path).  Flat bare names
--     (no `.` / no nested `/`) round-trip unchanged.
--   * No LSP buffer-override `read`, no multi-root AmbiguousModule check.
--   * Cycles ARE detected (an in-progress stack) and reported as an Err.

import support.stage_count.{stageBump}
import support.path.{dirOf, stripMdk}
import support.ordmap.{OrdMap, omEmpty, omInsert, omLookup, omFromPairs}
import frontend.ast.{
  Decl(..),
  UsePath(..),
  Loc,
  ModuleHome(..),
  ModuleId(..),
  moduleKey,
}
import frontend.parser.{
  ParseError,
  parseResult,
  parseLocated,
  parseLocatedResult,
  parseErrorLine,
  parseErrorCol,
  parseErrorMessage,
}
import frontend.visibility.{useModId}
import support.diag_codes.{DiagCode(..)}
import string as Str
import support.util.{
  contains,
  reverseL,
  startsWith,
  endsWith,
  joinDot,
  joinWith,
  lookupAssoc,
  splitNl,
  sortUniqS,
  testFileSuffix,
}

-- ── small list helpers (no stdlib import — compiler is single-root) ──

lastOr : a -> List a -> a
lastOr d [] = d
lastOr _ [x] = x
lastOr d (_ :: xs) = lastOr d xs

-- split a String on a single-char separator (mirrors String.split_on_char).
-- Always returns ≥1 segment; empty input → [""].  No-sep input → [s].
splitOnChar : String -> String -> List String
splitOnChar sep s = Str.split sep s

-- join segments with "/" (mirrors String.concat "/")
joinSlash : List String -> String
joinSlash [] = ""
joinSlash [x] = x
joinSlash (x :: xs) = stringConcat [x, "/", joinSlash xs]

-- replace every "/" with "." in a path (mirrors loader.ml module_id_of_path's
-- `String.map (fun c -> if c = '/' then '.' else c)`)
slashToDot : String -> String
slashToDot s = joinDot (splitOnChar "/" s)

-- ── path / module-id utilities ──

dropPrefix : Int -> String -> String
dropPrefix k s = stringSlice k (stringLength s) s

-- the file path a module ID maps to under a single root (no existence check).
-- A dotted module ID maps to a nested path: split on `.`, join with `/`, append
-- `.mdk` (mirrors loader.ml file_of_module_id).  A flat bare name (no `.`) →
-- `[name]` → `name`, so `<root>/name.mdk` — unchanged from the flat behaviour.
-- Another module asks `moduleFileOf` instead.
fileOfModuleId : String -> String -> String
fileOfModuleId root modId =
  stringConcat [root, "/", joinSlash (splitOnChar "." modId), ".mdk"]

-- the module ID a file path carries: strip the first matching root prefix, then
-- the `.mdk` suffix, then replace `/`→`.` (mirrors loader.ml module_id_of_path).
-- A flat file under the root has no `/` left after stripping → slashToDot is a
-- no-op, so flat behaviour is unchanged.
relUnderRoots : List String -> String -> String
relUnderRoots [] path = path
relUnderRoots (r :: rs) path =
  let pre = stringConcat [r, "/"]
  if startsWith pre path then
    dropPrefix (stringLength pre) path
  else
    relUnderRoots rs path

-- The dotted spelling of `path` below the first root containing it: the
-- entry's spelling when it must be resolved like an import (`walkFromEntry`).
-- Lossy, so it is never a module's key; another module asks `canonicalPathId`.
moduleIdOfPath : List String -> String -> String
moduleIdOfPath roots path =
  let rel = relUnderRoots roots path
  slashToDot (optionOr rel (Str.stripSuffix ".mdk" rel))

-- The text of a Medaka source file, or why it could not be read: `Err None`
-- for a file that is not valid UTF-8, `Err (Some msg)` with `readFile`'s own
-- message for any other failure.  `readFile` words the encoding refusal for a
-- library caller (use `readFileBytes`); a source file wants the compiler's own
-- wording, and `--json` its own code.
export
readSourceE : String -> <FileRead> Result (Option String) String
readSourceE path =
  stageBump "read.source"
  match readFile path
    Ok src => Ok src
    Err e => if endsWith readFileNotUtf8Suffix e then Err None else Err (Some e)

-- What `readFile` puts after the path when it refuses a file that is not
-- valid UTF-8: `mdk_read_file` in runtime/medaka_rt.c, and `$mdk_str_not_utf8`
-- in compiler/backend/wasm_preamble.mdk for the wasm runtime.  Matched rather
-- than confirmed with `readFileBytes`, whose wasm host surface carries the
-- file-writing imports too, which the playground's compiler does not provide.
readFileNotUtf8Suffix : String
readFileNotUtf8Suffix = ": not valid UTF-8 (use readFileBytes for raw bytes)"

-- The message for a source file that is not valid UTF-8.
export
sourceNotUtf8Message : String -> String
sourceNotUtf8Message path =
  "\{path}: not valid UTF-8; re-save the file as UTF-8"

-- `readSourceE` with the failure as the line a verb prints: the encoding
-- refusal as an `Error:` naming the path, any other failure `readFile`'s own
-- message, unchanged.
export
readSource : String -> <FileRead> Result String String
readSource path = match readSourceE path
  Ok src => Ok src
  Err None => Err "Error: \{sourceNotUtf8Message path}"
  Err (Some e) => Err e

-- The text of a verb's target file. A file that cannot be read fails with
-- `medaka <verb>: <path>: <reason>`: `readFile`'s reason carries no path of
-- its own. A file that is not valid UTF-8 keeps `readSource`'s line, which
-- already names the path.
export
readVerbTarget : String -> String -> <FileRead> Result String String
readVerbTarget verb path = match readSourceE path
  Ok src => Ok src
  Err None => Err "Error: \{sourceNotUtf8Message path}"
  Err (Some e) => Err "medaka \{verb}: \{path}: \{e}"

-- Walk up from `startDir` to the nearest directory containing `medaka.toml` (the
-- project / module root).  This
-- is what lets tooling (LSP, run) resolve nested modules whose IDs are rooted at
-- the PROJECT dir, not the edited file's immediate directory — e.g. a file
-- `compiler/frontend/parser.mdk` importing `frontend.ast` resolves only when the
-- root is `compiler/` (where `medaka.toml` lives), not `compiler/frontend/`.
-- `None` when no `medaka.toml` is found walking up to the top — distinct from
-- "found a root", so a caller cannot mistake "gave up" for "found" (#220).
export
findProjectRoot : String -> <IO> Option String
findProjectRoot startDir = findRootGo startDir

-- Convenience wrapper for the (common) callers that want the old
-- fallback-to-`startDir` behaviour outright — module-resolution roots, where
-- "no project" and "resolve against the start dir" are the same thing.  Callers
-- that need to tell "found" from "gave up" (e.g. the internal-extern trust
-- boundary, or a `medaka lint` with no target args) must match on
-- `findProjectRoot` directly instead of reaching for this.
export
findProjectRootOrSelf : String -> <IO> String
findProjectRootOrSelf startDir = optionOr startDir (findProjectRoot startDir)

-- The module-resolution roots for a single entry file: the entry's OWN
-- directory first, then the project root found by walking up from there
-- (`findProjectRoot`).  Two roots, not one, because they answer different
-- questions and neither subsumes the other:
--   * the entry's dir resolves a BARE sibling import (`import helper`) next to
--     the entry file, regardless of where (or whether) a `medaka.toml` lives;
--   * the project root resolves a DOTTED cross-package import rooted at the
--     project dir (`import frontend.ast` from `compiler/frontend/parser.mdk`,
--     where the root is `compiler/`, not `compiler/frontend/`).
-- Before this exported publicly, callers used just `findProjectRoot entryDir`
-- as the sole non-stdlib root — correct for the dotted case, but it silently
-- swallows a sibling import once a `medaka.toml` sits above the entry's own
-- dir (P0-13: `medaka run src/main.mdk` from a project root with
-- `src/helper.mdk` failed with `unknown module: helper`, because helper
-- resolved against the project root, not `src/`).  De-duplicated to a single
-- root when the entry already sits AT the project root (or no `medaka.toml`
-- was found, in which case `findProjectRoot` falls back to `entryDir` itself).
export
entrySearchRoots : String -> <IO> List String
entrySearchRoots entryDir =
  let projRoot = findProjectRootOrSelf entryDir
  if projRoot == entryDir then [projRoot] else [entryDir, projRoot]

-- The roots a target file's imports resolve against: the entry search roots of
-- its directory (see `entrySearchRoots`), then the stdlib. Every verb that
-- loads a target by path resolves through this one definition.
export
targetSearchRoots : String -> String -> <IO> List String
targetSearchRoots stdlibDir target =
  entrySearchRoots (dirOf target) ++ [stdlibDir]

findRootGo : String -> <IO> Option String
findRootGo cur =
  if fileExists (stringConcat [cur, "/medaka.toml"]) then
    Some cur
  else
    let p = parentDir cur
    if p == cur || stringLength p == 0 then None else findRootGo p

-- parent directory: strip the last `/`-component (mirrors the loader's dir logic).
parentDir : String -> String
parentDir = dirOf

-- ── cross-project dependencies (medaka.toml [dependencies]) ──────────────────
--
-- A project's `medaka.toml` may carry a `[dependencies]` section of the form
--
--     [dependencies]
--     parsec = "../parsec"
--
-- where each value is a path string relative to the project root (the directory
-- containing the medaka.toml).  `readDeps root` reads that file, finds the
-- `[dependencies]` section, and returns a list of (depName, depRootAbsPath) with
-- the relative path resolved against `root` (left literal — the OS resolves any
-- `..` when the path later reaches fileExists/readFile).  No stdlib/parsec import:
-- a tiny hand-rolled line scanner (mirrors loader.mdk's no-stdlib style).
--
-- Threading: an import whose FIRST dotted segment equals a declared dep name is
-- resolved by stripping that segment and resolving the REMAINDER under the dep's
-- root (`parsec.lib.parser` → `<depRoot>/lib/parser.mdk`).  A dep's
-- OWN imports (stdlib `array`/`list`/… or its sibling modules) still flow through
-- the normal `roots` list, so this is purely additive on top of single-root.

-- strip surrounding ASCII double-quotes from a trimmed value, if present.
unquote : String -> String
unquote s =
  let n = stringLength s
  if n >= 2 && stringSlice 0 1 s == "\"" && stringSlice (n - 1) n s == "\"" then
    stringSlice 1 (n - 1) s
  else
    s

-- the substring before the first `=` (trimmed); "" if there is no `=`.
keyBeforeEq : String -> String
keyBeforeEq line = match stringIndexOf "=" line
  Some i => Str.trimAscii (stringSlice 0 i line)
  None => ""

-- the substring after the first `=` (trimmed + unquoted); "" if there is no `=`.
valAfterEq : String -> String
valAfterEq line = unquote (rawValAfterEq line)

-- The trimmed but still quoted value.  `scanAllowInternal` needs this form so
-- that a quoted string cannot impersonate the canonical unquoted boolean.
rawValAfterEq : String -> String
rawValAfterEq line = match stringIndexOf "=" line
  Some i => Str.trimAscii (stringSlice (i + 1) (stringLength line) line)
  None => ""

-- scan the lines of a medaka.toml: once we cross the `[dependencies]` header,
-- collect `name = "path"` entries until the next `[section]` header (or EOF).
-- `inDeps` tracks whether we are currently inside the dependencies section.
collectDeps : String -> List String -> List (String, String)
collectDeps _root [] = []
collectDeps root (line :: rest) =
  let t = Str.trimAscii line
  if t == "[dependencies]" then
    collectDepsIn root rest
  else
    collectDeps root rest

collectDepsIn : String -> List String -> List (String, String)
collectDepsIn _root [] = []
collectDepsIn root (line :: rest) =
  let t = Str.trimAscii line
  if startsWith "[" t then
    collectDeps root (line :: rest)
  else
    let k = keyBeforeEq t
    if k == "" then
      collectDepsIn root rest
    else
      (k, joinPathL root (valAfterEq t)) :: collectDepsIn root rest

-- join a project root with a (possibly `..`-relative) dep path.  An absolute dep
-- path (leading `/`) is used as-is; otherwise it is appended under root and the
-- OS resolves `..` later at fileExists/readFile time.
joinPathL : String -> String -> String
joinPathL root p =
  if startsWith "/" p then
    p
  else if root == "" then
    p
  else
    stringConcat [root, "/", p]

-- read + parse `<root>/medaka.toml`'s [dependencies]; [] if missing/none.
export
readDeps : String -> <IO> List (String, String)
readDeps root =
  let tomlPath = stringConcat [root, "/medaka.toml"]
  if fileExists tomlPath then match readFile tomlPath
    Err _ => []
    Ok src => collectDeps root (splitNl src)
  else
    []

-- ── foreign libraries (medaka.toml [foreign-libraries]) ─────────────────────
--
-- A project's `medaka.toml` may declare the foreign (C) libraries its `<FFI>`
-- externs need, so that `medaka build` can thread them onto the link line:
--
--     [foreign-libraries]
--     m = ""
--     mylib = "vendor/lib"
--
-- The KEY is the linker's library name — exactly the `<name>` of `-l<name>`,
-- so `m` means libm, not the file name.  The VALUE is an optional search
-- directory (`-L`), relative to the project root (the directory holding the
-- medaka.toml) unless absolute; `""` means "wherever the linker already looks".
--
-- Shape choice: a `[section]` with one `key = "value"` entry per library, i.e.
-- the `[dependencies]` shape (collectDeps above) rather than the bare top-level
-- `allow-internal = true` shape — a library declaration is inherently a LIST of
-- named entries each carrying a path, which is exactly what `[dependencies]`
-- already models, and it reuses this file's existing line scanner verbatim.
-- Same no-stdlib hand-rolled scanner style as its neighbour; not a TOML parser.
--
-- ⚠️ This list says what to LINK.  It is deliberately NOT cross-checked against
-- any `<FFI "lib">` effect parameter in the program: those are author-written
-- row documentation, a separate fact (sprint decision F8/Q3).
collectLibs : String -> List String -> List (String, String)
collectLibs _root [] = []
collectLibs root (line :: rest) =
  let t = Str.trimAscii line
  if t == "[foreign-libraries]" then
    collectLibsIn root rest
  else
    collectLibs root rest

collectLibsIn : String -> List String -> List (String, String)
collectLibsIn _root [] = []
collectLibsIn root (line :: rest) =
  let t = Str.trimAscii line
  if t == "" || startsWith "#" t then
    collectLibsIn root rest
  else if startsWith "[" t then
    collectLibs root (line :: rest)
  else
    let k = keyBeforeEq t
    if k == "" then
      collectLibsIn root rest
    else
      let v = valAfterEq t
      let dir = if v == "" then "" else joinPathL root v
      (k, dir) :: collectLibsIn root rest

-- read + parse `<root>/medaka.toml`'s [foreign-libraries]; [] if missing/none.
-- Returns (libName, searchDir) with searchDir == "" when none was given.
export
readForeignLibs : String -> <IO> List (String, String)
readForeignLibs root =
  let tomlPath = stringConcat [root, "/medaka.toml"]
  if fileExists tomlPath then match readFile tomlPath
    Err _ => []
    Ok src => collectLibs root (splitNl src)
  else
    []
-- if modId's first dotted segment names a declared dependency, resolve the
-- REMAINING segments under that dep's root (existence-checked); else None so the
-- caller falls through to the normal `roots` search.  Returns (path, depRoot) so
-- the caller can REMEMBER which package the resolved module belongs to: that
-- dep's OWN intra-package (relative/bare) imports must rebase to its `depRoot`,
-- not the entry project's root (else `parsec.lib.toml`'s sibling
-- `import lib.parser` would be looked up under the entry project and fail).
resolveDepFile : List (String, String) -> String -> <IO> Option (String, String)
resolveDepFile deps modId = match splitOnChar "." modId
  [] => None
  seg0 :: restSegs => do
    depRoot <- lookupAssoc seg0 deps
    match restSegs
      [] => None
      _ =>
        let path = fileOfModuleId depRoot (joinDot restSegs)
        if fileExists path then Some (path, depRoot) else None

-- ── F3 Chunk B: entry-scan for the R-MODULE-LOAD `{0,0}` diagnostic ────────
-- The walk (`visitModChecked`) returns a raw `Err (LoadMsg "unknown module: X")` with no
-- location (the loader's graph walk has no per-diagnostic Loc channel for the
-- LoadMsg arm — a PARSE failure does carry one, see `LoadParseFailed`, but an
-- unknown module has no source of its own to point at).  Rather than thread
-- `Option Loc`
-- through every loader signature, the CLI/diagnostics call site re-scans the
-- ENTRY file's own (already-parsed, already-located) decls for the `DUse`
-- whose `useModId` is the failed module id and borrows its span.  Correct
-- for the common case (the entry directly imports the bad module); a bad
-- import nested in a transitive dependency degrades to no location, same as
-- before this change.

-- Extract the failed module id from a loader `Err` message of the exact shape
-- the walk (`visitModChecked`) produces ("unknown module: <id>"); `None`
-- for any other loader error text (cycle / unreadable file) so callers only
-- special-case the one message shape they can actually re-locate.
export
unknownModuleIdOf : String -> Option String
unknownModuleIdOf msg =
  let prefix = "unknown module: "
  if startsWith prefix msg then
    Some (stringSlice (stringLength prefix) (stringLength msg) msg)
  else
    None

-- The Loc of the first `DUse` (top-level or under `DAttrib`) importing module
-- id `mid`, or `None` if no such import appears in `decls`.
export
findImportLoc : String -> List Decl -> Option Loc
findImportLoc _ [] = None
findImportLoc mid ((DUse _ path loc) :: rest) =
  if useModId path == mid then Some loc else findImportLoc mid rest
findImportLoc mid ((DAttrib _ d) :: rest) = findImportLoc mid (d :: rest)
findImportLoc mid (_ :: rest) = findImportLoc mid rest

-- ── F: available-module hint enumeration ────────────────────────────────────
-- List the importable stdlib module ids, which build the "available
-- modules: ..." hint on an `unknown module` error (see front_gate.mdk moduleLoadErrText /
-- runCheckJsonCmd in medaka_cli.mdk).  Enumerates the STDLIB DIRECTORY ONLY
-- (not the project/CWD root): the stdlib set is the stable, canonical "which
-- module did you mean" list, whereas the project root can hold loose `.mdk`
-- files (e.g. sibling test fixtures) that would pollute the suggestion and
-- churn the golden.  A subdirectory contributes dotted ids (`crypto/hmac.mdk`
-- is `crypto.hmac`).  `core`/`runtime` are excluded: they are the implicit
-- prelude, never spelled in an `import`.  Deduped + sorted (`sortUniqS`) so
-- the result is deterministic regardless of `listDir`'s on-disk ordering —
-- required for a stable golden.
export
availableModuleIds : String -> <IO> List String
availableModuleIds stdlibDir = sortUniqS (moduleIdsUnder stdlibDir "")

-- The module ids under `dir`, each spelled with `prefix` in front.  An entry
-- that is neither a `.mdk` file nor a listable directory contributes nothing.
moduleIdsUnder : String -> String -> <IO> List String
moduleIdsUnder dir prefix = match listDir dir
  Err _ => []
  Ok entries => entryModuleIds dir prefix entries

entryModuleIds : String -> String -> List String -> <IO> List String
entryModuleIds dir prefix xs0 = go xs0
  where
    go [] = []
    go (name :: rest) =
      let here = match mdkBaseName name
        Some base => ["\{prefix}\{base}"]
        None =>
          if startsWith "." name then
            []
          else
            moduleIdsUnder "\{dir}/\{name}" "\{prefix}\{name}."
      here ++ go rest

-- `foo.mdk` -> `Some "foo"`; dotfiles, non-`.mdk` entries, the two implicit
-- prelude modules, and a `*_test.mdk` sibling (a module's tests, never an
-- import to suggest) are dropped.
mdkBaseName : String -> Option String
mdkBaseName name =
  if endsWith ".mdk" name && not (startsWith "." name) then
    let base = stringSlice 0 (stringLength name - 4) name
    if base == "core" || base == "runtime" || endsWith "_test" base then
      None
    else
      Some base
  else
    None

-- Plain "available modules: array, list, map, string" text (no leading
-- separator) — this is what feeds the structured JSON "help" field.  `[]` (no
-- stdlib dir readable) yields "".
export
availableModulesText : String -> <IO> String
availableModulesText stdlibDir = match availableModuleIds stdlibDir
  [] => ""
  ids => stringConcat ["available modules: ", joinWith ", " ids]

-- Render the hint SUFFIX appended to an `unknown module: <id>` CLI-text
-- message, e.g. "; available modules: array, list, map, string".  `[]` (no
-- stdlib dir readable) yields "" so callers can unconditionally append without
-- a conditional.
export
availableModulesHint : String -> <IO> String
availableModulesHint stdlibDir = match availableModulesText stdlibDir
  "" => ""
  txt => "; " ++ txt

-- ── file resolution + parsing ──

-- Resolve a module ID to (filePath, owningRoot).  `owningRoot` is the package
-- root the module was found under — a declared dep's root if the import was
-- dep-prefixed, else the entry root (or stdlib root) it matched in `roots`.  The
-- caller threads `owningRoot` so the module's OWN intra-package imports rebase to
-- it (see visitModF).
findModuleFile : List (String, String) ->
  List String ->
  String ->
  <IO> Option (String, String)
findModuleFile deps roots modId = match resolveDepFile deps modId
  Some pathRoot => Some pathRoot
  None => findInRoots roots modId

findInRoots : List String -> String -> <IO> Option (String, String)
findInRoots [] _ = None
findInRoots (r :: rs) modId =
  let path = fileOfModuleId r modId
  if fileExists path then Some (path, r) else findInRoots rs modId

-- The name `medaka run -` gives a program read from standard input: the entry
-- path every diagnostic shows, and the one entry `entryUnderRoots` accepts
-- without a file behind it.  Relative imports and the `medaka.toml` walk-up
-- resolve against the working directory, since it has no directory of its own.
export
stdinEntry : String
stdinEntry = "<stdin>"

-- The whole program text from standard input, or why there is none.  `readAll`
-- decodes lossily and cannot tell a read failure from an empty stream, so an
-- empty result is refused as unreadable, and a U+FFFD in the text is refused
-- the way a non-UTF-8 source file is (a program that spells U+FFFD itself is
-- refused too; write it as an escape).
export
readStdinProgram : Unit -> <Stdin> Result String String
readStdinProgram _ =
  let text = readAll ()
  if text == "" then
    Err
      "\{stdinEntry}: no program text could be read from standard input (it is empty, closed or unreadable)"
  else if Str.contains "�" text then
    Err (sourceNotUtf8Message stdinEntry)
  else
    Ok text

-- The loader `read` override serving `text` for the stdin entry only.
export
stdinReadOverride : String -> String -> Option String
stdinReadOverride text path = if path == stdinEntry then Some text else None

entryUnderRoots : List String -> String -> <IO> Option (String, String)
entryUnderRoots [] _ = None
entryUnderRoots (r :: rs) entry =
  let under = entryUnder r entry
  if entry /= "" && under && (entry == stdinEntry || fileExists entry) then
    Some (entry, r)
  else
    entryUnderRoots rs entry

-- Whether the root `r` holds the entry path `entry` as the user typed it:
-- `entry` is below `r`, or `r` is the working directory `.` and `entry` is
-- relative, which covers `x.mdk` as well as `./x.mdk`.
entryUnder : String -> String -> Bool
entryUnder r entry =
  startsWith "\{r}/" entry || r == "." && not (startsWith "/" entry)

-- ── the loader's error channel (issue #100) ─────────────────────────────────
--
-- A load failure is DATA, not a panic.  `LoadMsg` carries the pre-existing
-- free-text failures verbatim (unknown module / cyclic dependency / unreadable
-- file), so every caller that only wants a string is unaffected via
-- `loadErrorMessage`.  `LoadParseFailed path src err` is the structured half: a
-- parse or lex error inside a MODULE of the graph, carrying the owning module's
-- FILE PATH and the exact SOURCE that was parsed, plus the located `ParseError`.
--
-- Both extra fields are load-bearing.  The path is the whole point: before this,
-- the parser panicked and the failure lost the module it belonged to, so the
-- driver could only ever attribute it to the ENTRY file.  The source must travel
-- WITH the error rather than be re-read by the caller, because under the LSP's
-- unsaved-buffer `read` override the on-disk bytes are NOT what was parsed —
-- re-reading would render the caret against stale text.
public export data LoadError =
  | LoadMsg String
  | LoadParseFailed String String ParseError
  | LoadCycle String String (Option (String, Loc))
  | LoadTestImport String String (Option (String, Loc))
  | LoadNotImportable String String (Option (String, Loc))

-- Flatten a LoadError to the free-text message the pre-#100 `Result String` API
-- returned.  Keeps the ~15 callers that only report a string a one-line change,
-- and upgrades them for free: a module parse error now prints
-- `path:line:col: message` instead of a bare unlocated `parse error` panic.
export
loadErrorMessage : LoadError -> String
loadErrorMessage (LoadMsg m) = m
loadErrorMessage (LoadCycle m _ _) = m
loadErrorMessage (LoadTestImport m _ _) = m
loadErrorMessage (LoadNotImportable m _ _) = m
loadErrorMessage (LoadParseFailed path _ e) =
  "\{path}:\{parseErrorLine e}:\{parseErrorCol e}: \{parseErrorMessage e}"

-- The diagnostic a load error that names an import stands for: its code, its message,
-- the file it belongs to (the importing module, else [target]), the source the loader
-- parsed for that file when it kept one, and the span of the import.  `None` for a
-- failure that names no import (`LoadMsg`, `LoadParseFailed`).  Every surface that
-- renders a cycle or a test-module import reads this, so the two cannot drift apart.
export
loadErrorSite : String ->
  LoadError ->
  Option (DiagCode, String, String, Option String, Option Loc)
loadErrorSite target (LoadCycle m path site) = Some (
  RModuleLoad,
  m,
  siteFile target path site,
  map fst site,
  map snd site,
)
loadErrorSite target (LoadTestImport m path site) = Some (
  RTestModuleImport,
  m,
  siteFile target path site,
  map fst site,
  map snd site,
)
loadErrorSite target (LoadNotImportable m path site) = Some (
  RModuleLoad,
  m,
  siteFile target path site,
  map fst site,
  map snd site,
)
loadErrorSite _ _ = None

siteFile : String -> String -> Option (String, Loc) -> String
siteFile _ path (Some _) = path
siteFile target _ None = target

-- ── read-callback variant (B.10.5: unsaved-editor-buffer overrides) ──
--
-- A `String -> Option String` callback keyed by FILE PATH (`read : string ->
-- string option`).  `Some src` shadows the
-- on-disk file with an editor buffer that has not been saved yet; `None` falls
-- back to `readFile`.  This lets the LSP analyse a project against the documents
-- the client currently holds rather than the (possibly stale) disk copies.  The
-- purely additive (`loadProgramFilesE` below threads the callback through the same
-- topo-sort, so there is no second graph-walk to keep in sync).  `loadProgram` is
-- now a projection of this walk too (see below) — there is exactly ONE DFS.

-- The decls of the module file at `path`, consulting the override callback
-- first (so an unsaved buffer wins), then disk.  `read` is the path-keyed
-- override; `parseFn` is the NON-PANICKING parser to apply (so the located
-- variant can carry real ELoc spans via parseLocatedResult while the plain
-- variant uses placeholder-loc parseResult).  A parse failure becomes a
-- `LoadParseFailed` tagged with THIS module's path + the exact source `parseFn`
-- saw.
readModuleAt : (String -> String -> Result ParseError (List Decl)) ->
  (String -> Option String) ->
  String ->
  <IO> Result LoadError (List Decl)
readModuleAt parseFn read path = match read path
  Some src => parsedModule parseFn path src
  None => match readSourceE path
    Err None => Err (LoadMsg (sourceNotUtf8Message path))
    Err (Some e) => Err (LoadMsg e)
    Ok src => parsedModule parseFn path src

-- Parse one module's source, tagging a failure with the module it came from.
-- The single place a `ParseError` is promoted to a `LoadError`, so both the
-- buffer-override and the on-disk arm attribute identically.
parsedModule : (String -> String -> Result ParseError (List Decl)) ->
  String ->
  String ->
  Result LoadError (List Decl)
parsedModule parseFn path src =
  noteLoadedSource path src
  mapErr (LoadParseFailed path src) (parseFn path src)

-- ── loaded-source side table ───────────────────────────────────────────────
-- What the loader recorded for its most recent loads, in one cell:
--   * path -> the EXACT source the loader parsed for it most recently.  Read by
--     the typechecker's module-chain memo (driver/diagnostics.mdk
--     `moduleStepKey`), which keys a module's memoized check on the content the
--     loader actually parsed, and by `readDiagSrc`, which renders from it —
--     re-reading the file after the load could race an edit and key or render
--     the wrong content.
--   * module key -> (file, home root) of the module a load gave that key, so
--     the trust predicates (`trustedModsGo`) judge the file a module was read
--     from and the package the mint put it in, rather than whatever its key
--     resolves to.  Keys are injective over a load, so each key has one row.
-- A load that returns narrows both to that graph (`settleLoad`), so they are
-- bounded by the graph and no graph size evicts a module mid-load.
data LoadRecords = { sources : OrdMap String, homes : OrdMap (String, String) }

loadedSourcesRef : Ref LoadRecords
loadedSourcesRef = Ref LoadRecords { sources = omEmpty, homes = omEmpty }

export
clearLoadedSourceRecords : Unit -> Unit
clearLoadedSourceRecords () =
  loadedSourcesRef := LoadRecords { sources = omEmpty, homes = omEmpty }

noteLoadedSource : String -> String -> Unit
noteLoadedSource path src =
  let records = !loadedSourcesRef
  loadedSourcesRef := { records | sources = omInsert path src records.sources }

noteLoadedHome : String -> String -> String -> Unit
noteLoadedHome key path homeRoot =
  let records = !loadedSourcesRef
  loadedSourcesRef :=
    { records | homes = omInsert key (path, homeRoot) records.homes }

-- The source the loader last parsed for `path` (None if it never did).
export
loadedSourceOf : String -> Option String
loadedSourceOf path = omLookup path (!loadedSourcesRef).sources

loadedHomeOf : String -> Option (String, String)
loadedHomeOf key = omLookup key (!loadedSourcesRef).homes

-- The load returned `acc`: keep only the records of its modules, so what an
-- earlier load left behind is released while a later read of this graph still
-- finds every module.  A failed load settles nothing, because its caller keeps
-- rendering the last good graph.  Returns the sources kept.
settleLoad : List (String, String, List Decl) -> List String
settleLoad acc =
  let kept = loadedPairs acc
  loadedSourcesRef := LoadRecords {
    sources = omFromPairs kept omEmpty,
    homes = omFromPairs (loadedHomes acc) omEmpty,
  }
  map snd kept

loadedPairs : List (String, String, List Decl) -> List (String, String)
loadedPairs mods =
  flatMap
    ((_, path, _) => toList (map (src => (path, src)) (loadedSourceOf path)))
    mods

loadedHomes : List (String, String, List Decl) ->
  List (String, (String, String))
loadedHomes mods =
  flatMap
    ((key, _, _) => toList (map (home => (key, home)) (loadedHomeOf key)))
    mods

-- ── module ids: the mint and the import rewrite ─────────────────────────────
--
-- The walk follows each import to the file it resolves to and mints that
-- file's `ModuleId` (`mintImported`) from the realpath of the file and the
-- load's `MintScope`, which is fixed before the walk starts.  The importing
-- module, the import's spelling and the root that resolved it do not enter,
-- so a file has one id in a load, with two exceptions: the entry keeps its
-- first-root id (MedakaLang/medaka#1223), and a file whose realpath leaves
-- every root is named by the path its import resolved, so two symlinks to it
-- give it two ids.  The walk dedups, detects cycles and records trust by that
-- id, never by a string, and never resolves a key back to a file.  Each `DUse`
-- is rewritten to the module's `moduleKey`, which is what resolve, typecheck
-- and eval key on.
--
-- A module keeps its dotted spelling as its key unless another module of the
-- load could have that spelling (`spellingTaken`); then it is `ModuleFile`
-- and its key is its path.  That covers a user module named like a stdlib
-- module, a dotted file or directory name, which `slashToDot` cannot tell
-- from a separator, a spelling the name of any dependency of the load
-- captures, two dependency
-- packages declared under one name, and two unrelated search roots holding
-- one path.  The stdlib always keeps its spelling, so adding a stdlib module
-- re-keys a same-named user module.

splitDot : String -> List String
splitDot s = splitOnChar "." s

-- What a load mints ids against, fixed before the walk so that a file's id
-- does not depend on which module imported it, how the import spelled it or
-- the order of the roots: the canonical stdlib root (the last root the load
-- was given, none when it was given no root), the other roots
-- canonicalized, the load's dependency packages as (name, canonical root),
-- one per root, and every dependency name declared anywhere in the load.  A
-- load given one root takes it as the stdlib, so its files are `StdlibHome`
-- and `spellingTaken` rules (b) to (e) never apply to them.
data MintScope = {
  stdlibRoot : Option String,
  searchRoots : List String,
  packages : List (String, String),
  depNames : List String,
}

mintScopeOf : List (String, String) -> List String -> <IO> MintScope
mintScopeOf deps roots =
  let decls = dependencyDecls deps
  let cStdlib = match reverseL roots
    [] => None
    r :: _ => Some (canonicalizePath r)
  MintScope {
    stdlibRoot = cStdlib,
    searchRoots = filter (r => Some r /= cStdlib) (map canonicalizePath roots),
    packages = firstNamePerRoot decls,
    depNames = sortUniqS (map fst decls),
  }

-- Every dependency declaration of a load as (name, canonical root): the entry
-- project's `deps`, then, breadth first, the manifest of each package reached
-- for the first time, each in declaration order.  A module resolves a
-- dependency name only through a manifest on its path from the entry
-- (`childDeps`), so these are all the packages the walk can cross into; they
-- are read once, before it.  Roots are compared by realpath, so the entry's
-- `pc = "../parsec"` and a transitive `parsec = "../parsec"` are one package.
dependencyDecls : List (String, String) -> <IO> List (String, String)
dependencyDecls deps = go omEmpty deps
  where
    go _ [] = []
    go seen ((name, root) :: rest) =
      let cRoot = canonicalizePath root
      match omLookup cRoot seen
        Some _ => (name, cRoot) :: go seen rest
        None =>
          (name, cRoot) :: go (omInsert cRoot name seen) (rest ++ readDeps root)

-- One row per canonical root, with the first name declared for it.  The
-- entry's declarations come first, so a package the entry declares is spelled
-- by the entry's name for it.
firstNamePerRoot : List (String, String) -> List (String, String)
firstNamePerRoot decls = go omEmpty decls
  where
    go _ [] = []
    go seen ((name, cRoot) :: rest) = match omLookup cRoot seen
      Some _ => go seen rest
      None => (name, cRoot) :: go (omInsert cRoot name seen) rest

-- `cPath` below the canonical root `cRoot` as segments, `.mdk` dropped: the
-- segments `moduleIdOfPath [cRoot] cPath` joins with dots.
segmentsUnder : String -> String -> List String
segmentsUnder cRoot cPath = segmentsBelow [cRoot] cPath

-- `path` below the first of `roots` containing it as segments, `.mdk` dropped.
segmentsBelow : List String -> String -> List String
segmentsBelow roots path =
  relUnderRoots roots path |> stripMdk |> splitOnChar "/"

-- The id of the file at `path`, which an import resolved under `owningRoot`,
-- and the canonical root of its home, which trust judges.  The id is read
-- from the file's realpath (`fileHome`), not from `owningRoot`.  A file whose
-- realpath leaves every root, through a symlinked directory or file, is named
-- by the path the import resolved with its root canonicalized, so it keeps
-- the spelling it was imported by.
mintImported : MintScope -> String -> String -> <IO> (ModuleId, String)
mintImported scope path owningRoot =
  let cPath = canonicalizePath path
  match mintAt scope cPath cPath
    Some minted => minted
    None =>
      optionOr
        (ModuleFile cPath, owningRoot)
        (mintSpelled scope cPath owningRoot path)

-- `mintAt` measured at `path`, the file at `cPath` as spelled below `root`,
-- with `root` canonicalized: the id of a file whose realpath leaves every root.
mintSpelled : MintScope ->
  String ->
  String ->
  String ->
  <IO> Option (ModuleId, String)
mintSpelled scope cPath root path =
  mintAt scope cPath "\{canonicalizePath root}/\{relUnderRoots [root] path}"

-- The id of the file at the canonical path `cPath`, measured at `at`, which
-- is `cPath` itself or an import's spelling of it, with the root of its home.
-- `None` when no root holds `at`.
mintAt : MintScope -> String -> String -> <IO> Option (ModuleId, String)
mintAt scope cPath at =
  map
    ((home, cRoot) => (
      spelledOrFile scope cPath (ModuleAt home (segmentsUnder cRoot at)),
      cRoot,
    ))
    (fileHome scope at)

-- The home of the file at `at` and the root its segments are measured from:
-- the stdlib's when it lies under the stdlib root; else the innermost
-- dependency package holding it, unless the outermost search root holding it
-- is that package's root or lies inside it; else that outermost search root.
-- Every root holding one file lies on its path, so neither the order of the
-- roots nor the root an import resolved under decides the home: a dependency
-- inside the project tree is the dependency's whether it was imported by its
-- name or by its directory, and `src/util.mdk` under a project root is
-- `src.util` whether it was imported as `util` from `src/` or as `src.util`.
fileHome : MintScope -> String -> Option (ModuleHome, String)
fileHome scope at = match find (c => underDir c at) (toList scope.stdlibRoot)
  Some cStdlib => Some (StdlibHome, cStdlib)
  None =>
    let search = fold (outerOf at) None scope.searchRoots
    match fold (innerPackageOf at) None scope.packages
      Some (name, cRoot) =>
        if packageWins cRoot search then
          Some (DependencyHome name cRoot, cRoot)
        else
          map rootHome search
      None => map rootHome search

rootHome : String -> (ModuleHome, String)
rootHome r = (RootHome r, r)

-- Both roots hold the file, so the longer one lies inside the other.
packageWins : String -> Option String -> Bool
packageWins _ None = True
packageWins cRoot (Some r) = stringLength cRoot > stringLength r

outerOf : String -> Option String -> String -> Option String
outerOf cPath best r =
  if not (underDir r cPath) then
    best
  else match best
    Some b => if stringLength b <= stringLength r then best else Some r
    None => Some r

innerPackageOf : String ->
  Option (String, String) ->
  (String, String) ->
  Option (String, String)
innerPackageOf cPath best (name, cRoot) =
  if not (underDir cRoot cPath) then
    best
  else match best
    Some (_, b) =>
      if stringLength b >= stringLength cRoot then best else Some (name, cRoot)
    None => Some (name, cRoot)

-- The entry's id: its path below the first root containing it, as the entry
-- has always been keyed (MedakaLang/medaka#1223 keeps that convention).
-- `path` is the file the load reads for it.
mintEntry : MintScope -> List String -> String -> String -> <IO> ModuleId
mintEntry scope roots entry path =
  let id = ModuleAt (entryHome scope roots entry) (segmentsBelow roots entry)
  if entry == stdinEntry then
    id
  else
    spelledOrFile scope (canonicalizePath path) id

-- The home of the entry, from the first root holding its path as typed
-- (`entryUnder`), so an entry typed relative to the working directory
-- (`x.mdk`, root `.`) is at home in the working directory's realpath, as an
-- import of the same file is.  An entry no root holds was read as an import
-- spelling (`walkFromEntry`) and is `RootHome ""`, which `spellingTaken` rule
-- (d) treats as holding every absolute root.
entryHome : MintScope -> List String -> String -> <IO> ModuleHome
entryHome scope roots0 entry = go roots0
  where
    go [] = RootHome ""
    go (r :: rs) =
      if entryUnder r entry then
        let cr = canonicalizePath r
        if Some cr == scope.stdlibRoot then StdlibHome else RootHome cr
      else
        go rs

-- `id` when its dotted spelling can name this module alone, else the file's
-- own path (see the section comment).
spelledOrFile : MintScope -> String -> ModuleId -> <IO> ModuleId
spelledOrFile scope cPath id =
  if spellingTaken scope cPath id then ModuleFile cPath else id

-- Whether the dotted spelling of `id`, the module at `cPath`, cannot be its
-- key because another module of the load could be spelled that way: (a) a
-- segment holds a dot, or the dependency name it is spelled under is not a
-- plain name, so the spelling reads as another path; (b) the stdlib has a
-- module of that spelling and this is not it; (c) it is a search root's
-- module whose first segment names a dependency declared anywhere in the
-- load; (d) another search root, not inside this module's own root, holds a
-- different file at that path; (e) another dependency package spelled by the
-- same name holds a different file at that path.
spellingTaken : MintScope -> String -> ModuleId -> <IO> Bool
spellingTaken _ _ (ModuleFile _) = False
spellingTaken scope cPath (ModuleAt home segments) =
  let s = moduleKey (ModuleAt home segments)
  any (seg => Str.contains "." seg) segments
    || notPlainName home
    || home /= StdlibHome && stdlibHas scope.stdlibRoot s
    || homeSpellingTaken
      scope.searchRoots
      scope.packages
      scope.depNames
      cPath
      home
      segments

notPlainName : ModuleHome -> Bool
notPlainName (DependencyHome name _) =
  name == "" || Str.contains "." name || Str.contains "/" name
notPlainName _ = False

stdlibHas : Option String -> String -> <IO> Bool
stdlibHas None _ = False
stdlibHas (Some cStdlib) s = fileExists (fileOfModuleId cStdlib s)

-- Rules (c) to (e) of `spellingTaken`, which compare a module with the other
-- roots of its kind.
homeSpellingTaken : List String ->
  List (String, String) ->
  List String ->
  String ->
  ModuleHome ->
  List String ->
  <IO> Bool
homeSpellingTaken roots _ depNames cPath (RootHome own) segments =
  namesDependency depNames segments
    || any (otherRootHas own cPath (joinDot segments)) roots
homeSpellingTaken _ packages _ cPath (DependencyHome name own) segments =
  any (otherPackageHas name own cPath (joinDot segments)) packages
homeSpellingTaken _ _ _ _ StdlibHome _ = False

namesDependency : List String -> List String -> Bool
namesDependency depNames (first :: _ :: _) = contains first depNames
namesDependency _ _ = False

-- `r` is a search root other than `own` and not inside it, holding a file at
-- `s` other than `cPath`.
otherRootHas : String -> String -> String -> String -> <IO> Bool
otherRootHas own cPath s r =
  let p = fileOfModuleId r s
  r /= own
    && not (underDir own r)
    && fileExists p
    && canonicalizePath p /= cPath

-- `(n, r)` is a dependency package other than `own` spelled `name`, holding a
-- file at `s` other than `cPath`.
otherPackageHas : String ->
  String ->
  String ->
  String ->
  (String, String) ->
  <IO> Bool
otherPackageHas name own cPath s (n, r) =
  let p = fileOfModuleId r s
  n == name && r /= own && fileExists p && canonicalizePath p /= cPath

-- The key a load with `deps` and the search `roots` (the stdlib root last)
-- gives the module in the file at `path` when an import reaches it: the
-- mint's own answer, so a file whose dotted spelling names another module is
-- keyed by its path here as the walk keys it.  This is how a module outside
-- the loader turns a file into a key: a tool that enumerates files, and the
-- test driver for a single-file target (MedakaLang/medaka#1223 keeps the
-- entry's own first-root key, `mintEntry`).  A caller with one root and no
-- stdlib passes that root alone; its files then keep their dotted spellings,
-- except one with a dot in a segment.  A file whose realpath leaves every
-- root, through a symlinked directory or file, is named by `path` below the
-- first root it is spelled under, as `mintImported` names it by the path its
-- import resolved; so `path` must be spelled as an import reaches the file
-- (below a root, not resolved), and a caller that passes a realpath gets the
-- realpath's answer.  A file outside every root under both spellings is keyed
-- by its path.
export
canonicalPathId : List (String, String) -> List String -> String -> <IO> String
canonicalPathId deps roots path =
  let scope = mintScopeOf deps roots
  let cPath = canonicalizePath path
  let minted = match mintAt scope cPath cPath
    Some m => Some m
    None =>
      flatMap
        (root => mintSpelled scope cPath root path)
        (find (root => underDir root path) roots)
  moduleKey (optionOr (ModuleFile cPath) (map fst minted))

-- The file an `import` spelled `spelling` reads in a load with `deps` and the
-- search `roots`: a declared dependency's module first, then the first root
-- holding it.  This is how a module outside the loader turns a module name
-- into a file.
export
moduleFileOf : List (String, String) ->
  List String ->
  String ->
  <IO> Option String
moduleFileOf deps roots spelling = map fst (findModuleFile deps roots spelling)

-- The spelling an `import` in a load with `deps` and the search `roots` reaches
-- the file at `path` by: the first of its paths below a dependency's root
-- (prefixed by the dependency's name), then below a search root, written with
-- dots, whose segments are each one import identifier and which
-- `findModuleFile` resolves back to that file, compared by realpath.  `Err`
-- says why there is none.  This is how a module outside the loader turns a
-- file into an import it can write.
export
importSpellingOf : List (String, String) ->
  List String ->
  String ->
  <IO> Result String String
importSpellingOf deps roots path =
  let cPath = canonicalizePath path
  let paths =
    flatMap (depSpelling cPath) deps ++ flatMap (rootSpelling cPath) roots
  match paths
    [] => Err "no search root holds it"
    first :: _ => match filter (all isImportSegment) paths
      [] =>
        let bad = optionOr "" (find (seg => not (isImportSegment seg)) first)
        Err
          "no import can write its path below a search root, because `\{bad}` is not one identifier"
      written@(shown :: _) =>
        match find (readsFile deps roots cPath) (map joinDot written)
          Some spelling => Ok spelling
          None => Err (readsOther deps roots (joinDot shown))

-- Why the import spelled `spelling` does not reach the file it spells.
readsOther : List (String, String) -> List String -> String -> <IO> String
readsOther deps roots spelling = match moduleFileOf deps roots spelling
  Some file =>
    "the import `\{spelling}` reads `\{canonicalizePath file}` instead"
  None => "the import `\{spelling}` reads no module"

depSpelling : String -> (String, String) -> <IO> List (List String)
depSpelling cPath (name, root) =
  let cRoot = canonicalizePath root
  if underDir cRoot cPath then [name :: segmentsUnder cRoot cPath] else []

rootSpelling : String -> String -> <IO> List (List String)
rootSpelling cPath root =
  let cRoot = canonicalizePath root
  if underDir cRoot cPath then [segmentsUnder cRoot cPath] else []

-- `seg` written alone as an import's module path parses back as that one
-- segment.
isImportSegment : String -> Bool
isImportSegment seg = match parseResult "import \{seg} as M"
  Ok [DUse _ (UseAlias [written] _) _] => written == seg
  _ => False

readsFile : List (String, String) ->
  List String ->
  String ->
  String ->
  <IO> Bool
readsFile deps roots cPath spelling =
  map canonicalizePath (moduleFileOf deps roots spelling) == Some cPath

-- The test-sibling relation: `path` is the sibling of the file `<dir>/<m>.mdk` exactly
-- when it is `<dir>/<m>_test.mdk`, `m` does not itself end in `_test` (one level only),
-- the subject exists, and both lie in one directory after `canonicalizePath` (so in
-- one project).  Answers the subject's key (`canonicalPathId`).  The relation is
-- physical, never a module-id comparison: stdlib ids are bare names, so a user root's
-- `net_test.mdk` is not the sibling of stdlib `net`.
export
siblingSubjectId : List (String, String) ->
  List String ->
  String ->
  <IO> Option String
siblingSubjectId deps roots path =
  let cPath = canonicalizePath path
  let cDir = parentDir cPath
  flatMap
    (subject =>
      let subjectPath = stringConcat [cDir, "/", subject]
      if not (fileExists subjectPath) then
        None
      else
        let cSubject = canonicalizePath subjectPath
        if parentDir cSubject == cDir then
          Some (canonicalPathId deps roots cSubject)
        else
          None)
    (siblingSubjectName (dropPrefix (stringLength cDir + 1) cPath))

-- `foo_test.mdk` → `foo.mdk`; a name without the `_test.mdk` suffix, or whose
-- subject would itself be a test file, has no subject.
siblingSubjectName : String -> Option String
siblingSubjectName file =
  Str.stripSuffix testFileSuffix file
    |> flatMap (stem =>
      if endsWith "_test" stem || stringLength stem == 0 then
        None
      else
        Some "\{stem}.mdk")

-- rewrite a UsePath so its `useModId` yields the canonical id `c`, preserving
-- the imported member list / wildcard / alias / single name.  (For UseName the
-- imported NAME is the last segment; the module path is the prefix — so appending
-- the original last segment onto `splitDot c` makes `useModId` recover `c`.)
rewriteUsePath : String -> UsePath -> UsePath
rewriteUsePath c (UseName ns) = UseName (splitDot c ++ [lastOr "" ns])
rewriteUsePath c (UseGroup _ ms) = UseGroup (splitDot c) ms
rewriteUsePath c (UseWild _) = UseWild (splitDot c)
rewriteUsePath c (UseAlias _ a) = UseAlias (splitDot c) a

-- An import as the walk follows it: the module it resolved to, with the file,
-- the root it was found under (its own imports resolve there first) and the
-- root of its home (trust judges that one), or the spelling that resolved to
-- nothing.
data ImportEdge =
  | EdgeTo {
    id : ModuleId,
    file : String,
    owningRoot : String,
    homeRoot : String,
  }
  | EdgeMissing String

-- One decl with its imports resolved: a `DUse` is rewritten to the key of the
-- module it resolves to (unchanged when the key is its own spelling) and
-- paired with the walk's edge for it.  `core` is the implicit prelude, already
-- in scope, so its import is neither rewritten nor followed.  Only a top-level
-- import loads a module: an attributed one is inert here and in resolve.
importOf : MintScope ->
  List (String, String) ->
  List String ->
  Decl ->
  <IO> (Decl, Option ImportEdge)
importOf scope deps roots (DUse exported path loc) =
  let m = useModId path
  if m == "core" then
    (DUse exported path loc, None)
  else match findModuleFile deps roots m
    None => (DUse exported path loc, Some (EdgeMissing m))
    Some (file, owningRoot) =>
      let (id, homeRoot) = mintImported scope file owningRoot
      let key = moduleKey id
      let use =
        if key == m then
          DUse exported path loc
        else
          DUse exported (rewriteUsePath key path) loc
      (use, Some EdgeTo { id, file, owningRoot, homeRoot })
importOf _ _ _ d = (d, None)

-- A module's decls with every import rewritten, and its edges in import order.
resolveImports : MintScope ->
  List (String, String) ->
  List String ->
  List Decl ->
  <IO> (List Decl, List ImportEdge)
resolveImports scope deps roots decls =
  let pairs = map (importOf scope deps roots) decls
  (map fst pairs, flatMap (p => toList (snd p)) pairs)

rewriteDecls : MintScope ->
  List (String, String) ->
  List String ->
  List Decl ->
  <IO> List Decl
rewriteDecls scope deps roots decls =
  fst (resolveImports scope deps roots decls)

-- ── DFS topological sort (dependency-first; leaves before roots) ──
--
-- threads (visited, acc): visited = modules fully processed (Done); the stack
-- carries in-progress modules so a back-edge into one is reported as a cycle.
-- acc accumulates each module AFTER its dependencies → dependency-first order.

-- R2: build the full cycle chain from the in-progress stack when a back-edge to
-- `modId` is detected.  stack is most-recent-first (e.g. ["b","a"] when a→b→a).
-- We extract everything up to and including `modId`, reverse it, then append
-- `modId` again: ["b","a"] → take ["b","a"] → reverse ["a","b"] → + "a" = ["a","b","a"]
cycleChain : String -> List String -> List String
cycleChain modId stack = reverseL (takeTo modId stack) ++ [modId]

takeTo : String -> List String -> List String
takeTo _ [] = []
takeTo target (x :: xs) = if x == target then [x] else x :: takeTo target xs

joinArrow : List String -> String
joinArrow [] = ""
joinArrow [x] = x
joinArrow (x :: xs) = stringConcat [x, " → ", joinArrow xs]

-- ── owning-package rebasing for a dep's intra-package imports ─────────────────
--
-- When a module is loaded from a dependency package (`owningRoot` ≠ the entry
-- root), its OWN imports must resolve against THAT package, not the entry
-- project:
--   * its intra-package (relative/bare) imports — `import lib.parser`,
--     `import foo` — rebase to `owningRoot` (prepended to `roots` so the dep's
--     copy is preferred over a same-named entry-project module);
--   * its OWN `[dependencies]` (a transitive dep — a dep importing ITS dep by
--     name) become visible by reading `<owningRoot>/medaka.toml`'s deps and
--     appending them.  The entry's deps stay first so the entry's view wins on a
--     name clash, and a dep's stdlib imports keep flowing through the original
--     `roots` (the stdlib root is never dropped).
--
-- 🚨 The rebase is UNCONDITIONAL — `owningRoot` is prepended even when it is
-- ALREADY in `roots`.  It must not be guarded by `contains owningRoot roots`
-- ("nothing changes for a module found under a root we already have"): that
-- guard silently exempts the two roots it matters most for: the STDLIB root and
-- the entry project root, both of which are ALWAYS in `roots`.  `roots` is
-- ordered entry-dir-FIRST (`[entryDir, projRoot, stdlibDir]` on the check/run
-- path), so under the guard a stdlib module's OWN `import list as L` searched the
-- USER'S entry directory first.  A user file that merely happens to be named
-- `list.mdk` next to the entry point then hijacked `stdlib/hash_map.mdk`'s private
-- view of `list` and broke the STDLIB from the outside — on a program that never
-- mentions `list` at all:
--   `stdlib/hash_map.mdk:305:14: Unbound variable: L.sortOn`
-- `test/build_diff_fixtures/list.mdk` is exactly such a file, which is why
-- `deriving_hashable.mdk` and `hash_negative_hash.mdk` (its neighbours, both
-- reaching `hash_map`) could neither be checked nor built in that directory.
-- Prepending unconditionally states the actual rule — A MODULE'S OWN IMPORTS
-- RESOLVE AGAINST ITS OWN PACKAGE FIRST — for every package, the stdlib and the
-- entry project included.  Regression legs: `diff_compiler_check_cli_modules.sh`
-- leg 19.
--
-- The prepend decides only which file an import resolves to: a module's id is
-- minted against the load's fixed `MintScope`, never against this list's order.
-- Skipping the cons when `owningRoot` is already the head keeps the list from
-- lengthening once per DFS level (every extra root costs a `fileExists` probe per
-- import in `findInRoots`): a same-package descent — the overwhelmingly common
-- case, and every step of a stdlib or compiler subtree — adds nothing at all.

childRoots : String -> List String -> List String
childRoots owningRoot [] = [owningRoot]
childRoots owningRoot (r :: rs) =
  if r == owningRoot then r :: rs else owningRoot :: r :: rs

-- The deps in effect for a module owned by `owningRoot`: the inherited `deps`
-- plus, when we've crossed into a new package (owningRoot not yet in `roots`),
-- that package's own declared dependencies (resolved against owningRoot).
childDeps : List (String, String) ->
  String ->
  List String ->
  <IO> List (String, String)
childDeps deps owningRoot roots =
  if contains owningRoot roots then deps else deps ++ readDeps owningRoot

-- Load a root file + all transitive deps, dependency-first.  roots resolves
-- module IDs to file paths (compiler: a single project dir).  Cross-project
-- dependencies declared in the entry project's medaka.toml are read here and
-- consulted before `roots` (see resolveDepFile).
-- ── internal-extern trust signal ──
--
-- The modIds among `mods` that are TRUSTED to reference internal-only externs
-- (arrayGetUnsafe, …).  `stdlibRoot` (where core.mdk/runtime.mdk live) is ALWAYS
-- trusted.  Additionally, when the entry belongs to a REAL PROJECT — i.e.
-- `findProjectRoot (parentDir entry)` returns `Some`, distinct from `None`
-- ("no medaka.toml found, gave up") — AND that project's manifest carries the
-- `allow-internal = true` opt-in, every module owned by one of the entry's OWN
-- search `roots` (the entry dir + that project root, per `entrySearchRoots`) is
-- trusted: it is part of an entry project that asked for the privilege.  A
-- DECLARED DEPENDENCY resolves to a root OUTSIDE `roots` (via
-- `resolveDepFile`/`childRoots`, added only after we cross into the dep
-- package), so it stays UNTRUSTED whatever its own manifest says.
--
-- The boundary is therefore DECLARED, not inferred: the stdlib, plus a project
-- that wrote down that it wants unsafe array kernels.  A third-party dep may
-- not, and a LOOSE single file with no `medaka.toml` may not (pass
-- `--allow-internal` to override either).
--
-- [#42] Trusting ONLY `stdlibRoot` is not available: checking or building a
-- compiler-project file would flag its own sibling modules' legitimate kernel
-- calls as errors unless the flag was passed every time.  `compiler/` alone has
-- ~176 real internal-extern references across 25 files, `compiler/support/util.mdk`
-- 11 of them.  Hence the opt-in rather than a removal — `compiler/medaka.toml`
-- carries `allow-internal = true`, and cell 5 of #1713's probe (a bare
-- `medaka check compiler/support/util.mdk`) stays green.
--
-- [#1713] Trusting the entry project UNCONDITIONALLY — i.e. keying on manifest
-- PRESENCE — is also not available: it fails OPEN.  Every real user project has
-- a `medaka.toml`, so the guard evaporated exactly when a scratch file graduated
-- into a project, and `--allow-internal` was a documented no-op on that entire
-- path (the flag had nothing left to override).  Requiring the manifest to SAY
-- so keeps the privilege explicit, auditable, and reviewable in a checked-in
-- file, and restores the flag's meaning.  Note this is a declaration, not a
-- security boundary: a user who wants the kernels can write the key, exactly as
-- they can pass the flag.  The point is that they must do so on purpose.
--
-- Judges the file each module was read from and the root of its home, as the
-- load recorded them (`moduleHomeOf`), against the trusted set — never the
-- name: a user `array.mdk` and the stdlib's `array` are different files, and a
-- dependency inside the project tree is the dependency's whichever spelling
-- imported it.  Realpath-canonicalize BOTH sides (a `roots` entry may be
-- RELATIVE while the physical dir is absolute) so the comparison is
-- spelling-independent.
export
projectTrustedMods : String ->
  List String ->
  String ->
  List (String, List Decl) ->
  <IO> List String
projectTrustedMods entry roots stdlibRoot mods =
  match findProjectRoot (parentDir entry)
    Some projectRoot =>
      let deps = readDeps projectRoot
      let trustedRoots =
        if manifestAllowsInternal projectRoot then
          map canonicalizePath (stdlibRoot :: roots)
        else
          [canonicalizePath stdlibRoot]
      trustedModsGo deps roots stdlibRoot trustedRoots (map fst mods)
    None =>
      trustedModsGo
        []
        roots
        stdlibRoot
        [canonicalizePath stdlibRoot]
        (map fst mods)

-- Which of `mods` does the loader own to `stdlibRoot`?
--
-- 🚨 THIS IS NOT `projectTrustedMods` AND MUST NOT BE MERGED WITH IT, even though
-- both walk `trustedModsGo`.  They answer different questions and have different
-- opt-out surfaces:
--   `projectTrustedMods` — "may module M REFERENCE an internal-only extern?"
--     Trusts `stdlibRoot` AND, when the entry project's manifest says
--     `allow-internal = true`, the entry project's own roots (#1713/#42).
--   `stdlibOwnedMods`    — "did the STDLIB write this module's `extern`
--     DECLARATIONS?"  `stdlibRoot` ONLY.  There is deliberately no project-level
--     opt-out: routing this through the manifest key would let a user exempt their
--     own externs from typecheck's `FFI` stamp by writing one line in their own
--     `medaka.toml`, i.e. an effect-system escape hatch reachable from a manifest.
--
-- The #42 pressure that forced the entry-project arm for CALL SITES does not exist
-- here: `compiler/` declares ZERO externs (derived: `grep -rn '^extern ' --include=*.mdk
-- compiler/ | wc -l` → 0), so stdlib-root-only trust puts no error in front of anyone
-- checking, building, or opening the compiler.
--
-- Same re-resolution and both-sides realpath canonicalization as
-- `projectTrustedMods` above, for the same "two spellings, one physical dir" reason.
export
stdlibOwnedMods : String ->
  List String ->
  String ->
  List (String, List Decl) ->
  <IO> List String
stdlibOwnedMods entry roots stdlibRoot mods =
  match findProjectRoot (parentDir entry)
    Some projectRoot =>
      trustedModsGo
        (readDeps projectRoot)
        roots
        stdlibRoot
        [canonicalizePath stdlibRoot]
        (map fst mods)
    None =>
      trustedModsGo
        []
        roots
        stdlibRoot
        [canonicalizePath stdlibRoot]
        (map fst mods)

-- The pair every typecheck driver needs from `stdlibOwnedMods`, in one call:
-- (is the ENTRY module stdlib-owned?, the stdlib-owned modIds).  The first
-- component exists because typecheck's FLAT arm carries no module id at all, so
-- the entry's ownership has to travel separately from the per-module list — see
-- `driveInputsFor` (`types/typecheck.mdk`).  `mods` is dependency-first with
-- the ENTRY LAST, the order every `loadProgram*` returns.
export
stdlibOwnership : String ->
  List String ->
  String ->
  List (String, List Decl) ->
  <IO> (Bool, List String)
stdlibOwnership entry roots stdlibRoot mods =
  let owned = stdlibOwnedMods entry roots stdlibRoot mods
  (contains (entryModIdOf mods) owned, owned)

entryModIdOf : List (String, List Decl) -> String
entryModIdOf [] = ""
entryModIdOf [(m, _)] = m
entryModIdOf (_ :: rest) = entryModIdOf rest

-- Does the project rooted at `root` OPT IN to internal-only externs?  Reads
-- `<root>/medaka.toml`; False when the file is missing or unreadable, so the
-- absent-manifest and unreadable-manifest cases both fail CLOSED.
manifestAllowsInternal : String -> <IO> Bool
manifestAllowsInternal root =
  let tomlPath = stringConcat [root, "/medaka.toml"]
  if fileExists tomlPath then match readFile tomlPath
    Err _ => False
    Ok src => scanAllowInternal False (splitNl src)
  else
    False

-- Scan a medaka.toml's lines for `allow-internal = true`.  The grant requires
-- that exact unquoted boolean token; an optional trailing `#` comment is inert.
-- Quoted strings and every other value decline the privilege.  `inDeps` tracks
-- whether we are currently inside `[dependencies]`, whose entries are SKIPPED: a
-- dep line is `name = "path"`, so a package literally named `allow-internal`
-- must not read as the opt-in.  Every OTHER section is accepted rather than one
-- named header, because the tree is inconsistent about which one a manifest
-- uses — `compiler/medaka.toml` writes `[project]` while `medaka new` and every
-- other in-tree manifest write `[package]` — and keying on either would silently
-- ignore the key in the other.  A key written with any value but `true` reads as
-- "declined", not "keep looking".
scanAllowInternal : Bool -> List String -> Bool
scanAllowInternal _ [] = False
scanAllowInternal inDeps (line :: rest) =
  let t = Str.trimAscii line
  let header = match splitOnChar "#" t
    h :: _ => Str.trimAscii h
    [] => t
  if startsWith "[" header then
    scanAllowInternal (header == "[dependencies]") rest
  else if inDeps then
    scanAllowInternal inDeps rest
  else if keyBeforeEq t
    == "allow-internal" then match splitOnChar "#" (rawValAfterEq t)
    value :: _ => Str.trimAscii value == "true"
    [] => False
  else
    scanAllowInternal inDeps rest

-- The directory a native build of the project at [root] writes its trap-site
-- file names relative to: `site-root = "<dir>"` in `<root>/medaka.toml`, read
-- relative to [root].  A project that names none gets the loader's spelling of
-- each path, the one `medaka run` prints.  The compiler's manifest names the
-- repository root, so a compiler binary and the seed name `compiler/…` and
-- `stdlib/…` whichever directory built them.  Parsed like `allow-internal`:
-- `[dependencies]` entries are skipped and a trailing `#` comment is inert.
export
manifestSiteRoot : String -> <IO> Option String
manifestSiteRoot root =
  let tomlPath = stringConcat [root, "/medaka.toml"]
  if fileExists tomlPath then match readFile tomlPath
    Err _ => None
    Ok src => scanSiteRoot False (splitNl src)
  else
    None

scanSiteRoot : Bool -> List String -> Option String
scanSiteRoot _ [] = None
scanSiteRoot inDeps (line :: rest) =
  let t = Str.trimAscii line
  let header = match splitOnChar "#" t
    h :: _ => Str.trimAscii h
    [] => t
  if startsWith "[" header then
    scanSiteRoot (header == "[dependencies]") rest
  else if inDeps then
    scanSiteRoot inDeps rest
  else if keyBeforeEq t
    == "site-root" then match splitOnChar "#" (rawValAfterEq t)
    value :: _ => Some (unquote (Str.trimAscii value))
    [] => None
  else
    scanSiteRoot inDeps rest

-- Does the project rooted at `root` switch on the linter's internal-scope rules
-- (`[lint]` section, `internal = true`)?  Read like `allow-internal`: False when
-- the manifest is missing, unreadable or states anything but the bare token
-- `true`.  The key is only honoured inside `[lint]`, since `internal` is too
-- common a word to claim in every section.
export
manifestLintInternal : String -> <IO> Bool
manifestLintInternal root =
  let tomlPath = stringConcat [root, "/medaka.toml"]
  if fileExists tomlPath then match readFile tomlPath
    Err _ => False
    Ok src => scanLintInternal False (splitNl src)
  else
    False

scanLintInternal : Bool -> List String -> Bool
scanLintInternal _ [] = False
scanLintInternal inLint (line :: rest) =
  let t = Str.trimAscii line
  let header = match splitOnChar "#" t
    h :: _ => Str.trimAscii h
    [] => t
  if startsWith "[" header then
    scanLintInternal (header == "[lint]") rest
  else if inLint && keyBeforeEq t == "internal" then
    lineValueIsTrue t
  else
    scanLintInternal inLint rest

-- True when the text after the `=` is the bare token `true`; a trailing `#`
-- comment is inert.
lineValueIsTrue : String -> Bool
lineValueIsTrue t = match splitOnChar "#" (rawValAfterEq t)
  value :: _ => Str.trimAscii value == "true"
  [] => False

-- A module is trusted when the root of its home is a trusted root, or
-- when its file lies anywhere under `stdlibRoot`. The second arm is what
-- trusts a nested stdlib module (`stdlib/crypto/hmac.mdk`) checked as the
-- entry: its own directory comes first in `roots`, so it resolves under
-- `stdlib/crypto`, which is not itself a trusted root.
trustedModsGo : List (String, String) ->
  List String ->
  String ->
  List String ->
  List String ->
  <IO> List String
trustedModsGo deps roots stdlibRoot trustedRoots xs0 = go xs0
  where
    go [] = []
    go (m :: ms) =
      let rest = go ms
      match moduleHomeOf deps roots m
        Some (path, homeRoot) =>
          if contains (canonicalizePath homeRoot) trustedRoots
            || underDir
              (canonicalizePath stdlibRoot)
              (canonicalizePath path) then
            m :: rest
          else
            rest
        None => rest

-- The file the module keyed `key` was read from and the root of its home, as
-- the last load recorded them.  A key that load did not produce
-- (a graph the caller assembled some other way) is resolved as an import
-- spelling with `deps`/`roots`.
moduleHomeOf : List (String, String) ->
  List String ->
  String ->
  <IO> Option (String, String)
moduleHomeOf deps roots key = match loadedHomeOf key
  Some home => Some home
  None => findModuleFile deps roots key

underDir : String -> String -> Bool
underDir dir path = startsWith "\{dir}/" path

-- Load a root file + transitive deps, dependency-first, WITHOUT the file paths.
-- A projection of `loadProgramFilesE` (disk-only read, paths dropped) rather than a
-- second DFS: a separate DFS would be a twin of the walk below, which is
-- exactly the parallel-driver shape that lets a fix land in one copy and
-- silently miss the other.  Same order, same cycle detection — there is
-- only one implementation of either.
export
loadProgram : String ->
  List String ->
  <IO> Result String (List (String, List Decl))
loadProgram entry roots = mapErr loadErrorMessage (loadProgramE entry roots)

-- `loadProgram` with the structured error retained.  The check/--json drivers use
-- this so a `LoadParseFailed` can be attributed to the module that owns it; the
-- string-only callers keep the flattened `loadProgram` above.
export
loadProgramE : String ->
  List String ->
  <IO> Result LoadError (List (String, List Decl))
loadProgramE entry roots =
  map
    (mods => map dropPathTriple mods)
    (loadProgramFilesE (_ => None) entry roots)

-- Drop the file-path component of a located-loader triple back to the
-- (modId, decls) pair shape `loadProgram` returns.
export
dropPathTriple : (String, String, List Decl) -> (String, List Decl)
dropPathTriple (mid, _, decls) = (mid, decls)

-- The modId -> path map every located driver threads into its diagnostic
-- renderers, so an imported module's diagnostics report ITS own path (#41).
export
modIdToPath : (String, String, List Decl) -> (String, String)
modIdToPath (mid, path, _) = (mid, path)

-- ── path-carrying read-callback topo-sort (B.10.5) ──
--
-- The one dependency-first DFS: every read goes through the `read` override
-- callback (unsaved buffers win) and the accumulator carries the FILE PATH
-- alongside (modId, decls), so analyzeProject can bucket diagnostics by file.

-- Where a `LoadCycle` points: the `import` of the module keyed `key` inside
-- the module at `importer`, as `(source, span)`.  `deps`/`roots` are the
-- importer's own, so its raw import spellings are rewritten to module keys
-- exactly as the walk rewrote them, and `key` matches by resolved module.  The
-- importer's source is re-parsed with `parseLocated` because the plain loader's
-- decls carry placeholder locs.  `None` when no such import is found.
cycleSite : MintScope ->
  List (String, String) ->
  List String ->
  String ->
  String ->
  <IO> Option (String, Loc)
cycleSite scope deps roots importer key =
  snd (importSite scope deps roots importer key)

-- The import of the module keyed `key` inside `importer` as its author wrote
-- it: the module spelling, and the site `cycleSite` answers.  The spelling is
-- `key` when the import is not found.
importSite : MintScope ->
  List (String, String) ->
  List String ->
  String ->
  String ->
  <IO> (String, Option (String, Loc))
importSite scope deps roots importer key = match loadedSourceOf importer
  None => (key, None)
  Some src =>
    let raw = parseLocated src
    match writtenImport key raw (rewriteDecls scope deps roots raw)
      Some (spelling, loc) => (spelling, Some (src, loc))
      None => (key, None)

-- [raw] and [rewritten] are one decl list before and after `rewriteDecls`, which
-- keeps the decls in step.
writtenImport : String -> List Decl -> List Decl -> Option (String, Loc)
writtenImport mid ((DUse _ raw loc) :: rs) ((DUse _ canon _) :: cs) =
  if useModId canon == mid then
    Some (useModId raw, loc)
  else
    writtenImport mid rs cs
writtenImport mid ((DAttrib _ a) :: rs) ((DAttrib _ b) :: cs) =
  writtenImport mid (a :: rs) (b :: cs)
writtenImport mid (_ :: rs) (_ :: cs) = writtenImport mid rs cs
writtenImport _ _ _ = None

-- A module whose file is not `*_test.mdk` may not import one whose file is.
-- The decision reads the resolved FILE names, realpath'd so a link named
-- `alias.mdk` to `thing_test.mdk` is the test file it points at, not the
-- module id text.  `importer` is "" only for the entry's own visit, which has
-- no importer.
testImportViolation : MintScope ->
  List (String, String) ->
  List String ->
  String ->
  ImportEdge ->
  <IO> Option LoadError
testImportViolation scope deps roots importer (EdgeTo { id, file }) =
  if importer == "" || not (isTestFile file) || isTestFile importer then
    None
  else
    let (written, site) = importSite scope deps roots importer (moduleKey id)
    Some
      (LoadTestImport
        "import `\{written}` in \{importer}: `\{written}` is a test module; only `*_test.mdk` files may import one. Move the shared code out of the test file."
        importer
        site)
testImportViolation _ _ _ _ (EdgeMissing _) = None

isTestFile : String -> <IO> Bool
isTestFile path = endsWith testFileSuffix (canonicalizePath path)

visitModF : (String -> String -> Result ParseError (List Decl)) ->
  (String -> Option String) ->
  MintScope ->
  List (String, String) ->
  List String ->
  List ModuleId ->
  List ModuleId ->
  List (String, String, List Decl) ->
  String ->
  ImportEdge ->
  <IO> Result LoadError (List ModuleId, List (String, String, List Decl))
visitModF parseFn read scope deps roots stack visited acc importer edge =
  match testImportViolation scope deps roots importer edge
    Some e => Err e
    None =>
      visitModChecked
        parseFn
        read
        scope
        deps
        roots
        stack
        visited
        acc
        importer
        edge

-- `visitModF` after the test-import check, which runs on every import edge,
-- including edges to an already-visited module.
visitModChecked : (String -> String -> Result ParseError (List Decl)) ->
  (String -> Option String) ->
  MintScope ->
  List (String, String) ->
  List String ->
  List ModuleId ->
  List ModuleId ->
  List (String, String, List Decl) ->
  String ->
  ImportEdge ->
  <IO> Result LoadError (List ModuleId, List (String, String, List Decl))
visitModChecked _ _ scope deps roots _ _ _ importer (EdgeMissing m) =
  match notImportableFile importer roots m
    None => Err (LoadMsg "unknown module: \{m}")
    Some file =>
      Err
        (LoadNotImportable
          (notImportableMessage m file)
          importer
          (snd (importSite scope deps roots importer m)))
visitModChecked parseFn read scope deps roots stack visited acc importer (EdgeTo { id, file, owningRoot, homeRoot }) =
  let key = moduleKey id
  if elem id visited then
    Ok (visited, acc)
  else if elem id stack then
    Err
      (LoadCycle
        "cyclic dependency: \{joinArrow (cycleChain key (map moduleKey stack))}"
        importer
        (cycleSite scope deps roots importer key))
  else do
    prog <- readModuleAt parseFn read file
    let _ = noteLoadedHome key file homeRoot
    let croots = childRoots owningRoot roots
    let cdeps = childDeps deps owningRoot roots
    let (prog2, edges) = resolveImports scope cdeps croots prog
    map
      ((visited2, acc2) => (id :: visited2, acc2 ++ [(key, file, prog2)]))
      (visitModsF
        parseFn
        read
        scope
        cdeps
        croots
        (id :: stack)
        visited
        acc
        file
        edges)

-- An import of `m` that found no module, from a module (not the entry): the
-- first file under `roots` whose path spells `m` with a dot kept in a name,
-- such as `a.b.mdk` or `a.b/c.mdk` for `a.b.c`.  Such a file is never a
-- module an import can name, because a name with a dot in it is not an
-- identifier, so the miss says so instead of only that the module is unknown.
notImportableFile : String -> List String -> String -> <IO> Option String
notImportableFile "" _ _ = None
notImportableFile _ roots m = map (rel => "\{rel}.mdk") (start (splitDot m))
  where
    start [] = None
    start (first :: rest) = go first rest
    -- `path` is the spelling so far; each remaining dot is a directory step
    -- or a dot kept in a name.  A directory step is taken only from a
    -- directory some root holds, so the walk follows what exists, not every
    -- spelling of the import.
    go path [] =
      if Str.contains "." path && inSomeRoot "\{path}.mdk" then
        Some path
      else
        None
    go path (seg :: segs) =
      let viaDir = if inSomeRoot path then go "\{path}/\{seg}" segs else None
      match viaDir
        Some rel => Some rel
        None => go "\{path}.\{seg}" segs
    inSomeRoot rel = any (r => fileExists "\{r}/\{rel}") roots

notImportableMessage : String -> String -> String
notImportableMessage m file =
  let name = find (Str.contains ".") (splitOnChar "/" (stripMdk file))
  "unknown module `\{m}`: `\{file}` cannot be imported because `\{optionOr m name}` is not an identifier; move it to `\{joinSlash (splitDot m)}.mdk`"

visitModsF : (String -> String -> Result ParseError (List Decl)) ->
  (String -> Option String) ->
  MintScope ->
  List (String, String) ->
  List String ->
  List ModuleId ->
  List ModuleId ->
  List (String, String, List Decl) ->
  String ->
  List ImportEdge ->
  <IO> Result LoadError (List ModuleId, List (String, String, List Decl))
visitModsF parseFn read scope deps roots stack seen0 a0 importer xs0 = go seen0 a0 xs0
  where
    go visited acc [] = Ok (visited, acc)
    go visited acc (e :: es) =
      match visitModF parseFn read scope deps roots stack visited acc importer e
        Err err => Err err
        Ok (v2, a2) => go v2 a2 es

-- The walk from the entry file.  The entry is the file the user typed, so it
-- is read from that path when it lies under a root, even when its id reads as
-- another file (`probe.perm.mdk` is not `probe/perm.mdk`); otherwise its id is
-- resolved like an import.
walkFromEntry : (String -> String -> Result ParseError (List Decl)) ->
  (String -> Option String) ->
  String ->
  List String ->
  <IO> Result LoadError (List ModuleId, List (String, String, List Decl))
walkFromEntry parseFn read entry roots =
  let deps = readDeps (findProjectRootOrSelf (parentDir entry))
  let scope = mintScopeOf deps roots
  let spelled = moduleIdOfPath roots entry
  let found = match entryUnderRoots roots entry
    Some hit => Some hit
    None => findModuleFile deps roots spelled
  let edge = match found
    Some (path, root) => EdgeTo {
      id = mintEntry scope roots entry path,
      file = path,
      owningRoot = root,
      homeRoot = root,
    }
    None => EdgeMissing spelled
  visitModF parseFn read scope deps roots [] [] [] "" edge

-- A walk's result as the loaders return it: the modules, with the source records
-- narrowed to them.
finishLoad : Result LoadError (List ModuleId, List (String, String, List Decl)) ->
  Result LoadError (List (String, String, List Decl))
finishLoad (Ok (_, acc)) =
  let _ = settleLoad acc
  Ok acc
finishLoad (Err e) = Err e

-- Load a root file + transitive deps, dependency-first, with an unsaved-buffer
-- override and FILE PATHS in the result, returning `(mod_id, file_path, prog)`
-- triples.
-- A `read` of `(_ => None)` is exactly `loadProgram` (disk-only) plus paths.
-- Uses placeholder-loc `parseResult`.
export
loadProgramFilesE : (String -> Option String) ->
  String ->
  List String ->
  <IO> Result LoadError (List (String, String, List Decl))
loadProgramFilesE read entry roots =
  stageBump "load.plain"
  finishLoad (walkFromEntry (_ src => parseResult src) read entry roots)

-- Like loadProgramFilesE but parses every module with `parseLocatedResult`, so the
-- resulting decls carry REAL ELoc spans (B.10.2b) — the LSP project path uses
-- this so type-error diagnostics get expr-level ranges, mirroring the single-doc
-- `analyzeFrom` over `parseLocated`.
export
loadProgramFilesLocatedE : (String -> Option String) ->
  String ->
  List String ->
  <IO> Result LoadError (List (String, String, List Decl))
loadProgramFilesLocatedE read entry roots =
  stageBump "load.located"
  finishLoad (walkFromEntry (_ src => parseLocatedResult src) read entry roots)

-- ── LSP latency: source-keyed parse memoization (per-keystroke dep reuse) ────
--
-- The LSP runs this whole loader on EVERY didChange.  Profiling showed the
-- `parseLocated` of the import graph is ~80% of an import-bearing keystroke's
-- cost: a buffer that `import json` re-parses json + list + array + string
-- (~2.3k lines) every keystroke even though ONLY the edited entry buffer
-- changed.  `parseCachedLocated` memoizes `parseLocated` by SOURCE STRING in a
-- session-lived Ref: identical dep source across keystrokes hits the cache, so
-- only the (changed) entry buffer actually re-parses.
--
-- Keying on source content (not path) is correct AND robust: `parseLocated` is a
-- pure function of its input, so equal source ⇒ equal located decls (same ELoc
-- line/col).  An edited buffer has new source ⇒ a miss ⇒ a fresh parse.  A load
-- that returns narrows the memo to that graph's sources (`retainParsed`), so it
-- is bounded by the graph and never evicts a module mid-load.

-- memoizing parseLocated: consult the cache by source, else parse + insert.
-- Only SUCCESSES are cached: a failure is cheap (the parse stopped early) and
-- caching it would widen the session-lived cache's type to a Result, which every
-- LSP caller's `Ref (OrdMap (List Decl))` signature would have to follow for
-- no gain.
export
parseCachedLocated : Ref (OrdMap (List Decl)) ->
  String ->
  Result ParseError (List Decl)
parseCachedLocated cacheRef src = match omLookup src !cacheRef
  Some decls => Ok decls
  None => do
    decls <- parseLocatedResult src
    let _ = cacheRef := omInsert src decls !cacheRef
    Ok decls

-- Narrow a parse memo to the entries whose source is in `srcs`: a caller that
-- parsed through the memo without loading a graph (a buffer with no imports)
-- names the sources it still needs.
export
retainParsed : Ref (OrdMap (List Decl)) -> List String -> Unit
retainParsed cacheRef srcs =
  let old = !cacheRef
  cacheRef := omFromPairs (retainedEntries old srcs) omEmpty

retainedEntries : OrdMap (List Decl) -> List String -> List (String, List Decl)
retainedEntries _ [] = []
retainedEntries old (src :: rest) = match omLookup src old
  Some decls => (src, decls) :: retainedEntries old rest
  None => retainedEntries old rest

-- Like loadProgramFilesLocatedE but parses each module through the source-keyed
-- memo `parseCacheRef`.  Behaviourally identical (same located decls per module);
-- only the cost differs (unchanged deps skip re-parsing).  The LSP threads a
-- session-lived cache so reuse spans didChange events.
-- `finishLoad` for a walk that parsed through the memo: the memo narrows to the
-- sources the returned modules were parsed from.
finishCachedLoad : Ref (OrdMap (List Decl)) ->
  Result LoadError (List ModuleId, List (String, String, List Decl)) ->
  Result LoadError (List (String, String, List Decl))
finishCachedLoad parseCacheRef (Ok (_, acc)) =
  retainParsed parseCacheRef (settleLoad acc)
  Ok acc
finishCachedLoad _ (Err e) = Err e

export
loadProgramFilesLocatedCached : Ref (OrdMap (List Decl)) ->
  (String -> Option String) ->
  String ->
  List String ->
  <IO> Result String (List (String, String, List Decl))
loadProgramFilesLocatedCached parseCacheRef read entry roots =
  mapErr
    loadErrorMessage
    (loadProgramFilesLocatedCachedE parseCacheRef read entry roots)

export
loadProgramFilesLocatedCachedE : Ref (OrdMap (List Decl)) ->
  (String -> Option String) ->
  String ->
  List String ->
  <IO> Result LoadError (List (String, String, List Decl))
loadProgramFilesLocatedCachedE parseCacheRef read entry roots =
  stageBump "load.cached"
  finishCachedLoad
    parseCacheRef
    (walkFromEntry
      (_ src => parseCachedLocated parseCacheRef src)
      read
      entry
      roots)

export
loadProgramFilesLocatedCachedSourcesE : Ref (OrdMap (List Decl)) ->
  (String -> Option String) ->
  String ->
  List String ->
  <IO> (Result LoadError (List (String, String, List Decl)), OrdMap String)
loadProgramFilesLocatedCachedSourcesE parseCacheRef read entry roots =
  let sources = Ref omEmpty
  let parse =
    path src =>
      sources := omInsert path src !sources
      parseCachedLocated parseCacheRef src
  stageBump "load.cached"
  let result =
    finishCachedLoad parseCacheRef (walkFromEntry parse read entry roots)
  (result, !sources)
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "stage_count") ((mem "stageBump" false))))
(DUse false (UseGroup ("support" "path") ((mem "dirOf" false) (mem "stripMdk" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omInsert" false) (mem "omLookup" false) (mem "omFromPairs" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "UsePath" true) (mem "Loc" false) (mem "ModuleHome" true) (mem "ModuleId" true) (mem "moduleKey" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "ParseError" false) (mem "parseResult" false) (mem "parseLocated" false) (mem "parseLocatedResult" false) (mem "parseErrorLine" false) (mem "parseErrorCol" false) (mem "parseErrorMessage" false))))
(DUse false (UseGroup ("frontend" "visibility") ((mem "useModId" false))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseAlias ("string") "Str"))
(DUse false (UseGroup ("support" "util") ((mem "contains" false) (mem "reverseL" false) (mem "startsWith" false) (mem "endsWith" false) (mem "joinDot" false) (mem "joinWith" false) (mem "lookupAssoc" false) (mem "splitNl" false) (mem "sortUniqS" false) (mem "testFileSuffix" false))))
(DTypeSig false "lastOr" (TyFun (TyVar "a") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyVar "a"))))
(DFunDef false "lastOr" ((PVar "d") (PList)) (EVar "d"))
(DFunDef false "lastOr" (PWild (PList (PVar "x"))) (EVar "x"))
(DFunDef false "lastOr" ((PVar "d") (PCons PWild (PVar "xs"))) (EApp (EApp (EVar "lastOr") (EVar "d")) (EVar "xs")))
(DTypeSig false "splitOnChar" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "splitOnChar" ((PVar "sep") (PVar "s")) (EApp (EApp (EVar "Str.split") (EVar "sep")) (EVar "s")))
(DTypeSig false "joinSlash" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "joinSlash" ((PList)) (ELit (LString "")))
(DFunDef false "joinSlash" ((PList (PVar "x"))) (EVar "x"))
(DFunDef false "joinSlash" ((PCons (PVar "x") (PVar "xs"))) (EApp (EVar "stringConcat") (EListLit (EVar "x") (ELit (LString "/")) (EApp (EVar "joinSlash") (EVar "xs")))))
(DTypeSig false "slashToDot" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "slashToDot" ((PVar "s")) (EApp (EVar "joinDot") (EApp (EApp (EVar "splitOnChar") (ELit (LString "/"))) (EVar "s"))))
(DTypeSig false "dropPrefix" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "dropPrefix" ((PVar "k") (PVar "s")) (EApp (EApp (EApp (EVar "stringSlice") (EVar "k")) (EApp (EVar "stringLength") (EVar "s"))) (EVar "s")))
(DTypeSig false "fileOfModuleId" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "fileOfModuleId" ((PVar "root") (PVar "modId")) (EApp (EVar "stringConcat") (EListLit (EVar "root") (ELit (LString "/")) (EApp (EVar "joinSlash") (EApp (EApp (EVar "splitOnChar") (ELit (LString "."))) (EVar "modId"))) (ELit (LString ".mdk")))))
(DTypeSig false "relUnderRoots" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "relUnderRoots" ((PList) (PVar "path")) (EVar "path"))
(DFunDef false "relUnderRoots" ((PCons (PVar "r") (PVar "rs")) (PVar "path")) (EBlock (DoLet false false (PVar "pre") (EApp (EVar "stringConcat") (EListLit (EVar "r") (ELit (LString "/"))))) (DoExpr (EIf (EApp (EApp (EVar "startsWith") (EVar "pre")) (EVar "path")) (EApp (EApp (EVar "dropPrefix") (EApp (EVar "stringLength") (EVar "pre"))) (EVar "path")) (EApp (EApp (EVar "relUnderRoots") (EVar "rs")) (EVar "path"))))))
(DTypeSig false "moduleIdOfPath" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "moduleIdOfPath" ((PVar "roots") (PVar "path")) (EBlock (DoLet false false (PVar "rel") (EApp (EApp (EVar "relUnderRoots") (EVar "roots")) (EVar "path"))) (DoExpr (EApp (EVar "slashToDot") (EApp (EApp (EVar "optionOr") (EVar "rel")) (EApp (EApp (EVar "Str.stripSuffix") (ELit (LString ".mdk"))) (EVar "rel")))))))
(DTypeSig true "readSourceE" (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "Option") (TyCon "String"))) (TyCon "String")))))
(DFunDef false "readSourceE" ((PVar "path")) (EBlock (DoExpr (EApp (EVar "stageBump") (ELit (LString "read.source")))) (DoExpr (EMatch (EApp (EVar "readFile") (EVar "path")) (arm (PCon "Ok" (PVar "src")) () (EApp (EVar "Ok") (EVar "src"))) (arm (PCon "Err" (PVar "e")) () (EIf (EApp (EApp (EVar "endsWith") (EVar "readFileNotUtf8Suffix")) (EVar "e")) (EApp (EVar "Err") (EVar "None")) (EApp (EVar "Err") (EApp (EVar "Some") (EVar "e")))))))))
(DTypeSig false "readFileNotUtf8Suffix" (TyCon "String"))
(DFunDef false "readFileNotUtf8Suffix" () (ELit (LString ": not valid UTF-8 (use readFileBytes for raw bytes)")))
(DTypeSig true "sourceNotUtf8Message" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "sourceNotUtf8Message" ((PVar "path")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ": not valid UTF-8; re-save the file as UTF-8"))))
(DTypeSig true "readSource" (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "readSource" ((PVar "path")) (EMatch (EApp (EVar "readSourceE") (EVar "path")) (arm (PCon "Ok" (PVar "src")) () (EApp (EVar "Ok") (EVar "src"))) (arm (PCon "Err" (PCon "None")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "Error: ")) (EApp (EVar "$core.display") (EApp (EVar "sourceNotUtf8Message") (EVar "path")))) (ELit (LString ""))))) (arm (PCon "Err" (PCon "Some" (PVar "e"))) () (EApp (EVar "Err") (EVar "e")))))
(DTypeSig true "readVerbTarget" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))
(DFunDef false "readVerbTarget" ((PVar "verb") (PVar "path")) (EMatch (EApp (EVar "readSourceE") (EVar "path")) (arm (PCon "Ok" (PVar "src")) () (EApp (EVar "Ok") (EVar "src"))) (arm (PCon "Err" (PCon "None")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "Error: ")) (EApp (EVar "$core.display") (EApp (EVar "sourceNotUtf8Message") (EVar "path")))) (ELit (LString ""))))) (arm (PCon "Err" (PCon "Some" (PVar "e"))) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka ")) (EApp (EVar "$core.display") (EVar "verb"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString "")))))))
(DTypeSig true "findProjectRoot" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "findProjectRoot" ((PVar "startDir")) (EApp (EVar "findRootGo") (EVar "startDir")))
(DTypeSig true "findProjectRootOrSelf" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "findProjectRootOrSelf" ((PVar "startDir")) (EApp (EApp (EVar "optionOr") (EVar "startDir")) (EApp (EVar "findProjectRoot") (EVar "startDir"))))
(DTypeSig true "entrySearchRoots" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "entrySearchRoots" ((PVar "entryDir")) (EBlock (DoLet false false (PVar "projRoot") (EApp (EVar "findProjectRootOrSelf") (EVar "entryDir"))) (DoExpr (EIf (EBinOp "==" (EVar "projRoot") (EVar "entryDir")) (EListLit (EVar "projRoot")) (EListLit (EVar "entryDir") (EVar "projRoot"))))))
(DTypeSig true "targetSearchRoots" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "targetSearchRoots" ((PVar "stdlibDir") (PVar "target")) (EBinOp "++" (EApp (EVar "entrySearchRoots") (EApp (EVar "dirOf") (EVar "target"))) (EListLit (EVar "stdlibDir"))))
(DTypeSig false "findRootGo" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "findRootGo" ((PVar "cur")) (EIf (EApp (EVar "fileExists") (EApp (EVar "stringConcat") (EListLit (EVar "cur") (ELit (LString "/medaka.toml"))))) (EApp (EVar "Some") (EVar "cur")) (EBlock (DoLet false false (PVar "p") (EApp (EVar "parentDir") (EVar "cur"))) (DoExpr (EIf (EBinOp "||" (EBinOp "==" (EVar "p") (EVar "cur")) (EBinOp "==" (EApp (EVar "stringLength") (EVar "p")) (ELit (LInt 0)))) (EVar "None") (EApp (EVar "findRootGo") (EVar "p")))))))
(DTypeSig false "parentDir" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "parentDir" () (EVar "dirOf"))
(DTypeSig false "unquote" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "unquote" ((PVar "s")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "stringLength") (EVar "s"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp ">=" (EVar "n") (ELit (LInt 2))) (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (ELit (LInt 1))) (EVar "s")) (ELit (LString "\"")))) (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "n")) (EVar "s")) (ELit (LString "\"")))) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 1))) (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "s")) (EVar "s")))))
(DTypeSig false "keyBeforeEq" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "keyBeforeEq" ((PVar "line")) (EMatch (EApp (EApp (EVar "stringIndexOf") (ELit (LString "="))) (EVar "line")) (arm (PCon "Some" (PVar "i")) () (EApp (EVar "Str.trimAscii") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EVar "i")) (EVar "line")))) (arm (PCon "None") () (ELit (LString "")))))
(DTypeSig false "valAfterEq" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "valAfterEq" ((PVar "line")) (EApp (EVar "unquote") (EApp (EVar "rawValAfterEq") (EVar "line"))))
(DTypeSig false "rawValAfterEq" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "rawValAfterEq" ((PVar "line")) (EMatch (EApp (EApp (EVar "stringIndexOf") (ELit (LString "="))) (EVar "line")) (arm (PCon "Some" (PVar "i")) () (EApp (EVar "Str.trimAscii") (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EVar "stringLength") (EVar "line"))) (EVar "line")))) (arm (PCon "None") () (ELit (LString "")))))
(DTypeSig false "collectDeps" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "collectDeps" ((PVar "_root") (PList)) (EListLit))
(DFunDef false "collectDeps" ((PVar "root") (PCons (PVar "line") (PVar "rest"))) (EBlock (DoLet false false (PVar "t") (EApp (EVar "Str.trimAscii") (EVar "line"))) (DoExpr (EIf (EBinOp "==" (EVar "t") (ELit (LString "[dependencies]"))) (EApp (EApp (EVar "collectDepsIn") (EVar "root")) (EVar "rest")) (EApp (EApp (EVar "collectDeps") (EVar "root")) (EVar "rest"))))))
(DTypeSig false "collectDepsIn" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "collectDepsIn" ((PVar "_root") (PList)) (EListLit))
(DFunDef false "collectDepsIn" ((PVar "root") (PCons (PVar "line") (PVar "rest"))) (EBlock (DoLet false false (PVar "t") (EApp (EVar "Str.trimAscii") (EVar "line"))) (DoExpr (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "["))) (EVar "t")) (EApp (EApp (EVar "collectDeps") (EVar "root")) (EBinOp "::" (EVar "line") (EVar "rest"))) (EBlock (DoLet false false (PVar "k") (EApp (EVar "keyBeforeEq") (EVar "t"))) (DoExpr (EIf (EBinOp "==" (EVar "k") (ELit (LString ""))) (EApp (EApp (EVar "collectDepsIn") (EVar "root")) (EVar "rest")) (EBinOp "::" (ETuple (EVar "k") (EApp (EApp (EVar "joinPathL") (EVar "root")) (EApp (EVar "valAfterEq") (EVar "t")))) (EApp (EApp (EVar "collectDepsIn") (EVar "root")) (EVar "rest"))))))))))
(DTypeSig false "joinPathL" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "joinPathL" ((PVar "root") (PVar "p")) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "p")) (EVar "p") (EIf (EBinOp "==" (EVar "root") (ELit (LString ""))) (EVar "p") (EApp (EVar "stringConcat") (EListLit (EVar "root") (ELit (LString "/")) (EVar "p"))))))
(DTypeSig true "readDeps" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "readDeps" ((PVar "root")) (EBlock (DoLet false false (PVar "tomlPath") (EApp (EVar "stringConcat") (EListLit (EVar "root") (ELit (LString "/medaka.toml"))))) (DoExpr (EIf (EApp (EVar "fileExists") (EVar "tomlPath")) (EMatch (EApp (EVar "readFile") (EVar "tomlPath")) (arm (PCon "Err" PWild) () (EListLit)) (arm (PCon "Ok" (PVar "src")) () (EApp (EApp (EVar "collectDeps") (EVar "root")) (EApp (EVar "splitNl") (EVar "src"))))) (EListLit)))))
(DTypeSig false "collectLibs" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "collectLibs" ((PVar "_root") (PList)) (EListLit))
(DFunDef false "collectLibs" ((PVar "root") (PCons (PVar "line") (PVar "rest"))) (EBlock (DoLet false false (PVar "t") (EApp (EVar "Str.trimAscii") (EVar "line"))) (DoExpr (EIf (EBinOp "==" (EVar "t") (ELit (LString "[foreign-libraries]"))) (EApp (EApp (EVar "collectLibsIn") (EVar "root")) (EVar "rest")) (EApp (EApp (EVar "collectLibs") (EVar "root")) (EVar "rest"))))))
(DTypeSig false "collectLibsIn" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "collectLibsIn" ((PVar "_root") (PList)) (EListLit))
(DFunDef false "collectLibsIn" ((PVar "root") (PCons (PVar "line") (PVar "rest"))) (EBlock (DoLet false false (PVar "t") (EApp (EVar "Str.trimAscii") (EVar "line"))) (DoExpr (EIf (EBinOp "||" (EBinOp "==" (EVar "t") (ELit (LString ""))) (EApp (EApp (EVar "startsWith") (ELit (LString "#"))) (EVar "t"))) (EApp (EApp (EVar "collectLibsIn") (EVar "root")) (EVar "rest")) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "["))) (EVar "t")) (EApp (EApp (EVar "collectLibs") (EVar "root")) (EBinOp "::" (EVar "line") (EVar "rest"))) (EBlock (DoLet false false (PVar "k") (EApp (EVar "keyBeforeEq") (EVar "t"))) (DoExpr (EIf (EBinOp "==" (EVar "k") (ELit (LString ""))) (EApp (EApp (EVar "collectLibsIn") (EVar "root")) (EVar "rest")) (EBlock (DoLet false false (PVar "v") (EApp (EVar "valAfterEq") (EVar "t"))) (DoLet false false (PVar "dir") (EIf (EBinOp "==" (EVar "v") (ELit (LString ""))) (ELit (LString "")) (EApp (EApp (EVar "joinPathL") (EVar "root")) (EVar "v")))) (DoExpr (EBinOp "::" (ETuple (EVar "k") (EVar "dir")) (EApp (EApp (EVar "collectLibsIn") (EVar "root")) (EVar "rest")))))))))))))
(DTypeSig true "readForeignLibs" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "readForeignLibs" ((PVar "root")) (EBlock (DoLet false false (PVar "tomlPath") (EApp (EVar "stringConcat") (EListLit (EVar "root") (ELit (LString "/medaka.toml"))))) (DoExpr (EIf (EApp (EVar "fileExists") (EVar "tomlPath")) (EMatch (EApp (EVar "readFile") (EVar "tomlPath")) (arm (PCon "Err" PWild) () (EListLit)) (arm (PCon "Ok" (PVar "src")) () (EApp (EApp (EVar "collectLibs") (EVar "root")) (EApp (EVar "splitNl") (EVar "src"))))) (EListLit)))))
(DTypeSig false "resolveDepFile" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String")))))))
(DFunDef false "resolveDepFile" ((PVar "deps") (PVar "modId")) (EMatch (EApp (EApp (EVar "splitOnChar") (ELit (LString "."))) (EVar "modId")) (arm (PList) () (EVar "None")) (arm (PCons (PVar "seg0") (PVar "restSegs")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "lookupAssoc") (EVar "seg0")) (EVar "deps"))) (ELam ((PVar "depRoot")) (EMatch (EVar "restSegs") (arm (PList) () (EVar "None")) (arm PWild () (EBlock (DoLet false false (PVar "path") (EApp (EApp (EVar "fileOfModuleId") (EVar "depRoot")) (EApp (EVar "joinDot") (EVar "restSegs")))) (DoExpr (EIf (EApp (EVar "fileExists") (EVar "path")) (EApp (EVar "Some") (ETuple (EVar "path") (EVar "depRoot"))) (EVar "None")))))))))))
(DTypeSig true "unknownModuleIdOf" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "unknownModuleIdOf" ((PVar "msg")) (EBlock (DoLet false false (PVar "prefix") (ELit (LString "unknown module: "))) (DoExpr (EIf (EApp (EApp (EVar "startsWith") (EVar "prefix")) (EVar "msg")) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "stringSlice") (EApp (EVar "stringLength") (EVar "prefix"))) (EApp (EVar "stringLength") (EVar "msg"))) (EVar "msg"))) (EVar "None")))))
(DTypeSig true "findImportLoc" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "Option") (TyCon "Loc")))))
(DFunDef false "findImportLoc" (PWild (PList)) (EVar "None"))
(DFunDef false "findImportLoc" ((PVar "mid") (PCons (PCon "DUse" PWild (PVar "path") (PVar "loc")) (PVar "rest"))) (EIf (EBinOp "==" (EApp (EVar "useModId") (EVar "path")) (EVar "mid")) (EApp (EVar "Some") (EVar "loc")) (EApp (EApp (EVar "findImportLoc") (EVar "mid")) (EVar "rest"))))
(DFunDef false "findImportLoc" ((PVar "mid") (PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest"))) (EApp (EApp (EVar "findImportLoc") (EVar "mid")) (EBinOp "::" (EVar "d") (EVar "rest"))))
(DFunDef false "findImportLoc" ((PVar "mid") (PCons PWild (PVar "rest"))) (EApp (EApp (EVar "findImportLoc") (EVar "mid")) (EVar "rest")))
(DTypeSig true "availableModuleIds" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "availableModuleIds" ((PVar "stdlibDir")) (EApp (EVar "sortUniqS") (EApp (EApp (EVar "moduleIdsUnder") (EVar "stdlibDir")) (ELit (LString "")))))
(DTypeSig false "moduleIdsUnder" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "moduleIdsUnder" ((PVar "dir") (PVar "prefix")) (EMatch (EApp (EVar "listDir") (EVar "dir")) (arm (PCon "Err" PWild) () (EListLit)) (arm (PCon "Ok" (PVar "entries")) () (EApp (EApp (EApp (EVar "entryModuleIds") (EVar "dir")) (EVar "prefix")) (EVar "entries")))))
(DTypeSig false "entryModuleIds" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "entryModuleIds" ((PVar "dir") (PVar "prefix") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PVar "name") (PVar "rest"))) (EBlock (DoLet false false (PVar "here") (EMatch (EApp (EVar "mdkBaseName") (EVar "name")) (arm (PCon "Some" (PVar "base")) () (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "prefix"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "base"))) (ELit (LString ""))))) (arm (PCon "None") () (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "."))) (EVar "name")) (EListLit) (EApp (EApp (EVar "moduleIdsUnder") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "")))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "prefix"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ".")))))))) (DoExpr (EBinOp "++" (EVar "here") (EApp (EVar "go") (EVar "rest")))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "mdkBaseName" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "mdkBaseName" ((PVar "name")) (EIf (EBinOp "&&" (EApp (EApp (EVar "endsWith") (ELit (LString ".mdk"))) (EVar "name")) (EApp (EVar "not") (EApp (EApp (EVar "startsWith") (ELit (LString "."))) (EVar "name")))) (EBlock (DoLet false false (PVar "base") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EBinOp "-" (EApp (EVar "stringLength") (EVar "name")) (ELit (LInt 4)))) (EVar "name"))) (DoExpr (EIf (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "base") (ELit (LString "core"))) (EBinOp "==" (EVar "base") (ELit (LString "runtime")))) (EApp (EApp (EVar "endsWith") (ELit (LString "_test"))) (EVar "base"))) (EVar "None") (EApp (EVar "Some") (EVar "base"))))) (EVar "None")))
(DTypeSig true "availableModulesText" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "availableModulesText" ((PVar "stdlibDir")) (EMatch (EApp (EVar "availableModuleIds") (EVar "stdlibDir")) (arm (PList) () (ELit (LString ""))) (arm (PVar "ids") () (EApp (EVar "stringConcat") (EListLit (ELit (LString "available modules: ")) (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EVar "ids")))))))
(DTypeSig true "availableModulesHint" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "availableModulesHint" ((PVar "stdlibDir")) (EMatch (EApp (EVar "availableModulesText") (EVar "stdlibDir")) (arm (PLit (LString "")) () (ELit (LString ""))) (arm (PVar "txt") () (EBinOp "++" (ELit (LString "; ")) (EVar "txt")))))
(DTypeSig false "findModuleFile" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))))))))
(DFunDef false "findModuleFile" ((PVar "deps") (PVar "roots") (PVar "modId")) (EMatch (EApp (EApp (EVar "resolveDepFile") (EVar "deps")) (EVar "modId")) (arm (PCon "Some" (PVar "pathRoot")) () (EApp (EVar "Some") (EVar "pathRoot"))) (arm (PCon "None") () (EApp (EApp (EVar "findInRoots") (EVar "roots")) (EVar "modId")))))
(DTypeSig false "findInRoots" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String")))))))
(DFunDef false "findInRoots" ((PList) PWild) (EVar "None"))
(DFunDef false "findInRoots" ((PCons (PVar "r") (PVar "rs")) (PVar "modId")) (EBlock (DoLet false false (PVar "path") (EApp (EApp (EVar "fileOfModuleId") (EVar "r")) (EVar "modId"))) (DoExpr (EIf (EApp (EVar "fileExists") (EVar "path")) (EApp (EVar "Some") (ETuple (EVar "path") (EVar "r"))) (EApp (EApp (EVar "findInRoots") (EVar "rs")) (EVar "modId"))))))
(DTypeSig true "stdinEntry" (TyCon "String"))
(DFunDef false "stdinEntry" () (ELit (LString "<stdin>")))
(DTypeSig true "readStdinProgram" (TyFun (TyCon "Unit") (TyEffect ("Stdin") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "readStdinProgram" (PWild) (EBlock (DoLet false false (PVar "text") (EApp (EVar "readAll") (ELit LUnit))) (DoExpr (EIf (EBinOp "==" (EVar "text") (ELit (LString ""))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "stdinEntry"))) (ELit (LString ": no program text could be read from standard input (it is empty, closed or unreadable)")))) (EIf (EApp (EApp (EVar "Str.contains") (ELit (LString "�"))) (EVar "text")) (EApp (EVar "Err") (EApp (EVar "sourceNotUtf8Message") (EVar "stdinEntry"))) (EApp (EVar "Ok") (EVar "text")))))))
(DTypeSig true "stdinReadOverride" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "stdinReadOverride" ((PVar "text") (PVar "path")) (EIf (EBinOp "==" (EVar "path") (EVar "stdinEntry")) (EApp (EVar "Some") (EVar "text")) (EVar "None")))
(DTypeSig false "entryUnderRoots" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String")))))))
(DFunDef false "entryUnderRoots" ((PList) PWild) (EVar "None"))
(DFunDef false "entryUnderRoots" ((PCons (PVar "r") (PVar "rs")) (PVar "entry")) (EBlock (DoLet false false (PVar "under") (EApp (EApp (EVar "entryUnder") (EVar "r")) (EVar "entry"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "/=" (EVar "entry") (ELit (LString ""))) (EVar "under")) (EBinOp "||" (EBinOp "==" (EVar "entry") (EVar "stdinEntry")) (EApp (EVar "fileExists") (EVar "entry")))) (EApp (EVar "Some") (ETuple (EVar "entry") (EVar "r"))) (EApp (EApp (EVar "entryUnderRoots") (EVar "rs")) (EVar "entry"))))))
(DTypeSig false "entryUnder" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "entryUnder" ((PVar "r") (PVar "entry")) (EBinOp "||" (EApp (EApp (EVar "startsWith") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString "/")))) (EVar "entry")) (EBinOp "&&" (EBinOp "==" (EVar "r") (ELit (LString "."))) (EApp (EVar "not") (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "entry"))))))
(DData Public "LoadError" () ((variant "LoadMsg" (ConPos (TyCon "String"))) (variant "LoadParseFailed" (ConPos (TyCon "String") (TyCon "String") (TyCon "ParseError"))) (variant "LoadCycle" (ConPos (TyCon "String") (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Loc"))))) (variant "LoadTestImport" (ConPos (TyCon "String") (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Loc"))))) (variant "LoadNotImportable" (ConPos (TyCon "String") (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Loc")))))) ())
(DTypeSig true "loadErrorMessage" (TyFun (TyCon "LoadError") (TyCon "String")))
(DFunDef false "loadErrorMessage" ((PCon "LoadMsg" (PVar "m"))) (EVar "m"))
(DFunDef false "loadErrorMessage" ((PCon "LoadCycle" (PVar "m") PWild PWild)) (EVar "m"))
(DFunDef false "loadErrorMessage" ((PCon "LoadTestImport" (PVar "m") PWild PWild)) (EVar "m"))
(DFunDef false "loadErrorMessage" ((PCon "LoadNotImportable" (PVar "m") PWild PWild)) (EVar "m"))
(DFunDef false "loadErrorMessage" ((PCon "LoadParseFailed" (PVar "path") PWild (PVar "e"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "parseErrorLine") (EVar "e")))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "parseErrorCol") (EVar "e")))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EVar "parseErrorMessage") (EVar "e")))) (ELit (LString ""))))
(DTypeSig true "loadErrorSite" (TyFun (TyCon "String") (TyFun (TyCon "LoadError") (TyApp (TyCon "Option") (TyTuple (TyCon "DiagCode") (TyCon "String") (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "Loc")))))))
(DFunDef false "loadErrorSite" ((PVar "target") (PCon "LoadCycle" (PVar "m") (PVar "path") (PVar "site"))) (EApp (EVar "Some") (ETuple (EVar "RModuleLoad") (EVar "m") (EApp (EApp (EApp (EVar "siteFile") (EVar "target")) (EVar "path")) (EVar "site")) (EApp (EApp (EVar "map") (EVar "fst")) (EVar "site")) (EApp (EApp (EVar "map") (EVar "snd")) (EVar "site")))))
(DFunDef false "loadErrorSite" ((PVar "target") (PCon "LoadTestImport" (PVar "m") (PVar "path") (PVar "site"))) (EApp (EVar "Some") (ETuple (EVar "RTestModuleImport") (EVar "m") (EApp (EApp (EApp (EVar "siteFile") (EVar "target")) (EVar "path")) (EVar "site")) (EApp (EApp (EVar "map") (EVar "fst")) (EVar "site")) (EApp (EApp (EVar "map") (EVar "snd")) (EVar "site")))))
(DFunDef false "loadErrorSite" ((PVar "target") (PCon "LoadNotImportable" (PVar "m") (PVar "path") (PVar "site"))) (EApp (EVar "Some") (ETuple (EVar "RModuleLoad") (EVar "m") (EApp (EApp (EApp (EVar "siteFile") (EVar "target")) (EVar "path")) (EVar "site")) (EApp (EApp (EVar "map") (EVar "fst")) (EVar "site")) (EApp (EApp (EVar "map") (EVar "snd")) (EVar "site")))))
(DFunDef false "loadErrorSite" (PWild PWild) (EVar "None"))
(DTypeSig false "siteFile" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Loc"))) (TyCon "String")))))
(DFunDef false "siteFile" (PWild (PVar "path") (PCon "Some" PWild)) (EVar "path"))
(DFunDef false "siteFile" ((PVar "target") PWild (PCon "None")) (EVar "target"))
(DTypeSig false "readModuleAt" (TyFun (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "ParseError")) (TyApp (TyCon "List") (TyCon "Decl"))))) (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyApp (TyCon "List") (TyCon "Decl"))))))))
(DFunDef false "readModuleAt" ((PVar "parseFn") (PVar "read") (PVar "path")) (EMatch (EApp (EVar "read") (EVar "path")) (arm (PCon "Some" (PVar "src")) () (EApp (EApp (EApp (EVar "parsedModule") (EVar "parseFn")) (EVar "path")) (EVar "src"))) (arm (PCon "None") () (EMatch (EApp (EVar "readSourceE") (EVar "path")) (arm (PCon "Err" (PCon "None")) () (EApp (EVar "Err") (EApp (EVar "LoadMsg") (EApp (EVar "sourceNotUtf8Message") (EVar "path"))))) (arm (PCon "Err" (PCon "Some" (PVar "e"))) () (EApp (EVar "Err") (EApp (EVar "LoadMsg") (EVar "e")))) (arm (PCon "Ok" (PVar "src")) () (EApp (EApp (EApp (EVar "parsedModule") (EVar "parseFn")) (EVar "path")) (EVar "src")))))))
(DTypeSig false "parsedModule" (TyFun (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "ParseError")) (TyApp (TyCon "List") (TyCon "Decl"))))) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyApp (TyCon "List") (TyCon "Decl")))))))
(DFunDef false "parsedModule" ((PVar "parseFn") (PVar "path") (PVar "src")) (EBlock (DoExpr (EApp (EApp (EVar "noteLoadedSource") (EVar "path")) (EVar "src"))) (DoExpr (EApp (EApp (EVar "mapErr") (EApp (EApp (EVar "LoadParseFailed") (EVar "path")) (EVar "src"))) (EApp (EApp (EVar "parseFn") (EVar "path")) (EVar "src"))))))
(DData Private "LoadRecords" () ((variant "LoadRecords" (ConNamed (field "sources" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "homes" (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "String"))))))) ())
(DTypeSig false "loadedSourcesRef" (TyApp (TyCon "Ref") (TyCon "LoadRecords")))
(DFunDef false "loadedSourcesRef" () (EApp (EVar "Ref") (ERecordCreate "LoadRecords" ((fa "sources" (EVar "omEmpty")) (fa "homes" (EVar "omEmpty"))))))
(DTypeSig true "clearLoadedSourceRecords" (TyFun (TyCon "Unit") (TyCon "Unit")))
(DFunDef false "clearLoadedSourceRecords" ((PLit LUnit)) (EApp (EApp (EVar "setRef") (EVar "loadedSourcesRef")) (ERecordCreate "LoadRecords" ((fa "sources" (EVar "omEmpty")) (fa "homes" (EVar "omEmpty"))))))
(DTypeSig false "noteLoadedSource" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Unit"))))
(DFunDef false "noteLoadedSource" ((PVar "path") (PVar "src")) (EBlock (DoLet false false (PVar "records") (EUnOp "!" (EVar "loadedSourcesRef"))) (DoExpr (EApp (EApp (EVar "setRef") (EVar "loadedSourcesRef")) (ERecordUpdate (EVar "records") ((fa "sources" (EApp (EApp (EApp (EVar "omInsert") (EVar "path")) (EVar "src")) (EFieldAccess (EVar "records") "sources")))))))))
(DTypeSig false "noteLoadedHome" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Unit")))))
(DFunDef false "noteLoadedHome" ((PVar "key") (PVar "path") (PVar "homeRoot")) (EBlock (DoLet false false (PVar "records") (EUnOp "!" (EVar "loadedSourcesRef"))) (DoExpr (EApp (EApp (EVar "setRef") (EVar "loadedSourcesRef")) (ERecordUpdate (EVar "records") ((fa "homes" (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (ETuple (EVar "path") (EVar "homeRoot"))) (EFieldAccess (EVar "records") "homes")))))))))
(DTypeSig true "loadedSourceOf" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "loadedSourceOf" ((PVar "path")) (EApp (EApp (EVar "omLookup") (EVar "path")) (EFieldAccess (EUnOp "!" (EVar "loadedSourcesRef")) "sources")))
(DTypeSig false "loadedHomeOf" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "loadedHomeOf" ((PVar "key")) (EApp (EApp (EVar "omLookup") (EVar "key")) (EFieldAccess (EUnOp "!" (EVar "loadedSourcesRef")) "homes")))
(DTypeSig false "settleLoad" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "settleLoad" ((PVar "acc")) (EBlock (DoLet false false (PVar "kept") (EApp (EVar "loadedPairs") (EVar "acc"))) (DoExpr (EApp (EApp (EVar "setRef") (EVar "loadedSourcesRef")) (ERecordCreate "LoadRecords" ((fa "sources" (EApp (EApp (EVar "omFromPairs") (EVar "kept")) (EVar "omEmpty"))) (fa "homes" (EApp (EApp (EVar "omFromPairs") (EApp (EVar "loadedHomes") (EVar "acc"))) (EVar "omEmpty"))))))) (DoExpr (EApp (EApp (EVar "map") (EVar "snd")) (EVar "kept")))))
(DTypeSig false "loadedPairs" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "loadedPairs" ((PVar "mods")) (EApp (EApp (EVar "flatMap") (ELam ((PTuple PWild (PVar "path") PWild)) (EApp (EVar "toList") (EApp (EApp (EVar "map") (ELam ((PVar "src")) (ETuple (EVar "path") (EVar "src")))) (EApp (EVar "loadedSourceOf") (EVar "path")))))) (EVar "mods")))
(DTypeSig false "loadedHomes" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "loadedHomes" ((PVar "mods")) (EApp (EApp (EVar "flatMap") (ELam ((PTuple (PVar "key") PWild PWild)) (EApp (EVar "toList") (EApp (EApp (EVar "map") (ELam ((PVar "home")) (ETuple (EVar "key") (EVar "home")))) (EApp (EVar "loadedHomeOf") (EVar "key")))))) (EVar "mods")))
(DTypeSig false "splitDot" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "splitDot" ((PVar "s")) (EApp (EApp (EVar "splitOnChar") (ELit (LString "."))) (EVar "s")))
(DData Private "MintScope" () ((variant "MintScope" (ConNamed (field "stdlibRoot" (TyApp (TyCon "Option") (TyCon "String"))) (field "searchRoots" (TyApp (TyCon "List") (TyCon "String"))) (field "packages" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (field "depNames" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DTypeSig false "mintScopeOf" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "MintScope")))))
(DFunDef false "mintScopeOf" ((PVar "deps") (PVar "roots")) (EBlock (DoLet false false (PVar "decls") (EApp (EVar "dependencyDecls") (EVar "deps"))) (DoLet false false (PVar "cStdlib") (EMatch (EApp (EVar "reverseL") (EVar "roots")) (arm (PList) () (EVar "None")) (arm (PCons (PVar "r") PWild) () (EApp (EVar "Some") (EApp (EVar "canonicalizePath") (EVar "r")))))) (DoExpr (ERecordCreate "MintScope" ((fa "stdlibRoot" (EVar "cStdlib")) (fa "searchRoots" (EApp (EApp (EVar "filter") (ELam ((PVar "r")) (EBinOp "/=" (EApp (EVar "Some") (EVar "r")) (EVar "cStdlib")))) (EApp (EApp (EVar "map") (EVar "canonicalizePath")) (EVar "roots")))) (fa "packages" (EApp (EVar "firstNamePerRoot") (EVar "decls"))) (fa "depNames" (EApp (EVar "sortUniqS") (EApp (EApp (EVar "map") (EVar "fst")) (EVar "decls")))))))))
(DTypeSig false "dependencyDecls" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "dependencyDecls" ((PVar "deps")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EListLit)) (clause ((PVar "seen") (PCons (PTuple (PVar "name") (PVar "root")) (PVar "rest"))) (EBlock (DoLet false false (PVar "cRoot") (EApp (EVar "canonicalizePath") (EVar "root"))) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EVar "cRoot")) (EVar "seen")) (arm (PCon "Some" PWild) () (EBinOp "::" (ETuple (EVar "name") (EVar "cRoot")) (EApp (EApp (EVar "go") (EVar "seen")) (EVar "rest")))) (arm (PCon "None") () (EBinOp "::" (ETuple (EVar "name") (EVar "cRoot")) (EApp (EApp (EVar "go") (EApp (EApp (EApp (EVar "omInsert") (EVar "cRoot")) (EVar "name")) (EVar "seen"))) (EBinOp "++" (EVar "rest") (EApp (EVar "readDeps") (EVar "root")))))))))))) (EApp (EApp (EVar "go") (EVar "omEmpty")) (EVar "deps"))))
(DTypeSig false "firstNamePerRoot" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "firstNamePerRoot" ((PVar "decls")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EListLit)) (clause ((PVar "seen") (PCons (PTuple (PVar "name") (PVar "cRoot")) (PVar "rest"))) (EMatch (EApp (EApp (EVar "omLookup") (EVar "cRoot")) (EVar "seen")) (arm (PCon "Some" PWild) () (EApp (EApp (EVar "go") (EVar "seen")) (EVar "rest"))) (arm (PCon "None") () (EBinOp "::" (ETuple (EVar "name") (EVar "cRoot")) (EApp (EApp (EVar "go") (EApp (EApp (EApp (EVar "omInsert") (EVar "cRoot")) (EVar "name")) (EVar "seen"))) (EVar "rest")))))))) (EApp (EApp (EVar "go") (EVar "omEmpty")) (EVar "decls"))))
(DTypeSig false "segmentsUnder" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "segmentsUnder" ((PVar "cRoot") (PVar "cPath")) (EApp (EApp (EVar "segmentsBelow") (EListLit (EVar "cRoot"))) (EVar "cPath")))
(DTypeSig false "segmentsBelow" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "segmentsBelow" ((PVar "roots") (PVar "path")) (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EVar "relUnderRoots") (EVar "roots")) (EVar "path")) (EVar "stripMdk")) (EApp (EVar "splitOnChar") (ELit (LString "/")))))
(DTypeSig false "mintImported" (TyFun (TyCon "MintScope") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyTuple (TyCon "ModuleId") (TyCon "String")))))))
(DFunDef false "mintImported" ((PVar "scope") (PVar "path") (PVar "owningRoot")) (EBlock (DoLet false false (PVar "cPath") (EApp (EVar "canonicalizePath") (EVar "path"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "mintAt") (EVar "scope")) (EVar "cPath")) (EVar "cPath")) (arm (PCon "Some" (PVar "minted")) () (EVar "minted")) (arm (PCon "None") () (EApp (EApp (EVar "optionOr") (ETuple (EApp (EVar "ModuleFile") (EVar "cPath")) (EVar "owningRoot"))) (EApp (EApp (EApp (EApp (EVar "mintSpelled") (EVar "scope")) (EVar "cPath")) (EVar "owningRoot")) (EVar "path"))))))))
(DTypeSig false "mintSpelled" (TyFun (TyCon "MintScope") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyCon "ModuleId") (TyCon "String")))))))))
(DFunDef false "mintSpelled" ((PVar "scope") (PVar "cPath") (PVar "root") (PVar "path")) (EApp (EApp (EApp (EVar "mintAt") (EVar "scope")) (EVar "cPath")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "canonicalizePath") (EVar "root")))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "relUnderRoots") (EListLit (EVar "root"))) (EVar "path")))) (ELit (LString "")))))
(DTypeSig false "mintAt" (TyFun (TyCon "MintScope") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyCon "ModuleId") (TyCon "String"))))))))
(DFunDef false "mintAt" ((PVar "scope") (PVar "cPath") (PVar "at")) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "home") (PVar "cRoot"))) (ETuple (EApp (EApp (EApp (EVar "spelledOrFile") (EVar "scope")) (EVar "cPath")) (EApp (EApp (EVar "ModuleAt") (EVar "home")) (EApp (EApp (EVar "segmentsUnder") (EVar "cRoot")) (EVar "at")))) (EVar "cRoot")))) (EApp (EApp (EVar "fileHome") (EVar "scope")) (EVar "at"))))
(DTypeSig false "fileHome" (TyFun (TyCon "MintScope") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "ModuleHome") (TyCon "String"))))))
(DFunDef false "fileHome" ((PVar "scope") (PVar "at")) (EMatch (EApp (EApp (EVar "find") (ELam ((PVar "c")) (EApp (EApp (EVar "underDir") (EVar "c")) (EVar "at")))) (EApp (EVar "toList") (EFieldAccess (EVar "scope") "stdlibRoot"))) (arm (PCon "Some" (PVar "cStdlib")) () (EApp (EVar "Some") (ETuple (EVar "StdlibHome") (EVar "cStdlib")))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "search") (EApp (EApp (EApp (EVar "fold") (EApp (EVar "outerOf") (EVar "at"))) (EVar "None")) (EFieldAccess (EVar "scope") "searchRoots"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "fold") (EApp (EVar "innerPackageOf") (EVar "at"))) (EVar "None")) (EFieldAccess (EVar "scope") "packages")) (arm (PCon "Some" (PTuple (PVar "name") (PVar "cRoot"))) () (EIf (EApp (EApp (EVar "packageWins") (EVar "cRoot")) (EVar "search")) (EApp (EVar "Some") (ETuple (EApp (EApp (EVar "DependencyHome") (EVar "name")) (EVar "cRoot")) (EVar "cRoot"))) (EApp (EApp (EVar "map") (EVar "rootHome")) (EVar "search")))) (arm (PCon "None") () (EApp (EApp (EVar "map") (EVar "rootHome")) (EVar "search")))))))))
(DTypeSig false "rootHome" (TyFun (TyCon "String") (TyTuple (TyCon "ModuleHome") (TyCon "String"))))
(DFunDef false "rootHome" ((PVar "r")) (ETuple (EApp (EVar "RootHome") (EVar "r")) (EVar "r")))
(DTypeSig false "packageWins" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyCon "Bool"))))
(DFunDef false "packageWins" (PWild (PCon "None")) (EVar "True"))
(DFunDef false "packageWins" ((PVar "cRoot") (PCon "Some" (PVar "r"))) (EBinOp ">" (EApp (EVar "stringLength") (EVar "cRoot")) (EApp (EVar "stringLength") (EVar "r"))))
(DTypeSig false "outerOf" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "outerOf" ((PVar "cPath") (PVar "best") (PVar "r")) (EIf (EApp (EVar "not") (EApp (EApp (EVar "underDir") (EVar "r")) (EVar "cPath"))) (EVar "best") (EMatch (EVar "best") (arm (PCon "Some" (PVar "b")) () (EIf (EBinOp "<=" (EApp (EVar "stringLength") (EVar "b")) (EApp (EVar "stringLength") (EVar "r"))) (EVar "best") (EApp (EVar "Some") (EVar "r")))) (arm (PCon "None") () (EApp (EVar "Some") (EVar "r"))))))
(DTypeSig false "innerPackageOf" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyTuple (TyCon "String") (TyCon "String")) (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String")))))))
(DFunDef false "innerPackageOf" ((PVar "cPath") (PVar "best") (PTuple (PVar "name") (PVar "cRoot"))) (EIf (EApp (EVar "not") (EApp (EApp (EVar "underDir") (EVar "cRoot")) (EVar "cPath"))) (EVar "best") (EMatch (EVar "best") (arm (PCon "Some" (PTuple PWild (PVar "b"))) () (EIf (EBinOp ">=" (EApp (EVar "stringLength") (EVar "b")) (EApp (EVar "stringLength") (EVar "cRoot"))) (EVar "best") (EApp (EVar "Some") (ETuple (EVar "name") (EVar "cRoot"))))) (arm (PCon "None") () (EApp (EVar "Some") (ETuple (EVar "name") (EVar "cRoot")))))))
(DTypeSig false "mintEntry" (TyFun (TyCon "MintScope") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "ModuleId")))))))
(DFunDef false "mintEntry" ((PVar "scope") (PVar "roots") (PVar "entry") (PVar "path")) (EBlock (DoLet false false (PVar "id") (EApp (EApp (EVar "ModuleAt") (EApp (EApp (EApp (EVar "entryHome") (EVar "scope")) (EVar "roots")) (EVar "entry"))) (EApp (EApp (EVar "segmentsBelow") (EVar "roots")) (EVar "entry")))) (DoExpr (EIf (EBinOp "==" (EVar "entry") (EVar "stdinEntry")) (EVar "id") (EApp (EApp (EApp (EVar "spelledOrFile") (EVar "scope")) (EApp (EVar "canonicalizePath") (EVar "path"))) (EVar "id"))))))
(DTypeSig false "entryHome" (TyFun (TyCon "MintScope") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "ModuleHome"))))))
(DFunDef false "entryHome" ((PVar "scope") (PVar "roots0") (PVar "entry")) (ELetGroup ((lgb "go" (clause ((PList)) (EApp (EVar "RootHome") (ELit (LString "")))) (clause ((PCons (PVar "r") (PVar "rs"))) (EIf (EApp (EApp (EVar "entryUnder") (EVar "r")) (EVar "entry")) (EBlock (DoLet false false (PVar "cr") (EApp (EVar "canonicalizePath") (EVar "r"))) (DoExpr (EIf (EBinOp "==" (EApp (EVar "Some") (EVar "cr")) (EFieldAccess (EVar "scope") "stdlibRoot")) (EVar "StdlibHome") (EApp (EVar "RootHome") (EVar "cr"))))) (EApp (EVar "go") (EVar "rs")))))) (EApp (EVar "go") (EVar "roots0"))))
(DTypeSig false "spelledOrFile" (TyFun (TyCon "MintScope") (TyFun (TyCon "String") (TyFun (TyCon "ModuleId") (TyEffect ("IO") None (TyCon "ModuleId"))))))
(DFunDef false "spelledOrFile" ((PVar "scope") (PVar "cPath") (PVar "id")) (EIf (EApp (EApp (EApp (EVar "spellingTaken") (EVar "scope")) (EVar "cPath")) (EVar "id")) (EApp (EVar "ModuleFile") (EVar "cPath")) (EVar "id")))
(DTypeSig false "spellingTaken" (TyFun (TyCon "MintScope") (TyFun (TyCon "String") (TyFun (TyCon "ModuleId") (TyEffect ("IO") None (TyCon "Bool"))))))
(DFunDef false "spellingTaken" (PWild PWild (PCon "ModuleFile" PWild)) (EVar "False"))
(DFunDef false "spellingTaken" ((PVar "scope") (PVar "cPath") (PCon "ModuleAt" (PVar "home") (PVar "segments"))) (EBlock (DoLet false false (PVar "s") (EApp (EVar "moduleKey") (EApp (EApp (EVar "ModuleAt") (EVar "home")) (EVar "segments")))) (DoExpr (EBinOp "||" (EBinOp "||" (EBinOp "||" (EApp (EApp (EVar "any") (ELam ((PVar "seg")) (EApp (EApp (EVar "Str.contains") (ELit (LString "."))) (EVar "seg")))) (EVar "segments")) (EApp (EVar "notPlainName") (EVar "home"))) (EBinOp "&&" (EBinOp "/=" (EVar "home") (EVar "StdlibHome")) (EApp (EApp (EVar "stdlibHas") (EFieldAccess (EVar "scope") "stdlibRoot")) (EVar "s")))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "homeSpellingTaken") (EFieldAccess (EVar "scope") "searchRoots")) (EFieldAccess (EVar "scope") "packages")) (EFieldAccess (EVar "scope") "depNames")) (EVar "cPath")) (EVar "home")) (EVar "segments"))))))
(DTypeSig false "notPlainName" (TyFun (TyCon "ModuleHome") (TyCon "Bool")))
(DFunDef false "notPlainName" ((PCon "DependencyHome" (PVar "name") PWild)) (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "name") (ELit (LString ""))) (EApp (EApp (EVar "Str.contains") (ELit (LString "."))) (EVar "name"))) (EApp (EApp (EVar "Str.contains") (ELit (LString "/"))) (EVar "name"))))
(DFunDef false "notPlainName" (PWild) (EVar "False"))
(DTypeSig false "stdlibHas" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool")))))
(DFunDef false "stdlibHas" ((PCon "None") PWild) (EVar "False"))
(DFunDef false "stdlibHas" ((PCon "Some" (PVar "cStdlib")) (PVar "s")) (EApp (EVar "fileExists") (EApp (EApp (EVar "fileOfModuleId") (EVar "cStdlib")) (EVar "s"))))
(DTypeSig false "homeSpellingTaken" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "ModuleHome") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Bool")))))))))
(DFunDef false "homeSpellingTaken" ((PVar "roots") PWild (PVar "depNames") (PVar "cPath") (PCon "RootHome" (PVar "own")) (PVar "segments")) (EBinOp "||" (EApp (EApp (EVar "namesDependency") (EVar "depNames")) (EVar "segments")) (EApp (EApp (EVar "any") (EApp (EApp (EApp (EVar "otherRootHas") (EVar "own")) (EVar "cPath")) (EApp (EVar "joinDot") (EVar "segments")))) (EVar "roots"))))
(DFunDef false "homeSpellingTaken" (PWild (PVar "packages") PWild (PVar "cPath") (PCon "DependencyHome" (PVar "name") (PVar "own")) (PVar "segments")) (EApp (EApp (EVar "any") (EApp (EApp (EApp (EApp (EVar "otherPackageHas") (EVar "name")) (EVar "own")) (EVar "cPath")) (EApp (EVar "joinDot") (EVar "segments")))) (EVar "packages")))
(DFunDef false "homeSpellingTaken" (PWild PWild PWild PWild (PCon "StdlibHome") PWild) (EVar "False"))
(DTypeSig false "namesDependency" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool"))))
(DFunDef false "namesDependency" ((PVar "depNames") (PCons (PVar "first") (PCons PWild PWild))) (EApp (EApp (EVar "contains") (EVar "first")) (EVar "depNames")))
(DFunDef false "namesDependency" (PWild PWild) (EVar "False"))
(DTypeSig false "otherRootHas" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool")))))))
(DFunDef false "otherRootHas" ((PVar "own") (PVar "cPath") (PVar "s") (PVar "r")) (EBlock (DoLet false false (PVar "p") (EApp (EApp (EVar "fileOfModuleId") (EVar "r")) (EVar "s"))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "/=" (EVar "r") (EVar "own")) (EApp (EVar "not") (EApp (EApp (EVar "underDir") (EVar "own")) (EVar "r")))) (EApp (EVar "fileExists") (EVar "p"))) (EBinOp "/=" (EApp (EVar "canonicalizePath") (EVar "p")) (EVar "cPath"))))))
(DTypeSig false "otherPackageHas" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyTuple (TyCon "String") (TyCon "String")) (TyEffect ("IO") None (TyCon "Bool"))))))))
(DFunDef false "otherPackageHas" ((PVar "name") (PVar "own") (PVar "cPath") (PVar "s") (PTuple (PVar "n") (PVar "r"))) (EBlock (DoLet false false (PVar "p") (EApp (EApp (EVar "fileOfModuleId") (EVar "r")) (EVar "s"))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "n") (EVar "name")) (EBinOp "/=" (EVar "r") (EVar "own"))) (EApp (EVar "fileExists") (EVar "p"))) (EBinOp "/=" (EApp (EVar "canonicalizePath") (EVar "p")) (EVar "cPath"))))))
(DTypeSig true "canonicalPathId" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))))
(DFunDef false "canonicalPathId" ((PVar "deps") (PVar "roots") (PVar "path")) (EBlock (DoLet false false (PVar "scope") (EApp (EApp (EVar "mintScopeOf") (EVar "deps")) (EVar "roots"))) (DoLet false false (PVar "cPath") (EApp (EVar "canonicalizePath") (EVar "path"))) (DoLet false false (PVar "minted") (EMatch (EApp (EApp (EApp (EVar "mintAt") (EVar "scope")) (EVar "cPath")) (EVar "cPath")) (arm (PCon "Some" (PVar "m")) () (EApp (EVar "Some") (EVar "m"))) (arm (PCon "None") () (EApp (EApp (EVar "flatMap") (ELam ((PVar "root")) (EApp (EApp (EApp (EApp (EVar "mintSpelled") (EVar "scope")) (EVar "cPath")) (EVar "root")) (EVar "path")))) (EApp (EApp (EVar "find") (ELam ((PVar "root")) (EApp (EApp (EVar "underDir") (EVar "root")) (EVar "path")))) (EVar "roots")))))) (DoExpr (EApp (EVar "moduleKey") (EApp (EApp (EVar "optionOr") (EApp (EVar "ModuleFile") (EVar "cPath"))) (EApp (EApp (EVar "map") (EVar "fst")) (EVar "minted")))))))
(DTypeSig true "moduleFileOf" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "moduleFileOf" ((PVar "deps") (PVar "roots") (PVar "spelling")) (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EApp (EApp (EVar "findModuleFile") (EVar "deps")) (EVar "roots")) (EVar "spelling"))))
(DTypeSig true "importSpellingOf" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))))
(DFunDef false "importSpellingOf" ((PVar "deps") (PVar "roots") (PVar "path")) (EBlock (DoLet false false (PVar "cPath") (EApp (EVar "canonicalizePath") (EVar "path"))) (DoLet false false (PVar "paths") (EBinOp "++" (EApp (EApp (EVar "flatMap") (EApp (EVar "depSpelling") (EVar "cPath"))) (EVar "deps")) (EApp (EApp (EVar "flatMap") (EApp (EVar "rootSpelling") (EVar "cPath"))) (EVar "roots")))) (DoExpr (EMatch (EVar "paths") (arm (PList) () (EApp (EVar "Err") (ELit (LString "no search root holds it")))) (arm (PCons (PVar "first") PWild) () (EMatch (EApp (EApp (EVar "filter") (EApp (EVar "all") (EVar "isImportSegment"))) (EVar "paths")) (arm (PList) () (EBlock (DoLet false false (PVar "bad") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "find") (ELam ((PVar "seg")) (EApp (EVar "not") (EApp (EVar "isImportSegment") (EVar "seg"))))) (EVar "first")))) (DoExpr (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "no import can write its path below a search root, because `")) (EApp (EVar "$core.display") (EVar "bad"))) (ELit (LString "` is not one identifier"))))))) (arm (PAs "written" (PCons (PVar "shown") PWild)) () (EMatch (EApp (EApp (EVar "find") (EApp (EApp (EApp (EVar "readsFile") (EVar "deps")) (EVar "roots")) (EVar "cPath"))) (EApp (EApp (EVar "map") (EVar "joinDot")) (EVar "written"))) (arm (PCon "Some" (PVar "spelling")) () (EApp (EVar "Ok") (EVar "spelling"))) (arm (PCon "None") () (EApp (EVar "Err") (EApp (EApp (EApp (EVar "readsOther") (EVar "deps")) (EVar "roots")) (EApp (EVar "joinDot") (EVar "shown")))))))))))))
(DTypeSig false "readsOther" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))))
(DFunDef false "readsOther" ((PVar "deps") (PVar "roots") (PVar "spelling")) (EMatch (EApp (EApp (EApp (EVar "moduleFileOf") (EVar "deps")) (EVar "roots")) (EVar "spelling")) (arm (PCon "Some" (PVar "file")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the import `")) (EApp (EVar "$core.display") (EVar "spelling"))) (ELit (LString "` reads `"))) (EApp (EVar "$core.display") (EApp (EVar "canonicalizePath") (EVar "file")))) (ELit (LString "` instead")))) (arm (PCon "None") () (EBinOp "++" (EBinOp "++" (ELit (LString "the import `")) (EApp (EVar "$core.display") (EVar "spelling"))) (ELit (LString "` reads no module"))))))
(DTypeSig false "depSpelling" (TyFun (TyCon "String") (TyFun (TyTuple (TyCon "String") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "depSpelling" ((PVar "cPath") (PTuple (PVar "name") (PVar "root"))) (EBlock (DoLet false false (PVar "cRoot") (EApp (EVar "canonicalizePath") (EVar "root"))) (DoExpr (EIf (EApp (EApp (EVar "underDir") (EVar "cRoot")) (EVar "cPath")) (EListLit (EBinOp "::" (EVar "name") (EApp (EApp (EVar "segmentsUnder") (EVar "cRoot")) (EVar "cPath")))) (EListLit)))))
(DTypeSig false "rootSpelling" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "rootSpelling" ((PVar "cPath") (PVar "root")) (EBlock (DoLet false false (PVar "cRoot") (EApp (EVar "canonicalizePath") (EVar "root"))) (DoExpr (EIf (EApp (EApp (EVar "underDir") (EVar "cRoot")) (EVar "cPath")) (EListLit (EApp (EApp (EVar "segmentsUnder") (EVar "cRoot")) (EVar "cPath"))) (EListLit)))))
(DTypeSig false "isImportSegment" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isImportSegment" ((PVar "seg")) (EMatch (EApp (EVar "parseResult") (EBinOp "++" (EBinOp "++" (ELit (LString "import ")) (EApp (EVar "$core.display") (EVar "seg"))) (ELit (LString " as M")))) (arm (PCon "Ok" (PList (PCon "DUse" PWild (PCon "UseAlias" (PList (PVar "written")) PWild) PWild))) () (EBinOp "==" (EVar "written") (EVar "seg"))) (arm PWild () (EVar "False"))))
(DTypeSig false "readsFile" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool")))))))
(DFunDef false "readsFile" ((PVar "deps") (PVar "roots") (PVar "cPath") (PVar "spelling")) (EBinOp "==" (EApp (EApp (EVar "map") (EVar "canonicalizePath")) (EApp (EApp (EApp (EVar "moduleFileOf") (EVar "deps")) (EVar "roots")) (EVar "spelling"))) (EApp (EVar "Some") (EVar "cPath"))))
(DTypeSig true "siblingSubjectId" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "siblingSubjectId" ((PVar "deps") (PVar "roots") (PVar "path")) (EBlock (DoLet false false (PVar "cPath") (EApp (EVar "canonicalizePath") (EVar "path"))) (DoLet false false (PVar "cDir") (EApp (EVar "parentDir") (EVar "cPath"))) (DoExpr (EApp (EApp (EVar "flatMap") (ELam ((PVar "subject")) (EBlock (DoLet false false (PVar "subjectPath") (EApp (EVar "stringConcat") (EListLit (EVar "cDir") (ELit (LString "/")) (EVar "subject")))) (DoExpr (EIf (EApp (EVar "not") (EApp (EVar "fileExists") (EVar "subjectPath"))) (EVar "None") (EBlock (DoLet false false (PVar "cSubject") (EApp (EVar "canonicalizePath") (EVar "subjectPath"))) (DoExpr (EIf (EBinOp "==" (EApp (EVar "parentDir") (EVar "cSubject")) (EVar "cDir")) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "canonicalPathId") (EVar "deps")) (EVar "roots")) (EVar "cSubject"))) (EVar "None"))))))))) (EApp (EVar "siblingSubjectName") (EApp (EApp (EVar "dropPrefix") (EBinOp "+" (EApp (EVar "stringLength") (EVar "cDir")) (ELit (LInt 1)))) (EVar "cPath")))))))
(DTypeSig false "siblingSubjectName" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "siblingSubjectName" ((PVar "file")) (EBinOp "|>" (EApp (EApp (EVar "Str.stripSuffix") (EVar "testFileSuffix")) (EVar "file")) (EApp (EVar "flatMap") (ELam ((PVar "stem")) (EIf (EBinOp "||" (EApp (EApp (EVar "endsWith") (ELit (LString "_test"))) (EVar "stem")) (EBinOp "==" (EApp (EVar "stringLength") (EVar "stem")) (ELit (LInt 0)))) (EVar "None") (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "stem"))) (ELit (LString ".mdk")))))))))
(DTypeSig false "rewriteUsePath" (TyFun (TyCon "String") (TyFun (TyCon "UsePath") (TyCon "UsePath"))))
(DFunDef false "rewriteUsePath" ((PVar "c") (PCon "UseName" (PVar "ns"))) (EApp (EVar "UseName") (EBinOp "++" (EApp (EVar "splitDot") (EVar "c")) (EListLit (EApp (EApp (EVar "lastOr") (ELit (LString ""))) (EVar "ns"))))))
(DFunDef false "rewriteUsePath" ((PVar "c") (PCon "UseGroup" PWild (PVar "ms"))) (EApp (EApp (EVar "UseGroup") (EApp (EVar "splitDot") (EVar "c"))) (EVar "ms")))
(DFunDef false "rewriteUsePath" ((PVar "c") (PCon "UseWild" PWild)) (EApp (EVar "UseWild") (EApp (EVar "splitDot") (EVar "c"))))
(DFunDef false "rewriteUsePath" ((PVar "c") (PCon "UseAlias" PWild (PVar "a"))) (EApp (EApp (EVar "UseAlias") (EApp (EVar "splitDot") (EVar "c"))) (EVar "a")))
(DData Private "ImportEdge" () ((variant "EdgeTo" (ConNamed (field "id" (TyCon "ModuleId")) (field "file" (TyCon "String")) (field "owningRoot" (TyCon "String")) (field "homeRoot" (TyCon "String")))) (variant "EdgeMissing" (ConPos (TyCon "String")))) ())
(DTypeSig false "importOf" (TyFun (TyCon "MintScope") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Decl") (TyEffect ("IO") None (TyTuple (TyCon "Decl") (TyApp (TyCon "Option") (TyCon "ImportEdge")))))))))
(DFunDef false "importOf" ((PVar "scope") (PVar "deps") (PVar "roots") (PCon "DUse" (PVar "exported") (PVar "path") (PVar "loc"))) (EBlock (DoLet false false (PVar "m") (EApp (EVar "useModId") (EVar "path"))) (DoExpr (EIf (EBinOp "==" (EVar "m") (ELit (LString "core"))) (ETuple (EApp (EApp (EApp (EVar "DUse") (EVar "exported")) (EVar "path")) (EVar "loc")) (EVar "None")) (EMatch (EApp (EApp (EApp (EVar "findModuleFile") (EVar "deps")) (EVar "roots")) (EVar "m")) (arm (PCon "None") () (ETuple (EApp (EApp (EApp (EVar "DUse") (EVar "exported")) (EVar "path")) (EVar "loc")) (EApp (EVar "Some") (EApp (EVar "EdgeMissing") (EVar "m"))))) (arm (PCon "Some" (PTuple (PVar "file") (PVar "owningRoot"))) () (EBlock (DoLet false false (PTuple (PVar "id") (PVar "homeRoot")) (EApp (EApp (EApp (EVar "mintImported") (EVar "scope")) (EVar "file")) (EVar "owningRoot"))) (DoLet false false (PVar "key") (EApp (EVar "moduleKey") (EVar "id"))) (DoLet false false (PVar "use") (EIf (EBinOp "==" (EVar "key") (EVar "m")) (EApp (EApp (EApp (EVar "DUse") (EVar "exported")) (EVar "path")) (EVar "loc")) (EApp (EApp (EApp (EVar "DUse") (EVar "exported")) (EApp (EApp (EVar "rewriteUsePath") (EVar "key")) (EVar "path"))) (EVar "loc")))) (DoExpr (ETuple (EVar "use") (EApp (EVar "Some") (ERecordCreate "EdgeTo" ((fa "id" (EVar "id")) (fa "file" (EVar "file")) (fa "owningRoot" (EVar "owningRoot")) (fa "homeRoot" (EVar "homeRoot"))))))))))))))
(DFunDef false "importOf" (PWild PWild PWild (PVar "d")) (ETuple (EVar "d") (EVar "None")))
(DTypeSig false "resolveImports" (TyFun (TyCon "MintScope") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyEffect ("IO") None (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "ImportEdge")))))))))
(DFunDef false "resolveImports" ((PVar "scope") (PVar "deps") (PVar "roots") (PVar "decls")) (EBlock (DoLet false false (PVar "pairs") (EApp (EApp (EVar "map") (EApp (EApp (EApp (EVar "importOf") (EVar "scope")) (EVar "deps")) (EVar "roots"))) (EVar "decls"))) (DoExpr (ETuple (EApp (EApp (EVar "map") (EVar "fst")) (EVar "pairs")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "p")) (EApp (EVar "toList") (EApp (EVar "snd") (EVar "p"))))) (EVar "pairs"))))))
(DTypeSig false "rewriteDecls" (TyFun (TyCon "MintScope") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "Decl"))))))))
(DFunDef false "rewriteDecls" ((PVar "scope") (PVar "deps") (PVar "roots") (PVar "decls")) (EApp (EVar "fst") (EApp (EApp (EApp (EApp (EVar "resolveImports") (EVar "scope")) (EVar "deps")) (EVar "roots")) (EVar "decls"))))
(DTypeSig false "cycleChain" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "cycleChain" ((PVar "modId") (PVar "stack")) (EBinOp "++" (EApp (EVar "reverseL") (EApp (EApp (EVar "takeTo") (EVar "modId")) (EVar "stack"))) (EListLit (EVar "modId"))))
(DTypeSig false "takeTo" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "takeTo" (PWild (PList)) (EListLit))
(DFunDef false "takeTo" ((PVar "target") (PCons (PVar "x") (PVar "xs"))) (EIf (EBinOp "==" (EVar "x") (EVar "target")) (EListLit (EVar "x")) (EBinOp "::" (EVar "x") (EApp (EApp (EVar "takeTo") (EVar "target")) (EVar "xs")))))
(DTypeSig false "joinArrow" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "joinArrow" ((PList)) (ELit (LString "")))
(DFunDef false "joinArrow" ((PList (PVar "x"))) (EVar "x"))
(DFunDef false "joinArrow" ((PCons (PVar "x") (PVar "xs"))) (EApp (EVar "stringConcat") (EListLit (EVar "x") (ELit (LString " → ")) (EApp (EVar "joinArrow") (EVar "xs")))))
(DTypeSig false "childRoots" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "childRoots" ((PVar "owningRoot") (PList)) (EListLit (EVar "owningRoot")))
(DFunDef false "childRoots" ((PVar "owningRoot") (PCons (PVar "r") (PVar "rs"))) (EIf (EBinOp "==" (EVar "r") (EVar "owningRoot")) (EBinOp "::" (EVar "r") (EVar "rs")) (EBinOp "::" (EVar "owningRoot") (EBinOp "::" (EVar "r") (EVar "rs")))))
(DTypeSig false "childDeps" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))))
(DFunDef false "childDeps" ((PVar "deps") (PVar "owningRoot") (PVar "roots")) (EIf (EApp (EApp (EVar "contains") (EVar "owningRoot")) (EVar "roots")) (EVar "deps") (EBinOp "++" (EVar "deps") (EApp (EVar "readDeps") (EVar "owningRoot")))))
(DTypeSig true "projectTrustedMods" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "projectTrustedMods" ((PVar "entry") (PVar "roots") (PVar "stdlibRoot") (PVar "mods")) (EMatch (EApp (EVar "findProjectRoot") (EApp (EVar "parentDir") (EVar "entry"))) (arm (PCon "Some" (PVar "projectRoot")) () (EBlock (DoLet false false (PVar "deps") (EApp (EVar "readDeps") (EVar "projectRoot"))) (DoLet false false (PVar "trustedRoots") (EIf (EApp (EVar "manifestAllowsInternal") (EVar "projectRoot")) (EApp (EApp (EVar "map") (EVar "canonicalizePath")) (EBinOp "::" (EVar "stdlibRoot") (EVar "roots"))) (EListLit (EApp (EVar "canonicalizePath") (EVar "stdlibRoot"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "trustedModsGo") (EVar "deps")) (EVar "roots")) (EVar "stdlibRoot")) (EVar "trustedRoots")) (EApp (EApp (EVar "map") (EVar "fst")) (EVar "mods")))))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EVar "trustedModsGo") (EListLit)) (EVar "roots")) (EVar "stdlibRoot")) (EListLit (EApp (EVar "canonicalizePath") (EVar "stdlibRoot")))) (EApp (EApp (EVar "map") (EVar "fst")) (EVar "mods"))))))
(DTypeSig true "stdlibOwnedMods" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "stdlibOwnedMods" ((PVar "entry") (PVar "roots") (PVar "stdlibRoot") (PVar "mods")) (EMatch (EApp (EVar "findProjectRoot") (EApp (EVar "parentDir") (EVar "entry"))) (arm (PCon "Some" (PVar "projectRoot")) () (EApp (EApp (EApp (EApp (EApp (EVar "trustedModsGo") (EApp (EVar "readDeps") (EVar "projectRoot"))) (EVar "roots")) (EVar "stdlibRoot")) (EListLit (EApp (EVar "canonicalizePath") (EVar "stdlibRoot")))) (EApp (EApp (EVar "map") (EVar "fst")) (EVar "mods")))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EVar "trustedModsGo") (EListLit)) (EVar "roots")) (EVar "stdlibRoot")) (EListLit (EApp (EVar "canonicalizePath") (EVar "stdlibRoot")))) (EApp (EApp (EVar "map") (EVar "fst")) (EVar "mods"))))))
(DTypeSig true "stdlibOwnership" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyTuple (TyCon "Bool") (TyApp (TyCon "List") (TyCon "String")))))))))
(DFunDef false "stdlibOwnership" ((PVar "entry") (PVar "roots") (PVar "stdlibRoot") (PVar "mods")) (EBlock (DoLet false false (PVar "owned") (EApp (EApp (EApp (EApp (EVar "stdlibOwnedMods") (EVar "entry")) (EVar "roots")) (EVar "stdlibRoot")) (EVar "mods"))) (DoExpr (ETuple (EApp (EApp (EVar "contains") (EApp (EVar "entryModIdOf") (EVar "mods"))) (EVar "owned")) (EVar "owned")))))
(DTypeSig false "entryModIdOf" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyCon "String")))
(DFunDef false "entryModIdOf" ((PList)) (ELit (LString "")))
(DFunDef false "entryModIdOf" ((PList (PTuple (PVar "m") PWild))) (EVar "m"))
(DFunDef false "entryModIdOf" ((PCons PWild (PVar "rest"))) (EApp (EVar "entryModIdOf") (EVar "rest")))
(DTypeSig false "manifestAllowsInternal" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "manifestAllowsInternal" ((PVar "root")) (EBlock (DoLet false false (PVar "tomlPath") (EApp (EVar "stringConcat") (EListLit (EVar "root") (ELit (LString "/medaka.toml"))))) (DoExpr (EIf (EApp (EVar "fileExists") (EVar "tomlPath")) (EMatch (EApp (EVar "readFile") (EVar "tomlPath")) (arm (PCon "Err" PWild) () (EVar "False")) (arm (PCon "Ok" (PVar "src")) () (EApp (EApp (EVar "scanAllowInternal") (EVar "False")) (EApp (EVar "splitNl") (EVar "src"))))) (EVar "False")))))
(DTypeSig false "scanAllowInternal" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool"))))
(DFunDef false "scanAllowInternal" (PWild (PList)) (EVar "False"))
(DFunDef false "scanAllowInternal" ((PVar "inDeps") (PCons (PVar "line") (PVar "rest"))) (EBlock (DoLet false false (PVar "t") (EApp (EVar "Str.trimAscii") (EVar "line"))) (DoLet false false (PVar "header") (EMatch (EApp (EApp (EVar "splitOnChar") (ELit (LString "#"))) (EVar "t")) (arm (PCons (PVar "h") PWild) () (EApp (EVar "Str.trimAscii") (EVar "h"))) (arm (PList) () (EVar "t")))) (DoExpr (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "["))) (EVar "header")) (EApp (EApp (EVar "scanAllowInternal") (EBinOp "==" (EVar "header") (ELit (LString "[dependencies]")))) (EVar "rest")) (EIf (EVar "inDeps") (EApp (EApp (EVar "scanAllowInternal") (EVar "inDeps")) (EVar "rest")) (EIf (EBinOp "==" (EApp (EVar "keyBeforeEq") (EVar "t")) (ELit (LString "allow-internal"))) (EMatch (EApp (EApp (EVar "splitOnChar") (ELit (LString "#"))) (EApp (EVar "rawValAfterEq") (EVar "t"))) (arm (PCons (PVar "value") PWild) () (EBinOp "==" (EApp (EVar "Str.trimAscii") (EVar "value")) (ELit (LString "true")))) (arm (PList) () (EVar "False"))) (EApp (EApp (EVar "scanAllowInternal") (EVar "inDeps")) (EVar "rest"))))))))
(DTypeSig true "manifestSiteRoot" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "manifestSiteRoot" ((PVar "root")) (EBlock (DoLet false false (PVar "tomlPath") (EApp (EVar "stringConcat") (EListLit (EVar "root") (ELit (LString "/medaka.toml"))))) (DoExpr (EIf (EApp (EVar "fileExists") (EVar "tomlPath")) (EMatch (EApp (EVar "readFile") (EVar "tomlPath")) (arm (PCon "Err" PWild) () (EVar "None")) (arm (PCon "Ok" (PVar "src")) () (EApp (EApp (EVar "scanSiteRoot") (EVar "False")) (EApp (EVar "splitNl") (EVar "src"))))) (EVar "None")))))
(DTypeSig false "scanSiteRoot" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "scanSiteRoot" (PWild (PList)) (EVar "None"))
(DFunDef false "scanSiteRoot" ((PVar "inDeps") (PCons (PVar "line") (PVar "rest"))) (EBlock (DoLet false false (PVar "t") (EApp (EVar "Str.trimAscii") (EVar "line"))) (DoLet false false (PVar "header") (EMatch (EApp (EApp (EVar "splitOnChar") (ELit (LString "#"))) (EVar "t")) (arm (PCons (PVar "h") PWild) () (EApp (EVar "Str.trimAscii") (EVar "h"))) (arm (PList) () (EVar "t")))) (DoExpr (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "["))) (EVar "header")) (EApp (EApp (EVar "scanSiteRoot") (EBinOp "==" (EVar "header") (ELit (LString "[dependencies]")))) (EVar "rest")) (EIf (EVar "inDeps") (EApp (EApp (EVar "scanSiteRoot") (EVar "inDeps")) (EVar "rest")) (EIf (EBinOp "==" (EApp (EVar "keyBeforeEq") (EVar "t")) (ELit (LString "site-root"))) (EMatch (EApp (EApp (EVar "splitOnChar") (ELit (LString "#"))) (EApp (EVar "rawValAfterEq") (EVar "t"))) (arm (PCons (PVar "value") PWild) () (EApp (EVar "Some") (EApp (EVar "unquote") (EApp (EVar "Str.trimAscii") (EVar "value"))))) (arm (PList) () (EVar "None"))) (EApp (EApp (EVar "scanSiteRoot") (EVar "inDeps")) (EVar "rest"))))))))
(DTypeSig true "manifestLintInternal" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "manifestLintInternal" ((PVar "root")) (EBlock (DoLet false false (PVar "tomlPath") (EApp (EVar "stringConcat") (EListLit (EVar "root") (ELit (LString "/medaka.toml"))))) (DoExpr (EIf (EApp (EVar "fileExists") (EVar "tomlPath")) (EMatch (EApp (EVar "readFile") (EVar "tomlPath")) (arm (PCon "Err" PWild) () (EVar "False")) (arm (PCon "Ok" (PVar "src")) () (EApp (EApp (EVar "scanLintInternal") (EVar "False")) (EApp (EVar "splitNl") (EVar "src"))))) (EVar "False")))))
(DTypeSig false "scanLintInternal" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool"))))
(DFunDef false "scanLintInternal" (PWild (PList)) (EVar "False"))
(DFunDef false "scanLintInternal" ((PVar "inLint") (PCons (PVar "line") (PVar "rest"))) (EBlock (DoLet false false (PVar "t") (EApp (EVar "Str.trimAscii") (EVar "line"))) (DoLet false false (PVar "header") (EMatch (EApp (EApp (EVar "splitOnChar") (ELit (LString "#"))) (EVar "t")) (arm (PCons (PVar "h") PWild) () (EApp (EVar "Str.trimAscii") (EVar "h"))) (arm (PList) () (EVar "t")))) (DoExpr (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "["))) (EVar "header")) (EApp (EApp (EVar "scanLintInternal") (EBinOp "==" (EVar "header") (ELit (LString "[lint]")))) (EVar "rest")) (EIf (EBinOp "&&" (EVar "inLint") (EBinOp "==" (EApp (EVar "keyBeforeEq") (EVar "t")) (ELit (LString "internal")))) (EApp (EVar "lineValueIsTrue") (EVar "t")) (EApp (EApp (EVar "scanLintInternal") (EVar "inLint")) (EVar "rest")))))))
(DTypeSig false "lineValueIsTrue" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "lineValueIsTrue" ((PVar "t")) (EMatch (EApp (EApp (EVar "splitOnChar") (ELit (LString "#"))) (EApp (EVar "rawValAfterEq") (EVar "t"))) (arm (PCons (PVar "value") PWild) () (EBinOp "==" (EApp (EVar "Str.trimAscii") (EVar "value")) (ELit (LString "true")))) (arm (PList) () (EVar "False"))))
(DTypeSig false "trustedModsGo" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))))))
(DFunDef false "trustedModsGo" ((PVar "deps") (PVar "roots") (PVar "stdlibRoot") (PVar "trustedRoots") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PVar "m") (PVar "ms"))) (EBlock (DoLet false false (PVar "rest") (EApp (EVar "go") (EVar "ms"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "moduleHomeOf") (EVar "deps")) (EVar "roots")) (EVar "m")) (arm (PCon "Some" (PTuple (PVar "path") (PVar "homeRoot"))) () (EIf (EBinOp "||" (EApp (EApp (EVar "contains") (EApp (EVar "canonicalizePath") (EVar "homeRoot"))) (EVar "trustedRoots")) (EApp (EApp (EVar "underDir") (EApp (EVar "canonicalizePath") (EVar "stdlibRoot"))) (EApp (EVar "canonicalizePath") (EVar "path")))) (EBinOp "::" (EVar "m") (EVar "rest")) (EVar "rest"))) (arm (PCon "None") () (EVar "rest")))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "moduleHomeOf" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))))))))
(DFunDef false "moduleHomeOf" ((PVar "deps") (PVar "roots") (PVar "key")) (EMatch (EApp (EVar "loadedHomeOf") (EVar "key")) (arm (PCon "Some" (PVar "home")) () (EApp (EVar "Some") (EVar "home"))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "findModuleFile") (EVar "deps")) (EVar "roots")) (EVar "key")))))
(DTypeSig false "underDir" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "underDir" ((PVar "dir") (PVar "path")) (EApp (EApp (EVar "startsWith") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/")))) (EVar "path")))
(DTypeSig true "loadProgram" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))))))))
(DFunDef false "loadProgram" ((PVar "entry") (PVar "roots")) (EApp (EApp (EVar "mapErr") (EVar "loadErrorMessage")) (EApp (EApp (EVar "loadProgramE") (EVar "entry")) (EVar "roots"))))
(DTypeSig true "loadProgramE" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))))))))
(DFunDef false "loadProgramE" ((PVar "entry") (PVar "roots")) (EApp (EApp (EVar "map") (ELam ((PVar "mods")) (EApp (EApp (EVar "map") (EVar "dropPathTriple")) (EVar "mods")))) (EApp (EApp (EApp (EVar "loadProgramFilesE") (ELam (PWild) (EVar "None"))) (EVar "entry")) (EVar "roots"))))
(DTypeSig true "dropPathTriple" (TyFun (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))) (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))))
(DFunDef false "dropPathTriple" ((PTuple (PVar "mid") PWild (PVar "decls"))) (ETuple (EVar "mid") (EVar "decls")))
(DTypeSig true "modIdToPath" (TyFun (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))) (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "modIdToPath" ((PTuple (PVar "mid") (PVar "path") PWild)) (ETuple (EVar "mid") (EVar "path")))
(DTypeSig false "cycleSite" (TyFun (TyCon "MintScope") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Loc"))))))))))
(DFunDef false "cycleSite" ((PVar "scope") (PVar "deps") (PVar "roots") (PVar "importer") (PVar "key")) (EApp (EVar "snd") (EApp (EApp (EApp (EApp (EApp (EVar "importSite") (EVar "scope")) (EVar "deps")) (EVar "roots")) (EVar "importer")) (EVar "key"))))
(DTypeSig false "importSite" (TyFun (TyCon "MintScope") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Loc")))))))))))
(DFunDef false "importSite" ((PVar "scope") (PVar "deps") (PVar "roots") (PVar "importer") (PVar "key")) (EMatch (EApp (EVar "loadedSourceOf") (EVar "importer")) (arm (PCon "None") () (ETuple (EVar "key") (EVar "None"))) (arm (PCon "Some" (PVar "src")) () (EBlock (DoLet false false (PVar "raw") (EApp (EVar "parseLocated") (EVar "src"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "writtenImport") (EVar "key")) (EVar "raw")) (EApp (EApp (EApp (EApp (EVar "rewriteDecls") (EVar "scope")) (EVar "deps")) (EVar "roots")) (EVar "raw"))) (arm (PCon "Some" (PTuple (PVar "spelling") (PVar "loc"))) () (ETuple (EVar "spelling") (EApp (EVar "Some") (ETuple (EVar "src") (EVar "loc"))))) (arm (PCon "None") () (ETuple (EVar "key") (EVar "None")))))))))
(DTypeSig false "writtenImport" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Loc")))))))
(DFunDef false "writtenImport" ((PVar "mid") (PCons (PCon "DUse" PWild (PVar "raw") (PVar "loc")) (PVar "rs")) (PCons (PCon "DUse" PWild (PVar "canon") PWild) (PVar "cs"))) (EIf (EBinOp "==" (EApp (EVar "useModId") (EVar "canon")) (EVar "mid")) (EApp (EVar "Some") (ETuple (EApp (EVar "useModId") (EVar "raw")) (EVar "loc"))) (EApp (EApp (EApp (EVar "writtenImport") (EVar "mid")) (EVar "rs")) (EVar "cs"))))
(DFunDef false "writtenImport" ((PVar "mid") (PCons (PCon "DAttrib" PWild (PVar "a")) (PVar "rs")) (PCons (PCon "DAttrib" PWild (PVar "b")) (PVar "cs"))) (EApp (EApp (EApp (EVar "writtenImport") (EVar "mid")) (EBinOp "::" (EVar "a") (EVar "rs"))) (EBinOp "::" (EVar "b") (EVar "cs"))))
(DFunDef false "writtenImport" ((PVar "mid") (PCons PWild (PVar "rs")) (PCons PWild (PVar "cs"))) (EApp (EApp (EApp (EVar "writtenImport") (EVar "mid")) (EVar "rs")) (EVar "cs")))
(DFunDef false "writtenImport" (PWild PWild PWild) (EVar "None"))
(DTypeSig false "testImportViolation" (TyFun (TyCon "MintScope") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "ImportEdge") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "LoadError")))))))))
(DFunDef false "testImportViolation" ((PVar "scope") (PVar "deps") (PVar "roots") (PVar "importer") (PRec "EdgeTo" ((rf "id" None) (rf "file" None)) false)) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "importer") (ELit (LString ""))) (EApp (EVar "not") (EApp (EVar "isTestFile") (EVar "file")))) (EApp (EVar "isTestFile") (EVar "importer"))) (EVar "None") (EBlock (DoLet false false (PTuple (PVar "written") (PVar "site")) (EApp (EApp (EApp (EApp (EApp (EVar "importSite") (EVar "scope")) (EVar "deps")) (EVar "roots")) (EVar "importer")) (EApp (EVar "moduleKey") (EVar "id")))) (DoExpr (EApp (EVar "Some") (EApp (EApp (EApp (EVar "LoadTestImport") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "import `")) (EApp (EVar "$core.display") (EVar "written"))) (ELit (LString "` in "))) (EApp (EVar "$core.display") (EVar "importer"))) (ELit (LString ": `"))) (EApp (EVar "$core.display") (EVar "written"))) (ELit (LString "` is a test module; only `*_test.mdk` files may import one. Move the shared code out of the test file.")))) (EVar "importer")) (EVar "site")))))))
(DFunDef false "testImportViolation" (PWild PWild PWild PWild (PCon "EdgeMissing" PWild)) (EVar "None"))
(DTypeSig false "isTestFile" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "isTestFile" ((PVar "path")) (EApp (EApp (EVar "endsWith") (EVar "testFileSuffix")) (EApp (EVar "canonicalizePath") (EVar "path"))))
(DTypeSig false "visitModF" (TyFun (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "ParseError")) (TyApp (TyCon "List") (TyCon "Decl"))))) (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))) (TyFun (TyCon "MintScope") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "ModuleId")) (TyFun (TyApp (TyCon "List") (TyCon "ModuleId")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "String") (TyFun (TyCon "ImportEdge") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyTuple (TyApp (TyCon "List") (TyCon "ModuleId")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))))))))))))))))
(DFunDef false "visitModF" ((PVar "parseFn") (PVar "read") (PVar "scope") (PVar "deps") (PVar "roots") (PVar "stack") (PVar "visited") (PVar "acc") (PVar "importer") (PVar "edge")) (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "testImportViolation") (EVar "scope")) (EVar "deps")) (EVar "roots")) (EVar "importer")) (EVar "edge")) (arm (PCon "Some" (PVar "e")) () (EApp (EVar "Err") (EVar "e"))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "visitModChecked") (EVar "parseFn")) (EVar "read")) (EVar "scope")) (EVar "deps")) (EVar "roots")) (EVar "stack")) (EVar "visited")) (EVar "acc")) (EVar "importer")) (EVar "edge")))))
(DTypeSig false "visitModChecked" (TyFun (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "ParseError")) (TyApp (TyCon "List") (TyCon "Decl"))))) (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))) (TyFun (TyCon "MintScope") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "ModuleId")) (TyFun (TyApp (TyCon "List") (TyCon "ModuleId")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "String") (TyFun (TyCon "ImportEdge") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyTuple (TyApp (TyCon "List") (TyCon "ModuleId")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))))))))))))))))
(DFunDef false "visitModChecked" (PWild PWild (PVar "scope") (PVar "deps") (PVar "roots") PWild PWild PWild (PVar "importer") (PCon "EdgeMissing" (PVar "m"))) (EMatch (EApp (EApp (EApp (EVar "notImportableFile") (EVar "importer")) (EVar "roots")) (EVar "m")) (arm (PCon "None") () (EApp (EVar "Err") (EApp (EVar "LoadMsg") (EBinOp "++" (EBinOp "++" (ELit (LString "unknown module: ")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "")))))) (arm (PCon "Some" (PVar "file")) () (EApp (EVar "Err") (EApp (EApp (EApp (EVar "LoadNotImportable") (EApp (EApp (EVar "notImportableMessage") (EVar "m")) (EVar "file"))) (EVar "importer")) (EApp (EVar "snd") (EApp (EApp (EApp (EApp (EApp (EVar "importSite") (EVar "scope")) (EVar "deps")) (EVar "roots")) (EVar "importer")) (EVar "m"))))))))
(DFunDef false "visitModChecked" ((PVar "parseFn") (PVar "read") (PVar "scope") (PVar "deps") (PVar "roots") (PVar "stack") (PVar "visited") (PVar "acc") (PVar "importer") (PRec "EdgeTo" ((rf "id" None) (rf "file" None) (rf "owningRoot" None) (rf "homeRoot" None)) false)) (EBlock (DoLet false false (PVar "key") (EApp (EVar "moduleKey") (EVar "id"))) (DoExpr (EIf (EApp (EApp (EVar "elem") (EVar "id")) (EVar "visited")) (EApp (EVar "Ok") (ETuple (EVar "visited") (EVar "acc"))) (EIf (EApp (EApp (EVar "elem") (EVar "id")) (EVar "stack")) (EApp (EVar "Err") (EApp (EApp (EApp (EVar "LoadCycle") (EBinOp "++" (EBinOp "++" (ELit (LString "cyclic dependency: ")) (EApp (EVar "$core.display") (EApp (EVar "joinArrow") (EApp (EApp (EVar "cycleChain") (EVar "key")) (EApp (EApp (EVar "map") (EVar "moduleKey")) (EVar "stack")))))) (ELit (LString "")))) (EVar "importer")) (EApp (EApp (EApp (EApp (EApp (EVar "cycleSite") (EVar "scope")) (EVar "deps")) (EVar "roots")) (EVar "importer")) (EVar "key")))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "readModuleAt") (EVar "parseFn")) (EVar "read")) (EVar "file"))) (ELam ((PVar "prog")) (ELet false PWild (EApp (EApp (EApp (EVar "noteLoadedHome") (EVar "key")) (EVar "file")) (EVar "homeRoot")) (ELet false (PVar "croots") (EApp (EApp (EVar "childRoots") (EVar "owningRoot")) (EVar "roots")) (ELet false (PVar "cdeps") (EApp (EApp (EApp (EVar "childDeps") (EVar "deps")) (EVar "owningRoot")) (EVar "roots")) (ELet false (PTuple (PVar "prog2") (PVar "edges")) (EApp (EApp (EApp (EApp (EVar "resolveImports") (EVar "scope")) (EVar "cdeps")) (EVar "croots")) (EVar "prog")) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "visited2") (PVar "acc2"))) (ETuple (EBinOp "::" (EVar "id") (EVar "visited2")) (EBinOp "++" (EVar "acc2") (EListLit (ETuple (EVar "key") (EVar "file") (EVar "prog2"))))))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "visitModsF") (EVar "parseFn")) (EVar "read")) (EVar "scope")) (EVar "cdeps")) (EVar "croots")) (EBinOp "::" (EVar "id") (EVar "stack"))) (EVar "visited")) (EVar "acc")) (EVar "file")) (EVar "edges"))))))))))))))
(DTypeSig false "notImportableFile" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "notImportableFile" ((PLit (LString "")) PWild PWild) (EVar "None"))
(DFunDef false "notImportableFile" (PWild (PVar "roots") (PVar "m")) (ELetGroup ((lgb "start" (clause ((PList)) (EVar "None")) (clause ((PCons (PVar "first") (PVar "rest"))) (EApp (EApp (EVar "go") (EVar "first")) (EVar "rest")))) (lgb "go" (clause ((PVar "path") (PList)) (EIf (EBinOp "&&" (EApp (EApp (EVar "Str.contains") (ELit (LString "."))) (EVar "path")) (EApp (EVar "inSomeRoot") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ".mdk"))))) (EApp (EVar "Some") (EVar "path")) (EVar "None"))) (clause ((PVar "path") (PCons (PVar "seg") (PVar "segs"))) (EBlock (DoLet false false (PVar "viaDir") (EIf (EApp (EVar "inSomeRoot") (EVar "path")) (EApp (EApp (EVar "go") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "seg"))) (ELit (LString "")))) (EVar "segs")) (EVar "None"))) (DoExpr (EMatch (EVar "viaDir") (arm (PCon "Some" (PVar "rel")) () (EApp (EVar "Some") (EVar "rel"))) (arm (PCon "None") () (EApp (EApp (EVar "go") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EVar "seg"))) (ELit (LString "")))) (EVar "segs")))))))) (lgb "inSomeRoot" (clause ((PVar "rel")) (EApp (EApp (EVar "any") (ELam ((PVar "r")) (EApp (EVar "fileExists") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "rel"))) (ELit (LString "")))))) (EVar "roots"))))) (EApp (EApp (EVar "map") (ELam ((PVar "rel")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "rel"))) (ELit (LString ".mdk"))))) (EApp (EVar "start") (EApp (EVar "splitDot") (EVar "m"))))))
(DTypeSig false "notImportableMessage" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "notImportableMessage" ((PVar "m") (PVar "file")) (EBlock (DoLet false false (PVar "name") (EApp (EApp (EVar "find") (EApp (EVar "Str.contains") (ELit (LString ".")))) (EApp (EApp (EVar "splitOnChar") (ELit (LString "/"))) (EApp (EVar "stripMdk") (EVar "file"))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "unknown module `")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "`: `"))) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString "` cannot be imported because `"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "optionOr") (EVar "m")) (EVar "name")))) (ELit (LString "` is not an identifier; move it to `"))) (EApp (EVar "$core.display") (EApp (EVar "joinSlash") (EApp (EVar "splitDot") (EVar "m"))))) (ELit (LString ".mdk`"))))))
(DTypeSig false "visitModsF" (TyFun (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "ParseError")) (TyApp (TyCon "List") (TyCon "Decl"))))) (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))) (TyFun (TyCon "MintScope") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "ModuleId")) (TyFun (TyApp (TyCon "List") (TyCon "ModuleId")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "ImportEdge")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyTuple (TyApp (TyCon "List") (TyCon "ModuleId")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))))))))))))))))
(DFunDef false "visitModsF" ((PVar "parseFn") (PVar "read") (PVar "scope") (PVar "deps") (PVar "roots") (PVar "stack") (PVar "seen0") (PVar "a0") (PVar "importer") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PVar "visited") (PVar "acc") (PList)) (EApp (EVar "Ok") (ETuple (EVar "visited") (EVar "acc")))) (clause ((PVar "visited") (PVar "acc") (PCons (PVar "e") (PVar "es"))) (EMatch (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "visitModF") (EVar "parseFn")) (EVar "read")) (EVar "scope")) (EVar "deps")) (EVar "roots")) (EVar "stack")) (EVar "visited")) (EVar "acc")) (EVar "importer")) (EVar "e")) (arm (PCon "Err" (PVar "err")) () (EApp (EVar "Err") (EVar "err"))) (arm (PCon "Ok" (PTuple (PVar "v2") (PVar "a2"))) () (EApp (EApp (EApp (EVar "go") (EVar "v2")) (EVar "a2")) (EVar "es"))))))) (EApp (EApp (EApp (EVar "go") (EVar "seen0")) (EVar "a0")) (EVar "xs0"))))
(DTypeSig false "walkFromEntry" (TyFun (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "ParseError")) (TyApp (TyCon "List") (TyCon "Decl"))))) (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyTuple (TyApp (TyCon "List") (TyCon "ModuleId")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))))))))))
(DFunDef false "walkFromEntry" ((PVar "parseFn") (PVar "read") (PVar "entry") (PVar "roots")) (EBlock (DoLet false false (PVar "deps") (EApp (EVar "readDeps") (EApp (EVar "findProjectRootOrSelf") (EApp (EVar "parentDir") (EVar "entry"))))) (DoLet false false (PVar "scope") (EApp (EApp (EVar "mintScopeOf") (EVar "deps")) (EVar "roots"))) (DoLet false false (PVar "spelled") (EApp (EApp (EVar "moduleIdOfPath") (EVar "roots")) (EVar "entry"))) (DoLet false false (PVar "found") (EMatch (EApp (EApp (EVar "entryUnderRoots") (EVar "roots")) (EVar "entry")) (arm (PCon "Some" (PVar "hit")) () (EApp (EVar "Some") (EVar "hit"))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "findModuleFile") (EVar "deps")) (EVar "roots")) (EVar "spelled"))))) (DoLet false false (PVar "edge") (EMatch (EVar "found") (arm (PCon "Some" (PTuple (PVar "path") (PVar "root"))) () (ERecordCreate "EdgeTo" ((fa "id" (EApp (EApp (EApp (EApp (EVar "mintEntry") (EVar "scope")) (EVar "roots")) (EVar "entry")) (EVar "path"))) (fa "file" (EVar "path")) (fa "owningRoot" (EVar "root")) (fa "homeRoot" (EVar "root"))))) (arm (PCon "None") () (EApp (EVar "EdgeMissing") (EVar "spelled"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "visitModF") (EVar "parseFn")) (EVar "read")) (EVar "scope")) (EVar "deps")) (EVar "roots")) (EListLit)) (EListLit)) (EListLit)) (ELit (LString ""))) (EVar "edge")))))
(DTypeSig false "finishLoad" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyTuple (TyApp (TyCon "List") (TyCon "ModuleId")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))))) (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))))))
(DFunDef false "finishLoad" ((PCon "Ok" (PTuple PWild (PVar "acc")))) (EBlock (DoLet false false PWild (EApp (EVar "settleLoad") (EVar "acc"))) (DoExpr (EApp (EVar "Ok") (EVar "acc")))))
(DFunDef false "finishLoad" ((PCon "Err" (PVar "e"))) (EApp (EVar "Err") (EVar "e")))
(DTypeSig true "loadProgramFilesE" (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))))))))
(DFunDef false "loadProgramFilesE" ((PVar "read") (PVar "entry") (PVar "roots")) (EBlock (DoExpr (EApp (EVar "stageBump") (ELit (LString "load.plain")))) (DoExpr (EApp (EVar "finishLoad") (EApp (EApp (EApp (EApp (EVar "walkFromEntry") (ELam (PWild (PVar "src")) (EApp (EVar "parseResult") (EVar "src")))) (EVar "read")) (EVar "entry")) (EVar "roots"))))))
(DTypeSig true "loadProgramFilesLocatedE" (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))))))))
(DFunDef false "loadProgramFilesLocatedE" ((PVar "read") (PVar "entry") (PVar "roots")) (EBlock (DoExpr (EApp (EVar "stageBump") (ELit (LString "load.located")))) (DoExpr (EApp (EVar "finishLoad") (EApp (EApp (EApp (EApp (EVar "walkFromEntry") (ELam (PWild (PVar "src")) (EApp (EVar "parseLocatedResult") (EVar "src")))) (EVar "read")) (EVar "entry")) (EVar "roots"))))))
(DTypeSig true "parseCachedLocated" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "ParseError")) (TyApp (TyCon "List") (TyCon "Decl"))))))
(DFunDef false "parseCachedLocated" ((PVar "cacheRef") (PVar "src")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "src")) (EUnOp "!" (EVar "cacheRef"))) (arm (PCon "Some" (PVar "decls")) () (EApp (EVar "Ok") (EVar "decls"))) (arm (PCon "None") () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "parseLocatedResult") (EVar "src"))) (ELam ((PVar "decls")) (ELet false PWild (EApp (EApp (EVar "setRef") (EVar "cacheRef")) (EApp (EApp (EApp (EVar "omInsert") (EVar "src")) (EVar "decls")) (EUnOp "!" (EVar "cacheRef")))) (EApp (EVar "Ok") (EVar "decls"))))))))
(DTypeSig true "retainParsed" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Unit"))))
(DFunDef false "retainParsed" ((PVar "cacheRef") (PVar "srcs")) (EBlock (DoLet false false (PVar "old") (EUnOp "!" (EVar "cacheRef"))) (DoExpr (EApp (EApp (EVar "setRef") (EVar "cacheRef")) (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EVar "retainedEntries") (EVar "old")) (EVar "srcs"))) (EVar "omEmpty"))))))
(DTypeSig false "retainedEntries" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Decl"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))))))
(DFunDef false "retainedEntries" (PWild (PList)) (EListLit))
(DFunDef false "retainedEntries" ((PVar "old") (PCons (PVar "src") (PVar "rest"))) (EMatch (EApp (EApp (EVar "omLookup") (EVar "src")) (EVar "old")) (arm (PCon "Some" (PVar "decls")) () (EBinOp "::" (ETuple (EVar "src") (EVar "decls")) (EApp (EApp (EVar "retainedEntries") (EVar "old")) (EVar "rest")))) (arm (PCon "None") () (EApp (EApp (EVar "retainedEntries") (EVar "old")) (EVar "rest")))))
(DTypeSig false "finishCachedLoad" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyTuple (TyApp (TyCon "List") (TyCon "ModuleId")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))))) (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))))))
(DFunDef false "finishCachedLoad" ((PVar "parseCacheRef") (PCon "Ok" (PTuple PWild (PVar "acc")))) (EBlock (DoExpr (EApp (EApp (EVar "retainParsed") (EVar "parseCacheRef")) (EApp (EVar "settleLoad") (EVar "acc")))) (DoExpr (EApp (EVar "Ok") (EVar "acc")))))
(DFunDef false "finishCachedLoad" (PWild (PCon "Err" (PVar "e"))) (EApp (EVar "Err") (EVar "e")))
(DTypeSig true "loadProgramFilesLocatedCached" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))))))))))
(DFunDef false "loadProgramFilesLocatedCached" ((PVar "parseCacheRef") (PVar "read") (PVar "entry") (PVar "roots")) (EApp (EApp (EVar "mapErr") (EVar "loadErrorMessage")) (EApp (EApp (EApp (EApp (EVar "loadProgramFilesLocatedCachedE") (EVar "parseCacheRef")) (EVar "read")) (EVar "entry")) (EVar "roots"))))
(DTypeSig true "loadProgramFilesLocatedCachedE" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))))))))))
(DFunDef false "loadProgramFilesLocatedCachedE" ((PVar "parseCacheRef") (PVar "read") (PVar "entry") (PVar "roots")) (EBlock (DoExpr (EApp (EVar "stageBump") (ELit (LString "load.cached")))) (DoExpr (EApp (EApp (EVar "finishCachedLoad") (EVar "parseCacheRef")) (EApp (EApp (EApp (EApp (EVar "walkFromEntry") (ELam (PWild (PVar "src")) (EApp (EApp (EVar "parseCachedLocated") (EVar "parseCacheRef")) (EVar "src")))) (EVar "read")) (EVar "entry")) (EVar "roots"))))))
(DTypeSig true "loadProgramFilesLocatedCachedSourcesE" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyTuple (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))) (TyApp (TyCon "OrdMap") (TyCon "String")))))))))
(DFunDef false "loadProgramFilesLocatedCachedSourcesE" ((PVar "parseCacheRef") (PVar "read") (PVar "entry") (PVar "roots")) (EBlock (DoLet false false (PVar "sources") (EApp (EVar "Ref") (EVar "omEmpty"))) (DoLet false false (PVar "parse") (ELam ((PVar "path") (PVar "src")) (EBlock (DoExpr (EApp (EApp (EVar "setRef") (EVar "sources")) (EApp (EApp (EApp (EVar "omInsert") (EVar "path")) (EVar "src")) (EUnOp "!" (EVar "sources"))))) (DoExpr (EApp (EApp (EVar "parseCachedLocated") (EVar "parseCacheRef")) (EVar "src")))))) (DoExpr (EApp (EVar "stageBump") (ELit (LString "load.cached")))) (DoLet false false (PVar "result") (EApp (EApp (EVar "finishCachedLoad") (EVar "parseCacheRef")) (EApp (EApp (EApp (EApp (EVar "walkFromEntry") (EVar "parse")) (EVar "read")) (EVar "entry")) (EVar "roots")))) (DoExpr (ETuple (EVar "result") (EUnOp "!" (EVar "sources"))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "stage_count") ((mem "stageBump" false))))
(DUse false (UseGroup ("support" "path") ((mem "dirOf" false) (mem "stripMdk" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omInsert" false) (mem "omLookup" false) (mem "omFromPairs" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "UsePath" true) (mem "Loc" false) (mem "ModuleHome" true) (mem "ModuleId" true) (mem "moduleKey" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "ParseError" false) (mem "parseResult" false) (mem "parseLocated" false) (mem "parseLocatedResult" false) (mem "parseErrorLine" false) (mem "parseErrorCol" false) (mem "parseErrorMessage" false))))
(DUse false (UseGroup ("frontend" "visibility") ((mem "useModId" false))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseAlias ("string") "Str"))
(DUse false (UseGroup ("support" "util") ((mem "contains" false) (mem "reverseL" false) (mem "startsWith" false) (mem "endsWith" false) (mem "joinDot" false) (mem "joinWith" false) (mem "lookupAssoc" false) (mem "splitNl" false) (mem "sortUniqS" false) (mem "testFileSuffix" false))))
(DTypeSig false "lastOr" (TyFun (TyVar "a") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyVar "a"))))
(DFunDef false "lastOr" ((PVar "d") (PList)) (EVar "d"))
(DFunDef false "lastOr" (PWild (PList (PVar "x"))) (EVar "x"))
(DFunDef false "lastOr" ((PVar "d") (PCons PWild (PVar "xs"))) (EApp (EApp (EVar "lastOr") (EVar "d")) (EVar "xs")))
(DTypeSig false "splitOnChar" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "splitOnChar" ((PVar "sep") (PVar "s")) (EApp (EApp (EVar "Str.split") (EVar "sep")) (EVar "s")))
(DTypeSig false "joinSlash" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "joinSlash" ((PList)) (ELit (LString "")))
(DFunDef false "joinSlash" ((PList (PVar "x"))) (EVar "x"))
(DFunDef false "joinSlash" ((PCons (PVar "x") (PVar "xs"))) (EApp (EVar "stringConcat") (EListLit (EVar "x") (ELit (LString "/")) (EApp (EVar "joinSlash") (EVar "xs")))))
(DTypeSig false "slashToDot" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "slashToDot" ((PVar "s")) (EApp (EVar "joinDot") (EApp (EApp (EVar "splitOnChar") (ELit (LString "/"))) (EVar "s"))))
(DTypeSig false "dropPrefix" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "dropPrefix" ((PVar "k") (PVar "s")) (EApp (EApp (EApp (EVar "stringSlice") (EVar "k")) (EApp (EVar "stringLength") (EVar "s"))) (EVar "s")))
(DTypeSig false "fileOfModuleId" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "fileOfModuleId" ((PVar "root") (PVar "modId")) (EApp (EVar "stringConcat") (EListLit (EVar "root") (ELit (LString "/")) (EApp (EVar "joinSlash") (EApp (EApp (EVar "splitOnChar") (ELit (LString "."))) (EVar "modId"))) (ELit (LString ".mdk")))))
(DTypeSig false "relUnderRoots" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "relUnderRoots" ((PList) (PVar "path")) (EVar "path"))
(DFunDef false "relUnderRoots" ((PCons (PVar "r") (PVar "rs")) (PVar "path")) (EBlock (DoLet false false (PVar "pre") (EApp (EVar "stringConcat") (EListLit (EVar "r") (ELit (LString "/"))))) (DoExpr (EIf (EApp (EApp (EVar "startsWith") (EVar "pre")) (EVar "path")) (EApp (EApp (EVar "dropPrefix") (EApp (EVar "stringLength") (EVar "pre"))) (EVar "path")) (EApp (EApp (EVar "relUnderRoots") (EVar "rs")) (EVar "path"))))))
(DTypeSig false "moduleIdOfPath" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "moduleIdOfPath" ((PVar "roots") (PVar "path")) (EBlock (DoLet false false (PVar "rel") (EApp (EApp (EVar "relUnderRoots") (EVar "roots")) (EVar "path"))) (DoExpr (EApp (EVar "slashToDot") (EApp (EApp (EVar "optionOr") (EVar "rel")) (EApp (EApp (EVar "Str.stripSuffix") (ELit (LString ".mdk"))) (EVar "rel")))))))
(DTypeSig true "readSourceE" (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "Option") (TyCon "String"))) (TyCon "String")))))
(DFunDef false "readSourceE" ((PVar "path")) (EBlock (DoExpr (EApp (EVar "stageBump") (ELit (LString "read.source")))) (DoExpr (EMatch (EApp (EVar "readFile") (EVar "path")) (arm (PCon "Ok" (PVar "src")) () (EApp (EVar "Ok") (EVar "src"))) (arm (PCon "Err" (PVar "e")) () (EIf (EApp (EApp (EVar "endsWith") (EVar "readFileNotUtf8Suffix")) (EVar "e")) (EApp (EVar "Err") (EVar "None")) (EApp (EVar "Err") (EApp (EVar "Some") (EVar "e")))))))))
(DTypeSig false "readFileNotUtf8Suffix" (TyCon "String"))
(DFunDef false "readFileNotUtf8Suffix" () (ELit (LString ": not valid UTF-8 (use readFileBytes for raw bytes)")))
(DTypeSig true "sourceNotUtf8Message" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "sourceNotUtf8Message" ((PVar "path")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ": not valid UTF-8; re-save the file as UTF-8"))))
(DTypeSig true "readSource" (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "readSource" ((PVar "path")) (EMatch (EApp (EVar "readSourceE") (EVar "path")) (arm (PCon "Ok" (PVar "src")) () (EApp (EVar "Ok") (EVar "src"))) (arm (PCon "Err" (PCon "None")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "Error: ")) (EApp (EVar "$core.display") (EApp (EVar "sourceNotUtf8Message") (EVar "path")))) (ELit (LString ""))))) (arm (PCon "Err" (PCon "Some" (PVar "e"))) () (EApp (EVar "Err") (EVar "e")))))
(DTypeSig true "readVerbTarget" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("FileRead") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))
(DFunDef false "readVerbTarget" ((PVar "verb") (PVar "path")) (EMatch (EApp (EVar "readSourceE") (EVar "path")) (arm (PCon "Ok" (PVar "src")) () (EApp (EVar "Ok") (EVar "src"))) (arm (PCon "Err" (PCon "None")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "Error: ")) (EApp (EVar "$core.display") (EApp (EVar "sourceNotUtf8Message") (EVar "path")))) (ELit (LString ""))))) (arm (PCon "Err" (PCon "Some" (PVar "e"))) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka ")) (EApp (EVar "$core.display") (EVar "verb"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString "")))))))
(DTypeSig true "findProjectRoot" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "findProjectRoot" ((PVar "startDir")) (EApp (EVar "findRootGo") (EVar "startDir")))
(DTypeSig true "findProjectRootOrSelf" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "findProjectRootOrSelf" ((PVar "startDir")) (EApp (EApp (EVar "optionOr") (EVar "startDir")) (EApp (EVar "findProjectRoot") (EVar "startDir"))))
(DTypeSig true "entrySearchRoots" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "entrySearchRoots" ((PVar "entryDir")) (EBlock (DoLet false false (PVar "projRoot") (EApp (EVar "findProjectRootOrSelf") (EVar "entryDir"))) (DoExpr (EIf (EBinOp "==" (EVar "projRoot") (EVar "entryDir")) (EListLit (EVar "projRoot")) (EListLit (EVar "entryDir") (EVar "projRoot"))))))
(DTypeSig true "targetSearchRoots" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "targetSearchRoots" ((PVar "stdlibDir") (PVar "target")) (EBinOp "++" (EApp (EVar "entrySearchRoots") (EApp (EVar "dirOf") (EVar "target"))) (EListLit (EVar "stdlibDir"))))
(DTypeSig false "findRootGo" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "findRootGo" ((PVar "cur")) (EIf (EApp (EVar "fileExists") (EApp (EVar "stringConcat") (EListLit (EVar "cur") (ELit (LString "/medaka.toml"))))) (EApp (EVar "Some") (EVar "cur")) (EBlock (DoLet false false (PVar "p") (EApp (EVar "parentDir") (EVar "cur"))) (DoExpr (EIf (EBinOp "||" (EBinOp "==" (EVar "p") (EVar "cur")) (EBinOp "==" (EApp (EVar "stringLength") (EVar "p")) (ELit (LInt 0)))) (EVar "None") (EApp (EVar "findRootGo") (EVar "p")))))))
(DTypeSig false "parentDir" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "parentDir" () (EVar "dirOf"))
(DTypeSig false "unquote" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "unquote" ((PVar "s")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "stringLength") (EVar "s"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp ">=" (EVar "n") (ELit (LInt 2))) (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (ELit (LInt 1))) (EVar "s")) (ELit (LString "\"")))) (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "n")) (EVar "s")) (ELit (LString "\"")))) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 1))) (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "s")) (EVar "s")))))
(DTypeSig false "keyBeforeEq" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "keyBeforeEq" ((PVar "line")) (EMatch (EApp (EApp (EVar "stringIndexOf") (ELit (LString "="))) (EVar "line")) (arm (PCon "Some" (PVar "i")) () (EApp (EVar "Str.trimAscii") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EVar "i")) (EVar "line")))) (arm (PCon "None") () (ELit (LString "")))))
(DTypeSig false "valAfterEq" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "valAfterEq" ((PVar "line")) (EApp (EVar "unquote") (EApp (EVar "rawValAfterEq") (EVar "line"))))
(DTypeSig false "rawValAfterEq" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "rawValAfterEq" ((PVar "line")) (EMatch (EApp (EApp (EVar "stringIndexOf") (ELit (LString "="))) (EVar "line")) (arm (PCon "Some" (PVar "i")) () (EApp (EVar "Str.trimAscii") (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EVar "stringLength") (EVar "line"))) (EVar "line")))) (arm (PCon "None") () (ELit (LString "")))))
(DTypeSig false "collectDeps" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "collectDeps" ((PVar "_root") (PList)) (EListLit))
(DFunDef false "collectDeps" ((PVar "root") (PCons (PVar "line") (PVar "rest"))) (EBlock (DoLet false false (PVar "t") (EApp (EVar "Str.trimAscii") (EVar "line"))) (DoExpr (EIf (EBinOp "==" (EVar "t") (ELit (LString "[dependencies]"))) (EApp (EApp (EVar "collectDepsIn") (EVar "root")) (EVar "rest")) (EApp (EApp (EVar "collectDeps") (EVar "root")) (EVar "rest"))))))
(DTypeSig false "collectDepsIn" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "collectDepsIn" ((PVar "_root") (PList)) (EListLit))
(DFunDef false "collectDepsIn" ((PVar "root") (PCons (PVar "line") (PVar "rest"))) (EBlock (DoLet false false (PVar "t") (EApp (EVar "Str.trimAscii") (EVar "line"))) (DoExpr (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "["))) (EVar "t")) (EApp (EApp (EVar "collectDeps") (EVar "root")) (EBinOp "::" (EVar "line") (EVar "rest"))) (EBlock (DoLet false false (PVar "k") (EApp (EVar "keyBeforeEq") (EVar "t"))) (DoExpr (EIf (EBinOp "==" (EVar "k") (ELit (LString ""))) (EApp (EApp (EVar "collectDepsIn") (EVar "root")) (EVar "rest")) (EBinOp "::" (ETuple (EVar "k") (EApp (EApp (EVar "joinPathL") (EVar "root")) (EApp (EVar "valAfterEq") (EVar "t")))) (EApp (EApp (EVar "collectDepsIn") (EVar "root")) (EVar "rest"))))))))))
(DTypeSig false "joinPathL" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "joinPathL" ((PVar "root") (PVar "p")) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "p")) (EVar "p") (EIf (EBinOp "==" (EVar "root") (ELit (LString ""))) (EVar "p") (EApp (EVar "stringConcat") (EListLit (EVar "root") (ELit (LString "/")) (EVar "p"))))))
(DTypeSig true "readDeps" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "readDeps" ((PVar "root")) (EBlock (DoLet false false (PVar "tomlPath") (EApp (EVar "stringConcat") (EListLit (EVar "root") (ELit (LString "/medaka.toml"))))) (DoExpr (EIf (EApp (EVar "fileExists") (EVar "tomlPath")) (EMatch (EApp (EVar "readFile") (EVar "tomlPath")) (arm (PCon "Err" PWild) () (EListLit)) (arm (PCon "Ok" (PVar "src")) () (EApp (EApp (EVar "collectDeps") (EVar "root")) (EApp (EVar "splitNl") (EVar "src"))))) (EListLit)))))
(DTypeSig false "collectLibs" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "collectLibs" ((PVar "_root") (PList)) (EListLit))
(DFunDef false "collectLibs" ((PVar "root") (PCons (PVar "line") (PVar "rest"))) (EBlock (DoLet false false (PVar "t") (EApp (EVar "Str.trimAscii") (EVar "line"))) (DoExpr (EIf (EBinOp "==" (EVar "t") (ELit (LString "[foreign-libraries]"))) (EApp (EApp (EVar "collectLibsIn") (EVar "root")) (EVar "rest")) (EApp (EApp (EVar "collectLibs") (EVar "root")) (EVar "rest"))))))
(DTypeSig false "collectLibsIn" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "collectLibsIn" ((PVar "_root") (PList)) (EListLit))
(DFunDef false "collectLibsIn" ((PVar "root") (PCons (PVar "line") (PVar "rest"))) (EBlock (DoLet false false (PVar "t") (EApp (EVar "Str.trimAscii") (EVar "line"))) (DoExpr (EIf (EBinOp "||" (EBinOp "==" (EVar "t") (ELit (LString ""))) (EApp (EApp (EVar "startsWith") (ELit (LString "#"))) (EVar "t"))) (EApp (EApp (EVar "collectLibsIn") (EVar "root")) (EVar "rest")) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "["))) (EVar "t")) (EApp (EApp (EVar "collectLibs") (EVar "root")) (EBinOp "::" (EVar "line") (EVar "rest"))) (EBlock (DoLet false false (PVar "k") (EApp (EVar "keyBeforeEq") (EVar "t"))) (DoExpr (EIf (EBinOp "==" (EVar "k") (ELit (LString ""))) (EApp (EApp (EVar "collectLibsIn") (EVar "root")) (EVar "rest")) (EBlock (DoLet false false (PVar "v") (EApp (EVar "valAfterEq") (EVar "t"))) (DoLet false false (PVar "dir") (EIf (EBinOp "==" (EVar "v") (ELit (LString ""))) (ELit (LString "")) (EApp (EApp (EVar "joinPathL") (EVar "root")) (EVar "v")))) (DoExpr (EBinOp "::" (ETuple (EVar "k") (EVar "dir")) (EApp (EApp (EVar "collectLibsIn") (EVar "root")) (EVar "rest")))))))))))))
(DTypeSig true "readForeignLibs" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "readForeignLibs" ((PVar "root")) (EBlock (DoLet false false (PVar "tomlPath") (EApp (EVar "stringConcat") (EListLit (EVar "root") (ELit (LString "/medaka.toml"))))) (DoExpr (EIf (EApp (EVar "fileExists") (EVar "tomlPath")) (EMatch (EApp (EVar "readFile") (EVar "tomlPath")) (arm (PCon "Err" PWild) () (EListLit)) (arm (PCon "Ok" (PVar "src")) () (EApp (EApp (EVar "collectLibs") (EVar "root")) (EApp (EVar "splitNl") (EVar "src"))))) (EListLit)))))
(DTypeSig false "resolveDepFile" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String")))))))
(DFunDef false "resolveDepFile" ((PVar "deps") (PVar "modId")) (EMatch (EApp (EApp (EVar "splitOnChar") (ELit (LString "."))) (EVar "modId")) (arm (PList) () (EVar "None")) (arm (PCons (PVar "seg0") (PVar "restSegs")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "lookupAssoc") (EVar "seg0")) (EVar "deps"))) (ELam ((PVar "depRoot")) (EMatch (EVar "restSegs") (arm (PList) () (EVar "None")) (arm PWild () (EBlock (DoLet false false (PVar "path") (EApp (EApp (EVar "fileOfModuleId") (EVar "depRoot")) (EApp (EVar "joinDot") (EVar "restSegs")))) (DoExpr (EIf (EApp (EVar "fileExists") (EVar "path")) (EApp (EVar "Some") (ETuple (EVar "path") (EVar "depRoot"))) (EVar "None")))))))))))
(DTypeSig true "unknownModuleIdOf" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "unknownModuleIdOf" ((PVar "msg")) (EBlock (DoLet false false (PVar "prefix") (ELit (LString "unknown module: "))) (DoExpr (EIf (EApp (EApp (EVar "startsWith") (EVar "prefix")) (EVar "msg")) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "stringSlice") (EApp (EVar "stringLength") (EVar "prefix"))) (EApp (EVar "stringLength") (EVar "msg"))) (EVar "msg"))) (EVar "None")))))
(DTypeSig true "findImportLoc" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "Option") (TyCon "Loc")))))
(DFunDef false "findImportLoc" (PWild (PList)) (EVar "None"))
(DFunDef false "findImportLoc" ((PVar "mid") (PCons (PCon "DUse" PWild (PVar "path") (PVar "loc")) (PVar "rest"))) (EIf (EBinOp "==" (EApp (EVar "useModId") (EVar "path")) (EVar "mid")) (EApp (EVar "Some") (EVar "loc")) (EApp (EApp (EVar "findImportLoc") (EVar "mid")) (EVar "rest"))))
(DFunDef false "findImportLoc" ((PVar "mid") (PCons (PCon "DAttrib" PWild (PVar "d")) (PVar "rest"))) (EApp (EApp (EVar "findImportLoc") (EVar "mid")) (EBinOp "::" (EVar "d") (EVar "rest"))))
(DFunDef false "findImportLoc" ((PVar "mid") (PCons PWild (PVar "rest"))) (EApp (EApp (EVar "findImportLoc") (EVar "mid")) (EVar "rest")))
(DTypeSig true "availableModuleIds" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "availableModuleIds" ((PVar "stdlibDir")) (EApp (EVar "sortUniqS") (EApp (EApp (EVar "moduleIdsUnder") (EVar "stdlibDir")) (ELit (LString "")))))
(DTypeSig false "moduleIdsUnder" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "moduleIdsUnder" ((PVar "dir") (PVar "prefix")) (EMatch (EApp (EVar "listDir") (EVar "dir")) (arm (PCon "Err" PWild) () (EListLit)) (arm (PCon "Ok" (PVar "entries")) () (EApp (EApp (EApp (EVar "entryModuleIds") (EVar "dir")) (EVar "prefix")) (EVar "entries")))))
(DTypeSig false "entryModuleIds" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "entryModuleIds" ((PVar "dir") (PVar "prefix") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PVar "name") (PVar "rest"))) (EBlock (DoLet false false (PVar "here") (EMatch (EApp (EVar "mdkBaseName") (EVar "name")) (arm (PCon "Some" (PVar "base")) () (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "prefix"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "base"))) (ELit (LString ""))))) (arm (PCon "None") () (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "."))) (EVar "name")) (EListLit) (EApp (EApp (EVar "moduleIdsUnder") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "")))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "prefix"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ".")))))))) (DoExpr (EBinOp "++" (EVar "here") (EApp (EVar "go") (EVar "rest")))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "mdkBaseName" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "mdkBaseName" ((PVar "name")) (EIf (EBinOp "&&" (EApp (EApp (EVar "endsWith") (ELit (LString ".mdk"))) (EVar "name")) (EApp (EVar "not") (EApp (EApp (EVar "startsWith") (ELit (LString "."))) (EVar "name")))) (EBlock (DoLet false false (PVar "base") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EBinOp "-" (EApp (EVar "stringLength") (EVar "name")) (ELit (LInt 4)))) (EVar "name"))) (DoExpr (EIf (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "base") (ELit (LString "core"))) (EBinOp "==" (EVar "base") (ELit (LString "runtime")))) (EApp (EApp (EVar "endsWith") (ELit (LString "_test"))) (EVar "base"))) (EVar "None") (EApp (EVar "Some") (EVar "base"))))) (EVar "None")))
(DTypeSig true "availableModulesText" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "availableModulesText" ((PVar "stdlibDir")) (EMatch (EApp (EVar "availableModuleIds") (EVar "stdlibDir")) (arm (PList) () (ELit (LString ""))) (arm (PVar "ids") () (EApp (EVar "stringConcat") (EListLit (ELit (LString "available modules: ")) (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EVar "ids")))))))
(DTypeSig true "availableModulesHint" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "availableModulesHint" ((PVar "stdlibDir")) (EMatch (EApp (EVar "availableModulesText") (EVar "stdlibDir")) (arm (PLit (LString "")) () (ELit (LString ""))) (arm (PVar "txt") () (EBinOp "++" (ELit (LString "; ")) (EVar "txt")))))
(DTypeSig false "findModuleFile" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))))))))
(DFunDef false "findModuleFile" ((PVar "deps") (PVar "roots") (PVar "modId")) (EMatch (EApp (EApp (EVar "resolveDepFile") (EVar "deps")) (EVar "modId")) (arm (PCon "Some" (PVar "pathRoot")) () (EApp (EVar "Some") (EVar "pathRoot"))) (arm (PCon "None") () (EApp (EApp (EVar "findInRoots") (EVar "roots")) (EVar "modId")))))
(DTypeSig false "findInRoots" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String")))))))
(DFunDef false "findInRoots" ((PList) PWild) (EVar "None"))
(DFunDef false "findInRoots" ((PCons (PVar "r") (PVar "rs")) (PVar "modId")) (EBlock (DoLet false false (PVar "path") (EApp (EApp (EVar "fileOfModuleId") (EVar "r")) (EVar "modId"))) (DoExpr (EIf (EApp (EVar "fileExists") (EVar "path")) (EApp (EVar "Some") (ETuple (EVar "path") (EVar "r"))) (EApp (EApp (EVar "findInRoots") (EVar "rs")) (EVar "modId"))))))
(DTypeSig true "stdinEntry" (TyCon "String"))
(DFunDef false "stdinEntry" () (ELit (LString "<stdin>")))
(DTypeSig true "readStdinProgram" (TyFun (TyCon "Unit") (TyEffect ("Stdin") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "readStdinProgram" (PWild) (EBlock (DoLet false false (PVar "text") (EApp (EVar "readAll") (ELit LUnit))) (DoExpr (EIf (EBinOp "==" (EVar "text") (ELit (LString ""))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "stdinEntry"))) (ELit (LString ": no program text could be read from standard input (it is empty, closed or unreadable)")))) (EIf (EApp (EApp (EVar "Str.contains") (ELit (LString "�"))) (EVar "text")) (EApp (EVar "Err") (EApp (EVar "sourceNotUtf8Message") (EVar "stdinEntry"))) (EApp (EVar "Ok") (EVar "text")))))))
(DTypeSig true "stdinReadOverride" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "stdinReadOverride" ((PVar "text") (PVar "path")) (EIf (EBinOp "==" (EVar "path") (EVar "stdinEntry")) (EApp (EVar "Some") (EVar "text")) (EVar "None")))
(DTypeSig false "entryUnderRoots" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String")))))))
(DFunDef false "entryUnderRoots" ((PList) PWild) (EVar "None"))
(DFunDef false "entryUnderRoots" ((PCons (PVar "r") (PVar "rs")) (PVar "entry")) (EBlock (DoLet false false (PVar "under") (EApp (EApp (EVar "entryUnder") (EVar "r")) (EVar "entry"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "/=" (EVar "entry") (ELit (LString ""))) (EVar "under")) (EBinOp "||" (EBinOp "==" (EVar "entry") (EVar "stdinEntry")) (EApp (EVar "fileExists") (EVar "entry")))) (EApp (EVar "Some") (ETuple (EVar "entry") (EVar "r"))) (EApp (EApp (EVar "entryUnderRoots") (EVar "rs")) (EVar "entry"))))))
(DTypeSig false "entryUnder" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "entryUnder" ((PVar "r") (PVar "entry")) (EBinOp "||" (EApp (EApp (EVar "startsWith") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString "/")))) (EVar "entry")) (EBinOp "&&" (EBinOp "==" (EVar "r") (ELit (LString "."))) (EApp (EVar "not") (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "entry"))))))
(DData Public "LoadError" () ((variant "LoadMsg" (ConPos (TyCon "String"))) (variant "LoadParseFailed" (ConPos (TyCon "String") (TyCon "String") (TyCon "ParseError"))) (variant "LoadCycle" (ConPos (TyCon "String") (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Loc"))))) (variant "LoadTestImport" (ConPos (TyCon "String") (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Loc"))))) (variant "LoadNotImportable" (ConPos (TyCon "String") (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Loc")))))) ())
(DTypeSig true "loadErrorMessage" (TyFun (TyCon "LoadError") (TyCon "String")))
(DFunDef false "loadErrorMessage" ((PCon "LoadMsg" (PVar "m"))) (EVar "m"))
(DFunDef false "loadErrorMessage" ((PCon "LoadCycle" (PVar "m") PWild PWild)) (EVar "m"))
(DFunDef false "loadErrorMessage" ((PCon "LoadTestImport" (PVar "m") PWild PWild)) (EVar "m"))
(DFunDef false "loadErrorMessage" ((PCon "LoadNotImportable" (PVar "m") PWild PWild)) (EVar "m"))
(DFunDef false "loadErrorMessage" ((PCon "LoadParseFailed" (PVar "path") PWild (PVar "e"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "parseErrorLine") (EVar "e")))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "parseErrorCol") (EVar "e")))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EVar "parseErrorMessage") (EVar "e")))) (ELit (LString ""))))
(DTypeSig true "loadErrorSite" (TyFun (TyCon "String") (TyFun (TyCon "LoadError") (TyApp (TyCon "Option") (TyTuple (TyCon "DiagCode") (TyCon "String") (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "Loc")))))))
(DFunDef false "loadErrorSite" ((PVar "target") (PCon "LoadCycle" (PVar "m") (PVar "path") (PVar "site"))) (EApp (EVar "Some") (ETuple (EVar "RModuleLoad") (EVar "m") (EApp (EApp (EApp (EVar "siteFile") (EVar "target")) (EVar "path")) (EVar "site")) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "site")) (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "site")))))
(DFunDef false "loadErrorSite" ((PVar "target") (PCon "LoadTestImport" (PVar "m") (PVar "path") (PVar "site"))) (EApp (EVar "Some") (ETuple (EVar "RTestModuleImport") (EVar "m") (EApp (EApp (EApp (EVar "siteFile") (EVar "target")) (EVar "path")) (EVar "site")) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "site")) (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "site")))))
(DFunDef false "loadErrorSite" ((PVar "target") (PCon "LoadNotImportable" (PVar "m") (PVar "path") (PVar "site"))) (EApp (EVar "Some") (ETuple (EVar "RModuleLoad") (EVar "m") (EApp (EApp (EApp (EVar "siteFile") (EVar "target")) (EVar "path")) (EVar "site")) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "site")) (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "site")))))
(DFunDef false "loadErrorSite" (PWild PWild) (EVar "None"))
(DTypeSig false "siteFile" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Loc"))) (TyCon "String")))))
(DFunDef false "siteFile" (PWild (PVar "path") (PCon "Some" PWild)) (EVar "path"))
(DFunDef false "siteFile" ((PVar "target") PWild (PCon "None")) (EVar "target"))
(DTypeSig false "readModuleAt" (TyFun (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "ParseError")) (TyApp (TyCon "List") (TyCon "Decl"))))) (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyApp (TyCon "List") (TyCon "Decl"))))))))
(DFunDef false "readModuleAt" ((PVar "parseFn") (PVar "read") (PVar "path")) (EMatch (EApp (EVar "read") (EVar "path")) (arm (PCon "Some" (PVar "src")) () (EApp (EApp (EApp (EVar "parsedModule") (EVar "parseFn")) (EVar "path")) (EVar "src"))) (arm (PCon "None") () (EMatch (EApp (EVar "readSourceE") (EVar "path")) (arm (PCon "Err" (PCon "None")) () (EApp (EVar "Err") (EApp (EVar "LoadMsg") (EApp (EVar "sourceNotUtf8Message") (EVar "path"))))) (arm (PCon "Err" (PCon "Some" (PVar "e"))) () (EApp (EVar "Err") (EApp (EVar "LoadMsg") (EVar "e")))) (arm (PCon "Ok" (PVar "src")) () (EApp (EApp (EApp (EVar "parsedModule") (EVar "parseFn")) (EVar "path")) (EVar "src")))))))
(DTypeSig false "parsedModule" (TyFun (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "ParseError")) (TyApp (TyCon "List") (TyCon "Decl"))))) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyApp (TyCon "List") (TyCon "Decl")))))))
(DFunDef false "parsedModule" ((PVar "parseFn") (PVar "path") (PVar "src")) (EBlock (DoExpr (EApp (EApp (EVar "noteLoadedSource") (EVar "path")) (EVar "src"))) (DoExpr (EApp (EApp (EVar "mapErr") (EApp (EApp (EVar "LoadParseFailed") (EVar "path")) (EVar "src"))) (EApp (EApp (EVar "parseFn") (EVar "path")) (EVar "src"))))))
(DData Private "LoadRecords" () ((variant "LoadRecords" (ConNamed (field "sources" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "homes" (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "String"))))))) ())
(DTypeSig false "loadedSourcesRef" (TyApp (TyCon "Ref") (TyCon "LoadRecords")))
(DFunDef false "loadedSourcesRef" () (EApp (EVar "Ref") (ERecordCreate "LoadRecords" ((fa "sources" (EVar "omEmpty")) (fa "homes" (EVar "omEmpty"))))))
(DTypeSig true "clearLoadedSourceRecords" (TyFun (TyCon "Unit") (TyCon "Unit")))
(DFunDef false "clearLoadedSourceRecords" ((PLit LUnit)) (EApp (EApp (EVar "setRef") (EVar "loadedSourcesRef")) (ERecordCreate "LoadRecords" ((fa "sources" (EVar "omEmpty")) (fa "homes" (EVar "omEmpty"))))))
(DTypeSig false "noteLoadedSource" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Unit"))))
(DFunDef false "noteLoadedSource" ((PVar "path") (PVar "src")) (EBlock (DoLet false false (PVar "records") (EUnOp "!" (EVar "loadedSourcesRef"))) (DoExpr (EApp (EApp (EVar "setRef") (EVar "loadedSourcesRef")) (ERecordUpdate (EVar "records") ((fa "sources" (EApp (EApp (EApp (EVar "omInsert") (EVar "path")) (EVar "src")) (EFieldAccess (EVar "records") "sources")))))))))
(DTypeSig false "noteLoadedHome" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Unit")))))
(DFunDef false "noteLoadedHome" ((PVar "key") (PVar "path") (PVar "homeRoot")) (EBlock (DoLet false false (PVar "records") (EUnOp "!" (EVar "loadedSourcesRef"))) (DoExpr (EApp (EApp (EVar "setRef") (EVar "loadedSourcesRef")) (ERecordUpdate (EVar "records") ((fa "homes" (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (ETuple (EVar "path") (EVar "homeRoot"))) (EFieldAccess (EVar "records") "homes")))))))))
(DTypeSig true "loadedSourceOf" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "loadedSourceOf" ((PVar "path")) (EApp (EApp (EVar "omLookup") (EVar "path")) (EFieldAccess (EUnOp "!" (EVar "loadedSourcesRef")) "sources")))
(DTypeSig false "loadedHomeOf" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "loadedHomeOf" ((PVar "key")) (EApp (EApp (EVar "omLookup") (EVar "key")) (EFieldAccess (EUnOp "!" (EVar "loadedSourcesRef")) "homes")))
(DTypeSig false "settleLoad" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "settleLoad" ((PVar "acc")) (EBlock (DoLet false false (PVar "kept") (EApp (EVar "loadedPairs") (EVar "acc"))) (DoExpr (EApp (EApp (EVar "setRef") (EVar "loadedSourcesRef")) (ERecordCreate "LoadRecords" ((fa "sources" (EApp (EApp (EVar "omFromPairs") (EVar "kept")) (EVar "omEmpty"))) (fa "homes" (EApp (EApp (EVar "omFromPairs") (EApp (EVar "loadedHomes") (EVar "acc"))) (EVar "omEmpty"))))))) (DoExpr (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "kept")))))
(DTypeSig false "loadedPairs" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "loadedPairs" ((PVar "mods")) (EApp (EApp (EDictApp "flatMap") (ELam ((PTuple PWild (PVar "path") PWild)) (EApp (EMethodRef "toList") (EApp (EApp (EMethodRef "map") (ELam ((PVar "src")) (ETuple (EVar "path") (EVar "src")))) (EApp (EVar "loadedSourceOf") (EVar "path")))))) (EVar "mods")))
(DTypeSig false "loadedHomes" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "loadedHomes" ((PVar "mods")) (EApp (EApp (EDictApp "flatMap") (ELam ((PTuple (PVar "key") PWild PWild)) (EApp (EMethodRef "toList") (EApp (EApp (EMethodRef "map") (ELam ((PVar "home")) (ETuple (EVar "key") (EVar "home")))) (EApp (EVar "loadedHomeOf") (EVar "key")))))) (EVar "mods")))
(DTypeSig false "splitDot" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "splitDot" ((PVar "s")) (EApp (EApp (EVar "splitOnChar") (ELit (LString "."))) (EVar "s")))
(DData Private "MintScope" () ((variant "MintScope" (ConNamed (field "stdlibRoot" (TyApp (TyCon "Option") (TyCon "String"))) (field "searchRoots" (TyApp (TyCon "List") (TyCon "String"))) (field "packages" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (field "depNames" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DTypeSig false "mintScopeOf" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "MintScope")))))
(DFunDef false "mintScopeOf" ((PVar "deps") (PVar "roots")) (EBlock (DoLet false false (PVar "decls") (EApp (EVar "dependencyDecls") (EVar "deps"))) (DoLet false false (PVar "cStdlib") (EMatch (EApp (EVar "reverseL") (EVar "roots")) (arm (PList) () (EVar "None")) (arm (PCons (PVar "r") PWild) () (EApp (EVar "Some") (EApp (EVar "canonicalizePath") (EVar "r")))))) (DoExpr (ERecordCreate "MintScope" ((fa "stdlibRoot" (EVar "cStdlib")) (fa "searchRoots" (EApp (EApp (EMethodRef "filter") (ELam ((PVar "r")) (EBinOp "/=" (EApp (EVar "Some") (EVar "r")) (EVar "cStdlib")))) (EApp (EApp (EMethodRef "map") (EVar "canonicalizePath")) (EVar "roots")))) (fa "packages" (EApp (EVar "firstNamePerRoot") (EVar "decls"))) (fa "depNames" (EApp (EVar "sortUniqS") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "decls")))))))))
(DTypeSig false "dependencyDecls" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "dependencyDecls" ((PVar "deps")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EListLit)) (clause ((PVar "seen") (PCons (PTuple (PVar "name") (PVar "root")) (PVar "rest"))) (EBlock (DoLet false false (PVar "cRoot") (EApp (EVar "canonicalizePath") (EVar "root"))) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EVar "cRoot")) (EVar "seen")) (arm (PCon "Some" PWild) () (EBinOp "::" (ETuple (EVar "name") (EVar "cRoot")) (EApp (EApp (EVar "go") (EVar "seen")) (EVar "rest")))) (arm (PCon "None") () (EBinOp "::" (ETuple (EVar "name") (EVar "cRoot")) (EApp (EApp (EVar "go") (EApp (EApp (EApp (EVar "omInsert") (EVar "cRoot")) (EVar "name")) (EVar "seen"))) (EBinOp "++" (EVar "rest") (EApp (EVar "readDeps") (EVar "root")))))))))))) (EApp (EApp (EVar "go") (EVar "omEmpty")) (EVar "deps"))))
(DTypeSig false "firstNamePerRoot" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "firstNamePerRoot" ((PVar "decls")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EListLit)) (clause ((PVar "seen") (PCons (PTuple (PVar "name") (PVar "cRoot")) (PVar "rest"))) (EMatch (EApp (EApp (EVar "omLookup") (EVar "cRoot")) (EVar "seen")) (arm (PCon "Some" PWild) () (EApp (EApp (EVar "go") (EVar "seen")) (EVar "rest"))) (arm (PCon "None") () (EBinOp "::" (ETuple (EVar "name") (EVar "cRoot")) (EApp (EApp (EVar "go") (EApp (EApp (EApp (EVar "omInsert") (EVar "cRoot")) (EVar "name")) (EVar "seen"))) (EVar "rest")))))))) (EApp (EApp (EVar "go") (EVar "omEmpty")) (EVar "decls"))))
(DTypeSig false "segmentsUnder" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "segmentsUnder" ((PVar "cRoot") (PVar "cPath")) (EApp (EApp (EVar "segmentsBelow") (EListLit (EVar "cRoot"))) (EVar "cPath")))
(DTypeSig false "segmentsBelow" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "segmentsBelow" ((PVar "roots") (PVar "path")) (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EVar "relUnderRoots") (EVar "roots")) (EVar "path")) (EVar "stripMdk")) (EApp (EVar "splitOnChar") (ELit (LString "/")))))
(DTypeSig false "mintImported" (TyFun (TyCon "MintScope") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyTuple (TyCon "ModuleId") (TyCon "String")))))))
(DFunDef false "mintImported" ((PVar "scope") (PVar "path") (PVar "owningRoot")) (EBlock (DoLet false false (PVar "cPath") (EApp (EVar "canonicalizePath") (EVar "path"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "mintAt") (EVar "scope")) (EVar "cPath")) (EVar "cPath")) (arm (PCon "Some" (PVar "minted")) () (EVar "minted")) (arm (PCon "None") () (EApp (EApp (EVar "optionOr") (ETuple (EApp (EVar "ModuleFile") (EVar "cPath")) (EVar "owningRoot"))) (EApp (EApp (EApp (EApp (EVar "mintSpelled") (EVar "scope")) (EVar "cPath")) (EVar "owningRoot")) (EVar "path"))))))))
(DTypeSig false "mintSpelled" (TyFun (TyCon "MintScope") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyCon "ModuleId") (TyCon "String")))))))))
(DFunDef false "mintSpelled" ((PVar "scope") (PVar "cPath") (PVar "root") (PVar "path")) (EApp (EApp (EApp (EVar "mintAt") (EVar "scope")) (EVar "cPath")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "canonicalizePath") (EVar "root")))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "relUnderRoots") (EListLit (EVar "root"))) (EVar "path")))) (ELit (LString "")))))
(DTypeSig false "mintAt" (TyFun (TyCon "MintScope") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyCon "ModuleId") (TyCon "String"))))))))
(DFunDef false "mintAt" ((PVar "scope") (PVar "cPath") (PVar "at")) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "home") (PVar "cRoot"))) (ETuple (EApp (EApp (EApp (EVar "spelledOrFile") (EVar "scope")) (EVar "cPath")) (EApp (EApp (EVar "ModuleAt") (EVar "home")) (EApp (EApp (EVar "segmentsUnder") (EVar "cRoot")) (EVar "at")))) (EVar "cRoot")))) (EApp (EApp (EVar "fileHome") (EVar "scope")) (EVar "at"))))
(DTypeSig false "fileHome" (TyFun (TyCon "MintScope") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "ModuleHome") (TyCon "String"))))))
(DFunDef false "fileHome" ((PVar "scope") (PVar "at")) (EMatch (EApp (EApp (EDictApp "find") (ELam ((PVar "c")) (EApp (EApp (EVar "underDir") (EVar "c")) (EVar "at")))) (EApp (EMethodRef "toList") (EFieldAccess (EVar "scope") "stdlibRoot"))) (arm (PCon "Some" (PVar "cStdlib")) () (EApp (EVar "Some") (ETuple (EVar "StdlibHome") (EVar "cStdlib")))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "search") (EApp (EApp (EApp (EMethodRef "fold") (EApp (EVar "outerOf") (EVar "at"))) (EVar "None")) (EFieldAccess (EVar "scope") "searchRoots"))) (DoExpr (EMatch (EApp (EApp (EApp (EMethodRef "fold") (EApp (EVar "innerPackageOf") (EVar "at"))) (EVar "None")) (EFieldAccess (EVar "scope") "packages")) (arm (PCon "Some" (PTuple (PVar "name") (PVar "cRoot"))) () (EIf (EApp (EApp (EVar "packageWins") (EVar "cRoot")) (EVar "search")) (EApp (EVar "Some") (ETuple (EApp (EApp (EVar "DependencyHome") (EVar "name")) (EVar "cRoot")) (EVar "cRoot"))) (EApp (EApp (EMethodRef "map") (EVar "rootHome")) (EVar "search")))) (arm (PCon "None") () (EApp (EApp (EMethodRef "map") (EVar "rootHome")) (EVar "search")))))))))
(DTypeSig false "rootHome" (TyFun (TyCon "String") (TyTuple (TyCon "ModuleHome") (TyCon "String"))))
(DFunDef false "rootHome" ((PVar "r")) (ETuple (EApp (EVar "RootHome") (EVar "r")) (EVar "r")))
(DTypeSig false "packageWins" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyCon "Bool"))))
(DFunDef false "packageWins" (PWild (PCon "None")) (EVar "True"))
(DFunDef false "packageWins" ((PVar "cRoot") (PCon "Some" (PVar "r"))) (EBinOp ">" (EApp (EVar "stringLength") (EVar "cRoot")) (EApp (EVar "stringLength") (EVar "r"))))
(DTypeSig false "outerOf" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "outerOf" ((PVar "cPath") (PVar "best") (PVar "r")) (EIf (EApp (EVar "not") (EApp (EApp (EVar "underDir") (EVar "r")) (EVar "cPath"))) (EVar "best") (EMatch (EVar "best") (arm (PCon "Some" (PVar "b")) () (EIf (EBinOp "<=" (EApp (EVar "stringLength") (EVar "b")) (EApp (EVar "stringLength") (EVar "r"))) (EVar "best") (EApp (EVar "Some") (EVar "r")))) (arm (PCon "None") () (EApp (EVar "Some") (EVar "r"))))))
(DTypeSig false "innerPackageOf" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyTuple (TyCon "String") (TyCon "String")) (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String")))))))
(DFunDef false "innerPackageOf" ((PVar "cPath") (PVar "best") (PTuple (PVar "name") (PVar "cRoot"))) (EIf (EApp (EVar "not") (EApp (EApp (EVar "underDir") (EVar "cRoot")) (EVar "cPath"))) (EVar "best") (EMatch (EVar "best") (arm (PCon "Some" (PTuple PWild (PVar "b"))) () (EIf (EBinOp ">=" (EApp (EVar "stringLength") (EVar "b")) (EApp (EVar "stringLength") (EVar "cRoot"))) (EVar "best") (EApp (EVar "Some") (ETuple (EVar "name") (EVar "cRoot"))))) (arm (PCon "None") () (EApp (EVar "Some") (ETuple (EVar "name") (EVar "cRoot")))))))
(DTypeSig false "mintEntry" (TyFun (TyCon "MintScope") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "ModuleId")))))))
(DFunDef false "mintEntry" ((PVar "scope") (PVar "roots") (PVar "entry") (PVar "path")) (EBlock (DoLet false false (PVar "id") (EApp (EApp (EVar "ModuleAt") (EApp (EApp (EApp (EVar "entryHome") (EVar "scope")) (EVar "roots")) (EVar "entry"))) (EApp (EApp (EVar "segmentsBelow") (EVar "roots")) (EVar "entry")))) (DoExpr (EIf (EBinOp "==" (EVar "entry") (EVar "stdinEntry")) (EVar "id") (EApp (EApp (EApp (EVar "spelledOrFile") (EVar "scope")) (EApp (EVar "canonicalizePath") (EVar "path"))) (EVar "id"))))))
(DTypeSig false "entryHome" (TyFun (TyCon "MintScope") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "ModuleHome"))))))
(DFunDef false "entryHome" ((PVar "scope") (PVar "roots0") (PVar "entry")) (ELetGroup ((lgb "go" (clause ((PList)) (EApp (EVar "RootHome") (ELit (LString "")))) (clause ((PCons (PVar "r") (PVar "rs"))) (EIf (EApp (EApp (EVar "entryUnder") (EVar "r")) (EVar "entry")) (EBlock (DoLet false false (PVar "cr") (EApp (EVar "canonicalizePath") (EVar "r"))) (DoExpr (EIf (EBinOp "==" (EApp (EVar "Some") (EVar "cr")) (EFieldAccess (EVar "scope") "stdlibRoot")) (EVar "StdlibHome") (EApp (EVar "RootHome") (EVar "cr"))))) (EApp (EVar "go") (EVar "rs")))))) (EApp (EVar "go") (EVar "roots0"))))
(DTypeSig false "spelledOrFile" (TyFun (TyCon "MintScope") (TyFun (TyCon "String") (TyFun (TyCon "ModuleId") (TyEffect ("IO") None (TyCon "ModuleId"))))))
(DFunDef false "spelledOrFile" ((PVar "scope") (PVar "cPath") (PVar "id")) (EIf (EApp (EApp (EApp (EVar "spellingTaken") (EVar "scope")) (EVar "cPath")) (EVar "id")) (EApp (EVar "ModuleFile") (EVar "cPath")) (EVar "id")))
(DTypeSig false "spellingTaken" (TyFun (TyCon "MintScope") (TyFun (TyCon "String") (TyFun (TyCon "ModuleId") (TyEffect ("IO") None (TyCon "Bool"))))))
(DFunDef false "spellingTaken" (PWild PWild (PCon "ModuleFile" PWild)) (EVar "False"))
(DFunDef false "spellingTaken" ((PVar "scope") (PVar "cPath") (PCon "ModuleAt" (PVar "home") (PVar "segments"))) (EBlock (DoLet false false (PVar "s") (EApp (EVar "moduleKey") (EApp (EApp (EVar "ModuleAt") (EVar "home")) (EVar "segments")))) (DoExpr (EBinOp "||" (EBinOp "||" (EBinOp "||" (EApp (EApp (EDictApp "any") (ELam ((PVar "seg")) (EApp (EApp (EVar "Str.contains") (ELit (LString "."))) (EVar "seg")))) (EVar "segments")) (EApp (EVar "notPlainName") (EVar "home"))) (EBinOp "&&" (EBinOp "/=" (EVar "home") (EVar "StdlibHome")) (EApp (EApp (EVar "stdlibHas") (EFieldAccess (EVar "scope") "stdlibRoot")) (EVar "s")))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "homeSpellingTaken") (EFieldAccess (EVar "scope") "searchRoots")) (EFieldAccess (EVar "scope") "packages")) (EFieldAccess (EVar "scope") "depNames")) (EVar "cPath")) (EVar "home")) (EVar "segments"))))))
(DTypeSig false "notPlainName" (TyFun (TyCon "ModuleHome") (TyCon "Bool")))
(DFunDef false "notPlainName" ((PCon "DependencyHome" (PVar "name") PWild)) (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "name") (ELit (LString ""))) (EApp (EApp (EVar "Str.contains") (ELit (LString "."))) (EVar "name"))) (EApp (EApp (EVar "Str.contains") (ELit (LString "/"))) (EVar "name"))))
(DFunDef false "notPlainName" (PWild) (EVar "False"))
(DTypeSig false "stdlibHas" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool")))))
(DFunDef false "stdlibHas" ((PCon "None") PWild) (EVar "False"))
(DFunDef false "stdlibHas" ((PCon "Some" (PVar "cStdlib")) (PVar "s")) (EApp (EVar "fileExists") (EApp (EApp (EVar "fileOfModuleId") (EVar "cStdlib")) (EVar "s"))))
(DTypeSig false "homeSpellingTaken" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "ModuleHome") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Bool")))))))))
(DFunDef false "homeSpellingTaken" ((PVar "roots") PWild (PVar "depNames") (PVar "cPath") (PCon "RootHome" (PVar "own")) (PVar "segments")) (EBinOp "||" (EApp (EApp (EVar "namesDependency") (EVar "depNames")) (EVar "segments")) (EApp (EApp (EDictApp "any") (EApp (EApp (EApp (EVar "otherRootHas") (EVar "own")) (EVar "cPath")) (EApp (EVar "joinDot") (EVar "segments")))) (EVar "roots"))))
(DFunDef false "homeSpellingTaken" (PWild (PVar "packages") PWild (PVar "cPath") (PCon "DependencyHome" (PVar "name") (PVar "own")) (PVar "segments")) (EApp (EApp (EDictApp "any") (EApp (EApp (EApp (EApp (EVar "otherPackageHas") (EVar "name")) (EVar "own")) (EVar "cPath")) (EApp (EVar "joinDot") (EVar "segments")))) (EVar "packages")))
(DFunDef false "homeSpellingTaken" (PWild PWild PWild PWild (PCon "StdlibHome") PWild) (EVar "False"))
(DTypeSig false "namesDependency" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool"))))
(DFunDef false "namesDependency" ((PVar "depNames") (PCons (PVar "first") (PCons PWild PWild))) (EApp (EApp (EVar "contains") (EVar "first")) (EVar "depNames")))
(DFunDef false "namesDependency" (PWild PWild) (EVar "False"))
(DTypeSig false "otherRootHas" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool")))))))
(DFunDef false "otherRootHas" ((PVar "own") (PVar "cPath") (PVar "s") (PVar "r")) (EBlock (DoLet false false (PVar "p") (EApp (EApp (EVar "fileOfModuleId") (EVar "r")) (EVar "s"))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "/=" (EVar "r") (EVar "own")) (EApp (EVar "not") (EApp (EApp (EVar "underDir") (EVar "own")) (EVar "r")))) (EApp (EVar "fileExists") (EVar "p"))) (EBinOp "/=" (EApp (EVar "canonicalizePath") (EVar "p")) (EVar "cPath"))))))
(DTypeSig false "otherPackageHas" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyTuple (TyCon "String") (TyCon "String")) (TyEffect ("IO") None (TyCon "Bool"))))))))
(DFunDef false "otherPackageHas" ((PVar "name") (PVar "own") (PVar "cPath") (PVar "s") (PTuple (PVar "n") (PVar "r"))) (EBlock (DoLet false false (PVar "p") (EApp (EApp (EVar "fileOfModuleId") (EVar "r")) (EVar "s"))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "n") (EVar "name")) (EBinOp "/=" (EVar "r") (EVar "own"))) (EApp (EVar "fileExists") (EVar "p"))) (EBinOp "/=" (EApp (EVar "canonicalizePath") (EVar "p")) (EVar "cPath"))))))
(DTypeSig true "canonicalPathId" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))))
(DFunDef false "canonicalPathId" ((PVar "deps") (PVar "roots") (PVar "path")) (EBlock (DoLet false false (PVar "scope") (EApp (EApp (EVar "mintScopeOf") (EVar "deps")) (EVar "roots"))) (DoLet false false (PVar "cPath") (EApp (EVar "canonicalizePath") (EVar "path"))) (DoLet false false (PVar "minted") (EMatch (EApp (EApp (EApp (EVar "mintAt") (EVar "scope")) (EVar "cPath")) (EVar "cPath")) (arm (PCon "Some" (PVar "m")) () (EApp (EVar "Some") (EVar "m"))) (arm (PCon "None") () (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "root")) (EApp (EApp (EApp (EApp (EVar "mintSpelled") (EVar "scope")) (EVar "cPath")) (EVar "root")) (EVar "path")))) (EApp (EApp (EDictApp "find") (ELam ((PVar "root")) (EApp (EApp (EVar "underDir") (EVar "root")) (EVar "path")))) (EVar "roots")))))) (DoExpr (EApp (EVar "moduleKey") (EApp (EApp (EVar "optionOr") (EApp (EVar "ModuleFile") (EVar "cPath"))) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "minted")))))))
(DTypeSig true "moduleFileOf" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "moduleFileOf" ((PVar "deps") (PVar "roots") (PVar "spelling")) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EApp (EApp (EVar "findModuleFile") (EVar "deps")) (EVar "roots")) (EVar "spelling"))))
(DTypeSig true "importSpellingOf" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))))
(DFunDef false "importSpellingOf" ((PVar "deps") (PVar "roots") (PVar "path")) (EBlock (DoLet false false (PVar "cPath") (EApp (EVar "canonicalizePath") (EVar "path"))) (DoLet false false (PVar "paths") (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (EApp (EVar "depSpelling") (EVar "cPath"))) (EVar "deps")) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "rootSpelling") (EVar "cPath"))) (EVar "roots")))) (DoExpr (EMatch (EVar "paths") (arm (PList) () (EApp (EVar "Err") (ELit (LString "no search root holds it")))) (arm (PCons (PVar "first") PWild) () (EMatch (EApp (EApp (EMethodRef "filter") (EApp (EDictApp "all") (EVar "isImportSegment"))) (EVar "paths")) (arm (PList) () (EBlock (DoLet false false (PVar "bad") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EDictApp "find") (ELam ((PVar "seg")) (EApp (EVar "not") (EApp (EVar "isImportSegment") (EVar "seg"))))) (EVar "first")))) (DoExpr (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "no import can write its path below a search root, because `")) (EApp (EVar "$core.display") (EVar "bad"))) (ELit (LString "` is not one identifier"))))))) (arm (PAs "written" (PCons (PVar "shown") PWild)) () (EMatch (EApp (EApp (EDictApp "find") (EApp (EApp (EApp (EVar "readsFile") (EVar "deps")) (EVar "roots")) (EVar "cPath"))) (EApp (EApp (EMethodRef "map") (EVar "joinDot")) (EVar "written"))) (arm (PCon "Some" (PVar "spelling")) () (EApp (EVar "Ok") (EVar "spelling"))) (arm (PCon "None") () (EApp (EVar "Err") (EApp (EApp (EApp (EVar "readsOther") (EVar "deps")) (EVar "roots")) (EApp (EVar "joinDot") (EVar "shown")))))))))))))
(DTypeSig false "readsOther" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))))
(DFunDef false "readsOther" ((PVar "deps") (PVar "roots") (PVar "spelling")) (EMatch (EApp (EApp (EApp (EVar "moduleFileOf") (EVar "deps")) (EVar "roots")) (EVar "spelling")) (arm (PCon "Some" (PVar "file")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the import `")) (EApp (EVar "$core.display") (EVar "spelling"))) (ELit (LString "` reads `"))) (EApp (EVar "$core.display") (EApp (EVar "canonicalizePath") (EVar "file")))) (ELit (LString "` instead")))) (arm (PCon "None") () (EBinOp "++" (EBinOp "++" (ELit (LString "the import `")) (EApp (EVar "$core.display") (EVar "spelling"))) (ELit (LString "` reads no module"))))))
(DTypeSig false "depSpelling" (TyFun (TyCon "String") (TyFun (TyTuple (TyCon "String") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "depSpelling" ((PVar "cPath") (PTuple (PVar "name") (PVar "root"))) (EBlock (DoLet false false (PVar "cRoot") (EApp (EVar "canonicalizePath") (EVar "root"))) (DoExpr (EIf (EApp (EApp (EVar "underDir") (EVar "cRoot")) (EVar "cPath")) (EListLit (EBinOp "::" (EVar "name") (EApp (EApp (EVar "segmentsUnder") (EVar "cRoot")) (EVar "cPath")))) (EListLit)))))
(DTypeSig false "rootSpelling" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "rootSpelling" ((PVar "cPath") (PVar "root")) (EBlock (DoLet false false (PVar "cRoot") (EApp (EVar "canonicalizePath") (EVar "root"))) (DoExpr (EIf (EApp (EApp (EVar "underDir") (EVar "cRoot")) (EVar "cPath")) (EListLit (EApp (EApp (EVar "segmentsUnder") (EVar "cRoot")) (EVar "cPath"))) (EListLit)))))
(DTypeSig false "isImportSegment" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isImportSegment" ((PVar "seg")) (EMatch (EApp (EVar "parseResult") (EBinOp "++" (EBinOp "++" (ELit (LString "import ")) (EApp (EVar "$core.display") (EVar "seg"))) (ELit (LString " as M")))) (arm (PCon "Ok" (PList (PCon "DUse" PWild (PCon "UseAlias" (PList (PVar "written")) PWild) PWild))) () (EBinOp "==" (EVar "written") (EVar "seg"))) (arm PWild () (EVar "False"))))
(DTypeSig false "readsFile" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool")))))))
(DFunDef false "readsFile" ((PVar "deps") (PVar "roots") (PVar "cPath") (PVar "spelling")) (EBinOp "==" (EApp (EApp (EMethodRef "map") (EVar "canonicalizePath")) (EApp (EApp (EApp (EVar "moduleFileOf") (EVar "deps")) (EVar "roots")) (EVar "spelling"))) (EApp (EVar "Some") (EVar "cPath"))))
(DTypeSig true "siblingSubjectId" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "siblingSubjectId" ((PVar "deps") (PVar "roots") (PVar "path")) (EBlock (DoLet false false (PVar "cPath") (EApp (EVar "canonicalizePath") (EVar "path"))) (DoLet false false (PVar "cDir") (EApp (EVar "parentDir") (EVar "cPath"))) (DoExpr (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "subject")) (EBlock (DoLet false false (PVar "subjectPath") (EApp (EVar "stringConcat") (EListLit (EVar "cDir") (ELit (LString "/")) (EVar "subject")))) (DoExpr (EIf (EApp (EVar "not") (EApp (EVar "fileExists") (EVar "subjectPath"))) (EVar "None") (EBlock (DoLet false false (PVar "cSubject") (EApp (EVar "canonicalizePath") (EVar "subjectPath"))) (DoExpr (EIf (EBinOp "==" (EApp (EVar "parentDir") (EVar "cSubject")) (EVar "cDir")) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "canonicalPathId") (EVar "deps")) (EVar "roots")) (EVar "cSubject"))) (EVar "None"))))))))) (EApp (EVar "siblingSubjectName") (EApp (EApp (EVar "dropPrefix") (EBinOp "+" (EApp (EVar "stringLength") (EVar "cDir")) (ELit (LInt 1)))) (EVar "cPath")))))))
(DTypeSig false "siblingSubjectName" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "siblingSubjectName" ((PVar "file")) (EBinOp "|>" (EApp (EApp (EVar "Str.stripSuffix") (EVar "testFileSuffix")) (EVar "file")) (EApp (EDictApp "flatMap") (ELam ((PVar "stem")) (EIf (EBinOp "||" (EApp (EApp (EVar "endsWith") (ELit (LString "_test"))) (EVar "stem")) (EBinOp "==" (EApp (EVar "stringLength") (EVar "stem")) (ELit (LInt 0)))) (EVar "None") (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "stem"))) (ELit (LString ".mdk")))))))))
(DTypeSig false "rewriteUsePath" (TyFun (TyCon "String") (TyFun (TyCon "UsePath") (TyCon "UsePath"))))
(DFunDef false "rewriteUsePath" ((PVar "c") (PCon "UseName" (PVar "ns"))) (EApp (EVar "UseName") (EBinOp "++" (EApp (EVar "splitDot") (EVar "c")) (EListLit (EApp (EApp (EVar "lastOr") (ELit (LString ""))) (EVar "ns"))))))
(DFunDef false "rewriteUsePath" ((PVar "c") (PCon "UseGroup" PWild (PVar "ms"))) (EApp (EApp (EVar "UseGroup") (EApp (EVar "splitDot") (EVar "c"))) (EVar "ms")))
(DFunDef false "rewriteUsePath" ((PVar "c") (PCon "UseWild" PWild)) (EApp (EVar "UseWild") (EApp (EVar "splitDot") (EVar "c"))))
(DFunDef false "rewriteUsePath" ((PVar "c") (PCon "UseAlias" PWild (PVar "a"))) (EApp (EApp (EVar "UseAlias") (EApp (EVar "splitDot") (EVar "c"))) (EVar "a")))
(DData Private "ImportEdge" () ((variant "EdgeTo" (ConNamed (field "id" (TyCon "ModuleId")) (field "file" (TyCon "String")) (field "owningRoot" (TyCon "String")) (field "homeRoot" (TyCon "String")))) (variant "EdgeMissing" (ConPos (TyCon "String")))) ())
(DTypeSig false "importOf" (TyFun (TyCon "MintScope") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Decl") (TyEffect ("IO") None (TyTuple (TyCon "Decl") (TyApp (TyCon "Option") (TyCon "ImportEdge")))))))))
(DFunDef false "importOf" ((PVar "scope") (PVar "deps") (PVar "roots") (PCon "DUse" (PVar "exported") (PVar "path") (PVar "loc"))) (EBlock (DoLet false false (PVar "m") (EApp (EVar "useModId") (EVar "path"))) (DoExpr (EIf (EBinOp "==" (EVar "m") (ELit (LString "core"))) (ETuple (EApp (EApp (EApp (EVar "DUse") (EVar "exported")) (EVar "path")) (EVar "loc")) (EVar "None")) (EMatch (EApp (EApp (EApp (EVar "findModuleFile") (EVar "deps")) (EVar "roots")) (EVar "m")) (arm (PCon "None") () (ETuple (EApp (EApp (EApp (EVar "DUse") (EVar "exported")) (EVar "path")) (EVar "loc")) (EApp (EVar "Some") (EApp (EVar "EdgeMissing") (EVar "m"))))) (arm (PCon "Some" (PTuple (PVar "file") (PVar "owningRoot"))) () (EBlock (DoLet false false (PTuple (PVar "id") (PVar "homeRoot")) (EApp (EApp (EApp (EVar "mintImported") (EVar "scope")) (EVar "file")) (EVar "owningRoot"))) (DoLet false false (PVar "key") (EApp (EVar "moduleKey") (EVar "id"))) (DoLet false false (PVar "use") (EIf (EBinOp "==" (EVar "key") (EVar "m")) (EApp (EApp (EApp (EVar "DUse") (EVar "exported")) (EVar "path")) (EVar "loc")) (EApp (EApp (EApp (EVar "DUse") (EVar "exported")) (EApp (EApp (EVar "rewriteUsePath") (EVar "key")) (EVar "path"))) (EVar "loc")))) (DoExpr (ETuple (EVar "use") (EApp (EVar "Some") (ERecordCreate "EdgeTo" ((fa "id" (EVar "id")) (fa "file" (EVar "file")) (fa "owningRoot" (EVar "owningRoot")) (fa "homeRoot" (EVar "homeRoot"))))))))))))))
(DFunDef false "importOf" (PWild PWild PWild (PVar "d")) (ETuple (EVar "d") (EVar "None")))
(DTypeSig false "resolveImports" (TyFun (TyCon "MintScope") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyEffect ("IO") None (TyTuple (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "ImportEdge")))))))))
(DFunDef false "resolveImports" ((PVar "scope") (PVar "deps") (PVar "roots") (PVar "decls")) (EBlock (DoLet false false (PVar "pairs") (EApp (EApp (EMethodRef "map") (EApp (EApp (EApp (EVar "importOf") (EVar "scope")) (EVar "deps")) (EVar "roots"))) (EVar "decls"))) (DoExpr (ETuple (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "pairs")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "p")) (EApp (EMethodRef "toList") (EApp (EVar "snd") (EVar "p"))))) (EVar "pairs"))))))
(DTypeSig false "rewriteDecls" (TyFun (TyCon "MintScope") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "Decl"))))))))
(DFunDef false "rewriteDecls" ((PVar "scope") (PVar "deps") (PVar "roots") (PVar "decls")) (EApp (EVar "fst") (EApp (EApp (EApp (EApp (EVar "resolveImports") (EVar "scope")) (EVar "deps")) (EVar "roots")) (EVar "decls"))))
(DTypeSig false "cycleChain" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "cycleChain" ((PVar "modId") (PVar "stack")) (EBinOp "++" (EApp (EVar "reverseL") (EApp (EApp (EVar "takeTo") (EVar "modId")) (EVar "stack"))) (EListLit (EVar "modId"))))
(DTypeSig false "takeTo" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "takeTo" (PWild (PList)) (EListLit))
(DFunDef false "takeTo" ((PVar "target") (PCons (PVar "x") (PVar "xs"))) (EIf (EBinOp "==" (EVar "x") (EVar "target")) (EListLit (EVar "x")) (EBinOp "::" (EVar "x") (EApp (EApp (EVar "takeTo") (EVar "target")) (EVar "xs")))))
(DTypeSig false "joinArrow" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "joinArrow" ((PList)) (ELit (LString "")))
(DFunDef false "joinArrow" ((PList (PVar "x"))) (EVar "x"))
(DFunDef false "joinArrow" ((PCons (PVar "x") (PVar "xs"))) (EApp (EVar "stringConcat") (EListLit (EVar "x") (ELit (LString " → ")) (EApp (EVar "joinArrow") (EVar "xs")))))
(DTypeSig false "childRoots" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "childRoots" ((PVar "owningRoot") (PList)) (EListLit (EVar "owningRoot")))
(DFunDef false "childRoots" ((PVar "owningRoot") (PCons (PVar "r") (PVar "rs"))) (EIf (EBinOp "==" (EVar "r") (EVar "owningRoot")) (EBinOp "::" (EVar "r") (EVar "rs")) (EBinOp "::" (EVar "owningRoot") (EBinOp "::" (EVar "r") (EVar "rs")))))
(DTypeSig false "childDeps" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))))
(DFunDef false "childDeps" ((PVar "deps") (PVar "owningRoot") (PVar "roots")) (EIf (EApp (EApp (EVar "contains") (EVar "owningRoot")) (EVar "roots")) (EVar "deps") (EBinOp "++" (EVar "deps") (EApp (EVar "readDeps") (EVar "owningRoot")))))
(DTypeSig true "projectTrustedMods" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "projectTrustedMods" ((PVar "entry") (PVar "roots") (PVar "stdlibRoot") (PVar "mods")) (EMatch (EApp (EVar "findProjectRoot") (EApp (EVar "parentDir") (EVar "entry"))) (arm (PCon "Some" (PVar "projectRoot")) () (EBlock (DoLet false false (PVar "deps") (EApp (EVar "readDeps") (EVar "projectRoot"))) (DoLet false false (PVar "trustedRoots") (EIf (EApp (EVar "manifestAllowsInternal") (EVar "projectRoot")) (EApp (EApp (EMethodRef "map") (EVar "canonicalizePath")) (EBinOp "::" (EVar "stdlibRoot") (EVar "roots"))) (EListLit (EApp (EVar "canonicalizePath") (EVar "stdlibRoot"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "trustedModsGo") (EVar "deps")) (EVar "roots")) (EVar "stdlibRoot")) (EVar "trustedRoots")) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "mods")))))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EVar "trustedModsGo") (EListLit)) (EVar "roots")) (EVar "stdlibRoot")) (EListLit (EApp (EVar "canonicalizePath") (EVar "stdlibRoot")))) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "mods"))))))
(DTypeSig true "stdlibOwnedMods" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "stdlibOwnedMods" ((PVar "entry") (PVar "roots") (PVar "stdlibRoot") (PVar "mods")) (EMatch (EApp (EVar "findProjectRoot") (EApp (EVar "parentDir") (EVar "entry"))) (arm (PCon "Some" (PVar "projectRoot")) () (EApp (EApp (EApp (EApp (EApp (EVar "trustedModsGo") (EApp (EVar "readDeps") (EVar "projectRoot"))) (EVar "roots")) (EVar "stdlibRoot")) (EListLit (EApp (EVar "canonicalizePath") (EVar "stdlibRoot")))) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "mods")))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EVar "trustedModsGo") (EListLit)) (EVar "roots")) (EVar "stdlibRoot")) (EListLit (EApp (EVar "canonicalizePath") (EVar "stdlibRoot")))) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "mods"))))))
(DTypeSig true "stdlibOwnership" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyTuple (TyCon "Bool") (TyApp (TyCon "List") (TyCon "String")))))))))
(DFunDef false "stdlibOwnership" ((PVar "entry") (PVar "roots") (PVar "stdlibRoot") (PVar "mods")) (EBlock (DoLet false false (PVar "owned") (EApp (EApp (EApp (EApp (EVar "stdlibOwnedMods") (EVar "entry")) (EVar "roots")) (EVar "stdlibRoot")) (EVar "mods"))) (DoExpr (ETuple (EApp (EApp (EVar "contains") (EApp (EVar "entryModIdOf") (EVar "mods"))) (EVar "owned")) (EVar "owned")))))
(DTypeSig false "entryModIdOf" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyCon "String")))
(DFunDef false "entryModIdOf" ((PList)) (ELit (LString "")))
(DFunDef false "entryModIdOf" ((PList (PTuple (PVar "m") PWild))) (EVar "m"))
(DFunDef false "entryModIdOf" ((PCons PWild (PVar "rest"))) (EApp (EVar "entryModIdOf") (EVar "rest")))
(DTypeSig false "manifestAllowsInternal" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "manifestAllowsInternal" ((PVar "root")) (EBlock (DoLet false false (PVar "tomlPath") (EApp (EVar "stringConcat") (EListLit (EVar "root") (ELit (LString "/medaka.toml"))))) (DoExpr (EIf (EApp (EVar "fileExists") (EVar "tomlPath")) (EMatch (EApp (EVar "readFile") (EVar "tomlPath")) (arm (PCon "Err" PWild) () (EVar "False")) (arm (PCon "Ok" (PVar "src")) () (EApp (EApp (EVar "scanAllowInternal") (EVar "False")) (EApp (EVar "splitNl") (EVar "src"))))) (EVar "False")))))
(DTypeSig false "scanAllowInternal" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool"))))
(DFunDef false "scanAllowInternal" (PWild (PList)) (EVar "False"))
(DFunDef false "scanAllowInternal" ((PVar "inDeps") (PCons (PVar "line") (PVar "rest"))) (EBlock (DoLet false false (PVar "t") (EApp (EVar "Str.trimAscii") (EVar "line"))) (DoLet false false (PVar "header") (EMatch (EApp (EApp (EVar "splitOnChar") (ELit (LString "#"))) (EVar "t")) (arm (PCons (PVar "h") PWild) () (EApp (EVar "Str.trimAscii") (EVar "h"))) (arm (PList) () (EVar "t")))) (DoExpr (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "["))) (EVar "header")) (EApp (EApp (EVar "scanAllowInternal") (EBinOp "==" (EVar "header") (ELit (LString "[dependencies]")))) (EVar "rest")) (EIf (EVar "inDeps") (EApp (EApp (EVar "scanAllowInternal") (EVar "inDeps")) (EVar "rest")) (EIf (EBinOp "==" (EApp (EVar "keyBeforeEq") (EVar "t")) (ELit (LString "allow-internal"))) (EMatch (EApp (EApp (EVar "splitOnChar") (ELit (LString "#"))) (EApp (EVar "rawValAfterEq") (EVar "t"))) (arm (PCons (PVar "value") PWild) () (EBinOp "==" (EApp (EVar "Str.trimAscii") (EVar "value")) (ELit (LString "true")))) (arm (PList) () (EVar "False"))) (EApp (EApp (EVar "scanAllowInternal") (EVar "inDeps")) (EVar "rest"))))))))
(DTypeSig true "manifestSiteRoot" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "manifestSiteRoot" ((PVar "root")) (EBlock (DoLet false false (PVar "tomlPath") (EApp (EVar "stringConcat") (EListLit (EVar "root") (ELit (LString "/medaka.toml"))))) (DoExpr (EIf (EApp (EVar "fileExists") (EVar "tomlPath")) (EMatch (EApp (EVar "readFile") (EVar "tomlPath")) (arm (PCon "Err" PWild) () (EVar "None")) (arm (PCon "Ok" (PVar "src")) () (EApp (EApp (EVar "scanSiteRoot") (EVar "False")) (EApp (EVar "splitNl") (EVar "src"))))) (EVar "None")))))
(DTypeSig false "scanSiteRoot" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "scanSiteRoot" (PWild (PList)) (EVar "None"))
(DFunDef false "scanSiteRoot" ((PVar "inDeps") (PCons (PVar "line") (PVar "rest"))) (EBlock (DoLet false false (PVar "t") (EApp (EVar "Str.trimAscii") (EVar "line"))) (DoLet false false (PVar "header") (EMatch (EApp (EApp (EVar "splitOnChar") (ELit (LString "#"))) (EVar "t")) (arm (PCons (PVar "h") PWild) () (EApp (EVar "Str.trimAscii") (EVar "h"))) (arm (PList) () (EVar "t")))) (DoExpr (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "["))) (EVar "header")) (EApp (EApp (EVar "scanSiteRoot") (EBinOp "==" (EVar "header") (ELit (LString "[dependencies]")))) (EVar "rest")) (EIf (EVar "inDeps") (EApp (EApp (EVar "scanSiteRoot") (EVar "inDeps")) (EVar "rest")) (EIf (EBinOp "==" (EApp (EVar "keyBeforeEq") (EVar "t")) (ELit (LString "site-root"))) (EMatch (EApp (EApp (EVar "splitOnChar") (ELit (LString "#"))) (EApp (EVar "rawValAfterEq") (EVar "t"))) (arm (PCons (PVar "value") PWild) () (EApp (EVar "Some") (EApp (EVar "unquote") (EApp (EVar "Str.trimAscii") (EVar "value"))))) (arm (PList) () (EVar "None"))) (EApp (EApp (EVar "scanSiteRoot") (EVar "inDeps")) (EVar "rest"))))))))
(DTypeSig true "manifestLintInternal" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "manifestLintInternal" ((PVar "root")) (EBlock (DoLet false false (PVar "tomlPath") (EApp (EVar "stringConcat") (EListLit (EVar "root") (ELit (LString "/medaka.toml"))))) (DoExpr (EIf (EApp (EVar "fileExists") (EVar "tomlPath")) (EMatch (EApp (EVar "readFile") (EVar "tomlPath")) (arm (PCon "Err" PWild) () (EVar "False")) (arm (PCon "Ok" (PVar "src")) () (EApp (EApp (EVar "scanLintInternal") (EVar "False")) (EApp (EVar "splitNl") (EVar "src"))))) (EVar "False")))))
(DTypeSig false "scanLintInternal" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool"))))
(DFunDef false "scanLintInternal" (PWild (PList)) (EVar "False"))
(DFunDef false "scanLintInternal" ((PVar "inLint") (PCons (PVar "line") (PVar "rest"))) (EBlock (DoLet false false (PVar "t") (EApp (EVar "Str.trimAscii") (EVar "line"))) (DoLet false false (PVar "header") (EMatch (EApp (EApp (EVar "splitOnChar") (ELit (LString "#"))) (EVar "t")) (arm (PCons (PVar "h") PWild) () (EApp (EVar "Str.trimAscii") (EVar "h"))) (arm (PList) () (EVar "t")))) (DoExpr (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "["))) (EVar "header")) (EApp (EApp (EVar "scanLintInternal") (EBinOp "==" (EVar "header") (ELit (LString "[lint]")))) (EVar "rest")) (EIf (EBinOp "&&" (EVar "inLint") (EBinOp "==" (EApp (EVar "keyBeforeEq") (EVar "t")) (ELit (LString "internal")))) (EApp (EVar "lineValueIsTrue") (EVar "t")) (EApp (EApp (EVar "scanLintInternal") (EVar "inLint")) (EVar "rest")))))))
(DTypeSig false "lineValueIsTrue" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "lineValueIsTrue" ((PVar "t")) (EMatch (EApp (EApp (EVar "splitOnChar") (ELit (LString "#"))) (EApp (EVar "rawValAfterEq") (EVar "t"))) (arm (PCons (PVar "value") PWild) () (EBinOp "==" (EApp (EVar "Str.trimAscii") (EVar "value")) (ELit (LString "true")))) (arm (PList) () (EVar "False"))))
(DTypeSig false "trustedModsGo" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))))))
(DFunDef false "trustedModsGo" ((PVar "deps") (PVar "roots") (PVar "stdlibRoot") (PVar "trustedRoots") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PVar "m") (PVar "ms"))) (EBlock (DoLet false false (PVar "rest") (EApp (EVar "go") (EVar "ms"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "moduleHomeOf") (EVar "deps")) (EVar "roots")) (EVar "m")) (arm (PCon "Some" (PTuple (PVar "path") (PVar "homeRoot"))) () (EIf (EBinOp "||" (EApp (EApp (EVar "contains") (EApp (EVar "canonicalizePath") (EVar "homeRoot"))) (EVar "trustedRoots")) (EApp (EApp (EVar "underDir") (EApp (EVar "canonicalizePath") (EVar "stdlibRoot"))) (EApp (EVar "canonicalizePath") (EVar "path")))) (EBinOp "::" (EVar "m") (EVar "rest")) (EVar "rest"))) (arm (PCon "None") () (EVar "rest")))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "moduleHomeOf" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))))))))
(DFunDef false "moduleHomeOf" ((PVar "deps") (PVar "roots") (PVar "key")) (EMatch (EApp (EVar "loadedHomeOf") (EVar "key")) (arm (PCon "Some" (PVar "home")) () (EApp (EVar "Some") (EVar "home"))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "findModuleFile") (EVar "deps")) (EVar "roots")) (EVar "key")))))
(DTypeSig false "underDir" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "underDir" ((PVar "dir") (PVar "path")) (EApp (EApp (EVar "startsWith") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/")))) (EVar "path")))
(DTypeSig true "loadProgram" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))))))))
(DFunDef false "loadProgram" ((PVar "entry") (PVar "roots")) (EApp (EApp (EVar "mapErr") (EVar "loadErrorMessage")) (EApp (EApp (EVar "loadProgramE") (EVar "entry")) (EVar "roots"))))
(DTypeSig true "loadProgramE" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))))))))
(DFunDef false "loadProgramE" ((PVar "entry") (PVar "roots")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "mods")) (EApp (EApp (EMethodRef "map") (EVar "dropPathTriple")) (EVar "mods")))) (EApp (EApp (EApp (EVar "loadProgramFilesE") (ELam (PWild) (EVar "None"))) (EVar "entry")) (EVar "roots"))))
(DTypeSig true "dropPathTriple" (TyFun (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))) (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))))
(DFunDef false "dropPathTriple" ((PTuple (PVar "mid") PWild (PVar "decls"))) (ETuple (EVar "mid") (EVar "decls")))
(DTypeSig true "modIdToPath" (TyFun (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))) (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "modIdToPath" ((PTuple (PVar "mid") (PVar "path") PWild)) (ETuple (EVar "mid") (EVar "path")))
(DTypeSig false "cycleSite" (TyFun (TyCon "MintScope") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Loc"))))))))))
(DFunDef false "cycleSite" ((PVar "scope") (PVar "deps") (PVar "roots") (PVar "importer") (PVar "key")) (EApp (EVar "snd") (EApp (EApp (EApp (EApp (EApp (EVar "importSite") (EVar "scope")) (EVar "deps")) (EVar "roots")) (EVar "importer")) (EVar "key"))))
(DTypeSig false "importSite" (TyFun (TyCon "MintScope") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Loc")))))))))))
(DFunDef false "importSite" ((PVar "scope") (PVar "deps") (PVar "roots") (PVar "importer") (PVar "key")) (EMatch (EApp (EVar "loadedSourceOf") (EVar "importer")) (arm (PCon "None") () (ETuple (EVar "key") (EVar "None"))) (arm (PCon "Some" (PVar "src")) () (EBlock (DoLet false false (PVar "raw") (EApp (EVar "parseLocated") (EVar "src"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "writtenImport") (EVar "key")) (EVar "raw")) (EApp (EApp (EApp (EApp (EVar "rewriteDecls") (EVar "scope")) (EVar "deps")) (EVar "roots")) (EVar "raw"))) (arm (PCon "Some" (PTuple (PVar "spelling") (PVar "loc"))) () (ETuple (EVar "spelling") (EApp (EVar "Some") (ETuple (EVar "src") (EVar "loc"))))) (arm (PCon "None") () (ETuple (EVar "key") (EVar "None")))))))))
(DTypeSig false "writtenImport" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Loc")))))))
(DFunDef false "writtenImport" ((PVar "mid") (PCons (PCon "DUse" PWild (PVar "raw") (PVar "loc")) (PVar "rs")) (PCons (PCon "DUse" PWild (PVar "canon") PWild) (PVar "cs"))) (EIf (EBinOp "==" (EApp (EVar "useModId") (EVar "canon")) (EVar "mid")) (EApp (EVar "Some") (ETuple (EApp (EVar "useModId") (EVar "raw")) (EVar "loc"))) (EApp (EApp (EApp (EVar "writtenImport") (EVar "mid")) (EVar "rs")) (EVar "cs"))))
(DFunDef false "writtenImport" ((PVar "mid") (PCons (PCon "DAttrib" PWild (PVar "a")) (PVar "rs")) (PCons (PCon "DAttrib" PWild (PVar "b")) (PVar "cs"))) (EApp (EApp (EApp (EVar "writtenImport") (EVar "mid")) (EBinOp "::" (EVar "a") (EVar "rs"))) (EBinOp "::" (EVar "b") (EVar "cs"))))
(DFunDef false "writtenImport" ((PVar "mid") (PCons PWild (PVar "rs")) (PCons PWild (PVar "cs"))) (EApp (EApp (EApp (EVar "writtenImport") (EVar "mid")) (EVar "rs")) (EVar "cs")))
(DFunDef false "writtenImport" (PWild PWild PWild) (EVar "None"))
(DTypeSig false "testImportViolation" (TyFun (TyCon "MintScope") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "ImportEdge") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "LoadError")))))))))
(DFunDef false "testImportViolation" ((PVar "scope") (PVar "deps") (PVar "roots") (PVar "importer") (PRec "EdgeTo" ((rf "id" None) (rf "file" None)) false)) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "importer") (ELit (LString ""))) (EApp (EVar "not") (EApp (EVar "isTestFile") (EVar "file")))) (EApp (EVar "isTestFile") (EVar "importer"))) (EVar "None") (EBlock (DoLet false false (PTuple (PVar "written") (PVar "site")) (EApp (EApp (EApp (EApp (EApp (EVar "importSite") (EVar "scope")) (EVar "deps")) (EVar "roots")) (EVar "importer")) (EApp (EVar "moduleKey") (EVar "id")))) (DoExpr (EApp (EVar "Some") (EApp (EApp (EApp (EVar "LoadTestImport") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "import `")) (EApp (EVar "$core.display") (EVar "written"))) (ELit (LString "` in "))) (EApp (EVar "$core.display") (EVar "importer"))) (ELit (LString ": `"))) (EApp (EVar "$core.display") (EVar "written"))) (ELit (LString "` is a test module; only `*_test.mdk` files may import one. Move the shared code out of the test file.")))) (EVar "importer")) (EVar "site")))))))
(DFunDef false "testImportViolation" (PWild PWild PWild PWild (PCon "EdgeMissing" PWild)) (EVar "None"))
(DTypeSig false "isTestFile" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "isTestFile" ((PVar "path")) (EApp (EApp (EVar "endsWith") (EVar "testFileSuffix")) (EApp (EVar "canonicalizePath") (EVar "path"))))
(DTypeSig false "visitModF" (TyFun (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "ParseError")) (TyApp (TyCon "List") (TyCon "Decl"))))) (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))) (TyFun (TyCon "MintScope") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "ModuleId")) (TyFun (TyApp (TyCon "List") (TyCon "ModuleId")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "String") (TyFun (TyCon "ImportEdge") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyTuple (TyApp (TyCon "List") (TyCon "ModuleId")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))))))))))))))))
(DFunDef false "visitModF" ((PVar "parseFn") (PVar "read") (PVar "scope") (PVar "deps") (PVar "roots") (PVar "stack") (PVar "visited") (PVar "acc") (PVar "importer") (PVar "edge")) (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "testImportViolation") (EVar "scope")) (EVar "deps")) (EVar "roots")) (EVar "importer")) (EVar "edge")) (arm (PCon "Some" (PVar "e")) () (EApp (EVar "Err") (EVar "e"))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "visitModChecked") (EVar "parseFn")) (EVar "read")) (EVar "scope")) (EVar "deps")) (EVar "roots")) (EVar "stack")) (EVar "visited")) (EVar "acc")) (EVar "importer")) (EVar "edge")))))
(DTypeSig false "visitModChecked" (TyFun (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "ParseError")) (TyApp (TyCon "List") (TyCon "Decl"))))) (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))) (TyFun (TyCon "MintScope") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "ModuleId")) (TyFun (TyApp (TyCon "List") (TyCon "ModuleId")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "String") (TyFun (TyCon "ImportEdge") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyTuple (TyApp (TyCon "List") (TyCon "ModuleId")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))))))))))))))))
(DFunDef false "visitModChecked" (PWild PWild (PVar "scope") (PVar "deps") (PVar "roots") PWild PWild PWild (PVar "importer") (PCon "EdgeMissing" (PVar "m"))) (EMatch (EApp (EApp (EApp (EVar "notImportableFile") (EVar "importer")) (EVar "roots")) (EVar "m")) (arm (PCon "None") () (EApp (EVar "Err") (EApp (EVar "LoadMsg") (EBinOp "++" (EBinOp "++" (ELit (LString "unknown module: ")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "")))))) (arm (PCon "Some" (PVar "file")) () (EApp (EVar "Err") (EApp (EApp (EApp (EVar "LoadNotImportable") (EApp (EApp (EVar "notImportableMessage") (EVar "m")) (EVar "file"))) (EVar "importer")) (EApp (EVar "snd") (EApp (EApp (EApp (EApp (EApp (EVar "importSite") (EVar "scope")) (EVar "deps")) (EVar "roots")) (EVar "importer")) (EVar "m"))))))))
(DFunDef false "visitModChecked" ((PVar "parseFn") (PVar "read") (PVar "scope") (PVar "deps") (PVar "roots") (PVar "stack") (PVar "visited") (PVar "acc") (PVar "importer") (PRec "EdgeTo" ((rf "id" None) (rf "file" None) (rf "owningRoot" None) (rf "homeRoot" None)) false)) (EBlock (DoLet false false (PVar "key") (EApp (EVar "moduleKey") (EVar "id"))) (DoExpr (EIf (EApp (EApp (EDictApp "elem") (EVar "id")) (EVar "visited")) (EApp (EVar "Ok") (ETuple (EVar "visited") (EVar "acc"))) (EIf (EApp (EApp (EDictApp "elem") (EVar "id")) (EVar "stack")) (EApp (EVar "Err") (EApp (EApp (EApp (EVar "LoadCycle") (EBinOp "++" (EBinOp "++" (ELit (LString "cyclic dependency: ")) (EApp (EVar "$core.display") (EApp (EVar "joinArrow") (EApp (EApp (EVar "cycleChain") (EVar "key")) (EApp (EApp (EMethodRef "map") (EVar "moduleKey")) (EVar "stack")))))) (ELit (LString "")))) (EVar "importer")) (EApp (EApp (EApp (EApp (EApp (EVar "cycleSite") (EVar "scope")) (EVar "deps")) (EVar "roots")) (EVar "importer")) (EVar "key")))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "readModuleAt") (EVar "parseFn")) (EVar "read")) (EVar "file"))) (ELam ((PVar "prog")) (ELet false PWild (EApp (EApp (EApp (EVar "noteLoadedHome") (EVar "key")) (EVar "file")) (EVar "homeRoot")) (ELet false (PVar "croots") (EApp (EApp (EVar "childRoots") (EVar "owningRoot")) (EVar "roots")) (ELet false (PVar "cdeps") (EApp (EApp (EApp (EVar "childDeps") (EVar "deps")) (EVar "owningRoot")) (EVar "roots")) (ELet false (PTuple (PVar "prog2") (PVar "edges")) (EApp (EApp (EApp (EApp (EVar "resolveImports") (EVar "scope")) (EVar "cdeps")) (EVar "croots")) (EVar "prog")) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "visited2") (PVar "acc2"))) (ETuple (EBinOp "::" (EVar "id") (EVar "visited2")) (EBinOp "++" (EVar "acc2") (EListLit (ETuple (EVar "key") (EVar "file") (EVar "prog2"))))))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "visitModsF") (EVar "parseFn")) (EVar "read")) (EVar "scope")) (EVar "cdeps")) (EVar "croots")) (EBinOp "::" (EVar "id") (EVar "stack"))) (EVar "visited")) (EVar "acc")) (EVar "file")) (EVar "edges"))))))))))))))
(DTypeSig false "notImportableFile" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "notImportableFile" ((PLit (LString "")) PWild PWild) (EVar "None"))
(DFunDef false "notImportableFile" (PWild (PVar "roots") (PVar "m")) (ELetGroup ((lgb "start" (clause ((PList)) (EVar "None")) (clause ((PCons (PVar "first") (PVar "rest"))) (EApp (EApp (EVar "go") (EVar "first")) (EVar "rest")))) (lgb "go" (clause ((PVar "path") (PList)) (EIf (EBinOp "&&" (EApp (EApp (EVar "Str.contains") (ELit (LString "."))) (EVar "path")) (EApp (EVar "inSomeRoot") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ".mdk"))))) (EApp (EVar "Some") (EVar "path")) (EVar "None"))) (clause ((PVar "path") (PCons (PVar "seg") (PVar "segs"))) (EBlock (DoLet false false (PVar "viaDir") (EIf (EApp (EVar "inSomeRoot") (EVar "path")) (EApp (EApp (EVar "go") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "seg"))) (ELit (LString "")))) (EVar "segs")) (EVar "None"))) (DoExpr (EMatch (EVar "viaDir") (arm (PCon "Some" (PVar "rel")) () (EApp (EVar "Some") (EVar "rel"))) (arm (PCon "None") () (EApp (EApp (EVar "go") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EVar "seg"))) (ELit (LString "")))) (EVar "segs")))))))) (lgb "inSomeRoot" (clause ((PVar "rel")) (EApp (EApp (EDictApp "any") (ELam ((PVar "r")) (EApp (EVar "fileExists") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "rel"))) (ELit (LString "")))))) (EVar "roots"))))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "rel")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "rel"))) (ELit (LString ".mdk"))))) (EApp (EVar "start") (EApp (EVar "splitDot") (EVar "m"))))))
(DTypeSig false "notImportableMessage" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "notImportableMessage" ((PVar "m") (PVar "file")) (EBlock (DoLet false false (PVar "name") (EApp (EApp (EDictApp "find") (EApp (EVar "Str.contains") (ELit (LString ".")))) (EApp (EApp (EVar "splitOnChar") (ELit (LString "/"))) (EApp (EVar "stripMdk") (EVar "file"))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "unknown module `")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "`: `"))) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString "` cannot be imported because `"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "optionOr") (EVar "m")) (EVar "name")))) (ELit (LString "` is not an identifier; move it to `"))) (EApp (EVar "$core.display") (EApp (EVar "joinSlash") (EApp (EVar "splitDot") (EVar "m"))))) (ELit (LString ".mdk`"))))))
(DTypeSig false "visitModsF" (TyFun (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "ParseError")) (TyApp (TyCon "List") (TyCon "Decl"))))) (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))) (TyFun (TyCon "MintScope") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "ModuleId")) (TyFun (TyApp (TyCon "List") (TyCon "ModuleId")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "ImportEdge")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyTuple (TyApp (TyCon "List") (TyCon "ModuleId")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))))))))))))))))
(DFunDef false "visitModsF" ((PVar "parseFn") (PVar "read") (PVar "scope") (PVar "deps") (PVar "roots") (PVar "stack") (PVar "seen0") (PVar "a0") (PVar "importer") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PVar "visited") (PVar "acc") (PList)) (EApp (EVar "Ok") (ETuple (EVar "visited") (EVar "acc")))) (clause ((PVar "visited") (PVar "acc") (PCons (PVar "e") (PVar "es"))) (EMatch (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "visitModF") (EVar "parseFn")) (EVar "read")) (EVar "scope")) (EVar "deps")) (EVar "roots")) (EVar "stack")) (EVar "visited")) (EVar "acc")) (EVar "importer")) (EVar "e")) (arm (PCon "Err" (PVar "err")) () (EApp (EVar "Err") (EVar "err"))) (arm (PCon "Ok" (PTuple (PVar "v2") (PVar "a2"))) () (EApp (EApp (EApp (EVar "go") (EVar "v2")) (EVar "a2")) (EVar "es"))))))) (EApp (EApp (EApp (EVar "go") (EVar "seen0")) (EVar "a0")) (EVar "xs0"))))
(DTypeSig false "walkFromEntry" (TyFun (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "ParseError")) (TyApp (TyCon "List") (TyCon "Decl"))))) (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyTuple (TyApp (TyCon "List") (TyCon "ModuleId")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))))))))))
(DFunDef false "walkFromEntry" ((PVar "parseFn") (PVar "read") (PVar "entry") (PVar "roots")) (EBlock (DoLet false false (PVar "deps") (EApp (EVar "readDeps") (EApp (EVar "findProjectRootOrSelf") (EApp (EVar "parentDir") (EVar "entry"))))) (DoLet false false (PVar "scope") (EApp (EApp (EVar "mintScopeOf") (EVar "deps")) (EVar "roots"))) (DoLet false false (PVar "spelled") (EApp (EApp (EVar "moduleIdOfPath") (EVar "roots")) (EVar "entry"))) (DoLet false false (PVar "found") (EMatch (EApp (EApp (EVar "entryUnderRoots") (EVar "roots")) (EVar "entry")) (arm (PCon "Some" (PVar "hit")) () (EApp (EVar "Some") (EVar "hit"))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "findModuleFile") (EVar "deps")) (EVar "roots")) (EVar "spelled"))))) (DoLet false false (PVar "edge") (EMatch (EVar "found") (arm (PCon "Some" (PTuple (PVar "path") (PVar "root"))) () (ERecordCreate "EdgeTo" ((fa "id" (EApp (EApp (EApp (EApp (EVar "mintEntry") (EVar "scope")) (EVar "roots")) (EVar "entry")) (EVar "path"))) (fa "file" (EVar "path")) (fa "owningRoot" (EVar "root")) (fa "homeRoot" (EVar "root"))))) (arm (PCon "None") () (EApp (EVar "EdgeMissing") (EVar "spelled"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "visitModF") (EVar "parseFn")) (EVar "read")) (EVar "scope")) (EVar "deps")) (EVar "roots")) (EListLit)) (EListLit)) (EListLit)) (ELit (LString ""))) (EVar "edge")))))
(DTypeSig false "finishLoad" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyTuple (TyApp (TyCon "List") (TyCon "ModuleId")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))))) (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))))))
(DFunDef false "finishLoad" ((PCon "Ok" (PTuple PWild (PVar "acc")))) (EBlock (DoLet false false PWild (EApp (EVar "settleLoad") (EVar "acc"))) (DoExpr (EApp (EVar "Ok") (EVar "acc")))))
(DFunDef false "finishLoad" ((PCon "Err" (PVar "e"))) (EApp (EVar "Err") (EVar "e")))
(DTypeSig true "loadProgramFilesE" (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))))))))
(DFunDef false "loadProgramFilesE" ((PVar "read") (PVar "entry") (PVar "roots")) (EBlock (DoExpr (EApp (EVar "stageBump") (ELit (LString "load.plain")))) (DoExpr (EApp (EVar "finishLoad") (EApp (EApp (EApp (EApp (EVar "walkFromEntry") (ELam (PWild (PVar "src")) (EApp (EVar "parseResult") (EVar "src")))) (EVar "read")) (EVar "entry")) (EVar "roots"))))))
(DTypeSig true "loadProgramFilesLocatedE" (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))))))))
(DFunDef false "loadProgramFilesLocatedE" ((PVar "read") (PVar "entry") (PVar "roots")) (EBlock (DoExpr (EApp (EVar "stageBump") (ELit (LString "load.located")))) (DoExpr (EApp (EVar "finishLoad") (EApp (EApp (EApp (EApp (EVar "walkFromEntry") (ELam (PWild (PVar "src")) (EApp (EVar "parseLocatedResult") (EVar "src")))) (EVar "read")) (EVar "entry")) (EVar "roots"))))))
(DTypeSig true "parseCachedLocated" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "ParseError")) (TyApp (TyCon "List") (TyCon "Decl"))))))
(DFunDef false "parseCachedLocated" ((PVar "cacheRef") (PVar "src")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "src")) (EUnOp "!" (EVar "cacheRef"))) (arm (PCon "Some" (PVar "decls")) () (EApp (EVar "Ok") (EVar "decls"))) (arm (PCon "None") () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "parseLocatedResult") (EVar "src"))) (ELam ((PVar "decls")) (ELet false PWild (EApp (EApp (EVar "setRef") (EVar "cacheRef")) (EApp (EApp (EApp (EVar "omInsert") (EVar "src")) (EVar "decls")) (EUnOp "!" (EVar "cacheRef")))) (EApp (EVar "Ok") (EVar "decls"))))))))
(DTypeSig true "retainParsed" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Unit"))))
(DFunDef false "retainParsed" ((PVar "cacheRef") (PVar "srcs")) (EBlock (DoLet false false (PVar "old") (EUnOp "!" (EVar "cacheRef"))) (DoExpr (EApp (EApp (EVar "setRef") (EVar "cacheRef")) (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EVar "retainedEntries") (EVar "old")) (EVar "srcs"))) (EVar "omEmpty"))))))
(DTypeSig false "retainedEntries" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Decl"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))))))
(DFunDef false "retainedEntries" (PWild (PList)) (EListLit))
(DFunDef false "retainedEntries" ((PVar "old") (PCons (PVar "src") (PVar "rest"))) (EMatch (EApp (EApp (EVar "omLookup") (EVar "src")) (EVar "old")) (arm (PCon "Some" (PVar "decls")) () (EBinOp "::" (ETuple (EVar "src") (EVar "decls")) (EApp (EApp (EVar "retainedEntries") (EVar "old")) (EVar "rest")))) (arm (PCon "None") () (EApp (EApp (EVar "retainedEntries") (EVar "old")) (EVar "rest")))))
(DTypeSig false "finishCachedLoad" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyTuple (TyApp (TyCon "List") (TyCon "ModuleId")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))))) (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))))))
(DFunDef false "finishCachedLoad" ((PVar "parseCacheRef") (PCon "Ok" (PTuple PWild (PVar "acc")))) (EBlock (DoExpr (EApp (EApp (EVar "retainParsed") (EVar "parseCacheRef")) (EApp (EVar "settleLoad") (EVar "acc")))) (DoExpr (EApp (EVar "Ok") (EVar "acc")))))
(DFunDef false "finishCachedLoad" (PWild (PCon "Err" (PVar "e"))) (EApp (EVar "Err") (EVar "e")))
(DTypeSig true "loadProgramFilesLocatedCached" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))))))))))
(DFunDef false "loadProgramFilesLocatedCached" ((PVar "parseCacheRef") (PVar "read") (PVar "entry") (PVar "roots")) (EApp (EApp (EVar "mapErr") (EVar "loadErrorMessage")) (EApp (EApp (EApp (EApp (EVar "loadProgramFilesLocatedCachedE") (EVar "parseCacheRef")) (EVar "read")) (EVar "entry")) (EVar "roots"))))
(DTypeSig true "loadProgramFilesLocatedCachedE" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))))))))))
(DFunDef false "loadProgramFilesLocatedCachedE" ((PVar "parseCacheRef") (PVar "read") (PVar "entry") (PVar "roots")) (EBlock (DoExpr (EApp (EVar "stageBump") (ELit (LString "load.cached")))) (DoExpr (EApp (EApp (EVar "finishCachedLoad") (EVar "parseCacheRef")) (EApp (EApp (EApp (EApp (EVar "walkFromEntry") (ELam (PWild (PVar "src")) (EApp (EApp (EVar "parseCachedLocated") (EVar "parseCacheRef")) (EVar "src")))) (EVar "read")) (EVar "entry")) (EVar "roots"))))))
(DTypeSig true "loadProgramFilesLocatedCachedSourcesE" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyTuple (TyApp (TyApp (TyCon "Result") (TyCon "LoadError")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))) (TyApp (TyCon "OrdMap") (TyCon "String")))))))))
(DFunDef false "loadProgramFilesLocatedCachedSourcesE" ((PVar "parseCacheRef") (PVar "read") (PVar "entry") (PVar "roots")) (EBlock (DoLet false false (PVar "sources") (EApp (EVar "Ref") (EVar "omEmpty"))) (DoLet false false (PVar "parse") (ELam ((PVar "path") (PVar "src")) (EBlock (DoExpr (EApp (EApp (EVar "setRef") (EVar "sources")) (EApp (EApp (EApp (EVar "omInsert") (EVar "path")) (EVar "src")) (EUnOp "!" (EVar "sources"))))) (DoExpr (EApp (EApp (EVar "parseCachedLocated") (EVar "parseCacheRef")) (EVar "src")))))) (DoExpr (EApp (EVar "stageBump") (ELit (LString "load.cached")))) (DoLet false false (PVar "result") (EApp (EApp (EVar "finishCachedLoad") (EVar "parseCacheRef")) (EApp (EApp (EApp (EApp (EVar "walkFromEntry") (EVar "parse")) (EVar "read")) (EVar "entry")) (EVar "roots")))) (DoExpr (ETuple (EVar "result") (EUnOp "!" (EVar "sources"))))))
