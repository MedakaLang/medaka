# Runtime & extern strategy for the native (Stage 2.4) backend

**Status:** IMPLEMENTED, with 2 items still deferred. Value representation + calling
convention RATIFIED, String representation DECIDED, native runtime exists and is
canonical (verified live below). Still open: the `set_ref` write barrier (moot as long
as Boehm GC, non-moving, stays the collector) and the "panic unwind model" — the latter
is tracked and still genuinely open in `docs/design/RUNTIME-TRAP-UNIFY-DESIGN.md` (verified:
`stdlib/array.mdk:268` still has a bare uncoded `panic "Array.set: index out of bounds"`,
exactly the under-coded state that doc's repro matrix describes).

How Medaka's `extern` primitives (declared in [`../stdlib/runtime.mdk`](../stdlib/runtime.mdk),
were originally implemented natively in a now-removed OCaml `lib/eval.ml`'s `primitives`
table, the historical starting point for this design — that table is now
`runtime/medaka_rt.c` + `compiler/eval/eval.mdk`) get realized once the tree-walking
interpreter is replaced by a bytecode VM (Stage 2.2, since removed as off the canonical
path — see `STAGE2-DESIGN.md`) and then LLVM (Stage 2.4, now canonical). This is the
contract the native runtime must satisfy and the per-extern disposition for building it.

See [`STAGE2-DESIGN.md`](../archive/design/STAGE2-DESIGN.md) for the backend-architecture decision
(bytecode-VM-first) and [`../PLAN.md`](../PLAN.md) "North star → Stage 2".

> **Status (updated 2026-06-07; canonical flip done 2026-06-12):** the value representation + calling convention are
> **RATIFIED** (§8: Option A uniform tagged word under §8.6's abstract contract; dense
> i32 ctor-ordinal tags; uniform one-word header), and the **String representation is
> DECIDED** (§4/§7 decision 2: UTF-8 bytes + cached codepoint count). A **native
> runtime exists** (`runtime/medaka_rt.c`): `mdk_alloc` routes to Boehm `GC_malloc`
> (conservative GC, verified collecting), and the Stage-2.4 backend
> (`compiler/backend/llvm_emit.mdk`) emits the full non-GC Core IR surface plus the **entire
> native extern catalog** (slices 1–14: strings/numeric/IO/abort/arrays/char/unicode/
> args-env/file-IO + ADT-returning externs), all gated byte-identical against the
> tree-walker oracle (`test/diff_compiler_llvm{,_typed}.sh`). The three non-C-extern
> dispositions are also **DONE**: RNG = deterministic SplitMix64 (shared oracle +
> runtime); sorts = `→MEDAKA` (pure-Medaka stdlib); `hash` = `→METHOD` (`Hashable`
> typeclass); `inspect` = `→METHOD` (`inspect x = putStrLn (debug x)` in
> `stdlib/io.mdk` — the last reflective extern is gone). **Spike promoted to real backend
> (DONE 2026-06-12):** all dispatch gaps closed + self-hosting fixpoint reached (see
> `BOOTSTRAP.md` C1–C4 + `PRE-FLIP-GAPS.md`). Still deferred (soak-period items):
> the `set_ref` write barrier and the `panic` unwind model.

---

## 1. The thesis: "what language" is the *secondary* axis

The natural first question is "C or Rust for the runtime helpers?" — but that
choice is downstream of, and largely reversible relative to, three things that
actually constrain the design. The externs are not one kind of thing; sorting
them by *coupling to the runtime* (not by implementation convenience) collapses
most of the apparent difficulty:

- **~15 are single LLVM instructions** and should never be a runtime call at all.
- **~3 take Medaka closures** (sorts, array builder) — the only ones where an
  FFI callback boundary appears, and the reason to *avoid* native helpers for them.
- **~2 are structural over any value** (`hash`, `inspect`) — the only ones that
  would force runtime value-layout reflection, and the reason to push them into
  the typeclass system instead.
- **The rest (~50)** are leaf operations — scalar/string formatting, unicode,
  syscalls, RNG — pure or effectful but with no callback and no value reflection.
  These are easy in *any* native language.

So the language decision only meaningfully applies to that last bucket, and there
it is **per-helper and reversible**. The architecture is decided by §2.

## 2. The three real constraints — decide these first

These are expensive to retrofit; everything else follows from them.

### 2a. Value representation + GC allocation entry point
`PLAN.md` commits to **Boehm (conservative) GC first**. Boehm is a C library and
scans the C stack conservatively. The consequence that dominates the extern design:

> **Any extern that *returns* a Medaka value must allocate it in the GC heap with
> the correct object header — it cannot hand back a native-allocated buffer.**

`stringConcat` can't return a Rust `String`; `arrayCopy` can't return a Rust
`Vec`; `Ref` can't return a `Box`. They must call *your* `gc_alloc` and write
*your* object layout. So the runtime boundary is **C-ABI over raw pointers** no
matter what language implements the body — the ergonomic native types live
*inside* a helper, never *across* its interface. Pick the uniform value
representation (tagged word? NaN-boxing? boxed-everything?) **before** writing any
helper, because every entry in the LEAF/GC buckets below is a function of it.
**The proposal — with a recommendation — is now §8;** the spike has data.

### 2b. Closure ABI
Three externs invoke a Medaka function (`arraySortBy`/`arraySortInPlaceBy` take a
comparator, `arrayMakeWith` takes a builder). A native helper for these must call
back into compiled Medaka through the C ABI, which couples the runtime to the
**closure representation** (env pointer + code pointer) and the calling
convention. This coupling is avoidable (see §4, `→MEDAKA`) and should be avoided.

### 2c. Structural reflection
`hash : a -> Int` and `inspect : a -> <IO> Unit` traverse arbitrary values. The
*only* way to keep the native runtime free of value-layout reflection (RTTI, tag
dispatch on every field) is to not have these as reflective externs at all — route
them through the typeclass machinery you already have (see §4, `→METHOD`).

### Sequencing note
**Prototype this entire extern ABI at the bytecode-VM stage (§2.2), not at LLVM.**
The VM already forces a commitment to value representation, a C-ABI extern
boundary, and a closure layout — and it is gated **byte-for-byte against the
tree-walker oracle** per slice (`diff_compiler_eval*.sh`). So the whole runtime
strategy gets validated in the cheap setting, with a trusted reference, before any
native code generation exists. By 2.4 the ABI is already proven and the VM becomes
a *second* oracle for the native backend.

## 3. The disposition taxonomy

| Tag | Meaning |
|-----|---------|
| `INTRINSIC` | Emitted inline by codegen (one or few LLVM instructions); **no runtime call**. |
| `LEAF` | Small pure native helper, C-ABI; allocates any output via `gc_alloc`. Language is free choice (C default). |
| `UNICODE` | A `LEAF` whose logic is unicode classification/case-mapping — the one place **Rust earns its keep** (a `unicode-*` crate beats hand-rolled tables). Still C-ABI, output copied into the GC heap. |
| `IO` | Native syscall wrapper (effectful). Any language; Rust pleasant. |
| `RNG` | Native, holds RNG state across calls. |
| `GC/CTRL` | Native, intimate with the allocator / unwinder / trap path. **Must** be hand-written against the runtime internals. |
| `→MEDAKA` | **Not a native helper.** Rewrite in Medaka, compiled by our own backend — so the Medaka callback never crosses an FFI boundary. |
| `→METHOD` | **Not an extern.** Convert to a derived/dispatched typeclass method, eliminating runtime value reflection. |

## 4. The hard cases, in detail

**Sorts (`arraySortBy`, `arraySortInPlaceBy`) → `→MEDAKA`. DONE 2026-06-07** —
rewritten as pure-Medaka stdlib (`stdlib/array.mdk`), compiled by our own backend, no C
extern. A native `sort_by` would have wanted a native comparator; ours is a Medaka
closure. A native helper would have had to marshal the array to a raw `*mut Value`, wrap
a trampoline that re-enters compiled Medaka per comparison through the C ABI, and
allocate the result through the GC — i.e. `unsafe` raw-pointer code in which Rust's
`Vec`/`sort_by`/safety all evaporate at the boundary. Writing the sort *in Medaka* (a
standard mergesort over `Array`) keeps it one calling convention end-to-end, allocates
through the normal path, and is validated by the existing differential harness for free.
**This is the lever that removes the FFI-callback problem entirely.** (They were native
in the tree-walker only because OCaml's `Array.sort` was conveniently at hand.)

**`arrayMakeWith` → INTRINSIC. DONE 2026-06-07** — emitted as an inline builder loop
by `compiler/backend/llvm_emit.mdk` (`emitArrayMakeWith`): alloca-counter loop, calls the Medaka
closure `f : Int -> a` directly from the emitted loop body (code_ptr load + `call i64`)
with the tagged index, stores each result into the allocated array cell. No C extern, no
FFI boundary. `array.mdk`'s `mergeSortBy` and ~16 other sites use `arrayMakeWith` and
remain unchanged — the sort/builder cutover is now complete on the native path.

**`hash : a -> Int` → `→METHOD`. DONE 2026-06-07; per-type hashers SPECIFIED
2026-06-08** — `hash` is a derived **`Hashable`** typeclass method (combiner
`acc*33 + hash field`), replacing the structural extern; `hash_map`/`hash_set`
gained a `requires Hashable` constraint. The five PRIMITIVE impls no longer
delegate to the old structural `__hashRaw` (`Hashtbl.hash`): a type-erased native
runtime can't content-hash a boxed value (one i64 word can't tell a tagged Int
from a String pointer → equal Strings would pointer-hash differently → hash_map
String keys break). Each now calls a SPECIFIED deterministic per-type hasher
(`hashInt`/`hashChar`/`hashFloat` = a SplitMix64-finalizer mix; `hashString` =
a fold over the UTF-8 bytes eight at a time, then that mix; `hashBool` = 0/1), masked to `[0, 2^30)`
(non-negative — `hash_map` does `hash % cap`). Each is byte-identical in
`lib/eval.ml` (oracle) and `runtime/medaka_rt.c` (`mdk_hash_*`), all unsigned
64-bit so OCaml's 63-bit int can't diverge from C's uint64 — the RNG SplitMix64
playbook applied to hashing (a deliberate oracle-editing language-semantics
change). `==`/`compare`/`debug` were already typeclass methods (`Eq`/`Ord`/`Debug`),
not externs — they monomorphize / dictionary-pass at compile time; `hash` was the
lone structural straggler, so per-type hash code is now *generated + specified*,
not computed by a runtime that walks an unknown layout. Net effect: **the native
runtime needs zero knowledge of value layout** — it only ever sees opaque pointers
and scalars.

**`inspect : a -> <IO> Unit` → `→METHOD` + `IO`. DONE 2026-06-07** — `inspect`
is now `inspect x = putStrLn (debug x)` in `stdlib/io.mdk` (requires `Debug a`).
The reflective extern is gone; the native runtime has no knowledge of value layout.
No reflective extern remains — the `→METHOD` column is fully cleared.

**`Ref` / `set_ref` → `GC/CTRL`.** `Ref` allocates a one-slot mutable cell in the
GC heap; `set_ref` is a store. Under Boehm both are trivial (plain store, no
barrier). If a later precise/generational GC replaces Boehm, `set_ref` grows a
**write barrier** — isolate it now so that change is one function.

**`panic` / `exit` / `__fallthrough__` → `GC/CTRL`.** `panic` prints to stderr and
aborts (or unwinds, if you ever want catchable panics — decide the unwind model
when you pick the calling convention). `exit` is `IO`-tagged but is really a
process-control primitive. `__fallthrough__` is compiler-internal (raised on a
non-exhaustive match the checker couldn't rule out) — lower it to the same trap as
`panic` with the standard "non-exhaustive match" message.

**Strings & `stringLength` — DECIDED 2026-06-07 (§7 decision 2).** Medaka strings are
stored **UTF-8 with a cached codepoint count** (boxed cell `[ header | byte_len |
cp_count | bytes… | NUL ]`). So `stringLength` is **`INTRINSIC`** (read the cached
`cp_count` header word — the `(rep)` row below resolves this way). **`Char` rep —
DECIDED 2026-06-07 (slice 8):** `Char` = immediate codepoint word `(cp << 1) | 1`
(same low-bit-1 tagged encoding as `Int`). So `charCode` is **INTRINSIC** (identity
re-type from `LTChar` to `LTInt` — the word already carries the tagged codepoint, no
instruction emitted). Native-extern-catalog slice 1 has proven the
literal/print/`intToString` path on this layout (`runtime/medaka_rt.c`,
`llvm_emit.mdk`); slice 8 proves the Char path.

## 5. Per-extern disposition (the original design set; the live table is `compiler/backend/extern_catalog.mdk`)

### Constants & scalar conversions — `INTRINSIC`
| Extern | Signature | Disposition | Note |
|--------|-----------|-------------|------|
| `pi` | `Float` | INTRINSIC | float constant |
| `e` | `Float` | INTRINSIC | float constant |
| `intMinBound` | `Int` | INTRINSIC | constant |
| `intMaxBound` | `Int` | INTRINSIC | constant |
| `charMinBound` | `Char` | INTRINSIC | constant |
| `charMaxBound` | `Char` | INTRINSIC | constant |
| `intToFloat` | `Int -> Float` | INTRINSIC | `sitofp` |
| `floatToInt` | `Float -> Int` | INTRINSIC | `llvm.fptosi.sat.i64.f64` + clamp to the 63-bit Int bounds (#346). Truncates toward zero in range; SATURATES outside it — NaN→0, ±inf/out-of-range→`intMaxBound`/`intMinBound`. The clamp is required: the intrinsic saturates to **i64** bounds, which §8's tagged word shifts out the top (a bare `fptosi` here was poison read back as a live pointer — an ASLR infoleak) |
| `charCode` | `Char -> Int` | INTRINSIC | identity: same tagged word, re-typed `LTChar → LTInt` (slice 8) |

### Array slots — `INTRINSIC`
| `arrayLength` | `Array a -> Int` | INTRINSIC | header load |
| `arrayGetUnsafe` | `Int -> Array a -> a` | INTRINSIC | GEP + load |
| `arraySetUnsafe` | `Int -> a -> Array a -> Unit` | INTRINSIC | GEP + store |

### Pure leaf helpers (allocate output via GC; C-ABI) — `LEAF`
| Extern | Signature | Disposition | Note |
|--------|-----------|-------------|------|
| `charToStr` | `Char -> String` | LEAF | encode codepoint → UTF-8, alloc |
| `intToString` | `Int -> String` | LEAF | **DONE — native-extern-catalog slice 1** (`mdk_int_to_string` → `mdk_str_lit`; first String-returning extern, proves the §2a GC-alloc contract) |
| `floatToString` | `Float -> String` | LEAF | match `%g` rendering (see lexer float-text normalization note) |
| `stringToFloat` | `String -> Option Float` | LEAF | alloc `Some`/`None` |
| `debugStringLit` | `String -> String` | LEAF | escape rendering — `mdk_debug_string_lit` (mirrors `escape_string_lit`) |
| `debugCharLit` | `Char -> String` | LEAF | escape rendering — `mdk_debug_char_lit` (mirrors `escape_char_lit`) |
| `hashInt` | `Int -> Int` | LEAF | SplitMix64-finalizer mix, masked `[0, 2^30)` — `mdk_hash_int` (byte-identical oracle) |
| `hashChar` | `Char -> Int` | LEAF | `hashInt` of the codepoint — `mdk_hash_char` |
| `hashFloat` | `Float -> Int` | LEAF | bit-cast double → u64, mix, mask — `mdk_hash_float` |
| `hashBool` | `Bool -> Int` | LEAF | `0`/`1` — `mdk_hash_bool` |
| `hashString` | `String -> Int` | LEAF | the UTF-8 bytes eight at a time (`h = (rotl(h, 5) ^ word) * K`), mixed and masked — `mdk_hash_string` (content-hash; specified) |
| `stringToChars` | `String -> Array Char` | LEAF | alloc array |
| `stringFromChars` | `Array Char -> String` | LEAF | |
| `charFromCode` | `Int -> Option Char` | LEAF | validate codepoint range |
| `stringSlice` | `Int -> Int -> String -> String` | LEAF | codepoint-indexed |
| `stringConcat` | `List String -> String` | LEAF | single `gc_alloc` + blit; keep the amortized-O(1) behavior `PERF-NOTES.md` relies on |
| `stringIndexOf` | `String -> String -> Option Int` | LEAF | |
| `stringCompare` | `String -> String -> Ordering` | LEAF | returns `Lt`/`Eq`/`Gt` ctor |
| `stringLength` | `String -> Int` | INTRINSIC `(rep)` | **DECIDED INTRINSIC** (cached `cp_count` header read) — string rep locked 2026-06-07, §7 decision 2 |
| `arrayMake` | `Int -> a -> Array a` | LEAF | alloc + fill (opaque slots; no reflection) |
| `arrayCopy` | `Array a -> Array a` | LEAF | |
| `arrayBlit` | `Array a -> Int -> Array a -> Int -> Int -> Unit` | LEAF | memmove of slots |
| `arrayFill` | `a -> Array a -> Unit` | LEAF | |
| `arrayFromList` | `List a -> Array a` | LEAF | walk list, alloc array |

### Unicode (best in Rust) — `UNICODE`
| `charIsAlpha` | `Char -> Bool` | UNICODE | |
| `charIsSpace` | `Char -> Bool` | UNICODE | |
| `charIsUpper` | `Char -> Bool` | UNICODE | |
| `charIsLower` | `Char -> Bool` | UNICODE | |
| `charIsPunct` | `Char -> Bool` | UNICODE | |
| `charToUpper` | `Char -> Char` | UNICODE | case mapping |
| `charToLower` | `Char -> Char` | UNICODE | case mapping |
| `stringToUpper` | `String -> String` | UNICODE | full-string case mapping, alloc |
| `stringToLower` | `String -> String` | UNICODE | |

### IO / syscalls — `IO`
A file extern whose path is an authority (every `FileRead path`/`FileWrite path` row
of `stdlib/runtime.mdk`; the rows below marked *grant*) takes, after its value
arguments, the authority the type checker granted for each path
(`docs/spec/EFFECTS-SEMANTICS.md` §8): a `List String` of domain elements, Nil for
the whole domain. Its C symbol takes one trailing `long long` per path, so `rename`
takes two. Elaboration saturates every use, so no backend sees a partial one.
The C runtime's `mdk_confine` (and the interpreter's `confinePath` in
`compiler/eval/eval.mdk`, which follows the same rules) refuses a path whose
canonical form no granted element admits (`EFFECTS-SEMANTICS.md` §2.3): an
`Err` naming the path and the grant, or a panic from `fileExists`. Nil skips the check, so a bare-label call costs nothing.
The WasmGC host imports carry the path alone and do not confine.

| `putStr` | `String -> <IO> Unit` | IO | |
| `putStrLn` | `String -> <IO> Unit` | IO | |
| `ePutStr` | `String -> <IO> Unit` | IO | stderr |
| `ePutStrLn` | `String -> <IO> Unit` | IO | stderr |
| `readLine` | `Unit -> <IO> String` | IO | |
| `readLineOpt` | `Unit -> <IO> Option String` | IO | `None` at EOF |
| `readAll` | `Unit -> <IO> String` | IO | all of stdin |
| `readFile` | `String -> <IO> Result String String` | IO | grant |
| `writeFile` | `String -> String -> <IO> Result String Unit` | IO | grant |
| `appendFile` | `String -> String -> <IO> Result String Unit` | IO | grant |
| `fileExists` | `String -> <IO> Bool` | IO | grant |
| `listDir` | `String -> <IO> Result String (List String)` | IO | grant |
| `args` | `Unit -> <IO> List String` | IO | program args |
| `getEnv` | `String -> <IO> Option String` | IO | |
| `wallTimeSec` | `Unit -> <IO> Float` | IO | `gettimeofday` |
| `assert_snapshot` | `String -> String -> <IO> Unit` | IO | test-harness only; may stay tree-walker-only and not ship in the native runtime |

### RNG — `RNG`  *(DONE 2026-06-07: deterministic SplitMix64, shared `lib/eval.ml` oracle + `runtime/medaka_rt.c`, seeded → byte-identical streams)*
| `randomInt` | `Int -> Int -> <Rand> Int` | RNG | holds state |
| `randomBool` | `Unit -> <Rand> Bool` | RNG | |
| `randomFloat` | `Unit -> <Rand> Float` | RNG | |
| `randomChar` | `Unit -> <Rand> Char` | RNG | |
| `setSeed` | `Int -> <Rand> Unit` | RNG | seeds the state |

### GC / control — `GC/CTRL`
| `Ref` | `a -> Ref a` | GC/CTRL | alloc one-slot cell |
| `set_ref` | `Ref a -> a -> Unit` | GC/CTRL | store; **add write barrier if GC changes** |
| `panic` | `String -> a` | GC/CTRL | stderr + abort/unwind |
| `exit` | `Int -> <Panic> Unit` | GC/CTRL | process exit |
| `__fallthrough__` | `Unit -> a` | GC/CTRL | non-exhaustive-match trap (compiler-internal) |

### Rewrite in Medaka (no native helper) — `→MEDAKA`  *(sort logic DONE 2026-06-07 in `stdlib/array.mdk`; `arrayMakeWith` native treatment + dead-sort-extern cleanup pending — see PLAN.md)*
| `arraySortBy` | `(a -> a -> Ordering) -> Array a -> Array a` | →MEDAKA | comparator is a Medaka closure |
| `arraySortInPlaceBy` | `(a -> a -> Ordering) -> Array a -> Unit` | →MEDAKA | |
| `arrayMakeWith` | `Int -> (Int -> a) -> Array a` | →MEDAKA | builder is a Medaka closure |

### Convert to typeclass (no extern) — `→METHOD`  *(both DONE 2026-06-07)*
| `hash` | `a -> Int` | →METHOD | ✅ derived `Hashable` |
| `inspect` | `a -> <IO> Unit` | →METHOD + IO | ✅ `inspect x = putStrLn (debug x)` in `stdlib/io.mdk` |

### Disposition totals
`INTRINSIC` 13 · `LEAF` 18 · `UNICODE` 9 · `IO` 16 · `RNG` 5 · `GC/CTRL` 5 ·
`→MEDAKA` 3 · `→METHOD` 2  = **71**.  *(2026-06-07: `stringLength` reclassified
`LEAF`→`INTRINSIC` when the string rep was locked with a cached codepoint count, §7
decision 2. **Implementation status: all dispositions DONE** —
INTRINSIC/LEAF/UNICODE/IO/GC-CTRL ported via spike slices 1–14;
RNG via SplitMix64; →MEDAKA via stdlib; `hash` →METHOD via `Hashable`.)*

After applying `INTRINSIC` (no call), `→MEDAKA` (compiled Medaka), and `→METHOD`
(typeclass), the **actual native runtime is ~53 leaf functions** — and every one
is C-ABI over opaque pointers/scalars with **no callbacks and no value-layout
reflection**.

## 6. Language recommendation for the native surface

- **`LEAF` / `IO` / `RNG` / `GC/CTRL`:** **C is the frictionless default** — Boehm
  is C, the boundary is C-ABI, the GC/`gc_alloc`/header code is C-shaped. Choose
  Rust per-helper where its internal logic is non-trivial and self-contained
  (parsing, `listDir`, RNG), but expose `#[no_mangle] extern "C"` over raw
  pointers and copy any output into the GC heap. The choice is **reversible
  per-function**, so don't over-invest in it up front.
- **`UNICODE`:** prefer **Rust** (`unicode-*` crates) — materially better than
  hand-rolled C tables, and the inputs/outputs are scalars/owned strings that copy
  cleanly into the GC heap.
- **Do not** reach for Rust expecting `Vec`/`HashMap`/`sort_by` "for free" — they
  cannot cross the C-ABI/GC boundary; that intuition does not transfer (this is
  exactly why the sorts are `→MEDAKA`).

## 6a. Targets, capability interfaces & stdlib stratification (decided 2026-06-06)

Medaka ships as **one language, one core, identical semantics**, parameterized by a
**target = (available capability set) × (backend)**. NOT full Roc-style platforms;
NOT separate forked language variants. The ratified middle path:

- **Capability-interface model.** The runtime surface is a *parameter*, expressed as
  effect-labeled extern declarations bound per target — not a stdlib hardcoded into
  the compiler. The same effect-labeled extern (`fetch`, `readFile`) binds to a C
  function on native and a host import on WASM: same signature/semantics, different
  glue. (This is the platform abstraction of [`../CAPABILITY-PLATFORM.md`](../docs/design/CAPABILITY-PLATFORM.md)
  viewed from the supply side — a platform *provides* capabilities; an effect row
  *declares* which are consumed.)
- **Stdlib stratification — a discipline to adopt NOW.** Split the library into:
  - a **pure core** (data structures, algorithms — capability-free), byte-identical
    on every target; and
  - **capability modules** (file IO, net, KV, time, RNG, …), effect-labeled, present
    only where the target provides the capability.
  Capability-bearing functions must be effect-labeled and live in capability
  modules, never the pure core. Retrofitting this is expensive — design it into the
  first stdlib reorganization. (See `../docs/stdlib/STDLIB.md`.)
- **Targets are configurations, not forks.** "General-purpose Medaka" = all
  capabilities + LLVM-native. "WASM-edge Medaka" = the host-granted subset + WasmGC.
  Same frontend, type system, Core IR, and pure core.
- **Effects make multi-target HONEST.** A program using `<File>` simply won't
  typecheck/link against a target that doesn't provide `<File>` — a clear *static*
  error, never silent runtime divergence. This is the guarantee against "one language
  that is secretly two."
- **Capabilities are the mechanism for EVERY native-vs-WASM "what can it do"
  difference** — threads, raw filesystem, real sockets become capabilities the native
  target provides and the edge target doesn't, surfaced in types. No forks, no
  `#ifdef`.
- **Guardrail for the general-purpose ambition:** general-purpose = a *superset of
  capabilities over identical semantics*, never different semantics. The moment
  "native" means values *behave* differently (not just "more capabilities
  available"), the language has split. The value-representation discipline (§7.1)
  enforces this.

## 7. Open decisions to lock before building the runtime

1. **Value representation — one abstract contract, two physical encodings
   (RATIFIED 2026-06-07; reconciliation in §8.6).** There is **no single physical rep across backends** —
   WasmGC has no machine words to tag and no conservative GC, so a tagged word cannot
   port to it. The resolution is layering, not a winner: a single **abstract value
   contract** (`Int` **63-bit** as today — §8.0 fact 1; `Float` 64-bit IEEE; the value
   kinds; equality/ordering/match; type-directed behaviour resolved at compile time;
   **boxing invisible**) that the **Core IR, extern *signatures*, and all observable
   semantics depend on** — plus two physical encodings that never leak upward:
   **native** = OCaml-style uniform tagged word (§8.1, recommended, spike-proven);
   **WasmGC** = `i31ref` (≤31-bit immediates) + typed structs over the host GC. The
   only asymmetry is WasmGC boxing 32–63-bit ints — a perf cost, **invisible to
   semantics**. So §8's tagged word and the WasmGC constraint are not in conflict;
   they live at different layers. Gates every `LEAF` row and the two `(rep)` rows.
   (§2a; full reconciliation §8.6; rationale `STAGE2-DESIGN.md` §2.4/§2.4b.)
2. **String representation — DECIDED 2026-06-07: UTF-8 bytes + cached codepoint
   count** (the option §4 favored; Medaka is codepoint-aware). A `String` is a boxed
   GC cell `[ i64 header | i64 byte_len | i64 cp_count | UTF-8 bytes… | NUL ]` — the
   §8.1/§8.4 one-word-header boxed-pointer discipline, with two metadata words ahead
   of the inline bytes. Caching `cp_count` is what makes the choice pay off. **(rep)-row
   consequences** (§5): `stringLength` becomes **INTRINSIC** (a header read, not an
   O(n) scan); `charCode` is INTRINSIC iff `Char` is a 32-bit codepoint — a *sibling*
   `Char`-rep decision this String rep is consistent with but does not itself lock
   (it stays `(rep)` until the Char rep is ratified). All string `LEAF`/`UNICODE`
   helpers now target this layout. **Proven** by the native-extern-catalog slice 1
   (`runtime/medaka_rt.c` `mdk_str_lit`/`mdk_print_str`/`mdk_int_to_string` +
   `llvm_emit.mdk` `CLit (LString _)`; gated byte-identical by
   `test/diff_compiler_llvm{,_typed}.sh`).
3. **GC**: Boehm-first is decided; the `gc_alloc`/object-header contract is now
   **partly settled** — the **uniform one-word header is ratified** (§8.4, 2026-06-07),
   so `gc_alloc` returns a `{header, fields…}` cell. **Still open:** whether `set_ref`
   needs a write barrier now or later. (§2b)
4. **Closure ABI & calling convention** — **substantially RATIFIED 2026-06-07** (§8.5):
   uniform `i64`-in/`i64`-out ABI, `musttail`/`tailcc` for guaranteed TCO (spike-proven,
   self-recursive), and the boxed closure cell `{header, code_ptr, vector_ptr, captured…}` with the
   closure word passed as the leading arg. **Still open:** the `panic` **unwind model**
   (abort vs. catchable unwind, §4) and cross-function `musttail` (mutual recursion,
   the prototype-match increment). **Guaranteed tail calls are available on both
   backends** (LLVM `musttail`; WasmGC `return_call`, Wasm 3.0 — verified 2026-06-06,
   see `STAGE2-DESIGN.md` §2.4).
5. **Where the ABI is first proven**: at the **bytecode VM (§2.2)**, against the
   tree-walker oracle — not at LLVM. (§2 sequencing note) — **done** (the VM + the LLVM
   spike both exercised it; §2.2/§2.4).

Decisions 1, 4, and 3's header half are now settled (2026-06-07 rep ratification, §8);
string rep is now **DECIDED** too (2026-06-07, decision 2 above — UTF-8 + cached
codepoint count). Remaining open: the `set_ref` write barrier and the `panic` unwind
model — both exercisable in the cheap, oracle-backed bytecode-VM/spike setting before
any native runtime exists.

## 8. Value representation & calling convention

The native ABI is generated from `compiler/backend/runtime_layout.mdk` into
`runtime/medaka_abi.h`. The following alternatives describe the original design;
current physical layout is summarized here and in the generated header.

A value is an eight-byte word. Integers, characters and nullary constructors use
low-bit-one immediates; boxed values are pointers. Constructor headers use
`typeId * 2^32 + ordinal`; the runtime-reserved type IDs start at 65536. A
string is `[tag | byte length | codepoint count | UTF-8 bytes]`; an array is
`[length | elements]` and therefore does not have a constructor header. Boxed
Float, U64 and I64 cells hold a header and one payload word. Closures are
`[arity | native entry | vector entry | captures]`; a runtime PAP is
`[-1 | original closure | supplied count | supplied arguments]`. Native method
tables use `[header | supers | slots | requires]` (§8.7).

The packed trap site uses a 16-bit file number, 24-bit line and 20-bit column.
File numbering remains local to each emitted program. A zero site means absent.

> **Layering note (reconciles §7.1's WasmGC constraint — 2026-06-06).** §8.0–8.5
> describe the **native (LLVM + Boehm) physical encoding** — *one of two* physical
> encodings of a single shared **abstract value contract**. The WasmGC encoding (the
> wedge backend) is its peer, defined in **§8.6**, which also states the shared
> contract and the layering rule that keeps the two "one language." §8's tagged word
> and §7.1's "no tagging on WasmGC" are **not in conflict**: §8 answers *"how does the
> native backend encode a value"* (tagged word — correct), the WasmGC constraint
> answers *"what may the shared contract assume"* (not tagging — correct). The only
> error would be conflating them; §8.6 keeps them at separate layers.

### 8.0 What the value set actually is (the constraints)

The native rep must encode every runtime value kind the tree-walker has
(`lib/eval.ml`'s `Value` / `compiler/eval/eval.mdk`'s `Value`), effects erased:
**immediate-ish scalars** — `Int`, `Float`, `Char`, `Bool`, `Unit`; **heap
aggregates** — `String`, `Tuple`, `List`, `Array`, ADT (`VCon`), `Record`, `Ref`,
closures; and the laziness cell `VThunk` (letrec / recursive values). Three facts
dominate the choice:

1. **Medaka's `Int` is already 63-bit.** It *is* OCaml's `int`: `intMaxBound =
   4611686018427387903 = 2^62 − 1`, `intMinBound = −2^62` (verified on the binary).
   Every Medaka program already assumes a 63-bit `Int`. So a rep that spends **one**
   bit on a tag and keeps 63 for the integer is **lossless** — it changes no
   observable behaviour. Any rep that gives `Int` *fewer* than 63 bits (e.g.
   NaN-boxing's 48–51) is a **semantic regression**.
2. **`Float` is a full 64-bit IEEE double.** A 64-bit word holds a full `Int` *or* a
   full `double`, never both *plus* a tag. Something has to give for floats; which
   thing differs per option below. (The spike confirmed this physically: floats are
   the one slice-1 value it had to heap-allocate — `CLit (LFloat _)` is the only
   node that calls `@mdk_alloc`.)
3. **GC is conservative first (Boehm).** `PLAN.md` commits to Boehm before any
   precise GC. Conservative scanning of the C stack/heap interprets any word that
   *looks like* an aligned heap pointer as a live reference. This **couples the rep
   to GC correctness** and is the single most decision-changing constraint — it is
   what eliminates the otherwise-attractive NaN-box (see 8.2). **Spike status
   (2026-06-07): live — `runtime/medaka_rt.c`'s `mdk_alloc` now routes to Boehm's
   `GC_malloc` (`GC_INIT()` once via a constructor before the emitted `main`).** The
   nullary-ctor IMMEDIATE rep made this sound across the whole value set: every
   immediate is odd, every boxed value an 8-byte-aligned real pointer, so Boehm's
   conservative scan never mistakes a scalar for a pointer and never misses a live
   cell. Verified collecting (not a silent malloc fallback): a 2×10⁸-cons churn
   program holds ~3 MB RSS where malloc-and-leak balloons to ~600 MB. Precise GC
   remains future work.

Also load-bearing, and already decided elsewhere in this doc: `hash`/`inspect` are
`→METHOD` and `Eq`/`Ord`/`Debug` are typeclass methods (§2c, §4). So **the runtime
never reflects on an opaque value's layout** — type-directed behaviour is resolved
at compile time. That is what lets the rep get away with *not* self-describing
every value (see the Bool-vs-Int note in 8.4).

### 8.1 Option A — Uniform tagged word  *(RECOMMENDED)*

A value is one 64-bit machine word. The low bit discriminates:

- **low bit 1 → immediate.** The other 63 bits are a signed integer. `Int`, `Char`
  (codepoint), `Bool` (0/1), `Unit` (0), and **nullary data constructors**
  (`Nil`, `True`, an enum's tag index) are all immediates — *no allocation*.
  (`None` was one until §8.8 gave `Option` words of its own.)
  Untag = `ashr 1`; tag = `(x << 1) | 1`. This is exactly OCaml's own scheme.
- **low bit 0 → pointer.** An 8-byte-aligned pointer to a heap cell (whose low 3
  bits are therefore 0). `Float`, `String`, `Tuple`, `List` cons, `Array`,
  `VCon`-with-fields, `Record`, `Ref`, closures, thunks all box.

The heap cell carries a **one-word header** (a small layout/tag id + field count)
followed by the fields (each itself a word). The spike boxes `Float` as exactly
this: `{ i64 header, double }`.

**Why this wins for Medaka, concretely:**
- **Lossless `Int`** (fact 1) — the entire reason it beats NaN-box. 63-bit ints are
  *the* hot value in a compiler workload (the self-host source is integer- and
  pointer-heavy; floats are rare).
- **Conservative-GC-friendly** (fact 3) — immediates are *odd*, so Boehm never
  mistakes an `Int`/`Char`/`Bool` for a pointer; real pointers are genuine aligned
  pointers Boehm tracks natively. No hidden pointers, no displacement tricks. This
  is the property NaN-box cannot offer under Boehm. **The spike now runs on Boehm**
  (2026-06-07): `mdk_alloc` → `GC_malloc`; this odd-immediate invariant is exactly
  what makes the conservative scan sound, now that nullary ctors are immediates too.
- **Nullary constructors are free** — `Nil`/enum tags never allocate, a real
  win for the `List`/`Result`-heavy stdlib.
- **Proven** — it is what the spike runs, and it is OCaml's battle-tested scheme,
  so the reference interpreter and the native backend share an integer model.

**Cost:** every `Int` arithmetic op pays a shift to untag and a shift+or to retag
(visible in the spike's emitted IR — that visibility is deliberate). Two mitigations
make this a non-issue *without* changing the uniform rep: (a) at `-O`, LLVM folds
much of the tag arithmetic across a chain of ops (the tags cancel); (b) because
Medaka is statically typed and monomorphizable, a later pass can keep `Int`/`Float`
**unboxed in locals/loops** (carry a native `i64`/`double` through a hot region,
tag/box only at boundaries) — an optimization the uniform rep permits but does not
require. The standing `Float`-always-boxes cost is the real one; see 8.4.

### 8.2 Option B — NaN-boxing  *(rejected as the primary rep)*

Encode every value inside a 64-bit double: real doubles are themselves; everything
else hides in the payload of a quiet NaN (the 51-or-48 spare bits carry a tag +
pointer/immediate). Floats are *free* (no box); the trade is that pointers/ints live
in NaN payloads.

**Two disqualifiers for *this* project, in priority order:**
1. **It fights conservative GC (fact 3) — the dealbreaker.** A heap pointer hidden
   in a NaN payload is stored as `0x7FFA_<48-bit-ptr>`, not as a clean aligned
   pointer. Boehm scanning that stack/heap word sees the NaN bit-pattern, **not** the
   pointer → it will not mark the pointee → use-after-free. NaN-boxing effectively
   *requires a precise GC* (or fragile interior-pointer/displacement hacks). We
   committed to Boehm-first; NaN-box would force precise GC up front — the exact
   "decision-dense, expensive" work Stage 2 defers.
2. **It regresses `Int` (fact 1).** A NaN payload gives ~48–51 bits, so `Int`
   becomes 48-bit — a silent narrowing of a type every existing program assumes is
   63-bit. Either accept the regression (changes semantics) or box big ints (adds a
   branch to *every* int op) — both worse than Option A's uniform shift.

NaN-boxing is the right call for a *float-dominated, precisely-GC'd* dynamic language
(it's why some JS engines use it). Medaka is int/pointer-dominated and Boehm-first —
the tradeoff points the other way. Revisit only if (a) a precise GC lands *and* (b)
profiling shows float boxing dominates.

### 8.3 Option C — Boxed-everything  *(rejected; kept as the correctness floor)*

Every value, including `Int`, is a heap pointer to a tagged cell. Conservative GC
becomes trivially correct (every word is a real pointer), and there is no tag
arithmetic. But an `Int` per allocation is catastrophic for an integer-heavy
workload — allocation and GC pressure on the hottest value. Rejected for perf.

It is worth naming because it is **what the spike's `Float` path already is** (a
boxed scalar) and what a first-cut bytecode VM can use unchanged: it is the
zero-risk fallback if a tagged-word bug ever needs bisecting. Correctness floor, not
a destination.

### 8.4 Recommendation & the questions it leaves for ratification

**Adopt Option A (uniform tagged word, OCaml-style: low-bit-1 immediate `Int`,
boxed pointers).** It is lossless for Medaka's 63-bit `Int`, conservative-GC-safe
under Boehm, frees nullary constructors, and is already proven by the spike. NaN-box
is rejected primarily because it breaks conservative GC and secondarily because it
narrows `Int`; boxed-everything is the correctness floor, not the rep.

Decisions this leaves open — **all RATIFIED 2026-06-07** (see the §8 status banner;
recorded inline here):

- **Constructor tag scheme** (NOT in the original list — surfaced by spike slice 3).
  **RATIFIED: dense i32 ctor-ordinal per type**, replacing the spike's i64
  string-hash. Ports to LLVM/WasmGC `br_table` and eliminates the hash-**collision**
  miscompile class. (The `decodeHead` reserved-name aliasing bug was a *distinct*
  name-keying hazard — FIXED 2026-06-07 by reserving synthetic `__cons__`/`__nil__`/
  `__unit__` head names in `canonPat`, not by the tag change.) **The spike now emits
  ordinals** (done 2026-06-07): `llvm_emit.mdk` `cellTag` stamps a composite
  `typeId<<32 | ordinal` (low half = the ratified dense per-type ordinal for
  `br_table`; high half = a per-type id retained only for the spike's runtime
  cross-type arg-tag dispatch, which the real backend resolves statically). `ceval`
  is irrelevant to tags — it dispatches on `VCon` by name, never a tag.
- **Heap header.** Include a one-word header on boxed cells now (the spike does), or
  omit under Boehm (which tracks size itself) and add it when precise GC lands?
  **RATIFIED: include it** — 8 bytes/object buys an easy precise-GC migration, a
  uniform cell shape for switch tag-testing (the ADT tag rides here), and a fallback
  generic `Debug`, cheap relative to the allocation it rides on.
- **`Float` unboxing.** Ship floats boxed (Option A baseline) and add type-directed
  local unboxing later, or invest in unboxed `Float` from day one? **RATIFIED: boxed
  first** — floats are rare in the bootstrap path; unbox only if profiling says so.
  (This is the one row where NaN-box would have helped — record it.)
- **`Bool`/`Int` indistinguishability.** Under Option A a `Bool` and the `Int` 0/1
  share a bit-pattern. The spike handles this by choosing the print routine from the
  *static* type — fine because slice 1 is monomorphic and `Debug` is `→METHOD`
  (compile-time dispatched, §2c). **RATIFIED: the rep is not required to
  self-distinguish scalar types** — generic rendering goes through compile-time
  `Debug`, never runtime reflection. (If a future feature needs runtime scalar
  reflection, that is when a header tag on a boxed scalar, or a distinct `Bool`
  immediate tag, earns its keep.)

### 8.5 Calling convention

ABI v3 native definitions and calls use LLVM `tailcc`; runtime and foreign
entries retain the C convention. Native closure calls pass the closure word
before value arguments. An exact
call may call the code pointer directly; otherwise `__mdk_apply` creates or
flattens a PAP and handles over-application. Closures carry a second
entry pointer with C signature `word entry(word closure, const word *arguments)`.
The emitter generates one adapter per arity; it loads the vector elements and
calls the native entry with individual word arguments, including leading
dictionaries. Runtime application therefore has no fixed arity limit. Argument
vectors are read-only and never retained by either runtime application or a
vector entry; PAPs copy their elements. The LLVM runtime declaration carries
`nocapture readonly` so callers can rely on this contract without LTO. The buffer
constant sizes the PAP stack buffer; larger accumulated vectors use heap storage.
Exact boxed native calls in tail position use `musttail`, including differing
arities, closure calls, dictionary slots, and saturated forwarding wrappers.
Calls with work remaining are marked `notail`: LLVM 21 can otherwise introduce
an accumulator after another `musttail` exit when eliminating recursion. This
classification follows Core call-site facts and the physical worker/overapplication
steps. The executable supplies an immutable table pairing its ordinary and tail vector
adapters by arity. Packages and embedding objects register additional tables at startup.
A linker can discard the executable's table when no live code uses tail application. When a tail application finishes flattening a PAP for a
registered native entry, the runtime passes the original closure and a GC-owned
vector back to the caller. Two `musttail` jumps invoke the adapter and the
native function. An over-application can transfer once its intermediate calls
have completed and its remaining arguments exactly fill a native closure.
C-only vectors, older images and calls with pending representation conversions
retain their ordinary call behavior.

No native call passes an argument on the stack (`compiler/backend/llvm_word_places.mdk`).
The first six integer words keep their registers, the next ones travel as `double`s of
the same bits in the eight floating-point registers, and what is left travels in a heap
cell whose word takes the sixth integer register. LLVM's code for `tailcc` calls with
stack arguments is not dependable: clang 22 for x86-64 treats every `musttail` one as a
sibling call, so it neither writes the callee's stack arguments nor corrects the amount
the callee pops, and the AArch64 backend can reload caller spills before correcting that
amount after a call that is not a tail call. This placement is between native code
only, and the vector entries the C runtime calls do not change with it. It is part of
the ABI version all the same (6; earlier versions passed stack arguments), because an
object of one placement must not link with an object of another. The shared runtime vector adapters are non-inlined direct-return bridges.

Versioned runtime and
program symbols make the compatibility check bidirectional: new code rejects an
old runtime, and the runtime rejects code emitted with an older closure layout.
A separate versioned symbol protects split prelude objects.

**When the version is raised.** Raise `abiVersion` when an object compiled before the
change would link with the runtime, or with an object compiled after it, and go wrong:
another layout of a value or a closure, another calling convention or argument placement,
a runtime function that takes or gives something else under the same name. A new runtime
function, or a changed body, needs no raise. To raise it, change the number in
`compiler/backend/runtime_layout.mdk`, together with the C and the emitter code that need
it, and run `sh test/refresh_seed.sh --raise-abi`: it prints `runtime/medaka_abi.h` and
makes the seed of the new version, which `make medaka` cannot do, since the emitter it
starts from prints IR of the version before. Commit the header and the seed with the
change.

### 8.6 The shared contract + the WasmGC encoding (reconciliation)

§8.0–8.5 are the **native (LLVM + Boehm) physical encoding**. WasmGC — the wedge
backend (`STAGE2-DESIGN.md` §2.4b) — *cannot* use them: it has **no machine word to
tag** (references are opaque; you can't put an `Int` in a pointer's low bit) and **no
conservative GC** (it is a precise, host-managed collector over typed references). So
there is no single physical rep across both backends — **and there does not need to
be.** What must be single is the **abstract value contract** both encodings implement.

**The shared abstract contract** — the source of truth for the **Core IR, extern
*signatures*, and all observable semantics:**
- Value kinds: `Int` (**63-bit**, today's OCaml-int semantics — §8.0 fact 1), `Float`
  (64-bit IEEE), `Char`, `Bool`, `Unit`, `String`, `Tuple`, `List`, `Array`, ADT,
  `Record`, `Ref`, closure, thunk.
- Semantics — equality, ordering, pattern matching, arithmetic width — identical on
  every backend.
- Type-directed behaviour (`hash`/`Debug`/`Eq`/`Ord`) is resolved at **compile time**
  (§2c), so the runtime never reflects on layout — true for both encodings.
- **Boxing is invisible** — whether a value is unboxed or heap-allocated is a
  per-backend optimization, never observable.

**The two physical encodings:**

| | Native (LLVM + Boehm) — §8.1 | WasmGC (wedge backend) |
|---|---|---|
| value slot | 64-bit tagged word | `anyref`/`eqref` |
| immediates | low-bit-1: **63-bit** Int / Char / Bool / Unit / nullary ctors | **`i31ref`** — but only **≤31-bit** |
| heap aggregates | aligned pointer to `{header, fields…}` | typed `struct`/`array` refs |
| `Int` 32–63 bits | unboxed (63-bit immediate) | **boxed** `(struct (field i64))` |
| `Float` | boxed `{header, double}` | boxed `(struct (field f64))` |
| GC | Boehm conservative (immediates odd → never mistaken for a pointer) | host precise GC over the declared struct types |
| headers | one-word layout/tag id (§8.4) | the struct *type* carries layout; explicit tag field only where a sum needs it |

**The one honest asymmetry.** WasmGC unboxes only `≤31-bit` ints (`i31ref`); native
unboxes the full **63-bit** range. So 32–63-bit ints **box on WasmGC but not native**
— a *performance* asymmetry, **invisible to semantics** (a boxed int is still a full
63-bit `Int`). It costs the edge target some boxing on large ints (rare in typical
edge/plugin code) and costs the language nothing semantically. (This is the WasmGC
analogue of §8's "Float always boxes" cost.)

**The layering rule (what keeps it one language).** The **Core IR, the extern
*signatures*, and every observable behaviour depend ONLY on the abstract contract.**
The tagged word (§8.1) is the native backend's private encoding; the i31/struct scheme
is WasmGC's; neither leaks upward. §8.5's uniform `i64`-in/`i64`-out ABI +
`tailcc`/`musttail` is the **native** calling convention; the WasmGC convention is its
peer — `anyref` params/returns and **`return_call`** for guaranteed TCO (verified
available, `STAGE2-DESIGN.md` §2.4b) — achieving the *same* guaranteed-TCO contract by
a different instruction. Extern *bindings* differ per backend (C-ABI native;
host-import/WIT on WasmGC — §6a); only the signatures are shared.

**Single recommendation (resolves the §7.1 flag) — RATIFIED 2026-06-07.**
1. **Ratify §8.1 Option A as the *native* encoding** — its Boehm/tagged-word argument
   is sound and spike-proven; nothing here changes it. ✅ **ratified.**
2. **Adopt the abstract contract above as the cross-backend source of truth** — Core
   IR, extern signatures, and observable semantics target *it*, never an encoding.
   ✅ **ratified** (this is the condition attached to decision 1 — the native encoding
   is adopted *under* this contract, so WasmGC compatibility is structural).
3. **Plan the WasmGC encoding as a peer** (`i31ref` + typed structs, host GC),
   designed to the same contract when the WasmGC backend is built. ✅ **ratified as the
   plan;** the dense-i32-ctor-ordinal tag decision (§8.4) was made `br_table`-ready
   precisely to serve this peer.
4. **Accept the ≤31-bit unbox asymmetry on WasmGC** — the one net-new decision; it is
   invisible to semantics, so accept it. ✅ **accepted.**

Two physical runtimes (Boehm+tagged-word native; host-GC+structs WasmGC) are
*expected and fine* — "one language" is guaranteed by the shared contract + the
layering rule, not by a shared encoding. §8 and §7.1 were never in real conflict;
they sit at different layers.

Package identity metadata is encoded by `backend/package_identity_sexp.mdk` with a
format version, native ABI version, package fingerprint and integrity digest. The
reader validates identities and their high-water marks before a consumer plans local
assignments. A type or file id is a hash of its name, moved to the next free id on
a collision (`assignIds`, `compiler/backend/package_identity.mdk`), so adding a type
or a module leaves almost every other id, and the object code naming it, unchanged.
Ids are sparse. A program's own files take ids below `packageFileBase`; a library
package's files, and those a program linked against it adds, take ids above it. A
binary's `mdk_binary_sites` table and a linked object's site rows are both sorted by
id and searched. Planning returns `IdentityDefect` values, and decoding returns
`PackageIdentityError` values; render them at the diagnostic boundary. A packable site
whose file is absent is an invariant failure, while unlocated sites retain word zero.
Automatic package/interface loading belongs to V1. WasmGC keeps named GC
types and ordinal discriminants; its trap sites share the planned file table with native.

A run-time failure names a source location only if the code that aborts holds one, and
a native or WasmGC program keeps no record of its calls. A site is therefore an
immediate on the failing path, and a successful run pays nothing for it. The prelude's
own nodes carry no location, so a failure inside it takes one from the program's code:

- a located call of a library function that can abort is inlined, and every trap of the
  copy takes the call's site (P8 and `inheritCalls`, `compiler/ir/core_opt_inline.mdk`);
  a function that takes a dictionary is copied for the instance first
  (`compiler/ir/core_specialize.mdk`);
- a located operator on a type known only through a `Num` dictionary tests whether the
  dictionary is `Num Int`'s and runs the primitive operator if so
  (`compiler/ir/core_opt_num_sites.mdk`).

A library function over the inliner's node budget, one that recurses, and one reached as
a value keep their traps unlocated. The bytecode VM reads the location from its call
frames instead, so it locates these too.

### 8.7 Dictionaries are method tables

An instance witness (dictionary) is a method table, planned once as `EmitPlan.methodTables`
by `planMethodTables` (`compiler/backend/emit_plan.mdk`) and checked by
`validateMethodTables` (`compiler/backend/core_validate.mdk`; native only, see that
function's comment). Both backends read the same table.

- **Native layout:** `[hdr | super_0 .. | slot_0 .. | req_0 ..]`. `hdr` is
  `hashName(instance key)`, identity only; nothing dispatches on it. The supers keep their
  field indices. Slot `i` is the interface's i-th declared method, a closure word called
  as `code(clos, dict, mw.., args..)`. A slot closure is a capture-free internal constant
  over a per-(instance, method) wrapper, and the wrapper reads the instance's `requires`
  from the dictionary. The `requires` follow the slots.
- **WasmGC layout:** one `$dict` struct `{i32 tag, (ref $dictarr) supers++requires,
  (ref $slotarr) slots, (ref $dictarr) slot closures}`. A slot is called with
  `call_ref` as `(dict, mw.., args..)`. A null witness traps at `unreachable` before
  the slot load.
- **Slot arity.** Both backends run an impl when it has its own count of values: the
  number of values its define takes, which an eta-short clause makes smaller than the
  method's declared count (`forgeOp x = (effect; y => ..)` for `forgeOp : a -> a -> a`
  runs its effect at the first value, as eval does).
  - Native: the slot closure takes `1 + contextDicts + own`. A site applies it with
    `emitApplyAny`: an exact inline call when the counts agree, else `__mdk_apply`.
  - WasmGC: a `call_ref` needs the function's type at the site, and the site knows
    only the declared count, so the slot function takes `1 + contextDicts + declared`
    and adapts inside: a define taking fewer values runs on its own values and its
    result is applied to the rest, one taking more becomes a PAP. A site with any other
    argument count, and a method value, applies the slot's closure instead: a `$clos`
    of `1 + contextDicts + own` operands in the fourth field, through `$__mdk_apply`.
- **Call sites:** a dictionary-routed call is a slot load and an indirect call. A known
  instance (`RKey`) stays a direct call to `mdk.impl.*`.
- **Why supers come first:** the typechecker mints super projections by index without
  naming the root interface, and an inherited default reads its instance's `requires` by
  index. This is the order GHC uses for class dictionaries (superclass fields before
  methods).

### 8.8 `Option` has no cell (2026-12-25, ABI version 5)

An amendment to the native encoding of §8.1, approved by Val on 2026-12-25. It
leaves the shared contract of §8.6 as it was: boxing is not observable, and the
WasmGC encoding is unchanged.

§8.1 uses two of the eight values the low three bits of a word can take: odd words
are immediates and multiples of 8 are cells. `Option` takes one more.

- `None` is the word 2.
- `Some^k None` is the word `8k + 2`: even, so not an immediate, and not a multiple
  of 8, so not a cell.
- `Some x` is `x` itself, unless `x` is one of the words above, when it is `x + 8`.

So a `Some` allocates nothing, the payload of a `Some` word `w` is `w - 8` when
`(w & 7) == 2` and `w` otherwise, and the test for `None` is one compare with 2.
Nesting needs no type information: `Some None` (10) and `None` (2) are different
words, and so are `Some (Some None)` (18) and `Some None`.

**What it rests on.** A word does not say whether it is an `Option`: `Some 3` and
`3` are the same word. Every test and read of one is therefore licensed by the
static type of the value, which is the rule §2c already sets for `hash`, `Debug`,
`Eq` and `Ord`. `Some` and `None` are prelude constructors that a program cannot
redeclare, so the names identify the type.

**Who knows the words.** `optionNoneWord` and `optionWordStep` in
`compiler/backend/runtime_layout.mdk` are the constants; `runtime/medaka_abi.h`
carries them to C as `MDK_NONE_WORD`, `MDK_OPTION_WORD_STEP`, `MDK_IS_OPTION_WORD`
and `MDK_IS_CELL_WORD`.

| Place | What it does |
|---|---|
| `emitCtorAlloc`, `emitSomePayload`, `discReg` (`compiler/backend/llvm_emit.mdk`) | generated code builds, reads and tests the words inline |
| `mdk_some`, `mdk_none` (`runtime/medaka_rt.c`) | the only places C builds one; no extern takes an `Option` argument |
| `mdk_vm_construct`, `mdk_vm_constructor_test`, `mdk_vm_some_payload` (`runtime/vm/constructor.c`) | the VM; bytecode reads a payload with `SOME_PAYLOAD`, never `FIELD_GET` |

**What follows from it.**

- A test of the low bit no longer separates cells from everything else. The runtime's
  type-lost fallbacks (`mdk_value_eq` and its relatives) and the write barrier ask
  `MDK_IS_CELL_WORD` before they read a header.
- Run-time dispatch on a receiver's tag (`emitArgTagDispatch`) has no arm for an impl
  of `Option`; such a site is an emitter gap, reported when the program is compiled.
- A `Some` is never the constructor of a tail call modulo cons
  (`compiler/backend/trmc_analysis.mdk`): there is no cell for the next iteration
  to fill.
- `MDK_TAG_SOME` and `MDK_TAG_NONE` remain as identities of the two constructors in
  the VM's tables. No cell carries either as a header.
- A payload read that no test licensed is quiet in generated code: on the `None`
  word it gives -6, where a field load of an immediate faulted. Every such read
  follows its test by construction of the decision tree and of `emitRefutMatch`;
  the VM's `SOME_PAYLOAD` checks and refuses.
- Both emitters refuse a program in which a type other than `Option` declares
  `Some` or `None` (`requireOptionNames`; `reserveCtorSet` in
  `compiler/backend/bc_emit_data.mdk`). Resolve already rejects it wherever the
  prelude is loaded; an emission without the prelude is the case left.

Measured on the compiler itself (`archive/perf/2026-12-25-cell-less-option.Din09b/REPORT.md`):
`check` allocates 6.0% fewer bytes and runs 2.6% fewer instructions.

---

## 9. GC strategy — keep Boehm (decided 2026-07-16); the revisit trigger

**Decision (collaborative):** Boehm stays the native collector through 0.1.0 and
until the trigger below fires. A "tuned custom GC" is **not** near-term work — do
not relitigate this without new evidence; produce the evidence via issue **#503**.

**Why Boehm holds:**

1. **Boehm is what makes the architecture cheap.** Conservative stack scanning
   means the emitter carries zero root bookkeeping — no stack maps, no safepoints,
   no rooting discipline across the ~2,100-line C extern surface (§2a's rule stays
   one sentence: "allocate returned values via `mdk_alloc`"). That absence of
   machinery is a large part of why the self-host fixpoint is tractable and why
   async-runtime C shims (`docs/design/ASYNC-RUNTIME-DESIGN.md`) stay thin.
2. **GC is semantically invisible in Medaka** — no finalizers, no weak refs in the
   language. The collector is *fully* swappable later with zero language-visible
   change, so waiting costs no lock-in (contrast async, where the contract had to
   be locked early precisely because it leaks into semantics).
3. **The measured wins keep coming from allocating less, not collecting faster**
   (the quadratics history, parse dedup) — and the cheap ladder isn't exhausted:
   initial-heap sizing, the free-space divisor (pinned to 1 at startup — verify,
   don't inherit), `GC_malloc_atomic` for pointer-free payloads, incremental mode.
   All IR-invariant (the opt-knob gates prove knobs never move emitted IR).
4. **Nothing on the 0.1.0 north star needs it** — the playground is WasmGC (host
   GC), and compile-run-exit native workloads don't hit Boehm's real weaknesses
   (fragmentation over long uptimes, conservative retention).

**The honest bill for the alternative.** The custom GC worth building for a strict
functional allocation profile is precise + moving + generational (bump-allocated
nursery; short-lived compiler garbage dies free). Precise+moving means: emitter
stack maps/safepoints through *text* LLVM IR; every C extern rewritten to a
rooting/handle API; the raw-pointer-across-calls assumption (tagged words, §8)
invalidated everywhere; the §2a `set_ref` write-barrier question un-mooted; seed
re-mints throughout stabilization. A documented middle path exists if the trigger
fires — *conservative* Immix (Shahriyar/Blackburn 2014: within a few % of precise)
keeps no-stack-maps while adding bump allocation — and the seam is already narrow
and must stay so: emitted IR allocates **only** via `@mdk_alloc`/`@mdk_alloc_atomic`,
and Boehm appears in ~10 call sites inside `runtime/medaka_rt.c`'s wrappers.
**Discipline: no new direct `GC_*` calls outside those wrappers.**

**Revisit trigger — all three, measured on the binary (issue #503):**
(a) allocation-reduction work has plateaued (no top-tier perf issue is an
"allocate less" fix); (b) `check` is still GC-bound with the collector's share of
wall time quantified, not vibes; (c) the knob/atomic ladder above has been swept
and logged in `compiler/PERF-RESULTS.md`. Until then, a custom GC is a solution
ahead of its evidence.

### 9.1 Generational mode (opt-in)

`MEDAKA_GC_GENERATIONAL=1` runs Boehm in its generational mode with manual dirty
bits: a partial collection traces the roots and the marked cells of the pages
recorded dirty since the last collection, and keeps every other mark until the
next full collection. The collector stays conservative and non-moving, so the
emitter still carries no stack maps and the C externs no rooting. What the mode
adds is a write barrier. The contract is in one place, the comment on
`mdk_gc_generational` in `runtime/medaka_rt.c`; in short:

- a cell is unmarked when it is handed out (the runtime empties its free lists
  when marking starts);
- a store into a cell the storing function did not allocate (a cell read out of
  another cell, or passed in) is followed by a barrier call before the next
  allocation. Generated code has two such stores, `setRef` and
  `arraySetUnsafe`, and writes one call after each (`emitStoreBarrier`,
  `compiler/backend/llvm_emit.mdk`). The call is `mdk_gc_wb_val`, which is
  inlined at the link and tests the stored word's low three bits first, so a
  store of a word that is not a cell (an immediate, an `Option` word of §8.8)
  reads no memory. The emitter writes no test of its own: that
  would be a branch on a stored word in the IR of functions whose source has
  none, which `pds/test/constant_time_signing.sh` counts in the signing
  closure. The runtime's C helpers call `mdk_gc_wb` at their own stores;
- a function that fills a cell it allocated and still holds writes no barrier,
  however many allocations lie between: constructors, array builders,
  tail-construction holes, the closures of a recursive group. That rests on
  libgc, which in a threaded build records dirty every cell a stack or a
  register points into when a collection runs (`GC_mark_and_push_stack`), for
  exactly this pattern in its own clients. The record serves the next
  collection, so none may be dropped between two: the vendored patch keeps the
  ones made by the full collection that turns the mode on, which libgc clears.

With the mode off a barrier is a test of the stored word, a load and a branch.
The mode's own code, its check included, is compiled into the runtime only
against the vendored libgc's headers: a program built against an installed
libgc does not carry it.

The mode is armed only when the program itself calls
`mdk_gc_barriers_emitted`, which the emitter writes at the head of
`@mdk_program_main`, so a binary emitted without barriers (the seed, a builder
older than the barrier) runs with the mode off whatever the environment says.
`runtime/vm/` stores without the barrier: loading a bytecode object turns the
mode off for the process, so `medaka run` and `medaka test` take the ordinary
collector. The mode needs the vendored libgc
(`runtime/bdwgc/many-under-manual-vdb.patch`) and an ELF link; elsewhere it
stays off.

`MEDAKA_GC_GEN_VERIFY=1` checks the barrier at every collection (the comment
on `mdk_gen_verify_marks`), `MDK_GC_STRESS=N` forces collections, partial ones
included, and `MEDAKA_GC_GEN_NOBARRIER=1` is the fault the check must find.
`test/gc_generational_test.mdk` runs all three nightly; two of its fixtures
build lists and arrays and are stopped by the check when linked against a
libgc without the stack rule. A new kind of store into an existing cell, in
generated code or in a C helper, needs its barrier and a fixture there.

The nightly job `gc-generational-soak` (`.github/workflows/nightly.yml`) is the
wider evidence: it runs gates of the merge tier with the mode and the check on
in every process they start, the compiler's and the built programs'. Its list
is the gates that put the compiler's verbs over the most inputs, the compiler
compiling itself among them. A red there is read as a missed barrier first.

Measured: `archive/perf/2026-12-24-generational-mode-stage1.cEdUho/REPORT.md`.

### 9.2 Regions (opt-in, the compiler's passes only)

`MEDAKA_REGIONS=1` lets a pass of the compiler run in a region: the cells it builds
come from a bump arena, and when the pass returns the runtime copies out what is
still reached and empties the arena, so what the pass left behind is never marked or
swept. The collector is unchanged and still owns every cell that is not in an open
region. Regions use the write barrier of §9.1 to learn which older cells were
stored into, and unlike the collector they move cells, so their exit reads only
words it knows to be values. The design, the three requirements that follow from
moving, the sites and the measurements are in
`docs/design/RUNTIME-REGIONS-DESIGN.md`; the contract is the comment above
`MDK_RGN_MAX_DEPTH` in `runtime/medaka_rt.c`. §12 of that document is a build
switch that makes functions of any program region sites, for tests and
measurements; no normal build uses it.

For a C helper this adds two rules to §9.1's. A struct or buffer of the runtime's
own is allocated with `mdk_alloc_private`, never `mdk_alloc`, which is for value cells
(a header word, then values) and is read by a region's exit. And a value that
another thread will read, or that a static keeps past the call, is copied to native
memory before the call returns: its cells may be a region's, gone when the region is
left.

---

## 10. FFI value-crossing ABI — see `compiler/FFI-ABI.md`

The crossable type set, per-type/per-direction ownership rules, and the
failure convention for values crossing the C FFI boundary are specified in a
sibling document, `compiler/FFI-ABI.md`, rather than here — it is scoped,
cross-referenced prose built on top of this doc's §8 (value representation)
and §9 (GC strategy) decisions, not an amendment to either. #2071 already
landed the effect-tracking half (`<FFI>` label); `FFI-ABI.md` is purely the
value-crossing half.
