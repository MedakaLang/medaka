#!/usr/bin/env bash
# build_reference_docs.sh — render docs/reference/*.md, and the reference pages
# that live elsewhere in the repository, into a staging directory of HTML pages:
# the published "Reference" section.
#
# The fourth thin entry point over playground/render_docs.mjs, beside
# build_guide.sh, build_advanced_docs.sh and build_stdlib_docs.sh.
#
#   bash playground/build_reference_docs.sh              # docs/reference -> playground/site-reference
#   bash playground/build_reference_docs.sh <src> <out>  # any destination
#
# ADDING A PAGE. A page written for the site is a docs/reference/*.md file and
# appears by existing. A page whose source belongs somewhere else gets a --page
# line below, as the syntax reference does; the generated lint rules and a set of
# diagnostic pages join the same way. Then link it from docs/reference/index.md,
# and give the other builders a --route line if their pages link to its source, so
# that those links stay on the site.
#
# Most of the syntax reference is fragments, so --no-run-links: a note under every
# one of them that it is not a program would say nothing.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

SRC="${1:-$REPO_ROOT/docs/reference}"
OUT="${2:-$SCRIPT_DIR/site-reference}"

exec node "$SCRIPT_DIR/render_docs.mjs" \
  --src "$SRC" \
  --out "$OUT" \
  --page syntax=docs/spec/SYNTAX.md \
  --title "Medaka Reference" \
  --repo-root "$REPO_ROOT" \
  --no-run-links \
  --no-pager \
  --site-url "https://medaka-lang.dev/reference" \
  --og-image "https://medaka-lang.dev/og-card.png" \
  --og-image-alt "Medaka, a practical functional language." \
  --sibling "guide=../guide" \
  --sibling-exclude "guide=OUTLINE.md" \
  --sibling "advanced=../advanced" \
  --sibling "stdlib=../stdlib" \
  --sibling-exclude "stdlib=STDLIB.md,FP-STDLIB-DESIGN.md,P1-STDLIB-DESIGN.md"
