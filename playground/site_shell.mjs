// site_shell.mjs — the parts every page of medaka-lang.dev shares: the site
// navigation, the theme start-up script, the theme control and the footer.
// render_docs.mjs builds the documentation pages from them, and fills in the
// hand-written ones, index.html and 404.html. site.css is their stylesheet.

import { execFileSync } from 'node:child_process';
import { existsSync, readFileSync } from 'node:fs';
import { join } from 'node:path';

export const escapeHtml = (s) =>
  s.replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;')
   .replace(/"/g, '&quot;').replace(/'/g, '&#39;');

export const REPO = 'https://github.com/MedakaLang/medaka';

// The same items in the same order on every page, the front page included.
// `path` is relative to the site's root; `section` is the doc set it opens.
export function siteNav(repoRoot) {
  // The install page is a guide page. Until the guide has one, the README's
  // section is the only set of instructions there is.
  const install = existsSync(join(repoRoot, 'docs', 'guide', 'install.md'));
  return [
    { label: 'Playground', path: '' },
    { label: 'Guide', path: 'guide/', section: 'guide' },
    { label: 'Library', path: 'stdlib/', section: 'stdlib' },
    { label: 'Reference', path: 'reference/', section: 'reference' },
    { label: 'Advanced', path: 'advanced/', section: 'advanced' },
    { label: 'Blog', path: 'blog/', section: 'blog' },
    install ? { label: 'Install', path: 'guide/install' } : { label: 'Install', url: `${REPO}#install` },
    { label: 'GitHub', url: REPO },
  ];
}

// Runs in <head>, before anything is painted, so a reader who chose a theme
// never sees the other one. Storage can be switched off; then the system decides.
export const THEME_INIT =
  `try{var t=localStorage.getItem('medaka-theme');`
  + `if(t==='light'||t==='dark')document.documentElement.dataset.theme=t}catch(e){}`;

// `root` is the href of the site's root from the page: '../' for a page of a doc
// set, '/' for 404.html, which is served at any address. `stylesheet` is the
// page's own, if it has one.
export function headLinks(root, stylesheet = null) {
  return `<link rel="icon" href="${root}favicon.svg" type="image/svg+xml">\n`
    + `<meta name="theme-color" media="(prefers-color-scheme: light)" content="#f2f5f9">\n`
    + `<meta name="theme-color" media="(prefers-color-scheme: dark)" content="#181f30">\n`
    + `<script>${THEME_INIT}</script>\n`
    + `<link rel="stylesheet" href="${root}theme.css">\n`
    + `<link rel="stylesheet" href="${root}site.css">\n`
    + (stylesheet === null ? '' : `<link rel="stylesheet" href="${escapeHtml(stylesheet)}">\n`)
    + `<script type="module" src="${root}docs.js"></script>`;
}

// `here` is the page's own path from the site's root ('guide/install'), which
// marks the page's item, and its doc set's. `search` is false on /search, which is
// the field.
export function siteHeader({ root, repoRoot, here = null, search = true }) {
  const section = here === null ? null : here.split('/')[0];
  const items = siteNav(repoRoot).map((item) => {
    const current = here === null ? ''
      : item.path === here ? ' aria-current="page"'
      : item.section === section ? ' aria-current="true"' : '';
    return `<li><a href="${escapeHtml(item.url ?? root + item.path)}"${current}>${item.label}</a></li>`;
  }).join('\n');
  // An ordinary form that requests /search?q=…; it needs no script here.
  const searchForm = !search ? '' : `<form class="site-search" role="search" action="${root}search" method="get">
<label class="visually-hidden" for="site-search">Search the documentation</label>
<input type="search" id="site-search" name="q" autocomplete="off" autocapitalize="none" spellcheck="false">
<button type="submit">Search</button>
</form>
`;
  const themeControl = (id) => `<div class="theme-control" hidden>
<label class="visually-hidden" for="${id}">Theme</label>
<select id="${id}">
<option value="system">System theme</option>
<option value="light">Light theme</option>
<option value="dark">Dark theme</option>
</select>
</div>`;
  // The list and the theme control are there twice, in the row and in a menu, and
  // the stylesheet shows one of each: a closed <details> cannot be opened from a
  // stylesheet.
  return `<header class="site-nav">
<a class="site-home" href="${root}"><img src="${root}favicon.svg" alt="" width="24" height="24"><span>Medaka</span></a>
<nav class="site-nav-links" aria-label="Site">
<ul>
${items}
</ul>
</nav>
<div class="site-nav-tools">
${searchForm}${themeControl('theme-select')}
<details class="site-nav-menu">
<summary>Menu</summary>
<div class="site-menu-panel">
<nav aria-label="Site">
<ul>
${items}
</ul>
</nav>
${themeControl('theme-select-menu')}
</div>
</details>
</div>
</header>`;
}

const MONTHS = ['January', 'February', 'March', 'April', 'May', 'June', 'July',
  'August', 'September', 'October', 'November', 'December'];
export const longDate = (iso) => {
  const [y, m, d] = iso.split('-').map(Number);
  return `${MONTHS[m - 1]} ${d}, ${y}`;
};

// What the docs were built from: the compiler's version, the commit, its date.
// null outside a git checkout, where there is no commit to name.
export function buildStamp(repoRoot) {
  const git = (...args) => execFileSync('git', ['-C', repoRoot, ...args],
    { encoding: 'utf8', stdio: ['ignore', 'pipe', 'ignore'] }).trim();
  const version = readFileSync(join(repoRoot, 'compiler', 'driver', 'version.mdk'), 'utf8')
    .match(/^medakaVersion = "([^"]+)"/m)?.[1];
  if (!version) throw new Error('compiler/driver/version.mdk has no `medakaVersion = "…"` line');
  try {
    return { version, commit: git('rev-parse', 'HEAD'), date: git('log', '-1', '--format=%cs') };
  } catch { return null; }
}

// `about` opens the sentence. A blog post describes the version of its own day, which is
// not the version the site was built from, so it has BUILT_FROM.
export const BUILT_FROM = 'Medaka is experimental. Site built from';
export function siteFooter({ stamp, sourceUrl, markdownHref, about = 'Medaka is experimental. This page describes' }) {
  const links = [
    sourceUrl && `<a href="${escapeHtml(sourceUrl)}">View source on GitHub</a>`,
    markdownHref && `<a href="${escapeHtml(markdownHref)}">Read as Markdown</a>`,
    `<a href="${REPO}/blob/main/LICENSE">Apache-2.0 license</a>`,
    `<a href="${REPO}/issues/new">Report a problem</a>`,
  ].filter(Boolean);
  const built = !stamp ? '' :
    `<p>${about} version ${escapeHtml(stamp.version)} at commit `
    + `<a href="${REPO}/commit/${stamp.commit}"><code>${stamp.commit.slice(0, 10)}</code></a>, `
    + `<time datetime="${stamp.date}">${longDate(stamp.date)}</time>.</p>\n`;
  return `<footer class="site-footer">\n<div>\n${built}`
    + `<p>${links.join(' · ')}</p>\n</div>\n</footer>`;
}
