#!/bin/sh
# test/check_doc_links.sh — doc-link rot gate.
#
# WHY THIS EXISTS: the compiler was restructured into subfolders
# (compiler/typecheck.mdk -> compiler/types/typecheck.mdk,
# compiler/llvm_emit.mdk -> compiler/backend/llvm_emit.mdk, etc.) and NOTHING
# NOTICED that it broke the docs. A repo-wide sweep found 42 of 128 distinct
# compiler/*.mdk paths cited across this repo's markdown were DEAD — a
# third. Some are paths the docs instruct an agent to *run*. Docs also link
# to each other, and those links rot the same way. This gate makes that rot
# LOUD instead of silent.
#
# WHAT IT CHECKS (pure text analysis — no compiler build, no toolchain, safe
# to run anywhere, always):
#   1. Relative markdown links: [text](some/path.md) / (some/path.md#anchor).
#      Resolved relative to the CITING file's own directory (the actual
#      markdown-link semantics), except a leading "/" which is root-relative.
#      http(s):// / mailto: / bare "#anchor" targets are ignored (nothing to
#      resolve on disk). A trailing ":NNN" pseudo-anchor (this repo's
#      informal "see file.mdk:1175" convention, e.g. archive/design/STAGE2-DESIGN.md)
#      is stripped like a fragment before checking. Markdown-link syntax is
#      only meaningful in markdown, so tier 1 runs over the .md corpus alone —
#      a `](` span in a shell or Medaka source file is a regex or an
#      expression, not a link, and resolving it dir-relative would invent
#      references nobody wrote.
#   2. Bare cited source paths in prose/backticks/comments: compiler/… stdlib/…
#      test/… runtime/… playground/… plus one root per manifest-bearing
#      project, with a real extension (.mdk .sh .c .md .txt .toml .yml). These
#      are cited ROOT-relative by convention throughout this repo (verified by
#      inspection — e.g. AGENTS.md cites "compiler/backend/llvm_emit.mdk" from
#      the repo root regardless of which doc is doing the citing).
#      The project half of that prefix set is DERIVED from the tracked
#      medaka.toml manifests, by the same rule test/preflight.sh's generic arm
#      and test/diff_compiler_project_enrolment.sh use ([W-PROJECT-BY-MANIFEST]
#      in AGENTS.md) — a hand-typed alternation went stale the moment a new
#      project landed, which is how sqlite/, parsec/, mq/, gzip/ and
#      byteparser/ citations went unchecked (#2750).
#
# WHOSE CITATIONS ARE CHECKED: tier 2 reads .md, .sh, .mdk and .txt files, not
# markdown alone (#2824). A relocation pointer left in a shell gate or a
# Medaka source comment rots exactly like one in a doc — AGENTS.md's
# [T-COMMENT-REGISTER] demands such a pointer name a repo-relative path, and
# before this widening nothing checked that it still resolved.
#
#   3. Bare gate and fixture names with no directory (`diff_compiler_foo.sh`,
#      `foo_fixtures/`), in the documents that tell a reader what to run today.
#      See step 2b.
#
# These checks are text-only against the CURRENT source tree — a dead
# reference means the file genuinely does not exist on disk right now.
#
# ⚠️ KNOWN GAP — tier 2 is BLIND TO DIRECTORY CITATIONS (#1654): the
# `\.(mdk|sh|c|md|txt|toml|yml)` requirement means a bare citation of a
# directory (no extension — e.g. `test/must_fail_fixtures/1071-.../`) is
# never extracted, so it can never be reported dead. `dead: N` above is
# therefore a LOWER BOUND, not a complete count — this is a deliberate,
# measured gap, not an oversight.
#
# #1654 named one concrete live instance (`.claude/sprint-b/DECISIONS.md:583`
# citing a directory deleted in PR #1652); that citing file was itself
# deleted by an unrelated commit (2f8c5bca, the sprint-record cleanup) a few
# hours after the issue was filed, so nothing was left to doc-fix for that
# specific case by the time this was investigated.
#
# Widening tier 2 to accept directory paths (trailing "/", resolved with
# `-d`) was measured, not just proposed: a throwaway tree-wide scan for
# directory-shaped citations under the five tracked roots found ~2300 such
# citations, of which 113 point at paths that do not exist on disk today.
# That 113 is dominated by two shapes that are NOT doc rot and would be
# false positives on naive widening — build-output directories that legitimately
# don't exist pre-build (`test/bin/`, `playground/site/`, `runtime/core/`,
# `compiler/bootstrap/native/` — accounting for the large majority) and
# citations inside archival/historical docs (`archive/**`, design-doc
# narrations of concluded arcs) that are correct AS HISTORY and would need a
# FILE exception, not a fix. The remainder (a handful of must_fail_fixtures/
# directory citations in compiler/TYPECHECK-ARCH-BUG-FIT.md,
# compiler/TYPECHECK-TARGET-ARCHITECTURE.md, docs/spec/DICT-SEMANTICS.md) are
# genuinely stale but each needs a human judgment call (correct the number vs.
# annotate as historical), same as the archival cases. Given the size and the
# ambiguity, widening tier 2 is DEFERRED rather than landed blind against the
# required `soundness` check — see #1654 for the measurement and the reasoning
# in full. This paragraph is the record; it is not a license to skip-list a
# directory citation the gate cannot see (that would be the unfalsifiable
# ratchet line the header below forbids).
#
# THE EXCEPTIONS FILE IS A RATCHET, NOT A SKIP-LIST (test/DOC-LINK-EXCEPTIONS.txt):
# some dead references are legitimate HISTORY (PLAN-ARCHIVE.md, archive/**,
# bootstrap logs narrating a past where compiler/typecheck.mdk genuinely
# existed) and must be allowed. But an exceptions file that never gets
# checked itself just becomes a landfill (see the extern catalog's
# "accidental fix" principle, and how test/ported/ + diff_compiler_lint_multi
# sat silently skipped-and-failing for months). So:
#   - a REF exception (a specific dead target path) that NOW EXISTS on disk
#     is a FAILURE: the maintainer must delete that line.
#   - a FILE exception naming one exact citing file that NO LONGER EXISTS is
#     a FAILURE for the same reason (mirrors
#     diff_compiler_ci_shard_coverage.sh's "ledger names a gate that doesn't
#     exist" check).
#
# NEVER SILENTLY NO-OP: this gate prints how many references it checked, and
# checking ZERO references is a FAILURE (exit 1), not a quiet pass — exactly
# the "0 failed on a fresh clone" bug class this repo has been bitten by
# before (a bash-only gate that dash couldn't parse; an empty fixture glob).
# Run BOTH `sh` and `dash` explicitly against this script — dash is what
# /bin/sh actually is on this box, and a previous gate here sat "skipped"
# for months because it silently only ever ran under bash.
#
# Usage:  sh test/check_doc_links.sh
# Exit:   0 every reference resolves (modulo test/DOC-LINK-EXCEPTIONS.txt);
#         1 a dead reference with no exception, a stale exception, or zero
#           references checked (harness bug).
set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
EXC="$ROOT/test/DOC-LINK-EXCEPTIONS.txt"
cd "$ROOT" || exit 1

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

command -v git >/dev/null 2>&1 || { echo "FAIL: git not found (needed to enumerate the tracked citing corpus)"; exit 2; }
command -v awk >/dev/null 2>&1 || { echo "FAIL: awk not found"; exit 2; }

# ── 1. Enumerate every citing file: tracked, or untracked and not ignored. ──
# A page is checked before `git add`, not first in CI (MedakaLang/medaka#5334).
repo_files() { # [pathspec...] -> tracked and untracked unignored paths, once each
  { git ls-files "$@"; git ls-files --others --exclude-standard "$@"; } | sort -u
}

# git ls-files (not `find`) so gitignored/generated trees (playground/dist,
# node_modules, …) never enter the corpus, and so a filename containing
# spaces comes through as a whole line, not word-split. No tracked markdown
# file has a space in its name today (docs/guide/ dropped its space-named
# chapters; derive with `git ls-files '*.md' | grep ' '`), but the corpus is
# git's to shape, not this gate's, so the read stays space-safe.
#
# test/snapshots/** is EXCLUDED: it is the diff_compiler_snapshot_frontend_test.mdk
# golden corpus — literal `.mdk` SOURCE dumped verbatim inside a "# SOURCE"
# fenced section per file (see AGENTS.md's snapshot-check target), not prose
# documentation. It is a real hazard for this gate specifically: single
# lines up to 15KB, at repo-wide-source-code density of `[`/`]`/`(`/`)`, which
# turned the tier-1/tier-2 extraction loops' substr-and-continue scan
# quadratic on THAT corpus alone (2+ CPU-minutes measured, still climbing,
# on a single 15KB line) — a real, reproduced hang, not a hypothetical. That
# corpus is 100% .md (derive: `git ls-files 'test/snapshots/*' | sed
# 's/.*\.//' | sort -u`), so this one exclusion still covers it now that .sh,
# .mdk and .txt are in the corpus too; the widened extensions carry no
# comparable corpus (the densest single line among them is
# test/parse_error_loc_fixtures/deep_bracket_nesting_cap.mdk's 40KB of `[`,
# which matches NEITHER tier and so costs one linear regex scan, not a
# retry loop).
#
# The two dead-path LEDGERS are excluded for a different reason: their whole
# content is, by construction, a list of paths that do NOT exist — this gate's
# own test/DOC-LINK-EXCEPTIONS.txt and its sibling's
# test/AGENT-DOC-SYMBOL-EXCEPTIONS.txt. Scanning them would make every
# exception cite its own excused path, and each new REF line would need a
# second REF line to excuse the first. Neither file is documentation citing a
# path; both are inventories of paths already known dead.
repo_files '*.md' '*.sh' '*.mdk' '*.txt' \
  ':!:test/snapshots/**' \
  ':!:test/DOC-LINK-EXCEPTIONS.txt' \
  ':!:test/AGENT-DOC-SYMBOL-EXCEPTIONS.txt' > "$WORK/citing_files.txt"

if [ ! -s "$WORK/citing_files.txt" ]; then
  echo "FAIL: git ls-files found NOTHING to scan (harness bug — wrong cwd, or repo has no docs/sources)"
  exit 1
fi

# ── 1b. Derive the tier-2 prefix set. ───────────────────────────────────────
# Two halves. The fixed half is the roots that are NOT projects: the compiler
# itself, the stdlib, the test harness, the C runtime, the playground. The
# derived half is every manifest-bearing project, by the SAME rule
# test/diff_compiler_project_enrolment.sh:84 and test/preflight.sh's generic
# arm use — `test/` and `compiler/` manifests are fixtures and the compiler's
# own project file, not separate projects. awk cannot run `git ls-files`
# mid-program cleanly, so the alternation is built here and passed in with -v.
PROJECT_ROOTS="$(git ls-files '*medaka.toml' 2>/dev/null \
  | grep -v '^test/' | grep -v '^compiler/' \
  | sed 's|/medaka\.toml$||' | sort -u)"

PREFIX_ALT="$(printf 'compiler\nstdlib\ntest\nruntime\nplayground\ndocs\n%s\n' "$PROJECT_ROOTS" \
  | grep -v '^$' | sort -u | tr '\n' '|' | sed 's/|$//')"

if [ -z "$PREFIX_ALT" ]; then
  echo "FAIL: derived an EMPTY tier-2 prefix set (harness bug — git ls-files failed?)"
  exit 1
fi

# ── 2. Extract every reference (link + bare cited path) from every file. ────
# One pass, in awk, reading filenames from citing_files.txt via getline (NOT as
# ARGV — filenames with spaces would word-split there). Output TSV:
#   citing_file <TAB> line <TAB> kind <TAB> raw_target <TAB> resolved_path
# resolved_path is always relative to $ROOT, normalized (./ and ../ collapsed).
awk -v LISTFILE="$WORK/citing_files.txt" -v PREFIX_ALT="$PREFIX_ALT" \
    -v PROJECT_ROOTS_S="$(printf '%s' "$PROJECT_ROOTS" | tr '\n' ' ')" '
function dirnameOf(p,    n, parts, i, res) {
  n = split(p, parts, "/")
  if (n <= 1) return "."
  res = parts[1]
  for (i = 2; i < n; i++) res = res "/" parts[i]
  return res
}

function normalize(p,    n, parts, out, oi, i, res) {
  n = split(p, parts, "/")
  oi = 0
  for (i = 1; i <= n; i++) {
    if (parts[i] == "" || parts[i] == ".") continue
    if (parts[i] == "..") {
      if (oi > 0 && out[oi] != "..") { oi--; } else { out[++oi] = ".."; }
    } else {
      out[++oi] = parts[i]
    }
  }
  res = ""
  for (i = 1; i <= oi; i++) res = (res == "" ? out[i] : res "/" out[i])
  return res
}

function emit(fname, lineno, kind, target, resolved, alt) {
  printf "%s\t%d\t%s\t%s\t%s\t%s\n", fname, lineno, kind, target, normalize(resolved),
         (alt == "" ? "" : normalize(alt))
}

# The root-relative citation convention is a REPO-ROOT convention, and it stops
# holding one directory down: inside sqlite/, a comment naming a script under
# its own "test/" directory means sqlite/test/sql_oracle.sh, not a script at
# the repo root — 17 such citations across sqlite/ alone. So a citation in a file that
# lives inside a manifest-bearing project gets a SECOND acceptable resolution,
# relative to that project root, and counts as live if either resolves. This is
# deliberately permissive: the text alone cannot say which convention its author
# meant, and inventing a dead reference is worse than missing one.
function projectRootOf(fname,    i, r) {
  for (i = 1; i <= N_PROJ; i++) {
    r = PROJ[i]
    if (substr(fname, 1, length(r) + 1) == r "/") return r
  }
  return ""
}

function handleLink(fname, lineno, target,    frag, dir) {
  if (target ~ /^https?:\/\//) return
  if (target ~ /^mailto:/) return
  if (target ~ /^#/) return
  # A raw SPACE in a link target means this is not a link. Markdown requires a
  # space to be %20-escaped or the target wrapped in <>, so a "](...)" span with
  # a bare space is prose that merely LOOKS like a link — in this repo that is
  # the math notation in DICT-SEMANTICS.md (two spans, both with a space). Excusing
  # those in the exceptions file would be excusing a PARSING BUG; drop them here
  # instead. (Verified against the corpus: these two spans are the ONLY
  # space-bearing link targets. The space-named guide chapters — whose
  # angle-bracketed cross-links this rule USED to drop unchecked — were
  # renamed to space-free slugs, so this exclusion loses no real reference.
  # NOTE: this comment lives inside a single-quoted awk program; an
  # apostrophe here ENDS that quote and breaks the script.)
  if (target ~ /[ \t]/) return
  # An ellipsis-elided path ("compiler/.../resolve.mdk") is prose shorthand for
  # "somewhere under compiler/", not a citation of a real file. Same reasoning.
  if (target ~ /\.\.\./) return
  frag = index(target, "#")
  if (frag > 0) target = substr(target, 1, frag - 1)
  if (match(target, /:[0-9]+$/)) target = substr(target, 1, RSTART - 1)
  if (target == "") return
  if (target ~ /^\//) {
    emit(fname, lineno, "LINK", target, substr(target, 2))
  } else {
    dir = dirnameOf(fname)
    emit(fname, lineno, "LINK", target, (dir == "." ? target : dir "/" target))
  }
}

function handleBare(fname, lineno, target,    proj) {
  # Same ellipsis rule as handleLink: "compiler/.../resolve.mdk" is prose.
  if (target ~ /\.\.\./) return
  proj = projectRootOf(fname)
  emit(fname, lineno, "BARE", target, target, (proj == "" ? "" : proj "/" target))
}

# PROSE, in a source file, lives in comments. A repo-relative path appearing in
# EXECUTABLE text is not a citation of that path — it is an argument, and if it
# is wrong the script or program fails on its own. Worse, a gate self-test
# routinely builds a SYNTHETIC tree mirroring the repo layout
# (the pds/test/ trees pds/test/vector_provenance_test.mdk writes
# into a scratch root), and none of those paths is meant to exist here. So for a source
# file this returns only the comment tail: after the first `#` for shell. A
# .txt file is prose end to end and a .md file is handled by its own rules, so
# both keep the whole line.
#
# Medaka has TWO comment forms: the line comment `--` handled below, and the
# block comment `{- ... -}` (the doc-comment register — every compiler module
# header uses `{- | ... -}`). A block comment can span lines, so MDK_IN_BLOCK
# is a global carried across calls, reset per citing file at the file-loop
# start below. Nesting is not a concern (Medaka block comments do not nest),
# and the doc-comment `|` marker needs no special handling — it is just text
# to the tier-2 path scanner that consumes this functions return value.
# (NOTE: this comment lives inside a single-quoted awk program; an apostrophe
# here ENDS that quote and breaks the script.)
function proseOf(mode, line,    at, rest, out, openAt, closeAt, dashAt) {
  if (mode == "sh") {
    at = index(line, "#")
    return (at == 0) ? "" : substr(line, at + 1)
  }
  if (mode == "mdk") {
    out = ""
    rest = line
    while (length(rest) > 0) {
      if (MDK_IN_BLOCK) {
        closeAt = index(rest, "-}")
        if (closeAt == 0) {
          out = out " " rest
          rest = ""
        } else {
          out = out " " substr(rest, 1, closeAt - 1)
          rest = substr(rest, closeAt + 2)
          MDK_IN_BLOCK = 0
        }
        continue
      }
      openAt = index(rest, "{-")
      dashAt = index(rest, "--")
      if (openAt > 0 && (dashAt == 0 || openAt < dashAt)) {
        rest = substr(rest, openAt + 2)
        MDK_IN_BLOCK = 1
        continue
      }
      if (dashAt > 0) {
        out = out " " substr(rest, dashAt + 2)
      }
      rest = ""
    }
    return out
  }
  return line
}

function processLine(fname, lineno, line, mode,    isMarkdown, work, target, scrub, work2, mstart, mlen) {
  isMarkdown = (mode == "md")
  # ---- tier 1: relative markdown links ----
  # RSTART/RLENGTH are GLOBAL awk specials, clobbered by ANY nested match()
  # call — and handleLink() below makes one (for the trailing ":NNN" strip).
  # Save them to locals BEFORE calling out, or the advance below
  # (`work = substr(work, RSTART + RLENGTH)`) reads the INNER matches
  # RSTART/RLENGTH instead of the outer ones: a failed inner match() sets
  # RSTART=0/RLENGTH=-1, so `work` never shrinks and this spins forever.
  # (Reproduced: 99%-CPU infinite loop, millions of duplicate rows, on the
  # very first file with 2+ markdown links across different lines.)
  if (isMarkdown) {
    work = line
    while (match(work, /\]\([^)]+\)/)) {
      mstart = RSTART; mlen = RLENGTH
      target = substr(work, mstart + 2, mlen - 3)
      handleLink(fname, lineno, target)
      work = substr(work, mstart + mlen)
    }
  }

  # ---- tier 2: bare cited source paths ----
  # Scrub out link-parens targets (already checked above, and resolved by a
  # DIFFERENT rule — dir-relative, not root-relative — so re-matching them
  # here would apply the wrong resolution and could double-report) and full
  # URLs (a github.com/.../compiler/foo.mdk fragment inside an http(s) link
  # is not a citation of OUR compiler/foo.mdk).
  scrub = proseOf(mode, line)
  if (scrub == "") return
  if (isMarkdown) gsub(/\]\([^)]*\)/, "]", scrub)
  gsub(/https?:\/\/[^ \t)]+/, "", scrub)

  # Require a non-path char (or start-of-string) immediately before the
  # match, or a longer path whose TAIL happens to start with a tracked prefix
  # mis-truncates into a false match on a DIFFERENT, real path — e.g.
  # "docs/stdlib/index.md" would report as a citation of a nonexistent
  # index.md directly under stdlib/, and ".claude/dossier/…" style paths do
  # the same to any nested "test/".
  # Widening the prefix set makes this MORE load-bearing, not less: "sqlite"
  # is now a first-class prefix, so "sqlite/test/overflow_oracle.sh" is
  # matched whole at its own start (leftmost match wins) — but the same file
  # is what originally proved the truncation, and every non-prefix directory
  # containing one of these names still needs the guard. On a bad boundary,
  # retry one character later (work2 still strictly shrinks every iteration,
  # so this cannot loop forever).
  work2 = scrub
  while (length(work2) > 0 && match(work2, "(" PREFIX_ALT ")/[A-Za-z0-9_./-]+\\.(mdk|sh|c|md|txt|toml|yml)")) {
    mstart = RSTART; mlen = RLENGTH
    if (mstart > 1 && substr(work2, mstart - 1, 1) ~ /[A-Za-z0-9_.\/-]/) {
      work2 = substr(work2, mstart + 1)
      continue
    }
    # The SAME rule at the other end. The extension alternation has no trailing
    # anchor, so a citation of "stdlib/guide.css" matched only through its
    # ".c" and was reported as a dead C file; three pds/test/vectors/*.csv
    # rows reported the same way. A word character after the extension means
    # the extension is not where the path ended.
    if (substr(work2, mstart + mlen, 1) ~ /[A-Za-z0-9_]/) {
      work2 = substr(work2, mstart + 1)
      continue
    }
    target = substr(work2, mstart, mlen)
    handleBare(fname, lineno, target)
    work2 = substr(work2, mstart + mlen)
  }
}

BEGIN {
  N_PROJ = split(PROJECT_ROOTS_S, PROJ, " ")
  while ((getline fname < LISTFILE) > 0) {
    mode = "txt"
    if (fname ~ /\.md$/)  mode = "md"
    if (fname ~ /\.sh$/)  mode = "sh"
    if (fname ~ /\.mdk$/) mode = "mdk"
    MDK_IN_BLOCK = 0
    lineno = 0
    while ((getline line < fname) > 0) {
      lineno++
      processLine(fname, lineno, line, mode)
    }
    close(fname)
  }
}
' > "$WORK/refs.tsv"

# ── 2b. Tier 3: bare gate and fixture names. ────────────────────────────────
# `diff_compiler_foo.sh` or `foo_fixtures/` with no directory is how a gate is
# usually named in prose, and tier 2 never sees it. Read in the documents that
# tell a reader what to run today; design records, findings, the archive and the
# dated survey docs/ops/TESTING-INVENTORY.md name gates as they were. A backticked name of one of these shapes must belong to a
# tracked file, a tracked directory, or a gate in test/gates.toml:
#
#   diff_compiler_* bootstrap_* selfcompile_*   with or without .sh, or a glob
#   <name>.sh    <name>_fixtures/
#
# The probe names three things that do not exist, so a tier that stopped reading
# fails instead of passing.
repo_files '*AGENTS.md' '.claude/*.md' 'docs/ops/*.md' 'docs/spec/*.md' 'test/*README.md' \
  ':!:test/snapshots/**' ':!:sqlite*/**' ':!:docs/spec/archive/**' \
  ':!:docs/ops/TESTING-INVENTORY.md' > "$WORK/gate_docs.txt"
NAME_PROBE="$WORK/name_probe.md"
printf '%s\n' '`run_gates.sh`, `diff_compiler_no_such_gate.sh`, `no_such_fixtures/`' \
  'Run `sh test/run_gates.sh diff_compiler_no_such_*` first.' > "$NAME_PROBE"
printf '%s\n' "$NAME_PROBE" >> "$WORK/gate_docs.txt"
repo_files > "$WORK/tracked.txt"
LC_ALL=C awk -v TRACKED="$WORK/tracked.txt" -v DOCS="$WORK/gate_docs.txt" '
function known(tok,    stem, k) {
  if (tok ~ /\*$/) {
    stem = substr(tok, 1, length(tok) - 1)
    for (k in gate) if (index(k, stem) == 1) return 1
    return 0
  }
  if (tok ~ /\/$/) return (substr(tok, 1, length(tok) - 1) in dir)
  stem = tok
  sub(/\.sh$/, "", stem)
  return (tok in base) || (stem in gate)
}
function readSpan(fname, lineno, span,    before, after, tok) {
  while (match(span, /[A-Za-z0-9_]+(\.sh|\/|\*)?/)) {
    before = substr(span, RSTART - 1, 1)
    if (RSTART == 1) before = ""
    tok = substr(span, RSTART, RLENGTH)
    span = substr(span, RSTART + RLENGTH)
    after = substr(span, 1, 1)
    # A longer path is tier 2, and a placeholder or an alternation is no name.
    if (before ~ /[.\/*}>$-]/ || after ~ /[A-Za-z0-9_.{<*-]/) {
      if (after != "." || span ~ /^\.[A-Za-z0-9]/) continue
    }
    if (tok ~ /^(diff_compiler|bootstrap|selfcompile)_[a-z0-9_]+(\.sh|\*)?$/ || \
        tok ~ /^[a-z0-9_]+\.sh$/ || tok ~ /^[a-z0-9_]+_fixtures\/$/)
      printf "%s\t%d\tNAME\t%s\t%s\t\n", fname, lineno, tok, (known(tok) ? "test" : "test/" tok)
  }
}
BEGIN {
  while ((getline p < TRACKED) > 0) {
    n = split(p, part, "/")
    for (i = 1; i < n; i++) dir[part[i]] = 1
    b = part[n]; base[b] = 1
    if (sub(/(_test\.mdk|\.sh)$/, "", b)) gate[b] = 1
  }
  while ((getline line < "test/gates.toml") > 0)
    if (line ~ /^name = "/) { split(line, part, "\""); gate[part[2]] = 1 }
  while ((getline fname < DOCS) > 0) {
    lineno = 0
    while ((getline line < fname) > 0) {
      lineno++
      n = split(line, part, "`")
      for (i = 2; i <= n; i += 2) readSpan(fname, lineno, part[i])
    }
    close(fname)
  }
}
' > "$WORK/names.tsv"
PROBE_DEAD="$(awk -F '\t' -v p="$NAME_PROBE" '$1 == p && $5 != "test"' "$WORK/names.tsv" | wc -l | tr -d ' ')"
if [ "$PROBE_DEAD" -ne 3 ]; then
  echo "FAIL: the bare-name control names 3 gates and fixtures that do not exist and $PROBE_DEAD came out dead"
  exit 1
fi
awk -F '\t' -v p="$NAME_PROBE" '$1 != p' "$WORK/names.tsv" >> "$WORK/refs.tsv"

TOTAL_REFS="$(wc -l < "$WORK/refs.tsv" | tr -d ' ')"
TOTAL_FILES="$(wc -l < "$WORK/citing_files.txt" | tr -d ' ')"

if [ "$TOTAL_REFS" -eq 0 ]; then
  echo "FAIL: checked ZERO references across $TOTAL_FILES citing files — this is a HARNESS failure"
  echo "      (extraction found nothing at all; a fresh clone must never report 0 checked as a pass)."
  exit 1
fi

# ── 3. Load the exceptions ledger. ──────────────────────────────────────────
# Two kinds, TAB-separated:  KIND <TAB> pattern <TAB> reason
#   FILE  pattern is a citing-file shell glob (matched against the file's
#         git-relative path with `case`) — every dead reference found while
#         scanning a MATCHING file is excused. Use for whole historical docs.
#   REF   pattern is an exact resolved target path (root-relative, as this
#         gate normalizes it) — every citation of that exact dead target is
#         excused, in any file but a skill's. Use for one-off stale paths in
#         living docs. A skill is run as it is written, so a path in one that
#         does not exist is a broken step, whatever history the path has.
: > "$WORK/exc_file.tsv"
: > "$WORK/exc_ref.tsv"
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
      FILE) printf '%s\t%s\n' "$pattern" "$reason" >> "$WORK/exc_file.tsv" ;;
      REF)  printf '%s\t%s\n' "$pattern" "$reason" >> "$WORK/exc_ref.tsv" ;;
      *)
        echo "FAIL: $EXC has an unknown exception kind '$kind' (want FILE or REF): $pattern"
        exit 1
        ;;
    esac
  done < "$EXC"
fi
N_EXC_FILE="$(wc -l < "$WORK/exc_file.tsv" | tr -d ' ')"
N_EXC_REF="$(wc -l < "$WORK/exc_ref.tsv" | tr -d ' ')"

# Every exception that actually excuses a real dead reference gets its key
# recorded here. Anything in the ledger that never shows up in this file is an
# ORPHAN — see step 5b.
: > "$WORK/exc_hits.tsv"

is_file_excused() {
  # $1 = citing file path. Prints "<pattern>\t<reason>" and returns 0 if excused.
  citing="$1"
  while IFS="$(printf '\t')" read -r pat reason; do
    [ -z "$pat" ] && continue
    case "$citing" in
      $pat) printf '%s\t%s\n' "$pat" "$reason"; return 0 ;;
    esac
  done < "$WORK/exc_file.tsv"
  return 1
}

is_skill() {
  case "$1" in
    .claude/skills/*) return 0 ;;
  esac
  return 1
}

is_ref_excused() {
  # $1 = resolved target path. Prints "<pattern>\t<reason>" and returns 0 if excused.
  awk -F '\t' -v want="$1" '$1 == want { print $1 "\t" $2; found=1; exit } END { exit !found }' "$WORK/exc_ref.tsv"
}

# ── 4. Check every reference against disk, applying exceptions. ─────────────
DEAD=0
LIVE=0
EXCUSED_HISTORY=0
EXCUSED_TODO=0

while IFS="$(printf '\t')" read -r fname lineno kind target resolved alt; do
  if [ -e "$resolved" ]; then
    LIVE=$((LIVE + 1))
    continue
  fi
  # The project-relative second chance (see projectRootOf in the awk above).
  if [ -n "${alt:-}" ] && [ -e "$alt" ]; then
    LIVE=$((LIVE + 1))
    continue
  fi
  hit=""
  if hit="$(is_file_excused "$fname")"; then
    hitkind=FILE
  elif ! is_skill "$fname" && hit="$(is_ref_excused "$resolved")"; then
    hitkind=REF
  else
    hit=""
  fi
  if [ -n "$hit" ]; then
    # hit is "<pattern>\t<reason>"; record the key so step 5b can tell which
    # ledger lines actually earned their place on THIS run.
    hitpat="${hit%%	*}"
    reason="${hit#*	}"
    printf '%s\t%s\n' "$hitkind" "$hitpat" >> "$WORK/exc_hits.tsv"
    case "$reason" in
      TODO\(docs-cleanup\)*) EXCUSED_TODO=$((EXCUSED_TODO + 1)) ;;
      *)                     EXCUSED_HISTORY=$((EXCUSED_HISTORY + 1)) ;;
    esac
    continue
  fi
  DEAD=$((DEAD + 1))
  echo "$fname:$lineno: DEAD -> $resolved (cited as \`$target\`)"
done < "$WORK/refs.tsv"

# ── 4b. A skill's command names a program that can read its file. ───────────
# `bash test/foo_test.mdk` names a file that exists and fails on its first line.
# The probe holds one such command, so a pattern that stopped matching fails.
SHELLED='(^|[^A-Za-z0-9_./-])(ba|da)?sh +[^ ]+\.mdk([^A-Za-z0-9_]|$)'
printf 'bash test/a_test.mdk   # a comment\n' > "$WORK/shelled_probe.md"
if ! grep -Eq "$SHELLED" "$WORK/shelled_probe.md"; then
  echo "FAIL: the shell-of-a-Medaka-file control came out clean"
  exit 1
fi
repo_files '.claude/skills/*.md' | while IFS= read -r skill; do
  grep -En "$SHELLED" "$skill" | sed "s|^|$skill:|"
done > "$WORK/shelled.txt"
while IFS= read -r hit; do
  DEAD=$((DEAD + 1))
  echo "$hit: a shell cannot run a Medaka file; use \`./medaka test\` or \`./medaka gate run\`"
done < "$WORK/shelled.txt"

# ── 5. Ratchet: a stale exception is an ERROR, not a free pass forever. ─────
STALE=0

# REF exceptions: if the path now exists on disk, the reference is no longer
# dead — the exception line is stale and must be deleted, or it will hide a
# FUTURE real regression at that same path forever.
if [ -s "$WORK/exc_ref.tsv" ]; then
  while IFS="$(printf '\t')" read -r pat reason; do
    [ -z "$pat" ] && continue
    if [ -e "$pat" ]; then
      echo "FAIL: STALE REF EXCEPTION — '$pat' now EXISTS on disk (reason on file: $reason)"
      echo "      Delete this line from $EXC — the reference it excused is no longer dead."
      STALE=$((STALE + 1))
    fi
  done < "$WORK/exc_ref.tsv"
fi

# FILE exceptions naming one exact file (no glob metacharacters): if that
# file no longer exists at all, the ledger entry outlived the doc it was
# excusing and is dead weight (mirrors diff_compiler_ci_shard_coverage.sh's
# "ledger names a gate that doesn't exist" check).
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

# ── 5b. Ratchet, second half: an exception that excuses NOTHING is an ORPHAN. ─
#
# "The path now exists" is only HALF of "this exception is no longer needed".
# The other half is "NO DOCUMENT CITES THAT PATH ANYMORE" — and without this
# check the ledger cannot notice it. This has already bitten: a docs-cleanup PR
# fixed the add-language-feature skill by REMOVING its citation of
# test/diff_compiler_roundtrip.sh. The file still does not exist, so the
# "now exists" check above stays silent — yet the ledger still carried a line
# whose reason string said "cited by the live add-language-feature skill",
# which had become a LIE that nothing would ever report.
#
# That is precisely the skip-list rot this ledger exists to prevent: as the
# docs-cleanup work drains these paths, EVERY drained entry would become a
# silent orphan and most of the ledger would end up fiction. So an exception
# must ACTIVELY EARN ITS PLACE on every run: the path is still dead AND
# something still cites it. When either stops being true, the line must go.
if [ -s "$WORK/exc_ref.tsv" ]; then
  while IFS="$(printf '\t')" read -r pat reason; do
    [ -z "$pat" ] && continue
    [ -e "$pat" ] && continue   # already reported as STALE above; don't double-report
    if ! awk -F '\t' -v want="$pat" '$1 == "REF" && $2 == want { found=1; exit } END { exit !found }' "$WORK/exc_hits.tsv"; then
      echo "FAIL: ORPHAN REF EXCEPTION — '$pat' is no longer cited by ANY document (reason on file: $reason)"
      echo "      Delete this line from $EXC — nothing references that path anymore, so the"
      echo "      exception excuses nothing and its reason string is now fiction."
      STALE=$((STALE + 1))
    fi
  done < "$WORK/exc_ref.tsv"
fi

# The same principle applies to a whole-file exception: if the doc it names no
# longer contains a SINGLE dead reference, the blanket excuse is dead weight —
# and worse, it would silently keep excusing any FUTURE rot in that file.
if [ -s "$WORK/exc_file.tsv" ]; then
  while IFS="$(printf '\t')" read -r pat reason; do
    [ -z "$pat" ] && continue
    if ! awk -F '\t' -v want="$pat" '$1 == "FILE" && $2 == want { found=1; exit } END { exit !found }' "$WORK/exc_hits.tsv"; then
      echo "FAIL: ORPHAN FILE EXCEPTION — '$pat' no longer has a single dead reference (reason on file: $reason)"
      echo "      Delete this line from $EXC — the blanket excuse is unnecessary, and leaving it"
      echo "      in place would silently excuse any FUTURE rot in that file."
      STALE=$((STALE + 1))
    fi
  done < "$WORK/exc_file.tsv"
fi

# ── 5c. Control: an untracked page is read, an ignored one is not. ──────────
# This script over a scratch repository whose only dead references are in an
# uncommitted page, an ignored one and a skill.
if [ -z "${DOC_LINKS_IN_CONTROL:-}" ]; then
  CTL="$WORK/control"
  mkdir -p "$CTL/test" "$CTL/docs"
  cp "$ROOT/test/check_doc_links.sh" "$CTL/test/check_doc_links.sh"
  printf 'IGNORED.md\n' > "$CTL/.gitignore"
  printf '[a page](docs/NEW.md)\n' > "$CTL/README.md"
  # A REF exception excuses a page, and not a skill.
  mkdir -p "$CTL/.claude/skills/a"
  printf 'REF\ttest/gone.sh\thistory\n' > "$CTL/test/DOC-LINK-EXCEPTIONS.txt"
  printf 'Once `test/gone.sh`.\n' > "$CTL/docs/OLD.md"
  printf 'sh test/gone.sh\n' > "$CTL/.claude/skills/a/SKILL.md"
  # The bare-name control of step 2b counts on run_gates.sh being a real script.
  : > "$CTL/test/gates.toml"; : > "$CTL/test/run_gates.sh"
  git -C "$CTL" init -q && git -C "$CTL" add .gitignore README.md || exit 2
  printf 'See `docs/absent.md`.\n' > "$CTL/docs/NEW.md"
  printf 'See `docs/unseen.md`.\n' > "$CTL/docs/IGNORED.md"
  DOC_LINKS_IN_CONTROL=1 sh "$CTL/test/check_doc_links.sh" > "$WORK/control.out" 2>&1
  CTL_RC=$?
  if [ "$CTL_RC" -ne 1 ] || ! grep -q '^docs/NEW.md:1: DEAD -> docs/absent.md ' "$WORK/control.out" \
    || ! grep -q '^.claude/skills/a/SKILL.md:1: DEAD -> test/gone.sh ' "$WORK/control.out" \
    || grep -q 'OLD.md:' "$WORK/control.out" \
    || grep -q 'IGNORED.md:' "$WORK/control.out"; then
    echo "FAIL: control — an untracked page's dead reference must be reported and an ignored page's not, and a REF exception must excuse a page and not a skill (exit $CTL_RC):"
    sed 's/^/    /' "$WORK/control.out"
    exit 1
  fi
fi

# ── 6. Report. ────────────────────────────────────────────────────────────
echo
echo "checked $TOTAL_REFS references across $TOTAL_FILES citing files (.md .sh .mdk .txt)"
echo "  live:    $LIVE"
echo "  excused: $((EXCUSED_HISTORY + EXCUSED_TODO))  ($EXCUSED_HISTORY legitimate history, $EXCUSED_TODO TODO(docs-cleanup) stale paths)"
echo "  dead:    $DEAD"
if [ "$STALE" -gt 0 ]; then
  echo "  stale exceptions: $STALE"
fi

if [ "$DEAD" -gt 0 ] || [ "$STALE" -gt 0 ]; then
  echo
  echo "FAIL: $DEAD dead reference(s), $STALE stale exception(s). See above."
  exit 1
fi

echo
echo "PASS: every reference resolves (modulo $((N_EXC_FILE + N_EXC_REF)) exception(s) in $EXC)."
exit 0
