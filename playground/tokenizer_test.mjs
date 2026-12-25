#!/usr/bin/env node
// tokenizer_test.mjs — unit tests for medaka_tokenizer.js (the CM6 StreamParser
// body).  Drives the tokenizer exactly as StreamLanguage does — a fresh
// StringStream per line, `stream.start = stream.pos` before each token, state
// carried across lines — and asserts the emitted (text, class) token stream.
//
// StringStream is imported from the vendored CM6 bundle (no import-map needed in
// node: a direct relative import resolves it).
//
// Usage: node tokenizer_test.mjs   (node v24 — v20 is fine for this pure test)

import { StringStream } from './vendor/codemirror/codemirror.js';
import { startState, token } from './medaka_tokenizer.js';

// Tokenize a whole (possibly multi-line) source into [{text, type}], skipping
// whitespace/null tokens.  Mirrors StreamLanguage's per-line driver.
function tokenize(src) {
  const state = startState();
  const out = [];
  for (const line of src.split('\n')) {
    const stream = new StringStream(line, 2, 2);
    if (line.length === 0) continue;              // StreamLanguage: blankLine
    let guard = 0;
    while (!stream.eol()) {
      stream.start = stream.pos;
      const type = token(stream, state);
      if (stream.pos === stream.start) stream.next();   // ensure progress
      const text = line.slice(stream.start, stream.pos);
      if (type) out.push({ text, type });
      if (++guard > 10000) throw new Error('tokenizer did not terminate on: ' + line);
    }
  }
  return out;
}

let pass = 0, fail = 0;
function check(name, ok, detail) {
  if (ok) { console.log('  PASS: ' + name); pass++; }
  else { console.error('  FAIL: ' + name + (detail ? '\n        ' + detail : '')); fail++; }
}

// Does the token stream contain a {text,type} pair?
function has(toks, text, type) {
  return toks.some((t) => t.text === text && t.type === type);
}
function typeOf(toks, text) {
  const t = toks.find((x) => x.text === text);
  return t ? t.type : '(absent)';
}

console.log('\n=== Medaka tokenizer unit tests ===\n');

// 1. keywords vs TUpper ctor vs TIdent
{
  const t = tokenize('let match foo baz data impl Bar');
  check('keyword: let', has(t, 'let', 'keyword'));
  check('keyword: match', has(t, 'match', 'keyword'));
  check('declKeyword: data', has(t, 'data', 'declKeyword'));
  check('declKeyword: impl', has(t, 'impl', 'declKeyword'));
  check('lower ident → variableName (foo)', typeOf(t, 'foo') === 'variableName', 'got ' + typeOf(t, 'foo'));
  check('Upper ident after impl → interface (Bar)', typeOf(t, 'Bar') === 'interface', 'got ' + typeOf(t, 'Bar'));
  check('lower ident → variableName (baz)', typeOf(t, 'baz') === 'variableName');
}

// 2. True/False are TUpper bool, NOT keyword
{
  const t = tokenize('x = True\ny = False');
  check('True → bool (not keyword)', typeOf(t, 'True') === 'bool', 'got ' + typeOf(t, 'True'));
  check('False → bool (not keyword)', typeOf(t, 'False') === 'bool', 'got ' + typeOf(t, 'False'));
}

// 3. nested block comment {- {- -} -}
{
  const t = tokenize('a {- outer {- inner -} still -} b');
  check('code before comment: a', typeOf(t, 'a') === 'variableName');
  check('code after nested comment: b', typeOf(t, 'b') === 'variableName',
    'got ' + typeOf(t, 'b') + ' — full: ' + JSON.stringify(t));
  const comments = t.filter((x) => x.type === 'comment');
  check('comment body classified as comment', comments.length > 0);
}

// 3b. multi-line block comment stays comment across lines
{
  const t = tokenize('foo {- line one\nstill comment -} bar');
  check('multiline block comment: foo before', typeOf(t, 'foo') === 'variableName');
  check('multiline block comment: bar after', typeOf(t, 'bar') === 'variableName',
    'got ' + typeOf(t, 'bar'));
}

// 4. line comment
{
  const t = tokenize('x = 1 -- trailing comment');
  check('line comment classified', t.some((x) => x.type === 'comment' && x.text.includes('trailing')));
}

// 5. string with interpolation  "a \{x} b"
{
  const t = tokenize('s = "a \\{x} b"');
  check('string literal quote', has(t, '"', 'string'));
  check('interp opener \\{ → interpolation', has(t, '\\{', 'interpolation'),
    'toks: ' + JSON.stringify(t));
  check('interp code x → variableName', typeOf(t, 'x') === 'variableName');
  check('interp closer } → interpolation', has(t, '}', 'interpolation'));
  // "b " after the interp is string again
  check('string resumes after interp', t.filter((x) => x.type === 'string').length >= 2);
}

// 6. triple string
{
  const t = tokenize('s = """triple"""');
  const strs = t.filter((x) => x.type === 'string');
  check('triple string opener """', strs.some((x) => x.text === '"""'), 'toks: ' + JSON.stringify(t));
  check('triple string body', strs.some((x) => x.text.includes('triple')));
}

// 6a. raw literals: no escape, no interpolation, and the code after resumes
{
  const one = tokenize('p = r"\\d+\\{x}" ++ after');
  check('raw one-line literal is all string', one.filter((x) => x.type === 'string').map((x) => x.text).join('') === 'r"\\d+\\{x}"',
    'toks: ' + JSON.stringify(one));
  check('raw one-line: no escape, no interpolation', !one.some((x) => x.type === 'escape' || x.type === 'interpolation'));
  check('raw one-line: after is code', typeOf(one, 'after') === 'variableName');
  const hashed = tokenize('p = r#"say "hi""# ++ after');
  check('hashed raw literal ends at "#', hashed.filter((x) => x.type === 'string').map((x) => x.text).join('') === 'r#"say "hi""#',
    'toks: ' + JSON.stringify(hashed));
  check('hashed raw: after is code', typeOf(hashed, 'after') === 'variableName');
  const two = tokenize('p = r##"a"#b"## ++ after');
  check('two hashes pass a "# in the text', two.filter((x) => x.type === 'string').map((x) => x.text).join('') === 'r##"a"#b"##');
  const lines = tokenize('p = r#"\n  let s = """\n  x "\n"#\nafter = 1');
  check('hashed raw spans lines: body is string', typeOf(lines, '  let s = """') === 'string', 'toks: ' + JSON.stringify(lines));
  check('hashed raw spans lines: after is code', typeOf(lines, 'after') === 'variableName');
  const triple = tokenize('p = r"""a "b" \\{c}""" ++ after');
  check('raw triple: after is code', typeOf(triple, 'after') === 'variableName' && !triple.some((x) => x.type === 'interpolation'));
  const ident = tokenize('xr"a" ++ r "b"');
  check('an identifier ending in r is not a raw prefix', typeOf(ident, 'xr') === 'variableName' && typeOf(ident, 'r') === 'variableName',
    'toks: ' + JSON.stringify(ident));
}

// 6b. multi-line triple string
{
  const t = tokenize('s = """line1\nline2"""\nafter = 1');
  check('triple spans lines: after is code', typeOf(t, 'after') === 'variableName',
    'got ' + typeOf(t, 'after'));
}

// 7. numeric literals: hex / bin / oct / decimal / float
{
  const t = tokenize('a = 0xFF\nb = 0b1010\nc = 0o777\nd = 42\ne = 3.14');
  check('hex 0xFF → number', typeOf(t, '0xFF') === 'number', 'got ' + typeOf(t, '0xFF'));
  check('bin 0b1010 → number', typeOf(t, '0b1010') === 'number', 'got ' + typeOf(t, '0b1010'));
  check('oct 0o777 → number', typeOf(t, '0o777') === 'number', 'got ' + typeOf(t, '0o777'));
  check('decimal 42 → number', typeOf(t, '42') === 'number');
  check('float 3.14 → number', typeOf(t, '3.14') === 'number', 'got ' + typeOf(t, '3.14'));
}

// 8. an operator run
{
  const t = tokenize('r = a ++ b |> f >> g == h && i');
  for (const op of ['++', '|>', '>>', '==', '&&']) {
    check('operator ' + op, typeOf(t, op) === 'operator', 'got ' + typeOf(t, op));
  }
}

// 9. backtick infix
{
  const t = tokenize('z = a `mod` b');
  check('backtick infix `mod`', typeOf(t, '`mod`') === 'operator', 'toks: ' + JSON.stringify(t));
}

// 10. char literal
{
  const t = tokenize("c = 'a'");
  check("char literal 'a'", typeOf(t, "'a'") === 'character', 'got ' + typeOf(t, "'a'"));
}

// 10b. byte literal b'a' and b'\xFF' are character tokens (the b prefix included)
{
  const t = tokenize("c = b'a' + b'\\xFF'");
  check("byte literal b'a'", typeOf(t, "b'a'") === 'character', 'got ' + typeOf(t, "b'a'"));
  check("byte literal b'\\xFF'", typeOf(t, "b'\\xFF'") === 'character', 'got ' + typeOf(t, "b'\\xFF'"));
}

// N. type names vs data constructors (positional, see tokenizer header)
{
  const t = tokenize('data Shape\n  = Circle Float\n  | Rect Float Float\n\narea : Shape -> Float\narea (Circle r) = 3.14 * r * r\n\nmain =\n  let shapes = [Circle 1.0, Rect 3.0 4.0]\n  println "\\{map area shapes}"');
  const kinds = (text) => t.filter((x) => x.text === text).map((x) => x.type);
  check('data head is a typeName', kinds('Shape')[0] === 'typeName', 'got ' + kinds('Shape'));
  check('ctor after `=` in data body', kinds('Circle')[0] === 'constructor', 'got ' + kinds('Circle'));
  check('ctor after `|` in data body', kinds('Rect')[0] === 'constructor', 'got ' + kinds('Rect'));
  check('ctor argument is a typeName', kinds('Float').every((k) => k === 'typeName'), 'got ' + kinds('Float'));
  check('signature types after `:`', kinds('Shape')[1] === 'typeName', 'got ' + kinds('Shape'));
  check('pattern position is a constructor', kinds('Circle')[1] === 'constructor', 'got ' + kinds('Circle'));
  check('expression position is a constructor', kinds('Circle')[2] === 'constructor' && kinds('Rect')[1] === 'constructor',
        'got ' + kinds('Circle') + ' / ' + kinds('Rect'));
}
{
  const t = tokenize('let x : Int = Just 5\ntype Pair = (Int, Int)\nimpl Show Shape where\n  show (Circle r) = "c"\nimport map as M\nsizes = M.get 1 m');
  check('annotated let: type before `=`', typeOf(t, 'Int') === 'typeName');
  check('annotated let: ctor after `=`', typeOf(t, 'Just') === 'constructor', 'got ' + typeOf(t, 'Just'));
  check('type alias rhs stays type position', t.filter((x) => x.text === 'Int').every((x) => x.type === 'typeName'));
  check('impl head: interface, then types', typeOf(t, 'Show') === 'interface' && typeOf(t, 'Shape') === 'typeName');
  check('impl body is expression position', typeOf(t, 'Circle') === 'constructor', 'got ' + typeOf(t, 'Circle'));
  check('module alias is moduleName', t.filter((x) => x.text === 'M').every((x) => x.type === 'moduleName'),
        'got ' + t.filter((x) => x.text === 'M').map((x) => x.type));
}

// P. rows read the same everywhere (#3705 part 1)
{
  const t = tokenize('signCommitDigest : SecretKey ->\n  Bytes ->\n  <Sign "commit"> Result String Signature');
  for (const n of ['SecretKey', 'Bytes', 'Sign', 'Result', 'String', 'Signature']) {
    check('wrapped signature: ' + n + ' is typeName', typeOf(t, n) === (n === 'Sign' ? 'effectLabel' : 'typeName'), 'got ' + typeOf(t, n));
  }
}
{
  const t = tokenize('export effect Sign Set   -- spends the key\neffect Audit');
  check('effect decl: label is effectLabel', typeOf(t, 'Sign') === 'effectLabel', 'got ' + typeOf(t, 'Sign'));
  check('effect decl: domain kind is typeName', typeOf(t, 'Set') === 'typeName', 'got ' + typeOf(t, 'Set'));
  check('effect decl: bare label is effectLabel', typeOf(t, 'Audit') === 'effectLabel', 'got ' + typeOf(t, 'Audit'));
}
{
  const t = tokenize('f : Int ->\n  Result String (Server <Mint {"access", "refresh"}, Sign "commit">)');
  for (const n of ['Result', 'String', 'Server', 'Mint', 'Sign']) {
    check('wrapped effect row: ' + n + ' class', typeOf(t, n) === (n === 'Mint' || n === 'Sign' ? 'effectLabel' : 'typeName'), 'got ' + typeOf(t, n));
  }
  const u = tokenize('g : Int ->\n  Server <Mint {"a",\n    "b"},\n   Sign "c"> Int');
  check('row split after `,` keeps Sign effectLabel', typeOf(u, 'Sign') === 'effectLabel', 'got ' + typeOf(u, 'Sign'));
}
{
  const src = 'xs = [\n  Some 1,\n  None,\n  Some 2]\nshapes = foo (\n  Circle 1.0,\n  Rect 2.0 3.0\n  )\nr = { a = Some 1,\n  b = Circle 2.0 }\nh = bar {\n  Some 3 }';
  const t = tokenize(src);
  const all = t.filter((x) => /^(Some|None|Circle|Rect)$/.test(x.text));
  check('expression continuation lines keep constructors',
        all.length === 8 && all.every((x) => x.type === 'constructor'), JSON.stringify(all));
}

// Q. effect labels, type variables, effect variables (#3705 part 2)
{
  const t = tokenize('signCommitDigest : SecretKey ->\n  Bytes ->\n  <Sign "commit"> Result String Signature\nopen : <FileRead path> Int');
  check('row label is effectLabel', typeOf(t, 'Sign') === 'effectLabel', 'got ' + typeOf(t, 'Sign'));
  check('row with domain: label is effectLabel', typeOf(t, 'FileRead') === 'effectLabel', 'got ' + typeOf(t, 'FileRead'));
  check('row domain variable is effectVar', typeOf(t, 'path') === 'effectVar', 'got ' + typeOf(t, 'path'));
  check('wrapped signature types stay typeName', typeOf(t, 'Bytes') === 'typeName' && typeOf(t, 'Result') === 'typeName');
}
{
  const t = tokenize('effect Audit\nexport effect Sign Set');
  check('effect decl: name is effectLabel', t.filter((x) => x.text === 'Audit' || x.text === 'Sign').every((x) => x.type === 'effectLabel'));
  check('effect decl: domain kind stays typeName', typeOf(t, 'Set') === 'typeName', 'got ' + typeOf(t, 'Set'));
}
{
  const t = tokenize('handle : Server e -> Request -> <e> Response\nf : Int -> <Clock | e> Int');
  const es = t.filter((x) => x.text === 'e').map((x) => x.type);
  check('type variable vs effect variable', es.join() === 'typeVar,effectVar,effectVar', 'got ' + es);
}
{
  const t = tokenize('data Box a = Box a\nimport map.{Map, get}');
  check('data type parameter is typeVar', t.filter((x) => x.text === 'a').every((x) => x.type === 'typeVar'),
        'got ' + t.filter((x) => x.text === 'a').map((x) => x.type));
  check('import names are not typeVar', typeOf(t, 'get') === 'variableName' && typeOf(t, 'map') === 'moduleName',
        'got ' + typeOf(t, 'get') + ',' + typeOf(t, 'map'));
}
{
  const t = tokenize('g = if a < b then xs -> y else foo > bar\nh = Some a');
  const lower = t.filter((x) => /^[a-z]/.test(x.text) && !['if', 'then', 'else', 'g', 'h'].includes(x.text));
  check('expression line: lowercase identifiers stay variableName', lower.every((x) => x.type === 'variableName'), JSON.stringify(lower));
  check('expression line: < > -> stay operators', t.filter((x) => ['<', '>', '->'].includes(x.text)).every((x) => x.type === 'operator'));
  check('expression line: constructor unchanged', typeOf(t, 'Some') === 'constructor');
}

// R. type position ends where the type does (F8)
{
  const t = tokenize('data Post = Post { author : String, text : String }\ndata Box a = Box { items : List a, n : Int }');
  check('record field declarations are field',
        ['author', 'text', 'items', 'n'].every((n) => typeOf(t, n) === 'field'),
        ['author', 'text', 'items', 'n'].map((n) => typeOf(t, n)).join());
  check('record field type variable stays typeVar', t.filter((x) => x.text === 'a').every((x) => x.type === 'typeVar'));
}
{
  const t = tokenize('list = let nums = [1, 2, 3] : List Int in if True then nums else []');
  check('ascription ends at `in`: later nums is variableName', t.filter((x) => x.text === 'nums').every((x) => x.type === 'variableName'));
  const u = tokenize('z = println (length (xs : List Int) + count)');
  check('ascription ends at closing paren', typeOf(u, 'count') === 'variableName', 'got ' + typeOf(u, 'count'));
  check('ascribed type is still typeName', typeOf(u, 'List') === 'typeName' && typeOf(u, 'Int') === 'typeName');
  const v = tokenize('w = (a : List Int, b)');
  check('ascription ends at `,`', typeOf(v, 'b') === 'variableName', 'got ' + typeOf(v, 'b'));
}
{
  const t = tokenize('import support.util.{\n  lookupAssoc,\n  contains,\n}\nmain = 1');
  check('multi-line import members stay variableName', typeOf(t, 'lookupAssoc') === 'variableName' && typeOf(t, 'contains') === 'variableName',
        typeOf(t, 'lookupAssoc') + ',' + typeOf(t, 'contains'));
}
{
  const t = tokenize('f = (x : Int) => x + y');
  check('annotated lambda body is variableName', t.filter((x) => x.text === 'y' || (x.text === 'x' && x.type !== 'variableName')).every((x) => x.type === 'variableName'));
  const u = tokenize('g = (n : Int) < m');
  check('comparison after ascription is not an effect row', typeOf(u, 'm') === 'variableName', 'got ' + typeOf(u, 'm'));
  const w = tokenize('f : Int -> <Clock, Sign> a\ng : (Int, a) -> a');
  check('signature type variables and rows unchanged', typeOf(w, 'a') === 'typeVar' || has(w, 'a', 'typeVar'));
}

// S. a wrapped signature highlights like an unwrapped one (#3718)
{
  const t = tokenize('h : Int ->\n  <Store "a/*">\n  Result String Int');
  check('row ending a line: later lines stay type position',
        ['Result', 'String', 'Int'].every((n) => typeOf(t, n) === 'typeName'), ['Result', 'String', 'Int'].map((n) => typeOf(t, n)).join());
  const u = tokenize('f : <Http Host=host Method=method> Int');
  check('row `Label=domain` binding keeps type position', typeOf(u, 'Int') === 'typeName', 'got ' + typeOf(u, 'Int'));
  const v = tokenize('g :\n  Int -> String');
  check('signature wrapped after `:`', typeOf(v, 'Int') === 'typeName' && typeOf(v, 'String') === 'typeName', 'got ' + typeOf(v, 'Int') + ',' + typeOf(v, 'String'));
  const w = tokenize('g : Int\n  -> String');
  check('signature wrapped before `->`', typeOf(w, 'String') === 'typeName', 'got ' + typeOf(w, 'String'));
  const x = tokenize('x = (n : Int < m)');
  check('`<` comparison inside an ascription is not a row', typeOf(x, 'm') === 'variableName', 'got ' + typeOf(x, 'm'));
  const y = tokenize('data Box a = { items : List a }');
  check('record body straight after `=`: field type is typeName', typeOf(y, 'List') === 'typeName', 'got ' + typeOf(y, 'List'));
}

// T. a Python-style line ending in `:` does not open type position (#3718)
{
  for (const head of ['for x in [1,2,3]:', 'if x > 0:', 'elif x > 0:', 'class Foo:', 'try:', 'except:', 'finally:']) {
    const t = tokenize(head + '\n  println x');
    const xs = t.filter((k) => k.text === 'x').map((k) => k.type);
    check('python-style `' + head + '`: next line x is not typeVar', xs[xs.length - 1] === 'variableName', 'got ' + xs);
  }
  const e = tokenize('export g :\n  Int -> String');
  check('modifier-led signature wrapped after `:`', typeOf(e, 'Int') === 'typeName' && typeOf(e, 'String') === 'typeName');
}

// U. interface, moduleName, field, attribute, declKeyword (#3762)
{
  const kinds = (src, type) => tokenize(src).filter((x) => x.type === type).map((x) => x.text).join();
  const row = (name, src, type, want) => check(type + ': ' + name, kinds(src, type) === want, 'got ' + kinds(src, type));

  row('interface head', 'interface Priced a requires Eq a, Debug a where', 'interface', 'Priced,Eq,Debug');
  row('impl head, not its type', 'impl Display Tree where', 'interface', 'Display');
  row('impl requires list', 'export impl Eq (Pair a b) requires Eq a, Ord (List b) where', 'interface', 'Eq,Eq,Ord');
  row('deriving list', 'data T = A | B deriving (Eq, Debug)', 'interface', 'Eq,Debug');
  row('deriving list over two lines', 'data T = A\n  deriving (Eq,\n    Debug)', 'interface', 'Eq,Debug');
  row('one constraint', 'show : Display a => a -> String', 'interface', 'Display');
  row('constraint on a compound type', 'f : Eq (List a) => a -> Int', 'interface', 'Eq');
  row('constraint list', 'f : (Eq a, Ord (List b)) => a -> b -> Int', 'interface', 'Eq,Ord');
  row('no constraint', 'f : (Tree, List a) -> Int', 'interface', '');
  row('lambda parameter patterns', 'f = (Some x) => x', 'interface', '');
  row('annotated lambda parameter', 'f = (x : Int) => x', 'interface', '');
  row('match arms', 'f x = match x\n  Circle r => r\n  Pair (Some a, None) => a', 'interface', '');

  row('qualifier in an expression and a type', 'f : M.Map Int -> Int\nf m = M.get 1 m', 'moduleName', 'M,M');
  row('import path', 'import string.{split, Regex}', 'moduleName', 'string');
  row('import alias', 'import crypto.sha256 as Sha', 'moduleName', 'crypto,sha256,Sha');
  row('constructor before a composition is no qualifier', 'f = Some . g', 'moduleName', '');

  row('projection', 'f r = r.x + (g r).y + r.in1.z', 'field', 'x,y,in1,z');
  row('qualified name is no field', 'f = M.get', 'field', '');
  row('range is no projection', 'f = [lo..hi]', 'field', '');
  row('record literal with a pun', 'p = Point { x = 1, y }', 'field', 'x,y');
  row('record update', 'q = { p | x = y, z = 2 }', 'field', 'x,z');
  row('record over lines', 'p = Point {\n  x = a,\n  y = b\n}', 'field', 'x,y');
  row('record pattern', 'f (Point { x = 0, ... }) = 1', 'field', 'x');
  row('field value is no field', 'p = { x = let k = 1 in k }', 'field', 'x');
  row('set and map literals', 's = Set { a, b }\nm = Map { a => b, c => d }', 'field', '');
  row('comparison in braces', 's = Set { a == b, c }', 'field', '');
  row('import members', 'import map.{get, insert}', 'field', '');
  row('named parameter', 'f : (path : String) -> Int', 'field', '');

  row('declaration attribute', '@inline\nf x = x', 'attribute', '@inline');
  row('authority binders', 'f : (a : String @Store) -> (b : String @"127.0.0.1") -> Int', 'attribute', '@Store,@"127.0.0.1"');
  row('as-pattern', 'f xs@(x :: _) = n@y', 'attribute', '');

  row('declaration keywords', 'export import a.b\npublic export data T = A deriving (Eq)\nimpl Eq T where\neffect Net', 'declKeyword',
      'export,import,public,export,data,deriving,impl,effect');
  row('expression keywords', 'f x = if x then 1 else match x', 'keyword', 'if,then,else,match');
}

console.log('\n=== ' + pass + ' pass / ' + fail + ' fail ===\n');
process.exit(fail > 0 ? 1 : 0);
