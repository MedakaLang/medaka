#!/bin/sh
# test/check_agent_doc_symbols.sh — agent-facing doc SYMBOL-claim rot gate.
#
# WHY THIS EXISTS: a repo-wide review of the agent "skill" playbooks
# (.claude/skills/*/SKILL.md — the files agents EXECUTE, not just read) found
# ~44 false concrete claims. `harden-typechecker` taught `pushTypeError` with
# the WRONG ARITY (it takes 2 args, code then message — every call the skill
# taught was a silent-drop partial application) and carried a 20-name "grep
# these names" index that was 19/20 fictional OCaml-era symbols. `extend-stdlib`
# built its whole doctest section on a `Show` typeclass that does not exist
# (it's `Debug`). `add-lsp-capability` named three nonexistent symbols in its
# three wiring steps. ~30 of the ~44 defects were the SAME shape: "this
# backticked symbol resolves nowhere in the tree." A mechanical check would
# have caught nearly all of them. This gate is that check.
#
# WHAT IT CHECKS (pure text analysis — no compiler build, no toolchain, safe
# to run anywhere, always): every INLINE single-backtick span in the
# agent-facing docs (AGENTS.md, .claude/skills/*/SKILL.md,
# .claude/workstreams/*.md, .claude/ORCHESTRATING.md; plus, source-path-gated
# only, docs/spec, docs/stdlib and test/*.sh; plus the prose of gates and their
# ledgers — see the tier comment below) that is SHAPED like a
# Medaka code identifier — and requires it to appear somewhere in the actual
# compiler/stdlib/runtime source.
#
# THE HARD PART: backticks in these docs are ALSO used for prose, shell
# commands, CLI flags, English words, and type names. A gate that flags all of
# that is a gate everyone disables. So "symbol-shaped" is deliberately narrow:
#
#   - the ENTIRE backtick span must be a bare identifier: ^[A-Za-z_][A-Za-z0-9_]*$
#     (no dots, slashes, spaces, colons, parens — a real Medaka path or type
#     signature never matches this, so `compiler/foo.mdk` and
#     `pushTypeError : String -> String -> <Mut> Unit` are excluded at
#     EXTRACTION, not by exception — mirrors check_doc_links.sh's ellipsis
#     and raw-space exclusions, which is the right place to drop a shape that
#     can never be a bare-identifier claim)
#   - length >= 3 (drops single/double-letter noise: `a`, `id`, `ok`)
#   - MIXED CASE required: the token must contain BOTH an uppercase and a
#     lowercase letter. This is the key precision lever. It keeps camelCase
#     function names (`pushTypeError`, `checkMethodUsages`) and PascalCase
#     type/constructor names (`ImplEntry`, `EMatch`, `Show`) — which is
#     EXACTLY the shape of every fabrication found in the original audit —
#     while dropping: plain lowercase English/shell words (`grep`, `sh`,
#     `main`, `type`), and ALL-CAPS acronyms/env-vars/constants (`JSON`,
#     `GC_INITIAL_HEAP_SIZE`, `JOBS`). The tradeoff is real: an all-lowercase
#     fabricated symbol (e.g. a fake `main`) would NOT be caught. Measured
#     against the current corpus this tradeoff is the right one — see the
#     false-positive count below.
#   - fenced ``` code blocks are SKIPPED entirely (shell commands, type-sig
#     blocks, example programs — too heterogeneous to extract reliably; the
#     "grep these names" index pattern this gate exists to catch is always
#     INLINE prose or a markdown table, never inside a fence, in every
#     instance found in the original audit)
#
# DOTTED SPANS (#94): a bare-identifier-only regex silently DROPS a dotted
# claim like `Method_marker.marked_prelude` (an OCaml module path, for a
# compiler deleted 2026-06-26) at extraction — never reaching the resolver,
# so a gate reporting "0 dead" was actually reporting "0 dead of the ones it
# looked at". A dotted span is now ALSO a symbol claim when:
#   - the WHOLE span matches ^ident(\.ident)+$ (one or more dot-joined bare
#     identifiers, nothing else — so a real filesystem path
#     (`compiler/frontend/ast.mdk`), a hyphenated doc name (`ERROR-QUALITY.md`),
#     a file:line ref (`core.mdk:380`), and any span with a space, `<>`, `*`,
#     or other punctuation still fail this shape and are excluded, same as
#     the bare case above)
#   - AND at least one dot-separated SEGMENT independently satisfies the bare
#     isSymbolShaped rule above (mixed case, length >= 3). This is the
#     precision lever for dotted spans, mirroring the bare-token one: OCaml
#     module paths are `Capitalized_Module.lower_fn` — the module segment
#     alone is mixed-case-shaped (`Method_marker`, `Dict_pass`) even though
#     the function segment (`marked_prelude`, `run`) is plain snake_case. A
#     filename dotted span is EITHER all-lowercase in every segment
#     (`core.mdk`, `core_ir_eval.mdk`, `lib_engines_differential.sh`) or has an
#     all-caps stem plus a lowercase extension (`AGENTS.md`, `README.md`) —
#     in both cases NO segment individually has both an uppercase and a
#     lowercase letter, so "at least one segment is mixed-case" cleanly
#     separates real dotted symbol claims from file-path mentions. Verified
#     against the current doc corpus: this rule adds ZERO new claims over the
#     existing corpus (no dotted symbol claim is currently live) and is the
#     narrowest rule that still catches the motivating #94 examples.
#   - Resolution reuses is_resolved() UNCHANGED: a dotted token is checked as
#     a literal whole-word fixed string via `grep -wF`, same as a bare token
#     — a dotted OCaml path never appears verbatim in Medaka source, so this
#     is already the right (and simplest) resolution rule; no new grep logic
#     needed.
#
# A token that resolves nowhere in compiler/*.mdk + stdlib/*.mdk + runtime/*.c
# is DEAD unless excused in test/AGENT-DOC-SYMBOL-EXCEPTIONS.txt.
#
# THE EXCEPTIONS FILE IS A RATCHET, NOT A SKIP-LIST — same contract as
# test/DOC-LINK-EXCEPTIONS.txt (read that file's header; this one mirrors it
# exactly). Two kinds, TAB-separated: `SYM<TAB>token<TAB>reason` excuses one
# exact token everywhere it's cited; `FILE<TAB>glob<TAB>reason` excuses EVERY
# dead token found while scanning a matching doc (use for a doc that is, by
# its own stated purpose, a backlog of NOT-YET-BUILT functions — see the
# STDLIB.md entry below for why that is not the same thing as a fabrication).
# Every line must ACTIVELY EARN ITS PLACE on every run:
#   - STALE  SYM  — the token NOW resolves in source (no longer dead; keeping
#                   the line would hide a FUTURE regression at that name)
#   - ORPHAN SYM  — NO document cites that token anymore (the exception
#                   excuses nothing; its reason string has become fiction)
#   - STALE  FILE — the named doc no longer exists
#   - ORPHAN FILE — the named doc no longer has a SINGLE dead token (the
#                   blanket excuse is dead weight and would silently swallow
#                   any FUTURE unrelated fabrication in that file)
# A ledger nobody re-checks is how test/ported/ and diff_compiler_lint_multi
# sat silently skipped-and-failing for months; this file cannot do that,
# because the gate re-verifies every line on every run.
#
# CORPUS SCOPE, DELIBERATE: `git ls-files` (TRACKED only) for BOTH the doc
# corpus and the source-resolution corpus — an uncommitted doc claiming an
# uncommitted symbol is not yet a CI-visible regression, and this keeps both
# sides of the check consistent with each other. Source resolution covers
# `compiler/*.mdk` + `stdlib/*.mdk` (the Medaka source proper) and
# `runtime/*.c` (the C runtime — a doc legitimately cites real runtime
# symbols like `GC_malloc_atomic`) but deliberately EXCLUDES the `*.md`
# design docs that also live under compiler/ (archive/design/HELPER-CENSUS.md,
# docs/design/MESSAGE-AUDIT.md, …): those are PROSE, and grepping them let a
# naming-CONVENTION mention (`*Msg` builders, described in prose as "Msg")
# resolve a token that is not a real standalone identifier anywhere in actual
# source — a false-negative in the checker's OWN corpus, found and closed
# while building this gate.
#
# NEVER SILENTLY NO-OP: prints "checked N symbol claims across M files", and
# N == 0 is a FAILURE (exit 1), not a quiet pass. Run BOTH `sh` and `dash`
# explicitly — dash is what /bin/sh actually is on this box, and a previous
# gate here sat "skipped" for months because it silently only ran under bash.
#
# Usage:  sh test/check_agent_doc_symbols.sh
# Exit:   0 every symbol claim resolves (modulo the exceptions ledger);
#         1 a dead claim with no exception, a stale/orphan exception, or zero
#           claims checked (harness bug).
set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
EXC="$ROOT/test/AGENT-DOC-SYMBOL-EXCEPTIONS.txt"
cd "$ROOT" || exit 1

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

command -v git >/dev/null 2>&1 || { echo "FAIL: git not found"; exit 2; }
command -v awk >/dev/null 2>&1 || { echo "FAIL: awk not found"; exit 2; }
command -v grep >/dev/null 2>&1 || { echo "FAIL: grep not found"; exit 2; }

# ── 1. Enumerate the agent-facing doc corpus. ───────────────────────────────
# Two tiers (#1135 / #1097):
#   - BROAD:  AGENTS.md, skills, workstreams, ORCHESTRATING.md — every inline
#             symbol-shaped backtick span is a claim (unchanged since this
#             gate's introduction).
#   - SCOPED: docs/spec/*.md — this tier legitimately names spec-level
#             metavariables (`Q_sig`, `DL_a`), illustrative example types
#             (`Box`, `Pair`), other-language references (`GADTs`,
#             `ByteString`), and deliberately-not-yet-implemented names
#             (`DeferredThenable`) that are NOT source-code claims at all — a
#             naive broad extraction over this tier produced 81 dead findings,
#             almost all false positives (#1097). So for this tier ONLY, a
#             backtick span is a claim just when the SAME LINE also cites a
#             source path (`*.mdk` or `*.c`) — precisely the shape of an
#             implementation-map row ("this concept lives at THAT path"),
#             which is the only shape where the doc is asserting a fact about
#             code rather than naming a concept. Measured on 3a6d7eaf. See
#             #1097 for the full precision/recall discussion.
#             ⚠️ `compiler/*.md` (#1135's other half) is DELIBERATELY NOT
#             here yet: the identical scoped rule over that corpus produces
#             173 dead findings (vs. docs/spec/*.md's 7) — mostly HISTORICAL
#             design docs (WS2-REKEY-DIAGNOSIS.md, STAGE2-DESIGN.md, …) citing
#             renamed/removed symbols by design, which needs a doc-by-doc
#             triage this change did not have room for. Tracked separately —
#             see #1192, which tracks it.
#             `.claude/dossier/*.md` IS here: it holds the incident narrative
#             EXTRACTED from AGENTS.md when that file was compressed to a
#             router. The prose did not change character by moving — it is the
#             same symbol-claiming agent-facing text — so it must not fall out
#             of this gate on the way. (`docs/ops/*.md` is deliberately NOT a
#             member, which is exactly why the dossier does not live there.)
#             docs/design is in this tier by name, not whole: DESIGN_DOCS holds the
#             contracts of subsystems that are built, whose API names a reader acts
#             on. The other design docs record decisions, and name rejected
#             spellings, removed code and unbuilt APIs by purpose. Read whole, the
#             directory has 1,111 such names, and 139 under the SCOPED rule, so a
#             ledger for it would excuse more than it checks.
#             A design doc joins the list when what it describes is built.
DESIGN_DOCS='docs/design/PROCESS-SUPERVISION.md docs/design/MCP-WORKER-PROTOCOL.md
  docs/design/MCP-AGENT-SERVICE.md docs/design/HOST-AUTHORITY-DESIGN.md
  docs/design/FILE-LINKS-DESIGN.md'
for _doc in $DESIGN_DOCS; do
  [ -f "$_doc" ] || { echo "FAIL: DESIGN_DOCS names $_doc, which does not exist"; exit 1; }
done
# shellcheck disable=SC2086  # DESIGN_DOCS is a list of paths
git ls-files $DESIGN_DOCS 'AGENTS.md' '.claude/skills/*/SKILL.md' '.claude/workstreams/*.md' '.claude/ORCHESTRATING.md' \
                '.claude/dossier/*.md' \
  > "$WORK/doc_files_broad.txt"
# docs/stdlib/*.md (S-reference-lands, #2249) joins the SCOPED tier, not
# BROAD: the generated per-module pages are dense with backticked type
# signatures (`(a -> Bool) -> List a -> List a`) that are not symbol claims
# at all — BROAD would count every one of those as a claim. SCOPED only
# counts a backtick claim when the same line also cites a source path, which
# is the shape a generated reference page actually has (a heading naming a
# real stdlib symbol, immediately followed by its signature fence — the
# fence itself has no source-path citation on the same line, so it is inert
# under this tier; the surrounding prose that DOES cite `stdlib/X.mdk` is
# what gets checked).
# test/*.sh is in the SCOPED tier like docs/spec, and in the GATE tier below.
#
#   - GATE:   test/*.sh, test/gates.toml and the ledgers test/*.txt. Their prose
#             (allowlist rows, ledger entries, tripwire premises) names symbols
#             to constrain a future edit, so every backticked symbol in it is a
#             claim, path or no path, and so is a glob such as `obUniv*`. Only
#             comment lines count in a .sh or .toml file. A gate also names the
#             symbols of the programs it writes, so a name that occurs in
#             test/*.mdk or in the executable text of a test/*.sh resolves too.
#             Not extracted: an unbackticked symbol (so nothing in the allowlist
#             rows of test/registry_keying_ratchet.sh), a `name:LINE` citation, and
#             a name under 3 characters or in a single case. test/*.mdk is not
#             scanned.
git ls-files 'docs/spec/*.md' 'docs/stdlib/*.md' 'test/*.sh' > "$WORK/doc_files_scoped.txt"

# Coverage tripwire: fail loudly if the scoped list ever stops containing a
# shell gate (the corpus would then silently hold none).
if ! grep -q '^test/.*\.sh$' "$WORK/doc_files_scoped.txt"; then
  echo "FAIL: the scoped doc corpus contains no test/*.sh gate (#1574 — gate prose is not scanned)"
  exit 1
fi

# Basenames of the SAME three directories the resolution corpus (step 3)
# reads from — used below so a bare `typecheck.mdk:11422` cite (no directory
# prefix; the common table-row shorthand once a row above it already gave the
# full path) counts as citing a source path too, while a same-shaped
# `test/*_fixtures/*.mdk` basename does NOT, because it is never a basename
# of a REAL compiler/stdlib/runtime file.
git ls-files 'compiler/*.mdk' 'stdlib/*.mdk' 'runtime/*.c' \
  | awk -F/ '{ print $NF }' | sort -u > "$WORK/src_basenames.txt"
cat "$WORK/doc_files_broad.txt" "$WORK/doc_files_scoped.txt" > "$WORK/doc_files.txt"

# The GATE tier, and a probe that must come out dead: a checker that stopped
# reading this tier would otherwise pass.
git ls-files ':(glob)test/*.sh' 'test/lib/*.sh' 'test/wasm/*.sh' 'test/gates.toml' ':(glob)test/*.txt' \
  ':!:test/AGENT-DOC-SYMBOL-EXCEPTIONS.txt' ':!:test/DOC-LINK-EXCEPTIONS.txt' > "$WORK/gate_files.txt"
GATE_PROBE="$WORK/gate_probe.sh"
# The names are spelled in two halves: this file's own code is a place names resolve.
printf '%s\n' '# The row keeps `noSuch''GateSymbolRef` alive.' '# The `noSuch''GateGlob*` rows are per run.' \
  'echo `notA''Comment`' > "$GATE_PROBE"
printf '%s\n' "$GATE_PROBE" >> "$WORK/gate_files.txt"

if [ ! -s "$WORK/doc_files.txt" ]; then
  echo "FAIL: found NO agent-facing docs (harness bug — wrong cwd, or the corpus moved)"
  exit 1
fi
TOTAL_FILES="$(wc -l < "$WORK/doc_files.txt" | tr -d ' ')"

# ── 2. Extract inline single-backtick, symbol-shaped tokens. ───────────────
# One pass in awk, filenames via getline (not ARGV — see check_doc_links.sh
# for why: a filename containing a space would word-split as an ARGV entry).
# Fenced ``` code blocks are skipped by toggling on any line whose trimmed
# content starts with ``` (see file header for why fences are out of scope).
awk -v LISTFILE="$WORK/doc_files.txt" -v GATELIST="$WORK/gate_files.txt" -v SCOPEDLIST="$WORK/doc_files_scoped.txt" -v BASENAMES="$WORK/src_basenames.txt" '
function emit(fname, lineno, tok) { printf "%s\t%d\t%s\t%s\n", fname, lineno, tok, KIND }

function isSymbolShaped(tok,    i, c, hasLower, hasUpper) {
  if (tok !~ /^[A-Za-z_][A-Za-z0-9_]*$/) return 0
  if (length(tok) < 3) return 0
  hasLower = 0; hasUpper = 0
  for (i = 1; i <= length(tok); i++) {
    c = substr(tok, i, 1)
    if (c ~ /[a-z]/) hasLower = 1
    else if (c ~ /[A-Z]/) hasUpper = 1
  }
  return (hasLower && hasUpper)
}

# #94: a dotted span (`Method_marker.marked_prelude`) — see file header
# "DOTTED SPANS" for the full rationale. Shape: one-or-more dot-joined bare
# identifiers, nothing else (no slash/space/colon/hyphen/angle-bracket), AND
# at least one dot-separated segment independently passes isSymbolShaped
# (mixed case, len >= 3) — this is what separates a real OCaml-style module
# path from a same-shaped filename mention (`core.mdk`, `AGENTS.md`), where
# NO segment ever has both cases.
function isDottedSymbolShaped(tok,    n, i, parts) {
  if (tok !~ /^[A-Za-z_][A-Za-z0-9_]*(\.[A-Za-z_][A-Za-z0-9_]*)+$/) return 0
  n = split(tok, parts, ".")
  for (i = 1; i <= n; i++) {
    if (isSymbolShaped(parts[i])) return 1
  }
  return 0
}

function countTicks(s,    n, i) {
  n = 0
  for (i = 1; i <= length(s); i++) if (substr(s, i, 1) == "`") n++
  return n
}

# A SCOPED-tier line asserting an implementation-map fact cites a source path
# alongside the symbol. Two shapes both count, and both are checked against
# the basenames of the SAME three directories the resolution corpus (step 3)
# reads from (`compiler/*.mdk`, `stdlib/*.mdk`, `runtime/*.c`):
#   - a full ROOTED path (`compiler/types/typecheck.mdk:11451`)
#   - a bare `<basename>.mdk:NNN` / `<basename>.c:NNN` cite — the common
#     table-row shorthand once a row above it already gave the full path
#     (`typecheck.mdk:11422`)
# Checking basenames against the known set (rather than accepting any
# `*.mdk`/`*.c`-shaped span) is what keeps a same-shaped
# `test/*_fixtures/*.mdk` cite OFF the scoped claim list — e.g. "gandThen is
# spelled in test/engine_fixtures/graded_iface_async.mdk" is a claim about a
# FIXTURE, not an implementation site, and no fixture basename is ever also a
# real compiler/stdlib/runtime basename.
function citesSourcePath(line,    work, mstart, mlen, tok, bn, n, parts) {
  work = line
  while (match(work, /[A-Za-z0-9_][A-Za-z0-9_.\/-]*\.(mdk|c)/)) {
    mstart = RSTART; mlen = RLENGTH
    tok = substr(work, mstart, mlen)
    work = substr(work, mstart + mlen)
    n = split(tok, parts, "/")
    bn = parts[n]
    if (bn in srcBasenames) return 1
  }
  return 0
}

function processLine(fname, lineno, line, restricted,    work, mstart, mlen, tok, stem) {
  if (restricted && !citesSourcePath(line)) return
  work = line
  while (match(work, /`[^`]+`/)) {
    mstart = RSTART; mlen = RLENGTH
    tok = substr(work, mstart + 1, mlen - 2)
    # Advance BEFORE any filtering/continue — the loop must shrink `work`
    # unconditionally every iteration or a rejected token spins forever
    # (see check_doc_links.sh RSTART/RLENGTH clobbering note for the general
    # shape of this hazard; here the fix is simpler: just advance first).
    work = substr(work, mstart + mlen)
    stem = tok
    if (KIND == "gate") sub(/\*$/, "", stem)
    if (isSymbolShaped(stem) || isDottedSymbolShaped(stem)) emit(fname, lineno, tok)
  }
}

# One GATE-tier file. A line the SCOPED tier already reads (it cites a source
# path in a test/*.sh file) keeps that tier, which resolves against source alone.
function processGateFile(fname,    lineno, line, isText, text, pending, pendlno) {
  isText = (fname ~ /\.txt$/)
  lineno = 0; pending = ""; pendlno = 0
  while ((getline line < fname) > 0) {
    lineno++
    text = line
    if (!isText && !sub(/^[ \t]*#+/, "", text)) text = ""
    if (text ~ /^[ \t]*$/) { pending = ""; continue }
    if ((fname in scoped) && citesSourcePath(line)) { pending = ""; continue }
    if (pending == "") pendlno = lineno
    else text = pending " " text
    if (countTicks(text) % 2 == 1) { pending = text; continue }
    pending = ""
    processLine(fname, pendlno, text, 0)
  }
  close(fname)
}

BEGIN {
  KIND = "doc"
  while ((getline sfname < SCOPEDLIST) > 0) scoped[sfname] = 1
  close(SCOPEDLIST)
  while ((getline bn < BASENAMES) > 0) srcBasenames[bn] = 1
  close(BASENAMES)
  while ((getline fname < LISTFILE) > 0) {
    isRestricted = (fname in scoped)
    lineno = 0
    infence = 0
    pending = ""; pendlno = 0
    while ((getline line < fname) > 0) {
      lineno++
      trimmed = line
      gsub(/^[ \t]+/, "", trimmed)
      if (trimmed ~ /^```/) { infence = !infence; continue }
      if (infence) continue

      # ── A CODE SPAN CAN WRAP ACROSS A LINE BREAK. Join before extracting. ──
      # Markdown reflow happily splits `sh test/build_oracles.sh --build-one
      # <name>` over two lines. Matching /`[^`]+`/ per-line then pairs the OPENING
      # backtick with the next UNRELATED closing one, extracting garbage — and,
      # far worse, making a genuinely-cited symbol later on the line invisible.
      #
      # That is not hypothetical: it made the gate report
      #   "ORPHAN SYM EXCEPTION — 'TaskStop' is no longer cited by ANY document"
      # while TaskStop WAS cited, two lines up. The message points at the LEDGER,
      # not at the real cause, and the fix it invites is to delete a ledger line
      # that is still earning its place. A gate that lies about WHY it failed is
      # worse than one that stays quiet — it launders a wrong action as a fix.
      #
      # An ODD backtick count means a span is still open: hold the line and
      # append the next. Report at the line the span STARTED on.
      if (pending != "") { line = pending " " line; lineno_use = pendlno }
      else               { lineno_use = lineno }
      if (countTicks(line) % 2 == 1) { pending = line; pendlno = lineno_use; continue }
      pending = ""; pendlno = 0
      processLine(fname, lineno_use, line, isRestricted)
    }
    # An unterminated span at EOF: process what we have rather than dropping it.
    if (pending != "") processLine(fname, pendlno, pending, isRestricted)
    close(fname)
  }
  KIND = "gate"
  while ((getline fname < GATELIST) > 0) processGateFile(fname)
}
' > "$WORK/claims.tsv"

TOTAL_CLAIMS="$(wc -l < "$WORK/claims.tsv" | tr -d ' ')"
if [ "$TOTAL_CLAIMS" -eq 0 ]; then
  echo "FAIL: checked ZERO symbol claims across $TOTAL_FILES docs — this is a HARNESS failure"
  echo "      (extraction found nothing at all; a fresh clone must never report 0 checked as a pass)."
  exit 1
fi

# ── 3. Build the source-resolution corpus (tracked source only). ───────────
git ls-files 'compiler/*.mdk' 'stdlib/*.mdk' 'runtime/*.c' > "$WORK/src_files.txt"
if [ ! -s "$WORK/src_files.txt" ]; then
  echo "FAIL: found NO source files under compiler/*.mdk, stdlib/*.mdk, runtime/*.c (harness bug)"
  exit 1
fi

# #620: a MENTION is not a DEFINITION — `grep -w` over the raw file matched a
# symbol named only in a stale `--`/`{- -}`/`/* */` COMMENT just as happily as
# a real definition, so a doc could cite a symbol deleted from code but still
# named in a leftover comment and the gate would call it "resolved". Fix:
# strip whole-line and whole-block comments out of the corpus BEFORE
# resolving, so a comment-only mention no longer counts.
#
# Deliberately NARROW, not a full tokenizer — a `--`/`/*` that is itself part
# of a string literal (`"--json"`, `hasFlag "--json"`, CLI flag help text —
# both this repo's compiler and stdlib have plenty) must NOT be treated as a
# comment opener, or a real definition sharing a line with such a string would
# be silently dropped from the corpus and a LIVE symbol would false-positive
# as dead. So this only ever drops a line whose comment SPANS THE WHOLE LINE:
#   - a `.mdk` line is dropped if its trimmed text starts with `--`, or if it
#     falls inside a `{- … -}` block that itself OPENED at the start of a
#     trimmed line (this repo's own convention — every sampled docstring/
#     header block opens and closes at line-start; verified against
#     stdlib/core.mdk, compiler/frontend/lexer.mdk before relying on it)
#   - a `runtime/*.c` line is dropped the same way for `//` and `/* … */`
# A line with CODE before the comment marker (e.g. `foo x = bar x -- note`,
# `cell[0] = -1; /* PAP sentinel header */`) is left completely untouched —
# so a trailing same-line comment is not stripped. That is a real but narrow
# gap (a symbol named ONLY in a trailing comment on an otherwise-live line
# would still resolve) — accepted deliberately over risking a false-positive
# on a live symbol; see #620 for the false-negative-vs-false-positive tradeoff.
awk -v LISTFILE="$WORK/src_files.txt" '
function ltrim(s) { sub(/^[ \t]+/, "", s); return s }

BEGIN {
  while ((getline fname < LISTFILE) > 0) {
    isC = (fname ~ /\.c$/)
    openTok  = isC ? "/*" : "{-"
    closeTok = isC ? "*/" : "-}"
    lineTok  = isC ? "//" : "--"
    inBlock = 0
    while ((getline line < fname) > 0) {
      if (inBlock) {
        idx = index(line, closeTok)
        if (idx > 0) {
          rest = substr(line, idx + length(closeTok))
          rest = ltrim(rest)
          if (rest != "") print rest
          inBlock = 0
        }
        continue
      }
      trimmed = ltrim(line)
      if (index(trimmed, lineTok) == 1) continue
      if (index(trimmed, openTok) == 1) {
        openIdx = index(line, openTok)
        closeIdx = index(line, closeTok)
        if (closeIdx > openIdx) {
          rest = ltrim(substr(line, closeIdx + length(closeTok)))
          if (rest != "") print rest
        } else {
          inBlock = 1
        }
        continue
      }
      print line
    }
    close(fname)
  }
}
' > "$WORK/stripped_src.txt"

is_resolved() {
  # $1 = token. Word-matched, fixed-string, quiet: exits 0 iff the
  # COMMENT-STRIPPED source corpus contains this exact identifier as a whole
  # word (see #620 header above the awk block for what "stripped" covers).
  grep -qw -F -- "$1" "$WORK/stripped_src.txt" 2>/dev/null
}

# ── 4. Load the exceptions ledger. ──────────────────────────────────────────
: > "$WORK/exc_sym.tsv"
: > "$WORK/exc_file.tsv"
if [ -f "$EXC" ]; then
  while IFS="$(printf '\t')" read -r kind pattern reason; do
    case "$kind" in
      ''|'#'*) continue ;;
    esac
    [ -z "${pattern:-}" ] && continue
    if [ -z "${reason:-}" ]; then
      echo "FAIL: $EXC has a $kind entry for '$pattern' with NO reason — every exception needs one"
      exit 1
    fi
    case "$kind" in
      SYM)  printf '%s\t%s\n' "$pattern" "$reason" >> "$WORK/exc_sym.tsv" ;;
      FILE) printf '%s\t%s\n' "$pattern" "$reason" >> "$WORK/exc_file.tsv" ;;
      *)
        echo "FAIL: $EXC has an unknown exception kind '$kind' (want SYM or FILE): $pattern"
        exit 1
        ;;
    esac
  done < "$EXC"
fi
N_EXC_SYM="$(wc -l < "$WORK/exc_sym.tsv" | tr -d ' ')"
N_EXC_FILE="$(wc -l < "$WORK/exc_file.tsv" | tr -d ' ')"

is_sym_excused() {
  # $1 = token. Prints "<pattern>\t<reason>" and returns 0 if excused.
  awk -F '\t' -v want="$1" '$1 == want { print $1 "\t" $2; found=1; exit } END { exit !found }' "$WORK/exc_sym.tsv"
}

is_file_excused() {
  # $1 = citing doc path. Prints "<pattern>\t<reason>" and returns 0 if excused.
  citing="$1"
  while IFS="$(printf '\t')" read -r pat reason; do
    [ -z "$pat" ] && continue
    case "$citing" in
      $pat) printf '%s\t%s\n' "$pat" "$reason"; return 0 ;;
    esac
  done < "$WORK/exc_file.tsv"
  return 1
}

# ── 5. Resolve every DISTINCT token once (the resolution grep is the
#      expensive step; the doc corpus can cite the same token many times). ──
awk -F '\t' '$4 == "doc" { print $3 }' "$WORK/claims.tsv" | sort -u > "$WORK/distinct_tokens.txt"
: > "$WORK/resolved_tokens.txt"
: > "$WORK/dead_tokens.txt"
while IFS= read -r tok; do
  [ -z "$tok" ] && continue
  if is_resolved "$tok"; then
    printf '%s\n' "$tok" >> "$WORK/resolved_tokens.txt"
  else
    printf '%s\n' "$tok" >> "$WORK/dead_tokens.txt"
  fi
done < "$WORK/distinct_tokens.txt"
N_DISTINCT="$(cut -f3 "$WORK/claims.tsv" | sort -u | wc -l | tr -d ' ')"

# GATE-tier names resolve against source and against the test programs, in one
# awk pass: the last segment of a dotted name, or any word a glob's stem starts.
{
  cat "$WORK/stripped_src.txt"
  git ls-files -z 'test/*.mdk' | xargs -0 cat
  # An allowlist row (`name -- reason`) is prose in a heredoc, not a definition.
  git ls-files -z 'test/*.sh' | xargs -0 cat |
    grep -v -E '^[[:space:]]*#|^[A-Za-z0-9_]+ -- '
} | LC_ALL=C tr -cs 'A-Za-z0-9_' '\n' | LC_ALL=C sort -u > "$WORK/gate_words.txt"
awk -F '\t' '$4 == "gate" { print $3 }' "$WORK/claims.tsv" | sort -u > "$WORK/gate_tokens.txt"
awk -v TOKENS="$WORK/gate_tokens.txt" '
  BEGIN {
    while ((getline tok < TOKENS) > 0) {
      stem = tok
      if (sub(/\*$/, "", stem)) glob[tok] = stem
      else { sub(/^.*\./, "", stem); plain[tok] = stem }
    }
  }
  { word[$0] = 1; for (t in glob) if (index($0, glob[t]) == 1) live[t] = 1 }
  END {
    for (t in glob) if (!(t in live)) print t
    for (t in plain) if (!(plain[t] in word)) print t
  }
' "$WORK/gate_words.txt" > "$WORK/gate_dead.txt"

# ── 6. Walk every claim occurrence, applying exceptions. ────────────────────
DEAD=0
LIVE=0
EXCUSED=0
: > "$WORK/exc_hits.tsv"

PROBE_DEAD=0
while IFS="$(printf '\t')" read -r fname lineno tok kind; do
  if [ "$kind" = gate ]; then
    if ! grep -qx -F -e "$tok" "$WORK/gate_dead.txt"; then
      LIVE=$((LIVE + 1))
      continue
    fi
    if [ "$fname" = "$GATE_PROBE" ]; then
      PROBE_DEAD=$((PROBE_DEAD + 1))
      continue
    fi
  elif grep -qx -F "$tok" "$WORK/resolved_tokens.txt" 2>/dev/null; then
    LIVE=$((LIVE + 1))
    continue
  fi
  hit=""
  if hit="$(is_file_excused "$fname")"; then
    hitkind=FILE
  elif hit="$(is_sym_excused "$tok")"; then
    hitkind=SYM
  else
    hit=""
  fi
  if [ -n "$hit" ]; then
    # hit is "<pattern>\t<reason>" — the PATTERN (glob key for FILE, exact
    # token for SYM) as recorded in the ledger, not the citing filename or
    # the raw token. Step 7c/7d's orphan check needs this exact key.
    hitpat="${hit%%	*}"
    printf '%s\t%s\n' "$hitkind" "$hitpat" >> "$WORK/exc_hits.tsv"
    EXCUSED=$((EXCUSED + 1))
    continue
  fi
  DEAD=$((DEAD + 1))
  echo "$fname:$lineno: DEAD -> \`$tok\` (no such symbol in compiler/*.mdk, stdlib/*.mdk, or runtime/*.c)"
done < "$WORK/claims.tsv"

if [ "$PROBE_DEAD" -ne 2 ]; then
  echo "FAIL: the gate-prose control names 2 symbols that do not exist and $PROBE_DEAD came out dead"
  exit 1
fi

# ── 7. Ratchet: a stale or orphan exception is an ERROR, not a free pass. ──
STALE=0

# 7a. STALE SYM: the token now resolves — the exception is no longer needed
# and would hide a FUTURE regression at that exact name.
if [ -s "$WORK/exc_sym.tsv" ]; then
  while IFS="$(printf '\t')" read -r pat reason; do
    [ -z "$pat" ] && continue
    if is_resolved "$pat"; then
      echo "FAIL: STALE SYM EXCEPTION — '$pat' now resolves in source (reason on file: $reason)"
      echo "      Delete this line from $EXC — the claim it excused is no longer dead."
      STALE=$((STALE + 1))
    fi
  done < "$WORK/exc_sym.tsv"
fi

# 7b. STALE FILE: the named doc (exact filename, no glob metachars) is gone.
if [ -s "$WORK/exc_file.tsv" ]; then
  while IFS="$(printf '\t')" read -r pat reason; do
    [ -z "$pat" ] && continue
    case "$pat" in
      *'*'*|*'?'*|*'['*) continue ;;  # glob pattern, not a single file — skip
    esac
    if [ ! -e "$pat" ]; then
      echo "FAIL: STALE FILE EXCEPTION — '$pat' no longer exists (reason on file: $reason)"
      echo "      Delete this line from $EXC — the doc it excused is gone."
      STALE=$((STALE + 1))
    fi
  done < "$WORK/exc_file.tsv"
fi

# 7c. ORPHAN SYM: nothing cites this token anymore.
if [ -s "$WORK/exc_sym.tsv" ]; then
  while IFS="$(printf '\t')" read -r pat reason; do
    [ -z "$pat" ] && continue
    is_resolved "$pat" && continue   # already reported as STALE above
    if ! awk -F '\t' -v want="$pat" '$1 == "SYM" && $2 == want { found=1; exit } END { exit !found }' "$WORK/exc_hits.tsv"; then
      echo "FAIL: ORPHAN SYM EXCEPTION — '$pat' is no longer cited by ANY document (reason on file: $reason)"
      echo "      Delete this line from $EXC — nothing references that token anymore, so the"
      echo "      exception excuses nothing and its reason string is now fiction."
      STALE=$((STALE + 1))
    fi
  done < "$WORK/exc_sym.tsv"
fi

# 7d. ORPHAN FILE: the named doc no longer has a single dead symbol claim.
if [ -s "$WORK/exc_file.tsv" ]; then
  while IFS="$(printf '\t')" read -r pat reason; do
    [ -z "$pat" ] && continue
    if ! awk -F '\t' -v want="$pat" '$1 == "FILE" && $2 == want { found=1; exit } END { exit !found }' "$WORK/exc_hits.tsv"; then
      echo "FAIL: ORPHAN FILE EXCEPTION — '$pat' no longer has a single dead symbol claim (reason on file: $reason)"
      echo "      Delete this line from $EXC — the blanket excuse is unnecessary, and leaving it"
      echo "      in place would silently excuse any FUTURE fabrication in that file."
      STALE=$((STALE + 1))
    fi
  done < "$WORK/exc_file.tsv"
fi

# ── 8. Report. ────────────────────────────────────────────────────────────
echo
echo "checked $TOTAL_CLAIMS symbol claims ($N_DISTINCT distinct tokens) across $TOTAL_FILES agent-facing docs"
echo "  docs/design: only the $(printf '%s\n' $DESIGN_DOCS | grep -c .) files DESIGN_DOCS names; the others are not checked"
echo "  live:    $LIVE"
echo "  excused: $EXCUSED  (via $((N_EXC_SYM + N_EXC_FILE)) ledger entries: $N_EXC_SYM SYM, $N_EXC_FILE FILE)"
echo "  dead:    $DEAD"
if [ "$STALE" -gt 0 ]; then
  echo "  stale/orphan exceptions: $STALE"
fi

if [ "$DEAD" -gt 0 ] || [ "$STALE" -gt 0 ]; then
  echo
  echo "FAIL: $DEAD dead symbol claim(s), $STALE stale/orphan exception(s). See above."
  exit 1
fi

echo
echo "PASS: every symbol claim resolves (modulo $((N_EXC_SYM + N_EXC_FILE)) exception(s) in $EXC)."
exit 0
