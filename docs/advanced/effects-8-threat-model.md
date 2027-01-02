# Effects VIII: What the Check Guarantees

The earlier chapters describe how effect rows work. This one states what they
are worth to someone deciding whether to run a program: what is guaranteed, what
enforces it, what the guarantee rests on, and where it stops. Read it before you
rely on a manifest.

## The claim

The claim is about what a program asks its own runtime for: the effects it
performs itself, and the files, programs and hosts its own calls name. It is
not about what a program it starts goes on to do, or what foreign code does
once it is called. A manifest names both (`Exec`, `FFI`) so that you can
refuse them, and past that the language knows nothing of them.

Within that there are four statements, and they are not equally strong.

1. **Labels.** A program performs no effect whose label is absent from the row
   of its `main`. The compiler proves this before the program runs, and it holds
   however the program is run. One row is outside it on Linux: a `FileWrite`
   that covers `/proc` (see "Files that are processes" below).
2. **File paths.** A `FileRead` or `FileWrite` parameter bounds which files the
   program touches. The compiler checks it on the strings the program writes,
   and the runtime checks each call again against the file system: it walks
   the path beneath the directory the bound names, and refuses one that leaves
   it by a `..` or a symbolic link. A row that also writes `IO` has no such limit, because
   `IO` is shorthand for every host label, both file labels included, over every
   file. The run-time check is firmest in a built binary and under
   `medaka run`, on Linux and macOS, where a call acts on a name in a
   directory it holds; under the tree evaluator, a name is checked and
   then used. The exceptions are listed under
   [Known holes](#known-holes).
3. **Which programs start.** An `Exec` parameter is checked by the compiler, and
   again by the runtime against the real file that would run, with `PATH`
   searched and links resolved. What the started program then does is outside
   the claim. On Linux the kernel limits it as a second line
   ([chapter IX](effects-9-kernel-backstop.md)); anywhere else nothing does.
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
error: quiet.mdk:3:20: performs <Stderr> where only <> is allowed [T-EFFECT-LEAK]
  |
3 |   let _ = ePutStrLn "tallying"
  |                     ^
  help: `tally`'s signature declares no effects; write `<Stderr>` before its result type, or leave the signature off; `Stderr` comes from `ePutStrLn`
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
error: wide.mdk:1:0: `main` performs <FileRead "/etc/hostname">, which the policy `policy.toml` does not grant; the policy grants FileRead "notes/*" [T-RUN-POLICY]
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
"Allowed on purpose" below and [chapter IX](effects-9-kernel-backstop.md) say why each matters. A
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
path that the bound does not admit once the path is walked:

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

- A path is read first as the compiler reads it, each `..` removing the name
  before it. One that climbs out of the bound by that reading is refused with
  nothing looked up, and so is one that leaves and comes back
  (`notes/../notes/today.md`).
- The rest is walked beneath the bound's directory, one name at a time. A
  symbolic link on the way is followed only when its target is a relative path
  that stays beneath that directory. So a link inside `notes/` that points
  outside it is refused, even when it points into another directory the
  program was granted, and a link whose target is an absolute path is refused
  wherever it leads.
- Under a bound with a name prefix, such as `logs/app-*`, a link at a name the
  prefix admits is not followed.
- A bound is resolved once, when its function is entered, and `main` is entered
  when the program starts. A program that replaces `notes` itself with a link
  does not move the bound: the bound still names the directory that was there.
- Making a symbolic link, or moving one, is a permission of its own,
  `FileLink`. A program whose manifest has no `FileLink` makes no link and
  moves none, so the only links it meets are ones the host made, or ones an
  earlier program made that you gave `FileLink`.
- A link that leads to no file is judged by where it points. A read through
  one whose target would be inside the bound finds no file: `fileExists` is
  `False` and `readFile` is `ENOENT`. One whose target is outside is refused.
  A write through such a link is refused wherever it points, since it would
  make the file through the link. A call on the link itself (`entryKind`,
  `readLink`, `removeFile`) follows nothing, so it is made. A name that
  simply does not exist inside the bound is `ENOENT`.
- A permission spelled through a link (`FileRead "cfg/latest"`, or
  `FileRead "current/*"` where `current` is a link) names
  what the link leads to, wherever that is. When the link leads to nothing as
  the bound is entered, a read is at the place the link points at: it finds
  no file until one is made there, and reads that file afterwards. When the
  link is pointed elsewhere after that, the read is refused, in the same
  words whether or not anything is at the new place. On Linux the
  kernel has its own rule for a file made after the run starts
  ([chapter IX](effects-9-kernel-backstop.md)).
- A name on the way that is absent, is no directory, or may not be searched
  is the system's error, and the call is not made. So is a path that leads
  more than 127 directories below the bound's.
- A path that ends in `/` names a directory, and a write to it makes no file.
- A path under `/proc`, and the names `/dev` has for the process's own
  descriptors (`/dev/fd`, `/dev/stdin`, `/dev/stdout`, `/dev/stderr`), are
  not walked: a link there is not an ordinary link. Such a path is judged by
  its real path, with `..` and links resolved. The rest of `/dev` is walked
  like any directory.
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

## The kernel backstop on Linux

The checks above are made by the runtime, inside the process, call by call. A
program the run starts is another process, and nothing in it makes them. The
same is true of foreign code behind `FFI`. What either does is outside the
claim.

On Linux something still limits them. `medaka run --policy` gives the policy
to the kernel just before the program's first step, a built binary gives it
the row of its `main`, and the kernel holds the process and every process it
starts from then on. [Chapter IX](effects-9-kernel-backstop.md) says what that
covers and what it misses.

It is a second line behind the checks on this page. None of the four
statements depends on it, and Medaka does not claim that it is complete. This
page mentions it where it changes what a hole or an allowance amounts to on
Linux.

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
  what that program does. Outside
  [what the kernel holds](effects-9-kernel-backstop.md#what-the-kernel-holds),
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
  standard output through the program it starts. A child starts in the root,
  in the program's own directory, or in a directory the program named with
  `process.workDirAt`, whose row carries `FileRead` of that directory. The
  value holds the directory's path with its links resolved, and the launch
  enters the directory at that path with no link followed: a link put on the
  path since fails the launch, so a program that can replace the directory
  with a link learns nothing of the link's target from it. A real directory
  moved to that same path in between is the one entered. A child started in
  the program's own directory enters that directory itself, by no path. Granting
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
  has the gap there that it has under the tree evaluator ("Known holes").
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
- **A function that takes a callback, under a narrow file row.** A function
  typed `(String -> <e> a) -> <FileRead "notes/*" | e> a` makes its own reads
  and its callback's. Its own calls are held to `notes/*` whatever the callback
  may read: a read through a link out of `notes/` is refused even when the
  callback may read every file. The exception is a read made in the same call
  that runs the callback. Four shapes are that call: `withReader path (r =>
  ...)` with the callback inside; a lambda that reads and runs the callback,
  handed to another function; a composition of a reader and the callback
  (`readIt >> callback`); and a step of a `do` block after the first, when it
  or a later step runs the callback. A method with no parameters, which reads
  where it is mentioned, is not held to `notes/*` either. Such a read runs inside `notes/*`
  joined with what the callback may read, so a callback that may read every
  file leaves it without a bound. To hold it to `notes/*`, read first, in a
  call that does not involve the callback, and run the callback on the result.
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
- **A timed wait on a descriptor.** `ioPoll` carries `Clock` alone, and its
  answer tells a program whether standard input has data waiting, without the
  `Stdin` label. It reads nothing.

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

- **A name that changes while a file call is made.** A file call holds each
  directory it walks into and then acts on one name in the last of them,
  with no link followed. It opens the file there, makes, removes or moves
  the entry there, or takes the file there to ask what it is (its size, mode
  and time, whether it exists, its canonical path) or to set its mode or its
  time. So a name swapped at any moment takes the call nowhere outside the
  bound, and nothing is read, written, made, removed or changed outside it.
  This holds in a built binary and under `medaka run`. What is left:
  - `rename` looks at whether its source is a link and then moves it, so a
    link put there in between is moved without `FileLink`, inside the bound.
  - A directory or file that someone else moves once it is held takes the
    call with it: the call lands on what was judged, wherever that now is.
    No answer names a place outside the bound. A call that would report one
    (`canonicalizePath`, opening a stream) is refused, and the refusal names
    the path the program wrote.
  - A path under `/proc`, or one of the names `/dev` has for the program's
    own open files, is checked by where it leads and then opened by its
    path. On Linux the call judges what it opened and is refused if that is
    outside the bound. When the system gives no path for what is open, the
    name is read again and compared with what is held, which a name swapped
    twice can pass.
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

  The runtime's tests run this on Linux. On macOS a test moves names under
  reads, under a call that asks what a file is and under removals; the
  other calls follow the same rule and are not run under a moving name
  there. On macOS a path of 1024 bytes or more is read by no call, and
  under `medaka run` a stream opened on `/dev/stdin` under a bound is
  refused when a pipe is on it. Where a
  file system ignores
  case, a path is matched to a bound by its text, so it has to spell the
  bound's directory as the bound does or as the file system stores it, and
  an open file is judged under the stored spelling.

  The tree evaluator, `medaka run --engine eval`, checks a name and then
  makes the call by that name on every system, so a link swapped in between
  the two can take a call outside a bound there. Under `run --policy` on
  Linux the kernel holds it
  to the manifest as it holds the other engine.
  [#3585](https://github.com/MedakaLang/medaka/issues/3585)
- **A program is checked, then started.** Something else that replaces the file
  between the check and the start changes what runs. It is the same gap as for
  files. [#3585](https://github.com/MedakaLang/medaka/issues/3585)
- **A program's path through a link shows whether the link leads
  anywhere.** A program to start is judged by where the file system says its
  path leads, so the system walks the path before the check. Under
  `Exec "tools/*"` nothing outside `tools/` is started. But a path that
  passes through a link is admitted or refused by where the link leads, and
  is refused in different words when a link on it leads nowhere or back to
  itself. That holds of every name the program can put in a program path,
  and it learns of such a name that it is a link with no target, and nothing
  of what a target holds. A `..` tells it nothing beyond the row: a program
  path that keeps one when read by its text is refused before anything is
  looked up, unless the row is itself written with that `..`, and then the
  answer tells only of the names the row spells. A file's path is not read
  by where its links lead: one that leaves its bound by its text is refused
  the same way, and a link out of the bound is refused whatever it leads to.

One more is a place where the compiler accepts a call that the runtime then
refuses. It lets a program do no more than its row says:

- A `..` in a suffix chosen at run time is not seen by the compiler, and the
  runtime refuses it, as in the example above.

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
[Chapter IX](effects-9-kernel-backstop.md) describes that sandbox. It is
Medaka's convenience and not its claim: the claim is the row.

## Reporting a hole

A program that checks, and whose run performs an effect its manifest does not
list, is a hole. So is a file operation that reaches outside its bound in a way
not listed above. Report either one privately, as
[`SECURITY.md`](https://github.com/MedakaLang/medaka/blob/main/SECURITY.md)
describes, with the program and the command that shows it.

What a program it starts reaches, or what foreign code reaches, is outside the
claim and so is not a hole in it. A started program that gets past the kernel
profile of [chapter IX](effects-9-kernel-backstop.md), or a correct program
the profile refuses, is an ordinary bug report.
