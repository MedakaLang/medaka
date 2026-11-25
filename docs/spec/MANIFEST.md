# medaka.toml: the manifest schema

**Status:** CURRENT. Derived from the readers listed under "Readers" below; when a
reader changes, re-derive the page from it. The design this schema moves toward
(git sources, a required manifest in every dependency, the dependency key equal to
the package's own name) is `docs/design/PACKAGES-DESIGN.md`; where this page and
that note differ, this page says what the compiler does today.

**Scope:** every section and key of `medaka.toml` that a reader in `compiler/`
consumes, the spelling each reader accepts, and what each reader does with a key
it does not know. Guides to writing a project are
[Modules and Projects](../guide/09-modules-and-projects.md) and
[Projects with Dependencies](../advanced/projects-with-dependencies.md).

## The file

A project is a directory that holds a file named `medaka.toml`. The project root
of a file is the nearest directory at or above the file's own directory that
holds one (`findManifestDir`, `compiler/driver/package_graph.mdk:43`; exported to
the other verbs as `findProjectRoot`, `compiler/driver/loader.mdk:186`). With no
manifest above it, a file's root is its own directory.

The canonical manifest is `medaka new`'s template
(`tomlTemplate`, `compiler/tools/new_cmd.mdk:20`):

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
| `[package]` | `name` | string | `packageNameOf`, `compiler/driver/package_graph.mdk:81` | Names the package in a load error. It is not an identity: a dependency's key is chosen by the project that declares it |
| `[package]` | `version` | string | none | Not consulted. `compiler/support/manifest.mdk:43` has an accessor with no caller |
| `[package]` | `entry` | string | none | Not consulted by any verb. `compiler/support/manifest.mdk:54` has an accessor with no caller |
| `[workspace]` | `members` | array of strings | none | Not consulted. `compiler/support/manifest.mdk:66` has an accessor with no caller |
| `[dependencies]` | `<name>` | path string | `scanDeps`, `compiler/driver/package_graph.mdk:94` | Declares a dependency; see the next section |
| `[foreign-libraries]` | `<lib>` | search directory string, possibly `""` | `collectLibs`, `compiler/driver/loader.mdk:276` | Libraries `medaka build` links; see below |
| `[target]` | `profile` | string naming a target profile | `targetProfile`, `compiler/support/manifest.mdk:86` | The profile `check`, `run`, `build` and the language server typecheck under, unless `--target` is given |
| `[lint]` | `internal` | the bare token `true` | `scanLintInternal`, `compiler/driver/loader.mdk:1253` | Turns on the linter's internal-scope rules for every file of the project |
| any section but `[dependencies]` | `allow-internal` | the bare token `true` | `scanAllowInternal`, `compiler/driver/loader.mdk:1185` | Lets the entry project's own modules use internal-only externs |
| any section but `[dependencies]` | `site-root` | string, a directory relative to the manifest's | `scanSiteRoot`, `compiler/driver/loader.mdk:1220` | The directory a native build names trap sites relative to |

`allow-internal` and `site-root` are accepted before any section header, in
`[package]`, in `[project]` or in `[lint]`; only the `[dependencies]` section is
skipped, because a dependency line is `name = "path"` and a package may be named
`allow-internal`. Each is read from the project root of the entry, never from a
dependency's manifest: a dependency is not trusted for internal externs whatever
its manifest says (`projectTrustedMods`, `compiler/driver/loader.mdk:1073`).
`internal` is honoured only inside `[lint]`.

A boolean key is true only when its value is the bare token `true`, with at most a
trailing `#` comment. A quoted `"true"`, `True`, `yes` or any other value declines
the privilege, and the scanner does not keep looking for a later line.

## Unknown content

No reader rejects a section or key it does not know. Each of the loader's line
scanners looks for its own section or key and skips every other line, and none of
them checks that the rest of the file is TOML. A misspelled key is therefore
silent, with one exception: `[target]`.

- `[target]` is the only section parsed by a TOML reader (`manifestProfileOf`,
  `compiler/driver/profile_select.mdk:25`, through `toml.parse`). A `[target]`
  section that states keys but no `profile`, a `profile` that is not a string, or
  a profile the compiler does not know is an error on every verb that typechecks.
  A manifest that is not valid TOML is an error only when it states a `[target]`
  header; otherwise it is read as stating no target.

  ```
  error: cannot read `[target]` in <dir>/medaka.toml: it states no `profile`; write one, such as `profile = "wasmgc/node"`
  ```

  (`<dir>` is the absolute path of the project; the text is the one printed for
  `[target]` holding `profil = "wasmgc/node"`.) An unknown profile name:

  ```
  error: unknown target `nope` (known: llvm/native-posix, eval/run, wasmgc/node, wasmgc/browser-worker, wasmgc/edge, wasmgc/wasi-p2, native, wasm)
  ```

- An unknown key in `[package]`, an unknown section, and a key beside `[lint]`'s
  `internal` are accepted and ignored.
- An unknown line in `[dependencies]` is a dependency when it has a `=`
  (`typo = "../x"` declares a dependency named `typo`), and is skipped when it
  has none.

Header spelling matters to the scanners. `[dependencies]` is recognised after
trimming the line and cutting a `#` comment, so `[dependencies] # note` is the
section and `[ dependencies ]` and `[dependencies.extra]` are not.
`[foreign-libraries]` must be the whole trimmed line; a trailing comment on its
header is not cut.

## `[dependencies]`

```toml
[dependencies]
parsec = "../parsec"   # a comment after the value is allowed
```

Each line is `name = "path"`. The path is the dependency's project directory,
relative to the directory of the manifest that holds the line (an absolute path is
kept as written); `..` is left for the operating system to resolve. A value is the
text of a quoted string up to its closing quote, or, unquoted, up to a comment. A
comment on its own line or after a value is ignored. The key is the first segment
of every import from that package: `parsec = "../parsec"` makes `parsec.lib.parser`
the module `lib/parser.mdk` of that directory.

A package is the directory of a manifest. The entry's package is the directory of
the nearest manifest above the entry file; its dependencies are the lines of its
`[dependencies]`; a dependency's own dependencies are the lines of its manifest in
turn. The set of packages of one load is every package reachable through those
lines (`packageGraphOf`, `compiler/driver/package_graph.mdk:346`).

### What a module may import

A module's imports resolve against its own package alone (`contextOf` and
`resolveImport`, `compiler/driver/package_graph.mdk:594` and `:641`):

- a module of the entry's package sees its own root first, then the load's search
  roots (the directory of the entry file, the project root, the stdlib last), and
  the names its own manifest declares;
- a module of a dependency sees that dependency's directory, then the stdlib, and
  the names that dependency's own manifest declares;
- a module of the stdlib sees the stdlib alone, and no declared name.

Nothing is inherited along the import chain. The rules below hold on `check`,
`run`, `build` and `medaka test` alike (`medaka test` judges the project's packages,
not the scratch project its native probe runs in); each message is the text the compiler prints for the
case, taken from a run of the probe named beside it. Paths are printed as the
loader spells them, so a dependency reached as `../alpha` and then `../gamma1`
prints as `app/../alpha/../gamma1`.

**I1. A package imports only what it declares.** `gamma` being a dependency of
`alpha` gives `app` nothing, and `app` giving `alpha` a `gamma` does not either.

```
error: app/second.mdk:1:0: import `gamma.core` in app/second.mdk: `gamma` is a dependency of `alpha` (declared at app/../alpha/medaka.toml:6); `app` does not declare it. Add `gamma = "../gamma"` under `[dependencies]` in app/medaka.toml.
```

(probe `p5352`: `app` imports `alpha`, which declares `gamma`, and imports
`gamma.core` itself.) The same fault seen from a dependency, where the name is
declared by the project that depends on it:

```
error: app/../alpha/api.mdk:1:0: import `gamma.core` in app/../alpha/api.mdk: `gamma` is a dependency of `app` (declared at app/medaka.toml:7); `alpha` does not declare it. Add `gamma = "../gamma"` under `[dependencies]` in app/../alpha/medaka.toml.
```

(probe `pinherit`.) The line to add is written from the importer's manifest, so a
nested importer gets a different path from its declarer's: with `app` declaring
`gamma = "../gamma"` and the importer at `libs/alpha`, the line reads `../../gamma`
(`test/cross_project_fixtures/graph/pdepth`):

```
error: app/../libs/alpha/api.mdk:1:0: import `gamma.core` in app/../libs/alpha/api.mdk: `gamma` is a dependency of `app` (declared at app/medaka.toml:6); `alpha` does not declare it. Add `gamma = "../../gamma"` under `[dependencies]` in app/../libs/alpha/medaka.toml.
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
error: app/../alpha/api.mdk:1:0: import `apponly` in app/../alpha/api.mdk: no module `apponly` in package `alpha` (app/../alpha) or the stdlib. `alpha` declares: `gamma`, `delta`.
  |
1 | import apponly as G
  | ^
```

An import in the entry's own package that finds nothing is the ordinary
unknown-module error, `unknown module: X; available modules: ` followed by the
stdlib's module list.

**I2. One name, one root.** In one load a dependency name means one directory. Two
packages that require one name at two directories are rejected:

```
dependency `gamma` names two directories: `app/../alpha/../gamma1` (required by `alpha` at app/../alpha/medaka.toml:6) and `app/../beta/../gamma2` (required by `beta` at app/../beta/medaka.toml:6). One name means one directory per build: declare `gamma` in the root manifest app/medaka.toml to choose.
```

(probe `p5351`, with `app` declaring `alpha` and `beta`, each declaring `gamma` at a
different directory. The result does not depend on the order of the imports or of
the lines.) Two lines for one name in one manifest are the same fault, and say so
instead (`test/cross_project_fixtures/graph/pduplicate`, `app` declaring `gamma` on lines 7 and 8):

```
dependency `gamma` is declared twice in app/medaka.toml (lines 7 and 8): keep one.
```

 Two spellings of one directory are one directory, so `../gamma` and
`../alpha/../gamma` do not conflict. The exception is the entry manifest: when it
declares the name itself, its directory holds for every package, and the load is
accepted (probe `proottie`: `alpha`'s own `gamma` line is replaced by `app`'s).
Today that choice is silent: the compiler does not print which requirements the
entry manifest replaced (`rootOverrides`, `compiler/driver/package_graph.mdk:569`,
has no reader in a verb), and a `check` of `proottie` writes nothing to stderr.

**I3. A name owns its namespace.** A dependency key may not be the name of a
top-level module or directory of the stdlib, of the package that declares it (the
directory of the declaring manifest), or of the root package (the directory of the
entry's manifest), whose modules are known by unprefixed ids as the stdlib's are.
The manifest is rejected, whichever file is the entry, at the manifest line:

```
app/medaka.toml:6: dependency `crypto` has the name of a directory `crypto` of the stdlib, so `import crypto.x` could mean either. Rename the key: the key is the name imports use (`mylib = "../fakecrypto"`).
```

(probe `p5341a`.) The stdlib module spelling, for `list = "../mylist"` (probe `pbare`):

```
app/medaka.toml:6: dependency `list` has the name of a module `list` of the stdlib, so `import list.x` could mean either. Rename the key: the key is the name imports use (`mylib = "../mylist"`).
```

The declaring package's own directory, for `lib = "../libdep"` beside a `lib/`
directory of the package (probe `p5341b`):

```
app/medaka.toml:6: dependency `lib` has the name of the directory `app/lib` of this package, so `import lib.x` could mean either. Rename the key: the key is the name imports use (`mylib = "../libdep"`).
```

A name that a dependency declares and the root package also holds is refused the
same way, at the dependency's line, and the message names the root package (`test/cross_project_fixtures/graph/prootname`,
where `alpha` declares `util` and `app` has a `util/` directory):

```
app/../alpha/medaka.toml:5: dependency `util` has the name of the directory `app/util` of the root package `app`, so `import util.x` could mean either. Rename the key: the key is the name imports use (`mylib = "../utilpkg"`).
```

The check reads the package root and not the entry's directory, so the verdict is
the same for every file run. A file `<name>.mdk` at the package root is the module
case, and the message names the file's path where the examples above say
`directory`.

An import under a declared name resolves in that package or fails; it never falls
through to a search root. With `gamma` declared and no `extra` in it (probe
`pfallthrough`, where `src/gamma/extra.mdk` exists beside the entry):

```
error: app/src/main.mdk:2:0: import `gamma.extra` in app/src/main.mdk: package `gamma` (app/../gamma) has no module `extra`. Its modules: `core`.
  |
2 | import gamma.extra as X
  | ^
```

The list names at most twenty modules and then `and N more`. A bare import of a
package name is a different mistake and says so (`test/cross_project_fixtures/graph/pbareimport`):

```
error: app/main.mdk:1:0: import `gamma`: `gamma` is a package, not a module. Import one of its modules, for example `import gamma.core`.
```

**A declared directory must exist.** A dependency whose directory is not on disk
is a manifest fault even when nothing imports it (probe `p5342c`):

```
app/medaka.toml:6: dependency `beta` names a directory that does not exist: `../nowhere` (as written), `app/../nowhere` (resolved).
```

A directory that is missing under a name the entry manifest replaced is not a fault.

**I4. An import is judged on its own edge.** Each import is resolved, and judged,
before the walk asks whether its target was already loaded by another route, so the
verdict does not depend on which module was imported first. Probe `p5352` is
rejected in both import orders.

Every manifest fault of a load is reported, not the first; a fault at an import is
reported where the import is written.

### Codes

A manifest fault (two roots, a shadowing name, a missing directory) carries the
diagnostic code `R-PACKAGE-MANIFEST` and is located at the manifest line in the
message, with no source span in `check --json`. A fault at an import (a package
without the module, an undeclared package, a bare package import) carries
`R-MODULE-LOAD`, located at the import, which for an import in a dependency is
that dependency's file. Both are in `compiler/support/diag_codes.mdk`. The
language server publishes a manifest fault on the manifest and also, at the start
of its first line, on the document whose load it failed.

### Not enforced

- **The key need not equal the dependency's own `[package] name`** (design P3,
  first sentence). Today the key is the project's to choose: a dependency
  declared as `g = "../gamma"` imports as `g.core` (probe `prename`, which prints
  `gamma-1`), and one directory may be declared under two names in two manifests
  and stays one package (`test/cross_project_fixtures/twonames`, where `app` and
  `mid` declare one directory as `sh` and `core2`). The native test probes depend on this: they declare the
  stdlib under a generated name (`scratchProbeManifest`,
  `compiler/driver/build_cmd.mdk:818`).
- **A dependency directory need not hold a `medaka.toml`** (design P1). A
  directory without one is accepted and its modules import normally (probe
  `pnomanifest`); it contributes no dependencies of its own. A manifest that has no
  `[package]` section is accepted too, and the package is then named by its
  directory in messages.
- **Version, source and commit pins** are not read. A dependency is a path; the
  `version` key is not consulted when a dependency is resolved.

## `[foreign-libraries]`

```toml
[foreign-libraries]
m = ""
mylib = "vendor/lib"
```

The key is the linker's library name, the `<name>` of `-l<name>`; the value is an
optional search directory (`-L`), relative to the project root unless absolute,
and `""` means wherever the linker already looks (`collectLibs`,
`compiler/driver/loader.mdk:276`; `readForeignLibs`, `:304`). A line whose key is
empty is skipped, as is a blank line or a `#` line. The section ends at the next
line that starts with `[`.

This section is read from the manifest of the project that is being built, and
from no other: a dependency's `[foreign-libraries]` is not read, so a library an
imported dependency needs is declared by the root manifest (design P7;
MedakaLang/medaka#5329 asks whether the build should say which dependency needs a
line). `medaka build` reads it at `compiler/driver/build_cmd.mdk:1559`, from the
project root of the entry. A comment after a value on this section's lines is not
cut: with `withcomment = "vendor/x" # tail` the reader returns the directory
`<root>/"vendor/x" # tail`, so write comments on their own lines here.

## Readers

Every place in `compiler/` that reads a `medaka.toml`, found by
`rg 'medaka\.toml' compiler --type-add 'mdk:*.mdk' -t mdk` and read file by file.
The loader's scanners are line scanners with no TOML parser; `support/manifest.mdk`
reads through `stdlib/toml.mdk` and is imported by `profile_select.mdk` alone.

| Reader | Reads |
|---|---|
| `compiler/driver/package_graph.mdk:43` `findManifestDir` | the existence of the file: the project root |
| `compiler/driver/package_graph.mdk:53` `readDepLines`, `:94` `scanDeps` | `[dependencies]` |
| `compiler/driver/package_graph.mdk:71` `readPackageName`, `:81` `packageNameOf` | `[package] name` |
| `compiler/driver/loader.mdk:304` `readForeignLibs`, `:276` `collectLibs` | `[foreign-libraries]` |
| `compiler/driver/loader.mdk:1165` `manifestAllowsInternal`, `:1185` `scanAllowInternal` | `allow-internal` |
| `compiler/driver/loader.mdk:1210` `manifestSiteRoot`, `:1220` `scanSiteRoot` | `site-root` |
| `compiler/driver/loader.mdk:1243` `manifestLintInternal`, `:1253` `scanLintInternal` | `[lint] internal` |
| `compiler/driver/profile_select.mdk:25` `manifestProfileOf`, `compiler/support/manifest.mdk:86` `targetProfile`, `:113` `statesTargetSection` | `[target] profile` |
| `compiler/support/manifest.mdk:32`, `:43`, `:54`, `:66` | accessors for `[package] name`, `version`, `entry` and `[workspace] members`; no caller outside their doctests |
| `compiler/tools/test_cmd.mdk:620` `underMedakaRepoTestDir` | the existence of `compiler/medaka.toml` beside a `test/` directory |

`readDeps` (`compiler/driver/loader.mdk:248`) is the loader's projection of the
`[dependencies]` scanner as `(name, directory)` pairs; its callers read the
declared list and resolve nothing through the walk (`compiler/tools/lint_walk.mdk:924`,
`compiler/tools/gate_cmd.mdk:2526` and `:3244`, `compiler/tools/test_cmd.mdk:2139`,
`compiler/driver/diagnostics.mdk:3234`, `compiler/driver/build_cmd.mdk:810` and
`:821`, and the loader's `projectTrustedMods` and `stdlibOwnedMods`).

Writers, which produce a manifest and read none: `medaka new`
(`compiler/tools/new_cmd.mdk:62`) and the scratch manifests of the native test
probes (`compiler/driver/build_cmd.mdk:840`, written by
`compiler/tools/native_probe.mdk:218`, `native_doctest.mdk:255`,
`native_props.mdk:417` and `native_test_decls.mdk:178`).
