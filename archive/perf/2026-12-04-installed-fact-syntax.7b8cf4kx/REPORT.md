# Precomputing syntax for installed module interfaces

Precomputing the syntax of module interfaces saved 44.5 million user instructions when running the four-import startup fixture. The time saving varied between CPUs and the executable grew by 9,667,752 bytes. We parked this representation.

## Four-import startup

Each cell is the median of fresh invocations of bare `medaka run test/stage_count_fixtures/startup4.mdk` using an installed distribution. Both builds used clang 21.1.8, the stage B module partitioner (1,448 partitions), ThinLTO and the same stdlib package. We shuffled the order of the arms and workloads within each round. Wall time used seven rounds and ordinary collector settings. Five separate hardware-counter rounds used one GC marker. Peak RSS used two ordinary runs. The executable sizes were 25,471,560 and 35,139,312 bytes. [CPU 6 samples](cpu6.tsv) · [CPU 8 samples](cpu8.tsv)

| CPU | Wall, ordinary reader → prepared | User instructions | Peak RSS |
|---|---:|---:|---:|
| 6 | 203 → 191 ms | 713.64 → 669.15 M | 152.5 → 158.5 MiB |
| 8 | 191 → 192 ms | 713.63 → 669.15 M | 152.7 → 158.4 MiB |

The shipped executable served as a third control and retired 713.65 M instructions on both CPUs. A fourth arm kept the larger binary but disabled the prepared lookup. A no-import Fibonacci invocation retired about 230 M instructions in every arm. On CPU 8, async, regex and TOML saved 29.9 M, 29.9 M and 31.7 M instructions respectively. Allocation measurements on an unpartitioned build showed four-import GC allocation falling from 161.4 to 144.6 MB, while live malloc storage grew from 0.09 to 3.35 MB. The prepared syntax stays live for the process. [Allocation samples](memory.tsv)

## What was prepared

The generator read 118 sections from 59 installed module interfaces. It checked the digest, section lengths and canonical text, then emitted pool offsets and syntax nodes. At run time the ordinary interface checks execute first. An exact section-text match enables the prepared form, and a miss runs the usual parser. Both feed the same typed decoder. Re-rendering every prepared section reproduced the installed CLI's interface output, with combined SHA-256 `4ab6d16bbee3c3048779dd6236e17dccd45ab1417822f9e9fabec4ca22951666`. Fifteen controls covered a relocated installation, changed source, damaged interfaces, an equivalent noncanonical spelling, and the linked and fallback paths. [Generator](prepare.py.txt) · [Runtime experiment](syntax.c.txt) · [Interface check](interfaces.py.txt) · [Command controls](controls.py.txt)

## Reproduction

Build and package `bc85c23715a48970a0944254b00b25e0e99232da`. Set `SRC` and `INSTALL` to the absolute checkout and extracted distribution. Use the integer study's fixture, object and counter builders to prepare `FIX` and `OBJ` (the counter builder writes the matching build stamp). Set `TRIAL` to an empty directory and `LINK` to a new path. Run the following from this report directory. [Fixture and object builders](https://gitlab.com/medakalang/medaka/-/tree/66cfeb0cda7e58181add543738344394009521a3/archive/perf/2026-12-04-vm-integer-externs.GAxsNgHp) · [Release link driver](link.py.txt) · [Measurement driver](measure.py.txt)

~~~sh
cp syntax.c.txt "$TRIAL/syntax.c"
python3 prepare.py.txt "$SRC" "$INSTALL" "$OBJ" "$TRIAL"
python3 link.py.txt "$SRC" "$OBJ" "$TRIAL" "$LINK"
python3 interfaces.py.txt "$INSTALL" "$LINK/prepared/medaka"
python3 controls.py.txt "$SRC" "$INSTALL" "$LINK/prepared/medaka" "$TRIAL"
python3 measure.py.txt "$SRC" "$INSTALL" "$LINK/common" "$LINK/prepared" "$FIX" "$TRIAL/cpu6" --cpu 6
python3 measure.py.txt "$SRC" "$INSTALL" "$LINK/common" "$LINK/prepared" "$FIX" "$TRIAL/cpu8" --cpu 8
~~~
