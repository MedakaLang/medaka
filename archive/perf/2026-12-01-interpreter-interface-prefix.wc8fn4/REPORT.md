# Interface declarations carried between modules

The tree and diagnostics drives used to copy the declarations of every earlier module each time they advanced. A module uses that prefix to look up interface methods, superclasses and return-position dispatch. The driver now retains the original interface declarations, including private and attributed ones. It prepends each module’s interfaces to the shared list and restores source order for the module being checked.

## Elaboration

| Modules | Functions per module | Allocated MB before | Allocated MB after | User instructions before | User instructions after |
|---:|---:|---:|---:|---:|---:|
| 4 | 12 | 67.43 | 67.26 | 448.5 M | 447.7 M |
| 16 | 12 | 89.04 | 88.26 | 555.6 M | 552.3 M |
| 48 | 12 | 149.38 | 146.16 | 854.1 M | 840.7 M |
| 48 | 48 | 233.80 | 227.27 | 1,386.2 M | 1,368.4 M |
| 128 | 32 | 457.66 | 429.83 | 2,649.0 M | 2,489.9 M |
| 256 | 32 | 976.53 | 875.01 | 5,638.8 M | 5,604.9 M |

Build the [probe](graph-probe.mdk.txt) as an entry in each compiler project, using GitLab revision `0474b38737ef4e01eb5b22ce398ab96a35b838b6` and that revision with the interface-prefix change. Pass the runtime source, core source, entry file, project directory and stdlib directory as arguments. The probe measures allocation and elapsed time around `elaborateModulesWithReport`. Hardware counters include loading, resolving, elaborating, and printing hashes of the checked trees and evidence. Measurements used a 256 MiB initial heap. The first four sizes use five alternating pairs and the last two use three pairs pinned to CPU 8. MB means one million bytes. [Small graphs](samples.tsv) · [Larger graphs](scale.tsv)

To reproduce a chain, create modules named `m0`, `m1`, and so on. Give each the indicated number of private definitions of the form `identity0 x = x`, each with a distinct integer suffix. Every module exports one `value : Int`. The first defines it as `0 + 1`. Every later module imports its predecessor as `Prior` and defines it as `Prior.value + 1`. The entry imports the final module as `Last` and defines `main = Last.value`.

The two probes agreed on the published report and on the hashes of every module’s elaborated declarations, including locations and binder IDs, and the complete evidence table for 213 repository fixtures. One more fixture returned the same load failure. The coverage includes module checks, dispatch, return-only methods and superclass constraints. [Per-fixture agreement](agreement.tsv)

## Installed command

Fresh processes ran against separate installations of the two binaries, each with its own standard library and 59 regenerated interfaces. The four-import program printed `hi`, parsed and typechecked one module, and lowered only the user module on both arms. With ordinary collector settings, 15 alternating clock pairs on each core gave 244.87 → 252.91 ms on CPU 6 and 211.34 → 215.17 ms on CPU 9. Seven hardware-counter pairs on each core gave 882.5 → 881.0 million user instructions. The small startup workload did not get faster. [CPU 6](cpu6.tsv) · [CPU 9](cpu9.tsv)

For the installed VM running the generated project itself, five pairs on CPU 8 gave 238.5 → 246.4 ms with 48 modules and 535.8 → 505.0 ms with 128 modules. The commands printed the expected integer. On CPU 9 the regex port took 221.2 → 220.7 ms and the TOML port took 248.5 → 254.1 ms, with matching output in every run. Compare each workload with its own control. The consistent gain is lower allocation as the module graph grows. [Project runs](projects.tsv) · [Port runs](ports.tsv)
