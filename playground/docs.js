// docs.js — what every page does with script: the theme control, the menu and the
// search shortcut of the header; and on a rendered documentation page copy
// buttons, tab stops for the blocks that scroll, and a mark on the contents entry
// of the section being read. Every page reads and navigates without it. playground/guide_render_test.mjs imports the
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
  const selects = [...doc.querySelectorAll('.theme-control select')];
  const storage = () => doc.defaultView.localStorage;
  for (const select of selects) {
    select.value = savedTheme(storage);
    select.addEventListener('change', () => {
      applyTheme(doc.documentElement, select.value);
      for (const other of selects) other.value = select.value;
      try {
        if (select.value === 'system') storage().removeItem(THEME_KEY);
        else storage().setItem(THEME_KEY, select.value);
      } catch { /* the choice lasts for this page */ }
    });
    // The control does nothing without script, so the page ships it hidden.
    select.closest('.theme-control').hidden = false;
  }
}

// Ctrl+K or Cmd+K. The playground's editor binds Ctrl+K itself, so a key pressed
// there is left alone.
export function isSearchKey(e) {
  return (e.ctrlKey || e.metaKey) && !e.altKey && !e.shiftKey && e.key.toLowerCase() === 'k'
    && !e.target?.closest?.('#editor');
}

function searchShortcut(doc) {
  const field = doc.querySelector('.site-search input, .search-form input');
  if (!field) return;
  const win = doc.defaultView;
  field.setAttribute('aria-keyshortcuts', 'Control+K Meta+K');
  // A touch screen has no such keys to name, and a narrow field has room only
  // for the keys.
  if (!win.matchMedia('(hover: none) and (pointer: coarse)').matches) {
    const keys = /Mac|iPhone|iPad/.test(win.navigator.platform) ? '⌘K' : 'Ctrl+K';
    const narrow = win.matchMedia('(max-width: 44em)');
    const name = () => { field.placeholder = narrow.matches ? keys : `Search (${keys})`; };
    narrow.addEventListener('change', name);
    name();
  }
  doc.addEventListener('keydown', (e) => {
    if (e.defaultPrevented || !isSearchKey(e)) return;
    e.preventDefault();
    field.focus();
    field.select();
  });
}

// The heading a reader is in: the last of `tops` (distances from the top of the
// window) at or above `line`, or -1 above the first.
export function currentIndex(tops, line) {
  let at = -1;
  while (at + 1 < tops.length && tops[at + 1] <= line) at++;
  return at;
}

// Marks the entry of the section being read in the contents beside the page, and
// opens the group that holds it. It moves nothing in the page, and a group the
// reader closed stays closed until the address names something in it.
function currentSection(doc) {
  const toc = doc.querySelector('.toc-side');
  if (!toc) return;
  const win = doc.defaultView;
  const links = [...toc.querySelectorAll('a[href^="#"]')];
  const headings = links.map((a) => doc.getElementById(a.getAttribute('href').slice(1)));
  const closedByReader = new Set();
  toc.addEventListener('click', (e) => {
    const summary = e.target.closest('summary');
    if (!summary) return;
    const group = summary.parentElement;
    // The click changes `open` after this handler.
    if (group.open) closedByReader.add(group);
    else closedByReader.delete(group);
  });
  const open = (link) => {
    const group = link?.closest('details');
    if (group && !closedByReader.has(group)) group.open = true;
  };
  let current = null;
  const update = () => {
    // A heading reached by its address lands `scroll-padding-top` down.
    const line = parseFloat(win.getComputedStyle(doc.documentElement).scrollPaddingTop || 0) + 8;
    const at = currentIndex(headings.map((h) => h?.getBoundingClientRect().top ?? Infinity), line);
    const link = at < 0 ? null : links[at];
    if (link === current) return;
    current?.removeAttribute('aria-current');
    current = link;
    if (!link) return;
    link.setAttribute('aria-current', 'location');
    open(link);
    // Keeps the mark in view in the list's own scroll, which the page does not feel.
    if (toc.matches(':hover, :focus-within')) return;
    const box = toc.getBoundingClientRect();
    const mark = link.getBoundingClientRect();
    if (mark.height && (mark.top < box.top || mark.bottom > box.bottom)) {
      toc.scrollTop += mark.top - box.top - box.height / 3;
    }
  };
  // The address may name an entry that has no line of its own in the contents:
  // its group is that of the last heading before it.
  const followAddress = () => {
    const id = decodeURIComponent(win.location.hash.slice(1));
    const target = id && doc.getElementById(id);
    if (!target) return;
    const link = links[currentIndex(headings.map((h) =>
      (h && (h === target || h.compareDocumentPosition(target) & 4) ? 0 : 1)), 0)];
    const group = link?.closest('details');
    if (group) closedByReader.delete(group);
    open(link);
  };
  let waiting = false;
  const schedule = () => {
    if (waiting) return;
    waiting = true;
    win.requestAnimationFrame(() => { waiting = false; update(); });
  };
  win.addEventListener('scroll', schedule, { passive: true });
  win.addEventListener('resize', schedule);
  win.addEventListener('hashchange', () => { followAddress(); schedule(); });
  followAddress();
  schedule();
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
  searchShortcut(doc);
  // The front page has none of the rest, and its editor and console change often.
  const article = doc.querySelector('article');
  if (!article) return;
  copyButtons(doc);
  scrollStops(doc);
  currentSection(doc);
  titleEmbeds(doc);
  new MutationObserver(() => titleEmbeds(doc)).observe(article, { childList: true, subtree: true });
}

if (typeof document !== 'undefined') start(document);
