#!/bin/sh
# shell-because: trust-anchor — subject IS a verbatim chunk of ci.yml shell; nothing to migrate
# diff_compiler_ci_guard_failsafe.sh — every required job's step-level `if:` must not
# go green-by-skip when its upstream classifier job fails outright.
#
# Ten guards added by #1931/#1932 read `needs.detect.outputs.FOO == 'true'` at STEP
# level to narrow a required job's work to the paths that actually touched it. That is
# correct on the happy path — but on a `detect` FAILURE, GitHub Actions still runs
# downstream jobs whose `if:` is `${{ !cancelled() }}` (never skipped by a failed
# `needs:`), and an *unwritten* job output reads back as the empty string. So
# `needs.detect.outputs.FOO == 'true'` is FALSE when `detect` failed just as much as
# when it legitimately produced 'false' — the step SKIPS, the job reports its overall
# conclusion from whatever steps DID run, and a required check can go green having
# tested NOTHING. That is #1971 exactly, and it already happened once (FIX-1,
# `c24ade9c`, added the `needs.detect.result != 'success' ||` disjunct to every
# affected step).
#
# THE RULE (see S-guard-failsafe-gate packet §3 for the derivation):
#   For every step `if:` in a job backing a REQUIRED context, any clause of the shape
#     needs.<job>.outputs.<X> == '<literal>'    (any quoted literal — not just 'true';
#                                                 an empty unwritten output never equals
#                                                 ANY specific literal, so `== 'false'`
#                                                 is just as unsafe as `== 'true'`)
#     contains(needs.<job>.outputs.<X>, ...)    (empty string never `contains` anything)
#   referencing a job this job `needs:` MUST be reachable only when ORed with
#     needs.<job>.result != 'success'
#   A NEGATIVE-match-only guard (`needs.detect.outputs.docs_only != 'true'`, with no
#   companion positive `==`/`contains` clause) is already fail-safe by construction on a
#   `detect` failure (empty string != anything is TRUE, so the step runs unguarded) and
#   needs no disjunct — flagging it would be a false positive against a correct,
#   intentional pattern (see `build`'s and `seed-health`'s bare `docs_only != 'true'`
#   steps).
#
# Required JOBS (backing the ruleset's required contexts — derive the live count,
# never cite one: `gh api repos/MedakaLang/medaka/rulesets/18885875 --jq
# '.rules[]|select(.type=="required_status_checks")|.parameters.required_status_checks[].context'`;
# see AGENTS.md [W-REQUIRED-CHECKS] for the general recipe): gates, soundness,
# compiler-soundness, seed-health, inlang, wasm.  The `inlang` context is a job that
# only reads the result of the `inlang-shard` matrix, whose steps carry the guards, so
# both are checked here, and the aggregator is held to the shape that keeps a red
# shard red (see AGGREGATORS below).  The `seed-health` context is a job that only
# reads what the `seed` step of `build` wrote; it and that step are held to the
# shape that keeps a seed that did not build red (seed_step_problems below).
#
# EXTRACTION (F2 hardening, review-round finding): step `if:` conditions are read via
# PyYAML, not a raw-line regex — a YAML parser is indentation- and folding-invariant by
# construction, so a folded-scalar rewrite (`if: >-` + continuations) or a different
# indent level cannot silently evade detection the way a fixed-column line regex could
# (and did — confirmed by the review round: count silently dropped 10 -> 9, exit still
# 0, and rewriting ALL guards this way yielded "PASS: 0 ..." at exit 0, i.e. success
# having checked nothing). A workflow file that fails to parse as YAML falls back to
# the old line regex rather than being silently treated as zero sites — same
# conservative-fallback discipline `diff_compiler_ci_shard_coverage.sh` uses.
#
# FLOOR: each required job's known-good positive-match count (per slice 4's audited
# report, cross-checked by the review round) is baked in as a MINIMUM, not an exact
# match — a future PR may legitimately add more guarded steps, so exceeding the floor
# is fine. Dropping BELOW it is itself a FAIL: fewer guarded sites than are known to
# exist means either the parser broke or a guard was silently removed, and printing
# PASS over that is the exact failure mode this gate exists to catch. Floors below are
# "known-good as of this commit; if this legitimately drops, lower the floor and say
# why in the commit" (EXCEPTIONS.txt-style: a deliberate, reviewable, commented
# adjustment, never a silent skip).
#
# Usage:  sh test/diff_compiler_ci_guard_failsafe.sh
# Exit:   0 every positive-match step-if in a required job carries the disjunct, and
#         every required job's count meets its floor; 1 otherwise.

set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CIYML="$ROOT/.github/workflows/ci.yml"

[ -f "$CIYML" ] || { echo "no ci.yml at $CIYML — nothing to check"; exit 1; }
command -v python3 >/dev/null 2>&1 || { echo "python3 not found (needed to parse the workflow YAML)"; exit 2; }

python3 - "$CIYML" <<'PY'
import sys, re

path = sys.argv[1]
text = open(path, encoding='utf-8').read()
lines = text.splitlines()

# Hardcoded job-template names, not ruleset CONTEXTS: `gates` is one matrix job
# template that expands to multiple required contexts (ruleset 18885875 — derive
# the live counts, never cite one: `gh api repos/MedakaLang/medaka/rulesets/18885875
# --jq '.rules[]|select(.type=="required_status_checks")|.parameters.required_status_checks[].context'`;
# this set has 6 entries) — this list must be kept in sync with
# that ruleset by hand. This gate does NOT verify that sync; it only verifies
# the fail-safe `if:` shape (a positive-match disjunct on every step) for
# whichever job templates it's told about here. A ruleset context renamed,
# added, or removed without a matching edit here goes unnoticed by this gate.
REQUIRED_JOBS = {"gates", "gates-early", "soundness", "compiler-soundness", "seed-health", "inlang", "inlang-shard", "wasm"}

# Known-good floors — see header comment. A job not listed here has floor 0.
FLOORS = {
    "compiler-soundness": 5,
    "inlang": 0,
    "inlang-shard": 2,
    "wasm": 3,
    "seed-health": 0,
    "gates": 0,
    "gates-early": 0,
    "soundness": 0,
}

# A positive match against a `needs.<job>.outputs.<x>` reference: any quoted-literal
# equality (not just 'true' — 'false' is just as unsafe, see header) or a `contains(...)`
# call over the same output.
pos_re = re.compile(r"needs\.([A-Za-z0-9_-]+)\.outputs\.[A-Za-z0-9_]+\s*==\s*'[^']*'"
                     r"|contains\(\s*needs\.([A-Za-z0-9_-]+)\.outputs\.[A-Za-z0-9_]+")

def disjunct_present(if_text, job):
    return re.search(rf"needs\.{re.escape(job)}\.result\s*!=\s*'success'", if_text) is not None

def collapse(s):
    return re.sub(r'\s+', ' ', s).strip()

# ---- YAML-based extraction (primary path) --------------------------------------

class LineLoader(__import__('yaml').SafeLoader):
    pass

def _construct_mapping(loader, node, deep=False):
    import yaml
    mapping = yaml.SafeLoader.construct_mapping(loader, node, deep=deep)
    mapping['__line__'] = node.start_mark.line + 1
    return mapping

LineLoader.add_constructor(
    __import__('yaml').resolver.BaseResolver.DEFAULT_MAPPING_TAG, _construct_mapping)

def yaml_extract():
    import yaml
    doc = yaml.load(text, Loader=LineLoader)
    if not isinstance(doc, dict) or not isinstance(doc.get('jobs'), dict):
        raise ValueError("no top-level `jobs:` mapping found")
    jobs = doc['jobs']
    missing_required = sorted(REQUIRED_JOBS - set(jobs.keys()))
    if missing_required:
        print("FAIL: these required jobs were not found in ci.yml at all (name drift?):")
        for m in missing_required:
            print(f"       {m}")
        sys.exit(1)

    violations = []
    counts = {j: 0 for j in REQUIRED_JOBS}
    for job in sorted(REQUIRED_JOBS):
        jobdef = jobs.get(job) or {}
        steps = jobdef.get('steps') or []
        for step in steps:
            if not isinstance(step, dict) or 'if' not in step:
                continue
            if_text = collapse(str(step['if']))
            lineno = step.get('__line__', jobdef.get('__line__', 0))
            referenced = set(g for pair in pos_re.findall(if_text) for g in pair if g)
            for refjob in referenced:
                counts[job] += 1
                if not disjunct_present(if_text, refjob):
                    violations.append((job, lineno, refjob, if_text))
    return violations, counts, len(jobs), aggregator_problems(jobs) + collector_problems(doc, jobs)

def collector_problems(doc, jobs):
    job = jobs.get('compiler-soundness') or {}
    steps = job.get('steps') or []
    matches = [step for step in steps if isinstance(step, dict)
               and step.get('name') == 'MCP collector privileged behavior']
    if len(matches) != 1:
        return [f"compiler-soundness must have exactly one MCP collector privileged behavior step; found {len(matches)}"]
    step = matches[0]
    problems = []
    if len(steps) < 2 or steps[1] is not step:
        problems.append('compiler-soundness MCP collector step must immediately follow checkout')
    checkout = steps[0] if steps and isinstance(steps[0], dict) else {}
    checkout_with = checkout.get('with') or {}
    if (set(checkout) - {'uses', 'with', '__line__'}
            or checkout.get('uses') != 'actions/checkout@v4'
            or not isinstance(checkout_with, dict)
            or {k: str(v) for k, v in checkout_with.items() if k != '__line__'}
               != {'fetch-depth': '0', 'filter': 'blob:none'}):
        problems.append('compiler-soundness must begin with the pinned checkout configuration')
    command = 'sudo env MEDAKA_MCP_REQUIRE_AUTHORITY=1 sh test/diff_compiler_mcp_collector.sh'
    command_steps = [s for s in steps if isinstance(s, dict) and s.get('run') == command]
    if step.get('run') != command or len(command_steps) != 1:
        problems.append('compiler-soundness must have exactly one strict MCP collector command in the named step')
    extra = set(step) - {'name', 'run', '__line__'}
    if extra:
        problems.append(f'compiler-soundness MCP collector step has unexpected fields: {sorted(extra)}')
    if 'continue-on-error' in job:
        problems.append('compiler-soundness must not set job-level continue-on-error')
    if collapse(str(job.get('if', ''))) != '${{ !cancelled() }}':
        problems.append('compiler-soundness must run unless the workflow is cancelled')
    workflow_env = doc.get('env') or {}
    if not isinstance(workflow_env, dict) or set(workflow_env) - {'ORACLE_OPT', '__line__'}:
        problems.append('workflow environment must not alter collector execution')
    if 'env' in job:
        problems.append('compiler-soundness must not override the collector environment')
    for scope, definition in (('workflow', doc), ('compiler-soundness', job)):
        defaults = definition.get('defaults') or {}
        if not isinstance(defaults, dict) or 'run' in defaults:
            problems.append(f'{scope} must not override run defaults for the MCP collector step')
    return problems

# A required context that only reports another job: it must need that job and run
# on `!cancelled()`.  A plain `needs:` skips it when that job fails, and a skipped
# required context counts as passing.  Each names the expression it reads and the
# one value it passes on: a matrix's result, or the output a step of the job wrote.
AGGREGATORS = {
    "inlang": ("inlang-shard", "needs.inlang-shard.result", "success"),
    "seed-health": ("build", "needs.build.outputs.seed", "pass"),
}

def aggregator_problems(jobs):
    problems = []
    for agg, (matrix, read, value) in sorted(AGGREGATORS.items()):
        jobdef = jobs.get(agg) or {}
        needs = jobdef.get('needs') or []
        if isinstance(needs, str):
            needs = [needs]
        if matrix not in needs:
            problems.append(f"job '{agg}' does not need '{matrix}'")
        if '!cancelled()' not in collapse(str(jobdef.get('if', ''))):
            problems.append(f"job '{agg}' has no `if: ${{{{ !cancelled() }}}}`, so a failed '{matrix}' would skip it")
        runs = ' '.join(collapse(str(st.get('run', ''))) + ' ' + collapse(str(st.get('env', '')))
                        for st in (jobdef.get('steps') or []) if isinstance(st, dict))
        if read not in runs or value not in runs:
            problems.append(f"job '{agg}' never tests {read} against {value}")
    return problems + seed_step_problems(jobs)

# `seed-health` reports the `seed` step of `build`.  That step is the cold bootstrap:
# it must be the script, say `pass` only as its last command, reach the job's `seed`
# output, and run before the job restores a cache or takes an artifact.  The step
# that reads the output must not be skippable by an `if:` of its own, and the
# docs-only pass it grants must also require that `build` succeeded.
def seed_step_problems(jobs):
    problems = []
    build = jobs.get('build') or {}
    outputs = build.get('outputs') or {}
    if collapse(str(outputs.get('seed', ''))) != '${{ steps.seed.outputs.health }}':
        problems.append("job 'build' must publish `seed: ${{ steps.seed.outputs.health }}`")
    steps = [st for st in (build.get('steps') or []) if isinstance(st, dict)]
    seeds = [i for i, st in enumerate(steps) if st.get('id') == 'seed']
    if len(seeds) != 1:
        problems.append(f"job 'build' must have exactly one step with `id: seed` (found {len(seeds)})")
        return problems
    at = seeds[0]
    run = str(steps[at].get('run', ''))
    lines_ = [ln.strip() for ln in run.splitlines() if ln.strip()]
    if 'test/bootstrap_from_seed.sh' not in run:
        problems.append("the `seed` step of 'build' does not run test/bootstrap_from_seed.sh")
    if not lines_ or lines_[-1] != 'echo "health=pass" >> "$GITHUB_OUTPUT"' or run.count('health=') != 1:
        problems.append("the `seed` step of 'build' must write `health=pass` once, as its last command")
    if 'continue-on-error' in steps[at]:
        problems.append("the `seed` step of 'build' must not set continue-on-error")
    for st in steps[:at]:
        uses = str(st.get('uses', ''))
        with_ = st.get('with') or {}
        if ('actions/cache' in uses or 'download-artifact' in uses
                or str(with_.get('build-cache', '')) == 'true'
                or str(with_.get('binary', '')) not in ('', 'None')
                or str(with_.get('package-artifact', '')) == 'consume'):
            problems.append(f"job 'build' restores or downloads before its `seed` step: {st.get('name') or uses}")
    reader = jobs.get('seed-health') or {}
    for st in (reader.get('steps') or []):
        if isinstance(st, dict) and 'if' in st:
            problems.append("a step of 'seed-health' has an `if:`: the job could pass having read nothing")
    reads = ' '.join(collapse(str(st.get('run', ''))) for st in (reader.get('steps') or []) if isinstance(st, dict))
    if '[ "$DOCS_ONLY" = true ] && [ "$BUILD" = success ]' not in reads:
        problems.append("job 'seed-health' must pass a docs-only run only when 'build' succeeded")
    envs = [st.get('env') or {} for st in (reader.get('steps') or []) if isinstance(st, dict)]
    if not any(collapse(str(e.get('SEED', ''))) == '${{ needs.build.outputs.seed }}' for e in envs):
        problems.append("job 'seed-health' must read `SEED: ${{ needs.build.outputs.seed }}`")
    if 'if [ "$SEED" != pass ]; then' not in reads or not reads.rstrip().endswith('exit 1 fi'):
        problems.append("job 'seed-health' must end by failing unless \"$SEED\" is pass")
    return problems

# ---- Regex-based fallback (only if YAML fails to parse) -------------------------
# Conservative fallback discipline: a workflow file we CANNOT parse must never be
# silently treated as "zero sites, PASS" — say so, and fall back to a best-effort
# line scan (fixed 8-space step indent) rather than certifying an empty scan.

def regex_extract():
    job_header_re = re.compile(r'^  ([A-Za-z0-9_-]+):\s*$')
    jobs_idx = None
    for i, ln in enumerate(lines):
        if ln == "jobs:":
            jobs_idx = i
            break
    if jobs_idx is None:
        print("FAIL: no top-level `jobs:` key found in ci.yml — cannot scope job bodies.")
        sys.exit(1)
    headers = []
    for i in range(jobs_idx + 1, len(lines)):
        ln = lines[i]
        if ln and not ln.startswith(' '):
            break
        m = job_header_re.match(ln)
        if m:
            headers.append((m.group(1), i))
    if not headers:
        print("FAIL: found `jobs:` but no job headers under it — cannot scope job bodies.")
        sys.exit(1)
    job_ranges = {}
    for idx, (name, start) in enumerate(headers):
        end = headers[idx + 1][1] if idx + 1 < len(headers) else len(lines)
        job_ranges[name] = (start, end)
    missing_required = sorted(REQUIRED_JOBS - set(job_ranges))
    if missing_required:
        print("FAIL: these required jobs were not found in ci.yml at all (name drift?):")
        for m in missing_required:
            print(f"       {m}")
        sys.exit(1)
    step_if_re = re.compile(r'^        if:\s*(.*)$')
    violations = []
    counts = {j: 0 for j in REQUIRED_JOBS}
    for job in sorted(REQUIRED_JOBS):
        start, end = job_ranges[job]
        for i in range(start, end):
            ln = lines[i]
            m = step_if_re.match(ln)
            if not m:
                continue
            if_text = m.group(1)
            referenced = set(g for pair in pos_re.findall(if_text) for g in pair if g)
            for refjob in referenced:
                counts[job] += 1
                if not disjunct_present(if_text, refjob):
                    violations.append((job, i + 1, refjob, ln.strip()))
    print("WARN: aggregator shape (AGGREGATORS) is checked on the YAML path only.")
    return violations, counts, len(job_ranges), ["cannot verify the compiler-soundness MCP collector step without YAML parsing"]

try:
    import yaml  # noqa: F401
    violations, counts, njobs, agg_problems = yaml_extract()
    mode = "YAML"
except Exception as e:
    print(f"WARN: could not parse {path} as YAML ({e}); falling back to a raw-line regex")
    print("      scan (fixed 8-space step indent) — refusing to silently treat this as")
    print("      zero sites. Re-derive why the YAML parse failed before trusting this run.")
    violations, counts, njobs, agg_problems = regex_extract()
    mode = "regex-fallback"

checked_positive = sum(counts.values())

floor_violations = []
for job in sorted(REQUIRED_JOBS):
    floor = FLOORS.get(job, 0)
    if counts.get(job, 0) < floor:
        floor_violations.append((job, counts.get(job, 0), floor))

failed = False

if violations:
    failed = True
    print(f"FAIL: {len(violations)} step-if(s) in a required job have a positive")
    print("      needs.<job>.outputs.X match with NO needs.<job>.result != 'success'")
    print("      disjunct — these go green-by-skip if the upstream job fails outright:")
    for job, lineno, refjob, text in violations:
        print(f"       {path}:{lineno} (job '{job}', references '{refjob}'): {text}")

if floor_violations:
    failed = True
    print(f"FAIL: {len(floor_violations)} required job(s) fell BELOW their known-good")
    print("      positive-match floor — fewer guarded sites than are known to exist means")
    print("      either the parser broke or a guard was silently removed:")
    for job, found, floor in floor_violations:
        print(f"       job '{job}': found {found}, floor {floor}")

if agg_problems:
    failed = True
    print(f"FAIL: {len(agg_problems)} required-job problem(s) — required coverage could read green:")
    for p in agg_problems:
        print(f"       {p}")

if failed:
    sys.exit(1)

print(f"PASS: {checked_positive} positive-match step-if(s) across {len(REQUIRED_JOBS)} "
      f"required jobs ({', '.join(sorted(REQUIRED_JOBS))}) all carry the fail-safe disjunct "
      f"(extraction: {mode}; per-job floors held).")
sys.exit(0)
PY
