# Host authority: where the effect system meets the operating system

**Status:** direction chosen by Val on 2026-12-23: name the limits and remark
on them at policy time now, then a Linux prototype of Rule 2, then Rule 1. The
decisions of §6 after the first are open. Epic #5690 (EPIC: checkable agents),
after milestone C1.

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
it. The whole grants, `FFI` and `FileLink` belong in what `manifest` and
`check-policy` print for a reviewer, which is not built.

## 4. What each measure closes

| | Today | The statement | Rule 1 | Rule 2 |
|---|---|---|---|---|
| Link or `..` out of a bound | closed | | | closed again by the kernel |
| #3585 (check-then-use race), files | open | | closed at every bound | closed at the manifest |
| #3585, the program that starts | open | | closed | closed at the manifest |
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
2. After the prototype (§8): what a child may read by default; whether confinement is on by
   default under `--policy`; what a run does on a kernel that lacks it;
   whether a built binary confines itself.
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
