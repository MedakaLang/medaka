// guide_render_test.mjs — assertion gate for the docs render machine
// (playground/render_docs.mjs).
//
// Standalone and deterministic: it renders a doc set into a scratch directory and
// asserts the properties the site depends on. No network, no built ./medaka — it
// grades the renderer, not the compiler.
//
//   node playground/guide_render_test.mjs               # grades docs/guide
//   node playground/guide_render_test.mjs --src <dir>   # grades any doc set
//   node playground/guide_render_test.mjs --src docs/stdlib \
//        --exclude STDLIB.md,FP-STDLIB-DESIGN.md,P1-STDLIB-DESIGN.md \
//        --title 'The Medaka Standard Library'          # the stdlib reference
//   … --sibling guide=../guide --sibling-exclude guide=OUTLINE.md
//                                                      # the builder's sibling
//                                                      # pairs, graded by check 14
//
// `--exclude`/`--title` exist because the properties below are doc-set-agnostic
// but the ARGUMENTS are not: the guide drops OUTLINE.md, the stdlib reference
// drops three hand-written design notes (build_stdlib_docs.sh). Grading a doc
// set under different arguments than its builder passes would grade a corpus
// nobody ships.
//
// Exit 0 = all assertions passed. Exit 1 = at least one failed (each printed).
//
// What it proves
//   1. every non-excluded source `.md` produced exactly one `.html` page
//   2. NO relative `.md` href survives into the rendered HTML but the page's link
//      to its own Markdown copy — cross-chapter links name the page
//   3. every internal `href="X"` names a page that was actually emitted, without
//      the `.html` that the host would redirect
//   4. every heading carries a stable, unique `id`, and every TOC entry points at
//      one that exists on that page
//   5. every page is non-empty (a blanked chapter is a failure, not a pass)
//   6. every fenced block became a `.codeblock` with a KNOWN `data-lang` and a
//      recoverable non-empty `data-source` — one per fence in the source
//   7. an unknown fence label is REFUSED, not silently rendered as prose
//   8. every `kind-medaka` codeblock that is a whole program carries a footer with
//      EXACTLY ONE of the `pg-run` / `pg-not-runnable` classes, a fragment (a
//      `medaka-nocheck` block, or one with no `main`) has none, and the split
//      equals `classifyRunnable` recomputed independently over each block's
//      recovered `data-source` (§7.4's ▶-button promise, asserted at PR time)
//   9. every internal `href="X#frag"` resolves to a real heading id on the
//      TARGET page X — not merely to an emitted page, and not merely to the
//      citing page's own TOC (check 4)
//  10. syntax highlighting is LOSSLESS — stripping the `<span class="tok-...">`
//      wrappers from any rendered `<code>` body reproduces that block's
//      `data-source` exactly, and only `kind-medaka` bodies carry spans at all
//  11. a DOCTEST fence (one `medaka doc` introduced with its own marker line)
//      carries NO runnability footer at all, and every doctest fence in the
//      source produced exactly one such block — derived here from the source
//      Markdown independently of how render_docs.mjs decides it
//  13. that suppression is keyed on the FENCE, not on the doc set: a synthetic
//      third doc set holding a runnable program, a `medaka-nocheck` fragment
//      and a doctest gets ▶ / no footer / no footer respectively
//  12. the doc set's OWN `index.md`, where it has one, IS the emitted
//      `index.html` — byte for byte, not overwritten by the synthetic
//      chapter-list index; where it has none, the synthetic index is present
//  14. every link into a `--sibling` doc set names a page that set renders
//      (a source `.md` exists and is not in its `--sibling-exclude` list), and
//      on a synthetic pair of doc sets an existing page is rewritten to its
//      address while a missing page, an excluded page and an undeclared
//      directory are left for the repository rule
//  15. the page list's groups, its hidden pages, --page and --route
//  16. page structure, on a synthetic page (site_check.mjs `pageFaults`, which
//      site_check.mjs runs over every real page), with a fault planted for each
//  17. which blocks are tab stops and which get copy buttons, and under what name
//  18. the Markdown copy beside each page
//  19. every colour of theme.css, by arithmetic, on each background it is put on,
//      the editor's included; and no other file of the site's look names a colour
//  20. docs.js: a stored theme, storage switched off, a refused copy, scrolling
//  21. index.html and 404.html with the shared parts filled in

import { readdirSync, readFileSync, mkdtempSync, rmSync, writeFileSync, mkdirSync, existsSync } from 'node:fs';
import { join, resolve, dirname, basename } from 'node:path';
import { tmpdir } from 'node:os';
import { fileURLToPath } from 'node:url';

import { contentsList, wrapLines, renderDocSet, classifyRunnable, decodeEntities, fillTemplate, shippedModules, TEMPLATES } from './render_docs.mjs';
import { frontPageFaults, pageFaults } from './site_check.mjs';
import { THEME_INIT, siteNav } from './site_shell.mjs';
import { THEME_KEY, applyTheme, copyBlock, savedTheme, setScrollable, titleEmbeds, isSearchKey, currentIndex } from './docs.js';

const HERE = dirname(fileURLToPath(import.meta.url));
const REPO_ROOT = resolve(HERE, '..');

const KNOWN_LANGS = new Set(['medaka', 'medaka-expect', 'medaka-project', 'medaka-nocheck', 'toml', 'sh', 'text', 'python', 'plain']);

let failures = 0;
const check = (ok, what) => {
  if (!ok) { failures++; console.error(`FAIL  ${what}`); }
};
const note = (what) => console.log(`ok    ${what}`);

// ── arguments ───────────────────────────────────────────────────────────────
let src = join(REPO_ROOT, 'docs', 'guide');
// Optional, and NOT what CI passes (test/diff_compiler_guide_render.sh runs this
// gate with --src only, so it needs no built playground/dist). It is threaded
// anyway so that check 8 grades the SAME rule the render applied under either
// invocation: whatever `shipped` the render saw, the recomputation sees too —
// including `null`, which skips conjunct 4 on both sides rather than on one.
let distDir = null;
let exclude = ['OUTLINE.md'];
let title = 'The Medaka Guide';
// `--sibling name=href`, repeatable, exactly as the builders pass it to
// render_docs.mjs: a link into a sibling doc set is rewritten to that set's
// rendered page instead of the repository. Check 14 grades the rewrite.
const siblings = [];
const routes = [];
const extraPages = [];
// The builder's --no-run-links: no block carries a runnability footer.
let runLinks = true;
for (let i = 2; i < process.argv.length; i++) {
  if (process.argv[i] === '--src') src = resolve(process.argv[++i]);
  else if (process.argv[i] === '--dist') distDir = resolve(process.argv[++i]);
  else if (process.argv[i] === '--exclude') exclude = process.argv[++i].split(',').map((s) => s.trim()).filter(Boolean);
  else if (process.argv[i] === '--title') title = process.argv[++i];
  else if (process.argv[i] === '--sibling') {
    const v = process.argv[++i];
    const eq = v.indexOf('=');
    if (eq <= 0 || eq === v.length - 1) { console.error(`--sibling needs name=href, got: ${v}`); process.exit(2); }
    siblings.push({ name: v.slice(0, eq), href: v.slice(eq + 1).replace(/\/+$/, ''), exclude: [] });
  }
  else if (process.argv[i] === '--route' || process.argv[i] === '--page') {
    const [a, b] = process.argv[i + 1].split('=');
    if (process.argv[i] === '--route') routes.push({ path: a, href: b });
    else extraPages.push({ name: a, path: b });
    i++;
  }
  else if (process.argv[i] === '--no-run-links') runLinks = false;
  else if (process.argv[i] === '--sibling-exclude') {
    const v = process.argv[++i];
    const eq = v.indexOf('=');
    const sib = eq > 0 ? siblings.find((s) => s.name === v.slice(0, eq)) : null;
    if (!sib) { console.error(`--sibling-exclude needs name=a,b naming an earlier --sibling, got: ${v}`); process.exit(2); }
    sib.exclude.push(...v.slice(eq + 1).split(',').map((s) => s.trim()).filter(Boolean));
  }
  else { console.error(`unknown argument: ${process.argv[i]}`); process.exit(2); }
}

// ── doctest fences, re-derived from the SOURCE Markdown ─────────────────────
// Check 11's independent half. `medaka doc` puts this exact line on its own,
// immediately above every doctest fence it publishes (`renderDocSegment
// (ExampleSeg ls)`, compiler/tools/doc.mdk). render_docs.mjs reads the same
// signal off marked's token stream; this reads it off the raw lines instead, so
// the two derivations can disagree and a disagreement is a failure — which is
// the point. Returns the ordered list of doctest fence BODIES, joined exactly as
// marked hands a `code` token's `text` (newline-joined, no trailing newline).
function doctestFenceBodies(markdown) {
  const lines = markdown.split('\n');
  const bodies = [];
  for (let i = 0; i < lines.length; i++) {
    const open = lines[i].match(/^```(\S*)\s*$/);
    if (!open) continue;
    const body = [];
    let j = i + 1;
    for (; j < lines.length && !/^```\s*$/.test(lines[j]); j++) body.push(lines[j]);
    // A doctest is a `medaka` fence opening on the `> expr` prompt — the shape
    // `medaka doc` gives every example and no program can have.
    if (open[1] === 'medaka' && /^> /.test(body[0] ?? '')) bodies.push(body.join('\n'));
    i = j;
  }
  return bodies;
}

const refuses = (run, pattern) => {
  try { run(); return false; } catch (err) { return pattern.test(err.message); }
};

// ── 15. page list, --page, --route ──────────────────────────────────────────
function pageListAndRoutes(dir) {
  const set = join(dir, 'docs', 'set');
  mkdirSync(set, { recursive: true });
  mkdirSync(join(dir, 'elsewhere'));
  const write = (path, text) => writeFileSync(join(dir, path), text);
  write('docs/set/a.md', '# A\n\nSee [spec](../../elsewhere/SPEC.md#cut--here) and [other](../../elsewhere/OTHER.md).\n');
  write('docs/set/b.md', '# B\n\nText.\n');
  write('docs/set/c.md', '# C\n\nText.\n');
  write('docs/set/inner.md', '# Inner\n\nText.\n');
  write('elsewhere/SPEC.md', '# Spec\n\n## Cut — here\n\nSee [a](../docs/set/a.md) and [next door](OTHER.md), [line 3](OTHER.md#L3).\n');
  write('elsewhere/OTHER.md', '# Other\n');
  const base = { src: set, out: join(dir, 'out'), title: 'Set', repoUrl: 'https://repo', repoRoot: dir,
    siteUrl: 'https://example.com/set', runLinks: false };
  renderDocSet({ ...base,
    sidebarGroups: [{ label: 'First', names: ['c', 'not-written-yet'] }, { label: 'Empty', names: ['nor-this'] }, { label: 'Rest', names: ['*'] }],
    sidebarHide: ['inner'], extraPages: [{ name: 'spec', path: 'elsewhere/SPEC.md' }] });
  const read = (f) => readFileSync(join(dir, 'out', f), 'utf8');
  const a = read('a.html');
  const listed = [...a.match(/<nav class="chapters"[\s\S]*?<\/nav>/)[0].matchAll(/nav-group"[^>]*>([^<]*)|<li><a href="([^"]*)"/g)].map((m) => m[1] ?? m[2]);
  check(listed.join(' ') === 'First c Rest a b spec', `page list: groups in order, \`*\` for the rest, hidden and unwritten pages absent (got ${listed.join(' ')})`);
  check(/pager-prev" href="c"/.test(a) && /pager-next" href="b"/.test(a), 'page list: previous and next follow it');
  check(existsSync(join(dir, 'out', 'inner.html')) && /content="noindex"/.test(read('inner.html')) && !/class="pager"/.test(read('inner.html')),
    'a hidden page is rendered, marked noindex, and has no previous or next');
  check(!/content="noindex"/.test(a), 'a listed page is not marked noindex');
  check(read('index.html').includes('<h2>First</h2>') && !read('index.html').includes('inner'), 'the synthetic index shows the same groups');
  check(a.includes('href="spec#cut-here"'), '--page: a link to the file goes to its page, with a GitHub-style #a--b anchor made ours');
  check(read('spec.html').includes('id="cut-here"'), '--page: and that anchor is there');
  check(a.includes('href="https://repo/elsewhere/OTHER.md"'), 'a file no set renders goes to the repository');
  renderDocSet({ ...base, out: join(dir, 'out3'), siteUrl: 'https://example.com/blog', repoUrl: 'https://repo/blob/main',
    extraPages: [{ name: 'spec', path: 'elsewhere/SPEC.md' }], stamp: { version: '9.9', commit: 'c0ffee', date: '2026-01-02' } });
  const pinned = readFileSync(join(dir, 'out3', 'spec.html'), 'utf8');
  check(pinned.includes('href="https://repo/blob/c0ffee/elsewhere/OTHER.md#L3"') && pinned.includes('href="https://repo/blob/main/elsewhere/OTHER.md"'),
    'a repository link with a line number names the commit the site was built from, and any other names main');
  check(readFileSync(join(dir, 'out3', 'spec.md'), 'utf8').includes('https://repo/blob/c0ffee/elsewhere/OTHER.md#L3'), 'the Markdown copy pins it too');
  check(pinned.includes('Site built from version 9.9') && !pinned.includes('This page describes'), 'a blog post is not said to describe the version of the build');
  check(read('spec.html').includes('href="a"') && read('spec.html').includes('href="https://repo/elsewhere/OTHER.md"'),
    '--page: links in the page are read from where its source is');
  check(/<a href="https:\/\/github\.com\/MedakaLang\/medaka\/blob\/main\/elsewhere\/SPEC\.md">View source/.test(read('spec.html')),
    '--page: the source link names the file it was rendered from');
  renderDocSet({ ...base, out: join(dir, 'out2'), routes: [{ path: 'elsewhere/SPEC.md', href: '../ref/spec' }] });
  check(readFileSync(join(dir, 'out2', 'a.html'), 'utf8').includes('href="../ref/spec#cut-here"'), '--route: a link to the file goes to the other set\'s page');
  check(refuses(() => renderDocSet({ ...base, sidebarGroups: [{ label: 'One', names: ['a'] }] }), /no --sidebar-group lists/),
    'a page that no group lists is refused, not dropped');
  check(refuses(() => renderDocSet({ ...base, sidebarHide: ['gone'] }), /not a page of this set/), 'hiding a page that is not there is refused');
  note('page list groups, hidden pages, --page and --route behave as documented');
}

// ── 16, 17, 18. one page with everything on it ──────────────────────────────
function pageStructure(dir) {
  const set = join(dir, 'set');
  mkdirSync(set, { recursive: true });
  const wide = `long = "${'x'.repeat(80)}"`;
  writeFileSync(join(set, 'p.md'), [
    '# The `p` page', '<!-- description: A page. -->', 'Mail ada@example.com. See [q](q.md#part) and `[not](a.md)`.',
    '## One `thing`', '```medaka', 'banner : String', 'banner = "hi"', 'main = println banner', '```',
    '```medaka-expect', 'hi', '```', '```medaka', wide, '```', '```medaka', 'main = println 1', '```', '```toml', 'name = "x"', '```',
    '```sh', 'medaka run x.mdk', '```', '```', 'banner : String', '```', '```medaka', '> f 1', '2', '```',
    '## Two', '| a | b |', '|---|---|', '| 1 | 2 |', ''].join('\n'));
  writeFileSync(join(set, 'q.md'), '# Q\n\n## Part\n\nText.\n\n```\n[raw](q.md)\n```\n\n## Another\n');
  const out = join(dir, 'out');
  const stamp = { version: '9.9', commit: 'a'.repeat(40), date: '2026-01-02' };
  renderDocSet({ src: set, out, title: 'Set', repoUrl: 'https://repo', repoRoot: REPO_ROOT, siteUrl: 'https://example.com/guide', stamp });
  const html = readFileSync(join(out, 'p.html'), 'utf8');
  const nav = siteNav(REPO_ROOT).map((i) => i.label);

  const clean = pageFaults(html, nav);
  check(clean.length === 0, `structure: a rendered page has no fault (${clean.join('; ')})`);
  // Each fault planted once: a check that cannot fail proves nothing.
  const plant = (from, to, want) => {
    const broken = html.replace(from, to);
    check(broken !== html && pageFaults(broken, nav).some((f) => f.includes(want)), `structure: a page broken by ${from} is reported ("${want}")`);
  };
  plant('<h1 ', '<p>Contents</p><h1 ', 'does not open on its title');
  plant('<article ', `${'<a href="x">x</a>'.repeat(30)}<article `, 'tab stops before the article');
  plant('href="#content"', 'href="#main"', 'does not land on the article');
  plant('id="one-thing">', 'id="one-thing"><a class="anchor" aria-label="Permalink">#</a>', 'has a link in its name');
  plant('aria-label="Link to section Two"', 'aria-label="Permalink"', 'permalink named');
  plant('<p class="codeblock-caption">Output</p>', '', 'caption');
  plant(/ tabindex="0" role="region" aria-label="[^"]*"/, '', 'scrolling region');
  plant('<!--email_off-->', '', 'ada@example.com');
  plant('rel="canonical"', 'rel="other"', 'canonical');
  plant('rel="icon"', 'rel="other"', 'icon');
  plant('type="text/markdown"', 'type="x"', 'Markdown copy');
  plant('<li><a href="../blog/">Blog</a></li>', '', 'site navigation');
  plant('<label class="visually-hidden" for="site-search">', '<label class="visually-hidden" for="site">', 'labelled search form');
  plant('</article>', '<iframe src="x"></iframe></article>', 'iframe with no title');
  plant(THEME_INIT, '', 'theme before its stylesheets');
  check(html.includes('id="one-thing">One <code>thing</code></h2><a class="anchor" href="#one-thing" aria-label="Link to section One thing">'),
    'structure: the permalink follows the heading and names it');
  check(html.includes('<details class="toc">') && html.indexOf('<details class="toc">') > html.indexOf('</h1>'),
    'structure: "On this page" is a closed <details> after the title');
  check(html.includes('version 9.9 at commit') && html.includes(`/commit/${stamp.commit}`) && html.includes('<time datetime="2026-01-02">January 2, 2026</time>'),
    'structure: the footer names the version, the commit and its date');
  check(/guide\/" aria-current="true"/.test(html) && /<a href="p" aria-current="page"/.test(html), 'structure: the page marks its section and itself as current');
  note('page structure: a rendered page is clean, and each planted fault is reported');

  // A catalog page, such as the diagnostic codes, has too many headings to list flat.
  const heading = (text, depth = 2) => ({ id: text.toLowerCase(), depth, text });
  const codes = [heading('How to read a code'), ...['Names', 'Types'].flatMap((g) => [heading(g),
    ...Array.from({ length: 100 }, (_, i) => heading(`${g[0]}-CODE-${i}`, 3))])];
  const list = contentsList(codes);
  const flat = list.replace(/<details[\s\S]*?<\/details>/g, '<details>');
  check((list.match(/<a /g) ?? []).length === 203 && (flat.match(/<a /g) ?? []).length === 1 && (flat.match(/<details>/g) ?? []).length === 2,
    'contents: 200 codes are in closed groups by their heading, and a heading without codes stays outside them');
  check(/<summary>Names: 100<\/summary>\n<ul>\n<li class="toc-h2"><a href="#names">/.test(list), 'contents: a group has the name of its heading, how many codes it has, and a link to it');
  const rules = contentsList(Array.from({ length: 60 }, (_, i) => heading(`rule-${'abc'[i % 3]}x-${i}`)));
  check((rules.match(/<details/g) ?? []).length === 3 && rules.includes('<summary>rule-a…: 20</summary>'), 'contents: other names are grouped by the first letter that differs');
  check(!contentsList(codes.slice(0, 30)).includes('<details'), 'contents: a page of ordinary length is listed flat');
  note('contents: a catalog page lists its headings in closed groups');

  const blocks = [...html.matchAll(/<div class="codeblock kind-(\w+)"[^>]*?(?: data-copy="([^"]*)")?>(?:<p[^>]*>Output<\/p>)?<pre([^>]*)>/g)];
  const copies = blocks.map(([, kind, name]) => `${kind}:${name ?? '-'}`).join(' ');
  check(copies === 'medaka:banner output:- medaka:long medaka:One thing toml:One thing (2) shell:One thing (3) plain:- medaka:-',
    `copy buttons: programs, manifests and commands, each with its own name; not output, signatures or doctests (got ${copies})`);
  const stops = blocks.map(([, , , attrs]) => (/tabindex="0"/.test(attrs) ? 1 : 0)).join('');
  check(stops === '00100000', `tab stops: only the block with a line too long for a narrow window (got ${stops})`);
  check(blocks.every(([, , , attrs]) => /data-scroll-label="[^"]+"/.test(attrs)), 'tab stops: docs.js can measure every block');
  note('code blocks: tab stops and copy names are as documented');

  const md = readFileSync(join(out, 'p.md'), 'utf8');
  check(md.startsWith('# The `p` page\n') && md.includes('[q](https://example.com/guide/q.md#part)'), 'Markdown copy: its links go to the other pages\' copies');
  check(md.includes('`[not](a.md)`') && readFileSync(join(out, 'q.md'), 'utf8').includes('\n[raw](q.md)\n'), 'Markdown copy: code is left as it is');
  check(!md.includes('<!--') && md.includes('banner = "hi"') && md.includes(`commit ${stamp.commit}, 2026-01-02`), 'Markdown copy: no authoring comments, and it names its commit');
  check(readFileSync(join(out, 'index.md'), 'utf8').includes('- [Q](https://example.com/guide/q.md)'), 'Markdown copy: the synthetic index has one');
  check(html.includes('<link rel="alternate" type="text/markdown" href="p.md">'), 'Markdown copy: the page names it');
  note('Markdown copies resolve their links and leave code alone');
}

// ── 19. contrast, by arithmetic over theme.css ──────────────────────────────
function themeContrast() {
  const noComments = (text) => text.replace(/\/\*[\s\S]*?\*\//g, '');
  const css = noComments(readFileSync(join(HERE, 'theme.css'), 'utf8'));
  const colours = new Map([...css.matchAll(/--([\w-]+):\s*light-dark\((#[0-9a-f]{6}),\s*(#[0-9a-f]{6})\)/gi)].map((m) => [m[1], [m[2], m[3]]]));
  check([...css.matchAll(/light-dark\(/g)].length === colours.size, 'theme: every light-dark() is a pair of #rrggbb colours');
  const luminance = (hex) => [1, 3, 5].map((i) => parseInt(hex.slice(i, i + 2), 16) / 255)
    .map((c) => (c <= 0.04045 ? c / 12.92 : ((c + 0.055) / 1.055) ** 2.4))
    .reduce((sum, c, i) => sum + c * [0.2126, 0.7152, 0.0722][i], 0);
  const contrast = (a, b) => { const [hi, lo] = [luminance(a), luminance(b)].sort((x, y) => y - x); return (hi + 0.05) / (lo + 0.05); };
  let pairs = 0;
  let lowest = Infinity;
  const need = (fg, bgs, min) => {
    for (const bg of bgs) ['light', 'dark'].forEach((theme, i) => {
      if (!colours.has(fg) || !colours.has(bg)) return check(false, `theme: --${fg} on --${bg}: no such colour`);
      const ratio = contrast(colours.get(fg)[i], colours.get(bg)[i]);
      pairs++;
      if (min === 4.5) lowest = Math.min(lowest, ratio);
      check(ratio >= min, `theme ${theme}: --${fg} on --${bg} is ${ratio.toFixed(2)}:1, needs ${min}:1`);
    });
  };
  const surfaces = ['bg', 'panel', 'panel-2', 'code-bg'];
  // `--ink` is also the colour of code no token class covers.
  const code = ['ink', ...[...colours.keys()].filter((n) => n.startsWith('tok-'))];
  const editor = ['code-bg', 'code-active', 'code-match', 'selection'];
  for (const fg of code) need(fg, editor, 4.5);
  for (const fg of ['ink', 'muted', 'faint', 'accent', 'accent-bright', 'ok', 'warn', 'err']) need(fg, surfaces, 4.5);
  need('accent', ['selection'], 4.5);
  need('muted', ['code-active', 'selection'], 4.5);   // its line number; a completion's type
  need('on-accent', ['accent-deep', 'accent-bright'], 4.5);
  for (const fg of ['control-line', 'accent']) need(fg, surfaces, 3);
  // The squiggle under a problem and the outline of a bracket, where a line is current or selected.
  for (const fg of ['warn', 'err', 'accent']) need(fg, editor, 3);

  // A class the highlighter emits and the page does not colour shows as plain text.
  const sheet = readFileSync(join(HERE, 'docs.css'), 'utf8');
  const classes = [...readFileSync(join(HERE, 'highlight_medaka.mjs'), 'utf8').match(/TOKEN_CLASSES = new Set\(\[([\s\S]*?)\]\)/)[1].matchAll(/'(\w+)'/g)].map((m) => m[1]);
  check(classes.length > 10, `theme: read ${classes.length} token classes out of highlight_medaka.mjs`);
  for (const c of classes) check(colours.has(`tok-${c}`) && sheet.includes(`.tok-${c} {`), `theme: token class ${c} has a colour and a rule`);
  // The editor gives each class of its table the colour of that name.
  const lang = readFileSync(join(HERE, 'medaka_lang.js'), 'utf8');
  const table = [...lang.match(/const tokenTable = \{([\s\S]*?)\n\};/)[1].matchAll(/^  (\w+):/gm)].map((m) => m[1]);
  check(table.slice().sort().join() === classes.slice().sort().join() && lang.includes('color: `var(--tok-${name})`'),
    `theme: the editor colours the same token classes from theme.css (it has ${table.join(', ')})`);

  check(/pre code \{ font-size: inherit; \}/.test(sheet), 'styles: code in a block is not made smaller twice');
  for (const rule of [/@media \(forced-colors: active\)/, /@media print/, /overflow-wrap: anywhere/, /\.anchor:focus \{ opacity: 1; \}/]) {
    check(rule.test(sheet), `styles: docs.css has ${rule.source}`);
  }
  const front = readFileSync(join(HERE, 'index.html'), 'utf8');
  const looks = {
    'docs.css': sheet, 'site.css': readFileSync(join(HERE, 'site.css'), 'utf8'),
    'index.html': front.match(/<style>([\s\S]*?)<\/style>/)[1],
    'editor.js': readFileSync(join(HERE, 'editor.js'), 'utf8'), 'medaka_lang.js': lang,
  };
  for (const [name, text] of Object.entries(looks)) {
    const own = noComments(text).match(/:[^;{}\n]*?(#[0-9a-f]{3,8}\b|%23[0-9a-f]{3,6}|\b(?:rgb|hsl)a?\()/i);
    check(!own, `styles: ${name} names a colour of its own, ${own?.[1]}`);
    for (const [, used] of text.matchAll(/var\(--([\w-]+)\)/g)) {
      check(colours.has(used) || ['mono', 'ui'].includes(used), `styles: ${name} uses --${used}, which theme.css does not have`);
    }
  }
  note(`theme: ${pairs} colour pairs meet their minimum; the lowest for text is ${lowest.toFixed(2)}:1`);
}

// ── 20. docs.js, with the few parts of a document its functions touch ───────
async function pageScript() {
  const store = (value) => () => ({ getItem: (k) => (k === THEME_KEY ? value : null) });
  check(savedTheme(store('dark')) === 'dark' && savedTheme(store('light')) === 'light', 'docs.js: a stored theme is read back');
  check(savedTheme(store('plaid')) === 'system' && savedTheme(store(null)) === 'system', 'docs.js: anything else is the system theme');
  check(savedTheme(() => { throw new Error('denied'); }) === 'system', 'docs.js: with storage switched off, the system theme');
  check(THEME_INIT.includes(`'${THEME_KEY}'`), 'the start-up script reads the key docs.js writes');
  for (const [value, want] of [['light', 'light'], ['plaid', undefined]]) {
    const document = { documentElement: { dataset: {} } };
    new Function('localStorage', 'document', THEME_INIT)(store(value)(), document);
    check(document.documentElement.dataset.theme === want, `the start-up script: stored "${value}" gives ${want}`);
  }
  const root = { dataset: { theme: 'dark' } };
  applyTheme(root, 'light');
  check(root.dataset.theme === 'light', 'docs.js: a chosen theme is set on the root');
  applyTheme(root, 'system');
  check(!('theme' in root.dataset), 'docs.js: the system theme leaves nothing on the root');

  const block = { querySelector: () => ({ textContent: 'main = 1' }) };
  let text = null;
  check(await copyBlock(block, { writeText: async (t) => { text = t; } }) === true && text === 'main = 1', 'docs.js: copying takes the block\'s text');
  check(await copyBlock(block, { writeText: async () => { throw new Error('denied'); } }) === false
    && await copyBlock(block, undefined) === false, 'docs.js: a refused or absent clipboard is reported, not thrown');

  const element = (dataset = {}) => {
    const attrs = new Map();
    return { dataset, attrs, setAttribute: (k, v) => attrs.set(k, v), removeAttribute: (k) => attrs.delete(k) };
  };
  const pre = element({ scrollRole: 'group', scrollLabel: 'Code: f' });
  setScrollable(pre, true);
  check(pre.attrs.get('tabindex') === '0' && pre.attrs.get('aria-label') === 'Code: f', 'docs.js: a block that scrolls is a named tab stop');
  setScrollable(pre, false);
  check(pre.attrs.size === 0, 'docs.js: a block that fits is not');
  const frame = element();
  titleEmbeds({ querySelectorAll: (q) => (q === 'iframe:not([title])' ? [frame] : []) });
  check(frame.attrs.get('title')?.length > 0, 'docs.js: an embed\'s iframe is given a title');
  note('docs.js: theme, copy, scrolling and embeds behave as documented');
}

// ── 21. the pages written by hand ───────────────────────────────────────────
function templates() {
  const filled = (name, html) => fillTemplate(html ?? readFileSync(join(HERE, name), 'utf8'), name, REPO_ROOT);
  const nav = siteNav(REPO_ROOT).map((i) => i.label);
  for (const name of Object.keys(TEMPLATES)) {
    const html = filled(name);
    check(!html.includes('<!-- site-') && html.includes('<header class="site-nav">') && html.includes('href="/site.css"'),
      `templates: ${name} is given the shared header and stylesheets`);
    check(refuses(() => filled(name, html), /must contain/), `templates: ${name} without its comments is refused`);
  }
  check(refuses(() => filled('other.html', ''), /no template/), 'templates: an unknown page is refused');
  const html = filled('index.html');
  const clean = frontPageFaults(html, nav);
  check(clean.length === 0, `templates: the front page has no fault (${clean.join('; ')})`);
  const plant = (from, to, want) => {
    const broken = html.replace(from, to);
    check(broken !== html && frontPageFaults(broken, nav).some((f) => f.includes(want)), `templates: a front page broken by ${from} is reported ("${want}")`);
  };
  plant('<!-- Filled by', '<!-- site-footer --><!-- Filled by', 'was not filled in');
  plant(THEME_INIT, '', 'theme before its stylesheets');
  plant('<h1>', '<h2>', 'exactly one h1');
  plant('href="#editor"', 'href="#gone"', 'skip link');
  plant('<li><a href="/blog/">Blog</a></li>', '', 'site navigation');
  plant('<label class="visually-hidden" for="site-search">', '<label class="visually-hidden" for="site">', 'labelled search form');
  plant('<script type="importmap">', '<script type="module" src="x"></script><script type="importmap">', 'import map');
  plant(/\/commit\/[0-9a-f]{40}/, '/commit/', 'commit');
  note('index.html and 404.html take the shared header, and each fault planted in the front page is reported');
}

const scratch = mkdtempSync(join(tmpdir(), 'guide-render-'));
try {
  // ── 1. render ─────────────────────────────────────────────────────────────
  const out = join(scratch, 'out');
  let pages;
  try {
    pages = renderDocSet({
      src, out, exclude, title, siblings, routes, extraPages, runLinks,
      repoUrl: 'https://github.com/MedakaLang/medaka/blob/main',
      // Derived from --src rather than pinned to this checkout, so pointing the
      // gate at a scratch COPY of a doc set (the red-before-green demonstration)
      // still resolves that copy's out-of-set `../…` links the same way.
      repoRoot: resolve(src, '..', '..'),
      distDir,
    });
  } catch (err) {
    console.error(`FAIL  render threw: ${err.message}`);
    process.exit(1);
  }

  const sources = [...readdirSync(src).filter((f) => f.endsWith('.md') && !exclude.includes(f)).sort(),
    ...extraPages.map((p) => `${p.name}.md`)];
  check(pages.length === sources.length,
    `page count ${pages.length} == source count ${sources.length}`);
  const emitted = new Set(readdirSync(out).filter((f) => f.endsWith('.html')));
  for (const s of sources) {
    check(emitted.has(s.replace(/\.md$/, '.html')), `emitted a page for ${s}`);
  }
  note(`rendered ${pages.length} page(s) from ${basename(src)}/`);

  // ── 2..6. per-page properties ─────────────────────────────────────────────
  let totalLinksRewritten = 0;
  let totalCodeblocks = 0;
  let totalRunnable = 0;
  let totalNotRunnable = 0;
  let totalDoctests = 0;
  // Check 9 needs EVERY page's heading ids before it can grade ANY page's
  // outbound fragments, so the two are collected here and validated in a second
  // pass below — the same shape as `emitted`, one entry per rendered page.
  const idsByPage = new Map();
  const fragmentRefs = [];

  // The shipped-module set the render just used. Recomputing `classifyRunnable`
  // against a DIFFERENTLY-derived set would grade the render against a rule it
  // was never given, so it is derived once, from the same input, by the same
  // exported helper the renderer itself calls.
  const shipped = shippedModules(distDir);
  let totalHighlighted = 0;
  let spanCount = 0;

  // One `.codeblock` div, opening attributes through the closing `</div>`. The
  // trailing group is the FOOTER: empty for every non-`medaka` kind, and the
  // `codeblock-actions` div for `kind-medaka`. The non-greedy tail stops at the
  // first `</div>\n`, which is the block's own closer — the footer's inner
  // `</div>` is followed by `</div>`, not by a newline.
  // Group 5 is the `<code>` BODY, which since F-guide-syntax-highlight is no
  // longer plain-escaped text but token `<span>`s (playground/highlight_medaka.mjs).
  // Check 10 grades it against group 4 (`data-source`); the footer is now group 6.
  const BLOCK_RE = /<div class="codeblock kind-([a-z]+)" data-lang="([^"]*)" data-fence="([^"]*)" data-source="([\s\S]*?)"(?: data-copy="[^"]*")?>(?:<p class="codeblock-caption[^"]*">[^<]*<\/p>)?<pre[^>]*><code[^>]*>([\s\S]*?)<\/code><\/pre>([\s\S]*?)<\/div>\n/g;

  for (const page of pages) {
    const html = readFileSync(join(out, page.outFile), 'utf8');
    const where = page.outFile;

    // 2. no relative .md href survived. (Absolute repository URLs legitimately
    // end in .md — those are OUT of the doc set and are not rewrites.)
    const relMd = [...html.matchAll(/href="([^"]*\.md[^"]*)"/g)]
      .map((m) => m[1]).filter((h) => !/^[a-z][a-z0-9+.-]*:/i.test(h) && h !== `${page.name}.md`);
    check(relMd.length === 0, `${where}: no relative .md href survives (found ${relMd.join(', ')})`);

    // 3. every href within the doc set (no leading "../" — those deliberately
    //    leave it, and site_check.mjs follows them) names a page that was actually
    //    emitted, and not by its `.html` address.
    for (const m of html.matchAll(/<a\b[^>]*?\shref="([^":#]+)(#[^"]*)?"/g)) {
      if (m[1].startsWith('../') || m[1].endsWith('.md')) continue;
      const target = m[1] === './' ? 'index.html' : `${m[1]}.html`;
      check(emitted.has(target), `${where}: internal link ${m[1]} names an emitted page`);
      if (m[2]) fragmentRefs.push({ from: where, target, frag: m[2].slice(1) });
      totalLinksRewritten++;
    }
    // Same-page fragments (`href="#id"`) are graded by the same map, against
    // this page's own id set — check 4 only covers the generated TOC, so an
    // author's hand-written `[see below](#typo)` was invisible until now.
    for (const m of html.matchAll(/href="#([^"]+)"/g)) {
      fragmentRefs.push({ from: where, target: where, frag: m[1] });
    }

    // 4. heading ids unique; every TOC target exists.
    const ids = [...html.matchAll(/<h[1-6] id="([^"]+)"/g)].map((m) => m[1]);
    check(new Set(ids).size === ids.length, `${where}: heading ids are unique`);
    check(ids.length > 0, `${where}: has at least one anchored heading`);
    const idSet = new Set(ids);
    idSet.add('content').add('pages');   // the skip links' targets on every page
    idsByPage.set(where, idSet);
    for (const entry of page.toc) {
      check(idSet.has(entry.id), `${where}: TOC entry #${entry.id} resolves to a heading`);
    }
    check(html.includes('class="toc"') === page.toc.length > 1,
      `${where}: "On this page" is there when it has more than one entry (${page.toc.length})`);

    // 5. non-empty page.
    const article = html.match(/<article[^>]*>([\s\S]*)<\/article>/)?.[1] ?? '';
    const text = article.replace(/<[^>]*>/g, '').replace(/\s+/g, ' ').trim();
    check(text.length > 400, `${where}: article body is substantive (${text.length} chars)`);

    // 6. one .codeblock per source fence, each with a known lang and a
    //    recoverable source. Counted over LABELLED fence openers, which are
    //    unambiguous: an opener carries an info string, a closer never does.
    //    (A leading `> ` allows for fences nested in a blockquote; unlabelled
    //    fences and 4-space-indented blocks also become codeblocks, hence `>=`
    //    on the total.)
    const extra = extraPages.find((p) => p.name === page.name);
    const md = readFileSync(extra ? resolve(src, '..', '..', extra.path) : join(src, page.srcFile), 'utf8');
    const labelledOpens = (md.match(/^\s*(> )?```[A-Za-z]/gm) ?? []).length;
    const blocks = [...html.matchAll(BLOCK_RE)];
    const labelledBlocks = blocks.filter((b) => b[3] !== '').length;
    check(labelledBlocks === labelledOpens,
      `${where}: ${labelledBlocks} labelled codeblocks == ${labelledOpens} labelled source fences`);
    check(blocks.length >= labelledOpens,
      `${where}: ${blocks.length} total codeblocks >= ${labelledOpens} labelled fences`);
    for (const b of blocks) {
      check(KNOWN_LANGS.has(b[2]), `${where}: codeblock data-lang "${b[2]}" is a known label`);
      check(b[4].length > 0, `${where}: codeblock data-source is non-empty`);
    }
    totalCodeblocks += blocks.length;

    // 8. §7.4's promise: every runnable block's u25b6 button leads to a program
    //    that actually runs, and a whole program without one says why. Two
    //    conjuncts, both of which a regression could break silently:
    //      (a) STRUCTURAL — a `kind-medaka` block has `pg-run`, or
    //          `pg-not-runnable`, or, when it is a fragment (`medaka-nocheck`, or
    //          no `main`), neither. Never both.
    //      (b) CLASSIFICATION — the split the render produced equals
    //          `classifyRunnable` recomputed here, independently, over each
    //          block's recovered `data-source`. This mirrors the MISCLASSIFIED
    //          check in playground/guide_wasm_differential.mjs, which is
    //          deliberately NOT a PR gate (it needs a built playground.wasm);
    //          without it here, a change that attached a u25b6 to every block, or
    //          to none, is green on every required check.
    //    Scoped to `kind-medaka` because `runnableFooter` is only ever called for
    //    that kind (render_docs.mjs `code()`); `kind-output`/`toml`/`plain`
    //    blocks correctly have no footer at all.
    // 11's source half: the doctest fences THIS page's Markdown declares.
    const doctestBodies = doctestFenceBodies(md);
    const doctestSet = new Set(doctestBodies);
    let doctestBlocksSeen = 0;

    for (const b of blocks) {
      const [, kind, lang, , rawSource, , footer] = b;
      if (kind !== 'medaka') {
        check(footer === '', `${where}: kind-${kind} codeblock carries no runnability footer`);
        continue;
      }
      // 11. A doctest is a transcript `medaka test` already runs, never a
      //     program the playground could open — Val's #2384 ruling is that it
      //     gets NO footer, positive or negative. Asserted against the marker
      //     re-derived from the source above, so "no footer" cannot quietly
      //     spread to the ordinary not-runnable fences check 8 covers.
      if (doctestSet.has(decodeEntities(rawSource))) {
        check(footer === '',
          `${where}: doctest codeblock (${lang}) carries NO runnability footer ` +
          `(found ${footer.replace(/\s+/g, ' ').trim() || 'none'})`);
        doctestBlocksSeen++;
        continue;
      }
      if (!runLinks) {
        check(footer === '', `${where}: --no-run-links leaves codeblock (${lang}) with no footer`);
        continue;
      }
      const hasRun = /class="pg-run"/.test(footer);
      const hasNot = /class="pg-not-runnable"/.test(footer);
      // `data-source` is `escapeHtml(text)`; `decodeEntities` is its inverse, and
      // is the renderer's own, so the two cannot drift apart.
      const source = decodeEntities(rawSource);
      const fragment = lang === 'medaka-nocheck' || (lang === 'medaka' && !/^main\b/m.test(source));
      check(fragment ? footer === '' : hasRun !== hasNot,
        `${where}: kind-medaka codeblock (${lang}) ${fragment ? 'is a fragment and carries no footer' : 'footer carries exactly one of pg-run / pg-not-runnable'} ` +
        `(pg-run=${hasRun}, pg-not-runnable=${hasNot})`);
      const want = classifyRunnable(lang, source, shipped);
      check(hasRun === want.runnable,
        `${where}: kind-medaka codeblock (${lang}) rendered ` +
        `${hasRun ? 'with' : 'without'} a link but the rule says ` +
        `${want.runnable ? 'runnable' : `not runnable (${want.note ?? 'a fragment'})`}`);
      if (want.runnable) totalRunnable++; else totalNotRunnable++;
    }
    check(doctestBlocksSeen === doctestBodies.length,
      `${where}: ${doctestBlocksSeen} footer-suppressed doctest block(s) == ` +
      `${doctestBodies.length} doctest fence(s) in the source`);
    totalDoctests += doctestBlocksSeen;

    // 10. HIGHLIGHTING IS LOSSLESS. `kind-medaka` bodies are token-wrapped by
    //     playground/highlight_medaka.mjs; every other kind stays plain. Either
    //     way, deleting the span tags from the rendered body must reproduce the
    //     block's `data-source` — which is `escapeHtml(text)` — CHARACTER FOR
    //     CHARACTER. A highlighter that drops, reorders, or double-escapes even
    //     one character ships a code sample that no longer compiles, and does it
    //     invisibly: the page still renders, the u25b6 button still works (it
    //     reads `data-source`, not the body), and only a reader copying the
    //     visible text finds out. Whole-body equality, deliberately not a spot
    //     check and deliberately not scoped to `kind-medaka`.
    for (const b of blocks) {
      const [, kind, lang, , rawSource, codeBody] = b;
      const stripped = codeBody.replace(/<span class="(?:tok-[A-Za-z]+|wrap)">/g, '').replace(/<\/span>/g, '');
      check(stripped === rawSource,
        `${where}: kind-${kind} codeblock (${lang}) highlighting is lossless ` +
        `(stripped body ${stripped === rawSource ? 'matches' : 'DIFFERS from'} data-source)`);
      if (kind === 'medaka') {
        totalHighlighted++;
        spanCount += (codeBody.match(/<span class="tok-/g) ?? []).length;
      } else {
        // Non-source kinds must not be highlighted at all: `medaka-expect` is
        // documented stdout, `toml`/`plain` are not Medaka source. A stray span
        // here means the kind partition in `code()` drifted.
        check(!codeBody.includes('<span class="tok-'),
          `${where}: kind-${kind} codeblock (${lang}) body carries no token spans`);
      }
    }
  }
  note(`${totalLinksRewritten} internal link(s) all resolve to emitted pages`);
  note(`${totalCodeblocks} code block(s) all carry a known data-lang and a recoverable data-source`);
  note(`${totalHighlighted} kind-medaka block(s) carry ${spanCount} token span(s); `
    + `every code body strips back to its data-source exactly`);
  note(`${totalRunnable} runnable / ${totalNotRunnable} not-runnable medaka block(s), `
    + `each with the footer, or none, that the recomputed rule gives`
    + `${shipped === null ? ' (no --dist: the unshipped-import conjunct is skipped on BOTH sides)' : ''}`);
  note(`${totalDoctests} doctest block(s) carry no runnability footer at all`);

  // ── 12. the doc set's own index.md is the index ───────────────────────────
  // render_docs.mjs also SYNTHESIZES an index.html (a static host serves a bare
  // directory URL from index.html or not at all). It used to write that one
  // unconditionally, which for docs/stdlib — whose `index.md` IS the generated
  // 905-link library index — silently replaced every deep link with a
  // 28-item chapter list. Byte equality against the rendered page is the only
  // assertion that catches a partial clobber as well as a total one.
  const indexOnDisk = readFileSync(join(out, 'index.html'), 'utf8');
  const ownIndex = pages.find((p) => p.srcFile === 'index.md');
  if (ownIndex) {
    check(ownIndex.outFile === 'index.html', `index.md renders to index.html`);
    check(indexOnDisk === ownIndex.html,
      `index.html on disk IS the render of index.md (not the synthetic chapter list)`);
    const srcLinks = (readFileSync(join(src, 'index.md'), 'utf8').match(/\]\([\w.]+\.md#/g) ?? []).length;
    const outLinks = [...indexOnDisk.matchAll(/<a href="[\w.]+#/g)].length;
    check(outLinks === srcLinks,
      `index.html carries all ${srcLinks} of index.md's entry links (found ${outLinks})`);
    note(`index.html is index.md's own render, with ${outLinks} entry link(s) — `
      + `each already proved to resolve to a real heading by check 9`);
  } else {
    check(indexOnDisk.includes('chapter-index'),
      `a doc set with no index.md still gets the synthetic contents page`);
    note('synthetic index.html present (this doc set supplies no index.md)');
  }

  // ── 9. cross-page fragment resolution ─────────────────────────────────────
  // Check 3 proves `X.html` names an emitted page; check 4 proves this page's own
  // TOC resolves. Neither looks at a link's `#fragment` against the TARGET page's
  // headings, so `04-data-modeling.md#no-such-anchor` rendered, resolved, and
  // passed clean — a dead in-set anchor that ships as a link to nowhere. This is
  // the second pass the id map was collected for.
  let deadFragments = 0;
  for (const ref of fragmentRefs) {
    const targetIds = idsByPage.get(ref.target);
    if (!targetIds) continue;   // already reported by check 3 as an unemitted page
    const ok = targetIds.has(ref.frag);
    if (!ok) deadFragments++;
    check(ok, `${ref.from}: link to ${ref.target}#${ref.frag} resolves to a heading on ${ref.target}`);
  }
  if (deadFragments === 0) {
    note(`${fragmentRefs.length} fragment link(s) all resolve to a heading on their target page`);
  }

  // ── 14. sibling doc-set links reach the sibling's RENDERED page ───────────
  // The guide, the advanced topics and the stdlib reference are rendered beside
  // each other (site/guide, site/advanced, site/stdlib), and a chapter links to
  // a sibling's page as `../<name>/X.md`. Without --sibling that link fell
  // through to the repository rule and left the site for GitHub; with it, the
  // link must name the sibling's rendered page, and every such page must have
  // a source `.md` behind it — an `href="../advanced/X.html"` with no
  // docs/advanced/X.md is a 404 on our own site, which check 3 skips on
  // purpose (it stops at `../`).
  let siblingLinks = 0;
  for (const page of pages) {
    const html = readFileSync(join(out, page.outFile), 'utf8');
    for (const { name, href, exclude } of siblings) {
      const esc = href.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
      const article = html.match(/<article[^>]*>([\s\S]*)<\/article>/)[1];
      for (const m of article.matchAll(new RegExp(`href="${esc}/([^"/#]*)(#[^"]*)?"`, 'g'))) {
        siblingLinks++;
        const target = `${m[1] || 'index'}.md`;
        check(existsSync(resolve(src, '..', name, target)), `${page.outFile}: sibling link ${href}/${m[1]} has a source page docs/${name}/${target}`);
        check(!exclude.includes(target),
          `${page.outFile}: sibling link ${href}/${m[1]} names a page the sibling's builder renders (not in its exclude list)`);
      }
    }
  }
  if (siblings.length > 0) {
    note(`${siblingLinks} sibling doc-set link(s) each name a rendered page with a source behind it`);
  }
  // The positive and negative controls, on a synthetic pair of doc sets, so the
  // assertion does not depend on the graded corpus happening to contain a
  // cross-set link: an existing sibling page IS rewritten to its address, and a
  // missing or excluded one is NOT (it takes the repository rule, or stays put
  // with no repo URL), never a fabricated one.
  const sibRoot = join(scratch, 'sib');
  mkdirSync(join(sibRoot, 'a'), { recursive: true });
  mkdirSync(join(sibRoot, 'b'), { recursive: true });
  writeFileSync(join(sibRoot, 'b', 'x.md'), '# X\n\n## S\n\nsibling page, long enough to count as a page body for check five in spirit.\n');
  writeFileSync(join(sibRoot, 'b', 'PLAN.md'), '# Plan\n\n## S\n\nthe sibling planning doc its builder excludes.\n');
  writeFileSync(join(sibRoot, 'a', 'y.md'),
    '# Y\n\n## S\n\n[there](../b/x.md#s) and [nowhere](../b/missing.md) and [plan](../b/PLAN.md) and [spec](../c/z.md).\n');
  const sibOut = join(scratch, 'sibout');
  renderDocSet({
    src: join(sibRoot, 'a'), out: sibOut, exclude: [], title: 'Sib', repoUrl: '', repoRoot: sibRoot,
    siblings: [{ name: 'b', href: '../b', exclude: ['PLAN.md'] }],
  });
  const sibHtml = readFileSync(join(sibOut, 'y.html'), 'utf8');
  check(sibHtml.includes('href="../b/x#s"'),
    'sibling control: a link to an existing sibling page is rewritten to its address (fragment kept)');
  check(sibHtml.includes('href="../b/missing.md"'),
    'sibling control: a link to a MISSING sibling page is not rewritten to a fabricated address');
  check(sibHtml.includes('href="../b/PLAN.md"'),
    'sibling control: a link to a sibling page its builder EXCLUDES is not rewritten to a fabricated address');
  check(sibHtml.includes('href="../c/z.md"'),
    'sibling control: a link into an undeclared directory is untouched');
  note('sibling doc-set rewriting: existing page rewritten; missing page, excluded page and undeclared set left alone');

  // ── 7. an unknown fence label must be REFUSED ─────────────────────────────
  const bad = join(scratch, 'badfence');
  mkdirSync(bad, { recursive: true });
  writeFileSync(join(bad, 'a.md'), '# A\n\n## S\n\n```rust\nfn main() {}\n```\n');
  let refused = false;
  try {
    renderDocSet({ src: bad, out: join(scratch, 'badout'), exclude: [], title: 't', repoUrl: '', repoRoot: REPO_ROOT });
  } catch (err) {
    refused = /unknown fence label/.test(err.message);
  }
  check(refused, 'an unknown fence label is refused rather than rendered as prose');
  if (refused) note('unknown fence label refused');

  // ── 13. the doctest rule is keyed on the FENCE, not on the doc set ────────
  // The negative control for check 11. A synthetic doc set that is neither
  // docs/guide nor docs/stdlib, holding all three shapes at once: a runnable
  // program, a `medaka-nocheck` fragment, and a marker-introduced doctest. If
  // footer suppression were keyed on which directory `--src` named — the thing
  // #2384 explicitly forbids — this doc set would suppress all three or none,
  // and the three-way split below is the only assertion that can tell those
  // apart from the correct behaviour.
  const probe = join(scratch, 'probe');
  mkdirSync(probe, { recursive: true });
  writeFileSync(join(probe, 'a.md'),
    '# Probe\n\n## S\n\n```medaka\nmain = println 1\n```\n\n'
    + '```medaka-nocheck\nmain = 1 + "a"\n```\n\n'
    + '```medaka\nf x = x + 1\n```\n\n'
    + '```medaka\nmain = println (args ())\n```\n\n'
    + '```medaka\n> f 1\n2\n```\n');
  const probeOut = join(scratch, 'probeout');
  renderDocSet({ src: probe, out: probeOut, exclude: [], title: 'Probe', repoUrl: '', repoRoot: REPO_ROOT });
  const probeHtml = readFileSync(join(probeOut, 'a.html'), 'utf8');
  const probeBlocks = [...probeHtml.matchAll(BLOCK_RE)].map((b) => b[6]);
  check(probeBlocks.length === 5, `probe doc set rendered 5 codeblocks (got ${probeBlocks.length})`);
  check(/class="pg-run"/.test(probeBlocks[0] ?? ''),
    'probe: a complete `medaka` program keeps its ▶ footer');
  check(probeBlocks[1] === '' && probeBlocks[2] === '',
    'probe: neither a `medaka-nocheck` block nor one without `main` has a footer');
  check((probeBlocks[3] ?? '').includes('This example uses <code>args</code>, which reads command-line arguments, so it does not run in the browser.'),
    'probe: a whole program the browser cannot run says why');
  check((probeBlocks[4] ?? 'x') === '',
    'probe: a `> `-prompt doctest transcript gets NO footer — in a doc set that is neither the guide nor the stdlib');
  note('doctest footer suppression is keyed on the fence, not on --src');

  // A block that is meant to fail says how, in text, on the page and in the
  // Markdown copy. A fragment says nothing.
  const fails = join(scratch, 'fails');
  mkdirSync(fails, { recursive: true });
  const notes = [['T-TYPE-MISMATCH', 'Does not compile'], ['E-DIV-ZERO', 'Fails when run'],
    ['W-NONEXHAUSTIVE', 'Compiles with a warning'], ['W-MAIN-MISSING', 'Does not run'],
    ['the program is refused, and the diagnostic is what the example is for', 'Does not compile'],
    ['the program is stopped at run time', 'Fails when run'],
    ['one module of a multi-project example', null]];
  writeFileSync(join(fails, 'a.md'), '# Fails\n\n## S\n\n'
    + notes.map(([n]) => `\`\`\`medaka-nocheck: ${n}\nx = 1\n\`\`\`\n\n`).join('')
    + '> ```medaka-nocheck: P-PARSE\n> x =\n> ```\n');
  const failsOut = join(scratch, 'failsout');
  renderDocSet({ src: fails, out: failsOut, exclude: [], title: 'Fails', repoUrl: '', repoRoot: REPO_ROOT });
  const labels = [...readFileSync(join(failsOut, 'a.html'), 'utf8').matchAll(BLOCK_RE)]
    .map((b) => b[0].match(/codeblock-failure">([^<]*)</)?.[1] ?? null);
  check(labels.join('|') === [...notes.map(([, l]) => l), 'Does not compile'].join('|'),
    `failing blocks: each is labelled by what happens to it, a fragment is not (got ${labels.join('|')})`);
  const failsMd = readFileSync(join(failsOut, 'a.md'), 'utf8');
  check(failsMd.includes('Does not compile:\n\n```medaka-nocheck: T-TYPE-MISMATCH\n')
      && failsMd.includes('> Does not compile:\n>\n> ```medaka-nocheck: P-PARSE\n')
      && !failsMd.includes(':\n\n```medaka-nocheck: one module'),
    'failing blocks: the Markdown copy says the same above the fence');
  for (const [program, part] of [
    ['import process.{run}\n\nmain = run "git" x', '<code>run</code>, which starts another program'],
    ['import net as Net\n\nmain = Net.connect "localhost" 80', '<code>Net.connect</code>, which uses the network'],
    ['import fs.{copyFile}\n\nmain = copyFile "a.toml" "b" |> resultOrPanic "copy"', 'reads <code>a.toml</code>'],
    ['import fs.{readFile, writeFile}\n\nmain =\n  resultOrPanic "w" (writeFile "a" "x")\n  println (resultOrPanic "r" (readFile "a"))', null],
    ['main = println "exit and args are words here"  -- exit', null],
  ]) {
    const { note: why, runnable } = classifyRunnable('medaka', program, null);
    check(part === null ? runnable : why?.includes(part), `browser support: ${program.split('\n')[0]} gives ${part ?? 'a link'} (got ${why})`);
  }
  note('failing blocks are labelled, and a program the browser cannot run says why');

  const message = 'main.mdk:1:8: error: a long message [T-X]\n  |\n1 | main = 1 + "a"\n  |        ^\n  help: <do> this';
  const wrapped = wrapLines(message);
  check(wrapped.split('\n').map((l) => l.startsWith('<span class="wrap">')).join() === 'true,false,false,false,true'
      && wrapped.replace(/<\/?span[^>]*>/g, '').includes('1 | main = 1 + &quot;a&quot;'),
    'wrapping: a message wraps, and its quoted source and carets do not');
  note('compiler messages wrap and keep their carets in columns');

  const key = (over, inEditor = false) => isSearchKey({ key: 'k', ctrlKey: true, metaKey: false, altKey: false, shiftKey: false,
    target: { closest: () => (inEditor ? {} : null) }, ...over });
  check(key({}) && key({ ctrlKey: false, metaKey: true }) && !key({ ctrlKey: false }) && !key({ shiftKey: true }) && !key({}, true),
    'docs.js: the search keys are Ctrl+K and Cmd+K, outside the editor');
  check([[-5, 10], [50, 60], [-9, -1]].map((tops) => currentIndex(tops, 8)).join() === '0,-1,1',
    'docs.js: the section being read is the last heading above the line');
  note('the search shortcut and the contents mark decide as documented');

  // Link-preview tags, run-link suppression, and the pager. Two chapters, the
  // second with its own description and card image; one rendering with every
  // option on, one with none, so each assertion has its control.
  const opt = join(scratch, 'opt');
  mkdirSync(opt, { recursive: true });
  writeFileSync(join(opt, '01-a.md'),
    '# Alpha\n\nFirst *prose* paragraph, with a [link](https://example.com).\n\n```medaka\nmain = println 1\n```\n\n## Part\n\nMore.\n\n## Other\n');
  writeFileSync(join(opt, '02-b.md'),
    '# Beta\n\n<!-- description: Beta, described. -->\n<!-- og-image: beta.png -->\n'
    + '<!-- og-image-alt: Beta card. -->\n\nBody.\n');
  const optOn = join(scratch, 'opton');
  renderDocSet({ src: opt, out: optOn, exclude: [], title: 'Opt', repoUrl: '', repoRoot: REPO_ROOT,
    siteUrl: 'https://example.com/opt', ogImage: 'https://example.com/card.png', ogImageAlt: 'Set card.',
    runLinks: false, pager: true });
  const a = readFileSync(join(optOn, '01-a.html'), 'utf8');
  const b = readFileSync(join(optOn, '02-b.html'), 'utf8');
  check(a.includes('<meta property="og:url" content="https://example.com/opt/01-a">'),
    'og: og:url is --site-url joined with the page, without the .html (the site serves clean URLs)');
  check(a.includes('<meta property="og:description" content="First prose paragraph, with a link.">'),
    'og: with no description comment, the first paragraph is the description, Markdown stripped');
  check(a.includes('<meta property="og:image" content="https://example.com/card.png">'),
    'og: a page with no og-image comment takes the doc set\'s --og-image');
  check(b.includes('<meta property="og:description" content="Beta, described.">')
      && b.includes('<meta property="og:image" content="https://example.com/opt/beta.png">')
      && b.includes('<meta property="og:image:alt" content="Beta card.">'),
    'og: a page\'s description / og-image / og-image-alt comments override the doc set\'s');
  check(!/class="pg-(run|not-runnable)"/.test(a), '--no-run-links: no footer under a runnable block');
  check(/class="pager-next" href="02-b"/.test(a) && !/pager-prev/.test(a),
    'pager: the first chapter links forward only');
  check(/class="pager-prev" href="01-a"/.test(b) && !/pager-next/.test(b),
    'pager: the last chapter links back only');
  const optOff = join(scratch, 'optoff');
  renderDocSet({ src: opt, out: optOff, exclude: [], title: 'Opt', repoUrl: '', repoRoot: REPO_ROOT, pager: false });
  const aOff = readFileSync(join(optOff, '01-a.html'), 'utf8');
  check(!/property="og:/.test(aOff), 'og: no --site-url, no link-preview tags');
  check(/class="pg-run"/.test(aOff), 'run links: on by default');
  check(!/class="pager"/.test(aOff), '--no-pager: no previous/next links');
  check(/class="toc"/.test(aOff), 'toc: the "On this page" box is on by default');
  const optNoToc = join(scratch, 'optnotoc');
  renderDocSet({ src: opt, out: optNoToc, exclude: [], title: 'Opt', repoUrl: '', repoRoot: REPO_ROOT, toc: false });
  check(!/class="toc"/.test(readFileSync(join(optNoToc, '01-a.html'), 'utf8')), '--no-toc: no "On this page" box');
  note('link-preview tags, --no-run-links, the pager and --no-toc behave as documented');

  pageListAndRoutes(join(scratch, 'list'));
  pageStructure(join(scratch, 'page'));
  themeContrast();
  await pageScript();
  templates();
} finally {
  rmSync(scratch, { recursive: true, force: true });
}

if (failures > 0) {
  console.error(`\nguide_render_test: ${failures} assertion(s) FAILED`);
  process.exit(1);
}
console.log('\nguide_render_test: all assertions passed');
