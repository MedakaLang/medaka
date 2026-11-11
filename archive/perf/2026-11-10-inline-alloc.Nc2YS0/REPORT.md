# Inline allocation hit path at emitted sites (#5061): spike

**Status:** CLOSED RECORD.
**Date:** 2026-11-10
**Outcome:** rejected under #5061's acceptance. The pointer-free kind alone is a small,
separate win that the acceptance does not cover (see Conclusion).
**Sources:** base `08e1afdcbd3735c8e052d21847d8a45b0e11f933` (sprint/alloc-inline-hit-path).
Candidates are the arms `inline_alloc` and `inline_alloc_atomic` in
`scripts/perf_alloc/arms.py` (runtime patch plus compiler patch). The reference arm is `cmt_emit`.
**Related work:** #5061 (inline hit path at emitted allocation sites), #5121, epic #5058,
#5091 (incremental guard has no test).

## Conclusion

#5061's acceptance reads "shipped if the check improves and the clang cost is smaller than
the gain on a full `make medaka`". Inlining both kinds fails it:

- `check` does not improve. Instructions moved +0.2% (spread 0.9%). `perf record` shows
  why. The out-of-line `mdk_alloc` was 5.6% of `check`'s instructions and 2.75% of its
  cycles, which caps any inline gain. Inlining saved the mutator 1.2 G of 67.6 G
  instructions, and libgc did 2.0 G more. The `check` cycle and CPU deltas (+4% to +7%)
  are not explained. The atomic-only arm changes about 100 sites and shows +4.1% cycles
  and +6.1% CPU at the same instruction count as `cmt_emit`, which suggests a
  per-binary effect (placement, layout) rather than inlining of NORMAL sites. That arm
  shares the patched runtime with `inline_alloc`, so it controls for NORMAL-site
  inlining only. A reviewer's 3-round re-run again gave the atomic arm cycles +7.1% at
  identical instructions on a loaded box. A `cmt_emit` twin pair would settle it. Only
  the instruction counts carry a spread.
- The compiler build costs 26.6% more CPU. Clang went from 167.8 to 225.8 s (+58.0 s,
  +34.5%). The emitter plus driver also got slower, 71.1 to 76.7 s, so no gain offsets
  the clang cost. The built compiler is 18.8% larger (13.67 to 16.24 MB; text +24.8%).
- Programs: listsum -9.5% instructions and -4.6% cycles; mandel -20.4% and -22.3%;
  wordfreq -7.8% instructions but +18.6% cycles and +22% peak RSS, from a shift in
  conservative retention (question 5).

The **pointer-free kind alone** (`inline_alloc_atomic`) changes only the emitted float
box, at the two `rtLine` sites:

- mandel: -20.5% instructions, -24.9% cycles, -20.9% CPU;
- the other workloads show no instruction change beyond the spread; their cycle and CPU
  deltas have no spread and are not established either way (`check` CPU +6.1%, wordfreq
  cycles -4.2%, `emit` CPU -3.1%);
- the compiler binary grows by 6.5 KB;
- build CPU moves -1.3% (clang 167.1 to 161.5 s, emitter plus driver 70.8 to 73.3 s,
  binary +13,920 bytes), which is not shown to be more than noise (see Limits; the "check flat, no compiler
cost" reading is not established for CPU).

It does not make `check` faster, so it fails #5061's acceptance as written. Shipping it
needs a ruling that a win on float-heavy programs at no compiler cost is enough.

## Method and controls

- The `build` workload is a single-module `medaka build` of `medaka_cli`. It is a proxy
  for #5061's "a full `make medaka`", not one.
- Box: shared Debian 13 x86_64, 12 cores. clang 21.1.8 with ld.lld, static libgc 8.2.
  Every number below is under ThinLTO (`measure.py`'s `link` field). All builds and runs
  used `nice -n 10` and `MEDAKA_CODEGEN_JOBS=4`.
- Arms (`scripts/perf_alloc/arms.py`):
  - `cmt_emit`: a comment-only compiler patch on the base runtime. It is stamped like the
    candidates, so its `check` does no prelude-stale work.
  - `inline_alloc`, runtime: external `always_inline` entry points `mdk_alloc_inline` and
    `mdk_alloc_atomic_inline`. Each is its kind's hit path without `noinline`; the NORMAL
    one also drops `GC_reachable_here`. A miss goes to the existing refill.
  - `inline_alloc`, compiler: the preamble declares the new names with the old attribute
    strings, and `rtLine` renames the two callees.
  - `inline_alloc_atomic`: the same runtime, with only the pointer-free callee renamed.
- The harness's stage-A emitter is emitted by the live tree's emitter. It would therefore
  measure no inlining in `emit` or in the emitter half of `build`. So each candidate's
  emitter was rebuilt by itself after the two-stage build
  (`FORCE_EMITTER_REBUILD=1 sh test/build_native_medaka.sh` in the arm root). That emitter
  emits byte-identical IR. `cmt_emit` was not rebuilt, because its stage-A emitter is
  already base codegen.
- `measure.py`: `check,emit,listsum,mandel,wordfreq` at 2 rounds (5 reps each for the
  programs) and `build` at 3 rounds, with arms interleaved. The two candidates were
  measured in separate sessions against `cmt_emit`.

## Results

Both kinds (`inline_alloc` vs `cmt_emit`, `measure_both_*.json`):

| Workload | instr | cycles (min) | CPU s (min) | peak RSS |
|---|---:|---:|---:|---:|
| check | +0.2% (spread 0.9%) | +6.0% | +6.8% (44.78 -> 47.81) | -1.3% |
| emit | -1.0% (spread 1.4%) | +1.0% | -0.1% | +4.1% |
| listsum | -9.5% | -4.6% | -4.0% | -1.1% |
| mandel | -20.4% | -22.3% | -20.9% | +0.5% |
| wordfreq | -7.8% | +18.6% | +16.5% | +22.3% |
| build | +18.3% (spread 0.2%) | +24.8% | +26.6% (238.95 -> 302.50) | +2.1% |

Build split: clang 167.8 -> 225.8 s; emitter+driver 71.1 -> 76.7 s; binary 13,668,960 ->
16,236,456 bytes.

Pointer-free kind only (`inline_alloc_atomic` vs `cmt_emit`, `measure_atomic_*.json`):

| Workload | instr | cycles (min) | CPU s (min) | peak RSS |
|---|---:|---:|---:|---:|
| check | -0.8% (spread 0.6-1.2%) | +4.1% | +6.1% | +0.2% |
| emit | +1.4% (ref spread 2.6%) | -2.0% | -3.1% | -0.7% |
| listsum | +0.1% | +1.0% | 0.0% | 0.0% |
| mandel | -20.5% | -24.9% | -20.9% | -0.5% |
| wordfreq | -0.0% | -4.2% | -0.8% | 0.0% |
| build | -0.1% (spread 0.6%) | -1.1% | -1.3% (237.91 -> 234.76) | -0.8% |

Build split: clang 167.1 -> 161.5 s; emitter+driver 70.8 -> 73.3 s; binary 13,668,960 ->
13,682,880 bytes.

`check` profile, one `perf record -e instructions:u,cycles:u -c 2000003` run per arm
(`profile_check.txt`):

| bucket | instructions, `cmt_emit` | instructions, `inline_alloc` | cycles, `cmt_emit` | cycles, `inline_alloc` |
|---|---:|---:|---:|---:|
| emitted code plus runtime C | 67.6 G | 66.4 G | 60.4 G | 61.1 G |
| libgc | 57.6 G | 59.6 G | 98.6 G | 97.7 G |

### Design questions

**1. The barrier.** In gc_inline.h, `GC_reachable_here(next)` sits under
`kind != GC_I_PTRFREE`, right after `GC_end_stubborn_change(my_fl)`
(`/usr/include/gc/gc_inline.h:132-135`). Read that way, it keeps `next` live until the
manual-VDB dirty record of the slot is made. The runtime omits that record (manual VDB is
unsupported; see the comment above `mdk_alloc` in `runtime/medaka_rt.c`), so the barrier
pairs with nothing. The inline copy drops it.

What the collector can see at any instruction of an inlined pop
`r = *slot; next = *r; *slot = next; *r = 0`:

- the thread's registers and stack, including a signal context;
- the uncollectable list block;
- the link word of every marked NORMAL cell.

Before the slot store lands, `r` is in the slot. `next` is either in `r`'s link word or,
once the compiler has cleared or overwritten that word first, a live value waiting for
the store (in a register or a spill slot). After the store lands, `next` is in the slot.

Three compiler moves were considered:

- The compiler may delay the slot store, or merge it with the next pop's: two pops of one
  class become `r2 = next1` with a single slot store of `next2`. Every value it keeps in
  place of a stored pointer stays live until that store, so it is in a register or a
  spill slot.
- It cannot sink the slot store past a call. The refill, or any opaque call, may read
  the block, which is reachable from a global.
- It cannot re-load `next` after the clear.

In today's process model a collection starts only inside a runtime call on the one
allocating thread, and by then the slot store has landed. The any-instruction argument
covers a future second allocating thread.

Cost of keeping the barrier: with it (`inline_alloc_barrier`), listsum and mandel build to
the same inlined code (0 remaining calls, the same loop), and their instruction counts
stay within 0.6%. So it neither blocks import nor costs anything there. It was not
measured on the compiler.

No bug class is claimed for the barrier, so it has no mutant. The retention premise that
the argument rests on, that the list block is scanned, does have one:
`mut_inline_heads_unscanned`, which is RED below.

**2. Dead-cell elimination and noalias.** The real compiler IR (`medaka_cli`: 85.6 MB,
with 36,161 `@mdk_alloc` and 124 `@mdk_alloc_atomic` call sites) is byte-identical between
the arms once the callee is renamed back. Its ThinLTO pre-link `-O2` output is identical
in the same way: after renaming, the function bodies match, and only the module id and
the summary GUIDs differ. Pre-link therefore deletes and forwards exactly as before,
because the declaration carries the same `noalias`, `allockind` and `allocsize`
attributes.

After import, the inlined body is plain loads and stores, so the LTO backend no longer
sees `noalias` or `allockind`. Two costs show in the machine code
(`call_counts.txt`):

- The word-0 clear `movq $0,(r)` survives in 40,715 of the 43,104 inlined sites of the
  single-module compiler build (the reference has 51 such stores), and the header store
  overwrites it immediately. It survives because, as far as DSE knows, the prefetch
  between the two stores may read the cell.
- The thread-local list pointer is re-read from `%fs` at every allocation in a loop.
  listsum's build loop takes 16 instructions per cons inline. Out of line it takes 9,
  plus a call of 13 to 14 instructions.

**3. Import.** ThinLTO imports and inlines both entry points everywhere on Linux:

| binary | link | calls to `*_inline` | inlined sites (refill calls) | remaining `mdk_alloc` / `mdk_alloc_atomic` calls |
|---|---|---:|---:|---:|
| arm `medaka` (`make medaka`, partitioned, 1148 partitions) | ThinLTO | 0 | 41,165 + 103 | 5,376 / 8,109 (runtime helpers) |
| arm `medaka_emitter` (914 partitions) | ThinLTO | 0 | 24,823 + 8 | 2,512 / 3,697 |
| build workload binary (one program module) | ThinLTO | 0 | 43,104 + 104 | 5,476 / 8,406 |
| reference build workload binary | ThinLTO | - | 0 | 48,145 / 8,483 |
| listsum / mandel | plain (`MEDAKA_NO_LTO=1`) | 2 / 8 | 0 | - |
| listsum / mandel | `-O0`, no LTO (probe profile, emulated with `MEDAKA_NO_LTO=1 MEDAKA_CLANG_OPT=-O0 medaka build`, not a `BuildProbe` link) | 2 / 10 | in the definitions | - |

Correctness in each link mode:

- **ThinLTO** inlines the entry points, so question 1's argument is what must hold.
- **Plain link and the `-O0` probe link** keep an ordinary call to an external strong
  definition: `nm` shows `T mdk_alloc_inline` and `T mdk_alloc_atomic_inline` at `-O2` and
  at `-O0`, with clang and with gcc. That function has `mdk_alloc`'s contract, and the
  outputs match.
- **Darwin ld64 LTO** was not measured. Whether ld64 imports the definition or keeps a
  call, it runs the same C function, whose `static __thread` access goes through
  `tlv_get_addr` whether the copy is inlined or not.

gcc warns `always_inline function might not be inlinable` (`-Wattributes`) on the form
the prototype uses. A separate non-inline prototype plus `inline __attribute__((always_inline))`
on the definition is warning-free on gcc and clang, and still emits the external symbol.

**4. Kinds.** `mdk_alloc_atomic_refill` is the only place the pointer-free list block is
created (`runtime/medaka_rt.c:373-380`), and it gets there only past its
`!mdk_atomic_inline_ok` early return (`:369`). `mdk_atomic_inline_ok` is false under
incremental mode (`:171`). The inline copy reads the same `mdk_atomic_freelists`, so
under incremental mode it always misses. Measured with a uprobe on
`mdk_alloc_atomic_refill` in the inline mandel binary: 137,926 hits normally, and
35,173,239 with `GC_ENABLE_INCREMENTAL=1`, which is every float box.

The NORMAL kind inherits its `mdk_inline_alloc_ok` gate the same way (the check at `:262`
comes before the block is created at `:267`). Under `GC_ALL_INTERIOR_POINTERS=1` all 23
stress rows stay green on `mut_inline_no_pop`, whose inline copy is wrong, so that copy
is never reached.

The mech slice does not need a partial-collection stress mode. It needs the inline copy
to be the same hit-path body reading the same variable, and one shared body shows that by
construction. Such a mode remains the only way to give #5091 a red row.

**5. Numbers.** See the tables above. The wordfreq RSS rise comes from retention, not
allocation. With `GC_PRINT_STATS=1` (`gcstats_wordfreq.txt`), both arms reach collection
#6 after the same 9,692,976 allocated bytes, with 1.1 MB in use in the reference and
13.6 MB in the inline arm. libgc then grows the heap one step further (34 to 42 MB) and
keeps it. Neither arm blacklists anything. The likely holder is a stale pointer that the
inlined code leaves in a register or a spill slot; it was not identified.

## Evidence and validation

- Digests: `check`, `listsum`, `mandel` and `wordfreq` equal the reference's in both arms.
  `emit` and `build` differ by construction, because the emitted IR names the new callees
  and the built binary contains different code. Substitutes:
  - the emitted `medaka_cli` IR is byte-identical to the reference's once the callees are
    renamed back, in both arms;
  - the two build-workload binaries print identical stdout and stderr for
    `check compiler/driver/medaka_cli.mdk`.
- `test/diff_compiler_gc_stress.sh`, with every row built by the `inline_alloc` compiler
  (`MEDAKA_BIN=<work>/inline_alloc/medaka`, `MEDAKA_ROOT=<arm root>`, `gc_stress.txt`):
  - `inline_alloc`: 23 rows, 0 failing.
  - `mut_inline_no_pop`: 23 rows, 12 failing (every as-built row of the stack, bench
    and gc_stress fixtures). This shows the gate's programs run the inline copy.
  - `mut_inline_heads_unscanned`: 23 rows, 1 failing (word_counts at N=20, a 120 s
    alarm). Run by hand, the prototype finishes word_counts in under 1 s, and the mutant
    still runs after 100 s with its worker spinning in `mdk_program_main`.
- Machine-local artifacts (not durable): the work dir `/var/tmp/medaka-scratch/inlwork.hL8D1g`
  and the scratch dir `/var/tmp/medaka-scratch/inl.9TNL6v`.

## Limits and follow-up

- Linux x86_64 only. Neither Darwin nor the macOS smoke was run.
- Arms that differ in about 100 sites show `check` cycle and CPU deltas of a few percent,
  so two rounds cannot resolve a `check` change below about 5% in cycles. Instructions
  are the `check` metric to trust here.
- The atomic-only arm is not a noise control for the candidates' `check` cycles: it
  shares the patched runtime with `inline_alloc` (two added external functions in the
  statically linked image) and the build session. The "check flat, no compiler cost"
  remark for it holds for instructions only.
- The NORMAL-kind costs found here (the dead clear kept alive by the prefetch, the TLS
  re-read, the code size) may be reducible; no fix was tried. The +58 s of clang comes
  from the site count, and shrinking the hit path would not remove it.
- The conservative-retention shift was seen in one program, wordfreq; its sign elsewhere
  is unknown.

## Unproven / leans on

Items that the conclusion or a follow-up leans on and that this spike did not show.

1. libgc 8.2 scans a stopped or collecting thread's full register context and its whole
   stack conservatively, interior pointers included. Question 1 rests on this. Reading
   libgc 8.2's `GC_suspend_handler`, `GC_with_callee_saves_pushed` and
   `GC_mark_and_push_stack`, or a mutant that hides `next` from registers, would show it.
2. The LTO backend never holds a pointer it will later store in a derived or disguised
   form (an offset from `r`, say) across an instruction where a collection can start.
   Shown only by audit of machine code; no mutant is possible.
3. Collections start only inside runtime calls on the main worker: the submission worker
   and the original main thread allocate nothing. A census of `GC_*` calls reachable from
   `mdk_process_submission_init` and `main` would show it.
4. The barrier's role in `gc_inline.h` is ordering against `GC_end_stubborn_change`. That
   is a reading of `gc_inline.h:132-135`, not libgc's stated intent.
5. The barrier costs nothing at compiler scale. It was measured only on listsum and
   mandel, not on `medaka_cli`.
6. Darwin: ld64 ThinLTO imports and inlines the entry points, or keeps a correct call, and
   the inline `tlv_get_addr` access is correct. Unmeasured; the macOS smoke on a
   `runtime/**` PR would show it.
7. gcc and other non-clang builds: the prototype plus `inline` plus `always_inline` form
   keeps an external symbol and links. Shown by `gcc -c` plus `nm` only; no gcc-built
   program was run. A later `-Wattributes` gcc warning (always_inline function might not be
   inlinable) confirms the form is not warning-free on gcc.
8. libgc other than 8.2: the `#else` fallbacks `mdk_alloc_inline` and
   `mdk_alloc_atomic_inline` link. Partly discharged: they compile under clang and gcc with
   `GC_VERSION_MINOR` forced to 3 and export `T mdk_alloc_inline` and
   `T mdk_alloc_atomic_inline`. No other libgc was linked or run.
9. The stress gate sees NORMAL-list retention loss. This is thin: `mut_inline_heads_unscanned`
   is red on one row only (word_counts at N=20), and as a hang (alarm), not a wrong
   answer. A slice wanting this as acceptance needs a second red row.
10. The pointer-free mutants (`mut_ptrfree_roots_unpushed`, `mut_ptrfree_skip_top`) were not
    run with programs built by the inline compiler. Required before shipping the atomic
    kind.
11. The stress gate was run on `inline_alloc`, not on `inline_alloc_atomic`. The runtime and
    the atomic sites are the same, so the result is probably equivalent, but it was not run.
12. The +4% to +7% `check` cycle and CPU deltas between arms are inferred to be placement
    or order effects, from the atomic arm. That arm does not control for them (see
    Conclusion and Limits). A `cmt_emit` twin pair is the control that would settle it.
    A 4% to 7% `check` CPU regression of the atomic-only binary has not been excluded.
13. The wordfreq +22% RSS is caused by stale pointers that the inlined code leaves in
    registers or spills. The holder was not identified; a KEEP_BACK_PTRS libgc or a
    per-root census at GC #6 would show it.
14. The dead clear (kept by the prefetch) and the TLS re-read explain part of the missing
    `check` gain. Not isolated; a no-prefetch arm would show it.
15. #5091: the incremental guard still has no red row. That the inline copy inherits it is
    shown only by the uprobe count (question 4).
