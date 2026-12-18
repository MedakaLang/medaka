# META
source_lines=3100
stages=DESUGAR,MARK
# SOURCE
{- gate_pack.mdk — the gate SCHEDULER: `medaka gate balance`'s bin packing and
   `medaka gate budget`'s governor (#2178, #2180).

   Everything here is a pure function of the registry text plus the cost
   baseline `test/gate_cost_baseline.json`: the candidate/row model
   (`Cand`/`Row`/`Place`), the makespan objective and its floor, the packing
   itself, the stability and out-of-sample-error statistics, the rendered
   report, and the budget governor's four clauses.  Nothing here reads or
   writes a byte — `gate_cmd.mdk` keeps the argv parsers, the file IO, and the
   `--check` comparison, and calls in at `balNewText` and `budgetOutput`.

   `timeoutFor` lives here because the budget governor's tolerance is derived
   from it (`budgetToleratedMs`); `gate run` imports it back for its own fuse,
   which is the one direction of traffic that does not point at the packer. -}

import string.{padLeft, padRight}
import tools.gate_registry.{
  Gate,
  Shard,
  parseRegistry,
  parseShards,
  joinSpace,
}
import tools.gate_cost.{
  GateCost,
  OracleCost,
  RunRecord,
  baselineKey,
  costOf,
  costRowOf,
  gateSetDigest,
  latestRunForShard,
  orphanBaselineNames,
  packStat,
  parseCostBaseline,
  parseCostRuns,
  parseOracleCosts,
}
import support.util.{
  contains,
  filterList,
  isEmptyL,
  isNonEmptyL,
  joinNl,
  listLen,
  lookupAssoc,
  maxI,
  minI,
  reverseL,
  splitNl,
  splitOnChar,
  startsWith,
}
import set as S
import string.{trimAscii}

-- ── timeout policy ──────────────────────────────────────────────────────────
--
-- A FUSE, NOT A BUDGET.  The bound exists so a hung gate cannot hold this
-- command (or a CI runner) forever; it is deliberately far above any gate's
-- real runtime, because a bound tight enough to be a perf budget would make
-- `medaka gate run` behavior-CHANGING for the slowest gates — and per-gate cost
-- budgets are #2180's job, fed by the timing report this command emits, not
-- something to smuggle in as a kill signal.  `diff_compiler_perf_scaling` and
-- `diff_compiler_engines` can already exceed the 10-minute foreground ceiling
-- ([L-FOREGROUND-CEILING]), which is why `heavy` is an hour and not ten minutes.
--
-- The registry's `cost` today takes exactly three values (cheap/medium/heavy);
-- an unrecognized one gets the middle bound rather than an error, so a future
-- tier added to the schema degrades to "still fused" instead of "won't run".
export
timeoutFor : Int -> String -> Int
timeoutFor override cost
  | override > 0 = override
  | cost == "cheap" = 300
  | cost == "medium" = 900
  | cost == "heavy" = 3600
  | otherwise = 900

-- ── `gate balance` (#2178) ──────────────────────────────────────────────────
--
-- `medaka gate balance` CHOOSES each gate's `shard` row, from the registry's
-- own constraints plus S-1's measured cost baseline
-- (`test/gate_cost_baseline.json`), instead of the hand-assignment the header
-- of `test/gates.toml` describes as "HAND-ASSIGNED DATA, NOT A DERIVED
-- OUTPUT".  After this command the eight row NAMES are still fixed (they are
-- required status-check contexts, `gates (<name>)`, so they are not free to
-- change) — only which gates land in each is computed.
--
-- THE ASSIGNMENT LIVES IN `test/gates.toml`, by TARGETED LINE REPLACEMENT.
-- The alternative — a second, generated file that overrides the registry's
-- `shard` — was rejected: `gate ci`, `gate list`, `gate verify`,
-- `diff_compiler_ci_shard_coverage.sh` and `test/preflight.sh` all read
-- `shard` from this file today, and a second source of truth is only safe if
-- EVERY one of them learns the override rule.  Any that does not schedules
-- from stale data silently, which is [W-THIRD-CONSUMER] with extra steps; and
-- a `shard` field left present-but-vestigial is a lie that greps true.  So
-- there stays exactly one place a row assignment is written, and this command
-- rewrites it.
--
-- Only the `shard = "…"` lines move.  `stdlib/toml.mdk` is a PARSER with no
-- serializer, so round-tripping 230 hand-written entries through it is not
-- available and would be a formatting-drift trap if it were (`balSplice`).
--
-- ── The objective ───────────────────────────────────────────────────────────
--
-- The `gates` job's wall-clock is its SLOWEST row (the pole); its billed
-- runner-time is `rows × pole`.  So the waste a balancer can actually remove
-- is the gap between the pole and the best pole any assignment could reach —
-- the FLOOR — and the enforced statement is `pole / floor` (`balFactorMilli`).
--
-- IT USED TO BE `pole / median`, AND THAT METRIC WAS PERVERSE IN BOTH
-- DIRECTIONS (S-4, #2216).  Its denominator is a property of the SUITE, not of
-- the packing, so it moved for reasons the balancer neither caused nor could
-- repair:
--
--   * The pole is one indivisible gate.  A 16-20% slowdown in that ONE gate
--     raises the pole while the median stands still, so `ci-gen-drift` — a
--     REQUIRED check — goes red with no repair available to anyone who did not
--     write that gate.  `dominating_gate.toml` was that case as a fixture, and
--     it was committed as a REFUSAL.
--   * Worse, the same metric reds when the suite gets FASTER.  Speed up every
--     non-pole gate by 4× and the median falls while the pole does not, so
--     `pole / median` RISES.  `nonpole_speedup.toml` is that measured: an
--     optimally packed 7-gate suite scoring 3.333 against a target of 1.250.
--
-- The floor is the ACHIEVABLE pole: the largest of three quantities, each of
-- which the pole provably cannot go below (`balFloor`) —
--
--   1. the most expensive single gate (gates are indivisible, so whichever row
--      holds it has a makespan at least that big);
--   2. the heaviest CLOSED row's makespan (the packer moves nothing onto a
--      `full_cores` row or off it, so that row's load is fixed input);
--   3. the open gates' total work divided by the open rows' worker SLOTS — a
--      row's capacity is its recorded `rjobs` parallel workers, not one
--      (`balJobsFor`), so `sum(rjobs) × pole >= total work`.
--
-- So `pole / floor >= 1.000` always, it is 1.000 exactly when the packing is
-- optimal, and it moves ONLY when the packing changes: both perverse cases
-- above score 1.000 under it, and the classic LPT worst case
-- (`lpt_packing_gap.toml`) still scores 1.222 and is still refused.  It is a
-- budget and not a wish — `balance` and `balance --check` both FAIL when the
-- assignment they would emit misses it.
--
-- The floor is a LOWER BOUND, not always an achievable makespan: 500 + three
-- 300s over three rows floors at 500 and cannot finish before 600.  So a miss
-- can still be indivisibility rather than packing, and `balEnforce` keeps two
-- messages so a reader is never sent to "rebalance harder" when the answer is
-- "this gate has to get FASTER".
--
-- ONE VALID FLOOR TERM IS DELIBERATELY OMITTED: the wasm-constrained gates'
-- own work over the wasm rows' slots.  Leaving a valid term out makes the floor
-- SMALLER and the ratio LARGER, i.e. strictly stricter, so it cannot manufacture
-- a false green; add it if a wasm-only red ever turns out to be unrepairable.
--
-- ── A row's score is its MAKESPAN, and it predicts real wall clock ──────────
--
-- THIS SECTION USED TO SAY THE OPPOSITE, AND THE OLD CLAIM WAS FALSE.  It
-- read "costs are RELATIVE, not predicted wall-clock", and justified scoring a
-- row by the SUM of its gates' medians on the grounds that the sum "is NOT
-- what CI will print for the row" but is still the right relative signal.  It
-- is not.  CI does not run a row's gates one after another: `test/run_gates.sh`
-- fans them out through an `xargs -P $JOBS` pool, so what CI prints for a row
-- is the MAKESPAN over `$JOBS` workers, and a sum over-states every row by
-- roughly `$JOBS`× — unevenly, because a row of one huge gate and a row of
-- many small ones do not shrink by the same factor under the same pool.  A
-- score that is wrong by a per-row-varying factor is not a relative signal
-- either; it is the pole being minimised on the wrong axis.
--
-- So a row's load here is the makespan of scheduling its gates onto `$JOBS`
-- worker buckets, longest-first, mirroring the pool: `balBucketAdd` puts each
-- gate on the least-loaded bucket and `rload` is the fullest bucket.  This is
-- an LPT simulation NESTED inside the LPT across rows (`balSortCands`), which
-- is why both take their candidates cost-descending.
--
-- `$JOBS` IS READ, NEVER ASSUMED.  `run_gates.sh` derives it from the
-- runner's core count (`(NCPU*3+2)/5`), so it is not one fixed number and no
-- literal here can stand in for it.  Since S-1 each row's own run records the
-- `jobs` it actually used, and `balJobsFor` reads that — see its own note for
-- what happens to a row that has never been recorded.
--
-- THE MODEL IS VALIDATED AGAINST SOMETHING OTHER THAN ITSELF.  S-1 also
-- records each row's `rowElapsedMs` — the row's real CI wall clock, spanning
-- the whole fan-out.  `balCalibLines` prints, per row, that recorded number
-- against this model's prediction for the COMMITTED assignment, and the
-- residual between them.  A model whose only evidence is its own arithmetic
-- would be unfalsifiable; this block is what makes it checkable by a reader.
-- Read the caveat in `balCalibLines` before reading the residuals: they are
-- only comparable while the committed assignment is still the one that ran.
--
-- ── A row also pays its SETUP before its first gate starts ──────────────────
--
-- A CI row's job wall is not its gate makespan.  Before `run_gates.sh` starts,
-- the row checks out, installs the toolchain (`balFixedSetupMs`), COLD-builds
-- every SINGLE test oracle its gates read (`test/build_oracles.sh --for`, the
-- oracle cache being keyed per row and per compiler content hash), and on a
-- `wasm_arm` row also builds the Wasm emitter oracle.  The oracles the
-- multicall serves (`build_oracles.sh --multicall-names`) are built once per
-- run by ci.yml's `oracles` job; a row only links them, so they are never
-- charged to a row.  That job's wall is priced separately
-- (`Setup.multicallMs`): see the next section.  So a row's load is
--
--   fixed setup + Wasm oracle (wasm_arm rows whose gates need it)
--     + makespan of the UNION of its gates' oracle builds over the build JOBS
--     + makespan of its gates over its recorded workers.
--
-- The oracle set is a UNION, so a gate whose oracles its row already builds
-- costs that row nothing extra; `balCharge` is what placement pays for the
-- rest, which is what makes gates sharing oracles co-locate.
--
-- The setup terms are priced only from a baseline that carries `oracles[]`
-- (`balSetup`).  One without that section has no setup data at all, and the
-- report says the model is gate-only rather than pricing setup at zero.
--
-- ── A row that waits for the oracle job starts later ────────────────────────
--
-- A row with `oracle_job = true` is a row of ci.yml's `gates` job, which
-- `needs` the `oracles` job; a row with `oracle_job = false` is a row of
-- `gates-early`, which needs only the compiler build.  So the first kind starts
-- later than the second by the `oracles` job's wall (`balWaitMs`: the fixed
-- setup that job pays as any job does, plus its multicall build), and only the
-- first kind can run a gate that reads an oracle the multicall serves
-- (`needsOracleJob`), a constraint of the same kind as `needsWasm`.
--
-- What the packer minimises is therefore when the last row is DONE
-- (`balDone`: the wait plus the job wall), measured from the moment the first
-- row may start.  When every row waits, the wait is the same for all of them,
-- moves no placement and is left out (`rwaitMs` is 0 on every row), so the
-- pole is the heaviest job wall as it was before rows could differ.

-- One schedulable gate, joined with its measured cost.
--
-- `corcs` are the oracles its row must build for it (the scrape of its script
-- intersected with `build_oracles.sh`'s entries, each priced); `cwasmOrc` is
-- whether a `wasm_arm` row holding it pays the Wasm oracle; `csetupMs` is the
-- setup any row holding it cannot avoid, which is `balFloor`'s gate term.
-- `needsOracleJob` is whether it reads an oracle the multicall serves, and
-- `cwaitMs` the wait for the oracle job that such a gate's row cannot avoid.
data Cand = Cand {
  cname : String,
  crun : String,
  curRow : String,
  cms : Int,
  needsWasm : Bool,
  needsOracleJob : Bool,
  corcs : List (String, Int),
  cwasmOrc : Bool,
  csetupMs : Int,
  cwaitMs : Int,
}

-- The per-row setup prices: all zero on a baseline with no `oracles[]`.
data Price = Price { fixedMs : Int, wasmMs : Int, buildJobs : Int }

{- | How setup is priced on this run, and where each price came from — kept so
   the report can state every default it used instead of hiding one.

   `gateOrcs` is each schedulable gate's scraped `test/bin/<name>` set,
   `entries` the names `build_oracles.sh` builds, and `multicall` the ones of
   those the multicall oracle serves; all three are read by `gate_cmd`,
   because this module reads no files. -}
data Setup = Setup {
  modelled : Bool,
  price : Price,
  sampled : Int,
  defaultMs : Int,
  defaulted : List String,
  wasmDefaulted : Bool,
  jobsDefaulted : Bool,
  prices : List (String, Int),
  gateOrcs : List (String, List String),
  entries : List String,
  multicall : List String,
  multicallMs : Int,
  multicallDefaulted : Bool,
}

-- One matrix row, with the load accumulated onto it so far.
--
-- `rload` is the row's MAKESPAN, not the sum of its gates: the fullest of its
-- `rjobs` worker buckets.  It is kept as a field rather than recomputed at
-- every read because `balPick` consults it once per candidate per row.
-- `rbuckets` always has exactly `rjobs` entries (`balJobsFor` guarantees
-- `rjobs >= 1`), and the two are only ever updated together, by `balAdd`.
--
-- `rload` is the whole job wall (`balLoadOf`): `rgateMs` is the gate makespan
-- alone, `rorcs`/`rorcMs` the oracle union and its build makespan, `rwasmOn`
-- whether the Wasm oracle is charged.  `roracle` is the row's `oracle_job`
-- flag and `rwaitMs` how much later than a row without it this one starts.
data Row = Row {
  rname : String,
  rwasm : Bool,
  roracle : Bool,
  rwaitMs : Int,
  rclosed : Bool,
  rload : Int,
  rcount : Int,
  rjobs : Int,
  rbuckets : List Int,
  rgateMs : Int,
  rorcs : List (String, Int),
  rorcMs : Int,
  rwasmOn : Bool,
  rprice : Price,
}

-- One gate's outcome: where it goes, and where it came from.
data Place = Place { pname : String, pfrom : String, pto : String }

{- | The sentinel `shard` value for a gate some other workflow job schedules.
   These never enter the packing (derive the current count, don't trust one
   pinned here: `grep -c '^shard = "other-job"$' test/gates.toml` — it rots on
   every enrolment/removal): they never go through `test/run_gates.sh`, and so
   they structurally cannot appear in the cost baseline either.
   `diff_compiler_must_fail` is one of them — its INVERTED
   polarity ([G-MUST-FAIL]) is `compiler-soundness`'s business, and a matrix
   balancer must never so much as see it. -}
export
balOtherJob : String
balOtherJob = "other-job"

{- | The enforced `pole / floor` budget, in thousandths.  See "The objective"
   for what the floor is and why the denominator stopped being the median.

   1.125 IS DERIVED FROM A MEASUREMENT, NOT CHOSEN.  The arithmetic, in full,
   so a future reader can redo it rather than trust it:

     * The metric's own optimum is 1.000, by construction — `balFloor` is a
       lower bound on the pole, so the ratio cannot go below one and the whole
       budget is PACKING SLACK.  There is no achieved-value term to leave room
       for, which is exactly what the old `pole / median` ceiling had to do.

     * What the budget must absorb is therefore only re-ingest NOISE: the
       baseline's `medianMs` values move on every scheduled ingest, and both
       the pole and the floor are recomputed from them.  S-2 measured that
       noise out-of-sample rather than guessing at it — leave-one-run-out over
       the 3 runs in `runs[]`, across 202 of 202 schedulable gates: per-run
       errors -21.1% / -6.1% / -9.0%, mean |error| 12.0%, systematic bias
       -12.5% (the median is deliberately low-side robust —
       `gate_cost.packStat`).

       THOSE FIVE NUMBERS ARE ONE HISTORICAL MEASUREMENT, NOT A FIGURE THE
       TOOL RE-DERIVES.  They were taken on the baseline as it stood at S-2,
       by a `balOosBlock` that inferred each sample's run from its POSITION;
       FR-1 (#2222 review S0-1) showed that inference is unsound in general
       and replaced it with a recorded per-sample runId, so the block now
       reports "not derivable" on any baseline whose samples predate
       `sampleRuns` — which includes the one these numbers came from.  The
       budget below therefore stands on the S-2 measurement as a dated
       observation.  Re-derive it, and this constant with it, once enough
       attributed ingests have landed for `balOosBlock` to print a figure
       again.

     * Budget = 1 + max(mean |error|, |bias|) = 1 + max(0.120, 0.125) = 1.125.
       The LARGER of the two terms, because they are two ways of being wrong
       about the same prediction and a budget has to cover the worse one.

   THAT IS THE CONSERVATIVE DIRECTION, KNOWINGLY.  Much of the measured error
   is COMMON MODE — a run that is 12% slow is slow in the numerator and the
   denominator alike — and a common-mode factor cancels in a ratio, so 12.5% is
   an upper bound on the noise this metric can actually inherit, not an
   estimate of it.  Erring high is deliberate: the failure mode of a too-tight
   budget is a red `ci-gen-drift` with no repair available, which is the exact
   defect (#2216) this metric exists to remove.  Erring high costs only
   sensitivity to a packing that is bad by less than an eighth.

   IT IS STILL A REAL CONSTRAINT, WHICH IS WHY IT WAS NOT ROUNDED UP FURTHER.
   LPT's worst case is `4/3 - 1/(3m)` — 1.222 at three rows, 1.292 at the
   registry's eight — so a genuinely worst-case packing misses 1.125 and is
   refused.  `lpt_packing_gap.toml` pins that at 1.222.

   Achieved on the committed registry at the time this landed: 1.000 (pole
   482.2s = `diff_compiler_dict_semantics` alone, which is also the floor), so
   the full 12.5% is headroom and no re-ingest noise in that one gate can red
   it — under the retired metric the same gate's cost WAS the red. -}
balTargetMilli : Int
balTargetMilli = 1125

-- Hysteresis threshold, as a percentage of the pole. It no longer decides
-- WHETHER a gate moves (S-4, #2178, see `balBandNote` below) — the emitted
-- assignment is always the derived target. It survives only as the REPORT's
-- account of whether a move was worth its churn: a projected pole gain of
-- this percentage or less is annotated "not reached" rather than "TAKEN",
-- so a one-millisecond drift in one gate's median is visibly noise, not a
-- claimed improvement, even though the target still moves it.
balMarginPct : Int
balMarginPct = 5

{- | The incumbent row's slack, as a percentage of the LPT pick's current row
   load.  See `balPickStable` for the mechanism, `balStays` for why the
   comparison is made before the gate is added rather than after, and
   `balTarget` for why reading the incumbent at all is sound.

   NOT `balMarginPct`, DELIBERATELY, AND THE TWO MUST NOT BE MERGED.  They
   are numbers in different units answering different questions:

     * `balMarginPct` is 5% OF THE POLE, and it grades the WHOLE assignment
       after the fact — "was this rebalance worth its churn?" — for the report.
     * this is a percentage OF ONE ROW'S LOAD at ONE placement step, and it
       decides a single gate's row.

   Folding them into one constant would mean one edit silently retunes both a
   scheduling decision and a report's wording, and it would make the report's
   "a move needs a pole gain of more than 5%" line read as if it described the
   packer, which is exactly the confusion S-4 of #2178 removed.

   HELD AT 5 ON A MEASUREMENT, NOT A GUESS.  Measured against the committed
   202-gate registry under three independent ±2% perturbation shapes (index
   parity, its opposite, and a name-hashed sign), counting gates whose derived
   `shard` moved: 89 / 128 / 127 without the preference, 0 / 4 / 0 with it, at
   an achieved pole identical to three significant figures in all three (the
   printed factor moved by at most 0.005, measured as pole/median, the metric
   S-4 of #2216 retired).  Table and method:
   `docs/ops/GATE-REGISTRY-DESIGN.md` §12.

   The pole is not free in general: a slack of p% lets a placement land on a row
   up to p% heavier than the lightest legal one.  It is exactly free on an
   UNPERTURBED input — the committed assignment IS the packer's output, so every
   incumbent already equals the pick and the preference never fires — which is
   why the cost only ever shows up on a re-ingest, and why `balStabLine` states
   the realised figure on every run rather than leaving it to this comment. -}
balStabPct : Int
balStabPct = 5

-- Do not quantize costs. Use raw `medianMs` as `cms`.
-- See docs/ops/GATE-REGISTRY-DESIGN.md § "13a. Quantizing costs was tried and
-- measured away" for the stability analysis and the two quantization shapes tried.

-- A gate needs the Wasm arm when its toolchain names `wasm-tools` or a `node`
-- version.  Per the sprint contract §4.4, `sqlite3` and `valgrind` are
-- installed on EVERY row by ci.yml's "Setup medaka" step, so they constrain
-- nothing; `wasm-tools`/`node` is the only row-conditional toolchain, and
-- which rows offer it is read from `[[shard]]`'s `wasm_arm`, never assumed.
balNeedsWasm : List String -> Bool
balNeedsWasm [] = False
balNeedsWasm (t :: ts)
  | t == "wasm-tools" = True
  | startsWith "node" t = True
  | otherwise = balNeedsWasm ts

-- A gate needs the oracle job when it reads an oracle the multicall serves:
-- one its registry `oracles` field names (what `build_oracles.sh --for`
-- derives for it) or one its script names as `test/bin/<name>`.  Either source
-- alone under-reads some gate, and a gate wrongly read as needing the job only
-- loses the early start.
balNeedsOracleJob : Setup -> Gate -> Bool
balNeedsOracleJob s g =
  balAnyIn s.multicall g.oracles
    || balAnyIn s.multicall (optionOr [] (lookupAssoc g.name s.gateOrcs))

balAnyIn : List String -> List String -> Bool
balAnyIn _ [] = False
balAnyIn have (n :: ns) = contains n have || balAnyIn have ns

{- | How much later a row with `oracle_job = true` starts than a row without:
   the `oracles` job's wall, which is the fixed setup every job pays plus the
   multicall build.

   0 when the rows do not differ (every row waits, or none does): a wait that
   is the same for every row moves no placement, and leaving it out keeps the
   pole the heaviest job wall.  0 also on a baseline with no setup model, where
   `balSetupLines` already says nothing but the gates is priced. -}
balWaitMs : Setup -> List Shard -> Int
balWaitMs s shs
  | not s.modelled = 0
  | balAllWait shs || balNoneWait shs = 0
  | otherwise = s.price.fixedMs + s.multicallMs

balAllWait : List Shard -> Bool
balAllWait [] = True
balAllWait (sh :: shs) = sh.oracleJob && balAllWait shs

balNoneWait : List Shard -> Bool
balNoneWait [] = True
balNoneWait (sh :: shs) = not sh.oracleJob && balNoneWait shs

-- ── Setup pricing ───────────────────────────────────────────────────────────

{- | What every row pays before any build or gate: `actions/checkout` plus the
   `setup-medaka` action.  MEASURED, not chosen: about 20 s per row on run
   37892268045, where each row's job wall minus its gate wall minus its
   oracle-build steps left that residue.  It is the same on every row, so it
   never changes a placement; it is here so the predicted row figure is a job
   wall a reader can compare with the Actions job duration. -}
balFixedSetupMs : Int
balFixedSetupMs = 20000

-- The Wasm emitter oracle a `wasm_arm` row builds (ci.yml's
-- `build_wasm_oracle.sh --modules-only`), not `build_oracles.sh`.
balWasmOracle : String
balWasmOracle = "wasm_emit_modules_main"

-- The multicall oracle ci.yml's `oracles` job builds, as its oracles[] row
-- names it (`build_oracles.sh --build-multicall`).
balMulticallOracle : String
balMulticallOracle = "oracle_multicall"

{- | The setup prices, from the baseline's `oracles[]` plus the scrape.

   No section, no model.  A baseline without `oracles[]` (an old one, or a
   synthetic fixture) has no setup data, so every price is 0 and
   `balSetupLines` says the model is gate-only.

   With one, no price is a silent zero.  An oracle a gate reads that has no
   sample yet is priced at `defaultMs`, the median of the sampled oracles, and
   is named in the report.  That is a default rather than a refusal because an
   oracle is sampled only after a CI run has built it, and no run builds it
   until a row schedules the gate that reads it.  The Wasm oracle and the build
   JOBS fall back the same way, and say so.

   The build JOBS is the SMALLEST recorded across the entries' samples: fewer
   workers over-states a build makespan, which is `balJobsFor`'s fail-closed
   direction.

   The multicall oracle, before its first sample, is priced at twice the
   dearest sampled entry: its cost follows the union of the entries' imports,
   and one build of all of them costs about twice the dearest single. -}
balSetup : List OracleCost ->
  List (String, List String) ->
  List String ->
  List String ->
  Result String Setup
balSetup [] gateOrcs entries multicall = Ok Setup {
  modelled = False,
  price = Price { fixedMs = 0, wasmMs = 0, buildJobs = 1 },
  sampled = 0,
  defaultMs = 0,
  defaulted = [],
  wasmDefaulted = False,
  jobsDefaulted = False,
  prices = [],
  gateOrcs = gateOrcs,
  entries = entries,
  multicall = multicall,
  multicallMs = 0,
  multicallDefaulted = False,
}
balSetup ocs gateOrcs entries multicall =
  let ps = balEntryPrices ocs entries
  match ps
    [] =>
      Err
        "medaka gate balance: the baseline carries oracles[], but none of its rows is an oracle test/build_oracles.sh --list builds, so there is no measured price to default an unsampled oracle to"
    _ =>
      let dflt = packStat (map ((_, ms) => ms) ps)
      let js = balEntryJobs ocs entries
      let wasm =
        if contains balWasmOracle multicall then
          Some 0
        else
          balOracleMs balWasmOracle ocs
      let mcMs = balOracleMs balMulticallOracle ocs
      Ok Setup {
        modelled = True,
        price = Price {
          fixedMs = balFixedSetupMs,
          wasmMs = optionOr dflt wasm,
          buildJobs = match js
            [] => 1
            j :: rest => balMinL (j :: rest),
        },
        sampled = listLen ps,
        defaultMs = dflt,
        defaulted =
          balUnsampled
            ps
            (filterList (n => not (contains n multicall)) entries)
            gateOrcs
            (S.fromList []),
        wasmDefaulted = isNone wasm,
        jobsDefaulted = match js
          [] => True
          _ => False,
        prices = ps,
        gateOrcs = gateOrcs,
        entries = entries,
        multicall = multicall,
        multicallMs = match mcMs
          Some ms => ms
          None => 2 * balMaxL (map ((_, ms) => ms) ps),
        multicallDefaulted = isNone mcMs,
      }

balEntryPrices : List OracleCost -> List String -> List (String, Int)
balEntryPrices [] _ = []
balEntryPrices (o :: os) es
  | contains o.row.name es =
    (o.row.name, o.row.medianMs) :: balEntryPrices os es
  | otherwise = balEntryPrices os es

balEntryJobs : List OracleCost -> List String -> List Int
balEntryJobs [] _ = []
balEntryJobs (o :: os) es
  | contains o.row.name es = balPositive o.jobs ++ balEntryJobs os es
  | otherwise = balEntryJobs os es

balPositive : List Int -> List Int
balPositive [] = []
balPositive (j :: js)
  | j >= 1 = j :: balPositive js
  | otherwise = balPositive js

balOracleMs : String -> List OracleCost -> Option Int
balOracleMs _ [] = None
balOracleMs n (o :: os)
  | o.row.name == n = Some o.row.medianMs
  | otherwise = balOracleMs n os

-- Built oracles some gate reads that `oracles[]` has no price for, sorted.
balUnsampled : List (String, Int) ->
  List String ->
  List (String, List String) ->
  S.Set String ->
  List String
balUnsampled ps es xs0 acc0 = go xs0 acc0
  where
    go [] acc = toList acc
    go ((_, names) :: rest) acc = go rest (balAddMissing ps es names acc)

balAddMissing : List (String, Int) ->
  List String ->
  List String ->
  S.Set String ->
  S.Set String
balAddMissing ps es xs0 acc0 = go xs0 acc0
  where
    go [] acc = acc
    go (n :: ns) acc
      | not (contains n es) = go ns acc
      | S.has n acc = go ns acc
      | otherwise = match lookupAssoc n ps
        Some _ => go ns acc
        None => go ns (S.insert n acc)

-- The oracles one gate's row must build for it, priced: its scrape kept to
-- what `build_oracles.sh` builds (`--for`'s own filter) and the multicall does
-- not serve, sampled or defaulted.
balGateOrcs : Setup -> String -> List (String, Int)
balGateOrcs s n
  | not s.modelled = []
  | otherwise = match lookupAssoc n s.gateOrcs
    None => []
    Some names => balPriceAll s names

balPriceAll : Setup -> List String -> List (String, Int)
balPriceAll _ [] = []
balPriceAll s (n :: ns)
  | not (contains n s.entries) = balPriceAll s ns
  | contains n s.multicall = balPriceAll s ns
  | otherwise = match lookupAssoc n s.prices
    Some ms => (n, ms) :: balPriceAll s ns
    None => (n, s.defaultMs) :: balPriceAll s ns

-- Whether a `wasm_arm` row holding this gate pays the Wasm oracle: it needs
-- the arm's toolchain, or its script reads the oracle itself.
balGateReadsWasm : Setup -> String -> Bool
balGateReadsWasm s n = match lookupAssoc n s.gateOrcs
  None => False
  Some names => contains balWasmOracle names

-- The LPT makespan of a set of oracle builds over `jobs` workers, which is
-- what `build_oracles.sh`'s `xargs -P "$JOBS"` pool does with them.
balOrcMakespan : Int -> List (String, Int) -> Int
balOrcMakespan jobs orcs =
  balMaxL
    (balFillDesc
      (reverseL (balSortInts (map ((_, ms) => ms) orcs)))
      (balZeros (maxI 1 jobs)))

balFillDesc : List Int -> List Int -> List Int
balFillDesc [] bs = bs
balFillDesc (m :: ms) bs = balFillDesc ms (balBucketAdd m bs)

-- ── Building the candidate set ──────────────────────────────────────────────

-- Gates with no row for their `shard` value, as names.  A gate naming a row
-- that does not exist cannot be scheduled at all, and must not be silently
-- dropped from the packing (which would quietly REMOVE it from CI).
balUnknownRows : List Shard -> List Gate -> List String
balUnknownRows _ [] = []
balUnknownRows shs (g :: gs)
  | g.shard == balOtherJob = balUnknownRows shs gs
  | balHasRow g.shard shs = balUnknownRows shs gs
  | otherwise = g.name :: balUnknownRows shs gs

balHasRow : String -> List Shard -> Bool
balHasRow _ [] = False
balHasRow n (s :: ss)
  | s.name == n = True
  | otherwise = balHasRow n ss

-- Schedulable gates whose `run` script has no row in the cost baseline.
--
-- HARD ERROR, NEVER A ZERO.  A missing cost read as 0 does not make the
-- packing a little worse — it makes the gate free, so the packer piles it onto
-- whatever row is already lightest and the projection it prints is confidently
-- wrong.  `gate_cost.baselineKey` is the join key precisely because the
-- obvious join (on `name`) misses 53 of the 202 schedulable entries in
-- silence; this check is what makes any future drift in that key loud.
balUncosted : List GateCost -> List Gate -> List String
balUncosted _ [] = []
balUncosted base (g :: gs)
  | g.shard == balOtherJob = balUncosted base gs
  | otherwise = match costOf g.run base
    Some _ => balUncosted base gs
    None =>
      "\{g.name} (baseline key '\{baselineKey g.run}')" :: balUncosted base gs

-- `wait` is `balWaitMs` for the rows these gates are packed onto.
balCands : Setup -> Int -> List GateCost -> List Gate -> List Cand
-- Bound: list built in tail position modulo cons: a where-local go loses the constant-stack loop until the lambda-lift pass (#4878); convert then.
-- lint-disable-next-line rule-threaded-invariant
balCands _ _ _ [] = []
balCands s wait base (g :: gs)
  | g.shard == balOtherJob = balCands s wait base gs
  | otherwise = match costOf g.run base
    None => balCands s wait base gs
    Some ms =>
      let w = balNeedsWasm g.toolchain
      let o = balNeedsOracleJob s g
      let orcs = balGateOrcs s g.name
      let p = s.price
      Cand {
          cname = g.name,
          crun = g.run,
          curRow = g.shard,
          cms = ms,
          needsWasm = w,
          needsOracleJob = o,
          corcs = orcs,
          cwasmOrc = w || balGateReadsWasm s g.name,
          csetupMs =
            p.fixedMs
              + (if w then p.wasmMs else 0)
              + balOrcMakespan p.buildJobs orcs,
          cwaitMs = if o then wait else 0,
        }
        :: balCands s wait base gs

-- A `full_cores` row is CLOSED, not merely preferred.
--
-- A full-cores row exists because a gate on it needs a whole runner to
-- itself; its row-mates are there because they share that need, and none of
-- that is a cost fact the packer can see.  So the packer neither moves a gate
-- OFF a full-cores row nor moves one ON — the row's membership is an input,
-- and the remaining rows are what it packs.
--
-- This is also what makes the target assignment a pure function of (registry
-- constraints, costs) and therefore a FIXED POINT: closing the row on the
-- `full_cores` flag rather than on "whatever is there now" means re-running
-- the balancer on its own output derives the same pin set, hence the same
-- target.  See `balTarget`.
--
-- `wait` is `balWaitMs` for these rows: what a row with `oracle_job` starts
-- behind one without.
balRows : Price -> Int -> List RunRecord -> List Shard -> List Row
-- Bound: list built in tail position modulo cons: a where-local go loses the constant-stack loop until the lambda-lift pass (#4878); convert then.
-- lint-disable-next-line rule-threaded-invariant
balRows _ _ _ [] = []
balRows p wait runs (s :: ss) =
  let j = balJobsFor s.name runs
  Row {
      rname = s.name,
      rwasm = s.wasmArm,
      roracle = s.oracleJob,
      rwaitMs = if s.oracleJob then wait else 0,
      rclosed = s.fullCores,
      rload = p.fixedMs,
      rcount = 0,
      rjobs = j,
      rbuckets = balZeros j,
      rgateMs = 0,
      rorcs = [],
      rorcMs = 0,
      rwasmOn = False,
      rprice = p,
    }
    :: balRows p wait runs ss

{- | The worker count to model this row's fan-out with: the `jobs` its own most
   recent recorded run actually used (S-1, #2208).

   NEVER A LITERAL, AND NEVER A GUESS DRESSED AS A MEASUREMENT.  `$JOBS` is
   `(NCPU*3+2)/5` on whatever runner CI gave the row, so it is a property of
   the run, not a constant this file may hold.

   Two fallbacks, in order, for a row the baseline has no `jobs` for:

     1. The most recent `jobs` recorded on ANY row.  Every row runs on the same
        `ubuntu-latest` runner class, so the worker count is a property of the
        runner and not of the row — borrowing a sibling's is a measurement, not
        an assumption, and it is what makes a NEWLY ADDED row modellable at all.

     2. Failing that (a baseline with no recorded `jobs` anywhere — every
        synthetic fixture, and any baseline ingested before S-1), 1: the row is
        modelled SERIALLY, which is exactly the sum this slice replaced.

   Fallback 2 is deliberately the conservative direction and not merely the
   convenient one.  Modelling a row with FEWER workers than it has OVER-states
   its makespan, so the packer moves work OFF it; over-stating `jobs` would
   under-state the makespan and pile work ON, which is the fail-open direction
   (`balUncosted`'s "a missing cost is not a cheap gate" argument, one axis
   over).  A fallback is still a fallback, so `balReport` names every row that
   used one rather than letting a serial row sit silently among honest ones.

   A hard refusal was considered and rejected: a brand-new `[[shard]]` row has
   no recorded run BY CONSTRUCTION, and refusing to balance until it has one
   would deadlock — its first run cannot happen until `ci.yml` schedules gates
   onto it, and nothing is scheduled onto it until the balancer runs.

   `parallel == Some False` OVERRIDES `jobs` entirely (F-2, #2178 review
   S3-3).  `run_gates.sh` hardcodes `parallel: true` today, so this is
   currently vacuous, but a future producer that ran a row's gates serially
   would have `jobs` describe a worker count the row never actually used —
   modelling it at that `jobs` would UNDER-state its makespan by roughly
   `jobs`×, the same fail-open direction fallback 2 above exists to avoid. A
   row recorded as non-parallel is modelled at 1 worker regardless of what
   `jobs` says. -}
balJobsFor : String -> List RunRecord -> Int
balJobsFor n runs = match latestRunForShard n runs
  Some r => match r.parallel
    Some False => 1
    _ => match r.jobs
      Some j if j >= 1 => j
      _ => balAnyJobs runs 1
  None => balAnyJobs runs 1

-- The latest `jobs` recorded on any row, in file order (the ingester appends,
-- so the last one wins), or the given default when no run records one.
balAnyJobs : List RunRecord -> Int -> Int
balAnyJobs [] acc = acc
balAnyJobs (r :: rs) acc = match r.jobs
  Some j if j >= 1 => balAnyJobs rs j
  _ => balAnyJobs rs acc

-- True when this row's worker count is borrowed or defaulted rather than its
-- own recorded measurement — what `balReport` annotates.
balJobsIsFallback : String -> List RunRecord -> Bool
balJobsIsFallback n runs = match latestRunForShard n runs
  Some r => match r.jobs
    Some j if j >= 1 => False
    _ => True
  None => True

balZeros : Int -> List Int
balZeros n
  | n <= 0 = []
  | otherwise = 0 :: balZeros (n - 1)

-- ── The packing ─────────────────────────────────────────────────────────────

-- Longest-processing-time first: the classic list-scheduling heuristic, and
-- the reason the pole lands on its floor here rather than merely near it —
-- the biggest gate is placed first, onto an empty row, so nothing can be
-- stacked on top of it afterwards except by a row that is still lighter.
--
-- Ties break on the gate NAME, so the output is a function of the inputs and
-- not of `gates.toml`'s line order.
candBefore : Cand -> Cand -> Bool
candBefore a b
  | a.cms /= b.cms = a.cms > b.cms
  | otherwise = a.cname < b.cname

balSortCands : List Cand -> List Cand
balSortCands [] = []
balSortCands (x :: []) = x :: []
balSortCands xs =
  let (l, r) = balHalve xs [] []
  balMergeCands (balSortCands l) (balSortCands r)

balHalve : List Cand -> List Cand -> List Cand -> (List Cand, List Cand)
balHalve [] a b = (a, b)
balHalve (x :: xs) a b = balHalve xs b (x :: a)

balMergeCands : List Cand -> List Cand -> List Cand
balMergeCands [] ys = ys
balMergeCands xs [] = xs
balMergeCands (x :: xs) (y :: ys)
  | candBefore x y = x :: balMergeCands xs (y :: ys)
  | otherwise = y :: balMergeCands (x :: xs) ys

-- The open row a gate should go on: of the rows that can legally run it, the
-- one that would be done soonest with this gate on it (`balDoneWith`), and
-- among equals the one that is done soonest now (`balKey`).
--
-- On a row of one worker the two orders are the same order, since the gate
-- adds its own cost to whichever row takes it.  They differ on a row of
-- several workers, whose makespan says nothing of how full its other workers
-- are: three gates of one size put on the row with the lowest makespan each
-- time land on one row, two of them on one worker, while a row beside it still
-- has an idle worker.
--
-- Scanning with a STRICT `<` keeps the first minimum, so an all-equal set of
-- rows resolves in `[[shard]]` order — deterministic, and stable as loads grow.
balPick : Cand -> List Row -> Option String
balPick c rs = balPickGo c rs None

balPickGo : Cand -> List Row -> Option (String, (Int, Int)) -> Option String
balPickGo _ [] None = None
balPickGo _ [] (Some (n, _)) = Some n
balPickGo c (r :: rs) best
  | r.rclosed = balPickGo c rs best
  | not (balRowOffers c r) = balPickGo c rs best
  | otherwise =
    let k = (balDoneWith c r, balKey c r)
    match best
      None => balPickGo c rs (Some (r.rname, k))
      Some (_, bk) =>
        if balKeyBefore k bk then
          balPickGo c rs (Some (r.rname, k))
        else
          balPickGo c rs best

balKeyBefore : (Int, Int) -> (Int, Int) -> Bool
balKeyBefore (a, b) (c, d) = a < c || a == c && b < d

-- When a row would be done with this gate added to it.
balDoneWith : Cand -> Row -> Int
balDoneWith c r = balDone (balRowAdd c r)

-- Whether a row has what this gate needs: the Wasm toolchain, and the
-- multicall oracle the oracle job builds.
balRowOffers : Cand -> Row -> Bool
balRowOffers c r =
  (not c.needsWasm || r.rwasm) && (not c.needsOracleJob || r.roracle)

-- When a row is done as this gate sees it: when it is done now, plus the setup
-- this gate would add to it.  The gate's own cost is left out, as LPT leaves
-- it out; on a baseline with no setup model `balCharge` is 0 and this is
-- exactly `balDone`.
balKey : Cand -> Row -> Int
balKey c r = balDone r + balCharge c r

-- When a row is done, measured from the moment the first row may start: its
-- wait for the oracle job, then its job wall.
balDone : Row -> Int
balDone r = r.rwaitMs + r.rload

{- | The setup a gate adds to a row: the growth of the row's oracle-build
   makespan from the oracles it does not already build, plus the Wasm oracle
   if this gate is the first on a `wasm_arm` row to need it.  A gate whose
   oracles the row already builds is charged nothing, which is what draws
   oracle-sharing gates together. -}
balCharge : Cand -> Row -> Int
balCharge c r =
  let wasm =
    if r.rwasm && c.cwasmOrc && not r.rwasmOn then r.rprice.wasmMs else 0
  if balAllBuilt c.corcs r.rorcs then
    wasm
  else
    balOrcMakespan r.rprice.buildJobs (balUnionOrcs c.corcs r.rorcs)
      - r.rorcMs
      + wasm

balAllBuilt : List (String, Int) -> List (String, Int) -> Bool
balAllBuilt [] _ = True
balAllBuilt ((n, _) :: os) have = match lookupAssoc n have
  Some _ => balAllBuilt os have
  None => False

balUnionOrcs : List (String, Int) -> List (String, Int) -> List (String, Int)
balUnionOrcs os have = balUnionOrcsGo os have (S.fromList (map fst have))

-- `have` keeps the discovery order; `names` answers membership.
balUnionOrcsGo : List (String, Int) ->
  List (String, Int) ->
  S.Set String ->
  List (String, Int)
balUnionOrcsGo [] have _ = have
balUnionOrcsGo ((n, ms) :: os) have names
  | S.has n names = balUnionOrcsGo os have names
  | otherwise = balUnionOrcsGo os ((n, ms) :: have) (S.insert n names)

{- | The row a gate should go on, with the INCUMBENT row given a bounded
   preference over the LPT pick (S-3, #2218).

   READ `balBandNote` FIRST.  A near-identical-LOOKING mechanism shipped in
   #2178 and was REVERTED, and the difference between that one and this one is
   the whole reason this one is allowed to exist.  The reverted mechanism let
   the COMMITTED ASSIGNMENT stand whenever it was within `balMarginPct` of the
   target's pole.  That made "the derived assignment" a SET rather than a
   value, so `--check` could not tell a hysteresis-preserved incumbent from a
   stale hand edit: moving `diff_compiler_source_bytes` from `tools` to `types`
   by hand shifted the pole by 0s, and `--check` reported "already balanced".

   This is not that.  The incumbent is an EXPLICIT INPUT to a placement
   decision, consulted at a defined point in a defined order, and the result is
   still a single value that `--check` re-derives from committed data alone.
   `balTarget` is a pure function of a WIDER argument list — (rows, costs,
   toolchains, incumbent shards) — not a function with an escape hatch.  The
   discriminator is mechanical: under the reverted mechanism a hand edit was
   ACCEPTED because it was never re-derived; here a hand edit is re-derived like
   everything else, and survives only if the derivation independently produces
   it, which is what "derived" means.

   The rule.  Take the LPT pick (`balPick`) as the baseline, then keep the
   incumbent instead when all four hold:

     1. the incumbent row is OPEN (a closed row's members never reach here —
        `balOpenCands` filtered them — but the predicate is total anyway), and
     2. the incumbent row is LEGAL for this gate (`wasm_arm`, `oracle_job`),
        and
     3. the incumbent row is currently no more than `balStabPct` percent
        heavier than the LPT pick (`balStays`, which argues for BEFORE-adding
        rather than after), and
     4. with this gate on it, the incumbent row would be done no more than
        `balStabPct` percent later than the pick would be (`balStays`).

   (2) is `balCurrentLegal`'s argument one layer down and is NOT negotiable:
   cost is what a preference may weigh, and legality is not a cost.  An illegal
   incumbent fails the predicate and is moved, which is what keeps the
   wasm_only_row fixture red-on-regression.

   WHY THIS IS STILL A FIXED POINT, which is the property #2178 paid for.
   Run the balancer on its own output and every candidate's incumbent IS the row
   the previous run placed it on.  By induction over the (identical) candidate
   order: if the previous run took the LPT pick, the incumbent equals the pick
   and clauses (3) and (4) hold trivially with slack 0, so the pick is taken
   again; if the previous run kept the incumbent, the row states at that step
   are identical and the same clauses hold, so it is kept again.  Either way
   the second run emits the first run's assignment, byte for byte —
   `diff_compiler_gate_balance.sh`'s `_bal_real`-twice assertion. -}
balPickStable : Cand -> List Row -> Option String
balPickStable c rs = do
  best <- balPick c rs
  if balStays c best rs then Some c.curRow else Some best

{- | Clauses (1) to (4) of `balPickStable`, in that order.  Kept separate so the
   legality clause is a readable line rather than a term inside an arithmetic
   comparison.

   CLAUSE (3) COMPARES THE ROWS' LOADS BEFORE THIS GATE IS ADDED, NOT AFTER,
   AND THE TWO ARE NOT THE SAME RULE.  Both were implemented and measured; the
   before-form is kept, on both counts:

     * The bound it gives is the one worth having.  A hold puts this gate on a
       row already carrying `Lcur` instead of the lightest legal `Lbest`, and
       the excess it can add to the pole is exactly `Lcur - Lbest`, which this
       form caps at `balStabPct`% of `Lbest`.  The after-form caps the same
       excess at `balStabPct`% of `Lbest + cms`, so the slack GROWS with the
       gate's own cost — an expensive gate would earn more licence to sit on a
       heavy row, which is backwards for an objective that is the pole.
     * It measured no worse.  Same three ±2% perturbation shapes, churn out of
       202 gates: before-form 0 / 4 / 0, after-form 0 / 7 / 5.

   A consequence worth naming rather than discovering: early in the pack every
   row is near-empty, so `Lbest` is near 0 and the ABSOLUTE slack the
   preference tolerates is near 0 too — but the comparison is `Lcur * 100 <=
   Lbest * (100 + balStabPct)`, and when BOTH sides are exactly 0 (curRow and
   best both still-empty rows) that reduces to `0 <= 0`, which holds
   UNCONDITIONALLY regardless of `balStabPct`.  So the preference does not
   sit out the empty-row region — a gate committed to a still-empty row that
   is not bare LPT's pick is HELD there too, at zero cost either way (a
   fixed point, since every empty legal row is equally good).  What the
   biggest gates actually get placed by bare LPT with no preference in
   practice is the case where `curRow == best` already (ties broken in
   `[[shard]]` order tend to agree with the incumbent early on), not a
   genuine "preference disabled below some load" rule.

   Clause (4) is the same slack on when the rows would be done with the gate
   on them (`balDoneWith`).  On a row of one worker clause (3) implies it, so
   it changes nothing there.  On a row of several workers a makespan does not
   say how full the other workers are, and clause (3) alone holds a gate on a
   row where it has to queue behind another on the same worker while the pick
   has an idle one: three gates of about 265 s each stayed on one row of two
   workers and were done 115 s after every other row. -}
balStays : Cand -> String -> List Row -> Bool
balStays c best rs
  | c.curRow == best = True
  | not (balRowTakes c rs) = False
  | otherwise =
    balWithinSlack (balRowKey c c.curRow rs) (balRowKey c best rs)
      && balWithinSlack
        (balRowDoneWith c c.curRow rs)
        (balRowDoneWith c best rs)

balWithinSlack : Int -> Int -> Bool
balWithinSlack held picked = held * 100 <= picked * (100 + balStabPct)

-- One row's `balDoneWith` for this gate, by name; 0 for a row that does not
-- exist, as `balRowKey` answers.
balRowDoneWith : Cand -> String -> List Row -> Int
balRowDoneWith c n rs0 = go rs0
  where
    go [] = 0
    go (r :: rs)
      | r.rname == n = balDoneWith c r
      | otherwise = go rs

-- Whether this gate's incumbent row exists, is open, and can run it.  An
-- unknown row name answers False — `balUnknownRows` has already refused that
-- registry, but a placement rule that read a missing row as "fine" would be one
-- refusal away from silently pinning a gate to nothing.
balRowTakes : Cand -> List Row -> Bool
balRowTakes _ [] = False
balRowTakes c (r :: rs)
  | r.rname == c.curRow = not r.rclosed && balRowOffers c r
  | otherwise = balRowTakes c rs

-- One row's `balKey` for this gate, by name.  A row that does not exist reads
-- as 0, which `balStays` only ever reaches through `balRowTakes` having
-- already answered False for the same name.
balRowKey : Cand -> String -> List Row -> Int
balRowKey c n rs0 = go rs0
  where
    go [] = 0
    go (r :: rs)
      | r.rname == n = balKey c r
      | otherwise = go rs

-- Put one gate on a row, and re-derive that row's load.
--
-- THE CALLER OWES THIS FUNCTION COST-DESCENDING ORDER.  The within-row
-- schedule is LPT like the across-row one, and LPT's guarantee is a property of
-- the ORDER, not of the placement rule: fed a row's gates smallest-first, the
-- same buckets can end up markedly less even.  Every caller therefore feeds
-- `balSortCands` output — `balPlace`, `balSeedClosed` and `balCurrent` alike —
-- so the committed assignment and the derived one are scored by the same
-- model rather than by two schedules that happen to share a function.
balAdd : String -> Cand -> List Row -> List Row
-- Bound: list built in tail position modulo cons: a where-local go loses the constant-stack loop until the lambda-lift pass (#4878); convert then.
-- lint-disable-next-line rule-threaded-invariant
balAdd _ _ [] = []
balAdd n c (r :: rs)
  | r.rname == n = balRowAdd c r :: rs
  | otherwise = r :: balAdd n c rs

-- One row with one more gate on it.
balRowAdd : Cand -> Row -> Row
balRowAdd c r =
  let bs = balBucketAdd c.cms r.rbuckets
  let orcs =
    if balAllBuilt c.corcs r.rorcs then
      r.rorcs
    else
      balUnionOrcs c.corcs r.rorcs
  let orcMs =
    if balAllBuilt c.corcs r.rorcs then
      r.rorcMs
    else
      balOrcMakespan r.rprice.buildJobs orcs
  let r2 = Row { r |
    rbuckets = bs,
    rgateMs = balMaxL bs,
    rorcs = orcs,
    rorcMs = orcMs,
    rwasmOn = r.rwasmOn || r.rwasm && c.cwasmOrc,
    rcount = r.rcount + 1,
  }
  Row { r2 | rload = balLoadOf r2 }

-- A row's job wall: fixed setup, the Wasm oracle if charged, its oracle-build
-- makespan, and its gate makespan, run one after another as ci.yml's steps are.
balLoadOf : Row -> Int
balLoadOf r =
  r.rprice.fixedMs
    + (if r.rwasmOn then r.rprice.wasmMs else 0)
    + r.rorcMs
    + r.rgateMs

-- One worker bucket takes the gate: the least-loaded one, first minimum kept,
-- which is what `xargs -P` does when a worker frees up.  An empty bucket list
-- cannot arise (`balJobsFor` floors at 1), but if it ever did, growing a bucket
-- is the one response that does not silently LOSE the gate's cost.
balBucketAdd : Int -> List Int -> List Int
balBucketAdd ms [] = ms :: []
balBucketAdd ms bs = balBucketPut ms (balMinL bs) bs

balBucketPut : Int -> Int -> List Int -> List Int
-- Bound: list built in tail position modulo cons: a where-local go loses the constant-stack loop until the lambda-lift pass (#4878); convert then.
-- lint-disable-next-line rule-threaded-invariant
balBucketPut _ _ [] = []
balBucketPut ms m (b :: bs)
  | b == m = b + ms :: bs
  | otherwise = b :: balBucketPut ms m bs

balMinL : List Int -> Int
balMinL [] = 0
balMinL (x :: []) = x
balMinL (x :: xs) = minI x (balMinL xs)

balMaxL : List Int -> Int
balMaxL [] = 0
balMaxL (x :: xs) = maxI x (balMaxL xs)

-- Place the sorted candidates one at a time.  A gate with no legal row is the
-- constraint refusal: it names the gate, what it needs, and which rows offer
-- it, rather than quietly landing somewhere the toolchain is absent (where it
-- would fail in CI as a mysterious missing-binary error, on a row whose
-- coverage check reports the gate as scheduled).
--
-- `stab` selects the placement rule: `balPickStable` (the shipped one) or the
-- bare LPT `balPick`.  Both are needed on every run, because the report states
-- what the stability preference COSTS by packing the same candidates twice and
-- comparing the two poles (`balCompute`) — a claim about a trade-off that
-- printed only one side of it would be unfalsifiable by a reader.
balPlace : Bool ->
  List Cand ->
  List Row ->
  List Place ->
  Result String (List Place, List Row)
balPlace _ [] rs acc = Ok (reverseL acc, rs)
balPlace stab (c :: cs) rs acc =
  match if stab then balPickStable c rs else balPick c rs
    None => Err (balNoRow c rs)
    Some rn =>
      balPlace
        stab
        cs
        (balAdd rn c rs)
        (Place {
            pname = c.cname,
            pfrom = c.curRow,
            pto = rn,
          }
          :: acc)

-- Why no open row takes this gate, by what it needs.
balNoRow : Cand -> List Row -> String
balNoRow c rs
  | not c.needsOracleJob = stringConcat [
    "medaka gate balance: no row can run '\{c.cname}'.\n",
    "  It needs the Wasm toolchain (wasm-tools / node), and every row with\n",
    "  wasm_arm = true is closed to the packer (full_cores).  Wasm rows: ",
    joinSpace (balWasmRowNames rs),
    "\n",
  ]
  | not c.needsWasm = stringConcat [
    "medaka gate balance: no row can run '\{c.cname}'.\n",
    "  It reads an oracle the oracle job builds, and no open row has\n",
    "  oracle_job = true.  Rows with oracle_job = true: ",
    joinSpace (balOracleRowNames rs),
    "\n",
  ]
  | otherwise = stringConcat [
    "medaka gate balance: no row can run '\{c.cname}'.\n",
    "  It needs the Wasm toolchain (wasm-tools / node) and reads an oracle the\n",
    "  oracle job builds, and no open row has both wasm_arm = true and\n",
    "  oracle_job = true.  Wasm rows: ",
    joinSpace (balWasmRowNames rs),
    ".  Rows with oracle_job = true: ",
    joinSpace (balOracleRowNames rs),
    "\n",
  ]

balWasmRowNames : List Row -> List String
balWasmRowNames [] = []
balWasmRowNames (r :: rs)
  | r.rwasm = r.rname :: balWasmRowNames rs
  | otherwise = balWasmRowNames rs

balOracleRowNames : List Row -> List String
balOracleRowNames [] = []
balOracleRowNames (r :: rs)
  | r.roracle = r.rname :: balOracleRowNames rs
  | otherwise = balOracleRowNames rs

-- The closed rows keep exactly the gates that already name them.  A pinned
-- gate whose row cannot run it is a registry defect, not something to repack
-- around: the row is closed, so there is nowhere for it to go.
--
-- Reading `c.curRow` here is only sound because `balPinErrors` has already
-- refused any registry whose closed rows do not match their declared
-- `pinned_gates`.  Without that check this seed is the one place a `shard`
-- value is still hand-assignable, and the hand edit is adopted as the new pin.
balSeedClosed : List Cand ->
  List Row ->
  List Place ->
  Result String (List Place, List Row)
balSeedClosed [] rs acc = Ok (reverseL acc, rs)
balSeedClosed (c :: cs) rs acc
  | not (balIsClosed c.curRow rs) = balSeedClosed cs rs acc
  | c.needsWasm && not (balRowIsWasm c.curRow rs) =
    Err
      "medaka gate balance: '\{c.cname}' needs the Wasm toolchain but is pinned to row '\{c.curRow}', which has wasm_arm = false"
  | c.needsOracleJob && not (balRowHasOracle c.curRow rs) =
    Err
      "medaka gate balance: '\{c.cname}' reads an oracle the oracle job builds but is pinned to row '\{c.curRow}', which has oracle_job = false"
  | otherwise =
    balSeedClosed
      cs
      (balAdd c.curRow c rs)
      (Place {
          pname = c.cname,
          pfrom = c.curRow,
          pto = c.curRow,
        }
        :: acc)

balIsClosed : String -> List Row -> Bool
balIsClosed _ [] = False
balIsClosed n (r :: rs)
  | r.rname == n = r.rclosed
  | otherwise = balIsClosed n rs

balRowIsWasm : String -> List Row -> Bool
balRowIsWasm _ [] = False
balRowIsWasm n (r :: rs)
  | r.rname == n = r.rwasm
  | otherwise = balRowIsWasm n rs

balRowHasOracle : String -> List Row -> Bool
balRowHasOracle _ [] = False
balRowHasOracle n (r :: rs)
  | r.rname == n = r.roracle
  | otherwise = balRowHasOracle n rs

-- ── The closed rows' declared membership ────────────────────────

{- | A CLOSED ROW'S MEMBERSHIP IS A DECLARED INVARIANT, NOT AN OBSERVATION.

   `balSeedClosed` seeds a `full_cores` row from whatever gates CURRENTLY name
   it.  As a packing rule that is right — the packer must move nothing onto a
   whole-runner row and nothing off it.  On its own, though, it leaves that row
   as the one place a `shard` value is still hand-assignable, which is exactly
   what #2178 exists to remove.  Two hand edits pass review,
   both adopted permanently by one `medaka gate balance` run, after which
   `--check` reports "already balanced":

     (a) move an unrelated gate ONTO engines.  The seed takes it, the packer
         repacks the other seven rows around the extra load, and the result is
         a fixed point of itself.
     (b) move `diff_compiler_engines` OFF engines.  Same adoption — and the
         projection printed is BETTER (pole/median 1.005 against 1.073),
         because idling a whole runner and stacking the suite's heaviest gate
         onto a shared one is what a cost objective blind to the pin prefers.

   Neither is a cost fact, so neither can be derived.  It is DECLARED per row,
   in `[[shard]]`'s `pinned_gates`, and checked here against what the registry
   actually says — in BOTH directions.  Checking both is what makes this an
   invariant a wrong committed state can FAIL, rather than a fiat under which
   whatever is committed defines itself as correct.

   An OPEN row must declare `pinned_gates = []`: its membership IS the packer's
   output, and a non-empty list there would be prose the tool silently ignores.
   Every violation is reported, not just the first — a membership repair is one
   edit, and finding out about the second half of it on the next run is not. -}
balPinErrors : List Gate -> List Shard -> List String
balPinErrors _ [] = []
balPinErrors gs (s :: ss)
  | not s.fullCores && isNonEmptyL s.pinned =
    "row '\{s.name}': pinned_gates is non-empty (\{joinSpace s.pinned}) on an OPEN row (full_cores = false); only a closed row's membership is declared, an open row's is the packer's output"
      :: balPinErrors gs ss
  | not s.fullCores = balPinErrors gs ss
  | otherwise =
    let members = balRowMembers s.name gs
    balPinMissing s.name gs s.pinned members
      ++ balPinExtra s.name s.pinned members
      ++ balPinErrors gs ss

-- The gates whose committed `shard` names this row, in registry order.
balRowMembers : String -> List Gate -> List String
balRowMembers _ [] = []
balRowMembers n (g :: gs)
  | g.shard == n = g.name :: balRowMembers n gs
  | otherwise = balRowMembers n gs

-- Declared, but not there: the pinned gate has been moved off the closed row
-- (F3(b)).  Naming where it went instead is the whole diagnosis.
balPinMissing : String -> List Gate -> List String -> List String -> List String
-- Bound: list built in tail position modulo cons: a where-local go loses the constant-stack loop until the lambda-lift pass (#4878); convert then.
-- lint-disable-next-line rule-threaded-invariant
balPinMissing _ _ [] _ = []
balPinMissing n gs (p :: ps) members
  | balElemStr p members = balPinMissing n gs ps members
  | otherwise = balPinPlace n gs p :: balPinMissing n gs ps members

balPinPlace : String -> List Gate -> String -> String
balPinPlace n gs p = match balShardOfGate p gs
  None => "row '\{n}': pinned gate '\{p}' is not in the registry at all"
  Some other =>
    "row '\{n}': pinned gate '\{p}' is committed on row '\{other}' instead"

balShardOfGate : String -> List Gate -> Option String
balShardOfGate _ [] = None
balShardOfGate n (g :: gs)
  | g.name == n = Some g.shard
  | otherwise = balShardOfGate n gs

-- There, but not declared: a gate has been moved onto the closed row (F3(a)).
balPinExtra : String -> List String -> List String -> List String
-- Bound: list built in tail position modulo cons: a where-local go loses the constant-stack loop until the lambda-lift pass (#4878); convert then.
-- lint-disable-next-line rule-threaded-invariant
balPinExtra _ _ [] = []
balPinExtra n pinned (m :: ms)
  | balElemStr m pinned = balPinExtra n pinned ms
  | otherwise =
    "row '\{n}': '\{m}' is committed on this closed row but is not in its pinned_gates"
      :: balPinExtra n pinned ms

balElemStr : String -> List String -> Bool
balElemStr _ [] = False
balElemStr x (y :: ys)
  | x == y = True
  | otherwise = balElemStr x ys

balOpenCands : List Cand -> List Row -> List Cand
balOpenCands [] _ = []
balOpenCands (c :: cs) rs
  | balIsClosed c.curRow rs = balOpenCands cs rs
  | otherwise = c :: balOpenCands cs rs

{- | The target assignment: seed the closed rows from their current members,
   then pack the rest onto the open rows.

   A PURE FUNCTION OF (rows, costs, toolchains, INCUMBENT SHARDS).  That
   fourth input arrived with S-3/#2218's stability preference, and the wording
   of this paragraph is its own load-bearing claim, so read the change
   carefully rather than as a widening of scope:

   IT USED TO SAY "it does not read the `shard` of any gate on an OPEN row",
   and that was the right rule for the mechanism it described.  #2178's reverted
   hysteresis band did not take the incumbent as an argument — it took the
   derived target and then DECLINED TO EMIT IT if what happened to be committed
   scored close enough.  A function that can decline to emit its own output has
   no single value for `--check` to police, and a hand edit inside the band
   passed as "already balanced" (`balBandNote`).

   Reading `Cand.curRow` here is the opposite move, not a softening of it.
   `curRow` is populated from the COMMITTED registry (`balCands`), so it is
   ordinary committed input, exactly like `cms` and `needsWasm`; the function
   consumes it and returns ONE assignment, which `--check` re-derives from the
   same committed bytes and compares. Purity is a property of the argument
   list, not a property of arguments being few.

   Idempotence — the reason any of this care is spent — is unchanged and argued
   in `balPickStable`: on the balancer's own output every incumbent is the row
   the previous run chose, so every placement repeats and the second run is
   byte-identical.

   `stab` is False for the pure-LPT comparison run that `balCompute` scores the
   preference's pole cost against; the emitted assignment is always the True
   one. -}
balTarget : Bool ->
  List Cand ->
  List Row ->
  Result String (List Place, List Row)
balTarget stab cs rows0 =
  -- Cost-descending for BOTH halves, not just the packed one: `balAdd` now runs
  -- an LPT schedule inside each row, and a closed row seeded in registry order
  -- would be scored under a schedule CI never runs (`balAdd`'s note).  The
  -- pinned `Place`s are looked up by name downstream (`balPlaceOf`), so their
  -- order carries no meaning of its own.
  let sorted = balSortCands cs
  do
    (pinned, rows1) <- balSeedClosed sorted rows0 []
    map
      ((placed, rows2) => (pinned ++ placed, rows2))
      (balPlace stab (balSortCands (balOpenCands sorted rows0)) rows1 [])

-- The assignment already on disk, as the same shape, so the two can be scored
-- by identical code rather than by two functions that could drift apart.
--
-- Its caller passes `balSortCands` output, for `balAdd`'s reason: scoring the
-- committed assignment under registry order and the derived one under
-- cost-descending order would compare two DIFFERENT models and call the
-- difference a packing gain.
balCurrent : List Cand -> List Row -> (List Place, List Row)
balCurrent [] rs = ([], rs)
balCurrent (c :: cs) rs =
  let (ps, rs2) = balCurrent cs (balAdd c.curRow c rs)
  (Place { pname = c.cname, pfrom = c.curRow, pto = c.curRow } :: ps, rs2)

-- ── Scoring ─────────────────────────────────────────────────────────────────

-- When the last row is done (`balDone`).
balPole : List Row -> Int
balPole [] = 0
balPole (r :: rs) = maxI (balDone r) (balPole rs)

balPoleRow : List Row -> String
balPoleRow rs = balPoleRowGo rs "" (-1)

balPoleRowGo : List Row -> String -> Int -> String
balPoleRowGo [] n _ = n
balPoleRowGo (r :: rs) n best
  | balDone r > best = balPoleRowGo rs r.rname (balDone r)
  | otherwise = balPoleRowGo rs n best

balLoads : List Row -> List Int
balLoads rs = map balDone rs

balSortInts : List Int -> List Int
balSortInts [] = []
balSortInts (x :: []) = x :: []
balSortInts xs =
  let (l, r) = balHalveI xs [] []
  balMergeInts (balSortInts l) (balSortInts r)

balHalveI : List Int -> List Int -> List Int -> (List Int, List Int)
balHalveI [] a b = (a, b)
balHalveI (x :: xs) a b = balHalveI xs b (x :: a)

balMergeInts : List Int -> List Int -> List Int
balMergeInts [] ys = ys
balMergeInts xs [] = xs
balMergeInts (x :: xs) (y :: ys)
  | x <= y = x :: balMergeInts xs (y :: ys)
  | otherwise = y :: balMergeInts (x :: xs) ys

-- The median of when the rows are done: the mean of the two middle values for
-- an even row count, the middle value for an odd one.
--
-- DESCRIPTIVE ONLY SINCE S-4 (#2216) — it enforces nothing.  It was the
-- denominator of the old `pole / median` target and is kept because it is the
-- one number that tells a reader at a glance how far the typical row sits from
-- the pole, which the per-row table shows but does not summarise.  It is NOT a
-- component of `balFloor`: a median is a property of the suite, and mixing one
-- into the floor would put the perversity this slice removed straight back.
balMedian : List Row -> Int
balMedian rs =
  let v = balSortInts (balLoads rs)
  let n = listLen v
  if n == 0 then
    0
  else if n % 2 == 1 then
    balNth (n / 2) v
  else
    (balNth (n / 2 - 1) v + balNth (n / 2) v) / 2

balNth : Int -> List Int -> Int
balNth _ [] = 0
balNth i (x :: xs)
  | i <= 0 = x
  | otherwise = balNth (i - 1) xs

-- ── The floor: the achievable pole ──────────────────────────────────────────
--
-- The largest of four lower bounds on the pole: the three proved in "The
-- objective" above, each counting the wait for the oracle job where a row or a
-- gate cannot avoid it, and the oracle-job gates' own work over the rows that
-- can run them (`balFloorOracleMs`).  A floor of 0 (no rows, no gates) is reported as a factor
-- of 0 by `balFactorMilli`, matching what the old ratio did with a zero
-- median: there is nothing to grade, and `balEnforce` must not divide by it.

-- Term 1: the most expensive single gate, with the setup any row holding it
-- pays (`csetupMs`: fixed setup, its own oracle builds, and the Wasm oracle if
-- it needs the arm) and the wait for the oracle job if it reads one of that
-- job's oracles.  Over ALL gates, closed-row members included — whichever
-- row holds it, that row is done no earlier than this.
balFloorGateMs : List Cand -> Int
balFloorGateMs cs = balCandFloorMs (balMaxCand cs)

balCandFloorMs : Cand -> Int
balCandFloorMs c = c.cwaitMs + c.cms + c.csetupMs

-- Term 2: the heaviest closed row's makespan.  A `full_cores` row's membership
-- is declared, not packed (`balSeedClosed`), so its load is fixed input and the
-- pole is at least that.  Blaming the packer for it would be the same category
-- error as blaming it for one indivisible gate.
balFloorClosedMs : List Row -> Int
balFloorClosedMs [] = 0
balFloorClosedMs (r :: rs)
  | r.rclosed = maxI (balDone r) (balFloorClosedMs rs)
  | otherwise = balFloorClosedMs rs

balFloorClosedRow : List Row -> String
balFloorClosedRow rs = balFloorClosedRowGo rs "" (-1)

balFloorClosedRowGo : List Row -> String -> Int -> String
balFloorClosedRowGo [] n _ = n
balFloorClosedRowGo (r :: rs) n best
  | r.rclosed && balDone r > best = balFloorClosedRowGo rs r.rname (balDone r)
  | otherwise = balFloorClosedRowGo rs n best

-- The open gates' total work.  Closed-row members are excluded on BOTH sides of
-- the capacity term (here and in `balOpenSlots`): they cannot move, so they are
-- neither work the packer has to place nor capacity it has to place it on.
balOpenWork : List Cand -> List Row -> Int
balOpenWork [] _ = 0
balOpenWork (c :: cs) rs
  | balIsClosed c.curRow rs = balOpenWork cs rs
  | otherwise = c.cms + balOpenWork cs rs

-- The open rows' worker slots.  `rjobs`, not 1: a row runs its gates through
-- `run_gates.sh`'s pool, so its capacity per unit of wall clock is its recorded
-- worker count (`balJobsFor`), and counting rows instead of slots would inflate
-- this term by roughly `jobs`×.
balOpenSlots : List Row -> Int
balOpenSlots [] = 0
balOpenSlots (r :: rs)
  | r.rclosed = balOpenSlots rs
  | otherwise = r.rjobs + balOpenSlots rs

-- Term 3: total open work spread perfectly over every open worker slot, after
-- the fixed setup every row pays first.  Oracle builds are left out: they can
-- be shared, so no per-row share of them is a bound.
--
-- A row that waits for the oracle job offers its slots only from its wait on,
-- so the bound is the level `l` at which the slots' capacity
-- `sum (rjobs * max 0 (l - rwaitMs))` first covers the work (`balLevel`).
-- With no waits that is the work divided by the slots.
balFloorCapMs : List Cand -> List Row -> Int
balFloorCapMs cs rs = match balOpenSlotWaits rs
  [] => 0
  sw => balOpenFixed rs + balLevel (balOpenWork cs rs) sw

-- Each open row as (worker slots, wait).
balOpenSlotWaits : List Row -> List (Int, Int)
balOpenSlotWaits [] = []
balOpenSlotWaits (r :: rs)
  | r.rclosed = balOpenSlotWaits rs
  | otherwise = (r.rjobs, r.rwaitMs) :: balOpenSlotWaits rs

{- | The least level at which rows given as (slots, wait) have capacity for
   `work`: the smallest of `(work + sum (slots * wait)) / sum slots` over the
   rows whose wait is at most `w`, for each wait `w` that occurs.

   Taking only the rows that have started by `w` assumes the others add
   nothing, and a set that leaves out a started row or counts an unstarted one
   only raises the quotient, so the smallest is the level itself.  Integer
   division rounds each quotient down, which keeps it a lower bound. -}
balLevel : Int -> List (Int, Int) -> Int
balLevel _ [] = 0
balLevel work sw = balMinL (map ((_, w) => balLevelFrom work sw w) sw)

-- The level if only the rows that have started by `w` take the work.
balLevelFrom : Int -> List (Int, Int) -> Int -> Int
balLevelFrom work sw w =
  let slots = sum (map ((j, x) => if x <= w then j else 0) sw)
  let held = sum (map ((j, x) => if x <= w then j * x else 0) sw)
  if slots <= 0 then 0 else (work + held) / slots

-- Term 4: the work of the open gates that read an oracle-job oracle, spread
-- perfectly over the open rows that wait for that job, after those rows' wait
-- and fixed setup.  0 when no open row waits.
balFloorOracleMs : List Cand -> List Row -> Int
balFloorOracleMs cs rs = match balOracleSlotWaits rs
  [] => 0
  sw => balOpenFixed rs + balLevel (balOracleWork cs rs) sw

balOracleSlotWaits : List Row -> List (Int, Int)
balOracleSlotWaits [] = []
balOracleSlotWaits (r :: rs)
  | r.rclosed || not r.roracle = balOracleSlotWaits rs
  | otherwise = (r.rjobs, r.rwaitMs) :: balOracleSlotWaits rs

balOracleWork : List Cand -> List Row -> Int
balOracleWork [] _ = 0
balOracleWork (c :: cs) rs
  | balIsClosed c.curRow rs || not c.needsOracleJob = balOracleWork cs rs
  | otherwise = c.cms + balOracleWork cs rs

balOpenFixed : List Row -> Int
balOpenFixed [] = 0
balOpenFixed (r :: rs)
  | r.rclosed = balOpenFixed rs
  | otherwise = r.rprice.fixedMs

balFloor : List Cand -> List Row -> Int
balFloor cs rs =
  maxI
    (balFloorGateMs cs)
    (maxI
      (balFloorClosedMs rs)
      (maxI (balFloorCapMs cs rs) (balFloorOracleMs cs rs)))

-- True when the floor is set by one indivisible gate rather than by capacity or
-- by a closed row — the discriminator `balEnforce` needs to choose between "this
-- is the packing" and "this gate has to get FASTER".  Ties go to the gate: when
-- the terms are equal, the gate is the one a reader can act on.
balFloorIsGate : List Cand -> List Row -> Bool
balFloorIsGate cs rs = balFloorGateMs cs >= balFloor cs rs

-- Where the floor comes from, in one line, on every run.  A bound with no
-- stated provenance is a number a reader has to reverse-engineer before they
-- can act on the ratio built from it.
balFloorLine : List Cand -> List Row -> String
balFloorLine cs rs
  | balFloor cs rs <= 0 = ""
  | balFloorIsGate cs rs = stringConcat [
    "  floor: the achievable pole — set by '\{(balMaxCand cs).cname}' alone (\{balSecs (balFloorGateMs cs)}\{balFloorSetupNote (balMaxCand cs)}), which is indivisible.\n",
    "         Moving the FLOOR means that gate has to get FASTER (or be split).\n",
  ]
  | balFloorClosedMs rs >= balFloor cs rs =
    "  floor: the achievable pole — set by the closed row '\{balFloorClosedRow rs}' (\{balSecs (balFloorClosedMs rs)}), whose membership the packer cannot change.\n"
  | balFloorCapMs cs rs >= balFloor cs rs =
    "  floor: the achievable pole — set by \{balSecs (balOpenWork cs rs)} of open work over \{intToString (balOpenSlots rs)} open worker slots\{balCapWaitNote rs}\{balCapSetupNote rs}.\n"
  | otherwise =
    "  floor: the achievable pole — set by \{balSecs (balOracleWork cs rs)} of open work that reads an oracle-job oracle, over the \{intToString (sum (map fst (balOracleSlotWaits rs)))} open worker slots of the rows that wait for that job\{balCapSetupNote rs}.\n"

balFloorSetupNote : Cand -> String
balFloorSetupNote c
  | c.csetupMs <= 0 && c.cwaitMs <= 0 = ""
  | c.cwaitMs <= 0 =
    ", of which \{balSecs c.csetupMs} is setup its row cannot avoid"
  | otherwise =
    ", of which \{balSecs c.csetupMs} is setup and \{balSecs c.cwaitMs} the wait for the oracle job its row cannot avoid"

-- The open slots that start late, when any do.
balCapWaitNote : List Row -> String
balCapWaitNote rs = match balMaxL (0 :: map snd (balOpenSlotWaits rs))
  0 => ""
  w =>
    " (\{intToString (sum (map fst (balOracleSlotWaits rs)))} of them free only \{balSecs w} later, after the oracle job)"

balCapSetupNote : List Row -> String
balCapSetupNote rs
  | balOpenFixed rs <= 0 = ""
  | otherwise = ", after \{balSecs (balOpenFixed rs)} of fixed setup"

-- `pole / floor` in thousandths.  Integer arithmetic throughout: the factor
-- is compared against a threshold and printed, and a float would make both
-- the comparison and the printed digits platform-sensitive for no gain.
balFactorMilli : List Cand -> List Row -> Int
balFactorMilli cs rs =
  let f = balFloor cs rs
  if f <= 0 then 0 else balPole rs * 1000 / f

balMaxCand : List Cand -> Cand
balMaxCand [] = Cand {
  cname = "(none)",
  crun = "",
  curRow = "",
  cms = 0,
  needsWasm = False,
  needsOracleJob = False,
  corcs = [],
  cwasmOrc = False,
  csetupMs = 0,
  cwaitMs = 0,
}
balMaxCand (c :: []) = c
balMaxCand (c :: cs) =
  let r = balMaxCand cs
  if balCandFloorMs c >= balCandFloorMs r then c else r

-- ── Rendering ───────────────────────────────────────────────────────────────

-- Milliseconds as `948.9s` — one decimal, which is all the precision a median
-- of nine noisy CI samples supports.
balSecs : Int -> String
balSecs ms = "\{intToString (ms / 1000)}.\{intToString (ms % 1000 / 100)}s"

-- Per-mille as a one-decimal percentage magnitude, `126` -> `12.6%`.
balTenth : Int -> String
balTenth pm = "\{intToString (pm / 10)}.\{intToString (pm % 10)}%"

-- A signed one-decimal percentage of `base`, as `-12.6%`.  Integer
-- arithmetic, for `balFactorMilli`'s reason, and the sign is applied to the
-- MAGNITUDE rather than carried through the division — `balDelta`'s trap,
-- where both halves of an integer split carry the sign and a negative renders
-- as `-1.-4`.
balPct1 : Int -> Int -> String
balPct1 d base
  | base <= 0 = "n/a"
  | d < 0 = "-\{balTenth ((0 - d) * 1000 / base)}"
  | otherwise = "+\{balTenth (d * 1000 / base)}"

-- Thousandths as `1.074`.
balMilli : Int -> String
balMilli m = "\{intToString (m / 1000)}.\{balPad3 (m % 1000)}"

balPad3 : Int -> String
balPad3 n
  | n < 10 = "00\{intToString n}"
  | n < 100 = "0\{intToString n}"
  | otherwise = intToString n

balPadR : Int -> String -> String
balPadR w s = padRight w ' ' s

balPadL : Int -> String -> String
balPadL w s = padLeft w ' ' s

-- A signed millisecond delta as `+14.3s` / `-2.0s`.  `balSecs` alone renders a
-- negative as `-1.-4s`, because both halves of its integer split carry the
-- sign; the residual column is the first place negatives occur.
balDelta : Int -> String
balDelta d
  | d < 0 = "-\{balSecs (0 - d)}"
  | otherwise = "+\{balSecs d}"

-- Every row's per-gate load is its makespan; the worker count it was modelled
-- with is printed beside it, and a borrowed or defaulted one says so — a row
-- silently modelled serially among 2-worker siblings would misprice by 2× with
-- nothing in the output to show for it (`balJobsFor`).
balRowLines : List Row -> List RunRecord -> List String
balRowLines [] _ = []
balRowLines (r :: rs) runs =
  let tag = if r.rclosed then "  [closed: full_cores]" else ""
  let jt = if balJobsIsFallback r.rname runs then " jobs*" else " jobs "
  "    \{balPadR 10 r.rname} \{balPadL 4 (intToString r.rcount)} gates \{balPadL 9 (balSecs r.rload)}  \{jt}\{intToString r.rjobs}\{balSetupSplit r}\{balWaitSplit r}\{tag}"
    :: balRowLines rs runs

-- When a row that waits for the oracle job is done.  Empty on a row that does
-- not start late, where the job wall is already that figure.
balWaitSplit : Row -> String
balWaitSplit r
  | r.rwaitMs <= 0 = ""
  | otherwise =
    "  ; starts \{balSecs r.rwaitMs} late, done at \{balSecs (balDone r)}"

-- The row figure's breakdown, which sums to it exactly.  Empty on a baseline
-- with no setup model, where the row figure is the gate makespan alone.
balSetupSplit : Row -> String
balSetupSplit r
  | r.rload == r.rgateMs = ""
  | otherwise =
    let w = if r.rwasmOn then r.rprice.wasmMs else 0
    "  = fixed \{balSecs r.rprice.fixedMs} + wasm \{balSecs w} + oracles \{balSecs r.rorcMs} (\{intToString (listLen r.rorcs)} built) + gates \{balSecs r.rgateMs}"

{- | Where each setup price came from, in ordinary output.  Every default is
   named: a price nobody measured is printed as one, never folded in as if it
   were a sample. -}
balSetupLines : Setup -> Bool -> String
balSetupLines s late
  | not s.modelled =
    "  setup: not modelled — the cost baseline carries no oracles[] section, so each row is priced at its gate makespan alone\n"
  | otherwise =
    stringConcat [
        "  setup: fixed \{balSecs s.price.fixedMs} per row (checkout + setup-medaka); oracle builds priced from \{intToString s.sampled} oracles[] rows, as the makespan of each row's union over \{intToString s.price.buildJobs} build workers\{balDefaultTag s.jobsDefaulted}; Wasm oracle '\{balWasmOracle}' \{balSecs s.price.wasmMs}\{balDefaultTag s.wasmDefaulted} on a wasm_arm row whose gates need it\n",
        match s.defaulted
          [] =>
            "  setup: every oracle the scheduled gates read has an oracles[] sample\n"
          ds =>
            "  setup DEFAULT: \{intToString (listLen ds)} oracle(s) the gates read have no oracles[] sample and are priced at \{balSecs s.defaultMs}, the median of the sampled ones: \{joinSpace ds}\n",
      ]
      ++ balMulticallLine s late

-- The `oracles` job's wall.  `late` is whether only some rows wait for it
-- (`balWaitMs` is not 0); otherwise every row does.
balMulticallLine : Setup -> Bool -> String
balMulticallLine s late
  | isEmptyL s.multicall = ""
  | s.multicallDefaulted =
    "  oracle job: '\{balMulticallOracle}' serves \{intToString (listLen s.multicall)} oracles no row builds; one build before every \{balWaitingRows late} starts, \{balSecs s.multicallMs} (DEFAULT: no sample recorded; twice the dearest sampled oracle)\n"
  | otherwise =
    "  oracle job: '\{balMulticallOracle}' serves \{intToString (listLen s.multicall)} oracles no row builds; one build before every \{balWaitingRows late} starts, \{balSecs s.multicallMs}\n"

balWaitingRows : Bool -> String
balWaitingRows True = "oracle_job row"
balWaitingRows False = "row"

-- What the pole, the median and the floor measure when some rows start late.
balLateLine : List Row -> String
balLateLine rs = match balMaxL (0 :: map (r => r.rwaitMs) rs)
  0 => ""
  w =>
    "  late start: a row with oracle_job = true starts \{balSecs w} after the others (the oracle job's fixed setup and its build); the pole, the median and the floor below are when a row is done, counted from the first row's start\n"

balDefaultTag : Bool -> String
balDefaultTag True = " (DEFAULT: no sample recorded)"
balDefaultTag False = ""

{- | The model against something that is not the model: each row's recorded CI
   wall clock (`rowElapsedMs`, S-1/#2208) beside this model's GATE makespan for
   the COMMITTED assignment, and the residual between them.  `rowElapsedMs`
   spans `run_gates.sh` alone, so it is graded against `rgateMs`, never the
   setup-inclusive `rload`; `balJobLine` grades that against `jobWallMs`.

   READ THE CAVEAT BEFORE READING THE NUMBERS.  A residual is only meaningful
   while the recorded run and the committed assignment describe the SAME gate
   set — that is true right after an ingest and false the moment a rebalance
   lands, because the next run has not happened yet.  So this block is
   calibration evidence at ingest time, not a live invariant, and it is
   reported rather than enforced for exactly that reason.  The line CANNOT
   detect that on its own — a residual reads identically whether the gate set
   moved or not — so `balCalibStaleness` annotates the line when the recorded
   run and the committed row have drifted apart, comparing the recorded
   `gates` COUNT (F-2, #2178 review S2-1) and, when the run recorded one, the
   recorded gate-SET digest (S-2, #2223) — because a rebalance that swaps one
   gate for another leaves the count alone and would otherwise report clean.

   The residual is expected to be POSITIVE and not zero.  A row's recorded
   elapsed spans things no per-gate median contains:

     * the pool's own spawn overhead (still real);
     * the packing statistic is the LOWER MEDIAN of a gate's retained raw
       samples, which is systematically LOW — and, since S-2 (#2222), by a
       MEASURED amount rather than an asserted one: leave-one-run-out over
       the runs recorded in `runs[]` puts the bias at -12.6% of a row's
       predicted total.  That is the deliberate price of a statistic one wild
       sample cannot move (`gate_cost.packStat`'s doc-comment carries the
       comparison that settled it), and `balOosBlock` prints the current
       figure on every run rather than leaving this prose to rot; and
     * gates that FAILED, which contribute wall clock to the row but, by the
       ingester's rule, no sample to the baseline.  Whether this is currently
       vacuous is DERIVED, not asserted here: `balOosBlock` reports how many
       schedulable gates carry a run-attributed sample from EVERY recorded
       run, and it is vacuous exactly when that count is all of them, since a
       gate that failed a run is a gate short that run's sample.  On a
       baseline predating `sampleRuns` that count is 0 for want of
       attribution, not for want of samples, and `balOosBlock` says which —
       do not read its "not derivable" line as evidence that gates failed.
       (An earlier version of this comment pinned the state as a fact —
       "every gate ... at `samples: 2` across both ingested runIds" — and it
       was stale within two ingests.  Hence the derivation.)

   The gate's own shebang syntax pre-check is NOT a cause: `test/run_gates.sh`
   starts the clock BEFORE that check runs (search "clock starts BEFORE the
   syntax pre-check"), so its cost is already inside each gate's own `ms` and
   cannot also be part of the residual.

   A residual near zero or negative is the surprising one. -}
balCalibLines : List Cand -> List Row -> List RunRecord -> List String
-- Bound: list built in tail position modulo cons: a where-local go loses the constant-stack loop until the lambda-lift pass (#4878); convert then.
-- lint-disable-next-line rule-threaded-invariant
balCalibLines _ [] _ = []
balCalibLines cs (r :: rs) runs =
  balCalibLine cs r runs :: balCalibLines cs rs runs

{- | The recorded run and the committed assignment describe the same gate set
   only as long as the row has not been rebalanced since that run.  Two
   independent comparisons answer that, and BOTH are needed:

     1. `rcount` (now) against the run's own recorded `gates` (at ingest).
     2. The row's current gate-SET digest against the run's recorded
        `gatesDigest`.

   (1) ALONE IS A COUNT, AND A COUNT IS NOT A SET (#2223).  The commonest
   rebalance is a SWAP — one gate leaves the row, another arrives — and a swap
   is invisible to (1) by construction.  The observed instance was a -96%
   residual printing entirely clean, which reads as "the model is calibrated"
   when it means "the model is being graded against a gate set that has not
   existed since the rebalance". (2) is what closes it.

   `None` on either side (a run ingested before that field existed) is
   silently unannotated — "unknown" is not "stale" — so a baseline predating
   `gatesDigest` keeps exactly the count-only behaviour it had, and gains the
   set check at its next ingest. -}
balCalibStaleness : Int -> Option Int -> Int -> Option Int -> String
balCalibStaleness _ None _ _ = ""
balCalibStaleness cur (Some recorded) curDig recDig
  | cur /= recorded =
    " [STALE: \{intToString cur} gates now, \{intToString recorded} when recorded]"
  | otherwise = balCalibSetStaleness cur curDig recDig

balCalibSetStaleness : Int -> Int -> Option Int -> String
balCalibSetStaleness _ _ None = ""
balCalibSetStaleness n cur (Some recorded)
  | cur == recorded = ""
  | otherwise =
    " [STALE: the same \{intToString n} gates by COUNT but a DIFFERENT SET (set digest \{intToString cur} now, \{intToString recorded} when recorded)]"

-- The digest of what is committed to this row NOW, over the same population
-- `rcount` counts: the candidates whose COMMITTED shard is this row.  Keyed
-- by `baselineKey c.crun`, never by `c.cname` — the ingester digests
-- `run_gates.sh`'s labels, and those are the flattened script paths, not the
-- registry names (`gate_cost`'s module header carries why that distinction
-- silently bites 53 of the 202 entries).
balRowDigest : String -> List Cand -> Int
balRowDigest rn cs = gateSetDigest (balRowKeys rn cs)

balRowKeys : String -> List Cand -> List String
balRowKeys _ [] = []
balRowKeys rn (c :: cs)
  | c.curRow == rn = baselineKey c.crun :: balRowKeys rn cs
  | otherwise = balRowKeys rn cs

balCalibLine : List Cand -> Row -> List RunRecord -> String
balCalibLine cands r runs = match latestRunForShard r.rname runs
  None =>
    "    \{balPadR 10 r.rname} (no recorded run)\{balJobLine cands r runs}"
  Some rr => match rr.rowElapsedMs
    None =>
      "    \{balPadR 10 r.rname} (run \{rr.runId} recorded no rowElapsedMs)\{balJobLine cands r runs}"
    Some e =>
      let g = r.rgateMs
      let d = e - g
      let pct = if g > 0 then " (\{intToString (d * 100 / g)}%)" else ""
      let stale =
        balCalibStaleness
          r.rcount
          rr.gates
          (balRowDigest r.rname cands)
          rr.gatesDigest
      "    \{balPadR 10 r.rname} recorded \{balPadL 9 (balSecs e)}   predicted \{balPadL 9 (balSecs g)}   residual \{balPadL 9 (balDelta d)}\{pct}\{stale}\{balJobLine cands r runs}"

-- The job-wall grade of one row: the model's predicted job wall (`rload`,
-- setup-inclusive) against the Actions job duration the row's latest recorded
-- run carries (`jobWallMs`).  A run without one, or a row without a run, is
-- `JobUngradeable`: it is neither within the band nor a 0% error.
data JobGrade = JobUngradeable String | JobGraded Int Int Bool

-- The contract's bar for the predicted job wall, in percent of the measured.
balJobBandPct : Int
balJobBandPct = 15

balJobGrade : List Cand -> Row -> List RunRecord -> JobGrade
balJobGrade cands r runs = match latestRunForShard r.rname runs
  None => JobUngradeable "no recorded run"
  Some rr => match rr.jobWallMs
    None => JobUngradeable "run \{rr.runId} recorded no jobWallMs"
    Some m =>
      if balCalibStaleness
          r.rcount
          rr.gates
          (balRowDigest r.rname cands)
          rr.gatesDigest
        /= "" then
        JobUngradeable "run \{rr.runId} is for a different gate set"
      else
        balJobGraded r rr m

balJobGraded : Row -> RunRecord -> Int -> JobGrade
balJobGraded r rr m
  | m <= 0 = JobUngradeable "run \{rr.runId} recorded a non-positive jobWallMs"
  | otherwise =
    let d = r.rload - m
    JobGraded m d ((if d < 0 then 0 - d else d) * 100 <= balJobBandPct * m)

balSignedPct : Int -> Int -> String
balSignedPct d m
  | d < 0 = "-\{intToString (0 - d * 100 / m)}%"
  | otherwise = "+\{intToString (d * 100 / m)}%"

balJobLine : List Cand -> Row -> List RunRecord -> String
balJobLine cands r runs = match balJobGrade cands r runs
  JobUngradeable why =>
    "\n    \{balPadR 10 ""} job wall predicted \{balPadL 9 (balSecs r.rload)}   not gradeable (\{why})"
  JobGraded m d within =>
    let verdict = if within then "within" else "OUTSIDE"
    "\n    \{balPadR 10 ""} job wall predicted \{balPadL 9 (balSecs r.rload)}   measured \{balPadL 9 (balSecs m)}   \{balPadL 6 (balSignedPct d m)}  \{verdict} ±\{intToString balJobBandPct}%"

-- Counts over the rows: (within, outside, not gradeable).
balJobTally : List Cand -> List Row -> List RunRecord -> (Int, Int, Int)
-- Bound: a where-local go over this signature is let-generalised and dictionary-passes the loop (#4921, MonoLocalBinds).
-- lint-disable-next-line rule-threaded-invariant
balJobTally _ [] _ = (0, 0, 0)
balJobTally cands (r :: rs) runs =
  let (w, o, u) = balJobTally cands rs runs
  match balJobGrade cands r runs
    JobUngradeable _ => (w, o, u + 1)
    JobGraded _ _ True => (w + 1, o, u)
    JobGraded _ _ False => (w, o + 1, u)

balJobSummary : List Cand -> List Row -> List RunRecord -> String
balJobSummary cands rows runs =
  let (w, o, u) = balJobTally cands rows runs
  "  job-wall calibration (predicted rload vs Actions job duration, bar ±\{intToString balJobBandPct}%): \{intToString w} within, \{intToString o} outside, \{intToString u} not gradeable of \{intToString (listLen rows)} rows\n"

{- | What the incumbent preference bought, and what it cost — on EVERY run, in
   ordinary output, derived rather than asserted.

   The trade `balStabPct` makes is churn against pole, and a tool that made it
   silently would be asking a reader to take both halves on faith.  So the same
   candidates are packed a SECOND time with the preference off (`balTarget
   False`) and the two results are compared directly: how many gates the
   preference held where bare LPT would have moved them, and what the achieved
   pole is under each.

   ON AN UNPERTURBED, ALREADY-BALANCED REGISTRY BOTH NUMBERS ARE ZERO, AND
   THAT IS THE HEALTHY READING, NOT A BROKEN COMPARISON.  The committed
   assignment IS the LPT output, so every incumbent already equals the LPT pick
   and the preference never fires.  It fires when the baseline moves under it —
   which is the only situation it exists for.  A reader seeing "0 held, +0.0s"
   after a re-ingest that moved nothing is being told the truth.

   The comparison arm cannot fail where the emitted arm succeeded
   (`balPickStable` returns `None` exactly when `balPick` does, and the closed-row
   seed is identical), but a `Result` is still a `Result`: rather than paper over
   an impossible case with a zero, say the comparison is unavailable. -}
balStabLine : List Cand -> List Row -> List Place -> List Row -> String
balStabLine cs rows0 ps rows = match balTarget False cs rows0
  Err _ =>
    "  stability: the unstabilized comparison packing could not be derived\n"
  Ok (lps, lrows) => stringConcat [
    "  stability: \{intToString (balHeldCount ps lps)} of \{intToString (listLen ps)} gates held on their committed row",
    " (incumbent slack \{intToString balStabPct}% of a row's load)",
    "; pole \{balSecs (balPole rows)} against \{balSecs (balPole lrows)} unstabilized",
    " (\{balDelta (balPole rows - balPole lrows)}),",
    " pole/floor \{balMilli (balFactorMilli cs rows)} against \{balMilli (balFactorMilli cs lrows)}\n",
  ]

-- Gates the preference actually HELD: still on the row they were committed to,
-- where the bare-LPT packing would have moved them.
--
-- NOT "gates the two packings disagree about", which is the larger and
-- misleading number.  Holding one gate shifts the row loads every LATER
-- placement is measured against, so bare LPT and the stabilized packing can
-- also disagree about gates that were themselves MOVED — stability_preference
-- has exactly one of each, and reporting 2 there under the word "held" would be
-- a count that does not mean what the sentence around it says.
balHeldCount : List Place -> List Place -> Int
balHeldCount [] _ = 0
balHeldCount (p :: ps) qs
  | p.pto == p.pfrom && balPlaceOf p.pname qs /= p.pto = 1 + balHeldCount ps qs
  | otherwise = balHeldCount ps qs

balMoved : List Place -> Int
balMoved [] = 0
balMoved (p :: ps)
  | p.pfrom /= p.pto = 1 + balMoved ps
  | otherwise = balMoved ps

-- ── Thin-evidence visibility (S-4, #2178/#2207) ─────────────────────────────
--
-- "A gate balanced off a single sample is a fact the tool states, not one a
-- reader has to go find." Bucketing (above) makes the SCORE tolerant of
-- ordinary noise; it does not make a one-sample median any less thin. Both
-- facts are true at once, so both get reported.
balThinSamples : Int
balThinSamples = 2

balThinCount : List GateCost -> Int
balThinCount [] = 0
balThinCount (c :: cs)
  | c.samples < balThinSamples = 1 + balThinCount cs
  | otherwise = balThinCount cs

-- Printed unconditionally in ordinary output (never behind a flag): even
-- "0 of N" is worth stating, because it is the reader's evidence that the
-- baseline is not currently resting on single-sample data, not merely an
-- absence of a warning they might otherwise wonder about.
balThinLine : List GateCost -> String
balThinLine base =
  "  \{intToString (balThinCount base)} of \{intToString (listLen base)} gates are scheduled off a single sample (samples < \{intToString balThinSamples})\n"

-- ── Out-of-sample error of the packing statistic (S-2, #2222) ───────────────

{- | What the packing statistic's estimates are actually WORTH, printed in
   ordinary output beside the projection they underwrite.

   Before S-2 the balancer scheduled on `medianMs` with NO STATED ERROR: every
   number in this report was a point estimate presented as if exact, and the
   only account of its accuracy was a prose claim in `balCalibLines` that the
   median "systematically underestimates".  True, as it turns out — but nobody
   had measured by how much, and the two doc-comments asserting the baseline's
   sample state had both gone stale within two ingests.  A figure the tool
   derives on every run cannot rot that way.

   THE PROTOCOL, and why it is out-of-sample.  An estimate validated against
   the samples that defined it is an in-sample residual and is worth nothing:
   the median of three numbers is trivially close to those three numbers.  So
   each recorded run is held out in turn, the statistic for every gate is
   recomputed from the OTHER runs' samples ONLY, and the sum of those
   estimates is scored against the held-out run's actual total.  No estimate
   is ever graded against a sample that helped produce it.

   LEAVING OUT A RUN REQUIRES KNOWING WHICH SAMPLE CAME FROM IT, AND THAT
   IS READ, NEVER INFERRED (FR-1, #2222 review S0-1).  Until FR-1 this block
   inferred it: `ms[i]` was taken to be the i-th retained run's sample whenever
   a gate's `samples` equalled the number of distinct runIds in `runs[]`, on
   the argument that a gate receives at most one sample per run.  The premise
   is true and the conclusion does not follow.  `test/gate_cost_ingest.sh`
   trims `runs[]` by total ROW count (`MAX_RUNS`, one row per
   `runId:runAttempt:shard`) and each gate's `ms` by SAMPLE count
   (`MAX_SAMPLES`), independently, per gate — the two counters are unrelated,
   and they agreed only because the committed file happened to hold exactly
   3 runs x 8 shards with no gate having ever missed one.  One gate failing
   one run puts that gate's count back to equal with the ALIGNMENT wrong, and
   every fold then grades one run's estimate against a different run's
   measurement, at exit 0, with no warning.

   So the join is now by runId, exactly: a gate contributes its sample for
   fold `i` only if exactly one of its `sampleRuns` entries equals the i-th
   recorded runId.  Zero matches (a failed gate, a sample older than the
   retained run window, or a legacy sample with no attribution at all) and
   ambiguous matches (two samples claiming one runId) both EXCLUDE the gate
   rather than positioning it.

   THE ADMITTED SET IS THE SAME ACROSS EVERY FOLD, DELIBERATELY.  A gate
   missing run 2's sample could still be folded into runs 1 and 3, but then
   each row of the table below would be a sum over a different set of gates
   and the `predicted`/`actual` columns would not be comparable row to row —
   a reader would be looking at three totals of three different things.  So
   the admission is all-or-nothing per gate: a gate is folded in only if it
   carries an exactly attributed sample for EVERY recorded run, and the
   header states how many gates that is out of how many are schedulable.

   AND IF NOTHING QUALIFIES, THERE IS NO NUMBER.  A baseline whose samples
   predate `sampleRuns` (every baseline committed before FR-1) has no
   attribution to join on, so this block prints what it does not know and how
   many samples that verdict rests on.  It never falls back to the count-based
   inference: the whole defect was a plausible number where an absence
   belonged.

   A gate short a sample is also exactly the case the `balCalibLines` residual
   blames on failed gates, so the two accounts stay consistent.

   THE FIGURE IS AN UPPER BOUND ON THE PRODUCTION ERROR, NOT AN ESTIMATE OF
   IT.  Holding out one of N samples trains the statistic at N-1, one below
   what the committed file actually schedules from, and fewer samples is
   strictly worse.  Read it as "no worse than this". -}
balOosBlock : List GateCost -> List Cand -> List RunRecord -> String
balOosBlock base cs runs =
  let ids = balRunIds runs []
  let nr = listLen ids
  if nr < 2 then
    "  out-of-sample error of the packing statistic: not derivable (\{intToString nr} recorded run(s); predicting one run from the others needs at least two)\n"
  else
    let vs = balOosVecs base cs ids
    let ne = listLen vs
    if ne == 0 then
      "  out-of-sample error of the packing statistic: not derivable — \{intToString (balAttrKnown base cs)} of \{intToString (balAttrTotal base cs)} retained samples carry run attribution, and no schedulable gate carries an exactly attributed sample from each of the \{intToString nr} recorded runs\n"
    else
      stringConcat [
        "  out-of-sample error of the packing statistic (leave-one-run-out over the \{intToString nr} runs in runs[], across the \{intToString ne} of \{intToString (listLen cs)} schedulable gates carrying a run-attributed sample from every run):\n",
        joinNl (balOosFolds vs ids 0 nr),
        "\n",
        balOosSummary vs nr,
        balOosDriftLine base,
      ]

balOosFolds : List (List Int) -> List String -> Int -> Int -> List String
-- Bound: list built in tail position modulo cons: a where-local go loses the constant-stack loop until the lambda-lift pass (#4878); convert then.
-- lint-disable-next-line rule-threaded-invariant
balOosFolds vs ids i nr
  | i >= nr = []
  | otherwise =
    let p = balOosPred vs i
    let a = balOosAct vs i
    "    run \{balPadR 13 (balNthStr i ids)} predicted \{balPadL 9 (balSecs p)}   actual \{balPadL 9 (balSecs a)}   \{balPadL 7 (balPct1 (p - a) a)}"
      :: balOosFolds vs ids (i + 1) nr

-- The bias is the number a reader should carry away, so it says which way it
-- points: the median is the LOW-side robust choice, and the underestimate is
-- the price of a statistic one wild sample cannot move.  `gate_cost.packStat`
-- carries the measurement that settled that trade.
balOosSummary : List (List Int) -> Int -> String
balOosSummary vs nr =
  let p = balOosPredAll vs 0 nr
  let a = balOosActAll vs 0 nr
  "    mean |error| \{balTenth (balOosAbsPm vs 0 nr 0 / nr)}   systematic bias \{balPct1 (p - a) a} (the median is the low-side robust choice — see gate_cost.packStat)\n"

-- `packStat` and the committed `medianMs` are two spellings of ONE rule, kept
-- equal only by `test/gate_cost_ingest.sh`'s awk `median()` and
-- `gate_cost.packStat` agreeing.  Counting the rows where they disagree turns
-- a drift between those two into a printed number rather than a silently
-- different score.  Expected to be 0, and printed only when it is not.
balOosDriftLine : List GateCost -> String
balOosDriftLine base =
  let n = balStatDrift base
  if n == 0 then
    ""
  else
    "    WARNING: \{intToString n} baseline row(s) carry a medianMs that the packing statistic does not reproduce — the ingester and gate_cost.packStat have drifted; re-ingest before trusting a placement\n"

balStatDrift : List GateCost -> Int
balStatDrift [] = 0
balStatDrift (c :: cs)
  | packStat c.ms == c.medianMs = balStatDrift cs
  | otherwise = 1 + balStatDrift cs

-- The sample vectors of the schedulable gates that carry an exactly
-- run-attributed sample for every recorded run, each REORDERED into `ids`
-- order so that index i genuinely is run i — which is the property the whole
-- block turns on and the property the old count check did not establish.  A
-- gate the baseline has no row for is already a hard error upstream
-- (`balUncosted`), so the `None` arm here is unreachable in a real run and
-- drops rather than guesses.
balOosVecs : List GateCost -> List Cand -> List String -> List (List Int)
-- Bound: list built in tail position modulo cons: a where-local go loses the constant-stack loop until the lambda-lift pass (#4878); convert then.
-- lint-disable-next-line rule-threaded-invariant
balOosVecs _ [] _ = []
balOosVecs base (c :: cs) ids = match costRowOf c.crun base
  None => balOosVecs base cs ids
  Some g => match balOosVecFor g ids
    None => balOosVecs base cs ids
    Some v => v :: balOosVecs base cs ids

-- `Some v` only when EVERY id resolves; one miss drops the whole gate, per
-- the "same admitted set across every fold" rule in `balOosBlock`.
balOosVecFor : GateCost -> List String -> Option (List Int)
balOosVecFor _ [] = Some []
balOosVecFor g (r :: rs) = do
  v <- balSampleForRun r g.ms g.sampleRuns None
  map (v :: _) (balOosVecFor g rs)

-- The one sample of `g` attributed to run `r`, or `None` if there are zero or
-- more than one.  TWO is as disqualifying as zero: a runId that appears twice
-- in one gate's `sampleRuns` (a re-run recorded under a second runAttempt,
-- say) leaves no fact about which of the two samples "is" that run, and
-- picking either would be the same guess in a smaller costume.  An
-- unattributed sample carries the empty string and matches no real runId, so
-- legacy rows fall out here without a special case.
balSampleForRun : String -> List Int -> List String -> Option Int -> Option Int
balSampleForRun _ [] _ acc = acc
balSampleForRun _ _ [] acc = acc
balSampleForRun r (m :: ms) (s :: ss) acc
  | s /= r = balSampleForRun r ms ss acc
  | otherwise = match acc
    None => balSampleForRun r ms ss (Some m)
    Some _ => None

-- How many retained samples across the schedulable gates carry ANY run
-- attribution, and how many there are in total.  Printed together in the
-- not-derivable line so the reader can tell "this baseline predates the
-- field" (0 of N) from "attribution exists but no gate spans every run".
balAttrKnown : List GateCost -> List Cand -> Int
balAttrKnown _ [] = 0
balAttrKnown base (c :: cs) = match costRowOf c.crun base
  None => balAttrKnown base cs
  Some g => balCountAttr g.sampleRuns + balAttrKnown base cs

balCountAttr : List String -> Int
balCountAttr [] = 0
balCountAttr (s :: ss)
  | s == "" = balCountAttr ss
  | otherwise = 1 + balCountAttr ss

balAttrTotal : List GateCost -> List Cand -> Int
balAttrTotal _ [] = 0
balAttrTotal base (c :: cs) = match costRowOf c.crun base
  None => balAttrTotal base cs
  Some g => listLen g.ms + balAttrTotal base cs

balOosPred : List (List Int) -> Int -> Int
balOosPred [] _ = 0
balOosPred (v :: vs) i = packStat (balDropNth i v) + balOosPred vs i

balOosAct : List (List Int) -> Int -> Int
balOosAct [] _ = 0
balOosAct (v :: vs) i = balNth i v + balOosAct vs i

balOosPredAll : List (List Int) -> Int -> Int -> Int
balOosPredAll vs i0 nr = go i0
  where
    go i
      | i >= nr = 0
      | otherwise = balOosPred vs i + go (i + 1)

balOosActAll : List (List Int) -> Int -> Int -> Int
balOosActAll vs i0 nr = go i0
  where
    go i
      | i >= nr = 0
      | otherwise = balOosAct vs i + go (i + 1)

-- Per-fold RELATIVE errors, summed in per-mille and averaged by the caller.
-- Per-fold rather than pooled: a fold's own total is the denominator its own
-- error means anything against.
balOosAbsPm : List (List Int) -> Int -> Int -> Int -> Int
balOosAbsPm vs i0 nr acc0 = go i0 acc0
  where
    go i acc
      | i >= nr = acc
      | otherwise =
        let p = balOosPred vs i
        let a = balOosAct vs i
        let d = if p >= a then p - a else a - p
        go (i + 1) (acc + (if a > 0 then d * 1000 / a else 0))

balDropNth : Int -> List Int -> List Int
balDropNth _ [] = []
balDropNth i (x :: xs)
  | i <= 0 = xs
  | otherwise = x :: balDropNth (i - 1) xs

-- The distinct runIds of `runs[]`, in file order (oldest first) — the same
-- order `ms` is appended in, which is what makes index i mean run i.
balRunIds : List RunRecord -> List String -> List String
balRunIds runs acc = balRunIdsGo runs acc (S.fromList acc)

-- `acc` is newest-first for the final reversal; `seen` answers membership.
balRunIdsGo : List RunRecord -> List String -> S.Set String -> List String
balRunIdsGo [] acc _ = balRevStrs acc []
balRunIdsGo (r :: rs) acc seen
  | S.has r.runId seen = balRunIdsGo rs acc seen
  | otherwise = balRunIdsGo rs (r.runId :: acc) (S.insert r.runId seen)

balRevStrs : List String -> List String -> List String
balRevStrs [] acc = acc
balRevStrs (x :: xs) acc = balRevStrs xs (x :: acc)

balNthStr : Int -> List String -> String
balNthStr _ [] = ""
balNthStr i (x :: xs)
  | i <= 0 = x
  | otherwise = balNthStr (i - 1) xs

-- ── Coverage: the governed/exempt split (#2596 item 4) ──────────────────────
--
-- `balReport` names the count it PACKS, and the registry is larger than that.
-- The difference is not a rounding note.  A gate whose `shard` is the
-- `other-job` sentinel is scheduled by one of ci.yml's hand-written job blocks,
-- which invokes it by literal path; only test/run_gates.sh exports
-- GATE_TIMING_JSON, so no cost sample can reach test/gate_cost_baseline.json
-- for such a gate.  And `balCands`/`balUncosted` skip the sentinel regardless
-- of whether a cost exists, so even a measured one would never move the pole.
-- The exemption is structural, not an oversight: the pole/floor above governs
-- the `gates` matrix alone, and these gates' wall clock lives outside it.
-- Printing the split — with the names — is what keeps that exemption auditable
-- rather than silent.
balExemptNames : List Gate -> List String
balExemptNames [] = []
balExemptNames (g :: gs)
  | g.shard == balOtherJob = g.name :: balExemptNames gs
  | otherwise = balExemptNames gs

balCoverage : List Gate -> String
balCoverage gates =
  let ex = balExemptNames gates
  let n = listLen gates
  let e = listLen ex
  let headLine =
    "  coverage: \{intToString n} registry gates = \{intToString (n - e)} governed by the packing above + \{intToString e} exempt (shard = \"\{balOtherJob}\")\n"
  if e == 0 then
    headLine
  else
    stringConcat [
      headLine,
      "  an exempt gate is scheduled by a hand-written ci.yml job block by literal\n",
      "  path, not through test/run_gates.sh — the only caller that exports\n",
      "  GATE_TIMING_JSON — so no cost sample reaches test/gate_cost_baseline.json\n",
      "  for it, and the packer skips the sentinel whether or not a cost exists.\n",
      "  Its wall clock is OUTSIDE the pole/floor above, which is the `gates`\n",
      "  matrix alone.  Ungoverned by this budget, by name:\n",
      joinNl (balIndent ex),
      "\n",
    ]

-- The projection block both `--check` and the mutating form print, verbatim.
-- One renderer, so the two can never describe different packings.
balReport : String ->
  Setup ->
  List Cand ->
  List Row ->
  List Place ->
  List RunRecord ->
  String
balReport label s cs rs ps runs = stringConcat [
  "  \{label}: \{intToString (listLen cs)} schedulable gates over \{intToString (listLen rs)} rows\n",
  if s.modelled then
    "  predicted row JOB wall clock (fixed setup + Wasm oracle + makespan of the row's oracle builds + makespan of the per-gate baseline medians over the row's recorded workers; * = borrowed/defaulted worker count):\n"
  else
    "  predicted row wall clock (makespan of the per-gate baseline medians over the row's recorded workers; * = borrowed/defaulted worker count):\n",
  joinNl (balRowLines rs runs),
  "\n",
  balSetupLines s (balLateLine rs /= ""),
  balLateLine rs,
  "  pole \{balSecs (balPole rs)} (\{balPoleRow rs})   median \{balSecs (balMedian rs)}   floor \{balSecs (balFloor cs rs)}   pole/floor \{balMilli (balFactorMilli cs rs)}\n",
  balFloorLine cs rs,
  "  gates whose row changes: \{intToString (balMoved ps)}\n",
]

-- ── The decision ────────────────────────────────────────────────────────────

-- HYSTERESIS MUST NEVER PRESERVE AN ILLEGAL ASSIGNMENT.
--
-- This is the first test for a reason, and it was not in the first draft: the
-- wasm_only_row fixture caught it.  There, a gate needing wasm-tools sat on
-- a row with `wasm_arm = false`, and moving it to the one legal row changed
-- the pole by 10ms out of 310 — far inside the 5% band.  So the balancer
-- reported "unchanged (within the hysteresis band)", exited 0, and left the
-- gate scheduled on a row where its toolchain is absent.
--
-- A band that damps churn is correct; a band that damps a CORRECTNESS repair
-- is a silent wrong answer.  Cost is what the margin is allowed to weigh, and
-- legality is not a cost.
balCurrentLegal : List Cand -> List Row -> Bool
balCurrentLegal [] _ = True
balCurrentLegal (c :: cs) rs
  | c.needsWasm && not (balRowIsWasm c.curRow rs) = False
  | c.needsOracleJob && not (balRowHasOracle c.curRow rs) = False
  | otherwise = balCurrentLegal cs rs

{- | THE BAND ANNOTATES; IT NO LONGER DECIDES (S-4, #2178).

   S-3 gave the band a THIRD job beyond damping churn: when the committed
   assignment differed from the target by less than `balMarginPct` of the pole,
   the balancer kept the committed one and exited 0.  That made "the derived
   assignment" a SET rather than a value, and a check can only ever police a
   value.  Measured on the balanced registry, moving `diff_compiler_source_bytes`
   from `tools` to `types` by hand shifted the pole by 0s, so
   `medaka gate balance --check` reported *"already balanced"* and exited 0 —
   the hand edit this slice exists to make red.

   The argument is S-3's own, one step further.  Its comment above says a band
   that damps a CORRECTNESS repair is a silent wrong answer, because "legality
   is not a cost".  DERIVEDNESS is not a cost either: the whole point of
   #2178 is that `shard` stops being data a human may choose, and a band that
   silently ratifies a human's choice is that property's only hole.

   So the emitted assignment is now always `balTarget` — a pure function of
   (rows, costs, toolchains).  The band survives as the REPORT's account of how
   much a move was worth, and `balMarginPct` is still what that account is
   measured against.

   Idempotence is unaffected and is now trivial rather than argued: the target
   is a fixed point of itself, so a second run on an unchanged baseline emits
   byte-identical text and `balWrite` writes nothing.

   What the band cost, and what is paid for it: a baseline re-ingest whose
   noise moves a gate now moves that gate in `test/gates.toml` too, so a
   re-ingest commit carries a matrix reshuffle it could otherwise skip.
   That is the price of the assignment being checkable at all, and the repair
   is two mechanical commands (`medaka gate balance`, `make gen-ci`), not a
   judgement call.

   THAT PRICE IS NOW PARTLY PAID BACK, AND NOT BY REINSTATING THIS BAND
   (S-3, #2218).  Re-ingests became scheduled (S-1), so "a reshuffle per
   re-ingest" stopped being occasional: measured on this registry, an ordinary
   ±2% perturbation moved 89–128 of 202 gates.  The response is
   `balPickStable` — an incumbent preference INSIDE the packing, taking the
   committed `shard` as an explicit argument — and the distinction from what
   this comment describes is the entire point.  The band declined to emit a
   derived value; the preference derives a different value, from a wider input
   list, and `--check` re-derives it from committed bytes exactly as before.
   The four annotations below are unchanged and still describe the WHOLE
   assignment's pole gain; `balStabLine` is where the preference's own
   arithmetic is reported. -}
balBandNote : Bool -> Bool -> Bool -> String
balBandNote True _ _ = " — OVERRIDDEN (illegal assignment)"
balBandNote _ True _ = " — TAKEN"
balBandNote _ _ True =
  " — OVERRIDDEN (the committed assignment is not the derived one)"
balBandNote _ _ _ =
  " — not reached (the committed assignment already IS the derived one)"

-- The first gate whose committed row is not its derived row, for the check's
-- message.  A `git diff` of 164 lines does not tell a reader WHICH gate the
-- tool disagrees about, and that is the only fact they need.
balFirstMove : List Place -> Option Place
balFirstMove [] = None
balFirstMove (p :: ps)
  | p.pfrom /= p.pto = Some p
  | otherwise = balFirstMove ps

balMoveLine : List Place -> String
balMoveLine ps = match balFirstMove ps
  None => ""
  Some p =>
    "  first divergence: '\{p.pname}' is committed on row '\{p.pfrom}' but derives to '\{p.pto}'.\n"

{- | The enforcement.  Distinguishes the two ways the budget can be missed,
   because they need different repairs: a packing this command could fix, or
   one gate that has to get faster before any packing can.

   THE SPLIT IS NOW ON WHAT SETS THE FLOOR, NOT ON WHETHER ONE GATE BLOWS THE
   TARGET (S-4, #2216) — and that is a narrowing, deliberately.  Under
   `pole / median` the indivisible-gate branch fired whenever one gate was
   expensive relative to the typical row, which is a fact about the SUITE and
   was the perverse red (`nonpole_speedup.toml`): that case now scores 1.000 and
   is not a refusal at all, because the floor moved up with the gate.

   What survives is the case where it is still true: the floor is a lower bound
   and not always an achievable makespan (500 + three 300s over three rows floors
   at 500 and cannot beat 600), so a miss whose floor is gate-set is a miss
   indivisibility caused.  The message keeps the sentence that made the old one
   worth reading — a reader must leave it knowing the gate has to get FASTER
   (or be split), not just that a number is renamed — while stating honestly
   that a repack may still close part of the gap.  Pointing a reader at
   "rebalance harder" when the answer is "this gate must get faster" costs them
   the whole investigation; pointing them the other way costs the same. -}
balEnforce : List Cand -> List Row -> Option String
balEnforce cs rs
  | balFactorMilli cs rs <= balTargetMilli = None
  | balFloorIsGate cs rs =
    Some
      (stringConcat [
        "medaka gate balance: the emitted assignment misses the pole/floor budget of ",
        balMilli balTargetMilli,
        " (it is ",
        balMilli (balFactorMilli cs rs),
        ").\n",
        "  The floor is '\{(balMaxCand cs).cname}' alone, at \{balSecs (balFloorGateMs cs)}, against a pole of \{balSecs (balPole rs)}.\n",
        "  Gates are indivisible, so the pole can never go below the most expensive\n",
        "  gate, and the rest of this gap is what would not fit around it.  This is\n",
        "  a gate that has to get FASTER (or be split); repacking cannot move the\n",
        "  floor while it stands.\n",
      ])
  | otherwise =
    Some
      (stringConcat [
        "medaka gate balance: the emitted assignment misses the pole/floor budget of ",
        balMilli balTargetMilli,
        " (it is ",
        balMilli (balFactorMilli cs rs),
        ").\n",
        "  No single gate explains it — the floor is \{balSecs (balFloor cs rs)} and no gate costs that\n",
        "  much — so this is the packing: rows within budget exist and the heuristic\n",
        "  did not find them.\n",
      ])

-- ── Writing the assignment back ─────────────────────────────────────────────

-- The new `shard` value for every entry, in FILE ORDER — `other-job` entries
-- included, carrying their sentinel through unchanged, so the list lines up
-- one-for-one with the file's `[[gate]]` blocks and `balSplice` never has to
-- decide which entries it is allowed to skip.
balShardValues : List Gate -> List Place -> List String
balShardValues [] _ = []
balShardValues (g :: gs) ps
  | g.shard == balOtherJob = balOtherJob :: balShardValues gs ps
  | otherwise = balPlaceOf g.name ps :: balShardValues gs ps

balPlaceOf : String -> List Place -> String
balPlaceOf n [] = n
balPlaceOf n (p :: ps)
  | p.pname == n = p.pto
  | otherwise = balPlaceOf n ps

-- Targeted line replacement: every `shard = "…"` line inside a `[[gate]]`
-- block becomes that gate's new value, and every other byte of the file is
-- copied verbatim.  Not a TOML round-trip — `stdlib/toml.mdk` has no
-- serializer, and re-emitting 230 hand-written entries (with their comment
-- blocks) from a parse tree would rewrite far more than the field that
-- changed.
--
-- The `[[shard]]` tables at the foot of the file carry no `shard =` key, and
-- `inGate` goes false at the first of them, so the row definitions are out of
-- reach by construction as well as by key name.
balSplice : List String -> List String -> Result String (List String)
balSplice vals src = balSpliceGo vals src False []

balSpliceGo : List String ->
  List String ->
  Bool ->
  List String ->
  Result String (List String)
balSpliceGo [] [] _ acc = Ok (reverseL acc)
balSpliceGo vs [] _ _ =
  Err
    "medaka gate balance: test/gates.toml has fewer [[gate]] shard lines than entries (\{intToString (listLen vs)} unplaced)"
balSpliceGo vs (l :: ls) inGate acc
  | l == "[[gate]]" = balSpliceGo vs ls True (l :: acc)
  | l == "[[shard]]" = balSpliceGo vs ls False (l :: acc)
  | inGate && startsWith "shard = \"" l = match vs
    [] =>
      Err
        "medaka gate balance: test/gates.toml has more [[gate]] shard lines than entries"
    v :: rest => balSpliceGo rest ls inGate ("shard = \"\{v}\"" :: acc)
  | otherwise = balSpliceGo vs ls inGate (l :: acc)

-- Everything that can go wrong before a byte is written, as one `Result`: the
-- projection to print, and the registry text to write.  `ciNewText`'s shape,
-- for `ciCmdBody`'s reason — the mutating form and `--check` must compute the
-- SAME answer and differ only in what they do with it.
-- `gateOrcs` (each schedulable gate's scraped `test/bin/<name>` set) and
-- `entries` (`build_oracles.sh --list`) are read by the caller; see `Setup`.
export
balNewText : String ->
  String ->
  String ->
  List (String, List String) ->
  List String ->
  List String ->
  Result String (String, String)
balNewText regPath regSrc baseSrc gateOrcs entries multicall =
  match parseRegistry regSrc
    Err m => Err "medaka gate balance: \{m}"
    Ok gates => match parseShards regSrc
      Err m => Err "medaka gate balance: \{m}"
      Ok shs => match parseCostBaseline baseSrc
        Err m => Err "medaka gate balance: \{m}"
        -- `runs[]` (#2208: jobs/parallel/rowElapsedMs) is LOAD-BEARING as of
        -- this slice: `jobs` is the width of the worker pool each row's makespan
        -- is computed over, and `rowElapsedMs` is what that prediction is
        -- calibrated against.  S-1 landed the read; this is what consumes it.
        Ok base => match parseCostRuns baseSrc
          Err m => Err "medaka gate balance: \{m}"
          Ok runsRead => match balSetupOf baseSrc gateOrcs entries multicall
            Err m => Err "medaka gate balance: \{m}"
            Ok setup => match balUnknownRows shs gates
              b :: bs =>
                Err
                  "medaka gate balance: \{regPath}: gate(s) name a shard with no [[shard]] row: \{joinSpace (b :: bs)}"
              [] => match balUncosted base gates
                u :: us =>
                  Err
                    (stringConcat [
                      "medaka gate balance: \{intToString (listLen (u :: us))} schedulable gate(s) have no row in the cost baseline:\n",
                      joinNl (balIndent (u :: us)),
                      "\n  Refusing to pack: a missing cost is not a cheap gate, it is an\n",
                      "  unknown one, and treating it as 0 would pile it onto the lightest row.\n",
                      "  Re-ingest the baseline (test/gate_cost_ingest.sh) or fix the gate's `run`.\n",
                    ])
                [] => match balPinErrors gates shs
                  e :: es =>
                    Err
                      (stringConcat [
                        "medaka gate balance: \{regPath}: a closed row's membership does not match its declared `pinned_gates`:\n",
                        joinNl (balIndent (e :: es)),
                        "\n  A `full_cores` row is CLOSED: the packer moves nothing onto it and\n",
                        "  nothing off it, so its members are the one `shard` value no cost\n",
                        "  measurement derives.  They are DECLARED in that [[shard]] row's\n",
                        "  `pinned_gates` and checked against the registry in both directions,\n",
                        "  so a hand-moved `shard` cannot be adopted as the new pin.\n",
                        "  Repair the gate's `shard`; change `pinned_gates` only when the row's\n",
                        "  membership is genuinely meant to differ, and say why in its rationale\n",
                        "  file (docs/ops/GATE-REGISTRY-DESIGN.md §2).\n",
                      ])
                  [] => balCompute regPath setup gates shs base runsRead regSrc

balIndent : List String -> List String
balIndent [] = []
balIndent (x :: xs) = "    \{x}" :: balIndent xs

balSetupOf : String ->
  List (String, List String) ->
  List String ->
  List String ->
  Result String Setup
balSetupOf baseSrc gateOrcs entries multicall = do
  ocs <- parseOracleCosts baseSrc
  balSetup ocs gateOrcs entries multicall

balCompute : String ->
  Setup ->
  List Gate ->
  List Shard ->
  List GateCost ->
  List RunRecord ->
  String ->
  Result String (String, String)
balCompute regPath setup gates shs base runs regSrc =
  let wait = balWaitMs setup shs
  let cs = balCands setup wait base gates
  let rows0 = balRows setup.price wait runs shs
  -- Cost-descending into BOTH scorings — `balAdd`'s and `balCurrent`'s notes.
  let (_, curRows) = balCurrent (balSortCands cs) rows0
  do
    (ps, rows) <- balTarget True cs rows0
    let illegal = not (balCurrentLegal cs curRows)
    let gains = balPole rows * 100 < balPole curRows * (100 - balMarginPct)
    let moved = balMoved ps > 0
    let label =
      if illegal then
        "rebalanced (the committed assignment ran a gate on a row lacking its toolchain or its oracles)"
      else if moved then
        "rebalanced"
      else
        "unchanged (the committed assignment is already the derived one)"
    let head = stringConcat
      [
        "medaka gate balance: \{regPath}\n",
        balReport label setup cs rows ps runs,
        balCoverage gates,
        balThinLine base,
        balOosBlock base cs runs,
        balStabLine cs rows0 ps rows,
        "  hysteresis: a move needs a pole gain of more than \{intToString balMarginPct}%",
        balBandNote illegal gains moved,
        "\n  budget pole/floor \{balMilli balTargetMilli}",
        if balFactorMilli cs rows <= balTargetMilli then
          " — MET\n"
        else
          " — MISSED\n",
        balMoveLine ps,
        -- Scored against `curRows`, never `rows`: the recorded wall clock came
        -- from the COMMITTED assignment, so comparing it to the DERIVED one
        -- would grade the model against a gate set that has never run.
        "  calibration — last recorded CI wall clock vs this model's prediction for the COMMITTED assignment:\n",
        if setup.modelled then
          "  (recorded and predicted are the GATE wall, rowElapsedMs; the job-wall line under each row grades the predicted job wall against jobWallMs, the Actions job duration)\n"
        else
          "",
        joinNl (balCalibLines cs curRows runs),
        "\n",
        balJobSummary cs curRows runs,
      ]
    match balEnforce cs rows
      Some m => Err "\{head}\{m}"
      None => match balSplice (balShardValues gates ps) (splitNl regSrc)
        Err m => Err "\{head}\{m}"
        Ok outLines => Ok (head, joinNl outLines)

-- ── `gate budget` — #2180's governor (S-5) ──────────────────────────────────
--
-- A required, cheap, TEXT-ONLY gate — no build, `gate verify`'s shape — that
-- reds on any of four clauses:
--
--   (a) a schedulable gate has no cost baseline entry (`balUncosted`'s
--       condition). The sprint contract's literal clause (a) — "a registry
--       entry lacks a cost declaration" — cannot occur: `cost` is a REQUIRED
--       TOML field (`reqStr i "cost" e`) and a registry missing it fails to
--       PARSE, long before this gate runs. `balUncosted`'s "a schedulable
--       gate the packer cannot price" is the state that both can occur and
--       matters.
--   (b) a gate's measured cost has eaten into the tolerance-adjusted timeout
--       its declared `cost` class implies (`timeoutFor`). The class is not
--       free-floating metadata — it is what kills the gate — so "declared
--       class no longer matches reality" is measurable exactly here.
--   (c) the projected `pole/floor` (S-4's metric, `balTargetMilli`) exceeds
--       budget on the SAME assignment `gate balance --check` derives —
--       computed from `balCands`/`balRows`/`balTarget`, which already skip
--       `other-job` gates, so an `other-job` gate's (nonexistent) cost never
--       contributes here either.
--   (d) a baseline row names no gate the registry currently declares — the
--       REVERSE of (a). Neither `gate verify` (registry-only, never opens the
--       baseline) nor `gate balance`/(a) (only ever ask "does this registry
--       gate have a price") looks the other way, so a gate deleted from
--       `test/gates.toml` leaves its cost history behind forever with nothing
--       noticing (a removed gate's row sits in the baseline through any
--       number of clean `gate verify` runs).
--
-- Any clause may be accepted on purpose with a structured, greppable
-- acknowledgment: a trailer line on an AUTHORED commit message in the change
-- under test. There is no PR body in a merge_group run, so an authored
-- commit message is the one thing the queue can always see. The `.sh` gate
-- script obtains that text and passes it via `--commit-message`; this module
-- touches no git state itself, so every clause stays testable on plain
-- strings.
--
-- With no explicit `ref:` on pull_request or merge_group, `actions/checkout@v4`
-- checks out a SYNTHETIC merge commit as HEAD — GitHub boilerplate, never the
-- author's own text — so `git log -1 --pretty=%B` on HEAD cannot recover the
-- trailer above. `.github/workflows/ci.yml` resolves the authored commit
-- instead and hands it to `test/diff_compiler_gate_budget.sh` via
-- `GATE_BUDGET_COMMIT_MSG`, which passes it on via `--commit-message` — those
-- two are where the real mechanism lives. See docs/ops/GATE-REGISTRY-DESIGN.md
-- §14 for the measured evidence.

-- The exact trailer a reader pastes: `Gate-Budget-Override: <token>`, one per
-- violation accepted, free text after the token (a human reason) never
-- machine-checked. Multiple lines are read one violation per line.
budgetOverridePrefix : String
budgetOverridePrefix = "Gate-Budget-Override: "

budgetOverrideTokens : String -> List String
budgetOverrideTokens msg = budgetTokensFromLines (splitNl msg)

budgetTokensFromLines : List String -> List String
budgetTokensFromLines [] = []
budgetTokensFromLines (l :: ls)
  | startsWith budgetOverridePrefix (trimAscii l) =
    budgetFirstWord
        (trimAscii (budgetDropPrefix budgetOverridePrefix (trimAscii l)))
      :: budgetTokensFromLines ls
  | otherwise = budgetTokensFromLines ls

budgetDropPrefix : String -> String -> String
budgetDropPrefix pre s = stringSlice (stringLength pre) (stringLength s) s

budgetFirstWord : String -> String
budgetFirstWord s = match splitOnChar ' ' s
  [] => s
  w :: _ => w

budgetAcked : String -> String -> Bool
budgetAcked commitMessage token =
  contains token (budgetOverrideTokens commitMessage)

budgetCountUnacked : String -> List String -> Int
budgetCountUnacked _ [] = 0
budgetCountUnacked commitMessage (t :: ts)
  | budgetAcked commitMessage t = budgetCountUnacked commitMessage ts
  | otherwise = 1 + budgetCountUnacked commitMessage ts

-- ── Clause (a) ───────────────────────────────────────────────────────────────

-- The pair is (gate name, baseline key). Both are needed and they are not
-- interchangeable: the override token is minted from the NAME, because that
-- is what a reader has in front of them in `test/gates.toml`, while the
-- lookup that failed was keyed on `baselineKey g.run`. Rendering only the
-- name hides which string the baseline was actually searched for, which is
-- the whole diagnosis when a `run` path was renamed.
budgetUncosted : List GateCost -> List Gate -> List (String, String)
budgetUncosted _ [] = []
budgetUncosted base (g :: gs)
  | g.shard == balOtherJob = budgetUncosted base gs
  | otherwise = match costOf g.run base
    Some _ => budgetUncosted base gs
    None => (g.name, baselineKey g.run) :: budgetUncosted base gs

budgetUncostedTokens : List (String, String) -> List String
budgetUncostedTokens [] = []
budgetUncostedTokens ((n, _) :: ns) = "uncosted:\{n}" :: budgetUncostedTokens ns

budgetUncostedLines : String -> List (String, String) -> List String
budgetUncostedLines _ [] = []
budgetUncostedLines commitMessage ((n, key) :: ns) =
  let tok = "uncosted:\{n}"
  let ack = if budgetAcked commitMessage tok then " [ACKNOWLEDGED]" else ""
  stringConcat [
      n, " (baseline key '", key, "')", ack,
      " — remedy: re-ingest the baseline (test/gate_cost_ingest.sh) so this",
      " gate gets a sample; the `cost` field is present, the packer just has",
      " no price yet, so there is nothing to declare or split here.",
      " Two causes reach this line. A BRAND-NEW gate, which has no baseline",
      " row until the nightly ingest runs. Or a gate whose `run` path was",
      " renamed, which changes the key and abandons the old row: if clause",
      " (d) also fired in this run, that orphan and this line are the SAME",
      " gate seen from both sides, and they discharge together.",
      " To accept unpriced on purpose, paste:\n    Gate-Budget-Override: ", tok,
      "\n", " A brand-new gate also reds a second, separate",
      " required check: `ci-gen-drift` runs `medaka gate balance --check`,",
      " and the balancer hard-refuses to run in the same commit that adds a",
      " gate with no cost sample — a hand-chosen `shard` does not fix this,",
      " only `medaka gate balance` may derive one. Discharge both in the same",
      " commit: get a real cost sample, then `medaka gate balance && make",
      " gen-ci` and commit both alongside this override.\n"
    ]
    :: budgetUncostedLines commitMessage ns

-- ── Clause (b) ───────────────────────────────────────────────────────────────
--
-- The tolerance is deliberately the SAME constant as clause (c)'s
-- (`balTargetMilli`, 1.125 = 1 + max(S-2's mean |error| 12.0%, bias 12.5%)):
-- one measured slack, used everywhere a noisy estimate is compared to a hard
-- line. `medianMs` can UNDERSTATE a gate's true cost by that much (S-2), so
-- comparing the raw measurement against the raw timeout would let a gate that
-- is actually over its own kill timeout read as compliant on a lucky sample.
budgetTimeoutMs : String -> Int
budgetTimeoutMs cost = timeoutFor 0 cost * 1000

budgetToleratedMs : String -> Int
budgetToleratedMs cost = budgetTimeoutMs cost * 1000 / balTargetMilli

-- Schedulable, COSTED gates whose measured cost exceeds the tolerance-
-- adjusted ceiling for their declared class. Uncosted gates are clause (a)'s
-- alone — never double-reported here.
budgetOverClassGates : List GateCost -> List Gate -> List Gate
budgetOverClassGates _ [] = []
budgetOverClassGates base (g :: gs)
  | g.shard == balOtherJob = budgetOverClassGates base gs
  | otherwise = match costOf g.run base
    None => budgetOverClassGates base gs
    Some ms if ms > budgetToleratedMs g.cost =>
      g :: budgetOverClassGates base gs
    _ => budgetOverClassGates base gs

budgetOverClassTokens : List Gate -> List String
budgetOverClassTokens [] = []
budgetOverClassTokens (g :: gs) =
  "over-class:\{g.name}" :: budgetOverClassTokens gs

-- `timeoutFor`'s coupling is stated inline: re-classing a gate is not a free
-- label change, it changes when CI kills it.
budgetTimeoutRemedy : String
budgetTimeoutRemedy =
  "Re-classing a gate changes its CI kill timeout (cheap=300s / medium=900s / heavy=3600s, `timeoutFor`) — pick deliberately, not just to silence this gate."

budgetOverClassLines : List GateCost -> String -> List Gate -> List String
-- Bound: list built in tail position modulo cons: a where-local go loses the constant-stack loop until the lambda-lift pass (#4878); convert then.
-- lint-disable-next-line rule-threaded-invariant
budgetOverClassLines _ _ [] = []
budgetOverClassLines base commitMessage (g :: gs) =
  -- `ms` is always `Some` here — `budgetOverClassGates` only keeps gates
  -- `costOf` already resolved; the 0 fallback is unreachable, not a real cost.
  let ms = optionOr 0 (costOf g.run base)
  let tok = "over-class:\{g.name}"
  let ack = if budgetAcked commitMessage tok then " [ACKNOWLEDGED]" else ""
  stringConcat [
      "\{g.name} (\{g.cost}, measured \{balSecs ms}, tolerance-adjusted ceiling ",
      balSecs (budgetToleratedMs g.cost),
      " of a \{intToString (timeoutFor 0 g.cost)}s timeout)",
      ack,
      " — remedy: declare a higher `cost` class, split the gate into cheaper",
      " pieces, or demote it with `tiers = [\"nightly\"]` so it leaves the",
      " merge-required path. ",
      budgetTimeoutRemedy,
      " To accept the current cost on purpose, paste:\n    Gate-Budget-Override: ",
      tok,
      "\n",
    ]
    :: budgetOverClassLines base commitMessage gs

-- ── Clause (c) ───────────────────────────────────────────────────────────────
--
-- The SAME projection `gate balance --check` computes — `balCands` already
-- excludes `other-job` gates from packing entirely, so their (nonexistent)
-- cost cannot move this number by construction.
budgetPoleFactor : Setup ->
  List Gate ->
  List Shard ->
  List GateCost ->
  List RunRecord ->
  Result String (Option Int)
budgetPoleFactor setup gates shs base runs =
  let wait = balWaitMs setup shs
  let cs = balCands setup wait base gates
  do
    (_, rows) <- balTarget True cs (balRows setup.price wait runs shs)
    let factor = balFactorMilli cs rows
    if factor <= balTargetMilli then Ok None else Ok (Some factor)

budgetPoleFloorLines : String -> Option Int -> List String
budgetPoleFloorLines _ None = []
budgetPoleFloorLines commitMessage (Some factor) =
  let tok = "pole-floor"
  let ack = if budgetAcked commitMessage tok then " [ACKNOWLEDGED]" else ""
  stringConcat [
      "projected pole/floor \{balMilli factor} exceeds the budget \{balMilli balTargetMilli} (S-4)",
      ack,
      " — remedy: run `medaka gate balance` to see which row or gate needs to",
      " shrink, split the pole gate, or demote a heavy gate to",
      " `tiers = [\"nightly\"]`. To accept the current pole/floor on purpose, paste:\n    Gate-Budget-Override: ",
      tok,
      "\n",
    ]
    :: []

-- ── Clause (d) ───────────────────────────────────────────────────────────────

budgetLiveKeys : List Gate -> List String
budgetLiveKeys [] = []
budgetLiveKeys (g :: gs) = baselineKey g.run :: budgetLiveKeys gs

budgetOrphanNames : List GateCost -> List Gate -> List String
budgetOrphanNames base gates = orphanBaselineNames (budgetLiveKeys gates) base

budgetOrphanTokens : List String -> List String
budgetOrphanTokens [] = []
budgetOrphanTokens (n :: ns) = "orphan:\{n}" :: budgetOrphanTokens ns

budgetOrphanLines : String -> List String -> List String
budgetOrphanLines _ [] = []
budgetOrphanLines commitMessage (n :: ns) =
  let tok = "orphan:\{n}"
  let ack = if budgetAcked commitMessage tok then " [ACKNOWLEDGED]" else ""
  stringConcat [
      n, ack,
      " — a cost baseline row for a gate the registry no longer declares",
      " — remedy: `sh test/gate_cost_ingest.sh --baseline test/gate_cost_baseline.json",
      " --registry test/gates.toml` (#2770) drops every orphaned row and prints",
      " what it dropped; re-run `medaka gate balance` and `make gen-ci` after.",
      " To accept the stale row on",
      " purpose, paste:\n    Gate-Budget-Override: ", tok, "\n"
    ]
    :: budgetOrphanLines commitMessage ns

-- ── Assembling the report ────────────────────────────────────────────────────

budgetIndent : List String -> List String
budgetIndent [] = []
budgetIndent (x :: xs) = "  \{x}" :: budgetIndent xs

budgetSection : String -> List String -> String
budgetSection _ [] = ""
budgetSection title lines =
  "\{title}: \{intToString (listLen lines)}\n\{joinNl (budgetIndent lines)}\n\n"

budgetReport : List GateCost ->
  String ->
  List (String, String) ->
  List Gate ->
  Option Int ->
  List String ->
  Result String String
budgetReport base commitMessage uncosted overClass poleFactorOpt orphans =
  let aLines = budgetUncostedLines commitMessage uncosted
  let bLines = budgetOverClassLines base commitMessage overClass
  let cLines = budgetPoleFloorLines commitMessage poleFactorOpt
  let dLines = budgetOrphanLines commitMessage orphans
  let aUnacked =
    budgetCountUnacked commitMessage (budgetUncostedTokens uncosted)
  let bUnacked =
    budgetCountUnacked commitMessage (budgetOverClassTokens overClass)
  let cCount = match poleFactorOpt
    None => 0
    Some _ => 1
  let cUnacked =
    if cCount == 0 then
      0
    else if budgetAcked commitMessage "pole-floor" then
      0
    else
      1
  let dUnacked = budgetCountUnacked commitMessage (budgetOrphanTokens orphans)
  let total = listLen uncosted + listLen overClass + cCount + listLen orphans
  let unacked = aUnacked + bUnacked + cUnacked + dUnacked
  let body = stringConcat [
    budgetSection "no cost baseline entry (clause a)" aLines,
    budgetSection "over declared class, tolerance-adjusted (clause b)" bLines,
    budgetSection "projected pole/floor over budget (clause c)" cLines,
    budgetSection "baseline row names no registry gate (clause d)" dLines,
  ]
  if total == 0 then
    Ok "medaka gate budget: OK — 0 violations.\n"
  else if unacked == 0 then
    Ok
      "\{body}medaka gate budget: \{intToString total} violation(s), all acknowledged by commit-message trailer — OK.\n"
  else
    Err
      "\{body}medaka gate budget: FAIL — \{intToString unacked} of \{intToString total} violation(s) not acknowledged. Paste the `Gate-Budget-Override:` trailer(s) shown above onto your commit message to accept them on purpose.\n"

-- `gateOrcs`/`entries`/`multicall` as for `balNewText`, so clause (c) prices
-- the same setup `gate balance --check` does.
export
budgetOutput : String ->
  String ->
  String ->
  List (String, List String) ->
  List String ->
  List String ->
  String ->
  Result String String
budgetOutput regPath regSrc baseSrc gateOrcs entries multicall commitMessage =
  match parseRegistry regSrc
    Err m => Err "medaka gate budget: \{m}"
    Ok gates => match parseShards regSrc
      Err m => Err "medaka gate budget: \{m}"
      Ok shs => match parseCostBaseline baseSrc
        Err m => Err "medaka gate budget: \{m}"
        Ok base => match parseCostRuns baseSrc
          Err m => Err "medaka gate budget: \{m}"
          Ok runs => match balUnknownRows shs gates
            u :: us =>
              Err
                "medaka gate budget: \{regPath}: gate(s) name a shard with no [[shard]] row: \{joinSpace (u :: us)}\n"
            [] =>
              let uncosted = budgetUncosted base gates
              let overClass = budgetOverClassGates base gates
              let orphans = budgetOrphanNames base gates
              let factor = do
                setup <- balSetupOf baseSrc gateOrcs entries multicall
                budgetPoleFactor setup gates shs base runs
              match factor
                Err m => Err "medaka gate budget: \{m}\n"
                Ok poleFactorOpt =>
                  budgetReport
                    base
                    commitMessage
                    uncosted
                    overClass
                    poleFactorOpt
                    orphans
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("string") ((mem "padLeft" false) (mem "padRight" false))))
(DUse false (UseGroup ("tools" "gate_registry") ((mem "Gate" false) (mem "Shard" false) (mem "parseRegistry" false) (mem "parseShards" false) (mem "joinSpace" false))))
(DUse false (UseGroup ("tools" "gate_cost") ((mem "GateCost" false) (mem "OracleCost" false) (mem "RunRecord" false) (mem "baselineKey" false) (mem "costOf" false) (mem "costRowOf" false) (mem "gateSetDigest" false) (mem "latestRunForShard" false) (mem "orphanBaselineNames" false) (mem "packStat" false) (mem "parseCostBaseline" false) (mem "parseCostRuns" false) (mem "parseOracleCosts" false))))
(DUse false (UseGroup ("support" "util") ((mem "contains" false) (mem "filterList" false) (mem "isEmptyL" false) (mem "isNonEmptyL" false) (mem "joinNl" false) (mem "listLen" false) (mem "lookupAssoc" false) (mem "maxI" false) (mem "minI" false) (mem "reverseL" false) (mem "splitNl" false) (mem "splitOnChar" false) (mem "startsWith" false))))
(DUse false (UseAlias ("set") "S"))
(DUse false (UseGroup ("string") ((mem "trimAscii" false))))
(DTypeSig true "timeoutFor" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "Int"))))
(DFunDef false "timeoutFor" ((PVar "override") (PVar "cost")) (EIf (EBinOp ">" (EVar "override") (ELit (LInt 0))) (EVar "override") (EIf (EBinOp "==" (EVar "cost") (ELit (LString "cheap"))) (ELit (LInt 300)) (EIf (EBinOp "==" (EVar "cost") (ELit (LString "medium"))) (ELit (LInt 900)) (EIf (EBinOp "==" (EVar "cost") (ELit (LString "heavy"))) (ELit (LInt 3600)) (EIf (EVar "otherwise") (ELit (LInt 900)) (EApp (EVar "$fallthrough") (ELit LUnit))))))))
(DData Private "Cand" () ((variant "Cand" (ConNamed (field "cname" (TyCon "String")) (field "crun" (TyCon "String")) (field "curRow" (TyCon "String")) (field "cms" (TyCon "Int")) (field "needsWasm" (TyCon "Bool")) (field "needsOracleJob" (TyCon "Bool")) (field "corcs" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int")))) (field "cwasmOrc" (TyCon "Bool")) (field "csetupMs" (TyCon "Int")) (field "cwaitMs" (TyCon "Int"))))) ())
(DData Private "Price" () ((variant "Price" (ConNamed (field "fixedMs" (TyCon "Int")) (field "wasmMs" (TyCon "Int")) (field "buildJobs" (TyCon "Int"))))) ())
(DData Private "Setup" () ((variant "Setup" (ConNamed (field "modelled" (TyCon "Bool")) (field "price" (TyCon "Price")) (field "sampled" (TyCon "Int")) (field "defaultMs" (TyCon "Int")) (field "defaulted" (TyApp (TyCon "List") (TyCon "String"))) (field "wasmDefaulted" (TyCon "Bool")) (field "jobsDefaulted" (TyCon "Bool")) (field "prices" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int")))) (field "gateOrcs" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))) (field "entries" (TyApp (TyCon "List") (TyCon "String"))) (field "multicall" (TyApp (TyCon "List") (TyCon "String"))) (field "multicallMs" (TyCon "Int")) (field "multicallDefaulted" (TyCon "Bool"))))) ())
(DData Private "Row" () ((variant "Row" (ConNamed (field "rname" (TyCon "String")) (field "rwasm" (TyCon "Bool")) (field "roracle" (TyCon "Bool")) (field "rwaitMs" (TyCon "Int")) (field "rclosed" (TyCon "Bool")) (field "rload" (TyCon "Int")) (field "rcount" (TyCon "Int")) (field "rjobs" (TyCon "Int")) (field "rbuckets" (TyApp (TyCon "List") (TyCon "Int"))) (field "rgateMs" (TyCon "Int")) (field "rorcs" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int")))) (field "rorcMs" (TyCon "Int")) (field "rwasmOn" (TyCon "Bool")) (field "rprice" (TyCon "Price"))))) ())
(DData Private "Place" () ((variant "Place" (ConNamed (field "pname" (TyCon "String")) (field "pfrom" (TyCon "String")) (field "pto" (TyCon "String"))))) ())
(DTypeSig true "balOtherJob" (TyCon "String"))
(DFunDef false "balOtherJob" () (ELit (LString "other-job")))
(DTypeSig false "balTargetMilli" (TyCon "Int"))
(DFunDef false "balTargetMilli" () (ELit (LInt 1125)))
(DTypeSig false "balMarginPct" (TyCon "Int"))
(DFunDef false "balMarginPct" () (ELit (LInt 5)))
(DTypeSig false "balStabPct" (TyCon "Int"))
(DFunDef false "balStabPct" () (ELit (LInt 5)))
(DTypeSig false "balNeedsWasm" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool")))
(DFunDef false "balNeedsWasm" ((PList)) (EVar "False"))
(DFunDef false "balNeedsWasm" ((PCons (PVar "t") (PVar "ts"))) (EIf (EBinOp "==" (EVar "t") (ELit (LString "wasm-tools"))) (EVar "True") (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "node"))) (EVar "t")) (EVar "True") (EIf (EVar "otherwise") (EApp (EVar "balNeedsWasm") (EVar "ts")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "balNeedsOracleJob" (TyFun (TyCon "Setup") (TyFun (TyCon "Gate") (TyCon "Bool"))))
(DFunDef false "balNeedsOracleJob" ((PVar "s") (PVar "g")) (EBinOp "||" (EApp (EApp (EVar "balAnyIn") (EFieldAccess (EVar "s") "multicall")) (EFieldAccess (EVar "g") "oracles")) (EApp (EApp (EVar "balAnyIn") (EFieldAccess (EVar "s") "multicall")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "lookupAssoc") (EFieldAccess (EVar "g") "name")) (EFieldAccess (EVar "s") "gateOrcs"))))))
(DTypeSig false "balAnyIn" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool"))))
(DFunDef false "balAnyIn" (PWild (PList)) (EVar "False"))
(DFunDef false "balAnyIn" ((PVar "have") (PCons (PVar "n") (PVar "ns"))) (EBinOp "||" (EApp (EApp (EVar "contains") (EVar "n")) (EVar "have")) (EApp (EApp (EVar "balAnyIn") (EVar "have")) (EVar "ns"))))
(DTypeSig false "balWaitMs" (TyFun (TyCon "Setup") (TyFun (TyApp (TyCon "List") (TyCon "Shard")) (TyCon "Int"))))
(DFunDef false "balWaitMs" ((PVar "s") (PVar "shs")) (EIf (EApp (EVar "not") (EFieldAccess (EVar "s") "modelled")) (ELit (LInt 0)) (EIf (EBinOp "||" (EApp (EVar "balAllWait") (EVar "shs")) (EApp (EVar "balNoneWait") (EVar "shs"))) (ELit (LInt 0)) (EIf (EVar "otherwise") (EBinOp "+" (EFieldAccess (EFieldAccess (EVar "s") "price") "fixedMs") (EFieldAccess (EVar "s") "multicallMs")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "balAllWait" (TyFun (TyApp (TyCon "List") (TyCon "Shard")) (TyCon "Bool")))
(DFunDef false "balAllWait" ((PList)) (EVar "True"))
(DFunDef false "balAllWait" ((PCons (PVar "sh") (PVar "shs"))) (EBinOp "&&" (EFieldAccess (EVar "sh") "oracleJob") (EApp (EVar "balAllWait") (EVar "shs"))))
(DTypeSig false "balNoneWait" (TyFun (TyApp (TyCon "List") (TyCon "Shard")) (TyCon "Bool")))
(DFunDef false "balNoneWait" ((PList)) (EVar "True"))
(DFunDef false "balNoneWait" ((PCons (PVar "sh") (PVar "shs"))) (EBinOp "&&" (EApp (EVar "not") (EFieldAccess (EVar "sh") "oracleJob")) (EApp (EVar "balNoneWait") (EVar "shs"))))
(DTypeSig false "balFixedSetupMs" (TyCon "Int"))
(DFunDef false "balFixedSetupMs" () (ELit (LInt 20000)))
(DTypeSig false "balWasmOracle" (TyCon "String"))
(DFunDef false "balWasmOracle" () (ELit (LString "wasm_emit_modules_main")))
(DTypeSig false "balMulticallOracle" (TyCon "String"))
(DFunDef false "balMulticallOracle" () (ELit (LString "oracle_multicall")))
(DTypeSig false "balSetup" (TyFun (TyApp (TyCon "List") (TyCon "OracleCost")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Setup")))))))
(DFunDef false "balSetup" ((PList) (PVar "gateOrcs") (PVar "entries") (PVar "multicall")) (EApp (EVar "Ok") (ERecordCreate "Setup" ((fa "modelled" (EVar "False")) (fa "price" (ERecordCreate "Price" ((fa "fixedMs" (ELit (LInt 0))) (fa "wasmMs" (ELit (LInt 0))) (fa "buildJobs" (ELit (LInt 1)))))) (fa "sampled" (ELit (LInt 0))) (fa "defaultMs" (ELit (LInt 0))) (fa "defaulted" (EListLit)) (fa "wasmDefaulted" (EVar "False")) (fa "jobsDefaulted" (EVar "False")) (fa "prices" (EListLit)) (fa "gateOrcs" (EVar "gateOrcs")) (fa "entries" (EVar "entries")) (fa "multicall" (EVar "multicall")) (fa "multicallMs" (ELit (LInt 0))) (fa "multicallDefaulted" (EVar "False"))))))
(DFunDef false "balSetup" ((PVar "ocs") (PVar "gateOrcs") (PVar "entries") (PVar "multicall")) (EBlock (DoLet false false (PVar "ps") (EApp (EApp (EVar "balEntryPrices") (EVar "ocs")) (EVar "entries"))) (DoExpr (EMatch (EVar "ps") (arm (PList) () (EApp (EVar "Err") (ELit (LString "medaka gate balance: the baseline carries oracles[], but none of its rows is an oracle test/build_oracles.sh --list builds, so there is no measured price to default an unsampled oracle to")))) (arm PWild () (EBlock (DoLet false false (PVar "dflt") (EApp (EVar "packStat") (EApp (EApp (EVar "map") (ELam ((PTuple PWild (PVar "ms"))) (EVar "ms"))) (EVar "ps")))) (DoLet false false (PVar "js") (EApp (EApp (EVar "balEntryJobs") (EVar "ocs")) (EVar "entries"))) (DoLet false false (PVar "wasm") (EIf (EApp (EApp (EVar "contains") (EVar "balWasmOracle")) (EVar "multicall")) (EApp (EVar "Some") (ELit (LInt 0))) (EApp (EApp (EVar "balOracleMs") (EVar "balWasmOracle")) (EVar "ocs")))) (DoLet false false (PVar "mcMs") (EApp (EApp (EVar "balOracleMs") (EVar "balMulticallOracle")) (EVar "ocs"))) (DoExpr (EApp (EVar "Ok") (ERecordCreate "Setup" ((fa "modelled" (EVar "True")) (fa "price" (ERecordCreate "Price" ((fa "fixedMs" (EVar "balFixedSetupMs")) (fa "wasmMs" (EApp (EApp (EVar "optionOr") (EVar "dflt")) (EVar "wasm"))) (fa "buildJobs" (EMatch (EVar "js") (arm (PList) () (ELit (LInt 1))) (arm (PCons (PVar "j") (PVar "rest")) () (EApp (EVar "balMinL") (EBinOp "::" (EVar "j") (EVar "rest"))))))))) (fa "sampled" (EApp (EVar "listLen") (EVar "ps"))) (fa "defaultMs" (EVar "dflt")) (fa "defaulted" (EApp (EApp (EApp (EApp (EVar "balUnsampled") (EVar "ps")) (EApp (EApp (EVar "filterList") (ELam ((PVar "n")) (EApp (EVar "not") (EApp (EApp (EVar "contains") (EVar "n")) (EVar "multicall"))))) (EVar "entries"))) (EVar "gateOrcs")) (EApp (EVar "S.fromList") (EListLit)))) (fa "wasmDefaulted" (EApp (EVar "isNone") (EVar "wasm"))) (fa "jobsDefaulted" (EMatch (EVar "js") (arm (PList) () (EVar "True")) (arm PWild () (EVar "False")))) (fa "prices" (EVar "ps")) (fa "gateOrcs" (EVar "gateOrcs")) (fa "entries" (EVar "entries")) (fa "multicall" (EVar "multicall")) (fa "multicallMs" (EMatch (EVar "mcMs") (arm (PCon "Some" (PVar "ms")) () (EVar "ms")) (arm (PCon "None") () (EBinOp "*" (ELit (LInt 2)) (EApp (EVar "balMaxL") (EApp (EApp (EVar "map") (ELam ((PTuple PWild (PVar "ms"))) (EVar "ms"))) (EVar "ps"))))))) (fa "multicallDefaulted" (EApp (EVar "isNone") (EVar "mcMs")))))))))))))
(DTypeSig false "balEntryPrices" (TyFun (TyApp (TyCon "List") (TyCon "OracleCost")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))))))
(DFunDef false "balEntryPrices" ((PList) PWild) (EListLit))
(DFunDef false "balEntryPrices" ((PCons (PVar "o") (PVar "os")) (PVar "es")) (EIf (EApp (EApp (EVar "contains") (EFieldAccess (EFieldAccess (EVar "o") "row") "name")) (EVar "es")) (EBinOp "::" (ETuple (EFieldAccess (EFieldAccess (EVar "o") "row") "name") (EFieldAccess (EFieldAccess (EVar "o") "row") "medianMs")) (EApp (EApp (EVar "balEntryPrices") (EVar "os")) (EVar "es"))) (EIf (EVar "otherwise") (EApp (EApp (EVar "balEntryPrices") (EVar "os")) (EVar "es")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "balEntryJobs" (TyFun (TyApp (TyCon "List") (TyCon "OracleCost")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "balEntryJobs" ((PList) PWild) (EListLit))
(DFunDef false "balEntryJobs" ((PCons (PVar "o") (PVar "os")) (PVar "es")) (EIf (EApp (EApp (EVar "contains") (EFieldAccess (EFieldAccess (EVar "o") "row") "name")) (EVar "es")) (EBinOp "++" (EApp (EVar "balPositive") (EFieldAccess (EVar "o") "jobs")) (EApp (EApp (EVar "balEntryJobs") (EVar "os")) (EVar "es"))) (EIf (EVar "otherwise") (EApp (EApp (EVar "balEntryJobs") (EVar "os")) (EVar "es")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "balPositive" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "balPositive" ((PList)) (EListLit))
(DFunDef false "balPositive" ((PCons (PVar "j") (PVar "js"))) (EIf (EBinOp ">=" (EVar "j") (ELit (LInt 1))) (EBinOp "::" (EVar "j") (EApp (EVar "balPositive") (EVar "js"))) (EIf (EVar "otherwise") (EApp (EVar "balPositive") (EVar "js")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "balOracleMs" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "OracleCost")) (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "balOracleMs" (PWild (PList)) (EVar "None"))
(DFunDef false "balOracleMs" ((PVar "n") (PCons (PVar "o") (PVar "os"))) (EIf (EBinOp "==" (EFieldAccess (EFieldAccess (EVar "o") "row") "name") (EVar "n")) (EApp (EVar "Some") (EFieldAccess (EFieldAccess (EVar "o") "row") "medianMs")) (EIf (EVar "otherwise") (EApp (EApp (EVar "balOracleMs") (EVar "n")) (EVar "os")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "balUnsampled" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyFun (TyApp (TyCon "S.Set") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "balUnsampled" ((PVar "ps") (PVar "es") (PVar "xs0") (PVar "acc0")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "acc")) (EApp (EVar "toList") (EVar "acc"))) (clause ((PCons (PTuple PWild (PVar "names")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "go") (EVar "rest")) (EApp (EApp (EApp (EApp (EVar "balAddMissing") (EVar "ps")) (EVar "es")) (EVar "names")) (EVar "acc")))))) (EApp (EApp (EVar "go") (EVar "xs0")) (EVar "acc0"))))
(DTypeSig false "balAddMissing" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "S.Set") (TyCon "String")) (TyApp (TyCon "S.Set") (TyCon "String")))))))
(DFunDef false "balAddMissing" ((PVar "ps") (PVar "es") (PVar "xs0") (PVar "acc0")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "acc")) (EVar "acc")) (clause ((PCons (PVar "n") (PVar "ns")) (PVar "acc")) (EIf (EApp (EVar "not") (EApp (EApp (EVar "contains") (EVar "n")) (EVar "es"))) (EApp (EApp (EVar "go") (EVar "ns")) (EVar "acc")) (EIf (EApp (EApp (EVar "S.has") (EVar "n")) (EVar "acc")) (EApp (EApp (EVar "go") (EVar "ns")) (EVar "acc")) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EVar "ps")) (arm (PCon "Some" PWild) () (EApp (EApp (EVar "go") (EVar "ns")) (EVar "acc"))) (arm (PCon "None") () (EApp (EApp (EVar "go") (EVar "ns")) (EApp (EApp (EVar "S.insert") (EVar "n")) (EVar "acc"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EApp (EVar "go") (EVar "xs0")) (EVar "acc0"))))
(DTypeSig false "balGateOrcs" (TyFun (TyCon "Setup") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))))))
(DFunDef false "balGateOrcs" ((PVar "s") (PVar "n")) (EIf (EApp (EVar "not") (EFieldAccess (EVar "s") "modelled")) (EListLit) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EFieldAccess (EVar "s") "gateOrcs")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "names")) () (EApp (EApp (EVar "balPriceAll") (EVar "s")) (EVar "names")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "balPriceAll" (TyFun (TyCon "Setup") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))))))
(DFunDef false "balPriceAll" (PWild (PList)) (EListLit))
(DFunDef false "balPriceAll" ((PVar "s") (PCons (PVar "n") (PVar "ns"))) (EIf (EApp (EVar "not") (EApp (EApp (EVar "contains") (EVar "n")) (EFieldAccess (EVar "s") "entries"))) (EApp (EApp (EVar "balPriceAll") (EVar "s")) (EVar "ns")) (EIf (EApp (EApp (EVar "contains") (EVar "n")) (EFieldAccess (EVar "s") "multicall")) (EApp (EApp (EVar "balPriceAll") (EVar "s")) (EVar "ns")) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EFieldAccess (EVar "s") "prices")) (arm (PCon "Some" (PVar "ms")) () (EBinOp "::" (ETuple (EVar "n") (EVar "ms")) (EApp (EApp (EVar "balPriceAll") (EVar "s")) (EVar "ns")))) (arm (PCon "None") () (EBinOp "::" (ETuple (EVar "n") (EFieldAccess (EVar "s") "defaultMs")) (EApp (EApp (EVar "balPriceAll") (EVar "s")) (EVar "ns"))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "balGateReadsWasm" (TyFun (TyCon "Setup") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "balGateReadsWasm" ((PVar "s") (PVar "n")) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EFieldAccess (EVar "s") "gateOrcs")) (arm (PCon "None") () (EVar "False")) (arm (PCon "Some" (PVar "names")) () (EApp (EApp (EVar "contains") (EVar "balWasmOracle")) (EVar "names")))))
(DTypeSig false "balOrcMakespan" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyCon "Int"))))
(DFunDef false "balOrcMakespan" ((PVar "jobs") (PVar "orcs")) (EApp (EVar "balMaxL") (EApp (EApp (EVar "balFillDesc") (EApp (EVar "reverseL") (EApp (EVar "balSortInts") (EApp (EApp (EVar "map") (ELam ((PTuple PWild (PVar "ms"))) (EVar "ms"))) (EVar "orcs"))))) (EApp (EVar "balZeros") (EApp (EApp (EVar "maxI") (ELit (LInt 1))) (EVar "jobs"))))))
(DTypeSig false "balFillDesc" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "balFillDesc" ((PList) (PVar "bs")) (EVar "bs"))
(DFunDef false "balFillDesc" ((PCons (PVar "m") (PVar "ms")) (PVar "bs")) (EApp (EApp (EVar "balFillDesc") (EVar "ms")) (EApp (EApp (EVar "balBucketAdd") (EVar "m")) (EVar "bs"))))
(DTypeSig false "balUnknownRows" (TyFun (TyApp (TyCon "List") (TyCon "Shard")) (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "balUnknownRows" (PWild (PList)) (EListLit))
(DFunDef false "balUnknownRows" ((PVar "shs") (PCons (PVar "g") (PVar "gs"))) (EIf (EBinOp "==" (EFieldAccess (EVar "g") "shard") (EVar "balOtherJob")) (EApp (EApp (EVar "balUnknownRows") (EVar "shs")) (EVar "gs")) (EIf (EApp (EApp (EVar "balHasRow") (EFieldAccess (EVar "g") "shard")) (EVar "shs")) (EApp (EApp (EVar "balUnknownRows") (EVar "shs")) (EVar "gs")) (EIf (EVar "otherwise") (EBinOp "::" (EFieldAccess (EVar "g") "name") (EApp (EApp (EVar "balUnknownRows") (EVar "shs")) (EVar "gs"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "balHasRow" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Shard")) (TyCon "Bool"))))
(DFunDef false "balHasRow" (PWild (PList)) (EVar "False"))
(DFunDef false "balHasRow" ((PVar "n") (PCons (PVar "s") (PVar "ss"))) (EIf (EBinOp "==" (EFieldAccess (EVar "s") "name") (EVar "n")) (EVar "True") (EIf (EVar "otherwise") (EApp (EApp (EVar "balHasRow") (EVar "n")) (EVar "ss")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "balUncosted" (TyFun (TyApp (TyCon "List") (TyCon "GateCost")) (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "balUncosted" (PWild (PList)) (EListLit))
(DFunDef false "balUncosted" ((PVar "base") (PCons (PVar "g") (PVar "gs"))) (EIf (EBinOp "==" (EFieldAccess (EVar "g") "shard") (EVar "balOtherJob")) (EApp (EApp (EVar "balUncosted") (EVar "base")) (EVar "gs")) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "costOf") (EFieldAccess (EVar "g") "run")) (EVar "base")) (arm (PCon "Some" PWild) () (EApp (EApp (EVar "balUncosted") (EVar "base")) (EVar "gs"))) (arm (PCon "None") () (EBinOp "::" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "name"))) (ELit (LString " (baseline key '"))) (EApp (EVar "$core.display") (EApp (EVar "baselineKey") (EFieldAccess (EVar "g") "run")))) (ELit (LString "')"))) (EApp (EApp (EVar "balUncosted") (EVar "base")) (EVar "gs"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "balCands" (TyFun (TyCon "Setup") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "GateCost")) (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyApp (TyCon "List") (TyCon "Cand")))))))
(DFunDef false "balCands" (PWild PWild PWild (PList)) (EListLit))
(DFunDef false "balCands" ((PVar "s") (PVar "wait") (PVar "base") (PCons (PVar "g") (PVar "gs"))) (EIf (EBinOp "==" (EFieldAccess (EVar "g") "shard") (EVar "balOtherJob")) (EApp (EApp (EApp (EApp (EVar "balCands") (EVar "s")) (EVar "wait")) (EVar "base")) (EVar "gs")) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "costOf") (EFieldAccess (EVar "g") "run")) (EVar "base")) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "balCands") (EVar "s")) (EVar "wait")) (EVar "base")) (EVar "gs"))) (arm (PCon "Some" (PVar "ms")) () (EBlock (DoLet false false (PVar "w") (EApp (EVar "balNeedsWasm") (EFieldAccess (EVar "g") "toolchain"))) (DoLet false false (PVar "o") (EApp (EApp (EVar "balNeedsOracleJob") (EVar "s")) (EVar "g"))) (DoLet false false (PVar "orcs") (EApp (EApp (EVar "balGateOrcs") (EVar "s")) (EFieldAccess (EVar "g") "name"))) (DoLet false false (PVar "p") (EFieldAccess (EVar "s") "price")) (DoExpr (EBinOp "::" (ERecordCreate "Cand" ((fa "cname" (EFieldAccess (EVar "g") "name")) (fa "crun" (EFieldAccess (EVar "g") "run")) (fa "curRow" (EFieldAccess (EVar "g") "shard")) (fa "cms" (EVar "ms")) (fa "needsWasm" (EVar "w")) (fa "needsOracleJob" (EVar "o")) (fa "corcs" (EVar "orcs")) (fa "cwasmOrc" (EBinOp "||" (EVar "w") (EApp (EApp (EVar "balGateReadsWasm") (EVar "s")) (EFieldAccess (EVar "g") "name")))) (fa "csetupMs" (EBinOp "+" (EBinOp "+" (EFieldAccess (EVar "p") "fixedMs") (EIf (EVar "w") (EFieldAccess (EVar "p") "wasmMs") (ELit (LInt 0)))) (EApp (EApp (EVar "balOrcMakespan") (EFieldAccess (EVar "p") "buildJobs")) (EVar "orcs")))) (fa "cwaitMs" (EIf (EVar "o") (EVar "wait") (ELit (LInt 0)))))) (EApp (EApp (EApp (EApp (EVar "balCands") (EVar "s")) (EVar "wait")) (EVar "base")) (EVar "gs"))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "balRows" (TyFun (TyCon "Price") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "RunRecord")) (TyFun (TyApp (TyCon "List") (TyCon "Shard")) (TyApp (TyCon "List") (TyCon "Row")))))))
(DFunDef false "balRows" (PWild PWild PWild (PList)) (EListLit))
(DFunDef false "balRows" ((PVar "p") (PVar "wait") (PVar "runs") (PCons (PVar "s") (PVar "ss"))) (EBlock (DoLet false false (PVar "j") (EApp (EApp (EVar "balJobsFor") (EFieldAccess (EVar "s") "name")) (EVar "runs"))) (DoExpr (EBinOp "::" (ERecordCreate "Row" ((fa "rname" (EFieldAccess (EVar "s") "name")) (fa "rwasm" (EFieldAccess (EVar "s") "wasmArm")) (fa "roracle" (EFieldAccess (EVar "s") "oracleJob")) (fa "rwaitMs" (EIf (EFieldAccess (EVar "s") "oracleJob") (EVar "wait") (ELit (LInt 0)))) (fa "rclosed" (EFieldAccess (EVar "s") "fullCores")) (fa "rload" (EFieldAccess (EVar "p") "fixedMs")) (fa "rcount" (ELit (LInt 0))) (fa "rjobs" (EVar "j")) (fa "rbuckets" (EApp (EVar "balZeros") (EVar "j"))) (fa "rgateMs" (ELit (LInt 0))) (fa "rorcs" (EListLit)) (fa "rorcMs" (ELit (LInt 0))) (fa "rwasmOn" (EVar "False")) (fa "rprice" (EVar "p")))) (EApp (EApp (EApp (EApp (EVar "balRows") (EVar "p")) (EVar "wait")) (EVar "runs")) (EVar "ss"))))))
(DTypeSig false "balJobsFor" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "RunRecord")) (TyCon "Int"))))
(DFunDef false "balJobsFor" ((PVar "n") (PVar "runs")) (EMatch (EApp (EApp (EVar "latestRunForShard") (EVar "n")) (EVar "runs")) (arm (PCon "Some" (PVar "r")) () (EMatch (EFieldAccess (EVar "r") "parallel") (arm (PCon "Some" (PCon "False")) () (ELit (LInt 1))) (arm PWild () (EMatch (EFieldAccess (EVar "r") "jobs") (arm (PCon "Some" (PVar "j")) ((GBool (EBinOp ">=" (EVar "j") (ELit (LInt 1))))) (EVar "j")) (arm PWild () (EApp (EApp (EVar "balAnyJobs") (EVar "runs")) (ELit (LInt 1)))))))) (arm (PCon "None") () (EApp (EApp (EVar "balAnyJobs") (EVar "runs")) (ELit (LInt 1))))))
(DTypeSig false "balAnyJobs" (TyFun (TyApp (TyCon "List") (TyCon "RunRecord")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "balAnyJobs" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "balAnyJobs" ((PCons (PVar "r") (PVar "rs")) (PVar "acc")) (EMatch (EFieldAccess (EVar "r") "jobs") (arm (PCon "Some" (PVar "j")) ((GBool (EBinOp ">=" (EVar "j") (ELit (LInt 1))))) (EApp (EApp (EVar "balAnyJobs") (EVar "rs")) (EVar "j"))) (arm PWild () (EApp (EApp (EVar "balAnyJobs") (EVar "rs")) (EVar "acc")))))
(DTypeSig false "balJobsIsFallback" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "RunRecord")) (TyCon "Bool"))))
(DFunDef false "balJobsIsFallback" ((PVar "n") (PVar "runs")) (EMatch (EApp (EApp (EVar "latestRunForShard") (EVar "n")) (EVar "runs")) (arm (PCon "Some" (PVar "r")) () (EMatch (EFieldAccess (EVar "r") "jobs") (arm (PCon "Some" (PVar "j")) ((GBool (EBinOp ">=" (EVar "j") (ELit (LInt 1))))) (EVar "False")) (arm PWild () (EVar "True")))) (arm (PCon "None") () (EVar "True"))))
(DTypeSig false "balZeros" (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "balZeros" ((PVar "n")) (EIf (EBinOp "<=" (EVar "n") (ELit (LInt 0))) (EListLit) (EIf (EVar "otherwise") (EBinOp "::" (ELit (LInt 0)) (EApp (EVar "balZeros") (EBinOp "-" (EVar "n") (ELit (LInt 1))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "candBefore" (TyFun (TyCon "Cand") (TyFun (TyCon "Cand") (TyCon "Bool"))))
(DFunDef false "candBefore" ((PVar "a") (PVar "b")) (EIf (EBinOp "/=" (EFieldAccess (EVar "a") "cms") (EFieldAccess (EVar "b") "cms")) (EBinOp ">" (EFieldAccess (EVar "a") "cms") (EFieldAccess (EVar "b") "cms")) (EIf (EVar "otherwise") (EBinOp "<" (EFieldAccess (EVar "a") "cname") (EFieldAccess (EVar "b") "cname")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "balSortCands" (TyFun (TyApp (TyCon "List") (TyCon "Cand")) (TyApp (TyCon "List") (TyCon "Cand"))))
(DFunDef false "balSortCands" ((PList)) (EListLit))
(DFunDef false "balSortCands" ((PCons (PVar "x") (PList))) (EBinOp "::" (EVar "x") (EListLit)))
(DFunDef false "balSortCands" ((PVar "xs")) (EBlock (DoLet false false (PTuple (PVar "l") (PVar "r")) (EApp (EApp (EApp (EVar "balHalve") (EVar "xs")) (EListLit)) (EListLit))) (DoExpr (EApp (EApp (EVar "balMergeCands") (EApp (EVar "balSortCands") (EVar "l"))) (EApp (EVar "balSortCands") (EVar "r"))))))
(DTypeSig false "balHalve" (TyFun (TyApp (TyCon "List") (TyCon "Cand")) (TyFun (TyApp (TyCon "List") (TyCon "Cand")) (TyFun (TyApp (TyCon "List") (TyCon "Cand")) (TyTuple (TyApp (TyCon "List") (TyCon "Cand")) (TyApp (TyCon "List") (TyCon "Cand")))))))
(DFunDef false "balHalve" ((PList) (PVar "a") (PVar "b")) (ETuple (EVar "a") (EVar "b")))
(DFunDef false "balHalve" ((PCons (PVar "x") (PVar "xs")) (PVar "a") (PVar "b")) (EApp (EApp (EApp (EVar "balHalve") (EVar "xs")) (EVar "b")) (EBinOp "::" (EVar "x") (EVar "a"))))
(DTypeSig false "balMergeCands" (TyFun (TyApp (TyCon "List") (TyCon "Cand")) (TyFun (TyApp (TyCon "List") (TyCon "Cand")) (TyApp (TyCon "List") (TyCon "Cand")))))
(DFunDef false "balMergeCands" ((PList) (PVar "ys")) (EVar "ys"))
(DFunDef false "balMergeCands" ((PVar "xs") (PList)) (EVar "xs"))
(DFunDef false "balMergeCands" ((PCons (PVar "x") (PVar "xs")) (PCons (PVar "y") (PVar "ys"))) (EIf (EApp (EApp (EVar "candBefore") (EVar "x")) (EVar "y")) (EBinOp "::" (EVar "x") (EApp (EApp (EVar "balMergeCands") (EVar "xs")) (EBinOp "::" (EVar "y") (EVar "ys")))) (EIf (EVar "otherwise") (EBinOp "::" (EVar "y") (EApp (EApp (EVar "balMergeCands") (EBinOp "::" (EVar "x") (EVar "xs"))) (EVar "ys"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "balPick" (TyFun (TyCon "Cand") (TyFun (TyApp (TyCon "List") (TyCon "Row")) (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "balPick" ((PVar "c") (PVar "rs")) (EApp (EApp (EApp (EVar "balPickGo") (EVar "c")) (EVar "rs")) (EVar "None")))
(DTypeSig false "balPickGo" (TyFun (TyCon "Cand") (TyFun (TyApp (TyCon "List") (TyCon "Row")) (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyTuple (TyCon "Int") (TyCon "Int")))) (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "balPickGo" (PWild (PList) (PCon "None")) (EVar "None"))
(DFunDef false "balPickGo" (PWild (PList) (PCon "Some" (PTuple (PVar "n") PWild))) (EApp (EVar "Some") (EVar "n")))
(DFunDef false "balPickGo" ((PVar "c") (PCons (PVar "r") (PVar "rs")) (PVar "best")) (EIf (EFieldAccess (EVar "r") "rclosed") (EApp (EApp (EApp (EVar "balPickGo") (EVar "c")) (EVar "rs")) (EVar "best")) (EIf (EApp (EVar "not") (EApp (EApp (EVar "balRowOffers") (EVar "c")) (EVar "r"))) (EApp (EApp (EApp (EVar "balPickGo") (EVar "c")) (EVar "rs")) (EVar "best")) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "k") (ETuple (EApp (EApp (EVar "balDoneWith") (EVar "c")) (EVar "r")) (EApp (EApp (EVar "balKey") (EVar "c")) (EVar "r")))) (DoExpr (EMatch (EVar "best") (arm (PCon "None") () (EApp (EApp (EApp (EVar "balPickGo") (EVar "c")) (EVar "rs")) (EApp (EVar "Some") (ETuple (EFieldAccess (EVar "r") "rname") (EVar "k"))))) (arm (PCon "Some" (PTuple PWild (PVar "bk"))) () (EIf (EApp (EApp (EVar "balKeyBefore") (EVar "k")) (EVar "bk")) (EApp (EApp (EApp (EVar "balPickGo") (EVar "c")) (EVar "rs")) (EApp (EVar "Some") (ETuple (EFieldAccess (EVar "r") "rname") (EVar "k")))) (EApp (EApp (EApp (EVar "balPickGo") (EVar "c")) (EVar "rs")) (EVar "best"))))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "balKeyBefore" (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyCon "Bool"))))
(DFunDef false "balKeyBefore" ((PTuple (PVar "a") (PVar "b")) (PTuple (PVar "c") (PVar "d"))) (EBinOp "||" (EBinOp "<" (EVar "a") (EVar "c")) (EBinOp "&&" (EBinOp "==" (EVar "a") (EVar "c")) (EBinOp "<" (EVar "b") (EVar "d")))))
(DTypeSig false "balDoneWith" (TyFun (TyCon "Cand") (TyFun (TyCon "Row") (TyCon "Int"))))
(DFunDef false "balDoneWith" ((PVar "c") (PVar "r")) (EApp (EVar "balDone") (EApp (EApp (EVar "balRowAdd") (EVar "c")) (EVar "r"))))
(DTypeSig false "balRowOffers" (TyFun (TyCon "Cand") (TyFun (TyCon "Row") (TyCon "Bool"))))
(DFunDef false "balRowOffers" ((PVar "c") (PVar "r")) (EBinOp "&&" (EBinOp "||" (EApp (EVar "not") (EFieldAccess (EVar "c") "needsWasm")) (EFieldAccess (EVar "r") "rwasm")) (EBinOp "||" (EApp (EVar "not") (EFieldAccess (EVar "c") "needsOracleJob")) (EFieldAccess (EVar "r") "roracle"))))
(DTypeSig false "balKey" (TyFun (TyCon "Cand") (TyFun (TyCon "Row") (TyCon "Int"))))
(DFunDef false "balKey" ((PVar "c") (PVar "r")) (EBinOp "+" (EApp (EVar "balDone") (EVar "r")) (EApp (EApp (EVar "balCharge") (EVar "c")) (EVar "r"))))
(DTypeSig false "balDone" (TyFun (TyCon "Row") (TyCon "Int")))
(DFunDef false "balDone" ((PVar "r")) (EBinOp "+" (EFieldAccess (EVar "r") "rwaitMs") (EFieldAccess (EVar "r") "rload")))
(DTypeSig false "balCharge" (TyFun (TyCon "Cand") (TyFun (TyCon "Row") (TyCon "Int"))))
(DFunDef false "balCharge" ((PVar "c") (PVar "r")) (EBlock (DoLet false false (PVar "wasm") (EIf (EBinOp "&&" (EBinOp "&&" (EFieldAccess (EVar "r") "rwasm") (EFieldAccess (EVar "c") "cwasmOrc")) (EApp (EVar "not") (EFieldAccess (EVar "r") "rwasmOn"))) (EFieldAccess (EFieldAccess (EVar "r") "rprice") "wasmMs") (ELit (LInt 0)))) (DoExpr (EIf (EApp (EApp (EVar "balAllBuilt") (EFieldAccess (EVar "c") "corcs")) (EFieldAccess (EVar "r") "rorcs")) (EVar "wasm") (EBinOp "+" (EBinOp "-" (EApp (EApp (EVar "balOrcMakespan") (EFieldAccess (EFieldAccess (EVar "r") "rprice") "buildJobs")) (EApp (EApp (EVar "balUnionOrcs") (EFieldAccess (EVar "c") "corcs")) (EFieldAccess (EVar "r") "rorcs"))) (EFieldAccess (EVar "r") "rorcMs")) (EVar "wasm"))))))
(DTypeSig false "balAllBuilt" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyCon "Bool"))))
(DFunDef false "balAllBuilt" ((PList) PWild) (EVar "True"))
(DFunDef false "balAllBuilt" ((PCons (PTuple (PVar "n") PWild) (PVar "os")) (PVar "have")) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EVar "have")) (arm (PCon "Some" PWild) () (EApp (EApp (EVar "balAllBuilt") (EVar "os")) (EVar "have"))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "balUnionOrcs" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))))))
(DFunDef false "balUnionOrcs" ((PVar "os") (PVar "have")) (EApp (EApp (EApp (EVar "balUnionOrcsGo") (EVar "os")) (EVar "have")) (EApp (EVar "S.fromList") (EApp (EApp (EVar "map") (EVar "fst")) (EVar "have")))))
(DTypeSig false "balUnionOrcsGo" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyApp (TyCon "S.Set") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int")))))))
(DFunDef false "balUnionOrcsGo" ((PList) (PVar "have") PWild) (EVar "have"))
(DFunDef false "balUnionOrcsGo" ((PCons (PTuple (PVar "n") (PVar "ms")) (PVar "os")) (PVar "have") (PVar "names")) (EIf (EApp (EApp (EVar "S.has") (EVar "n")) (EVar "names")) (EApp (EApp (EApp (EVar "balUnionOrcsGo") (EVar "os")) (EVar "have")) (EVar "names")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "balUnionOrcsGo") (EVar "os")) (EBinOp "::" (ETuple (EVar "n") (EVar "ms")) (EVar "have"))) (EApp (EApp (EVar "S.insert") (EVar "n")) (EVar "names"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "balPickStable" (TyFun (TyCon "Cand") (TyFun (TyApp (TyCon "List") (TyCon "Row")) (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "balPickStable" ((PVar "c") (PVar "rs")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "balPick") (EVar "c")) (EVar "rs"))) (ELam ((PVar "best")) (EIf (EApp (EApp (EApp (EVar "balStays") (EVar "c")) (EVar "best")) (EVar "rs")) (EApp (EVar "Some") (EFieldAccess (EVar "c") "curRow")) (EApp (EVar "Some") (EVar "best"))))))
(DTypeSig false "balStays" (TyFun (TyCon "Cand") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Row")) (TyCon "Bool")))))
(DFunDef false "balStays" ((PVar "c") (PVar "best") (PVar "rs")) (EIf (EBinOp "==" (EFieldAccess (EVar "c") "curRow") (EVar "best")) (EVar "True") (EIf (EApp (EVar "not") (EApp (EApp (EVar "balRowTakes") (EVar "c")) (EVar "rs"))) (EVar "False") (EIf (EVar "otherwise") (EBinOp "&&" (EApp (EApp (EVar "balWithinSlack") (EApp (EApp (EApp (EVar "balRowKey") (EVar "c")) (EFieldAccess (EVar "c") "curRow")) (EVar "rs"))) (EApp (EApp (EApp (EVar "balRowKey") (EVar "c")) (EVar "best")) (EVar "rs"))) (EApp (EApp (EVar "balWithinSlack") (EApp (EApp (EApp (EVar "balRowDoneWith") (EVar "c")) (EFieldAccess (EVar "c") "curRow")) (EVar "rs"))) (EApp (EApp (EApp (EVar "balRowDoneWith") (EVar "c")) (EVar "best")) (EVar "rs")))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "balWithinSlack" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "balWithinSlack" ((PVar "held") (PVar "picked")) (EBinOp "<=" (EBinOp "*" (EVar "held") (ELit (LInt 100))) (EBinOp "*" (EVar "picked") (EBinOp "+" (ELit (LInt 100)) (EVar "balStabPct")))))
(DTypeSig false "balRowDoneWith" (TyFun (TyCon "Cand") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Row")) (TyCon "Int")))))
(DFunDef false "balRowDoneWith" ((PVar "c") (PVar "n") (PVar "rs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit (LInt 0))) (clause ((PCons (PVar "r") (PVar "rs"))) (EIf (EBinOp "==" (EFieldAccess (EVar "r") "rname") (EVar "n")) (EApp (EApp (EVar "balDoneWith") (EVar "c")) (EVar "r")) (EIf (EVar "otherwise") (EApp (EVar "go") (EVar "rs")) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "rs0"))))
(DTypeSig false "balRowTakes" (TyFun (TyCon "Cand") (TyFun (TyApp (TyCon "List") (TyCon "Row")) (TyCon "Bool"))))
(DFunDef false "balRowTakes" (PWild (PList)) (EVar "False"))
(DFunDef false "balRowTakes" ((PVar "c") (PCons (PVar "r") (PVar "rs"))) (EIf (EBinOp "==" (EFieldAccess (EVar "r") "rname") (EFieldAccess (EVar "c") "curRow")) (EBinOp "&&" (EApp (EVar "not") (EFieldAccess (EVar "r") "rclosed")) (EApp (EApp (EVar "balRowOffers") (EVar "c")) (EVar "r"))) (EIf (EVar "otherwise") (EApp (EApp (EVar "balRowTakes") (EVar "c")) (EVar "rs")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "balRowKey" (TyFun (TyCon "Cand") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Row")) (TyCon "Int")))))
(DFunDef false "balRowKey" ((PVar "c") (PVar "n") (PVar "rs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit (LInt 0))) (clause ((PCons (PVar "r") (PVar "rs"))) (EIf (EBinOp "==" (EFieldAccess (EVar "r") "rname") (EVar "n")) (EApp (EApp (EVar "balKey") (EVar "c")) (EVar "r")) (EIf (EVar "otherwise") (EApp (EVar "go") (EVar "rs")) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "rs0"))))
(DTypeSig false "balAdd" (TyFun (TyCon "String") (TyFun (TyCon "Cand") (TyFun (TyApp (TyCon "List") (TyCon "Row")) (TyApp (TyCon "List") (TyCon "Row"))))))
(DFunDef false "balAdd" (PWild PWild (PList)) (EListLit))
(DFunDef false "balAdd" ((PVar "n") (PVar "c") (PCons (PVar "r") (PVar "rs"))) (EIf (EBinOp "==" (EFieldAccess (EVar "r") "rname") (EVar "n")) (EBinOp "::" (EApp (EApp (EVar "balRowAdd") (EVar "c")) (EVar "r")) (EVar "rs")) (EIf (EVar "otherwise") (EBinOp "::" (EVar "r") (EApp (EApp (EApp (EVar "balAdd") (EVar "n")) (EVar "c")) (EVar "rs"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "balRowAdd" (TyFun (TyCon "Cand") (TyFun (TyCon "Row") (TyCon "Row"))))
(DFunDef false "balRowAdd" ((PVar "c") (PVar "r")) (EBlock (DoLet false false (PVar "bs") (EApp (EApp (EVar "balBucketAdd") (EFieldAccess (EVar "c") "cms")) (EFieldAccess (EVar "r") "rbuckets"))) (DoLet false false (PVar "orcs") (EIf (EApp (EApp (EVar "balAllBuilt") (EFieldAccess (EVar "c") "corcs")) (EFieldAccess (EVar "r") "rorcs")) (EFieldAccess (EVar "r") "rorcs") (EApp (EApp (EVar "balUnionOrcs") (EFieldAccess (EVar "c") "corcs")) (EFieldAccess (EVar "r") "rorcs")))) (DoLet false false (PVar "orcMs") (EIf (EApp (EApp (EVar "balAllBuilt") (EFieldAccess (EVar "c") "corcs")) (EFieldAccess (EVar "r") "rorcs")) (EFieldAccess (EVar "r") "rorcMs") (EApp (EApp (EVar "balOrcMakespan") (EFieldAccess (EFieldAccess (EVar "r") "rprice") "buildJobs")) (EVar "orcs")))) (DoLet false false (PVar "r2") (EVariantUpdate "Row" (EVar "r") ((fa "rbuckets" (EVar "bs")) (fa "rgateMs" (EApp (EVar "balMaxL") (EVar "bs"))) (fa "rorcs" (EVar "orcs")) (fa "rorcMs" (EVar "orcMs")) (fa "rwasmOn" (EBinOp "||" (EFieldAccess (EVar "r") "rwasmOn") (EBinOp "&&" (EFieldAccess (EVar "r") "rwasm") (EFieldAccess (EVar "c") "cwasmOrc")))) (fa "rcount" (EBinOp "+" (EFieldAccess (EVar "r") "rcount") (ELit (LInt 1))))))) (DoExpr (EVariantUpdate "Row" (EVar "r2") ((fa "rload" (EApp (EVar "balLoadOf") (EVar "r2"))))))))
(DTypeSig false "balLoadOf" (TyFun (TyCon "Row") (TyCon "Int")))
(DFunDef false "balLoadOf" ((PVar "r")) (EBinOp "+" (EBinOp "+" (EBinOp "+" (EFieldAccess (EFieldAccess (EVar "r") "rprice") "fixedMs") (EIf (EFieldAccess (EVar "r") "rwasmOn") (EFieldAccess (EFieldAccess (EVar "r") "rprice") "wasmMs") (ELit (LInt 0)))) (EFieldAccess (EVar "r") "rorcMs")) (EFieldAccess (EVar "r") "rgateMs")))
(DTypeSig false "balBucketAdd" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "balBucketAdd" ((PVar "ms") (PList)) (EBinOp "::" (EVar "ms") (EListLit)))
(DFunDef false "balBucketAdd" ((PVar "ms") (PVar "bs")) (EApp (EApp (EApp (EVar "balBucketPut") (EVar "ms")) (EApp (EVar "balMinL") (EVar "bs"))) (EVar "bs")))
(DTypeSig false "balBucketPut" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int"))))))
(DFunDef false "balBucketPut" (PWild PWild (PList)) (EListLit))
(DFunDef false "balBucketPut" ((PVar "ms") (PVar "m") (PCons (PVar "b") (PVar "bs"))) (EIf (EBinOp "==" (EVar "b") (EVar "m")) (EBinOp "::" (EBinOp "+" (EVar "b") (EVar "ms")) (EVar "bs")) (EIf (EVar "otherwise") (EBinOp "::" (EVar "b") (EApp (EApp (EApp (EVar "balBucketPut") (EVar "ms")) (EVar "m")) (EVar "bs"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "balMinL" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Int")))
(DFunDef false "balMinL" ((PList)) (ELit (LInt 0)))
(DFunDef false "balMinL" ((PCons (PVar "x") (PList))) (EVar "x"))
(DFunDef false "balMinL" ((PCons (PVar "x") (PVar "xs"))) (EApp (EApp (EVar "minI") (EVar "x")) (EApp (EVar "balMinL") (EVar "xs"))))
(DTypeSig false "balMaxL" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Int")))
(DFunDef false "balMaxL" ((PList)) (ELit (LInt 0)))
(DFunDef false "balMaxL" ((PCons (PVar "x") (PVar "xs"))) (EApp (EApp (EVar "maxI") (EVar "x")) (EApp (EVar "balMaxL") (EVar "xs"))))
(DTypeSig false "balPlace" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Cand")) (TyFun (TyApp (TyCon "List") (TyCon "Row")) (TyFun (TyApp (TyCon "List") (TyCon "Place")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyApp (TyCon "List") (TyCon "Place")) (TyApp (TyCon "List") (TyCon "Row")))))))))
(DFunDef false "balPlace" (PWild (PList) (PVar "rs") (PVar "acc")) (EApp (EVar "Ok") (ETuple (EApp (EVar "reverseL") (EVar "acc")) (EVar "rs"))))
(DFunDef false "balPlace" ((PVar "stab") (PCons (PVar "c") (PVar "cs")) (PVar "rs") (PVar "acc")) (EMatch (EIf (EVar "stab") (EApp (EApp (EVar "balPickStable") (EVar "c")) (EVar "rs")) (EApp (EApp (EVar "balPick") (EVar "c")) (EVar "rs"))) (arm (PCon "None") () (EApp (EVar "Err") (EApp (EApp (EVar "balNoRow") (EVar "c")) (EVar "rs")))) (arm (PCon "Some" (PVar "rn")) () (EApp (EApp (EApp (EApp (EVar "balPlace") (EVar "stab")) (EVar "cs")) (EApp (EApp (EApp (EVar "balAdd") (EVar "rn")) (EVar "c")) (EVar "rs"))) (EBinOp "::" (ERecordCreate "Place" ((fa "pname" (EFieldAccess (EVar "c") "cname")) (fa "pfrom" (EFieldAccess (EVar "c") "curRow")) (fa "pto" (EVar "rn")))) (EVar "acc"))))))
(DTypeSig false "balNoRow" (TyFun (TyCon "Cand") (TyFun (TyApp (TyCon "List") (TyCon "Row")) (TyCon "String"))))
(DFunDef false "balNoRow" ((PVar "c") (PVar "rs")) (EIf (EApp (EVar "not") (EFieldAccess (EVar "c") "needsOracleJob")) (EApp (EVar "stringConcat") (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate balance: no row can run '")) (EApp (EVar "$core.display") (EFieldAccess (EVar "c") "cname"))) (ELit (LString "'.\n"))) (ELit (LString "  It needs the Wasm toolchain (wasm-tools / node), and every row with\n")) (ELit (LString "  wasm_arm = true is closed to the packer (full_cores).  Wasm rows: ")) (EApp (EVar "joinSpace") (EApp (EVar "balWasmRowNames") (EVar "rs"))) (ELit (LString "\n")))) (EIf (EApp (EVar "not") (EFieldAccess (EVar "c") "needsWasm")) (EApp (EVar "stringConcat") (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate balance: no row can run '")) (EApp (EVar "$core.display") (EFieldAccess (EVar "c") "cname"))) (ELit (LString "'.\n"))) (ELit (LString "  It reads an oracle the oracle job builds, and no open row has\n")) (ELit (LString "  oracle_job = true.  Rows with oracle_job = true: ")) (EApp (EVar "joinSpace") (EApp (EVar "balOracleRowNames") (EVar "rs"))) (ELit (LString "\n")))) (EIf (EVar "otherwise") (EApp (EVar "stringConcat") (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate balance: no row can run '")) (EApp (EVar "$core.display") (EFieldAccess (EVar "c") "cname"))) (ELit (LString "'.\n"))) (ELit (LString "  It needs the Wasm toolchain (wasm-tools / node) and reads an oracle the\n")) (ELit (LString "  oracle job builds, and no open row has both wasm_arm = true and\n")) (ELit (LString "  oracle_job = true.  Wasm rows: ")) (EApp (EVar "joinSpace") (EApp (EVar "balWasmRowNames") (EVar "rs"))) (ELit (LString ".  Rows with oracle_job = true: ")) (EApp (EVar "joinSpace") (EApp (EVar "balOracleRowNames") (EVar "rs"))) (ELit (LString "\n")))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "balWasmRowNames" (TyFun (TyApp (TyCon "List") (TyCon "Row")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "balWasmRowNames" ((PList)) (EListLit))
(DFunDef false "balWasmRowNames" ((PCons (PVar "r") (PVar "rs"))) (EIf (EFieldAccess (EVar "r") "rwasm") (EBinOp "::" (EFieldAccess (EVar "r") "rname") (EApp (EVar "balWasmRowNames") (EVar "rs"))) (EIf (EVar "otherwise") (EApp (EVar "balWasmRowNames") (EVar "rs")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "balOracleRowNames" (TyFun (TyApp (TyCon "List") (TyCon "Row")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "balOracleRowNames" ((PList)) (EListLit))
(DFunDef false "balOracleRowNames" ((PCons (PVar "r") (PVar "rs"))) (EIf (EFieldAccess (EVar "r") "roracle") (EBinOp "::" (EFieldAccess (EVar "r") "rname") (EApp (EVar "balOracleRowNames") (EVar "rs"))) (EIf (EVar "otherwise") (EApp (EVar "balOracleRowNames") (EVar "rs")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "balSeedClosed" (TyFun (TyApp (TyCon "List") (TyCon "Cand")) (TyFun (TyApp (TyCon "List") (TyCon "Row")) (TyFun (TyApp (TyCon "List") (TyCon "Place")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyApp (TyCon "List") (TyCon "Place")) (TyApp (TyCon "List") (TyCon "Row"))))))))
(DFunDef false "balSeedClosed" ((PList) (PVar "rs") (PVar "acc")) (EApp (EVar "Ok") (ETuple (EApp (EVar "reverseL") (EVar "acc")) (EVar "rs"))))
(DFunDef false "balSeedClosed" ((PCons (PVar "c") (PVar "cs")) (PVar "rs") (PVar "acc")) (EIf (EApp (EVar "not") (EApp (EApp (EVar "balIsClosed") (EFieldAccess (EVar "c") "curRow")) (EVar "rs"))) (EApp (EApp (EApp (EVar "balSeedClosed") (EVar "cs")) (EVar "rs")) (EVar "acc")) (EIf (EBinOp "&&" (EFieldAccess (EVar "c") "needsWasm") (EApp (EVar "not") (EApp (EApp (EVar "balRowIsWasm") (EFieldAccess (EVar "c") "curRow")) (EVar "rs")))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate balance: '")) (EApp (EVar "$core.display") (EFieldAccess (EVar "c") "cname"))) (ELit (LString "' needs the Wasm toolchain but is pinned to row '"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "c") "curRow"))) (ELit (LString "', which has wasm_arm = false")))) (EIf (EBinOp "&&" (EFieldAccess (EVar "c") "needsOracleJob") (EApp (EVar "not") (EApp (EApp (EVar "balRowHasOracle") (EFieldAccess (EVar "c") "curRow")) (EVar "rs")))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate balance: '")) (EApp (EVar "$core.display") (EFieldAccess (EVar "c") "cname"))) (ELit (LString "' reads an oracle the oracle job builds but is pinned to row '"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "c") "curRow"))) (ELit (LString "', which has oracle_job = false")))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "balSeedClosed") (EVar "cs")) (EApp (EApp (EApp (EVar "balAdd") (EFieldAccess (EVar "c") "curRow")) (EVar "c")) (EVar "rs"))) (EBinOp "::" (ERecordCreate "Place" ((fa "pname" (EFieldAccess (EVar "c") "cname")) (fa "pfrom" (EFieldAccess (EVar "c") "curRow")) (fa "pto" (EFieldAccess (EVar "c") "curRow")))) (EVar "acc"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig false "balIsClosed" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Row")) (TyCon "Bool"))))
(DFunDef false "balIsClosed" (PWild (PList)) (EVar "False"))
(DFunDef false "balIsClosed" ((PVar "n") (PCons (PVar "r") (PVar "rs"))) (EIf (EBinOp "==" (EFieldAccess (EVar "r") "rname") (EVar "n")) (EFieldAccess (EVar "r") "rclosed") (EIf (EVar "otherwise") (EApp (EApp (EVar "balIsClosed") (EVar "n")) (EVar "rs")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "balRowIsWasm" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Row")) (TyCon "Bool"))))
(DFunDef false "balRowIsWasm" (PWild (PList)) (EVar "False"))
(DFunDef false "balRowIsWasm" ((PVar "n") (PCons (PVar "r") (PVar "rs"))) (EIf (EBinOp "==" (EFieldAccess (EVar "r") "rname") (EVar "n")) (EFieldAccess (EVar "r") "rwasm") (EIf (EVar "otherwise") (EApp (EApp (EVar "balRowIsWasm") (EVar "n")) (EVar "rs")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "balRowHasOracle" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Row")) (TyCon "Bool"))))
(DFunDef false "balRowHasOracle" (PWild (PList)) (EVar "False"))
(DFunDef false "balRowHasOracle" ((PVar "n") (PCons (PVar "r") (PVar "rs"))) (EIf (EBinOp "==" (EFieldAccess (EVar "r") "rname") (EVar "n")) (EFieldAccess (EVar "r") "roracle") (EIf (EVar "otherwise") (EApp (EApp (EVar "balRowHasOracle") (EVar "n")) (EVar "rs")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "balPinErrors" (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyFun (TyApp (TyCon "List") (TyCon "Shard")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "balPinErrors" (PWild (PList)) (EListLit))
(DFunDef false "balPinErrors" ((PVar "gs") (PCons (PVar "s") (PVar "ss"))) (EIf (EBinOp "&&" (EApp (EVar "not") (EFieldAccess (EVar "s") "fullCores")) (EApp (EVar "isNonEmptyL") (EFieldAccess (EVar "s") "pinned"))) (EBinOp "::" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "row '")) (EApp (EVar "$core.display") (EFieldAccess (EVar "s") "name"))) (ELit (LString "': pinned_gates is non-empty ("))) (EApp (EVar "$core.display") (EApp (EVar "joinSpace") (EFieldAccess (EVar "s") "pinned")))) (ELit (LString ") on an OPEN row (full_cores = false); only a closed row's membership is declared, an open row's is the packer's output"))) (EApp (EApp (EVar "balPinErrors") (EVar "gs")) (EVar "ss"))) (EIf (EApp (EVar "not") (EFieldAccess (EVar "s") "fullCores")) (EApp (EApp (EVar "balPinErrors") (EVar "gs")) (EVar "ss")) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "members") (EApp (EApp (EVar "balRowMembers") (EFieldAccess (EVar "s") "name")) (EVar "gs"))) (DoExpr (EBinOp "++" (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "balPinMissing") (EFieldAccess (EVar "s") "name")) (EVar "gs")) (EFieldAccess (EVar "s") "pinned")) (EVar "members")) (EApp (EApp (EApp (EVar "balPinExtra") (EFieldAccess (EVar "s") "name")) (EFieldAccess (EVar "s") "pinned")) (EVar "members"))) (EApp (EApp (EVar "balPinErrors") (EVar "gs")) (EVar "ss"))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "balRowMembers" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "balRowMembers" (PWild (PList)) (EListLit))
(DFunDef false "balRowMembers" ((PVar "n") (PCons (PVar "g") (PVar "gs"))) (EIf (EBinOp "==" (EFieldAccess (EVar "g") "shard") (EVar "n")) (EBinOp "::" (EFieldAccess (EVar "g") "name") (EApp (EApp (EVar "balRowMembers") (EVar "n")) (EVar "gs"))) (EIf (EVar "otherwise") (EApp (EApp (EVar "balRowMembers") (EVar "n")) (EVar "gs")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "balPinMissing" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "balPinMissing" (PWild PWild (PList) PWild) (EListLit))
(DFunDef false "balPinMissing" ((PVar "n") (PVar "gs") (PCons (PVar "p") (PVar "ps")) (PVar "members")) (EIf (EApp (EApp (EVar "balElemStr") (EVar "p")) (EVar "members")) (EApp (EApp (EApp (EApp (EVar "balPinMissing") (EVar "n")) (EVar "gs")) (EVar "ps")) (EVar "members")) (EIf (EVar "otherwise") (EBinOp "::" (EApp (EApp (EApp (EVar "balPinPlace") (EVar "n")) (EVar "gs")) (EVar "p")) (EApp (EApp (EApp (EApp (EVar "balPinMissing") (EVar "n")) (EVar "gs")) (EVar "ps")) (EVar "members"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "balPinPlace" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "balPinPlace" ((PVar "n") (PVar "gs") (PVar "p")) (EMatch (EApp (EApp (EVar "balShardOfGate") (EVar "p")) (EVar "gs")) (arm (PCon "None") () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "row '")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "': pinned gate '"))) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString "' is not in the registry at all")))) (arm (PCon "Some" (PVar "other")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "row '")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "': pinned gate '"))) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString "' is committed on row '"))) (EApp (EVar "$core.display") (EVar "other"))) (ELit (LString "' instead"))))))
(DTypeSig false "balShardOfGate" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "balShardOfGate" (PWild (PList)) (EVar "None"))
(DFunDef false "balShardOfGate" ((PVar "n") (PCons (PVar "g") (PVar "gs"))) (EIf (EBinOp "==" (EFieldAccess (EVar "g") "name") (EVar "n")) (EApp (EVar "Some") (EFieldAccess (EVar "g") "shard")) (EIf (EVar "otherwise") (EApp (EApp (EVar "balShardOfGate") (EVar "n")) (EVar "gs")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "balPinExtra" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "balPinExtra" (PWild PWild (PList)) (EListLit))
(DFunDef false "balPinExtra" ((PVar "n") (PVar "pinned") (PCons (PVar "m") (PVar "ms"))) (EIf (EApp (EApp (EVar "balElemStr") (EVar "m")) (EVar "pinned")) (EApp (EApp (EApp (EVar "balPinExtra") (EVar "n")) (EVar "pinned")) (EVar "ms")) (EIf (EVar "otherwise") (EBinOp "::" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "row '")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "': '"))) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "' is committed on this closed row but is not in its pinned_gates"))) (EApp (EApp (EApp (EVar "balPinExtra") (EVar "n")) (EVar "pinned")) (EVar "ms"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "balElemStr" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool"))))
(DFunDef false "balElemStr" (PWild (PList)) (EVar "False"))
(DFunDef false "balElemStr" ((PVar "x") (PCons (PVar "y") (PVar "ys"))) (EIf (EBinOp "==" (EVar "x") (EVar "y")) (EVar "True") (EIf (EVar "otherwise") (EApp (EApp (EVar "balElemStr") (EVar "x")) (EVar "ys")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "balOpenCands" (TyFun (TyApp (TyCon "List") (TyCon "Cand")) (TyFun (TyApp (TyCon "List") (TyCon "Row")) (TyApp (TyCon "List") (TyCon "Cand")))))
(DFunDef false "balOpenCands" ((PList) PWild) (EListLit))
(DFunDef false "balOpenCands" ((PCons (PVar "c") (PVar "cs")) (PVar "rs")) (EIf (EApp (EApp (EVar "balIsClosed") (EFieldAccess (EVar "c") "curRow")) (EVar "rs")) (EApp (EApp (EVar "balOpenCands") (EVar "cs")) (EVar "rs")) (EIf (EVar "otherwise") (EBinOp "::" (EVar "c") (EApp (EApp (EVar "balOpenCands") (EVar "cs")) (EVar "rs"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "balTarget" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Cand")) (TyFun (TyApp (TyCon "List") (TyCon "Row")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyApp (TyCon "List") (TyCon "Place")) (TyApp (TyCon "List") (TyCon "Row"))))))))
(DFunDef false "balTarget" ((PVar "stab") (PVar "cs") (PVar "rows0")) (EBlock (DoLet false false (PVar "sorted") (EApp (EVar "balSortCands") (EVar "cs"))) (DoExpr (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "balSeedClosed") (EVar "sorted")) (EVar "rows0")) (EListLit))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "pinned") (PVar "rows1")) () (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "placed") (PVar "rows2"))) (ETuple (EBinOp "++" (EVar "pinned") (EVar "placed")) (EVar "rows2")))) (EApp (EApp (EApp (EApp (EVar "balPlace") (EVar "stab")) (EApp (EVar "balSortCands") (EApp (EApp (EVar "balOpenCands") (EVar "sorted")) (EVar "rows0")))) (EVar "rows1")) (EListLit))))))))))
(DTypeSig false "balCurrent" (TyFun (TyApp (TyCon "List") (TyCon "Cand")) (TyFun (TyApp (TyCon "List") (TyCon "Row")) (TyTuple (TyApp (TyCon "List") (TyCon "Place")) (TyApp (TyCon "List") (TyCon "Row"))))))
(DFunDef false "balCurrent" ((PList) (PVar "rs")) (ETuple (EListLit) (EVar "rs")))
(DFunDef false "balCurrent" ((PCons (PVar "c") (PVar "cs")) (PVar "rs")) (EBlock (DoLet false false (PTuple (PVar "ps") (PVar "rs2")) (EApp (EApp (EVar "balCurrent") (EVar "cs")) (EApp (EApp (EApp (EVar "balAdd") (EFieldAccess (EVar "c") "curRow")) (EVar "c")) (EVar "rs")))) (DoExpr (ETuple (EBinOp "::" (ERecordCreate "Place" ((fa "pname" (EFieldAccess (EVar "c") "cname")) (fa "pfrom" (EFieldAccess (EVar "c") "curRow")) (fa "pto" (EFieldAccess (EVar "c") "curRow")))) (EVar "ps")) (EVar "rs2")))))
(DTypeSig false "balPole" (TyFun (TyApp (TyCon "List") (TyCon "Row")) (TyCon "Int")))
(DFunDef false "balPole" ((PList)) (ELit (LInt 0)))
(DFunDef false "balPole" ((PCons (PVar "r") (PVar "rs"))) (EApp (EApp (EVar "maxI") (EApp (EVar "balDone") (EVar "r"))) (EApp (EVar "balPole") (EVar "rs"))))
(DTypeSig false "balPoleRow" (TyFun (TyApp (TyCon "List") (TyCon "Row")) (TyCon "String")))
(DFunDef false "balPoleRow" ((PVar "rs")) (EApp (EApp (EApp (EVar "balPoleRowGo") (EVar "rs")) (ELit (LString ""))) (EUnOp "-" (ELit (LInt 1)))))
(DTypeSig false "balPoleRowGo" (TyFun (TyApp (TyCon "List") (TyCon "Row")) (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "String")))))
(DFunDef false "balPoleRowGo" ((PList) (PVar "n") PWild) (EVar "n"))
(DFunDef false "balPoleRowGo" ((PCons (PVar "r") (PVar "rs")) (PVar "n") (PVar "best")) (EIf (EBinOp ">" (EApp (EVar "balDone") (EVar "r")) (EVar "best")) (EApp (EApp (EApp (EVar "balPoleRowGo") (EVar "rs")) (EFieldAccess (EVar "r") "rname")) (EApp (EVar "balDone") (EVar "r"))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "balPoleRowGo") (EVar "rs")) (EVar "n")) (EVar "best")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "balLoads" (TyFun (TyApp (TyCon "List") (TyCon "Row")) (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "balLoads" ((PVar "rs")) (EApp (EApp (EVar "map") (EVar "balDone")) (EVar "rs")))
(DTypeSig false "balSortInts" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "balSortInts" ((PList)) (EListLit))
(DFunDef false "balSortInts" ((PCons (PVar "x") (PList))) (EBinOp "::" (EVar "x") (EListLit)))
(DFunDef false "balSortInts" ((PVar "xs")) (EBlock (DoLet false false (PTuple (PVar "l") (PVar "r")) (EApp (EApp (EApp (EVar "balHalveI") (EVar "xs")) (EListLit)) (EListLit))) (DoExpr (EApp (EApp (EVar "balMergeInts") (EApp (EVar "balSortInts") (EVar "l"))) (EApp (EVar "balSortInts") (EVar "r"))))))
(DTypeSig false "balHalveI" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyTuple (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int")))))))
(DFunDef false "balHalveI" ((PList) (PVar "a") (PVar "b")) (ETuple (EVar "a") (EVar "b")))
(DFunDef false "balHalveI" ((PCons (PVar "x") (PVar "xs")) (PVar "a") (PVar "b")) (EApp (EApp (EApp (EVar "balHalveI") (EVar "xs")) (EVar "b")) (EBinOp "::" (EVar "x") (EVar "a"))))
(DTypeSig false "balMergeInts" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "balMergeInts" ((PList) (PVar "ys")) (EVar "ys"))
(DFunDef false "balMergeInts" ((PVar "xs") (PList)) (EVar "xs"))
(DFunDef false "balMergeInts" ((PCons (PVar "x") (PVar "xs")) (PCons (PVar "y") (PVar "ys"))) (EIf (EBinOp "<=" (EVar "x") (EVar "y")) (EBinOp "::" (EVar "x") (EApp (EApp (EVar "balMergeInts") (EVar "xs")) (EBinOp "::" (EVar "y") (EVar "ys")))) (EIf (EVar "otherwise") (EBinOp "::" (EVar "y") (EApp (EApp (EVar "balMergeInts") (EBinOp "::" (EVar "x") (EVar "xs"))) (EVar "ys"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "balMedian" (TyFun (TyApp (TyCon "List") (TyCon "Row")) (TyCon "Int")))
(DFunDef false "balMedian" ((PVar "rs")) (EBlock (DoLet false false (PVar "v") (EApp (EVar "balSortInts") (EApp (EVar "balLoads") (EVar "rs")))) (DoLet false false (PVar "n") (EApp (EVar "listLen") (EVar "v"))) (DoExpr (EIf (EBinOp "==" (EVar "n") (ELit (LInt 0))) (ELit (LInt 0)) (EIf (EBinOp "==" (EBinOp "%" (EVar "n") (ELit (LInt 2))) (ELit (LInt 1))) (EApp (EApp (EVar "balNth") (EBinOp "/" (EVar "n") (ELit (LInt 2)))) (EVar "v")) (EBinOp "/" (EBinOp "+" (EApp (EApp (EVar "balNth") (EBinOp "-" (EBinOp "/" (EVar "n") (ELit (LInt 2))) (ELit (LInt 1)))) (EVar "v")) (EApp (EApp (EVar "balNth") (EBinOp "/" (EVar "n") (ELit (LInt 2)))) (EVar "v"))) (ELit (LInt 2))))))))
(DTypeSig false "balNth" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Int"))))
(DFunDef false "balNth" (PWild (PList)) (ELit (LInt 0)))
(DFunDef false "balNth" ((PVar "i") (PCons (PVar "x") (PVar "xs"))) (EIf (EBinOp "<=" (EVar "i") (ELit (LInt 0))) (EVar "x") (EIf (EVar "otherwise") (EApp (EApp (EVar "balNth") (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EVar "xs")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "balFloorGateMs" (TyFun (TyApp (TyCon "List") (TyCon "Cand")) (TyCon "Int")))
(DFunDef false "balFloorGateMs" ((PVar "cs")) (EApp (EVar "balCandFloorMs") (EApp (EVar "balMaxCand") (EVar "cs"))))
(DTypeSig false "balCandFloorMs" (TyFun (TyCon "Cand") (TyCon "Int")))
(DFunDef false "balCandFloorMs" ((PVar "c")) (EBinOp "+" (EBinOp "+" (EFieldAccess (EVar "c") "cwaitMs") (EFieldAccess (EVar "c") "cms")) (EFieldAccess (EVar "c") "csetupMs")))
(DTypeSig false "balFloorClosedMs" (TyFun (TyApp (TyCon "List") (TyCon "Row")) (TyCon "Int")))
(DFunDef false "balFloorClosedMs" ((PList)) (ELit (LInt 0)))
(DFunDef false "balFloorClosedMs" ((PCons (PVar "r") (PVar "rs"))) (EIf (EFieldAccess (EVar "r") "rclosed") (EApp (EApp (EVar "maxI") (EApp (EVar "balDone") (EVar "r"))) (EApp (EVar "balFloorClosedMs") (EVar "rs"))) (EIf (EVar "otherwise") (EApp (EVar "balFloorClosedMs") (EVar "rs")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "balFloorClosedRow" (TyFun (TyApp (TyCon "List") (TyCon "Row")) (TyCon "String")))
(DFunDef false "balFloorClosedRow" ((PVar "rs")) (EApp (EApp (EApp (EVar "balFloorClosedRowGo") (EVar "rs")) (ELit (LString ""))) (EUnOp "-" (ELit (LInt 1)))))
(DTypeSig false "balFloorClosedRowGo" (TyFun (TyApp (TyCon "List") (TyCon "Row")) (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "String")))))
(DFunDef false "balFloorClosedRowGo" ((PList) (PVar "n") PWild) (EVar "n"))
(DFunDef false "balFloorClosedRowGo" ((PCons (PVar "r") (PVar "rs")) (PVar "n") (PVar "best")) (EIf (EBinOp "&&" (EFieldAccess (EVar "r") "rclosed") (EBinOp ">" (EApp (EVar "balDone") (EVar "r")) (EVar "best"))) (EApp (EApp (EApp (EVar "balFloorClosedRowGo") (EVar "rs")) (EFieldAccess (EVar "r") "rname")) (EApp (EVar "balDone") (EVar "r"))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "balFloorClosedRowGo") (EVar "rs")) (EVar "n")) (EVar "best")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "balOpenWork" (TyFun (TyApp (TyCon "List") (TyCon "Cand")) (TyFun (TyApp (TyCon "List") (TyCon "Row")) (TyCon "Int"))))
(DFunDef false "balOpenWork" ((PList) PWild) (ELit (LInt 0)))
(DFunDef false "balOpenWork" ((PCons (PVar "c") (PVar "cs")) (PVar "rs")) (EIf (EApp (EApp (EVar "balIsClosed") (EFieldAccess (EVar "c") "curRow")) (EVar "rs")) (EApp (EApp (EVar "balOpenWork") (EVar "cs")) (EVar "rs")) (EIf (EVar "otherwise") (EBinOp "+" (EFieldAccess (EVar "c") "cms") (EApp (EApp (EVar "balOpenWork") (EVar "cs")) (EVar "rs"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "balOpenSlots" (TyFun (TyApp (TyCon "List") (TyCon "Row")) (TyCon "Int")))
(DFunDef false "balOpenSlots" ((PList)) (ELit (LInt 0)))
(DFunDef false "balOpenSlots" ((PCons (PVar "r") (PVar "rs"))) (EIf (EFieldAccess (EVar "r") "rclosed") (EApp (EVar "balOpenSlots") (EVar "rs")) (EIf (EVar "otherwise") (EBinOp "+" (EFieldAccess (EVar "r") "rjobs") (EApp (EVar "balOpenSlots") (EVar "rs"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "balFloorCapMs" (TyFun (TyApp (TyCon "List") (TyCon "Cand")) (TyFun (TyApp (TyCon "List") (TyCon "Row")) (TyCon "Int"))))
(DFunDef false "balFloorCapMs" ((PVar "cs") (PVar "rs")) (EMatch (EApp (EVar "balOpenSlotWaits") (EVar "rs")) (arm (PList) () (ELit (LInt 0))) (arm (PVar "sw") () (EBinOp "+" (EApp (EVar "balOpenFixed") (EVar "rs")) (EApp (EApp (EVar "balLevel") (EApp (EApp (EVar "balOpenWork") (EVar "cs")) (EVar "rs"))) (EVar "sw"))))))
(DTypeSig false "balOpenSlotWaits" (TyFun (TyApp (TyCon "List") (TyCon "Row")) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int")))))
(DFunDef false "balOpenSlotWaits" ((PList)) (EListLit))
(DFunDef false "balOpenSlotWaits" ((PCons (PVar "r") (PVar "rs"))) (EIf (EFieldAccess (EVar "r") "rclosed") (EApp (EVar "balOpenSlotWaits") (EVar "rs")) (EIf (EVar "otherwise") (EBinOp "::" (ETuple (EFieldAccess (EVar "r") "rjobs") (EFieldAccess (EVar "r") "rwaitMs")) (EApp (EVar "balOpenSlotWaits") (EVar "rs"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "balLevel" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyCon "Int"))))
(DFunDef false "balLevel" (PWild (PList)) (ELit (LInt 0)))
(DFunDef false "balLevel" ((PVar "work") (PVar "sw")) (EApp (EVar "balMinL") (EApp (EApp (EVar "map") (ELam ((PTuple PWild (PVar "w"))) (EApp (EApp (EApp (EVar "balLevelFrom") (EVar "work")) (EVar "sw")) (EVar "w")))) (EVar "sw"))))
(DTypeSig false "balLevelFrom" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "balLevelFrom" ((PVar "work") (PVar "sw") (PVar "w")) (EBlock (DoLet false false (PVar "slots") (EApp (EVar "sum") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "j") (PVar "x"))) (EIf (EBinOp "<=" (EVar "x") (EVar "w")) (EVar "j") (ELit (LInt 0))))) (EVar "sw")))) (DoLet false false (PVar "held") (EApp (EVar "sum") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "j") (PVar "x"))) (EIf (EBinOp "<=" (EVar "x") (EVar "w")) (EBinOp "*" (EVar "j") (EVar "x")) (ELit (LInt 0))))) (EVar "sw")))) (DoExpr (EIf (EBinOp "<=" (EVar "slots") (ELit (LInt 0))) (ELit (LInt 0)) (EBinOp "/" (EBinOp "+" (EVar "work") (EVar "held")) (EVar "slots"))))))
(DTypeSig false "balFloorOracleMs" (TyFun (TyApp (TyCon "List") (TyCon "Cand")) (TyFun (TyApp (TyCon "List") (TyCon "Row")) (TyCon "Int"))))
(DFunDef false "balFloorOracleMs" ((PVar "cs") (PVar "rs")) (EMatch (EApp (EVar "balOracleSlotWaits") (EVar "rs")) (arm (PList) () (ELit (LInt 0))) (arm (PVar "sw") () (EBinOp "+" (EApp (EVar "balOpenFixed") (EVar "rs")) (EApp (EApp (EVar "balLevel") (EApp (EApp (EVar "balOracleWork") (EVar "cs")) (EVar "rs"))) (EVar "sw"))))))
(DTypeSig false "balOracleSlotWaits" (TyFun (TyApp (TyCon "List") (TyCon "Row")) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int")))))
(DFunDef false "balOracleSlotWaits" ((PList)) (EListLit))
(DFunDef false "balOracleSlotWaits" ((PCons (PVar "r") (PVar "rs"))) (EIf (EBinOp "||" (EFieldAccess (EVar "r") "rclosed") (EApp (EVar "not") (EFieldAccess (EVar "r") "roracle"))) (EApp (EVar "balOracleSlotWaits") (EVar "rs")) (EIf (EVar "otherwise") (EBinOp "::" (ETuple (EFieldAccess (EVar "r") "rjobs") (EFieldAccess (EVar "r") "rwaitMs")) (EApp (EVar "balOracleSlotWaits") (EVar "rs"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "balOracleWork" (TyFun (TyApp (TyCon "List") (TyCon "Cand")) (TyFun (TyApp (TyCon "List") (TyCon "Row")) (TyCon "Int"))))
(DFunDef false "balOracleWork" ((PList) PWild) (ELit (LInt 0)))
(DFunDef false "balOracleWork" ((PCons (PVar "c") (PVar "cs")) (PVar "rs")) (EIf (EBinOp "||" (EApp (EApp (EVar "balIsClosed") (EFieldAccess (EVar "c") "curRow")) (EVar "rs")) (EApp (EVar "not") (EFieldAccess (EVar "c") "needsOracleJob"))) (EApp (EApp (EVar "balOracleWork") (EVar "cs")) (EVar "rs")) (EIf (EVar "otherwise") (EBinOp "+" (EFieldAccess (EVar "c") "cms") (EApp (EApp (EVar "balOracleWork") (EVar "cs")) (EVar "rs"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "balOpenFixed" (TyFun (TyApp (TyCon "List") (TyCon "Row")) (TyCon "Int")))
(DFunDef false "balOpenFixed" ((PList)) (ELit (LInt 0)))
(DFunDef false "balOpenFixed" ((PCons (PVar "r") (PVar "rs"))) (EIf (EFieldAccess (EVar "r") "rclosed") (EApp (EVar "balOpenFixed") (EVar "rs")) (EIf (EVar "otherwise") (EFieldAccess (EFieldAccess (EVar "r") "rprice") "fixedMs") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "balFloor" (TyFun (TyApp (TyCon "List") (TyCon "Cand")) (TyFun (TyApp (TyCon "List") (TyCon "Row")) (TyCon "Int"))))
(DFunDef false "balFloor" ((PVar "cs") (PVar "rs")) (EApp (EApp (EVar "maxI") (EApp (EVar "balFloorGateMs") (EVar "cs"))) (EApp (EApp (EVar "maxI") (EApp (EVar "balFloorClosedMs") (EVar "rs"))) (EApp (EApp (EVar "maxI") (EApp (EApp (EVar "balFloorCapMs") (EVar "cs")) (EVar "rs"))) (EApp (EApp (EVar "balFloorOracleMs") (EVar "cs")) (EVar "rs"))))))
(DTypeSig false "balFloorIsGate" (TyFun (TyApp (TyCon "List") (TyCon "Cand")) (TyFun (TyApp (TyCon "List") (TyCon "Row")) (TyCon "Bool"))))
(DFunDef false "balFloorIsGate" ((PVar "cs") (PVar "rs")) (EBinOp ">=" (EApp (EVar "balFloorGateMs") (EVar "cs")) (EApp (EApp (EVar "balFloor") (EVar "cs")) (EVar "rs"))))
(DTypeSig false "balFloorLine" (TyFun (TyApp (TyCon "List") (TyCon "Cand")) (TyFun (TyApp (TyCon "List") (TyCon "Row")) (TyCon "String"))))
(DFunDef false "balFloorLine" ((PVar "cs") (PVar "rs")) (EIf (EBinOp "<=" (EApp (EApp (EVar "balFloor") (EVar "cs")) (EVar "rs")) (ELit (LInt 0))) (ELit (LString "")) (EIf (EApp (EApp (EVar "balFloorIsGate") (EVar "cs")) (EVar "rs")) (EApp (EVar "stringConcat") (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  floor: the achievable pole — set by '")) (EApp (EVar "$core.display") (EFieldAccess (EApp (EVar "balMaxCand") (EVar "cs")) "cname"))) (ELit (LString "' alone ("))) (EApp (EVar "$core.display") (EApp (EVar "balSecs") (EApp (EVar "balFloorGateMs") (EVar "cs"))))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "balFloorSetupNote") (EApp (EVar "balMaxCand") (EVar "cs"))))) (ELit (LString "), which is indivisible.\n"))) (ELit (LString "         Moving the FLOOR means that gate has to get FASTER (or be split).\n")))) (EIf (EBinOp ">=" (EApp (EVar "balFloorClosedMs") (EVar "rs")) (EApp (EApp (EVar "balFloor") (EVar "cs")) (EVar "rs"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  floor: the achievable pole — set by the closed row '")) (EApp (EVar "$core.display") (EApp (EVar "balFloorClosedRow") (EVar "rs")))) (ELit (LString "' ("))) (EApp (EVar "$core.display") (EApp (EVar "balSecs") (EApp (EVar "balFloorClosedMs") (EVar "rs"))))) (ELit (LString "), whose membership the packer cannot change.\n"))) (EIf (EBinOp ">=" (EApp (EApp (EVar "balFloorCapMs") (EVar "cs")) (EVar "rs")) (EApp (EApp (EVar "balFloor") (EVar "cs")) (EVar "rs"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  floor: the achievable pole — set by ")) (EApp (EVar "$core.display") (EApp (EVar "balSecs") (EApp (EApp (EVar "balOpenWork") (EVar "cs")) (EVar "rs"))))) (ELit (LString " of open work over "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "balOpenSlots") (EVar "rs"))))) (ELit (LString " open worker slots"))) (EApp (EVar "$core.display") (EApp (EVar "balCapWaitNote") (EVar "rs")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "balCapSetupNote") (EVar "rs")))) (ELit (LString ".\n"))) (EIf (EVar "otherwise") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  floor: the achievable pole — set by ")) (EApp (EVar "$core.display") (EApp (EVar "balSecs") (EApp (EApp (EVar "balOracleWork") (EVar "cs")) (EVar "rs"))))) (ELit (LString " of open work that reads an oracle-job oracle, over the "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "sum") (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EVar "balOracleSlotWaits") (EVar "rs"))))))) (ELit (LString " open worker slots of the rows that wait for that job"))) (EApp (EVar "$core.display") (EApp (EVar "balCapSetupNote") (EVar "rs")))) (ELit (LString ".\n"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))))
(DTypeSig false "balFloorSetupNote" (TyFun (TyCon "Cand") (TyCon "String")))
(DFunDef false "balFloorSetupNote" ((PVar "c")) (EIf (EBinOp "&&" (EBinOp "<=" (EFieldAccess (EVar "c") "csetupMs") (ELit (LInt 0))) (EBinOp "<=" (EFieldAccess (EVar "c") "cwaitMs") (ELit (LInt 0)))) (ELit (LString "")) (EIf (EBinOp "<=" (EFieldAccess (EVar "c") "cwaitMs") (ELit (LInt 0))) (EBinOp "++" (EBinOp "++" (ELit (LString ", of which ")) (EApp (EVar "$core.display") (EApp (EVar "balSecs") (EFieldAccess (EVar "c") "csetupMs")))) (ELit (LString " is setup its row cannot avoid"))) (EIf (EVar "otherwise") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString ", of which ")) (EApp (EVar "$core.display") (EApp (EVar "balSecs") (EFieldAccess (EVar "c") "csetupMs")))) (ELit (LString " is setup and "))) (EApp (EVar "$core.display") (EApp (EVar "balSecs") (EFieldAccess (EVar "c") "cwaitMs")))) (ELit (LString " the wait for the oracle job its row cannot avoid"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "balCapWaitNote" (TyFun (TyApp (TyCon "List") (TyCon "Row")) (TyCon "String")))
(DFunDef false "balCapWaitNote" ((PVar "rs")) (EMatch (EApp (EVar "balMaxL") (EBinOp "::" (ELit (LInt 0)) (EApp (EApp (EVar "map") (EVar "snd")) (EApp (EVar "balOpenSlotWaits") (EVar "rs"))))) (arm (PLit (LInt 0)) () (ELit (LString ""))) (arm (PVar "w") () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString " (")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "sum") (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EVar "balOracleSlotWaits") (EVar "rs"))))))) (ELit (LString " of them free only "))) (EApp (EVar "$core.display") (EApp (EVar "balSecs") (EVar "w")))) (ELit (LString " later, after the oracle job)"))))))
(DTypeSig false "balCapSetupNote" (TyFun (TyApp (TyCon "List") (TyCon "Row")) (TyCon "String")))
(DFunDef false "balCapSetupNote" ((PVar "rs")) (EIf (EBinOp "<=" (EApp (EVar "balOpenFixed") (EVar "rs")) (ELit (LInt 0))) (ELit (LString "")) (EIf (EVar "otherwise") (EBinOp "++" (EBinOp "++" (ELit (LString ", after ")) (EApp (EVar "$core.display") (EApp (EVar "balSecs") (EApp (EVar "balOpenFixed") (EVar "rs"))))) (ELit (LString " of fixed setup"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "balFactorMilli" (TyFun (TyApp (TyCon "List") (TyCon "Cand")) (TyFun (TyApp (TyCon "List") (TyCon "Row")) (TyCon "Int"))))
(DFunDef false "balFactorMilli" ((PVar "cs") (PVar "rs")) (EBlock (DoLet false false (PVar "f") (EApp (EApp (EVar "balFloor") (EVar "cs")) (EVar "rs"))) (DoExpr (EIf (EBinOp "<=" (EVar "f") (ELit (LInt 0))) (ELit (LInt 0)) (EBinOp "/" (EBinOp "*" (EApp (EVar "balPole") (EVar "rs")) (ELit (LInt 1000))) (EVar "f"))))))
(DTypeSig false "balMaxCand" (TyFun (TyApp (TyCon "List") (TyCon "Cand")) (TyCon "Cand")))
(DFunDef false "balMaxCand" ((PList)) (ERecordCreate "Cand" ((fa "cname" (ELit (LString "(none)"))) (fa "crun" (ELit (LString ""))) (fa "curRow" (ELit (LString ""))) (fa "cms" (ELit (LInt 0))) (fa "needsWasm" (EVar "False")) (fa "needsOracleJob" (EVar "False")) (fa "corcs" (EListLit)) (fa "cwasmOrc" (EVar "False")) (fa "csetupMs" (ELit (LInt 0))) (fa "cwaitMs" (ELit (LInt 0))))))
(DFunDef false "balMaxCand" ((PCons (PVar "c") (PList))) (EVar "c"))
(DFunDef false "balMaxCand" ((PCons (PVar "c") (PVar "cs"))) (EBlock (DoLet false false (PVar "r") (EApp (EVar "balMaxCand") (EVar "cs"))) (DoExpr (EIf (EBinOp ">=" (EApp (EVar "balCandFloorMs") (EVar "c")) (EApp (EVar "balCandFloorMs") (EVar "r"))) (EVar "c") (EVar "r")))))
(DTypeSig false "balSecs" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "balSecs" ((PVar "ms")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EBinOp "/" (EVar "ms") (ELit (LInt 1000)))))) (ELit (LString "."))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EBinOp "/" (EBinOp "%" (EVar "ms") (ELit (LInt 1000))) (ELit (LInt 100)))))) (ELit (LString "s"))))
(DTypeSig false "balTenth" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "balTenth" ((PVar "pm")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EBinOp "/" (EVar "pm") (ELit (LInt 10)))))) (ELit (LString "."))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EBinOp "%" (EVar "pm") (ELit (LInt 10)))))) (ELit (LString "%"))))
(DTypeSig false "balPct1" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "balPct1" ((PVar "d") (PVar "base")) (EIf (EBinOp "<=" (EVar "base") (ELit (LInt 0))) (ELit (LString "n/a")) (EIf (EBinOp "<" (EVar "d") (ELit (LInt 0))) (EBinOp "++" (EBinOp "++" (ELit (LString "-")) (EApp (EVar "$core.display") (EApp (EVar "balTenth") (EBinOp "/" (EBinOp "*" (EBinOp "-" (ELit (LInt 0)) (EVar "d")) (ELit (LInt 1000))) (EVar "base"))))) (ELit (LString ""))) (EIf (EVar "otherwise") (EBinOp "++" (EBinOp "++" (ELit (LString "+")) (EApp (EVar "$core.display") (EApp (EVar "balTenth") (EBinOp "/" (EBinOp "*" (EVar "d") (ELit (LInt 1000))) (EVar "base"))))) (ELit (LString ""))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "balMilli" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "balMilli" ((PVar "m")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EBinOp "/" (EVar "m") (ELit (LInt 1000)))))) (ELit (LString "."))) (EApp (EVar "$core.display") (EApp (EVar "balPad3") (EBinOp "%" (EVar "m") (ELit (LInt 1000)))))) (ELit (LString ""))))
(DTypeSig false "balPad3" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "balPad3" ((PVar "n")) (EIf (EBinOp "<" (EVar "n") (ELit (LInt 10))) (EBinOp "++" (EBinOp "++" (ELit (LString "00")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString ""))) (EIf (EBinOp "<" (EVar "n") (ELit (LInt 100))) (EBinOp "++" (EBinOp "++" (ELit (LString "0")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString ""))) (EIf (EVar "otherwise") (EApp (EVar "intToString") (EVar "n")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "balPadR" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "balPadR" ((PVar "w") (PVar "s")) (EApp (EApp (EApp (EVar "padRight") (EVar "w")) (ELit (LChar " "))) (EVar "s")))
(DTypeSig false "balPadL" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "balPadL" ((PVar "w") (PVar "s")) (EApp (EApp (EApp (EVar "padLeft") (EVar "w")) (ELit (LChar " "))) (EVar "s")))
(DTypeSig false "balDelta" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "balDelta" ((PVar "d")) (EIf (EBinOp "<" (EVar "d") (ELit (LInt 0))) (EBinOp "++" (EBinOp "++" (ELit (LString "-")) (EApp (EVar "$core.display") (EApp (EVar "balSecs") (EBinOp "-" (ELit (LInt 0)) (EVar "d"))))) (ELit (LString ""))) (EIf (EVar "otherwise") (EBinOp "++" (EBinOp "++" (ELit (LString "+")) (EApp (EVar "$core.display") (EApp (EVar "balSecs") (EVar "d")))) (ELit (LString ""))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "balRowLines" (TyFun (TyApp (TyCon "List") (TyCon "Row")) (TyFun (TyApp (TyCon "List") (TyCon "RunRecord")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "balRowLines" ((PList) PWild) (EListLit))
(DFunDef false "balRowLines" ((PCons (PVar "r") (PVar "rs")) (PVar "runs")) (EBlock (DoLet false false (PVar "tag") (EIf (EFieldAccess (EVar "r") "rclosed") (ELit (LString "  [closed: full_cores]")) (ELit (LString "")))) (DoLet false false (PVar "jt") (EIf (EApp (EApp (EVar "balJobsIsFallback") (EFieldAccess (EVar "r") "rname")) (EVar "runs")) (ELit (LString " jobs*")) (ELit (LString " jobs ")))) (DoExpr (EBinOp "::" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "    ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "balPadR") (ELit (LInt 10))) (EFieldAccess (EVar "r") "rname")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "balPadL") (ELit (LInt 4))) (EApp (EVar "intToString") (EFieldAccess (EVar "r") "rcount"))))) (ELit (LString " gates "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "balPadL") (ELit (LInt 9))) (EApp (EVar "balSecs") (EFieldAccess (EVar "r") "rload"))))) (ELit (LString "  "))) (EApp (EVar "$core.display") (EVar "jt"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EFieldAccess (EVar "r") "rjobs")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "balSetupSplit") (EVar "r")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "balWaitSplit") (EVar "r")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "tag"))) (ELit (LString ""))) (EApp (EApp (EVar "balRowLines") (EVar "rs")) (EVar "runs"))))))
(DTypeSig false "balWaitSplit" (TyFun (TyCon "Row") (TyCon "String")))
(DFunDef false "balWaitSplit" ((PVar "r")) (EIf (EBinOp "<=" (EFieldAccess (EVar "r") "rwaitMs") (ELit (LInt 0))) (ELit (LString "")) (EIf (EVar "otherwise") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ; starts ")) (EApp (EVar "$core.display") (EApp (EVar "balSecs") (EFieldAccess (EVar "r") "rwaitMs")))) (ELit (LString " late, done at "))) (EApp (EVar "$core.display") (EApp (EVar "balSecs") (EApp (EVar "balDone") (EVar "r"))))) (ELit (LString ""))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "balSetupSplit" (TyFun (TyCon "Row") (TyCon "String")))
(DFunDef false "balSetupSplit" ((PVar "r")) (EIf (EBinOp "==" (EFieldAccess (EVar "r") "rload") (EFieldAccess (EVar "r") "rgateMs")) (ELit (LString "")) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "w") (EIf (EFieldAccess (EVar "r") "rwasmOn") (EFieldAccess (EFieldAccess (EVar "r") "rprice") "wasmMs") (ELit (LInt 0)))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  = fixed ")) (EApp (EVar "$core.display") (EApp (EVar "balSecs") (EFieldAccess (EFieldAccess (EVar "r") "rprice") "fixedMs")))) (ELit (LString " + wasm "))) (EApp (EVar "$core.display") (EApp (EVar "balSecs") (EVar "w")))) (ELit (LString " + oracles "))) (EApp (EVar "$core.display") (EApp (EVar "balSecs") (EFieldAccess (EVar "r") "rorcMs")))) (ELit (LString " ("))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "listLen") (EFieldAccess (EVar "r") "rorcs"))))) (ELit (LString " built) + gates "))) (EApp (EVar "$core.display") (EApp (EVar "balSecs") (EFieldAccess (EVar "r") "rgateMs")))) (ELit (LString ""))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "balSetupLines" (TyFun (TyCon "Setup") (TyFun (TyCon "Bool") (TyCon "String"))))
(DFunDef false "balSetupLines" ((PVar "s") (PVar "late")) (EIf (EApp (EVar "not") (EFieldAccess (EVar "s") "modelled")) (ELit (LString "  setup: not modelled — the cost baseline carries no oracles[] section, so each row is priced at its gate makespan alone\n")) (EIf (EVar "otherwise") (EBinOp "++" (EApp (EVar "stringConcat") (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  setup: fixed ")) (EApp (EVar "$core.display") (EApp (EVar "balSecs") (EFieldAccess (EFieldAccess (EVar "s") "price") "fixedMs")))) (ELit (LString " per row (checkout + setup-medaka); oracle builds priced from "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EFieldAccess (EVar "s") "sampled")))) (ELit (LString " oracles[] rows, as the makespan of each row's union over "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EFieldAccess (EFieldAccess (EVar "s") "price") "buildJobs")))) (ELit (LString " build workers"))) (EApp (EVar "$core.display") (EApp (EVar "balDefaultTag") (EFieldAccess (EVar "s") "jobsDefaulted")))) (ELit (LString "; Wasm oracle '"))) (EApp (EVar "$core.display") (EVar "balWasmOracle"))) (ELit (LString "' "))) (EApp (EVar "$core.display") (EApp (EVar "balSecs") (EFieldAccess (EFieldAccess (EVar "s") "price") "wasmMs")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "balDefaultTag") (EFieldAccess (EVar "s") "wasmDefaulted")))) (ELit (LString " on a wasm_arm row whose gates need it\n"))) (EMatch (EFieldAccess (EVar "s") "defaulted") (arm (PList) () (ELit (LString "  setup: every oracle the scheduled gates read has an oracles[] sample\n"))) (arm (PVar "ds") () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  setup DEFAULT: ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "listLen") (EVar "ds"))))) (ELit (LString " oracle(s) the gates read have no oracles[] sample and are priced at "))) (EApp (EVar "$core.display") (EApp (EVar "balSecs") (EFieldAccess (EVar "s") "defaultMs")))) (ELit (LString ", the median of the sampled ones: "))) (EApp (EVar "$core.display") (EApp (EVar "joinSpace") (EVar "ds")))) (ELit (LString "\n"))))))) (EApp (EApp (EVar "balMulticallLine") (EVar "s")) (EVar "late"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "balMulticallLine" (TyFun (TyCon "Setup") (TyFun (TyCon "Bool") (TyCon "String"))))
(DFunDef false "balMulticallLine" ((PVar "s") (PVar "late")) (EIf (EApp (EVar "isEmptyL") (EFieldAccess (EVar "s") "multicall")) (ELit (LString "")) (EIf (EFieldAccess (EVar "s") "multicallDefaulted") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  oracle job: '")) (EApp (EVar "$core.display") (EVar "balMulticallOracle"))) (ELit (LString "' serves "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "listLen") (EFieldAccess (EVar "s") "multicall"))))) (ELit (LString " oracles no row builds; one build before every "))) (EApp (EVar "$core.display") (EApp (EVar "balWaitingRows") (EVar "late")))) (ELit (LString " starts, "))) (EApp (EVar "$core.display") (EApp (EVar "balSecs") (EFieldAccess (EVar "s") "multicallMs")))) (ELit (LString " (DEFAULT: no sample recorded; twice the dearest sampled oracle)\n"))) (EIf (EVar "otherwise") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  oracle job: '")) (EApp (EVar "$core.display") (EVar "balMulticallOracle"))) (ELit (LString "' serves "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "listLen") (EFieldAccess (EVar "s") "multicall"))))) (ELit (LString " oracles no row builds; one build before every "))) (EApp (EVar "$core.display") (EApp (EVar "balWaitingRows") (EVar "late")))) (ELit (LString " starts, "))) (EApp (EVar "$core.display") (EApp (EVar "balSecs") (EFieldAccess (EVar "s") "multicallMs")))) (ELit (LString "\n"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "balWaitingRows" (TyFun (TyCon "Bool") (TyCon "String")))
(DFunDef false "balWaitingRows" ((PCon "True")) (ELit (LString "oracle_job row")))
(DFunDef false "balWaitingRows" ((PCon "False")) (ELit (LString "row")))
(DTypeSig false "balLateLine" (TyFun (TyApp (TyCon "List") (TyCon "Row")) (TyCon "String")))
(DFunDef false "balLateLine" ((PVar "rs")) (EMatch (EApp (EVar "balMaxL") (EBinOp "::" (ELit (LInt 0)) (EApp (EApp (EVar "map") (ELam ((PVar "r")) (EFieldAccess (EVar "r") "rwaitMs"))) (EVar "rs")))) (arm (PLit (LInt 0)) () (ELit (LString ""))) (arm (PVar "w") () (EBinOp "++" (EBinOp "++" (ELit (LString "  late start: a row with oracle_job = true starts ")) (EApp (EVar "$core.display") (EApp (EVar "balSecs") (EVar "w")))) (ELit (LString " after the others (the oracle job's fixed setup and its build); the pole, the median and the floor below are when a row is done, counted from the first row's start\n"))))))
(DTypeSig false "balDefaultTag" (TyFun (TyCon "Bool") (TyCon "String")))
(DFunDef false "balDefaultTag" ((PCon "True")) (ELit (LString " (DEFAULT: no sample recorded)")))
(DFunDef false "balDefaultTag" ((PCon "False")) (ELit (LString "")))
(DTypeSig false "balCalibLines" (TyFun (TyApp (TyCon "List") (TyCon "Cand")) (TyFun (TyApp (TyCon "List") (TyCon "Row")) (TyFun (TyApp (TyCon "List") (TyCon "RunRecord")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "balCalibLines" (PWild (PList) PWild) (EListLit))
(DFunDef false "balCalibLines" ((PVar "cs") (PCons (PVar "r") (PVar "rs")) (PVar "runs")) (EBinOp "::" (EApp (EApp (EApp (EVar "balCalibLine") (EVar "cs")) (EVar "r")) (EVar "runs")) (EApp (EApp (EApp (EVar "balCalibLines") (EVar "cs")) (EVar "rs")) (EVar "runs"))))
(DTypeSig false "balCalibStaleness" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyCon "String"))))))
(DFunDef false "balCalibStaleness" (PWild (PCon "None") PWild PWild) (ELit (LString "")))
(DFunDef false "balCalibStaleness" ((PVar "cur") (PCon "Some" (PVar "recorded")) (PVar "curDig") (PVar "recDig")) (EIf (EBinOp "/=" (EVar "cur") (EVar "recorded")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString " [STALE: ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "cur")))) (ELit (LString " gates now, "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "recorded")))) (ELit (LString " when recorded]"))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "balCalibSetStaleness") (EVar "cur")) (EVar "curDig")) (EVar "recDig")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "balCalibSetStaleness" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyCon "String")))))
(DFunDef false "balCalibSetStaleness" (PWild PWild (PCon "None")) (ELit (LString "")))
(DFunDef false "balCalibSetStaleness" ((PVar "n") (PVar "cur") (PCon "Some" (PVar "recorded"))) (EIf (EBinOp "==" (EVar "cur") (EVar "recorded")) (ELit (LString "")) (EIf (EVar "otherwise") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString " [STALE: the same ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString " gates by COUNT but a DIFFERENT SET (set digest "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "cur")))) (ELit (LString " now, "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "recorded")))) (ELit (LString " when recorded)]"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "balRowDigest" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Cand")) (TyCon "Int"))))
(DFunDef false "balRowDigest" ((PVar "rn") (PVar "cs")) (EApp (EVar "gateSetDigest") (EApp (EApp (EVar "balRowKeys") (EVar "rn")) (EVar "cs"))))
(DTypeSig false "balRowKeys" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Cand")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "balRowKeys" (PWild (PList)) (EListLit))
(DFunDef false "balRowKeys" ((PVar "rn") (PCons (PVar "c") (PVar "cs"))) (EIf (EBinOp "==" (EFieldAccess (EVar "c") "curRow") (EVar "rn")) (EBinOp "::" (EApp (EVar "baselineKey") (EFieldAccess (EVar "c") "crun")) (EApp (EApp (EVar "balRowKeys") (EVar "rn")) (EVar "cs"))) (EIf (EVar "otherwise") (EApp (EApp (EVar "balRowKeys") (EVar "rn")) (EVar "cs")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "balCalibLine" (TyFun (TyApp (TyCon "List") (TyCon "Cand")) (TyFun (TyCon "Row") (TyFun (TyApp (TyCon "List") (TyCon "RunRecord")) (TyCon "String")))))
(DFunDef false "balCalibLine" ((PVar "cands") (PVar "r") (PVar "runs")) (EMatch (EApp (EApp (EVar "latestRunForShard") (EFieldAccess (EVar "r") "rname")) (EVar "runs")) (arm (PCon "None") () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "    ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "balPadR") (ELit (LInt 10))) (EFieldAccess (EVar "r") "rname")))) (ELit (LString " (no recorded run)"))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "balJobLine") (EVar "cands")) (EVar "r")) (EVar "runs")))) (ELit (LString "")))) (arm (PCon "Some" (PVar "rr")) () (EMatch (EFieldAccess (EVar "rr") "rowElapsedMs") (arm (PCon "None") () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "    ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "balPadR") (ELit (LInt 10))) (EFieldAccess (EVar "r") "rname")))) (ELit (LString " (run "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "rr") "runId"))) (ELit (LString " recorded no rowElapsedMs)"))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "balJobLine") (EVar "cands")) (EVar "r")) (EVar "runs")))) (ELit (LString "")))) (arm (PCon "Some" (PVar "e")) () (EBlock (DoLet false false (PVar "g") (EFieldAccess (EVar "r") "rgateMs")) (DoLet false false (PVar "d") (EBinOp "-" (EVar "e") (EVar "g"))) (DoLet false false (PVar "pct") (EIf (EBinOp ">" (EVar "g") (ELit (LInt 0))) (EBinOp "++" (EBinOp "++" (ELit (LString " (")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EBinOp "/" (EBinOp "*" (EVar "d") (ELit (LInt 100))) (EVar "g"))))) (ELit (LString "%)"))) (ELit (LString "")))) (DoLet false false (PVar "stale") (EApp (EApp (EApp (EApp (EVar "balCalibStaleness") (EFieldAccess (EVar "r") "rcount")) (EFieldAccess (EVar "rr") "gates")) (EApp (EApp (EVar "balRowDigest") (EFieldAccess (EVar "r") "rname")) (EVar "cands"))) (EFieldAccess (EVar "rr") "gatesDigest"))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "    ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "balPadR") (ELit (LInt 10))) (EFieldAccess (EVar "r") "rname")))) (ELit (LString " recorded "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "balPadL") (ELit (LInt 9))) (EApp (EVar "balSecs") (EVar "e"))))) (ELit (LString "   predicted "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "balPadL") (ELit (LInt 9))) (EApp (EVar "balSecs") (EVar "g"))))) (ELit (LString "   residual "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "balPadL") (ELit (LInt 9))) (EApp (EVar "balDelta") (EVar "d"))))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "pct"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "stale"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "balJobLine") (EVar "cands")) (EVar "r")) (EVar "runs")))) (ELit (LString ""))))))))))
(DData Private "JobGrade" () ((variant "JobUngradeable" (ConPos (TyCon "String"))) (variant "JobGraded" (ConPos (TyCon "Int") (TyCon "Int") (TyCon "Bool")))) ())
(DTypeSig false "balJobBandPct" (TyCon "Int"))
(DFunDef false "balJobBandPct" () (ELit (LInt 15)))
(DTypeSig false "balJobGrade" (TyFun (TyApp (TyCon "List") (TyCon "Cand")) (TyFun (TyCon "Row") (TyFun (TyApp (TyCon "List") (TyCon "RunRecord")) (TyCon "JobGrade")))))
(DFunDef false "balJobGrade" ((PVar "cands") (PVar "r") (PVar "runs")) (EMatch (EApp (EApp (EVar "latestRunForShard") (EFieldAccess (EVar "r") "rname")) (EVar "runs")) (arm (PCon "None") () (EApp (EVar "JobUngradeable") (ELit (LString "no recorded run")))) (arm (PCon "Some" (PVar "rr")) () (EMatch (EFieldAccess (EVar "rr") "jobWallMs") (arm (PCon "None") () (EApp (EVar "JobUngradeable") (EBinOp "++" (EBinOp "++" (ELit (LString "run ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "rr") "runId"))) (ELit (LString " recorded no jobWallMs"))))) (arm (PCon "Some" (PVar "m")) () (EIf (EBinOp "/=" (EApp (EApp (EApp (EApp (EVar "balCalibStaleness") (EFieldAccess (EVar "r") "rcount")) (EFieldAccess (EVar "rr") "gates")) (EApp (EApp (EVar "balRowDigest") (EFieldAccess (EVar "r") "rname")) (EVar "cands"))) (EFieldAccess (EVar "rr") "gatesDigest")) (ELit (LString ""))) (EApp (EVar "JobUngradeable") (EBinOp "++" (EBinOp "++" (ELit (LString "run ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "rr") "runId"))) (ELit (LString " is for a different gate set")))) (EApp (EApp (EApp (EVar "balJobGraded") (EVar "r")) (EVar "rr")) (EVar "m"))))))))
(DTypeSig false "balJobGraded" (TyFun (TyCon "Row") (TyFun (TyCon "RunRecord") (TyFun (TyCon "Int") (TyCon "JobGrade")))))
(DFunDef false "balJobGraded" ((PVar "r") (PVar "rr") (PVar "m")) (EIf (EBinOp "<=" (EVar "m") (ELit (LInt 0))) (EApp (EVar "JobUngradeable") (EBinOp "++" (EBinOp "++" (ELit (LString "run ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "rr") "runId"))) (ELit (LString " recorded a non-positive jobWallMs")))) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "d") (EBinOp "-" (EFieldAccess (EVar "r") "rload") (EVar "m"))) (DoExpr (EApp (EApp (EApp (EVar "JobGraded") (EVar "m")) (EVar "d")) (EBinOp "<=" (EBinOp "*" (EIf (EBinOp "<" (EVar "d") (ELit (LInt 0))) (EBinOp "-" (ELit (LInt 0)) (EVar "d")) (EVar "d")) (ELit (LInt 100))) (EBinOp "*" (EVar "balJobBandPct") (EVar "m")))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "balSignedPct" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "balSignedPct" ((PVar "d") (PVar "m")) (EIf (EBinOp "<" (EVar "d") (ELit (LInt 0))) (EBinOp "++" (EBinOp "++" (ELit (LString "-")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EBinOp "-" (ELit (LInt 0)) (EBinOp "/" (EBinOp "*" (EVar "d") (ELit (LInt 100))) (EVar "m")))))) (ELit (LString "%"))) (EIf (EVar "otherwise") (EBinOp "++" (EBinOp "++" (ELit (LString "+")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EBinOp "/" (EBinOp "*" (EVar "d") (ELit (LInt 100))) (EVar "m"))))) (ELit (LString "%"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "balJobLine" (TyFun (TyApp (TyCon "List") (TyCon "Cand")) (TyFun (TyCon "Row") (TyFun (TyApp (TyCon "List") (TyCon "RunRecord")) (TyCon "String")))))
(DFunDef false "balJobLine" ((PVar "cands") (PVar "r") (PVar "runs")) (EMatch (EApp (EApp (EApp (EVar "balJobGrade") (EVar "cands")) (EVar "r")) (EVar "runs")) (arm (PCon "JobUngradeable" (PVar "why")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "\n    ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "balPadR") (ELit (LInt 10))) (ELit (LString ""))))) (ELit (LString " job wall predicted "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "balPadL") (ELit (LInt 9))) (EApp (EVar "balSecs") (EFieldAccess (EVar "r") "rload"))))) (ELit (LString "   not gradeable ("))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ")")))) (arm (PCon "JobGraded" (PVar "m") (PVar "d") (PVar "within")) () (EBlock (DoLet false false (PVar "verdict") (EIf (EVar "within") (ELit (LString "within")) (ELit (LString "OUTSIDE")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "\n    ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "balPadR") (ELit (LInt 10))) (ELit (LString ""))))) (ELit (LString " job wall predicted "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "balPadL") (ELit (LInt 9))) (EApp (EVar "balSecs") (EFieldAccess (EVar "r") "rload"))))) (ELit (LString "   measured "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "balPadL") (ELit (LInt 9))) (EApp (EVar "balSecs") (EVar "m"))))) (ELit (LString "   "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "balPadL") (ELit (LInt 6))) (EApp (EApp (EVar "balSignedPct") (EVar "d")) (EVar "m"))))) (ELit (LString "  "))) (EApp (EVar "$core.display") (EVar "verdict"))) (ELit (LString " ±"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "balJobBandPct")))) (ELit (LString "%"))))))))
(DTypeSig false "balJobTally" (TyFun (TyApp (TyCon "List") (TyCon "Cand")) (TyFun (TyApp (TyCon "List") (TyCon "Row")) (TyFun (TyApp (TyCon "List") (TyCon "RunRecord")) (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "balJobTally" (PWild (PList) PWild) (ETuple (ELit (LInt 0)) (ELit (LInt 0)) (ELit (LInt 0))))
(DFunDef false "balJobTally" ((PVar "cands") (PCons (PVar "r") (PVar "rs")) (PVar "runs")) (EBlock (DoLet false false (PTuple (PVar "w") (PVar "o") (PVar "u")) (EApp (EApp (EApp (EVar "balJobTally") (EVar "cands")) (EVar "rs")) (EVar "runs"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "balJobGrade") (EVar "cands")) (EVar "r")) (EVar "runs")) (arm (PCon "JobUngradeable" PWild) () (ETuple (EVar "w") (EVar "o") (EBinOp "+" (EVar "u") (ELit (LInt 1))))) (arm (PCon "JobGraded" PWild PWild (PCon "True")) () (ETuple (EBinOp "+" (EVar "w") (ELit (LInt 1))) (EVar "o") (EVar "u"))) (arm (PCon "JobGraded" PWild PWild (PCon "False")) () (ETuple (EVar "w") (EBinOp "+" (EVar "o") (ELit (LInt 1))) (EVar "u")))))))
(DTypeSig false "balJobSummary" (TyFun (TyApp (TyCon "List") (TyCon "Cand")) (TyFun (TyApp (TyCon "List") (TyCon "Row")) (TyFun (TyApp (TyCon "List") (TyCon "RunRecord")) (TyCon "String")))))
(DFunDef false "balJobSummary" ((PVar "cands") (PVar "rows") (PVar "runs")) (EBlock (DoLet false false (PTuple (PVar "w") (PVar "o") (PVar "u")) (EApp (EApp (EApp (EVar "balJobTally") (EVar "cands")) (EVar "rows")) (EVar "runs"))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  job-wall calibration (predicted rload vs Actions job duration, bar ±")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "balJobBandPct")))) (ELit (LString "%): "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "w")))) (ELit (LString " within, "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "o")))) (ELit (LString " outside, "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "u")))) (ELit (LString " not gradeable of "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "listLen") (EVar "rows"))))) (ELit (LString " rows\n"))))))
(DTypeSig false "balStabLine" (TyFun (TyApp (TyCon "List") (TyCon "Cand")) (TyFun (TyApp (TyCon "List") (TyCon "Row")) (TyFun (TyApp (TyCon "List") (TyCon "Place")) (TyFun (TyApp (TyCon "List") (TyCon "Row")) (TyCon "String"))))))
(DFunDef false "balStabLine" ((PVar "cs") (PVar "rows0") (PVar "ps") (PVar "rows")) (EMatch (EApp (EApp (EApp (EVar "balTarget") (EVar "False")) (EVar "cs")) (EVar "rows0")) (arm (PCon "Err" PWild) () (ELit (LString "  stability: the unstabilized comparison packing could not be derived\n"))) (arm (PCon "Ok" (PTuple (PVar "lps") (PVar "lrows"))) () (EApp (EVar "stringConcat") (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  stability: ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EApp (EVar "balHeldCount") (EVar "ps")) (EVar "lps"))))) (ELit (LString " of "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "listLen") (EVar "ps"))))) (ELit (LString " gates held on their committed row"))) (EBinOp "++" (EBinOp "++" (ELit (LString " (incumbent slack ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "balStabPct")))) (ELit (LString "% of a row's load)"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "; pole ")) (EApp (EVar "$core.display") (EApp (EVar "balSecs") (EApp (EVar "balPole") (EVar "rows"))))) (ELit (LString " against "))) (EApp (EVar "$core.display") (EApp (EVar "balSecs") (EApp (EVar "balPole") (EVar "lrows"))))) (ELit (LString " unstabilized"))) (EBinOp "++" (EBinOp "++" (ELit (LString " (")) (EApp (EVar "$core.display") (EApp (EVar "balDelta") (EBinOp "-" (EApp (EVar "balPole") (EVar "rows")) (EApp (EVar "balPole") (EVar "lrows")))))) (ELit (LString "),"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString " pole/floor ")) (EApp (EVar "$core.display") (EApp (EVar "balMilli") (EApp (EApp (EVar "balFactorMilli") (EVar "cs")) (EVar "rows"))))) (ELit (LString " against "))) (EApp (EVar "$core.display") (EApp (EVar "balMilli") (EApp (EApp (EVar "balFactorMilli") (EVar "cs")) (EVar "lrows"))))) (ELit (LString "\n"))))))))
(DTypeSig false "balHeldCount" (TyFun (TyApp (TyCon "List") (TyCon "Place")) (TyFun (TyApp (TyCon "List") (TyCon "Place")) (TyCon "Int"))))
(DFunDef false "balHeldCount" ((PList) PWild) (ELit (LInt 0)))
(DFunDef false "balHeldCount" ((PCons (PVar "p") (PVar "ps")) (PVar "qs")) (EIf (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "p") "pto") (EFieldAccess (EVar "p") "pfrom")) (EBinOp "/=" (EApp (EApp (EVar "balPlaceOf") (EFieldAccess (EVar "p") "pname")) (EVar "qs")) (EFieldAccess (EVar "p") "pto"))) (EBinOp "+" (ELit (LInt 1)) (EApp (EApp (EVar "balHeldCount") (EVar "ps")) (EVar "qs"))) (EIf (EVar "otherwise") (EApp (EApp (EVar "balHeldCount") (EVar "ps")) (EVar "qs")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "balMoved" (TyFun (TyApp (TyCon "List") (TyCon "Place")) (TyCon "Int")))
(DFunDef false "balMoved" ((PList)) (ELit (LInt 0)))
(DFunDef false "balMoved" ((PCons (PVar "p") (PVar "ps"))) (EIf (EBinOp "/=" (EFieldAccess (EVar "p") "pfrom") (EFieldAccess (EVar "p") "pto")) (EBinOp "+" (ELit (LInt 1)) (EApp (EVar "balMoved") (EVar "ps"))) (EIf (EVar "otherwise") (EApp (EVar "balMoved") (EVar "ps")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "balThinSamples" (TyCon "Int"))
(DFunDef false "balThinSamples" () (ELit (LInt 2)))
(DTypeSig false "balThinCount" (TyFun (TyApp (TyCon "List") (TyCon "GateCost")) (TyCon "Int")))
(DFunDef false "balThinCount" ((PList)) (ELit (LInt 0)))
(DFunDef false "balThinCount" ((PCons (PVar "c") (PVar "cs"))) (EIf (EBinOp "<" (EFieldAccess (EVar "c") "samples") (EVar "balThinSamples")) (EBinOp "+" (ELit (LInt 1)) (EApp (EVar "balThinCount") (EVar "cs"))) (EIf (EVar "otherwise") (EApp (EVar "balThinCount") (EVar "cs")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "balThinLine" (TyFun (TyApp (TyCon "List") (TyCon "GateCost")) (TyCon "String")))
(DFunDef false "balThinLine" ((PVar "base")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "balThinCount") (EVar "base"))))) (ELit (LString " of "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "listLen") (EVar "base"))))) (ELit (LString " gates are scheduled off a single sample (samples < "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "balThinSamples")))) (ELit (LString ")\n"))))
(DTypeSig false "balOosBlock" (TyFun (TyApp (TyCon "List") (TyCon "GateCost")) (TyFun (TyApp (TyCon "List") (TyCon "Cand")) (TyFun (TyApp (TyCon "List") (TyCon "RunRecord")) (TyCon "String")))))
(DFunDef false "balOosBlock" ((PVar "base") (PVar "cs") (PVar "runs")) (EBlock (DoLet false false (PVar "ids") (EApp (EApp (EVar "balRunIds") (EVar "runs")) (EListLit))) (DoLet false false (PVar "nr") (EApp (EVar "listLen") (EVar "ids"))) (DoExpr (EIf (EBinOp "<" (EVar "nr") (ELit (LInt 2))) (EBinOp "++" (EBinOp "++" (ELit (LString "  out-of-sample error of the packing statistic: not derivable (")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "nr")))) (ELit (LString " recorded run(s); predicting one run from the others needs at least two)\n"))) (EBlock (DoLet false false (PVar "vs") (EApp (EApp (EApp (EVar "balOosVecs") (EVar "base")) (EVar "cs")) (EVar "ids"))) (DoLet false false (PVar "ne") (EApp (EVar "listLen") (EVar "vs"))) (DoExpr (EIf (EBinOp "==" (EVar "ne") (ELit (LInt 0))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  out-of-sample error of the packing statistic: not derivable — ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EApp (EVar "balAttrKnown") (EVar "base")) (EVar "cs"))))) (ELit (LString " of "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EApp (EVar "balAttrTotal") (EVar "base")) (EVar "cs"))))) (ELit (LString " retained samples carry run attribution, and no schedulable gate carries an exactly attributed sample from each of the "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "nr")))) (ELit (LString " recorded runs\n"))) (EApp (EVar "stringConcat") (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  out-of-sample error of the packing statistic (leave-one-run-out over the ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "nr")))) (ELit (LString " runs in runs[], across the "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "ne")))) (ELit (LString " of "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "listLen") (EVar "cs"))))) (ELit (LString " schedulable gates carrying a run-attributed sample from every run):\n"))) (EApp (EVar "joinNl") (EApp (EApp (EApp (EApp (EVar "balOosFolds") (EVar "vs")) (EVar "ids")) (ELit (LInt 0))) (EVar "nr"))) (ELit (LString "\n")) (EApp (EApp (EVar "balOosSummary") (EVar "vs")) (EVar "nr")) (EApp (EVar "balOosDriftLine") (EVar "base")))))))))))
(DTypeSig false "balOosFolds" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Int"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "balOosFolds" ((PVar "vs") (PVar "ids") (PVar "i") (PVar "nr")) (EIf (EBinOp ">=" (EVar "i") (EVar "nr")) (EListLit) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "p") (EApp (EApp (EVar "balOosPred") (EVar "vs")) (EVar "i"))) (DoLet false false (PVar "a") (EApp (EApp (EVar "balOosAct") (EVar "vs")) (EVar "i"))) (DoExpr (EBinOp "::" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "    run ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "balPadR") (ELit (LInt 13))) (EApp (EApp (EVar "balNthStr") (EVar "i")) (EVar "ids"))))) (ELit (LString " predicted "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "balPadL") (ELit (LInt 9))) (EApp (EVar "balSecs") (EVar "p"))))) (ELit (LString "   actual "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "balPadL") (ELit (LInt 9))) (EApp (EVar "balSecs") (EVar "a"))))) (ELit (LString "   "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "balPadL") (ELit (LInt 7))) (EApp (EApp (EVar "balPct1") (EBinOp "-" (EVar "p") (EVar "a"))) (EVar "a"))))) (ELit (LString ""))) (EApp (EApp (EApp (EApp (EVar "balOosFolds") (EVar "vs")) (EVar "ids")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "nr"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "balOosSummary" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Int"))) (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "balOosSummary" ((PVar "vs") (PVar "nr")) (EBlock (DoLet false false (PVar "p") (EApp (EApp (EApp (EVar "balOosPredAll") (EVar "vs")) (ELit (LInt 0))) (EVar "nr"))) (DoLet false false (PVar "a") (EApp (EApp (EApp (EVar "balOosActAll") (EVar "vs")) (ELit (LInt 0))) (EVar "nr"))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "    mean |error| ")) (EApp (EVar "$core.display") (EApp (EVar "balTenth") (EBinOp "/" (EApp (EApp (EApp (EApp (EVar "balOosAbsPm") (EVar "vs")) (ELit (LInt 0))) (EVar "nr")) (ELit (LInt 0))) (EVar "nr"))))) (ELit (LString "   systematic bias "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "balPct1") (EBinOp "-" (EVar "p") (EVar "a"))) (EVar "a")))) (ELit (LString " (the median is the low-side robust choice — see gate_cost.packStat)\n"))))))
(DTypeSig false "balOosDriftLine" (TyFun (TyApp (TyCon "List") (TyCon "GateCost")) (TyCon "String")))
(DFunDef false "balOosDriftLine" ((PVar "base")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "balStatDrift") (EVar "base"))) (DoExpr (EIf (EBinOp "==" (EVar "n") (ELit (LInt 0))) (ELit (LString "")) (EBinOp "++" (EBinOp "++" (ELit (LString "    WARNING: ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString " baseline row(s) carry a medianMs that the packing statistic does not reproduce — the ingester and gate_cost.packStat have drifted; re-ingest before trusting a placement\n")))))))
(DTypeSig false "balStatDrift" (TyFun (TyApp (TyCon "List") (TyCon "GateCost")) (TyCon "Int")))
(DFunDef false "balStatDrift" ((PList)) (ELit (LInt 0)))
(DFunDef false "balStatDrift" ((PCons (PVar "c") (PVar "cs"))) (EIf (EBinOp "==" (EApp (EVar "packStat") (EFieldAccess (EVar "c") "ms")) (EFieldAccess (EVar "c") "medianMs")) (EApp (EVar "balStatDrift") (EVar "cs")) (EIf (EVar "otherwise") (EBinOp "+" (ELit (LInt 1)) (EApp (EVar "balStatDrift") (EVar "cs"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "balOosVecs" (TyFun (TyApp (TyCon "List") (TyCon "GateCost")) (TyFun (TyApp (TyCon "List") (TyCon "Cand")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Int")))))))
(DFunDef false "balOosVecs" (PWild (PList) PWild) (EListLit))
(DFunDef false "balOosVecs" ((PVar "base") (PCons (PVar "c") (PVar "cs")) (PVar "ids")) (EMatch (EApp (EApp (EVar "costRowOf") (EFieldAccess (EVar "c") "crun")) (EVar "base")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "balOosVecs") (EVar "base")) (EVar "cs")) (EVar "ids"))) (arm (PCon "Some" (PVar "g")) () (EMatch (EApp (EApp (EVar "balOosVecFor") (EVar "g")) (EVar "ids")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "balOosVecs") (EVar "base")) (EVar "cs")) (EVar "ids"))) (arm (PCon "Some" (PVar "v")) () (EBinOp "::" (EVar "v") (EApp (EApp (EApp (EVar "balOosVecs") (EVar "base")) (EVar "cs")) (EVar "ids"))))))))
(DTypeSig false "balOosVecFor" (TyFun (TyCon "GateCost") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Int"))))))
(DFunDef false "balOosVecFor" (PWild (PList)) (EApp (EVar "Some") (EListLit)))
(DFunDef false "balOosVecFor" ((PVar "g") (PCons (PVar "r") (PVar "rs"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "balSampleForRun") (EVar "r")) (EFieldAccess (EVar "g") "ms")) (EFieldAccess (EVar "g") "sampleRuns")) (EVar "None"))) (ELam ((PVar "v")) (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "::" (EVar "v") (EVar "$sec$s")))) (EApp (EApp (EVar "balOosVecFor") (EVar "g")) (EVar "rs"))))))
(DTypeSig false "balSampleForRun" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyApp (TyCon "Option") (TyCon "Int")))))))
(DFunDef false "balSampleForRun" (PWild (PList) PWild (PVar "acc")) (EVar "acc"))
(DFunDef false "balSampleForRun" (PWild PWild (PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "balSampleForRun" ((PVar "r") (PCons (PVar "m") (PVar "ms")) (PCons (PVar "s") (PVar "ss")) (PVar "acc")) (EIf (EBinOp "/=" (EVar "s") (EVar "r")) (EApp (EApp (EApp (EApp (EVar "balSampleForRun") (EVar "r")) (EVar "ms")) (EVar "ss")) (EVar "acc")) (EIf (EVar "otherwise") (EMatch (EVar "acc") (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "balSampleForRun") (EVar "r")) (EVar "ms")) (EVar "ss")) (EApp (EVar "Some") (EVar "m")))) (arm (PCon "Some" PWild) () (EVar "None"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "balAttrKnown" (TyFun (TyApp (TyCon "List") (TyCon "GateCost")) (TyFun (TyApp (TyCon "List") (TyCon "Cand")) (TyCon "Int"))))
(DFunDef false "balAttrKnown" (PWild (PList)) (ELit (LInt 0)))
(DFunDef false "balAttrKnown" ((PVar "base") (PCons (PVar "c") (PVar "cs"))) (EMatch (EApp (EApp (EVar "costRowOf") (EFieldAccess (EVar "c") "crun")) (EVar "base")) (arm (PCon "None") () (EApp (EApp (EVar "balAttrKnown") (EVar "base")) (EVar "cs"))) (arm (PCon "Some" (PVar "g")) () (EBinOp "+" (EApp (EVar "balCountAttr") (EFieldAccess (EVar "g") "sampleRuns")) (EApp (EApp (EVar "balAttrKnown") (EVar "base")) (EVar "cs"))))))
(DTypeSig false "balCountAttr" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Int")))
(DFunDef false "balCountAttr" ((PList)) (ELit (LInt 0)))
(DFunDef false "balCountAttr" ((PCons (PVar "s") (PVar "ss"))) (EIf (EBinOp "==" (EVar "s") (ELit (LString ""))) (EApp (EVar "balCountAttr") (EVar "ss")) (EIf (EVar "otherwise") (EBinOp "+" (ELit (LInt 1)) (EApp (EVar "balCountAttr") (EVar "ss"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "balAttrTotal" (TyFun (TyApp (TyCon "List") (TyCon "GateCost")) (TyFun (TyApp (TyCon "List") (TyCon "Cand")) (TyCon "Int"))))
(DFunDef false "balAttrTotal" (PWild (PList)) (ELit (LInt 0)))
(DFunDef false "balAttrTotal" ((PVar "base") (PCons (PVar "c") (PVar "cs"))) (EMatch (EApp (EApp (EVar "costRowOf") (EFieldAccess (EVar "c") "crun")) (EVar "base")) (arm (PCon "None") () (EApp (EApp (EVar "balAttrTotal") (EVar "base")) (EVar "cs"))) (arm (PCon "Some" (PVar "g")) () (EBinOp "+" (EApp (EVar "listLen") (EFieldAccess (EVar "g") "ms")) (EApp (EApp (EVar "balAttrTotal") (EVar "base")) (EVar "cs"))))))
(DTypeSig false "balOosPred" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Int"))) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "balOosPred" ((PList) PWild) (ELit (LInt 0)))
(DFunDef false "balOosPred" ((PCons (PVar "v") (PVar "vs")) (PVar "i")) (EBinOp "+" (EApp (EVar "packStat") (EApp (EApp (EVar "balDropNth") (EVar "i")) (EVar "v"))) (EApp (EApp (EVar "balOosPred") (EVar "vs")) (EVar "i"))))
(DTypeSig false "balOosAct" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Int"))) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "balOosAct" ((PList) PWild) (ELit (LInt 0)))
(DFunDef false "balOosAct" ((PCons (PVar "v") (PVar "vs")) (PVar "i")) (EBinOp "+" (EApp (EApp (EVar "balNth") (EVar "i")) (EVar "v")) (EApp (EApp (EVar "balOosAct") (EVar "vs")) (EVar "i"))))
(DTypeSig false "balOosPredAll" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Int"))) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "balOosPredAll" ((PVar "vs") (PVar "i0") (PVar "nr")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "nr")) (ELit (LInt 0)) (EIf (EVar "otherwise") (EBinOp "+" (EApp (EApp (EVar "balOosPred") (EVar "vs")) (EVar "i")) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig false "balOosActAll" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Int"))) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "balOosActAll" ((PVar "vs") (PVar "i0") (PVar "nr")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "nr")) (ELit (LInt 0)) (EIf (EVar "otherwise") (EBinOp "+" (EApp (EApp (EVar "balOosAct") (EVar "vs")) (EVar "i")) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig false "balOosAbsPm" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Int"))) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "balOosAbsPm" ((PVar "vs") (PVar "i0") (PVar "nr") (PVar "acc0")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "acc")) (EIf (EBinOp ">=" (EVar "i") (EVar "nr")) (EVar "acc") (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "p") (EApp (EApp (EVar "balOosPred") (EVar "vs")) (EVar "i"))) (DoLet false false (PVar "a") (EApp (EApp (EVar "balOosAct") (EVar "vs")) (EVar "i"))) (DoLet false false (PVar "d") (EIf (EBinOp ">=" (EVar "p") (EVar "a")) (EBinOp "-" (EVar "p") (EVar "a")) (EBinOp "-" (EVar "a") (EVar "p")))) (DoExpr (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "+" (EVar "acc") (EIf (EBinOp ">" (EVar "a") (ELit (LInt 0))) (EBinOp "/" (EBinOp "*" (EVar "d") (ELit (LInt 1000))) (EVar "a")) (ELit (LInt 0))))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EApp (EVar "go") (EVar "i0")) (EVar "acc0"))))
(DTypeSig false "balDropNth" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "balDropNth" (PWild (PList)) (EListLit))
(DFunDef false "balDropNth" ((PVar "i") (PCons (PVar "x") (PVar "xs"))) (EIf (EBinOp "<=" (EVar "i") (ELit (LInt 0))) (EVar "xs") (EIf (EVar "otherwise") (EBinOp "::" (EVar "x") (EApp (EApp (EVar "balDropNth") (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EVar "xs"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "balRunIds" (TyFun (TyApp (TyCon "List") (TyCon "RunRecord")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "balRunIds" ((PVar "runs") (PVar "acc")) (EApp (EApp (EApp (EVar "balRunIdsGo") (EVar "runs")) (EVar "acc")) (EApp (EVar "S.fromList") (EVar "acc"))))
(DTypeSig false "balRunIdsGo" (TyFun (TyApp (TyCon "List") (TyCon "RunRecord")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "S.Set") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "balRunIdsGo" ((PList) (PVar "acc") PWild) (EApp (EApp (EVar "balRevStrs") (EVar "acc")) (EListLit)))
(DFunDef false "balRunIdsGo" ((PCons (PVar "r") (PVar "rs")) (PVar "acc") (PVar "seen")) (EIf (EApp (EApp (EVar "S.has") (EFieldAccess (EVar "r") "runId")) (EVar "seen")) (EApp (EApp (EApp (EVar "balRunIdsGo") (EVar "rs")) (EVar "acc")) (EVar "seen")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "balRunIdsGo") (EVar "rs")) (EBinOp "::" (EFieldAccess (EVar "r") "runId") (EVar "acc"))) (EApp (EApp (EVar "S.insert") (EFieldAccess (EVar "r") "runId")) (EVar "seen"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "balRevStrs" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "balRevStrs" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "balRevStrs" ((PCons (PVar "x") (PVar "xs")) (PVar "acc")) (EApp (EApp (EVar "balRevStrs") (EVar "xs")) (EBinOp "::" (EVar "x") (EVar "acc"))))
(DTypeSig false "balNthStr" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))))
(DFunDef false "balNthStr" (PWild (PList)) (ELit (LString "")))
(DFunDef false "balNthStr" ((PVar "i") (PCons (PVar "x") (PVar "xs"))) (EIf (EBinOp "<=" (EVar "i") (ELit (LInt 0))) (EVar "x") (EIf (EVar "otherwise") (EApp (EApp (EVar "balNthStr") (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EVar "xs")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "balExemptNames" (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "balExemptNames" ((PList)) (EListLit))
(DFunDef false "balExemptNames" ((PCons (PVar "g") (PVar "gs"))) (EIf (EBinOp "==" (EFieldAccess (EVar "g") "shard") (EVar "balOtherJob")) (EBinOp "::" (EFieldAccess (EVar "g") "name") (EApp (EVar "balExemptNames") (EVar "gs"))) (EIf (EVar "otherwise") (EApp (EVar "balExemptNames") (EVar "gs")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "balCoverage" (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyCon "String")))
(DFunDef false "balCoverage" ((PVar "gates")) (EBlock (DoLet false false (PVar "ex") (EApp (EVar "balExemptNames") (EVar "gates"))) (DoLet false false (PVar "n") (EApp (EVar "listLen") (EVar "gates"))) (DoLet false false (PVar "e") (EApp (EVar "listLen") (EVar "ex"))) (DoLet false false (PVar "headLine") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  coverage: ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString " registry gates = "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EBinOp "-" (EVar "n") (EVar "e"))))) (ELit (LString " governed by the packing above + "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "e")))) (ELit (LString " exempt (shard = \""))) (EApp (EVar "$core.display") (EVar "balOtherJob"))) (ELit (LString "\")\n")))) (DoExpr (EIf (EBinOp "==" (EVar "e") (ELit (LInt 0))) (EVar "headLine") (EApp (EVar "stringConcat") (EListLit (EVar "headLine") (ELit (LString "  an exempt gate is scheduled by a hand-written ci.yml job block by literal\n")) (ELit (LString "  path, not through test/run_gates.sh — the only caller that exports\n")) (ELit (LString "  GATE_TIMING_JSON — so no cost sample reaches test/gate_cost_baseline.json\n")) (ELit (LString "  for it, and the packer skips the sentinel whether or not a cost exists.\n")) (ELit (LString "  Its wall clock is OUTSIDE the pole/floor above, which is the `gates`\n")) (ELit (LString "  matrix alone.  Ungoverned by this budget, by name:\n")) (EApp (EVar "joinNl") (EApp (EVar "balIndent") (EVar "ex"))) (ELit (LString "\n"))))))))
(DTypeSig false "balReport" (TyFun (TyCon "String") (TyFun (TyCon "Setup") (TyFun (TyApp (TyCon "List") (TyCon "Cand")) (TyFun (TyApp (TyCon "List") (TyCon "Row")) (TyFun (TyApp (TyCon "List") (TyCon "Place")) (TyFun (TyApp (TyCon "List") (TyCon "RunRecord")) (TyCon "String"))))))))
(DFunDef false "balReport" ((PVar "label") (PVar "s") (PVar "cs") (PVar "rs") (PVar "ps") (PVar "runs")) (EApp (EVar "stringConcat") (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "label"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "listLen") (EVar "cs"))))) (ELit (LString " schedulable gates over "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "listLen") (EVar "rs"))))) (ELit (LString " rows\n"))) (EIf (EFieldAccess (EVar "s") "modelled") (ELit (LString "  predicted row JOB wall clock (fixed setup + Wasm oracle + makespan of the row's oracle builds + makespan of the per-gate baseline medians over the row's recorded workers; * = borrowed/defaulted worker count):\n")) (ELit (LString "  predicted row wall clock (makespan of the per-gate baseline medians over the row's recorded workers; * = borrowed/defaulted worker count):\n"))) (EApp (EVar "joinNl") (EApp (EApp (EVar "balRowLines") (EVar "rs")) (EVar "runs"))) (ELit (LString "\n")) (EApp (EApp (EVar "balSetupLines") (EVar "s")) (EBinOp "/=" (EApp (EVar "balLateLine") (EVar "rs")) (ELit (LString "")))) (EApp (EVar "balLateLine") (EVar "rs")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  pole ")) (EApp (EVar "$core.display") (EApp (EVar "balSecs") (EApp (EVar "balPole") (EVar "rs"))))) (ELit (LString " ("))) (EApp (EVar "$core.display") (EApp (EVar "balPoleRow") (EVar "rs")))) (ELit (LString ")   median "))) (EApp (EVar "$core.display") (EApp (EVar "balSecs") (EApp (EVar "balMedian") (EVar "rs"))))) (ELit (LString "   floor "))) (EApp (EVar "$core.display") (EApp (EVar "balSecs") (EApp (EApp (EVar "balFloor") (EVar "cs")) (EVar "rs"))))) (ELit (LString "   pole/floor "))) (EApp (EVar "$core.display") (EApp (EVar "balMilli") (EApp (EApp (EVar "balFactorMilli") (EVar "cs")) (EVar "rs"))))) (ELit (LString "\n"))) (EApp (EApp (EVar "balFloorLine") (EVar "cs")) (EVar "rs")) (EBinOp "++" (EBinOp "++" (ELit (LString "  gates whose row changes: ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "balMoved") (EVar "ps"))))) (ELit (LString "\n"))))))
(DTypeSig false "balCurrentLegal" (TyFun (TyApp (TyCon "List") (TyCon "Cand")) (TyFun (TyApp (TyCon "List") (TyCon "Row")) (TyCon "Bool"))))
(DFunDef false "balCurrentLegal" ((PList) PWild) (EVar "True"))
(DFunDef false "balCurrentLegal" ((PCons (PVar "c") (PVar "cs")) (PVar "rs")) (EIf (EBinOp "&&" (EFieldAccess (EVar "c") "needsWasm") (EApp (EVar "not") (EApp (EApp (EVar "balRowIsWasm") (EFieldAccess (EVar "c") "curRow")) (EVar "rs")))) (EVar "False") (EIf (EBinOp "&&" (EFieldAccess (EVar "c") "needsOracleJob") (EApp (EVar "not") (EApp (EApp (EVar "balRowHasOracle") (EFieldAccess (EVar "c") "curRow")) (EVar "rs")))) (EVar "False") (EIf (EVar "otherwise") (EApp (EApp (EVar "balCurrentLegal") (EVar "cs")) (EVar "rs")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "balBandNote" (TyFun (TyCon "Bool") (TyFun (TyCon "Bool") (TyFun (TyCon "Bool") (TyCon "String")))))
(DFunDef false "balBandNote" ((PCon "True") PWild PWild) (ELit (LString " — OVERRIDDEN (illegal assignment)")))
(DFunDef false "balBandNote" (PWild (PCon "True") PWild) (ELit (LString " — TAKEN")))
(DFunDef false "balBandNote" (PWild PWild (PCon "True")) (ELit (LString " — OVERRIDDEN (the committed assignment is not the derived one)")))
(DFunDef false "balBandNote" (PWild PWild PWild) (ELit (LString " — not reached (the committed assignment already IS the derived one)")))
(DTypeSig false "balFirstMove" (TyFun (TyApp (TyCon "List") (TyCon "Place")) (TyApp (TyCon "Option") (TyCon "Place"))))
(DFunDef false "balFirstMove" ((PList)) (EVar "None"))
(DFunDef false "balFirstMove" ((PCons (PVar "p") (PVar "ps"))) (EIf (EBinOp "/=" (EFieldAccess (EVar "p") "pfrom") (EFieldAccess (EVar "p") "pto")) (EApp (EVar "Some") (EVar "p")) (EIf (EVar "otherwise") (EApp (EVar "balFirstMove") (EVar "ps")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "balMoveLine" (TyFun (TyApp (TyCon "List") (TyCon "Place")) (TyCon "String")))
(DFunDef false "balMoveLine" ((PVar "ps")) (EMatch (EApp (EVar "balFirstMove") (EVar "ps")) (arm (PCon "None") () (ELit (LString ""))) (arm (PCon "Some" (PVar "p")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  first divergence: '")) (EApp (EVar "$core.display") (EFieldAccess (EVar "p") "pname"))) (ELit (LString "' is committed on row '"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "p") "pfrom"))) (ELit (LString "' but derives to '"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "p") "pto"))) (ELit (LString "'.\n"))))))
(DTypeSig false "balEnforce" (TyFun (TyApp (TyCon "List") (TyCon "Cand")) (TyFun (TyApp (TyCon "List") (TyCon "Row")) (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "balEnforce" ((PVar "cs") (PVar "rs")) (EIf (EBinOp "<=" (EApp (EApp (EVar "balFactorMilli") (EVar "cs")) (EVar "rs")) (EVar "balTargetMilli")) (EVar "None") (EIf (EApp (EApp (EVar "balFloorIsGate") (EVar "cs")) (EVar "rs")) (EApp (EVar "Some") (EApp (EVar "stringConcat") (EListLit (ELit (LString "medaka gate balance: the emitted assignment misses the pole/floor budget of ")) (EApp (EVar "balMilli") (EVar "balTargetMilli")) (ELit (LString " (it is ")) (EApp (EVar "balMilli") (EApp (EApp (EVar "balFactorMilli") (EVar "cs")) (EVar "rs"))) (ELit (LString ").\n")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  The floor is '")) (EApp (EVar "$core.display") (EFieldAccess (EApp (EVar "balMaxCand") (EVar "cs")) "cname"))) (ELit (LString "' alone, at "))) (EApp (EVar "$core.display") (EApp (EVar "balSecs") (EApp (EVar "balFloorGateMs") (EVar "cs"))))) (ELit (LString ", against a pole of "))) (EApp (EVar "$core.display") (EApp (EVar "balSecs") (EApp (EVar "balPole") (EVar "rs"))))) (ELit (LString ".\n"))) (ELit (LString "  Gates are indivisible, so the pole can never go below the most expensive\n")) (ELit (LString "  gate, and the rest of this gap is what would not fit around it.  This is\n")) (ELit (LString "  a gate that has to get FASTER (or be split); repacking cannot move the\n")) (ELit (LString "  floor while it stands.\n"))))) (EIf (EVar "otherwise") (EApp (EVar "Some") (EApp (EVar "stringConcat") (EListLit (ELit (LString "medaka gate balance: the emitted assignment misses the pole/floor budget of ")) (EApp (EVar "balMilli") (EVar "balTargetMilli")) (ELit (LString " (it is ")) (EApp (EVar "balMilli") (EApp (EApp (EVar "balFactorMilli") (EVar "cs")) (EVar "rs"))) (ELit (LString ").\n")) (EBinOp "++" (EBinOp "++" (ELit (LString "  No single gate explains it — the floor is ")) (EApp (EVar "$core.display") (EApp (EVar "balSecs") (EApp (EApp (EVar "balFloor") (EVar "cs")) (EVar "rs"))))) (ELit (LString " and no gate costs that\n"))) (ELit (LString "  much — so this is the packing: rows within budget exist and the heuristic\n")) (ELit (LString "  did not find them.\n"))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "balShardValues" (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyFun (TyApp (TyCon "List") (TyCon "Place")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "balShardValues" ((PList) PWild) (EListLit))
(DFunDef false "balShardValues" ((PCons (PVar "g") (PVar "gs")) (PVar "ps")) (EIf (EBinOp "==" (EFieldAccess (EVar "g") "shard") (EVar "balOtherJob")) (EBinOp "::" (EVar "balOtherJob") (EApp (EApp (EVar "balShardValues") (EVar "gs")) (EVar "ps"))) (EIf (EVar "otherwise") (EBinOp "::" (EApp (EApp (EVar "balPlaceOf") (EFieldAccess (EVar "g") "name")) (EVar "ps")) (EApp (EApp (EVar "balShardValues") (EVar "gs")) (EVar "ps"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "balPlaceOf" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Place")) (TyCon "String"))))
(DFunDef false "balPlaceOf" ((PVar "n") (PList)) (EVar "n"))
(DFunDef false "balPlaceOf" ((PVar "n") (PCons (PVar "p") (PVar "ps"))) (EIf (EBinOp "==" (EFieldAccess (EVar "p") "pname") (EVar "n")) (EFieldAccess (EVar "p") "pto") (EIf (EVar "otherwise") (EApp (EApp (EVar "balPlaceOf") (EVar "n")) (EVar "ps")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "balSplice" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "balSplice" ((PVar "vals") (PVar "src")) (EApp (EApp (EApp (EApp (EVar "balSpliceGo") (EVar "vals")) (EVar "src")) (EVar "False")) (EListLit)))
(DTypeSig false "balSpliceGo" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "balSpliceGo" ((PList) (PList) PWild (PVar "acc")) (EApp (EVar "Ok") (EApp (EVar "reverseL") (EVar "acc"))))
(DFunDef false "balSpliceGo" ((PVar "vs") (PList) PWild PWild) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate balance: test/gates.toml has fewer [[gate]] shard lines than entries (")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "listLen") (EVar "vs"))))) (ELit (LString " unplaced)")))))
(DFunDef false "balSpliceGo" ((PVar "vs") (PCons (PVar "l") (PVar "ls")) (PVar "inGate") (PVar "acc")) (EIf (EBinOp "==" (EVar "l") (ELit (LString "[[gate]]"))) (EApp (EApp (EApp (EApp (EVar "balSpliceGo") (EVar "vs")) (EVar "ls")) (EVar "True")) (EBinOp "::" (EVar "l") (EVar "acc"))) (EIf (EBinOp "==" (EVar "l") (ELit (LString "[[shard]]"))) (EApp (EApp (EApp (EApp (EVar "balSpliceGo") (EVar "vs")) (EVar "ls")) (EVar "False")) (EBinOp "::" (EVar "l") (EVar "acc"))) (EIf (EBinOp "&&" (EVar "inGate") (EApp (EApp (EVar "startsWith") (ELit (LString "shard = \""))) (EVar "l"))) (EMatch (EVar "vs") (arm (PList) () (EApp (EVar "Err") (ELit (LString "medaka gate balance: test/gates.toml has more [[gate]] shard lines than entries")))) (arm (PCons (PVar "v") (PVar "rest")) () (EApp (EApp (EApp (EApp (EVar "balSpliceGo") (EVar "rest")) (EVar "ls")) (EVar "inGate")) (EBinOp "::" (EBinOp "++" (EBinOp "++" (ELit (LString "shard = \"")) (EApp (EVar "$core.display") (EVar "v"))) (ELit (LString "\""))) (EVar "acc"))))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EVar "balSpliceGo") (EVar "vs")) (EVar "ls")) (EVar "inGate")) (EBinOp "::" (EVar "l") (EVar "acc"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig true "balNewText" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "String") (TyCon "String"))))))))))
(DFunDef false "balNewText" ((PVar "regPath") (PVar "regSrc") (PVar "baseSrc") (PVar "gateOrcs") (PVar "entries") (PVar "multicall")) (EMatch (EApp (EVar "parseRegistry") (EVar "regSrc")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate balance: ")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "gates")) () (EMatch (EApp (EVar "parseShards") (EVar "regSrc")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate balance: ")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "shs")) () (EMatch (EApp (EVar "parseCostBaseline") (EVar "baseSrc")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate balance: ")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "base")) () (EMatch (EApp (EVar "parseCostRuns") (EVar "baseSrc")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate balance: ")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "runsRead")) () (EMatch (EApp (EApp (EApp (EApp (EVar "balSetupOf") (EVar "baseSrc")) (EVar "gateOrcs")) (EVar "entries")) (EVar "multicall")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate balance: ")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "setup")) () (EMatch (EApp (EApp (EVar "balUnknownRows") (EVar "shs")) (EVar "gates")) (arm (PCons (PVar "b") (PVar "bs")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate balance: ")) (EApp (EVar "$core.display") (EVar "regPath"))) (ELit (LString ": gate(s) name a shard with no [[shard]] row: "))) (EApp (EVar "$core.display") (EApp (EVar "joinSpace") (EBinOp "::" (EVar "b") (EVar "bs"))))) (ELit (LString ""))))) (arm (PList) () (EMatch (EApp (EApp (EVar "balUncosted") (EVar "base")) (EVar "gates")) (arm (PCons (PVar "u") (PVar "us")) () (EApp (EVar "Err") (EApp (EVar "stringConcat") (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate balance: ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "listLen") (EBinOp "::" (EVar "u") (EVar "us")))))) (ELit (LString " schedulable gate(s) have no row in the cost baseline:\n"))) (EApp (EVar "joinNl") (EApp (EVar "balIndent") (EBinOp "::" (EVar "u") (EVar "us")))) (ELit (LString "\n  Refusing to pack: a missing cost is not a cheap gate, it is an\n")) (ELit (LString "  unknown one, and treating it as 0 would pile it onto the lightest row.\n")) (ELit (LString "  Re-ingest the baseline (test/gate_cost_ingest.sh) or fix the gate's `run`.\n")))))) (arm (PList) () (EMatch (EApp (EApp (EVar "balPinErrors") (EVar "gates")) (EVar "shs")) (arm (PCons (PVar "e") (PVar "es")) () (EApp (EVar "Err") (EApp (EVar "stringConcat") (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate balance: ")) (EApp (EVar "$core.display") (EVar "regPath"))) (ELit (LString ": a closed row's membership does not match its declared `pinned_gates`:\n"))) (EApp (EVar "joinNl") (EApp (EVar "balIndent") (EBinOp "::" (EVar "e") (EVar "es")))) (ELit (LString "\n  A `full_cores` row is CLOSED: the packer moves nothing onto it and\n")) (ELit (LString "  nothing off it, so its members are the one `shard` value no cost\n")) (ELit (LString "  measurement derives.  They are DECLARED in that [[shard]] row's\n")) (ELit (LString "  `pinned_gates` and checked against the registry in both directions,\n")) (ELit (LString "  so a hand-moved `shard` cannot be adopted as the new pin.\n")) (ELit (LString "  Repair the gate's `shard`; change `pinned_gates` only when the row's\n")) (ELit (LString "  membership is genuinely meant to differ, and say why in its rationale\n")) (ELit (LString "  file (docs/ops/GATE-REGISTRY-DESIGN.md §2).\n")))))) (arm (PList) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "balCompute") (EVar "regPath")) (EVar "setup")) (EVar "gates")) (EVar "shs")) (EVar "base")) (EVar "runsRead")) (EVar "regSrc")))))))))))))))))))
(DTypeSig false "balIndent" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "balIndent" ((PList)) (EListLit))
(DFunDef false "balIndent" ((PCons (PVar "x") (PVar "xs"))) (EBinOp "::" (EBinOp "++" (EBinOp "++" (ELit (LString "    ")) (EApp (EVar "$core.display") (EVar "x"))) (ELit (LString ""))) (EApp (EVar "balIndent") (EVar "xs"))))
(DTypeSig false "balSetupOf" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Setup")))))))
(DFunDef false "balSetupOf" ((PVar "baseSrc") (PVar "gateOrcs") (PVar "entries") (PVar "multicall")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "parseOracleCosts") (EVar "baseSrc"))) (ELam ((PVar "ocs")) (EApp (EApp (EApp (EApp (EVar "balSetup") (EVar "ocs")) (EVar "gateOrcs")) (EVar "entries")) (EVar "multicall")))))
(DTypeSig false "balCompute" (TyFun (TyCon "String") (TyFun (TyCon "Setup") (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyFun (TyApp (TyCon "List") (TyCon "Shard")) (TyFun (TyApp (TyCon "List") (TyCon "GateCost")) (TyFun (TyApp (TyCon "List") (TyCon "RunRecord")) (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "String") (TyCon "String")))))))))))
(DFunDef false "balCompute" ((PVar "regPath") (PVar "setup") (PVar "gates") (PVar "shs") (PVar "base") (PVar "runs") (PVar "regSrc")) (EBlock (DoLet false false (PVar "wait") (EApp (EApp (EVar "balWaitMs") (EVar "setup")) (EVar "shs"))) (DoLet false false (PVar "cs") (EApp (EApp (EApp (EApp (EVar "balCands") (EVar "setup")) (EVar "wait")) (EVar "base")) (EVar "gates"))) (DoLet false false (PVar "rows0") (EApp (EApp (EApp (EApp (EVar "balRows") (EFieldAccess (EVar "setup") "price")) (EVar "wait")) (EVar "runs")) (EVar "shs"))) (DoLet false false (PTuple PWild (PVar "curRows")) (EApp (EApp (EVar "balCurrent") (EApp (EVar "balSortCands") (EVar "cs"))) (EVar "rows0"))) (DoExpr (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "balTarget") (EVar "True")) (EVar "cs")) (EVar "rows0"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "ps") (PVar "rows")) () (ELet false (PVar "illegal") (EApp (EVar "not") (EApp (EApp (EVar "balCurrentLegal") (EVar "cs")) (EVar "curRows"))) (ELet false (PVar "gains") (EBinOp "<" (EBinOp "*" (EApp (EVar "balPole") (EVar "rows")) (ELit (LInt 100))) (EBinOp "*" (EApp (EVar "balPole") (EVar "curRows")) (EBinOp "-" (ELit (LInt 100)) (EVar "balMarginPct")))) (ELet false (PVar "moved") (EBinOp ">" (EApp (EVar "balMoved") (EVar "ps")) (ELit (LInt 0))) (ELet false (PVar "label") (EIf (EVar "illegal") (ELit (LString "rebalanced (the committed assignment ran a gate on a row lacking its toolchain or its oracles)")) (EIf (EVar "moved") (ELit (LString "rebalanced")) (ELit (LString "unchanged (the committed assignment is already the derived one)")))) (ELet false (PVar "head") (EApp (EVar "stringConcat") (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate balance: ")) (EApp (EVar "$core.display") (EVar "regPath"))) (ELit (LString "\n"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "balReport") (EVar "label")) (EVar "setup")) (EVar "cs")) (EVar "rows")) (EVar "ps")) (EVar "runs")) (EApp (EVar "balCoverage") (EVar "gates")) (EApp (EVar "balThinLine") (EVar "base")) (EApp (EApp (EApp (EVar "balOosBlock") (EVar "base")) (EVar "cs")) (EVar "runs")) (EApp (EApp (EApp (EApp (EVar "balStabLine") (EVar "cs")) (EVar "rows0")) (EVar "ps")) (EVar "rows")) (EBinOp "++" (EBinOp "++" (ELit (LString "  hysteresis: a move needs a pole gain of more than ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "balMarginPct")))) (ELit (LString "%"))) (EApp (EApp (EApp (EVar "balBandNote") (EVar "illegal")) (EVar "gains")) (EVar "moved")) (EBinOp "++" (EBinOp "++" (ELit (LString "\n  budget pole/floor ")) (EApp (EVar "$core.display") (EApp (EVar "balMilli") (EVar "balTargetMilli")))) (ELit (LString ""))) (EIf (EBinOp "<=" (EApp (EApp (EVar "balFactorMilli") (EVar "cs")) (EVar "rows")) (EVar "balTargetMilli")) (ELit (LString " — MET\n")) (ELit (LString " — MISSED\n"))) (EApp (EVar "balMoveLine") (EVar "ps")) (ELit (LString "  calibration — last recorded CI wall clock vs this model's prediction for the COMMITTED assignment:\n")) (EIf (EFieldAccess (EVar "setup") "modelled") (ELit (LString "  (recorded and predicted are the GATE wall, rowElapsedMs; the job-wall line under each row grades the predicted job wall against jobWallMs, the Actions job duration)\n")) (ELit (LString ""))) (EApp (EVar "joinNl") (EApp (EApp (EApp (EVar "balCalibLines") (EVar "cs")) (EVar "curRows")) (EVar "runs"))) (ELit (LString "\n")) (EApp (EApp (EApp (EVar "balJobSummary") (EVar "cs")) (EVar "curRows")) (EVar "runs")))) (EMatch (EApp (EApp (EVar "balEnforce") (EVar "cs")) (EVar "rows")) (arm (PCon "Some" (PVar "m")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "head"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString ""))))) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "balSplice") (EApp (EApp (EVar "balShardValues") (EVar "gates")) (EVar "ps"))) (EApp (EVar "splitNl") (EVar "regSrc"))) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "head"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "outLines")) () (EApp (EVar "Ok") (ETuple (EVar "head") (EApp (EVar "joinNl") (EVar "outLines"))))))))))))))))))))
(DTypeSig false "budgetOverridePrefix" (TyCon "String"))
(DFunDef false "budgetOverridePrefix" () (ELit (LString "Gate-Budget-Override: ")))
(DTypeSig false "budgetOverrideTokens" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "budgetOverrideTokens" ((PVar "msg")) (EApp (EVar "budgetTokensFromLines") (EApp (EVar "splitNl") (EVar "msg"))))
(DTypeSig false "budgetTokensFromLines" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "budgetTokensFromLines" ((PList)) (EListLit))
(DFunDef false "budgetTokensFromLines" ((PCons (PVar "l") (PVar "ls"))) (EIf (EApp (EApp (EVar "startsWith") (EVar "budgetOverridePrefix")) (EApp (EVar "trimAscii") (EVar "l"))) (EBinOp "::" (EApp (EVar "budgetFirstWord") (EApp (EVar "trimAscii") (EApp (EApp (EVar "budgetDropPrefix") (EVar "budgetOverridePrefix")) (EApp (EVar "trimAscii") (EVar "l"))))) (EApp (EVar "budgetTokensFromLines") (EVar "ls"))) (EIf (EVar "otherwise") (EApp (EVar "budgetTokensFromLines") (EVar "ls")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "budgetDropPrefix" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "budgetDropPrefix" ((PVar "pre") (PVar "s")) (EApp (EApp (EApp (EVar "stringSlice") (EApp (EVar "stringLength") (EVar "pre"))) (EApp (EVar "stringLength") (EVar "s"))) (EVar "s")))
(DTypeSig false "budgetFirstWord" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "budgetFirstWord" ((PVar "s")) (EMatch (EApp (EApp (EVar "splitOnChar") (ELit (LChar " "))) (EVar "s")) (arm (PList) () (EVar "s")) (arm (PCons (PVar "w") PWild) () (EVar "w"))))
(DTypeSig false "budgetAcked" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "budgetAcked" ((PVar "commitMessage") (PVar "token")) (EApp (EApp (EVar "contains") (EVar "token")) (EApp (EVar "budgetOverrideTokens") (EVar "commitMessage"))))
(DTypeSig false "budgetCountUnacked" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Int"))))
(DFunDef false "budgetCountUnacked" (PWild (PList)) (ELit (LInt 0)))
(DFunDef false "budgetCountUnacked" ((PVar "commitMessage") (PCons (PVar "t") (PVar "ts"))) (EIf (EApp (EApp (EVar "budgetAcked") (EVar "commitMessage")) (EVar "t")) (EApp (EApp (EVar "budgetCountUnacked") (EVar "commitMessage")) (EVar "ts")) (EIf (EVar "otherwise") (EBinOp "+" (ELit (LInt 1)) (EApp (EApp (EVar "budgetCountUnacked") (EVar "commitMessage")) (EVar "ts"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "budgetUncosted" (TyFun (TyApp (TyCon "List") (TyCon "GateCost")) (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "budgetUncosted" (PWild (PList)) (EListLit))
(DFunDef false "budgetUncosted" ((PVar "base") (PCons (PVar "g") (PVar "gs"))) (EIf (EBinOp "==" (EFieldAccess (EVar "g") "shard") (EVar "balOtherJob")) (EApp (EApp (EVar "budgetUncosted") (EVar "base")) (EVar "gs")) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "costOf") (EFieldAccess (EVar "g") "run")) (EVar "base")) (arm (PCon "Some" PWild) () (EApp (EApp (EVar "budgetUncosted") (EVar "base")) (EVar "gs"))) (arm (PCon "None") () (EBinOp "::" (ETuple (EFieldAccess (EVar "g") "name") (EApp (EVar "baselineKey") (EFieldAccess (EVar "g") "run"))) (EApp (EApp (EVar "budgetUncosted") (EVar "base")) (EVar "gs"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "budgetUncostedTokens" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "budgetUncostedTokens" ((PList)) (EListLit))
(DFunDef false "budgetUncostedTokens" ((PCons (PTuple (PVar "n") PWild) (PVar "ns"))) (EBinOp "::" (EBinOp "++" (EBinOp "++" (ELit (LString "uncosted:")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString ""))) (EApp (EVar "budgetUncostedTokens") (EVar "ns"))))
(DTypeSig false "budgetUncostedLines" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "budgetUncostedLines" (PWild (PList)) (EListLit))
(DFunDef false "budgetUncostedLines" ((PVar "commitMessage") (PCons (PTuple (PVar "n") (PVar "key")) (PVar "ns"))) (EBlock (DoLet false false (PVar "tok") (EBinOp "++" (EBinOp "++" (ELit (LString "uncosted:")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "")))) (DoLet false false (PVar "ack") (EIf (EApp (EApp (EVar "budgetAcked") (EVar "commitMessage")) (EVar "tok")) (ELit (LString " [ACKNOWLEDGED]")) (ELit (LString "")))) (DoExpr (EBinOp "::" (EApp (EVar "stringConcat") (EListLit (EVar "n") (ELit (LString " (baseline key '")) (EVar "key") (ELit (LString "')")) (EVar "ack") (ELit (LString " — remedy: re-ingest the baseline (test/gate_cost_ingest.sh) so this")) (ELit (LString " gate gets a sample; the `cost` field is present, the packer just has")) (ELit (LString " no price yet, so there is nothing to declare or split here.")) (ELit (LString " Two causes reach this line. A BRAND-NEW gate, which has no baseline")) (ELit (LString " row until the nightly ingest runs. Or a gate whose `run` path was")) (ELit (LString " renamed, which changes the key and abandons the old row: if clause")) (ELit (LString " (d) also fired in this run, that orphan and this line are the SAME")) (ELit (LString " gate seen from both sides, and they discharge together.")) (ELit (LString " To accept unpriced on purpose, paste:\n    Gate-Budget-Override: ")) (EVar "tok") (ELit (LString "\n")) (ELit (LString " A brand-new gate also reds a second, separate")) (ELit (LString " required check: `ci-gen-drift` runs `medaka gate balance --check`,")) (ELit (LString " and the balancer hard-refuses to run in the same commit that adds a")) (ELit (LString " gate with no cost sample — a hand-chosen `shard` does not fix this,")) (ELit (LString " only `medaka gate balance` may derive one. Discharge both in the same")) (ELit (LString " commit: get a real cost sample, then `medaka gate balance && make")) (ELit (LString " gen-ci` and commit both alongside this override.\n")))) (EApp (EApp (EVar "budgetUncostedLines") (EVar "commitMessage")) (EVar "ns"))))))
(DTypeSig false "budgetTimeoutMs" (TyFun (TyCon "String") (TyCon "Int")))
(DFunDef false "budgetTimeoutMs" ((PVar "cost")) (EBinOp "*" (EApp (EApp (EVar "timeoutFor") (ELit (LInt 0))) (EVar "cost")) (ELit (LInt 1000))))
(DTypeSig false "budgetToleratedMs" (TyFun (TyCon "String") (TyCon "Int")))
(DFunDef false "budgetToleratedMs" ((PVar "cost")) (EBinOp "/" (EBinOp "*" (EApp (EVar "budgetTimeoutMs") (EVar "cost")) (ELit (LInt 1000))) (EVar "balTargetMilli")))
(DTypeSig false "budgetOverClassGates" (TyFun (TyApp (TyCon "List") (TyCon "GateCost")) (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyApp (TyCon "List") (TyCon "Gate")))))
(DFunDef false "budgetOverClassGates" (PWild (PList)) (EListLit))
(DFunDef false "budgetOverClassGates" ((PVar "base") (PCons (PVar "g") (PVar "gs"))) (EIf (EBinOp "==" (EFieldAccess (EVar "g") "shard") (EVar "balOtherJob")) (EApp (EApp (EVar "budgetOverClassGates") (EVar "base")) (EVar "gs")) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "costOf") (EFieldAccess (EVar "g") "run")) (EVar "base")) (arm (PCon "None") () (EApp (EApp (EVar "budgetOverClassGates") (EVar "base")) (EVar "gs"))) (arm (PCon "Some" (PVar "ms")) ((GBool (EBinOp ">" (EVar "ms") (EApp (EVar "budgetToleratedMs") (EFieldAccess (EVar "g") "cost"))))) (EBinOp "::" (EVar "g") (EApp (EApp (EVar "budgetOverClassGates") (EVar "base")) (EVar "gs")))) (arm PWild () (EApp (EApp (EVar "budgetOverClassGates") (EVar "base")) (EVar "gs")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "budgetOverClassTokens" (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "budgetOverClassTokens" ((PList)) (EListLit))
(DFunDef false "budgetOverClassTokens" ((PCons (PVar "g") (PVar "gs"))) (EBinOp "::" (EBinOp "++" (EBinOp "++" (ELit (LString "over-class:")) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "name"))) (ELit (LString ""))) (EApp (EVar "budgetOverClassTokens") (EVar "gs"))))
(DTypeSig false "budgetTimeoutRemedy" (TyCon "String"))
(DFunDef false "budgetTimeoutRemedy" () (ELit (LString "Re-classing a gate changes its CI kill timeout (cheap=300s / medium=900s / heavy=3600s, `timeoutFor`) — pick deliberately, not just to silence this gate.")))
(DTypeSig false "budgetOverClassLines" (TyFun (TyApp (TyCon "List") (TyCon "GateCost")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "budgetOverClassLines" (PWild PWild (PList)) (EListLit))
(DFunDef false "budgetOverClassLines" ((PVar "base") (PVar "commitMessage") (PCons (PVar "g") (PVar "gs"))) (EBlock (DoLet false false (PVar "ms") (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "costOf") (EFieldAccess (EVar "g") "run")) (EVar "base")))) (DoLet false false (PVar "tok") (EBinOp "++" (EBinOp "++" (ELit (LString "over-class:")) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "name"))) (ELit (LString "")))) (DoLet false false (PVar "ack") (EIf (EApp (EApp (EVar "budgetAcked") (EVar "commitMessage")) (EVar "tok")) (ELit (LString " [ACKNOWLEDGED]")) (ELit (LString "")))) (DoExpr (EBinOp "::" (EApp (EVar "stringConcat") (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "name"))) (ELit (LString " ("))) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "cost"))) (ELit (LString ", measured "))) (EApp (EVar "$core.display") (EApp (EVar "balSecs") (EVar "ms")))) (ELit (LString ", tolerance-adjusted ceiling "))) (EApp (EVar "balSecs") (EApp (EVar "budgetToleratedMs") (EFieldAccess (EVar "g") "cost"))) (EBinOp "++" (EBinOp "++" (ELit (LString " of a ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EApp (EVar "timeoutFor") (ELit (LInt 0))) (EFieldAccess (EVar "g") "cost"))))) (ELit (LString "s timeout)"))) (EVar "ack") (ELit (LString " — remedy: declare a higher `cost` class, split the gate into cheaper")) (ELit (LString " pieces, or demote it with `tiers = [\"nightly\"]` so it leaves the")) (ELit (LString " merge-required path. ")) (EVar "budgetTimeoutRemedy") (ELit (LString " To accept the current cost on purpose, paste:\n    Gate-Budget-Override: ")) (EVar "tok") (ELit (LString "\n")))) (EApp (EApp (EApp (EVar "budgetOverClassLines") (EVar "base")) (EVar "commitMessage")) (EVar "gs"))))))
(DTypeSig false "budgetPoleFactor" (TyFun (TyCon "Setup") (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyFun (TyApp (TyCon "List") (TyCon "Shard")) (TyFun (TyApp (TyCon "List") (TyCon "GateCost")) (TyFun (TyApp (TyCon "List") (TyCon "RunRecord")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "Int")))))))))
(DFunDef false "budgetPoleFactor" ((PVar "setup") (PVar "gates") (PVar "shs") (PVar "base") (PVar "runs")) (EBlock (DoLet false false (PVar "wait") (EApp (EApp (EVar "balWaitMs") (EVar "setup")) (EVar "shs"))) (DoLet false false (PVar "cs") (EApp (EApp (EApp (EApp (EVar "balCands") (EVar "setup")) (EVar "wait")) (EVar "base")) (EVar "gates"))) (DoExpr (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "balTarget") (EVar "True")) (EVar "cs")) (EApp (EApp (EApp (EApp (EVar "balRows") (EFieldAccess (EVar "setup") "price")) (EVar "wait")) (EVar "runs")) (EVar "shs")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple PWild (PVar "rows")) () (ELet false (PVar "factor") (EApp (EApp (EVar "balFactorMilli") (EVar "cs")) (EVar "rows")) (EIf (EBinOp "<=" (EVar "factor") (EVar "balTargetMilli")) (EApp (EVar "Ok") (EVar "None")) (EApp (EVar "Ok") (EApp (EVar "Some") (EVar "factor"))))))))))))
(DTypeSig false "budgetPoleFloorLines" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "budgetPoleFloorLines" (PWild (PCon "None")) (EListLit))
(DFunDef false "budgetPoleFloorLines" ((PVar "commitMessage") (PCon "Some" (PVar "factor"))) (EBlock (DoLet false false (PVar "tok") (ELit (LString "pole-floor"))) (DoLet false false (PVar "ack") (EIf (EApp (EApp (EVar "budgetAcked") (EVar "commitMessage")) (EVar "tok")) (ELit (LString " [ACKNOWLEDGED]")) (ELit (LString "")))) (DoExpr (EBinOp "::" (EApp (EVar "stringConcat") (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "projected pole/floor ")) (EApp (EVar "$core.display") (EApp (EVar "balMilli") (EVar "factor")))) (ELit (LString " exceeds the budget "))) (EApp (EVar "$core.display") (EApp (EVar "balMilli") (EVar "balTargetMilli")))) (ELit (LString " (S-4)"))) (EVar "ack") (ELit (LString " — remedy: run `medaka gate balance` to see which row or gate needs to")) (ELit (LString " shrink, split the pole gate, or demote a heavy gate to")) (ELit (LString " `tiers = [\"nightly\"]`. To accept the current pole/floor on purpose, paste:\n    Gate-Budget-Override: ")) (EVar "tok") (ELit (LString "\n")))) (EListLit)))))
(DTypeSig false "budgetLiveKeys" (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "budgetLiveKeys" ((PList)) (EListLit))
(DFunDef false "budgetLiveKeys" ((PCons (PVar "g") (PVar "gs"))) (EBinOp "::" (EApp (EVar "baselineKey") (EFieldAccess (EVar "g") "run")) (EApp (EVar "budgetLiveKeys") (EVar "gs"))))
(DTypeSig false "budgetOrphanNames" (TyFun (TyApp (TyCon "List") (TyCon "GateCost")) (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "budgetOrphanNames" ((PVar "base") (PVar "gates")) (EApp (EApp (EVar "orphanBaselineNames") (EApp (EVar "budgetLiveKeys") (EVar "gates"))) (EVar "base")))
(DTypeSig false "budgetOrphanTokens" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "budgetOrphanTokens" ((PList)) (EListLit))
(DFunDef false "budgetOrphanTokens" ((PCons (PVar "n") (PVar "ns"))) (EBinOp "::" (EBinOp "++" (EBinOp "++" (ELit (LString "orphan:")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString ""))) (EApp (EVar "budgetOrphanTokens") (EVar "ns"))))
(DTypeSig false "budgetOrphanLines" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "budgetOrphanLines" (PWild (PList)) (EListLit))
(DFunDef false "budgetOrphanLines" ((PVar "commitMessage") (PCons (PVar "n") (PVar "ns"))) (EBlock (DoLet false false (PVar "tok") (EBinOp "++" (EBinOp "++" (ELit (LString "orphan:")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "")))) (DoLet false false (PVar "ack") (EIf (EApp (EApp (EVar "budgetAcked") (EVar "commitMessage")) (EVar "tok")) (ELit (LString " [ACKNOWLEDGED]")) (ELit (LString "")))) (DoExpr (EBinOp "::" (EApp (EVar "stringConcat") (EListLit (EVar "n") (EVar "ack") (ELit (LString " — a cost baseline row for a gate the registry no longer declares")) (ELit (LString " — remedy: `sh test/gate_cost_ingest.sh --baseline test/gate_cost_baseline.json")) (ELit (LString " --registry test/gates.toml` (#2770) drops every orphaned row and prints")) (ELit (LString " what it dropped; re-run `medaka gate balance` and `make gen-ci` after.")) (ELit (LString " To accept the stale row on")) (ELit (LString " purpose, paste:\n    Gate-Budget-Override: ")) (EVar "tok") (ELit (LString "\n")))) (EApp (EApp (EVar "budgetOrphanLines") (EVar "commitMessage")) (EVar "ns"))))))
(DTypeSig false "budgetIndent" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "budgetIndent" ((PList)) (EListLit))
(DFunDef false "budgetIndent" ((PCons (PVar "x") (PVar "xs"))) (EBinOp "::" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "x"))) (ELit (LString ""))) (EApp (EVar "budgetIndent") (EVar "xs"))))
(DTypeSig false "budgetSection" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))))
(DFunDef false "budgetSection" (PWild (PList)) (ELit (LString "")))
(DFunDef false "budgetSection" ((PVar "title") (PVar "lines")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "title"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "listLen") (EVar "lines"))))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EApp (EVar "joinNl") (EApp (EVar "budgetIndent") (EVar "lines"))))) (ELit (LString "\n\n"))))
(DTypeSig false "budgetReport" (TyFun (TyApp (TyCon "List") (TyCon "GateCost")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))))))
(DFunDef false "budgetReport" ((PVar "base") (PVar "commitMessage") (PVar "uncosted") (PVar "overClass") (PVar "poleFactorOpt") (PVar "orphans")) (EBlock (DoLet false false (PVar "aLines") (EApp (EApp (EVar "budgetUncostedLines") (EVar "commitMessage")) (EVar "uncosted"))) (DoLet false false (PVar "bLines") (EApp (EApp (EApp (EVar "budgetOverClassLines") (EVar "base")) (EVar "commitMessage")) (EVar "overClass"))) (DoLet false false (PVar "cLines") (EApp (EApp (EVar "budgetPoleFloorLines") (EVar "commitMessage")) (EVar "poleFactorOpt"))) (DoLet false false (PVar "dLines") (EApp (EApp (EVar "budgetOrphanLines") (EVar "commitMessage")) (EVar "orphans"))) (DoLet false false (PVar "aUnacked") (EApp (EApp (EVar "budgetCountUnacked") (EVar "commitMessage")) (EApp (EVar "budgetUncostedTokens") (EVar "uncosted")))) (DoLet false false (PVar "bUnacked") (EApp (EApp (EVar "budgetCountUnacked") (EVar "commitMessage")) (EApp (EVar "budgetOverClassTokens") (EVar "overClass")))) (DoLet false false (PVar "cCount") (EMatch (EVar "poleFactorOpt") (arm (PCon "None") () (ELit (LInt 0))) (arm (PCon "Some" PWild) () (ELit (LInt 1))))) (DoLet false false (PVar "cUnacked") (EIf (EBinOp "==" (EVar "cCount") (ELit (LInt 0))) (ELit (LInt 0)) (EIf (EApp (EApp (EVar "budgetAcked") (EVar "commitMessage")) (ELit (LString "pole-floor"))) (ELit (LInt 0)) (ELit (LInt 1))))) (DoLet false false (PVar "dUnacked") (EApp (EApp (EVar "budgetCountUnacked") (EVar "commitMessage")) (EApp (EVar "budgetOrphanTokens") (EVar "orphans")))) (DoLet false false (PVar "total") (EBinOp "+" (EBinOp "+" (EBinOp "+" (EApp (EVar "listLen") (EVar "uncosted")) (EApp (EVar "listLen") (EVar "overClass"))) (EVar "cCount")) (EApp (EVar "listLen") (EVar "orphans")))) (DoLet false false (PVar "unacked") (EBinOp "+" (EBinOp "+" (EBinOp "+" (EVar "aUnacked") (EVar "bUnacked")) (EVar "cUnacked")) (EVar "dUnacked"))) (DoLet false false (PVar "body") (EApp (EVar "stringConcat") (EListLit (EApp (EApp (EVar "budgetSection") (ELit (LString "no cost baseline entry (clause a)"))) (EVar "aLines")) (EApp (EApp (EVar "budgetSection") (ELit (LString "over declared class, tolerance-adjusted (clause b)"))) (EVar "bLines")) (EApp (EApp (EVar "budgetSection") (ELit (LString "projected pole/floor over budget (clause c)"))) (EVar "cLines")) (EApp (EApp (EVar "budgetSection") (ELit (LString "baseline row names no registry gate (clause d)"))) (EVar "dLines"))))) (DoExpr (EIf (EBinOp "==" (EVar "total") (ELit (LInt 0))) (EApp (EVar "Ok") (ELit (LString "medaka gate budget: OK — 0 violations.\n"))) (EIf (EBinOp "==" (EVar "unacked") (ELit (LInt 0))) (EApp (EVar "Ok") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "body"))) (ELit (LString "medaka gate budget: "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "total")))) (ELit (LString " violation(s), all acknowledged by commit-message trailer — OK.\n")))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "body"))) (ELit (LString "medaka gate budget: FAIL — "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "unacked")))) (ELit (LString " of "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "total")))) (ELit (LString " violation(s) not acknowledged. Paste the `Gate-Budget-Override:` trailer(s) shown above onto your commit message to accept them on purpose.\n")))))))))
(DTypeSig true "budgetOutput" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))))))
(DFunDef false "budgetOutput" ((PVar "regPath") (PVar "regSrc") (PVar "baseSrc") (PVar "gateOrcs") (PVar "entries") (PVar "multicall") (PVar "commitMessage")) (EMatch (EApp (EVar "parseRegistry") (EVar "regSrc")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate budget: ")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "gates")) () (EMatch (EApp (EVar "parseShards") (EVar "regSrc")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate budget: ")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "shs")) () (EMatch (EApp (EVar "parseCostBaseline") (EVar "baseSrc")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate budget: ")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "base")) () (EMatch (EApp (EVar "parseCostRuns") (EVar "baseSrc")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate budget: ")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "runs")) () (EMatch (EApp (EApp (EVar "balUnknownRows") (EVar "shs")) (EVar "gates")) (arm (PCons (PVar "u") (PVar "us")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate budget: ")) (EApp (EVar "$core.display") (EVar "regPath"))) (ELit (LString ": gate(s) name a shard with no [[shard]] row: "))) (EApp (EVar "$core.display") (EApp (EVar "joinSpace") (EBinOp "::" (EVar "u") (EVar "us"))))) (ELit (LString "\n"))))) (arm (PList) () (EBlock (DoLet false false (PVar "uncosted") (EApp (EApp (EVar "budgetUncosted") (EVar "base")) (EVar "gates"))) (DoLet false false (PVar "overClass") (EApp (EApp (EVar "budgetOverClassGates") (EVar "base")) (EVar "gates"))) (DoLet false false (PVar "orphans") (EApp (EApp (EVar "budgetOrphanNames") (EVar "base")) (EVar "gates"))) (DoLet false false (PVar "factor") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "balSetupOf") (EVar "baseSrc")) (EVar "gateOrcs")) (EVar "entries")) (EVar "multicall"))) (ELam ((PVar "setup")) (EApp (EApp (EApp (EApp (EApp (EVar "budgetPoleFactor") (EVar "setup")) (EVar "gates")) (EVar "shs")) (EVar "base")) (EVar "runs"))))) (DoExpr (EMatch (EVar "factor") (arm (PCon "Err" (PVar "m")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate budget: ")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "\n"))))) (arm (PCon "Ok" (PVar "poleFactorOpt")) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "budgetReport") (EVar "base")) (EVar "commitMessage")) (EVar "uncosted")) (EVar "overClass")) (EVar "poleFactorOpt")) (EVar "orphans")))))))))))))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("string") ((mem "padLeft" false) (mem "padRight" false))))
(DUse false (UseGroup ("tools" "gate_registry") ((mem "Gate" false) (mem "Shard" false) (mem "parseRegistry" false) (mem "parseShards" false) (mem "joinSpace" false))))
(DUse false (UseGroup ("tools" "gate_cost") ((mem "GateCost" false) (mem "OracleCost" false) (mem "RunRecord" false) (mem "baselineKey" false) (mem "costOf" false) (mem "costRowOf" false) (mem "gateSetDigest" false) (mem "latestRunForShard" false) (mem "orphanBaselineNames" false) (mem "packStat" false) (mem "parseCostBaseline" false) (mem "parseCostRuns" false) (mem "parseOracleCosts" false))))
(DUse false (UseGroup ("support" "util") ((mem "contains" false) (mem "filterList" false) (mem "isEmptyL" false) (mem "isNonEmptyL" false) (mem "joinNl" false) (mem "listLen" false) (mem "lookupAssoc" false) (mem "maxI" false) (mem "minI" false) (mem "reverseL" false) (mem "splitNl" false) (mem "splitOnChar" false) (mem "startsWith" false))))
(DUse false (UseAlias ("set") "S"))
(DUse false (UseGroup ("string") ((mem "trimAscii" false))))
(DTypeSig true "timeoutFor" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "Int"))))
(DFunDef false "timeoutFor" ((PVar "override") (PVar "cost")) (EIf (EBinOp ">" (EVar "override") (ELit (LInt 0))) (EVar "override") (EIf (EBinOp "==" (EVar "cost") (ELit (LString "cheap"))) (ELit (LInt 300)) (EIf (EBinOp "==" (EVar "cost") (ELit (LString "medium"))) (ELit (LInt 900)) (EIf (EBinOp "==" (EVar "cost") (ELit (LString "heavy"))) (ELit (LInt 3600)) (EIf (EVar "otherwise") (ELit (LInt 900)) (EApp (EVar "$fallthrough") (ELit LUnit))))))))
(DData Private "Cand" () ((variant "Cand" (ConNamed (field "cname" (TyCon "String")) (field "crun" (TyCon "String")) (field "curRow" (TyCon "String")) (field "cms" (TyCon "Int")) (field "needsWasm" (TyCon "Bool")) (field "needsOracleJob" (TyCon "Bool")) (field "corcs" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int")))) (field "cwasmOrc" (TyCon "Bool")) (field "csetupMs" (TyCon "Int")) (field "cwaitMs" (TyCon "Int"))))) ())
(DData Private "Price" () ((variant "Price" (ConNamed (field "fixedMs" (TyCon "Int")) (field "wasmMs" (TyCon "Int")) (field "buildJobs" (TyCon "Int"))))) ())
(DData Private "Setup" () ((variant "Setup" (ConNamed (field "modelled" (TyCon "Bool")) (field "price" (TyCon "Price")) (field "sampled" (TyCon "Int")) (field "defaultMs" (TyCon "Int")) (field "defaulted" (TyApp (TyCon "List") (TyCon "String"))) (field "wasmDefaulted" (TyCon "Bool")) (field "jobsDefaulted" (TyCon "Bool")) (field "prices" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int")))) (field "gateOrcs" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))) (field "entries" (TyApp (TyCon "List") (TyCon "String"))) (field "multicall" (TyApp (TyCon "List") (TyCon "String"))) (field "multicallMs" (TyCon "Int")) (field "multicallDefaulted" (TyCon "Bool"))))) ())
(DData Private "Row" () ((variant "Row" (ConNamed (field "rname" (TyCon "String")) (field "rwasm" (TyCon "Bool")) (field "roracle" (TyCon "Bool")) (field "rwaitMs" (TyCon "Int")) (field "rclosed" (TyCon "Bool")) (field "rload" (TyCon "Int")) (field "rcount" (TyCon "Int")) (field "rjobs" (TyCon "Int")) (field "rbuckets" (TyApp (TyCon "List") (TyCon "Int"))) (field "rgateMs" (TyCon "Int")) (field "rorcs" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int")))) (field "rorcMs" (TyCon "Int")) (field "rwasmOn" (TyCon "Bool")) (field "rprice" (TyCon "Price"))))) ())
(DData Private "Place" () ((variant "Place" (ConNamed (field "pname" (TyCon "String")) (field "pfrom" (TyCon "String")) (field "pto" (TyCon "String"))))) ())
(DTypeSig true "balOtherJob" (TyCon "String"))
(DFunDef false "balOtherJob" () (ELit (LString "other-job")))
(DTypeSig false "balTargetMilli" (TyCon "Int"))
(DFunDef false "balTargetMilli" () (ELit (LInt 1125)))
(DTypeSig false "balMarginPct" (TyCon "Int"))
(DFunDef false "balMarginPct" () (ELit (LInt 5)))
(DTypeSig false "balStabPct" (TyCon "Int"))
(DFunDef false "balStabPct" () (ELit (LInt 5)))
(DTypeSig false "balNeedsWasm" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool")))
(DFunDef false "balNeedsWasm" ((PList)) (EVar "False"))
(DFunDef false "balNeedsWasm" ((PCons (PVar "t") (PVar "ts"))) (EIf (EBinOp "==" (EVar "t") (ELit (LString "wasm-tools"))) (EVar "True") (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "node"))) (EVar "t")) (EVar "True") (EIf (EVar "otherwise") (EApp (EVar "balNeedsWasm") (EVar "ts")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "balNeedsOracleJob" (TyFun (TyCon "Setup") (TyFun (TyCon "Gate") (TyCon "Bool"))))
(DFunDef false "balNeedsOracleJob" ((PVar "s") (PVar "g")) (EBinOp "||" (EApp (EApp (EVar "balAnyIn") (EFieldAccess (EVar "s") "multicall")) (EFieldAccess (EVar "g") "oracles")) (EApp (EApp (EVar "balAnyIn") (EFieldAccess (EVar "s") "multicall")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "lookupAssoc") (EFieldAccess (EVar "g") "name")) (EFieldAccess (EVar "s") "gateOrcs"))))))
(DTypeSig false "balAnyIn" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool"))))
(DFunDef false "balAnyIn" (PWild (PList)) (EVar "False"))
(DFunDef false "balAnyIn" ((PVar "have") (PCons (PVar "n") (PVar "ns"))) (EBinOp "||" (EApp (EApp (EVar "contains") (EVar "n")) (EVar "have")) (EApp (EApp (EVar "balAnyIn") (EVar "have")) (EVar "ns"))))
(DTypeSig false "balWaitMs" (TyFun (TyCon "Setup") (TyFun (TyApp (TyCon "List") (TyCon "Shard")) (TyCon "Int"))))
(DFunDef false "balWaitMs" ((PVar "s") (PVar "shs")) (EIf (EApp (EVar "not") (EFieldAccess (EVar "s") "modelled")) (ELit (LInt 0)) (EIf (EBinOp "||" (EApp (EVar "balAllWait") (EVar "shs")) (EApp (EVar "balNoneWait") (EVar "shs"))) (ELit (LInt 0)) (EIf (EVar "otherwise") (EBinOp "+" (EFieldAccess (EFieldAccess (EVar "s") "price") "fixedMs") (EFieldAccess (EVar "s") "multicallMs")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "balAllWait" (TyFun (TyApp (TyCon "List") (TyCon "Shard")) (TyCon "Bool")))
(DFunDef false "balAllWait" ((PList)) (EVar "True"))
(DFunDef false "balAllWait" ((PCons (PVar "sh") (PVar "shs"))) (EBinOp "&&" (EFieldAccess (EVar "sh") "oracleJob") (EApp (EVar "balAllWait") (EVar "shs"))))
(DTypeSig false "balNoneWait" (TyFun (TyApp (TyCon "List") (TyCon "Shard")) (TyCon "Bool")))
(DFunDef false "balNoneWait" ((PList)) (EVar "True"))
(DFunDef false "balNoneWait" ((PCons (PVar "sh") (PVar "shs"))) (EBinOp "&&" (EApp (EVar "not") (EFieldAccess (EVar "sh") "oracleJob")) (EApp (EVar "balNoneWait") (EVar "shs"))))
(DTypeSig false "balFixedSetupMs" (TyCon "Int"))
(DFunDef false "balFixedSetupMs" () (ELit (LInt 20000)))
(DTypeSig false "balWasmOracle" (TyCon "String"))
(DFunDef false "balWasmOracle" () (ELit (LString "wasm_emit_modules_main")))
(DTypeSig false "balMulticallOracle" (TyCon "String"))
(DFunDef false "balMulticallOracle" () (ELit (LString "oracle_multicall")))
(DTypeSig false "balSetup" (TyFun (TyApp (TyCon "List") (TyCon "OracleCost")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Setup")))))))
(DFunDef false "balSetup" ((PList) (PVar "gateOrcs") (PVar "entries") (PVar "multicall")) (EApp (EVar "Ok") (ERecordCreate "Setup" ((fa "modelled" (EVar "False")) (fa "price" (ERecordCreate "Price" ((fa "fixedMs" (ELit (LInt 0))) (fa "wasmMs" (ELit (LInt 0))) (fa "buildJobs" (ELit (LInt 1)))))) (fa "sampled" (ELit (LInt 0))) (fa "defaultMs" (ELit (LInt 0))) (fa "defaulted" (EListLit)) (fa "wasmDefaulted" (EVar "False")) (fa "jobsDefaulted" (EVar "False")) (fa "prices" (EListLit)) (fa "gateOrcs" (EVar "gateOrcs")) (fa "entries" (EVar "entries")) (fa "multicall" (EVar "multicall")) (fa "multicallMs" (ELit (LInt 0))) (fa "multicallDefaulted" (EVar "False"))))))
(DFunDef false "balSetup" ((PVar "ocs") (PVar "gateOrcs") (PVar "entries") (PVar "multicall")) (EBlock (DoLet false false (PVar "ps") (EApp (EApp (EVar "balEntryPrices") (EVar "ocs")) (EVar "entries"))) (DoExpr (EMatch (EVar "ps") (arm (PList) () (EApp (EVar "Err") (ELit (LString "medaka gate balance: the baseline carries oracles[], but none of its rows is an oracle test/build_oracles.sh --list builds, so there is no measured price to default an unsampled oracle to")))) (arm PWild () (EBlock (DoLet false false (PVar "dflt") (EApp (EVar "packStat") (EApp (EApp (EMethodRef "map") (ELam ((PTuple PWild (PVar "ms"))) (EVar "ms"))) (EVar "ps")))) (DoLet false false (PVar "js") (EApp (EApp (EVar "balEntryJobs") (EVar "ocs")) (EVar "entries"))) (DoLet false false (PVar "wasm") (EIf (EApp (EApp (EVar "contains") (EVar "balWasmOracle")) (EVar "multicall")) (EApp (EVar "Some") (ELit (LInt 0))) (EApp (EApp (EVar "balOracleMs") (EVar "balWasmOracle")) (EVar "ocs")))) (DoLet false false (PVar "mcMs") (EApp (EApp (EVar "balOracleMs") (EVar "balMulticallOracle")) (EVar "ocs"))) (DoExpr (EApp (EVar "Ok") (ERecordCreate "Setup" ((fa "modelled" (EVar "True")) (fa "price" (ERecordCreate "Price" ((fa "fixedMs" (EVar "balFixedSetupMs")) (fa "wasmMs" (EApp (EApp (EVar "optionOr") (EVar "dflt")) (EVar "wasm"))) (fa "buildJobs" (EMatch (EVar "js") (arm (PList) () (ELit (LInt 1))) (arm (PCons (PVar "j") (PVar "rest")) () (EApp (EVar "balMinL") (EBinOp "::" (EVar "j") (EVar "rest"))))))))) (fa "sampled" (EApp (EVar "listLen") (EVar "ps"))) (fa "defaultMs" (EVar "dflt")) (fa "defaulted" (EApp (EApp (EApp (EApp (EVar "balUnsampled") (EVar "ps")) (EApp (EApp (EVar "filterList") (ELam ((PVar "n")) (EApp (EVar "not") (EApp (EApp (EVar "contains") (EVar "n")) (EVar "multicall"))))) (EVar "entries"))) (EVar "gateOrcs")) (EApp (EVar "S.fromList") (EListLit)))) (fa "wasmDefaulted" (EApp (EVar "isNone") (EVar "wasm"))) (fa "jobsDefaulted" (EMatch (EVar "js") (arm (PList) () (EVar "True")) (arm PWild () (EVar "False")))) (fa "prices" (EVar "ps")) (fa "gateOrcs" (EVar "gateOrcs")) (fa "entries" (EVar "entries")) (fa "multicall" (EVar "multicall")) (fa "multicallMs" (EMatch (EVar "mcMs") (arm (PCon "Some" (PVar "ms")) () (EVar "ms")) (arm (PCon "None") () (EBinOp "*" (ELit (LInt 2)) (EApp (EVar "balMaxL") (EApp (EApp (EMethodRef "map") (ELam ((PTuple PWild (PVar "ms"))) (EVar "ms"))) (EVar "ps"))))))) (fa "multicallDefaulted" (EApp (EVar "isNone") (EVar "mcMs")))))))))))))
(DTypeSig false "balEntryPrices" (TyFun (TyApp (TyCon "List") (TyCon "OracleCost")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))))))
(DFunDef false "balEntryPrices" ((PList) PWild) (EListLit))
(DFunDef false "balEntryPrices" ((PCons (PVar "o") (PVar "os")) (PVar "es")) (EIf (EApp (EApp (EVar "contains") (EFieldAccess (EFieldAccess (EVar "o") "row") "name")) (EVar "es")) (EBinOp "::" (ETuple (EFieldAccess (EFieldAccess (EVar "o") "row") "name") (EFieldAccess (EFieldAccess (EVar "o") "row") "medianMs")) (EApp (EApp (EVar "balEntryPrices") (EVar "os")) (EVar "es"))) (EIf (EVar "otherwise") (EApp (EApp (EVar "balEntryPrices") (EVar "os")) (EVar "es")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "balEntryJobs" (TyFun (TyApp (TyCon "List") (TyCon "OracleCost")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "balEntryJobs" ((PList) PWild) (EListLit))
(DFunDef false "balEntryJobs" ((PCons (PVar "o") (PVar "os")) (PVar "es")) (EIf (EApp (EApp (EVar "contains") (EFieldAccess (EFieldAccess (EVar "o") "row") "name")) (EVar "es")) (EBinOp "++" (EApp (EVar "balPositive") (EFieldAccess (EVar "o") "jobs")) (EApp (EApp (EVar "balEntryJobs") (EVar "os")) (EVar "es"))) (EIf (EVar "otherwise") (EApp (EApp (EVar "balEntryJobs") (EVar "os")) (EVar "es")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "balPositive" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "balPositive" ((PList)) (EListLit))
(DFunDef false "balPositive" ((PCons (PVar "j") (PVar "js"))) (EIf (EBinOp ">=" (EVar "j") (ELit (LInt 1))) (EBinOp "::" (EVar "j") (EApp (EVar "balPositive") (EVar "js"))) (EIf (EVar "otherwise") (EApp (EVar "balPositive") (EVar "js")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "balOracleMs" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "OracleCost")) (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "balOracleMs" (PWild (PList)) (EVar "None"))
(DFunDef false "balOracleMs" ((PVar "n") (PCons (PVar "o") (PVar "os"))) (EIf (EBinOp "==" (EFieldAccess (EFieldAccess (EVar "o") "row") "name") (EVar "n")) (EApp (EVar "Some") (EFieldAccess (EFieldAccess (EVar "o") "row") "medianMs")) (EIf (EVar "otherwise") (EApp (EApp (EVar "balOracleMs") (EVar "n")) (EVar "os")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "balUnsampled" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyFun (TyApp (TyCon "S.Set") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "balUnsampled" ((PVar "ps") (PVar "es") (PVar "xs0") (PVar "acc0")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "acc")) (EApp (EMethodRef "toList") (EVar "acc"))) (clause ((PCons (PTuple PWild (PVar "names")) (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "go") (EVar "rest")) (EApp (EApp (EApp (EApp (EVar "balAddMissing") (EVar "ps")) (EVar "es")) (EVar "names")) (EVar "acc")))))) (EApp (EApp (EVar "go") (EVar "xs0")) (EVar "acc0"))))
(DTypeSig false "balAddMissing" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "S.Set") (TyCon "String")) (TyApp (TyCon "S.Set") (TyCon "String")))))))
(DFunDef false "balAddMissing" ((PVar "ps") (PVar "es") (PVar "xs0") (PVar "acc0")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "acc")) (EVar "acc")) (clause ((PCons (PVar "n") (PVar "ns")) (PVar "acc")) (EIf (EApp (EVar "not") (EApp (EApp (EVar "contains") (EVar "n")) (EVar "es"))) (EApp (EApp (EVar "go") (EVar "ns")) (EVar "acc")) (EIf (EApp (EApp (EVar "S.has") (EVar "n")) (EVar "acc")) (EApp (EApp (EVar "go") (EVar "ns")) (EVar "acc")) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EVar "ps")) (arm (PCon "Some" PWild) () (EApp (EApp (EVar "go") (EVar "ns")) (EVar "acc"))) (arm (PCon "None") () (EApp (EApp (EVar "go") (EVar "ns")) (EApp (EApp (EVar "S.insert") (EVar "n")) (EVar "acc"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EApp (EVar "go") (EVar "xs0")) (EVar "acc0"))))
(DTypeSig false "balGateOrcs" (TyFun (TyCon "Setup") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))))))
(DFunDef false "balGateOrcs" ((PVar "s") (PVar "n")) (EIf (EApp (EVar "not") (EFieldAccess (EVar "s") "modelled")) (EListLit) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EFieldAccess (EVar "s") "gateOrcs")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "names")) () (EApp (EApp (EVar "balPriceAll") (EVar "s")) (EVar "names")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "balPriceAll" (TyFun (TyCon "Setup") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))))))
(DFunDef false "balPriceAll" (PWild (PList)) (EListLit))
(DFunDef false "balPriceAll" ((PVar "s") (PCons (PVar "n") (PVar "ns"))) (EIf (EApp (EVar "not") (EApp (EApp (EVar "contains") (EVar "n")) (EFieldAccess (EVar "s") "entries"))) (EApp (EApp (EVar "balPriceAll") (EVar "s")) (EVar "ns")) (EIf (EApp (EApp (EVar "contains") (EVar "n")) (EFieldAccess (EVar "s") "multicall")) (EApp (EApp (EVar "balPriceAll") (EVar "s")) (EVar "ns")) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EFieldAccess (EVar "s") "prices")) (arm (PCon "Some" (PVar "ms")) () (EBinOp "::" (ETuple (EVar "n") (EVar "ms")) (EApp (EApp (EVar "balPriceAll") (EVar "s")) (EVar "ns")))) (arm (PCon "None") () (EBinOp "::" (ETuple (EVar "n") (EFieldAccess (EVar "s") "defaultMs")) (EApp (EApp (EVar "balPriceAll") (EVar "s")) (EVar "ns"))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "balGateReadsWasm" (TyFun (TyCon "Setup") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "balGateReadsWasm" ((PVar "s") (PVar "n")) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EFieldAccess (EVar "s") "gateOrcs")) (arm (PCon "None") () (EVar "False")) (arm (PCon "Some" (PVar "names")) () (EApp (EApp (EVar "contains") (EVar "balWasmOracle")) (EVar "names")))))
(DTypeSig false "balOrcMakespan" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyCon "Int"))))
(DFunDef false "balOrcMakespan" ((PVar "jobs") (PVar "orcs")) (EApp (EVar "balMaxL") (EApp (EApp (EVar "balFillDesc") (EApp (EVar "reverseL") (EApp (EVar "balSortInts") (EApp (EApp (EMethodRef "map") (ELam ((PTuple PWild (PVar "ms"))) (EVar "ms"))) (EVar "orcs"))))) (EApp (EVar "balZeros") (EApp (EApp (EVar "maxI") (ELit (LInt 1))) (EVar "jobs"))))))
(DTypeSig false "balFillDesc" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "balFillDesc" ((PList) (PVar "bs")) (EVar "bs"))
(DFunDef false "balFillDesc" ((PCons (PVar "m") (PVar "ms")) (PVar "bs")) (EApp (EApp (EVar "balFillDesc") (EVar "ms")) (EApp (EApp (EVar "balBucketAdd") (EVar "m")) (EVar "bs"))))
(DTypeSig false "balUnknownRows" (TyFun (TyApp (TyCon "List") (TyCon "Shard")) (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "balUnknownRows" (PWild (PList)) (EListLit))
(DFunDef false "balUnknownRows" ((PVar "shs") (PCons (PVar "g") (PVar "gs"))) (EIf (EBinOp "==" (EFieldAccess (EVar "g") "shard") (EVar "balOtherJob")) (EApp (EApp (EVar "balUnknownRows") (EVar "shs")) (EVar "gs")) (EIf (EApp (EApp (EVar "balHasRow") (EFieldAccess (EVar "g") "shard")) (EVar "shs")) (EApp (EApp (EVar "balUnknownRows") (EVar "shs")) (EVar "gs")) (EIf (EVar "otherwise") (EBinOp "::" (EFieldAccess (EVar "g") "name") (EApp (EApp (EVar "balUnknownRows") (EVar "shs")) (EVar "gs"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "balHasRow" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Shard")) (TyCon "Bool"))))
(DFunDef false "balHasRow" (PWild (PList)) (EVar "False"))
(DFunDef false "balHasRow" ((PVar "n") (PCons (PVar "s") (PVar "ss"))) (EIf (EBinOp "==" (EFieldAccess (EVar "s") "name") (EVar "n")) (EVar "True") (EIf (EVar "otherwise") (EApp (EApp (EVar "balHasRow") (EVar "n")) (EVar "ss")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "balUncosted" (TyFun (TyApp (TyCon "List") (TyCon "GateCost")) (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "balUncosted" (PWild (PList)) (EListLit))
(DFunDef false "balUncosted" ((PVar "base") (PCons (PVar "g") (PVar "gs"))) (EIf (EBinOp "==" (EFieldAccess (EVar "g") "shard") (EVar "balOtherJob")) (EApp (EApp (EVar "balUncosted") (EVar "base")) (EVar "gs")) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "costOf") (EFieldAccess (EVar "g") "run")) (EVar "base")) (arm (PCon "Some" PWild) () (EApp (EApp (EVar "balUncosted") (EVar "base")) (EVar "gs"))) (arm (PCon "None") () (EBinOp "::" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "name"))) (ELit (LString " (baseline key '"))) (EApp (EVar "$core.display") (EApp (EVar "baselineKey") (EFieldAccess (EVar "g") "run")))) (ELit (LString "')"))) (EApp (EApp (EVar "balUncosted") (EVar "base")) (EVar "gs"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "balCands" (TyFun (TyCon "Setup") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "GateCost")) (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyApp (TyCon "List") (TyCon "Cand")))))))
(DFunDef false "balCands" (PWild PWild PWild (PList)) (EListLit))
(DFunDef false "balCands" ((PVar "s") (PVar "wait") (PVar "base") (PCons (PVar "g") (PVar "gs"))) (EIf (EBinOp "==" (EFieldAccess (EVar "g") "shard") (EVar "balOtherJob")) (EApp (EApp (EApp (EApp (EVar "balCands") (EVar "s")) (EVar "wait")) (EVar "base")) (EVar "gs")) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "costOf") (EFieldAccess (EVar "g") "run")) (EVar "base")) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "balCands") (EVar "s")) (EVar "wait")) (EVar "base")) (EVar "gs"))) (arm (PCon "Some" (PVar "ms")) () (EBlock (DoLet false false (PVar "w") (EApp (EVar "balNeedsWasm") (EFieldAccess (EVar "g") "toolchain"))) (DoLet false false (PVar "o") (EApp (EApp (EVar "balNeedsOracleJob") (EVar "s")) (EVar "g"))) (DoLet false false (PVar "orcs") (EApp (EApp (EVar "balGateOrcs") (EVar "s")) (EFieldAccess (EVar "g") "name"))) (DoLet false false (PVar "p") (EFieldAccess (EVar "s") "price")) (DoExpr (EBinOp "::" (ERecordCreate "Cand" ((fa "cname" (EFieldAccess (EVar "g") "name")) (fa "crun" (EFieldAccess (EVar "g") "run")) (fa "curRow" (EFieldAccess (EVar "g") "shard")) (fa "cms" (EVar "ms")) (fa "needsWasm" (EVar "w")) (fa "needsOracleJob" (EVar "o")) (fa "corcs" (EVar "orcs")) (fa "cwasmOrc" (EBinOp "||" (EVar "w") (EApp (EApp (EVar "balGateReadsWasm") (EVar "s")) (EFieldAccess (EVar "g") "name")))) (fa "csetupMs" (EBinOp "+" (EBinOp "+" (EFieldAccess (EVar "p") "fixedMs") (EIf (EVar "w") (EFieldAccess (EVar "p") "wasmMs") (ELit (LInt 0)))) (EApp (EApp (EVar "balOrcMakespan") (EFieldAccess (EVar "p") "buildJobs")) (EVar "orcs")))) (fa "cwaitMs" (EIf (EVar "o") (EVar "wait") (ELit (LInt 0)))))) (EApp (EApp (EApp (EApp (EVar "balCands") (EVar "s")) (EVar "wait")) (EVar "base")) (EVar "gs"))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "balRows" (TyFun (TyCon "Price") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "RunRecord")) (TyFun (TyApp (TyCon "List") (TyCon "Shard")) (TyApp (TyCon "List") (TyCon "Row")))))))
(DFunDef false "balRows" (PWild PWild PWild (PList)) (EListLit))
(DFunDef false "balRows" ((PVar "p") (PVar "wait") (PVar "runs") (PCons (PVar "s") (PVar "ss"))) (EBlock (DoLet false false (PVar "j") (EApp (EApp (EVar "balJobsFor") (EFieldAccess (EVar "s") "name")) (EVar "runs"))) (DoExpr (EBinOp "::" (ERecordCreate "Row" ((fa "rname" (EFieldAccess (EVar "s") "name")) (fa "rwasm" (EFieldAccess (EVar "s") "wasmArm")) (fa "roracle" (EFieldAccess (EVar "s") "oracleJob")) (fa "rwaitMs" (EIf (EFieldAccess (EVar "s") "oracleJob") (EVar "wait") (ELit (LInt 0)))) (fa "rclosed" (EFieldAccess (EVar "s") "fullCores")) (fa "rload" (EFieldAccess (EVar "p") "fixedMs")) (fa "rcount" (ELit (LInt 0))) (fa "rjobs" (EVar "j")) (fa "rbuckets" (EApp (EVar "balZeros") (EVar "j"))) (fa "rgateMs" (ELit (LInt 0))) (fa "rorcs" (EListLit)) (fa "rorcMs" (ELit (LInt 0))) (fa "rwasmOn" (EVar "False")) (fa "rprice" (EVar "p")))) (EApp (EApp (EApp (EApp (EVar "balRows") (EVar "p")) (EVar "wait")) (EVar "runs")) (EVar "ss"))))))
(DTypeSig false "balJobsFor" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "RunRecord")) (TyCon "Int"))))
(DFunDef false "balJobsFor" ((PVar "n") (PVar "runs")) (EMatch (EApp (EApp (EVar "latestRunForShard") (EVar "n")) (EVar "runs")) (arm (PCon "Some" (PVar "r")) () (EMatch (EFieldAccess (EVar "r") "parallel") (arm (PCon "Some" (PCon "False")) () (ELit (LInt 1))) (arm PWild () (EMatch (EFieldAccess (EVar "r") "jobs") (arm (PCon "Some" (PVar "j")) ((GBool (EBinOp ">=" (EVar "j") (ELit (LInt 1))))) (EVar "j")) (arm PWild () (EApp (EApp (EVar "balAnyJobs") (EVar "runs")) (ELit (LInt 1)))))))) (arm (PCon "None") () (EApp (EApp (EVar "balAnyJobs") (EVar "runs")) (ELit (LInt 1))))))
(DTypeSig false "balAnyJobs" (TyFun (TyApp (TyCon "List") (TyCon "RunRecord")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "balAnyJobs" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "balAnyJobs" ((PCons (PVar "r") (PVar "rs")) (PVar "acc")) (EMatch (EFieldAccess (EVar "r") "jobs") (arm (PCon "Some" (PVar "j")) ((GBool (EBinOp ">=" (EVar "j") (ELit (LInt 1))))) (EApp (EApp (EVar "balAnyJobs") (EVar "rs")) (EVar "j"))) (arm PWild () (EApp (EApp (EVar "balAnyJobs") (EVar "rs")) (EVar "acc")))))
(DTypeSig false "balJobsIsFallback" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "RunRecord")) (TyCon "Bool"))))
(DFunDef false "balJobsIsFallback" ((PVar "n") (PVar "runs")) (EMatch (EApp (EApp (EVar "latestRunForShard") (EVar "n")) (EVar "runs")) (arm (PCon "Some" (PVar "r")) () (EMatch (EFieldAccess (EVar "r") "jobs") (arm (PCon "Some" (PVar "j")) ((GBool (EBinOp ">=" (EVar "j") (ELit (LInt 1))))) (EVar "False")) (arm PWild () (EVar "True")))) (arm (PCon "None") () (EVar "True"))))
(DTypeSig false "balZeros" (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "balZeros" ((PVar "n")) (EIf (EBinOp "<=" (EVar "n") (ELit (LInt 0))) (EListLit) (EIf (EVar "otherwise") (EBinOp "::" (ELit (LInt 0)) (EApp (EVar "balZeros") (EBinOp "-" (EVar "n") (ELit (LInt 1))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "candBefore" (TyFun (TyCon "Cand") (TyFun (TyCon "Cand") (TyCon "Bool"))))
(DFunDef false "candBefore" ((PVar "a") (PVar "b")) (EIf (EBinOp "/=" (EFieldAccess (EVar "a") "cms") (EFieldAccess (EVar "b") "cms")) (EBinOp ">" (EFieldAccess (EVar "a") "cms") (EFieldAccess (EVar "b") "cms")) (EIf (EVar "otherwise") (EBinOp "<" (EFieldAccess (EVar "a") "cname") (EFieldAccess (EVar "b") "cname")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "balSortCands" (TyFun (TyApp (TyCon "List") (TyCon "Cand")) (TyApp (TyCon "List") (TyCon "Cand"))))
(DFunDef false "balSortCands" ((PList)) (EListLit))
(DFunDef false "balSortCands" ((PCons (PVar "x") (PList))) (EBinOp "::" (EVar "x") (EListLit)))
(DFunDef false "balSortCands" ((PVar "xs")) (EBlock (DoLet false false (PTuple (PVar "l") (PVar "r")) (EApp (EApp (EApp (EVar "balHalve") (EVar "xs")) (EListLit)) (EListLit))) (DoExpr (EApp (EApp (EVar "balMergeCands") (EApp (EVar "balSortCands") (EVar "l"))) (EApp (EVar "balSortCands") (EVar "r"))))))
(DTypeSig false "balHalve" (TyFun (TyApp (TyCon "List") (TyCon "Cand")) (TyFun (TyApp (TyCon "List") (TyCon "Cand")) (TyFun (TyApp (TyCon "List") (TyCon "Cand")) (TyTuple (TyApp (TyCon "List") (TyCon "Cand")) (TyApp (TyCon "List") (TyCon "Cand")))))))
(DFunDef false "balHalve" ((PList) (PVar "a") (PVar "b")) (ETuple (EVar "a") (EVar "b")))
(DFunDef false "balHalve" ((PCons (PVar "x") (PVar "xs")) (PVar "a") (PVar "b")) (EApp (EApp (EApp (EVar "balHalve") (EVar "xs")) (EVar "b")) (EBinOp "::" (EVar "x") (EVar "a"))))
(DTypeSig false "balMergeCands" (TyFun (TyApp (TyCon "List") (TyCon "Cand")) (TyFun (TyApp (TyCon "List") (TyCon "Cand")) (TyApp (TyCon "List") (TyCon "Cand")))))
(DFunDef false "balMergeCands" ((PList) (PVar "ys")) (EVar "ys"))
(DFunDef false "balMergeCands" ((PVar "xs") (PList)) (EVar "xs"))
(DFunDef false "balMergeCands" ((PCons (PVar "x") (PVar "xs")) (PCons (PVar "y") (PVar "ys"))) (EIf (EApp (EApp (EVar "candBefore") (EVar "x")) (EVar "y")) (EBinOp "::" (EVar "x") (EApp (EApp (EVar "balMergeCands") (EVar "xs")) (EBinOp "::" (EVar "y") (EVar "ys")))) (EIf (EVar "otherwise") (EBinOp "::" (EVar "y") (EApp (EApp (EVar "balMergeCands") (EBinOp "::" (EVar "x") (EVar "xs"))) (EVar "ys"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "balPick" (TyFun (TyCon "Cand") (TyFun (TyApp (TyCon "List") (TyCon "Row")) (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "balPick" ((PVar "c") (PVar "rs")) (EApp (EApp (EApp (EVar "balPickGo") (EVar "c")) (EVar "rs")) (EVar "None")))
(DTypeSig false "balPickGo" (TyFun (TyCon "Cand") (TyFun (TyApp (TyCon "List") (TyCon "Row")) (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyTuple (TyCon "Int") (TyCon "Int")))) (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "balPickGo" (PWild (PList) (PCon "None")) (EVar "None"))
(DFunDef false "balPickGo" (PWild (PList) (PCon "Some" (PTuple (PVar "n") PWild))) (EApp (EVar "Some") (EVar "n")))
(DFunDef false "balPickGo" ((PVar "c") (PCons (PVar "r") (PVar "rs")) (PVar "best")) (EIf (EFieldAccess (EVar "r") "rclosed") (EApp (EApp (EApp (EVar "balPickGo") (EVar "c")) (EVar "rs")) (EVar "best")) (EIf (EApp (EVar "not") (EApp (EApp (EVar "balRowOffers") (EVar "c")) (EVar "r"))) (EApp (EApp (EApp (EVar "balPickGo") (EVar "c")) (EVar "rs")) (EVar "best")) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "k") (ETuple (EApp (EApp (EVar "balDoneWith") (EVar "c")) (EVar "r")) (EApp (EApp (EVar "balKey") (EVar "c")) (EVar "r")))) (DoExpr (EMatch (EVar "best") (arm (PCon "None") () (EApp (EApp (EApp (EVar "balPickGo") (EVar "c")) (EVar "rs")) (EApp (EVar "Some") (ETuple (EFieldAccess (EVar "r") "rname") (EVar "k"))))) (arm (PCon "Some" (PTuple PWild (PVar "bk"))) () (EIf (EApp (EApp (EVar "balKeyBefore") (EVar "k")) (EVar "bk")) (EApp (EApp (EApp (EVar "balPickGo") (EVar "c")) (EVar "rs")) (EApp (EVar "Some") (ETuple (EFieldAccess (EVar "r") "rname") (EVar "k")))) (EApp (EApp (EApp (EVar "balPickGo") (EVar "c")) (EVar "rs")) (EVar "best"))))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "balKeyBefore" (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyCon "Bool"))))
(DFunDef false "balKeyBefore" ((PTuple (PVar "a") (PVar "b")) (PTuple (PVar "c") (PVar "d"))) (EBinOp "||" (EBinOp "<" (EVar "a") (EVar "c")) (EBinOp "&&" (EBinOp "==" (EVar "a") (EVar "c")) (EBinOp "<" (EVar "b") (EVar "d")))))
(DTypeSig false "balDoneWith" (TyFun (TyCon "Cand") (TyFun (TyCon "Row") (TyCon "Int"))))
(DFunDef false "balDoneWith" ((PVar "c") (PVar "r")) (EApp (EVar "balDone") (EApp (EApp (EVar "balRowAdd") (EVar "c")) (EVar "r"))))
(DTypeSig false "balRowOffers" (TyFun (TyCon "Cand") (TyFun (TyCon "Row") (TyCon "Bool"))))
(DFunDef false "balRowOffers" ((PVar "c") (PVar "r")) (EBinOp "&&" (EBinOp "||" (EApp (EVar "not") (EFieldAccess (EVar "c") "needsWasm")) (EFieldAccess (EVar "r") "rwasm")) (EBinOp "||" (EApp (EVar "not") (EFieldAccess (EVar "c") "needsOracleJob")) (EFieldAccess (EVar "r") "roracle"))))
(DTypeSig false "balKey" (TyFun (TyCon "Cand") (TyFun (TyCon "Row") (TyCon "Int"))))
(DFunDef false "balKey" ((PVar "c") (PVar "r")) (EBinOp "+" (EApp (EVar "balDone") (EVar "r")) (EApp (EApp (EVar "balCharge") (EVar "c")) (EVar "r"))))
(DTypeSig false "balDone" (TyFun (TyCon "Row") (TyCon "Int")))
(DFunDef false "balDone" ((PVar "r")) (EBinOp "+" (EFieldAccess (EVar "r") "rwaitMs") (EFieldAccess (EVar "r") "rload")))
(DTypeSig false "balCharge" (TyFun (TyCon "Cand") (TyFun (TyCon "Row") (TyCon "Int"))))
(DFunDef false "balCharge" ((PVar "c") (PVar "r")) (EBlock (DoLet false false (PVar "wasm") (EIf (EBinOp "&&" (EBinOp "&&" (EFieldAccess (EVar "r") "rwasm") (EFieldAccess (EVar "c") "cwasmOrc")) (EApp (EVar "not") (EFieldAccess (EVar "r") "rwasmOn"))) (EFieldAccess (EFieldAccess (EVar "r") "rprice") "wasmMs") (ELit (LInt 0)))) (DoExpr (EIf (EApp (EApp (EVar "balAllBuilt") (EFieldAccess (EVar "c") "corcs")) (EFieldAccess (EVar "r") "rorcs")) (EVar "wasm") (EBinOp "+" (EBinOp "-" (EApp (EApp (EVar "balOrcMakespan") (EFieldAccess (EFieldAccess (EVar "r") "rprice") "buildJobs")) (EApp (EApp (EVar "balUnionOrcs") (EFieldAccess (EVar "c") "corcs")) (EFieldAccess (EVar "r") "rorcs"))) (EFieldAccess (EVar "r") "rorcMs")) (EVar "wasm"))))))
(DTypeSig false "balAllBuilt" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyCon "Bool"))))
(DFunDef false "balAllBuilt" ((PList) PWild) (EVar "True"))
(DFunDef false "balAllBuilt" ((PCons (PTuple (PVar "n") PWild) (PVar "os")) (PVar "have")) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EVar "have")) (arm (PCon "Some" PWild) () (EApp (EApp (EVar "balAllBuilt") (EVar "os")) (EVar "have"))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "balUnionOrcs" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))))))
(DFunDef false "balUnionOrcs" ((PVar "os") (PVar "have")) (EApp (EApp (EApp (EVar "balUnionOrcsGo") (EVar "os")) (EVar "have")) (EApp (EVar "S.fromList") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "have")))))
(DTypeSig false "balUnionOrcsGo" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyApp (TyCon "S.Set") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int")))))))
(DFunDef false "balUnionOrcsGo" ((PList) (PVar "have") PWild) (EVar "have"))
(DFunDef false "balUnionOrcsGo" ((PCons (PTuple (PVar "n") (PVar "ms")) (PVar "os")) (PVar "have") (PVar "names")) (EIf (EApp (EApp (EVar "S.has") (EVar "n")) (EVar "names")) (EApp (EApp (EApp (EVar "balUnionOrcsGo") (EVar "os")) (EVar "have")) (EVar "names")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "balUnionOrcsGo") (EVar "os")) (EBinOp "::" (ETuple (EVar "n") (EVar "ms")) (EVar "have"))) (EApp (EApp (EVar "S.insert") (EVar "n")) (EVar "names"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "balPickStable" (TyFun (TyCon "Cand") (TyFun (TyApp (TyCon "List") (TyCon "Row")) (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "balPickStable" ((PVar "c") (PVar "rs")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "balPick") (EVar "c")) (EVar "rs"))) (ELam ((PVar "best")) (EIf (EApp (EApp (EApp (EVar "balStays") (EVar "c")) (EVar "best")) (EVar "rs")) (EApp (EVar "Some") (EFieldAccess (EVar "c") "curRow")) (EApp (EVar "Some") (EVar "best"))))))
(DTypeSig false "balStays" (TyFun (TyCon "Cand") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Row")) (TyCon "Bool")))))
(DFunDef false "balStays" ((PVar "c") (PVar "best") (PVar "rs")) (EIf (EBinOp "==" (EFieldAccess (EVar "c") "curRow") (EVar "best")) (EVar "True") (EIf (EApp (EVar "not") (EApp (EApp (EVar "balRowTakes") (EVar "c")) (EVar "rs"))) (EVar "False") (EIf (EVar "otherwise") (EBinOp "&&" (EApp (EApp (EVar "balWithinSlack") (EApp (EApp (EApp (EVar "balRowKey") (EVar "c")) (EFieldAccess (EVar "c") "curRow")) (EVar "rs"))) (EApp (EApp (EApp (EVar "balRowKey") (EVar "c")) (EVar "best")) (EVar "rs"))) (EApp (EApp (EVar "balWithinSlack") (EApp (EApp (EApp (EVar "balRowDoneWith") (EVar "c")) (EFieldAccess (EVar "c") "curRow")) (EVar "rs"))) (EApp (EApp (EApp (EVar "balRowDoneWith") (EVar "c")) (EVar "best")) (EVar "rs")))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "balWithinSlack" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "balWithinSlack" ((PVar "held") (PVar "picked")) (EBinOp "<=" (EBinOp "*" (EVar "held") (ELit (LInt 100))) (EBinOp "*" (EVar "picked") (EBinOp "+" (ELit (LInt 100)) (EVar "balStabPct")))))
(DTypeSig false "balRowDoneWith" (TyFun (TyCon "Cand") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Row")) (TyCon "Int")))))
(DFunDef false "balRowDoneWith" ((PVar "c") (PVar "n") (PVar "rs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit (LInt 0))) (clause ((PCons (PVar "r") (PVar "rs"))) (EIf (EBinOp "==" (EFieldAccess (EVar "r") "rname") (EVar "n")) (EApp (EApp (EVar "balDoneWith") (EVar "c")) (EVar "r")) (EIf (EVar "otherwise") (EApp (EVar "go") (EVar "rs")) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "rs0"))))
(DTypeSig false "balRowTakes" (TyFun (TyCon "Cand") (TyFun (TyApp (TyCon "List") (TyCon "Row")) (TyCon "Bool"))))
(DFunDef false "balRowTakes" (PWild (PList)) (EVar "False"))
(DFunDef false "balRowTakes" ((PVar "c") (PCons (PVar "r") (PVar "rs"))) (EIf (EBinOp "==" (EFieldAccess (EVar "r") "rname") (EFieldAccess (EVar "c") "curRow")) (EBinOp "&&" (EApp (EVar "not") (EFieldAccess (EVar "r") "rclosed")) (EApp (EApp (EVar "balRowOffers") (EVar "c")) (EVar "r"))) (EIf (EVar "otherwise") (EApp (EApp (EVar "balRowTakes") (EVar "c")) (EVar "rs")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "balRowKey" (TyFun (TyCon "Cand") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Row")) (TyCon "Int")))))
(DFunDef false "balRowKey" ((PVar "c") (PVar "n") (PVar "rs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit (LInt 0))) (clause ((PCons (PVar "r") (PVar "rs"))) (EIf (EBinOp "==" (EFieldAccess (EVar "r") "rname") (EVar "n")) (EApp (EApp (EVar "balKey") (EVar "c")) (EVar "r")) (EIf (EVar "otherwise") (EApp (EVar "go") (EVar "rs")) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "rs0"))))
(DTypeSig false "balAdd" (TyFun (TyCon "String") (TyFun (TyCon "Cand") (TyFun (TyApp (TyCon "List") (TyCon "Row")) (TyApp (TyCon "List") (TyCon "Row"))))))
(DFunDef false "balAdd" (PWild PWild (PList)) (EListLit))
(DFunDef false "balAdd" ((PVar "n") (PVar "c") (PCons (PVar "r") (PVar "rs"))) (EIf (EBinOp "==" (EFieldAccess (EVar "r") "rname") (EVar "n")) (EBinOp "::" (EApp (EApp (EVar "balRowAdd") (EVar "c")) (EVar "r")) (EVar "rs")) (EIf (EVar "otherwise") (EBinOp "::" (EVar "r") (EApp (EApp (EApp (EVar "balAdd") (EVar "n")) (EVar "c")) (EVar "rs"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "balRowAdd" (TyFun (TyCon "Cand") (TyFun (TyCon "Row") (TyCon "Row"))))
(DFunDef false "balRowAdd" ((PVar "c") (PVar "r")) (EBlock (DoLet false false (PVar "bs") (EApp (EApp (EVar "balBucketAdd") (EFieldAccess (EVar "c") "cms")) (EFieldAccess (EVar "r") "rbuckets"))) (DoLet false false (PVar "orcs") (EIf (EApp (EApp (EVar "balAllBuilt") (EFieldAccess (EVar "c") "corcs")) (EFieldAccess (EVar "r") "rorcs")) (EFieldAccess (EVar "r") "rorcs") (EApp (EApp (EVar "balUnionOrcs") (EFieldAccess (EVar "c") "corcs")) (EFieldAccess (EVar "r") "rorcs")))) (DoLet false false (PVar "orcMs") (EIf (EApp (EApp (EVar "balAllBuilt") (EFieldAccess (EVar "c") "corcs")) (EFieldAccess (EVar "r") "rorcs")) (EFieldAccess (EVar "r") "rorcMs") (EApp (EApp (EVar "balOrcMakespan") (EFieldAccess (EFieldAccess (EVar "r") "rprice") "buildJobs")) (EVar "orcs")))) (DoLet false false (PVar "r2") (EVariantUpdate "Row" (EVar "r") ((fa "rbuckets" (EVar "bs")) (fa "rgateMs" (EApp (EVar "balMaxL") (EVar "bs"))) (fa "rorcs" (EVar "orcs")) (fa "rorcMs" (EVar "orcMs")) (fa "rwasmOn" (EBinOp "||" (EFieldAccess (EVar "r") "rwasmOn") (EBinOp "&&" (EFieldAccess (EVar "r") "rwasm") (EFieldAccess (EVar "c") "cwasmOrc")))) (fa "rcount" (EBinOp "+" (EFieldAccess (EVar "r") "rcount") (ELit (LInt 1))))))) (DoExpr (EVariantUpdate "Row" (EVar "r2") ((fa "rload" (EApp (EVar "balLoadOf") (EVar "r2"))))))))
(DTypeSig false "balLoadOf" (TyFun (TyCon "Row") (TyCon "Int")))
(DFunDef false "balLoadOf" ((PVar "r")) (EBinOp "+" (EBinOp "+" (EBinOp "+" (EFieldAccess (EFieldAccess (EVar "r") "rprice") "fixedMs") (EIf (EFieldAccess (EVar "r") "rwasmOn") (EFieldAccess (EFieldAccess (EVar "r") "rprice") "wasmMs") (ELit (LInt 0)))) (EFieldAccess (EVar "r") "rorcMs")) (EFieldAccess (EVar "r") "rgateMs")))
(DTypeSig false "balBucketAdd" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "balBucketAdd" ((PVar "ms") (PList)) (EBinOp "::" (EVar "ms") (EListLit)))
(DFunDef false "balBucketAdd" ((PVar "ms") (PVar "bs")) (EApp (EApp (EApp (EVar "balBucketPut") (EVar "ms")) (EApp (EVar "balMinL") (EVar "bs"))) (EVar "bs")))
(DTypeSig false "balBucketPut" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int"))))))
(DFunDef false "balBucketPut" (PWild PWild (PList)) (EListLit))
(DFunDef false "balBucketPut" ((PVar "ms") (PVar "m") (PCons (PVar "b") (PVar "bs"))) (EIf (EBinOp "==" (EVar "b") (EVar "m")) (EBinOp "::" (EBinOp "+" (EVar "b") (EVar "ms")) (EVar "bs")) (EIf (EVar "otherwise") (EBinOp "::" (EVar "b") (EApp (EApp (EApp (EVar "balBucketPut") (EVar "ms")) (EVar "m")) (EVar "bs"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "balMinL" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Int")))
(DFunDef false "balMinL" ((PList)) (ELit (LInt 0)))
(DFunDef false "balMinL" ((PCons (PVar "x") (PList))) (EVar "x"))
(DFunDef false "balMinL" ((PCons (PVar "x") (PVar "xs"))) (EApp (EApp (EVar "minI") (EVar "x")) (EApp (EVar "balMinL") (EVar "xs"))))
(DTypeSig false "balMaxL" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Int")))
(DFunDef false "balMaxL" ((PList)) (ELit (LInt 0)))
(DFunDef false "balMaxL" ((PCons (PVar "x") (PVar "xs"))) (EApp (EApp (EVar "maxI") (EVar "x")) (EApp (EVar "balMaxL") (EVar "xs"))))
(DTypeSig false "balPlace" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Cand")) (TyFun (TyApp (TyCon "List") (TyCon "Row")) (TyFun (TyApp (TyCon "List") (TyCon "Place")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyApp (TyCon "List") (TyCon "Place")) (TyApp (TyCon "List") (TyCon "Row")))))))))
(DFunDef false "balPlace" (PWild (PList) (PVar "rs") (PVar "acc")) (EApp (EVar "Ok") (ETuple (EApp (EVar "reverseL") (EVar "acc")) (EVar "rs"))))
(DFunDef false "balPlace" ((PVar "stab") (PCons (PVar "c") (PVar "cs")) (PVar "rs") (PVar "acc")) (EMatch (EIf (EVar "stab") (EApp (EApp (EVar "balPickStable") (EVar "c")) (EVar "rs")) (EApp (EApp (EVar "balPick") (EVar "c")) (EVar "rs"))) (arm (PCon "None") () (EApp (EVar "Err") (EApp (EApp (EVar "balNoRow") (EVar "c")) (EVar "rs")))) (arm (PCon "Some" (PVar "rn")) () (EApp (EApp (EApp (EApp (EVar "balPlace") (EVar "stab")) (EVar "cs")) (EApp (EApp (EApp (EVar "balAdd") (EVar "rn")) (EVar "c")) (EVar "rs"))) (EBinOp "::" (ERecordCreate "Place" ((fa "pname" (EFieldAccess (EVar "c") "cname")) (fa "pfrom" (EFieldAccess (EVar "c") "curRow")) (fa "pto" (EVar "rn")))) (EVar "acc"))))))
(DTypeSig false "balNoRow" (TyFun (TyCon "Cand") (TyFun (TyApp (TyCon "List") (TyCon "Row")) (TyCon "String"))))
(DFunDef false "balNoRow" ((PVar "c") (PVar "rs")) (EIf (EApp (EVar "not") (EFieldAccess (EVar "c") "needsOracleJob")) (EApp (EVar "stringConcat") (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate balance: no row can run '")) (EApp (EVar "$core.display") (EFieldAccess (EVar "c") "cname"))) (ELit (LString "'.\n"))) (ELit (LString "  It needs the Wasm toolchain (wasm-tools / node), and every row with\n")) (ELit (LString "  wasm_arm = true is closed to the packer (full_cores).  Wasm rows: ")) (EApp (EVar "joinSpace") (EApp (EVar "balWasmRowNames") (EVar "rs"))) (ELit (LString "\n")))) (EIf (EApp (EVar "not") (EFieldAccess (EVar "c") "needsWasm")) (EApp (EVar "stringConcat") (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate balance: no row can run '")) (EApp (EVar "$core.display") (EFieldAccess (EVar "c") "cname"))) (ELit (LString "'.\n"))) (ELit (LString "  It reads an oracle the oracle job builds, and no open row has\n")) (ELit (LString "  oracle_job = true.  Rows with oracle_job = true: ")) (EApp (EVar "joinSpace") (EApp (EVar "balOracleRowNames") (EVar "rs"))) (ELit (LString "\n")))) (EIf (EVar "otherwise") (EApp (EVar "stringConcat") (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate balance: no row can run '")) (EApp (EVar "$core.display") (EFieldAccess (EVar "c") "cname"))) (ELit (LString "'.\n"))) (ELit (LString "  It needs the Wasm toolchain (wasm-tools / node) and reads an oracle the\n")) (ELit (LString "  oracle job builds, and no open row has both wasm_arm = true and\n")) (ELit (LString "  oracle_job = true.  Wasm rows: ")) (EApp (EVar "joinSpace") (EApp (EVar "balWasmRowNames") (EVar "rs"))) (ELit (LString ".  Rows with oracle_job = true: ")) (EApp (EVar "joinSpace") (EApp (EVar "balOracleRowNames") (EVar "rs"))) (ELit (LString "\n")))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "balWasmRowNames" (TyFun (TyApp (TyCon "List") (TyCon "Row")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "balWasmRowNames" ((PList)) (EListLit))
(DFunDef false "balWasmRowNames" ((PCons (PVar "r") (PVar "rs"))) (EIf (EFieldAccess (EVar "r") "rwasm") (EBinOp "::" (EFieldAccess (EVar "r") "rname") (EApp (EVar "balWasmRowNames") (EVar "rs"))) (EIf (EVar "otherwise") (EApp (EVar "balWasmRowNames") (EVar "rs")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "balOracleRowNames" (TyFun (TyApp (TyCon "List") (TyCon "Row")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "balOracleRowNames" ((PList)) (EListLit))
(DFunDef false "balOracleRowNames" ((PCons (PVar "r") (PVar "rs"))) (EIf (EFieldAccess (EVar "r") "roracle") (EBinOp "::" (EFieldAccess (EVar "r") "rname") (EApp (EVar "balOracleRowNames") (EVar "rs"))) (EIf (EVar "otherwise") (EApp (EVar "balOracleRowNames") (EVar "rs")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "balSeedClosed" (TyFun (TyApp (TyCon "List") (TyCon "Cand")) (TyFun (TyApp (TyCon "List") (TyCon "Row")) (TyFun (TyApp (TyCon "List") (TyCon "Place")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyApp (TyCon "List") (TyCon "Place")) (TyApp (TyCon "List") (TyCon "Row"))))))))
(DFunDef false "balSeedClosed" ((PList) (PVar "rs") (PVar "acc")) (EApp (EVar "Ok") (ETuple (EApp (EVar "reverseL") (EVar "acc")) (EVar "rs"))))
(DFunDef false "balSeedClosed" ((PCons (PVar "c") (PVar "cs")) (PVar "rs") (PVar "acc")) (EIf (EApp (EVar "not") (EApp (EApp (EVar "balIsClosed") (EFieldAccess (EVar "c") "curRow")) (EVar "rs"))) (EApp (EApp (EApp (EVar "balSeedClosed") (EVar "cs")) (EVar "rs")) (EVar "acc")) (EIf (EBinOp "&&" (EFieldAccess (EVar "c") "needsWasm") (EApp (EVar "not") (EApp (EApp (EVar "balRowIsWasm") (EFieldAccess (EVar "c") "curRow")) (EVar "rs")))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate balance: '")) (EApp (EVar "$core.display") (EFieldAccess (EVar "c") "cname"))) (ELit (LString "' needs the Wasm toolchain but is pinned to row '"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "c") "curRow"))) (ELit (LString "', which has wasm_arm = false")))) (EIf (EBinOp "&&" (EFieldAccess (EVar "c") "needsOracleJob") (EApp (EVar "not") (EApp (EApp (EVar "balRowHasOracle") (EFieldAccess (EVar "c") "curRow")) (EVar "rs")))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate balance: '")) (EApp (EVar "$core.display") (EFieldAccess (EVar "c") "cname"))) (ELit (LString "' reads an oracle the oracle job builds but is pinned to row '"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "c") "curRow"))) (ELit (LString "', which has oracle_job = false")))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "balSeedClosed") (EVar "cs")) (EApp (EApp (EApp (EVar "balAdd") (EFieldAccess (EVar "c") "curRow")) (EVar "c")) (EVar "rs"))) (EBinOp "::" (ERecordCreate "Place" ((fa "pname" (EFieldAccess (EVar "c") "cname")) (fa "pfrom" (EFieldAccess (EVar "c") "curRow")) (fa "pto" (EFieldAccess (EVar "c") "curRow")))) (EVar "acc"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig false "balIsClosed" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Row")) (TyCon "Bool"))))
(DFunDef false "balIsClosed" (PWild (PList)) (EVar "False"))
(DFunDef false "balIsClosed" ((PVar "n") (PCons (PVar "r") (PVar "rs"))) (EIf (EBinOp "==" (EFieldAccess (EVar "r") "rname") (EVar "n")) (EFieldAccess (EVar "r") "rclosed") (EIf (EVar "otherwise") (EApp (EApp (EVar "balIsClosed") (EVar "n")) (EVar "rs")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "balRowIsWasm" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Row")) (TyCon "Bool"))))
(DFunDef false "balRowIsWasm" (PWild (PList)) (EVar "False"))
(DFunDef false "balRowIsWasm" ((PVar "n") (PCons (PVar "r") (PVar "rs"))) (EIf (EBinOp "==" (EFieldAccess (EVar "r") "rname") (EVar "n")) (EFieldAccess (EVar "r") "rwasm") (EIf (EVar "otherwise") (EApp (EApp (EVar "balRowIsWasm") (EVar "n")) (EVar "rs")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "balRowHasOracle" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Row")) (TyCon "Bool"))))
(DFunDef false "balRowHasOracle" (PWild (PList)) (EVar "False"))
(DFunDef false "balRowHasOracle" ((PVar "n") (PCons (PVar "r") (PVar "rs"))) (EIf (EBinOp "==" (EFieldAccess (EVar "r") "rname") (EVar "n")) (EFieldAccess (EVar "r") "roracle") (EIf (EVar "otherwise") (EApp (EApp (EVar "balRowHasOracle") (EVar "n")) (EVar "rs")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "balPinErrors" (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyFun (TyApp (TyCon "List") (TyCon "Shard")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "balPinErrors" (PWild (PList)) (EListLit))
(DFunDef false "balPinErrors" ((PVar "gs") (PCons (PVar "s") (PVar "ss"))) (EIf (EBinOp "&&" (EApp (EVar "not") (EFieldAccess (EVar "s") "fullCores")) (EApp (EVar "isNonEmptyL") (EFieldAccess (EVar "s") "pinned"))) (EBinOp "::" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "row '")) (EApp (EVar "$core.display") (EFieldAccess (EVar "s") "name"))) (ELit (LString "': pinned_gates is non-empty ("))) (EApp (EVar "$core.display") (EApp (EVar "joinSpace") (EFieldAccess (EVar "s") "pinned")))) (ELit (LString ") on an OPEN row (full_cores = false); only a closed row's membership is declared, an open row's is the packer's output"))) (EApp (EApp (EVar "balPinErrors") (EVar "gs")) (EVar "ss"))) (EIf (EApp (EVar "not") (EFieldAccess (EVar "s") "fullCores")) (EApp (EApp (EVar "balPinErrors") (EVar "gs")) (EVar "ss")) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "members") (EApp (EApp (EVar "balRowMembers") (EFieldAccess (EVar "s") "name")) (EVar "gs"))) (DoExpr (EBinOp "++" (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "balPinMissing") (EFieldAccess (EVar "s") "name")) (EVar "gs")) (EFieldAccess (EVar "s") "pinned")) (EVar "members")) (EApp (EApp (EApp (EVar "balPinExtra") (EFieldAccess (EVar "s") "name")) (EFieldAccess (EVar "s") "pinned")) (EVar "members"))) (EApp (EApp (EVar "balPinErrors") (EVar "gs")) (EVar "ss"))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "balRowMembers" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "balRowMembers" (PWild (PList)) (EListLit))
(DFunDef false "balRowMembers" ((PVar "n") (PCons (PVar "g") (PVar "gs"))) (EIf (EBinOp "==" (EFieldAccess (EVar "g") "shard") (EVar "n")) (EBinOp "::" (EFieldAccess (EVar "g") "name") (EApp (EApp (EVar "balRowMembers") (EVar "n")) (EVar "gs"))) (EIf (EVar "otherwise") (EApp (EApp (EVar "balRowMembers") (EVar "n")) (EVar "gs")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "balPinMissing" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "balPinMissing" (PWild PWild (PList) PWild) (EListLit))
(DFunDef false "balPinMissing" ((PVar "n") (PVar "gs") (PCons (PVar "p") (PVar "ps")) (PVar "members")) (EIf (EApp (EApp (EVar "balElemStr") (EVar "p")) (EVar "members")) (EApp (EApp (EApp (EApp (EVar "balPinMissing") (EVar "n")) (EVar "gs")) (EVar "ps")) (EVar "members")) (EIf (EVar "otherwise") (EBinOp "::" (EApp (EApp (EApp (EVar "balPinPlace") (EVar "n")) (EVar "gs")) (EVar "p")) (EApp (EApp (EApp (EApp (EVar "balPinMissing") (EVar "n")) (EVar "gs")) (EVar "ps")) (EVar "members"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "balPinPlace" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "balPinPlace" ((PVar "n") (PVar "gs") (PVar "p")) (EMatch (EApp (EApp (EVar "balShardOfGate") (EVar "p")) (EVar "gs")) (arm (PCon "None") () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "row '")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "': pinned gate '"))) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString "' is not in the registry at all")))) (arm (PCon "Some" (PVar "other")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "row '")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "': pinned gate '"))) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString "' is committed on row '"))) (EApp (EVar "$core.display") (EVar "other"))) (ELit (LString "' instead"))))))
(DTypeSig false "balShardOfGate" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "balShardOfGate" (PWild (PList)) (EVar "None"))
(DFunDef false "balShardOfGate" ((PVar "n") (PCons (PVar "g") (PVar "gs"))) (EIf (EBinOp "==" (EFieldAccess (EVar "g") "name") (EVar "n")) (EApp (EVar "Some") (EFieldAccess (EVar "g") "shard")) (EIf (EVar "otherwise") (EApp (EApp (EVar "balShardOfGate") (EVar "n")) (EVar "gs")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "balPinExtra" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "balPinExtra" (PWild PWild (PList)) (EListLit))
(DFunDef false "balPinExtra" ((PVar "n") (PVar "pinned") (PCons (PVar "m") (PVar "ms"))) (EIf (EApp (EApp (EVar "balElemStr") (EVar "m")) (EVar "pinned")) (EApp (EApp (EApp (EVar "balPinExtra") (EVar "n")) (EVar "pinned")) (EVar "ms")) (EIf (EVar "otherwise") (EBinOp "::" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "row '")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "': '"))) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "' is committed on this closed row but is not in its pinned_gates"))) (EApp (EApp (EApp (EVar "balPinExtra") (EVar "n")) (EVar "pinned")) (EVar "ms"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "balElemStr" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool"))))
(DFunDef false "balElemStr" (PWild (PList)) (EVar "False"))
(DFunDef false "balElemStr" ((PVar "x") (PCons (PVar "y") (PVar "ys"))) (EIf (EBinOp "==" (EVar "x") (EVar "y")) (EVar "True") (EIf (EVar "otherwise") (EApp (EApp (EVar "balElemStr") (EVar "x")) (EVar "ys")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "balOpenCands" (TyFun (TyApp (TyCon "List") (TyCon "Cand")) (TyFun (TyApp (TyCon "List") (TyCon "Row")) (TyApp (TyCon "List") (TyCon "Cand")))))
(DFunDef false "balOpenCands" ((PList) PWild) (EListLit))
(DFunDef false "balOpenCands" ((PCons (PVar "c") (PVar "cs")) (PVar "rs")) (EIf (EApp (EApp (EVar "balIsClosed") (EFieldAccess (EVar "c") "curRow")) (EVar "rs")) (EApp (EApp (EVar "balOpenCands") (EVar "cs")) (EVar "rs")) (EIf (EVar "otherwise") (EBinOp "::" (EVar "c") (EApp (EApp (EVar "balOpenCands") (EVar "cs")) (EVar "rs"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "balTarget" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Cand")) (TyFun (TyApp (TyCon "List") (TyCon "Row")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyApp (TyCon "List") (TyCon "Place")) (TyApp (TyCon "List") (TyCon "Row"))))))))
(DFunDef false "balTarget" ((PVar "stab") (PVar "cs") (PVar "rows0")) (EBlock (DoLet false false (PVar "sorted") (EApp (EVar "balSortCands") (EVar "cs"))) (DoExpr (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "balSeedClosed") (EVar "sorted")) (EVar "rows0")) (EListLit))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "pinned") (PVar "rows1")) () (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "placed") (PVar "rows2"))) (ETuple (EBinOp "++" (EVar "pinned") (EVar "placed")) (EVar "rows2")))) (EApp (EApp (EApp (EApp (EVar "balPlace") (EVar "stab")) (EApp (EVar "balSortCands") (EApp (EApp (EVar "balOpenCands") (EVar "sorted")) (EVar "rows0")))) (EVar "rows1")) (EListLit))))))))))
(DTypeSig false "balCurrent" (TyFun (TyApp (TyCon "List") (TyCon "Cand")) (TyFun (TyApp (TyCon "List") (TyCon "Row")) (TyTuple (TyApp (TyCon "List") (TyCon "Place")) (TyApp (TyCon "List") (TyCon "Row"))))))
(DFunDef false "balCurrent" ((PList) (PVar "rs")) (ETuple (EListLit) (EVar "rs")))
(DFunDef false "balCurrent" ((PCons (PVar "c") (PVar "cs")) (PVar "rs")) (EBlock (DoLet false false (PTuple (PVar "ps") (PVar "rs2")) (EApp (EApp (EVar "balCurrent") (EVar "cs")) (EApp (EApp (EApp (EVar "balAdd") (EFieldAccess (EVar "c") "curRow")) (EVar "c")) (EVar "rs")))) (DoExpr (ETuple (EBinOp "::" (ERecordCreate "Place" ((fa "pname" (EFieldAccess (EVar "c") "cname")) (fa "pfrom" (EFieldAccess (EVar "c") "curRow")) (fa "pto" (EFieldAccess (EVar "c") "curRow")))) (EVar "ps")) (EVar "rs2")))))
(DTypeSig false "balPole" (TyFun (TyApp (TyCon "List") (TyCon "Row")) (TyCon "Int")))
(DFunDef false "balPole" ((PList)) (ELit (LInt 0)))
(DFunDef false "balPole" ((PCons (PVar "r") (PVar "rs"))) (EApp (EApp (EVar "maxI") (EApp (EVar "balDone") (EVar "r"))) (EApp (EVar "balPole") (EVar "rs"))))
(DTypeSig false "balPoleRow" (TyFun (TyApp (TyCon "List") (TyCon "Row")) (TyCon "String")))
(DFunDef false "balPoleRow" ((PVar "rs")) (EApp (EApp (EApp (EVar "balPoleRowGo") (EVar "rs")) (ELit (LString ""))) (EUnOp "-" (ELit (LInt 1)))))
(DTypeSig false "balPoleRowGo" (TyFun (TyApp (TyCon "List") (TyCon "Row")) (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "String")))))
(DFunDef false "balPoleRowGo" ((PList) (PVar "n") PWild) (EVar "n"))
(DFunDef false "balPoleRowGo" ((PCons (PVar "r") (PVar "rs")) (PVar "n") (PVar "best")) (EIf (EBinOp ">" (EApp (EVar "balDone") (EVar "r")) (EVar "best")) (EApp (EApp (EApp (EVar "balPoleRowGo") (EVar "rs")) (EFieldAccess (EVar "r") "rname")) (EApp (EVar "balDone") (EVar "r"))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "balPoleRowGo") (EVar "rs")) (EVar "n")) (EVar "best")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "balLoads" (TyFun (TyApp (TyCon "List") (TyCon "Row")) (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "balLoads" ((PVar "rs")) (EApp (EApp (EMethodRef "map") (EVar "balDone")) (EVar "rs")))
(DTypeSig false "balSortInts" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "balSortInts" ((PList)) (EListLit))
(DFunDef false "balSortInts" ((PCons (PVar "x") (PList))) (EBinOp "::" (EVar "x") (EListLit)))
(DFunDef false "balSortInts" ((PVar "xs")) (EBlock (DoLet false false (PTuple (PVar "l") (PVar "r")) (EApp (EApp (EApp (EVar "balHalveI") (EVar "xs")) (EListLit)) (EListLit))) (DoExpr (EApp (EApp (EVar "balMergeInts") (EApp (EVar "balSortInts") (EVar "l"))) (EApp (EVar "balSortInts") (EVar "r"))))))
(DTypeSig false "balHalveI" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyTuple (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int")))))))
(DFunDef false "balHalveI" ((PList) (PVar "a") (PVar "b")) (ETuple (EVar "a") (EVar "b")))
(DFunDef false "balHalveI" ((PCons (PVar "x") (PVar "xs")) (PVar "a") (PVar "b")) (EApp (EApp (EApp (EVar "balHalveI") (EVar "xs")) (EVar "b")) (EBinOp "::" (EVar "x") (EVar "a"))))
(DTypeSig false "balMergeInts" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "balMergeInts" ((PList) (PVar "ys")) (EVar "ys"))
(DFunDef false "balMergeInts" ((PVar "xs") (PList)) (EVar "xs"))
(DFunDef false "balMergeInts" ((PCons (PVar "x") (PVar "xs")) (PCons (PVar "y") (PVar "ys"))) (EIf (EBinOp "<=" (EVar "x") (EVar "y")) (EBinOp "::" (EVar "x") (EApp (EApp (EVar "balMergeInts") (EVar "xs")) (EBinOp "::" (EVar "y") (EVar "ys")))) (EIf (EVar "otherwise") (EBinOp "::" (EVar "y") (EApp (EApp (EVar "balMergeInts") (EBinOp "::" (EVar "x") (EVar "xs"))) (EVar "ys"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "balMedian" (TyFun (TyApp (TyCon "List") (TyCon "Row")) (TyCon "Int")))
(DFunDef false "balMedian" ((PVar "rs")) (EBlock (DoLet false false (PVar "v") (EApp (EVar "balSortInts") (EApp (EVar "balLoads") (EVar "rs")))) (DoLet false false (PVar "n") (EApp (EVar "listLen") (EVar "v"))) (DoExpr (EIf (EBinOp "==" (EVar "n") (ELit (LInt 0))) (ELit (LInt 0)) (EIf (EBinOp "==" (EBinOp "%" (EVar "n") (ELit (LInt 2))) (ELit (LInt 1))) (EApp (EApp (EVar "balNth") (EBinOp "/" (EVar "n") (ELit (LInt 2)))) (EVar "v")) (EBinOp "/" (EBinOp "+" (EApp (EApp (EVar "balNth") (EBinOp "-" (EBinOp "/" (EVar "n") (ELit (LInt 2))) (ELit (LInt 1)))) (EVar "v")) (EApp (EApp (EVar "balNth") (EBinOp "/" (EVar "n") (ELit (LInt 2)))) (EVar "v"))) (ELit (LInt 2))))))))
(DTypeSig false "balNth" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Int"))))
(DFunDef false "balNth" (PWild (PList)) (ELit (LInt 0)))
(DFunDef false "balNth" ((PVar "i") (PCons (PVar "x") (PVar "xs"))) (EIf (EBinOp "<=" (EVar "i") (ELit (LInt 0))) (EVar "x") (EIf (EVar "otherwise") (EApp (EApp (EVar "balNth") (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EVar "xs")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "balFloorGateMs" (TyFun (TyApp (TyCon "List") (TyCon "Cand")) (TyCon "Int")))
(DFunDef false "balFloorGateMs" ((PVar "cs")) (EApp (EVar "balCandFloorMs") (EApp (EVar "balMaxCand") (EVar "cs"))))
(DTypeSig false "balCandFloorMs" (TyFun (TyCon "Cand") (TyCon "Int")))
(DFunDef false "balCandFloorMs" ((PVar "c")) (EBinOp "+" (EBinOp "+" (EFieldAccess (EVar "c") "cwaitMs") (EFieldAccess (EVar "c") "cms")) (EFieldAccess (EVar "c") "csetupMs")))
(DTypeSig false "balFloorClosedMs" (TyFun (TyApp (TyCon "List") (TyCon "Row")) (TyCon "Int")))
(DFunDef false "balFloorClosedMs" ((PList)) (ELit (LInt 0)))
(DFunDef false "balFloorClosedMs" ((PCons (PVar "r") (PVar "rs"))) (EIf (EFieldAccess (EVar "r") "rclosed") (EApp (EApp (EVar "maxI") (EApp (EVar "balDone") (EVar "r"))) (EApp (EVar "balFloorClosedMs") (EVar "rs"))) (EIf (EVar "otherwise") (EApp (EVar "balFloorClosedMs") (EVar "rs")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "balFloorClosedRow" (TyFun (TyApp (TyCon "List") (TyCon "Row")) (TyCon "String")))
(DFunDef false "balFloorClosedRow" ((PVar "rs")) (EApp (EApp (EApp (EVar "balFloorClosedRowGo") (EVar "rs")) (ELit (LString ""))) (EUnOp "-" (ELit (LInt 1)))))
(DTypeSig false "balFloorClosedRowGo" (TyFun (TyApp (TyCon "List") (TyCon "Row")) (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "String")))))
(DFunDef false "balFloorClosedRowGo" ((PList) (PVar "n") PWild) (EVar "n"))
(DFunDef false "balFloorClosedRowGo" ((PCons (PVar "r") (PVar "rs")) (PVar "n") (PVar "best")) (EIf (EBinOp "&&" (EFieldAccess (EVar "r") "rclosed") (EBinOp ">" (EApp (EVar "balDone") (EVar "r")) (EVar "best"))) (EApp (EApp (EApp (EVar "balFloorClosedRowGo") (EVar "rs")) (EFieldAccess (EVar "r") "rname")) (EApp (EVar "balDone") (EVar "r"))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "balFloorClosedRowGo") (EVar "rs")) (EVar "n")) (EVar "best")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "balOpenWork" (TyFun (TyApp (TyCon "List") (TyCon "Cand")) (TyFun (TyApp (TyCon "List") (TyCon "Row")) (TyCon "Int"))))
(DFunDef false "balOpenWork" ((PList) PWild) (ELit (LInt 0)))
(DFunDef false "balOpenWork" ((PCons (PVar "c") (PVar "cs")) (PVar "rs")) (EIf (EApp (EApp (EVar "balIsClosed") (EFieldAccess (EVar "c") "curRow")) (EVar "rs")) (EApp (EApp (EVar "balOpenWork") (EVar "cs")) (EVar "rs")) (EIf (EVar "otherwise") (EBinOp "+" (EFieldAccess (EVar "c") "cms") (EApp (EApp (EVar "balOpenWork") (EVar "cs")) (EVar "rs"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "balOpenSlots" (TyFun (TyApp (TyCon "List") (TyCon "Row")) (TyCon "Int")))
(DFunDef false "balOpenSlots" ((PList)) (ELit (LInt 0)))
(DFunDef false "balOpenSlots" ((PCons (PVar "r") (PVar "rs"))) (EIf (EFieldAccess (EVar "r") "rclosed") (EApp (EVar "balOpenSlots") (EVar "rs")) (EIf (EVar "otherwise") (EBinOp "+" (EFieldAccess (EVar "r") "rjobs") (EApp (EVar "balOpenSlots") (EVar "rs"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "balFloorCapMs" (TyFun (TyApp (TyCon "List") (TyCon "Cand")) (TyFun (TyApp (TyCon "List") (TyCon "Row")) (TyCon "Int"))))
(DFunDef false "balFloorCapMs" ((PVar "cs") (PVar "rs")) (EMatch (EApp (EVar "balOpenSlotWaits") (EVar "rs")) (arm (PList) () (ELit (LInt 0))) (arm (PVar "sw") () (EBinOp "+" (EApp (EVar "balOpenFixed") (EVar "rs")) (EApp (EApp (EVar "balLevel") (EApp (EApp (EVar "balOpenWork") (EVar "cs")) (EVar "rs"))) (EVar "sw"))))))
(DTypeSig false "balOpenSlotWaits" (TyFun (TyApp (TyCon "List") (TyCon "Row")) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int")))))
(DFunDef false "balOpenSlotWaits" ((PList)) (EListLit))
(DFunDef false "balOpenSlotWaits" ((PCons (PVar "r") (PVar "rs"))) (EIf (EFieldAccess (EVar "r") "rclosed") (EApp (EVar "balOpenSlotWaits") (EVar "rs")) (EIf (EVar "otherwise") (EBinOp "::" (ETuple (EFieldAccess (EVar "r") "rjobs") (EFieldAccess (EVar "r") "rwaitMs")) (EApp (EVar "balOpenSlotWaits") (EVar "rs"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "balLevel" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyCon "Int"))))
(DFunDef false "balLevel" (PWild (PList)) (ELit (LInt 0)))
(DFunDef false "balLevel" ((PVar "work") (PVar "sw")) (EApp (EVar "balMinL") (EApp (EApp (EMethodRef "map") (ELam ((PTuple PWild (PVar "w"))) (EApp (EApp (EApp (EVar "balLevelFrom") (EVar "work")) (EVar "sw")) (EVar "w")))) (EVar "sw"))))
(DTypeSig false "balLevelFrom" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "balLevelFrom" ((PVar "work") (PVar "sw") (PVar "w")) (EBlock (DoLet false false (PVar "slots") (EApp (EDictApp "sum") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "j") (PVar "x"))) (EIf (EBinOp "<=" (EVar "x") (EVar "w")) (EVar "j") (ELit (LInt 0))))) (EVar "sw")))) (DoLet false false (PVar "held") (EApp (EDictApp "sum") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "j") (PVar "x"))) (EIf (EBinOp "<=" (EVar "x") (EVar "w")) (EBinOp "*" (EVar "j") (EVar "x")) (ELit (LInt 0))))) (EVar "sw")))) (DoExpr (EIf (EBinOp "<=" (EVar "slots") (ELit (LInt 0))) (ELit (LInt 0)) (EBinOp "/" (EBinOp "+" (EVar "work") (EVar "held")) (EVar "slots"))))))
(DTypeSig false "balFloorOracleMs" (TyFun (TyApp (TyCon "List") (TyCon "Cand")) (TyFun (TyApp (TyCon "List") (TyCon "Row")) (TyCon "Int"))))
(DFunDef false "balFloorOracleMs" ((PVar "cs") (PVar "rs")) (EMatch (EApp (EVar "balOracleSlotWaits") (EVar "rs")) (arm (PList) () (ELit (LInt 0))) (arm (PVar "sw") () (EBinOp "+" (EApp (EVar "balOpenFixed") (EVar "rs")) (EApp (EApp (EVar "balLevel") (EApp (EApp (EVar "balOracleWork") (EVar "cs")) (EVar "rs"))) (EVar "sw"))))))
(DTypeSig false "balOracleSlotWaits" (TyFun (TyApp (TyCon "List") (TyCon "Row")) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int")))))
(DFunDef false "balOracleSlotWaits" ((PList)) (EListLit))
(DFunDef false "balOracleSlotWaits" ((PCons (PVar "r") (PVar "rs"))) (EIf (EBinOp "||" (EFieldAccess (EVar "r") "rclosed") (EApp (EVar "not") (EFieldAccess (EVar "r") "roracle"))) (EApp (EVar "balOracleSlotWaits") (EVar "rs")) (EIf (EVar "otherwise") (EBinOp "::" (ETuple (EFieldAccess (EVar "r") "rjobs") (EFieldAccess (EVar "r") "rwaitMs")) (EApp (EVar "balOracleSlotWaits") (EVar "rs"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "balOracleWork" (TyFun (TyApp (TyCon "List") (TyCon "Cand")) (TyFun (TyApp (TyCon "List") (TyCon "Row")) (TyCon "Int"))))
(DFunDef false "balOracleWork" ((PList) PWild) (ELit (LInt 0)))
(DFunDef false "balOracleWork" ((PCons (PVar "c") (PVar "cs")) (PVar "rs")) (EIf (EBinOp "||" (EApp (EApp (EVar "balIsClosed") (EFieldAccess (EVar "c") "curRow")) (EVar "rs")) (EApp (EVar "not") (EFieldAccess (EVar "c") "needsOracleJob"))) (EApp (EApp (EVar "balOracleWork") (EVar "cs")) (EVar "rs")) (EIf (EVar "otherwise") (EBinOp "+" (EFieldAccess (EVar "c") "cms") (EApp (EApp (EVar "balOracleWork") (EVar "cs")) (EVar "rs"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "balOpenFixed" (TyFun (TyApp (TyCon "List") (TyCon "Row")) (TyCon "Int")))
(DFunDef false "balOpenFixed" ((PList)) (ELit (LInt 0)))
(DFunDef false "balOpenFixed" ((PCons (PVar "r") (PVar "rs"))) (EIf (EFieldAccess (EVar "r") "rclosed") (EApp (EVar "balOpenFixed") (EVar "rs")) (EIf (EVar "otherwise") (EFieldAccess (EFieldAccess (EVar "r") "rprice") "fixedMs") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "balFloor" (TyFun (TyApp (TyCon "List") (TyCon "Cand")) (TyFun (TyApp (TyCon "List") (TyCon "Row")) (TyCon "Int"))))
(DFunDef false "balFloor" ((PVar "cs") (PVar "rs")) (EApp (EApp (EVar "maxI") (EApp (EVar "balFloorGateMs") (EVar "cs"))) (EApp (EApp (EVar "maxI") (EApp (EVar "balFloorClosedMs") (EVar "rs"))) (EApp (EApp (EVar "maxI") (EApp (EApp (EVar "balFloorCapMs") (EVar "cs")) (EVar "rs"))) (EApp (EApp (EVar "balFloorOracleMs") (EVar "cs")) (EVar "rs"))))))
(DTypeSig false "balFloorIsGate" (TyFun (TyApp (TyCon "List") (TyCon "Cand")) (TyFun (TyApp (TyCon "List") (TyCon "Row")) (TyCon "Bool"))))
(DFunDef false "balFloorIsGate" ((PVar "cs") (PVar "rs")) (EBinOp ">=" (EApp (EVar "balFloorGateMs") (EVar "cs")) (EApp (EApp (EVar "balFloor") (EVar "cs")) (EVar "rs"))))
(DTypeSig false "balFloorLine" (TyFun (TyApp (TyCon "List") (TyCon "Cand")) (TyFun (TyApp (TyCon "List") (TyCon "Row")) (TyCon "String"))))
(DFunDef false "balFloorLine" ((PVar "cs") (PVar "rs")) (EIf (EBinOp "<=" (EApp (EApp (EVar "balFloor") (EVar "cs")) (EVar "rs")) (ELit (LInt 0))) (ELit (LString "")) (EIf (EApp (EApp (EVar "balFloorIsGate") (EVar "cs")) (EVar "rs")) (EApp (EVar "stringConcat") (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  floor: the achievable pole — set by '")) (EApp (EVar "$core.display") (EFieldAccess (EApp (EVar "balMaxCand") (EVar "cs")) "cname"))) (ELit (LString "' alone ("))) (EApp (EVar "$core.display") (EApp (EVar "balSecs") (EApp (EVar "balFloorGateMs") (EVar "cs"))))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "balFloorSetupNote") (EApp (EVar "balMaxCand") (EVar "cs"))))) (ELit (LString "), which is indivisible.\n"))) (ELit (LString "         Moving the FLOOR means that gate has to get FASTER (or be split).\n")))) (EIf (EBinOp ">=" (EApp (EVar "balFloorClosedMs") (EVar "rs")) (EApp (EApp (EVar "balFloor") (EVar "cs")) (EVar "rs"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  floor: the achievable pole — set by the closed row '")) (EApp (EVar "$core.display") (EApp (EVar "balFloorClosedRow") (EVar "rs")))) (ELit (LString "' ("))) (EApp (EVar "$core.display") (EApp (EVar "balSecs") (EApp (EVar "balFloorClosedMs") (EVar "rs"))))) (ELit (LString "), whose membership the packer cannot change.\n"))) (EIf (EBinOp ">=" (EApp (EApp (EVar "balFloorCapMs") (EVar "cs")) (EVar "rs")) (EApp (EApp (EVar "balFloor") (EVar "cs")) (EVar "rs"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  floor: the achievable pole — set by ")) (EApp (EVar "$core.display") (EApp (EVar "balSecs") (EApp (EApp (EVar "balOpenWork") (EVar "cs")) (EVar "rs"))))) (ELit (LString " of open work over "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "balOpenSlots") (EVar "rs"))))) (ELit (LString " open worker slots"))) (EApp (EVar "$core.display") (EApp (EVar "balCapWaitNote") (EVar "rs")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "balCapSetupNote") (EVar "rs")))) (ELit (LString ".\n"))) (EIf (EVar "otherwise") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  floor: the achievable pole — set by ")) (EApp (EVar "$core.display") (EApp (EVar "balSecs") (EApp (EApp (EVar "balOracleWork") (EVar "cs")) (EVar "rs"))))) (ELit (LString " of open work that reads an oracle-job oracle, over the "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EDictApp "sum") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EVar "balOracleSlotWaits") (EVar "rs"))))))) (ELit (LString " open worker slots of the rows that wait for that job"))) (EApp (EVar "$core.display") (EApp (EVar "balCapSetupNote") (EVar "rs")))) (ELit (LString ".\n"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))))
(DTypeSig false "balFloorSetupNote" (TyFun (TyCon "Cand") (TyCon "String")))
(DFunDef false "balFloorSetupNote" ((PVar "c")) (EIf (EBinOp "&&" (EBinOp "<=" (EFieldAccess (EVar "c") "csetupMs") (ELit (LInt 0))) (EBinOp "<=" (EFieldAccess (EVar "c") "cwaitMs") (ELit (LInt 0)))) (ELit (LString "")) (EIf (EBinOp "<=" (EFieldAccess (EVar "c") "cwaitMs") (ELit (LInt 0))) (EBinOp "++" (EBinOp "++" (ELit (LString ", of which ")) (EApp (EVar "$core.display") (EApp (EVar "balSecs") (EFieldAccess (EVar "c") "csetupMs")))) (ELit (LString " is setup its row cannot avoid"))) (EIf (EVar "otherwise") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString ", of which ")) (EApp (EVar "$core.display") (EApp (EVar "balSecs") (EFieldAccess (EVar "c") "csetupMs")))) (ELit (LString " is setup and "))) (EApp (EVar "$core.display") (EApp (EVar "balSecs") (EFieldAccess (EVar "c") "cwaitMs")))) (ELit (LString " the wait for the oracle job its row cannot avoid"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "balCapWaitNote" (TyFun (TyApp (TyCon "List") (TyCon "Row")) (TyCon "String")))
(DFunDef false "balCapWaitNote" ((PVar "rs")) (EMatch (EApp (EVar "balMaxL") (EBinOp "::" (ELit (LInt 0)) (EApp (EApp (EMethodRef "map") (EVar "snd")) (EApp (EVar "balOpenSlotWaits") (EVar "rs"))))) (arm (PLit (LInt 0)) () (ELit (LString ""))) (arm (PVar "w") () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString " (")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EDictApp "sum") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EVar "balOracleSlotWaits") (EVar "rs"))))))) (ELit (LString " of them free only "))) (EApp (EVar "$core.display") (EApp (EVar "balSecs") (EVar "w")))) (ELit (LString " later, after the oracle job)"))))))
(DTypeSig false "balCapSetupNote" (TyFun (TyApp (TyCon "List") (TyCon "Row")) (TyCon "String")))
(DFunDef false "balCapSetupNote" ((PVar "rs")) (EIf (EBinOp "<=" (EApp (EVar "balOpenFixed") (EVar "rs")) (ELit (LInt 0))) (ELit (LString "")) (EIf (EVar "otherwise") (EBinOp "++" (EBinOp "++" (ELit (LString ", after ")) (EApp (EVar "$core.display") (EApp (EVar "balSecs") (EApp (EVar "balOpenFixed") (EVar "rs"))))) (ELit (LString " of fixed setup"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "balFactorMilli" (TyFun (TyApp (TyCon "List") (TyCon "Cand")) (TyFun (TyApp (TyCon "List") (TyCon "Row")) (TyCon "Int"))))
(DFunDef false "balFactorMilli" ((PVar "cs") (PVar "rs")) (EBlock (DoLet false false (PVar "f") (EApp (EApp (EVar "balFloor") (EVar "cs")) (EVar "rs"))) (DoExpr (EIf (EBinOp "<=" (EVar "f") (ELit (LInt 0))) (ELit (LInt 0)) (EBinOp "/" (EBinOp "*" (EApp (EVar "balPole") (EVar "rs")) (ELit (LInt 1000))) (EVar "f"))))))
(DTypeSig false "balMaxCand" (TyFun (TyApp (TyCon "List") (TyCon "Cand")) (TyCon "Cand")))
(DFunDef false "balMaxCand" ((PList)) (ERecordCreate "Cand" ((fa "cname" (ELit (LString "(none)"))) (fa "crun" (ELit (LString ""))) (fa "curRow" (ELit (LString ""))) (fa "cms" (ELit (LInt 0))) (fa "needsWasm" (EVar "False")) (fa "needsOracleJob" (EVar "False")) (fa "corcs" (EListLit)) (fa "cwasmOrc" (EVar "False")) (fa "csetupMs" (ELit (LInt 0))) (fa "cwaitMs" (ELit (LInt 0))))))
(DFunDef false "balMaxCand" ((PCons (PVar "c") (PList))) (EVar "c"))
(DFunDef false "balMaxCand" ((PCons (PVar "c") (PVar "cs"))) (EBlock (DoLet false false (PVar "r") (EApp (EVar "balMaxCand") (EVar "cs"))) (DoExpr (EIf (EBinOp ">=" (EApp (EVar "balCandFloorMs") (EVar "c")) (EApp (EVar "balCandFloorMs") (EVar "r"))) (EVar "c") (EVar "r")))))
(DTypeSig false "balSecs" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "balSecs" ((PVar "ms")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EBinOp "/" (EVar "ms") (ELit (LInt 1000)))))) (ELit (LString "."))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EBinOp "/" (EBinOp "%" (EVar "ms") (ELit (LInt 1000))) (ELit (LInt 100)))))) (ELit (LString "s"))))
(DTypeSig false "balTenth" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "balTenth" ((PVar "pm")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EBinOp "/" (EVar "pm") (ELit (LInt 10)))))) (ELit (LString "."))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EBinOp "%" (EVar "pm") (ELit (LInt 10)))))) (ELit (LString "%"))))
(DTypeSig false "balPct1" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "balPct1" ((PVar "d") (PVar "base")) (EIf (EBinOp "<=" (EVar "base") (ELit (LInt 0))) (ELit (LString "n/a")) (EIf (EBinOp "<" (EVar "d") (ELit (LInt 0))) (EBinOp "++" (EBinOp "++" (ELit (LString "-")) (EApp (EVar "$core.display") (EApp (EVar "balTenth") (EBinOp "/" (EBinOp "*" (EBinOp "-" (ELit (LInt 0)) (EVar "d")) (ELit (LInt 1000))) (EVar "base"))))) (ELit (LString ""))) (EIf (EVar "otherwise") (EBinOp "++" (EBinOp "++" (ELit (LString "+")) (EApp (EVar "$core.display") (EApp (EVar "balTenth") (EBinOp "/" (EBinOp "*" (EVar "d") (ELit (LInt 1000))) (EVar "base"))))) (ELit (LString ""))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "balMilli" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "balMilli" ((PVar "m")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EBinOp "/" (EVar "m") (ELit (LInt 1000)))))) (ELit (LString "."))) (EApp (EVar "$core.display") (EApp (EVar "balPad3") (EBinOp "%" (EVar "m") (ELit (LInt 1000)))))) (ELit (LString ""))))
(DTypeSig false "balPad3" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "balPad3" ((PVar "n")) (EIf (EBinOp "<" (EVar "n") (ELit (LInt 10))) (EBinOp "++" (EBinOp "++" (ELit (LString "00")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString ""))) (EIf (EBinOp "<" (EVar "n") (ELit (LInt 100))) (EBinOp "++" (EBinOp "++" (ELit (LString "0")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString ""))) (EIf (EVar "otherwise") (EApp (EVar "intToString") (EVar "n")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "balPadR" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "balPadR" ((PVar "w") (PVar "s")) (EApp (EApp (EApp (EVar "padRight") (EVar "w")) (ELit (LChar " "))) (EVar "s")))
(DTypeSig false "balPadL" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "balPadL" ((PVar "w") (PVar "s")) (EApp (EApp (EApp (EVar "padLeft") (EVar "w")) (ELit (LChar " "))) (EVar "s")))
(DTypeSig false "balDelta" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "balDelta" ((PVar "d")) (EIf (EBinOp "<" (EVar "d") (ELit (LInt 0))) (EBinOp "++" (EBinOp "++" (ELit (LString "-")) (EApp (EVar "$core.display") (EApp (EVar "balSecs") (EBinOp "-" (ELit (LInt 0)) (EVar "d"))))) (ELit (LString ""))) (EIf (EVar "otherwise") (EBinOp "++" (EBinOp "++" (ELit (LString "+")) (EApp (EVar "$core.display") (EApp (EVar "balSecs") (EVar "d")))) (ELit (LString ""))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "balRowLines" (TyFun (TyApp (TyCon "List") (TyCon "Row")) (TyFun (TyApp (TyCon "List") (TyCon "RunRecord")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "balRowLines" ((PList) PWild) (EListLit))
(DFunDef false "balRowLines" ((PCons (PVar "r") (PVar "rs")) (PVar "runs")) (EBlock (DoLet false false (PVar "tag") (EIf (EFieldAccess (EVar "r") "rclosed") (ELit (LString "  [closed: full_cores]")) (ELit (LString "")))) (DoLet false false (PVar "jt") (EIf (EApp (EApp (EVar "balJobsIsFallback") (EFieldAccess (EVar "r") "rname")) (EVar "runs")) (ELit (LString " jobs*")) (ELit (LString " jobs ")))) (DoExpr (EBinOp "::" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "    ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "balPadR") (ELit (LInt 10))) (EFieldAccess (EVar "r") "rname")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "balPadL") (ELit (LInt 4))) (EApp (EVar "intToString") (EFieldAccess (EVar "r") "rcount"))))) (ELit (LString " gates "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "balPadL") (ELit (LInt 9))) (EApp (EVar "balSecs") (EFieldAccess (EVar "r") "rload"))))) (ELit (LString "  "))) (EApp (EVar "$core.display") (EVar "jt"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EFieldAccess (EVar "r") "rjobs")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "balSetupSplit") (EVar "r")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "balWaitSplit") (EVar "r")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "tag"))) (ELit (LString ""))) (EApp (EApp (EVar "balRowLines") (EVar "rs")) (EVar "runs"))))))
(DTypeSig false "balWaitSplit" (TyFun (TyCon "Row") (TyCon "String")))
(DFunDef false "balWaitSplit" ((PVar "r")) (EIf (EBinOp "<=" (EFieldAccess (EVar "r") "rwaitMs") (ELit (LInt 0))) (ELit (LString "")) (EIf (EVar "otherwise") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ; starts ")) (EApp (EVar "$core.display") (EApp (EVar "balSecs") (EFieldAccess (EVar "r") "rwaitMs")))) (ELit (LString " late, done at "))) (EApp (EVar "$core.display") (EApp (EVar "balSecs") (EApp (EVar "balDone") (EVar "r"))))) (ELit (LString ""))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "balSetupSplit" (TyFun (TyCon "Row") (TyCon "String")))
(DFunDef false "balSetupSplit" ((PVar "r")) (EIf (EBinOp "==" (EFieldAccess (EVar "r") "rload") (EFieldAccess (EVar "r") "rgateMs")) (ELit (LString "")) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "w") (EIf (EFieldAccess (EVar "r") "rwasmOn") (EFieldAccess (EFieldAccess (EVar "r") "rprice") "wasmMs") (ELit (LInt 0)))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  = fixed ")) (EApp (EVar "$core.display") (EApp (EVar "balSecs") (EFieldAccess (EFieldAccess (EVar "r") "rprice") "fixedMs")))) (ELit (LString " + wasm "))) (EApp (EVar "$core.display") (EApp (EVar "balSecs") (EVar "w")))) (ELit (LString " + oracles "))) (EApp (EVar "$core.display") (EApp (EVar "balSecs") (EFieldAccess (EVar "r") "rorcMs")))) (ELit (LString " ("))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "listLen") (EFieldAccess (EVar "r") "rorcs"))))) (ELit (LString " built) + gates "))) (EApp (EVar "$core.display") (EApp (EVar "balSecs") (EFieldAccess (EVar "r") "rgateMs")))) (ELit (LString ""))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "balSetupLines" (TyFun (TyCon "Setup") (TyFun (TyCon "Bool") (TyCon "String"))))
(DFunDef false "balSetupLines" ((PVar "s") (PVar "late")) (EIf (EApp (EVar "not") (EFieldAccess (EVar "s") "modelled")) (ELit (LString "  setup: not modelled — the cost baseline carries no oracles[] section, so each row is priced at its gate makespan alone\n")) (EIf (EVar "otherwise") (EBinOp "++" (EApp (EVar "stringConcat") (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  setup: fixed ")) (EApp (EVar "$core.display") (EApp (EVar "balSecs") (EFieldAccess (EFieldAccess (EVar "s") "price") "fixedMs")))) (ELit (LString " per row (checkout + setup-medaka); oracle builds priced from "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EFieldAccess (EVar "s") "sampled")))) (ELit (LString " oracles[] rows, as the makespan of each row's union over "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EFieldAccess (EFieldAccess (EVar "s") "price") "buildJobs")))) (ELit (LString " build workers"))) (EApp (EVar "$core.display") (EApp (EVar "balDefaultTag") (EFieldAccess (EVar "s") "jobsDefaulted")))) (ELit (LString "; Wasm oracle '"))) (EApp (EVar "$core.display") (EVar "balWasmOracle"))) (ELit (LString "' "))) (EApp (EVar "$core.display") (EApp (EVar "balSecs") (EFieldAccess (EFieldAccess (EVar "s") "price") "wasmMs")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "balDefaultTag") (EFieldAccess (EVar "s") "wasmDefaulted")))) (ELit (LString " on a wasm_arm row whose gates need it\n"))) (EMatch (EFieldAccess (EVar "s") "defaulted") (arm (PList) () (ELit (LString "  setup: every oracle the scheduled gates read has an oracles[] sample\n"))) (arm (PVar "ds") () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  setup DEFAULT: ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "listLen") (EVar "ds"))))) (ELit (LString " oracle(s) the gates read have no oracles[] sample and are priced at "))) (EApp (EVar "$core.display") (EApp (EVar "balSecs") (EFieldAccess (EVar "s") "defaultMs")))) (ELit (LString ", the median of the sampled ones: "))) (EApp (EVar "$core.display") (EApp (EVar "joinSpace") (EVar "ds")))) (ELit (LString "\n"))))))) (EApp (EApp (EVar "balMulticallLine") (EVar "s")) (EVar "late"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "balMulticallLine" (TyFun (TyCon "Setup") (TyFun (TyCon "Bool") (TyCon "String"))))
(DFunDef false "balMulticallLine" ((PVar "s") (PVar "late")) (EIf (EApp (EVar "isEmptyL") (EFieldAccess (EVar "s") "multicall")) (ELit (LString "")) (EIf (EFieldAccess (EVar "s") "multicallDefaulted") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  oracle job: '")) (EApp (EVar "$core.display") (EVar "balMulticallOracle"))) (ELit (LString "' serves "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "listLen") (EFieldAccess (EVar "s") "multicall"))))) (ELit (LString " oracles no row builds; one build before every "))) (EApp (EVar "$core.display") (EApp (EVar "balWaitingRows") (EVar "late")))) (ELit (LString " starts, "))) (EApp (EVar "$core.display") (EApp (EVar "balSecs") (EFieldAccess (EVar "s") "multicallMs")))) (ELit (LString " (DEFAULT: no sample recorded; twice the dearest sampled oracle)\n"))) (EIf (EVar "otherwise") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  oracle job: '")) (EApp (EVar "$core.display") (EVar "balMulticallOracle"))) (ELit (LString "' serves "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "listLen") (EFieldAccess (EVar "s") "multicall"))))) (ELit (LString " oracles no row builds; one build before every "))) (EApp (EVar "$core.display") (EApp (EVar "balWaitingRows") (EVar "late")))) (ELit (LString " starts, "))) (EApp (EVar "$core.display") (EApp (EVar "balSecs") (EFieldAccess (EVar "s") "multicallMs")))) (ELit (LString "\n"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "balWaitingRows" (TyFun (TyCon "Bool") (TyCon "String")))
(DFunDef false "balWaitingRows" ((PCon "True")) (ELit (LString "oracle_job row")))
(DFunDef false "balWaitingRows" ((PCon "False")) (ELit (LString "row")))
(DTypeSig false "balLateLine" (TyFun (TyApp (TyCon "List") (TyCon "Row")) (TyCon "String")))
(DFunDef false "balLateLine" ((PVar "rs")) (EMatch (EApp (EVar "balMaxL") (EBinOp "::" (ELit (LInt 0)) (EApp (EApp (EMethodRef "map") (ELam ((PVar "r")) (EFieldAccess (EVar "r") "rwaitMs"))) (EVar "rs")))) (arm (PLit (LInt 0)) () (ELit (LString ""))) (arm (PVar "w") () (EBinOp "++" (EBinOp "++" (ELit (LString "  late start: a row with oracle_job = true starts ")) (EApp (EVar "$core.display") (EApp (EVar "balSecs") (EVar "w")))) (ELit (LString " after the others (the oracle job's fixed setup and its build); the pole, the median and the floor below are when a row is done, counted from the first row's start\n"))))))
(DTypeSig false "balDefaultTag" (TyFun (TyCon "Bool") (TyCon "String")))
(DFunDef false "balDefaultTag" ((PCon "True")) (ELit (LString " (DEFAULT: no sample recorded)")))
(DFunDef false "balDefaultTag" ((PCon "False")) (ELit (LString "")))
(DTypeSig false "balCalibLines" (TyFun (TyApp (TyCon "List") (TyCon "Cand")) (TyFun (TyApp (TyCon "List") (TyCon "Row")) (TyFun (TyApp (TyCon "List") (TyCon "RunRecord")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "balCalibLines" (PWild (PList) PWild) (EListLit))
(DFunDef false "balCalibLines" ((PVar "cs") (PCons (PVar "r") (PVar "rs")) (PVar "runs")) (EBinOp "::" (EApp (EApp (EApp (EVar "balCalibLine") (EVar "cs")) (EVar "r")) (EVar "runs")) (EApp (EApp (EApp (EVar "balCalibLines") (EVar "cs")) (EVar "rs")) (EVar "runs"))))
(DTypeSig false "balCalibStaleness" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyCon "String"))))))
(DFunDef false "balCalibStaleness" (PWild (PCon "None") PWild PWild) (ELit (LString "")))
(DFunDef false "balCalibStaleness" ((PVar "cur") (PCon "Some" (PVar "recorded")) (PVar "curDig") (PVar "recDig")) (EIf (EBinOp "/=" (EVar "cur") (EVar "recorded")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString " [STALE: ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "cur")))) (ELit (LString " gates now, "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "recorded")))) (ELit (LString " when recorded]"))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "balCalibSetStaleness") (EVar "cur")) (EVar "curDig")) (EVar "recDig")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "balCalibSetStaleness" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyCon "String")))))
(DFunDef false "balCalibSetStaleness" (PWild PWild (PCon "None")) (ELit (LString "")))
(DFunDef false "balCalibSetStaleness" ((PVar "n") (PVar "cur") (PCon "Some" (PVar "recorded"))) (EIf (EBinOp "==" (EVar "cur") (EVar "recorded")) (ELit (LString "")) (EIf (EVar "otherwise") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString " [STALE: the same ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString " gates by COUNT but a DIFFERENT SET (set digest "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "cur")))) (ELit (LString " now, "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "recorded")))) (ELit (LString " when recorded)]"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "balRowDigest" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Cand")) (TyCon "Int"))))
(DFunDef false "balRowDigest" ((PVar "rn") (PVar "cs")) (EApp (EVar "gateSetDigest") (EApp (EApp (EVar "balRowKeys") (EVar "rn")) (EVar "cs"))))
(DTypeSig false "balRowKeys" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Cand")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "balRowKeys" (PWild (PList)) (EListLit))
(DFunDef false "balRowKeys" ((PVar "rn") (PCons (PVar "c") (PVar "cs"))) (EIf (EBinOp "==" (EFieldAccess (EVar "c") "curRow") (EVar "rn")) (EBinOp "::" (EApp (EVar "baselineKey") (EFieldAccess (EVar "c") "crun")) (EApp (EApp (EVar "balRowKeys") (EVar "rn")) (EVar "cs"))) (EIf (EVar "otherwise") (EApp (EApp (EVar "balRowKeys") (EVar "rn")) (EVar "cs")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "balCalibLine" (TyFun (TyApp (TyCon "List") (TyCon "Cand")) (TyFun (TyCon "Row") (TyFun (TyApp (TyCon "List") (TyCon "RunRecord")) (TyCon "String")))))
(DFunDef false "balCalibLine" ((PVar "cands") (PVar "r") (PVar "runs")) (EMatch (EApp (EApp (EVar "latestRunForShard") (EFieldAccess (EVar "r") "rname")) (EVar "runs")) (arm (PCon "None") () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "    ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "balPadR") (ELit (LInt 10))) (EFieldAccess (EVar "r") "rname")))) (ELit (LString " (no recorded run)"))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "balJobLine") (EVar "cands")) (EVar "r")) (EVar "runs")))) (ELit (LString "")))) (arm (PCon "Some" (PVar "rr")) () (EMatch (EFieldAccess (EVar "rr") "rowElapsedMs") (arm (PCon "None") () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "    ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "balPadR") (ELit (LInt 10))) (EFieldAccess (EVar "r") "rname")))) (ELit (LString " (run "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "rr") "runId"))) (ELit (LString " recorded no rowElapsedMs)"))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "balJobLine") (EVar "cands")) (EVar "r")) (EVar "runs")))) (ELit (LString "")))) (arm (PCon "Some" (PVar "e")) () (EBlock (DoLet false false (PVar "g") (EFieldAccess (EVar "r") "rgateMs")) (DoLet false false (PVar "d") (EBinOp "-" (EVar "e") (EVar "g"))) (DoLet false false (PVar "pct") (EIf (EBinOp ">" (EVar "g") (ELit (LInt 0))) (EBinOp "++" (EBinOp "++" (ELit (LString " (")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EBinOp "/" (EBinOp "*" (EVar "d") (ELit (LInt 100))) (EVar "g"))))) (ELit (LString "%)"))) (ELit (LString "")))) (DoLet false false (PVar "stale") (EApp (EApp (EApp (EApp (EVar "balCalibStaleness") (EFieldAccess (EVar "r") "rcount")) (EFieldAccess (EVar "rr") "gates")) (EApp (EApp (EVar "balRowDigest") (EFieldAccess (EVar "r") "rname")) (EVar "cands"))) (EFieldAccess (EVar "rr") "gatesDigest"))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "    ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "balPadR") (ELit (LInt 10))) (EFieldAccess (EVar "r") "rname")))) (ELit (LString " recorded "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "balPadL") (ELit (LInt 9))) (EApp (EVar "balSecs") (EVar "e"))))) (ELit (LString "   predicted "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "balPadL") (ELit (LInt 9))) (EApp (EVar "balSecs") (EVar "g"))))) (ELit (LString "   residual "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "balPadL") (ELit (LInt 9))) (EApp (EVar "balDelta") (EVar "d"))))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "pct"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "stale"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "balJobLine") (EVar "cands")) (EVar "r")) (EVar "runs")))) (ELit (LString ""))))))))))
(DData Private "JobGrade" () ((variant "JobUngradeable" (ConPos (TyCon "String"))) (variant "JobGraded" (ConPos (TyCon "Int") (TyCon "Int") (TyCon "Bool")))) ())
(DTypeSig false "balJobBandPct" (TyCon "Int"))
(DFunDef false "balJobBandPct" () (ELit (LInt 15)))
(DTypeSig false "balJobGrade" (TyFun (TyApp (TyCon "List") (TyCon "Cand")) (TyFun (TyCon "Row") (TyFun (TyApp (TyCon "List") (TyCon "RunRecord")) (TyCon "JobGrade")))))
(DFunDef false "balJobGrade" ((PVar "cands") (PVar "r") (PVar "runs")) (EMatch (EApp (EApp (EVar "latestRunForShard") (EFieldAccess (EVar "r") "rname")) (EVar "runs")) (arm (PCon "None") () (EApp (EVar "JobUngradeable") (ELit (LString "no recorded run")))) (arm (PCon "Some" (PVar "rr")) () (EMatch (EFieldAccess (EVar "rr") "jobWallMs") (arm (PCon "None") () (EApp (EVar "JobUngradeable") (EBinOp "++" (EBinOp "++" (ELit (LString "run ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "rr") "runId"))) (ELit (LString " recorded no jobWallMs"))))) (arm (PCon "Some" (PVar "m")) () (EIf (EBinOp "/=" (EApp (EApp (EApp (EApp (EVar "balCalibStaleness") (EFieldAccess (EVar "r") "rcount")) (EFieldAccess (EVar "rr") "gates")) (EApp (EApp (EVar "balRowDigest") (EFieldAccess (EVar "r") "rname")) (EVar "cands"))) (EFieldAccess (EVar "rr") "gatesDigest")) (ELit (LString ""))) (EApp (EVar "JobUngradeable") (EBinOp "++" (EBinOp "++" (ELit (LString "run ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "rr") "runId"))) (ELit (LString " is for a different gate set")))) (EApp (EApp (EApp (EVar "balJobGraded") (EVar "r")) (EVar "rr")) (EVar "m"))))))))
(DTypeSig false "balJobGraded" (TyFun (TyCon "Row") (TyFun (TyCon "RunRecord") (TyFun (TyCon "Int") (TyCon "JobGrade")))))
(DFunDef false "balJobGraded" ((PVar "r") (PVar "rr") (PVar "m")) (EIf (EBinOp "<=" (EVar "m") (ELit (LInt 0))) (EApp (EVar "JobUngradeable") (EBinOp "++" (EBinOp "++" (ELit (LString "run ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "rr") "runId"))) (ELit (LString " recorded a non-positive jobWallMs")))) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "d") (EBinOp "-" (EFieldAccess (EVar "r") "rload") (EVar "m"))) (DoExpr (EApp (EApp (EApp (EVar "JobGraded") (EVar "m")) (EVar "d")) (EBinOp "<=" (EBinOp "*" (EIf (EBinOp "<" (EVar "d") (ELit (LInt 0))) (EBinOp "-" (ELit (LInt 0)) (EVar "d")) (EVar "d")) (ELit (LInt 100))) (EBinOp "*" (EVar "balJobBandPct") (EVar "m")))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "balSignedPct" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "balSignedPct" ((PVar "d") (PVar "m")) (EIf (EBinOp "<" (EVar "d") (ELit (LInt 0))) (EBinOp "++" (EBinOp "++" (ELit (LString "-")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EBinOp "-" (ELit (LInt 0)) (EBinOp "/" (EBinOp "*" (EVar "d") (ELit (LInt 100))) (EVar "m")))))) (ELit (LString "%"))) (EIf (EVar "otherwise") (EBinOp "++" (EBinOp "++" (ELit (LString "+")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EBinOp "/" (EBinOp "*" (EVar "d") (ELit (LInt 100))) (EVar "m"))))) (ELit (LString "%"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "balJobLine" (TyFun (TyApp (TyCon "List") (TyCon "Cand")) (TyFun (TyCon "Row") (TyFun (TyApp (TyCon "List") (TyCon "RunRecord")) (TyCon "String")))))
(DFunDef false "balJobLine" ((PVar "cands") (PVar "r") (PVar "runs")) (EMatch (EApp (EApp (EApp (EVar "balJobGrade") (EVar "cands")) (EVar "r")) (EVar "runs")) (arm (PCon "JobUngradeable" (PVar "why")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "\n    ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "balPadR") (ELit (LInt 10))) (ELit (LString ""))))) (ELit (LString " job wall predicted "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "balPadL") (ELit (LInt 9))) (EApp (EVar "balSecs") (EFieldAccess (EVar "r") "rload"))))) (ELit (LString "   not gradeable ("))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ")")))) (arm (PCon "JobGraded" (PVar "m") (PVar "d") (PVar "within")) () (EBlock (DoLet false false (PVar "verdict") (EIf (EVar "within") (ELit (LString "within")) (ELit (LString "OUTSIDE")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "\n    ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "balPadR") (ELit (LInt 10))) (ELit (LString ""))))) (ELit (LString " job wall predicted "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "balPadL") (ELit (LInt 9))) (EApp (EVar "balSecs") (EFieldAccess (EVar "r") "rload"))))) (ELit (LString "   measured "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "balPadL") (ELit (LInt 9))) (EApp (EVar "balSecs") (EVar "m"))))) (ELit (LString "   "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "balPadL") (ELit (LInt 6))) (EApp (EApp (EVar "balSignedPct") (EVar "d")) (EVar "m"))))) (ELit (LString "  "))) (EApp (EVar "$core.display") (EVar "verdict"))) (ELit (LString " ±"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "balJobBandPct")))) (ELit (LString "%"))))))))
(DTypeSig false "balJobTally" (TyFun (TyApp (TyCon "List") (TyCon "Cand")) (TyFun (TyApp (TyCon "List") (TyCon "Row")) (TyFun (TyApp (TyCon "List") (TyCon "RunRecord")) (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "balJobTally" (PWild (PList) PWild) (ETuple (ELit (LInt 0)) (ELit (LInt 0)) (ELit (LInt 0))))
(DFunDef false "balJobTally" ((PVar "cands") (PCons (PVar "r") (PVar "rs")) (PVar "runs")) (EBlock (DoLet false false (PTuple (PVar "w") (PVar "o") (PVar "u")) (EApp (EApp (EApp (EVar "balJobTally") (EVar "cands")) (EVar "rs")) (EVar "runs"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "balJobGrade") (EVar "cands")) (EVar "r")) (EVar "runs")) (arm (PCon "JobUngradeable" PWild) () (ETuple (EVar "w") (EVar "o") (EBinOp "+" (EVar "u") (ELit (LInt 1))))) (arm (PCon "JobGraded" PWild PWild (PCon "True")) () (ETuple (EBinOp "+" (EVar "w") (ELit (LInt 1))) (EVar "o") (EVar "u"))) (arm (PCon "JobGraded" PWild PWild (PCon "False")) () (ETuple (EVar "w") (EBinOp "+" (EVar "o") (ELit (LInt 1))) (EVar "u")))))))
(DTypeSig false "balJobSummary" (TyFun (TyApp (TyCon "List") (TyCon "Cand")) (TyFun (TyApp (TyCon "List") (TyCon "Row")) (TyFun (TyApp (TyCon "List") (TyCon "RunRecord")) (TyCon "String")))))
(DFunDef false "balJobSummary" ((PVar "cands") (PVar "rows") (PVar "runs")) (EBlock (DoLet false false (PTuple (PVar "w") (PVar "o") (PVar "u")) (EApp (EApp (EApp (EVar "balJobTally") (EVar "cands")) (EVar "rows")) (EVar "runs"))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  job-wall calibration (predicted rload vs Actions job duration, bar ±")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "balJobBandPct")))) (ELit (LString "%): "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "w")))) (ELit (LString " within, "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "o")))) (ELit (LString " outside, "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "u")))) (ELit (LString " not gradeable of "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "listLen") (EVar "rows"))))) (ELit (LString " rows\n"))))))
(DTypeSig false "balStabLine" (TyFun (TyApp (TyCon "List") (TyCon "Cand")) (TyFun (TyApp (TyCon "List") (TyCon "Row")) (TyFun (TyApp (TyCon "List") (TyCon "Place")) (TyFun (TyApp (TyCon "List") (TyCon "Row")) (TyCon "String"))))))
(DFunDef false "balStabLine" ((PVar "cs") (PVar "rows0") (PVar "ps") (PVar "rows")) (EMatch (EApp (EApp (EApp (EVar "balTarget") (EVar "False")) (EVar "cs")) (EVar "rows0")) (arm (PCon "Err" PWild) () (ELit (LString "  stability: the unstabilized comparison packing could not be derived\n"))) (arm (PCon "Ok" (PTuple (PVar "lps") (PVar "lrows"))) () (EApp (EVar "stringConcat") (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  stability: ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EApp (EVar "balHeldCount") (EVar "ps")) (EVar "lps"))))) (ELit (LString " of "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "listLen") (EVar "ps"))))) (ELit (LString " gates held on their committed row"))) (EBinOp "++" (EBinOp "++" (ELit (LString " (incumbent slack ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "balStabPct")))) (ELit (LString "% of a row's load)"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "; pole ")) (EApp (EVar "$core.display") (EApp (EVar "balSecs") (EApp (EVar "balPole") (EVar "rows"))))) (ELit (LString " against "))) (EApp (EVar "$core.display") (EApp (EVar "balSecs") (EApp (EVar "balPole") (EVar "lrows"))))) (ELit (LString " unstabilized"))) (EBinOp "++" (EBinOp "++" (ELit (LString " (")) (EApp (EVar "$core.display") (EApp (EVar "balDelta") (EBinOp "-" (EApp (EVar "balPole") (EVar "rows")) (EApp (EVar "balPole") (EVar "lrows")))))) (ELit (LString "),"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString " pole/floor ")) (EApp (EVar "$core.display") (EApp (EVar "balMilli") (EApp (EApp (EVar "balFactorMilli") (EVar "cs")) (EVar "rows"))))) (ELit (LString " against "))) (EApp (EVar "$core.display") (EApp (EVar "balMilli") (EApp (EApp (EVar "balFactorMilli") (EVar "cs")) (EVar "lrows"))))) (ELit (LString "\n"))))))))
(DTypeSig false "balHeldCount" (TyFun (TyApp (TyCon "List") (TyCon "Place")) (TyFun (TyApp (TyCon "List") (TyCon "Place")) (TyCon "Int"))))
(DFunDef false "balHeldCount" ((PList) PWild) (ELit (LInt 0)))
(DFunDef false "balHeldCount" ((PCons (PVar "p") (PVar "ps")) (PVar "qs")) (EIf (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "p") "pto") (EFieldAccess (EVar "p") "pfrom")) (EBinOp "/=" (EApp (EApp (EVar "balPlaceOf") (EFieldAccess (EVar "p") "pname")) (EVar "qs")) (EFieldAccess (EVar "p") "pto"))) (EBinOp "+" (ELit (LInt 1)) (EApp (EApp (EVar "balHeldCount") (EVar "ps")) (EVar "qs"))) (EIf (EVar "otherwise") (EApp (EApp (EVar "balHeldCount") (EVar "ps")) (EVar "qs")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "balMoved" (TyFun (TyApp (TyCon "List") (TyCon "Place")) (TyCon "Int")))
(DFunDef false "balMoved" ((PList)) (ELit (LInt 0)))
(DFunDef false "balMoved" ((PCons (PVar "p") (PVar "ps"))) (EIf (EBinOp "/=" (EFieldAccess (EVar "p") "pfrom") (EFieldAccess (EVar "p") "pto")) (EBinOp "+" (ELit (LInt 1)) (EApp (EVar "balMoved") (EVar "ps"))) (EIf (EVar "otherwise") (EApp (EVar "balMoved") (EVar "ps")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "balThinSamples" (TyCon "Int"))
(DFunDef false "balThinSamples" () (ELit (LInt 2)))
(DTypeSig false "balThinCount" (TyFun (TyApp (TyCon "List") (TyCon "GateCost")) (TyCon "Int")))
(DFunDef false "balThinCount" ((PList)) (ELit (LInt 0)))
(DFunDef false "balThinCount" ((PCons (PVar "c") (PVar "cs"))) (EIf (EBinOp "<" (EFieldAccess (EVar "c") "samples") (EVar "balThinSamples")) (EBinOp "+" (ELit (LInt 1)) (EApp (EVar "balThinCount") (EVar "cs"))) (EIf (EVar "otherwise") (EApp (EVar "balThinCount") (EVar "cs")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "balThinLine" (TyFun (TyApp (TyCon "List") (TyCon "GateCost")) (TyCon "String")))
(DFunDef false "balThinLine" ((PVar "base")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "balThinCount") (EVar "base"))))) (ELit (LString " of "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "listLen") (EVar "base"))))) (ELit (LString " gates are scheduled off a single sample (samples < "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "balThinSamples")))) (ELit (LString ")\n"))))
(DTypeSig false "balOosBlock" (TyFun (TyApp (TyCon "List") (TyCon "GateCost")) (TyFun (TyApp (TyCon "List") (TyCon "Cand")) (TyFun (TyApp (TyCon "List") (TyCon "RunRecord")) (TyCon "String")))))
(DFunDef false "balOosBlock" ((PVar "base") (PVar "cs") (PVar "runs")) (EBlock (DoLet false false (PVar "ids") (EApp (EApp (EVar "balRunIds") (EVar "runs")) (EListLit))) (DoLet false false (PVar "nr") (EApp (EVar "listLen") (EVar "ids"))) (DoExpr (EIf (EBinOp "<" (EVar "nr") (ELit (LInt 2))) (EBinOp "++" (EBinOp "++" (ELit (LString "  out-of-sample error of the packing statistic: not derivable (")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "nr")))) (ELit (LString " recorded run(s); predicting one run from the others needs at least two)\n"))) (EBlock (DoLet false false (PVar "vs") (EApp (EApp (EApp (EVar "balOosVecs") (EVar "base")) (EVar "cs")) (EVar "ids"))) (DoLet false false (PVar "ne") (EApp (EVar "listLen") (EVar "vs"))) (DoExpr (EIf (EBinOp "==" (EVar "ne") (ELit (LInt 0))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  out-of-sample error of the packing statistic: not derivable — ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EApp (EVar "balAttrKnown") (EVar "base")) (EVar "cs"))))) (ELit (LString " of "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EApp (EVar "balAttrTotal") (EVar "base")) (EVar "cs"))))) (ELit (LString " retained samples carry run attribution, and no schedulable gate carries an exactly attributed sample from each of the "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "nr")))) (ELit (LString " recorded runs\n"))) (EApp (EVar "stringConcat") (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  out-of-sample error of the packing statistic (leave-one-run-out over the ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "nr")))) (ELit (LString " runs in runs[], across the "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "ne")))) (ELit (LString " of "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "listLen") (EVar "cs"))))) (ELit (LString " schedulable gates carrying a run-attributed sample from every run):\n"))) (EApp (EVar "joinNl") (EApp (EApp (EApp (EApp (EVar "balOosFolds") (EVar "vs")) (EVar "ids")) (ELit (LInt 0))) (EVar "nr"))) (ELit (LString "\n")) (EApp (EApp (EVar "balOosSummary") (EVar "vs")) (EVar "nr")) (EApp (EVar "balOosDriftLine") (EVar "base")))))))))))
(DTypeSig false "balOosFolds" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Int"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "balOosFolds" ((PVar "vs") (PVar "ids") (PVar "i") (PVar "nr")) (EIf (EBinOp ">=" (EVar "i") (EVar "nr")) (EListLit) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "p") (EApp (EApp (EVar "balOosPred") (EVar "vs")) (EVar "i"))) (DoLet false false (PVar "a") (EApp (EApp (EVar "balOosAct") (EVar "vs")) (EVar "i"))) (DoExpr (EBinOp "::" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "    run ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "balPadR") (ELit (LInt 13))) (EApp (EApp (EVar "balNthStr") (EVar "i")) (EVar "ids"))))) (ELit (LString " predicted "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "balPadL") (ELit (LInt 9))) (EApp (EVar "balSecs") (EVar "p"))))) (ELit (LString "   actual "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "balPadL") (ELit (LInt 9))) (EApp (EVar "balSecs") (EVar "a"))))) (ELit (LString "   "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "balPadL") (ELit (LInt 7))) (EApp (EApp (EVar "balPct1") (EBinOp "-" (EVar "p") (EVar "a"))) (EVar "a"))))) (ELit (LString ""))) (EApp (EApp (EApp (EApp (EVar "balOosFolds") (EVar "vs")) (EVar "ids")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "nr"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "balOosSummary" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Int"))) (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "balOosSummary" ((PVar "vs") (PVar "nr")) (EBlock (DoLet false false (PVar "p") (EApp (EApp (EApp (EVar "balOosPredAll") (EVar "vs")) (ELit (LInt 0))) (EVar "nr"))) (DoLet false false (PVar "a") (EApp (EApp (EApp (EVar "balOosActAll") (EVar "vs")) (ELit (LInt 0))) (EVar "nr"))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "    mean |error| ")) (EApp (EVar "$core.display") (EApp (EVar "balTenth") (EBinOp "/" (EApp (EApp (EApp (EApp (EVar "balOosAbsPm") (EVar "vs")) (ELit (LInt 0))) (EVar "nr")) (ELit (LInt 0))) (EVar "nr"))))) (ELit (LString "   systematic bias "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "balPct1") (EBinOp "-" (EVar "p") (EVar "a"))) (EVar "a")))) (ELit (LString " (the median is the low-side robust choice — see gate_cost.packStat)\n"))))))
(DTypeSig false "balOosDriftLine" (TyFun (TyApp (TyCon "List") (TyCon "GateCost")) (TyCon "String")))
(DFunDef false "balOosDriftLine" ((PVar "base")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "balStatDrift") (EVar "base"))) (DoExpr (EIf (EBinOp "==" (EVar "n") (ELit (LInt 0))) (ELit (LString "")) (EBinOp "++" (EBinOp "++" (ELit (LString "    WARNING: ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString " baseline row(s) carry a medianMs that the packing statistic does not reproduce — the ingester and gate_cost.packStat have drifted; re-ingest before trusting a placement\n")))))))
(DTypeSig false "balStatDrift" (TyFun (TyApp (TyCon "List") (TyCon "GateCost")) (TyCon "Int")))
(DFunDef false "balStatDrift" ((PList)) (ELit (LInt 0)))
(DFunDef false "balStatDrift" ((PCons (PVar "c") (PVar "cs"))) (EIf (EBinOp "==" (EApp (EVar "packStat") (EFieldAccess (EVar "c") "ms")) (EFieldAccess (EVar "c") "medianMs")) (EApp (EVar "balStatDrift") (EVar "cs")) (EIf (EVar "otherwise") (EBinOp "+" (ELit (LInt 1)) (EApp (EVar "balStatDrift") (EVar "cs"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "balOosVecs" (TyFun (TyApp (TyCon "List") (TyCon "GateCost")) (TyFun (TyApp (TyCon "List") (TyCon "Cand")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Int")))))))
(DFunDef false "balOosVecs" (PWild (PList) PWild) (EListLit))
(DFunDef false "balOosVecs" ((PVar "base") (PCons (PVar "c") (PVar "cs")) (PVar "ids")) (EMatch (EApp (EApp (EVar "costRowOf") (EFieldAccess (EVar "c") "crun")) (EVar "base")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "balOosVecs") (EVar "base")) (EVar "cs")) (EVar "ids"))) (arm (PCon "Some" (PVar "g")) () (EMatch (EApp (EApp (EVar "balOosVecFor") (EVar "g")) (EVar "ids")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "balOosVecs") (EVar "base")) (EVar "cs")) (EVar "ids"))) (arm (PCon "Some" (PVar "v")) () (EBinOp "::" (EVar "v") (EApp (EApp (EApp (EVar "balOosVecs") (EVar "base")) (EVar "cs")) (EVar "ids"))))))))
(DTypeSig false "balOosVecFor" (TyFun (TyCon "GateCost") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Int"))))))
(DFunDef false "balOosVecFor" (PWild (PList)) (EApp (EVar "Some") (EListLit)))
(DFunDef false "balOosVecFor" ((PVar "g") (PCons (PVar "r") (PVar "rs"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "balSampleForRun") (EVar "r")) (EFieldAccess (EVar "g") "ms")) (EFieldAccess (EVar "g") "sampleRuns")) (EVar "None"))) (ELam ((PVar "v")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "::" (EVar "v") (EVar "$sec$s")))) (EApp (EApp (EVar "balOosVecFor") (EVar "g")) (EVar "rs"))))))
(DTypeSig false "balSampleForRun" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyApp (TyCon "Option") (TyCon "Int")))))))
(DFunDef false "balSampleForRun" (PWild (PList) PWild (PVar "acc")) (EVar "acc"))
(DFunDef false "balSampleForRun" (PWild PWild (PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "balSampleForRun" ((PVar "r") (PCons (PVar "m") (PVar "ms")) (PCons (PVar "s") (PVar "ss")) (PVar "acc")) (EIf (EBinOp "/=" (EVar "s") (EVar "r")) (EApp (EApp (EApp (EApp (EVar "balSampleForRun") (EVar "r")) (EVar "ms")) (EVar "ss")) (EVar "acc")) (EIf (EVar "otherwise") (EMatch (EVar "acc") (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "balSampleForRun") (EVar "r")) (EVar "ms")) (EVar "ss")) (EApp (EVar "Some") (EVar "m")))) (arm (PCon "Some" PWild) () (EVar "None"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "balAttrKnown" (TyFun (TyApp (TyCon "List") (TyCon "GateCost")) (TyFun (TyApp (TyCon "List") (TyCon "Cand")) (TyCon "Int"))))
(DFunDef false "balAttrKnown" (PWild (PList)) (ELit (LInt 0)))
(DFunDef false "balAttrKnown" ((PVar "base") (PCons (PVar "c") (PVar "cs"))) (EMatch (EApp (EApp (EVar "costRowOf") (EFieldAccess (EVar "c") "crun")) (EVar "base")) (arm (PCon "None") () (EApp (EApp (EVar "balAttrKnown") (EVar "base")) (EVar "cs"))) (arm (PCon "Some" (PVar "g")) () (EBinOp "+" (EApp (EVar "balCountAttr") (EFieldAccess (EVar "g") "sampleRuns")) (EApp (EApp (EVar "balAttrKnown") (EVar "base")) (EVar "cs"))))))
(DTypeSig false "balCountAttr" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Int")))
(DFunDef false "balCountAttr" ((PList)) (ELit (LInt 0)))
(DFunDef false "balCountAttr" ((PCons (PVar "s") (PVar "ss"))) (EIf (EBinOp "==" (EVar "s") (ELit (LString ""))) (EApp (EVar "balCountAttr") (EVar "ss")) (EIf (EVar "otherwise") (EBinOp "+" (ELit (LInt 1)) (EApp (EVar "balCountAttr") (EVar "ss"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "balAttrTotal" (TyFun (TyApp (TyCon "List") (TyCon "GateCost")) (TyFun (TyApp (TyCon "List") (TyCon "Cand")) (TyCon "Int"))))
(DFunDef false "balAttrTotal" (PWild (PList)) (ELit (LInt 0)))
(DFunDef false "balAttrTotal" ((PVar "base") (PCons (PVar "c") (PVar "cs"))) (EMatch (EApp (EApp (EVar "costRowOf") (EFieldAccess (EVar "c") "crun")) (EVar "base")) (arm (PCon "None") () (EApp (EApp (EVar "balAttrTotal") (EVar "base")) (EVar "cs"))) (arm (PCon "Some" (PVar "g")) () (EBinOp "+" (EApp (EVar "listLen") (EFieldAccess (EVar "g") "ms")) (EApp (EApp (EVar "balAttrTotal") (EVar "base")) (EVar "cs"))))))
(DTypeSig false "balOosPred" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Int"))) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "balOosPred" ((PList) PWild) (ELit (LInt 0)))
(DFunDef false "balOosPred" ((PCons (PVar "v") (PVar "vs")) (PVar "i")) (EBinOp "+" (EApp (EVar "packStat") (EApp (EApp (EVar "balDropNth") (EVar "i")) (EVar "v"))) (EApp (EApp (EVar "balOosPred") (EVar "vs")) (EVar "i"))))
(DTypeSig false "balOosAct" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Int"))) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "balOosAct" ((PList) PWild) (ELit (LInt 0)))
(DFunDef false "balOosAct" ((PCons (PVar "v") (PVar "vs")) (PVar "i")) (EBinOp "+" (EApp (EApp (EVar "balNth") (EVar "i")) (EVar "v")) (EApp (EApp (EVar "balOosAct") (EVar "vs")) (EVar "i"))))
(DTypeSig false "balOosPredAll" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Int"))) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "balOosPredAll" ((PVar "vs") (PVar "i0") (PVar "nr")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "nr")) (ELit (LInt 0)) (EIf (EVar "otherwise") (EBinOp "+" (EApp (EApp (EVar "balOosPred") (EVar "vs")) (EVar "i")) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig false "balOosActAll" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Int"))) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "balOosActAll" ((PVar "vs") (PVar "i0") (PVar "nr")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "nr")) (ELit (LInt 0)) (EIf (EVar "otherwise") (EBinOp "+" (EApp (EApp (EVar "balOosAct") (EVar "vs")) (EVar "i")) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig false "balOosAbsPm" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Int"))) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "balOosAbsPm" ((PVar "vs") (PVar "i0") (PVar "nr") (PVar "acc0")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "acc")) (EIf (EBinOp ">=" (EVar "i") (EVar "nr")) (EVar "acc") (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "p") (EApp (EApp (EVar "balOosPred") (EVar "vs")) (EVar "i"))) (DoLet false false (PVar "a") (EApp (EApp (EVar "balOosAct") (EVar "vs")) (EVar "i"))) (DoLet false false (PVar "d") (EIf (EBinOp ">=" (EVar "p") (EVar "a")) (EBinOp "-" (EVar "p") (EVar "a")) (EBinOp "-" (EVar "a") (EVar "p")))) (DoExpr (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "+" (EVar "acc") (EIf (EBinOp ">" (EVar "a") (ELit (LInt 0))) (EBinOp "/" (EBinOp "*" (EVar "d") (ELit (LInt 1000))) (EVar "a")) (ELit (LInt 0))))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EApp (EVar "go") (EVar "i0")) (EVar "acc0"))))
(DTypeSig false "balDropNth" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "balDropNth" (PWild (PList)) (EListLit))
(DFunDef false "balDropNth" ((PVar "i") (PCons (PVar "x") (PVar "xs"))) (EIf (EBinOp "<=" (EVar "i") (ELit (LInt 0))) (EVar "xs") (EIf (EVar "otherwise") (EBinOp "::" (EVar "x") (EApp (EApp (EVar "balDropNth") (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EVar "xs"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "balRunIds" (TyFun (TyApp (TyCon "List") (TyCon "RunRecord")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "balRunIds" ((PVar "runs") (PVar "acc")) (EApp (EApp (EApp (EVar "balRunIdsGo") (EVar "runs")) (EVar "acc")) (EApp (EVar "S.fromList") (EVar "acc"))))
(DTypeSig false "balRunIdsGo" (TyFun (TyApp (TyCon "List") (TyCon "RunRecord")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "S.Set") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "balRunIdsGo" ((PList) (PVar "acc") PWild) (EApp (EApp (EVar "balRevStrs") (EVar "acc")) (EListLit)))
(DFunDef false "balRunIdsGo" ((PCons (PVar "r") (PVar "rs")) (PVar "acc") (PVar "seen")) (EIf (EApp (EApp (EVar "S.has") (EFieldAccess (EVar "r") "runId")) (EVar "seen")) (EApp (EApp (EApp (EVar "balRunIdsGo") (EVar "rs")) (EVar "acc")) (EVar "seen")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "balRunIdsGo") (EVar "rs")) (EBinOp "::" (EFieldAccess (EVar "r") "runId") (EVar "acc"))) (EApp (EApp (EVar "S.insert") (EFieldAccess (EVar "r") "runId")) (EVar "seen"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "balRevStrs" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "balRevStrs" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "balRevStrs" ((PCons (PVar "x") (PVar "xs")) (PVar "acc")) (EApp (EApp (EVar "balRevStrs") (EVar "xs")) (EBinOp "::" (EVar "x") (EVar "acc"))))
(DTypeSig false "balNthStr" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))))
(DFunDef false "balNthStr" (PWild (PList)) (ELit (LString "")))
(DFunDef false "balNthStr" ((PVar "i") (PCons (PVar "x") (PVar "xs"))) (EIf (EBinOp "<=" (EVar "i") (ELit (LInt 0))) (EVar "x") (EIf (EVar "otherwise") (EApp (EApp (EVar "balNthStr") (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EVar "xs")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "balExemptNames" (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "balExemptNames" ((PList)) (EListLit))
(DFunDef false "balExemptNames" ((PCons (PVar "g") (PVar "gs"))) (EIf (EBinOp "==" (EFieldAccess (EVar "g") "shard") (EVar "balOtherJob")) (EBinOp "::" (EFieldAccess (EVar "g") "name") (EApp (EVar "balExemptNames") (EVar "gs"))) (EIf (EVar "otherwise") (EApp (EVar "balExemptNames") (EVar "gs")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "balCoverage" (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyCon "String")))
(DFunDef false "balCoverage" ((PVar "gates")) (EBlock (DoLet false false (PVar "ex") (EApp (EVar "balExemptNames") (EVar "gates"))) (DoLet false false (PVar "n") (EApp (EVar "listLen") (EVar "gates"))) (DoLet false false (PVar "e") (EApp (EVar "listLen") (EVar "ex"))) (DoLet false false (PVar "headLine") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  coverage: ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString " registry gates = "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EBinOp "-" (EVar "n") (EVar "e"))))) (ELit (LString " governed by the packing above + "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "e")))) (ELit (LString " exempt (shard = \""))) (EApp (EVar "$core.display") (EVar "balOtherJob"))) (ELit (LString "\")\n")))) (DoExpr (EIf (EBinOp "==" (EVar "e") (ELit (LInt 0))) (EVar "headLine") (EApp (EVar "stringConcat") (EListLit (EVar "headLine") (ELit (LString "  an exempt gate is scheduled by a hand-written ci.yml job block by literal\n")) (ELit (LString "  path, not through test/run_gates.sh — the only caller that exports\n")) (ELit (LString "  GATE_TIMING_JSON — so no cost sample reaches test/gate_cost_baseline.json\n")) (ELit (LString "  for it, and the packer skips the sentinel whether or not a cost exists.\n")) (ELit (LString "  Its wall clock is OUTSIDE the pole/floor above, which is the `gates`\n")) (ELit (LString "  matrix alone.  Ungoverned by this budget, by name:\n")) (EApp (EVar "joinNl") (EApp (EVar "balIndent") (EVar "ex"))) (ELit (LString "\n"))))))))
(DTypeSig false "balReport" (TyFun (TyCon "String") (TyFun (TyCon "Setup") (TyFun (TyApp (TyCon "List") (TyCon "Cand")) (TyFun (TyApp (TyCon "List") (TyCon "Row")) (TyFun (TyApp (TyCon "List") (TyCon "Place")) (TyFun (TyApp (TyCon "List") (TyCon "RunRecord")) (TyCon "String"))))))))
(DFunDef false "balReport" ((PVar "label") (PVar "s") (PVar "cs") (PVar "rs") (PVar "ps") (PVar "runs")) (EApp (EVar "stringConcat") (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "label"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "listLen") (EVar "cs"))))) (ELit (LString " schedulable gates over "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "listLen") (EVar "rs"))))) (ELit (LString " rows\n"))) (EIf (EFieldAccess (EVar "s") "modelled") (ELit (LString "  predicted row JOB wall clock (fixed setup + Wasm oracle + makespan of the row's oracle builds + makespan of the per-gate baseline medians over the row's recorded workers; * = borrowed/defaulted worker count):\n")) (ELit (LString "  predicted row wall clock (makespan of the per-gate baseline medians over the row's recorded workers; * = borrowed/defaulted worker count):\n"))) (EApp (EVar "joinNl") (EApp (EApp (EVar "balRowLines") (EVar "rs")) (EVar "runs"))) (ELit (LString "\n")) (EApp (EApp (EVar "balSetupLines") (EVar "s")) (EBinOp "/=" (EApp (EVar "balLateLine") (EVar "rs")) (ELit (LString "")))) (EApp (EVar "balLateLine") (EVar "rs")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  pole ")) (EApp (EVar "$core.display") (EApp (EVar "balSecs") (EApp (EVar "balPole") (EVar "rs"))))) (ELit (LString " ("))) (EApp (EVar "$core.display") (EApp (EVar "balPoleRow") (EVar "rs")))) (ELit (LString ")   median "))) (EApp (EVar "$core.display") (EApp (EVar "balSecs") (EApp (EVar "balMedian") (EVar "rs"))))) (ELit (LString "   floor "))) (EApp (EVar "$core.display") (EApp (EVar "balSecs") (EApp (EApp (EVar "balFloor") (EVar "cs")) (EVar "rs"))))) (ELit (LString "   pole/floor "))) (EApp (EVar "$core.display") (EApp (EVar "balMilli") (EApp (EApp (EVar "balFactorMilli") (EVar "cs")) (EVar "rs"))))) (ELit (LString "\n"))) (EApp (EApp (EVar "balFloorLine") (EVar "cs")) (EVar "rs")) (EBinOp "++" (EBinOp "++" (ELit (LString "  gates whose row changes: ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "balMoved") (EVar "ps"))))) (ELit (LString "\n"))))))
(DTypeSig false "balCurrentLegal" (TyFun (TyApp (TyCon "List") (TyCon "Cand")) (TyFun (TyApp (TyCon "List") (TyCon "Row")) (TyCon "Bool"))))
(DFunDef false "balCurrentLegal" ((PList) PWild) (EVar "True"))
(DFunDef false "balCurrentLegal" ((PCons (PVar "c") (PVar "cs")) (PVar "rs")) (EIf (EBinOp "&&" (EFieldAccess (EVar "c") "needsWasm") (EApp (EVar "not") (EApp (EApp (EVar "balRowIsWasm") (EFieldAccess (EVar "c") "curRow")) (EVar "rs")))) (EVar "False") (EIf (EBinOp "&&" (EFieldAccess (EVar "c") "needsOracleJob") (EApp (EVar "not") (EApp (EApp (EVar "balRowHasOracle") (EFieldAccess (EVar "c") "curRow")) (EVar "rs")))) (EVar "False") (EIf (EVar "otherwise") (EApp (EApp (EVar "balCurrentLegal") (EVar "cs")) (EVar "rs")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "balBandNote" (TyFun (TyCon "Bool") (TyFun (TyCon "Bool") (TyFun (TyCon "Bool") (TyCon "String")))))
(DFunDef false "balBandNote" ((PCon "True") PWild PWild) (ELit (LString " — OVERRIDDEN (illegal assignment)")))
(DFunDef false "balBandNote" (PWild (PCon "True") PWild) (ELit (LString " — TAKEN")))
(DFunDef false "balBandNote" (PWild PWild (PCon "True")) (ELit (LString " — OVERRIDDEN (the committed assignment is not the derived one)")))
(DFunDef false "balBandNote" (PWild PWild PWild) (ELit (LString " — not reached (the committed assignment already IS the derived one)")))
(DTypeSig false "balFirstMove" (TyFun (TyApp (TyCon "List") (TyCon "Place")) (TyApp (TyCon "Option") (TyCon "Place"))))
(DFunDef false "balFirstMove" ((PList)) (EVar "None"))
(DFunDef false "balFirstMove" ((PCons (PVar "p") (PVar "ps"))) (EIf (EBinOp "/=" (EFieldAccess (EVar "p") "pfrom") (EFieldAccess (EVar "p") "pto")) (EApp (EVar "Some") (EVar "p")) (EIf (EVar "otherwise") (EApp (EVar "balFirstMove") (EVar "ps")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "balMoveLine" (TyFun (TyApp (TyCon "List") (TyCon "Place")) (TyCon "String")))
(DFunDef false "balMoveLine" ((PVar "ps")) (EMatch (EApp (EVar "balFirstMove") (EVar "ps")) (arm (PCon "None") () (ELit (LString ""))) (arm (PCon "Some" (PVar "p")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  first divergence: '")) (EApp (EVar "$core.display") (EFieldAccess (EVar "p") "pname"))) (ELit (LString "' is committed on row '"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "p") "pfrom"))) (ELit (LString "' but derives to '"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "p") "pto"))) (ELit (LString "'.\n"))))))
(DTypeSig false "balEnforce" (TyFun (TyApp (TyCon "List") (TyCon "Cand")) (TyFun (TyApp (TyCon "List") (TyCon "Row")) (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "balEnforce" ((PVar "cs") (PVar "rs")) (EIf (EBinOp "<=" (EApp (EApp (EVar "balFactorMilli") (EVar "cs")) (EVar "rs")) (EVar "balTargetMilli")) (EVar "None") (EIf (EApp (EApp (EVar "balFloorIsGate") (EVar "cs")) (EVar "rs")) (EApp (EVar "Some") (EApp (EVar "stringConcat") (EListLit (ELit (LString "medaka gate balance: the emitted assignment misses the pole/floor budget of ")) (EApp (EVar "balMilli") (EVar "balTargetMilli")) (ELit (LString " (it is ")) (EApp (EVar "balMilli") (EApp (EApp (EVar "balFactorMilli") (EVar "cs")) (EVar "rs"))) (ELit (LString ").\n")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  The floor is '")) (EApp (EVar "$core.display") (EFieldAccess (EApp (EVar "balMaxCand") (EVar "cs")) "cname"))) (ELit (LString "' alone, at "))) (EApp (EVar "$core.display") (EApp (EVar "balSecs") (EApp (EVar "balFloorGateMs") (EVar "cs"))))) (ELit (LString ", against a pole of "))) (EApp (EVar "$core.display") (EApp (EVar "balSecs") (EApp (EVar "balPole") (EVar "rs"))))) (ELit (LString ".\n"))) (ELit (LString "  Gates are indivisible, so the pole can never go below the most expensive\n")) (ELit (LString "  gate, and the rest of this gap is what would not fit around it.  This is\n")) (ELit (LString "  a gate that has to get FASTER (or be split); repacking cannot move the\n")) (ELit (LString "  floor while it stands.\n"))))) (EIf (EVar "otherwise") (EApp (EVar "Some") (EApp (EVar "stringConcat") (EListLit (ELit (LString "medaka gate balance: the emitted assignment misses the pole/floor budget of ")) (EApp (EVar "balMilli") (EVar "balTargetMilli")) (ELit (LString " (it is ")) (EApp (EVar "balMilli") (EApp (EApp (EVar "balFactorMilli") (EVar "cs")) (EVar "rs"))) (ELit (LString ").\n")) (EBinOp "++" (EBinOp "++" (ELit (LString "  No single gate explains it — the floor is ")) (EApp (EVar "$core.display") (EApp (EVar "balSecs") (EApp (EApp (EVar "balFloor") (EVar "cs")) (EVar "rs"))))) (ELit (LString " and no gate costs that\n"))) (ELit (LString "  much — so this is the packing: rows within budget exist and the heuristic\n")) (ELit (LString "  did not find them.\n"))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "balShardValues" (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyFun (TyApp (TyCon "List") (TyCon "Place")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "balShardValues" ((PList) PWild) (EListLit))
(DFunDef false "balShardValues" ((PCons (PVar "g") (PVar "gs")) (PVar "ps")) (EIf (EBinOp "==" (EFieldAccess (EVar "g") "shard") (EVar "balOtherJob")) (EBinOp "::" (EVar "balOtherJob") (EApp (EApp (EVar "balShardValues") (EVar "gs")) (EVar "ps"))) (EIf (EVar "otherwise") (EBinOp "::" (EApp (EApp (EVar "balPlaceOf") (EFieldAccess (EVar "g") "name")) (EVar "ps")) (EApp (EApp (EVar "balShardValues") (EVar "gs")) (EVar "ps"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "balPlaceOf" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Place")) (TyCon "String"))))
(DFunDef false "balPlaceOf" ((PVar "n") (PList)) (EVar "n"))
(DFunDef false "balPlaceOf" ((PVar "n") (PCons (PVar "p") (PVar "ps"))) (EIf (EBinOp "==" (EFieldAccess (EVar "p") "pname") (EVar "n")) (EFieldAccess (EVar "p") "pto") (EIf (EVar "otherwise") (EApp (EApp (EVar "balPlaceOf") (EVar "n")) (EVar "ps")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "balSplice" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "balSplice" ((PVar "vals") (PVar "src")) (EApp (EApp (EApp (EApp (EVar "balSpliceGo") (EVar "vals")) (EVar "src")) (EVar "False")) (EListLit)))
(DTypeSig false "balSpliceGo" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "balSpliceGo" ((PList) (PList) PWild (PVar "acc")) (EApp (EVar "Ok") (EApp (EVar "reverseL") (EVar "acc"))))
(DFunDef false "balSpliceGo" ((PVar "vs") (PList) PWild PWild) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate balance: test/gates.toml has fewer [[gate]] shard lines than entries (")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "listLen") (EVar "vs"))))) (ELit (LString " unplaced)")))))
(DFunDef false "balSpliceGo" ((PVar "vs") (PCons (PVar "l") (PVar "ls")) (PVar "inGate") (PVar "acc")) (EIf (EBinOp "==" (EVar "l") (ELit (LString "[[gate]]"))) (EApp (EApp (EApp (EApp (EVar "balSpliceGo") (EVar "vs")) (EVar "ls")) (EVar "True")) (EBinOp "::" (EVar "l") (EVar "acc"))) (EIf (EBinOp "==" (EVar "l") (ELit (LString "[[shard]]"))) (EApp (EApp (EApp (EApp (EVar "balSpliceGo") (EVar "vs")) (EVar "ls")) (EVar "False")) (EBinOp "::" (EVar "l") (EVar "acc"))) (EIf (EBinOp "&&" (EVar "inGate") (EApp (EApp (EVar "startsWith") (ELit (LString "shard = \""))) (EVar "l"))) (EMatch (EVar "vs") (arm (PList) () (EApp (EVar "Err") (ELit (LString "medaka gate balance: test/gates.toml has more [[gate]] shard lines than entries")))) (arm (PCons (PVar "v") (PVar "rest")) () (EApp (EApp (EApp (EApp (EVar "balSpliceGo") (EVar "rest")) (EVar "ls")) (EVar "inGate")) (EBinOp "::" (EBinOp "++" (EBinOp "++" (ELit (LString "shard = \"")) (EApp (EVar "$core.display") (EVar "v"))) (ELit (LString "\""))) (EVar "acc"))))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EVar "balSpliceGo") (EVar "vs")) (EVar "ls")) (EVar "inGate")) (EBinOp "::" (EVar "l") (EVar "acc"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig true "balNewText" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "String") (TyCon "String"))))))))))
(DFunDef false "balNewText" ((PVar "regPath") (PVar "regSrc") (PVar "baseSrc") (PVar "gateOrcs") (PVar "entries") (PVar "multicall")) (EMatch (EApp (EVar "parseRegistry") (EVar "regSrc")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate balance: ")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "gates")) () (EMatch (EApp (EVar "parseShards") (EVar "regSrc")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate balance: ")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "shs")) () (EMatch (EApp (EVar "parseCostBaseline") (EVar "baseSrc")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate balance: ")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "base")) () (EMatch (EApp (EVar "parseCostRuns") (EVar "baseSrc")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate balance: ")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "runsRead")) () (EMatch (EApp (EApp (EApp (EApp (EVar "balSetupOf") (EVar "baseSrc")) (EVar "gateOrcs")) (EVar "entries")) (EVar "multicall")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate balance: ")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "setup")) () (EMatch (EApp (EApp (EVar "balUnknownRows") (EVar "shs")) (EVar "gates")) (arm (PCons (PVar "b") (PVar "bs")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate balance: ")) (EApp (EVar "$core.display") (EVar "regPath"))) (ELit (LString ": gate(s) name a shard with no [[shard]] row: "))) (EApp (EVar "$core.display") (EApp (EVar "joinSpace") (EBinOp "::" (EVar "b") (EVar "bs"))))) (ELit (LString ""))))) (arm (PList) () (EMatch (EApp (EApp (EVar "balUncosted") (EVar "base")) (EVar "gates")) (arm (PCons (PVar "u") (PVar "us")) () (EApp (EVar "Err") (EApp (EVar "stringConcat") (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate balance: ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "listLen") (EBinOp "::" (EVar "u") (EVar "us")))))) (ELit (LString " schedulable gate(s) have no row in the cost baseline:\n"))) (EApp (EVar "joinNl") (EApp (EVar "balIndent") (EBinOp "::" (EVar "u") (EVar "us")))) (ELit (LString "\n  Refusing to pack: a missing cost is not a cheap gate, it is an\n")) (ELit (LString "  unknown one, and treating it as 0 would pile it onto the lightest row.\n")) (ELit (LString "  Re-ingest the baseline (test/gate_cost_ingest.sh) or fix the gate's `run`.\n")))))) (arm (PList) () (EMatch (EApp (EApp (EVar "balPinErrors") (EVar "gates")) (EVar "shs")) (arm (PCons (PVar "e") (PVar "es")) () (EApp (EVar "Err") (EApp (EVar "stringConcat") (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate balance: ")) (EApp (EVar "$core.display") (EVar "regPath"))) (ELit (LString ": a closed row's membership does not match its declared `pinned_gates`:\n"))) (EApp (EVar "joinNl") (EApp (EVar "balIndent") (EBinOp "::" (EVar "e") (EVar "es")))) (ELit (LString "\n  A `full_cores` row is CLOSED: the packer moves nothing onto it and\n")) (ELit (LString "  nothing off it, so its members are the one `shard` value no cost\n")) (ELit (LString "  measurement derives.  They are DECLARED in that [[shard]] row's\n")) (ELit (LString "  `pinned_gates` and checked against the registry in both directions,\n")) (ELit (LString "  so a hand-moved `shard` cannot be adopted as the new pin.\n")) (ELit (LString "  Repair the gate's `shard`; change `pinned_gates` only when the row's\n")) (ELit (LString "  membership is genuinely meant to differ, and say why in its rationale\n")) (ELit (LString "  file (docs/ops/GATE-REGISTRY-DESIGN.md §2).\n")))))) (arm (PList) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "balCompute") (EVar "regPath")) (EVar "setup")) (EVar "gates")) (EVar "shs")) (EVar "base")) (EVar "runsRead")) (EVar "regSrc")))))))))))))))))))
(DTypeSig false "balIndent" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "balIndent" ((PList)) (EListLit))
(DFunDef false "balIndent" ((PCons (PVar "x") (PVar "xs"))) (EBinOp "::" (EBinOp "++" (EBinOp "++" (ELit (LString "    ")) (EApp (EVar "$core.display") (EVar "x"))) (ELit (LString ""))) (EApp (EVar "balIndent") (EVar "xs"))))
(DTypeSig false "balSetupOf" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Setup")))))))
(DFunDef false "balSetupOf" ((PVar "baseSrc") (PVar "gateOrcs") (PVar "entries") (PVar "multicall")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "parseOracleCosts") (EVar "baseSrc"))) (ELam ((PVar "ocs")) (EApp (EApp (EApp (EApp (EVar "balSetup") (EVar "ocs")) (EVar "gateOrcs")) (EVar "entries")) (EVar "multicall")))))
(DTypeSig false "balCompute" (TyFun (TyCon "String") (TyFun (TyCon "Setup") (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyFun (TyApp (TyCon "List") (TyCon "Shard")) (TyFun (TyApp (TyCon "List") (TyCon "GateCost")) (TyFun (TyApp (TyCon "List") (TyCon "RunRecord")) (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "String") (TyCon "String")))))))))))
(DFunDef false "balCompute" ((PVar "regPath") (PVar "setup") (PVar "gates") (PVar "shs") (PVar "base") (PVar "runs") (PVar "regSrc")) (EBlock (DoLet false false (PVar "wait") (EApp (EApp (EVar "balWaitMs") (EVar "setup")) (EVar "shs"))) (DoLet false false (PVar "cs") (EApp (EApp (EApp (EApp (EVar "balCands") (EVar "setup")) (EVar "wait")) (EVar "base")) (EVar "gates"))) (DoLet false false (PVar "rows0") (EApp (EApp (EApp (EApp (EVar "balRows") (EFieldAccess (EVar "setup") "price")) (EVar "wait")) (EVar "runs")) (EVar "shs"))) (DoLet false false (PTuple PWild (PVar "curRows")) (EApp (EApp (EVar "balCurrent") (EApp (EVar "balSortCands") (EVar "cs"))) (EVar "rows0"))) (DoExpr (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "balTarget") (EVar "True")) (EVar "cs")) (EVar "rows0"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "ps") (PVar "rows")) () (ELet false (PVar "illegal") (EApp (EVar "not") (EApp (EApp (EVar "balCurrentLegal") (EVar "cs")) (EVar "curRows"))) (ELet false (PVar "gains") (EBinOp "<" (EBinOp "*" (EApp (EVar "balPole") (EVar "rows")) (ELit (LInt 100))) (EBinOp "*" (EApp (EVar "balPole") (EVar "curRows")) (EBinOp "-" (ELit (LInt 100)) (EVar "balMarginPct")))) (ELet false (PVar "moved") (EBinOp ">" (EApp (EVar "balMoved") (EVar "ps")) (ELit (LInt 0))) (ELet false (PVar "label") (EIf (EVar "illegal") (ELit (LString "rebalanced (the committed assignment ran a gate on a row lacking its toolchain or its oracles)")) (EIf (EVar "moved") (ELit (LString "rebalanced")) (ELit (LString "unchanged (the committed assignment is already the derived one)")))) (ELet false (PVar "head") (EApp (EVar "stringConcat") (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate balance: ")) (EApp (EVar "$core.display") (EVar "regPath"))) (ELit (LString "\n"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "balReport") (EVar "label")) (EVar "setup")) (EVar "cs")) (EVar "rows")) (EVar "ps")) (EVar "runs")) (EApp (EVar "balCoverage") (EVar "gates")) (EApp (EVar "balThinLine") (EVar "base")) (EApp (EApp (EApp (EVar "balOosBlock") (EVar "base")) (EVar "cs")) (EVar "runs")) (EApp (EApp (EApp (EApp (EVar "balStabLine") (EVar "cs")) (EVar "rows0")) (EVar "ps")) (EVar "rows")) (EBinOp "++" (EBinOp "++" (ELit (LString "  hysteresis: a move needs a pole gain of more than ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "balMarginPct")))) (ELit (LString "%"))) (EApp (EApp (EApp (EVar "balBandNote") (EVar "illegal")) (EVar "gains")) (EVar "moved")) (EBinOp "++" (EBinOp "++" (ELit (LString "\n  budget pole/floor ")) (EApp (EVar "$core.display") (EApp (EVar "balMilli") (EVar "balTargetMilli")))) (ELit (LString ""))) (EIf (EBinOp "<=" (EApp (EApp (EVar "balFactorMilli") (EVar "cs")) (EVar "rows")) (EVar "balTargetMilli")) (ELit (LString " — MET\n")) (ELit (LString " — MISSED\n"))) (EApp (EVar "balMoveLine") (EVar "ps")) (ELit (LString "  calibration — last recorded CI wall clock vs this model's prediction for the COMMITTED assignment:\n")) (EIf (EFieldAccess (EVar "setup") "modelled") (ELit (LString "  (recorded and predicted are the GATE wall, rowElapsedMs; the job-wall line under each row grades the predicted job wall against jobWallMs, the Actions job duration)\n")) (ELit (LString ""))) (EApp (EVar "joinNl") (EApp (EApp (EApp (EVar "balCalibLines") (EVar "cs")) (EVar "curRows")) (EVar "runs"))) (ELit (LString "\n")) (EApp (EApp (EApp (EVar "balJobSummary") (EVar "cs")) (EVar "curRows")) (EVar "runs")))) (EMatch (EApp (EApp (EVar "balEnforce") (EVar "cs")) (EVar "rows")) (arm (PCon "Some" (PVar "m")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "head"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString ""))))) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "balSplice") (EApp (EApp (EVar "balShardValues") (EVar "gates")) (EVar "ps"))) (EApp (EVar "splitNl") (EVar "regSrc"))) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "head"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "outLines")) () (EApp (EVar "Ok") (ETuple (EVar "head") (EApp (EVar "joinNl") (EVar "outLines"))))))))))))))))))))
(DTypeSig false "budgetOverridePrefix" (TyCon "String"))
(DFunDef false "budgetOverridePrefix" () (ELit (LString "Gate-Budget-Override: ")))
(DTypeSig false "budgetOverrideTokens" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "budgetOverrideTokens" ((PVar "msg")) (EApp (EVar "budgetTokensFromLines") (EApp (EVar "splitNl") (EVar "msg"))))
(DTypeSig false "budgetTokensFromLines" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "budgetTokensFromLines" ((PList)) (EListLit))
(DFunDef false "budgetTokensFromLines" ((PCons (PVar "l") (PVar "ls"))) (EIf (EApp (EApp (EVar "startsWith") (EVar "budgetOverridePrefix")) (EApp (EVar "trimAscii") (EVar "l"))) (EBinOp "::" (EApp (EVar "budgetFirstWord") (EApp (EVar "trimAscii") (EApp (EApp (EVar "budgetDropPrefix") (EVar "budgetOverridePrefix")) (EApp (EVar "trimAscii") (EVar "l"))))) (EApp (EVar "budgetTokensFromLines") (EVar "ls"))) (EIf (EVar "otherwise") (EApp (EVar "budgetTokensFromLines") (EVar "ls")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "budgetDropPrefix" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "budgetDropPrefix" ((PVar "pre") (PVar "s")) (EApp (EApp (EApp (EVar "stringSlice") (EApp (EVar "stringLength") (EVar "pre"))) (EApp (EVar "stringLength") (EVar "s"))) (EVar "s")))
(DTypeSig false "budgetFirstWord" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "budgetFirstWord" ((PVar "s")) (EMatch (EApp (EApp (EVar "splitOnChar") (ELit (LChar " "))) (EVar "s")) (arm (PList) () (EVar "s")) (arm (PCons (PVar "w") PWild) () (EVar "w"))))
(DTypeSig false "budgetAcked" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "budgetAcked" ((PVar "commitMessage") (PVar "token")) (EApp (EApp (EVar "contains") (EVar "token")) (EApp (EVar "budgetOverrideTokens") (EVar "commitMessage"))))
(DTypeSig false "budgetCountUnacked" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Int"))))
(DFunDef false "budgetCountUnacked" (PWild (PList)) (ELit (LInt 0)))
(DFunDef false "budgetCountUnacked" ((PVar "commitMessage") (PCons (PVar "t") (PVar "ts"))) (EIf (EApp (EApp (EVar "budgetAcked") (EVar "commitMessage")) (EVar "t")) (EApp (EApp (EVar "budgetCountUnacked") (EVar "commitMessage")) (EVar "ts")) (EIf (EVar "otherwise") (EBinOp "+" (ELit (LInt 1)) (EApp (EApp (EVar "budgetCountUnacked") (EVar "commitMessage")) (EVar "ts"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "budgetUncosted" (TyFun (TyApp (TyCon "List") (TyCon "GateCost")) (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "budgetUncosted" (PWild (PList)) (EListLit))
(DFunDef false "budgetUncosted" ((PVar "base") (PCons (PVar "g") (PVar "gs"))) (EIf (EBinOp "==" (EFieldAccess (EVar "g") "shard") (EVar "balOtherJob")) (EApp (EApp (EVar "budgetUncosted") (EVar "base")) (EVar "gs")) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "costOf") (EFieldAccess (EVar "g") "run")) (EVar "base")) (arm (PCon "Some" PWild) () (EApp (EApp (EVar "budgetUncosted") (EVar "base")) (EVar "gs"))) (arm (PCon "None") () (EBinOp "::" (ETuple (EFieldAccess (EVar "g") "name") (EApp (EVar "baselineKey") (EFieldAccess (EVar "g") "run"))) (EApp (EApp (EVar "budgetUncosted") (EVar "base")) (EVar "gs"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "budgetUncostedTokens" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "budgetUncostedTokens" ((PList)) (EListLit))
(DFunDef false "budgetUncostedTokens" ((PCons (PTuple (PVar "n") PWild) (PVar "ns"))) (EBinOp "::" (EBinOp "++" (EBinOp "++" (ELit (LString "uncosted:")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString ""))) (EApp (EVar "budgetUncostedTokens") (EVar "ns"))))
(DTypeSig false "budgetUncostedLines" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "budgetUncostedLines" (PWild (PList)) (EListLit))
(DFunDef false "budgetUncostedLines" ((PVar "commitMessage") (PCons (PTuple (PVar "n") (PVar "key")) (PVar "ns"))) (EBlock (DoLet false false (PVar "tok") (EBinOp "++" (EBinOp "++" (ELit (LString "uncosted:")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "")))) (DoLet false false (PVar "ack") (EIf (EApp (EApp (EVar "budgetAcked") (EVar "commitMessage")) (EVar "tok")) (ELit (LString " [ACKNOWLEDGED]")) (ELit (LString "")))) (DoExpr (EBinOp "::" (EApp (EVar "stringConcat") (EListLit (EVar "n") (ELit (LString " (baseline key '")) (EVar "key") (ELit (LString "')")) (EVar "ack") (ELit (LString " — remedy: re-ingest the baseline (test/gate_cost_ingest.sh) so this")) (ELit (LString " gate gets a sample; the `cost` field is present, the packer just has")) (ELit (LString " no price yet, so there is nothing to declare or split here.")) (ELit (LString " Two causes reach this line. A BRAND-NEW gate, which has no baseline")) (ELit (LString " row until the nightly ingest runs. Or a gate whose `run` path was")) (ELit (LString " renamed, which changes the key and abandons the old row: if clause")) (ELit (LString " (d) also fired in this run, that orphan and this line are the SAME")) (ELit (LString " gate seen from both sides, and they discharge together.")) (ELit (LString " To accept unpriced on purpose, paste:\n    Gate-Budget-Override: ")) (EVar "tok") (ELit (LString "\n")) (ELit (LString " A brand-new gate also reds a second, separate")) (ELit (LString " required check: `ci-gen-drift` runs `medaka gate balance --check`,")) (ELit (LString " and the balancer hard-refuses to run in the same commit that adds a")) (ELit (LString " gate with no cost sample — a hand-chosen `shard` does not fix this,")) (ELit (LString " only `medaka gate balance` may derive one. Discharge both in the same")) (ELit (LString " commit: get a real cost sample, then `medaka gate balance && make")) (ELit (LString " gen-ci` and commit both alongside this override.\n")))) (EApp (EApp (EVar "budgetUncostedLines") (EVar "commitMessage")) (EVar "ns"))))))
(DTypeSig false "budgetTimeoutMs" (TyFun (TyCon "String") (TyCon "Int")))
(DFunDef false "budgetTimeoutMs" ((PVar "cost")) (EBinOp "*" (EApp (EApp (EVar "timeoutFor") (ELit (LInt 0))) (EVar "cost")) (ELit (LInt 1000))))
(DTypeSig false "budgetToleratedMs" (TyFun (TyCon "String") (TyCon "Int")))
(DFunDef false "budgetToleratedMs" ((PVar "cost")) (EBinOp "/" (EBinOp "*" (EApp (EVar "budgetTimeoutMs") (EVar "cost")) (ELit (LInt 1000))) (EVar "balTargetMilli")))
(DTypeSig false "budgetOverClassGates" (TyFun (TyApp (TyCon "List") (TyCon "GateCost")) (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyApp (TyCon "List") (TyCon "Gate")))))
(DFunDef false "budgetOverClassGates" (PWild (PList)) (EListLit))
(DFunDef false "budgetOverClassGates" ((PVar "base") (PCons (PVar "g") (PVar "gs"))) (EIf (EBinOp "==" (EFieldAccess (EVar "g") "shard") (EVar "balOtherJob")) (EApp (EApp (EVar "budgetOverClassGates") (EVar "base")) (EVar "gs")) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "costOf") (EFieldAccess (EVar "g") "run")) (EVar "base")) (arm (PCon "None") () (EApp (EApp (EVar "budgetOverClassGates") (EVar "base")) (EVar "gs"))) (arm (PCon "Some" (PVar "ms")) ((GBool (EBinOp ">" (EVar "ms") (EApp (EVar "budgetToleratedMs") (EFieldAccess (EVar "g") "cost"))))) (EBinOp "::" (EVar "g") (EApp (EApp (EVar "budgetOverClassGates") (EVar "base")) (EVar "gs")))) (arm PWild () (EApp (EApp (EVar "budgetOverClassGates") (EVar "base")) (EVar "gs")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "budgetOverClassTokens" (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "budgetOverClassTokens" ((PList)) (EListLit))
(DFunDef false "budgetOverClassTokens" ((PCons (PVar "g") (PVar "gs"))) (EBinOp "::" (EBinOp "++" (EBinOp "++" (ELit (LString "over-class:")) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "name"))) (ELit (LString ""))) (EApp (EVar "budgetOverClassTokens") (EVar "gs"))))
(DTypeSig false "budgetTimeoutRemedy" (TyCon "String"))
(DFunDef false "budgetTimeoutRemedy" () (ELit (LString "Re-classing a gate changes its CI kill timeout (cheap=300s / medium=900s / heavy=3600s, `timeoutFor`) — pick deliberately, not just to silence this gate.")))
(DTypeSig false "budgetOverClassLines" (TyFun (TyApp (TyCon "List") (TyCon "GateCost")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "budgetOverClassLines" (PWild PWild (PList)) (EListLit))
(DFunDef false "budgetOverClassLines" ((PVar "base") (PVar "commitMessage") (PCons (PVar "g") (PVar "gs"))) (EBlock (DoLet false false (PVar "ms") (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "costOf") (EFieldAccess (EVar "g") "run")) (EVar "base")))) (DoLet false false (PVar "tok") (EBinOp "++" (EBinOp "++" (ELit (LString "over-class:")) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "name"))) (ELit (LString "")))) (DoLet false false (PVar "ack") (EIf (EApp (EApp (EVar "budgetAcked") (EVar "commitMessage")) (EVar "tok")) (ELit (LString " [ACKNOWLEDGED]")) (ELit (LString "")))) (DoExpr (EBinOp "::" (EApp (EVar "stringConcat") (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "name"))) (ELit (LString " ("))) (EApp (EVar "$core.display") (EFieldAccess (EVar "g") "cost"))) (ELit (LString ", measured "))) (EApp (EVar "$core.display") (EApp (EVar "balSecs") (EVar "ms")))) (ELit (LString ", tolerance-adjusted ceiling "))) (EApp (EVar "balSecs") (EApp (EVar "budgetToleratedMs") (EFieldAccess (EVar "g") "cost"))) (EBinOp "++" (EBinOp "++" (ELit (LString " of a ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EApp (EVar "timeoutFor") (ELit (LInt 0))) (EFieldAccess (EVar "g") "cost"))))) (ELit (LString "s timeout)"))) (EVar "ack") (ELit (LString " — remedy: declare a higher `cost` class, split the gate into cheaper")) (ELit (LString " pieces, or demote it with `tiers = [\"nightly\"]` so it leaves the")) (ELit (LString " merge-required path. ")) (EVar "budgetTimeoutRemedy") (ELit (LString " To accept the current cost on purpose, paste:\n    Gate-Budget-Override: ")) (EVar "tok") (ELit (LString "\n")))) (EApp (EApp (EApp (EVar "budgetOverClassLines") (EVar "base")) (EVar "commitMessage")) (EVar "gs"))))))
(DTypeSig false "budgetPoleFactor" (TyFun (TyCon "Setup") (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyFun (TyApp (TyCon "List") (TyCon "Shard")) (TyFun (TyApp (TyCon "List") (TyCon "GateCost")) (TyFun (TyApp (TyCon "List") (TyCon "RunRecord")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "Int")))))))))
(DFunDef false "budgetPoleFactor" ((PVar "setup") (PVar "gates") (PVar "shs") (PVar "base") (PVar "runs")) (EBlock (DoLet false false (PVar "wait") (EApp (EApp (EVar "balWaitMs") (EVar "setup")) (EVar "shs"))) (DoLet false false (PVar "cs") (EApp (EApp (EApp (EApp (EVar "balCands") (EVar "setup")) (EVar "wait")) (EVar "base")) (EVar "gates"))) (DoExpr (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "balTarget") (EVar "True")) (EVar "cs")) (EApp (EApp (EApp (EApp (EVar "balRows") (EFieldAccess (EVar "setup") "price")) (EVar "wait")) (EVar "runs")) (EVar "shs")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple PWild (PVar "rows")) () (ELet false (PVar "factor") (EApp (EApp (EVar "balFactorMilli") (EVar "cs")) (EVar "rows")) (EIf (EBinOp "<=" (EVar "factor") (EVar "balTargetMilli")) (EApp (EVar "Ok") (EVar "None")) (EApp (EVar "Ok") (EApp (EVar "Some") (EVar "factor"))))))))))))
(DTypeSig false "budgetPoleFloorLines" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "budgetPoleFloorLines" (PWild (PCon "None")) (EListLit))
(DFunDef false "budgetPoleFloorLines" ((PVar "commitMessage") (PCon "Some" (PVar "factor"))) (EBlock (DoLet false false (PVar "tok") (ELit (LString "pole-floor"))) (DoLet false false (PVar "ack") (EIf (EApp (EApp (EVar "budgetAcked") (EVar "commitMessage")) (EVar "tok")) (ELit (LString " [ACKNOWLEDGED]")) (ELit (LString "")))) (DoExpr (EBinOp "::" (EApp (EVar "stringConcat") (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "projected pole/floor ")) (EApp (EVar "$core.display") (EApp (EVar "balMilli") (EVar "factor")))) (ELit (LString " exceeds the budget "))) (EApp (EVar "$core.display") (EApp (EVar "balMilli") (EVar "balTargetMilli")))) (ELit (LString " (S-4)"))) (EVar "ack") (ELit (LString " — remedy: run `medaka gate balance` to see which row or gate needs to")) (ELit (LString " shrink, split the pole gate, or demote a heavy gate to")) (ELit (LString " `tiers = [\"nightly\"]`. To accept the current pole/floor on purpose, paste:\n    Gate-Budget-Override: ")) (EVar "tok") (ELit (LString "\n")))) (EListLit)))))
(DTypeSig false "budgetLiveKeys" (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "budgetLiveKeys" ((PList)) (EListLit))
(DFunDef false "budgetLiveKeys" ((PCons (PVar "g") (PVar "gs"))) (EBinOp "::" (EApp (EVar "baselineKey") (EFieldAccess (EVar "g") "run")) (EApp (EVar "budgetLiveKeys") (EVar "gs"))))
(DTypeSig false "budgetOrphanNames" (TyFun (TyApp (TyCon "List") (TyCon "GateCost")) (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "budgetOrphanNames" ((PVar "base") (PVar "gates")) (EApp (EApp (EVar "orphanBaselineNames") (EApp (EVar "budgetLiveKeys") (EVar "gates"))) (EVar "base")))
(DTypeSig false "budgetOrphanTokens" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "budgetOrphanTokens" ((PList)) (EListLit))
(DFunDef false "budgetOrphanTokens" ((PCons (PVar "n") (PVar "ns"))) (EBinOp "::" (EBinOp "++" (EBinOp "++" (ELit (LString "orphan:")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString ""))) (EApp (EVar "budgetOrphanTokens") (EVar "ns"))))
(DTypeSig false "budgetOrphanLines" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "budgetOrphanLines" (PWild (PList)) (EListLit))
(DFunDef false "budgetOrphanLines" ((PVar "commitMessage") (PCons (PVar "n") (PVar "ns"))) (EBlock (DoLet false false (PVar "tok") (EBinOp "++" (EBinOp "++" (ELit (LString "orphan:")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "")))) (DoLet false false (PVar "ack") (EIf (EApp (EApp (EVar "budgetAcked") (EVar "commitMessage")) (EVar "tok")) (ELit (LString " [ACKNOWLEDGED]")) (ELit (LString "")))) (DoExpr (EBinOp "::" (EApp (EVar "stringConcat") (EListLit (EVar "n") (EVar "ack") (ELit (LString " — a cost baseline row for a gate the registry no longer declares")) (ELit (LString " — remedy: `sh test/gate_cost_ingest.sh --baseline test/gate_cost_baseline.json")) (ELit (LString " --registry test/gates.toml` (#2770) drops every orphaned row and prints")) (ELit (LString " what it dropped; re-run `medaka gate balance` and `make gen-ci` after.")) (ELit (LString " To accept the stale row on")) (ELit (LString " purpose, paste:\n    Gate-Budget-Override: ")) (EVar "tok") (ELit (LString "\n")))) (EApp (EApp (EVar "budgetOrphanLines") (EVar "commitMessage")) (EVar "ns"))))))
(DTypeSig false "budgetIndent" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "budgetIndent" ((PList)) (EListLit))
(DFunDef false "budgetIndent" ((PCons (PVar "x") (PVar "xs"))) (EBinOp "::" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "x"))) (ELit (LString ""))) (EApp (EVar "budgetIndent") (EVar "xs"))))
(DTypeSig false "budgetSection" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))))
(DFunDef false "budgetSection" (PWild (PList)) (ELit (LString "")))
(DFunDef false "budgetSection" ((PVar "title") (PVar "lines")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "title"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "listLen") (EVar "lines"))))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EApp (EVar "joinNl") (EApp (EVar "budgetIndent") (EVar "lines"))))) (ELit (LString "\n\n"))))
(DTypeSig false "budgetReport" (TyFun (TyApp (TyCon "List") (TyCon "GateCost")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "Gate")) (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))))))
(DFunDef false "budgetReport" ((PVar "base") (PVar "commitMessage") (PVar "uncosted") (PVar "overClass") (PVar "poleFactorOpt") (PVar "orphans")) (EBlock (DoLet false false (PVar "aLines") (EApp (EApp (EVar "budgetUncostedLines") (EVar "commitMessage")) (EVar "uncosted"))) (DoLet false false (PVar "bLines") (EApp (EApp (EApp (EVar "budgetOverClassLines") (EVar "base")) (EVar "commitMessage")) (EVar "overClass"))) (DoLet false false (PVar "cLines") (EApp (EApp (EVar "budgetPoleFloorLines") (EVar "commitMessage")) (EVar "poleFactorOpt"))) (DoLet false false (PVar "dLines") (EApp (EApp (EVar "budgetOrphanLines") (EVar "commitMessage")) (EVar "orphans"))) (DoLet false false (PVar "aUnacked") (EApp (EApp (EVar "budgetCountUnacked") (EVar "commitMessage")) (EApp (EVar "budgetUncostedTokens") (EVar "uncosted")))) (DoLet false false (PVar "bUnacked") (EApp (EApp (EVar "budgetCountUnacked") (EVar "commitMessage")) (EApp (EVar "budgetOverClassTokens") (EVar "overClass")))) (DoLet false false (PVar "cCount") (EMatch (EVar "poleFactorOpt") (arm (PCon "None") () (ELit (LInt 0))) (arm (PCon "Some" PWild) () (ELit (LInt 1))))) (DoLet false false (PVar "cUnacked") (EIf (EBinOp "==" (EVar "cCount") (ELit (LInt 0))) (ELit (LInt 0)) (EIf (EApp (EApp (EVar "budgetAcked") (EVar "commitMessage")) (ELit (LString "pole-floor"))) (ELit (LInt 0)) (ELit (LInt 1))))) (DoLet false false (PVar "dUnacked") (EApp (EApp (EVar "budgetCountUnacked") (EVar "commitMessage")) (EApp (EVar "budgetOrphanTokens") (EVar "orphans")))) (DoLet false false (PVar "total") (EBinOp "+" (EBinOp "+" (EBinOp "+" (EApp (EVar "listLen") (EVar "uncosted")) (EApp (EVar "listLen") (EVar "overClass"))) (EVar "cCount")) (EApp (EVar "listLen") (EVar "orphans")))) (DoLet false false (PVar "unacked") (EBinOp "+" (EBinOp "+" (EBinOp "+" (EVar "aUnacked") (EVar "bUnacked")) (EVar "cUnacked")) (EVar "dUnacked"))) (DoLet false false (PVar "body") (EApp (EVar "stringConcat") (EListLit (EApp (EApp (EVar "budgetSection") (ELit (LString "no cost baseline entry (clause a)"))) (EVar "aLines")) (EApp (EApp (EVar "budgetSection") (ELit (LString "over declared class, tolerance-adjusted (clause b)"))) (EVar "bLines")) (EApp (EApp (EVar "budgetSection") (ELit (LString "projected pole/floor over budget (clause c)"))) (EVar "cLines")) (EApp (EApp (EVar "budgetSection") (ELit (LString "baseline row names no registry gate (clause d)"))) (EVar "dLines"))))) (DoExpr (EIf (EBinOp "==" (EVar "total") (ELit (LInt 0))) (EApp (EVar "Ok") (ELit (LString "medaka gate budget: OK — 0 violations.\n"))) (EIf (EBinOp "==" (EVar "unacked") (ELit (LInt 0))) (EApp (EVar "Ok") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "body"))) (ELit (LString "medaka gate budget: "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "total")))) (ELit (LString " violation(s), all acknowledged by commit-message trailer — OK.\n")))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "body"))) (ELit (LString "medaka gate budget: FAIL — "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "unacked")))) (ELit (LString " of "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "total")))) (ELit (LString " violation(s) not acknowledged. Paste the `Gate-Budget-Override:` trailer(s) shown above onto your commit message to accept them on purpose.\n")))))))))
(DTypeSig true "budgetOutput" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))))))
(DFunDef false "budgetOutput" ((PVar "regPath") (PVar "regSrc") (PVar "baseSrc") (PVar "gateOrcs") (PVar "entries") (PVar "multicall") (PVar "commitMessage")) (EMatch (EApp (EVar "parseRegistry") (EVar "regSrc")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate budget: ")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "gates")) () (EMatch (EApp (EVar "parseShards") (EVar "regSrc")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate budget: ")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "shs")) () (EMatch (EApp (EVar "parseCostBaseline") (EVar "baseSrc")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate budget: ")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "base")) () (EMatch (EApp (EVar "parseCostRuns") (EVar "baseSrc")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate budget: ")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "runs")) () (EMatch (EApp (EApp (EVar "balUnknownRows") (EVar "shs")) (EVar "gates")) (arm (PCons (PVar "u") (PVar "us")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate budget: ")) (EApp (EVar "$core.display") (EVar "regPath"))) (ELit (LString ": gate(s) name a shard with no [[shard]] row: "))) (EApp (EVar "$core.display") (EApp (EVar "joinSpace") (EBinOp "::" (EVar "u") (EVar "us"))))) (ELit (LString "\n"))))) (arm (PList) () (EBlock (DoLet false false (PVar "uncosted") (EApp (EApp (EVar "budgetUncosted") (EVar "base")) (EVar "gates"))) (DoLet false false (PVar "overClass") (EApp (EApp (EVar "budgetOverClassGates") (EVar "base")) (EVar "gates"))) (DoLet false false (PVar "orphans") (EApp (EApp (EVar "budgetOrphanNames") (EVar "base")) (EVar "gates"))) (DoLet false false (PVar "factor") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "balSetupOf") (EVar "baseSrc")) (EVar "gateOrcs")) (EVar "entries")) (EVar "multicall"))) (ELam ((PVar "setup")) (EApp (EApp (EApp (EApp (EApp (EVar "budgetPoleFactor") (EVar "setup")) (EVar "gates")) (EVar "shs")) (EVar "base")) (EVar "runs"))))) (DoExpr (EMatch (EVar "factor") (arm (PCon "Err" (PVar "m")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka gate budget: ")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "\n"))))) (arm (PCon "Ok" (PVar "poleFactorOpt")) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "budgetReport") (EVar "base")) (EVar "commitMessage")) (EVar "uncosted")) (EVar "overClass")) (EVar "poleFactorOpt")) (EVar "orphans")))))))))))))))))
