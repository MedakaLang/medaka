#!/usr/bin/env python3
"""UserPromptSubmit hook: nudge skill triage on roadmap/Phase and stdlib tasks.

Injects a carve-out-aware reminder to load the matching task-playbook skill
*before* planning. It poses the triage question — it does not make the routing
call, because where a change actually lands is only knowable after exploration
(see AGENTS.md's harden-typechecker / extend-stdlib carve-outs)."""
import sys, json, re

try:
    data = json.load(sys.stdin)
except Exception:
    sys.exit(0)

prompt = data.get("prompt", "") or ""

# Roadmap/Phase task. Catches a bare "implement phase 65 in PLAN.md".
roadmap = re.search(r"PLAN\.md|phase\s+\d", prompt, re.IGNORECASE)

# Stdlib task: STDLIB.md by name, or "stdlib" with an authoring verb. Pure-Medaka
# stdlib edits and native externs route to different skills, so still a triage.
stdlib = re.search(r"STDLIB\.md", prompt, re.IGNORECASE) or (
    re.search(r"\bstd(?:lib| library)\b", prompt, re.IGNORECASE)
    and re.search(r"\b(implement|add|write|extend|complete|finish|port)\b",
                  prompt, re.IGNORECASE)
)

# MCP-tool-shaped task (#847): the medaka MCP server (compiler/tools/mcp.mdk)
# exposes check/type_at/symbols/definition/references/fmt/lint/test as
# mcp__medaka__* tools, but nothing maps a task's SHAPE to the matching tool
# at decision time -- the model defaults to grep/Bash even with a working
# tool present. Narrow, verb-anchored triggers (not "any .mdk mention") so
# this doesn't nudge on every prompt in the repo.
mcp_check = re.search(r"\btype-?check|\bdoes\s+(it|this(?:\s+file)?|the\s+file)\s+(parse|compile|typecheck)\b",
                       prompt, re.IGNORECASE)
mcp_type_at = re.search(r"\bwhat(?:'s| is) the type of\b|\btype of\b|\bwhat type is\b", prompt, re.IGNORECASE)
mcp_symbols = re.search(r"\b(list|show) (the )?(top-level )?(declarations|symbols|functions)\b|\bdocument outline\b",
                         prompt, re.IGNORECASE)
mcp_definition = re.search(r"\b(find|go to|where is)\b.*\bdefin", prompt, re.IGNORECASE)
mcp_references = re.search(r"\bfind (all )?(uses|usages|references)\b|\bwho calls\b",
                            prompt, re.IGNORECASE)
mcp_fmt = re.search(r"\bformat (this|the) (file|source|code)\b", prompt, re.IGNORECASE)
mcp_lint = re.search(r"\blint\b", prompt, re.IGNORECASE)
mcp_test = re.search(r"\brun (the )?doctests?\b", prompt, re.IGNORECASE)
mcp = mcp_check or mcp_type_at or mcp_symbols or mcp_definition or mcp_references or mcp_fmt or mcp_lint or mcp_test

if not roadmap and not stdlib and not mcp:
    sys.exit(0)

if roadmap:
    print(
        "Skill triage (roadmap/Phase task detected): before planning, decide "
        "where the change lands and load the matching skill from AGENTS.md's "
        "task-playbook table — skills are PLANNING inputs, so load during "
        "exploration, not after the plan is approved.\n"
        "- Typechecker-internal work in compiler/types/typecheck.mdk (most of "
        "the Phase 62-72 arc: a new type_error, constraint/coherence/unification "
        "tightening) -> load harden-typechecker.\n"
        "- Cross-cutting items threading compiler/frontend/resolve.mdk / "
        "compiler/frontend/desugar.mdk / compiler/eval/eval.mdk (e.g. Phase 63, "
        "69.x dictionary passing) are NOT harden-typechecker -> treat like "
        "add-language-feature.\n"
        "Triage reminder, not a directive: confirm where the fix actually "
        "lands first."
    )

if stdlib:
    print(
        "Skill triage (stdlib task detected): route:\n"
        "- Pure-Medaka function/impl/doctest/prop in stdlib/*.mdk -> load "
        "extend-stdlib (read its doctest-harness + language sharp-edge notes "
        "BEFORE writing — they cost real iterations otherwise).\n"
        "- A new native primitive (extern in compiler/eval/eval.mdk) -> load "
        "add-primitive.\n"
        "STDLIB.md is the checklist but is prone to drift; verify each item "
        "against the actual .mdk before trusting its status."
    )

if mcp:
    print(
        "Skill triage (MCP-tool-shaped task detected): before reaching for "
        "grep/Bash, check whether a medaka_* MCP tool answers this directly "
        "(mcp__medaka__*, deferred -- ToolSearch its schema before the first "
        "call):\n"
        "- Check a change or files (parse, types) -> medaka_check; with no "
        "argument it checks what changed.\n"
        "- Type at a place, or which impl a call runs -> medaka_explain.\n"
        "- Outline, find a declaration, where defined, every use, which impls "
        "-> medaka_find.\n"
        "- Rename -> medaka_rename.\n"
        "- Format or lint -> medaka_check with `fix` or `lint`.\n"
        "- Run a file's doctests -> medaka_test.\n"
        "- Run tests, with `test` blocks, without blocking -> medaka_test_job.\n"
        "Caveat: an inherited server answers with the ORCHESTRATOR's binary "
        "-- a daughter editing compiler/*.mdk or stdlib/core.mdk must still "
        "verify with its OWN freshly-built ./medaka (docs/ops/MCP.md §4); "
        "watch for a staleBinary field on the tool result."
    )

sys.exit(0)
