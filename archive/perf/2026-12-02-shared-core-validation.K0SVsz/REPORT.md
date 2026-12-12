# Sharing Core validation across VM startup

The Medaka SQLite CLI traversed the same Core IR seven times during emission. Each walk already collected findings for all seven readers. The emission gateway now checks the plan, walks the program once with the selected backend, and supplies the existing checks with those findings in their original order.

On the captured-callback revision, sharing the walk cut whole-command instructions by 3.3% on a no-query invocation of the SQLite CLI. Allocation through the point where it printed usage fell from 1,350.3 to 1,314.8 MB. Median elapsed time changed from 1,732 to 1,594 ms. [SQLite program](../../../sqlite/main.mdk)

| Whole command | Parent ms | Revised ms | Parent instructions, millions | Revised instructions, millions |
|---|---:|---:|---:|---:|
| SQLite usage, VM | 1,732.1 | 1,593.8 | 6,767.9 | 6,547.4 |
| SQLite grouped query, VM | 1,740.8 | 1,628.4 | 6,869.9 | 6,649.3 |
| Four imports, VM | 171.6 | 174.5 | 618.8 | 611.8 |
| SQLite usage, eval | 789.8 | 775.9 | 3,364.2 | 3,361.8 |

The grouped query ran on 150 on-disk rows. The driver checked its output against Python's SQLite library. The no-query path returned the CLI's ordinary usage line. Both paths typechecked 20 modules. Each release had 60 installed stdlib interfaces. The smaller four-import program shows the benefit varies with the amount of Core to validate. Eval skips bytecode emission and provides a control. Elapsed times include startup, compilation and execution on a shared host. [Raw measurements](captured-callback-parent.tsv)

An independent comparison on the preceding interface-callback revision found 3.25% fewer whole-command instructions on SQLite usage. Callgrind, enabled only within the Core validation walker, recorded seven calls and 409,878,589 instructions on the parent and one call and 38,204,888 instructions with sharing. Collection work charged to a traversal can move between regions, so the whole-command counters determine the net saving. [Earlier comparison](method-callback-parent.tsv)

## Reproduce

Build parent `6e1f122f8756b5e2626613eb36c985e21118df61` and this revision separately, install their matching stdlib interfaces, and run the driver on CPU 7. The measured CLI executables had SHA-256 `739d6f8b465f6697bda59060f07b83fc1038d3d37aa02472f26fb066b8fd5581` and `8c19f883a74536d0c2b77213be7b412ea7d37ed1f73e096827c74a486e7d2e67`. The earlier comparison used `43301ba210375ae0fb20123b430846f1b1a0a884` on CPU 9 with the same source change. [Measurement driver](measure.py.txt)

```sh
taskset -c 7 python3 measure.py.txt "$BEFORE" "$AFTER" "$CHECKOUT" "$SCRATCH"
```

The driver shuffles both arms and all four commands in every round. A warmup checks the linked route. Five fresh processes per command provide elapsed times and a separate three provide retired user instructions and cycles. For allocation, a private project copy changes only the usage branch to print `allocBytes ()` and runs it three times per engine and installation.
