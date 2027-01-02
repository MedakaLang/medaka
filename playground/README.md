# Medaka Playground

**Status:** LIVE. Build and deploy procedure for the playground, which is the website.

An install-free web playground for [Medaka](../README.md): edit source, hit Run,
see output. The Medaka compiler runs **entirely in the browser** as a WasmGC module —
no server is involved in compilation. User programs compile to WasmGC and run in a
sandboxed Web Worker.

## Layout

One centered column (`min(1040px, 100%)`), top to bottom:

- the header every page of the site has (`site_shell.mjs`): the site links, as a menu
  below 62em, and the System/Light/Dark control;
- the introduction (`.intro`): the page's title, what Medaka is, what an effect type tells a reader,
  the status, and links to Install and the guide;
- the toolbar: the **Example** picker, **Share** (encodes the program into a `#code=`
  URL hash and copies the link), the status line, **Stop** and **Run**
  (`⌘⏎`/`Ctrl+Enter`);
- the CodeMirror editor, and a line saying how the keyboard works in it;
- the live problems, when there are any: each is a button that goes to its place, with
  the compiler's `help:` line and a link to its code in `/reference/errors` under it
  (`diagnostics_map.js` lists the codes with no entry there; lines count from 1 and
  columns from 0, as `medaka check` prints them);
- the console (`#console`): stdout, stderr (each stretch starts with `stderr: `), the
  problems a Run found, and the measured compile and run time;
- the footer: the version and the commit the page was built from.

A program that is not one of the examples is kept in `sessionStorage` and comes back
after Back, a reload or a link to the page. A `#code=` or `#example=` link that is
followed shows what it names; the picker reads "your program" over edited text, so
every example can be chosen again. A `#code=` link opens scrolled to the toolbar.

The page fills the viewport when it fits and scrolls when it does not: the editor and
the console have minimum heights and never grow with their content.

`index.html` is a template: its `<!-- site-… -->` comments stand for the shared
stylesheets, header and footer. `build_site.sh` fills them in for the deploy and
`server.js` for the dev tree, both through `render_docs.mjs`.

Every colour, the editor's chrome and syntax included, is a custom property of
`theme.css`, with a light and a dark value, so the editor follows the theme with the
rest of the page. `guide_render_test.mjs` refuses a colour written anywhere else and
computes the contrast of each pair.

### Keyboard and screen readers

| Key | Where | Effect |
|---|---|---|
| `Ctrl+Enter` / `⌘⏎` | anywhere | Run. Taken before the editor sees it, which would insert a line |
| `Esc`, then `Tab` | editor | leave the editor (`Tab` alone indents) |
| `F8` / `Shift+F8` | editor | go to the next or previous problem |
| `F2` | editor | show the type at the cursor |
| `Esc` | anywhere | close a type or problem tooltip |

`#status` is a status region with the state of the Run. `#announcer` is a visually
hidden one for what the page shows elsewhere: the live problems after a pause in the
typing, and the answers to `F8` and `F2`. Run, Stop and Pause are marked
`aria-disabled` while unavailable, because a `disabled` button drops the focus.
Stop during a compile ends the compiler worker, since a compile cannot be interrupted
from outside; the next Run has a new one (`compile_dispatcher.mjs`).
`e2e/accessibility.spec.mjs` checks all of this.

## Architecture

The playground includes editable canvas animation examples and controls. See the
[Canvas Animation guide](../docs/advanced/playground-animation.md) for the
`graphics` and `animation` APIs, examples, and lifecycle behavior.
Those three modules live in `playground/` and are supplied only by the browser
playground; they are not part of Medaka's standard library.

```
Browser
┌──────────────────────────────────────────────────────────────────┐
│  CM6 editor (#editor)                                             │
│                                                                   │
│  Run ──► compiler-worker.js (module Worker)                       │
│            │  compile.mjs: compile(source, {wasm, stdlib})        │
│            │    playground.wasm  (Medaka compiler, WasmGC)        │
│            │    + runtime.mdk + core.mdk (fed via in-memory vfs)  │
│            │                                                       │
│            ├─► ok=false  → console problem lines (line/col JSON) │
│            │                                                       │
│            └─► ok=true, wat  → vendor/wat2wasm (Rust blob)        │
│                  wat2wasm_bg.wasm assembles WAT → binary bytes     │
│                      │                                             │
│                      └─► worker.js (runner module Worker)          │
│                            medaka_host.mjs: browser-worker host   │
│                            then exports.mdk_main() runs main      │
│                            mdk_write_words → console (#console)   │
│                            10 s wall-clock kill-timer             │
└──────────────────────────────────────────────────────────────────┘
```

Data flow: `source → compile.mjs (playground.wasm) → diagnostics | WAT → wat2wasm → bytes → worker.js runs`

### Key files

| File | Role |
|------|------|
| `compiler/entries/playground_main.mdk` | Combined compiler entry: runs the front-end once; outputs `__MEDAKA_DIAGNOSTICS__` + JSON (check errors) or `__MEDAKA_WAT__` + WAT (clean) |
| `playground/compile.mjs` | Env-agnostic compile seam: `compile(source,{wasm,stdlib})` → `{ok:true,wat}` or `{ok:false,diagnostics}` |
| `playground/compiler-worker.js` | Module Worker: runs compile + wat2wasm assembly off the UI thread |
| `playground/worker.js` | Runner module Worker: runs the assembled user wasm on the `wasmgc/browser-worker` host (per-run in-memory vfs); main.js holds the 10 s kill-timer |
| `playground/medaka_host.mjs` | The one wasm host: the `env` import object built from capability slices per profile, the float/strtod shims, and the flush discipline; also used by `test/wasm/run.js` and `compile.mjs` |
| `playground/main.js` | Page glue: fetches 4 static assets once, orchestrates compiler-worker → runner worker, renders output |
| `playground/server.js` | Static file server only — no `/compile` endpoint, no medaka subprocess at runtime |
| `playground/vendor/wat2wasm/` | Committed browser WAT→wasm assembler: Rust `wat` crate v1.252.0 wrapped with wasm-bindgen (~708 KB `_bg.wasm`) |
| `playground/dist/` | Gitignored build artifacts (`playground.wasm`, `runtime.mdk`, `core.mdk`) |

## Build steps

### One-time: rebuild the wat2wasm assembler blob (requires Rust + wasm-pack)

The `vendor/wat2wasm/` directory is **already committed** — you only need to
re-run this if regenerating the blob (e.g. after a `wat` crate version bump):

```sh
bash playground/build_assembler.sh
```

This requires a Rust toolchain and `wasm-pack`. The output is committed, so
most contributors never need to run this.

### Build the playground compiler wasm

Produces `playground/dist/playground.wasm` (~6.0 MB as of 2026-08-31 — derive it
with `ls -l playground/dist/playground.wasm`, don't trust this figure) and copies
`stdlib/runtime.mdk` + `stdlib/core.mdk` into `playground/dist/`:

```sh
bash playground/build_playground_wasm.sh
```

Prerequisites (checked and run automatically by the script):
- `make medaka` — native compiler + `medaka_emitter` binary
- `bash test/wasm/build_wasm_oracle.sh` — wasm emitter binary (`test/bin/wasm_emit_modules_main`)
- `wasm-tools` on PATH (`wasm-tools --version`)

### (Optional) Package a deployable site folder

```sh
bash playground/build_site.sh --preview
```

Without `--preview` the script builds the site to deploy, and refuses a tree with
uncommitted changes or a `HEAD` that is not on `origin/main`: every page names the
commit it was built from.

Assembles `playground/site/` with exactly the files a static CDN needs (runs
`build_playground_wasm.sh` first if `dist/playground.wasm` is missing). Prints
the folder size and a one-line deploy note. `playground/site/` is gitignored.

## Running locally

```sh
node playground/server.js
```

Open **http://localhost:8080** in a WasmGC-capable browser (see browser support
below). Default port is 8080; override with `PORT=<n>`.

The server is a zero-dependency static file server. No compilation happens
server-side — everything runs in the browser.

## Browser support

WasmGC (finalized encoding, Wasm GC MVP) is Baseline since December 2024:

| Browser | Min version | Notes |
|---------|-------------|-------|
| Chrome | ≥ 119 | |
| Firefox | ≥ 120 | |
| Safari | ≥ 18.2 | macOS Sequoia 15.2 / iOS 18.2 |
| iOS / iPadOS | ≥ 18.2 | **All iOS browsers are WebKit** — iOS < 18.2 has NO WasmGC |
| Node | ≥ 22 | Build/test harness only; not required at runtime |

The page feature-detects WasmGC and shows a banner if the browser doesn't support
it. iOS < 18.2 is a shrinking tail.

## Deploying

The playground is a **pure static site** — no compile server, no container, no
backend of any kind at runtime. Upload `playground/site/` (built by
`build_site.sh`) to any static CDN: GitHub Pages, Cloudflare Pages, Netlify, etc.

**Production is Cloudflare Pages, project `medaka`, at
<https://medaka-lang.dev> (also `medaka.pages.dev`).** To publish:

```sh
bash playground/deploy_cloudflare.sh          # build if needed, then deploy
bash playground/deploy_cloudflare.sh --create # first time only: create the project
```

Credentials come from `~/.cf-medaka.env` (mode 600, outside the repo), holding
`CLOUDFLARE_API_TOKEN` — scoped to **Account · Cloudflare Pages · Edit**, nothing
more — and `CLOUDFLARE_ACCOUNT_ID`. The script refuses to run if that file is
missing or world-readable, and redacts the token from all wrangler output. It also
refuses to publish to production a `site/` that was built with `--preview` or from
another commit than `HEAD` (`site/build.json` records both). To see which commit is
live: `curl -s https://medaka-lang.dev/build.json`.

⚠️ **The deploy always passes `--branch` explicitly.** Left to itself, wrangler
infers the branch from git, so deploying from a topic branch publishes a
**preview**: it prints "Deployment complete" and a url, exits 0, and the
production origin keeps serving 404. Set `CF_PAGES_BRANCH` only to publish a
preview on purpose.

**The prelude interface ships as two more `dist/` files**, `core.mdki` (copied
from `stdlib/core.mdki`) and `compiler_fingerprint.txt` (the compiler source
hash). `build_playground_wasm.sh` copies them only after `medaka interface verify
stdlib/core.mdk` says `fresh`, so run `make medaka` first; `build_site.sh` fails
closed if either is missing. `_headers` serves both as `text/plain;
charset=utf-8`, with no COEP rule, as for `/dist/*.mdk`. The compiler worker
seeds the prelude from them; a mismatch falls back to the core pass.

⚠️ **`sleep` needs cross-origin isolation.** `_headers` sends
`Cross-Origin-Opener-Policy: same-origin` and `Cross-Origin-Embedder-Policy:
require-corp` on the playground route, its three workers, and every module the page
and module workers import (including the animation modules, `compile.mjs`,
`medaka_host.mjs`, `vendor/codemirror/codemirror.js`, and
`vendor/wat2wasm/wat2wasm.js`), and on nothing else
(the blog and guide embed third-party content). WebKit, and so every iOS browser,
refuses a module worker's import that lacks COEP; Chrome checks only the worker
script, so a Chrome-only check passes while Safari's Run fails with
`compiler-worker error: undefined`. `node playground/headers_rules_test.mjs` derives
the import set from the workers' source. After a deploy, check both sides:

```sh
curl -sI https://medaka-lang.dev/ | grep -i '^cross-origin'            # both headers
for p in worker.js compiler-worker.js language-worker.js main.js editor.js compile.mjs medaka_host.mjs animation_protocol.mjs animation_host.mjs animation_controller.mjs canvas_renderer.mjs compile_dispatcher.mjs animation_examples.mjs vendor/codemirror/codemirror.js vendor/wat2wasm/wat2wasm.js; do
  curl -sI "https://medaka-lang.dev/$p" | grep -ci '^cross-origin-embedder'   # 1 each
done
curl -sI https://medaka-lang.dev/blog/index.html | grep -ci '^cross-origin'  # 0
```

Then run a real program on the live origin, in Chrome **and WebKit**, and read its
output (a header check alone passed while Run was dead, see below):
`node test/visitor_battery/tools/browser_battery.mjs https://medaka-lang.dev/ <out-dir> 01_`.

⚠️ **A `_headers` change for a file whose bytes did not change is not served.** The edge
revalidates (304) and keeps the headers it cached. A COEP page refuses a worker script
without COEP, so Run is silently empty. Change the file's bytes in the same deploy; the
immutable `<hash>.medaka.pages.dev` url shown by the deploy is the reference to compare
against.

Without them a guest `sleep` fails with a named `CapabilityError`.
`node playground/headers_rules_test.mjs` checks the same scoping offline.

⚠️ **`og:image` in `index.html` is an absolute `https://medaka-lang.dev/…` url**
— scrapers don't resolve relative ones — so no link-preview card renders when the
page is served from any other origin (a `*.pages.dev` preview included). That is
expected, not a bug.

⚠️ **A deploy does not pick up a new compiler on its own.** The site serves
whatever `build_site.sh` last copied, so after any change that moves
`playground.wasm` — a compiler fix, a wasm size win — someone has to re-run
the deploy by hand. The wasm is the page's dominant download and the whole
playground blocks on it.

🚨 **And "re-run the deploy" is not enough on its own.** `build_site.sh` copies
whatever `playground/dist/` already holds and rebuilds the wasm only when
`dist/playground.wasm` is *missing*; `deploy_cloudflare.sh` builds `site/` only
when `site/` is missing. A gate run on another branch
(`test/wasm/diff_playground_input.sh`) leaves a `dist/` behind, and a deploy from
`main` then ships that branch's compiler and prelude with exit 0. The full recipe:

```sh
bash playground/build_playground_wasm.sh   # rebuild the wasm AND re-copy dist/*.mdk
rm -rf playground/site                     # so the deploy rebuilds the site
bash playground/deploy_cloudflare.sh
```

Then verify the *compiler*, not only the origin — compile a probe through the live
`/dist/playground.wasm` + `/dist/core.mdk` with `playground/dev_compile_node.mjs`,
and grep the live `core.mdk` for a line only the new source has. The custom domain
can lag `medaka.pages.dev` by about a minute after a deploy.

### Verifying a deploy

🚨 **Never read the deploy's exit code as the answer** — the preview trap above
exits 0 while production 404s. Verify the ORIGIN. Two tools, in this order:

```sh
# 1. the published doc sets — the whole 905-link stdlib index, by name
bash playground/verify_stdlib_deploy.sh https://medaka-lang.dev

# 2. the app itself in a real browser (needs node v24+ and system Chrome)
cd playground/e2e && \
  E2E_EXPECT_GUIDE=1 E2E_EXPECT_STDLIB=1 \
  node tests/playground.spec.mjs https://medaka-lang.dev /tmp/shots
```

`verify_stdlib_deploy.sh` compares the live `/stdlib/` route against **this
checkout's** `docs/stdlib` — the bare route, the entry-link count, the published
page set, every deep entry link (target status *and* `#anchor`), the stylesheet
and the back link — and names each mismatch individually. Clean run ends with

```
RESULT: PASS — https://medaka-lang.dev/stdlib/ matches docs/stdlib (905 entry links, 0 broken).
```

Exit 1 = a real mismatch, named above the summary. Exit 2 = the origin was
unreachable or the checkout could not supply expectations — deliberately
distinguished, because "I could not ask" is not "the answer was no".

The e2e spec takes the base url as its first argument. `E2E_EXPECT_GUIDE` /
`E2E_EXPECT_STDLIB` make its `/guide` and `/stdlib` route checks **mandatory**;
without them a missing doc set reads as a skip, not a failure. (`SITE=1 bash
playground/e2e/run.sh` sets both for the local `site/` tree.)

See `PLAYGROUND-DESIGN.md` §6.1 for the hosting rationale and the superseded
container-based plan.
