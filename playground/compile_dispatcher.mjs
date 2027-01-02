// compile_dispatcher.mjs — one compile at a time in a compiler worker that is kept
// between compiles, so that only the first pays for starting the compiler.
//
// A compile cannot be interrupted from outside, and one that never answers would
// hold the worker for good. So a compile that is no longer wanted takes its worker
// with it, and a new worker is started for the next.
export function createCompileDispatcher({ createWorker }) {
  let worker = null;
  let active = null;
  let disposed = false;
  function start() {
    const next = createWorker();
    worker = next;
    next.onmessage = (event) => {
      if (worker !== next || !active) return;
      const request = active;
      active = null;
      request.resolve({ kind: 'compiled', result: event.data });
    };
    next.onerror = (event) => {
      if (worker !== next) return;
      const request = active;
      drop();
      request?.reject(new Error(event.message || 'compiler-worker error'));
    };
  }
  function drop() {
    const previous = worker;
    worker = active = null;
    previous?.terminate();
  }
  function abandon() {
    if (!active) return;
    const request = active;
    drop();
    request.resolve({ kind: 'cancelled' });
  }
  return {
    request({ runId, source, assets }) {
      if (disposed) return Promise.resolve({ kind: 'cancelled' });
      abandon();
      return new Promise((resolve, reject) => {
        try {
          if (!worker) start();
          active = { runId, resolve, reject };
          worker.postMessage({ source, assets });
        } catch (error) { drop(); reject(error); }
      });
    },
    // Whether there was a compile to cancel.
    cancel(runId) {
      if (active?.runId !== runId) return false;
      abandon();
      try { start(); } catch { /* the next request tries again, and reports it */ }
      return true;
    },
    dispose() {
      disposed = true;
      abandon();
      drop();
    },
  };
}
