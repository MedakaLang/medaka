# WasmGC Backend Semantics: the physical-encoding + host-boundary supplement

**Status:** specification (supplement). **Scope:** the two things
`docs/spec/EMITTER-SEMANTICS.md` deliberately left out of the shared refinement
contract: (1) the **WasmGC physical encoding** of the abstract value contract
(`compiler/RUNTIME-DESIGN.md` §8.6, ratified 2026-06-07), stated as laws; and
(2) the **host-boundary contract** — the part of wasm's semantics that lives in
JS host imports (`playground/medaka_host.mjs`, consumed by `test/wasm/run.js`,
`playground/worker.js` and `playground/compile.mjs`), which is wasm's
biggest specification hole. §4 is the wasm arm of EMITTER-SEMANTICS §9: every
shared law → wasm status → issue.

## 0. What this document is NOT

It is **not a second refinement contract.** `docs/spec/EMITTER-SEMANTICS.md`
already binds the wasm refinement `W(P)` (its §0/§1: R2 quantifies over all
four engines, and every V/N/T/S/M/D law binds "all engines and every reflective
helper"). A wasm defect against those laws cites the *shared* law; this
document only adds the wasm-specific representation and boundary laws the
shared contract could not state without naming a backend. Where this spec and
`compiler/backend/wasm_emit.mdk` disagree, the disagreement is a finding to
triage, not a description error — same discipline as the parent document.

Audit provenance: founding audit 2026-07-16 at `be6159f3` (three parallel
static passes + binary probes; probe method: `medaka build` native vs
`medaka build --target wasm` + `node test/wasm/run.js`, eval arm via
`medaka run`). Verification legend follows `archive/design/TYPECHECK-AUDIT.md`:
**CONFIRMED** / **LATENT** / **STATIC**.

---

## 1. The physical encoding contract (WP-laws)

WasmGC implements the §8.6 abstract value contract with **`(ref eq)` + i31 +
typed structs** in place of native's tagged word. The encoding never leaks
above Core IR; these laws are the wasm peers of EMITTER-SEMANTICS §2 (V1–V6).

- **WP1 — Uniform slot.** Every abstract value position (params, returns,
  fields, array elements, dict slots) is `(ref eq)`. Generics erase to
  `(ref eq)` + downcast — the same erasure dict-passing assumes. (Peer of V1.)
- **WP2 — Two-tier Int, one semantics.** `Int` in `[−2³⁰, 2³⁰)` is an
  `i31ref` immediate; outside that range it boxes as `$boxint`
  `(struct (field i64))`. The split is the ratified "one honest asymmetry":
  a **performance** fact, never a semantic one. The binding obligation:
  **the i64 field is a container for a 63-bit value, not a license for 64-bit
  arithmetic** — every producer of an `Int` (arithmetic result, extern return,
  literal) must land in the 63-bit domain of N1. Arithmetic whose exact result
  leaves it traps with `E-INT-OVERFLOW` before it boxes (#3377); only the
  operations that discard high bits by definition (`shiftLeft`, the fixed-width
  truncations) rely on `$mdk_box_int`'s sign-extend from bit 62, as native's
  tag-shift does. An unnormalized `$boxint` holding a value
  outside `[intMinBound, intMaxBound]` is a V2-class corruption: it prints,
  compares, and hashes as a number no other engine can produce. (Status: ✅ —
  see §4 N1 row.)
- **WP3 — Boxed cells are nominal-by-discriminant.** Heap aggregates are
  typed structs/arrays (`$float` `(struct f64)`, `$str`, `$arr`, `$tupN`,
  `$ref`, `$cons`, per-ctor structs). Because WasmGC subtyping is structural,
  two same-shape constructors are **not** distinguishable by `ref.test` —
  the explicit `i32` discriminant at field 0 of every ADT struct is therefore
  **mandatory, not an optimization** (peer of V4). Field-less constructors are
  i31 immediates carrying their ordinal.
- **WP4 — Tag spaces.** Match discrimination uses the ratified dense per-type
  ctor ordinal (`br_table`-ready — the native backend's target design, which
  wasm already implements). Dict-witness tags are name-hash-derived i32s
  (`dictTag`); the V4/M2 injectivity burden applies **with less headroom than
  native** (i32-truncated hash space, and the known layer-17 residual: wasm's
  dispatch-hash constants differ from native's i64 ones by 2³⁰-scale deltas —
  self-consistent, but a per-backend tag space that must independently satisfy
  M2). Like native (#348), wasm has **no emit-time collision check** on the
  hashed spaces.
- **WP5 — Strings.** `(array i8)` UTF-8 bytes + cached codepoint count —
  the same locked rep as native (RUNTIME-DESIGN §7 decision 2), so
  `stringLength` is a field read and string equality is byte equality. Each
  distinct literal is one immutable cell of the module, built before any value
  global runs.
- **WP6 — Closures.** **Arity carried in the closure struct**, and the code's
  type fixed by it: up to four parameters are Wasm parameters, more travel in
  an argument array. `$mdk_apN` (N arguments) and the universal `$__mdk_apply`
  do exact/under (PAP)/over (saturate + re-apply) dispatch; a module carries the
  parts its own closures and applications reach. This is the design that kills the native table-miss
  class by construction; it is also the reference design EMITTER-SEMANTICS
  cites for node-carried decisions (the fallthrough label is threaded as an
  argument here, not stashed in a mutable Ref — why wasm never had the
  refutable-guard miscompile).
- **WP7 — Tail calls.** `return_call` / `return_call_ref` at every syntactic
  tail position (S1/S2's engine mechanism, guaranteed by Wasm 3.0). Exception:
  a tail call into a **host import** cannot be guaranteed-tail; a plain `call`
  there is conformant (host imports are leaf effect calls).
- **WP8 — Coded traps precede engine traps.** Wasm has no stderr; a Medaka
  trap is realized as: stream the coded `runtime error [E-*]: …` line through
  `mdk_write_err_byte`, then execute `unreachable`. The T1 obligation on this
  encoding: **every reachable trap fires the coded line first.** A path that
  reaches a raw engine trap (`ref.cast` failure, `i64.trunc_f64_s` range
  trap, `i64.div_s` edge) with no preceding coded line violates T1 — the
  user sees the engine's message ("illegal cast", "float unrepresentable in
  integer range"), which is an observation no other engine produces.
  (Status: ✅ the `floatToInt` violation is FIXED — #346/#372; `$mdk_float_to_int`
  now saturates via `i64.trunc_sat_f64_s` and never reaches the range trap, so
  there is no uncoded engine trap left on that path. See §4 N7 row.)
  Two limits belong to the engine and cannot be tested for by the module: the
  stack, and an array longer than the engine allows. `$mdk_array_size` and its
  peers check a requested length against V8's limits (134,217,724 elements,
  1,073,741,799 bytes) and fire `E-OUT-OF-MEMORY`; `runProgram` words what
  still reaches the engine as `E-STACK-OVERFLOW` or `E-OUT-OF-MEMORY`
  (`EngineLimitError` in `playground/medaka_host.mjs`). The depth itself is
  the engine's: about 11,000 to 15,000 frames of a small function on V8's
  default stack, where a native build has room for over a million.
- **WP9 — The wasm reflective surface.** The `$mdk_value_*` WAT helpers
  (`$mdk_value_add/sub/mul/div/mod`, `$mdk_value_cmp`, `$mdk_value_eq`,
  `$mdk_value_cmp_num`/`$mdk_value_eq_num`, hash helpers, `$mdk_append`) are
  wasm's V6 reflective surface: each branches on a value's runtime shape
  (`ref.test`), each independently owes the §4 numeric laws, and adding one
  is a spec change. They are enumerated in the §4 V6 row.

- **WP10 — Value globals are initialised strictly, once, in the order the typechecker
  carries.**
  A nullary top-level binding is a wasm value **global**. Every module with a value has one
  initialiser, `$f.init.<module>`, that stores the module's values in the order of
  `GlobalInitPlan.moduleOrder` (language-design § Top-level initialisation, I1 to I6); the
  module's `start` function calls the initialisers in module order, prelude first, before
  `mdk_main` runs. Init runs in `start` rather than `mdk_main` because
  `playground/compile.mjs` re-enters `mdk_main` on one instance and the initialisers must run
  once. No global is lazy and no sort computes an order here: the order is a fact the
  typechecker records (`DeclFacts.factInitOrder`), and `global_plan.validateGlobalInit`
  refuses a plan that places a value before one its initialiser may read. A program with no carried order
  (the prelude-free probes) is held to source order, and an eager read of a later value is
  refused at emit.
  A `panic` or `exit` in an initialiser aborts startup before `main` runs, with the same
  stdout, stderr and exit code as native (rule I5); a value that reads itself is rejected
  by `check` (`T-CYCLIC-VALUE`, I3), so the engines never meet one. Without this, a global
  emitted before a global it reads captured `ref.null`, and `ref.as_non_null` trapped
  *"dereferencing a null pointer"* at instantiate (#543, the playground); native read a
  zero cell silently.
  Gates: `test/llvm_fixtures/eager_global_call_hidden.mdk` (a read hidden behind a call) with
  its control peer `eager_global_call_ordered.mdk`, `eager_global_guard.mdk` (a read in a match
  guard), the build-path lock `test/build_diff_fixtures/eager_call_hidden.mdk`, and the
  `llvm_fixtures_typed/eager_global_*` dispatch fixtures. The prelude-free probes refuse the
  first and third at emit (`.emit_refused`); the typed engines print `42` and `under`.
  `test/wasm_host_probes_test.mdk` pins that the module has `$f.init.*` functions and no
  force function.

---

## 2. The host-boundary contract (WH-laws)

Native's TCB below the emitted IR is `runtime/medaka_rt.c`. Wasm's is **one JS
module**, `playground/medaka_host.mjs`, plus the engine. It builds the `env`
import object from capability slices (`stdout stderr floatfmt math strtod fs filebound env
args exit clock entropy net stdin`; `net` grants `fetchText`, an HTTP(S) GET that answers with a promise), installs the slices a profile grants
(`wasmgc/node`, `wasmgc/browser-worker`, `wasmgc/edge`, `wasmgc/wasi-p2`, the
labels of `compiler/types/target_profile.mdk`), and owns the shims and the flush
discipline. Four hosts consume it and add only their side of the boundary:
`test/wasm/run.js` (Node runner: gates, CLI users; `wasmgc/node` over the real
filesystem), `playground/worker.js` (runs the USER's compiled program;
`wasmgc/browser-worker` over a per-run in-memory vfs) and `playground/compile.mjs`
(runs the COMPILER itself, i.e. `playground.wasm`, on the module's
`COMPILER_HOST` configuration, which is not a profile) and the loader
`medaka build --target wasmgc/edge` writes beside the wasm (`x.mjs`, plus `x.bytes.mjs` for
Bun and a copy of the host module; text from `compiler/backend/wasm_loader.mdk`), which exports `run(opts)`
and a default `{ fetch }` over the host's `runToResult` and `textResponse`: the edge slice set, 200 with
stdout on exit 0 and 500 otherwise. Each used to carry its own
copy of the shims; #543 landed where a fix reached two copies of three. The
copies are gone, and `checkImportKeys` in `playground/medaka_host.mjs` refuses a module whose `env`
imports name a key no slice lists, and `compiler/types/target_profile_host_test.mdk` checks the host's grants against `target_profile.mdk`. Parts of the
observable semantics (float formatting, string→float parsing, process exit,
the entire IO surface) execute **in JS, not in the module**. That makes the
import surface part of the semantics, with laws:

- **WH1 — The import surface is closed and enumerated.** Every `env.*` import
  the emitter can declare is listed in §3 with a pinned contract. A new host
  import is a spec change: it lands with (a) a §3 row, (b) implementations or
  a slice in `playground/medaka_host.mjs` (every host gets it from there, and
  a profile that withholds the slice gets the named capability error) — and (c) a
  `NotProvided` row in `compiler/backend/extern_catalog.mdk` if any engine withholds it.
  The entry is closed the same way: an emitted module's `(start $__init)` runs
  only the eager value-global initializers, and the program runs when the host
  calls the `mdk_main` export. When the engine has JSPI and the module imports one of the keys
  that wait on a promise (`mdk_sleep_ms`, `mdk_fetch_text`),
  `runProgram` binds them as `WebAssembly.Suspending`, calls `mdk_main` through
  `WebAssembly.promising` and awaits it; any other module is entered as an ordinary export, which
  spares each host call a stack switch. The start function is never promising, so a
  top-level value that reaches one fails with a named error. Every host calls `exports.mdk_main()` after
  `instantiate`, inside the same exit and trap handling as the instantiation,
  so a value init that panics still fails at instantiate time, before any
  `main` output. A module instantiated without that call runs no program code
  (pinned by the ENTRY-ASSERT block of `test/wasm/diff_wasm.sh`). Every
  emitted module also exports the marker `mdk_entry_split` (an empty function).
  A module that exports `mdk_main` without it comes from an emitter whose
  `start` still calls `main`, and calling `mdk_main` would run the program a
  second time, so `run.js`, `worker.js` and `compile.mjs` read the exports
  before instantiating and refuse it with a named "built by an older compiler"
  error: `run.js` exits 1 with no program output (also pinned by
  ENTRY-ASSERT). A module with neither export (the hand-written
  `test/wasm/w1_add.wat`) is only instantiated.
- **WH2 — The C runtime is the behavioral oracle.** Where a host import
  reimplements something `medaka_rt.c` implements natively, the JS copy must
  be **byte-identical on the observable surface**: `mdk_float_fmt` ≡
  `mdk_float_lexeme` (N9's "one formatter" law quantifies over two copies: the
  C one and the one `fmt12g` in `playground/medaka_host.mjs`; when each host held
  its own, an uncounted third stayed on the pre-#361 `%.12g` formatter until #543), `mdk_str_to_float` ≡ the `strtod`
  acceptance set (spelling set for inf/nan, empty-string rejection, trailing
  garbage, C99 hex floats), `mdk_exit` ≡ flush-then-exit. "Close enough for the
  fixtures" is how the `stringToFloat` divergence shipped (#370 — `Number("")` is
  `0`, `strtod("")` is a parse failure). #370 also shows the oracle constrains the
  SEAM, not just the shim: `strtod("nan")` SUCCEEDS with a NaN value, so a seam that
  returns only an f64 and reads NaN as failure cannot express the C contract at all
  — hence the separate `mdk_str_to_float_ok` channel. A JS shim behavior with no C-oracle
  equivalent (worker sandbox stubs) must be a **loud, named** capability
  error, never a value.
- **WH3 — One key set, LinkError ban.** Every host gets its `env` object from
  `createHost` in `playground/medaka_host.mjs`, which installs a callable for
  every key of every slice: the real one when the profile grants the slice, and
  otherwise one that throws `CapabilityError` naming the slice (its `capability`
  field) at call time. Instantiation never fails with a raw `LinkError` on a
  module the compiler legally emitted. (Status: ✅ — #375's missing
  `mdk_write_file_*` trio is the `fs` slice, which `worker.js` now installs over
  its vfs; pinned by `playground/medaka_host_test.mjs` probe (b).)
- **WH4 — Flush discipline.** On normal completion, `exit`, and trap alike:
  buffered stdout bytes, then buffered stderr bytes, are delivered before the
  process/worker stops (R1's observation triple includes stderr-on-trap). The
  one implementation is the host's `deliverAll`, called by `runProgram` on every
  way out (completion, `exit`, trap, `CapabilityError`, old entry shape); a
  streaming host (`worker.js`) also calls it at each newline either stream
  writes, so a partial stdout line is not overtaken by a later stderr line.
  `mdk_exit` throws an `ExitSignal` that unwinds the guest, and the host exits
  after the flush. Delivered means written out, not queued: `run.js` ends by
  setting `process.exitCode` and returning, because a write to a pipe past its
  buffer is still queued when the flush returns and `process.exit` would drop it.
  (Status: ✅ — #376 fixed; pinned by `playground/medaka_host_test.mjs` probes
  (a) and (d), and (h) for both streams through pipes on `exit` and on a trap.)
- **WH5 — GC refs never cross the boundary.** Strings and buffers marshal
  through the byte-channel protocol only: guest pushes path/name bytes
  (`mdk_path_reset`/`mdk_path_push`), host caches result bytes exposed as
  `(mdk_result_len, mdk_result_word)`, four bytes to a word; stdout text
  leaves sixteen bytes to a call (`mdk_write_words`); args as `(count, len(i), byte(i,j))`;
  file writes stream through `mdk_write_file_push` and commit atomically.
  The protocol is stateful per module instance; imports that consume the path
  buffer (`takePath`) must be called in the guest's push→consume order.
- **WH6 — Engine baseline is pinned.** Node ≥ 24 (CI pins the dev box's
  major), `wasm-tools` parse+validate as the assembler gate; Wasmtime needs
  `-W gc -W tail-call`. The playground must feature-detect WasmGC (#75) —
  an unsupported browser is a *named* failure, not a hang.

---

## 3. Host-import inventory (the wasm TCB surface)

> One row per `env.*` import name the emitter can declare. "Emitted when": the
> math, clock and `exit` imports are declared **per extern**, one per host key
> of the program's emit plan (`EmitPlan.hostKeys`, read from
> `extern_catalog.wasmHostKeys`); the other imports are still declared per
> **group** when the program's extern usage pulls the group in — a pure program
> declares only the core quartet (`mdk_write_byte`, `mdk_write_err_byte`,
> `mdk_float_fmt`, `mdk_float_fmt_byte`; probe-verified 2026-07-16).

| Import | Declared (`wasm_host_imports.mdk`) | Emitted when | `run.js` | `worker.js` | `compile.mjs` | Contract | Law risk |
|---|---|---|---|---|---|---|---|
| `mdk_write_byte` | ~184 | unconditional | real (accumulate, decode at end) | real (accumulate, flush on `\n`) | real (accumulate, decode at end) | one stdout byte | — |
| `mdk_write_words` | `hostImportAbiOf` | any String use | real (as `mdk_write_byte`) | same | same | `(n, a, b, c, d)`: `n` stdout bytes are left to write, and the four `i32` words hold the first sixteen of them, low byte first | — |
| `mdk_write_err_byte` | ~319 | ePutStr/panic use (its plan host key) or a coded trap emitted (`trapImportNeeded`), declared once at the late trap-import site | real (buffered; flushed on `mdk_exit` too, WH4) | real (streams + trap-copy) | real (accumulate) | one stderr byte | T1 |
| `mdk_float_fmt` / `mdk_float_fmt_byte` | ~922 | any Float use | real (`fmt12g`, `medaka_host.mjs`) | same | same (the one copy; until #543 this host held a pre-#361 `%.12g` copy) | float → cached shortest-round-trip lexeme (≡ `mdk_float_lexeme`) | N9 — **verified equivalent by review + probe battery** (the #361 ask); comments still say `%.12g` |
| `mdk_float_fixed` / `mdk_float_fixed_byte` | `hostImportSigOf` | `floatToFixed` use (its plan host key `mdk_float_fixed`) | real (`fmtFixed`, `medaka_host.mjs`) | same | same | digit count `k` (0..100) and a double → cached exact fixed-point text (ties to even), byte length back; the module copies the bytes via `mdk_float_fixed_byte` | — (exact decimal expansion; equal to the C runtime's `toFixed` on 150,477 fuzzed doubles) |
| `mdk_float_sig` / `mdk_float_sig_byte` | `hostImportSigOf` | `floatToSignificant` use (its plan host key `mdk_float_sig`) | real (`fmtSignificant`, `medaka_host.mjs`) | same | same | digit count `k` (1..100) and a double → cached exact `%.*g` text (ties to even, fixed or exponent notation, trailing zeros dropped), byte length back; the module copies the bytes via `mdk_float_sig_byte` | — (exact decimal expansion; equal to the C runtime's `toSignificant` on the 17,923-case differential of its slice) |
| 14 unary libm (`mdk_cbrt exp log log2 log10 sin cos tan asin acos atan sinh cosh tanh`) | `hostImportAbiOf` | that extern's use (its plan host key) | real (`Math.*`) | real | real (`Math.*`) | transcendental | N4-adjacent: JS `Math.*` vs C libm sub-ULP (ledgered class) |
| `mdk_pow` / `mdk_atan2` / `mdk_hypot` | `hostImportAbiOf` | that extern's use (its plan host key) | real | real | real | binary libm | same |
| `mdk_str_to_float` | ~968 | `stringToFloat` reached | real — strtod acceptance set (`mdkStrToFloat`, `medaka_host.mjs`) | same | same (the one copy; was raw `Number()` before #543) | parse path-channel bytes; latch ok | **WH2 ✅ FIXED** (#370) |
| `mdk_str_to_float_ok` | ~969 | `stringToFloat` reached | real — ok flag of the last parse | same | same (**absent** until #543 → LinkError at instantiate) | did that parse succeed? | **WH2 ✅** (#370; `Some nan` needs a channel NaN cannot carry) |
| `mdk_path_reset` / `mdk_path_push` | ~1106–1107 | `readFile`, `readFileBytes`, `writeFile`, `writeFileBytes`, `rename`, `listDir`, `statFile`, `fileExists`, `canonicalizePath`, `getEnv`, `stringToFloat` reached | real | real | real | guest→host byte channel (`rename` pushes its source and then its destination, without a reset between) | — |
| `mdk_grant_reset` / `mdk_grant_push` | `hostImportAbiOf` | a file extern whose path is an authority (`readFile`, `readFileBytes`, `writeFile`, `writeFileBytes`, `rename`, `listDir`, `statFile`, `fileExists`, `canonicalizePath`), `fetchText`, or a declared file or `Net` bound, reached | real | real | real | guest→host grant channel: reset, then each element's bytes, each element ended by `push(-1)`; no element is the whole domain. `push(-2)` ends the grant pushed so far and starts the next, which is how `rename` passes the grant of each path. The next operation that takes one, or bound entry, takes the grant (`rename` both); an operation that finds none is refused | confinement |
| `mdk_read_file` / `mdk_file_exists` / `mdk_get_env` | ~1108–1110 | `readFile` and `readFileBytes` / `fileExists` / `getEnv` reached, each its own key | real (Node fs/env) | `fs` real over a per-run in-memory vfs (empty at the start of each run; a missing path is `Err "ENOENT: no such file or directory, open '<path>'"`); `get_env` a capability error (`env` withheld) | **real vfs** (`read_file`/`file_exists` read the in-memory vfs — this seam FEEDS the compiler its sources); `get_env` → empty | 1/0 + cached result bytes; the file reads confine the path first (a refusal is 0 with its text as the result), and `mdk_file_exists` answers 2 for a refusal, which the guest panics with | capability, confinement |
| `mdk_canonicalize_path` | `hostImportAbiOf` | `canonicalizePath` reached | real (`realpath(3)`) | real over the vfs (`/` + the vfs key) | real over the source vfs | confine, then 1 + the canonical path as the result (`Ok`); 0 + the error, or `ENOTCAPABLE: ` and the refusal text, as the result (`Err`) | confinement |
| `mdk_file_bound_enter` / `mdk_file_bound_exit` | `hostImportAbiOf` | a declared file or `Net` bound (`$withFileReadBound`/`$withFileWriteBound`/`$withNetBound`) reached; this target starts no program, so an `Exec` bound (`$withExecBound`) lowers to its body alone | real | real | real | `enter(kind, keep)` takes the pushed grant as a bound of its kind (0 `FileRead`, 1 `FileWrite`, 3 `Net`); an empty grant, or an equal active bound of the kind, adds no restriction. `keep` 1 (off a tail position) always records a frame that `exit` pops; `keep` 0 (a tail position) records one only when it restricts and answers whether it did, so a re-entered bound keeps its body's tail call (`mdk_with_file_bound`) | confinement |
| `mdk_args_count` / `mdk_arg_len` / `mdk_arg_byte` | ~1111–1113 | `args` reached | real (`MDK_ARGS`) | refused at `check`; capability error (`args` withheld) | real (guest argv = the `compile`/`hover`/`complete` call) | argv marshaling | capability |
| `mdk_read_line` / `mdk_read_all` / `mdk_read_exactly` | `hostImportAbiOf` | `readLine` and `readLineOpt` / `readAll` / `readExactly` reached (`readLine` and `readLineOpt` share a key) | real (fd 0 through `createHost`'s `stdin` source: `fs.readSync`, blocking, `EAGAIN` retried) | withheld (`stdin` is not granted) | withheld | one host-side buffer behind all four readers, as the C `stdin` stream is; the source returns bytes and zero bytes is end of input, which stays end. `mdk_read_line` answers 1 with the line on the result channel (only `\n` ends it; a final unterminated line counts) or 0 at end with nothing read; `readLine` takes the empty result, `readLineOpt` takes `None`. `mdk_read_all` drains the buffer. `mdk_read_exactly(n)` answers 1 with `n` bytes, or 0 when fewer remain, consuming them; `n <= 0` is an empty 1. Bytes are read as UTF-8 by the guest, each ill-formed sequence one U+FFFD | capability |
| `mdk_os_entropy` | `hostImportAbiOf` | `osEntropyBytes` reached | real (`crypto.getRandomValues`, in chunks of at most 65,536 bytes) | real (the same) | withheld (the compiler host grants no `Rand`) | 1 + the n random bytes on the result channel; 0 + native's panic text for a negative or oversized count, which the guest panics with (`$mdk_refused_panic`) | entropy |
| `mdk_fetch_text` | `hostImportAbiOf` | `fetchText` reached | real, edge profile only (`net` slice; `fetch` from `createHost`'s options, default `globalThis.fetch`); answers a promise, so it runs only under JSPI and otherwise raises the named JSPI `CapabilityError` | withheld (`Net` is not granted) | withheld | the url on the path channel, its grant on the grant channel; the url is judged as text against the grant and every `Net` bound entered (0 + `ENOTCAPABLE: …`, with no `fetch` call), and when one of them leaves some url out the request is made with `redirect: "manual"` and a redirect is 0 + `ENOTCAPABLE: …`; 1 + the body of a 2xx response on the result channel (decoded leniently when not valid UTF-8); 0 + `<status> <statusText>` (just `<status>` when the text is empty) for any other status, or the failure's message when no response arrives or the URL is not an absolute `http:`/`https:` URL (no `fetch` call is made for any other scheme, `file:` included) | edge-only, confinement |
| `mdk_executable_path` | `hostImportAbiOf` | `executablePath` reached | real (`createHost`'s `executablePath`, which `test/wasm/run.js` sets to the absolute path of the module) | withheld (`Env` is not granted) | the empty path (the `env` host answers no module path) | 1 + the path on the result channel; `""` when the host was given none | capability |
| `mdk_result_len` / `mdk_result_word` | ~1114–1115 | `readFile`, `readFileBytes`, `writeFile`, `writeFileBytes`, `rename`, `listDir`, `statFile`, `fileExists`, `canonicalizePath`, `getEnv`, `readLine`, `readLineOpt`, `readAll`, `readExactly`, `osEntropyBytes`, `executablePath` reached | real | real (the `fs` slice's result channel) | real | the length of the cached result, and its four bytes from an offset as an `i32`, low byte first, a byte past the end 0 | — |
| `mdk_exit` | `hostImportAbiOf` | `exit` use (its plan host key) | real (`ExitSignal` unwind, flush stdout then stderr, exit) | refused at `check`; capability error (`exit` withheld) | real (`ExitSignal` unwind) | flush + exit | T1/WH4 ✅ (#376) |
| `mdk_wall_time_sec` / `mdk_monotonic_sec` / `mdk_sleep_ms` | `hostImportAbiOf` | `wallTimeSec` / `monotonicSec` / `sleepMs` use, each its own plan host key | real (the host's wall clock, its monotonic clock; sleep is a `Suspending` timer under JSPI, else a blocking wait on a shared cell) | wall and monotonic reads real; sleep is a `Suspending` timer under JSPI (no isolation needed), else real only when the page is cross-origin isolated, else a named capability error | real (same keys; never sleeps, present to avoid a LinkError) | f64 seconds; f64 seconds; sleep `i64` ms, non-positive returns at once | — |
| `mdk_write_file_reset` / `_push` / `_commit` | ~1223–1225 | `writeFileBytes` reached (`writeFile` reaches `_reset` and `_push` too) | real | real over the per-run vfs (`fs` slice) | real over the source vfs (`fs` slice) | streamed file write; the commit confines the path in write mode first | WH3 ✅ (#375) |
| `mdk_write_file` | `hostImportAbiOf` | `writeFile` reached | real (Node fs) | real over the per-run vfs | real over the source vfs | `writeFile`'s commit: the bytes streamed with `mdk_write_file_push` go to the path on the path channel, confined `(entry 0, write 1)`; 1, or 0 + the error text as the result. A file the write creates reads `0o644` on `MemoryVfs` | confinement |
| `mdk_append_file` | `hostImportAbiOf` | `appendFile` reached | real (`fs.appendFileSync`) | real over the per-run vfs (the file is created when absent, at `0o644`; an existing file keeps its mode) | real over the source vfs | `appendFile`'s commit: the bytes streamed with `mdk_write_file_push` are appended to the path on the path channel, confined `(entry 0, write 1)`; 1, or 0 + the error text as the result | confinement |
| `mdk_rename` | `hostImportAbiOf` | `rename` reached | real (`fs.renameSync`) | real over the per-run vfs (a file replaces a file; a directory moves with its entries) | real over the source vfs | `rename(srcLen)`: the path channel holds the source's `srcLen` bytes and then the destination's; the source is confined under the first grant and the destination under the second, each `(entry 1, write 1)`, source first; a source that is a symbolic link is then refused, as native's `rename` refuses one (the host has no `renameLink`, so a wasm program moves no link); 1, or 0 + the refusal or error text | confinement |
| `mdk_make_dir` | `hostImportAbiOf` | `makeDir` reached | real (`fs.mkdirSync`, mode `0o755`) | real over the per-run vfs (the parent must be a directory; `EEXIST` when the entry exists, a file or a directory) | real over the source vfs | confined in entry mode `(1, 1)`, so a link as the last component is the entry, which exists; 1, or 0 + the refusal or error text | confinement |
| `mdk_remove_file` | `hostImportAbiOf` | `removeFile` reached | real (`fs.unlinkSync`) | real over the per-run vfs (`EISDIR` for a directory, `ENOENT` when absent) | real over the source vfs | confined in entry mode `(1, 1)`, so a link as the last component is removed itself; 1, or 0 + the refusal or error text | confinement |
| `mdk_remove_dir` | `hostImportAbiOf` | `removeDir` reached | real (`fs.rmdirSync`) | real over the per-run vfs (`ENOTEMPTY` when it has entries, `ENOTDIR` for a file) | real over the source vfs | confined in entry mode `(1, 1)`; 1, or 0 + the refusal or error text | confinement |
| `mdk_write_file_mode` | `hostImportAbiOf` | `writeFileMode` reached | real (`fs.openSync(p, 'w', mode)` then `fs.fchmodSync`, before the bytes) | real over the per-run vfs (the mode is stored at the write, even over an existing file) | real over the source vfs | `writeFileMode`'s commit, arity 4 (path, mode, contents, grant): the bytes streamed with `mdk_write_file_push` go to the path, confined `(entry 0, write 1)`, and the file is left at `mode & 0o7777`; 1, or 0 + the error text | confinement |
| `mdk_file_mode` | `hostImportAbiOf` | `fileMode` reached | real (`fs.statSync`, the mode field) | real over the per-run vfs (the stored mode; default `0o644`, a directory `0o755`) | real over the source vfs | the stat `mdk_stat_file` takes, confined `(0, 0)`; `fileMode` reads field 4 through `mdk_stat_field`; 1, or 0 + the error text | confinement |
| `mdk_is_symlink` | `hostImportAbiOf` | `isSymlink` reached | real (`fs.lstatSync`, `isSymbolicLink`) | real over the per-run vfs (it has no links, so an entry that exists is not one and a missing path is `ENOENT`) | real over the source vfs | confined in entry mode `(1, 0)`, so a link is judged itself; 2 for a link, 1 for none, or 0 + the refusal or error text | confinement |
| `mdk_set_file_mode` | `hostImportAbiOf` | `setFileMode` reached | real (`fs.chmodSync`; a link is refused with `ENOTSUP`, as native refuses one, rather than followed) | real over the per-run vfs (the stored mode of an existing file or directory) | real over the source vfs | `setFileMode(mode)`: confined in entry mode `(1, 1)`; a mode above `0o7777` is `EINVAL`; 1, or 0 + the refusal or error text | confinement |
| `mdk_make_temp_dir` | `hostImportAbiOf` | `makeTempDir` reached | real (`fs.mkdtempSync` under `TMPDIR`, else `/tmp`, made absolute) | real over the per-run vfs (a directory at `0o700` under `TMPDIR`, else `/tmp`, which the vfs creates when absent) | real over the source vfs | the prefix on the path channel, no grant (the row is the whole `FileWrite` domain); a `/` in the prefix is `EINVAL`; 1 + the absolute path as the result, or 0 + the error text | — |
| `mdk_read_link` | `hostImportAbiOf` | `readLink` reached | real (`fs.readlinkSync`) | real over the per-run vfs (it has no links, so an entry that exists is `EINVAL` and a missing path `ENOENT`) | real over the source vfs | confined in entry mode `(1, 0)`, so a link is read itself; 1 + the link's text as the result, or 0 + the refusal or error text | confinement |
| `mdk_create_symlink` | `hostImportAbiOf` | `createSymlink` reached | real (`fs.symlinkSync`; the target is stored as written, never resolved) | real over the per-run vfs (it can hold no links: an existing path is `EEXIST`, a missing parent `ENOENT`, anything else `EPERM`) | real over the source vfs | `createSymlink(targetLen)`: the target's bytes, then the path's, on the path channel, split at `targetLen`; only the path is confined, in entry mode `(1, 1)`; 1, or 0 + the refusal or error text | confinement |
| `mdk_set_modified_time` | `hostImportAbiOf` | `setModifiedTime` reached | real (`fs.utimesSync`, which follows links, access and modification time alike) | real over the per-run vfs (the stored time of an existing file or directory, in seconds with the fraction) | real over the source vfs | `setModifiedTime(seconds)` with the time as an f64: confined `(0, 1)`; a time that is not finite, is negative or is `9.0e18` or more is `EINVAL`; 1, or 0 + the refusal or error text | confinement |
| `mdk_fsync` | `hostImportAbiOf` | `fsync` reached | real (`fs.fsyncSync` on a read-only open) | real over the per-run vfs (`ENOENT` unless the path exists; a file or a directory) | real over the source vfs | confined `(0, 1)`; 1, or 0 + the refusal or error text | confinement |
| `mdk_list_dir` | `hostImportAbiOf` | `listDir` reached | real (`fs.readdirSync`) | real over the per-run vfs | real over the source vfs | confined `(0, 0)`; 1 + the entry names as the result, each followed by a NUL byte and in byte order of their UTF-8 (native's order is the directory's, reversed), or 0 + the error text | confinement |
| `mdk_stat_file` / `mdk_stat_field` | `hostImportAbiOf` | `statFile` reached | real (`fs.statSync`) | real over the per-run vfs (a directory reads size 0, mtime 0, mode `0o755`; a file the vfs holds its stored mode, default `0o644`) | real over the source vfs | `mdk_stat_file` confines `(0, 0)` and takes the stat, answering 1 or 0 + the error text; `mdk_stat_field(i)` reads its field `i` as an f64: 0 size, 1 is-directory, 2 is-file, 3 mtime in seconds with their fraction, 4 permission bits | confinement |
| `mdk_write_int` / `mdk_write_bool` | ~53–54 | **never** (dead W2 scaffold; verified unreferenced) | absent | absent | n/a (never emitted in ref mode) | legacy | — |

**The in-memory vfs (`MemoryVfs`, `playground/medaka_host.mjs`).** The worker's
per-run vfs and the compiler's source vfs share one path model. The vfs root is
also the working directory, so `.` and `/` both name it and `a.txt` and `/a.txt`
are one file, as they are for a native program run from `/`; this is a model
choice, not a defect. The empty path names nothing, as on native (`open`, `access`
and `realpath` find no entry): `listDir ""`, `statFile ""` and `readFile ""` are
each an `Err`, `fileExists ""` is `False`, and `canonicalizePath ""` is an `Err`. Empty
and `.` components are dropped and `..` steps up a level, never above the root, so
`./a.txt`, `.//a.txt` and `a.txt` are one file. Every component that a `/`
follows must be an existing directory. The root always exists. Another directory
exists only when an entry the vfs was built with lies under it, since no call a
program can make creates one. So `fileExists "."` is `True`, and `readFile "."`,
a write into a directory that does not exist, and a write to a directory are each
an `Err`. The error texts are Node's, as on `run.js`: `ENOENT: no such file or
directory, open '<path>'`, `EISDIR: illegal operation on a directory, read`, and
`ENOTDIR: not a directory, open '<path>'`; a component past 255 bytes is
`ENAMETOOLONG`. Native prints the C library's text with the path named after the token,
for example `ENOENT: <path>: No such file or directory`. The token before the first
`:` is native's on both hosts; `MemoryVfs` differs for a path that ends in `/` or `/.`. A file's permission bits are stored per file:
a file made without a mode reads `0o644`, a mode given at write sticks, an overwrite
without one keeps it, and a rename carries it; a directory reads `0o755`. Pinned by
`playground/medaka_host_test.mjs` probes (e), (g), (l), (m) and (p).

**Confinement (EFFECTS-SEMANTICS §7).** The host confines every file operation
the way `runtime/medaka_rt.c` does: `confine` in `playground/medaka_host.mjs`
ports `mdk_judge` and the functions under it. A path is read by its text, each
element's directory is taken by its canonical form, and the rest of the path
is walked beneath that directory over the vfs (EFFECTS-SEMANTICS §2.3); the
operation's grant and then each active bound of its mode must admit the path,
and those that name a place must name the same one. A canonical form, which an
element is taken by and which judges a path under `/proc` or one of `/dev/fd`,
`/dev/stdin`, `/dev/stdout` and `/dev/stderr`, is the
`realpath` of the path's longest prefix that resolves, then the
rest, which may hold no `..` and whose first component must be absent. The
host holds nothing between its check and its call, so a place is a canonical
path's text, and a walk the vfs fails is the call's own error: no call is
made by a name the walk did not reach. A name the vfs cannot look at is not
known to be absent, and fails the walk; a place whose text is longer than
the system reads is such a name, where native, which holds directories,
judges it. A refusal is the native text:
an `Err` from a `Result` extern is `ENOTCAPABLE: <path> is outside the granted
authority ["e1", "e2"]`, and a panic from `fileExists` or `pathEntryExists` is the same text without
the token. The vfs
supplies `realpath`, `lexists`, `lstatKind` and `readlinkBytes` (`run.js`:
`fs.realpathSync.native`, `lstat`, `readlink`;
`MemoryVfs`: no symbolic links). All take and return byte strings, one char
per byte, and every comparison and length is over those bytes, as `strcmp`,
`strncmp` and `strlen` are in the C runtime: two directories whose names are
not UTF-8 stay distinct, where text decoded with U+FFFD would make them equal.
`canonicalizePath` hands the guest a resolved name that is not UTF-8 with each
ill-formed subpart as U+FFFD, as native's `mdk_str_lossy` does. A bound entered
with no grant pushed refuses every path of its mode, as an operation with no
grant does. A path holding a NUL byte is refused with `Err "EINVAL: …"` before
the grant is judged (`fileExists` and `pathEntryExists` answer `False`), as native does. The known
differences from native are three. The worker's vfs has no symbolic links. The
host measures lengths against Linux's `PATH_MAX`, 4096 bytes, where a native
build on macOS has 1024. A place whose text reaches that length fails the
call (above).
Each operation is judged as one on an entry or by what its path leads to, and
as a read or a write, as `runtime/medaka_rt.c` judges it. As `(entry, write)`:
`readFile`, `readFileBytes`, `fileMode`,
`fileExists`, `canonicalizePath`, `listDir` and `statFile` are `(0, 0)`; `writeFile`,
`appendFile`, `writeFileBytes`, `writeFileMode`, `fsync` and `setModifiedTime` are `(0, 1)`; `makeDir`,
`removeFile`, `removeDir`, `createSymlink` and `createPrivateEntryRaw` are `(1, 1)`, and so is
`rename` on both paths. An entry operation on a path that ends in a name and
then `/` is judged both ways, by what the path leads to and by the entry
(EFFECTS-SEMANTICS §2.3), and the host then calls by the path as written, so
the system answers for the spelling. `setFileMode` is `(1, 1)`, and `isSymlink`,
`readLink` and `pathEntryExists` are `(1, 0)`, for a path that ends in a name;
for any other spelling they are judged by what the path leads to. A `Net` bound is judged by `urlRefusal`
alone: the grant and each active `Net` bound must admit the URL as text, and a
pattern the URL `fetch` makes of it too, with no file system.

`pathEntryExists` uses a read grant and inspects the final directory entry. A dangling or
looping link is present. A trailing slash or dot requires the preceding directory to resolve.

Grant and bound state belong to one run:
`reset()` clears them, and a trap ends the run, so a frame a trap unwinds
through is never seen by a later run. Pinned by the wasm arm of
`confine_case` in `test/native_fixtures/run.sh` (`lossy_names` for the bytes) and
`playground/medaka_host_test.mjs` probes (k) and (q).

**Not imports: `ioPoll`, `ioWatch` and `ioWatchEnd`.** No host binds descriptor
readiness, and these declare no `env.*` import. The emitter lowers them inline (`emitLeafExternRef`
in `compiler/backend/wasm_emit.mdk`): the arguments are evaluated left
to right, as native evaluates them, and the call then stops with
`runtime error [E-WASM-NO-BINDING]: ioPoll: descriptor readiness has no wasm
binding …` and exit 1 on every host (the `Net` and `Stdin` bindings are #3666).
The stop is at run time, not at build time, because the async scheduler names
`ioWatch` and a clock-only async program must still build. Pinned by the
`wasm_poll_order` and `wasm_poll_stdin` fixtures of `test/diff_async_test.mdk`;
ledgered as the wasm `TrapStub` rows of the three in `compiler/backend/extern_catalog.mdk`.

### 3.1 The `jsffi` import module: user `js` bindings

A user `extern` with a `bind js "<name>"` clause, reached under a `wasmgc/*`
target, is a function import from the module **`jsffi`**, never from `env`. A
user name therefore cannot collide with a runtime `mdk_*` key, and
`checkImportKeys` keeps judging `env` alone. The set of imports is one fact,
the `jsImports` field of `EmitPlan` (`compiler/backend/emit_plan.mdk`), computed by the same
walk that computes `hostKeys`: an extern named only in code the reach filter
dropped imports nothing. The emitter transcribes the plan: one import per
reached extern, in Medaka-name order.

**The import name describes the signature.** The field name is
`<jsName>:<P1>,…,<Pn>-><R>`, where each `P` and `R` is the declared head of a
parameter or of the result: `Int`, `Float`, `Bool`, `Char`, `String`, `Array`
(always `Array Int`), `Unit`, `U8`, `U16`, `U32`, `I32`, `U64` or `I64`. For
example `extern upper : String -> <FFI "js"> String` with `bind js "jsUpper"`
imports `jsffi` `"jsUpper:String->String"`. The host learns each binding's
signature from the module (`WebAssembly.Module.imports`), so it needs no side
table and cannot disagree with the guest about a signature. Two Medaka names
bound to one JS name are two imports and may have different signatures.

**What crosses, per declared head.** Arguments are evaluated left to right
before anything crosses, as on native.

| Head | Wasm parameter | Wasm result | What the JS function sees and returns |
|---|---|---|---|
| `Int` | `i64` | `i64` | a `BigInt`. The guest's arguments are in `-2^62 .. 2^62 - 1`. A result outside that range stops the program with `runtime error [E-PANIC]: foreign call '<jsName>' returned a value outside Int's range …` (native's rule, FFI-ABI §2.1a). So `2^63 - 1` and `-2^63` are refused, never wrapped |
| `Float` | `f64` | `f64` | a `Number`. NaN, `-0` and the infinities cross unchanged; a NaN's payload is the engine's |
| `Bool` | `i32` (0 or 1) | `i32` | a JS boolean. The host maps a result `true` to 1 and `false` to 0. The guest reads any non-zero `i32` as `True`, as native reads a C result |
| `Char` | `i32` (the scalar value) | `i32` | a one-code-point string, so a character above the BMP is two UTF-16 units. The host returns `codePointAt(0)` of a one-code-point string. The guest refuses a result that is not a Unicode scalar value (above 1114111, or in `55296..57343`) with `runtime error [E-PANIC]: foreign call '<jsName>' returned a value that is not a valid Char …`, as native does |
| `U8` `U16` `U32` `I32` | `i32` | `i32` | a `Number` (`U32` read unsigned). The host refuses a result that is not an integer `Number` in the type's range, with a `JsBindingError` such as ``js binding `f` returned the Number 300, not U8``; it never masks or wraps |
| `U64` `I64` | `i64` | `i64` | a `BigInt` (`U64` read unsigned) |
| `String` | `i32`: the byte length | none | a JS string. The guest resets the path channel once per call (`mdk_path_reset`), then appends each `String` and `Array` argument in parameter order (`$mdk_push_path_more`); the host splits the channel by the lengths in the parameters and decodes each `String` as UTF-8, which a Medaka `String` always is. A `String` result goes to the result channel (`mdk_result_len`/`mdk_result_word`) after any copy-back words, encoded as UTF-8 |
| `Array` | `i32`: the element count, or `-1 - k` when the argument is the same array as the `k`th `Array` argument, counted from 0 | refused | a `BigInt64Array` holding the elements, 8 bytes each, little-endian two's complement on the path channel. The binding may write to it. An array given twice crosses once, and the binding receives one `BigInt64Array` in both places, so what it writes through either stands. A binding that detaches the array's buffer ends the program with a `JsBindingError`. After the call the host writes every `Array` argument's elements back, in parameter order and at the same count, to the start of the result channel, and the guest copies them into the caller's array. The copy-back is unconditional, as native's is (FFI-ABI §2.4). Before it writes any element of an array, the guest checks that every element fits `Int`. If one does not, it stops with `runtime error [E-PANIC]: foreign call '<jsName>' wrote a value outside Int's range … into an Array Int argument`, as native does. An `Array Int` result is refused on wasm as it is on native (`T-FFI-NONCROSSABLE`): native has no length channel for it, and the two targets must not give one declaration two meanings |
| `Unit` | none | none | nothing. A `Unit` argument is still evaluated, and the JS function receives no argument for it. The host ignores a `Unit` binding's return value when it is not a thenable. A thenable result (any non-null object or function with a function-valued `then`) is refused with a `JsBindingError`, for every result type, `Unit` included: a binding answers synchronously (TARGETS-DESIGN §7.6), and the guest cannot wait on a promise |

**A `String` argument is its bytes, NUL included.** A `String` containing U+0000
reaches a `js` binding intact, because the host splits the path channel by the
declared lengths. The same `String` reaches a `c` binding as a `const char*` and
is truncated at the NUL (`compiler/FFI-ABI.md` §2.3), so the two hosts differ
here by the design of the C ABI, not by a defect of either.

**String results are strict.** A JS string is UTF-16 and can hold a lone
surrogate, which has no UTF-8 encoding. The host refuses such a result (the
`isWellFormed` test) with the binding error below. It is not replaced with
U+FFFD. This matches native, where `mdk_ffi_str_in` refuses a C string that is
not UTF-8. The guest decodes the result channel with `$mdk_u8_to_str_lossy`,
the decoder every host byte channel uses. A host that keeps this rule only ever
hands it well-formed UTF-8, so the decoder never substitutes.

**When the binding throws, or answers the wrong type.** The host's wrapper
catches the exception. It ends the program at that call with the error
``js binding `<jsName>` threw: <message>``. A result of the wrong JS type ends
it the same way, with ``js binding `<jsName>` returned <what>, not <head>``.
Examples are a `Number` for an `Int`, an out-of-range `BigInt` for a `U64`, a
non-string for a `String`, or a lone surrogate. A thenable, whatever the head,
ends it with ``js binding `<jsName>` returned a thenable (a promise, or a value
with a `then` method), not <head>: a js binding must answer synchronously``.
Medaka code cannot catch any of these errors, because a foreign call cannot
fail into Medaka (FFI-ABI §4). The error unwinds the guest, and the host flushes stdout and then stderr (WH4).
`test/wasm/run.js` reports it as `runtime error: <message>` and exits 1. No
value is ever substituted.

**A binding the host was not given.** The host supplies every `jsffi` import
the module declares. An import that names a JS function the host was not given
is a stub that throws ``CapabilityError('FFI', "js binding `<jsName>` is not
supplied by this host")`` when it is called. It is not refused at
instantiation. A program that never reaches the call runs, as it does when a
host withholds an `env` slice (WH3).

Pinned by `test/wasm_jsffi_test.mdk`. Its stub host is
`test/wasm_jsffi_fixtures/stub_host.mjs`, which implements this section over
`createHost`'s channels.

---

## 4. Conformance table — wasm against every shared law

> Wasm arm of EMITTER-SEMANTICS §9, founding audit 2026-07-16 at `be6159f3`.
> A ✗/⚠ row without an issue number is a documentation bug. Probe transcripts:
> the audit's probe ledger (p-numbers below) ran native `build` vs wasm
> `build --target wasm` vs `run` on the same source.
>
> ⚠️ **Every `#N` below is an encoded claim about that issue's state — DERIVE it before
> trusting it (#438).** This table is explicitly IN SCOPE of `.claude/workstreams/WASM.md`'s
> drain-rule callout ("CLOSING AN ISSUE IS NOT DONE UNTIL THE ROWS ASSERTING IT ARE
> DRAINED"), which names this file directly in its grep. #438's own sweep (2026-07-16)
> found and fixed THREE stale rows here (R4/#374, R5/#372, Perf posture/#359 — all closed
> issues the table still described as open) even though the table's own bold/unbold
> markup is NOT a reliable state signal (verified: it marks closed issues bold when a row
> announces a fix, but also leaves some open issues unbolded and bolds `#382` once and not
> once in the same row) — so there is no cheap gate here yet; grep every `#N`, check
> `gh issue view <N> --json state`, and fix what's wrong, same as this sweep did.

| Law | Wasm status | Evidence / issue |
|---|---|---|
| R1/R2 refinement | ✅ sampled | `diff_wasm` (154) + `diff_wasm_typed` + `diff_wasm_modules` + `diff_sqlite` + `diff_compiler_engines_part*`; violations pinned in `test/engine_divergence.txt`. Both arms are now REQUIRED: the `wasm` job is a required context (since 2026-07-15 — it lives in a repo RULESET, not classic branch protection, whose endpoint 404s "Branch not protected"), and `diff_compiler_engines_part*` actually runs its wasm arm in CI as of **#597** (the `engines` shard installs wasm-tools + Node and sets `MEDAKA_REQUIRE_WASM=1`, so a missing wasm arm is `exit 1`, not a green two-engine run). ⚠ The old caveat here — "the CI `wasm` job is advisory" — was doubly wrong: it was stale, AND the real hole was elsewhere (this gate's third engine had never once run on a required check) |
| R3 — rejection fidelity | ⚠ | emitter gaps land as loud build-failure diagnostics via the subprocess seam (`buildErr`) (`build_cmd.mdk` wraps the E-PANIC — disposition conformant); quality defects: range-pattern gap prints `?`, native-only externs die as "unbound variable" — **#380** |
| R4 — totality | ✗ CONFIRMED | reachable ref-mode gaps: recursive `let..in`, refutable guard in tail arm, range patterns — **#379** (still open); the string/char-literal match-head **invalid-module** class (the forbidden third disposition; only `wasm-tools validate` makes it loud) — **#374 FIXED** by #511 (ref-mode literal switch now carries the twin's `unreachable` terminator; Int literals had the same gap and were fixed too). Row verdict stays ✗ CONFIRMED on #379 alone. Scalar-mode gaps (CRecord/W7 rows) are **unreachable from check-accepted input** — any ctor/string/closure forces ref-mode; those ledger rows are ill-typed fixtures reaching an emitter that doesn't gate on type errors |
| R5 — no UB | ⚠ | the `INT64_MIN /(−1)` engine trap is **unreachable**: every `(ref eq)` Int holds a 63-bit value, and the one way to form −2^63 — an ADD such as `intMinBound + intMinBound` — is itself the coded `E-INT-OVERFLOW` trap since #3377, so the divide is never reached. Pinned by `arith_int63_div_intmin` (its exact stderr is the `-- expect-stderr:` line `diff_wasm.sh` checks). `intMinBound / −1` is the `/` overflow trap, `arith_int63_div_overflow_{scalar,boxed}`. Residual: dispatch-chain `unreachable`s cite coherence but are invalidated under #377 collision / #324 key-space mismatch. **#372 FIXED** (`i64.trunc_f64_s` is now `i64.trunc_sat_f64_s` + a 63-bit clamp before the box seam, `wasm_preamble.mdk:1146` — see the N7 row) — no longer a residual here |
| V1–V3, V5 rep (WP1–WP3) | ✅ | ratified §8.6 encoding; typed structs + mandatory explicit discriminant; `$float` boxed f64 |
| V4/M2 — tag injectivity (WP4) | ⚠ STATIC | ctor tags = dense per-type ordinals, collision-free by construction (`br_table` — the design native #355 wants); dict-witness tags are 30-bit-truncated djb2, non-injective by construction, but `core_validate.validateDictTags` checks the masked 30-bit space over the program the wasm emitter receives (`WasmBackend`, after reach), before it writes any text, and refuses a colliding program before any binary is produced — **#377** (also the layer-17 hash-width residual's tracker), scoped per method name like the native pass. The width is the emitting backend's own: the native emitter checks only the full i64 `hashName` (`LlvmBackend`), so a pair colliding only in the 30-bit width builds natively, where its codegen is correct, and refuses under `--target wasm` |
| V6 — reflective surface (WP9) | ⚠ enumerated | `$mdk_value_add/sub/mul/div` ✅ (each Int arm calls the checked `$mdk_int_add/sub/mul/div`, so a poly-`Num` Int overflow traps exactly as the inline path does — `w_int_overflow_poly_{add,mul,div}`), `$mdk_value_div/mod` ✗ unguarded zero (**#371**), `$mdk_value_cmp`/`_num` ⚠ 3-way, NaN→EQ — reachable ONLY for the `$str`/int shapes now that relational ops call the per-op IEEE `$mdk_value_lt/le/gt/ge`(`_num`) ✅ (**#305 FIXED**; lockstep with native `mdk_value_lt/le/gt/ge`), `$mdk_value_eq` ✅ (`f64.eq` NaN/−0.0-correct; `$boxint` by value — probe-verified), `$mdk_float_rem` ✅ (exact fmod via power-of-two reduction; **#369 FIXED** by #388), `$mdk_append` ✅, hash/RNG helpers ✅ (SplitMix64/FNV constants + full-width `hashInt` verified vs `medaka_rt.c`; `$mdk_random_int` reads its span unsigned, so the full Int range draws — #3451, `test/engine_fixtures/random_int_full_span`) |
| DL1 — transcribe routes | ✅ | RKey/RDict transcribed; chain order decl-order but semantically inert while tags are distinct |
| DL2 — dict witnesses obey V4 | ✗ STATIC | **#377** (30-bit space, no check) |
| DL3 — `unreachable` under coherence | ⚠ | conformant except: witness/chain key-space mismatch under overlap through a dict param (runtime `unreachable` on a valid program — **#324**, facet added 2026-07-16) |
| N1 — 63-bit Int, overflow traps | ✅ | **#3377**: `Int` `+ - * /` and negation whose exact result leaves −2^62 .. 2^62−1 stop with `runtime error [E-INT-OVERFLOW]: <a> <op> <b> overflows Int` (a negative operand parenthesized; negation prints `-<a>`), byte-identical to native's `mdk_int_overflow`. Wasm has no overflow flag, so each operator is a checked helper (`$mdk_int_add/sub/mul/div/neg`, `intRuntimeLines` in `wasm_preamble.mdk`) called on raw i64s in BOTH modes — scalar mode never boxes, and ref mode calls it before `$mdk_box_int`. `+`/`-` of 63-bit operands are exact in i64, so the test is the sign-extend from bit 62; `*` also checks `p / a == b`, since the i64 product can itself wrap. The U types keep their plain i64 op and mask (they wrap). `$mdk_box_int` still sign-extends (the sole `$boxint` producer ⇒ "a `(ref eq)` Int holds a 63-bit value" stays a representation invariant), which is the defined result only for `shiftLeft`. Pinned by `test/wasm/fixtures/arith_int63_*` (every operator, scalar and boxed, plus the bounds that must not trap) and `test/engine_fixtures/int_overflow_bounds` |
| N1b — Int shifts | ✅ | **#3377**: `shiftLeft`/`shiftRight` call `$mdk_shift_left/right`, which follow native's `mdk_shift_left/right`: a negative amount panics (`E-PANIC: shiftLeft: negative shift <k>`), an amount of 63 or more shifts every bit out (0, or −1 for a negative `shiftRight`), and `shiftRight` is ARITHMETIC (`i64.shr_s`). Before, wasm used `i64.shr_u` and took the amount modulo 64, so `shiftRight (-4) 2` was 4611686018427387903 and `shiftLeft 1 64` was 1. Pinned by `test/engine_fixtures/int_shift_edges` and `w_int_shift_{left,right}_negative` |
| N2 — div/mod | ⚠ | inline paths guarded with coded traps, codes match (probe); poly helper arms unguarded (**#371**); `intMinBound / −1` is the `E-INT-OVERFLOW` trap and `intMinBound % −1` is 0; the `INT64_MIN / −1` engine trap is unreachable (`arith_int63_div_intmin`) |
| N3 — Int literals | ✅ | i31 / `i64.const`+box split exact over the legal range; out-of-range is a frontend reject |
| N4 — IEEE ops | ⚠ | inline `f64.add/sub/mul/div` ✅ no fast-math; `%` ✅ **exact fmod on BOTH the inline and poly paths** — **#369 FIXED** by #388 (`53f63fbd`), which landed N4 as ONE cross-engine semantics with native #345: `$mdk_float_rem` is the libm power-of-two reduction (`wasm_preamble.mdk:1024-1046`) and `$mdk_value_mod`'s Float arm routes to it (`:730-734`); re-verified 2026-07-16 with 36 probes (inline+poly × 6 cases × 3 engines, incl. `1.0e17 % 3.0` → `1.0` and `1.0e300 % 1.0e-300`), pinned by `test/wasm/fixtures/polynum_mod_float{,_large,_neg}.mdk`. **Residual ⚠ (NOT the old S0):** transcendentals are JS `Math.*` host imports (sub-ULP vs C libm, ledgered class — §3 row 14) |
| N5 — IEEE compare, uniformly | ✅ | inline predicates ✅ (probe: `nan==nan` False, `/=` True, `<`/`<=` False; `-0.0` prints/compares right); `$mdk_value_eq` ✅; the type-lost relational path **#305 FIXED** — `$mdk_value_lt/le/gt/ge`(`_num`) answer a `$float` operand with a direct `f64` predicate (IEEE, False at NaN) and use the 3-way only for `$str`/int, **in lockstep with native** |
| N6 — total-order story | ✅ | **DECIDED + IMPLEMENTED 2026-07-16 (#360)**: `compare`/`min`/`max`/`sort` at Float = IEEE-754 totalOrder (−NaN < −inf … +inf < +NaN). Implemented ONCE, in `impl Ord Float` (`stdlib/core.mdk`) — it is prelude Medaka, not backend code, so wasm inherits it with no `wasm_emit.mdk` change and no divergence surface. Derived `<`/`<=`/`>`/`>=` stay primitive IEEE on every path (all four False at NaN): the impl explicitly overrides them, since Ord's DEFAULTS would derive them from `compare` and re-open **#305**. `min`/`max` keep the compare-derived defaults on purpose. **VERIFIED on wasm** 2026-07-16: `medaka build --target wasm` of `test/build_diff_fixtures/float_totalorder_nan.mdk` under `node test/wasm/run.js` is **byte-identical to eval, the Core IR interpreter and native** across all 38 cells (26 totalOrder laws + the 12 N5 cells, all False). ⚠ But **not GATE-pinned on the wasm arm**: the fixture is prelude-bearing, and every corpus in `lib_engines_differential.sh`'s union is ALSO consumed by a prelude-FREE probe gate (`diff_compiler_llvm_typed.sh`, `diff_wasm.sh`/`diff_wasm_typed.sh` run bare probes over `runtime.mdk` only, and a real prelude emit hits the W6/W7 gaps — see those gates' headers), so adding a prelude-bearing fixture to any of them would break the probe gate. eval/Core IR/native ARE gate-pinned. ⚠️ This row used to cite closing this hole (a prelude-bearing 3-engine corpus) as "the wasm-arm half of #102" — verified WRONG (#438 sweep): #102 is CLOSED and is entirely about the wasm CI job ("T25") having no tracking issue, unrelated to this gate-coverage gap. Removed the citation rather than guess a replacement; this specific gap currently has no tracking issue — file one before citing a number here again |
| N7 — conversions total | ✅ **FIXED (#346/#372)** | `$mdk_float_to_int` = `i64.trunc_sat_f64_s` **then clamped** to the 63-bit `intMinBound`/`intMaxBound` before the `$mdk_box_int` seam — `trunc_sat` alone saturates to i64 bounds, which the box seam would renormalize to `−1` rather than the bound (the clamp is pinned by `float_to_int_clamp_i64`). NaN→0, ±inf/out-of-range→`intMaxBound`/`intMinBound`, no trap; eval==native==wasm. `intToFloat` ✅ (`f64.convert_i64_s`) |
| N8 — know, don't guess | ✗ STATIC (architectural) | the wasm emitter reads the Core binder and return stamps (`DeclFacts.factBinders`) for Float, numeric-polymorphic and `main`-print decisions; an untyped entry stamps row-less binders `RTValue` and takes the generic runtime-dispatched path — wasm arm of umbrella **#353** |
| N9 — one formatter, round-trip | ✅ **verified** | the three copies (`mdk_float_lexeme`, two `fmt12g`s) reviewed element-by-element + 22-case probe battery byte-identical (incl. −0.0, denormals, 3-digit exponents, 17-digit shortest) — the #361 wasm verification; WAT `f64.const` literal serialization bit-exact via the same formatter; residual: stale `%.12g` comments — **#383** |
| T1 — closed coded taxonomy | ⚠ | `E-DIV-ZERO`/`E-MOD-ZERO`/`E-INT-OVERFLOW`/`E-INDEX-OOB`/`E-NONEXHAUSTIVE-MATCH`/`E-PANIC`/`E-WASM-NO-BINDING` (an extern this target has no host binding for: `ioPoll`, §3) coded, stdout-flushed, exit-1 parity (probes; `E-INT-OVERFLOW` and the negative-shift `E-PANIC` are gate-pinned by `diff_wasm.sh`'s `-- expect-stderr:` lines and `diff_wasm_modules.sh`'s stderr compare); **uncoded engine traps reachable** via #371/#372 (WP8 violations; the #368 div-overflow corollary is FIXED — that trap is now unreachable); `CTFail` is a coded trap, better than a bare `unreachable` |
| T2 — traps ≠ values | ✅ | no catch mechanism; codes agree where coded |
| T3 — stack overflow | ⚠ unaudited | engine-reported exhaustion; not probed this audit |
| S1/S2 — tail calls / TRMC | ✅ gated | `return_call`/`return_call_ref` (fixture-asserted IR shape); TMC parity + EXPECT-TMC coverage pins (`tmc_parity`; residual #224 is the check_main leg) |
| M1 — mangling injective | ✗ STATIC | `gname` near-identity punctures + separator-ambiguous `implFnSym`, no post-mangle check — **#378** (order constraint with #324's sanitizer); #324 canonical-key symbols |
| M3 — private invisible | ✅ inherited | universal mangling shared with native (upstream of both emitters) |
| D1 — deterministic emission | ✅ | probe: byte-identical `.wasm` across rebuilds; fresh `WasmEmit` owns gap state, strings, impl-self/default state, diagnostic attribution, coded-trap imports, and selected feature/runtime/import demand; the normalized residual ambient-Ref set is ratcheted; no env/clock reads, sequential counters |
| D2/D3 — fixpoint + seed | n/a / ⚠ | wasm has no seed and no self-compile fixpoint; the wasm **self-host** (playground.wasm = the compiler on WasmGC) is linkage-gated (`assemble_check_main.sh`: parse+validate+zero undefined wrappers) but has **no fixpoint-analog behavior gate** — open D2-style assurance gap, noted in #384 |
| D4 — own-source competence | ⚠ | the D4-analog closure is "what the playground compiler emits for itself"; unaudited beyond the linkage gate |
| Perf posture | ⚠ | **#381 FIXED** by #401 (`5d82fa48`): `ctorOrdinal`'s per-(slot,branch) whole-table rescan was **CUBIC** — O(N ctors × B branches × C table), measured 7.91×/8.35× per doubling at N=400/800 on the DCE-running probe — now memoized to **1.90× (linear)**, a 53× win at N=400, proven by byte-identical WAT across 200 fixtures. ⚠ It was **never "wasm-specific"**: `llvm_emit`'s `ctorOrdinal` has the **same** scan and a **quadratic** twin (3.71/3.73 at N=1000→4000, **#408**); only the slot×branch nesting was wasm's. `indent` (**#381**'s own second finding — NOT #382) is fixed for the re-copying (8.1×) but **cannot reach linear** — the if/else chain nests arm *k* at depth *k*, so the output is inherently O(arms²) **bytes**. Residual: the #349–#352 sibling census (**#382**); enforcement — the **native** emit stage shipped (#396), and **the wasm arm is now shipped too — #359 FIXED** (2026-07-16: `diff_compiler_perf_scaling` grades the wasm emit stage, closing the O(n²) detector's own wasm gap), grading **TIME** (pure scans allocate nothing) |
| WH1 — enumerated imports | ✅ | §3 inventory (grep-complete; dead W2 scaffold imports verified never-emitted); `ioPoll` lowers inline to the coded `E-WASM-NO-BINDING` trap, no import (§3 note); the entry is `mdk_main` plus the `mdk_entry_split` marker, and an old-shape module is refused (ENTRY-ASSERT in `test/wasm/diff_wasm.sh`) |
| WH2 — C-runtime oracle | ✅ **HELD** | `mdk_str_to_float` was JS `Number()`, not strtod (`""`→`Some 0.0`, `"1.5 "`→`Some 1.5`, `"nan"`/`"inf"`→`None`, `"0x1p4"`→`None`) — **#370 FIXED**: every shim now implements the strtod acceptance set (⚠️ as
landed, #370 reached only TWO of the three — `playground/compile.mjs` was left on raw
`Number()` AND missing the new `mdk_str_to_float_ok` import, LinkError-ing the playground
dead until #543 completed it and made the gate derive its host set) (leading-ws-only, full consumption, inf/nan spellings, C99 hex floats), derived from the C oracle over a 621-case battery and pinned on all three engines by `test/llvm_fixtures/str_to_float_frontier.mdk`; `mdk_float_fmt` ✅ verified (N9 row) |
| WH3 — one key set, LinkError ban | ✅ | one host module (`playground/medaka_host.mjs`) installs every slice key on every host, withheld ones as named CapabilityError callables; `worker.js`'s missing `mdk_write_file_*` trio (#375) is the `fs` slice over its per-run vfs. The shim copies once byte-diffed across `run.js`, `worker.js` and `compile.mjs` (#543 shipped through an uncounted third copy) are gone; the import-key check (checkImportKeys) refuses an import key the host's profile does not install (a module imports only the keys its reached externs call), and `compiler/types/target_profile_host_test.mdk` pins the host's grants to the compiler's rows. Probes: `playground/medaka_host_test.mjs` (b), (c) |
| WH4 — flush discipline | ✅ | one implementation (`deliverAll` in `playground/medaka_host.mjs`, called by `runProgram` on every way out); `run.js` `mdk_exit` now delivers stderr too (#376), and its exit leaves queued pipe writes to drain. Probes: `playground/medaka_host_test.mjs` (a), (d), (h) |
| WP10 — value globals initialised strictly, once, in the carried order (language-design I1 to I6) | ✅ | one `$f.init.<module>` per module with a value, called from `start` in module order, prelude first; no lazy global, no force function, no sort. A failing initialiser aborts startup before `main` with native's stdout, stderr and exit code. Gates: `test/llvm_fixtures/eager_global_call_hidden.mdk` and its control `eager_global_call_ordered.mdk`, `eager_global_guard.mdk`, `test/build_diff_fixtures/eager_call_hidden.mdk`, `test/wasm_host_probes_test.mdk` (#543, #553, #4787) |
| WH5 — byte-channel only | ✅ | no GC ref crosses an import signature (inventory) |
| WH6 — engine baseline | ⚠ | node 24 + wasm-tools pinned in CI — **one composite-action pin** (`wasm-tools-version`/`wasm-node-version` inputs, defaulted in `.github/actions/setup-medaka/action.yml`), shared by the two jobs that install the toolchain (`wasm:` and the `engines` gate shard, #597), so the two cannot drift; playground WasmGC feature-detect still open (**#75**). The "wasm job is not a required check" caveat is **retired** — it is required (R1 row) |

---

## 5. Reading recurring wasm defects against this spec

- **"illegal cast" at instantiate** → N8/WP2: a static scalar-type guess
  committed to the Int path over a `$float` (or vice versa); find which
  registry (`cexprIsFloat` arm, float-param/ret table) missed the fact the
  typechecker knew.
- **"func N failed to validate"** → an R3 violation *class of its own*: the
  emitter produced an invalid module instead of a named `gapL` rejection.
  The `wasm-tools validate` step is the backstop that makes it loud, but the
  diagnostic names no construct — triage by minimizing the fixture.
- **"runtime error: <engine text>"** (no `[E-*]` code; `instantiate failed:` instead means the module never started) with no coded `runtime error [E-*]` line
  → WP8/T1: a raw engine trap on a path that never streamed its coded line —
  or WH3: a LinkError from a shim missing an import.
- **A large wrong number, no error** → WP2/N1 (an unnormalized `$boxint` —
  wasm-only value), or a tag leak (odd `2n+1` reading of an i31 — the
  `charCode charMaxBound` shape).
- **Wrong answer only via a HOF / only when type-lost** → the `$mdk_value_*`
  runtime helpers (WP9): the reflective surface re-implements the operation;
  check its shape arms against N4/N5/N6.
- **Works in run.js, breaks in the playground** → the two hosts run different
  profiles (`wasmgc/node` vs `wasmgc/browser-worker`): compare
  `installedKeys` in `playground/medaka_host.mjs` for the two before diffing
  the module.

## 6. Perf-profiling stage divergence — llvm vs. wasm

Relocated from `compiler/entries/profile_main.mdk`'s `wasmStage` comment block (issue
#359's second half); a pointer sentence stands at the extraction site.

WASM EMIT is the second half of issue #359: the `emit` stage (llvm_emit) and this stage
(wasm_emit) are graded separately because they diverge on complexity class, not just
constant factor. `ctorOrdinal`'s whole-table scan is SHARED by both backends, but only
wasm nests it inside a `(slot, branch)` loop — so the same shape that is quadratic on
llvm was CUBIC on wasm (#381, `O(ctors × branches × table)`, fixed by #401 for a 53x win
at N=400). A wasm regression is structurally invisible to the llvm row and vice versa;
nothing but this stage catches it.

`profile_main.mdk` mirrors `entries/wasm_emit_modules_main.mdk`'s `emitTail` (the real
wasm build path): the same `WasmEmitInput` producers fed from the same post-DCE decls
(`live`), then `emitProgram` over the Core IR. `cprog` is deliberately reused from the
`lower` stage rather than re-lowered — Core IR is backend-agnostic (both
`llvm_emit_modules_main` and `wasm_emit_modules_main` emit from the identical
`lowerProgramEmit allDecls`), and re-lowering would time lowering twice and fold it into
a stage misleadingly named "wasm-emit" (grade a stage, never a sum).

Facts a reader of the profiling code needs, which the in-source pointer also states:
- **DCE is exercised** exactly as the llvm `emit`/`lower` stages are — same caveats
  (prelude constant not subtracted, single-file/no-link) apply verbatim, so a ratio here
  is a LOWER BOUND on the true exponent.
- **No wasm toolchain is needed**: `emitProgram` renders text WAT and this stage never
  assembles or runs it, so it adds no node/wasm-tools dependency to the gate's CI shard.
  That is not the same as free: wasm_emit is ~10x slower than llvm_emit on identical
  input (~0.215s vs ~0.021s for the prelude alone, 42s vs 12s at xref N=16000).
- **Opt-in via `MEDAKA_PERF_WASM`**: this stage used to run on every gate invocation,
  which was expensive enough to make it a CI critical-path concern; shards are scheduled
  by cost, so a stage that outgrows its shard's budget gets re-priced rather than
  grandfathered — the specific dollar/minute figures from any one point in time are not
  reproduced here because they rot; re-derive current shard costs from
  `test/gate_cost_baseline.json` per `[W-SHARD-COST]` (AGENTS.md) instead of trusting a
  number in prose.
