# Packed syntax for module interfaces

The startup experiment used a smaller representation for the syntax shared inside a module’s facts section. It reduced reader allocation and improved three installed workloads. We rejected the format for production because the four-import acceptance command became slower with the default collector. No installed format change follows from these results.

## What changed

Each section stores one atom or list per distinct immutable subtree in postorder. A list refers to its children by their earlier positions. The decoder checks lengths, reference bounds, reachability, depth and expansion before passing the reconstructed syntax to the ordinary typed reader. Every scheme still goes through that reader’s usual inference-cell allocation. The reader retained the existing file header, profile selection and typed verification.

The 58 installed module interfaces contained 116 sections and shrank from 3,839,082 to 1,514,867 bytes. Decoding and canonically re-encoding each section reproduced its original syntax. Independent Python and Medaka writers agreed on the bytes for every section. For eleven startup libraries, typed reading allocated 42.92 MB with text and 31.89 MB with packed syntax. Median whole-reader instructions fell from 127.86 to 89.52 million using a 256 MiB initial heap. A separate prelude trial reduced decode allocation from 6.53 to 4.83 MB and reproduced the same encoded prelude. The CLI comparison used an ordinary prelude on both arms. [File sizes](sizes.tsv), [module reader samples](reader.tsv), [prelude samples](prelude.tsv)

For comparison, OCaml 5.3 reads a marshalled module name and typed signature from its compiled interface. Its native unmarshaler reads the header, allocates storage, and fills the result using an explicit stack. Our experiment still materialized an intermediate syntax tree. [OCaml interface reader](https://github.com/ocaml/ocaml/blob/5.3.0/file_formats/cmi_format.ml), [OCaml unmarshaler](https://github.com/ocaml/ocaml/blob/5.3.0/runtime/intern.c)

## Installed VM

The two installations used the same compiler binary built from `88d073000e` with the experimental reader, the same native package and 59 fresh interfaces. Only the module interface representation differed. All five programs printed their expected output. Both arms linked the package, lowered user code and reported identical stage counts. Times are medians of 15 randomized fresh processes pinned to CPU 7. Seven separate rounds supplied median hardware user instructions. The ordinary collector settings were in effect. [Installed samples](installed.tsv)

| Program | Plain ms | Packed ms | Plain million instructions | Packed million instructions |
|---|---:|---:|---:|---:|
| Hello | 56.9 | 56.9 | 236.8 | 236.8 |
| Four collections | 115.4 | 114.6 | 483.2 | 465.5 |
| fs, regex, json, map | 183.0 | 195.3 | 866.8 | 910.6 |
| Regex port | 190.6 | 186.9 | 1,029.7 | 1,003.0 |
| TOML port | 205.4 | 201.5 | 1,127.9 | 1,108.7 |

Two debugger runs stopped at the second garbage collection of the four-import command. In the plain run the allocating thread was building a map in the graph preamble. In the packed run it was validating published bindings. The collector reported mark-stack growth in the latter run. Collector timing logs from separate runs showed 13.2 ms and 27.7 ms of stop-the-world marking respectively. A separate randomized comparison recorded mark-stack growth in five of five ordinary unpinned packed processes and one of five plain processes. With one marker thread neither arm grew its mark stack. With a 256 MiB initial heap the packed arm saved 36.7 million instructions. These configurations explain why the isolated reader and installed command can give opposite results. [Collector measurements](collector.tsv)

The four-import regression persisted when the validator changed to a bounded-stack traversal. [Published-row measurements](../2026-12-01-published-row-stack.7FDrQw/REPORT.md)

## Reproducing the reader

Copy the [experimental reader](reader.mdk.txt) into the compiler’s types directory as `packed_fact_syntax.mdk` at revision `88d073000e` and apply the [codec change](codec.diff.txt). Build and install the compiler and run `medaka interface write --stdlib` on its ordinary stdlib. Run `python3 pack.py.txt INSTALLED_STDLIB OUTPUT_DIR` from this report’s checkout. Substitute the resulting module files in a second copy of the installation. Run the [typed reader](read-facts.mdk.txt) over string, io, list, path, fs, array, u8, bytes, regex, json and map in that order. The [round-trip entry](roundtrip.mdk.txt) prints the SHA-256 of each section’s canonical typed encoding. The [independent Medaka writer](writer.mdk.txt) takes parsed syntax. [Python encoder](pack.py.txt)
