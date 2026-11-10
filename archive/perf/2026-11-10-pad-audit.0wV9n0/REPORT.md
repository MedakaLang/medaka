# Audit: may the native runtime run with `GC_set_all_interior_pointers(0)`?

**Status:** CLOSED RECORD.
**Date:** 2026-11-10
**Outcome:** VERDICT: flip. No heap-stored interior pointer was found and no
displacement is needed. The flip is sound only together with the two allocator
conditions M1 and M2 below. Without M1, a premature free was reproduced in the real
runtime.
**Sources:** audited at `96a410600838d319126b3b8fc900d98208d996c1` (sprint
`alloc-size-and-kind` base). libgc 8.2.8 (Debian `libgc-dev 1:8.2.8-1`), static
archive `/usr/lib/x86_64-linux-gnu/libgc.a`. Debian clang, the same toolchain
`medaka build` uses.
**Related work:** #5059 (padding granule), #5074, epic #5058. Previous unaudited
decline: `compiler/PERF-RESULTS.md:1566-1569`.

## Conclusion

1. **Heap-stored interior pointers: none.** Every pointer that runtime C or emitted
   code stores into a GC-scanned location that is not a stack is an object's base
   address. Those locations are heap cells, the uncollectable free-list block, and
   static or TLS slots. Two interior pointers are stored at all, and neither is in a
   scanned non-stack location:
   - The TRMC/TMC destination pointer goes only into an `alloca`, so it lives on the
     stack.
   - The `medaka run` stdout stash puts `cell + 24` into `malloc` memory. The
     collector never scans that memory, before or after the flip. The cell stays
     alive through `eval.mdk`'s chunk list, which holds base words.

   The whole compiler's emitted IR, 28 348 defines, has 824 derived-pointer stores,
   and all 824 target an `alloca` (table Q1, scan E3). So **no displacement
   registration and no site fix is needed**.
2. **One-past-the-end pointers are acceptable with a named guard (G1).** After the
   flip, a stack or register pointer one past a cell's end marks the NEXT object,
   not the cell. This was measured: probe cases 6 and 7 print FREED.
   - **Source-level, none harmful.** Every one-past-the-end pointer the runtime or
     the emitter forms is either a zero-length window, which is never read, or the
     end of a forward walk, which is never read back. Two layouts help:
     - String cells keep a NUL byte, so `bytes + byte_len` is always inside the cell.
     - Emitted code addresses every array, bytes and field read as `word + constant`
       or `word + 8*(i+1)`, with the base word in hand.
   - **Compiler-introduced.** clang's loop strength reduction on **arm64** drops the
     base. It then keeps a post-incremented pointer that is one past the end across
     the last allocating call, and reads back through it with `ldur x0, [x20, #-8]`
     (E5, `lsr_end_pointer2.arm64.s`, `_ptr_forward_then_back`).
     - It does this only for a hand-written pointer-walk source (`*p++` …
       `p[-1]`). No allocating runtime loop and no emitted shape has that form.
     - For base+index sources it kept the base in every case tried: 4 on x86-64 and
       4 on arm64, including a data-dependent exit whose post-loop read uses the
       induction variable's exit value (E5, round 3).
     - x86-64 kept the base in all 8 shapes.
   - **Guard G1 (review rule for `runtime/*.c`).** No loop may read a GC cell back
     through a pointer that has walked to the cell's end across an allocating call.
     Address a cell as base + index. Write as G1 in this report; nothing enforces it
     yet.
3. **M1, required, measured.** The inline allocator's granule count must follow
   libgc's actual runtime mode, not a constant.
   - libgc re-enables interior pointers at `GC_INIT` when `GC_ALL_INTERIOR_POINTERS`
     is in the environment, overriding an earlier `GC_set_all_interior_pointers(0)`.
     E1 shows this: `GC_get_all_interior_pointers()=1`.
   - In that mode the NORMAL-kind descriptor skips each object's last word.
   - The `scripts/perf_alloc` `nopad` arm hard-codes the no-byte formula, so under
     that environment variable it skips tracing the last field of every cell whose
     size is a multiple of 16.
   - Measured on the real runtime: `test/diff_compiler_gc_stress.sh` against the
     `nopad` arm with `GC_ALL_INTERIOR_POINTERS=1` goes RED on 2 of 21 rows.
     `node_deep_multifield` prints `10288556`, not `2000001000000`, and `word_counts`
     aborts. The base runtime under the same variable is green (E4).
   - The standalone C reproduction is E2.
4. **M2, required, from reading the API.** Call `GC_set_all_interior_pointers(0)`
   only when `!GC_is_init_called()`, then read the mode back.
   - If any constructor initialised libgc first, a later setter call changes the
     size map but not the NORMAL descriptor, which was computed at init.
   - Reading the mode back after init and sizing from it (M1) keeps descriptor and
     size consistent in every case.
5. **Prize unchanged by this audit.** E1 shows the flip removes the byte:
   `GC_size(GC_malloc(16))` falls from 32 to 16 and `GC_size(GC_malloc(48))` from 64
   to 48. The CPU and RSS gain is the unaudited `nopad` measurement and is not
   re-measured here.

## Method and controls

- **Runtime.** Read every file-scope and TLS variable that holds a pointer (`grep
  ^static|_Thread_local|__thread` over `runtime/*.c`). Read every cast of pointer
  arithmetic to a Medaka word (`grep '(long long) *(…+'`, no hits beyond integer
  arithmetic). Read every store into a fresh cell, all thread entry points, and the
  regions around each `mdk_alloc*`/`GC_*` call. Each site was read in context. Not
  every one of the 5 787 C lines was read individually. The scope is listed below.
- **Emitter.** Read every `getelementptr`, `inttoptr` and `ptrtoint` in
  `compiler/backend/llvm_emit.mdk`. That file holds the only GEPs in `compiler/`:
  `llvm_preamble.mdk` has none, and the other hits are comments in `core_ir_lower.mdk`
  and a lint word list. Every `ptrtoint ptr %p` turns an allocator result (a base)
  into a word. Every other GEP is a load or store address, except the TRMC `newdest`.
- **IR scan.** `gep_store_scan.py` reads unoptimised emitted IR. It seeds derived
  values from GEP results and closes them under ptrtoint, inttoptr, add, sub, or,
  phi, select and loads from tainted allocas. It prints every store of a derived
  value with its destination. Optimisation cannot add a heap store of a value the
  program does not store. Spills go to the stack, and the stack honours interior
  pointers (E1 cases 1, 8, 9 and 11).
- **libgc behaviour, first-hand.** `libgc_interior_probe.c` was built `-O0` against
  the static archive and run in three modes. Each case leaves one reference of a
  given kind to a finalizer-tagged victim and forces two collections. FREED is
  conclusive. "kept" is conclusive only beside its control:
  - case 13 is the same shape with the slot cleared, and prints FREED;
  - case 14 holds no reference at all, and prints FREED.
- **Compiler-introduced end pointers.** `lsr_end_pointer{,2,3}.c` are
  Medaka-shaped loops over Array and ByteBlock cells that call an allocator per
  element. Each was compiled `-O2` for x86-64 and for `arm64-apple-macos13`, and the
  `.s` was read for which register survives each call.
- **Real-runtime stress.** `mkfarm.py` builds a `MEDAKA_ROOT` farm from `arms.py`'s
  own `patch_nopad`, without building the arm's compiler. `stress_nopad.sh.txt` runs
  `test/diff_compiler_gc_stress.sh` three times:
  1. `nopad`;
  2. `nopad` with `GC_ALL_INTERIOR_POINTERS=1`;
  3. base with `GC_ALL_INTERIOR_POINTERS=1`.

## Results

### libgc facts (headers and docs, verified by E1)

- `/usr/include/gc/gc.h:193-205`: "Unless DONT_ADD_BYTE_AT_END is defined, this
  also affects whether sizes are increased by at least a byte to allow 'off the end'
  pointer recognition."
- `/usr/include/gc/gc.h:669-680`, `GC_register_displacement`: "(All pointers to the
  interior of objects from the stack are considered valid in any case. This applies
  to heap objects and static data.)"
- `/usr/share/doc/libgc1/README.md.gz` (zcat lines 92-96): "Pointers from the stack
  or registers may point to anywhere inside an object. The same is true for heap
  pointers if the collector is compiled with ALL_INTERIOR_POINTERS …"
- `/usr/share/doc/libgc1/gcdescr.md.gz` (zcat 207-210): "the normal marking code
  ignores interior pointers, but GC_push_all_stack explicitly checks for interior
  pointers".
- `/usr/share/doc/libgc1/README.environment.gz` (zcat 172-173):
  "GC_ALL_INTERIOR_POINTERS - Turns on GC_all_interior_pointers". E1's last line
  shows this wins over a pre-init `GC_set_all_interior_pointers(0)`.
- `/usr/share/doc/libgc1/debugging.md.gz` (zcat 200-201) lists "A compiler
  optimization that disguised the last pointer" as a known failure class (E5).
- `/usr/share/doc/libgc1/gcinterface.md.gz` (zcat 79-81): the off mode "is
  generally not suitable for C++ code because of multiple inheritance". See the
  user-linked-code risk below.

### E1: `libgc_interior_probe.out` (abridged; full file beside this report)

| case | `on` | `off` | `off` + `register_displacement(8)` |
|---|---|---|---|
| `GC_size` 16 / 48 | 32 / 64 | **16 / 48** | 16 / 48 |
| 1 stack interior +8 | kept | kept | kept |
| 2 heap interior +8 | kept | **FREED** | kept |
| 3 heap interior +24 | kept | **FREED** | FREED |
| 4 static (.bss) interior +8 | kept | **FREED** | kept |
| 5 uncollectable-block interior +8 | kept | **FREED** | kept |
| 6 stack one-past-end, 16 B | kept | **FREED** | FREED |
| 7 stack one-past-end, 48 B | kept | **FREED** | FREED |
| 8 stack interior +9000 into a 20 000 B object | kept | kept | kept |
| 9 register/argument interior +8 | kept | kept | kept |
| 10 heap base (control) | kept | kept | kept |
| 11 `GC_pthread_create` thread stack interior | kept | kept | kept |
| 12 main-thread `__thread` interior | FREED | FREED | FREED |
| 13 control: slot cleared | FREED | FREED | FREED |
| 14 control: no reference | FREED | FREED | FREED |

Case 12 shows that the main thread's TLS is not a root in either mode. This is
unrelated to the flip. It confirms the reason the runtime keeps its free-list heads
in an uncollectable block (`runtime/medaka_rt.c:177-184`).

### E2: `inline_granule_probe.out` (mdk_alloc-shaped inline allocator)

```
$ ./igp nobyte
formula=n GC_get_all_interior_pointers()=0 GC_size(cell)=16: payload of a live 16B cell kept
$ GC_ALL_INTERIOR_POINTERS=1 ./igp nobyte
formula=n GC_get_all_interior_pointers()=1 GC_size(cell)=16: payload of a live 16B cell FREED (premature)
$ GC_ALL_INTERIOR_POINTERS=1 ./igp byte
formula=n+1 GC_get_all_interior_pointers()=1 GC_size(cell)=32: payload of a live 16B cell kept
```

### E3: emitted-IR scan

| program | defines | derived-value stores | non-alloca destinations |
|---|---:|---:|---:|
| `shapes_probe.mdk.txt`: TRMC map/filter, PAP, records, arrays, sort, strings, bytes, reverse array walk | 486 | 6 | 0 |
| `compiler/driver/medaka_cli.mdk`, the whole compiler | 28 348 | 824 | 0 |

All 824 normalise to the same line: `store ptr %R, ptr %R ; dst %R = alloca ptr`.
These are the TRMC and TMC destination advances.

### E4: forced-collection gate against the `nopad` arm (`stress_nopad.out`)

| runtime | environment | result |
|---|---|---|
| `nopad` | none | 21 rows, 0 failing |
| `nopad` | `GC_ALL_INTERIOR_POINTERS=1` | **21 rows, 2 failing**: `node_deep_multifield` prints `10288556`, not `2000001000000`; `word_counts` exits 134 |
| base | `GC_ALL_INTERIOR_POINTERS=1` | 21 rows, 0 failing |

### E5: compiler-introduced end pointers (`lsr_end_pointer*.s`)

| shape (source) | x86-64 -O2 | arm64 -O2 |
|---|---|---|
| reverse walk, base+index, cons per element | base kept | base dropped; IV stays in bounds (ends at the base) |
| forward walk, base+index, cons per element | base kept | base dropped; IV is **one past the end** across the last call, no read after |
| ByteBlock reverse walk | base kept | base dropped; IV stays in bounds |
| pointer-walk reverse (`*--p`) | rewritten to base+index | rewritten to base+index |
| two passes (forward with a call, then reverse cons) | base kept | base kept |
| forward walk, then `arr[n]` | base kept | base kept |
| pointer-walk forward, then `p[-1]` | rewritten to base+index | **base dropped; one-past-end live across the last `bl _cons`, then `ldur x0,[x20,#-8]` reads the array**: the hazard |
| base+index with a data-dependent exit, then `arr[i]` | base kept | base kept |

## Site table Q1: pointer stores into GC-scanned, non-stack locations

| site | what is stored | where | base / interior | evidence |
|---|---|---|---|---|
| `runtime/medaka_rt.c:194-199` `mdk_alloc_freelists` | uncollectable block address | TLS (not scanned, E1 case 12) | base of an uncollectable block | :197 |
| `runtime/medaka_rt.c:215`, `:232-243` free-list links | next free object | link word of a free object, in the uncollectable block | base (libgc free-list encoding) | `gc_inline.h` `GC_FAST_MALLOC_GRANS` |
| `runtime/medaka_rt.c:312-320` `mdk_make_pap` | closure word and arg words | PAP cell | base or immediate (Medaka words) | :318-319 |
| `runtime/medaka_rt.c:334-341` PAP flatten | arg words | stack buffer, or a heap buffer when the total exceeds 32 | base or immediate | :337-340 |
| `runtime/medaka_rt.c:351` `argv + arity` | interior pointer into the argv buffer | argument (register or stack) | interior, **stack only** | E1 case 9 |
| `runtime/medaka_rt.c:389-390` abort note and template | `malloc` copies | .bss | not a GC pointer | :1322 `malloc` |
| `runtime/medaka_rt.c:1155-1186` build-stdout buffer | `realloc` buffer | .bss | not a GC pointer | :1180 |
| `runtime/medaka_rt.c:1313` run stash | `cell + 24` | `malloc` array (unscanned) | interior, **in unscanned memory**: never a root, before or after the flip | :1308 `realloc` |
| `runtime/medaka_rt.c:2113` `mdk_cur_cell` | String cell | .bss | base (`cell = (const char*)s`, :2213; call :2226) | comment :2088-2091 |
| `runtime/medaka_rt.c:3064`, `:3086` `mdk_file_bounds` | address of a stack frame struct; frame holds a `grant` word | TLS pointing at the stack | not a GC heap pointer; `grant` is a base word on the stack | :3085 |
| `runtime/medaka_rt.c:4737-4738` stack bounds | worker stack addresses | .bss | not a GC heap pointer | :4736-4740 |
| every `mdk_alloc`/`mdk_alloc_atomic` result-cell store in `runtime/medaka_rt.c` (cons, arrays :1757-1790, byte blocks :1818-1900, strings :945-993, floats, tuples, Option/Result) | Medaka words, ints, bytes | cell fields | base or immediate | grep for pointer-arithmetic casts: no hits |
| `runtime/medaka_process.c:33`, `:85-95` `root`/`unroot` | `MdkProcess` next/previous | `MdkProcess` (GC heap, :316) and `process_roots` (.bss :49) | base | :85-87 |
| `runtime/medaka_process.c:669-671` submission slot | input words, owner `MdkProcess*` | `submission_inputs`/`submission_owners` (.bss) | base | :195-198 |
| `runtime/medaka_process.c:386-410` `snapshot_submission` | `char*` into `Submission.arena` | static `submissions[]` | interior of **static** storage, not a GC object | :190-194 |
| `runtime/medaka_process.c:59-82`, `:758`, `:833` result tuples, ByteBlocks | Medaka words, `MdkProcess*` | cell fields | base | `mdk_some((long long)p)` |
| `compiler/backend/llvm_emit.mdk:11321-11326` `emitTrmcLoopBody` hole and dest | `&hole` | `alloca ptr` | stack | E3 |
| `compiler/backend/llvm_emit.mdk:11584-11597` `emitTrmcCtor` | cell word into `*dest`; `newdest = cell + 8*(selfIdx+1)` into the dest slot | previous cell's field; `alloca` | cell word is a **base**; `newdest` is **interior, stack only**, and inside the cell (last field) | E3 |
| `compiler/backend/llvm_emit.mdk:11627-11632` `emitTrmcBase` | value into `*dest` | field or hole | base or immediate | - |
| `compiler/backend/llvm_emit.mdk:11684-11688`, `:11880-11897` `emitGDispCells` | as TRMC, `cell + 16` | `alloca` | interior, stack only | E3 |
| `compiler/backend/llvm_emit.mdk:6273`, `:8315`, `:8918`, `:9701`, `:13460`, `:13567`, `:13614` | `ptrtoint` of an `mdk_alloc` result | stored or passed as a word | base | read |
| `compiler/backend/llvm_emit.mdk:1576`, `:1617`, `:9713`, `:13373`, `:13494-13510`, `:13559`, `:13606` | GEP used only as a store address | - | not a stored pointer | read |
| `compiler/backend/llvm_emit.mdk:4408-4414` `ffiStrBytes` | `cell + 24` | C call argument | interior, **register or stack for the call** (`compiler/FFI-ABI.md` §2.5 forbids retention) | E1 case 9 |
| `compiler/backend/llvm_emit.mdk:7196-7203` `storeArgv` | arg words | argv `alloca` | base or immediate | read |
| emitted module globals (CAF values, constant cells) | Medaka words; `ptrtoint` of static constants | .data/.bss | base, or a pointer to non-GC static data | E3: no derived store targets `@` |

## Site table Q2: one-past-the-end candidates

A hazard needs all three of the following at once:
- (a) a pointer exactly at a cell's end, where the cell size is a multiple of 16;
- (b) that pointer live across a collection point, which is an allocation by the
  one allocating thread. The submission worker
  (`runtime/medaka_process.c:416-434`) calls no allocator:
  `snapshot_submission` copies into static storage and `construct_native` runs
  under `GC_do_blocking`;
- (c) the cell read back through that pointer.

| site | end pointer formed? | read back through it after an allocation? | verdict | evidence |
|---|---|---|---|---|
| String cells, all producers (`runtime/medaka_rt.c:945-993`, `:1563-1666`, `:2141-2330`, `:2701-2746`) | `bytes + byte_len` = the NUL slot, inside the cell (size `24+len+1`) | - | safe by layout | `mdk_str_cell` :947 |
| ByteBlock with count 0, or a multiple of 8 (`mdk_byteblock_bytes` :1801; `mdk_byteblock_to_string` :1894; `mdk_net_send_window`; `mdk_process_try_write`) | yes: `bb+16+count` is the end | windows are `(ptr, len)`; a zero-length window reads nothing; no back-reads | acceptable | read |
| `runtime/medaka_rt.c:1676-1683` `mdk_list_append`; `:1717-1726` `mdk_list_slice`; `:3684`/`:3736` `mdk_run_command` (`heads`/`res` heap vectors, consed back to front) | source is base+index | x86-64 binary keeps `%r15` = base across `mdk_alloc` (objdump of `./medaka`); arm64 reverse walk keeps the IV in bounds (E5) | acceptable | E5 rows 1 and 3 |
| `runtime/medaka_rt.c:1757-1790` array make, copy, blit, fill, from_list | loops do not allocate | - | safe | read |
| `runtime/medaka_rt.c:2172-2187` `mdk_string_from_chars`; `:1563` `mdk_string_concat`; `:2722` `mdk_string_join` (walk, allocate, walk again) | first walk could end at the end | second walk is written base-relative; E5 two-pass shape keeps the base on both targets | acceptable | E5 row 5 |
| `runtime/medaka_rt.c:351` `argv + arity` | only when `argc > arity`, so in bounds | - | safe | read |
| emitted array loops (`emitArrayMakeWith` :13575; the slice fill near :13530-13567; `arr.[i]` :13488-13510) | addresses are `word + 8*(i+1)` with `i < count` | base+index source; `p` is used after the loop (`ptrtoint p`) | acceptable | E5 rows 1, 2, 6 and 8 |
| emitted field and closure access, TRMC `newdest` | constant offsets `< size`; `newdest` is the last field | - | safe by construction | Q1 table |

**Why acceptable, and the guard.** Every harmful instance seen needed a
pointer-walk source that reads back through the walked pointer, together with
arm64's preference for post-indexed addressing. Neither the runtime nor the emitter
contains that source shape. The guard is **G1**: runtime C addresses GC cells base +
index and never reads back through a pointer that walked to a cell's end across an
allocation. A change that breaks G1 in `runtime/*.c`, or adds an emitter pointer IV,
reopens Q2.

## The risk of a libgc that is not this one

- **Not 8.2** (macOS brew, other distributions). `mdk_alloc` takes `GC_malloc` for
  every request (`runtime/medaka_rt.c:250-255`). libgc then applies or omits its own
  byte per mode, which is consistent by construction. M2 still applies.
- **Built with `DONT_ADD_BYTE_AT_END`.** `EXTRA_BYTES` is 0 and the descriptor
  covers the whole object, so M1's "add a byte iff the mode is 1" is only waste,
  never unsound. Pointer recognition after the flip is the same as here.
- **macOS.** Not run: there is no macOS box. Darwin suspends threads and reads their
  registers with `thread_get_state`. Those registers and the stacks are scanned with
  the stack rule, which honours interior pointers per the header text above.
  - The E5 arm64 shape is the platform-specific risk.
  - Required checks are Linux-only ([B-CI-UBUNTU-ONLY]), so a macOS failure would
    surface only in the nightly smoke test.
- **User-linked code.** FFI borrows (`compiler/FFI-ABI.md` §2.3-2.5) stay sound:
  they live in registers or on the stack for the call, and retention past return was
  already undefined.
  - C or C++ that **itself allocates through libgc** and stores interior pointers in
    collected memory becomes unsound after the flip. C++ multiple inheritance is
    libgc's own example, at `gcinterface.md` 79-81.
  - Medaka exposes no libgc API to foreign code, and `FFI-ABI.md` §2.5 offers no
    retention mechanism, so no supported program does this. The next FFI-ABI
    revision should state it.

## Requirements this verdict carries (for S-pad-mech)

- **M1.** Read the mode once, after `GC_INIT`:
  `mdk_alloc_extra = GC_get_all_interior_pointers()`. Size inline requests as
  `(size + GC_GRANULE_BYTES - 1 + mdk_alloc_extra) / GC_GRANULE_BYTES`, in both
  `mdk_alloc` (:236) and `mdk_alloc_refill` (:208).
  - Decide `size == 0` explicitly, as the `nopad` arm's `+ (size == 0)` does, and
    match libgc's minimum.
  - Do not ship `arms.py`'s `patch_nopad` formula as written: E4 shows it red.
- **M2.** Call `GC_set_all_interior_pointers(0)` only if `!GC_is_init_called()`,
  and only before `GC_INIT` in `mdk_gc_init` (`runtime/medaka_rt.c:135`).
- **G1.** Make it a comment beside `mdk_alloc`, or a review-checklist line, for
  `runtime/*.c`.

## Can `test/diff_compiler_gc_stress.sh` detect this?

- **The last-word class (M1), yes, measured.** Two rows go red on the `nopad` arm
  with `GC_ALL_INTERIOR_POINTERS=1`, and the base stays green (E4).
- **A heap-stored interior pointer: unproven.** No such site exists, so no row
  exercises one.
  - Prematurely freed NORMAL cells are cleared when their block is swept for reuse.
    So a row that does exercise one under `MDK_GC_STRESS=1` would very likely change
    output or crash, but nothing has demonstrated that.
- **One past the end: no**, on this x86-64 box. clang keeps the base for every shape
  the tree emits, so there is nothing to catch.

**Fixtures S-pad-mech should add (not added here):**

- **F1.** A second pass of the gate's rows with `GC_ALL_INTERIOR_POINTERS=1` in the
  environment. It is red today on the `nopad` arm (E4), so it guards M1
  deterministically.
- **F2.** A seeded mutant arm `mut_interior_pap`:
  - `mdk_make_pap` stores `cw + 8` at `MDK_PAP_CLOSURE_SLOT` and `__mdk_apply`
    subtracts 8;
  - it runs with a PAP-heavy row in which the PAP outlives every other reference to
    its closure.

  Under the flipped runtime this must go red, which proves the gate sees an
  interior-pointer free. Under the current runtime it must stay green.

## Sites NOT examined, and why

- **The wasm backend.** It allocates through the host (contract §2).
- **libgc internals** beyond the headers, docs and E1. No libgc source is installed.
  The mark-path claims rest on the quoted docs and on E1's measurements.
- **macOS and arm64 binaries of real Medaka programs.** Not built: no box. E5 is
  hand-written C with Medaka's cell shapes, not emitted IR.
- **Optimised emitted code at scale.** Not scanned for end pointers live across
  calls. Only the unoptimised IR (E3) and one runtime function (`mdk_list_append`,
  objdump) were checked. E5 is shape evidence, not exclusion.
- **`runtime/*.c` line by line.** Not read for parts that hold no pointer and do
  not allocate: SHA-256, number formatting, socket syscalls, signal and abort
  writers. They were reached by grep classification rather than reading.
- **Code under `#ifdef MDK_PROCESS_TESTING`.** Not run: test hooks only, integer
  state.
- **Threads in user C code, and other mutator threads.** The runtime has one
  allocating mutator. A future second mutator makes every C loop's registers a
  collection-time root at arbitrary instructions, which reopens Q2.
- **Medaka-level breaking probe.** Not possible by construction. Medaka has no
  pointer arithmetic and no extern returns an interior pointer, so a program cannot
  hold an interior pointer in a heap cell. The breaking probes are therefore C (E1,
  E2) and the real-runtime environment run (E4).

## Evidence files

All in this directory:
- `libgc_interior_probe.c` with its output `.out` (E1);
- `inline_granule_probe.c` with its output `.out` (E2);
- `gep_store_scan.py`, with outputs `gep_store_scan.shapes_probe.out` and
  `gep_store_scan.medaka_cli.out` (E3);
- `shapes_probe.mdk.txt` (E3);
- `mkfarm.py`, `stress_nopad.sh.txt` and `stress_nopad.out` (E4);
- `lsr_end_pointer{,2,3}.c` with their `.s` and `.arm64.s` (E5).

The IR files and binaries themselves were machine-local scratch and are not kept.
