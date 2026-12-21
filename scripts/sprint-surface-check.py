#!/usr/bin/env python3
"""Check that the stdlib inventory diff between two revisions is exactly the surface SURFACE.md
approves.

usage: sprint-surface-check.py <base> <head> <SURFACE.md>
       sprint-surface-check.py --self-test

<base> and <head> are git revisions (read as <rev>:docs/stdlib/inventory.json from the current
directory's repository) or paths to an inventory.json file.

A SURFACE.md row is a backticked span on one line whose text starts with `{` or `[` (spaces or
tabs allowed just inside the ticks) and mentions "module", "name" or "signature". It is parsed as
JSON, whatever its spacing or key order. It may be one object or a JSON list of objects, and every
object must have "module", "name" and "signature". A candidate span that does not parse, a list
item that is not an object, an object missing one of the three keys, and two rows for one
(module, name) are unreadable input (exit 2), as is an inventory with two entries for one
(module, name). A span that mentions none of the three keys (prose such as `{ r | f = v }`) is
ignored. A row whose (module, name) already exists at the base is an expected CHANGE to that
signature; any other row is an expected ADDITION.

Exit codes:
  0  EXACT: every added and changed row is a SURFACE.md row with its exact signature, every
     SURFACE.md row is added or changed as stated, and nothing was removed.
  1  discrepancies: one line per discrepancy, then "verdict: N DISCREPANCIES".
  2  usage, or an input that cannot be read or parsed (a revision with no inventory.json, a
     missing file, bad JSON, a SURFACE.md with no rows or a row rejected by the rule above, a
     duplicated key). Prints the usage line and a one-line reason on stderr.

--self-test builds one in-memory base/head inventory pair and SURFACE text per case, checks each
case's verdict line (or, for exit 2, the reason) and exit code, prints one line per case, and
exits 0 only when every case passes.
"""
import json
import os
import re
import subprocess
import sys

USAGE = "usage: sprint-surface-check.py <base> <head> <SURFACE.md> | --self-test"


class Unreadable(Exception):
    pass


def first_line(text):
    text = (text or "").strip()
    return text.splitlines()[0] if text else "no output"


def index(text, where):
    try:
        data = json.loads(text)
        rows = data if isinstance(data, list) else data.get("entries", data)
        out = {}
        for r in rows:
            if r.get("kind") == "method":
                continue  # its interface's row already holds its signature
            key = (r.get("module"), r.get("name"))
            if key in out:
                raise Unreadable(f"{where} has two entries for {key[0]}.{key[1]}")
            out[key] = r.get("signature", r.get("sig", ""))
        return out
    except (ValueError, AttributeError, TypeError) as e:
        raise Unreadable(f"{where} is not an inventory: {e}")


def inv(rev):
    if os.path.isfile(rev):
        try:
            text = open(rev).read()
        except OSError as e:
            raise Unreadable(f"cannot read {rev}: {e.strerror}")
        return index(text, rev)
    try:
        p = subprocess.run(["git", "show", f"{rev}:docs/stdlib/inventory.json"],
                           capture_output=True, text=True)
    except OSError as e:
        raise Unreadable(f"cannot run git: {e.strerror}")
    if p.returncode != 0:
        raise Unreadable(f"{rev}:docs/stdlib/inventory.json: {first_line(p.stderr)}")
    return index(p.stdout, f"{rev}:docs/stdlib/inventory.json")


ROW_SPAN = re.compile(r"`[ \t]*([\[{][^`\n]*[\]}])[ \t]*`")
ROW_KEYS = ("module", "name", "signature")


def parse_surface(text, where):
    want = {}
    for m in ROW_SPAN.finditer(text):
        span = m.group(1)
        if not any(f'"{k}"' in span for k in ROW_KEYS):
            continue
        try:
            rows = json.loads(span)
        except ValueError as e:
            raise Unreadable(f"{where}: unparseable SURFACE row {span}: {e}")
        for r in (rows if isinstance(rows, list) else [rows]):
            if not isinstance(r, dict):
                raise Unreadable(f"{where}: SURFACE row is not an object: {span}")
            for k in ROW_KEYS:
                if k not in r:
                    raise Unreadable(f"{where}: SURFACE row lacks \"{k}\": {span}")
            key = (r["module"], r["name"])
            if key in want:
                raise Unreadable(f"{where}: two SURFACE rows for {key[0]}.{key[1]}")
            want[key] = r["signature"]
    if not want:
        raise Unreadable(f"{where}: no SURFACE rows")
    return want


def surface_rows(path):
    try:
        text = open(path).read()
    except OSError as e:
        raise Unreadable(f"cannot read {path}: {e.strerror}")
    return parse_surface(text, path)


def compare(a, b, want, say):
    want_add = {k: v for k, v in want.items() if k not in a}
    want_chg = {k: v for k, v in want.items() if k in a}
    added = {k: b[k] for k in set(b) - set(a)}
    changed = {k: b[k] for k in set(a) & set(b) if a[k] != b[k]}
    removed = sorted(set(a) - set(b))

    bad = 0
    say(f"SURFACE.md rows: {len(want)} ({len(want_add)} to add, {len(want_chg)} to change); "
        f"inventory rows added: {len(added)}, changed: {len(changed)}, removed: {len(removed)}")
    for k, v in sorted(want_add.items()):
        if k not in added:
            bad += 1; say("MISSING   ", f"{k[0]}.{k[1]}")
        elif added[k] != v:
            bad += 1; say("DIFFERS   ", f"{k[0]}.{k[1]}", "\n   want:", v, "\n   got :", added[k])
    for k, v in sorted(want_chg.items()):
        if k not in changed:
            bad += 1; say("UNCHANGED ", f"{k[0]}.{k[1]}", "::", b.get(k))
        elif changed[k] != v:
            bad += 1; say("DIFFERS   ", f"{k[0]}.{k[1]}", "\n   want:", v, "\n   got :", changed[k])
    for k in sorted(set(added) - set(want_add)):
        bad += 1; say("UNAPPROVED", f"{k[0]}.{k[1]}", "::", added[k])
    for k in sorted(set(changed) - set(want_chg)):
        bad += 1; say("CHANGED   ", f"{k[0]}.{k[1]}", "::", a[k], "=>", b[k])
    for k in removed:
        bad += 1; say("REMOVED   ", f"{k[0]}.{k[1]}")
    say("verdict:", "EXACT" if bad == 0 else f"{bad} DISCREPANCIES")
    return bad


def row(name, sig):
    return {"module": "sample", "name": name, "signature": sig}


def surface_text(*rows):
    return "\n".join("`" + json.dumps(r) + "`" for r in rows)


# PAD is an approved addition in every case that needs a non-empty SURFACE.md; it is never in a base,
# so it cannot be counted as an expected change.
PAD = row("pad", "Int")

# (label, base rows, head rows, SURFACE rows, expected exit, expected verdict line, expected tag)
CASES = [
    ("ADDED as expected", [], [PAD, row("added", "Int -> Int")],
     [PAD, row("added", "Int -> Int")], 0, "verdict: EXACT", None),
    ("CHANGED as expected", [row("changed", "Int -> Int")], [PAD, row("changed", "Int -> Bool")],
     [PAD, row("changed", "Int -> Bool")], 0, "verdict: EXACT", None),
    ("MISSING", [], [PAD], [PAD, row("missing", "Int")], 1, "verdict: 1 DISCREPANCIES", "MISSING"),
    ("DIFFERS", [], [PAD, row("differs", "Int")], [PAD, row("differs", "Bool")],
     1, "verdict: 1 DISCREPANCIES", "DIFFERS"),
    ("UNCHANGED", [row("unchanged", "Int")], [PAD, row("unchanged", "Int")],
     [PAD, row("unchanged", "Int")], 1, "verdict: 1 DISCREPANCIES", "UNCHANGED"),
    ("UNAPPROVED", [], [PAD, row("unapproved", "Int")], [PAD],
     1, "verdict: 1 DISCREPANCIES", "UNAPPROVED"),
    ("CHANGED unapproved", [row("changed", "Int")], [PAD, row("changed", "Bool")], [PAD],
     1, "verdict: 1 DISCREPANCIES", "CHANGED"),
    ("REMOVED", [row("removed", "Int")], [PAD], [PAD], 1, "verdict: 1 DISCREPANCIES", "REMOVED"),
    # SURFACE rows given as a string are the raw SURFACE.md text; for exit 2 the expected
    # verdict is a substring of the reason.
    ("compact row", [], [PAD, row("compact", "Int")],
     '`{"module":"sample","name":"pad","signature":"Int"}`\n'
     '`{"module":"sample","name":"compact","signature":"Int"}`', 0, "verdict: EXACT", None),
    ("reordered keys", [], [PAD, row("reordered", "Int")],
     '`{"name": "pad", "signature": "Int", "module": "sample"}`\n'
     '`{"signature": "Int", "name": "reordered", "module": "sample"}`', 0, "verdict: EXACT", None),
    ("mixed spellings", [], [PAD],
     surface_text(PAD) + '\n`{"module":"sample","name":"m1","signature":"Int"}`'
     '\n`{"name": "m2", "module": "sample", "signature": "Int"}`',
     1, "verdict: 2 DISCREPANCIES", "MISSING"),
    ("unparseable row", [], [PAD], surface_text(PAD) + '\n`{"module": "sample", "name": "x",}`',
     2, "unparseable SURFACE row", None),
    ("row lacks a key", [], [PAD], surface_text(PAD) + '\n`{"module": "sample", "name": "x"}`',
     2, 'lacks "signature"', None),
    ("duplicate row", [], [PAD], surface_text(PAD, PAD),
     2, "two SURFACE rows for sample.pad", None),
    ("duplicate inventory key", [], [PAD, PAD], [PAD],
     2, "two entries for sample.pad", None),
    ("row with no module key", [], [PAD],
     surface_text(PAD) + '\n`{"name": "nomod", "signature": "Int"}`',
     2, 'lacks "module"', None),
    ("misspelled key", [], [PAD],
     surface_text(PAD) + '\n`{"mod": "sample", "name": "misspelled", "signature": "Int"}`',
     2, 'lacks "module"', None),
    ("array-wrapped row", [], [PAD],
     surface_text(PAD) + '\n`[{"module": "sample", "name": "arr", "signature": "Int"}]`',
     1, "verdict: 1 DISCREPANCIES", "MISSING"),
    ("leading space inside ticks", [], [PAD],
     surface_text(PAD) + '\n` {"module": "sample", "name": "lead", "signature": "Int"}`',
     1, "verdict: 1 DISCREPANCIES", "MISSING"),
    ("stray backtick before a row", [], [PAD],
     surface_text(PAD) + '\na stray ` tick then `{"module": "sample", "name": "stray", "signature": "Int"}` row',
     1, "verdict: 1 DISCREPANCIES", "MISSING"),
    ("prose code spans ignored", [], [PAD, row("prose", "Int")],
     surface_text(PAD) + '\nUse `{ r | f = v }` and `[1, 2, 3]` freely.\n'
     '`{"module": "sample", "name": "prose", "signature": "Int"}`',
     0, "verdict: EXACT", None),
]


def run_case(case):
    label, base_rows, head_rows, surf_rows, exp_exit, exp_verdict, exp_tag = case
    lines = []
    try:
        a = index(json.dumps(base_rows), f"{label} base")
        b = index(json.dumps(head_rows), f"{label} head")
        text = surf_rows if isinstance(surf_rows, str) else surface_text(*surf_rows)
        want = parse_surface(text, f"{label} SURFACE")
    except Unreadable as e:
        ok = exp_exit == 2 and exp_verdict in str(e)
        return ok, f"{'ok  ' if ok else 'FAIL'} {label}: exit 2, {first_line(str(e))}"
    bad = compare(a, b, want, lambda *args: lines.append(" ".join(str(x) for x in args)))
    rc = 0 if bad == 0 else 1
    ok = rc == exp_exit and lines[-1] == exp_verdict
    if exp_tag is not None:
        ok = ok and any(line.startswith(exp_tag + " ") for line in lines)
    detail = f"exit {rc}, {lines[-1]}"
    if exp_tag is not None:
        detail += f", {exp_tag} line {'present' if any(line.startswith(exp_tag + ' ') for line in lines) else 'absent'}"
    return ok, f"{'ok  ' if ok else 'FAIL'} {label}: {detail}"


def self_test(cases=None):
    results = [run_case(c) for c in (CASES if cases is None else cases)]
    for _, line in results:
        print(line)
    return 0 if all(ok for ok, _ in results) else 1


def main(argv):
    if argv[1:] == ["--self-test"]:
        return self_test()
    if len(argv) != 4:
        print(USAGE, file=sys.stderr)
        return 2
    base, head, surface = argv[1:]
    try:
        want = surface_rows(surface)
        a = inv(base)
        b = inv(head)
    except Unreadable as e:
        print(USAGE, file=sys.stderr)
        print(f"sprint-surface-check: {e}", file=sys.stderr)
        return 2
    bad = compare(a, b, want, print)
    return 0 if bad == 0 else 1


if __name__ == "__main__":
    sys.exit(main(sys.argv))
