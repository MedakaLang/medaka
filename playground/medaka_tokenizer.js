// medaka_tokenizer.js — a hand-written stream tokenizer for Medaka, matching the
// compiler lexer's token classes (compiler/frontend/lex_scan.mdk; census in
// PLAYGROUND-EDITOR-DESIGN.md §5).  It is a CodeMirror-6 StreamParser body, but
// it has NO CodeMirror imports so it can be unit-tested in isolation over any
// object implementing the CM6 StringStream surface (peek/next/eat/eatSpace/
// match/eol/pos/string).  medaka_lang.js wires it into a real StreamLanguage.
//
// token() returns one of these class names per token (mapped to highlight tags
// by medaka_lang.js's tokenTable):
//   keyword comment string character number typeName constructor variableName
//   operator punctuation bool escape interpolation typeVar effectLabel effectVar
//   declKeyword interface moduleName field attribute
//
// typeVar is a lowercase identifier in type position; effectLabel an uppercase
// name inside a `< … >` row or the name after `effect`; effectVar a lowercase
// name inside a row (`e` in `<e>`, `<Clock | e>`).  Like typeName, all three
// are positional guesses.
//
// declKeyword is a keyword that opens or modifies a declaration or a clause of
// one (`data`, `import`, `deriving`); keyword is the rest. interface is the name
// after `interface`/`impl`, each head of a `requires` or `deriving` list, and
// each head of a constraint before `=>`. moduleName is a qualifier (`M` in
// `M.get`), an import's path and its alias. field is a record field: after `.`
// on a value, and before `=` or `:` in braces, with the punned names beside one.
// attribute is `@` with the name or the string after it (`@inline`, `@Store`,
// `@"127.0.0.1"`), but not the `@` of an as-pattern (`xs@(x :: _)`).
//
// typeName vs constructor is a POSITIONAL guess, not a parse: an uppercase
// identifier is a type in type position and a constructor everywhere else.
// Type position is line-local — it opens at a single `:` (an annotation),
// after `data`/`type`/`newtype`/`interface`/`impl`/`requires`/`deriving`/
// `import`, and closes at end of line or at the `=` of an annotated binding.
// Inside a `data` body (which spans its indented continuation lines) the
// first uppercase name after each `=` / `|` is the constructor and the rest
// of that alternative is types. A top-level (column-0) line resets both.
//
// The stateful pieces are handled through the parser state object:
//   blockComment : nesting depth of `{- {- -} -}` block comments (0 = outside)
//   strKind      : 'normal' | 'triple' when currently scanning a string body,
//                  'raw' | 'rawTriple' | 'rawHash' in a raw one, else null
//   rawHashes    : the number of `#` that opened the raw literal being scanned
//   interpStack  : stack of { brace, kind } frames for `"a \{expr} b"` string
//                  interpolation — each frame remembers the enclosing string
//                  kind to resume when its `{`/`}` balance returns to 0
//                  (interpolations nest: `"\{ f "\{x}" }"`).
//   typePos      : true while in type position on the current line
//   decl         : 'data' | 'alias' | null — the top-level declaration the
//                  current line belongs to, for the `=` / `|` rules above
//   ctorNext     : true when the next uppercase name is a constructor
//   last         : text of the last operator/punctuation token on the line, or
//                  null if the last significant token was anything else
//   depth        : open `( [ {` count while in type position (carry-over test)
//   angle        : open type-position `<` count (effect rows)
//   effHead      : true after the `effect` keyword until its name is read
//   imp          : true on an `import` line (and its carried-over lines), whose lowercase
//                  names are not type variables
//   pdepth       : open `( [ {` count in ALL positions (line-local; reset at column 0)
//   ascAt        : pdepth where the current type position was opened by a `:` from
//                  expression position (an ascription or signature), else null. A
//                  `)` that closes below it, a keyword like `in`/`then`/`else`, or an
//                  arithmetic operator / `,` at that depth ends the type position.
//   ifaceNext    : true when the next uppercase name is an interface
//   ifaceList    : pdepth of the `requires`/`deriving` list being read, else null
//   delims       : the open delimiters pdepth counts, innermost last
//   lineLast     : `last` of the previous line that held a token

// The keyword set, mirroring lex_scan.mdk's `keywordOrIdent` table.  True/False are
// NOT here — they lex as TUpper (uppercase), handled as `bool` below.  Derive the
// authority, don't trust a count (this comment claimed "28" for a 32-element set):
//   grep -n '^keywordOrIdent "' compiler/frontend/lex_scan.mdk
// `record` was removed from this set by #62 — it is an ordinary identifier now.
// (`internal` is here but not in `keywordOrIdent`; it is a modifier the
// playground colours, not a lexer keyword.)
export const KEYWORDS = new Set([
  'let', 'rec', 'with', 'mut', 'in', 'if', 'then', 'else', 'match', 'data',
  'interface', 'default', 'impl', 'import', 'export', 'public',
  'where', 'of', 'do', 'defer', 'as', 'extern', 'requires', 'deriving', 'type',
  'newtype', 'prop', 'test', 'bench', 'effect', 'internal', 'function',
]);

// The keywords that belong to declarations rather than to expressions.
const DECL_KEYWORDS = new Set([
  'data', 'type', 'newtype', 'interface', 'impl', 'import', 'export', 'public',
  'effect', 'extern', 'requires', 'deriving', 'default', 'internal', 'prop',
  'test', 'bench',
]);

// Multi-char operators, longest-first so a plain string match never truncates a
// longer operator (lex_scan.mdk scanOp).
const OP3 = ['...'];
const OP2 = ['==', '/=', '<=', '>=', '&&', '||', '::', '++', '|>', '>>', '<<',
  '=>', '->', '<-', '[|', '|]', '{.', '.*', '..', '.=', '@|'];
const OP1_SET = '+-*/%<>=:.|!?@~^&$';   // single-char operator chars
const PUNCT_SET = '()[],;';             // delimiters (not braces — see below)

export function startState() {
  return { blockComment: 0, strKind: null, rawHashes: 0, interpStack: [], typePos: false, decl: null, ctorNext: false, last: null, depth: 0, angle: 0, effHead: false, imp: false, pdepth: 0, ascAt: null, sigColon: false, ifaceNext: false, ifaceList: null, delims: [], lineLast: null };
}

export function copyState(s) {
  return {
    blockComment: s.blockComment,
    strKind: s.strKind, rawHashes: s.rawHashes,
    interpStack: s.interpStack.map((f) => ({ brace: f.brace, kind: f.kind })),
    typePos: s.typePos, decl: s.decl, ctorNext: s.ctorNext,
    last: s.last, depth: s.depth, angle: s.angle,
    effHead: s.effHead, imp: s.imp, pdepth: s.pdepth, ascAt: s.ascAt, sigColon: s.sigColon,
    ifaceNext: s.ifaceNext, ifaceList: s.ifaceList, delims: s.delims.slice(), lineLast: s.lineLast,
  };
}

export function token(stream, state) {
  if (state.blockComment > 0) return tokenBlockComment(stream, state);
  if (state.strKind) return tokenString(stream, state);
  const type = tokenCode(stream, state);
  if (type !== null && type !== 'comment') {
    state.last = (type === 'operator' || type === 'punctuation')
      ? stream.string.slice(stream.start, stream.pos) : null;
    state.lineLast = state.last;
  }
  return type;
}

// Inside a `{- … -}` block comment (possibly spanning lines / nested).
function tokenBlockComment(stream, state) {
  while (!stream.eol()) {
    if (stream.match('{-')) { state.blockComment++; continue; }
    if (stream.match('-}')) {
      state.blockComment--;
      if (state.blockComment <= 0) { state.blockComment = 0; break; }
      continue;
    }
    stream.next();
  }
  return 'comment';
}

// Inside a raw literal: `r"…"`, `r"""…"""` or `r#"…"#`.  Nothing in the body is
// an escape or an interpolation, so the rest of the line is one token, up to
// and with the closing delimiter if it is on this line.  A hashed literal
// closes at a quote that as many `#` follow as opened it.
function tokenRawString(stream, state) {
  const close = state.strKind === 'raw' ? '"'
    : state.strKind === 'rawTriple' ? '"""'
    : '"' + '#'.repeat(state.rawHashes);
  while (!stream.eol()) {
    if (stream.match(close)) { state.strKind = null; return 'string'; }
    stream.next();
  }
  if (state.strKind === 'raw') state.strKind = null;   // one line at most
  return 'string';
}

// Inside a string body (normal `"…"` or triple `"""…"""`).  Emits one token:
// either the interpolation opener `\{` (switching to code), the closing
// delimiter, an escape, or a run of literal text.
function tokenString(stream, state) {
  if (state.strKind.startsWith('raw')) return tokenRawString(stream, state);
  const triple = state.strKind === 'triple';

  // interpolation opener `\{` — begins an embedded code region
  if (stream.match('\\{')) {
    state.interpStack.push({ brace: 1, kind: state.strKind });
    state.strKind = null;
    return 'interpolation';
  }

  // closing delimiter
  if (triple) {
    if (stream.match('"""')) { state.strKind = null; return 'string'; }
  } else if (stream.match('"')) {
    state.strKind = null;
    return 'string';
  }

  // escape sequence (normal strings process escapes; triples treat `\` as
  // literal except before `{`, already handled above)
  if (!triple && stream.peek() === '\\') {
    stream.next();                       // backslash
    if (!stream.eol()) {
      const e = stream.next();
      if (e === 'u' && stream.peek() === '{') {
        while (!stream.eol() && stream.next() !== '}') { /* \u{HEX} */ }
      }
    }
    return 'escape';
  }

  // literal run up to the next special char (`"`, `\`, or EOL)
  while (!stream.eol()) {
    const c = stream.peek();
    if (c === '"' || c === '\\') break;
    stream.next();
  }
  // Guard against a zero-width token (StreamLanguage requires progress): if we
  // consumed nothing, take one char so we always advance.
  if (stream.eol() && stream.pos === stream.start) { /* handled by caller */ }
  return 'string';
}

// Keywords that put the rest of the line in type position.
const TYPE_HEAD = new Set(['interface', 'impl', 'requires', 'deriving', 'import', 'effect']);

// Keywords and operators that cannot continue a type, so they end an ascription's
// type position (`xs : List Int in …`, `(a : Int) + b`). `->`, `=>`, `<`, `>`, `*`
// and `|` are absent: they occur inside types.
const ASCRIPTION_END = new Set(['in', 'then', 'else', 'of', 'do', 'if', 'let', 'match']);
const ASCRIPTION_END_OPS = new Set(['+', '-', '/', '%', '==', '/=', '<=', '>=', '&&', '||', '++', '|>', '>>', '<<', '::', '<-']);

// What precedes the `:` of a type signature: an unindented line holding only
// optional visibility modifiers and one binder, a name or a parenthesised
// operator (`g`, `export h`, `(<+>)`). Anything longer (`for x in xs`, `if x > 0`)
// is not a declaration head.
const SIG_HEAD = /^(?:(?:export|public|internal)\s+)*(?:[a-z_][A-Za-z0-9_']*|\([^()\s]+\))\s*$/;
// Block-opening words of Python-style code that otherwise look like a bare binder.
const NOT_SIG = new Set(['try', 'except', 'finally', 'else', 'elif']);

function endsAscription(state) {
  return state.typePos && state.ascAt !== null && state.ascAt > 0 &&
    state.pdepth === state.ascAt && state.angle === 0;
}

function closeAscription(state) {
  state.typePos = false; state.ascAt = null; state.depth = 0; state.angle = 0;
}

// A `)` `]` `}` that closes the delimiter an ascription was opened inside ends it.
function closeDelim(state) {
  if (state.pdepth > 0) state.pdepth--;
  state.delims.pop();
  if (state.typePos && state.ascAt !== null && state.pdepth < state.ascAt) closeAscription(state);
}

function openDelim(state, c) {
  state.pdepth++;
  state.delims.push(c);
}

// Whether the uppercase name just read heads a constraint: only its arguments
// stand between it and a `=>`, or a `,` or `)` of a parenthesised constraint list
// that `=>` follows. An argument (`Tree` in `Display Tree =>`, `List` in
// `Display (List a) =>`) is not a head, so what precedes the name matters too.
function headsConstraint(stream, state) {
  const before = stream.string.slice(0, stream.start);
  if (!/(?:^|[:(,>])\s*$/.test(before)) return false;
  const listed = /[(,]\s*$/.test(before);
  let open = before.length, up = 0;
  if (listed) {
    while (open > 0) {
      const c = before[--open];
      if (c === ')') up++;
      else if (c === '(' && up-- === 0) break;
    }
    if (/[A-Za-z0-9_')]\s*$/.test(before.slice(0, open))) return false;
  }
  const rest = stream.string.slice(stream.pos);
  let depth = 0;
  for (let i = 0; i < rest.length; i++) {
    const c = rest[i];
    if (c === '(' || c === '[') depth++;
    else if (c === ')' || c === ']') {
      if (depth-- === 0) return listed && /^\)\s*=>/.test(rest.slice(i));
    } else if (depth === 0) {
      if (rest.startsWith('=>', i)) return true;
      if (!/[A-Za-z0-9_',\s]/.test(c)) return false;
    }
  }
  return false;
}

// Whether the lowercase name just read is a record field. After a `.` it is one
// unless a module qualifier precedes (`M.get`). In braces it is one before `=` or
// `:`, and beside such a field a bare name is punned; a brace whose line shows no
// field (`Set { a, b }`) may hold elements.
function isField(stream, state) {
  const before = stream.string.slice(0, stream.start);
  const owner = /([A-Za-z_][A-Za-z0-9_']*|[)\]}])\.$/.exec(before);
  if (owner) return !/^[A-Z]/.test(owner[1]);
  if (state.imp || state.interpStack.length > 0) return false;
  if (state.delims[state.delims.length - 1] !== '{') return false;
  const opens = /\S/.test(before) ? /[{,|]\s*$/.test(before)
    : state.lineLast === '{' || state.lineLast === ',' || state.lineLast === '|';
  if (!opens) return false;
  const rest = stream.string.slice(stream.pos);
  if (/^\s*(?:=(?![=>])|:(?!:))/.test(rest)) return true;
  const body = before.slice(before.lastIndexOf('{') + 1) + rest.split('}')[0];
  return /^\s*[,}]/.test(rest) && /[a-z_][A-Za-z0-9_']*\s*=(?![=>])|\.\.\./.test(body);
}

function tokenCode(stream, state) {
  if (stream.pos === 0) {
    // Line start. A column-0 line is a new top-level declaration; an indented
    // one continues the current declaration (type position only inside a
    // data body — an impl/interface body is expressions again).
    const indented = stream.peek() === ' ' || stream.peek() === '\t';
    if (!indented) { state.decl = null; state.ctorNext = false; state.pdepth = 0; state.delims = []; }
    const open = state.depth > 0 && (state.last === ',' || state.last === '(' ||
                                     state.last === '<' || state.last === '{');
    // A line ending in `:` carries type position only when that `:` closed a
    // declaration head (`g :`, see SIG_HEAD); a Python-style `for x in xs:` or
    // `try:` opens an expression block, so its next line is code.
    const carry = indented && state.typePos &&
      (state.last === '->' || (state.last === ':' && state.sigColon) || state.last === '>' || open ||
       stream.match(/^\s*->/, false) !== null);
    if (!carry) { state.depth = 0; state.angle = 0; state.ascAt = null; }
    if (!indented || state.lineLast !== ',') { state.ifaceNext = false; state.ifaceList = null; }
    state.last = null;
    state.effHead = false; state.imp = carry ? state.imp : false;
    state.typePos = carry || state.decl === 'data' || state.decl === 'alias';
  }
  if (stream.eatSpace()) return null;

  const c = stream.peek();

  // line comment `-- … EOL`
  if (c === '-' && stream.match('--', false)) { stream.skipToEnd(); return 'comment'; }

  // block comment open `{-`
  if (c === '{' && stream.match('{-')) { state.blockComment = 1; return tokenBlockComment(stream, state); }

  // raw literals: the `r` opens one only with the quote, or a run of `#` and
  // the quote, straight after it.  An identifier that ends in `r` was taken
  // whole before its `r` could be looked at here.
  if (c === 'r') {
    const hashed = stream.match(/^r(#+)"/);
    if (hashed) { state.strKind = 'rawHash'; state.rawHashes = hashed[1].length; return 'string'; }
    if (stream.match('r"""')) { state.strKind = 'rawTriple'; return 'string'; }
    if (stream.match('r"')) { state.strKind = 'raw'; return 'string'; }
  }

  // string / char literals
  if (c === '"') {
    if (stream.match('"""')) { state.strKind = 'triple'; return 'string'; }
    stream.match('"');
    state.strKind = 'normal';
    return 'string';
  }
  if (c === "'") return tokenChar(stream);

  // numbers: radix (0x/0b/0o) first, then decimal int / float (no sci-notation)
  if (c >= '0' && c <= '9') {
    if (stream.match(/^0x[0-9a-fA-F][0-9a-fA-F_]*/) ||
        stream.match(/^0b[01][01_]*/) ||
        stream.match(/^0o[0-7][0-7_]*/)) return 'number';
    stream.match(/^[0-9][0-9_]*(\.[0-9][0-9_]*)?/);   // int or `int.frac`
    return 'number';
  }

  // backtick infix operator `` `f` ``
  if (c === '`') {
    stream.next();
    while (!stream.eol() && stream.next() !== '`') { /* to closing backtick */ }
    return 'operator';
  }

  // attribute, or a parameter's authority binder: a `@` glued to a name is an
  // as-pattern
  if (c === '@' && !/[A-Za-z0-9_']$/.test(stream.string.slice(0, stream.pos)) &&
      stream.match(/^@(?:[A-Za-z_][A-Za-z0-9_]*|"[^"\\]*")/)) return 'attribute';

  // uppercase identifier (TUpper): types / constructors; True/False are bools
  if (c >= 'A' && c <= 'Z') {
    const w = stream.match(/^[A-Za-z0-9_]+/)[0];
    if (w === 'True' || w === 'False') return 'bool';
    if (state.effHead) { state.effHead = false; return 'effectLabel'; }
    if (/^\.[A-Za-z_]/.test(stream.string.slice(stream.pos, stream.pos + 2))) return 'moduleName';
    if (state.imp && /\bas\s+$/.test(stream.string.slice(0, stream.start))) return 'moduleName';
    if (state.angle > 0) return 'effectLabel';
    if (state.ctorNext) { state.ctorNext = false; state.typePos = true; return 'constructor'; }
    if (state.ifaceNext) { state.ifaceNext = false; return 'interface'; }
    if (state.typePos && headsConstraint(stream, state)) return 'interface';
    if (state.typePos) return 'typeName';
    return 'constructor';
  }

  // byte literal `b'x'` (U8 character notation): a `b` at a token start glued to a
  // complete char body. A `b'` that does not close (`b'x y'`, `b'`) stays an identifier.
  if (c === 'b' && stream.match(/^b'(\\.[^']*|[^'\\])'/, false)) {
    stream.next();
    return tokenChar(stream);
  }

  // lowercase / underscore identifier or keyword
  if ((c >= 'a' && c <= 'z') || c === '_') {
    const w = stream.match(/^[A-Za-z0-9_]+/)[0];
    if (KEYWORDS.has(w)) {
      if (w === 'data' || w === 'newtype') { state.decl = 'data'; state.typePos = true; }
      else if (w === 'type') { state.decl = 'alias'; state.typePos = true; }
      else if (TYPE_HEAD.has(w)) state.typePos = true;
      if (w === 'effect') state.effHead = true;
      if (w === 'import') state.imp = true;
      if (state.ascAt !== null && ASCRIPTION_END.has(w)) closeAscription(state);
      state.ifaceNext = w === 'interface' || w === 'impl' || w === 'requires' || w === 'deriving';
      state.ifaceList = w === 'requires' ? state.pdepth : w === 'deriving' ? state.pdepth + 1 : null;
      return DECL_KEYWORDS.has(w) ? 'declKeyword' : 'keyword';
    }
    if (state.angle > 0) return 'effectVar';
    if (state.imp && state.delims.length === 0) return 'moduleName';
    if (isField(stream, state)) return 'field';
    // a named parameter (`(path : String)`) is followed by `:`; it is not a type variable
    if (state.typePos && !state.imp && !stream.match(/^\s*:(?!:)/, false)) return 'typeVar';
    return 'variableName';
  }

  // multi-char operators (longest-first)
  for (const op of OP3) if (stream.match(op)) return 'operator';
  for (const op of OP2) {
    if (stream.match(op)) {
      if (ASCRIPTION_END_OPS.has(op) && endsAscription(state)) closeAscription(state);
      return 'operator';
    }
  }

  // plain delimiters
  if (PUNCT_SET.indexOf(c) >= 0) {
    stream.next();
    if (c === '(' || c === '[') openDelim(state, c);
    else if (c === ')' || c === ']') closeDelim(state);
    if (state.typePos) {
      if (c === '(' || c === '[') state.depth++;
      else if (c === ')' || c === ']') state.depth = Math.max(0, state.depth - 1);
    }
    if (c === ',' && state.pdepth === state.ifaceList) state.ifaceNext = true;
    if (c === ',' && state.typePos && state.ascAt !== null && state.pdepth === state.ascAt && state.angle === 0) closeAscription(state);
    return 'punctuation';
  }

  // braces: interpolation-brace tracking when inside a `\{ … }`, else record punct
  if (c === '{' || c === '}') {
    stream.next();
    const top = state.interpStack[state.interpStack.length - 1];
    if (!top) { if (c === '{') openDelim(state, c); else closeDelim(state); }
    if (!top && c === '{') state.ctorNext = false;
    if (!top && state.typePos) state.depth = Math.max(0, state.depth + (c === '{' ? 1 : -1));
    if (top) {
      if (c === '{') { top.brace++; return 'punctuation'; }
      top.brace--;
      if (top.brace <= 0) { state.interpStack.pop(); state.strKind = top.kind; return 'interpolation'; }
      return 'punctuation';
    }
    return 'punctuation';
  }

  // single-char operators — three of them move the type/constructor position
  if (OP1_SET.indexOf(c) >= 0) {
    stream.next();
    if (ASCRIPTION_END_OPS.has(c) && endsAscription(state)) closeAscription(state);
    if (c === ':') {
      state.sigColon = SIG_HEAD.test(stream.string.slice(0, stream.start)) && !NOT_SIG.has(stream.string.trim().split(/[\s:]/)[0]);
      if (!state.typePos) state.ascAt = state.pdepth;
      state.typePos = true;
    }
    else if (c === '<' && state.typePos) {
      // Inside an ascription's own parentheses a `<` opens an effect row only
      // when a row can follow: a label (`Upper`), a closing `>`, or a lowercase
      // variable then `>` `|` or `,`. Otherwise it is a comparison (`n : Int < m`)
      // and ends the ascription.
      if (state.ascAt !== null && state.ascAt > 0 && state.pdepth === state.ascAt && state.angle === 0 &&
          !stream.match(/^\s*([A-Z>]|[a-z_][A-Za-z0-9_]*\s*[>|,])/, false)) closeAscription(state);
      else { state.angle++; state.depth++; }
    }
    else if (c === '>' && state.angle > 0) { state.angle--; state.depth = Math.max(0, state.depth - 1); }
    else if (c === '=' && state.angle > 0) { /* a row's `Label=domain` binding */ }
    else if (c === '=') {
      state.ascAt = null;
      if (state.decl === 'data') state.ctorNext = true;
      else if (state.decl !== 'alias') state.typePos = false;
    } else if (c === '|' && state.decl === 'data') state.ctorNext = true;
    return 'operator';
  }

  // anything else: consume one char, unstyled
  stream.next();
  return null;
}

function tokenChar(stream) {
  stream.next();                          // opening '
  while (!stream.eol()) {
    const d = stream.next();
    if (d === '\\') { if (!stream.eol()) stream.next(); continue; }
    if (d === "'") break;
  }
  return 'character';
}
