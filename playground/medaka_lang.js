// medaka_lang.js — wires the hand-written Medaka tokenizer (medaka_tokenizer.js)
// into a CodeMirror 6 StreamLanguage, and colours its classes from theme.css.
//
// Imports CodeMirror through the `codemirror` bare specifier resolved by the
// import-map in index.html to the vendored single-ESM bundle
// (vendor/codemirror/codemirror.js) — no bundler at serve time.

import {
  StreamLanguage, LanguageSupport, HighlightStyle, syntaxHighlighting, tags,
} from 'codemirror';
import { startState, copyState, token } from './medaka_tokenizer.js';

// Map the tokenizer's class-name strings to Lezer highlight tags.
const tokenTable = {
  keyword: tags.keyword,
  comment: tags.comment,
  string: tags.string,
  character: tags.character,
  number: tags.number,
  typeName: tags.typeName,
  constructor: tags.className,
  variableName: tags.variableName,
  operator: tags.operator,
  punctuation: tags.punctuation,
  bool: tags.bool,
  escape: tags.escape,
  interpolation: tags.special(tags.string),
  typeVar: tags.local(tags.typeName),
  effectLabel: tags.namespace,
  effectVar: tags.atom,
  declKeyword: tags.definitionKeyword,
  interface: tags.standard(tags.typeName),
  moduleName: tags.special(tags.variableName),
  field: tags.propertyName,
  attribute: tags.meta,
};

const medakaStream = StreamLanguage.define({
  name: 'medaka',
  startState,
  copyState,
  token,
  languageData: {
    commentTokens: { line: '--', block: { open: '{-', close: '-}' } },
    closeBrackets: { brackets: ['(', '[', '{', '"', "'"] },
  },
  tokenTable,
});

// Each class takes its colour from theme.css, which has a light and a dark one.
export const medakaHighlightStyle = HighlightStyle.define(
  Object.entries(tokenTable).map(([name, tag]) => ({
    tag, color: `var(--tok-${name})`, fontStyle: name === 'comment' ? 'italic' : undefined,
  })));

export function medaka() {
  return new LanguageSupport(medakaStream, [syntaxHighlighting(medakaHighlightStyle)]);
}
