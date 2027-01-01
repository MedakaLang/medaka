// build_sitemap.mjs — write <site>/sitemap.xml from the assembled site.
//
//   node playground/build_sitemap.mjs <site-dir>
//
// A page is listed at the address it declares as canonical, so the map cannot
// name one that is not there; a page marked noindex is left out. The front page
// is the playground, which is not rendered from a doc set, and is named here.

import { readdirSync, readFileSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';

const site = process.argv[2];
if (!site) { console.error('usage: build_sitemap.mjs <site-dir>'); process.exit(2); }

const urls = new Set(['https://medaka-lang.dev/']);
for (const file of readdirSync(site, { recursive: true }).filter((f) => f.endsWith('.html')).sort()) {
  const html = readFileSync(join(site, file), 'utf8');
  const canonical = html.match(/<link rel="canonical" href="([^"]+)">/)?.[1];
  if (canonical && !/<meta name="robots" content="noindex">/.test(html)) urls.add(canonical);
}
writeFileSync(join(site, 'sitemap.xml'),
  '<?xml version="1.0" encoding="UTF-8"?>\n<urlset xmlns="http://www.sitemaps.org/schemas/sitemap/0.9">\n'
  + [...urls].map((u) => `<url><loc>${u}</loc></url>\n`).join('') + '</urlset>\n');
console.log(`sitemap.xml: ${urls.size} page(s)`);
