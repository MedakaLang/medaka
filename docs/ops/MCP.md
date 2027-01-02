# MCP.md — `medaka mcp`, the LSP-for-agents

There are two ways to run it. `medaka mcp` is a server for the one checkout whose
compiler it is. The **agent service** (`agent-service/`, installed once per user)
sits in front of it: it keeps one connection open and asks the right compiler for
each call. Sections 1, 2 and 5 hold for both. The design is in
[MCP-AGENT-SERVICE.md](../design/MCP-AGENT-SERVICE.md).

**Status:** IMPLEMENTED. This doc covers wiring the server into the Medaka repo for
coding agents and how to use it.

---

## 1. What it is

`medaka mcp` is an MCP (Model Context Protocol) server that talks JSON-RPC 2.0
over stdio — one newline-delimited JSON object per message, exactly the shape
`compiler/tools/mcp.mdk` implements (each tool is a `compiler/tools/mcp_*.mdk` module). It exposes the compiler's own
checks/queries to coding agents: think of it as an LSP, but shaped for an
agent's tool-call loop instead of an editor's request/notification loop. It
negotiates the client's requested protocol version (falling back to the
newest it knows) and advertises five tools via `tools/list`. Its `initialize`
answer has `instructions`: a paragraph on when a tool does better than the shell,
which a client shows its model before any tool is called (and alone, when the
client holds tools back until they are searched for).

**Prefer these over grep/Bash for the jobs they cover.** Each tool's own
`description` (visible over `tools/list`) is written DIRECTIVELY — it says
*when* this tool is the first choice, not just what it computes — because the
default failure mode is reaching for `Grep`/Bash even with a working
semantic tool present (industry-wide; see
[anthropics/claude-code#32599](https://github.com/anthropics/claude-code/issues/32599)
and #847).

A client that has to know which compiler answered can ask for it: see the
[worker boundary](../design/MCP-WORKER-PROTOCOL.md).

## 2. The five tools

Each appears to an agent as `mcp__medaka__<tool>` once the server is wired in.
Full argument schemas are self-described over `tools/list`; this is the short version.

`medaka_check` and `medaka_find` are marked in that list (`"_meta":
{"anthropic/alwaysLoad": true}`), so Claude Code gives a session their
descriptions and schemas from its start. It gives only the names of the others,
among the names of every other deferred tool, and a call of one takes a search
for it first. In the sessions of 2026-12-22 to 2026-12-27 that had the server no
agent made that search, in 11,500 tool calls. The mark costs every session and
subagent the two descriptors, 3.9 KB. Whether it brings calls is read with
`scripts/agent_usage.py` (§6).

| Tool | Args | What it does |
|------|------|---------------|
| `medaka_check` | nothing; or `file`, `paths` or `source`; with `dependents?`, `since?`, `fix?`, `lint?`, `limit?` | Type-check and report diagnostics. With no file, check the change (below). `fix` formats first, `lint` adds the style findings |
| `medaka_find` | `name`; or `file`, `line`, `col` \| `symbol`; or `handle`; with `what?`, `limit?` | Every use of a name (the default), its definition (`what: "definition"`) or the instances of an interface, a type or a method (`what: "impls"`), by binder identity, not spelling. Where several declarations have the `name`, a `file` beside it means those the file declares; a `name` beside a `line` is looked for on that line, as `symbol` is |
| `medaka_find` | `query`, `file?`, `scope?`, `kind?`, `body?`, `limit?`, `cursor?` | Search the project's declared names (or the library's); each row has a signature, doc comment, location and `handle` |
| `medaka_find` | `file` | The outline of a file: its top-level declarations with source ranges |
| `medaka_find` | `file`, `what: "uses"` | How much the project's other files use each name the file exports, an import counted as a use, and which they use nowhere. A name is said to be used nowhere only where the index accounts for every place spelled like it; a field that another record shares is listed as not decided |
| `medaka_explain` | `file`, `line`, `col` \| `symbol` | The type at a position, and which `impl` a use there takes and why, from the typechecker's record |
| `medaka_explain` | `file`, `line?` | Every dispatch of the file, or of the line, in source order, each with the `impl` chosen and why. Of a whole file, those the library alone answers (a number literal, the `String` handed to `println`) are counted and not listed; at most 120 are listed, and the answer says to give a `line` for the rest |
| `medaka_rename` | `newName` with `name`, `handle` or `file`, `line`, `col` \| `symbol`; `dryRun?`, `mentions?`, `limit?` | Rename one binder in the whole project and write the files, once the result is checked; or a refusal with its place, and nothing written. Doctests that use it are edited, and so are the comments and test titles that can only be about it and write it as code |
| `medaka_test` | `file`, optional `engine` (`native` default, or `eval`), optional `filter` | Run a file's doctests, property tests and `test` blocks, as `medaka test <file>` does, held to no policy (section 3). `filter` runs those whose name holds the text. The text names each failure with what it compared, and counts the passes |

`medaka_find` decides by its arguments. With `name`, `line` or `handle` it looks a
symbol up, and `what` is `"uses"`, `"definition"` or `"impls"`. Otherwise it
searches with `query`, or outlines `file`. With none of them it is an argument error.

A call of one of these names gets an error result that names the tool to call
instead, such as ``medaka_fmt is medaka_check, with `fix` in this server``:

| Gone name | What answers now |
|-----------|------------------|
| `medaka_symbols` | `medaka_find`, with `query` or `file` |
| `medaka_definition` | `medaka_find`, with `what: "definition"` |
| `medaka_references` | `medaka_find` |
| `medaka_implementations` | `medaka_find`, with `what: "impls"` |
| `medaka_type_at` | `medaka_explain` |
| `medaka_explain_dispatch` | `medaka_explain` |
| `medaka_fmt` | `medaka_check`, with `fix` |
| `medaka_lint` | `medaka_check`, with `lint` |

**Positions.** In arguments, `line` counts from 1 and `col` from 0 in UTF-16 code
units, the default LSP encoding. A text answer prints a place as `line:col` the same
way, as `medaka check` does. A document keeps language-server ranges, both numbers
from 0; the `edits` of a rename are such ranges. The `symbol` argument
avoids counting columns. LF, CRLF and lone CR end lines; positions must be valid
boundaries through EOF, and a column inside an astral character's UTF-16 surrogate
pair is invalid. Parse errors and formatter errors follow the same rule.

When the `medaka_test` typecheck gate rejects a program, `typeError` contains
diagnostic messages without human location prefixes and `typeDiagnostics`
contains the gate's structured diagnostics and UTF-16 ranges. Setup failures
remain verbatim text in `typeError` without structured ranges and may contain
human-formatted locations.
A manifest fault (a refused line, a missing path dependency, a `[target]` that cannot be
read) is neither: `medaka_check` returns its schema document for it, one diagnostic coded
`R-PACKAGE-MANIFEST` with `range: null`, filed under the manifest and with `isError` set,
since no file of the project was checked;
`medaka_test` puts the manifest's located text (`<manifest>:<line>: ...`) in `typeError` and
the same diagnostic in `typeDiagnostics`.
Malformed entry source also returns structured parse diagnostics before the
test gate, and leaves the MCP session open.

A program `medaka_test` runs gets an empty standard input, never the server's request
stream. With `engine: "eval"` its examples and properties run in child processes, so one
that ends the interpreter (an extern it does not have, such as `readFile`, or a panic)
ends that child alone: it is an `error` row that names the extern or quotes the abort, and
the ones after it still run.

Inline `source` is checked in no project: the working directory's `medaka.toml` is not
read and a module of the working directory is not found. Its imports are the stdlib's, so
an unknown module is `R-MODULE-LOAD` `unknown module: <name>; available modules: …`, and
a name a stdlib module does not export is `R-PRIVATE-NAME`
``module `list` has no export `nosuchname` ``, as `medaka check` words them. The
diagnostics are filed under `<source>`.

`medaka_find` names an absolute `file` in a list of uses as the language server names
it (`file:///…`); a relative one keeps `file://` plus the relative path (`./a.mdk` is
answered as `file://./a.mdk`; a path under a directory, such as `sub/a.mdk`, as
`file://sub/a.mdk`). A relative `file` is a path, never a URI scheme: one with no `/`
in it (`a.mdk`), or with a `:` before its first `/` (`proj:x/main.mdk`), is named with
`./` in front (`file://./a.mdk`, `file://./proj%3Ax/main.mdk`), so it answers as
`./a.mdk` does. `medaka_explain` reads its `file` by the same rule.

For a file request, `medaka_check` reads verified syntax and checked interfaces
for imported stdlib modules. A missing file falls back to source for that stage.
If a file fails validation, the tool uses the source and includes the reason in
`result.staleStdlibInterfaces`. With `MEDAKA_STRICT=1`, that request returns
a tool error. The server continues handling subsequent requests.

### Checking a change

`medaka_check` with no `file`, `paths` or `source` checks what changed:

- **Changed** means the `.mdk` files under the server's working directory that differ
  from the commit `since` (default `HEAD`; `origin/main` covers a branch's whole
  change), and those git neither tracks nor ignores. A deleted file is not one.
  Outside a git repository the call is an argument error that says to pass `paths`,
  the files edited, which are checked with their dependents.
  With nothing changed the answer starts `Nothing to check:`. `since` names one
  commit, in any way git takes one. A range is refused, with what to give instead
  (`HEAD..` is given as `HEAD`, and for `main...HEAD` the commit that
  `git merge-base main HEAD` prints), since git would compare its two ends and leave
  out the edits of the working tree.
- **Which repositories are asked.** git lists nothing inside a submodule or a nested
  repository, so each is asked for itself. One rule (`compiler/tools/repo_listing.mdk`)
  says which: the repository the working directory is in, from that directory down, and
  each one that stands below it, either a submodule that is checked out or a nested
  repository the one around it does not track and does not ignore, however deep one
  is inside the next. Every search below for files, manifests, links or ignored
  manifests reads that one listing, so what is said of a file or a manifest git lists
  holds in each of them. A repository that git cannot list makes the call an error.
  Whether one differs is asked of that one, and never read from what the repository
  around it says. A submodule that is not checked out and holds files all the same is
  named under `INCOMPLETE:`.
- **No setting of git changes what is asked.** Every `git` command of the search is
  started in one place (`gitRun` in `compiler/tools/repo_listing.mdk`). What a submodule is
  set to ignore (`diff.ignoreSubmodules`, `submodule.*.ignore`), which untracked files
  are shown (`status.showUntrackedFiles`), and how paths are written, ordered or matched
  (`diff.relative`, `diff.orderFile`, `core.quotePath`, `GIT_LITERAL_PATHSPECS` and its
  kin) have no effect, in the repository or in one inside it, and nor have replaced
  objects. `GIT_DIR`, `GIT_WORK_TREE`, `GIT_INDEX_FILE` and the other variables that name
  a repository are not read: the repository is the one the directory is in. What git is
  told to ignore (`.gitignore`, `.git/info/exclude`, `core.excludesFile`) does count.
- **The whole repository is asked what changed, and then divided.** What is under the
  working directory, or reaches it, is checked; the rest is named. `Nothing to check` is
  said when neither has anything.
- **A change outside the working directory is named, not checked.** When a source, a
  manifest, a link or a repository that is not under the working directory changed in
  the same repository, a line says so, after `Nothing to check` as well:
  `INCOMPLETE: these paths outside the working directory changed as well, and neither
  they nor the files that depend on them were looked at`. A link there to a changed
  file counts as well, and one that leads to what git ignores has a line of its own.
  Called from the top of the repository, the check has none. With the working directory in a submodule
  or a nested repository, the repository around it is not asked. A new empty directory
  outside the working directory is not named, since git does not see one.
- **A changed manifest is a change to its project.** A `medaka.toml` under the
  working directory that differs from `since`, is new, or is gone decides the
  target and the dependencies of the files of its project, so each of them is
  checked: `Checked the 12 files of the project, whose medaka.toml changed`.
  They are files asked for, so `limit` and `seconds` do not bound them. A
  project so checked has `manifestChanged: true` in its member of `projects`.
  Where a manifest is gone (deleted, or renamed), the files it held are checked
  in the project above it, or each as a program of its own when there is none.
  The nearest manifest above the working directory counts as one under it
  does, as far up as the top of the git repository. A manifest git ignores
  by its own name is in no commit, so whether it differs is not known and it
  is taken as changed (`Taken as a changed manifest, since git ignores it`),
  on every call, and so is each manifest that depends on its package. One that
  git ignores with the directory it is in is found only where git lists a file
  of that directory. A project's walk
  enters no directory whose name starts with a dot, so a `.mdk` file git
  lists in one is checked as a program of its own (`Checked alone`), under
  the manifest above it. A link there to a file of the project is such a
  program too: it reads its imports from the link's directory, so two links
  to one file in two directories are two programs, each checked. When the
  manifest did not change, such a file is
  checked alone if one of its imports reads what the change reaches: a
  changed file of the project (one in a dot directory as well) or a file
  that depends on one, a package the change reaches, a path that is gone, or
  another such file that does
  (`In a directory whose name starts with a dot … an import that names what
  the change reaches`). What an import reads is found as a load finds it, from
  the file's directory and those above it, so a file that imports the library's
  `map` does not read a changed `src/map.mdk`. A file in a dot directory with no
  manifest above it is found as the other files with none are. A call bounded by
  `seconds` names the ones it did not reach, the importers of a path that is gone
  among them. A changed manifest whose project holds no file is
  judged for itself: `Checked 0 files`, with what is wrong in the manifest.
- **A path that is gone, or stands for something else, is a change to the
  files that import through it.** An import reads a module through a path: a
  file, the directories above it, a link, a submodule. When one of these is
  gone or stands for something else, the import reads another module or none,
  and the file that writes it did not change. So every file under the working
  directory with an import that could have read a module at that path, or
  through it, is checked as a changed file, with its own dependents: `The 2 files
  under the working directory whose imports name util are checked as changed
  files.` An import `a.b` could when the path ends in `a/b.mdk`, or in `a` or
  `a/b` for one that is no file, and what is before that is a directory the file's
  imports can be read from: any directory of its project, since a program in any of
  them can reach the file, or, with no manifest above it, its own directory and
  those above. An import through a dependency is matched by what follows the
  dependency's name, wherever the path is, so one of another package's modules of
  the same name is checked too. When a manifest above the working directory, inside the same git
  repository, governs it, the files of that whole project are searched, those
  above the working directory included, and the line names the project: `The
  1 file in the project at ..
  whose imports name util is checked as a changed file.` The paths are:
  - a `.mdk` file, a directory, a link or a submodule that was deleted or
    renamed (`src/util.mdk is gone.`);
  - a link that changed, or whose way to what it stands for meets a changed
    path of the repository: the link is followed one step at a time, through
    links to links and links to directories, and a change on, under or above
    any step counts (`app/util.mdk is a link, and what it stands for
    differs.`). The path through the link is a changed file too. A link that
    leads out of the repository is named under `INCOMPLETE:` and not entered;
  - a link that did not change and has a path git ignores on the way to what it
    stands for, or at the end of it: no commit holds such a path, so whether it
    changed cannot be told, and the link is taken as changed on every call
    (`m.mdk is a link to what git ignores, so whether that differs is not known,
    and it is taken as changed.`). One to a directory counts only when an import
    goes through it. A link that did not change and leads out of the repository
    is no change: what is outside the repository is no part of one;
  - a submodule, or a git repository nested in the working directory and not
    tracked, that differs. git says only that it differs, so every `.mdk` file
    git lists in it is taken as changed (`dep is a git repository of its own,
    and differs: every .mdk file git lists in it is taken as changed.`). A
    submodule that is not checked out is said to be so;
  - a path that was a file or a link and is a directory now (`lib is a
    directory now, and was not one.`), or was a link or a repository and is a file;
  - the directory of a `medaka.toml` that is new or gone. A new one takes the
    files under it out of the project above, and every file of that project is
    checked as well, or, with no project above, each file of the repository that
    imports through the directory; the files under a gone one are checked as changed
    files, those outside the working directory as well when it governed the
    directory from above. A directory named `medaka.toml` counts as a manifest.

  git is asked only for names: the paths that differ, and the paths it
  tracks, or neither tracks nor ignores. The files are read by the tool, and
  their imports are the ones the compiler's parser finds, as a load would
  spell them, so an import is found however it is spaced or placed, and no
  attribute or setting of a file in git hides it. A file that holds none of
  the names is not parsed. A file that does not parse is taken to import
  nothing: every load that reads it fails in it, before the change and after.
  A file that is a link is read under the link's own path, wherever the link
  leads; the files under a link to a directory of the repository are read
  under the link's path as well as their own. A link to a directory outside
  the repository is named under `INCOMPLETE:` and not entered. A file git
  lists in a directory whose name starts with a dot is searched as the
  others are, and so is one in a submodule or in a nested repository. A file git
  ignores is not searched, and no change to one is seen but through a link. If git
  cannot list the files, the answer says `INCOMPLETE:` and why.

  What differs is what git says differs. A file git is told to leave out of
  its comparison (`git update-index --assume-unchanged` or `--skip-worktree`, or
  `core.ignoreStat`) is not a changed file here. When it is there, it is named
  under `INCOMPLETE:`; one that is absent is not, since a sparse checkout leaves files out so.
  A file whose change a `filter` attribute removes is not a changed file, and is not
  named. A changed path whose name is not UTF-8 is named under `INCOMPLETE:`.

  A manifest under the working directory, or above it inside the same git
  repository, with a dependency at such a
  directory, link or repository, or under one, is a changed manifest: its
  dependency reads another package now. So is a manifest with a dependency whose own
  manifest was edited, which can be another package under another name, and a
  manifest whose dependencies lead to such a directory or package through
  other packages, however many: a package's name and its own dependencies
  are judged in every build that reaches it, whether or not a file imports
  it. The packages between are read where they are, so one git ignores, or
  one outside the working directory, is passed through. So is a manifest with a
  dependency found by way of such a path and not under it: `../x/../dep` is found
  by way of `x`, and names another directory, or none, once `x` is removed or
  stands for another (`Taken as a changed manifest, since the path of a dependency
  of it goes through x, which is gone or stands for something else`). The manifests asked
  are those git lists under the working directory, in every repository asked, and
  those above the working directory; a project elsewhere in
  the repository that depends on the package is not looked for. The dependencies are the ones the
  loader reads from the manifest; any other quoted text of the manifest is
  taken as a path as well.

  A directory or a module that has the name of a dependency is a change to
  the project too. A load refuses a dependency `util` when the package that
  declares it, or the build's root package, has a directory `util` or a file
  `util.mdk`, since an import could mean either. So a manifest asked is taken
  as changed when such an entry is there and the commit `since` does not hold
  it: one that came since, one git does not track or is told to ignore, an
  empty directory, which git does not see at all, or a directory where the
  commit holds a file. A directory with a manifest of its own is a package
  and is not one; one whose manifest was removed since is new. A link at that
  path counts as held when the commit holds the link, each link on the way to what it
  stands for now, and that directory or file: one that led nowhere, until a directory
  came where it leads, is a new entry. Inside a submodule the
  commit asked is the one that `since` records for the submodule. This is
  looked for in every call, with nothing else changed.

  A manifest in a git repository of its own that differs is taken as changed
  as well, as each `.mdk` file there is, and so are the files and manifests
  of the repositories that one records as its own in turn.

  A manifest that is taken as changed for one of these reasons, and is not
  itself edited, is not named in the `Changed:` line. The reason has a line
  of its own that names the manifests, the first twenty of them: `Taken as a
  changed manifest, since util has the name of a dependency, and the commit
  HEAD does not hold it: medaka.toml.` Its project's line reads `the 2 files
  of the project, taken as changed`, and its member of `projects` has the
  reason as `takenAsChanged` in place of `manifestChanged`.
- **Dependents are checked by project.** Each changed file under a `medaka.toml`, or in
  the stdlib, is checked with every file of its project that depends on it, in one
  process. In a project, an import through a link reads the file the link stands
  for, so what imports through the link depends on that file. A program that a link
  in another directory starts reads its imports from the link's directory, and is
  not checked as that program: the project's part of the answer names the link under
  `INCOMPLETE:`.

  A project with more files and directories than one call reads is `INCOMPLETE` too. What
  git ignores does not bring a project over that limit: a directory in which git ignores
  everything, and that holds no `.mdk` file and no `medaka.toml`, is then left out and
  named.

  A file with no manifest above it has no project to say what depends on it, so its
  readers are found by their imports: a file under the working directory with no
  manifest above it, whose import of `a.b` names the changed file from the file's own
  directory or one above it, reads it, and so does what reads that file, and so on,
  however long the chain (`2 files with no manifest above them read a changed file
  through their imports.`). A file is one file under every path that leads to it: a
  reader is found through a link to the changed file, or to a directory above it, as
  through the file's own path. A file read through a link in another directory is a
  reader there as well: a program that starts at the link reads other imports.

  Such a file reads its imports from the directory of the program that reached it. So
  the files among these that start a program, by declaring `main` or by being a test
  file, are checked first, each alone (`Checked alone, with no project manifest above
  them:`). A file that has a project above it which did not read it, because the
  walk leaves it out or stopped at its limit first, is checked the same way and named
  apart (`Checked alone, as the project above it did not read it, …`). A check that
  starts in a file's own directory reads every import as a
  check of that file alone does, so a file such a check read needs no check of its own
  (`Checked by a check that started in their own directory:`). Any other file is
  checked alone as well. A file that a program in another directory reads can have two
  answers: `sub/a.mdk` read by `main.mdk` takes its `import c` from the directory of
  `main.mdk`, and checked alone from `sub/`. The program's answer is the one counted.
  An error the file has only alone, while a program that reads it has none, is listed
  under `Not counted as errors.`, with that program, and does not change the exit
  status. When a call's `seconds` end before the programs are checked, such an error
  counts. `medaka check --changed` makes every check; a `medaka_check` call
  always checks the changed files, checks their readers while its `seconds` last, and
  names the ones it did not reach under `INCOMPLETE:`. With several projects, each
  part starts `In <root>:`.
- **A project that reads a changed one is checked too.** When a changed file is in a
  dependency of the project at the working directory, or of the project its own project
  lies inside, the files of that project that import a package the change reaches
  (the changed project, or one that depends on it) are checked
  with their dependents, under a line `In <root>:`. Its member of the document names
  them in `importers`, with `reachedPackages`. They count as files asked for, so
  `limit` and `seconds` bound their dependents and not them. The same holds of
  each project whose manifest git lists under the working directory. Each such
  project that depends on a reached package is read to find those files, which
  takes about the time a check of it does: a `medaka_check` call reads them
  while its `seconds` last and names the rest under `INCOMPLETE:`. The project
  at the working directory and the one a changed project lies inside are
  always read. An error in
  a file of one project that another project's part reads is told under the
  project the file is in, and the other part says how many it left to it. A
  project elsewhere in the repository that depends on
  the changed one is not looked for. A program in a dot directory is found
  among the `.mdk` files git lists there, in whichever repository.
- **A program is checked as a program.** A changed file, or a dependent, that declares
  `main` is checked on its own as `medaka check <file>` checks it, whatever else imports
  it: what its `main` gives, and under a target profile what the profile grants it. Where no
  program was checked, the answer says that the profile judged nothing. A
  changed program is always checked so. A dependent one that a bound leaves out is
  counted among the checks left, and is named in `asModulesOnly` when another check
  read it.
- **Errors are reported wherever they are, warnings only in the files asked for.** A
  line counts the warnings left out elsewhere.
- **One mistake is counted once.** One that shows at several places has a line and a
  diagnostic for each, with its own `fix`. Those after the first have `repeatOf`, the range
  of the first, and end `(the mistake at <line:col> again)`; no count includes them.
- **A name nothing binds is answered with its import.** The compiler's own help names
  the modules it loaded and the library's. For a value, a type or a constructor that
  only a module of the project the file does not import declares, the project's index
  adds the `help`: ``add `import lib.{shout}` `` (for a constructor,
  `import lib.{Shape(..)}`), or, where its module does not export it, where it is
  declared. Where the library exports the name too, the project's module is named
  before the compiler's advice (`compiler/tools/import_hints.mdk`).
- **One load for the dependents.** A file is checked through a program or a test that
  loads it. The programs and tests that depend on the files asked for are loaded
  together, from one file that imports each of them and that is never written, so a
  module they share is checked once: a file that half of a large project imports is
  checked with its hundred tests in the time of two or three checks of one program.
  What a check finds in a module is the same in that load as in a check of each
  entry. A verdict on a whole graph is not: two impls that overlap, or one C symbol
  that two modules bind at two signatures, do so in the load of each program that
  reads both, and the load of every entry together cannot say which those are. With
  one of these two verdicts the load stands for no entry, and the
  entries are checked one by one. The project's member of the document says how
  many entries were loaded together in `checkedTogether`.
- **Entries checked one by one.** An entry is left out of that load and checked alone
  when a file of its load imports another file beside it than below the project,
  when its path spells no module, when a file it reads cannot be parsed, and under a
  target profile, which judges each entry. A program whose `main` gives a value is
  in the load and is checked alone too, since only a check of the program says
  whether that value can be shown. The checks the files asked for need are always
  made. A further one is started only within 60 seconds of the call's start, which the
  search for what changed is part of, and
  only while the checks load no more than `limit` files in all, 5000 by default; a
  project too large for one load within `limit` is checked entry by entry. A
  dependent left out is listed on a line that starts `INCOMPLETE:`, the answer's
  first, which says how
  many more checks reach the rest and which bound stopped the call. A file of the
  project that does not parse is listed on such a line too, unless a check read it
  and reported its error: whether it depends on the change is not known. A project
  is read by a walk of its directory that stops after 100000 entries, ignored
  files and directories included. When it stops, an `INCOMPLETE:` line says that
  some files of the project or of its dependencies were not read, and the project's
  member of the document has `fileLimitReached`: a file that was not read is no
  dependent of the change here, and nothing found of such a project is kept for the
  next call. A test file depends on the file it is the sibling of when it imports it, as
  any file does. A program
  that was checked only as a module of another load, so that its `main` was not
  judged, is listed on a line of its own
  and in `asModulesOnly`. A server keeps what its checks found while no file
  changes, so the same call goes on from where the last one stopped. The project's
  member of the document has `checksMade`, `checksLeft` and `stoppedAfterSeconds`,
  which is `null` unless time stopped the call. `medaka check --changed` has no bound
  of time. Files whose types were not checked, because a name does not resolve, are
  listed too.
- **Tests.** A line names the `_test.mdk` files among the files checked and their
  dependents. The check does not run them.
- **Errors end the answer.** When a check found one, the lines about tests and about
  files that were not typed come before the errors and name at most 3 files each, and a
  project with an error comes after those with none. The document has the whole lists.
- **`fix: true`** formats the changed files in place before checking them, and its
  report comes first. Without `fix`, the files that are not formatted are named and
  nothing is written.
- **`lint: true`** adds the style findings of the files after `Style: `.

`file` or `paths` checks those files the same way, without the `Changed:` line, when
they are in a project: `dependents` is then true unless the call says `false`, which
checks each file alone with what it imports. A file under no manifest is checked
alone. The check of a project is the one a session repeats cheaply: it serves the
modules whose source and imports did not change from the check before, where a
check of a file alone starts over. A change of `area` that one caller no longer fits answers like this:

```
Changed: shapes.mdk
Checked 1 file and the 2 files that depend on it, with this compiler and no target profile: 2 errors.
Tests that reach these files: shapes_test.mdk
shapes_test.mdk:3:14-3:27 error T-TYPE-MISMATCH: type mismatch: Bool vs Expectation
main.mdk:3:7-3:14 error T-NO-IMPL: no impl of Display for (Int -> Int)
```

The command line has the same check as `medaka check --changed [--since REV]`. It
prints the same text and exits 1 when the text holds an error. It takes no file and
no other flag. In a repository with no commit, either compares with the empty tree
and says so, unless a commit is asked for.

**Position addressing (#849).** Where a tool takes a position, give `line` plus
`col` or `symbol` (a name to locate on that line, so a caller that
can't count characters reliably doesn't have to). `symbol` is resolved server-side
against the identifier tokens of the queried line, so a word in a comment or a string
is not one; a name matching more than one identifier on the line reports each match
rather than guessing. With both, the name decides and `col` chooses among its places
on the line, the nearest, so a column counted from 1 still finds the name.

**Names.** A `name` may be written with its module, its owner or a kind before it
(`map.get`, `Gate.name`, `field Gate.name`), and a module as code qualifies by it,
`HashMap.get` for `hash_map`. With `file`, it may also be written as that file
writes it: under `import map as M`, `M.get` is `map.get`. A miss (an off-identifier `col`, a `symbol` absent from the
line, or a `line` past EOF) is an actionable result naming the identifiers on that
line, never an empty or `null` result.

**Addressing by name.** `medaka_find` and `medaka_rename` take a `name` in place of a position: a declared name, exactly as written.
The project searched is the one holding `file`, a path, when it is given beside
`name`, else the server's. A name of the project is preferred to one of the library.
To narrow a name several declarations have, write before it the dotted path of its
module, of its owner (a field's record, a method's interface) or both, and a kind
word: `map.get`, `Gate.name`, `field tools.gate.Gate.name`. A name that still means
several is answered with each candidate and the `name` that means it alone (`address`
in the document); `medaka_rename` refuses it with the same list. A name nothing
declares is answered with the declared names that hold it, at most 8, each written
as the `name` that means it. A local has no declared name: give `file`, `line` and
`symbol`. A name whose uses are asked for and that no file of the project uses is
said to be that (`unused` in the document), where the list would be empty: the
library's own files are not listed.

**Navigation (#850, #4772).** A `medaka_find` lookup or search answers from one
snapshot of the project: the text of its files and of the library it reads, as they
are on disk at the call. What a name means is the reference index's answer
(`compiler/tools/refindex.mdk`), never a match by spelling. A session keeps a
snapshot, and what a check of it found, for as long as what a load can read is
what it was (`compiler/tools/load_reach.mdk`): every directory, source and
manifest of the project, of each dependency and of the library, and of each place
a link in one of them leads into, with the package around that place and its
dependencies. A directory that holds a manifest of its own is read when a
dependency names it or a link leads into it, and an entry whose name begins with
`.` when a link leads into it.

- A **`query` of several words, or a type,** is a search by words: the declarations
  whose name, signature and doc comment together hold the words, in the project and
  the library unless `scope` says otherwise (`join strings separator`,
  `List a -> Int -> Option a`). A word is an identifier of two letters or more, in any
  case, so a type variable and an arrow are none, and a small word such as `the` is
  left out. It is held as a whole word: a plural for its singular, and a part of a
  camel-case name for the name, so `lines` is in `readLines` and `time` is not in
  `timed`. A type, a query with an arrow, is looked for in signatures alone, the
  shortest first. The answer is the declarations that hold every word, those with more
  of them in the name first, then in the signature; when none holds all, those that
  hold the most, if that is half or more. The library's private declarations are left
  out. A query of one word is a part of a name first, and a search by words when no
  name holds it. The document then carries `matchedWords`, `wordsHeld` and
  `inSignature` (`compiler/tools/word_search.mdk`).
- A **`handle`** (`<snapshot>:<number>:<name>`) from a search names one symbol.
  Treat it as opaque. Once a file of the project or its library has changed, or
  in another server, it is refused with the search to repeat.
- **A definition** is one location: a function's signature (its first clause when
  it has none), a method's declaration in its interface. `what: "impls"` lists the
  `impl`s.
- **Several candidates** come back as `{"ambiguous": true, "note", "matches"}`.
  This happens for a name two imports bind, and for a record field when
  the file reaches more than one field of that name: the record's type decides,
  and the index has no types. `.value` always does, since it also reads a `Ref`.
- **An answer with `incomplete` may lack something; one without it does not.** The
  text says `INCOMPLETE` in its first lines, before what was found, and the members
  say why. The uses of a file's exports (`file` with `what: "uses"`) say it too: a
  file that does not parse may hold the one use of a name.

  | Member | What may be missing |
  |--------|---------------------|
  | `limitReached` | rows past the `limit` of the call |
  | `unparsedFiles`, `unparsedCount` | anything in files that do not parse: the first few, and how many |
  | `fileLimitReached` | files past the number one call reads |
  | `unplacedUses` | nothing, but these uses are known only by the lines of their declaration |
  | `possibleFieldUses`, `possibleUses` | accesses to a field of this name that may be another record's, or the read of a `Ref`: how many, and their places with the source lines. Given only where a check could not decide them (below) |
  | `unresolvedNames`, `unresolvedCount` | identifiers spelled as this symbol, under any name an import gives it, whose meaning is not known: an ambiguous import, a name nothing declares |
  | `otherProjects`, `otherProjectsCount` | uses and `impl`s in projects below this one that depend on it: those nearest the top, and how many |
  | `usesWithoutName` | uses in a form of syntax that does not write the name: `do` for `andThen`, `e[i]` for `index`, and the like |

- **An answer that lacks no use says so**: `No other use is in the project's code.`
  follows the count. The code includes the expressions of doctests. A comment or a
  string that holds the name is text and no use, and it is what a search by text would
  add, so the answer has it too, after the uses and in the member `mentions`: the
  places that write the name as one (`named`, `namedCount`: between backticks, brackets
  or the quotes of a string, and every place for a name no sentence has as a word, such
  as `joinWith`), and a count of the other places with the word (`others`). Telling a
  comment from code takes a file's tokens, so for a name whose text more than 40 files
  have, comments and strings are not read and the answer says how many files have it
  (`unreadFiles`). A document with `mentions` is the object `{"locations", "mentions"}`
  where it would have been the array of locations alone.
- **The uses of a record field are decided by a check.** Where a file reaches two
  fields of one name, the index cannot say which a `r.name` reads. `medaka_find`
  then asks the compiler, as `medaka_rename` does: it checks the project with the
  field under another name, in memory, and the places that become errors are the
  field's. They are listed with the others, and `otherRecordsUses` counts the places
  that were another record's. Nothing is written. The first such call of a session
  checks the project (tens of seconds on a large one), a later one takes a few
  seconds, and the same question of unchanged sources is answered from memory.
  While the project has errors of its own the check decides nothing, and the
  answer is the `possibleUses` one above.
- **Every identifier of the project is accounted for** (`compiler/tools/token_account.mdk`).
  Each one is matched to what the index recorded; one that is left over is an
  `unresolvedNames` entry when it is spelled as the symbol asked about. `compiler/tools/token_account_test.mdk`
  holds the list of leftovers in `compiler/`, `stdlib/` and `agent-service/`, which is
  empty.
- A list of uses covers the project's own files. An operator is a use of the
  method it calls (`==` and `/=` of `eq`), at the operator's token. It does not look in
  dependencies or the standard library, nor in a project elsewhere on the disk that
  depends on this one.
- **A search that stays in the project says what the library has** (`heldInLibrary`, and a
  line that starts `The library declares`): how many exported names match, when the call
  gave no `scope`. `exported: true` leaves out the declarations no other module can
  import.
- A search page has a `nextCursor` while there is more; pass it as `cursor` with
  the same other arguments.
- **A nested project is not searched** (`otherProjects` in `incomplete` names it; for
  references and implementations, when it depends on this project). A
  directory below with its own `medaka.toml`, unless the project depends on it, reads
  its imports from its own place. In the compiler's repository, whose root is no
  project, search with `file: "compiler"`.
- **An answer about a name of the library says where it is declared**
  (`libraryDeclaration`, and a first line with the place and the source line), since
  the library's own files are not among the references.
- **The library below a project's directory is the library.** At the root of the
  compiler's repository `stdlib/` is below the session's directory: its files are
  read as the library, so `scope: "library"` finds them and its private declarations
  and test files are left out, as they are for a project elsewhere on the disk.
- **A name the project of a call does not declare is looked for below it.** A
  session's directory is often above the project it works on. When a `name`, or a
  `query` that is a part of a name, comes with no `file` and finds nothing, the
  files of the projects below are read for it, as text: with the name in one
  project, that project answers, and a rename by `name` is of it; with the name in
  several, the error names them and none is opened. A word of a comment or a string
  is no name. From the root of the compiler's repository,
  `medaka_find {"name": "checkScope"}` answers from `compiler`. A search that stays
  in its own project says which of the projects below have what was asked in a file
  (`heldBelow`, and a line that starts `Not searched:`), so the next call can name one.

**Memory (#850).** The server keeps the last snapshot of up to two projects: the text
of every file and the index packed into flat arrays, not the parsed trees. After a
second without a request it collects its garbage and gives the free memory back to the
system (`runtime/medaka_cli_gc.c`). The next call about unchanged sources needs no new
index. On `compiler/` it holds about 320 MB between calls, and building the index
peaks at about 1.6 GB.

**Under the [agent service](../../agent-service/service.mdk)** a call with only a
`handle` or a `query` is about the session's own checkout unless `workspace` is given;
the answer then says which checkout it looked in. A handle does not outlive the
compiler process that gave it: after a rebuild, an idle stop or a crash it is refused.
A tool or an argument that a checkout's own compiler does not declare is refused with
what to do, and that compiler is not asked.

**`medaka_explain`** answers the type at the position. It also checks the file from
source, as `medaka_check` does, and when that check recorded a dispatch there, the
answer is the type, a newline and the dispatches; it decides nothing itself. Where
there is no dispatch the answer is the type alone; the type is read from an analysis
that goes on past an error, so for a program with errors a note follows it: `medaka
check` refuses the file, and the type is not one of a program that checks. Where
the declaration asked about has an error of its own, the answer names it and lists
its first errors (`refusedDeclarations`): at the declaration itself, "the type given
for it is not one the check accepted"; at a use of the name elsewhere, the same of "a
top-level" declaration of that name, since a local may have the name; and for any
place inside such a declaration, that the place is in it. A name's signature and
clauses are one declaration wherever they stand. An error over the place itself is
given as "error here" and not again; of a name that is on the line more than once,
each place's own is given under its columns ("At col 2, 20:"). A place with an identifier and no recorded type
says so of the name, and with errors in the program gives the start of the first of
them (`firstErrors`): a load error, a parse error (its column in UTF-16 units), or an
error of a file the program imports, which is given with that file's path. A program
with no error that its project's target profile refuses is judged as `medaka_check`
judges it: a note says the profile refuses it, with every answer about it, and nothing
is held back, its types and dispatches being those of the check (`targetRefusals`,
`refusedBecause`). An operator or a literal is not a
name, so its answer is the dispatches alone. The document of an answer with a
dispatch is `{"type"?, "dispatch"}`, and `dispatch` has `answer: "dispatches"`, or is
the list of matches of an ambiguous `symbol` of which one has a dispatch.

A dispatch is reported for the token there. An operator is at its own token, and a
call with several constraints has one row for each. Where the token has none,
`unplaced` lists uses of its name that the compiler records without a position, such
as a recursive call among top-level functions.
A row's `status` is `impl` (with the impl's `requires` and what answered each), `given` (the
caller supplies the impl; `constraint` is its index among those of the declaration `of`
names, the index a call's `call_constraint` rows have), `builtin`, `not_decided` (with
`unmet`: the goal, the reason and the candidate impls), or `withheld`. Type variables have
the names the declaration around the use writes. A goal writes a type by its name alone,
and two modules may declare a type of one name, so `goalTypes` gives the module of each
type a module declares, and the text says it after the goal, the prelude's left out:
``goal `Eq Entry` (`Entry` of module `stock`)``. In a program with errors only `not_decided`
rows say more than `withheld`, which shows no goal either, since an error can change what
the compiler chose anywhere; `errorCount` and `withheldBecause` say so. A `superinterfaces`
entry can be `not_carried`: the call does not read it, which says nothing about whether it
holds. A dictionary is often named along several paths, as where two of an impl's
`requires` each need both on the type below. Its own `requires` and `superinterfaces` are
in a row where it first occurs, reading `requires` before `superinterfaces`; an entry for
the same goal after that has the impl and `shownAbove: true` without them, and the text
says "as above". An impl's `range` is the interface name in its header, or in the `deriving` clause
when `derived` is true, which is also where the dispatches of a derived impl's own body are;
an impl of the prelude has a `uri` and no `range`, because the prelude is parsed without
positions.

**Changes (#852, #254, #4775).** `medaka_rename`, and `medaka_check` with `fix`, write.
`medaka_rename` with `dryRun: true` writes nothing and returns `files`, one entry for a
changed file: `file`, `digest` (the SHA-256 of the text the edits are for) and `edits`
(`range`, `replacement`), which do not overlap and are all in the coordinates of that
text. The caller applies them, last first, and only if the file still has the digest. A
handle of other sources, and a file that changes during the call, refuse the whole
answer.

- **A rename is written only when it is whole**: the plan was made, the renamed
  sources were checked in memory with no new error, and no file of the project
  changed meanwhile. A refusal writes nothing. The answer says how many edits went
  into which files and what the check found; the edits themselves are in the
  document (`files`), not in the text. Should a file fail to be written, the answer
  is an error that names it: the other files are renamed already, so the project
  does not check until that one is done, and the edits of every file follow.
- **A rename writes a formatted file formatted.** A longer name moves a line past the
  width, so a file that was formatted before the rename, and that the edits alone
  would leave otherwise, is written as the formatter writes it; `formatted` lists
  those files and the text names them. A file that was not formatted before keeps
  the edits alone, and so does a byte-pinned one. Under `dryRun` the same list says
  which files to format after applying the edits.
- **`medaka_check` with `fix`** formats each file where it is, and says which changed.
  A byte-pinned file, and formatted text that would not parse, are left as they are
  and make the result an error; the other files are formatted all the same.

- **The delta** of a rename comes from checks by this compiler, under one profile. The
  sources with the edits are checked first. With no error in them the rename is done:
  `checked.compared` is `false`, `new` and `gone` are empty, and `unchanged` holds the
  warnings that are there after it. With an error, the sources on disk are checked too,
  to tell which errors are new. `new`, `gone` and `unchangedCount` compare
  diagnostics by file, code, severity and place, the place moved by the edits; messages are
  not compared, since a rename changes names inside them. Where the text under a diagnostic
  was itself edited and a diagnostic with the same file, code and severity stands there
  afterwards, the pair is in `unclear`, and the first line of the text says how many errors
  among them may be new.
- **What was checked** is `checked`: each changed file and every file of the project that
  imports it, directly or not, loaded through the programs and tests in `entries` (the
  first 50 of `entryCount`), together where one load can hold them, as `medaka_check`
  does. A load looks for an import in its entry's directory first, so a file that reads
  other files on its own than below a program is an entry too. A program checked only
  as a module of that load is in `incomplete.programsCheckedAsModules`.
  `limit` (5000 files) bounds one call; the changed files are always checked, and each
  dependent the bound leaves out is in `checked.notLoaded`. That is no gap: the index
  places the rename in every file of the project and compares what every name means, so
  only the types of those files went unchecked, which `medaka_check` with them as `paths`
  checks. Read `incomplete` before relying on an empty `new`. It also has
  `typesNotCheckedAfter` (a name does not resolve there or in something it imports, so
  its types were not looked at), `notSeenAfter` (diagnostics of before that such a file can no longer
  show), `unparsedFiles` and `dependentProjects`. Linting is not part of the delta.
- **What is not searched**: projects outside the project's directory, and directories
  whose name starts with `.`. When an exported name changes, `checked.notSearched` says so.
- **A rename** covers the signature, every clause, `impl`s, import members, re-exports,
  qualified uses, interpolation holes, record puns (`{ x }` becomes `{ new = x }` or
  `{ x = new }`) and the expressions of doctests, which `medaka_find` lists as uses too. A short record's type and constructor change together. It answers
  `{"refused": true, "code", "reason", "places"}` when a use would mean something else or
  something else would come to mean the name (`capture`, `clash`), when it cannot know
  every use (`unparsedFile`, `unknownUse`, `unplacedUse`, `usedByOtherProject`,
  `undecidedField`, `projectTooLarge`), when something other than the sources needs the name (`fixedName`,
  `foreignName`, `derivedText`, `notInProject`, and `namedInManifest` for an effect label
  in a `medaka.toml`; other policy files are not read), and when the renamed sources, indexed and checked again in
  memory, do not mean the same (`changesMeaning`, `newErrors`). `mentions` lists the old
  word in the comments and strings that stay as they are; a doctest's expected result is
  such text.
- **Comments and test titles.** A comment or the title of a `test` follows the rename
  where the word can only be the renamed name: in a file where every code use of the
  word is renamed. A string a program reads never follows, and neither does a title
  that the project's `medaka-test-pins.toml` names a test by. Of these places, the ones
  that write the name as code are edited by default: between backticks or brackets, or
  a name with a capital, a digit or an underscore inside, which no sentence has as a
  word. `mentions: true` edits the others too (`area` in "the area of a shape"), and
  `mentions: false` none. `mentionsEdited` counts the edited ones and `mentionsStale`
  those left.
- **A field that shares its name** with a field of another record in reach, or with the
  `.value` of a `Ref`, is read from one of the two by the type before the `.`, which the
  index does not have. The compiler decides: the declaration is renamed and the project
  checked, each error says which use reads the renamed record or that one given the new
  name reads another, and the check is repeated, at most 8 times, until there is no
  error. `keptUses` and the text say how many uses of the name read another record and
  keep it. This needs a project with no error of its own and a `limit` that leaves no
  dependent unchecked; without them, and for a new name that a record in reach has
  already, the answer is `undecidedField` with the reason. A rename that passes has no
  error in a project that had none, so each field is read from the record it was read
  from: a use with the wrong name of the two is an error.

### The form of a result

The `protocolVersion` a client asks for in `initialize` decides it (#848):

- **`2025-06-18` or later:** the one text block is the answer, in lines: codes,
  places as `line:col`, messages, fixes, the source line of a use. There is no
  `structuredContent`. A client that is given both may show its model the document
  alone (Claude Code does), and the document is several times the size of the text:
  in the [M4 evaluation](../findings/mcp-m4-evaluation/REPORT.md) a model was shown
  the text of a result that had both only when the result was an error.
- **The same with `MEDAKA_MCP_STRUCTURED` set** (to anything but the empty string)
  in the server's environment: `structuredContent` holds the answer as a JSON object
  beside that text, for a program. A clean file, a passing doctest and a `kind` are
  shorter or absent in the text and whole in the object.
- **An older revision, no `protocolVersion`, or no `initialize`:** the text block holds
  the JSON document as a string, and there is no `structuredContent` except the parse
  metadata of a `medaka_find` outline. The document of a `medaka_check` with no file
  holds what the lines say was not checked or is not counted: `incomplete`, the
  `INCOMPLETE:` lines (with several projects, one that is about one of them names it:
  `INCOMPLETE: in app: …`), and `notCounted`, the errors a file has only alone. Each is
  absent when it is empty.

**`isError` says that the call could not be done**: a bad argument, an unreadable
file, a refusal, a compiler that did not answer, a manifest fault that left the project
unchecked. A report is a call that was done,
whatever it found: diagnostics, failed tests and a failed test job are in the text,
which leads with them, and do not set it. A client cuts the text of an error short
(Claude Code keeps the first and last 5,000 characters of a long one).
An argument given a value of another JSON type than its schema declares, such as
`"dependents": "false"`, is a bad argument: the call names it and does nothing.
A `null` is left to the tool, which reads it as an argument not given or refuses it.

| Tool | `structuredContent` |
|------|---------------------|
| `medaka_check` | `{"files": [{"file", "diagnostics"}]}`, plus `"format"` when `fix` ran or a file is not formatted in a check of the change, and `"lint"` when asked |
| `medaka_check` of a change, or with `dependents` | `{"files": [{"file", "diagnostics"}], "projects": [{"root", "files", "dependentCount", "entries", "unchecked", "untyped", "tests", "warningsLeftOut", "profile"}]}`, with the same `"format"` and `"lint"` |
| `"format"` | `{"clean", "written", "files": [{"file", "changed"?, "runs"?, "failed"?}]}`: `runs` counts the runs of lines that changed, `failed` says why a file was left as it was |
| `"lint"` | `{"files": [{"file", "diagnostics"}]}` |
| `medaka_test` | the report: `file`, `engine`, `typeError`?, `typeDiagnostics`?, `doctests`, `properties`, `tests` (`{"name", "line", "status"}`, with `expected`, `actual`, `detail`, `issue` and `pin` where it did not pass), `notRun`? (`{"line", "text"}` of each comment line that looks like an example and is none; with one, `summary.ok` is `false`), `summary` (the text form's `note` is left out) |
| `medaka_find` with `file` alone | `{"symbols": […], "origin", "completeness", "stop", "invalidRegions", "diagnostics"}` |
| `medaka_find` with `query` | `{"snapshot", "total", "symbols": [{"handle", "name", "kind", "module", "owner"?, "public", "uri", "range", "signature", "doc"?, "body"?}], "nextCursor"?, "incomplete"?}` |
| `medaka_find`, `what: "definition"` | a hit is `{"locations": [{"uri", "range", "text"}]}`, `text` being the source line, trimmed and at most 200 characters; a miss is `{"matches": [], "note", "identifiersOnLine"?}`; an ambiguous `symbol` is `{"ambiguous", "symbol", "matches": [{"col", "result"}]}`; several candidates for one name are `{"ambiguous", "note", "matches": [a symbol row, with `address` when the call gave a `name`]}` |
| `medaka_find`, `what: "uses"` | `{"locations": [{"uri", "range", "text"}], "unused"?, "otherRecordsUses"?, "incomplete"?}`, or the bare array of locations when it has no other member; the misses and ambiguities of a definition |
| `medaka_find`, `what: "impls"` | `{"name", "kind", "total", "implementations": [{"header", "interface", "uri", "range", "method"?, "usesDefault"?, "derived"?, "library"?}], "incomplete"?}`; the misses and ambiguities of a definition |
| `medaka_explain` | none when the answer is a type alone; with a dispatch, `{"type"?, "dispatch"}`: an operator or a literal has a dispatch and no `type` |
| `medaka_explain` of a file or a line | `{"answer": "dispatches", "dispatches": [...], "total", "libraryAlone"?, "errorCount"?, "withheldBecause"?, "firstErrors"?, "targetRefusals"?, "refusedBecause"?}`: `errorCount` and `withheldBecause` for a program with errors, whose table holds only the goals the compiler could not answer, and `firstErrors` (`{"line", "col", "message"}`, at most 3, a message cut at 200 characters); a row of another file has `file`; an answer about one place adds `refusedDeclarations` (two at most: `{"name"?, "line", "signed", "asked": "declaration" \| "name" \| "enclosing", "errorCount", "errors"}`) for a declaration asked about that has an error of its own; the last two for a program its target profile refuses, whose table is whole |
| `medaka_find` with `file` and `what: "uses"` | `{"file", "exports": [{"name", "kind", "uses", "files", "doubtful"}], "private"}` |
| `medaka_rename` | `{"files": [{"file", "digest", "edits": [{"range", "replacement"}]}], "new", "gone", "unchangedCount", "unchanged", "unclear"?, "checked": {"entries", "fileCount", "files", "profile", "compiler", "compared", "notSearched"?}, "incomplete"?}`, and `renamed`, `newName`, `written`, `keptUses`, `mentionCount`, `mentions`, `mentionsEdited` and `mentionsStale`; or `{"refused", "code", "reason", "places"}` with `isError` |
| `medaka_test_job` (agent service) | `{"job", "state", "verdict"?, "why"?, "partial", "engine", "seed", "filter"?, "seconds", "filesSelected", "filesFinished", "running"?, "tests", "files", "failures", "compiler", "changedSince"?, "remarks"?}`; a refusal is `{"state": "refused", "reason"}` |

The agent service's `medaka_search`, `medaka_docs` and `medaka_test_job` follow the same rule (section 4).
A `medaka_explain` answer with no dispatch, and argument and unreadable-file errors,
are plain text in every revision. `tools/list` declares no `outputSchema`, because
a tool answers in more than one form. A client may show its model only one of the two
parts, so what a caller has to know about the answer, such as a stale build, is in
both: as text blocks after the first, and as `remarks` in the object. MCP recommends
that the text be the same JSON; here it is a summary, so read the object, not the text,
in a program.

## 3. Setup

`.mcp.json` declares the `medaka` server, `.claude/settings.json` approves it in
advance, and both are committed. A freshly cloned checkout still needs Claude Code's
one-time workspace trust. The server's command is `scripts/medaka-mcp-wrapper.sh`,
which starts the installed agent service when there is one and otherwise
`./medaka mcp`. Codex and opencode are configured with the same wrapper.

The supervisor's `main` says what it may do, and on Linux the kernel holds it to that,
with the compilers, emitters and tests it starts
([Effects IX](../advanced/effects-9-kernel-backstop.md)). It may read, write and start
any file and make a symbolic link, and it may not use the network. So a test that
opens a socket is refused under `medaka_test` and `medaka_test_job` and passes under
`./medaka test <file>` in a shell. `./medaka mcp` itself has no such row: a test it
runs may do what the user may. `medaka manifest --tests <file>` prints what a file's
tests perform, without running them.

### Installing the agent service

It runs on Linux. On macOS the installer packs and tries it, reports that it
cannot start a compiler there (#4820), and changes nothing.

```sh
make medaka && sh agent-service/install.sh     # from a checkout
sh agent-service/install.sh                    # from an extracted release
```

Then reconnect (`/mcp`). The installer uses no network and needs no Python, and
from a release no C compiler either. It puts everything in
`${XDG_DATA_HOME:-$HOME/.local/share}/medaka-agent-service`; `--prefix DIR` or
`MEDAKA_MCP_PREFIX` names another place, and the wrapper reads the same variable.

| Path under the prefix | What it is |
| --- | --- |
| `versions/<time>-<n>/` | one installation: `supervisor`, `toolchain/` (a Medaka release), `docs/` (what is searched), `manifest.json`, `tools.json` |
| `current` | a link to the newest |

For a project outside this repository, give the MCP client the command
`<prefix>/current/supervisor`; the installer prints it. The project is
`CLAUDE_PROJECT_DIR`, or the directory the client starts the server in.

**Update:** run the installer again. The new version is tried before `current`
moves, so a failed install leaves the old one in use. Open connections keep the
files they started with until they reconnect. Each version is about 60 MB;
`sh agent-service/install.sh --prune` removes all but the current one. Close other
connections first, because a pruned version can start no more compilers.

An update is not needed after `make medaka`. It is needed to change the release
that answers for ordinary projects, or the supervisor itself.

### Recovery

| What you see | What to do |
| --- | --- |
| `no compiler is built in …` | `make medaka` there and call again, without reconnecting |
| the answer is from sources that have changed since | the same |
| `a medaka_emitter built from other sources`, or one that `did not say`, right after `make medaka` | the emitter was put there by hand: `FORCE_EMITTER_REBUILD=1 make medaka` |
| `is not the compiler that was installed` | the installation is damaged: run the installer again and reconnect |
| `unavailable:` from a documentation tool | in a checkout, restore the file it names under `docs/`; for the installed release, run the installer again and reconnect |
| a call ended because the compiler exited or did not answer in time | call again; the next call starts a new compiler, and no call is ever repeated for you |
| the server does not start | run `scripts/medaka-mcp-wrapper.sh < /dev/null` and read what it says |
| you want the checkout's own `medaka mcp` instead | start the client with `MEDAKA_MCP_PREFIX=/nonexistent` |

`medaka_status` says which compiler answers for a checkout and which are running.
It never starts one or waits for one.

### Without the agent service

The wrapper runs the checkout's own `./medaka mcp` and says on standard error how to
install. If `./medaka` is missing it says `no built binary at …` and exits: run
`make medaka` and reconnect. It does not build, which would outlast the handshake, or
borrow another checkout's binary, which would answer for the wrong compiler. After a
rebuild, reconnect; until then results carry `staleBinary`, described below.

### Diagnostics with no call: the check after an edit

The repository's `.claude/settings.json` runs `.claude/hooks/check-after-edit.py` after
every Edit or Write of a `.mdk` file. It runs `medaka check` on the file, with the
compiler of the checkout the file is in, while the session goes on, and says nothing
unless the check finds an error: then the model is given the errors as `medaka check`
prints them. It needs no connection to this server and nothing installed. In a checkout
with no compiler built nothing is checked.

- **The check is of the file and what it imports.** The files that depend on it are
  `medaka_check`'s, or `medaka check --changed`.
- **An edit that follows takes over.** The check under way is stopped, and the next
  one covers the files of both, so a change made in two files is judged once it is
  whole. A file that changed while it was checked is not reported. An agent hears of its
  own edits only: a subagent's are kept apart from its session's.
- **A fixture is checked as its gate builds it.** A file under `test/` that is not a
  `*_test.mdk` and uses an internal-only primitive is checked with `--allow-internal`.
  A file outside every checkout is not checked.
- **It takes what `medaka check <file>` takes**: a tenth of a second for a module of
  the library, 3 s for a leaf of the compiler, 14 s and more than a gigabyte for its
  largest programs. A quarter of the machine's cores run such checks at a time, over
  all of a user's sessions; `MEDAKA_EDIT_CHECK_SLOTS` sets the number.
- **`MEDAKA_NO_EDIT_CHECK=1`** in a session's environment turns it off.
- **Each run leaves one line** in the usage record: see "Whether agents use it" below.

### Diagnostics with no call: the language-server plugin

`plugins/medaka-lsp` is a Claude Code plugin that registers `medaka lsp` for `.mdk`
files. With it installed, Claude Code gives its model a file's errors and warnings after
each edit of the file, with no tool call, and its own `LSP` tool answers definitions,
references and hovers from the server. `medaka_check` remains the check of a whole
change: the server's diagnostics are those of the file that was edited, not of the files
that depend on it.

```
/plugin marketplace add MedakaLang/medaka
/plugin install medaka-lsp@medaka
```

In a checkout, `/plugin marketplace add .` reads the same marketplace file,
`.claude-plugin/marketplace.json`. Each person installs the plugin once; the repository's
settings do not enable it for them. A cloud session does not start a plugin's language
server.

The plugin starts `plugins/medaka-lsp/bin/medaka-lsp`, which picks the compiler:

- In a checkout of the compiler, the checkout's own `./medaka`, as the MCP wrapper does.
  With none built it says so on standard error and exits; run `make medaka` and start the
  server again from `/plugin`.
- Anywhere else, the `medaka` on `PATH`.
- `MEDAKA=<path>` names another compiler in either case.

To see that it works, edit a `.mdk` file so that it has a type error: the conversation
shows a line that counts the new diagnostics (`Found 1 new diagnostic issue …`). The `/plugin` screen's Errors tab and
`claude --debug` show a server that did not start, with what the launcher said.

## 4. Which compiler answers

### With the agent service

Three tools need no compiler: `medaka_status`, and the two that answer from
documentation, `medaka_search` and `medaka_docs`, described below. Those two,
`medaka_test_job` and the tools of section 2 take two more arguments:

- `workspace`: the absolute path of the checkout the call is about. Without it, the
  file named decides, and without a file it is the project the client was started in.
  One call is about one checkout.
- `toolchain`: `"own"` for the compiler built in that checkout, `"installed"` for the
  installed release. The default is `own` in a checkout of the compiler and
  `installed` everywhere else.

#### Searching the documentation

| Tool | Args | What it does |
|------|------|---------------|
| `medaka_search` | `query`, `in?`, `module?`, `limit?` (1 to 50, 8 by default), `after?` | Find entries: library names, syntax, removed forms, diagnostic codes, Python and shell idioms, guide sections. `in` is a list of `stdlib`, `syntax`, `codes`, `guide`; `module` is a library module as imported (`hash_map`) or its qualifier (`HashMap`), and an unknown one is refused |
| `medaka_docs` | `id?`, `after?` | One entry whole, with its examples, in parts of 12,000 characters. Without `id`, what there is |

**Ask with a name or two to four words.** `filter`, `HashMap.get`, `T-NO-IMPL`, another
language's name (`nub`, `getOrElse`) or `remove duplicates` find their entry. Matching is
on words, not meaning, so a whole sentence is mostly matched on its common words; when no
entry has all of its words in its name or summary, the answer says so and what to ask
instead.

The object is `{"state", "hits", "total", "next", "remarks"?, "docs"}`. A hit has `id`,
`kind`, `name`, `import` (the line to write, or that none is needed), `signature`,
`summary`, `matched` (why it was found) and `cite` (file, anchor and line). `medaka_docs`
gives `id`, `kind`, `text`, `cite` and `next`. Pass `next` as `after` for the rest; it is
refused once the documentation has changed, or for another query or entry.

- `state` is `ready`, `refused` (a bad argument) or `unavailable` (documents missing or
  damaged, with the file and the reason). No hits is `ready` with an empty list, so it is
  never confused with documents that could not be read.
- `docs` says whose documents answered: `source` is `checkout` or `installed`, with the
  directory, the release and a digest. A checkout answers from its committed `docs/`, which
  an edit of `stdlib/` leaves behind until `medaka doc` is run. The installed release
  answers from pages its own compiler generated.

Nothing is read until the first question. That one takes about half a second (0.43 to
0.65 s on the busy development box) and about 30 MB, and so does the first about another
checkout or after the documents change; other calls wait meanwhile. Later searches take a
few milliseconds. At most three sets of documents are kept, so the supervisor grows from
3 MB to 34 MB with one, 63 MB with two.

#### Running tests in the background

`medaka_test` holds its checkout's compiler until the tests are done.
`medaka_test_job` runs `medaka test` on files as a process of its
own: doctests, `prop`s and `test` blocks. Checks and navigation of the same checkout go
on being answered.

| Arguments | What it does |
|------|---------------|
| `action: "start"`, `paths`, `filter?`, `engine?` (`native` default, or `eval`), `seed?`, `wait?` | Start a job on up to 50 files, run one after another. `filter` is `medaka test --filter`: a part of a test's name or of a doctest's input |
| `action: "status"`, `job`, `wait?` | How far it is, or what came of it |
| `action: "cancel"`, `job` | Stop it, and answer when nothing it started is left |

`wait` is how many seconds, up to 100, the call may hold its answer until the job ends.
One `start` with `wait: 100` is enough for most test files. `medaka_status` lists the jobs.

The answer has `job`, `state` (`waiting`, `running`, `finished`), and once finished a
`verdict`:

| `verdict` | Meaning |
| --- | --- |
| `passed` | at least one test ran, and `medaka test` reported no failure in any file |
| `failed` | an assertion or a property failed |
| `error` | anything else: a type error, a panic, a crash, the time limit, or that no test ran at all; `why`, or the `why` of a file, says which |
| `cancelled` | the job was cancelled |

- `tests` counts `selected`, `executed`, `passed`, `failed`, `knownRed`, `skipped` (did
  not run, as after a type error, or under `eval` with an extern it lacks) and `unreported` (the verdict was lost with the run).
  `selected` is `executed`, `skipped` and `unreported` together. Files that were not
  started are not counted.
- `partial` is true while the job runs, and in a finished job when a file did not finish,
  a test has no verdict, or a file's tests are not known. The text says `PARTIAL`.
- `files` has each file's outcome. Its numbers are null when the run ended before it said
  how many tests it selected; `tests` then leaves that file out, and a remark says so.
- `failures` has each failure, with a `line` for a doctest or a `test` block and
  null for a property. The document's `line` counts from 0; the text says ` at line N`,
  counted from 1, as does a line inside a `detail`.
- `seed` repeats the random draws of a job: it is given to `medaka test` as `--seed`, for
  properties, and as `MEDAKA_SEED`. A property that failed has its own `seed`; start a
  job with that one and a `filter` for the property to repeat it.
- `compiler` is `answeredBy` below, for the weakest of the files' runs, as it was when
  they ran. It is not looked up again.
- `changedSince` names the sources that are no longer what the job read, the prelude and
  the modules a test file imports included. It is looked up at every answer, for finished
  jobs too. Files that a test opens itself are not known, nor is a module that was missing
  then and has been made since.
- `remarks` names every limit that cut something.

A job is one of the compilers that `MEDAKA_MCP_WORKERS` bounds, and one place is always
left to other calls, so with a limit of 1 jobs are refused. At most 8 jobs wait or run.
A job keeps its first 50 failures, 2000 characters of any text, and reads at most 8 MiB
of report per file. A finished job is kept for an hour, the last 20 of them. No job
outlives its connection.

#### Which compiler it was

A subagent in its own worktree inherits the parent's connection, and that is enough:
it passes `workspace` or absolute paths and is answered by the compiler built in its
own worktree. A rebuild there is picked up by the next call.

Every result says who answered in `_meta["medaka-lang.dev/provenance"].answeredBy`:

| `answeredBy` | The answer is from |
| --- | --- |
| `matching` | the checkout's compiler, built from the `compiler/` and `stdlib/` sources now there; for a native `medaka_test`, compiled by a `medaka_emitter` that was too |
| `stale` | the checkout's compiler, but one of the two was built from other sources; run `make medaka` |
| `installed` | the installed release, which knows nothing of the checkout's compiler changes |
| `unproven` | a compiler, or an emitter behind it, that did not say what it was built from |

Only `matching` checks a change to the compiler. When the answer could be taken for
more than it is, its text says so too, in a line starting `[medaka]`. A change to
`runtime/*.c` alone makes a native `medaka_test` stale and is not noticed by the
other tools.

A native `medaka_test` rests on two programs, `medaka` and the `medaka_emitter` it
compiles with. Each says which sources it was built from, and
`worker.emitter.state` in the provenance has the emitter's part: `unused` when the
call compiled nothing, as for a file with a type error.

| Setting | Default | Meaning |
| --- | --- | --- |
| `MEDAKA_MCP_PREFIX` | see section 3 | where the installation is, for the wrapper and the installer |
| `MEDAKA_MCP_CALL_SECONDS` | 300 | the longest one call may take |
| `MEDAKA_MCP_IDLE_SECONDS` | 900 | how long an unused compiler is kept, up to twice this |
| `MEDAKA_MCP_WORKERS` | 4 | how many compilers run at once, test jobs included |
| `MEDAKA_MCP_JOBS` | 2 | how many test jobs run at once |
| `MEDAKA_MCP_JOB_SECONDS` | 1800 | the longest one test job may run |
| `MEDAKA_MCP_STRUCTURED` | unset | when set, results have `structuredContent` beside their text (section 2); the compilers read it too |

They are read when the connection starts.

Ending the supervisor with SIGTERM, SIGINT or SIGHUP stops its compilers and test
jobs first, as closing the connection does. Further signals are ignored for three seconds. Two limits: a process that a compiler starts in a new
process group is not stopped with it, and SIGKILL gives the supervisor no chance to
stop anything. After a SIGKILL an idle compiler leaves by itself, but one in the
middle of a call runs until that call ends, and what it started may stay. A test job
runs on until its file is done, and its temporary directory stays.

### Without it

The server is one compiler, the one that was on disk when the connection started. A
subagent inherits the parent's server, so a subagent that edits `compiler/` or
`stdlib/core.mdk` is answered by the parent's compiler and must check with its own
`./medaka`. The parent has the same problem after a rebuild, until it reconnects.

A result carries `staleBinary` when the compiler sources under the server's
`MEDAKA_ROOT` differ from those the binary was built from. That says nothing about a
subagent's own worktree.

`claude mcp list` is no test of a subagent's tools: it starts a new server from the
subagent's worktree and can report a failure while calls succeed. Make a call.

### The index kept on disk

A compiler that starts in a project indexes every file of it before it can answer
about a name: about 10 seconds in `compiler/`. That is paid by the first call of a
session and by the first call after an idle stop. So a compiler keeps what it made of
each file, and the next one to start reads it and indexes only what changed: about 2
seconds in `compiler/`.

- **A repository has one store for all its checkouts**, in the directory they share:
  `.git/medaka-mcp-index/` of the main checkout. An entry names its files below the
  checkout, whatever directory that is, so a worktree made a moment ago reads what
  the others wrote of every file whose text it shares, and indexes the files it
  changed. A file two checkouts have different texts of is kept as the one that
  wrote it last has it, so each indexes that file when it starts. A project in no
  repository keeps its store in its own directory, under `.medaka/mcp-index/`.

- **An answer from the store is the answer a compiler that reads no store gives.** An
  entry is used again under the rule a running compiler uses for what it holds in
  memory: the file's text and the prelude's are the same, its imports name the
  modules they did, and those answer its questions about their names as they did. An
  entry that is absent, cut short, changed where it was kept (each ends in a SHA-256
  of itself), of another text, or written by a compiler whose index code was built
  from other sources is not used, and its file is indexed.
- **A file added to the project, or removed from it, indexes the files it changes
  the reading of.** Those are the file itself; a file one of whose imports now finds
  another module, or finds none; and the module a new `_test.mdk` file is the test
  sibling of, whose private names are then recorded for it. In `compiler/` a call
  after a file is added takes about 1.5 seconds, in a running server and in one that
  starts afterwards. A change to a `medaka.toml` indexes every file again: the
  manifests name the packages, and so the id of every module.
- **A compiler built again reads the store when its index code is the same.** An
  entry is made by `compiler/tools/agent_symbols.mdk` and the modules it imports,
  about 90 files of the compiler and the library: the front end, the loader and the
  index itself, and no checker or code generator. A compiler names itself by a
  digest of those sources, so after an edit elsewhere and `make medaka` the first
  call takes what the store holds and indexes the files that changed. An edit to
  one of those files indexes every file again.
- A compiler can say this of itself only while its sources are the ones it was built
  from, so any `medaka` command that finds them unchanged records the digest in
  `.medaka/index-maker` at the repository root, and a server that starts after the
  next edit reads it there. A compiler with no record names itself by all its
  sources, and reads only what a compiler of exactly those wrote.
- What a call indexed is written after its answer is sent, so no call waits for the
  store.
- A project with fewer than 32 files of its own has no store: indexing it takes less
  than a second.
- The store of `compiler/` is about 40 MB for one compiler. A repository's store
  keeps, for each project, what the six compilers that used it last wrote, where
  compilers differ when their index code does; the rest is removed by the next to
  start. Git does not read the directory, and it can be removed at any time, as
  `.medaka/` can.

| Setting | Meaning |
| --- | --- |
| `MEDAKA_MCP_INDEX_DIR` | an absolute directory to keep every project's store in, whatever its size |
| `MEDAKA_NO_MCP_INDEX` | when set to anything, no store is read or written |

## 5. Honesty caveats — read before trusting a result

- **`medaka_test` runs under the NATIVE backend by default**, the same engine
  `medaka test` defaults to, so the two agree on a file (#3441); it costs one
  clang build per call. Pass `engine: "eval"` for the interpreter, whose
  results must be reported as "passes under eval," never an unqualified
  "passes" (#81). The engine runs the doctests, the property tests and the `test` blocks alike. The
  payload's `engine` field says which engine produced a result, as does its text
  (the `note` field, or the summary's first line).
- **The ranges of a `medaka_find` outline are line-granular**: `character` is
  always 0 (#331 tracks name columns).
- **A lambda parameter used twice under one name in a declaration has no
  definition location.** The parser does not place a pattern it reads from an
  expression, so `medaka_find` finds the definition of such a parameter only when it is the
  one of its name in the declaration, and says so otherwise. Its uses are found.

## 6. The dogfooding ask

These tools exist for agents to USE during Medaka work — and to
STRESS-TEST. If any tool crashes, returns a wrong or misleading answer, leaks
a path, or is just awkward to call, file a GitHub issue with `ws:tooling`.
This is exactly how the tools got hardened so far — a dogfood soak already
found and fixed #298/#299/#300/#301/#331/#332. Keep the flywheel turning.

### Whether agents use it

`python3 scripts/agent_usage.py` prints, for the last 7 days (`--days N`; `--json`
for the numbers alone), what three records hold:

- **The calls of the server.** `scripts/medaka-mcp-wrapper.sh` has each connection
  write the events of "Completion telemetry" below to a file of its own, under
  `~/.local/state/medaka/usage/mcp/`: the tool, how the call ended, the time it took
  and the size of its answer, with no argument and no answer. The report gives each
  tool's calls, their outcomes and the median time of one. The tools the agent
  service answers itself (`medaka_status`, `medaka_search`, `medaka_docs`,
  `medaka_test_job`) are not in it.
- **The checks after an edit.** `.claude/hooks/check-after-edit.py` writes one line a
  run to `edit-check.jsonl` beside them: the checkout, the file, the seconds, and
  whether the check was clean, reported errors, was overtaken by a later edit, ran
  out of time, found the file changed, or found no compiler.
- **The sessions of Claude Code**, from its transcripts under `~/.claude/projects`,
  which need nothing recorded beforehand: by day, the sessions of this repository's
  checkouts, how many called a tool of the server, how many the server did not
  connect in, the calls by tool, and the `medaka check` commands run in a shell. A
  subagent's calls are counted with its session's. This is the record that tells a
  tool nobody calls from a server nobody reached.

From the same transcripts it then counts, by day, the throwaway scripts agents wrote
in Python, shell and Medaka: a program run from the command line itself (`python3 -c`,
a here-document, `medaka run -`) or a file written outside the checkout. A `.mdk` file
counts when it names a file, process or data library, since most scratch `.mdk` files
are probes of the compiler.

The records stay on the machine: the report reads them and prints. `MEDAKA_USAGE_DIR`
names another directory for the first two, and `MEDAKA_NO_USAGE_RECORD=1` in a
session's environment writes neither. A `MEDAKA_MCP_TRACE` that is already set is
left as it is, so its events go where it says and not to the usage directory.

### Completion telemetry

Set `MEDAKA_MCP_TRACE` to a writable regular file path for JSONL start and finish
metadata. A path that resolves to standard output is rejected. Set `MEDAKA_MCP_TRACE_SESSION` to a collector-assigned session ID
and `MEDAKA_MCP_TRACE_CLASS=probe` for probes; the default is `organic`.
Events contain generated sequence IDs, tool names, outcome, monotonic duration
and response size, but no arguments or response bodies. A cancel notification
records a request, not confirmation that work stopped. An unmatched start
indicates the process did not record a terminal event. Log write failures do not
change protocol responses. These settings are the compiler's; the agent service passes them on. `MEDAKA_MCP_LOG` independently enables legacy TSV
logging, including raw arguments; the wrapper leaves it off by default.
