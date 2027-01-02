// medaka_host.mjs — the one host for an emitted WasmGC module: it builds the `env`
// import object from capability slices, and runs a program with one flush discipline.
//
// Served with Cross-Origin-Embedder-Policy (playground/_headers): a module worker
// imports it, and WebKit refuses a module worker's import without that header.  The
// edge keeps the headers it cached for an unchanged body, so a header-rule change for
// this file only takes effect when its bytes change too.
//
// Consumers: test/wasm/run.js (every wasm gate, profile wasmgc/node),
// playground/worker.js (the user's program, wasmgc/browser-worker),
// playground/compile.mjs (the compiler itself, COMPILER_HOST), and the runner stubs in
// playground/roundtrip_test.mjs and playground/client_flow_test.mjs, and the loader
// `medaka build --target wasmgc/edge` writes beside the wasm (compiler/backend/
// wasm_loader.mdk: `run` and `fetch` over runToResult and textResponse).  The import
// surface is docs/spec/WASM-SEMANTICS.md §3; WH3 and WH4 hold here, once.
//
// API:
//   createHost(profile, opts) -> host       host.imports is the import object
//                                           host.importsFor(promising) is one run's
//   makeImports(profile, opts) -> imports   createHost(profile, opts).imports
//   jspiAvailable() -> boolean              the engine has JSPI
//   promiseImport(capability, key, fn, promising) -> import   a promise-answering key
//   createProgramSession(wasm, host, opts) -> Promise<{ invokeMain, dispose }>
//   runProgram(wasm, host, opts) -> { kind: 'done' } | { kind: 'exit', code }
//                                 | { kind: 'error', error, inProgram }
//   runToResult(module, profile, opts) -> Promise<{ stdout, stderr, exitCode }>
//                                           one buffered run: done is 0, exit is its code,
//                                           an error is 1 with its message appended to stderr
//   textResponse(result) -> Response        stdout as text/plain; 200 on exit 0, else 500
//   profile = a name in PROFILES, or a host configuration such as COMPILER_HOST.
//   opts = { vfs, args, getEnv, executablePath, stdin, sink, streaming, isolated, hostLabel, withheldHint, fetch }

// ── capability slices ────────────────────────────────────────────────────────
// Each slice lists the import keys it implements.  A key may sit in several slices
// when they share it (the path and result byte channels, WH5); it is real when any
// installed slice lists it.  `needs` is the effect labels a profile must grant for
// the slice to be installed; `process` marks the slices only a process host has
// (`args` and `exit` carry no effect label in stdlib/runtime.mdk).
const PATH_KEYS = ['mdk_path_reset', 'mdk_path_push'];
const GRANT_KEYS = ['mdk_grant_reset', 'mdk_grant_push'];
const RESULT_KEYS = ['mdk_result_len', 'mdk_result_word'];
const MATH_KEYS = [
  'mdk_cbrt', 'mdk_exp', 'mdk_log', 'mdk_log2', 'mdk_log10',
  'mdk_sin', 'mdk_cos', 'mdk_tan', 'mdk_asin', 'mdk_acos', 'mdk_atan',
  'mdk_sinh', 'mdk_cosh', 'mdk_tanh', 'mdk_pow', 'mdk_atan2', 'mdk_hypot',
];
// `externs` names the stdlib/runtime.mdk externs a slice that a profile can withhold
// serves, keyless slices included: the names a program calls to reach it.
export const SLICES = {
  stdout: { needs: ['Stdout'], keys: ['mdk_write_byte', 'mdk_write_words'], externs: ['putStr'] },
  stderr: { needs: ['Stderr'], keys: ['mdk_write_err_byte'], externs: ['ePutStr'] },
  floatfmt: { needs: [], keys: ['mdk_float_fmt', 'mdk_float_fmt_byte', 'mdk_float_fixed', 'mdk_float_fixed_byte', 'mdk_float_sig', 'mdk_float_sig_byte'] },
  math: { needs: [], keys: MATH_KEYS },
  strtod: { needs: [], keys: ['mdk_str_to_float', 'mdk_str_to_float_ok', ...PATH_KEYS] },
  fs: {
    needs: ['FileRead', 'FileWrite', 'FileLink'],
    keys: [
      'mdk_read_file', 'mdk_file_exists', 'mdk_path_entry_exists', 'mdk_canonicalize_path',
      'mdk_write_file_reset', 'mdk_write_file_push', 'mdk_write_file_commit',
      'mdk_write_file', 'mdk_append_file', 'mdk_rename', 'mdk_list_dir', 'mdk_stat_file', 'mdk_stat_field',
      'mdk_create_private_entry', 'mdk_make_dir', 'mdk_remove_file', 'mdk_remove_dir', 'mdk_fsync', 'mdk_file_mode', 'mdk_write_file_mode',
      'mdk_is_symlink', 'mdk_set_file_mode', 'mdk_make_temp_dir',
      'mdk_read_link', 'mdk_create_symlink', 'mdk_set_modified_time',
      ...PATH_KEYS, ...RESULT_KEYS, ...GRANT_KEYS,
    ],
    externs: [
      'readFile', 'readFileBytes', 'fileExists', 'pathEntryExists', 'canonicalizePath', 'writeFile', 'writeFileBytes',
      'appendFile', 'writeFileMode', 'rename', 'listDir', 'statFile', 'fileMode', 'makeDir', 'createPrivateEntryRaw', 'removeFile', 'removeDir',
      'fsync', 'isSymlink', 'setFileMode', 'makeTempDir', 'readLink', 'createSymlink', 'setModifiedTime',
    ],
  },
  // A declared bound's frame, of a file label or of `Net` (EFFECTS-SEMANTICS §7), is
  // bookkeeping, not a capability: a bounded body that performs nothing runs anywhere.
  filebound: { needs: [], keys: ['mdk_file_bound_enter', 'mdk_file_bound_exit', ...GRANT_KEYS] },
  env: {
    needs: ['Env'],
    keys: ['mdk_get_env', 'mdk_executable_path', ...PATH_KEYS, ...RESULT_KEYS],
    externs: ['getEnv', 'executablePath'],
  },
  args: { needs: [], process: true, keys: ['mdk_args_count', 'mdk_arg_len', 'mdk_arg_byte'], externs: ['args'] },
  exit: { needs: [], process: true, keys: ['mdk_exit'], externs: ['exit'] },
  clock: {
    needs: ['Clock'],
    keys: ['mdk_wall_time_sec', 'mdk_monotonic_sec', 'mdk_sleep_ms'],
    externs: ['wallTimeSec', 'monotonicSec', 'sleepMs'],
  },
  entropy: { needs: ['Rand'], keys: ['mdk_os_entropy', 'mdk_rng_seed', ...RESULT_KEYS], externs: ['osEntropyBytes'] },
  // fetchText: the url arrives on the path channel and the body (or the failure text)
  // leaves on the result channel.  The import answers with a promise, so it is
  // installed only through `host.importsFor(promising)`.
  net: {
    needs: ['Net'],
    keys: ['mdk_fetch_text', ...PATH_KEYS, ...RESULT_KEYS, ...GRANT_KEYS],
    externs: ['fetchText'],
  },
  stdin: {
    needs: ['Stdin'],
    keys: ['mdk_read_line', 'mdk_read_all', 'mdk_read_exactly', ...RESULT_KEYS],
    externs: ['readLine', 'readLineOpt', 'readAll', 'readExactly'],
  },
};

// The wasmgc rows of compiler/types/target_profile.mdk `profileRows`: the labels
// each profile grants.  A profile's slices are the ones whose `needs` it grants.
// Every profile grants `FFI`: a foreign call runs through the extern's `js` binding,
// and the compiler's target check refuses a reached extern that has none.
export const PROFILES = {
  'wasmgc/node': {
    grants: ['Stdout', 'Stderr', 'Stdin', 'Clock', 'Env', 'Rand', 'FileRead', 'FileWrite', 'FileLink', 'FFI'],
    process: true,
  },
  'wasmgc/browser-worker': {
    grants: ['Stdout', 'Stderr', 'Clock', 'Rand', 'FileRead', 'FileWrite', 'FileLink', 'FFI'],
    process: false,
  },
  'wasmgc/edge': { grants: ['Stdout', 'Stderr', 'Clock', 'Rand', 'Net', 'FFI'], process: false },
  'wasmgc/wasi-p2': { grants: ['FFI'], process: false },
};

// The compiler running in the browser (playground/compile.mjs) is a host
// configuration, not a target profile: `fs` over the source vfs, `args` as the call's
// argv, and an `env` that answers None.
export const COMPILER_HOST = {
  name: 'the playground compiler host',
  slices: ['stdout', 'stderr', 'floatfmt', 'math', 'strtod', 'fs', 'filebound', 'env', 'args', 'exit', 'clock'],
};

export function profileSlices(profile) {
  const p = PROFILES[profile];
  if (!p) throw new Error(`unknown host profile \`${profile}\` (known: ${Object.keys(PROFILES).join(', ')})`);
  return Object.keys(SLICES).filter((s) =>
    SLICES[s].needs.every((l) => p.grants.includes(l)) && (!SLICES[s].process || p.process));
}

// The import keys a profile (or host configuration) installs for real.
export function installedKeys(profile) {
  const slices = typeof profile === 'string' ? profileSlices(profile) : profile.slices;
  return [...new Set(slices.flatMap((s) => SLICES[s].keys))];
}

// The externs of the slices a profile withholds: a program calling one cannot run
// there as documented.  The playground's runnability rule (render_docs.mjs and,
// restated independently, guide_wasm_differential.mjs) reads this for
// `wasmgc/browser-worker`.
export function withheldExterns(profile) {
  const installed = new Set(profileSlices(profile));
  return Object.keys(SLICES)
    .filter((s) => !installed.has(s))
    .flatMap((s) => SLICES[s].externs || []);
}

// Externs of a slice a profile can install that no wasm build lowers (their wasm row in
// compiler/backend/extern_catalog.mdk is NotProvided): a call to one does not compile
// for any wasmgc profile, so the runnability rule reads them beside withheldExterns.
// Empty while every extern a granted slice serves has a wasm lowering; an extern whose
// wasm row is NotProvided belongs here until it gains one.
export const WASM_GAP_EXTERNS = [];

// The extern a key serves, for a withheld slice's message.  medaka_host_test.mjs asserts
// every key of a withholdable slice has a row naming one of that slice's `externs`.
export const KEY_EXTERN = {
  mdk_write_byte: 'putStr', mdk_write_words: 'putStr', mdk_write_err_byte: 'ePutStr',
  mdk_read_file: 'readFile', mdk_file_exists: 'fileExists', mdk_path_entry_exists: 'pathEntryExists', mdk_canonicalize_path: 'canonicalizePath',
  mdk_write_file_reset: 'writeFileBytes', mdk_write_file_push: 'writeFileBytes',
  mdk_write_file_commit: 'writeFileBytes', mdk_write_file: 'writeFile', mdk_append_file: 'appendFile',
  mdk_rename: 'rename',
  mdk_list_dir: 'listDir', mdk_stat_file: 'statFile', mdk_stat_field: 'statFile', mdk_get_env: 'getEnv',
  mdk_create_private_entry: 'createPrivateEntryRaw', mdk_make_dir: 'makeDir', mdk_remove_file: 'removeFile', mdk_remove_dir: 'removeDir', mdk_fsync: 'fsync', mdk_file_mode: 'fileMode',
  mdk_write_file_mode: 'writeFileMode',
  mdk_is_symlink: 'isSymlink', mdk_set_file_mode: 'setFileMode', mdk_make_temp_dir: 'makeTempDir',
  mdk_read_link: 'readLink', mdk_create_symlink: 'createSymlink', mdk_set_modified_time: 'setModifiedTime',
  mdk_read_line: 'readLine', mdk_read_all: 'readAll', mdk_read_exactly: 'readExactly',
  mdk_os_entropy: 'osEntropyBytes', mdk_rng_seed: 'osEntropyBytes', mdk_executable_path: 'executablePath',
  mdk_args_count: 'args', mdk_arg_len: 'args', mdk_arg_byte: 'args', mdk_exit: 'exit',
  mdk_wall_time_sec: 'wallTimeSec', mdk_monotonic_sec: 'monotonicSec', mdk_sleep_ms: 'sleepMs',
  mdk_fetch_text: 'fetchText',
  mdk_result_len: 'readFile/getEnv result', mdk_result_word: 'readFile/getEnv result',
};

// The IPv4 address a URL's host is read as when the URL does not spell that address:
// `http://127.1/`, `http://010.0.0.1/` (octal: 8.0.0.1), `http://2130706433/`, a host
// with percent escapes or full-width digits.  `Net` is charged at the URL's text, so
// such a host is refused and not reached under another name, as the native socket
// calls refuse it.  `null` for a host that is a name, an IPv6 address, or an IPv4
// address spelled as itself.
export function disguisedAddress(url) {
  let host;
  try { host = new URL(url).hostname; } catch (_) { return null; }
  if (!/^\d{1,3}(\.\d{1,3}){3}$/.test(host)) return null;
  const written = /^[A-Za-z][A-Za-z0-9+.-]*:\/\/(?:[^/?#@]*@)?([^/?#:]*)/.exec(url);
  return written !== null && written[1] === host ? null : host;
}

// ── errors ───────────────────────────────────────────────────────────────────
// A call into a withheld slice.  `capability` is the slice name.
export class CapabilityError extends Error {
  constructor(capability, message) {
    super(message);
    this.name = 'CapabilityError';
    this.capability = capability;
  }
}
// A `js` binding failed: it threw, or returned a value of the wrong type
// (docs/spec/WASM-SEMANTICS.md section 3.1).  `binding` is the JS name.
export class JsBindingError extends Error {
  constructor(binding, message) {
    super(message);
    this.name = 'JsBindingError';
    this.binding = binding;
  }
}
// A module that exports `mdk_main` without the `mdk_entry_split` marker was emitted
// with `main` inside its start function: instantiating it runs the program, and
// calling `mdk_main` would run it again.  It is refused before instantiation.
export class OldEntryShape extends Error {}
// A module imports an `env` key no slice lists: the compiler emitted a key the host cannot
// even withhold, so the profile and the slice set have drifted.
export class HostKeyError extends Error {
  constructor(message, keys) {
    super(message);
    this.name = 'HostKeyError';
    this.keys = keys;
  }
}
// Thrown by `mdk_exit` to unwind the guest; the host that called `mdk_main` ends the run.
export class ExitSignal extends Error {
  constructor(code) { super('exit ' + code); this.code = code; }
}

// ── JSPI: host imports that wait on a promise (WASM-ASYNC-DESIGN WA-5) ──────
// With JS Promise Integration, a `WebAssembly.Suspending` import may answer with a
// promise: the guest's stack is suspended until it settles, and the event loop runs
// meanwhile.  That needs both halves of the API, and an entry called through
// `WebAssembly.promising`: V8 traps (SuspendError) on any call to a Suspending import
// from an entry that was not, whatever the import returns.  So only runProgram, whose
// entry is promising for a module that `maySuspend`, installs the Suspending forms
// (`host.importsFor`); every other caller of `mdk_main` gets the synchronous ones.
export function jspiAvailable() {
  return typeof WebAssembly.Suspending === 'function' && typeof WebAssembly.promising === 'function';
}

// A limit of the engine, not of the program's own checks, that ended a run: the message
// is the coded line native code prints for it, and `cause` the engine's error.
export class EngineLimitError extends Error {
  constructor(message, cause) { super(message, { cause }); this.name = 'EngineLimitError'; }
}

// What ended a run, with the engine's own words for its stack or array-length limit
// replaced.  V8 and JavaScriptCore say "Maximum call stack size exceeded", Firefox "too
// much recursion"; an array longer than the engine allows is a RuntimeError in every one.
function codedLimit(e) {
  const text = e instanceof Error ? e.message : '';
  if (e instanceof RangeError || e?.name === 'InternalError') {
    if (/call stack|too much recursion/i.test(text))
      return new EngineLimitError('runtime error [E-STACK-OVERFLOW]: stack overflow (recursion too deep)', e);
  }
  if (e instanceof WebAssembly.RuntimeError && /array.*too (large|big|many)|too many array elements/i.test(text))
    return new EngineLimitError('runtime error [E-OUT-OF-MEMORY]: out of memory (an array is longer than this engine allows)', e);
  return e;
}

// Whether `module` imports one of the Suspending forms in `imports`.  A module that does
// not is entered as an ordinary export: under a promising entry the guest is on a stack of
// its own, and each host call pays for a switch to the engine's and back.
function maySuspend(module, imports) {
  return WebAssembly.Module.imports(module)
    .some((i) => imports[i.module]?.[i.name] instanceof WebAssembly.Suspending);
}

// The import for host key `key` of slice `capability` whose JS side `fn` answers with a
// promise.  `promising` says whether the run's entry is promising (runProgram's, with
// JSPI present); otherwise the import raises a CapabilityError naming JSPI, since
// there is no way to wait on the promise and answering at once would be wrong.
export function promiseImport(capability, key, fn, promising) {
  if (promising) return new WebAssembly.Suspending(fn);
  return () => noJspi(capability, key);
}

function noJspi(capability, key) {
  throw new CapabilityError(capability,
    `${KEY_EXTERN[key] || key} waits on the host, which needs JSPI (WebAssembly.Suspending and `
    + 'WebAssembly.promising) and a promising entry; this engine or entry does not provide it');
}

// A thenable is any object or function with a callable `then`: what `await` would wait on.
const isThenable = (v) =>
  v !== null && (typeof v === 'object' || typeof v === 'function') && typeof v.then === 'function';

// ── float formatting (WH2: ≡ medaka_rt.c mdk_float_lexeme) ───────────────────
// SHORTEST-ROUND-TRIP since issue #57. `toExponential()` (no arg) is JS's shortest
// half-even scientific form — it matches C's `%.*e` shortest-precision loop EXACTLY,
// including the 17-digit half-way tie (C printf and JS toExponential(16) diverge there
// — half-even vs half-up — but the no-arg shortest form agrees with C). We take only
// its digits + decimal exponent, then re-derive the layout with the SAME fixed
// threshold as C (scientific iff exp<-4 || exp>=12), lowercase 'e', 2-digit signed
// exponent, and the `.0` append rule.
export function fmt12g(d) {
  if (Number.isNaN(d)) return 'nan';
  if (d === Infinity) return 'inf';
  if (d === -Infinity) return '-inf';
  if (d === 0) return (1 / d === -Infinity) ? '-0.0' : '0.0';
  const neg = d < 0, ad = Math.abs(d);
  const m = ad.toExponential().match(/^(\d)(?:\.(\d+))?e([+-]\d+)$/);
  let digits = m[1] + (m[2] || '');     // shortest significant digits
  const exp = parseInt(m[3], 10);
  digits = digits.replace(/0+$/, '');   // trim (defensive)
  if (digits === '') digits = '0';
  const nd = digits.length;
  let out;
  if (exp < -4 || exp >= 12) {
    const mant = (nd === 1) ? digits : (digits[0] + '.' + digits.slice(1));
    const ea = Math.abs(exp).toString().padStart(2, '0');
    out = mant + 'e' + (exp < 0 ? '-' : '+') + ea;
  } else {
    const pointPos = exp + 1;
    if (pointPos <= 0) out = '0.' + '0'.repeat(-pointPos) + digits;
    else if (pointPos >= nd) out = digits + '0'.repeat(pointPos - nd);
    else out = digits.slice(0, pointPos) + '.' + digits.slice(pointPos);
  }
  if (neg) out = '-' + out;
  if (!/[.eEni]/.test(out)) out = out + '.0';   // the `.0` append rule
  return out;
}

// libm pow.  Math.pow is NaN where IEEE 754 fixes 1: a base of 1 under every exponent,
// and a base of -1 under an infinite one.
function ieeePow(x, y) {
  if (x === 1 || (x === -1 && Math.abs(y) === Infinity)) return 1;
  return Math.pow(x, y);
}

// ── floatToFixed (≡ medaka_rt.c mdk_float_to_fixed) ──────────────────────────
// Number.prototype.toFixed is NOT used: it rounds the decimal expansion half-up and
// drops the sign of -0, and it prints 1e21 in exponent form, where C and Python
// (and so native) round the exact binary value with ties to even and keep every sign.
// The double is split into an integer mantissa and a power of two, scaled by 10^k and
// rounded in BigInt with exact ties going to the EVEN digit, so the result is the
// correctly rounded decimal of the exact value, the same as C's `%.*f`.  The sign is
// the sign BIT, so -0.0 and a negative value that rounds to zero keep their `-`.
const f64Scratch = new DataView(new ArrayBuffer(8));
export function fmtFixed(digits, d) {
  const k = Math.min(Math.max(digits, 0), 100);
  if (Number.isNaN(d)) return 'nan';
  if (d === Infinity) return 'inf';
  if (d === -Infinity) return '-inf';
  f64Scratch.setFloat64(0, d);
  const bits = f64Scratch.getBigUint64(0);
  const neg = (bits >> 63n) === 1n;
  const e = Number((bits >> 52n) & 0x7ffn);
  const frac = bits & ((1n << 52n) - 1n);
  const m = e === 0 ? frac : (frac | (1n << 52n));
  const ex = e === 0 ? -1074 : e - 1075;
  const scaled = m * 10n ** BigInt(k);
  let q;
  if (ex >= 0) q = scaled << BigInt(ex);
  else {
    const den = 1n << BigInt(-ex);
    q = scaled / den;
    const twice = (scaled % den) * 2n;
    if (twice > den || (twice === den && (q & 1n) === 1n)) q += 1n;
  }
  let s = q.toString().padStart(k + 1, '0');
  if (k > 0) s = s.slice(0, s.length - k) + '.' + s.slice(s.length - k);
  return neg ? '-' + s : s;
}

// ── floatToSignificant (≡ medaka_rt.c mdk_float_to_significant) ──────────────
// C's `%.*g`.  Like fmtFixed, the double is split into an integer mantissa and a power
// of two and rounded in BigInt with exact ties going to the EVEN digit, so the digits
// are those of the exact binary value.  The decimal exponent X of the rounded value
// picks fixed notation (-4 <= X < p) or exponent notation (a sign and two digits at
// least), and trailing zeros go with the point.
export function fmtSignificant(digits, d) {
  const p = Math.min(Math.max(digits, 1), 100);
  if (Number.isNaN(d)) return 'nan';
  if (d === Infinity) return 'inf';
  if (d === -Infinity) return '-inf';
  f64Scratch.setFloat64(0, d);
  const bits = f64Scratch.getBigUint64(0);
  const neg = (bits >> 63n) === 1n;
  const e = Number((bits >> 52n) & 0x7ffn);
  const frac = bits & ((1n << 52n) - 1n);
  const m = e === 0 ? frac : (frac | (1n << 52n));
  const ex = e === 0 ? -1074 : e - 1075;
  if (m === 0n) return neg ? '-0' : '0';
  // |d| / 10^k as the fraction num/den.
  const ratio = (k) => {
    let num = m, den = 1n;
    if (ex >= 0) num <<= BigInt(ex); else den <<= BigInt(-ex);
    if (k >= 0) den *= 10n ** BigInt(k); else num *= 10n ** BigInt(-k);
    return [num, den];
  };
  // X = floor(log10 |d|), exact: start from the estimate and correct it.
  let x = Math.floor(Math.log10(Math.abs(d)));
  for (;;) {
    const [n0, d0] = ratio(x);
    if (n0 < d0) { x -= 1; continue; }
    const [n1, d1] = ratio(x + 1);
    if (n1 >= d1) { x += 1; continue; }
    break;
  }
  // q = round-half-even(|d| / 10^(x - p + 1)): p digits, or 10^p after a carry.
  const [num, den] = ratio(x - p + 1);
  let q = num / den;
  const twice = (num % den) * 2n;
  if (twice > den || (twice === den && (q & 1n) === 1n)) q += 1n;
  if (q === 10n ** BigInt(p)) { q = 10n ** BigInt(p - 1); x += 1; }
  const s = q.toString();
  let out;
  if (x < -4 || x >= p) {
    const t = s.replace(/0+$/, '');
    const mant = t.length > 1 ? t[0] + '.' + t.slice(1) : t;
    out = mant + 'e' + (x < 0 ? '-' : '+') + Math.abs(x).toString().padStart(2, '0');
  } else if (x >= 0) {
    const f = s.slice(x + 1).replace(/0+$/, '');
    out = s.slice(0, x + 1) + (f.length > 0 ? '.' + f : '');
  } else {
    out = '0.' + '0'.repeat(-x - 1) + s.replace(/0+$/, '');
  }
  return neg ? '-' + out : out;
}

// ── string -> float (WH2: ≡ medaka_rt.c mdk_string_to_float) ─────────────────
// The C runtime is the oracle for stringToFloat (WH2): medaka_rt.c
// mdk_string_to_float is `strtod` + an endptr FULL-CONSUMPTION check + an empty-string
// reject. JS Number() is NOT strtod: Number("") === 0, Number("1.5 ") trims,
// Number("nan"/"inf") is NaN, and Number rejects C99 hex floats ("0x1p3" -> NaN).
// strtod skips LEADING whitespace only, accepts inf/infinity and nan/nan(chars)
// case-insensitively, and accepts hex floats. Because native requires full
// consumption, longest-match is unnecessary — the whole post-whitespace string must
// match the grammar, or the endptr check would reject it anyway.
// Returns { ok, value }; ok === 0 means None. The native C oracle's frontier cases are
// test/llvm_fixtures/str_to_float_frontier.mdk.
export function mdkStrToFloat(s) {
  if (s.length === 0) return { ok: 0, value: 0 };   // medaka_rt.c: bl == 0 -> None
  const b = s.replace(/^[ \t\n\v\f\r]+/, '');       // strtod skips leading isspace
  let m;
  if ((m = /^([+-]?)(?:inf|infinity)$/i.exec(b)))
    return { ok: 1, value: m[1] === '-' ? -Infinity : Infinity };
  if ((m = /^([+-]?)nan(?:\([0-9A-Za-z_]*\))?$/i.exec(b)))
    // strtod propagates the SIGN onto the NaN, and the sign bit is OBSERVABLE
    // through floatToBytes64 (native "-nan" -> byte0 0xff, not 0x7f). JS unary
    // minus is an IEEE negate, so it sets the bit; the f64 crosses the import
    // boundary uncanonicalised.
    return { ok: 1, value: m[1] === '-' ? -NaN : NaN };
  if ((m = /^([+-]?)0[xX](?:([0-9A-Fa-f]+)(?:\.([0-9A-Fa-f]*))?|\.([0-9A-Fa-f]+))(?:[pP]([+-]?[0-9]+))?$/.exec(b))) {
    const ip = m[2] !== undefined ? m[2] : '';
    const fp = m[2] !== undefined ? (m[3] || '') : m[4];
    const v = mdkHexFloat(ip, fp, m[5] ? parseInt(m[5], 10) : 0);
    return { ok: 1, value: m[1] === '-' ? -v : v };
  }
  if (/^[+-]?(?:[0-9]+(?:\.[0-9]*)?|\.[0-9]+)(?:[eE][+-]?[0-9]+)?$/.test(b))
    return { ok: 1, value: Number(b) };             // decimal: Number() is correctly rounded
  return { ok: 0, value: 0 };
}
// C99 hex float -> double, correctly rounded like strtod. The value is M * 2^e for an
// exact BigInt M, so rendering it as an EXACT decimal string (2^-k = 5^k / 10^k) and
// handing that to Number() gets round-to-nearest-even for free.
function mdkHexFloat(ip, fp, pexp) {
  const M = BigInt('0x' + (ip + fp || '0'));
  if (M === 0n) return 0;
  const e = pexp - 4 * fp.length, bits = M.toString(2).length;
  if (bits + e > 1100) return Infinity;             // clamp keeps the BigInt bounded
  if (bits + e < -1100) return 0;
  if (e >= 0) return Number((M << BigInt(e)).toString());
  const k = -e, num = (M * 5n ** BigInt(k)).toString().padStart(k + 1, '0');
  return Number(num.slice(0, num.length - k) + '.' + num.slice(num.length - k));
}

const enc = (s) => new TextEncoder().encode(s);
// `ignoreBOM` keeps a leading U+FEFF: without it the decoder drops one, and a name, a
// grant element or a URL that begins with it would be another name here than the one
// the program's row and the native runtime read.
const utf8 = new TextDecoder('utf-8', { ignoreBOM: true });
const dec = (a) => utf8.decode(a instanceof Uint8Array ? a : new Uint8Array(a));
// A byte string holds one char per byte (Node's `latin1`), so `===`, `startsWith` and
// `length` on two of them compare and count bytes, as strcmp, strncmp and strlen do.
const byteString = (bytes) => { let s = ''; for (const b of bytes) s += String.fromCharCode(b); return s; };
const byteStringBytes = (s) => Uint8Array.from(s, (c) => c.charCodeAt(0));

// ── vfs ──────────────────────────────────────────────────────────────────────
// The file source behind the `fs` slice: readFile(path) -> bytes (throws an Error
// whose `code`, or the token its message begins with, names the failure), exists(path) -> bool, writeFile(path, bytes),
// and for confinement realpath(path) -> the canonical path (throws when it has none),
// lexists(path) -> whether an entry is present, a dangling symlink included,
// lstatKind(path) -> 'link' | 'dir' | 'other' for the entry itself, and
// readlinkBytes(path) -> the text a link holds; the last two throw an Error whose
// `code` is the errno name.  Those four take and return byte strings (one char per
// byte, Node's `latin1`), since confinement compares paths as bytes and a name need
// not be UTF-8; every other primitive takes the guest's path as text.
// Four more primitives serve the directory and metadata externs: stat(path) -> { size,
// isDir, isFile, mtime (seconds), mode (permission bits) } (follows links, throws when
// the path is absent), readdir(path) -> the entry names (throws on a missing path or a
// non-directory) and rename(src, dst).  writeFile(path, bytes, mode?) sets the file's
// permission bits to `mode` when one is given.
// An in-memory vfs, with the path model of docs/spec/WASM-SEMANTICS.md §3: the root
// is also the working directory, so `a` and `/a` name one entry and `.` and `/` name
// the root; the empty path names nothing (ENOENT, as open(2) answers); `.` and empty
// components are dropped, `..` steps up (never above the root), and every component
// a `/` follows must be an existing directory.  The root always exists; another directory exists
// when a constructor entry lies under it, since nothing a program calls creates one.
// A missing path, or a write into a missing directory, is an Err naming the path,
// never empty contents; the errors begin with an errno name, as Node's do.
export class MemoryVfs {
  constructor(entries) {
    this.files = new Map();
    this.dirs = new Set(['']);
    // Permission bits and modification time (seconds), by key. Files default to
    // 0o644 and directories to 0o755. Private entries store their restricted mode.
    this.modes = new Map();
    this.mtimes = new Map();
    for (const [p, bytes] of entries || []) {
      const parts = MemoryVfs.split(p);
      for (let i = 1; i < parts.length; i++) this.dirs.add(parts.slice(0, i).join('/'));
      this.files.set(parts.join('/'), bytes);
    }
  }
  // The components of a path with `.` and empty ones dropped and `..` applied lexically.
  static split(p) {
    const out = [];
    for (const s of p.split('/'))
      if (s === '..') out.pop();
      else if (s !== '' && s !== '.') out.push(s);
    return out;
  }
  // The key of `p`, or the errno of the first component that is too long, or that a `/`
  // follows and is not a directory.
  resolve(p) {
    if (p === '') return { error: 'ENOENT: no such file or directory' };
    if (enc(p).length >= PATH_MAX) return { error: 'ENAMETOOLONG: name too long' };
    const parts = p.split('/');
    const out = [];
    for (let i = 0; i < parts.length; i++) {
      const s = parts[i];
      if (s === '' || s === '.') continue;
      if (s === '..') { out.pop(); continue; }
      if (enc(s).length > NAME_MAX) return { error: 'ENAMETOOLONG: name too long' };
      out.push(s);
      if (i < parts.length - 1) {
        const k = out.join('/');
        if (!this.dirs.has(k))
          return { error: this.files.has(k) ? 'ENOTDIR: not a directory' : 'ENOENT: no such file or directory' };
      }
    }
    return { key: out.join('/') };
  }
  readFile(p) {
    const { key, error } = this.resolve(p);
    if (error) throw new Error(`${error}, open '${p}'`);
    if (this.dirs.has(key)) throw new Error('EISDIR: illegal operation on a directory, read');
    if (!this.files.has(key)) throw new Error(`ENOENT: no such file or directory, open '${p}'`);
    return this.files.get(key);
  }
  exists(p) {
    const { key, error } = this.resolve(p);
    return !error && (this.dirs.has(key) || this.files.has(key));
  }
  // The canonical absolute form of an existing path, the root being `/`; it has no
  // symbolic links, so an entry is present exactly when it exists.  Both take a byte
  // string; every name here is guest text, so the bytes are well-formed UTF-8.
  realpath(b) {
    const p = dec(byteStringBytes(b));
    const { key, error } = this.resolve(p);
    if (error || !(this.dirs.has(key) || this.files.has(key)))
      throw new Error(`${error ?? 'ENOENT: no such file or directory'}, realpath '${p}'`);
    return byteString(enc('/' + key));
  }
  lexists(b) { return this.exists(dec(byteStringBytes(b))); }
  lstatKind(b) {
    const p = dec(byteStringBytes(b));
    const { key, error } = this.resolve(p);
    if (!error && this.dirs.has(key)) return 'dir';
    if (!error && this.files.has(key)) return 'other';
    const code = error && error.startsWith('ENOTDIR') ? 'ENOTDIR' : 'ENOENT';
    throw Object.assign(new Error(`${code}: lstat '${p}'`), { code });
  }
  // Nothing here is a link.
  readlinkBytes(b) {
    this.lstatKind(b);
    throw Object.assign(new Error('EINVAL: invalid argument, readlink'), { code: 'EINVAL' });
  }
  writeFile(p, bytes, mode) {
    const { key, error } = this.resolve(p);
    if (error) throw new Error(`${error}, open '${p}'`);
    if (this.dirs.has(key)) throw new Error(`EISDIR: illegal operation on a directory, open '${p}'`);
    this.files.set(key, bytes);
    if (mode !== undefined) this.modes.set(key, mode & 0o7777);
    this.mtimes.set(key, Date.now() / 1000);
  }
  // appendFile: the bytes go to the end of the file, which is created (at the default
  // mode) when absent; an existing file keeps its mode.
  appendFile(p, bytes) {
    const { key, error } = this.resolve(p);
    if (error) throw new Error(`${error}, open '${p}'`);
    if (this.dirs.has(key)) throw new Error(`EISDIR: illegal operation on a directory, open '${p}'`);
    const old = this.files.get(key) || new Uint8Array(0);
    const out = new Uint8Array(old.length + bytes.length);
    out.set(old, 0);
    out.set(bytes, old.length);
    this.files.set(key, out);
    this.mtimes.set(key, Date.now() / 1000);
  }
  stat(p) {
    const { key, error } = this.resolve(p);
    const isDir = !error && this.dirs.has(key);
    if (error || !(isDir || this.files.has(key)))
      throw new Error(`${error ?? 'ENOENT: no such file or directory'}, stat '${p}'`);
    if (isDir) return { size: 0, isDir: true, isFile: false, mtime: this.mtimes.get(key) ?? 0, mode: this.modes.get(key) ?? 0o755 };
    return {
      size: this.files.get(key).length, isDir: false, isFile: true,
      mtime: this.mtimes.get(key) || 0, mode: this.modes.has(key) ? this.modes.get(key) : 0o644,
    };
  }
  readdir(p) {
    const { key, error } = this.resolve(p);
    if (error) throw new Error(`${error}, scandir '${p}'`);
    if (!this.dirs.has(key)) {
      if (this.files.has(key)) throw new Error(`ENOTDIR: not a directory, scandir '${p}'`);
      throw new Error(`ENOENT: no such file or directory, scandir '${p}'`);
    }
    const prefix = key === '' ? '' : key + '/';
    const names = new Set();
    for (const k of [...this.files.keys(), ...this.dirs])
      if (k !== '' && k.startsWith(prefix) && k.length > prefix.length) names.add(k.slice(prefix.length).split('/')[0]);
    return [...names];
  }
  // rename(2) over files and directories: a file replaces a file, a directory moves
  // with everything under it and replaces only an empty directory.
  rename(a, b) {
    const src = this.resolve(a), dst = this.resolve(b);
    const fail = (e) => { throw new Error(`${e}, rename '${a}' -> '${b}'`); };
    if (src.error) fail(src.error);
    if (dst.error) fail(dst.error);
    const sk = src.key, dk = dst.key;
    const srcDir = this.dirs.has(sk);
    if (!srcDir && !this.files.has(sk)) fail('ENOENT: no such file or directory');
    if (sk === dk) return;
    if (srcDir && (dk === '' || dk.startsWith(sk + '/'))) fail('EINVAL: invalid argument');
    if (sk === '') fail('EBUSY: resource busy or locked');
    if (!srcDir && this.dirs.has(dk)) fail('EISDIR: illegal operation on a directory');
    if (srcDir && this.files.has(dk)) fail('ENOTDIR: not a directory');
    if (srcDir && this.dirs.has(dk) && this.readdir(dk).length > 0) fail('ENOTEMPTY: directory not empty');
    this.modes.delete(dk);
    this.mtimes.delete(dk);
    const move = (k) => dk + k.slice(sk.length);
    for (const [k, bytes] of [...this.files])
      if (k === sk || k.startsWith(sk + '/')) {
        this.files.delete(k); this.files.set(move(k), bytes);
        for (const m of [this.modes, this.mtimes])
          if (m.has(k)) { m.set(move(k), m.get(k)); m.delete(k); }
      }
    if (srcDir)
      for (const k of [...this.dirs])
        if (k === sk || k.startsWith(sk + '/')) {
          this.dirs.delete(k); this.dirs.add(move(k));
          for (const m of [this.modes, this.mtimes])
            if (m.has(k)) { m.set(move(k), m.get(k)); m.delete(k); }
        }
  }
  // unlink(2): removes a file; a directory is EISDIR, a missing path ENOENT.
  unlink(p) {
    const { key, error } = this.resolve(p);
    if (error) throw new Error(`${error}, unlink '${p}'`);
    if (this.dirs.has(key)) throw new Error(`EISDIR: illegal operation on a directory, unlink '${p}'`);
    if (!this.files.has(key)) throw new Error(`ENOENT: no such file or directory, unlink '${p}'`);
    this.files.delete(key);
    this.modes.delete(key);
    this.mtimes.delete(key);
  }
  // lstat(2) for the link bit: there are no links here, so an entry that exists is not one.
  isSymlink(p) {
    const { key, error } = this.resolve(p);
    if (error || !(this.dirs.has(key) || this.files.has(key)))
      throw new Error(`${error ?? 'ENOENT: no such file or directory'}, lstat '${p}'`);
    return false;
  }
  // readlink(2): nothing here is a link, so an existing entry is EINVAL, as for any
  // entry that is not one, and an absent one is ENOENT.
  readlink(p) {
    const { key, error } = this.resolve(p);
    if (error || !(this.dirs.has(key) || this.files.has(key)))
      throw new Error(`${error ?? 'ENOENT: no such file or directory'}, readlink '${p}'`);
    throw new Error(`EINVAL: invalid argument, readlink '${p}'`);
  }
  // symlink(2): this file system holds no links, so the call is refused, as a file
  // system that cannot hold one refuses it; the usual answers for the path come first.
  symlink(target, p) {
    const { key, error } = this.resolve(p);
    if (error) throw new Error(`${error}, symlink '${target}' -> '${p}'`);
    if (this.dirs.has(key) || this.files.has(key))
      throw new Error(`EEXIST: file already exists, symlink '${target}' -> '${p}'`);
    throw new Error(`EPERM: operation not permitted, symlink '${target}' -> '${p}'`);
  }
  // utimensat(2): the modification time, in seconds with their fraction, of an
  // existing file or directory.
  utimes(p, seconds) {
    const { key, error } = this.resolve(p);
    if (error || !(this.dirs.has(key) || this.files.has(key)))
      throw new Error(`${error ?? 'ENOENT: no such file or directory'}, utime '${p}'`);
    this.mtimes.set(key, seconds);
  }
  // chmod(2): the permission bits of an existing file or directory.
  chmod(p, mode) {
    const { key, error } = this.resolve(p);
    if (error || !(this.dirs.has(key) || this.files.has(key)))
      throw new Error(`${error ?? 'ENOENT: no such file or directory'}, chmod '${p}'`);
    this.modes.set(key, mode & 0o7777);
  }
  // mkdtemp(3): a new directory at mode 0o700 named `prefix` and six random characters
  // under `base`, which is created, with its parents, when absent; the path is absolute.
  mkdtemp(base, prefix) {
    const parts = MemoryVfs.split(base);
    for (let i = 1; i <= parts.length; i++) this.dirs.add(parts.slice(0, i).join('/'));
    const chars = 'abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789';
    for (;;) {
      let tail = '';
      for (let i = 0; i < 6; i++) tail += chars[Math.floor(Math.random() * chars.length)];
      const key = [...parts, prefix + tail].join('/');
      if (this.dirs.has(key) || this.files.has(key)) continue;
      this.dirs.add(key);
      this.modes.set(key, 0o700);
      this.mtimes.set(key, Date.now() / 1000);
      return '/' + key;
    }
  }
  // fsync(2) on a file or a directory: nothing to flush in memory, so only the path's
  // existence is answered.
  fsync(p) {
    const { key, error } = this.resolve(p);
    if (error) throw new Error(`${error}, fsync '${p}'`);
    if (!(this.dirs.has(key) || this.files.has(key))) throw new Error(`ENOENT: no such file or directory, fsync '${p}'`);
  }
  // mkdir(2) at mode 0o755: the parent must be a directory, and an existing entry of
  // either kind is EEXIST.
  mkdir(p) {
    const { key, error } = this.resolve(p);
    if (error) throw new Error(`${error}, mkdir '${p}'`);
    if (this.dirs.has(key) || this.files.has(key)) throw new Error(`EEXIST: file already exists, mkdir '${p}'`);
    this.dirs.add(key);
  }
  // Create a private entry only if the complete path is absent.
  createPrivateEntry(p, directory) {
    const { key, error } = this.resolve(p);
    if (error) throw new Error(`${error}, create '${p}'`);
    if (this.dirs.has(key) || this.files.has(key)) return false;
    if (directory) this.dirs.add(key);
    else this.files.set(key, new Uint8Array(0));
    this.modes.set(key, directory ? 0o700 : 0o600);
    this.mtimes.set(key, Date.now() / 1000);
    return true;
  }
  // rmdir(2): removes an empty directory; a file is ENOTDIR, the root EBUSY.
  rmdir(p) {
    const { key, error } = this.resolve(p);
    if (error) throw new Error(`${error}, rmdir '${p}'`);
    if (this.files.has(key)) throw new Error(`ENOTDIR: not a directory, rmdir '${p}'`);
    if (!this.dirs.has(key)) throw new Error(`ENOENT: no such file or directory, rmdir '${p}'`);
    if (key === '') throw new Error(`EBUSY: resource busy or locked, rmdir '${p}'`);
    if (this.readdir(key).length > 0) throw new Error(`ENOTEMPTY: directory not empty, rmdir '${p}'`);
    this.dirs.delete(key);
    this.modes.delete(key);
    this.mtimes.delete(key);
  }
}

// ── confinement (EFFECTS-SEMANTICS §7) ──────────────────────────────────────
// The port of runtime/medaka_rt.c's mdk_judge and what it calls
// (docs/design/HOST-AUTHORITY-DESIGN.md section 14): a path is judged against an
// element by its text, then walked beneath the element's directory one name at a
// time.  This host holds no descriptor, so it only judges, and the call is then made
// by name: a "place" is the canonical directory the walk started in with the names
// walked, joined by `/`.  A path under /dev or /proc is judged by its canonical form
// instead (mdk_confine_canonical: mdk_canon_path, mdk_confine), over the vfs's
// `realpath` (mdk_realpath: throws when a path does not resolve, or its canonical
// name reaches another file) and `lexists` (lstat(2) succeeds).  Every path here is a
// byte string, so two names that are not UTF-8 stay as distinct as their bytes, and
// lengths count bytes against Linux's PATH_MAX, as the C buffers do.
const PATH_MAX = 4096;
// The bytes of one component, on Linux's file systems.
const NAME_MAX = 255;
// MDK_WALK_LINKS and MDK_WALK_DEPTH.
const WALK_LINKS = 40;
const WALK_DEPTH = 128;

// The components of `p`, split on `/`, with empty and `.` components dropped.
const pathComponents = (p) => p.split('/').filter((c) => c !== '' && c !== '.');

// `/` or `.` followed by comps[0..k), joined by `/`; null past PATH_MAX.
function pathJoin(absolute, comps, k) {
  let out = absolute ? '/' : '.';
  for (let i = 0; i < k; i++) {
    if (out.length + 1 + comps[i].length >= PATH_MAX) return null;
    out += (absolute && out === '/' ? '' : '/') + comps[i];
  }
  return out;
}

// `dir` (canonical) followed by `/name`; null past PATH_MAX.
function pathAppend(dir, name) {
  const root = dir === '/';
  if (dir.length + (root ? 0 : 1) + name.length >= PATH_MAX) return null;
  return dir + (root ? '' : '/') + name;
}

function tryRealpath(vfs, p) {
  try { return vfs.realpath(p); } catch (e) { return null; }
}

// The canonical form of `p`, or null when it has none: the realpath of the longest
// prefix that resolves, followed by the remaining components, which may not include
// `..` and whose first must be absent (an entry present that does not resolve is a
// dangling or looping symlink, or a file no name here reaches).  In entry mode the last component is appended to
// its directory's canonical form unresolved, when the text ends in a name: after a
// trailing `/` or `.` the system resolves the name before it, links included.
export function canonPath(vfs, p, entry) {
  if (p === '' || p.length >= PATH_MAX) return null;
  const absolute = p[0] === '/';
  const comps = pathComponents(p);
  const n = comps.length;
  const leaf = p.slice(p.lastIndexOf('/') + 1);
  const namesEntry = leaf !== '' && leaf !== '.';
  if (entry && namesEntry && n > 0 && comps[n - 1] !== '..') {
    const probe = pathJoin(absolute, comps, n - 1);
    const dir = probe === null ? null : canonPath(vfs, probe, false);
    return dir === null ? null : pathAppend(dir, comps[n - 1]);
  }
  let k = n;
  let out = null;
  for (; k >= 0; k--) {
    const probe = pathJoin(absolute, comps, k);
    if (probe === null) return null;
    out = tryRealpath(vfs, probe);
    if (out !== null) break;
    if (vfs.lexists(probe)) return null;
  }
  if (k < 0) return null;
  if (k === n) return out;
  for (let i = k; i < n; i++) if (comps[i] === '..') return null;
  const first = pathAppend(out, comps[k]);
  if (first === null || vfs.lexists(first)) return null;
  for (let i = k; i < n; i++) {
    out = pathAppend(out, comps[i]);
    if (out === null) return null;
  }
  return out;
}

// The kind, `text` and `stem` of an element, with nothing read (mdk_element_parse).
// `kind` is 0 for `*` alone, 1 for a pattern `<dir>/<stem>*` and 2 for an exact
// element; `text` is a pattern's directory or an exact element, empty when it is too
// long to be a path.
function parseElement(elem) {
  if (elem.length >= PATH_MAX) return { kind: 2, text: '', stem: '' };
  if (!elem.endsWith('*')) return { kind: 2, text: elem, stem: '' };
  const e = elem.slice(0, -1);
  if (e === '') return { kind: 0, text: '', stem: '' };
  const slash = e.lastIndexOf('/');
  const stem = e.slice(slash + 1);
  // No name begins with a stem longer than a name can be.
  if (stem.length > NAME_MAX) return { kind: 2, text: '', stem: '' };
  return { kind: 1, text: slash < 0 ? '.' : slash === 0 ? '/' : e.slice(0, slash), stem };
}

// The working directory's canonical path, or null where it has none or is too long.
function workingDirectory(vfs) {
  const cwd = tryRealpath(vfs, '.');
  return cwd === null || cwd.length >= PATH_MAX ? null : cwd;
}

// `p` as an absolute path by its text alone (mdk_path_text): over `cwd` when
// relative, with `.` and empty names dropped.  A `..` removes the name before it only
// while that name is one of `cwd`'s own, and at the root it is dropped; any other
// `..` stays.  Null when the result does not fit PATH_MAX; what is written can be of
// any length.
function pathText(cwd, p) {
  const base = p.startsWith('/') ? '' : cwd;
  const names = [];
  let own = 0;
  for (const [text, fromCwd] of [[base, true], [p, false]]) {
    for (const name of text.split('/')) {
      if (name === '') continue;
      if (name === '..' && names.length <= own) {
        names.pop();
        own = names.length;
      } else if (name !== '.') {
        names.push(name);
        if (fromCwd) own = names.length;
      }
    }
  }
  let length = 0;
  for (const name of names) {
    if (length + name.length + 2 > PATH_MAX) return null;
    length += name.length + 1;
  }
  return '/' + names.join('/');
}

// What follows the directory `root` in `text`, both from pathText; null when `text`
// is neither `root` nor beneath it (mdk_text_beneath).
function textBeneath(text, root) {
  if (root.length === 1) return text.slice(1);
  if (!text.startsWith(root)) return null;
  if (text.length === root.length) return '';
  return text[root.length] === '/' ? text.slice(root.length + 1) : null;
}

// Whether the path, as written, ends in `/` or in the name `.`
// (mdk_text_names_directory).
const textNamesDirectory = (p) => p.endsWith('/') || p === '.' || p.endsWith('/.');

// Whether the absolute text `t` lies under /proc, or is one of the names /dev has
// for the process's own descriptors (mdk_text_special).
const textSpecial = (t) => /^\/(proc|dev\/(fd|stdin|stdout|stderr))(\/|$)/.test(t);

// One grant element as the file system reads it, its links followed
// (mdk_element_resolve, and the further fields mdk_fix_elements keeps).  A pattern's
// `followed` is the text an admitted path begins with, the canonical `<dir>` followed
// by `/<stem>`, and `named` is `<dir>` itself when the stem is empty, which the
// pattern also admits.  An exact element's `followed` is its canonical form and
// `named` that form taken as an entry's, resolved only when `entry` asks for it.
// `written` is the element's text made absolute over `cwd`, and `dir` a pattern's
// canonical directory.  A part that does not resolve is null.
function resolveElement(vfs, elem, entry, cwd) {
  const { kind, text, stem } = parseElement(elem);
  const form = { kind, stem, followed: null, named: null, written: null, dir: null, pointed: null };
  if (kind === 0) return form;
  if (text !== '' && (cwd !== null || text.startsWith('/'))) form.written = pathText(cwd, text);
  if (elem.length >= PATH_MAX) return form;
  if (kind === 1) {
    const dir = canonPath(vfs, text, false);
    if (dir === null) {
      form.pointed = pointedPlace(vfs, text, false);
      return form;
    }
    form.dir = dir;
    if (stem === '') form.named = dir;
    form.followed = pathAppend(dir, stem);
    return form;
  }
  form.followed = canonPath(vfs, text, false);
  if (entry) form.named = canonPath(vfs, text, true);
  if (form.followed === null) form.pointed = pointedPlace(vfs, text, false);
  return form;
}

// Where a path that goes through a link with no target points (mdk_pointed_place):
// the canonical form of the place it names once each such link's target stands in the
// link's place.  The links are read one at a time, each target taken from its link's
// directory.  With `entry` the last name is not followed.  null when the path leads to
// a file, when no link is on its way to nothing, and when it leads to nothing for
// another reason than an absent name.
function pointedPlace(vfs, p, entry) {
  if (p === '' || p.length >= PATH_MAX) return null;
  if (entry) {
    const slash = p.lastIndexOf('/');
    const last = p.slice(slash + 1);
    if (last === '' || last === '.' || last === '..') return null;
    const dir = pointedPlace(vfs, slash < 0 ? '.' : slash === 0 ? '/' : p.slice(0, slash), false);
    return dir === null ? null : pathAppend(dir, last);
  }
  let at = p;
  for (let links = 0; links <= WALK_LINKS; links++) {
    const absolute = at.startsWith('/');
    const comps = pathComponents(at);
    // The first name that leads to nothing.
    let k = 1;
    for (; k <= comps.length; k++) {
      const probe = pathJoin(absolute, comps, k);
      if (probe === null) return null;
      if (tryRealpath(vfs, probe) === null) break;
    }
    if (k > comps.length) return null;
    const lost = pathJoin(absolute, comps, k);
    const { kind, code } = lookUp(vfs, lost);
    if (code) return links > 0 && code === 'ENOENT' ? canonPath(vfs, at, false) : null;
    if (kind !== 'link') return null;
    let target;
    try { target = vfs.readlinkBytes(lost); } catch { return null; }
    if (target === '') return null;
    const dir = target.startsWith('/') ? '' : `${pathJoin(absolute, comps, k - 1)}/`;
    at = [dir + target, ...comps.slice(k)].join('/');
    if (at.length >= PATH_MAX) return null;
  }
  return null;
}

// Whether a resolved element admits the canonical path `canon`.  With `entry`,
// `canon` was taken as an entry's, and an exact element also admits the entry it names.
function formAdmits(form, canon, entry, reads = false) {
  if (form.kind === 0) return true;
  // A read under a bound is admitted at the place an element that led to nothing
  // through a link pointed at when it was fixed (mdk_file_bound_admits).
  if (form.kind === 1) {
    if (reads && form.pointed !== null
      && textBeneath(canon, form.pointed)?.startsWith(form.stem)) return true;
    return (form.named !== null && canon === form.named)
      || (form.followed !== null && canon.startsWith(form.followed));
  }
  return (form.followed !== null && form.followed === canon)
    || (entry && form.named !== null && form.named === canon)
    || (reads && !entry && form.pointed !== null && form.pointed === canon);
}

// The forms of every element of `grant`, taken now.
const resolveGrant = (vfs, grant, entry) => {
  const cwd = workingDirectory(vfs);
  return grant.map((g) => resolveElement(vfs, byteString(enc(g)), entry, cwd));
};

// The refusal text for `path` under the elements of `grant` (mdk_refusal):
// `resolved` is false for a path that has no real one.
const fileRefusal = (path, grant, resolved) => (resolved
  ? `${path} is outside the granted authority [${quotedElements(grant)}]`
  : `${path} cannot be resolved to a real path, so the granted authority [${quotedElements(grant)}] cannot admit it`);

// null when `forms`, the resolved elements of `grant`, admit `path` by its canonical
// form, else the refusal text.  `path` and the grant are the guest's text, which is
// UTF-8, so its byte strings are exactly the bytes native compares.  A refusal
// names `shown`: the call's own path, of which `path` can be a part.
function confineForms(vfs, path, grant, forms, entry, shown = path, reads = false) {
  const canon = canonPath(vfs, byteString(enc(path)), entry);
  if (canon !== null && forms.some((f) => formAdmits(f, canon, entry, reads))) return null;
  return fileRefusal(shown, grant, true);
}

// ── the walk ────────────────────────────────────────────────────────────────
// A step answers { walk: 'OK', dir, name } (the place: `name` in `dir`, or `dir`
// itself when `name` is empty), { walk: 'OUTSIDE' } (a refusal by the path's text
// or by what lies in the element), { walk: 'STRAYED' } (one by where the element's own
// links led when it was fixed or lead now),
// { walk: 'DANGLING' } (the path ends at a link, inside, whose target is absent),
// { walk: 'CANONICAL' } or { walk: 'FAILED', code }.
const OUTSIDE = { walk: 'OUTSIDE' };
const DANGLING = { walk: 'DANGLING' };
const STRAYED = { walk: 'STRAYED' };
const CANONICAL = { walk: 'CANONICAL' };
const failedWalk = (code) => ({ walk: 'FAILED', code });
const placeAt = (dir, name) => ({ walk: 'OK', dir, name });
const joinName = (dir, name) => (dir === '/' ? '/' + name : `${dir}/${name}`);
const placeText = ({ dir, name }) => (name === '' ? dir : joinName(dir, name));

// The entry at `p`, not followed: { kind } or { code }.
function lookUp(vfs, p) {
  try { return { kind: vfs.lstatKind(p) }; } catch (e) { return { code: errnoCode(e && e.code) || 'EIO' }; }
}

// Whether every name on the absolute path `canon` is a directory that is no link
// (mdk_open_plain_dir).
function openPlainDir(vfs, canon) {
  if (!canon.startsWith('/')) return failedWalk('EINVAL');
  let at = '/';
  for (const name of canon.split('/')) {
    if (name === '' || name === '.') continue;
    if (name === '..') return failedWalk('EINVAL');
    if (name.length > NAME_MAX) return failedWalk('ENAMETOOLONG');
    at = joinName(at, name);
    const { kind, code } = lookUp(vfs, at);
    if (code) return failedWalk(code);
    if (kind === 'link') return STRAYED;
    if (kind !== 'dir') return failedWalk('ENOTDIR');
  }
  return placeAt(at, '');
}

// Walks `rest`, a relative path, beneath the directory `root` (mdk_walk_beneath).
function walkBeneath(vfs, root, rest, entry) {
  if (rest.length >= PATH_MAX) return failedWalk('ENAMETOOLONG');
  const stack = [root];
  let pending = rest, at = 0, links = 0, tailFromLink = false, asDir = false;
  for (;;) {
    while (pending[at] === '/') at++;
    if (at >= pending.length) break;
    let end = pending.indexOf('/', at);
    if (end < 0) end = pending.length;
    // A name is the last when only `/` and `.` follow it.
    let after = end;
    while (pending[after] === '/' || (pending[after] === '.' && after > end
      && (after + 1 === pending.length || pending[after + 1] === '/'))) after++;
    const last = after >= pending.length;
    const name = pending.slice(at, end);
    if (name.length > NAME_MAX) return failedWalk('ENAMETOOLONG');
    at = end < pending.length ? end + 1 : end;
    if (name === '.') continue;
    if (name === '..') {
      if (stack.length === 1) return STRAYED;
      stack.pop();
      continue;
    }
    const dir = stack[stack.length - 1];
    if (last && entry && !asDir) return placeAt(dir, name);
    const here = joinName(dir, name);
    const { kind, code } = lookUp(vfs, here);
    if (code) {
      if (code !== 'ENOENT' || !last) return failedWalk(code);
      return tailFromLink ? DANGLING : placeAt(dir, name);
    }
    if (kind === 'link') {
      if (++links > WALK_LINKS) return failedWalk('ELOOP');
      let target;
      try {
        target = vfs.readlinkBytes(here);
      } catch (e) {
        const why = errnoCode(e && e.code) || 'EIO';
        return failedWalk(why === 'EINVAL' ? 'EAGAIN' : why);
      }
      if (target === '') return failedWalk('ENOENT');
      if (target.startsWith('/')) return STRAYED;
      if (last && textNamesDirectory(target)) asDir = true;
      const left = pending.slice(at);
      if (target.length + 1 + left.length >= PATH_MAX + 1) return failedWalk('ENAMETOOLONG');
      // The target takes the link's place, before what is left of the path.
      pending = `${target}/${left}`;
      at = 0;
      if (last) tailFromLink = true;
      continue;
    }
    if (last) return placeAt(dir, name);
    if (kind !== 'dir') return failedWalk('ENOTDIR');
    if (stack.length >= WALK_DEPTH) return failedWalk('ENAMETOOLONG');
    stack.push(here);
  }
  return placeAt(stack[stack.length - 1], '');
}

// Whether the path `written`, its links followed, is the file at `canon`
// (mdk_leads_to).
const leadsTo = (vfs, written, canon) => tryRealpath(vfs, written) === canon;

// The place the absolute path `canon` names (mdk_place_named).
function placeNamed(vfs, canon) {
  const slash = canon.lastIndexOf('/');
  const name = canon.slice(slash + 1);
  if (name.length > NAME_MAX) return failedWalk('ENAMETOOLONG');
  const held = openPlainDir(vfs, slash === 0 ? '/' : canon.slice(0, slash));
  return held.walk === 'OK' ? placeAt(held.dir, name) : held;
}

// Where `text` is under the exact element `e` (mdk_exact_place).  An element that
// led to nothing through a link with no target is for a read (`reads`) at the place it
// pointed at, and has no place for a write.  One that led to nothing for another reason
// (a link to itself, a link through a file) has none for any call.
function exactPlace(vfs, e, text, entry, reads) {
  const byWritten = e.written !== null && text === e.written;
  const byNamed = e.named !== null && text === e.named;
  const byFollowed = e.followed !== null && text === e.followed;
  if (!byWritten && !byNamed && !byFollowed) return OUTSIDE;
  const fixed = entry && (byWritten || byNamed) ? e.named : e.followed;
  const canon = fixed ?? e.pointed;
  if (canon === null) return STRAYED;
  if (fixed === null && !reads) return namesNow(vfs, text, canon, entry) ? DANGLING : STRAYED;
  if (textSpecial(canon)) return namesNow(vfs, text, canon, entry) ? CANONICAL : STRAYED;
  const byOwnText = text === canon;
  const placed = placeNamed(vfs, canon);
  // The place cannot be walked to.  That is the element's answer only while the path
  // still names the place.
  if (placed.walk === 'FAILED' && !byOwnText && !namesNow(vfs, text, canon, entry)) return STRAYED;
  if (placed.walk !== 'OK') return placed;
  // The path is the element by another text than the place's own.  That text must
  // still lead there.
  const slash = text.lastIndexOf('/');
  const above = slash === 0 ? '/' : text.slice(0, slash);
  const sameEntry = () => text.slice(slash + 1) === placed.name && leadsTo(vfs, above, placed.dir);
  if (entry) return byOwnText || sameEntry() ? placed : STRAYED;
  const there = placed.name === '' ? { kind: 'dir' } : lookUp(vfs, placeText(placed));
  const present = there.kind !== undefined;
  // A name that could not be looked at is not known to be absent, and may be a
  // link: the call, which is made by its name, is not made.  The code is the
  // element's answer only while the path still names the place.
  if (!present && there.code !== 'ENOENT') {
    return byOwnText || namesNow(vfs, text, canon, false) ? failedWalk(there.code) : STRAYED;
  }
  // What the element led to is no link, so a link at its place was put there since
  // the element was fixed.
  if (present && there.kind === 'link') return STRAYED;
  if (byOwnText) return placed;
  if (present) return leadsTo(vfs, text, placeText(placed)) ? placed : STRAYED;
  if (sameEntry()) return placed;
  // The text is a link.  It is one with no target only while it still points at the
  // place: a link pointed elsewhere since is not this element's to answer for.
  return namesNow(vfs, text, canon, false) ? DANGLING : STRAYED;
}

// Whether `text` names the place `canon` as it is read now (mdk_names_now): by its
// canonical form, an entry's when `entry`, or, where it goes through a link with no
// target, by where it points.
function namesNow(vfs, text, canon, entry) {
  return (canonPath(vfs, text, entry) ?? pointedPlace(vfs, text, entry)) === canon;
}

// Where `text` is under the pattern `e`, whose directory is `root` in the text
// (mdk_pattern_place_from).  A directory that was not there through a link with no
// target is for a read the place it pointed at, and a write has none.
function patternPlaceFrom(vfs, e, root, text, entry, reads) {
  const rest = textBeneath(text, root);
  if (rest === null) return OUTSIDE;
  const stemmed = e.stem !== '';
  if (rest === '' ? stemmed : !rest.startsWith(e.stem)) return OUTSIDE;
  // A path that climbs above its element's directory by its text, or out of the name
  // a stem admits, is outside, with nothing looked up.
  let depth = 0;
  const floor = stemmed ? 1 : 0;
  for (const name of rest.split('/')) {
    if (name === '') continue;
    if (name === '..') {
      if (--depth < floor) return OUTSIDE;
    } else depth++;
  }
  const dir = e.dir ?? (reads ? e.pointed : null);
  if (dir === null) return STRAYED;
  if (textSpecial(dir)) return namesNow(vfs, root, dir, false) ? CANONICAL : STRAYED;
  const byOtherText = root !== dir;
  const held = rest === '' && entry ? null : openPlainDir(vfs, dir);
  // The pattern's own directory as an entry, or where no directory is, is its name
  // in the directory that holds it.  The written text names that entry when a link
  // led to the directory above it, and not when its own last name is the link: then it
  // is a link with no target to a read, as long as it points at the directory's place
  // and nothing is there.
  if (rest === '' && (entry
    || (held.walk === 'FAILED' && (held.code === 'ENOENT' || held.code === 'ENOTDIR')))) {
    const placed = placeNamed(vfs, dir);
    // The directory that holds the entry cannot be walked to.  That is the element's
    // answer only while the written text still names the entry.
    if (placed.walk === 'FAILED' && byOtherText
      && !namesNow(vfs, root, dir, entry || !reads)) return STRAYED;
    if (placed.walk !== 'OK' || !byOtherText) return placed;
    const slash = root.lastIndexOf('/');
    const above = slash === 0 ? '/' : root.slice(0, slash);
    if (root.slice(slash + 1) === placed.name && leadsTo(vfs, above, placed.dir)) return placed;
    return !entry && reads && lookUp(vfs, placeText(placed)).code === 'ENOENT'
      && namesNow(vfs, root, dir, false) ? DANGLING : STRAYED;
  }
  // The directory cannot be opened.  That is the element's answer only while the
  // written text still names it: a link pointed at another directory since, or
  // replaced by one, is not this element's to answer for.
  if (held.walk === 'FAILED' && byOtherText && !namesNow(vfs, root, dir, false)) return STRAYED;
  if (held.walk !== 'OK') return held;
  // A path that matches by the element's written text is admitted only while that
  // text still leads there.
  if (byOtherText && !leadsTo(vfs, root, held.dir)) return STRAYED;
  if (!stemmed) return walkBeneath(vfs, held.dir, rest, entry);
  const slash = rest.indexOf('/');
  if (slash < 0) {
    // Under a stem the first name is the last here, and is no link.
    const result = walkBeneath(vfs, held.dir, rest, true);
    if (result.walk !== 'OK' || entry) return result;
    const there = lookUp(vfs, placeText(result));
    if (there.kind === 'link') return STRAYED;
    // A name that could not be looked at may be a link.
    return there.kind === undefined && there.code !== 'ENOENT' ? failedWalk(there.code) : result;
  }
  // Under a stem the first name is entered with no link followed, and the rest is
  // held to it.
  const first = rest.slice(0, slash);
  if (first.length > NAME_MAX) return failedWalk('ENAMETOOLONG');
  const inner = joinName(held.dir, first);
  const { kind, code } = lookUp(vfs, inner);
  if (code) return code === 'ELOOP' ? STRAYED : failedWalk(code);
  if (kind === 'link') return STRAYED;
  if (kind !== 'dir') return failedWalk('ENOTDIR');
  return walkBeneath(vfs, inner, rest.slice(slash + 1), entry);
}

// Where the path `text` (from pathText) is under the element `e`, which is no `*`
// alone (mdk_element_place).  `asDir` says the path as written named a directory.
function elementPlace(vfs, e, text, entry, asDir, reads) {
  const said = elementSaid(vfs, e, text, entry, asDir, reads);
  // An element with no link of its own lies where its text says, so what it refuses
  // rests on nothing outside an authority that admits that text.
  return said.walk === 'STRAYED' && e.written !== null
    && e.written === (e.kind === 2 ? e.followed : e.dir) ? OUTSIDE : said;
}

function elementSaid(vfs, e, text, entry, asDir, reads) {
  const onEntry = entry && !asDir;
  if (e.kind === 2) return exactPlace(vfs, e, text, onEntry, reads);
  let result = OUTSIDE;
  if (e.written !== null) result = patternPlaceFrom(vfs, e, e.written, text, onEntry, reads);
  if ((result.walk === 'OUTSIDE' || result.walk === 'STRAYED')
    && e.dir !== null && e.written !== e.dir) {
    const byDir = patternPlaceFrom(vfs, e, e.dir, text, onEntry, reads);
    if (byDir.walk !== 'OUTSIDE') result = byDir;
  }
  return result;
}

// What one authority says of a path (mdk_said_take): the best its elements say, a
// place before a failure of the system, that before a link with no target, that
// before STRAYED, and that before OUTSIDE.  `forms` yields
// the elements one at a time.
function authoritySaid(vfs, forms, text, entry, asDir, reads) {
  let best = OUTSIDE;
  for (const form of forms) {
    const said = elementPlace(vfs, form, text, entry, asDir, reads);
    if (said.walk === 'OK' || said.walk === 'CANONICAL') return said;
    if (said.walk === 'FAILED' && best.walk !== 'FAILED') best = said;
    if (said.walk === 'DANGLING' && (best.walk === 'OUTSIDE' || best.walk === 'STRAYED')) best = said;
    if (said.walk === 'STRAYED' && best.walk === 'OUTSIDE') best = said;
  }
  return best;
}

// What the grant made at the call says (mdk_grant_said), its elements read now; null
// when it names no place.  An exact element that is the path's own text checks
// nothing.
function grantSaid(vfs, grant, cwd, path, text, entry, asDir, reads) {
  const elements = grant.map((g) => byteString(enc(g)));
  const namesNoPlace = elements.some((elem) => {
    const form = parseElement(elem);
    return form.kind === 0
      || (form.kind === 2 && form.text !== '' && (cwd !== null || form.text.startsWith('/'))
        && textNamesDirectory(form.text) === textNamesDirectory(path)
        && pathText(cwd, form.text) === text);
  });
  if (namesNoPlace) return null;
  function* forms() {
    for (const elem of elements) yield resolveElement(vfs, elem, true, cwd);
  }
  return authoritySaid(vfs, forms(), text, entry, asDir, reads);
}

// What a bound, as fixed, says (mdk_bound_said); null when it names no place.
const boundSaid = (vfs, bound, text, entry, asDir, reads) => (bound.fixed.some((f) => f.kind === 0)
  ? null : authoritySaid(vfs, bound.fixed, text, entry, asDir, reads));

// Whether a walk that failed with `code` stopped at a name the system stops at too
// (mdk_walk_stopped).
const walkStopped = (code) => ['ENOENT', 'ENOTDIR', 'ELOOP', 'EACCES'].includes(code);

// Whether one of `bounds` refuses the path `text`, or cannot tell (mdk_bounds_refuse).
const boundsRefuse = (vfs, bounds, text, entry, reads) => bounds.some((b) => {
  if (b.grant === null) return true;
  const said = boundSaid(vfs, b, text, entry, false, reads);
  return said !== null && (said.walk === 'OUTSIDE' || said.walk === 'STRAYED'
    || (said.walk === 'FAILED' && !walkStopped(said.code)));
});

// The element `f` of a bound entered inside `bounds`, without the forms read on a way
// they refuse (mdk_fixed_leave).
function fixedWithin(vfs, f, bounds, reads) {
  if (f.kind === 0 || bounds.length === 0 || (f.written !== null && textSpecial(f.written))) return f;
  const led = f.kind === 2 ? f.followed : f.dir;
  if (f.written !== null && led === f.written) return f;
  // A stem is judged as a name it begins: `.` and `..` are none.
  const stemmed = f.kind === 1 && f.stem !== '';
  const text = stemmed ? `${f.written}/${f.stem}${/^\.+$/.test(f.stem) ? 'x' : ''}` : f.written;
  const refuses = (entry) => f.written === null || boundsRefuse(vfs, bounds, text, entry, reads);
  const leaves = refuses(stemmed);
  if (f.kind === 1) return leaves ? { ...f, followed: null, named: null, dir: null, pointed: null } : f;
  // An exact element taken as an entry has a way of its own, its last name not
  // followed.
  const entryLeaves = f.named === f.followed ? leaves : f.named !== f.written && refuses(true);
  return {
    ...f,
    followed: leaves ? null : f.followed,
    pointed: leaves ? null : f.pointed,
    named: entryLeaves ? null : f.named,
  };
}

// The refusal text of a call no grant was pushed for.
const noGrant = (path) => `${path} is outside the granted authority: no grant was given`;

// The check by canonical form (mdk_confine_canonical): the call's grant, then each
// of `bounds`, innermost first.  A refusal names `shown`, and is the outermost one.
function confineCanonical(vfs, path, grant, bounds, entry, shown = path, reads = false) {
  let refused = grant.length === 0 ? null
    : confineForms(vfs, path, grant, resolveGrant(vfs, grant, entry), entry, shown);
  for (const b of bounds) {
    refused = (b.grant === null ? noGrant(shown)
      : confineForms(vfs, path, b.grant, b.fixed, entry, shown, reads)) ?? refused;
  }
  return refused;
}

// Judges a file call (mdk_judge_text): the grant made at the call first (`[]` = the
// whole domain, null = none was pushed), then `bounds`, the bounds of the call's kind
// from the innermost out ({ grant, fixed }).  Each authority that names a place must
// name the same one.  The refusal names the first that says OUTSIDE, and where none
// does the outermost of those that refuse.
// `path` is the path judged and `shown` the one a refusal names: the call's own, of
// which `path` can be a part.  When the call may be made, how: 'PLACED' when an
// authority holds it to a place, 'PLAIN' when none does, 'CANONICAL' when the
// canonical form judged it.  Else { refused } or { failed }, an errno name.  `reads`
// says the call reads: at a link that leads to no file, inside what an authority
// admits, it finds none, where a write is refused.
function judgeHow(vfs, path, grant, bounds, entry, shown = path, reads = false) {
  if (grant === null) return { refused: noGrant(shown) };
  if (grant.length === 0 && bounds.length === 0) return 'PLAIN';
  const p = byteString(enc(path));
  const cwd = workingDirectory(vfs);
  const first = grant.length > 0 ? grant : bounds[0].grant;
  const text = p === '' || (cwd === null && !p.startsWith('/')) ? null : pathText(cwd, p);
  if (text === null) {
    return { refused: first === null ? noGrant(shown) : fileRefusal(shown, first, false) };
  }
  const canonically = () => {
    const refused = confineCanonical(vfs, shown, grant, bounds, entry, shown, reads);
    return refused === null ? 'CANONICAL' : { refused };
  };
  if (textSpecial(text)) return canonically();
  const asDir = textNamesDirectory(p);
  const authorities = grant.length > 0 ? [null, ...bounds] : bounds;
  let held = null, failed = null, canonical = false, strayed = null;
  for (const bound of authorities) {
    if (bound !== null && bound.grant === null) return { refused: noGrant(shown) };
    const said = bound === null
      ? grantSaid(vfs, grant, cwd, p, text, entry, asDir, reads)
      : boundSaid(vfs, bound, text, entry, asDir, reads);
    if (said === null) continue;
    if (said.walk === 'CANONICAL') {
      canonical = true;
      continue;
    }
    if (said.walk === 'FAILED') {
      failed ??= said.code;
      continue;
    }
    if (said.walk === 'DANGLING' && reads) {
      failed ??= 'ENOENT';
      continue;
    }
    if (said.walk === 'OK') {
      const place = placeText(said);
      if (held === null) held = place;
      if (held === place) continue;
    }
    strayed = { refused: fileRefusal(shown, bound === null ? grant : bound.grant, said.walk !== 'DANGLING') };
    if (said.walk === 'OUTSIDE') return strayed;
  }
  if (strayed !== null) return strayed;
  if (canonical) return canonically();
  if (failed !== null) return { failed };
  return held === null ? 'PLAIN' : 'PLACED';
}

// judgeHow as a verdict: null when the call may be made.
function judge(vfs, path, grant, bounds, entry, reads = false) {
  const how = judgeHow(vfs, path, grant, bounds, entry, path, reads);
  return typeof how === 'string' ? null : how;
}

// How a path spells its last name (mdk_path_spelt), which is what the system reads
// to decide whether a call on the path is one on an entry.  Its trailing `/` aside, a
// path ends in a name ({ name: true }, or { stem }, the path without its `/`, when
// one followed), or in `.` or `..`, or has no component ({ dots: true }): then it
// names a directory by itself.
function spelt(path) {
  let end = path.length;
  while (end > 0 && path[end - 1] === '/') end--;
  const stem = path.slice(0, end);
  const leaf = stem.slice(stem.lastIndexOf('/') + 1);
  if (leaf === '' || leaf === '.' || leaf === '..') return { dots: true };
  return stem === path ? { name: true } : { stem };
}

// Whether a call that inspects `path` looks at the entry, and not at what the entry
// leads to (mdk_path_resolves_last).
const endsInName = (path) => spelt(path).name === true;

// Judges a call that makes, removes or moves an entry (mdk_entry_take).  A path that
// ends in a name is judged as an entry.  One that ends in `/` after a name is judged
// twice: as written, by what it leads to, which is where a system that follows a link
// before a `/` acts; and, when that names a place, as the entry the path without its
// `/` names, which is what Linux acts on.  A first judging that fails is the call's
// failure: the walk giving up on a link does not show that the system would, and the
// call is made by path.  Any other names a directory by itself and is judged by what
// it leads to.  A path its canonical form judges is judged twice in the same way
// (mdk_entry_hold): judgeHow has judged it as written, and the entry the path
// without its `/` names is judged here.
function judgeEntry(vfs, path, grant, bounds) {
  const s = spelt(path);
  let how = judgeHow(vfs, path, grant, bounds, s.dots !== true);
  if (how === 'PLACED' && s.stem !== undefined) how = judgeHow(vfs, s.stem, grant, bounds, true, path);
  if (typeof how !== 'string') return how;
  if (how !== 'CANONICAL' || s.stem === undefined) return null;
  const refused = confineCanonical(vfs, s.stem, grant, bounds, true, path);
  return refused === null ? null : { refused };
}

// The C library's text for an errno name, as native prints it (`strerror`, on Linux).
const ERRNO_TEXT = {
  E2BIG: 'Argument list too long',
  EACCES: 'Permission denied',
  EAGAIN: 'Resource temporarily unavailable',
  EBADF: 'Bad file descriptor',
  EBUSY: 'Device or resource busy',
  EDQUOT: 'Disk quota exceeded',
  EEXIST: 'File exists',
  EFBIG: 'File too large',
  EINTR: 'Interrupted system call',
  EINVAL: 'Invalid argument',
  EIO: 'Input/output error',
  EISDIR: 'Is a directory',
  ELOOP: 'Too many levels of symbolic links',
  EMFILE: 'Too many open files',
  EMLINK: 'Too many links',
  ENAMETOOLONG: 'File name too long',
  ENFILE: 'Too many open files in system',
  ENODEV: 'No such device',
  ENOENT: 'No such file or directory',
  ENOMEM: 'Cannot allocate memory',
  ENOSPC: 'No space left on device',
  ENOTDIR: 'Not a directory',
  ENOTEMPTY: 'Directory not empty',
  ENOTSUP: 'Operation not supported',
  ENXIO: 'No such device or address',
  EPERM: 'Operation not permitted',
  EROFS: 'Read-only file system',
  ETXTBSY: 'Text file busy',
  EXDEV: 'Invalid cross-device link',
};
// The Err text of a call whose walk the system failed.
const walkErrText = (code, path) => `${code}: ${path}: ${ERRNO_TEXT[code] || 'file system error'}`;

// null when `grant` (`[]` = the whole domain) admits `path`, else the refusal or
// failure text.  The grant is the one made at the call, and its elements are
// resolved now.
export function confine(vfs, path, grant, entry) {
  const judged = judge(vfs, path, grant, [], entry);
  if (judged === null) return null;
  return judged.refused ?? walkErrText(judged.failed, path);
}

// An errno name for a failure's `code`, or null: Node's ERR_* codes are not errno names.
const errnoCode = (code) => (typeof code === 'string' && /^E[A-Z0-9_]+$/.test(code) && !code.startsWith('ERR_')
  ? (code === 'ENOTFOUND' ? 'EAI_NONAME' : code) : null);

// The Err text of a failed host operation: "TOKEN: message".  A message that already
// begins with its token (MemoryVfs, Node's fs errors) is kept; otherwise the token is
// the failure's errno `code`, EINVAL for Node's ERR_INVALID_ARG_*, else EUNKNOWN.
// EOPNOTSUPP is ENOTSUP by its other name, and native prints the one name for both; an
// engine's text for it speaks of a socket, whatever the call.
const hostErrText = (e) => {
  const message = String((e && e.message) || e)
    .replace(/^(EOPNOTSUPP|ENOTSUP): operation not supported on socket/, 'ENOTSUP: operation not supported');
  if (/^E[A-Z0-9_]+: /.test(message)) return message;
  const code = e && e.code;
  const token = errnoCode(code === 'EOPNOTSUPP' ? 'ENOTSUP' : code)
    ?? (typeof code === 'string' && code.startsWith('ERR_INVALID_ARG_') ? 'EINVAL' : 'EUNKNOWN');
  return `${token}: ${message}`;
};

// The Err text of an operation that failed on the file system entry `path`:
// "TOKEN: path: message", as native gives it (mdk_err_errno_path).  For an errno name
// with no text here the engine's is used, without the call and the quoted path that
// Node ends it with.
const pathErrText = (e, path) => {
  const text = hostErrText(e);
  const at = text.indexOf(': ');
  const token = text.slice(0, at);
  const message = text.slice(at + 2);
  const reason = ERRNO_TEXT[token]
    ?? (token === 'EUNKNOWN' ? message : message.replace(/, [a-z]+(?: '[^]*)?$/, ''));
  return `${token}: ${path}: ${reason}`;
};

// Byte order of two encoded names.
const compareBytes = (a, b) => {
  for (let i = 0; i < a.length && i < b.length; i++) if (a[i] !== b[i]) return a[i] - b[i];
  return a.length - b.length;
};

// The kind of a `Net` bound (`enum mdk_bound_kind`, runtime/medaka_runtime.h).  This
// host is given no `Exec` bound: the guest can start no program.
const NET_BOUND = 3;

const quotedElements = (grant) => grant.map((g) => `"${g}"`).join(', ');

// Whether a `Net` grant leaves nothing out (`[]` = the whole domain).
const wholeGrant = (grant) => grant !== null && (grant.length === 0 || grant.includes('*'));

// The URL `fetch` requests for `text`, or `text` when it is none.
const parsedUrl = (text) => { try { return new URL(text).href; } catch (_) { return text; } };

// The URL `fetch` requests for a URL whose path holds a dot segment, or `null` when
// it holds none.  `fetch` resolves `.` and `..` and their escaped spellings (`%2e`),
// and for http and https it reads `\` as `/`, so the request goes to another path
// than the text names.  Before any of that it drops what a URL parser drops: the
// spaces and control characters (U+0000 to U+0020) at either end, then every tab and
// line break; a segment is judged as it stands after both.
export function resolvedElsewhere(url) {
  // By index: a pattern for the run at the end is tried again from every
  // character of a long run inside the text.
  let from = 0;
  let to = url.length;
  while (from < to && url.charCodeAt(from) <= 0x20) from += 1;
  while (to > from && url.charCodeAt(to - 1) <= 0x20) to -= 1;
  const read = url.slice(from, to).replace(/[\t\n\r]/g, '');
  const path = read.split(/[?#]/)[0];
  if (!path.split(/[\/\\]/).some((s) => /^(?:\.|%2e){1,2}$/i.test(s))) return null;
  try { return new URL(url).href; } catch (_) { return null; }
}

// Whether a `Net` grant admits `url`.  An exact element is compared as text, and
// admits no URL whose path `fetch` resolves to another: the element names the text,
// and the request would go elsewhere.  A pattern must begin the text and also the URL
// `fetch` makes of it, which resolves `..`, its escaped spellings and `\` and so can
// name a place outside the pattern; the pattern is read there as written, or as
// `fetch` would write it.
const urlWithin = (url, grant) => {
  const parsed = parsedUrl(url);
  return wholeGrant(grant) || grant.some((g) => {
    if (g === '' || g.includes('\0')) return false;
    if (!g.endsWith('*')) return url === g && resolvedElsewhere(url) === null;
    const start = g.slice(0, -1);
    return url.startsWith(start) && (parsed.startsWith(start) || parsed.startsWith(parsedUrl(start)));
  });
};

// A missing grant (null) equals no grant, not even another missing one.
const sameGrant = (a, b) => a !== null && b !== null && a.length === b.length && a.every((g, i) => g === b[i]);

// A sink that keeps every delivered byte; `text(stream)` decodes what it holds.
export function bufferSink() {
  const sink = {
    out: [], err: [],
    write(stream, bytes) { const to = stream === 'stdout' ? sink.out : sink.err; for (const b of bytes) to.push(b); },
    text(stream) { return dec(stream === 'stdout' ? sink.out : sink.err); },
  };
  return sink;
}

// The bytes one stream holds until they are delivered.
class ByteBuffer {
  constructor() { this.bytes = new Uint8Array(256); this.length = 0; }
  room(n) {
    if (this.length + n <= this.bytes.length) return;
    const grown = new Uint8Array(Math.max(this.bytes.length * 2, this.length + n));
    grown.set(this.bytes);
    this.bytes = grown;
  }
  push(b) { this.room(1); this.bytes[this.length++] = b; }
  // The first `n` bytes, at most sixteen, of four words, low byte first; whether one
  // is a newline.
  pushWords(n, a, b, c, d) {
    const count = Math.min(n, 16);
    this.room(16);
    const to = this.bytes;
    const at = this.length;
    to[at] = a; to[at + 1] = a >> 8; to[at + 2] = a >> 16; to[at + 3] = a >> 24;
    to[at + 4] = b; to[at + 5] = b >> 8; to[at + 6] = b >> 16; to[at + 7] = b >> 24;
    if (count > 8) {
      to[at + 8] = c; to[at + 9] = c >> 8; to[at + 10] = c >> 16; to[at + 11] = c >> 24;
      to[at + 12] = d; to[at + 13] = d >> 8; to[at + 14] = d >> 16; to[at + 15] = d >> 24;
    }
    this.length = at + count;
  }
  hasNewlineFrom(at) {
    for (let i = at; i < this.length; i++) if (this.bytes[i] === 10) return true;
    return false;
  }
  view() { return this.bytes.subarray(0, this.length); }
}

// ── the host ─────────────────────────────────────────────────────────────────
// The import closures read the host's fields at call time, so a caller may swap
// `vfs`, `args`, `getEnv` and `sink` between runs of one instance (compile.mjs keeps
// one instance across calls); `reset()` clears the per-run channel state.
//
// Output: the guest's bytes are buffered per stream and handed to `sink.write(stream,
// bytes)` by `flush()`, stdout before stderr, then `sink.sync()` if the sink has one.
// That is the WH4 discipline, and `deliverAll` is its only implementation: runProgram
// flushes on completion, exit, trap, CapabilityError and OldEntryShape alike.  A
// `streaming` host also delivers both streams, in the same order, at each newline
// either stream writes, and flushes before a sleep, so a page shows output while the
// guest runs and a partial stdout line is not overtaken by a later stderr line.
export function createHost(profile, opts = {}) {
  const config = typeof profile === 'string'
    ? { name: profile, slices: profileSlices(profile) }
    : profile;
  const where = opts.hostLabel ? ` in ${opts.hostLabel}` : '';
  const withheldHint = opts.withheldHint || '';
  const host = {
    profile: config.name,
    withheldError: (slice, k) => new CapabilityError(slice,
      `${KEY_EXTERN[k] || k} is not available${where}: the \`${slice}\` capability is withheld on ${config.name}${withheldHint}`),
    vfs: opts.vfs || new MemoryVfs(),
    args: opts.args || [],
    getEnv: opts.getEnv || (() => undefined),
    // The path the guest's `executablePath` answers: the wasm module's own file, where
    // the host knows it (test/wasm/run.js); "" otherwise.
    executablePath: opts.executablePath ?? '',
    // A blocking read of standard input: the next bytes, or none (zero length) at end.
    stdin: opts.stdin || (() => new Uint8Array(0)),
    stdinBuf: new Uint8Array(0), stdinPos: 0, stdinEof: false,
    sink: opts.sink || bufferSink(),
    streaming: !!opts.streaming,
    isolated: opts.isolated,
    // The `fetch` the net slice calls: injectable so a gate can answer without a network.
    fetch: opts.fetch,
    stdoutBuf: new ByteBuffer(), stderrBuf: new ByteBuffer(),
    pathBuf: [], resultBuf: new Uint8Array(0), writeBuf: [],
    floatFmtBuf: new Uint8Array(0), floatFixedBuf: new Uint8Array(0), floatSigBuf: new Uint8Array(0), strToFloatOk: 0,
    argBytes: null, waitCell: null,
    // The grant the guest pushed for the next operation that takes one (null: none pushed, or
    // already taken), the element it is pushing, the grant that ended with a -2 push
    // (a two-path operation's first), the stat the last mdk_stat_file took, and the
    // declared bounds entered: { kind, grant, active, fixed }, innermost last; `fixed`
    // holds the forms the elements of a file bound resolved to at entry.
    grant: null, grantElem: [], grantFirst: null, stat: null, bounds: [],
  };
  host.reset = () => {
    host.stdoutBuf = new ByteBuffer(); host.stderrBuf = new ByteBuffer();
    host.pathBuf = []; host.resultBuf = new Uint8Array(0); host.writeBuf = [];
    host.stdinBuf = new Uint8Array(0); host.stdinPos = 0; host.stdinEof = false;
    host.floatFmtBuf = new Uint8Array(0); host.floatFixedBuf = new Uint8Array(0); host.floatSigBuf = new Uint8Array(0); host.strToFloatOk = 0; host.argBytes = null;
    host.grant = null; host.grantElem = []; host.grantFirst = null; host.stat = null; host.bounds = [];
  };
  host.deliver = (stream) => {
    const buf = stream === 'stdout' ? host.stdoutBuf : host.stderrBuf;
    if (buf.length === 0) return;
    if (stream === 'stdout') host.stdoutBuf = new ByteBuffer(); else host.stderrBuf = new ByteBuffer();
    host.sink.write(stream, buf.view());
  };
  host.deliverAll = () => {
    host.deliver('stdout');
    host.deliver('stderr');
  };
  host.flush = () => {
    host.deliverAll();
    if (host.sink.sync) host.sink.sync();
  };
  // Append the source's next bytes to the buffer; false once the source answers with
  // none.  The buffer is a view of a longer store: when the store is full, what is left
  // unread moves to one of twice the size, so a long input is copied a constant number
  // of times rather than once a chunk.
  const stdinMore = () => {
    if (host.stdinEof) return false;
    const c = host.stdin();
    if (!c || c.length === 0) { host.stdinEof = true; return false; }
    const { buffer, byteOffset, length } = host.stdinBuf;
    if (byteOffset + length + c.length <= buffer.byteLength) {
      host.stdinBuf = new Uint8Array(buffer, byteOffset, length + c.length);
      host.stdinBuf.set(c, length);
      return true;
    }
    const rest = host.stdinBuf.subarray(host.stdinPos);
    const store = new Uint8Array(2 * (rest.length + c.length));
    store.set(rest); store.set(c, rest.length);
    host.stdinBuf = store.subarray(0, rest.length + c.length); host.stdinPos = 0;
    return true;
  };
  const takePath = () => { const s = dec(host.pathBuf); host.pathBuf = []; return s; };
  const fail = (e, path) => { host.resultBuf = enc(pathErrText(e, path)); return 0; };
  // A grant is taken by the operation it was pushed for, so an operation that finds
  // none refuses rather than inherit a previous call's.
  const takeGrant = () => { const g = host.grant; host.grant = null; host.grantFirst = null; return g; };
  // A bound names the files its elements name when it is entered, and keeps naming
  // them: a program that may write a name one of its bounds is spelled through could
  // otherwise put a link there and move the bound, as could the host.
  // It is fixed inside the bounds of its kind in force.
  const enteredForms = (grant, kind) => {
    const around = host.bounds.filter((b) => b.active && b.kind === kind).reverse();
    return resolveGrant(host.vfs, grant, true)
      .map((f) => fixedWithin(host.vfs, f, around, kind === 0));
  };
  // `path` judged under `grant` and each active bound of the operation's mode,
  // innermost first (mdk_judge).
  const judgeUnder = (grant, path, entry, write) => judge(host.vfs, path, grant,
    host.bounds.filter((b) => b.active && b.kind === write).reverse(), entry, !write);
  // The refusal text for `url` under `grant` and each active `Net` bound, innermost
  // first, or null.
  const urlRefusal = (grant, url) => {
    const held = host.bounds.filter((b) => b.active && b.kind === NET_BOUND).map((b) => b.grant);
    for (const g of [grant, ...held.reverse()]) {
      if (g === null) return `${url} is outside the granted authority: no grant was given`;
      if (!urlWithin(url, g)) {
        const elsewhere = resolvedElsewhere(url);
        const requested = elsewhere === null ? '' : `, which is requested as ${elsewhere},`;
        return `${url}${requested} is outside the granted authority [${quotedElements(g)}]`;
      }
    }
    return null;
  };
  // Whether the grant or an active `Net` bound leaves some URL out.
  const urlsBounded = (grant) => !wholeGrant(grant)
    || host.bounds.some((b) => b.active && b.kind === NET_BOUND && !wholeGrant(b.grant));
  const judged = (path, entry, write) => judgeUnder(takeGrant(), path, entry, write);
  // `path` judged as a call on an entry (mdk_entry_take), which writes.
  const entryUnder = (grant, path) => judgeEntry(host.vfs, path, grant,
    host.bounds.filter((b) => b.active && b.kind === 1).reverse());
  // A path holding a NUL is refused before any grant is judged or the file system is
  // touched, as native does (native's system calls stop at the NUL, so the grant and the
  // call would otherwise see different names).  The operation's grants are still taken.
  const nulRefused = (...paths) => {
    if (!paths.some((p) => p.includes('\0'))) return false;
    takeGrant();
    return true;
  };
  const refuseNul = () => refuse(`EINVAL: ${ERRNO_TEXT.EINVAL}`);
  const refuse = (msg) => { host.resultBuf = enc(msg); return 0; };
  // A refusal an `Err`-returning extern reports; fileExists keeps the raw text, which
  // the guest panics with.
  const refuseErr = (msg) => refuse(`ENOTCAPABLE: ${msg}`);
  // The Err of a call that was not admitted.  A walk the system failed is not made
  // by name (mdk_place_take): the name could reach what the walk did not.
  const deny = (verdict, path) => (verdict.refused !== undefined
    ? refuseErr(verdict.refused)
    : refuse(walkErrText(verdict.failed, path)));
  // The write channel's bytes to the path on the path channel, in write mode.
  // `mode`, when given, is the permission bits the file is left at (writeFileMode).
  const commitWrite = (append, mode) => {
    const bytes = new Uint8Array(host.writeBuf);
    host.writeBuf = [];
    const p = takePath();
    if (nulRefused(p)) return refuseNul();
    const verdict = judged(p, false, 1);
    if (verdict !== null) return deny(verdict, p);
    try {
      if (append) host.vfs.appendFile(p, bytes); else host.vfs.writeFile(p, bytes, mode);
      return 1;
    } catch (e) { return fail(e, p); }
  };
  // statFile and fileMode: confine the path as a read that follows its last component,
  // then take its stat for mdk_stat_field.
  const takeStat = () => {
    const p = takePath();
    if (nulRefused(p)) return refuseNul();
    const verdict = judged(p, false, 0);
    if (verdict !== null) return deny(verdict, p);
    try { host.stat = host.vfs.stat(p); return 1; } catch (e) { return fail(e, p); }
  };
  const argBytes = (i) => {
    if (!host.argBytes) host.argBytes = host.args.map(enc);
    return host.argBytes[i];
  };
  const pathPresent = (entry) => {
    const p = takePath();
    if (nulRefused(p)) return 0;
    const verdict = judged(p, entry && endsInName(p), 0);
    // A walk the system failed finds nothing present.
    if (verdict !== null) {
      if (verdict.refused === undefined) return 0;
      refuse(verdict.refused);
      return 2;
    }
    return Number(entry ? host.vfs.lexists(byteString(enc(p))) : host.vfs.exists(p));
  };
  const real = {
    mdk_write_byte: (b) => {
      host.stdoutBuf.push(b);
      if (host.streaming && (b & 0xff) === 10) host.deliverAll();
    },
    // `n` bytes are left to write; four i32 words hold the first sixteen of them, low
    // byte first.  A streaming host delivers after a call that wrote a newline.
    mdk_write_words: (n, a, b, c, d) => {
      const buf = host.stdoutBuf;
      const at = buf.length;
      buf.pushWords(n, a, b, c, d);
      if (host.streaming && buf.hasNewlineFrom(at)) host.deliverAll();
    },
    mdk_write_err_byte: (b) => {
      host.stderrBuf.push(b);
      if (host.streaming && (b & 0xff) === 10) host.deliverAll();
    },
    // floatToString: format the double, cache its bytes, return the byte length; the
    // module then reads each byte via mdk_float_fmt_byte to rebuild a $str.
    mdk_float_fmt: (d) => { host.floatFmtBuf = enc(fmt12g(d)); return host.floatFmtBuf.length; },
    mdk_float_fmt_byte: (i) => host.floatFmtBuf[i] & 0xff,
    // floatToFixed: format with `k` digits (0..100), cache the bytes, return the length.
    mdk_float_fixed: (k, d) => { host.floatFixedBuf = enc(fmtFixed(k, d)); return host.floatFixedBuf.length; },
    mdk_float_fixed_byte: (i) => host.floatFixedBuf[i] & 0xff,
    // floatToSignificant: format with `k` significant digits (1..100), cache the bytes, return the length.
    mdk_float_sig: (k, d) => { host.floatSigBuf = enc(fmtSignificant(k, d)); return host.floatSigBuf.length; },
    mdk_float_sig_byte: (i) => host.floatSigBuf[i] & 0xff,
    // libm math: the transcendentals (+ pow/atan2/hypot) have no WasmGC opcode,
    // so they route to JS Math.*; the IEEE-exact ops lower to wasm opcodes.
    mdk_cbrt: Math.cbrt, mdk_exp: Math.exp, mdk_log: Math.log,
    mdk_log2: Math.log2, mdk_log10: Math.log10,
    mdk_sin: Math.sin, mdk_cos: Math.cos, mdk_tan: Math.tan,
    mdk_asin: Math.asin, mdk_acos: Math.acos, mdk_atan: Math.atan,
    mdk_sinh: Math.sinh, mdk_cosh: Math.cosh, mdk_tanh: Math.tanh,
    mdk_pow: ieeePow, mdk_atan2: Math.atan2, mdk_hypot: Math.hypot,
    // stringToFloat: the guest pushes the text through the path channel, then
    // calls mdk_str_to_float (parse AND latch the ok flag), then mdk_str_to_float_ok.
    // Two channels because Some(nan) is a legal strtod result, so NaN cannot double as
    // the failure signal.
    mdk_str_to_float: () => { const r = mdkStrToFloat(takePath()); host.strToFloatOk = r.ok; return r.value; },
    mdk_str_to_float_ok: () => host.strToFloatOk,
    // The byte channels (WH5): the guest pushes a path or name one byte at a time; the
    // host caches a result's bytes and exposes (length, the four bytes from i on as an
    // i32, low byte first, a byte past the end 0).
    mdk_path_reset: () => { host.pathBuf = []; },
    mdk_path_push: (b) => { host.pathBuf.push(b & 0xff); },
    mdk_result_len: () => host.resultBuf.length,
    mdk_result_word: (i) => {
      const r = host.resultBuf;
      return i + 4 <= r.length
        ? r[i] | (r[i + 1] << 8) | (r[i + 2] << 16) | (r[i + 3] << 24)
        : (r[i] ?? 0) | ((r[i + 1] ?? 0) << 8) | ((r[i + 2] ?? 0) << 16);
    },
    // The grant channel: each element's bytes, each ended by -1; reset starts a grant.
    // A -2 ends the grant pushed so far and starts the next (rename's second).
    mdk_grant_reset: () => { host.grant = []; host.grantElem = []; host.grantFirst = null; },
    mdk_grant_push: (b) => {
      if (b === -2) { host.grantFirst = host.grant; host.grant = []; host.grantElem = []; }
      else if (b < 0) { host.grant.push(dec(host.grantElem)); host.grantElem = []; }
      else host.grantElem.push(b & 0xff);
    },
    // A declared bound (mdk_with_file_bound): `keep` 1 always records a frame, which
    // exit pops; `keep` 0 (a tail position) records one only when it restricts, and
    // the guest calls exit only when this returns 1.  The whole domain, or an equal
    // bound of the same kind already active, adds no restriction.  A bound entered
    // with no grant pushed records one that refuses every call of its kind.
    mdk_file_bound_enter: (kind, keep) => {
      const grant = takeGrant();
      const active = grant === null || (grant.length > 0
        && !host.bounds.some((b) => b.active && b.kind === kind && sameGrant(b.grant, grant)));
      if (active || keep) {
        const fixed = active && grant !== null && kind !== NET_BOUND ? enteredForms(grant, kind) : [];
        host.bounds.push({ kind, grant, active, fixed });
      }
      return active ? 1 : 0;
    },
    mdk_file_bound_exit: () => { host.bounds.pop(); },
    mdk_read_file: () => {
      const p = takePath();
      if (nulRefused(p)) return refuseNul();
      const verdict = judged(p, false, 0);
      if (verdict !== null) return deny(verdict, p);
      try { host.resultBuf = host.vfs.readFile(p); return 1; } catch (e) { return fail(e, p); }
    },
    mdk_file_exists: () => pathPresent(false),
    mdk_path_entry_exists: () => pathPresent(true),
    // realpath(3) (mdk_canonicalize_path): 1 with the resolved path, or 0 with the
    // error or the refusal.  A resolved name that is not UTF-8 reaches the guest with
    // each ill-formed subpart as U+FFFD, as native's mdk_str_lossy gives it.
    mdk_canonicalize_path: () => {
      const p = takePath();
      if (nulRefused(p)) return refuseNul();
      const verdict = judged(p, false, 0);
      if (verdict !== null) return deny(verdict, p);
      try {
        host.resultBuf = enc(dec(byteStringBytes(host.vfs.realpath(byteString(enc(p))))));
        return 1;
      } catch (e) { return fail(e, p); }
    },
    // writeFileBytes: the path arrives on the path channel, the bytes stream into
    // writeBuf, commit writes them.  Ok -> 1; an error caches its message -> 0.
    mdk_write_file_reset: () => { host.writeBuf = []; },
    mdk_write_file_push: (b) => { host.writeBuf.push(b & 0xff); },
    mdk_write_file_commit: () => commitWrite(false),
    // writeFile: the contents stream into writeBuf as writeFileBytes' do.
    mdk_write_file: () => commitWrite(false),
    // appendFile: the same stream, appended to the file (created when absent).
    mdk_append_file: () => commitWrite(true),
    // writeFileMode: the same stream, the file left at the mode (path, mode, contents).
    mdk_write_file_mode: (m) => commitWrite(false, m & 0o7777),
    // rename: both paths arrive on the path channel, the source's bytes first, `srcLen`
    // of them; each is confined in entry mode under its own grant, source first.
    mdk_rename: (srcLen) => {
      const bytes = host.pathBuf; host.pathBuf = [];
      const src = dec(bytes.slice(0, srcLen)), dst = dec(bytes.slice(srcLen));
      if (nulRefused(src, dst)) return refuseNul();
      const gs = host.grantFirst, gd = takeGrant();
      // The source is judged and answered before the destination, as native takes
      // the two entries.
      const vs = entryUnder(gs, src);
      if (vs !== null) return deny(vs, src);
      const vd = entryUnder(gd, dst);
      if (vd !== null) return deny(vd, dst);
      // A link is not moved: that changes what a name resolves to, which native keeps
      // to `renameLink` and its `FileLink` label.  This host has no `renameLink`.
      try {
        if (host.vfs.isSymlink(src)) {
          return refuseErr(`${src} is a symbolic link, which rename does not move; renameLink moves one`);
        }
        host.vfs.rename(src, dst);
        return 1;
      } catch (e) { return fail(e, src); }
    },
    // listDir: the entry names, sorted by their UTF-8 bytes, each followed by a NUL.
    mdk_list_dir: () => {
      const p = takePath();
      if (nulRefused(p)) return refuseNul();
      const verdict = judged(p, false, 0);
      if (verdict !== null) return deny(verdict, p);
      let names;
      try { names = host.vfs.readdir(p).filter((n) => n !== '.' && n !== '..'); } catch (e) { return fail(e, p); }
      const parts = names.map(enc).sort(compareBytes);
      const out = new Uint8Array(parts.reduce((n, a) => n + a.length + 1, 0));
      let at = 0;
      for (const a of parts) { out.set(a, at); at += a.length + 1; }
      host.resultBuf = out;
      return 1;
    },
    // statFile: take the stat, then read its fields as f64s by index: size, isDir,
    // isFile, mtime in seconds, permission bits.
    // fileMode takes the same stat (its field 4 is the mode), so both share takeStat.
    mdk_stat_file: takeStat,
    mdk_file_mode: takeStat,
    mdk_stat_field: (i) => {
      const st = host.stat;
      return [st.size, st.isDir ? 1 : 0, st.isFile ? 1 : 0, st.mtime, st.mode][i];
    },
    // isSymlink: the entry itself, never its target: 2 when it is a link, 1 when it is
    // not, 0 with the error or the refusal.
    mdk_is_symlink: () => {
      const p = takePath();
      if (nulRefused(p)) return refuseNul();
      const verdict = judged(p, endsInName(p), 0);
      if (verdict !== null) return deny(verdict, p);
      try { return host.vfs.isSymlink(p) ? 2 : 1; } catch (e) { return fail(e, p); }
    },
    // setFileMode: the permission bits of the entry itself, confined in entry mode.
    mdk_set_file_mode: (m) => {
      const p = takePath();
      if (nulRefused(p)) return refuseNul();
      const verdict = judged(p, endsInName(p), 1);
      if (verdict !== null) return deny(verdict, p);
      const bits = m >>> 0;
      if (bits > 0o7777) return fail({ code: 'EINVAL' }, p);
      try { host.vfs.chmod(p, bits); return 1; } catch (e) { return fail(e, p); }
    },
    // makeTempDir: a new private directory named by the prefix under the host's TMPDIR
    // (/tmp when it is unset or empty); the prefix names a direct child, so a `/` in it
    // is refused.  1 with the absolute path on the result channel, or 0 with the error.
    mdk_make_temp_dir: () => {
      const prefix = takePath();
      if (nulRefused(prefix)) return refuseNul();
      if (prefix.includes('/')) return fail({ code: 'EINVAL' }, prefix);
      const base = (host.getEnv ? host.getEnv('TMPDIR') : undefined) || '/tmp';
      try { host.resultBuf = enc(host.vfs.mkdtemp(base, prefix)); return 1; }
      catch (e) { return fail(e, `${`${base}/`.replace(/\/+$/, '/')}${prefix}XXXXXX`); }
    },
    // readLink: the text of the link at the path, judged as an entry; 1 with the text on
    // the result channel, or 0 with the error or the refusal.
    mdk_read_link: () => {
      const p = takePath();
      if (nulRefused(p)) return refuseNul();
      const verdict = judged(p, endsInName(p), 0);
      if (verdict !== null) return deny(verdict, p);
      try { host.resultBuf = enc(host.vfs.readlink(p)); return 1; } catch (e) { return fail(e, p); }
    },
    // createSymlink: the target's bytes, `targetLen` of them, then the path's arrive on the
    // path channel; only the path is confined, in entry mode.  The target is never resolved.
    mdk_create_symlink: (targetLen) => {
      const bytes = host.pathBuf; host.pathBuf = [];
      const target = dec(bytes.slice(0, targetLen)), p = dec(bytes.slice(targetLen));
      if (nulRefused(target, p)) return refuseNul();
      const verdict = entryUnder(takeGrant(), p);
      if (verdict !== null) return deny(verdict, p);
      // No link is made with an empty target: Linux answers for the target before it
      // looks the path up, and macOS, which would make the link, is not asked.
      if (target === '') return fail({ code: 'ENOENT' }, p);
      try { host.vfs.symlink(target, p); return 1; } catch (e) { return fail(e, p); }
    },
    // setModifiedTime: the modification time (and the access time) of the path, which a
    // link is followed to, in seconds with their fraction; a time that is not finite or is
    // negative is refused before the file system is touched.
    mdk_set_modified_time: (seconds) => {
      const p = takePath();
      if (nulRefused(p)) return refuseNul();
      const verdict = judged(p, false, 1);
      if (verdict !== null) return deny(verdict, p);
      if (!Number.isFinite(seconds) || seconds < 0 || seconds >= 9.0e18) {
        return refuse(`EINVAL: ${p}: modification time must be a finite, non-negative number of seconds`);
      }
      try { host.vfs.utimes(p, seconds); return 1; } catch (e) { return fail(e, p); }
    },
    // makeDir, removeFile and removeDir: the path is confined in entry mode, so a
    // symbolic link as the last component is the entry itself (makeDir finds it
    // present; the removals take it, not its target).
    mdk_create_private_entry: (directory) => {
      const p = takePath();
      if (nulRefused(p)) return refuseNul();
      const verdict = entryUnder(takeGrant(), p);
      if (verdict !== null) return deny(verdict, p);
      try { return host.vfs.createPrivateEntry(p, !!directory) ? 1 : 2; }
      catch (e) { return fail(e, p); }
    },
    mdk_make_dir: () => {
      const p = takePath();
      if (nulRefused(p)) return refuseNul();
      const verdict = entryUnder(takeGrant(), p);
      if (verdict !== null) return deny(verdict, p);
      try { host.vfs.mkdir(p); return 1; } catch (e) { return fail(e, p); }
    },
    mdk_remove_file: () => {
      const p = takePath();
      if (nulRefused(p)) return refuseNul();
      const verdict = entryUnder(takeGrant(), p);
      if (verdict !== null) return deny(verdict, p);
      try { host.vfs.unlink(p); return 1; } catch (e) { return fail(e, p); }
    },
    mdk_remove_dir: () => {
      const p = takePath();
      if (nulRefused(p)) return refuseNul();
      const verdict = entryUnder(takeGrant(), p);
      if (verdict !== null) return deny(verdict, p);
      try { host.vfs.rmdir(p); return 1; } catch (e) { return fail(e, p); }
    },
    // fsync: a regular file or a directory, confined as a write that follows its last
    // component.
    mdk_fsync: () => {
      const p = takePath();
      if (nulRefused(p)) return refuseNul();
      const verdict = judged(p, false, 1);
      if (verdict !== null) return deny(verdict, p);
      try { host.vfs.fsync(p); return 1; } catch (e) { return fail(e, p); }
    },
    // No variable's name holds a NUL, and the embedder's lookup would stop at one and
    // answer for the name before it; the native runtime answers `None`.
    mdk_get_env: () => {
      const name = takePath();
      const v = name.includes('\0') ? undefined : host.getEnv(name);
      if (v === undefined) { host.resultBuf = new Uint8Array(0); return 0; }
      host.resultBuf = enc(v); return 1;
    },
    // Standard input: one buffer behind all four readers, as the C `stdin` stream is.
    // End of input is sticky once the source has answered with no bytes.
    // readLine/readLineOpt: 1 with the line on the result channel, without its LF
    // and a CR just before it (a last line with no LF keeps its bytes); 0 at end
    // of input with nothing read.
    mdk_read_line: () => {
      let from = host.stdinPos;
      for (;;) {
        const i = host.stdinBuf.indexOf(10, from);
        if (i >= 0) {
          const end = i > host.stdinPos && host.stdinBuf[i - 1] === 13 ? i - 1 : i;
          host.resultBuf = host.stdinBuf.slice(host.stdinPos, end); host.stdinPos = i + 1; return 1;
        }
        const scanned = host.stdinBuf.length - host.stdinPos;
        if (!stdinMore()) {
          host.resultBuf = host.stdinBuf.slice(host.stdinPos);
          host.stdinPos = host.stdinBuf.length;
          return host.resultBuf.length > 0 ? 1 : 0;
        }
        from = host.stdinPos + scanned;
      }
    },
    mdk_read_all: () => {
      while (stdinMore()) { /* drain */ }
      host.resultBuf = host.stdinBuf.slice(host.stdinPos);
      host.stdinPos = host.stdinBuf.length;
    },
    // readExactly: 1 with the n bytes; 0 at end of input or on a short read, which
    // still consumes what was there.  A count of zero or less is an empty Some.
    mdk_read_exactly: (n) => {
      n = Number(n);
      if (n <= 0) { host.resultBuf = new Uint8Array(0); return 1; }
      while (host.stdinBuf.length - host.stdinPos < n && stdinMore()) { /* fill */ }
      const have = Math.min(n, host.stdinBuf.length - host.stdinPos);
      host.resultBuf = host.stdinBuf.slice(host.stdinPos, host.stdinPos + have);
      host.stdinPos += have;
      return have === n ? 1 : 0;
    },
    // osEntropyBytes: n bytes from the platform's CSPRNG, in chunks of at most 65,536
    // (the Web Crypto limit).  A negative or oversized count is refused with native's
    // panic text (runtime/medaka_rt.c mdk_os_entropy_bytes) and no bytes.
    mdk_os_entropy: (n) => {
      n = BigInt(n);
      if (n < 0n) { host.resultBuf = enc('osEntropyBytes: length must be non-negative'); return 0; }
      if (n > (2n ** 63n - 1n) / 8n - 1n) { host.resultBuf = enc('osEntropyBytes: requested length is too large'); return 0; }
      const out = new Uint8Array(Number(n));
      for (let off = 0; off < out.length; off += 65536)
        crypto.getRandomValues(out.subarray(off, Math.min(off + 65536, out.length)));
      host.resultBuf = out;
      return 1;
    },
    // The unseeded RNG's first-draw seed: MEDAKA_SEED from the embedder's getEnv (a
    // browser host supplies none), else 64 bits of the platform CSPRNG.  A malformed
    // MEDAKA_SEED is an error, never a fallback to entropy; the range is native's
    // 63-bit Int, so the seed equals the `setSeed n` it stands for.
    mdk_rng_seed: () => {
      const text = host.getEnv('MEDAKA_SEED');
      if (text !== undefined) {
        const n = /^[+-]?[0-9]+$/.test(text) ? BigInt(text) : null;
        if (n === null || n < -(2n ** 62n) || n > 2n ** 62n - 1n)
          throw new Error('MEDAKA_SEED must be a decimal integer');
        return n;
      }
      const w = new BigUint64Array(1);
      crypto.getRandomValues(w);
      return BigInt.asIntN(64, w[0]);
    },
    mdk_executable_path: () => { host.resultBuf = enc(host.executablePath); return 1; },
    mdk_args_count: () => host.args.length,
    mdk_arg_len: (i) => argBytes(i).length,
    mdk_arg_byte: (i, j) => argBytes(i)[j] & 0xff,
    mdk_exit: (code) => { throw new ExitSignal(code | 0); },
    // Clock (design WA-1): reads in seconds, sleep in milliseconds.  A non-positive
    // sleep returns at once, as medaka_rt.c's mdk_sleep_ms does.  The wait cell is made
    // on first sleep so a page without SharedArrayBuffer still loads; there a sleep is
    // a named error, since returning at once would be a silently wrong program.
    mdk_wall_time_sec: () => Date.now() / 1000,
    mdk_monotonic_sec: () => performance.now() / 1000,
    mdk_sleep_ms: (ms) => {
      ms = Number(ms);
      if (ms <= 0) return;
      if (host.isolated === false || typeof SharedArrayBuffer === 'undefined')
        throw new CapabilityError('clock',
          '`sleep` needs cross-origin isolation, which this deployment does not provide');
      host.waitCell = host.waitCell || new Int32Array(new SharedArrayBuffer(4));
      // Output held back would otherwise sit behind the wait, and a kill mid-sleep
      // would lose it.
      if (host.streaming) host.flush();
      Atomics.wait(host.waitCell, 0, 0, ms);
    },
    // fetchText without a promising entry: there is no way to wait on the response.
    mdk_fetch_text: () => noJspi('net', 'mdk_fetch_text'),
  };
  // The promise-answering forms of keys that `real` serves synchronously, installed by
  // runProgram under a promising entry.  Sleep there is a timer, so it needs no
  // cross-origin isolation and the event loop (a page's timers and messages) runs
  // during it.  A timer's delay is capped at 2^31-1 ms, so a longer sleep takes steps.
  const suspending = {
    mdk_sleep_ms: (ms) => {
      ms = Number(ms);
      if (ms <= 0) return undefined;
      if (host.streaming) host.flush();
      const step = (left) => new Promise((resolve) => setTimeout(resolve, Math.min(left, 0x7fffffff)))
        .then(() => (left > 0x7fffffff ? step(left - 0x7fffffff) : undefined));
      return step(ms);
    },
    // GET the url on the path channel: 1 with the body of a 2xx response on the result
    // channel, 0 with "<status> <statusText>" (just the status when the text is empty)
    // for any other status, or `TOKEN: <message>` when no response arrives (the errno
    // name, EINVAL for a Node ERR_INVALID_ARG_* code, else EUNKNOWN).  Only
    // http and https URLs are fetched: other schemes (file: on Bun and Deno reads local
    // files) fail before `fetch` is called.  The url is taken before the first await,
    // so the channel is free again while the guest is suspended.
    // Under a grant or bound that leaves some URL out, a redirect is not followed: its
    // target is a URL nothing judged.  The mode is `manual` because Cloudflare's
    // runtime takes no `error`; a page's `fetch` then hides the response's status.
    mdk_fetch_text: async () => {
      const url = takePath();
      const grant = takeGrant();
      const refused = urlRefusal(grant, url);
      if (refused !== null) return refuseErr(refused);
      const bounded = urlsBounded(grant);
      if (host.streaming) host.flush();
      let scheme;
      try { scheme = new URL(url).protocol; } catch (_) { scheme = null; }
      if (scheme !== 'http:' && scheme !== 'https:') {
        host.resultBuf = enc(scheme === null
          ? `EINVAL: fetchText: unsupported URL ${JSON.stringify(url)} (only absolute http and https URLs)`
          : `EINVAL: fetchText: unsupported URL scheme "${scheme}" (only http and https)`);
        return 0;
      }
      const address = disguisedAddress(url);
      if (address !== null) {
        host.resultBuf = enc(`EINVAL: fetchText: the host of ${JSON.stringify(url)} is the address ${address} under another spelling: write four decimal numbers from 0 to 255 with no leading zeros`);
        return 0;
      }
      try {
        const fetch = host.fetch || globalThis.fetch;
        const res = await (bounded ? fetch(url, { redirect: 'manual' }) : fetch(url));
        if (bounded && (res.type === 'opaqueredirect' || [301, 302, 303, 307, 308].includes(res.status)))
          return refuseErr(`${url} redirects, and the granted authority does not cover where to`);
        if (res.ok) { host.resultBuf = new Uint8Array(await res.arrayBuffer()); return 1; }
        host.resultBuf = enc(res.statusText ? `${res.status} ${res.statusText}` : String(res.status));
        return 0;
      } catch (e) {
        const cause = e && e.cause && errnoCode(e.cause.code) ? e.cause : e;
        host.resultBuf = enc(hostErrText({ code: cause && cause.code, message: String((e && e.message) || e) }));
        return 0;
      }
    },
  };
  // Every key of every slice is a callable: real when an installed slice lists it,
  // otherwise one that throws the CapabilityError naming the withheld slice (WH3: never
  // a LinkError on a module the compiler legally emitted).
  const env = {};
  const installed = new Set(installedKeys(config));
  host.installed = installed;
  for (const [slice, { keys }] of Object.entries(SLICES))
    for (const k of keys) {
      if (k in env) continue;
      if (installed.has(k)) { env[k] = real[k]; continue; }
      env[k] = () => { throw host.withheldError(slice, k); };
    }
  host.bindings = opts.bindings || {};
  host.imports = { env, jsffi: jsffiImports(host, host.bindings) };
  // The import object for one run: `host.imports` unless the entry is promising, when
  // each installed key with a promise-answering form takes it.  A withheld key keeps
  // its CapabilityError stub either way.
  host.importsFor = (promising) => {
    if (!promising) return host.imports;
    const penv = { ...host.imports.env };
    for (const [k, fn] of Object.entries(suspending))
      if (installed.has(k))
        penv[k] = promiseImport(Object.keys(SLICES).find((s) => SLICES[s].keys.includes(k)), k, fn, true);
    return { ...host.imports, env: penv };
  };
  return host;
}

// ── jsffi: the `js` binding slice (docs/spec/WASM-SEMANTICS.md section 3.1) ──
// A module imports each reached `js` binding as `jsffi` / `<jsName>:<P1>,...,<Pn>-><R>`,
// so the signature is in the field name and the host needs no side table.  Arguments and
// results of `String` and `Array Int` cross over host.pathBuf / host.resultBuf.  The
// slice owns no catalog key, so it is in no SLICES row and the profile parity tables
// do not model it; `FFI` is granted on every `wasmgc/*` profile.
function parseJsField(field) {
  const colon = field.indexOf(':');
  const sig = field.slice(colon + 1);
  const arrow = sig.lastIndexOf('->');
  const params = sig.slice(0, arrow);
  return {
    name: field.slice(0, colon),
    params: params === '' ? [] : params.split(','),
    result: sig.slice(arrow + 2),
  };
}

function describeJsValue(v) {
  if (typeof v === 'bigint') return `the BigInt ${v}`;
  if (typeof v === 'string') return v.isWellFormed() ? 'a string' : 'a string with a lone surrogate';
  if (typeof v === 'number') return `the Number ${v}`;
  return v === null ? 'null' : `a value of type ${typeof v}`;
}

const JS_NARROW = { U8: [0, 255], U16: [0, 65535], U32: [0, 4294967295], I32: [-2147483648, 2147483647] };

// The arguments one call carries: scalars from the wasm parameters, `String` and `Array`
// contents from the path channel, in parameter order.
function decodeJsArgs(params, wire, bytes) {
  const args = [];
  const arrays = [];
  let at = 0;
  let wi = 0;
  for (const p of params) {
    if (p === 'Unit') continue;
    const w = wire[wi++];
    if (p === 'String') {
      args.push(utf8.decode(bytes.subarray(at, at + w)));
      at += w;
    } else if (p === 'Array' && w < 0) {
      // The array of an earlier argument again: the binding sees one array.
      const a = arrays[-1 - w];
      args.push(a);
      arrays.push(a);
    } else if (p === 'Array') {
      const a = new BigInt64Array(w);
      const dv = new DataView(bytes.buffer, bytes.byteOffset + at, w * 8);
      for (let i = 0; i < w; i++) a[i] = dv.getBigInt64(i * 8, true);
      at += w * 8;
      args.push(a);
      arrays.push(a);
    } else if (p === 'U64') args.push(BigInt.asUintN(64, w));
    else if (p === 'Bool') args.push(w !== 0);
    else if (p === 'Char') args.push(String.fromCodePoint(w));
    else if (p === 'U32') args.push(w >>> 0);
    else args.push(w);
  }
  return { args, arrays };
}

// The result's wasm value (undefined for `String` and `Unit`), and the bytes it puts on
// the result channel after the copy-back words.
function encodeJsResult(name, result, v) {
  const bad = () => new JsBindingError(name, `js binding \`${name}\` returned ${describeJsValue(v)}, not ${result}`);
  const isInt = (lo, hi) => typeof v === 'bigint' && v >= lo && v <= hi;
  switch (result) {
    case 'Unit': return { wire: undefined, bytes: [] };
    case 'String':
      if (typeof v !== 'string' || !v.isWellFormed()) throw bad();
      return { wire: undefined, bytes: [new TextEncoder().encode(v)] };
    case 'Int': case 'I64':
      if (!isInt(-(2n ** 63n), 2n ** 63n - 1n)) throw bad();
      return { wire: v, bytes: [] };
    case 'U64':
      if (!isInt(0n, 2n ** 64n - 1n)) throw bad();
      return { wire: BigInt.asIntN(64, v), bytes: [] };
    case 'Float':
      if (typeof v !== 'number') throw bad();
      return { wire: v, bytes: [] };
    case 'Bool':
      if (typeof v !== 'boolean') throw bad();
      return { wire: v ? 1 : 0, bytes: [] };
    case 'Char':
      if (typeof v !== 'string' || [...v].length !== 1) throw bad();
      return { wire: v.codePointAt(0), bytes: [] };
    default: {
      const [lo, hi] = JS_NARROW[result];
      if (typeof v !== 'number' || !Number.isInteger(v) || v < lo || v > hi) throw bad();
      return { wire: v, bytes: [] };
    }
  }
}

function concatJsBytes(chunks) {
  const out = new Uint8Array(chunks.reduce((n, c) => n + c.length, 0));
  let at = 0;
  for (const c of chunks) { out.set(c, at); at += c.length; }
  return out;
}

// The import callable for one `jsffi` field.  `bindings` maps JS names to functions;
// a name it lacks gives a callable that fails at the call, never at instantiation.
function jsffiCallable(host, bindings, field) {
  const { name, params, result } = parseJsField(field);
  const fn = Object.prototype.hasOwnProperty.call(bindings, name) ? bindings[name] : undefined;
  if (typeof fn !== 'function')
    return () => { throw new CapabilityError('FFI', `js binding \`${name}\` is not supplied by this host`); };
  return (...wire) => {
    const { args, arrays } = decodeJsArgs(params, wire, Uint8Array.from(host.pathBuf));
    const lengths = arrays.map((a) => a.length);
    host.pathBuf = [];
    let v;
    let thenable;
    try {
      v = fn(...args);
      thenable = isThenable(v);
    } catch (e) {
      throw new JsBindingError(name, `js binding \`${name}\` threw: ${e && e.message !== undefined ? e.message : String(e)}`);
    }
    // A js binding is synchronous (docs/design/TARGETS-DESIGN.md section 7.6), whatever
    // its result type: the guest cannot wait on a thenable, and a `Unit` result would
    // otherwise drop it unseen.
    if (thenable)
      throw new JsBindingError(name,
        `js binding \`${name}\` returned a thenable (a promise, or a value with a \`then\` method), not ${result}: `
        + 'a js binding must answer synchronously');
    const r = encodeJsResult(name, result, v);
    const back = arrays.map((a, k) => {
      if (a.length !== lengths[k])
        throw new JsBindingError(name,
          `js binding \`${name}\` detached the buffer of an Array Int argument, whose elements are copied back after the call: transfer a copy of it`);
      const b = new Uint8Array(a.length * 8);
      const dv = new DataView(b.buffer);
      for (let i = 0; i < a.length; i++) dv.setBigInt64(i * 8, a[i], true);
      return b;
    });
    host.resultBuf = concatJsBytes([...back, ...r.bytes]);
    return r.wire;
  };
}

// An import object whose every field is built on first read from the field name, so the
// module's own import list is not needed and a binding the module never imports is ignored.
function jsffiImports(host, bindings) {
  const made = new Map();
  return new Proxy({}, {
    get(_, field) {
      if (typeof field !== 'string') return undefined;
      if (!made.has(field)) made.set(field, jsffiCallable(host, bindings, field));
      return made.get(field);
    },
  });
}

// Every `env` import key of `module` must be a key the host installs for real
// (`installedKeys`): a module imports only the keys its reached externs call, so an
// import the host withholds is a program the profile cannot run, refused before
// instantiation instead of left to a stub that throws mid-run.  `host.installed`
// is the set `installedKeys` gives the host's profile or configuration.
export function checkImportKeys(module, host) {
  const missing = [...new Set(WebAssembly.Module.imports(module)
    .filter((i) => i.module === 'env' && !host.installed.has(i.name))
    .map((i) => i.name))];
  // A key some slice owns is that slice withheld: the program needs a capability the
  // profile does not grant, so the refusal names it, as the stub would have at the call.
  for (const k of missing) {
    const slice = Object.keys(SLICES).find((s) => SLICES[s].keys.includes(k));
    if (slice) throw host.withheldError(slice, k);
  }
  if (missing.length > 0)
    throw new HostKeyError(
      `module imports ${missing.map((k) => 'env.' + k).join(', ')}, which no slice of ${host.profile} lists`,
      missing);
}

export function makeImports(profile, opts) { return createHost(profile, opts).imports; }

// Initialization failures reject creation; invocation failures use runProgram's
// outcomes. A refused overlapping entry has not entered the guest.
// With JSPI present the entry of a module that may suspend is
// `WebAssembly.promising(mdk_main)`, awaited, so the imports from
// `host.importsFor(true)` may suspend it.  A suspended run settles the
// same ways a synchronous one ends: an `exit` after a resumption rejects with its
// ExitSignal and a trap with its RuntimeError, both caught below after a flush.  The
// start function runs during instantiation and is never promising, but it runs only
// value initializers that call nothing (a call-bearing one is lazy, forced inside
// main), so it reaches no import that could suspend.
export async function createProgramSession(wasm, host, opts = {}) {
  let entry;
  try {
    const module = wasm instanceof WebAssembly.Module ? wasm : await WebAssembly.compile(wasm);
    const names = WebAssembly.Module.exports(module).map((e) => e.name);
    if (names.includes('mdk_main') && !names.includes('mdk_entry_split'))
      throw new OldEntryShape(opts.oldEntryMessage
        || 'this module was built by an older compiler: its start function runs main itself; rebuild it');
    checkImportKeys(module, host);
    const promising = jspiAvailable() && maySuspend(module, host.importsFor(true));
    const instance = await WebAssembly.instantiate(module, host.importsFor(promising));
    const main = instance.exports.mdk_main;
    entry = typeof main === 'function' ? (promising ? WebAssembly.promising(main) : main) : () => {};
  } catch (e) {
    host.flush();
    throw e;
  }
  let active = false;
  let disposed = false;
  let poisoned = false;
  let liveHost = host;
  return {
    async invokeMain() {
      const refusal = disposed ? 'disposed' : poisoned ? 'poisoned' : active ? 'already running' : null;
      if (refusal) {
        const error = new Error(`program session is ${refusal}`);
        error.name = 'ProgramSessionError';
        return { kind: 'error', error, inProgram: false };
      }
      active = true;
      // Disposal prevents future calls; it cannot preempt a suspended guest.
      const invocationHost = liveHost;
      try {
        await entry();
        invocationHost.flush();
        return { kind: 'done' };
      } catch (e) {
        poisoned = true;
        invocationHost.flush();
        if (e instanceof ExitSignal) return { kind: 'exit', code: e.code };
        return { kind: 'error', error: codedLimit(e), inProgram: true };
      } finally {
        active = false;
      }
    },
    dispose() {
      disposed = true;
      entry = null;
      liveHost = null;
    },
  };
}

// One call uses the same initialization, JSPI entry and flush discipline as a
// persistent session. `inProgram` distinguishes entry errors from initialization.
export async function runProgram(wasm, host, opts = {}) {
  let session;
  try {
    session = await createProgramSession(wasm, host, opts);
    return await session.invokeMain();
  } catch (e) {
    if (e instanceof ExitSignal) return { kind: 'exit', code: e.code };
    return { kind: 'error', error: codedLimit(e), inProgram: false };
  } finally {
    session?.dispose();
  }
}

// One run with both streams buffered.  An error ends in exit code 1 and its message
// follows whatever the program wrote to stderr.
export async function runToResult(module, profile, opts = {}) {
  const sink = bufferSink();
  const host = createHost(profile, { ...opts, sink });
  const r = await runProgram(module, host, opts);
  let stderr = sink.text('stderr');
  let exitCode = 0;
  if (r.kind === 'exit') exitCode = r.code;
  else if (r.kind === 'error') {
    exitCode = 1;
    stderr += `${r.error && r.error.message !== undefined ? r.error.message : String(r.error)}\n`;
  }
  return { stdout: sink.text('stdout'), stderr, exitCode };
}

// The HTTP answer for a result: its stdout, 200 on a clean exit and 500 otherwise.
export function textResponse(result) {
  return new Response(result.stdout, {
    status: result.exitCode === 0 ? 200 : 500,
    headers: { 'content-type': 'text/plain; charset=utf-8' },
  });
}
