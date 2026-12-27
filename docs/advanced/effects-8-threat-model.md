# Effects VIII: What the Check Guarantees

The earlier chapters describe how effect rows work. This one states what they
are worth to someone deciding whether to run a program: what is guaranteed, what
enforces it, what the guarantee rests on, and where it stops. Read it before you
rely on a manifest.

## The claim

There are four statements, and they are not equally strong.

1. **Labels.** A program performs no effect whose label is absent from the row
   of its `main`. The compiler proves this before the program runs, and it holds
   however the program is run. One row is outside it on Linux: a `FileWrite`
   that covers `/proc` (see "Files that are processes" below).
2. **File paths.** A `FileRead` or `FileWrite` parameter bounds which files the
   program touches. The compiler checks it on the strings the program writes,
   and the runtime checks each call again against the real path, with `..` and
   symbolic links resolved. A row that also writes `IO` has no such limit, because
   `IO` is shorthand for every host label, both file labels included, over every
   file. The exceptions are listed under
   [Known holes](#known-holes).
3. **Which programs start.** An `Exec` parameter is checked by the compiler, and
   again by the runtime against the real file that would run, with `PATH`
   searched and links resolved. What a started program does is limited on
   Linux, where the kernel holds it: to the policy under `medaka run --policy`,
   and to the row of `main` in a built binary (see
   [What the kernel holds](#what-the-kernel-holds)). Anywhere else it is not
   limited at all.
4. **Which hosts a program names.** A `Net` parameter is checked by the
   compiler, and again by the runtime before a name is looked up or a socket is
   opened. It bounds the name. Which address the name leads to is the system's
   answer, and it is not checked.

Everything below is the detail behind those four.

## What is checked before the program runs

Every function's row is inferred from its body, and a written signature is a
bound the body must fit. An effect cannot be hidden inside a function that
claims not to have it:

```
error: quiet.mdk:3:20: performs <Stderr> where only <> is allowed
  |
3 |   let _ = ePutStrLn "tallying"
  |                     ^
  help: `tally`'s signature declares no effects; write `<Stderr>` before its result type, or leave the signature off
```

This holds through callbacks, interfaces, and data that stores a function, which
chapters [II](effects-2-polymorphism.md), [V](effects-5-data.md) and
[VI](effects-6-indexed.md) cover. The row of `main` is therefore a true upper
bound on the whole program, and [`medaka manifest`](effects-3-labels.md#the-manifest)
prints it.

[`medaka run --policy`](engines-and-targets.md#running-under-a-policy) compares
that row with a policy file before the program starts. A program that needs more
than the policy grants does not run at all, so its first line has no chance to
do anything:

```
$ medaka run --policy policy.toml wide.mdk
error: wide.mdk:1:0: `main` performs <FileRead "/etc/hostname">, which the policy `policy.toml` does not grant; the policy grants FileRead "notes/*"
```

The file paths a policy grants also bound the run itself, as real paths. A
program whose row names `notes/link/*` fits a policy that grants `notes/*`, and
if `notes/link` is a link you made that leads out of `notes/`, its reads through
the link are refused with `ENOTCAPABLE` while it runs. The programs a policy
grants bound the run the same way: under `Exec "tools/*"`, a program reached
through a link in `tools/` that leads out of it does not start.

Some grants look like a bound and are not one. `medaka run --policy` prints a
warning, and runs the program all the same, when the policy's elements grant
writing a file that its `Exec` elements grant starting, when they grant
writing the policy file, the program's source, a module it imports or a
`medaka.toml` it is read under, when a `Net` element is a
host pattern, and when `FileRead` is narrowed beside an `Exec` granted whole.
"Allowed on purpose" and "What the kernel holds" below say why each matters. A
label granted whole, such as `FileWrite = true`, gets no warning of its own: it
claims no bound.

A built binary takes no policy. Check its source before you build it:
[`medaka check-policy`](effects-3-labels.md#checking-a-policy) compares a
program's row with the effects you allow, and `medaka build --target` compares
it with what a target profile grants. That comparison reads the row's text and
nothing on disk: see "A link you made inside a granted directory" below. On
Linux the binary gives the kernel the row of its own `main` when it starts, so
what it starts is held to the row you checked.

## What is checked while the program runs

The two file labels, `Exec` and `Net` have a run-time check. Each call of a file operation
carries the bound its call site was checked against, and the runtime refuses a
path that the bound does not admit once the path is resolved:

```medaka
import fs.{errCode}

summarize : String -> <FileRead "notes/*"> String
summarize name = match readFile ("notes/" ++ name)
  Ok text => "\{name}: \{intToString (stringLength text)} bytes"
  Err e => "\{name}: \{errCode e}"

main =
  println (summarize "today.md")
  println (summarize "../.ssh/id_ed25519")
```

```medaka-expect
today.md: ENOENT
../.ssh/id_ed25519: ENOTCAPABLE
```

Both strings begin with `notes/`, so both satisfy the compiler. The second one
leaves the directory, and the runtime answers `ENOTCAPABLE` without opening
anything. The first is `ENOENT` here only because the example runs in an empty
directory.

The rules, which [chapter IV](effects-4-authority.md#how-the-compiler-reads-a-path)
gives in full:

- The path and the bound are both resolved to real paths before they are
  compared, so a symbolic link inside `notes/` that points outside it is refused.
- A bound is resolved once, when its function is entered, and `main` is entered
  when the program starts. A program that replaces `notes` itself with a link
  does not move the bound: the bound still names the directory that was there.
- Making a symbolic link, or moving one, is a permission of its own,
  `FileLink`. A program whose manifest has no `FileLink` makes no link and
  moves none, so the only links it meets are ones the host made, or ones an
  earlier program made that you gave `FileLink`.
- A dangling link is refused, wherever it points, because it has no real path to
  compare. A name that simply does not exist inside the bound is `ENOENT`.
- The refusal is an `Err` whose text begins `ENOTCAPABLE`. `fileExists` returns a
  `Bool` and has no `Err` to give, so it panics with a message that names the
  path and the bound.
- A name that holds a NUL byte never reaches the operating system, which would
  read only the text before it. That holds for a file, a host, a program and an
  environment variable.

Starting a program is checked the same way. A name such as `git` is looked up in
`PATH` first, and the file found is the one that is compared and the one that
runs. `Exec "git"` names the file `PATH` gave for `git` when the bound was
entered, and `Exec "./git"` a file in the working directory. A bound such as
`Exec "/opt/tools/*"` refuses a link in `/opt/tools` that leads out of it.

A host is checked before it is looked up. Upper and lower case are the same, and
so is a host written with one final dot. Nothing else is rewritten, so under
`Net "127.0.0.1"` the host `localhost` is refused. Listening on the empty
address, which is every interface, needs `Net` with no parameter.

A pattern on a host is a prefix of its text, and a host name goes on to the
right into another domain: `Net "api.example.com*"` admits
`api.example.com.other.net`. A program that builds a host by adding to a
literal has such a row, and its manifest shows the `*`. Grant exact names. The
check also says nothing of the port, or of whether the program dials or
listens: `Net "localhost"` admits every port of that name, either way.

The same check runs in a built binary and under `medaka run`, with one
exception: `medaka run` opens no socket. A program that reaches a socket
built-in is refused before it starts, whatever its policy grants, so the host
check is a built binary's. The tree
evaluator, `medaka run --engine eval`, compares text where the others compare
bytes, and so it refuses every path that passes through a name that is not valid
UTF-8.

## What the kernel holds

The checks above are made by the runtime, inside the process, call by call. A
program the run starts is another process, and nothing in it makes them. So on
Linux `medaka run --policy` also gives the policy to the kernel, just before
the program's first step, and the kernel holds the process and every process it
starts from then on (Landlock, with a system-call filter). A kernel without
Landlock or seccomp filters, or with Landlock older than Linux 6.2, refuses
the run, and so does valgrind running it. `--no-confine` turns the kernel's
part off.

A binary made by `medaka build` does the same with no policy. The build puts
into the binary what `main` is checked to perform, and the binary gives that
to the kernel when it starts, before `main` runs. So the kernel holds a built
program, the programs it starts and the foreign code it calls to the row of
its `main`. A C library the program is linked with can run code when the
program is loaded, before any of that: `medaka manifest` shows each such
library as an `FFI` element and names the `medaka.toml` line that asked for
it, a dependency's included, and `check-policy` asks the policy for it. The rest of
this section reads the same for that row and a built program as for a policy
and a run, with these differences:

- A program whose `main` performs `FileRead`, `FileWrite`, `Exec` and
  `FileLink` whole and names `Net` at all, as a row that writes `IO` does,
  gives the kernel nothing. There is nothing the kernel could hold it to.
- A program a built binary starts is held to the row of that binary's `main`,
  and so to the files the row names. A `main` that runs `cat data.txt` and
  whose row has `Exec "cat"` and no `FileRead` gets `Permission denied` from
  `cat`: the row has to name `data.txt`, though the program itself never
  reads it. A row may name more than the body performs.
- On a kernel without Landlock, or with one older than Linux 6.2, or on a
  processor other than x86-64 and 64-bit Arm, the binary runs with the
  runtime's checks alone and says nothing. So does a binary that valgrind
  runs, since valgrind has no call that installs the system call filter, and a
  binary on a kernel or inside a sandbox that has none. Start it with
  `MEDAKA_CONFINE=require` in its environment and it refuses to run there.
- A row with an element that holds a line break, or one longer than a path,
  is that whole label to the kernel: the binary's profile is a line for each
  element. A run under a policy with such an element does not start.
- The kernel stacks sixteen profiles. A held program that starts a held
  program that starts another, seventeen deep, runs the seventeenth inside
  the sixteen around it and with no profile of its own. A run under a policy
  refuses to start there.
- `MEDAKA_CONFINE=off` runs the binary once without the kernel's part, and
  `medaka build --no-confine` makes a binary that never asks for it. Whoever
  starts the program chooses. The program cannot, because the profile is in
  place before its first step.
- A C function the program calls is held with it. Foreign code that opens a
  file `main`'s row does not name is refused by the kernel, so write the files
  it needs into that row, which may name more than the body performs.
- The binary gets the temporary directory described below only when it can
  start a program or call foreign code and its `FileWrite` is not whole. Where
  the directory cannot be made, as in a container whose `TMPDIR` cannot be
  written, the binary runs without one.

A program the run starts, and whatever that program starts:

- reads, writes and executes only files the profile below admits;
- makes a symbolic link only when the policy grants `FileLink`;
- opens no network socket unless the policy grants `Net`;
- gains no privilege from a set-user-id program such as `sudo`;
- reads neither the memory nor the environment of a process outside the run;
- uses no System V shared memory, semaphore or message queue, no POSIX
  message queue and no kernel key ring, which every process of the same user
  shares and no label names; each call answers as on a kernel built without
  it;
- makes no `inotify` or `fanotify` watch, and adds none to a watch it was
  handed, unless the policy grants `FileRead` whole: a watch reports the names
  used in a directory the run cannot list. `tail -f` falls back to reading
  again, and a file watcher does not start;
- sets the priority of no process group and of no user's processes at once;
- traces no process and reads or writes the memory of none, the run's own
  included, so a debugger or `strace` does not work under a policy;
- reads and sets the resource limits of no process but itself;
- puts no input in front of the terminal's next reader;
- on a kernel from 6.12 on, signals no process outside the run and connects to
  none of their abstract Unix sockets.

The run itself is under the same profile, beneath the runtime's own checks. A
call the runtime would wrongly let through is still refused by the kernel when
it leaves the profile.

The kernel grants a file or a whole directory, so for a started program the
profile is wider than the policy in these ways. The run's own calls stay held
to the elements, by the runtime.

- A pattern `d/s*` is the directory `d`. For a `FileWrite` pattern, when `d`
  is not there yet, it is the directory that will hold `d`, so that the run
  can make it. Patterns in `/` are in the narrower list below.
- A `FileRead` or `Exec` pattern whose directory is not there when the run
  starts has no rule. A rule on the directory above would let a started
  program read all of that directory, so none is made, and the run says so on
  standard error as it starts, naming the directory. If the directory is made
  later, by the run or by anything else, the kernel refuses what the pattern
  admits in it (`EACCES`), to the run and to what it starts. Make the
  directory before the program starts. The exception is a directory that a
  `FileWrite` element admits making: its rule is on the nearest directory
  above that the run cannot replace, as for the exact element below.
- An exact `FileWrite` element is the directory that holds the file, because
  making or replacing one name takes the right to write its directory. A
  policy that grants `Exec` and writes `notes.txt` beside its own source lets
  a started program rewrite that source; `run --policy` warns about an exact
  write element beside `Exec`. Give what the run writes a directory of its own.
- An exact `FileWrite` element that names a symbolic link is the file the
  link leads to, as above, and also one right on the directory that holds the
  link: removing a file there. With `FileLink` in the row it is also making a
  symbolic link there. They let the run remove the link or put another link
  in its place, and they let a started program do the same to every file
  under that directory. A file the run then writes under the link's name is
  refused to it: the element was fixed, when the bound was entered, at the
  file the link led to.
- An exact `FileRead` or `Exec` element is the file that is there when the
  run starts. A file made later under that name, or put in that file's place,
  is refused to started programs, and to the run.
- The exception is a `FileRead` element, or an `Exec` element that is a
  path, that a `FileWrite` element also admits, by the same name or by a
  pattern. The run may make that file or put another in its place, so the
  element is the directory that holds the file, and everything under it: a
  started program reads any file there, and for `Exec` reads and starts any
  file there. Where the run may also make or remove that directory, the
  element is the nearest directory above it that the run cannot replace. The directory
  `/` is never taken this way, and a `FileWrite` pattern on `/` counts as
  `FileWrite` whole does below.
- An `Exec` element that is a name is the program `PATH` finds when the run
  starts. A run that writes a new file over that program is refused the
  start of it.
- A file is renamed from one directory into another only when the second
  grants no more than the first. A run that writes `tmp/x` and renames it to
  `dst/x`, with `FileRead` on `dst` and not on `tmp`, gets `EXDEV` from the
  kernel, the error for a rename across file systems. Write the file in the
  directory it ends in, or grant both directories the same labels.
- A directory a `FileWrite` pattern names, as `build` in `"build/*"`, is held
  as the directory that is there. A run that removes it and makes it again
  is refused by the kernel, at the removal or at what it then writes there.
  Empty the directory and keep it, or grant the directory above it.
- A `FileWrite` granted whole is no such element. A program that writes
  anywhere and reads `out/report.txt` by an exact element is refused that
  read by the kernel once it has made or replaced the file. Read it by a
  pattern, `FileRead "out/*"`, which is the directory, and have `out` there
  before the run starts.
- An exact `FileRead` element that names a directory lets a started program
  list it, and no more.
- A `FileWrite` grant lets a started program list the directories it covers,
  though not read the files in them. Flushing a directory to disk opens it,
  which the kernel counts as reading it, and a program that writes a file and
  renames it into place flushes the directory afterwards.
- `Exec` granted whole lets a started program read any file: the kernel has no
  right to execute a file apart from the right to read it. List the programs
  to keep their reads inside `FileRead`.
- `Net` is all or nothing for a started program. The hosts a row or a policy
  names bound the program's own calls only, and `medaka run` makes none: it
  opens no socket.
- Every run may read the system's directories (`/usr`, `/bin`, `/sbin`,
  `/lib*`, `/etc`, `/proc`, `/sys`, and the directory `/etc/resolv.conf` links
  to) and use `/dev/null`, `/dev/zero`, `/dev/full`, `/dev/random`,
  `/dev/urandom` and `/dev/tty`. A run granted `Exec` may execute what is in
  the first four.
- Every run has a temporary directory of its own, made new for it under
  `TMPDIR` (or `/tmp`) and open to its user alone. `TMPDIR` names it from the
  program's first step, so a compiler, `mktemp` or a large `sort` the run
  starts has a place to work. A started program may read and write there, and
  makes a symbolic link there only with `FileLink`. Nothing bounds how much it
  writes, and `/tmp` is memory on many systems. The directory adds no right to
  execute, so a program granted `Exec` by name cannot start a file it put
  there. A policy whose `Exec` covers the directory, as `Exec = true` does,
  lets it, and the system's program loader will run any file a started
  program can read: neither gives the file more than the profile admits. The
  run's own calls are judged against the policy as before, so the program
  itself writes there only what `FileWrite` admits. A run that cannot be given
  the directory does not start.
- The directory is removed shortly after the run ends, however it ends, with
  what is left in it. It stays behind when removing it takes more than 30
  seconds, when a program the run left running keeps writing there or has
  moved it, when the process that removes it is stopped first, and when the
  run is the first process of a container, which ends every other process
  with it.

It is narrower than the policy in these:

- No `FileWrite` grant, whole or by element, lets a write into `/proc` or
  `/sys`. The one exception is a program whose write rule is all of `/` and
  that cannot list `/`, as one started inside another profile cannot: it
  cannot name the directories of `/` to leave those two out, so its rule is
  `/` and what it may write there is what the profile around it admits.
- An exact `FileWrite` element that names a directory already there gives the
  kernel no rule: the directory that holds it is not the element's to write.
  The kernel refuses the run removing that directory, renaming it, making it
  again or flushing it. A run that starts with the directory absent makes it,
  by the rule for the directory that holds it. An element that names a link
  to a directory has the rights of a link, above. Grant a pattern on the
  directory, or the one above.
- No grant makes a new entry directly in `/`, `FileWrite` whole included: its
  rule is every entry `/` has when the run starts, apart from `/proc` and
  `/sys`. A program that runs in `/`, as in a container, writes into a
  directory. Two programs are outside this: the one above that cannot list
  `/`, and one whose row grants every label whole, which is under no profile.
- An exact `FileWrite` element that names an entry of `/` or of `/dev` is the
  file or device that is there when the run starts. The directory that holds
  it is every file, or every device of the machine, which no element stands
  for. The run and what it starts write the file; the kernel refuses removing
  it or making it, so an element that names nothing there, or a symbolic link
  there such as `/dev/stdout`, has no rule of its own. A link is still the
  file it leads to, by the rule for that file: `/dev/stdout` sent to
  `/data/log` is the directory `/data`. A device anywhere is the device
  alone. A `FileRead` element on such an entry stays the entry, whatever the
  run may write.
- A pattern in `/`, such as `/out*`, is the entries of `/` it admits that are
  there when the run starts and are no symbolic link. A pattern on a
  directory of `/` or of `/dev` that is not there, such as `/out/*` before
  `/out` is made, has no rule, and the run cannot make that directory. Make
  it before the run. The one exception is the program above that cannot list
  `/`: its rule for a pattern in `/` is `/` too.

What the kernel does not hold:

- **Anything but `medaka run --policy` and a built binary, on Linux.**
  `medaka run` without a policy, `medaka test`, a binary built with
  `--no-confine` or started with `MEDAKA_CONFINE=off`, a built binary on a
  kernel older than Linux 6.2 or without seccomp filters, on a processor other
  than x86-64 and 64-bit Arm, or run by valgrind, and everything on macOS or
  another system have the runtime's checks alone.
- **What a library does while a built binary loads.** A C library linked into
  a binary can run code of its own when the binary is loaded, before `main`
  and before the profile is in place. The kernel holds the foreign code the
  program calls, and not that.
- **A run as root.** Root can load code into the kernel and change what any
  process may do. The profile assumes an ordinary user.
- **What a file is, as against what it holds.** A started program can change
  the mode, times, owner and extended attributes of a file it can name, and
  see that the file exists, whether or not the profile lets it read or write
  the file. Landlock judges none of these.
- **A program that was never a file.** A started program that is granted
  `Exec` for an interpreter can run code it keeps in memory. The profile
  judges files, and it still holds what that code reaches.
- **A Unix socket named by a path.** A started program can connect to one
  outside the grants, such as a container runtime's control socket, and what
  answers there acts with its own authority. Kernels with Landlock 9 can refuse
  this; the profile does not yet ask them to.
- **Device calls before Linux 6.10.** On an older kernel a started program can
  make a device-control call on a device file it can open.
- **A program for another machine.** A 32-bit program on a 64-bit kernel does
  not run under a policy: the system-call filter reads one calling convention
  and refuses the others. `io_uring` is refused as well.
- **The other ways two processes of one user meet.** The filter names the
  calls above. A started program can still lower the priority of one process
  of the same user by its number, or move it to another processor, which
  slows that process and does not stop it. It sees that System V objects and
  keys exist (`/proc/sysvipc`, `/proc/keys`) though it reaches none, a futex
  in memory both map, a file lock on a file both may open, and the load a
  process puts on the machine. Where the kernel log is open to every user
  (`kernel.dmesg_restrict = 0`), it reads that too.

The threads the runtime makes before the program starts, which are the
collector's and the one that waits for the program, are in the process and
outside Landlock, because Landlock holds a thread and what that thread makes.
They run none of the program's code. The system-call filter covers every
thread, and it is what keeps a started program from writing this process's
memory to steer one of them; `/proc`, the other way to that memory, is never
writable under a profile. A built binary takes its profile before it makes
any thread of its own, so there only the collector's threads are outside.

The process that removes the temporary directory is outside the profile as
well: once held, the run cannot remove a directory it was given. It is started
before the program is loaded, shares no memory with the run, and takes nothing
from it but the directory's contents, which it removes by descriptor without
following a link. The profile's rule for the directory is given by descriptor
too, the one opened when the directory was made, so a link put under its name
while the program loads gains nothing. A program the run left running loses
its temporary files when the run ends.

## What the manifest says of itself

A manifest is read by someone who decides whether to grant it, and some of its
lines grant more than they appear to. `medaka manifest` prints a note for each
such line on standard error, so the manifest on standard output is still the
whole of what a policy file needs. `medaka run --policy` prints the notes
about elements as warnings, on every run. A note refuses nothing.

| The manifest has | The note says |
|---|---|
| `Exec`, in any form | a started program is not checked. The kernel holds it to this manifest's files and network in a built binary or under `run --policy`, on Linux, and nothing holds it anywhere else. |
| `FFI` | foreign code is not checked and can do what the process can, held the same way and in the same places. |
| `FileWrite` with no element | it admits the program's own source, the next run's policy, every program `Exec` admits, and on Linux the files under `/proc` that are a running process. |
| `FileLink` | a link the program makes may name any file. Its own calls are judged by where a link leads; a program held to no manifest follows it. |
| an `Exec` element and a `FileWrite` element that share a file | the program can write the file it may start. |
| a `FileWrite` element that admits the source file | a run can change the program the next run starts. |
| `FileRead` by element beside `Exec` with no element | a started program can read any file. |
| an exact `FileWrite` element beside `Exec` | a started program can write every file in that directory. |
| an exact `FileRead` element that a `FileWrite` element admits, beside `Exec` | a started program can read every file in that directory. |
| a `Net` pattern whose `*` ends the host, with no port, path or query after the host | the pattern also admits a host in another domain. |
| a `*` before the end of a `FileRead`, `FileWrite`, `Exec` or `Net` element, or any `*` in an `Env` element | that `*` is an ordinary character: only a final `*` makes a pattern, and `Env` takes exact names. |

The notes read the manifest and the path of the source file, and nothing else
of the host. `run --policy` and `test --policy` know the machine they run on,
and also warn when a write element admits the compiler, the standard library,
the runtime's sources or the cache directory there. None of them sees that a
write grant covers a directory of `PATH`, or a file some other program reads
and trusts.

## What the guarantee rests on

The claim is only as good as these, and none of them is checked by the type
system:

- **The compiler's checker.** A bug in it is a hole in the claim.
- **The rows written on the primitives.** Every effect starts at an `extern` in
  the standard library whose row is written by hand, and the checker believes
  it. Each of them has been read against its implementation, and the verdicts are
  kept in
  [`test/EXTERN-ROW-LEDGER.txt`](https://github.com/MedakaLang/medaka/blob/main/test/EXTERN-ROW-LEDGER.txt).
  A new primitive, or a changed row, fails a test until someone rules on it.
- **The runtime.** The C runtime and the bytecode VM perform the operations and
  make the file check.
- **The policy reader**, for `medaka run --policy`.
- **The operating system, and the environment the program is started in.** A few
  things are read from the environment without a label: the random generator's
  seed from `MEDAKA_SEED`, the directory `makeTempDir` uses from `TMPDIR`, the
  directories a program name is looked up in from `PATH`, and
  the diagnostic variables the runtime itself reads. Whoever starts a program
  controls these.

- **Medaka's own files.** The compiler binary, the standard library's source
  and the cache directory (`~/.cache/medaka`, or `MEDAKA_CACHE_DIR`) decide what
  a later run does, of any program and under any policy: a kept program in the
  cache is run as it is found, and a build links the runtime kept there. They
  decide what a later `medaka check` says too: it takes what the directory
  holds of a module it has checked before as that module's types and rows. A
  program that is granted `FileWrite` over any of them can change that, as a
  program that may write a shell script can. Its manifest shows the grant,
  and `run --policy` warns when a write element admits one of them. A grant
  over a home directory does.
- **The policy file and the program's source.** A run reads both once, when it
  starts, so a program cannot change what it is held to. One that is granted
  `FileWrite` over either changes what the next run is granted, or what it
  does. Keep both outside every write grant. The source is every module the
  program imports and the `medaka.toml` of its project and of each
  dependency: a manifest that gains `allow-internal = true` lifts a check
  from every later run in the project. `run --policy` warns when a write
  element admits any of them.

- **A repository's own git configuration.** `medaka check --changed`,
  `medaka test <dir>`, `medaka build --stamp-build` and the MCP server's
  check ask `git` about the directory. Git runs programs that the
  directory's `.git/config` names. A clone does not carry that file; a
  directory unpacked from an archive does. These calls turn off the
  file-system monitor and hooks. A filter that `.gitattributes` assigns and
  `.git/config` defines still runs when git compares a changed file, here as
  for any `git status` in that directory.

The rest of the standard library is ordinary Medaka, checked like your own code.

## What is allowed on purpose

- **`FFI`.** A foreign call needs the `FFI` label, which `IO` does not stand for, so
  a policy has to grant it by name. Past that point nothing is known: C code can
  do anything the process can. In a built binary on Linux the process is held
  by the kernel to the row of `main`, and the C code with it. See
  [Calling C](foreign-functions.md#the-label-and-what-it-does-not-promise).
- **`Exec`.** The label says which program is started. It says nothing about
  what that program does. Outside [what the kernel holds](#what-the-kernel-holds),
  a started program is not confined at all. It
  inherits the working directory, the environment and the standard input of a
  caller that uses `runCommand`, which reads the child's output back through two
  temporary files under `/tmp`, or two unnamed files where it can make none,
  and needs no file label to do it. Under the kernel's profile it inherits no
  other open file: a descriptor the caller was itself started with is closed
  in the child, so a path such as `/dev/fd/7` in its arguments names nothing
  there. The caller keeps the descriptor, and `/proc` stays readable under
  every profile: a pipe or another object with no file name that the caller
  holds open is still within the child's reach through the caller's entry
  there, where a named file is judged by its name and refused. Where no
  profile holds the caller the child inherits them all, as it opens any file
  by name there. A child started by the `process` module with
  `Inherit`, which `spawnOptions` starts from, shares the caller's standard
  streams, so a program with `Exec` and no `Stdout` can still put text on
  standard output through the program it starts. The working directory given
  to such a child is entered with no file label, and the error says whether
  that path exists and whether it is a directory. Granting
  `Exec "git"` grants whatever `git` can do, with any arguments: many tools
  have an option that runs another program. The caller also chooses the child's
  environment, and a tool may read a variable that does the same
  (`PYTHONPATH`, `GIT_SSH_COMMAND`). The variables by which the loader and the
  C library load code into a program (`LD_*`, `DYLD_*`, `GCONV_PATH`) are
  refused, unless the caller was itself started with the same value, so
  `Exec "/usr/bin/true"` runs only `true`. That exception tells a program with
  `Exec` and no `Env` whether one of those variables has the value it tried. Those three are a list and not a
  rule: a library can read a variable of its own that names code to load, and
  a program that uses such a library is one the caller can hand code to.
- **A program the run may write.** A write grant and an `Exec` grant that share
  a file let the program choose what runs: it writes a program there and
  starts it. So does a write grant over a directory of `PATH`, and a bare
  `FileWrite` wherever the user may write the program file itself, which is
  everywhere for root. Keep what a program may start outside what it may
  write.
- **Internal primitives.** `--allow-internal`, or `allow-internal = true` in a
  project's own `medaka.toml`, lets a program name the primitives the standard
  library is built from. Some skip bounds checks, and no row describes what one
  does. A program that needs either is outside the claim. A program cannot
  grant this to itself where its rows are relied on: `medaka run --policy`,
  `medaka manifest` and `medaka check-policy` do not read the key, and refuse
  the program. Under a policy only `--allow-internal` on the host's own command
  line lifts the refusal.
- **Running with no policy.** `medaka run` with no `--policy` performs whatever
  `main`'s row says, except that it starts no subprocess and opens no socket. The row is still
  accurate; nobody has compared it with anything.
- **`medaka test`.** A `test` block, a doctest and a property are built into a
  real binary and run with no policy, so a test performs whatever its row
  says, a started program included. The `medaka_test` tool of `medaka mcp` runs
  them the same way. `medaka test --engines vm --policy <file>` holds a run to
  a policy. The verb writes its report, marks each test and draws the cases
  of a property itself, so under a policy a test may still perform each of
  `Stdout`, `Stderr` and `Rand` that the file does not grant. One the file does
  grant is held to that grant.
- **An opened existential, and an instance head's index.** Neither has a caller
  to supply an authority, so at run time each grants its whole domain. The
  declaration that reaches one is still held to its declared row by the
  compiler. [Chapter V](effects-5-data.md) introduces existentials.
- **The wasm host's file check.** It makes the comparison native makes, with
  Linux's path-length limit on every platform. In a browser the file system
  is the host's own and has no symbolic links. Under node it is the real one:
  the host checks a path and then makes the call by that path, so a bound
  has the gap there that it has on macOS ("Known holes").
- **A panic.** A program that panics writes one message to standard error and
  exits, with or without the `Stderr` label.
- **What has no label at all.** Writing to a `Ref`, ending the process with
  `exit`, reading the command line, and reading the constants a build stamps
  into its binary carry no label. None of them reaches outside the process
  except by ending it.
- **Asking about a terminal.** The primitives that say whether a descriptor is a
  terminal, and of what size, carry no label. Only the standard library can call
  them, and `term` performs the label of the stream it asks about.
- **Temporary files the runtime makes for itself.** Copying a file stages its
  bytes in an unnamed temporary file, and `makeTempDir` puts its directory
  where `TMPDIR` says. Neither path is one the program chooses, but the path
  `makeTempDir` returns shows the value of `TMPDIR` to a program that has no
  `Env` label.
- **What a file says about the host.** A program that writes a file and then asks
  for its modification time learns what time it is, without the `Clock` label.
  The permissions of a file it creates show the process's umask, and the name
  `makeTempDir` picks is random, without the `Rand` label. On Linux the files
  under `/proc` describe running processes: `/proc/self/environ` holds the
  program's whole environment, so reading it takes `FileRead` and not `Env`. A
  bound that names a directory of your own leaves `/proc` out; a bare `FileRead`
  covers it.
- **Where the program was started.** `canonicalizePath` answers with a file's
  full path, so a program that may read any relative name learns the directory
  it was started in, without the `Env` label that `currentDir` takes.
- **File names that lead to a standard stream.** Writing to `/dev/stdout` or
  `/dev/stderr` is a file write, so it takes `FileWrite` and not `Stdout` or
  `Stderr`, and reading `/dev/stdin` takes `FileRead` and not `Stdin`. A bound
  such as `FileWrite "out/*"` leaves these names out; a bare `FileWrite` covers
  them, and the terminal's own name, `/dev/tty`, with them.
- **Files that are processes.** On Linux the files under `/proc` include the
  memory of the user's running processes, the program's own among them. A
  program whose row has `FileWrite` over the whole domain, or over `/proc`,
  can write there, and a process whose memory is written does what the writer
  chooses. Such a program is held to none of its other labels. A bound that
  names a directory of your own leaves `/proc` out, and so does a bare
  `FileWrite` in a run the kernel holds. Elsewhere, give a bare `FileWrite`
  only to a program you would give every label.
- **Permission bits.** `setFileMode` and `writeFileMode` set any of a file's
  twelve permission bits, the set-user-id bit among them. A program file with
  that bit runs as the user who owns it, for whoever starts it later, so a
  write grant given to a program that runs as root can leave root's authority
  behind in a file.
- **What a terminal does with output.** A terminal acts on some of the bytes
  it is sent: an escape sequence can set the window's title and, on many
  terminals, the clipboard. A program with `Stdout` or `Stderr` alone can send
  them. Read the output of a program you do not trust through a pipe or a
  file.
- **A function that is called again.** A bound is resolved when its function
  is entered, unless the same bound is already in force around the call. A
  function that put a link under its own bound on one call is bounded on the
  next call by what the link then names. It never
  reaches past the bounds around it, so the program's manifest still holds.
  Putting a link there takes `FileLink`. Without it one route is left: a
  relative link the host made changes meaning when the program renames the
  directory that holds it.
- **A function stored before its bound was known.** A function's body always
  runs inside the bound of the function's own row, and a call runs inside the
  bound of the row it is made at. A helper whose row is still open
  (`<FileRead "notes/link/*" | e>`) can put a function in a value whose type a
  caller later narrows to `<FileRead "notes/*">`. That later type decides which
  calls the compiler allows. It does not bind the stored function again, so if
  `notes/link` leads out of `notes/`, a call made where the row is still open
  reads what the link names. `main`'s bound holds over all of it, so the
  program's manifest does too.
- **Moving files inside a directory the program may write.** `rename` needs
  `FileWrite` on both names and nothing more. A program that may write `logs/*`
  and read `logs/mine/*` can move any file of `logs/` under `logs/mine/` and
  read it. Read a write bound as readable wherever a read bound lies inside it.
- **A link you made inside a granted directory, for a built binary.**
  `check-policy` compares text, so a row that names `notes/link/*` is accepted
  against `notes/*`. A binary built from that program is bounded by its own
  row, and its row's bound is where `notes/link` leads. `medaka run --policy`
  refuses the same reads, because there the policy's paths bound the run.
  Before you build, read the manifest for paths that go through a link.
- **A link an earlier run left behind.** A write bound over a directory also
  covers the directory's own entry, so a program with `FileLink` and
  `FileWrite "work/*"` can make `work` itself a link, or any name a later row
  spells out. Within that run nothing moves: its bounds were fixed first. The
  next run whose row or policy names `work/*` is bounded by where the link
  then leads. Give `FileLink` together with a write bound only to a program
  you would trust with what later runs reach through the same names, or check
  those names before each run.
- **A link the host re-points while the program runs.** A bound that was
  already entered keeps naming the old target, so a path through the new one
  is refused until the function is entered again.
- **A second name the host gave a file.** A bound is a set of real paths. A
  file the host hard-linked into a bound, or a directory it mounted there, has
  a real path inside the bound and is admitted by it. No Medaka operation
  makes either; a child process can, and running one takes `Exec`.
- **A timed wait on a descriptor.** `ioPoll` and `ioWatch` carry `Clock` alone, and
  their answer tells a program whether standard input has data waiting, without the
  `Stdin` label. They read nothing.

## What is not covered

- **Resources.** A program with an empty row can still loop forever or use all
  the memory it is given.
- **Timing and other side channels.** A program with `Clock` can time things.
- **Information flow.** If a program may read a file and may write to a host, the
  row does not say whether the file's contents reach the host.
- **A `Net` bound holds of names, not of addresses.** Whoever answers for a
  name chooses the address: a name server, `/etc/hosts`, or a search domain in
  the resolver's configuration. A host you granted can lead to a machine inside
  your own network. Where that matters, limit addresses with the operating
  system, or grant an address in place of a name.
- **Bugs in the host**: the operating system, the C library, the browser.

## Known holes

These are open, and each is the thing to search the tracker for.

- **On macOS a directory entry is checked by its path, then changed by its
  path.** On Linux a call judges what it holds. The calls that read or write a
  file's contents, or list a directory, judge the file they opened. The calls
  that act on an entry (removing, renaming, making a directory, a link or a
  private temporary file, changing a mode, reading a link) open the directory
  the entry is in, judge the entry there, and make their call in that
  directory. The calls that ask what a file is (its size, mode and time,
  whether it exists, its canonical path) or set its time do the same with the
  file. The system says where an open file or directory is, so a name that
  came to lead elsewhere after it was checked is refused with nothing read,
  written, made or removed. What is left on Linux:
  - A write whose name is swapped can still leave a new, empty file there.
  - A directory or file that someone else moves once it is held takes the
    call with it: the call lands on what was judged, wherever that now is.
  - When the system gives no path for what is open (no `/proc`, or a path too
    long for it to report), the name is read again and compared with what is
    held, which a name swapped twice can pass.
  - `rename` looks at whether its source is a link and then moves it, so a
    link put there in between is moved without `FileLink`, inside the bound.
  - A grant with no bound around the call names what its elements lead to
    when the call is made. A bound keeps naming what they led to when it was
    entered, which is what holds when a directory on the grant's own path is
    swapped.
  - A program is judged by its real file and then started by that file's
    path, which the system walks again. An `Exec` grant names a path, so
    whoever can change a name on that path can already put a program of
    their own there; a swap between the check and the start adds only a
    file they could not have copied there. Under `run --policy` and in a
    built binary the kernel holds a start to the manifest either way.

  On macOS the entry calls hold nothing, and a link swapped in between the
  check and the call can take one outside the bound; the calls that open a
  file compare it with the name read again. Where a file system ignores
  case, an open file is judged under the spelling the file system stores, so
  a grant has to use that spelling.

  The tree evaluator, `medaka run --engine eval`, checks a name and then
  makes the call by that name on every system, so a bound inside the program
  has the macOS gap there. Under `run --policy` on Linux the kernel holds it
  to the manifest as it holds the other engine.
  [#3585](https://github.com/MedakaLang/medaka/issues/3585)
- **A program is checked, then started.** Something else that replaces the file
  between the check and the start changes what runs. It is the same gap as for
  files. [#3585](https://github.com/MedakaLang/medaka/issues/3585)
- **A path that climbs out with `..` shows whether a directory exists.** A path
  is judged by where the file system says it leads, so the system walks it
  before the check. A program bounded to `granted/*` opens nothing outside it.
  But a path it puts together at run time that climbs out through a directory
  and back in is admitted when that directory exists and refused when it does
  not, and one that stays out is refused in different words for the two cases.
  The program learns that the directory exists, and nothing of what it holds.
  [#3644](https://github.com/MedakaLang/medaka/issues/3644)

One more is a place where the compiler accepts a call that the runtime then
refuses. It lets a program do no more than its row says:

- A `..` in a suffix chosen at run time is not seen by the compiler, and the
  runtime refuses it, as in the example above.
  [#3644](https://github.com/MedakaLang/medaka/issues/3644)

## How this differs from a sandbox

A sandbox, a container, or a permission flag on a runtime (Deno's
`--allow-read` and `--allow-net`, for one) confines a process while it runs. It answers "what may this process do", for the whole process, and
it finds out what the code wanted when the code asks.

An effect row is known before the program runs, and it is known for every
function and every dependency, not only for the process. You can read what a
library will ask for before you call it, refuse a script before its first line
executes, and see in a diff that a change added `Net` to a function that never
had it.

The two compose, and for anything you do not trust they should. A row tells you
what to put in the sandbox's allow-list; the sandbox holds the line for
everything on this page that the row does not cover. On Linux, `medaka run
--policy` composes them itself: the policy is the allow-list it gives the
kernel. A built binary does too, with the row of its `main`.

## Reporting a hole

A program that checks, and whose run performs an effect its manifest does not
list, is a hole. So is a file operation that reaches outside its bound in a way
not listed above. Report either one privately, as
[`SECURITY.md`](https://github.com/MedakaLang/medaka/blob/main/SECURITY.md)
describes, with the program and the command that shows it.
