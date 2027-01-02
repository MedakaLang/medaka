// render_docs.mjs — the ONE Markdown→HTML render machine for the Medaka site.
//
// Renders every `.md` file in a doc-set directory into a standalone HTML page,
// using the committed `marked` bundle at vendor/marked/marked.js (no network, no
// npm install at render time), and writes a Markdown copy beside each page.
//
// It is doc-set-agnostic: the input directory is an argument, and the guide, the
// advanced topics, the stdlib reference, the reference section and the blog are
// five calls of it. What every page of the site shares (navigation, theme,
// footer) is in site_shell.mjs; the stylesheet is docs.css, over theme.css and site.css.
//
//   node render_docs.mjs --src <dir> --out <dir> [options]
//   node render_docs.mjs --fill <template.html> <out.html>
//                      fill the <!-- site-… --> comments of a hand-written
//                      page, index.html, 404.html or search.html
//
// Options
//   --src <dir>        input directory to enumerate `*.md` from   (required)
//   --out <dir>        output directory for the rendered pages    (required)
//   --exclude <a,b>    basenames NOT to render; a link to one takes the
//                      external rule below
//   --page <name>=<path>  one more page of this set, rendered from a file that
//                      lives elsewhere in the repository (path from the repo
//                      root): `--page syntax=docs/spec/SYNTAX.md`. Repeatable.
//   --title <text>     doc-set title, used in <title> and the page list
//   --description <text>  what the doc set is, in a sentence: the index page's
//                      description, and its opening line when it is synthetic
//   --sidebar-group <Label>=<a,b>  a labelled group of the page list, by page
//                      name without `.md`; `*` stands for every page no group
//                      names. Groups and pages appear in the order given, and
//                      previous/next follow it. A name with no page is skipped,
//                      so a group may name a chapter that is still to be written.
//                      Repeatable; with none, the list is flat and sorted.
//   --sidebar-hide <a,b>  pages that are rendered but not listed: no entry in the
//                      page list, no previous/next, and noindex. Each must exist.
//   --repo-url <url>   base URL that repo-relative links which leave the doc set
//                      are rewritten against (default: the GitHub blob URL for
//                      `main`). Pass `--repo-url ''` to leave them untouched.
//   --repo-root <dir>  repo root used to resolve those out-of-set links
//                      (default: the parent of this script's directory)
//   --root-url <href>  href of the site's root from a rendered page (default
//                      '../': a doc set is one directory below it)
//   --css-name <file>  basename of the stylesheet this doc set emits and links
//                      (default: 'guide.css'). Two doc sets rendered into the
//                      same directory must not both claim one filename.
//   --sibling <name>=<href>  a SIBLING doc set rendered beside this one: a link
//                      to `../<name>/X.md` (a page of `docs/<name>/`, resolved
//                      from the source's parent) is rewritten to `<href>/X`
//                      instead of to the repository, so the guide and the
//                      advanced topics reach each other's rendered pages. The
//                      source page must exist; a link to a missing one still
//                      falls through to the repository rule (and `make
//                      docs-links` refuses it). Repeatable.
//   --sibling-exclude <name>=<a,b>  basenames of that sibling's SOURCE pages its
//                      own builder does not render (the guide's OUTLINE.md, the
//                      stdlib notes). A link to one of them is not a page on the
//                      site, so it takes the repository rule like any other
//                      out-of-set link. Repeatable; must name a declared sibling.
//   --route <path>=<href>  a repository file another set renders with --page:
//                      `--route docs/spec/SYNTAX.md=../reference/syntax`.
//                      Repeatable.
//   --dist <dir>       the directory of `.mdk` modules the playground page SHIPS
//                      (playground/dist, staged by build_playground_wasm.sh).
//                      Optional: given, a block importing a module that is not
//                      there is classified not-runnable (conjunct 4 below);
//                      omitted, that one conjunct is skipped and everything else
//                      is unchanged.
//   --no-run-links     emit no "open in playground" footer under Medaka blocks
//                      (a doc set of prose whose code is illustration, not lessons).
//   --site-url <url>   the ABSOLUTE url this doc set is served at (e.g.
//                      https://medaka-lang.dev/guide). Given, every page gets a
//                      canonical link and link-preview tags (og:*, twitter:card),
//                      and the links in the Markdown copies become absolute.
//   --og-image <url>   absolute url of the 1200x630 card image; needs --site-url.
//   --og-image-alt <text>  alt text for that image.
//   --no-pager         omit the previous/next links at the foot of each page
//                      (a doc set whose pages are not read in order, like a blog).
//   --no-toc           omit "On this page".
//
// A page's description is the `<!-- description: … -->` comment in its source
// when there is one, else its first prose paragraph; `<!-- og-image: <file> -->`
// gives that page its own card image, relative to --site-url, and
// `<!-- og-image-alt: … -->` its alt text.
//
// ADDRESSES. A page is the file `X.html`, which a static host also serves at
// `X`; Cloudflare Pages answers `X.html` with a redirect to `X`. Links are
// therefore written without the extension, and old `.html` addresses keep working.
//
// Besides one page per source `.md`, the renderer emits a doc-set INDEX page at
// `index.html`: a static host serves nothing at a bare directory URL without
// one, so `/guide/` would 404 for anyone who types the route rather than
// following a link into a specific chapter.
//
// Output contract (the playground's "Open in Playground" round trip,
// guide_wasm_differential.mjs and the e2e harness depend on this shape):
//
//   <div class="codeblock kind-medaka" data-lang="medaka" data-fence="medaka"
//        data-source="<HTML-escaped raw fence body>" …>
//     <pre><code class="language-medaka">…escaped source…</code></pre>
//   </div>
//
// `data-source` carries the exact fence body, so a later pass can recover the
// program text without re-parsing the Markdown. `data-lang` is the normalized
// fence label (the token before any `:` or whitespace); `data-fence` is the raw
// info string. `data-copy`, where present, asks docs.js for a copy button and
// names the block.
//
// SCROLLING BLOCKS. A block that scrolls has to be a tab stop and one that fits
// should not be, and only the browser knows which is which. So the page ships
// `tabindex="0"` on every block whose longest line could overflow the narrowest
// window supported (SCROLLS_OVER below), which errs on the side of reachable, and
// docs.js measures and corrects it. Without script, no scrolling block is
// unreachable; a few that fit are extra stops.
//
// Fence labels are a CLOSED SET (KNOWN_FENCES below). An unknown label is a hard
// error, not a silent fall-through to unhighlighted prose: a doc that grows a new
// fence kind must teach this renderer about it.

import { readdirSync, readFileSync, mkdirSync, writeFileSync, rmSync, existsSync } from 'node:fs';
import { join, resolve, dirname, basename, relative, posix } from 'node:path';
import { fileURLToPath } from 'node:url';

import { Marked, marked } from './vendor/marked/marked.js';
import { highlightMedaka } from './highlight_medaka.mjs';
import { browserSupport } from './browser_support.mjs';
import { BUILT_FROM, REPO, buildStamp, escapeHtml, headLinks, siteFooter, siteHeader } from './site_shell.mjs';

const HERE = dirname(fileURLToPath(import.meta.url));

// ── fence labels ────────────────────────────────────────────────────────────
// Every label the doc corpus uses, with the CSS class the block gets. `medaka*`
// blocks are Medaka source in one of four dispositions; `toml` is a manifest.
const KNOWN_FENCES = {
  'medaka': 'medaka',            // a complete, checkable program
  'medaka-expect': 'output',     // the expected stdout of the block above it
  'medaka-project': 'medaka',    // a multi-file project listing
  'medaka-nocheck': 'medaka',    // a fragment, deliberately not standalone
  'toml': 'toml',                // a medaka.toml manifest
  'sh': 'shell',                 // commands to type, with nothing else among them
  'python': 'foreign',           // another language's code, for comparison
  'text': 'plain',               // a diagram, a table of characters, output
  '': 'plain',                   // an unlabelled fence (shell transcripts, trees)
};

// A `medaka-nocheck` block whose note is a diagnostic code, or says that the
// program is refused or stopped, is meant to fail. What happens to it, for the
// reader, or null for a fragment. A `W-MAIN-` program passes `check` and is
// refused by `run` and `build`.
export function failureLabel(info) {
  const note = /^medaka-nocheck:\s*(.*)$/.exec(info)?.[1];
  if (note === undefined) return null;
  const code = /^[LPRTWE]-[A-Z0-9-]+$/.exec(note)?.[0];
  if (code?.startsWith('W-MAIN-')) return 'Does not run';
  if (code?.startsWith('W-')) return 'Compiles with a warning';
  if (code?.startsWith('E-') || /program is stopped at run time/.test(note)) return 'Fails when run';
  if (code || /program is refused|^intentionally invalid/.test(note)) return 'Does not compile';
  return null;
}

// A compiler's message, a transcript and a program's output wrap where they are
// too long for the block. A line of source quoted by a message, and the line of
// carets under it, must stay in columns, so those lines are left to scroll. A
// plain block that draws a diagram or a tree of files is left alone.
const DRAWING = /[├└│┌┐┘─]|[|+]--/;
const QUOTED = /^\s*\d*\s*\||^\s*\^/;

export function wrapLines(text) {
  const lines = text.split('\n');
  return lines.map((line, i) => (line === '' || QUOTED.test(line) || /^\s*\^/.test(lines[i + 1] ?? '')
    ? escapeHtml(line) : `<span class="wrap">${escapeHtml(line)}</span>`)).join('\n');
}

// The longest line, in characters, that fits a code block at the narrowest window
// the site supports: 320px less the page's and the block's padding, over the
// width of one character at the code size.
const SCROLLS_OVER = 28;

// ── "open in playground" runnability partition ─────────────────────────────
// A fenced block is RUNNABLE in the browser playground iff ALL of:
//   1. its normalized fence label is exactly `medaka` (not `medaka-project` —
//      multi-file, the playground has one buffer; not `medaka-nocheck` — a
//      fragment never meant to stand alone; and not `medaka-expect`/`toml`/an
//      unlabelled fence, none of which are Medaka source to run at all), AND
//   2. it can run in a browser (browser_support.mjs): it mentions no function
//      that reaches something the browser target does not grant or lower, and
//      it reads no file that it did not write. The compiler refuses the first
//      kind and the second ends in an error, so neither gets a link.
//   3. it defines a top-level `main`. A block without one is not a program:
//      natively `medaka run`/`build` refuse it with one located error
//      (W-MAIN-MISSING), and the browser answers the same code. The ▶ button would open a guaranteed
//      failure, so there must not be one.
//   4. every module it imports is one the page SHIPS. A `import test` resolves
//      natively and 404s in the browser, which fetches each import from
//      `dist/<id>.mdk`. The shipped set is DERIVED from a `--dist` directory,
//      never hardcoded; with no `--dist` this conjunct is skipped (a caller that
//      does not know which modules its page ships cannot be asked to assert
//      anything about them — see parseArgs).
// A whole program outside that partition (a project of several files, or one that
// fails conjunct 2 or 4) gets a note that says why it has no link. A fragment gets
// neither: it is `medaka-nocheck`, or has no `main`. See playground/NOTES.md for
// the corpus counts this partition currently produces.
//
// ⚠️ Conjuncts 3 and 4 are also stated, INDEPENDENTLY, by
// playground/guide_wasm_differential.mjs (`ruleSaysRunnable` there, plus its
// `definesMain`/`unshippedImports`). That duplication is deliberate — a shared
// constant cannot disagree with itself, and the differential's job is to catch
// the render and the rule drifting apart — so a change here needs the mirror
// there.
let support = null;
const browser = () => (support ??= browserSupport(resolve(HERE, '..')));

// Conjunct 3. A top-level `main` binding starts a line, so anchor to one.
const definesMain = (text) => /^main\b/m.test(text);

// Conjunct 4. Top-level `import <module>` — the module id is the dotted path
// after the keyword (`crypto.sha256`, staged as dist/crypto.sha256.mdk); the selective/alias/wildcard tail is
// irrelevant to WHICH file the page must have fetched.
function unshippedImports(text, shipped) {
  const out = [];
  for (const m of text.matchAll(/^\s*(?:export\s+)?import\s+([a-z][a-z_0-9]*(?:\.[a-z][a-z_0-9]*)*)/gm)) {
    if (!shipped.has(m[1])) out.push(m[1]);
  }
  return out;
}

// The shipped-module set, DERIVED from what build_playground_wasm.sh staged —
// exactly the files main.js can fetch as `dist/<id>.mdk`. `null`/absent means
// "this caller does not know the shipped set", which SKIPS conjunct 4; an empty
// directory would be a legitimately empty set and is NOT the same thing.
//
// Exported because a caller that wants to RECOMPUTE `classifyRunnable` over an
// already-rendered page (playground/guide_render_test.mjs check 8) must feed it
// the identical set the render used — deriving it a second time by hand is
// exactly the drift that check exists to catch.
export function shippedModules(distDir) {
  return distDir === null || distDir === undefined
    ? null
    : new Set(readdirSync(distDir).filter((f) => f.endsWith('.mdk')).map((f) => f.replace(/\.mdk$/, '')));
}

// `note` is the HTML a reader sees in place of the link, or null for a fragment.
export function classifyRunnable(label, text, shipped) {
  const not = (note) => ({ runnable: false, note });
  const code = (name) => `<code>${escapeHtml(name)}</code>`;
  if (label === 'medaka-project') return not('This example has several files, and the playground runs one.');
  if (label === 'medaka-nocheck' || !definesMain(text)) return not(null);
  const cannot = browser().explain(text);
  if (cannot?.name) {
    return not(`This example uses ${code(cannot.name)}, ${cannot.why}, so it does not run in the browser.`);
  }
  if (cannot) return not(`This example reads ${code(cannot.path)}, a file the playground does not have.`);
  const missing = shipped ? unshippedImports(text, shipped) : [];
  if (missing.length) {
    return not(`This example imports ${missing.map(code).join(', ')}, which the playground does not include.`);
  }
  return { runnable: true, note: null };
}

// Mirrors playground/main.js `encodeProgram` byte-for-byte: UTF-8 bytes -> base64
// -> URL-safe (`+`->`-`, `/`->`_`, trailing `=` stripped). A pure string
// transform, so the build can compute it without any browser runtime.
function encodeProgram(src) {
  return Buffer.from(src, 'utf8').toString('base64')
    .replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '');
}

// ── doctest fences ──────────────────────────────────────────────────────────
// `medaka doc` publishes every doctest as a `medaka` fence whose first line is
// the `> expr` prompt — `renderDocSegment (ExampleSeg ls)`, compiler/tools/
// doc.mdk, and an `ExampleSeg` starts at a `> ` line by construction
// (`isExampleStart`). A Medaka program cannot begin with `> `, so the prompt is
// a structural signal from the generator's own output, and it is the ONLY
// signal this renderer is allowed to use here: a doctest fence is one shaped
// as a transcript, never one that happens to live under `docs/stdlib` (a
// `--src`/doc-set comparison would be a per-caller flag, and would misclassify
// the identical construct anywhere else it appears).
//
// Val ruling (#2384): a doctest gets NO runnability footer at all — neither a
// ▶ link nor a note that there is none. It is a transcript of an expression and its
// value (`> range 2 5` / `[2, 3, 4]`), verified on every `medaka test` run; it
// was never a program, and the prose already says what runs it.
export const DOCTEST_PROMPT = /^> /;

// Mark each top-level `code` token that is a doctest transcript. Run as
// marked's `processAllTokens` hook so the classification lives in one place
// the `code` renderer and any test can share.
export function markDoctestFences(tokens) {
  for (const tok of tokens) {
    if (tok.type === 'code') {
      tok.isDoctest = (tok.lang ?? '').trim() === 'medaka' && DOCTEST_PROMPT.test(tok.text);
    }
  }
  return tokens;
}

function runnableFooter(status, text, playgroundUrl, name) {
  if (status.runnable) {
    const href = `${playgroundUrl}#code=${encodeProgram(text)}`;
    return `<div class="codeblock-actions">`
      + `<a class="pg-run" href="${escapeHtml(href)}" rel="noopener" aria-label="Open in Playground: ${escapeHtml(name)}">`
      + `<span aria-hidden="true">&#9654; </span>Open in Playground</a>`
      + `</div>`;
  }
  return status.note === null ? ''
    : `<div class="codeblock-actions"><span class="pg-not-runnable">${status.note}</span></div>`;
}

// The inverse of `escapeHtml`, plus the handful of named entities an author may
// have typed literally in Markdown. Heading text reaches the slugger already
// HTML-escaped (marked's `parseInline` escapes as it renders), so without this
// the `[^\w\s-]` strip below sees `&quot;` as the five bare letters `quot` and
// welds them into the anchor — `#quothello-worldquot-in-medaka`. Decode FIRST,
// so the punctuation is punctuation again and gets stripped as punctuation.
// `&amp;` is decoded LAST: doing it first would let `&amp;lt;` become `<`.
export const decodeEntities = (s) =>
  s.replace(/&#(\d+);/g, (_, d) => String.fromCodePoint(Number(d)))
   .replace(/&#[xX]([0-9a-fA-F]+);/g, (_, h) => String.fromCodePoint(parseInt(h, 16)))
   .replace(/&quot;/g, '"').replace(/&apos;/g, "'")
   .replace(/&lt;/g, '<').replace(/&gt;/g, '>')
   .replace(/&nbsp;/g, ' ')
   .replace(/&amp;/g, '&');

// Slug from heading TEXT, GitHub-flavoured: lowercase, drop everything that is
// not a word char / space / hyphen, spaces → hyphens. Collision-safe via a
// per-page seen-count suffix, so two identically-titled headings get stable,
// distinct anchors in document order.
function slugger() {
  const seen = new Map();
  return (text) => {
    const base = decodeEntities(text.replace(/<[^>]*>/g, '')).toLowerCase().trim()
      .replace(/[^\w\s-]/g, '')
      .replace(/\s+/g, '-')
      .replace(/-+/g, '-')
      .replace(/^-|-$/g, '') || 'section';
    const n = seen.get(base) ?? 0;
    seen.set(base, n + 1);
    return n === 0 ? base : `${base}-${n}`;
  };
}

// A `#fragment` written for GitHub's slugs, which keep the run of hyphens that
// dropped punctuation leaves (`#removed--do-not-use`), as one of ours.
const siteFragment = (frag) =>
  frag && `#${frag.slice(1).replace(/-+/g, '-').replace(/^-|-$/g, '')}`;

const list = (v) => v.split(',').map((s) => s.trim()).filter(Boolean);

function parseArgs(argv) {
  const opts = {
    src: null, out: null, exclude: [], title: null, description: null,
    repoUrl: `${REPO}/blob/main`,
    repoRoot: resolve(HERE, '..'),
    rootUrl: '../',
    cssName: 'guide.css',
    extraPages: [], sidebarGroups: [], sidebarHide: [], routes: [],
    // false = no "open in playground" footer under any Medaka block (--no-run-links).
    runLinks: true,
    // Absolute base url + card image for link-preview tags; null = no tags.
    siteUrl: null, ogImage: null, ogImageAlt: '',
    pager: true,
    toc: true,
    // Sibling doc sets, {name, href, exclude}: see --sibling above. Empty = every
    // out-of-set link goes to the repository.
    siblings: [],
    // null = "this caller does not know the shipped-module set", which SKIPS the
    // unshipped-import conjunct rather than asserting an empty set (which would
    // call every importing block not-runnable).
    distDir: null,
  };
  for (let i = 0; i < argv.length; i++) {
    const a = argv[i];
    const next = () => {
      if (i + 1 >= argv.length) throw new Error(`${a} needs a value`);
      return argv[++i];
    };
    const pair = (shape) => {
      const v = next();
      const eq = v.indexOf('=');
      if (eq <= 0 || eq === v.length - 1) throw new Error(`${a} needs ${shape}, got: ${v}`);
      return [v.slice(0, eq), v.slice(eq + 1)];
    };
    switch (a) {
      case '--src': opts.src = resolve(next()); break;
      case '--out': opts.out = resolve(next()); break;
      case '--exclude': opts.exclude = list(next()); break;
      case '--page': {
        const [name, path] = pair('name=path');
        opts.extraPages.push({ name, path });
        break;
      }
      case '--title': opts.title = next(); break;
      case '--description': opts.description = next(); break;
      case '--sidebar-group': {
        const [label, names] = pair('Label=a,b');
        opts.sidebarGroups.push({ label, names: list(names) });
        break;
      }
      case '--sidebar-hide': opts.sidebarHide = list(next()); break;
      case '--repo-url': opts.repoUrl = next().replace(/\/+$/, ''); break;
      case '--repo-root': opts.repoRoot = resolve(next()); break;
      case '--root-url': opts.rootUrl = next(); break;
      case '--css-name': opts.cssName = next(); break;
      case '--sibling': {
        const [name, href] = pair('name=href');
        if (name.includes('/') || name.includes('\\')) {
          throw new Error(`--sibling name must be a bare directory name under docs/, not a path: ${name}`);
        }
        opts.siblings.push({ name, href: href.replace(/\/+$/, ''), exclude: [] });
        break;
      }
      case '--sibling-exclude': {
        const [name, files] = pair('name=a,b');
        const sib = opts.siblings.find((s) => s.name === name);
        if (!sib) throw new Error(`--sibling-exclude names \`${name}\`, which no earlier --sibling declared`);
        sib.exclude.push(...list(files));
        break;
      }
      case '--route': {
        const [path, href] = pair('path=href');
        opts.routes.push({ path, href });
        break;
      }
      case '--dist': opts.distDir = resolve(next()); break;
      case '--no-run-links': opts.runLinks = false; break;
      case '--site-url': opts.siteUrl = next().replace(/\/+$/, ''); break;
      case '--og-image': opts.ogImage = next(); break;
      case '--og-image-alt': opts.ogImageAlt = next(); break;
      case '--no-pager': opts.pager = false; break;
      case '--no-toc': opts.toc = false; break;
      default: throw new Error(`unknown argument: ${a}`);
    }
  }
  if (!opts.src || !opts.out) throw new Error('both --src and --out are required');
  if (opts.cssName.includes('/') || opts.cssName.includes('\\')) {
    throw new Error(`--css-name must be a bare filename, not a path: ${opts.cssName}`);
  }
  for (const [flag, v] of [['--site-url', opts.siteUrl], ['--og-image', opts.ogImage]]) {
    if (v !== null && !/^https?:\/\//.test(v)) throw new Error(`${flag} must be an absolute url, got: ${v}`);
  }
  if (opts.ogImage && !opts.siteUrl) throw new Error('--og-image needs --site-url');
  // A --dist that is not there is a hard error, never a silent skip: the caller
  // asked for the check, so failing to perform it must be loud.
  if (opts.distDir && !existsSync(opts.distDir)) {
    throw new Error(`--dist does not exist: ${opts.distDir}`);
  }
  return opts;
}

// ── the renderer ────────────────────────────────────────────────────────────
// The href of page `name` from a page of the same set.
const pageHref = (name) => (name === 'index' ? './' : name);

export function renderDocSet(opts) {
  const { src, out, exclude = [], repoUrl, repoRoot, rootUrl = '../', cssName = 'guide.css',
          extraPages = [], sidebarGroups = [], sidebarHide = [], routes = [], siblings = [],
          distDir = null, runLinks = true, siteUrl = null, ogImage = null, ogImageAlt = '',
          pager = true, toc = true, description = null, stamp = null } = opts;
  if (!existsSync(src)) throw new Error(`--src does not exist: ${src}`);

  // Enumerate the doc set from the DIRECTORY — never a hardcoded chapter list, so
  // a new chapter appears on the site by existing.
  const pages = readdirSync(src)
    .filter((f) => f.endsWith('.md'))
    .filter((f) => !exclude.includes(f))
    .sort()
    .map((file) => ({ name: file.replace(/\.md$/, ''), file, path: join(src, file) }));
  for (const { name, path } of extraPages) {
    const abs = resolve(repoRoot, path);
    if (!existsSync(abs)) throw new Error(`--page ${name} names ${path}, which does not exist`);
    if (pages.some((p) => p.name === name)) throw new Error(`--page ${name} is already a page of ${src}`);
    pages.push({ name, file: basename(path), path: abs });
  }
  if (pages.length === 0) throw new Error(`no .md files to render in ${src}`);
  for (const p of pages) {
    p.markdown = readFileSync(p.path, 'utf8');
    // The page list shows a page by its H1, never by its filename.
    p.title = pageTitleOf(p.markdown, p.name);
  }

  const set = {
    src, pages, repoUrl, repoRoot, rootUrl, cssName, runLinks, siteUrl, ogImage, ogImageAlt, toc, stamp, description,
    title: opts.title ?? basename(src),
    section: siteUrl ? new URL(siteUrl).pathname.slice(1) : basename(src),
    shipped: shippedModules(distDir),
    byPath: new Map(pages.map((p) => [p.path, pageHref(p.name)])),
    // A sibling doc set's SOURCE directory sits beside this one (docs/guide next
    // to docs/advanced), so it is resolved from the source's parent, never from
    // the repo root: pointing the renderer at a scratch copy of a doc set keeps
    // its siblings scratch-relative too.
    siblingDirs: siblings.map((s) =>
      ({ dir: resolve(src, '..', s.name), href: s.href, exclude: new Set(s.exclude ?? []) })),
    routes: new Map(routes.map((r) => [resolve(repoRoot, r.path), r.href])),
  };
  set.groups = sidebar(pages, sidebarGroups, sidebarHide);
  set.hidden = new Set(sidebarHide);
  // Previous/next follow the page list; an authored index.md is the doc set's
  // landing page, not a chapter, so it is not in the sequence.
  set.sequence = pager ? set.groups.flatMap((g) => g.pages) : [];

  const rendered = pages.map((page) => renderPage(set, page));

  rmSync(out, { recursive: true, force: true });
  mkdirSync(out, { recursive: true });
  // The doc-set index. A static host serves a directory URL from its index.html
  // or not at all, so without this the bare `/guide/` route is a 404 even though
  // every chapter page is present.
  //
  // ⚠️ Only when the doc set does NOT supply one. `docs/stdlib/index.md` is the
  // generated library index, with a link for every entry, and a synthetic page
  // written over it would drop all of them.
  const index = pages.some((p) => p.name === 'index') ? [] : [indexPage(set)];
  for (const page of [...rendered, ...index]) {
    writeFileSync(join(out, page.outFile), page.html);
    writeFileSync(join(out, page.outFile.replace(/\.html$/, '.md')), page.markdown);
  }
  writeFileSync(join(out, cssName), readFileSync(join(HERE, 'docs.css')));
  return rendered;
}

// The page list: [{label, pages}]. `label` is null for the one flat list a set
// with no --sidebar-group gets.
function sidebar(pages, groups, hide) {
  const byName = new Map(pages.map((p) => [p.name, p]));
  for (const name of hide) {
    if (!byName.has(name)) throw new Error(`--sidebar-hide names \`${name}\`, which is not a page of this set`);
  }
  const listed = pages.filter((p) => p.name !== 'index' && !hide.includes(p.name));
  if (groups.length === 0) return [{ label: null, pages: listed }];
  const named = new Set(groups.flatMap((g) => g.names));
  const rest = listed.filter((p) => !named.has(p.name));
  if (rest.length > 0 && !named.has('*')) {
    throw new Error(`no --sidebar-group lists ${rest.map((p) => p.name).join(', ')}; name them, or give one group \`*\``);
  }
  return groups
    .map(({ label, names }) => ({
      label,
      pages: names.flatMap((n) => (n === '*' ? rest : listed.filter((p) => p.name === n))),
    }))
    .filter((g) => g.pages.length > 0);
}

// A page's title is its first H1 with inline code marks stripped (`do` and
// Thenables -> do and Thenables); the name is the fallback for a page with no
// H1 at all.
function pageTitleOf(markdown, name) {
  return (markdown.match(/^#\s+(.+)$/m)?.[1] ?? name).replace(/`/g, '').trim();
}

// What to call a code block when something has to name it: the first thing it
// defines, or else the section it is in. `taken` keeps the names of one page apart.
function blockName(kind, text, section, taken) {
  let name = section;
  if (kind === 'medaka') {
    for (const line of text.split('\n')) {
      const m = line.match(/^(?:(?:public|export)\s+)*(?:data|newtype|type|interface|effect)\s+([A-Z]\w*)/)
        ?? line.match(/^(?:export\s+)?([a-z]\w*)\b[^=:]*(?:=|:)/);
      if (m && !['main', 'import', 'impl', 'test', 'prop', 'bench'].includes(m[1])) { name = m[1]; break; }
    }
  }
  const n = (taken.get(name) ?? 0) + 1;
  taken.set(name, n);
  return n === 1 ? name : `${name} (${n})`;
}

// What docs.js turns into a tab stop when the element scrolls, and the attributes
// of one that is a stop to begin with.
function scrollAttrs(role, label, stop) {
  const l = escapeHtml(label);
  return ` data-scroll-role="${role}" data-scroll-label="${l}"`
    + (stop ? ` tabindex="0" role="${role}" aria-label="${l}"` : '');
}

function renderPage(set, page) {
  const { file, name, markdown } = page;
  const slug = slugger();
  const toc = [];
  const blockNames = new Map();
  let section = page.title;
  let tables = 0;
  const md = new Marked({ gfm: true, breaks: false });
  // Errors are COLLECTED, not thrown from inside a renderer hook: marked wraps a
  // throw from a hook with "Please report this to markedjs/marked", which points
  // a reader at the wrong project. We report them all ourselves after the parse.
  const errors = [];

  md.use({
    hooks: { processAllTokens: markDoctestFences },
    renderer: {
      heading({ tokens, depth }) {
        const text = this.parser.parseInline(tokens);
        const plain = text.replace(/<[^>]*>/g, '');
        const id = slug(plain);
        section = decodeEntities(plain);
        if (depth >= 2 && depth <= 3) toc.push({ id, depth, text: plain });
        const heading = `<h${depth} id="${id}">${text}</h${depth}>`;
        if (depth === 1) return `${heading}\n`;
        // `plain` is already escaped: it is rendered inline text without its tags.
        return `<div class="heading h${depth}">${heading}`
          + `<a class="anchor" href="#${id}" aria-label="Link to section ${plain}">#</a></div>\n`;
      },

      code({ text, lang, isDoctest }) {
        const info = (lang ?? '').trim();
        // `medaka-nocheck: some prose about why` — the label is the token before
        // any `:` or whitespace; the rest is a human note.
        const label = info.split(/[\s:]/, 1)[0];
        if (!(label in KNOWN_FENCES)) {
          errors.push(
            `${file}: unknown fence label \`${label}\` (info string: \`${info}\`). ` +
            `Teach playground/render_docs.mjs about it — an unknown label must not ` +
            `silently render as unhighlighted prose.`);
        }
        const kind = KNOWN_FENCES[label] ?? 'unknown';
        // Copy buttons go on what a reader would paste: a program, a manifest,
        // commands. A doctest is a transcript and an unlabelled block is output
        // or a signature.
        const copied = (kind === 'medaka' && !isDoctest) || kind === 'toml' || kind === 'shell';
        const called = copied ? blockName(kind, text, section, blockNames) : section;
        const scrollLabel = kind === 'output' ? `Output: ${called}` : `Code: ${called}`;
        const wide = text.split('\n').some((line) => line.length > SCROLLS_OVER);
        const footer = kind === 'medaka' && !isDoctest && set.runLinks
          ? runnableFooter(classifyRunnable(label, text, set.shipped), text, set.rootUrl, called)
          : '';
        const failure = failureLabel(info);
        return `<div class="codeblock kind-${kind}"`
          + ` data-lang="${escapeHtml(label || 'plain')}"`
          + ` data-fence="${escapeHtml(info)}"`
          + ` data-source="${escapeHtml(text)}"`
          + (copied ? ` data-copy="${escapeHtml(called)}"` : '') + '>'
          + (kind === 'output' ? '<p class="codeblock-caption">Output</p>' : '')
          + (failure ? `<p class="codeblock-caption codeblock-failure">${failure}</p>` : '')
          + `<pre${scrollAttrs('group', scrollLabel, wide)}><code class="language-${escapeHtml(label || 'plain')}">`
          // Only real Medaka source is highlighted. `kind === 'medaka'` covers
          // `medaka`/`medaka-project`/`medaka-nocheck` (KNOWN_FENCES above);
          // `medaka-expect` is documented stdout, not source, and the others
          // are not Medaka: all keep the flat plain-escaped body. The
          // `data-source` attribute above is ALWAYS `escapeHtml(text)`, never
          // highlighted: it is what the playground round-trip and the wasm
          // differential read back as the block's source.
          + `${kind === 'medaka' ? highlightMedaka(text)
            : kind === 'output' || (kind === 'plain' && !DRAWING.test(text)) ? wrapLines(text)
              : escapeHtml(text)}</code></pre>${footer}</div>\n`;
      },

      table(token) {
        tables++;
        const html = marked.Renderer.prototype.table.call(this, token);
        // Which tables scroll is a layout question, so docs.js settles it.
        return `<div class="table-scroll"${scrollAttrs('region', `Table ${tables}: ${section}`, true)}>\n${html}</div>\n`;
      },

      link({ href, title, tokens }) {
        const body = this.parser.parseInline(tokens);
        const rewritten = rewriteHref(href, set, page, errors);
        const t = title ? ` title="${escapeHtml(title)}"` : '';
        const ext = /^https?:/.test(rewritten) ? ' rel="noopener"' : '';
        return `<a href="${escapeHtml(rewritten)}"${t}${ext}>${body}</a>`;
      },
    },
  });

  const body = md.parse(markdown);
  if (errors.length > 0) throw new Error(errors.join('\n  '));
  const index = name === 'index';

  return {
    srcFile: file,
    name,
    outFile: `${name}.html`,
    title: page.title,
    toc,
    markdown: markdownCopy(set, page),
    html: pageShell(set, {
      name, title: page.title, body, toc: set.toc ? toc : [], ...pageOg(set, markdown),
      description: index && set.description && !/<!--\s*description:/.test(markdown)
        ? set.description : pageDescription(markdown),
      source: `blob/main/${relative(set.repoRoot, page.path).split(/[\\/]/).join(posix.sep)}`,
    }),
  };
}

// A page's own card image, `<!-- og-image: <file> -->`, resolved against the doc
// set's --site-url, replaces the doc set's --og-image for that page alone.
function pageOg({ siteUrl, ogImage, ogImageAlt }, markdown) {
  const own = markdown.match(/<!--\s*og-image:\s*(\S+)\s*-->/);
  if (!siteUrl || !own) return { ogImage, ogImageAlt };
  const url = /^https?:\/\//.test(own[1]) ? own[1] : `${siteUrl}/${own[1]}`;
  const alt = markdown.match(/<!--\s*og-image-alt:\s*([\s\S]*?)-->/);
  return { ogImage: url, ogImageAlt: alt ? alt[1].trim() : ogImageAlt };
}

// A page's description: its `<!-- description: … -->` comment, else the first
// prose paragraph with the Markdown syntax stripped, cut at a word boundary near
// 200 characters.
export function pageDescription(markdown) {
  const explicit = markdown.match(/<!--\s*description:\s*([\s\S]*?)-->/);
  const paragraph = explicit ? explicit[1]
    : (markdown.split(/\n\s*\n/).map((b) => b.trim())
        .find((b) => b !== '' && !/^(#|```|<|>|-|\*|\||\d+\.)/.test(b)) ?? '');
  const plain = paragraph
    .replace(/\[([^\]]*)\]\([^)]*\)/g, '$1')
    .replace(/[`*_]/g, '')
    .replace(/\s+/g, ' ')
    .trim();
  if (plain.length <= 200) return plain;
  return plain.slice(0, 200).replace(/\s+\S*$/, '') + '…';
}

// Rewrite one href.
//   - a page of this set                          → that page
//   - a file another set renders (--route)        → that page
//   - a page of a --sibling doc set               → that set's rendered page
//   - any other repo-relative path                → repoUrl + the repo-relative path;
//     with a line number, at the commit the site is built from, where that line is right
//   - anything else (absolute URL, bare #anchor)  → untouched
// each with its #fragment kept. Pages are linked without `.html` (ADDRESSES, above).
//
// The SOURCE `.md` files are never edited — `make docs-links` gates those, and the
// rewrite lives entirely in the rendered output.
function rewriteHref(href, set, page, errors) {
  if (!href || /^[a-z][a-z0-9+.-]*:/i.test(href) || href.startsWith('//')) return href;
  if (href.startsWith('#')) return siteFragment(href);
  const hash = href.indexOf('#');
  const path = hash === -1 ? href : href.slice(0, hash);
  const frag = hash === -1 ? '' : href.slice(hash);
  const abs = resolve(dirname(page.path), path);

  const own = set.byPath.get(abs) ?? set.routes.get(abs);
  if (own !== undefined) return own + siteFragment(frag);

  // A cross-chapter link naming a sibling that is not in the rendered set is a
  // BROKEN link, not an out-of-set one. Falling through to the repository rewrite
  // below would quietly turn it into a plausible-looking GitHub URL that 404s, so
  // refuse instead.
  if (!path.includes('/') && path.endsWith('.md') && dirname(page.path) === set.src) {
    errors.push(
      `${page.file}: cross-chapter link \`${href}\` names \`${path}\`, which is not ` +
      `in the rendered doc set (missing, or excluded from rendering).`);
    return href;
  }

  // Only a `.md` DIRECTLY inside a sibling's directory qualifies, and only if it
  // exists and the sibling's builder renders it (--sibling-exclude) — a missing or
  // unrendered one falls through to the repository rule rather than becoming a
  // plausible-looking 404 on our own site.
  if (path.endsWith('.md')) {
    for (const { dir, href: base, exclude } of set.siblingDirs) {
      if (dirname(abs) === dir && existsSync(abs) && !exclude.has(basename(abs))) {
        const name = basename(abs, '.md');
        return `${base}/${name === 'index' ? '' : name}${siteFragment(frag)}`;
      }
    }
  }

  // Everything else relative points OUT of the doc set (../../stdlib/core.mdk, …).
  // Those files are not rendered, so send them at the repository instead.
  if (!set.repoUrl) return href;
  const rel = relative(set.repoRoot, abs);
  if (rel.startsWith('..')) return href;   // escapes the repo — leave it alone
  const base = set.stamp && /^#L\d/.test(frag) ? set.repoUrl.replace(/\/blob\/main$/, `/blob/${set.stamp.commit}`) : set.repoUrl;
  return `${base}/${rel.split(/[\\/]/).join(posix.sep)}${frag}`;
}

// ── the Markdown copy ───────────────────────────────────────────────────────
// The page's source with its links resolved, so that a reader who fetched
// `/guide/03-functions.md` can follow them: a link to a page of the site becomes
// the absolute address of that page's own Markdown copy, and any other relative
// link the repository address the HTML page uses. Fenced code and code spans are
// copied as they are, and authoring comments (`<!-- og-image: … -->`) are dropped.
function markdownCopy(set, page) {
  const resolveLink = (href) => {
    const to = rewriteHref(href, set, page, []);
    if (/^(?:[a-z][a-z0-9+.-]*:|#|\/\/)/i.test(to) || !set.siteUrl) return to;
    const url = new URL(to, `${set.siteUrl}/`);
    url.pathname += url.pathname.endsWith('/') ? 'index.md' : '.md';
    return url.href;
  };
  const prose = (text) => text
    .replace(/<!--[\s\S]*?-->\n*/g, '')
    .replace(/(`+)(?!`)[\s\S]*?[^`]\1(?!`)|\]\(([^()\s]+)(\s+"[^"]*")?\)/g,
      (all, tick, href, title = '') => (tick ? all : `](${resolveLink(href)}${title})`));
  const out = [];
  let chunk = [];
  let fence = null;
  const flush = () => { if (chunk.length) out.push(prose(chunk.join('\n'))); chunk = []; };
  for (const line of page.markdown.split('\n')) {
    const mark = line.match(/^\s*(?:>\s?)*(```+|~~~+)/)?.[1];
    if (fence !== null) {
      out.push(line);
      if (mark && mark[0] === fence[0] && mark.length >= fence.length) fence = null;
    } else if (mark) {
      flush();
      // The fence's note is no prose, so the copy says what the page says.
      const [, prefix, info] = line.match(/^(\s*(?:>\s?)*)(?:```+|~~~+)(.*)$/);
      const failure = failureLabel(info.trim());
      if (failure) out.push(`${prefix}${failure}:`, prefix.trimEnd());
      out.push(line);
      fence = mark;
    } else chunk.push(line);
  }
  flush();
  return out.join('\n').replace(/\n*$/, '\n') + markdownFooter(set, page.name);
}

function markdownFooter({ siteUrl, stamp }, name) {
  if (!siteUrl) return '';
  const built = stamp ? `Medaka ${stamp.version}, commit ${stamp.commit}, ${stamp.date}. ` : '';
  return `\n---\n\n${built}Web page: ${siteUrl}/${name === 'index' ? '' : name}\n`;
}

// ── contents ────────────────────────────────────────────────────────────────
const tocEntry = (h) => `<li class="toc-h${h.depth}"><a href="#${h.id}">${h.text}</a></li>`;

const LONG_CONTENTS = 40;

const tocGroup = (label, entries, count) => `<li><details class="toc-group">\n<summary>${label}: ${count}</summary>\n<ul>\n`
  + `${entries.map(tocEntry).join('\n')}\n</ul>\n</details></li>`;

// "On this page", as list items. A catalog has one heading per entry, which is a
// single word, and past LONG_CONTENTS its entries are put in closed groups. Entries
// that are `###` headings, as the diagnostic codes are, go under their `##` heading,
// which the group lists first. Entries that are `##` headings are grouped by the
// first letter after whatever all the names share (`rule-`), and a heading that is
// no entry stays on its own.
export function contentsList(toc) {
  if (toc.filter((h) => h.depth === 3 && !/\s/.test(h.text)).length > LONG_CONTENTS) {
    const parts = [];
    for (const h of toc) {
      if (h.depth === 2 || parts.length === 0) parts.push([h]);
      else parts.at(-1).push(h);
    }
    return parts.map((p) => (p.length === 1 ? tocEntry(p[0]) : tocGroup(p[0].text, p, p.length - 1))).join('\n');
  }
  const top = toc.filter((h) => h.depth === 2);
  const isEntry = (h) => h.depth === 2 && !/\s/.test(h.text);
  const names = top.filter(isEntry).map((h) => h.text);
  if (names.length <= LONG_CONTENTS) return toc.map(tocEntry).join('\n');
  let shared = names[0].match(/^[^-]*-/)?.[0] ?? '';
  if (!names.every((n) => n.startsWith(shared))) shared = '';
  const groups = new Map();   // label → entries
  const items = [];
  for (const h of top) {
    if (!isEntry(h)) { items.push(tocEntry(h)); continue; }
    const label = `${shared}${h.text[shared.length]}…`;
    if (!groups.has(label)) { groups.set(label, []); items.push(label); }
    groups.get(label).push(h);
  }
  return items.map((item) => (!groups.has(item) ? item
    : tocGroup(item, groups.get(item), groups.get(item).length))).join('\n');
}

// ── page shell ──────────────────────────────────────────────────────────────
function pageShell(set, { name, title, body, toc, ogImage, ogImageAlt, description, source }) {
  const at = set.sequence.findIndex((p) => p.name === name);
  const step = (p, cls, label) => !p ? '' :
    `<a class="${cls}" href="${escapeHtml(p.name)}"><span class="pager-label">${label}</span>${escapeHtml(p.title)}</a>\n`;
  const pagerHtml = at < 0 || set.sequence.length < 2 ? '' :
    `<nav class="pager" aria-label="Previous and next page">\n`
    + step(set.sequence[at - 1], 'pager-prev', 'Previous')
    + step(set.sequence[at + 1], 'pager-next', 'Next')
    + `</nav>\n`;

  const url = set.siteUrl && `${set.siteUrl}/${name === 'index' ? '' : name}`;
  const meta = !url ? '' : [
    `<link rel="canonical" href="${escapeHtml(url)}">`,
    `<meta name="description" content="${escapeHtml(description)}">`,
    ...(set.hidden.has(name) ? [`<meta name="robots" content="noindex">`] : []),
    `<meta property="og:type" content="article">`,
    `<meta property="og:url" content="${escapeHtml(url)}">`,
    `<meta property="og:title" content="${escapeHtml(title)}">`,
    `<meta property="og:description" content="${escapeHtml(description)}">`,
    ...(ogImage ? [
      `<meta property="og:image" content="${escapeHtml(ogImage)}">`,
      `<meta property="og:image:width" content="1200">`,
      `<meta property="og:image:height" content="630">`,
      `<meta property="og:image:alt" content="${escapeHtml(ogImageAlt)}">`,
      `<meta name="twitter:card" content="summary_large_image">`,
    ] : []),
  ].join('\n') + '\n';

  // "On this page" is there twice and the stylesheet shows one: a closed
  // <details> under the title, or the same list in the right margin of a wide
  // window. One entry is no list.
  const entries = contentsList(toc);
  const hasToc = toc.length > 1;
  const tocInline = `<details class="toc">\n<summary>On this page</summary>\n<ul>\n${entries}\n</ul>\n</details>\n`;
  const tocSide = `<nav class="toc toc-side" aria-labelledby="toc-title">\n`
    + `<p class="nav-title" id="toc-title">On this page</p>\n<ul>\n${entries}\n</ul>\n</nav>\n`;
  // Cloudflare rewrites anything shaped like an email address in HTML, and
  // `billing@v0.2.0` is one to it. These comments switch that off for a region:
  // https://developers.cloudflare.com/waf/tools/scrape-shield/email-address-obfuscation/
  const afterTitle = body.includes('</h1>\n') ? body.indexOf('</h1>\n') + '</h1>\n'.length : -1;
  const article = '<!--email_off-->\n'
    + (!hasToc ? body : afterTitle === -1 ? tocInline + body
      : body.slice(0, afterTitle) + tocInline + body.slice(afterTitle))
    + '<!--/email_off-->\n';

  const entry = (p) => `<li><a href="${escapeHtml(pageHref(p.name))}"${p.name === name ? ' aria-current="page"' : ''}>${escapeHtml(p.title)}</a></li>`;
  const pageList = set.groups.map((g, i) => (g.label === null ? '<ul>\n'
    : `<p class="nav-group" id="group-${i + 1}">${escapeHtml(g.label)}</p>\n<ul aria-labelledby="group-${i + 1}">\n`)
    + g.pages.map(entry).join('\n') + '\n</ul>\n').join('');

  return `<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>${escapeHtml(title === set.title ? title : `${title} — ${set.title}`)}</title>
${meta}<link rel="alternate" type="text/markdown" href="${escapeHtml(name)}.md">
${headLinks(set.rootUrl, set.cssName)}
</head>
<body>
<a class="skip-link" href="#content">Skip to content</a>
<a class="skip-link" href="#pages">Skip to the list of pages</a>
${siteHeader({ root: set.rootUrl, repoRoot: set.repoRoot, here: `${set.section}/${name === 'index' ? '' : name}` })}
<div class="layout${hasToc ? ' has-toc' : ''}">
<main id="main">
<article id="content" tabindex="-1">
${article}</article>
${pagerHtml}</main>
${hasToc ? tocSide : ''}<nav class="chapters" id="pages" tabindex="-1" aria-labelledby="pages-title">
<p class="nav-title" id="pages-title"><a href="./"${name === 'index' ? ' aria-current="page"' : ''}>${escapeHtml(set.title)}</a></p>
${pageList}</nav>
</div>
${siteFooter({ stamp: set.stamp, about: set.section === 'blog' ? BUILT_FROM : undefined, sourceUrl: source && `${REPO}/${source}`, markdownHref: `${name}.md` })}
<div class="visually-hidden" role="status" id="page-status"></div>
</body>
</html>
`;
}

// The doc-set index: a real contents page listing every listed chapter by its own
// H1, in the page list's order and groups. It is SYNTHETIC — it has no source
// `.md` — so it is emitted rather than mapped from the source set, which also
// keeps every count that derives from `docs/guide/*.md` honest. It is written ONLY
// for a doc set with no `index.md` of its own (see the guard in `renderDocSet`).
function indexPage(set) {
  const { title, groups, siteUrl } = set;
  const description = set.description ?? title;
  const body = `<h1 id="contents">${escapeHtml(title)}</h1>\n`
    + (set.description ? `<p>${escapeHtml(description)}</p>\n` : '')
    + groups.map((g) => (g.label === null ? '' : `<h2>${escapeHtml(g.label)}</h2>\n`)
      + `<ul class="chapter-index">\n`
      + g.pages.map((p) => `<li><a href="${escapeHtml(p.name)}">${escapeHtml(p.title)}</a></li>`).join('\n')
      + '\n</ul>\n').join('');
  const markdown = `# ${title}\n`
    + (set.description ? `\n${description}\n` : '')
    + groups.map((g) => (g.label === null ? '' : `\n## ${g.label}\n`) + '\n'
      + g.pages.map((p) => `- [${p.title}](${siteUrl ? `${siteUrl}/` : ''}${p.name}.md)`).join('\n') + '\n').join('');
  return {
    outFile: 'index.html',
    markdown: markdown + markdownFooter(set, 'index'),
    html: pageShell(set, {
      name: 'index', title, body, toc: [], ogImage: set.ogImage, ogImageAlt: set.ogImageAlt, description,
      source: `tree/main/${relative(set.repoRoot, set.src).split(/[\\/]/).join(posix.sep)}`,
    }),
  };
}

// The pages written by hand, and what goes in place of their `<!-- site-… -->`
// comments. 404.html is served at any address, so links start at the root. The
// front page's footer does not repeat its introduction.
export const TEMPLATES = {
  'index.html': (repoRoot) => ({
    '<!-- site-head -->': headLinks('/'),
    '<!-- site-header -->': siteHeader({ root: '/', repoRoot, here: '' }),
    '<!-- site-footer -->': siteFooter({ stamp: buildStamp(repoRoot), about: 'This page was built from' }),
  }),
  '404.html': (repoRoot) => ({
    '<!-- site-head -->': headLinks('/', '/guide/guide.css'),
    '<!-- site-header -->': siteHeader({ root: '/', repoRoot }),
    '<!-- site-footer -->': siteFooter({ stamp: buildStamp(repoRoot), about: BUILT_FROM }),
  }),
  // The page is a search field, so its header has none.
  'search.html': (repoRoot) => ({
    '<!-- site-head -->': headLinks('/', '/guide/guide.css'),
    '<!-- site-header -->': siteHeader({ root: '/', repoRoot, search: false }),
    '<!-- site-footer -->': siteFooter({ stamp: buildStamp(repoRoot), about: BUILT_FROM }),
  }),
};

export function fillTemplate(html, name, repoRoot) {
  const parts = TEMPLATES[name]?.(repoRoot);
  if (!parts) throw new Error(`no template is called ${name}`);
  for (const [mark, text] of Object.entries(parts)) {
    if (html.split(mark).length !== 2) throw new Error(`the template must contain ${mark} once`);
    html = html.replace(mark, () => text);
  }
  return html;
}

// ── CLI ─────────────────────────────────────────────────────────────────────
if (process.argv[1] && resolve(process.argv[1]) === resolve(fileURLToPath(import.meta.url))) {
  try {
    const argv = process.argv.slice(2);
    if (argv[0] === '--fill') {
      if (argv.length !== 3) throw new Error('usage: --fill <template.html> <out.html>');
      writeFileSync(argv[2], fillTemplate(readFileSync(argv[1], 'utf8'), basename(argv[1]), resolve(HERE, '..')));
    } else {
      const opts = parseArgs(argv);
      const stamp = buildStamp(opts.repoRoot);
      if (!stamp) console.error('render_docs: not a git checkout, so the pages name no commit');
      const pages = renderDocSet({ ...opts, stamp });
      for (const p of pages) console.log(`  ${p.srcFile} -> ${p.outFile}  (${p.toc.length} TOC entries)`);
      console.log(`rendered ${pages.length} page(s) into ${opts.out}`);
    }
  } catch (err) {
    console.error(`render_docs: ${err.message}`);
    process.exit(1);
  }
}
