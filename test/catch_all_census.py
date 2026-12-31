#!/usr/bin/env python3
"""Catch-all clause census over the typechecker (`compiler/types/typecheck.mdk` and its `tc_*.mdk` layer modules, `compiler/types/repr.mdk`, `compiler/types/chain_key.mdk` and `compiler/types/evidence_coverage.mdk`, #2551).

Enumerates every top-level multi-clause function whose clauses dispatch on an
`Expr` or `Decl` constructor at some parameter position while the FINAL clause
is a catch-all (`_` or a bare variable) at that position, and the constructors
named at that position do not cover the whole sum.  Such a clause silently
absorbs any constructor added to the sum later ([T-GLOBAL-TABLE]).

Not a lint rule: `medaka lint` has no type environment, so "the parameter is
`Expr`-typed" is not expressible there.  This script derives the constructor
sets from `compiler/frontend/ast.mdk` and the clause heads from the source
text; the gate around it (`test/diff_compiler_catch_all_census_test.mdk`) compares
the site list against the committed ledger.

Output: one line per site, `<function>\t<sum>\t<named>/<total>`, sorted.  A
site that is exhaustive with a belt-and-braces `_` clause is not reported.
Exits 3 (MISSING) when it cannot find its subject — never reports an empty
list for a broken query.

A second, independent derivation lives in this file too: `--decl-runners`
emits `<ctor>\t<runner>` for every `Decl` constructor in `ast.mdk`, against
DECL_RUNNERS below.  The constructor SET is machine-derived (`ctor_set`); the
RUNNER a constructor maps to is not derivable from source and is hand-authored
in DECL_RUNNERS.  A constructor absent from DECL_RUNNERS emits the literal
placeholder `TODO` instead of failing outright, so the ledger still lists
every constructor — but `test/diff_compiler_catch_all_census_test.mdk` refuses to
pass while any row holds that placeholder, so `--update` can never launder a
newly added constructor to green on its own.
"""
import re
import sys

ROOT = sys.argv[1] if len(sys.argv) > 1 else "."
AST = f"{ROOT}/compiler/frontend/ast.mdk"
SRCS = [
    f"{ROOT}/compiler/types/typecheck.mdk",
    f"{ROOT}/compiler/types/tc_mono.mdk",
    f"{ROOT}/compiler/types/tc_state.mdk",
    f"{ROOT}/compiler/types/tc_env.mdk",
    f"{ROOT}/compiler/types/tc_param_kinds.mdk",
    f"{ROOT}/compiler/types/tc_class_env.mdk",
    f"{ROOT}/compiler/types/tc_impl_env.mdk",
    f"{ROOT}/compiler/types/tc_malformed_heads.mdk",
    f"{ROOT}/compiler/types/tc_method_env.mdk",
    f"{ROOT}/compiler/types/tc_term_env.mdk",
    f"{ROOT}/compiler/types/tc_diag_text.mdk",
    f"{ROOT}/compiler/types/tc_diag.mdk",
    f"{ROOT}/compiler/types/tc_scope.mdk",
    f"{ROOT}/compiler/types/tc_vars.mdk",
    f"{ROOT}/compiler/types/tc_recording.mdk",
    f"{ROOT}/compiler/types/tc_whole_labels.mdk",
    f"{ROOT}/compiler/types/tc_authority_report.mdk",
    f"{ROOT}/compiler/types/tc_mismatch.mdk",
    f"{ROOT}/compiler/types/tc_slot_variance.mdk",
    f"{ROOT}/compiler/types/tc_unify_authority.mdk",
    f"{ROOT}/compiler/types/tc_unify_rows.mdk",
    f"{ROOT}/compiler/types/tc_unify.mdk",
    f"{ROOT}/compiler/types/tc_joins.mdk",
    f"{ROOT}/compiler/types/tc_unify_into.mdk",
    f"{ROOT}/compiler/types/tc_deferred.mdk",
    f"{ROOT}/compiler/types/tc_scheme.mdk",
    f"{ROOT}/compiler/types/tc_decls_variance.mdk",
    f"{ROOT}/compiler/types/tc_decls_alias.mdk",
    f"{ROOT}/compiler/types/tc_decls_kinds.mdk",
    f"{ROOT}/compiler/types/tc_decls_types.mdk",
    f"{ROOT}/compiler/types/tc_decls.mdk",
    f"{ROOT}/compiler/types/tc_foreign.mdk",
    f"{ROOT}/compiler/types/tc_solve_givens.mdk",
    f"{ROOT}/compiler/types/tc_solve_entail.mdk",
    f"{ROOT}/compiler/types/tc_solve.mdk",
    f"{ROOT}/compiler/types/tc_goal_preds.mdk",
    f"{ROOT}/compiler/types/tc_residual.mdk",
    f"{ROOT}/compiler/types/tc_ambiguity.mdk",
    f"{ROOT}/compiler/types/tc_num_default.mdk",
    f"{ROOT}/compiler/types/tc_undetermined.mdk",
    f"{ROOT}/compiler/types/tc_written_context.mdk",
    f"{ROOT}/compiler/types/tc_solve_check.mdk",
    f"{ROOT}/compiler/types/tc_shadow.mdk",
    f"{ROOT}/compiler/types/tc_grants.mdk",
    f"{ROOT}/compiler/types/tc_carried.mdk",
    f"{ROOT}/compiler/types/tc_effects.mdk",
    f"{ROOT}/compiler/types/tc_occurrence.mdk",
    f"{ROOT}/compiler/types/tc_mark.mdk",
    f"{ROOT}/compiler/types/tc_groups.mdk",
    f"{ROOT}/compiler/types/tc_pat.mdk",
    f"{ROOT}/compiler/types/tc_infer_records.mdk",
    f"{ROOT}/compiler/types/tc_expr_shape.mdk",
    f"{ROOT}/compiler/types/tc_match_checks.mdk",
    f"{ROOT}/compiler/types/tc_literal_ranges.mdk",
    f"{ROOT}/compiler/types/tc_discard.mdk",
    f"{ROOT}/compiler/types/tc_value_slots.mdk",
    f"{ROOT}/compiler/types/tc_application.mdk",
    f"{ROOT}/compiler/types/tc_operators.mdk",
    f"{ROOT}/compiler/types/tc_infer_names.mdk",
    f"{ROOT}/compiler/types/tc_signatures.mdk",
    f"{ROOT}/compiler/types/tc_local_binding.mdk",
    f"{ROOT}/compiler/types/tc_infer.mdk",
    f"{ROOT}/compiler/types/tc_elab.mdk",
    f"{ROOT}/compiler/types/tc_global.mdk",
    f"{ROOT}/compiler/types/tc_stamp.mdk",
    f"{ROOT}/compiler/types/tc_imports.mdk",
    f"{ROOT}/compiler/types/tc_module.mdk",
    f"{ROOT}/compiler/types/repr.mdk",
    f"{ROOT}/compiler/types/chain_key.mdk",
    f"{ROOT}/compiler/types/evidence_coverage.mdk",
]
SUMS = ("Expr", "Decl")

# Which verb/runner executes a `Decl` constructor's body, or why it has none
# to execute.  Hand-authored — a machine cannot tell "runs at runtime" from
# "compile-time only" by reading source shape alone.  A constructor missing
# here gets the `TODO` placeholder (see module docstring).
DECL_RUNNERS = {
    "DTypeSig": "compile-time-only: signature consumed by typecheck, no body",
    "DExtern": "medaka run / medaka build: binds a name to a primitive with no Medaka body of its own — the interpreter supplies it from eval.mdk's extern table, the native backend from runtime/medaka_rt.c",
    "DFunDef": "medaka run / medaka build: eval.mdk installGroups evaluates the body; llvm_emit.mdk emits it",
    "DData": "compile-time-only: registers a type + constructors for typecheck/eval, no body of its own",
    "DUse": "compile-time-only: import resolved by driver/loader.mdk and frontend/resolve.mdk",
    "DEffect": "compile-time-only: registers an effect domain for typecheck (typecheck.mdk populateGo)",
    "DProp": "medaka test: compiler/tools/prop_runner.mdk",
    "DTest": "medaka test: compiler/tools/test_runner.mdk via tools/test_cmd.mdk",
    "DInterface": "medaka run / medaka build: a default method body IS code. eval.mdk declImplEntries installs it as a dispatch entry and core_ir_lower.mdk lowerDefault lowers it to CImplDefault. desugar.mdk fillImplDefaults specializes same-module impls only, so the cross-module fallback runs this body directly",
    "DImpl": "medaka run / medaka build: eval.mdk installs impl methods into dispatch; llvm_emit.mdk emits them",
    "DTypeAlias": "compile-time-only: type-level alias consumed by typecheck, erased before eval/backend",
    "DNewtype": "compile-time-only: registers a wrapper type + constructor for typecheck/eval, no body of its own",
    "DLetGroup": "medaka run / medaka build: eval.mdk installGroups evaluates each binding, same as DFunDef",
    "DAttrib": "compile-time-only in itself: a wrapper carrying no body. Consumers that dispatch on it unwrap to the inner decl and use ITS runner; the sibling catch-all census is what keeps that unwrapping honest",
}


def ctor_set(text, sum_name):
    m = re.search(r"^public export data %s =\n(.*?)(?=^\S)" % sum_name, text, re.S | re.M)
    if not m:
        return set()
    ctors = set()
    for line in m.group(1).split("\n"):
        mm = re.match(r"\s*\|\s*([A-Z][A-Za-z0-9_]*)", line)
        if mm:
            ctors.add(mm.group(1))
    return ctors


def split_top(s):
    """Split a clause's parameter text on top-level whitespace."""
    out, depth, cur = [], 0, ""
    for ch in s:
        if ch in "([{":
            depth += 1
        elif ch in ")]}":
            depth -= 1
        if ch.isspace() and depth == 0:
            if cur:
                out.append(cur)
            cur = ""
        else:
            cur += ch
    if cur:
        out.append(cur)
    return out


def split_tuple(s):
    """Top-level components of a parenthesized tuple pattern, or None."""
    if not (s.startswith("(") and s.endswith(")")):
        return None
    inner = s[1:-1]
    out, depth, cur = [], 0, ""
    for ch in inner:
        if ch in "([{":
            depth += 1
        elif ch in ")]}":
            depth -= 1
        if ch == "," and depth == 0:
            out.append(cur.strip())
            cur = ""
        else:
            cur += ch
    out.append(cur.strip())
    return out if len(out) > 1 else None


def head_of(pat):
    """The constructor head of a pattern (through `x@(...)` and parens), or
    "_" for a wildcard/variable, or None for anything else (literals, lists)."""
    p = pat.strip()
    if "@" in p and not p.startswith("("):
        p = p.split("@", 1)[1]
    while p.startswith("(") and p.endswith(")") and split_tuple(p) is None:
        p = p[1:-1].strip()
    if p == "_" or re.fullmatch(r"[a-z_][A-Za-z0-9_']*", p):
        return "_"
    m = re.match(r"([A-Z][A-Za-z0-9_]*)", p)
    return m.group(1) if m else None


def clause_positions(params):
    """Flatten parameters into positions: (index-path, head)."""
    positions = []
    for i, prm in enumerate(params):
        tup = split_tuple(prm)
        if tup:
            for j, comp in enumerate(tup):
                positions.append(((i, j), head_of(comp)))
        else:
            positions.append(((i,), head_of(prm)))
    return positions


def decl_runner_lines(ast_text):
    """`<ctor>\t<runner>` for every `Decl` constructor, sorted.  A constructor
    absent from DECL_RUNNERS emits the `TODO` placeholder rather than being
    dropped, so the ledger still lists every constructor the sum declares."""
    ctors = ctor_set(ast_text, "Decl")
    return [f"{c}\t{DECL_RUNNERS.get(c, 'TODO')}" for c in sorted(ctors)]


def main():
    try:
        ast = open(AST).read()
    except OSError as e:
        print(f"MISSING: {e}", file=sys.stderr)
        return 3

    if len(sys.argv) > 2 and sys.argv[2] == "--decl-runners":
        lines = decl_runner_lines(ast)
        if len(lines) < 2:
            print(f"MISSING: could not derive the Decl constructor set from {AST}", file=sys.stderr)
            return 3
        for line in lines:
            print(line)
        return 0

    try:
        src = "\n".join(open(p).read() for p in SRCS)
    except OSError as e:
        print(f"MISSING: {e}", file=sys.stderr)
        return 3
    ctors = {s: ctor_set(ast, s) for s in SUMS}
    if any(len(c) < 2 for c in ctors.values()):
        print(f"MISSING: could not derive constructor sets from {AST}", file=sys.stderr)
        return 3
    ctor_owner = {}
    for s, cs in ctors.items():
        for c in cs:
            ctor_owner[c] = s

    # Top-level clause groups: consecutive lines `name <params> =` or `name <params>`
    # followed by guard lines, at column 0, same name.
    clause_re = re.compile(r"^([a-z_][A-Za-z0-9_']*)((?:\s+\S.*?)?)\s*(?:=(?!=)|$)")
    groups = {}
    order = []
    prev = None
    for line in src.split("\n"):
        if not line or line[0].isspace() or line.startswith("--"):
            continue
        m = clause_re.match(line)
        if not m or " : " in line.split("=")[0] and not m.group(2).strip().startswith("("):
            # a signature `name : T` — never a clause
            if re.match(r"^[a-z_][A-Za-z0-9_']*\s*:", line):
                prev = None
            continue
        if re.match(r"^[a-z_][A-Za-z0-9_']*\s*:", line):
            prev = None
            continue
        name = m.group(1)
        params = split_top(m.group(2).strip()) if m.group(2).strip() else []
        if name != prev:
            order.append((name, len(order)))
            groups.setdefault(name, []).append([])
        groups[name][-1].append(params)
        prev = name

    if not groups:
        print(f"MISSING: no clause groups found in {SRCS}", file=sys.stderr)
        return 3

    sites = []
    for name, occurrences in groups.items():
        for clauses in occurrences:
            if len(clauses) < 2:
                continue
            per_pos = {}
            for ci, params in enumerate(clauses):
                for pos, head in clause_positions(params):
                    per_pos.setdefault(pos, []).append((ci, head))
            last = len(clauses) - 1
            for pos, heads in per_pos.items():
                named = {h for _, h in heads if h and h != "_"}
                owners = {ctor_owner[c] for c in named if c in ctor_owner}
                if len(owners) != 1:
                    continue
                (sum_name,) = owners
                total = ctors[sum_name]
                named_in = named & total
                if not named_in:
                    continue
                last_heads = [h for ci, h in heads if ci == last]
                if not last_heads or last_heads[-1] != "_":
                    continue
                if named_in == total:
                    continue  # exhaustive plus belt-and-braces
                sites.append((name, sum_name, len(named_in), len(total)))
                break  # one row per function

    if not sites:
        print("MISSING: query matched zero sites (expected dozens)", file=sys.stderr)
        return 3
    for name, sum_name, k, n in sorted(set(sites)):
        print(f"{name}\t{sum_name}\t{k}/{n}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
