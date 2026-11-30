# Fewer allocations when reading stdlib declarations

Retaining the source string in the S-expression cursor allows it to slice
unescaped atoms and skipped subtrees without constructing an intermediate
byte block. The source and byte block live for the lifetime of one cursor.
Quoted escapes still decode through a new buffer. A caller that advances the
cursor into a multi-byte character still gets the original lossy decoding.

## Installed files

Compared with `f6a4c5fa5`, decoding all 2,091 declarations in eleven
installed stdlib files allocated 10,540,144 bytes instead of 11,793,472
(10.6% less). Median instructions across five alternating rounds fell from
135.67 million to 131.03 million (3.4%). Decoding the facts files for the same
eleven modules allocated the same 46,550,672 bytes in both arms.
[Individual samples](reader.tsv)

In each checkout, build the [probe](profile_reader.mdk.txt) as a
`compiler/entries/` module using the same host compiler. Pass it the
`.mdkd` files for string, io, list, path, fs, array, u8, bytes, regex, json and
map in that order, then repeat with `.mdki`. Measure with
`GC_INITIAL_HEAP_SIZE=268435456 perf stat -e instructions:u` on one CPU.
The probe reports the number of decoded declarations or module sections and
the allocation difference between the two snapshots around all eleven reads.

## Linked CLI

Run `medaka run --engine vm test/stage_count_fixtures/startup4.mdk` against
each checkout's own installed interfaces and repeat with `--engine eval`.
On CPU 9 with a 2 GiB initial GC heap, strict source freshness and required VM
linking, alternate arms for nine elapsed-time rounds and five separate
instruction rounds. Both printed `hi` and recorded one parsed and one
typechecked module. [Samples and stage counters](startup.json)

| Engine | Median milliseconds before | Median milliseconds after | Median instructions before | Median instructions after |
|---|---:|---:|---:|---:|
| VM | 301.692 | 288.640 | 1,244,129,327 | 1,236,839,925 |
| Eval | 339.014 | 324.040 | 1,560,828,867 | 1,546,242,578 |

The four-import VM is still above its 100 ms startup target on this host.
Shared build activity affects wall time. [MedakaLang/medaka#4792](https://github.com/MedakaLang/medaka/issues/4792)

## Reader agreement

Enumerating all strings of up to four symbols from the eleven-symbol
alphabet of parentheses, space, quote, a, semicolon, beta, backslash, newline,
a four-byte fish character and zero gave identical tree-reader values or
diagnostics. At every byte offset from zero through one past the end, fresh
parent and candidate cursors produced identical atom text, skipped text,
refusal state, end state and offsets. The comparison visited 117,860 offsets.
Unicode atoms, nested preserved text and a read starting inside a codepoint
also have permanent cases in the reader's test sibling.
