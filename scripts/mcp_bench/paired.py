"""The leading tables of evaluate.py's report: time and tokens by arm, and paired differences.

A row is one run as `evaluate.py report` holds it. An arm's figure for a task is the
median over its runs. A difference is taken between two arms on the same task, so that
what a busy box or a hard task does to both cancels.
"""
import itertools
import statistics

# What a result without these fields was run with: the model the harness fixed then, and
# every tool description in every request, because `--tools` left out ToolSearch.
UNRECORDED = {"model": "claude-sonnet-5-6", "tool_search": "false"}


def _uncached(row):
    parts = [row["input_tokens"], row["cache_write_tokens"]]
    return None if None in parts else sum(parts)


# Column heading, value of one run, scale, digits.
METRICS = (
    ("wall s", lambda r: r["wall_seconds"], 1, 0),
    ("uncached input k", _uncached, 1000, 1),
    ("cache read k", lambda r: r["cache_read_tokens"], 1000, 0),
    ("output k", lambda r: r["output_tokens"], 1000, 1),
)


def settings(row):
    """(model, tool search) of a run."""
    return tuple(row.get(key) or value for key, value in UNRECORDED.items())


def by_settings(rows):
    """Runs that may be compared with one another, by (model, tool search)."""
    groups = {}
    for row in rows:
        groups.setdefault(settings(row), []).append(row)
    return dict(sorted(groups.items()))


def medians(rows):
    """{(task, arm): the median of each metric, None where no run has it}."""
    cells = {}
    for row in rows:
        cells.setdefault((row["task"], row["arm"]), []).append(row)

    def median(values):
        known = [v for v in values if v is not None]
        return statistics.median(known) if known else None

    return {key: [median(value(r) for r in some) for _, value, _, _ in METRICS] for key, some in cells.items()}


def paired(cells, tasks, base, other, metric):
    """Compares `other` with `base` on the tasks both ran: (median of the differences
    other - base, tasks where other is lower, where base is lower, tasks compared)."""
    differences = []
    for task in tasks:
        a, b = (cells.get((task, arm), [None] * len(METRICS))[metric] for arm in (base, other))
        if a is not None and b is not None:
            differences.append(b - a)
    if not differences:
        return None, 0, 0, 0
    return (statistics.median(differences), sum(d < 0 for d in differences),
            sum(d > 0 for d in differences), len(differences))


def typical(cells, tasks, arm, metric):
    """The median over tasks of an arm's per-task medians."""
    values = [cells[task, arm][metric] for task in tasks if (task, arm) in cells and cells[task, arm][metric] is not None]
    return statistics.median(values) if values else None


def lines(rows, suites, arms):
    """The leading tables, for runs of one model and tool search setting. `suites` maps a
    set's name to its task ids; `arms` gives the order of the arms."""
    cells = medians(rows)
    arms = [arm for arm in arms if any(r["arm"] == arm for r in rows)]
    ran = {name: [t for t in tasks if any((t, arm) in cells for arm in arms)] for name, tasks in suites.items()}
    ran = {name: tasks for name, tasks in ran.items() if tasks}
    everything = [task for tasks in ran.values() for task in tasks]
    if len(ran) > 1:
        ran["all sets"] = everything

    def shown(value, metric, sign=""):
        _, _, scale, digits = METRICS[metric]
        return "-" if value is None else f"{value / scale:{sign}.{digits}f}"

    heading = " | ".join(name for name, _, _, _ in METRICS)
    empty = " --- |" * len(METRICS)
    out = [f"| task or set, arm | correct | stopped | {heading} |", "| --- | --- | --- |" + empty]

    def line(label, some, values):
        out.append(f"| {label} | {sum(r['correct'] is True for r in some)}/{len(some)} | "
                   f"{sum(r['ended'] != 'success' for r in some)} | {' | '.join(values)} |")

    for task in everything:
        for arm in arms:
            some = [r for r in rows if r["task"] == task and r["arm"] == arm]
            if some:
                line(f"{task}, {arm}", some, [shown(v, i) for i, v in enumerate(cells[task, arm])])
    for name, tasks in ran.items():
        # A set's figures are over the tasks that every arm ran.
        shared = [t for t in tasks if all((t, arm) in cells for arm in arms)]
        for arm in arms:
            some = [r for r in rows if r["task"] in shared and r["arm"] == arm]
            if some:
                line(f"{name} ({len(shared)} tasks), {arm}", some,
                     [shown(typical(cells, shared, arm, i), i) for i in range(len(METRICS))])
    out += ["", "Paired by task: median of (second arm - first), then tasks where the second is lower : "
            "where the first is.", "", f"| set, second - first | tasks | {heading} |", "| --- | --- |" + empty]
    for name, tasks in ran.items():
        for base, other in itertools.combinations(arms, 2):
            found = [paired(cells, tasks, base, other, i) for i in range(len(METRICS))]
            if not any(n for _, _, _, n in found):
                continue
            values = [f"{shown(d, i, '+')} ({won}:{lost})" for i, (d, won, lost, _) in enumerate(found)]
            out.append(f"| {name}, {other} - {base} | {max(n for _, _, _, n in found)} | {' | '.join(values)} |")
    return out
