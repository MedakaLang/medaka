# Import ambiguity lookup during VM startup

The resolver now looks up the winning constructor, type, interface or effect import row directly when it needs to diagnose ambiguity. Explicit imports take precedence over wildcard imports through a left-biased map union. A successful variable lookup performs one constructor ambiguity check. For the four-import VM workload, this saved 7.64 million user instructions and 3.25 ms on CPU 10. Refs MedakaLang/medaka#4792.

| Four-import startup | Before | After |
|---|---:|---:|
| CPU 10, median wall | 190.30 ms | 187.05 ms |
| CPU 10, median user instructions | 855.70 M | 848.06 M |
| CPU 6, median wall | 205.43 ms | 204.13 ms |
| CPU 9, median wall | 204.94 ms | 201.33 ms |

Build the parent at `e0b23690cbc53a6b1009d86a8e50043b78daa4b0` and the candidate with `make medaka`. Put each binary, emitter, runtime and stdlib into its own installation. Run `medaka interface write --stdlib` on both and verify 59 interface files in each. Set `MEDAKA_ROOT` to the installation and enable `MEDAKA_STRICT=1`. Run `medaka run --engine=vm test/stage_count_fixtures/startup4.mdk` with the fixture's absolute path. Both arms printed `hi`, typechecked one module and reported linked user-only lowering.

Pin CPU 10 and alternate the arms for 15 fresh-process timing pairs and seven separate hardware-counter pairs. The zero-input Fibonacci control retired 242.30 M and 242.31 M user instructions. Repeat wall measurements in randomized order on CPUs 6 and 9 with two warmups and 25 measured runs per arm. These shared-host measurements use default collector settings and a warm filesystem. [Installed samples](installed.tsv) · [Repeat samples](repeat.tsv) · [Fibonacci workload](../2026-11-30-linked-vm-acceptance.Ik3BNp/REPORT.md)

Build the [resolver probe](probe.mdk.txt) as a compiler entry in each checkout. Give it the user file's directory, the user file and the stdlib directory. Seven alternating pairs on CPU 7 with a 256 MiB initial heap gave the following medians. Allocation covers resolution. Instructions cover the whole probe, including loading and desugaring. [Resolver samples](resolver.tsv)

| Input | Allocation before → after | User instructions before → after |
|---|---:|---:|
| Four-import startup fixture | 18.06 → 16.58 MB | 397.26 → 390.10 M |
| VM port 02 | 12.69 → 11.80 MB | 282.06 → 277.69 M |
| VM port 04 | 11.05 → 10.19 MB | 264.48 → 260.30 M |
| 4,000 flat identity functions | 34.03 → 34.03 MB | 310.26 → 310.27 M |

Both probes returned identical exit codes and ordered diagnostics, including module names and source spans, across 747 inputs from the resolver, multi-module, shadowing and run/check agreement fixtures. [Per-input digests](agreement.tsv)
