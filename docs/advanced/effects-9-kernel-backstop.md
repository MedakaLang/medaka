# Effects IX: The Kernel Backstop on Linux

[Chapter VIII](effects-8-threat-model.md) states what the effect check
guarantees, and that guarantee is about what a program asks its own runtime
for. This chapter describes something outside it. On Linux, `medaka run
--policy` and a built binary also give the kernel a profile, and the kernel
holds the process and every program it starts to that profile.

Read it as a second line, and not as part of the claim:

- It is the only thing that limits a started program, or foreign code behind
  `FFI`, at all. Medaka does not claim that the limit is complete. "What the
  kernel does not hold", further down, lists what it is known to miss.
- It is on Linux only. On macOS nothing holds a started program.
- It can change between releases. Where it refuses a program that keeps to its
  row, that is a fault in the profile, and worth reporting.

## What the kernel holds

The checks of chapter VIII are made by the runtime, inside the process, call
by call. A program the run starts is another process, and nothing in it makes
them. So on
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
- `MEDAKA_CONFINE_RULES=1` in its environment makes the binary say, on
  standard error, the file rules it gives the kernel before it starts: what
  each lets through and the path it is on. It is the way to see what a row
  came to on this machine. The rule on a temporary directory the run is given
  is not among them.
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

## When the profile refuses something

A program the run starts learns of a refusal as `Permission denied`, as from any
other missing right, and reports it in its own words: `env: 'x': Permission
denied`, or an exit code and nothing else. Medaka does not see that refusal. So
when a command works in a shell and fails under `medaka run --policy`, suspect
the profile first: run it once with `--no-confine`, or a built binary with
`MEDAKA_CONFINE=off`. If it works then, the policy lacks a file, a program or
`Net` that the command uses.

A start of the run's own that the profile refuses says so. `runCommand` gives
exit code 127 and this on standard error, on one line, and `process.run` and
`process.start` give it in their error:

```text
Permission denied: the kernel profile of `policy.toml` does not let
./bin/tool be started; see `medaka docs effects-9-kernel-backstop`
```

The usual causes are a script whose first line names an interpreter the policy
does not grant, and a program that was replaced after the run started. In a
built binary the message names the program's own row in place of a policy. For
a script it says "the interpreter of ./bin/tool" and not which, since a program
can start a file it may not read: look at the script's first line. Where the
profile lacks the loader of a compiled program, or the interpreter of a script
that is itself an interpreter, the message is the plain `Permission denied`. A
file the system itself would not start, such as one without the right to
execute, keeps the plain `Permission denied`.

## Where the profile is wider or narrower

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
  is refused to started programs, and to the run. A `FileRead` element that
  is a symbolic link leading to no file when the run starts is the place the
  link points at, by this rule and the next.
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

