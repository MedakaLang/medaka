# Performance reports

**Status:** LIVE filing guide for completed measurements.

Each investigation owns a new directory containing `REPORT.md` and its evidence.
Independent agents can file reports from the same base without editing a shared
log or allocating a shared sequence number. Wins, rejected attempts and
inconclusive measurements all belong here; follow-up work belongs in issues.

## File a report

From the repository root, replace `parser-end-offsets` with a short topic:

```sh
report_dir=$(mktemp -d "$PWD/archive/perf/$(date -u +%F)-parser-end-offsets.XXXXXX")
cp archive/perf/TEMPLATE.md "$report_dir/REPORT.md"
```

The UTC date makes reports sortable. `mktemp` creates the directory exclusively;
its suffix keeps two agents studying the same topic on the same day independent.
Keep the allocated name when committing the report.

Fill the [template](TEMPLATE.md) with the conclusion, pinned sources, workload,
commands, controls, results and limits of the claim. Keep small reproducers and
raw measurements beside the report, or link existing checked-in evidence. Label
machine-local scratch paths explicitly; they are not durable reproduction inputs.
For backend measurements, follow the
[emitter benchmarking procedure](../../.claude/skills/benchmark-emitter/SKILL.md).

A normal filing changes only its new directory. The guide, template, historical
log and generated docs index need no per-report edits. A correction updates the
affected report; an independent remeasurement gets its own directory and links
the earlier report. Keep earlier measurements pinned to the source they measured.

## Find reports

Browse [this directory](.) or list reports newest first:

```sh
rg --files archive/perf -g REPORT.md | LC_ALL=C sort -r
```

Search new reports and the [historical log](../../compiler/PERF-RESULTS.md):

```sh
rg -n -g '*.md' 'allocation|exhaust|typecheck' archive/perf compiler/PERF-RESULTS.md
```

The generated docs index reaches this guide through the historical log and
[archive layout](../README.md); individual reports are discovered from the tree.
This keeps a new report from changing a shared generated index.
