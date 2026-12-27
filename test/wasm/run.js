#!/usr/bin/env node
// WasmGC runner — `node test/wasm/run.js <module.wasm>`: instantiate a module on the
// wasmgc/node host profile, run it, and write what it wrote.  `(start $__init)` runs
// the value-binding prologue during instantiation; the program itself runs when the
// host calls the `mdk_main` export.  The hand-written test/wasm/w1_add.wat predates
// that entry and runs in its start function, so a module without the export is only
// instantiated.
//
// The import object, the shims behind it and the flush discipline are
// playground/medaka_host.mjs (docs/spec/WASM-SEMANTICS.md WH3/WH4).  This file
// supplies only the Node side of the profile: the real filesystem, process.env,
// MDK_ARGS as argv, and process stdout/stderr.  Each of those is handed to the host only
// when the selected profile installs the slice it feeds, so a profile that withholds a
// capability (wasmgc/edge: files, env, stdin, args) gets the host's CapabilityError, not
// a Node-backed answer.  Every byte the module writes is
// accumulated and written when the run ends, stdout before stderr.
//
// The node process's own flags choose the sleep: under `node --experimental-wasm-jspi`
// (or any engine with JSPI) the host runs `mdk_main` as a promising entry and a sleep
// suspends it on a timer; without JSPI a sleep blocks in `Atomics.wait`.  The host
// detects which (`jspiAvailable`), so this file takes no option for it.
//
// A `js` binding (docs/spec/WASM-SEMANTICS.md section 3.1) is supplied by a bindings
// module: `node run.js <module.wasm> [bindings.mjs]`, or MEDAKA_JSFFI_BINDINGS=<path>.
// Its named exports are the JS functions; a module that imports a binding it lacks
// fails at the call.
//
// The profile is `--profile <name>` before the module path, else MEDAKA_WASM_PROFILE,
// else wasmgc/node; a name the host does not know is a usage error.  JSPI is the node
// process's own flag: `node --experimental-wasm-jspi run.js --profile wasmgc/edge x.wasm`.
//
// Exit codes: the program's `exit` code; 0 on completion; 1 on a trap, a failed
// instantiation or a module built by an older compiler; 2 on a usage error.  A run
// ends by setting `process.exitCode`, never `process.exit`: a write to a pipe past
// its buffer is still queued when the flush returns, and `process.exit` drops it.
const fs = require('fs');
const nodePath = require('path');
const { pathToFileURL } = require('url');
const argv = process.argv.slice(2);
let profile = process.env.MEDAKA_WASM_PROFILE || 'wasmgc/node';
if (argv[0] === '--profile') {
  if (argv.length < 2) { console.error('usage: run.js [--profile <name>] <module.wasm> [bindings.mjs]'); process.exit(2); }
  profile = argv[1];
  argv.splice(0, 2);
}
const path = argv[0];
if (!path) { console.error('usage: run.js [--profile <name>] <module.wasm> [bindings.mjs]'); process.exit(2); }
const bytes = fs.readFileSync(path);
// The wasm binary magic `\0asm`: a source file or a .wat passed by mistake fails here,
// before the engine reports it as a framing error.
const WASM_MAGIC = [0x00, 0x61, 0x73, 0x6d];
if (bytes.length < 4 || WASM_MAGIC.some((b, i) => bytes[i] !== b)) {
  console.error(`run.js: ${path} is not a wasm module (bad magic)`);
  process.exit(2);
}
const hostUrl = pathToFileURL(nodePath.join(__dirname, '..', '..', 'playground', 'medaka_host.mjs')).href;

// The file source: Node fs.  A failure's message is the guest's Err text.
const vfs = {
  readFile: (p) => fs.readFileSync(p),   // -> Buffer; throws on missing/unreadable
  exists: (p) => fs.existsSync(p),
  // throws on unwritable path.  A given mode is set on the open file before the first
  // byte, so neither the umask nor an existing file's mode can widen it.
  writeFile: (p, buf, mode) => {
    if (mode === undefined) { fs.writeFileSync(p, buf); return; }
    const fd = fs.openSync(p, 'w', mode);
    try { fs.fchmodSync(fd, mode); fs.writeFileSync(fd, buf); } finally { fs.closeSync(fd); }
  },
  appendFile: (p, buf) => fs.appendFileSync(p, buf), // creates the file when absent
  // stat(2) following links; the time is seconds with their fraction, as st_mtim
  stat: (p) => {
    const st = fs.statSync(p);
    return { size: st.size, isDir: st.isDirectory(), isFile: st.isFile(), mtime: st.mtimeMs / 1000, mode: st.mode & 0o7777 };
  },
  readdir: (p) => fs.readdirSync(p),
  rename: (a, b) => fs.renameSync(a, b),
  createPrivateEntry: (p, directory) => {
    if (directory) {
      try { fs.mkdirSync(p, 0o700); }
      catch (e) { if (e.code === 'EEXIST') return false; throw e; }
      return true;
    }
    let fd;
    try { fd = fs.openSync(p, 'wx', 0o600); }
    catch (e) { if (e.code === 'EEXIST') return false; throw e; }
    try { fs.closeSync(fd); }
    catch (e) {
      try { fs.unlinkSync(p); } catch (_) { /* Preserve the close failure. */ }
      throw e;
    }
    return true;
  },
  // readlink(2): the text the link holds
  readlink: (p) => fs.readlinkSync(p),
  // symlink(2): the target is stored as written and never resolved
  symlink: (target, p) => fs.symlinkSync(target, p),
  // utimensat(2) following links: access and modification time, in seconds with their fraction
  utimes: (p, seconds) => fs.utimesSync(p, seconds, seconds),
  // lstat(2): whether the entry itself is a link, a dangling one included
  isSymlink: (p) => fs.lstatSync(p).isSymbolicLink(),
  // chmod(2) on the entry itself, never a link's target
  chmod: (p, mode) => {
    if (fs.lstatSync(p).isSymbolicLink()) {
      const e = new Error(`EOPNOTSUPP: operation not supported on socket, chmod '${p}'`);
      e.code = 'EOPNOTSUPP';
      throw e;
    }
    fs.chmodSync(p, mode);
  },
  // mkdtemp(3) under `base`; the path is made absolute
  // The prefix is the start of the new name, joined as text: `path.join` would read a
  // prefix of `..` or `.` as a step and make the directory outside `base`.
  mkdtemp: (base, prefix) => nodePath.resolve(fs.mkdtempSync(`${base}/${prefix}`)),
  mkdir: (p) => fs.mkdirSync(p, 0o755),
  unlink: (p) => fs.unlinkSync(p),   // a link is removed itself, not its target
  rmdir: (p) => fs.rmdirSync(p),
  // a file or a directory: open it read-only, flush, close
  fsync: (p) => { const fd = fs.openSync(p, 'r'); try { fs.fsyncSync(fd); } finally { fs.closeSync(fd); } },
  // confinement's primitives: realpath(3), and whether lstat(2) succeeds, over
  // byte strings (one char per byte), so a name that is not UTF-8 keeps its bytes.
  // On Linux the canonical name of a path through `/proc/<pid>/root` can name another
  // file than the one the path reaches, so realpath compares the two.
  realpath: (b) => {
    const path = Buffer.from(b, 'latin1');
    const name = fs.realpathSync.native(path, { encoding: 'buffer' });
    const [reached, named] = [path, name].map((p) => fs.statSync(p, { bigint: true }));
    if (reached.dev !== named.dev || reached.ino !== named.ino)
      throw new Error('EXDEV: cross-device link not permitted, realpath');
    return name.toString('latin1');
  },
  lexists: (b) => { try { fs.lstatSync(Buffer.from(b, 'latin1')); return true; } catch (e) { return false; } },
  // lstat(2) and readlink(2) over byte strings, for the host's walk.
  lstatKind: (b) => {
    const st = fs.lstatSync(Buffer.from(b, 'latin1'));
    return st.isSymbolicLink() ? 'link' : st.isDirectory() ? 'dir' : 'other';
  },
  readlinkBytes: (b) => fs.readlinkSync(Buffer.from(b, 'latin1'), { encoding: 'buffer' }).toString('latin1'),
};
// fd 0, blocking: a read that would block (EAGAIN on a non-blocking pipe) is retried,
// and zero bytes is end of input.
const stdin = () => {
  const b = Buffer.alloc(65536);
  for (;;) {
    try { return b.subarray(0, fs.readSync(0, b, 0, b.length, null)); }
    catch (e) {
      if (e.code === 'EOF') return new Uint8Array(0);
      if (e.code !== 'EAGAIN') throw e;
      Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, 2);
    }
  }
};
const args = (process.env.MDK_ARGS ? process.env.MDK_ARGS.split(' ') : []);
let wroteStderr = false;
const sink = {
  write(stream, b) {
    if (stream === 'stderr') wroteStderr = true;
    // stdout is written as raw bytes: a UTF-8 decode would replace NUL, 0x80 and 0xFF.
    // Buffer.from copies the view, since an async pipe write may outlive it.
    if (stream === 'stdout') process.stdout.write(Buffer.from(b));
    else process.stderr.write(Buffer.from(b).toString('utf8'));
  },
};

const bindingsPath = argv[1] || process.env.MEDAKA_JSFFI_BINDINGS;

import(hostUrl).then(async ({ createHost, runProgram, OldEntryShape, EngineLimitError, PROFILES, profileSlices }) => {
  if (!PROFILES[profile]) {
    console.error(`run.js: unknown profile \`${profile}\` (known: ${Object.keys(PROFILES).join(', ')})`);
    process.exitCode = 2;
    return;
  }
  const granted = profileSlices(profile);
  // An own entry only: `process.env.toString` is a function of every object.
  const getEnv = (n) => (Object.hasOwn(process.env, n) ? process.env[n] : undefined);
  const wired = { vfs, args, getEnv, stdin };
  const wire = { vfs: 'fs', args: 'args', getEnv: 'env', stdin: 'stdin' };
  const node = Object.fromEntries(Object.keys(wired).filter((k) => granted.includes(wire[k])).map((k) => [k, wired[k]]));
  const bindings = bindingsPath ? await import(pathToFileURL(nodePath.resolve(bindingsPath)).href) : {};
  const host = createHost(profile, { bindings, ...node, executablePath: nodePath.resolve(path), sink });
  const r = await runProgram(bytes, host);
  if (r.kind === 'exit') { process.exitCode = r.code; return; }
  if (r.kind === 'error') {
    const e = r.error;
    process.exitCode = 1;
    if (e instanceof OldEntryShape) { process.stderr.write('error: ' + e.message + '\n'); return; }
    // An engine limit writes nothing itself, whatever the program wrote before it.
    if (e instanceof EngineLimitError) { process.stderr.write(e.message + '\n'); return; }
    // A Medaka runtime trap streams a coded `runtime error [E-CODE]: …` line to stderr
    // before its `unreachable`; that line, already written by the flush, is the report.
    // Without one, surface the engine's message.
    if (!wroteStderr)
      process.stderr.write((r.inProgram ? 'runtime error: ' : 'instantiate failed: ') + (e && e.message ? e.message : String(e)) + '\n');
  }
}).catch((e) => {
  process.stderr.write('run.js: ' + (e && e.stack ? e.stack : String(e)) + '\n');
  process.exitCode = 1;
});
