# Regions outside the compiler: every function a checked region, a region per request, and a placement read from a census

**Status:** CLOSED RECORD.
**Date:** 2026-12-30
**Outcome:** improvement measured on two of three programs; the third is a recorded case where a region does not pay. Nothing is turned on by default.
**Sources:** base `f07b7b84abc1a0ee2e3c02964d0759bbaeaf5339`; candidate is the branch `regions/outside-the-compiler` at the commit that adds this report.
**Related work:** the design, [RUNTIME-REGIONS-DESIGN.md](../../../docs/design/RUNTIME-REGIONS-DESIGN.md) §12; the earlier reports [runtime regions in the compiler](../2026-12-28-runtime-regions-in-the-compiler.gJN9M2/REPORT.md) and [the region extent census](../2026-12-28-region-extent-census.HNZp1e/REPORT.md).

## Conclusion

Run-time regions were in the tree for five hand-placed sites of the compiler. This
work asks what they do for other programs, with no surface added to the language: a
build switch, `MEDAKA_REGION_FUNCTIONS`, wraps chosen functions in a region, and the
runtime counts by function name.

1. **The runtime holds on programs it was not written for.** With every function a
   region under the check (`MEDAKA_REGIONS_VERIFY=1`), 182 of the 183 files of
   `stdlib/` report what they report plain, and all 378 single-file programs of
   `test/engine_fixtures` print what they print plain: 162,076,247 and
   2,277,471 regions. The compiler built with every function a site checks its
   own source to the same output with regions at 761 of its functions
   (3,149,198 regions), under the check as well. No run used a cell its region had freed.
2. **Two faults were found, neither a missed cell.** `allocBytes` read the
   collector's count alone, so allocation inside a region read as zero
   (`stdlib/benchmark_test.mdk`); it now counts a cell where it is built, arena or
   heap, and not the copy an exit makes of it. And a region holds
   everything allocated inside it until it closes, so one around a whole run holds
   the run's total allocation: `stdlib/json_test.mdk` allocates 3.6 GB, peaks at
   295 MB plain, and passed 8 GiB with a region around its test runner. That is a
   property of regions and a constraint on where one may be placed, not a fault to
   fix.
3. **A region per request pays.** The PDS request driver, 9,000 requests: 2.82
   CPU-s plain, 2.30 with one region around each request (-18%), 2.14 with the
   18 sites a census chose (-24%). Each request's region allocates 350 KB on
   average and copies 1.0% of it out.
4. **A placement read from a census matches the hand-placed one.** On the
   compiler's `check` of its own source the procedure of §Method chose nine
   functions, three of which enclose the three hand-placed sites that `check`
   uses. Hand-placed: 15.05 CPU-s and 1,818 MiB. Chosen from the census:
   14.44 CPU-s and 1,508 MiB. Off: 24.89 CPU-s and 1,905 MiB on that binary.
5. **Allocation alone does not say where a region pays.** A placement chosen by
   bytes allocated made `stdlib/json_test.mdk` 18% slower: its largest allocators
   return what they build, and 41% of what their regions allocated was copied out.
   Choosing only sites that copy out under a fifth of what they allocate leaves
   that program three sites and 4% of its allocation, and its time unchanged.
6. **A build with every function a site is for the census and for tests only.** It
   runs 1.3 to 1.9 times the CPU of a plain build with regions off.

## Method and controls

**The switch.** `MEDAKA_REGION_FUNCTIONS`, read by `medaka build`
(`compiler/ir/core_region_sites.mdk`): `m.f` wraps `f` before the optimising passes,
`*m.f` wraps it as the optimiser left it, `*` wraps every function it left. A wrapper
is `regionEnter "m.f"`, the body under another name, `regionLeave`.

**The check.** A program is built twice, plain and with `*`. The second runs under
`MEDAKA_REGIONS=1 MEDAKA_REGIONS_VERIFY=1`, where an arena's addresses are never
reused and its pages are unreadable after its exit, so the use of a cell that was
left behind is a fault. Output (stdout, stderr, exit code for a fixture; the report
of `medaka test --quiet` for a library file) is compared with the plain run's.
`MEDAKA_TEST_BUILDER=0` makes `medaka test` build its test program with the tree's
own compiler, which reads the switch.

**The census and the placement.** Three runs of a program built with `*`
([place.sh.txt](place.sh.txt), [place.mdk.txt](place.mdk.txt)):

1. `MEDAKA_REGIONS_CENSUS=1`: per site, calls, bytes allocated inside them, and the
   largest call. Eligible: largest call at or under a budget, and bytes per call at
   or over a floor.
2. `MEDAKA_REGIONS=1` with the eligible sites listed: per site, bytes copied out at
   the exits. Candidates: eligible sites whose copies are at most 20% of what their
   calls allocated.
3. The census again with the candidates listed: per site, the bytes allocated
   outside every other candidate. The placement: candidates with 0.5% or more of the
   program's allocation there.

The program is then built with those names, each after `*`.

| Program | Budget | Floor | Sites censused | Eligible | Candidates | Placement | Share of allocation |
|---|---:|---:|---:|---:|---:|---:|---:|
| PDS request driver | 4 MiB | 1 KiB | 774 | 166 | 147 | 18 | 96.0% |
| compiler `check` of `compiler/driver/medaka_cli.mdk` | 256 MiB | 4 KiB | 6,188 | 766 | 530 | 9 | 94.1% |
| `stdlib/json_test.mdk` | 16 MiB | 1 KiB | 579 | 235 | 221 | 3 | 3.8% |

**Timing.** CPU seconds are user plus system from `/usr/bin/time`, the mean of
interleaved rounds with the range, on one shared 12-core box; peak memory is the
mean of the rounds' maximum resident sizes. Variants of a round run one after
another, a round at a time.

- *PDS request driver*: `pds/test/cost_curve_main.mdk` over a synthetic repository
  (`pds/test/synth_repo_main.mdk build one-collection`, 5,000 records, 300 blobs),
  3,000 repetitions of each of three requests (`listRecords`, `describeRepo`,
  `listBlobs`) through `lib.server_core.handleBytes`. The run also loads the
  repository, 305 MB of its 828 MB of allocation at 500 repetitions; that part is in
  the CPU figure of every variant. Ten rounds ([measure-pds2.sh.txt](measure-pds2.sh.txt)).
- *Compiler*: `check compiler/driver/medaka_cli.mdk` with `MEDAKA_NO_CHECK_STORE=1`
  by a compiler built with `medaka build compiler/driver/medaka_cli.mdk` and the
  nine sites. Five rounds ([measure-cc.sh.txt](measure-cc.sh.txt)). All variants are
  one binary: "hand" lists the numbered sites, "census" the nine names. That binary
  is not `make medaka`'s: it lacks the collector headroom `./medaka` links
  (`runtime/medaka_cli_gc.c`), so its plain run is slower than `./medaka`'s (24.9
  against about 20 CPU-s) and regions take more off it than they take off
  `./medaka`. The figures compare placements with each other.
- *JSON*: the test program `medaka test stdlib/json_test.mdk` builds, copied while
  it ran, run alone. Five rounds ([measure-json2.sh.txt](measure-json2.sh.txt)).

## Results

### The check

| Programs | Run | Same as plain | Regions opened |
|---|---|---:|---:|
| 183 files of `stdlib/` (90 test files, 93 modules) | `medaka test --quiet`, every function a region, checked | 182 | 162,076,247 |
| 378 single-file programs of `test/engine_fixtures` | built, every function a region, checked | 378 | 2,277,471 |
| the compiler, `check` of its own source | regions at 761 of its functions, unchecked and checked | same output | 3,149,198 each |

The library file that differs is `stdlib/json_test.mdk`, stopped at the sweep's 8 GiB cap (conclusion 2). In the first sweep `stdlib/benchmark_test.mdk` differed as well, by the `allocBytes` fault; the figures here are from the sweep after its fix. Eleven of the fixtures name internal externs and were built with `--allow-internal`. Seven fixtures end with a non-zero exit code, the same one in both runs.

The census of the PDS driver ran 1,500 requests and its timed runs 9,000, so the request's share of allocation in the timed runs is higher than the census's 63%.

### PDS request driver, 9,000 requests, ten rounds

| | CPU-s | Peak memory | `listRecords` µs | `describeRepo` µs | `listBlobs` µs |
|---|---:|---:|---:|---:|---:|
| plain | 2.82 (2.36 to 3.16) | 75 MiB | 536 | 49 | 75 |
| region per request, off | 2.84 (2.45 to 3.16) | 74 MiB | 536 | 48 | 73 |
| region per request, on | 2.30 (2.00 to 2.56) | 88 MiB | 446 | 38 | 61 |
| census placement (18 sites), off | 2.87 (2.46 to 3.23) | 74 MiB | 544 | 46 | 78 |
| census placement (18 sites), on | 2.14 (1.80 to 2.43) | 84 MiB | 442 | 39 | 58 |
| plain, generational | 2.59 (2.25 to 2.91) | 65 MiB | 543 | 45 | 69 |
| census placement, on, generational | 2.00 (1.81 to 2.21) | 74 MiB | 446 | 38 | 57 |

"Region per request" is `MEDAKA_REGION_FUNCTIONS=lib.server_core.handleBytes`, the
form a region written in the handler's source would take. The per-request site of
the census placement, `lib.server_core.handleBytesAnnouncing`: 1,503 calls at 500
repetitions, 522 MB allocated, 831 KB in the largest call, 5.5 MB copied out (1.0%).
The other 17 sites are in the repository load.

An earlier set of ten rounds ([pds-first.tsv](pds-first.tsv)) measured a 20-site
placement chosen without the survival run, and the build with every function a
site: plain 2.85, that placement on 2.22, every function a site with regions off
5.25.

### The compiler's `check`, five rounds

| | CPU-s | Peak memory |
|---|---:|---:|
| regions off | 24.89 (23.38 to 25.67) | 1,905 MiB |
| the hand-placed sites | 15.05 (13.84 to 15.74) | 1,818 MiB |
| the nine sites from the census | 14.44 (13.38 to 15.65) | 1,508 MiB |
| both | 15.92 (13.49 to 17.13) | 1,524 MiB |
| off, generational | 18.62 (17.06 to 20.00) | 1,442 MiB |
| the nine sites, generational | 15.72 (15.06 to 16.39) | 1,305 MiB |

Every variant printed the same.

| Site from the census | Calls | Allocated | Largest call | Copied out | Hand-placed site inside it |
|---|---:|---:|---:|---:|---|
| `types.typecheck.graphModuleWorker` | 521 | 5,418 MB | 196 MB | 7.6% | `CheckModuleBody` (5,219 MB) |
| `driver.loader.readModuleAt` | 521 | 1,570 MB | 65 MB | 7.8% | `ParseModule` (1,555 MB) |
| `frontend.resolve.resolveModuleBodies` | 521 | 709 MB | 14 MB | 8.9% | `ResolveModule` (645 MB) |
| `driver.diagnostics.servedPass` | 521 | 352 MB | 8 MB | 3.9% | none |
| `types.tc_stamp.runStampCtx` | 522 | 344 MB | 23 MB | 10.6% | none |
| `driver.diagnostics.desugaredPairUnless` | 521 | 313 MB | 15 MB | 18.1% | none |
| `types.typecheck.moduleSeedFor` | 521 | 199 MB | 2 MB | 14.6% | none |
| `types.typecheck.graphPreamble` | 1 | 166 MB | 166 MB | 10.1% | none |
| `types.tc_decls.privateModuleExports` | 520 | 49 MB | 2 MB | 11.7% | none |

The hand-placed sites hold 7.4 GB of the run's 9.7 GB; the nine hold 9.1 GB. In CPU
time the two placements are not told apart by five rounds; the nine take 17% less
memory. The build with every function a site took 31.96 CPU-s for this `check` with
regions off, once.

### `stdlib/json_test.mdk`, five rounds

| | CPU-s | Peak memory |
|---|---:|---:|
| plain | 4.98 (4.70 to 5.20) | 251 MiB |
| 12 sites chosen by allocation alone, on | 5.90 (5.47 to 6.61) | 262 MiB |
| 3 sites chosen with the survival run, off | 4.89 (4.40 to 5.15) | 244 MiB |
| 3 sites chosen with the survival run, on | 4.95 (4.56 to 5.70) | 252 MiB |

The 12 sites hold 74% of the program's 3.56 GB; their regions allocated 1.98 GB and
copied 0.82 GB out. `json.reverseStep` copies out 75% of what it allocates,
`json.readStep` 30%, `json.prettyStep` 24%: each builds its result. The three sites
the survival run leaves are a list builder and two of the test's own helpers.

## Evidence and validation

Beside this report: the rounds ([pds.tsv](pds.tsv), [pds-first.tsv](pds-first.tsv),
[cc.tsv](cc.tsv), [json.tsv](json.tsv)), the placements with their numbers
([pds-placement.txt](pds-placement.txt), [cc-placement.txt](cc-placement.txt),
[json-placement.txt](json-placement.txt)), each program's eligible sites with calls,
bytes, largest call, regions, copies and survival in thousandths
([pds-sites.txt](pds-sites.txt), [cc-sites.txt](cc-sites.txt),
[json-sites.txt](json-sites.txt)), the sweeps' rows ([library.tsv](library.tsv),
[fixtures.tsv](fixtures.tsv)) and the scripts. The scripts name machine-local
scratch paths and are a record of what ran, not a reproducer to run as they are.

The tests that stay: `test/regions_test.mdk` builds
`test/regions_fixtures/function_sites.mdk` with the switch and requires the same
output with every function a region in each checked mode, the regions each function
opened, a named function's region where its calls were inlined and no site for the
same name after `*`, a site listed by name, `MEDAKA_REGIONS_EVERY`, the census's
counts and outermost bytes, `allocBytes` inside a region and the counters in a
file. `compiler/ir/core_region_sites_test.mdk` tests the pass on
Core IR.

**After the rounds.** Two non-author reviews of the change, by probes, found no
wrong output and no freed cell used. `allocBytes` took three tries. The first fix
counted 8 bytes again for each cell an exit copied (a list returned through 15
nested sites read as 15.2 MB against 3.2 MB plain). The second read the copies off
the collector's total before and after an exit, and the collector counts a block
of 128 small cells when its first is taken: where that first was always a copy,
2,000 turns of one cell copied out and 127 built outside read as 97 KB against
8.2 MB. The third counts each copy as the place it went to counts it, and both
probes now read the plain figure. The first test written for it passed on the
second fix as well, because its stretch did not begin where a copy takes a block's
first cell; the one that stays runs the stretch from two places and is `False` on
each earlier form. The figure with regions on still differs from the plain one
where an arena and the collector size a cell differently: from 22% over, for
arrays of one element, to 39% under, for arrays of 100. The reviews also found a misspelt site name
accepted without a word, and sentences of the design that a probe contradicted.

The runtime's exit path therefore changed after the rounds above: each copy adds
to one more counter, and a call's site is named before the nesting and depth limits
skip it. The PDS driver was built again and run beside the binaries of the rounds,
ten interleaved rounds each time. After the second fix
([pds-after-review.tsv](pds-after-review.tsv),
[measure-pds3.sh.txt](measure-pds3.sh.txt)): plain 2.86 CPU-s before and 2.91
after, the census placement with regions on 2.28 before and 2.22 after. After the
third ([pds-after-review-2.tsv](pds-after-review-2.tsv)): plain 2.80 before and 2.82
after, the placement with regions on 2.04 before and 2.11 after. The ranges
overlap in every pair. The compiler's and the JSON program's rounds were not run
again.

## Limits and follow-up

- One box, one architecture (Linux x86-64), shared with other work. Ranges overlap
  where the text says so.
- The PDS driver calls the handler in a loop. A served request also reads a socket
  and parks; a region covers only the synchronous handler. The servers in the tree
  (`pds/serve.mdk`, `agent-service`) are asynchronous, and a region around a
  function that returns an `Async` value holds nothing.
- The budget, the floor and the 20% survival ceiling were chosen by hand for each
  program. Three programs do not fix them.
- "Outermost wins" is the only rule for nested candidates. A site with 15% survival
  that encloses sites with 2% is chosen over them.
- A site's survival is read from a run in which enclosing eligible sites are also
  regions, and a site entered again inside itself through another site is counted
  at each entry.
- The census counts a function as the optimiser left it. A function the inliner
  took everywhere has no row; its allocation is its callers'.
- The compiler's figures are for a `medaka build` of the compiler, not for
  `./medaka` (§Method). Whether the six sites the census added are worth writing
  into the compiler's source as hand-placed sites is measured there, on `./medaka`,
  and is not done here.
- A cycle of calls through a function value (an argument, a field, the content of
  a `Ref`) is not seen by the pass, and a loop written that way runs out of stack
  if a function on it is made a site. No program in the sweeps did; a probe of the
  review, 100 million turns through a function read from a `Ref`, did.
- A method written in an `impl` is never a site. Its allocation is counted at the
  site that calls it, so a placement cannot name it.
- A name given to `MEDAKA_REGION_FUNCTIONS` that no function has makes no site and
  is not reported by the build. `MEDAKA_REGIONS_SITES` reports a listed name that
  no call gave.
- Under the check a depth has 64 GiB of addresses. A call with under 1 GiB of them
  left opens nothing; a single region that outgrows what is left still ends the
  program.
