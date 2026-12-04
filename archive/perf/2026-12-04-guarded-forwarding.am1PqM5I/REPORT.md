# Removing a public wrapper call when an integer literal satisfies its guard

PDS implements field and scalar arithmetic with the public U64 shifts. The full repository workload called `shiftRight` 21,245,787 times and `shiftLeft` 2,490,685 times. Every count at those call sites was a nonnegative literal. The public functions also accept dynamic counts and report the name and location of the operation on a negative count.

The compiler derives a forwarding rule from checked Core. It recognizes a primitive Int comparison of a parameter with a literal lower bound. On the other branch, the definition must pass every argument once and in the original order to a fixed head. A final source guard can select that call when it reads a proven true global. A shadowing parameter, a false global, a dynamic count or a partial application keeps the wrapper call. Linked programs read the rule from the compiled package. The package also produced rules for a decimal formatting helper and the U64 instance of `fromInt`. [The two public shift rows](shift-rows.txt)

## Application bytecode and behavior

We captured each application’s emitted bytecode at the VM loader in its installed CLI and decoded it with the compiler’s object and instruction readers. On PDS, 26 left shifts and 248 right shifts became direct VM instructions. These counts refer to the application. Each emitted runtime adapter also contains one shift. The complete object shrank from 627,457 to 592,984 bytes on the first pair of installations. In a separate ordinary project, five eligible calls used direct instructions, one dynamic count preserved an exact call and an escaping partial shift preserved its partial call. [Instruction counts](bytecode-sites.tsv) · [Capture](capture.py.txt) · [Decoder](shift_sites.mdk.txt)

Native, tree evaluator, closed VM and linked VM agreed on side-effect order, numeric conversions, shifts by zero, 63, 64 and 80, passing a partial application to another function, and both outcomes of a guarded call. Left and right negative counts reported the original panic at lines 172 and 184 of u64.mdk. Negative integer conversion kept its diagnostic in both VM routes. The unit test also rejected a temporary mutation that ignored a shadowing parameter. [Controls](controls.py.txt)

The final release pair reproduced every application and runtime-adapter instruction count in the table. PDS bytecode shrank from 627,865 to 593,528 bytes and the public test program from 15,075 to 14,701 bytes. Each installed compiler carried its own native package. The new reader retains the earlier package forms. An older reader explicitly rejects a package containing the new guarded row when the two generations are manually linked together.

## Installed VM on the current U64 runtime

The baseline source was `3c07dbddd3fc20ce09a7034154016506e4ed6075`. The measured candidate source was committed as `059dbab26a1c8d9f010572cd033db8505706ec17`. The binaries were packaged before that commit. Both release builds included the fused U64 interpreter and 60 installed library interfaces. The baseline CLI had SHA-256 `0a365ed24b0da44b4b033deed81cf77ba1968cfc7d38d8930b81a3cff5708bc9`. The candidate hash was `8716c0003f2147f3b0fcafc2daa451d546f8eb379a90666b9ca97c1ff703e8e8`.

The seven-pair elapsed medians below include reading, checking, compiling and running the source in a fresh process with ordinary GC on CPU 8. Five separate pairs on CPU 6 measured user instructions and cycles with one collector marker. Both arms used the linked VM and verified the expected output each time. The representative PDS run used fewer instructions with almost identical elapsed medians on the shared machine. [Elapsed samples](wall.tsv) · [Hardware counters](instructions.tsv)

| Program | Baseline wall | Candidate wall | User instructions | User cycles |
|---|---:|---:|---:|---:|
| Full PDS | 11.094 s | 9.655 s | −6.14% | −3.74% |
| Representative PDS | 5.373 s | 5.362 s | −5.54% | −7.29% |
| Four imports | 190.3 ms | 190.8 ms | +0.02% | +0.50% |
| Typed Fibonacci 25 | 70.5 ms | 70.0 ms | +0.08% | +4.14% |
| SQL, 137 expectations | 1.391 s | 1.437 s | +0.08% | −0.37% |
| Gzip, 64 KiB | 1.016 s | 1.002 s | +0.98% | −1.33% |

Fifteen further pairs on CPU 7 checked the generic, dictionary-dispatched Fibonacci and gzip. Fibonacci used 6.99% fewer instructions and 6.73% fewer cycles in this cohort. Gzip used 0.66% fewer instructions and 0.25% more cycles. Layout-sensitive workloads have varied across builds and CPUs. [Control samples](generic-controls.tsv) · [Control driver](https://gitlab.com/medakalang/medaka/-/blob/92079336be313208f6932f61d9ca22d91bf0a04c/archive/perf/2026-12-04-prepared-layout-collisions.B0WFDGNY/distribution.py.txt)

## Development measurements

A feasibility trial rewrote 274 constant-count calls in a scratch copy of PDS to the existing shift primitives. With the fused U64 interpreter, three counter pairs reduced median instructions from 109.09 to 102.40 billion on the full run and 47.86 to 45.23 billion on the representative subset. Both transcripts matched their native references. This trial established the available work before the compiler change. [Counters](literal-trial-instructions.tsv) · [Elapsed samples](literal-trial-wall.tsv)

The first installed compiler comparison used the ordinary public PDS sources and the interpreter immediately before U64 fusion. Across five pairs, median full PDS instructions fell 2.53% and representative instructions fell 2.33%. The full wall median went from 12.86 to 12.75 seconds, and the representative median from 6.63 to 6.29 seconds. The four-import control used 0.03% more instructions and its wall median increased from 210 to 243 ms in this cohort. Gzip output, the 137 SQL parser expectations and both native PDS transcripts matched in each round. [Counters](before-u64-fusion-instructions.tsv) · [Elapsed samples](before-u64-fusion-wall.tsv)

## Reproduce

Use separate worktrees for the baseline and candidate. In each, run two generations of `FORCE_EMITTER_REBUILD=1 make medaka`, then `sh scripts/make_dist.sh "$DIST"` with a separate output directory. Extract each distribution and set `BASE` and `CANDIDATE` to the absolute directories containing the installed CLIs. The measurement reads the PDS, SQL, gzip and startup sources from the candidate worktree `SRC`. `REPORT` names this directory. Use new scratch directories for the inputs and results. The hardware measurements require Linux perf access on the selected CPU. [Fixture and measurement scripts](../2026-12-04-vm-integer-externs.GAxsNgHp/REPORT.md)

```sh
DRIVERS="$SRC/archive/perf/2026-12-04-vm-integer-externs.GAxsNgHp"
python3 "$DRIVERS/inputs.py.txt" "$SRC" "$BASE" "$INPUTS"
python3 "$DRIVERS/measure.py.txt" "$SRC" "$BASE" "$CANDIDATE" "$INPUTS" "$INPUTS" "$COUNTERS" --mode hardware --cpu 6 --rounds 5
python3 "$DRIVERS/measure.py.txt" "$SRC" "$BASE" "$CANDIDATE" "$INPUTS" "$INPUTS" "$WALL" --mode wall --cpu 8 --rounds 7
mkdir "$PUBLIC"
for name in positive negative conversion conditional; do cp "$REPORT/$name.mdk.txt" "$PUBLIC/$name.mdk"; done
cp "$REPORT/medaka.toml.txt" "$PUBLIC/medaka.toml"
python3 "$REPORT/controls.py.txt" "$BASE" "$PUBLIC" "$BEFORE_CONTROLS"
python3 "$REPORT/controls.py.txt" "$CANDIDATE" "$PUBLIC" "$AFTER_CONTROLS"
cmp "$BEFORE_CONTROLS/closed-conversion-error.txt" "$AFTER_CONTROLS/closed-conversion-error.txt"
cmp "$BEFORE_CONTROLS/require-conversion-error.txt" "$AFTER_CONTROLS/require-conversion-error.txt"
```

For the bytecode census, create a separate `DECODER` project using the two backend modules from `SRC`. These compiler modules use internal integer conversions, so the decoder gets its own project manifest. The program under test uses the ordinary public manifest. The loader capture runs it to completion in GDB.

```sh
mkdir -p "$DECODER/backend"
printf '%s\n' '[project]' 'name = "decode_sites"' 'allow-internal = true' > "$DECODER/medaka.toml"
cp "$SRC/compiler/backend/bc_object.mdk" "$SRC/compiler/backend/bc_isa.mdk" "$DECODER/backend/"
cp "$REPORT/shift_sites.mdk.txt" "$DECODER/sites.mdk"
"$CANDIDATE/medaka" build "$DECODER/sites.mdk" -o "$DECODER/sites"
python3 "$REPORT/capture.py.txt" "$CANDIDATE" "$PUBLIC/positive.mdk" "$DECODER/public.bco"
python3 "$REPORT/capture.py.txt" "$CANDIDATE" "$SRC/pds/test/repo_vectors_main.mdk" "$DECODER/pds.bco" "$SRC/pds/test/vectors/repo_reference_corpus.txt"
"$DECODER/sites" "$DECODER/public.bco"
"$DECODER/sites" "$DECODER/pds.bco"
```
