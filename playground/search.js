// search.js — the script of /search: results as the reader types.
//
// The field is an ordinary form that requests /search?q=…, so the address is the
// state of the page: a link to a query works, and Back returns to it. The index is
// fetched here and nowhere else. search_rank.mjs decides what is found.

import { prepare, rank } from './search_rank.mjs';

const DELAY = 250;   // ms after the last key before the list changes and is announced
const SHOWN = 50;

export const pageTitle = (query) => (query ? `${query} — Medaka search` : 'Search — Medaka');

export function countText(query, total) {
  if (query === '') return '';
  if (total === 0) return `Nothing found for “${query}”.`;
  const count = `${total} result${total === 1 ? '' : 's'} for “${query}”.`;
  return total > SHOWN ? `${count} The first ${SHOWN} are listed.` : count;
}

// The status message, as text and links: the count, then any near words, each a
// link to its own search.
export function statusParts(query, total, suggestions) {
  const count = countText(query, total);
  if (query === '' || suggestions.length === 0) return [count];
  const links = suggestions.flatMap((word, i) => [i === 0 ? '' : i === suggestions.length - 1 ? ' or ' : ', ',
    { text: word, href: `/search?q=${encodeURIComponent(word)}` }]);
  return [`${count} Did you mean `, ...links.filter((part) => part !== ''), '?'];
}

// What an entry is called, and where it is: a library name with its module, as a
// program writes it, and a section with its page.
export function describe(entry) {
  const inLibrary = entry.href.startsWith('stdlib/') && entry.module !== null;
  // The syntax page is a kind of its own, with the page's name.
  const page = entry.context && entry.context.toLowerCase() !== entry.kind;
  if (!inLibrary) return { name: entry.name, where: page ? `${entry.kind}, in ${entry.context}` : entry.kind };
  if (entry.kind === 'module') return { name: entry.name, where: 'module' };
  return entry.level === 0 ? { name: entry.name, where: `${entry.kind}, no import needed` }
    : { name: `${entry.module}.${entry.name}`, where: entry.kind };
}

function resultItem(doc, entry) {
  const make = (tag, text, cls) => {
    const el = doc.createElement(tag);
    el.textContent = text;
    if (cls) el.className = cls;
    return el;
  };
  const { name, where } = describe(entry);
  const item = doc.createElement('li');
  const link = make('a', name);
  link.href = `/${entry.href}`;
  item.append(link, ' ', make('span', where, 'result-where'));
  if (entry.code) {
    const line = doc.createElement('p');
    line.append(make('code', entry.code));
    item.append(line);
  }
  if (entry.text) item.append(make('p', entry.text));
  return item;
}

function start(doc) {
  const win = doc.defaultView;
  const form = doc.querySelector('.search-form');
  const field = doc.getElementById('q');
  const count = doc.getElementById('search-count');
  const list = doc.getElementById('search-results');
  const help = doc.getElementById('search-help');
  const asked = () => (new URLSearchParams(win.location.search).get('q') ?? '').trim();
  let index = null;
  let failed = false;
  let timer;
  // Whether the address holds a query the reader finished: one they arrived with
  // or submitted. Typing after that starts a new history entry; more typing changes it.
  let settled = true;

  const show = (query) => {
    doc.title = pageTitle(query);
    if (failed) return;
    if (index === null) { if (query) count.textContent = 'Loading the search index.'; return; }
    const { total, results, suggestions } = rank(index, query, SHOWN);
    list.replaceChildren(...results.map((entry) => resultItem(doc, entry)));
    count.replaceChildren(...statusParts(query, total, suggestions).map((part) => {
      if (typeof part === 'string') return part;
      const link = doc.createElement('a');
      link.textContent = part.text;
      link.href = part.href;
      return link;
    }));
    help.hidden = total > 0;
  };
  const search = () => {
    clearTimeout(timer);
    const query = field.value.trim();
    if (query === asked()) return show(query);
    const address = query ? `?q=${encodeURIComponent(query)}` : win.location.pathname;
    win.history[settled ? 'pushState' : 'replaceState'](null, '', address);
    settled = false;
    show(query);
  };

  field.addEventListener('input', () => { clearTimeout(timer); timer = setTimeout(search, DELAY); });
  form.addEventListener('submit', (event) => { event.preventDefault(); search(); settled = true; });
  win.addEventListener('popstate', () => { clearTimeout(timer); settled = true; field.value = asked(); show(asked()); });

  // A reader may have typed before this script ran.
  if (field.value === '') field.value = asked();
  search();
  fetch(new URL('search-index.json', import.meta.url))
    .then((r) => { if (!r.ok) throw new Error(`HTTP ${r.status}`); return r.json(); })
    .then((data) => { index = prepare(data); show(asked()); })
    .catch((error) => {
      console.error('search index:', error);
      failed = true;
      count.textContent = 'The search index did not load. Reload the page to try again.';
    });
}

if (typeof document !== 'undefined') start(document);
