// browser_support.mjs — which programs the playground cannot run, and why.
//
// render_docs.mjs withholds the "Open in Playground" link from such a program and
// prints the reason; guide_wasm_differential.mjs recomputes it. Nothing here lists
// pages or library functions. The names come from three places:
//
//   - stdlib/runtime.mdk: an extern whose effect row names a label the browser
//     target does not grant (medaka_host.mjs PROFILES, the compiler's target table);
//   - compiler/backend/extern_catalog.mdk: an extern with no wasm lowering;
//   - stdlib/*.mdk: a library function that reaches one of those, found by
//     following the names each top-level definition mentions.
//
// A program that reads a file it did not write also fails: the playground starts
// with an empty file system.

import { readFileSync, readdirSync } from 'node:fs';
import { join } from 'node:path';

import { PROFILES, SLICES, withheldExterns } from './medaka_host.mjs';

const BROWSER = 'wasmgc/browser-worker';

// The sentence that follows "This example uses `x`, ".
const WHY = {
  Exec: 'which starts another program',
  Net: 'which uses the network',
  Env: 'which reads the environment',
  Stdin: 'which reads standard input',
  args: 'which reads command-line arguments',
  exit: 'which ends the program with an exit status',
  handle: 'which opens a file handle',
  gap: 'which has no browser implementation',
  foreign: 'which calls a C library',
};

const stripComments = (src) => src
  .replace(/\{-[\s\S]*?-\}/g, '')
  .replace(/("(?:\\.|[^"\\\n])*")|--.*$/gm, (all, string) => string ?? '');
// Also the strings, whose interpolations are code.
const codeOnly = (src) => stripComments(src)
  .replace(/"(?:\\.|[^"\\\n])*"/g, (s) => (s.match(/\\\{[^}]*\}/g) ?? []).map((i) => i.slice(2, -1)).join(' '));

// `name` → the sentence's end, for the externs themselves.
export function withheldPrimitives(repoRoot, runtime, catalog) {
  const out = new Map();
  const grants = PROFILES[BROWSER].grants;
  for (const [, name, type] of runtime.matchAll(/^extern (\w+)\s*:((?:.*\n)(?:[ \t]+.*\n)*)/gm)) {
    const row = [...type.matchAll(/<([^<>]*)>/g)].flatMap((m) => m[1].split(','))
      .map((item) => item.trim().split(/\s/)[0]);
    const label = row.find((l) => /^[A-Z]/.test(l) && l !== 'IO' && !grants.includes(l));
    if (label) out.set(name, WHY[label] ?? WHY.gap);
  }
  // `ExternRow "name" <llvm> <wasm> <eval>`: the second disposition is wasm's.
  for (const row of catalog.split(/\bExternRow\b/).slice(1)) {
    const name = /^\s*"([\w$]+)"/.exec(row)?.[1];
    if (!name || out.has(name)) continue;
    const parts = topLevelTerms(row.slice(row.indexOf(`"${name}"`) + name.length + 2));
    if (parts[1]?.startsWith('(NotProvided')) out.set(name, name.startsWith('file') ? WHY.handle : WHY.gap);
  }
  const withheld = new Set(withheldExterns(BROWSER));
  for (const [slice, { externs = [] }] of Object.entries(SLICES)) {
    for (const name of externs) {
      if (withheld.has(name) && !out.has(name)) out.set(name, WHY[slice] ?? WHY.gap);
    }
  }
  return out;
}

// The first terms of `(a b) C (d)`, a parenthesised term kept whole.
function topLevelTerms(text) {
  const terms = [];
  let depth = 0;
  let term = '';
  for (const c of text) {
    if (depth === 0 && /\s/.test(c)) {
      if (term) terms.push(term);
      term = '';
    } else {
      term += c;
      if (c === '(') depth++;
      else if (c === ')') depth--;
    }
    if (terms.length === 3) break;
  }
  return terms;
}

const IMPORT_RE = /^(?:export\s+)?import\s+([a-z][\w]*(?:\.[a-z]\w*)*)(?:\.\{([^}]*)\}|\.(\*)|[ \t]+as[ \t]+([A-Z]\w*))?/gm;

// `hash_map` is `HashMap.`, `crypto.sha256` is `Sha256.`.
const qualifier = (module) => module.split('.').at(-1).split('_')
  .map((w) => w[0].toUpperCase() + w.slice(1)).join('');

function importsOf(code) {
  return [...code.matchAll(IMPORT_RE)].map(([, module, names, star, alias]) => ({
    module,
    names: names ? names.split(',').map((n) => n.trim()).filter((n) => /^[a-z]\w*$/.test(n)) : [],
    star: star === '*',
    as: alias ?? null,
  }));
}

// Each top-level value of a module, with the names its clauses mention.
function definitions(code) {
  const out = new Map();
  let current = null;
  for (const line of code.split('\n')) {
    if (/^\S/.test(line)) {
      const head = /^([a-z]\w*)(?![\w']*\s*:)([^=]*)(=.*)?$/.exec(line);
      current = null;
      if (head && !['import', 'export', 'public', 'data', 'type', 'interface', 'impl', 'test', 'prop', 'extern', 'newtype', 'bench', 'effect'].includes(head[1])) {
        current = out.get(head[1]) ?? out.set(head[1], { params: new Set(), body: [] }).get(head[1]);
        for (const p of head[2].match(/\b[a-z]\w*/g) ?? []) current.params.add(p);
        current.body.push(head[3] ?? '');
      }
    } else if (current) current.body.push(line);
  }
  return out;
}

function readModules(dir, prefix = '') {
  const out = new Map();
  for (const entry of readdirSync(dir, { withFileTypes: true })) {
    if (entry.isDirectory()) {
      for (const [k, v] of readModules(join(dir, entry.name), `${prefix}${entry.name}.`)) out.set(k, v);
    } else if (entry.name.endsWith('.mdk') && !entry.name.endsWith('_test.mdk') && entry.name !== 'runtime.mdk') {
      out.set(prefix + entry.name.slice(0, -4), readFileSync(join(dir, entry.name), 'utf8'));
    }
  }
  return out;
}

const MENTION_RE = /(?<![.\w'])(?:([A-Z]\w*)\.)?([a-z]\w*)/g;

// A program that starts a process and then sets an exit status is refused for the
// process, so the page names that.
const RANK = [WHY.Exec, WHY.Net, WHY.handle, WHY.Stdin, WHY.args, WHY.Env, WHY.gap, WHY.exit];

// A foreign function the program declares itself, with no `bind js` clause for
// the browser to call.
function foreignCall(code) {
  for (const [, name, clauses] of code.matchAll(/^(?:export\s+)?extern\s+(\w+)\s*:.*\n((?:[ \t]+.*\n?)*)/gm)) {
    if (!/^[ \t]+bind js\b/m.test(clauses)) return name;
  }
  return null;
}

// For a piece of code, the withheld name it mentions whose reason ranks first, as
// [written, why]. `lookup(q, name)` answers what a name means here.
function worstMention(code, lookup, skip = () => false) {
  let found = null;
  for (const [written, q, name] of code.matchAll(MENTION_RE)) {
    if (!q && skip(name)) continue;
    const why = lookup(q ?? null, name);
    if (why && (!found || RANK.indexOf(why) < RANK.indexOf(found[1]))) found = [written, why];
  }
  return found;
}

// What the names of one module or program mean: its own definitions first, then
// what it imports, then the primitives and the prelude.
function resolver(imports, modules, prims, own) {
  return (q, name) => {
    if (q) {
      for (const i of imports) {
        if (q === (i.as ?? qualifier(i.module)) && modules.get(i.module)?.has(name)) return modules.get(i.module).get(name);
      }
      return null;
    }
    if (own?.has(name)) return own.get(name);
    for (const i of imports) {
      if ((i.star || i.names.includes(name)) && modules.get(i.module)?.has(name)) return modules.get(i.module).get(name);
    }
    return prims.get(name) ?? modules.get('core')?.get(name) ?? null;
  };
}

// module → (name → why), for every library function that reaches a withheld one.
export function libraryNeeds(stdlib, prims) {
  const sources = [...stdlib].map(([module, source]) => {
    const code = codeOnly(source);
    return { module, imports: importsOf(code), defs: definitions(code) };
  });
  const needs = new Map(sources.map(({ module }) => [module, new Map()]));
  for (let changed = true; changed;) {
    changed = false;
    for (const { module, imports, defs } of sources) {
      const own = needs.get(module);
      for (const [name, { params, body }] of defs) {
        if (own.has(name)) continue;
        const resolve = resolver(imports, needs, prims, own);
        const hit = worstMention(body.join('\n'), resolve, (n) => n === name || params.has(n)
          // A local definition that reaches nothing hides a primitive of its name.
          || (defs.has(n) && !own.has(n)));
        if (hit) { own.set(name, hit[1]); changed = true; }
      }
    }
  }
  return needs;
}

// The functions of the file library that read a path which has to be there
// already, and those that only write.
function fileNames(stdlib) {
  const reads = new Set();
  const writes = new Set(['writeFile', 'writeFileBytes', 'appendFile']);
  for (const [, source] of stdlib) {
    for (const [, name, type] of stripComments(source).matchAll(/^(\w+) :((?:.*\n)(?:[ \t]+.*\n)*)/gm)) {
      if (/<[^<>]*\bFileRead\b/.test(type)) reads.add(name);
      else if (/<[^<>]*\bFileWrite\b/.test(type)) writes.add(name);
    }
  }
  return { reads, writes };
}

// The path a program reads and expects to find: it hands a literal path to a
// reader, stops if that fails (`resultOrPanic`), and writes no file itself.
function missingFile(program, files) {
  const code = stripComments(program);
  const names = new Set(codeOnly(program).match(/[a-z]\w*/g));
  if (!names.has('resultOrPanic') || [...names].some((n) => files.writes.has(n))) return null;
  for (const m of code.matchAll(/(?<![\w'])([a-z]\w*)\s*(?:\[\s*\(\s*)?"([^"\\\n]+)"/g)) {
    if (files.reads.has(m[1])) return m[2];
  }
  return null;
}

// Read once per build. `explain(program)` is null, or what a page says about it.
export function browserSupport(repoRoot) {
  const read = (...p) => readFileSync(join(repoRoot, ...p), 'utf8');
  const prims = withheldPrimitives(repoRoot, read('stdlib', 'runtime.mdk'), read('compiler', 'backend', 'extern_catalog.mdk'));
  const stdlib = readModules(join(repoRoot, 'stdlib'));
  const modules = libraryNeeds(stdlib, prims);
  const files = fileNames(stdlib);
  return {
    // {name} is a function that cannot run in a browser, {path} a file that is not there.
    explain(program) {
      const own = foreignCall(stripComments(program));
      if (own) return { name: own, why: WHY.foreign };
      const code = codeOnly(program);
      const defined = definitions(code);
      const resolve = resolver(importsOf(code), modules, prims, null);
      const hit = worstMention(code.replace(IMPORT_RE, ''), resolve, (n) => defined.has(n));
      if (hit) return { name: hit[0], why: hit[1] };
      const path = missingFile(program, files);
      return path === null ? null : { path };
    },
  };
}
