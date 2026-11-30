# Resolving lexical variables once

Each local value occurrence can return as soon as its enclosing scope binds its name. Every value error that follows applies only to a nonlocal spelling. Checking the same scope again in each guard consumed extra map lookups. The four-import linked VM saved 1.36 million instructions. Its median startup rose from 272.944 to 292.502 ms on this shared host. The change improves resolver work without establishing a wall-time gain. [MedakaLang/medaka#4792](https://github.com/MedakaLang/medaka/issues/4792)

## Scope lookup

The parent is `6ab04737bf769f48261754ed383696991b1a6cce`. Build the [probe](probe.mdk.txt) as a compiler entry twice with the same native host compiler, changing only the resolver source. Each file declares `zero = 0` and 400 distinct definitions of `fN a b c d e`. The local body adds `a, b, c, d, e, b, a, e`. The module-level body adds eight references to `zero`. The mixed body alternates the local references `a, c, e, a` with `zero`. Run each native executable three times on CPU 9 with a 256 MiB initial heap. All resolved without errors. Hardware counts include parsing and desugaring. Allocation snapshots bracket only resolution. [Samples](resolver.tsv)

| Names | Median instructions before | Median instructions after | Resolver bytes in either build |
|---|---:|---:|---:|
| locals | 64,296,994 | 62,440,394 | 3,806,992 |
| module | 72,057,362 | 69,689,721 | 4,318,400 |
| mixed | 68,402,971 | 66,186,557 | 4,068,832 |

## Whole command

Build both CLIs with `make medaka`. Run the four-import fixture using each checkout's own `MEDAKA_ROOT`, strict freshness and required VM linking. Alternate the arms on CPU 7 with a 2 GiB initial heap. Nine elapsed-time rounds and five separate instruction rounds per engine produced `hi`, one prescan and one module typecheck. VM instructions fell from 987,755,325 to 986,394,878. Eval instructions fell from 1,177,773,027 to 1,176,382,992, with median time of 321.398 and 321.612 ms. [Full samples](startup.json)

All 49 resolver sibling tests passed. The two compilers agreed on stdout, stderr and exit status for 115 CLI JSON checks from the module resolver, single-file resolver and reference corpora. They rejected 43. Absolute checkout prefixes in diagnostics were normalized before comparison.
