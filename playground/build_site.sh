#!/usr/bin/env bash
# build_site.sh — assemble a deployable static site folder for the Medaka playground.
#
#   bash playground/build_site.sh             # the site to deploy
#   bash playground/build_site.sh --preview   # any tree: CI, a branch, a look at an edit
#
# Every page names the commit it was built from, so without --preview the tree has
# to BE that commit, and the commit has to be on main: the script refuses a dirty
# tree, and a HEAD that is not an ancestor of origin/main. site/build.json records
# which of the two it was, and deploy_cloudflare.sh publishes a preview only to a
# preview address.
#
# Produces playground/site/ containing exactly what a static CDN needs:
#   index.html  404.html  with the site's header filled in
#   favicon.svg  og-card.png
#   theme.css  site.css  docs.js  shared by every page
#   search.html  search.js  search_rank.mjs  search-index.json   /search
#   sitemap.xml  llms.txt  build.json
#   main.js
#   editor.js  medaka_lang.js  medaka_tokenizer.js  diagnostics_map.js
#   language-worker.js
#   compile.mjs
#   compiler-worker.js
#   worker.js
#   vendor/wat2wasm/wat2wasm.js
#   vendor/wat2wasm/wat2wasm_bg.wasm
#   vendor/wat2wasm/wat2wasm.d.ts   (if present)
#   vendor/codemirror/codemirror.js
#   dist/playground.wasm
#   dist/runtime.mdk  dist/core.mdk
#   dist/core.mdki  dist/compiler_fingerprint.txt  prelude interface + its compiler identity
#   dist/<m>.mdk      for every browser-vfs module (stdlib and playground-local)
#   dist/stdlib_modules.json  stdlib ids
#   dist/playground_modules.json  playground-local ids
#   guide/<chapter>.html  one page per docs/guide/*.md (OUTLINE.md excluded)
#   guide/<chapter>.md    the page's Markdown, links resolved (every doc set has these)
#   guide/guide.css
#   advanced/<chapter>.html  one page per docs/advanced/*.md
#   advanced/guide.css
#   stdlib/<module>.html  one page per docs/stdlib/*.md (the three design notes
#                         build_stdlib_docs.sh excludes are not published)
#   stdlib/guide.css
#   reference/<page>.html  docs/reference/*.md and the --page lines of build_reference_docs.sh
#   blog/<post>.html  one page per docs/blog/*.md
#   _headers          Cloudflare Pages header rules
#
# Runs build_playground_wasm.sh first if dist/playground.wasm is missing.
# Runs build_guide.sh to render the guide straight into site/guide/,
# build_advanced_docs.sh to render the advanced topics into site/advanced/, and
# build_stdlib_docs.sh to render the stdlib reference into site/stdlib/.
# playground/site/ is gitignored — do NOT commit it.
#
# Deploy: upload playground/site/ to any static host (GitHub Pages, Cloudflare
# Pages, Netlify, etc.) with no server-side logic needed.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
SITE="$SCRIPT_DIR/site"
DIST="$SCRIPT_DIR/dist"

PREVIEW=false
case "${1:-}" in
  "") ;;
  --preview) PREVIEW=true ;;
  *) echo "usage: build_site.sh [--preview]" >&2; exit 2 ;;
esac

COMMIT="$(git -C "$ROOT" rev-parse HEAD)"
if [ "$PREVIEW" = false ]; then
  dirty="$(git -C "$ROOT" status --porcelain)"
  if [ -n "$dirty" ]; then
    echo "FAIL: the tree has changes that no commit holds:" >&2
    printf '%s\n' "$dirty" | head -20 >&2
    echo "Commit them and land them, or pass --preview to build a site that will not be deployed." >&2
    exit 1
  fi
  if ! git -C "$ROOT" merge-base --is-ancestor HEAD origin/main; then
    echo "FAIL: $COMMIT is not on origin/main (as of the last fetch; run: git fetch origin main)." >&2
    echo "Deploy from main, or pass --preview to build a site that will not be deployed." >&2
    exit 1
  fi
fi

# ── Build dist artifacts if missing ─────────────────────────────────────────
if [ ! -f "$DIST/playground.wasm" ] || [ ! -f "$DIST/stdlib_modules.json" ] || [ ! -f "$DIST/playground_modules.json" ] || [ ! -f "$DIST/UNICODE-LICENSE.txt" ]; then
  echo "[build_site] browser assets or module manifests not found — running build_playground_wasm.sh ..."
  bash "$SCRIPT_DIR/build_playground_wasm.sh"
fi

[ -f "$DIST/playground.wasm" ] || { echo "FAIL: dist/playground.wasm still missing after build"; exit 1; }
[ -f "$DIST/stdlib_modules.json" ] || { echo "FAIL: dist/stdlib_modules.json still missing after build"; exit 1; }
[ -f "$DIST/playground_modules.json" ] || { echo "FAIL: dist/playground_modules.json still missing after build"; exit 1; }
[ -f "$DIST/runtime.mdk" ]     || { echo "FAIL: dist/runtime.mdk missing"; exit 1; }
[ -f "$DIST/core.mdk" ]        || { echo "FAIL: dist/core.mdk missing"; exit 1; }
[ -f "$DIST/core.mdki" ]       || { echo "FAIL: dist/core.mdki missing"; exit 1; }
[ -f "$DIST/compiler_fingerprint.txt" ] || { echo "FAIL: dist/compiler_fingerprint.txt missing"; exit 1; }

# ── Assemble site/ ───────────────────────────────────────────────────────────
echo "[build_site] assembling $SITE ..."
rm -rf "$SITE"
mkdir -p "$SITE/vendor/wat2wasm" "$SITE/vendor/codemirror" "$SITE/dist"

# Static page + JS glue (editor modules included)
node "$SCRIPT_DIR/render_docs.mjs" --fill "$SCRIPT_DIR/index.html" "$SITE/index.html"
node "$SCRIPT_DIR/render_docs.mjs" --fill "$SCRIPT_DIR/404.html" "$SITE/404.html"
node "$SCRIPT_DIR/render_docs.mjs" --fill "$SCRIPT_DIR/search.html" "$SITE/search.html"
cp "$SCRIPT_DIR/search.js"           "$SITE/"
cp "$SCRIPT_DIR/search_rank.mjs"     "$SITE/"
cp "$SCRIPT_DIR/theme.css"           "$SITE/"
cp "$SCRIPT_DIR/site.css"            "$SITE/"
cp "$SCRIPT_DIR/docs.js"             "$SITE/"
cp "$SCRIPT_DIR/favicon.svg"         "$SITE/"
cp "$SCRIPT_DIR/og-card.png"         "$SITE/"
cp "$SCRIPT_DIR/main.js"             "$SITE/"
cp "$SCRIPT_DIR/editor.js"           "$SITE/"
cp "$SCRIPT_DIR/medaka_lang.js"      "$SITE/"
cp "$SCRIPT_DIR/medaka_tokenizer.js" "$SITE/"
cp "$SCRIPT_DIR/diagnostics_map.js"  "$SITE/"
cp "$SCRIPT_DIR/language-worker.js"  "$SITE/"
cp "$SCRIPT_DIR/compile.mjs"         "$SITE/"
cp "$SCRIPT_DIR/medaka_host.mjs"     "$SITE/"
cp "$SCRIPT_DIR/compiler-worker.js"  "$SITE/"
cp "$SCRIPT_DIR/worker.js"           "$SITE/"
cp "$SCRIPT_DIR/animation_protocol.mjs"   "$SITE/"
cp "$SCRIPT_DIR/animation_host.mjs"       "$SITE/"
cp "$SCRIPT_DIR/animation_controller.mjs" "$SITE/"
cp "$SCRIPT_DIR/canvas_renderer.mjs"      "$SITE/"
cp "$SCRIPT_DIR/compile_dispatcher.mjs"   "$SITE/"
cp "$SCRIPT_DIR/animation_examples.mjs"   "$SITE/"

# Committed wat2wasm assembler blob
cp "$SCRIPT_DIR/vendor/wat2wasm/wat2wasm.js"      "$SITE/vendor/wat2wasm/"
cp "$SCRIPT_DIR/vendor/wat2wasm/wat2wasm_bg.wasm" "$SITE/vendor/wat2wasm/"
[ -f "$SCRIPT_DIR/vendor/wat2wasm/wat2wasm.d.ts" ] && \
  cp "$SCRIPT_DIR/vendor/wat2wasm/wat2wasm.d.ts" "$SITE/vendor/wat2wasm/"

# Committed CodeMirror 6 single-ESM bundle (see build_editor.sh)
cp "$SCRIPT_DIR/vendor/codemirror/codemirror.js" "$SITE/vendor/codemirror/"

# Compiler wasm and browser-vfs sources.
#
# Copy EVERY .mdk build_playground_wasm.sh staged, not a hardcoded subset: the
# page fetches runtime.mdk + core.mdk *and* every module named by either manifest,
# so `import array` and `import animation` in a user program need their files. A
# hand-maintained list here silently drops modules added later — which is
# exactly how dist/array.mdk went missing and every `import` 404'd at Run time.
cp "$DIST/playground.wasm"     "$SITE/dist/"
cp "$DIST/stdlib_modules.json" "$SITE/dist/"
cp "$DIST/playground_modules.json" "$SITE/dist/"
cp "$DIST"/*.mdk               "$SITE/dist/"
cp "$DIST/UNICODE-LICENSE.txt" "$SITE/dist/"
cp "$DIST/core.mdki"           "$SITE/dist/"
cp "$DIST/compiler_fingerprint.txt" "$SITE/dist/"

# Cloudflare Pages `_headers` file — see the file itself for why this exists
# (routes /dist/*.mdk through Cloudflare's compressible-content-type list).
cp "$SCRIPT_DIR/_headers" "$SITE/"

# ── The guide (docs/guide/*.md -> site/guide/*.html) ─────────────────────────
#
# Rendered STRAIGHT INTO the deploy tree rather than into the playground/site-guide
# staging dir and copied: one output location means there is no second copy to go
# stale, and the renderer's default --root-url ("../") is already correct for this
# layout.
#
# build_guide.sh (and render_docs.mjs under it) needs only `node` and the
# committed marked bundle; no network, no npm install.
#
# $DIST is passed as the third argument so the renderer can withhold the ▶ button
# from a block importing a module this site does not ship — the page fetches each
# import as dist/<id>.mdk, so an unshipped one is a 404 at Run time no matter how
# well the block compiles natively. Safe to pass unconditionally here: dist/ is a
# hard prerequisite checked above.
echo "[build_site] rendering docs/guide -> $SITE/guide ..."
bash "$SCRIPT_DIR/build_guide.sh" "$ROOT/docs/guide" "$SITE/guide" "$SITE/dist"

# ── The advanced topics (docs/advanced/*.md -> site/advanced/*.html) ─────────
#
# Same shape as the guide block above, same reasons: rendered straight into the
# deploy tree, one directory below site/index.html so the renderer's default
# --root-url is already right, $DIST passed for the ▶-button check.
echo "[build_site] rendering docs/advanced -> $SITE/advanced ..."
bash "$SCRIPT_DIR/build_advanced_docs.sh" "$ROOT/docs/advanced" "$SITE/advanced" "$SITE/dist"

# ── The stdlib reference (docs/stdlib/*.md -> site/stdlib/*.html) ────────────
#
# Same shape as the guide block above, same reasons: rendered straight into the
# deploy tree (no staging copy to go stale), $DIST passed unconditionally for the
# ▶-button unshipped-import check.
#
# site/stdlib/*.html sits exactly one directory below site/index.html, the same
# depth as site/guide/*.html, so render_docs.mjs's default --root-url ("../") is
# already correct here and is deliberately not overridden.
#
# The published set is the GENERATED reference (docs/stdlib/index.md and its
# per-module pages). build_stdlib_docs.sh excludes the three hand-written design
# notes that share the directory; that exclusion list lives there, and the check
# below reads it back out rather than restating it.
echo "[build_site] rendering docs/stdlib -> $SITE/stdlib ..."
bash "$SCRIPT_DIR/build_stdlib_docs.sh" "$ROOT/docs/stdlib" "$SITE/stdlib" "$SITE/dist"

# ── The reference section (docs/reference/*.md -> site/reference/*.html) ─────
echo "[build_site] rendering docs/reference -> $SITE/reference ..."
bash "$SCRIPT_DIR/build_reference_docs.sh" "$ROOT/docs/reference" "$SITE/reference"

# ── The blog (docs/blog/*.md -> site/blog/*.html) ────────────────────────────
#
# The same renderer, called directly rather than through a build_*.sh wrapper:
# a new .sh under playground/ is a gate candidate to test/preflight.sh. Posts are
# prose whose code is illustration, so --no-run-links drops the ▶ footers, and
# they are not read in sequence, so --no-pager drops the previous/next links and
# --no-toc the "On this page" box;
# docs/blog/index.md is the authored post list. A post's link-card image lives in
# playground/blog-cards/ (named by the post's `<!-- og-image: … -->` comment) and
# is copied verbatim beside the rendered post.
echo "[build_site] rendering docs/blog -> $SITE/blog ..."
node "$SCRIPT_DIR/render_docs.mjs" \
  --src "$ROOT/docs/blog" \
  --out "$SITE/blog" \
  --title "The Medaka Blog" \
  --repo-root "$ROOT" \
  --no-run-links \
  --no-pager \
  --no-toc \
  --site-url "https://medaka-lang.dev/blog" \
  --og-image "https://medaka-lang.dev/og-card.png" \
  --og-image-alt "Medaka, a practical functional language."
cp "$SCRIPT_DIR"/blog-cards/* "$SITE/blog/"

# ── Verify the site can actually serve what the page asks for ───────────────
# Derived from both manifests main.js fetches, so this check cannot drift from
# the page's real needs. The stdlib list must remain nonempty.
missing=""
stdlib_listed=$( { grep -o '"[a-z_0-9.]*"' "$SITE/dist/stdlib_modules.json" || true; } | tr -d '"')
playground_listed=$( { grep -o '"[a-z_0-9.]*"' "$SITE/dist/playground_modules.json" || true; } | tr -d '"')
[ -n "$stdlib_listed" ] || missing=" (dist/stdlib_modules.json lists no module)"
listed="$stdlib_listed $playground_listed"
for m in $listed; do
  [ -f "$SITE/dist/$m.mdk" ] || missing="$missing $m.mdk"
done
for f in runtime.mdk core.mdk core.mdki compiler_fingerprint.txt; do
  [ -f "$SITE/dist/$f" ] || missing="$missing $f"
done
if [ -n "$missing" ]; then
  echo "FAIL: main.js fetches these at runtime but they are not in site/dist:$missing" >&2
  exit 1
fi
for m in graphics canvas_host animation; do
  if grep -Fq "\"$m\"" "$SITE/dist/playground_modules.json"; then
    [ -f "$SITE/dist/$m.mdk" ] || missing="$missing $m.mdk"
  else
    missing="$missing $m (not listed in dist/playground_modules.json)"
  fi
done
if [ -n "$missing" ]; then
  echo "FAIL: playground animation modules are absent from site/dist:$missing" >&2
  exit 1
fi

# The animation page imports a fixed production module roster. Keep the static
# site complete even when the dev tree can satisfy imports accidentally.
missing_animation_js=""
for f in animation_protocol.mjs animation_host.mjs animation_controller.mjs \
         canvas_renderer.mjs compile_dispatcher.mjs animation_examples.mjs; do
  [ -f "$SITE/$f" ] || missing_animation_js="$missing_animation_js $f"
done
if [ -n "$missing_animation_js" ]; then
  echo "FAIL: playground modules are missing from site/:$missing_animation_js" >&2
  exit 1
fi

# Import closure: a shipped module may only import modules that are shipped
# too, else `import <mod>` dies in the browser with "unknown module: <dep>".
# Reads the `import` lines of the .mdk files actually in site/dist; a dotted
# module id is staged flat (`crypto.sha256` -> dist/crypto.sha256.mdk).
unshipped=""
for f in "$SITE"/dist/*.mdk; do
  for dep in $(sed -n 's/^import \([a-z_0-9.]*[a-z_0-9]\).*/\1/p' "$f" | sort -u); do
    [ -f "$SITE/dist/$dep.mdk" ] || unshipped="$unshipped $(basename "$f" .mdk)->$dep"
  done
done
if [ -n "$unshipped" ]; then
  echo "FAIL: shipped modules import modules that are not shipped:$unshipped" >&2
  exit 1
fi

# Same shape, same reason, for the guide: the expected page set is DERIVED from
# docs/guide/ (minus OUTLINE.md, the guide's planning doc — build_guide.sh
# excludes it, so this must too), never a hardcoded chapter list. A chapter added
# to docs/guide/ that the renderer somehow failed to emit is a loud failure here
# rather than a page that is quietly absent from the deploy.
missing_guide=""
for m in "$ROOT"/docs/guide/*.md; do
  b="$(basename "$m")"
  if [ "$b" != "OUTLINE.md" ] && [ ! -f "$SITE/guide/${b%.md}.html" ]; then
    missing_guide="$missing_guide ${b%.md}.html"
  fi
done
[ -f "$SITE/guide/guide.css" ] || missing_guide="$missing_guide guide.css"
if [ -n "$missing_guide" ]; then
  echo "FAIL: docs/guide names these but they are not in site/guide:$missing_guide" >&2
  exit 1
fi

# Same derived-set check for the advanced topics: every docs/advanced/*.md must
# have rendered (the set has no exclusions), plus the stylesheet.
missing_advanced=""
for m in "$ROOT"/docs/advanced/*.md; do
  b="$(basename "$m")"
  [ -f "$SITE/advanced/${b%.md}.html" ] || missing_advanced="$missing_advanced ${b%.md}.html"
done
[ -f "$SITE/advanced/guide.css" ] || missing_advanced="$missing_advanced guide.css"
if [ -n "$missing_advanced" ]; then
  echo "FAIL: docs/advanced names these but they are not in site/advanced:$missing_advanced" >&2
  exit 1
fi

# Fourth instance of the same shape, for the stdlib reference. The expected page
# set is DERIVED from docs/stdlib/ minus build_stdlib_docs.sh's OWN --exclude
# list, read back out of that script — one copy of the exclusion set, not two.
# (test/diff_compiler_guide_render.sh derives it the same way, for the same
# reason: a hand-typed second copy drifts silently the moment either side moves.)
stdlib_exclude="$(sed -n 's/^  --exclude \(.*\) \\$/\1/p' "$SCRIPT_DIR/build_stdlib_docs.sh")"
if [ -z "$stdlib_exclude" ]; then
  echo "FAIL: could not read the --exclude list out of playground/build_stdlib_docs.sh" >&2
  exit 1
fi
missing_stdlib=""
for m in "$ROOT"/docs/stdlib/*.md; do
  b="$(basename "$m")"
  case ",$stdlib_exclude," in
    *",$b,"*) ;;
    *) [ -f "$SITE/stdlib/${b%.md}.html" ] || missing_stdlib="$missing_stdlib ${b%.md}.html" ;;
  esac
done
[ -f "$SITE/stdlib/guide.css" ] || missing_stdlib="$missing_stdlib guide.css"
if [ -n "$missing_stdlib" ]; then
  echo "FAIL: docs/stdlib names these but they are not in site/stdlib:$missing_stdlib" >&2
  exit 1
fi

# Fifth instance, for the blog: every docs/blog/*.md rendered (index.md is the
# authored index, so it renders to index.html like any other page), plus the
# stylesheet and every playground/blog-cards/ image.
missing_blog=""
for m in "$ROOT"/docs/blog/*.md "$SCRIPT_DIR"/blog-cards/*; do
  b="$(basename "$m")"
  case "$b" in
    *.md) [ -f "$SITE/blog/${b%.md}.html" ] || missing_blog="$missing_blog ${b%.md}.html" ;;
    *) [ -f "$SITE/blog/$b" ] || missing_blog="$missing_blog $b" ;;
  esac
done
[ -f "$SITE/blog/guide.css" ] || missing_blog="$missing_blog guide.css"
if [ -n "$missing_blog" ]; then
  echo "FAIL: docs/blog and playground/blog-cards name these but they are not in site/blog:$missing_blog" >&2
  exit 1
fi

# ── What the finished tree says about itself ────────────────────────────────
node "$SCRIPT_DIR/build_sitemap.mjs" "$SITE"
node "$SCRIPT_DIR/build_search_index.mjs" "$SITE"
node "$SCRIPT_DIR/build_llms.mjs" "$SITE"
printf '{"commit":"%s","date":"%s","preview":%s}\n' \
  "$COMMIT" "$(git -C "$ROOT" log -1 --format=%cs)" "$PREVIEW" > "$SITE/build.json"

# Links between the doc sets, page structure, titles, Markdown copies, sitemap.
node "$SCRIPT_DIR/site_check.mjs" "$SITE" --complete

# ── Report ───────────────────────────────────────────────────────────────────
echo
echo "site contents:"
find "$SITE" -type f | sort | while read -r f; do
  size=$(wc -c < "$f" | tr -d ' ')
  printf '  %-55s %10d bytes\n' "${f#$SITE/}" "$size"
done
echo
TOTAL=$(find "$SITE" -type f -exec wc -c {} + 2>/dev/null | tail -1 | awk '{print $1}')
echo "total: $TOTAL bytes ($(( TOTAL / 1024 )) KB)"
echo
echo "deploy: upload playground/site/ to any static host (GitHub Pages, Cloudflare Pages, Netlify, etc.)"
