# Packages v0: git dependencies pinned to a commit

**Status:** DECIDED in outline (Val, 2026-11-24: exact commit pins with no version ranges
are acceptable for v0). Implemented in the three steps of §8, except that the dependency
key equal to the package's own name (P3) and a required manifest in every dependency (P1)
are not enforced; `docs/spec/MANIFEST.md` says what the compiler does today. The rules in
§2 that go beyond that sentence were adopted under the `decision-triage` skill and are
listed in §7; Val can overturn any of them. The measurements in §1 were taken at GitLab
`main` `9736f72a1`.

The goal is the smallest thing that lets one Medaka project use another that lives
somewhere else, and that a later registry can be built on without undoing it.

---

## 0. The decision

**A dependency is a git repository at an exact commit. It is fetched into a local cache by
an explicit command, and a build contains one copy of each package.** There is no
registry, no version range, no solver and no lockfile.

```toml
[dependencies]
parsec = "../parsec"                                                  # a path: works today
json5  = "git+https://gitlab.com/someone/json5#3f2a9c1e5b7d…40 hex…"  # new: URL and full commit
```

Why this and not more: the loader already takes a list of `(package name, root
directory)` pairs and does the rest. Package management is then a step that runs before
the loader and produces that list. Everything in this note is either a rule that list
must satisfy (§2) or the command that fills the cache (§3).

Why no lockfile: every package pins its own dependencies by commit, and a commit covers
the manifest inside it. The root manifest therefore determines the whole graph. A
lockfile earns its place when a manifest can say "any 1.x"; v0 cannot say that.

A word on the word. In this note a **package** is a directory with a `medaka.toml`: source.
The interpreter work (#4811, the VM over the native runtime) uses "package" for the
compiled form of one, planned by `compiler/backend/package_plan.mdk`. They are the same
unit seen at two stages. `docs/design/INSTANCE-SCOPE-DESIGN.md` is what makes that sound:
a module means what its imports say, so a source package can be compiled once.

## 1. What exists

`medaka.toml` has a `[dependencies]` section whose values are paths. `readDeps` in
`compiler/driver/loader.mdk` reads it; `resolveDepFile` resolves an import whose first
segment is a dependency's name under that dependency's root; `childDeps` adds a
dependency's own dependencies when the walk crosses into it. `sqlite/` depends on
`parsec/` this way.

Probed with scratch projects on `check`, `run` and `build`:

| behaviour | result |
|---|---|
| two packages each have a private module called `util` | each sees its own; correct |
| one directory declared under two dependency names | one module, one type; correct |
| a dependency's own dependencies resolve | correct |
| two packages declare `gamma` at different paths | both get whichever is imported first; swapping two imports in `main` swaps the answer; no diagnostic. #5351 (same dependency name at two paths) |
| a dependency named `crypto` that has a `sha256` module | replaces the stdlib's `crypto.sha256`; a dependency named `lib` blends file by file with the project's own `lib/`. #5341 (dependency name takes over a namespace) |
| the entry imports a package only its dependency declares | accepted if that dependency is imported first, `unknown module` otherwise. #5352 (undeclared dependency accepted by import order) |
| a dependency path that does not exist, or a module the dependency lacks | `unknown module`, followed by the stdlib's module list. #5342 (missing dependency reported as unknown module) |

Two further facts the design leans on:

- The loader reads the manifest with its own line scanner, and
  `compiler/support/manifest.mdk` reads the same file with `stdlib/toml.mdk`. They
  disagree in places: #4863 (loader scanner and the toml module disagree).
  Status: settled by the sprint `packages-one-manifest-reader` (PK28 to PK36). One
  reader, `compiler/support/manifest.mdk`, reads the manifest through `stdlib/toml.mdk`,
  and no loader scanner remains.
- There is no manifest schema document, and `compiler/medaka.toml` writes `[project]`
  where `medaka new` and every other manifest write `[package]`: #2105 (no manifest
  schema doc).

## 2. The rules

**P1. A package is a directory with a `medaka.toml`, and its name is `[package] name`.**
A module's identity is the package name followed by the module's path under the package
root: `parsec.lib.parser`. This is already how the loader names a dependency's modules.
A file belongs to the package whose root is nearest above it, and an import never reaches
a file past another package's root: a package root is a directory holding a `medaka.toml`,
the root of a dependency the load follows, or the stdlib root (`docs/spec/MANIFEST.md`, I5).

**P2. One name, one root.** In a build, a package name maps to exactly one root
directory. When two packages require the same name at different roots (a different path,
or a different commit), the build is rejected with both requirers and both sources named.
The one exception: if the root manifest declares that dependency itself, the root's
choice is used everywhere and a note says which requirements it replaced.

Two copies of one package in a build would be two copies of each of its types and impls.
Rust permits this and the result is its "expected `Foo`, found `Foo`" class of error; Go
and Elm forbid it. With instance scope decided by the import closure, forbidding it is
also what keeps "the impl for this type" one thing.

**P3. A dependency name owns its namespace.** The key in `[dependencies]` must equal the
dependency's own `[package] name`, so a package has the same name in every project that
uses it. A dependency may not be named after a top-level stdlib module or namespace
(`list`, `crypto`), nor after a top-level module or directory of the package that
declares it. An import under a dependency's name that the dependency does not have is
an error naming the package; it does not fall through to another root.

**P4. A module imports only what its own package declares.** `import gamma.core` inside
package `app` is legal only if `app`'s manifest lists `gamma`. That `alpha` depends on
`gamma` gives `app` nothing.

**P5. A git dependency names a full commit.** The value is
`git+<url>#<40 hex digits>`. A branch, a tag or a shortened hash is rejected in the
manifest; `medaka add` (§3) is where a tag is turned into a commit. The spelling is
npm's for a git source (pip's differs by one separator), and it is a plain string, so it
needs nothing `stdlib/toml.mdk` does not parse today (inline tables are rejected there).

**P6. Building never touches the network.** `check`, `build`, `run`, `test`, the language
server and the MCP server read the cache and nothing else. A git dependency that is not
in the cache is an error at its manifest line that says to run `medaka fetch`.

**P7. A package is source and nothing else.** No build script, no install hook: fetching
a package never runs code from it. A dependency is never trusted for internal externs,
whatever its manifest says (the loader already enforces this). Foreign libraries are
declared by every package of the build and linked by name, and their search
directories are the root manifest's alone: names travel, directories do not (PK45,
PK46).

**P8. A fetched package's path dependencies stay inside its repository.** A path
dependency in a fetched package is resolved against the fetched tree. One that leaves the
tree is rejected.

## 3. Commands

```text
medaka fetch              fetch every git dependency of this project, transitively
medaka add <url>[@<ref>]  resolve <ref> (default: the remote's HEAD) to a commit, read the
                          package's name from its manifest, write the [dependencies] line,
                          then fetch
```

`medaka fetch` runs `git` as a child process. Medaka has no TLS and no HTTP client of its
own yet, and a git URL does not tie a package to one host. `fetch` and `add` are the only
verbs that need the network or the `git` binary.

`add` takes one argument. The ref is the text after the last `@` that follows the URL's
authority, so `ssh://git@host/x.git` has no ref; a leading `git+` is accepted and dropped,
and a `#` is a usage error that says to write `@<ref>` (PK14). A ref is `HEAD` (the
default), exactly `refs/heads/<ref>`, exactly `refs/tags/<ref>` (an annotated tag is
peeled to its commit), a ref written in full (`refs/heads/<name>`, `refs/tags/<name>`:
exactly that ref) or a 40-digit hex commit, taken as it is and verified by the fetch, which
`add` makes from the URL written even when the cache holds the commit (PK15). It is never
matched by its tail, as `git ls-remote` matches. A name that is a branch and
a tag at two commits is refused with both named, and so is a short hex (PK15). The key
written is the fetched package's own `[package] name`, and there is no flag to rename it
(PK16). The project is the nearest `medaka.toml` at or above the working directory, found
from any subdirectory; `add` creates no manifest. A line for the key is replaced in place
and its old value printed, the same value is `already`, and two lines for the key are
refused. The graph judges the written line, and a fault at that line restores the manifest
byte for byte (PK17); so does any fault in a project that had none before (PK19). One `add`
at a time writes a manifest (PK20), the refs are listed in a repository of `add`'s own
(PK21), and a package name that `add` cannot write as a key is refused with the line to
write by hand (PK22).

There is no `medaka update` in v0. With no ranges there is nothing to re-resolve:
moving to a newer commit is `medaka add` again with the new ref. `medaka remove` is
deleting a line.

## 4. The cache

Fetched packages live under the cache directory `medaka build` already uses
(`$MEDAKA_CACHE_DIR`, else `$XDG_CACHE_HOME/medaka`, else `$HOME/.cache/medaka`), in
`pkg/<repo>/<commit>/` (PK10). An entry is written to a temporary directory and renamed into
place, so a half-fetched package is never visible, and it is never modified afterwards:
the commit is the key, so there is nothing to invalidate.

To work on a dependency locally, replace its line with a path. That is the whole
override mechanism, and with P2's exception it applies to the whole graph.

## 5. What v0 leaves out

Each of these is a later addition, not a redesign.

- **Version ranges, a solver and `medaka.lock`.** They arrive together, when
  exact pins conflict often enough to hurt. Go's minimal version selection is the
  candidate: it needs no solver.
- **A registry.** A registry is an index from a name and a version to a git URL and a
  commit. The cache, P1 to P8 and `medaka fetch` are unchanged underneath it.
- **A package in a subdirectory of a repository.** `parsec/` inside this repository is
  the first case, so this is probably the first addition. Its spelling is not chosen.
- **A content hash.** The commit id is the only integrity check in v0; git verifies
  objects as it fetches. A hash of the fetched tree belongs in the lockfile.
- **A declared public surface.** Any module of a dependency can be imported. An
  `exposed` list, as in Elm, can narrow that later.
- **A required compiler version, workspaces, `medaka publish`.**

`[package] version` stays descriptive. Nothing in v0 reads it to choose anything.

## 6. Precedent

| system | how a dependency is named | what v0 takes or declines |
|---|---|---|
| Zig (`build.zig.zon`) | a URL and a content hash, fetched into a global cache, no registry | the model for v0: usable without a registry, and the pin is exact |
| Go, before modules | a git URL, always the default branch | the failure v0 avoids: builds changed under people, which is why P5 demands a commit |
| Go modules | a module path and a version, minimal version selection, one major version per path | P2, and the candidate for ranges later. Go still downloads during a build; v0 does not (P6) |
| Cargo | a registry by default, git and path sources, a solver, `Cargo.lock`; two versions of a crate may coexist | git and path sources and the manifest's shape; not the coexistence (P2) and not `build.rs` (P7) |
| npm | hoisted `node_modules`, install scripts | two regretted forms: a package importing what it never declared (P4), and code that runs at install (P7) |
| Elm | exact versions for applications, one version of each package per build | P2, with a healthy small ecosystem to show it holds |

## 7. Decisions

| | decision | settled by |
|---|---|---|
| PK1 | Git dependencies at an exact commit; no ranges, solver, registry or lockfile in v0. | Val, 2026-11-24. |
| PK2 | One name, one root; the root manifest's own declaration breaks a tie (P2). | Q2: Go and Elm forbid two copies and do not regret it; Cargo permits them and the cost is a known class of confusing type errors. Q3: one copy of a type and of its impls. Go's `replace` and Cargo's `[patch]` are likewise honoured in the root only. |
| PK3 | The dependency key is the package's own name, with no renaming (P3). | Q3: a module has one identity in every build. The loader today reconciles two names for one directory by canonicalising paths; with P3 that case cannot arise. |
| PK4 | A dependency name may not collide with a stdlib or local top-level name, and an import under it never falls through (P3). | Q1: a name resolves once (the rule of `docs/design/NAME-IDENTITY-DESIGN.md`, applied to module paths). #5341 is the silent form. |
| PK5 | Strict dependencies (P4). | Q2: Cargo and Bazel enforce it; npm's hoisting allowed the opposite, and pnpm's strict layout is the correction. |
| PK6 | No network outside `medaka fetch` (P6). | Q3: `check`, the language server and the MCP server stay functions of the files on disk, and a verb an editor runs on every save never starts `git`. Precedent is split: Bazel and Nix separate fetching from building, Cargo and Go download during a build. This is the cheapest of these rules to relax. |
| PK7 | No build scripts or install hooks (P7). | Q1: `docs/design/CAPABILITY-PLATFORM.md` rests on reading what a program may do from its types; code that runs at install is outside that. Q2: Go has none; npm's are a standing supply-chain problem. |
| PK8 | The source is one string, `git+<url>#<commit>` (P5). | Q2: npm's spelling. It parses today. A table form can be accepted beside it later without breaking it. |
| PK9 | Fetching shells out to `git`; the cache sits under the existing cache directory (§3, §4). | Internal and reversible. |
| PK10 | A cache entry is `<cache>/pkg/<repo>/<commit>/`, where `<repo>` is the last segment of the URL's path with a trailing `.git` dropped and each character outside `[A-Za-z0-9._-]` replaced; it is never the dependency key (§4). | Q1: a key-named entry would put one commit of one repository at two directories under two keys, which is the two-copies case P2 exists to stop, and the commit is the content key. Q2: Cargo's git checkouts and Go's module cache are URL-derived names plus a revision. Adopted by triage, Val unconfirmed. |
| PK11 | A git source must start `https://`, `ssh://` or `file://` (P5, P7). | Q1: P7 says fetching never runs code from a package, and git's `ext::` transport runs an arbitrary command. Q2: Go refuses plaintext `http` and `git://` unless told otherwise. `file://` is what the tests use and what a local mirror needs. Adopted by triage, Val unconfirmed. |
| PK12 | A git line's identity is its cache entry before it is fetched, so two commits of one name are the P2 fault at once and neither line gets a "not fetched" fault. | Q3: the fault is loud early, and `medaka fetch` never downloads into a graph that is already rejected. Adopted by triage, Val unconfirmed. |
| PK13 | `medaka fetch` fetches nothing when the graph has any fault other than a missing entry; it prints every fault and exits 1. | Q3: the same rule as PK12 applied to the command, so a rejected graph is a rejection and never a partial download. Reversible and internal. Adopted by triage, Val unconfirmed. |
| PK14 | The argument of `medaka add` is `<url>[@<ref>]`: the ref is the text after the last `@` that follows the URL's authority, a leading `git+` is accepted and dropped, and a `#` is a usage error that says to write `@<ref>` (§3). | Q1: design §3's spelling. Q2: pip's VCS URLs (`git+https://host/repo.git@v1.0`) split the same way, and Go writes `path@version`. Adopted by triage, Val unconfirmed. |
| PK15 | A ref is `HEAD` (the default), exactly `refs/heads/<ref>`, exactly `refs/tags/<ref>` (an annotated tag peeled to its commit), or a 40-digit hex commit taken as it is and verified by the fetch; never `git ls-remote`'s tail match. A name that is a branch and a tag at different commits, and a short hex that names no ref, are refused. A ref written in full, `refs/heads/<name>` or `refs/tags/<name>`, is exactly that ref, and any other ref text is a short name. The fetch is made from the URL written even when the cache holds the commit, so "verified by the fetch" holds for a cached commit as well. | Q3: one meaning for a ref, and loud when it has two. Q2: Cargo keeps `--branch`, `--tag` and `--rev` apart. Accepting more later is additive; refusing later is breaking. Adopted by triage, Val unconfirmed. The full names and the fetch of a cached commit were added in the fix round of the sprint `packages-medaka-add` (its decisions B2 and B13), after the end review found a branch called `refs/tags/x` chosen over the tag `x` and a cached commit accepted from a URL that does not exist. |
| PK16 | The key `medaka add` writes is the fetched package's own `[package] name`, and there is no rename flag. A package without a name is refused, nothing is written, and the message shows the line to write by hand. | Q1: P1 and §3 ("read the package's name from its manifest"). Both answers to PK3 accept the line, and a flag can be added if PK3 is answered the other way but never removed without breaking scripts. Adopted by triage, Val unconfirmed. |
| PK17 | The graph judges the line `add` wrote. A fault at that line (a name the stdlib or the root package owns, a key the key rule refuses) restores the previous manifest text atomically and is printed as `check` prints it, exit 1; faults at other lines are printed and do not stop `add`. | Q1: one judge of a manifest line (the package graph), so `add` never re-implements the ownership rule of P3. Adopted by triage, Val unconfirmed. |
| PK18 | A walk from a relative directory for a project's manifest continues through `..` and keeps the relative spelling. | Q1: paths are printed as the loader spells them (`docs/spec/MANIFEST.md`), and an absolute root spelling reddened a merge-train test in step 1. Internal and reversible. Adopted by triage, Val unconfirmed. |
| PK19 | `add` takes the manifest back when a fault is at the line it wrote, or when the project had no fault before the write and has one after it, wherever the fault is; an entry not fetched yet is not a fault in either reading. A project that already had a fault keeps a line whose faults are elsewhere. The judgement is made twice, before the fill and again after it, the fill running under the lock, so a fault that only the fill of the cache reveals (the package's own git dependencies, fetched after the first judgement) takes the line back as well; the entries the fill fetched stay in the cache. A taken-back line prints the graph's faults without the advice to fetch an entry. | Q1: the invariant is "`add` never turns a clean project into a rejected one", which the end review (finding 4) showed PK17 alone does not give; one judge, the graph. A project that was already rejected is not made worse by the line, so it is not blamed on it. Sprint decision B11 of `packages-medaka-add`, Val unconfirmed. Amended in its fix round (decision B14): the re-read found the fill-only fault leaving the line, a clean project turned into a rejected one. |
| PK20 | `add` holds a lock while it reads, edits, judges and writes the manifest and fills the cache: the directory `<manifest>.lock`, made with the runtime's `makeDir` (which fails when the path exists) and removed on every path out. A second `add` is refused at once, before any network work, and writes nothing, with the message `another medaka add is writing <manifest>; if none is running, remove <manifest>.lock with rmdir <manifest>.lock`; a lock left by a killed `add` is removed by hand, as with git's `index.lock`, and so is a `.fetch@…` directory a killed `add` left under the cache's `pkg/` (no signal handler is installed). | Q2: git's lock files. Q3: the re-read before the rename narrows the window and does not close it (the end review lost 2 lines in 80 trials with two writers); a lock closes it, and no run lost a line in 230 trials after it. Sprint decision B10, Val unconfirmed; amended in its fix round (decisions B14 and B16: the lock covers the fill, the refusal comes first and names `rmdir`). |
| PK21 | `git ls-remote` runs in a scratch repository `add` makes under the cache's `pkg/` (`git init`, then `git -C <scratch> ls-remote -- <url>`), with the environment and configuration of the fetch, and removes it. | Q1: the fetch already ran in a repository of its own, so the commit `add` writes is the commit the fetch can serve; run in the working directory, `url.<x>.insteadOf` of a repository there chose the commit from a mirror that the fetch and the written URL never used (end review finding 2). Sprint decision B12, Val unconfirmed. |
| PK22 | `add` writes only a key that a TOML reader and an `import` can use. A package name the key rule refuses is refused with the name shown as the package's manifest wrote it; a name that holds a `'` (not a TOML bare key) and a reserved word of the language (no `import <name>.x` parses) are refused too, nothing is written, and the message shows the line to write by hand under a name of one's own choosing. A URL or ref holding `"`, `\` or a control character is refused before any `git` runs, by the editor's own value rule; the editor leaves a line whose value is followed by anything but blanks or a comment (the reader reads `"a\"b"` as `a"b`, and the editor, which writes no escapes, ends a value at the first quote after the opening one). | Q1: the package graph judges a key and a value (`isName`, `badValue`), so `add` asks it and never copies it. Q3: a line `add` writes that another reader rejects is a quiet failure in another tool, which the end review found for `foo'` and `let` (findings 6, 8, 9, 10). That the graph accepted `'` in a key, and that its reader did not read string escapes, were questions of #4863; PK31 (T4) and PK32 (T5) settle them: the graph refuses a `'` in a key and reads escapes. Sprint decision, fix round of `packages-medaka-add`, Val unconfirmed. |
| PK23 | A file belongs to the package whose root is nearest above it. A package root is a directory that holds a `medaka.toml`, the root of a dependency the load follows (a manifest or not), or the stdlib root; the entry package's own search roots are one package (P1). | Q1: P1, the compiler's own project-root rule (`findManifestDir`: the nearest manifest) and P4, which has a module import only what its own package declares. Q2: Go excludes a subdirectory that holds its own `go.mod` from the enclosing module, Bazel's package excludes a subdirectory that holds its own BUILD file and refuses a label that crosses into it, dune scopes by the nearest `dune-project`, Node reads the nearest `package.json`, and Cargo's packaging excludes a subdirectory that holds its own `Cargo.toml` (from the planner's knowledge, not re-checked). Adopted by triage, Val unconfirmed. Sprint decision X1 of `packages-one-file-one-package`. |
| PK24 | An import whose file lies past another package's root is a fault at the import, in the importer's file, and does not fall through to a later root. | Q1: PK4, an import under a name never falls through. Q3: falling through would let a nested manifest change which file a spelling reads without a word, as a link to the stdlib did (`import std.list` read the stdlib's `list` under a second spelling). Adopted by triage, Val unconfirmed. Sprint decision X2. |
| PK25 | The directory spelling of a declared package that lies inside the project (`import vendor.gamma.core` for `gamma = "./vendor/gamma"`) is refused, and the message names the declared spelling. | Q2: Go and Bazel have no second spelling of a package. Q3: refusing now is cheap and accepting later is additive, where the reverse breaks programs; packages v0 is unreleased. Adopted by triage, Val unconfirmed. Sprint decision X3. |
| PK26 | I3 reads "a directory of the package" under P1: a top-level directory of a package that is itself a package root is not that package's directory, so `sub = "./sub"` is accepted. The directories that count as package roots here are those the declaring package's own lines name and those that hold a `medaka.toml`; a directory that is a package root only because another package's line names it does not count, because the graph is not decided when I3 runs. | Q1: P1 says a directory with its own manifest is another package, and after PK23 `import sub.x` has one meaning. Q3: the remedy of PK24's fault (`Add app = "./app"` under `[dependencies]`) must be a line the graph accepts, which without this reading it is not. Adopted by triage, Val unconfirmed. Sprint decision X4. Reading the graph here would make I3 depend on faults of which I3 is one. |
| PK27 | The package of an imported file is judged by its real path as well as by its spelling: a link into the interior of another package is the same fault, in the same words, as the spelling that passes that package's root, including a link into a declared package's interior (PK25) and into the stdlib's. A link to a directory that lies in no package of the load keeps its spelling. An entry file that is itself a link is read by the rule of PK37. | Q1: PK23, a file belongs to one package, and a second spelling of a file that PK25 refuses is a second spelling by a link too. Q3: reading the file in the importer's context, as the spelling alone did, meant `import helper` beside a nested package's file found the importer's own `helper` and not the package's, the same file with two meanings. Sprint decision Y1 of `packages-one-file-one-package`, Val unconfirmed. |
| PK28 | A manifest is read once. `compiler/support/manifest.mdk` reads its text with `stdlib/toml.mdk` into lines, and every other reader of a section or key reads those lines; no other module splits a manifest into lines. The package graph stays the one interpreter of `[dependencies]` and the one judge of a dependency line, over the reader's lines; the editor (`setDependencyLine`) edits text and asks the reader what it reads. | Q1: `[T-STDLIB-IMPORT]` (a `compiler/support/` reimplementation of a stdlib facility needs a measured penalty; the one given, that `toml` would join the closure goldens, is false: they list compiler modules only), and law A4 (one fact, one producer); step 1 of §8 asked for one reader. Adopted by triage, Val unconfirmed. Sprint decision T1 of `packages-one-manifest-reader`. |
| PK29 | A manifest may use exactly the forms `toml.parse` reads: blank and comment lines, `[name]` and `[[name]]` headers, `key = value` with a basic string, an array of basic strings on one line, an integer or a boolean, and a `#` comment after them. Every other line is refused at its line, on every verb that loads the project. A valid TOML form outside the list (a multi-line or literal string, an inline table, a dotted key, a float, a date, a multi-line array) is refused where the scanners once skipped or half-read it. | Q1: P5 chose the git source spelling so that it needs nothing `stdlib/toml.mdk` does not parse. Q3: refusing is loud, and accepting a form later is additive. The property given up is that a valid TOML manifest using one of those forms is refused; the toml census of the tracked tree (every tracked `medaka.toml`, read as `toml.parse` reads it; its figures are in the sprint's PR) found each refused manifest to be a fault fixture. Adopted by triage, Val unconfirmed. Sprint decision T2 of `packages-one-manifest-reader`. |
| PK30 | Each refused line is one `R-PACKAGE-MANIFEST` fault at `<manifest>:<line>`, reported by the package graph for every manifest of the load. A line that opens a multi-line string or an array without its `]` ends the reading of that manifest: nothing after it is read or reported. In `[dependencies]` the fault is the `FormFault` text that already exists for the line's shape; elsewhere it is ``the line `<text>` is not read (<reason>)`` and the forms it may take instead, the reason being `toml.parse`'s; a multi-line opener says it opens a multi-line string or array, which medaka.toml does not read, and that the lines after it are not read. | Q1: TOML 1.0's grammar, and a line the reader cannot mean is a manifest fault at that line on every verb, never a guess. Q3: TOML's only multi-line forms are those two, so a line read inside one would be a guess. Adopted by triage, Val unconfirmed. Sprint decision T3 of `packages-one-manifest-reader`. |
| PK31 | A dependency name is a TOML bare key and an import segment: a letter or `_`, then letters, digits and `_`; not `_` alone. A `'` is refused (`NotAName`). | Q1: a TOML bare key has no `'` (TOML 1.0, "Keys"), an import segment has no `-`, and `medaka add` already refuses `'` (PK22): one judge, the graph, and `add` asks it. Adopted by triage, Val unconfirmed. Sprint decision T4 of `packages-one-manifest-reader`. |
| PK32 | A value is the string `toml.parse` decodes, escapes included: `"..\u002Fjson5"` is the path `../json5`. A path value (a dependency's path or git source, `site-root`, a `[foreign-libraries]` directory) that holds a control character once decoded is refused at its line, since the system reads a path up to its first NUL and a newline prints as a line of its own. A `[target]` `profile`, a name, holding one is refused likewise on every verb that reads it, and a dependency value holding one takes that fault before its key's (a quoted key is mended after the path). | Q1: TOML defines the escapes of a basic string, and one reader decodes them for every consumer. Adopted by triage, Val unconfirmed. Sprint decision T5 of `packages-one-manifest-reader`. |
| PK33 | `stdlib/toml.mdk` recognises a header without `regex`, so `toml`'s closure holds `list`, `map`, `string` and `core`, and the loader can import it at no regex cost. No export changes. | Settled by measurement, the change being internal and reversible: with `regex` in the loader's closure, checking a loader entry cost measurably more user CPU time (the figures are in the sprint's PR). Adopted by triage, Val unconfirmed. Sprint decision T6 of `packages-one-manifest-reader`. |
| PK34 | `setDependencyLine` refuses (`ReaderFault`) when the reader refuses any line of the manifest other than a line of the key it writes, and judges the result by reading it back. Its token and tail rules (`valueToken`, `TailAfterValue`) stay, as a writer's. | Q1: PK17 and PK22, one judge: the editor never writes into a manifest the graph rejects, and never writes a line the graph rejects. Adopted by triage, Val unconfirmed. Sprint decision T9 of `packages-one-manifest-reader`. |
| PK35 | A boolean key (`allow-internal`, `[lint] internal`) is true only when its value is the boolean `true`; any other value declines it. A string key (`site-root`, a `[foreign-libraries]` value, `[target] profile`) takes a string, and a value of another type is an error on the verb that reads it. The first occurrence decides. | Q1: these are the rules `docs/spec/MANIFEST.md` already documented, read from the reader's lines instead of from each scanner's text. Adopted by triage, Val unconfirmed. Sprint decision T10 of `packages-one-manifest-reader`. |
| PK36 | Each key is read from the sections it was: `allow-internal` and `site-root` in any section but `dependencies` (and before any header), `internal` in `lint` only, libraries in `foreign-libraries`, `profile` in `target`. A refused line in `[target]` is the graph's fault; the target reader then reads no profile from it and adds no message of its own. | Q1: one fault, one wording. Adopted by triage, Val unconfirmed. Sprint decision T11 of `packages-one-manifest-reader`. |
| PK37 | An entry's package is the package its real path lies in (PK23 read with the real path, as PK27 reads it for imports). When that differs from the package its spelling lies in, every door reads the entry as the file at its real path: its search roots, its project root and every manifest fact (dependencies, foreign libraries, `allow-internal`, `site-root`, `[lint] internal`, `[target]`) are the real package's. | Q1: P1, PK23 and PK27, a file has one package and one meaning. Q2: Node resolves the main module's symlinks by default and keeps `--preserve-symlinks-main` as the opt-out; Python puts the script's real directory on `sys.path` (not fetched). Q3: one fact, one producer: an entry's package derived three ways lets one run answer twice (the target from the real package, the imports from the spelled one). This is not PK27's refusal: PK25 refuses a second spelling made through an importing package, and a command line names a file that no package imports. The alternative, refusing an entry reached through a link into another package, gives up `ln -s ~/proj/tool.mdk ~/bin/`. Adopted by triage, Val unconfirmed. Sprint decision DR1 of `packages-every-door`. |
| PK38 | When the entry's real path and its spelling lie in one package (the canonical package roots are equal, as for a whole project reached through a directory link), nothing changes, byte for byte. | Q3: one package keeps one reading; PK18, paths print as the loader spells them. Adopted by triage, Val unconfirmed. Sprint decision DR2 of `packages-every-door`. |
| PK39 | For the entry, a package root is a directory that holds a `medaka.toml`, or the stdlib directory. A real path that lies under no package root keeps its spelling. | Q1: the graph is not decided before the entry is, which is the premise of PK26, and PK27 keeps the spelling of an import whose real path lies in no package. Adopted by triage, Val unconfirmed. Sprint decision DR3 of `packages-every-door`. |
| PK40 | An entry that is a link into the stdlib is the stdlib's file: its imports are the stdlib's. | Q1: PK23 counts the stdlib root as a package root. So the `import list` of a linked `hash_map.mdk` is the stdlib's `list`, not the project's. Adopted by triage, Val unconfirmed. Sprint decision DR4 of `packages-every-door`. |
| PK41 | The paths of a re-rooted entry's package are spelled relative to the working directory when the entry was spelled relative, and absolute otherwise; a diagnostic names a file by a path that reaches it. What is named after the command keeps the user's spelling: `build`'s default output and `medaka test`'s file label. | Q1: PK18 and `docs/spec/MANIFEST.md`, "Paths are printed as the loader spells them". Reversible. Adopted by triage, Val unconfirmed. Sprint decision DR5 of `packages-every-door`. |
| PK42 | `entryDirOf` (`compiler/driver/package_graph.mdk`) is the only derivation of the directory an entry's package is found from; every door that reads an entry's project, its search roots or its target calls it. | Q1: law A4 (`compiler/ARCHITECTURE.md`), one fact, one producer. Adopted by triage, Val unconfirmed. Sprint decision DR6 of `packages-every-door`. |
| PK43 | An exempt `medaka test` target's load faults are judged by the front phase as a non-exempt target's are: printed as `check` prints them, exit 1, and no engine runs. `medaka mcp`'s `medaka_test` returns the same diagnostic. | Q1: the exemption's contract, that it suppresses the typechecker's verdict and is not exempt from resolve, and `docs/spec/MANIFEST.md`'s rule that each message is what the compiler prints, which then holds for this door without an exception. Q3: one judge, and a scratch project never names itself to the user. Adopted by triage, Val unconfirmed. Sprint decision DR7 of `packages-every-door`. |
| PK44 | When a linted or documented file's project has a package fault, `lint` and `doc` print each fault as `check` prints it and exit 1; `doc` prints a load error's own text. `medaka mcp`'s `medaka_lint` returns the same diagnostic with `isError:true`. Neither verb reads past a package fault, which amends the reader sprint's "lint and doc read the remaining lines". | Q1: `docs/ops/CLI-CONFORMANCE.md` C3, an error exits 1, where the base's `lint` printed an error and exited 0. Q2: `cargo clippy` and `go vet` stop on a manifest error before linting (not fetched). Adopted by triage, Val unconfirmed. Sprint decision DR8 of `packages-every-door`. |
| PK45 | The libraries of a native link are those declared by every package of the build's graph (the root and each package `reachOrder` reaches), whether or not a module of it is imported. | Q1: P2 speaks of the packages "in a build", and the graph is already judged whole (a fault in a declared dependency that no module imports fails `check`). Q3: one in-process judgement before the compile, no new channel from the emitter child. Q2 is split (cabal links every `build-depends`' `extra-libraries`; rustc and Go link only what is used), so it does not decide. Victim: a dependency declared and never imported, whose libraries were not linked before. Alternative: only the packages whose modules load. Adopted by triage, Val unconfirmed. Sprint decision E1 of `packages-every-link`. MedakaLang/medaka#5233 (externs epic, decision D2(b) adopted by triage: the `FFI` label drives the link and the manifest supplies only a directory) will amend it when it lands. |
| PK46 | A library's search directory is the root manifest's alone. A dependency contributes its library names; its value is not used as a directory. When the root declares a name, its line decides for every package. This amends P7's last sentence: names travel, directories do not. | Q1: P7 ("a package is source and nothing else") and P8 (a fetched package stays inside its tree): a dependency's directory names either a binary inside a package or a place on its author's disk; §4 (a path line replaces a git line for local work) needs path and git dependencies to link alike. Q2: Cargo honours `[patch]` and `[profile]` from the root manifest only and warns on the others; a Rust crate without a build script names libraries (`#[link(name)]`) and no search path. Q3: one rule for path and git dependencies. Alternative (a one-line overturn): honour a path dependency's directory, resolved against its root. Adopted by triage, Val unconfirmed. Sprint decision E2 of `packages-every-link`. |
| PK47 | The link line carries one `-l` per name, at its first place in: the root's lines in order, then each dependency in `reachOrder`, its lines in order. | Internal and reversible. Adopted by triage, Val unconfirmed. Sprint decision E3 of `packages-every-link`. |
| PK48 | A library that is not found is an error naming the library, the manifest and line whose declaration decided it (PK46), where it was searched, and the root line to write: for a path dependency's directory, that directory spelled from the root project; otherwise `""` or a directory of the user's own. A dependency whose line has a non-empty directory the root does not replace draws one note (`W-FFI-LIB-DIR-UNUSED`), before `built …`; the not-found error carries the same remedy and the note is not repeated beside it. | Q1: MedakaLang/medaka#5329 (a dependency's `[foreign-libraries]` ignored) asks "at minimum" that the link error name the dependency. Q2: Cargo's ignored-section warning. Adopted by triage, Val unconfirmed. Sprint decision E4 of `packages-every-link`. |
| PK49 | A `[foreign-libraries]` value that is not a string, or a name or a value that holds a control character, in any package of the graph is an error of `build` naming that package's manifest, as the root's is. | Q1: PK32 and PK35, applied to every package read. Adopted by triage, Val unconfirmed. Sprint decision E5 of `packages-every-link`. |
| PK50 | `toml.parse` reads a key, and each segment of a header, as TOML 1.0 does: a bare key of `A-Za-z0-9_-`, a basic-quoted key with its escapes decoded, a literal-quoted key. Any other key text is refused at its line with a reason that says to quote it, and a decoded key or segment that is empty or holds `.` is refused. | Q1: TOML 1.0 "Keys" and "Table", and PK29 ("exactly the forms `toml.parse` reads"), whose premise is that a manifest is TOML. Q3: one key grammar for the reader, the graph and the opener rule. Victim: `stdc++ = ""`, read as the key `stdc++` before. A library name holding a `.` cannot be declared, because `toml.parse`'s flat names qualify a key with `.`. Adopted by triage, Val unconfirmed. Sprint decision N1 of `packages-every-link`. |
| PK51 | A dependency name has one spelling, the bare one: a quoted dependency key (`"json5" = …`) and quoted spellings of `dependencies` (`["dependencies"]`, `"dependencies".json5`) stay faults, judged on the key as written now that the key read is decoded. | The standing rule (PK31 and `docs/spec/MANIFEST.md`, "What the reader accepts"), not a new decision. Sprint decision N2 of `packages-every-link`. |
| PK52 | The key of a refused line is PK50's key, and a line without one opens nothing (`k # = """`). A multi-line string closes at the last three quotes of a run of up to five. | Q1: TOML 1.0. Adopted by triage, Val unconfirmed. Sprint decision N3 of `packages-every-link`. |
| PK53 | The package graph takes a line's key from the reader, and a `[dependencies]` line that opens a multi-line value is worded as an opener with `The lines after it are not read.`, whatever its key. | Q1: PK28 (one reader) and PK30 (an opener ends the reading, and says so). Adopted by triage, Val unconfirmed. Sprint decision N4 of `packages-every-link`. |
| PK54 | `build` judges the graph (every target) and `site-root` (every target) before the emitter and any target-specific step, and for a native build the plan's values and library probes after them. A fault prints as `check` prints it, or as the reader of that fact words it, alone, exit 1. On the `--json` route the graph and `site-root` are left to the emitter child, so that the diagnostic keeps its code; the library plan is read in-process on both routes. | Q3: one judgement, loud before the work. Q2: Cargo resolves the manifest and its `links` before compiling. Adopted by triage, Val unconfirmed. Sprint decision E7 of `packages-every-link`. |
| PK55 | The language server reads the stdlib, prelude and imports alike, from the root every other verb reads: `MEDAKA_ROOT`, else the binary's directory. The VS Code client sets `MEDAKA_ROOT` only when `medaka.root` is configured. | Q1: law A4 of `compiler/ARCHITECTURE.md` (one fact, one producer: the prelude already came from that root) and `docs/ops/DISTRIBUTION-DESIGN.md` D1 (the exe-relative default). Q3: one stdlib per process. Victim: the `"."` default, under which a server started in a checkout other than its binary's read one checkout's stdlib for imports and the other's for the prelude. Adopted by triage, Val unconfirmed. Sprint decision SV1 of `packages-every-server`. |
| PK56 | Every analysis of an open document judges its project's package graph and publishes the faults as `check` words and codes them, on the manifest and at the start of the document's first line, whether or not the document imports anything. | Q1: PK29 and PK30 (a refused line is refused on every verb that loads the project) and `docs/spec/MANIFEST.md` "Codes", which already stated the rule for the server. Adopted by triage, Val unconfirmed. Sprint decision SV2 of `packages-every-server`. |
| PK57 | The server percent-decodes every `file:` URI it receives and encodes every URI it sends. It names a file by its real path, except an open document, which it names by the URI the client opened it under (matched by real path). | Q1: the LSP specification's `DocumentUri` is an RFC 3986 URI that a client matches by equality, and POSIX resolves `..` physically, so a lexical normalisation is wrong across a directory link. Alternative (a one-line overturn): lexical normalisation of the loader's spelling. Adopted by triage, Val unconfirmed. Sprint decision SV3 of `packages-every-server`. |
| PK58 | A diagnostic is owned by the analysis that produced it: the package graph's faults on a manifest by the project whose graph was judged (its latest judgement replaces them), every other diagnostic, the at-entry copy on an open document included, by the open document whose analysis produced it. An open document shows its own analysis; a file that is not open shows, for each question asked of it (a module's diagnostics, the graph's judgement of a manifest, a `[target]`), the most recent judgement that stated it, so any project's analysis that finds a shared manifest fixed clears it; a closed document owns nothing. When a URI's shown set changes the server publishes it, `[]` when it is empty or when the URI no longer names the file. Amended by FIX-1 of `packages-every-server`: the union showed a fixed file faulted while an older owner's judgement stood. | Q1: the LSP specification (a publish replaces a URI's set, and the server clears it) and P2 (the graph is a function of the root manifest, so its faults on the manifest are the project's). Q3: one owner per fact, loud until fixed, cleared when fixed. The at-entry copy stays the document's on purpose: it stands for "this file was not analysed", and clearing it before the file is analysed again would show an unanalysed file as clean. Alternative (a one-line overturn): one owner per open document for everything, so that a fixed manifest stays shown until every open file of the project is analysed again. Adopted by triage, Val unconfirmed. Sprint decision SV4 of `packages-every-server`. |
| PK59 | A `[target]` that cannot be read (no `profile`, not a string, a control character, a name the table does not know, an unreadable manifest) is `R-PACKAGE-MANIFEST` at `<manifest>:<line>` (the `profile` line; the header when there is no `profile` line; no line when the file cannot be read), with its reason, on every verb that reads a profile: CLI prose in the graph's shape, one JSON document under `--json`, the MCP schema, the server's code and line. A `--target` value stays a usage error. | Q1: PK30 and PK36 (one fault, one wording; a refused `[target]` line is already the graph's `R-PACKAGE-MANIFEST`), `docs/spec/MANIFEST.md` "Codes" and `docs/ops/CLI-CONFORMANCE.md` §4 (exactly one JSON document under `--json`). Alternative (a one-line overturn): a new code for an unreadable `[target]`, as MedakaLang/medaka#4254 suggests. Adopted by triage, Val unconfirmed. Sprint decision SV5 of `packages-every-server`. |
| PK60 | A key the compiler reads (`[package] name`, `site-root`, `[target] profile`, a `[foreign-libraries]` name or value, `allow-internal`, `[lint] internal`) whose value is of another type, or that its reader refuses (a control character, an unknown profile), is a manifest fault, `R-PACKAGE-MANIFEST` at `<manifest>:<line>`, judged by the package graph and reported with its other faults on every verb that loads the project: the entry project's manifest for `site-root`, `[target]`, `allow-internal` and `[lint] internal`, every package's for `[package] name` and `[foreign-libraries]`. The first occurrence decides. A manifest's faults do not depend on the verb or its flags: `check --target native` on a manifest whose `profile = "nope"` is refused. This amends PK35 ("an error on the verb that reads it"), PK49 ("an error of `build`"; "the verbs that link nothing do not read it"), PK54 (`site-root` judged apart from the graph; on `build --json` it is now the child's `R-PACKAGE-MANIFEST`), PK59's door list (SV5, "every verb that reads a profile"), PK32's "on every verb that reads it" for a `[target]` `profile` and every-server's Out row on `lint`. | Q2: Cargo judges every key on every command and locates it (a bad `[profile.release] opt-level` and a string `[[bin]] test` are each `Cargo.toml:<line>:<col>`); Go stops every subcommand at a malformed `go.mod`; neither community regrets it. Q3: one verdict per manifest; `check` green and `build` red on one manifest line is a divergence the editor, through SV2, would hide. Alternative (a one-line overturn): PK35 as written, located on the verb that reads the key only (the shape MedakaLang/medaka#5487 asked for). Adopted by triage, Val unconfirmed. Sprint decision EK1 of `packages-every-key`. |
| PK61 | `allow-internal` and `[lint] internal` holding anything but a boolean (`"true"`, `5`) is PK60's fault; `false` declines, as before, and only the boolean `true` grants. A fault grants nothing. This amends PK35's first sentence ("any other value declines it"). | Q2: Cargo's `invalid type: string "yes", expected a boolean` at its line. Q3: `lint` silently ran without the rules asked for, and `check` accepted a manifest that declined a privilege the author wrote. The privilege posture (exactly `true`) is kept. Alternative (a one-line overturn): decline silently (PK35). Adopted by triage, Val unconfirmed. Sprint decision EK2 of `packages-every-key`. |
| PK62 | A `medaka.toml` that exists and cannot be read is `R-PACKAGE-MANIFEST` with the message `<manifest>: cannot read the manifest: <error>` and no line, for every manifest of the load, the root's and each dependency's. | Q1: P1 (a directory holding a `medaka.toml` is a package and the manifest is its statement); reading it as absent dropped its dependencies and libraries unread. Q3: `lint` was clean where `check` refused. Alternative (a one-line overturn): an unreadable manifest is an absent one (the graph before this sprint). Adopted by triage, Val unconfirmed. Sprint decision EK3 of `packages-every-key`. |
| PK63 | The server places every manifest fault on the manifest's URI at the line of the fault (0-based, column 0); a fault with no line is at 0:0; the copy on the open document stays at 0:0 (SV2). `check --json` keeps `"range":null`. This amends PK56's placement on the manifest. | Q1: `docs/spec/MANIFEST.md` "Codes" says a manifest fault "is located at the manifest line in the message", and SV5 already placed the `[target]` fault there. Alternative (a one-line overturn): every graph fault at the start of the manifest. Adopted by triage, Val unconfirmed. Sprint decision EK4 of `packages-every-key`. |
| PK64 | The language server refuses an internal extern as `check` does without `--allow-internal`: the stdlib's modules are trusted, the entry project's own modules when its manifest grants `allow-internal = true`, a dependency's never (P7). Hover and the query tools stay unguarded. | Q1: P7 and PK35, PK36: the manifest key is the project's grant, which the server can read; the comment's premise, that a server cannot see `--allow-internal`, predates the key. Q2: rust-analyzer, gopls and tsserver apply the project's configuration with the CLI's default flags, other flags being editor settings (secondary, relayed). Cost: at most 62 tracked files outside `stdlib/` and `compiler/` name an internal extern, and each is one `medaka check` refuses too. Alternative (a one-line overturn): unguarded. Adopted by triage, Val unconfirmed. Sprint decision EK5 of `packages-every-key`. |
| PK65 | A library that is not found names the deciding line (PK48), then every other package line that declares the name, each with its manifest, its line and the directory it wrote. The success path's note for a non-deciding line is not repeated on the error path. | Q1: PK48 (the error names the line that decided and where it searched, so the user can choose); the error left the other declaration unsaid. Reversible wording. Adopted by triage, Val unconfirmed. Sprint decision EK6 of `packages-every-key`. |
| PK66 | A remedy never names a directory the reader refuses (a control character in the spelled path): the error asks for a directory of the user's own, as for a fetched package. A fault of the graph prints control bytes escaped, in a refused line's text and reason, in the key a multi-line value opens, and in a dependency name. | Q1: PK26 (a fault's remedy must be a line the graph accepts) and PK32 (no fault text holds a control character, as a name is already printed). Adopted by triage, Val unconfirmed. Sprint decision EK7 of `packages-every-key`. |
| PK67 | `allow-internal` and `site-root` are read in no section whose keys are names, `[dependencies]` and `[foreign-libraries]`, and in every other section as before. A library may be called `site-root` or `allow-internal`, and its line is judged as a library line only. This amends PK36's "any section but `dependencies`". | Q1: PK36's reason for skipping `[dependencies]` (a key there is a name, and a package may be named `allow-internal`) holds for a library name as much. Q3: the library line `allow-internal = "x"` was faulted "not a boolean", and a `[foreign-libraries]` line `site-root = "vendor"` would have set the build's `site-root`. Alternative (a one-line overturn): the reader scope of PK36 as written. Adopted by triage, Val unconfirmed. Sprint decision EK8 of `packages-every-key`. |

## 8. Order of work

Status: step 1 landed in MR !17, sprint `packages-one-name-one-root`; what it enforces and leaves open (the key equal to the package name, a required manifest, one reader) is in `docs/spec/MANIFEST.md`.
Status: step 2: sprint packages-git-sources, MR !30; git sources, the cache and `medaka fetch` are in `docs/spec/MANIFEST.md`. The key equal to the package name (PK3) and a required manifest (P1) are still not enforced.
Status: step 3: sprint packages-medaka-add, MR !38; `medaka add` and the project walk from a subdirectory are in `docs/spec/MANIFEST.md`. Steps 1-3 have landed: the order of work is complete. PK3 and a required manifest remain open.
Status: post-design: sprint packages-one-file-one-package, MR !45; the extent of a package (P1: PK23 to PK27) is in `docs/spec/MANIFEST.md` (I5). PK3 and a required manifest remain open.
Status: post-design: sprint packages-one-manifest-reader; step 1's "one reader" is done: `compiler/support/manifest.mdk` reads every manifest through `stdlib/toml.mdk` (PK28 to PK36), the forms and faults are in `docs/spec/MANIFEST.md`. PK3 and a required manifest remain open.
Status: post-design: sprint packages-every-door; every door into a load judges the entry's package and words its faults as `check` does (PK37 to PK44). PK3 and a required manifest remain open.
Status: post-design: sprint packages-every-link; every package's `[foreign-libraries]` names reach a native link and the root's directories alone are searched, `build` judges the graph, `site-root` and the libraries before the emitter, and a key or header segment is read as TOML reads it (PK45 to PK54). A native `medaka test` of a project that declares a library still does not link it. PK3 and a required manifest remain open.
Status: post-design: sprint packages-every-server; the language server reads the stdlib `check` reads, judges every open file with its project's graph, names files by URIs an editor holds and clears what it published, and a `[target]` that cannot be read is a located `R-PACKAGE-MANIFEST` on every door (PK55 to PK59). PK3 and a required manifest remain open.
Status: post-design: sprint packages-every-key; every key the compiler reads is judged by the package graph on every verb that loads the project, a boolean key holds a boolean, an unreadable manifest is a fault, the server places a manifest fault at its line and refuses internal externs from the manifest's grant, and a library not found names every declaration, the root's own line included (PK60 to PK67). PK3 and a required manifest remain open.

1. **Make path dependencies obey P2 to P4.** This closes #5351 (same dependency name at
   two paths), #5341 (dependency name takes over a namespace), #5352 (undeclared
   dependency accepted by import order) and #5342 (missing dependency reported as
   unknown module). It needs no new surface and is worth doing whether or not the rest
   follows. It should read the manifest through one reader, which settles #4863
   (loader scanner and the toml module disagree), and it is the occasion to write the
   schema document #2105 (no manifest schema doc) asks for.
   Status: the one reader was not done in step 1; the sprint `packages-one-manifest-reader`
   did it (PK28 to PK36), and `docs/spec/MANIFEST.md` is the schema document.
2. **Git sources.** The manifest reader accepts P5; a git dependency resolves to its
   cache directory or to the P6 error; `medaka fetch`. Tests fetch from repositories
   created on local disk, so no gate needs the network.
3. **`medaka add`.** Writes the line from a URL and a ref (§3, PK14 to PK17), and finds the
   project from a subdirectory (PK18), the walk `add` needs to find its manifest.

Step 1 changes which programs are accepted. The in-tree projects (`sqlite/` on
`parsec/`) already satisfy P2 to P4, so nothing in the tree should move; a census
before the rejection is switched on confirms that.
