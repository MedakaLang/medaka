#!/bin/sh
# gate_cost_ingest.sh — fold `run_gates.sh` per-gate timing reports into the
# committed cost baseline (#2178, S-1-S-cost-record).
#
#   sh test/gate_cost_ingest.sh [--baseline PATH] [--registry PATH] \
#                               [--allow-event EV]... [--max-samples N] \
#                               [--max-runs N] [--dry-run] \
#                               REPORT.json...
#
# A REPORT is what `GATE_TIMING_JSON=<path> sh test/run_gates.sh …` writes
# (schema `gate-cost/1`). The BASELINE (test/gate_cost_baseline.json by default)
# is a COMMITTED file: schema `gate-cost-baseline/1`, one row per gate carrying
# its retained raw samples and their median.
#
# A REPORT may instead be an `oracle-cost/1` report (test/build_oracles.sh
# --write-timing-report): one row per COLD oracle build, `{name, ms, jobs}`. Those
# fold into the baseline's `oracles[]` section (same window and lower median as
# `gates[]`, plus a per-sample `jobs`). A malformed oracle report is refused whole.
#
# ── PRUNE MODE (#2770) ────────────────────────────────────────────────────
# `--registry PATH` (e.g. `--registry test/gates.toml`) is the flag `medaka
# gate budget` clause (d) tells an author to run. With it, after any sample
# ingest (REPORT.json... may be omitted — pruning alone is a valid
# invocation), every baseline row whose `name` (a `baselineKey`) matches no
# live registry gate's `baselineKey g.run` is dropped, and the dropped names
# are printed. The join is computed by `./medaka gate list --json --registry
# PATH` — the same field `medaka gate budget` itself joins on — never
# reimplemented here. A no-op without the flag: existing invocations are
# unaffected.
#
# ── WHY A COMMITTED FILE, NOT THE ACTIONS API ────────────────────────────────
# GATE-REGISTRY-DESIGN.md §7 weighed "committed file updated from CI" against
# "fetched from the Actions API at balance time" and leaned committed, for
# reviewability. This is that decision landed. The balancer (#2178's S-3) reads
# a file in the tree, so a rebalance diff can be read next to the numbers that
# caused it, the numbers are pinned at review time rather than re-fetched into a
# different answer, and the balancer has no network dependency and no token.
#
# ── WHY THE MEDIAN, NOT THE MEAN — NOW MEASURED, NOT ASSERTED ────────────────
# One runner hiccup — a cold cache, a noisy neighbour, a retried step — is a
# single wild sample, and a mean lets it move a gate's placement. The median
# ignores it entirely unless it is the majority behaviour, which is exactly the
# question a balancer is asking ("what does this gate USUALLY cost?"). Samples
# are retained raw in the file so the median is re-derivable by any reader and
# so an outlier is visible in review rather than averaged into invisibility.
# For an even sample count the LOWER median is taken: deterministic, integral,
# and no float rounding to churn a diff.
#
# That paragraph was an ARGUMENT until S-2 (#2222); it is now a measurement.
# Four candidate families (median, upper quantile, spread-widened, mean) were
# compared LEAVE-ONE-RUN-OUT over this file's own recorded runs, and the result
# splits by axis: on central tendency every alternative beats the median (it is
# systematically LOW, by a measured -12.6% of a row's predicted total), and on
# the tail the median wins — which is the axis a packer schedules on. One gate
# here, `pds_test_repo_vectors`, carries a 50.7x hiccup sample; at this file's
# own sample count the median is the ONLY candidate that prices it correctly
# (18725ms, against the mean's 327242 and the max's 948919). The bias is the
# price of that robustness and is REPORTED rather than corrected: an uplift
# factor is a function of the sample count it was fitted at.
# `medaka gate balance` prints the current figure on every run. Derivation,
# protocol and the full table: docs/ops/GATE-REGISTRY-DESIGN.md §8.
# ⚠️ The -12.6% is S-2's DATED measurement, taken under the positional run
# attribution FR-1 replaced with the recorded `sampleRuns` below; the balancer
# reports "not derivable" until enough attributed ingests have landed to
# re-take it. The choice of statistic does not rest on that alignment; the
# percentage does.
#
# ⚠️ `median()` below and `packStat` in compiler/tools/gate_cost.mdk are two
# implementations of ONE rule. They must not drift; `balOosBlock` counts the
# rows where they disagree and says so in the balancer's own output.
#
# ── THE ADMISSION CHECK IS LOAD-BEARING, AND IT IS THE POINT ─────────────────
# ci.yml narrows the gate set for `pull_request` and for that event alone
# (`detect`'s `plan` step), so a pull_request run measures a SUBSET of each
# shard and its numbers are not a baseline sample. (A `merge_group` run drops
# the library-project gates its diff does not reach, #2179: those gates miss a
# sample, and the row's `gatesDigest` records that its gate set differed.)
# `run_gates.sh` already refuses to PRODUCE a report on `pull_request`; this
# tool independently refuses to
# ADMIT one whose recorded event is not on the allowlist, AND refuses to admit
# one whose runId/runAttempt/sha/ref provenance is empty — both conditions must
# hold. The event allowlist alone does not stop a locally-produced report that
# merely claims an admissible event string (e.g. hand-setting
# GITHUB_EVENT_NAME=push for a local run); the provenance check closes that gap,
# since only a real Actions run has those env vars set. Neither half is
# decoration: the producer's guard is what stops the artifact existing, and this
# guard is what stops a hand-carried, downloaded, or replayed artifact — or a
# future ci.yml edit — reaching the committed file. It is exercised by
# test/diff_compiler_gate_cost.sh.
#
# A FAILING gate contributes no sample: its `ms` is the cost of failing, which
# is not the cost of running, and a red gate is often red because it stopped
# early. Its run is still recorded in `runs` so the provenance is honest.
#
# ── EACH SAMPLE CARRIES ITS OWN RUN (FR-1, #2222 review S0-1) ────────────────
# Every `gates[]` row emits `sampleRuns`, the runId of each retained sample,
# same length and same order as `ms`. It is written because the two retention
# windows below are INDEPENDENT: `--max-runs` trims `runs[]` by total ROW
# count and `--max-samples` trims each gate's `ms` by SAMPLE count, per gate,
# with nothing tying them together. A reader that infers "ms[i] came from the
# i-th retained run" from a count coincidence is therefore wrong exactly when
# a gate has missed a run — silently, and with a confident number. Samples
# carried over from a baseline written before this field stay UNATTRIBUTED
# (empty string): their provenance was never recorded and guessing it back is
# the defect, not the repair.
set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"

BASELINE="$ROOT/test/gate_cost_baseline.json"
# The events ci.yml CANNOT narrow (`detect` narrows on `pull_request` alone).
ALLOW="workflow_dispatch merge_group push schedule"
ALLOW_SET=0
MAX_SAMPLES=9
MAX_RUNS=24
DRY=0
ALLOW_NO_JOBWALL=0
REGISTRY=""
reports=""

usage() {
  sed -n '2,45p' "$0" | sed 's/^# \{0,1\}//'
  exit "${1:-1}"
}

# The row's gate-SET digest (S-2, #2223) — the awk mirror of
# `gateSetDigest`/`gateNameHash` in compiler/tools/gate_cost.mdk, over the same
# gate names the `gates` COUNT counts (every entry in the report, passing or
# not).  The two implementations must agree exactly; a drift shows up in
# production as a permanent [STALE] annotation on every calibration line, so
# `--digest` below exists to let a gate check the pair.
#
# A SUM, so it is order-independent: a report lists gates in
# pattern-resolution order and the registry lists them in enrolment order, and
# those are not the same order.  Reduced mod 2^31-1 at every step so the
# running value stays inside the integers a double represents exactly
# (2147483646 * 131 is ~2.8e11, well under 2^53) — awk has no other integer.
# ASCII only, which is all a gate key can contain: it is a repository path with
# the slashes flattened.
#
# Defined ABOVE the argument loop, not beside `_prov`/`_top` with the other
# readers, because `--digest` calls it from inside that loop.
_digest() {
  awk '
    BEGIN {
      M = 2147483647
      for (i = 32; i < 127; i++) CODE[sprintf("%c", i)] = i
      acc = 0
    }
    /^    \{"name": "/ {
      match($0, /"name": "[^"]*"/)
      s = substr($0, RSTART + 9, RLENGTH - 10)
      h = 7
      n = length(s)
      for (i = 1; i <= n; i++) h = (h * 131 + CODE[substr(s, i, 1)]) % M
      acc = (acc + h) % M
    }
    END { printf "%d\n", acc }
  ' "$1"
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --baseline)     BASELINE="$2"; shift 2 ;;
    --registry)     REGISTRY="$2"; shift 2 ;;
    --allow-event)  if [ "$ALLOW_SET" = 0 ]; then ALLOW=""; ALLOW_SET=1; fi
                    ALLOW="$ALLOW $2"; shift 2 ;;
    --max-samples)  MAX_SAMPLES="$2"; shift 2 ;;
    --max-runs)     MAX_RUNS="$2"; shift 2 ;;
    --dry-run)      DRY=1; shift ;;
    # Admit a gate report that carries no `jobWallMs`. Only for hand-carried
    # artifacts of a run that predates the job-wall field; the collector never
    # passes it, so an automated ingest cannot record a run without one.
    --allow-missing-job-wall) ALLOW_NO_JOBWALL=1; shift ;;
    # Print the gate-SET digest of a report and exit, computing NOTHING else.
    # Exists so test/diff_compiler_gate_cost.sh can check this awk against
    # `gate_cost.gateSetDigest` on the Medaka side: the two are a mirror pair
    # and a drift between them would show up in production as a permanent,
    # unexplained [STALE] annotation on every calibration line — loud, but
    # loud in a way that trains a reader to ignore the annotation. It bypasses
    # the admission checks deliberately: it reads nothing but gate NAMES and
    # writes nothing at all, so no report it is pointed at can reach the
    # committed baseline through it.
    --digest)       _digest "$2"; exit 0 ;;
    -h|--help)      usage 0 ;;
    -*)             echo "gate_cost_ingest: unknown option '$1'"; usage 1 ;;
    *)              reports="$reports $1"; shift ;;
  esac
done

if [ -z "$reports" ] && [ -z "$REGISTRY" ]; then
  echo "gate_cost_ingest: no report files given"
  usage 1
fi

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
: >"$TMP/runs.tsv"
: >"$TMP/samples.tsv"
: >"$TMP/osamples.tsv"
: >"$TMP/oruns.tsv"

# One provenance field out of a `gate-cost/1` report. The report is written one
# field per line by run_gates.sh, deliberately, so this needs no JSON parser.
_prov() { sed -n "s/^    \"$2\": \"\\(.*\\)\",\\{0,1\\}\$/\\1/p" "$1" | head -n 1; }

# One TOP-LEVEL field (sibling of "gates"/"provenance", 2-space indent) —
# `jobs`/`parallel`/`rowElapsedMs` are unquoted (bare number/bool), so `_prov`'s
# quoted-string regex does not match them. Value is everything up to the first
# comma, since there is no closing quote to anchor on (#2208).
_top() { sed -n "s/^  \"$2\": \\([^,]*\\),\\{0,1\\}\$/\\1/p" "$1" | head -n 1; }


for r in $reports; do
  if [ ! -f "$r" ]; then
    echo "gate_cost_ingest: REFUSED — no such report: $r"
    exit 1
  fi
  if grep -q '^  "schema": "oracle-cost/1",$' "$r"; then
    kind=oracle
  elif grep -q '^  "schema": "gate-cost/1",$' "$r"; then
    kind=gate
  else
    echo "gate_cost_ingest: REFUSED — $r is not a 'gate-cost/1' or 'oracle-cost/1' report."
    echo "  Produce one with: GATE_TIMING_JSON=<path> sh test/run_gates.sh <patterns>"
    exit 1
  fi
  ev="$(_prov "$r" event)"
  if [ -z "$ev" ]; then
    echo "gate_cost_ingest: REFUSED — $r records no provenance event."
    exit 1
  fi
  case " $ALLOW " in
    *" $ev "*) ;;
    *)
      echo "gate_cost_ingest: REFUSED — $r was produced by a '$ev' run."
      echo "  Only these events are admissible: $ALLOW"
      echo "  ci.yml narrows the gate set for pull_request and for that event alone,"
      echo "  so a narrowed run measures a SUBSET of the shard and its per-gate times"
      echo "  are not a baseline sample. A 'local' run is not a CI runner and is not"
      echo "  comparable either. This is a structural refusal, not a warning."
      exit 1
      ;;
  esac

  rid="$(_prov "$r" runId)"
  att="$(_prov "$r" runAttempt)"
  shd="$(_prov "$r" shard)"
  sha="$(_prov "$r" sha)"
  ref="$(_prov "$r" ref)"
  dat="$(_prov "$r" date)"

  # The event-string allowlist alone does not stop a locally-produced report
  # that merely CLAIMS a real CI event: nothing stops hand-setting
  # GITHUB_EVENT_NAME=push for a local run. A real workflow_dispatch/
  # merge_group/push/schedule run always has GITHUB_RUN_ID/GITHUB_RUN_ATTEMPT/
  # GITHUB_SHA/GITHUB_REF set by Actions; nothing outside Actions sets them, so
  # a local run is empty here by construction. Require all four non-empty as
  # an ADDITIONAL admission condition, alongside (not instead of) the event
  # allowlist above.
  missing=""
  [ -n "$rid" ] || missing="$missing runId"
  [ -n "$att" ] || missing="$missing runAttempt"
  [ -n "$sha" ] || missing="$missing sha"
  [ -n "$ref" ] || missing="$missing ref"
  if [ -n "$missing" ]; then
    echo "gate_cost_ingest: REFUSED — $r has a '$ev' event but missing provenance field(s):$missing"
    echo "  A real CI run of this event always sets these (github.run_id/run_attempt/"
    echo "  sha/ref in the workflow env). A locally-produced report — even one that"
    echo "  hand-tags an admissible event string — cannot have real values here."
    exit 1
  fi
  key="$rid:$att:$shd"
  if [ "$kind" = oracle ]; then
    # An oracle-cost/1 row is `{"name": N, "ms": <int>, "jobs": <int>}`, one per line.
    # A row that does not match in full (no `ms`, non-numeric `ms`/`jobs`) is a
    # malformed report, refused whole: counting the rows two ways (any row / well-formed
    # row) is what makes a dropped row loud instead of silently absent.
    orows="$(grep -c '^    {"name": ' "$r" || true)"
    ogood="$(grep -c '^    {"name": "[^"]*", "ms": [0-9][0-9]*, "jobs": [0-9][0-9]*}[,]\{0,1\}$' "$r" || true)"
    if [ "$orows" != "$ogood" ]; then
      echo "gate_cost_ingest: REFUSED — $r has $orows oracle row(s) but only $ogood well-formed (name, integer ms, integer jobs). Nothing written."
      exit 1
    fi
    printf '%s\n' "$key" >>"$TMP/oruns.tsv"
    sed -n 's/^    {"name": "\([^"]*\)", "ms": \([0-9][0-9]*\), "jobs": \([0-9][0-9]*\)}[,]\{0,1\}$/\1\t\2\t\3/p' "$r" \
      | while IFS='	' read -r on oms ojobs; do
          printf '%s\t%s\t%s\t%s\t%s\n' "$key" "$on" "$oms" "$ojobs" "$rid" >>"$TMP/osamples.tsv"
        done
    continue
  fi
  # A row the sample reader below cannot record is otherwise silently absent, read
  # as a gate that never ran. Three counts must agree or the report is refused whole:
  # every "name" key in the file (any spacing before the colon), the rows at the
  # indent the producer writes, and the rows that carry a quoted name, an integer ms
  # and a boolean ok on one line (a failing row is well-formed; it just records no sample).
  nkeys="$(grep -o '"name"[[:space:]]*:' "$r" | wc -l | tr -d ' ')"
  ngates="$(grep -c '^    {"name": ' "$r" || true)"
  ngood="$(grep -Ec '^    [{]"name": "[^"]*".*"ms": [0-9]+,.*"ok": (true|false)' "$r" || true)"
  if [ "$nkeys" != "$ngates" ]; then
    echo "gate_cost_ingest: REFUSED — $r has $nkeys gate name(s) but $ngates one-per-line row(s) (the reader expects one {\"name\": ...} object per line); nothing written."
    exit 1
  fi
  if [ "$ngates" != "$ngood" ]; then
    echo "gate_cost_ingest: REFUSED — $r has $ngates gate row(s) but only $ngood well-formed (quoted name, integer ms, boolean ok on one line); nothing written."
    exit 1
  fi
  # jobs / parallel / rowElapsedMs (#2208): recorded per-run (this line IS one
  # runs[] entry), never merged or averaged across runs — see the module
  # header. Not part of admission: a report missing them (an older producer)
  # still ingests, just with these three columns empty -> "null" in the baseline.
  jobs="$(_top "$r" jobs)"
  parallel="$(_top "$r" parallel)"
  rowms="$(_top "$r" rowElapsedMs)"
  # jobWallMs: the Actions job's started_at -> completed_at for this shard's
  # matrix job. run_gates.sh cannot produce it (it runs inside the job), so
  # test/gate_cost_collect.sh adds it from the Actions API. Unlike the three
  # above it IS part of admission: a report without it would record a run that
  # the balancer's job-wall calibration can only call "not gradeable".
  jobwall="$(_top "$r" jobWallMs)"
  case "$jobwall" in
    "")
      if [ "$ALLOW_NO_JOBWALL" != 1 ]; then
        echo "gate_cost_ingest: REFUSED — $r carries no jobWallMs (the shard's Actions job wall, started_at to completed_at)."
        echo "  test/gate_cost_collect.sh adds it from the Actions API; a report taken straight from the"
        echo "  artifact has none. Without it the run's job-wall calibration is ungradeable. Nothing written."
        echo "  (--allow-missing-job-wall admits a legacy artifact deliberately.)"
        exit 1
      fi
      ;;
    *[!0-9]*)
      echo "gate_cost_ingest: REFUSED — $r has a non-integer jobWallMs '$jobwall'. Nothing written."
      exit 1
      ;;
  esac
  gdig="$(_digest "$r")"
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
    "$key" "$rid" "$att" "$shd" "$ev" "$sha" "$ref" "$dat" "$ngates" \
    "$jobs" "$parallel" "$rowms" "$gdig" "$jobwall" >>"$TMP/runs.tsv"
  # name / ms, for the gates that actually PASSED. The RUN this sample came
  # from rides along as a fourth column (FR-1, #2222 review S0-1): it is
  # already in hand here, and discarding it is what forced the reader to infer
  # attribution from array POSITION — an inference that is wrong whenever the
  # independent `--max-runs` and `--max-samples` trims disagree. Recorded, not
  # derived.
  sed -n 's/^    {"name": "\([^"]*\)".*"ms": \([0-9][0-9]*\),.*"ok": true.*$/\1\t\2/p' \
    "$r" | while IFS='	' read -r gn gms; do
      printf '%s\t%s\t%s\t%s\n' "$key" "$gn" "$gms" "$rid" >>"$TMP/samples.tsv"
    done
done

[ -f "$BASELINE" ] || : >"$TMP/empty-baseline"
OLD="$BASELINE"
[ -f "$OLD" ] || OLD="$TMP/empty-baseline"

awk -v maxs="$MAX_SAMPLES" -v maxr="$MAX_RUNS" \
    -v now="$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    -v oldf="$OLD" -v runsf="$TMP/runs.tsv" -v sampf="$TMP/samples.tsv" \
    -v cntf="$TMP/old_counts.txt" \
    -v orunsf="$TMP/oruns.tsv" -v osampf="$TMP/osamples.tsv" '
function jesc(s) { gsub(/\\/, "\\\\", s); gsub(/"/, "\\\"", s); return s }
# Lower median of the values ms[name][1..n], insertion-sorted into a scratch.
function median(n,   i, j, k, v, a) {
  for (i = 1; i <= n; i++) a[i] = SORTV[i]
  for (i = 2; i <= n; i++) {
    v = a[i]; j = i - 1
    while (j >= 1 && a[j] > v) { a[j+1] = a[j]; j-- }
    a[j+1] = v
  }
  k = int((n + 1) / 2)          # lower median: n=4 -> 2nd, n=5 -> 3rd
  return a[k]
}
BEGIN {
  nrun = 0; ngate = 0; nor = 0; nog = 0

  # ── the existing baseline ────────────────────────────────────────────────
  sect = ""
  while ((getline line < oldf) > 0) {
    if (line ~ /^  "generated": "/) { oldgen = line; sub(/^  "generated": "/, "", oldgen); sub(/",?$/, "", oldgen); continue }
    if (line ~ /^  "runs": \[/)  { sect = "runs";  continue }
    if (line ~ /^  "gates": \[/) { sect = "gates"; continue }
    if (line ~ /^  "oracles": \[/) { sect = "oracles"; continue }
    if (line ~ /^  "oracleRuns": \[/) {
      match(line, /\[[^]]*\]/); lst = substr(line, RSTART + 1, RLENGTH - 2)
      n = split(lst, parts, /, */)
      for (i = 1; i <= n; i++) {
        t = parts[i]; gsub(/"/, "", t)
        if (t != "" && !(t in orseen)) { orseen[t] = 1; nor++; ororder[nor] = t }
      }
      continue
    }
    if (line ~ /^  \]/)          { sect = "";      continue }
    if (sect == "runs" && line ~ /^    \{"key": /) {
      raw = line; sub(/,$/, "", raw)
      match(line, /"key": "[^"]*"/); k = substr(line, RSTART + 8, RLENGTH - 9)
      if (!(k in runseen)) { runseen[k] = 1; nrun++; runorder[nrun] = k; runjson[k] = raw }
    }
    if (sect == "oracles" && line ~ /^    \{"name": /) {
      match(line, /"name": "[^"]*"/); g = substr(line, RSTART + 9, RLENGTH - 10)
      match(line, /"ms": \[[^]]*\]/); arr = substr(line, RSTART + 7, RLENGTH - 8)
      sr = ""; jb = ""
      if (match(line, /"sampleRuns": \[[^]]*\]/)) sr = substr(line, RSTART + 15, RLENGTH - 16)
      if (match(line, /"jobs": \[[^]]*\]/)) jb = substr(line, RSTART + 9, RLENGTH - 10)
      if (!(g in ogseen)) { ogseen[g] = 1; nog++; ogorder[nog] = g; oms[g] = ""; osr[g] = ""; ojb[g] = "" }
      n = split(arr, parts, /, */)
      ns = split(sr, sparts, /, */)
      nj = split(jb, jparts, /, */)
      for (i = 1; i <= n; i++) if (parts[i] != "") {
        oms[g] = oms[g] (oms[g] == "" ? "" : " ") parts[i]
        t = "-"
        if (ns == n) { t = sparts[i]; gsub(/"/, "", t); if (t == "") t = "-" }
        osr[g] = osr[g] (osr[g] == "" ? "" : " ") t
        if (t != "-") oldo[g SUBSEP t] = 1
        ojb[g] = ojb[g] (ojb[g] == "" ? "" : " ") (nj == n ? jparts[i] : "-")
      }
    }
    if (sect == "gates" && line ~ /^    \{"name": /) {
      match(line, /"name": "[^"]*"/); g = substr(line, RSTART + 9, RLENGTH - 10)
      match(line, /"ms": \[[^]]*\]/); arr = substr(line, RSTART + 7, RLENGTH - 8)
      # The samples carried over from the OLD file keep whatever attribution
      # that file recorded, and NOTHING MORE. A baseline written before FR-1
      # has no "sampleRuns" at all, and its samples stay unattributed ("-")
      # forever: their provenance was never written down and is not
      # recoverable from the file, so inventing one here would be exactly the
      # positional guess this field exists to retire. New samples ingested
      # from here on carry their real runId.
      sr = ""
      if (match(line, /"sampleRuns": \[[^]]*\]/)) sr = substr(line, RSTART + 15, RLENGTH - 16)
      if (!(g in gseen)) { gseen[g] = 1; ngate++; gorder[ngate] = g; gms[g] = ""; gsr[g] = "" }
      n = split(arr, parts, /, */)
      ns = split(sr, sparts, /, */)
      for (i = 1; i <= n; i++) if (parts[i] != "") {
        gms[g] = gms[g] (gms[g] == "" ? "" : " ") parts[i]
        t = "-"
        if (ns == n) { t = sparts[i]; gsub(/"/, "", t); if (t == "") t = "-" }
        gsr[g] = gsr[g] (gsr[g] == "" ? "" : " ") t
        if (t != "-") oldg[g SUBSEP t] = 1
      }
    }
  }
  close(oldf)
  printf "%d %d %d %d\n", nrun, ngate, nog, nor > cntf
  close(cntf)

  # ── the new runs. A run already in the baseline is SKIPPED whole (key =
  #    runId:runAttempt:shard), so re-ingesting the same artifact is a no-op
  #    rather than a second sample of the same measurement. ─────────────────
  # A report is a re-ingest when the baseline ALREADY holds a sample for one of
  #    its (gate, runId) pairs: `runs[]` and the per-gate sample window trim
  #    independently, so a run can leave `runs[]` while its samples are still
  #    retained. Such a report is skipped whole (runs[] row included), so the
  #    re-ingest leaves the file unchanged. The membership set is the OLD file
  #    only, so two shards of one run ingested together both count.
  while ((getline line < sampf) > 0) {
    split(line, f, "\t")
    if ((f[2] SUBSEP f[4]) in oldg) sdup[f[1]] = 1
  }
  close(sampf)
  while ((getline line < osampf) > 0) {
    split(line, f, "\t")
    if ((f[2] SUBSEP f[5]) in oldo) odup[f[1]] = 1
  }
  close(osampf)

  while ((getline line < runsf) > 0) {
    split(line, f, "\t")
    k = f[1]
    if (k in runseen) { skipped[k] = 1; continue }
    if (k in sdup) { skipped[k] = 1; continue }
    runseen[k] = 1; nrun++; runorder[nrun] = k
    # jobs (bare int) / parallel (bare bool) / rowElapsedMs (bare int) are
    # recorded per-run, unaveraged (#2208); a missing value (older producer)
    # is written as JSON null, never coerced to 0/false.
    jobsv = (f[10] == "" ? "null" : f[10] + 0)
    parv  = (f[11] == "" ? "null" : f[11])
    remv  = (f[12] == "" ? "null" : f[12] + 0)
    # gatesDigest (S-2, #2223) rides beside `gates` for the same reason and
    # with the same optionality: it is what makes a same-COUNT gate-set SWAP
    # visible to `balCalibStaleness`, which a count alone cannot see.
    digv  = (f[13] == "" ? "null" : f[13] + 0)
    jwv   = (f[14] == "" ? "null" : f[14] + 0)
    runjson[k] = sprintf("    {\"key\": \"%s\", \"runId\": \"%s\", \"runAttempt\": \"%s\", \"shard\": \"%s\", \"event\": \"%s\", \"sha\": \"%s\", \"ref\": \"%s\", \"date\": \"%s\", \"jobs\": %s, \"parallel\": %s, \"rowElapsedMs\": %s, \"jobWallMs\": %s, \"gates\": %s, \"gatesDigest\": %s}",
                         jesc(f[1]), jesc(f[2]), jesc(f[3]), jesc(f[4]), jesc(f[5]), jesc(f[6]), jesc(f[7]), jesc(f[8]), jobsv, parv, remv, jwv, f[9] + 0, digv)
    accepted[k] = 1; nacc++
  }
  close(runsf)

  while ((getline line < sampf) > 0) {
    split(line, f, "\t")
    if (!(f[1] in accepted)) continue
    g = f[2]
    if (!(g in gseen)) { gseen[g] = 1; ngate++; gorder[ngate] = g; gms[g] = ""; gsr[g] = "" }
    gms[g] = gms[g] (gms[g] == "" ? "" : " ") (f[3] + 0)
    rr = f[4]; if (rr == "") rr = "-"
    gsr[g] = gsr[g] (gsr[g] == "" ? "" : " ") rr
  }
  close(sampf)

  # ── oracle build samples (#2209). The report run key is deduped against the
  #    oracleRuns window, NOT runs[]: the gate report of the same shard owns the
  #    runs[] row, so keying on it would drop every oracle sample of a run whose
  #    gates were ingested first. ─────────────────────────────────────────────
  while ((getline line < orunsf) > 0) {
    if (line in orseen) continue
    if (line in odup) continue
    orseen[line] = 1; nor++; ororder[nor] = line; oaccepted[line] = 1; nacc++
  }
  close(orunsf)
  while ((getline line < osampf) > 0) {
    split(line, f, "\t")
    if (!(f[1] in oaccepted)) continue
    g = f[2]
    if (!(g in ogseen)) { ogseen[g] = 1; nog++; ogorder[nog] = g; oms[g] = ""; osr[g] = ""; ojb[g] = "" }
    oms[g] = oms[g] (oms[g] == "" ? "" : " ") (f[3] + 0)
    ojb[g] = ojb[g] (ojb[g] == "" ? "" : " ") (f[4] + 0)
    rr = f[5]; if (rr == "") rr = "-"
    osr[g] = osr[g] (osr[g] == "" ? "" : " ") rr
  }
  close(osampf)

  # ── emit ─────────────────────────────────────────────────────────────────
  print "{"
  print "  \"schema\": \"gate-cost-baseline/1\","
  print "  \"note\": \"Per-gate wall-clock cost, measured by test/run_gates.sh on UNNARROWED CI runs and folded in by test/gate_cost_ingest.sh. medianMs is the LOWER median of the retained raw ms samples; a balancer packs shards from it. GENERATED — do not hand-edit; re-derive from the artifacts instead.\","
  # A run that admitted nothing is a no-op: keep the stamp so the file is unchanged.
  printf "  \"generated\": \"%s\",\n", (nacc == 0 && oldgen != "" ? oldgen : now)
  printf "  \"maxSamples\": %d,\n", maxs
  print "  \"runs\": ["
  first = nrun - maxr + 1; if (first < 1) first = 1
  sep = ""
  for (i = first; i <= nrun; i++) { printf "%s%s", sep, runjson[runorder[i]]; sep = ",\n" }
  if (sep != "") printf "\n"
  print "  ],"
  if (nor > 0 || nog > 0) {
    ofirst = nor - maxr + 1; if (ofirst < 1) ofirst = 1
    osep = ""; olst = ""
    for (i = ofirst; i <= nor; i++) { olst = olst osep "\"" jesc(ororder[i]) "\""; osep = ", " }
    printf "  \"oracleRuns\": [%s],\n", olst
    print "  \"oracles\": ["
    for (i = 2; i <= nog; i++) {
      v = ogorder[i]; j = i - 1
      while (j >= 1 && ogorder[j] > v) { ogorder[j+1] = ogorder[j]; j-- }
      ogorder[j+1] = v
    }
    sep = ""
    for (i = 1; i <= nog; i++) {
      g = ogorder[i]
      n = split(oms[g], sv, " ")
      ns = split(osr[g], srv, " ")
      nj = split(ojb[g], jbv, " ")
      lo = n - maxs + 1; if (lo < 1) lo = 1
      m = 0
      for (j = lo; j <= n; j++) { m++; SORTV[m] = sv[j] + 0 }
      if (m == 0) continue
      lst = ""; slst = ""; jlst = ""
      for (j = 1; j <= m; j++) {
        lst = lst (j == 1 ? "" : ", ") (sv[lo + j - 1] + 0)
        t = (ns == n ? srv[lo + j - 1] : "-")
        slst = slst (j == 1 ? "" : ", ") "\"" (t == "-" ? "" : jesc(t)) "\""
        u = (nj == n ? jbv[lo + j - 1] : "0")
        if (u == "-") u = "0"
        jlst = jlst (j == 1 ? "" : ", ") (u + 0)
      }
      printf "%s    {\"name\": \"%s\", \"medianMs\": %d, \"samples\": %d, \"ms\": [%s], \"sampleRuns\": [%s], \"jobs\": [%s]}",
             sep, jesc(g), median(m), m, lst, slst, jlst
      sep = ",\n"
    }
    if (sep != "") printf "\n"
    print "  ],"
  }
  print "  \"gates\": ["
  # name order, insertion-sorted: a stable order is what makes the committed
  # file a readable diff rather than a reshuffle on every ingest.
  for (i = 2; i <= ngate; i++) {
    v = gorder[i]; j = i - 1
    while (j >= 1 && gorder[j] > v) { gorder[j+1] = gorder[j]; j-- }
    gorder[j+1] = v
  }
  sep = ""
  for (i = 1; i <= ngate; i++) {
    g = gorder[i]
    n = split(gms[g], sv, " ")
    ns = split(gsr[g], srv, " ")
    lo = n - maxs + 1; if (lo < 1) lo = 1
    m = 0
    for (j = lo; j <= n; j++) { m++; SORTV[m] = sv[j] + 0 }
    if (m == 0) continue
    # `sampleRuns` is trimmed by the SAME window as `ms` and emitted in the
    # same order, which is the whole contract the reader relies on: element i
    # of one describes element i of the other. It is NOT trimmed by, or
    # reconciled against, the independent `--max-runs` trim of `runs[]` — that
    # those two counters are unrelated is precisely why the attribution has to
    # be carried per sample instead of inferred from a count.
    lst = ""; slst = ""
    for (j = 1; j <= m; j++) {
      lst = lst (j == 1 ? "" : ", ") (sv[lo + j - 1] + 0)
      t = (ns == n ? srv[lo + j - 1] : "-")
      slst = slst (j == 1 ? "" : ", ") "\"" (t == "-" ? "" : jesc(t)) "\""
    }
    printf "%s    {\"name\": \"%s\", \"medianMs\": %d, \"samples\": %d, \"ms\": [%s], \"sampleRuns\": [%s]}",
           sep, jesc(g), median(m), m, lst, slst
    sep = ",\n"
  }
  if (sep != "") printf "\n"
  print "  ]"
  print "}"
}
' >"$TMP/out.json" || { echo "gate_cost_ingest: merge failed"; exit 1; }

# ── fail closed: every baseline row must have been read ─────────────────────
# The reader above matches one row per physical line in a fixed layout. A
# baseline in any other layout (pretty-printed, re-wrapped by an editor) would
# have its rows silently dropped and the loss written back. Count the rows with
# a real JSON parser, independent of that regex, and refuse unless the two agree
# one-for-one. Nothing has been written to $BASELINE at this point.
if [ -s "$OLD" ]; then
  read -r seen_runs seen_gates seen_oracles seen_oruns <"$TMP/old_counts.txt"
  want="$(python3 -c 'import json, sys
d = json.load(open(sys.argv[1]))
print(len(d.get("runs", [])), len(d.get("gates", [])), len(d.get("oracles", [])), len(d.get("oracleRuns", [])))' "$OLD" 2>"$TMP/count.err")" || {
    cat "$TMP/count.err" >&2
    echo "gate_cost_ingest: REFUSED — $OLD is not parseable JSON; nothing written."
    exit 1
  }
  if [ "$want" != "$seen_runs $seen_gates $seen_oracles $seen_oruns" ]; then
    echo "gate_cost_ingest: REFUSED — baseline $OLD has $want runs/gates/oracles/oracleRuns entries (JSON count) but the line reader accounted for $seen_runs $seen_gates $seen_oracles $seen_oruns."
    echo "  The reader expects one compact row per line; a differently laid-out or duplicated-row baseline would lose rows. Nothing written."
    exit 1
  fi
fi

# ── prune (#2770) — a no-op unless --registry was given ─────────────────────
# Drops every gates[] row whose "name" (a baselineKey) matches no live
# registry gate's `baselineKey g.run`. `medaka gate list --json` already
# emits that computed field per gate — reusing it here means this script
# never reimplements the join `medaka gate budget` clause (d) itself uses.
if [ -n "$REGISTRY" ]; then
  MEDAKA_BIN="$ROOT/medaka"
  [ -x "$MEDAKA_BIN" ] || {
    echo "gate_cost_ingest: REFUSED — --registry needs a built ./medaka ($MEDAKA_BIN not found)"
    exit 1
  }
  LIVE="$TMP/live_keys.txt"
  if ! "$MEDAKA_BIN" gate list --json --registry "$REGISTRY" >"$TMP/gate_list.json" 2>"$TMP/gate_list.err"; then
    cat "$TMP/gate_list.err" >&2
    echo "gate_cost_ingest: REFUSED — could not read registry $REGISTRY"
    exit 1
  fi
  python3 -c 'import json, sys
for g in json.load(sys.stdin):
    print(g["baselineKey"])' <"$TMP/gate_list.json" >"$LIVE" \
    || { echo "gate_cost_ingest: REFUSED — could not parse gate list JSON from $REGISTRY"; exit 1; }

  DROPPED="$TMP/dropped.txt"
  awk -v livef="$LIVE" -v droppedf="$DROPPED" '
    BEGIN { while ((getline l < livef) > 0) live[l] = 1; close(livef); ingates = 0; n = 0 }
    /^  "gates": \[$/ { print; ingates = 1; next }
    ingates && /^  \]$/ {
      kept = 0
      for (i = 1; i <= n; i++) if (name[i] in live) kept++
      j = 0
      for (i = 1; i <= n; i++) {
        if (!(name[i] in live)) { print name[i] >> droppedf; continue }
        j++
        printf "%s%s\n", row[i], (j < kept ? "," : "")
      }
      print
      ingates = 0
      next
    }
    ingates {
      n++
      line = $0
      sub(/,$/, "", line)
      row[n] = line
      match(line, /"name": "[^"]*"/)
      name[n] = substr(line, RSTART + 9, RLENGTH - 10)
      next
    }
    { print }
  ' "$TMP/out.json" >"$TMP/out.pruned.json" && mv "$TMP/out.pruned.json" "$TMP/out.json"

  if [ -s "$DROPPED" ]; then
    echo "gate_cost_ingest: pruned $(wc -l <"$DROPPED" | tr -d ' ') orphan baseline row(s) (registry: $REGISTRY):"
    sed 's/^/  /' "$DROPPED"
  else
    echo "gate_cost_ingest: pruned 0 orphan baseline row(s) (registry: $REGISTRY) — nothing to drop."
  fi
fi

if [ "$DRY" = 1 ]; then
  cat "$TMP/out.json"
  exit 0
fi

cp "$TMP/out.json" "$BASELINE"
echo "gate_cost_ingest: wrote $BASELINE"
echo "  runs:  $(grep -c '^    {"key": ' "$BASELINE" || true)"
echo "  gates: $(awk '/^  "gates": \[/ {s=1; next} /^  \]/ {s=0} s && /^    \{"name": / {n++} END {print n+0}' "$BASELINE")"
echo "  oracles: $(awk '/^  "oracles": \[/ {s=1; next} /^  \]/ {s=0} s && /^    \{"name": / {n++} END {print n+0}' "$BASELINE")"
