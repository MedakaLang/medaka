# medaka.toml: the manifest schema

**Status:** CURRENT. Derived from the readers listed under "Readers" below; when a
reader changes, re-derive the page from it. The design this schema moves toward
is `docs/design/PACKAGES-DESIGN.md`. Git sources, `medaka fetch` and `medaka add` are
implemented, and so are a manifest in every dependency and the dependency key equal to
the package's own name (see "The key is the package's name"). Where this page and that
note differ, this page says what the compiler does today.

**Scope:** every section and key of `medaka.toml` that a reader in `compiler/`
consumes, the spelling each reader accepts, and what each reader does with a key
it does not know. Guides to writing a project are
[Modules and Projects](../guide/09-modules-and-projects.md) and
[Projects with Dependencies](../advanced/projects-with-dependencies.md).

## The file

A project is a directory that holds a directory entry named `medaka.toml`. The
entry may be of any kind: a file, a link to one, a link that points nowhere or
loops. A directory holds one when the file exists there or its listing names the
entry (`manifestThere`, `compiler/support/manifest.mdk:315`), so a link that
`fileExists` cannot follow is still a manifest, and the walk stops at it; it is not
skipped for an enclosing manifest above it. A directory that cannot be listed (its read
permission is missing) is judged by `fileExists` alone, so a dangling `medaka.toml` link
inside it reads as absent and the enclosing project's grant applies; only an `lstat` would
close that. The project root of a file is the nearest
directory at or above the file's own directory that holds one (`findManifestDir`,
`compiler/driver/package_graph.mdk:127`; exported to the other verbs as
`findProjectRoot`, `compiler/driver/search_roots.mdk`). With no manifest above it, a
file's root is its own directory.

The walk does not stop at the working directory. A file named relative to a
directory inside its project, `x.mdk` from `sub/` or `../x.mdk` from `sub/deeper/`,
finds the manifest above it, through `..`, on `check`, `run`, `build`, `test`,
`fetch` and `add`; the walk ends at the filesystem root. A path keeps the spelling it
was reached by, so a fault in the project root's `y.mdk` is printed as `../y.mdk` from
`sub/` and `../../y.mdk` from `sub/deeper/`. For a project of `medaka.toml` and
`y.mdk` (with a type error at line 3) beside `sub/x.mdk`, `medaka check x.mdk` in
`sub/` prints

```
error: ../y.mdk:3:4: type mismatch: Int vs String [T-TYPE-MISMATCH]
  |
3 | y = "s"
  |     ^
```

and `medaka check ../x.mdk` in `sub/deeper/` prints the same text with `../../y.mdk:3:4`.

The canonical manifest is `medaka new`'s template
(`tomlTemplate`, `compiler/tools/new_cmd.mdk:29`):

```toml
[package]
name = "expenses"
version = "0.1.0"
entry = "main.mdk"
```

`[package]` is the canonical name of the identity section. The one manifest in the
tree that writes `[project]` instead is `compiler/medaka.toml`. No reader looks for a
section named `[project]`: the keys that manifest holds (`allow-internal`,
`site-root`) are read from any section, and `[package] name` is read from
`[package]` alone, so a `[project] name` is not seen. No new manifest should use it.

## Sections and keys

| Section | Key | Value | Read by | Effect |
|---|---|---|---|---|
| `[package]` | `name` | string | `packageNameOf`, `compiler/driver/manifest_keys.mdk:118`; `readPackageName`, `compiler/driver/package_graph.mdk:257` | Names the package in a load error, and is the key every dependency on it is declared under: a dependency line whose key is another name is a manifest fault (see "The key is the package's name"). A dependency must state one; the root package need not |
| `[package]` | `version` | string | none | Not consulted: the reader returns the line and no module asks for it |
| `[package]` | `medaka` | string naming a compiler release, such as `"0.1.0-preview.3"` | `requiredCompilerOf`, `compiler/driver/manifest_keys.mdk:133` | In the entry project's manifest, every verb that loads the project refuses to run unless the string is this compiler's own release, the version `medaka --version` reports; see "The compiler a project is built with" |
| `[package]` | `entry` | string | none | Not consulted by any verb |
| `[workspace]` | `members` | array of strings | none | Not consulted |
| `[dependencies]` | `<name>` | a path string, or a git source string `git+<url>#<commit>` | `scanDeps`, `compiler/driver/package_graph.mdk:267` | Declares a dependency; see the next section |
| `[foreign-libraries]` | `<lib>` | search directory string, possibly `""` | `foreignLibrariesOf`, `compiler/driver/manifest_keys.mdk:217`; `readForeignLibs`, `compiler/driver/link_libraries.mdk:151` | Libraries `medaka build` links: the names of every package of the build, the directories of the root manifest alone; see below |
| `[target]` | `profile` | string naming a target profile | `targetOf`, `compiler/driver/manifest_keys.mdk:169`, over `targetProfile`, `compiler/support/manifest.mdk:418` | The profile `check`, `run`, `build`, `manifest`, `check-policy` and the language server typecheck under, unless `--target` is given |
| `[lint]` | `internal` | a boolean | `lintInternalOf`, `compiler/driver/manifest_keys.mdk:199`; `manifestLintInternal`, `compiler/driver/project_manifest.mdk` | `true` turns on the linter's internal-scope rules for every file of the project |
| any section but `[dependencies]` and `[foreign-libraries]` | `allow-internal` | a boolean | `allowsInternalOf`, `compiler/driver/manifest_keys.mdk:191`; `manifestAllowsInternal`, `compiler/driver/project_manifest.mdk` | `true` lets the entry project's own modules use internal-only externs; `medaka test` and `medaka repl` judge it as `check` does and take no `--allow-internal` flag, so the manifest is where a project grants it (D1) |
| any section but `[dependencies]` and `[foreign-libraries]` | `site-root` | string, a directory relative to the manifest's | `siteRootOf`, `compiler/driver/manifest_keys.mdk:155`; `manifestSiteRoot`, `compiler/driver/project_manifest.mdk` | The directory a native build names trap sites relative to |

The keys the compiler reads are judged in one module, `compiler/driver/manifest_keys.mdk`,
which exports one reader per key (`packageNameOf`, `siteRootOf`, `targetOf`,
`allowsInternalOf`, `lintInternalOf`, `foreignLibrariesOf`), the two judges the package graph
calls (`rootKeyFaults`, `:64`, for the entry project's manifest; `packageKeyFaults`, `:77`,
for every manifest of the graph) and `keyFaultText`. A reader returns the key's value or the
fault of its line, over the lines `compiler/support/manifest.mdk` reads a manifest into.

`allow-internal` and `site-root` are accepted before any section header, in
`[package]`, in `[project]` or in `[lint]`; the `[dependencies]` and `[foreign-libraries]`
sections are skipped (`holdsNames`, `compiler/support/manifest.mdk:479`), because their keys
are names, `name = "path"` and `lib = "dir"`, and a package or a library may be named
`allow-internal` or `site-root`. A line there is judged as a dependency or a library line
only. Each is read from the project root of the entry, never from a
dependency's manifest: a dependency is not trusted for internal externs whatever
its manifest says (`projectTrust`, `compiler/driver/module_trust.mdk`). The same holds
for `site-root`, `[lint] internal`, `[target]` and `[package] medaka`: in a dependency's
manifest a value of any of the five is not read, so it is not judged either, where its `[package] name` and its
`[foreign-libraries]` are judged. `internal` is honoured only inside `[lint]`.

A boolean key (`allow-internal`, `[lint] internal`) is the boolean `true`, which grants the
privilege, or the boolean `false`, which declines it, with at most a trailing `#` comment.
Any other value is a manifest fault, `R-PACKAGE-MANIFEST`, at the key's line, on every verb
that loads the project, and it grants nothing: `allow-internal = "true"` and
`allow-internal = 5` print ``./medaka.toml:3: `allow-internal` is not a boolean; write `true` or `false`, such as `allow-internal = true` ``
(the quoted `"true"` exits 1 on `check`, `run`, `build`, `lint` and `doc`), and `internal = 5`
under `[lint]` prints the same sentence for `internal`. `allow-internal = yes` is not a value
of any type but a refused line, which "Unknown content" below says is a manifest fault of its
own wording.
The first occurrence of the key decides, and a later line is not read: `allow-internal = true`
followed by `allow-internal = "x"` grants the privilege and is accepted, and the reverse order
is a fault at the line of the first. `True` is a refused line too.

A string key (`[package] name`, `site-root`, a `[foreign-libraries]` name and its value,
`[target]` `profile`) takes a string, and a path or a name holds no control character once
its escapes are decoded. A value of another type, a control character, or a `profile` that
names no known target is a manifest fault at the key's line, as a boolean key's is: it does
not decline a privilege and it is not an error of one verb. The package graph judges every key
in every manifest whose reader reads it (the entry project's for `[package] medaka`,
`site-root`, `[target]`, `allow-internal` and `[lint] internal`; every package's for `[package] name` and
`[foreign-libraries]`), together with the faults of its other lines, so the verdict on a
manifest does not depend on the verb or its flags. `site-root = 5` is refused as
``./medaka.toml:3: `site-root` is not a string; write a directory, such as `site-root = ".."` ``
by `check`, `check --json` (`"range":null`), `run`, `build` (plain, and `--json` of a native
target; "Order, and one limit" says what `--json` of a wasm one prints), `lint`, `doc`,
`medaka test` of any file (one with no tests, doctests, `test` declarations and properties
alike, before the profile, the tools or any engine), `medaka repl` (at its start, before the
prompt), the MCP tools `medaka_check` and `medaka_test`, and the language
server. A flag chooses the profile and does not excuse the key: `check --target native` on a
manifest whose `profile = "nope"` is refused. The first occurrence of `site-root` and of
`profile` decides. `fmt` formats the text of one file and reads no manifest, so it judges
none.

A manifest that exists and cannot be read is a fault of the same kind, for the root and for
every dependency, and not a manifest with nothing in it: the message is
`<manifest>: cannot read the manifest: <why>`, with no line. A manifest is a directory entry
named `medaka.toml` of any kind ("The file"), so a directory of that name, a link that points
nowhere and a link that loops are each one that cannot be read, and the walk-up never passes
one for an enclosing manifest above it, whose `allow-internal` grant it would otherwise
inherit. Both are spelled as the graph spells its manifests: the root's, from an entry
in its own directory, as ``./medaka.toml: cannot read the manifest: Is a directory``, and a
dependency's as ``./../dep/medaka.toml: cannot read the manifest: Is a directory``. The
reason is the host's: a link that points nowhere prints
``./medaka.toml: cannot read the manifest: No such file or directory``, and a link to itself
``./medaka.toml: cannot read the manifest: Too many levels of symbolic links``. A link that
points nowhere in a dependency's directory is the dependency's fault, spelled
``./../dep/medaka.toml: cannot read the manifest: No such file or directory``. These are the same on `check`, `run`, `build`, `test` of any file, `lint`
and `repl`, whether or not a manifest above the link grants anything. A link that points at
a manifest is read through, and is that manifest.

## The compiler a project is built with

`[package] medaka` names the one compiler release the project is built and tested
with, exactly: there is no range and no minimum, because a preview release promises
no compatibility with the one before it. A release is the version a compiler's
`medaka --version` reports, and its tag is `v` followed by it
([Releasing the compiler](../ops/RELEASING.md)). Under any other release, every verb
that loads the project refuses it, with a fault at the key's line:

``./medaka.toml:3: the project is built with medaka 0.1.0-preview.3 (`medaka = "0.1.0-preview.3"`), and this is medaka 0.1.0-preview.4: run it with medaka 0.1.0-preview.3, or set `medaka = "0.1.0-preview.4"` once the project passes its tests with this release``

Only the entry project's key is read. A dependency's states the release its own
repository is tested with, and does not hold the projects that depend on it to that
release. The key is optional, and `medaka new` does not write it.

## Unknown content

A manifest is read once, by `compiler/support/manifest.mdk`, through `toml.parse`
(`stdlib/toml.mdk`), and every reader of a section or key takes its answer from the
lines that reader produces. So the forms a manifest may use are exactly the forms
`toml.parse` reads, and nothing else:

- a blank line, or a `#` comment line;
- a header, `[name]` or `[[name]]`;
- `key = value`, where the value is a double-quoted string, an array of double-quoted
  strings on one line, an integer or a boolean, with a `#` comment allowed after it.

Every other line is refused. It is a manifest fault, `R-PACKAGE-MANIFEST`, at its line,
on every verb that loads the project (`check`, `run` and `build` are pinned; `medaka test`,
`lint` and `doc` print it as `check` does and exit 1, see "The entry file and the other
doors"), and the line is never skipped or read as something near it. Refused lines include a bare word, a single-quoted string, an inline table, a dotted
key, a float or a date, `True`, text after a value, a line with no `=`, and a value that
runs over several lines. A refused line outside `[dependencies]` is worded as below,
with the reason `toml.parse` gives for it (`m = vendor` under `[foreign-libraries]`,
line 4):

<!-- fixture: reader/ffi-unquoted -->
```
./medaka.toml:4: the line `m = vendor` is not read (unsupported value for key 'm': vendor (expected a quoted string, a string array, an integer, or true/false)). Write it as `key = "value"`, an integer, `true`, `false` or an array of strings, on one line. [R-PACKAGE-MANIFEST]
```

A refused line in `[dependencies]` is worded as that section's lines are, under "What
the reader accepts". A multi-line value ends the reading, which that section also says.
A fault of the package graph prints a control byte as its escape wherever the text came from
the manifest (`packageErrorText` escapes the whole text): the text of a refused line, the
reason, which quotes it, the key a multi-line value opens and a dependency name, so a fault
holds no control character itself: a line of
`[package]` that is the key `k`, an ESC byte and `x = bad` is reported as
``the line `k\u001bx = bad` is not read (key 'k\u001bx' is not a bare key …)``.

No reader rejects a section or key it does not know when it is written in a form the
list allows. A misspelled key is therefore silent, with one exception: `[target]`.

- `[target]` is the one section whose reader states what it must hold. A `[target]`
  section that states keys but no `profile`, a `profile` that is not a string, or
  a profile the compiler does not know is a manifest fault, in the package graph's
  words and located as its faults are: `<manifest>:<line>: <reason>`, at the `profile`
  line (the `[target]` header when there is no `profile` line), code `R-PACKAGE-MANIFEST`
  (see "Codes"), on every verb that loads the project, whether or not `--target` is given
  (`targetOf`, `compiler/driver/manifest_keys.mdk:169`, judged by the package graph;
  `manifestProfileOf`, `compiler/driver/profile_select.mdk:33`, reads the profile a verb
  selects, over the reader's lines). A verb does not stop at a `[target]` it cannot read:
  it selects no profile, and its load prints the graph's report, the `[target]` fault with
  every other fault of the manifest, in line order. A `--target` value the table does not know is a
  usage error instead, and prints
  ``error: unknown target `<name>` (known: …)`` without a location. A line of the
  manifest that the reader refuses is the package graph's fault at that line, and the
  target reader reads no profile from it and adds no message of its own.

  <!-- fixture: forms/target-no-profile -->
  ```
  ./medaka.toml:4: it states no `profile`; write one, such as `profile = "wasmgc/node"`
  ```

  (The text is the one printed for `[target]` holding `profil = "wasmgc/node"`.) An
  unknown profile name, here
  `profile = "nope"` under a byte order mark that the reader drops:

  <!-- fixture: reader/bom-target -->
  ```
  ./medaka.toml:2: unknown target `nope` (known: llvm/native-posix, eval/run, wasmgc/node, wasmgc/browser-worker, wasmgc/edge, wasmgc/wasi-p2, native, wasm)
  ```

  A profile that holds a control character once decoded (`profile = "nope\u000Aforged: line"`)
  is refused before the name is printed, as a path is (a newline would print as a line
  of its own in `unknown target`):

  <!-- fixture: forms/target-control-char -->
  ```
  ./medaka.toml:5: `profile` holds a control character (U+000A), which a name cannot hold; write the profile name without the escape
  ```

- An unknown key in `[package]`, an unknown section, and a key beside `[lint]`'s
  `internal` are accepted and ignored.
- An unknown line in `[dependencies]` is a dependency when it has a `=`
  (`typo = "../x"` declares a dependency named `typo`), and a fault when it
  has none.

One rule spells every header, whichever section it names. A header is the line with
its surrounding space trimmed, a `#` comment cut and the text inside the brackets
trimmed, so `[ dependencies ]` and `[dependencies] # note` are `dependencies`,
`[ package ]` is `package` and `[foreign-libraries] # libm` is `foreign-libraries`. One
byte order mark at the start of the manifest is dropped, for every reader: `[dependencies]`
or `[target]` on the first line after one is the section. A byte order mark before
`allow-internal = true` is skipped too, so the privilege is granted.

Only the plain `[dependencies]` is the dependencies. `[dependencies.extra]`,
`[[dependencies]]`, `["dependencies"]` and a key `dependencies` or
`dependencies.extra` before any header are faults, and so is every quoted or spaced
spelling of them: a header or key whose text, with its single quotes, double quotes and
spaces removed, is `dependencies` or starts with `dependencies.` and is not the plain
`[dependencies]` (`[["dependencies"]]`, `['dependencies'.json5]`,
`"dependencies".json5 = "../json5"`; see "What the reader accepts"). A key named
`dependencies` inside another section, such as `[package]`, is that section's key and is
not read. A comment after a value, `m = "" # libm`, is cut by the same reader and is
not part of the value.

## `[dependencies]`

```toml
[dependencies]
shapes = "../shapes"   # a comment after the value is allowed
```

Each line is `name = "value"`, and the value is either a path or a git source (see
"Git sources" below). A path is the dependency's project directory, relative to the
directory of the manifest that holds the line (an absolute path is kept as written);
`..` is left for the operating system to resolve. The key is the first segment of
every import from that package, and it is the package's own `[package] name`:
`shapes = "../shapes"` makes `shapes.lib.circle` the module `lib/circle.mdk` of a directory
whose manifest names the package `shapes`.

A package is the directory of a manifest. The entry's package is the directory of
the nearest manifest above the entry file; its dependencies are the lines of its
`[dependencies]`; a dependency's own dependencies are the lines of its manifest in
turn. The set of packages of one load is every package reachable through those
lines (`packageGraphOf`, `compiler/driver/package_graph.mdk:1330`). A directory below a
package's root that holds a manifest of its own is another package and not part of this
one; I5 says which files belong to which.

### What the reader accepts

The interpreter of this section is `scanDeps` (`compiler/driver/package_graph.mdk:267`):
it judges the lines of `[dependencies]` among the lines that `support/manifest.mdk`
reads, which are the forms "Unknown content" lists and no others. A line it cannot
mean is a manifest fault at that line, on every verb, and never a guess:

- A line of the section with no `=` (`json5 "../x"`, `json5: "../x"`) is a fault.
- A dependency is a line of the section, never a table: `[dependencies.json5]` is a
  fault at that header, whatever lines follow it. The other TOML spellings of the same
  table are faults too, so that no dependency is silently ignored: the headers
  `[[dependencies]]` and `["dependencies"]`, and a key `dependencies` or
  `dependencies.json5` before any header (`dependencies = { json5 = "../json5" }`),
  each also with quotes round a segment or spaces round the dots and brackets
  (`"dependencies".json5 = "../json5"`, `['dependencies' . 'json5']`).
  A fault is at the header or the line, and the line under such a header is not read,
  except under `["dependencies"]`, whose lines are read as those of `[dependencies]`.
- A key, in every section, and each segment of a header, is a TOML key: a bare key of
  letters, digits, `_` and `-`; a basic-quoted key, whose escapes are decoded; or a
  literal-quoted key. So `"m" = ""` and `'m' = ""` are both the key `m`,
  and `["target"]` is the table `target`. Any other key text is a refused line, at its
  line, and the reason says to write the key in quotes (`stdc++ = ""`). A key or segment
  that decodes to nothing or holds a `.` is refused too (`"" = ""`, `"a.b" = ""`): the
  reader names a key by its section and its text joined with `.`, which could not tell
  `"a.b"` from a dotted key. Every reader of a manifest gets the decoded key, so a quoted
  `"allow-internal" = true` is the privilege `allow-internal`, as it is in TOML. A
  dependency name is held to more than a key, as the next bullet says.
- The key is the key `toml.parse` reads. A dependency name is a TOML bare key and one
  import segment: a letter or `_`, then letters, digits and `_`; not `_` alone, and with
  no `'`, which a bare key cannot hold. So `a.b = "../x"`, `json-5 = "../x"` and
  `json5' = "../x"` are faults. A quoted key such as `"json5" = "../x"`, though TOML
  reads it as `json5`, is a fault too: a name has one spelling, the bare one. A line with
  no key (` = "../x"`) or with no `=` names nothing, so no name of it can shadow a module
  or directory or be replaced by the root manifest: only its form is a fault.
- The value is the string `toml.parse` decodes: its escapes are decoded, so
  `json5 = "..\u002Fjson5"` is the path `../json5`. A `#` comment after the closing quote is ignored, and a `#` inside the quotes is part
  of the value, which is how a git source keeps its commit. A value that is not a
  double-quoted string is a fault, whether it is a bare word, a single-quoted string, an
  empty value or an inline table such as `{ git = "…", rev = "…" }`, and so is text
  after the closing quote that is not a comment.
- A value that starts `git+` is a git source and is read as the next section says. Any
  other value is a path.
- A path must name a directory that exists. A file is not one.
- A value holds no control character (U+0000 to U+001F, or U+007F) once its escapes are
  decoded, whether it is a path or a git source: the system reads a path up to its first
  NUL, so `"../json5\u0000/x"` would name `../json5`, and a newline would print as a line
  of its own in every message that quotes the path. Such a value is a fault at its line,
  whether or not anything imports the dependency, and whatever its key is: a value
  holding one is refused before its quoted or dotted key is, and the key is mended after
  the path. The same holds for `site-root` and a `[foreign-libraries]` directory, which
  the graph faults on every verb that loads the project, and for a `[target]` `profile`, a
  name, on the same verbs.
- A line that opens a multi-line string (`"""` or `'''`), or an array without its `]`
  on that line, ends the reading of the manifest. The fault is at that line, and no line
  after it is read or reported, because a line inside the value would be read as what it
  is not. A `[dependencies]` line inside such a string is no dependency, and the prose
  under it draws no fault. Write the value on one line. A dependency line that opens one
  is worded as a value that is not a double-quoted string, and adds `The lines after it
  are not read.`, whatever its key is, a quoted one included. A line opens such a value
  exactly when TOML's value starts on it and does not end on it. The text before the
  line's first `=` outside quotes must be a TOML key for that to hold: a quoted key may
  hold a `=` (`"a=b" = """` opens a string), but `k # = """` has no key (`k #` is no
  key), opens nothing, and is refused for that. A multi-line string that opens and closes
  on its line, closing at the last three of a run of three to five quotes
  (`k = """a""""`), and an array that holds one (`k = ["""x""""]`, `kw = ["""x"y"""]`)
  close on their line. Each is refused for its own reason and the reading goes on.

Each fault below is the text `medaka check main.mdk` prints, pasted from the built
binary, for a project whose `medaka.toml` is a `[package]` section and the lines shown
and whose `main.mdk` imports `json5.core`, with a package `json5` beside it. The
comment above each block names the tree it is checked against: `forms/<name>` is a
manifest written by `test/cross_project_deps_test.mdk`, and `reader/<name>` is a tree
of `test/cross_project_fixtures/reader/`. The `docs:` row of that file runs `check` on
each tree and fails when a block is not in its output. The `forms:` and `reader:` rows
run `check`, `run`, `build` and `check --json` on such trees, and pin the same texts.
The key quoted (`"json5" = "../json5"`, line 5):

<!-- fixture: forms/quoted-key -->
```
./medaka.toml:5: dependency name `"json5"` is quoted, and a dependency name is written bare, as imports write it. Write `json5 = "../json5"`. [R-PACKAGE-MANIFEST]
```

A table (`[dependencies.json5]`, line 4):

<!-- fixture: forms/table -->
```
./medaka.toml:4: `[dependencies.json5]` declares dependency `json5` as a table, and a dependency is one line of the `[dependencies]` section. Write it there: `json5 = "../json5"`, or `json5 = "git+https://host/repo#<commit>"` with the commit's full 40-digit hex id. [R-PACKAGE-MANIFEST]
```

A line with no `=` (`json5 "../json5"`; `json5: "../json5"` reads the same with its own
text, line 5):

<!-- fixture: forms/no-equals -->
```
./medaka.toml:5: the line `json5 "../json5"` of the `[dependencies]` section has no `=`. A dependency is `name = "source"`: the name, `=`, then a double-quoted path or git source, such as `json5 = "../json5"`. [R-PACKAGE-MANIFEST]
```

A name that is not one import segment (`json-5 = "../json5"`, line 5):

<!-- fixture: forms/not-a-name -->
```
./medaka.toml:5: dependency name `json-5` is not one import segment: a dependency name is the first segment of every import from the package, a letter or `_`, then letters, digits and `_`; not `_` alone. The key is the package's own `[package] name`, and a package whose name is not one import segment cannot be declared: rename it in its own manifest. [R-PACKAGE-MANIFEST]
```

A name with a `'` (`json5' = "../json5"`, line 4) reads the same with its own name:

<!-- fixture: reader/prime-key -->
```
./medaka.toml:4: dependency name `json5'` is not one import segment: a dependency name is the first segment of every import from the package, a letter or `_`, then letters, digits and `_`; not `_` alone. The key is the package's own `[package] name`, and a package whose name is not one import segment cannot be declared: rename it in its own manifest. [R-PACKAGE-MANIFEST]
```

A key that is no TOML key (`stdc++ = ""` under `[foreign-libraries]`, line 5) is a
refused line, and its reason says to quote the key:

<!-- fixture: reader/key-plus -->
```
./medaka.toml:5: the line `stdc++ = ""` is not read (key 'stdc++' is not a bare key (letters, digits, `_` and `-`): write it in quotes). Write it as `key = "value"`, an integer, `true`, `false` or an array of strings, on one line. [R-PACKAGE-MANIFEST]
```

A line without a key (`k # = """` in `[package]`, line 3) opens no string, so the line
after it (`zz = vendor`, line 4) is read and reported as well:

<!-- fixture: reader/hash-key -->
```
./medaka.toml:3: the line `k # = """` is not read (expected '=' in: k). Write it as `key = "value"`, an integer, `true`, `false` or an array of strings, on one line. [R-PACKAGE-MANIFEST]
./medaka.toml:4: the line `zz = vendor` is not read (unsupported value for key 'zz': vendor (expected a quoted string, a string array, an integer, or true/false)). Write it as `key = "value"`, an integer, `true`, `false` or an array of strings, on one line. [R-PACKAGE-MANIFEST]
```

A dependency line whose key is quoted and whose value opens a multi-line string
(`"json5" = '''`, line 5) is worded as an opener, and stops the reading, like an unquoted
one:

<!-- fixture: reader/quoted-opener -->
```
./medaka.toml:5: the value of dependency `json5` is not a double-quoted string: `'''`. A dependency is a path, `json5 = "../json5"`, or a git source, `json5 = "git+https://host/repo#<commit>"` with the commit's full 40-digit hex id. The lines after it are not read. [R-PACKAGE-MANIFEST]
```

A header whose segment is quoted is the table it spells (`["target"]` with `profile =
"nope"`, in a manifest with no other fault):

<!-- fixture: reader/quoted-target -->
```
./medaka.toml:5: unknown target `nope` (known: llvm/native-posix, eval/run, wasmgc/node, wasmgc/browser-worker, wasmgc/edge, wasmgc/wasi-p2, native, wasm) [R-PACKAGE-MANIFEST]
```

A value followed by text that is not a comment (`json5 = "../json5" then more`, line 4):

<!-- fixture: reader/tail-junk -->
```
./medaka.toml:4: the value of dependency `json5` is not a double-quoted string: `"../json5" then more`. A dependency is a path, `json5 = "../json5"`, or a git source, `json5 = "git+https://host/repo#<commit>"` with the commit's full 40-digit hex id. [R-PACKAGE-MANIFEST]
```

A value holding a control character once decoded (`json5 = "../json5\u0000"`, line 5; a
newline, `\n`, reads the same with `U+000A`):

<!-- fixture: forms/control-char -->
```
./medaka.toml:5: the value of dependency `json5` holds a control character (U+0000), which a path cannot hold. Write the path without the escape. [R-PACKAGE-MANIFEST]
```

A line that opens a multi-line string (`description = """` in `[package]`, line 3, with a
`[dependencies]` line and its prose inside the string). Nothing after line 3 is read:

<!-- fixture: reader/mlstring-deps -->
```
./medaka.toml:3: `description` opens a multi-line string, which medaka.toml does not read; write it on one line. The lines after it are not read. [R-PACKAGE-MANIFEST]
```

An array that opens and does not close on its line (`members = [`, line 5) is worded the
same with `array` in place of `string`:

<!-- fixture: forms/array-opener -->
```
./medaka.toml:5: `members` opens a multi-line array, which medaka.toml does not read; write it on one line. The lines after it are not read. [R-PACKAGE-MANIFEST]
```

Another spelling of the section: `dependencies.json5 = "../json5"` on line 1, before
`[package]`:

<!-- fixture: forms/top-level -->
```
./medaka.toml:1: `dependencies.json5 = "../json5"` is a TOML spelling of the dependencies that is not read: only the lines of the `[dependencies]` section are. Write each dependency there: `json5 = "../json5"`, or `json5 = "git+https://host/repo#<commit>"` with the commit's full 40-digit hex id. [R-PACKAGE-MANIFEST]
```

`dependencies = { json5 = "../json5" }` and `[[dependencies]]`, and their quoted
spellings, read the same with their own text, and `name` in place of `json5` in the example, since the
line names no dependency.

The quoted header `["dependencies"]` (line 4) is the section `dependencies` with its name written in
quotes, so its lines are read, and judged, as those of `[dependencies]`; the fault says so:

<!-- fixture: forms/quoted-header -->
```
./medaka.toml:4: `["dependencies"]` is not the plain `[dependencies]` header, and the lines under it are read as if it were. Write the header as `[dependencies]`. [R-PACKAGE-MANIFEST]
```

When the project also has a directory or module of the name `json5`, the key is a
fault of its own as well (a dependency name owns its namespace, I3), and both faults
are printed.

### Git sources

A dependency may live in a git repository, pinned to one commit:

```toml
[dependencies]
parsec = "git+https://example.org/someone/parsec#3f2a9c1e5b7d00112233445566778899aabbccdd"
```

The spelling is `git+<url>#<commit>`.

- **`<url>`** starts with `https://`, `ssh://` or `file://`. Another transport
  (`http://`, `git://`, an scp-like `host:path`, `ext::…`) is a fault: a transport such
  as `ext::` runs a command, and fetching never runs anything a package or a manifest
  names.
- **`<commit>`** is the full 40-digit commit id in lowercase hex, after the last `#`. A
  branch, a tag, a shortened id and an id in upper case are faults, so that one commit
  has one spelling. `git rev-parse <ref>` prints the id of a ref, and `medaka add` looks
  one up and writes the line.

A git source names a commit and not a branch, so it cannot move: the same line builds
the same source tomorrow. The compiler does not check that the repository exists, or
that the commit is in it, until `medaka fetch` runs.

Not supported: a package in a subdirectory of a repository, git submodules (a fetch does
not recurse into them), repositories that use SHA-256 object names (their commits have
64 digits), and a branch or a tag in place of a commit. The line may be written by hand,
or by `medaka add`, which turns a branch or a tag into the commit it names (see
"`medaka add`" below).

#### The cache entry

A git line stands for a directory, its cache entry, and every verb reads that directory
as it reads a path dependency:

```
<cache>/pkg/<repo>/<commit>/
```

`<cache>` is the medaka cache directory, the one `medaka build` keeps its object cache
in. It is the first that applies of `$MEDAKA_CACHE_DIR` (used as given; a relative path
is read from the working directory), `$XDG_CACHE_HOME/medaka` and `$HOME/.cache/medaka`
(`cacheRootOf`, `compiler/support/path.mdk`; `packageCacheRoot`,
`compiler/driver/package_graph.mdk:873`, adds `pkg`). `<repo>` is the last segment of the
URL's path, or the segment before it when the last is `.git` (a working copy's
repository, `file:///src/json5/.git` gives `json5`), with a trailing `.git` dropped, each
character outside `A-Z a-z 0-9 . _ -`
replaced by `_`, and a `_` put in front of a name that would be empty or all dots
(`gitCacheEntry`, `compiler/driver/package_graph.mdk:848`). It is never the key the
manifest uses for the dependency, and an entry never leaves `<cache>/pkg`. The entry
holds the repository's files at that commit and nothing else: it has no `.git`, and a
symlink of the repository is a plain file holding the link's target text, so that an
entry reads nothing outside itself (a module that is a link does not compile, whatever
the link pointed at).

The identity of a git source is its cache entry, and it is the same whether or not the
entry exists. So I2 below is judged on git lines before anything is fetched, and two
URLs that make the same `<repo>` at one commit are one source.

An entry is created only by `medaka fetch` and `medaka add`, and no verb changes it
afterwards. Its files are read-only, so that an editor or a script that opens one to
write is refused; its directories are not, so an entry can be deleted, and the next
`medaka fetch` makes it again. Nothing compares an entry with its commit after the
fetch: a file changed all the same, by `chmod`, by another file put in its place or by
a process of the root user, is compiled as it stands. Delete the entry and fetch it
again to be sure of its text.

#### Faults of a source

Each fault is at the manifest line and carries `R-PACKAGE-MANIFEST`. The messages are
the text `medaka check` prints for the probe named beside each (the fixtures are in
`test/cross_project_fixtures/sources`). `<cache>` stands for the absolute path of the
cache directory of the run.

An entry that has not been fetched (probe `pgit`, with `MEDAKA_CACHE_DIR` an empty
directory):

```
pgit/app/medaka.toml:5: dependency `json5` (`git+https://example.invalid/someone/json5#3f2a9c1e5b7d00112233445566778899aabbccdd`) is not fetched: its cache entry `<cache>/pkg/json5/3f2a9c1e5b7d00112233445566778899aabbccdd` does not exist or is empty. Run `medaka fetch` in pgit/app to fetch it. [R-PACKAGE-MANIFEST]
```

When the project is the working directory the line says `Run \`medaka fetch\` here to
fetch it.`. An empty directory where the entry belongs holds no commit, so the line is
reported the same way and `medaka fetch` fills the directory. A file there is another
fault (`medaka fetch` leaves it in place; the text is from a scratch project run in
its directory, as `check main.mdk`, with a file where the entry belongs):

```
./medaka.toml:5: dependency `json5` (`git+file://<dir>/json5#<commit>`) has a file where its cache entry belongs: `<cache>/pkg/json5/<commit>` is not a directory. Remove the file, and run `medaka fetch` in . to fetch the entry. [R-PACKAGE-MANIFEST]
```

Only `medaka fetch` and `medaka add` make entries, and neither makes a link, so an entry
reached through a symbolic link (at `<cache>/pkg/<repo>` or at `<commit>`) is refused, and
nothing under it is read:

```
./medaka.toml:5: dependency `json5` (`git+file://<dir>/json5#<commit>`) has a symbolic link where its cache entry belongs: `<cache>/pkg/json5/<commit>` is another directory. Remove the link, and run `medaka fetch` in . to fetch the entry; to build against a working copy, name its directory in the root manifest. [R-PACKAGE-MANIFEST]
```

Not a full commit (probe `pgitshort`; a tag, as in probe `pgittag`, reads the same with
the tag in place of `3f2a9c1`):

```
pgitshort/app/medaka.toml:5: dependency `json5` (`git+https://example.invalid/someone/json5#3f2a9c1`) does not name a full commit: a git source ends in `#` and the commit's full 40-digit hex id, and `3f2a9c1` is not one. Write the id; `git rev-parse 3f2a9c1` prints it. [R-PACKAGE-MANIFEST]
```

A source with no `#` at all says `does not name a commit` and ends `` Write the id;
`git rev-parse <ref>` prints it.``

A transport that is not allowed (probe `pgitext`):

```
pgitext/app/medaka.toml:5: dependency `json5` (`git+ext::sh -c touch% /tmp/pwned#3f2a9c1e5b7d00112233445566778899aabbccdd`) has a git URL that does not start with `https://`, `ssh://` or `file://`: `ext::sh -c touch% /tmp/pwned`. Only those transports are fetched; another can run a command. [R-PACKAGE-MANIFEST]
```

A value that is not a double-quoted string (probe `pinline`):

```
pinline/app/medaka.toml:5: the value of dependency `json5` is not a double-quoted string: `{ git = "https://example.invalid/someone/json5", rev = "3f2a9c1e5b7d00112233445566778899aabbccdd" }`. A dependency is a path, `json5 = "../json5"`, or a git source, `json5 = "git+https://host/repo#<commit>"` with the commit's full 40-digit hex id. [R-PACKAGE-MANIFEST]
```

A dotted name (probe `pdotted`):

```
./medaka.toml:5: dependency name `a.b` has a dot in it, and a dependency name is one import segment: it is the first segment of every import from the package. The key is the package's own `[package] name`, and a package whose name has a dot cannot be declared: rename it in its own manifest. [R-PACKAGE-MANIFEST]
```

A path that is a file (probe `pfiledir`):

```
pfiledir/app/medaka.toml:5: dependency `gamma` names a file, not a directory: `../gamma.txt` (as written), `pfiledir/app/../gamma.txt` (resolved). A dependency is the directory of a package. [R-PACKAGE-MANIFEST]
```

A git source on a machine that has none of `MEDAKA_CACHE_DIR`, `XDG_CACHE_HOME` and
`HOME` set, so that there is no cache directory to look in (probe `pgit`, run with an
empty environment):

```
pgit/app/medaka.toml:5: dependency `json5` (`git+https://example.invalid/someone/json5#3f2a9c1e5b7d00112233445566778899aabbccdd`) is a git source, and no cache directory applies to look for it in: set `MEDAKA_CACHE_DIR`, `XDG_CACHE_HOME` or `HOME`. [R-PACKAGE-MANIFEST]
```

A line that the root manifest replaces (I2) is not judged for any of these faults, so a
broken or unfetched line in a dependency can be overridden from the root.

Two sources for one name is I2's fault in its git form (probe `ptwocommits`). It is
reported before anything is fetched, and neither line gets a "not fetched" fault:

```
dependency `json5` names two sources: `git+https://example.invalid/someone/json5#00000000000000000000000000000000000000aa` (required by `beta` at ptwocommits/app/../beta/medaka.toml:2) and `git+https://example.invalid/someone/json5#3f2a9c1e5b7d00112233445566778899aabbccdd` (required by `alpha` at ptwocommits/app/../alpha/medaka.toml:2). One name means one directory per build: declare `json5` in the root manifest ptwocommits/app/medaka.toml to choose. [R-PACKAGE-MANIFEST]
```

#### A package stays inside its repository (P8)

A path dependency of a package that was fetched is resolved against the fetched tree,
and a path that leaves the tree is a fault. The judgment is by where a package lies and
not by how the load reached it: a package whose directory is inside
`<cache>/pkg/<repo>/<commit>/` has that entry as its repository, so a package named by
a path that points into the cache is judged the same way. Probe `pleaky`, whose fetched
package `leaky` declares `escape = "../../json5/3f2a…"`, run with the fixture's cache:

```
<cache>/pkg/leaky/3f2a9c1e5b7d00112233445566778899aabbccdd/medaka.toml:5: dependency `escape` names `../../json5/3f2a9c1e5b7d00112233445566778899aabbccdd` (as written), `<cache>/pkg/leaky/3f2a9c1e5b7d00112233445566778899aabbccdd/../../json5/3f2a9c1e5b7d00112233445566778899aabbccdd` (resolved), outside the fetched repository `<cache>/pkg/leaky/3f2a9c1e5b7d00112233445566778899aabbccdd` that declares it. A path dependency of a fetched package stays inside its repository. [R-PACKAGE-MANIFEST]
```

A path that does not exist at all is the fault of "A declared directory must exist"
below, whether or not it would have left the repository.

#### `medaka fetch`

`medaka fetch [<path>]` and `medaka add` (below) are the only writers of the cache and
the only verbs that run `git` against a remote, and `add` fills the cache by the same
code. `check`, `run`, `build`, `test`, the language server and the MCP
server read the cache and start no networked `git` (`clone`, `fetch`, `ls-remote`,
`pull`); a missing entry is the "not fetched" fault above. Two of them do run a local
`git`: `medaka test <dir>` asks `git ls-files` which test files are tracked, and
`medaka build --stamp-build` asks `git rev-parse` and `git status` for the commit and
the dirty state it stamps. `<path>` is a file or a
directory in the project and defaults to the working directory. It names the project
in any spelling: from a subdirectory of the project, `medaka fetch`, `medaka fetch .`,
`medaka fetch ../..` and `medaka fetch <absolute directory>` find the same manifest and
fetch the same entries (the target is made absolute before the manifest is looked for;
for a file, the directory it is written in is, so a symlinked source file is looked for
where `check` looks, in the project of its own directory).

It reads the project's package graph, fetches the entries the graph lacks, and reads the
graph again, because a fetched package may declare git lines of its own, until none is
lacking. Each entry is made in a scratch directory under `<cache>/pkg`, checked out at
the commit, verified (the checked-out `HEAD` must equal the pin), stripped of `.git` and
renamed into place, so a half-fetched entry is never visible. A fetch that is killed
may leave its scratch directory, `<cache>/pkg/.fetch@XXXXXXXX` (so may a `medaka add`
killed the same way), which is safe to delete and is never read as an entry. A fetch that fails leaves no `<cache>/pkg/<repo>`
directory that holds no entry. A repository's symlinks are checked out as plain files
(`core.symlinks=false`), and every file with the bytes the commit holds: no filter,
line-ending or encoding conversion the user or the repository configures is applied. The
rounds end by themselves: a commit's id covers the manifest that pins the next commit, so
no chain of pins returns to a commit it has passed. An entry that another
`medaka fetch` made in the meantime counts as fetched. A commit that is not the tip of
any branch can be fetched when the server hands out a commit by its id; otherwise
`medaka fetch` fetches every branch and tag and looks for the commit there.
A commit whose tree is empty makes an entry that holds nothing, which the graph reads
as not fetched. `medaka fetch` fetches no entry twice in a run, so it says so and exits 1
(text from a scratch repository with one `git commit --allow-empty`):

```
medaka fetch: could not fetch `json5`: commit <commit> of file://<dir>/json5: the commit's tree is empty, so there is nothing to put in the cache
```

It fetches nothing the graph rejects. When the graph has any fault other than a missing
entry (two sources for one name, a missing directory, a source that is not valid), it
prints every fault, the missing entries included, and fetches nothing, so a fetch never
downloads into a graph that is already refused. A git line that the root manifest
replaces with a path is not fetched either.

It runs no code from a package. Only `https://`, `ssh://` and `file://` sources reach
`git`, the source follows `--` so that it cannot be read as an option, `git` is told to
allow the same three transports, no submodule is updated, no hook of the fetched
repository or of the user's configuration runs, and `git` never prompts. `git` still
reads the user's own configuration (credential helpers, `url.<x>.insteadOf`, ssh
settings), as it does for any command.

Progress is on stdout, one line per entry, and faults are on stderr. The exit code is 0
when the graph has no fault left and 1 otherwise: a fault in the graph, a fetch that
failed, a missing target, an unknown flag, more than one target, or no `git` on `PATH`.
For the example of [Projects with
Dependencies](../advanced/projects-with-dependencies.md), whose `billing` package
declares `money` in turn, `<dir>` being the directory that holds the repositories:

```
medaka fetch: fetching `billing` (git+file://<dir>/billing#e57955dd754fd7194583ddd849a9e3c39a37247b)
medaka fetch: fetching `money` (git+file://<dir>/money#64bb2dfdb407d514ac70a85f601c7fb5feb5de70)
medaka fetch: fetched 2 into <cache>/pkg.
```

and, run again:

```
medaka fetch: nothing to fetch.
```

A commit that the repository does not have is named, and leaves no entry behind. The
failure is followed by the graph's remaining faults, and the exit code is 1:

```
medaka fetch: fetching `money` (git+file://<dir>/money#0000000000000000000000000000000000000000)
medaka fetch: could not fetch `money`: commit 0000000000000000000000000000000000000000 of file://<dir>/money: fatal: unable to read tree (0000000000000000000000000000000000000000)
./medaka.toml:5: dependency `money` (`git+file://<dir>/money#0000000000000000000000000000000000000000`) is not fetched: its cache entry `<cache>/pkg/money/0000000000000000000000000000000000000000` does not exist or is empty. Run `medaka fetch` here to fetch it. [R-PACKAGE-MANIFEST]
```

A graph with another fault, here a fetchable line beside a path that does not exist,
prints both and fetches nothing:

```
./medaka.toml:5: dependency `money` (`git+file://<dir>/money#64bb2dfdb407d514ac70a85f601c7fb5feb5de70`) is not fetched: its cache entry `<cache>/pkg/money/64bb2dfdb407d514ac70a85f601c7fb5feb5de70` does not exist or is empty. Run `medaka fetch` here to fetch it. [R-PACKAGE-MANIFEST]
./medaka.toml:6: dependency `nowhere` names a directory that does not exist: `../nowhere` (as written), `./../nowhere` (resolved). [R-PACKAGE-MANIFEST]
```

The other refusals are one line each: `medaka fetch: unrecognized flag '--zzz' (known: none)`,
`Usage: medaka fetch [<path>]` for a second target,
`medaka fetch: nonesuch: no such file or directory`, and
``medaka fetch: `git` is not installed, or is not on PATH; it is what fetches a git dependency.``

#### `medaka add`

`medaka add <url>[@<ref>]` writes one git dependency into the project's manifest and
fetches it. It is how a branch or a tag becomes the commit a line pins, and how a
dependency is moved to a newer one: run it again with the new ref. It is the second
verb that runs `git` against a remote, under the discipline of `medaka fetch` above, and
it never creates a manifest (`runAdd`, `compiler/tools/add_cmd.mdk:106`).

**The project.** The manifest is the nearest `medaka.toml` at or above the working
directory, by the walk of "The file", so `add` works from any subdirectory of the
project. With none, it says so and writes nothing (text from a directory with no manifest
above it; `medaka new <name>` makes a project):

```
medaka add: no medaka.toml in <dir>/empty or any directory above it; `medaka new <name>` makes a project, and `add` makes no manifest
```

**The argument.** `<url>` is a `https://`, `ssh://` or `file://` URL, with a leading
`git+` accepted and dropped so that the text of a manifest line can be pasted. `<ref>` is
what follows the last `@` that comes after the URL's authority, so `ssh://git@host/x.git`
has no ref and `ssh://git@host/x.git@v1` has `v1`. A `#` in the argument, an empty ref, a
ref that starts with `-` and a URL of another transport are refused before any `git`
runs:

```
medaka add: a `#` in the argument: write the ref after `@`, as `<url>@<ref>`; the commit is looked up, never typed after `#`
medaka add: an empty ref after `@` in `file://<dir>/json5@`
medaka add: the ref `-y` starts with `-`: a ref is never an option
medaka add: `http://example.invalid/x.git` is not an https://, ssh:// or file:// URL
```

(`add file://<dir>/json5#abc`, `add file://<dir>/json5@`, `add file://<dir>/json5@-y`,
`add http://example.invalid/x.git`; `add 'ext::sh -c touch% /tmp/pwned'` reads the same
with its own text.) An argument that starts with `-` is taken for a flag, and `--` is not
a separator, so a URL that starts with `-` cannot be given at all: `add -x` and
`add -- -x` print `medaka add: unrecognized flag '-x' (known: none)` and
`medaka add: unrecognized flag '--' (known: none)`. With no argument, or more than one,
`add` prints `Usage: medaka add <url>[@<ref>]` and exits 1.

A URL or a ref that holds a `"`, a `\` or a control character (a trailing newline
included) is refused too, before any `git` runs and before any cache entry is made, by
the rule the editor applies to the value it writes (`badValue`,
`compiler/driver/package_graph.mdk`):

```
medaka add: the URL cannot be written in a manifest line: it holds a quote, a backslash or a control character
medaka add: the ref cannot be written in a manifest line: it holds a quote, a backslash or a control character
```

**The ref.** `<ref>` is one of five things, and nothing else:

- omitted, or `HEAD`: the commit the remote's `HEAD` names;
- a branch: exactly `refs/heads/<ref>`;
- a tag: exactly `refs/tags/<ref>`, and an annotated tag names the commit it tags, not
  its own object;
- a ref written in full, `refs/heads/<name>` or `refs/tags/<name>`: exactly that ref,
  peeled if it is an annotated tag. It is never read as the short name of another ref, so
  with a tag `x` and a branch called `refs/tags/x`, `add file://<dir>/json5@refs/tags/x`
  writes the tag's commit, and `@x` does too; any other `refs/...` text is a short name
  as above;
- a full commit, 40 lowercase hex digits, which is taken as it is, without asking the
  remote for its refs. `add` then fetches it from `<url>`, even when the cache already
  holds that commit (an entry made from another URL, say), so a URL that does not serve
  the commit is refused.

A ref is never matched by its tail, as `git ls-remote` would: `refs/heads/feature/v1` is
not `v1` (probe: a repository `tail` with that one branch):

```
medaka add: `v1` is not HEAD, a branch (refs/heads/v1) or a tag (refs/tags/v1) of file://<dir>/tail
```

A full name that no ref has is refused, and `refs/tags/y` is not found by the tail of a
branch called `refs/heads/refs/tags/y` (probe: a repository with only that branch):

```
medaka add: `refs/tags/y` names no ref of file://<dir>/json5
```

A name that is a branch and a tag at two commits is refused, with both named, and so is a
short hex, which names a ref or nothing:

```
medaka add: `rel` is both a branch (83e1b1ab916b5322c46c28175b646ae61e45f74c) and a tag (1785886ba596c9c841742e50fcc4af14430f46df) of file://<dir>/clash; write the commit you mean in full
medaka add: `83e1b1a` names no branch or tag of file://<dir>/json5; a commit is written in full, as 40 lowercase hex digits
```

A repository that cannot be listed, and an object it does not have, are named with what
`git` said and leave the manifest as it was:

```
medaka add: could not list the refs of file:///nonexistent/repo.git: fatal: '/nonexistent/repo.git' does not appear to be a git repository
```

```
medaka add: could not fetch object 0000000000000000000000000000000000000000 of file://<dir>/json5: fatal: unable to read tree (0000000000000000000000000000000000000000)
```

(`git` may print more lines after the first, and `add` prints them.) The failed fetch says
`object` because the id may be a tag of a blob or a tree, which `ls-remote` lists like a
commit and no checkout can use. A commit that the cache already holds is fetched from the
URL written all the same:

```
medaka add: could not fetch object <commit> of file:///nonexistent/elsewhere/json5: fatal: '/nonexistent/elsewhere/json5' does not appear to be a git repository
```

**The key.** The key written is the package's own `[package] name`, read from the
manifest of the commit that was fetched. There is no flag to choose another, and a key
other than the package's name is a fault of the graph (see "The key is the package's
name"). A package with no `medaka.toml`, or with none naming it, is refused and nothing
is written, and no line is offered: a dependency is declared under its package's own
name, so the package cannot be added until a commit of it states one:

```
medaka add: the package at file://<dir>/unnamed cannot be named: it has no medaka.toml. Nothing was written: a dependency is declared under its package's own name, so this package cannot be added; use a commit of it whose medaka.toml states a `[package] name`.
medaka add: the package at file://<dir>/noname cannot be named: its medaka.toml has no `[package] name` line the reader reads; a `name` line must be `name = "<name>"`, in double quotes. Nothing was written: a dependency is declared under its package's own name, so this package cannot be added; use a commit of it whose medaka.toml states a `[package] name`.
```

A name that is not one import segment (a dependency name is a letter or `_`, then
letters, digits and `_`; not `_` alone) cannot be a key either, and the refusal shows the
name as the reader reads it (the packages here have `name = ""`, `name = "a.b"`,
`name = "a-b"`, `name = "x\ny"` and `name = "foo'"`; an escape is decoded, so `x\ny` is
shown with a newline in place of the `\n`):

```
medaka add: the package's name `` is not a dependency name (one import segment: a letter or `_`, then letters, digits and `_`; not `_` alone)
medaka add: the package's name `a.b` is not a dependency name (one import segment: a letter or `_`, then letters, digits and `_`; not `_` alone)
medaka add: the package's name `a-b` is not a dependency name (one import segment: a letter or `_`, then letters, digits and `_`; not `_` alone)
medaka add: the package's name `foo'` is not a dependency name (one import segment: a letter or `_`, then letters, digits and `_`; not `_` alone)
```

A `name` line the reader does not read, such as `name = 'json5'` (a single-quoted
string), names no package: the refusal is the unnamed package's, above, and it names the
line the reader refused:

```
medaka add: the package at file://<dir>/n1 cannot be named: its medaka.toml has no `[package] name` line the reader reads (line 2, `name = 'json5'`, is not read); a `name` line must be `name = "<name>"`, in double quotes. Nothing was written: a dependency is declared under its package's own name, so this package cannot be added; use a commit of it whose medaka.toml states a `[package] name`.
```

A reserved word of the language is refused as well, and nothing is written, because no
`import <name>.x` can spell it (`let`, `match`, `mut` and the other keywords; `test`,
`data` and `type` are legal in an import path and are not refused). The message shows
the name, and offers no line, as the unnamed package's does:

```
medaka add: the package's name `let` is a reserved word of the language, so `import let.x` cannot be written. Nothing was written: a dependency is declared under its package's own name, so this package cannot be added; use a commit of it whose `[package] name` is another name.
```

**The line.** `add` writes `<key> = "git+<url>#<commit>"` under `[dependencies]` and
keeps every other byte of the manifest. The section is the one the reader reads, with
the header spelled as "Header spelling" above allows. If the key has a line in the
section, the value is replaced in place: the indentation, the spacing round `=` and a
trailing comment stay. If it has none, the line goes after the section's last key line,
or after the header of an empty section. If the manifest has no section, `add` appends a
blank line, `[dependencies]` and the line, adding the final newline if the file had none.
A manifest whose line endings are `\r\n` gets `\r\n` on the lines `add` writes. From a
`[package]` section and `  json5   =   "../json5old"   # mine` (a path line, indented,
with its comment), the result is

```
[dependencies]
  json5   =   "git+file://<dir>/json5#83e1b1ab916b5322c46c28175b646ae61e45f74c"   # mine
```

A line for the key that already holds that value is left alone. Two lines for the key are
refused (`add` does not choose which to change), and so is a manifest with a
`[dependencies]` line the reader refuses, and so is a line to replace that has anything
after its value that is neither blank nor a `#` comment. The reader reads the value of
`json5 = "a\"b" # keep` as `a"b`, but the editor, which writes no escapes, ends a value
at the first quote after the opening one, so the rest, `b" # keep`, is not a comment to
it, and replacing the value would leave it behind; `add` leaves such a line to the
user. The second prints the fault `check` prints for it:

```
medaka add: a dependency is declared twice in <dir>/app/medaka.toml (lines 7 8): keep one
```

```
<dir>/app/medaka.toml:7: the line `json5 "../x"` of the `[dependencies]` section has no `=`. A dependency is `name = "source"`: the name, `=`, then a double-quoted path or git source, such as `json5 = "../json5"`. [R-PACKAGE-MANIFEST]
medaka add: nothing was written
```

The refusal of a line with a tail names that line and the tail, whatever else the project
has (an entry not fetched yet, or a fault elsewhere, is not said). `json5 = "./ok" junk`:

```
medaka add: the line of `json5` in <dir>/app/medaka.toml:5 has text after its value (`junk`); delete it or correct the line, then run medaka add again
```

and `json5 = "a\"b" # keep`:

```
medaka add: the line of `json5` in <dir>/app/medaka.toml:5 has text after its value (`b" # keep`); delete it or correct the line, then run medaka add again
```

**What it says.** Once the line is in the manifest and stays there, `add` says which of
three things it did, with the manifest's absolute path and the line (it says so even when
the project has a fault at another line, which it then prints and exits 1; see "The graph
judges the line"):

```
medaka add: file://<dir>/json5 at 83e1b1ab916b5322c46c28175b646ae61e45f74c
medaka add: added `json5` = git+file://<dir>/json5#83e1b1ab916b5322c46c28175b646ae61e45f74c at <dir>/app/medaka.toml:7
```

Moving the dependency with `add file://<dir>/json5@v1.0.0`, where `v1.0.0` is a tag,
prints the old value as it was written (a path line is replaced the same way and prints
`replaced ../json5local with git+file://…`):

```
medaka add: file://<dir>/json5 at 1785886ba596c9c841742e50fcc4af14430f46df
medaka add: replaced git+file://<dir>/json5#83e1b1ab916b5322c46c28175b646ae61e45f74c with git+file://<dir>/json5#1785886ba596c9c841742e50fcc4af14430f46df for `json5` at <dir>/app/medaka.toml:7
```

and the same ref again writes nothing:

```
medaka add: file://<dir>/json5 at 1785886ba596c9c841742e50fcc4af14430f46df
medaka add: `json5` already is git+file://<dir>/json5#1785886ba596c9c841742e50fcc4af14430f46df; nothing written
```

The resolved commit is printed before the line is written, and it is the commit the ref
named at the remote when `add` ran; an annotated tag `v1.1.0` is written as the commit it
tags, not as the tag's own object.

**The graph judges the line.** After the write, and again once the cache is filled, the
project's package graph is read as `check` reads it, and the manifest is put back to the
bytes it had, with the fault printed as `check` prints it and exit code 1, in two cases:

- a fault is at the line `add` wrote, such as a key the stdlib or the project owns (I3)
  (text for a package named `list`);
- the project had no fault before the write, and has one now, wherever it is. A package
  whose own manifest the graph rejects, and a package that requires a name at a second
  source (`dependency `x` names two sources`), are faults of the second kind: the line
  makes them, and the project was clean without it.

```
<dir>/app/medaka.toml:5: dependency `list` has the name of a module `list` of the stdlib, so `import list.x` could mean either, and a package named `list` cannot be declared here. To declare it, use a commit of the package whose `[package] name` is another name, and declare it under that name. [R-PACKAGE-MANIFEST]
medaka add: the line was rejected and has been taken back
```

An entry not fetched yet is not a fault for this, before or after the write, so adding a
package that has git dependencies of its own is not refused for the entries still to be
fetched; and when the line is taken back the message leaves out the `medaka fetch` advice
for those entries, which belongs to a graph the manifest no longer describes (a package
named `list` with an unfetched dependency `inner`, in a project that had none, prints the
fault of `list` and the line above and nothing about `inner`).

A project that had a fault before keeps the line when the faults are not at it: the line
stays, the fault is printed and `add` exits 1 (a project whose `[dependencies]` also
holds `nowhere = "../nowhere"`):

```
<dir>/app/medaka.toml:7: dependency `nowhere` names a directory that does not exist: `../nowhere` (as written), `<dir>/app/../nowhere` (resolved). [R-PACKAGE-MANIFEST]
```

Some faults are only seen after the cache is filled: a package whose dependencies are not
fetched yet may declare a fault that appears when they are. The line is written, judged
and kept for the moment, and the fill, which still runs under the lock, fetches the
entries and prints the fault it then finds; the graph is judged a second time, and the
manifest is put back by the same two rules, a fault at the line, or a project that had
none before and has one now. The entries the fill fetched stay in the cache. A project
that already had a fault keeps the line, the fill's fault is printed and the exit code is
1 (`p` declares the git dependency `q`, whose own manifest declares `list = "./x"`, in a
project that had no fault; the manifest is byte for byte as it was, the fault is
printed once, and `q` is in the cache):

```
<cache>/pkg/q/<commit>/medaka.toml:5: dependency `list` has the name of a module `list` of the stdlib, so `import list.x` could mean either, and a package named `list` cannot be declared here. [R-PACKAGE-MANIFEST]
<cache>/pkg/q/<commit>/medaka.toml:5: dependency `list` names a directory that does not exist: `./x` (as written), `<cache>/pkg/q/<commit>/x` (resolved). [R-PACKAGE-MANIFEST]
medaka add: the line was rejected and has been taken back
```

**Then the cache is filled.** `add` fetches the one entry it names, then fetches what the
project's graph still lacks, in the loop of `medaka fetch`, because the package may
declare git dependencies of its own. The summary is the one `fetch` prints for what the
loop fetched, so an entry `add` made itself is not counted in it (`outer` declares
`json5`, which the cache lacks):

```
medaka add: file://<dir>/outer at e0e324d9f299a39c6a716eb490835d47713371f5
medaka add: added `outer` = git+file://<dir>/outer#e0e324d9f299a39c6a716eb490835d47713371f5 at <dir>/app/medaka.toml:7
medaka fetch: fetching `json5` (git+file://<dir>/json5#1785886ba596c9c841742e50fcc4af14430f46df)
medaka fetch: fetched 1 into <cache>/pkg.
```

and with nothing more to fetch it ends `medaka fetch: nothing to fetch.`. The exit code is 0
when the project's graph has no fault left and 1 otherwise. Progress and the line `add`
wrote are on stdout; refusals and faults are on stderr.

**The write.** `add` makes the directory `<manifest>.lock` (`medaka.toml.lock` beside the
manifest) before it reads the manifest, with the runtime's `makeDir`, which fails when the
path exists, and removes it when the cache is filled and the graph judged the second time,
or on any path that stops earlier. The directory is the lock: of two `add`s in one
project, one makes it and the other is refused at once and writes nothing, so two `add`s
never lose a line. The refusal is made as soon as the project's manifest is found, before
the refs are listed or anything is fetched, so a lock left in place costs no network work.
An `add` that was killed leaves the lock, as `git` leaves `index.lock`; the message names
it as a directory and the command that removes it (the path is quoted when it has a
space), and the user removes it (text from a project whose lock was left):

```
medaka add: another medaka add is writing <dir>/app/medaka.toml; if none is running, remove <dir>/app/medaka.toml.lock with rmdir <dir>/app/medaka.toml.lock
```

Nothing was written and no `git` ran. An `add` killed by a signal can leave the lock, and
a `.fetch@XXXXXXXX` directory under `<cache>/pkg` (the scratch repository of `ls-remote` or
of a fetch); both are safe to remove, and `add` installs no signal handler to remove them.
A symlinked manifest has its lock beside the file it points to. The new text goes to a file made beside the manifest, at the
manifest's own mode, and is renamed over it, so the manifest is the old text or the new
and never part of either. A symlinked manifest is written through. The manifest is read
again just before the rename, and one that changed since `add` read it, which only a
writer that does not take the lock can have done, is left as it is, with a message that
names the file and says nothing was written.

**What runs.** The same as for `medaka fetch`: only `https://`, `ssh://` and `file://`
reach `git`, the URL follows `--`, no hook, submodule or prompt runs, and nothing a
package contains runs. `git ls-remote`, which lists the refs, runs in a scratch
repository that `add` makes for it under `<cache>/pkg` (`git init`, then
`git -C <scratch> ls-remote -- <url>`), with the environment and the configuration the
fetch uses, and removes it afterwards. The configuration of a repository in the working
directory is therefore not read: with `url.<x>.insteadOf` set there, the URL that is
listed, fetched and written is the URL of the argument, and the commit written is the one
that URL names. This needs a cache directory, as the fetch does; without one `add <url>`
stops at `could not list the refs of <url>: no cache directory applies`. The ref is looked
up in the list `git` returns, and `ls-remote`'s own patterns are not used.

### What a module may import

A module's imports resolve against its own package alone (`contextOf` and
`resolveImport`, `compiler/driver/package_graph.mdk:1700` and `:1777`):

- a module of the entry's package sees the project root, then the stdlib, and the
  names its own manifest declares;
- a module of a dependency sees that dependency's directory, then the stdlib, and
  the names that dependency's own manifest declares;
- a module of the stdlib sees the stdlib alone, and no declared name.

**An import starts at the project root.** `sub/char.mdk` is `sub.char` in every file of
the project, `sub/a.mdk` included, and `import char` in `sub/a.mdk` is the root's
`char.mdk`, or else the stdlib's `char`. Which file the command names does not enter, nor
the directory it is run in, so a file means the same when it is checked or tested by itself
and when a program imports it. Only a file with no `medaka.toml` above it has its own
directory as the root. An import that the file beside the importer would have answered is
refused with the spelling to write:

```
error: src/main.mdk:1:0: unknown module: helper; an import starts at the directory of medaka.toml, not of this file: write `import src.helper` [R-MODULE-LOAD]
```

Every verb, the language server and the MCP tools take the roots from one place
(`entrySearchRoots`, `compiler/driver/search_roots.mdk`). Cargo, dune and cabal resolve a
module against its package in the same way; Python puts the script's directory first, and
added `-P` to turn that off.

**A package does not import itself by its name.** A module of `json5` imports `util.mdk` of
the same package as `import util`, never as `import json5.util`: inside a package a module
has one spelling, and the prefix is for the packages that depend on it. The fault is the
same whichever project loads the library, at the import:

```
error: parse.mdk:1:0: import `json5.util` in parse.mdk: `json5` is this package's own name, and a package imports its own modules without it. Write `import util`. [R-MODULE-LOAD]
```

Nor does a package declare itself: a dependency line whose directory is the package that
holds the line is a manifest fault, as Cargo's is. For `json5 = "."` in the manifest of
`json5`:

<!-- fixture: keys/itself -->
```
./medaka.toml:5: dependency `json5` is the package that declares it (.), and a package does not depend on itself: its modules import each other without the package's name, `import util` for `util.mdk` beside medaka.toml. Remove the line. [R-PACKAGE-MANIFEST]
```

A directory of the package that has the package's own name is a directory like any other:
with `json5/util.mdk` in `json5`, `import json5.util` reads that file. An example that is to
import the library as its users do is a project of its own, with `json5 = ".."`. Rust has
`crate::` for this because its paths are otherwise relative to the module; here they never
are. OCaml's dune and Haskell's cabal give a library's modules their bare names inside it,
as Medaka does.

Nothing is inherited along the import chain, and a file under another package's root
is not the package's to import (I5). The rules below hold on `check`,
`run`, `build` and `medaka test` alike: the verdict, the exit code and the diagnostic
code are the same on every verb. Each message is the text `medaka check` prints for the
case, taken from a run of the probe named beside it. Paths are printed as the loader spells them, so a dependency reached as
`../alpha` and then `../gamma1` prints as `app/../alpha/../gamma1`.

**I1. A package imports only what it declares.** `gamma` being a dependency of
`alpha` gives `app` nothing, and `app` giving `alpha` a `gamma` does not either.

```
error: app/second.mdk:1:0: import `gamma.core` in app/second.mdk: `gamma` is a dependency of `alpha` (declared at app/../alpha/medaka.toml:6); `app` does not declare it. Add `gamma = "../gamma"` under `[dependencies]` in app/medaka.toml. [R-MODULE-LOAD]
```

(probe `p5352`: `app` imports `alpha`, which declares `gamma`, and imports
`gamma.core` itself.) The same fault seen from a dependency, where the name is
declared by the project that depends on it:

```
error: app/../alpha/api.mdk:1:0: import `gamma.core` in app/../alpha/api.mdk: `gamma` is a dependency of `app` (declared at app/medaka.toml:7); `alpha` does not declare it. Add `gamma = "../gamma"` under `[dependencies]` in app/../alpha/medaka.toml. [R-MODULE-LOAD]
```

(probe `pinherit`.) The line to add is written from the importer's manifest, so a
nested importer gets a different path from its declarer's: with `app` declaring
`gamma = "../gamma"` and the importer at `libs/alpha`, the line reads `../../gamma`
(`test/cross_project_fixtures/graph/pdepth`):

```
error: app/../libs/alpha/api.mdk:1:0: import `gamma.core` in app/../libs/alpha/api.mdk: `gamma` is a dependency of `app` (declared at app/medaka.toml:6); `alpha` does not declare it. Add `gamma = "../../gamma"` under `[dependencies]` in app/../libs/alpha/medaka.toml. [R-MODULE-LOAD]
  |
1 | import gamma.core as G
  | ^
```

A search root is not inherited either: a dependency that imports a module only
its dependent has (`import apponly`, `test/cross_project_fixtures/graph/pupwardown`) is rejected at that
import, in the dependency's file. The message names the package, its directory
and the dependencies it declares, or ends `` `alpha` declares no dependencies.``
when it declares none:

```
error: app/../alpha/api.mdk:1:0: import `apponly` in app/../alpha/api.mdk: no module `apponly` in package `alpha` (app/../alpha) or the stdlib. `alpha` declares: `gamma`, `delta`. [R-MODULE-LOAD]
  |
1 | import apponly as G
  | ^
```

An import in the entry's own package that finds nothing is the ordinary
unknown-module error, `unknown module: X; ` followed by what the import may have
meant: ``did you mean `Y`?`` for a module of the project or of the stdlib spelled
nearly alike, the file the project would need for an import of several segments
that names no stdlib directory, and otherwise `available modules: ` with the
stdlib's module list.

**I2. One name, one root.** In one load a dependency name means one directory. Two
packages that require one name at two directories are rejected:

```
dependency `gamma` names two directories: `app/../alpha/../gamma1` (required by `alpha` at app/../alpha/medaka.toml:6) and `app/../beta/../gamma2` (required by `beta` at app/../beta/medaka.toml:6). One name means one directory per build: declare `gamma` in the root manifest app/medaka.toml to choose. [R-PACKAGE-MANIFEST]
```

(probe `p5351`, with `app` declaring `alpha` and `beta`, each declaring `gamma` at a
different directory. The result does not depend on the order of the imports or of
the lines.) When the name is the `[package] name` of neither package, the root cannot
choose it either, because a dependency is declared under its package's own name: the
message says the two declaring lines are the fault, each to be rewritten under its
package's own name (a line in a fetched copy by another commit of the copy). Two lines
for one name in one manifest are the same fault, and say so
instead (`test/cross_project_fixtures/graph/pduplicate`, `app` declaring `gamma` on lines 7 and 8):

```
dependency `gamma` is declared twice in app/medaka.toml (lines 7 and 8): keep one. [R-PACKAGE-MANIFEST]
```

Two spellings of one directory are one directory, so `../gamma` and
`../alpha/../gamma` do not conflict. The same holds for git sources, which are
compared by their cache entry (see "The cache entry"): two commits of one repository
under one name are the fault above, in its form for sources.

The exception is the entry manifest: when it declares the name itself, its choice
holds for every package, and the load is accepted (probe `proottie`: `alpha`'s own
`gamma` line is replaced by `app`'s). The choice is said. Every requirement the entry
manifest replaced is printed as one note, at the manifest line of the package that
required it, naming the line that replaced it (`rootOverrides`,
`compiler/driver/package_graph.mdk:1659`):

```
proottie/app/../alpha/medaka.toml:6: note: dependency `gamma` of `alpha` (`proottie/app/../alpha/../gamma1`) is replaced by the root manifest's `gamma = "../gamma2"` (proottie/app/medaka.toml:7). [W-PACKAGE-OVERRIDE]
```

(`medaka check` of probe `proottie`.) A replaced line may be a git source, and the line
that replaces it a path, which is how to work on a dependency of a dependency: probe
`pgitoverride`, where `alpha` requires `json5` at a commit and `app` declares
`json5 = "../json5local"`:

```
pgitoverride/app/../alpha/medaka.toml:5: note: dependency `json5` of `alpha` (`git+https://example.invalid/someone/json5#3f2a9c1e5b7d00112233445566778899aabbccdd`) is replaced by the root manifest's `json5 = "../json5local"` (pgitoverride/app/medaka.toml:6). [W-PACKAGE-OVERRIDE]
```

The note is a warning with the code `W-PACKAGE-OVERRIDE` and does not change the exit
status. It is printed on stderr by `check`, `run` and `build` (once), carried in the
`check --json` and `build --json` envelopes as a diagnostic of kind `warning` on the
requiring package's `medaka.toml`, and published by the language server on that
manifest. `run --json` carries none, because its stderr is the envelope. `test`, `lint`
and the other verbs print no project warnings and print no note. A line the entry
manifest holds itself replaces nothing and gets no note. The line that was replaced is
not read for faults: an unfetched git line that the root replaces is not "not
fetched".

**I3. A name owns its namespace.** A dependency key may not be the name of a
top-level module or directory of the stdlib, of the package that declares it (the
directory of the declaring manifest), or of the root package (the directory of the
entry's manifest), whose modules are known by unprefixed ids as the stdlib's are.
The manifest is rejected, whichever file is the entry, at the manifest line:

```
./medaka.toml:6: dependency `crypto` has the name of a directory `crypto` of the stdlib, so `import crypto.x` could mean either, and a package named `crypto` cannot be declared here. To declare it, rename the package in ./../fakecrypto/medaka.toml and declare it under its new name. [R-PACKAGE-MANIFEST]
```

(probe `p5341a`.) The stdlib module spelling, for `list = "../mylist"` (probe `pbare`):

```
./medaka.toml:6: dependency `list` has the name of a module `list` of the stdlib, so `import list.x` could mean either, and a package named `list` cannot be declared here. To declare it, rename the package in ./../mylist/medaka.toml and declare it under its new name. [R-PACKAGE-MANIFEST]
```

The declaring package's own directory, for `lib = "../libdep"` beside a `lib/`
directory of the package (probe `p5341b`):

```
./medaka.toml:6: dependency `lib` has the name of the directory `./lib` of this package, so `import lib.x` could mean either, and a package named `lib` cannot be declared here. To declare it, rename the directory `./lib`, or rename the package in ./../libdep/medaka.toml and declare it under its new name. [R-PACKAGE-MANIFEST]
```

A top-level directory of the declaring package that is itself a package root (I5) is
not that package's directory, so it does not shadow the key. Two directories qualify:
one that the package's own line declares, so `sub = "./sub"` is accepted although `sub`
is a directory of the package (the layout of a workspace; the row `extent: a dependency
in a directory of its declaring package is accepted` of `test/cross_project_deps_test.mdk`,
which prints `sub-x`), and one that holds a `medaka.toml` of its own, so
`lib = "../libdep"` is accepted beside a `lib/` that is another package (probe `pworklib`,
which prints `libdep/x (the dependency)`: `import lib.x` reads the dependency, as the key
says). A directory a dependency line declares holds a manifest, as every dependency does,
so it is a package root. A plain directory is still refused, as in the `p5341b` message
above. A top-level `.mdk`
file is a module of the package, not a package root, and still shadows the key.

Only the declaring package's own lines and the manifests on disk decide which
directories qualify. The check runs before the graph of the load is decided, so a
directory that is a package root only because another package's line names it does not
qualify: with `beta` declaring `w = "../app/util"`, `alpha` may not declare
`util = "../utilpkg"` beside the plain directory `app/util` of the root package, and the
fault is the one above for the root package's directory (the same on `check`, `run` and
`build`; `app/util` holding a `medaka.toml` makes the same program load).

A name that a dependency declares and the root package also holds is refused the
same way, at the dependency's line, and the message names the root package (`test/cross_project_fixtures/graph/prootname`,
where `alpha` declares `util` and `app` has a `util/` directory):

```
./../alpha/medaka.toml:5: dependency `util` has the name of the directory `./util` of the root package `app`, so `import util.x` could mean either, and a package named `util` cannot be declared here. To declare it, rename the directory `./util`, or rename the package in ./../alpha/../utilpkg/medaka.toml and declare it under its new name. [R-PACKAGE-MANIFEST]
```

The check reads the package root, so the verdict is the same for every file run. A file `<name>.mdk` at the package root is the module
case, and the message names the file's path where the examples above say
`directory`.

An import under a declared name resolves in that package or fails; it never falls
through to a search root. With `gamma` declared and no `extra` in it (probe
`pfallthrough`, whose entry is `src/main.mdk`):

```
error: app/src/main.mdk:2:0: import `gamma.extra` in app/src/main.mdk: package `gamma` (app/../gamma) has no module `extra`. Its modules: `core`. [R-MODULE-LOAD]
  |
2 | import gamma.extra as X
  | ^
```

The list names at most twenty modules and then `and N more`. A bare import of a
package name is a different mistake and says so (`test/cross_project_fixtures/graph/pbareimport`):

```
error: app/main.mdk:1:0: import `gamma`: `gamma` is a package, not a module. Import one of its modules, for example `import gamma.core`. [R-MODULE-LOAD]
```

**A declared directory must exist.** A dependency whose directory is not on disk
is a manifest fault even when nothing imports it (probe `p5342c`):

```
app/medaka.toml:6: dependency `beta` names a directory that does not exist: `../nowhere` (as written), `app/../nowhere` (resolved). [R-PACKAGE-MANIFEST]
```

A directory that is missing under a name the entry manifest replaced is not a fault.

**I4. An import is judged on its own edge.** Each import is resolved, and judged,
before the walk asks whether its target was already loaded by another route, so the
verdict does not depend on which module was imported first. Probe `p5352` is
rejected in both import orders.

**I5. A file belongs to one package.** A package root is a directory that holds a
`medaka.toml`, the root of a dependency the load follows (a declared directory, or a
git source's cache entry), or the stdlib root. A file belongs to the package whose
root is nearest above it: the file lies under a root R, and no package root lies
between R and the file, on the way down or in the file's own directory. Directories are
compared by their real paths, so a symlink to the stdlib is the stdlib.

The package of an imported file is judged by its real path as well as by its spelling.
A link on the way to the file, or the file itself, can lead into another package's
directory; when the real path of the file lies in a package other than the one the
import was searched under, the import is the same fault as the spelling that passes
that package's root, in the same words, with the package's root written as the load
spells it. Probe `plinknested` (its row writes the link): `app/lnk` links to `sub/inner`
and `app/sub/` holds a manifest, so `import lnk.y` in `app` prints

```
error: main.mdk:1:0: import `lnk.y` in main.mdk: ./sub/inner/y.mdk belongs to package `sub` (./sub), not to `app`. Add `sub = "./sub"` under `[dependencies]` in ./medaka.toml. [R-MODULE-LOAD]
```

A link into the interior of a package that the importer declares is refused beside its
name, whichever spelling comes first (probe `plinkpkg`, where `app` declares `pkg` and
`dapp/link` links to `../pkg/inner`):

```
error: linkfirst.mdk:1:0: import `link.y` in linkfirst.mdk: ./../pkg/inner/y.mdk belongs to package `pkg` (./../pkg), not to `app`. `app` declares it as `pkg`: write `import pkg.inner.y`. [R-MODULE-LOAD]
```

A link into the stdlib's interior is the stdlib's (probe `plinkstd`, `app/cr` linked to
the stdlib's `crypto`: the fault ends "belongs to the stdlib, not to `app`. Write
`import crypto.sha256`."). A link to a directory that lies in no package of the load
keeps its spelling: the file is read, and its imports resolve, as the spelling says. The
entry file is judged by its real path too, but it is read in the package its real path
lies in and is not refused: see "The entry file and the other doors".

An import reaches a file only inside the package whose root it was searched under. The
search finds the first root under which the spelled file exists; when the file lies
past another package root, the import is a fault there, and later roots are not tried.
A declared name is searched the same way: `d.inner.y`, where `d` is declared and
`d/inner/` holds a manifest, is a fault at the import, and the fault is in the file
that wrote the import, a dependency's file included. Nothing is read in the wrong
package's context, so the file `import helper` finds from a nested package's module
is that package's `helper` and no other's.

The fault carries `R-MODULE-LOAD` and is located at the import. It names the file, the
package it belongs to with that package's root, and the importer's own package, and it
ends with a remedy of one of three kinds. Each text below is what `medaka check
main.mdk` prints, run in the directory beside the entry file, for the probe named beside it
(the fixtures are in `test/cross_project_fixtures/extent`). Paths are as the loader
spells them.

When the importer's package declares that root under a key, the directory spelling of
the same package is the fault, and the remedy names the declared one (probe `pvendorrev`:
`app` declares `gamma = "./vendor/gamma"`, and imports `vendor.gamma.core` and then
`gamma.core`):

```
error: main.mdk:1:0: import `vendor.gamma.core` in main.mdk: ./vendor/gamma/core.mdk belongs to package `gamma` (./vendor/gamma), not to `app`. `app` declares it as `gamma`: write `import gamma.core`. [R-MODULE-LOAD]
```

The import is a fault whichever of the two spellings comes first (probe `pvendortype`
puts the declared spelling first and prints the same text at line 2).

When the importer's package does not declare it, the remedy is the line to add (probe `pnestdirect`: `outer` imports `app.apponly`, and `outer/app/` holds a
`medaka.toml`):

```
error: main.mdk:1:0: import `app.apponly` in main.mdk: ./app/apponly.mdk belongs to package `app` (./app), not to `outer`. Add `app = "./app"` under `[dependencies]` in ./medaka.toml. [R-MODULE-LOAD]
```

The path is written from the importer's manifest, as I1's is, and the key is the
package's own `[package] name` (its directory's name when its manifest names none). The
line is offered only when that name is a key I3 accepts: one import segment that is the
name of no module or directory of the importer's package or of the stdlib, and no key the
importer's manifest declares already. `medaka add` writes the same key, so the line the
remedy suggests is the line `add` would write. A dependency is declared under its package's
own name, so no remedy offers a key other than it (see "The key is the package's name"). The fault
is the same from every importer: from a dependency's file
(probe `pdepnest`: `d` declares nothing, and `d/api.mdk` imports `inner.y` where
`d/inner/` is a package; the text is printed in `d`'s file, and the line to add is for
`d`'s manifest):

```
error: ../d/api.mdk:1:0: import `inner.y` in ./../d/api.mdk: ./../d/inner/y.mdk belongs to package `inner` (./../d/inner), not to `d`. Add `inner = "./inner"` under `[dependencies]` in ./../d/medaka.toml. [R-MODULE-LOAD]
```

and through a declared name (probe `pdepnestname`: `app` declares `d` and imports
`d.inner.y`; the line is for `app`'s manifest):

```
error: main.mdk:1:0: import `d.inner.y` in main.mdk: ./../d/inner/y.mdk belongs to package `inner` (./../d/inner), not to `app`. Add `inner = "../d/inner"` under `[dependencies]` in ./medaka.toml. [R-MODULE-LOAD]
```

When the package's name is no key (`my-app` is not one import segment, `let` is a
reserved word, `2d` starts with a digit, and `list`, `map` and `core` are modules of the
stdlib), no line is offered: the line with the name as its key would be refused by I3 and
by the key rule, and no other key is the package's name. The remedy says why and renames
the package in its own manifest. The extent row `extent: a package whose name is no
dependency key ...` runs each name; `my-app`, beside the entry:

```
error: main.mdk:1:0: import `inner.x` in main.mdk: ./inner/x.mdk belongs to package `my-app` (./inner), not to `app`. `my-app` cannot be the key of that line: a dependency name is one import segment. Rename the package `my-app` in ./inner/medaka.toml, then declare it under its new name. [R-MODULE-LOAD]
```

A nested package that has the importer's own name is a different package, and says so; its
name is a key the importer's manifest accepts, and the line is offered:

```
error: main.mdk:1:0: import `inner.x` in main.mdk: ./inner/x.mdk belongs to a different package that is also named `app` (./inner), not to the one that imports it. Add `app = "./inner"` under `[dependencies]` in ./medaka.toml, then write `import app.x`. [R-MODULE-LOAD]
```

The importer's own package, reached through a dependency on its parent (`outer/app/`
declares `outer = ".."` and imports `outer.app.helper`), is the importer's own, and the
remedy is the import that reaches it from there:

```
error: v2.mdk:1:0: import `outer.app.helper` in v2.mdk: ./../app/helper.mdk belongs to this package, `app` (./../app), which a dependency on its parent reaches. Write `import helper`. [R-MODULE-LOAD]
```

A dependency is a package, so its directory holds a manifest, and the fault of an
importer in a vendored dependency is the one of any manifest: the line is added there. With
`app` declaring `d = "./vendor/d"`, `d/api.mdk` importing `inner.y`, and `vendor/d/inner/`
a package (the extent row `extent: an importer in a dependency whose manifest declares
nothing gets the line added there`, run in `app/`):

```
error: vendor/d/api.mdk:1:0: import `inner.y` in ./vendor/d/api.mdk: ./vendor/d/inner/y.mdk belongs to package `inner` (./vendor/d/inner), not to `d`. Add `inner = "./inner"` under `[dependencies]` in ./vendor/d/medaka.toml. [R-MODULE-LOAD]
```

Adding that line to `vendor/d/medaka.toml` is enough, and the program loads and prints
`INNER-y`.

The remedy says "`d` declares it as `g`" only when the line in force for `g` is the
importer's own. When the entry manifest replaces it (I2), the remedy says so, and says why
the package's name is no key there: `d` declares `g` already. With `d` declaring
`g = "./inner"` and `app` declaring `g = "../g2"` (the extent row `extent: a root override
...`, run in `app/`):

```
error: ../d/api.mdk:1:0: import `inner.y` in ./../d/api.mdk: ./../d/inner/y.mdk belongs to package `g` (./../d/inner), not to `d`. `d` declares it as `g`, but `app` overrides `g` to `../g2`. `g` cannot be the key of that line: `g` is a key this manifest declares already. Rename the package `g` in ./../d/inner/medaka.toml, then declare it under its new name. [R-MODULE-LOAD]
```

The text names one way out. Where the key is taken by another line of the importer's own
manifest (not replaced by the root's), the text says the same, to rename this package;
renaming the package that other line declares is the other way out, and the text does not
say it.

A package in the package cache is a fetched, immutable copy, and no remedy names a path
into the cache or a file in it as the one to edit. A package inside the fetched copy of
a dependency `j5`, imported through `j5` (`import j5.inner.y`), is said to be "inside
the fetched copy of `j5` and ... reached through `j5`", and the decision is left to the
reader: depend on it from its own source, or use what `j5` offers. A fault in a fetched
package's own file says that the package "is a fetched, immutable copy, so its manifest
is not edited here", and names the line a commit of it would hold when the package's name
is a key (``use a commit of it whose `[dependencies]` hold `inner = "./inner"` ``); when it
is no key, the text says why, that the package is renamed in its own manifest, and that a
commit of the fetched copy declares it under its new name. The row `extent: the line an
importer inside a fetched copy is offered is one a commit of it holds` writes the line
into the copy and runs the program.

Probe `pnestdeps` is the same fault, for `import sub.m` where `app/sub/` is a package
that declares a dependency of its own. Probe `pnested` is the reverse direction:
`outer/app/` declares `outer = ".."` and `outer/api.mdk` imports `app.apponly`, a file of
the package that depends on `outer`; the fault is at `outer`'s import and the line to
add goes in `outer`'s manifest.

The root is the stdlib. A directory of the project that is a link to the stdlib is the
stdlib, and `import std.list` through it would read the stdlib's `list` under a second
spelling; it is refused, and the remedy is the stdlib's name (probe `pstdcross`, with
`app/std` a link to the stdlib directory; the fixture holds no link, and its row writes one):

```
error: main.mdk:1:0: import `std.list` in main.mdk: ./std/list.mdk belongs to the stdlib, not to `app`. Write `import list`. [R-MODULE-LOAD]
```

A nested package that nothing imports across is untouched. A file that is the entry of
its own package loads that package's modules as that package's: probe `pnestentry`,
`medaka run x.mdk` in `app/sub/` where `app/sub/` holds a manifest and `app/` does too,
prints `SUB-helper`, the `helper` of `app/sub/`, and not `APP-helper`. `medaka test` of a
`y_test.mdk` in such a directory runs against that package's own modules (the row `extent: a
test file inside a package nested in the project runs against that package's own modules`).
A dependency directory holds a manifest, so it is such a directory whether or not a load
declares it.

Every manifest fault of a load is reported, not the first; a fault at an import is
reported where the import is written.

### The entry file and the other doors

An entry file is the file a command line names. Every door into a load, whichever verb
names it (`check`, `run`, `build`, `medaka test`, `lint`, `doc`, and the language server),
derives the directory its package is found from with one function, `entryDirOf`
(`compiler/driver/package_graph.mdk:157`), and the texts below hold on each of them.
The texts are the output of the verb named in the comment line above each block, run in
the directory of the entry on the fixture of that comment, a tree of
`test/cross_project_fixtures/doors` (every link in it is a committed link).

**E1. An entry is read in the package its real path lies in.** When that package is not
the one its spelling lies in, the entry is read as the file at its real path: its project
root and every manifest fact (the dependencies, `[foreign-libraries]`,
`allow-internal`, `site-root`, `[lint] internal`, `[target]`) are the real package's, so
a privilege is never granted by the spelled package's manifest. In probe `e1`,
`app/lnk.mdk` links to `app/sub/x.mdk`; `app/` and `app/sub/` each hold a manifest and a
`helper.mdk`, and `x.mdk` imports `helper`. `lnk.mdk` is `sub`'s file, and `check`, `run`
and `build` print `sub`'s `helper`, as they do for `sub/x.mdk`:

<!-- fixture: doors/e1/app/lnk.mdk run 0 -->
```
SUB-helper
```

A link into a sibling project is read in that project (probe `e2`, `app/run.mdk` linked to
`other/main.mdk`):

<!-- fixture: doors/e2/app/run.mdk run 0 -->
```
OTHER-helper
```

A dependency of the real package is the entry's own dependency (probe `e8`: `app/d` is a
link to the directory `other/src`, and `other` declares `g`, which `app` does not):

<!-- fixture: doors/e8/app/d/main.mdk run 0 -->
```
G
```

**E2. A project reached through a link is one package.** When the real path and the
spelling lie in one package, nothing changes, byte for byte. Probe `e4` reaches a whole
project through the directory link `alias -> real/proj`, and prints what `real/proj` prints:

<!-- fixture: doors/e4/alias/main.mdk run 0 -->
```
PROJ-helper
```

<!-- fixture: doors/e4/real/proj/main.mdk run 0 -->
```
PROJ-helper
```

**E3. A real path in no package keeps its spelling.** For the entry, a package root is a
directory that holds a `medaka.toml`, or the stdlib directory: the graph is not decided
before the entry is. A real path
that lies under no package root, one that cannot be resolved (a dangling link, a link
loop) and one whose two package roots are one directory keep the spelling. Probe `e5`:
`app/m.mdk` links to `loose/m.mdk`, outside any package, and is read in `app`:

<!-- fixture: doors/e5/app/m.mdk run 0 -->
```
APP-helper
```

**E4. A link into the stdlib is the stdlib's file.** Its imports are the stdlib's, not the
project's: probe `e6` links `app/hm.mdk` to `stdlib/hash_map.mdk`, and `app/list.mdk`
beside it does not answer that file's `import list`. `check` accepts it, and `run` and
`build` say what they say of any file with no `main`:

<!-- fixture: doors/e6/app/hm.mdk run 1 -->
```
error: hm.mdk: no `main` in this file; add `main = ...` [W-MAIN-MISSING]
```

**E5. Spelling.** The paths of a re-rooted entry's package are spelled relative to the
working directory when the entry was spelled relative, and absolute otherwise, as every
path is "as the loader spells them". Every verb's diagnostic names the path that reaches
the real file, for a parse error, a load error and a type error, whether or not the entry
imports a module. Under `--json`, the `file` of an entry that imports nothing is the path as it was
typed.
Probe `e10`: `app/lnk_load.mdk` links to `app/sub/load.mdk`, which imports a module that
does not exist, `app/lnk_type.mdk` links to `app/sub/typ.mdk`, which imports `helper`
and has a type error, `app/lnk_alone.mdk` links to `app/sub/alone.mdk`, which imports
nothing and has a type error, and `app/lnk_unparsed.mdk` links to `app/sub/unparsed.mdk`,
which does not parse. The first line of each, the first up to the list of modules:

<!-- fixture: doors/e10/app/lnk_load.mdk check 1 -->
```
error: sub/load.mdk:1:0: unknown module: nosuch; available modules:
```

<!-- fixture: doors/e10/app/lnk_type.mdk check 1 -->
```
error: sub/typ.mdk:3:7: type mismatch: Int vs String [T-TYPE-MISMATCH]
```

<!-- fixture: doors/e10/app/lnk_alone.mdk check 1 -->
```
error: sub/alone.mdk:2:7: type mismatch: Int vs String [T-TYPE-MISMATCH]
```

<!-- fixture: doors/e10/app/lnk_alone.mdk run 1 -->
```
error: sub/alone.mdk:2:7: type mismatch: Int vs String [T-TYPE-MISMATCH]
```

<!-- fixture: doors/e10/app/lnk_alone.mdk build 1 -->
```
error: sub/alone.mdk:2:7: type mismatch: Int vs String [T-TYPE-MISMATCH]
```

<!-- fixture: doors/e10/app/lnk_alone.mdk check-policy 1 -->
```
error: sub/alone.mdk:2:7: type mismatch: Int vs String [T-TYPE-MISMATCH]
```

<!-- fixture: doors/e10/app/lnk_unparsed.mdk check 1 -->
```
error: sub/unparsed.mdk:2:9: unexpected `)` [P-PARSE]
```

<!-- fixture: doors/e10/app/lnk_unparsed.mdk run 1 -->
```
error: sub/unparsed.mdk:2:9: unexpected `)` [P-PARSE]
```

<!-- fixture: doors/e10/app/lnk_unparsed.mdk build 1 -->
```
error: sub/unparsed.mdk:2:9: unexpected `)` [P-PARSE]
```

<!-- fixture: doors/e10/app/lnk_unparsed.mdk check-policy 1 -->
```
error: sub/unparsed.mdk:2:9: unexpected `)` [P-PARSE]
```

<!-- fixture: doors/e10/app/lnk_unparsed.mdk test 1 -->
```
error: sub/unparsed.mdk:2:9: unexpected `)` [P-PARSE]
```

What is named after the command keeps the user's spelling: `medaka build lnk.mdk` writes
`lnk`. With `other/medaka.toml` of probe `e8`
naming a directory `../gx` that does not exist, `check d/main.mdk` run in `app/` prints
`../other/medaka.toml:5: dependency `g` names a directory that does not exist: `../gx` (as written), `../other/../gx` (resolved).`,
and `check` of the absolute path prints the same line with the absolute path of that
manifest.

**D1. `medaka test` words a load fault as `check` does.** An exempt test target is a file
that declares `test` blocks and no doctests, and `medaka test` does not typecheck it
(the native build does). It is not exempt from a load fault: a package fault, an import
fault or an unknown module is printed as `check` prints it, after the line "name error in
<file>; `medaka test` requires its names to resolve, as `medaka check` reports:" (a parse
failure is printed as `check` prints it, with no such line), the exit code is 1, and no
native probe runs, so no message names a scratch project. Probe `t1`: `app` declares `a`, whose `und_test.mdk` imports `b.x`, a dependency
of `a` that `app` does not declare:

<!-- fixture: doors/t1/app/und_test.mdk test 1 -->
```
error: und_test.mdk:1:0: import `b.x` in und_test.mdk: `b` is a dependency of `a` (declared at ./../a/medaka.toml:5); `app` does not declare it. Add `b = "../b"` under `[dependencies]` in ./medaka.toml. [R-MODULE-LOAD]
  |
1 | import b.x as B
  | ^
```

An unknown module in such a file (probe `m2`) is printed as `unknown module: nosuch.mod;`
with the file the project does not have, and a file of another package
(probe `t2`) as the `belongs to package` fault of I5. `medaka mcp`'s `medaka_test` returns
the same diagnostic (`typeError`, with the code `R-MODULE-LOAD`) for such a target.

`medaka test` of any file judges the file's package graph first (PK73), before the profile,
the tools or any engine, whether the file declares no tests, doctests, `test` blocks or
properties. A fault of the graph (a manifest line that is refused, a key that is not read, a
`[target]` that cannot be read, a manifest that cannot be read) is printed as `check` prints
it, every fault in the graph's order, alone: no
`name error in` or `type error in` header, no doctest `ERROR` and no property `FAILED`, and the
exit code is 1. For a project whose `medaka.toml` holds `site-root = 5` on line 3,
`medaka test main.mdk` (no tests), `t_test.mdk`, `d.mdk` (a doctest) and `p.mdk` (a property)
each print ``./medaka.toml:3: `site-root` is not a string; write a directory, such as `site-root = ".."` ``
and nothing else. A manifest with two faults prints both, as `check` does, with the
`[target]` fault spelled as the graph spells it: ``./medaka.toml:3: the line `x = junk` is not read (unsupported value for key 'x': junk (expected a quoted string, a string array, an integer, or true/false)). Write it as `key = "value"`, an integer, `true`, `false` or an array of strings, on one line.``
and then ``./medaka.toml:6: unknown target `nope` (known: llvm/native-posix, eval/run, wasmgc/node, wasmgc/browser-worker, wasmgc/edge, wasmgc/wasi-p2, native, wasm)``.

`medaka test` also judges internal-only externs as `check` does without `--allow-internal`
(PK68), once the graph is clean. The stdlib's modules are trusted, and so are the entry project's
own modules when its manifest says `allow-internal = true`; a dependency's modules never are,
whatever its manifest or the root's says. A refusal is printed as `check` prints it, under the
same header line as a load fault, the exit code is 1, and no engine runs, on the native and `vm` engines alike.
The remedy is the one for the refused module's class (`TrustClass`,
`compiler/frontend/resolve.mdk`), and none names a flag. Probe `t3` (no grant; `t_test.mdk`
calls `arrayGetUnsafe`) prints
``name error in t_test.mdk; `medaka test` requires its names to resolve, as `medaka check` reports:``
and then ``error: t_test.mdk:3:35: `arrayGetUnsafe` is an internal-only primitive and cannot be used outside the standard library; add `allow-internal = true` to the project's `medaka.toml` ``
with the source line: a project that does not grant says to add the key to its own `medaka.toml`.
Probe `t4`, where a dependency calls it (both manifests grant), prints the same header and then
``error: ../dep/lib/u.mdk:3:10: `arrayGetUnsafe` is an internal-only primitive and cannot be used outside the standard library; a dependency's module is never allowed an internal primitive, whatever its own `medaka.toml` says``
with the dependency's file and its source line: a dependency's module is never allowed one, so
its remedy is not a key. A test file in no project, one with no `medaka.toml` at or above its
directory, prints ``error: t_test.mdk:3:35: `arrayGetUnsafe` is an internal-only primitive and cannot be used outside the standard library; add a `medaka.toml` with `allow-internal = true` next to the file``,
as `check` does. A doctest example is judged by the trust of its
module: in a project that does not grant, an example of `lib.mdk` that calls `arrayGetUnsafe`
is an `ERROR` example (``name error: `arrayGetUnsafe` is an internal-only primitive ...``), and in
a project that grants, it passes. `medaka test` takes no `--allow-internal` flag
(`medaka test: unrecognized flag '--allow-internal' (known: --native, --json, --engines,
--filter, --seed, --cases, --eval-worker)`); a project that needs the privilege grants it in
its manifest, which the first remedy names. A module's own top-level definition spelled like an internal extern shadows it,
as on every verb (`docs/spec/SHADOW-SEMANTICS.md` L2): a test file that defines
`arrayGetUnsafe () = 99` and calls it passes, and `check` accepts it. An own `extern` of that
spelling binds the primitive itself and stays guarded.

A program read for the claim its rows make is not asked for its own grant. `medaka run --policy`,
`medaka test --policy`, `medaka manifest` and `medaka check-policy` trust the stdlib's modules
alone (`heldTrust`, `compiler/driver/module_trust.mdk`): the project's `allow-internal = true` is not
read, since an internal primitive performs what no row records. The refusal is `check`'s, with
the remedy ``…; a program held to a policy or read for its manifest is never allowed one by its own `medaka.toml` ``.
`--allow-internal` on `medaka run` still lifts the guard under a policy: that is the host's word,
not the program's.

**D2. `lint` and `doc` word a package fault as `check` does.** When the package graph of
the project of a linted or documented file has a fault, each fault is printed as `check`
prints it and the verb exits 1: a manifest line that is refused, a dependency directory
that does not exist, a git source that is not fetched. Neither verb reads anything past
the fault. Probe `g2` is a file that imports nothing, in a project whose `x` is a
directory that does not exist:

<!-- fixture: doors/g2/app/main.mdk lint 1 -->
```
./medaka.toml:5: dependency `x` names a directory that does not exist: `../nonexist` (as written), `./../nonexist` (resolved). [R-PACKAGE-MANIFEST]
```

<!-- fixture: doors/g2/app/main.mdk doc 1 -->
```
./medaka.toml:5: dependency `x` names a directory that does not exist: `../nonexist` (as written), `./../nonexist` (resolved). [R-PACKAGE-MANIFEST]
```

`medaka mcp`'s `medaka_check` returns the same diagnostic, code `R-PACKAGE-MANIFEST`, with
`isError:true`, and with `lint` adds no style findings to it. Files of several faulty
projects give one diagnostic per project in `lint --json`, each filed under its own
manifest; a faulty project refuses the whole invocation, so the files of the clean projects in the same run are not
linted.

### Codes

A manifest fault (two roots, a shadowing name, a missing directory, and each fault
of "Faults of a source") carries the diagnostic code `R-PACKAGE-MANIFEST` and is
located at the manifest line in the message, with no source span in `check --json`. A fault at an import (a package
without the module, an undeclared package, a bare package import, a file of another
package: I5) carries
`R-MODULE-LOAD`, located at the import, which for an import in a dependency is
that dependency's file. The note of a replaced requirement (I2) carries the warning
code `W-PACKAGE-OVERRIDE`. All three are in `compiler/support/diag_codes.mdk`. The
language server publishes each manifest fault on the manifest, at the line of the fault,
and also, at the start of the document, on the document whose load it failed.
An `R-MODULE-LOAD` raised in a dependency's module is published on that module and
also on the document whose load it failed, wherever the dependency's directory lies,
under the project directory included. A module is a dependency's when the package graph
holds it in a package other than the root's, not by a path prefix; a fault in another
module of the root's own package is published on that module only.

A `[target]` that cannot be read (no `profile`, a `profile` that is not a string or
holds a control character, a profile name the table does not know), a key whose value its
reader refuses ("Sections and keys": `[package] name`, `site-root`, a `[foreign-libraries]`
name or value, `allow-internal`, `[lint] internal`) and a manifest that cannot be read are
manifest faults too: `R-PACKAGE-MANIFEST`, located at the line in the message, on `check`,
`check --json` (one document, `"range":null`), `run`, `build`, `lint`, `doc`, `medaka test`
and the MCP tools that report package faults. For a manifest that cannot be read at all the
message is `<manifest>: cannot read the manifest: <why>`, with no line, for the root's
manifest and for a dependency's. Such a fault is not an `R-MODULE-LOAD` and has no code of
its own.

What the language server shows, whether or not the open file imports anything:

- Every open file is judged with its project's package graph, so a manifest fault is
  published for a file that imports nothing as it is for one that does.
- A fault of the graph (a key fault and a `[target]` fault among them) is shown on the
  manifest, at its line, and, at the start of the open document, on the document. A
  document that does not parse is judged with the graph too, and its parse error stays
  its own.
- A document shows its own analysis. A file that is not open shows, for each question
  asked of it, the most recent judgement that stated it: its diagnostics as a module,
  the package graph's judgement of it as a manifest (its faults, or the notes of the
  requirements the root manifest replaced), and the faults of the keys only the root's
  own manifest is judged for (`site-root`, `[target]`, `allow-internal`, `[lint] internal`).
  Every analysis, on every path, states each manifest its graph judgement read, `[]` when
  clean; that holds for a document that does not parse and for a file with no import. The
  faults of the root-only keys are a question of their own, stated only by the project whose
  root manifest it is, so a dependency's graph never clears them. So a manifest fault fixed
  on disk is cleared (published as `[]`) when any analysis that judges the graph holding
  that manifest runs again, whichever project or open file it is for, with two
  qualifiers: the faults of the root-only keys clear at their own project's next analysis,
  and a fault the root's graph decides (a dependency named twice, an override note) clears
  once every project that stated it has re-analysed or stopped reading the manifest. A
  manifest two projects depend on shows one copy of a fault that does not depend on the
  root, the latest, and, for one that does, the union of each project's latest statement.
  A manifest restated clean is
  published only when what its URI shows changed. A document's own copy is cleared when that
  document is analysed again. A closed document's analysis is no longer shown for any file.
  A module an open document stops importing, or that a closed document read, shows what the
  other open documents that read it last stated, and is cleared only when none does; at the
  close, each URI but the closed document's own whose diagnostics that changes is
  published. When the closed document's buffer is not the file's text on disk, or the file
  is not on disk, or the readers of the file read another text once it is closed (the
  newest open buffer of the file, else the disk, before the close and after it), every
  other open document whose last analysis read the file is then analysed again in the same
  step, the most recently edited first, so what each states of the file and of itself is
  read from the file's newest remaining open buffer, else from the disk; the close of a
  buffer equal to the disk text, after which the readers read the same text, analyses
  nothing again. A `didChange` or a `didOpen` whose text differs from what the open
  readers of the file read (the newest open buffer of the file, else the disk) analyses, in
  the same message and after the document's own analysis, every other open document whose
  last analysis read the file, the most recently edited first, so a fault an edit causes in
  a reader, or clears there, is published in the step of the edit; a change or an open to
  the text the readers already read analyses nothing again. On an edit or an
  open another open URI of the same file is not a reader, since it reads its own buffer
  first. A `didClose` of a URI that is not open analyses nothing; the close keeps the
  readers above, so an open URI of the closed file's own file is still one. Every reader is
  analysed in the message that changed the file, with no deferral and no timer, so the
  time of an edit grows with the number of open readers, one analysis each. A project that stops reading a manifest, or that an open document has left once
  its directory holds no manifest, takes its statement back, and the file shows what the owners that still read it state
  (the latest of each owner, and for a fault the root's graph decides every owner's). The notes of replaced requirements stay on their
  manifest when the module walk then fails.
- A file the client has open is named by the URI the client opened it under (decoded,
  so `%20` is a space); every other file is named by its real path, links resolved, so
  no published URI holds a `..` and a dependency reached through a directory link is
  named at the link's target. When a file's URI changes because it was opened under
  another spelling, the URI it was published under is cleared in that step; when it is
  closed, the URI it was open under is cleared the next time the file is published. A
  file whose real path cannot be found (a dependency's `medaka.toml` that is a dangling
  link) is named by its directory's real path and its own name, so no published URI holds
  a `..` for it either. A location the server answers (definition, references) names a
  file as the publisher does: an open document by the URI it was opened under, any other
  file by its real path.
- An open buffer is read by every analysis and every request of its file, whatever URI
  spells the path: a directory link and the real path, a raw and an encoded spelling,
  are one file. When two URIs hold one file, the analysed document's own buffer is read,
  else the buffer opened or changed most recently.
- A `file:` URI with an empty or a `localhost` authority names the path after it
  (`file:///p` and `file://localhost/p` both name `/p`); any other URI (another scheme,
  another host) names no local file. The path ends at the URI's first `?` or `#`: a
  query and a fragment are not part of it (`file:///p?x=1` and `file:///p#L3` name
  `/p`), and the URI is published as the client spelled it. A document with such a URI
  is judged in no project: no package graph is built for it, no manifest fault is
  published for it, and its imports are the stdlib's, so an import the stdlib does not
  hold is `R-MODULE-LOAD` `unknown module: <name>; available modules: …`, as on `check`.
  It is published under the URI it was opened with. A path given to an MCP tool is a
  path, not a URI, and keeps every character (`h#q/u.mdk` names a file in a directory
  `h#q`).
- Every diagnostic the language server publishes has a range. A located diagnostic whose
  location does not fit the text it is measured against is shown over the whole text, and a
  fix any of whose locations does not fit is left out of the diagnostic.
- The editor places every manifest fault at its line on the manifest's URI, 0-based and
  at column 0: a fault on line 5 is at `4:0`. That holds for a refused line, a key fault,
  a `[target]` fault, a missing dependency, a dependency under another key than its
  package's name or with no manifest or no name, and a fault in a dependency's manifest,
  which is published on that manifest; a fault of two sites (two roots) is published once at
  each of its manifests' lines; a fault with no line, a manifest that cannot be read, is
  at `0:0`. The message carries the manifest line as `check` prints it, and the copy on
  the open document stays at `0:0`.
- The editor refuses an internal-only extern as `check` does, with the same remedy and no
  flag, as the language server takes none. The modules of the stdlib are trusted, and so are
  the entry project's own modules when its manifest grants `allow-internal = true`; a
  dependency's modules never are, whatever its manifest or the root's says, and the refusal
  is published on the dependency's file. The text is the one for the module's class
  (`TrustClass`, `compiler/frontend/resolve.mdk`), as on `check`: a project that does not
  grant, and uses `arrayGetUnsafe`, is published `R-INTERNAL-EXTERN` at the extern (`0:16`
  for `main = println (arrayGetUnsafe 0 …)`) with ``…cannot be used outside the standard library; add `allow-internal = true` to the project's `medaka.toml` ``;
  a dependency's module with ``…; a dependency's module is never allowed an internal primitive, whatever its own `medaka.toml` says``;
  a file in no project with ``…; add a `medaka.toml` with `allow-internal = true` next to the file``;
  a document with no file, or a text given to MCP, with ``…; a program text with no file is never allowed an internal primitive``.
  A grant that is itself a fault (`allow-internal = "true"`) grants nothing, so both the fault
  and the refusal are published. Hover and the MCP query tools (`medaka_explain`) stay
  unguarded: they answer for the name whether or not it may be used.

Not covered: re-analysing the other open documents of a project when one analysis sees
the manifest change (a document keeps the copy it was last analysed with),
clearing a closed document's own diagnostics at the close (they are cleared the next time the file is published),
clearing a fault the root's graph decides for a project whose documents are all closed (the project cannot restate, so its statement stays until one of its documents is analysed again),
and clearing a manifest deleted while the server was down (the first analysis of a document the server has not analysed before remembers no previous project, so it takes none back; a document closed and reopened keeps its project).

### The key is the package's name

A dependency is a package, and a package has one name in every build: the `[package] name`
of the manifest in the directory the line names. Two rules follow (design PK3 and P1), and
a dependency line that breaks either is a manifest fault, `R-PACKAGE-MANIFEST`, at its line:
the key is the package's name, and the directory holds a manifest that states it. There is
no syntax to import a package under another name.

Every door that reads the graph prints the fault and exits 1: `check`, `check --json` (one
document filed under the manifest, `"range":null`), `run`, `build`, `test`, `lint`, `doc`
and `repl`, which stops on it. `medaka fetch` fetches the entries a git line names, then
prints it. The language server publishes it on the manifest's URI at the line and a copy on
the open document, and MCP `medaka_check` answers it as an error result.
Each block below is what `medaka check main.mdk` prints in the project's directory, `app`;
the page writes `<cache>` for the package cache and `<stdlib>` for the stdlib's directory.

**The key.** `g = "../gamma"`, where the manifest of `../gamma` names the package `gamma`, is
refused, and the fault names the line to write:

<!-- fixture: keys/alias -->
```
./medaka.toml:5: dependency `g` is the package `gamma` (./../gamma), and a dependency is declared under its package's own name. Write `gamma = "../gamma"`, then import it as `gamma.<module>`. [R-PACKAGE-MANIFEST]
```

With that line and `import gamma.core` the project loads. A key that differs from the name
only by case (`Gamma` for `gamma`) is the same fault, and so is a key in a dependency's
manifest, at that manifest's line.

A name that cannot be a key is never offered as one. It is not one import segment, or is a
reserved word, or is the name of a module of the stdlib or of a directory the key would
shadow (I3). The fault says why, offers no line, and asks for the package to be renamed in
its own manifest:

<!-- fixture: keys/not-a-key -->
```
./medaka.toml:5: dependency `my_app` is the package `my-app` (./../gamma), and a dependency is declared under its package's own name, which `my-app` cannot be: a dependency name is one import segment. Rename the package in ./../gamma/medaka.toml, then declare it under its new name. [R-PACKAGE-MANIFEST]
```

<!-- fixture: keys/reserved-word -->
```
./medaka.toml:5: dependency `lett` is the package `let` (./../gamma), and a dependency is declared under its package's own name, which `let` cannot be: `let` is a reserved word of the language, so `import let.x` cannot be written. Rename the package in ./../gamma/medaka.toml, then declare it under its new name. [R-PACKAGE-MANIFEST]
```

Once the package is named `my_app` in its manifest and declared under that name, the project
loads.

**Where the fault is judged.** A line is judged when the graph follows it: its directory
exists and its manifest is read, the entry manifest's line for that key does not replace it
(I2), and its name is not required at two directories (I2's fault, which stands alone). A
line with a fault of its own keeps that fault alone: a directory that does not exist, a
manifest that cannot be read, a `name` that is not a string. A key that is not the name
has no second fault: no shadowing fault is printed beside it. Every fault of a load is
printed, in the order of their lines.

**One directory under two keys** is two faults, one at each line. With `app` declaring the
package `shared` as `sh`, and `mid`, which `app` declares, declaring it as `core2`:

<!-- fixture: keys/twonames -->
```
./medaka.toml:5: dependency `sh` is the package `shared` (./../shared), and a dependency is declared under its package's own name. Write `shared = "../shared"`, then import it as `shared.<module>`. [R-PACKAGE-MANIFEST]
./../mid/medaka.toml:5: dependency `core2` is the package `shared` (./../mid/../shared), and a dependency is declared under its package's own name. Write `shared = "../shared"`, then import it as `shared.<module>`. [R-PACKAGE-MANIFEST]
```

The fixture `test/cross_project_fixtures/twonames` is the program that loads: `app` and `mid`
both declare the directory as `shared`, `mid` spelling its path `../mid/../shared`. The two
spellings are one directory and one package (I2), the module loads once, and `run` prints
`bump 1 = 2` and `helperVal = 101`.

**A git line** is judged against the manifest of its cache entry. `medaka fetch` fetches an
entry whatever its key is, then prints the fault it reads there and exits 1; the entry stays
in the cache, and `check` after it prints the same fault. A fetched copy is not edited, so a
name that cannot be a key asks for another commit of it:

<!-- fixture: keys/git -->
```
./medaka.toml:5: dependency `j` is the package `json5` (<cache>/pkg/json5/3f2a9c1e5b7d00112233445566778899aabbccdd), and a dependency is declared under its package's own name. Write `json5 = "git+https://example.invalid/someone/json5#3f2a9c1e5b7d00112233445566778899aabbccdd"`, then import it as `json5.<module>`. [R-PACKAGE-MANIFEST]
```

<!-- fixture: keys/git-not-a-key -->
```
./medaka.toml:5: dependency `j` is the package `my-lib` (<cache>/pkg/my-lib/3f2a9c1e5b7d00112233445566778899aabbccdd), and a dependency is declared under its package's own name, which `my-lib` cannot be: a dependency name is one import segment. Use a commit of it whose `[package] name` is a name a dependency can have, then declare it under that name. [R-PACKAGE-MANIFEST]
```

**A dependency is a package.** The directory a line names holds a `medaka.toml`, and the
manifest holds `[package]` with a `name` the reader reads. Neither is required of the entry's
own package, which may have no manifest, or one that names nothing. Without a manifest, and
with a manifest that names nothing:

<!-- fixture: keys/no-manifest -->
```
./medaka.toml:5: dependency `gamma` (./../gamma) has no medaka.toml, and a dependency is a package: a directory whose medaka.toml names it. Create ./../gamma/medaka.toml with `[package]` and `name = "gamma"`. [R-PACKAGE-MANIFEST]
```

<!-- fixture: keys/no-name -->
```
./medaka.toml:5: dependency `gamma` (./../gamma) has a medaka.toml with no `[package] name` the reader reads, and a dependency is a package: a directory whose medaka.toml names it. Add `name = "gamma"` under `[package]` in ./../gamma/medaka.toml. [R-PACKAGE-MANIFEST]
```

For a git line the text asks for another commit instead of an edit:

<!-- fixture: keys/git-no-manifest -->
```
./medaka.toml:5: dependency `json5` (<cache>/pkg/json5/3f2a9c1e5b7d00112233445566778899aabbccdd) has no medaka.toml, and a dependency is a package: a directory whose medaka.toml names it. Use a commit of it whose medaka.toml has `[package]` and `name = "json5"`. [R-PACKAGE-MANIFEST]
```

A manifest the reader cannot read, or whose `name` is not a string, keeps its own fault alone.
A manifest with a line the reader refuses is faulted for that line, and a name it does not
state is not said until the line is mended.

A line that names the stdlib's own directory is refused in its own words, whatever its key:
the stdlib's modules are imported by their own names.

<!-- fixture: keys/stdlib -->
```
./medaka.toml:5: dependency `s` names the stdlib (<stdlib>), which is not a dependency: its modules are imported by their own names, such as `import list`. Remove the line. [R-PACKAGE-MANIFEST]
```

The extent of a file no longer depends on the load. A directory that holds a manifest is a
package root (I5), and every dependency directory holds one, so a dependency directory
bounds a package whether or not the load declares it.

**In the editor,** the fault is the entry's graph's (PK81), so it is stated per project. With
`app` declaring `alpha`, and `g` as another package than the one `alpha` declares as `g`, the
entry's line replaces `alpha`'s: `app`'s graph has no fault there, and `alpha`'s own does.
Opening a file of `alpha` states the fault on `alpha/medaka.toml`, and the analysis of `app`
that follows does not clear it. It stays, as every fault the entry's graph decides does, until
a document of `alpha` is analysed again after all of them are closed (see "Not covered").

**`[package] version` is not read** when a dependency is resolved. A dependency is a path or
one commit; there are no version ranges, no solver and no lockfile.

## `[foreign-libraries]`

```toml
[foreign-libraries]
m = ""
mylib = "vendor/lib"
```

The key is the linker's library name, the `<name>` of `-l<name>`; the value is an
optional search directory (`-L`), relative to the directory of the root manifest unless
absolute, and `""` means wherever the linker already looks (`readForeignLibs`,
`compiler/driver/link_libraries.mdk:151`, over `foreignLibrariesOf`, `compiler/driver/manifest_keys.mdk:217`). The keys are the lines of
the section `foreign-libraries`, read from the reader's lines, so a blank line and a
`#` line are no key; the section ends at the next header. A name that is not a TOML bare
key is written in quotes: `"stdc++" = ""` declares the library `stdc++` (see "What the
reader accepts"). A name that holds a `.` cannot be declared.

### Whose libraries, whose directories

The libraries of a native `medaka build` are the libraries declared by every package of
the build's graph: the root, and each package its `[dependencies]` reach, directly or
through another dependency, whether or not a module of that package is imported
(`linkPlanOf`, `compiler/driver/link_libraries.mdk:89`; design PK45). A dependency that
is declared and never imported still contributes its libraries, and a package with no
manifest contributes none. The link line carries one `-l<name>` per name, at its first
place: the root's lines in order, then each dependency's in the order the graph reaches
them: nearest the root first, and packages at one distance in the order of their canonical
paths (PK47).

Each library of the link is an `FFI` element of the program's capability manifest:
`medaka manifest` prints `FFI = "c/<name>"` for it and `check-policy` asks the policy for
it, whether or not a row of the program names the library, and both name the manifest line
that declared it ([`EFFECTS-SEMANTICS.md`](EFFECTS-SEMANTICS.md) §7, "Linked libraries").
A dependency cannot add a library to a program without the program's manifest saying so.

The libraries of a native `medaka test` of a target are those of `medaka build` for the same
target: the packages of the target's graph, the root's directories (PK69). A test, doctest or
property is built as a probe, and a build failure of a probe names the target the user gave,
not the scratch project the probe was built in (PK71). The probe holds the target's source
line for line, so a position in it is the target's, `t_test.mdk:3:7`. A position in the
probe's own copy of a test, a property or a doctest example names the target's line of it,
`t_test.mdk:6 (in the doctest there, reprinted at 21:17 of the generated probe)`; one in the
rest of the code the probe generates is printed as the probe's, `t_test.mdk (in the generated
probe, 12:18)`. A diagnostic at a position of generated code echoes no source line (see "Order, and one limit").

A search directory is the root manifest's alone. A dependency contributes the names it
declares and no directory: the value of its line is not searched, because it would name
either a binary inside a package or a place on its author's disk, and a path dependency
and a git dependency are to link alike. When the root declares a name, the root's line
decides it for every package, whatever a dependency wrote for the same name (PK46).

A library that the linker does not find is an error of `build`, reported before anything
is compiled. It names the library, where it was searched, the manifest and line that
declared it when a dependency did, and the line to write in the root manifest. In the
example (`dep`, a path dependency beside `app`, declares `twice = "vendor"`, holds
`vendor/libtwice.a`, and the root declares nothing; the command is `medaka build
main.mdk -o app.bin` in `app`) the directory `vendor` of `dep` is not searched, and the
error says which root line would search it. The comment above each block in this section
names a tree of `test/cross_project_fixtures/libraries/` and the exit code of its build;
the `docs:` row of `test/cross_project_deps_test.mdk` copies the tree to a scratch
directory, makes `libtwice.a` from `libraries/twice.c` where the text says it is, builds
there, and fails when a block is not in the output:

<!-- fixture: libraries/not-found 1 -->
```
error [B-FFI-LIB-NOT-FOUND]: foreign library `twice` not found in the linker's default search path; it is declared at ./../dep/medaka.toml:5, whose directory is not searched; write `twice = "../dep/vendor"` under [foreign-libraries] in ./medaka.toml
```

When several packages declare the name, the error names the line that decided and then
every other line that declares it, each with its manifest, its line and the directory it
wrote (none when it wrote `""`), so that a reader whose archive is under another
declaration can choose that one (design PK65). Here `app` depends on `p` and `q`, each
declaring `twice = "vendor"`, and the archive is in `q/vendor`; the line of `p`, the
nearer in the order above, is the deciding one:

<!-- fixture: libraries/not-found-also 1 -->
```
error [B-FFI-LIB-NOT-FOUND]: foreign library `twice` not found in the linker's default search path; it is declared at ./../p/medaka.toml:5, whose directory is not searched; write `twice = "../p/vendor"` under [foreign-libraries] in ./medaka.toml; it is also declared at ./../q/medaka.toml:5 (`vendor`)
```

The line to write is the dependency's directory spelled from the root project. For a
dependency whose line holds no directory (`twice = ""`), for a package fetched into
the package cache, whose tree is not the user's to point into, and for a directory whose
spelling holds a control character (which the reader would refuse in the line that
named it), the error asks for a directory of the user's own instead, such as
`twice = "vendor/lib"`; a library the root declares names the root manifest, and then each dependency line that declares it, as above. With that root line added (the `root-line` tree:
`twice = "../dep/vendor"` under `[foreign-libraries]` in `app`'s manifest) the same
library is found. The build prints one line, the program prints `42`, and no note is
printed:

<!-- fixture: libraries/root-line 0 -->
```
built main.mdk -> app.bin
```

A dependency's non-empty directory that the root does not replace draws one note, before
`built …`, and the build goes on when the library is found some other way. Here `dep`
declares `twice = "vendor"`, `vendor` holds nothing, and `libtwice.a` is on the linker's
search path (`LIBRARY_PATH` names its directory); the program prints `42`. One note says
the directory is not searched and which root line would search it:

<!-- fixture: libraries/unused-dir 0 -->
```
./../dep/medaka.toml:5: note: the directory `vendor` of the foreign library `twice` is not searched: a dependency's `[foreign-libraries]` gives library names, and the root manifest gives directories. To link from it, write `twice = "../dep/vendor"` under [foreign-libraries] in ./medaka.toml. [W-FFI-LIB-DIR-UNUSED]
```

The note is `W-FFI-LIB-DIR-UNUSED` and the error is `B-FFI-LIB-NOT-FOUND`; under
`build --json` the note is a warning diagnostic carrying that code and the error is the
`R-BUILD-FAILED` diagnostic carrying its text.

### A value that is not a string

A value is a string, the string `toml.parse` decodes, and a comment after it is cut. So
`m = "" # libm` is the library `m` with no search directory, and
`mylib = "vendor/lib" # mine` is `mylib` with the directory `<root>/vendor/lib`. A value
that is not a double-quoted string is not accepted here either: an unquoted `m = vendor`
is a refused line, a manifest fault at its line (see "Unknown content"), and a value of
another type that is a form the reader reads, `m = 5`, is a manifest fault at its line
too, on every verb that loads the project (`check`, `run` and `lint` as well as `build`),
before anything is compiled. `build` prints:

<!-- fixture: libraries/not-a-string 1 -->
```
./medaka.toml:5: `m` is not a string; write a search directory, such as `m = "vendor/lib"`, or `""` for none [R-PACKAGE-MANIFEST]
```

Every package's section is read the same way, so a dependency's value that is not a
string, or a name or a value that holds a control character once its escapes are
decoded (`"a\u000Ab" = ""`, `twice = "a\u000Ab"`), is a manifest fault naming that
dependency's manifest, on every verb that loads the project, whether or not the verb links
anything (design PK49, widened to every verb by PK60). A name is printed escaped, as
TOML writes it, so the fault holds no control character itself. Here `dep` holds
`m = 5`:

<!-- fixture: libraries/dep-not-a-string 1 -->
```
./../dep/medaka.toml:5: `m` is not a string; write a search directory, such as `m = "vendor/lib"`, or `""` for none [R-PACKAGE-MANIFEST]
```

### Order, and one limit

`build` judges the graph, with every key of every manifest it reads (`site-root`, `[target]`
and the libraries' names and values among them), and then the libraries (one probe for each,
asking the linker) before it runs the emitter, so a fault of any of them prints alone and no
`[perf] emit-ir` row follows it (PK54, widened by PK60). A native `medaka test` of a target
does the same for the project of the target: it judges the graph and links the libraries of
that project as `build` does, with the root manifest's directories. The plan is read from the
graph once, before any probe is built, and its notes print once per run, not once per test
(PK69). When the dependency of probe `f17` declares `twice = "vendor"` with no archive
there, a `t_test.mdk` of three tests prints the one note that `build` prints, ``./../dep/medaka.toml:5: note: the directory `vendor` of the foreign library `twice` is not searched: ...``,
and then passes three tests.

A library that is not found is `build`'s fault, in `build`'s words, and names no scratch
project. When the dependency of probe `f14` declares `twice = "vendor"` and the root declares
nothing, `medaka test t_test.mdk` prints ``error [B-FFI-LIB-NOT-FOUND]: foreign library `twice` not found in the linker's default search path; it is declared at ./../dep/medaka.toml:5, whose directory is not searched; ...``
as `medaka build` of that project does.

The VM engine binds no host for foreign code, so a test, doctest or property of a library
under `--engines vm` is refused at the target. For probe `t1`, `medaka test --engines vm
t_test.mdk` prints ``error: t_test.mdk:3:7: the extern `twice` is reached from a test, and the target `eval/run` calls foreign code through no host ...``,
and a doctest under it is an `ERROR` example with the same text. The position is the
declaration's in the target, and the source line echoed under it carries the target's line
number. The same holds for the text of a run of the probe: a trap under `medaka test` names
the target, never the scratch file, at its position in the target when it stands in the
target's own code, and at the probe's position, said to be the probe's, when it stands in a
test body, which the probe reprints. Only the native probe is linked with the libraries,
so a test of a project that declares a library its directory does not hold passes under
`--engines vm`, `--engines wasm` and `--engines eval` when it calls none, as `run` and
`build --target wasm` of that project do, and is refused under the native engine, as `build`
is. One limit holds:

- On `build --json` the graph is judged by the emitter child, so that the diagnostic keeps
  its code: a key fault, `site-root` among them, is the child's `R-PACKAGE-MANIFEST`
  diagnostic with `"range":null`, as on `check --json`. For a project whose profile is a
  wasm one, or under `--target wasm`, when no wasm emitter is built, `build --json` prints
  `error: --target wasm needs a wasm emitter` as an `R-BUILD-FAILED` diagnostic and judges
  no manifest; the plain `build` judges the graph first on every target. The libraries are
  read in-process on both routes of a native build.

## Readers

Every place in `compiler/` that reads a `medaka.toml`, found by
`rg 'medaka\.toml' compiler --type-add 'mdk:*.mdk' -t mdk` and read file by file.
`compiler/support/manifest.mdk` is the one reader of a manifest's text. It reads
through `stdlib/toml.mdk` (`readManifestText`, and `readManifestAt` for the file of a
directory) and returns the lines of the manifest: each a header, a key with its value, or
a line it refuses, with its line number. It knows TOML and not the schema. Every other
reader below takes lines from it and decides what a section or key means; none splits a
manifest into lines itself, so none has a header, comment or escape rule of its own.

| Reader | Reads, from the reader's lines |
|---|---|
| `compiler/support/manifest.mdk:315` `manifestThere`, `compiler/driver/package_graph.mdk:127` `findManifestDir` | whether a directory holds a manifest: the file exists there or the directory's listing names `medaka.toml` (a link `fileExists` cannot follow is there); the project root is the nearest directory above that holds one |
| `compiler/driver/package_graph.mdk:251` `readDepLines`, `:267` `scanDeps` | `[dependencies]`, and the faults of a refused line outside it |
| `compiler/driver/package_graph.mdk:429` `setDependencyLine` | `[dependencies]`, to change one line of it (`medaka add`); it reads the result back |
| `compiler/driver/package_graph.mdk:257` `readPackageName`, `compiler/driver/manifest_keys.mdk:118` `packageNameOf` | `[package] name`: the first `name` key of `[package]`: its string, or the fault of a value that is not one |
| `compiler/driver/link_libraries.mdk:89` `linkPlanOf`, `:151` `readForeignLibs`, `compiler/driver/manifest_keys.mdk:217` `foreignLibrariesOf` | `[foreign-libraries]` of every package of the build's graph (`graphPackages`, `compiler/driver/package_graph.mdk:1653`: the root, then the packages in reach order); only the root's values are directories |
| `compiler/driver/project_manifest.mdk` `manifestAllowsInternal`, `compiler/driver/manifest_keys.mdk:191` `allowsInternalOf` | `allow-internal`, in no section whose keys are names (`holdsNames`, `compiler/support/manifest.mdk:479`) |
| `compiler/driver/module_trust.mdk` `projectTrust`, `entryTrust`, `judgedMods`, `trustedNames` | the trust of a module and the class (`TrustClass`, `compiler/frontend/resolve.mdk`) its refusal names. `projectTrust` judges the modules of a load: the stdlib's are trusted, the entry project's own when `manifestAllowsInternal` says so, a dependency's never. `entryTrust` gives the same verdict for the one file no load read (`medaka test`, the language server, the repl), as an `EntryTrust { etTrusted, etClass }`; a file in no project is `TrustNoProject` and trusted only under the stdlib. `judgedMods` judges each module by the home root the load recorded, never by its name, and `trustedNames` keeps the names of the modules it trusts |
| `compiler/tools/repl.mdk` `judgeReplProject`, `compiler/driver/medaka_cli.mdk` `judgeReplCwd` | the repl's project, the working directory's, judged before the prompt as `check` judges an entry there that imports nothing (`replEntry`, `./repl`): the package graph's faults for it, as `check` spells them (`packageFaultsOf`), the `[target]` profile (`carryManifestProfile`), and the trust verdict (`entryTrust`: `etTrusted` and `etClass`). The session module (`__repl__`) is trusted only when that project grants `allow-internal = true` or the directory lies under the stdlib; with no project, only the stdlib is trusted. The repl's `:type` is judged as a line (a refused name is refused there too), unlike hover and `medaka_type_at`, which stay unguarded |
| `compiler/driver/project_manifest.mdk` `manifestSiteRoot`, `compiler/driver/manifest_keys.mdk:155` `siteRootOf` | `site-root`, in no section whose keys are names |
| `compiler/driver/project_manifest.mdk` `manifestLintInternal`, `compiler/driver/manifest_keys.mdk:199` `lintInternalOf` | `[lint] internal` |
| `compiler/driver/profile_select.mdk:33` `manifestProfileOf`, `compiler/driver/manifest_keys.mdk:169` `targetOf`, `compiler/support/manifest.mdk:418` `targetProfile`, `:449` `targetLine` | `[target] profile`, and its line; the fault it returns is the package graph's `ManifestUnread` (`compiler/driver/package_graph.mdk:991`) |
| `compiler/driver/manifest_keys.mdk:64` `rootKeyFaults`, `:77` `packageKeyFaults` | the judges the package graph runs over each manifest it reads (`readPackage`, `compiler/driver/package_graph.mdk:1137`): the keys above, in line order, each a `ManifestUnread` at its line; `rootKeyFaults` for the entry project's manifest, `packageKeyFaults` for every other |

The sentence for a value that holds a control character is one function for every reader
of a path or a name, `controlCharText` (`compiler/support/manifest.mdk:350`, with
`codePointText`, `:393`, and `controlNameText`, `:361`, for a library name);
`manifest_keys.mdk` uses all three, for `site-root`, a `[foreign-libraries]` name and
value, and a `[target]` `profile`, and the dependency reader (`compiler/driver/project_manifest.mdk`)
uses `codePointText`. The text of a refused line prints a control byte as its escape
(`controlsEscaped`, `compiler/support/manifest.mdk:292`), for every fault of the package graph
and every import fault (`packageErrorText`, `compiler/driver/package_fault_text.mdk`; `loadErrorMessage`, `compiler/driver/load_error.mdk`).
`build` asks the package graph and `linkPlanOf` before it runs an emitter (`judgedFirst`,
`compiler/driver/link_inputs.mdk`; `linkInputsOf`), and probes each library
with the C compiler (`foreignLibErr`, `:1730`; `missingLibMsg`, `:1767`).

`entryDirOf` (`compiler/driver/package_graph.mdk:157`) is where every door's project root
starts: the directory of the entry, or the directory of its real path when that lies in
another package (see "The entry file and the other doors"). `findProjectRoot` and
`findManifestDir` walk up from it, and the loader's walk starts from the file it reads as
the entry (`entryFileOf`, `compiler/driver/entry_file.mdk`), which lies in that directory.

`readDeps` (`compiler/driver/project_manifest.mdk`) is the loader's projection of the
`[dependencies]` lines as `(name, directory)` pairs; for a git line the directory is
its cache entry. Its callers read the declared list and resolve nothing through the
walk (`compiler/tools/lint_walk.mdk:984`, `compiler/tools/gate_cmd.mdk:2578` and
`:3290`, `compiler/tools/test_trees.mdk:157`, `compiler/tools/native_props.mdk:293`,
`compiler/driver/diagnostics.mdk:3666`, `compiler/driver/vm_probe.mdk:279`,
`compiler/driver/scratch_project.mdk`, and the loader's own walk and
`projectTrust` and `stdlibOwnedMods`, `compiler/driver/module_trust.mdk`,
`:1827` and `:2465`).

`medaka repl` judges the project of its working directory before the prompt, as `check`
judges an entry there that imports nothing, and then resolves each session line under the
trust `check` derives without the flag. A fault of the graph is printed as `check` prints it,
relative to the working directory, and the repl exits 1 with no prompt: with
`site-root = 5` on line 3 it prints
``./medaka.toml:3: `site-root` is not a string; write a directory, such as `site-root = ".."` ``,
and with a link that points nowhere as the manifest it prints
``./medaka.toml: cannot read the manifest: No such file or directory``. Otherwise the session
module is trusted for internal-only externs only when the project grants `allow-internal = true`
(or the directory lies under the stdlib); with no project, only the stdlib is trusted. A line
the guard refuses is printed on standard error as the `R-INTERNAL-EXTERN` text of its class,
behind the prefix `<repl>: `, and the session continues with the next line. In a project
with a manifest and no grant, the line `arrayGetUnsafe 0 (arrayFromList [1])` prints
``<repl>: `arrayGetUnsafe` is an internal-only primitive and cannot be used outside the standard library; add `allow-internal = true` to the project's `medaka.toml` ``
and the next line, `1 + 1`, prints `2 : Int`; in a directory with no manifest above it the
remedy is ``…; add a `medaka.toml` with `allow-internal = true` to the working directory``,
as for a program `medaka run -` reads from standard input; in a
project that grants, the line prints `1 : Int`. The repl takes no `--allow-internal` flag
(``medaka repl: unrecognized flag '--allow-internal' (known: --engine)``).

Writers: `medaka add` edits one line of a manifest (`runAdd`,
`compiler/tools/add_cmd.mdk:108`; the edit is `setDependencyLine`,
`compiler/driver/package_graph.mdk:429`, which sits beside the interpreter so that the
section it writes into is the one the interpreter reads, and `readPackageName` reads the
fetched package's name). The editor keeps a writer's rules for the token it writes and
the tail of a line it replaces, and it refuses to write into a manifest the reader
refuses a line of, except a line of the key it writes. The other writers produce a
manifest and read none: `medaka new` (`compiler/tools/new_cmd.mdk:128`) and the scratch manifests of the native test
probes (`scratchProbeManifest`, `compiler/driver/scratch_project.mdk`, called by
`compiler/tools/native_probe.mdk:226`, `native_doctest.mdk:265`,
`native_props.mdk:546` and `native_test_decls.mdk:185`). A scratch manifest writes
every dependency as a quoted path, a git line as the path of its cache entry.
