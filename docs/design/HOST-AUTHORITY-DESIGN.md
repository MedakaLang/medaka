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
- *Listing the rules:* `MEDAKA_CONFINE_RULES=1` in the environment makes the
  profile say each file rule it asks the kernel for, on standard error, but
  the one on a held run's temporary directory
  (`mdk_confine_say`; `docs/ops/TOOLING-REFERENCE.md`). The lines are what
  the profile asks for, said before the kernel takes it. A test can then pin
  which directory an element is ruled on without starting a program that
  tries what the rule should refuse.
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
- *A pattern with no stem whose own directory is a file* (an entry that is
  there and is no directory), named by the pattern itself, is ruled as
  an exact element that names the file. Its `FileWrite` rule is on the
  directory that holds the file, since making, removing or replacing a name
  is a write to its directory. Its `FileRead` rule is on the file that is
  there, or on the directory that holds it where a `FileWrite` element admits
  writing the file. An exact path that reaches a pattern-ranging binder is
  closed to such a pattern (EFFECTS-SEMANTICS §2.3), so a program that passes
  a regular file's path there is held as one that names the file exactly. A
  rule on the file alone refused removing it and reading back what was
  written in its place
  (`test/native_fixtures/confinement/closed_root_file.mdk`). This holds for a
  written pattern as for an inferred one, so a manifest that says
  `"f.txt/*"` of a regular file gives a started program the directory that
  holds `f.txt`, as one that says `"f.txt"` does.

  The pattern names the file itself where the program's own check admits
  the pattern's directory as an entry, and the rule asks that same
  question (`mdk_form_names_file`, `mdk_text_names`): the directory as it
  is written is its canonical path, or has the file's own name in a
  directory that leads to the one that holds it. A directory written as a
  link to a file is not such a name, however the link is spelled
  (`link`, `link/`, `link/.`) and whatever the link is called: the
  pattern admits no request through the link, and it is ruled on the file
  the link leads to and on nothing beside it. A file reached through a
  directory that is a link is named by the pattern, and its holder is the
  directory the link leads to.
  `test/exec_bound_test.mdk` reads the rules for each kind of entry.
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
- **A path through a link that leads to nothing** is judged by the runtime as
  §14 says ("A link that leads to no file"), and the kernel profile follows
  only in part. A profile's rule names what is there when the run starts. So a
  read element that leads to nothing then has no rule, unless a `FileWrite`
  element admits the place it points at: the runtime admits a read there once
  the place is made, and the kernel refuses it (`EACCES`). Nor does the kernel
  know that a link was pointed elsewhere: that refusal is the runtime's alone.

## 14. The file check, rebuilt on a held directory

**Chosen by Val on 2026-12-26**, after the trial §13 asked for and a review of
its design by an agent that did not write it. The option as put to her: "Build
it, in Go's simple form, Linux and macOS, staged." The other two were to port
§10's check to macOS, and to leave the limits as published.

### What the trial found

- **The checker is already lexical.** It admits a path under a bound only when
  the path's text leads into the element as written
  (`docs/spec/EFFECTS-SEMANTICS.md`, "the order compares normalized paths"). The
  run-time check of §5 and §10 is the odd one out: it compares resolved text.
- **The kernel does the walk correctly.** A probe of `openat2` with
  `RESOLVE_BENEATH` gave the expected answer in 23 cases: every link out, every
  link swapped in after entry and every write through a dangling link was
  refused, and nothing was made outside.
- **Cost today.** A `readFile` under a grant makes 39 system calls, and 10 with
  no grant (13 `readlink`, 8 `newfstatat` and 4 `getcwd` of the difference).
  A call with a literal path carries its own exact grant even under a
  whole-domain row, so it pays this.
- **Calls that differ.** A shadow in the runtime logged today's verdict beside
  a held directory's for 1,490 bounded file calls of the confinement fixtures
  and the containment gate. Of 1,027 admitted today, 21 differ: 7 leave the
  bound by `..` and come back through a link outside it (#3644's shape), 3 are
  `cfg/../cfg/a.txt`, 6 follow a link from one granted directory into another,
  and 5 name a directory that is absent, where the call fails either way.
  These suites are written to reach such edges. No suite of ordinary programs
  makes a bounded file call, so there is no measure of those yet.
- **The review** found twelve faults in the first written design. Two were
  escapes, both in a fallback that followed a link out of one held directory
  into another by matching text. That fallback is gone: see "Links" below.

### The rule

It covers the file calls a program makes itself, under a `FileRead` or
`FileWrite` grant or bound. `Exec`, `Net`, an open stream and the kernel
profile are not part of it (see "What keeps §5's check").

**An element is fixed as text when its bound is entered, as before.** For a
pattern `d/s*` that is the canonical path of `d` and the stem `s`; for an exact
element, the canonical path of what it leads to and, for a call on an entry,
the canonical path of its directory with its own name. A call's own grant is
fixed at the call. New beside each: the element's text as written, made
absolute over the working directory by text alone. No descriptor is kept
between calls, so a bound has nothing to close, on any way out of it.

**An element is fixed inside the bounds around it.** The canonical path passes
over the way to it: one that leaves the enclosing bound and comes back has a
canonical path or none by what stands outside (#6350). So an element of a bound
entered inside others of its kind is judged by them as a call's path is, its
text first and then the walk, and one that any of them refuses is fixed to
nothing (`mdk_fixed_leave`). An exact element is judged twice, by what it leads
to and as an entry, since the way to a link is not the way through it; a stem is
judged as a name that it begins. A walk that fails where the system fails too
(`ENOENT`, `ENOTDIR`, `ELOOP`, `EACCES`) has left nothing, and the element stays
as it was read. One that fails for a limit of its own (more directories or
descriptors than it may hold) counts as a refusal, since the system could go on
from there. An element that is its own canonical path has no link on its way and
is not walked, so an ordinary element costs nothing more. An element spelt
through `/proc` or a descriptor's name keeps the canonical path. The element
and the walk are read one after the other, and so are the name of an open
stream and its canonical form: a second process that keeps turning the link
between a target inside and one that leaves and comes back can still tell what
the canonical path tells, from a few dozen calls. A program alone cannot, for an
element is fixed with the links its spelling passes as well: the place of each
and its text (`mdk_way_links`). A program that may write a directory the
spelling passes could point such a link out of the bound and back, and learn
from the answer whether the place outside is there. So a path that matches by
the element's spelling is first walked link by link, and at the first link that
is none of those the element no longer answers for it (`mdk_way_kept`); what the
new text leads to is not looked at. One kind of new text is followed: one that
names no directory but those on the way to the element's own place, as `./kept`
where the link said `kept`. An element with no link on its way has none of
this to do, and a link *under* a pattern's directory is the walk's affair, so a
`current -> releases/7` beneath `"app/*"` can be pointed at another release.

**An element of `Exec` is judged by another rule.** The walk above refuses a
link with an absolute target and a link that leaves the bound at all. Programs
are reached through both every day: `/usr/bin/awk` is a link to
`/etc/alternatives/awk`, which is a link to `/usr/bin/mawk`, and `/bin/python3`
passes two more. So what is refused is narrower: a way on which one text, the
path's or one link's, enters a name and then leaves it by a `..`, where that
name is a directory the bound does not know of (`mdk_program_way`,
`mdk_program_strays`). `in/l -> ../out/d/../../in/kept` is such a link. A `..`
that a link's target begins with is not such a `..`: it leaves the directories
the link is in, which are there. An element of a bound entered inside others is
judged by each of them so, and one that any refuses is fixed to nothing. A
program path is judged so at the start, by the call's grant and by every bound.
None of some 7,000 links under `/usr`, `/etc` and `/opt` of a Debian 13 machine
has this shape.

An element written through such a link of its own, in the row of `main` or a
policy, names it: the names that spelling passes are the element's to pass, for
as long as every link on it is one the element was fixed through, by the check
above.

A refusal adds that a link leaves the authority and comes back where the text of
a link says so by itself: one in a directory the authority knows, reached
through no link outside it (`mdk_target_leaves`). Where only the walk shows it, the
message is the plain one, since the walk has read what stands outside.

Two things still tell. A link of the bound that leads to a *link* outside which
leads back in is followed, since that is the alternatives' shape, so a program
that may make a link in its bound learns whether such a link stands at a place.
It learns nothing of a file, of a directory or of a link that leads elsewhere.
And a name is looked up in `PATH` through links, as the system does, so a
program that may write a directory of `PATH` learns from "no such program"
against a refusal whether its link there has a target.

A stream whose name goes through a link is walked at each read and write, which
takes descriptors: where none are left the call fails with `EMFILE`, and a
stream opened by a path with no link on it goes on. Judging by the canonical
form there would give the answer back to a program that uses up its own
descriptors.

**A call's path is read as the checker reads it.** It is made absolute over the
working directory by text; `.` and empty names are dropped; a `..` removes the
name before it only while that name is one of the working directory's own,
which is no link, and at the root it is dropped. Any other `..` stays in the
path. Three things are settled before that reading:

- The empty path is refused, and an element whose text is empty admits no
  path. Made absolute, either would be the working directory.
- Whether the path as the program wrote it ended in `/` or `.` is kept beside
  the text, which loses it. Such a path names a directory: its last name is
  followed, it must be a directory, and the call is never one on an entry. A
  link's target that ends so is read the same way. Such a path is opened as a
  directory and never made: a write to `cfg/sub/` is the system's `EISDIR`,
  whether `sub` is a directory, a file or absent. A write to `cfg/sub/.` is
  `EISDIR` where `sub` is a directory, and otherwise the error of looking
  `sub` up as one: `ENOTDIR` for a file, `ENOENT` for nothing.
- A path whose text lies under `/proc`, or is one of the names `/dev` has for
  the process's own descriptors (`/dev/fd`, `/dev/stdin`, `/dev/stdout`,
  `/dev/stderr`), keeps §5's check whole. The rest of `/dev` is ordinary,
  `/dev/shm` included.

**An element admits a call in three steps.**

1. *By text.* The path's text must lead into the element: equal an exact
   element's text, or lie under a pattern's directory with a first name that
   begins with the stem. A first name of `..` begins with no stem. Both the
   written text and the canonical text of the element are tried. If neither
   matches, the element does not admit the call, and nothing is looked up.

   The rest of the path is then read as the checker reads it, a `..` removing
   the name before it. A `..` that would remove a name of the pattern's own
   directory, or the name a stem admits, is a refusal, and nothing is looked
   up: `cfg/sub/../a.txt` goes on, `cfg/sub/../../x` does not, whatever `sub`
   is. This is stricter than the walk of step 3, which would let a `..` after
   a link into a deeper directory climb as far as that link went down. The
   checker cannot see a link, and the two agree this way.
2. *The element's directory is opened with no link followed.* The canonical
   path fixed at entry held no link then. It is walked from `/` with every
   name required to be a directory that is no link (`openat2` with
   `RESOLVE_NO_SYMLINKS`; where that is absent, one `openat` with `O_NOFOLLOW`
   for each name). A name on it that has become a link is a refusal. A name
   that has become another directory is followed: a bound names a place, as
   it does today, and `removeDir "out"` then `makeDir "out"` leaves `out/*`
   working. Under a stem the first name of the rest is entered the same way,
   with no link followed, and becomes the directory the walk is held to.

   An element fixed through a link names where the link led then. A path that
   matched by the element's *written* text is admitted only while that text,
   its links followed, still leads to the directory just opened. If the link
   has been pointed elsewhere the call is a refusal, as it is today, and not
   a call on the old directory in silence. The same holds where the directory
   could not be opened at all, removed since the element was fixed: that
   failure is the element's answer only while the written text still names
   the directory (`mdk_names_now`, by its canonical form or by where its link
   points), and a text that has come to name another directory is refused, so
   a file standing there is not answered for with "no file".
3. *The rest is walked beneath that directory.* One name at a time, each
   opened relative to the descriptor of the one before (`openat`), with the
   descriptors kept on a stack. A `..` pops the stack, and at the bottom it is
   a refusal: nothing outside is looked up. The result is a *place*: the
   descriptor of the last directory and the last name, or a directory by
   itself. The stack holds 128 directories; a path that goes deeper is the
   system's `ENAMETOOLONG`.

A pattern with no stem also admits its own directory. To list it or ask what
it is, the place is the directory step 2 opened. To remove it, rename it or
make it, the place is its name in its parent, the parent opened as in step
2. The element's written text names that entry too when a link led to the
directory above it. When the written text's own last name is the link, it
names the link, which the pattern does not admit. Where no directory is at
the pattern's place (nothing is there yet, or a file is), the place is that
name in its parent for every call, so a program can make the directory it
was granted. Every element of an authority is tried: one that refuses ends
that element, not the call.

**Links.** A link met in step 3 is read and its target walked in its place, from
the directory the link is in, at most 40 times a call. A target that is an
absolute path is a refusal, wherever it leads, and so is one that climbs above
the directory the walk is held to. There is no second directory to continue
in: a link from one granted directory into another is a refusal, as it is in
the Go library's rooted directory (os.Root). A call that acts on an entry does not look its last name up.
Any other call follows a link at the last name the same way, and a link whose
target is absent is a refusal, as today.

**An exact element** has no rest. Its place is its directory, opened as in
step 2, and its name. A call that is not on an entry opens the name with no
link followed, so a link put there after the bound was entered is a refusal;
what the element led to when it was fixed is the element's other form, and is
opened the same way.

**Several authorities.** A call under a grant and under bounds is admitted when
each admits it. The grant is asked first and then the bounds from the
innermost out. A refusal by text (step 1), or by an element spelt with no link
of its own, rests on nothing outside that element: the first authority to give
one is the one the refusal names, and ends the asking. Any other refusal rests
on where an element's own links lead, which for an inner authority can be a
place that an outer one does not admit. So the outer ones are asked too, and
the refusal names the outermost that refuses: the same one, with the same text,
whatever stands at that place (#6338).
Each gives a place, and the places must be the same: the same name in
the same directory (`st_dev`, `st_ino`), or the same file where one of them
is a directory by itself. The call is then made
once, at that place, by its `*at` form with no link followed at the name
(`openat`, `unlinkat`, `renameat`, `mkdirat`, `fstatat`, ...). So a file is
created, truncated or opened for its side effects at most once, and only
after every authority has admitted it.

**A grant that is the path.** An exact grant whose text is the path's own
checks nothing a bound does not, and is skipped: the bounds give the place.
A call at a literal path always has one, because a call runs inside the bound
of its own row (the ruling of 2026-12-21), and that row is the path. So such a
call is judged once and not twice, and no write it was refused is admitted: a
write through a dangling link at a literal path is refused as before, whatever
the row of the function around it.

**A link that leads to no file** (#5562, adopted under decision-triage on
2026-12-27; until then every call that followed such a link was refused, and
`fileExists` panicked where the system says `False`). A read, or a question
whether a file exists, is judged by where the link points:

- Under a pattern, a target that stays beneath the held directory and is
  absent is an absent file. The call is not made and fails with `ENOENT`, as
  a failure of the walk does, so a refusal by any other authority still comes
  first. A target that leaves is refused as any link out is.
- An exact element, and the directory of a pattern, can itself lead to nothing
  through a link, at its last name or above it (`cur/f` and `cur/*`, with
  `cur` a link to a directory that was removed, #6210). There is no directory
  to stay beneath. The place the path points at is read when the element is
  fixed (`pointed`: each link with no target replaced by its target, and the
  canonical form of the result), and a read is at that place. It is `ENOENT` while nothing is there
  and the link still points there, the file once one is made, and a refusal
  when the link has been pointed elsewhere since. So a read under an exact
  grant at a link reaches the link's target wherever it is, as it does when
  the target is there as the bound is entered.
- The place may be one the walk cannot reach, its directory not there (a
  link to `missing/x`, or a target whose directory was removed after the
  bound was entered). The walk's failure is the element's answer only for a
  path that is shown to name the place still, so the path is read again
  (`mdk_names_now`): by its canonical form, or by where it points when it is
  a link with no target. Any other path is refused as outside: one that has
  come to name another place or a file, and also one whose reading fails for
  another reason though its link was not touched, where the system has an
  error of its own (a directory on the way replaced by a file, `ENOTDIR`; a
  target with a `..` after an absent name, `ENOENT`). An element
  answers "no file" for no path but one that names its place now.
- That refusal is one text, "is outside the granted authority", whether or
  not anything is at the new place, and the same for an element that led to
  nothing when it was fixed: what it led to then can be outside the bounds
  around it, and is not told apart either.
- A link whose target goes out of a bound and comes back in
  (`../out/d/../../in/x`) leads to a place inside, if `out/d` is there. A
  plain link `in/l` to `../out/d`, with `out/d` itself a link to `../in/kept`,
  does the same with no `..` after the name outside. A pattern around it
  refuses the link. An element entered inside that pattern while the link is so
  is fixed to nothing (above), and a stream whose name goes through the link is
  refused by the walk ("What keeps §5's check", below), so neither tells of
  `out/d` (`link_returns`, `link_returns_stream`).
- The check by canonical form (§5) admits the same place to a read under a
  bound, so a reader opened at the link once its target is there, and
  `canonicalizePath` of it, are held as the read is.
- A target that names a directory by its spelling (`gone/`, `gone/.`) is the
  name before it. Once a file is made at that name the link does not lead to
  it, since the system reads the target as a directory (`ENOTDIR`): the read
  is refused as outside.
- The kernel's rule for such a read element is the rule of an absent file
  named exactly, at the place the link points at: none, unless a `FileWrite`
  element admits that place, and then the directory that holds it.
- Every write through such a link is refused, before and after its target is
  there: the rule admits no write.
- An element that led to nothing for another reason names no place and
  refuses a read too: a link to
  itself, a link through a file, a target with a `..` after an absent name. A
  call at a literal path is under such an element, since its own row is the
  path. An element that names a directory by its spelling (`link/`, `link/.`)
  at a link with no target is read as the link is. Under a pattern the walk has its own answer
  for each of these (the system's `ELOOP`, `ENOTDIR` or `ENOENT`), and the
  two are not made one here.
- A path its canonical form judges (§5) is refused when it has none. That
  refusal too names the outermost authority that refuses, and has the one
  text.

**Refusals** are `ENOTCAPABLE` with the path as the program wrote it and the
authority, and never name a place outside the bound. A path that climbs out,
or a link whose target is an absolute path, "is outside the granted
authority", whether or not anything is there: telling would mean looking. A
link inside the bound whose target is absent "cannot be resolved" to a write,
as today, and one whose target climbs out "is outside" before the target is looked at.
A name that is absent inside the bound is the system's `ENOENT`, and so is a
`..` after an absent name that stays inside, which today cannot be resolved.
The walk can fail for the system's own reasons (a name on the way that is
absent or no directory, a directory that may not be searched, more than 40
links). That is no refusal, and the call is not made: it gives the system's
error, whether it acts at its place or is still made by its name, since the
name may lead where the walk never went. `fileExists` and `pathEntryExists`
answer `False`.

### What changes for a program

Refused, where admitted today:

- a link inside a granted directory whose target is an absolute path, even one
  that leads back inside;
- a link that leads from one granted directory into another;
- a `..` that leaves the directory a bound names and comes back
  (`cfg/../cfg/a.txt`, and #3644's `cfg/../elsewhere/../cfg/a.txt`);
- under a stem (`logs/app-*`), a link at the name the stem admits
  (`logs/app-current -> app-1`), and a `..` from one admitted name to another
  (`logs/app-1/../app-2`);
- a `..` that climbs above a bound's directory by its text, where a link
  before it led deeper, so that the resolved path stayed inside
  (`cfg/deep/../../a.txt` with `cfg/deep -> sub/deeper`);
- a path that reaches an element's file under another name: through a link
  from outside the element, or through the element's own link after it was
  pointed elsewhere, even when the new target is a place another element
  admits.

Val was shown the first three. The others are the simple form's consequence
and are for her to overturn; the stem's link can be relaxed for a target that
is one name in the same directory.

Nothing that was refused is admitted.

Closed, for the calls each stage moves: the window between the check and the
use (#3585) on Linux and macOS, with no `/proc`; the empty file a swapped
write could leave; #3644's oracle, since step 3 refuses at the bottom of the
stack before it looks at anything. Where §5's check stays (below) the oracle
stays, but for a program path, which is refused by its text.

Unchanged: a hard link or a mount inside a bound leads where it leads; a
directory someone else renames into a bound's place is the bound; a
directory someone else moves out of a bound while a call is walking through
it takes the call with it.

One thing a held directory allows that a path does not: a `..` out of a
directory the process may not search. The walk holds such a directory
without searching it and steps back, so `cfg/priv/../a.txt` is read at its
place where the same path given to the system is `EACCES`. The place is
inside the bound. The two ports call by path, and give `EACCES` there.

### What keeps §5's check

- **`Exec`.** A program is judged by its canonical path and started by that
  path. `posix_spawn` takes no descriptor, and `execveat` on a descriptor
  opened close-on-exec cannot run a script. A program path is read by its
  text before that, and one that keeps a `..` is refused with nothing looked
  up (`mdk_program_judge`), which closes #3644's oracle for it. That is the
  checker's reading: a `..` after a named directory is not resolved,
  because the directory can be a link, so a text that holds one is within
  an element only by the element's own spelling. The checker takes a
  literal so under an exact element of the same text, and a literal or an
  append to one under a pattern written with the same `..`
  (`"./sub/../bin/tool"` and `"./sub/../bin/" ++ name` under
  `"./sub/../bin/*"`). The runtime leaves a path that
  leads into either kind of element by its spelling to the canonical form,
  and `*`. Step 3 admits more for a file
  (`cfg/sub/../a.txt` under `"cfg/*"`), since its walk holds the directory
  the `..` steps back into; no walk holds one here. What a link on a
  program path leads to is still read: the path is admitted or refused by
  where the link leads. A refusal says the same whether a link on the path
  had a target outside the bound or not: "cannot be resolved to a real path"
  is said only where the place the path stops at is the authority's own. It
  names the outermost authority that refuses, since which of several inner
  ones refuses first would depend on the link's target. A link that leaves
  the bound and comes back is refused ("The rule", above).
- **An open stream.** The open is judged by the rule and acts at its place.
  Each read and write is judged against the grant and the bounds in force, by
  its path and by the path the stream had when it was opened. The stream's path
  is walked first, and a refusal by the walk is the answer. Then §5's check
  judges it, so nothing is admitted that §5 refuses. The walk does not replace
  §5's check because the file is held already: a log renamed while it is read
  has a name that leads to nothing, for which the walk has no place, and the
  reading goes on. A path that is its own canonical path has no link on it and
  is not walked. The walk refuses a stream that §5's check admitted in one case
  more than the one it is here for: a stream opened under a wider authority by
  a path whose links leave the bound now in force, or hold an absolute path, and
  lead back in. An ordinary read of that path is refused too.
- **A path under `/proc`, `/dev/fd`, `/dev/stdin`, `/dev/stdout` or
  `/dev/stderr`**, which is where the process's own descriptors have names,
  and where a link is not an ordinary link.
- **`canonicalizePath`**, which has to produce text. It takes the file at
  its place, as a call that asks what a file is does, and the text it answers
  with is judged by §5's check.

### Stages

Each is reviewed before merge by an agent that did not write it.

1. The reader of a path's text, the walk and the place (`mdk_judge` in
   `runtime/medaka_rt.c`). Every file call is judged by the rule from this
   stage on. The calls that open a file's contents or list a directory also
   act at the place they were judged at; the others are judged, and then made
   by name under §5's holds as before. The confinement fixtures hold the built
   binary, the tree evaluator and the wasm host to one expected output, so the
   same verdicts go into the other two in this stage:
   `compiler/eval/file_place.mdk` and the host's port
   (`playground/medaka_host.mjs`). Neither holds anything between its check
   and its call; the threat model says so already. A place is a canonical
   path's text there, so two names of one file through a hard link or a mount
   are two places, where the runtime compares the files. A name these two
   cannot look at is not known to be absent, and may be a link, so it fails
   the walk. A place whose text is longer than the system reads is such a
   name: the runtime judges it, and the two fail the call (`long_place`).
   The reviews of this stage found three escapes, all in the ports and none
   in the runtime: two took an unreadable name for an absent one, and the
   third took a file for a directory because a file is its own canonical
   path too (`own_directory`). The spec's run-time section and the "Known
   holes" change with this stage.
2. The calls that act on an entry, those that ask what a file is, and the
   open of a stream act at their place too (the next section). §10's holds
   stay only for a path that keeps §5's check. The review of this stage's
   contract found no escape and five gaps, which the section closes: a
   spelling that mixes the forms (`cfg/sub/./`), a `removeFile` that could
   reach the system after the name had changed, the directory that a stat
   call's spelling requires, a directory left unheld for `cfg/sub/.`, and
   what the invariant does not cover. The review of the code changed a name
   before each system call of twenty calls on forty paths, and raced a
   second process against them, and no call acted outside its bound. It
   found one refusal that named a place outside the bound, for a file moved
   out while a call held it, and answers that were not the system's: a
   path too long to be read, a stream on `cfg/a/./`, a link the walk cannot
   follow with a `/` after it, a link with an empty target, and the order of
   a move's two answers. Each is closed or named below and pinned
   (`system_answers`, `stream_spelt`, the `moved-` cases of
   `test/runtime_c_abi_fixtures/held_object.c`). A second review, of those
   answers, ran the same changes of name five million times with no call
   outside its bound, and found that the answer first given for a link the
   walk cannot follow, to judge the entry alone as Linux does, let the two
   ports make a call through a link the walk had given up on and a system
   that follows a link before a `/` had not. That answer is withdrawn: the
   walk's failure is the call's, on every engine. A third review, of the
   withdrawal, ran eight million changes of name and the two ports under a
   system made to follow a link before a `/`, with no call outside its
   bound. It found a path of more than about 8 KiB refused by three engines
   and answered by the fourth, and answers that differed between engines or
   from the system and were not named: `rename` from a link with a `/` after
   it, and `canonicalizePath` of a path too long to read. Each is closed or
   named below and pinned (`late_answers`). A fourth review, of those
   answers, made every system call of the runtime a step, where the earlier
   ones had begun after the calls that read an authority's element, and ran
   four million changes of name more with no call outside its bound. It
   found `canonicalizePath` of a path too long to read answering `EIO` where
   the system has no `O_PATH` (closed), and answers this section had not
   named: `rename` on a file system that is read-only or is not the
   destination's, and a path written as a literal too long to read. They
   are named below.
3. macOS confirmed in CI; what §10 built that nothing calls any more is
   removed; a faster walk where it is measured to matter. Done as measured
   ("Stage 3", below): the macOS job runs the verdicts on every engine, and
   they are Linux's; nothing of §10 was left uncalled, and two functions of
   it that no test ran have one; the walk's cost is measured and left.

Beside the stages: a program path that keeps a `..` is refused by its text
("What keeps §5's check", above).

### Stage 2: an entry, what a file is, a stream

After this stage a call that an authority holds to a place acts at that
place. **Every system call such a call makes names one component, or `.`, in
a directory the runtime holds, and follows no link.** The system is never
handed a `/`, so it resolves no name the walk did not. Three things stand
outside that sentence:

- *The judging.* The walk looks up one name at a time in a directory it
  holds. Four of its steps take a whole path, and each only compares:
  nothing is read, written, made or removed through one. An element's
  canonical form is read by path when its bound is entered. The element's
  directory is opened by that path with no link followed (step 2 of the
  rule). Where an element is spelt through a link, the system is asked by
  path, links followed, whether the directory as written is the element's.
  And §5's check, after `canonicalizePath` or the open of a stream, looks at
  the path the system gives for the file, with no link followed.
- *A mode or a time set on a file that is held.* Linux holds the file by a
  descriptor that may not read or write it (`O_PATH`). A mode is set on such
  a descriptor only through its entry `/proc/self/fd/N`, and so is a time on
  a kernel before 5.8. That path names the descriptor and no place in the
  tree. With no `/proc` the mode call is `ENOTSUP`.
- *A call that no authority holds to a place.* One with no grant and under no
  bound, one whose every authority is `*`, and one whose only authority is an
  exact grant that is the path's own text, or that text without the `/` that
  ends it, are made by the path as written, as before. A path that keeps §5's check (`/proc`, the descriptor names of
  `/dev`) keeps §10's holds.

**How a path spells its last name.** The system reads the spelling to decide
whether a call is one on an entry, and so does the runtime, on the path as
the program wrote it. Its trailing `/` aside, a path ends in a name
(`cfg/sub`), in a name and then `/` (`cfg/sub/`, `cfg/sub//`), in `.` or `..`
(`cfg/sub/.`, `cfg/sub/./`, `cfg/sub/..`), or has no component (`/`).

**A call on an entry** (`makeDir`, `removeFile`, `removeDir`, both paths of
`rename` and `renameLink`, `createSymlink`, `createPrivateEntryRaw`).

- *The path ends in a name.* It is judged as an entry (stage 1), and the call
  is made by the `at` form of its system call (`mkdirat`, `unlinkat`,
  `renameat`, `symlinkat`) on the place's name in the place's directory.
- *A name and then `/`.* The path is judged twice. As written it names a
  directory, and is judged by what it leads to, its last name followed: that
  is where a system that follows a link before a `/` would act. Linux makes
  such a call on the entry, so the path without its `/` is then judged as an
  entry, and the call is made on that name. A refusal by either names the
  path as the program wrote it. Where the name is a link the two are
  different entries, and the second can refuse what the first admitted: a
  pattern spelt through a link (`lnk/*`) admits the directory the link leads
  to and not the entry `lnk`, and so does an exact element that ends in `/`
  (`slash_entry`). A first judging that fails is the call's failure, and
  the second is not made (`system_answers`).

  The system no longer sees the `/`, so the runtime answers for it, with
  what Linux answers by path:
  - `makeDir` and `removeDir` need nothing more. `mkdirat`, and `unlinkat`
    with `AT_REMOVEDIR`, say of a link or a file what the system says of the
    path.
  - `removeFile` never calls the system. It looks at the entry and answers
    `ENOENT` for none, `EISDIR` for a directory (`EPERM` where the system
    says that of a directory) and `ENOTDIR` for anything else. No entry is
    removed by a path that says it is a directory, whatever it becomes after
    the look.
  - `rename` from such a path is `ENOTDIR` when the source is no directory,
    and so is `rename` to such a path.
  - `createSymlink` makes nothing: `EEXIST` where an entry is and `ENOENT`
    where none is.
  - The file form of `createPrivateEntryRaw` is `EISDIR`.
- *The path ends in `.` or `..`, or has no component.* It names a directory
  by itself and is judged by what it leads to. That directory is held: where
  the walk left it as a name it had read as no link, the name is opened with
  no link followed, and a link found there is a refusal. The call is made on
  `.` in it, and the system says why it makes, removes and moves no such
  entry: `EEXIST` for a make, `EINVAL` for `removeDir`, `EISDIR` for
  `removeFile`, `EBUSY` for a rename. Two answers are the runtime's, since
  the system gives them for a spelling it no longer sees: `removeDir` of a
  path that ends in `..` is `ENOTEMPTY`, and of `/` is `EBUSY`.

`createSymlink` reads its target before it looks its path up, as the system
does. An empty target is `ENOENT` and one longer than the system takes is
`ENAMETOOLONG`, for every spelling of the path, wherever the walk found a
place for it. A refusal comes before both, and so does a walk that failed.

`rename` judges both paths, the source's and then the destination's, and
then looks at the source. A path the walk placed and where the call then
cannot be made is one the move itself would fail on: one that names a
directory by itself and leads to none (`cfg/a.txt/.`), or one longer than
the system reads. Its answer waits. The answers come in this order:

1. A refusal of the source, or a failure of its walk; then the same of the
   destination. So a refusal of the destination, and a failure of its walk,
   come before any answer that waits.
2. The source's answer that waited.
3. What the look at the source says: `ENOENT` for one that is absent,
   `ENOTDIR` for one that ends in `/` and leads to a file, the refusal for
   one that is a link, and `ENOTDIR` for what is no directory and is moved
   to a path that ends in `/`.
4. The destination's answer that waited.
5. `ENOTDIR` for a source that is a link to a directory with a `/` after
   it, unless the destination names a directory by itself. The system gives
   this answer after its own for the destination, and so does the runtime:
   what the path leads to is looked at where the walk placed it, with no
   link followed.
6. The system's answer to the move, made on the two names in the
   directories held: `EBUSY` for a destination that names a directory by
   itself, and whatever else it says.

`rename` of a link is a refusal, as before (`late_answers`). `renameLink` of a path that names a directory by its spelling
follows the last name, so what it leads to is no link: `EINVAL`, or the
error of leading there. The look and the move are two calls on the same
name in the same directory. An entry replaced by a link between them is
moved as a link, inside the bound and without `FileLink`.

**A call that inspects an entry** (`isSymlink`, `readLink`,
`pathEntryExists`, `setFileMode`). On a path that ends in a name it is a
call on that entry: `fstatat`, `readlinkat` or `fchmodat` on the name in the
directory held, with no link followed. A C library that refuses a mode set
that way, on a system with no `O_PATH`, leaves the call `ENOTSUP`: a mode
set after a look would follow a link put there in between. On any other
spelling the system
would resolve the last name, so the call is one on what the path leads to,
which is the next kind.

**A call that asks what a file is, or changes that** (`fileMode`,
`statFile`, `fileExists`, `setModifiedTime`, `canonicalizePath`, and the
four above on a path that does not end in a name). The walk follows the last
name, so the place's name was read as no link. The file is taken there with
no link followed: by `openat` with `O_PATH | O_NOFOLLOW`, or as the
descriptor the walk holds when the place is a directory by itself, and the
call acts on the descriptor. Where the system has no such open, the call is
made by its `at` form with `AT_SYMLINK_NOFOLLOW` on the name. A link found
there was put there since the walk, and the call is refused as a content
open is. A path that names a directory, by its own spelling or by the last
link's, must lead to one, and is `ENOTDIR` otherwise.

`canonicalizePath` takes the file the same way and answers with the path the
system gives for that descriptor, which §5's check judges before it is
returned. Where the system gives a descriptor no path, the path is resolved
by name, must lead to the file that was taken, and is judged the same way.

**A stream** is opened at its place, as a content open is. Each read and
write keeps §5's check, and a refusal there names the path the stream was
opened by. One opened for writing by a path the walk placed, and that names
a directory by its spelling, is `EISDIR` where a name and then `/` end the
path, whatever is there, and gets the lookup's answer where the last name is
`.`, whatever `/` follows it. A link's target is a spelling too, and the
first the system comes to that names a directory is the one it answers for
(`stream_spelt`).

**A name that changes under a call.** The walk enters no name it has not
looked at. A name that was a directory at the look and is a link when it is
entered fails the call with `EAGAIN`. A last name that became a link before
the file was taken is a refusal. A name that changes once the directory or
the file is held changes nothing: the call is made on what is held. A file
moved out of the bound once it is held is read by a call that reads it,
since it was inside when it was opened. `canonicalizePath` and the open of
a stream judge the file by where it is, and refuse it; the refusal names the
path as the program wrote it, and not where the file went.
`test/runtime_c_abi_fixtures/held_entry.c` changes a name at each of those
moments for each primitive, and a case whose moment the runtime never reaches
fails.

**Where the answer is not the system's.**

- A write through a link with no target is a refusal wherever the spelling
  has it followed (stage 1), where the system says `ENOENT`, `ENOTDIR` or
  `EEXIST`; a read there has the system's `ENOENT` (#5562). That is
  a link whose target's last name is absent in a directory that is there. A
  target whose directory is missing fails the walk before any last name, and
  is the system's `ENOENT`.
- A link whose target the walk does not follow (an absolute path, or one
  that climbs out) is the walk's refusal for every call.
- A path that ends in `/` after a link the walk cannot follow is the walk's
  failure for every call: a link to itself, one into a missing directory,
  one through a file, one that leads deeper or longer than the walk goes.
  Linux answers some of these calls without following the link: one on an
  entry for the entry (`EEXIST`, `ENOTDIR`), and a file made there with
  `EISDIR`. The runtime makes its call on the entry and could say the same.
  The two ports make theirs by path, and a system that follows a link before
  a `/` can follow what the walk gave up on, so no engine makes the call.
- `rename` answers in the order given above, which is not the system's in
  three ways. The source is looked at before the move is asked for, so what
  the look says (`ENOENT` for an absent source, `ENOTDIR` for one that ends
  in `/` and leads to a file) comes before the system's answers for the
  destination: `ENOTDIR` of one such as `cfg/a.txt/.`, `ENOENT` of one in an
  absent directory, `EBUSY` of one that names a directory by itself,
  `ENAMETOOLONG` of one too long to read. A failure of the destination's
  walk comes before a source's answer that waited, where the system reads
  the source first. And the system says `EXDEV` of a move between two file
  systems, and `EROFS` on one that is read-only, before it looks at either
  name. Every engine says what the look at the source says before those two.
  The runtime also gives its own `ENOTDIR` for a `/` (steps 3 and 5) before
  them, where the two ports, which make the call by path, give the system's
  `EXDEV` or `EROFS`.
- The links of an authority's own spelling are not counted. The walk
  follows forty links beneath an element's directory, and an element spelt
  through a link (`lnk/*`) had that link followed when it was read. A path
  the system refuses with `ELOOP` for forty-one links in all, one of them
  the element's, is walked by the built binary and by `medaka run`. The two
  ports make the call by path and say `ELOOP`. Counting them would put a
  resolution by path back into the judging, for an answer no program
  depends on.

Every other answer is Linux's for the path. A path of 4096 bytes that the
authorities admit is `ENAMETOOLONG`, however short the place it names, as it
is to every system call; a refusal comes first, and so does a walk that
failed. What is written can be of any length, and is judged by the place it
names: one of 9000 bytes that names a place inside its bound is
`ENAMETOOLONG` and no refusal. An authority's element is not read so: one of
4096 bytes or more names no place and admits nothing, its own text included,
so a path that long written as a literal, which is its own grant, is
refused. So is one that keeps §5's check (`/proc`), which the system must
read. `canonicalizePath` walks the names itself
before the system is asked of the whole path, so there a name that is absent
or a file on the way is answered for first (`late_answers`). `spellings` holds the built binary, `medaka run`, the
tree evaluator and the wasm host to one table of seven kinds of entry by
seven spellings, for each call, and `system_answers` to the answers the
system gives without following a name. Another system gives other codes for
some cells, so `spellings` runs on Linux ("Stage 3", below, says what macOS
gives).

**The two ports** judge as the runtime does, twice for a name and then `/`,
and make the call by path, so the system answers them for the spelling.

The walk was written and measured first outside the runtime: 73 cases passed
in the form Linux takes and in the form a system with no `O_PATH` and no
`openat2` takes, and #3585's attack (a second process that swaps a directory
for a link out) reached the secret in none of 200,000 reads in either form,
where a plain open by name reached it about 95,000 times. In the tree the
attack is `test/vm/file_place_test.c`, linked with the runtime: 40,000 reads,
as many mode queries and as many removals under a bound while a second
process moves two names on their paths. With the
open made by name in place of the place, it fails within the first thirty
reads. The verdicts are the confinement fixtures of
`test/native_fixtures/run.sh`, on every engine.

Cost after stage 1, by the count that gave 39: a `readFile` under a pattern
bound makes 27 system calls, and one at a literal path 24. Two things are
done twice. A call's own grant is taken and walked though a bound in force
has the same elements, and a literal call's own bound takes its element's
canonical form on every call. Stage 3 measured what that costs and left it.

### Stage 3: macOS, and what the measurements left

**macOS.** The macOS job (`.github/actions/macos-smoke`: every night, and on
a pull request that touches the runtime, the fixtures, the VM's C tests,
`compiler/eval/file_place.mdk` or the wasm host) ran #3585's attack already,
since `bc_vm_test.mdk` links `test/vm/file_place_test.c`: names moved under
reads, under a call that asks what a file is and under removals. The tests
that put a link at a name part way through each other call (`held_object.c`,
`held_entry.c`) are built with the GNU linker's `--wrap` and read `/proc`,
and run on Linux. The
rest of the evaluator's port is in `compiler/eval/eval.mdk`, which a tenth
of all merges touch, so a change there waits for the night. The job now
runs the verdicts too: the confinement
fixtures on the built binary, `medaka run`, the tree evaluator and the wasm
host. Its first run (2026-12-27, at `54f56d633b`) gave Linux's output in 100
of the runner's 109 cases on every engine. In the nine others no refusal
became an admission: they print answers the system gives, or need a tree
macOS cannot hold, and they show this.

- *macOS reads no path of 1024 bytes.* `PATH_MAX` is 1024 there. The run
  measured a path of 4095 bytes, which every engine answers with
  `ENAMETOOLONG` there; 1023 against 1024 is the system's limit and was not
  measured. The two ports keep Linux's 4096 for the length they refuse
  themselves, and for `canonicalizePath` of a longer path they give the
  system's `ENAMETOOLONG` where the runtime, which walks the names first,
  gives `ENOENT` or `ENOTDIR` for one that is absent or a file.
- *APFS takes only UTF-8 names*, so the tree for the names the tree
  evaluator cannot compare (`lossy_names`, `lossy_link`) cannot be laid out,
  and those cases do not run there.
- *The runtime answers a path that ends in `/` as Linux does, on macOS too.*
  It makes the call on one name in a directory it holds and works out what
  the spelling asks, so `removeDir "cfg/ld/"` on a link to a directory is
  `ENOTDIR` on both systems. The two ports hand the system the path, and
  macOS follows a link before a `/`: there the same call removes the
  directory the link leads to, and `rename` from or to such a path
  succeeds. That directory is judged, since such a path is judged twice, so
  the call stays in its bound; but on macOS the ports and the runtime then
  differ in what was done. Where the call fails on both, the codes can differ: a write to
  `a.txt/` is `EISDIR` from the runtime and `ENOTDIR` from macOS.
- *macOS gives other codes for three calls*: removing a directory as a file
  is `EPERM` (`EISDIR` on Linux), moving a name `.` or `..` is `EINVAL`
  (`EBUSY`), and the mode of a link is set, where Linux says `ENOTSUP` and
  the wasm host says so on both.
- *The wasm host made a link with an empty target*, which macOS allows and
  Linux does not. No other engine makes one, and the walk follows none. The
  host now refuses it before the system is asked (`system_answers`).
- *A stream opened on `/dev/stdin` with a pipe on it is refused under a
  bound* on macOS, as a file that did not stay one file while it was opened.
  It was seen under `medaka run`, the first engine
  `diff_compiler_runtime_c_abi_test.mdk` asks, and that test stops at its
  first failure: a built binary runs the same C, and the tree evaluator was
  not seen. §5's check compares what it opened with what the name leads to,
  and there they are not one file. It fails closed. A program reads
  standard input by the calls that name no path.

`spellings` and `late_answers`, whose tables hold Linux's codes cell by cell,
stay on Linux. The cases above that run on both systems name their two
answers in `run.sh`. `process.run` and its kin are not supported on macOS,
which is no part of this rule.

**What §10 left.** Nothing to remove. The runtime was built for coverage and
run under the confinement fixtures, the C ABI test and the VM's C tests.
Every function of §10 is still called, for a path that keeps §5's check.
Two were run by no test: the hold of an entry and the hold of a file asked
about (`mdk_entry_hold`, `mdk_object_hold`), whose tests have driven the
place since stage 2. Two tests have them now. `proc_calls` makes the calls
through `/proc/self/cwd` on every engine, and its last line is refused by
the entry's hold and by nothing before it: a bound spelt through a link,
and a path that ends in `/` after that link, which leads into the bound
where the entry is outside it. The hold of a file refuses only a name that
moves, so `test/vm/file_place_test.c` writes each of its paths a second way,
through `/proc/self/cwd`, on Linux: names move under a read, a call that
asks what a file is and a removal, and with any one of the three holds
taken out of the runtime the test fails within its first calls.

**What the review found.** Under a bound spelt through `/proc`, a path that
ends in `/` after a name was judged twice by the runtime and once by the
two ports, which then handed the system a call the runtime refuses: 35 of
714 cells of exact elements, stems and patterns spelt through links, none
of which Linux carries out, and macOS has no `/proc`. The ports judge the
entry too now (`canonicalEntry` in `compiler/eval/eval.mdk`, `judgeEntry` in
the wasm host), and the built binary, `medaka run`, the tree evaluator and
the wasm host print the same on the 714 cells through `/proc` and on the
714 without. The runtime judges the entry where it can hold a directory
without reading it, which is on Linux. On macOS, where `/dev/fd` and the
three names beside it keep §5's check, it judges such a path once and makes
the call by the path, and the ports judge it twice, so there the ports
refuse the more: a link before the `/` that leads into the bound from
outside it. In one error that is no refusal the tree evaluator names the
other path: `rename` through `/proc` to a name in an absent directory is
`ENOENT` on every engine, and the evaluator's text names the source.

**The walk's cost.** 200,000 reads of one small file in a built binary take
about 11 µs each under a pattern bound (27 system calls) and 6 µs under a
literal one (14). A call with no bound around it, at a path built from a
prefix, whose own grant `cfg/*` is read on each call, takes about 14 µs
(32); at a literal path it makes 24. The kernel profile is not what costs:
the times are the same with it off. A program that reads ten thousand files
spends a tenth of a second in the check, so the two things done twice stay
as they are: a second way through the judge is not worth that.
