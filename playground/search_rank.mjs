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
//
// A query holding `->` is a type, as it is to `medaka mcp` (`isTypeQuery` in
// compiler/tools/word_search.mdk). The functions whose signature has its shape
// come first (`matchShape`), and the text results follow, names before pages.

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

// ── types ────────────────────────────────────────────────────────────────────
// A type is a variable or a name applied to arguments: {name, variable, args}.
// `->` is the name of an arrow inside parentheses, and `,` of a tuple.

// Returns {args, result, labels, classes}, or null for text that is not a type.
export function parseType(text) {
  const labels = [];
  let rest = text.replace(/\(\s*[a-z]\w*\s*:(?!:)/g, '(')
    .replace(/<([^<>-]*)>/g, (_, row) => { labels.push(...(row.match(/\b[A-Z]\w*/g) ?? [])); return ' '; });
  let classes = [];
  const arrow = rest.indexOf('=>');
  if (arrow >= 0) {
    classes = rest.slice(0, arrow).match(/\b[A-Z]\w*/g) ?? [];
    rest = rest.slice(arrow + 2);
  }
  const tokens = rest.match(/->|[(),]|[\p{L}_][\p{L}\p{N}_'.]*|\S/gu) ?? [];
  let at = 0;
  const node = (name, args = []) => ({ name, args, variable: /^[\p{Ll}_]/u.test(name) });
  const atom = () => {
    const token = tokens[at];
    if (token === '(') {
      at++;
      const items = [];
      while (tokens[at] !== ')') {
        const item = type();
        if (!item) return null;
        items.push(item);
        if (tokens[at] === ',') at++;
        else if (tokens[at] !== ')') return null;
      }
      at++;
      return items.length === 1 ? items[0] : node(',', items);
    }
    if (!/^[\p{L}_]/u.test(token ?? '')) return null;
    at++;
    return node(token);
  };
  const application = () => {
    const head = atom();
    if (!head) return null;
    const args = [...head.args];
    while (tokens[at] !== undefined && !['->', ')', ','].includes(tokens[at])) {
      const arg = atom();
      if (!arg) return null;
      args.push(arg);
    }
    return { ...head, args };
  };
  function type() {
    const from = application();
    if (!from || tokens[at] !== '->') return from;
    at++;
    const to = type();
    return to && node('->', [from, to]);
  }
  let whole = type();
  if (!whole || at !== tokens.length) return null;
  const args = [];
  while (whole.name === '->') { args.push(whole.args[0]); whole = whole.args[1]; }
  return { args, result: whole, labels, classes };
}

const same = (a, b) => a.name === b.name && a.args.length === b.args.length && a.args.every((x, i) => same(x, b.args[i]));

// Whether a signature's type `s` can be read as the query's type `q`. `bound` maps
// the signature's variables to what the query has there; `cost.n` grows with each
// liberty taken, so that the closest signature comes first.
function unify(q, s, bound, cost) {
  if (s.variable) {
    // `f a` and `t a` take the query's `List a`.
    if (s.args.length > 0) {
      if (q.args.length !== s.args.length) return false;
      const head = bound.get(s.name);
      if (head === undefined) { bound.set(s.name, { ...q, args: [] }); if (!q.variable) cost.n += 1; }
      else if (head.name !== q.name) return false;
      return s.args.every((a, i) => unify(q.args[i], a, bound, cost));
    }
    const had = bound.get(s.name);
    if (had !== undefined) return same(had, q);
    if (!q.variable || q.args.length > 0) cost.n += 3;
    else if ([...bound.values()].some((v) => same(v, q))) cost.n += 4;
    bound.set(s.name, q);
    return true;
  }
  return !q.variable && q.name === s.name && q.args.length === s.args.length
    && s.args.every((a, i) => unify(q.args[i], a, bound, cost));
}

const orders = (list) => (list.length < 2 ? [list]
  : list.flatMap((x, i) => orders([...list.slice(0, i), ...list.slice(i + 1)]).map((rest) => [x, ...rest])));
const WRAPPERS = new Set(['Result', 'Option', 'Async']);

// How far signature `s` is from the query `q`, or null when it does not match.
// Arguments may be in another order, effect rows and constraints are not compared,
// and a result may come wrapped in `Result` or `Option`.
export function matchShape(q, s) {
  if (q.args.length !== s.args.length || q.args.length > 4) return null;
  let best = null;
  orders(s.args).forEach((args, order) => {
    for (const wrapped of [false, true]) {
      if (wrapped && (!WRAPPERS.has(s.result.name) || WRAPPERS.has(q.result.name) || s.result.args.length === 0)) continue;
      const bound = new Map();
      const cost = { n: (order > 0 ? 2 : 0) + (wrapped ? 6 : 0) };
      if (!args.every((a, i) => unify(q.args[i], a, bound, cost))) continue;
      const result = wrapped ? s.result.args.at(-1) : s.result;
      // A function that gives "any type" is not what someone asking for a `Bool` wants.
      if (result.variable && result.args.length === 0 && !q.result.variable && !bound.has(result.name)) cost.n += 3;
      if (!unify(q.result, result, bound, cost)) continue;
      if (!q.labels.every((l) => s.labels.includes(l))) cost.n += 8;
      if (q.classes.length > 0 && q.classes.every((c) => s.classes.includes(c))) cost.n -= 0.5;
      if (best === null || cost.n < best) best = cost.n;
    }
  });
  return best;
}

const MOST_COST = 7;

// The names whose signature has the query's shape, closest and best known first.
function byType(index, asked) {
  const named = new Set([...asked.args, asked.result].map((t) => t.name.toLowerCase()));
  const hits = [];
  for (const e of index.entries) {
    if (e.signature === undefined) {
      const at = e.library && ['function', 'value', 'method'].includes(e.kind) ? e.code.indexOf(' : ') : -1;
      e.signature = at < 0 ? null : parseType(e.code.slice(at + 3));
    }
    const cost = e.signature && matchShape(asked, e.signature);
    // A type that names `String` is more likely asked of the `string` module.
    // Past this, the signature is mostly variables that would take any type.
    if (cost !== null && cost <= MOST_COST) hits.push({ e, key: cost + e.level * 1.5 - (named.has(e.module) ? 0.5 : 0) });
  }
  return hits.sort((a, b) => a.key - b.key || a.e.order - b.e.order).map((h) => h.e);
}

// ── the text of a message ────────────────────────────────────────────────────
// A compiler message without what changes from one program to the next: names in
// backticks, effect rows, types and numbers.
export function messageWords(text) {
  return text.replace(/\[[A-Z]-[A-Z0-9-]+\]/g, ' ').replace(/`[^`]*`|<[^<>]*>/g, ' ')
    .split(/[^\p{L}\p{N}_-]+/u).filter((w) => w && !/[\p{Lu}\p{N}]/u.test(w));
}

const SMALL = new Set(['a', 'an', 'the', 'in', 'of', 'is', 'to', 'for', 'and', 'not', 'be', 'it', 'on', 'or', 'as', 'this']);

// The longest run of words, in order but not adjacent, that two lists share.
function shared(a, b) {
  const row = new Array(b.length + 1).fill(0);
  for (const x of a) {
    let corner = 0;
    b.forEach((y, j) => {
      const up = row[j + 1];
      row[j + 1] = x === y ? corner + 1 : Math.max(up, row[j]);
      corner = up;
    });
  }
  return row[b.length];
}

// 0 when the query is not this message, else up to 2.
function asMessage(asked, message) {
  const n = shared(asked, message);
  const ofMessage = n / message.length;
  const ofQuery = n / asked.length;
  return n >= 2 && (ofMessage >= 0.75 || (ofMessage >= 0.5 && ofQuery >= 0.8)) ? ofMessage + ofQuery : 0;
}

// ── did you mean ─────────────────────────────────────────────────────────────
// Edits between two words, a swap of neighbours counting as one.
function distance(a, b) {
  const rows = [Array.from({ length: b.length + 1 }, (_, j) => j)];
  for (let i = 1; i <= a.length; i++) {
    rows[i] = [i];
    for (let j = 1; j <= b.length; j++) {
      rows[i][j] = Math.min(rows[i - 1][j] + 1, rows[i][j - 1] + 1, rows[i - 1][j - 1] + (a[i - 1] === b[j - 1] ? 0 : 1));
      if (i > 1 && j > 1 && a[i - 1] === b[j - 2] && a[i - 2] === b[j - 1]) rows[i][j] = Math.min(rows[i][j], rows[i - 2][j - 2] + 1);
    }
  }
  return rows[a.length][b.length];
}

// Up to three names, or words a hand-written row answers, close to one misspelled word.
function nearest(index, word) {
  const asked = fold(word);
  const most = asked.length <= 4 ? 1 : 2;
  if (!/^[\p{L}_]{3,}$/u.test(word)) return [];
  const near = new Map();   // folded → [distance, level, shown]
  const see = (shown, level) => {
    const name = fold(shown);
    if (name === asked || name.length < 3 || Math.abs(name.length - asked.length) > most) return;
    const d = distance(asked, name);
    if (d <= most && (!near.has(name) || level < near.get(name)[1])) near.set(name, [d, level, shown]);
  };
  for (const e of index.entries) {
    if (!e.library || e.level >= 3 || e.kind === 'error code') continue;
    see(e.name, e.level);
    // `replace` is a word of `replaceAll` and no name of its own.
    for (const part of e.nameParts) if (part.length >= 5) see(part, e.level);
  }
  for (const key of index.answers.keys()) if (/^\p{L}+$/u.test(key)) see(key, 1);
  return [...near.values()].sort((a, b) => a[0] - b[0] || a[1] - b[1] || a[2].length - b[2].length).slice(0, 3).map((n) => n[2]);
}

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
  for (const [page, name, anchor, text, body, says] of data.sections) {
    const [path, title, kind, level] = data.pages[page];
    entries.push({ name, module: null, kind: data.kinds[kind], href: path + (anchor ? `#${anchor}` : ''), code: '', text,
      context: anchor ? title : '', level, library: data.kinds[kind] === 'error code', aliases: [], body,
      says: says ? says.split('|').map((m) => m.split(' ')) : [] });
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
  const q = query.trim().replace(/^`+(?=[^`])|(?<=[^`])`+$/g, '').replace(/\(\)$/, '')
    .replace(/^what(?: is|'s| does) +(?=[^\p{L}\p{N} ]+(?: mean)?\??$)/iu, '').replace(/(?<=[^\p{L}\p{N} ]) +mean\??$/u, '').slice(0, 200);
  if (q === '') return { total: 0, results: [], suggestions: [] };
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

    const words = messageWords(q);
    if (words.filter((w) => !SMALL.has(w)).length >= 2) {
      for (const e of index.entries) {
        const score = Math.max(0, ...(e.says ?? []).map((m) => asMessage(words, m)));
        if (score > 0) put(e, CLASS.answer, score);
      }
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
  let results = ranked.map((r) => r.e);
  const asked = q.includes('->') ? parseType(q.replace(/^\w+ *:(?!:) */, '')) : null;
  if (asked && asked.args.length > 0) {
    const typed = byType(index, asked);
    const taken = new Set(typed);
    const rest = results.filter((e) => !taken.has(e));
    const name = (e) => e.library && e.kind !== 'module';
    results = [...typed, ...rest.filter(name), ...rest.filter((e) => !name(e))];
  }
  const weak = results.length < 3 && !ranked.some((r) => r.cls > CLASS.all);
  return { total: results.length, results: results.slice(0, limit), suggestions: weak ? nearest(index, q) : [] };
}
