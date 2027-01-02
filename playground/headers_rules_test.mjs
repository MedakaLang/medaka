// headers_rules_test.mjs — which paths receive COOP/COEP under playground/_headers.
// Usage: node playground/headers_rules_test.mjs
// test/wasm_host_probes_test.mdk runs it.
import { createRequire } from 'node:module';
import { fileURLToPath } from 'node:url';
import { dirname, join, posix } from 'node:path';
import { readFileSync } from 'node:fs';
const require = createRequire(import.meta.url);
const { loadRules, headersFor } = require('./headers_rules.cjs');
const rules = loadRules(join(dirname(fileURLToPath(import.meta.url)), '_headers'));
const get = (p, n) => headersFor(rules, p).filter(([k]) => k === n).map(([, v]) => v);
let bad = 0;
const check = (name, ok) => { console.log((ok ? 'PASS ' : 'FAIL ') + name); if (!ok) bad++; };
for (const p of ['/', '/index.html'])
  check(`${p} gets COOP+COEP`, get(p, 'Cross-Origin-Opener-Policy').join() === 'same-origin'
    && get(p, 'Cross-Origin-Embedder-Policy').join() === 'require-corp');
for (const p of ['/worker.js', '/compiler-worker.js', '/language-worker.js'])
  check(`${p} gets COEP`, get(p, 'Cross-Origin-Embedder-Policy').join() === 'require-corp');
// WebKit refuses a module worker's static import that lacks COEP, so every module
// the module workers reach, transitively, is derived here rather than listed.
const here = dirname(fileURLToPath(import.meta.url));
const seen = new Set();
const walk = (rel) => {
  if (seen.has(rel)) return;
  seen.add(rel);
  const src = readFileSync(join(here, rel), 'utf8');
  for (const m of src.matchAll(/^\s*import\s[^'"]*['"](\.{1,2}\/[^'"]+)['"]/gm))
    walk(posix.normalize(posix.join(posix.dirname(rel), m[1])));
};
for (const w of ['main.js', 'worker.js', 'compiler-worker.js', 'language-worker.js']) walk(w);
check('the module workers import something', seen.size > 2);
for (const rel of seen)
  check(`/${rel} gets COEP (module graph import)`, get('/' + rel, 'Cross-Origin-Embedder-Policy').join() === 'require-corp');
for (const p of ['/blog/pds', '/blog/index.html', '/guide/00-introduction.html', '/advanced/index.html', '/stdlib/index.html', '/dist/x.mdk',
  '/guide/index.md', '/theme.css', '/site.css', '/docs.js'])
  check(`${p} gets neither`, get(p, 'Cross-Origin-Opener-Policy').length === 0
    && get(p, 'Cross-Origin-Embedder-Policy').length === 0);
for (const p of ['/guide/03-functions.md', '/advanced/index.md', '/stdlib/async.task.md', '/reference/syntax.md', '/blog/pds.md'])
  check(`${p} is served as Markdown`, get(p, 'Content-Type').join() === 'text/markdown; charset=utf-8');
// Cloudflare compresses only the types on its list, and the default for these
// extensions, application/octet-stream, is not on it.
for (const p of ['/dist/core.mdk', '/dist/crypto/sha256.mdk', '/dist/core.mdki', '/dist/compiler_fingerprint.txt'])
  check(`${p} is served as text, so compressed`, get(p, 'Content-Type').join() === 'text/plain; charset=utf-8');
for (const p of ['/', '/index.html', '/worker.js', '/blog/pds', '/guide/00-introduction.html', '/dist/x.mdk'])
  console.log(p, '->', JSON.stringify(headersFor(rules, p)));
process.exit(bad ? 1 : 0);
