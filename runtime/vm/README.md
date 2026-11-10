# Bytecode execution

`mdk_vm_load` copies and validates a versioned BCO before exposing an immutable
program. `mdk_vm_run` executes a nullary function by its object-local index and
returns a tagged runtime word plus instruction and peak-stack counters. The
caller initializes the Medaka runtime/collector and destroys the program after
all runs finish. Each run owns its stack, so it does not mutate the program.

This first execution slice accepts closed, single-module scalar programs: Int,
Char, Bool and Unit constants; locals; branches and scalar tests; Int arithmetic;
scalar comparisons; exact calls, exact tail calls, returns and match traps.
Unsupported references, constants, instructions, captures, located sites and
module initializers are rejected at load time, including unreachable code.
This is not yet the implementation behind `medaka run`. Heap values, closures,
partial application, dictionaries, extern calls and cross-module linking remain
to be connected.

The loader checks table bounds, symbolic identities, instruction boundaries,
call arities and control-flow stack heights. Opcode sizes and stack effects come
from the generated `opcodes.h`, whose authority is `compiler/backend/bc_isa.mdk`.
Validation is structural; it does not replace the language typechecker.

Calls push VM frames instead of calling the C interpreter recursively. Tail calls
move arguments into the current frame, including when arity or local capacity
changes. Frames contain indices into the movable word buffer. Boehm scans that
buffer through `GC_malloc_uncollectable`; resizing clears dead words and freeing
the stack releases it explicitly. Metadata frames contain no language values.

Word and frame limits must be positive. A zero instruction limit means unlimited;
nonzero limits count dispatched instructions. Loader and resource failures return
a fault without exiting. Language traps use the existing runtime diagnostics and
exit behavior, currently with no source location.

Run the integration tests with:

```sh
./medaka test compiler/backend/bc_vm_test.mdk
```

They compile the C implementation at `-O0` and `-O2`, execute compiler-emitted
objects, and check malformed inputs, resource bounds and GC rooting. The Makefile
includes them in the bytecode in-language test target.
