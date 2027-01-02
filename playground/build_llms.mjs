// build_llms.mjs — write <site>/llms.txt: what Medaka is in a line, and where the
// Markdown copies of the pages to read first are. https://llmstxt.org
//
//   node playground/build_llms.mjs <site-dir>
//
// Read off the rendered site, so that it can only name pages that are there and
// follows the guide's own order.

import { existsSync, readFileSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';

const SITE_URL = 'https://medaka-lang.dev';

export function llmsText(site) {
  const has = (page) => existsSync(join(site, `${page}.md`));
  const first = [
    ['guide/one-page', 'Medaka in one page', 'the syntax and library names for a first program'],
    ['reference/syntax', 'Syntax', 'every construct, with an example'],
    ['stdlib/index', 'Library index', 'every module, by what it is for; one module\'s page is `stdlib/<module>.md`'],
    ['stdlib/all-names', 'Names by module', 'every name with its type; large, so prefer a module\'s page'],
    ['reference/errors', 'Error messages', 'what each error code means, and what to change'],
    ['reference/lint-rules', 'Lint rules', 'what `medaka lint` reports'],
  ].filter(([page]) => page !== 'guide/one-page' || has(page));
  for (const [page] of first) if (!has(page)) throw new Error(`${page}.md is not in the site`);
  const chapters = [...readFileSync(join(site, 'guide/index.md'), 'utf8').matchAll(/^[-*] (\[[^\]]+\]\((\S+)\))/gm)]
    .filter(([, , url]) => !url.endsWith('/guide/one-page.md')).map(([, link]) => `- ${link}`);
  if (chapters.length === 0) throw new Error('guide/index.md lists no chapters');
  const advanced = [...readFileSync(join(site, 'advanced/index.md'), 'utf8').matchAll(/^[-*] (\[[^\]]+\]\(\S+\))/gm)]
    .map(([, link]) => `- ${link}`);
  if (advanced.length === 0) throw new Error('advanced/index.md lists no pages');
  return '# Medaka\n\n'
    + '> Medaka is a strict functional language with type inference, higher-kinded type classes (called interfaces) and row-polymorphic effects, which track I/O and have no handlers. It is experimental (0.1.0 preview).\n\n'
    + `## Reference\n\n${first.map(([page, title, what]) => `- [${title}](${SITE_URL}/${page}.md): ${what}`).join('\n')}\n\n`
    + `## Guide\n\n${chapters.join('\n')}\n\n`
    + `## Advanced\n\n${advanced.join('\n')}\n`;
}

if (process.argv[1]?.endsWith('build_llms.mjs')) {
  const site = process.argv[2];
  if (!site) { console.error('usage: build_llms.mjs <site-dir>'); process.exit(2); }
  const text = llmsText(site);
  writeFileSync(join(site, 'llms.txt'), text);
  console.log(`llms.txt: ${text.match(/^- /gm).length} links`);
}
