# PERF-RESULTS.md — native-backend performance log

**Status:** FROZEN historical log. New measurements use
[one report per investigation](../archive/perf/README.md).

Keep existing entries and anchors here for historical references. New reports
and their evidence live in independent directories under `archive/perf/`; filing
one requires no shared-log or index edit. Search both locations for earlier
attempts, including dead ends. These historical entries contain superseded
measurements; use each entry's pinned source and method when comparing results.

Running log of measured native-backend performance. Companion to
`archive/design/PERF-SCOPE.md` (the scoping/plan). Each entry: what changed, the
gate state, and the numbers (min-of-N, single-threaded, quiet machine).

> **STALE-NUMBER WARNING (2026-07-02).** The "2.12 s self-compile" TL;DR below is
> from 2026-06-11 and no longer holds — the compiler + stdlib have grown, so the
> emitter self-compile (emitter emitting its own `llvm_emit_modules_main` graph)
> now measures **~5.4 s** on a 10-core M-series box (was ~6.1 s before the
> 2026-07-02 session's two O(N²)→O(log n) fixes: `sigLookup` global-sig index in
> `llvm_emit.mdk` + `private_mangle.mdk`'s rename map List→OrdMap). The dominant
> cost is now Boehm GC (~40% of emit; the emitter churns ~15 GB transient garbage
> over a ~100 MB live set → ~110 collections). Levers found that session:
> `GC_INITIAL_HEAP_SIZE=1 GB` cuts collections ~110→9 (emit ~6.1→~4.7 s) but ONLY
> helps SERIAL emitter runs (`make medaka` 16→11 s) — it commits the full heap, so
> 10 concurrent oracle builds hit memory pressure and it backfires. Build/test
> harness parallelization (NOT in this file — see `test/build_oracles.sh`,
> `test/run_gates.sh`): oracle build 327→55 s, diff-gate suite 125→~34 s.

---

## 2026-11-09 — Late statepoints need a tail-call compatibility boundary

**Recommendation: keep late statepoints as the leading research direction, but
resolve tail lowering before widening the generic compiler pilot. Keep production
Boehm.** LLVM 21.1.8 preserves the tested self recursion when O2 first turns it
into a loop. A `musttail` call that reaches statepoint rewriting instead produces
invalid IR. Mutual and indirect calls without `musttail` compile, but lose their
tail jumps and grow the stack. This is an experimental integration blocker, not
a regression in the unchanged production compiler.

Medaka's [native contract](../docs/spec/EMITTER-SEMANTICS.md) guarantees constant
stack for self tail calls and accepted tail recursion modulo constructors (TRMC),
but does not promise general mutual/indirect TCO. The matrix establishes the
boundary for these particular self-recursive fixtures; it does not establish
compatibility for every guaranteed form, and does not exercise TRMC.

### Compilation and stack safety

The [generator](../archive/findings/tail-call-statepoints/generate.py) produces
hand-authored LLVM with scalar or one-word generic arguments, direct self,
mutual and indirect calls, and either optimizer-derived tail calls or explicit
`musttail`. Entry and worker modules are optimized separately, then LLVM-linked
before statepoint rewriting. This prevents cross-module inlining from hiding
the mutual/indirect boundary. It is not a separately linked native-object ABI
test. The indirect call uses an opaque code pointer; it does not implement
Medaka's full closure ABI. The logical value is unchanged through the recursive
chain, while its physical address changes during moving collection.

Of [30 compilation arms](../archive/findings/tail-call-statepoints/builds.json),
25 compile and five late-statepoint arms refuse verification: mutual and indirect
`musttail` for both value kinds, plus generic self `musttail` when IR loop
optimization is disabled. All ordinary arms compile. The seven-line
[minimal reproducer](../archive/findings/tail-call-statepoints/musttail.ll) is
accepted ordinarily and emits a jump; rewriting reports
`cannot guarantee tail call due to mismatched varargs`.

LLVM's pass copies the original tail-call kind onto a variadic, token-returning
statepoint, then extracts its result. That does not satisfy the ordinary
`musttail` signature/return constraints.
([LLVM 21.1.8 rewrite source](https://github.com/llvm/llvm-project/blob/llvmorg-21.1.8/llvm/lib/Transforms/Scalar/RewriteStatepointsForGC.cpp),
[LLVM 21 call contract](https://releases.llvm.org/21.1.0/docs/LangRef.html#call-instruction))
The [diagnostic](../archive/findings/tail-call-statepoints/musttail-rejection.txt)
and ordinary/late assembly are archived beside the reproducer.

For generic heap arguments, measured managed stack span at each worker poll is:

| Shape | Ordinary, depth 8 / 32 | Late statepoints, depth 8 / 32 |
|---|---:|---:|
| Self | 64 / 64 B | 80 / 80 B |
| Mutual | 64 / 64 B | 336 / 1,104 B |
| Indirect | 64 / 64 B | 352 / 1,120 B |

This measures boundary stack pointer minus managed worker stack pointer, excluding
the C poll/collector frames; it is not process peak stack usage. Mutual and
indirect late arms add 32 bytes per recursive hop. The
[deep matrix](../archive/findings/tail-call-statepoints/deep.json) runs 38 Boehm
cases at 500,000 steps under a 256 KiB stack limit: 26 pass and 12 overflow as
expected, including deliberate non-tail controls. Three additional late-copying
self-loop cases pass 50,000 steps and 50,001 collections with constant measured
span (64 B scalar; 80 B generic immediate/heap).

### Relocation and failure controls

All [159 shallow cases](../archive/findings/tail-call-statepoints/correctness.json)
pass across depths 0, 8 and 32, ordinary Boehm, statepoint Boehm and statepoint
copying arms. Each result is checked individually. A returning outer caller
retains a separate heap object across the entire recursive chain, so worker-local
roots alone cannot make the test pass. The copying arm collects at every worker
poll, uses 4 KiB semispaces and protects evacuated space. Allocations do not force
collection in this experiment.

The constant-immediate branch uncovered another ABI requirement: LLVM infers a
null synthetic base for an immediate at a mixed immediate/object phi. The earlier
experimental walker rejects this base. A scratch-only adaptation preserves the
null base and derived offset; it still rejects null heap fields. This convention
must be covered by a future generic-value ABI, beyond the preceding dynamic-input
experiment.

All [11 failure controls](../archive/findings/tail-call-statepoints/controls.json)
fail as required: disabled forwarding, omitted older caller roots and stale SSA
uses for all three call shapes, plus the old walker's constant-base rejection and
the adapted walker's null-heap-field rejection. Memcheck reports zero errors and
no live malloc blocks for the
[self](../archive/findings/tail-call-statepoints/self-memcheck.log) and
[mutual](../archive/findings/tail-call-statepoints/mutual-memcheck.log) copying runs.
The walker retains its Linux x86-64 SysV, non-PIE, single-mutator, fixed-frame and
RSP-spill restrictions; exceptions, FFI and arbitrary closure layouts remain open.

### Instruction cost

Callgrind measures 200,000 entries at depth 8 (nine polls each), with a pinned
2 GiB Boehm initial heap. The cost executables use the same LLVM objects as the
correctness arm but an empty out-of-line C poll, without stack instrumentation.
Costs include the C entry loop, bridge and counted production allocator; startup
and output are excluded. Generic values are heap objects in this table.

| Shape / value | Ordinary Ir | Late-statepoint Ir | Change | Allocations, either arm |
|---|---:|---:|---:|---:|
| Self / scalar | 36,630,233 | 36,430,233 | −0.55% | 200,000 |
| Self / generic | 53,451,190 | 57,251,190 | +7.11% | 400,000 |
| Mutual / scalar | 55,430,233 | 60,030,233 | +8.30% | 200,000 |
| Mutual / generic | 72,251,190 | 72,651,190 | +0.55% | 400,000 |
| Indirect / scalar | 59,630,233 | 64,830,233 | +8.72% | 200,000 |
| Indirect / generic | 76,651,190 | 82,051,190 | +7.04% | 400,000 |

The [24 cost runs](../archive/findings/tail-call-statepoints/benchmark.json) include
20,000-entry controls. Mutual generic's small instruction increase hides its
linear stack growth: instruction cost alone cannot establish stack safety. These
are kernel costs, not isolated root-intrinsic costs or whole-compiler results.
No allocation reduction, RSS improvement or copying throughput claim follows.

### Next proof and reproduction

Before extending compiler metadata, prove a bounded lowering that preserves
guaranteed tail transfers and relocation of both callee arguments and roots in
older returning callers. Deterministic self-tail-to-loop lowering may cover part
of the contract; surviving `musttail` transfers need an explicit solution. Do not
silently drop `musttail` or classify a collecting callee as GC-leaf to bypass the
rewrite. These are compiler/runtime obligations, requiring no user ownership or
lifetime syntax. This checkpoint does not select or implement that solution.

At recorded base `faa486a75511050b68fad434cd2713a4ac94d458`, with this directory
available, replay without a compiler patch or rebuild:

```sh
python3 /absolute/path/to/evidence/archive/findings/tail-call-statepoints/reproduce.py \
  --root /absolute/path/to/medaka \
  --work /var/tmp/medaka-scratch/tail-call-replay
```

The driver requires an empty work directory, checks the runtime hash and LLVM 21
tools, and runs compilation, correctness, deep-stack, mutation, Callgrind and
Memcheck checks. [manifest.json](../archive/findings/tail-call-statepoints/manifest.json)
records versions and source/artifact hashes. A clean end-to-end replay passed.

## 2026-11-09 — Generic values survive opaque calls and moving collection

**Recommendation: retain late statepoints as the leading investigation, with a
one-word generic-value candidate. Keep production Boehm. Test tail calls before
widening the compiler pilot.** A hand-authored LLVM 21 experiment carries either
an odd tagged immediate or an exact managed object base in `ptr addrspace(1)`.
Both survive opaque calls, mixed branch joins, generic heap fields and forced
relocation. Immediates require no boxing allocation. This establishes bounded
feasibility, not a portable LLVM contract or a production collector decision.

The [probe](../archive/findings/generic-value-pilot/probe.ll) and
[callee](../archive/findings/generic-value-pilot/callee.ll) are optimized separately
with `default<O2>,verify`, then linked as LLVM modules. Only then does the managed
arm run `rewrite-statepoints-for-gc,verify`. This prevents LLVM from deleting the
generic argument/result through interprocedural identity-function optimization.
It tests an optimization boundary, not independently linked native objects.
Known scalar values remain `i64`; generic fields are consistently pointer-typed.
The collector preserves odd words and forwards aligned managed bases.

### Instruction and allocation cost

Callgrind 3.24 measures a common C loop and entry bridge over 200,000 tagged
inputs, excluding startup/output. Both arms use production `mdk_alloc`, counted
allocations and a pinned 2 GiB Boehm initial heap. Every returned word is checked
against its input. The copying arm is used for correctness, not this cost table.

| Case, normal optimization | Ordinary Boehm Ir | Late-statepoint Boehm Ir | Allocations in either arm |
|---|---:|---:|---:|
| Scalar opaque call | 7,600,022 | 8,200,022 | 0 |
| Immediate generic opaque call | 7,600,022 | 8,400,022 | 0 |
| Half immediate, half heap object | 17,019,786 | 17,619,786 | 100,000 |
| Generic field, two opaque calls | 35,140,654 | 36,340,654 | 300,000 |
| Eliminable box, no opaque call | 5,800,022 | 5,800,022 | 0 |

The immediate loop costs **10.53% more instructions**, but its scalar control
also costs **7.89% more**. In the
[ordinary assembly](../archive/findings/generic-value-pilot/ordinary-assembly.txt)
both wrappers are a tail jump. In the
[late assembly](../archive/findings/generic-value-pilot/late-assembly.txt), the
scalar wrapper becomes push/call/pop/return; the generic wrapper additionally
spills its argument. Thus the measured increase is three instructions per scalar
call and four per generic-immediate call. Generic carriage adds one instruction
per call relative to the statepoint scalar control, or 2.44% of that loop's cost.
This is a concrete code-generation result, not an intrinsic or universal GC tax.
The mixed and field loops increase by 3.53% and 3.41%, respectively.

[Full measurements](../archive/findings/generic-value-pilot/benchmark.json)
include 20,000-call controls and a variant marking caller definitions `noinline`.
The latter retains 200,000 boxes in the elimination case and increases its cost
from 22,630,216 to 23,030,216 instructions. Ordinary optimization removes those
allocations in both arms. No whole-compiler speedup or memory reduction is claimed.

### Correctness and limits

All [60 positive cases](../archive/findings/generic-value-pilot/correctness.json)
pass: five cases, three runtime/lowering arms, two inlining variants and two
input sets. Besides varying positive integers, edge inputs cover tagged zero,
one, negative one, negative two and the minimum/maximum tagged integer bit
patterns. Assertions compare each exact returned word, not only a checksum.

With 1,000 calls and forced collection, the immediate case visits 2,000 roots
without allocating. The mixed case copies 16,000 bytes in 1,500 collections;
the field case copies 80,000 bytes in 3,500 collections. Evacuated semispaces are
protected. The [24 mutation runs](../archive/findings/generic-value-pilot/controls.json)
show the required failures when roots are not relocated, relocated SSA results
are replaced by old values, generic fields are not traced, or odd immediate bits
are changed. Scalar/immediate-only cases appropriately survive mutations that
affect only moving heap references. Memcheck reports zero errors and no leaked
malloc blocks for both the
[immediate](../archive/findings/generic-value-pilot/immediate-memcheck.log) and
[field](../archive/findings/generic-value-pilot/field-memcheck.log) edge-input runs.

This retains the preceding stack walker's Linux x86-64 SysV, fixed-frame,
RSP-spill, single-mutator and non-PIE restrictions. It does not establish closure,
FFI, mutation, exception or separate-object integration. LLVM documents
nonintegral pointer representations and casts as environment-dependent; the
tested tagged-word mapping is therefore a target-specific candidate, not a
guarantee for every backend.
([LLVM 21 LangRef](https://releases.llvm.org/21.1.0/docs/LangRef.html#non-integral-pointer-type))
Statepoint base inference also cannot generally recover managed identity through
arbitrary integer/pointer round trips. A future ABI must preserve managed pointer
identity and consistently typed generic slots, rather than reinterpret existing
opaque `i64` storage after optimization.
([LLVM 21 Statepoints](https://releases.llvm.org/21.1.0/docs/Statepoints.html))

The scalar control exposes a next decision: can Medaka's required tail-call
behavior coexist with this lowering? Prove direct and indirect tail calls,
including live generic arguments, before extending the archived compiler pilot
to generic calls and fields. Losing tail calls can change stack safety as well
as instruction count. These are compiler/runtime obligations; user-written
lifetimes, ownership annotations and new syntax remain unnecessary.

### Reproduction

No compiler patch or rebuild is required. At recorded base
`262dc8f7470267e29b15a89fa8ffe763518e2844`, with this evidence directory available:

```sh
python3 /absolute/path/to/evidence/archive/findings/generic-value-pilot/reproduce.py \
  --root /absolute/path/to/medaka \
  --work /var/tmp/medaka-scratch/generic-value-replay
```

The [driver](../archive/findings/generic-value-pilot/reproduce.py) requires an empty
output directory, verifies the runtime hash and LLVM 21 tools, then rebuilds and
runs all correctness, mutation, Callgrind and Memcheck cases. It reuses the earlier
archived statepoint runtime and records source, binary and artifact hashes in
[manifest.json](../archive/findings/generic-value-pilot/manifest.json). A clean
end-to-end replay passed. Production compiler/runtime sources remain unchanged.

## 2026-11-09 — Compiler-generated managed references retain the LLVM result

**Recommendation: keep late LLVM statepoints as the leading precise-root
direction. Next prove a representation for generic values before widening the
compiler integration. Keep production Boehm.** The previous hand-authored LLVM
result now survives a bounded integration into Medaka's existing emitter:
allocation elimination is preserved, forced relocation works, and tracking with
the production Boehm allocator stays within 0.5% of ordinary instruction cost on
the measured kernels. The copying prototype remains slower and is not a candidate
for production adoption in its current form.

The [compiler patch](../archive/findings/managed-compiler-pilot/experiment.patch)
applies to `bc63204fa8875efe90a82b93a5f1cb28098df229`. A default-off typed-probe
switch selects a closed physical-representation plan. It follows actual record
constructions through variables, fields, calls and branch joins; `RTCon` alone
never establishes a pointer. Each called function must have one consistent
parameter/result representation, each record identity one consistent field
layout, and binder/result stamps must agree with those representations. Calls
are memoized and recursion is rejected. Unreachable functions and global values
are rejected rather than emitted outside the proof. This is bounded allocation
provenance analysis, not a new semantic typechecker or a general solution for
polymorphism and separate compilation.

The existing emitter gains a managed physical value kind. It emits address-space-1
pointers for record results, parameters, fields and branch joins, while retaining
tagged `i64` Int/Bool values and its existing checked integer arithmetic. Calls
still go through the physical-symbol registry and output audit. Static record
hoisting and alternate worker/tail-call paths are bypassed in the pilot. The
normal path remains unchanged; the original kernel's ordinary LLVM output is
byte-identical to the earlier archived baseline
([ordinary-parity.json](../archive/findings/managed-compiler-pilot/ordinary-parity.json)).
No source-language annotations or ownership rules were added.

### Cost on actual compiler output

After two forced emitter rebuilds, a freshly built typed probe emitted four
Medaka source fixtures. LLVM 21.1.8 runs `default<O2>` followed by
`rewrite-statepoints-for-gc` for the managed arms, then verification and `llc -O2`.
The harness exports the selected kernel, routes allocation calls through the
same counted entry bridge, and optionally marks definitions `noinline`. It does
not rewrite values from integers to pointers or supply hand-authored kernel IR.

Callgrind 3.24 measures 200,000 calls with `n = i % 256`, including a common C
loop and assembly entry bridge but excluding startup and output. Boehm calls
the production `mdk_alloc` with a 2 GiB initial heap; copying uses the previous
1 MiB semispace prototype without forced collection. Both sides use separate C
objects without LTO. The original kernel returns `2*n + 2`; the branch kernel
returns `n + (n >= 128) + 3` and retains allocations even with normal optimization.

| Kernel / optimization | Ordinary Boehm Ir | Managed Boehm Ir | Managed copying Ir | Allocations per arm |
|---|---:|---:|---:|---:|
| Original, normal inlining | 5,200,018 | 5,200,018 | 5,200,018 | 0 |
| Original, all functions `noinline` | 136,148,789 | 135,548,789 | 155,627,631 | 1,400,000 |
| Branch, normal inlining | 38,851,169 | 38,751,201 | 44,304,395 | 400,000 |
| Branch, all functions `noinline` | 78,489,325 | 78,489,325 | 114,438,329 | 800,000 |

Managed Boehm ranges from identical cost to 0.44% fewer instructions. These are
whole-loop deltas including code-generation differences, not isolated intrinsic
root costs. The copying prototype ranges from roughly **14% to 46% more
instructions** when allocations remain. Its debug metadata, clearing, counters,
out-of-line allocation and stack walker are still present. This strengthens the
case for the compiler strategy without establishing a competitive collector.

The [full measurements](../archive/findings/managed-compiler-pilot/benchmark.json)
include 20,000-call controls, allocation counts and binary hashes. The normal
collection schedule copies only 1,504 bytes in the original noinline kernel and
none in either branch kernel at 200,000 calls. Those schedules miss live roots
that forced collection exercises; they are not representative collection or RSS
benchmarks. No whole-compiler speedup or memory reduction is claimed.

### Correctness, refusal and build controls

The original kernel survives **7,000 forced collections** over 1,000 varying
inputs, returning checksum `251432`. Separate graph, branch and Boolean-field
fixtures return independently computed checksums `146716`, `128204` and `512`.
The optimized branch and Boolean fixtures each perform 2,000 allocations and
2,000 forced collections with nonzero root visits, so relocation is tested even
when ordinary optimization remains enabled. Evacuated semispaces are protected.
See [correctness.json](../archive/findings/managed-compiler-pilot/correctness.json).

Removing stack-root relocation or substituting pre-collection SSA values for
`gc.relocate` results makes all three noinline mutation victims fail. Skipping
the first traced payload field fails the parent–child graph case, while the
simpler cases pass. Fifteen unsupported source controls reject before LLVM
output, including generic calls, inconsistent generic-record layouts, recursive
calls, foreign calls, nullary values and unsupported code in an untaken branch
or unused function. See
[controls.json](../archive/findings/managed-compiler-pilot/controls.json) and
[refusals.json](../archive/findings/managed-compiler-pilot/refusals.json).

Memcheck reports zero errors and no leaked malloc blocks for both the
[noinline graph](../archive/findings/managed-compiler-pilot/graph-memcheck.log)
and [optimized branch](../archive/findings/managed-compiler-pilot/branch-memcheck.log)
under forced collection. The copying arm substitutes scalar output/overflow
support for `medaka_rt.c` and does not initialize Boehm (the link command still
includes `libgc`). An initial harness unnecessarily linked Boehm startup, whose
conservative stack scan produced uninitialized-value reports before the kernel.
No broad Memcheck suppression was added. The Boehm measurement arm retains its
production runtime.

Both forced rebuilds completed, and the patched compiler passed
[C3a and C3b byte-for-byte](../archive/findings/managed-compiler-pilot/fixpoint.log).
The emitter import closure typechecked without errors. Read-only source review
found no concrete admission or representation defect in the tested subset.
The evidence archive preserves the tested patch; production sources were restored.

### Boundary and next decision

The successful subset is physically monomorphic records, Int/Bool fields, plain
locals, same-layout joins and closed acyclic direct calls. The copying harness
currently handles one- and two-field records. It is single-mutator and retains
the preceding experiment's Linux x86-64 SysV, fixed-frame, RSP-spill, non-PIE
stack-walking restrictions. The test driver enters the compiled kernel through
an explicit unmanaged boundary. This is not a completed CLI startup, FFI,
closure, mutation, exception, recursive-call or generic-value ABI. Scalar
arithmetic is the real checked emitter path, although measured inputs avoid
overflow; the copying arm's overflow support aborts and is not a diagnostic
conformance implementation.

The next experiment should establish how a **generic value that may be either
an immediate or a heap object** retains reference identity through calls and
fields. Test that representation under late lowering, forced movement and
ordinary optimization, measuring extra root spills and instruction cost. A
successful small ABI experiment should precede broad metadata plumbing or a
collector rewrite. Production representation planning should consume resolved
type/layout identities and handle generic instantiation explicitly; this
closed-graph shape inference is not the intended general compiler architecture.
The representation remains a compiler/runtime concern, with no user-written
lifetimes or ownership annotations.

### Reproduction

Apply the archived patch at its pinned base in a dedicated worktree and run
`FORCE_EMITTER_REBUILD=1 make medaka` twice there. Run the driver from the evidence
checkout, pointing `--root` at the patched worktree; the pinned base predates
this evidence directory:

```sh
python3 /absolute/path/to/evidence/archive/findings/managed-compiler-pilot/reproduce.py \
  --root /absolute/path/to/patched/medaka \
  --work /var/tmp/medaka-scratch/managed-compiler-replay
```

The [driver](../archive/findings/managed-compiler-pilot/reproduce.py) builds the
typed emitter and checks the patch before replaying all cases. The
[manifest](../archive/findings/managed-compiler-pilot/manifest.json) records LLVM
and Valgrind versions plus source, binary and output hashes. The final clean
replay reused the typed probe built after both forced rebuilds via `--emitter`;
it regenerated all kernel LLVM, binaries and measurements in an empty directory.
This archive is experimental evidence, not an enrolled production gate.

## 2026-11-09 — Late LLVM statepoints preserve allocation elimination

**Recommendation: advance late statepoint lowering to a bounded compiler
integration experiment; retain Boehm in production.** The previous shadow-root
pilot exposed an optimization barrier. This follow-up shows that LLVM can keep
managed references abstract during optimization and introduce relocation afterward,
preserving allocation elimination on the same seven-allocation computation.
Where allocations remain, the measured instruction cost with Boehm is within
half a percent of the ordinary arm. That justifies testing the compiler approach;
it does not establish a faster collector or a whole-compiler speedup.

This is **hand-authored LLVM, not Medaka compiler output**. The archived
[probe.ll](../archive/findings/gc-statepoints/probe.ll) separates tagged scalar
`i64` values from `ptr addrspace(1)` managed references and declares address
space 1 non-integral. Its kernel computes `2*n + 2` through immutable records and
closed calls. Arithmetic is unchecked tagged-integer arithmetic, exercised only
for `n = 0..255`; it does not implement all Medaka overflow behavior. Compare
arms within this experiment, not absolute instruction counts against the earlier
compiler-generated pilot. No production compiler or runtime source changed.

### Optimization and cost

Three pipelines use LLVM 21.1.8, `llc -O2`, and separately compiled C runtimes
without LTO: ordinary `default<O2>`, early
`rewrite-statepoints-for-gc,default<O2>`, and late
`default<O2>,rewrite-statepoints-for-gc`. Each ends with LLVM verification.
The late pass produces stack maps and `gc.relocate` uses after calls that may
collect. This follows LLVM's documented
[statepoint approach](https://releases.llvm.org/21.1.0/docs/Statepoints.html).

Callgrind 3.24 counts the common C loop and assembly entry bridge, excluding
startup and output. All arms return checksum `51387712` for 200,000 calls.
The Boehm arms call **the production `mdk_alloc` fast path**, compiled from the
pinned runtime, with a 2 GiB initial Boehm heap. The copying arms use a 1 MiB
semispace without forced collection. Allocation counters independently verify
elimination. See [benchmark.json](../archive/findings/gc-statepoints/benchmark.json)
for the 20,000-call scaling control and binary hashes.

| Optimization / runtime | Instructions, 200,000 calls | Allocations |
|---|---:|---:|
| Ordinary inlining, Boehm | 3,800,018 | 0 |
| Late statepoints, inlining, Boehm | 3,800,018 | 0 |
| Late statepoints, inlining, copying prototype | 3,800,018 | 0 |
| Early statepoints, inlining allowed, Boehm | 131,947,227 | 1,400,000 |
| Ordinary, all functions `noinline`, Boehm | 133,347,227 | 1,400,000 |
| Late statepoints, all functions `noinline`, Boehm | 132,747,227 | 1,400,000 |
| Late statepoints, all functions `noinline`, copying prototype | 152,824,556 | 1,400,000 |

Late lowering preserves zero allocations and exactly the ordinary instruction
count when inlining is allowed. Early statepoint lowering retains all seven
allocations per call, reproducing the pass-placement problem without shadow roots.
In the forced-allocation comparison, late statepoints with Boehm use 0.45% fewer
instructions. This is a whole-loop delta, including code-generation differences
and common harness overhead, not a claim that root tracking has negative cost.

The copying prototype uses **14.61% more instructions** than ordinary Boehm.
It still has per-object debug metadata, clearing, counters and a bounded stack
walker; it is not a tuned nursery. Its 47 collections copy just 1,504 bytes in
this run. The tiny retained graph and unequal heap budgets cannot establish
representative collection throughput, memory savings, or a collector winner.

There is also a size cost. Across the noinline probe object, LLVM IR grows from
7,224 to 19,409 bytes and the object from 2,720 to 6,000 bytes, including 2,720
bytes of stack maps. These are probe measurements, not compiler build-time or
application code-size predictions. See
[code-size.json](../archive/findings/gc-statepoints/code-size.json).

### Relocation correctness and the representation boundary

With collection before every allocation and the evacuated space protected,
1,000 noinline kernel calls survive **7,000 collections** and return `251432`.
Separate positive cases retain a leaf over an explicit collection, keep children
alive through a parent, merge references through a branch, and pass a reference
into and back out of a collecting function. These also pass with ordinary
inlining enabled and report nonzero root visits; the fully eliminated kernel
alone would prove nothing about relocation. The branch case retains a pointer
phi in the noinline late-lowered IR. See
[correctness.json](../archive/findings/gc-statepoints/correctness.json).

The negative boundary case converts the reference to `i64`, passes it through
an opaque identity function, collects, then converts it back. It faults under
the moving runtime and passes with nonmoving Boehm. The pointer-preserving call
case passes under movement. **A generic word cannot simply be reinterpreted as
a managed reference at the last minute.** This tests loss of reference identity;
it does not implement or validate a complete polymorphic tagged-value ABI.

Removing stack-root relocation or replacing relocated SSA values with their old
values makes the kernel, graph and leaf cases fault. The latter mutant still
passes LLVM's verifier. Skipping the first traced payload field makes the graph
case fault while the simpler cases still pass, documenting that coverage gap.
See [controls.json](../archive/findings/gc-statepoints/controls.json).
[Memcheck](../archive/findings/gc-statepoints/memcheck.log) reports zero errors
and no leaked malloc blocks for 1,000 inline graph calls under forced collection;
the mmap semispaces are explicitly unmapped as well.

### Scope and next compiler experiment

The runtime reads LLVM's
[version 3 stack maps](https://releases.llvm.org/21.1.0/docs/StackMaps.html).
The assembly bridge and walker are deliberately limited to Linux x86-64 SysV,
non-PIE linkage, fixed stack frames and RSP spill locations. They use an explicit
unmanaged stack boundary, snapshot base/derived pairs before changing aliased
slots, and reject unsupported maps. Nonzero derived offsets, register roots,
dynamic frames, exceptions, tail calls, closures, mutation, threads, reentry and
general FFI are not validated. The leaf observer borrows a pointer without
collecting or retaining it; this is not a general native-call contract.

The compiler audit found semantic type facts, but not enough physical
representation facts for general moving GC. `RuntimeType` distinguishes useful
scalar cases, while `RTCon` can describe both allocated objects and immediate
nullary constructors, and `RTValue` is unresolved or generic. Record field access
retains its record identity and ordinal but lacks the solved field type and
physical reference kind. The existing constructor field type-head strings are
not sufficient for a GC layout or generic instantiation.

The next bounded implementation should therefore preserve managed-reference
identity for **known nonempty monomorphic records, scalar fields, plain lets,
same-kind branch joins, and closed acyclic direct calls**. Derive references
from known allocation provenance, not from `RTCon` alone; reject ambiguous,
generic, static and external values. Semantic field/type identity belongs in
typecheck/Core facts; the native backend derives its physical representation.
Use a field computed from a runtime input so LLVM cannot satisfy the test by
hoisting a constant record. No new ownership or lifetime syntax is needed.

Advance only if actual compiler-generated code preserves allocation elimination,
passes the relocation mutations, and keeps tracking cost small against the
production allocator. Then measure representation coverage and compile-time
cost on representative compiler code before widening the ABI or choosing a
collector. Mixed generic values remain an explicit open design question.

### Reproduction

The [driver](../archive/findings/gc-statepoints/reproduce.py) needs LLVM 21,
Valgrind headers and Boehm development files. It checks the production runtime
hash against base `d9b163c050df141e2c944e89d94a946293553df1`, builds every arm,
runs stress tests and mutations, measures instructions, and records tool versions
and source/artifact hashes in
[manifest.json](../archive/findings/gc-statepoints/manifest.json). Use an empty
scratch directory:

```sh
python3 archive/findings/gc-statepoints/reproduce.py \
  --root /absolute/path/to/medaka \
  --work /var/tmp/medaka-scratch/gc-statepoints-replay
```

The replay passed from a fresh directory. This experiment consumes hand-authored
LLVM and the unchanged C runtime, so compiler rebuild/fixpoint timings would not
validate its generated code; no such claim is made. The archive is evidence,
not an enrolled production gate or an enabled compiler feature.

## 2026-11-09 — Precise relocation pilot: reject early shadow-root lowering

**Recommendation: retain Boehm and do not extend this pilot into a production
collector. Preserve allocation elimination before choosing a precise-root ABI.**
The lifetime evidence below still motivates a nursery. This experiment identifies
a compiler integration cost that the allocator-only headroom experiment omitted:
explicit roots introduced before LLVM optimization can prevent allocations from
being eliminated at all. This is a rejection of the measured lowering, not of
precise or generational GC. No source-language or ownership-annotation changes
were needed.

The archived [experiment.patch](../archive/findings/precise-gc-pilot/experiment.patch)
applies to `1365f981bb12488ace6a62dd7659a8cb5f0390e6`. It changes the existing LLVM
emitter behind a default-off flag, with a validator admitting only typed,
prelude-free Int/Bool values, immutable records, plain lets, conditionals and
saturated calls in an acyclic function graph. Every accepted expression is an
odd immediate or an exact managed-record base. Function frames hold initialized
tagged root slots; values are reloaded after possible collections and temporary
roots are cleared at expression-scope exit. The C runtime copies between two
semispaces and traces the declared record payload, excluding its scalar header.
It is a single-mutator correctness prototype, without generations, mutation
barriers, FFI support, recursion or production allocation fast paths. The patch
is evidence, **not an active compiler feature**.

### Correctness and controls

Two compiler-generated fixtures return the independently expected `42` at both
`-O0` and `-O2` while collecting on every allocation and protecting the evacuated
semispace. They exercise earlier arguments surviving later argument allocations,
both conditional branches, aliases, returned references, and a parent retaining
children across a later allocation. Removing root stores or reloads fails on
both fixtures; skipping the first traced field fails on the parent–child graph
fixture. The simpler fixture does **not** detect that layout mutation, which is
why the graph fixture is separate. See
[controls.json](../archive/findings/precise-gc-pilot/controls.json).

A C driver calls the compiled kernel 1,000 times with varying inputs. In a 4 KiB
semispace it survives **7,000 forced collections**, returns checksum `251432`,
and reports a 64-byte maximum copied live set. Frame balance is checked at
program return. Twelve unsupported-program controls reject before emitting LLVM,
including recursion, mutual recursion, globals, closures, and unsupported values
inside unused functions and untaken branches. These are bounded source cases,
not proof over arbitrary malformed Core. Valgrind Memcheck reports zero errors
and no leaked malloc blocks for the positive graph case. The mmap semispaces are
also explicitly unmapped. Clang 21's ASan runtime was unavailable; no ASan result
is claimed.

### Cost of the compiler integration

Clang 21.1.8 compiles all measured kernels at `-O2`, without LTO. A common C loop
calls the compiled Medaka kernel with `n = i % 256`; the semantic answer is
`2*n + 2`. The kernel's linkage alone is changed from internal to external for
this harness. Callgrind 3.24 measures only that loop, excluding process startup
and output. The totals below are for 200,000 calls; the 20,000-call controls show
the same scaling. `totals:` is used from Callgrind's output: its `summary:` is
zero after the stop-instrumentation request and is not the measured total.

| LLVM optimization allowed | Ordinary Boehm | Rooted Boehm control | Rooted copying prototype |
|---|---:|---:|---:|
| Ordinary inlining | 3,600,018 Ir | 194,146,284 Ir | 203,253,021 Ir |
| All five Medaka functions marked `noinline` in both arms | 130,346,284 Ir | 211,346,284 Ir | 220,453,021 Ir |

The ordinary optimized kernel allocates **zero** objects: LLVM reduces it to
scalar arithmetic. Both rooted variants retain seven allocations per call.
Separate counted-allocation controls confirm this, rather than inferring it
only from assembly. That makes the first row an allocation-elimination failure
case, not a meaningful collector ranking. The copying prototype costs 56.46
times as many instructions on this deliberately small control.

The second row prevents cross-function elimination in both arms: each performs
seven allocations, requesting 136 bytes per call. Rooted Boehm uses **62.1% more
instructions**, and rooted copying **69.1% more**, than ordinary Boehm. The rooted
Boehm control maintains the same frame chain but delegates allocation to the
ordinary allocator. Its delta includes changes to generated code and inhibited
optimizations, not merely instructions storing roots. Copying versus rooted
Boehm additionally changes metadata, checks, zeroing, statistics and collection.

Boehm has a pinned 2 GiB initial heap and performs no collection **inside the
measured loop**; its initialization collection happens before instrumentation.
Copying uses a 1 MiB semispace, performs 47 collections and copies 1,504 bytes in
the 200,000-call run. Its recorded maximum live set at those collections is only
32 bytes. These heap settings and this tiny live set do not establish a memory
footprint comparison or predict compiler/LSP performance. The prototype roots
scalar SSA values too, allocates unique slots without reuse, and retains lexical
values longer than a last-use analysis would. None of these results is a lower
bound on the cost of a tuned collector. Raw measurements and executable hashes
are in [benchmark.json](../archive/findings/precise-gc-pilot/benchmark.json).

### Decision and reproduction

Do not spend the next slice adding closures, mutation or a nursery to this
lowering. First establish whether Medaka can preserve managed-reference identity
through optimization and introduce relocation tracking late enough to retain
allocation elimination. LLVM's documented approach optimizes an abstract
managed-pointer representation before explicitly lowering relocation, and advises
running `RewriteStatepointsForGC` late. It also documents the per-call cost of
shadow stacks. Those are supporting design constraints, not evidence that
statepoints are a drop-in fix for Medaka's current tagged `i64` ABI. See
[LLVM 21 statepoints](https://releases.llvm.org/21.1.0/docs/Statepoints.html) and
[LLVM 21 GC integration](https://releases.llvm.org/21.1.0/docs/GarbageCollection.html).

The next decision should be about that representation and lowering contract,
with the allocation-free control preserved and the surviving-allocation control
paying for live roots. It does not require another complete collector. Continue
measured allocation elimination under Boehm in parallel. A production replacement
still needs representative workloads and the earlier CPU/memory acceptance bar.

To replay, prepare a separate worktree at the pinned base, apply the archived
patch, and perform **two** `FORCE_EMITTER_REBUILD=1 make medaka` rebuilds. Then run:

```sh
CC=clang python3 /path/to/evidence/reproduce.py --root /path/to/patched/worktree --work /empty/scratch/directory
```

The [replay tool](../archive/findings/precise-gc-pilot/reproduce.py) requires Clang
21, Boehm development files and Valgrind with its headers. It builds the typed
probe, emits the fixtures, checks relocation and refusals, and repeats all
instruction and allocation-count controls. It never patches source or switches
branches. These archived manual experiment tools are not CI gates. The recorded
run is Linux x86-64; no macOS execution result is claimed.

Validation: two forced compiler rebuilds, followed by a rebuilt typed probe and
a complete replay, passed. The experimental compiler also passed C3a and C3b
byte-for-byte self-compilation. The ordinary benchmark LLVM matched the existing
typed emitter's output byte-for-byte. The final evidence-only change restores
all production compiler/runtime source; the archived patch still applies cleanly.

## 2026-11-09 — Allocation lifetime and allocator headroom

**Recommendation: pursue one compiler-integrated precise generational-GC pilot;
keep Boehm in production until that pilot pays for roots, relocation and barriers.**
Continue eliminating measured allocation hot spots alongside it. These results
justify the pilot, not a collector replacement or a promised speedup. Medaka
source syntax, ownership rules and user-written lifetime annotations need not
change. C-runtime helpers and foreign-call wrappers do need a new internal
memory-management contract.

The source is pinned at `9377ca5942cf4ff54c8486cce6379730fc0b4726`, after the
prelude-index fix and dictionary specialization/report integration. Clang and LLD
are 21.1.8. Two forced ordinary compiler rebuilds completed before measurement.
The ordinary baseline uses ThinLTO and static Boehm; lifetime/site probes use
separately built, optimized LLVM with non-LTO instrumentation and dynamic Boehm.
The generic CLI probes also recheck the prelude: their stderr reports
`prelude interface stale: checking stdlib/core.mdk (compiler)`. They do not use
the shipped prelude cache of the separately measured production `./medaka`.
This applies to check/LSP lifetime probes and all four CLI headroom arms; the
fallback is held constant within each comparison. Probe times and instruction
deltas are not production-CLI results. Raw artifacts, commands, controls and
binary hashes are retained at
`/var/tmp/medaka-scratch/gc-direction-9377ca594/`; the compact durable measurements
are in [results.json](../archive/findings/allocation-direction/results.json).

The refreshed production baseline uses three repeats, one marker and a 2 GiB
initial heap. These numbers calibrate this pinned source/toolchain; they are not
before/after claims about LLVM versions. Minimum CPU time and median RSS are
reported alongside median hardware instructions. Runs shared the host with other
work, including some diagnostics, so latency and small instruction differences
are not isolated-machine results.

| Workload | Instructions | CPU seconds, minimum | Peak RSS KiB, median |
|---|---:|---:|---:|
| Full check | 148.739 B | 43.75 | 2,431,824 |
| LSP initialize/shutdown | 0.180 B | 0.05 | 23,232 |
| LSP 32 versions | 3.598 B | 1.02 | 817,672 |
| Full LLVM emission | 135.545 B | 39.60 | 4,235,480 |
| Seed inflation | 30.943 B | 4.31 | 2,270,980 |
| MST insertion, 1000 entries | 1.048 B | 0.14 | 204,800 |

A separate 99 Hz DWARF profile of full checking observes 47.87% of sampled cycles
at a `GC_*` leaf and 44.47% with a marking/reclamation/collection-named frame.
These categories overlap; reclamation can run during allocation, so neither is
collection-pause time. The allocator/collector remains a major CPU cost after
the previous source-level optimizations.

### Allocation and lifetime

The refreshed full-check census observes **532,681,655 allocation events,
16,585,365,501 requested bytes and 22,769,882,416 Boehm-accounted bytes**.
Weighted `GC_size` samples independently estimate 1.372 usable bytes per requested
byte. Thus allocator rounding is a substantial cost; subtracting requested bytes
from Boehm's total does not identify direct C allocation. These are cumulative
quantities, not retained memory. `map.balanceL` and `map.balanceR` alone account
for 3.701 GB of requests (22.31%). These totals assign each allocation to its
containing optimized function, without counting it again through callers. They
do not prove unique ownership or justify destructive updates to shared maps.

Weak links in atomic, uncollectable metadata observe sampled object retention
after forced collections. Small objects are sampled with probability 1/4096;
requests of at least 4096 bytes are all observed. Ages count subsequent intercepted
requested bytes from **allocation completion**, not elapsed time or physical
nursery size. Exit collections are excluded and insufficiently aged samples are
censored. The large workloads have one sampling seed; LSP and MST have two.

| Complete workload | Age band | Sampled-byte survival | Eligible sampled-byte coverage |
|---|---:|---:|---:|
| Full compiler check | 32–64 MiB | 6.38% | 99.69% |
| Full LLVM emission, excluding clang | 16–32 MiB | 19.79% | 99.42% |
| LSP open plus 31 changes | 1–2 MiB | 17.55–17.88% | 98.35–98.54% |
| Same LSP session | 8–9 MiB | 4.46–4.53% | 97.35–97.83% |
| Persistent MST insertion, 1000 entries | 1–2 MiB | 0.36–0.37% | 98.77–99.19% |
| Seed gzip inflation | 8–16 MiB | 2.98% | 90.70% |

These are conservative weak-link observations, not exact reachability or measured
nursery promotion rates. The bands differ and must not be ranked as equal-age
measurements. Forced collection, metadata and allocation instrumentation perturb
the process; unwrapped direct allocations are outside the census. An initial
8 MiB-checkpoint full check was stopped at 820 seconds, before completion, and
excluded; the completed replacement uses 32 MiB checkpoints. The lifetime
analyzer rejects missing totals, and controls cover birth-size accounting,
censoring, exit exclusion, rooted/dropped objects, atomic allocations, parent-child
retention, large objects, sampling frequency, accidentally scanned weak storage
and registration failure.

The emitter is an important adverse case: at 256–272 MiB, 15.79% of eligible
sampled bytes still survive. Its sampled peak retained requested storage is
1.856 GB, versus 0.596 GB for checking. These weighted observations exclude
unwrapped allocation and are not RSS or exact live-set sizes. A nursery cannot
reclaim genuinely retained data; any pilot must include emission and
large live data, rather than extrapolating from the tiny surviving MST population.

### One bounded allocator screen

The same generated program switches between ordinary Boehm, the same allocator
with collection disabled, and an eight-byte-aligned zeroed bump arena that never
reclaims. An independent, ordinarily linked executable from the same generated IR measures
observer cost. For CLI workloads this is the generic/prelude-rechecking build;
for MST it is the ordinary native application build.
All arms use one marker, a 128 MiB initial heap (not a heap limit), and a 6 GiB
virtual-address-space limit. Arena reservation alone is capped at 4 GiB. Three
rotated rounds across four arms are not a fully counterbalanced design. These
selected workloads have a single allocating mutator; this is not a threaded
allocator experiment.

The first version's per-allocation counters and thread checks added 20–27% to
instructions. Those results are retained as an observer-cost diagnostic, not a
speedup estimate for the ordinarily linked program. The corrected version adds only one dispatch branch
to the original allocator bodies and has no per-allocation accounting. Its Boehm
arm is 1.22–1.54% above the independent ordinary-link instruction count.

| Workload | Ordinary-link control Ir | Same binary, Boehm Ir | Same binary, GC disabled Ir | Arena Ir | Arena vs ordinary link |
|---|---:|---:|---:|---:|---:|
| Check lexer/import closure | 4.776 B | 4.836 B | 4.988 B | 3.562 B | −25.42% |
| LSP open plus 31 changes | 3.130 B | 3.178 B | 3.934 B | 2.726 B | −12.91% |
| Persistent MST insertion, 1000 entries | 0.968 B | 0.980 B | 1.051 B | 0.741 B | −23.46% |

All 36 runs exit successfully and compare stdout/stderr, excluding only the MST
allocation counter. LSP independently validates 32 empty diagnostic publications
and shutdown. The MST oracle validates the entry count, not all keys, values or
tree shape; it is a performance/count smoke, not a full semantic-equivalence
proof. Arena controls verify alignment, zero fill, retained contents and the cap;
a dirty-memory mutant fails. Sampled and counted full checks match the corresponding diagnostic control on
stdout/stderr, as does sampled emission. Decoded gzip bytes match system gzip.

The arena's median peak RSS rises from 151,932 to 688,556 KiB for the lexer check
and from 150,436 to 633,448 KiB for LSP. MST goes from 145,120 to 134,584 KiB.
Retaining everything is therefore not a usable memory strategy. Disabling
collection alone does not reduce instructions here: allocation/reuse and locality
also change, so this arm is not a pure subtraction of collector cost. CPU times
are descriptive on a shared host; instructions are the primary screen metric.
The arena omits roots, object descriptors, barriers, copying and mature collection,
and zeroes atomic payloads too. It is an optimistic diagnostic, not a prediction
or mathematical upper bound: a collecting nursery may have better locality than
an ever-growing arena, while paying costs this screen omits.

### What the investment actually entails

The desired mechanism is cheap young allocation plus tracing/copying of the
surviving minority, with a mature heap and correct old-to-young references.
OCaml is a relevant precedent, including its explicit C-root and mutation-barrier
contract ([OCaml 5.4 C interface](https://ocaml.org/manual/5.4/intfc.html)). LLVM
statepoints provide relocation machinery, but require the compiler to expose live
managed references and base/derived relationships; current opaque `i64` values
are not automatically a root map ([LLVM 21 statepoints](https://releases.llvm.org/21.1.0/docs/Statepoints.html)).

The code audit identifies six dependent implementation slices, not an allocator
swap:

1. Preserve physical object layouts and distinguish managed values from raw
   integers/code pointers through temporaries and field loads. Core binder types
   and constructor arity alone do not supply this information.
2. Track values live across allocating calls, including earlier arguments and
   branch joins; relocate/reload them and preserve tail-call frame handoff.
3. Define the collector ABI, descriptors, young allocation/promotion and mature
   heap. No untracked references may cross between managed and Boehm objects.
4. Update runtime helpers and stores: refs, arrays, fill/blit, allocation-capable
   callbacks, and tail-recursion-modulo-constructor destination pointers.
5. Cover globals, TLS, signal-safe buffered output, foreign string/array borrows,
   callbacks and worker-thread safepoints. Interior pointers need rooted bases
   plus offsets, pinning or copying appropriate to their contract.
6. Integrate the ordinary multi-module build and self-hosting fixpoint, then run
   semantic and whole-workload performance checks with all those costs enabled.

Concrete audit anchors are `compiler/backend/llvm_emit.mdk` (argument sequencing,
field/array loads, `arrayMakeWith`, `setRef`, `arraySetUnsafe`, TRMC and `musttail`),
`compiler/types/runtime_types.mdk` (`RTValue`), `compiler/ir/constructor_facts.mdk`,
`runtime/medaka_rt.c` (array mutation, stdout interior-pointer stash and threads),
`compiler/backend/llvm_preamble.mdk` (allocator effects) and
`compiler/FFI-ABI.md` (borrowed strings/array copyback). Allocator/LLVM effect
attributes must remain truthful when collection relocates other reachable data.

Select one integration path first: compiler-owned layouts and live-root facts,
with an explicit root/reload protocol and a minimal copying collector for a
fail-closed immutable, direct-call subset. It must survive forced collections
between argument evaluations and across branches, and stale-root/layout mutants
must fail. This first slice establishes correctness and rooting cost; it is not
the evidence required to migrate production. Avoid another independent LLVM
text parser or a collection of standalone collector microbenchmarks.

Proceed to replacement only after a real generated-code workload pays the full
root/barrier/runtime cost and earns roughly 20% representative CPU/instruction
savings, or a substantial agreed memory reduction, with acceptable latency and
no semantic regressions. Include full checking, emission, sustained LSP edits
and retained application data before adopting it. The present screen cannot
satisfy that gate. In particular, the 13% reduction describes the generic CLI
with prelude rechecking; it is neither a production-LSP gain nor a hard ceiling
on one.

Compiler-inserted reference counting/reuse remains a credible alternative:
[Perceus](https://www.microsoft.com/en-us/research/publication/perceus-garbage-free-reference-counting-with-reuse-2/)
shows that users need not write ownership annotations. This study measures
lifetime, not uniqueness or reference-update cost, so it does not disprove RC.
Generational tracing is the first candidate because short-lived allocation is
measured directly; a separate RC implementation would require an additional
ownership/reuse case that these data do not establish. Whole-request arenas are
likewise not justified by these measurements: they do not establish escape
boundaries, and LSP/stateful applications retain values across requests.

## 2026-11-08 — Prepare prelude bindings once per name scope

`frontend/name_scope.mdk` rebuilt `declsByName` on every prelude lookup and
`methodOrigins` on every successful one. `NameScope` now owns an immutable map of
the classified prelude bindings. Construction reuses the method index already
needed for import classification. The first origin still answers, and each scope
retains the prelude it was given; no process-global cache or identity key is used.

Production before/after binaries were built in separate trees from
`59dd0e71285ec0b372f53d47ab0034abfe9a4984` and this source change, with the ordinary
ThinLTO/static-Boehm build. All runs used `MEDAKA_STRICT=1`, `GC_MARKERS=1` and
`GC_INITIAL_HEAP_SIZE=2147483648`. Three alternating pairs used `perf stat -e
instructions,cycles` and `/usr/bin/time -v`; emission has one pair. The shared box
also ran diagnostics, so instruction counts are the primary signal and minimum
CPU time is descriptive, not an isolated latency result.

These measurements predate the dictionary-specialization change in #5000. The
integration with that change reruns semantic and allocation-budget checks; the
whole-workload numbers here describe the pinned comparison above.

| Workload | Instructions before → after (median) | Change | CPU seconds before → after (minimum) |
|---|---:|---:|---:|
| Check `compiler/driver/medaka_cli.mdk` | 194.859 B → 148.487 B | −23.80% | 42.90 → 35.89 |
| LSP initialize/shutdown | 171.685 M → 177.457 M | +3.36% | 0.04 → 0.04 |
| LSP open + 31 changed versions of a small list-importing file | 3.135 B → 2.988 B | −4.70% | 0.57 → 0.66 |
| Emit `llvm_emit_modules_main.mdk` LLVM, without clang (one pair) | 134.293 B → 135.784 B | +1.11% | 35.57 → 35.08 |

Check stdout/stderr agree. All LSP protocol messages agree after normalizing only
the compiler-tree URI in imported-file diagnostics; raw framing lengths differ
with the path. The emitter compiles changed compiler source, so its LLVM is not
expected to equal the baseline. The new eager index has a construction cost even
for a scope whose consumer only reads collisions; the lookup budget below excludes
that cost. The small startup/emission increases remain visible rather than being
averaged into the full-check improvement. No peak-RSS reduction proportional to
the allocation reduction is claimed.

A separate production run with a 128 MiB initial heap (not a heap limit) completed
54 collections, versus 85 before the change. Peak RSS was 2,308,404 versus
2,246,260 KiB: fewer allocated bytes and collections did not translate into a
smaller peak resident footprint in this pair. These single GC-statistics runs are
descriptive and are separate from the instruction-count comparison above.

The existing allocation census uses a separate non-LTO, dynamically linked build
with optimized-LLVM allocation-site instrumentation. Both its plain and counted
checks exit zero with identical stdout/stderr, including the normal generic-CLI
prelude recheck fallback. Its baseline and changed check stdout also agree:

| Full-check allocation measure | Before | After | Reduction |
|---|---:|---:|---:|
| Intercepted allocation events | 744,741,330 | 529,852,923 | 28.85% |
| Requested bytes | 23,347,594,368 | 16,487,138,500 | 29.38% |
| Boehm cumulative bytes | 32,121,817,264 | 22,640,669,904 | 29.52% |

These are cumulative quantities, not live memory. The census report's subtraction
labelled “other GC_malloc” includes size-class rounding and must not be interpreted
as attribution to direct C allocation. Reproduce with `CENSUS_WORK=<output>
GC_INITIAL_HEAP_SIZE=2147483648 GC_MARKERS=1 sh test/alloc_census.sh`, with
`MEDAKA_STRICT` unset for its generic CLI; inspect the inner check exits and output
comparison because the report script itself always exits zero.

The native allocation regression performs 4,096 alternating hits/misses against
128 prelude exports. Its 2 MiB lookup budget passes after the change and fails on
the baseline at 330,358,784 bytes. Scope construction is outside the measured
interval. Semantic tests retain distinct simultaneous preludes and pin duplicate
origin order, alongside the existing shadow/import cases in both eval and native.
The Makefile enrolls both tests; preflight now maps `name_scope.mdk` to the
resolver's gates and includes shadow semantics.

A new 99 Hz DWARF profile of the production full check has 47.60% of sampled
cycles in `GC_*` symbols and 45.50% with a marking/reclamation/collection-named
frame. Reclamation may run during allocation, so the latter is not collection-pause
time. Remaining large allocation sites include `map.balanceL` (36.38 M),
`map.balanceR` (31.96 M), `List.andThen` Cons (13.77 M), `map.set` (10.67 M) and
`map.bin` (10.62 M). These are individual sites, not totals per function, and do
not prove unique ownership or safe destructive reuse. Memory-management costs
remain substantial after removing the repeated index construction.

Raw production receipts, the URI-aware comparison, CPU profile and allocation
census were retained in `/tmp/medaka-name-index`; the earlier valid census is in
`/tmp/medaka-perf-comparison-59dd0e7`. No collector or language-surface change is
part of this optimization.

### Typed-Boehm header screen: rejected

A scratch experiment screens part of #4091 after the name-scope fix. The same
non-LTO compiler binary switches between ordinary `mdk_alloc` (including its
existing free lists), `GC_malloc_explicitly_typed` scanning every requested word,
and the typed allocator scanning every word except the header. Descriptor setup,
site dispatch and validation are common to all three arms. Atomic allocations and
direct C-runtime allocations retain their original treatment. This is an allocator
ablation, not a production-build comparison or a moving-collector trial.

The selected fixed-size shapes cover 48,286 sites and 412,807,432 allocations in
the separate full-check census: 98.30% of generated-site events, or 77.91% of all
intercepted events. All possible payload words remain conservatively scanned;
this does not distinguish pointers from integers in polymorphic fields. The
experiment requires 64-bit words and assumes the current single mutator.

Three alternating repeats per mode used the same full check, LSP initialization
and 32-version LSP workloads, `GC_MARKERS=1`, and a 2 GiB initial heap. All 27
commands succeeded; check and LSP stdout/stderr matched exactly across modes, and
each LSP session validated its expected diagnostic publications and shutdown.

| Full check, medians of three | Ordinary allocation | Typed, all words | Typed, skip header |
|---|---:|---:|---:|
| Instructions | 182.375 B | 251.807 B | 252.688 B |
| CPU seconds | 41.06 | 50.00 | 52.14 |
| Peak RSS, KiB | 2,426,204 | 2,479,368 | 2,477,720 |

Skipping headers costs 38.55% more instructions and 26.98% more CPU than ordinary
allocation in this screen, with no RSS benefit. Compared with the typed all-word
control, it provides no stable instruction reduction (the median is 0.35% higher).
The 32-version LSP instruction medians likewise increase from 4.709 B to 7.553 B.
These results do not justify adding typed-header allocation to production. They
do not rule out richer field layouts, an improved typed-allocation fast path, or
a generational collector with a different allocation and reclamation strategy.

An initially broader selector was invalid: the existing census's nearby-header
heuristic labelled four optimized allocation sites as closures although LLVM had
shared each allocation with a constructor branch. Skipping the apparent code slot
then skipped a live constructor field; the full check failed with corrupted
diagnostics. Those measurements were rejected. The corrected screen skips only
word zero, which every emitted allocation shape uses for scalar tag/arity/length,
and leaves the ambiguous word one traced. Base and interior-root retention controls
exercise both branches; a mutant that skips word one fails on the constructor
branch. Header-only weak references clear and payload references survive until
the owning root is dropped. This is a concrete reason to preserve compiler-owned
layout information through optimization rather than reconstruct it from nearby
LLVM stores for a production collector.

Scripts, artifact hashes, rejected receipts and final measurements are retained
under `/tmp/medaka-layout-screen`. The follow-up direction remains explicit
compiler/runtime layouts and roots for one bounded generational-GC experiment,
with unchanged user syntax. That experiment must measure a whole-workload win
after root/barrier costs, preserve tail calls and C-runtime references, and include
retained-data controls before a collector replacement is justified. This screen
does not provide that evidence.

## 2026-11-08 — Bounded dictionary specialization

The subsequent [real-workload experiment](../archive/findings/dictionary-specialization/FINDINGS.md)
adds an opt-in selection report and compares the same merged compiler with only
specialization disabled. On a real compiler front-end workload it saves 7.52%
of Callgrind instructions, but only 0.021% of allocated bytes; executable size
grows 0.48%. PDS incremental MST insertion has no useful instruction or
allocation benefit. Global budgets are not exhausted; the per-function cap
rejects RegKey map operations. Measured warm builds were slower under changing
shared-host load, so the report does not attribute that increase to the pass.
LLVM already devirtualizes the rejected RegKey get's outer comparison in the
remaining generic function. The report recommends retaining current selection,
budgets and shapes; any expansion must beat that residual code and resolve
compilation cost under stable load.

`ir/core_specialize.mdk` copies small recursive functions at saturated calls with
a closed, prerequisite-free dictionary. It retains the generic ABI and source
runtime-type facts, resolves direct uses of that given, and redirects recursion
only when the witness is unchanged. Limits cap workers per function, total workers
and copied expression nodes. Generic bodies remain available; original
prelude and impl bodies remain program-independent. The design and precedents are
in `archive/design/DICTIONARY-SPECIALIZATION-MVP.md`.

**Reproduce:** run `python3 scripts/bench_dictionary_specialize.py --medaka
<absolute compiler path> --output <fresh output directory>` for each arm. It
records compiler/emitter/fixture hashes, uses Callgrind with a 2 GiB initial GC
heap, and subtracts each mode's zero-iteration instruction count from its
100,000-iteration count. Checksums are independently pinned. Both compilers were
built in their own trees; baseline is `59dd0e71285ec0b372f53d47ab0034abfe9a4984`.
The optimized emitter was force-rebuilt twice before the final measurement.

The fixture contains *reachable String and Int callers* of the same `map.get`.
An initial String-only control was already devirtualized by LLVM: generic and
manual lookup differed by less than 0.01% in instructions and both allocated
zero bytes. Wall-clock differences on the loaded machine were misleading. With
the second dictionary, baseline machine code retained an indirect method call
per comparison and allocated the successful `Some` result. Specialization lets
LLVM eliminate both.

| Measure | Baseline | Specialized |
|---|---:|---:|
| String generic lookup, instructions after setup subtraction | 96,176,451 | 62,321,129 |
| String handwritten control, instructions after setup subtraction | 62,258,159 | 62,314,443 |
| String generic lookup, allocated bytes inside measured loop | 2,560,000 | 0 |
| String handwritten control, allocated bytes inside measured loop | 0 | 0 |
| Int generic lookup, instructions after setup subtraction | 50,554,337 | 27,004,275 |
| Native executable bytes | 222,912 | 218,384 |
| Emitted LLVM IR bytes | 827,570 | 845,945 |

String lookup uses **35.2% fewer instructions**, matches handwritten descent, and
allocates nothing in this loop. Int lookup uses **46.6% fewer instructions**.
String `has` is a negative control: its one dictionary was already optimized.
The binary shrinks about 2%, while input LLVM IR grows about 2.2%; cloning costs
IR even when later optimization shrinks machine code. Build seconds are recorded
but the single runs under shared-machine load do not establish a timing change.
These are workload-specific results, not a claim of a 35% faster compiler.

The compiler's `omLookup` and `omHasKey` now delegate to stdlib `get` and `has`,
removing their handwritten String tree descent.

**Compiler controls:** `medaka check` on the same fixture, under Callgrind with
the same pinned heap, uses 1,313,509,662 instructions before and 1,321,249,057
after (**+0.59%**), with identical signature output and no diagnostics. This
checks the compiler's own generated code and stdlib delegation; `check` does not
run the new Core pass. A direct optimized-emitter run uses 1,865,435,694
instructions; inclusive Callgrind attribution gives `specializeWith` 2,048,350
(**0.11%**). This measures the pass's
cost on this fixture, not a universal bound.
The compiler executable itself changes from 15,433,584 to 15,382,360 bytes, and
the emitter from 8,842,768 to 8,800,992 bytes with the same build settings.

---

## 2026-11-02 — Method tables: dictionary dispatch (#4786)

Dictionaries are method tables on both backends (`compiler/RUNTIME-DESIGN.md` §8.7). The
native `dispatch_rt` number was re-measured on the final emitter; the byte counts come from the
shared-helper step below, and the wasm numbers from the own-count closure step, as each row says.

**Method.** Isolated trees, `MEDAKA_STRICT=1`, minimum of 5 runs per binary. The box was at
load ~22, so expect ±30% on any single number. The `test/bench_fixtures/dispatch` row is folded
by clang (0.014 s) and cannot measure dictionary dispatch. The measured probe is a polymorphic
loop with the dictionary as a runtime parameter (`dispatch_rt`):

```
gmax : Ord a => a -> a -> a
gmax a b = if a <= b then b else a

loopP : Ord a => a -> a -> Int -> a
loopP acc x n = match n
  0 => acc
  _ => loopP (gmax acc x) x (n - 1)

main : <IO> Unit
main =
  println (loopP 0 5 50000000)
  println (loopP 0.0 5.0 50000000)
```

**Numbers** (before = the tree before method tables; after = with them and the entry-block
alloca fix):

| measure | before | after |
|---|---|---|
| native `dispatch_rt`, min of 5 alternating | 0.134 s | 0.0138 s (0.0163 s before the tail-position change) |
| native binary bytes, dispatch / dispatch_rt / fib | 194528 / 213224 / 196280 | 194528 / 196328 / 196336 |
| native `medaka` binary bytes | 14675312 | 14630152 |
| native IR lines, tiny program (`diff_compiler_ir_size`, ceiling 15000) | 14704 | 14360 |
| dispatcher defines, dispatch / dispatch_rt | 13 / 12 | 0 / 0 |
| wasm bytes, dispatch | 68610 | 19499 |
| wasm bytes, hello / fib (not re-measured after the own-count closures) | 36630 / 35960 | 12312 / 12745 |
| wasm `dispatch.mdk` under node, min of 5 | 1.314 s | 1.12 to 1.22 s |

The first method-table emitter was 2.7x slower than the dispatchers on `dispatch_rt`
(0.406 s against 0.152 s). The cause was not the indirect call: `emitApplyAny` and
`emitApplyRuntime` emitted their result-slot and argv `alloca`s in the block they were
reached from, which is past the null test of `loadSlot`. An `alloca` outside the entry block
is dynamic, so LLVM could not promote it to a register, inline the callee, or fold the
constant table. The emitter now tags those `alloca`s and `hoistEntryAllocas` moves them to
the define's entry block, with the slot ABI, the null trap and the arity check unchanged.
Inline, the per-site null test and the two paths of `emitApplyAny` grew native IR about 18%
(tiny program 17433 lines); each slot call in non-tail position is now one line calling a shared
`alwaysinline` helper per argument count (`@mdk.slotcall.<n>`), which clang inlines back, so the
IR is below the tree before method tables and the bench binaries move by at most 8 bytes. A slot
call in tail position is emitted inline with a `ret` in each branch instead, because a call to
the helper joins its two paths before `ret` and clang does not turn that into a jump: deep
recursion through a runtime dictionary stays a tail call (`test/wasm/fixtures_modules/tail_sites.mdk`,
case `rdict`). The 30 tail sites in the prelude cost about 830 IR lines, so the tiny program is
14360 lines.

Wasm: an impl runs at its own value count on both backends. A wasm dictionary carries, per slot,
a closure of that count, used by sites whose argument count differs from the declared one and by
method values; the exact-count path is the declared-arity `call_ref`. The dictionary is one
`$dict` struct, so a no-requires dictionary is no longer an `i31`.

---

## 2026-10-13 — `check` retention census and per-module release (#4090)

**Census** (`make retain-census`, new): every allocation carries a header naming its
site; every 1 GB allocated the run collects and sums reachable bytes per site. On
`check compiler/driver/medaka_cli.mdk` at `585e3e85e` the tagged live set grew to
763 MB. Three owners:

| owner | live at end | why |
|---|---|---|
| `++` spines, `graphModuleWorker` (`implDecls = accAll ++ prog`) | 117 MB | one fresh copy of the impl universe per module, each held by that module's `StampCtx` until the graph-end drain |
| `++` spines, `chainGo` (`accAll2`/`accData2`) | 118 MB | the no-key arm was not a tail call, so every frame kept its copies reachable from the stack |
| parser + desugar trees, twice | ~250 MB of ~330 MB of trees | `check`'s multi-module arm loaded, parsed, desugared and resolved the graph, then `analyzeProjectFull` loaded and did it all again; the first copies stayed live through the typecheck |

**Fix:** `StampCtx` keeps only the interface decls (`ifaceSupersOf` is the
universe's one reader on the drain); `chainGo`'s no-key arm is a tail call;
`check` hands its loaded graph to `analyzeLoadedFull` and runs its own front pass
(desugar, resolve gate, entry exhaust) in a helper that returns strings, so that
copy is garbage before the typecheck. After: peak tagged live 353 MB. What is left
at peak: typecheck state 101 MB (per-module `PerRun`s and goals the graph-end drain
replays), one parse 94 MB, one desugar 39 MB, resolve stamps 21 MB.

**Numbers**, stage-B `./medaka` vs `main`'s, 4 interleaved runs, `GC_MARKERS=1`, box
under moderate load (CPU = user+sys):

| | main | this change |
|---|---|---|
| CPU-s | 22.9 / 23.6 / 24.5 / 25.2 | 20.1 / 19.6 / 21.5 / 19.6 (≈ −16%) |
| collections | 41–42 | 40 |
| Σ live over collections | 5.57–5.78 GB | 4.65 GB |
| mark time (GC_PRINT_STATS sum) | 11.2–12.8 s | 9.3–10.3 s |
| final heap | 1.43–1.48 GB | 0.97 GB |

**Retention alone is not a CPU lever under the current heap policy.** The two
retention fixes measured on their own (one-stage builds at the production 128 MiB
preset) cut peak live 383 → 275 MB and final heap 1.22 → 0.99 GB with Σlive and CPU
unchanged: Boehm sizes the heap from what survives (free-space divisor 1), so a
smaller live set means proportionally more frequent collections and the same total
marking. The CPU win above is the single load, which removes allocation. Heap size,
by contrast, does move CPU at the top of the range: same binary, `GC_INITIAL_HEAP_SIZE`
128 MiB / 512 MiB / 1 GiB / 2 GiB → 21.6 / 20.0–21.7 / 20.2 / 16.6–17.2 CPU-s (42 / 24 /
18 / 9 collections), final heap 1.48 → 2.1 GB at 2 GiB. At 1 GiB this matches the
negative result on #4093; 2 GiB is not noise.

---

## 2026-10-12 — per-gate link profile (#4089)

`test/gates.toml` gained a required `link = "production" | "differential"` field;
`test/run_gates.sh` exports `MEDAKA_NO_LTO=1 MEDAKA_CLANG_OPT=-O1` for the 29
`differential` rows (pure output-comparison gates). Everything that grades
speed, emitted size, stack depth, link behaviour or builds the compiler stays
`production`. Sentinel for deep TCO at `-O1` without LTO:
`test/engine_fixtures/default_deep_recursion.mdk` (10M-deep tail calls, passes).

`diff_compiler_engines_part1`, `GC_MARKERS=1 JOBS=7`, 12-core box, four runs per arm
(user+sys CPU-s; wall s):

| arm | CPU-s | wall |
|---|---|---|
| production (`-O2` + ThinLTO) | 331, 356, 355, 358 (mean 350) | 62.6–71.0 |
| differential (`-O1`, no LTO) | 296, 295, 287, 276 (mean 289) | 56.3–61.6 |

−17.6% CPU on the means; stdout byte-identical between arms. Part of the drop
is fewer ThinLTO worker threads oversubscribing the 7 jobs, not only optimiser work.

---

## TL;DR (overnight session 2026-06-10 → 11)

**Emitter self-compile: 12.04 s → 2.12 s = 5.68×; ~59× faster than the OCaml
interpreter (125 s → 2.12 s); peak RSS 770 → 200 MB.** The OCaml-retirement
performance bar is met with very wide margin. 30 commits on
`worktree-graceful-roaming-river`; main untouched.

**18 fixpoint-gated wins** (each byte-identical: emit + build-path fixpoints,
`diff_compiler_llvm` 172/172, build 9/9, typecheck check/golden/typecheck, eval &
core_ir paths — the *full* `diff_compiler` suite certifies the final state):
`-O2` in both build drivers · Boehm `free_space_divisor=1` (−36% alone) · then a
sweep of O(N²)→O(N·log N) / constant-table-index fixes via the in-tree balanced
BST (`SMap`) and a plain `EMap`: lifted-define buffer, DCE reachability+graph,
typecheck dep-graph membership + clause grouping + SCC clause lookup + dedupS +
member-sig presence + groupNames, distinctTypeNames memo, private-name collision
merge-sort, core_ir_lower group-by, isKnownFn / ctor-table / global-sig
(fnRetTy/fnArity) EMap indexes.

**Two reusable lessons** (details below): (1) a list used only for *membership* or
*order-preserving filter/group-by* is safe to back with `SMap`/`EMap` — output stays
byte-identical; (2) in `llvm_emit.mdk`'s own graph a **plain-ADT BST self-compiles**
(a `hash_map` does NOT), and you may index only **constant** Emit tables
(`fnNames`/`ctorTable`/global `sigs`) — the *threaded* sigs is mutated by the
two-pass Float propagation, so it is NOT memoizable (`fn_float_chain` catches it).

**Remaining levers are SUPERVISED-ONLY** (mapped in detail below): the dict-passing
constraint-promotion membership (~25 % of compute, route-fragile dispatch
elaboration) and the threaded-sig lookup cluster (~12 %, float-semantics-sensitive
tree refactor). Everything else (front-end passes, string flush, GC marking,
small-table call-volume) was profiled and is already optimal or non-actionable —
verify any future candidate with a **back-to-back min-of-N** timing and revert
anything that doesn't move the number (as `declSigOf` was).

---

## Machine / toolchain

> ⚠️ **THE MACHINE CHANGED (2026-07-12) — every number in this file predates the move.**
> All measurements below were taken on the Apple M5 Mac in the table. Primary dev has since
> moved to a **dedicated x86_64 Linux box** (Debian 13, 12-core EPYC 9645 / 32 GB, Debian
> clang 19). Different ISA, different clang, different libc, different GC build — so the
> historical numbers here are **not comparable** to anything you measure today, in either
> direction. Treat them as a record of *which optimizations paid off*, not as a baseline.
> **Re-baseline before claiming a regression or a win:** `sh test/bench.sh` on the current
> box, and compare against a run you took yourself.

| | |
|---|---|
| Chip | Apple M5 (10-core: 4 P + 6 E), 32 GB |
| OS | macOS 26.5 (25F71) |
| clang | Apple clang 21.0.0 (clang-2100.0.123.102) |
| Date | 2026-06-10 |

Method: `/usr/bin/time -l` (macOS; `/usr/bin/time -v` on Linux), min-of-3 unless
noted, cache pre-warmed, no parallel CPU work during timing runs.

Reproduce with **`sh test/bench.sh`** (`--quick` for micros only, `--interp` to
add the OCaml-interpreter self-compile, `-n N` for min-of-N). It builds each
fixture via `medaka build` so it always reflects the current build-driver flags.

Workloads:
- **fib 38** (`test/bench_fixtures/fib.mdk`) — exponential tree recursion,
  pure Int, **no heap allocation** → isolates raw codegen, zero GC.
- **self-compile** — the native emitter binary emitting its OWN module graph
  (`runtime.mdk core.mdk llvm_emit_modules_main.mdk compiler stdlib`),
  emits 10 119 834 bytes of text IR. The heaviest representative workload.

---

## Entry 1 — Baseline -O0 + flip to -O2 (2026-06-10)

**Change:** added `-O2` to the clang link step in both build drivers
(`lib/build_cmd.ml:233`, `compiler/driver/build_cmd.mdk:219`). Previously all 6 clang
invocations ran at implicit `-O0`.

**Gates (all green, both at -O2):**
- `test/selfcompile_fixpoint.sh` (emit driver) — C3a YES, C3b YES.
- `test/selfcompile_build_fixpoint.sh` (build driver) — C3a YES, C3b YES.
- `test/diff_compiler_build.sh` — 9/9 programs byte-identical (OCaml vs compiler
  build, GC correct under -O2; no `-fno-omit-frame-pointer` needed).
- `dune build --root .` clean.
- Emitter self-compile IR **byte-identical -O0 vs -O2** (`cmp -s` clean) and
  fib output identical → `-O2` is behavior-preserving, fixpoint-safe (text IR is
  pre-clang, as predicted in PERF-SCOPE §1c).

**Numbers (min-of-3 wall / max-RSS):**

| Workload | -O0 wall | -O0 RSS | -O2 wall | -O2 RSS | OCaml interp wall | interp RSS |
|---|---|---|---|---|---|---|
| fib 38 | 0.11 s | 2.31 MB | 0.10 s | 2.33 MB | n/a | n/a |
| self-compile | 12.04 s | ~770 MB | **9.78 s** | **162 MB** | 125.35 s | 1467 MB |

**Headline findings:**
- **Native vs OCaml interpreter (the retirement bar):** native -O0 is **10.4×**
  faster than the interpreter (12.04 s vs 125.35 s) and uses **1.9×** less memory;
  native -O2 widens it to **12.8×** faster and **9.1×** less memory. The
  performance bar for OCaml retirement is satisfied with comfortable margin.
- **-O2 self-compile:** ~18 % wall-clock improvement (12.04→9.78 s) and a
  **4.7× drop in peak RSS** (770→162 MB). The RSS collapse is the standout win —
  consistent with `mem2reg` promoting the 2 234 `alloca` slots out of the
  emitter's hot functions (PERF-SCOPE §3b#1), eliminating stack-spill pressure.
- **fib 38:** essentially flat (0.11→0.10 s). Expected — fib allocates nothing
  and the inner loop is already register-tight at -O0; there is no alloca/GC
  overhead for -O2 to remove. Confirms the self-compile win comes from
  alloca/spill elimination, not arithmetic.

**Cost / tradeoff:** clang `-O2` of the 10 MB emitter IR makes the *build* step
much slower (emitter native build ~127 s at -O2 vs a few s at -O0). This is a
one-time compile cost paid by `medaka build`; runtime + RSS improve. Acceptable
for the compiler binary; revisit if per-invocation build latency matters for
small user programs (could gate -O2 on input size).

**Next candidates (PERF-SCOPE §3b, not yet done at time of writing):** TRMC for `x :: recurse`
list builders (PLAN #56 — **DONE 2026-06-11**, see `TRMC-DESIGN.md`); reduce GC allocation density on hot paths (4 201
`mdk_alloc` sites) — structural, beyond what -O2 reaches. (verified done 2026-06-22)

---

## Entry 2 — Boehm GC free-space-divisor tuning (2026-06-10)

**Change:** `runtime/medaka_rt.c` `mdk_gc_init` now calls
`GC_set_free_space_divisor(1)` after `GC_INIT()` (was the default, 3), unless
`GC_FREE_SPACE_DIVISOR` is set in the environment. A lower divisor lets the heap
grow further between collections → fewer collection cycles. This is a **runtime**
change only — it is NOT in the emitter module graph, so the seed and the
text-IR fixpoint are unaffected by construction.

Motivation: after Entry 1, the emitter self-compile was GC-bound — RSS had
dropped to 162 MB (lots of headroom) but wall-clock was still 9.78 s, dominated
by collection of the ~4 200 cells/run + every cons/closure. The default divisor
optimizes for low RSS at the cost of collection frequency; Medaka's short-lived
allocation-heavy workloads prefer the opposite trade.

**Gates (all green):** `dune build --root .` clean; `selfcompile_fixpoint.sh`
C3a/C3b YES; `diff_compiler_build.sh` 9/9 byte-identical; self-compile emitted IR
byte-identical to Entry-1 output; listsum output unchanged.

**Numbers (min-of-3 self-compile, min-of-5 listsum; all -O2):**

| Workload | -O2 default GC | -O2 divisor=1 | Δ wall | RSS default→tuned |
|---|---|---|---|---|
| self-compile | 9.78 s | **6.25 s** | **−36 %** | 162 → 229 MB |
| listsum (20M cons) | 0.11 s | 0.11 s | flat | 3.1 → 3.7 MB |

**Cumulative vs the original -O0 / default-GC baseline:**

| Workload | original (-O0, div 3) | now (-O2, div 1) | speedup | RSS |
|---|---|---|---|---|
| self-compile | 12.04 s / 770 MB | **6.25 s / 229 MB** | **1.93×** | 3.4× less |
| vs OCaml interpreter | 125.35 s | 6.25 s | **20.1×** | 6.4× less |

**Findings:**
- GC collection frequency, not codegen, was the dominant self-compile cost after
  -O2. Trading ~67 MB of peak RSS for divisor=1 buys a 36 % wall-clock cut.
- The native compiler is now **~20× faster than the OCaml interpreter** at the
  representative self-compile workload — the perf bar for OCaml retirement is met
  with wide margin.
- listsum (pure cons churn, tiny live set) is unaffected — its GC cost was
  already negligible; the win is specific to workloads with a large transient
  working set like the emitter.
- divisor=1 is bounded: heap grows to ~2× the live set, so RSS stays well under
  the -O0 baseline. Env var `GC_FREE_SPACE_DIVISOR` overrides for memory-tight
  deployments.

**Next candidates:** TRMC (PLAN #56) for list-builder stack pressure (**DONE 2026-06-11**, see `TRMC-DESIGN.md`); profile the
remaining 6.25 s self-compile to see whether it is now emit-logic-bound or still
alloc-bound (try divisor=2 as a memory/speed midpoint; measure GC_get_heap_size). (TRMC note verified done 2026-06-22)

**Divisor sweep (self-compile, min-of-3, -O2, via `GC_FREE_SPACE_DIVISOR`):**

| divisor | wall | RSS | note |
|---|---|---|---|
| 1 | 6.26 s | 218 MB | chosen — speed floor |
| 2 | 8.36 s | 175 MB | midpoint |
| 3 | 10.35 s | 153 MB | Boehm default |
| 4 | 11.23 s | 154 MB | |

Monotonic: lower divisor → fewer collections → faster, more RSS. The curve shows
GC still costs ~40 % of self-compile wall-clock at the default — collection, not
codegen, was the bottleneck. divisor=1 is the practical floor (218 MB stays 3.5×
under the -O0 baseline's 770 MB), so it is the chosen default.

---

## Entry 3 — allocation profile + initial-heap knob (investigation, 2026-06-10)

**Profile (Boehm `GC_PRINT_STATS=1`, self-compile, divisor=1):** **265 full
collections**, each world-stop marking ~27 ms over a live set of only **~45 MB**;
~100 MB churned and freed *per* collection → on the order of **~26 GB of
transient garbage** allocated to emit 10 MB of IR (~2600× write amplification).
The live set is tiny and stable; the cost is re-marking it hundreds of times.
This is the structural GC-density issue (PERF-SCOPE §3b#2): the emitter builds
enormous transient string garbage (`++`, `intToString`, `freshReg`, …).

**Initial-heap sweep (env `GC_INITIAL_HEAP_SIZE`, divisor=1, min-of-2):**

| initial heap | wall | RSS |
|---|---|---|
| default growth | 6.16 s | 216 MB |
| 256 MB | 4.91 s | 341 MB |
| 512 MB | 4.39 s | 569 MB |
| 1 GB | 3.99 s | 1152 MB |
| 2 GB | 3.72 s | 2255 MB |

A bigger starting heap collects less often → faster, but RSS scales ~1:1 with the
heap. **Not baked as a default:** a fixed large initial heap would regress every
tiny program (fib's RSS would jump from 2 MB to 256 MB+ resident). Instead it is a
**tuning knob** — for heavy compiles, `GC_INITIAL_HEAP_SIZE=512000000 medaka build …`
trades RSS for ~30 % more emit speed. The universal default stays divisor=1 / grow
on demand.

**Conclusion / next:** the remaining self-compile cost is dominated by transient
string allocation in the emitter, not codegen. The principled fixes are
emitter-side (reduce string churn: build output with fewer intermediate `++`
concatenations; reuse buffers) and are the highest-value remaining perf work,
but they touch the emitter module graph and must preserve the byte-identical
fixpoint — to be done as carefully-gated emitter changes. The clang `-O2` +
GC-divisor wins are banked and universal; the heap-size knob is documented for
heavy batch use.

---

## Entry 4 — emitter lifted-define buffer: O(N²) → O(N) (2026-06-10)

**Change:** `compiler/backend/llvm_emit.mdk` accumulated all lifted-lambda / global /
impl `define`s into the `lamsRef` side buffer with `acc ++ reverseL chunk` at 10
append sites — each append copies the *entire growing* buffer, so building the
side buffer was **O(N²)** in the number of accumulated lines. Switched the buffer
to reverse (newest-first) order: each site now **prepends** its chunk
(`chunk ++ acc`, copying only the small chunk → amortized O(N) total), and the
single consumer `reverseL`s once at module end. Uses
`reverseL (a ++ b) = reverseL b ++ reverseL a`, so the emitted order is provably
unchanged.

**Gates (all green):**
- `selfcompile_fixpoint.sh` — C3a YES, C3b YES (emitter reproduces itself
  byte-for-byte under the new buffer logic).
- `diff_compiler_llvm` 172/172, `diff_compiler_llvm_typed` 37/37,
  `diff_compiler_llvm_modules` 8/8 — **217 fixtures byte-identical to the
  unchanged OCaml emitter oracle**, proving the reorder is output-preserving.
- `diff_compiler_build.sh` 9/9 byte-identical.
- ⚠️ Seed (`compiler/seed/emitter.ll`) is now stale (emitter graph changed). Per
  policy NOT re-minted here — fixpoint verified instead; human re-mints at a
  checkpoint.

**Numbers (self-compile, min-of-3, -O2 + divisor=1):**

| | wall | RSS |
|---|---|---|
| before (Entry 2) | 6.16 s | 216 MB |
| after lams O(N) | **5.49 s** | 198 MB |

~11 % wall, ~8 % RSS. Modest because the lams buffer is only one of many
allocation sources in the full self-compile pipeline, but it is a genuine
algorithmic fix (O(N²)→O(N)) on the emitter's own output path and removes a
quadratic that would worsen as the compiler grows.

**Cumulative vs original -O0 / default-GC baseline:**

| Workload | original | now | speedup |
|---|---|---|---|
| self-compile | 12.04 s | **5.49 s** | **2.19×** |
| vs OCaml interpreter | 125.35 s | 5.49 s | **22.8×** |

---

## Entry 5 — DCE reachability: O(N²) list appends → O(1) prepends (2026-06-10)

**Profile first.** `sample` on the emitter during self-compile (2 GB heap to
isolate compute from GC) ranked the hot symbols: O(N²) dedup/closure routines
dominate — `dedupSGo`/`clausesFor` (typechecker), and the DCE pass
(`addRefs`/`filterReachable`/`dedupAgainst`/`closure`).

**Change (`compiler/ir/dce.mdk`):** the DCE reachability result is consumed *only* by
`filterReachable`'s membership test (`contains n reach`), and `filterReachable`
emits decls in their original order — so the reachable list's **order and
duplicates are irrelevant**, only its set membership matters. That makes every
`acc ++ [x]` / `visited ++ fresh` / `work ++ fresh` / `v ++ rs` append (each
O(len) inside a loop → O(N²)) safe to flip to an O(1) prepend (`x :: acc`,
`fresh ++ visited`, `rs ++ v`). The closure fixpoint set is unchanged.

**Gates:** `selfcompile_fixpoint` C3a/C3b YES; `diff_compiler_build` 9/9
byte-identical; `diff_compiler_llvm` 172/172; `diff_compiler_llvm_modules` 8/8.
Set membership is provably invariant under the reorder. (Seed stale — dce.mdk is
in the emit graph; fixpoint verified, not re-minted.)

**Numbers (self-compile, min-of-3, -O2 + divisor=1):** 5.49 s → **5.33 s**
(~3 %), RSS flat at 199 MB. Modest — the append-quadratic was only part of the
DCE cost; the remaining `contains` membership scans are still linear-per-element
(a future hash-set conversion, safe for the same set-invariance reason, would
remove them). Banked because it is correct, verified, and kills a quadratic that
grows with the compiler.

**Remaining hotspots (profiled, not yet addressed):** typechecker `dedupSGo` /
`clausesFor` / `groupNames` are O(N²) over the whole-program clause list and rank
above DCE, but they sit on the typecheck output path (not order-invariant) and a
safe rewrite needs O(1) membership (hash set) with full differential
re-verification — deferred as higher-risk than tonight's banked wins warrant
unattended.

---

## Entry 6 — negative results (don't re-investigate) (2026-06-10)

Tested and **rejected** — recorded so future sessions skip them:

- **`-flto`** (clang LTO, on top of -O2): listsum flat (0.11→0.10 s, noise),
  self-compile **no gain** (5.50 s vs 5.33 s, RSS slightly worse), build time
  unchanged (~128 s). `mdk_alloc` is a thin `GC_malloc` wrapper and `GC_malloc`
  lives in the `-lgc` dylib (not LTO-visible), so the inlinable surface is tiny.
  Reverted.
- **`GC_MARKERS` parallel marking** (env sweep 1/2/4/8): within noise of the
  divisor=1 baseline (markers=4 ~5.27 s vs markers=1 ~5.67 s, ranges overlap).
  The brew `bdw-gc` likely lacks parallel-mark, or marking isn't the
  parallelizable bottleneck. Not baked — would add GC threads + nondeterminism to
  a conservative collector for no reliable gain.
- **`GC_INITIAL_HEAP_SIZE` large default** (Entry 3): real speedup but RSS scales
  1:1 → regresses tiny programs. Kept as an env knob, not a default.
- **`GC_set_all_interior_pointers(0)`**: **SHIPPED** (sprint `alloc-size-and-kind`,
  2026-11-10) after the audit this entry asked for: no heap, static or
  uncollectable-block location holds an interior pointer, and the flip is sound only
  with the allocator conditions M1 and M2
  (`archive/perf/2026-11-10-pad-audit.0wV9n0/REPORT.md`). Measurements:
  `archive/perf/2026-11-10-pad-mech.UqzIFL/`. Gate: `test/diff_compiler_gc_stress.sh`.
- **hash-set for typecheck/DCE membership**: the principled O(N) fix for the
  remaining O(N²) `contains` scans, but `stdlib/hash_set.mdk` is not yet in the
  emit graph and its `Hashable`/`Eq` constrained dispatch + mutable `Array`
  resize risk the parked route-fragile dispatch gaps (#54/#55/#50/#21). Deferred
  to a supervised session. — **SUPERSEDED: hash_set added to emit graph in Entry 7
  (2026-06-11); dispatch gaps #54/#55/#50/#21 all CLOSED as of 2026-06-14.** (verified done 2026-06-22)

## Final state (this session)

| Workload | original (-O0, div 3) | final | speedup |
|---|---|---|---|
| emitter self-compile | 12.04 s / 770 MB | **2.12 s / 200 MB** | **5.68× / 3.9× less RSS** |
| vs OCaml interpreter | 125.35 s / 1467 MB | 2.12 s / 200 MB | **59.1× / 7.3× less RSS** |
| fib 38 (no alloc) | 0.11 s | 0.10 s | flat (already optimal) |

Banked, all universal defaults, every change gated byte-identical (fixpoint +
differential fixtures + build gate): clang `-O2`, GC `free_space_divisor=1`,
lifted-define buffer O(N²)→O(N), DCE reachability+graph O(N²)→O(N) via HashMap,
typecheck dep-graph + SCC clause grouping + dedup O(N²)→O(N·log N) via SMap. The
native compiler is **~59× faster than the OCaml interpreter** (min-of-10, quiet machine) at the representative
self-compile workload — the OCaml-retirement performance bar is met with wide
margin.

---

## Entry 9 — typecheck dep-graph membership O(N²) → O(N·log N) (2026-06-11)

**Profile** ranked `keepGroupNames` / `clausesFor` (the let-group dependency-graph
builder, `depGraphMap`) among the top compute hotspots. `buildAdj` calls
`depsOf name allNames defs` for every top-level name, and `keepGroupNames allNames
refs = filterList (r => containsName r allNames) refs` did a linear `containsName`
scan of *all* top-level names per ref → O(names²·refs) over the whole compiler.

**Change (`compiler/types/typecheck.mdk`):** build an `SMap Unit` name-membership set
**once** (`namesToSet`, the in-tree balanced BST already used for the adjacency
map) and thread it through `buildAdj`/`depsOf`; `keepGroupNames` now tests
`smHasKey` (O(log n)) instead of `containsName` (O(names)). `filterList` is
unchanged, so the dependency lists — and therefore the Tarjan SCC order, the
type-inference order, and all emitted output — are **byte-identical**; only the
membership test is faster.

**Gates (byte-identical output, comprehensively):** `diff_compiler_check` 40/40;
`diff_compiler_typecheck` 12/12; `diff_compiler_typecheck_golden` 25/25;
`selfcompile_fixpoint` C3a/C3b YES (self-compile runs compiler typecheck over the
*whole compiler* — the strongest invariance test); `diff_compiler_build` 9/9;
`diff_compiler_llvm` 172/172. Seed stale (typecheck.mdk in emit graph); not
re-minted.

**Numbers (self-compile, min-of-4, -O2 + divisor=1):** 4.69 s → **4.13 s** (~12%).
The single largest algorithmic win after the GC/-O2 infra changes — the dep-graph
membership was genuinely O(N²) over ~2 800 top-level names.

**Cumulative this session:** 12.04 s → 4.13 s (**2.92×**); vs OCaml interpreter
125.35 s → 4.13 s (**30.3×**).

**Note on safety:** this touches the typechecker (the most delicate module), but
the change is membership-only and order-preserving by construction, and was held
to the full differential-vs-oracle gate set above. `clausesFor`'s per-name rescan
(the smaller O(names·defs) cost) remains; grouping defs by name once would remove
it but requires order-preserving group-by (foldr or prepend+reverse) — a safe
follow-up.

---

## Entry 10 — typecheck `clausesFor` group-by (2026-06-11)

**Change (`compiler/types/typecheck.mdk`):** the follow-up flagged in Entry 9.
`depsOf` re-scanned all defs (`clausesFor name defs`, O(defs)) for every name →
O(names·defs). Now `depGraphMap` groups defs by name **once** into an
`SMap (List clauses)` (`groupClauses`, built by O(1) prepend; `clausesOf`
reverses on read to restore defs order), and `depsOf` does an O(log n) lookup.
The per-name clause list is identical to the old `clausesFor` (same clauses, same
order), so dep lists / SCC order / output stay byte-identical.

**Gates:** `diff_compiler_check` 40/40; `diff_compiler_typecheck_golden` 25/25;
`selfcompile_fixpoint` C3a/C3b YES; `diff_compiler_build` 9/9; `diff_compiler_llvm`
172/172. Seed stale; not re-minted.

**Numbers (self-compile, min-of-4, -O2 + divisor=1):** 4.13 s → **4.00 s** (~3%).
With Entry 9 the typecheck dep-graph build is now fully O(N·log N). **Crossed 3×:**
cumulative this session 12.04 s → 4.00 s (**3.01×**); vs OCaml interpreter 31.3×.


---

## Entry 8 — DCE graph also via HashMap; full O(N) DCE (2026-06-11)

**Change (`compiler/ir/dce.mdk`):** completed the DCE rewrite — the call graph
(`funGraph`/`addRefs` assoc list, O(N²) to build; `refsOf` O(N) scan) is now a
`HashMap String (List String)` with O(1) insert/merge/lookup, and the visited set
is a `HashMap String Unit` (replacing Entry 7's `HashSet` — `hash_map` carries
both, avoiding the `new`/`insert` name clash from importing two containers, since
Medaka aliased imports `import m as M` are **not** supported by the self-hosted
emitter). The whole DCE pass is now ~O(reachable + edges); reachable set
unchanged → output byte-identical.

**Gates:** `medaka check` clean (93 bindings); `selfcompile_fixpoint` C3a/C3b YES;
`diff_compiler_build` 9/9; `diff_compiler_llvm` 172/172. Seed stale; not re-minted.

**Numbers (self-compile, min-of-4, -O2 + divisor=1):** 4.98 s → **4.69 s** (~6%),
RSS ~207 MB. DCE is no longer a profile hotspot.

**Cumulative this session:** 12.04 s → 4.69 s (**2.57×**); vs OCaml interpreter
125.35 s → 4.69 s (**26.7×**).


---

## Entry 7 — DCE membership via HashSet: O(N²) → O(N) (2026-06-11)

**Change (`compiler/ir/dce.mdk`):** the reachability closure and `filterReachable`
used linear-scan `contains` for set membership (O(N²) over the reachable set).
Replaced the visited set with a `stdlib/hash_set.mdk` `HashSet String`: the
closure is now a BFS that `insert`s each unseen name and skips seen ones (O(1)
average `member`), and `filterReachable` tests `member` per decl. The reachable
**set** is identical (membership-only consumption — order/dups never surface;
`HashSet` is never iterated), so output is byte-identical.

**De-risking:** `hash_set` was not previously in the emit graph. Verified first
that a `hash_set` user program self-compiles AND runs correctly via the native
backend (insert/member, `Hashable`/`Eq String` dispatch — NOT blocked by the
parked dispatch gaps). Only then imported it into `dce.mdk`.

**Gates:** `medaka check` clean (93 bindings); `selfcompile_fixpoint` C3a/C3b YES
(emitter self-compiles **with hash_set now in its own graph** and reproduces
byte-for-byte); `diff_compiler_build` 9/9; `diff_compiler_llvm` 172/172;
`diff_compiler_llvm_modules` 8/8. Seed stale (emit graph changed); fixpoint
verified, not re-minted.

**Numbers (self-compile, min-of-3, -O2 + divisor=1):** 5.33 s → **4.98 s**
(~7 %), RSS flat ~199 MB. The remaining DCE cost is the `funGraph`/`addRefs`
graph build and `refsOf` linear scan (both still O(N)·assoc); hashing the graph
map would remove them next.

**Significance beyond the number:** this is the first use of `hash_set` in the
emitter's own module graph, proven self-compiling and fixpoint-stable. It
unblocks the higher-value typechecker O(N²) work (`dedupSGo`/`clausesFor`/
`groupNames`), which was deferred precisely because O(1) string membership had no
emit-proven structure — now it has one. That conversion is still
output-order-sensitive (typecheck SCC/tyvar order) and should be done supervised,
but the structural blocker is cleared.








---

## Entry 11 — typecheck SCC clause lookup: whole-defs scan → grouped lookup (2026-06-11)

**Change (`compiler/types/typecheck.mdk`):** `processSCCs` passed the **whole** top-level
defs list (~2 800) to every `processSCC`, and `inferMembers`/`sccSchemes` then did
`clausesFor m defs` (a full O(defs) scan) for every SCC member → O(members·defs) =
O(N²) over the whole compiler. This `clausesFor` was the #1 profile hotspot.
Now `processTopGroups` builds the `groupClauses` SMap **once** and threads it
(replacing the raw `defs` arg) through `depGraphMap` + `processSCCs` →
`processSCC` → `inferMembers`/`sccSchemes`, which look up `clausesOf m grouped`
(O(log n)). Per-member clause lists are identical → output byte-identical.

**Gates:** `diff_compiler_check` 40/40; `diff_compiler_typecheck` 12/12;
`typecheck_golden` 25/25; `selfcompile_fixpoint` C3a/C3b YES; `diff_compiler_build`
9/9; `diff_compiler_llvm` 172/172. Seed stale; not re-minted.

**Numbers (self-compile, min-of-5, -O2 + divisor=1):** 4.00 s → **3.51 s** (~12%).
Eliminated the largest remaining hotspot. Cumulative this session: 12.04 s →
3.51 s (**3.43×**); vs OCaml interpreter 35.7×.

---

## Entry 12 — typecheck `dedupS` via SMap (2026-06-11)

**Change (`compiler/types/typecheck.mdk`):** `dedupS` (used to dedup free-variable ref
lists in the dep-graph build and type-variable lists in instantiation) kept its
`seen` set as a list with an O(n) `containsName` scan → O(n²) per call. Switched
`seen` to an `SMap Unit` (O(log n) membership). First-occurrence order is
preserved exactly, so output is byte-identical. One-function change.

**Gates:** `diff_compiler_check` 40/40; `diff_compiler_typecheck` 12/12;
`typecheck_golden` 25/25; `selfcompile_fixpoint` C3a/C3b YES; `diff_compiler_build`
9/9; `diff_compiler_llvm` 172/172. Seed stale; not re-minted.

**Numbers (self-compile, min-of-5, -O2 + divisor=1):** 3.51 s → **3.24 s** (~8%).
`dedupSGo` was the #2 profile hotspot. Cumulative this session: 12.04 s → 3.24 s
(**3.72×**); vs OCaml interpreter 38.7×.

---

## Entry 13 — typecheck member sig presence via module-level SMap (2026-06-11)

**Change (`compiler/types/typecheck.mdk`):** `memberPeelSource`/`memberSigIsFun` (called
per SCC member in `inferMembers`/`sccSchemes`) did `lookupAssocS m sigs` — an
O(sigs) linear scan of the whole top-level signature list per member →
O(members·sigs) over the compiler. Build a sig-name presence set (`SMap Unit`)
ONCE per module in `processTopGroups` into a module-level `sigNameSetRef` (the
`currentFn`/`curEffect` idiom, set before the sequential `processSCCs`), and both
helpers now test `smLookup` (O(log n)). Both only ever needed sig *presence*, so
behaviour is identical.

**Gates:** `diff_compiler_check` 40/40; `diff_compiler_typecheck` 12/12;
`typecheck_golden` 25/25; `selfcompile_fixpoint` C3a/C3b YES; `diff_compiler_build`
9/9; `diff_compiler_llvm` 172/172. Seed stale; not re-minted.

**Numbers (self-compile, min-of-5, -O2 + divisor=1):** 3.24 s → **2.98 s** (~8%).
**Crossed 4×:** cumulative this session 12.04 s → 2.98 s (**4.04×**); vs OCaml
interpreter 42.1×.

---

## Attempted & reverted — `isKnownFn` via HashMap (2026-06-11)

> **UPDATE (2026-07-16, retested): this gap is CLOSED — the ban below is history, not a
> rule.** The exact failing shape (a module-level `Ref (Option (HashMap String Unit))`
> index + aliased `hash_map` imports, routed live through `isKnownFn`) was re-applied to
> `llvm_emit.mdk` on post-#364 main and `selfcompile_fixpoint` passed **C3a AND C3b
> byte-for-byte**; a standalone `medaka build` probe of the same shape also runs
> correctly (run == build). The intervening month of emitter fixes closed the gap
> without a dedicated fix. Hash containers are therefore admissible in the emitter
> again — subject to the standing disciplines: fixpoint FIRST for any new container
> shape (this failure was invisible to every output gate), and the new-type import
> weight (`.claude/workstreams/EMITTER.md` trap 2). The "blocked pending the emitter
> self-compile gap" caveats attached to isKnownFn-class items below are obsolete.

`isKnownFn e name = containsStr name (fnNames e)` (O(fns) scan per CApp/CVar node,
~105 profile samples) was the next O(N²) target. Tried indexing `fns` into a
module-level `Ref (Option (HashMap String Unit))` populated at each `Emit`
construction. **Output gates passed** (build 9/9, llvm 172/172, llvm_modules 8/8,
llvm_typed 37/37 — byte-identical) BUT the **self-compile fixpoint FAILED**: the
emitter could not emit *its own* new code (the emitted `INTERP.ll` was truncated,
missing `@main`) — a contained native-emitter gap when `llvm_emit.mdk` itself
carries a module-level `Ref (Option (HashMap …))` + `Option` match through the
self-compile path (test programs don't exercise that exact shape, so the output
gates stayed green). Reverted to keep the fixpoint byte-identical.

**Future:** isKnownFn (and the smaller `core_ir_lower` group-by, `nubStr`
memoization) are real remaining O(N²)/recompute hotspots, but accelerating
`llvm_emit.mdk` with a hash container needs the native emitter to first
self-compile that container-in-emitter shape (or a hash-free approach). Best done
supervised, with the fixpoint as the gate. Everything banked above is fixpoint-safe.

---

## Remaining hotspots after this session (profile map for supervised follow-up)

> **NOTE (verified 2026-06-22):** This table represents the state at ~Entry 6 (session 1 mid-point).
> All 4 actionable items were addressed later in the same session:
> `distinctTypeNames`/`nubStr` memoized in Entry 14; `isKnownFn` EMap-indexed in Entry 17;
> `core_ir_lower.clausesFor` merge-sort grouped in Entry 16. The unidentified `mdk_lam86996`
> was tracked by session 2 (it was `scopeArities`, Win 1). The table is kept as historical context.

`sample` of the final emitter during self-compile (2 GB heap to isolate compute),
ranked. The big O(N²) front-end costs are GONE; the profile is now flat:

| symbol | ~samples | what / safe fix |
|---|---|---|
| `mdk_lam86996` (a lambda) | ~250 | unidentified hot closure (emission-order id varies per build); needs source-mapping to target |
| `isKnownFn` | ~105 | `containsStr name (fnNames e)` O(fns)/node. **Attempted HashMap → self-compile fixpoint gap** (see above). Needs the native emitter to self-compile a hash container *inside llvm_emit*, or a hash-free index. |
| `emitProgram` | ~87 | the emit driver loop itself (fundamental) |
| `nubStr` (llvm_emit) | ~59 | `distinctTypeNames` recomputed per `ctorTypeId` call + O(n²) nub. Memoize `distinctTypeNames` (constant during emission) — needs an Emit cache field (10-field positional record, invasive) or a guarded module-ref. |
| `countOccPM` | ~55 | pattern-match occurrence counting |
| `core_ir_lower.clausesFor` | ~50 | the SAME group-by O(N²) fixed in typecheck (`lowerGroups`, line ~556). `lowerGroups` is PURE and called from the eval path too, so a HashMap needs `<Mut>` propagation; cleanest is importing typecheck's `SMap` (export it) or inlining a pure BST — a module-boundary change, do supervised + fixpoint-gated. |

All are real but each needs either an emitter-gap fix, an invasive record/boundary
change, or source-mapping — none is a safe unattended edit. The clang/-GC/algorithmic
typecheck+DCE wins banked this session (12.04 s → ~2.9 s, ~42× vs the interpreter)
already meet the OCaml-retirement performance bar with wide margin.

---

## Entry 14 — memoize `distinctTypeNames` (emitter) (2026-06-11)

**Change (`compiler/backend/llvm_emit.mdk`):** `ctorTypeId` (per ADT-constructor emission)
called `distinctTypeNames e`, which recomputed `nubStr (typeNamesOf …)` — an O(n²)
dedup — *every* call, though the ctor→type table is constant during a program's
emission. Memoize the result (a plain `List String`) in a module-level
`Ref (Option (List String))`, reset to `None` at each `emitProgram`/
`emitProgramGaps` so batched emits recompute per program. `nubStr` now runs once
per program instead of per constructor.

**Gates (fixpoint FIRST, per the isKnownFn lesson):** `selfcompile_fixpoint`
C3a/C3b YES; `diff_compiler_build` 9/9; `diff_compiler_llvm` 172/172;
`llvm_modules` 8/8; `llvm_typed` 37/37. Byte-identical. Seed stale; not re-minted.

**Numbers (self-compile, min-of-5, -O2 + divisor=1):** 2.84 s → **2.45 s** (~14%).
Cumulative this session: 12.04 s → 2.45 s (**4.91×**); vs OCaml interpreter **51.2×**.

**Note:** confirms a module-level `Ref (Option (List …))` memo in `llvm_emit`
self-compiles cleanly — the reverted `isKnownFn` attempt failed specifically on the
`HashMap`-in-`llvm_emit` shape, not the `Ref (Option …)` memo pattern. So the other
recompute hotspots can use a plain-List memo safely; only hash *containers* inside
`llvm_emit` are blocked pending the emitter self-compile gap.

---

## Entry 15 — private-name collision detection O(n²) → O(n log n) (2026-06-11)

**Change (`compiler/types/private_mangle.mdk`):** `collidingNames` found cross-unit name
collisions with `collidingGo`, calling `countOccPM n allNames` (a full O(n) scan)
per name → O(n²) over all top-level names (~2 800). Replaced with a local merge
sort (`msortPM`/`mergePM`/`splitAltPM`, using the `stringCompare` extern — no new
imports, no typeclass dispatch) + an adjacent-duplicate scan (`adjDupsPM`); a name
occurring ≥2× forms a sorted run. The result is a membership SET (`buildRenameMap`
only tests membership), so the changed order is irrelevant → renames, and emitted
output, byte-identical.

**Gates:** `selfcompile_fixpoint` C3a/C3b YES; `diff_compiler_build` 9/9;
`diff_compiler_llvm` 172/172; `llvm_modules` 8/8. Seed stale; not re-minted.

**Numbers (self-compile, min-of-5, -O2 + divisor=1):** 2.45 s → **2.38 s** (~3%).
**Crossed 5×:** cumulative this session 12.04 s → 2.38 s (**5.06×**); vs OCaml
interpreter **52.7×**.

**Profile note:** after Entry 14 the single dominant remaining hotspot (~25%) is a
filter closure `\e → containsName (fst e) promoted` inside the **dict-passing
constraint-promotion** machinery (`promotedConstraints`/`discoverPromotedJoint`) —
i.e. the route-fragile dispatch territory that is **out of scope** for unattended
work. The same SMap-membership fix would apply but must be done supervised. The
rest of the profile is now flat (closure/rewriteArgScoped/core_ir_lower group-by,
each ≲6%).

---

## Definitive remaining-work finding (end of unattended session, 2026-06-11)

After 15 fixpoint-gated wins (self-compile 12.04 s → ~2.4 s, ~5×; ~52× vs the OCaml
interpreter), the front-end O(N²) costs are eliminated and the profile is flat
EXCEPT for one cluster: **the dict-passing / constraint-promotion elaboration**
(`discoverPromotedJoint`/`discoverNextJoint` fixpoint loop → `prePassDictArg` →
`rewriteArgScoped` + `promotedConstraints`). These do O(N²) list-membership scans
(`containsName n rp/an/dn/promoted` per `EVar`, inside a fixpoint loop) and now
dominate (~40 % of compute: `lam86999` = the `containsName (fst e) promoted`
filter ≈25 %, `rewriteArgScoped` ≈6 %, plus the loop's repeated `checkProgramSeeded`).

**This is the obvious next high-value win** — the SAME SMap-membership conversion
applied to the typechecker above would remove it — **but it is the route-fragile
dispatch machinery** (`EMethodAt`/`EDictAt`/`RDict` routing, the gaps #54/#55/#50/#21
and the dict-passing cluster). It is explicitly **out of scope for unattended
work** and must be done supervised, gated by `selfcompile_fixpoint` +
`diff_compiler_llvm`/`llvm_modules` + the dispatch differential gates. The
membership change itself is output-preserving in principle (filters/lookups stay
identical), so it should be a clean supervised port.

> **UPDATE (session 2, 2026-06-14):** This ~40% `promotedConstraints` claim was
> **MISATTRIBUTED** — see "Dead-ends this session" above. The `containsName (fst e) promoted`
> filter's actual wall-clock cost was in the noise floor (the `promotedC`/`ArgRw` lists are
> small); the real hotspot under that lam-id was `scopeArities` (Win 1, ~23%) + `maybeInferConstraint`
> (Win 3, ~7.5%), both now fixed. The dispatch machinery SMap conversion was attempted as a
> dead-end and showed no measurable change. Dispatch gaps #54/#55/#50/#21 are also ALL CLOSED
> as of 2026-06-14. (verified 2026-06-22)

Lower-priority safe leftovers (each ≲3–6 %, need in-module map/structure):
`core_ir_lower.lowerGroups` group-by (needs an order-preserving map — a pure
index-carrying merge-sort group, or export typecheck's `SMap`); `isKnownFn`
(blocked on the hash-container-in-`llvm_emit` self-compile gap — a plain-List
sorted index won't give O(1) on a linked list).

---

## Entry 16 — core_ir_lower group-by O(n²) → O(n log n) (2026-06-11)

**Change (`compiler/ir/core_ir_lower.mdk`):** `lowerGroups` did
`map (n => CBind n (clausesFor n clauses)) (groupNames clauses [])` — O(names·clauses)
(a full clause rescan per name) + O(n²) `groupNames`. Replaced with an
index-carrying merge-sort group (`lgGroup`): tag clauses with their position,
merge-sort by name (ascending-index tiebreak = stable clause order), collapse
runs into `((name, firstIdx), clauses)`, merge-sort groups by firstIdx (= first
occurrence order). Provably identical output (no contiguity assumption, no map, no
typeclass dispatch — `stringCompare` extern + Int `<=`).

**Gates:** `selfcompile_fixpoint` C3a/C3b YES; `diff_compiler_build` 9/9;
`diff_compiler_llvm` 172/172; `llvm_modules` 8/8; `core_ir_run` 25/25;
`eval_run` 25/25; `eval_typed_modules` 1/1 (core_ir_lower feeds the eval path too).
Seed stale; not re-minted.

**Numbers (self-compile, min-of-5, -O2 + divisor=1):** 2.38 s → **2.34 s** (~2%).
Cumulative this session: 12.04 s → 2.34 s (**5.15×**); vs OCaml interpreter 53.6×.
Confirms the provably-correct index-carrying merge-sort group-by works without a
map — reusable where a module lacks `SMap`/`HashMap`.

---

## Attempted & reverted — sig-table index (callRetTy/fnRetTy/fnArity/nthParamTy)

The emitter's per-call-site sig lookups (`callRetTy`/`fnRetTy`/`fnArity`/
`nthParamTy`, all `lookupAssoc name (sigTable e)`) are ~14 % of compute. Tried
indexing the Emit's `sigs` into a memoized plain-BST (`EMap`, installed at
emitProgram — a plain ADT, so it DID self-compile, fixpoint C3a/C3b green, unlike
the hash_map isKnownFn attempt). But `diff_compiler_llvm` caught **1/172 failing**
(`fn_float_chain.mdk`): the **`sigs` table is MUTATED** during the two-pass
Float-parameter-propagation fixpoint (`f x = x + 1.0` re-infers `f`'s param/return
as Float on the second pass), so a memo built once at emitProgram serves stale
(Int) types. **`sigs` is NOT constant** — unlike `fnNames`/`distinctTypeNames`,
which are, and which memoize fine. Reverted.

**To do this supervised:** thread an `SMap`/`EMap` as the live sig representation
(rebuilt or updated when the two-pass fixpoint writes `sigs`), or convert the
threaded `sigs : List (String, FnSig)` in `typeOf` and the param-inference passes
to a tree throughout. Both are wider changes that must preserve the float-chain
two-pass semantics; gate with `diff_compiler_llvm` (the float fixtures catch it).

## Session close (genuine safe-perf ceiling)

Self-compile **12.04 s → ~2.34 s (~5.15×)**, **~54× vs the OCaml interpreter**, 16
fixpoint-gated wins. The remaining compute is either (a) the route-fragile
dict-passing machinery (~40 %, the dominant `lam` filter — supervised only) or
(b) the mutable-sigs lookup cluster (~14 % — needs the threaded-tree refactor
above, supervised). Both are mapped; neither is a safe unattended edit. The
OCaml-retirement performance bar is met with very wide margin.

---

## Entry 17 — isKnownFn via EMap index (constant fnNames) (2026-06-11)

**Change (`compiler/backend/llvm_emit.mdk`):** `isKnownFn e name = containsStr name (fnNames e)`
was an O(fns) scan per CApp/CVar node → O(nodes·fns). Index `fnNames` into a plain
BST (`EMap`) installed at emitProgram; `isKnownFn` now does an O(log n) `emLookup`.

**Why this is safe where the sig-table index was NOT:** `fnNames` is set once at
`Emit` construction and **never mutated**, so a once-built index never goes stale.
(The reverted sig-table index broke `fn_float_chain` because `sigs` IS rewritten
by the two-pass Float propagation.) And `EMap` is a plain ADT (not a hash
container), so — unlike the reverted hash_map `isKnownFn` — it self-compiles in
llvm_emit's own graph.

**Gates:** `selfcompile_fixpoint` C3a/C3b YES; `diff_compiler_build` 9/9;
`diff_compiler_llvm` **172/172** (incl. `fn_float_chain`); `llvm_modules` 8/8;
`llvm_typed` 37/37. Seed stale; not re-minted.

**Numbers (self-compile, min-of-5, -O2 + divisor=1):** 2.34 s → **2.27 s** (~3%).
Cumulative this session: 12.04 s → 2.27 s (**5.30×**); vs OCaml interpreter 55.2×.
The `EMap` is now in place for any other CONSTANT Emit table (ctor/record tables)
that profiles hot.

---

## Entry 18 — typecheck groupNames O(n²) → O(n log n) (2026-06-11)

**Change (`compiler/types/typecheck.mdk`):** `groupNames` (the unique-top-level-name
dedup feeding `processTopGroups`) kept its `seen` set as a list with O(n)
`containsName` → O(n²). Switched `seen` to `SMap Unit` (the same fix as `dedupS`);
first-occurrence order preserved → output byte-identical. Callers updated
`groupNames defs []` → `groupNames defs STip`.

**Gates:** `diff_compiler_check` 40/40; `diff_compiler_typecheck` 12/12;
`typecheck_golden` 25/25; `selfcompile_fixpoint` C3a/C3b YES; `diff_compiler_build`
9/9; `diff_compiler_llvm` 172/172. Seed stale.

**Numbers (self-compile, min-of-5, -O2 + divisor=1):** 2.27 s → **2.20 s** (~3%).
Cumulative this session: 12.04 s → 2.20 s (**5.47×**); vs OCaml interpreter 57.0×.

---

## Entry 19 — index constant ctor table via EMap (2026-06-11)

**Change (`compiler/backend/llvm_emit.mdk`):** `isCtor`/`ctorArity` did `lookupAssoc name
(ctorTable e)` — O(ctors) per query. The ctor-arity table (`ct` field) is set once
at Emit construction and never mutated (constant, like `fnNames`), so index it into
an `EMap Int` (`installCtorMap ctorArs` at emitProgram); both now do O(log n)
`emLookup`, with a `lookupAssoc` fallback if the memo isn't installed.

**Gates:** `selfcompile_fixpoint` C3a/C3b YES; `diff_compiler_build` 9/9;
`diff_compiler_llvm` 172/172; `llvm_modules` 8/8. Seed stale.

**Numbers (self-compile, back-to-back min-of-5 vs the prior commit, same machine
state — absolute timings drift ±0.2 s with load, so compared pairwise):**
2.40 s → **2.33 s** (~3%, consistent across all runs). Cumulative this session
remains **~5.5× / ~57× vs the OCaml interpreter** (the headline figures were
established earlier under steady conditions; sub-3% deltas now sit within the
machine's drift band but are verified pairwise).

---

## Entry 20 — sig-table index, the SAFE subset (fnRetTy/fnArity) (2026-06-11)

The reverted sig-table index (broke `fn_float_chain`) failed only because it
rerouted `callRetTy`/`nthParamTy`, which use a THREADED `sigs` augmented with
locally-inferred Float-propagation types. **Re-examination found the Emit `sigs`
field is NEVER mutated** (`grep` confirms no `set_ref` on it) — it is constant;
the Float types are inferred locally and threaded, not written back. So
`fnRetTy`/`fnArity`, which read the *global* `sigs.value` directly, ARE safely
memoizable: a `sigMapRef : EMap FnSig` built once from `sigTable e` is
byte-identical to their `lookupAssoc`. `callRetTy`/`nthParamTy` (threaded) are
left untouched.

**Gates:** `selfcompile_fixpoint` C3a/C3b YES; `diff_compiler_build` 9/9;
`diff_compiler_llvm` **172/172 (incl. fn_float_chain)**; `llvm_modules` 8/8.

**Numbers (back-to-back min-of-5 vs prior commit):** 2.34 s → **2.17 s** (~7%,
consistent). Cumulative this session: 12.04 s → 2.17 s (**5.55×**); vs OCaml
interpreter **57.8×**. (The remaining ~10 % `nthParamTy` and `callRetTy` lookups
use the threaded augmented sigs and still need the supervised float-aware refactor.)

---

## Verified exhaustion of safe unattended wins (2026-06-11, 03:00)

After 18 fixpoint-gated wins (self-compile 12.04 s → ~2.17 s, **~5.55× / ~58× vs
the OCaml interpreter**), the remaining profile sample-count "hotspots" were each
checked and are **non-actionable unattended** — sample count alone is misleading:

| symbol | ~samples | why not actionable |
|---|---|---|
| `lam870xx` (dict-promotion filter), `maybeInferConstraint`, `rewriteArgScoped`, `preunifySigsEx` | ~25 %+ | route-fragile **dict-passing / dispatch** machinery — out of scope unattended |
| `nthParamTy`, `callRetTy` | ~12 % | use the **threaded `sigs` augmented with local Float-propagation types** (NOT the constant global field) — need the supervised float-aware threaded-tree refactor |
| `declSigOf` (88 samples) | — | **REVERTED: flat.** Big sample count = high *call volume* on a SMALL table (declared sigs are rare); an EMap index gave no measurable change. |
| `diffS` (45 samples) | — | effect-row set-difference on SMALL effect-label lists — call volume, not big-list O(N²); no algorithmic win available |
| `smLookup`/`smBalance`/`string_eq` | ~5 % | the (cheap) cost of the BST indexes this session ADDED — already the optimized path |

**Method note for the next session:** verify each candidate with a back-to-back
min-of-5 timing (the machine drifts ±0.2 s, so compare pairwise against the prior
commit, not against absolute history); revert anything that doesn't move the
number (as `declSigOf` was). The two real remaining levers (dispatch membership,
threaded-sig tree) are both supervised and mapped above.

---

## Full-suite certification (2026-06-11, 03:55) — 28-commit state

Given the breadth of this session's changes (typecheck.mdk, llvm_emit.mdk,
dce.mdk, core_ir_lower.mdk, private_mangle.mdk, runtime/medaka_rt.c, both build
drivers), the entire `diff_compiler` differential suite + both self-compile
fixpoints were run at HEAD — all green, byte-identical to the OCaml oracle:

- **Fixpoints:** emit `selfcompile_fixpoint` C3a/C3b YES; build-path
  `selfcompile_build_fixpoint` C3a/C3b YES.
- **Front-end:** desugar 163, lexer 25, parse 26, positions 6, printer 26,
  fmt 37, diagnostics 30, comments 8, mark 163.
- **Mid:** resolve_modules 10, exhaust 5, core_ir 20, repl PASS.
- **Typecheck:** check 40, typecheck 12, typecheck_golden 25, typecheck_errors 38.
- **Eval:** eval_run 25, eval_typed 3, eval_dict 24, eval_typed_modules 1,
  core_ir_run 25.
- **Emit/build:** llvm 172, llvm_modules 8, llvm_typed 37, build 9.

(Only `diff_compiler_test`, the cross-module doctest gate, was skipped — it is
pathologically slow and exercises stdlib *function behaviour*, which these
perf-only, output-preserving changes do not touch.) The 18-win, ~5.55× / ~58×
result is durable and fully oracle-certified.

---

## Authoritative final figure (2026-06-11 04:03, quiet machine, min-of-10)

Self-compile timed min-of-10 with the machine idle: runs 2.12–2.31 s,
**min 2.12 s** (median ~2.21 s). Definitive cumulative for the session:

| | -O0 / default-GC baseline | final (18 wins) | speedup |
|---|---|---|---|
| emitter self-compile | 12.04 s | **2.12 s** | **5.68×** |
| vs OCaml interpreter | 125.35 s | 2.12 s | **59.1×** |
| peak RSS | 770 MB | 200 MB | 3.9× less |

The earlier per-entry figures (2.17–2.40 s) were under variable daytime/evening
load; this min-of-10 at ~04:00 is the cleanest measurement. Result: the native
backend self-compiles in ~2.1 s and is **~59× faster than the OCaml interpreter**,
meeting the OCaml-retirement performance bar with very wide margin.

---

# Overnight session 2 (2026-06-14) — 3 fixpoint-gated wins, 2.57 s → 1.72 s (1.49×)

Picks up where session 1 left off (~2.1 s, "safe unattended wins exhausted"). That
conclusion was **partly wrong**: two of session 1's top sample symbols were
MISATTRIBUTED, hiding genuine O(N²) sites. Method that found them: map each hot
`sample` symbol to its SOURCE (grep the address/lam-id in the emitter's own emitted
IR → enclosing `define`), THEN convert + verify by **wall-clock**, not sample count.

**Headline: self-compile 2.57 s → 1.72 s (1.49× this session); ~73× vs the OCaml
interpreter.** All three wins: (a) byte-identical emitted IR (proven by running the
BASE emitter and the EDITED emitter on the SAME source and `cmp`-ing — the cleanest
semantics-preservation check, since the diff gates can be blind to a same-direction
change in two same-source modes); (b) full differential suite byte-identical to base
(llvm 180/0, modules 13/0, typed 37/0, build 25/0, native_cli 54/0, eval_run 25/0 +
batch 25/0, eval_dict 22/3 + batch 7/18, bootstrap_eval 20/0, test 9/0; check_batch
14/25 + typecheck_golden 0/25 = pre-existing #55); (c) `selfcompile_fixpoint`
C3a/C3b YES; (d) measured faster, interleaved min-of-N pairwise.

## Win 1 — scopeArities containsName O(N²) → SMap (typecheck.mdk) — 2.49→1.92 s (~23%)
**The big one, and session 1 MISSED it.** The dominant `sample` symbol `mdk_lam90913`
(~289 ms ≈ 11%) was assumed to be `promotedConstraints` (session 1's filed
hotspot). Mapping the lam-id in the emitted IR showed it is actually
`e => containsName (fst e) scopeNames` inside **`scopeArities`** — a filter of
`promotedC` against `scopeNames` (~2800 top-level names), run ~100× during
elaboration ≈ 29M string compares. Build `SMap Unit` sets once (`scopeNames`,
`inferredNames`), test `smHasKey`. Both lists are membership-only → filter order +
result set unchanged. Lesson: **map the lam-id before trusting a filed hotspot name.**
Commit 135b61b.

## Win 2 — string cells via GC_malloc_atomic (runtime/medaka_rt.c) — 1.91→1.85 s (~3%)
String cells are tag + byte_len + cp_count + raw UTF-8 bytes — POINTER-FREE — yet
allocated with `GC_malloc` (conservatively scanned). New `mdk_alloc_atomic`
(`GC_malloc_atomic`) backs `mdk_str_lit`'s cell + the transient buffers in
`mdk_string_append`/`concat`. Boehm no longer scans string contents for pointers
during mark. Modest (~3%) because at `free_space_divisor=1` GC cost is dominated by
allocation THROUGHPUT, not marking — but free + sound (each block fully initialised
before read; atomic memory is not zeroed). Runtime-only → text-IR fixpoint unaffected
by construction (same class as session 1's GC-divisor win). Commit 947ccdd.

## Win 3 — maybeInferConstraint membership O(N²) → SMap (typecheck.mdk) — 1.88→1.74 s (~7.5%, 10/10 rounds)
Same class as Win 1, also hidden. `maybeInferConstraint` runs per SCC member per
discovery pass and did `containsName m dictEligibleRef.value` (O(all user fn names))
+ `hasSig sigs m` = `lookupAssocS m sigs` (O(whole-program sig list)) →
O(members × (eligible + sigs)) over the whole compiler — feeding BOTH the
`maybeInferConstraint` (73) AND part of the `lookupAssocS` (171) sample symbols.
Fix: add `dictEligibleSetRef` (SMap mirror of `dictEligibleRef`, set in lockstep at
both set sites) + reuse the EXISTING `sigNameSetRef` (already the presence set of the
same threaded `sigs`, built once in `processTopGroups`). `hasSig` becomes unused
(DCE-dropped). Commit f814c77. Seed re-minted (77ac76a).

## Dead-ends this session (do NOT re-attempt unattended)
- **dict-passing `promotedConstraints` + `ArgRw` (rp/dn/an) membership → SMap**
  (typecheck.mdk): fixpoint-clean (byte-identical) but **no measurable wall-clock
  change** (within noise across min-of-7..12, both directions). Session 1's filed
  "~25-40% dict-passing membership" hotspot does NOT reproduce in wall-clock — those
  name-set lists are small enough that O(N²)→O(log n) is in the noise floor. The real
  cost under that symbol was `scopeArities` (Win 1), not `promotedConstraints`.
- **per-define sig-table reads → `sigMapRef` EMap** (`emitFn`/`emitMultiClauseFn`/
  `emitFnClause` at llvm_emit.mdk:4917/5082/5690, the Entry-20-safe constant-`sigTable`
  pattern, new helper `fnParamTys`): byte-identical + fixpoint YES but only ~1.7%,
  6/10 rounds — noise-level. The per-define O(defines × sigs) is real but a tiny
  wall-clock fraction; the `support_util.lookupAssoc` (~225 samples, now the #1
  symbol) is NOT these sites — it is the local `env` lookups (per-CVar, small list →
  pure call-volume) and the THREADED float-augmented `sigs` (callRetTy/nthParamTy).
  Reverted (not committed).

## Remaining levers (supervised-only — the genuine ceiling for unattended work)
After 3 wins the profile is: GC ~35% at real heap (allocation throughput + collection
of ADT/cons/closure cells — structural, the ~26GB-transient-garbage density of
Entry 3); `support_util.lookupAssoc` ~13% (split between per-CVar `env` lookups =
call-volume dead-end, and the THREADED float-augmented `sigs` in callRetTy/nthParamTy
= the route-fragile float-sensitive refactor session 1 also flagged + reverted —
docs are even contradictory on whether the Emit `sigs` field is mutated, so this is
genuinely supervised). Smaller (<2%, call-volume, not actionable): `lookupAssocS`
(now ~57 after Win 3), `tyVarNames`, `concatMapL`, `dedupS`, `rewriteArgScoped`
(ArgRw already proven a no-op above). The emitter output buffer is already O(N)
(Entry 4). No safe unattended O(N²) remains in this profile.

## Dead-end — segment-emit (`emitS`/`stringConcat`) to cut emitter string churn (2026-06-14)
Hypothesis (PERF-SCOPE "GC density"): the emitter builds every IR line via a left-
associated `++` chain (`emit e ("  " ++ r ++ " = ashr i64 " ++ v ++ ", 1")`), ~270k
lines × k segments → k-1 `mdk_string_append` allocs + O(k²) prefix re-copy per line.
Tried `emitS e segs = emit e (stringConcat segs)` (one `mdk_string_concat`, one
alloc) across the 275 high-`++` sites. Output **byte-identical**, fixpoint C3a/C3b
YES — but **NOT faster** (min 1.72→1.74 s, 3/10 rounds; slightly slower on average).
Why: `stringConcat segs` must first build the segment **list literal** (k `mdk_cons`
cells) before concatenating — the cons-cell allocation cancels the saved intermediate-
string allocation, and the emitter's own source grows (+0.36 MB IR). The `++` chains
are simply not the bottleneck; the GC cost is ADT/cons/closure allocation throughput,
not string-intermediate churn. Reverted. (Tooling note: a naive ` ++ ` split mis-
handles nested `argDecls (a ++ b)` → tuple-as-list trap; use a paren-aware split.
A separate cheaper-`freshReg` C-extern idea was not pursued.)

## Dead-end — LLVM function attributes (nounwind / malloc-noalias / pure) (2026-06-14)
Hypothesis: the emitter emits ZERO optimization attributes (bare `define`s, bare runtime
`declare`s), so clang `-O2` assumes worst-case (may-unwind, clobbers-all-memory) across
~18.8k call sites. Implemented + FULLY gate-verified (all differential gates byte-identical,
`selfcompile_fixpoint` C3a/C3b YES, `diff_native_stack` 7/0): **Stage 1** `attributes #0 =
{ nounwind }` on all 3156 emitted defines + `__attribute__((nothrow))` on all 103
`medaka_rt.c` functions; **Stage 2** `malloc`/`alloc_size(1)` on `mdk_alloc`/`mdk_alloc_atomic`.
The attributes are SOUND (Medaka never unwinds; GC_malloc returns fresh noalias memory).
**But NO measurable speedup** (pairwise min-of-N): self-compile 1.63→1.66s (noise), fib 40
0.23→0.24s, ack 3 10 flat, alloc-micro flat. Reverted both; Stage 3 (`pure` on
string_eq/value_eq/hashes) not attempted (targets cold + same ceiling).
**Why:** (1) unwind tables cost nothing at *execution* time on ARM64/-O2, and clang already
infers nounwind intra-module; (2) `malloc`/noalias only helps an alloc's immediate callers,
but every cell is fully `store`d before any read (nothing to load-forward), and the opaque
`GC_malloc` itself is the hot cost an attr on the thin wrapper can't touch. Lone artifact:
Stage 1 shrank the emitter binary ~11% (dropped unwind scaffolding) — size, not speed.
**Conclusion: clang attribute hints are not a lever here.** The bottleneck is GC alloc
density (transient-cell rate) + string/IO churn, NOT call-overhead / unwind / aliasing.
Future perf work must reduce ALLOCATION RATE (fewer transient cells), not annotate IR.

## History note — `entries/profile_main.mdk` gained backend stages (2026-07-16)

Until 2026-07-16, `compiler/entries/profile_main.mdk`'s per-stage profiler stopped at
`typecheck`, so `test/diff_compiler_perf_scaling.sh`'s O(n²) detector graded no backend
stage and every emitter quadratic was invisible to it (issue #359). The profiler was
extended to also grade `elaborate`/`dce`/`mangle`/`lower`/`emit` (and, opt-in, the wasm
backend — see `docs/spec/WASM-SEMANTICS.md` §6). The caveats on how to read those
per-stage numbers (DCE is exercised, the prelude constant is not subtracted, the run is
single-file-only) live in `entries/profile_main.mdk` itself, beside the stages they
describe, not here.

## Baseline — memo-path analyze Ir, for ruling 7's ~25% soft ceiling (2026-09-04)

Ruling 7 on #2549 (evidence-as-bindings / M2, recorded in
`compiler/TYPECHECK-TARGET-ARCHITECTURE.md` § RULED item 7) lets step 7 of the typecheck
refactor land only if the **memo-path** regression on *playground analyze* and on
*`import list`* stays under a soft ceiling of about **25% Ir** — instructions, never wall
time. This entry is the BEFORE half: the numbers the post-step-7 tree is compared against,
plus the commands that produce them. Nothing here asserts or gates; it is a baseline.

### The instrument, and why it is the honest proxy

The playground runs the compiler as WasmGC under node, where cachegrind would count node,
not the compiler. The native proxy is **`medaka lsp` driven over batch stdio**, because
`compiler/tools/lsp.mdk` and `compiler/entries/playground_main.mdk` are the same shape on
the two axes that decide this cost:

* **The route.** `publishFor` (lsp.mdk) parses the buffer once through
  `parseCachedLocated` and branches on `anyImport` into `publishDiagnosticsFrom` (via
  `analyzeFrom`) / `publishProjectDiagnostics` (via `analyzeProject`), exactly as
  `playground_main`'s `run` branches into `analyzeSingle` / `analyzeMulti`. Both reach `checkCoreMemoized`
  (`compiler/types/typecheck.mdk`) through the keyed prelude that
  `compiler/driver/diagnostics.mdk` mints in `analyzeFrom` and `analyzeProject`.
* **The session.** The memo layer and a session-lived dependency parse cache both survive
  across analyses: `projectParseCache` in lsp.mdk, `playgroundParseCache` in
  playground_main.mdk. One `medaka lsp` process serving a didOpen followed by N didChange
  notifications is the same warm loop the playground host gets by re-entering `mdk_main`
  on one live instance.

A one-shot `medaka check` cannot supply the warm half at all: `check` takes exactly one
file, so its process only ever performs one analyze and the memo can only miss.

Ir is read with `test/perf_baseline.sh`'s `ir_of` method unchanged —
`valgrind --tool=cachegrind --cache-sim=no --branch-sim=no` with
`GC_INITIAL_HEAP_SIZE=1073741824` exported around the run.

### Workloads

**A — playground analyze.** The clean program `test/wasm/visitor_analyze_latency.mjs`
already drives the playground's analyze with, so the Ir here and the latency that gate
reports are readings of one workload:

```
add : Int -> Int -> Int
add a b = a + b

main = println (add 2 3)
```

**B — `import list`.** The same program plus the import ruling 7 names, so the multi-module
`analyzeProject` route is the one under measurement:

```
import list.{range}

add : Int -> Int -> Int
add a b = a + b

ys : List Int
ys = range 1 3

main = println (add 2 3)
```

### Reproducing

One `medaka lsp` session is fed a framed JSON-RPC stream holding `initialize`, then N
analyses (`didOpen`, then N-1 `didChange`, each perturbing the `add 2 3` literal so no
identical-source short circuit can make a warm analyze free), then `shutdown`/`exit`. With
`$REQ` that stream and `$ROOT` the repo root:

```sh
GC_INITIAL_HEAP_SIZE=1073741824 MEDAKA_ROOT=$ROOT MEDAKA_STRICT=1 \
  valgrind --tool=cachegrind --cache-sim=no --branch-sim=no \
  --cachegrind-out-file=/tmp/cg.out "$ROOT/medaka" lsp < "$REQ" >/dev/null 2>/tmp/vg.err
grep -a 'I  *refs:' /tmp/vg.err | sed 's/.*I *refs: *//' | tr -d ' ,'
```

N = 0 (no didOpen) is the workload-independent session cost — process start plus the two
`readPreludeFile` reads in `runLspServerFromEnv` (`compiler/driver/medaka_cli.mdk`). N = 1
adds one COLD analyze (memo miss). Each further N adds one WARM analyze (memo hit). So
`cold = Ir(1) - Ir(0)` and `warm = Ir(2) - Ir(1)`, with `Ir(3) - Ir(2)` as the check that
the warm cost is flat.

### The numbers

Base `6525403291156daf3e6a49a701be979bb60857ef` (sprint branch `sprint/evidence-as-bindings`),
Debian 13 / x86_64 box, `medaka` freshly built from that source. Two back-to-back runs per
cell; the largest spread across all eight cells is 0.0016%, well inside the 0.01%
self-consistency bar this kind of Ir measurement is expected to hold.

| workload | N | run 1 | run 2 | spread |
|---|---|---|---|---|
| A | 0 | 265,448,308 | 265,450,149 | +0.00069% |
| A | 1 | 506,249,217 | 506,241,397 | −0.00155% |
| A | 2 | 565,954,212 | 565,954,592 | +0.00007% |
| A | 3 | 625,618,032 | 625,620,771 | +0.00044% |
| B | 0 | 265,454,140 | 265,449,905 | −0.00160% |
| B | 1 | 747,632,768 | 747,637,239 | +0.00060% |
| B | 2 | 839,648,588 | 839,650,384 | +0.00021% |
| B | 3 | 931,615,613 | 931,604,809 | −0.00116% |

Derived per-analyze cost, and the value a +25% regression would reach:

| workload | analyze | Ir | +25% |
|---|---|---|---|
| A — playground clean | **cold** (memo miss) | **240,800,909** | 301,001,136 |
| A — playground clean | **warm** (memo hit) | **59,704,995** | 74,631,244 |
| B — `import list` | **cold** (memo miss) | **482,178,628** | 602,723,285 |
| B — `import list` | **warm** (memo hit) | **92,015,820** | 115,019,775 |

The second warm sample agrees with the first: A `Ir(3) − Ir(2)` = 59,663,820 (−0.07%),
B = 91,967,025 (−0.05%). The memo is worth 4.03× on A and 5.24× on B per analyze, which is
why ruling 7 grades the memo path rather than the front door.

### Cross-checks on the proxy itself

`compiler/entries/playground_main.mdk` builds and runs natively
(`medaka build --allow-internal`), giving the real playground entry performing exactly one
cold analyze in its own process — the same quantity as the LSP's N = 1 cell:

| whole-process, one cold analyze | playground_main `analyze` | `medaka lsp` N = 1 | LSP over entry |
|---|---|---|---|
| A | 455,610,959 | 506,249,217 | +11.1% |
| B | 702,900,419 | 747,632,768 | +6.4% |

The LSP is the slightly more expensive of the two (JSON-RPC framing, `Docs`, the located
prelude parse its handlers need) and therefore a mildly pessimistic proxy — not a cheaper
one, which is the direction that would matter.

Fixed costs, for reading the marginals above: `playground_main` with no arguments =
4,296,078 Ir; `medaka --help` = 4,759,380 Ir. The LSP's 265.4M N = 0 cell is almost
entirely the two prelude source reads, and it is workload-independent (the A and B cells
agree to 0.002%).

Front-door figures on the same tree, for scale — `medaka check` pays the whole one-shot
cost and additionally re-derives what the LSP session keeps:

```
medaka check <workload A>   742,402,594 / 742,443,101
medaka check <workload B>  1,208,183,069 / 1,208,185,349
medaka check hello.mdk      740,492,836 / 740,345,100
```

The last row is directly comparable to `test/diff_compiler_check_ir_floor.sh`, whose live
`CEIL_check` is 880,000,000 and whose most recent derivation (2026-09-02, PR #2491) records
729,831,411 for its own tree. 740,492,836 sits 1.5% above that and 16% under the ceiling.

## Scoped typechecker contracts and cache bypass (2026-09-11)

Owners: [#2549](https://github.com/MedakaLang/medaka/issues/2549), [#2586](https://github.com/MedakaLang/medaka/issues/2586) and [#2719](https://github.com/MedakaLang/medaka/issues/2719).

### Nominal scopes

Measured cumulative running branch `a4927caaf5ea4e4185ff404f96871b59b3346c78` against starting revision `2b6e08c8d9da9fd02ed06bc748b2fd313e174726`. These are workload observations, not an attribution of every difference to one helper.

| Workload | Metric | Before | After | Change |
|---|---|---:|---:|---:|
| playground | cold instructions | 356,961,559 | 305,249,022 | -14.49% |
| playground | first warm instructions | 24,936,667 | 24,952,500 | +0.06% |
| playground | second warm instructions | 24,945,515 | 24,945,821 | +0.001% |
| import-list | cold instructions | 593,052,249 | 538,578,855 | -9.19% |
| import-list | first warm instructions | 38,318,523 | 38,330,580 | +0.03% |
| import-list | second warm instructions | 38,273,108 | 38,316,900 | +0.11% |
| playground | cold allocated bytes | 59,258,992 | 48,594,048 | -18.00% |
| playground | first warm allocated bytes | 4,570,096 | 4,578,784 | +0.19% |
| playground | second warm allocated bytes | 4,582,448 | 4,587,056 | +0.10% |
| import-list | cold allocated bytes | 104,422,192 | 93,160,864 | -10.78% |
| import-list | first warm allocated bytes | 6,895,456 | 6,904,432 | +0.13% |
| import-list | second warm allocated bytes | 6,886,320 | 6,907,888 | +0.31% |

Use the same N=0..3 request streams on both binaries. N0 initializes/shuts down; N1 adds didOpen; N2/N3 add successive one-integer didChange edits. Subtract N0 from N1 for cold work and adjacent measurements for warm work. The playground source defines `add : Int -> Int -> Int` and prints `add 2 3`; import-list additionally imports `list.range` and defines `ys : List Int = range 1 3`. Both use fixed file URIs under `/tmp/rearch-scope-perf`.

Instruction instrument: Valgrind Cachegrind 3.24.0 with cache/branch simulation disabled. Allocation instrument: an external LD_PRELOAD destructor prints `GC_get_total_bytes()` and process id at exit, with no compiler instrumentation or source changes. Pin `GC_INITIAL_HEAP_SIZE=1073741824`, set the appropriate `MEDAKA_ROOT`, and require `MEDAKA_STRICT=1`. Every run exited successfully and published the expected empty diagnostics for its selected URI; allocation records were unique and matched the parent process. Two allocation repetitions were byte-identical. Frame counts and allocation totals do not measure retained/live heap; matched lifecycle live-heap instrumentation remains package-7 debt.

The request framing and Cachegrind command follow the [memo-path baseline's
reproduction procedure](#reproducing). The
[implementation record](https://github.com/MedakaLang/medaka/issues/2549#issuecomment-5641443211)
preserves the scope boundary and acceptance criteria.

This scope slice leaves cache policy unchanged and is within the existing approximately 25% soft instruction budget on these workloads. It says nothing about the later return vertical's proposed all-three memo bypass, whose cost must be measured separately before activation.

### Method-row preparation follow-up

The independent Sol reviewer repeated the same instruments on method-row revision
`cd42e56f4` (running-branch equivalent `ee61c0a35`) against its scope predecessor
`a4927caaf`. These results isolate that preparation step more narrowly than the
cumulative table above. Both allocation repetitions were byte-identical; all
selected request diagnostics were empty and no stale-source warnings occurred.

| Workload | Request | Instructions before | After | Allocation before | After |
|---|---|---:|---:|---:|---:|
| playground | cold | 305,249,022 | 305,233,973 | 48,594,048 | 48,577,648 |
| playground | first warm | 24,952,500 | 24,818,526 | 4,578,784 | 4,566,496 |
| playground | second warm | 24,945,821 | 24,826,707 | 4,587,056 | 4,570,656 |
| import-list | cold | 538,578,855 | 538,290,319 | 93,160,864 | 93,135,952 |
| import-list | first warm | 38,330,580 | 38,146,599 | 6,904,432 | 6,871,904 |
| import-list | second warm | 38,316,900 | 38,200,952 | 6,907,888 | 6,903,744 |

Every measured delta is negative: instructions range from -0.005% to -0.537%,
allocation from -0.027% to -0.471%. The predecessor is the scope measurement
above. These remain allocation and instruction measurements, not
retained-live-heap measurements. The later scope classification fix and future
cache changes are outside this exact comparison.

### Default-body provenance follow-up

Exact predecessor `1840eb036` versus `433eaa9f7` (source-identical to `f35e93280`),
using the same N0–N3 instruments and heap. Later review fixes change only the
excluded sibling test. This includes the pre-entail route read and default-owner
allocation, with tracing disabled as in normal production.

| Workload | Request | Instructions before | After | Allocation before | After |
|---|---|---:|---:|---:|---:|
| playground | cold | 305,160,142 | 305,155,294 | 48,581,712 | 48,585,792 |
| playground | first warm | 24,821,737 | 24,824,825 | 4,566,496 | 4,566,496 |
| playground | second warm | 24,831,133 | 24,825,818 | 4,570,656 | 4,570,656 |
| import-list | cold | 538,298,575 | 538,326,563 | 93,140,272 | 93,144,592 |
| import-list | first warm | 38,169,208 | 38,164,804 | 6,879,936 | 6,884,272 |
| import-list | second warm | 38,172,048 | 38,180,543 | 6,891,504 | 6,887,664 |

Largest positive instruction delta: +0.0223%; allocated-byte delta: +0.0630%.
These are within the existing 25% soft budget. All fixed requests passed their
diagnostic/freshness checks; allocation repetitions were identical. The after arm is
the unmodified compiler, not the bypass experiment. These are allocation
measurements, not retained-live-heap measurements.

### Scope-store extraction follow-up

Predecessor `433eaa9f7` versus extraction `10334a66d` (running equivalent
`cc59a3298`), with the same N0–N3 streams and heap. All request checks pass and
allocation repetitions match. Counts below are marginal request costs, not
cumulative process totals.

| Workload | Request | Instructions before | After | Allocation before | After |
|---|---|---:|---:|---:|---:|
| playground | cold | 305,155,294 | 305,006,651 | 48,585,792 | 48,585,808 |
| playground | first warm | 24,824,825 | 24,824,704 | 4,566,496 | 4,562,400 |
| playground | second warm | 24,825,818 | 24,828,386 | 4,570,656 | 4,570,656 |
| import-list | cold | 538,326,563 | 538,174,636 | 93,144,592 | 93,140,016 |
| import-list | first warm | 38,164,804 | 38,145,075 | 6,884,272 | 6,867,872 |
| import-list | second warm | 38,180,543 | 38,192,239 | 6,887,664 | 6,911,872 |

Largest positive instruction delta: +0.0306%; allocated-byte delta: +0.3515%,
within the existing 25% soft budget. The
[scope-store review](https://github.com/MedakaLang/medaka/issues/2586#issuecomment-5641339195)
records acceptance and mutation results. Scope lifecycle and
copy isolation are asserted separately by sibling tests. These measurements do
not discharge the later finalized-cache retained-memory requirement.

### Rejected experiment: bypass all three memos

Owners: #2549 finalized-result caching, #2719 performance, #2902 request
contamination; prerequisite to #2646 defaulting and the return-family migration.
This is an isolated experiment, not a production patch or budget waiver.

Base: `433eaa9f78763ea64fdbde57a477359a0816cb90`, typecheck source SHA-256
`d330cbd60f11a927c00053b36a0c70fc239e0792da17ee6890803908efbea0c9`.
The [experiment report](https://github.com/MedakaLang/medaka/issues/2719#issuecomment-5640781986)
records the budget breach and disposition. The controlled change is described below.

#### Controlled change

Bypass PreludePreamble through preludePreambleOf, CoreCheckMemo through its None
key path, and ChainMemo through a fresh full fold without snapshot construction
or reads/writes. Remove unused ChainStep construction. Preserve core, keyed
intermediate, and final drains exactly, with no solver/defaulting change.
PreludePreamble is included because its implementation rows carry InstRefs.

Use the existing M2 same-process LSP instrument and identical heaps. Cold is
N1−N0, first warm N2−N1, second warm N3−N2.

| Workload | Phase | Baseline instructions | Bypass | Change |
|---|---|---:|---:|---:|
| playground | cold | 305,155,294 | 305,216,700 | +0.0201% |
| playground | first warm | 24,824,825 | 296,842,903 | +1095.8% |
| playground | second warm | 24,825,818 | 296,792,383 | +1095.5% |
| import-list | cold | 538,326,563 | 538,226,157 | −0.0187% |
| import-list | first warm | 38,164,804 | 395,988,745 | +937.7% |
| import-list | second warm | 38,180,543 | 395,920,623 | +936.9% |

| Workload | Phase | Baseline allocated bytes | Bypass | Change |
|---|---|---:|---:|---:|
| playground | cold | 48,585,792 | 48,570,480 | −0.0315% |
| playground | first warm | 4,566,496 | 47,142,240 | +932.7% |
| playground | second warm | 4,570,656 | 47,109,760 | +930.8% |
| import-list | cold | 93,144,592 | 93,106,720 | −0.0407% |
| import-list | first warm | 6,884,272 | 62,901,568 | +813.9% |
| import-list | second warm | 6,887,664 | 62,881,760 | +812.9% |

Warm cost exceeds the 25% soft budget by a wide margin. This measures the aggregate
cost of losing all three caches, not the safety or cost of one independently.
It measures instructions and allocation, not retained heap.

#### Validation and disposition

Normalized diagnostics and hover match byte-for-byte on both fixed workloads;
strict freshness and all N0–N3 exits pass. check_self passes, registry tests pass
32/32, and solver-contract tests pass 3/3.

The typecheck sibling reports 14/15 on the bypass arm. The failing test requires
empty traces on three prefix-cache hits. Bypass re-infers those prefixes and emits
traces, so those three assertions fail. The same test's frame count/capacity and
error assertions remain true. This is an expected cache-observation mismatch, not
evidence of a changed semantic result; preserve the failure receipt.

The experiment was restored byte-exact, rebuilt and checked strictly; its tree is
clean. No bypass source was committed to the running branch. Safe finalized or
freshly instantiated summaries are needed before enabling the semantic migration
within the current budget. Shared mutable snapshots are not an acceptable shortcut:
#2902 reproduces false type errors on the pristine baseline and current source.
The scope-store extraction can proceed independently.

### Numeric return predicate migration

Baseline `800069b269` versus the implementation in `b10d8be2b`, using the
existing M2 same-process LSP N0–N3 instrument,
fixed 1 GiB heaps, and identical request streams. Cold is N1−N0, first warm is
N2−N1, and second warm is N3−N2. Cachegrind counts instructions; the allocation
instrument reads Boehm's total allocated bytes. All requests produced the expected
publish counts and empty diagnostics, with strict source freshness enabled.
Allocation repetitions were byte-identical.

| Workload | Request | Instructions before | After | Allocation before | After |
|---|---|---:|---:|---:|---:|
| playground | cold | 305,017,353 | 307,186,712 | 48,589,888 | 48,925,488 |
| playground | first warm | 24,815,820 | 24,704,290 | 4,562,400 | 4,546,048 |
| playground | second warm | 24,835,797 | 24,715,537 | 4,570,656 | 4,558,368 |
| import-list | cold | 538,174,769 | 537,748,485 | 93,138,800 | 93,098,816 |
| import-list | first warm | 38,112,225 | 37,922,641 | 6,870,640 | 6,842,096 |
| import-list | second warm | 38,168,358 | 37,926,903 | 6,898,384 | 6,865,744 |

The largest positive changes are +0.7112% instructions and +0.6907% allocated
bytes, within the existing 25% soft budget. All three legacy caches remain
enabled. These LSP requests exercise checking, including numeric predicates and
impl-body identity lookup. They do not execute eval method dispatch or establish
safe finalized caching or retained-live-heap bounds.

#### Eval dispatch countercheck

An independent review measured the execution path omitted by the LSP workloads.
The initial numeric candidate (`3f26df43b`) added canonical route aliases to a
table still scanned on every method call, increasing the marginal cost by
25.79%. `b10d8be2b` indexes that table once during dispatch setup, preserving
first-match order and the distinction between an absent method and zero
prerequisite parameters.

Cachegrind instruction counts below use a fixed 1 GiB heap, fresh binaries and
identical source files on each arm. The floor sets the loop count to zero; the
workload sets it to 10,000. Both output values were checked.

```medaka
interface Step a where
  step : a -> a

impl Step Int where
  step x = x + 1

loop : Int -> Int -> Int
loop n x = if n <= 0 then x else loop (n - 1) (step x)

main = println (loop 10000 0)
```

| Instructions | Baseline `800069b269` | Unindexed `3f26df43b` | Indexed `b10d8be2b` |
|---|---:|---:|---:|
| Zero-iteration floor | 590,870,196 | 587,384,476 | 590,150,277 |
| 10,000 iterations | 2,021,688,327 | 2,387,237,318 | 1,688,801,707 |
| Workload minus floor | 1,430,818,131 | 1,799,852,842 | 1,098,651,430 |

The indexed workload is 23.21% below baseline and 38.96% below the unindexed
candidate; its floor is 0.12% below baseline. These are execution instructions,
not allocation or retained-heap measurements. The
[review finding and repair](https://github.com/MedakaLang/medaka/issues/2549#issuecomment-5642598262)
explain why the LSP budget alone was insufficient for this change.

#### Arithmetic and local ownership

The combined source at `68774edee` includes arithmetic predicates, local ownership,
closure capture, exact prelude implementation ownership, and the dynamic-arity
guard. It was measured against current main `42a672d04` after merging that revision;
this separates the packet from concurrent upstream library and tooling changes.
Both arms received two forced emitter rebuilds. The same M2 N0–N3 request streams,
fixed 1 GiB heaps, strict freshness, and response checks described above were used.
All eight streams produced the expected publications with empty diagnostics.
Two allocation repetitions were byte-identical.

| Workload | Request | Instructions before | After | Allocation before | After |
|---|---|---:|---:|---:|---:|
| playground | cold | 305,233,369 | 313,866,491 | 48,621,680 | 49,477,472 |
| playground | first warm | 24,989,585 | 25,132,747 | 4,582,960 | 4,591,280 |
| playground | second warm | 24,992,346 | 25,162,969 | 4,607,264 | 4,603,296 |
| import-list | cold | 538,444,939 | 545,947,586 | 93,186,688 | 93,699,584 |
| import-list | first warm | 38,267,700 | 38,387,664 | 6,895,360 | 6,879,280 |
| import-list | second warm | 38,295,429 | 38,420,366 | 6,914,640 | 6,902,544 |

The largest increases are 2.83% in instructions and 1.76% in allocated bytes,
within the 25% soft budget. Warm instruction increases stay below 0.69%; warm
allocation increases stay below 0.19%. Against the original session baseline
`800069b269`, the largest instruction increase is 2.91%. All three legacy caches
remain enabled. These measurements cover checking through the LSP; they do not
establish retained-live-heap bounds or safe finalized caching, and do not replace
the separate evaluator and backend validation.

#### Selected-arity consumer integration

The combined source at `58b79b8ab` replaces the broad dynamic-arity guard with
selected occurrence arity, implementation-side saturation, and selected default
metadata. It includes the CI repairs and native dispatch-before-partial-application
follow-up. Both this revision and baseline `42a672d04` received two forced emitter
rebuilds. The same M2 N0–N3 streams, fixed 1 GiB heaps, strict freshness and response
checks were used; all eight streams produced the expected publications with empty
diagnostics. Two allocation repetitions were byte-identical.

| Workload | Request | Instructions before | After | Allocation before | After |
|---|---|---:|---:|---:|---:|
| playground | cold | 305,233,369 | 315,375,616 | 48,621,680 | 49,740,384 |
| playground | first warm | 24,989,585 | 25,140,253 | 4,582,960 | 4,591,264 |
| playground | second warm | 24,992,346 | 25,145,453 | 4,607,264 | 4,603,312 |
| import-list | cold | 538,444,939 | 547,460,112 | 93,186,688 | 93,966,576 |
| import-list | first warm | 38,267,700 | 38,414,106 | 6,895,360 | 6,883,376 |
| import-list | second warm | 38,295,429 | 38,429,110 | 6,914,640 | 6,906,640 |

Maximum increases are 3.32% in instructions and 2.30% in allocated bytes, within
the 25% soft budget. Warm increases remain below 0.62% and 0.19%, respectively.
All three legacy caches remain enabled. These checking workloads do not establish
retained-live-heap bounds or safe finalized caching, and do not replace executable
backend and evaluator checks.

#### Wasm dictionary alias size

The modules arm of `test/wasm/diff_wasm_emitted_size.sh` exposed duplicated
dispatch bodies after canonical dictionary aliases were admitted. An alias arm
repeated the implementation call and its argument instructions; nested argument
dispatches amplified that duplication. The repair measured at `4a3d2598d`
(landed unchanged as `2f362bf91`) keeps one body
per implementation and accepts its primary and canonical words in one condition.
The existing Core pre-scan indexes materialized dictionary keys, so an unused
canonical alias adds no comparison. Static principal method keys are excluded,
while their nested prerequisite dictionaries are included.

The same 44 module fixtures were emitted, assembled and validated using each
revision's own freshly built modules emitter. These are output-size measurements,
not compiler timing or allocation measurements.

| Revision | Wasm bytes | WAT bytes | Functions | Valid fixtures |
|---|---:|---:|---:|---:|
| Current main `42a672d04` | 2,228,572 | 42,875,045 | 2,936 | 44 |
| Duplicated alias arms `186394ec8` | 3,397,754 | 119,943,232 | 2,942 | 44 |
| Shared bodies and used-key index `4a3d2598d` | 2,232,700 | 42,893,356 | 2,942 | 44 |

The repaired output fits the existing 2,450,000-byte ceiling without changing it.
The 15 numeric literal/arithmetic engine fixtures also retain identical pinned
results across eval, native and Wasm. The index is fresh for each emission; it
does not introduce a cache across programs.

The expanded corpus at `9787d6b24` adds two executable self-tail and foreign-key
regressions. All 46 module fixtures emit, assemble, validate and run; the size
gate reports 2,330,014 bytes and 3,071 functions, within the unchanged ceiling.
Its other arms also remain complete: 157 plain fixtures (366,491 bytes) and nine
typed fixtures (17,459 bytes). The typed producer supplies declaration metadata
to the selected-arity consumer, preserving all nine executable cases.

### Ordinary return prerequisite matching (2026-09-12)

The full-predicate matcher shared by checking and return stamping was measured at
`cbab660804` against `3b4e6a5f83`, using each revision's independently built binary.
All three legacy caches remain enabled. The LSP workloads are a typed two-argument
integer `add` function and the same document importing `list.range` with a typed
`List Int` binding. Each stream initializes and shuts down; N1 adds `didOpen`,
and N2/N3 add successive literal-only edits to the final call. Cold and warm
columns subtract adjacent N0–N3 totals, excluding common process startup.

Cachegrind instruction counts use disabled cache/branch simulation. Allocation
counts use `GC_get_total_bytes` at process exit through an external preload shim,
with two repetitions. Both use a fixed 1 GiB initial GC heap and strict source
freshness. Every stream exited successfully with the expected count of empty
diagnostics and a shutdown response.

| Workload / metric | Revision | Cold | Warm 1 | Warm 2 |
|---|---|---:|---:|---:|
| Integer document / instructions | baseline | 315,364,784 | 25,120,475 | 25,157,755 |
| Integer document / instructions | candidate | 315,370,101 | 25,142,491 | 25,164,813 |
| Import document / instructions | baseline | 547,095,941 | 38,114,201 | 38,107,252 |
| Import document / instructions | candidate | 547,136,029 | 38,098,948 | 38,115,465 |
| Integer document / allocated bytes | baseline | 49,743,792 | 4,579,120 | 4,603,152 |
| Integer document / allocated bytes | candidate | 49,739,696 | 4,583,216 | 4,607,264 |
| Import document / allocated bytes | baseline | 93,909,920 | 6,858,912 | 6,873,904 |
| Import document / allocated bytes | candidate | 93,910,288 | 6,859,216 | 6,878,240 |

Every marginal change is below 0.1% in magnitude. Allocation repetitions matched
except for a 16-byte spread in the baseline integer document's N3 total. These
measurements cover checking requests and total allocation; they do not establish
retained-live-heap bounds or safe finalized caching. Dispatch correctness is
checked separately with the wrapped-return regression and engine value pin.

### Producer-owned ordinary return predicates (2026-09-12)

Measured `0027e8fb24521f88505cfd06964ba2ead338ba67` against separately built
`6496981577c73e0574e3ca9c421e01cda77d0a74`, with all three legacy caches enabled.
The workloads, N0–N3 request streams, fixed 1 GiB heap, strict source freshness,
Cachegrind settings and allocation instrument are the same as above. Every stream
passed its empty-diagnostics and shutdown checks. Both allocation repetitions were
identical.

| Workload / metric | Revision | Cold | Warm 1 | Warm 2 |
|---|---|---:|---:|---:|
| Integer document / instructions | baseline | 315,413,481 | 25,159,811 | 25,183,384 |
| Integer document / instructions | candidate | 319,820,861 | 26,966,444 | 27,017,412 |
| Import document / instructions | baseline | 547,514,794 | 38,466,579 | 38,498,297 |
| Import document / instructions | candidate | 555,478,588 | 40,296,072 | 40,340,812 |
| Integer document / allocated bytes | baseline | 49,738,288 | 4,597,376 | 4,613,232 |
| Integer document / allocated bytes | candidate | 50,241,376 | 4,884,416 | 4,916,688 |
| Import document / allocated bytes | baseline | 93,960,288 | 6,889,776 | 6,916,320 |
| Import document / allocated bytes | candidate | 94,918,944 | 7,185,200 | 7,207,728 |

The largest increases are 7.29% in instructions and 6.58% in allocated bytes,
within the existing 25% soft instruction budget. Cold increases stay below 1.46%
and 1.03%, respectively. The initial implementation at `6569aa6a9` increased warm
instructions by 9.9–15.1%; restricting row ownership at setup, enumerating imported
method candidates instead of all seed bindings, and skipping contextual eligibility
checks for ordinary variables reduced that cost. Repeated value-map lookups remain
a possible optimization, with no cache-policy change required.

These measurements cover request execution and total allocation. They do not
establish retained-heap bounds or finalized cache safety; the new request retains
the existing live occurrence Mono, and `checkOneSchemeFullK` still returns live
Scheme cells after draining its graph. Predicate ownership and evidence consumption
are tested separately through checker verdicts, canonical routes, slot collisions,
and a three-engine value pin.

### Ordinary-return request fence (2026-09-18)

Measured against exact predecessor `8b5e4c219e3e0d0c82d45c4d5e1c324f5e36aa13`
with an independently built strict-freshness binary
(`f6f290983bcf556b6d1020b230c07b8e165e5e986e5420942768a671c4652146`).
The candidate binary was
`eda42eb797bae338aa442f839d865446a0b591df8d84dbe08d1d4ab212820772`;
the candidate `compiler/types/typecheck.mdk` was
`6bd9d0c317db3fbee60692cab707becd1e1c99fb994af6b7d92ca50121713d54`.
Both arms used the fixed M2 N0--N3 LSP streams under a 1 GiB address-space
ceiling, with strict freshness, empty diagnostics, and successful shutdown.
Allocation totals were byte-identical across two repetitions.

| Stream / metric | Arm | Cold N1-N0 | Warm N2-N1 | Warm N3-N2 |
|---|---|---:|---:|---:|
| Integer document / instructions | baseline | 322,753,065 | 26,937,077 | 26,955,656 |
| Integer document / instructions | candidate | 323,791,830 | 26,926,989 | 26,976,782 |
| Import document / instructions | baseline | 557,646,170 | 40,654,239 | 40,608,088 |
| Import document / instructions | candidate | 560,040,736 | 40,649,900 | 40,604,273 |
| Integer document / allocated bytes | baseline | 50,689,776 | 4,833,744 | 4,845,936 |
| Integer document / allocated bytes | candidate | 50,755,312 | 4,837,760 | 4,846,000 |
| Import document / allocated bytes | baseline | 95,230,336 | 7,205,440 | 7,196,528 |
| Import document / allocated bytes | candidate | 95,376,192 | 7,218,320 | 7,200,816 |

The largest instruction increase is 0.43%, and the largest allocation increase
is 0.18%, both below the existing 25% soft budget. Warm instruction changes range
from -0.04% to +0.08%; warm allocation changes range from +0.001% to +0.18%.

A separately compiled external Boehm-GC shim forced collection after shutdown and
reported `heap_size - free_bytes` for the same streams:

| Stream | Arm | N0 live bytes | N1 live bytes | N2 live bytes | N3 live bytes |
|---|---|---:|---:|---:|---:|
| Integer document | baseline | 21,745,664 | 38,363,136 | 39,518,208 | 39,530,496 |
| Integer document | candidate | 21,745,664 | 38,424,576 | 39,366,656 | 39,354,368 |
| Import document | baseline | 21,745,664 | 54,714,368 | 56,074,240 | 56,209,408 |
| Import document | candidate | 21,745,664 | 54,853,632 | 56,025,088 | 56,156,160 |

At N3 the candidate retains 176,128 fewer bytes for the integer stream and 53,248
fewer bytes for the import stream. This process-exit sample does not observe the
instant between requests. The focused lifecycle pin supplies that boundary:
memo-reachable live request carriers remain zero while two immutable summaries and
one chain step are retained, and explicit session teardown reduces all three counts
to zero. General cache replacement, eager defaulting/open-goal behavior, and solver
claims outside this ordinary-return fence remain out of scope.

## Allocation census baseline: `check` of the compiler (#4027, #503 item 3, #2357)

Measured at base `614862503c4a781408a66ffd359d07549f64e1c1` with
`make alloc-census` (`test/alloc_census.sh`; report-only, always exits 0). The
census builds the CLI non-LTO (`MEDAKA_NO_LTO=1 medaka build --keep-ir`),
optimizes at `clang -O2`, classifies every `mdk_alloc`/`mdk_alloc_atomic` site
by pointer fate with `test/alloc_census/escape.py`, and counts allocations over
`check compiler/driver/medaka_cli.mdk`. Counts are of the `-O2` IR, so LLVM's own
deletions are already out. `escape.py` is a lower bound on "does not escape".

Instrumented stdout equals plain stdout byte for byte: **VALID**.

| Quantity | Value |
|---|---:|
| Total allocations (emitted sites + runtime callers) | 532.1 M |
| Emitted-site allocations (9,638 of 33,116 sites fired) | 432.7 M (10.99 GB) |
| Runtime (C) allocations | 99.4 M (4.15 GB) |
| GC total bytes (`GC_get_total_bytes`) | 20.56 GB |
| `perf stat` instructions, plain non-LTO `check` | 155,999,348,658 |

By escape class (share of all allocations):

| Class | Allocs | Share |
|---|---:|---:|
| RET (returned) | 164.8 M | 31.0% |
| STORE (stored into another cell) | 146.1 M | 27.5% |
| NOESC (stays local) | 87.5 M | 16.5% |
| CALLEE_ESC (callee keeps it) | 21.9 M | 4.1% |
| RET_LOCAL (returned, every caller keeps it local) | 8.8 M | 1.7% |
| UNKNOWN_CALL | 3.6 M | 0.7% |

Class x kind, top rows:

| Class x kind | Allocs | Share |
|---|---:|---:|
| RET adt/record | 124.7 M | 23.4% |
| NOESC tuple | 76.8 M | 14.4% |
| STORE closure | 64.7 M | 12.2% |
| STORE Cons | 44.0 M | 8.3% |
| STORE adt/record | 24.9 M | 4.7% |
| CALLEE_ESC closure | 17.1 M | 3.2% |

One site dominates NOESC: `impl Eq Token` (`mdk_impl_zZfrontend_2e_lexer_2e_Token_eq`)
allocates a 24-byte tuple 73.6 M times, 13.8% of all allocations, that never
leaves the function.

Append calls by runtime entry point, from emitted code: `mdk_string_append`
57.19 M, `mdk_list_append` 18.89 M, `mdk_append` 6.81 M. Top callers:

| Callers | Calls |
|---|---:|
| `mdk_string_append` in `frontend/parser.mdk` `expectGo` | 38.11 M |
| `mdk_list_append` in `List.andThen` lambda | 14.14 M |
| `mdk_string_append` in `types/registry.mdk` `tabKeyRender` | 4.78 M |
| `mdk_string_append` in `types/registry.mdk` `identKey` | 3.92 M |
| `mdk_string_append` in `types/registry.mdk` `regKeyRender` | 3.69 M |
| `mdk_append` in `frontend/resolve.mdk` `scanDecls` | 2.90 M |

Command: `make alloc-census` (about 4 minutes; set `CENSUS_WORK=<dir>` to keep
the artifacts, `CENSUS_REUSE=1` to skip the build on a rerun).

### Allocation census after sprint #4027 (allocate-what-it-keeps)

Same command and build mode as the baseline above, measured at sprint head
`fc4c08d28fdd539e1b76e5ab5f0ca73e62f531f0` (sprint slices plus main as of #4018).
Stdout comparison: **VALID**. The baseline predates #4030
(`parser: match Token constructors without the Eq dictionary`, a GC heap change and a
registry key change), which landed on main between the two measurements and is
included in the final column; the per-slice rows below isolate this sprint's own effect.

| Quantity | Baseline | Final |
|---|---:|---:|
| Total allocations | 532.1 M | 353.9 M |
| Emitted-site allocations | 432.7 M | 308.8 M |
| Runtime (C) allocations | 99.4 M | 45.0 M |
| GC total bytes | 20.56 GB | 13.74 GB |
| `mdk_string_append` calls (all callers) | 57.19 M | 6.83 M |
| `perf stat` instructions, plain non-LTO `check` | 155.999 G | 115.829 G |

By escape class, final (baseline in parentheses): STORE 131.4 M (146.1), RET 128.6 M (164.8),
CALLEE_ESC 19.8 M (21.9), NOESC 12.9 M (87.5), RET_LOCAL 12.5 M (8.8), UNKNOWN_CALL 3.6 M (3.6).
`expectGo` no longer appears among the string-append callers. `List.andThen` is still
14.19 M list appends (#4028).

Per slice (each measured on its own base, so the rows do not sum to the table above):

| Slice | Total allocations | `check` instructions |
|---|---|---|
| allocator attributes (`mdk_alloc`/`mdk_alloc_atomic` declared as LLVM allocators) | 532.1 M to 455.1 M | non-LTO 155.999 G to 142.245 G (-8.8%); production ThinLTO about -9.1% |
| lazy parse-failure rendering (`PErr` carries an unrendered failure) | 439.5 M to 411.0 M | ThinLTO 128.05 G to 120.18 G (-6.2%) |
| operator ladder as direct-style `binLevel` (30.1% of the parser's allocations) | 411.0 M to 353.0 M | ThinLTO 120.54 G to 109.12 G (-9.5%) |

The allocation pin (`test/diff_compiler_closure_alloc.sh`, `getsome`/`tupleloop`/`matchtuple`)
allocates 320 MB / 480 MB / 192 MB on the base emitter and 32 / 80 / 32 bytes with the attributes.
The comment at the top of `compiler/frontend/parser.mdk` that called direct-style parsing
"perf-neutral" did not hold on this head and was replaced.

## Harness defaults `GC_MARKERS=1` (#4088)

`test/run_gates.sh`, `test/preflight.sh`, `test/build_oracles.sh` export
`GC_MARKERS="${GC_MARKERS:-1}"`, and `medaka test` hands its concurrent children
`GC_MARKERS=1` when the caller has none set. Order: caller env > harness default >
runtime default. The runtime default is unchanged (interactive `check`: 25.3 CPU-s /
13.9 s wall with default markers vs 23.0 CPU-s / 23.0 s wall with one marker).

Measured 2026-10-12 (figures from #4088, not re-run in the PR) on `main` @ `d7e849f51`, quiet 12-core box, `run_gates.sh` at `JOBS=7`
(default markers → `GC_MARKERS=1`):

| Gate | CPU-s | wall |
|---|---|---|
| `diff_compiler_engines_part1` | 340 → 307 (−9.7%) | 56.2 → 56.4 s |
| `diff_compiler_dict_semantics` | 504 → 461 (−8.5%) | 67.9 → 61.6 s |

Negative result: parallel markers combined with `GC_ENABLE_INCREMENTAL` took 378 CPU-s
for one `check` (vs 23). Never combine them.

## Box-throughput census: CPU-seconds per agent workload, Boehm knob sweep (#503, #4093)

Measured 2026-10-12 at `d7e849f51` on the dedicated 12-core Debian box with no other
session active (load ~1.5). The question was throughput, not latency: how many
CPU-seconds each thing an agent does costs, since a saturated shared box gains
nothing from a job that finishes sooner by using more cores. CPU below is user+sys
from bash `time`; attribution is `perf record -e cpu-clock` following the workload's
process tree (no `-a`), read with `perf report --sort comm` / `--sort sym`. Repeated
`check` baselines differed by ~7% (22.3 vs 20.8 s), so ratios under that are not
established. Scripts: this session's `measure_{check,build,knobs,gates,gates_m1,gates_lto}.sh`;
the plan that consumes these numbers is EPIC #4093.

### Whole-compiler `check` (`check compiler/driver/medaka_cli.mdk`)

| Configuration | CPU-s | wall |
|---|---:|---:|
| `GC_MARKERS=1` | 23.0 | 23.0 s |
| default (12 marker threads) | 25.3 | 13.9 s |

Symbol shares at one marker: `GC_mark_from` 20.8%, `GC_header_cache_miss` 16.0%,
`GC_push_contents_hdr` 12.4%, `GC_reclaim_generic` 5.9%, `mdk_alloc` 4.1%; the largest
mutator symbol (`List.andThen`'s lambda) is 2.5%. **The collector is about 55% of
`check` CPU.** The 5.3-percentage-point figure recorded earlier in this file was an
instruction count; marking is memory-latency bound and `Ir` does not see it.

`GC_PRINT_STATS` series (heap minus freed): ~100 MB live at collection 11, 211 MB at
31, 690–820 MB at the 51st and last, i.e. roughly 4 KB retained per line of the
206k-line closure, re-marked ~10 GB cumulatively. Marking cost tracks the retained
set, not the allocation volume (#4090).

### Boehm knob sweep on the same workload (#503 items 1, 2, 4)

| Knob | CPU-s | collections | verdict |
|---|---:|---:|---|
| base (runtime's 128 MiB pre-expanded heap) | 22.3 / 20.8 | 52 | |
| `GC_INITIAL_HEAP_SIZE=1G` | 20.8 | 21 | same CPU with 40% of the collections; not a lever (agrees with the #2685 emitB sweep) |
| `GC_ENABLE_INCREMENTAL=1` | 26.9 | 133 | worse; pause-oriented |
| `GC_ENABLE_INCREMENTAL=1` + default markers | **378** | 132 | marker threads spin through every increment; never combine |

The free-space divisor is pinned to 1 by the runtime and was not swept. Item 3 (the
atomic census) is #4091. Verdict against `RUNTIME-DESIGN.md` §9: the trigger has not
fired (allocation reduction is still open in #4028/#4029/#4040; the typed/atomic rung
is unclimbed), and the collector's share is now quantified.

### Forced two-stage `make medaka`

67 s wall, 127 CPU-s: clang plus its ThinLTO worker threads 60.0%, `medaka_emitter`
plus its marker threads 37.2% (about half of that in Boehm symbols), `awk` 2.7%.
Stage A link 25 s (64 partitions), stage B link 10 s (109 partitions, cache-served).

### Two representative gates under `run_gates.sh` (JOBS=7)

| Gate | CPU-s / wall | `GC_MARKERS=1` | + `MEDAKA_NO_LTO=1` | + `MEDAKA_CLANG_OPT=-O1` |
|---|---|---|---|---|
| `diff_compiler_engines_part1` | 340 / 56.2 s | 307 / 56.4 s | 264 / 52.2 s | 251 / 49.6 s |
| `diff_compiler_dict_semantics` | 504 / 67.9 s | 461 / 61.6 s | | |

All runs PASS with unchanged verdicts. Engines gate by command: clang + `llvm-worker-*`
+ lld 37.4%, `medaka_emitter` 25.2%, `eval_autoprint_main` 23.5%, `GC-marker-*` threads
10.5%, `medaka` 2.4%. Dict gate: clang + LTO 46.7%, `medaka` 32.9%, emitter 13.0%,
markers 5.2%; 16.5% of its CPU is the kernel (page clearing and faults for each
spawned process's fresh heap, spinlocks, page-cache lookups) and ~3% is the dynamic
loader relocating `libLLVM.so` per clang spawn. Every CLI `medaka build` in a shell gate
is `BuildNormal` (`-O2` + ThinLTO, `build_cmd.mdk` `detectLto`); only `medaka test`
probes take the `-O0` no-LTO `BuildProbe` link.

CI ledger (`test/gate_cost_baseline.json`, generated 2026-10-12): 6,457 s over 165
gates; the top 20 gates are 67%; rows declaring `clang` in `toolchain` are ~46% of the
seconds; `pds/test/inlang_test_oracle` alone is 537 s, mostly the eval engine.

**Decisions:** harness-spawned medaka processes should run with `GC_MARKERS=1` (#4088,
−9–10% gate CPU at unchanged wall) and differential fixtures should link without ThinLTO
at `-O1` through a registry-declared link profile (#4089, a further −18% on the engines
gate). On the compiler side the lever is what `check` retains (#4090), then typed and
atomic allocation inside the existing `mdk_alloc` seam (#4091). The wall-time gate
speedups in #4002 and #4016 came from fan-out and moved no CPU. A custom collector is
not the first lever; #4061's prototype and the reasoning are summarised in #4093.

## Decoder hot-path shapes in the prelude codec (`ast_codec`, `sexp_value`)

Figures behind the shape comments in `compiler/frontend/ast_codec.mdk` and
`compiler/support/sexp_value.mdk`, measured as the share of the prelude's decode time:

| Shape | Cost |
|---|---|
| A top-level `Int` as a byte constant in the scanner (`sexp_value`) instead of a comparison | +21% |
| A top-level `Int` as a constructor tag read in a guard (`ast_codec`) instead of a call to a constant function | +45% |
| `readTagged` reached through two closures from `readExpr`/`readPat` | +10%; +2.8% with those two spelling the shell out |


## 2026-11-02 — interpreter performance for scripting

Workloads come from the agent-script survey in GitHub #4617, retained at
`/var/tmp/medaka-research/agent-scripts-survey-20261029/port_py/`. The baseline is
`8fa70f055ff1b2a310bb60ab8cbf5025f8cd3268`. The four runnable Python ports cover
literal editing, regex census, JSON reporting and TOML grouping. Ports 05–07
reach `runCommand`, which `run` currently refuses pending its security decision;
they are excluded from performance results. This is not a representative sample
of the full 19,391-script corpus requested by #4707.

The changes remove repeated interpreter work:

- Match list, tuple and constructor payload spines directly. Exact arity is
  already checked by `matchPats`; the preliminary length scans made recursive
  traversals with an `[]` clause quadratic in CPU while allocation stayed linear.
- Use the existing stdlib hash table for large, fixed frame indexes. Construction
  preserves first-entry precedence; lookups share the original mutable cells.
  The index is only read after construction and iteration still uses the cell list.
- Install constants through the same indexes, including local constructor cells
  and both module drivers. This removes the per-name `findCell` scan (#4653).
- Skip ordinary indexed frames when finding the reserved, unparseable file tag.
  Its synthetic scan frame and the save/restore behavior are unchanged.
- Bind plain variable parameters directly to cells in both closure representations,
  preserving one frame per parameter, partial application and wildcard frames.
- Apply a single argument directly when the head contains no application spine.
  General, wrapped and piped spines retain their flattening path and argument order.

Two isolated source trees and binaries were used for the final comparison; both
asserted `MEDAKA_STRICT=1`. Each tree's prelude interface files were primed with
its own compiler (`medaka interface write stdlib/core.mdk`). Timings below include
startup, use the minimum of three runs, and pin
`GC_INITIAL_HEAP_SIZE=2147483648`. Runs shared the host, so modest wall differences
are illustrative; instruction and allocation readings supply the stronger evidence.
All four ports exited successfully and their six outputs per port were identical.
The edited file from port 01 was also identical.

| Survey port | Before | After | Speedup |
|---|---:|---:|---:|
| 01, literal edit | 0.0823 s | 0.0849 s | effectively unchanged |
| 02, diagnostic-code regex census | 28.28 s | 21.96 s | 1.29x |
| 03, JSON report | 0.3230 s | 0.2650 s | 1.22x |
| 04, TOML gate grouping | 19.41 s | 13.17 s | 1.47x |

Peak RSS in these heap-pinned runs was about 78 MiB for the edit, 2.18 GiB for
regex and TOML, and 308 versus 297 MiB for JSON. The heap pin dominates the larger
RSS readings; they are not retained-memory measurements or evidence of a large
RSS improvement.

A 400-match, 9,600-character regex probe executes
`length (R.findAll (R.mustCompile "E[0-9]+") (repeat 400 "let foo = bar E1234 baz\n"))`.
Its whole-process Callgrind instructions fell from 5,247,351,534 to 4,496,858,883
(14.3%). Allocation snapshots bracketing `length (R.findAll re s)`, with subject
and compiled pattern prepared first, fell from 498,445,648 to 413,864,912 bytes
(17.0%); repeated runs gave identical allocation deltas. Its remaining allocation
is still large, about 395 MiB for 9.6 KB of text.

The enrolled `test/diff_compiler_eval_scaling.sh` arm measures inclusive
`eval.eval.matchPat` instructions in the plain/no-LTO `profile_eval_main` oracle,
over a generated list builder and counter with an assertion on the result.
Both interpreters execute the fixture; the shared matcher cost is aggregated.

| N | Before Ir | After Ir |
|---:|---:|---:|
| 4,000 | 695,103,199 | 18,158,138 |
| 8,000 | 2,734,193,839 | 36,336,168 |
| doubling ratio | 3.934 | 2.001 |

The arm rejects a ratio >=3.0. It passed on the changed oracle and failed on the
paired baseline with `empty-list pattern matching is superlinear`. Run it with:

```sh
FORCE=1 JOBS=1 sh test/build_oracles.sh --build-one profile_eval_main
EVAL_LISTMATCH_ONLY=1 sh test/diff_compiler_eval_scaling.sh
```

`EVAL_LISTMATCH_PROFILE` overrides the oracle for a baseline differential; pair it
with that tree's `MEDAKA` and `MEDAKA_ROOT`. The arm checks CLI freshness with
`MEDAKA_STRICT=1`, rejects locally stale oracle timestamps, and relies on the
content-hash artifact key in CI. It also rejects missing tools, missing/ambiguous
symbols, insufficient signal, unfinished interpreter stages and execution
failures; each measured subprocess has a 180-second ceiling. Missing-tool and
stale-oracle controls both exited 1. The no-LTO build avoids the documented
Valgrind 3.22 ThinLTO symbol-table hazard; this was reviewed independently.

An 8,000-string `list.reverse` probe fell from 87.46 to 12.54 ms (minimum of three),
and from 13,444,160 to 12,544,544 allocated bytes. The input is
`map intToString [1..=8000]`; snapshots bracket only `reverse xs`, and the result's
length is checked afterwards. The evaluator recursion limit is unchanged, so
#4655 is only partly addressed.

Constructor setup was independently profiled on a generated declaration with
4,000 nullary constructors and `main = println 1`. Before the change, `findCell`
alone consumed 38.2% of whole-process instructions. Total instructions fell from
1,485,661,788 to 683,421,043. Eval-stage allocation fell from 27.46 to 21.15 MiB.
The corresponding sampled eval time was 85.7 versus 20.2 ms; this is a single
illustrative timing, not a time budget.

The 10x-Python target is still missed. On the same inputs, Python minima over five
runs were 22.48 ms for the regex census and 39.17 ms for TOML grouping. Their 10x
budgets are about 225 and 392 ms; the changed interpreter remains about 98x and
34x above those budgets. Further local tuning is not a credible plan to close
that gap by itself.

The architectural follow-up should evaluate a bytecode interpreter with resolved
variable/call targets and a shared native-library calling convention, alongside
startup and interface-cache costs. GHCi's combination of bytecode for edited code
and native compiled libraries is a useful reference. A cached-native script path
also needs its clang miss cost weighed against the survey's roughly 1.9 runs per
script. This PR makes no execution-policy change and leaves #4707's broader
distribution/latency investigation open.

Raw local profiles, measurement scripts and outputs are under
`/tmp/medaka-interp-perf/`; they are scratch artifacts, not permanent evidence
dependencies. Semantic coverage includes exact arity, binding order, first-cell
installation, lexical shadows, reserved file lookup, curried frame addresses,
independent partial applications and refutable-parameter fallthrough. The existing
application-order fixture and runtime diagnostic gates cover evaluation order and
cross-module error attribution.


## 2026-11-08: linear type-syntax list traversals

`tc_mono.tyVarNames` and `tyAppSpine` copied the growing left application's
list at every node. Both are now O(nodes) time and allocation: the former
prepends occurrences onto a suffix, the latter collects arguments while walking
toward the head. Occurrence order, duplicates, wrappers and head identity are
preserved. No typechecking acceptance or inference policy changes.

A native probe constructed `fold (t i => TyApp t (TyVar (intToString i)))
(TyVar "head") [1..=n]` before taking allocation/time snapshots around
`tyVarNames t` and `tyAppSpine t`; both result lengths were printed afterwards.
Both binaries were built with the same unchanged emitter and default optimization.
Timing used `GC_INITIAL_HEAP_SIZE=2147483648`; these single illustrative samples
are not a timing budget or an end-to-end compiler speed claim.

| Arguments | Before bytes | After bytes | Before seconds | After seconds |
|---:|---:|---:|---:|---:|
| 1,000 | 40,269,344 | 65,536 | 0.02297 | 0.0000454 |
| 2,000 | 160,305,296 | 131,072 | 0.08647 | 0.0000387 |
| 4,000 | 640,557,568 | 258,048 | 0.32851 | 0.0000765 |

Whole-probe Callgrind Ir: 2,713,975,777 before, 6,765,301 after. The baseline
profile attributes approximately half the inclusive instructions to each helper;
recursive clone inclusive counts double-count recursion and are not percentages.
Raw probes and profiles are in `/tmp/medaka-algo-perf/` (temporary evidence).
The permanent `tc_mono_test.mdk` regression measures each helper separately at
256 and 1,024 arguments, allows 6x allocation plus 4 KiB for a 4x input, and
checks a positive signal. Restoring the baseline implementation makes it fail
(21,069,008 bytes versus an 8,538,976-byte envelope for variable collection).
The semantic regression still passes on the baseline. Existing type tests run
through Makefile directory discovery; no gate registration is needed.

Scope: this removes two algorithmic defects; typical source annotations have
short spines, so the synthetic win should not be extrapolated to normal builds.
The helpers are shared by both single-file and module checking routes. No graph
state, levels, diagnostics, or downstream acceptance boundary is modified.

Validation: the native sibling passes 16/16 tests and nine 100-case properties;
format/lint and `make check-self` pass. Strict compiler-source validation passes
CHECK over the CLI plus all 71 entries and ELABORATE over the CLI. Preflight
passes 27 gates, with import-order (300 s) and dictionary semantics (900 s)
timeouts under concurrent load; both pass on direct native reruns afterwards.
The source snapshot was regenerated, and the LEG A diff only adds the three
new private helper signatures. No full local suite was run.


## 2026-11-09: reuse binding analysis and recursive scopes

`tc_groups.letGroupComponents` filtered the entire block once per dependency
component. Independent bindings therefore required quadratic membership work.
One name-to-(source-position, binding) index now supplies duplicate detection,
the clause table and component reconstruction. Sorting each component by source
position preserves the old source order within mutually recursive groups;
Tarjan still determines the order between groups. Duplicate names still return
the original unsplit block.

A native probe compiled the old and new implementations into the same binary,
built independent zero-argument literal bindings before measurement, and read
each result's component count afterwards. The table uses the minimum of three
runs with `GC_INITIAL_HEAP_SIZE=2147483648`; allocations come from `allocBytes`.
This measures group formation, not end-to-end compiler speed.

| Bindings | Before bytes | After bytes | Before seconds | After seconds |
|---:|---:|---:|---:|---:|
| 256 | 1,507,232 | 1,412,976 | 0.001358 | 0.000884 |
| 1,024 | 7,499,392 | 6,942,144 | 0.013481 | 0.005925 |
| 4,096 | 36,465,136 | 33,429,248 | 0.133316 | 0.024828 |

An initial version built a separate index beside the old name and clause maps:
it improved time but increased allocation by about 14% at 4,096 bindings. Reusing
the index for all three consumers removes that regression. Raw measurements are
in `/tmp/medaka-consolidation-benchmark.txt` (temporary evidence).

The same change replaces the duplicate pattern-binder walks in `ast`, `tc_mono`
and `private_mangle` with `ast.patBoundNames`, keeping the public adapters, and
shares immutable extended scopes between a recursive binding's RHS and following
body in resolve and name mangling. No mutable type-state result is cached.

## 2026-11-09: linear monotype application spine collection

`repr.spineParts` recursively appended each argument to the already-collected
list. An arity-N application therefore copied N(N-1)/2 list cells. Walking
the left spine with a cons accumulator instead collects arguments in their
original order in O(N) time and allocation. Normalization still occurs at
each spine node, and argument nodes are returned untouched.

A native probe built `TApp` spines before measurement, then measured
`spineParts` and consumption of the result length with `allocBytes` and
`monotonicSec`. Both arms used the same emitter and default optimization;
timings below are the minimum of three runs with
`GC_INITIAL_HEAP_SIZE=2147483648`.

| Arguments | Before bytes | After bytes | Before seconds | After seconds |
|---:|---:|---:|---:|---:|
| 1,000 | 20,176,896 | 32,768 | 0.01003 | 0.0000177 |
| 2,000 | 80,142,592 | 61,440 | 0.03808 | 0.0000310 |
| 4,000 | 320,256,896 | 126,976 | 0.16555 | 0.0000641 |

Whole-probe Callgrind instruction counts fell from 1,068,312,877 to 9,824,852.
The profiles and compiled probes are temporary artifacts under
`/tmp/medaka-spine-{before,after}*`. These are isolated helper measurements;
ordinary programs have much shorter application spines, so this is not an
end-to-end compiler speed claim.

A second native probe compiled the original helper and the replacement into
one binary and invoked each 200,000 times per arity, consuming the returned
length each time. At arities 0/1/2/4, allocation per call was respectively
32/96/208/560 bytes before and 32/64/96/160 bytes after (rounded; the counter
reports GC allocation in blocks). Observed batch times were
6.88/10.56/28.77/61.36 ms before and 4.23/6.44/9.62/14.89 ms after. These
single timing samples are not a budget, but show no small-case regression;
the zero-argument case keeps the same allocation and each nonempty spine
allocates less. Source and binary: `/tmp/medaka-spine-small/`.

The sibling regression compares allocation at 256 and 1,024 arguments,
allowing 6x growth plus 4 KiB for 4x input. It failed on the old implementation
(21,059,744 bytes against an 8,640,832-byte envelope) and passes on the fix.
Behavior tests cover argument order, nested arguments, zero arguments and
normalization of links at the outer node, intermediate application and head,
while preserving linked argument nodes.

This is an implementation defect in a shared representation helper. Its
contract is decomposition of left-associated application; no language
semantics, inference rules, acceptance boundaries, context state or levels
change. A larger typechecker redesign is unnecessary: every existing caller
gets the corrected complexity through the same helper. The analogous syntax
helper `tc_mono.tyAppSpine` already uses an accumulator. No adjacent semantic
defect was found, and there are no newly accepted programs to exercise.

## 2026-11-09: four more linear collectors, with small-case checks

Four additional collectors copied growing lists at each enclosing node:

1. `tc_mono.monoUnboundIds` (and its equivalent `monoTyvarIds` API),
2. `tc_mono.monoVarCells`,
3. `tc_mono.monoIndexEffvarIds`,
4. `ast.patBoundNames`.

Each now threads an output suffix rather than appending subtree results.
Occurrences, including duplicates, remain in source order. The two identical
variable-ID APIs share the implementation; they count as one optimization.
Cells retain identity, qualifiers are transparent, and effect joins still go
through `rowFlat`. Pattern names still read only the first or-alternative and
include record puns and aliases. Only traversal and normalization order change:
siblings are read right-to-left to build the same left-to-right result. The
normalizers' only mutations are answer-preserving link compression.

The probe constructs left-associated `TApp` spines with variable/effect-row
leaves and nested `PTuple [previous, variable]` patterns before measurement.
It consumes the result length during the measured interval. Native binaries
before and after use the same compiler/emitter; time is min-of-three with
`GC_INITIAL_HEAP_SIZE=2147483648`. Numbers at 1,024 occurrences:

| Collector | Before bytes | After bytes | Before seconds | After seconds |
|---|---:|---:|---:|---:|
| Unbound variable IDs | 21,036,656 | 32,768 | 0.011417 | 0.00002091 |
| Variable IDs, second API | 21,036,464 | 32,768 | 0.011750 | 0.00001995 |
| Variable cells | 21,036,352 | 32,768 | 0.011920 | 0.00001843 |
| Effect index IDs | 21,269,824 | 262,144 | 0.012144 | 0.00012695 |
| Pattern names | 33,701,696 | 32,768 | 0.017421 | 0.00004318 |

At 256/512/1,024 occurrences, after-allocation is 8/16/32 KiB for
variable IDs, cells and names; effect IDs use 64/128/256 KiB. Baseline
allocation grows approximately fourfold at each doubling. Callgrind over
the entire fixed suite (small and large cases) drops from 6,367,524,087 to
2,953,119,486 instructions. Recursive clone inclusive counts in Callgrind
can exceed 100%; the program totals above do not double-count recursion.

The common-case screen runs 100,000 calls each at sizes 0/1/2/4/8, plus
bare leaves and a closed two-leaf arrow. Empty inputs allocate 0 bytes in
both versions. Bare variable and pattern leaves allocate 32 bytes in both;
an effect-row leaf allocates 256 bytes in both. Closed variable/cell walks
remain allocation-free; the closed effect-ID arrow retains its 64-byte
`rowFlat` cost. For two occurrences, variable IDs/cells go from 112 to 64
bytes, effect IDs from 560 to 512, and nested pattern names from 416 to 64.
Timings for bare leaves and closed arrows remain comparable or improve;
the sub-millisecond 100,000-call empty cases are too small to establish a
timing regression. No wall-clock ceilings are added.

Rejected draft: mutually dependent where-local workers allocated helper
closures on every call, adding 96 bytes for effect IDs and 112 bytes for
pattern names even on empty inputs. Moving those workers to private module
functions removes the regression. Permanent tests bound repeated empty/leaf
allocation as well as scaling, so this draft cannot return unnoticed.

Evidence: `/tmp/medaka-collectors/` contains the unchanged benchmark source,
the min-of-three driver, `before` and `final` native binaries, JSON samples
and Callgrind profiles. `after` and `after.json` retain the rejected draft.
These measurements establish helper complexity and small-case costs, not a
whole-compiler speedup. The sibling tests construct the same growing input
families, making the allocation measurements repeatable without the probes.

The four allocation regressions were observed failing on the old code:
variable IDs 21,028,480 > 8,470,048 bytes; cells 21,043,008 > 8,080,960;
effect IDs 21,299,936 > 8,562,880; pattern names 33,700,864 > 12,813,088.
Semantic checks passed before and after. The monotype sibling also checks
ten model properties with 100 cases each; the new AST sibling is explicitly
enrolled in `make test`.

Typechecker standing questions: these are implementation defects, not
architectural gaps or changes to formal typing rules. The desired behavior
is the existing structural projection, checked independently by the model
and explicit ordering/identity fixtures. Suffix collection is the shared
principle across the sites; adjacent identical ID APIs are consolidated
rather than repaired separately. No inference state, generalization,
diagnostic, acceptance boundary or downstream program behavior is widened.

Whole-compiler common-case cross-check: a standalone file importing
`list.sort`, folding tuple-pattern pairs and calling the result, checked with
fresh binaries in the original and modified worktrees. Callgrind records
390,298,137 instructions before and 389,453,729 after (0.22% fewer). Both use
`MEDAKA_STRICT=1` and a pinned 2 GiB GC heap. The native wall-clock samples
under simultaneous builds were noisier than this difference, so they do not
establish a speedup or a slowdown. This checks the ordinary front-end path,
including startup, rather than extrapolating from wide synthetic inputs.

## 2026-11-12: split programs against native, eval, whole-bytecode VM and Python (#4805, #5251)

Workloads are survey ports 02 (code-set diff against a markdown doc) and 04 (TOML grouping),
the `test/vm_split_fixtures/port_02` and `port_04` programs run with their `args`. Base
`85854969590fff44550a89ec412654344b2deb25`; one run per cell, wall seconds read from `date`
(10 ms resolution), box load average 2.4 to 3.2 (`uptime` at the start of each port).

- split: `MEDAKA_SPLIT_OPT=-O2 MEDAKA_SPLIT_KEEP=1 test/bin/vm_split_main with-prelude <entry> -- <args>`
  builds and keeps the scratch directory and prints the command; the table times that retained binary
  run directly. The native half is clang `-O2`; the entry module is bytecode.
- VM: `medaka run --engine vm <entry> <args>`, the whole program including the stdlib as one bytecode
  object; the time includes check and compile, and no flag separates them.
- eval: `medaka run <entry> <args>`. native: the `medaka build <entry>` binary. Python: the survey
  originals `orig_02.py` and `orig_04.py` under `/var/tmp/medaka-scratch/vm-survey-8pga6y73/`.

All five arms printed `expected.out` byte for byte.

| Port | split (-O2) | whole-bytecode VM | eval | native | Python | split / native |
|---|---:|---:|---:|---:|---:|---:|
| 02 | 0.04 | 4.49 | 20.48 | 0.03 | 0.03 | 1.3x |
| 04 | 0.07 | 2.72 | 11.55 | 0.10 | 0.07 | 0.7x |

Split meets "within 10x of native on the ports": 1.3x and 0.7x. Both runs are under 1 s, so there is
no time to attribute; the 0.7x is run-to-run noise at this resolution (native 0.10 s on port 04 is
slower than split 0.07 s), not a speedup.

## 2026-11-25: ports against one package, by phase (#4803, #4805)

Workloads are survey ports 02 and 04 (`test/vm_split_fixtures/port_02`, `port_04`, run with their `args`
made absolute). Base `c0ce64ca9e1ca80d35435f0ba98a3893ca487b96`, one machine, median of 3, every command run
under `nice`, box load average 3.3 to 6.8 (`uptime`), seconds. Every arm's stdout equalled `expected.out`
(asserted in the script) except Python, whose output was not compared.

- package: `test/bin/vm_split_main package <pkg.mdkp> <pkg.ll> <entry> -- <args>` against the package
  `test/bin/package_main <stdlib>/runtime.mdk <stdlib>/core.mdk <stdlib> <prefix>` wrote (7.4 s to build,
  10.5 MB `.ll`, 148 KB `.mdkp`), host built once at `-O0` beside the `.ll` (the first run of the command took 3.9 s in all; the table is warm).
  `total` is the unstraced wall of that command.
- whole-program VM: `medaka run --engine vm <entry> <args>` (the whole program including the stdlib as one
  bytecode object). `total` is its unstraced wall.
- native: `medaka build <entry> -o <bin>`, then `<bin> <args>`; `total` is build plus run.
- Python: the survey's Python originals of ports 02 and 04, run with `python3` (the repository has no Python
  sibling of the `port_*` fixtures).
- check: wall of `medaka check <entry>`, a separate process of its own startup and prelude load.
- No flag separates lower from emit in any arm, so they share one column. For package mode it is the
  time from the start of `vm_split_main` to the `execve` of the host, minus check; load+init is that
  `execve` to the program's first `openat` of its first argument file, and run is that `openat` to the end
  (`strace -f -ttt --seccomp-bpf -e trace=execve,openat,exit_group`). For the whole-program VM, lower, emit,
  load and init are one in-process phase: first `openat` of the argument file minus check. The `lower+emit`
  cells subtract two separately timed processes, so they carry the run-to-run spread of check (0.28 to 0.36 on
  port 02, 0.39 to 0.52 on port 04); the port 04 VM cell is inside that spread.

| Port | arm | check | lower+emit | load+init | run | total |
|---|---|---:|---:|---:|---:|---:|
| 02 | package (`-O0` host) | 0.29 | 0.63 | 0.005 | 0.10 | 0.89 |
| 02 | whole-program VM | 0.29 | 0.13 (with load+init) | | 3.92 | 4.33 |
| 02 | native | 0.29 | 2.56 (with clang) | | 0.03 | 2.88 |
| 02 | Python | | | | | 0.03 |
| 04 | package (`-O0` host) | 0.52 | 0.47 | 0.005 | 0.18 | 1.11 |
| 04 | whole-program VM | 0.52 | 0.02 (with load+init) | | 2.33 | 3.08 |
| 04 | native | 0.52 | 2.63 (with clang) | | 0.08 | 3.23 |
| 04 | Python | | | | | 0.04 |

`run` in package mode is 39x (port 02) and 13x (port 04) below the whole-program VM's, and `total` is 4.9x and
2.8x below it. Native is 3.2x (port 02) and 2.9x (port 04) above package mode in `total` only because `medaka
build` runs clang on every program; its `run` is 0.03 and 0.08. Against Python's whole command (0.03, 0.04) the
package command is 33x and 27x slower. Only the `-O0` host was measured; `MEDAKA_SPLIT_OPT=-O2` was not.

## 2026-11-26: ports through `medaka run --engine vm`, linked and closed, by phase (#4803, #4805)

Workloads are survey ports 02 and 04 (`test/vm_split_fixtures/port_02`, `port_04`, run with their `args` made
absolute), one tree at base `dd1eb3bc4988ddc709ac6a8c90cc64ae8aaf644f` (the slice's edits touch the test
gate and the harness's `runVmPackage` only; `medaka` does not read them), one machine, median of 3, every
command run under `nice`, `MEDAKA_STRICT=1`, box load average (`/proc/loadavg`, 1 minute) 3.37 to 5.60 over
the run (4.04 at the start, 4.89 before port 04), seconds. Every arm's stdout equalled `expected.out`, asserted on every
run of the unstraced and the straced repeat alike, except Python, whose output was not compared. The measuring
script is not kept in the tree.

- linked `run`: `MEDAKA_VM_LINK=require medaka run --engine vm <entry> <args>`, the program lowered against the
  package linked into `medaka` (`MEDAKA_VM_LINK_REPORT` read `path=linked linked=169 instances=15
  libraryFrames=0` for port 02 and `linked=194 instances=18 libraryFrames=0` for port 04, from the gate's
  fixtures).
- closed `run`: `MEDAKA_VM_LINK=closed medaka run --engine vm <entry> <args>`, the whole program including the
  stdlib as one bytecode object.
- eval: `medaka run <entry> <args>`.
- native: `medaka build <entry> -o <bin>`, then `<bin> <args>`; `total` is build plus the binary's unstraced wall.
- Python: the survey originals `orig_02.py` and `orig_04.py`, copied to a scratch directory and run with
  `python3` and the fixture's arguments.
- check: wall of `medaka check <entry>`, a separate process.
- Phases as in the section above (`strace -f -ttt --seccomp-bpf -e trace=execve,openat,exit_group`): the first
  `openat` of the first argument file marks the end of everything before the program runs, `exit_group` its end.
  For `run` in each of its arms, lower, emit, load and init are one in-process phase with no syscall of their own,
  so the `lower+emit` cell holds all of them (load+init is not separable by this method): the time to
  the first `openat` minus the separate `check`. The `lower+emit` cells therefore carry the spread of
  `check` (0.22 to 0.30 here). Native's `lower+emit` holds clang; its `load+init` is the binary's `execve`
  to the first `openat`. `total` is unstraced wall, except that native's is build plus run.

| Port | arm | check | lower+emit | load+init | run | total |
|---|---|---:|---:|---:|---:|---:|
| 02 | linked `run` | 0.22 | 0.17 (with load+init) | | 0.037 | 0.39 |
| 02 | closed `run` | 0.22 | 0.14 (with load+init) | | 3.68 | 3.97 |
| 02 | eval | 0.22 | | | 18.85 | 19.84 |
| 02 | native | 0.22 | 1.85 (with clang) | 0.002 | 0.025 | 2.10 |
| 02 | Python | | | | | 0.024 |
| 04 | linked `run` | 0.30 | 0.16 (with load+init) | | 0.061 | 0.51 |
| 04 | closed `run` | 0.30 | 0.12 (with load+init) | | 2.27 | 2.56 |
| 04 | eval | 0.30 | | | 10.84 | 10.53 |
| 04 | native | 0.30 | 2.35 (with clang) | 0.002 | 0.074 | 2.72 |
| 04 | Python | | | | | 0.042 |

The eval rows have no lower, emit, load or init phase: the first `openat` comes at 0.26 s (port 02) and 0.37 s
(port 04) after the process starts, check included. The eval `total` of port 04 (10.53) is below the sum of its
straced phases (0.37 + 10.84): the unstraced and the straced repeats are separate medians on a loaded box, and
eval is CPU-bound for 10 s, so the two differ by the box's load. The closed arm's `lower+emit` is smaller than
the linked arm's although the closed arm lowers the whole stdlib: the cells are differences of separately timed
processes (see the spread above), and the linked arm also reads and decodes the package's interface (8 to 16 ms in
the sprint's census) and hashes the stdlib sources (5 to 7 ms) in `run`'s process; this table does not attribute
the 0.03 s between them. Numbers only: no pass or fail against #4805's targets is claimed here.
