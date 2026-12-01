# Scope function bodies when the interpreter target check reaches them

On two pinned CPUs the installed four-import VM command retired 15.7 million fewer user instructions. Median elapsed time fell by 7.5 ms on one CPU and 3.2 ms on the other. The four-import command still exceeds its 100 ms goal. [MedakaLang/medaka#4792](https://github.com/MedakaLang/medaka/issues/4792)

| Command | CPU | Median elapsed before → after | Median user instructions before → after |
|---|---:|---:|---:|
| Four imports | 6 | 241.10 → 233.56 ms | 882.59 → 866.89 M |
| Four imports | 9 | 228.57 → 225.38 ms | 882.58 → 866.87 M |
| Fibonacci at zero | 6 | 76.82 → 76.01 ms | 242.37 → 242.39 M |
| Fibonacci at zero | 9 | 72.68 → 68.73 ms | 242.37 → 242.38 M |

The target check previously rewrote every library function into its module scope before computing which calls could reach an unsupported operation. The interpreter now indexes a function by its scoped name and applies the same rename to its body on first visit. A reached method can bring further calls into scope in subsequent dispatch rounds. The emitter still checks the full set of roots it lowers.

Build the parent `0474b38737ef4e01eb5b22ce398ab96a35b838b6` and this change in two checkouts. For each installed layout, copy its binaries, runtime and stdlib into one directory and run `medaka interface write --stdlib` with that directory as `MEDAKA_ROOT`. Each layout had 59 interfaces. Run `medaka run --engine=vm` with the absolute path to `test/stage_count_fixtures/startup4.mdk`, strict freshness and the default collector. Both arms printed `hi`, parsed and typechecked one user module and reported linked user-only lowering. Repeat with Fibonacci at zero as a control. Each CPU ran 15 alternating elapsed-time pairs and seven separate hardware-counter pairs. All times include process startup. [CPU 6](cpu6.tsv) · [CPU 9](cpu9.tsv) · [Fibonacci workload](../2026-11-30-linked-vm-acceptance.Ik3BNp/REPORT.md)

Build the route probe below as a compiler entry from both trees with the same host compiler. Pass the root mode, runtime and core files, entry file, entry directory and stdlib directory. On CPU 6 with a 256 MiB initial heap, the interpreter reach calculation for the four-import program allocated 22,902,288 bytes before and 19,272,512 bytes after. Median instructions for the whole probe, including parsing and printing the routes, fell from 421.73 M to 405.15 M over five alternating pairs. A 601-function chain with every function reached and the same chain with only its final function reached also used fewer instructions and bytes. [Probe and chain construction](../2026-11-30-reached-bodies.QwFXDmmM/REPORT.md) · [Route samples](routes.tsv)

The two probes emitted byte-identical ordered routes for 294 fixture and root-mode combinations across the target and module-emitter fixtures. They returned identical load failures on the other 14 combinations. Each row records its exit code and stdout digest. A separate native regression reaches a second interface through a function and lets another method in the same binding group remain unreachable. [Fixture results](agreement.tsv)
