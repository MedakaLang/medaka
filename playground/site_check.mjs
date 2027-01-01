// site_check.mjs — static checks over rendered pages of the site, as one tree.
//
//   node playground/site_check.mjs <site-dir> [--complete]
//
// guide_render_test.mjs grades one doc set's render against its source; this
// reads the HTML of every doc set together, and so sees the links between them
// and the properties every page must have. build_site.sh runs it with --complete
// over the whole deploy tree; test/diff_compiler_guide_render.sh runs it over the
// doc sets it renders. It opens no browser: what needs layout, such as whether a
// block scrolls, is out of its reach.
//
// Exit 0 = every check passed. Exit 1 = at least one failed (each printed).

import { existsSync, readdirSync, readFileSync, statSync } from 'node:fs';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';

import { decodeEntities } from './render_docs.mjs';
import { siteNav } from './site_shell.mjs';

const REPO_ROOT = resolve(dirname(fileURLToPath(import.meta.url)), '..');
// The header's links, the theme control and the menu; more than this before the
// article and a keyboard user is made to walk through a list on every page.
const MAX_STOPS_BEFORE_ARTICLE = 30;
const SECTIONS = ['guide', 'advanced', 'stdlib', 'reference', 'blog'];

const textOf = (html) => decodeEntities(html.replace(/<[^>]*>/g, '')).replace(/\s+/g, ' ').trim();

// The faults of one documentation page that can be read off its own HTML.
export function pageFaults(html, navLabels) {
  const faults = [];
  const expect = (ok, what) => { if (!ok) faults.push(what); };
  const head = html.slice(0, html.indexOf('</head>'));
  const [before, article = ''] = html.split(/<article\b[^>]*>/);

  expect(/<html lang="en">/.test(html), 'has no lang');
  expect(/<title>[^<]+<\/title>/.test(head), 'has no title');
  expect(/<link rel="canonical" href="https:\/\/[^"]+">/.test(head), 'has no canonical link');
  expect(/<meta name="description" content="[^"]+">/.test(head), 'has no description');
  expect(/<link rel="icon" /.test(head), 'declares no icon');
  expect(/<link rel="alternate" type="text\/markdown" href="[^"]+\.md">/.test(head), 'names no Markdown copy');
  expect(head.indexOf('localStorage') !== -1 && head.indexOf('localStorage') < head.indexOf('rel="stylesheet"'),
    'does not set the theme before its stylesheets');

  // The title is the first thing in the article, and little comes before it.
  expect(/^\s*(?:<!--[^>]*-->\s*)*<h1\b/.test(article), 'does not open on its title');
  expect((article.match(/<h1\b/g) ?? []).length === 1, 'does not have exactly one h1');
  const stops = (before.match(/<(?:a\s[^>]*href|button|select|summary|input|textarea)\b|tabindex="0"/g) ?? []).length;
  expect(stops <= MAX_STOPS_BEFORE_ARTICLE, `has ${stops} tab stops before the article`);
  const ids = new Set([...html.matchAll(/\sid="([^"]+)"/g)].map((m) => m[1]));
  expect(ids.size === [...html.matchAll(/\sid="([^"]+)"/g)].length, 'repeats an id');
  const skips = [...html.matchAll(/<a class="skip-link" href="#([^"]+)"/g)].map((m) => m[1]);
  expect(skips[0] === 'content' && /<article id="content" tabindex="-1">/.test(html), 'has a skip link that does not land on the article');
  for (const id of skips) expect(ids.has(id), `has a skip link to #${id}, which is not there`);

  // Names: a heading is its own text, and everything operable says what it is.
  for (const [, level, body] of article.matchAll(/<h([1-6])\b[^>]*>([\s\S]*?)<\/h\1>/g)) {
    expect(!/class="anchor"|aria-label/.test(body), `h${level} "${textOf(body)}" has a link in its name`);
  }
  for (const [, label] of html.matchAll(/<a class="anchor"[^>]*?(?:aria-label="([^"]*)")?>/g)) {
    expect(/^Link to section ./.test(label ?? ''), `has a permalink named "${label ?? ''}"`);
  }
  for (const [tag] of html.matchAll(/<iframe\b[^>]*>/g)) expect(/\stitle="[^"]+"/.test(tag), 'has an iframe with no title');
  for (const [tag] of html.matchAll(/<img\b[^>]*>/g)) expect(/\salt="/.test(tag), 'has an image with no alt');
  for (const [, id] of html.matchAll(/aria-labelledby="([^"]+)"/g)) expect(ids.has(id), `is labelled by #${id}, which is not there`);

  // Output says it is output. Tables scroll in a region with a name.
  const outputs = (html.match(/<div class="codeblock kind-output"/g) ?? []).length;
  const captions = (html.match(/<p class="codeblock-caption">Output<\/p>/g) ?? []).length;
  expect(outputs === captions, `has ${outputs} output block(s) and ${captions} caption(s)`);
  const tables = (html.match(/<table>/g) ?? []).length;
  const regions = (html.match(/<div class="table-scroll" data-scroll-role="region" data-scroll-label="[^"]+" tabindex="0" role="region" aria-label="[^"]+">\n<table>/g) ?? []).length;
  expect(tables === regions, `has ${tables} table(s) and ${regions} scrolling region(s)`);
  for (const [tag] of html.matchAll(/<pre\b[^>]*tabindex[^>]*>/g)) {
    expect(/role="group" aria-label="[^"]+"/.test(tag), 'has a code block that is a tab stop with no name');
  }

  // Cloudflare rewrites `name@host` in HTML outside an email_off region.
  const open = html.replace(/<!--email_off-->[\s\S]*?<!--\/email_off-->/g, '');
  const email = open.match(/[\w.+-]+@[\w-]+\.[\w.]+/);
  expect(!email, `has "${email?.[0]}" where Cloudflare would rewrite it as an email address`);

  return [...faults, ...navFaults(html, navLabels)];
}

function navFaults(html, navLabels) {
  const navs = [...html.matchAll(/<nav[^>]*aria-label="Site">([\s\S]*?)<\/nav>/g)];
  const wrong = navs.map(([, nav]) => [...nav.matchAll(/<a\b[^>]*>([^<]*)<\/a>/g)].map((m) => m[1]))
    .filter((labels) => labels.join() !== navLabels.join()).map((labels) => `has the site navigation ${labels.join(', ')}`);
  if (navs.length !== 2) wrong.push(`has ${navs.length} copies of the site navigation, not 2`);
  // The search form, in the header and in the menu, each field with its own label.
  const forms = [...html.matchAll(/<form class="site-search" role="search" action="(?:\.\.)?\/search" method="get">\n<label [^>]*for="([^"]+)">[^<]+<\/label>\n<input type="search" id="([^"]+)" name="q"/g)];
  if (forms.length !== 2 || !forms.every(([, label, id]) => label === id)) wrong.push(`has ${forms.length} labelled search form(s), not 2`);
  return wrong;
}

// The faults of the front page, index.html with its site comments filled in.
export function frontPageFaults(html, navLabels) {
  const faults = [];
  const expect = (ok, what) => { if (!ok) faults.push(what); };
  const head = html.slice(0, html.indexOf('</head>'));
  expect(!/<!-- site-/.test(html), 'was not filled in');
  expect(head.indexOf('localStorage') !== -1 && head.indexOf('localStorage') < head.indexOf('rel="stylesheet"'),
    'does not set the theme before its stylesheets');
  expect(head.indexOf('type="importmap"') < head.indexOf('type="module"'), 'has a module script before its import map');
  expect((html.match(/<h1\b/g) ?? []).length === 1, 'does not have exactly one h1');
  const ids = [...html.matchAll(/\sid="([^"]+)"/g)].map((m) => m[1]);
  expect(new Set(ids).size === ids.length, 'repeats an id');
  const skip = html.match(/<body>[\s\S]*?<a [^>]*href="([^"]*)"/)?.[1];
  expect(skip?.startsWith('#') && ids.includes(skip.slice(1)), 'does not open on a skip link that lands somewhere');
  expect(/<footer class="site-footer">[\s\S]*\/commit\/[0-9a-f]{40}"/.test(html), 'does not name the commit it was built from');
  return [...faults, ...navFaults(html, navLabels)];
}

// Every page of the tree, and the links between them.
export function siteFaults(site, { complete = false } = {}) {
  const faults = [];
  const navLabels = siteNav(REPO_ROOT).map((i) => i.label);
  const sections = SECTIONS.filter((s) => existsSync(join(site, s, 'index.html')));
  if (complete) for (const s of SECTIONS) if (!sections.includes(s)) faults.push(`/${s}/: is missing`);

  const pages = new Map();
  for (const section of sections) {
    for (const f of readdirSync(join(site, section)).filter((n) => n.endsWith('.html')).sort()) {
      const html = readFileSync(join(site, section, f), 'utf8');
      const name = f === 'index.html' ? '' : f.replace(/\.html$/, '');
      pages.set(`/${section}/${name}`, {
        html, md: join(site, section, f.replace(/\.html$/, '.md')),
        ids: new Set([...html.matchAll(/\sid="([^"]+)"/g)].map((m) => m[1])),
      });
    }
  }

  const titles = new Map();
  const report = (path, what) => faults.push(`${path}: ${what}`);
  let links = 0;
  // `href` as written on the page at `path`; null for one that leaves the tree.
  const target = (path, href) => {
    if (/^[a-z][a-z0-9+.-]*:|^\/\//i.test(decodeEntities(href))) return null;
    const url = new URL(decodeEntities(href), `https://site${path}`);
    const section = url.pathname.split('/')[1];
    if (!complete && !(sections.includes(section) && url.pathname.split('/').length > 2)) return null;
    return url;
  };
  for (const [path, page] of pages) {
    for (const f of pageFaults(page.html, navLabels)) report(path, f);
    const title = page.html.match(/<title>([^<]*)<\/title>/)?.[1];
    if (titles.has(title)) report(path, `shares the title "${title}" with ${titles.get(title)}`);
    titles.set(title, path);

    for (const [, href] of page.html.matchAll(/<(?:a|link|img|script)\b[^>]*?\s(?:href|src)="([^"]*)"/g)) {
      const url = target(path, href);
      if (url === null) continue;
      links++;
      const to = pages.get(url.pathname);
      if (to) {
        const id = decodeURIComponent(url.hash.slice(1));
        if (id && !to.ids.has(id)) report(path, `links to ${url.pathname}#${id}, and that page has no such section`);
      } else if (/\.html$/.test(url.pathname)) report(path, `links to ${url.pathname}, which redirects; drop the .html`);
      else {
        const file = join(site, url.pathname);
        const there = existsSync(file) && (!statSync(file).isDirectory() || existsSync(join(file, 'index.html')));
        if (!there) report(path, `links to ${url.pathname}, which is not in the site`);
      }
    }

    if (!existsSync(page.md)) { report(path, 'has no Markdown copy'); continue; }
    const md = readFileSync(page.md, 'utf8').replace(/^(\s*(?:>\s?)*)(```+|~~~+)[\s\S]*?^\s*(?:>\s?)*\2`*\s*$/gm, '').replace(/(`+)(?!`)[\s\S]*?[^`]\1(?!`)/g, '');
    for (const [, href] of md.matchAll(/\]\(([^()\s]+)/g)) {
      if (!/^(?:https?:\/\/|#)/.test(href)) report(path, `has a Markdown copy with the relative link ${href}`);
      const own = href.match(/^https:\/\/medaka-lang\.dev(\/[^#]*)\.md(?:#(.*))?$/);
      if (own && sections.includes(own[1].split('/')[1])
          && !pages.has(own[1].replace(/\/index$/, '/'))) report(path, `has a Markdown copy linking to ${own[1]}.md, which is not there`);
    }
  }

  if (complete) {
    const front = readFileSync(join(site, 'index.html'), 'utf8');
    for (const f of frontPageFaults(front, navLabels)) report('/', f);
    for (const [, href] of front.matchAll(/<(?:a|link|img|script)\b[^>]*?\s(?:href|src)="([^"#]*)"/g)) {
      const url = target('/', href);
      if (url && !pages.has(url.pathname) && !existsSync(join(site, url.pathname))) report('/', `links to ${url.pathname}, which is not in the site`);
    }
    const notFound = readFileSync(join(site, '404.html'), 'utf8');
    const title = notFound.match(/<title>([^<]*)<\/title>/)?.[1] ?? '';
    if (!/not found/i.test(title) || titles.has(title)) report('/404.html', `is titled "${title}"`);
    if (/<!-- site-/.test(notFound)) report('/404.html', 'was not filled in');
    for (const [, href] of notFound.matchAll(/\s(?:href|src)="([^"]*)"/g)) {
      if (!/^(?:https:\/\/|\/|#)/.test(href)) report('/404.html', `has the relative address ${href}; it is served at any depth`);
    }
    for (const f of ['search.html', 'search.js', 'search_rank.mjs', 'search-index.json', 'llms.txt']) {
      if (!existsSync(join(site, f))) faults.push(`/${f}: is missing`);
    }
    const map = readFileSync(join(site, 'sitemap.xml'), 'utf8');
    for (const [path, page] of pages) {
      const hidden = /<meta name="robots" content="noindex">/.test(page.html);
      if (map.includes(`<loc>https://medaka-lang.dev${path}</loc>`) === hidden) report(path, hidden ? 'is noindex and in the sitemap' : 'is not in the sitemap');
      if (!/<footer class="site-footer">[\s\S]*\/commit\/[0-9a-f]{40}"/.test(page.html)) report(path, 'does not name the commit it was built from');
    }
  }
  return { faults, pages: pages.size, links };
}

if (process.argv[1] && resolve(process.argv[1]) === resolve(fileURLToPath(import.meta.url))) {
  const [site, flag] = process.argv.slice(2);
  if (!site || (flag && flag !== '--complete')) { console.error('usage: site_check.mjs <site-dir> [--complete]'); process.exit(2); }
  const { faults, pages, links } = siteFaults(resolve(site), { complete: flag === '--complete' });
  for (const f of faults.slice(0, 60)) console.error(`FAIL  ${f}`);
  if (faults.length > 60) console.error(`      … and ${faults.length - 60} more`);
  if (pages === 0) { console.error('FAIL  no documentation pages found'); process.exit(1); }
  if (faults.length) { console.error(`site_check: ${faults.length} fault(s) on ${pages} page(s)`); process.exit(1); }
  console.log(`site_check: ${pages} page(s), ${links} link(s) between them, no faults`);
}
