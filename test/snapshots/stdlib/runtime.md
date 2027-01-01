# META
source_lines=1701
stages=DESUGAR,MARK
# SOURCE
{- | The functions built into the runtime: output, input, files, text and math.

   Every name here is an `extern`: a function the runtime implements, where
   the rest of the library is written in Medaka. A name that ends in Raw is
   the plumbing under a library module, and the module is the form to call.

   An effect on a return type (`<Stdout>`, `<FileRead>`, `<Net>`) names what
   the primitive touches. A primitive with no effect is pure. Mutation of a
   `Ref` or an array carries no effect. No primitive writes `IO`: that is
   shorthand for the labels a target grants, and a primitive that can do
   anything the host allows names every label. -}

-- Every name here must have a matching implementation in the native
-- interpreter, compiler/eval/eval.mdk.  To add a new primitive: add an
-- extern line here, add its implementation to eval.mdk's primitive dispatch,
-- and (if non-pure) its effect annotation here ensures eff_env is seeded
-- automatically.  See .claude/skills/add-primitive/SKILL.md for the full
-- procedure, including the LLVM/WasmGC backend wiring a primitive that must
-- also work under `medaka build` needs.
--
-- `pure` and `map` are not externs: they're interface methods of Applicative
-- and Mappable declared in stdlib/core.mdk, and dispatched through
-- user-written impl bodies.

-- # Output

-- `print`/`println` are Medaka functions in core.mdk that render via
-- `Display` and call these.

-- | Writes a string to standard output.
extern putStr : String -> <Stdout> Unit

-- | Writes a string and a newline to standard output.
export
extern putStrLn : String -> <Stdout> Unit

-- | Writes a string to standard error.
extern ePutStr : String -> <Stderr> Unit

-- | Writes a string and a newline to standard error.
export
extern ePutStrLn : String -> <Stderr> Unit

-- | Flushes buffered standard output.
extern flushStdout : Unit -> <Stdout> Unit

-- # Input

{- | Reads one line from standard input, without its LF and a CR just before
   it, as `file.readLine` reads a line. Bytes that are not valid UTF-8 read as
   U+FFFD, one per ill-formed sequence.

   ```medaka
   main =
     putStr "name: "
     flushStdout ()
     println "hello, \{readLine ()}"
   ``` -}
extern readLine : Unit -> <Stdin> String

{- | Reads one line from standard input, or `None` at end of input. The line
   ends as `readLine`'s does. Bytes that are not valid UTF-8 read as U+FFFD,
   one per ill-formed sequence.

   An empty line is `Some ""`, so a loop ends at `None` and not at a blank
   line:

   ```medaka
   countLines : Int -> <Stdin> Int
   countLines n = match readLineOpt ()
     Some _ => countLines (n + 1)
     None => n

   main = println (countLines 0)
   ``` -}
extern readLineOpt : Unit -> <Stdin> Option String

{- | Reads all of standard input. Bytes that are not valid UTF-8 read as
   U+FFFD, one per ill-formed sequence. A read that fails, rather than reaching
   the end of input, stops the program with the runtime error `E-STDIN-READ`;
   so do the other readers here.

   ```medaka
   import string.{words}

   main = println (length (words (readAll ())))
   ``` -}
extern readAll : Unit -> <Stdin> String

-- | Reads all of standard input as bytes, one `Int` from 0 to 255 per byte,
-- with no decoding. This is `readAll` without the UTF-8 step: every byte
-- arrives as written, ill-formed sequences and NUL bytes included. Empty input
-- gives `[||]`; a read that fails, from a directory or a closed descriptor,
-- stops the program with `E-STDIN-READ`. `bytes.fromArrayAssumeByteDomain` turns the result
-- into `bytes.Bytes`, which `bytes.decodeUtf8` decodes.
extern readAllBytes : Unit -> <Stdin> Array Int

-- | Reads exactly the given number of bytes from standard input, or `None`
-- at end of input or on a short read. Like every string read from outside the
-- program, each ill-formed UTF-8 sequence becomes U+FFFD, so the result's
-- UTF-8 length can differ from the count.
extern readExactly : Int -> <Stdin> Option String

-- # Mutable references

-- | A new mutable cell holding a value. Read it with `!r` and write it
-- with `r := v`.
export
extern Ref : a -> Ref a

-- The primitive behind `r := v`; the operator is the surface form and this
-- name is kept out of the reference.
extern setRef : Ref a -> a -> Unit

-- Internal: what `r := v` desugars to.  Desugar renames this declaration to an
-- unspellable name, so a program's own `setRef` (a binding, an import, a
-- parameter) cannot capture the write.  Same signature and implementation as
-- `setRef`.  Not meant for direct use.
extern __setRef__ : Ref a -> a -> Unit

-- # Files

-- An `Err` text from a file extern opens with a token, `"TOKEN: message"`: a
-- POSIX errno name (`ENOENT`), `ENOTCAPABLE` for a path the granted authority
-- refuses, or `EUNKNOWN` when no portable name exists. `fs.errCode` reads it.

-- | Opens a binary file for reading, returning a stream token.
extern fileOpenReadRaw : (path : String) ->
  <FileRead path> Result (Int, String) Int
-- | Opens a binary file for writing, returning a stream token.
extern fileOpenWriteRaw : (path : String) ->
  <FileWrite path> Result (Int, String) Int
-- | Opens a binary file for appending, returning a stream token.
extern fileOpenAppendRaw : (path : String) ->
  <FileWrite path> Result (Int, String) Int
-- | Reads a bounded block from an open stream.
extern fileReadRaw : (path : String) ->
  Int ->
  Int ->
  <FileRead path> Result (Int, String) (Array Int)
-- | Writes a block to an open stream.
extern fileWriteRaw : (path : String) ->
  Int ->
  Array Int ->
  <FileWrite path> Result (Int, String) Unit
-- | Writes a byte block to an open stream with one host write.
extern fileWriteBlockRaw : (path : String) ->
  Int ->
  ByteBlock ->
  <FileWrite path> Result (Int, String) Unit
-- | Seeks a reader to an absolute byte offset.
extern fileSeekReadRaw : (path : String) ->
  Int ->
  Int ->
  <FileRead path> Result (Int, String) Unit
-- | Seeks a writer to an absolute byte offset.
extern fileSeekWriteRaw : (path : String) ->
  Int ->
  Int ->
  <FileWrite path> Result (Int, String) Unit
-- | Closes a binary reader.
extern fileCloseReadRaw : (path : String) ->
  Int ->
  <FileRead path> Result (Int, String) Unit
-- | Closes a binary writer.
extern fileCloseWriteRaw : (path : String) ->
  Int ->
  <FileWrite path> Result (Int, String) Unit

-- | The contents of a file as a string, or `Err` with the host's message.
-- A file that is not valid UTF-8 is an `Err` naming the path; read it with
-- `readFileBytes`.
extern readFile : (path : String) -> <FileRead path> Result String String

-- | Copies bytes after reading the complete source. The source is staged in
-- temporary disk space before the destination is opened.
extern copyFileRaw : (src : String) ->
  (dst : String) ->
  <FileRead src, FileWrite dst> Result String Unit

-- | The contents of a file as bytes, `0` to `255` each, or `Err` with the
-- host's message.
extern readFileBytes : (path : String) ->
  <FileRead path> Result String (Array Int)

-- The reads of a whole file that a pool of threads makes off the program's
-- thread.  A start gives the pool a read and answers a job; the program takes
-- the job's result, or cancels it, and waits with `ioWatch` on the number
-- `readJobWaitRaw` or `poolRoomWaitRaw` gives.  Every `Err` text opens with a
-- token, as the other file primitives' do.

-- | Starts a read of a file's contents as a string: `Err` when the read is
-- refused or the path is bad, `Ok None` when the pool has no room, and
-- `Ok (Some job)` with the read in flight.
extern readFileStartRaw : (path : String) ->
  <FileRead path> Result String (Option (FileReadJob path String))

-- | `readFileStartRaw` for a file's contents as bytes.
extern readFileBlockStartRaw : (path : String) ->
  <FileRead path> Result String (Option (FileReadJob path ByteBlock))

-- | The result of a job: `None` while it is in flight, and then, once, what
-- the blocking primitive answers for the same file.  A later take, or a take
-- of a cancelled job, is `Some` of an `Err`.
extern readJobTakeRaw : FileReadJob p a -> <FileRead p> Option (Result String a)

-- | Cancels a job and answers `True`: its read is dead, a take after it is an
-- `Err`, and a wait on it is over. Cancelling it again changes nothing.
extern readJobCancelRaw : FileReadJob p a -> <FileRead p> Bool

-- | The number `ioWatch` waits on for a job to be ready to take. Take first,
-- and wait only after a `None`: a target without threads finishes a job in its
-- start, and has no `ioWatch` to wait with.
extern readJobWaitRaw : FileReadJob p a -> Int

-- | The number `ioWatch` waits on for the pool to have room.
extern poolRoomWaitRaw : Unit -> Int

-- | Writes a string to a file, replacing any existing contents.
extern writeFile : (path : String) ->
  String ->
  <FileWrite path> Result String Unit

-- | Writes bytes, `0` to `255` each, to a file, replacing any existing
-- contents.
extern writeFileBytes : (path : String) ->
  Array Int ->
  <FileWrite path> Result String Unit

-- | Writes a string to a file, replacing any existing contents, and leaves
-- the file at exactly the permission bits the given mode names (`384` is
-- `rw-------`, `420` is `rw-r--r--`).
--
-- The contents never exist at a wider mode: the mode is set on the open
-- file before the first byte is written, so neither the process umask nor a
-- pre-existing file's own mode can widen the result.
extern writeFileMode : (path : String) ->
  Int ->
  String ->
  <FileWrite path> Result String Unit

-- | Appends a string to a file, creating it when it does not exist.
extern appendFile : (path : String) ->
  String ->
  <FileWrite path> Result String Unit

-- | Appends to a regular file, creating it if absent, while excluding stdout.
-- The opened file is checked against stdout by device and inode before any
-- bytes are written through that same descriptor. Other file kinds, stdout
-- aliases, and failures to inspect either descriptor return `Err`.
extern appendFileExceptStdout : (path : String) ->
  String ->
  <FileWrite path> Result String Unit

-- | Whether a path exists.
extern fileExists : (path : String) -> <FileRead path> Bool

-- | Whether the path names a directory entry, including a dangling symbolic
-- link. A trailing slash requires the target to be a directory.
extern pathEntryExists : (path : String) -> <FileRead path> Bool

-- | A path's permission bits, `0` to `4095` (`384` is `rw-------`), or
-- `Err` with the host's message. Symbolic links are followed.
extern fileMode : (path : String) -> <FileRead path> Result String Int

-- | The absolute path with `.`, `..`, and symbolic links resolved, or
-- `Err` with the host's message when it cannot be resolved (a missing
-- path is `ENOENT`; a path the granted authority refuses is
-- `Err "ENOTCAPABLE: …"`). A resolved path whose bytes are not valid UTF-8 reads
-- with U+FFFD in their place, and so may not name the entry it came from.
extern canonicalizePath : (path : String) ->
  <FileRead path> Result String String

-- | The names of the entries in a directory. A name whose bytes are not
-- valid UTF-8 reads with U+FFFD in their place, so two such names can read
-- alike and a returned name may not open the entry it came from. The order
-- of the names is unspecified; sort them, or walk with `fs.walkFiles`, for a
-- stable one.
extern listDir : (path : String) -> <FileRead path> Result String (List String)

-- | Creates a private directory or file exclusively. Returns false if the path exists.
extern createPrivateEntryRaw : (path : String) ->
  Bool ->
  <FileWrite path> Result String Bool

-- | Creates a directory.
extern makeDir : (path : String) -> <FileWrite path> Result String Unit

-- | Deletes a file.
extern removeFile : (path : String) -> <FileWrite path> Result String Unit

-- | Moves or renames a path. A `src` that is a symbolic link is refused
-- (`ENOTCAPABLE`): `renameLink` moves one.
extern rename : (src : String) ->
  (dst : String) ->
  <FileWrite src, FileWrite dst> Result String Unit

-- | Moves or renames a symbolic link, as `rename` does any other entry. The
-- text the link holds is not read or changed, so a relative target is read
-- against the link's new directory. A `src` that is not a link is an `Err`
-- (`EINVAL`).
extern renameLink : (src : String) ->
  (dst : String) ->
  <FileWrite src, FileWrite dst, FileLink> Result String Unit

-- | Flushes a path's contents to durable storage. Works on a regular file or
-- a directory; the durability of a `rename` is a property of the containing
-- directory, not of either file.
extern fsync : (path : String) -> <FileWrite path> Result String Unit

-- | Removes an empty directory.
extern removeDir : (path : String) -> <FileWrite path> Result String Unit

-- | A path's size in bytes, whether it is a directory, whether it is a
-- regular file, and its modification time in seconds since the Unix epoch,
-- with the fraction the host keeps. `fs.stat` returns the same as a record.
extern statFile : (path : String) ->
  <FileRead path> Result String (Int, Bool, Bool, Float)

-- | Whether the entry at a path is itself a symbolic link, judged without
-- following it: `Ok True` for a link, a dangling one included, `Ok False` for
-- a file, a directory or anything else, and `Err` with the host's message
-- when the entry cannot be examined (a missing path is `ENOENT`).
extern isSymlink : (path : String) -> <FileRead path> Result String Bool

-- | Sets a path's permission bits to the integer, which names them
-- (`0o755` is `rwxr-xr-x`) and must lie in `0` to `4095`, else it is an `Err`.
-- It acts on the entry itself and never follows a symbolic link: a path
-- that is a link is an `Err` on Linux and has its own mode changed on macOS.
extern setFileMode : (path : String) ->
  Int ->
  <FileWrite path> Result String Unit

-- | Makes a new, empty directory that only its owner can use, and returns
-- its absolute path. The directory is made under the one the `TMPDIR`
-- variable names (`/tmp` when it is unset or empty) and its name starts with
-- `prefix`, which must not contain `/`. The caller removes it.
extern makeTempDir : (prefix : String) -> <FileWrite> Result String String

-- | The text a symbolic link holds, as it was stored: a relative target stays
-- relative and is not resolved, and a target of any length comes back whole.
-- It is `Err` with the host's message when the path is not a link (`EINVAL`) or
-- cannot be examined (a missing path is `ENOENT`).
extern readLink : (path : String) -> <FileRead path> Result String String

-- | Makes `path` a symbolic link that holds `target`, which is stored as
-- written and need not exist. It never replaces: a `path` that exists, of any
-- kind, is an `Err` (`EEXIST`).
extern createSymlink : (target : String) ->
  (path : String) ->
  <FileWrite path, FileLink> Result String Unit

-- | Sets a file's modification time, and its access time to the same instant,
-- to a number of seconds since the Unix epoch, with the fraction the host
-- keeps (nanoseconds on Linux and macOS). It follows a symbolic link, as
-- `statFile` does. A time that is negative or not finite is an `Err`.
extern setModifiedTime : (path : String) ->
  Float ->
  <FileWrite path> Result String Unit

-- # Processes and environment

-- | The command-line arguments after the program name. Bytes that are not
-- valid UTF-8 read as U+FFFD, one per ill-formed sequence.
export
extern args : Unit -> List String

{- | The value of an environment variable, or `None` when it is unset.
   Bytes that are not valid UTF-8 read as U+FFFD, one per ill-formed sequence.

   ```medaka
   main = match getEnv "HOME"
     Some home => println home
     None => println "HOME is not set"
   ``` -}
extern getEnv : (name : String) -> <Env name> Option String

-- | The absolute path of the running executable. Bytes that are not valid
-- UTF-8 read as U+FFFD, one per ill-formed sequence.
extern executablePath : Unit -> <Env> String

-- | The absolute path of the process's current directory, or `Err` with the
-- system's message when it cannot be read, for instance because the
-- directory has been removed. Bytes that are not valid UTF-8 read as U+FFFD,
-- one per ill-formed sequence.
extern currentDir : Unit -> <Env> Result String String

-- | Every environment variable as (name, value), in the order the system
-- lists them. An entry with no `=` is left out, and a value may contain `=`.
-- Bytes that are not valid UTF-8 read as U+FFFD, one per ill-formed sequence.
extern environment : Unit -> <Env> List (String, String)

-- | The processor type and the operating system this program was built for,
-- such as `"x86_64-linux"`. `env.arch` and `env.os` give each a type.
extern buildTarget : Unit -> String

-- | The primitive behind `env.pid`.
extern processIdRaw : Unit -> <Env> Int

-- | The primitive behind `env.hostName`: the empty text when the system
-- reports none. Bytes that are not valid UTF-8 read as U+FFFD, one per
-- ill-formed sequence.
extern hostNameRaw : Unit -> <Env> String

-- | The primitive behind `env.cpuCount`.
extern cpuCountRaw : Unit -> <Env> Int

-- Compiler-source fingerprint this binary was built from, stamped in at link
-- time by test/build_native_medaka.sh through a generated provenance object.
-- "" on any build path that links no such object (cold seed bootstrap, oracle
-- builds, `medaka build`, a shipped binary).  The CLI recomputes the same
-- fingerprint over the live compiler/ sources and warns when they diverge (the
-- staleness guard).  Native-only.
extern buildFingerprint : Unit -> String

-- Short commit hash this binary was built from, stamped the same way as
-- `buildFingerprint`. "" when not stamped, or when the build tree had no
-- `.git` (e.g. a packaged dist tarball). Native-only.
extern buildCommit : Unit -> String

-- UTC build date (YYYY-MM-DD) this binary was built on, stamped the same way
-- as `buildFingerprint`. "" when not stamped. Native-only.
extern buildDate : Unit -> String

{- | Runs a program with arguments and waits for it. `Ok` carries the exit
   code, the captured standard output, and the captured standard error; a
   non-zero exit code is still `Ok`. A program that cannot be executed (no
   file of that name, or one that is not executable) is `Ok` too, with the exit
   code 127 and the host's message as its standard error. `Err` carries the
   host's message when the run could not be started or its exit status could
   not be read back, and begins `ENOTCAPABLE` when the file that would run is
   outside an `Exec` bound of the call. A `program` written
   without a `/` is looked up in `PATH`. The program inherits the environment,
   the working directory, and the standard input. The captured output is read as UTF-8:
   bytes that are not valid UTF-8 read as U+FFFD, so output that is binary
   data does not come back unchanged.

   ```medaka
   main = match runCommand "git" ["rev-parse", "HEAD"]
     Ok (0, out, _) => putStr out
     Ok (code, _, err) => putStr "git ended with \{code}: \{err}"
     Err message => println "git did not start: \{message}"
   ``` -}
extern runCommand : (program : String) ->
  List String ->
  <Exec program> Result String (Int, String, String)

-- | Runs `program` once for each argument list, at most the given number of
-- runs at a time, and waits for all of them. A number below 1 runs them one
-- at a time. Element i of the result is what `runCommand` returns for the
-- i-th argument list, so results are in input order whatever order the runs
-- finish in. As with `runCommand`, a program that cannot be executed exits
-- 127 with the host's message on standard error, and `Err` means the run
-- could not be started or its exit status could not be read back; either
-- way the other runs still happen.
--
-- > runCommandBatch "sh" 2 [["-c", "sleep 0.2; echo a"], ["-c", "echo b"]]
-- [Ok (0, "a\n", ""), Ok (0, "b\n", "")]
-- > runCommandBatch "echo" 0 [["x"], ["y"], ["z"]]
-- [Ok (0, "x\n", ""), Ok (0, "y\n", ""), Ok (0, "z\n", "")]
extern runCommandBatch : (program : String) ->
  Int ->
  List (List String) ->
  <Exec program> List (Result String (Int, String, String))

-- > map (r => map ((c, o, e) => (c, o, e /= "")) r) (runCommandBatch "medaka-no-such-program" 2 [[], ["a"], ["b"]])
-- [Ok (127, "", True), Ok (127, "", True), Ok (127, "", True)]
-- > map (r => map ((c, o, _) => (c, stringLength o, stringSlice 1048560 1048576 o)) r) (runCommandBatch "sh" 2 [["-c", "yes 0123456789abcde | head -c 1048576"], ["-c", "yes 0123456789abcde | head -c 1048576"]])
-- [Ok (0, 1048576, "0123456789abcde\n"), Ok (0, 1048576, "0123456789abcde\n")]

{- | Ends the program with an exit code. The call does not return, so it
   stands where a value of any type is due, as `panic` does.

   ```medaka
   main = match fileExists "medaka.toml"
     True => println "found a project"
     False =>
       ePutStrLn "no medaka.toml here"
       exit 1
   ``` -}
extern exit : Int -> a

{- | Aborts the program with a message. Panics cannot be caught.

   ```medaka
   -- The caller has checked that the list is not empty.
   largest : List Int -> Int
   largest [] = panic "largest: empty list"
   largest (x :: rest) = fold max x rest
   ``` -}
extern panic : String -> a

-- Coded-OOB abort, for a container's own `Index`/`IndexMut` impl to raise on
-- out-of-bounds access.  Reuses the existing E-INDEX-OOB abort machinery
-- every backend already has for the built-in index paths (native @mdk_oob_msg,
-- wasm's E-INDEX-OOB trap), unlike `panic`, which is always coded E-PANIC.
-- Every engine prints the caller's message after the code.

-- | Aborts the program with an index error. For a container's own `Index`
-- instance.
extern indexError : String -> a

-- Prefer this over `indexError` with an interpolated message wherever the
-- container is Int-keyed: building that string costs enough LLVM inline
-- budget to stop `index`/`setIndex` inlining into hot loops, and the guards
-- are on every `a[i]`.  Here the abort formats the index itself (native
-- @mdk_oob_at), so the caller allocates nothing.

-- | Aborts the program with an index error naming the offending index. For
-- a container's own `Index` instance.
extern indexErrorAt : Int -> a

-- Internal: `indexErrorAt` reporting where the read was written.  The first
-- argument is a packed source site (0 for none), which a native build's
-- `Index` impl twins (`arrayIndexAt` and its siblings in core.mdk) carry in
-- from the caller's `xs[i]`; every other engine ignores it.
extern indexErrorAtSite : Int -> Int -> a

-- Internal: `panic` reporting where it was called.  The native lowering writes
-- a located `panic m` as `panicAt <site> m`, the site packed into an Int;
-- every other engine ignores the site.
extern panicAt : Int -> String -> a

-- Args are `(lo, hiIncl)`, the original low bound and the INCLUSIVE upper
-- bound (adjusted end - 1); the message has the exclusive one, `slice [lo..hi]
-- out of bounds`, as `..` reads in a program.  Reuses
-- the E-SLICE-OOB abort machinery every backend already has.

-- | Aborts the program with a slice error for the inclusive range between
-- its two arguments. For a container's own `Slice` instance.
extern sliceError : Int -> Int -> a

-- Internal `medaka run` plumbing ("run drops stdout on panic" fix). `run`'s
-- tree-walking interpreter buffers a program's stdout in an in-language
-- Ref (List String) (eval.mdk's outputChunks, newest first) and writes it out
-- only after the program's entry point returns normally, so a panicking program's buffered stdout
-- would otherwise be silently discarded (Medaka panics are not catchable;
-- there is no unwind path back to that final write). These two internal-only externs let
-- eval.mdk register the buffer with the native runtime so every abort path
-- (panic / index-OOB / non-exhaustive-match / stack-overflow / a fatal
-- signal) can flush it before dying; see runtime/medaka_rt.c's
-- mdk_flush_run_stdout_on_abort. Not for general use: `stashRunStdout` appends
-- one chunk as an amortized O(1) pointer+length record, no observable effect
-- by itself.  The empty string CLEARS the list instead, so only eval.mdk's
-- resetOutput passes it and appendOutput never stashes an empty chunk.
-- `enableRunStdoutFlush` is called exactly once, only by the real
-- `medaka run` CLI driver, never by the pure differential-oracle eval
-- probes, which share this same source but never call it, so their captured
-- output is unaffected.  Both do nothing when a program under `medaka run`
-- calls them, so a guest cannot rewrite its host's output.
extern stashRunStdout : String -> Unit
extern enableRunStdoutFlush : Unit -> Unit

-- Internal probes must prove the entry result type: Int or the supplied builtin scalar kind.
extern vmLoadObject : ByteBlock ->
  List String ->
  <Clock, Env, Exec, FileLink, FileRead, FileWrite, Net, Rand, Signal, Stderr, Stdin, Stdout> Result String VmProgram
-- The interface text of the package linked into this binary, `None` when it
-- links none. Internal: the CLI links a program against that package.
extern vmPackageInterface : Unit ->
  <Clock, Env, Exec, FileLink, FileRead, FileWrite, Net, Rand, Signal, Stderr, Stdin, Stdout> Option String
extern vmRunInt : VmProgram ->
  Int ->
  <Clock, Env, Exec, FileLink, FileRead, FileWrite, Net, Rand, Signal, Stderr, Stdin, Stdout> Result String Int
extern vmRunScalar : VmProgram ->
  Int ->
  Int ->
  <Clock, Env, Exec, FileLink, FileRead, FileWrite, Net, Rand, Signal, Stderr, Stdin, Stdout> Result String String
-- The session driver supplies each binding's checked scheme and source module.
extern vmOpenSession : List String ->
  <Clock, Env, Exec, FileLink, FileRead, FileWrite, Net, Rand, Signal, Stderr, Stdin, Stdout> Result String VmSession
extern vmLoadInput : VmSession ->
  ByteBlock ->
  Array (String, String, VmValue) ->
  <Clock, Env, Exec, FileLink, FileRead, FileWrite, Net, Rand, Signal, Stderr, Stdin, Stdout> Result String VmProgram
extern vmRunValue : VmProgram ->
  Int ->
  <Clock, Env, Exec, FileLink, FileRead, FileWrite, Net, Rand, Signal, Stderr, Stdin, Stdout> Result String VmValue
extern vmReadBinding : VmProgram ->
  Int ->
  <Clock, Env, Exec, FileLink, FileRead, FileWrite, Net, Rand, Signal, Stderr, Stdin, Stdout> Result String VmValue
extern vmValueScalar : VmValue ->
  Int ->
  <Clock, Env, Exec, FileLink, FileRead, FileWrite, Net, Rand, Signal, Stderr, Stdin, Stdout> Result String String
extern vmExecuteReported : ByteBlock ->
  List String ->
  Int ->
  Array String ->
  String ->
  String ->
  String ->
  <Clock, Env, Exec, FileLink, FileRead, FileWrite, Net, Rand, Signal, Stderr, Stdin, Stdout> Result String Unit

-- Internal: hands the C runtime the human note and the `--json` envelope
-- template an abort prints.  Not for general use: it only stores both
-- strings, and an empty string clears its slot.  The interpreter binding is a
-- no-op so a guest program under `medaka run` cannot rewrite its host's abort
-- report.
extern setAbortReport : String -> String -> Unit

-- Internal: the terminator of a desugared guard chain.  Raises the same "no
-- clause matched" signal as a failed pattern, so when a function clause's
-- guards all fail, dispatch falls through to the next pattern clause
-- (Haskell semantics) instead of aborting.  Not meant for direct use.
extern __fallthrough__ : Unit -> a

extern assertSnapshot : String ->
  String ->
  <Clock, Env, Exec, FileLink, FileRead, FileWrite, Net, Rand, Signal, Stderr, Stdin, Stdout> Unit

-- # Networking

-- An `Err` text from a net extern opens with a token, `"TOKEN: message"`: a
-- POSIX errno name (`ECONNREFUSED`), an `EAI_*` name for a failed name lookup
-- (`EAI_NONAME`), or `EUNKNOWN`. `fs.errCode` reads it.

-- Native-only; unbound under `medaka run`, rejected by --target wasm.  A
-- socket is a `Socket h` or a `ListenSocket a` (declared `extern data` in
-- core.mdk): only the externs below produce one, and each is produced at the
-- authority its opening extern was granted, so an operation on it is charged
-- at that authority.  Once closed, a socket stays closed: an operation on it,
-- other than closing it again, is the error `EBADF`.  See NET-DESIGN.md.
-- An extern that takes a host judges it against the call's `Net` bounds first:
-- one outside them is `ENOTCAPABLE`, and nothing is looked up or sent.

-- | The numeric addresses a host name resolves to.
extern netResolve : (host : String) -> <Net host> Result String (List String)

-- | Opens a TCP connection to a host and port.
extern netTcpConnect : (host : String) ->
  Int ->
  <Net host> Result String (Socket host)

-- | Starts listening for TCP connections on an address and port. Port `0`
-- picks a free port. The empty address is every interface.
extern netTcpListen : (host : String) ->
  Int ->
  <Net host> Result String (ListenSocket host)

-- | The port a listener is bound to. Use it after listening on port `0`.
extern netListenPort : ListenSocket a -> <Net a> Result String Int

-- | Waits for the next connection on a listener. The connection is at the
-- listener's authority: it is reached through the address the listener was
-- granted.
extern netTcpAccept : ListenSocket a -> <Net a> Result String (Socket a)

-- | Sends bytes on a connection. The result is the number of bytes
-- written, which may be fewer than given.
extern netSend : Socket h -> Array Int -> <Net h> Result String Int

-- | Sends bytes starting at the given offset into the array. The result is the number
-- of bytes written, which may be fewer than given and is limited to 64 KiB per
-- call so a loop can retain one array while advancing through it.
extern netSendFrom : Socket h -> Array Int -> Int -> <Net h> Result String Int

-- | Receives up to the given number of bytes from a connection. An empty array means the
-- other side has closed.
extern netRecv : Socket h -> Int -> <Net h> Result String (Array Int)

-- | Shuts down one or both directions of a connection: `0` for reading,
-- `1` for writing, `2` for both.
extern netShutdown : Socket h -> Int -> <Net h> Result String Unit

-- | Closes a connection. Closing one twice is not an error.
extern netClose : Socket h -> <Net h> Result String Unit

-- | Closes a listener. Closing one twice is not an error.
extern netCloseListener : ListenSocket a -> <Net a> Result String Unit

-- | Sets a connection's send and receive timeout in milliseconds. `0`
-- means no timeout.
extern netSetTimeout : Socket h -> Int -> <Net h> Result String Unit

-- | The number that stands for a connection in `ioPoll`. It is no descriptor
-- of the system's, it grants nothing, and no later connection has the same one.
extern socketFd : Socket h -> Int

-- | The number that stands for a listener in `ioPoll`, as `socketFd` answers
-- a connection's.
extern listenSocketFd : ListenSocket a -> Int

-- ## Readiness
--
-- The async runtime's non-blocking half (`stdlib/async.mdk`, `net_async`).
-- Would-block is `Ok None`; `Ok (Some x)` carries what the blocking sibling
-- returns; `Err` is the host's error message.

-- The three primitives behind `signal`. A set of signals is an Int, one bit for
-- each constructor of `signal.Signal` in order, lowest first. A watch is named by
-- the descriptor that is readable while a signal waits in it, which stands for
-- another watch once this one has ended. Internal, because of that.

-- | Opens a watch for a set of signals and answers its descriptor.
extern signalWatchRaw : Int -> <Signal> Result String Int

-- | The set of signals that wait in a watch, taken when the `Bool` is `True`.
extern signalPendingRaw : Int -> Bool -> <Signal> Int

-- | Ends a watch, dropping what waits in it.
extern signalUnwatchRaw : Int -> <Signal> Unit

-- | Waits until any of the descriptors is ready, or the timeout in
-- milliseconds passes (`-1` waits forever). The interests are parallel to the
-- descriptors: bit 1 asks for readable, bit 2 for writable. The result is parallel too: bit 1 readable, bit 2 writable,
-- both bits on an error, a hangup or a closed socket so a retry surfaces the error. A wait
-- reaches no endpoint: it reads and writes nothing on any descriptor it
-- watches, so it is a timed wait, charged as the clock.
extern ioPoll : Array Int ->
  Array Int ->
  Int ->
  <Clock> Result String (Array Int)

-- The two primitives under the wait of `async.run`. The runtime keeps a set of
-- waits from one call to the next, so that a call costs what is ready and not
-- what waits. Internal, because a set is named by a number that a later set can
-- have once this one has ended.

-- | One wait on the descriptors of a set, where `0` makes a new set, for the
-- timeout in milliseconds that `ioPoll` takes. The array holds three numbers for each change to the set, in
-- order: a slot the caller chose, a descriptor and an interest, as `ioPoll` has
-- them, or an interest of `0` to end the waits of the slot. The answer is the
-- number of the set, then each slot with a wait that is satisfied, whose waits
-- have then ended. A call can answer before its timeout with no slot. It is a
-- timed wait, charged as the clock.
extern ioWatch : Int -> Array Int -> Int -> <Clock> Result String (Array Int)

-- | Ends a set of waits and gives back what the runtime holds for it.
extern ioWatchEnd : Int -> <Clock> Unit

-- | Switches a connection's non-blocking mode on or off.
extern netSetNonblock : Socket h -> Bool -> <Net h> Result String Unit

-- | Switches a listener's non-blocking mode on or off.
extern netSetNonblockListener : ListenSocket a ->
  Bool ->
  <Net a> Result String Unit

-- | `netTcpAccept` that returns `None` instead of blocking.
extern netTryAccept : ListenSocket a ->
  <Net a> Result String (Option (Socket a))

{- | `netTcpConnect` that returns as soon as the dial is under way: the lookup
   of a host name, or the handshake with an address. The result is a
   non-blocking socket that is not connected yet: wait for it to become
   writable, then ask `netConnectCheck` whether it arrived. -}
extern netConnectStart : (host : String) ->
  Int ->
  <Net host> Result String (Socket host)

{- | Whether a socket from `netConnectStart` has finished its handshake.
   `None` means not yet, so a woken task asks again rather than trusting the
   wake: a dial by name is woken by the lookup, and then by the handshake with
   each address this goes on to. `Err` is the dial's own failure (a name with
   no address, or every address refused or unreachable) and leaves the socket
   for the caller to close. -}
extern netConnectCheck : Socket h -> <Net h> Result String (Option Unit)

-- | `netRecv` that returns `None` instead of blocking. `Some []` is end of
-- stream.
extern netTryRecv : Socket h ->
  Int ->
  <Net h> Result String (Option (Array Int))

-- | `netTryRecv` delivering the chunk as a packed block, one byte per byte
-- rather than one boxed word per byte. `Some` an empty block is end of
-- stream. The block is allocated for this call alone and reaches the caller
-- with no other reference to it.
extern netTryRecvBytes : Socket h ->
  Int ->
  <Net h> Result String (Option ByteBlock)

-- | `netSend` that returns `None` instead of blocking. `Some n` is the count
-- written, which may be short.
extern netTrySend : Socket h -> Array Int -> <Net h> Result String (Option Int)

-- | `netTrySend` starting at the given offset into the array, sending at most 64 KiB
-- per call, so a loop over a large payload pays only for the bytes it sends.
extern netTrySendFrom : Socket h ->
  Array Int ->
  Int ->
  <Net h> Result String (Option Int)

{- | Sends the bytes of a block in the window between two indices, from the
   first index up to but not including the second, at most 64 KiB per call.
   The result is the number of bytes written, which may be fewer than asked
   for.

   A window outside the block, where the first index is negative, the second
   is less than the first, or the second is past the block's length, is
   `Err`. Unlike `netSendFrom`, which clamps its offset, the window is not
   clamped: a window outside the block is a caller's mistake, and clamping
   would hide it. -}
extern netSendBytesFrom : Socket h ->
  ByteBlock ->
  Int ->
  Int ->
  <Net h> Result String Int

{- | `netSendBytesFrom` that returns `None` instead of blocking. `Some n` is
   the count written, which may be short. A window outside the block is `Err`,
   as for `netSendBytesFrom`. -}
extern netTrySendBytesFrom : Socket h ->
  ByteBlock ->
  Int ->
  Int ->
  <Net h> Result String (Option Int)

-- # Time

-- | The wall-clock time in seconds since the epoch.
extern wallTimeSec : Unit -> <Clock> Float

-- | A monotonic clock reading in seconds, for measuring intervals.
extern monotonicSec : Unit -> <Clock> Float

-- | Pauses the program for a number of milliseconds.
extern sleepMs : Int -> <Clock> Unit

-- | Fetches a URL with an HTTP GET. A 2xx response gives `Ok body`, decoding
-- the body leniently when it is not valid UTF-8; any other status gives
-- `Err "<status> <statusText>"`, and a request that fails to complete, or a URL
-- that is not http or https, gives `Err <message>`. A URL outside a `Net`
-- bound of the call is not fetched, and under a bound that leaves any URL out
-- a redirect is not followed: both give an `Err` that begins `ENOTCAPABLE`.
-- A URL whose path holds a `.` or `..` segment is judged by where the
-- request would go as well: one that leads outside the bound, or that only
-- its own text grants, gives the same `Err`.
-- Available only on the `wasmgc/edge` target, under a host with JSPI; every
-- other target refuses it at check time.
extern fetchText : (url : String) -> <Net url> Result String String

-- | The total number of bytes the program has allocated.
extern allocBytes : Unit ->
  <Clock, Env, Exec, FileLink, FileRead, FileWrite, Net, Rand, Signal, Stderr, Stdin, Stdout> Float

-- | Open a region: until the matching `regionLeave`, the cells this thread
-- builds are taken from an arena that `regionLeave` empties. The argument is a
-- small number that names the call site for the runtime's counters. The result
-- is what `regionLeave` must be given, and is the same whether or not a region
-- is opened. Without `MEDAKA_REGIONS=1` in the environment, and on every engine
-- but a native binary, it opens nothing.
--
-- Restricted to the standard library and to modules compiled with
-- `--allow-internal`: a cell built in a region and kept where the runtime does
-- not look for it (a static of foreign code) is gone when the region is left,
-- and so is one kept in a local across `regionLeave`. The compiler pairs the
-- two calls in one function, in compiler/support/region.mdk.
extern regionEnter : Int -> Int

-- | Leave the region the matching `regionEnter` opened: the second argument is
-- returned, copied out of the region's arena with everything it reaches, and
-- every other cell built since `regionEnter` is dropped. The first argument is
-- what that `regionEnter` returned; a native program given another ends with a
-- message.
--
-- Restricted as `regionEnter` is.
extern regionLeave : Int -> a -> a

-- # Random numbers

-- Until `setSeed` or `restoreRandomState` runs, the first draw seeds the
-- generator from the operating system's entropy, so each run draws a different
-- stream. Set the environment variable `MEDAKA_SEED` to a decimal integer to
-- seed it like a leading `setSeed`; a value that is not an integer stops the
-- program with an error. A browser host has no environment, so there `setSeed`
-- is the only way to repeat a stream. The generator is not for key material:
-- use `osEntropyBytes`.

{- | A random integer between its two arguments, inclusive. Seeded per run
   unless `setSeed` or `MEDAKA_SEED` fixes the stream; for key material use
   `osEntropyBytes`.

   ```medaka
   main = println "you rolled \{randomInt 1 6}"
   ``` -}
extern randomInt : Int -> Int -> <Rand> Int

-- | A random boolean. Seeded per run unless `setSeed` or `MEDAKA_SEED` fixes
-- the stream; for key material use `osEntropyBytes`.
extern randomBool : Unit -> <Rand> Bool

-- | A random float. Seeded per run unless `setSeed` or `MEDAKA_SEED` fixes the
-- stream; for key material use `osEntropyBytes`.
extern randomFloat : Unit -> <Rand> Float

-- | A random character. Seeded per run unless `setSeed` or `MEDAKA_SEED` fixes
-- the stream; for key material use `osEntropyBytes`.
extern randomChar : Unit -> <Rand> Char

{- | Seeds the random number generator, making the following draws repeatable:
   the same seed gives the same draws on every engine. Without it the stream is
   seeded per run (see `MEDAKA_SEED` for a repeatable run without editing the
   program). For key material use `osEntropyBytes`.

   ```medaka
   main =
     setSeed 42
     println [randomInt 1 6, randomInt 1 6, randomInt 1 6]
   ``` -}
export
extern setSeed : Int -> <Rand> Unit

-- | The complete RNG state, for replay or an isolated stream. Capturing it does
-- not draw a value, but it does fix the per-run seed if nothing has seeded the
-- generator yet. `osEntropyBytes` is a separate source that never reads it.
export
extern randomState : Unit -> <Rand> U64

-- | Restores a state captured by `randomState`, including all 64 bits.
export
extern restoreRandomState : U64 -> <Rand> Unit

-- | Exactly the given number of bytes from the operating system's entropy
-- source. Independent of `setSeed`. Panics for a negative length or when the
-- source fails.
extern osEntropyBytes : Int -> <Rand> Array Int

-- # Hashing

-- Specified deterministic algorithms, implemented in runtime/medaka_rt.c:
-- hashInt/hashChar/hashFloat = SplitMix64-finalizer mix, hashString = the
-- UTF-8 bytes eight at a time, hashBool = 0/1; all masked to [0, 2^30)
-- (non-negative).  Called by the primitive `Hashable` impls in core.mdk;
-- derived/compound impls compose them via `hash`.

-- | The hash of an integer.
extern hashInt : Int -> Int

-- | The hash of a float.
extern hashFloat : Float -> Int

-- | The hash of a string.
extern hashString : String -> Int

-- | A 64-bit digest of a string's UTF-8 bytes, as 16 lowercase hex
-- characters. Unlike `hashString` it is wide enough to key a cache on, and it
-- agrees with `hashFile` on equal bytes. Not cryptographic.
extern hashStringHex : String -> String

-- | The same digest over a file's bytes, or `Err` with the host's message.
-- The bytes are hashed raw, so a file that is not valid UTF-8 is hashed, not
-- refused.
extern hashFile : (path : String) -> <FileRead path> Result String String

-- | The hash of a character.
extern hashChar : Char -> Int

-- | The hash of a boolean.
extern hashBool : Bool -> Int

-- # Numbers

-- | The constant π.
extern pi : Float

-- | The constant e, the base of natural logarithms.
extern e : Float

-- | The smallest `Int`.
extern intMinBound : Int

-- | The largest `Int`.
extern intMaxBound : Int

-- | The smallest `Char`, U+0000.
extern charMinBound : Char

-- | The largest `Char`, U+10FFFF.
extern charMaxBound : Char

-- | An integer as a float.
export
extern intToFloat : Int -> Float

{- | A float truncated towards zero as an integer.

   > (floatToInt 2.9, floatToInt (-2.9))
   (2, -2) -}
extern floatToInt : Float -> Int

-- | The remainder of `a / b` with the sign of `a`, as the `%` operator
-- computes it for floats.
extern floatRem : Float -> Float -> Float

-- Bitwise / shift primitives (pure).  Defined on the 63-bit Int rep.  The
-- shifts never trap: an amount of 63 or more shifts every bit out, and a
-- negative amount panics (runtime/medaka_rt.c, mdk_shift_left/mdk_shift_right).

{- | Bitwise and.

   > bitAnd 12 10
   8 -}
extern bitAnd : Int -> Int -> Int

{- | Bitwise or.

   > bitOr 12 10
   14 -}
extern bitOr : Int -> Int -> Int

{- | Bitwise exclusive or.

   > bitXor 12 10
   6 -}
export
extern bitXor : Int -> Int -> Int

{- | The first argument shifted left by the second, in bits. The bits shifted
   past bit 62 are discarded, so bit 62 becomes the sign, and an amount of 63
   or more gives `0`. A negative amount panics.

   > shiftLeft 1 10
   1024 -}
extern shiftLeft : Int -> Int -> Int

{- | The first argument shifted right by the second, in bits, each vacated bit
   a copy of the sign. An amount of 63 or more gives `0`, or `-1` for a
   negative value. A negative amount panics.

   > (shiftRight 20 2, shiftRight (-20) 2)
   (5, -5) -}
export
extern shiftRight : Int -> Int -> Int

-- | Bitwise complement.
extern bitNot : Int -> Int

-- # Math

-- One-arg and two-arg transcendental / root / rounding functions, each a
-- direct call into the C runtime's math.h shim (mirrors floatRem/fmod).  All
-- pure.  On wasm, `sqrt`, `floor`, `ceil`, `round` and `trunc` are inline
-- instructions and the transcendental ones are `env` host imports; the wasm
-- column of `compiler/backend/extern_catalog.mdk` names each one.

-- | The square root.
extern sqrt : Float -> Float

-- | The cube root.
extern cbrt : Float -> Float

-- | e raised to the given power.
extern exp : Float -> Float

-- | The natural logarithm.
extern log : Float -> Float

-- | The base-2 logarithm.
extern log2 : Float -> Float

-- | The base-10 logarithm.
extern log10 : Float -> Float

-- | The sine of an angle in radians.
extern sin : Float -> Float

-- | The cosine of an angle in radians.
extern cos : Float -> Float

-- | The tangent of an angle in radians.
extern tan : Float -> Float

-- | The arc sine, in radians.
extern asin : Float -> Float

-- | The arc cosine, in radians.
extern acos : Float -> Float

-- | The arc tangent, in radians.
extern atan : Float -> Float

-- | The hyperbolic sine.
extern sinh : Float -> Float

-- | The hyperbolic cosine.
extern cosh : Float -> Float

-- | The hyperbolic tangent.
extern tanh : Float -> Float

-- | The largest integral value not greater than the argument.
extern floor : Float -> Float

-- | The smallest integral value not less than the argument.
extern ceil : Float -> Float

{- | The nearest integral value, with halves rounded away from zero.

   > (round 2.5, round (-2.5))
   (3.0, -3.0) -}
extern round : Float -> Float

-- | The integral part of the argument, rounding towards zero.
extern trunc : Float -> Float

-- | The first argument raised to the power of the second.
extern pow : Float -> Float -> Float

-- | The angle in radians of the point `(x, y)`, given as `atan2 y x`.
extern atan2 : Float -> Float -> Float

-- | The length of the hypotenuse, `sqrt (x * x + y * y)`, without
-- intermediate overflow.
extern hypot : Float -> Float -> Float

-- Medaka Int is 63-bit (see intMaxBound) and is sign-extended here, so this
-- reaches only the patterns whose top two bits agree: `0.0` to just under `2.0`,
-- and `-2.0` down to `-inf` with the NaNs after it. Any other pattern goes
-- through `bytesToFloat64`.

-- | The float whose IEEE 754 bit pattern is the given integer.
extern intBitsToFloat : Int -> Float

-- | The float encoded by the eight big-endian bytes of an array starting at
-- an offset. Bytes are `0` to `255`. Panics unless all eight are in the array.
extern bytesToFloat64 : Array Int -> Int -> Float

-- | A float as its eight big-endian IEEE 754 bytes, `0` to `255` each.
extern floatToBytes64 : Float -> Array Int

-- # Rendering

-- These expose the same number formatting the native runtime's `println`/
-- `Display` path uses, so `debug` agrees with `println` on numbers.

-- | An integer in decimal.
export
extern intToString : Int -> String

-- | A float in decimal.
extern floatToString : Float -> String

-- | A float with a fixed number of digits after the point, the digit count
-- first. The text is rounded from the float's exact binary value, with exact
-- ties going to the even digit, and a value that rounds to zero keeps its sign.
-- NaN and the infinities print as `floatToString` prints them. It is only
-- ever called with `0` to `100` digits, by `float.toFixed`.
extern floatToFixed : Int -> Float -> String

-- | A float to a number of significant digits, the digit count first, as C
-- writes `%.*g`. The digits are rounded from the float's exact binary value, with
-- exact ties going to the even digit, and trailing zeros go with the point. The
-- text is in fixed notation when the decimal exponent of the rounded value is
-- from `-4` up to one below the digit count, and in exponent notation (`1e+06`)
-- otherwise. Zero is `0` and negative zero is `-0`. NaN and the infinities
-- print as `floatToString` prints them. It is only ever called with `1` to `100`
-- digits, by `float.toSignificant`.
extern floatToSignificant : Int -> Float -> String

-- | A string as a quoted, escaped Medaka literal. A control character is
-- written as an escape, `\u{1b}` for one with no shorter form.
export
extern debugStringLit : String -> String

-- | A character as a quoted, escaped Medaka literal, with a control
-- character written as `debugStringLit` writes it.
extern debugCharLit : Char -> String

-- # Arrays

-- These are the minimal kernel; stdlib/array.mdk is built on top.  The
-- unsafe variants skip the bounds check; they're used by stdlib internals
-- where the surrounding loop already enforces validity.  Public,
-- bounds-checked indexing goes through `arr[i]` (panics on OOB).

-- | The number of elements.
export
extern arrayLength : Array a -> Int

-- | A new array of the given length, every element a copy of the value. A
-- negative length panics.
extern arrayMake : Int -> a -> Array a

-- | A new array of the given length whose element at each index is the
-- function applied to that index. A negative length panics.
extern arrayMakeWith : Int -> (Int -> <e> a) -> <e> Array a

-- | The element at an index, with no bounds check. For library internals
-- that have already checked the index.
extern arrayGetUnsafe : Int -> Array a -> a

-- | Replaces the element at an index, with no bounds check. For library
-- internals that have already checked the index.
extern arraySetUnsafe : Int -> a -> Array a -> Unit

-- | A new array with the same elements.
extern arrayCopy : Array a -> Array a

-- | Copies `len` elements from a source array at an offset into a
-- destination array at an offset, with no bounds check.
extern arrayBlit : Array a -> Int -> Array a -> Int -> Int -> Unit

-- | Replaces every element with a value.
extern arrayFill : a -> Array a -> Unit

-- | A new array holding the elements of a list.
export
extern arrayFromList : List a -> Array a

-- Fixed-width integers.  Every extern in this group is internal, so the group
-- has no section of its own in the reference.  `U8`, `U16` and `U32` share `Int`'s tagged word; only the static type
-- differs, and a value is always held in `0 .. 2^n - 1`.  These are the
-- kernel conversions the `u8`/`u16`/`u32` modules build their surface on.
-- The truncating forms keep the low `n` bits; the `ToInt` forms are the
-- identity on the word.  Restricted to the standard library and to modules
-- compiled with `--allow-internal`.

-- | The low eight bits of an `Int`, as a `U8`.
extern u8Truncate : Int -> U8

-- | A `U8` as an `Int`.
extern u8ToInt : U8 -> Int

-- | The low sixteen bits of an `Int`, as a `U16`.
extern u16Truncate : Int -> U16

-- | A `U16` as an `Int`.
extern u16ToInt : U16 -> Int

-- | The low thirty-two bits of an `Int`, as a `U32`.
extern u32Truncate : Int -> U32

-- | A `U32` as an `Int`.
extern u32ToInt : U32 -> Int

-- The `Int` bit primitives again, under names a module can still reach after
-- it defines its own `bitAnd`, `shiftLeft` and the rest (the `u8`, `u16` and
-- `u32` modules do).  Each is the primitive above it in this file, exactly.
-- Restricted like the conversions.

-- | The bitwise and, reachable from a module whose own `bitAnd` shadows the prelude's.
extern intBitAnd : Int -> Int -> Int

-- | The bitwise or, reachable from a module whose own `bitOr` shadows the prelude's.
extern intBitOr : Int -> Int -> Int

-- | The bitwise exclusive or, reachable from a module whose own `bitXor` shadows the prelude's.
extern intBitXor : Int -> Int -> Int

-- | The bitwise complement, reachable from a module whose own `bitNot` shadows
-- the prelude's.
extern intBitNot : Int -> Int

-- | A left shift, reachable from a module whose own `shiftLeft` shadows the
-- prelude's.
extern intShiftLeft : Int -> Int -> Int

-- | An arithmetic right shift, reachable from a module whose own `shiftRight`
-- shadows the prelude's.
extern intShiftRight : Int -> Int -> Int

-- `U64` is a boxed 64-bit cell, not a tagged word: `Int` holds 63 bits.  Its
-- arithmetic and comparisons are builtin operators; these are the kernels the
-- `u64` module builds the rest of its surface on.  Restricted like the
-- conversions above.

-- | An `Int` as a `U64`, modulo 2^64: a negative value is taken in two's
-- complement.
extern u64Truncate : Int -> U64

-- | The low 63 bits of a `U64`, as an `Int` (bit 62 is the sign).
extern u64TruncateToInt : U64 -> Int

-- | The bitwise and of two `U64` values.
extern u64BitAnd : U64 -> U64 -> U64

-- | The bitwise or of two `U64` values.
extern u64BitOr : U64 -> U64 -> U64

-- | The bitwise exclusive or of two `U64` values.
extern u64BitXor : U64 -> U64 -> U64

-- | A `U64` shifted left by `0` to `63` bits; any other amount gives `0`.
extern u64ShiftLeft : U64 -> Int -> U64

-- | A `U64` shifted right by `0` to `63` bits, the vacated bits zero; any
-- other amount gives `0`.
extern u64ShiftRight : U64 -> Int -> U64

-- | The high 64 bits of the 128-bit product of two `U64` values.
extern u64MulHigh : U64 -> U64 -> U64

-- The signed types.  `I32` shares `Int`'s tagged word and holds its value
-- sign-extended, `-2^31 .. 2^31 - 1`; `I64` is a boxed 64-bit cell like `U64`,
-- read in two's complement.  Their arithmetic and comparisons are builtin
-- operators; these are the kernels the `i32` and `i64` modules build the rest of
-- their surface on.  Restricted like the conversions above.

-- | The low thirty-two bits of an `Int`, read in two's complement, as an `I32`.
extern i32Truncate : Int -> I32

-- | An `I32` as an `Int`.
extern i32ToInt : I32 -> Int

-- | A `U64`'s 64 bits read in two's complement, as an `I64`.
extern i64FromBits : U64 -> I64

-- | An `I64`'s two's complement bits, as a `U64`.
extern i64ToBits : I64 -> U64

-- # Byte blocks

-- `ByteBlock` is a mutable buffer holding one byte per element, so a block of
-- `n` bytes occupies `n` bytes rather than `n` machine words.  Elements are
-- read and written as `Int` in the range 0 to 255; a written value outside
-- that range keeps only its low eight bits.
--
-- This is a kernel, not a public collection: there is no bounds checking and
-- no ordering, equality, or rendering surface here.  The unsafe variants are
-- restricted to the standard library and to modules compiled with
-- `--allow-internal`.

-- | A new block of the given number of zero bytes. A negative number panics.
extern byteBlockMake : Int -> ByteBlock

-- | The number of bytes.
extern byteBlockLength : ByteBlock -> Int

-- | The byte at an index, with no bounds check. For library internals that
-- have already checked the index.
extern byteBlockGetUnsafe : Int -> ByteBlock -> Int

-- | Replaces the byte at an index with the low eight bits of a value, with no
-- bounds check. For library internals that have already checked the index.
extern byteBlockSetUnsafe : Int -> Int -> ByteBlock -> Unit

-- | A new block holding the given number of leading bytes, with no bounds
-- check. This is
-- how a finished builder is frozen: the result shares nothing with its
-- source, so later writes to the source do not reach it.
extern byteBlockCopyUnsafe : Int -> ByteBlock -> ByteBlock

-- | Copies `len` bytes from a source block at an offset into a destination
-- block at an offset, with no bounds check. The two blocks may be the same
-- one and the regions may overlap; the source bytes are read as they were
-- before any of them was written.
extern byteBlockBlit : ByteBlock -> Int -> ByteBlock -> Int -> Int -> Unit

-- | A new block holding the low eight bits of each element of an array.
extern byteBlockFromIntArray : Array Int -> ByteBlock

-- | A new array holding each byte as an `Int` in the range 0 to 255.
extern byteBlockToIntArray : ByteBlock -> Array Int

-- | A new block holding the UTF-8 encoding of a string.
extern byteBlockFromString : String -> ByteBlock

-- | A new string whose UTF-8 backing is the block's bytes. The inverse of
-- `byteBlockFromString`. Like `stringFromUtf8Bytes`, valid UTF-8 is copied
-- verbatim and each ill-formed sequence becomes one U+FFFD per maximal
-- subpart. Restricted to the standard library and to modules compiled with
-- `--allow-internal`.
extern byteBlockToString : ByteBlock -> String

-- | The 32-byte SHA-256 digest (FIPS 180-4) of the whole block, in a new
-- block. Restricted to the standard library and to modules compiled with
-- `--allow-internal`; `crypto.sha256.digest` is the public form.
extern sha256Native : ByteBlock -> ByteBlock

-- | Writes the block's bytes to stdout as-is, with no bounds check and no
-- encoding assumption: unlike `putStr`, the bytes are not required to be
-- valid UTF-8 and are written byte-for-byte. Under `medaka test`'s
-- interpreter, which captures a program's output as a string, bytes that are
-- not UTF-8 are captured as U+FFFD. Restricted to the standard library and to
-- modules compiled with `--allow-internal`.
extern byteBlockWriteStdout : ByteBlock -> <Stdout> Unit

-- | Writes the block's bytes to standard error as-is, with no bounds check and
-- no encoding assumption: unlike `ePutStr`, the bytes are not required to be
-- valid UTF-8 and are written byte-for-byte. Text waiting in the standard
-- output buffer is written first, as `ePutStr` does it. Restricted to the
-- standard library and to modules compiled with `--allow-internal`.
extern byteBlockWriteStderr : ByteBlock -> <Stderr> Unit

-- # Strings

-- String is a sequence of Unicode codepoints, UTF-8 backed; Char is one
-- codepoint.  The bridge to Array Char + the few codepoint-aware perf
-- externs below are the minimal host surface; the bulk of stdlib/string.mdk
-- is written in Medaka on top.

-- | The codepoints of a string.
extern stringToChars : String -> Array Char

-- | A string built from an array of characters.
extern stringFromChars : Array Char -> String

-- A String is always well-formed UTF-8.  Decoding copies valid UTF-8
-- verbatim and substitutes U+FFFD for each maximal ill-formed subpart, as
-- `bytes.decodeUtf8Lossy` does, so `fromUtf8 (toUtf8 s) == s` for every `s`.

-- | The UTF-8 encoding of a string, one byte (`0` to `255`) per element.
extern stringToUtf8Bytes : String -> Array Int

-- | The string encoded by an array of UTF-8 bytes. Only the low eight bits
-- of each element are used, and each ill-formed sequence becomes one U+FFFD
-- per maximal subpart.
extern stringFromUtf8Bytes : Array Int -> String

-- | A one-character string.
export
extern charToStr : Char -> String

{- | A character's codepoint.

   > charCode 'a'
   97 -}
extern charCode : Char -> Int

{- | The character with a codepoint, or `None` when the codepoint is not a
   Unicode scalar value.

   > charFromCode 233
   Some 'é'
   > charFromCode 0xD800
   None -}
export
extern charFromCode : Int -> Option Char

{- | The number of codepoints in a string.

   > (stringLength "café", stringByteLength "café")
   (4, 5) -}
export
extern stringLength : String -> Int

-- | The number of UTF-8 bytes in a string.
export
extern stringByteLength : String -> Int

{- | The characters at positions `[lo, hi)`, clamped to the string.

   > stringSlice 1 3 "hello"
   "el"
   > stringSlice 3 99 "hello"
   "lo" -}
export
extern stringSlice : Int -> Int -> String -> String

-- The codepoint starting at a byte offset, packed as `codepoint * 8 + width`
-- (width in bytes), or `0` for an offset outside the string. An offset inside
-- it must be on a codepoint boundary: another one yields a plausible wrong Int.
-- Internal primitive for `string.mdk`.
extern stringCodepointAtByte : String -> Int -> Int

-- The bytes `[lo, hi)` of a string. Panics unless both offsets are in range,
-- ordered, and on codepoint boundaries. Internal primitive for `string.mdk`.
extern stringSliceBytes : Int -> Int -> String -> String

{- | The strings joined end to end.

   > stringConcat ["a", "b", "c"]
   "abc" -}
extern stringConcat : List String -> String

{- | The position of the first occurrence of the first string in the second,
   or `None`.

   > stringIndexOf "l" "hello"
   Some 2 -}
extern stringIndexOf : String -> String -> Option Int

-- | Whether the second string begins with the first.
export
extern stringStartsWith : String -> String -> Bool

-- | Whether the second string ends with the first.
export
extern stringEndsWith : String -> String -> Bool

-- | The number of non-overlapping occurrences of the first string in the
-- second; `0` for an empty needle.
export
extern stringCountOccurrences : String -> String -> Int

-- The byte offset of the first occurrence of the first string in the second
-- at or after a byte offset, or -1. An empty needle is found at the offset.
-- An offset outside [0, byte length] gives -1. Internal primitive for
-- `string.mdk`.
extern stringFindBytesFrom : String -> String -> Int -> Int

-- | The position of the last occurrence of the first string in the second,
-- or `None`. Occurrences may overlap; an empty needle is at the end.
export
extern stringLastIndexOf : String -> String -> Option Int

{- | The integer written in decimal in the string, with an optional leading
   `-` or `+`, or `None` for an empty or non-numeric string or a value outside
   the `Int` range.

   > (stringToInt "42", stringToInt "4x")
   (Some 42, None) -}
export
extern stringToInt : String -> Option Int

-- | The strings joined with the first between each adjacent pair.
export
extern stringJoin : String -> List String -> String

{- | The string with its codepoints in reverse order.

   > stringReverse "stop"
   "pots" -}
export
extern stringReverse : String -> String

-- | The ordering of two strings, by codepoint.
extern stringCompare : String -> String -> Ordering

{- | The float written in a string, or `None`.

   > (stringToFloat "2.5", stringToFloat "two")
   (Some 2.5, None) -}
extern stringToFloat : String -> Option Float

-- # Characters

-- ASCII-only: plain 'a'..'z'/'A'..'Z' byte tests in runtime/medaka_rt.c, no
-- Unicode character database.  A non-ASCII byte (UTF-8 lead/continuation,
-- >= 0x80) passes through every one of these unchanged: charToUpper/
-- charToLower are Char -> Char and are the identity outside 'a'..'z'/
-- 'A'..'Z'; stringToUpper/stringToLower are the same byte-wise ASCII map
-- over a String (not full Unicode case folding, and no 1 -> N expansion).

-- | Whether a character is an ASCII letter.
extern charIsAlpha : Char -> Bool

-- | Whether a character is ASCII whitespace.
extern charIsSpace : Char -> Bool

-- | Whether a character is an ASCII uppercase letter.
extern charIsUpper : Char -> Bool

-- | Whether a character is an ASCII lowercase letter.
extern charIsLower : Char -> Bool

{- | Whether a character is ASCII and in a Unicode punctuation category. The
   ASCII symbols `$`, `+`, `<`, `=`, `>`, `^`, `|`, `~` and the backtick
   are not, and no non-ASCII character is; `char.isPunctAscii` accepts all
   32 ASCII punctuation characters. -}
extern charIsPunct : Char -> Bool

-- | An ASCII letter in uppercase. Any other character is unchanged.
extern charToUpper : Char -> Char

-- | An ASCII letter in lowercase. Any other character is unchanged.
extern charToLower : Char -> Char

-- | A string with every ASCII letter in uppercase.
extern stringToUpper : String -> String

-- | A string with every ASCII letter in lowercase.
extern stringToLower : String -> String

-- # Child processes

-- | The primitive behind `process.submit`, internal to the library: its
-- third argument is the child's working directory as a path, and the launch
-- says whether it could be entered, which `process` lets a program learn only
-- of a directory it holds as a `process.WorkDir`. The four integers choose what
-- standard input, output and error are connected to, and the process group.
-- An error is a code for the kind of failure, the host's error number, and
-- the name of the step that failed, which `process` decodes into a
-- `process.ProcessError`.
extern processSubmitRaw : (program : String) ->
  List String ->
  String ->
  List (String, String) ->
  Int ->
  Int ->
  Int ->
  Int ->
  <Exec program> Result (Int, Int, String) (LaunchTicket program)

-- | The primitive behind `process.start`, with the arguments of
-- `processSubmitRaw`. An error also carries a ticket when a child may still
-- exist.
extern processStartRaw : (program : String) ->
  List String ->
  String ->
  List (String, String) ->
  Int ->
  Int ->
  Int ->
  Int ->
  <Exec program> Result (Int, Int, String, Option (LaunchTicket program)) (Process program)

-- | The primitive behind `process.retryStart`.
extern processRetryStartRaw : LaunchTicket p ->
  <Exec p> Result (Int, Int, String, Option (LaunchTicket p)) (Process p)

-- | The primitive behind `process.checkStart`. The result is a code for
-- where the launch stands, the process when it has started, and the error
-- when it has failed.
extern processCheckStartRaw : LaunchTicket p ->
  <Exec p> Result (Int, Int, String) (Int, Option (Process p), Option (Int, Int, String))

-- | The primitive behind `process.abortStart`, with the result of
-- `processCheckStartRaw`.
extern processAbortStartRaw : LaunchTicket p ->
  <Exec p> Result (Int, Int, String) (Int, Option (Process p), Option (Int, Int, String))

-- | The primitive behind `process.pollExit`. An exit is a code for how the
-- child ended, its exit code or signal number, and whether it left a core
-- dump.
extern processPollExitRaw : Process p ->
  <Exec p> Result (Int, Int, String) (Option (Int, Int, Bool))

-- | The primitive behind `process.closeStdin`.
extern processCloseStdinRaw : Process p ->
  <Exec p> Result (Int, Int, String) Unit

-- | The primitive behind `process.dispose`.
extern processDisposeRaw : Process p -> <Exec p> Result (Int, Int, String) Unit

-- | The primitive behind `process.signal`: `0` asks the child to exit and
-- `1` kills it.
extern processSignalRaw : Process p ->
  Int ->
  <Exec p> Result (Int, Int, String) Unit

-- | The primitive behind `process.tryRead`: the stream, `1` for standard
-- output or `2` for standard error, then the most bytes to read.
extern processTryReadRaw : Process p ->
  Int ->
  Int ->
  <Exec p> Result (Int, Int, String) (Option ByteBlock)

-- | The primitive behind `process.tryWrite`: the bytes, then the offset to
-- start at and the number of bytes to write.
extern processTryWriteRaw : Process p ->
  ByteBlock ->
  Int ->
  Int ->
  <Exec p> Result (Int, Int, String) (Option Int)

-- | The primitive behind `process.streamFd` and `process.exitFd`.
extern processStreamFdRaw : Process p ->
  Int ->
  <Exec p> Result (Int, Int, String) Int

-- | The primitive behind `process.pid`.
extern processPidRaw : Process p -> <Exec p> Result (Int, Int, String) Int

-- # Terminals

-- Internal, and with no label: the module term charges the label of the stream
-- it asks about.

-- | Whether a descriptor is connected to a terminal.
extern isTerminalFd : Int -> Bool

-- | The width in character cells of the terminal a descriptor is connected to,
-- or 0 when there is none or it does not know its size.
extern terminalWidthFd : Int -> Int

-- | The height in character cells, as `terminalWidthFd` answers the width.
extern terminalHeightFd : Int -> Int

-- # Standard streams as a channel

-- `stdioOpenRaw` is the only producer and `stdioReleaseRaw` ends it. Err
-- payloads are (kind, errno, message); kinds are listed in
-- `runtime/medaka_stdio.h`.
{- | The program's standard input and output, held open as a byte channel.
   `stdio_async.Stdio` wraps one, and that module is the form to use. -}
export extern data StdioToken

-- | The primitive behind `stdio_async.open`. An error is a code for the kind
-- of failure, the host's error number, and a fixed label naming the step that
-- failed, not the host's message. The row lists `Stderr` because text printed
-- while the channel is open goes to standard error, and `Signal` because the
-- signals that ask a program to end are held back until it is released.
extern stdioOpenRaw : Unit ->
  <Signal, Stderr, Stdin, Stdout> Result (Int, Int, String) StdioToken

-- | Reads up to the given number of bytes from the channel without waiting.
-- `None` means nothing is available yet, and an empty block is end of input.
extern stdioTryReadRaw : StdioToken ->
  Int ->
  <Stdin> Result (Int, Int, String) (Option ByteBlock)

-- | Writes bytes of a block to the channel without waiting: the block, the
-- offset to start at, and the number of bytes. `None` means the output is
-- full, and otherwise the result is the number of bytes written.
extern stdioTryWriteRaw : StdioToken ->
  ByteBlock ->
  Int ->
  Int ->
  <Stdout> Result (Int, Int, String) (Option Int)

-- | The descriptor number of one side of the channel, `0` for input and `1`
-- for output, for waiting with `async.waitRead` and `async.waitWrite`.
extern stdioFdRaw : StdioToken ->
  Int ->
  <Stdin, Stdout> Result (Int, Int, String) Int

-- | The primitive behind `stdio_async.release`.
extern stdioReleaseRaw : StdioToken ->
  <Stdin, Stdout> Result (Int, Int, String) Unit
# DESUGAR
(DExtern false "putStr" (TyFun (TyCon "String") (TyEffect ("Stdout") None (TyCon "Unit"))))
(DExtern true "putStrLn" (TyFun (TyCon "String") (TyEffect ("Stdout") None (TyCon "Unit"))))
(DExtern false "ePutStr" (TyFun (TyCon "String") (TyEffect ("Stderr") None (TyCon "Unit"))))
(DExtern true "ePutStrLn" (TyFun (TyCon "String") (TyEffect ("Stderr") None (TyCon "Unit"))))
(DExtern false "flushStdout" (TyFun (TyCon "Unit") (TyEffect ("Stdout") None (TyCon "Unit"))))
(DExtern false "readLine" (TyFun (TyCon "Unit") (TyEffect ("Stdin") None (TyCon "String"))))
(DExtern false "readLineOpt" (TyFun (TyCon "Unit") (TyEffect ("Stdin") None (TyApp (TyCon "Option") (TyCon "String")))))
(DExtern false "readAll" (TyFun (TyCon "Unit") (TyEffect ("Stdin") None (TyCon "String"))))
(DExtern false "readAllBytes" (TyFun (TyCon "Unit") (TyEffect ("Stdin") None (TyApp (TyCon "Array") (TyCon "Int")))))
(DExtern false "readExactly" (TyFun (TyCon "Int") (TyEffect ("Stdin") None (TyApp (TyCon "Option") (TyCon "String")))))
(DExtern true "Ref" (TyFun (TyVar "a") (TyApp (TyCon "Ref") (TyVar "a"))))
(DExtern false "setRef" (TyFun (TyApp (TyCon "Ref") (TyVar "a")) (TyFun (TyVar "a") (TyCon "Unit"))))
(DExtern false "$setRef" (TyFun (TyApp (TyCon "Ref") (TyVar "a")) (TyFun (TyVar "a") (TyCon "Unit"))))
(DExtern false "fileOpenReadRaw" (TyFun (TyNamed "path" (TyCon "String")) (TyEffect ((atom "FileRead" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyTuple (TyCon "Int") (TyCon "String"))) (TyCon "Int")))))
(DExtern false "fileOpenWriteRaw" (TyFun (TyNamed "path" (TyCon "String")) (TyEffect ((atom "FileWrite" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyTuple (TyCon "Int") (TyCon "String"))) (TyCon "Int")))))
(DExtern false "fileOpenAppendRaw" (TyFun (TyNamed "path" (TyCon "String")) (TyEffect ((atom "FileWrite" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyTuple (TyCon "Int") (TyCon "String"))) (TyCon "Int")))))
(DExtern false "fileReadRaw" (TyFun (TyNamed "path" (TyCon "String")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyEffect ((atom "FileRead" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyTuple (TyCon "Int") (TyCon "String"))) (TyApp (TyCon "Array") (TyCon "Int"))))))))
(DExtern false "fileWriteRaw" (TyFun (TyNamed "path" (TyCon "String")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyEffect ((atom "FileWrite" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyTuple (TyCon "Int") (TyCon "String"))) (TyCon "Unit")))))))
(DExtern false "fileWriteBlockRaw" (TyFun (TyNamed "path" (TyCon "String")) (TyFun (TyCon "Int") (TyFun (TyCon "ByteBlock") (TyEffect ((atom "FileWrite" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyTuple (TyCon "Int") (TyCon "String"))) (TyCon "Unit")))))))
(DExtern false "fileSeekReadRaw" (TyFun (TyNamed "path" (TyCon "String")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyEffect ((atom "FileRead" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyTuple (TyCon "Int") (TyCon "String"))) (TyCon "Unit")))))))
(DExtern false "fileSeekWriteRaw" (TyFun (TyNamed "path" (TyCon "String")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyEffect ((atom "FileWrite" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyTuple (TyCon "Int") (TyCon "String"))) (TyCon "Unit")))))))
(DExtern false "fileCloseReadRaw" (TyFun (TyNamed "path" (TyCon "String")) (TyFun (TyCon "Int") (TyEffect ((atom "FileRead" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyTuple (TyCon "Int") (TyCon "String"))) (TyCon "Unit"))))))
(DExtern false "fileCloseWriteRaw" (TyFun (TyNamed "path" (TyCon "String")) (TyFun (TyCon "Int") (TyEffect ((atom "FileWrite" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyTuple (TyCon "Int") (TyCon "String"))) (TyCon "Unit"))))))
(DExtern false "readFile" (TyFun (TyNamed "path" (TyCon "String")) (TyEffect ((atom "FileRead" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DExtern false "copyFileRaw" (TyFun (TyNamed "src" (TyCon "String")) (TyFun (TyNamed "dst" (TyCon "String")) (TyEffect ((atom "FileRead" (name "src")) (atom "FileWrite" (name "dst"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))))
(DExtern false "readFileBytes" (TyFun (TyNamed "path" (TyCon "String")) (TyEffect ((atom "FileRead" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Array") (TyCon "Int"))))))
(DExtern false "readFileStartRaw" (TyFun (TyNamed "path" (TyCon "String")) (TyEffect ((atom "FileRead" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Option") (TyApp (TyApp (TyCon "FileReadJob") (TyVar "path")) (TyCon "String")))))))
(DExtern false "readFileBlockStartRaw" (TyFun (TyNamed "path" (TyCon "String")) (TyEffect ((atom "FileRead" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Option") (TyApp (TyApp (TyCon "FileReadJob") (TyVar "path")) (TyCon "ByteBlock")))))))
(DExtern false "readJobTakeRaw" (TyFun (TyApp (TyApp (TyCon "FileReadJob") (TyVar "p")) (TyVar "a")) (TyEffect ((atom "FileRead" (name "p"))) None (TyApp (TyCon "Option") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyVar "a"))))))
(DExtern false "readJobCancelRaw" (TyFun (TyApp (TyApp (TyCon "FileReadJob") (TyVar "p")) (TyVar "a")) (TyEffect ((atom "FileRead" (name "p"))) None (TyCon "Bool"))))
(DExtern false "readJobWaitRaw" (TyFun (TyApp (TyApp (TyCon "FileReadJob") (TyVar "p")) (TyVar "a")) (TyCon "Int")))
(DExtern false "poolRoomWaitRaw" (TyFun (TyCon "Unit") (TyCon "Int")))
(DExtern false "writeFile" (TyFun (TyNamed "path" (TyCon "String")) (TyFun (TyCon "String") (TyEffect ((atom "FileWrite" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))))
(DExtern false "writeFileBytes" (TyFun (TyNamed "path" (TyCon "String")) (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyEffect ((atom "FileWrite" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))))
(DExtern false "writeFileMode" (TyFun (TyNamed "path" (TyCon "String")) (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyEffect ((atom "FileWrite" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))))
(DExtern false "appendFile" (TyFun (TyNamed "path" (TyCon "String")) (TyFun (TyCon "String") (TyEffect ((atom "FileWrite" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))))
(DExtern false "appendFileExceptStdout" (TyFun (TyNamed "path" (TyCon "String")) (TyFun (TyCon "String") (TyEffect ((atom "FileWrite" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))))
(DExtern false "fileExists" (TyFun (TyNamed "path" (TyCon "String")) (TyEffect ((atom "FileRead" (name "path"))) None (TyCon "Bool"))))
(DExtern false "pathEntryExists" (TyFun (TyNamed "path" (TyCon "String")) (TyEffect ((atom "FileRead" (name "path"))) None (TyCon "Bool"))))
(DExtern false "fileMode" (TyFun (TyNamed "path" (TyCon "String")) (TyEffect ((atom "FileRead" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Int")))))
(DExtern false "canonicalizePath" (TyFun (TyNamed "path" (TyCon "String")) (TyEffect ((atom "FileRead" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DExtern false "listDir" (TyFun (TyNamed "path" (TyCon "String")) (TyEffect ((atom "FileRead" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DExtern false "createPrivateEntryRaw" (TyFun (TyNamed "path" (TyCon "String")) (TyFun (TyCon "Bool") (TyEffect ((atom "FileWrite" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Bool"))))))
(DExtern false "makeDir" (TyFun (TyNamed "path" (TyCon "String")) (TyEffect ((atom "FileWrite" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))
(DExtern false "removeFile" (TyFun (TyNamed "path" (TyCon "String")) (TyEffect ((atom "FileWrite" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))
(DExtern false "rename" (TyFun (TyNamed "src" (TyCon "String")) (TyFun (TyNamed "dst" (TyCon "String")) (TyEffect ((atom "FileWrite" (name "src")) (atom "FileWrite" (name "dst"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))))
(DExtern false "renameLink" (TyFun (TyNamed "src" (TyCon "String")) (TyFun (TyNamed "dst" (TyCon "String")) (TyEffect ((atom "FileWrite" (name "src")) (atom "FileWrite" (name "dst")) "FileLink") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))))
(DExtern false "fsync" (TyFun (TyNamed "path" (TyCon "String")) (TyEffect ((atom "FileWrite" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))
(DExtern false "removeDir" (TyFun (TyNamed "path" (TyCon "String")) (TyEffect ((atom "FileWrite" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))
(DExtern false "statFile" (TyFun (TyNamed "path" (TyCon "String")) (TyEffect ((atom "FileRead" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "Int") (TyCon "Bool") (TyCon "Bool") (TyCon "Float"))))))
(DExtern false "isSymlink" (TyFun (TyNamed "path" (TyCon "String")) (TyEffect ((atom "FileRead" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Bool")))))
(DExtern false "setFileMode" (TyFun (TyNamed "path" (TyCon "String")) (TyFun (TyCon "Int") (TyEffect ((atom "FileWrite" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))))
(DExtern false "makeTempDir" (TyFun (TyNamed "prefix" (TyCon "String")) (TyEffect ("FileWrite") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DExtern false "readLink" (TyFun (TyNamed "path" (TyCon "String")) (TyEffect ((atom "FileRead" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DExtern false "createSymlink" (TyFun (TyNamed "target" (TyCon "String")) (TyFun (TyNamed "path" (TyCon "String")) (TyEffect ((atom "FileWrite" (name "path")) "FileLink") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))))
(DExtern false "setModifiedTime" (TyFun (TyNamed "path" (TyCon "String")) (TyFun (TyCon "Float") (TyEffect ((atom "FileWrite" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))))
(DExtern true "args" (TyFun (TyCon "Unit") (TyApp (TyCon "List") (TyCon "String"))))
(DExtern false "getEnv" (TyFun (TyNamed "name" (TyCon "String")) (TyEffect ((atom "Env" (name "name"))) None (TyApp (TyCon "Option") (TyCon "String")))))
(DExtern false "executablePath" (TyFun (TyCon "Unit") (TyEffect ("Env") None (TyCon "String"))))
(DExtern false "currentDir" (TyFun (TyCon "Unit") (TyEffect ("Env") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DExtern false "environment" (TyFun (TyCon "Unit") (TyEffect ("Env") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))
(DExtern false "buildTarget" (TyFun (TyCon "Unit") (TyCon "String")))
(DExtern false "processIdRaw" (TyFun (TyCon "Unit") (TyEffect ("Env") None (TyCon "Int"))))
(DExtern false "hostNameRaw" (TyFun (TyCon "Unit") (TyEffect ("Env") None (TyCon "String"))))
(DExtern false "cpuCountRaw" (TyFun (TyCon "Unit") (TyEffect ("Env") None (TyCon "Int"))))
(DExtern false "buildFingerprint" (TyFun (TyCon "Unit") (TyCon "String")))
(DExtern false "buildCommit" (TyFun (TyCon "Unit") (TyCon "String")))
(DExtern false "buildDate" (TyFun (TyCon "Unit") (TyCon "String")))
(DExtern false "runCommand" (TyFun (TyNamed "program" (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ((atom "Exec" (name "program"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "Int") (TyCon "String") (TyCon "String")))))))
(DExtern false "runCommandBatch" (TyFun (TyNamed "program" (TyCon "String")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "String"))) (TyEffect ((atom "Exec" (name "program"))) None (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "Int") (TyCon "String") (TyCon "String")))))))))
(DExtern false "exit" (TyFun (TyCon "Int") (TyVar "a")))
(DExtern false "panic" (TyFun (TyCon "String") (TyVar "a")))
(DExtern false "indexError" (TyFun (TyCon "String") (TyVar "a")))
(DExtern false "indexErrorAt" (TyFun (TyCon "Int") (TyVar "a")))
(DExtern false "indexErrorAtSite" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyVar "a"))))
(DExtern false "panicAt" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyVar "a"))))
(DExtern false "sliceError" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyVar "a"))))
(DExtern false "stashRunStdout" (TyFun (TyCon "String") (TyCon "Unit")))
(DExtern false "enableRunStdoutFlush" (TyFun (TyCon "Unit") (TyCon "Unit")))
(DExtern false "vmLoadObject" (TyFun (TyCon "ByteBlock") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("Clock" "Env" "Exec" "FileLink" "FileRead" "FileWrite" "Net" "Rand" "Signal" "Stderr" "Stdin" "Stdout") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "VmProgram"))))))
(DExtern false "vmPackageInterface" (TyFun (TyCon "Unit") (TyEffect ("Clock" "Env" "Exec" "FileLink" "FileRead" "FileWrite" "Net" "Rand" "Signal" "Stderr" "Stdin" "Stdout") None (TyApp (TyCon "Option") (TyCon "String")))))
(DExtern false "vmRunInt" (TyFun (TyCon "VmProgram") (TyFun (TyCon "Int") (TyEffect ("Clock" "Env" "Exec" "FileLink" "FileRead" "FileWrite" "Net" "Rand" "Signal" "Stderr" "Stdin" "Stdout") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Int"))))))
(DExtern false "vmRunScalar" (TyFun (TyCon "VmProgram") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyEffect ("Clock" "Env" "Exec" "FileLink" "FileRead" "FileWrite" "Net" "Rand" "Signal" "Stderr" "Stdin" "Stdout") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))))
(DExtern false "vmOpenSession" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("Clock" "Env" "Exec" "FileLink" "FileRead" "FileWrite" "Net" "Rand" "Signal" "Stderr" "Stdin" "Stdout") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "VmSession")))))
(DExtern false "vmLoadInput" (TyFun (TyCon "VmSession") (TyFun (TyCon "ByteBlock") (TyFun (TyApp (TyCon "Array") (TyTuple (TyCon "String") (TyCon "String") (TyCon "VmValue"))) (TyEffect ("Clock" "Env" "Exec" "FileLink" "FileRead" "FileWrite" "Net" "Rand" "Signal" "Stderr" "Stdin" "Stdout") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "VmProgram")))))))
(DExtern false "vmRunValue" (TyFun (TyCon "VmProgram") (TyFun (TyCon "Int") (TyEffect ("Clock" "Env" "Exec" "FileLink" "FileRead" "FileWrite" "Net" "Rand" "Signal" "Stderr" "Stdin" "Stdout") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "VmValue"))))))
(DExtern false "vmReadBinding" (TyFun (TyCon "VmProgram") (TyFun (TyCon "Int") (TyEffect ("Clock" "Env" "Exec" "FileLink" "FileRead" "FileWrite" "Net" "Rand" "Signal" "Stderr" "Stdin" "Stdout") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "VmValue"))))))
(DExtern false "vmValueScalar" (TyFun (TyCon "VmValue") (TyFun (TyCon "Int") (TyEffect ("Clock" "Env" "Exec" "FileLink" "FileRead" "FileWrite" "Net" "Rand" "Signal" "Stderr" "Stdin" "Stdout") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))
(DExtern false "vmExecuteReported" (TyFun (TyCon "ByteBlock") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Array") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("Clock" "Env" "Exec" "FileLink" "FileRead" "FileWrite" "Net" "Rand" "Signal" "Stderr" "Stdin" "Stdout") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))))))))
(DExtern false "setAbortReport" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Unit"))))
(DExtern false "$fallthrough" (TyFun (TyCon "Unit") (TyVar "a")))
(DExtern false "assertSnapshot" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("Clock" "Env" "Exec" "FileLink" "FileRead" "FileWrite" "Net" "Rand" "Signal" "Stderr" "Stdin" "Stdout") None (TyCon "Unit")))))
(DExtern false "netResolve" (TyFun (TyNamed "host" (TyCon "String")) (TyEffect ((atom "Net" (name "host"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DExtern false "netTcpConnect" (TyFun (TyNamed "host" (TyCon "String")) (TyFun (TyCon "Int") (TyEffect ((atom "Net" (name "host"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Socket") (TyVar "host")))))))
(DExtern false "netTcpListen" (TyFun (TyNamed "host" (TyCon "String")) (TyFun (TyCon "Int") (TyEffect ((atom "Net" (name "host"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "ListenSocket") (TyVar "host")))))))
(DExtern false "netListenPort" (TyFun (TyApp (TyCon "ListenSocket") (TyVar "a")) (TyEffect ((atom "Net" (name "a"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Int")))))
(DExtern false "netTcpAccept" (TyFun (TyApp (TyCon "ListenSocket") (TyVar "a")) (TyEffect ((atom "Net" (name "a"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Socket") (TyVar "a"))))))
(DExtern false "netSend" (TyFun (TyApp (TyCon "Socket") (TyVar "h")) (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyEffect ((atom "Net" (name "h"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Int"))))))
(DExtern false "netSendFrom" (TyFun (TyApp (TyCon "Socket") (TyVar "h")) (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Int") (TyEffect ((atom "Net" (name "h"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Int")))))))
(DExtern false "netRecv" (TyFun (TyApp (TyCon "Socket") (TyVar "h")) (TyFun (TyCon "Int") (TyEffect ((atom "Net" (name "h"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Array") (TyCon "Int")))))))
(DExtern false "netShutdown" (TyFun (TyApp (TyCon "Socket") (TyVar "h")) (TyFun (TyCon "Int") (TyEffect ((atom "Net" (name "h"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))))
(DExtern false "netClose" (TyFun (TyApp (TyCon "Socket") (TyVar "h")) (TyEffect ((atom "Net" (name "h"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))
(DExtern false "netCloseListener" (TyFun (TyApp (TyCon "ListenSocket") (TyVar "a")) (TyEffect ((atom "Net" (name "a"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))
(DExtern false "netSetTimeout" (TyFun (TyApp (TyCon "Socket") (TyVar "h")) (TyFun (TyCon "Int") (TyEffect ((atom "Net" (name "h"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))))
(DExtern false "socketFd" (TyFun (TyApp (TyCon "Socket") (TyVar "h")) (TyCon "Int")))
(DExtern false "listenSocketFd" (TyFun (TyApp (TyCon "ListenSocket") (TyVar "a")) (TyCon "Int")))
(DExtern false "signalWatchRaw" (TyFun (TyCon "Int") (TyEffect ("Signal") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Int")))))
(DExtern false "signalPendingRaw" (TyFun (TyCon "Int") (TyFun (TyCon "Bool") (TyEffect ("Signal") None (TyCon "Int")))))
(DExtern false "signalUnwatchRaw" (TyFun (TyCon "Int") (TyEffect ("Signal") None (TyCon "Unit"))))
(DExtern false "ioPoll" (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Int") (TyEffect ("Clock") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Array") (TyCon "Int"))))))))
(DExtern false "ioWatch" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Int") (TyEffect ("Clock") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Array") (TyCon "Int"))))))))
(DExtern false "ioWatchEnd" (TyFun (TyCon "Int") (TyEffect ("Clock") None (TyCon "Unit"))))
(DExtern false "netSetNonblock" (TyFun (TyApp (TyCon "Socket") (TyVar "h")) (TyFun (TyCon "Bool") (TyEffect ((atom "Net" (name "h"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))))
(DExtern false "netSetNonblockListener" (TyFun (TyApp (TyCon "ListenSocket") (TyVar "a")) (TyFun (TyCon "Bool") (TyEffect ((atom "Net" (name "a"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))))
(DExtern false "netTryAccept" (TyFun (TyApp (TyCon "ListenSocket") (TyVar "a")) (TyEffect ((atom "Net" (name "a"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Option") (TyApp (TyCon "Socket") (TyVar "a")))))))
(DExtern false "netConnectStart" (TyFun (TyNamed "host" (TyCon "String")) (TyFun (TyCon "Int") (TyEffect ((atom "Net" (name "host"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Socket") (TyVar "host")))))))
(DExtern false "netConnectCheck" (TyFun (TyApp (TyCon "Socket") (TyVar "h")) (TyEffect ((atom "Net" (name "h"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "Unit"))))))
(DExtern false "netTryRecv" (TyFun (TyApp (TyCon "Socket") (TyVar "h")) (TyFun (TyCon "Int") (TyEffect ((atom "Net" (name "h"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Option") (TyApp (TyCon "Array") (TyCon "Int"))))))))
(DExtern false "netTryRecvBytes" (TyFun (TyApp (TyCon "Socket") (TyVar "h")) (TyFun (TyCon "Int") (TyEffect ((atom "Net" (name "h"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "ByteBlock")))))))
(DExtern false "netTrySend" (TyFun (TyApp (TyCon "Socket") (TyVar "h")) (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyEffect ((atom "Net" (name "h"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "Int")))))))
(DExtern false "netTrySendFrom" (TyFun (TyApp (TyCon "Socket") (TyVar "h")) (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Int") (TyEffect ((atom "Net" (name "h"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "Int"))))))))
(DExtern false "netSendBytesFrom" (TyFun (TyApp (TyCon "Socket") (TyVar "h")) (TyFun (TyCon "ByteBlock") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyEffect ((atom "Net" (name "h"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Int"))))))))
(DExtern false "netTrySendBytesFrom" (TyFun (TyApp (TyCon "Socket") (TyVar "h")) (TyFun (TyCon "ByteBlock") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyEffect ((atom "Net" (name "h"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "Int")))))))))
(DExtern false "wallTimeSec" (TyFun (TyCon "Unit") (TyEffect ("Clock") None (TyCon "Float"))))
(DExtern false "monotonicSec" (TyFun (TyCon "Unit") (TyEffect ("Clock") None (TyCon "Float"))))
(DExtern false "sleepMs" (TyFun (TyCon "Int") (TyEffect ("Clock") None (TyCon "Unit"))))
(DExtern false "fetchText" (TyFun (TyNamed "url" (TyCon "String")) (TyEffect ((atom "Net" (name "url"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DExtern false "allocBytes" (TyFun (TyCon "Unit") (TyEffect ("Clock" "Env" "Exec" "FileLink" "FileRead" "FileWrite" "Net" "Rand" "Signal" "Stderr" "Stdin" "Stdout") None (TyCon "Float"))))
(DExtern false "regionEnter" (TyFun (TyCon "Int") (TyCon "Int")))
(DExtern false "regionLeave" (TyFun (TyCon "Int") (TyFun (TyVar "a") (TyVar "a"))))
(DExtern false "randomInt" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyEffect ("Rand") None (TyCon "Int")))))
(DExtern false "randomBool" (TyFun (TyCon "Unit") (TyEffect ("Rand") None (TyCon "Bool"))))
(DExtern false "randomFloat" (TyFun (TyCon "Unit") (TyEffect ("Rand") None (TyCon "Float"))))
(DExtern false "randomChar" (TyFun (TyCon "Unit") (TyEffect ("Rand") None (TyCon "Char"))))
(DExtern true "setSeed" (TyFun (TyCon "Int") (TyEffect ("Rand") None (TyCon "Unit"))))
(DExtern true "randomState" (TyFun (TyCon "Unit") (TyEffect ("Rand") None (TyCon "U64"))))
(DExtern true "restoreRandomState" (TyFun (TyCon "U64") (TyEffect ("Rand") None (TyCon "Unit"))))
(DExtern false "osEntropyBytes" (TyFun (TyCon "Int") (TyEffect ("Rand") None (TyApp (TyCon "Array") (TyCon "Int")))))
(DExtern false "hashInt" (TyFun (TyCon "Int") (TyCon "Int")))
(DExtern false "hashFloat" (TyFun (TyCon "Float") (TyCon "Int")))
(DExtern false "hashString" (TyFun (TyCon "String") (TyCon "Int")))
(DExtern false "hashStringHex" (TyFun (TyCon "String") (TyCon "String")))
(DExtern false "hashFile" (TyFun (TyNamed "path" (TyCon "String")) (TyEffect ((atom "FileRead" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DExtern false "hashChar" (TyFun (TyCon "Char") (TyCon "Int")))
(DExtern false "hashBool" (TyFun (TyCon "Bool") (TyCon "Int")))
(DExtern false "pi" (TyCon "Float"))
(DExtern false "e" (TyCon "Float"))
(DExtern false "intMinBound" (TyCon "Int"))
(DExtern false "intMaxBound" (TyCon "Int"))
(DExtern false "charMinBound" (TyCon "Char"))
(DExtern false "charMaxBound" (TyCon "Char"))
(DExtern true "intToFloat" (TyFun (TyCon "Int") (TyCon "Float")))
(DExtern false "floatToInt" (TyFun (TyCon "Float") (TyCon "Int")))
(DExtern false "floatRem" (TyFun (TyCon "Float") (TyFun (TyCon "Float") (TyCon "Float"))))
(DExtern false "bitAnd" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))
(DExtern false "bitOr" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))
(DExtern true "bitXor" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))
(DExtern false "shiftLeft" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))
(DExtern true "shiftRight" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))
(DExtern false "bitNot" (TyFun (TyCon "Int") (TyCon "Int")))
(DExtern false "sqrt" (TyFun (TyCon "Float") (TyCon "Float")))
(DExtern false "cbrt" (TyFun (TyCon "Float") (TyCon "Float")))
(DExtern false "exp" (TyFun (TyCon "Float") (TyCon "Float")))
(DExtern false "log" (TyFun (TyCon "Float") (TyCon "Float")))
(DExtern false "log2" (TyFun (TyCon "Float") (TyCon "Float")))
(DExtern false "log10" (TyFun (TyCon "Float") (TyCon "Float")))
(DExtern false "sin" (TyFun (TyCon "Float") (TyCon "Float")))
(DExtern false "cos" (TyFun (TyCon "Float") (TyCon "Float")))
(DExtern false "tan" (TyFun (TyCon "Float") (TyCon "Float")))
(DExtern false "asin" (TyFun (TyCon "Float") (TyCon "Float")))
(DExtern false "acos" (TyFun (TyCon "Float") (TyCon "Float")))
(DExtern false "atan" (TyFun (TyCon "Float") (TyCon "Float")))
(DExtern false "sinh" (TyFun (TyCon "Float") (TyCon "Float")))
(DExtern false "cosh" (TyFun (TyCon "Float") (TyCon "Float")))
(DExtern false "tanh" (TyFun (TyCon "Float") (TyCon "Float")))
(DExtern false "floor" (TyFun (TyCon "Float") (TyCon "Float")))
(DExtern false "ceil" (TyFun (TyCon "Float") (TyCon "Float")))
(DExtern false "round" (TyFun (TyCon "Float") (TyCon "Float")))
(DExtern false "trunc" (TyFun (TyCon "Float") (TyCon "Float")))
(DExtern false "pow" (TyFun (TyCon "Float") (TyFun (TyCon "Float") (TyCon "Float"))))
(DExtern false "atan2" (TyFun (TyCon "Float") (TyFun (TyCon "Float") (TyCon "Float"))))
(DExtern false "hypot" (TyFun (TyCon "Float") (TyFun (TyCon "Float") (TyCon "Float"))))
(DExtern false "intBitsToFloat" (TyFun (TyCon "Int") (TyCon "Float")))
(DExtern false "bytesToFloat64" (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Int") (TyCon "Float"))))
(DExtern false "floatToBytes64" (TyFun (TyCon "Float") (TyApp (TyCon "Array") (TyCon "Int"))))
(DExtern true "intToString" (TyFun (TyCon "Int") (TyCon "String")))
(DExtern false "floatToString" (TyFun (TyCon "Float") (TyCon "String")))
(DExtern false "floatToFixed" (TyFun (TyCon "Int") (TyFun (TyCon "Float") (TyCon "String"))))
(DExtern false "floatToSignificant" (TyFun (TyCon "Int") (TyFun (TyCon "Float") (TyCon "String"))))
(DExtern true "debugStringLit" (TyFun (TyCon "String") (TyCon "String")))
(DExtern false "debugCharLit" (TyFun (TyCon "Char") (TyCon "String")))
(DExtern true "arrayLength" (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyCon "Int")))
(DExtern false "arrayMake" (TyFun (TyCon "Int") (TyFun (TyVar "a") (TyApp (TyCon "Array") (TyVar "a")))))
(DExtern false "arrayMakeWith" (TyFun (TyCon "Int") (TyFun (TyFun (TyCon "Int") (TyEffect () (Some "e") (TyVar "a"))) (TyEffect () (Some "e") (TyApp (TyCon "Array") (TyVar "a"))))))
(DExtern false "arrayGetUnsafe" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyVar "a"))))
(DExtern false "arraySetUnsafe" (TyFun (TyCon "Int") (TyFun (TyVar "a") (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyCon "Unit")))))
(DExtern false "arrayCopy" (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyApp (TyCon "Array") (TyVar "a"))))
(DExtern false "arrayBlit" (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Unit")))))))
(DExtern false "arrayFill" (TyFun (TyVar "a") (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyCon "Unit"))))
(DExtern true "arrayFromList" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "Array") (TyVar "a"))))
(DExtern false "u8Truncate" (TyFun (TyCon "Int") (TyCon "U8")))
(DExtern false "u8ToInt" (TyFun (TyCon "U8") (TyCon "Int")))
(DExtern false "u16Truncate" (TyFun (TyCon "Int") (TyCon "U16")))
(DExtern false "u16ToInt" (TyFun (TyCon "U16") (TyCon "Int")))
(DExtern false "u32Truncate" (TyFun (TyCon "Int") (TyCon "U32")))
(DExtern false "u32ToInt" (TyFun (TyCon "U32") (TyCon "Int")))
(DExtern false "intBitAnd" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))
(DExtern false "intBitOr" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))
(DExtern false "intBitXor" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))
(DExtern false "intBitNot" (TyFun (TyCon "Int") (TyCon "Int")))
(DExtern false "intShiftLeft" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))
(DExtern false "intShiftRight" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))
(DExtern false "u64Truncate" (TyFun (TyCon "Int") (TyCon "U64")))
(DExtern false "u64TruncateToInt" (TyFun (TyCon "U64") (TyCon "Int")))
(DExtern false "u64BitAnd" (TyFun (TyCon "U64") (TyFun (TyCon "U64") (TyCon "U64"))))
(DExtern false "u64BitOr" (TyFun (TyCon "U64") (TyFun (TyCon "U64") (TyCon "U64"))))
(DExtern false "u64BitXor" (TyFun (TyCon "U64") (TyFun (TyCon "U64") (TyCon "U64"))))
(DExtern false "u64ShiftLeft" (TyFun (TyCon "U64") (TyFun (TyCon "Int") (TyCon "U64"))))
(DExtern false "u64ShiftRight" (TyFun (TyCon "U64") (TyFun (TyCon "Int") (TyCon "U64"))))
(DExtern false "u64MulHigh" (TyFun (TyCon "U64") (TyFun (TyCon "U64") (TyCon "U64"))))
(DExtern false "i32Truncate" (TyFun (TyCon "Int") (TyCon "I32")))
(DExtern false "i32ToInt" (TyFun (TyCon "I32") (TyCon "Int")))
(DExtern false "i64FromBits" (TyFun (TyCon "U64") (TyCon "I64")))
(DExtern false "i64ToBits" (TyFun (TyCon "I64") (TyCon "U64")))
(DExtern false "byteBlockMake" (TyFun (TyCon "Int") (TyCon "ByteBlock")))
(DExtern false "byteBlockLength" (TyFun (TyCon "ByteBlock") (TyCon "Int")))
(DExtern false "byteBlockGetUnsafe" (TyFun (TyCon "Int") (TyFun (TyCon "ByteBlock") (TyCon "Int"))))
(DExtern false "byteBlockSetUnsafe" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "ByteBlock") (TyCon "Unit")))))
(DExtern false "byteBlockCopyUnsafe" (TyFun (TyCon "Int") (TyFun (TyCon "ByteBlock") (TyCon "ByteBlock"))))
(DExtern false "byteBlockBlit" (TyFun (TyCon "ByteBlock") (TyFun (TyCon "Int") (TyFun (TyCon "ByteBlock") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Unit")))))))
(DExtern false "byteBlockFromIntArray" (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyCon "ByteBlock")))
(DExtern false "byteBlockToIntArray" (TyFun (TyCon "ByteBlock") (TyApp (TyCon "Array") (TyCon "Int"))))
(DExtern false "byteBlockFromString" (TyFun (TyCon "String") (TyCon "ByteBlock")))
(DExtern false "byteBlockToString" (TyFun (TyCon "ByteBlock") (TyCon "String")))
(DExtern false "sha256Native" (TyFun (TyCon "ByteBlock") (TyCon "ByteBlock")))
(DExtern false "byteBlockWriteStdout" (TyFun (TyCon "ByteBlock") (TyEffect ("Stdout") None (TyCon "Unit"))))
(DExtern false "byteBlockWriteStderr" (TyFun (TyCon "ByteBlock") (TyEffect ("Stderr") None (TyCon "Unit"))))
(DExtern false "stringToChars" (TyFun (TyCon "String") (TyApp (TyCon "Array") (TyCon "Char"))))
(DExtern false "stringFromChars" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyCon "String")))
(DExtern false "stringToUtf8Bytes" (TyFun (TyCon "String") (TyApp (TyCon "Array") (TyCon "Int"))))
(DExtern false "stringFromUtf8Bytes" (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyCon "String")))
(DExtern true "charToStr" (TyFun (TyCon "Char") (TyCon "String")))
(DExtern false "charCode" (TyFun (TyCon "Char") (TyCon "Int")))
(DExtern true "charFromCode" (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Char"))))
(DExtern true "stringLength" (TyFun (TyCon "String") (TyCon "Int")))
(DExtern true "stringByteLength" (TyFun (TyCon "String") (TyCon "Int")))
(DExtern true "stringSlice" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "String")))))
(DExtern false "stringCodepointAtByte" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "Int"))))
(DExtern false "stringSliceBytes" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "String")))))
(DExtern false "stringConcat" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DExtern false "stringIndexOf" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Int")))))
(DExtern true "stringStartsWith" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DExtern true "stringEndsWith" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DExtern true "stringCountOccurrences" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Int"))))
(DExtern false "stringFindBytesFrom" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "Int")))))
(DExtern true "stringLastIndexOf" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Int")))))
(DExtern true "stringToInt" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Int"))))
(DExtern true "stringJoin" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))))
(DExtern true "stringReverse" (TyFun (TyCon "String") (TyCon "String")))
(DExtern false "stringCompare" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Ordering"))))
(DExtern false "stringToFloat" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Float"))))
(DExtern false "charIsAlpha" (TyFun (TyCon "Char") (TyCon "Bool")))
(DExtern false "charIsSpace" (TyFun (TyCon "Char") (TyCon "Bool")))
(DExtern false "charIsUpper" (TyFun (TyCon "Char") (TyCon "Bool")))
(DExtern false "charIsLower" (TyFun (TyCon "Char") (TyCon "Bool")))
(DExtern false "charIsPunct" (TyFun (TyCon "Char") (TyCon "Bool")))
(DExtern false "charToUpper" (TyFun (TyCon "Char") (TyCon "Char")))
(DExtern false "charToLower" (TyFun (TyCon "Char") (TyCon "Char")))
(DExtern false "stringToUpper" (TyFun (TyCon "String") (TyCon "String")))
(DExtern false "stringToLower" (TyFun (TyCon "String") (TyCon "String")))
(DExtern false "processSubmitRaw" (TyFun (TyNamed "program" (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyEffect ((atom "Exec" (name "program"))) None (TyApp (TyApp (TyCon "Result") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "String"))) (TyApp (TyCon "LaunchTicket") (TyVar "program")))))))))))))
(DExtern false "processStartRaw" (TyFun (TyNamed "program" (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyEffect ((atom "Exec" (name "program"))) None (TyApp (TyApp (TyCon "Result") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "LaunchTicket") (TyVar "program"))))) (TyApp (TyCon "Process") (TyVar "program")))))))))))))
(DExtern false "processRetryStartRaw" (TyFun (TyApp (TyCon "LaunchTicket") (TyVar "p")) (TyEffect ((atom "Exec" (name "p"))) None (TyApp (TyApp (TyCon "Result") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "LaunchTicket") (TyVar "p"))))) (TyApp (TyCon "Process") (TyVar "p"))))))
(DExtern false "processCheckStartRaw" (TyFun (TyApp (TyCon "LaunchTicket") (TyVar "p")) (TyEffect ((atom "Exec" (name "p"))) None (TyApp (TyApp (TyCon "Result") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "String"))) (TyTuple (TyCon "Int") (TyApp (TyCon "Option") (TyApp (TyCon "Process") (TyVar "p"))) (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "String"))))))))
(DExtern false "processAbortStartRaw" (TyFun (TyApp (TyCon "LaunchTicket") (TyVar "p")) (TyEffect ((atom "Exec" (name "p"))) None (TyApp (TyApp (TyCon "Result") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "String"))) (TyTuple (TyCon "Int") (TyApp (TyCon "Option") (TyApp (TyCon "Process") (TyVar "p"))) (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "String"))))))))
(DExtern false "processPollExitRaw" (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyEffect ((atom "Exec" (name "p"))) None (TyApp (TyApp (TyCon "Result") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "String"))) (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Bool")))))))
(DExtern false "processCloseStdinRaw" (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyEffect ((atom "Exec" (name "p"))) None (TyApp (TyApp (TyCon "Result") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "String"))) (TyCon "Unit")))))
(DExtern false "processDisposeRaw" (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyEffect ((atom "Exec" (name "p"))) None (TyApp (TyApp (TyCon "Result") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "String"))) (TyCon "Unit")))))
(DExtern false "processSignalRaw" (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyFun (TyCon "Int") (TyEffect ((atom "Exec" (name "p"))) None (TyApp (TyApp (TyCon "Result") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "String"))) (TyCon "Unit"))))))
(DExtern false "processTryReadRaw" (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyEffect ((atom "Exec" (name "p"))) None (TyApp (TyApp (TyCon "Result") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "String"))) (TyApp (TyCon "Option") (TyCon "ByteBlock"))))))))
(DExtern false "processTryWriteRaw" (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyFun (TyCon "ByteBlock") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyEffect ((atom "Exec" (name "p"))) None (TyApp (TyApp (TyCon "Result") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "String"))) (TyApp (TyCon "Option") (TyCon "Int")))))))))
(DExtern false "processStreamFdRaw" (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyFun (TyCon "Int") (TyEffect ((atom "Exec" (name "p"))) None (TyApp (TyApp (TyCon "Result") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "String"))) (TyCon "Int"))))))
(DExtern false "processPidRaw" (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyEffect ((atom "Exec" (name "p"))) None (TyApp (TyApp (TyCon "Result") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "String"))) (TyCon "Int")))))
(DExtern false "isTerminalFd" (TyFun (TyCon "Int") (TyCon "Bool")))
(DExtern false "terminalWidthFd" (TyFun (TyCon "Int") (TyCon "Int")))
(DExtern false "terminalHeightFd" (TyFun (TyCon "Int") (TyCon "Int")))
(DExternData Abstract "StdioToken" ())
(DExtern false "stdioOpenRaw" (TyFun (TyCon "Unit") (TyEffect ("Signal" "Stderr" "Stdin" "Stdout") None (TyApp (TyApp (TyCon "Result") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "String"))) (TyCon "StdioToken")))))
(DExtern false "stdioTryReadRaw" (TyFun (TyCon "StdioToken") (TyFun (TyCon "Int") (TyEffect ("Stdin") None (TyApp (TyApp (TyCon "Result") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "String"))) (TyApp (TyCon "Option") (TyCon "ByteBlock")))))))
(DExtern false "stdioTryWriteRaw" (TyFun (TyCon "StdioToken") (TyFun (TyCon "ByteBlock") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyEffect ("Stdout") None (TyApp (TyApp (TyCon "Result") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "String"))) (TyApp (TyCon "Option") (TyCon "Int")))))))))
(DExtern false "stdioFdRaw" (TyFun (TyCon "StdioToken") (TyFun (TyCon "Int") (TyEffect ("Stdin" "Stdout") None (TyApp (TyApp (TyCon "Result") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "String"))) (TyCon "Int"))))))
(DExtern false "stdioReleaseRaw" (TyFun (TyCon "StdioToken") (TyEffect ("Stdin" "Stdout") None (TyApp (TyApp (TyCon "Result") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "String"))) (TyCon "Unit")))))
# MARK
(DExtern false "putStr" (TyFun (TyCon "String") (TyEffect ("Stdout") None (TyCon "Unit"))))
(DExtern true "putStrLn" (TyFun (TyCon "String") (TyEffect ("Stdout") None (TyCon "Unit"))))
(DExtern false "ePutStr" (TyFun (TyCon "String") (TyEffect ("Stderr") None (TyCon "Unit"))))
(DExtern true "ePutStrLn" (TyFun (TyCon "String") (TyEffect ("Stderr") None (TyCon "Unit"))))
(DExtern false "flushStdout" (TyFun (TyCon "Unit") (TyEffect ("Stdout") None (TyCon "Unit"))))
(DExtern false "readLine" (TyFun (TyCon "Unit") (TyEffect ("Stdin") None (TyCon "String"))))
(DExtern false "readLineOpt" (TyFun (TyCon "Unit") (TyEffect ("Stdin") None (TyApp (TyCon "Option") (TyCon "String")))))
(DExtern false "readAll" (TyFun (TyCon "Unit") (TyEffect ("Stdin") None (TyCon "String"))))
(DExtern false "readAllBytes" (TyFun (TyCon "Unit") (TyEffect ("Stdin") None (TyApp (TyCon "Array") (TyCon "Int")))))
(DExtern false "readExactly" (TyFun (TyCon "Int") (TyEffect ("Stdin") None (TyApp (TyCon "Option") (TyCon "String")))))
(DExtern true "Ref" (TyFun (TyVar "a") (TyApp (TyCon "Ref") (TyVar "a"))))
(DExtern false "setRef" (TyFun (TyApp (TyCon "Ref") (TyVar "a")) (TyFun (TyVar "a") (TyCon "Unit"))))
(DExtern false "$setRef" (TyFun (TyApp (TyCon "Ref") (TyVar "a")) (TyFun (TyVar "a") (TyCon "Unit"))))
(DExtern false "fileOpenReadRaw" (TyFun (TyNamed "path" (TyCon "String")) (TyEffect ((atom "FileRead" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyTuple (TyCon "Int") (TyCon "String"))) (TyCon "Int")))))
(DExtern false "fileOpenWriteRaw" (TyFun (TyNamed "path" (TyCon "String")) (TyEffect ((atom "FileWrite" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyTuple (TyCon "Int") (TyCon "String"))) (TyCon "Int")))))
(DExtern false "fileOpenAppendRaw" (TyFun (TyNamed "path" (TyCon "String")) (TyEffect ((atom "FileWrite" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyTuple (TyCon "Int") (TyCon "String"))) (TyCon "Int")))))
(DExtern false "fileReadRaw" (TyFun (TyNamed "path" (TyCon "String")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyEffect ((atom "FileRead" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyTuple (TyCon "Int") (TyCon "String"))) (TyApp (TyCon "Array") (TyCon "Int"))))))))
(DExtern false "fileWriteRaw" (TyFun (TyNamed "path" (TyCon "String")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyEffect ((atom "FileWrite" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyTuple (TyCon "Int") (TyCon "String"))) (TyCon "Unit")))))))
(DExtern false "fileWriteBlockRaw" (TyFun (TyNamed "path" (TyCon "String")) (TyFun (TyCon "Int") (TyFun (TyCon "ByteBlock") (TyEffect ((atom "FileWrite" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyTuple (TyCon "Int") (TyCon "String"))) (TyCon "Unit")))))))
(DExtern false "fileSeekReadRaw" (TyFun (TyNamed "path" (TyCon "String")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyEffect ((atom "FileRead" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyTuple (TyCon "Int") (TyCon "String"))) (TyCon "Unit")))))))
(DExtern false "fileSeekWriteRaw" (TyFun (TyNamed "path" (TyCon "String")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyEffect ((atom "FileWrite" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyTuple (TyCon "Int") (TyCon "String"))) (TyCon "Unit")))))))
(DExtern false "fileCloseReadRaw" (TyFun (TyNamed "path" (TyCon "String")) (TyFun (TyCon "Int") (TyEffect ((atom "FileRead" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyTuple (TyCon "Int") (TyCon "String"))) (TyCon "Unit"))))))
(DExtern false "fileCloseWriteRaw" (TyFun (TyNamed "path" (TyCon "String")) (TyFun (TyCon "Int") (TyEffect ((atom "FileWrite" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyTuple (TyCon "Int") (TyCon "String"))) (TyCon "Unit"))))))
(DExtern false "readFile" (TyFun (TyNamed "path" (TyCon "String")) (TyEffect ((atom "FileRead" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DExtern false "copyFileRaw" (TyFun (TyNamed "src" (TyCon "String")) (TyFun (TyNamed "dst" (TyCon "String")) (TyEffect ((atom "FileRead" (name "src")) (atom "FileWrite" (name "dst"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))))
(DExtern false "readFileBytes" (TyFun (TyNamed "path" (TyCon "String")) (TyEffect ((atom "FileRead" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Array") (TyCon "Int"))))))
(DExtern false "readFileStartRaw" (TyFun (TyNamed "path" (TyCon "String")) (TyEffect ((atom "FileRead" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Option") (TyApp (TyApp (TyCon "FileReadJob") (TyVar "path")) (TyCon "String")))))))
(DExtern false "readFileBlockStartRaw" (TyFun (TyNamed "path" (TyCon "String")) (TyEffect ((atom "FileRead" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Option") (TyApp (TyApp (TyCon "FileReadJob") (TyVar "path")) (TyCon "ByteBlock")))))))
(DExtern false "readJobTakeRaw" (TyFun (TyApp (TyApp (TyCon "FileReadJob") (TyVar "p")) (TyVar "a")) (TyEffect ((atom "FileRead" (name "p"))) None (TyApp (TyCon "Option") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyVar "a"))))))
(DExtern false "readJobCancelRaw" (TyFun (TyApp (TyApp (TyCon "FileReadJob") (TyVar "p")) (TyVar "a")) (TyEffect ((atom "FileRead" (name "p"))) None (TyCon "Bool"))))
(DExtern false "readJobWaitRaw" (TyFun (TyApp (TyApp (TyCon "FileReadJob") (TyVar "p")) (TyVar "a")) (TyCon "Int")))
(DExtern false "poolRoomWaitRaw" (TyFun (TyCon "Unit") (TyCon "Int")))
(DExtern false "writeFile" (TyFun (TyNamed "path" (TyCon "String")) (TyFun (TyCon "String") (TyEffect ((atom "FileWrite" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))))
(DExtern false "writeFileBytes" (TyFun (TyNamed "path" (TyCon "String")) (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyEffect ((atom "FileWrite" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))))
(DExtern false "writeFileMode" (TyFun (TyNamed "path" (TyCon "String")) (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyEffect ((atom "FileWrite" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))))
(DExtern false "appendFile" (TyFun (TyNamed "path" (TyCon "String")) (TyFun (TyCon "String") (TyEffect ((atom "FileWrite" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))))
(DExtern false "appendFileExceptStdout" (TyFun (TyNamed "path" (TyCon "String")) (TyFun (TyCon "String") (TyEffect ((atom "FileWrite" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))))
(DExtern false "fileExists" (TyFun (TyNamed "path" (TyCon "String")) (TyEffect ((atom "FileRead" (name "path"))) None (TyCon "Bool"))))
(DExtern false "pathEntryExists" (TyFun (TyNamed "path" (TyCon "String")) (TyEffect ((atom "FileRead" (name "path"))) None (TyCon "Bool"))))
(DExtern false "fileMode" (TyFun (TyNamed "path" (TyCon "String")) (TyEffect ((atom "FileRead" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Int")))))
(DExtern false "canonicalizePath" (TyFun (TyNamed "path" (TyCon "String")) (TyEffect ((atom "FileRead" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DExtern false "listDir" (TyFun (TyNamed "path" (TyCon "String")) (TyEffect ((atom "FileRead" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DExtern false "createPrivateEntryRaw" (TyFun (TyNamed "path" (TyCon "String")) (TyFun (TyCon "Bool") (TyEffect ((atom "FileWrite" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Bool"))))))
(DExtern false "makeDir" (TyFun (TyNamed "path" (TyCon "String")) (TyEffect ((atom "FileWrite" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))
(DExtern false "removeFile" (TyFun (TyNamed "path" (TyCon "String")) (TyEffect ((atom "FileWrite" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))
(DExtern false "rename" (TyFun (TyNamed "src" (TyCon "String")) (TyFun (TyNamed "dst" (TyCon "String")) (TyEffect ((atom "FileWrite" (name "src")) (atom "FileWrite" (name "dst"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))))
(DExtern false "renameLink" (TyFun (TyNamed "src" (TyCon "String")) (TyFun (TyNamed "dst" (TyCon "String")) (TyEffect ((atom "FileWrite" (name "src")) (atom "FileWrite" (name "dst")) "FileLink") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))))
(DExtern false "fsync" (TyFun (TyNamed "path" (TyCon "String")) (TyEffect ((atom "FileWrite" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))
(DExtern false "removeDir" (TyFun (TyNamed "path" (TyCon "String")) (TyEffect ((atom "FileWrite" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))
(DExtern false "statFile" (TyFun (TyNamed "path" (TyCon "String")) (TyEffect ((atom "FileRead" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "Int") (TyCon "Bool") (TyCon "Bool") (TyCon "Float"))))))
(DExtern false "isSymlink" (TyFun (TyNamed "path" (TyCon "String")) (TyEffect ((atom "FileRead" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Bool")))))
(DExtern false "setFileMode" (TyFun (TyNamed "path" (TyCon "String")) (TyFun (TyCon "Int") (TyEffect ((atom "FileWrite" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))))
(DExtern false "makeTempDir" (TyFun (TyNamed "prefix" (TyCon "String")) (TyEffect ("FileWrite") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DExtern false "readLink" (TyFun (TyNamed "path" (TyCon "String")) (TyEffect ((atom "FileRead" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DExtern false "createSymlink" (TyFun (TyNamed "target" (TyCon "String")) (TyFun (TyNamed "path" (TyCon "String")) (TyEffect ((atom "FileWrite" (name "path")) "FileLink") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))))
(DExtern false "setModifiedTime" (TyFun (TyNamed "path" (TyCon "String")) (TyFun (TyCon "Float") (TyEffect ((atom "FileWrite" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))))
(DExtern true "args" (TyFun (TyCon "Unit") (TyApp (TyCon "List") (TyCon "String"))))
(DExtern false "getEnv" (TyFun (TyNamed "name" (TyCon "String")) (TyEffect ((atom "Env" (name "name"))) None (TyApp (TyCon "Option") (TyCon "String")))))
(DExtern false "executablePath" (TyFun (TyCon "Unit") (TyEffect ("Env") None (TyCon "String"))))
(DExtern false "currentDir" (TyFun (TyCon "Unit") (TyEffect ("Env") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DExtern false "environment" (TyFun (TyCon "Unit") (TyEffect ("Env") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))
(DExtern false "buildTarget" (TyFun (TyCon "Unit") (TyCon "String")))
(DExtern false "processIdRaw" (TyFun (TyCon "Unit") (TyEffect ("Env") None (TyCon "Int"))))
(DExtern false "hostNameRaw" (TyFun (TyCon "Unit") (TyEffect ("Env") None (TyCon "String"))))
(DExtern false "cpuCountRaw" (TyFun (TyCon "Unit") (TyEffect ("Env") None (TyCon "Int"))))
(DExtern false "buildFingerprint" (TyFun (TyCon "Unit") (TyCon "String")))
(DExtern false "buildCommit" (TyFun (TyCon "Unit") (TyCon "String")))
(DExtern false "buildDate" (TyFun (TyCon "Unit") (TyCon "String")))
(DExtern false "runCommand" (TyFun (TyNamed "program" (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ((atom "Exec" (name "program"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "Int") (TyCon "String") (TyCon "String")))))))
(DExtern false "runCommandBatch" (TyFun (TyNamed "program" (TyCon "String")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "String"))) (TyEffect ((atom "Exec" (name "program"))) None (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "Int") (TyCon "String") (TyCon "String")))))))))
(DExtern false "exit" (TyFun (TyCon "Int") (TyVar "a")))
(DExtern false "panic" (TyFun (TyCon "String") (TyVar "a")))
(DExtern false "indexError" (TyFun (TyCon "String") (TyVar "a")))
(DExtern false "indexErrorAt" (TyFun (TyCon "Int") (TyVar "a")))
(DExtern false "indexErrorAtSite" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyVar "a"))))
(DExtern false "panicAt" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyVar "a"))))
(DExtern false "sliceError" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyVar "a"))))
(DExtern false "stashRunStdout" (TyFun (TyCon "String") (TyCon "Unit")))
(DExtern false "enableRunStdoutFlush" (TyFun (TyCon "Unit") (TyCon "Unit")))
(DExtern false "vmLoadObject" (TyFun (TyCon "ByteBlock") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("Clock" "Env" "Exec" "FileLink" "FileRead" "FileWrite" "Net" "Rand" "Signal" "Stderr" "Stdin" "Stdout") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "VmProgram"))))))
(DExtern false "vmPackageInterface" (TyFun (TyCon "Unit") (TyEffect ("Clock" "Env" "Exec" "FileLink" "FileRead" "FileWrite" "Net" "Rand" "Signal" "Stderr" "Stdin" "Stdout") None (TyApp (TyCon "Option") (TyCon "String")))))
(DExtern false "vmRunInt" (TyFun (TyCon "VmProgram") (TyFun (TyCon "Int") (TyEffect ("Clock" "Env" "Exec" "FileLink" "FileRead" "FileWrite" "Net" "Rand" "Signal" "Stderr" "Stdin" "Stdout") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Int"))))))
(DExtern false "vmRunScalar" (TyFun (TyCon "VmProgram") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyEffect ("Clock" "Env" "Exec" "FileLink" "FileRead" "FileWrite" "Net" "Rand" "Signal" "Stderr" "Stdin" "Stdout") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))))
(DExtern false "vmOpenSession" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("Clock" "Env" "Exec" "FileLink" "FileRead" "FileWrite" "Net" "Rand" "Signal" "Stderr" "Stdin" "Stdout") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "VmSession")))))
(DExtern false "vmLoadInput" (TyFun (TyCon "VmSession") (TyFun (TyCon "ByteBlock") (TyFun (TyApp (TyCon "Array") (TyTuple (TyCon "String") (TyCon "String") (TyCon "VmValue"))) (TyEffect ("Clock" "Env" "Exec" "FileLink" "FileRead" "FileWrite" "Net" "Rand" "Signal" "Stderr" "Stdin" "Stdout") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "VmProgram")))))))
(DExtern false "vmRunValue" (TyFun (TyCon "VmProgram") (TyFun (TyCon "Int") (TyEffect ("Clock" "Env" "Exec" "FileLink" "FileRead" "FileWrite" "Net" "Rand" "Signal" "Stderr" "Stdin" "Stdout") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "VmValue"))))))
(DExtern false "vmReadBinding" (TyFun (TyCon "VmProgram") (TyFun (TyCon "Int") (TyEffect ("Clock" "Env" "Exec" "FileLink" "FileRead" "FileWrite" "Net" "Rand" "Signal" "Stderr" "Stdin" "Stdout") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "VmValue"))))))
(DExtern false "vmValueScalar" (TyFun (TyCon "VmValue") (TyFun (TyCon "Int") (TyEffect ("Clock" "Env" "Exec" "FileLink" "FileRead" "FileWrite" "Net" "Rand" "Signal" "Stderr" "Stdin" "Stdout") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))
(DExtern false "vmExecuteReported" (TyFun (TyCon "ByteBlock") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Array") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("Clock" "Env" "Exec" "FileLink" "FileRead" "FileWrite" "Net" "Rand" "Signal" "Stderr" "Stdin" "Stdout") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))))))))
(DExtern false "setAbortReport" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Unit"))))
(DExtern false "$fallthrough" (TyFun (TyCon "Unit") (TyVar "a")))
(DExtern false "assertSnapshot" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("Clock" "Env" "Exec" "FileLink" "FileRead" "FileWrite" "Net" "Rand" "Signal" "Stderr" "Stdin" "Stdout") None (TyCon "Unit")))))
(DExtern false "netResolve" (TyFun (TyNamed "host" (TyCon "String")) (TyEffect ((atom "Net" (name "host"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DExtern false "netTcpConnect" (TyFun (TyNamed "host" (TyCon "String")) (TyFun (TyCon "Int") (TyEffect ((atom "Net" (name "host"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Socket") (TyVar "host")))))))
(DExtern false "netTcpListen" (TyFun (TyNamed "host" (TyCon "String")) (TyFun (TyCon "Int") (TyEffect ((atom "Net" (name "host"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "ListenSocket") (TyVar "host")))))))
(DExtern false "netListenPort" (TyFun (TyApp (TyCon "ListenSocket") (TyVar "a")) (TyEffect ((atom "Net" (name "a"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Int")))))
(DExtern false "netTcpAccept" (TyFun (TyApp (TyCon "ListenSocket") (TyVar "a")) (TyEffect ((atom "Net" (name "a"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Socket") (TyVar "a"))))))
(DExtern false "netSend" (TyFun (TyApp (TyCon "Socket") (TyVar "h")) (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyEffect ((atom "Net" (name "h"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Int"))))))
(DExtern false "netSendFrom" (TyFun (TyApp (TyCon "Socket") (TyVar "h")) (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Int") (TyEffect ((atom "Net" (name "h"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Int")))))))
(DExtern false "netRecv" (TyFun (TyApp (TyCon "Socket") (TyVar "h")) (TyFun (TyCon "Int") (TyEffect ((atom "Net" (name "h"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Array") (TyCon "Int")))))))
(DExtern false "netShutdown" (TyFun (TyApp (TyCon "Socket") (TyVar "h")) (TyFun (TyCon "Int") (TyEffect ((atom "Net" (name "h"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))))
(DExtern false "netClose" (TyFun (TyApp (TyCon "Socket") (TyVar "h")) (TyEffect ((atom "Net" (name "h"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))
(DExtern false "netCloseListener" (TyFun (TyApp (TyCon "ListenSocket") (TyVar "a")) (TyEffect ((atom "Net" (name "a"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))
(DExtern false "netSetTimeout" (TyFun (TyApp (TyCon "Socket") (TyVar "h")) (TyFun (TyCon "Int") (TyEffect ((atom "Net" (name "h"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))))
(DExtern false "socketFd" (TyFun (TyApp (TyCon "Socket") (TyVar "h")) (TyCon "Int")))
(DExtern false "listenSocketFd" (TyFun (TyApp (TyCon "ListenSocket") (TyVar "a")) (TyCon "Int")))
(DExtern false "signalWatchRaw" (TyFun (TyCon "Int") (TyEffect ("Signal") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Int")))))
(DExtern false "signalPendingRaw" (TyFun (TyCon "Int") (TyFun (TyCon "Bool") (TyEffect ("Signal") None (TyCon "Int")))))
(DExtern false "signalUnwatchRaw" (TyFun (TyCon "Int") (TyEffect ("Signal") None (TyCon "Unit"))))
(DExtern false "ioPoll" (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Int") (TyEffect ("Clock") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Array") (TyCon "Int"))))))))
(DExtern false "ioWatch" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Int") (TyEffect ("Clock") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Array") (TyCon "Int"))))))))
(DExtern false "ioWatchEnd" (TyFun (TyCon "Int") (TyEffect ("Clock") None (TyCon "Unit"))))
(DExtern false "netSetNonblock" (TyFun (TyApp (TyCon "Socket") (TyVar "h")) (TyFun (TyCon "Bool") (TyEffect ((atom "Net" (name "h"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))))
(DExtern false "netSetNonblockListener" (TyFun (TyApp (TyCon "ListenSocket") (TyVar "a")) (TyFun (TyCon "Bool") (TyEffect ((atom "Net" (name "a"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))))
(DExtern false "netTryAccept" (TyFun (TyApp (TyCon "ListenSocket") (TyVar "a")) (TyEffect ((atom "Net" (name "a"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Option") (TyApp (TyCon "Socket") (TyVar "a")))))))
(DExtern false "netConnectStart" (TyFun (TyNamed "host" (TyCon "String")) (TyFun (TyCon "Int") (TyEffect ((atom "Net" (name "host"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Socket") (TyVar "host")))))))
(DExtern false "netConnectCheck" (TyFun (TyApp (TyCon "Socket") (TyVar "h")) (TyEffect ((atom "Net" (name "h"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "Unit"))))))
(DExtern false "netTryRecv" (TyFun (TyApp (TyCon "Socket") (TyVar "h")) (TyFun (TyCon "Int") (TyEffect ((atom "Net" (name "h"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Option") (TyApp (TyCon "Array") (TyCon "Int"))))))))
(DExtern false "netTryRecvBytes" (TyFun (TyApp (TyCon "Socket") (TyVar "h")) (TyFun (TyCon "Int") (TyEffect ((atom "Net" (name "h"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "ByteBlock")))))))
(DExtern false "netTrySend" (TyFun (TyApp (TyCon "Socket") (TyVar "h")) (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyEffect ((atom "Net" (name "h"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "Int")))))))
(DExtern false "netTrySendFrom" (TyFun (TyApp (TyCon "Socket") (TyVar "h")) (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Int") (TyEffect ((atom "Net" (name "h"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "Int"))))))))
(DExtern false "netSendBytesFrom" (TyFun (TyApp (TyCon "Socket") (TyVar "h")) (TyFun (TyCon "ByteBlock") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyEffect ((atom "Net" (name "h"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Int"))))))))
(DExtern false "netTrySendBytesFrom" (TyFun (TyApp (TyCon "Socket") (TyVar "h")) (TyFun (TyCon "ByteBlock") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyEffect ((atom "Net" (name "h"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "Int")))))))))
(DExtern false "wallTimeSec" (TyFun (TyCon "Unit") (TyEffect ("Clock") None (TyCon "Float"))))
(DExtern false "monotonicSec" (TyFun (TyCon "Unit") (TyEffect ("Clock") None (TyCon "Float"))))
(DExtern false "sleepMs" (TyFun (TyCon "Int") (TyEffect ("Clock") None (TyCon "Unit"))))
(DExtern false "fetchText" (TyFun (TyNamed "url" (TyCon "String")) (TyEffect ((atom "Net" (name "url"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DExtern false "allocBytes" (TyFun (TyCon "Unit") (TyEffect ("Clock" "Env" "Exec" "FileLink" "FileRead" "FileWrite" "Net" "Rand" "Signal" "Stderr" "Stdin" "Stdout") None (TyCon "Float"))))
(DExtern false "regionEnter" (TyFun (TyCon "Int") (TyCon "Int")))
(DExtern false "regionLeave" (TyFun (TyCon "Int") (TyFun (TyVar "a") (TyVar "a"))))
(DExtern false "randomInt" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyEffect ("Rand") None (TyCon "Int")))))
(DExtern false "randomBool" (TyFun (TyCon "Unit") (TyEffect ("Rand") None (TyCon "Bool"))))
(DExtern false "randomFloat" (TyFun (TyCon "Unit") (TyEffect ("Rand") None (TyCon "Float"))))
(DExtern false "randomChar" (TyFun (TyCon "Unit") (TyEffect ("Rand") None (TyCon "Char"))))
(DExtern true "setSeed" (TyFun (TyCon "Int") (TyEffect ("Rand") None (TyCon "Unit"))))
(DExtern true "randomState" (TyFun (TyCon "Unit") (TyEffect ("Rand") None (TyCon "U64"))))
(DExtern true "restoreRandomState" (TyFun (TyCon "U64") (TyEffect ("Rand") None (TyCon "Unit"))))
(DExtern false "osEntropyBytes" (TyFun (TyCon "Int") (TyEffect ("Rand") None (TyApp (TyCon "Array") (TyCon "Int")))))
(DExtern false "hashInt" (TyFun (TyCon "Int") (TyCon "Int")))
(DExtern false "hashFloat" (TyFun (TyCon "Float") (TyCon "Int")))
(DExtern false "hashString" (TyFun (TyCon "String") (TyCon "Int")))
(DExtern false "hashStringHex" (TyFun (TyCon "String") (TyCon "String")))
(DExtern false "hashFile" (TyFun (TyNamed "path" (TyCon "String")) (TyEffect ((atom "FileRead" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DExtern false "hashChar" (TyFun (TyCon "Char") (TyCon "Int")))
(DExtern false "hashBool" (TyFun (TyCon "Bool") (TyCon "Int")))
(DExtern false "pi" (TyCon "Float"))
(DExtern false "e" (TyCon "Float"))
(DExtern false "intMinBound" (TyCon "Int"))
(DExtern false "intMaxBound" (TyCon "Int"))
(DExtern false "charMinBound" (TyCon "Char"))
(DExtern false "charMaxBound" (TyCon "Char"))
(DExtern true "intToFloat" (TyFun (TyCon "Int") (TyCon "Float")))
(DExtern false "floatToInt" (TyFun (TyCon "Float") (TyCon "Int")))
(DExtern false "floatRem" (TyFun (TyCon "Float") (TyFun (TyCon "Float") (TyCon "Float"))))
(DExtern false "bitAnd" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))
(DExtern false "bitOr" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))
(DExtern true "bitXor" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))
(DExtern false "shiftLeft" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))
(DExtern true "shiftRight" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))
(DExtern false "bitNot" (TyFun (TyCon "Int") (TyCon "Int")))
(DExtern false "sqrt" (TyFun (TyCon "Float") (TyCon "Float")))
(DExtern false "cbrt" (TyFun (TyCon "Float") (TyCon "Float")))
(DExtern false "exp" (TyFun (TyCon "Float") (TyCon "Float")))
(DExtern false "log" (TyFun (TyCon "Float") (TyCon "Float")))
(DExtern false "log2" (TyFun (TyCon "Float") (TyCon "Float")))
(DExtern false "log10" (TyFun (TyCon "Float") (TyCon "Float")))
(DExtern false "sin" (TyFun (TyCon "Float") (TyCon "Float")))
(DExtern false "cos" (TyFun (TyCon "Float") (TyCon "Float")))
(DExtern false "tan" (TyFun (TyCon "Float") (TyCon "Float")))
(DExtern false "asin" (TyFun (TyCon "Float") (TyCon "Float")))
(DExtern false "acos" (TyFun (TyCon "Float") (TyCon "Float")))
(DExtern false "atan" (TyFun (TyCon "Float") (TyCon "Float")))
(DExtern false "sinh" (TyFun (TyCon "Float") (TyCon "Float")))
(DExtern false "cosh" (TyFun (TyCon "Float") (TyCon "Float")))
(DExtern false "tanh" (TyFun (TyCon "Float") (TyCon "Float")))
(DExtern false "floor" (TyFun (TyCon "Float") (TyCon "Float")))
(DExtern false "ceil" (TyFun (TyCon "Float") (TyCon "Float")))
(DExtern false "round" (TyFun (TyCon "Float") (TyCon "Float")))
(DExtern false "trunc" (TyFun (TyCon "Float") (TyCon "Float")))
(DExtern false "pow" (TyFun (TyCon "Float") (TyFun (TyCon "Float") (TyCon "Float"))))
(DExtern false "atan2" (TyFun (TyCon "Float") (TyFun (TyCon "Float") (TyCon "Float"))))
(DExtern false "hypot" (TyFun (TyCon "Float") (TyFun (TyCon "Float") (TyCon "Float"))))
(DExtern false "intBitsToFloat" (TyFun (TyCon "Int") (TyCon "Float")))
(DExtern false "bytesToFloat64" (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Int") (TyCon "Float"))))
(DExtern false "floatToBytes64" (TyFun (TyCon "Float") (TyApp (TyCon "Array") (TyCon "Int"))))
(DExtern true "intToString" (TyFun (TyCon "Int") (TyCon "String")))
(DExtern false "floatToString" (TyFun (TyCon "Float") (TyCon "String")))
(DExtern false "floatToFixed" (TyFun (TyCon "Int") (TyFun (TyCon "Float") (TyCon "String"))))
(DExtern false "floatToSignificant" (TyFun (TyCon "Int") (TyFun (TyCon "Float") (TyCon "String"))))
(DExtern true "debugStringLit" (TyFun (TyCon "String") (TyCon "String")))
(DExtern false "debugCharLit" (TyFun (TyCon "Char") (TyCon "String")))
(DExtern true "arrayLength" (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyCon "Int")))
(DExtern false "arrayMake" (TyFun (TyCon "Int") (TyFun (TyVar "a") (TyApp (TyCon "Array") (TyVar "a")))))
(DExtern false "arrayMakeWith" (TyFun (TyCon "Int") (TyFun (TyFun (TyCon "Int") (TyEffect () (Some "e") (TyVar "a"))) (TyEffect () (Some "e") (TyApp (TyCon "Array") (TyVar "a"))))))
(DExtern false "arrayGetUnsafe" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyVar "a"))))
(DExtern false "arraySetUnsafe" (TyFun (TyCon "Int") (TyFun (TyVar "a") (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyCon "Unit")))))
(DExtern false "arrayCopy" (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyApp (TyCon "Array") (TyVar "a"))))
(DExtern false "arrayBlit" (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Unit")))))))
(DExtern false "arrayFill" (TyFun (TyVar "a") (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyCon "Unit"))))
(DExtern true "arrayFromList" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "Array") (TyVar "a"))))
(DExtern false "u8Truncate" (TyFun (TyCon "Int") (TyCon "U8")))
(DExtern false "u8ToInt" (TyFun (TyCon "U8") (TyCon "Int")))
(DExtern false "u16Truncate" (TyFun (TyCon "Int") (TyCon "U16")))
(DExtern false "u16ToInt" (TyFun (TyCon "U16") (TyCon "Int")))
(DExtern false "u32Truncate" (TyFun (TyCon "Int") (TyCon "U32")))
(DExtern false "u32ToInt" (TyFun (TyCon "U32") (TyCon "Int")))
(DExtern false "intBitAnd" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))
(DExtern false "intBitOr" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))
(DExtern false "intBitXor" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))
(DExtern false "intBitNot" (TyFun (TyCon "Int") (TyCon "Int")))
(DExtern false "intShiftLeft" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))
(DExtern false "intShiftRight" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))
(DExtern false "u64Truncate" (TyFun (TyCon "Int") (TyCon "U64")))
(DExtern false "u64TruncateToInt" (TyFun (TyCon "U64") (TyCon "Int")))
(DExtern false "u64BitAnd" (TyFun (TyCon "U64") (TyFun (TyCon "U64") (TyCon "U64"))))
(DExtern false "u64BitOr" (TyFun (TyCon "U64") (TyFun (TyCon "U64") (TyCon "U64"))))
(DExtern false "u64BitXor" (TyFun (TyCon "U64") (TyFun (TyCon "U64") (TyCon "U64"))))
(DExtern false "u64ShiftLeft" (TyFun (TyCon "U64") (TyFun (TyCon "Int") (TyCon "U64"))))
(DExtern false "u64ShiftRight" (TyFun (TyCon "U64") (TyFun (TyCon "Int") (TyCon "U64"))))
(DExtern false "u64MulHigh" (TyFun (TyCon "U64") (TyFun (TyCon "U64") (TyCon "U64"))))
(DExtern false "i32Truncate" (TyFun (TyCon "Int") (TyCon "I32")))
(DExtern false "i32ToInt" (TyFun (TyCon "I32") (TyCon "Int")))
(DExtern false "i64FromBits" (TyFun (TyCon "U64") (TyCon "I64")))
(DExtern false "i64ToBits" (TyFun (TyCon "I64") (TyCon "U64")))
(DExtern false "byteBlockMake" (TyFun (TyCon "Int") (TyCon "ByteBlock")))
(DExtern false "byteBlockLength" (TyFun (TyCon "ByteBlock") (TyCon "Int")))
(DExtern false "byteBlockGetUnsafe" (TyFun (TyCon "Int") (TyFun (TyCon "ByteBlock") (TyCon "Int"))))
(DExtern false "byteBlockSetUnsafe" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "ByteBlock") (TyCon "Unit")))))
(DExtern false "byteBlockCopyUnsafe" (TyFun (TyCon "Int") (TyFun (TyCon "ByteBlock") (TyCon "ByteBlock"))))
(DExtern false "byteBlockBlit" (TyFun (TyCon "ByteBlock") (TyFun (TyCon "Int") (TyFun (TyCon "ByteBlock") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Unit")))))))
(DExtern false "byteBlockFromIntArray" (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyCon "ByteBlock")))
(DExtern false "byteBlockToIntArray" (TyFun (TyCon "ByteBlock") (TyApp (TyCon "Array") (TyCon "Int"))))
(DExtern false "byteBlockFromString" (TyFun (TyCon "String") (TyCon "ByteBlock")))
(DExtern false "byteBlockToString" (TyFun (TyCon "ByteBlock") (TyCon "String")))
(DExtern false "sha256Native" (TyFun (TyCon "ByteBlock") (TyCon "ByteBlock")))
(DExtern false "byteBlockWriteStdout" (TyFun (TyCon "ByteBlock") (TyEffect ("Stdout") None (TyCon "Unit"))))
(DExtern false "byteBlockWriteStderr" (TyFun (TyCon "ByteBlock") (TyEffect ("Stderr") None (TyCon "Unit"))))
(DExtern false "stringToChars" (TyFun (TyCon "String") (TyApp (TyCon "Array") (TyCon "Char"))))
(DExtern false "stringFromChars" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyCon "String")))
(DExtern false "stringToUtf8Bytes" (TyFun (TyCon "String") (TyApp (TyCon "Array") (TyCon "Int"))))
(DExtern false "stringFromUtf8Bytes" (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyCon "String")))
(DExtern true "charToStr" (TyFun (TyCon "Char") (TyCon "String")))
(DExtern false "charCode" (TyFun (TyCon "Char") (TyCon "Int")))
(DExtern true "charFromCode" (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Char"))))
(DExtern true "stringLength" (TyFun (TyCon "String") (TyCon "Int")))
(DExtern true "stringByteLength" (TyFun (TyCon "String") (TyCon "Int")))
(DExtern true "stringSlice" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "String")))))
(DExtern false "stringCodepointAtByte" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "Int"))))
(DExtern false "stringSliceBytes" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "String")))))
(DExtern false "stringConcat" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DExtern false "stringIndexOf" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Int")))))
(DExtern true "stringStartsWith" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DExtern true "stringEndsWith" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DExtern true "stringCountOccurrences" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Int"))))
(DExtern false "stringFindBytesFrom" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "Int")))))
(DExtern true "stringLastIndexOf" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Int")))))
(DExtern true "stringToInt" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Int"))))
(DExtern true "stringJoin" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))))
(DExtern true "stringReverse" (TyFun (TyCon "String") (TyCon "String")))
(DExtern false "stringCompare" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Ordering"))))
(DExtern false "stringToFloat" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Float"))))
(DExtern false "charIsAlpha" (TyFun (TyCon "Char") (TyCon "Bool")))
(DExtern false "charIsSpace" (TyFun (TyCon "Char") (TyCon "Bool")))
(DExtern false "charIsUpper" (TyFun (TyCon "Char") (TyCon "Bool")))
(DExtern false "charIsLower" (TyFun (TyCon "Char") (TyCon "Bool")))
(DExtern false "charIsPunct" (TyFun (TyCon "Char") (TyCon "Bool")))
(DExtern false "charToUpper" (TyFun (TyCon "Char") (TyCon "Char")))
(DExtern false "charToLower" (TyFun (TyCon "Char") (TyCon "Char")))
(DExtern false "stringToUpper" (TyFun (TyCon "String") (TyCon "String")))
(DExtern false "stringToLower" (TyFun (TyCon "String") (TyCon "String")))
(DExtern false "processSubmitRaw" (TyFun (TyNamed "program" (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyEffect ((atom "Exec" (name "program"))) None (TyApp (TyApp (TyCon "Result") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "String"))) (TyApp (TyCon "LaunchTicket") (TyVar "program")))))))))))))
(DExtern false "processStartRaw" (TyFun (TyNamed "program" (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyEffect ((atom "Exec" (name "program"))) None (TyApp (TyApp (TyCon "Result") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "LaunchTicket") (TyVar "program"))))) (TyApp (TyCon "Process") (TyVar "program")))))))))))))
(DExtern false "processRetryStartRaw" (TyFun (TyApp (TyCon "LaunchTicket") (TyVar "p")) (TyEffect ((atom "Exec" (name "p"))) None (TyApp (TyApp (TyCon "Result") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "LaunchTicket") (TyVar "p"))))) (TyApp (TyCon "Process") (TyVar "p"))))))
(DExtern false "processCheckStartRaw" (TyFun (TyApp (TyCon "LaunchTicket") (TyVar "p")) (TyEffect ((atom "Exec" (name "p"))) None (TyApp (TyApp (TyCon "Result") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "String"))) (TyTuple (TyCon "Int") (TyApp (TyCon "Option") (TyApp (TyCon "Process") (TyVar "p"))) (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "String"))))))))
(DExtern false "processAbortStartRaw" (TyFun (TyApp (TyCon "LaunchTicket") (TyVar "p")) (TyEffect ((atom "Exec" (name "p"))) None (TyApp (TyApp (TyCon "Result") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "String"))) (TyTuple (TyCon "Int") (TyApp (TyCon "Option") (TyApp (TyCon "Process") (TyVar "p"))) (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "String"))))))))
(DExtern false "processPollExitRaw" (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyEffect ((atom "Exec" (name "p"))) None (TyApp (TyApp (TyCon "Result") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "String"))) (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Bool")))))))
(DExtern false "processCloseStdinRaw" (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyEffect ((atom "Exec" (name "p"))) None (TyApp (TyApp (TyCon "Result") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "String"))) (TyCon "Unit")))))
(DExtern false "processDisposeRaw" (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyEffect ((atom "Exec" (name "p"))) None (TyApp (TyApp (TyCon "Result") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "String"))) (TyCon "Unit")))))
(DExtern false "processSignalRaw" (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyFun (TyCon "Int") (TyEffect ((atom "Exec" (name "p"))) None (TyApp (TyApp (TyCon "Result") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "String"))) (TyCon "Unit"))))))
(DExtern false "processTryReadRaw" (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyEffect ((atom "Exec" (name "p"))) None (TyApp (TyApp (TyCon "Result") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "String"))) (TyApp (TyCon "Option") (TyCon "ByteBlock"))))))))
(DExtern false "processTryWriteRaw" (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyFun (TyCon "ByteBlock") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyEffect ((atom "Exec" (name "p"))) None (TyApp (TyApp (TyCon "Result") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "String"))) (TyApp (TyCon "Option") (TyCon "Int")))))))))
(DExtern false "processStreamFdRaw" (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyFun (TyCon "Int") (TyEffect ((atom "Exec" (name "p"))) None (TyApp (TyApp (TyCon "Result") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "String"))) (TyCon "Int"))))))
(DExtern false "processPidRaw" (TyFun (TyApp (TyCon "Process") (TyVar "p")) (TyEffect ((atom "Exec" (name "p"))) None (TyApp (TyApp (TyCon "Result") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "String"))) (TyCon "Int")))))
(DExtern false "isTerminalFd" (TyFun (TyCon "Int") (TyCon "Bool")))
(DExtern false "terminalWidthFd" (TyFun (TyCon "Int") (TyCon "Int")))
(DExtern false "terminalHeightFd" (TyFun (TyCon "Int") (TyCon "Int")))
(DExternData Abstract "StdioToken" ())
(DExtern false "stdioOpenRaw" (TyFun (TyCon "Unit") (TyEffect ("Signal" "Stderr" "Stdin" "Stdout") None (TyApp (TyApp (TyCon "Result") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "String"))) (TyCon "StdioToken")))))
(DExtern false "stdioTryReadRaw" (TyFun (TyCon "StdioToken") (TyFun (TyCon "Int") (TyEffect ("Stdin") None (TyApp (TyApp (TyCon "Result") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "String"))) (TyApp (TyCon "Option") (TyCon "ByteBlock")))))))
(DExtern false "stdioTryWriteRaw" (TyFun (TyCon "StdioToken") (TyFun (TyCon "ByteBlock") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyEffect ("Stdout") None (TyApp (TyApp (TyCon "Result") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "String"))) (TyApp (TyCon "Option") (TyCon "Int")))))))))
(DExtern false "stdioFdRaw" (TyFun (TyCon "StdioToken") (TyFun (TyCon "Int") (TyEffect ("Stdin" "Stdout") None (TyApp (TyApp (TyCon "Result") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "String"))) (TyCon "Int"))))))
(DExtern false "stdioReleaseRaw" (TyFun (TyCon "StdioToken") (TyEffect ("Stdin" "Stdout") None (TyApp (TyApp (TyCon "Result") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "String"))) (TyCon "Unit")))))
