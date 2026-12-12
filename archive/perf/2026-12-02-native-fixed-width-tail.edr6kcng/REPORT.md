# Stack use across fixed-width callback returns

A function that returns a fixed-width integer can tail-call a runtime-selected closure whose result travels as a tagged word. A specialized worker that converts that result keeps a native frame alive per iteration. The revised emitter uses the ordinary boxed function body for this case. The failing paths now issue LLVM `musttail` calls.

## Native stack

The programs alternate between a named function and a callback, adding one each time around the loop. Each binary reads its iteration count at run time. The previous emitter came from `83a745ebfa9a510c9b3fd8a2d82f942e50cbc540`. Both arms used the same Medaka build driver with the selected emitter supplied through `MEDAKA_EMITTER`. Massif measured the maximum `mem_stacks_B` sample with `--stacks=yes --time-unit=i`. The table gives bytes for the whole process.

| Type | Previous, 128 | Previous, 8,192 | Revised, 128 | Revised, 8,192 |
|---|---:|---:|---:|---:|
| U64 | 734,384 | 1,244,920 | 729,184 | 748,464 |
| U32 | 728,744 | 1,120,640 | 728,744 | 729,184 |
| I32 | 728,744 | 989,584 | 728,744 | 729,184 |

At ten million iterations each revised executable printed `9999999`. The checked-in native tests also reproduce stack exhaustion with the previous emitter for a U64 callback and a single-argument I32 callback that shadows a conversion name. Both tests complete at the native test runner's `-O0` and `-O2` settings.

Retaining the specialized I32 argument while returning a word fixed the optimized command-line example, but still overflowed in the `-O0` shadowing test. Each iteration passed through an optional tail call. Keeping the ordinary entry gives this indirect call the same guaranteed tail transfer as a boxed integer function.

## Arithmetic control

A self-recursive accumulator for each of U64, U32 and I32 still produced byte-identical LLVM for its wrapper and raw worker. Each printed `1000000` at depth one million. Its body was `kernel n x = if n == 0 then x else kernel (n - 1) (x + 1)`, with a signed declaration of type `Int -> T -> T`.

To repeat the stack measurement, copy a probe to a `.mdk` file, build with `medaka build --keep-ir`, and pass 128 or 8192 as the executable's argument under Massif. [U64 probe](u64.mdk.txt), [U32 probe](u32.mdk.txt), [I32 probe](i32.mdk.txt).
