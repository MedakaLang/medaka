#!/usr/bin/env node
// squiggle_test.mjs — feed a known-broken buffer through `analyze`
// (compile.mjs over playground.wasm, as language-worker.js does) and assert that
// diagnostics_map.js maps the check --json line/character ranges onto correct
// CodeMirror-6 absolute {from,to} offsets (the substring under a squiggle).
//
// Usage: node squiggle_test.mjs   (node v24; needs dist/ assets present)
// test/wasm/diff_playground_input.sh runs it.

import { readFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { dirname, join } from 'node:path';

import { loadCompiler, analyze } from './compile.mjs';
import { diagnosticsFromFiles, lineStarts, lcToOffset, problemList, problemCount, explanationUrl, UNEXPLAINED } from './diagnostics_map.js';
import { TEXT_EXAMPLES } from './animation_examples.mjs';

const __dirname = dirname(fileURLToPath(import.meta.url));
const wasm   = await loadCompiler(join(__dirname, 'dist', 'playground.wasm'));
const stdlib = {
  runtime: readFileSync(join(__dirname, 'dist', 'runtime.mdk'), 'utf8'),
  core:    readFileSync(join(__dirname, 'dist', 'core.mdk'), 'utf8'),
};

let pass = 0, fail = 0;
const ok = (n) => { console.log('  PASS: ' + n); pass++; };
const no = (n, d) => { console.error('  FAIL: ' + n + (d ? '\n        ' + d : '')); fail++; };

console.log('\n=== Stage-S2 squiggle round-trip ===\n');

// ── pure-mapping unit checks (deterministic, no wasm) ─────────────────────────
{
  const src = 'abc\ndefgh\nij';
  const st = lineStarts(src);
  ok('lineStarts: ' + JSON.stringify(st) + (JSON.stringify(st) === '[0,4,10]' ? '' : ' MISMATCH'));
  if (JSON.stringify(st) !== '[0,4,10]') fail++;
  // line1 char2 = 'f' at absolute offset 6
  const off = lcToOffset(src, st, 1, 2);
  if (off === 6 && src[off] === 'f') ok('lcToOffset(1,2) → 6 (=\'f\')');
  else no('lcToOffset(1,2)', 'got ' + off + ' (char ' + JSON.stringify(src[off]) + ')');
  // character past EOL clamps to line end
  const clamped = lcToOffset(src, st, 0, 99);
  if (clamped === 3) ok('lcToOffset clamps past-EOL char to line end');
  else no('lcToOffset clamp', 'got ' + clamped);
  // a synthetic diagnostic maps to the exact substring
  const files = [{ file: 'x', diagnostics: [
    { message: 'm', severity: 1, range: { start: { line: 1, character: 1 }, end: { line: 1, character: 4 } } },
  ] }];
  const [d] = diagnosticsFromFiles(src, files);
  if (d.from === 5 && d.to === 8 && src.slice(d.from, d.to) === 'efg')
    ok('diagnosticsFromFiles → substring "' + src.slice(d.from, d.to) + '"');
  else no('diagnosticsFromFiles substring', JSON.stringify(d) + ' slice=' + JSON.stringify(src.slice(d.from, d.to)));
}

// ── real analyze round-trip: type error on line 1 ─────────────────────────────
{
  const source = 'main = println (1 + "hello")\n';
  const r = await analyze(source, { wasm, stdlib });
  if (r.ok) { no('type-error program analyzed ok (expected diagnostics)'); }
  else {
    const files = r.diagnostics && r.diagnostics.files;
    const raw = files && files[0] && files[0].diagnostics && files[0].diagnostics[0];
    if (!raw) { no('no diagnostic produced', JSON.stringify(r.diagnostics).slice(0, 200)); }
    else {
      ok('analyze produced diagnostic: ' + JSON.stringify(raw.message).slice(0, 70));
      const diags = diagnosticsFromFiles(source, files);
      const d = diags[0];
      // Offsets must be in-bounds, ordered, and land inside the source.
      if (d.from >= 0 && d.to <= source.length && d.from <= d.to)
        ok('CM6 offsets in-bounds & ordered: {from:' + d.from + ',to:' + d.to + '}');
      else no('offsets out of bounds/order', JSON.stringify(d));
      const span = source.slice(d.from, d.to);
      ok('squiggle span = ' + JSON.stringify(span) + ' (severity ' + d.severity + ')');
      if (d.severity === 'error') ok('severity 1 → "error"');
      else no('severity map', 'got ' + d.severity);
      // The reported range should be non-empty on a real type error.
      if (d.to > d.from) ok('non-empty squiggle span');
      else no('empty span', JSON.stringify(d));
    }
  }
}

// ── the compiler's help line reaches the editor and the page's list ───────────
{
  const source = 'main = printn "hi"\n';
  const files = (await analyze(source, { wasm, stdlib })).diagnostics.files;
  const help = 'help: did you mean `print`?';
  const [d] = diagnosticsFromFiles(source, files);
  if (d.message.endsWith('\n' + help)) ok('editor message ends with ' + JSON.stringify(help));
  else no('help line in the editor message', JSON.stringify(d.message));
  const problems = problemList(source, files);
  if (problems.length === 1 && problems[0].line === 1 && 'help: ' + problems[0].help === help)
    ok('problem list has the place and the help');
  else no('problem list', JSON.stringify(problems));
  // The column is `medaka check`'s, from 0: `printn` starts at column 7.
  if (problems[0].column === 7) ok('the column counts from 0, as the CLI does');
  else no('column', JSON.stringify(problems[0]));
  if (explanationUrl(problems[0].code) === '/reference/errors#r-unbound') ok('the code links to its entry');
  else no('explanation link', JSON.stringify(problems[0]));
  if (problemCount(problems) === '1 error' && problemCount([]) === 'no problems') ok('problemCount wording');
  else no('problemCount', problemCount(problems));
}

// ── every code the page links has an entry, and the rest are listed ───────────
// The registry and its "printable" statuses are read as test/error_page_test.mdk
// reads them; that gate holds the page to the registry.
{
  const read = (rel) => readFileSync(join(__dirname, '..', rel), 'utf8');
  const registry = read('compiler/DIAGNOSTIC-CODES-DESIGN.md')
    .split('<!-- registry:begin -->')[1].split('<!-- registry:end -->')[0];
  const codes = [...registry.matchAll(/^\| *`([A-Z0-9-]+)` *\| *(?:live|runtime) *\|/gm)].map((m) => m[1]);
  const entries = new Set([...read('docs/reference/errors.md').matchAll(/^### `([A-Z0-9-]+)`$/gm)].map((m) => m[1]));
  const without = codes.filter((c) => !entries.has(c)).sort();
  if (codes.length > 150 && JSON.stringify(without) === JSON.stringify([...UNEXPLAINED].sort()))
    ok(`${entries.size} codes have an entry; the ${without.length} without one get no link`);
  else no('UNEXPLAINED in diagnostics_map.js', 'codes with no entry: ' + without.join(' '));
  const none = [explanationUrl(''), explanationUrl('T-RESIDUAL')];
  if (none.every((u) => u === null)) ok('no link without a code or an entry');
  else no('a link with nowhere to go', JSON.stringify(none));
}

// ── the example programs compile, and the first one's comment tells the truth ──
{
  for (const [id, source] of Object.entries(TEXT_EXAMPLES)) {
    const r = await analyze(source, { wasm, stdlib });
    if (r.ok) ok('example ' + id + ' has no problems');
    else no('example ' + id, JSON.stringify(r.diagnostics).slice(0, 200));
  }
  const edited = TEXT_EXAMPLES.effects.replace(/^( *)--(?=println)/m, '$1'); // only the `--`
  const [p] = problemList(edited, (await analyze(edited, { wasm, stdlib })).diagnostics.files);
  const line = edited.split('\n')[p.line - 1];
  if (line.includes('println "adding ') && p.message === 'performs <Stdout> where only <> is allowed')
    ok('the edit it proposes is reported at line ' + p.line);
  else no('the edit the effects example proposes', JSON.stringify(p));
}

// ── clean program → zero diagnostics ──────────────────────────────────────────
{
  const r = await analyze('main = println (1 + 2)\n', { wasm, stdlib });
  if (r.ok) ok('clean program → ok:true (no squiggles)');
  else no('clean program produced diagnostics', JSON.stringify(r.diagnostics).slice(0, 150));
}

console.log('\n=== ' + pass + ' pass / ' + fail + ' fail ===\n');
process.exit(fail > 0 ? 1 : 0);
