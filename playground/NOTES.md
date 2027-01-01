# playground/NOTES.md — the docs render machine

**Status:** LIVE. Handoff contract for the playground docs-render machine.

Landed by **S-render-machine** (sprint `guide-on-the-site`, #2386). This file is the
handoff contract for the slices that build on top of it.

## The pieces

| File | What it is |
|---|---|
| `build_marked.sh` | ONE-TIME vendoring of `marked` 18.0.11 → `vendor/marked/marked.js`. Needs network. Re-run only to bump the version. |
| `vendor/marked/marked.js` | The committed 43 KB single-ESM bundle. **Do not edit by hand.** |
| `render_docs.mjs` | The renderer. Doc-set-agnostic: `--src <dir> --out <dir>`. |
| `site_shell.mjs` | What every page shares: the site navigation, the theme start-up script, the footer. |
| `theme.css` | The colours, light and dark, as custom properties, for every page and the editor. |
| `site.css` | The base type, focus ring, skip links, header and footer of every page. |
| `docs.css`, `docs.js` | The stylesheet and the script of the rendered pages and 404.html. |
| `build_{guide,advanced_docs,stdlib_docs,reference_docs}.sh` | One entry point per doc set: `docs/guide` → `playground/site-guide/`, and so on. |
| `guide_render_test.mjs` | Assertions over one doc set's render, the palette, and `docs.js`. |
| `site_check.mjs` | Static checks over the rendered sets together: links between them, page structure. `build_site.sh` runs it too. |
| `search.html`, `search.js` | The `/search` page. |
| `search_rank.mjs` | What a query finds, best first: a pure function of the index and the query. |
| `search_answers.mjs` | Queries no word match answers: symbols, and words from other languages. Hand-written. |
| `build_search_index.mjs` | Writes `site/search-index.json` from `docs/stdlib/inventory.json` and the rendered pages. |
| `search_test.mjs` | The queries with the first result each must have, and that the index misses no library name. |
| `build_llms.mjs` | Writes `site/llms.txt`. |
| `build_sitemap.mjs` | Writes `site/sitemap.xml` from the pages' canonical links. |

Everything except `build_marked.sh` runs offline: `bash playground/build_guide.sh`
needs only `node` and the committed bundle.

## Output shape S-2 depends on

Every fenced code block renders as:

```html
<div class="codeblock kind-medaka"
     data-lang="medaka"
     data-fence="medaka"
     data-source="…the exact fence body, HTML-escaped…"
     data-copy="…the block's name, when it gets a copy button…">
  <pre data-scroll-role="group" data-scroll-label="Code: …"><code class="language-medaka">…the same text, escaped…</code></pre>
</div>
```

- `data-lang` — the **normalized** fence label: the token before any `:` or
  whitespace, so `medaka-nocheck: stdlib declarations…` normalizes to
  `medaka-nocheck`.
- `data-fence` — the **raw** info string, prose and all (empty for an unlabelled
  fence or a 4-space-indented block).
- `data-source` — the fence body verbatim, HTML-escaped. This is the recovery
  channel: an "open in playground" pass reads it off the `<div>` and never
  re-parses the Markdown.
- `kind-*` classes: `kind-medaka` (`medaka`, `medaka-project`, `medaka-nocheck`),
  `kind-output` (`medaka-expect`, under a visible "Output" caption), `kind-toml`,
  `kind-shell` (`sh`), `kind-foreign` (`python`), `kind-plain`.

Fence labels are a **closed set** (`KNOWN_FENCES` in `render_docs.mjs`). An unknown
label is a hard error, never a silent fall-through to unhighlighted prose — a doc
that grows a new fence kind must teach the renderer about it.

Headings carry `id="<slug-of-text>"`, collision-safe with a `-1`, `-2` … suffix in
document order. The `<a class="anchor">` permalink follows the heading inside a
`<div class="heading">`, so the heading's name is its own text. "On this page"
covers the `##`/`###` headings: a closed `<details class="toc">` under the title, or
the same list in the right margin of a wide window. `<nav class="chapters">`, the
page list, comes after the article in the source and to its left on screen.

**Tab stops.** A block that scrolls must be a tab stop, and only layout knows which
do. The renderer marks every block whose longest line could overflow a 320px window,
and every table; `docs.js` then measures each one, unmarks those that fit, and
measures again on resize. Without script a few extra stops remain and nothing is
out of reach.

**Themes.** The system setting decides unless the reader picks Light or Dark, which
is kept in `localStorage` under `medaka-theme` and set as `data-theme` on `<html>`
by a script in `<head>`. To give another hand-written page the same header and
themes, add it to `TEMPLATES` in `render_docs.mjs`, as `index.html` and `404.html`
are. `guide_render_test.mjs` computes the contrast of every text and syntax colour on
every background it can appear on.

## Link rewriting

The source `.md` files are **never edited** (`make docs-links` gates those). The
rewrite is entirely in the rendered output:

- an in-set bare sibling `foo.md[#frag]` → `foo[#frag]`. Pages are files named
  `foo.html`, and Cloudflare Pages answers that address with a redirect to `foo`, so
  links leave the extension out; old `.html` addresses keep working;
- a page of another set (`--sibling`), or a file another set renders (`--route`,
  as `docs/spec/SYNTAX.md` → `../reference/syntax`) → that page;
- a bare sibling `.md` that is **not** in the rendered set → **hard error** (a
  broken cross-chapter link, not an out-of-set one);
- any other repo-relative path (`../../stdlib/core.mdk`) → the GitHub blob URL under
  `--repo-url` (default `https://github.com/MedakaLang/medaka/blob/main`). Pass
  `--repo-url ''` to leave those alone;
- absolute URLs are untouched.

An anchor written for GitHub (`#removed--do-not-use`) becomes ours
(`#removed-do-not-use`).

Each page has a Markdown copy beside it (`/guide/foo.md`): the source with its links
made absolute, those to pages of the site going to their Markdown copies.

## Search

The field in every header is an ordinary form that requests `/search?q=…`. That page
fetches the index (about 150 KB compressed; `search_test.mjs` holds the limit) and lists
what `search_rank.mjs` finds; no other page fetches it. The header comment of
`search_rank.mjs` gives the order of the classes of match.

When a query finds the wrong thing, add it to `QUERIES` in `search_test.mjs` with the
result it should have. If the answer is a page that uses none of the query's words, add a
row to `search_answers.mjs`. The index build stops when a row names a section that is no
longer there.

There is no keyboard shortcut for the field: a single-key one needs a way to switch it
off (WCAG 2.1.4).

## Adding a reference page

`/reference/` is `docs/reference/*.md` plus the `--page` lines of
`build_reference_docs.sh`, for pages whose source lives elsewhere. The header of that
script says how a page joins. On a page with more than forty one-word `##` headings,
such as the diagnostic codes, "On this page" puts them in closed groups, under the
page's own `##` headings when the entries are `###` headings.

## Where it runs

- The staging dirs (`playground/site-guide/` and its siblings) are gitignored, like
  `playground/site/`. A staged page links `../theme.css`, `../site.css`, `../docs.js`
  and `../favicon.svg`, which only `build_site.sh` puts in place.
- The `build_*.sh` scripts are registered in `test/CI-COVERAGE-TOOLS.txt`. Without
  those entries `_gate_candidates()` in `test/preflight.sh` would treat them as gates
  and **execute** them — for `build_marked.sh` that means a live `npm install`.
- `test/diff_compiler_guide_render.sh` runs `guide_render_test.mjs` over each doc set
  and `site_check.mjs` over all of them, on every pull request that touches them.

## OUTLINE.md

`docs/guide/OUTLINE.md` is the guide's planning document (chapter plan, word
budgets), not a chapter. `build_guide.sh` passes `--exclude OUTLINE.md`, so it is
**not published**. Nothing in the guide links to it, so nothing breaks.

## Does the guide's promise hold? (S-prove-the-promise, S-4)

Every ▶ Open in Playground button is a promise: *click this and it runs*. Nothing
checked it, so `playground/guide_wasm_differential.mjs` does. It compiles each
runnable example with `playground/dist/playground.wasm` — the same WasmGC
compiler blob the page loads — through `playground/compile.mjs`, the same seam
`compiler-worker.js` imports, over the same `dist/*.mdk` module set `main.js`
fetches; assembles the WAT and runs it under Node ≥24; and diffs stdout, stderr
AND exit code against `medaka build`'s native binary.

```sh
bash playground/build_site.sh --preview           # needs site/guide + dist/
node playground/guide_wasm_differential.mjs       # add --list, --only <id>, --json <path>
```

**Result at the time of writing (S-fs-family-c-makedir, measured): 57 matched / 1
wasm divergence / 0 rule gap, of 58 runnable (14 not runnable).** Of the 57, all 57
that carry a `medaka-expect` fence print exactly what the guide says they print.
`--guide playground/site/advanced` runs the same differential over the advanced docs:
37 matched / 1 oracle-build failure (`effects-1-rows#11`, the native emitter panics
`CDict head 'main__count' is not a known top-level function`; not a wasm matter) of 38
runnable (10 not runnable).

The **wasm divergence** (`04-data-modeling#15`) is a compiler bug, not a guide bug:
it works natively and fails only on the browser's path (the diagnostic's file path
differs, `/var/tmp/.../main.mdk` natively and `./main.mdk` on wasm). It is not fixed
here.

A **rule gap** is a different animal: a block on which native and browser AGREE
that the program cannot run, so the runnable partition should never offer a ▶
button. The differential reports none now, because `classifyRunnable` in
`render_docs.mjs` asks four questions — is the fence label exactly `medaka`, does
the source call a stubbed capability, and the two below. A whole program that fails
one has a note with the reason; a fragment (`medaka-nocheck`, or no `main`) has none.

1. **does the block define a top-level `main`?** Five blocks do not
   (`02-expressions#7/#8/#14`, `04-data-modeling#1`, `09-modules-and-projects#12`).
   They are fragments, and get no note; native `build`/`run` refuse them with one located error
   (`W-MAIN-MISSING`) and the browser answers the same code.
2. **does it import only modules the page SHIPS?** `10-tooling-and-workflow#5`
   does `import test`, which the page does not ship. The shipped set is derived
   into `dist/stdlib_modules.json` and `dist/playground_modules.json` by
   `build_playground_wasm.sh`, so the rule
   inspects unshipped *imports* as well as stubbed *calls*.

The differential deliberately does **not** patch that rule — it reports the gap
and recomputes the rule independently of `render_docs.mjs`, so a future
render/rule drift shows up as `MISCLASSIFIED` rather than as silent agreement.

⚠️ Not enrolled in `test/gates.toml`: it needs a built `playground.wasm`, and it
is currently RED by design (the wasm divergence and the oracle-build failure above
are real). Enrolling a red gate needs
a `known-red` issue and the `[W-SHARD-DERIVED]` cost-baseline dance — the
orchestrator's call once the three compiler bugs are filed.

## `SITE=1` — the e2e harness serves the deployed tree

`playground/e2e` used to serve `playground/` (the dev tree) and never
`playground/site/`, which is why it stayed green through a `build_site.sh` that
shipped a broken site. `SITE=1 bash playground/e2e/run.sh` now serves
`playground/site/` and makes the guide-route checks mandatory
(`E2E_EXPECT_GUIDE`); a missing or guide-less `site/` fails loud rather than
falling back. Both modes drive the SAME `playground/server.js` via its new
`SERVE_ROOT` env var, so there is only one MIME map and one cache policy.

`.github/workflows/nightly.yml`'s `playground-e2e` job now assembles
`playground/site/` (`bash playground/build_site.sh --preview`) and runs the harness as
`SITE=1 bash playground/e2e/run.sh`, so the guide-route assertions genuinely
execute nightly rather than taking their skip branch. Still nightly-only: no PR
job runs this harness (`test/preflight.sh` keeps `playground/e2e/run.sh` in
`LOCAL_SKIP`), and the PR-gating guide check remains the static
`test/diff_compiler_guide_render.sh`.

`GET /guide/` is a 200: `build_site.sh` now emits `guide/index.html` (a real
doc-set index page), and the e2e harness asserts the bare `/guide/` route
serves a directory index. Fixed by F-render-fixes (review finding S1-2); this
paragraph previously said 404 — left stale by that fix, corrected here.
