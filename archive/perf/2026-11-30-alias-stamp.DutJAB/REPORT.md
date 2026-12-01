# Qualified names in the VM startup resolver

Checking whether a constructor, record head or interface name has an alias prefix before looking up its export saved 2,463,456 allocated bytes while stamping a twelve-module stdlib graph. The serialized syntax, including each shortened name's declaration identity, matched across all five graphs tested.

The parent is `d7da2af39`. Its resolver constructed a namespace key, searched the scope, then split the spelling even for an unqualified variable. The candidate searches for the first dot, tests the prefix against the current module's aliases, and asks the caller's namespace predicate about the written spelling. A further dot preserves the original name.

| Input graph | Parent allocated bytes | Candidate allocated bytes | Parent instructions | Candidate instructions |
| --- | ---: | ---: | ---: | ---: |
| Stdlib | 9,972,464 | 7,509,008 | 656,031,487 | 645,135,724 |
| Mostly bare names | 924,480 | 601,568 | 54,482,418 | 52,992,612 |
| Mixed | 744,528 | 523,664 | 46,970,156 | 46,088,413 |
| Qualified | 1,161,968 | 826,624 | 64,602,911 | 63,423,541 |
| No alias | 408,976 | 408,976 | 52,073,817 | 52,074,140 |

Build the [probe](probe.mdk.txt) as a compiler entry with the same host emitter for both arms. It parses and desugars each module, resolves the graph, measures collector allocation around `stampGraphTyOrigins`, then prints all declarations through the syntax codec. Instruction counts cover the whole process. Medians are from three alternated runs on CPU 9. [Graph samples](graphs.json)

```sh
env GC_INITIAL_HEAP_SIZE=268435456 taskset -c 9 perf stat -e instructions:u \
  ./probe stdlib runtime path io list string map set array bytes temp hash_map hash_set
```

The four synthetic graphs each have two libraries exporting a constructor spelled `Box` and a main module with 400 bindings. Their right-hand sides use bare references, qualified references, a mixture including a missing export, or imports without aliases. The resolve test sibling separately covers Unicode, a third segment, unrelated aliases and withheld exports.

## Whole CLI

Build both checkouts with `make medaka`. Set `MEDAKA_ROOT` to the checkout and run the four-import fixture with each engine:

```sh
env MEDAKA_STRICT=1 MEDAKA_VM_LINK=require GC_INITIAL_HEAP_SIZE=2147483648 \
  taskset -c 7 perf stat -e instructions:u ./medaka run --engine vm test/stage_count_fixtures/startup4.mdk
```

Both arms printed `hi`, parsed one source and typechecked one module. The linked VM retired 937,138,793 instructions before and 934,249,196 after. Eval retired 1,118,670,602 and 1,115,791,964. The VM's elapsed medians were 234.761 and 235.145 ms on the shared host. The change reduced allocation and work in the resolver. Elapsed startup remained above the 100 ms target. [Nine elapsed samples and five instruction samples per arm](startup.json)
