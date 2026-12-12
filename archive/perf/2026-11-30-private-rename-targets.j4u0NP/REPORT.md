# Private-name capture checks during VM startup

On the four-import fixture, checking a set of rename destinations and creating a suffixed name on a hit saved 22.6 million retired instructions and 6.1 MB of collector allocation on the linked VM. The tree evaluator also uses this pass. The byte-for-byte comparisons below cover its output before either engine lowers it.

| Four-import run | Parent instructions | Candidate instructions | Parent allocated bytes | Candidate allocated bytes |
| --- | ---: | ---: | ---: | ---: |
| Linked VM | 987,774,576 | 965,216,182 | 217,634,224 | 211,489,648 |
| Eval | 1,177,775,828 | 1,161,141,057 | 253,525,248 | 248,896,768 |

Both arms printed `hi`, parsed one source and typechecked one module. The parent is `6ab04737b`. The candidate changes only `compiler/types/private_mangle.mdk`. Build each checkout with `make medaka`, set `MEDAKA_ROOT` to that checkout, then run:

```sh
env MEDAKA_STRICT=1 MEDAKA_VM_LINK=require GC_INITIAL_HEAP_SIZE=2147483648 \
  taskset -c 7 perf stat -e instructions:u ./medaka run --engine vm test/stage_count_fixtures/startup4.mdk
```

Repeat with `--engine eval`. Arms alternated order. The table uses the median of five hardware instruction readings and three collector readings per engine. For allocations, break at `mdk_main_thread` in GDB, run to the return and read `GC_get_total_bytes()`. Wall medians on the shared box moved in opposite directions across engines. All nine wall readings and the counter samples are in [startup.tsv](startup.tsv).

## What the pass saved

The old lookup table built an ordered-map node and a replacement string for each global destination. A binder needs the replacement only when its name would capture a flattened global. The new table stores destination names and computes the same replacement on a match.

The [graph probe](graph-entry.mdk.txt) reads and desugars source files, records collector counters around each pass and serializes every resulting declaration. In a disposable checkout, copy it into the compiler's entries directory as `rename_graph.mdk` and build it with `medaka build`. Run the stdlib sample with

```sh
./rename_graph mangle stdlib runtime path io list string map set array bytes temp hash_map hash_set
```

Repeat with `scope` and `ctors`. On this graph, the mangle pass allocated 13,466,208 versus 11,935,520 bytes. The scope pass allocated 12,070,640 versus 10,523,616. Constructor collision handling allocated 2,878,272 on both arms. The serialized graphs matched for all three passes, including 644,616 bytes of output for the first.

Three four-module graphs add two same-spelled exports per name, a re-export and 220 locals spelled to hit, miss or alternate against the destination names. Output length and SHA-256 matched on each pass for these graphs too. [Graph samples](graphs.tsv) include the pass allocations, whole-process instruction counts and output digests for three repetitions.
