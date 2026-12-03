# First source run with an installed library environment

An installation containing prepared declarations, type interfaces, prelude trees and native-package metadata ran the four-import program in 117 ms on first use. The draft distribution took 158 ms in the same cohort. Fibonacci 25 took 46 ms with the prepared installation, 68 ms with the draft and 2.97 ms natively. These are minima from the first three fresh processes on the shared Linux host. The default-switch targets are under 100 ms for four imports and at most ten times native for Fibonacci 25. Both remain open.

## Public command

The full CLI and its installation came from rehearsal source `0f53298ece21d92d58f792e0d36cb6e9c27b8862`. The unmodified release executable SHA-256 was `1bb5affa75e991b377d083f1eb6442efd735880bcc13210ddc58a01307d194e7`. The experiment linked the same native package and used the release identity for its unchanged on-disk interface formats. The producer and consumer share a single instrumented CLI object compiled at `-O2`. The experiment and the release use different link recipes. Disabling the image inside the experimental binary gives a same-object control. The experiment is local to Linux x86-64 and has its own build procedure.

A build-owned input imported all 58 ordinary stdlib modules. It also reached runtime. This produced 59 parsed modules, 59 type interfaces, three prelude records and one native-package interface. The 28,194,140-byte offset image increased the experimental CLI to 49,416,240 bytes compared with the release's 25,396,568 bytes. The process materializes only the records it requests. The six programs below contributed no build data. They ran through bare `medaka run`, with ordinary collector settings and no timing-time environment overrides in the release and all-enabled arms.

| Program | Release median ms | Image disabled ms | Modules and package ms | Prelude alone ms | Full image ms | Full image / release instructions, millions |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Four imports | 187.19 | 214.27 | 142.11 | 196.70 | 134.29 | 421 / 749 |
| Fibonacci 0 | 72.17 | 67.79 | 64.12 | 60.01 | 50.80 | 158 / 230 |
| Fibonacci 25 | 79.31 | 79.89 | 75.83 | 61.06 | 58.34 | 253 / 325 |
| Async main | 187.88 | 200.10 | 157.02 | 192.11 | 156.77 | 510 / 765 |
| Regex survey | 200.20 | 195.46 | 186.37 | 194.13 | 157.29 | 700 / 941 |
| TOML survey | 237.49 | 272.11 | 209.10 | 226.23 | 192.00 | 844 / 1,051 |

Each wall figure is the median of nine shuffled fresh-process rounds. Hardware instructions are medians of three separate runs. Each program also had a proof run that checked stdout, stderr, exit status, the linked user-only route and image-use tracing. Four imports used 26 records, Fibonacci used four. Native Fibonacci 25 had a 4.15 ms median. Box load varied between cohorts. [All-module samples](all-modules.tsv) · [Benchmark](measure.py.txt)

## What is reusable

Installed module syntax requires the exact source, physical module name, writer identity and syntax-file bytes. Type facts are keyed after the existing module-key, join, section-length and digest checks. The saved module carries a blank key and serial. Each hit takes its caller's current key and gets a new module serial. The immutable declaration trees retain the library bodies used by async dispatch, target checks and test siblings.

The prelude declarations keep their binder counts and bases. The existing reader reserves and relocates them at the point of demand. Elaboration and type-interface hits recheck the caller's key gate. The package uses the exact interface text linked into the executable. The regular whole-stdlib source applicability check still runs.

An offline producer visits strings, numbers, tuples and constructor layouts found in its own generated code. It rejects unsupported objects. The packed form uses offsets without native pointer relocations. On load, immutable syntax and package records go into registered static segments. Type interfaces contain mutable inference cells. Each read reconstructs those records in fresh collector-managed allocations, preserving shared occurrences within that read. There is no reader for user-supplied native snapshots. [Compiler hooks](compiler-hooks.patch.txt) · [Capture](capture.c.txt) · [Encoding](pack.py.txt) · [Loading](load.c.txt)

A second build from the reproduction scripts generated the same 28,194,140-byte image, SHA-256 `1502c369deb4f3e94853ad047de36e623e8121383b36c70417079003614298f0`. Hydrating all 60 type interfaces twice preserved 193,102 reachable cells, 258,886 edges and 3,395 independent mutable cells in both collector modes.

## Controls and cost breakdown

- The public CLI agreed with the release on relocated installations, async dispatch, polymorphic imports, a private stdlib test sibling and a target refusal through a library function. Additional controls compared missing, torn and swapped files, strict diagnostics, the closed VM, JSON mode and changes to either prelude source with pristine side files. Observations included exit status, exact output, diagnostics and the link receipt. [Controls](controls.py.txt)
- A linked-package test supplied the original text, an equivalent alternate spelling, a changed digest, a malformed envelope and an absent package. Only the original text used the prepared result. The enabled and disabled paths returned the same outputs, diagnostics and link receipts. [Package controls](package-controls.py.txt)
- Two independent reads of the prelude type interface and the 11 four-import interfaces preserved 69,055 reachable cells and 93,254 edges. There were 24,211 shared edges and 1,545 mutable cells. Changing a cell in one read left the other intact after forced collection. Reusing the first graph for both reads failed the mutation test. The audit passed with interior pointers enabled and disabled. Memcheck found zero address errors after suppression of Boehm's conservative thread-stack scan. Undefined-value reports were disabled. [Hydration audit](audit.c.txt) · [Suppression](bdw-stack.supp.txt)
- The full installation passed a million-byte parser, a grouped SQLite query, 137 SQL parser cases, a 31,280-byte gzip round trip and comparison of the self-hosted typechecker with its native oracle. Each recorded `libraryFrames=0` and `lowered=user`. [Application results](applications.txt)
- With only module syntax and type facts prepared, four-import allocation in the research worker fell from 155.2 to 111.0 MB. Its instructions fell from 753 to 534 million. Fresh-process medians were 170.5 to 135.5 ms and 171.3 to 140.9 ms on two CPUs. The checked interfaces contributed most of the saving. [CPU 8](worker-cpu8.tsv) · [CPU 10](worker-cpu10.tsv)
- On the full CLI, preparing the 11 modules and native package reduced four-import medians from 205.0 to 142.8 ms and 202.4 to 148.4 ms on those CPUs. A separate cohort also loaded the three prelude records. [CLI CPU 8](cli-cpu8.tsv) · [CLI CPU 10](cli-cpu10.tsv) · [Prelude cohort](prelude.tsv)

Callgrind on the complete installed image attributed 28.6 million inclusive instructions to desugaring and 42.3 million to resolving modules for the four-import program. Those costs were small for Fibonacci 0. Both programs spent around 15 million inclusive instructions constructing linked Core lookup tables. Valgrind used the software SHA-256 path on this host. Its whole-source hash cost cannot be transferred directly to native hardware. The current representation repeats source and side-file bytes per record and assumes the layout of its generating CLI. A shipping implementation needs to account for installation size and ABI portability. The measurements support further work on preparing the actual library environment.

## Reproduction

Build the pinned rehearsal checkout and extract its distribution. Set `CHECKOUT` and `INSTALL` to those absolute directories and choose a new empty directory for `WORK`. The scripts require Python 3, clang-21, Boehm GC and the Linux assembler. For the timing script, `FIXTURES` contains the Fibonacci source from the release-acceptance report as `fib.mdk` and a native executable built from it as `fib-native`. Set `TMPDIR` to a writable disk-backed scratch directory. [Build](build.py.txt) · [IR hooks](inject.py.txt) · [Fibonacci fixture](https://gitlab.com/medakalang/medaka/-/blob/0f53298ece21d92d58f792e0d36cb6e9c27b8862/archive/perf/2026-12-02-linked-run-acceptance.xm1fvRlY/fib.mdk.txt)

```sh
python3 build.py.txt "$CHECKOUT" "$INSTALL" "$WORK"
python3 controls.py.txt "$CHECKOUT" "$INSTALL" "$WORK/installation/medaka" "$TMPDIR"
GC_MARKERS=1 EXPECT_INTERIOR=0 "$WORK/audit"
GC_MARKERS=1 GC_ALL_INTERIOR_POINTERS=1 EXPECT_INTERIOR=1 "$WORK/audit"
VM_MEASURE_PRELUDE=1 python3 measure.py.txt "$CHECKOUT" "$INSTALL" "$WORK/installation" "$FIXTURES" "$TMPDIR"
```

All three engine differential partitions also passed on the exact rehearsal head. That CI result covers the release code. The local controls and application runs cover the experimental installation. [Draft pipeline](https://gitlab.com/medakalang/medaka/-/pipelines/3146180985)
