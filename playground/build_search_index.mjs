// build_search_index.mjs — write <site>/search-index.json, what /search looks in.
//
//   node playground/build_search_index.mjs <site-dir> [<inventory.json>]
//
// Two sources: docs/stdlib/inventory.json for every name of the library, and the
// rendered pages for everything else (each page and each `##`/`###` section of the
// guide, the advanced topics, the reference and the blog). Reading the rendered
// pages means a result's address is one that exists. search_rank.mjs `prepare`
// reads the result; the order of the fields is agreed between the two.
//
// The file is fetched only by /search. Its size is printed, compressed as the host
// sends it.

import { existsSync, readdirSync, readFileSync, writeFileSync } from 'node:fs';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { brotliCompressSync, constants } from 'node:zlib';

import { decodeEntities } from './render_docs.mjs';
import { ANSWERS } from './search_answers.mjs';
import { messageWords, phraseKey, prepare, wordsOf } from './search_rank.mjs';

const REPO_ROOT = resolve(dirname(fileURLToPath(import.meta.url)), '..');
const MAX_LINE = 150;

const KINDS = ['function', 'value', 'type', 'interface', 'method', 'syntax', 'guide', 'advanced topic', 'error code', 'lint rule', 'reference', 'blog post'];
const kind = (name) => { const k = KINDS.indexOf(name); if (k < 0) throw new Error(`no such kind: ${name}`); return k; };
// What a page's own entries are called, and how well known its section is.
const SECTIONS = { guide: ['guide', 0], reference: ['reference', 0], advanced: ['advanced topic', 1], stdlib: ['reference', 1], blog: ['blog post', 2] };
const PAGE_KINDS = { 'reference/syntax': 'syntax', 'reference/errors': 'error code', 'reference/lint-rules': 'lint rule' };

// Too common to find anything by.
const NOISE = new Set(wordsOf('a an and are as at be but by can do does each for from has have if in into is it its of on one or not no so than that the their them then there these they this to two was what when where which while who will with you your'));

const textOf = (html) => decodeEntities(html.replace(/<[^>]*>/g, ' ')).replace(/\s+/g, ' ').replace(/ ([.,;:)])/g, '$1').replace(/\( /g, '(').trim();
const cut = (text) => (text.length <= MAX_LINE ? text : text.slice(0, MAX_LINE).replace(/\s+\S*$/, '') + ' …');
// The words of `text` that `shown` does not already have.
function otherWords(text, shown) {
  const have = new Set(wordsOf(shown));
  return wordsOf(text).filter((w) => w.length > 1 && w.length < 30 && !/^\d/.test(w) && !NOISE.has(w) && !have.has(w)).sort().join(' ');
}

// A rendered page as its title and its sections: [{id, title, line, text}], the
// first being what stands under the title.
function readPage(html) {
  const article = html.match(/<article[^>]*>([\s\S]*)<\/article>/)[1]
    .replace(/<a class="anchor"[^>]*>#<\/a>/g, '')
    .replace(/<div class="codeblock-actions">[\s\S]*?<\/div>/g, '').replace(/<p class="codeblock-caption">Output<\/p>/g, '');
  const parts = article.split(/(?=<h[1-3] id=")/).filter((p) => /^<h[1-3] id="/.test(p));
  return parts.map((part) => {
    const [, id, heading, body] = part.match(/^<h[1-3] id="([^"]*)">([\s\S]*?)<\/h[1-3]>([\s\S]*)$/);
    // "On this page" comes between the title and the first section.
    const rest = body.replace(/<details class="toc">[\s\S]*<\/details>\n/, '');
    // The first paragraph is the line shown; a table or a list of links says little.
    const line = [...rest.matchAll(/<p>([\s\S]*?)<\/p>/g)].map((m) => textOf(m[1])).find((t) => t.length > 20) ?? '';
    return { id, title: textOf(heading), line: cut(line), text: textOf(rest) };
  });
}

const oneLine = (signature) => cut(signature.replace(/\s*--.*$/gm, '').replace(/\s+/g, ' ').trim());
const constructors = (e) => (e.kind !== 'type' || !e.signature.startsWith('data') ? []
  : [...e.signature.matchAll(/(?:^|\n)\s*[=|] ([A-Z]\w*)/g)].map((m) => m[1]).filter((c) => c !== e.name));

// The wording of each diagnostic code, read from the compiler's expected output, so
// that a pasted message finds its code. Up to three wordings a code, each cut at the
// advice that follows a `;`.
export function messages(root = REPO_ROOT) {
  const found = new Map();   // code → Set of wordings
  const add = (code, message) => {
    const words = messageWords(message.split('\n')[0].split(';')[0]).join(' ');
    if (!found.has(code)) found.set(code, new Set());
    if (words.includes(' ') && found.get(code).size < 3) found.get(code).add(words);
  };
  for (const dir of ['check_json_fixtures', 'target_fixtures']) {
    const at = join(root, 'test', dir);
    for (const file of readdirSync(at).filter((f) => f.endsWith('.golden')).sort()) {
      const text = readFileSync(join(at, file), 'utf8');
      for (const line of text.split('\n')) {
        const plain = line.match(/^(?:error|warning): \S+?:\d+:\d+: (.*) \[([A-Z]-[A-Z0-9-]+)\]$/);
        if (plain) add(plain[2], plain[1]);
        if (!line.startsWith('{"files"')) continue;
        for (const f of JSON.parse(line).files) for (const d of f.diagnostics) add(d.code, d.message);
      }
    }
  }
  return new Map([...found].map(([code, set]) => [code, [...set].join('|')]));
}

export function buildIndex(site, inventory, answerRows = ANSWERS) {
  const said = messages();
  const html = (path) => readFileSync(join(site, `${path}.html`), 'utf8');
  const hiddenPage = (text) => /<meta name="robots" content="noindex">/.test(text);

  const moduleNames = [...new Set(inventory.map((e) => e.module))];
  const modules = moduleNames.map((name) => {
    const text = html(`stdlib/${name}`);
    const [top] = readPage(text);
    return [name, top.line, hiddenPage(text) ? 1 : 0, otherWords(top.text, top.line)];
  });
  // An instance is not a name anyone can write; its type and interface are listed.
  // A name is found by its summary and not by the rest of its doc comment, whose
  // words would add a fifth to the file.
  const names = inventory.filter((e) => e.kind !== 'instance').map((e) => [
    e.name, moduleNames.indexOf(e.module),
    kind(e.kind !== 'value' ? e.kind : / -> /.test(e.signature) ? 'function' : 'value'),
    e.anchor === e.name.toLowerCase() ? '' : e.anchor,
    oneLine(e.signature), e.summary ? cut(e.summary.replace(/`/g, '').replace(/\s+/g, ' ')) : '',
    [...(e.aliases ?? []), ...constructors(e)].join(' '),
  ]);

  const pages = [];
  const sections = [];
  for (const [section, [pageKind, level]] of Object.entries(SECTIONS)) {
    if (!existsSync(join(site, section))) continue;
    for (const file of readdirSync(join(site, section)).filter((f) => f.endsWith('.html')).sort()) {
      const name = file.replace(/\.html$/, '');
      // The names page repeats the names and modules that are entries already.
      if (section === 'stdlib' && (name === 'index' || name === 'all-names' || moduleNames.includes(name))) continue;
      const path = `${section}/${name}`;
      const text = html(path);
      if (hiddenPage(text)) continue;
      const read = readPage(text);
      const own = PAGE_KINDS[path];
      pages.push([name === 'index' ? `${section}/` : path, read[0].title, kind(own && own !== 'syntax' ? 'reference' : own ?? pageKind), level]);
      const at = pages.length - 1;
      // The codes and rules of a reference page are entries of their own kind.
      const split = own && own !== 'syntax' ? pages.push([path, read[0].title, kind(own), level]) - 1 : at;
      read.forEach((s, i) => sections.push([i > 0 && /^[\w.]+(?:-[\w.]+)+$/.test(s.title) ? split : at,
        s.title, i === 0 ? '' : s.id, s.line, otherWords(s.text, `${s.title} ${s.line}`),
        ...(own === 'error code' && said.get(s.title) ? [said.get(s.title)] : [])]));
    }
  }

  const data = { kinds: KINDS, modules, names, pages, sections, answers: [] };
  const { entries } = prepare(data);
  const places = new Map(entries.flatMap((e, i) => [[e.href, i], ...(i < names.length ? [[`${e.module}.${e.name}`, i]] : [])]).reverse());
  data.answers = answerRows.map(([queries, answers]) => {
    const at = answers.map((a) => [a].flat().map((href) => places.get(href)).find((i) => i !== undefined));
    const lost = answers.filter((_, i) => at[i] === undefined);
    if (lost.length > 0) throw new Error(`search_answers.mjs: the answer to ${queries[0]} names ${lost.flat().join(', ')}, which is not on the site`);
    return [queries.map(phraseKey), at];
  });
  return data;
}

if (process.argv[1] && resolve(process.argv[1]) === resolve(fileURLToPath(import.meta.url))) {
  const [site, inventory = join(REPO_ROOT, 'docs', 'stdlib', 'inventory.json')] = process.argv.slice(2);
  if (!site) { console.error('usage: build_search_index.mjs <site-dir> [<inventory.json>]'); process.exit(2); }
  const data = buildIndex(resolve(site), JSON.parse(readFileSync(inventory, 'utf8')));
  const json = JSON.stringify(data);
  writeFileSync(join(site, 'search-index.json'), json);
  // Hosts compress on the fly at a middling level, not at the slowest one.
  const sent = brotliCompressSync(json, { params: { [constants.BROTLI_PARAM_QUALITY]: 5 } }).length;
  console.log(`search-index.json: ${data.names.length} library names, ${data.modules.length} modules, ${data.sections.length} sections; `
    + `${json.length} bytes, ${sent} compressed`);
}
