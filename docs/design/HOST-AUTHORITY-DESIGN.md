# Host authority: where the effect system meets the operating system

**Status:** direction chosen by Val on 2026-12-23: name the limits and remark
on them at policy time now, then a Linux prototype of Rule 2, then Rule 1.
Rule 2 is in `medaka run --policy` on Linux, on by default (§6, decision 2),
and in every binary `medaka build` makes, held to its own manifest (§12);
Rule 1 holds on Linux for the primitives that open a file, act on an entry
or ask what a file is; the program a run starts is not held (§11). Epic #5690 (EPIC: checkable
agents), after milestone C1.

**Narrowed by Val on 2026-12-26 (§13).** The claim covers what a program asks
its runtime for. Rule 2, the kernel's hold, stays on by default as a backstop
and is no longer part of the claim, and its scope is frozen. The next step for
Rule 1 is a trial of its strong form (§3), a directory held from the moment a
bound is entered. Read §13 before acting on anything below that it changes.

## 1. The problem, stated once

A parameterised label judges a **name**: a path, a program name, a host name.
The operating system acts on **what the name leads to**: a file, a running
program, a machine. The process that runs a Medaka program always holds the
whole authority of the user who started it; the effect system is a check that
sits in front of Medaka's own primitives. Each hole of this kind found in C1 is
a place where the user's authority reaches the world by a way that does not
pass that check as the row describes it.

C1 treated them one at a time: bounds fixed at entry, `FileLink`, the `rename`
split, the loader variables, `PATH` taken at entry. The threat model names the
rest. That works, and each new instance costs a hunt pass to find.

## 2. Four ways the host exceeds a row

| Class | What happens | Instances known |
|---|---|---|
| **Alias** | A name leads somewhere the text does not show | symbolic links, `..`, a second name the host gave a file (hard link, mount), `/proc/self/fd/N`; `PATH`, a link to a program; the address a host name has, the port |
| **Stale check** | The name is resolved to be judged, then resolved again to be used | #3585 (check-then-use race) for files and for the program that starts; a name server that answers twice |
| **Handoff** | The operation gives the process's whole authority to something no row describes | a started program (`Exec`), foreign code (`FFI`), a file that something later runs or obeys (a hook, a shell startup file, the policy file, the program's own source, the run cache, on Linux the memory of a process under `/proc`), a server that acts on request (a local service, a proxy) |
| **Unlabelled input** | The runtime reads something the host set, with no label | `PATH`, `TMPDIR`, `MEDAKA_SEED`, the working directory, the umask, inherited descriptors, the terminal |

Every entry of the threat model's "allowed on purpose" and "known holes" lists
that concerns the host falls in one of the four. Per label:

| Label | Alias | Stale check | Handoff |
|---|---|---|---|
| `FileRead`, `FileWrite` | handled by canonical paths; a host-made second name is named | open: #3585 | open: a write grant over anything that is later run or obeyed |
| `FileLink` | it is the permission to make an alias | n/a | with a write grant, moves a later run's bounds (named) |
| `Exec` | handled like a path; `PATH` taken at entry | open: #3585 | **the whole label**: arguments, environment, working directory, what the program itself starts |
| `Net` | not handled by design: the bound holds names, not addresses; ports are not bounded at all | a name looked up twice may differ | a host that forwards or acts on request |
| `Env` | exact names; `/proc/self/environ` is a file (named) | n/a | n/a |

The table is the point: files had three hunts' worth of attention on the first
two columns, and the third column is open for every label that has one.

## 3. Two rules and one statement

### Rule 1. Resolve a name once, hold the object, act on the object

Inside the process, every primitive that takes a name turns it into a kernel
object once, judges that object, and acts through it.

- **Files.** The stream primitives already do this: `mdk_file_open_stream`
  opens, compares the opened file's device and inode with the canonical path,
  and only then truncates. The whole-file primitives (`readFile`, `writeFile`,
  `removeFile`, `rename`, `makeDir`, `listDir`, …) check a path and then hand
  the same text to the system. They move to: open (the file, or for an entry
  operation its directory), judge the descriptor, then `fstat`/`read`/`write`
  on it or `unlinkat`/`renameat`/`mkdirat` beneath it.
- **Programs.** Open the program file, judge the descriptor, execute the
  descriptor (`fexecve`, `execveat`).
- **Hosts.** Judge the name, look it up once, connect to that answer. This is
  what the runtime does today.

A stronger form for files keeps a directory descriptor for each element of a
bound when the bound is entered and resolves every path beneath it
(`openat2` with `RESOLVE_BENEATH` on Linux 5.6 and later; a walk one component
at a time elsewhere). It also removes the existence oracle of #3644 (a `..`
that climbs out and back), because the kernel refuses the climb before it
looks outside.

What it closes: the alias and stale-check classes for everything the process
does itself, at every bound and not only `main`'s. What it does not touch: the
handoff class.

### Rule 2. The manifest is the operating system's limit on the process tree

When `main`'s bounds are entered, the runtime gives the same bounds to the
kernel, for this process and everything it starts:

- **Linux:** Landlock (files since kernel 5.13, TCP ports since ABI 4, this
  box reports ABI 6), with a small seccomp filter for what Landlock does not
  cover on the running kernel (socket families when the row has no `Net`).
- **macOS:** a Seatbelt profile (`sandbox_init`), which is what Chromium and
  the coding-agent tools use; the interface is deprecated and still supported.
- **wasm:** the host is already the only way out.

A restriction of this kind is inherited by every child and cannot be dropped.
So:

- `Exec "git"` means "the program `git`, **inside this program's own file
  grants**". A hook, a pager, an alias in a configuration file all run, and
  none of them reads or writes outside the manifest. This is the only measure
  here that touches the handoff class for `Exec` and `FFI`.
- A row with no `Net` means no socket for the whole tree. A row with no
  `FileLink` means no child makes a symbolic link either (Landlock has that
  right separately).
- A bug in the checker, the runtime or the VM stops being an escape from the
  file and network parts of the manifest: the kernel refuses the system call.
  "What the guarantee rests on" loses its first three entries for those
  labels.
- #3585 (check-then-use race) is closed at the level of the manifest by the
  kernel, whatever Rule 1 does for inner bounds.

Medaka's position is better than a hand-written sandbox profile: the profile
is derived, and the checker has already shown the program fits inside it. A
correct program never meets the kernel's refusal, so a refusal is a caught bug
or a caught attack, never a configuration error.

Limits, to be stated as plainly as the current ones:

- The kernel judges objects at the grain it has. A pattern with a stem
  (`"logs/app-*"`) becomes its directory; the in-language check keeps the
  exact pattern for Medaka's own calls.
- Neither kernel judges a host name. For Medaka's own sockets the in-language
  check stays. For children the choice is all of the network or none, unless a
  proxy is added later.
- A child needs to read and execute the system's own directories to start at
  all. That baseline is part of the claim and has to be written down.
- Landlock needs `no_new_privs`, so a child cannot gain privileges through a
  set-user-id program (`sudo` stops working inside the tree).
- Labels with no kernel object (`Clock`, `Rand`, `Env`, the standard streams)
  stay an in-language guarantee only.
- A kernel without the interface: the run says so and refuses, or runs with
  the in-language checks alone, by a flag. Never silently.

### The statement. A grant that hands authority on is marked

Cheap, static, no kernel: `medaka manifest`, `check-policy` and `run --policy`
say when a grant is not a bound.

- an `Exec` grant, when the run is not confined by Rule 2;
- `FFI`;
- a write grant that admits a file an `Exec` grant names, a directory of
  `PATH`, the policy file, the program's own sources, or Medaka's own files;
- `FileLink` beside a write grant;
- a `Net` pattern other than `*` on a host (a text prefix of a host name
  admits other domains);
- a bare `FileWrite` on Linux (it reaches files that are processes).

Built so far: `run --policy` warns on three of these, where the policy's
elements grant a file to both `FileWrite` and `Exec`, grant writing the policy
file or the program's source, or grant a `Net` host pattern
(`policyRemarks`, `compiler/tools/run_policy.mdk`). A label granted whole is
not remarked on at a run: the warning would print on every run of a program
whose path comes from its arguments, and nothing in the policy could answer
it. The whole grants, `Exec`, `FFI` and `FileLink` are remarked on by
`medaka manifest`, as `note:` lines on standard error beside the element
remarks (`manifestRemarks`, same file). The manifest itself stays alone on
standard output. `check-policy` prints none: its allow list is the host's own,
and its accepted text is compared whole by its callers. Both sets also remark on an
exact `FileRead` element that a `FileWrite` element admits, beside `Exec`,
since §12 made such an element its directory for a started program.

Not remarked on: a write grant over a directory of `PATH` or over Medaka's
own files, which need the host's layout and not the manifest alone.

## 4. What each measure closes

| | Today | The statement | Rule 1 | Rule 2 |
|---|---|---|---|---|
| Link or `..` out of a bound | closed | | | closed again by the kernel |
| #3585 (check-then-use race), files | open | | closed at every bound | closed at the manifest |
| #3585, the program that starts | open | | not built (§11) | closed at the manifest |
| #3644 (existence oracle) | open | | closed (strong form) | |
| A started program reads or writes anything | open, named | flagged | | **closed to the manifest plus the system baseline** |
| A started program uses the network | open, named | flagged | | closed when the row has no `Net` |
| Write grant overlaps an `Exec` grant | open, unnamed | flagged | | the written program is still confined |
| Policy file or source inside a write grant | open, unnamed | flagged | | |
| `Net` host pattern admits other domains | open, unnamed | flagged | | |
| Checker or runtime bug | a hole | | | not an escape for files and network |
| Port, address behind a name | open, named | | | ports can be limited (TCP) |

## 5. Order of work

1. **Now, no decision needed beyond wording:** name the unstated interactions
   in the threat model; add the policy-time remarks of §3 as warnings.
2. **Prototype Rule 2 on Linux under `medaka run --policy`:** one C file in
   `runtime/`, installed after the program is loaded and before `main` runs.
   Measure what a child needs (the baseline), what breaks in the dogfood
   scripts, and the cost.
3. **Rule 1 for the whole-file primitives:** closes #3585 for inner bounds.
4. **macOS, then built binaries** (a binary knows its own row).

## 6. Decisions for Val

1. Whether the manifest becomes a kernel-enforced limit on the process tree
   (Rule 2). This changes what the public claim can say about `Exec`.
   **Decided 2026-12-23: yes, starting with a prototype.**
2. After the prototype (§8), one at a time: whether confinement is on by
   default under `--policy` (**decided 2026-12-23: on by default**, with
   `--no-confine` to turn it off); what a run does on a kernel that lacks it
   (it refuses the run, as §3 says, and `--no-confine` runs it); what a started program
   may read by default (the baseline of §8; **decided 2026-12-23: `/proc`
   stays readable**, never writable); a temporary
   directory of the run's own (**decided 2026-12-23: every held run gets
   one**, §9); whether a built binary confines itself (**decided
  2026-12-23: every built binary does, by default**, §12, with the macOS gaps
  to be closed later).
3. Independently: warn or refuse for the policy-time remarks.

## 7. Not proposed

- **Bounds on arguments** (`Exec "git" ["status"]`). Every tool has its own
  ways to run another program; a list of safe argument shapes is the
  loader-variable list again, per tool.
- **A longer list of refused environment variables.** The list
  (`LD_*`, `DYLD_*`, `GCONV_PATH`) is already incomplete by nature: libraries
  load code by their own variables. Under Rule 2 the list stops mattering.
- **Refusing to follow links** (step 3 of FILE-LINKS-DESIGN.md). Rule 1 gets
  the same result without breaking host links.

## 8. What the prototype measured

Branch `proto/os-confinement` (not for merging as it is), 2026-12-23, on Linux
6.12 with Landlock ABI 6. Under `MEDAKA_CONFINE=1`, `medaka run --policy`
wraps `main` in one more frame that carries the policy; when the frame is
entered the runtime installs a Landlock rule set and, with no `Net` grant, a
seccomp filter that refuses internet sockets. Everything below was run; each
"refused" is the kernel's answer to a program started by `runCommand`, which
the in-language checks do not see.

**What it holds.** Policy: `FileRead = "notes/*"`, `FileWrite = "out/*"`,
`Exec = "sh"`.

| A started program | Without | With the profile |
|---|---|---|
| reads a file outside `notes/` | read | refused |
| reads through a link in `notes/` that leads out | read | refused |
| writes a file outside `out/` | written | refused |
| moves a file from `out/` to outside it | moved | refused |
| writes a program into `out/` and starts it | runs | refused |
| the same, with `Exec` also granting `out/*` | runs | runs, and holds the same profile |
| makes a symbolic link (no `FileLink` grant) | made | refused |
| sends a signal to a process outside the run | sent | refused |
| opens a TCP socket (no `Net` grant) | opened | refused |
| `git commit` whose hook writes outside the grant | hook writes | hook's write refused |
| connects to a Unix socket by its path, outside the grants | connects | **connects** |

The last row is a limit of this kernel: Landlock judges a socket's path from
ABI 9 on. A service that listens on such a socket and acts for its callers is
reachable by a started program until then.

**What still runs.** The four test files that drive `run --policy`
(`test/guide_scripts_test.mdk`, `test/exec_bound_test.mdk`,
`compiler/tools/containment_gate_test.mdk`,
`compiler/tools/agent_rename_test.mdk`) pass with the profile on, 73 tests of
73, as they do without it. The five guide programs that run under a policy
print their recorded output.

**What a started program needs.** With a narrow `Exec` grant the profile adds
a baseline for started programs: `/usr`, `/bin`, `/sbin`, `/lib*` read and
executed, `/etc` read, and six device files (`/dev/null`, `zero`, `full`,
`random`, `urandom`, `tty`). Twenty command lines were tried (`sh`, `git`,
`python3`, `node`, `cc`, `curl`, `make`, `ssh`, `sort`, `mktemp`, `id`, `date`,
`getent`, `nproc`, `ps`):

- Without `/etc`, `node`, `ssh`, `id`, `getent hosts` and reading
  `/etc/hostname` fail. `/etc` belongs in the baseline.
- Without `/sys`, all twenty run. Without `/proc`, `ps` fails and `node`
  counts no processors (`os.cpus()` is empty, with no error); the rest run.
  `/proc` also holds the environment of the user's other processes, so
  whether it is in the baseline is a choice with a cost either way.
- **Temporary files.** `cc`, `mktemp`, `sort` on a large input and Python's
  `tempfile` fail: the temporary directory is outside the grants. With a
  directory of its own granted and named by `TMPDIR`, all four pass. A run
  needs a temporary directory that is its own.
- **Configuration in the home directory.** `git status` fails until the policy
  grants reading `~/.gitconfig`. A tool's own configuration is outside the
  baseline, and the policy has to name it.
- A hook under `.git/hooks/` starts only when `Exec` grants that directory.
  The runtime's check of `Exec` covers the program Medaka starts; what that
  program starts in turn is held by the profile alone, to the baseline and
  the `Exec` elements.

**What the runtime itself had to change.** It kept a started program's output
in two files under `/tmp` and staged `copyFile` through a temporary file; both
moved to files no path names (`memfd_create`). The log
`MEDAKA_PERFORMED_LOG` names is opened before the profile is installed. A
kept run is keyed by whether it is confined.

**Cost.** 100 kept runs, three rounds each way: 32.8 ms of CPU a run without,
33.6 ms with, a difference inside the spread between rounds (30.8 to 35.6).

**Gaps of the prototype, to close before it is more than a prototype.**

- Landlock restricts the thread that asks and what it starts. The program's
  thread is restricted; the threads of `medaka` that exist before it (the one
  that waits, the collector's) are not. They run none of the program's code.
- An element is given to the kernel as its directory, or as the nearest
  directory that exists when the run starts, which is wider than the element.
  The in-language check keeps the exact element for Medaka's own calls.
- `Exec = true` gives started programs the whole file system to read and
  execute. Whether a whole `Exec` should mean that is part of decision 2.
- `Net` is all or none for a started program; no host reaches the kernel.
- Linux only. On another system `MEDAKA_CONFINE=1` stops the run with a
  message. A built binary does not confine itself.
- As root, `sudo` still works: `no_new_privs` takes nothing from a process
  that is already root. The file and network rules hold for root too.

## 9. What `run --policy` does now

The prototype's result is in `medaka run --policy` on Linux, on unless
`--no-confine` is given. What changed from §8 on the way:

- **The profile has its own way in.** The prototype carried the profile as one
  more bound around `main`, marked by its first element. A program's own
  source can write a bound, so the driver now calls the runtime directly
  (`medakaConfineRun`, bound through the C FFI in `compiler/tools/run_cmd.mdk`)
  as its last step before the program's first, on either engine and for a
  kept run.
- **The launch thread is made inside the profile.** Landlock holds the thread
  that asks and what that thread makes afterwards. `process.submit` launches
  from a thread the runtime made at start-up, and in the prototype a program
  launched that way was held by nothing: it wrote a file outside every grant.
  Having that thread take the profile itself puts it in a domain beside the
  program's, and the program could then not signal what it had submitted. So
  the runtime retires the thread before it takes the profile and makes its
  successor after (`mdk_process_launch_thread_retire`,
  `mdk_process_launch_thread_make`).
- **The threads that stay outside.** The collector's threads and the thread
  that waits for the program were made before the profile too, and cannot be
  made again. They run no program code, but they share the process's memory,
  and Landlock lets a started program reach the thread that started it. The
  system-call filter, which does reach every thread, is therefore always on
  and refuses the calls that read or write another process's memory, and no
  write rule ever falls in `/proc`.
- **A filter that cannot be stepped round.** Without `Net` it refuses every
  socket family but Unix. It always refuses `io_uring`, the two terminal calls
  that inject input, and system calls made through another calling convention
  of the machine.
- **Signal scoping only where the kernel is fixed.** The first kernels with
  scoping refused a signal from one thread of a process to another in a
  different domain, which is how the collector stops the world. The profile
  scopes signals only when the kernel reports that fix (Landlock erratum 2).
- **Exact elements.** A write element is its directory; a read or `Exec`
  element is the file there at the start, and nothing when none is. The
  prototype climbed to the nearest directory that existed, which could be far
  above the grant. A write rule that would land on `/` leaves `/proc` and
  `/sys` out, as a whole `FileWrite` does.
- **Old Landlock refuses.** Before Linux 6.2 Landlock cannot keep a file from
  being emptied, so the run is refused as on a kernel with none.
- **`Exec` granted whole** carries the right to read any file, because Landlock
  opens a program to read it. `run --policy` warns when `FileRead` is narrowed
  beside it.
- **No `FileWrite` grant** reaches `/proc` or `/sys`.
- **The system directories are readable by every run**, not only one granted
  `Exec`: name lookup and time zones read `/etc` from inside the process.
- **A started Medaka program can capture output.** `runCommand` and `copyFile`
  fall back to an unnamed file when no temporary file can be made, so a built
  binary started under a profile still runs commands of its own.
- **A temporary directory of the run's own.** Each held run gets a new
  directory under `TMPDIR` (or `/tmp`), mode 0700, with a rule to read and
  write it and none to execute, and `TMPDIR` names it for the program and
  what it starts. Once held, the run cannot remove it: that takes the right
  to write the directory above. A keeper process removes it when the run
  ends, and is forked before the program is loaded, while the driver is a few
  megabytes; forked at the profile it would keep a copy of every page the
  compiler filled (about 130 MB for a one-line program) for as long as the
  run lasts. The keeper is held by nothing and the tree it removes was
  written by held programs, so it works through descriptors, opens nothing
  through a link, and stops after 30 seconds. It is not a child of the run,
  which therefore has no child it did not start; the exception is a run that
  is the first process of a container, which adopts it and ends it.
  The directory stays open in the driver from the moment it is made until the
  profile has its rule, and the rule is given that descriptor. The first
  version added the rule by path after the program was loaded, and a review
  found that whoever could write the directory above (a program left by
  another run whose policy grants it, with `FileLink`) could put a link under
  the name in between and have the rule fall on the link's target.
- **The filter refuses another process's resource limits.** The kernel lets
  any process of the same user read and set them, Landlock does not judge the
  call, and a limit can stop a process outside the run, the keeper included.

Still open from §6: built binaries, `medaka test --policy`, macOS, and Unix
sockets by path.

## 10. Rule 1 for entries and for what a file is

The primitives that make, remove, move or inspect an entry (`makeDir`,
`removeFile`, `removeDir`, `rename`, `renameLink`, `createSymlink`,
`createPrivateEntryRaw`, `setFileMode`, `isSymlink`, `readLink`,
`pathEntryExists`) judged the entry's path and then gave the same text to the
system, which walked it again. On Linux they now hold the directory:

1. The name is judged as before, so a call outside the authority opens
   nothing.
2. The directory part of the path is opened without the right to read it
   (`O_PATH`), links followed, as the system would follow them.
3. The system says where the open directory is; the last name is added to
   that and judged as an entry, against the call's grant and every bound in
   force.
4. The call is made on that name in that directory (`unlinkat`, `mkdirat`,
   `renameat`, `symlinkat`, `fchmodat`, `readlinkat`, `fstatat`).

`rename` holds two directories. The slashes written after a last name go to
the call with it: the calls that make, remove or move an entry follow no link
there either way. A path whose last name is `.` or `..` names no entry the
system makes, removes or moves, and fails as written.

The primitives that ask what a file is or set its time (`statFile`,
`fileMode`, `fileExists`, `canonicalizePath`, `setModifiedTime`) hold the file
the same way and act on the descriptor; `canonicalizePath` answers with the
path the file was judged by. A primitive that inspects an entry or sets its
mode (`isSymlink`, `readLink`, `pathEntryExists`, `setFileMode`) through a
path that ends in `/`, `.` or `..` is one of these: the system resolves the
last name, so what it leads to is held.

`setFileMode` never follows the last name. Where the C library refuses to set
a mode without following (it answers `ENOTSUP`, as it does for every link),
the entry is opened as itself in the held directory and its mode set through
that descriptor.

`fileExists` and `pathEntryExists` answer with a `Bool`, so a hold that finds
the place outside the authority stops the program, as a refused name did. A
hold that fails because no descriptor is left stops it too: `False` would
read as "free to create".

What this slice does not change:

- A directory or file that is held can still be moved by someone else. The
  call then lands where it went, on the object that was judged; this is the
  reading the first slice gave an open file.
- The call's own grant is resolved when the call is made, for the name and
  again for what is held. A swap on the grant's own path between the two
  leaves the call as one made after the swap. What keeps an element naming
  one place is a bound, whose forms are fixed when it is entered
  (`docs/spec/EFFECTS-SEMANTICS.md`: a function runs inside the file bound
  of its own row, and a call inside the bound of the row it is called at).
- `rename` looks at whether the source is a link, then moves it; a link put
  there in between is moved without `FileLink`, inside the bound.
- With no grant and no bound in force nothing is held and the calls are the
  ones made before. macOS has no open without the right to read, and is
  unchanged.
- Every held call needs a free descriptor (`rename` two), where the calls by
  name needed none.

## 11. The program a run starts is not held

Rule 1 as first written also covered the program a run starts: judged by its
real file, then started by that file's path, which the system walks again. On
2026-12-23 the slice was sized and set aside. Holding the file and starting
it from the descriptor closes less than it costs:

- **What it would close.** An `Exec` grant names a path, and its forms are
  canonical paths, not files. Whoever can change a name on the way to a
  granted program can put a file of their own at the granted path, and the
  judgment admits it: that is the limit §2 states, "a write grant over anything
  that is later run or obeyed". A swap between the judgment and the start adds one
  thing to that: starting a file elsewhere that the writer could not copy
  to the granted path, an unreadable or a set-user-id program. Under the
  kernel profile no start gains privilege (`no_new_privs`), and the manifest
  bounds what can start at all.
- **What it would cost.** A script started from a descriptor is named
  `/dev/fd/N` to its interpreter: `$0` changes, the descriptor has to stay
  open in the child, and a script that finds its neighbours by its own path
  stops working. The same holds for any format the system hands to another
  program by path. Holding only native programs would leave the rule with an
  exception for exactly the programs whose text is easiest to replace.

So a started program stays judged by its real file and started by that
path. Reopen this if an `Exec` grant ever comes to name a file (a digest or
an inode) and not a path: then the swap is the only way round the grant,
and holding the descriptor is what makes the grant mean anything.

Left for Rule 1: macOS, which has no open without the right to read and no
`/proc`; its holds would be `O_SEARCH` directories and `F_GETPATH`.

## 12. A built binary holds itself

Decided by Val on 2026-12-23: every binary `medaka build` makes confines
itself with the kernel by default, held to its own manifest; macOS is left
for later and is meant to be done.

**How.** The emitter child of `medaka build` already has the checked manifest
of `main` (the one `medaka manifest` prints). When the build asks
(`MEDAKA_EMIT_CONFINE=1`, which the `build` verb sets unless `--no-confine`),
`compiler/driver/confine_profile.mdk` writes it as the profile text of §9 and
the emitter defines `@mdk_program_profile`, the text, beside
`@mdk_program_main`, and with it `@mdk_program_confine_hook`, the address of
the runtime's `mdk_program_confine`. The runtime names both weakly and calls
through the hook, so a binary from any other verb, from the seed or from an
older compiler carries no profile and links none of the code that installs
one. `main()` in
`runtime/medaka_rt.c` hands the profile to the kernel before it makes the
launch thread or the program's thread, so every thread but the collector's is
in the Landlock domain. That is a stronger place than `run --policy` has: a
run takes its profile on the program's thread, after the driver has loaded
the program.

The profile is part of the entry unit's text. A unit build reuses that text
only while the entry's source and every other module's surface are unchanged,
which is what the manifest of `main` depends on, and the request is part of
the unit store's key.

**What was decided inside it, by the implementer.** Each can be overturned.

- *A kernel that cannot hold the program runs it anyway.* Not Linux, no
  Landlock, or Landlock older than Linux 6.2 (Debian 12, Ubuntu 22.04's
  first kernel): the binary runs with the runtime's checks alone and prints
  nothing. The same where no call installs the system call filter, as under
  valgrind, which is asked before anything is installed.
  `MEDAKA_CONFINE=require` makes it refuse to run there. A run under
  a policy refuses, because its user asked for a policy to hold; a built
  binary's user asked for nothing, and the decision already lets it run
  unheld on macOS. Any other failure to install the profile refuses the run.
- *`FFI` does not turn it off.* The kernel holds foreign code to the file and
  network labels of `main`'s row. A program whose C library opens files has
  to name them in that row.
- *What the decision itself refuses.* A program that worked before and now
  does not: one whose started program reads or writes a file `main`'s row
  does not name (`runCommand "cat" ["data.txt"]` under `Exec "cat"` alone),
  one that starts `sudo` or a debugger, one whose started program opens a
  socket without `Net` in the row, and one whose C library opens files the
  row does not name. Each is the hold doing what it is for; the fix is the
  row, and `MEDAKA_CONFINE=off` or `build --no-confine` are the way round.
- *A manifest that is whole in every label the kernel holds installs
  nothing* (`FileRead`, `FileWrite`, `Exec`, `Net`, `FileLink`). The compiler
  itself is such a program.
- *The temporary directory* is made only for a program that can start
  another or call foreign code, and whose `FileWrite` is not whole. A program
  with neither writes no temporary file its own bounds do not judge, and a
  directory costs a second process for the life of the run.
- *Off switches:* `medaka build --no-confine`, and `MEDAKA_CONFINE=off` in
  the environment of one run. The second is read before the program's first
  step, so the program cannot set it for itself, and a program it starts
  inherits the kernel's hold whatever that program's own environment says.
- *`medaka test` binaries carry no profile.* A policy for tests is a
  separate decision.
- *An exact `FileRead` or `Exec` element that a `FileWrite` element also
  admits* is held by its directory, the nearest one that is there. The
  kernel's rule names the file present at start and not a name, so without
  this a program that makes a file and reads it back, writes it again, or
  renames another onto it is refused by the kernel after its own check
  passed. The cost is that a started program reads that directory. A
  `FileWrite` that is whole does not count: under it every exact element
  would open its directory, an absent `~/.toolrc` all of the home directory.
  Such a program is refused the read of a file it replaced, and reads by a
  pattern instead. This also changes `run --policy`, which before held only
  an element spelled the same in both labels by its directory. A directory the
  run may itself remove and make again is passed over for the one above it.
  `run --policy` remarks on an exact write element beside `Exec`; it does
  not yet remark on a write pattern beside an exact read element, which now
  opens a directory to started programs as well.
- *A `FileRead` or `Exec` pattern whose directory is not there at the start*
  gets no rule, and the run says so on standard error, naming the directory
  (`mdk_confine_absent`). Ruled on #5927 (2026-12-26): a rule on the directory
  above was declined, because a started program would read all of it, and so
  was a broker process. A program that makes a directory under `FileWrite`
  whole and reads it back by a pattern is refused the read until the
  directory is there before the start; one whose `FileWrite` element admits
  making the directory is held by the directory above, as before.
- *The seventeenth profile.* The kernel stacks sixteen. A built program
  started inside sixteen runs inside them with no profile of its own
  (`MEDAKA_CONFINE=require` refuses); a run under a policy refuses. The
  profile is now taken before the system call filter, so that a refusal
  leaves nothing of it in place.
- *A processor the system call filter is not written for* (anything but
  x86-64 and 64-bit Arm) is a system that cannot hold the program.

**What the suites found** once every built fixture held itself. Two of the
three were already wrong under `run --policy` and had no test.

- `fsync` opens what it flushes for reading, and a profile with `FileWrite`
  alone refused the open, so a write-only program could not flush a file or
  the directory it renamed a file into. A file is now flushed through a
  descriptor to write it when reading is refused, and a write rule carries
  the right to list its directories, which is what opening one takes. A
  started program can therefore list a directory it may write.
- A grant of `/dev/stdin` to a program started with a pipe there led the
  profile to a pipe, which the kernel takes no rule for, and the run did not
  start. Such a path now gets no rule; the kernel judges no open of a pipe.
- A fixture whose `main` starts `ln -s` without `FileLink` or `FileWrite` in
  its row: the kernel refused the link. That is the rule working, and the
  fixture's row now says what its child does.

- A program whose `FileWrite` is whole lists `/` to make its write rule,
  leaving out `/proc` and `/sys`. Started by a program that is itself held,
  it may not list `/`, and it did not start. Its rule is then `/` whole, and
  the hold around it decides what it writes. A held Medaka program never
  admits a write to `/proc` or `/sys`, so the two stay out there too.

A built program that cannot be given a temporary directory runs without one,
where a run under a policy does not start: a container with a read-only root
would otherwise refuse every program with `Exec` in its row.

**Measured** (this box, Linux 6.12): a program that prints one line starts in
the same time with and without the profile, within noise (about 3 ms either
way); one that gets a temporary directory pays about 1 ms for the process
that removes it. A binary that holds itself is larger by the runtime's
profile code: about 5 KB on this box, and about 16 KB in CI, where a
30 KB `fib` became 47 KB. `test/diff_compiler_emitted_code_floor.sh`
measures what the backend emits and builds its programs `--no-confine`.

**What CI found.** Two tests use a built binary in a way the profile
refuses, and now say so: a preloaded tracer that writes a log from inside
the program (`test/process_runtime_fixtures/submission_linkage.py`, run with
`MEDAKA_CONFINE=off`), and a program's kept IR linked into another binary as
a library (`compiler/backend/bc_vm_test.mdk`, built `--no-confine`). The
profile's text first took a generated name, which renumbered a program's
other generated names; it has a fixed one.

**Limits.** A linked C library's load-time code (ELF constructors) runs
before `main()`, so before the profile. The kernel holds foreign code from
the program's first call on. The ABI number did not move, because moving it
takes a new seed. A program that holds itself names `mdk_program_confine`,
which a runtime object made before this change (one named by
`MEDAKA_RT_OBJ`) does not define; that every link mode reports the missing
name, and none drops the reference first, is not tested.

**What an independent review found** (2026-12-23, before merging). No
escape and no build that loses its profile. It found correct programs the
kernel refused: a file read in a directory the program makes, a file
removed and written again, a file renamed onto, each by an exact element;
the seventeenth nested program; an element holding a NUL, which ended the
profile text early. All are fixed above and tested in
`test/exec_bound_test.mdk`. It also found that an absent exact element under
`FileWrite` whole opened its whole directory to started programs, which is
why whole no longer counts. A second pass over the fix found no escape and
no half-held state, and three more refusals: a directory removed and made
again (fixed: the rule is on a directory the run cannot replace), a rename
into a directory with more rights (`EXDEV`, the kernel's own rule, now
documented), and a program found by name on `PATH` and then replaced
(documented).

The exact rule the kernel cannot express is "this one name". A process
outside the profile that opens files for the run and hands back descriptors
would express it, and so would a narrower profile taken at each program
start. Neither is built.

**Left.** macOS (Seatbelt for the profile; no `Net` by host name, no
system-call filter); a profile for `medaka test`; a note at build time when a
row grants `Exec` without `Net`, since a started `curl` then has no network.

## 13. Where the claim stops

Decided by Val on 2026-12-26. Asked whether the work of §§8 to 12 was the
right path, she chose this, in the words put to her:

> Redraw the claim. The claim covers what the program asks its runtime for.
> The kernel profile stays on by default as a backstop, stated coarsely,
> outside the claim; I stop hunting it and fix only refusals of correct
> programs. Next host work is a spike of held-directory file primitives.

Two other courses were put to her and passed over: keeping the kernel's hold
inside the claim and carrying it to macOS, and building a host of Medaka's own
now (the program run with no authority of the operating system's, in
WebAssembly or behind a process that performs each operation for it).

### Why

The effects design assumes a host that hands a program its capabilities
(`docs/spec/EFFECTS-SEMANTICS.md` §7, "the host is the handler"). A native
process is handed everything its user has. The work of §§8 to 12 makes up for
that twice. The runtime guards each call: it opens by name with the user's
whole authority, asks the system where the open file is, and compares the text
of that path with the bound (`mdk_open_held`). The kernel profile then states
the same manifest a second time, in Landlock's terms: files that exist when
the run starts, and whole directories. The two do not agree, which is where
the lists of "wider" and "narrower" in the threat model come from.

What was measured on 2026-12-26, on `main` at `b8c151103`:

- `runtime/medaka_rt.c` had 7,092 lines on 2026-12-18 and 11,537 eight days
  later.
- The threat-model page was first written on 2026-12-19 and had 786 lines,
  about 270 of them rules of the kernel profile.
- The independent review of each of PRs #5877, #5880, #5885, #5888 and #5895
  found a fault to fix.
- §3 says "a correct program never meets the kernel's refusal". That no
  longer holds: the page lists about a dozen correct programs the kernel
  refuses (a rename into a directory with more rights, a directory removed and
  made again, a pattern on a directory that is not there yet).
- The kernel's hold exists on Linux 6.2 and later, on two processors.
- The language side converges. The last three passes of #5684 (the
  adversarial hunt) and hunt rounds 6 and 7 found no program that did more
  than its row or its file bound; round 8 found one S0, in the files
  `check --changed` selects, and none in the checker.

A limit on what any native program does to a machine is the claim of an
operating-system sandbox. Dedicated projects have not finished that claim, and
it is not what Medaka adds. What Medaka adds is known before the run, for each
function and each dependency: what the program will ask for.

### What follows

Val chose the sentence above. The list below is the implementer's reading of
it, and each line can be overturned.

| A finding | Is |
|---|---|
| A program's own call performs an effect its row does not list, or reaches a file, program or host its bound does not admit | a hole in the claim: S0, as before |
| A tool gives a verdict the checker would not (`manifest`, `check-policy`, `check --changed`, the MCP server, a kept result) | a hole in the claim, as before |
| A correct program is refused by the kernel profile | loud breakage: S1, as before |
| A program the run started, or foreign code, reaches something the manifest does not name | not a hole in the claim. A line for the hardening notes at most |
| The kernel profile is wider or narrower than a policy for a started program | not a hole in the claim |
| The kernel profile turns out to be the only thing that holds a program's own call | a hole in the claim, to be closed in the runtime's own check and not in the profile |

- **Hunts** cover the checker, the rows written on the primitives, the
  runtime's primitives as the program's own calls reach them, and every tool
  that gives a verdict. They do not cover the Landlock rules, the system-call
  filter, or what a started program can reach.
- **The kernel profile** stays as built and on by default. No rule, filter
  row, newer Landlock interface or macOS profile is added without a new word
  from Val. Nothing of it is removed. Where the profile and a correct
  program disagree, the profile gives way: the refusal is fixed by widening
  the profile, where §12 wrote such a refusal down as a limit. Its tests stay
  as regression tests; none is added to pin what a started program reaches.
  The remarks of §3 stay: they say when a grant is not a bound, which is a
  statement about the claim. Two rulings of hers tie a run to the profile and
  stand until she changes them: `run --policy` refuses to start on a kernel
  that cannot hold it (§9), and a built binary there runs unheld (§12).
- **macOS.** §12 records that the macOS gaps were to be closed later. A
  kernel profile for macOS is no longer planned under this decision. The gap
  in a program's own file calls there is what the trial below aims at. This
  was pointed out to Val on 2026-12-26, and she can restore the profile.
- **Review.** A change to the runtime's authority code is read by a reviewer
  who is not its author before it merges. Each such review so far found a
  fault.
- **Where the runtime holds** has to be stated with the claim. Today a
  program's own file call is held on Linux by the bytecode engine and by a
  built binary. On macOS, and under the tree evaluator on every system, a
  bound is compared as path text and nothing is held, so the race of #3585
  (check-then-use race) is open there against the claim itself.
- **Rule 1's next step is a trial of its strong form** (§3): a descriptor for
  each element of a bound, taken when the bound is entered, and every path
  resolved beneath it by the kernel. It needs no `/proc`. macOS has the same
  primitive in its current headers (`O_RESOLVE_BENEATH` for `openat`, in
  `bsd/sys/fcntl.h` of xnu; which release first had it was not confirmed).
  The trial measures which entries of the threat model it removes, which
  correct programs it refuses, and what a call costs, before anything is
  proposed for building. Until it reports, the form of §10 is not extended:
  no hold on macOS by `F_GETPATH`, none in the tree evaluator, none for the
  program a run starts (§11), and no separate fix for #3585 or #3644
  (existence oracle through `..`). Two questions it has to answer are a bound
  on a directory that is not there when the bound is entered, and a grant
  with no bound around the call.
- **The threat-model page** is to be organised by who the opponent is, the
  program's source, with the kernel's rules moved to a page of hardening
  notes. The public wording and the deploy are Val's.
- **A temporary file** is inside the claim without the profile:
  `makeTempDir` carries `FileWrite` over the whole domain, so a program that
  makes one shows that in its manifest. The run's private directory of §9
  serves started programs.
- **`Exec` and `FFI` hand authority on**, as §2 says, and the claim says
  which program starts and that foreign code is called, no more. The answer
  inside the language is a library of typed operations over a tool, so that a
  policy can deny `Exec` itself (epic #4412, capability-checked agent
  scripts, milestone A2, not started). It needs something the language lacks:
  a body may perform less than its signature and never more, so a library
  cannot yet put a label of its own in place of `Exec`.
- **A host of Medaka's own** was not chosen and is not ruled out. The reason
  to take it up would be a need to run hostile Medaka, such as plugins, where
  a fault in the checker or the runtime must not be an escape. It does not
  remove the handoff of `Exec`: a native program needs the operating system's
  sandbox whatever runs its parent.
- **The static system is unchanged.** Rows, authorities and the solver are as
  they were.
