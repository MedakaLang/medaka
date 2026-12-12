# Bytecode compilation with saved REPL declarations

A linked VM worker accepted 96 distinct integer declarations and then evaluated the sum of the first and last. It returned 97 on every run. Previously, bytecode compilation reconstructed the private imports of every earlier input to recover its exported names. At the end of the session it allocated 35.3 MB per declaration. Keeping the exported value declarations in the session brought that to 20.0 MB. The measured typechecking allocation stayed at 51.5 MB. [Hardware counters and allocations](counters.tsv)

| Build | Whole-worker user instructions | End-of-session bytecode allocations |
| --- | ---: | ---: |
| Parent at `a6f7a14ff` | 29.95 billion | 35.28 MB |
| Filter earlier imports anew on each check | 26.44 billion | 20.04 MB |
| Save value declarations on acceptance, run 1 | 26.08 billion | 20.04 MB |
| Save value declarations on acceptance, run 2 | 26.30 billion | 20.04 MB |

The typechecker still sees the entire resolved program, including the imports that gave a binding its meaning. Each compiled declaration keeps its original owner. Inputs with other declarations retain all their imports for bytecode compilation. A separate comparison hashed the entire encoded object at each step. The parent and candidate produced 116 identical objects across three sessions covering distinct definitions, repeated shadowing, closure capture, saved mutable state, and an unknown name.

## Reproduction

Use the linked worker from the [consecutive-expression measurement](../2026-12-01-repl-consecutive-results.cASD5X/REPORT.md). At the input loop, pass a declaration directly to `prepareInput` in the same way the worker installs its initial counter. Each declaration's source has the form `binding1 = 1` followed by a newline and `main = ()`. Call `checkInput` with the held prelude and `compileSessionObject` with the preceding session's linked rows. On success, call `acceptDeclarations` with the object's published binding names, print an acknowledgement, and continue with the returned session. Send declarations numbered 1 through 96, then the expression `binding1 + binding96`. Verify every acknowledgement and the final reply.

Build each worker with the same compiler, native package, and checked prelude. Run each as a fresh process on one CPU under `perf stat -e instructions:u,cycles:u`. The table records the median allocated bytes around checking and compiling the last eight declarations. Instruction counts include startup, resolution, checking, bytecode compilation, and execution for the whole session. The measurements cover the VM development worker. The public REPL uses the evaluator.
