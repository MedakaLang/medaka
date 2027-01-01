// editor.js — CodeMirror 6 editor setup for the Medaka playground (Stage S1/S2).
// Imports CM6 through the `codemirror` bare specifier (resolved by index.html's
// import-map to the vendored single-ESM bundle), plus the Medaka language
// (highlighting) and the pure diagnostics mapping (squiggles).
//
// Exposes a tiny imperative API so main.js's textarea reads/writes become CM6
// state reads/writes with minimal churn:
//   createEditor(parent, doc, { onDocChange, langService, say, describedBy }) -> view
//   getValue(view) -> string
//   setDiagnostics(view, files)   // files = check --json shape; squiggles
//   clearDiagnostics(view)
//   selectRange(view, from, to)   // and focus the editor there
//   dismissTooltips(view) -> bool
//
// langService wires hover-types + autocomplete to the
// stateless wasm language queries.  Shape:
//   { hover(source, line, col)    -> Promise<LSP Hover | null>
//     complete(source, line, col) -> Promise<LSP CompletionItem[] | null> }
// line/col are 0-based (LSP convention).

import {
  EditorState, Compartment, EditorView, keymap, lineNumbers, highlightActiveLine,
  highlightActiveLineGutter, drawSelection, rectangularSelection, crosshairCursor,
  highlightSpecialChars, bracketMatching, indentOnInput, foldGutter, indentUnit,
  defaultKeymap, history, historyKeymap, indentWithTab, closeBrackets,
  closeBracketsKeymap, setDiagnostics as cmSetDiagnostics, lintGutter,
  highlightSelectionMatches, searchKeymap, hoverTooltip, autocompletion,
  completionKeymap, completionStatus, activateHover, closeHoverTooltips, hasHoverTooltips,
  forEachDiagnostic, nextDiagnostic, previousDiagnostic,
} from 'codemirror';
import { medaka } from './medaka_lang.js';
import { diagnosticsFromFiles } from './diagnostics_map.js';

const IS_IDENT = /[A-Za-z0-9_]/;

// Pull the plain `name : type` line out of the ```medaka\n…\n``` markdown the
// hover guest returns (fall back to the raw value).
function hoverText(hv) {
  const value = (hv && hv.contents && hv.contents.value) || '';
  const m = value.match(/```medaka\n([\s\S]*?)\n```/);
  return m ? m[1] : value;
}

// The inferred type of the identifier at `pos`, as { from, to, text }, or null.
// The last answer is kept, so showing a tooltip and announcing it ask once.
function typeLookup(svc) {
  let last = null;
  const ask = async (doc, pos) => {
    const src = doc.toString();
    // Only ask when there is an identifier char at the position.
    if (pos >= src.length || !IS_IDENT.test(src[pos])) return null;
    const line = doc.lineAt(pos);
    const text = hoverText(await svc.hover(src, line.number - 1, pos - line.from));
    if (!text) return null;
    // Widen the range to the whole identifier.
    let from = pos, to = pos;
    while (from > line.from && IS_IDENT.test(src[from - 1])) from--;
    while (to < line.to && IS_IDENT.test(src[to])) to++;
    return { from, to, text };
  };
  return (doc, pos) => {
    if (!last || last.doc !== doc || last.pos !== pos) last = { doc, pos, answer: ask(doc, pos) };
    return last.answer;
  };
}

// CM6 hover-tooltip source backed by the wasm `hover` query.  Async: returns a
// Promise<Tooltip|null> (CM6 supports async hover sources).
function medakaHoverTooltip(typeAt) {
  return hoverTooltip(async (view, pos) => {
    const found = await typeAt(view.state.doc, pos);
    if (!found) return null;
    return {
      pos: found.from, end: found.to, above: true,
      create() {
        const dom = document.createElement('div');
        dom.className = 'cm-mdk-hover';
        dom.textContent = found.text;
        return { dom };
      },
    };
  });
}

// The keyboard's way to the same tooltip. `say` also passes the type to a live
// region, since a screen reader is not told of a tooltip that appears.
function showTypeAtCursor(typeAt, tooltip, say) {
  return (view) => {
    const { doc, selection } = view.state;
    const head = selection.main.head;
    const src = doc.toString();
    // A cursor just after a name means that name.
    const pos = head > 0 && !IS_IDENT.test(src[head] || ' ') ? head - 1 : head;
    typeAt(doc, pos).then((found) => {
      if (view.state.doc !== doc) return;
      if (!found) return say('no type at the cursor', true);
      say(found.text);
      activateHover(view, pos, 1, { tooltip, until: (tr) => tr.docChanged || !!tr.selection });
    });
    return true;
  };
}

// CM6 autocomplete source backed by the wasm `complete` query.
function medakaCompletionSource(svc) {
  return async (context) => {
    const word = context.matchBefore(/[A-Za-z_][A-Za-z0-9_]*/);
    if ((!word || word.from === word.to) && !context.explicit) return null;
    const pos = context.pos;
    const line = context.state.doc.lineAt(pos);
    const items = await svc.complete(context.state.doc.toString(), line.number - 1, pos - line.from);
    if (!items || !items.length) return null;
    return {
      from: word ? word.from : pos,
      options: items.map((it) => ({ label: it.label, detail: it.detail, type: 'function' })),
    };
  };
}

// The problem the selection covers, as F8 leaves it.
function problemAtSelection(state) {
  const { from, to } = state.selection.main;
  let found = null;
  forEachDiagnostic(state, (d, dFrom, dTo) => {
    if (!found && dFrom === from && dTo === to) found = { from: dFrom, message: d.message };
  });
  return found;
}

// Editor chrome in the page's own colours: every one is a custom property of
// theme.css, so the editor follows the theme without being told. CodeMirror's own
// light style lies under this, so every part it colours has a rule here.
const CODE_FONT = { fontFamily: 'var(--mono)' };
const squiggle = (colour) => ({
  // CodeMirror's is an image, and an image cannot use a custom property.
  backgroundImage: 'none',
  textDecorationLine: 'underline',
  textDecorationStyle: 'wavy',
  textDecorationColor: colour,
  textDecorationSkipInk: 'none',
  textUnderlineOffset: '3px',
});
const gutterMark = (colour, shape) => ({ content: 'normal', width: '.7em', height: '.7em', margin: '.35em .15em', background: colour, ...shape });
const medakaTheme = EditorView.theme({
  '&': {
    color: 'var(--ink)',
    backgroundColor: 'var(--code-bg)',
    fontSize: '0.88rem',
  },
  '.cm-scroller': { ...CODE_FONT, lineHeight: '1.55' },
  '&.cm-focused': { outline: 'none' },
  '.cm-content': { caretColor: 'var(--accent)' },
  '.cm-cursor, &.cm-focused .cm-cursor': { borderLeftColor: 'var(--accent)' },
  '.cm-specialChar': { color: 'var(--err)' },
  '.cm-gutters': {
    backgroundColor: 'var(--code-bg)',
    color: 'var(--faint)',
    border: 'none',
    borderRight: '1px solid var(--line)',
  },
  '.cm-activeLineGutter': { backgroundColor: 'var(--code-active)', color: 'var(--muted)' },
  '.cm-activeLine': { backgroundColor: 'var(--code-active)' },
  // The selection is drawn behind the lines, and this would cover it.
  '&.cm-selecting .cm-activeLine': { backgroundColor: 'transparent' },
  // The long form is as specific as CodeMirror's own rule for a focused editor.
  '.cm-selectionBackground, &.cm-focused > .cm-scroller > .cm-selectionLayer .cm-selectionBackground, .cm-content ::selection': {
    background: 'var(--selection)',
  },
  '.cm-selectionMatch': { backgroundColor: 'var(--code-match)' },
  '.cm-matchingBracket, &.cm-focused .cm-matchingBracket': {
    backgroundColor: 'var(--code-match)',
    outline: '1px solid var(--accent)',
  },
  '.cm-nonmatchingBracket, &.cm-focused .cm-nonmatchingBracket': {
    backgroundColor: 'transparent',
    outline: '1px solid var(--err)',
  },
  '.cm-foldPlaceholder': {
    backgroundColor: 'var(--panel-2)', border: '1px solid var(--control-line)', color: 'var(--muted)',
  },
  '.cm-lintRange-error': squiggle('var(--err)'),
  '.cm-lintRange-warning': squiggle('var(--warn)'),
  '.cm-lintPoint:after': { borderBottomColor: 'var(--err)' },
  '.cm-lintPoint-warning:after': { borderBottomColor: 'var(--warn)' },
  '.cm-lint-marker-error': gutterMark('var(--err)', { borderRadius: '50%' }),
  '.cm-lint-marker-warning': gutterMark('var(--warn)', { clipPath: 'polygon(50% 0, 100% 100%, 0 100%)' }),
  '.cm-tooltip': {
    backgroundColor: 'var(--panel)',
    border: '1px solid var(--control-line)',
    color: 'var(--ink)',
  },
  '.cm-tooltip-section:not(:first-child)': { borderTop: '1px solid var(--line)' },
  '.cm-tooltip.cm-tooltip-lint .cm-diagnostic': { fontSize: '0.82rem' },
  '.cm-diagnostic-error': { borderLeftColor: 'var(--err)' },
  '.cm-diagnostic-warning': { borderLeftColor: 'var(--warn)' },
  '.cm-mdk-hover': {
    ...CODE_FONT,
    padding: '3px 8px',
    fontSize: '0.82rem',
    color: 'var(--accent)',
    whiteSpace: 'pre-wrap',
    maxWidth: 'min(90vw, 50rem)',
  },
  '.cm-tooltip.cm-tooltip-autocomplete > ul > li[aria-selected]': {
    background: 'var(--selection)',
    color: 'var(--ink)',
  },
  '.cm-completionDetail': { color: 'var(--muted)', fontStyle: 'normal' },
  // The search panel, which Ctrl+F opens.
  '.cm-panels': { backgroundColor: 'var(--panel)', color: 'var(--ink)' },
  '.cm-panels-bottom': { borderTop: '1px solid var(--line)' },
  '.cm-textfield': {
    backgroundColor: 'var(--bg)', color: 'var(--ink)', border: '1px solid var(--control-line)',
  },
  '.cm-button, .cm-button:active': {
    backgroundImage: 'none', backgroundColor: 'var(--bg)', color: 'var(--ink)', border: '1px solid var(--control-line)',
  },
  '.cm-panel.cm-search [name=close]': { color: 'var(--ink)' },
  '.cm-searchMatch': { backgroundColor: 'var(--code-match)' },
  '.cm-searchMatch-selected': { backgroundColor: 'var(--selection)', outline: '1px solid var(--accent)' },
});
const markSelecting = EditorView.editorAttributes.of((view) =>
  (view.state.selection.ranges.every((r) => r.empty) ? null : { class: 'cm-selecting' }));

// Escape, then Tab, leaves the editor. CodeMirror allows two seconds between the
// two keys; this drops the limit, for anyone who needs longer. Any other key puts
// Tab back to indenting. An observer, so that it also sees the keys a binding takes.
function escapeThenTabLeaves() {
  let escaped = false;
  const release = (view) => {
    if (escaped) view.setTabFocusMode(false);
    escaped = false;
  };
  return EditorView.domEventObservers({
    keydown(event, view) {
      if (event.key === 'Escape' && completionStatus(view.state) !== 'active') {
        escaped = true;
        view.setTabFocusMode(true);
      } else if (!['Tab', 'Shift', 'Escape'].includes(event.key)) release(view);
    },
    blur(_event, view) { release(view); },
  });
}

// Long lines wrap in a narrow window, which is also what a wide one is at high zoom,
// so that reading a line there takes no sideways scrolling.
const NARROW = matchMedia('(max-width: 820px)');
const wrapping = new Compartment();
const wrapLines = () => (NARROW.matches ? EditorView.lineWrapping : []);

// `onDocChange()` runs after an edit. `say(text)` sends text to a live region only, for
// what the editor also shows; `say(text, true)` puts it on the page too. `describedBy`
// is the id of the page's note on how Tab behaves here.
export function createEditor(parent, doc, { onDocChange, langService, say, describedBy }) {
  const listener = EditorView.updateListener.of((u) => {
    if (u.docChanged) onDocChange();
  });

  const typeAt = typeLookup(langService);
  const typeTooltip = medakaHoverTooltip(typeAt);

  // F8 and Shift-F8: select the next or previous problem, show its tooltip (the
  // CodeMirror command does both), and say its message.
  const goTo = (move) => (view) => {
    const moved = move(view);
    const problem = problemAtSelection(view.state);
    if (problem) say('line ' + view.state.doc.lineAt(problem.from).number + ': ' + problem.message);
    else if (!moved) say('no problems', true);
    return true;
  };

  const state = EditorState.create({
    doc,
    extensions: [
      EditorView.contentAttributes.of({ 'aria-label': 'Medaka source code', 'aria-describedby': describedBy, tabindex: '0' }),
      lineNumbers(),
      highlightActiveLineGutter(),
      highlightSpecialChars(),
      history(),
      foldGutter(),
      drawSelection(),
      indentUnit.of('  '),
      EditorState.tabSize.of(2),
      bracketMatching(),
      closeBrackets(),
      indentOnInput(),
      highlightActiveLine(),
      highlightSelectionMatches(),
      lintGutter(),
      typeTooltip,
      autocompletion({ override: [medakaCompletionSource(langService)], activateOnTyping: true }),
      escapeThenTabLeaves(),
      medaka(),
      medakaTheme,
      markSelecting,
      wrapping.of(wrapLines()),
      keymap.of([
        { key: 'F8', run: goTo(nextDiagnostic), shift: goTo(previousDiagnostic) },
        { key: 'F2', run: showTypeAtCursor(typeAt, typeTooltip, say) },
        indentWithTab,
        ...closeBracketsKeymap,
        ...completionKeymap,
        ...defaultKeymap,
        ...historyKeymap,
        ...searchKeymap,
      ]),
      listener,
    ],
  });

  const view = new EditorView({ state, parent });
  NARROW.addEventListener('change', () => view.dispatch({ effects: wrapping.reconfigure(wrapLines()) }));
  return view;
}

export function getValue(view) {
  return view.state.doc.toString();
}

export function setValue(view, doc) {
  view.dispatch({ changes: { from: 0, to: view.state.doc.length, insert: doc } });
}

export function setDiagnostics(view, files) {
  const src = view.state.doc.toString();
  const diags = diagnosticsFromFiles(src, files);
  view.dispatch(cmSetDiagnostics(view.state, diags));
  return diags;
}

export function selectRange(view, from, to) {
  view.dispatch({ selection: { anchor: from, head: to }, scrollIntoView: true });
  view.focus();
}

// Close a type or problem tooltip, wherever the focus is; false if none was open.
export function dismissTooltips(view) {
  if (!hasHoverTooltips(view.state)) return false;
  view.dispatch({ effects: closeHoverTooltips });
  return true;
}

export function clearDiagnostics(view) {
  view.dispatch(cmSetDiagnostics(view.state, []));
}
