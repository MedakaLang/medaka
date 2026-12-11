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
//   2. NO relative `.md` href survives into the rendered HTML — the 44 cross-
//      chapter links are rewritten to their `.html` targets
//   3. every internal `href="X.html"` names a page that was actually emitted
//   4. every heading carries a stable, unique `id`, and every TOC entry points at
//      one that exists on that page
//   5. every page is non-empty (a blanked chapter is a failure, not a pass)
//   6. every fenced block became a `.codeblock` with a KNOWN `data-lang` and a
//      recoverable non-empty `data-source` — one per fence in the source
//   7. an unknown fence label is REFUSED, not silently rendered as prose
//   8. every `kind-medaka` codeblock carries a footer with EXACTLY ONE of the
//      `pg-run` / `pg-not-runnable` classes, and the split the render produced
//      equals `classifyRunnable` recomputed independently over each block's
//      recovered `data-source` (§7.4's ▶-button promise, asserted at PR time)
//   9. every internal `href="X.html#frag"` resolves to a real heading id on the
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
//      and a doctest gets ▶ / not-runnable / no footer respectively
//  12. the doc set's OWN `index.md`, where it has one, IS the emitted
//      `index.html` — byte for byte, not overwritten by the synthetic
//      chapter-list index; where it has none, the synthetic index is present
//  14. every link into a `--sibling` doc set names a page that set renders
//      (a source `.md` exists and is not in its `--sibling-exclude` list), and
//      on a synthetic pair of doc sets an existing page is rewritten to its
//      `.html` while a missing page, an excluded page and an undeclared
//      directory are left for the repository rule

import { readdirSync, readFileSync, mkdtempSync, rmSync, writeFileSync, mkdirSync, existsSync } from 'node:fs';
import { join, resolve, dirname, basename } from 'node:path';
import { tmpdir } from 'node:os';
import { fileURLToPath } from 'node:url';

import { renderDocSet, classifyRunnable, decodeEntities, shippedModules } from './render_docs.mjs';

const HERE = dirname(fileURLToPath(import.meta.url));
const REPO_ROOT = resolve(HERE, '..');

const KNOWN_LANGS = new Set(['medaka', 'medaka-expect', 'medaka-project', 'medaka-nocheck', 'toml', 'plain']);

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

const scratch = mkdtempSync(join(tmpdir(), 'guide-render-'));
try {
  // ── 1. render ─────────────────────────────────────────────────────────────
  const out = join(scratch, 'out');
  let pages;
  try {
    pages = renderDocSet({
      src, out, exclude, title, siblings,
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

  const sources = readdirSync(src).filter((f) => f.endsWith('.md') && !exclude.includes(f)).sort();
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
  const BLOCK_RE = /<div class="codeblock kind-([a-z]+)" data-lang="([^"]*)" data-fence="([^"]*)" data-source="([\s\S]*?)"><pre[^>]*><code[^>]*>([\s\S]*?)<\/code><\/pre>([\s\S]*?)<\/div>\n/g;

  for (const page of pages) {
    const html = readFileSync(join(out, page.outFile), 'utf8');
    const where = page.outFile;

    // 2. no relative .md href survived. (Absolute repository URLs legitimately
    // end in .md — those are OUT of the doc set and are not rewrites.)
    const relMd = [...html.matchAll(/href="([^"]*\.md[^"]*)"/g)]
      .map((m) => m[1]).filter((h) => !/^[a-z][a-z0-9+.-]*:/i.test(h));
    check(relMd.length === 0, `${where}: no relative .md href survives (found ${relMd.join(', ')})`);

    // 3. every SIBLING .html href (no leading "../" — those deliberately leave the
    //    doc set, e.g. S-2's "open in playground" / back-to-playground links)
    //    names a page that was actually emitted.
    for (const m of html.matchAll(/href="([^":#]+\.html)(#[^"]*)?"/g)) {
      if (m[1].startsWith('../')) continue;
      check(emitted.has(m[1]), `${where}: internal link ${m[1]} names an emitted page`);
      if (m[2]) fragmentRefs.push({ from: where, target: m[1], frag: m[2].slice(1) });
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
    check(page.toc.length > 0, `${where}: has a non-empty TOC`);
    const idSet = new Set(ids);
    idSet.add('main');   // <main id="main">, the skip link's target on every page
    idsByPage.set(where, idSet);
    for (const entry of page.toc) {
      check(idSet.has(entry.id), `${where}: TOC entry #${entry.id} resolves to a heading`);
    }
    check(html.includes('class="toc"'), `${where}: TOC is present in the emitted HTML`);

    // 5. non-empty page.
    const article = html.match(/<article>([\s\S]*)<\/article>/)?.[1] ?? '';
    const text = article.replace(/<[^>]*>/g, '').replace(/\s+/g, ' ').trim();
    check(text.length > 400, `${where}: article body is substantive (${text.length} chars)`);

    // 6. one .codeblock per source fence, each with a known lang and a
    //    recoverable source. Counted over LABELLED fence openers, which are
    //    unambiguous: an opener carries an info string, a closer never does.
    //    (A leading `> ` allows for fences nested in a blockquote; unlabelled
    //    fences and 4-space-indented blocks also become codeblocks, hence `>=`
    //    on the total.)
    const md = readFileSync(join(src, page.srcFile), 'utf8');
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
    //    that actually runs, and every non-runnable one says so VISIBLY. Two
    //    conjuncts, both of which a regression could break silently:
    //      (a) STRUCTURAL — a `kind-medaka` block carries a footer with exactly
    //          one of `pg-run` / `pg-not-runnable`. Never both (incoherent),
    //          never neither (a dropped footer is a silently absent button,
    //          which NOTES.md calls out as worse than a wrong one).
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
      const hasRun = /class="pg-run"/.test(footer);
      const hasNot = /class="pg-not-runnable"/.test(footer);
      check(hasRun !== hasNot,
        `${where}: kind-medaka codeblock (${lang}) footer carries exactly one of ` +
        `pg-run / pg-not-runnable (pg-run=${hasRun}, pg-not-runnable=${hasNot})`);
      // `data-source` is `escapeHtml(text)`; `decodeEntities` is its inverse, and
      // is the renderer's own, so the two cannot drift apart.
      const source = decodeEntities(rawSource);
      const want = classifyRunnable(lang, source, shipped);
      check(hasRun === want.runnable,
        `${where}: kind-medaka codeblock (${lang}) rendered ` +
        `${hasRun ? 'pg-run' : 'pg-not-runnable'} but the rule says ` +
        `${want.runnable ? 'runnable' : `not runnable (${want.reason})`}`);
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
      const stripped = codeBody.replace(/<span class="tok-[A-Za-z]+">/g, '').replace(/<\/span>/g, '');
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
        check(!codeBody.includes('<span'),
          `${where}: kind-${kind} codeblock (${lang}) body carries no token spans`);
      }
    }
  }
  note(`${totalLinksRewritten} internal .html link(s) all resolve to emitted pages`);
  note(`${totalCodeblocks} code block(s) all carry a known data-lang and a recoverable data-source`);
  note(`${totalHighlighted} kind-medaka block(s) carry ${spanCount} token span(s); `
    + `every code body strips back to its data-source exactly`);
  note(`${totalRunnable} runnable / ${totalNotRunnable} not-runnable medaka block(s), `
    + `each with exactly one footer class matching the recomputed rule`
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
    // An interface's methods are rows nested under its own.
    const srcLinks = (readFileSync(join(src, 'index.md'), 'utf8').match(/^ *- \[/gm) ?? []).length;
    const outLinks = [...indexOnDisk.matchAll(/<li><a href="([^":#]+\.html)#/g)].length;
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
      for (const m of html.matchAll(new RegExp(`href="${esc}/([^"/#]+)\\.html(#[^"]*)?"`, 'g'))) {
        siblingLinks++;
        const source = resolve(src, '..', name, `${m[1]}.md`);
        check(existsSync(source), `${page.outFile}: sibling link ${href}/${m[1]}.html has a source page docs/${name}/${m[1]}.md`);
        check(!exclude.includes(`${m[1]}.md`),
          `${page.outFile}: sibling link ${href}/${m[1]}.html names a page the sibling's builder renders (not in its exclude list)`);
      }
    }
  }
  if (siblings.length > 0) {
    note(`${siblingLinks} sibling doc-set link(s) each name a rendered page with a source behind it`);
  }
  // The positive and negative controls, on a synthetic pair of doc sets, so the
  // assertion does not depend on the graded corpus happening to contain a
  // cross-set link: an existing sibling page IS rewritten to its .html, and a
  // missing or excluded one is NOT (it takes the repository rule, or stays put
  // with no repo URL), never a fabricated .html.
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
  check(sibHtml.includes('href="../b/x.html#s"'),
    'sibling control: a link to an existing sibling page is rewritten to its rendered .html (fragment kept)');
  check(sibHtml.includes('href="../b/missing.md"'),
    'sibling control: a link to a MISSING sibling page is not rewritten to a fabricated .html');
  check(sibHtml.includes('href="../b/PLAN.md"'),
    'sibling control: a link to a sibling page its builder EXCLUDES is not rewritten to a fabricated .html');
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
    + '```medaka-nocheck\nf x = x + 1\n```\n\n'
    + '```medaka\n> f 1\n2\n```\n');
  const probeOut = join(scratch, 'probeout');
  renderDocSet({ src: probe, out: probeOut, exclude: [], title: 'Probe', repoUrl: '', repoRoot: REPO_ROOT });
  const probeHtml = readFileSync(join(probeOut, 'a.html'), 'utf8');
  const probeBlocks = [...probeHtml.matchAll(BLOCK_RE)].map((b) => b[6]);
  check(probeBlocks.length === 3, `probe doc set rendered 3 codeblocks (got ${probeBlocks.length})`);
  check(/class="pg-run"/.test(probeBlocks[0] ?? ''),
    'probe: a complete `medaka` program keeps its ▶ footer');
  check(/class="pg-not-runnable"/.test(probeBlocks[1] ?? ''),
    'probe: a `medaka-nocheck` fragment keeps its not-runnable footer');
  check((probeBlocks[2] ?? 'x') === '',
    'probe: a `> `-prompt doctest transcript gets NO footer — in a doc set that is neither the guide nor the stdlib');
  note('doctest footer suppression is keyed on the fence, not on --src');

  // Link-preview tags, run-link suppression, and the pager. Two chapters, the
  // second with its own description and card image; one rendering with every
  // option on, one with none, so each assertion has its control.
  const opt = join(scratch, 'opt');
  mkdirSync(opt, { recursive: true });
  writeFileSync(join(opt, '01-a.md'),
    '# Alpha\n\nFirst *prose* paragraph, with a [link](https://example.com).\n\n```medaka\nmain = println 1\n```\n\n## Part\n\nMore.\n');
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
  check(/class="pager-next" href="02-b.html"/.test(a) && !/pager-prev/.test(a),
    'pager: the first chapter links forward only');
  check(/class="pager-prev" href="01-a.html"/.test(b) && !/pager-next/.test(b),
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
} finally {
  rmSync(scratch, { recursive: true, force: true });
}

if (failures > 0) {
  console.error(`\nguide_render_test: ${failures} assertion(s) FAILED`);
  process.exit(1);
}
console.log('\nguide_render_test: all assertions passed');
