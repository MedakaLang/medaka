# Native and bytecode runtime

| Path | Responsibility |
|---|---|
| `medaka_abi.h` | Value tags, object layouts and calling-convention constants shared with the VM |
| `medaka_rt.c`, `medaka_runtime.h` | Garbage-collected allocation, native primitives, function application and runtime diagnostics |
| `medaka_process.c`, `medaka_stdio.c` | Host process and stream operations |
| `vm/link.c`, `vm/package.c` | Validate bytecode objects and resolve compiled package exports |
| `vm/interp.c`, `vm/stack.c`, `vm/budget.c` | Bytecode execution, frames and execution limits |
| `vm/leaf.c` | Library callbacks that call nothing, run without an execution of their own |
| `vm/apply.c`, `vm/native.c`, `vm/externs.c` | Calls between VM closures, native code and runtime primitives |
| `vm/enter.c`, `vm/session.c` | Language entry points and values retained across inputs |

The VM documents object ownership, error locations and package linking in its [runtime guide](vm/README.md).
