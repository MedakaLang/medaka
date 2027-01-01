// docs_quick.mjs — tests/docs.spec.mjs over one page of each documentation template,
// in one theme and two widths, for a pull request. Nightly runs all of it.
//
//   node playground/e2e/docs_quick.mjs <dir>
//
// <dir> holds the sets rendered by playground/build_guide.sh and the like
// (guide/, stdlib/, …). This adds the files of playground/build_site.sh that those
// pages and /search load, so it needs no wasm build. test/diff_compiler_guide_render.sh
// runs it.

import { execFileSync, spawn } from 'node:child_process';
import { copyFileSync } from 'node:fs';
import { createServer } from 'node:net';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { startServer } from './lib/server.mjs';

const HERE = dirname(fileURLToPath(import.meta.url));
const PLAYGROUND = join(HERE, '..');
if (!process.argv[2]) { console.error('usage: docs_quick.mjs <dir>'); process.exit(2); }
const site = resolve(process.argv[2]);

const node = (...args) => execFileSync(process.execPath, args, { stdio: 'inherit' });
for (const page of ['404.html', 'search.html']) {
  node(join(PLAYGROUND, 'render_docs.mjs'), '--fill', join(PLAYGROUND, page), join(site, page));
}
// The front page is the playground, which is not built here; the server wants one.
copyFileSync(join(site, '404.html'), join(site, 'index.html'));
for (const file of ['theme.css', 'site.css', 'docs.js', 'search.js', 'search_rank.mjs', 'favicon.svg']) {
  copyFileSync(join(PLAYGROUND, file), join(site, file));
}
node(join(PLAYGROUND, 'build_search_index.mjs'), site);

const port = await new Promise((done) => {
  const probe = createServer().listen(0, '127.0.0.1', () => {
    const { port: free } = probe.address();
    probe.close(() => done(free));
  });
});
const server = await startServer(port, site);
try {
  process.exitCode = await new Promise((done) => {
    spawn(process.execPath, [join(HERE, 'tests', 'docs.spec.mjs'), server.url, 'quick'], { stdio: 'inherit' })
      .on('exit', (code) => done(code ?? 1));
  });
} finally { await server.stop(); }
