// docs.spec.mjs — the rendered documentation pages and /search, in Chrome.
//
//   node playground/e2e/tests/docs.spec.mjs <base-url> [quick]
//
// What needs layout, focus or script: axe over one page of each template, sideways
// scrolling, tab stops, and search as a reader uses it. The checks that read HTML
// alone are in playground/site_check.mjs, which pull requests run. lib/run-server-and-tests.mjs
// runs this under SITE=1, since the dev tree has no documentation pages. `quick` is the
// part that docs_quick.mjs runs for a pull request.

import { createRequire } from 'node:module';
import { readFileSync } from 'node:fs';
import { chromium } from 'playwright';

const BASE = (process.argv[2] ?? '').replace(/\/$/, '');
if (!BASE) { console.error('usage: docs.spec.mjs <base-url>'); process.exit(2); }
const AXE = readFileSync(createRequire(import.meta.url).resolve('axe-core/axe.min.js'), 'utf8');
const TAGS = ['wcag2a', 'wcag2aa', 'wcag21a', 'wcag21aa', 'wcag22aa', 'best-practice'];
const QUICK = process.argv[3] === 'quick';
const THEMES = QUICK ? ['light'] : ['light', 'dark'];
const SIZES = QUICK ? [[1300, 850], [320, 256]] : [[1300, 850], [800, 900], [390, 844], [320, 256]];
const PAGES = QUICK ? ['/guide/', '/guide/01-quick-start', '/stdlib/list', '/advanced/effects-7-reference', '/reference/', '/404.html', '/search?q=map', '/search?q=splt'] : ['/guide/', '/guide/01-quick-start', '/stdlib/', '/stdlib/list', '/advanced/effects-7-reference', '/reference/',
  '/reference/syntax', '/reference/errors', '/reference/lint-rules', '/blog/', '/404.html', '/search', '/search?q=map', '/search?q=uuid', '/search?q=splt'];
// Pages another change adds; each is checked from the day it is there.
const MAY_BE_ABSENT = new Set(['/reference/errors', '/reference/lint-rules']);

let failures = 0;
let passes = 0;
const check = (name, ok, detail = '') => {
  if (ok) passes++; else { failures++; console.log(`  FAIL  ${name}${detail === '' ? '' : ` — ${detail}`}`); }
};
const browser = await chromium.launch({ channel: 'chrome' });

// A context that fails any request to another host: no page of ours makes one.
async function open(options, route = '/') {
  const context = await browser.newContext({ colorScheme: 'light', viewport: { width: 1300, height: 850 }, ...options });
  const page = await context.newPage();
  const outside = [];
  await context.route((url) => url.origin !== new URL(BASE).origin, (r) => { outside.push(r.request().url()); return r.abort(); });
  const errors = [];
  page.on('pageerror', (e) => errors.push(String(e)));
  const response = await page.goto(BASE + route, { waitUntil: 'load' });
  return { context, page, outside, errors, status: response.status() };
}
const searched = (page, text) => page.waitForFunction((t) => document.getElementById('search-count')?.textContent.includes(t), text, { timeout: 5000 });

async function templates() {
  for (const colorScheme of THEMES) {
    for (const [width, height] of SIZES) {
      for (const route of PAGES) {
        const where = `${route} at ${width}x${height}, ${colorScheme}`;
        const { context, page, outside, errors, status } = await open({ colorScheme, viewport: { width, height }, bypassCSP: true }, route);
        if (MAY_BE_ABSENT.has(route) && status === 404) { await context.close(); continue; }
        if (route.includes('?q=')) await searched(page, '“');
        await page.waitForTimeout(150);   // docs.js measures which blocks scroll
        const layout = await page.evaluate(() => {
          const blocks = [...document.querySelectorAll('pre, .table-scroll')];
          const scrolls = (e) => e.scrollWidth > e.clientWidth + 1;
          return { wide: document.documentElement.scrollWidth, title: document.querySelector('h1').getBoundingClientRect().top,
            unreachable: blocks.filter((e) => scrolls(e) && !e.hasAttribute('tabindex')).length,
            needless: blocks.filter((e) => !scrolls(e) && e.hasAttribute('tabindex')).length };
        });
        check(`${where}: does not scroll sideways`, layout.wide <= width, `${layout.wide}px`);
        check(`${where}: opens on its title`, layout.title < 130, `${layout.title}px down`);
        check(`${where}: a block is a tab stop when it scrolls, and only then`, layout.unreachable + layout.needless === 0, JSON.stringify(layout));
        check(`${where}: no request leaves the site`, outside.length === 0, outside.join(' '));
        check(`${where}: no script error`, errors.length === 0, errors.join(' '));
        await page.evaluate(AXE);
        const { violations } = await page.evaluate((values) => axe.run(document, { runOnly: { type: 'tag', values } }), TAGS);
        check(`${where}: axe`, violations.length === 0,
          violations.map((v) => `${v.id}: ${v.nodes.slice(0, 3).map((n) => n.target.join(' ')).join(', ')}`).join('; '));
        await context.close();
      }
    }
  }
}

async function keyboard() {
  for (const width of [1300, 390]) {
    const { context, page } = await open({ viewport: { width, height: 850 } }, '/stdlib/list');
    let stops = 0;
    let first;
    do {
      await page.keyboard.press('Tab');
      stops++;
      first = await page.evaluate(() => {
        const e = document.activeElement;
        const box = e.getBoundingClientRect();
        const style = getComputedStyle(e);
        return { inArticle: !!e.closest('article'), name: e.getAttribute('aria-label') || e.id || e.textContent.trim().slice(0, 30),
          seen: box.width > 0 && box.left >= 0 && box.top >= 0 && style.opacity !== '0' && style.outlineStyle !== 'none' };
      });
      check(`tab stop ${stops} at ${width}px (${first.name}) shows that it has focus`, first.seen);
    } while (!first.inArticle && stops < 40);
    check(`at ${width}px the article is at most 30 tab stops in`, stops <= 30, stops);
    await page.goto(`${BASE}/stdlib/list`);
    await page.keyboard.press('Tab');
    await page.keyboard.press('Enter');
    check(`at ${width}px the skip link lands on the article`, await page.evaluate(() => document.activeElement.id) === 'content');
    await context.close();
  }
}

async function search() {
  const query = (page) => new URL(page.url()).searchParams.get('q');
  const firstResult = (page) => page.locator('#search-results a').first().getAttribute('href');
  const { context, page } = await open({}, '/guide/01-quick-start');
  const asked = [];
  page.on('request', (r) => { if (r.url().endsWith('search-index.json')) asked.push(r.url()); });
  await page.focus('#site-search');
  check('search: the index is not fetched on other pages', asked.length === 0);
  await page.keyboard.type('unique');
  await page.keyboard.press('Enter');
  await page.waitForURL('**/search?q=unique');
  await searched(page, 'for “unique”');
  check('search: the header field goes to /search', await firstResult(page) === '/stdlib/list#unique', await firstResult(page));
  check('search: the title names the query', await page.title() === 'unique — Medaka search');
  check('search: the count is a status message', await page.getAttribute('#search-count', 'role') === 'status');

  await page.focus('#q');
  await page.keyboard.press('ControlOrMeta+a');
  await page.keyboard.type('read file', { delay: 20 });
  await searched(page, 'for “read file”');
  check('search: typing changes the results', (await firstResult(page)).endsWith('#readfile'), await firstResult(page));
  check('search: and the address', query(page) === 'read file');
  check('search: and leaves focus in the field', await page.evaluate(() => document.activeElement.id) === 'q');
  await page.locator('#search-results a').first().click();
  await page.waitForURL('**/stdlib/**');
  await page.goBack();
  await searched(page, 'for “read file”');
  check('search: Back from a result shows the same results', await page.inputValue('#q') === 'read file' && (await firstResult(page)).endsWith('#readfile'));
  await page.goBack();
  await searched(page, 'for “unique”');
  check('search: Back again shows the query before', await page.inputValue('#q') === 'unique' && query(page) === 'unique');
  await page.goBack();
  await page.waitForURL('**/guide/01-quick-start');
  check('search: and then the page it started from', true);

  await page.goto(`${BASE}/search?q=${encodeURIComponent('<b>&&')}`);
  await searched(page, '“<b>&&”');
  check('search: a query is shown as text', await page.locator('article b').count() === 0);
  await page.goto(`${BASE}/search?q=${encodeURIComponent('=>')}`);
  await searched(page, '“=>”');
  check('search: a symbol finds its page', await firstResult(page) === '/reference/syntax#lambdas');
  await page.goto(`${BASE}/search?q=splt`);
  await searched(page, 'Did you mean');
  await page.focus('#search-count a');
  await page.keyboard.press('Enter');
  await page.waitForURL('**/search?q=split');
  await searched(page, 'for “split”');
  check('search: a near word in the status message is a link to its search', (await firstResult(page)).endsWith('#split'), await firstResult(page));
  await page.goto(`${BASE}/search`);
  check('search: with no query it points to the lists', await page.locator('#search-help a').count() === 3 && await page.textContent('#search-count') === '');
  await context.close();

  const narrow = await open({ viewport: { width: 390, height: 844 } }, '/guide/');
  await narrow.page.click('.site-nav-menu summary');
  await narrow.page.fill('#site-search-menu', 'sortOn');
  await narrow.page.keyboard.press('Enter');
  await searched(narrow.page, 'for “sortOn”');
  check('search: the menu has the field in a narrow window', (await firstResult(narrow.page)).endsWith('#sorton'));
  await narrow.context.close();

  const still = await open({ javaScriptEnabled: false }, '/guide/');
  await still.page.fill('#site-search', 'map');
  await still.page.keyboard.press('Enter');
  await still.page.waitForURL('**/search?q=map');
  check('search: without script the page links to the library index and the guide',
    await still.page.locator('#search-help a[href="/stdlib/"]').isVisible() && await still.page.locator('#search-help a[href="/guide/"]').isVisible()
      && await still.page.locator('#search-help noscript p').isVisible());
  await still.context.close();

  const broken = await open({}, '/guide/');
  await broken.context.route('**/search-index.json', (r) => r.abort());
  await broken.page.goto(`${BASE}/search?q=map`);
  await searched(broken.page, 'did not load');
  check('search: a missing index is reported, with the lists still there', await broken.page.locator('#search-help').isVisible());
  await broken.context.close();
}

try {
  for (const [name, run] of [['documentation pages', templates], ['keyboard', keyboard], ...(QUICK ? [] : [['search', search]])]) {
    console.log(`Test: ${name}`);
    await run();
  }
} catch (error) {
  failures++;
  console.error(error);
} finally { await browser.close(); }
console.log(failures ? `\n${failures} CHECK(S) FAILED` : `\nALL CHECKS PASSED (${passes})`);
process.exit(failures ? 1 : 0);
