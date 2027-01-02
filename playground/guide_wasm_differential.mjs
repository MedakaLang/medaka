// guide_wasm_differential.mjs — does every "Open in Playground" example in the
// rendered guide actually RUN, and produce the same answer, on the path the
// browser playground uses?
//
// The guide's promise to a reader is a link: every ▶ Open in Playground button
// asserts "click this and it works". Nothing checked that. S-3's
// test/diff_compiler_guide_render.sh proves the RENDER is structurally sound
// (links resolve, fences are known labels, no empty pages) — it never compiles a
// single example, and never touches wasm. This harness is the execution half.
//
// ── What it compares ─────────────────────────────────────────────────────────
//   ORACLE  native: `medaka build <ex>.mdk -o bin` (-O2) then run the binary.
//   SUBJECT browser: playground/dist/playground.wasm — the SAME WasmGC compiler
//           blob the page loads — driven through playground/compile.mjs (the SAME
//           module playground/compiler-worker.js imports) over the SAME in-memory
//           vfs, producing WAT; then assembled and run under Node ≥24.
// stdout, stderr and exit code are compared on all three channels (the #531
// lesson from test/wasm/diff_wasm_modules.sh: comparing stdout alone lets a whole
// class of divergence pass as empty == empty).
//
// Two deliberate, named deltas from a real browser tab, neither in the compiler:
//   * assembly:  wasm-tools parse here, vendor/wat2wasm in the page. Both are
//                WAT→wasm assemblers over the same emitter output.
//   * host ABI:  test/wasm/run.js here, playground/worker.js in the page. Both
//                build their imports from playground/medaka_host.mjs, on the
//                wasmgc/node and wasmgc/browser-worker profiles respectively.
// The browser-driven sample in playground/e2e (SITE=1 bash playground/e2e/run.sh,
// tests/playground.spec.mjs "guide example round-trip") closes both deltas
// empirically for a few examples by running them in an actual Chrome.
//
// ── What it refuses to do ────────────────────────────────────────────────────
// Nothing is ever skipped into a pass. Every phase — oracle build, oracle run,
// guest compile, WAT assemble, wasm run — reports FAIL on failure and is counted
// as such; the only "not run" bucket is the NON-runnable partition, which is
// reported separately with its reason and never folded into the N-of-M numerator.
// `--fault-inject <id>` corrupts one example's WAT between emit and assembly to
// demonstrate that on demand.
//
// Nor does AGREEING TO FAIL count as a match. A block whose native oracle exits
// nonzero is reported in its own `native failure` bucket: the two engines are
// still compared byte-for-byte (a disagreement there is still a divergence), but
// "both paths panic identically" is not the claim the ▶ button makes, and folding
// it into `matched` inflated the headline count by exactly the examples a reader
// would call broken.
//
// ── The partition is TESTED, not assumed ─────────────────────────────────────
// The runnable set is read off the rendered HTML (a block carries an
// `<a class="pg-run">` iff render_docs.mjs classified it runnable) AND
// independently recomputed here from the stated rule (fence label exactly
// `medaka`, no call to a playground-stubbed capability, a top-level `main`, and
// no import of a module playground/dist does not ship). A disagreement is
// reported as MISCLASSIFIED and fails the run — the rule and the render must not
// drift apart silently.
//
// Usage:
//   node playground/guide_wasm_differential.mjs [--guide <dir>]… [--only <id>]
//                                               [--run-only]
//                                               [--fault-inject <id>] [--jobs N]
//                                               [--list] [--json <path>]
// --run-only asks the narrower question the button itself raises: does the program
// compile and run to the end in the browser's compiler? There is no native build,
// so it needs no ./medaka. A program may stop with a runtime error whose code its
// own page quotes. A doc set rendered with --no-run-links has no buttons, and is
// not to be named.
// --guide may be repeated, one per rendered doc set; ids then start with the set.
// Defaults: --guide playground/site/guide, falling back to playground/site-guide.
// Requires: playground/dist/playground.wasm (bash playground/build_playground_wasm.sh),
//           ./medaka (make medaka), wasm-tools on PATH, node >= 24.

import { readdirSync, readFileSync, writeFileSync, mkdirSync, existsSync, rmSync } from 'node:fs';
import { join, dirname, resolve, basename } from 'node:path';
import { fileURLToPath } from 'node:url';
import { execFileSync, spawnSync } from 'node:child_process';
import { tmpdir } from 'node:os';
import { compile, loadCompiler } from './compile.mjs';
import { browserSupport } from './browser_support.mjs';

const HERE = dirname(fileURLToPath(import.meta.url));
const ROOT = resolve(HERE, '..');

// ── args ─────────────────────────────────────────────────────────────────────
const argv = process.argv.slice(2);
const opts = { guide: [], only: null, faultInject: null, jobs: 1, list: false, json: null, runOnly: false };
for (let i = 0; i < argv.length; i++) {
  const a = argv[i];
  const next = () => { const v = argv[++i]; if (v === undefined) die(`${a} needs a value`); return v; };
  switch (a) {
    case '--guide': opts.guide.push(next()); break;
    case '--only': opts.only = next(); break;
    case '--fault-inject': opts.faultInject = next(); break;
    case '--jobs': opts.jobs = parseInt(next(), 10); break;
    case '--list': opts.list = true; break;
    case '--run-only': opts.runOnly = true; break;
    case '--json': opts.json = next(); break;
    default: die(`unknown argument \`${a}\``);
  }
}
function die(msg) { console.error(`guide_wasm_differential: ${msg}`); process.exit(2); }

const GUIDE_DIRS = opts.guide.length
  ? opts.guide.map((d) => resolve(d))
  : [existsSync(join(HERE, 'site', 'guide')) ? join(HERE, 'site', 'guide') : join(HERE, 'site-guide')];

// ── the runnability rule, restated INDEPENDENTLY of render_docs.mjs ───────────
// The rule's conjuncts (fence label, a program the browser can run, a top-level
// `main`, shipped imports) are restated here rather than imported, so a change to
// one copy shows up as a disagreement; keep them in sync with render_docs.mjs
// `classifyRunnable`. What a browser can run is NOT independent: both copies ask
// browser_support.mjs.
const browser = browserSupport(resolve(dirname(fileURLToPath(import.meta.url)), '..'));

const KIND_MEDAKA_LABELS = new Set(['medaka', 'medaka-project', 'medaka-nocheck']);

// Two further conditions decide whether the ▶ button does anything, and both are
// now part of the rule proper — on the sprint's review round they were ported
// into render_docs.mjs's `classifyRunnable` as conjuncts 3 and 4, so the render
// machine and this restatement finally state the SAME four-conjunct rule. (Until
// then this harness stated them only here, and reported the difference as a
// RULE-GAP bucket over blocks the render had already given a button to. That
// bucket still exists below — see `checkExample` — as a residual net for a block
// that reaches the runnable partition anyway; with the rules agreed it reports 0,
// and anything it does report is real drift.)
//
// (3) A block with no top-level `main` is not a program. `medaka run`/`build` refuse it
//     with one located error (W-MAIN-MISSING); the browser answers the same code.
const definesMain = (source) => /^main\b/m.test(source);

// (4) A block importing a stdlib module the page does not SHIP cannot resolve in
//     the browser however well it compiles natively. The shipped set is derived
//     from playground/dist (what build_playground_wasm.sh staged and main.js
//     fetches), never hardcoded here.
function unshippedImports(source, shipped) {
  const out = [];
  for (const m of source.matchAll(/^\s*(?:export\s+)?import\s+([a-z][a-z_0-9]*(?:\.[a-z][a-z_0-9]*)*)/gm)) {
    if (!shipped.has(m[1])) out.push(m[1]);
  }
  return out;
}

// `noted` says whether the page gives a reason for having no button: it does for a
// whole program, and not for a fragment.
function ruleSaysRunnable(label, source, shipped) {
  if (label !== 'medaka') return { runnable: false, noted: label === 'medaka-project', reason: `fence label \`${label}\`` };
  if (!definesMain(source)) return { runnable: false, noted: false, reason: 'defines no top-level `main`' };
  const cannot = browser.explain(source);
  if (cannot) {
    return { runnable: false, noted: true, reason: cannot.name ? `uses \`${cannot.name}\`, ${cannot.why}` : `reads \`${cannot.path}\`` };
  }
  const missing = unshippedImports(source, shipped);
  if (missing.length) {
    return { runnable: false, noted: true, reason: `imports \`${missing.join('`, `')}\` (playground/dist does not ship it)` };
  }
  return { runnable: true, noted: false, reason: '' };
}

// ── read the corpus off the RENDERED html ────────────────────────────────────
const unescapeHtml = (s) => s
  .replace(/&lt;/g, '<').replace(/&gt;/g, '>')
  .replace(/&quot;/g, '"').replace(/&#39;/g, "'")
  .replace(/&amp;/g, '&');   // last: an escaped &amp;lt; must survive as &lt;

function readBlocks(dir, prefix) {
  if (!existsSync(dir)) die(`guide dir not found: ${dir}\n  build it: bash playground/build_site.sh (or build_guide.sh)`);
  const files = readdirSync(dir).filter((f) => f.endsWith('.html')).sort();
  if (files.length === 0) die(`no rendered pages in ${dir}`);
  const blocks = [];
  for (const file of files) {
    const html = readFileSync(join(dir, file), 'utf8');
    // Every block render_docs.mjs emits opens exactly like this; the segment up
    // to the NEXT opener contains this block's footer (and so its pg-run link,
    // if the renderer classified it runnable).
    const segments = html.split('<div class="codeblock ');
    let n = 0;
    for (let i = 1; i < segments.length; i++) {
      const seg = segments[i];
      const label = /^kind-[a-z]+"\s+data-lang="([^"]*)"/.exec(seg)?.[1];
      const fence = /\sdata-fence="([^"]*)"/.exec(seg)?.[1] ?? '';
      const rawSrc = /\sdata-source="([^"]*)"/.exec(seg)?.[1];
      if (label === undefined || rawSrc === undefined) {
        die(`${file}: a codeblock div is missing data-lang/data-source — the render contract changed`);
      }
      n++;
      // A `medaka-expect` fence documents the stdout of the block right above it.
      // Carrying it here lets the run answer the guide's actual promise — "this
      // prints that" — and not merely "the two engines agree with each other".
      const prev = blocks[blocks.length - 1];
      if (label === 'medaka-expect' && prev && prev.file === file && prev.label === 'medaka') {
        prev.expect = unescapeHtml(rawSrc);
      }
      blocks.push({
        id: `${prefix}${file.replace(/\.html$/, '')}#${n}`,
        file,
        label,
        fence,
        source: unescapeHtml(rawSrc),
        renderedRunnable: /<a class="pg-run"/.test(seg),
        renderedNote: /class="pg-not-runnable"/.test(seg),
        quotedStops: new Set(html.match(/\bE-[A-Z][A-Z-]+/g) ?? []),
      });
    }
  }
  return blocks;
}

// ── environment preflight — every one of these is a hard stop, never a skip ───
function preflight() {
  const wasm = join(HERE, 'dist', 'playground.wasm');
  if (!existsSync(wasm)) die(`missing ${wasm}\n  build it: bash playground/build_playground_wasm.sh`);
  const medaka = join(ROOT, 'medaka');
  if (!opts.runOnly && !existsSync(medaka)) die(`missing ${medaka}\n  build it: make medaka`);
  const major = parseInt(process.versions.node.split('.')[0], 10);
  if (major < 24) die(`node >= 24 required for the finalized-WasmGC encoding (have ${process.version})`);
  try { execFileSync('wasm-tools', ['--version'], { stdio: 'ignore' }); }
  catch { die('wasm-tools not on PATH'); }
  const runjs = join(ROOT, 'test', 'wasm', 'run.js');
  if (!existsSync(runjs)) die(`missing ${runjs}`);
  return { wasm, medaka, runjs };
}

// The browser feeds runtime.mdk + core.mdk directly and every other browser-vfs
// module through the loader's key for its id (playground/main.js, compile.mjs
// `buildVfs`). Mirror that
// exactly: read them from dist/, which build_playground_wasm.sh staged, so the
// module set here is the module set the page ships and cannot drift from it.
function loadBrowserModules() {
  const dist = join(HERE, 'dist');
  const runtime = readFileSync(join(dist, 'runtime.mdk'), 'utf8');
  const core = readFileSync(join(dist, 'core.mdk'), 'utf8');
  const extra = {};
  for (const f of readdirSync(dist).filter((f) => f.endsWith('.mdk'))) {
    if (f === 'runtime.mdk' || f === 'core.mdk') continue;
    extra[f.replace(/\.mdk$/, '')] = readFileSync(join(dist, f), 'utf8');
  }
  return { runtime, core, extra };
}

function runCaptured(cmd, args, cwd) {
  const r = spawnSync(cmd, args, { cwd, encoding: 'utf8', maxBuffer: 64 * 1024 * 1024 });
  if (r.error) return { code: -1, out: '', err: String(r.error.message) };
  return { code: r.status ?? -1, out: r.stdout ?? '', err: r.stderr ?? '' };
}

// ── the differential, one example ────────────────────────────────────────────
async function checkExample(block, env, work) {
  // Rule gaps first: these are not wasm findings, and running them would only
  // charge a native-oracle panic to the wasm path.
  if (!definesMain(block.source)) {
    return { block, status: 'RULE-GAP', phase: 'no-main',
      detail: 'block defines no top-level `main`, so neither path can run it; the runnable rule does not require one', stdout: '' };
  }
  const missing = unshippedImports(block.source, env.shippedModules);
  if (missing.length) {
    return { block, status: 'RULE-GAP', phase: 'unshipped-import',
      detail: `imports \`${missing.join('`, `')}\`, which playground/dist does not ship; the runnable rule checks stubbed CALLS only, not unshipped IMPORTS`, stdout: '' };
  }

  const dir = join(work, block.id.replace(/[^A-Za-z0-9]+/g, '_'));
  mkdirSync(dir, { recursive: true });
  const src = block.source.endsWith('\n') ? block.source : block.source + '\n';
  const mdk = join(dir, 'main.mdk');
  writeFileSync(mdk, src);

  // ORACLE — native compile + run. The entry is named as the playground names it
  // (compile.mjs USER_PATH): an abort's location carries the path the build was given.
  let native = null;
  if (!opts.runOnly) {
    const bin = join(dir, 'oracle');
    const build = runCaptured(env.medaka, ['build', './main.mdk', '-o', bin], dir);
    if (build.code !== 0) {
      return fail(block, 'oracle-build', `${build.out}${build.err}`.trim());
    }
    native = runCaptured(bin, [], dir);
  }

  // SUBJECT — the page's own compiler blob, through the page's own seam.
  let res;
  try {
    res = await compile(src, { wasm: env.wasmBytes, stdlib: env.stdlib });
  } catch (e) {
    return fail(block, 'guest-compile-throw', String(e && e.message || e));
  }
  if (!res.ok) {
    return fail(block, 'guest-compile', JSON.stringify(res.diagnostics).slice(0, 600));
  }
  let wat = res.wat;
  if (opts.faultInject === block.id) {
    // Deliberate corruption, between emit and assembly. The point is to prove the
    // harness cannot mistake a broken pipeline for a pass — see the header.
    wat = wat.replace(/\(module/, '(module (this-is-not-a-wasm-instruction)');
  }
  const watPath = join(dir, 'prog.wat');
  const wasmPath = join(dir, 'prog.wasm');
  writeFileSync(watPath, wat);

  const parse = runCaptured('wasm-tools', ['parse', watPath, '-o', wasmPath], dir);
  if (parse.code !== 0) return fail(block, 'wasm-assemble', parse.err.trim().slice(0, 600));
  const validate = runCaptured('wasm-tools', ['validate', '--features=all', wasmPath], dir);
  if (validate.code !== 0) return fail(block, 'wasm-validate', validate.err.trim().slice(0, 600));

  const guest = runCaptured(process.execPath, [env.runjs, wasmPath], dir);

  if (opts.runOnly) {
    const stop = /\[(E-[A-Z-]+)\]/.exec(guest.err)?.[1];
    if (guest.code !== 0 && !block.quotedStops.has(stop)) {
      return fail(block, 'wasm-run', `exit ${guest.code}\n  ${guest.err.trim().slice(0, 400)}`);
    }
    const said = block.expect === undefined ? 'none' : block.expect.trim() === guest.out.trim() ? 'match' : 'MISMATCH';
    return { block, status: 'ok', phase: guest.code === 0 ? 'ran' : `stopped with ${stop}, which its page quotes`,
      detail: '', stdout: guest.out, documented: said };
  }

  // Compare all three channels (#531).
  const diffs = [];
  if (native.out !== guest.out) diffs.push(`stdout\n    native: ${JSON.stringify(native.out)}\n    wasm  : ${JSON.stringify(guest.out)}`);
  if (native.err !== guest.err) diffs.push(`stderr\n    native: ${JSON.stringify(native.err)}\n    wasm  : ${JSON.stringify(guest.err)}`);
  if (native.code !== guest.code) diffs.push(`exit code: native ${native.code}, wasm ${guest.code}`);
  if (diffs.length) return fail(block, 'divergence', diffs.join('\n  '));

  // Both engines agree — but agreeing to FAIL is not a match. Until the review
  // round this function never asked whether the native oracle succeeded, so a
  // block that dies identically on both paths scored `matched` and inflated the
  // headline count with runs no reader would call working. Byte-parity is still
  // checked (above, and it is still a divergence if the two disagree), but the
  // block is reported in its own bucket rather than folded into `matched`.
  // 04-data-modeling's non-exhaustive `Shape`/`Triangle` example is the corpus's
  // one instance: the prose documents the panic, so the honest report is "this
  // exits nonzero, on both engines, as written", not "matched".
  if (native.code !== 0) {
    return { block, status: 'native-fails', phase: 'native-nonzero',
      detail: `native oracle exits ${native.code} (wasm agrees byte-for-byte); the block runs but does not succeed`
        + `${native.err.trim() ? `\n  native stderr: ${JSON.stringify(native.err.trim().slice(0, 200))}` : ''}`,
      stdout: native.out };
  }

  // Both engines agree — but do they agree with the GUIDE? A `medaka-expect`
  // fence right below the example is the documented answer the reader is
  // promised; a block without one makes no such promise and is simply not
  // checked on this axis.
  let documented = 'none';
  if (block.expect !== undefined) {
    documented = block.expect.trim() === guest.out.trim() ? 'match' : 'MISMATCH';
  }
  return { block, status: 'ok', phase: 'matched', detail: '', stdout: native.out, documented };
}

function fail(block, phase, detail) {
  return { block, status: 'FAIL', phase, detail, stdout: '' };
}

// ── main ─────────────────────────────────────────────────────────────────────
const env0 = preflight();
const blocks = GUIDE_DIRS.flatMap((d) => readBlocks(d, GUIDE_DIRS.length > 1 ? `${basename(d)}/` : ''));

// The shipped-module set is now part of the RULE (conjunct 4), not just of the
// per-block run, so it has to exist before the misclassification check — hence
// the hoist. Reading dist/*.mdk is cheap; the expensive `loadCompiler` stays
// below, after `--list` has had its chance to exit.
const stdlib = loadBrowserModules();
// core/runtime are fed directly, not through the loader, so they are shipped too.
const shippedModules = new Set([...Object.keys(stdlib.extra), 'core', 'runtime']);

const kindMedaka = blocks.filter((b) => KIND_MEDAKA_LABELS.has(b.label));
const misclassified = [];
for (const b of kindMedaka) {
  const rule = ruleSaysRunnable(b.label, b.source, shippedModules);
  if (rule.runnable !== b.renderedRunnable || rule.noted !== b.renderedNote) {
    misclassified.push({ b, rule });
  }
}
const runnable = kindMedaka.filter((b) => b.renderedRunnable);
const notRunnable = kindMedaka.filter((b) => !b.renderedRunnable);

console.log(`guide corpus: ${GUIDE_DIRS.join(' ')}`);
console.log(`  fenced blocks total : ${blocks.length}`);
console.log(`  kind-medaka blocks  : ${kindMedaka.length}  (medaka ${kindMedaka.filter((b) => b.label === 'medaka').length}, medaka-project ${kindMedaka.filter((b) => b.label === 'medaka-project').length}, medaka-nocheck ${kindMedaka.filter((b) => b.label === 'medaka-nocheck').length})`);
console.log(`  runnable partition  : ${runnable.length} runnable / ${notRunnable.length} not`);
console.log('');

if (opts.list) {
  for (const b of runnable) console.log(`  runnable  ${b.id}`);
  for (const b of notRunnable) console.log(`  excluded  ${b.id}  (${ruleSaysRunnable(b.label, b.source, shippedModules).reason})`);
  process.exit(0);
}

if (misclassified.length) {
  console.log('MISCLASSIFIED — the rendered partition and the stated rule disagree:');
  for (const { b, rule } of misclassified) {
    console.log(`  ${b.id}: render says ${b.renderedRunnable ? 'runnable' : 'not runnable'}${b.renderedNote ? ', with a note' : ''}, rule says ${rule.runnable ? 'runnable' : `not runnable${rule.noted ? ', with a note' : ''} (${rule.reason})`}`);
  }
  console.log('');
}

const targets = opts.only ? runnable.filter((b) => b.id === opts.only) : runnable;
if (opts.only && targets.length === 0) die(`--only ${opts.only} matched no runnable block (try --list)`);
if (opts.faultInject && !runnable.some((b) => b.id === opts.faultInject)) {
  die(`--fault-inject ${opts.faultInject} matched no runnable block (try --list)`);
}

const env = {
  ...env0,
  wasmBytes: await loadCompiler(env0.wasm),
  stdlib,
  shippedModules,
};

const work = join(tmpdir(), `guide-wasm-${process.pid}`);
mkdirSync(work, { recursive: true });
process.on('exit', () => { try { rmSync(work, { recursive: true, force: true }); } catch {} });

const results = [];
let done = 0;
// Serial by construction: each example runs the whole WasmGC compiler blob, which
// wants a large stack and a lot of memory; a fan-out here bought nothing but
// flakiness in practice. --jobs is accepted and ignored for forward compat.
for (const b of targets) {
  const r = await checkExample(b, env, work);
  results.push(r);
  done++;
  const tag = { ok: 'ok      ', FAIL: 'FAIL    ', 'RULE-GAP': 'RULE-GAP', 'native-fails': 'NAT-FAIL' }[r.status];
  console.log(`[${String(done).padStart(3)}/${targets.length}] ${tag} ${r.block.id}${r.status === 'ok' ? '' : `  (${r.phase})`}`);
  if (r.status !== 'ok') console.log(`  ${r.detail.split('\n').join('\n  ')}`);
}

const matched = results.filter((r) => r.status === 'ok');
const failed = results.filter((r) => r.status === 'FAIL');
const ruleGaps = results.filter((r) => r.status === 'RULE-GAP');
const nativeFails = results.filter((r) => r.status === 'native-fails');

const listPhases = (rs) => {
  const byPhase = {};
  for (const r of rs) (byPhase[r.phase] ??= []).push(r.block.id);
  for (const [phase, ids] of Object.entries(byPhase)) console.log(`    ${phase}: ${ids.join(', ')}`);
};

console.log('');
console.log(`RESULT over the ${targets.length}-block runnable partition:`);
console.log(opts.runOnly
  ? `  ${matched.length} ran              — compiled and run by the browser's compiler (no native comparison)`
  : `  ${matched.length} matched          — the example SUCCEEDS natively (exit 0) and the browser's wasm path agrees on stdout, stderr and exit code`);
for (const r of matched.filter((r) => r.phase.startsWith('stopped'))) console.log(`    ${r.block.id} ${r.phase}`);
console.log(`  ${failed.length} wasm divergence  — the example works natively and does NOT work on the wasm path`);
if (failed.length) listPhases(failed);
console.log(`  ${nativeFails.length} native failure   — both engines agree byte-for-byte, but the native oracle exits nonzero, so this is not a working example and is NOT counted as matched`);
if (nativeFails.length) listPhases(nativeFails);
console.log(`  ${ruleGaps.length} rule gap         — neither path can run it; the runnable rule should not have called it runnable`);
if (ruleGaps.length) listPhases(ruleGaps);
console.log(`  (${notRunnable.length} kind-medaka blocks are outside the runnable partition by the rule and were not run)`);

// Second axis, over the matched set only: does the output agree with the
// `medaka-expect` fence the guide prints beside the example? "The two engines
// agree with each other" and "the reader gets what the page promised" are
// different claims, and only the second is the guide's actual contract.
const documented = matched.filter((r) => r.documented && r.documented !== 'none');
const docMismatch = documented.filter((r) => r.documented === 'MISMATCH');
console.log('');
console.log(`DOCUMENTED OUTPUT: ${documented.length - docMismatch.length} of ${documented.length} matched blocks carrying a \`medaka-expect\` fence print exactly what the guide says they print`);
for (const r of docMismatch) {
  console.log(`  MISMATCH ${r.block.id}`);
  console.log(`    guide says : ${JSON.stringify(r.block.expect)}`);
  console.log(`    engines say: ${JSON.stringify(r.stdout)}`);
}

if (opts.json) {
  writeFileSync(opts.json, JSON.stringify({
    guideDirs: GUIDE_DIRS,
    totals: { blocks: blocks.length, kindMedaka: kindMedaka.length, runnable: runnable.length, notRunnable: notRunnable.length },
    misclassified: misclassified.map(({ b, rule }) => ({ id: b.id, rendered: b.renderedRunnable, rule })),
    results: results.map((r) => ({ id: r.block.id, status: r.status, phase: r.phase, detail: r.detail, stdout: r.stdout, source: r.block.source, expect: r.block.expect ?? null, documented: r.documented ?? null })),
    excluded: notRunnable.map((b) => ({ id: b.id, reason: ruleSaysRunnable(b.label, b.source, shippedModules).reason })),
  }, null, 2));
  console.log(`\nwrote ${opts.json}`);
}

// Exit nonzero on ANY of the three red states. A wasm divergence and a rule gap
// are both live defects in the guide's "click this and it runs" promise; a
// render/rule disagreement means the two have drifted. None of them is a state
// this harness should report as success.
process.exit(failed.length === 0 && ruleGaps.length === 0 && misclassified.length === 0 ? 0 : 1);
