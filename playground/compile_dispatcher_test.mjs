import assert from 'node:assert/strict';
import { createCompileDispatcher } from './compile_dispatcher.mjs';

export async function runCompileDispatcherTests(check) {
  const workers = [];
  const dispatcher = createCompileDispatcher({ createWorker() {
    const worker = { sent: [], terminated: false, postMessage(m) { this.sent.push(m.source); }, terminate() { this.terminated = true; } };
    workers.push(worker);
    return worker;
  } });
  const answer = (worker, wasm) => worker.onmessage({ data: { wasm } });
  try {
    const a = dispatcher.request({ runId: 1, source: 'A' });
    answer(workers[0], 'A');
    assert.deepEqual(await a, { kind: 'compiled', result: { wasm: 'A' } });
    assert.equal(dispatcher.cancel(1), false);
    const b = dispatcher.request({ runId: 2, source: 'B' });
    answer(workers[0], 'B');
    assert.equal((await b).result.wasm, 'B');
    assert.deepEqual([workers.length, workers[0].sent], [1, ['A', 'B']]);
    check('compiles that answer share one worker, and a Stop after the answer leaves it running', true);

    // A worker that never answers.
    const c = dispatcher.request({ runId: 3, source: 'C' });
    assert.equal(dispatcher.cancel(3), true);
    assert.deepEqual(await c, { kind: 'cancelled' });
    assert.equal(workers[0].terminated, true);
    assert.equal(workers.length, 2);
    const d = dispatcher.request({ runId: 4, source: 'D' });
    answer(workers[0], 'late C');
    assert.deepEqual(workers[1].sent, ['D']);
    answer(workers[1], 'D');
    assert.equal((await d).result.wasm, 'D');
    check('Stop ends a compile that never answers, and the next one has a new worker', true);

    const e = dispatcher.request({ runId: 5, source: 'E' });
    const f = dispatcher.request({ runId: 6, source: 'F' });
    assert.equal((await e).kind, 'cancelled');
    assert.equal(workers[1].terminated, true);
    assert.deepEqual(workers[2].sent, ['F']);
    assert.equal(dispatcher.cancel(5), false);
    answer(workers[2], 'F');
    assert.equal((await f).result.wasm, 'F');
    check('a new request does not wait for the compile before it', true);

    const g = dispatcher.request({ runId: 7, source: 'G' });
    const rejected = assert.rejects(g, /broken worker/);
    workers[2].onerror({ message: 'broken worker' });
    await rejected;
    const h = dispatcher.request({ runId: 8, source: 'H' });
    answer(workers[2], 'old worker');
    assert.equal(workers.length, 4);
    dispatcher.dispose();
    assert.equal((await h).kind, 'cancelled');
    answer(workers[3], 'disposed worker');
    assert.equal(workers[3].terminated, true);
    check('a worker that fails rejects its request, and replacement and disposal ignore late answers', true);
  } catch (error) { check('compile dispatcher', false, error.stack); }
  finally { dispatcher.dispose(); }
}
