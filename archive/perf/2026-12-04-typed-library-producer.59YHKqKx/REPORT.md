# Building the installed VM library from checked values

A build-time producer regenerated 181 library records from the installed files and compiler sources at `a974364e88381eb34dc62271873993b2e5662e20`. Its inputs include both shipped target profiles. It runs the library readers directly, so preparing an installation requires no training application. On the release-linked CLI, four imports took 135 ms under the fixed-heap acceptance protocol. The 100 ms target and the Fibonacci target remain open. [Acceptance criteria](../../../docs/design/INTERPRETER-DESIGN.md#9-acceptance)

## Whole commands

Each arm ran a previously unseen program in a fresh process. The image and off arms use the same release-linked executable with 1,448 ThinLTO partitions. The off arm uses the ordinary file readers. The release arm uses the original 25,478,880-byte installation. The experimental release occupies 32,522,320 bytes. Both CPUs ran nine shuffled wall rounds and three separate instruction and RSS rounds. CPU 8 used the ordinary heap policy. CPU 10 used a 2 GiB initial heap. Hardware counts used one GC marker. [CPU 8 samples](release-cpu8.tsv) · [CPU 10 samples](release-cpu10.tsv) · [Artifact hashes](artifacts.tsv)

| Four-import command | Original release | Image disabled | Image enabled |
|---|---:|---:|---:|
| CPU 8 median, ms | 223.97 | 221.50 | 151.45 |
| CPU 8 median, million instructions | 713.81 | 713.73 | 422.93 |
| CPU 8 median peak RSS, MiB | 152.5 | 152.7 | 117.3 |
| CPU 10 median, ms | 228.26 | 206.07 | 144.00 |
| CPU 10 median, million instructions | 652.99 | 652.83 | 429.22 |
| CPU 10 median peak RSS, MiB | 181.4 | 181.4 | 117.3 |

On CPU 10 the minimum of the first three four-import commands was 190.95 ms for the release and 135.05 ms with the image. Fibonacci 25 took 59.36 ms with the image and 4.26 ms in a separately compiled native process, or 13.93 times native. Regex, TOML, async and Fibonacci 0 also passed their output and route checks. All reported linked executions lowered only user code and contained zero bytecode library frames. Shared-machine wall times varied. [Benchmark driver](../2026-12-04-compact-library-records.G8IuhyXU/qualified-run.py.txt)

## Preparing the records

The ordinary evaluator exposes the results of the shipped readers as logical constructors, strings, lists, tuples and mutable references. The producer traverses these values and names each reference cell once. An internal marker lets the traversal retain aliases and back edges. It restores the cells after each traversal. The producer refuses unsupported value forms. The largest saved syntax exceeded the tree evaluator's call-depth limit during parsing. The build host calls the compiler's native implementation of the same S-expression parser and translates the result to evaluator constructors. The target application needs no such parser binding. [Build host](logical_bound_main.mdk.txt) · [Source and destination constructor plans](logical_schema.mdk.txt)

The input installation passed all 60 freshness checks. The ordinary CLI and the experimental reader produced identical plans for all 3,079 constructors. Each constructor must match the consumer by owner, ordinal and arity. Only an unambiguous producer spelling can abbreviate a qualified constructor. Lists use the reserved list representation independently of user-defined constructors named `Nil`. The current encoder targets the 64-bit little-endian v4 runtime layout. It creates fresh graph roots per record and packs them using the previous immutable-sharing encoder. Two complete generations produced byte-identical graph files and compact sections totaling 7,025,931 bytes, with 300 shapes and 8,596 pooled literals. [Producer](produce.py.txt) · [Encoding](records.py.txt) · [Compact format and reader](../2026-12-04-compact-library-records.G8IuhyXU/REPORT.md)

| Checked input | Records | Native and generated node pairs compared | Distinct mutable cells |
|---|---:|---:|---:|
| Module facts, two profiles for 59 modules | 118 | 493,797 | 6,294 |
| Module syntax | 59 | 458,456 | 0 |
| Prelude facts, declarations and elaboration | 3 | 126,496 | 378 |
| Embedded package interface | 1 | 20,724 | 0 |

An independent comparison followed every reachable reference, compared literal bytes and required a bijection for mutable cells. The independent native package reader and all 59 native module-facts readers supplied reference objects for this comparison. The raw-versus-compact audit visited 773,195 cells and 1,106,104 links, including 333,090 repeated references. Separate instantiations retained all 6,672 mutable cells independently on x86-64 and emulated ARM64, with and without interior pointers. The x86-64 interior-pointer arm also enabled incremental collection. [Comparison](compare.py.txt) · [Per-input results](graph-comparisons.tsv)

The ordinary installed CLI, the disabled image and the generated image agreed on stdout, diagnostics, termination and link receipts across 35 edited-installation controls. These cover missing, torn and stale files, relocation, strict mode, a private sibling, policy denial, async, polymorphic imports and restoration. Both profiles exercised the canonical checked records in a second comparison. The browser profile refused an ungranted Env operation with identical diagnostics and no execution receipt. Monolithic CLIs with the same record coverage took 142.99 ms (generated) and 146.67 ms (observed native records) for four imports on the default profile, and 147.05 and 143.90 ms on the browser profile. These are medians of nine processes per arm. [Fallback results](fallback.tsv) · [Profile controls](profiles.tsv) · [Profile wall times](profile-times.tsv)

## Typed Medaka consumer

A separate experiment generated ordinary Medaka constructors for the twelve module interfaces loaded by the fixture. The existing decoder still verifies the header, digest, section length and target join. An exact module name and section-text match selects the generated function. Each invocation binds the caller's module key and a fresh serial and allocates its own reference cells. The generator shares repeated expressions of known concrete types within one read. A polymorphic empty registry can appear at several different types and must retain its contextual type. [Source generator](source-factory.py.txt) · [Codec](prepared_module_facts.mdk.txt) · [Driver change](factory-interface.patch.txt)

All 24 sections re-encoded byte-for-byte identically to the ordinary decoder. Changing the spelling of an otherwise valid path section and recomputing its digests made only path use the ordinary decoder. A damaged path interface also prevented dependent fs from using its generated facts. A reference shared within the file-mode write permission scheme remained shared, and changing it left a second consumer's copy intact. [Round-trip check](factory_roundtrip.mdk.txt) · [Mutable identity check](factory_laws.mdk.txt) · [Installation controls](factory-controls.tsv)

Across nine shuffled CPU 8 rounds the four-import median fell from 217.60 to 167.81 ms. Across five CPU 6 rounds median instructions fell from 827.26 to 600.17 million. The no-import control took 79.66 and 77.41 ms. The monolithic twelve-module executable was 29,698,416 bytes, up from 21,655,024 for the two-module pilot. The twelve-module source alone totaled about 3.1 MiB. This makes source generation a working typed consumer, with a substantial size cost for partial coverage. The compact consumer still uses research-only compiler hooks. A production integration has to account for the compiler fingerprint, build order and the actual consumer's constructor plan. [Wall samples](factory-wall.tsv) · [Counters](factory-counters.tsv) · [Startup issue](https://github.com/MedakaLang/medaka/issues/4630)

## Reproduction on Linux x86-64

Use the pinned source checkout with its native compiler and emitter. Build and extract its distribution. Set SRC, DIST and REPORT to absolute directories. Set WORK to a new scratch directory on disk. Set COMPACT to the sibling report directory named in the command below. Use clang 21, Boehm GC and liblz4 for the compact encoder. The objects step builds only the existing experimental consumer, the ordinary package, the runtime and a reader for the package's public interface field. The producer can also run independently on a .mdkp from the matching package build.

~~~sh
mkdir "$WORK"
COMPACT="$REPORT/../2026-12-04-compact-library-records.G8IuhyXU"
python3 "$REPORT/consumer.py.txt" objects "$SRC" "$DIST" "$WORK/objects"
python3 "$REPORT/produce.py.txt" "$SRC" "$DIST" "$WORK/objects/embedded.mdkp" "$WORK/generated" --target-compiler "$WORK/objects/compiler"
python3 "$REPORT/consumer.py.txt" link "$SRC" "$DIST" "$WORK/objects" --compact "$WORK/generated/compact"
python3 "$REPORT/profiles.py.txt" "$SRC" "$DIST" "$WORK/objects/prepared-medaka" "$WORK/profiles"
python3 "$REPORT/../2026-12-03-installed-library-environment.0jteqh2r/controls.py.txt" "$SRC" "$DIST" "$WORK/objects/prepared-medaka" "$WORK"
python3 "$COMPACT/link.py.txt" "$SRC" "$DIST" "$WORK/objects" "$WORK/generated/compact" "$WORK/release"
python3 "$COMPACT/qualified-run.py.txt" "$SRC" "$DIST" "$WORK/release" "$WORK/cpu10" --cpu 10 --fixed
python3 "$COMPACT/qualified-run.py.txt" "$SRC" "$DIST" "$WORK/release" "$WORK/cpu8" --cpu 8
python3 "$REPORT/factories.py.txt" "$SRC" "$DIST" "$WORK/generated" "$WORK/objects" "$WORK/factories"
taskset -c 8 python3 "$REPORT/factory-trial.py.txt" "$WORK" "$SRC" "$DIST" "$WORK/factories/medaka"
taskset -c 6 python3 "$REPORT/factory-counts.py.txt" "$WORK" "$WORK/factories/medaka"
~~~

The optional native-graph comparison takes the generated records directory followed by one or more independent native reference directories. Their union must cover all inputs. For both native and emulated graph audits, use the offset packer in the installed-environment report on the generated raw records, then use the compact report's audit and cross-build drivers. The profile driver accepts a same-coverage native-record executable as its optional final argument.
