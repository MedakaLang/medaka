// search_rank.mjs — which entries of the search index answer a query, best first.
//
// A pure function of the index and the query, so that playground/search_test.mjs
// can hold it to a list of queries and their first results. search.js runs it in
// the browser; build_search_index.mjs cuts text into words with the same `wordsOf`,
// so a word is found in the form it was stored in.
//
// An entry goes into the best class it qualifies for:
//   qualified name   `list.unique`, `List.unique`
//   exact name       `sortOn`; a diagnostic code; a constructor; capitals count
//   hand-written     a symbol, or a word from another language (search_answers.mjs),
//                    or another language's name spelled out: `to string`
//   same words       `readfile`, `read file`, `json parse`; a heading
//   contains one of the hand-written phrases
//   alias            what another language calls the function
//   every word       in the name, the text, or the page
//   some words       only when nothing above was found
// and inside a class the prelude comes first, then the modules most programs use.

// English plurals are the one ending worth folding: a prefix match finds the rest.
export function stem(word) {
  if (word.length < 4 || /(?:ss|us|is)$/.test(word)) return word;
  if (/ies$/.test(word)) return `${word.slice(0, -3)}y`;
  if (/(?:[sxz]|ch|sh)es$/.test(word)) return word.slice(0, -2);
  return word.replace(/s$/, '');
}

// `readFile` is the word `readfile` and its parts `read` and `file`.
function split(text) {
  return [...text.matchAll(/[\p{L}\p{N}_]+/gu)].map(([token]) => {
    const parts = token.replace(/(\p{Ll}|\p{N})(\p{Lu})/gu, '$1 $2').replace(/(\p{Lu})(\p{Lu}\p{Ll})/gu, '$1 $2')
      .split(/[\s_]+/).filter(Boolean).map((p) => stem(p.toLowerCase()));
    return { whole: stem(token.replace(/_/g, '').toLowerCase()), parts };
  }).filter((t) => t.parts.length > 0);
}

export const wordsOf = (text) =>
  [...new Set(split(text).flatMap((t) => (t.parts.length > 1 ? [t.whole, ...t.parts] : t.parts)))];

const fold = (name) => name.toLowerCase().replace(/_/g, '');
const symbolic = (text) => !/[\p{L}\p{N}]/u.test(text);

// Words that carry no meaning in a question, and words that may be missing from a
// good answer because they are also syntax.
const SILENT = new Set(['a', 'an', 'the', 'how', 'to', 'i', 'in', 'of', 'is', 'are', 'my', 'with', 'what', 'can', 'medaka']);
const OPTIONAL = new Set(['do', 'for', 'if', 'and', 'or', 'not', 'on', 'from', 'use', 'using', 'get', 'make']);

// The key a phrase is looked up by: a symbol as it is, anything else by its words.
export function phraseKey(text) {
  const t = text.trim();
  if (symbolic(t)) return t;
  const words = split(t).map((w) => w.whole);
  const loud = words.filter((w) => !SILENT.has(w));
  return (loud.length > 0 ? loud : words).join(' ');
}

const CLASS = { qualified: 8, exact: 7, answer: 6, same: 5, phrase: 4, alias: 3, all: 2, some: 1 };
// What a hand-written answer scores against the text matches around it.
const WORD_OF_PHRASE = 30;
// Everything no list names comes after these; `core` and `runtime` need no import.
const PRELUDE = ['core', 'runtime'];
const COMMON = ['list', 'string', 'map', 'set', 'array', 'fs', 'json', 'int', 'float', 'char', 'path', 'hash_map', 'regex', 'env', 'async'];

// The index as build_search_index.mjs writes it, made ready to search.
export function prepare(data) {
  const entries = [];
  for (const [name, module, kind, anchor, code, text, aliases] of data.names) {
    const [moduleName, , hidden] = data.modules[module];
    const level = hidden ? 3 : PRELUDE.includes(moduleName) ? 0 : COMMON.includes(moduleName) ? 1 : 2;
    entries.push({ name, module: moduleName, kind: data.kinds[kind], href: `stdlib/${moduleName}#${anchor || name.toLowerCase()}`,
      code, text, context: level === 0 ? '' : moduleName, level, library: true,
      aliases: aliases ? aliases.split(' ') : [] });
  }
  for (const [moduleName, text, hidden, body] of data.modules) {
    entries.push({ name: moduleName, module: moduleName, kind: 'module', href: `stdlib/${moduleName}`, code: '', text,
      context: '', level: hidden ? 3 : COMMON.includes(moduleName) || PRELUDE.includes(moduleName) ? 1 : 2, library: true, aliases: [], body });
  }
  for (const [page, name, anchor, text, body] of data.sections) {
    const [path, title, kind, level] = data.pages[page];
    entries.push({ name, module: null, kind: data.kinds[kind], href: path + (anchor ? `#${anchor}` : ''), code: '', text,
      context: anchor ? title : '', level, library: data.kinds[kind] === 'error code', aliases: [], body });
  }
  entries.forEach((e, order) => {
    e.order = order;
    e.nameWords = wordsOf(e.name);
    e.nameParts = new Set(split(e.name).flatMap((t) => t.parts));
    e.contextWords = wordsOf(e.context);
    e.qualifiedParts = new Set([...e.nameParts, ...split(e.module && e.kind !== 'module' ? e.module : '').flatMap((t) => t.parts)]);
    e.textWords = wordsOf(`${e.text} ${e.code}`);
    e.aliasWords = e.aliases.flatMap(wordsOf);
    e.bodyWords = e.body ? e.body.split(' ') : [];
  });
  return { entries, answers: new Map(data.answers.flatMap(([keys, at]) => keys.map((k) => [k, at]))) };
}

// How well a word is matched by a list of words: whole, or as the start of one.
function inWords(words, word, whole, start) {
  let best = 0;
  for (const w of words) {
    if (w === word) return whole;
    if (best === 0 && word.length > 1 && w.startsWith(word)) best = start;
  }
  return best;
}
const wordScore = (e, word) => Math.max(
  inWords(e.nameWords, word, 10, 6), inWords(e.aliasWords, word, 5, 0), inWords(e.contextWords, word, 4, 2.5),
  inWords(e.textWords, word, 3, 2), inWords(e.bodyWords, word, 1, 0.5));
const termScore = (e, term) => Math.max(wordScore(e, term.whole),
  term.parts.length > 1 ? 0.8 * Math.min(...term.parts.map((p) => wordScore(e, p))) : 0);

const sameSet = (set, list) => set.size === list.length && list.every((x) => set.has(x));

export function rank(index, query, limit = 50) {
  const q = query.trim().replace(/^`+(?=[^`])|(?<=[^`])`+$/g, '').replace(/\(\)$/, '').slice(0, 200);
  if (q === '') return { total: 0, results: [] };
  const key = phraseKey(q);
  const answer = index.answers.get(key) ?? [];
  const found = new Map();   // entry → [class, score]
  const put = (e, cls, score) => { if (!found.has(e) || found.get(e)[0] < cls) found.set(e, [cls, score]); };
  answer.forEach((at, i) => put(index.entries[at], CLASS.answer, -i));

  if (!symbolic(q)) {
    const joined = q.toLowerCase().replace(/[\s_]+/g, '');
    const dot = q.match(/^([\w.]+)\.(\w+)$/);
    const said = split(q);
    const loud = said.filter((t) => !SILENT.has(t.whole));
    const terms = loud.length > 0 ? loud : said;
    const needed = terms.some((t) => !OPTIONAL.has(t.whole)) ? terms.filter((t) => !OPTIONAL.has(t.whole)) : terms;
    const parts = [...new Set(terms.flatMap((t) => t.parts))];

    const spoken = ` ${key} `;
    for (const [phrase, at] of index.answers) {
      if (phrase === key || phrase.length < 4 || !spoken.includes(` ${phrase} `)) continue;
      // One word of several is weaker evidence: `variable` in `environment variable`.
      const whole = phrase.includes(' ');
      at.forEach((n, i) => put(index.entries[n], whole ? CLASS.phrase : CLASS.all, (whole ? phrase.length : WORD_OF_PHRASE) - i));
    }

    const scores = terms.map((t) => index.entries.map((e) => termScore(e, t)));
    const rarity = scores.map((s) => Math.log(1 + index.entries.length / (1 + s.filter((x) => x > 0).length)));
    for (const e of index.entries) {
      let score = 0;
      let have = 0;
      terms.forEach((t, i) => {
        score += scores[i][e.order] * rarity[i];
        if (scores[i][e.order] > 0 && needed.includes(t)) have++;
      });
      const inName = parts.filter((p) => e.nameParts.has(p)).length / e.nameParts.size;
      score *= 1 + inName / 2;
      if (e.level === 3) score /= 4;

      if (dot && e.library && e.name === dot[2] && e.module !== null
          && [fold(e.module), fold(e.module.split('.').at(-1))].includes(fold(dot[1]))) put(e, CLASS.qualified, score);
      else if (e.library && (e.name === q || (/^\p{Lu}/u.test(q) && e.aliases.includes(q)))) put(e, CLASS.exact, score);
      else if (/\s/.test(q) && e.aliases.some((a) => fold(a) === joined)) put(e, CLASS.answer, -1 - e.level);
      else if (fold(e.name) === fold(q) || sameSet(e.nameParts, parts) || sameSet(e.qualifiedParts, parts)) put(e, CLASS.same, score);
      else if (e.aliases.some((a) => fold(a) === joined)) put(e, CLASS.alias, score);
      else if (have === needed.length) put(e, CLASS.all, score);
      else if (have > 0) put(e, CLASS.some, score * have);
    }
  }

  let ranked = [...found].map(([e, [cls, score]]) => ({ e, cls, score }));
  if (ranked.some((r) => r.cls > CLASS.some)) ranked = ranked.filter((r) => r.cls > CLASS.some);
  // Among names that match equally well, the better-known module is the better
  // guess; among texts that do, the words decide.
  const byLevel = (r) => ([CLASS.qualified, CLASS.exact, CLASS.same, CLASS.alias].includes(r.cls) ? r.e.level : 0);
  ranked.sort((a, b) => b.cls - a.cls || byLevel(a) - byLevel(b) || b.score - a.score || a.e.order - b.e.order);
  return { total: ranked.length, results: ranked.slice(0, limit).map((r) => r.e) };
}
