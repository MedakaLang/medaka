# The interpreter: a bytecode VM over the native runtime

**Status:** PROPOSED 2026-11-02; direction chosen by Val the same day (option C of the
2026-11-02 strategy discussion: a GHCi-model interpreter that shares the native runtime).
Epic #4811; milestones `Interp: V0` to `Interp: V6` are listed in §12 with their issues.
The decisions in §11 were run through the `decision-triage` skill on 2026-11-02; twelve
were adopted there (each row names the question that settled it) and one, D10, survived
the refined precedent question and was ruled by Val on 2026-11-03. She can overturn any
of them on the epic. Child issues cite this document's sections rather than restating them.

**Built as of 2026-11-11:** V0 except the tail-call guarantee (#4789), and V2. The VM runs
behind `medaka run --engine vm`; the default is still the tree-walker. §1.1 has the state
and the numbers, §12.1 the order of what remains.

Medaka's `medaka run` is a tree-walking interpreter over the elaborated AST. It is the
engine agents are meant to reach for instead of `python3` and `sh` (epic #4617), and it is
the engine behind the REPL. It is too slow for that job by two orders of magnitude, it
re-typechecks every stdlib module on every start, and the REPL on top of it is a toy. This
document says what replaces it, what the replacement shares with the native compiler, how
the work is cut into modules, and what each module is allowed to be.

## 1. The measurements

Taken 2026-11-02 at `053ea4f71` on the build box, on the survey's regex-census port
(`port_02`, 44 lines of Medaka, 24 lines of Python; `#4617`'s corpus). Minimum of three runs.

| engine | wall | what it says |
|---|---|---|
| Python original | 0.03 s | the target is "within 10x of this" |
| the `medaka build` binary | 0.04 s | native code already meets the target |
| `medaka run` | 27.8 s | eval 27.4 s, 30 GB allocated, 582M interpreter ops |
| `medaka build` itself | 2.2 to 2.7 s | typecheck+lower+emit 0.7 to 0.9 s for 32k lines of IR (the prelude is 88% of it), clang 1.2 to 1.4 s |
| `medaka run` startup for the port | 0.37 s | load 0.10 s, typecheck of the four stdlib imports 0.28 s |
| `medaka run` startup for hello | 0.06 s | |

PR #4758 (merged the same day) removed the interpreter's quadratic costs and wrote in its
own report that further local tuning is not a credible plan. The structural reasons, from
a census of `compiler/eval/eval.mdk`:

- Values are a boxed Medaka ADT (`Value`, `eval.mdk`): constructors are matched by string
  name, records are association lists, 64-bit integers are two halves. `fib 25` allocates
  2.4 KB per call.
- Application is unary: an n-argument call allocates n closures and n frames, and every
  top-level group is a runtime tag-dispatched candidate list (`VMulti`).
- Lookup is by name through a frame list. Lexical addressing exists in Core IR
  (`CVar _ Addr`, produced by `compiler/types/annotate.mdk`) and is dormant in both
  evaluators.
- Calls recurse on the host C stack with a 25,000-frame counter and no tail calls;
  `list.reverse` overflows at 16k elements (#4655), `fs.walkDir` at 25k entries.
- The stdlib runs interpreted too: regex, TOML, JSON and `Map` are pure Medaka, so the
  interpreter pays the interpretation tax twice where Python pays it once and runs C.
- Only `core.mdk` ships a checked interface (`stdlib/core.mdki`); every other stdlib
  module is re-typechecked per process (#4630).

Calibration from other systems: OCaml's ZINC bytecode runs about 5 to 7x slower than
`ocamlopt`, and on a text-parsing job sits about 2x behind CPython while native OCaml is
slightly ahead of it. Python's text speed is its C builtins. "Within 10x of Python"
therefore means OCaml-bytecode-class interpretation **plus native libraries**, which is
exactly the combination GHCi has: interpreted code for what you are editing, compiled
packages for everything else, one heap and one calling convention between them.

### 1.1 State at 2026-11-11

Taken at `b4822cf58` on the build box, one run each. `vm` is `medaka run --engine vm`,
`eval` is the default `medaka run`. Both survey ports print the same bytes on all four.

| check | target (§9) | vm | eval | native | Python |
|---|---|---|---|---|---|
| `port_02` (regex census) | about 0.3 s | 4.72 s | 22.40 s | 0.02 s | 0.03 s |
| `port_04` (TOML grouping) | about 0.4 s | 3.15 s | 13.25 s | 0.07 s | 0.05 s |
| startup with `regex`, `set` and `string` imported | under 0.1 s | 0.39 s | 0.29 s | | |
| `fib 35` | within 10x of native | 3.87 s | | 0.05 s | 0.99 s |
| `list.reverse` over 1,000,000 strings | completes | 1.43 s | depth error | | |
| 1,000,000-deep non-tail recursion | completes | 0.19 s | depth error | | |

The VM compiles the whole program, stdlib included, into one closed bytecode object
(`compiler/tools/vm_run.mdk`). It has no native stdlib to call yet, so the half of the
target that §1 calls "plus native libraries" is still missing. Two causes account for the
misses, and neither fixes the other:

- **The stdlib runs as bytecode.** About 4.3 s of `port_02`'s 4.72 s is the regex engine.
  Startup is slower than the tree-walker's because the VM also lowers and emits the
  stdlib's reachable closure on every run.
- **The dispatch loop is slow.** About 174 machine instructions per bytecode step
  (`archive/perf/2026-11-11-vm-scaling.msGIBD/REPORT.md`), which puts pure interpretation
  behind CPython on `fib` (#5208).

The engines differential agrees on 821 of 822 fixtures; the remaining row is the exec
policy (#4414). What the VM still refuses that the tree-walker accepts is listed in #5209.

### Dispatch measurement, 2026-11-30

Reusing the current frame on ordinary instructions, decoding operands directly
and writing pushed words once reduced the tail-recursion workload from 175 to
109 machine instructions per bytecode step. On the build box, linked VM
`fib 35` fell from 3.70 s to 2.98 s, about 63 times native. The ten-times-native
criterion for the default switch remains open. [Measurements and method](../../archive/perf/2026-11-30-vm-dispatch.03GJJk/REPORT.md)

A second measurement reduced the linked VM's `fib 35` time from 2.79 s to
2.58 s by reusing operand slots and inlining the push and budget checks. The
native control took 0.0449 s. [Measurements and method](../../archive/perf/2026-11-30-vm-operand-stack.i2dxx5j6/REPORT.md)

## 2. The decision

**`medaka run` becomes a bytecode VM that executes on the native value layout, in the
native heap, against the stdlib compiled to native code.** The existing tree-walker stays
as the pure, deterministic differential oracle it already is (`compiler/ARCHITECTURE.md`
§5, D1 of #4617) and leaves every production verb.

What is shared with the native compiler, and therefore not reimplemented:

| shared | where it is today |
|---|---|
| the tagged-word value layout, cell headers, strings, arrays, refs, closures, partial applications | `runtime/medaka_rt.c`, `compiler/backend/llvm_emit.mdk`; written down in `compiler/RUNTIME-DESIGN.md` §8 (drifted, see §4) |
| the C calling convention `i64 f(i64 …)` and the generic apply `__mdk_apply` | `runtime/medaka_rt.c` |
| Boehm GC, the 256 MB worker thread, the signal handlers, stdout | `runtime/medaka_rt.c` |
| the extern catalog and every `mdk_*` runtime function | `compiler/backend/extern_catalog.mdk`, `compiler/backend/llvm_preamble.mdk` |
| Core IR, the per-emission Plan, the validators | `compiler/ir/`, `compiler/backend/emit_plan.mdk`, `compiler/backend/core_validate.mdk` |
| the typechecker and its shipped interfaces | `compiler/types/`, `compiler/tools/interface_cmd.mdk` |

What is new: a third backend that emits bytecode from Core IR, a C dispatch loop and
linker under `runtime/`, the stdlib built as a package (interfaces plus native objects)
and linked into the `medaka` binary, and a REPL that is a session rather than a re-run.

## 3. The execution model

### 3.1 Bytecode objects

A **bytecode object** (BCO, GHC's term) is the unit the VM loads: one per user module. It
holds a constant pool, the code of every function in the module with variables resolved to
frame slots, and a reference table naming what the module needs from outside: native
symbols by their module-qualified name, runtime externs by catalog name, type ids and
constructor tags, and dictionaries. References are resolved once at load (§3.5); after
linking, a call to a native function is a direct C call and a constructor test is an
integer compare.

The BCO has a serialised form so that it can be cached on disk later (GHC added `.gbc`
bytecode objects in 2025 for exactly this). V2 to V5 keep BCOs in memory; the cache is a
V6 measurement, not a commitment (§11, D5).

#### BCO binary framing

`backend.bc_object` defines format version 4. The envelope is `MDKB`, followed by
little-endian u32 format, ISA and native-ABI versions, a length-prefixed UTF-8 module
identity, counted constant/reference/function/source-site tables, and an optional
initializer function index. Strings and code blobs have u32 byte lengths; table counts
and indices are u32. Variant tags are one byte. No process pointer is serialized.
Located source sites carry a UTF-8 filename and four u32 coordinates: start line,
start column, end line and end column. Lines are one-based, columns zero-based;
the end must not precede the start. Interning includes the complete range.

Numeric constants carry a representation kind and eight little-endian payload bytes.
These are source-value bits, not tagged runtime words: signed integers use two's
complement, and floats retain their exact IEEE bits, including signed zero and NaN
payloads. Text, Unicode scalar, boolean and unit constants have distinct variants.
Constructor constants index symbolic references. Switch constants contain ordered
constant-index/byte-target pairs and an explicit default byte target.

The unified reference table distinguishes local bytecode functions, native functions,
runtime extern catalog names, type and constructor identities, dictionary identities
with prerequisite references, dictionary definitions with ordered method-function,
super-dictionary and required-dictionary reference lists, and global definitions/imports. Imported identities are
module-qualified. Dictionary keys are canonical interface and instance identities,
not bare method names. Function records carry a name, argument-prefix size, local-slot
count, capture count and code bytes. Captures occupy a separate flat closure vector.
Source sites are either an explicit no-location variant or a UTF-8 file, one-based
line and zero-based column (the Core location convention). Synthetic traps index a
no-location row. Method slots follow the canonical interface layout; dictionary
definitions retain slot and witness partitions so VM-defined impls can be linked.
Format 2 adds dictionary templates (reference tag 9): canonical interface and instance
keys, ordered closed method-function references, and u32 super/require witness counts.
Templates describe construction layouts, not completed dictionary witnesses; they cannot
appear as prerequisite references in a static dictionary definition. The linker must
check their method order and partition sizes against the canonical interface layout.
Format 3 adds local type definitions (reference tag 10): module identity, type
name and the u32 type ID assigned by the validated emission identity plan. IDs
must be positive and below the reserved runtime namespace. Definitions cannot
reassign runtime types, and aliases must agree on both identity and constructor
layout. No loader-local allocator supplies these IDs. Imported type identities
remain symbolic; eventual cross-object linking must validate all embedded IDs
against the same package/program plan before sharing native-layout values.

The codec validates framing, tags, UTF-8, scalar spelling, frame-prefix shape and
complete consumption. Counts are bounded by the remaining input before list creation.
It preserves ISA/ABI identities for the consumer to check. It does **not** certify
executability: instruction decoding, table bounds and kinds, numeric representation
ranges, per-function switch destinations, control-flow stack consistency and linker
identity resolution belong to subsequent consumers. A pooled switch must be validated
against every function that uses it. Format changes require a version change.

### 3.2 The machine

A **stack machine** over tagged words, the shape of GHC's `interpretBCO` and OCaml's ZAM.
A register VM executes fewer instructions but needs register allocation in the emitter;
it is declined for the first version and can be revisited with numbers (§11, D4).

- **Frames** live on a VM-owned stack registered with the collector, not on the C stack.
  A VM-to-VM call pushes a frame without C recursion. Every call Core IR marks as a tail
  call (`CallSite`'s tail flag, `compiler/ir/core_ir.mdk`) replaces the frame, so
  `list.reverse` over a million elements and `walkDir` over any tree run in constant
  stack. The native backend uses `tailcc` and `musttail` for exact boxed calls;
  runtime apply slow paths and representation-changing calls remain under #4789.
- **Calls** follow Core IR's `CallMode`: `CallExact` to a known function is a direct call
  (native symbol or BCO function); `CallPartial` builds the runtime's partial-application
  cell; `CallOver` saturates then applies; `CallDynamic` goes through `__mdk_apply`. The
  PAP layout and `__mdk_apply` are the runtime's, unchanged, so a partial application
  built by native code can be completed by the VM and vice versa.
- **Pattern matching** executes Core IR's decision trees (`CDecision`, `CTree`): a switch
  on the cell header, tuple and cons tests, literal compares. Leaves bind by slot.
- **Primitives** (`CBinPrim`, `CUnOp`) and the 38 catalog rows the LLVM backend emits
  inline (`Inline` in `extern_catalog.mdk`: `Ref`, `setRef`, the integer width
  conversions, the u64 bit operations, `arrayGetUnsafe`, `stringLength` and the rest)
  are opcodes. Overflow, division and bounds checks call the same C helpers the native
  code calls, so a trap message and exit code are identical on both engines.
- **Everything else** (176 `CSymbol` rows) is a C call to the `mdk_*` function the
  preamble declares, through a generated extern table (§3.5). Float math takes raw
  doubles behind an i64 wrapper exactly as the LLVM backend does.
- **Panics** print and exit as today; there is no unwinding on either engine.
- **Async** imposes nothing: the scheduler is pure Medaka over a `poll` extern
  (`docs/design/ASYNC-RUNTIME-DESIGN.md` R1), so the VM only needs closures and externs.

### 3.2.1 Instruction encoding

`compiler/backend/bc_isa.mdk` owns the initial instruction table and renders
`runtime/vm/opcodes.h`. This defines the wire format and stack effects; execution
belongs to the later VM loop. The format has its own version, independent of the
native closure ABI. Changing an existing ordinal or its operand interpretation
requires changing that version.

An instruction is one opcode byte followed by zero or more unsigned, four-byte,
little-endian operands. Each row names the operand kinds. Slot, function, global,
extern, constant and site operands index their respective BCO tables; a constant
can hold a full-width integer, float, string, constructor header or switch table.
Counts and field ordinals are also u32. Primitive representation operands use the
generated `MDK_BC_KIND_*` enumeration. No host pointer occurs in an instruction.

Branch targets are absolute byte offsets at instruction starts. The encoder and
decoder reject unknown opcodes, wrong operand counts, out-of-range operands,
truncated operands and targets outside that set (including the end of the stream).
BCO validation must additionally check table indices, switch-table targets, slot
bounds, operation/representation compatibility and control-flow stack heights.
The byte decoder alone does not certify an executable object.

`backend.bc_asm` assembles a function from instruction templates and integer
labels. Branch operands require a `LabelTarget`; other operands require an
`Immediate` in their existing index or count space. Two passes establish byte
offsets and resolve forward/backward branches and switch templates. Duplicate,
missing and referenced end-of-stream labels are rejected. Switch constants
retain template order, allowing the emitter to reserve pool indices before
assembly. Label maps avoid rescanning the instruction stream for each branch.

`backend.bc_extern` derives the VM runtime-extern lowering view from the native
catalog and the ISA's inline-extern keys. Native inline rows require exactly one
opcode; C-symbol rows retain the native symbol as an ABI fact. Missing,
duplicate and orphan inline mappings fail catalog construction. Native
unavailable or placeholder bindings remain explicit refusals. This view does
not inherit eval's deliberate lack of native facilities, advertise a running
VM, or enable foreign externs. `EXTERN_CALL` continues to name the catalog key;
typed runtime adapters must implement the C invocation and its source-site ABI.

ISA version 2 adds `LOAD_CAPTURE` at ordinal 96. Its operand indexes the
function's capture vector, independently of local frame slots.
ISA version 3 adds `MAKE_DICT` (97), `NULL_DICT` (98), and `DICT_SLOT` (99). `MAKE_DICT` takes a
dictionary-template reference and a count equal to its super plus require counts.
It consumes witnesses in source push order (supers, then requires), inserts the
template's closed method closures between those partitions, and pushes the dictionary.
The native layout is `[hashName(instanceKey) | supers | methods | requires]`; the
canonical keys, rather than the hash alone, identify its meaning. Allocation must
check byte-size arithmetic and keep all witnesses and method closures rooted.
`NULL_DICT` pushes raw word zero for an absent witness, distinct from tagged Unit
or Int zero. It does not implement method dispatch for an unknown receiver route.
`DICT_SLOT` consumes a receiver and takes a header-relative field index. It must
check raw zero before reading the method closure, using `mdk_dispatch_no_impl`
(`E-DISPATCH-NO-IMPL`, no source location) for null, as native dispatch does.
Generic `FIELD_GET` remains the operation for non-null dictionary projections.
These instructions specify construction; the VM executor and linker must implement
the layout and native closure adapters before objects can execute.

ISA version 4 adds `APPEND_SEQUENCE` (100), consuming two values and producing
one. It selects String concatenation or persistent List concatenation after
checking that both operands have matching representations. List spines must be
finite and well formed; the result copies the left spine and shares the right.
The existing `APPEND` retains its explicit String representation operand.

`backend.bc_validate.validateObject` checks decoded BCOs before linking:
symbolic reference kinds, scalar ranges, frame and capture bounds, closed method
references, call arities, supported primitive representations, unique switch
constructor identities, and instruction-aligned branch and switch destinations.
Reachable paths must agree on operand-stack height; returns and tail transfers
consume the entire stack. Shared switch tables are checked once per function
and propagate distinct successors once at a consistent height. Across an object,
switch-edge visits are limited to eight times the sum of code bytes, constant
and function counts, and switch-arm counts (plus one). Objects exceeding this
work limit receive a validation fault instead of unbounded graph expansion.
Faults identify the
function and byte offset, or a metadata table index with function index -1.
This validates structure and stack heights, not value-flow types or the existence
of external symbols; resolving imported identities remains the linker's job.

`backend.bc_emit.emitObject` emits the initial single-module function subset:
literals, lexical reads, pattern lets, recursive variable lets and local groups, conditionals,
tuples/lists/arrays, nested closures, direct/dynamic applications, sequential
blocks, scalar primitives with known representations, local data constructors
and record operations, parameter patterns, multiple function clauses and Core
decision trees for body-level matches. Each
top-level frame tree has its own identity scope; argument-prefix slots are copied
to the frame's lexical binder slots, and capture construction preserves the
frame planner's raw captured values. Literal pools retain numeric representation
and exact float bits. The emitter accepts a `VmBackend` plan and an explicit
manifest requirement, runs the shared Core/Plan gateway, and validates the final
BCO before returning it. No partial object escapes an unsupported construct.

The current subset emits one module without imported symbols. Ordinary functions
and nullary values have closed bytecode bodies. Non-main values additionally have
global-cell references; reads load the cells, including when the stored value is
a closure. A separate, closed nullary initializer calls each value body and fills
its cell in the global initialization plan's order. It returns Unit and never
executes or substitutes the source `main`. Value-free modules have no initializer.
Missing, duplicate or foreign-module initialization rows are refused.

Cross-module owners, residual record patterns, unresolved receiver dispatch,
standalone method shadows without interface slots, and primitives without representation evidence
remain unsupported. `VmBackend` is an internal lowering target, with no CLI target
profile or execution route yet.

Dictionary emission uses the Plan's coalesced implementation groups and canonical
method tables. Closed slot wrappers receive the selecting dictionary, method-context
witnesses and value arguments. Supplied implementations load their required witness
prefix after the receiver's supers and method slots; inherited defaults receive the
receiver itself. Wrapper arity follows the implementation's actual clause parameters,
including eta-short bodies that return functions. Default receiver projections skip
method slots when reaching an instance requirement.

`RKey` routes build templates with supers before requirements; given routes use the
frame planner's local/captured reads. Static method receivers use Core's explicit
prerequisite evidence, not the potentially different list nested in their dispatch
route. Method applications and constrained-function applications evaluate value
arguments into temporary slots before one dynamic call with all dictionary and value
arguments. A bare method or constrained function applies just its dictionary prefix,
producing a partial application or a value according to the actual target arity.
Unknown receiver dispatch and scalar representation routes used as witnesses remain
explicit refusals. The construction and slot-read instructions still require the VM
executor's allocation, rooting and runtime-error implementation.

Runtime extern emission consumes the validated requirement rows. The six nullary
runtime constants emit value opcodes; callable externs use shared closed wrappers.
Inline wrappers use ISA metadata for stack consumption and operands. C-backed
wrappers name the runtime catalog key in `EXTERN_CALL`, retaining every lowered
Core argument, including trailing file grants. Site-bearing instructions use the
synthetic site because Core applications have no location. Fallthrough wrappers
trap with an empty operand stack after the caller evaluates the Unit argument.
Foreign bindings and unavailable runtime entries remain explicit refusals.

Constructor references use the Plan's owner, ordinal and arity facts, together
with the declaration's constructor origin. Local module origins must agree with
the owner prefix; single-program origins use the caller's explicit module name.
Missing or foreign origins are refused. Type and constructor references follow
the initial function-reference prefix. First-class constructors create a shared
bytecode wrapper on demand; unused declarations add no wrapper code. Runtime Option, Result and Ordering constructors reserve symbolic `core` type
and constructor references on demand, shared by allocation and pattern tests.
The linker must resolve these canonical identities to the reserved runtime tags.
Declared constructor ownership takes precedence over a runtime-name fallback.
Bool remains immediate; first-class `Cons` uses a closed wrapper around `CONS`,
and `Nil` uses `NIL`. Tuple expressions keep their dedicated representation.

Pattern emission saves each input in a frame slot and checks its shape before
reading fields. Tuple, list, literal, constructor, alias and alternative patterns
share the frame planner's binder slots. Failed parameter patterns continue at
the next clause; exhausted clauses trap with `MATCH_FAIL`, and refuted lets use
`LET_REFUTED`. These traps currently carry the synthetic source site. Recursive
non-variable patterns and unstamped record patterns remain unsupported.
Range patterns compare the saved value against an inclusive lower bound and an
inclusive or exclusive upper bound. Int and Char bounds retain their scalar
comparison kind; byte bounds arrive already erased to Int by Core lowering.
No bound arithmetic is needed, including for reversed ranges or extreme values.

Guarded function clauses carry an immutable next-clause target through the Core
guard-chain forms. The compiler's bare fallthrough marker branches there; the last
clause ends in `MATCH_FAIL`. The expression context tracks pending operands so
a fallthrough inside a call argument or recursive initializer discards them before
entering the next clause. Ordinary decision-tree misses remain traps. Nested
functions and group value initializers have independent continuation scopes, so
a local failure cannot resume an enclosing function's clause chain.

Range expressions evaluate their bounds once in source order. Lists build backward
and stop before decrementing the lower endpoint; exclusive empty ranges branch
before adjusting the upper bound. Arrays use checked length arithmetic and fill
one allocation through catalog-validated `arrayMake`/`arraySetUnsafe` operations.
The storage size `(length + 1) * 8` must fit a tagged Int before allocation, so
this bytecode lowering rejects lengths above `2^59 - 2` without calling C.
Reference reads consume the shared Core form for `!r` and `r.value` with `CELL_GET`.

Recursive local bindings allocate every shared cell before running an initializer.
`CELL_NEW` creates a cell holding Unit (native tagged word `1`); `CELL_SET`
consumes a cell followed by its new value and produces no value. Group members
are installed in Core order, with nullary single-clause values evaluated eagerly.
Closures capture the cells themselves, and reads dereference their current contents.

Ordered `CMatch` arms use a linear guard chain through the same arm emitter;
the subject is saved once and alternative arms retain their shared body labels.

Decision-tree emission follows Core's column order: a successful head test
prepends the extracted fields, a default drops the focus column, and guard
failure resumes with the same columns. Each arm body is emitted once and
shared by its alternative leaves. Pattern guards use the planned guard slots.
Decision failures preserve `NoArm` versus `LetRefuted` and their source sites.

Record operations consume stamped field ordinals. Functional updates save the
base and replacement values in temporary frame slots, then construct one new
record, loading unchanged fields from the saved base. This avoids copying the
record once per replacement.
Variant updates check the constructor only after replacement evaluation, so a
wrong variant does not suppress replacement effects. Ref reads remain separate
and unsupported; they are never interpreted as ordinary record fields.

Primitive lowering uses explicit scalar tags or matching literal heads; an empty
tag never defaults to Int. Int arithmetic checks overflow and zero divisors;
fixed-width arithmetic wraps, with checked division/remainder; Float operations
retain IEEE behavior. Checked binary instructions carry interned source sites.
Unary Core nodes have no location, so their checked operations use the synthetic
site. String append is supported; list append is refused. Sequential blocks drop
intermediate expressions, preserve lexical shadowing, and return Unit after a
final binding. Recursive block lets and refutable patterns remain unsupported.

Stack operands are evaluated and pushed left to right. Rows record consumption
and production separately. `Counted i base` consumes the count in operand `i`
plus `base`: indirect calls consume the closure below their arguments, whereas
known-function calls name the function in an operand. Ordinary calls produce one
word on return; tail transfers and returns terminate the current frame. Partial
and over-application counts describe supplied arguments, with function arity
coming from the function table. Dynamic tail application must replace the frame
even when it encounters a PAP or over-application.

Tests consume one subject and produce a Boolean; a conditional branch consumes
that Boolean. A header switch consumes its subject and dispatches through its
constant-pool table. The emitter retains any subject needed for field extraction
in a slot. `FIELD_UPDATE` copies a cell with one field replaced;
`VARIANT_CHECK` preserves its subject after checking the expected header, before
updates. `MATCH_FAIL` and `LET_REFUTED` carry distinct trap meanings. Checked
arithmetic rows carry a source-site index; their VM implementation must preserve
the native overflow and division checks. `ARRAY_MAKE_WITH` has a two-word input
and one-word result but requires a resumable callback continuation, not a C loop
that recursively invokes the VM.

### 3.3 Closures: the GHCi rule

The native ABI v4 closure cell is
`[arity | native entry | vector entry | captures…]`. Native exact calls use the
individual-word `tailcc` entry only when the physical arity matches and the entry
is nonzero; otherwise they use the C entry `word entry(word closure, const word
*arguments)` through generic application. The vector entry only borrows its
argument vector. The runtime has no fixed application arity limit;
`MDK_MAX_ARITY` sizes a temporary buffer, not a supported-arity range.

A VM closure has a zero native entry, a validating vector entry, and its owning
program reference in the capture area. Native PAP forwarders, method slots and
array callbacks obey the same guarded contract. ABI versioning rejects old
native consumers whose exact-call paths unconditionally load the native entry.

Native-to-VM callbacks run VM tail recursion on the explicit VM stack. Private
native bridge closures now retain the same zero-entry ABI prefix, with a public
vector that drains execution to a language value. Their trusted raw entry returns
an explicitly tagged value or an owned argument-vector transfer. The VM dispatch
loop handles that transfer without recursive C entry, preserving PAPs and surplus
arguments. The private bridge currently requires the same program owner.

Nested synchronous VM entries share the outer instruction deadline and account
for suspended ancestor stacks when enforcing word/frame limits. A synchronous callback with work remaining in its native caller retains a C
frame, unless it is a leaf (`runtime/vm/leaf.h`), which runs without an execution. The package export table links functions by module, name and physical
arity. A function can supply its ordinary closure and a raw entry for VM calls.
The compiler emits both for functions whose clauses return a supported value or
tail-call a pattern-bound function, including after evaluating another
callback as an argument. Calls through the ordinary closure use the same
language value from either engine. The VM reuses its frame for the final
callback and preserves its application site for diagnostics. A compiled method
can publish a raw entry alongside its ordinary slot closure. Forwarders such
as `flatMap` transfer to the slot selected by the supplied dictionary, so a
bytecode implementation and an inherited native method both see the receiver
and witnesses chosen by dispatch. A lifted lambda with variable parameters
can receive a raw companion when a tail path calls one of these package
functions at its full arity. The image registers the two code addresses.
The ordinary and VM entries share one body that reads the actual closure's
captures. A nested lambda is emitted once even when both entry points reach
it. Remaining
cross-engine tail-call obligations are tracked by MedakaLang/medaka#4789.

Native objects built for VM interoperation register compiler-described static
cells at process startup. VM immutable reads accept their exact bases and checked
storage bounds; mutable cells and private VM metadata require managed heap
storage. Registered code and data remain live until process exit. Ordinary native
emission leaves registration disabled so unused constants and functions remain
eligible for dead-code removal.

### 3.4 Dictionaries, globals and types across the boundary

Three ABI facts are per-program today and must become per-package for interpreted code
and precompiled code to share them. Each is a fact with one producer (law A4).

1. **Type ids and trap files** are planned by `compiler/backend/package_identity.mdk`.
   Package assignments and their high-water marks are preserved in versioned package ABI
   metadata; consuming programs allocate their own identities above those marks. The
   codec in `compiler/backend/package_identity_sexp.mdk` checks the fingerprint, format,
   ABI version, digest and identity ranges before returning a package. Native cell headers
   use `typeId << 32 | ordinal`; WasmGC uses named types and ordinal discriminants instead.
   Both targets use the planned file table for trap sites. V1 owns automatic package
   construction and loading and will compose this metadata with the semantic interface.
2. **Dictionaries** are instance witnesses, `[hash(instance key) | supers… | requires…]`,
   and a method call through a runtime dictionary is an if-chain over the whole
   program's impl table (`mdk.dispatch.*` in `llvm_emit.mdk`). Precompiled stdlib code
   cannot dispatch to a user impl that way. The dictionary becomes a **method table**:
   `[hdr | supers… | method entries… | requires…]`, a method call through a dictionary
   loads a slot and calls it. Supers come first because the typechecker mints super
   projections by index without naming the root interface, and an inherited default reads
   its `requires` by index; this is the GHC class-dictionary order. The VM builds such a table for a user impl with VM closures
   in its slots, and native `show`, `compare` or `fold` on a user type works unchanged.
   The static case (a known instance) stays a direct call to `mdk.impl.*`, so native
   code loses nothing; the if-chain dispatchers are deleted. Precedent: GHC dictionary
   records, Swift witness tables, rustc vtables; `project_backend_dispatch_strategy`
   already anticipated the witness table at module boundaries.
3. **Globals** were initialised in `@mdk_program_main`'s prologue (eager) or by a
   forcer with a state byte (lazy, black-holed, E-CYCLIC-VALUE on re-entry). Under L1
   (§10, ruled by Val 2026-11-03, landed in interp-v0-5-strict-init) every top-level
   value initialises strictly in dependency order and is pure at initialisation, so the
   forcer, the state byte and the runtime trap are gone: a package module gets one initialiser that runs its values in
   dependency order at load (OCaml module initialisation), a program's modules run theirs
   in import order, and the VM's user globals are plain cells the module initialiser
   fills. the typechecker carries each module's initialisation order
   (`DeclFacts.factInitOrder`), and a value cycle is a static error at the declaration. The work lands in two sprints: v0-4 writes
   the static rules (I1 to I5 in `docs/spec/language-design.md`: the purity and
   value-cycle rejections in `check`), and v0-5 changes the engines to initialise
   strictly and deletes the forcer and the trap.

### 3.5 Linking

The `medaka` binary links the whole stdlib as native code (every module, no dead-code
elimination, exported symbols) together with two generated tables: the package symbol
table (module-qualified name to address, emitted by the package build) and the extern
table (catalog name to `mdk_*` address and arity, generated from the preamble rows that
already declare every runtime function). The loader resolves a BCO's reference table
against the two, resolves type ids against the package's interface, and refuses with a
located error on anything unresolved. Precedent: OCaml's primitive table
(`caml_builtin_cprim`), GHC's RTS linker symbol tables.

Static linking is proposed over a shared library (§11, D6): one artifact, no `dlopen`,
one answer on Linux and macOS, and the binary's existing source fingerprint already
guards staleness (`[B-STALENESS]`).

### 3.6 What `medaka run` does, after

1. Load the entry and its imports; stdlib modules load their interface files, not their
   source (§5).
2. Typecheck the user modules only; stdlib facts come from the interfaces.
3. Lower the user modules to Core IR; validate; build the Plan.
4. Emit one BCO per user module; link against the package; execute `main`.

Expected cost for the regex port: steps 1 to 4 well under 0.1 s, execution within 10x of
native on interpretation-bound code and at native speed inside the regex engine, which
is what the target needs.

The linked `--engine vm` path serves fresh stdlib module interfaces, typechecks and
lowers user modules, and links the resulting object against the native package. A
missing or stale interface makes the affected module and its dependents typecheck
from source. The closed path and `--json` use the full drive. With the served drive,
the `startup4` probe typechecks one module, compared with thirteen when interfaces are
disabled. Plain runs read the stdlib source bytes to check their identities and load
verified located declarations from the module’s `.mdkd` before import resolution. On
`startup4` both engines parse one module with those files present and twelve without them. When an interface
supplies the types for a module, the linker uses the declarations stamped by the
same typecheck drive so that qualified constructors keep their resolved identities.

The native package records the SHA-256 of each stdlib source, including `core`
and `runtime`. When the startup fingerprint confirms the whole source tree matches
the binary, the linker checks the texts the loader consumed against those rows.
An unstamped binary, an unverified or changed tree, or disabled interfaces use the
full stdlib fingerprint. The bytecode object carries the interface digest verified
during package decoding.

On the Linux build box, whole-process user instructions for linked VM hello
fell from 567 million on GitLab main `b4b25b593` to 333 million at `cce4e4e2e`. The four-import
probe fell from 3,208 million to 1,381 million, with 12 modules typechecked on
the baseline and one on the served drive. Each figure is the minimum of three
fresh `perf stat -e instructions:u` processes with `MEDAKA_VM_LINK=require`.
After integrating the resolver at `5d1dc16fd`, the same probes measured 334
million and 1,383 million instructions. Each printed `hi`, typechecked one
module and lowered only user code.

Plain eval `run` reads the marked stdlib trees and their evidence from each
`.mdke`, bound to the exact companion `.mdki`. The reader relocates each module's
evidence block and binder ordinals before the graph's final elaboration.
Plain native `build` reads the same files in its emitter child using the compiler
identity passed by the parent. The four-import plain `check`, `run` and `build`
each parse and typecheck only the entry module. Native test probes also load
verified syntax for their imports. The test supervisor reports damaged files
once and chooses source fallback or strict refusal. The parent of a plain multi-module test reads the files once. A
sibling's subject is checked from source so its private bindings are available.
When interpreter doctests add examples to the entry, both elaborations share
the relocated stdlib trees and the first drive's source-import recordings.
The 100 ms startup target remains open in MedakaLang/medaka#4792 for a program's
first run. Later runs of the same program meet it through the run cache (§3.7).

### 3.7 The run cache

A plain `medaka run` on the VM keeps the object step 4 produced, and the next run of
the same program executes it after step 1 alone (`compiler/tools/run_cache.mdk`,
D5). The loader still runs, so module resolution is always the live one: a file that
appears earlier on a search root, a dependency or root changed in `medaka.toml` or
an edited import is seen because the modules the loader returns differ.

An entry is found by a SHA-256 over every input the object and the warnings printed
before the program starts are a function of:

- the binary: its build fingerprint and its file's path, size and modification time;
- the flags before the entry, the entry path, the stdlib directory and the search
  roots;
- the prelude texts and, for each module the loader returned, its id, path and source
  digest;
- the loader's verdicts on those modules: trusted roots, trust classes, stdlib
  ownership and test siblings;
- `MEDAKA_VM_LINK` and whether interface files are disabled.

The program's own arguments are not part of the key. An entry is two files under
`run/` in the cache directory: the object's bytes, and a header carrying the entry
function's index, the object's SHA-256 and the warnings. Each is written beside its
target and renamed into place, so a concurrent run reads a whole entry or none. A
damaged entry reads as none and is replaced. The directory holds 512 programs; past
that the older half is removed.

A hit prints the kept warnings and then loads the object. The order matters: loading
evaluates the program's top-level values, and one that traps ends the run.

Runs that produce something an entry does not hold bypass the cache in both
directions: `--json`, `MEDAKA_PERF`, `MEDAKA_STAGE_COUNTS`, `MEDAKA_VM_LINK_REPORT`, a
selected target profile, a probe build, a program read from standard input, and any
run that reported a stale interface file. `MEDAKA_NO_RUN_CACHE=1` turns it off;
`make` and `test/run_gates.sh` export it so that a test or gate always prepares the
program it runs.

## 4. The ABI is a contract (V0)

The census found the ABI described in three places that disagree with the code:
`compiler/RUNTIME-DESIGN.md` §8 says the closure header is never inspected (it holds the
arity and `__mdk_apply` reads it); the emitter's comments name symbol families that were
renamed; there is no ABI version and no test that cross-checks the preamble's prototypes
against the C definitions. A second implementation of the layout cannot be built on that.

V0 therefore produces, before any VM code:

- one C header holding the layout: tags, header formulas, closure and PAP shapes, the
  reserved type ids, `MDK_MAX_ARITY`, an ABI version constant, with the static asserts
  the runtime already has moved next to the definitions. The runtime and the VM include
  it; the emitter's preamble renders from the same facts.
- a conformance test that the preamble rows and the C definitions agree on name, arity
  and float-unboxing, generated from one source the way `types/runtime_abi.mdk` already
  generates the Medaka-level extern shapes.
- the three per-package facts of §3.4 as Plan facts with validators, landed in both
  physical backends (they are twin facts; the wasm backend transcribes the same ids and
  method tables).
- `RUNTIME-DESIGN.md` §8 re-derived from the header, and the drifted comments fixed.

The dictionary change (§3.4 item 2) is the largest piece of V0 and is sequenced first
because V1's package and V3's interop both depend on it.

## 5. The stdlib is a package (V1)

Playbook decision D6 (`compiler/ARCHITECTURE-PLAYBOOK.md` §9) already accepts "one
interface file per stdlib module beside the sources, `core.mdk` first", OCaml's `.cmi`
form, and D7 keys each on the target profile's IO join. Only `core` has landed. What
Phase 3 ruled out (C3b-2) was a persisted store for user modules and a `medaka test`
hand-off; it did not touch D6. V1 completes D6 and adds the native half:

- `medaka interface write` generalised from the prelude's two-text key to a per-module
  key (module source, its imports' interface digests, compiler fingerprint, IO join),
  content-addressed per D7. The evidence-lineage normalisation #4284 names is a
  prerequisite, since a stdlib module's elaborated trees carry evidence rows.
- the loader prefers an interface whose key matches and parses the source otherwise, for
  every verb, so `check` and `build` gain the same startup as `run`.
- a **package emission mode** in the LLVM backend: every stdlib module, no DCE, exported
  linkage for module-qualified functions, impl methods, globals and forcers, a per-module
  initialiser, the symbol table of §3.5, type ids from the package range. It generalises
  and then retires the prelude-only `--emit-prelude-obj` halves (`emitHalf` in
  `compiler/entries/llvm_emit_modules_main.mdk`).
- `make medaka` builds the package and links it into the binary. `medaka build` for user
  programs keeps whole-program emission by default: the prelude-object measurements
  (`build_cmd.mdk`, dispatch +70%, intsum +300% without LTO) say separate objects cost
  native code real speed, and nothing here changes that choice.

The interface half of V1 is worth landing on its own: it removes the 0.3 s re-typecheck
from every verb. The native half is sequenced after the boundary work of V3 and the link
into `medaka` lands with the `run` change that uses it (§12.1): a package nothing can
call adds clang time and binary size to every build.

## 6. Module layout

Val's standing rule for this work: no god module, interfaces decided before code, every
module with its own tests. The table follows the Phase 4 form (`feedback_phase4_six_principles`):
one responsibility per row, a precedent per row, a stated size budget (law A8: 3,000 code
lines, header reason above), and a test sibling per module (`[P-TEST-SIBLING]`).
Planned files are named without extensions; they do not exist yet.

### 6.1 Compiler side (Medaka)

| module | layer | owns | may import | precedent | tests |
|---|---|---|---|---|---|
| `backend/bc_isa` | backend, leaf | the instruction set as data: opcode rows (name, ordinal, operand shape, stack effect); renders the generated C opcode header | `support/` | OCaml `bytecomp/instruct.ml` + generated `instruct.h`; GHC `GHC.ByteCode.Instr` | ordinals unique, encoding round-trips, header text equals the checked-in file |
| `backend/bc_frames` | backend | resolves the final Core tree into local/capture/global reads, frame slots and flat closure captures | `ir/core_ir`, `ir/core_walk`, stdlib collections | GHC `StgToByteCode`'s `BCEnv`; OCaml `bytegen` stack discipline | nested lets, shadowing, transitive captures, recursive cells, guards and shared or-pattern bodies |
| `backend/bc_emit` | backend | Core IR + Plan to instructions: expressions, calls by `CallMode`, decision trees, prims, extern references | `bc_isa`, `bc_frames`, `bc_object`, `ir/`, `emit_plan`, `extern_catalog` | GHC `GHC.StgToByteCode`; OCaml `bytegen.ml` | per-construct emission goldens; every `CExpr` arm covered (`[T-GLOBAL-TABLE]`) |
| `backend/bc_emit_data` | backend | local type/constructor references and callable constructor wrappers | `bc_emit_state`, `bc_object`, `bc_asm`, constructor and symbol-origin facts | ordinary bytecode closure entries | origin consistency, constructor identity, wrapper sharing, update effect order |
| `backend/bc_emit_pattern` | backend | pattern tests, binder stores and alternative branches | `bc_emit_state`, frame slots and pattern identities | no execution dependency | shape-before-field reads, alternative binders, clause fallthrough |
| `backend/bc_emit_match` | backend | Core decision columns, guards and shared arm bodies | `bc_emit_pattern`, frame slots, Core trees | callback to framed expression emission | nested fallback columns, alternative body sharing, failure sites |
| `backend/bc_emit_range` | backend | list and array range construction loops | `bc_emit_state`, extern catalog/ABI | no execution dependency | empty and reversed ranges, endpoint arithmetic, single bound evaluation |
| `backend/bc_emit_trmc` | backend | list destination loops for shared TRMC verdicts | framed lexical reads, `trmc_analysis`, pattern and decision emission | ordinary expression callback; private runtime list builder | dictionary forwarding, argument staging, shadowed self names, constant stack |
| `backend/bc_emit_dicts` | backend | framed witness routes, constrained functions and method values | `bc_emit_state`, `bc_frames`, Core evidence | native dictionary partitions | explicit prerequisites, forwarded captures, receiver projections |
| `backend/bc_emit_impls` | backend | coalesced implementation frames, slot wrappers and dictionary templates | `bc_emit_state`, `bc_frames`, `emit_plan`, Core | canonical method table plan | context/require partitions, inherited receivers, eta-short arities |
| `backend/bc_emit_bindings` | backend | recursive cell allocation and local group installation | frame slots, Core binding order, emitter state | callbacks to value and closure emission | all cells before initialization, eager order, shared captures |
| `backend/bc_emit_globals` | backend | local global cells and the module initializer | `global_plan`, emitter state, BCO assembly | closed initializer body | planned order, value reads, dynamic global closures, main separation |
| `backend/bc_emit_extern` | backend | runtime constant values and closed extern wrappers | validated requirements, `bc_extern`, ISA and emitter state | runtime catalog identities for typed VM adapters | lowered grant arities, constants vs Unit calls, trap stack shape, aliases |
| `backend/bc_emit_prim` | backend | scalar representation evidence and primitive instruction selection | `bc_isa`, `bc_emit_state`, `ir/core_ir`, `frontend/ast` | typed scalar instruction selection | checked/wrapping/Float distinctions; unknown representations rejected |
| `backend/bc_emit_state` | backend | scoped function indices, literal interning and per-function instruction buffers | `bc_frames`, `bc_object`, `bc_asm`, `frontend/ast` | constant pools and closure-conversion environments | cross-function frame identities, capture forwarding, exact literal representations |
| `backend/bc_object` | backend, leaf | the BCO: constant pool, code, reference table; encode and decode | `support/` | GHC `GHC.ByteCode.Asm`/`Types`; OCaml `emitcode.ml` | round-trip, malformed input refused with a located fault |
| `backend/bc_asm` | backend | resolves function-local labels and switch destinations to encoded byte offsets | `bc_isa`, `bc_object` | GHC `GHC.ByteCode.Asm`; OCaml `emitcode.ml` | forward/backward branches, switch relocation, malformed labels and operand kinds |
| `backend/bc_validate` | backend | validates decoded object metadata, instruction operands and control-flow stack heights before linking | `bc_object`, `bc_isa`, `runtime_layout` | bytecode verification | malformed objects rejected; shared switch tables remain bounded |
| `backend/native_call_plan` | backend | admitted leaf call conversions shared by LLVM and VM | extern catalog, callable shapes, C ABI prototypes | typed call plan | duplicate identities, source/C type and arity disagreements rejected |
| `backend/bc_extern_table` | backend | generated typed C adapters for the VM | native call plan | generated runtime table | byte-for-byte drift test and native/VM execution controls |
| `backend/bc_extern` | backend | derives VM runtime-extern lowering from native catalog facts and inline opcode keys | `extern_catalog`, `bc_isa` | typed primitive dispatch tables | missing, duplicate and orphan opcode mappings rejected; native-only facilities retained |
| `backend/package_plan` | backend | the package facts: export set, symbol-table rows, type-id and site ranges, module initialisation order; a Plan extension, one producer | `ir/`, `emit_plan`, `global_plan` | rustc crate metadata; OCaml `.cmx` export info | ranges disjoint, exports closed over references |
| `backend/emit_plan`, `core_validate`, `extern_catalog`, `emit_target` | backend | existing; gain a `vm` backend constructor, a `vm` catalog column and the package facts | unchanged | — | existing siblings extended |
| `backend/llvm_emit`, `wasm_emit` | backend | existing; transcribe method-table dictionaries, stable ids, package linkage and initialisers | unchanged | — | existing gates; `twins.golden` may only fall |
| `tools/run_cmd` | tools | the `run` verb's pipeline: load, check, lower, emit BCOs, link, execute; today's 270 lines of `runRunCmd` leave `driver/medaka_cli.mdk` | `driver/`, `backend/bc_*`, the VM externs | `lint_cmd`, `gate_cmd` (the de-grab-bag shape) | engine selection, refusal paths, exit codes |
| `tools/engine_table` | tools | existing; gains the `vm` row | unchanged | — | existing sibling |
| `tools/repl_session` | tools | the session as a value: ordered input modules, bindings, `it`, redefinition rules (§8) | `driver/`, `backend/bc_*` | GHCi `GHC.Runtime.Eval`; Scala's per-line wrapper objects | shadowing, instance redefinition refused, `it` |
| `tools/repl` | tools | commands, prompt, multi-line reading, rendering; rewritten over `repl_session` | `repl_session` | GHCi `GHCi.UI` | command parsing, the six open REPL issues as pinned cases |
| `entries/vm_main`, `entries/vm_modules_main` | entries | thin probes: argv, one pipeline call, print | — | the `eval_*_main` probes | driven by the gates |

`bc_frames.layoutFunction` plans one coalesced function's clauses after Core
optimization. Its result owns the annotated tree that bytecode emission consumes;
the input Core is unchanged. Existing `Addr` values are deliberately ignored:
typed lowering emits `AGlobal` for local reads too, and inlining/lifting changes
scope without recomputing frontend addresses. The dormant evaluator address path
therefore stays separate until the evaluator replacement.

Every clause shares an incoming-argument prefix, including wildcard and structured
parameters. A variable parameter reads its incoming slot directly, including
under a type annotation. A structured parameter inspects that same incoming
word and places its bound components in local slots after the prefix.
[Bytecode step and stack measurements](../../archive/perf/2026-11-30-vm-parameter-slots.qm6gkeyi/REPORT.md)
Function identities are relative to one `layoutFunction` result. Capture identity
is the owning function and local slot, not a spelling or a possibly synthetic
`BinderId`. A child that reads a grandparent binding causes intermediate closures
to forward it. Recursive lets and every let-group binding use shared cells;
closures capture those cells, while reads dereference them. Nullary single-clause
group values remain eager initializers in the enclosing frame.

Node children have explicit structural roles. A consumer walks those children and
their attached reads/binders, rather than independently walking the source tree
and trying to align a second traversal. Pattern alternatives reuse their owner's
pattern and guard slots by name, and the shared body is represented once. A
statement assignment creates a subsequent lexical binding, preserving captures
made before it. The pass reuses `core_walk.patBinders` for pattern-name semantics;
dictionary routes contribute lexical reads through `core_ir.givenNames`.

`bc_emit` is the module most likely to grow. Its named split points, to be taken before it
crosses the A8 line: decision-tree emission to `bc_emit_match`, dictionary and impl
emission to `bc_emit_dicts`. An unexplained append past the line is a review finding.

### 6.2 Runtime side (C)

`runtime/medaka_rt.c` is one 4,600-line file. The VM does not join it. A `runtime/vm/`
directory, each file under about 1,500 lines, with the shared layout header above both:

| file | owns | precedent |
|---|---|---|
| `runtime/medaka_abi` (header) | the value layout, tags, closure and PAP shapes, reserved ids, ABI version; included by the runtime, the VM and the conformance test | GHC `rts/include/rts/storage/Closures.h` |
| `runtime/vm/opcodes` (generated header) | the opcode numbering, rendered by `bc_isa`; checked in with a drift test | OCaml's generated `instruct.h` |
| `runtime/vm/interp` | the dispatch loop (computed goto), the primitive opcodes, trap calls | OCaml's `interp.c`; GHC `rts/Interpreter.c` |
| `runtime/vm/stack` | the VM stack: allocation, growth, collector registration, frame layout | GHC's STG stack chunks |
| `runtime/vm/link` | BCO loading, reference resolution against the symbol and extern tables, type-id binding, load-time refusal | OCaml `fix_code.c`; GHC `rts/Linker.c` |
| `runtime/vm/enter` | the per-arity entry stubs that make a VM closure a native closure; VM global cells and their forcers | GHC `stg_BCO` entry; OCaml `caml_callback` |
| `runtime/vm/externs_table` (generated) | typed C adapters from `native_call_plan`, checked against catalog names, source arities and preamble prototypes | OCaml `caml_builtin_cprim` |

The VM talks to the compiler through two internal externs (load a linked program from a
BCO set, run `main`), declared like the other internal-only externs and refused outside
the compiler. Nothing in `runtime/vm/` includes the compiler, and nothing in the compiler
includes C.

### 6.3 Laws this layout satisfies

- **A1 layering:** `bc_*` and `package_plan` sit in `backend/`, importing `ir/` and
  `support/`; `run_cmd` and the REPL sit in `tools/`; the driver gains a route and
  loses an implementation. The `eval -> driver` and `ir -> eval` edges are untouched.
- **A2 output is a value:** a BCO is a value; the package plan is a value; the VM reads
  them and writes nothing back.
- **A4 one fact, one producer:** type ids, site ranges, method-table layouts and export
  sets are Plan facts with validators; three backends transcribe them.
- **A7 compute once:** interfaces per stdlib module close the "prelude ships pre-checked"
  exception for the rest of the library.
- **A8 modules are concerns:** every row above is one responsibility with a budget;
  `llvm_emit.mdk` grows only by transcription of new Plan facts, with the reason stated
  in each PR.
- **A9 goldens:** each new leaf gets a closure golden; the `vm` catalog column gets the
  same gate test as the others.
- **A10 documentation:** `runtime/` gets a directory map; this document moves to
  `archive/design/` when its status becomes IMPLEMENTED.

## 7. Engines, gates and the oracle

After V4 there are four engines:

| engine | runs | role |
|---|---|---|
| `eval` (tree-walker) | gates only, behind `--engine eval` | the pure deterministic oracle; frozen; `externBindings` canned by design |
| `vm` | `run`, `repl`, `test --engines vm` | the production interpreter; binds the native extern catalog |
| `native` | `build`, `test` default | unchanged |
| `wasm` | playground, `build --target wasm` | unchanged |

- The engines differential (`test/lib_engines_differential.sh`) gains the `vm` arm: eval,
  vm, native and wasm must agree on every fixture corpus. During V2 and V3 the arm runs
  on the corpora the VM can execute and the rest is a named gap, never a silent skip
  (`[L-PHANTOM-SKIP]`).
- `compiler/tools/engine_table.mdk` and the capability matrix gain the `vm` column. The
  30 externs `run` refuses today (`refusedOnRun`: `runCommand`, the `net*` family,
  `assertSnapshot`, `fetchText`) are a **policy** list, not an engine gap, once the VM
  binds the native catalog. The posture is unchanged by this design: the same set stays
  refused until #4414 rules the exec gate, and the refusal message says "refused by
  policy" rather than "the engine lacks it". Widening silently would be a severity
  increase (`[W-QUIETER]`).
  `medaka run --policy <file>` is the gate's opt-in form (`compiler/tools/run_policy.mdk`):
  the file's `[agent.capabilities]` must admit the manifest of `main`, or the run is
  refused before evaluation (`T-RUN-POLICY`), and under an admitting policy the VM
  starts `runCommand` and `runCommandBatch`. Without a policy the set is refused as
  before. A REPL session takes no policy and links the standard library's callers
  natively, so the runtime withholds a subprocess, a socket and the stdio channel from
  a session's inputs at the point of acquisition (`mdk_session_withheld`).
- The interpreter-specific gates (`diff_compiler_eval_scaling.sh`, the `eval_*` fixture
  corpora, `profile_eval_main`) keep running on `eval`; `vm` gets its own scaling arm
  with a recursion-depth shape, which #1033 notes no arm has today.

## 8. The REPL (V5)

Today's REPL (`compiler/tools/repl.mdk`) re-runs resolve, typecheck and eval over the
prelude plus every accumulated declaration on every line, classifies input by a token
heuristic, cannot import, cannot load a file, and has six open issues (#4320, #4425,
#4198, #4400, #4424, #4737). It is replaced, not patched.

- **A session is a sequence of modules.** Each input becomes a module that imports every
  earlier one (Scala's wrapper-object model, which gives predictable redefinition: a new
  `x` shadows the old, closures built earlier keep the old, and a redefinition of a type
  or an instance that a live binding depends on is refused with the dependent named, as
  GHCi refuses by reloading). Values live in the VM heap across inputs.
- **Typechecking is incremental** through the driver's memoised entries (A7): only the new
  module is checked; the stdlib comes from interfaces.
- **`it`** binds the last expression's value; `:type`, `:info`, `:browse` read the
  session's published schemes; `:load` loads a module graph (user modules as BCOs, stdlib
  native) and `:reload` re-checks by fingerprint and relinks.
- **Agents are the first users.** A machine-readable session protocol (one input, one
  JSON reply) sits beside the human prompt, and `medaka mcp` exposes it as a session
  tool. Line editing and history for humans are a separate, later item (§11, D8).

`medaka repl` runs as such a session on the VM (`compiler/tools/repl_vm.mdk`,
`repl_session.mdk`, `repl_compile.mdk`; `compileSessionObject` in `vm_run.mdk`), against the
stdlib package linked into the binary; `medaka repl --engine eval` keeps the tree-evaluator
loop of `repl.mdk` described above. Each input is compiled as an object of its own and loaded
into one runtime session. A runtime error is the failing input's error and the session goes on
(`mdk_recover_enter`/`mdk_recover_leave`). Types, interfaces and instances an input declares
serve the later inputs, an `impl` may be an input of its own, and a type declared again leaves
the earlier type's values working. Stdlib imports work at the prompt, and a module of the
working directory's project is compiled from source as a session input of its own. SIGINT
stops a running input at its next step deadline as the abort `interrupted`, which the recover
scope takes like any other (`mdk_vm_interrupt_arm` in `runtime/vm/budget.c`); an input held in
native code is not stopped until it returns to bytecode and reaches a deadline there, and a
second signal before then ends the process. The rest of this section is not built: a module file edited after
its import is read again only by `:reset` and a second import (there is no `:load` or
`:reload`), and the session has no `:info`, no JSON protocol and no `medaka mcp` tool.

## 9. Acceptance

V4 is met when, on the build box:

| check | target |
|---|---|
| survey ports `port_02` (regex census) and `port_04` (TOML grouping) on `run` | within 10x of Python (about 0.3 s and 0.4 s), output byte-identical |
| `run` startup, the four-import probe of #4630 | under 0.1 s |
| `list.reverse` over 1,000,000 strings; `fs.walkDir` over 100,000 entries on `run` | completes; #4655 and #1033 close |
| `fib 25` on `run` | within 10x of native |
| engines differential | eval, vm, native, wasm agree on every corpus |
| [Performance report](../../archive/perf/README.md) | an independent dated report with the method and results, as #4758's historical measurement |

The December 2 linked VM ran the regex census in 164 ms (7.24× Python) and the
TOML grouping in 193 ms (5.39× Python). It reversed a million strings and walked
100,000 files. Four-import startup took 162 ms and `fib 25` took 61 ms (16.9×
native). Both still exceeded their targets in that acceptance run.
[Measurements and reproduction commands](../../archive/perf/2026-12-02-default-run-acceptance.cnRuXc8n/REPORT.md).

Subsequent dispatch work reduced median `fib 35` from 975 to 796 ms. In that
paired comparison `fib 0` took 64 ms and `fib 25` took 70 ms. Most elapsed
time on the smaller Fibonacci command came before the recursive workload.
[Dispatch measurements](../../archive/perf/2026-12-02-vm-decoded-unary-calls.1oqp4bg_/REPORT.md).

With ordinary and interface callback transfers integrated, bare `medaka run`
selected the linked VM for all six acceptance programs. Four-import startup
took 156 ms and `fib 25` took 70 ms (25.3× native). Both survey scripts and
both large inputs passed.
[Packaged rehearsal and collector controls](../../archive/perf/2026-12-02-default-run-callbacks.B5igCO/REPORT.md).

The rehearsal with captured callbacks and project imports also ran the million-byte
fallback parser and a grouped SQLite query with bare `medaka run`. Startup and Fibonacci
still exceeded their targets in the release archive. With shared Core validation and resolved
native frames, those two probes took 154 ms and 67 ms (22.8× native). The archive also
passed the SQL parser corpus, gzip decompression and a self-hosted typechecker example.
[Application checks and release timings](../../archive/perf/2026-12-02-default-run-applications.dLrtyh/REPORT.md).

Resolving exact native calls at bytecode load time nearly halved the elapsed time for a 256 KiB checksum on two CPUs. The release rehearsal still took 159 ms for four-import startup and 69 ms for Fibonacci 25 (17.3× native). [Checksum comparison](../../archive/perf/2026-12-02-prelinked-native-calls.reysi9oy/REPORT.md) · [Release measurements](../../archive/perf/2026-12-02-default-run-applications.dLrtyh/REPORT.md#release-archive-with-native-calls-resolved-at-load-time).

A prepared bytecode object ran the four-import probe in 10–11 ms and a Fibonacci 25
variant in 17 ms in fresh processes. These timings exclude validating a reusable source
cache entry. [Source and prepared-object comparison](../../archive/perf/2026-12-02-prebuilt-vm-startup.w8dsac9x/REPORT.md).

A native prototype validated the installed package, interface files, source graph, execution options and bytecode before replay in one fresh process. Four-import startup took 19.5–23.1 ms on repeat and 285–376 ms for the first preparation and execution. The release rehearsal still misses both first-use budgets. A subsequent prototype records the compiler's actual reads and publishes the bytecode before executing the already prepared program. The four-import probe took 193–211 ms on first use and 32 ms on repeat. Changes between compilation and publication invalidated the entry.
[Input validation, first-use measurements and reproduction](../../archive/perf/2026-12-03-observed-bytecode-inputs.9zhYM4wP/REPORT.md).
[Installed-input validation](../../archive/perf/2026-12-02-vm-repeat-source-validation.TCLvw8Ib/REPORT.md) · [Native replay and first-use measurements](../../archive/perf/2026-12-02-validated-vm-replay.KO5AQFTP/REPORT.md).

The first-use body-omission experiment saved 18–25 ms on four-import startup and exposed two cases that require live library bodies. With only the installed prelude prepared in advance, the four-import program still took 127–137 ms from entry into the run driver. [First-use measurements and correctness controls](../../archive/perf/2026-12-03-first-use-library-bodies.Kay2oOap/REPORT.md).

V5 is met when every scenario in the six open REPL issues passes as a pinned test and an
agent can drive a session through `medaka mcp`.

## 10. Language changes this design asks for

Val ruled on 2026-11-02 that language-level changes are on the table for this work. Four
are worth taking because each removes a place where `run` and `build` would otherwise
behave differently, and one is a rule to keep rather than a change to make. Each was a
decision in §11 (D10 to D13); each changes `docs/spec/` and is filed as its own issue.

- **L1. Top-level values initialise strictly, in dependency order, and are pure at
  initialisation** (ruled by Val 2026-11-03, D10 option C; landed in
  interp-v0-5-strict-init: eval, native and wasm all initialise strictly, `E-CYCLIC-VALUE` is
  retired, and the forcer, the state byte and `VThunk` for top-level values are gone). Before it
  a top-level nullary binding was lazy (the 2026-06-10 ruling): a thunk in `eval`, a forcer with
  a state byte natively, black-holed, with E-CYCLIC-VALUE as a runtime trap, and an effectful
  binding such as `greeting = println "side"` typechecked and ran on first use. Under L1 the
  order is the semantics (OCaml's module initialisation, computed by `global_plan.mdk`'s
  SCC order rather than textual order, so declarations stay order-independent), a value
  cycle is a located static error, an effectful top-level binding is a located static
  error (Rust's rule for a `static`), and the forcer, the state byte, `VThunk` and the
  runtime trap all go on every engine. An explicit lazy cell in the stdlib (Rust's
  LazyLock, OCaml's `Lazy.t`) is added when a real program asks for one; it is additive.
  The decision was reopened under the `decision-triage` skill's refined precedent
  question: Haskell's lazy CAFs are a known retention leak, OCaml's strict order is
  unregretted, Rust forbids runtime work in statics and makes laziness explicit; the
  deciding fact was V1, whose precompiled stdlib cannot drop an unreferenced global, so
  laziness was the only zero-startup-cost design and L1 pays that cost only where chosen.
  #4787 carries it, with the spec rule and the migration census.
- **L2. Proper tail calls are a language guarantee.** The VM replaces its current
  frame on every Core-marked tail call (§3.2). Native ABI v3 uses `tailcc` and
  `musttail` for exact boxed calls, including differing arities and closure/dictionary
  forwarding. A tail call that saturates a partial application of a runtime-selected
  native function can also jump to its registered tail adapter. The engine
  boundaries and pending representation conversions are recorded in
  [the native space laws](../spec/EMITTER-SEMANTICS.md#6-space-and-tail-call-laws).
  The cross-engine guarantee remains tracked by MedakaLang/medaka#4789.
- **L3. A session module may shadow an import.** The REPL's "each input is a module that
  imports every earlier one" needs a definition in input N to shadow the same name
  imported from input N-1, which the selective-import shadow rule (#4624) refuses in an
  ordinary module. Either a REPL-only relaxation (GHCi's model) or a language rule that
  a local definition shadows an imported one with a warning. The recommendation is the
  REPL-only relaxation, so no ordinary module's meaning changes.
- **L4. Every method site is routed; the runtime never dispatches on an argument's tag.**
  `RNone` routes dispatch at run time on the cell header ("a pinned refining
  optimisation until its owning evidence work replaces it", `ARCHITECTURE.md` §5). Stable
  type ids keep it working across the package boundary, so this design does not need
  it gone; but with every site routed, a dictionary is the only dispatch mechanism in
  all four engines and the header carries no semantic weight at all. This is
  typechecker-owned work (`project_backend_dispatch_strategy`) and can land any time.
- **L5. The rule to keep: nothing in the language needs whole-program knowledge.** The
  census found no feature whose meaning depends on seeing the whole program (dictionary
  passing, not monomorphisation; coherence per instance; DCE is not semantic). V1 makes
  the stdlib separately compiled, so this becomes a law: a new feature whose semantics
  needs the whole program (specialisation-dependent meaning, global instance resolution
  at link time) is a design finding, not a sprint slice. The census missed one:
  instance candidacy was graph-global, so a user impl could change what a library call
  selected (#5288). `docs/design/INSTANCE-SCOPE-DESIGN.md` scopes candidacy to the import
  closure and rejects orphan impls (`docs/spec/DICT-SEMANTICS.md` I5), which makes L5 hold.

## 11. Decisions

Every decision below was run through the `decision-triage` skill on 2026-11-02 (the three
questions: a principled fix without a major blocker; a mature language to emulate, and
whether it regrets the choice; the best long-term shape for the language). Twelve were
settled by one of them and adopted; D10 survived and Val ruled it. The epic (#4811)
records the same outcomes, and Val can overturn any of them there. The alternative stays
named so overturning is cheap.

- **D1. Engine identity.** The VM shares the native runtime; `eval` stays the oracle.
  *Chosen by Val 2026-11-02 (option C).* A runtime bug now reaches `run` and `build`
  alike; `wasm` stays an independent third engine and `eval` an independent fourth.
- **D2. Dictionaries are method tables** (adopted; Q2 and Q3). GHC dictionary records,
  Swift witness tables and rustc vtables all do this, and it leaves one dispatch
  mechanism with O(1) dynamic dispatch on native code too. Alternative: keep witnesses
  and add a runtime registry the if-chain falls back to, which keeps two mechanisms.
- **D3. The VM loop is C under `runtime/vm/`, bytecode generated in Medaka** (adopted;
  Q2). GHC and OCaml keep the loop in C beside self-hosted compilers. Alternative: the
  loop in Medaka over raw-word externs the language does not have, through the code
  generator it is meant to replace.
- **D4. Stack machine first** (adopted; Q2, reversible). GHC's BCO and OCaml's ZAM are
  stack machines; the bytecode is internal to the host, so a register machine can
  replace it on a V4 number without an ABI change.
- **D5. Bytecode stays in memory through V5** (not a decision: a measurement). An
  on-disk cache (GHC's `.gbc`, 2025) is taken in V6 only if V4's startup numbers ask.
  They asked: preparation alone put the first run of §9's startup and `fib 25` probes
  over their budgets, so `run` keeps each prepared object on disk (§3.7). The package
  itself is still linked, not cached.
- **D6. The stdlib package is statically linked into `medaka`** (adopted; Q1, Q2). One
  artifact, no `dlopen`, one answer on Linux and macOS, staleness already guarded by the
  baked fingerprint; OCaml's toplevel links its stdlib the same way. Alternative: a
  shared library, if binary size proves a problem.
- **D7. Exec posture** is #4414's decision in the policy epic, not this design's; not
  re-raised. The VM rewords the refusal as policy rather than an engine gap, and starts
  a subprocess only under `medaka run --policy <file>`.
- **D8. The REPL's agent surface is an MCP session tool over a JSON-lines protocol**
  (adopted; Q2, Q3). Jupyter's kernel protocol is the precedent; `medaka mcp` is already
  the repo's agent surface. The `repl --json` mode is the same protocol on stdio, not an
  alternative.
- **D9. `medaka test` stays native by default** (not a decision: a measurement after V4).
- **D10. Top-level values initialise strictly in dependency order and are pure at
  initialisation; an explicit lazy cell comes later on demand** (*ruled by Val
  2026-11-03, option C*). A first triage pass adopted "keep lazy"; the refined precedent
  question (Rust, OCaml, Haskell, and whether each regrets its choice) left it unclear
  and it was brought. Alternatives: keep lazy (Haskell's CAFs), or strict with no lazy
  cell at all.
- **D11. Proper tail calls are a language guarantee on every engine** (adopted; Q2:
  OCaml, GHC, Scheme; Q3: no silent engine divergence). Whether the native backend pays
  with `musttail` or `tailcc` is a spike (#4789), not a decision; it returns as one only
  if the spike finds a blocker.
- **D12. A session module shadows an import by a REPL-only relaxation** (adopted; Q2:
  GHCi). No ordinary module's meaning changes.
- **D13. Retire runtime argument-tag dispatch** is already the standing direction
  (`ARCHITECTURE.md` §5, `RNone` is a pinned optimisation until its evidence work
  replaces it); nothing to decide, unsequenced.

## 12. Milestones

The table records the November 11 plan. By December 2 the installed VM could link
the stdlib package, call its closures and interface methods, and lower only user
modules for both survey programs. Section 9 tracks the default-switch results.

| milestone | delivers | done when | issues | state 2026-11-11 |
|---|---|---|---|---|
| Interp: V0 (the ABI is a contract) | the layout header, the conformance test, the ABI version, method-table dictionaries, stable type and site ids, strict ordered initialisation with per-module initialisers (L1), `RUNTIME-DESIGN.md` §8 re-derived | both physical backends emit the new layout; every engines gate green; the header is the only definition of the layout | #4783 #4784 #4785 #4786 #4787 #4788 #4789; #4790 found by the census | done except #4789: representation-changing calls and engine boundaries remain |
| Interp: V1 (the stdlib is a package) | per-module interface files (D6 completed), the package emission mode, the symbol table, `make medaka` links the package | no stdlib module is typechecked in a `check`, `run` or `build` process (`stage_counts.golden`); the four-import probe starts under 0.1 s | #4791 #4792 #4793 #4794 | not started; `package_plan` exists with no production caller |
| Interp: V2 (the VM runs pure programs) | `bc_isa`, `bc_frames`, `bc_emit`, `bc_object`, the generated opcode header, `interp`, `stack`, the probes | the pure fixture corpora agree with `eval` through `vm_main`; a million-element reverse and a million-deep non-tail recursion complete | #4795 #4796 #4797 #4798 #4799 | done; one closed object per program rather than one per module |
| Interp: V3 (the VM and native code call each other) | `link`, `enter`, the extern table, method tables for user impls, VM globals | every `run`-capable corpus agrees across all four engines; `run --engine vm` runs the survey ports | #4800 #4801 #4802 #4803 #5209 | native code calls VM closures; the VM cannot yet call compiled closures, read native globals or share dictionaries with native code; nothing links against a package |
| Interp: V4 (run is the VM) | the default flip, `run_cmd`, the engine table, the policy wording, the perf section, the architecture maps | §9's table | #4804 #4805 #4806 #5208 | the `--engine vm` flag only |
| Interp: V5 (the REPL is a session) | `repl_session`, the rewritten `repl`, `:load`/`:reload`, `it`, the MCP session tool | the six REPL issues pass as pinned tests; an agent drives a session | #4807 #4808 #4809 | not started |
| Interp: V6 (measured follow-ups) | the BCO cache, superinstructions and inline caches, a register machine, `test` on the VM, a cached-native `run` (#4631's D2) | each taken only on a number from V4 | #4810 | the dispatch loop's base cost moved forward to V4 (#5208) |

The epic body (#4811) carries the same table and the decision outcomes of §11.

### 12.1 Order of the remaining work

The milestones above were written to run in number order: build the package (V1), then
link the VM against it (V3). The work runs boundary first instead. The boundary decides
what a package row has to carry, and it can be built and tested on one program split in
two, with no prebuilt ids, interface files or build changes.

| step | work | issues |
|---|---|---|
| 1 | One checked program runs split: library modules as native code, user modules as bytecode. The VM calls compiled closures; the compiler emits the native half's export table and initialiser entry; a harness compares each split run with the whole-native build and ledgers what cannot split yet; bytecode reads native globals. A census counts what else crosses. | #5210 (sprint), #4801, part of #4793 |
| 2 | Dictionaries and impls across the boundary, generated bindings owned by library modules, library types. `port_02` and `port_04` run split and are timed, which says whether the design meets 10x before the build work is spent. | #4802 |
| 3 | Instance scope first (`docs/design/INSTANCE-SCOPE-DESIGN.md`, #5288). Then the package: the emission mode for every stdlib module with the package identity range (§3.4), then the link into `medaka` together with `run` emitting user modules only. | #5288, #4793, #4794, #4800, #4803 |
| 4 | The default flip, the acceptance report, the architecture maps. | #4804, #4805, #4806 |

Three lanes have their own surfaces and all land before step 4:

| lane | work | issues | starts |
|---|---|---|---|
| A | interface files: no stdlib module typechecked per process | #4791, #4792 | any time; `compiler/types` and `compiler/driver` only |
| B | parity with the tree-walker's `run`: 15 externs, five emitter refusals, four eval corpora | #5209 | any time |
| C | the dispatch loop's cost per instruction | #5208 | after step 1, which edits the same file (`runtime/vm/interp.c`) |

The remaining path of the tail-call guarantee (#4789) is native ABI work and lands any
time before step 4.

The default does not flip on the whole-program path of §1.1. Execution there is 4 to 10x
faster than the tree-walker, but startup is slower, and short scripts are most of what
agents run (#4707).

## 13. Not in scope

- The playground: it compiles in the browser through the wasm backend and never runs the
  interpreter. It receives the twin ABI changes (ids, method tables) and nothing else.
- Monomorphisation: dictionary passing stays (`project_backend_dispatch_strategy`); method
  tables are its open-world form, not a step away from it.
- A JIT: the native backend is the fast path and a cached-native `run` is V6's call.
- The exec policy (#4413, #4414): a sibling decision the VM makes easier to state.
- Catchable panics, cancellation, threads: unchanged language decisions.

## 14. An example

The interop case the whole design exists for: a user impl, a stdlib function compiled
natively, a lambda interpreted by the VM, one call chain.

```medaka-nocheck: illustrates which engine runs which line; Point and showAll are sketches, not a standalone program
data Point = Point Int Int

impl Display Point where            -- the VM builds a method table; `display` is a VM closure
  display (Point x y) = "(" ++ display x ++ ", " ++ display y ++ ")"

showAll : List Point -> String       -- user code: bytecode
showAll ps = join ", " (map display ps)
                                     -- `map` and `join` are native stdlib code; `map`
                                     -- calls the VM closure through its entry stub;
                                     -- `display` on Int is a direct native call
main = println (showAll [Point 1 2, Point 3 4])
```

Nothing in the chain marshals a value, and the only new runtime objects are the method
table and the two closures.
