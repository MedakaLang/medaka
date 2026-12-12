# Linked VM acceptance on December 2, 2026

Both survey programs produced the expected bytes within the 10× Python budget. The VM also reversed a million strings and walked a directory of 100,000 files. Two timing targets for making it the default remain open. The four-import program took 230 ms against a 100 ms target, and recursive Fibonacci took 27× native against a 10× target. [Acceptance criteria](../../../docs/design/INTERPRETER-DESIGN.md#9-acceptance).

| Fresh process | Linked VM (ms) | Reference (ms) | Criterion | Result |
|---|---:|---:|---|---|
| Regex census | 212.74 | Python 44.90 | ≤10× Python | 4.74× |
| TOML grouping | 251.21 | Python 49.00 | ≤10× Python | 5.13× |
| Four-import startup | 229.91 | | <100 ms | 129.91 ms over |
| `fib 25` | 86.32 | native 3.20 | ≤10× native | 26.98× |
| Reverse one million distinct decimal strings | 277.90 | | completes | length 1,000,000 and first string `1000000` |
| Walk 100,000 regular files | 322.93 | | completes | 100,000 entries |

## Reproduce

The executable and its matching stdlib and runtime came from merge-train pipeline 3140477546 for !178, built at `b9fe3d1bdeb9edd21193a23743a70bb6e97d2143`. The executable SHA-256 was `2db157c12a571fba605253a1cecf33ca7b2b94545cf4ff6d39a34931ccbf085b`. All six VM programs ran with required linking. Each link report showed `path=linked` and `lowered=user`. [GitLab pipeline](https://gitlab.com/medakalang/medaka/-/pipelines/3140477546).

On the shared Debian x86-64 build host (AMD EPYC 9645), pin the commands to CPU 7 with `taskset -c 7`. Set `MEDAKA_ROOT` to the installation directory, `MEDAKA_STRICT=1`, `MEDAKA_VM_LINK=require`, and `GC_INITIAL_HEAP_SIZE=2147483648`. Wall time includes process startup, checking, linking and execution. Warm each command once, then start a fresh process for each of seven interleaved rounds. Take the minimum of the first three per arm for the table. The large inputs each ran once. File creation and native compilation were outside the timed interval. The machine was shared and the runs used a fixed initial heap. A change from a timing on another CPU or heap setting cannot establish a regression. [Individual samples](samples.tsv).

- In each survey fixture's directory, run `medaka run --engine=vm entry.mdk` with the lines of `args` as arguments. Run the corresponding Python 3.13.5 reference with the same arguments and working directory. Every invocation exited zero with empty stderr and matched `expected.out` byte for byte. [Regex fixture](../../../test/vm_split_fixtures/port_02/) and [Python source](regex_reference.py.txt). [TOML fixture](../../../test/vm_split_fixtures/port_04/) and [Python source](toml_reference.py.txt).
- Run `medaka run --engine=vm test/stage_count_fixtures/startup4.mdk` from the repository root. Expected stdout is `hi` followed by a newline.
- Save the Fibonacci source as `fib.mdk` and build once with `medaka build fib.mdk -o fib-native`. Time `./fib-native 25` and `medaka run --engine=vm fib.mdk 25`. Both printed `75025`. [Fibonacci source](fib.mdk.txt).
- Use the reversal and directory-walk sources and setup in the November 30 report. Every run exited zero with empty stderr and the values in the table. [Programs and setup](../2026-11-30-linked-vm-acceptance.Ik3BNp/REPORT.md#measurement).

The seven-round medians were 222.68 ms (regex), 287.37 ms (TOML), 246.90 ms (startup) and 91.12 ms (Fibonacci). The corresponding reference medians were 43.55 ms, 73.70 ms and 4.15 ms for Python regex, Python TOML and native Fibonacci. This run covers the section 9 workloads. Engine parity is tested by a separate differential suite.
