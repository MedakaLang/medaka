// diagnostics_map.js — pure line/col ↔ absolute-offset mapping that converts the
// compiler's `medaka check --json` diagnostics (line/character ranges) into
// CodeMirror 6 `Diagnostic[]` (absolute `from`/`to` offsets).  No CodeMirror
// imports, so it is unit-testable in node and reused verbatim by editor.js
// (offsets computed from `view.state.doc.toString()` match CM's own indexing).

// Offsets of each line's first character (index 0 = line 0).
export function lineStarts(src) {
  const starts = [0];
  for (let i = 0; i < src.length; i++) if (src.charCodeAt(i) === 10) starts.push(i + 1);
  return starts;
}

// (0-based line, 0-based character) → absolute offset, clamped to the line's end
// (excluding its trailing newline) and to the document bounds.
export function lcToOffset(src, starts, line, character) {
  const n = starts.length;
  const li = Math.min(Math.max(line | 0, 0), n - 1);
  const base = starts[li];
  const lineEnd = (li + 1 < n) ? starts[li + 1] - 1 : src.length;
  const off = base + Math.max(character | 0, 0);
  return Math.min(off, lineEnd);
}

// Convert the `{files:[{diagnostics:[{message,range,severity,source}]}]}` object
// into CM6 Diagnostic[] against the given source text.
export function diagnosticsFromFiles(src, files) {
  const starts = lineStarts(src);
  const out = [];
  for (const f of files || []) {
    for (const d of f.diagnostics || []) {
      const r = d.range || {};
      const s = r.start || { line: 0, character: 0 };
      const e = r.end || s;
      let from = lcToOffset(src, starts, s.line, s.character);
      let to = lcToOffset(src, starts, e.line, e.character);
      if (to < from) to = from;
      if (to === from) to = Math.min(from + 1, src.length);   // ensure a visible span
      out.push({
        from,
        to,
        severity: d.severity === 2 ? 'warning' : 'error',
        message: (d.message || '') + (d.help ? '\nhelp: ' + d.help : ''),
        source: d.source || 'medaka',
      });
    }
  }
  // CM6 requires diagnostics sorted by `from`.
  out.sort((a, b) => a.from - b.from || a.to - b.to);
  return out;
}

// The same diagnostics as the page lists them: one entry for each mistake, in
// source order, with its 1-based place, its message and its help line ('' when the
// compiler gave none).  Another place of a mistake already listed (`repeatOf`) is
// left to the editor, which marks it.
export function problemList(src, files) {
  const starts = lineStarts(src);
  const out = [];
  for (const f of files || []) {
    for (const d of f.diagnostics || []) {
      if (d.repeatOf) continue;
      const s = d.range && d.range.start;
      const e = (d.range && d.range.end) || s;
      out.push({
        severity: d.severity === 2 ? 'warning' : 'error',
        line: s ? s.line + 1 : null,
        column: s ? s.character + 1 : null,
        from: s ? lcToOffset(src, starts, s.line, s.character) : 0,
        to: s ? lcToOffset(src, starts, e.line, e.character) : 0,
        message: d.message || '',
        help: d.help || '',
      });
    }
  }
  return out.sort((a, b) => a.from - b.from);
}

// "1 error, 2 warnings", or 'no problems'.
export function problemCount(problems) {
  const count = (severity) => problems.filter((p) => p.severity === severity).length;
  const part = (n, word) => (n ? [n + ' ' + word + (n === 1 ? '' : 's')] : []);
  return [...part(count('error'), 'error'), ...part(count('warning'), 'warning')].join(', ') || 'no problems';
}
