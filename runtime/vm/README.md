# Bytecode execution

`mdk_vm_load` copies and validates a versioned BCO before exposing an immutable
program. Objects with an initializer require `mdk_vm_initialize` before execution.
`mdk_vm_run` executes a nullary function by its object-local index and
returns a runtime word plus instruction and peak-stack counters. The caller
initializes the Medaka runtime/collector and destroys its program handle after
its direct runs finish. Destruction releases the external root; GC-managed code,
metadata and constants remain live while any escaping closure retains their owner. A heap result owns a separate GC root: call `mdk_vm_result_destroy` before
reusing its result slot. It remains live after program destruction. Each run owns
its stack, so it does not mutate the program.

The VM accepts closed programs with numeric, Char, Bool,
Unit and UTF-8 String constants; tuples, lists, arrays, built-in Option/Result/Ordering and local user constructors; records, locals and patterns;
checked Int arithmetic, wrapping fixed-width arithmetic, Float operations and
scalar comparisons; String concatenation and lengths; array access and mutation; fixed-width integer conversions and U64 bit kernels; capturing
closures, recursive local bindings, references, dictionary methods and exact dynamic calls; exact calls, exact tail calls, returns and match traps.
Unsupported references and instructions are rejected at load time,
including unreachable code. The CLI can select this engine explicitly; independent
BCO linking and additional host-I/O operations remain to be connected.

The loader checks table bounds, symbolic identities, instruction boundaries,
call arities and control-flow stack heights. Opcode sizes and stack effects come
from the generated `opcodes.h`, whose authority is `compiler/backend/bc_isa.mdk`.
The instruction-start table retains the encoded operand count and the number of
stack inputs in one byte per code byte. Large argument lists use the count in
the instruction itself. The dispatcher checks the live stack height before it
executes the instruction. Each handler reads its operands directly from the
validated bytecode. A bytecode frame saves its next byte offset when it
suspends to run a callee or continuation.
Validation is structural; it does not replace the language typechecker.

After validation, the loader marks slot-load, constant, integer-operation
sequences in its private copy. Their first instruction can compute the result
in one dispatch. The other two keep their original byte offsets and can still
be branch targets. The VM counts all three instructions and the intermediate
stack height. At a step or capacity boundary it executes them individually.

List construction loops keep a private builder in a frame slot. Append links only
fresh cells owned by that builder; finish attaches the final tail, invalidates the
builder, and exposes the list. Its negative tag is distinct from public cell and
partial-application tags and cannot be named by a loaded constructor definition.
Finishing checks the tail root in constant time; it does not scan an existing suffix.

Heap cells use the native ABI layouts. Read checks accept a GC allocation base
or an exact base registered by trusted compiler-generated static-cell descriptors,
and bound every read by its storage size. Interior and unregistered pointers are
refused. Mutable arrays, byte blocks, references and private VM storage still
require GC-managed cells. Tuple headers have no arity word:
the tuple test checks its header and available storage, while typed Core proves
exact arity, as it does for the native backend. Boehm's rounded allocation size
cannot prove a tuple's logical arity or a value's language type.

Calls push VM frames instead of calling the C interpreter recursively. Tail calls
move arguments into the current frame, including when arity or local capacity
changes. Frames contain indices into the movable word buffer. Boehm scans that
buffer through `GC_malloc_uncollectable`; resizing clears dead words and freeing
the stack releases it explicitly. Each frame has a hidden scanned closure word
after its local slots. Metadata frames contain no language values.
Returning from a bytecode call writes the result at the callee's base and
clears the surplus words before the caller resumes.
[Frame return measurements](../../archive/perf/2026-11-30-vm-frame-return.8bbgt5u1/REPORT.md)

Word and frame limits must be positive. A zero instruction limit means unlimited;
nonzero limits count bytecode instructions and synthetic frame dispatches. Loader and resource failures return
a fault without exiting. Language traps use the existing runtime diagnostics and
exit behavior. Located checked arithmetic and pattern failures report their object source site.

A match or index failure without its own range inherits the nearest active
application range. For a direct call, the saved return PC identifies the call
instruction and its source operand. Tail calls overwrite their frame, so the VM
saves the range at that depth and replaces it on the next located tail transfer.
Returning exposes the enclosing call. The same lookup follows a suspended
caller across bytecode objects and native callbacks.

Language entry points use an unlimited instruction budget, retaining their word
and frame guards. Exhausting either guard reports `E-STACK-OVERFLOW` to a language
program. An embedding receives a fault with `stack_limit` set and can recover.
Embedded callers can pass a nonzero instruction limit through
`mdk_vm_run` or `mdk_vm_apply` when they need a bounded execution.

`test/diff_compiler_eval_scaling.sh` profiles tail recursion, non-tail depth and
list traversal at three sizes. It compiles checked Int objects before running
`test/vm/profile.c` under Callgrind, measuring inclusive `mdk_vm_run` instructions
and checking peak frames and words. `EVAL_VM_ONLY=1` selects this arm. The dispatch
counter alone cannot detect extra work inside a C instruction; the machine
instruction count covers that work. Tail-space bounds are checked separately.

Run the integration tests with:

```sh
./medaka test compiler/backend/bc_vm_test.mdk
```

They compile the C implementation at `-O0` and `-O2`, execute compiler-emitted
objects, and check malformed inputs, resource bounds and GC rooting. The Makefile
includes them in the bytecode in-language test target.

VM closures use the ABI4 prefix followed by their program owner, function index
and flat capture vector. The native individual-word entry is zero; guarded native
call sites select the C vector entry instead. That entry validates the closure,
executes its function with the language-entry limits, and transfers its result
back to the native caller. Structural VM faults become runtime panics; language
traps retain their normal source diagnostics. There is no callback arity cap.
ABI3 artifacts cannot link with this runtime: their exact-call paths do not
recognize a zero native entry.

`mdk_vm_apply` accepts VM closures and private native bridge closures for exact, partial and over-application;
callers retain roots for the closure and arguments for the duration of the call.
A standalone program accepts its own closures and ordinary native closures.
Programs loaded through the same `mdk_vm_session_open` handle can also call
each other's initialized VM closures and private native bridges. The callee
uses its own bytecode, constants, globals and source files. A non-tail call
restores the caller at return. A tail transfer reuses its frame even across
inputs. Both count against the same instruction, frame and word limits.

`mdk_vm_callable` recognizes three closure kinds, alone or as the inner closure
of a PAP: VM closures, private native bridges, and ordinary native closures built
by compiled code. An ordinary native closure is a GC allocation base or a
registered static cell of at least three words whose header is an arity in
`[0, UINT32_MAX]` and whose vector slot is a code address: above the zero page,
outside the GC heap and the static-cell registry, and not one of the VM's own
entries. The VM trusts typing for the rest, so a mistyped word that also passes
those checks is not caught; any other word is refused before control leaves the
VM. By default, the native-frame dispatcher calls such a closure through
`mdk_vm_native_closure_call`, which passes the borrowed frame arguments to its
vector and returns the result as a value. For compiled package functions with a
registered tail-callback entry, the dispatcher invokes that entry using the same
closure word. For a lifted package function the dispatcher can also look up
its code address in the calling program's image and check the ordinary vector
and arity. It passes the actual closure word so each invocation reads its own
captures. An adapter registered for one specific closure takes precedence.
A PAP over a native closure flattens like
one over a VM closure: saved arguments precede new ones and the inner closure's
arity decides exact, partial or surplus application. A PAP whose inner word is
itself a PAP is refused; neither runtime builds one. `mdk_vm_apply` refuses an
ordinary native closure, since it has no program to execute under; hosts apply it
through its own vector.
A returned closure, including one nested inside an aggregate, retains its code
after the original program handle is destroyed. Native callback entry restores the owning program's argument list when loaded
through the language entry. Direct C embeddings retain their ambient argument
scope. Diagnostic scope and file grants remain those of the caller.

Private native bridges use the ABI4 zero-entry prefix with a draining public
vector, followed by the program owner, raw function pointer, capture count and
captures. Ordinary native consumers always receive a language value from the
public vector. Only the VM dispatcher invokes the raw function. Its explicit
result distinguishes a value from a tail transfer; it never interprets an
arbitrary language word as control metadata. Raw functions are trusted internal
code and construct transfers with `mdk_vm_native_transfer` or
`mdk_vm_native_transfer_at`. Both copy arguments into scanned GC storage. The
located form preserves the package callback site while the dispatcher transfers
control. Borrowed VM stack buffers cannot be returned
as transfer arguments. Bytecode and private bridge targets must belong to the current program or its
live session identity.

A raw transfer replaces the current VM frame. Partial and surplus applications
use the same apply continuations as bytecode, so alternating native/VM tail calls
do not recurse on the C stack. Native dispatches and transfer continuations count
as steps. Nested synchronous callbacks share the outer step deadline and subtract
all suspended VM stacks from the available word/frame budgets. Peak usage includes
nested execution, and every normal or controlled failure restores the parent
budget. Raw functions must return normally rather than unwind past the VM with
`longjmp`; the runtime's own recover scope releases the executions it abandons
before it jumps (`mdk_recover_scope.unwind`).

A callback that a library loop calls for every element enters the VM each time, so
an entry owns as little as it can. Its word stack, frame stack and call sites start
in the free end of its caller's blocks, which cannot move while the caller is
suspended, and move to blocks of their own only when they outgrow them. The free
words of every stack are zero, so the collector sees no stale pointer in them.

The loader marks every function with some path to a return that calls nothing but
total externs, writes nothing and only jumps forward (`leaf.h`). Such a callback is
first run on the C stack of the library function, without an execution. Where it
meets a call, a loop or a trap it stops before that instruction, and an ordinary
execution goes on from there with its locals and operands, so no work is done
twice and a fault is reported where it always was. A function whose runs keep
stopping is no longer tried. Steps and peaks are charged alike on both paths.

Every other callback whose native caller has work left holds C stack: an `execute`
frame, its entry and the library function's own, under 1 KiB together. On the
language's 256 MiB stack that is about 300,000 levels of recursion through a
library callback, against 4,000,000 VM frames for recursion within bytecode. A
local of `execute` whose address is taken, or a call inlined into it, costs every
one of those levels.

`mdk_vm_load_with_exports` resolves `NativeFunction` references against an explicit
host table of module-qualified names and physical arities. A function row
can provide an ordinary native closure, a trusted raw entry, or both. A closure
row links to the closure itself. A raw-only row links to a program-bound bridge.
When both are present the raw entry applies to that closure identity, including
when bytecode receives it as a first-class value. Aliases of the same closure
can share an entry. Before execution, the loader checks for conflicting entries
on a closure, missing symbols, duplicate identities and arity mismatches. The loader copies the export index for sorting,
unless it is the package's own, which is sorted when it is emitted, and retains
program-bound closures rather than the caller's table. For each native function
reference it retains the entry selected by this image. An exact call appends the
closure to the arguments already on the stack and enters the native frame. An
exact tail call reuses the caller's frame. Calls through values, partial
applications and overapplications use the shared dynamic dispatcher.
The default `mdk_vm_load` entry remains closed to native function references.
A row may instead be a dictionary instance: its name is the instance key, its module
the owner of the impl, and it carries the instance's super, `requires` and slot counts
and a pointer to the slot closure words. If a method tail-calls a callback, the
compiler also emits a parallel array of raw entries indexed by method slot. Empty
entries use the ordinary closure. The VM associates each raw entry with its slot
closure, including when a dictionary or a partial application outlives the loader.
A compiled function that tail-calls a method through a given dictionary transfers
to that same slot closure, passing its receiver and witnesses in native ABI order.
Function references refuse an instance row.
A dictionary reference (kind 5) names an instance key with its interface and the
super, `requires` and slot counts the bytecode expects. The loader finds the instance row
by key, whatever module owns it, and refuses an unknown key or any count that differs
from the row, with the key in the message. A resolved reference becomes a dictionary
template whose slot words are the row's closures, so `make_dictionary` builds a cell
for it like any other; it is counted once with the row in the instance table.
During initialization, a native callback may re-enter its owning program only
when that program has an active execution on the current thread. It still cannot
call the initializer directly or read an unwritten global. Calls from outside the
active initialization, including another program's execution, remain refused.

`emitProgramObjectWithNatives` selects canonical top-level binding names from a
checked Core program. It derives owners and physical arities from existing facts
and frame plans, emits native references, and omits the selected bytecode bodies.
Unknown selections, duplicates and nullary global values are refused. Selection
is explicit; the ordinary emission and CLI paths keep their existing behavior.
A second list names instance keys the native half owns: their impl groups get no
frame and their dictionaries are dictionary references (kind 5). A call of such a
method loads the slot of a cell built by `make_dictionary`; its super fields are
null unless the call's evidence supplies them.

The split harness (`runVmSplit`) lowers one program, so its native half carries the
entry module's own impls and runs them without that module's globals. Library code
never names such an impl: an impl is declared in the module of its interface or of a
type in its head, and a goal is solved from its module's import closure
(`docs/spec/DICT-SEMANTICS.md` I5), so every impl a library item selects is in the
library half.

`emitProgramWithVmBridges` emits an additional raw entry for explicitly selected
captureless functions. Their argument patterns and ordered clauses use the native
pattern matcher. The supported bodies return bound values, integer operations,
Boolean or unit constants, or tail calls to callbacks, including under conditionals.
Package emission selects eligible functions automatically and evaluates callback
arguments using their ordinary native semantics. Explicit selection reports an
unsupported body to the caller.
Ordinary native entries retain their value-returning ABI. Empty selection emits
exactly the ordinary program IR. The bytecode and LLVM selections must use the
same checked Core program and matching emission plans.

`emitProgramForVmInterop` emits native embedding objects with static-cell
bounds and a registration constructor. Nonempty `emitProgramWithVmBridges`
selections enable the same registration. Descriptors cover immutable data,
strings, wide integer boxes and capture-free closures; a registered closure is
callable by the VM as an ordinary native closure. Registration copies and sorts its
rows using libc allocation, independent of Boehm initialization order. Cells
and their code must remain loaded for the process lifetime; unloading is unsupported.
Ordinary native emission omits this table so it does not retain otherwise dead
constants and functions. Native objects that pass static values into VM callbacks
must use the interop emission entry.

The embedding host still supplies the export table with matching value-layout
and package identities; native stdlib package assembly is not implemented.
This protocol does not change the native ABI or bytecode format.

Object format 6 writes two header fields directly after the module name: an option
tag byte with the digest text of the package the object was compiled against, then a
word count and that many module-id texts (the library modules the program needs, in
the order it lists them). The loader reads them before it resolves a reference.
`mdk_vm_load_with_package(bytes, length, package, fault)` (`package.h`) links against
`package->exports` as `mdk_vm_load_with_exports` does, after two checks: the object's
digest is present and equals `package->digest` (the message names both digests), and
every needed name is a `package->modules` name (the message names the missing one).
`mdk_vm_load` and `mdk_vm_load_with_exports` refuse an object that names a package.
An object that names no package and needs no module loads through all three entries
as before; needs without a package are malformed. Loading executes no code.
`mdk_vm_initialize` first runs the `init` of each needed module that has not run for
that package record, in the order the object lists them (the program's own
initialisation order, kept by the loader; a module listed twice is refused),
skipping a NULL `init`, and then the program's own initializer. A reference to a
native row the package lacks is refused naming it as `module.name`. The record of what has run is
per process and keyed by the package's address, so a second object loaded against the
same package runs nothing already run. A module the object does not need is never
initialised. The package record, its tables and its init functions must outlive every
program loaded against it, and initialization needs the exclusive ownership
`mdk_vm_initialize` already requires.

PAPs copy supplied words into the native `[-1, original closure, count, args...]`
layout. Reapplication flattens saved arguments before newly supplied arguments.
Surplus arguments live in scanned stack segments owned by explicit apply
continuations. Tail application replaces the current frame, while genuinely
pending surplus applications retain their continuations. Synthetic continuation
dispatches count toward the instruction limit and their frames toward the frame
limit; no application path recurses through the C interpreter.

Numeric constants preserve their BCO payload bits. Float, U64 and I64 use atomic
native boxes; U8, U16, U32 and I32 use tagged immediate words. Fixed-width
arithmetic wraps, including signed minimum divided by minus one. Float
comparisons use IEEE ordering, and conversion to Int saturates at the tagged
bounds and maps NaN to zero. Real-BCO C tests cover every representation, including
boxed literal matching. The small source integration harness omits the standard
prelude; its U64 cases construct small boxed operands with `u64Truncate`.

Dictionary templates link closed bytecode method wrappers. Instances retain the
native `[header, supers..., methods..., requirements...]` field layout with a
private two-word allocation prefix holding a discriminator and template pointer.
Boehm displacement registration keeps the exposed interior pointer live even
when arbitrary interior pointers are disabled. The template retains its owning
program and method closures. Projections validate logical field partitions.
Null witnesses dispatch through the existing missing-implementation trap, and
cannot be returned as public values.

During linking, the VM can prepare one immutable dictionary per template with
zero witnesses or one known witness. At execution, a unary construction reuses
that value only when its incoming witness is the same word. A branch can supply
a different dictionary or null at the same instruction. Each program keeps
a small read-only index of prepared values for slot and field access. A miss
takes the ordinary layout checks, including recognition of foreign dictionaries.

A dictionary built by compiled code has no prefix. The VM accepts one at
`MAKE_DICT` (as a witness), `DICT_SLOT` and `FIELD_GET` when the word is nonzero,
untagged, a GC allocation base or a registered static cell, its first word equals
`mdk_vm_dictionary_hash` of an instance key in the program's instance table, and
the collector's size for the cell is at least that instance's
`1 + supers + slots + requires` words (the collector rounds a cell's size up to a
16-byte granule, so a cell up to one granule short can pass). The index is
then range-checked against the instance's counts as for a VM dictionary. The
instance table is built at load: the program's own templates plus every instance
row of the export table, sorted by header. Row keys are copied, since the export
index does not outlive loading. Keys sharing a header (hash collisions are legal)
with equal counts merge into one entry. Keys sharing a header with differing counts
mark that header ambiguous: the load succeeds, VM cells keep their layout path, and
a native cell with that header is refused, since counts cannot be guessed. One key
with two sets of counts refuses the load, wherever the key sits among the keys of its
header. A program loaded without exports knows
only its own templates. Refused: tagged words, interior pointers, unregistered
static memory, cells with an unknown header, cells shorter than their instance, a
slot index used as a projection and a projection index used as a slot.
`FIELD_GET` tries tuple, cons and constructor cells first, so their reads are
unchanged. Trusted to typing: that a cell whose first word equals a known 63-bit
instance header is that instance's dictionary. A slot word read from either kind
of dictionary is checked again when it is called. Compiled code reads a VM
dictionary's fields at the native offsets and calls its slots through
`__mdk_apply`, so that direction needs no VM check. Cross-module canonical
interface and instance identity validation remains part of the future linker.

`arrayMakeWith` retains its array and callback in scanned continuation slots and
applies the callback to ascending indices through the VM application path. Nested
initializers, partial callbacks and recursive callback calls use VM frames;
continuations count toward the same instruction, frame and word limits. Empty
arrays do not invoke the callback. Allocation uses the native array helper's
length and overflow checks.

Declared file bounds invoke their Unit thunk through VM continuations. Scope
records have stable GC-managed addresses and scanned stack roots; normal return
restores the parent scope, and recoverable VM faults restore the invocation's
entry checkpoint before releasing its stack. Outer native scopes therefore remain
active across VM calls. Read and write bounds remain separate, nested bounds
intersect, and empty or repeated equal grants add no scope. Tail calls through
an existing bound reuse the current frame. Grants must be finite proper lists of
validated Strings before entering the native authority machinery. These scope
instructions do not themselves admit file-operation externs or select host grants.

`mdk_vm_session_load` copies and validates each input independently. It uses
the session's prepared native export index when an input names the package,
and the closed loader otherwise. As with native calls, the host compiler
must give values exchanged between inputs compatible types and constructor
identities. The C host releases the index with `mdk_vm_session_close`. Values
that retain their defining programs can still call each other after close.

Module globals live in scanned program-owned cells. Loading validates their names,
references and initializer without executing it. `mdk_vm_initialize` runs the
closed initializer under its own caller-supplied limits, in the emitted dependency
order. Nested value functions can read earlier globals; only the initializer can
write, and every cell must be written exactly once before its Unit return.
Successful repeated initialization is a no-op. A VM-returned initialization failure
clears partial cells and is permanent; retry requires a fresh load. Language traps
still terminate through the native runtime. Public calls cannot enter the initializer.

Load, initialization and handle destruction require exclusive ownership. Publish
only a successfully initialized program using the host's normal synchronization;
concurrent initialization or destruction is unsupported. After initialization,
global bindings are fixed and each execution retains its own stack. Escaped closures
keep their program and globals alive after the external program handle is destroyed.

Built-in constructor references resolve only exact canonical `core` identities,
ordinals and arities from the native ABI roster. Nullary constructors use tagged
headers; boxed constructors share the native header/payload layout. `Some` and
`None` are the exception: an `Option` has no cell
(`compiler/RUNTIME-DESIGN.md` §8.8), so `CONSTRUCTOR` gives the words of
`mdk_some` and `mdk_none`, `TEST_TAG` and `SWITCH_HEADER` compare with the `None`
word, and a payload is read with `SOME_PAYLOAD`, never `FIELD_GET`. A word does
not say whether it is an `Option`, so those tests are trusted to typing. Constructor
constants cannot be used as ordinary literal values. Match-switch keys resolve to
unique headers and sorted lookup tables, and every destination is checked even
in unreachable code. Deduplicated CFG destinations share an input-size validation
budget, so repeated switch-table references cannot expand validation without bound.

Format 3 carries local type definitions with IDs from the compiler's validated
identity plan. The loader does not assign IDs. Definitions must belong to the
object's module, use the user-ID range, and agree across aliases. Constructor
names, ordinals and arities must also agree; headers colliding with special native
Ref or tuple layouts are refused. A constructor registry hashed by header bounds field
projection by logical arity, rather than GC allocation rounding.

These checks establish consistency inside one object. They do not authenticate
an object's IDs against another compiled artifact. Cross-object/native linking
must verify the package/program identity plan and its high-water mark or
fingerprint before values can cross that boundary. Imported user types are still
refused. Variant updates check the receiver before rebuilding its fields; a
mismatch currently returns the VM fault `variant update constructor mismatch`.
That internal API fault is not yet a shared language diagnostic.

Runtime extern references resolve to an admitted, generated table of typed C
adapters. `backend.native_call_plan` owns word/raw-integer/Float conversions and
also drives the corresponding LLVM leaves; the extern catalog, callable-shape
table and C prototype table validate its keys, arities and types. The generated
`externs_table.h` covers character/string operations, numeric conversion/math, array
leaves, and selected file operations. Unknown externs are refused even when
referenced only by unreachable code.

File adapters forward the lowered grant arguments to the existing native
confinement checks. Every hidden grant is validated as a finite List String;
rename keeps its separate source and destination grants. The admitted operations
are `readFile`, `writeFile`, `appendFile`, `rename`, `listDir`, `makeDir`,
`removeFile`, and `removeDir`, all of which return their native Result values.
BCOs are trusted executable inputs: structural loading does not authorize host
effects, and an empty grant has the native runtime's unrestricted meaning.

Arguments remain in the scanned VM stack throughout a native leaf call. These
adapters do not call language closures. They check immediate/heap shapes, string
list elements, finite list spines, Char/Int array elements and array-copy spans before borrowing native
helpers; generic array elements remain opaque words. Allocation results return
to the VM stack before another instruction. A native call counts as one VM
instruction; the step limit does not preempt work inside an admitted C leaf.

`enter.c` exposes the internal `vmLoadObject`, `vmRunInt`, and `vmRunScalar` operations,
and `vmPackageInterface`, the interface text of the package the binary links (`mdk_pkg`,
`None` for the weak default). `vmLoadObject` and `vmExecuteReported` load an object that
names a package through `mdk_vm_load_with_package` against `mdk_pkg`, and any other object
closed. For structured errors the CLI supplies a single template for the file and
range, plus a fallback entry for an unknown site. The runtime fills the template
from the failing operation, including a callback into another loaded object.
Embeddings can also supply one preformatted entry for each site in the root object.

The VM behind `medaka run` and `medaka run --engine vm` links the program
against the package when it applies. It uses a closed bytecode object when the
binary lacks a package or the stdlib sources differ. It refuses to run if an
applicable package disagrees with the program. Set
`MEDAKA_VM_LINK=auto|require|closed` to select the policy.
`MEDAKA_VM_LINK_REPORT=<file>` receives one `path=linked|closed|refused` line. A
collector-scanned opaque `VmProgram` handle owns the loaded program after its
temporary C root is released. The handle also owns its validated program-argument
list; initialization and each entry call install that list in a thread-local
scope and restore the previous scope on return. A linked object retains its
packed native source-file ids as sorted rows pointing into its own image.
Initialization, entry calls and callbacks select those rows for the executing
thread, then restore the caller's rows. Native host file ids continue to name
the binary's own files. Dropping the handle permits collection; no global
handle registry or manual language-level disposal is required. Loading copies
and validates the ByteBlock, then initializes the program before publishing it.

The compiler can open a `VmSession` with `vmOpenSession arguments`.
`vmLoadInput` links and initializes one object with the frozen values its
driver supplies as `(module, name, VmValue)` entries. The load checks the
source session and module of each entry. `vmRunValue` executes a checked
entry once and retains its result and source program in a scanned handle.
`vmReadBinding` takes a reference index in that program. It can read an
initialized strict global or return an unapplied top-level function as a
closure. Both keep the defining program alive for later inputs.
`vmValueScalar` renders that saved result with the driver’s checked scalar
kind. Rendering and linking a saved value do not repeat its effects.

The compiled `vm_main` and `vm_modules_main` probes use the real prelude and
require a checked builtin scalar entry type before interpreting the returned
word. The compiler supplies that result kind to `vmRunScalar`; native headers
alone cannot establish it because immediate and boxed representations overlap.
The probes render values as `eval.ppValue` does: raw String/Char text, lowercase
Bool, and `()` for Unit. They are value probes, not the shipping CLI auto-print
route, which suppresses Unit. `compileVmInt` retains its stricter Int contract.
Compilation requires the exact entry's checked `HostInvocation` manifest.
This validates manifest carriage; production CLI target-profile enforcement is
separate and is not implemented by these internal value probes.
Source and module probes retain real expression locations, which identify
declared file-bound bodies during elaboration. Callers supplying declarations
directly to `compileVmInt` or `compileVmScalar` must likewise use located trees.
These internal operations are not provided by the tree evaluator or Wasm.

A closed-program BCO can contain definitions from multiple source modules.
Functions retain their mangled names, and artifact-local type names retain their
canonical source owners and planned IDs. Strict global initialization preserves
the validated module order; non-entry source mains are not initialization roots.
This packaging does not link independently compiled BCOs or authenticate values
against a native artifact. The ordinary module-only emission API remains strict.

`APPEND_SEQUENCE` (ISA 4) checks String or finite List operands before native
concatenation. List append copies the left spine and shares the right; malformed
or cyclic spines are refused. Scalar arithmetic still requires representation
evidence and does not inherit this sequence-specific dynamic dispatch.

## CLI execution

`medaka run --engine vm program.mdk` selects the experimental VM. The default
remains `--engine eval`. Engine flags belong before the filename; tokens after
it remain program arguments. VM execution uses the same located loader, resolve
and type checks, target-profile refusal, and checked `ExecutedMain` manifest as
the normal run path. It lowers the checked automatic-print wrapper, so aggregate
and user-defined results use their ordinary `Display` implementation and Unit
prints nothing. `putStr`, `putStrLn`, `ePutStr`, and `ePutStrLn` use typed native
adapters and preserve their output streams.

Unsupported runtime operations fail before initialization or entry execution;
there is no evaluator fallback. Process execution and async IO are not yet
admitted. Program `args` contains exactly the tokens after
the entry filename, including flag-looking tokens. Internal value probes use an
empty argument list. The native args adapter requires an explicit active scope;
raw C callers without one are refused. Nested raw calls inherit an active scope,
while handle-based calls install their own retained arguments. Native runtime traps terminate the process; operations without source metadata
report an unlocated diagnostic. This option does not change the REPL or
the test runner's engine selection.

`--json` uses the usual diagnostic envelope on stderr, including pending warnings
and performance notices, while preserving program stdout and exit status. Runtime
errors carry their full source range when available; otherwise the target file
has a null range. Successful execution emits an envelope only when warnings or
notices are pending. VM preparation failures use `E-VM-FAILURE` before program
effects run.

A version 6 native package carries full ranges for its checked operations.
Its range table uses package-relative file IDs. Each loaded bytecode object
resolves those IDs against its own installed paths and supplies its own ranges
for user expressions passed into the package. A version 5 package still runs
text commands. Structured runs use the closed VM with that package under
`MEDAKA_VM_LINK=auto`, and `require` reports the missing range information
before execution.

The stdin adapters `readLine`, `readLineOpt`, `readAll`, and `readExactly`
share the native stream and text-decoding semantics. `flushStdout` flushes the
native output stream. Loading a program from `medaka run --engine vm -`
consumes standard input as source, leaving EOF for that program's input calls.
Failed `readAll` or `readExactly` buffer allocations report
`E-OUT-OF-MEMORY`; they do not stand in for EOF or a short exact read.

Bounds errors, panic, and explicit exit use nonreturning native adapters. They
validate their arguments before calling the runtime and preserve buffered output
on termination. The `panicAt` and `indexErrorAtSite` adapters resolve their tagged
site argument against the calling object's source table before invoking the
runtime. Site zero means unknown. Lowering turns source-site literals into local
IDs, so imported calls retain the originating expression's location.
Checked unary negation retains the operator expression’s location. Errors raised
while evaluating its operand retain the operand’s location.

Computed calls and dictionary dispatch carry the source range of the application.
If an index or pattern failure has no site of its own, the VM reports the nearest
active application with a range. A tail transfer can replace that range, and
returning restores the caller's range. Partial application activates a range
when the resulting function receives enough arguments to enter its body.
When a linked native package calls a bytecode closure, the runtime retains
the package's file table and call position until the callback returns.
An explicit trap location inside the callback takes precedence.
The loader retains validated UTF-8 filenames and 32-bit start/end coordinates
in GC-owned program storage. Runtime trap formatting accepts that location
explicitly, without changing the native program's file table or process state.

Environment and clock adapters provide `getEnv`, `executablePath`, `currentDir`,
`environment`, `wallTimeSec`, `monotonicSec`, and `sleepMs`. They use the native host operations after validating
the String, Unit, or Int argument. Environment values preserve the distinction
between unset and empty and use the runtime's lossy UTF-8 decoding. Clock results
are already boxed Float words; sleep durations retain their tagged Int ABI.
Sleeping counts as one native call and is not preempted by the VM step limit.

Debug-literal adapters preserve native String and Char escaping, including
embedded NULs and Unicode. Scalar hash adapters use the native per-type kernels;
Float hashing normalizes signed zero and NaN payloads before mixing. Character
and Bool arguments are validated against their source types before untagging.

Byte-buffer adapters check the native header, nonnegative byte count, and
GC allocation extent before passing buffers to native leaves. Unsafe indexing,
prefix copies, and blits additionally validate their logical spans; empty spans
at an end offset are valid. Copies retain their independent storage, overlapping
blits use the native memmove semantics, and stdout writes retain arbitrary bytes.
Negative buffer allocations report the shared runtime panic in eval and the VM.

Int bitwise adapters pass untagged operands to the native kernels and retag
results with 63-bit wrapping. Right shifts retain the sign; shifts by at least
63 discard all source bits, and negative shift amounts preserve native panics.
