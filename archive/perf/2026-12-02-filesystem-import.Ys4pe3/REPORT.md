# Filesystem imports in the linked VM

The four-import program started in 152.6 ms, down from 166.6 ms, and allocated 13.7 MB less before its first print. A program importing only `fs` also got faster. A program importing both `fs` and `io` paid an additional 4.9 million instructions (1.2%) for the new dependency. [Paired samples](samples.tsv) · [Allocation samples](allocation.tsv)

The baseline is `68d9ea1e293d741bb12871c1d990ea37db7509ba`. In `2c1eaf378c953a2a6bc926225f07716718600351`, `fs.replaceDurably` imports the private file writer from `file_mode`. The `io` module re-exports all three existing names. Previously importing `fs` brought `io.runVerb` and its call to the native-only `runCommand` into the module graph. This triggered a dispatch reachability search even for an entry that printed a constant.

| Program | Baseline ms | Revised ms | Baseline instructions, millions | Revised instructions, millions |
|---|---:|---:|---:|---:|
| Four-import startup | 166.6 | 152.6 | 693.70 | 626.99 |
| Import only fs | 99.4 | 92.2 | 414.16 | 375.88 |
| Import only io | 73.9 | 75.7 | 300.81 | 302.90 |
| Import both | 100.0 | 101.0 | 414.27 | 419.13 |
| Fibonacci 25 | 64.4 | 65.4 | 338.14 | 338.20 |
| Regex census | 173.1 | 170.3 | 859.46 | 859.59 |
| TOML grouping | 208.9 | 210.5 | 988.99 | 989.06 |

Build each checkout with `make medaka` and give each installation its own binaries, stdlib and runtime. Run `medaka interface write --stdlib` inside each. The baseline produced 59 interfaces and the revision produced 60. On Debian x86-64 with Clang 21.1.8, run `taskset -c 9 python3 paired.py.txt BASE_INSTALL NEW_INSTALL CHECKOUT SCRATCH` with absolute paths. Each fresh process uses a 2 GiB initial GC heap and requires VM package linking. The script checks every exit and output. The table gives medians of 21 shuffled wall-time rounds and seven hardware-counter rounds after two warmups. [Benchmark](paired.py.txt)

For allocation, replace the four-import fixture's main with `main = println (floatToString (allocBytes ()))`. All five runs per arm gave 166,944,208 bytes before and 153,206,848 after. The no-import control went from 53,823,872 to 53,837,712 bytes.

A separate experiment replaced verified library bodies with literals. Callgrind attributed about 75 million of the 84 million saved instructions to the target check. That experiment gave incorrect type errors for an async program and a stdlib test sibling. The dependency change preserves target checking and both programs run correctly. The evaluator and VM also both retained the same refusal for a reached `io.runVerb`, replaced an existing file with the requested contents and mode 0600, and narrowed an existing private-write target from 0644 to 0600. The stdlib assertion counts cover the three moved examples on the evaluator, native compiler and Wasm.
