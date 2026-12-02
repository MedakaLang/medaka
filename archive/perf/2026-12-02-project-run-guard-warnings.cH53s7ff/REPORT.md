# Guard exhaustiveness on plain linked VM runs

Four-import startup used 15.7 million fewer user instructions (2.2%) when the driver skipped guard diagnostics that the plain project run would discard. The resolve, derive-error and typechecking passes still ran. This saves a small portion of the work remaining before the 100 ms startup target.

| Fresh process | Control ms | Revised ms | Control million instructions | Revised million instructions |
|---|---:|---:|---:|---:|
| Four imports | 173.91 | 170.58 | 724.84 | 709.18 |
| Regex survey | 180.30 | 176.25 | 881.89 | 871.67 |
| TOML survey | 214.27 | 212.49 | 1,006.44 | 996.32 |
| Fibonacci 25 | 66.29 | 65.94 | 341.56 | 341.54 |

Both builds used the compiler from commit `596bcd7ee15a19ede8d44c4247dfb39d597063e8` apart from this change. Each installation contained its own CLI, runtime and 59 freshly written stdlib interfaces. Each run required package linking, used a 2 GiB initial GC heap and produced the expected output. The table gives medians from 21 elapsed and seven hardware-counter rounds after two warmup rounds. Arms and workloads ran in shuffled order on CPU 10. Run `taskset -c 10 python3 paired.py.txt CONTROL_INSTALL NEW_INSTALL CHECKOUT SCRATCH` with the [paired benchmark](https://gitlab.com/medakalang/medaka/-/blob/d934b7f43ecb709991323cf0a8b42e2c8ba1edfe/archive/perf/2026-12-02-default-run-acceptance.cnRuXc8n/paired.py.txt). [Paired samples](paired.tsv).

In a separate 15-round comparison, four-import median elapsed time was 172.66 ms in the control and 173.28 ms in the revision. Median peak RSS fell from 198,852 to 195,616 KiB. Seven hardware-counter rounds again measured 724.75 million and 709.18 million user instructions. The instruction reduction reproduced across both comparisons. The shared-host timing difference was small and changed sign. [Resource samples](resources.tsv).

## Diagnostic behavior

The installed four-import runs parsed and typechecked one module in both builds. Guard pass entries fell from twelve to zero, and exhaustiveness-oracle constructions fell from fourteen to two. The single-file control still ran its guard pass. The stage-count test records the change for explicit linked VM execution.

Eight public CLI cases agreed byte for byte on stdout, stderr and exit status. A single-file guard warning remained visible. A successful project run kept its existing warning policy under both engines. Project checking and a failed JSON run still reported guard exhaustiveness. The linked text run still rejected unsupported deriving, and a successful project that shadowed a prelude function still printed the shadowing warning.
