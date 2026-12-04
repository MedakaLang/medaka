# The installed default VM compared with the tree evaluator

This rehearsal ran bare `medaka run FILE [ARGS...]` and explicit `medaka run --engine=eval FILE [ARGS...]` from the same extracted package. The draft selects the VM for bare runs. The explicit evaluator also runs the REPL initialization and other evaluator-specific tests. Fixes for the tree-engine coverage and the REPL initializer have landed on main. [Default-switch draft](https://gitlab.com/medakalang/medaka/-/merge_requests/211) · [PDS engine coverage](https://gitlab.com/medakalang/medaka/-/merge_requests/269) · [Evaluator-owned commands](https://gitlab.com/medakalang/medaka/-/merge_requests/270)

## Release criteria

The measured revision was `a974364e88381eb34dc62271873993b2e5662e20`. Its distribution contained 60 installed module interfaces and the executable SHA-256 was `8925a40596ead2fa6e94c6bd241c87ac389211e17224ef2f6c01085c940943f8`. The prospective merge onto main `b0564251fc7afccbb335b9eec607ce9343e1c8e1` differed from the tested head only in an archived performance report.

| Source command | VM | Reference | Criterion |
|---|---:|---:|---|
| Regex census | 242.39 ms | 32.56 ms Python | 7.44×, passes |
| TOML grouping | 303.52 ms | 54.04 ms Python | 5.62×, passes |
| Four-import startup | 206.69 ms | | <100 ms, misses |
| Fibonacci 25 | 82.47 ms | 3.06 ms native | 26.95×, exceeds 10× |
| Reverse one million strings | 255.14 ms | | Both lengths match |
| Walk 100,000 files | 350.92 ms | | Exact count |

Short-command acceptance uses the minimum of the first three fresh processes after warmup, a fixed 2 GiB initial heap and CPU 10. Large inputs ran once. Each VM run included loading, checking, bytecode preparation, linking and execution. Shared-host load and sub-millisecond variations in the native reference move the Fibonacci ratio. The earlier integrated build also missed both targets at 189 ms and 19.1×. [Acceptance samples](acceptance.tsv) · [Criteria](../../../docs/design/INTERPRETER-DESIGN.md#9-acceptance) · [Protocol and sources](../2026-12-02-linked-run-acceptance.xm1fvRlY/REPORT.md)

## Application correctness

The full PDS repository transcript matched compiled native output byte for byte, including 15 official operations and 19 rejection checks. One fresh command took 14.51 seconds on the VM. The representative set also matched. Protocol and read-route output matched independent fixed transcripts, and all 16 official did:key rows and all 14 named rejection cases passed. The native-only SQLite3 example gave its expected foreign-call diagnostic before creating its database. The native REPL test suite passed 13/13. [Repository outcomes](repositories.tsv) · [Repository driver](../2026-12-04-installed-default-rehearsal.keZaoRtH/repositories.py.txt) · [Protocol drivers](../2026-12-04-installed-default-rehearsal.keZaoRtH/transcripts.py.txt)

## Fresh processes with ordinary GC

Each sample uses the same package and normal GC settings for both engines. Warmup checks the VM link report, including zero interpreted library frames and user-only lowering, and confirms that the explicit evaluator produces no VM route report. Short examples are nine programs from the newcomer corpus and two curated ports from the script survey. Native compilation supplies independent expected output for the nine examples. The ports use their checked-in expected output. This selection cannot estimate how frequently the broader survey runs into a startup penalty. [Short-command driver](short-commands.py.txt) · [Repository comparison driver](tree-comparison.py.txt)

On the release candidate the representative PDS command took 6.91 seconds on the VM and 179.08 seconds on the evaluator, a factor of 25.9 across three fresh runs per engine. All six transcripts matched the independent native output. On five fresh runs per engine the four-import medians were 255 ms on the VM and 275 ms on the evaluator. Fibonacci 0 took 103 and 69 ms, while Fibonacci 25 took 103 and 526 ms. [Release candidate samples](tree-comparison.tsv)

| Program | Bare VM, ms | Explicit evaluator, ms |
|---|---:|---:|
| Hello World | 72 | 47 |
| FizzBuzz | 79 | 53 |
| Quicksort | 71 | 60 |
| Word frequency | 147 | 167 |
| Expression evaluator | 77 | 53 |
| JSON | 111 | 142 |
| Map and set | 155 | 167 |
| Display tree | 78 | 55 |
| Curried lambda | 76 | 51 |
| Regex survey port | 216 | 37,863 |
| TOML survey port | 245 | 16,104 |

Each value is the median of seven fresh runs. Six of nine newcomer examples paid 11–26 ms for the VM, while word frequency, JSON and map/set were faster. The two survey programs both completed in under 250 ms on the VM. The wall samples include peak resident memory and the checksum for every successful invocation. [Release candidate short-command samples](short-commands.tsv)

An earlier integrated package at `60167bf14ab7c1ba29812ddc4f568567e17b7433` completed three representative repository runs per engine with matching output. The medians were 5.58 seconds on the VM and 153.41 seconds on the tree evaluator. The same earlier package took 180 and 246 ms for four imports. Hello World took 66 and 40 ms. The two survey ports took 210 and 237 ms on the VM and 33.09 and 14.34 seconds on the evaluator. The earlier comparison completed the tree-evaluator workload that previously exceeded the 120-second limit. [Integrated repository comparison](integrated-tree-comparison.tsv) · [Integrated short commands](integrated-short-commands.tsv) · [Native transcript comparison](integrated-repositories.tsv)

## CI coverage

GitLab's merged-results pipeline succeeded on the measured draft head. The successful job logs contain 196 distinct gate passes and 266 nonempty passing suite rows covering 264 distinct modules. All three cross-engine partitions passed. The VM core suite passed 56/56 on Linux and macOS, the run driver passed 84/84, and the REPL suite passed 13/13. The full pipeline result and the installed command measurements answer separate release questions. Both short-command performance targets still missed on this head. [Pipeline](https://gitlab.com/medakalang/medaka/-/pipelines/3151800696) · [Gate outcomes](ci-gates.tsv) · [Suite outcomes](ci-suites.tsv)

## Reproduction

Build the pinned revision, run `sh scripts/make_dist.sh "$DIST"` and extract the archive to a separate directory. Build the fixture references with the integer-extern study's driver. Each command below takes absolute paths and creates its output directory. CPU numbers refer to the Linux measurement host. [Fixture builder](../2026-12-04-vm-integer-externs.GAxsNgHp/inputs.py.txt)

~~~sh
python3 "$INTEGER_REPORT/inputs.py.txt" "$SOURCE" "$INSTALL" "$FIXTURES"
python3 short-commands.py.txt "$SOURCE" "$INSTALL" "$WORK/short" --cpu 3
python3 tree-comparison.py.txt "$SOURCE" "$INSTALL" "$FIXTURES" "$WORK/tree"
python3 "$EARLIER_REPORT/repositories.py.txt" "$SOURCE" "$INSTALL" "$WORK/repositories"
python3 "$EARLIER_REPORT/transcripts.py.txt" "$SOURCE" "$INSTALL" "$WORK/transcripts"
~~~
