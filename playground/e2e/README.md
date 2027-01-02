# Medaka playground e2e harness

**Status:** LIVE. Describes the Playwright harness beside it.

A Playwright harness that drives a **real browser** against the built
playground so agents/humans can verify frontend changes (CodeMirror 6
mounting, syntax highlighting, running a program, inline type-error squiggles)
instead of relying only on headless-logic tests
(`playground/tokenizer_test.mjs`, `playground/squiggle_test.mjs`).

## What it checks

1. The page loads and CodeMirror 6 mounts (`.cm-editor .cm-content` present,
   no legacy `<textarea>`).
2. The introduction shows at desktop and phone widths, with its Install link.
3. Syntax highlighting is active (>5 highlighted `<span>`s, >=3 distinct
   token colors).
4. The default sample program runs (`#run-btn` click) and the unified
   `#console` pane shows the expected stdout plus a "Compiled and ran in NN ms"
   meta line.
5. Injecting a type-error buffer (`main = println (1 + "hello")`) produces an
   inline squiggle (`.cm-lintRange-error`), a gutter marker
   (`.cm-lint-marker-error`), and the right message rendered as a problem line
   inside `#console` ("no impl of Num for String").
6. Hover-type and autocomplete (unchanged data path via `window.__mdkLang`).
7. The Examples picker (`#example-select`) swaps in the `hello` sample, which
   then runs and prints its greeting.
8. Share round-trip: `#share-btn` encodes the current buffer into a `#code=`
   URL hash; reloading at that URL restores the exact program in the editor.
9. **(site mode only)** The rendered guide: the apex header links into it,
   `/guide/00-introduction.html` and a chapter page load with real content, the
   chapter's `← Playground` back link resolves, an `Open in Playground` link
   puts that block's source verbatim into the editor, and three guide examples
   that document their output with a `medaka-expect` fence actually print it
   when Run in the browser.

### Documentation pages and search (`tests/docs.spec.mjs`, site mode only)

One page of each template, at 1300, 800, 390 and 320 px in both themes: axe finds
nothing, the page does not scroll sideways, a block is a tab stop when it scrolls and
only then, and no request goes to another host. Then the tab order of a library page, and
search: the header field, results and address while typing, Back, a symbol, a narrow
window, no script, and an index that does not load.

`docs_quick.mjs` runs part of it (seven pages, the light theme, 1300 and 320 px, and the
tab order) over sets rendered without a wasm build. `test/diff_compiler_guide_render.sh`
runs that on pull requests.

### Accessibility (`accessibility.spec.mjs`)

Keyboard, zoom and announcements, in system Chrome: a visible focus ring on every
tab stop; Escape then Tab leaves the editor, and the page says so; Ctrl+Enter
leaves the program unchanged; a type error reaches the live region and the list of
problems, and F8 goes to it; F2 gives the type at the cursor and Escape closes it;
an edited program survives a change of example unless the visitor agrees, and is
still there after Back, a reload and a link to the page, while a `#code=` or
`#example=` link shows what it names; a shared link on a phone opens at the editor;
a problem links its code to the error reference and prints the CLI's column; the
editor and the console stay usable at 320x256; the code stays readable under a
selection; a browser without WasmGC gets an alert; and a Run after a failed download
starts over.

### Cross-engine smoke (`smoke.spec.mjs`)

The checks above drive Chrome only. `smoke.spec.mjs` runs a short smoke under
three engines: the system Chrome, Playwright's bundled **Firefox**, and its
bundled **WebKit** emulating an iPhone 15 (`devices['iPhone 15']`, so the phone
layout is exercised). WebKit applies the page's `Cross-Origin-Embedder-Policy:
require-corp` to every module a module worker imports, where Chrome checks only
the worker script, so a missing `_headers` rule kills Run on every iOS browser
while every Chrome check stays green (#3881). Per engine it asserts:

1. the page is `crossOriginIsolated`;
2. the default program prints `total: 47` and the `Compiled and ran in`
   line (`compiler-worker.js`);
3. a type error gets an inline squiggle without clicking Run
   (`language-worker.js`, the other module worker);
4. `test/async_fixtures/overlap_sleeps.mdk` prints `overlapped`;
5. no page error, and no `Cross-Origin-Embedder-Policy` refusal in the console
   of the page or its workers.

`EXPECTED_FAIL` at the top of the spec lists a check known to fail on one
engine: it prints `XFAIL` while it fails, and FAILS the run once it passes, which
is the cue to delete the entry. Check 4 is listed for Firefox (#3882: compiling
any program that imports `async`, `time`, `regex`, `toml`, `i64` or `byte_parser`
overflows the compiler's stack, `the compiler ran out of stack on this program`).

A screenshot is captured after each test into `screenshots/` (gitignored) for
human eyeballing: `01_loaded.png`, `02_highlighting.png`, `03_run_output.png`,
`04_squiggle.png`, `05_hover.png`, `06_completion.png`, `07_examples.png`,
`08_share_roundtrip.png`, and in site mode `09_guide_chapter.png`,
`10_guide_open_in_playground.png`, `11_guide_sample_run.png` (plus `ERROR.png`
if the harness itself throws).

## Two modes: the dev tree vs. the deployed site

```sh
bash playground/e2e/run.sh          # serves playground/  — the DEV tree
SITE=1 bash playground/e2e/run.sh   # serves playground/site/ — what actually deploys
```

The dev tree is `index.html` + `main.js` sitting beside `dist/`: a layout no
user ever visits. `playground/site/` is what `build_site.sh` assembles and
`deploy_cloudflare.sh` uploads — a different file set, and the only one that
contains the rendered guide. Running only against the dev tree is how this
harness stayed green through a `build_site.sh` that shipped a broken site, so
prefer `SITE=1` when a change could touch the deploy.

`SITE=1` requires `playground/site/` to exist and to contain `guide/`
(`bash playground/build_site.sh --preview`); a missing or guide-less `site/` is a loud
failure, never a silent fall-back to the dev tree. It also sets
`E2E_EXPECT_GUIDE=1`, which turns check 9 from skipped into mandatory — export
that by hand to demand the guide of a live origin too:

```sh
E2E_EXPECT_GUIDE=1 node playground/e2e/tests/playground.spec.mjs https://medaka-lang.dev /tmp/shots
```

**This harness does not gate a PR.** It is nightly-only
(`.github/workflows/nightly.yml`, `playground-e2e`; `test/preflight.sh` keeps
`playground/e2e/run.sh` in `LOCAL_SKIP`). That job assembles the deployable tree
(`bash playground/build_site.sh --preview`) and then runs `SITE=1 bash
playground/e2e/run.sh`, so the guide-route checks above run MANDATORY nightly —
they are not skipped there. The PR-gating check for the guide is
`test/diff_compiler_guide_render.sh`, which is static — it never opens a
browser and never compiles an example.

## How to run

```sh
cd playground/e2e
./run.sh
```

That's it — `run.sh`:
- puts node v24 on `PATH` (falls back to whatever `node` finds if the fixed
  nvm path doesn't exist on your machine — but the version check below still
  gates on v24+);
- checks `playground/dist/playground.wasm` exists, and tells you to run
  `bash playground/build_playground_wasm.sh` first if not (this harness never
  builds the ~2.6MB wasm itself);
- runs `npm install` once if `node_modules/playwright` is missing;
- starts `playground/server.js` on `PORT` (default 8099, override via env),
  waits for it to answer, runs the Playwright spec against it, and **always**
  tears the server down afterward (even on failure);
- exits non-zero if any check fails.

You can also just run the test spec directly against an already-running
server: `node tests/playground.spec.mjs http://localhost:8099/ ./screenshots`.

## Gotchas (read before "fixing" something that isn't broken)

- **Chrome is the system Google Chrome; Firefox and WebKit are Playwright's.**
  Every Chrome launch is `chromium.launch({ channel: 'chrome' })`. `run.sh`
  runs `npx playwright install firefox webkit` (a no-op once downloaded); it
  does not install their system libraries, so on a fresh machine run
  `npx playwright install --with-deps firefox webkit` once (CI does). Playwright
  1.48's WebKit does not run on Debian 13; 1.63 does, which is why the pin moved.
  Browser downloads used to be TLS-blocked on the dev box; they no longer are.
- **The Playwright pin and its browser builds move together.** `run.sh`
  reinstalls `node_modules` whenever the installed Playwright differs from
  `package.json`.
- **node v20 (the system default on some shells) can't run the playground** —
  it doesn't support finalized WasmGC. You need **node v24+**.
- **`dist/` is gitignored.** A fresh worktree/clone has no
  `dist/playground.wasm`. Build it (`bash playground/build_playground_wasm.sh`)
  or copy an already-built `playground/dist/` over before running this
  harness.
- **Run, Stop and Pause are marked `aria-disabled` while unavailable, never
  `disabled`** (a disabled button drops the keyboard focus). Tests wait for
  `#run-btn:not([aria-disabled="true"])`.
- **Editor content is set via a debug hook, not simulated typing.**
  `playground/main.js` exposes `window.__mdkView` (the CM6 `EditorView`);
  tests set the buffer with
  `v.dispatch({changes:{from:0,to:v.state.doc.length,insert:'...'}})`.
- `playground/server.js` applies `playground/_headers` (COOP/COEP included),
  so a local run is cross-origin isolated the way the deploy is, and a missing
  header rule fails here as it would on medaka-lang.dev.
