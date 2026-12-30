# `medaka regions`: a placement chosen by the verb, against a plain build, and what a census alone gets wrong

**Status:** CLOSED RECORD.
**Date:** 2026-12-30
**Outcome:** improvement measured on two of three programs with the verb's defaults; the third is a recorded case where a placement changes nothing. A first form of the verb, which chose by the census alone, is recorded as rejected with what it got wrong, and so is what four reviews found after it. Nothing is turned on by default.
**Sources:** base `7e9045fe3b0a6c593cd6fb40ffe66ba4020b5db4`; candidate is the branch `regions/placement-file` on that base. The commit that adds this report is the same change moved onto `main` at `ac5feca2693fcdb981648278791a11a05d31dcdd`.
**Related work:** the design, [RUNTIME-REGIONS-DESIGN.md](../../../docs/design/RUNTIME-REGIONS-DESIGN.md) §12; the earlier report, [regions outside the compiler](../2026-12-30-regions-outside-the-compiler.9oq0Eb/REPORT.md), whose three runs by hand this verb makes.

## Conclusion

`medaka regions <file.mdk> [-- <argument>...]` builds a program plainly and with
every function a counted site, runs it five times or more and writes the functions
to make region sites; `medaka build` reads that file. The question here is whether
the verb's default limits choose a placement that pays, and whether what it prints
of the placement is true of the program built with it.

1. **The placement pays on the two programs where a region can.** The compiler's
   `check` of itself takes 15.83 CPU-s with regions at the nine functions the verb
   chose, against 26.48 plain, with 22% less peak memory. The PDS request driver
   takes 2.20 CPU-s with regions at its nine, against 3.23 plain; its peak memory
   is then between 74 and 89 MiB from run to run, where the plain build's is
   between 73 and 78.
2. **A program whose bytes are cells a region does not hold gains nothing.**
   `scripts/agent/template.mdk` over the checkout allocates 434 MB, most of it the
   contents of files and the lines cut from them. Those are Strings: a cell that
   holds no pointer is the collector's with a region open, and so is a cell the
   runtime builds. The verb places two functions whose regions hold 6% of the
   program's bytes, and the time is the same (0.39 CPU-s plain, 0.38 on).
3. **What the verb prints is what the placed build does.** The PDS driver built
   with its placement opened the 50,419 regions the verb printed and copied out
   the same 9,251,184 bytes. Its arenas held 408 MB where the verb printed 432 MB:
   the verb's runs are of the build with every function a site, which allocates
   more because a site is a call the optimising passes do not take.
4. **A placement costs nothing measurable with regions off.** A binary built with
   a placement and run without `MEDAKA_REGIONS=1` is within the noise of the plain
   build on all three.
5. **The compiler's nine and its five do not add up.** The compiler's source
   places five sites by hand. With the nine functions as well, `check` takes
   17.47 CPU-s, against 15.83 for the nine alone and 17.24 for the five alone.
   Three of the nine enclose three of the five, and a cell that leaves both is
   copied twice. The order of the three is the same as in an earlier set of
   rounds (17.14, 15.13, 15.92), but single rounds overlap on this box, and the
   figure for a compiler built from its own placement is the next
   measurement's to give.
6. **A census alone chooses wrongly, and says more than is true.** The first form
   of the verb judged a site by the bytes the collector handed out inside its
   calls. A review and a run of the placed builds found five faults in it, listed
   under "The first form". Three further reviews found faults in the verb's runs
   and in what it says of them, listed under "The later reviews".

## Method and controls

- Box: Debian 13, x86-64, 12 cores, shared with other sessions (load average 11
  to 19 during the rounds). clang 21.1.8. Every program is a `medaka build` by
  the candidate's `./medaka`, default flags.
- Measured: user plus system CPU seconds and peak resident memory from
  `/usr/bin/time`, the mean of five interleaved rounds (each round runs every
  variant once, in a fixed order). Peak memory is in MiB: the kilobytes
  `/usr/bin/time` reports, over 1,024. Every run was held to a memory limit and
  ran under `nice`.
- *PDS request driver*: `pds/test/cost_curve_main.mdk` over a synthetic
  repository (`pds/test/synth_repo_main.mdk build one-collection`, 5,000 records,
  300 blobs), `bulk.synth.record`. The profile ran 500 requests and the timed
  rounds 3,000. Script: [measure-pds.sh.txt](measure-pds.sh.txt).
- *The compiler*: `compiler/driver/medaka_cli.mdk` built by `medaka build`, once
  with `--no-regions` and once with the verb's placement, each running `check
  compiler/driver/medaka_cli.mdk` with `MEDAKA_NO_CHECK_STORE=1`. The profile ran
  the same command. Such a binary is not `./medaka`: it lacks the collector
  headroom `./medaka` links, and it checks the stdlib's interfaces again on every
  run, so its plain figure is higher than `./medaka`'s and the rows compare
  placements with each other. Script: [measure-cc.sh.txt](measure-cc.sh.txt).
- *The script*: `scripts/agent/template.mdk .` from the checkout's root: 1,795
  files read. Script: [measure-tpl.sh.txt](measure-tpl.sh.txt).
- Each "first form" row is a build with the placement the first form of the verb
  wrote for the same program and arguments, under the candidate's runtime.
- The verb was run on each program three times as its rules changed under review,
  the last time in its final form. Every run chose the same functions. The
  profiles and placements here are the last run's; the timed binaries were built
  from an earlier run's files, which name the same functions and differ in the
  byte counts, since none of the three programs allocates the same from one run
  to the next. The compiler's binaries were built from the candidate's tree one
  change of a message's wording before its last commit; the other two before the
  third review's changes, which leave what a build emits for a placement as it
  was.
- The verb's own cost over those runs: 57 to 106 s for the PDS driver, 7 to 17 s
  for the script, 1,133 to 1,544 s for the compiler (1,123 to 1,265 CPU-s, 5.2 GB
  at most), most of it the build with every function a site and the runs of it,
  which go at about half speed.
- Every figure here is of the branch on its base. `main` had since moved the
  build verb's code into other modules, and the change was moved onto it: the
  option that carries the names to the emitter, the flags and the verb's two
  builds are the same code in new files. The tests named under "Evidence and
  validation" were run again there; the timings were not.
- Paths under `/var/tmp/medaka-scratch/` in the scripts, the profiles and the
  placements are machine-local scratch.

## Results

CPU seconds and peak memory, means of five rounds:

| Program | Variant | Sites | CPU-s | Peak memory, MiB |
|---|---|---:|---:|---:|
| PDS request driver, 3,000 requests | plain | 0 | 3.23 | 74.3 |
| | verb's placement, regions off | 9 | 3.22 | 74.0 |
| | verb's placement, regions on | 9 | 2.20 | 83.6 |
| | first form's placement, regions on | 20 | 2.26 | 90.6 |
| the compiler's `check` of itself | plain | 0 | 26.48 | 1,946 |
| | the five sites of its source, regions on | 5 | 17.24 | 1,825 |
| | verb's placement, regions off | 9 | 26.26 | 1,945 |
| | the placement's nine alone, regions on | 9 | 15.83 | 1,524 |
| | the nine and the five, regions on | 14 | 17.47 | 1,546 |
| | first form's nine alone, regions on | 9 | 16.55 | 1,522 |
| `scripts/agent/template.mdk .` | plain | 0 | 0.39 | 78.6 |
| | verb's placement, regions off | 2 | 0.37 | 80.0 |
| | verb's placement, regions on | 2 | 0.38 | 82.1 |
| | first form's placement, regions on | 5 | 0.38 | 79.4 |

What the verb printed for each program, with the limits it used and the sites it
chose: [pds-profile.txt](pds-profile.txt), [cc-profile.txt](cc-profile.txt),
[tpl-profile.txt](tpl-profile.txt). The placements it wrote:
[pds-placement.toml.txt](pds-placement.toml.txt),
[cc-placement.toml.txt](cc-placement.toml.txt),
[tpl-placement.toml.txt](tpl-placement.toml.txt).

| Program | Functions called | Eligible | Candidates | Placed | Held in arenas, of the allocation | Copied out, of what was held |
|---|---:|---:|---:|---:|---:|---:|
| PDS request driver | 771 | 171 | 50 | 9 | 520 of 1000 | 21 of 1000 |
| the compiler's `check` | 6,066 | 1,126 | 141 | 9 | 929 of 1000 | 85 of 1000 |
| the script | 170 | 38 | 3 | 2 | 61 of 1000 | 102 of 1000 |

Three things to read these with:

- The box was loaded, and single rounds differ by up to a quarter (the compiler's
  nine alone run from 14.31 to 17.77 CPU-s, the PDS driver's plain rounds from
  2.90 to 3.78). The gap between plain and regions on is larger than that on the
  PDS driver and the compiler. The differences among the compiler's four rows
  with regions on are not: their means are in the order given, and their rounds
  overlap. The verb's placement against the first form's on CPU, and regions off
  against plain, are called equal.
- The PDS driver's peak memory with regions on is not one figure. Its five rounds
  gave 86, 79, 86, 86 and 77 MiB, and sixteen more runs gave 74 to 89
  ([pds-peak-runs.txt](pds-peak-runs.txt)), against 73 to 78 plain. The compiler's
  peak is the same to within 1% in every round of a variant.
- The count of eligible functions moves from one run of the verb to the next: 165
  to 171 for the PDS driver, 33 to 39 for the script, 1,124 to 1,126 for the
  compiler. Three censuses of the script gave 35, 37 and 34 by the same rule, the
  ones that come and go being small functions of `process` and `map` whose calls
  average near the floor of 1,024 bytes: the script starts `git` and waits for it,
  and does not allocate the same each time. The functions placed were the same in
  every run.

## The first form

The verb as first written ran three times: a census, a run with regions at the
sites the census passed, and a census with the candidates listed. It judged a site
by the bytes the collector handed out inside its calls, set what its regions
copied out against those bytes, and printed the candidates' share of the
program's allocation as what "regions at these hold". Its placements for the
three programs: [pds-placement-first-form.toml.txt](pds-placement-first-form.toml.txt),
[cc-placement-first-form.toml.txt](cc-placement-first-form.toml.txt),
[tpl-placement-first-form.toml.txt](tpl-placement-first-form.toml.txt). The
figures of this section are of runs made while it was being replaced; of those
runs the three placements and the two small programs are kept here, and the
rest of what they printed is not.

1. **The collector's bytes are not a region's.** A cell that holds no pointer and
   a cell the runtime builds for itself are the collector's with a region open.
   The first form printed that regions held 96%, 94% and 86% of the three
   programs' bytes. In the script the arenas of its five sites held 55.8 MB of
   423 MB, 13%; `string.splitLines`, which it placed at a survival of 88
   thousandths, copied out 21.3 MB of the 28.4 MB its arenas held; and a region
   at `fs.readFile` held 256 bytes. In the PDS driver the arenas held 441 MB of
   829 MB, and two placed functions held nothing or 41 KB. The verb now reads
   what the arenas hold from a run with regions, a site's own and the regions
   inside it together, and judges a site by that.
2. **The process's peak is not the program's.** The budget was an eighth of
   `ru_maxrss`, which on Linux outlives `execve`: a program that allocates 40 KB
   reported the 58.8 MB of the `medaka` that started it, so every small program had a
   budget of 7 MiB. The verb now builds the program with no site as
   well, runs it once and reads the most its collector's heap held. For the
   PDS driver the budget fell from 10.8 MiB to 8.1 MiB, which with items 1 and 5 takes
   the placement from 20 sites to nine, at the same CPU time and with a lower
   peak (84 MiB against 91 in these rounds).
3. **The build with every function a site is no measure of the heap either.** A
   site holds its function's frame until the call returns. [loop.mdk.txt](loop.mdk.txt)
   loops through a function value; at 216,000 turns its plain build's heap grows
   to 34 MB and the build with `*` grew one of 697 MB, each frame keeping alive
   the list its turn had dropped. That is why the heap is read from the plain
   build. At 3.9 million turns the verb did not finish in ten minutes under a
   4 GiB limit: such a program cannot be profiled.
4. **A function entered again inside itself was placed, with a survival of 0.**
   [tree.mdk.txt](tree.mdk.txt) builds a tree through a function value. The first
   form placed `tree.grow` and printed that its regions copied out nothing; they
   copied out 6.8 MB in a program that allocates 531 KB, since the census counts
   one call where the run with regions opens one a level. A placed function on a
   loop through a function value also holds a frame a turn with regions off:
   `loop.step` placed took 760 MB at 216,000 turns where the plain build takes
   39 MB. The census now reports the most of a site's calls open at once,
   and the verb places no function whose runs show more than one, and names
   the ones it left out. The guard is of the profiled runs alone.
5. **An outer site emptied by an inner one stayed placed.** With both
   `lib.cid.cidForDagCbor` and `crypto.sha256.digest` chosen, the regions of the
   first held 56 bytes each and copied out 40 of them. The verb now runs the
   chosen sites together, drops a site whose own regions fall under its limits
   there, and runs again until none is dropped.

The file's reader took a `function` of `" "` or `"a,*"`, which the build's
variable reads as every function; a `version` that is no number as version 1; and
a table `[[sites]]` as a placement with no site. It refuses all three now.

## The later reviews

Three more reviews by a reader who had not written the code followed, each of the
changes the one before it had caused. None found a program whose output or exit
status differs with a placement, with regions on or off. What they found is of
the verb: runs it read wrongly, and lines it printed that were not true.

**The second, of the rework above: ten findings, two of them high.**

- The census did not count a call the program ended inside, so a function that
  never returns, the one that holds most of a program's bytes, was missing from
  it. A call open at exit is now counted at exit.
- The census kept its open calls in arrays of 4,096 and stopped counting past
  them, so a function entered again that deep read as never entered again and
  could be placed. The arrays grow, and `deepest` is exact at any depth.
- The runtime opens 16 regions at most, one inside another, and skips the rest.
  With regions at every eligible function, a function under 16 others had no
  region and read as one that holds nothing. A site's line now reports the
  regions `skipped`, and the verb lists such functions again alone, for eight
  runs at most, and names the ones still not measured.
- The heap's size was read once, at exit, after the collector had given memory
  back. It is now the most the heap held, sampled as each collection starts and
  at exit.
- A program the profiled one starts, built by Medaka too, wrote its own report
  into the same file. A run now names its process (`MEDAKA_REGIONS_PROCESS`), and
  a program it starts reports nothing.

**The third: seven findings, none high.**

- Sites that fall short in the same run were dropped together, which lost an
  outer function that was short only because an inner one's regions took its
  cells. The inner ones now go first.
- A file named with a space was refused by the placement's reader, and one named
  with a comma gave names the build reads as two. A space inside a name is
  accepted, and a function with a name a placement cannot hold is left out and
  named.
- A placement that named a function without its module made no site and drew no
  warning. It draws `W-REGION-SITE-UNKNOWN`, with the form to write.
- A function the program ended inside, with no region closed, was neither placed
  nor named. It is named.
- The warning was false for an entry whose file's name holds a dot. The check now
  tries each dot of a name as the divide between module and function.
- The rounds that choose again had no end. They end after eight, and the verb
  says so when they do.
- A line said "in every run" of sites that some runs had not listed.

**The fourth: five medium, five low.** Fixed: with three sites short one inside
another the two inner ones went together (the innermost now goes alone, found by
a census a level); a name of 511 bytes or more, which a report cuts, read as a
function the program ended inside (it is left out as a name no placement holds);
the count of eligible functions left out the unnamed ones, and the line printed
when nothing is placed spoke for functions never measured; the placement's
comment held the program's path raw, so a line's end in it broke the file; and
three messages named the wrong cause or left one out. Recorded as limits, in
§12 of the design and below: an entry file with a `$` in its name, an entry
whose module is named by its path, and a function with calls that returned and
one the program ended inside.

The changes that answer the fourth review were not read by a second reader. The
tests named below cover them.

## Evidence and validation

- Raw rows: [pds.tsv](pds.tsv), [cc.tsv](cc.tsv), [tpl.tsv](tpl.tsv): variant,
  round, user s, sys s, peak KB, exit code. Every run ended with status 0.
- Same output: the compiler's six variants print the same `check` output, byte
  for byte. The script's variants print the same report. The PDS driver's
  responses and statuses are the same; its own printed timings and `allocBytes`
  figures differ, as they do between two plain runs.
- The placed build against the verb: the PDS driver built with its placement and
  run on the profile's 500 requests under `MEDAKA_REGIONS_STATS=1` printed
  `regions: opened 50419 (skipped 0), arena bytes 407886456 … copied out 454069
  cells 9251184 bytes`; the verb printed 50,419 regions, 431,558,776 bytes held
  and 9,251,184 copied out. The script's placed build: 16,301 regions in both,
  2,700,488 bytes copied out against the verb's 2,700,712, and 25,806,288 bytes
  held against the verb's 26,560,648.
- The names of the PDS driver's census, for the check of the warning:
  [pds-census-names.txt](pds-census-names.txt). A build by the candidate given a
  placement that names all 774 draws no `W-REGION-SITE-UNKNOWN`; the first form
  of the check warned of the 17 that belong to the prelude.
- Tests: `compiler/tools/regions_cmd_test.mdk` (the choice, on written reports),
  `compiler/driver/region_placement_test.mdk` (the file and the name check), the
  placement rows of `test/build_cmd_test.mdk`, and `test/regions_test.mdk`, which
  runs the verb on a program for each case above that a program can show.

## Limits and follow-up

- Linux x86-64 only. The verb has not run on macOS, where the build links a
  collector that may offer no regions; the verb says so and writes nothing there.
- A placement is a figure of the runs it was read from. The PDS placement was
  read from 500 requests and timed on 3,000 of the same kind; no run here gives a
  program an input unlike its profile. Nothing at run time bounds what a region
  holds, and nothing keeps a placed function off a loop through a function value
  that the profiled runs did not take, which is why a region still opens only
  under `MEDAKA_REGIONS=1`.
- A program whose loop through a function value or a method is long cannot be
  profiled (item 3 of the first form). A site that held no frame when its
  function is entered again would lift that, and the guard of item 4 with it; it
  is not built.
- An entry whose file's name holds a `$` has its functions taken for generated
  symbols and left out with no line. An entry whose file's name holds a dot, or
  is a library module's, is named by its path, and its placement holds only where
  it was written. A function with calls that returned and a call the program
  ended inside is judged by the regions that closed.
- The eighth is a rule, not a measured optimum.
- `./medaka` itself is not built from a placement. That is the next step, with
  the finding of item 5 of the conclusion, on a quieter box or with more rounds.
