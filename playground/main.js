// main.js — playground page glue (Stage 3 client-side compile + Stage S1/S2 editor).
//
// This is now an ES MODULE (index.html loads it with type="module") so it can
// import the CodeMirror-6 editor seam (editor.js → vendored `codemirror`).
//
// Data flow (server-free after first page load):
//   page load : create the CM6 editor; fetch once (cached) dist/playground.wasm,
//               dist/runtime.mdk, dist/core.mdk, vendor/wat2wasm/wat2wasm_bg.wasm;
//               init the language worker and run an initial analyze.
//   edit      : debounced analyze in language-worker.js → __MEDAKA_DIAGNOSTICS__
//               → inline CM6 squiggles (setDiagnostics) + console problem lines.
//   Run click : compiler-worker.js compiles source → { ok:false, diagnostics }
//               | { ok:true, wasm, diagnostics? } — diagnostics present only when
//                 the clean compile still had WARNINGS (e.g. W-NONEXHAUSTIVE); shown
//                 as squiggles + console problem lines, then the program still runs
//                 via worker.js (stdout/stderr/done).
//
// Layout: one centered column: header and site links, a short introduction, the
// toolbar (example / share / run), the editor, the list of live problems, and one
// console pane (stdout, stderr and the problems a Run found).

import {
  createEditor, getValue, setValue, setDiagnostics as setSquiggles, selectRange, dismissTooltips,
} from './editor.js';
import { problemList, problemCount } from './diagnostics_map.js';
import { hover as compileHover, complete as compileComplete } from './compile.mjs';
import { createAnimationController } from './animation_controller.mjs';
import { createCanvasRenderer } from './canvas_renderer.mjs';
import { createCompileDispatcher } from './compile_dispatcher.mjs';
import { TEXT_EXAMPLES, ANIMATION_EXAMPLES } from './animation_examples.mjs';

const RUN_TIMEOUT_MS = 10000; // 10 s wall-clock budget per run
const ANALYZE_DEBOUNCE_MS = 300;
const PROBLEMS_DELAY_MS = 600; // quiet time before the problem list changes

// ── Embedded examples ─────────────────────────────────────────────────────────
const EXAMPLES = { ...TEXT_EXAMPLES, ...ANIMATION_EXAMPLES };

// ── WasmGC feature detection ──────────────────────────────────────────────────
const GC_PROBE = new Uint8Array([
  0x00,0x61,0x73,0x6d, 0x01,0x00,0x00,0x00,
  0x01,0x09,0x02,0x5e,0x7f,0x01,0x60,0x00,0x01,0x64,0x00,
  0x03,0x02,0x01,0x01,
  0x07,0x05,0x01,0x01,0x66,0x00,0x00,
  0x0a,0x09,0x01,0x07,0x00,0x41,0x00,0xfb,0x07,0x00,0x0b,
]);
function hasWasmGC() {
  try { return WebAssembly.validate(GC_PROBE); } catch { return false; }
}

// ── DOM refs ──────────────────────────────────────────────────────────────────
const editorEl      = document.getElementById('editor');
const runBtn        = document.getElementById('run-btn');
const shareBtn       = document.getElementById('share-btn');
const exampleSelect  = document.getElementById('example-select');
const consolePane    = document.getElementById('console');
const gcBanner       = document.getElementById('gc-banner');
const statusLine     = document.getElementById('status');
const problemsPane   = document.getElementById('problems');
const problemsLabel  = document.getElementById('problems-label');
const problemsList   = document.getElementById('problems-list');
const announcer      = document.getElementById('announcer');

// ── Permalink (Share) — encode the program into the URL hash ─────────────────
function encodeProgram(src) {
  const bytes = new TextEncoder().encode(src);
  let bin = '';
  for (const b of bytes) bin += String.fromCharCode(b);
  return btoa(bin).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '');
}

function decodeProgram(b64url) {
  const b64 = b64url.replace(/-/g, '+').replace(/_/g, '/');
  const pad = b64.length % 4 === 0 ? '' : '='.repeat(4 - (b64.length % 4));
  const bin = atob(b64 + pad);
  const bytes = new Uint8Array(bin.length);
  for (let i = 0; i < bin.length; i++) bytes[i] = bin.charCodeAt(i);
  return new TextDecoder('utf-8').decode(bytes);
}

function programFromHash() {
  const h = window.location.hash;
  const m = h.match(/^#code=(.+)$/);
  if (!m) return null;
  try { return decodeProgram(m[1]); } catch { return null; }
}

function exampleFromHash() {
  const m = window.location.hash.match(/^#example=([a-z0-9_-]+)$/i);
  return m && Object.hasOwn(EXAMPLES, m[1]) ? m[1] : null;
}

const startExample = exampleFromHash() || 'effects';
const sharedProgram = programFromHash();
const initialProgram = sharedProgram || EXAMPLES[startExample];

// ── Language-service (hover + completion) — runs on the MAIN THREAD ───────────
// Unlike analyze (in the language worker), hover/completion run here: a full
// single-file typecheck recurses thousands of frames deep in the compiler's lexer
// and overflows a Web Worker's small stack; the main thread's larger stack fits
// it (compile.mjs also retries a first-call Liftoff overflow against the tiered-up
// module).  They're on-demand + infrequent, so the brief main-thread cost is fine.
// A single stable Uint8Array over the cached wasm bytes lets compile.mjs cache the
// compiled Module (so the retry runs against tiered-up, small-frame code).
let mainThreadWasm = null;

async function langAssets() {
  const a = await loadAssets();
  if (!mainThreadWasm) mainThreadWasm = new Uint8Array(a.wasm);
  return { wasm: mainThreadWasm, stdlib: { runtime: a.runtime, core: a.core, extra: a.extra, coreInterface: a.coreInterface, compilerFingerprint: a.compilerFingerprint } };
}

// Warm the main-thread compiler module once (a throwaway hover) so V8 tiers it up
// (TurboFan, small frames) before the user's first real hover/completion — which
// otherwise pays the slow first-call Liftoff-overflow-then-retry cost inline.
let langWarmed = false;
async function warmLangService() {
  if (langWarmed) return;
  langWarmed = true;
  try {
    const { wasm, stdlib } = await langAssets();
    await compileHover('main = 0\n', 0, 7, { wasm, stdlib });
  } catch { /* warmup is best-effort */ }
}

// Passed to the CM6 editor; each returns a Promise the hover/complete providers await.
const langService = {
  hover: async (source, line, col) => {
    try { const { wasm, stdlib } = await langAssets(); return await compileHover(source, line, col, { wasm, stdlib }); }
    catch { return null; }
  },
  complete: async (source, line, col) => {
    try { const { wasm, stdlib } = await langAssets(); return await compileComplete(source, line, col, { wasm, stdlib }); }
    catch { return null; }
  },
};

// ── Editor ────────────────────────────────────────────────────────────────────
const view = createEditor(editorEl, initialProgram, {
  onDocChange: onEditorChange,
  langService,
  say: (text, shown) => (shown ? setStatus(text) : announce(text)),
  describedBy: 'editor-hint',
});
// Expose the view + language service for browser debugging / automated e2e tests
// (harmless).  __mdkLang lets the e2e assert hover/completion data deterministically,
// independent of CM6's timing-finicky synthetic-mouse hover trigger.
window.__mdkView = view;
window.__mdkLang = langService;

// ── Engine gate ───────────────────────────────────────────────────────────────
const gcOk = hasWasmGC();
if (!gcOk) {
  gcBanner.textContent = 'This browser cannot run the playground because it does not support WasmGC. '
    + 'Recent versions of Chrome, Firefox and Safari (18.2 or later) do.';
  setAvailable(runBtn, false);
}

// ── State ─────────────────────────────────────────────────────────────────────
let runGeneration = 0;
let activeCompile = null;
let cachedAssets   = null;  // { wasm, runtime, core, wat2wasmBytes }
let assetsLoading  = null;  // pending Promise<assets>

// Language service (live diagnostics)
let langWorker     = null;  // language-worker.js
let langReady      = false;
let analyzeSeq      = 0;    // monotonically increasing request id
let analyzeInFlight = false;
let pendingSource   = null; // latest un-analyzed source when a request is in flight
let debounceTimer   = null;

// Console appends are buffered and flushed once per animation frame as a
// single fragment, with one scroll per flush: a per-call append plus scrollTop
// write forces a synchronous layout for every printed line.
let consoleQueue = [];
let consoleFlushScheduled = false;
let lastConsoleClass = '';

function flushConsole() {
  consoleFlushScheduled = false;
  if (consoleQueue.length === 0) return;
  const frag = document.createDocumentFragment();
  for (const [cls, text] of consoleQueue) {
    const span = document.createElement('span');
    span.className = cls;
    span.textContent = text;
    frag.appendChild(span);
  }
  consoleQueue = [];
  consolePane.appendChild(frag);
  consolePane.scrollTop = consolePane.scrollHeight;
}

// A runaway program can print far faster than the console can render, so the
// pane keeps only the first CONSOLE_CAP_CHARS characters of stdout/stderr
// streamed by the program and says so once, at the first dropped character. The
// kill message, meta lines and the final runtime-error message are not part of
// that stream and are always shown (see the 'error' handler).
const CONSOLE_CAP_CHARS = 1000000;
let consoleOutChars = 0;
let consoleCapNoticed = false;

function appendProgramOutput(cls, text) {
  const room = CONSOLE_CAP_CHARS - consoleOutChars;
  if (text.length <= room) {
    consoleOutChars += text.length;
    appendConsole(cls, text);
    return;
  }
  if (room > 0) appendConsole(cls, text.slice(0, room));
  consoleOutChars = CONSOLE_CAP_CHARS;
  if (!consoleCapNoticed) {
    consoleCapNoticed = true;
    appendConsole('con-meta', `\n[output truncated: the console keeps the first ${CONSOLE_CAP_CHARS.toLocaleString('en-US')} characters]\n`);
  }
}

function clearConsole() {
  consoleOutChars = 0;
  consoleCapNoticed = false;
  consoleQueue = [];
  lastConsoleClass = '';
  consolePane.innerHTML = '';
}

function appendConsole(cls, text) {
  // Colour alone would not tell stderr from stdout, so each stretch of it starts
  // with its name.
  if (cls === 'con-stderr' && lastConsoleClass !== cls) {
    text = text.replace(/^\n*/, '$&stderr: ');
  }
  lastConsoleClass = cls;
  consoleQueue.push([cls, text]);
  if (!consoleFlushScheduled) {
    consoleFlushScheduled = true;
    requestAnimationFrame(flushConsole);
  }
}

function setStatus(msg, cls) {
  // A live region: writing the same text again could have it read again.
  if (statusLine.textContent !== msg) statusLine.textContent = msg;
  statusLine.className = 'b-status ' + (cls || '');
}

// ── Problems ─────────────────────────────────────────────────────────────────
// Three places show the compiler's findings: the editor marks them, the list under
// it names them with a button that goes to each, and the console prints them after
// a Run.  The list also reaches a screen reader, through #announcer.
function printProblems(problems) {
  for (const p of problems) {
    const place = p.line === null ? '' : ' ' + p.line + ':' + p.column;
    appendConsole('con-problem', '[' + p.severity + ']' + place + '  ' + p.message);
    if (p.help) appendConsole('con-help', 'help: ' + p.help);
  }
}

let listedProblems = '[]';  // what the list shows, as JSON

function listProblems(problems) {
  const shown = JSON.stringify(problems);
  if (shown === listedProblems) return;
  listedProblems = shown;
  problemsPane.hidden = problems.length === 0;
  problemsLabel.textContent = problemCount(problems);
  problemsList.replaceChildren(...problems.map((p) => {
    const item = document.createElement('li');
    const button = document.createElement('button');
    button.type = 'button';
    button.textContent = (p.line === null ? '' : 'line ' + p.line + ': ') + p.message;
    button.addEventListener('click', () => selectRange(view, p.from, p.to));
    item.append(button);
    if (p.help) {
      const help = document.createElement('p');
      help.textContent = 'help: ' + p.help;
      item.append(help);
    }
    return item;
  }));
}

// Text for a screen reader only.  Emptied first, so that the same text twice is
// read twice.
let announceTimer = null;
function announce(text) {
  announcer.textContent = '';
  clearTimeout(announceTimer);
  announceTimer = setTimeout(() => { announcer.textContent = text; }, 60);
}

// The list and its announcement wait for a pause in the typing: a half-written
// line is wrong at every keystroke.
let problemsTimer = null;
function showLiveProblems(problems) {
  clearTimeout(problemsTimer);
  problemsTimer = setTimeout(() => {
    const before = listedProblems;
    listProblems(problems);
    if (listedProblems === before) return;
    const first = problems[0];
    announce(problemCount(problems)
      + (first ? '. ' + (first.line === null ? '' : 'Line ' + first.line + ': ') + first.message : ''));
  }, PROBLEMS_DELAY_MS);
}

// Mark `files` in the editor and return them as the page lists them.
function applyDiagnostics(files) {
  setSquiggles(view, files || []);
  return problemList(getValue(view), files);
}

// ── Asset loader ──────────────────────────────────────────────────────────────
// Standard-library modules and the playground's own animation modules share the
// browser vfs so their source-level imports resolve as they do natively. The
// manifests keep the standard library catalog separate from playground-only APIs.
async function fetchOk(name) {
  const r = await fetch(name);
  if (!r.ok) throw new Error('failed to fetch ' + name + ' (' + r.status + ')');
  return r;
}

// The shipped prelude interface and its compiler fingerprint are an optimization:
// a 404 or a network error on either leaves the guest checking core as before, so
// neither may fail the asset wave.
async function fetchTextOrNull(name) {
  try {
    const r = await fetch(name);
    return r.ok ? await r.text() : null;
  } catch {
    return null;
  }
}

async function loadBrowserModules() {
  const lists = await Promise.all([
    fetchOk('dist/stdlib_modules.json').then((r) => r.json()),
    fetchOk('dist/playground_modules.json').then((r) => r.json()),
  ]);
  const ids = lists.flat();
  const texts = await Promise.all(ids.map(async (m) => (await fetchOk('dist/' + m + '.mdk')).text()));
  const extra = {};
  ids.forEach((m, i) => { extra[m] = texts[i]; });
  return extra;
}

async function loadAssets() {
  if (cachedAssets) return cachedAssets;
  if (assetsLoading) return assetsLoading;

  assetsLoading = (async () => {
    // One wave: every fetch in flight at once.  The modules wait only for their
    // (small) list, while the compiler wasm is still arriving.
    const [wasmResp, runtimeResp, coreResp, wat2wasmResp, extra, ifaceText, fingerprintText] = await Promise.all([
      fetchOk('dist/playground.wasm'),
      fetchOk('dist/runtime.mdk'),
      fetchOk('dist/core.mdk'),
      fetchOk('vendor/wat2wasm/wat2wasm_bg.wasm'),
      loadBrowserModules(),
      fetchTextOrNull('dist/core.mdki'),
      fetchTextOrNull('dist/compiler_fingerprint.txt'),
    ]);
    // The pair travels together: one without the other is the same as neither.
    const shipped = ifaceText != null && fingerprintText != null;
    const coreInterface = shipped ? ifaceText : undefined;
    const compilerFingerprint = shipped ? fingerprintText : undefined;
    const [wasm, runtime, core, wat2wasmBytes] = await Promise.all([
      wasmResp.arrayBuffer(),
      runtimeResp.text(),
      coreResp.text(),
      wat2wasmResp.arrayBuffer(),
    ]);
    cachedAssets = { wasm, runtime, core, wat2wasmBytes, extra, coreInterface, compilerFingerprint };
    return cachedAssets;
  })();
  // A failed load is forgotten too, so that the next Run tries again.
  const settled = () => { assetsLoading = null; };
  assetsLoading.then(settled, settled);

  return assetsLoading;
}

// ── Language worker (live diagnostics) ────────────────────────────────────────
function getLanguageWorker() {
  if (!langWorker) {
    langWorker = new Worker('language-worker.js', { type: 'module' });
    langWorker.onmessage = (e) => {
      const m = e.data;
      if (m.type === 'ready') { langReady = true; return; }
      if (m.type === 'diagnostics') {
        // Ignore stale responses (only the newest analyzeSeq matters).
        if (m.id === analyzeSeq) showLiveProblems(applyDiagnostics(m.files));
        onAnalyzeDone();
      } else if (m.type === 'error') {
        onAnalyzeDone();
      }
    };
    langWorker.onerror = () => { langReady = false; langWorker = null; analyzeInFlight = false; };
  }
  return langWorker;
}

// Initialize the language worker with the compiler assets (structured-clone the
// wasm bytes so cachedAssets stays intact for the run compiler-worker).
async function initLanguageService() {
  let assets;
  try { assets = await loadAssets(); }
  catch { return; }  // Run button surfaces asset errors; live diag stays quiet.
  const w = getLanguageWorker();
  w.postMessage({
    type: 'init',
    assets: { wasm: assets.wasm, runtime: assets.runtime, core: assets.core, extra: assets.extra, coreInterface: assets.coreInterface, compilerFingerprint: assets.compilerFingerprint },
  });
  // Kick an initial analyze once the worker signals ready.
  scheduleAnalyze();
  // Warm the main-thread hover/completion module in the background.
  warmLangService();
}

function onEditorChange() {
  clearTimeout(problemsTimer);
  if (debounceTimer) clearTimeout(debounceTimer);
  debounceTimer = setTimeout(scheduleAnalyze, ANALYZE_DEBOUNCE_MS);
}

// Coalescing dispatcher: at most one analyze in flight; the latest source is
// queued and sent when the previous completes (natural cancellation).
function scheduleAnalyze() {
  if (!langReady) {
    // Worker not up yet — retry shortly (init posts 'ready').
    setTimeout(scheduleAnalyze, 120);
    return;
  }
  const source = getValue(view);
  if (analyzeInFlight) { pendingSource = source; return; }
  analyzeInFlight = true;
  analyzeSeq += 1;
  getLanguageWorker().postMessage({ type: 'analyze', id: analyzeSeq, source });
}

function onAnalyzeDone() {
  analyzeInFlight = false;
  if (pendingSource != null) {
    pendingSource = null;
    scheduleAnalyze();
  }
}

// ── Run, Stop, Pause ─────────────────────────────────────────────────────────
// A `disabled` button that has the focus loses it, and the keyboard user with it.
// These three are marked unavailable instead, and a press then does nothing.
function setAvailable(button, available) {
  const state = String(!available);
  if (button.getAttribute('aria-disabled') !== state) button.setAttribute('aria-disabled', state);
}

function onPress(button, action) {
  button.addEventListener('click', () => {
    if (button.getAttribute('aria-disabled') !== 'true') action();
  });
}

function hidePause(hidden) {
  if (hidden && document.activeElement === pauseBtn) runBtn.focus();
  pauseBtn.hidden = hidden;
}

// On a short window the result can be below the fold.
function reveal(pane) {
  pane.scrollIntoView({ block: 'nearest' });
}

// ── Canvas and program state ─────────────────────────────────────────────────
const canvasPanel = document.getElementById('canvas-pane');
const canvas = document.getElementById('animation-canvas');
const pauseBtn = document.getElementById('pause-btn');
const stopBtn = document.getElementById('stop-btn');
const compileDispatcher = createCompileDispatcher({
  createWorker: () => new Worker('compiler-worker.js', { type: 'module' }),
});
let manualPaused = false;
let runningStartedAt = 0;
function measureViewport() {
  const rect = (canvasPanel.hidden ? consolePane.parentElement : canvas).getBoundingClientRect();
  const width = Math.max(0, rect.width);
  return { width, height: width * 9 / 16, dpr: window.devicePixelRatio || 1 };
}
function displayState({ state, continuous, message, shown, presented }) {
  const ended = ['done', 'failed', 'stopped'].includes(state);
  if (presented && canvasPanel.hidden) {
    canvasPanel.hidden = false;
    reveal(canvasPanel);
  }
  if (presented || ended) setAvailable(runBtn, gcOk);
  hidePause(continuous !== true && state !== 'loading' && state !== 'paused');
  setAvailable(pauseBtn, !ended);
  pauseBtn.textContent = manualPaused ? 'Resume' : 'Pause';
  if (continuous && state === 'paused' && !document.hidden) {
    manualPaused = true;
    pauseBtn.textContent = 'Resume';
  }
  setAvailable(stopBtn, !ended);
  if (state === 'failed') {
    if (!shown || consoleCapNoticed) appendConsole('con-stderr', '\n' + message + '\n');
    setStatus('runtime error', 'error');
    reveal(consolePane.parentElement);
  } else if (state === 'done') {
    const ms = Math.round(performance.now() - runningStartedAt);
    setStatus('finished', 'ok');
    appendConsole('con-meta', 'Compiled and ran in ' + ms + ' ms.');
    if (canvasPanel.hidden) reveal(consolePane.parentElement);
  } else if (state === 'stopped') setStatus('stopped');
  else setStatus(state === 'paused' ? 'paused' : 'running…');
}
const animationController = createAnimationController({
  createWorker: () => new Worker('worker.js', { type: 'module' }),
  renderer: createCanvasRenderer(canvas),
  requestAnimationFrame: (fn) => requestAnimationFrame(fn),
  cancelAnimationFrame: (id) => cancelAnimationFrame(id),
  setTimeout: (fn, ms) => setTimeout(fn, ms),
  clearTimeout: (id) => clearTimeout(id),
  reducedMotion: () => matchMedia('(prefers-reduced-motion: reduce)').matches,
  measureViewport,
  startupTimeout: RUN_TIMEOUT_MS,
  status: displayState,
  output: ({ type, text }) => appendProgramOutput(type === 'stdout' ? 'con-stdout' : 'con-stderr', text),
});
// Returns whether a compile was under way; the controller says 'stopped' either way.
function stopProgram() {
  runGeneration++;
  const compiling = activeCompile !== null && compileDispatcher.cancel(activeCompile);
  activeCompile = null;
  animationController.stop();
  manualPaused = false;
  releasePointer();
  return compiling;
}
onPress(stopBtn, () => {
  if (stopProgram()) setStatus('stopped while compiling; the program did not run');
});
onPress(pauseBtn, () => {
  manualPaused = !manualPaused;
  if (manualPaused) animationController.pause();
  else animationController.resume();
});
const observer = new ResizeObserver(() => animationController.resize(measureViewport()));
observer.observe(consolePane.parentElement);
window.addEventListener('resize', () => animationController.resize(measureViewport()));
document.addEventListener('visibilitychange', () => {
  animationController.visibility(document.hidden);
});
let capturedPointer = null;
function releasePointer(outside = true) {
  if (capturedPointer !== null && canvas.hasPointerCapture(capturedPointer))
    canvas.releasePointerCapture(capturedPointer);
  capturedPointer = null;
  animationController.pointer(outside ? { down: false, inside: false } : { down: false });
}
for (const type of ['pointerdown', 'pointermove', 'pointerup', 'pointercancel', 'pointerleave', 'lostpointercapture']) {
  canvas.addEventListener(type, (event) => {
    if (!event.isPrimary) return;
    if (type === 'pointercancel' || type === 'lostpointercapture') {
      releasePointer(type === 'pointercancel'); return;
    }
    const rect = canvas.getBoundingClientRect();
    const inside = event.clientX >= rect.left && event.clientX <= rect.right
      && event.clientY >= rect.top && event.clientY <= rect.bottom && type !== 'pointerleave';
    animationController.pointer({ x: event.clientX - rect.left - rect.width / 2,
      y: rect.height / 2 - (event.clientY - rect.top), inside,
      down: type === 'pointerdown' || (type !== 'pointerup' && (event.buttons & 1) !== 0) });
    if (type === 'pointerdown') {
      capturedPointer = event.pointerId;
      canvas.setPointerCapture(event.pointerId);
      event.preventDefault();
    } else if (type === 'pointerup') releasePointer(false);
  });
}
window.addEventListener('blur', releasePointer);
document.addEventListener('visibilitychange', () => { if (document.hidden) releasePointer(); });
window.addEventListener('pagehide', () => {
  stopProgram(); compileDispatcher.dispose(); animationController.dispose(); observer.disconnect();
});
function endRun() {
  setAvailable(stopBtn, false);
  setAvailable(runBtn, true);
}
async function runProgram() {
  if (!gcOk) return;
  stopProgram();
  const generation = ++runGeneration;
  manualPaused = false;
  canvasPanel.hidden = true;
  clearConsole();
  setAvailable(runBtn, false);
  setAvailable(stopBtn, true);
  hidePause(true);
  setStatus('loading compiler…');
  const source = getValue(view);
  let assets;
  try { assets = await loadAssets(); }
  catch (error) {
    if (generation !== runGeneration) return;
    endRun();
    setStatus('could not load the compiler: ' + error.message, 'error');
    return;
  }
  if (generation !== runGeneration) return;
  // The first load may have failed, or the worker since: live checking starts here too.
  if (!langWorker) initLanguageService();
  runningStartedAt = performance.now();
  setStatus('compiling…');
  activeCompile = generation;
  let reply;
  try { reply = await compileDispatcher.request({ runId: generation, source, assets }); }
  catch (error) {
    if (generation !== runGeneration) return;
    activeCompile = null;
    endRun();
    setStatus('compiler error: ' + error.message, 'error');
    return;
  }
  if (generation !== runGeneration || reply.kind === 'cancelled') return;
  activeCompile = null;
  const result = reply.result;
  const files = result.diagnostics?.files;
  const problems = problemList(source, files);
  // After an edit made during the compile these places are not the editor's any more.
  if (getValue(view) === source) {
    applyDiagnostics(files);
    listProblems(problems);
  }
  printProblems(problems);
  if (!result.ok) {
    if (problems.length === 0) appendConsole('con-problem', 'The compiler failed without giving a reason. This is a bug in Medaka.');
    endRun();
    setStatus('compile error', 'error');
    reveal(consolePane.parentElement);
    return;
  }
  animationController.start({ runId: generation, wasm: result.wasm, isolated: crossOriginIsolated,
    viewport: { ...measureViewport(), revision: 0 } });
  if (document.hidden) animationController.visibility(true);
}

onPress(runBtn, runProgram);

const onMac = /Mac|iPhone|iPad/.test(navigator.platform);
document.getElementById('run-keys').textContent = onMac ? '⌘⏎' : 'Ctrl+Enter';

// Cmd/Ctrl+Enter runs the program from anywhere on the page.  Taken on the way
// down, before the editor sees it: CodeMirror's own binding inserts a blank line.
window.addEventListener('keydown', (e) => {
  if ((e.metaKey || e.ctrlKey) && e.key === 'Enter') {
    e.preventDefault();
    e.stopPropagation();
    if (!e.repeat) runProgram();
  } else if (e.key === 'Escape') dismissTooltips(view);
}, true);

// Following the link would put its own hash over a shared program's.
document.querySelector('.skip-link').addEventListener('click', (e) => {
  e.preventDefault();
  view.focus();
});

// ── Examples picker ───────────────────────────────────────────────────────────
for (const id of Object.keys(ANIMATION_EXAMPLES)) {
  exampleSelect.append(new Option(id, id));
}
if (sharedProgram) {
  const shared = new Option('shared program', '');
  shared.hidden = true;
  exampleSelect.prepend(shared);
}
let pickedExample = sharedProgram ? '' : startExample;
exampleSelect.value = pickedExample;

exampleSelect.addEventListener('change', () => {
  const src = EXAMPLES[exampleSelect.value];
  const current = getValue(view);
  // Arrow keys change a closed picker at once in some browsers, so a program of
  // the visitor's own is never replaced without a question.
  const own = current.trim() !== '' && !Object.values(EXAMPLES).includes(current);
  if (own && !window.confirm('Replace the program in the editor with the example "' + exampleSelect.value + '"?')) {
    exampleSelect.value = pickedExample;
    return;
  }
  pickedExample = exampleSelect.value;
  stopProgram(); // its output would land under the new example
  setValue(view, src);
  window.history.replaceState(null, '', '#example=' + encodeURIComponent(pickedExample));
  clearConsole();
  setStatus('');
  scheduleAnalyze();
});

// ── Share (permalink) ─────────────────────────────────────────────────────────
shareBtn.addEventListener('click', async () => {
  const hash = '#code=' + encodeProgram(getValue(view));
  window.history.replaceState(null, '', hash);
  try {
    await navigator.clipboard.writeText(window.location.origin + window.location.pathname + hash);
    setStatus('link copied');
  } catch {
    // The clipboard is refused on an insecure origin, for one.
    setStatus('not copied; the link is in the address bar');
  }
});

// ── Boot the live language service (only if the engine can run) ───────────────
if (gcOk) initLanguageService();
