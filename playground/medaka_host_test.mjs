// medaka_host_test.mjs — one negative probe per host axis of playground/medaka_host.mjs,
// run through the hosts that consume it (test/wasm/run.js, playground/worker.js).
//
//   node playground/medaka_host_test.mjs      exit 0 all pass, 1 a probe failed, 2 setup
//
// It builds its wasm inputs with the tree's ./medaka (`build --target wasmgc/<profile>`)
// and the wasm emitter from `sh test/wasm/build_wasm_oracle.sh` (MEDAKA_WASM_EMITTER
// overrides test/bin/wasm_emit_modules_main).  MEDAKA_HOST_TEST_RUNJS,
// MEDAKA_HOST_TEST_WORKER and MEDAKA_HOST_TEST_COMPILE point the probes at another
// run.js, worker.js or compile.mjs, which is how a probe is shown red against an older
// host.
import { spawnSync } from 'node:child_process';
import { existsSync, lstatSync, mkdirSync, mkdtempSync, readFileSync, readlinkSync, realpathSync, rmSync, symlinkSync, writeFileSync } from 'node:fs';
import os from 'node:os';
import { dirname, join } from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { createHost, createProgramSession, runProgram, confine, jspiAvailable, CapabilityError, JsBindingError, HostKeyError, MemoryVfs, SLICES, KEY_EXTERN } from './medaka_host.mjs';
import { createAnimationBindings } from './animation_host.mjs';
import { runAnimationProtocolTests, sampleInput } from './animation_protocol_test.mjs';
import { runAnimationHostTests } from './animation_host_test.mjs';
import { runAnimationControllerTests } from './animation_controller_test.mjs';
import { runCanvasRendererTests } from './canvas_renderer_test.mjs';
import { runCompileDispatcherTests } from './compile_dispatcher_test.mjs';

const here = dirname(fileURLToPath(import.meta.url));
const root = dirname(here);
const medaka = join(root, 'medaka');
const emitter = process.env.MEDAKA_WASM_EMITTER || join(root, 'test', 'bin', 'wasm_emit_modules_main');
const runJs = process.env.MEDAKA_HOST_TEST_RUNJS || join(root, 'test', 'wasm', 'run.js');
const NO_JSPI = ['--import', pathToFileURL(join(root, 'test', 'async_jspi_fixtures', 'no_jspi.mjs')).href];
const workerJs = process.env.MEDAKA_HOST_TEST_WORKER || join(here, 'worker.js');
const compileMjs = process.env.MEDAKA_HOST_TEST_COMPILE || join(here, 'compile.mjs');
for (const [what, p] of [['medaka binary', medaka], ['wasm emitter', emitter]])
  if (!existsSync(p)) {
    console.error(`SETUP: no ${what} at ${p} (make medaka; sh test/wasm/build_wasm_oracle.sh)`);
    process.exit(2);
  }

// 20000 lines on each stream: far past the 64 KiB a pipe holds.
const BIG_LINES = 20000;
const BIG_LOOP = String.raw`loop : Int -> <Stdout, Stderr> Unit
loop i =
  if i > ${BIG_LINES} then
    ()
  else
    let _ = putStrLn "stdout line \{i} of the run"
    let _ = ePutStrLn "stderr line \{i}"
    loop (i + 1)

`;
const bigText = (line) => Array.from({ length: BIG_LINES }, (_, i) => line(i + 1) + '\n').join('');

const PROGRAMS = {
  sessionstate: String.raw`counter = Ref 0

main =
  let value = !counter
  counter := value + 1
  println value
`,
  sessionsleep: String.raw`main =
  putStr "before"
  sleepMs 20
  putStrLn " after"
`,
  canvastrap: String.raw`extern canvasBegin : Bool -> <FFI "js/canvas"> Unit
  bind js "medaka_canvas_v1_begin"
extern canvasBackground : Float -> Float -> Float -> Float -> <FFI "js/canvas"> Unit
  bind js "medaka_canvas_v1_background"
extern canvasEnd : Unit -> <FFI "js/canvas"> Unit
  bind js "medaka_canvas_v1_end"

main =
  canvasBegin True
  canvasBackground 0.0 0.0 0.0 1.0
  canvasEnd ()
  ePutStr "canvas-stderr"
  let zero = length [1] - 1
  println (10 / zero)
`,
  exit: 'main =\n  let _ = putStrLn "out-before-exit"\n  let _ = ePutStrLn "err-before-exit"\n  exit 3\n',
  write: 'main =\n  let w = writeFileBytes "probe.bin" (arrayFromList [104, 105, 10])\n'
    + '  let _ = match w\n    Ok _ => putStrLn "write ok"\n    Err e => putStrLn "write err: \\{e}"\n'
    + '  match readFile "probe.bin"\n    Ok s => putStr "read back: \\{s}"\n    Err e => putStrLn "read err: \\{e}"\n',
  read: 'main = match readFile "probe.bin"\n  Ok s => putStr "present: \\{s}"\n  Err e => putStrLn "missing: \\{e}"\n',
  env: 'main = match getEnv "HOME"\n  Some _ => putStrLn "home set"\n  None => putStrLn "home unset"\n',
  entropy: 'main =\n  let a = osEntropyBytes 70000\n  let b = osEntropyBytes 0\n'
    + '  putStrLn "lengths \\{arrayLength a} \\{arrayLength b}"\n'
    + '  putStrLn "negative \\{arrayLength (osEntropyBytes (0 - 1))}"\n',
  exe: 'main = putStrLn "exe \\{executablePath ()}"\n',
  trap: 'main =\n  let _ = putStr "out-partial"\n  let _ = ePutStr "err-partial"\n'
    + '  let z = length [1] - 1\n  println (10 / z)\n',
  hello: 'main = putStrLn "hello"\n',
  temporary: String.raw`import io_error.{IoError, fromHostTextAt}
import temp as T

at : String -> Result String a -> Result IoError a
at path result = mapErr (fromHostTextAt path) result

exercise () = do
  file <- T.createFileIn "."
  filePermissions <- at file (fileMode file)
  () <- at file (writeFile file "sample")
  content <- at file (readFile file)
  () <- at file (removeFile file)
  directory <- T.createDirIn "."
  dirPermissions <- at directory (fileMode directory)
  scoped <- T.withFileIn directory (path => do
    () <- at path (writeFile path "scoped")
    at path (readFile path))
  () <- at directory (removeDir directory)
  Ok (filePermissions, dirPermissions, content, scoped)

main = println (exercise ())
`,
  vfs: String.raw`okErr : Result String a -> String
okErr r = match r
  Ok _ => "Ok"
  Err _ => "Err"

main =
  let _ = putStrLn "write a.txt: \{okErr (writeFileBytes "a.txt" (arrayFromList [120]))}"
  let _ = putStrLn "exists ./a.txt: \{debug (fileExists "./a.txt")}"
  let _ = match readFile "./a.txt"
    Ok s => putStrLn "read ./a.txt: \{s}"
    Err _ => putStrLn "read ./a.txt: Err"
  let _ = putStrLn "read .//a.txt: \{okErr (readFile ".//a.txt")}"
  let _ = putStrLn "write nodir_zz/a.txt: \{okErr (writeFileBytes "nodir_zz/a.txt" (arrayFromList [120]))}"
  let _ = putStrLn "exists nodir_zz/a.txt: \{debug (fileExists "nodir_zz/a.txt")}"
  let _ = putStrLn "exists .: \{debug (fileExists ".")}"
  putStrLn "read .: \{okErr (readFile ".")}"
`,
  fsfam: String.raw`import list.{sort}

okErr : Result String a -> String
okErr r = match r
  Ok _ => "Ok"
  Err _ => "Err"

names : Result String (List String) -> String
names (Ok xs) = "Ok \{sort xs}"
names (Err _) = "Err"

shape : Result String (Int, Bool, Bool, Float) -> String
shape (Ok (size, isDir, isFile, _)) =
  "Ok \{if isFile then intToString size else "-"} \{isDir} \{isFile}"
shape (Err _) = "Err"

main =
  println "write a: \{okErr (writeFile "a.txt" "héllo")}"
  println "write b: \{okErr (writeFile "b.txt" "x")}"
  println "list: \{names (listDir ".")}"
  println "stat a: \{shape (statFile "a.txt")}"
  println "stat root: \{shape (statFile ".")}"
  println "stat missing: \{shape (statFile "zz.txt")}"
  println "rename: \{okErr (rename "a.txt" "c.txt")}"
  println "old name: \{debug (fileExists "a.txt")}"
  println "list: \{names (listDir ".")}"
  println "rename missing: \{okErr (rename "a.txt" "d.txt")}"
  println "write into nodir: \{okErr (writeFile "nodir_zz/a.txt" "x")}"
  println "list nodir: \{names (listDir "nodir_zz")}"
  println "list a file: \{names (listDir "b.txt")}"
`,
  empty: String.raw`okErr : Result String a -> String
okErr r = match r
  Ok _ => "Ok"
  Err _ => "Err"

main =
  println "list: \{okErr (listDir "")}"
  println "stat: \{okErr (statFile "")}"
  println "read: \{okErr (readFile "")}"
  println "exists: \{debug (fileExists "")}"
  println "canon: \{okErr (canonicalizePath "")}"
  println "write: \{okErr (writeFile "" "x")}"
  println "mkdir: \{okErr (makeDir "")}"
`,
  shadow: String.raw`count : List Int -> Int
count args = match args
  [] => 0
  _ :: rest => 1 + count rest

main =
  let listDir = 7
  let getEnv = k => k + 1
  let r = match 5
    rename => rename * 2
  println (count [1, 2, 3] + listDir + getEnv 1 + r)
`,
  jsmissing: 'extern jsMissing : String -> <FFI "js"> String\n  bind js "jsMissing"\n\n'
    + 'main =\n  let _ = println "before"\n  println (jsMissing "x")\n',
  jsthrow: 'extern jsThrow : String -> <FFI "js"> String\n  bind js "jsThrow"\n\n'
    + 'main =\n  let _ = println "before"\n  println (jsThrow "x")\n',
  jsupper: 'extern jsUpper : String -> <FFI "js"> String\n  bind js "jsUpper"\n\n'
    + 'main =\n  let _ = println (jsUpper "abc")\n  exit 3\n',
  jsunitpromise: 'extern jsTick : Unit -> <FFI "js"> Unit\n  bind js "jsTick"\n\n'
    + 'main =\n  let _ = println "before"\n  let _ = jsTick ()\n  println "after"\n',
  // The sleep is 3000 frames deep, after a partial line, and `exit` follows it.
  deepsleep: String.raw`deep n =
  if n == 0 then
    let _ = putStr "mid"
    let _ = sleepMs 30
    let _ = putStrLn " after"
    0
  else
    1 + deep (n - 1)

main =
  let _ = putStrLn "start"
  let _ = putStrLn "depth \{deep 3000}"
  exit 4
`,
  fetchtext: String.raw`show r = match r
  Ok body => "ok: " ++ body
  Err e => "err: " ++ e

main =
  let _ = println (show (fetchText "https://stub.test/ok"))
  let _ = println (show (fetchText "https://stub.test/missing"))
  let _ = println (show (fetchText "https://stub.test/argtype"))
  let _ = println (show (fetchText "https://stub.test/dns"))
  let _ = println (show (fetchText "https://stub.test/odd"))
  println (show (fetchText "https://stub.test/down"))
`,
  fetchschemes: String.raw`show r = match r
  Ok body => "ok: " ++ body
  Err e => "err: " ++ e

try u = println (u ++ " -> " ++ show (fetchText u))

main =
  let _ = try "file:///etc/hostname"
  let _ = try "data:text/plain,hi"
  let _ = try "ftp://stub.test/x"
  let _ = try "blob:http://stub.test/x"
  let _ = try "javascript:alert(1)"
  let _ = try "not a url"
  let _ = try "/relative/path"
  let _ = try "http://stub.test/ok"
  let _ = try "https://stub.test/ok"
  let _ = try "http://127.1/x"
  let _ = try "http://010.0.0.1/"
  let _ = try "http://2130706433/"
  let _ = try "http://0x7f.0.0.1:8080/x"
  let _ = try "http://%31%32%37.0.0.1/"
  let _ = try "http://127.0.0.1./"
  let _ = try "http://u@127.0.0.1:8080/x"
  try "https://stub.test/bare500"
`,
  fetchbounds: String.raw`show r = match r
  Ok body => "ok: " ++ body
  Err e => "err: " ++ e

whole : String -> <Net> String
whole url = show (fetchText url)

below : String -> <Net "https://a.test/pub/*"> String
below rest = show (fetchText ("https://a.test/pub/" ++ rest))

cased : String -> <Net "https://A.test/Pub/*"> String
cased rest = show (fetchText ("https://A.test/Pub/" ++ rest))

main =
  let _ = println (whole "https://b.test/moved")
  let _ = println (below "ok")
  let _ = println (below "moved")
  let _ = println (show (fetchText "https://a.test/exact/moved"))
  let _ = println (cased "ok")
  let _ = println (below "a/../ok")
  let _ = println (below "../ok")
  let _ = println (below "%2e%2E/ok")
  let _ = println (below "..\\ok")
  let _ = println (show (fetchText "https://a.test/exact/%2e%2E/pub/ok"))
  let _ = println (show (fetchText "https://a.test/exact/pub/.. "))
  let _ = println (show (fetchText "https://a.test/exact/pub/.\t.\u{1}"))
  let _ = println (show (fetchText "https://a.test/exact/a..b/.c?next=/../x"))
  let _ = println (below "last")
  let _ = println (below "ok")
  println (whole "https://b.test/ok")
`,
  toplevelfetch: String.raw`page = fetchText "http://127.0.0.1:1/x"

main = match page
  Ok b => println b
  Err e => println e
`,
  workersleep: String.raw`main =
  let _ = println "before"
  let _ = sleepMs 400
  println "after"
`,
  toodeep: String.raw`depth : Int -> Int
depth n = if n == 0 then 0 else 1 + depth (n - 1)

main =
  println "before"
  println (depth 100000000)
`,
  hugearray: String.raw`main =
  println "before"
  println (arrayLength (arrayMake (300 * 1000 * 1000) 0))
`,
  widths: String.raw`main =
  each (n => println (stringConcat (map (i => if i % 7 == 3 then "é" else "a") [0..n]))) [0..=40]
`,
  readers: String.raw`main =
  println (optionOr "-" (readLineOpt ()))
  println (optionOr "-" (readExactly 5))
  println (optionOr "-" (readLineOpt ()))
  print (readAll ())
`,
  bigexit: BIG_LOOP + 'main =\n  let _ = loop 1\n  exit 3\n',
  bigtrap: BIG_LOOP + 'main =\n  let _ = loop 1\n  let z = length [1] - 1\n  println (10 / z)\n',
};

const built = [];
const work = mkdtempSync(join(os.tmpdir(), 'medaka-host-test-'));
function build(name, profile) {
  const src = join(work, name + '.mdk');
  const out = join(work, `${name}.${profile.replace('/', '-')}.wasm`);
  built.push(out);
  writeFileSync(src, PROGRAMS[name]);
  const r = spawnSync(medaka, ['build', '--target', profile, src, '-o', out], {
    env: { ...process.env, MEDAKA_STRICT: '1', MEDAKA_WASM_EMITTER: emitter }, encoding: 'utf8',
  });
  if (r.status !== 0) {
    console.error(`SETUP: build of ${name} for ${profile} failed:\n${r.stdout}${r.stderr}`);
    process.exit(2);
  }
  return out;
}

// The worker module runs here with a stand-in `self`: each run posts into `posted`
// and ends at its 'done' or 'error' message.
let posted = [];
let ended = null;
globalThis.self = {
  postMessage(m) {
    posted.push(m);
    if ((m.type === 'done' || m.type === 'error') && ended) ended();
  },
};
await import(pathToFileURL(workerJs).href);
async function runInWorker(wasmPath) {
  posted = [];
  const done = new Promise((resolve) => { ended = resolve; });
  const bytes = readFileSync(wasmPath);
  self.onmessage({ data: { wasm: bytes.buffer.slice(bytes.byteOffset, bytes.byteOffset + bytes.byteLength), isolated: false } });
  await done;
  ended = null;
  return posted;
}
const streamText = (msgs, type) => msgs.filter((m) => m.type === type).map((m) => m.text).join('');
const last = (msgs) => msgs[msgs.length - 1] || {};

let failed = 0;
let executed = 0;
function check(name, ok, detail) {
  executed++;
  console.log((ok ? 'PASS ' : 'FAIL ') + name);
  if (!ok) { failed++; console.log('     ' + detail); }
}

runAnimationProtocolTests(check);
runAnimationHostTests(check);
runAnimationControllerTests(check);
runCanvasRendererTests(check);
await runCompileDispatcherTests(check);

{
  const wasm = readFileSync(build('sessionstate', 'wasmgc/browser-worker'));
  const host = createHost('wasmgc/browser-worker');
  const session = await createProgramSession(wasm, host);
  const first = session.invokeMain();
  const overlap = await session.invokeMain();
  const initial = await first;
  const second = await session.invokeMain();
  const third = await session.invokeMain();
  check('session: retained state, flushed entries, and overlap refusal',
    [initial, second, third].every((r) => r.kind === 'done')
      && overlap.kind === 'error' && !overlap.inProgram && overlap.error.message.includes('already running')
      && host.sink.text('stdout') === '0\n1\n2\n',
    JSON.stringify({ initial, second, third, overlap: overlap.error?.message, stdout: host.sink.text('stdout') }));
  session.dispose();
  session.dispose();
  const disposed = await session.invokeMain();
  check('session: disposed entry refused and fresh instance resets model',
    disposed.kind === 'error' && !disposed.inProgram && disposed.error.message.includes('disposed')
      && (await runProgram(wasm, host)).kind === 'done' && host.sink.text('stdout') === '0\n1\n2\n0\n',
    JSON.stringify({ disposed: disposed.error?.message, stdout: host.sink.text('stdout') }));
}

{
  const animation = createAnimationBindings();
  const host = createHost('wasmgc/browser-worker', { bindings: animation.bindings });
  const session = await createProgramSession(readFileSync(build('canvastrap', 'wasmgc/browser-worker')), host);
  animation.beginInvocation(sampleInput());
  const trapped = await session.invokeMain();
  if (trapped.kind !== 'done') animation.discard();
  let frame;
  let discarded;
  try { frame = animation.finishInvocation(); } catch (e) { discarded = e; }
  const before = host.sink.text('stderr');
  const poisoned = await session.invokeMain();
  check('session: trap after end discards frame, flushes stderr, and poisons reuse',
    trapped.kind === 'error' && trapped.inProgram && frame === undefined
      && discarded?.message.includes('no entry invocation') && before.includes('canvas-stderr')
      && poisoned.kind === 'error' && !poisoned.inProgram && poisoned.error.message.includes('poisoned')
      && host.sink.text('stderr') === before,
    JSON.stringify({ trapped: trapped.error?.message, discarded: discarded?.message,
      stderr: before, poisoned: poisoned.error?.message }));
  session.dispose();
}

{
  const child = String.raw`
const { createHost, createProgramSession, jspiAvailable } = await import(process.env.MHT_HOST);
const { readFileSync } = await import('node:fs');
const host = createHost('wasmgc/node');
const session = await createProgramSession(readFileSync(process.env.MHT_WASM), host);
const first = session.invokeMain();
const overlap = await session.invokeMain();
const initial = await first;
const second = await session.invokeMain();
session.dispose();
const disposed = await session.invokeMain();
console.log(JSON.stringify({ jspi: jspiAvailable(), initial: initial.kind, second: second.kind,
  overlap: overlap.error?.message, disposed: disposed.error?.message,
  stdout: host.sink.text('stdout'), stderr: host.sink.text('stderr') }));
`;
  const wasm = build('sessionsleep', 'wasmgc/node');
  for (const [mode, flags, expected] of [
    ['enabled', ['--experimental-wasm-jspi'], true], ['unavailable', NO_JSPI, false],
  ]) {
    const r = spawnSync(process.execPath, [...flags, '--input-type=module', '-e', child], {
      env: { ...process.env, MHT_HOST: pathToFileURL(join(here, 'medaka_host.mjs')).href, MHT_WASM: wasm }, encoding: 'utf8',
    });
    let result = {};
    try { result = JSON.parse(r.stdout); } catch {}
    check(`session: JSPI ${mode} preserves sleep, output, overlap and disposal`,
      r.status === 0 && r.stderr === '' && result.jspi === expected
        && result.initial === 'done' && result.second === 'done' && result.stderr === ''
        && result.stdout === 'before after\nbefore after\n'
        && result.overlap?.includes('already running') && result.disposed?.includes('disposed'),
      JSON.stringify({ status: r.status, stdout: r.stdout, stderr: r.stderr }));
  }
}

// (a) WH4 on `exit`: run.js delivers stderr as well as stdout before it exits (#376).
{
  const r = spawnSync(process.execPath, [runJs, build('exit', 'wasmgc/node')], { encoding: 'utf8' });
  check('(a) run.js: stderr survives mdk_exit',
    r.stdout === 'out-before-exit\n' && r.stderr === 'err-before-exit\n' && r.status === 3,
    JSON.stringify({ stdout: r.stdout, stderr: r.stderr, status: r.status }));
}

// (b) WH3 on the worker: a writeFileBytes program links, writes, and reads back (#375).
{
  const msgs = await runInWorker(build('write', 'wasmgc/browser-worker'));
  check('(b) worker: writeFileBytes writes then reads back through the vfs',
    last(msgs).type === 'done' && streamText(msgs, 'stdout') === 'write ok\nread back: hi\n',
    JSON.stringify(msgs));
}

// (c) A withheld slice is a CapabilityError naming the capability, never a LinkError.
{
  const msgs = await runInWorker(build('env', 'wasmgc/node'));
  const m = last(msgs);
  check('(c) worker (browser-worker): getEnv throws CapabilityError naming `env`',
    m.type === 'error' && m.message.includes('getEnv') && m.message.includes('`env` capability'),
    JSON.stringify(msgs));
  const host = createHost('wasmgc/wasi-p2');
  const r = await runProgram(readFileSync(build('hello', 'wasmgc/edge')), host);
  check('(c) wasi-p2: putStr throws CapabilityError naming `stdout`',
    r.kind === 'error' && r.error instanceof CapabilityError && r.error.capability === 'stdout'
      && host.sink.text('stdout') === '',
    JSON.stringify({ kind: r.kind, error: r.error && r.error.message, out: host.sink.text('stdout') }));
}

// (d) WH4 on a trap: buffered stdout is delivered before stderr.  The coded trap line
// ends in a newline, which must not let stderr overtake the partial stdout line.
{
  const msgs = await runInWorker(build('trap', 'wasmgc/browser-worker'));
  const streams = msgs.filter((m) => m.type === 'stdout' || m.type === 'stderr');
  check('(d) worker: a trap flushes stdout, then stderr',
    streams.length >= 2 && streams[0].type === 'stdout' && streams[0].text === 'out-partial'
      && streams[1].type === 'stderr' && streams[1].text.startsWith('err-partial')
      && streams[1].text.includes('E-DIV-ZERO') && last(msgs).type === 'error',
    JSON.stringify(msgs));
  const r = spawnSync('sh', ['-c', '"$0" "$1" "$2" 2>&1', process.execPath, runJs, build('trap', 'wasmgc/node')],
    { encoding: 'utf8' });
  check('(d) run.js: a trap writes stdout, then stderr',
    r.status === 1 && r.stdout.startsWith('out-partialerr-partial') && r.stdout.includes('E-DIV-ZERO'),
    JSON.stringify({ out: r.stdout, status: r.status }));
}

// (e) The worker's vfs belongs to one run: a file the previous run wrote is gone.
{
  await runInWorker(build('write', 'wasmgc/browser-worker'));
  const msgs = await runInWorker(build('read', 'wasmgc/browser-worker'));
  check('(e) worker: the vfs is empty at the start of the next run',
    last(msgs).type === 'done'
      && streamText(msgs, 'stdout') === "missing: ENOENT: no such file or directory, open 'probe.bin'\n",
    JSON.stringify(msgs));
}

// (f) A module importing an `env` key no slice lists is refused before instantiation,
// naming the key, on every host path.  The module is `(import "env" "mdk_fake_key" (func))`.
{
  const name = new TextEncoder().encode('mdk_fake_key');
  const imp = [1, 3, 0x65, 0x6e, 0x76, name.length, ...name, 0, 0];
  const bytes = new Uint8Array([0, 0x61, 0x73, 0x6d, 1, 0, 0, 0, 1, 4, 1, 0x60, 0, 0, 2, imp.length, ...imp]);
  const fake = join(work, 'fake_key.wasm');
  writeFileSync(fake, bytes);
  const host = createHost('wasmgc/node');
  const r = await runProgram(bytes, host);
  check('(f) runProgram: an unknown env key is a HostKeyError naming it',
    r.kind === 'error' && r.error instanceof HostKeyError && r.error.message.includes('env.mdk_fake_key'),
    JSON.stringify({ kind: r.kind, error: r.error && r.error.message }));
  const rr = spawnSync(process.execPath, [runJs, fake], { encoding: 'utf8' });
  check('(f) run.js: the unknown key is named',
    rr.status === 1 && rr.stderr.includes('env.mdk_fake_key') && rr.stderr.includes('wasmgc/node'),
    JSON.stringify({ stderr: rr.stderr, status: rr.status }));
  const msgs = await runInWorker(fake);
  check('(f) worker: the unknown key is named',
    last(msgs).type === 'error' && last(msgs).message.includes('env.mdk_fake_key'),
    JSON.stringify(msgs));
}

// (g) The worker's vfs path model (WASM-SEMANTICS §3): `./a.txt` is `a.txt`, the root
// exists and is a directory, and a write into a directory never created is an Err.  The
// expected text is what the native build of the same program prints.
{
  const msgs = await runInWorker(build('vfs', 'wasmgc/browser-worker'));
  const native = 'write a.txt: Ok\nexists ./a.txt: True\nread ./a.txt: x\nread .//a.txt: Ok\n'
    + 'write nodir_zz/a.txt: Err\nexists nodir_zz/a.txt: False\nexists .: True\nread .: Err\n';
  check('(g) worker: path spellings alias, `.` is a directory, a write needs its directory',
    last(msgs).type === 'done' && streamText(msgs, 'stdout') === native,
    JSON.stringify(msgs));
}

// (h) WH4 through pipes: run.js delivers every byte of both streams on `exit` and on a
// trap, past what a pipe buffers, with the program's exit status (3), and 1 on a trap.
{
  const out = bigText((i) => `stdout line ${i} of the run`);
  const err = bigText((i) => `stderr line ${i}`);
  const piped = { encoding: 'utf8', maxBuffer: 64 * 1024 * 1024 };
  const r = spawnSync(process.execPath, [runJs, build('bigexit', 'wasmgc/node')], piped);
  check('(h) run.js: piped stdout and stderr survive mdk_exit whole',
    r.status === 3 && r.stdout === out && r.stderr === err,
    JSON.stringify({ stdout: r.stdout.length, want: out.length, stderr: r.stderr.length, wantErr: err.length, status: r.status }));
  const t = spawnSync(process.execPath, [runJs, build('bigtrap', 'wasmgc/node')], piped);
  check('(h) run.js: piped stdout and stderr survive a trap whole',
    t.status === 1 && t.stdout === out && t.stderr.startsWith(err) && t.stderr.includes('E-DIV-ZERO'),
    JSON.stringify({ stdout: t.stdout.length, want: out.length, stderr: t.stderr.length, status: t.status }));
}

// (i) compile.mjs names its host when the compiler module imports a key no slice lists.
{
  const { compile } = await import(pathToFileURL(compileMjs).href);
  const name = new TextEncoder().encode('mdk_fake_key');
  const imp = [1, 3, 0x65, 0x6e, 0x76, name.length, ...name, 0, 0];
  const bytes = new Uint8Array([0, 0x61, 0x73, 0x6d, 1, 0, 0, 0, 1, 4, 1, 0x60, 0, 0, 2, imp.length, ...imp]);
  const r = await compile('main = ()\n', { wasm: bytes, stdlib: { runtime: '', core: '' } })
    .catch((e) => ({ threw: String(e && e.message) }));
  const text = JSON.stringify(r);
  check('(i) compile.mjs: the HostKeyError names the compiler host',
    text.includes('env.mdk_fake_key') && text.includes('no slice of the playground compiler host lists'),
    text.slice(0, 400));
}

// (i) A compiler that overflows its stack is reported as a program too deep for the
// browser.  The module's one function, `mdk_main`, calls itself and nothing else.
{
  const { compile } = await import(pathToFileURL(compileMjs).href);
  const section = (id, body) => [id, body.length, ...body];
  const exported = (name, kind, index) => {
    const bytes = new TextEncoder().encode(name);
    return [bytes.length, ...bytes, kind, index];
  };
  const bytes = new Uint8Array([0, 0x61, 0x73, 0x6d, 1, 0, 0, 0,
    ...section(1, [1, 0x60, 0, 0]),
    ...section(3, [1, 0]),
    ...section(7, [2, ...exported('mdk_main', 0, 0), ...exported('mdk_entry_split', 0, 0)]),
    ...section(10, [1, 4, 0, 0x10, 0, 0x0b])]);
  const r = await compile('main = ()\n', { wasm: bytes, stdlib: { runtime: '', core: '' } })
    .catch((e) => ({ threw: String(e && e.message) }));
  const text = JSON.stringify(r);
  check('(i) compile.mjs: a stack overflow says to split the program',
    r.ok === false && text.includes('the compiler ran out of stack on this program')
      && text.includes('medaka build') && !text.includes('compiler trap'),
    text.slice(0, 400));
}

// (j) KEY_EXTERN covers every key a withholdable slice owns alone: a missing row would
// degrade the CapabilityError message to the raw import key.
{
  const alwaysInstalled = new Set(Object.values(SLICES)
    .filter((s) => s.needs.length === 0 && !s.process).flatMap((s) => s.keys));
  const bad = [];
  for (const [name, s] of Object.entries(SLICES))
    for (const k of s.keys) {
      if (alwaysInstalled.has(k)) continue;
      const e = KEY_EXTERN[k];
      if (e === undefined) bad.push(`${name}: ${k} has no KEY_EXTERN row`);
      else if (!/ result$/.test(e) && !(s.externs || []).includes(e))
        bad.push(`${name}: ${k} -> ${e}, not among the slice's externs`);
    }
  check('(j) KEY_EXTERN agrees with SLICES externs', bad.length === 0, bad.join('; '));
}

// (k) Confinement (mdk_judge's port) over a real tree, through the host's import
// surface as a guest calls it: a symlink in the existing prefix, `..` after a
// symlink, a dangling symlink that leaves the element and one that stays in it,
// two directory names that are not UTF-8, the whole
// domain `[]`, a bound frame, and a grant left by a previous call, which the next call
// must not inherit.  The vfs's confinement primitives are run.js's.
{
  const t = realpathSync.native(mkdtempSync(join(os.tmpdir(), 'medaka-confine-')));
  mkdirSync(join(t, 'cfg'));
  mkdirSync(join(t, 'outdir'));
  writeFileSync(join(t, 'secret.txt'), 'top secret');
  writeFileSync(join(t, 'cfg', 'a.txt'), 'granted');
  symlinkSync('../outdir', join(t, 'cfg', 'link'));
  symlinkSync('../nowhere.txt', join(t, 'cfg', 'dangling'));
  symlinkSync('absent.txt', join(t, 'cfg', 'hanging'));
  // Two directories named by the bytes FE and FF, which are not UTF-8, and a symlink to each.
  for (const b of [0xfe, 0xff]) {
    mkdirSync(Buffer.concat([Buffer.from(`${t}/`), Buffer.from([b])]));
    symlinkSync(Buffer.from([0x2e, 0x2e, 0x2f, b]), join(t, 'cfg', b === 0xfe ? 'fe' : 'ff'));
  }
  const vfs = {
    readFile: (p) => readFileSync(p), exists: (p) => existsSync(p), writeFile: (p, b) => writeFileSync(p, b),
    realpath: (b) => realpathSync.native(Buffer.from(b, 'latin1'), { encoding: 'buffer' }).toString('latin1'),
    lexists: (b) => { try { lstatSync(Buffer.from(b, 'latin1')); return true; } catch (e) { return false; } },
    lstatKind: (b) => {
      const st = lstatSync(Buffer.from(b, 'latin1'));
      return st.isSymbolicLink() ? 'link' : st.isDirectory() ? 'dir' : 'other';
    },
    readlinkBytes: (b) => readlinkSync(Buffer.from(b, 'latin1'), { encoding: 'buffer' }).toString('latin1'),
  };
  const cfg = [`${t}/cfg/*`];
  const out = (p) => `${p} is outside the granted authority ["${t}/cfg/*"]`;
  const unresolved = (p) =>
    `${p} cannot be resolved to a real path, so the granted authority ["${t}/cfg/*"] cannot admit it`;
  const fe = [`${t}/cfg/fe/*`];
  const cases = [
    ['a name that is not UTF-8', `${t}/cfg/fe/x.txt`, fe, null],
    ['another name that is not UTF-8', `${t}/cfg/ff/x.txt`, fe,
      `${t}/cfg/ff/x.txt is outside the granted authority ["${t}/cfg/fe/*"]`],
    ['inside', `${t}/cfg/a.txt`, cfg, null],
    ['a new file inside', `${t}/cfg/new.txt`, cfg, null],
    ['a symlink in the prefix', `${t}/cfg/link/x.txt`, cfg, out(`${t}/cfg/link/x.txt`)],
    ['`..` after a symlink', `${t}/cfg/link/../a.txt`, cfg, out(`${t}/cfg/link/../a.txt`)],
    ['a dangling symlink that leaves', `${t}/cfg/dangling`, cfg, out(`${t}/cfg/dangling`)],
    ['a dangling symlink that stays', `${t}/cfg/hanging`, cfg, unresolved(`${t}/cfg/hanging`)],
    ['`..` out of the grant', `${t}/cfg/../secret.txt`, cfg, out(`${t}/cfg/../secret.txt`)],
    ['the whole domain', `${t}/secret.txt`, [], null],
  ];
  const bad = cases.filter(([, p, g, want]) => confine(vfs, p, g, false) !== want)
    .map(([name, p, g]) => `${name}: ${confine(vfs, p, g, false)}`);
  check('(k) confine: a place under an element, as medaka_rt.c mdk_judge', bad.length === 0, bad.join('; '));

  const host = createHost('wasmgc/node', { vfs });
  const env = host.imports.env;
  const bytes = (s) => new TextEncoder().encode(s);
  const grant = (g) => { env.mdk_grant_reset(); for (const e of g) { for (const b of bytes(e)) env.mdk_grant_push(b); env.mdk_grant_push(-1); } };
  const read = (p) => { env.mdk_path_reset(); for (const b of bytes(p)) env.mdk_path_push(b); return env.mdk_read_file(); };
  const text = () => new TextDecoder().decode(host.resultBuf);
  const entry = (p) => {
    grant(cfg);
    env.mdk_path_reset();
    for (const b of bytes(p)) env.mdk_path_push(b);
    return env.mdk_path_entry_exists();
  };
  check('(k) host: entry lookup sees a dangling link and a missing name',
    entry(`${t}/cfg/dangling`) === 1 && entry(`${t}/cfg/missing`) === 0,
    'expected presence only for the existing entry');
  grant([]);
  const first = read(`${t}/secret.txt`);
  const stale = read(`${t}/secret.txt`);
  check('(k) host: a grant serves one call; the next call without one is refused',
    first === 1 && stale === 0 && text().includes('is outside the granted authority'),
    JSON.stringify({ first, stale, text: text() }));
  grant(cfg);
  const pushed = env.mdk_file_bound_enter(0, 1);
  grant([]);
  const underRead = read(`${t}/secret.txt`);
  grant(cfg);
  const reentered = env.mdk_file_bound_enter(0, 0);
  grant(cfg);
  const writeBound = env.mdk_file_bound_enter(1, 0);
  env.mdk_file_bound_exit();
  env.mdk_file_bound_exit();
  grant([]);
  const left = read(`${t}/secret.txt`);
  grant(cfg);
  env.mdk_file_bound_enter(0, 1);
  host.reset();
  grant([]);
  const afterReset = read(`${t}/secret.txt`);
  check('(k) host: a bound frame confines its mode, re-entry adds none, reset clears it',
    pushed === 1 && underRead === 0 && reentered === 0 && writeBound === 1 && left === 1 && afterReset === 1,
    JSON.stringify({ pushed, underRead, reentered, writeBound, left, afterReset }));
  rmSync(t, { recursive: true, force: true });
}

// (l) The directory and metadata externs over the worker's vfs, with the text the
// native build of the same program prints (a listing is sorted by the program, and a
// directory's size, which each host chooses, is not printed).
{
  const msgs = await runInWorker(build('fsfam', 'wasmgc/browser-worker'));
  const native = 'write a: Ok\nwrite b: Ok\nlist: Ok [a.txt, b.txt]\nstat a: Ok 6 False True\n'
    + 'stat root: Ok - True False\nstat missing: Err\nrename: Ok\nold name: False\n'
    + 'list: Ok [b.txt, c.txt]\nrename missing: Err\nwrite into nodir: Err\nlist nodir: Err\nlist a file: Err\n';
  check('(l) worker: writeFile, listDir, statFile and rename over the vfs',
    last(msgs).type === 'done' && streamText(msgs, 'stdout') === native,
    JSON.stringify(msgs));
}

// (m) The vfs mode model: a file made without a mode reads 0o644, a mode given at
// write sticks and survives the file being overwritten without one, and a rename
// carries it; a directory reads 0o755.  rename replaces a file and moves a directory
// with what is under it.
{
  const v = new MemoryVfs([['d/x.txt', new Uint8Array([1])]]);
  const bad = [];
  const eq = (name, got, want) => { if (JSON.stringify(got) !== JSON.stringify(want)) bad.push(`${name}: ${JSON.stringify(got)} != ${JSON.stringify(want)}`); };
  eq('default file mode', v.stat('d/x.txt').mode, 0o644);
  eq('directory mode', v.stat('d').mode, 0o755);
  v.writeFile('new.txt', new Uint8Array([1, 2]), 0o600);
  eq('mode given', v.stat('new.txt').mode, 0o600);
  v.writeFile('new.txt', new Uint8Array([3]));
  eq('overwrite keeps the mode', v.stat('new.txt').mode, 0o600);
  eq('size', v.stat('new.txt').size, 1);
  v.rename('new.txt', 'd/moved.txt');
  eq('rename carries the mode', v.stat('d/moved.txt').mode, 0o600);
  eq('rename removes the source', v.exists('new.txt'), false);
  v.rename('d', 'e');
  eq('directory moves with its entries', v.readdir('e').sort(), ['moved.txt', 'x.txt']);
  eq('old directory gone', v.exists('d/x.txt'), false);
  eq('mode moved with the directory', v.stat('e/moved.txt').mode, 0o600);
  let err = '';
  try { v.rename('e', 'e/inside'); } catch (e) { err = e.message; }
  eq('a directory into itself', err.startsWith('EINVAL'), true);
  err = '';
  try { v.readdir('e/x.txt'); } catch (e) { err = e.message; }
  eq('readdir of a file', err.startsWith('ENOTDIR'), true);
  err = '';
  try { v.stat('nowhere'); } catch (e) { err = e.message; }
  eq('stat of a missing path', err.startsWith('ENOENT'), true);
  // Every call names the errno native does for a path under a file, for a name past
  // NAME_MAX and for a missing one.
  const none = new Uint8Array(0);
  const calls = {
    readFile: (p) => v.readFile(p), realpath: (p) => v.realpath(p), writeFile: (p) => v.writeFile(p, none),
    appendFile: (p) => v.appendFile(p, none), stat: (p) => v.stat(p), readdir: (p) => v.readdir(p),
    renameFrom: (p) => v.rename(p, 'to'), renameTo: (p) => v.rename('e/x.txt', p), unlink: (p) => v.unlink(p),
    isSymlink: (p) => v.isSymlink(p), readlink: (p) => v.readlink(p), symlink: (p) => v.symlink('t', p),
    utimes: (p) => v.utimes(p, 1), chmod: (p) => v.chmod(p, 0o600), fsync: (p) => v.fsync(p),
    mkdir: (p) => v.mkdir(p), createPrivateEntry: (p) => v.createPrivateEntry(p, false), rmdir: (p) => v.rmdir(p),
  };
  for (const [p, want] of [['e/x.txt/sub', 'ENOTDIR'], ['é'.repeat(128), 'ENAMETOOLONG'], ['nowhere/x', 'ENOENT']])
    for (const [name, call] of Object.entries(calls)) {
      let got = 'ok';
      try { call(p); } catch (e) { got = e.message.split(':')[0]; }
      eq(`${name} of ${want}`, got, want);
    }
  v.writeFile('é'.repeat(127), none);
  eq('a name of 254 bytes', v.exists('é'.repeat(127)), true);
  v.unlink('é'.repeat(127));
  v.appendFile('e/moved.txt', new Uint8Array([9]));
  eq('append keeps the mode', v.stat('e/moved.txt').mode, 0o600);
  eq('append grows the file', v.stat('e/moved.txt').size, 2);
  v.appendFile('made.txt', new Uint8Array([4]));
  eq('append creates at the default mode', v.stat('made.txt').mode, 0o644);
  err = '';
  try { v.appendFile('nowhere/x', new Uint8Array([1])); } catch (e) { err = e.message; }
  eq('append into a missing directory', err.startsWith('ENOENT'), true);
  v.unlink('made.txt');
  v.mkdir('mk');
  eq('mkdir adds a directory', v.stat('mk').isDir, true);
  eq('mkdir mode', v.stat('mk').mode, 0o755);
  v.mkdir('mk/inner');
  eq('mkdir under a made directory', v.exists('mk/inner'), true);
  err = '';
  try { v.mkdir('mk'); } catch (e) { err = e.message; }
  eq('mkdir of an existing directory', err.startsWith('EEXIST'), true);
  err = '';
  try { v.mkdir('e/x.txt'); } catch (e) { err = e.message; }
  eq('mkdir over a file', err.startsWith('EEXIST'), true);
  err = '';
  try { v.mkdir('nowhere/sub'); } catch (e) { err = e.message; }
  eq('mkdir under a missing parent', err.startsWith('ENOENT'), true);
  err = '';
  try { v.mkdir('e/x.txt/sub'); } catch (e) { err = e.message; }
  eq('mkdir under a file', err.startsWith('ENOTDIR'), true);
  v.rmdir('mk/inner');
  v.rmdir('mk');
  eq('unlink removes a file', v.exists('made.txt'), false);
  err = '';
  try { v.unlink('e'); } catch (e) { err = e.message; }
  eq('unlink of a directory', err.startsWith('EISDIR'), true);
  err = '';
  try { v.rmdir('e'); } catch (e) { err = e.message; }
  eq('rmdir of a non-empty directory', err.startsWith('ENOTEMPTY'), true);
  err = '';
  try { v.rmdir('e/moved.txt'); } catch (e) { err = e.message; }
  eq('rmdir of a file', err.startsWith('ENOTDIR'), true);
  v.unlink('e/moved.txt');
  v.unlink('e/x.txt');
  v.rmdir('e');
  eq('rmdir removes an empty directory', v.exists('e'), false);
  err = '';
  try { v.rmdir('e'); } catch (e) { err = e.message; }
  eq('rmdir of a missing directory', err.startsWith('ENOENT'), true);
  v.writeFile('f.txt', new Uint8Array([1]));
  let flushed = true;
  try { v.fsync('f.txt'); v.fsync('.'); } catch (e) { flushed = false; }
  eq('fsync of a file and of the root', flushed, true);
  err = '';
  try { v.fsync('missing.txt'); } catch (e) { err = e.message; }
  eq('fsync of a missing path', err.startsWith('ENOENT'), true);
  eq('fileMode reads the stored mode', v.stat('f.txt').mode, 0o644);
  v.writeFile('f.txt', new Uint8Array([2]), 0o600);
  eq('writeFileMode over an existing file sets its mode', v.stat('f.txt').mode, 0o600);
  eq('writeFileMode writes the contents', v.stat('f.txt').size, 1);
  check('(m) MemoryVfs: stored modes (default 0o644), rename, readdir, stat, append, unlink, mkdir, rmdir, fsync, fileMode', bad.length === 0, bad.join('; '));
}

// Private creation checks the whole entry at once and leaves existing bytes alone.
{
  const v = new MemoryVfs([['parent/existing', new Uint8Array([17, 34])]]);
  const host = createHost('wasmgc/node', { vfs: v });
  const env = host.imports.env;
  const bytes = (s) => new TextEncoder().encode(s);
  const create = (path, directory, grants = ['parent/*']) => {
    env.mdk_grant_reset();
    for (const grant of grants) {
      for (const b of bytes(grant)) env.mdk_grant_push(b);
      env.mdk_grant_push(-1);
    }
    env.mdk_path_reset();
    for (const b of bytes(path)) env.mdk_path_push(b);
    return env.mdk_create_private_entry(directory ? 1 : 0);
  };
  const checks = [
    create('parent/new-file', false) === 1,
    v.stat('parent/new-file').mode === 0o600,
    create('parent/new-file', false) === 2,
    create('parent/existing', false) === 2,
    [...v.readFile('parent/existing')].join(',') === '17,34',
    create('parent/new-dir', true) === 1,
    v.stat('parent/new-dir').mode === 0o700,
    create('parent/new-dir', false) === 2,
    create('missing/item', false, ['*']) === 0,
    create('parent/outside', false, ['parent/elsewhere']) === 0,
    create('parent/bad\0name', false) === 0,
  ];
  check('host: exclusive private entries preserve contents and check grants',
    checks.every(Boolean), JSON.stringify(checks));
}

// A name is the bytes the program wrote.  A decoder that drops a leading U+FEFF makes the
// element `\u{feff}*` the whole label and the name `\u{feff}secret.txt` another file; an
// embedder's lookup that stops at a NUL answers for the variable named before it.
{
  const v = new MemoryVfs([['secret.txt', new Uint8Array([83])]]);
  const getEnv = (name) => (name.split('\0')[0] === 'HOME' ? '/h' : undefined);
  const host = createHost('wasmgc/node', { vfs: v, getEnv });
  const env = host.imports.env;
  const bytes = (s) => new TextEncoder().encode(s);
  const named = (path) => { env.mdk_path_reset(); for (const b of bytes(path)) env.mdk_path_push(b); };
  const read = (path, element) => {
    env.mdk_grant_reset();
    for (const b of bytes(element)) env.mdk_grant_push(b);
    env.mdk_grant_push(-1);
    named(path);
    return env.mdk_read_file();
  };
  const variable = (name) => { named(name); return env.mdk_get_env(); };
  const checks = [
    read('secret.txt', 'secret.txt') === 1,
    read('\u{feff}secret.txt', '\u{feff}secret.txt') === 0,
    read('secret.txt', '\u{feff}*') === 0,
    variable('HOME') === 1,
    variable('HOME\0x') === 0,
  ];
  check('host: a leading U+FEFF is part of a name and of a grant element, and no variable is named with a NUL',
    checks.every(Boolean), JSON.stringify(checks));
}

// Exercise the public temporary-entry API through the browser worker.
{
  const messages = await runInWorker(build('temporary', 'wasmgc/browser-worker'));
  check('worker: temporary files and directories have private modes and clean up',
    last(messages).type === 'done'
      && streamText(messages, 'stdout') === 'Ok (384, 448, sample, scoped)\n',
    JSON.stringify(messages));
}

// (n) rename takes two grants on one channel (-2 ends the first) and confines the source
// under the first and the destination under the second, in entry mode, source first; a
// missing second grant refuses.
{
  const v = new MemoryVfs([['a/x.txt', new Uint8Array([1])], ['b/y.txt', new Uint8Array([2])]]);
  const host = createHost('wasmgc/node', { vfs: v });
  const env = host.imports.env;
  const bytes = (s) => new TextEncoder().encode(s);
  const pushGrant = (g) => { for (const e of g) { for (const b of bytes(e)) env.mdk_grant_push(b); env.mdk_grant_push(-1); } };
  const move = (src, dst, gs, gd) => {
    env.mdk_grant_reset(); pushGrant(gs);
    if (gd) { env.mdk_grant_push(-2); pushGrant(gd); }
    env.mdk_path_reset();
    for (const b of [...bytes(src), ...bytes(dst)]) env.mdk_path_push(b);
    const st = env.mdk_rename(bytes(src).length);
    return st === 1 ? 'Ok' : new TextDecoder().decode(host.resultBuf);
  };
  const out = (p, g) => `ENOTCAPABLE: ${p} is outside the granted authority [${g.map((x) => `"${x}"`).join(', ')}]`;
  const got = [
    move('a/x.txt', 'b/z.txt', ['a/*'], ['b/*']),
    move('b/z.txt', 'a/w.txt', ['a/*'], ['b/*']),
    move('b/z.txt', 'a/w.txt', ['b/*'], ['a/*']),
    move('a/w.txt', 'a/w2.txt', ['a/*'], ['b/*']),
    move('a/w.txt', 'b/q.txt', ['a/*'], null),
  ];
  const want = [
    'Ok',
    out('b/z.txt', ['a/*']),
    'Ok',
    out('a/w2.txt', ['b/*']),
    'ENOTCAPABLE: a/w.txt is outside the granted authority: no grant was given',
  ];
  const bad = got.map((g, i) => (g === want[i] ? null : `${i}: ${g} != ${want[i]}`)).filter(Boolean);
  check('(n) host: rename confines each path under its own grant, source first', bad.length === 0, bad.join('; '));
}

// (o) osEntropyBytes and executablePath on wasmgc/node: the requested lengths, a negative
// count refused with native's text, and the path the host was given.
{
  const host = createHost('wasmgc/node', { executablePath: '/abs/x.wasm' });
  const r = await runProgram(readFileSync(build('entropy', 'wasmgc/node')), host);
  check('(o) host: osEntropyBytes gives the requested lengths, then refuses a negative count',
    r.kind === 'error' && host.sink.text('stdout') === 'lengths 70000 0\n'
      && host.sink.text('stderr').includes('osEntropyBytes: length must be non-negative'),
    JSON.stringify({ kind: r.kind, out: host.sink.text('stdout'), err: host.sink.text('stderr') }));
  const h2 = createHost('wasmgc/node', { executablePath: '/abs/x.wasm' });
  await runProgram(readFileSync(build('exe', 'wasmgc/node')), h2);
  check('(o) host: executablePath is the path the host was given',
    h2.sink.text('stdout') === 'exe /abs/x.wasm\n', JSON.stringify(h2.sink.text('stdout')));
}

// (p) The worker's vfs and the empty path: it names nothing, as open(2), access(2) and
// realpath(3) find (the text is what the native build of the same program prints).  The
// root is the working directory, so a relative path and its absolute spelling alias.
{
  const msgs = await runInWorker(build('empty', 'wasmgc/browser-worker'));
  const native = 'list: Err\nstat: Err\nread: Err\nexists: False\ncanon: Err\nwrite: Err\nmkdir: Err\n';
  check('(p) worker: the empty path names no entry',
    last(msgs).type === 'done' && streamText(msgs, 'stdout') === native,
    JSON.stringify(msgs));
  const v = new MemoryVfs([['cfg/a.txt', new Uint8Array([1])]]);
  check('(p) MemoryVfs: `cfg/a.txt` and `/cfg/a.txt` name one entry, `` none',
    v.exists('/cfg/a.txt') && v.exists('cfg/a.txt') && !v.exists(''),
    JSON.stringify([v.exists('/cfg/a.txt'), v.exists('cfg/a.txt'), v.exists('')]));
}

// (q) A bound entered with no grant pushed fails closed: every path of its mode is
// refused until it exits, and the other mode is not confined by it.
{
  const v = new MemoryVfs([['a.txt', new Uint8Array([1])]]);
  const host = createHost('wasmgc/node', { vfs: v });
  const env = host.imports.env;
  const bytes = (s) => new TextEncoder().encode(s);
  const path = (p) => { env.mdk_path_reset(); for (const b of bytes(p)) env.mdk_path_push(b); };
  const text = () => new TextDecoder().decode(host.resultBuf);
  const entered = env.mdk_file_bound_enter(0, 0);
  env.mdk_grant_reset(); path('a.txt');
  const read = env.mdk_read_file();
  const readText = text();
  env.mdk_grant_reset(); path('b.txt'); env.mdk_write_file_reset();
  const write = env.mdk_write_file();
  env.mdk_file_bound_exit();
  env.mdk_grant_reset(); path('a.txt');
  const after = env.mdk_read_file();
  check('(q) host: a bound with no grant refuses its mode until exit',
    entered === 1 && read === 0 && readText === 'ENOTCAPABLE: a.txt is outside the granted authority: no grant was given'
      && write === 1 && after === 1,
    JSON.stringify({ entered, read, readText, write, after }));
}

// (r) A binder named like an extern is no use of it: a parameter `args`, locals `listDir`
// and `getEnv` and an arm binder `rename` import none of their slices, so the program
// runs on the profiles that withhold them.
{
  const host = createHost('wasmgc/edge');
  const r = await runProgram(readFileSync(build('shadow', 'wasmgc/edge')), host);
  check('(r) edge: binders named args, listDir, getEnv and rename need no capability',
    r.kind === 'done' && host.sink.text('stdout') === '22\n',
    JSON.stringify({ kind: r.kind, error: r.error && r.error.message, out: host.sink.text('stdout') }));
  const msgs = await runInWorker(build('shadow', 'wasmgc/browser-worker'));
  check('(r) worker (browser-worker): the same program runs',
    last(msgs).type === 'done' && streamText(msgs, 'stdout') === '22\n', JSON.stringify(msgs));
}

// (s) The `jsffi` slice (docs/spec/WASM-SEMANTICS.md section 3.1).
{
  const upper = { jsUpper: (x) => x.toUpperCase() };
  // a missing binding: the module instantiates, the call is a CapabilityError naming it
  const host = createHost('wasmgc/node');
  const r = await runProgram(readFileSync(build('jsmissing', 'wasmgc/node')), host);
  check('(s1) jsffi: a missing binding is a CapabilityError at the call, after instantiation',
    r.kind === 'error' && r.inProgram && r.error instanceof CapabilityError && r.error.capability === 'FFI'
      && r.error.message === 'js binding `jsMissing` is not supplied by this host'
      && host.sink.text('stdout') === 'before\n',
    JSON.stringify({ kind: r.kind, inProgram: r.inProgram, error: r.error && r.error.message, out: host.sink.text('stdout') }));
  // a supplied jsffi import is not refused by checkImportKeys (runProgram runs it)
  const h2 = createHost('wasmgc/node', { bindings: upper });
  const r2 = await runProgram(readFileSync(build('jsupper', 'wasmgc/node')), h2);
  check('(s2) jsffi: a supplied jsffi import passes checkImportKeys and runs',
    r2.kind === 'exit' && r2.code === 3 && h2.sink.text('stdout') === 'ABC\n',
    JSON.stringify({ kind: r2.kind, code: r2.code, error: r2.error && r2.error.message, out: h2.sink.text('stdout') }));
  // a throwing binding: JsBindingError, stdout flushed first
  const h3 = createHost('wasmgc/node', { bindings: { jsThrow: (x) => { throw new Error('boom: ' + x); } } });
  const r3 = await runProgram(readFileSync(build('jsthrow', 'wasmgc/node')), h3);
  check('(s3) jsffi: a throwing binding is a JsBindingError with stdout flushed first',
    r3.kind === 'error' && r3.error instanceof JsBindingError
      && r3.error.message === 'js binding `jsThrow` threw: boom: x' && h3.sink.text('stdout') === 'before\n',
    JSON.stringify({ kind: r3.kind, error: r3.error && r3.error.message, out: h3.sink.text('stdout') }));
  // an extra binding the module does not import is ignored; one named like an env key
  // lands in jsffi and cannot shadow env (the program's `exit` still reaches mdk_exit)
  const shadow = () => { throw new Error('shadowed env'); };
  const h4 = createHost('wasmgc/node', { bindings: { ...upper, unusedExtra: shadow, mdk_exit: shadow } });
  const envExit = h4.imports.env.mdk_exit;
  const r4 = await runProgram(readFileSync(build('jsupper', 'wasmgc/node')), h4);
  check('(s4) jsffi: an extra binding is ignored and a binding named mdk_exit cannot shadow env',
    r4.kind === 'exit' && r4.code === 3 && h4.imports.env.mdk_exit === envExit
      && h4.imports.env.mdk_exit !== shadow && h4.sink.text('stdout') === 'ABC\n',
    JSON.stringify({ kind: r4.kind, code: r4.code, error: r4.error && r4.error.message }));
}

// (y) An engine limit is the coded line, after what the program wrote: a stack
// overflow, and an array longer than V8 allows (134,217,724 elements).
{
  const deep = spawnSync(process.execPath, [runJs, build('toodeep', 'wasmgc/node')], { encoding: 'utf8' });
  check('(y) run.js: a stack overflow is E-STACK-OVERFLOW',
    deep.status === 1 && deep.stdout === 'before\n'
      && deep.stderr === 'runtime error [E-STACK-OVERFLOW]: stack overflow (recursion too deep)\n',
    JSON.stringify({ status: deep.status, stdout: deep.stdout, stderr: deep.stderr }));
  const msgs = await runInWorker(build('toodeep', 'wasmgc/browser-worker'));
  check('(y) worker: a stack overflow is worded for the browser, once',
    last(msgs).type === 'error' && streamText(msgs, 'stdout') === 'before\n'
      && last(msgs).message.startsWith('stack overflow: recursion too deep for the browser'),
    JSON.stringify(msgs));
  const huge = spawnSync(process.execPath, [runJs, build('hugearray', 'wasmgc/node')], { encoding: 'utf8' });
  check('(y) run.js: an array past the engine limit is E-OUT-OF-MEMORY',
    huge.status === 1 && huge.stdout === 'before\n'
      && huge.stderr === 'runtime error [E-OUT-OF-MEMORY]: out of memory (could not allocate 2400000008 bytes)\n',
    JSON.stringify({ status: huge.status, stdout: huge.stdout, stderr: huge.stderr }));
}

// (z) Text crosses to the host sixteen bytes to a call: every length around that, with
// two-byte characters at every offset, arrives whole.
{
  const want = Array.from({ length: 41 }, (_, n) =>
    Array.from({ length: n }, (_, i) => (i % 7 === 3 ? 'é' : 'a')).join('') + '\n').join('');
  const r = spawnSync(process.execPath, [runJs, build('widths', 'wasmgc/node')], { encoding: 'utf8' });
  check('(z) run.js: a line of every length arrives whole', r.status === 0 && r.stdout === want,
    JSON.stringify({ status: r.status, stdout: r.stdout, stderr: r.stderr }));
}

// (z2) The stdin readers share one buffer, whatever the sizes the source answers in.
{
  const rest = Array.from({ length: 300 }, (_, i) => `row ${i}\n`).join('');
  const input = new TextEncoder().encode('first line\r\n12345tail\n' + rest);
  const want = 'first line\n12345\ntail\n' + rest;
  const bad = [];
  for (const size of [1, 2, 3, 7, 13, 64, 1000, input.length]) {
    let at = 0;
    const h = createHost('wasmgc/node', {
      stdin: () => { const c = input.subarray(at, at + size); at += c.length; return c; },
    });
    const r = await runProgram(readFileSync(build('readers', 'wasmgc/node')), h);
    if (r.kind !== 'done' || h.sink.text('stdout') !== want) bad.push([size, r.kind, h.sink.text('stdout').slice(0, 80)]);
  }
  check('(z2) stdin: a line, a count, a line and the rest, from chunks of any size', bad.length === 0, JSON.stringify(bad));
}

// (t) JSPI (docs/design/WASM-ASYNC-DESIGN.md WA-5) and the synchronous jsffi rule.
// A js binding's thenable is a JsBindingError for every result type, `Unit` included.
{
  const h = createHost('wasmgc/node', { bindings: { jsTick: () => Promise.resolve() } });
  const r = await runProgram(readFileSync(build('jsunitpromise', 'wasmgc/node')), h);
  check('(t1) jsffi: a Unit binding that returns a promise is a JsBindingError at the call',
    r.kind === 'error' && r.error instanceof JsBindingError && r.error.binding === 'jsTick'
      && r.error.message.includes('returned a thenable') && h.sink.text('stdout') === 'before\n',
    JSON.stringify({ kind: r.kind, error: r.error && r.error.message, out: h.sink.text('stdout') }));
  const results = ['Unit', 'String', 'Int', 'Float', 'Bool', 'Char', 'U8', 'U16', 'U32', 'I32', 'U64', 'I64'];
  const thenables = [Promise.resolve(1), { then() {} }, Object.assign(() => 0, { then: () => {} })];
  let answer;
  const hs = createHost('wasmgc/node', { bindings: { jsT: () => answer } });
  const bad = [];
  for (const res of results)
    for (const [i, t] of thenables.entries()) {
      answer = t;
      const want = `js binding \`jsT\` returned a thenable (a promise, or a value with a \`then\` method), not ${res}: `
        + 'a js binding must answer synchronously';
      try {
        hs.imports.jsffi[`jsT:->${res}`]();
        bad.push(`${res} thenable ${i}: accepted`);
      } catch (e) {
        if (!(e instanceof JsBindingError) || e.message !== want) bad.push(`${res} thenable ${i}: ${e && e.message}`);
      }
    }
  // a `then` that is not a function makes no thenable: a Unit result still ignores it
  for (const v of [{ then: 1 }, {}, null]) {
    answer = v;
    try { hs.imports.jsffi['jsT:->Unit'](); } catch (e) { bad.push(`Unit ${JSON.stringify(v)}: ${e.message}`); }
  }
  check('(t1) jsffi: a thenable is refused for every result type; a non-thenable Unit result is ignored',
    bad.length === 0, bad.join('; '));
}
// The JSPI probes run in child processes, with `--experimental-wasm-jspi` and with the
// no_jspi preload (a flagless Node may have JSPI on by default), so
// both modes are measured whichever this process has.  The child runs `deepsleep` on a
// streaming host and records each delivery, plus `timer`: a timeout armed when `mid`
// arrives, which fires inside the sleep only if the guest was suspended, not blocked.
// MHT_SEAM replaces the sleep with a promise-answering import made through the seam.
{
  const child = String.raw`
const { createHost, runProgram, promiseImport, jspiAvailable } = await import(process.env.MHT_HOST);
const { readFileSync } = await import('node:fs');
const events = [];
let armed = false;
const sink = { write(stream, b) {
  const t = Buffer.from(b).toString('utf8');
  events.push(stream + ':' + t);
  if (!armed && t.includes('mid')) { armed = true; setTimeout(() => events.push('timer'), 0); }
} };
const host = createHost('wasmgc/node', { sink, streaming: true });
if (process.env.MHT_SEAM)
  host.imports.env.mdk_sleep_ms = promiseImport('clock', 'mdk_sleep_ms',
    () => new Promise((resolve) => setTimeout(resolve, 1)), jspiAvailable());
const r = await runProgram(readFileSync(process.env.MHT_WASM), host);
await new Promise((resolve) => setTimeout(resolve, 20));
const e = r.error;
console.log(JSON.stringify({ jspi: jspiAvailable(), kind: r.kind, code: r.code, events,
  error: e && { name: e.name, capability: e.capability, message: e.message } }));
`;
  const wasm = build('deepsleep', 'wasmgc/node');
  const hostUrl = pathToFileURL(join(here, 'medaka_host.mjs')).href;
  const runChild = (flags, extra) => {
    const r = spawnSync(process.execPath, [...flags, '--input-type=module', '-e', child], {
      env: { ...process.env, MHT_HOST: hostUrl, MHT_WASM: wasm, ...extra }, encoding: 'utf8',
    });
    try { return JSON.parse(r.stdout); } catch (e) { return { raw: r.stdout + r.stderr, status: r.status }; }
  };
  const ordered = (events) => JSON.stringify(events);
  const seam = runChild(NO_JSPI, { MHT_SEAM: '1' });
  check('(t2) no JSPI: a promise-answering import made through the seam is a CapabilityError naming JSPI',
    seam.jspi === false && seam.kind === 'error' && seam.error && seam.error.name === 'CapabilityError'
      && seam.error.capability === 'clock' && seam.error.message.includes('JSPI'),
    JSON.stringify(seam));
  const jspi = runChild(['--experimental-wasm-jspi'], {});
  check('(t3) JSPI: a sleep 3000 calls deep suspends after flushing the partial line, and output keeps its order',
    jspi.jspi === true && ordered(jspi.events)
      === ordered(['stdout:start\n', 'stdout:mid', 'timer', 'stdout: after\n', 'stdout:depth 3000\n']),
    JSON.stringify(jspi));
  check('(t4) JSPI: mdk_exit after the resumed sleep is { kind: exit } with the program\'s code',
    jspi.kind === 'exit' && jspi.code === 4, JSON.stringify(jspi));
  const plain = runChild(NO_JSPI, {});
  check('(t3) no JSPI: the same sleep blocks (Atomics.wait), so the timeout fires only after the run',
    plain.jspi === false && plain.kind === 'exit' && plain.code === 4 && ordered(plain.events)
      === ordered(['stdout:start\n', 'stdout:mid', 'stdout: after\n', 'stdout:depth 3000\n', 'timer']),
    JSON.stringify(plain));
  const viaRunJs = spawnSync(process.execPath, ['--experimental-wasm-jspi', runJs, wasm], { encoding: 'utf8' });
  check('(t4) run.js under JSPI: the program\'s exit code and every line',
    viaRunJs.status === 4 && viaRunJs.stdout === 'start\nmid after\ndepth 3000\n' && viaRunJs.stderr === '',
    JSON.stringify({ stdout: viaRunJs.stdout, stderr: viaRunJs.stderr, status: viaRunJs.status }));
}

// (u) fetchText on the edge profile: the host's `fetch` is an injected stub, so no network
// is touched.  The edge host needs JSPI to wait on the promise, so the run is a child with
// and without `--experimental-wasm-jspi`.
{
  const child = String.raw`
const { createHost, runProgram, jspiAvailable } = await import(process.env.MHT_HOST);
const { readFileSync } = await import('node:fs');
const fetch = async (url) => {
  if (url.endsWith('/ok')) return { ok: true, status: 200, statusText: 'OK', arrayBuffer: async () => new TextEncoder().encode('hello').buffer };
  if (url.endsWith('/missing')) return { ok: false, status: 404, statusText: 'Not Found' };
  const thrown = (message, code, cause) => Object.assign(new TypeError(message), { code }, cause ? { cause } : {});
  if (url.endsWith('/argtype')) throw thrown('bad', 'ERR_INVALID_ARG_TYPE');
  if (url.endsWith('/dns')) throw thrown('fetch failed', undefined, { code: 'ENOTFOUND' });
  if (url.endsWith('/odd')) throw thrown('odd', 'ERR_SOMETHING_ELSE');
  throw new TypeError('fetch failed');
};
const host = createHost('wasmgc/edge', { fetch });
const r = await runProgram(readFileSync(process.env.MHT_WASM), host);
const e = r.error;
console.log(JSON.stringify({ jspi: jspiAvailable(), kind: r.kind, out: host.sink.text('stdout'),
  error: e && { name: e.name, message: e.message } }));
`;
  const wasm = build('fetchtext', 'wasmgc/edge');
  const hostUrl = pathToFileURL(join(here, 'medaka_host.mjs')).href;
  const runChild = (flags) => {
    const r = spawnSync(process.execPath, [...flags, '--input-type=module', '-e', child], {
      env: { ...process.env, MHT_HOST: hostUrl, MHT_WASM: wasm }, encoding: 'utf8',
    });
    try { return JSON.parse(r.stdout); } catch (e) { return { raw: r.stdout + r.stderr, status: r.status }; }
  };
  const jspi = runChild(['--experimental-wasm-jspi']);
  check('(u1) JSPI: fetchText answers Ok body for a 200, Err "404 Not Found" for a 404 and a token-first Err for a rejection (ERR_INVALID_ARG_* is EINVAL, ENOTFOUND is EAI_NONAME, any other code EUNKNOWN)',
    jspi.jspi === true && jspi.kind === 'done'
      && jspi.out === 'ok: hello\nerr: 404 Not Found\nerr: EINVAL: bad\nerr: EAI_NONAME: fetch failed\nerr: EUNKNOWN: odd\nerr: EUNKNOWN: fetch failed\n',
    JSON.stringify(jspi));
  const plain = runChild(NO_JSPI);
  check('(u2) no JSPI: fetchText is a CapabilityError naming JSPI',
    plain.jspi === false && plain.kind === 'error' && plain.error && plain.error.name === 'CapabilityError'
      && plain.error.message.includes('JSPI'),
    JSON.stringify(plain));
}

// (v) fetchText refuses every scheme but http and https before `fetch` is called, and an
// empty statusText leaves the bare status.  The stub records each call it receives.
{
  const child = String.raw`
const { createHost, runProgram } = await import(process.env.MHT_HOST);
const { readFileSync } = await import('node:fs');
const calls = [];
const fetch = async (url) => {
  calls.push(url);
  if (url.endsWith('/bare500')) return { ok: false, status: 500, statusText: '' };
  return { ok: true, status: 200, statusText: 'OK', arrayBuffer: async () => new TextEncoder().encode('hello').buffer };
};
const host = createHost('wasmgc/edge', { fetch });
const r = await runProgram(readFileSync(process.env.MHT_WASM), host);
console.log(JSON.stringify({ kind: r.kind, out: host.sink.text('stdout'), calls }));
`;
  const wasm = build('fetchschemes', 'wasmgc/edge');
  const hostUrl = pathToFileURL(join(here, 'medaka_host.mjs')).href;
  const r = spawnSync(process.execPath, ['--experimental-wasm-jspi', '--input-type=module', '-e', child], {
    env: { ...process.env, MHT_HOST: hostUrl, MHT_WASM: wasm }, encoding: 'utf8',
  });
  let got;
  try { got = JSON.parse(r.stdout); } catch (e) { got = { raw: r.stdout + r.stderr }; }
  const refused = (u, why) => `${u} -> err: EINVAL: fetchText: unsupported URL ${why}\n`;
  const disguised = (u, address) => `${u} -> err: EINVAL: fetchText: the host of ${JSON.stringify(u)} is the address ${address} under another spelling: write four decimal numbers from 0 to 255 with no leading zeros\n`;
  const want = refused('file:///etc/hostname', 'scheme "file:" (only http and https)')
    + refused('data:text/plain,hi', 'scheme "data:" (only http and https)')
    + refused('ftp://stub.test/x', 'scheme "ftp:" (only http and https)')
    + refused('blob:http://stub.test/x', 'scheme "blob:" (only http and https)')
    + refused('javascript:alert(1)', 'scheme "javascript:" (only http and https)')
    + refused('not a url', '"not a url" (only absolute http and https URLs)')
    + refused('/relative/path', '"/relative/path" (only absolute http and https URLs)')
    + 'http://stub.test/ok -> ok: hello\nhttps://stub.test/ok -> ok: hello\n'
    + disguised('http://127.1/x', '127.0.0.1')
    + disguised('http://010.0.0.1/', '8.0.0.1')
    + disguised('http://2130706433/', '127.0.0.1')
    + disguised('http://0x7f.0.0.1:8080/x', '127.0.0.1')
    + disguised('http://%31%32%37.0.0.1/', '127.0.0.1')
    + disguised('http://127.0.0.1./', '127.0.0.1')
    + 'http://u@127.0.0.1:8080/x -> ok: hello\n'
    + 'https://stub.test/bare500 -> err: 500\n';
  check('(v1) fetchText: only http(s) URLs reach fetch; others are Err naming the scheme; an address under another spelling is Err naming the address; empty statusText gives the bare status',
    got.kind === 'done' && got.out === want
      && JSON.stringify(got.calls) === JSON.stringify(['http://stub.test/ok', 'https://stub.test/ok', 'http://u@127.0.0.1:8080/x', 'https://stub.test/bare500']),
    JSON.stringify(got));
}

// (v2) fetchText under a `Net` bound: a request that a grant or bound limits does not follow
// a redirect, and one with no limit is made as before.  The checker refuses a program whose
// URL text leaves its bound, so the stub enters a bound of its own around the last two calls:
// neither may reach `fetch`.  Nor may a URL that begins as its bound does and that `fetch`
// would resolve outside it.
{
  const child = String.raw`
const { createHost, runProgram } = await import(process.env.MHT_HOST);
const { readFileSync } = await import('node:fs');
const calls = [];
const fetch = async (url, init) => {
  calls.push(url + ' ' + (init ? init.redirect : 'default'));
  if (url.endsWith('/moved') && init) return { ok: false, status: 302, statusText: 'Found' };
  if (url.endsWith('/last')) host.bounds.unshift({ kind: 3, grant: ['https://c.test/*'], active: true, fixed: [] });
  return { ok: true, status: 200, statusText: 'OK', arrayBuffer: async () => new TextEncoder().encode('hello').buffer };
};
const host = createHost('wasmgc/edge', { fetch });
const r = await runProgram(readFileSync(process.env.MHT_WASM), host);
console.log(JSON.stringify({ kind: r.kind, out: host.sink.text('stdout'), calls }));
`;
  const wasm = build('fetchbounds', 'wasmgc/edge');
  const r = spawnSync(process.execPath, ['--experimental-wasm-jspi', '--input-type=module', '-e', child], {
    env: { ...process.env, MHT_HOST: pathToFileURL(join(here, 'medaka_host.mjs')).href, MHT_WASM: wasm }, encoding: 'utf8',
  });
  let got;
  try { got = JSON.parse(r.stdout); } catch (e) { got = { raw: r.stdout + r.stderr }; }
  const redirected = (u) => `err: ENOTCAPABLE: ${u} redirects, and the granted authority does not cover where to\n`;
  const outside = (u, bound) => `err: ENOTCAPABLE: ${u} is outside the granted authority ["${bound}"]\n`;
  const moved = (u, to, bound) => `err: ENOTCAPABLE: ${u}, which is requested as ${to}, is outside the granted authority ["${bound}"]\n`;
  const climbs = ['../ok', '%2e%2E/ok', '..\\ok'].map((rest) => moved('https://a.test/pub/' + rest, 'https://a.test/ok', 'https://a.test/pub/*'));
  // An exact element names its text: a literal whose path the request would resolve
  // to another is refused under the grant that is that literal.
  const literal = 'https://a.test/exact/%2e%2E/pub/ok';
  const ended = ['https://a.test/exact/pub/.. ', 'https://a.test/exact/pub/.\t.\u0001'];
  check('(v2) fetchText: a bounded request follows no redirect, an unbounded one is made as before, a bound around the call refuses it before fetch, and a literal the request would resolve to another path is not its own grant',
    got.kind === 'done'
      && got.out === 'ok: hello\nok: hello\n' + redirected('https://a.test/pub/moved') + redirected('https://a.test/exact/moved')
        + 'ok: hello\nok: hello\n' + climbs.join('')
        + moved(literal, 'https://a.test/pub/ok', literal)
        // A URL parser drops the spaces and control characters at either end, and
        // every tab, before it reads a segment.
        + ended.map((u) => `err: ENOTCAPABLE: ${u}, which is requested as https://a.test/exact/, is outside the granted authority ["${u}"]\n`).join('')
        + 'ok: hello\n'
        + 'ok: hello\n' + outside('https://a.test/pub/ok', 'https://c.test/*') + outside('https://b.test/ok', 'https://c.test/*')
      && JSON.stringify(got.calls) === JSON.stringify(['https://b.test/moved default', 'https://a.test/pub/ok manual',
        'https://a.test/pub/moved manual', 'https://a.test/exact/moved manual', 'https://A.test/Pub/ok manual', 'https://a.test/pub/a/../ok manual',
        'https://a.test/exact/a..b/.c?next=/../x manual', 'https://a.test/pub/last manual']),
    JSON.stringify(got));
}

// (w) a top-level value that suspends is refused at build (T-TOPLEVEL-EFFECT); the error names the binding.
{
  const src = join(work, 'toplevelfetch.mdk');
  writeFileSync(src, PROGRAMS.toplevelfetch);
  const r = spawnSync(medaka, ['build', '--target', 'wasmgc/edge', src, '-o', join(work, 'toplevelfetch.wasm')], {
    env: { ...process.env, MEDAKA_STRICT: '1', MEDAKA_WASM_EMITTER: emitter }, encoding: 'utf8',
  });
  const text = r.stdout + r.stderr;
  check('(w) a top-level fetchText is refused at build, naming the top-level value and the empty-row rule',
    r.status !== 0 && text.includes('top-level value `page` performs')
      && text.includes('must have an empty effect row') && text.includes('call `page ()`'),
    JSON.stringify({ status: r.status, text }));
}

// (x) the worker's sleep takes its time and none of the CPU's, with JSPI (a timer) and
// without (Atomics.wait).  A sleep that returned at once, or that spun until the deadline,
// prints the same text, so the child reads the clock and its own CPU time at each line.
// The sleep is 400 ms; half of that is far above what a waiting process uses and below
// what a spinning one does.
{
  const child = String.raw`
const { readFileSync } = await import('node:fs');
const { jspiAvailable } = await import(process.env.MHT_HOST);
const at = {};
let text = '';
let ended;
const end = new Promise((resolve) => { ended = resolve; });
globalThis.self = { postMessage(m) {
  if (m.type === 'stdout') {
    text += m.text;
    for (const word of ['before', 'after'])
      if (!at[word] && text.includes(word)) at[word] = { wall: performance.now(), cpu: process.cpuUsage() };
  }
  if (m.type === 'done' || m.type === 'error') ended(m);
} };
await import(process.env.MHT_WORKER);
const bytes = readFileSync(process.env.MHT_WASM);
self.onmessage({ data: { wasm: new Uint8Array(bytes).buffer, isolated: true } });
const last = await end;
const cpu = (u) => (u.user + u.system) / 1000;
console.log(JSON.stringify({ jspi: jspiAvailable(), last: last.type, message: last.message, text,
  wall: at.after && at.after.wall - at.before.wall, cpu: at.after && cpu(at.after.cpu) - cpu(at.before.cpu) }));
`;
  const wasm = build('workersleep', 'wasmgc/browser-worker');
  for (const [mode, flags, jspi] of [['JSPI', ['--experimental-wasm-jspi'], true], ['no JSPI', NO_JSPI, false]]) {
    const r = spawnSync(process.execPath, [...flags, '--input-type=module', '-e', child], {
      env: { ...process.env, MHT_HOST: pathToFileURL(join(here, 'medaka_host.mjs')).href,
        MHT_WORKER: pathToFileURL(workerJs).href, MHT_WASM: wasm }, encoding: 'utf8',
    });
    let got;
    try { got = JSON.parse(r.stdout); } catch (e) { got = { raw: r.stdout + r.stderr }; }
    check(`(x) ${mode}: a 400 ms sleep in worker.js lasts 400 ms and does not spin`,
      got.jspi === jspi && got.last === 'done' && got.text === 'before\nafter\n'
        && got.wall >= 395 && got.cpu < 200,
      JSON.stringify(got));
  }
}

// Report only: slices no module built above imports a key of.
{
  const imported = new Set();
  for (const f of built)
    for (const i of WebAssembly.Module.imports(new WebAssembly.Module(readFileSync(f))))
      if (i.module === 'env') imported.add(i.name);
  const unused = Object.entries(SLICES)
    .filter(([, s]) => !s.keys.some((k) => imported.has(k))).map(([n]) => n);
  console.log(`unused slices (no probe module imports a key): ${unused.join(', ') || 'none'}`);
  console.log(`JSPI in this process (in-process runs use a promising entry): ${jspiAvailable()}`);
}

rmSync(work, { recursive: true, force: true });
console.log(`${executed} probes executed`);
console.log(failed ? `${failed} probe(s) failed` : 'all probes pass');
process.exit(failed ? 1 : 0);
