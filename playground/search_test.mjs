// search_test.mjs — what /search finds, over an index built from rendered pages.
//
//   node playground/search_test.mjs <site-dir> [<inventory.json>]
//
// <site-dir> holds the rendered doc sets, as build_site.sh lays them out.
// test/diff_compiler_guide_render.sh runs this over the sets it renders. The page
// itself, which needs a browser, is in playground/e2e/tests/docs.spec.mjs.
//
// Exit 0 = every check passed. Exit 1 = at least one failed (each printed).

import { existsSync, readdirSync, readFileSync } from 'node:fs';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { brotliCompressSync, constants } from 'node:zlib';

import { llmsText } from './build_llms.mjs';
import { buildIndex } from './build_search_index.mjs';
import { fillTemplate } from './render_docs.mjs';
import { ANSWERS } from './search_answers.mjs';
import { matchShape, parseType, prepare, rank, stem, wordsOf } from './search_rank.mjs';
import { countText, describe, pageTitle, statusParts } from './search.js';

const HERE = dirname(fileURLToPath(import.meta.url));
const site = resolve(process.argv[2] ?? '');
const inventory = JSON.parse(readFileSync(process.argv[3] ?? join(HERE, '..', 'docs', 'stdlib', 'inventory.json'), 'utf8'));
// What a visitor to /search downloads, compressed. Raise it knowingly.
const MAX_COMPRESSED = 200_000;

let failed = 0;
const check = (ok, what) => { if (!ok) { failed++; console.error(`FAIL  ${what}`); } };
const note = (text) => console.log(`ok    ${text}`);

// ── queries and the first result each must have ─────────────────────────────
// An expected result is an address on the site without its leading slash, or a
// library name with its module; ` | ` separates alternatives. A row with a third
// field applies once that page is on the site.
const QUERIES = [
  ['unique', 'list.unique'], ['list.unique', 'list.unique'], ['List.unique', 'list.unique'], ['`unique`', 'list.unique'],
  ['sortOn', 'array.sortOn | list.sortOn'], ['List.sortOn', 'list.sortOn'], ['sorton', 'array.sortOn | list.sortOn'],
  ['readFile', 'runtime.readFile'], ['read file', 'runtime.readFile'], ['how do I read a file', 'runtime.readFile | fs.readFile'],
  ['json parse', 'json.parse'], ['Json.parse', 'json.parse'], ['split string', 'string.split'], ['string.split', 'string.split'],
  ['map', 'core.map'], ['println', 'core.println'], ['println()', 'core.println'], ['Option', 'core.Option'], ['Some', 'core.Option'],
  ['list', 'stdlib/list'], ['async', 'stdlib/async'], ['hash_map', 'stdlib/hash_map'], ['HashMap', 'hash_map.HashMap'],
  // symbols
  ['=>', 'reference/syntax#lambdas'], ['|>', 'guide/03-functions#pipes-composition-and-sections'],
  ['&&', 'reference/syntax#operators'], ['{', 'reference/syntax#records'], ['`{`', 'reference/syntax#records'], [':=', 'reference/syntax#refs'],
  // the language
  ['effects', 'guide/07-effects-and-io'], ['effect', 'guide/07-effects-and-io'], ['FileRead', 'guide/07-effects-and-io#labels-name-capabilities'],
  ['do block', 'reference/syntax#do-notation-do-keyword-required'], ['guards', 'core.guard | guide/03-functions#guards'],
  ['record update', 'guide/04-data-modeling#functional-update'], ['doctest', 'advanced/testing#doctests'],
  // words of other languages
  ['null', 'guide/04-data-modeling#option-and-result-instead-of-null-and-exceptions'],
  ['None', 'core.Option | guide/04-data-modeling#option-and-result-instead-of-null-and-exceptions'],
  ['exceptions', 'guide/04-data-modeling#option-and-result-instead-of-null-and-exceptions'],
  ['try catch', 'guide/04-data-modeling#option-and-result-instead-of-null-and-exceptions'],
  ['list comprehension', 'guide/06-working-with-data#map-filter-and-fold'], ['for loop', 'core.each'], ['while', 'core.each'],
  ['monad', 'guide/08-do-and-thenables'], ['trait', 'guide/05-interfaces'], ['type class', 'guide/05-interfaces'],
  ['enum', 'guide/04-data-modeling#sum-types-one-of-several-alternatives'], ['struct', 'guide/04-data-modeling#records-a-bundle-of-named-fields'],
  ['dict', 'guide/06-working-with-data#map-and-set'], ['f-string', 'reference/syntax#string-interpolation'], ['let mut', 'guide/02-expressions#mutable-state-goes-in-a-ref'],
  ['toUpperCase', 'string.toUpper'], ['to string', 'core.display'], ['nub', 'list.unique'], ['len', 'core.length'], ['remove duplicates', 'list.unique'],
  ['environment variable', 'runtime.environment'], ['random number', 'stdlib/random'],
  // tasks, in words of other languages
  ['group by', 'map.groupOn'], ['groupby', 'map.groupOn'], ['group_by', 'map.groupOn'], ['group list by key', 'map.groupOn'],
  ['Data.List.groupBy', 'list.groupBy'], ['dict get default', 'map.getOr'], ['split string on commas', 'string.split'],
  ['str.strip', 'string.trim'], ['read file line by line', 'file.foldLines'], ['file not found', 'fs.readFile'],
  ['subprocess', 'process.run'], ['run command capture output', 'process.run'], ['exec', 'process.run'],
  ['print to stderr', 'runtime.ePutStrLn'], ['standard error', 'runtime.ePutStrLn'], ['has element', 'core.elem'],
  // operators Medaka does not have
  ['?', 'guide/from-rust#errors-match-and-numbers'], ['>>=', 'core.andThen'], ['what is <-', 'reference/syntax#do-notation-do-keyword-required'],
  // types
  ['(a -> b) -> List a -> List b', 'core.map'], ['a -> List a -> Bool', 'core.elem'], ['String -> List String', 'string.lines'],
  ['Int -> List a -> Option a', 'list.get'], ['List a -> Int -> Option a', 'list.get'], ['Option a -> a -> a', 'core.optionOr'],
  ['a -> Option a -> a', 'core.optionOr'], ['(a -> Bool) -> List a -> List a', 'core.filter'], ['k -> Map k v -> Option v', 'map.get'],
  ['(a -> k) -> List a -> Map k (List a)', 'map.groupOn'], ['String -> <FileRead> String', 'fs.readFile | runtime.readFile'],
  // the text of a message
  ['unbound variable', 'reference/errors#r-unbound'], ['unbound variable `printn`', 'reference/errors#r-unbound'],
  ['type mismatch', 'reference/errors#t-type-mismatch'], ['no impl of Num for String', 'reference/errors#t-no-impl'],
  ['performs <Stdout> where only <> is allowed', 'reference/errors#t-effect-leak'],
  ['module `list` has no export `nope`', 'reference/errors#r-private-name'],
  // pages that other changes add
  ['install', 'guide/install', 'guide/install'], ['python', 'guide/from-python', 'guide/from-python'],
  ['R-UNBOUND', 'reference/errors#r-unbound', 'reference/errors'], ['r-unbound', 'reference/errors#r-unbound', 'reference/errors'],
];

const data = buildIndex(site, inventory);
const index = prepare(data);
const addresses = (e) => [e.href, ...(e.module && e.kind !== 'module' ? [`${e.module}.${e.name}`] : [])];
let asked = 0;
for (const [query, expected, page] of QUERIES) {
  if (page && !existsSync(join(site, `${page}.html`))) continue;
  asked++;
  const [first] = rank(index, query).results;
  check(first && expected.split(' | ').some((want) => addresses(first).includes(want)),
    `"${query}" finds ${first ? addresses(first).at(-1) : 'nothing'} first, not ${expected}`);
}
note(`${asked} queries have the first result they should`);

// ── order ───────────────────────────────────────────────────────────────────
const modulesOf = (query) => rank(index, query, 1000).results.filter((e) => e.name === query && e.kind !== 'module').map((e) => e.module);
const filters = modulesOf('filter');
check(filters[0] === 'core' && filters.indexOf('list') < filters.indexOf('hash_set'), `order: the prelude's filter, then list's, then the rest (${filters.join(' ')})`);
check(rank(index, 'qqqq').total === 0 && rank(index, '  ').total === 0 && rank(index, '~~~').total === 0, 'order: nonsense, blanks and an unknown symbol find nothing');
check(rank(index, 'map', 5).results.length === 5 && rank(index, 'map', 5).total > 5, 'order: the limit cuts the list and not the count');
const again = JSON.stringify(rank(prepare(data), 'read file').results.map((e) => e.href));
check(again === JSON.stringify(rank(index, 'read file').results.map((e) => e.href)), 'order: the same index and query give the same list');
check(['files', 'boxes', 'classes', 'queries', 'class', 'status'].map(stem).join() === 'file,box,class,query,class,status', 'words: plurals fold, and -ss and -us stay');
check(wordsOf('readFile hash_map').join() === 'readfile,read,file,hashmap,hash,map', 'words: a name is found whole and by its parts');
note('ranking: the better-known module first, a stable order, a limit that leaves the count alone');

// ── types and near words ────────────────────────────────────────────────────
const top = (query) => rank(index, query, 3).results.map((e) => `${e.module}.${e.name}`);
check(['string.lines', 'string.words'].every((n) => top('String -> List String').includes(n)),
  `types: String -> List String finds lines and words (${top('String -> List String').join(' ')})`);
check(parseType('a ->') === null && parseType('-> b') === null && parseType('->') === null, 'types: half a type is not a type');
const shape = (q, s) => matchShape(parseType(q), parseType(s));
check(shape('a -> List a -> Bool', 'Eq a, Foldable t => a -> t a -> Bool') !== null
  && shape('List a -> b', 'List Int -> b') === null && shape('Int -> Int', 'String -> Int') === null,
  'types: a container in the query takes `t a`, and a variable takes no particular type');
for (const [word, near] of [['splt', 'split'], ['gruopBy', 'groupBy'], ['fliter', 'filter'], ['lenght', 'length'], ['replcae', 'replace'], ['intersperce', 'intersperse']]) {
  const { total, suggestions } = rank(index, word);
  check(total === 0 && suggestions[0] === near, `near: "${word}" suggests ${suggestions.join(', ') || 'nothing'}, not ${near}`);
}
check(rank(index, 'qqqq').suggestions.length === 0 && rank(index, 'unique').suggestions.length === 0, 'near: no suggestion for nonsense or a name that exists');
const parts = statusParts('splt', 0, ['split', 'splat']);
check(parts.map((p) => p.text ?? p).join('') === 'Nothing found for “splt”. Did you mean split or splat?' && parts[1].href === '/search?q=split',
  'near: the status message names each near word, as a link');
note('types match by shape, and a misspelled word is answered with near ones');

// ── nothing is missing ──────────────────────────────────────────────────────
// The names of the inventory that the index does not have, or has at a wrong address.
function missing(ready) {
  const have = new Map(ready.entries.filter((e) => e.module && e.kind !== 'module').map((e) => [`${e.module} ${e.name} ${e.href}`, e]));
  return inventory.filter((e) => e.kind !== 'instance')
    .filter((e) => !have.has(`${e.module} ${e.name} stdlib/${e.page.replace(/\.md$/, '')}#${e.anchor}`)).map((e) => `${e.module}.${e.name}`);
}
const lost = missing(index);
check(lost.length === 0, `library: the index has no ${lost.slice(0, 5).join(', ')} (${lost.length} missing)`);
check(missing(prepare({ ...data, names: data.names.filter(([name]) => name !== 'unique') })).join() === 'list.unique', 'library: control: a name taken out is reported');
const wanted = inventory.filter((e, i) => e.kind !== 'instance' && i % 25 === 0);
const unfound = wanted.filter((e) => !rank(index, `${e.module}.${e.name}`, 3).results.some((r) => r.name === e.name && r.module === e.module));
check(unfound.length === 0, `library: searching for the full name does not find ${unfound.map((e) => `${e.module}.${e.name}`).join(', ')}`);
const pages = new Map();
const idsOf = (path) => {
  if (!pages.has(path)) {
    const file = join(site, path.endsWith('/') ? `${path}index.html` : `${path}.html`);
    pages.set(path, existsSync(file) ? new Set([...readFileSync(file, 'utf8').matchAll(/\sid="([^"]+)"/g)].map((m) => m[1])) : null);
  }
  return pages.get(path);
};
const dead = index.entries.filter(({ href }) => { const [path, id] = href.split('#'); const ids = idsOf(path); return !ids || (id && !ids.has(id)); });
check(dead.length === 0, `addresses: ${dead.slice(0, 5).map((e) => e.href).join(', ')} (${dead.length}) are not on the site`);
for (const section of ['guide', 'advanced', 'reference']) {
  for (const file of readdirSync(join(site, section)).filter((f) => f.endsWith('.html') && f !== 'index.html')) {
    const path = `${section}/${file.replace(/\.html$/, '')}`;
    check(index.entries.some((e) => e.href === path), `pages: /${path} is not in the index`);
  }
}
let refused = '';
try { buildIndex(site, inventory, [...ANSWERS, [['zzz'], ['guide/gone#nowhere']]]); } catch (e) { refused = e.message; }
check(/guide\/gone#nowhere/.test(refused), 'answers: control: an answer that is not on the site stops the build');
const keys = data.answers.flatMap(([queries]) => queries);
check(new Set(keys).size === keys.length, `answers: ${keys.filter((k, i) => keys.indexOf(k) !== i).join(', ')} is answered by two rows`);
note(`the index has all ${data.names.length} library names, and its ${index.entries.length} addresses are on the site`);

const size = brotliCompressSync(JSON.stringify(data), { params: { [constants.BROTLI_PARAM_QUALITY]: 5 } }).length;
check(size <= MAX_COMPRESSED, `size: the index is ${size} bytes compressed, over ${MAX_COMPRESSED}`);
note(`the index is ${size} bytes compressed`);

// ── the page ────────────────────────────────────────────────────────────────
check(countText('a', 0) === 'Nothing found for “a”.' && countText('a', 1) === '1 result for “a”.'
  && countText('a', 51) === '51 results for “a”. The first 50 are listed.' && countText('', 9) === '', 'page: the count is worded for none, one and many');
check(pageTitle('a') === 'a — Medaka search' && pageTitle('') === 'Search — Medaka', 'page: the title names the query');
const described = (query) => Object.values(describe(rank(index, query).results[0])).join(': ');
check(described('unique') === 'list.unique: function' && described('println') === 'println: function, no import needed'
  && described('functional update') === 'Functional update: guide, in Data Modeling', `page: a result says what it is (${described('unique')}; ${described('println')}; ${described('functional update')})`);
const page = fillTemplate(readFileSync(join(HERE, 'search.html'), 'utf8'), 'search.html', resolve(HERE, '..'));
check((page.match(/role="search"/g) ?? []).length === 1 && /<label for="q">/.test(page) && /<input type="search" id="q" name="q"/.test(page)
  && /action="\/search" method="get"/.test(page), 'page: one labelled field, in a form that works without script');
check(/<p id="search-count" role="status"><\/p>/.test(page), 'page: the count is a status message');
const section = { name: 'Literals', href: 'reference/syntax#literals', module: null, kind: 'syntax' };
check(describe({ ...section, context: 'Syntax' }).where === 'syntax' && describe({ ...section, context: 'Effects' }).where === 'syntax, in Effects',
  'page: a section of the syntax page says "syntax" once');
check(/<noscript>/.test(page) && /href="\/stdlib\/"/.test(page) && /href="\/guide\/"/.test(page), 'page: without script it points to the library index and the guide');
check((page.match(/<h1>/g) ?? []).length === 1 && !/<!-- site-/.test(page), 'page: it has one title and was filled in');
note('the search page is a labelled form with a status message and links that need no script');

// ── llms.txt ────────────────────────────────────────────────────────────────
const llms = llmsText(site);
const links = [...llms.matchAll(/\]\(https:\/\/medaka-lang\.dev\/([^)]+)\)/g)].map((m) => m[1]);
check(links.every((l) => l.endsWith('.md') && existsSync(join(site, l))) && new Set(links).size === links.length, 'llms.txt: each link is to a Markdown copy on the site, once');
for (const must of ['reference/syntax.md', 'stdlib/index.md', 'stdlib/all-names.md', 'reference/errors.md',
  'guide/01-quick-start.md', 'advanced/effects-1-rows.md', 'advanced/concurrency-1-tasks.md', 'advanced/testing.md']) check(links.includes(must), `llms.txt: links to ${must}`);
check(/^# Medaka\n\n> [^\n]+\n\n## /.test(llms) && llms.length < 6000, 'llms.txt: a title, one line, and the links');
note(`llms.txt has ${links.length} links, all to pages that are there`);

if (failed) { console.error(`\nsearch_test: ${failed} check(s) FAILED`); process.exit(1); }
console.log('\nsearch_test: all checks passed');
