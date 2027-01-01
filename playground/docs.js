// docs.js — what every page does with script: the theme control and the menu of
// the header; and on a rendered documentation page copy buttons and tab stops for
// the blocks that scroll. Every page reads and navigates without it. playground/guide_render_test.mjs imports the
// functions below; the last line starts them in a browser.

export const THEME_KEY = 'medaka-theme';   // THEME_INIT in site_shell.mjs reads it

// Storage can be switched off, and then even naming `localStorage` throws.
export function savedTheme(getStorage) {
  try {
    const value = getStorage().getItem(THEME_KEY);
    return value === 'light' || value === 'dark' ? value : 'system';
  } catch { return 'system'; }
}

export function applyTheme(root, theme) {
  if (theme === 'system') delete root.dataset.theme;
  else root.dataset.theme = theme;
}

function themeControl(doc) {
  const select = doc.getElementById('theme-select');
  if (!select) return;
  const storage = () => doc.defaultView.localStorage;
  select.value = savedTheme(storage);
  select.addEventListener('change', () => {
    applyTheme(doc.documentElement, select.value);
    try {
      if (select.value === 'system') storage().removeItem(THEME_KEY);
      else storage().setItem(THEME_KEY, select.value);
    } catch { /* the choice lasts for this page */ }
  });
  // The control does nothing without script, so the page ships it hidden.
  select.closest('.theme-control').hidden = false;
}

// A scrolling block must be a tab stop, or the arrow keys cannot reach its right
// half; one that fits must not be. Only layout knows which is which, and it
// changes with the window, so this runs again on every resize.
export function setScrollable(el, scrolls) {
  if (scrolls) {
    el.setAttribute('tabindex', '0');
    el.setAttribute('role', el.dataset.scrollRole);
    el.setAttribute('aria-label', el.dataset.scrollLabel);
  } else {
    for (const name of ['tabindex', 'role', 'aria-label']) el.removeAttribute(name);
  }
}

function scrollStops(doc) {
  const update = (el) => {
    if (el !== doc.activeElement) setScrollable(el, el.scrollWidth > el.clientWidth + 1);
  };
  const watcher = new ResizeObserver((entries) => entries.forEach((e) => update(e.target)));
  doc.querySelectorAll('[data-scroll-label]').forEach((el) => watcher.observe(el));
}

// A message in a live region is spoken when the region's text changes, so the
// region is emptied first: copying two blocks in a row is announced twice.
function announce(doc, text) {
  const region = doc.getElementById('page-status');
  region.textContent = '';
  setTimeout(() => { region.textContent = text; }, 50);
}

export async function copyBlock(block, clipboard) {
  try {
    await clipboard.writeText(block.querySelector('pre').textContent);
    return true;
  } catch { return false; }
}

function copyButtons(doc) {
  for (const block of doc.querySelectorAll('.codeblock[data-copy]')) {
    const name = block.dataset.copy;
    const button = doc.createElement('button');
    button.type = 'button';
    button.className = 'copy-code';
    button.textContent = 'Copy';
    button.setAttribute('aria-label', `Copy code: ${name}`);
    let timer;
    button.addEventListener('click', async () => {
      const copied = await copyBlock(block, doc.defaultView.navigator.clipboard);
      button.textContent = copied ? 'Copied' : 'Select and copy';
      announce(doc, copied ? `Copied ${name}` : 'The browser refused to copy. Select the code and copy it from there.');
      clearTimeout(timer);
      timer = setTimeout(() => { button.textContent = 'Copy'; }, 2000);
    });
    let row = block.querySelector('.codeblock-actions');
    if (!row) {
      row = doc.createElement('div');
      row.className = 'codeblock-actions';
      block.append(row);
    }
    row.append(button);
  }
}

// The narrow-window menu closes on Escape and when focus leaves it, so that it
// never covers the thing that has focus.
function siteMenu(doc) {
  const menu = doc.querySelector('.site-nav-menu');
  if (!menu) return;
  menu.addEventListener('keydown', (e) => {
    if (e.key === 'Escape' && menu.open) { menu.open = false; menu.querySelector('summary').focus(); }
  });
  menu.addEventListener('focusout', (e) => {
    if (e.relatedTarget && !menu.contains(e.relatedTarget)) menu.open = false;
  });
}

// Bluesky's embed script swaps its blockquote for an <iframe> with no title.
export function titleEmbeds(doc) {
  for (const frame of doc.querySelectorAll('iframe:not([title])')) {
    frame.setAttribute('title', 'Embedded Bluesky post');
  }
}

function start(doc) {
  themeControl(doc);
  siteMenu(doc);
  // The front page has none of the rest, and its editor and console change often.
  const article = doc.querySelector('article');
  if (!article) return;
  copyButtons(doc);
  scrollStops(doc);
  titleEmbeds(doc);
  new MutationObserver(() => titleEmbeds(doc)).observe(article, { childList: true, subtree: true });
}

if (typeof document !== 'undefined') start(document);
