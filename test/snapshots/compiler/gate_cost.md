# META
source_lines=630
stages=DESUGAR,MARK
# SOURCE
{- gate_cost.mdk — reads `test/gate_cost_baseline.json`, the measured cost of each
   gate, which `test/gate_cost_ingest.sh` writes from the timing reports of CI runs.

   A row's key is the label `test/run_gates.sh` gives the gate, made from the path
   of its script (`baselineKey`), and not the registry's `name`.  The two are equal
   for a gate directly under `test/` and differ for every other: the registry has
   `sqlite/test/select_oracle` where the baseline has sqlite_test_select_oracle.
   So a join on `name` finds no cost for those gates; join on
   `baselineKey g.run`, and treat a miss as an error, never as a cost of zero. -}

import json.{Json(..), asArray, asBool, asInt, asString, get, parse}
import support.util.{
  contains,
  endsWith,
  joinWith,
  listLen,
  splitOnChar,
  startsWith,
  testFileSuffix,
}

{- | One gate's measured cost.  `medianMs` is the lower median, in milliseconds, of
   the samples kept, and `samples` how many it was taken over.

   `ms` is those samples, in the order they were ingested.  The balancer schedules
   by `medianMs` and reads `ms` to state how far off that is, which means taking the
   median of some of a gate's samples and grading it by another (`balOosBlock`).

   `sampleRuns` is the `runId` each of those samples came from, in the same order,
   or the empty string where the file does not say.  The place of a sample does not
   give its run: the ingester trims `runs[]` by rows and each gate's `ms` by samples,
   so the i-th sample need not be the i-th run's.  A file without the field reads as
   all empty, and a reader that needs the run says it has none. -}
public export data GateCost = GateCost {
  name : String,
  medianMs : Int,
  samples : Int,
  ms : List Int,
  sampleRuns : List String,
}

{- | The baseline's key for a gate, from that gate's `run` script path.

   Mirrors gate_name in `test/run_gates.sh` exactly: strip a trailing
   `_test.mdk` (a `kind = "native"` gate's module) OR a trailing `.sh` (a
   `kind = "exec"` gate's script), replace every `/` with `_`, then strip one
   leading `test_`. A `kind = "native"` gate's `run` is `test/<name>_test.mdk`,
   so stripping the `_test.mdk` suffix yields the SAME key its `.sh` carried
   before a migration — not cosmetic: `test/gate_cost_baseline.json` is keyed
   by this label, so a migrated gate keeps its cost history instead of
   arriving uncosted and hard-refusing `medaka gate balance`.

   > baselineKey "test/diff_compiler_lexer.sh"
   "diff_compiler_lexer"

   > baselineKey "sqlite/test/select_oracle.sh"
   "sqlite_test_select_oracle"

   > baselineKey "test/native_fixtures/run.sh"
   "native_fixtures_run"

   > baselineKey "pds/test/repo_vectors.sh"
   "pds_test_repo_vectors"

   > baselineKey "test/effect_set_domain_test.mdk"
   "effect_set_domain" -}
export
baselineKey : String -> String
baselineKey run =
  let noExt = dropDotSh (dropTestMdk run)
  let flat = joinWith "_" (splitOnChar '/' noExt)
  dropTestPrefix flat

-- `stripSuffix`/`stripPrefix` without pulling `stdlib/string` in for two uses
-- ([T-STDLIB-IMPORT]) — `stringSlice`/`stringLength` are prelude builtins.
dropDotSh : String -> String
dropDotSh s
  | stringLength s > 3
    && stringSlice (stringLength s - 3) (stringLength s) s == ".sh" =
    stringSlice 0 (stringLength s - 3) s
  | otherwise = s

-- A `kind = "native"` gate's `run` ends `_test.mdk`, not `.sh`; strip that
-- suffix FIRST (mirrors gate_name's sed order) so a native gate's key
-- collapses onto the same label its pre-migration `.sh` used.
dropTestMdk : String -> String
dropTestMdk s =
  let keep = stringLength s - stringLength testFileSuffix
  if keep > 0 && endsWith testFileSuffix s then stringSlice 0 keep s else s

dropTestPrefix : String -> String
dropTestPrefix s
  | startsWith "test_" s = stringSlice 5 (stringLength s) s
  | otherwise = s

-- ── Reading the baseline ────────────────────────────────────────────────────

{- | The schema string this reader understands.  A baseline carrying any other
   value is REFUSED rather than read on a best-effort basis: the fields are
   the same shape a future `/2` would plausibly keep while changing what
   `medianMs` MEANS, and a packer silently fed the wrong statistic is exactly
   the failure this whole slice exists to make impossible. -}
export
costSchema : String
costSchema = "gate-cost-baseline/1"

costEntry : String -> Int -> Json -> Result String GateCost
costEntry sect i e = match asString (orNull (get "name" e))
  None =>
    Err
      "gate cost baseline: \{sect}[\{intToString i}]: missing string field 'name'"
  Some n => match asInt (orNull (get "medianMs" e))
    None =>
      Err
        "gate cost baseline: \{sect}[\{intToString i}] '\{n}': missing integer field 'medianMs'"
    Some ms if ms < 0 =>
      Err
        "gate cost baseline: \{sect}[\{intToString i}] '\{n}': negative medianMs \{intToString ms}"
    Some ms => match asInt (orNull (get "samples" e))
      None =>
        Err
          "gate cost baseline: \{sect}[\{intToString i}] '\{n}': missing integer field 'samples'"
      Some sc if sc < 1 =>
        Err
          "gate cost baseline: \{sect}[\{intToString i}] '\{n}': samples must be >= 1, got \{intToString sc}"
      Some sc => match costSamples sect i n e
        Err m => Err m
        -- `samples` and `ms` are two spellings of the same fact, so a row
        -- where they disagree is REFUSED rather than reconciled: the whole
        -- point of retaining the raw samples is that a reader can re-derive
        -- the statistic from them, and a count that does not describe the
        -- array makes every such derivation quietly wrong.
        Ok raw if listLen raw /= sc =>
          Err
            "gate cost baseline: \{sect}[\{intToString i}] '\{n}': samples is \{intToString sc} but 'ms' holds \{intToString (listLen raw)} value(s)"
        Ok raw =>
          map
            (rids => GateCost {
              name = n,
              medianMs = ms,
              samples = sc,
              ms = raw,
              sampleRuns = rids,
            })
            (costSampleRuns sect i n e (listLen raw))

-- The retained raw samples of one `gates[]` entry.  Required, not optional:
-- every baseline this reader has ever accepted carries them (the ingester has
-- written `ms` since its first commit), and treating a missing array as an
-- empty one would silently turn "this file predates the field" into "this
-- gate has no evidence", which reads as a thin-evidence finding rather than
-- as the schema error it is.
costSamples : String -> Int -> String -> Json -> Result String (List Int)
costSamples sect i n e = match asArray (orNull (get "ms" e))
  None =>
    Err
      "gate cost baseline: \{sect}[\{intToString i}] '\{n}': missing array field 'ms'"
  Some arr => costSampleInts sect i n arr 0 (arrayLength arr) []

costSampleInts : String ->
  Int ->
  String ->
  Array Json ->
  Int ->
  Int ->
  List Int ->
  Result String (List Int)
costSampleInts sect i n arr k0 len acc0 = go k0 acc0
  where
    go k acc
      | k >= len = Ok (reverseInts acc [])
      | otherwise = match asInt (arrayGetUnsafe k arr)
        None =>
          Err
            "gate cost baseline: \{sect}[\{intToString i}] '\{n}': ms[\{intToString k}] is not an integer"
        Some v if v < 0 =>
          Err
            "gate cost baseline: \{sect}[\{intToString i}] '\{n}': ms[\{intToString k}] is negative (\{intToString v})"
        Some v => go (k + 1) (v :: acc)

-- The per-sample run attribution of one `gates[]` entry — OPTIONAL, unlike
-- `ms`, and the asymmetry is deliberate.  `ms` has been written by every
-- ingester that ever produced a baseline, so its absence is a schema error;
-- `sampleRuns` was added by FR-1 and every baseline committed before it
-- legitimately lacks the field.  Absent (or explicitly null) therefore reads
-- as "this file predates the field" -> every sample UNATTRIBUTED, which is
-- the true statement about it; see the `GateCost` doc-comment for why
-- reconstructing it by position is the defect rather than the fix.
--
-- PRESENT-BUT-WRONG is still an error: a `sampleRuns` whose length does not
-- match `ms` cannot be a per-sample attribution of those samples under any
-- reading, and silently truncating or padding it would put the alignment bug
-- back in a new place.
costSampleRuns : String ->
  Int ->
  String ->
  Json ->
  Int ->
  Result String (List String)
costSampleRuns sect i n e want = match get "sampleRuns" e
  None => Ok (blankRuns want)
  Some JNull => Ok (blankRuns want)
  Some j => match asArray j
    None =>
      Err
        "gate cost baseline: \{sect}[\{intToString i}] '\{n}': 'sampleRuns' is present but is not an array"
    Some arr if arrayLength arr /= want =>
      Err
        "gate cost baseline: \{sect}[\{intToString i}] '\{n}': 'sampleRuns' holds \{intToString (arrayLength arr)} entr(ies) but 'ms' holds \{intToString want}"
    Some arr => costSampleRunStrs sect i n arr 0 want []

costSampleRunStrs : String ->
  Int ->
  String ->
  Array Json ->
  Int ->
  Int ->
  List String ->
  Result String (List String)
costSampleRunStrs sect i n arr k0 len acc0 = go k0 acc0
  where
    go k acc
      | k >= len = Ok (reverseStrs acc [])
      | otherwise = match asString (arrayGetUnsafe k arr)
        None =>
          Err
            "gate cost baseline: \{sect}[\{intToString i}] '\{n}': sampleRuns[\{intToString k}] is not a string"
        Some v => go (k + 1) (v :: acc)

-- `n` unattributed slots — the empty string is the sentinel, and it can never
-- collide with a real runId (Actions' `github.run_id` is a nonempty decimal).
blankRuns : Int -> List String
blankRuns n
  | n <= 0 = []
  | otherwise = "" :: blankRuns (n - 1)

reverseStrs : List String -> List String -> List String
reverseStrs [] acc = acc
reverseStrs (x :: xs) acc = reverseStrs xs (x :: acc)

reverseInts : List Int -> List Int -> List Int
reverseInts [] acc = acc
reverseInts (x :: xs) acc = reverseInts xs (x :: acc)

orNull : Option Json -> Json
orNull None = JNull
orNull (Some j) = j

costEntries : Array Json ->
  Int ->
  Int ->
  List GateCost ->
  Result String (List GateCost)
costEntries arr i0 n acc0 = go i0 acc0
  where
    go i acc
      | i >= n = Ok (reverseCosts acc [])
      | otherwise = match costEntry "gates" i (arrayGetUnsafe i arr)
        Err m => Err m
        Ok c => go (i + 1) (c :: acc)

reverseCosts : List GateCost -> List GateCost -> List GateCost
reverseCosts [] acc = acc
reverseCosts (c :: cs) acc = reverseCosts cs (c :: acc)

{- | Parse a cost baseline's JSON source into its per-gate costs, in file
   order.  An empty `gates` array is an error for the same reason an empty
   registry is: "nothing has a measured cost" must not present as a
   well-formed answer a packer can proceed from. -}
export
parseCostBaseline : String -> Result String (List GateCost)
parseCostBaseline src = match parse src
  Err m => Err "gate cost baseline: \{m}"
  Ok doc => match asString (orNull (get "schema" doc))
    None => Err "gate cost baseline: missing top-level string field 'schema'"
    Some sc if sc /= costSchema =>
      Err
        "gate cost baseline: unsupported schema '\{sc}' (this reader understands '\{costSchema}')"
    Some _ => match asArray (orNull (get "gates" doc))
      None => Err "gate cost baseline: missing top-level array field 'gates'"
      Some arr if arrayLength arr == 0 =>
        Err "gate cost baseline: 'gates' is empty"
      Some arr => costEntries arr 0 (arrayLength arr) []

-- ── Oracle build cost ────────────────────────────────────────────────────────

{- | One `oracles[]` row of the baseline: what a CI row pays to COLD-build one
   test oracle, in the same shape as a gate's cost (`row`: lower-median
   `medianMs` over the retained `ms`, `sampleRuns` per sample) plus the `JOBS`
   each build ran under (`jobs`, same order as `ms`; empty when the row
   predates the field).  Build wall time depends on the concurrency it was
   measured at, so a consumer must be able to see it. -}
public export data OracleCost = OracleCost { row : GateCost, jobs : List Int }

oracleEntry : Int -> Json -> Result String OracleCost
oracleEntry i e = do
  c <- costEntry "oracles" i e
  match get "jobs" e
    None => Ok OracleCost { row = c, jobs = [] }
    Some JNull => Ok OracleCost { row = c, jobs = [] }
    Some j => match asArray j
      None =>
        Err
          "gate cost baseline: oracles[\{intToString i}] '\{c.name}': 'jobs' is present but is not an array"
      Some arr if arrayLength arr /= listLen c.ms =>
        Err
          "gate cost baseline: oracles[\{intToString i}] '\{c.name}': 'jobs' holds \{intToString (arrayLength arr)} entr(ies) but 'ms' holds \{intToString (listLen c.ms)}"
      Some arr =>
        map
          (js => OracleCost { row = c, jobs = js })
          (costSampleInts "oracles" i c.name arr 0 (arrayLength arr) [])

oracleEntries : Array Json ->
  Int ->
  Int ->
  List OracleCost ->
  Result String (List OracleCost)
oracleEntries arr i0 n acc0 = go i0 acc0
  where
    go i acc
      | i >= n = Ok (reverseOracles acc [])
      | otherwise = match oracleEntry i (arrayGetUnsafe i arr)
        Err m => Err m
        Ok c => go (i + 1) (c :: acc)

reverseOracles : List OracleCost -> List OracleCost -> List OracleCost
reverseOracles [] acc = acc
reverseOracles (c :: cs) acc = reverseOracles cs (c :: acc)

{- | Parse a baseline's `oracles[]` section.  A baseline without the section
   (an older one) reads as no oracle rows; a row that is not
   a well-formed cost row (no `ms`, a non-integer sample, `samples` disagreeing
   with `ms`) rejects the whole parse, exactly as for `gates[]`. -}
export
parseOracleCosts : String -> Result String (List OracleCost)
parseOracleCosts src = match parse src
  Err m => Err "gate cost baseline: \{m}"
  Ok doc => match get "oracles" doc
    None => Ok []
    Some JNull => Ok []
    Some j => match asArray j
      None => Err "gate cost baseline: 'oracles' is present but is not an array"
      Some arr => oracleEntries arr 0 (arrayLength arr) []

-- ── The packing statistic (S-2, #2222) ──────────────────────────────────────

{- | The number the balancer schedules a gate by: the lower median of its samples.

   A median is low on average, since of an even count it takes the lower of the two
   middle samples.  It is kept because it does not follow a single wild sample, and
   one gate's hiccup of fifty times its cost would fill a whole row; the comparison
   with the other statistics tried is in `docs/ops/GATE-REGISTRY-DESIGN.md` §10.
   Its error is reported (`balOosBlock`) and not corrected by a factor, which would
   be right for one count of samples only.

   It agrees with `medianMs` on any file the ingester wrote, and `balOosBlock`
   reports the rows where it does not.

   > packStat [7]
   7

   > packStat [10, 20, 30]
   20

   > packStat [20, 10]
   10 -}
export
packStat : List Int -> Int
packStat [] = 0
packStat xs =
  let s = costSortInts xs
  -- Lower median: n=4 -> 2nd, n=5 -> 3rd.  Mirrors `median()` in
  -- test/gate_cost_ingest.sh exactly; the two must never drift.
  costNth ((listLen s + 1) / 2 - 1) s

-- Insertion sort.  A gate holds at most 9 samples, so the
-- quadratic is nine comparisons and a merge sort would be more code than
-- the thing it sorts.
costSortInts : List Int -> List Int
costSortInts [] = []
costSortInts (x :: xs) = costInsert x (costSortInts xs)

costInsert : Int -> List Int -> List Int
costInsert x [] = x :: []
costInsert x (y :: ys)
  | x <= y = x :: y :: ys
  | otherwise = y :: costInsert x ys

costNth : Int -> List Int -> Int
costNth _ [] = 0
costNth i (x :: xs)
  | i <= 0 = x
  | otherwise = costNth (i - 1) xs

-- ── The gate-set digest (S-2, #2223) ────────────────────────────────────────

{- | A digest of a set of baseline keys, the same in any order.

   It says whether a recorded run measured the gates a row holds now
   (`balCalibStaleness`).  A count would miss one gate exchanged for another, and
   the names would put a long line in a file people read.

   The order is ignored because `run_gates.sh` reports the gates as its patterns
   resolve and the registry lists them as enrolled.

   Only that annotation reads it, so a collision costs a missing "[STALE]".
   `_digest` in `test/gate_cost_ingest.sh` is the same function in awk, and the two
   agree on ASCII, which is all a repository path here holds. -}
export
gateSetDigest : List String -> Int
gateSetDigest ns = gateSetDigestGo ns 0

gateSetDigestGo : List String -> Int -> Int
gateSetDigestGo [] acc = acc
gateSetDigestGo (n :: ns) acc =
  gateSetDigestGo ns ((acc + gateNameHash n) % costHashMod)

{- | One gate key's hash: the classic `h = h * 131 + c` polynomial, reduced
   mod 2^31-1 at every step so the running value never leaves the range awk's
   double-precision arithmetic represents exactly (2147483646 * 131 is ~2.8e11,
   well inside 2^53).  The seed is 7 rather than 0 so a leading NUL-ish or
   empty key is not a fixed point.

   > gateNameHash ""
   7 -}
export
gateNameHash : String -> Int
gateNameHash s =
  let a = stringToChars s
  gateNameHashGo a 0 (arrayLength a) 7

gateNameHashGo : Array Char -> Int -> Int -> Int -> Int
gateNameHashGo a i0 n hash0 = go i0 hash0
  where
    go i h
      | i >= n = h
      | otherwise =
        go (i + 1) ((h * 131 + charCode (arrayGetUnsafe i a)) % costHashMod)

costHashMod : Int
costHashMod = 2147483647

-- ── The recorded runs ───────────────────────────────────────────────────────
--
-- `runs[]` has one entry per CI row and run, keyed "<runId>:<runAttempt>:<shard>".
-- Everything but the key is optional, since older entries lack it, and an absent
-- field is unknown, never zero:
--
--   jobs          how many gates the row ran at once
--   parallel      whether it ran them at once at all
--   rowElapsedMs  the wall clock of the row's `run_gates.sh`
--   jobWallMs     the wall clock of the row's Actions job, from the Actions API
--   gates         how many gates the row held at ingest
--   gatesDigest   `gateSetDigest` of those gates
--
-- `jobs` and `parallel` decide how a row is modelled (`balJobsFor`); the others are
-- read only by the calibration report (`balCalibLine`, `balJobLine`).

{- | One `runs[]` provenance row. -}
public export data RunRecord = RunRecord {
  key : String,
  runId : String,
  shard : String,
  jobs : Option Int,
  parallel : Option Bool,
  rowElapsedMs : Option Int,
  jobWallMs : Option Int,
  gates : Option Int,
  gatesDigest : Option Int,
}

runEntry : Int -> Json -> Result String RunRecord
runEntry i e = match asString (orNull (get "key" e))
  None =>
    Err "gate cost baseline: runs[\{intToString i}]: missing string field 'key'"
  Some k => match asString (orNull (get "runId" e))
    None =>
      Err
        "gate cost baseline: runs[\{intToString i}] '\{k}': missing string field 'runId'"
    Some rid => match asString (orNull (get "shard" e))
      None =>
        Err
          "gate cost baseline: runs[\{intToString i}] '\{k}': missing string field 'shard'"
      Some sh => Ok RunRecord {
        key = k,
        runId = rid,
        shard = sh,
        jobs = asInt (orNull (get "jobs" e)),
        parallel = asBool (orNull (get "parallel" e)),
        rowElapsedMs = asInt (orNull (get "rowElapsedMs" e)),
        jobWallMs = asInt (orNull (get "jobWallMs" e)),
        gates = asInt (orNull (get "gates" e)),
        gatesDigest = asInt (orNull (get "gatesDigest" e)),
      }

runEntries : Array Json ->
  Int ->
  Int ->
  List RunRecord ->
  Result String (List RunRecord)
runEntries arr i0 n acc0 = go i0 acc0
  where
    go i acc
      | i >= n = Ok (reverseRuns acc [])
      | otherwise = match runEntry i (arrayGetUnsafe i arr)
        Err m => Err m
        Ok r => go (i + 1) (r :: acc)

reverseRuns : List RunRecord -> List RunRecord -> List RunRecord
reverseRuns [] acc = acc
reverseRuns (r :: rs) acc = reverseRuns rs (r :: acc)

{- | Parse a cost baseline's `runs[]` provenance rows, in file order (oldest
   first — the ingester appends new runs after old ones, dropping only past
   `--max-runs`).  A missing top-level `runs` array is an error, same as a
   missing `gates` one; an EMPTY `runs` array is not — a freshly-created
   baseline before its first ingest legitimately has none. -}
export
parseCostRuns : String -> Result String (List RunRecord)
parseCostRuns src = match parse src
  Err m => Err "gate cost baseline: \{m}"
  Ok doc => match asArray (orNull (get "runs" doc))
    None => Err "gate cost baseline: missing top-level array field 'runs'"
    Some arr => runEntries arr 0 (arrayLength arr) []

{- | The most recently ingested `runs[]` row for a given shard, or `None` if
   the shard has never been recorded.  "Most recent" is file order: the
   ingester only ever appends. -}
export
latestRunForShard : String -> List RunRecord -> Option RunRecord
latestRunForShard sh rs = latestRunGo sh rs None

latestRunGo : String -> List RunRecord -> Option RunRecord -> Option RunRecord
latestRunGo _ [] acc = acc
latestRunGo sh (r :: rs) acc
  | r.shard == sh = latestRunGo sh rs (Some r)
  | otherwise = latestRunGo sh rs acc

{- | The measured cost of the gate whose script path is `run`, or `None` when
   the baseline has no row for it.  Linear — the caller does this once per
   gate over a ~200-row baseline, and a scan beats standing a map up for it. -}
export
costOf : String -> List GateCost -> Option Int
costOf run cs = costOfKey (baselineKey run) cs

-- The key is derived ONCE, not per element: `baselineKey` inside the loop
-- would re-split the path 202 times per gate, 40k times per run.
costOfKey : String -> List GateCost -> Option Int
costOfKey _ [] = None
costOfKey k (c :: cs)
  | c.name == k = Some c.medianMs
  | otherwise = costOfKey k cs

{- | The whole baseline row for the gate whose script path is `run`, not just
   its median.  `costOf` answers what the packer SCHEDULES by; this answers
   what the packer's estimate was DERIVED from, which is what stating an
   out-of-sample error needs.  Same linear scan, same join key, same
   "a miss is a miss, never a zero" contract. -}
export
costRowOf : String -> List GateCost -> Option GateCost
costRowOf run cs = costRowOfKey (baselineKey run) cs

costRowOfKey : String -> List GateCost -> Option GateCost
costRowOfKey _ [] = None
costRowOfKey k (c :: cs)
  | c.name == k = Some c
  | otherwise = costRowOfKey k cs

{- | Baseline rows whose key names no gate in `liveKeys` — a cost history kept
   for a gate the registry no longer declares.  The reverse direction of
   `costOf`'s "a miss is a miss": that join asks "does this registry gate have
   a price", and nothing anywhere asks the other question, "does this priced
   row still name a gate".  `liveKeys` is the caller's `baselineKey g.run` for
   every registry entry — this module takes the already-derived keys rather
   than the registry's `Gate` type, so it stays free of a dependency on
   `gate_registry.mdk`'s types.

   > orphanBaselineNames ["a", "b"] []
   []

   > orphanBaselineNames ["a"] (GateCost { name = "a", medianMs = 1, samples = 1, ms = [1], sampleRuns = [""] } :: [])
   []

   > orphanBaselineNames ["a"] (GateCost { name = "gone", medianMs = 1, samples = 1, ms = [1], sampleRuns = [""] } :: [])
   ["gone"] -}
export
orphanBaselineNames : List String -> List GateCost -> List String
orphanBaselineNames _ [] = []
orphanBaselineNames liveKeys (c :: cs)
  | contains c.name liveKeys = orphanBaselineNames liveKeys cs
  | otherwise = c.name :: orphanBaselineNames liveKeys cs

-- ── Properties ──────────────────────────────────────────────────────────────

prop "baselineKey leaves a test/ gate's stem alone" (n : Int) =
  baselineKey "test/g\{intToString n}.sh" == "g\{intToString n}"

prop "baselineKey flattens every separator" (n : Int) =
  baselineKey "a/b/c\{intToString n}.sh" == "a_b_c\{intToString n}"

prop "baselineKey is idempotent on an already-flat key" (n : Int) =
  baselineKey (baselineKey "test/g\{intToString n}.sh")
    == baselineKey "test/g\{intToString n}.sh"

-- LAW: a `kind = "native"` gate's key must survive its own migration — the
-- SAME stem, whether the gate is still `.sh` or has become `_test.mdk`.
prop "baselineKey agrees across a native migration" (n : Int) =
  baselineKey "test/g\{intToString n}_test.mdk"
    == baselineKey "test/g\{intToString n}.sh"

prop "packStat of one sample is that sample" (n : Int) = packStat (n :: []) == n

-- The robustness property the whole choice of statistic rests on: a single
-- wild sample among three cannot move the answer.  pds_test_repo_vectors
-- is this property with real numbers.
prop "one wild sample among three does not move packStat" (n : Int) =
  packStat (n :: n + 1 :: n + 1000000 :: []) == n + 1
    && packStat (n + 1000000 :: n :: n + 1 :: []) == n + 1

-- Order-independence is REQUIRED, not incidental: the ingester digests a
-- report's gates in pattern-resolution order and the balancer digests the
-- registry's in enrolment order.
prop "gateSetDigest ignores order" (n : Int) =
  gateSetDigest ("a\{intToString n}" :: "b\{intToString n}" :: [])
    == gateSetDigest ("b\{intToString n}" :: "a\{intToString n}" :: [])

-- ...and a swap at equal size must NOT be, which is the whole of #2223.
prop "gateSetDigest separates a same-size swap" (n : Int) =
  gateSetDigest ("a\{intToString n}" :: "b\{intToString n}" :: [])
    /= gateSetDigest ("a\{intToString n}" :: "c\{intToString n}" :: [])
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "asArray" false) (mem "asBool" false) (mem "asInt" false) (mem "asString" false) (mem "get" false) (mem "parse" false))))
(DUse false (UseGroup ("support" "util") ((mem "contains" false) (mem "endsWith" false) (mem "joinWith" false) (mem "listLen" false) (mem "splitOnChar" false) (mem "startsWith" false) (mem "testFileSuffix" false))))
(DData Public "GateCost" () ((variant "GateCost" (ConNamed (field "name" (TyCon "String")) (field "medianMs" (TyCon "Int")) (field "samples" (TyCon "Int")) (field "ms" (TyApp (TyCon "List") (TyCon "Int"))) (field "sampleRuns" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DTypeSig true "baselineKey" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "baselineKey" ((PVar "run")) (EBlock (DoLet false false (PVar "noExt") (EApp (EVar "dropDotSh") (EApp (EVar "dropTestMdk") (EVar "run")))) (DoLet false false (PVar "flat") (EApp (EApp (EVar "joinWith") (ELit (LString "_"))) (EApp (EApp (EVar "splitOnChar") (ELit (LChar "/"))) (EVar "noExt")))) (DoExpr (EApp (EVar "dropTestPrefix") (EVar "flat")))))
(DTypeSig false "dropDotSh" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "dropDotSh" ((PVar "s")) (EIf (EBinOp "&&" (EBinOp ">" (EApp (EVar "stringLength") (EVar "s")) (ELit (LInt 3))) (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "-" (EApp (EVar "stringLength") (EVar "s")) (ELit (LInt 3)))) (EApp (EVar "stringLength") (EVar "s"))) (EVar "s")) (ELit (LString ".sh")))) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EBinOp "-" (EApp (EVar "stringLength") (EVar "s")) (ELit (LInt 3)))) (EVar "s")) (EIf (EVar "otherwise") (EVar "s") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "dropTestMdk" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "dropTestMdk" ((PVar "s")) (EBlock (DoLet false false (PVar "keep") (EBinOp "-" (EApp (EVar "stringLength") (EVar "s")) (EApp (EVar "stringLength") (EVar "testFileSuffix")))) (DoExpr (EIf (EBinOp "&&" (EBinOp ">" (EVar "keep") (ELit (LInt 0))) (EApp (EApp (EVar "endsWith") (EVar "testFileSuffix")) (EVar "s"))) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EVar "keep")) (EVar "s")) (EVar "s")))))
(DTypeSig false "dropTestPrefix" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "dropTestPrefix" ((PVar "s")) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "test_"))) (EVar "s")) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 5))) (EApp (EVar "stringLength") (EVar "s"))) (EVar "s")) (EIf (EVar "otherwise") (EVar "s") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "costSchema" (TyCon "String"))
(DFunDef false "costSchema" () (ELit (LString "gate-cost-baseline/1")))
(DTypeSig false "costEntry" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Json") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "GateCost"))))))
(DFunDef false "costEntry" ((PVar "sect") (PVar "i") (PVar "e")) (EMatch (EApp (EVar "asString") (EApp (EVar "orNull") (EApp (EApp (EVar "get") (ELit (LString "name"))) (EVar "e")))) (arm (PCon "None") () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "gate cost baseline: ")) (EApp (EVar "$core.display") (EVar "sect"))) (ELit (LString "["))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString "]: missing string field 'name'"))))) (arm (PCon "Some" (PVar "n")) () (EMatch (EApp (EVar "asInt") (EApp (EVar "orNull") (EApp (EApp (EVar "get") (ELit (LString "medianMs"))) (EVar "e")))) (arm (PCon "None") () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "gate cost baseline: ")) (EApp (EVar "$core.display") (EVar "sect"))) (ELit (LString "["))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString "] '"))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "': missing integer field 'medianMs'"))))) (arm (PCon "Some" (PVar "ms")) ((GBool (EBinOp "<" (EVar "ms") (ELit (LInt 0))))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "gate cost baseline: ")) (EApp (EVar "$core.display") (EVar "sect"))) (ELit (LString "["))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString "] '"))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "': negative medianMs "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "ms")))) (ELit (LString ""))))) (arm (PCon "Some" (PVar "ms")) () (EMatch (EApp (EVar "asInt") (EApp (EVar "orNull") (EApp (EApp (EVar "get") (ELit (LString "samples"))) (EVar "e")))) (arm (PCon "None") () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "gate cost baseline: ")) (EApp (EVar "$core.display") (EVar "sect"))) (ELit (LString "["))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString "] '"))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "': missing integer field 'samples'"))))) (arm (PCon "Some" (PVar "sc")) ((GBool (EBinOp "<" (EVar "sc") (ELit (LInt 1))))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "gate cost baseline: ")) (EApp (EVar "$core.display") (EVar "sect"))) (ELit (LString "["))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString "] '"))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "': samples must be >= 1, got "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "sc")))) (ELit (LString ""))))) (arm (PCon "Some" (PVar "sc")) () (EMatch (EApp (EApp (EApp (EApp (EVar "costSamples") (EVar "sect")) (EVar "i")) (EVar "n")) (EVar "e")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "Err") (EVar "m"))) (arm (PCon "Ok" (PVar "raw")) ((GBool (EBinOp "/=" (EApp (EVar "listLen") (EVar "raw")) (EVar "sc")))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "gate cost baseline: ")) (EApp (EVar "$core.display") (EVar "sect"))) (ELit (LString "["))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString "] '"))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "': samples is "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "sc")))) (ELit (LString " but 'ms' holds "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "listLen") (EVar "raw"))))) (ELit (LString " value(s)"))))) (arm (PCon "Ok" (PVar "raw")) () (EApp (EApp (EVar "map") (ELam ((PVar "rids")) (ERecordCreate "GateCost" ((fa "name" (EVar "n")) (fa "medianMs" (EVar "ms")) (fa "samples" (EVar "sc")) (fa "ms" (EVar "raw")) (fa "sampleRuns" (EVar "rids")))))) (EApp (EApp (EApp (EApp (EApp (EVar "costSampleRuns") (EVar "sect")) (EVar "i")) (EVar "n")) (EVar "e")) (EApp (EVar "listLen") (EVar "raw")))))))))))))
(DTypeSig false "costSamples" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Int"))))))))
(DFunDef false "costSamples" ((PVar "sect") (PVar "i") (PVar "n") (PVar "e")) (EMatch (EApp (EVar "asArray") (EApp (EVar "orNull") (EApp (EApp (EVar "get") (ELit (LString "ms"))) (EVar "e")))) (arm (PCon "None") () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "gate cost baseline: ")) (EApp (EVar "$core.display") (EVar "sect"))) (ELit (LString "["))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString "] '"))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "': missing array field 'ms'"))))) (arm (PCon "Some" (PVar "arr")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "costSampleInts") (EVar "sect")) (EVar "i")) (EVar "n")) (EVar "arr")) (ELit (LInt 0))) (EApp (EVar "arrayLength") (EVar "arr"))) (EListLit)))))
(DTypeSig false "costSampleInts" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Array") (TyCon "Json")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Int")))))))))))
(DFunDef false "costSampleInts" ((PVar "sect") (PVar "i") (PVar "n") (PVar "arr") (PVar "k0") (PVar "len") (PVar "acc0")) (ELetGroup ((lgb "go" (clause ((PVar "k") (PVar "acc")) (EIf (EBinOp ">=" (EVar "k") (EVar "len")) (EApp (EVar "Ok") (EApp (EApp (EVar "reverseInts") (EVar "acc")) (EListLit))) (EIf (EVar "otherwise") (EMatch (EApp (EVar "asInt") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "k")) (EVar "arr"))) (arm (PCon "None") () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "gate cost baseline: ")) (EApp (EVar "$core.display") (EVar "sect"))) (ELit (LString "["))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString "] '"))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "': ms["))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "k")))) (ELit (LString "] is not an integer"))))) (arm (PCon "Some" (PVar "v")) ((GBool (EBinOp "<" (EVar "v") (ELit (LInt 0))))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "gate cost baseline: ")) (EApp (EVar "$core.display") (EVar "sect"))) (ELit (LString "["))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString "] '"))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "': ms["))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "k")))) (ELit (LString "] is negative ("))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "v")))) (ELit (LString ")"))))) (arm (PCon "Some" (PVar "v")) () (EApp (EApp (EVar "go") (EBinOp "+" (EVar "k") (ELit (LInt 1)))) (EBinOp "::" (EVar "v") (EVar "acc"))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EApp (EVar "go") (EVar "k0")) (EVar "acc0"))))
(DTypeSig false "costSampleRuns" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))))
(DFunDef false "costSampleRuns" ((PVar "sect") (PVar "i") (PVar "n") (PVar "e") (PVar "want")) (EMatch (EApp (EApp (EVar "get") (ELit (LString "sampleRuns"))) (EVar "e")) (arm (PCon "None") () (EApp (EVar "Ok") (EApp (EVar "blankRuns") (EVar "want")))) (arm (PCon "Some" (PCon "JNull")) () (EApp (EVar "Ok") (EApp (EVar "blankRuns") (EVar "want")))) (arm (PCon "Some" (PVar "j")) () (EMatch (EApp (EVar "asArray") (EVar "j")) (arm (PCon "None") () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "gate cost baseline: ")) (EApp (EVar "$core.display") (EVar "sect"))) (ELit (LString "["))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString "] '"))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "': 'sampleRuns' is present but is not an array"))))) (arm (PCon "Some" (PVar "arr")) ((GBool (EBinOp "/=" (EApp (EVar "arrayLength") (EVar "arr")) (EVar "want")))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "gate cost baseline: ")) (EApp (EVar "$core.display") (EVar "sect"))) (ELit (LString "["))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString "] '"))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "': 'sampleRuns' holds "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "arrayLength") (EVar "arr"))))) (ELit (LString " entr(ies) but 'ms' holds "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "want")))) (ELit (LString ""))))) (arm (PCon "Some" (PVar "arr")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "costSampleRunStrs") (EVar "sect")) (EVar "i")) (EVar "n")) (EVar "arr")) (ELit (LInt 0))) (EVar "want")) (EListLit)))))))
(DTypeSig false "costSampleRunStrs" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Array") (TyCon "Json")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))))))
(DFunDef false "costSampleRunStrs" ((PVar "sect") (PVar "i") (PVar "n") (PVar "arr") (PVar "k0") (PVar "len") (PVar "acc0")) (ELetGroup ((lgb "go" (clause ((PVar "k") (PVar "acc")) (EIf (EBinOp ">=" (EVar "k") (EVar "len")) (EApp (EVar "Ok") (EApp (EApp (EVar "reverseStrs") (EVar "acc")) (EListLit))) (EIf (EVar "otherwise") (EMatch (EApp (EVar "asString") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "k")) (EVar "arr"))) (arm (PCon "None") () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "gate cost baseline: ")) (EApp (EVar "$core.display") (EVar "sect"))) (ELit (LString "["))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString "] '"))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "': sampleRuns["))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "k")))) (ELit (LString "] is not a string"))))) (arm (PCon "Some" (PVar "v")) () (EApp (EApp (EVar "go") (EBinOp "+" (EVar "k") (ELit (LInt 1)))) (EBinOp "::" (EVar "v") (EVar "acc"))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EApp (EVar "go") (EVar "k0")) (EVar "acc0"))))
(DTypeSig false "blankRuns" (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "blankRuns" ((PVar "n")) (EIf (EBinOp "<=" (EVar "n") (ELit (LInt 0))) (EListLit) (EIf (EVar "otherwise") (EBinOp "::" (ELit (LString "")) (EApp (EVar "blankRuns") (EBinOp "-" (EVar "n") (ELit (LInt 1))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "reverseStrs" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "reverseStrs" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "reverseStrs" ((PCons (PVar "x") (PVar "xs")) (PVar "acc")) (EApp (EApp (EVar "reverseStrs") (EVar "xs")) (EBinOp "::" (EVar "x") (EVar "acc"))))
(DTypeSig false "reverseInts" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "reverseInts" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "reverseInts" ((PCons (PVar "x") (PVar "xs")) (PVar "acc")) (EApp (EApp (EVar "reverseInts") (EVar "xs")) (EBinOp "::" (EVar "x") (EVar "acc"))))
(DTypeSig false "orNull" (TyFun (TyApp (TyCon "Option") (TyCon "Json")) (TyCon "Json")))
(DFunDef false "orNull" ((PCon "None")) (EVar "JNull"))
(DFunDef false "orNull" ((PCon "Some" (PVar "j"))) (EVar "j"))
(DTypeSig false "costEntries" (TyFun (TyApp (TyCon "Array") (TyCon "Json")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "GateCost")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "GateCost"))))))))
(DFunDef false "costEntries" ((PVar "arr") (PVar "i0") (PVar "n") (PVar "acc0")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "acc")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EApp (EVar "Ok") (EApp (EApp (EVar "reverseCosts") (EVar "acc")) (EListLit))) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EApp (EVar "costEntry") (ELit (LString "gates"))) (EVar "i")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr"))) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "Err") (EVar "m"))) (arm (PCon "Ok" (PVar "c")) () (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "::" (EVar "c") (EVar "acc"))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EApp (EVar "go") (EVar "i0")) (EVar "acc0"))))
(DTypeSig false "reverseCosts" (TyFun (TyApp (TyCon "List") (TyCon "GateCost")) (TyFun (TyApp (TyCon "List") (TyCon "GateCost")) (TyApp (TyCon "List") (TyCon "GateCost")))))
(DFunDef false "reverseCosts" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "reverseCosts" ((PCons (PVar "c") (PVar "cs")) (PVar "acc")) (EApp (EApp (EVar "reverseCosts") (EVar "cs")) (EBinOp "::" (EVar "c") (EVar "acc"))))
(DTypeSig true "parseCostBaseline" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "GateCost")))))
(DFunDef false "parseCostBaseline" ((PVar "src")) (EMatch (EApp (EVar "parse") (EVar "src")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "gate cost baseline: ")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "doc")) () (EMatch (EApp (EVar "asString") (EApp (EVar "orNull") (EApp (EApp (EVar "get") (ELit (LString "schema"))) (EVar "doc")))) (arm (PCon "None") () (EApp (EVar "Err") (ELit (LString "gate cost baseline: missing top-level string field 'schema'")))) (arm (PCon "Some" (PVar "sc")) ((GBool (EBinOp "/=" (EVar "sc") (EVar "costSchema")))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "gate cost baseline: unsupported schema '")) (EApp (EVar "$core.display") (EVar "sc"))) (ELit (LString "' (this reader understands '"))) (EApp (EVar "$core.display") (EVar "costSchema"))) (ELit (LString "')"))))) (arm (PCon "Some" PWild) () (EMatch (EApp (EVar "asArray") (EApp (EVar "orNull") (EApp (EApp (EVar "get") (ELit (LString "gates"))) (EVar "doc")))) (arm (PCon "None") () (EApp (EVar "Err") (ELit (LString "gate cost baseline: missing top-level array field 'gates'")))) (arm (PCon "Some" (PVar "arr")) ((GBool (EBinOp "==" (EApp (EVar "arrayLength") (EVar "arr")) (ELit (LInt 0))))) (EApp (EVar "Err") (ELit (LString "gate cost baseline: 'gates' is empty")))) (arm (PCon "Some" (PVar "arr")) () (EApp (EApp (EApp (EApp (EVar "costEntries") (EVar "arr")) (ELit (LInt 0))) (EApp (EVar "arrayLength") (EVar "arr"))) (EListLit)))))))))
(DData Public "OracleCost" () ((variant "OracleCost" (ConNamed (field "row" (TyCon "GateCost")) (field "jobs" (TyApp (TyCon "List") (TyCon "Int")))))) ())
(DTypeSig false "oracleEntry" (TyFun (TyCon "Int") (TyFun (TyCon "Json") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "OracleCost")))))
(DFunDef false "oracleEntry" ((PVar "i") (PVar "e")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "costEntry") (ELit (LString "oracles"))) (EVar "i")) (EVar "e"))) (ELam ((PVar "c")) (EMatch (EApp (EApp (EVar "get") (ELit (LString "jobs"))) (EVar "e")) (arm (PCon "None") () (EApp (EVar "Ok") (ERecordCreate "OracleCost" ((fa "row" (EVar "c")) (fa "jobs" (EListLit)))))) (arm (PCon "Some" (PCon "JNull")) () (EApp (EVar "Ok") (ERecordCreate "OracleCost" ((fa "row" (EVar "c")) (fa "jobs" (EListLit)))))) (arm (PCon "Some" (PVar "j")) () (EMatch (EApp (EVar "asArray") (EVar "j")) (arm (PCon "None") () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "gate cost baseline: oracles[")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString "] '"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "c") "name"))) (ELit (LString "': 'jobs' is present but is not an array"))))) (arm (PCon "Some" (PVar "arr")) ((GBool (EBinOp "/=" (EApp (EVar "arrayLength") (EVar "arr")) (EApp (EVar "listLen") (EFieldAccess (EVar "c") "ms"))))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "gate cost baseline: oracles[")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString "] '"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "c") "name"))) (ELit (LString "': 'jobs' holds "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "arrayLength") (EVar "arr"))))) (ELit (LString " entr(ies) but 'ms' holds "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "listLen") (EFieldAccess (EVar "c") "ms"))))) (ELit (LString ""))))) (arm (PCon "Some" (PVar "arr")) () (EApp (EApp (EVar "map") (ELam ((PVar "js")) (ERecordCreate "OracleCost" ((fa "row" (EVar "c")) (fa "jobs" (EVar "js")))))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "costSampleInts") (ELit (LString "oracles"))) (EVar "i")) (EFieldAccess (EVar "c") "name")) (EVar "arr")) (ELit (LInt 0))) (EApp (EVar "arrayLength") (EVar "arr"))) (EListLit))))))))))
(DTypeSig false "oracleEntries" (TyFun (TyApp (TyCon "Array") (TyCon "Json")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "OracleCost")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "OracleCost"))))))))
(DFunDef false "oracleEntries" ((PVar "arr") (PVar "i0") (PVar "n") (PVar "acc0")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "acc")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EApp (EVar "Ok") (EApp (EApp (EVar "reverseOracles") (EVar "acc")) (EListLit))) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "oracleEntry") (EVar "i")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr"))) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "Err") (EVar "m"))) (arm (PCon "Ok" (PVar "c")) () (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "::" (EVar "c") (EVar "acc"))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EApp (EVar "go") (EVar "i0")) (EVar "acc0"))))
(DTypeSig false "reverseOracles" (TyFun (TyApp (TyCon "List") (TyCon "OracleCost")) (TyFun (TyApp (TyCon "List") (TyCon "OracleCost")) (TyApp (TyCon "List") (TyCon "OracleCost")))))
(DFunDef false "reverseOracles" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "reverseOracles" ((PCons (PVar "c") (PVar "cs")) (PVar "acc")) (EApp (EApp (EVar "reverseOracles") (EVar "cs")) (EBinOp "::" (EVar "c") (EVar "acc"))))
(DTypeSig true "parseOracleCosts" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "OracleCost")))))
(DFunDef false "parseOracleCosts" ((PVar "src")) (EMatch (EApp (EVar "parse") (EVar "src")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "gate cost baseline: ")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "doc")) () (EMatch (EApp (EApp (EVar "get") (ELit (LString "oracles"))) (EVar "doc")) (arm (PCon "None") () (EApp (EVar "Ok") (EListLit))) (arm (PCon "Some" (PCon "JNull")) () (EApp (EVar "Ok") (EListLit))) (arm (PCon "Some" (PVar "j")) () (EMatch (EApp (EVar "asArray") (EVar "j")) (arm (PCon "None") () (EApp (EVar "Err") (ELit (LString "gate cost baseline: 'oracles' is present but is not an array")))) (arm (PCon "Some" (PVar "arr")) () (EApp (EApp (EApp (EApp (EVar "oracleEntries") (EVar "arr")) (ELit (LInt 0))) (EApp (EVar "arrayLength") (EVar "arr"))) (EListLit)))))))))
(DTypeSig true "packStat" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Int")))
(DFunDef false "packStat" ((PList)) (ELit (LInt 0)))
(DFunDef false "packStat" ((PVar "xs")) (EBlock (DoLet false false (PVar "s") (EApp (EVar "costSortInts") (EVar "xs"))) (DoExpr (EApp (EApp (EVar "costNth") (EBinOp "-" (EBinOp "/" (EBinOp "+" (EApp (EVar "listLen") (EVar "s")) (ELit (LInt 1))) (ELit (LInt 2))) (ELit (LInt 1)))) (EVar "s")))))
(DTypeSig false "costSortInts" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "costSortInts" ((PList)) (EListLit))
(DFunDef false "costSortInts" ((PCons (PVar "x") (PVar "xs"))) (EApp (EApp (EVar "costInsert") (EVar "x")) (EApp (EVar "costSortInts") (EVar "xs"))))
(DTypeSig false "costInsert" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "costInsert" ((PVar "x") (PList)) (EBinOp "::" (EVar "x") (EListLit)))
(DFunDef false "costInsert" ((PVar "x") (PCons (PVar "y") (PVar "ys"))) (EIf (EBinOp "<=" (EVar "x") (EVar "y")) (EBinOp "::" (EVar "x") (EBinOp "::" (EVar "y") (EVar "ys"))) (EIf (EVar "otherwise") (EBinOp "::" (EVar "y") (EApp (EApp (EVar "costInsert") (EVar "x")) (EVar "ys"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "costNth" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Int"))))
(DFunDef false "costNth" (PWild (PList)) (ELit (LInt 0)))
(DFunDef false "costNth" ((PVar "i") (PCons (PVar "x") (PVar "xs"))) (EIf (EBinOp "<=" (EVar "i") (ELit (LInt 0))) (EVar "x") (EIf (EVar "otherwise") (EApp (EApp (EVar "costNth") (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EVar "xs")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "gateSetDigest" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Int")))
(DFunDef false "gateSetDigest" ((PVar "ns")) (EApp (EApp (EVar "gateSetDigestGo") (EVar "ns")) (ELit (LInt 0))))
(DTypeSig false "gateSetDigestGo" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "gateSetDigestGo" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "gateSetDigestGo" ((PCons (PVar "n") (PVar "ns")) (PVar "acc")) (EApp (EApp (EVar "gateSetDigestGo") (EVar "ns")) (EBinOp "%" (EBinOp "+" (EVar "acc") (EApp (EVar "gateNameHash") (EVar "n"))) (EVar "costHashMod"))))
(DTypeSig true "gateNameHash" (TyFun (TyCon "String") (TyCon "Int")))
(DFunDef false "gateNameHash" ((PVar "s")) (EBlock (DoLet false false (PVar "a") (EApp (EVar "stringToChars") (EVar "s"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "gateNameHashGo") (EVar "a")) (ELit (LInt 0))) (EApp (EVar "arrayLength") (EVar "a"))) (ELit (LInt 7))))))
(DTypeSig false "gateNameHashGo" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "gateNameHashGo" ((PVar "a") (PVar "i0") (PVar "n") (PVar "hash0")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "h")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EVar "h") (EIf (EVar "otherwise") (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "%" (EBinOp "+" (EBinOp "*" (EVar "h") (ELit (LInt 131))) (EApp (EVar "charCode") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "a")))) (EVar "costHashMod"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EApp (EVar "go") (EVar "i0")) (EVar "hash0"))))
(DTypeSig false "costHashMod" (TyCon "Int"))
(DFunDef false "costHashMod" () (ELit (LInt 2147483647)))
(DData Public "RunRecord" () ((variant "RunRecord" (ConNamed (field "key" (TyCon "String")) (field "runId" (TyCon "String")) (field "shard" (TyCon "String")) (field "jobs" (TyApp (TyCon "Option") (TyCon "Int"))) (field "parallel" (TyApp (TyCon "Option") (TyCon "Bool"))) (field "rowElapsedMs" (TyApp (TyCon "Option") (TyCon "Int"))) (field "jobWallMs" (TyApp (TyCon "Option") (TyCon "Int"))) (field "gates" (TyApp (TyCon "Option") (TyCon "Int"))) (field "gatesDigest" (TyApp (TyCon "Option") (TyCon "Int")))))) ())
(DTypeSig false "runEntry" (TyFun (TyCon "Int") (TyFun (TyCon "Json") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "RunRecord")))))
(DFunDef false "runEntry" ((PVar "i") (PVar "e")) (EMatch (EApp (EVar "asString") (EApp (EVar "orNull") (EApp (EApp (EVar "get") (ELit (LString "key"))) (EVar "e")))) (arm (PCon "None") () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "gate cost baseline: runs[")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString "]: missing string field 'key'"))))) (arm (PCon "Some" (PVar "k")) () (EMatch (EApp (EVar "asString") (EApp (EVar "orNull") (EApp (EApp (EVar "get") (ELit (LString "runId"))) (EVar "e")))) (arm (PCon "None") () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "gate cost baseline: runs[")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString "] '"))) (EApp (EVar "$core.display") (EVar "k"))) (ELit (LString "': missing string field 'runId'"))))) (arm (PCon "Some" (PVar "rid")) () (EMatch (EApp (EVar "asString") (EApp (EVar "orNull") (EApp (EApp (EVar "get") (ELit (LString "shard"))) (EVar "e")))) (arm (PCon "None") () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "gate cost baseline: runs[")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString "] '"))) (EApp (EVar "$core.display") (EVar "k"))) (ELit (LString "': missing string field 'shard'"))))) (arm (PCon "Some" (PVar "sh")) () (EApp (EVar "Ok") (ERecordCreate "RunRecord" ((fa "key" (EVar "k")) (fa "runId" (EVar "rid")) (fa "shard" (EVar "sh")) (fa "jobs" (EApp (EVar "asInt") (EApp (EVar "orNull") (EApp (EApp (EVar "get") (ELit (LString "jobs"))) (EVar "e"))))) (fa "parallel" (EApp (EVar "asBool") (EApp (EVar "orNull") (EApp (EApp (EVar "get") (ELit (LString "parallel"))) (EVar "e"))))) (fa "rowElapsedMs" (EApp (EVar "asInt") (EApp (EVar "orNull") (EApp (EApp (EVar "get") (ELit (LString "rowElapsedMs"))) (EVar "e"))))) (fa "jobWallMs" (EApp (EVar "asInt") (EApp (EVar "orNull") (EApp (EApp (EVar "get") (ELit (LString "jobWallMs"))) (EVar "e"))))) (fa "gates" (EApp (EVar "asInt") (EApp (EVar "orNull") (EApp (EApp (EVar "get") (ELit (LString "gates"))) (EVar "e"))))) (fa "gatesDigest" (EApp (EVar "asInt") (EApp (EVar "orNull") (EApp (EApp (EVar "get") (ELit (LString "gatesDigest"))) (EVar "e")))))))))))))))
(DTypeSig false "runEntries" (TyFun (TyApp (TyCon "Array") (TyCon "Json")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "RunRecord")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "RunRecord"))))))))
(DFunDef false "runEntries" ((PVar "arr") (PVar "i0") (PVar "n") (PVar "acc0")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "acc")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EApp (EVar "Ok") (EApp (EApp (EVar "reverseRuns") (EVar "acc")) (EListLit))) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "runEntry") (EVar "i")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr"))) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "Err") (EVar "m"))) (arm (PCon "Ok" (PVar "r")) () (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "::" (EVar "r") (EVar "acc"))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EApp (EVar "go") (EVar "i0")) (EVar "acc0"))))
(DTypeSig false "reverseRuns" (TyFun (TyApp (TyCon "List") (TyCon "RunRecord")) (TyFun (TyApp (TyCon "List") (TyCon "RunRecord")) (TyApp (TyCon "List") (TyCon "RunRecord")))))
(DFunDef false "reverseRuns" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "reverseRuns" ((PCons (PVar "r") (PVar "rs")) (PVar "acc")) (EApp (EApp (EVar "reverseRuns") (EVar "rs")) (EBinOp "::" (EVar "r") (EVar "acc"))))
(DTypeSig true "parseCostRuns" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "RunRecord")))))
(DFunDef false "parseCostRuns" ((PVar "src")) (EMatch (EApp (EVar "parse") (EVar "src")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "gate cost baseline: ")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "doc")) () (EMatch (EApp (EVar "asArray") (EApp (EVar "orNull") (EApp (EApp (EVar "get") (ELit (LString "runs"))) (EVar "doc")))) (arm (PCon "None") () (EApp (EVar "Err") (ELit (LString "gate cost baseline: missing top-level array field 'runs'")))) (arm (PCon "Some" (PVar "arr")) () (EApp (EApp (EApp (EApp (EVar "runEntries") (EVar "arr")) (ELit (LInt 0))) (EApp (EVar "arrayLength") (EVar "arr"))) (EListLit)))))))
(DTypeSig true "latestRunForShard" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "RunRecord")) (TyApp (TyCon "Option") (TyCon "RunRecord")))))
(DFunDef false "latestRunForShard" ((PVar "sh") (PVar "rs")) (EApp (EApp (EApp (EVar "latestRunGo") (EVar "sh")) (EVar "rs")) (EVar "None")))
(DTypeSig false "latestRunGo" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "RunRecord")) (TyFun (TyApp (TyCon "Option") (TyCon "RunRecord")) (TyApp (TyCon "Option") (TyCon "RunRecord"))))))
(DFunDef false "latestRunGo" (PWild (PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "latestRunGo" ((PVar "sh") (PCons (PVar "r") (PVar "rs")) (PVar "acc")) (EIf (EBinOp "==" (EFieldAccess (EVar "r") "shard") (EVar "sh")) (EApp (EApp (EApp (EVar "latestRunGo") (EVar "sh")) (EVar "rs")) (EApp (EVar "Some") (EVar "r"))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "latestRunGo") (EVar "sh")) (EVar "rs")) (EVar "acc")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "costOf" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "GateCost")) (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "costOf" ((PVar "run") (PVar "cs")) (EApp (EApp (EVar "costOfKey") (EApp (EVar "baselineKey") (EVar "run"))) (EVar "cs")))
(DTypeSig false "costOfKey" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "GateCost")) (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "costOfKey" (PWild (PList)) (EVar "None"))
(DFunDef false "costOfKey" ((PVar "k") (PCons (PVar "c") (PVar "cs"))) (EIf (EBinOp "==" (EFieldAccess (EVar "c") "name") (EVar "k")) (EApp (EVar "Some") (EFieldAccess (EVar "c") "medianMs")) (EIf (EVar "otherwise") (EApp (EApp (EVar "costOfKey") (EVar "k")) (EVar "cs")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "costRowOf" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "GateCost")) (TyApp (TyCon "Option") (TyCon "GateCost")))))
(DFunDef false "costRowOf" ((PVar "run") (PVar "cs")) (EApp (EApp (EVar "costRowOfKey") (EApp (EVar "baselineKey") (EVar "run"))) (EVar "cs")))
(DTypeSig false "costRowOfKey" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "GateCost")) (TyApp (TyCon "Option") (TyCon "GateCost")))))
(DFunDef false "costRowOfKey" (PWild (PList)) (EVar "None"))
(DFunDef false "costRowOfKey" ((PVar "k") (PCons (PVar "c") (PVar "cs"))) (EIf (EBinOp "==" (EFieldAccess (EVar "c") "name") (EVar "k")) (EApp (EVar "Some") (EVar "c")) (EIf (EVar "otherwise") (EApp (EApp (EVar "costRowOfKey") (EVar "k")) (EVar "cs")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "orphanBaselineNames" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "GateCost")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "orphanBaselineNames" (PWild (PList)) (EListLit))
(DFunDef false "orphanBaselineNames" ((PVar "liveKeys") (PCons (PVar "c") (PVar "cs"))) (EIf (EApp (EApp (EVar "contains") (EFieldAccess (EVar "c") "name")) (EVar "liveKeys")) (EApp (EApp (EVar "orphanBaselineNames") (EVar "liveKeys")) (EVar "cs")) (EIf (EVar "otherwise") (EBinOp "::" (EFieldAccess (EVar "c") "name") (EApp (EApp (EVar "orphanBaselineNames") (EVar "liveKeys")) (EVar "cs"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DProp false "baselineKey leaves a test/ gate's stem alone" ((pp "n" (TyCon "Int"))) (EBinOp "==" (EApp (EVar "baselineKey") (EBinOp "++" (EBinOp "++" (ELit (LString "test/g")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString ".sh")))) (EBinOp "++" (EBinOp "++" (ELit (LString "g")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString "")))))
(DProp false "baselineKey flattens every separator" ((pp "n" (TyCon "Int"))) (EBinOp "==" (EApp (EVar "baselineKey") (EBinOp "++" (EBinOp "++" (ELit (LString "a/b/c")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString ".sh")))) (EBinOp "++" (EBinOp "++" (ELit (LString "a_b_c")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString "")))))
(DProp false "baselineKey is idempotent on an already-flat key" ((pp "n" (TyCon "Int"))) (EBinOp "==" (EApp (EVar "baselineKey") (EApp (EVar "baselineKey") (EBinOp "++" (EBinOp "++" (ELit (LString "test/g")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString ".sh"))))) (EApp (EVar "baselineKey") (EBinOp "++" (EBinOp "++" (ELit (LString "test/g")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString ".sh"))))))
(DProp false "baselineKey agrees across a native migration" ((pp "n" (TyCon "Int"))) (EBinOp "==" (EApp (EVar "baselineKey") (EBinOp "++" (EBinOp "++" (ELit (LString "test/g")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString "_test.mdk")))) (EApp (EVar "baselineKey") (EBinOp "++" (EBinOp "++" (ELit (LString "test/g")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString ".sh"))))))
(DProp false "packStat of one sample is that sample" ((pp "n" (TyCon "Int"))) (EBinOp "==" (EApp (EVar "packStat") (EBinOp "::" (EVar "n") (EListLit))) (EVar "n")))
(DProp false "one wild sample among three does not move packStat" ((pp "n" (TyCon "Int"))) (EBinOp "&&" (EBinOp "==" (EApp (EVar "packStat") (EBinOp "::" (EVar "n") (EBinOp "::" (EBinOp "+" (EVar "n") (ELit (LInt 1))) (EBinOp "::" (EBinOp "+" (EVar "n") (ELit (LInt 1000000))) (EListLit))))) (EBinOp "+" (EVar "n") (ELit (LInt 1)))) (EBinOp "==" (EApp (EVar "packStat") (EBinOp "::" (EBinOp "+" (EVar "n") (ELit (LInt 1000000))) (EBinOp "::" (EVar "n") (EBinOp "::" (EBinOp "+" (EVar "n") (ELit (LInt 1))) (EListLit))))) (EBinOp "+" (EVar "n") (ELit (LInt 1))))))
(DProp false "gateSetDigest ignores order" ((pp "n" (TyCon "Int"))) (EBinOp "==" (EApp (EVar "gateSetDigest") (EBinOp "::" (EBinOp "++" (EBinOp "++" (ELit (LString "a")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString ""))) (EBinOp "::" (EBinOp "++" (EBinOp "++" (ELit (LString "b")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString ""))) (EListLit)))) (EApp (EVar "gateSetDigest") (EBinOp "::" (EBinOp "++" (EBinOp "++" (ELit (LString "b")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString ""))) (EBinOp "::" (EBinOp "++" (EBinOp "++" (ELit (LString "a")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString ""))) (EListLit))))))
(DProp false "gateSetDigest separates a same-size swap" ((pp "n" (TyCon "Int"))) (EBinOp "/=" (EApp (EVar "gateSetDigest") (EBinOp "::" (EBinOp "++" (EBinOp "++" (ELit (LString "a")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString ""))) (EBinOp "::" (EBinOp "++" (EBinOp "++" (ELit (LString "b")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString ""))) (EListLit)))) (EApp (EVar "gateSetDigest") (EBinOp "::" (EBinOp "++" (EBinOp "++" (ELit (LString "a")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString ""))) (EBinOp "::" (EBinOp "++" (EBinOp "++" (ELit (LString "c")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString ""))) (EListLit))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "asArray" false) (mem "asBool" false) (mem "asInt" false) (mem "asString" false) (mem "get" false) (mem "parse" false))))
(DUse false (UseGroup ("support" "util") ((mem "contains" false) (mem "endsWith" false) (mem "joinWith" false) (mem "listLen" false) (mem "splitOnChar" false) (mem "startsWith" false) (mem "testFileSuffix" false))))
(DData Public "GateCost" () ((variant "GateCost" (ConNamed (field "name" (TyCon "String")) (field "medianMs" (TyCon "Int")) (field "samples" (TyCon "Int")) (field "ms" (TyApp (TyCon "List") (TyCon "Int"))) (field "sampleRuns" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DTypeSig true "baselineKey" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "baselineKey" ((PVar "run")) (EBlock (DoLet false false (PVar "noExt") (EApp (EVar "dropDotSh") (EApp (EVar "dropTestMdk") (EVar "run")))) (DoLet false false (PVar "flat") (EApp (EApp (EVar "joinWith") (ELit (LString "_"))) (EApp (EApp (EVar "splitOnChar") (ELit (LChar "/"))) (EVar "noExt")))) (DoExpr (EApp (EVar "dropTestPrefix") (EDictApp "flat")))))
(DTypeSig false "dropDotSh" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "dropDotSh" ((PVar "s")) (EIf (EBinOp "&&" (EBinOp ">" (EApp (EVar "stringLength") (EVar "s")) (ELit (LInt 3))) (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "-" (EApp (EVar "stringLength") (EVar "s")) (ELit (LInt 3)))) (EApp (EVar "stringLength") (EVar "s"))) (EVar "s")) (ELit (LString ".sh")))) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EBinOp "-" (EApp (EVar "stringLength") (EVar "s")) (ELit (LInt 3)))) (EVar "s")) (EIf (EVar "otherwise") (EVar "s") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "dropTestMdk" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "dropTestMdk" ((PVar "s")) (EBlock (DoLet false false (PVar "keep") (EBinOp "-" (EApp (EVar "stringLength") (EVar "s")) (EApp (EVar "stringLength") (EVar "testFileSuffix")))) (DoExpr (EIf (EBinOp "&&" (EBinOp ">" (EVar "keep") (ELit (LInt 0))) (EApp (EApp (EVar "endsWith") (EVar "testFileSuffix")) (EVar "s"))) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EVar "keep")) (EVar "s")) (EVar "s")))))
(DTypeSig false "dropTestPrefix" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "dropTestPrefix" ((PVar "s")) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "test_"))) (EVar "s")) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 5))) (EApp (EVar "stringLength") (EVar "s"))) (EVar "s")) (EIf (EVar "otherwise") (EVar "s") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "costSchema" (TyCon "String"))
(DFunDef false "costSchema" () (ELit (LString "gate-cost-baseline/1")))
(DTypeSig false "costEntry" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Json") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "GateCost"))))))
(DFunDef false "costEntry" ((PVar "sect") (PVar "i") (PVar "e")) (EMatch (EApp (EVar "asString") (EApp (EVar "orNull") (EApp (EApp (EVar "get") (ELit (LString "name"))) (EVar "e")))) (arm (PCon "None") () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "gate cost baseline: ")) (EApp (EVar "$core.display") (EVar "sect"))) (ELit (LString "["))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString "]: missing string field 'name'"))))) (arm (PCon "Some" (PVar "n")) () (EMatch (EApp (EVar "asInt") (EApp (EVar "orNull") (EApp (EApp (EVar "get") (ELit (LString "medianMs"))) (EVar "e")))) (arm (PCon "None") () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "gate cost baseline: ")) (EApp (EVar "$core.display") (EVar "sect"))) (ELit (LString "["))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString "] '"))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "': missing integer field 'medianMs'"))))) (arm (PCon "Some" (PVar "ms")) ((GBool (EBinOp "<" (EVar "ms") (ELit (LInt 0))))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "gate cost baseline: ")) (EApp (EVar "$core.display") (EVar "sect"))) (ELit (LString "["))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString "] '"))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "': negative medianMs "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "ms")))) (ELit (LString ""))))) (arm (PCon "Some" (PVar "ms")) () (EMatch (EApp (EVar "asInt") (EApp (EVar "orNull") (EApp (EApp (EVar "get") (ELit (LString "samples"))) (EVar "e")))) (arm (PCon "None") () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "gate cost baseline: ")) (EApp (EVar "$core.display") (EVar "sect"))) (ELit (LString "["))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString "] '"))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "': missing integer field 'samples'"))))) (arm (PCon "Some" (PVar "sc")) ((GBool (EBinOp "<" (EVar "sc") (ELit (LInt 1))))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "gate cost baseline: ")) (EApp (EVar "$core.display") (EVar "sect"))) (ELit (LString "["))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString "] '"))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "': samples must be >= 1, got "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "sc")))) (ELit (LString ""))))) (arm (PCon "Some" (PVar "sc")) () (EMatch (EApp (EApp (EApp (EApp (EVar "costSamples") (EVar "sect")) (EVar "i")) (EVar "n")) (EVar "e")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "Err") (EVar "m"))) (arm (PCon "Ok" (PVar "raw")) ((GBool (EBinOp "/=" (EApp (EVar "listLen") (EVar "raw")) (EVar "sc")))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "gate cost baseline: ")) (EApp (EVar "$core.display") (EVar "sect"))) (ELit (LString "["))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString "] '"))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "': samples is "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "sc")))) (ELit (LString " but 'ms' holds "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "listLen") (EVar "raw"))))) (ELit (LString " value(s)"))))) (arm (PCon "Ok" (PVar "raw")) () (EApp (EApp (EMethodRef "map") (ELam ((PVar "rids")) (ERecordCreate "GateCost" ((fa "name" (EVar "n")) (fa "medianMs" (EVar "ms")) (fa "samples" (EVar "sc")) (fa "ms" (EVar "raw")) (fa "sampleRuns" (EVar "rids")))))) (EApp (EApp (EApp (EApp (EApp (EVar "costSampleRuns") (EVar "sect")) (EVar "i")) (EVar "n")) (EVar "e")) (EApp (EVar "listLen") (EVar "raw")))))))))))))
(DTypeSig false "costSamples" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Int"))))))))
(DFunDef false "costSamples" ((PVar "sect") (PVar "i") (PVar "n") (PVar "e")) (EMatch (EApp (EVar "asArray") (EApp (EVar "orNull") (EApp (EApp (EVar "get") (ELit (LString "ms"))) (EVar "e")))) (arm (PCon "None") () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "gate cost baseline: ")) (EApp (EVar "$core.display") (EVar "sect"))) (ELit (LString "["))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString "] '"))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "': missing array field 'ms'"))))) (arm (PCon "Some" (PVar "arr")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "costSampleInts") (EVar "sect")) (EVar "i")) (EVar "n")) (EVar "arr")) (ELit (LInt 0))) (EApp (EVar "arrayLength") (EVar "arr"))) (EListLit)))))
(DTypeSig false "costSampleInts" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Array") (TyCon "Json")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Int")))))))))))
(DFunDef false "costSampleInts" ((PVar "sect") (PVar "i") (PVar "n") (PVar "arr") (PVar "k0") (PVar "len") (PVar "acc0")) (ELetGroup ((lgb "go" (clause ((PVar "k") (PVar "acc")) (EIf (EBinOp ">=" (EVar "k") (EVar "len")) (EApp (EVar "Ok") (EApp (EApp (EVar "reverseInts") (EVar "acc")) (EListLit))) (EIf (EVar "otherwise") (EMatch (EApp (EVar "asInt") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "k")) (EVar "arr"))) (arm (PCon "None") () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "gate cost baseline: ")) (EApp (EVar "$core.display") (EVar "sect"))) (ELit (LString "["))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString "] '"))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "': ms["))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "k")))) (ELit (LString "] is not an integer"))))) (arm (PCon "Some" (PVar "v")) ((GBool (EBinOp "<" (EVar "v") (ELit (LInt 0))))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "gate cost baseline: ")) (EApp (EVar "$core.display") (EVar "sect"))) (ELit (LString "["))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString "] '"))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "': ms["))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "k")))) (ELit (LString "] is negative ("))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "v")))) (ELit (LString ")"))))) (arm (PCon "Some" (PVar "v")) () (EApp (EApp (EVar "go") (EBinOp "+" (EVar "k") (ELit (LInt 1)))) (EBinOp "::" (EVar "v") (EVar "acc"))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EApp (EVar "go") (EVar "k0")) (EVar "acc0"))))
(DTypeSig false "costSampleRuns" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))))
(DFunDef false "costSampleRuns" ((PVar "sect") (PVar "i") (PVar "n") (PVar "e") (PVar "want")) (EMatch (EApp (EApp (EVar "get") (ELit (LString "sampleRuns"))) (EVar "e")) (arm (PCon "None") () (EApp (EVar "Ok") (EApp (EVar "blankRuns") (EVar "want")))) (arm (PCon "Some" (PCon "JNull")) () (EApp (EVar "Ok") (EApp (EVar "blankRuns") (EVar "want")))) (arm (PCon "Some" (PVar "j")) () (EMatch (EApp (EVar "asArray") (EVar "j")) (arm (PCon "None") () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "gate cost baseline: ")) (EApp (EVar "$core.display") (EVar "sect"))) (ELit (LString "["))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString "] '"))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "': 'sampleRuns' is present but is not an array"))))) (arm (PCon "Some" (PVar "arr")) ((GBool (EBinOp "/=" (EApp (EVar "arrayLength") (EVar "arr")) (EVar "want")))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "gate cost baseline: ")) (EApp (EVar "$core.display") (EVar "sect"))) (ELit (LString "["))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString "] '"))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "': 'sampleRuns' holds "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "arrayLength") (EVar "arr"))))) (ELit (LString " entr(ies) but 'ms' holds "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "want")))) (ELit (LString ""))))) (arm (PCon "Some" (PVar "arr")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "costSampleRunStrs") (EVar "sect")) (EVar "i")) (EVar "n")) (EVar "arr")) (ELit (LInt 0))) (EVar "want")) (EListLit)))))))
(DTypeSig false "costSampleRunStrs" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Array") (TyCon "Json")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))))))
(DFunDef false "costSampleRunStrs" ((PVar "sect") (PVar "i") (PVar "n") (PVar "arr") (PVar "k0") (PVar "len") (PVar "acc0")) (ELetGroup ((lgb "go" (clause ((PVar "k") (PVar "acc")) (EIf (EBinOp ">=" (EVar "k") (EVar "len")) (EApp (EVar "Ok") (EApp (EApp (EVar "reverseStrs") (EVar "acc")) (EListLit))) (EIf (EVar "otherwise") (EMatch (EApp (EVar "asString") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "k")) (EVar "arr"))) (arm (PCon "None") () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "gate cost baseline: ")) (EApp (EVar "$core.display") (EVar "sect"))) (ELit (LString "["))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString "] '"))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "': sampleRuns["))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "k")))) (ELit (LString "] is not a string"))))) (arm (PCon "Some" (PVar "v")) () (EApp (EApp (EVar "go") (EBinOp "+" (EVar "k") (ELit (LInt 1)))) (EBinOp "::" (EVar "v") (EVar "acc"))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EApp (EVar "go") (EVar "k0")) (EVar "acc0"))))
(DTypeSig false "blankRuns" (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "blankRuns" ((PVar "n")) (EIf (EBinOp "<=" (EVar "n") (ELit (LInt 0))) (EListLit) (EIf (EVar "otherwise") (EBinOp "::" (ELit (LString "")) (EApp (EVar "blankRuns") (EBinOp "-" (EVar "n") (ELit (LInt 1))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "reverseStrs" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "reverseStrs" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "reverseStrs" ((PCons (PVar "x") (PVar "xs")) (PVar "acc")) (EApp (EApp (EVar "reverseStrs") (EVar "xs")) (EBinOp "::" (EVar "x") (EVar "acc"))))
(DTypeSig false "reverseInts" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "reverseInts" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "reverseInts" ((PCons (PVar "x") (PVar "xs")) (PVar "acc")) (EApp (EApp (EVar "reverseInts") (EVar "xs")) (EBinOp "::" (EVar "x") (EVar "acc"))))
(DTypeSig false "orNull" (TyFun (TyApp (TyCon "Option") (TyCon "Json")) (TyCon "Json")))
(DFunDef false "orNull" ((PCon "None")) (EVar "JNull"))
(DFunDef false "orNull" ((PCon "Some" (PVar "j"))) (EVar "j"))
(DTypeSig false "costEntries" (TyFun (TyApp (TyCon "Array") (TyCon "Json")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "GateCost")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "GateCost"))))))))
(DFunDef false "costEntries" ((PVar "arr") (PVar "i0") (PVar "n") (PVar "acc0")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "acc")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EApp (EVar "Ok") (EApp (EApp (EVar "reverseCosts") (EVar "acc")) (EListLit))) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EApp (EVar "costEntry") (ELit (LString "gates"))) (EVar "i")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr"))) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "Err") (EVar "m"))) (arm (PCon "Ok" (PVar "c")) () (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "::" (EVar "c") (EVar "acc"))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EApp (EVar "go") (EVar "i0")) (EVar "acc0"))))
(DTypeSig false "reverseCosts" (TyFun (TyApp (TyCon "List") (TyCon "GateCost")) (TyFun (TyApp (TyCon "List") (TyCon "GateCost")) (TyApp (TyCon "List") (TyCon "GateCost")))))
(DFunDef false "reverseCosts" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "reverseCosts" ((PCons (PVar "c") (PVar "cs")) (PVar "acc")) (EApp (EApp (EVar "reverseCosts") (EVar "cs")) (EBinOp "::" (EVar "c") (EVar "acc"))))
(DTypeSig true "parseCostBaseline" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "GateCost")))))
(DFunDef false "parseCostBaseline" ((PVar "src")) (EMatch (EApp (EVar "parse") (EVar "src")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "gate cost baseline: ")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "doc")) () (EMatch (EApp (EVar "asString") (EApp (EVar "orNull") (EApp (EApp (EVar "get") (ELit (LString "schema"))) (EVar "doc")))) (arm (PCon "None") () (EApp (EVar "Err") (ELit (LString "gate cost baseline: missing top-level string field 'schema'")))) (arm (PCon "Some" (PVar "sc")) ((GBool (EBinOp "/=" (EVar "sc") (EVar "costSchema")))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "gate cost baseline: unsupported schema '")) (EApp (EVar "$core.display") (EVar "sc"))) (ELit (LString "' (this reader understands '"))) (EApp (EVar "$core.display") (EVar "costSchema"))) (ELit (LString "')"))))) (arm (PCon "Some" PWild) () (EMatch (EApp (EVar "asArray") (EApp (EVar "orNull") (EApp (EApp (EVar "get") (ELit (LString "gates"))) (EVar "doc")))) (arm (PCon "None") () (EApp (EVar "Err") (ELit (LString "gate cost baseline: missing top-level array field 'gates'")))) (arm (PCon "Some" (PVar "arr")) ((GBool (EBinOp "==" (EApp (EVar "arrayLength") (EVar "arr")) (ELit (LInt 0))))) (EApp (EVar "Err") (ELit (LString "gate cost baseline: 'gates' is empty")))) (arm (PCon "Some" (PVar "arr")) () (EApp (EApp (EApp (EApp (EVar "costEntries") (EVar "arr")) (ELit (LInt 0))) (EApp (EVar "arrayLength") (EVar "arr"))) (EListLit)))))))))
(DData Public "OracleCost" () ((variant "OracleCost" (ConNamed (field "row" (TyCon "GateCost")) (field "jobs" (TyApp (TyCon "List") (TyCon "Int")))))) ())
(DTypeSig false "oracleEntry" (TyFun (TyCon "Int") (TyFun (TyCon "Json") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "OracleCost")))))
(DFunDef false "oracleEntry" ((PVar "i") (PVar "e")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "costEntry") (ELit (LString "oracles"))) (EVar "i")) (EVar "e"))) (ELam ((PVar "c")) (EMatch (EApp (EApp (EVar "get") (ELit (LString "jobs"))) (EVar "e")) (arm (PCon "None") () (EApp (EVar "Ok") (ERecordCreate "OracleCost" ((fa "row" (EVar "c")) (fa "jobs" (EListLit)))))) (arm (PCon "Some" (PCon "JNull")) () (EApp (EVar "Ok") (ERecordCreate "OracleCost" ((fa "row" (EVar "c")) (fa "jobs" (EListLit)))))) (arm (PCon "Some" (PVar "j")) () (EMatch (EApp (EVar "asArray") (EVar "j")) (arm (PCon "None") () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "gate cost baseline: oracles[")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString "] '"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "c") "name"))) (ELit (LString "': 'jobs' is present but is not an array"))))) (arm (PCon "Some" (PVar "arr")) ((GBool (EBinOp "/=" (EApp (EVar "arrayLength") (EVar "arr")) (EApp (EVar "listLen") (EFieldAccess (EVar "c") "ms"))))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "gate cost baseline: oracles[")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString "] '"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "c") "name"))) (ELit (LString "': 'jobs' holds "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "arrayLength") (EVar "arr"))))) (ELit (LString " entr(ies) but 'ms' holds "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "listLen") (EFieldAccess (EVar "c") "ms"))))) (ELit (LString ""))))) (arm (PCon "Some" (PVar "arr")) () (EApp (EApp (EMethodRef "map") (ELam ((PVar "js")) (ERecordCreate "OracleCost" ((fa "row" (EVar "c")) (fa "jobs" (EVar "js")))))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "costSampleInts") (ELit (LString "oracles"))) (EVar "i")) (EFieldAccess (EVar "c") "name")) (EVar "arr")) (ELit (LInt 0))) (EApp (EVar "arrayLength") (EVar "arr"))) (EListLit))))))))))
(DTypeSig false "oracleEntries" (TyFun (TyApp (TyCon "Array") (TyCon "Json")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "OracleCost")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "OracleCost"))))))))
(DFunDef false "oracleEntries" ((PVar "arr") (PVar "i0") (PVar "n") (PVar "acc0")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "acc")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EApp (EVar "Ok") (EApp (EApp (EVar "reverseOracles") (EVar "acc")) (EListLit))) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "oracleEntry") (EVar "i")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr"))) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "Err") (EVar "m"))) (arm (PCon "Ok" (PVar "c")) () (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "::" (EVar "c") (EVar "acc"))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EApp (EVar "go") (EVar "i0")) (EVar "acc0"))))
(DTypeSig false "reverseOracles" (TyFun (TyApp (TyCon "List") (TyCon "OracleCost")) (TyFun (TyApp (TyCon "List") (TyCon "OracleCost")) (TyApp (TyCon "List") (TyCon "OracleCost")))))
(DFunDef false "reverseOracles" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "reverseOracles" ((PCons (PVar "c") (PVar "cs")) (PVar "acc")) (EApp (EApp (EVar "reverseOracles") (EVar "cs")) (EBinOp "::" (EVar "c") (EVar "acc"))))
(DTypeSig true "parseOracleCosts" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "OracleCost")))))
(DFunDef false "parseOracleCosts" ((PVar "src")) (EMatch (EApp (EVar "parse") (EVar "src")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "gate cost baseline: ")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "doc")) () (EMatch (EApp (EApp (EVar "get") (ELit (LString "oracles"))) (EVar "doc")) (arm (PCon "None") () (EApp (EVar "Ok") (EListLit))) (arm (PCon "Some" (PCon "JNull")) () (EApp (EVar "Ok") (EListLit))) (arm (PCon "Some" (PVar "j")) () (EMatch (EApp (EVar "asArray") (EVar "j")) (arm (PCon "None") () (EApp (EVar "Err") (ELit (LString "gate cost baseline: 'oracles' is present but is not an array")))) (arm (PCon "Some" (PVar "arr")) () (EApp (EApp (EApp (EApp (EVar "oracleEntries") (EVar "arr")) (ELit (LInt 0))) (EApp (EVar "arrayLength") (EVar "arr"))) (EListLit)))))))))
(DTypeSig true "packStat" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Int")))
(DFunDef false "packStat" ((PList)) (ELit (LInt 0)))
(DFunDef false "packStat" ((PVar "xs")) (EBlock (DoLet false false (PVar "s") (EApp (EVar "costSortInts") (EVar "xs"))) (DoExpr (EApp (EApp (EVar "costNth") (EBinOp "-" (EBinOp "/" (EBinOp "+" (EApp (EVar "listLen") (EVar "s")) (ELit (LInt 1))) (ELit (LInt 2))) (ELit (LInt 1)))) (EVar "s")))))
(DTypeSig false "costSortInts" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "costSortInts" ((PList)) (EListLit))
(DFunDef false "costSortInts" ((PCons (PVar "x") (PVar "xs"))) (EApp (EApp (EVar "costInsert") (EVar "x")) (EApp (EVar "costSortInts") (EVar "xs"))))
(DTypeSig false "costInsert" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "costInsert" ((PVar "x") (PList)) (EBinOp "::" (EVar "x") (EListLit)))
(DFunDef false "costInsert" ((PVar "x") (PCons (PVar "y") (PVar "ys"))) (EIf (EBinOp "<=" (EVar "x") (EVar "y")) (EBinOp "::" (EVar "x") (EBinOp "::" (EVar "y") (EVar "ys"))) (EIf (EVar "otherwise") (EBinOp "::" (EVar "y") (EApp (EApp (EVar "costInsert") (EVar "x")) (EVar "ys"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "costNth" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Int"))))
(DFunDef false "costNth" (PWild (PList)) (ELit (LInt 0)))
(DFunDef false "costNth" ((PVar "i") (PCons (PVar "x") (PVar "xs"))) (EIf (EBinOp "<=" (EVar "i") (ELit (LInt 0))) (EVar "x") (EIf (EVar "otherwise") (EApp (EApp (EVar "costNth") (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EVar "xs")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "gateSetDigest" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Int")))
(DFunDef false "gateSetDigest" ((PVar "ns")) (EApp (EApp (EVar "gateSetDigestGo") (EVar "ns")) (ELit (LInt 0))))
(DTypeSig false "gateSetDigestGo" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "gateSetDigestGo" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "gateSetDigestGo" ((PCons (PVar "n") (PVar "ns")) (PVar "acc")) (EApp (EApp (EVar "gateSetDigestGo") (EVar "ns")) (EBinOp "%" (EBinOp "+" (EVar "acc") (EApp (EVar "gateNameHash") (EVar "n"))) (EVar "costHashMod"))))
(DTypeSig true "gateNameHash" (TyFun (TyCon "String") (TyCon "Int")))
(DFunDef false "gateNameHash" ((PVar "s")) (EBlock (DoLet false false (PVar "a") (EApp (EVar "stringToChars") (EVar "s"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "gateNameHashGo") (EVar "a")) (ELit (LInt 0))) (EApp (EVar "arrayLength") (EVar "a"))) (ELit (LInt 7))))))
(DTypeSig false "gateNameHashGo" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "gateNameHashGo" ((PVar "a") (PVar "i0") (PVar "n") (PVar "hash0")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "h")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EVar "h") (EIf (EVar "otherwise") (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "%" (EBinOp "+" (EBinOp "*" (EVar "h") (ELit (LInt 131))) (EApp (EVar "charCode") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "a")))) (EVar "costHashMod"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EApp (EVar "go") (EVar "i0")) (EVar "hash0"))))
(DTypeSig false "costHashMod" (TyCon "Int"))
(DFunDef false "costHashMod" () (ELit (LInt 2147483647)))
(DData Public "RunRecord" () ((variant "RunRecord" (ConNamed (field "key" (TyCon "String")) (field "runId" (TyCon "String")) (field "shard" (TyCon "String")) (field "jobs" (TyApp (TyCon "Option") (TyCon "Int"))) (field "parallel" (TyApp (TyCon "Option") (TyCon "Bool"))) (field "rowElapsedMs" (TyApp (TyCon "Option") (TyCon "Int"))) (field "jobWallMs" (TyApp (TyCon "Option") (TyCon "Int"))) (field "gates" (TyApp (TyCon "Option") (TyCon "Int"))) (field "gatesDigest" (TyApp (TyCon "Option") (TyCon "Int")))))) ())
(DTypeSig false "runEntry" (TyFun (TyCon "Int") (TyFun (TyCon "Json") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "RunRecord")))))
(DFunDef false "runEntry" ((PVar "i") (PVar "e")) (EMatch (EApp (EVar "asString") (EApp (EVar "orNull") (EApp (EApp (EVar "get") (ELit (LString "key"))) (EVar "e")))) (arm (PCon "None") () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "gate cost baseline: runs[")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString "]: missing string field 'key'"))))) (arm (PCon "Some" (PVar "k")) () (EMatch (EApp (EVar "asString") (EApp (EVar "orNull") (EApp (EApp (EVar "get") (ELit (LString "runId"))) (EVar "e")))) (arm (PCon "None") () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "gate cost baseline: runs[")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString "] '"))) (EApp (EVar "$core.display") (EVar "k"))) (ELit (LString "': missing string field 'runId'"))))) (arm (PCon "Some" (PVar "rid")) () (EMatch (EApp (EVar "asString") (EApp (EVar "orNull") (EApp (EApp (EVar "get") (ELit (LString "shard"))) (EVar "e")))) (arm (PCon "None") () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "gate cost baseline: runs[")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString "] '"))) (EApp (EVar "$core.display") (EVar "k"))) (ELit (LString "': missing string field 'shard'"))))) (arm (PCon "Some" (PVar "sh")) () (EApp (EVar "Ok") (ERecordCreate "RunRecord" ((fa "key" (EVar "k")) (fa "runId" (EVar "rid")) (fa "shard" (EVar "sh")) (fa "jobs" (EApp (EVar "asInt") (EApp (EVar "orNull") (EApp (EApp (EVar "get") (ELit (LString "jobs"))) (EVar "e"))))) (fa "parallel" (EApp (EVar "asBool") (EApp (EVar "orNull") (EApp (EApp (EVar "get") (ELit (LString "parallel"))) (EVar "e"))))) (fa "rowElapsedMs" (EApp (EVar "asInt") (EApp (EVar "orNull") (EApp (EApp (EVar "get") (ELit (LString "rowElapsedMs"))) (EVar "e"))))) (fa "jobWallMs" (EApp (EVar "asInt") (EApp (EVar "orNull") (EApp (EApp (EVar "get") (ELit (LString "jobWallMs"))) (EVar "e"))))) (fa "gates" (EApp (EVar "asInt") (EApp (EVar "orNull") (EApp (EApp (EVar "get") (ELit (LString "gates"))) (EVar "e"))))) (fa "gatesDigest" (EApp (EVar "asInt") (EApp (EVar "orNull") (EApp (EApp (EVar "get") (ELit (LString "gatesDigest"))) (EVar "e")))))))))))))))
(DTypeSig false "runEntries" (TyFun (TyApp (TyCon "Array") (TyCon "Json")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "RunRecord")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "RunRecord"))))))))
(DFunDef false "runEntries" ((PVar "arr") (PVar "i0") (PVar "n") (PVar "acc0")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "acc")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EApp (EVar "Ok") (EApp (EApp (EVar "reverseRuns") (EVar "acc")) (EListLit))) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "runEntry") (EVar "i")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr"))) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "Err") (EVar "m"))) (arm (PCon "Ok" (PVar "r")) () (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "::" (EVar "r") (EVar "acc"))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EApp (EVar "go") (EVar "i0")) (EVar "acc0"))))
(DTypeSig false "reverseRuns" (TyFun (TyApp (TyCon "List") (TyCon "RunRecord")) (TyFun (TyApp (TyCon "List") (TyCon "RunRecord")) (TyApp (TyCon "List") (TyCon "RunRecord")))))
(DFunDef false "reverseRuns" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "reverseRuns" ((PCons (PVar "r") (PVar "rs")) (PVar "acc")) (EApp (EApp (EVar "reverseRuns") (EVar "rs")) (EBinOp "::" (EVar "r") (EVar "acc"))))
(DTypeSig true "parseCostRuns" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "RunRecord")))))
(DFunDef false "parseCostRuns" ((PVar "src")) (EMatch (EApp (EVar "parse") (EVar "src")) (arm (PCon "Err" (PVar "m")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "gate cost baseline: ")) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "doc")) () (EMatch (EApp (EVar "asArray") (EApp (EVar "orNull") (EApp (EApp (EVar "get") (ELit (LString "runs"))) (EVar "doc")))) (arm (PCon "None") () (EApp (EVar "Err") (ELit (LString "gate cost baseline: missing top-level array field 'runs'")))) (arm (PCon "Some" (PVar "arr")) () (EApp (EApp (EApp (EApp (EVar "runEntries") (EVar "arr")) (ELit (LInt 0))) (EApp (EVar "arrayLength") (EVar "arr"))) (EListLit)))))))
(DTypeSig true "latestRunForShard" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "RunRecord")) (TyApp (TyCon "Option") (TyCon "RunRecord")))))
(DFunDef false "latestRunForShard" ((PVar "sh") (PVar "rs")) (EApp (EApp (EApp (EVar "latestRunGo") (EVar "sh")) (EVar "rs")) (EVar "None")))
(DTypeSig false "latestRunGo" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "RunRecord")) (TyFun (TyApp (TyCon "Option") (TyCon "RunRecord")) (TyApp (TyCon "Option") (TyCon "RunRecord"))))))
(DFunDef false "latestRunGo" (PWild (PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "latestRunGo" ((PVar "sh") (PCons (PVar "r") (PVar "rs")) (PVar "acc")) (EIf (EBinOp "==" (EFieldAccess (EVar "r") "shard") (EVar "sh")) (EApp (EApp (EApp (EVar "latestRunGo") (EVar "sh")) (EVar "rs")) (EApp (EVar "Some") (EVar "r"))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "latestRunGo") (EVar "sh")) (EVar "rs")) (EVar "acc")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "costOf" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "GateCost")) (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "costOf" ((PVar "run") (PVar "cs")) (EApp (EApp (EVar "costOfKey") (EApp (EVar "baselineKey") (EVar "run"))) (EVar "cs")))
(DTypeSig false "costOfKey" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "GateCost")) (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "costOfKey" (PWild (PList)) (EVar "None"))
(DFunDef false "costOfKey" ((PVar "k") (PCons (PVar "c") (PVar "cs"))) (EIf (EBinOp "==" (EFieldAccess (EVar "c") "name") (EVar "k")) (EApp (EVar "Some") (EFieldAccess (EVar "c") "medianMs")) (EIf (EVar "otherwise") (EApp (EApp (EVar "costOfKey") (EVar "k")) (EVar "cs")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "costRowOf" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "GateCost")) (TyApp (TyCon "Option") (TyCon "GateCost")))))
(DFunDef false "costRowOf" ((PVar "run") (PVar "cs")) (EApp (EApp (EVar "costRowOfKey") (EApp (EVar "baselineKey") (EVar "run"))) (EVar "cs")))
(DTypeSig false "costRowOfKey" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "GateCost")) (TyApp (TyCon "Option") (TyCon "GateCost")))))
(DFunDef false "costRowOfKey" (PWild (PList)) (EVar "None"))
(DFunDef false "costRowOfKey" ((PVar "k") (PCons (PVar "c") (PVar "cs"))) (EIf (EBinOp "==" (EFieldAccess (EVar "c") "name") (EVar "k")) (EApp (EVar "Some") (EVar "c")) (EIf (EVar "otherwise") (EApp (EApp (EVar "costRowOfKey") (EVar "k")) (EVar "cs")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "orphanBaselineNames" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "GateCost")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "orphanBaselineNames" (PWild (PList)) (EListLit))
(DFunDef false "orphanBaselineNames" ((PVar "liveKeys") (PCons (PVar "c") (PVar "cs"))) (EIf (EApp (EApp (EVar "contains") (EFieldAccess (EVar "c") "name")) (EVar "liveKeys")) (EApp (EApp (EVar "orphanBaselineNames") (EVar "liveKeys")) (EVar "cs")) (EIf (EVar "otherwise") (EBinOp "::" (EFieldAccess (EVar "c") "name") (EApp (EApp (EVar "orphanBaselineNames") (EVar "liveKeys")) (EVar "cs"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DProp false "baselineKey leaves a test/ gate's stem alone" ((pp "n" (TyCon "Int"))) (EBinOp "==" (EApp (EVar "baselineKey") (EBinOp "++" (EBinOp "++" (ELit (LString "test/g")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString ".sh")))) (EBinOp "++" (EBinOp "++" (ELit (LString "g")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString "")))))
(DProp false "baselineKey flattens every separator" ((pp "n" (TyCon "Int"))) (EBinOp "==" (EApp (EVar "baselineKey") (EBinOp "++" (EBinOp "++" (ELit (LString "a/b/c")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString ".sh")))) (EBinOp "++" (EBinOp "++" (ELit (LString "a_b_c")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString "")))))
(DProp false "baselineKey is idempotent on an already-flat key" ((pp "n" (TyCon "Int"))) (EBinOp "==" (EApp (EVar "baselineKey") (EApp (EVar "baselineKey") (EBinOp "++" (EBinOp "++" (ELit (LString "test/g")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString ".sh"))))) (EApp (EVar "baselineKey") (EBinOp "++" (EBinOp "++" (ELit (LString "test/g")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString ".sh"))))))
(DProp false "baselineKey agrees across a native migration" ((pp "n" (TyCon "Int"))) (EBinOp "==" (EApp (EVar "baselineKey") (EBinOp "++" (EBinOp "++" (ELit (LString "test/g")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString "_test.mdk")))) (EApp (EVar "baselineKey") (EBinOp "++" (EBinOp "++" (ELit (LString "test/g")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString ".sh"))))))
(DProp false "packStat of one sample is that sample" ((pp "n" (TyCon "Int"))) (EBinOp "==" (EApp (EVar "packStat") (EBinOp "::" (EVar "n") (EListLit))) (EVar "n")))
(DProp false "one wild sample among three does not move packStat" ((pp "n" (TyCon "Int"))) (EBinOp "&&" (EBinOp "==" (EApp (EVar "packStat") (EBinOp "::" (EVar "n") (EBinOp "::" (EBinOp "+" (EVar "n") (ELit (LInt 1))) (EBinOp "::" (EBinOp "+" (EVar "n") (ELit (LInt 1000000))) (EListLit))))) (EBinOp "+" (EVar "n") (ELit (LInt 1)))) (EBinOp "==" (EApp (EVar "packStat") (EBinOp "::" (EBinOp "+" (EVar "n") (ELit (LInt 1000000))) (EBinOp "::" (EVar "n") (EBinOp "::" (EBinOp "+" (EVar "n") (ELit (LInt 1))) (EListLit))))) (EBinOp "+" (EVar "n") (ELit (LInt 1))))))
(DProp false "gateSetDigest ignores order" ((pp "n" (TyCon "Int"))) (EBinOp "==" (EApp (EVar "gateSetDigest") (EBinOp "::" (EBinOp "++" (EBinOp "++" (ELit (LString "a")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString ""))) (EBinOp "::" (EBinOp "++" (EBinOp "++" (ELit (LString "b")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString ""))) (EListLit)))) (EApp (EVar "gateSetDigest") (EBinOp "::" (EBinOp "++" (EBinOp "++" (ELit (LString "b")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString ""))) (EBinOp "::" (EBinOp "++" (EBinOp "++" (ELit (LString "a")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString ""))) (EListLit))))))
(DProp false "gateSetDigest separates a same-size swap" ((pp "n" (TyCon "Int"))) (EBinOp "/=" (EApp (EVar "gateSetDigest") (EBinOp "::" (EBinOp "++" (EBinOp "++" (ELit (LString "a")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString ""))) (EBinOp "::" (EBinOp "++" (EBinOp "++" (ELit (LString "b")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString ""))) (EListLit)))) (EApp (EVar "gateSetDigest") (EBinOp "::" (EBinOp "++" (EBinOp "++" (ELit (LString "a")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString ""))) (EBinOp "::" (EBinOp "++" (EBinOp "++" (ELit (LString "c")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString ""))) (EListLit))))))
