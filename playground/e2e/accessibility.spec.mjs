// accessibility.spec.mjs — the playground page by keyboard, at high zoom, and
// through its live regions.
//
// Usage: node e2e/accessibility.spec.mjs <base-url> <screenshots-dir>
// Started by lib/run-server-and-tests.mjs after playground.spec.mjs.
import { chromium } from 'playwright';
import { TEXT_EXAMPLES } from '../animation_examples.mjs';

const [, , BASE_URL, SCREENSHOT_DIR] = process.argv;
if (!BASE_URL || !SCREENSHOT_DIR) {
  console.error('usage: node accessibility.spec.mjs <base-url> <screenshots-dir>');
  process.exit(2);
}

// The edit the default example's comment proposes, and what the checker then says.
const EDITED = TEXT_EXAMPLES.effects.replace(/^( *)--(?=println)/m, '$1');
const EDIT_LINE = EDITED.split('\n').findIndex((l) => l.includes('println "adding')) + 1;
const EDIT_ERROR = 'performs <Stdout> where only <> is allowed';

let failures = 0;
function check(name, cond, detail) {
  if (cond) {
    console.log(`  PASS  ${name}`);
  } else {
    failures++;
    console.log(`  FAIL  ${name}${detail === undefined ? '' : ' — ' + detail}`);
  }
}

const source = (page) => page.evaluate(() => window.__mdkView.state.doc.toString());
const setSource = (page, src) => page.evaluate((s) => {
  const v = window.__mdkView;
  v.dispatch({ changes: { from: 0, to: v.state.doc.length, insert: s } });
}, src);
const focusEditor = (page, line = 1, column = 0) => page.evaluate(([l, c]) => {
  const v = window.__mdkView;
  v.dispatch({ selection: { anchor: v.state.doc.line(l).from + c } });
  v.focus();
}, [line, column]);
const focused = (page) => page.evaluate(() => {
  const el = document.activeElement;
  return el.id || el.className || el.tagName;
});
const announced = (page, text, timeout = 30000) => page.waitForFunction(
  (t) => document.getElementById('announcer').textContent.includes(t), text, { timeout },
).then(() => true, () => false);

async function open(browser, viewport) {
  const page = await (await browser.newContext({ viewport })).newPage();
  await page.goto(BASE_URL, { waitUntil: 'domcontentloaded' });
  await page.waitForSelector('.cm-editor .cm-content', { timeout: 15000 });
  return page;
}

// Waits until the live checker has answered, so a later check times the page and
// not the download of the compiler.
async function checkerReady(page) {
  await setSource(page, 'main = nope\n');
  await page.waitForSelector('#problems:not([hidden])', { timeout: 60000 });
  await setSource(page, TEXT_EXAMPLES.effects);
  await page.waitForSelector('#problems', { state: 'hidden', timeout: 30000 });
}

async function focusRings(page) {
  console.log('Test: every tab stop shows its focus');
  // A problem in the program, so that its button in the list is a stop too.
  await setSource(page, EDITED);
  await page.waitForSelector('#problems button', { timeout: 30000 });
  await page.evaluate(() => { document.activeElement.blur(); window.scrollTo(0, 0); });
  const look = () => {
    const el = document.activeElement;
    // The editor draws its ring on the box around the text.
    const box = el.closest('#editor') || el;
    const s = getComputedStyle(box);
    const r = box.getBoundingClientRect();
    return {
      name: el.id || el.textContent.trim().slice(0, 24) || el.className,
      ring: s.outlineStyle !== 'none' && parseFloat(s.outlineWidth) >= 1 && Number(s.opacity) > 0,
      onScreen: r.bottom > 0 && r.top < innerHeight && r.width > 1,
      last: el === document.body,
    };
  };
  const seen = [];
  for (let i = 0; i < 40; i++) {
    await page.keyboard.press('Tab');
    const stop = await page.evaluate(look);
    if (stop.last || (seen.length > 3 && stop.name === seen[0].name)) break;
    seen.push(stop);
    // Tab indents inside the editor; take the way out.
    if (await page.evaluate(() => !!document.activeElement.closest('#editor'))) await page.keyboard.press('Escape');
  }
  const names = seen.map((s) => s.name);
  check(`the stops include the links, the toolbar, the editor, a problem and the console (${seen.length} stops)`,
    ['Install', 'example-select', 'share-btn', 'run-btn', 'console'].every((n) => names.includes(n))
      && names.some((n) => n.startsWith('line ')), names.join(' | '));
  const hidden = seen.filter((s) => !s.ring || !s.onScreen).map((s) => s.name);
  check('each has a visible focus ring', hidden.length === 0, hidden.join(' | '));
  check('the tour did not edit the program', await source(page) === EDITED);
  await setSource(page, TEXT_EXAMPLES.effects);
}

async function leavingTheEditor(page) {
  console.log('Test: Escape, then Tab, leaves the editor');
  await focusEditor(page);
  await page.keyboard.press('Escape');
  await page.waitForTimeout(2500); // longer than CodeMirror's own two seconds
  await page.keyboard.press('Tab');
  check('the focus is outside the editor',
    await page.evaluate(() => !document.activeElement.closest('#editor')), await focused(page));
  check('the program is unchanged', await source(page) === TEXT_EXAMPLES.effects);
  const note = await page.evaluate(() =>
    document.getElementById(document.querySelector('.cm-content').getAttribute('aria-describedby')));
  check('the editor is described by a note', note !== null);
  const text = await page.textContent('#editor-hint');
  check('the page says how, in view', /Esc.*Tab/.test(text) && await page.isVisible('#editor-hint'), text);
  await focusEditor(page);
  await page.keyboard.press('Escape');
  await page.keyboard.press('End');
  await page.keyboard.press('Tab');
  check('after any other key Tab indents again', await source(page) !== TEXT_EXAMPLES.effects);
  await setSource(page, TEXT_EXAMPLES.effects);
}

async function running(page) {
  console.log('Test: Ctrl+Enter and the Run button');
  await focusEditor(page, 3);
  await page.keyboard.press('Control+Enter');
  await page.waitForFunction(() => document.getElementById('console').textContent.includes('Compiled and ran'),
    null, { timeout: 60000 });
  check('Ctrl+Enter runs the program once',
    (await page.textContent('#console')).split('total: 47').length === 2, await page.textContent('#console'));
  check('Ctrl+Enter leaves the program unchanged', await source(page) === TEXT_EXAMPLES.effects);
  check('the outcome is in a status region', await page.textContent('#status[role="status"]') === 'finished');
  await page.focus('#run-btn');
  await page.keyboard.press('Enter');
  await page.waitForTimeout(100);
  const during = await focused(page);
  await page.waitForSelector('#run-btn:not([aria-disabled="true"])', { timeout: 60000 });
  check('pressing Run keeps the focus on it', during === 'run-btn' && await focused(page) === 'run-btn', during);
  check('the Run button is named "Run"', await page.getByRole('button', { name: 'Run', exact: true }).count() === 1);
}

async function problems(page) {
  console.log('Test: a type error without a mouse');
  await focusEditor(page);
  await setSource(page, EDITED);
  check('its message and line reach the live region', await announced(page, `Line ${EDIT_LINE}: ${EDIT_ERROR}`),
    await page.textContent('#announcer'));
  check('the region is polite', await page.getAttribute('#announcer', 'role') === 'status');
  const item = await page.textContent('#problems li');
  check('the list has the message and the help', item.includes(EDIT_ERROR) && item.includes('help: '), item);
  const selectedLine = () => page.evaluate(() => {
    const { doc, selection } = window.__mdkView.state;
    return doc.lineAt(selection.main.from).number;
  });
  await page.keyboard.press('F8');
  check('F8 goes to the problem', await selectedLine() === EDIT_LINE, String(await selectedLine()));
  check('F8 says the help too', await announced(page, 'help: ', 5000), await page.textContent('#announcer'));
  const tip = await page.waitForSelector('.cm-tooltip .cm-diagnostic', { timeout: 5000 })
    .then((el) => el.textContent(), () => '');
  check('F8 shows the message with its help', tip.includes(EDIT_ERROR) && tip.includes('help: '), tip);
  await page.screenshot({ path: `${SCREENSHOT_DIR}/a11y_problem.png` });
  await focusEditor(page);
  await page.keyboard.press('Escape');
  await page.keyboard.press('Tab');
  check('the next stop after the editor is the problem', (await focused(page)) === 'BUTTON', await focused(page));
  await page.keyboard.press('Enter');
  check('pressing it goes to the problem, in the editor',
    await selectedLine() === EDIT_LINE && await page.evaluate(() => !!document.activeElement.closest('#editor')));
  await setSource(page, TEXT_EXAMPLES.effects);
  check('fixing it is announced', await announced(page, 'no problems'), await page.textContent('#announcer'));
}

async function types(page) {
  console.log('Test: the type at the cursor');
  const line = TEXT_EXAMPLES.effects.split('\n').findIndex((l) => l.startsWith('report expenses')) + 1;
  await focusEditor(page, line, 2);
  await page.keyboard.press('F2');
  check('F2 says the type', await announced(page, 'report : List Expense -> <Stdout> Unit'),
    await page.textContent('#announcer'));
  check('F2 shows the type', await page.waitForSelector('.cm-mdk-hover', { timeout: 5000 }).then(() => true, () => false));
  await page.keyboard.press('Escape');
  check('Escape closes it', await page.$('.cm-mdk-hover') === null);
}

async function examples(page) {
  console.log('Test: an edited program survives the example picker');
  const mine = TEXT_EXAMPLES.hello + '-- mine\n';
  await setSource(page, mine);
  let asked = '';
  page.once('dialog', (d) => { asked = d.message(); d.dismiss(); });
  await page.selectOption('#example-select', 'shapes');
  check('the page asks first', asked.includes('shapes'), asked);
  check('refusing keeps the program and the picker',
    await source(page) === mine && await page.inputValue('#example-select') === 'effects');
  page.once('dialog', (d) => d.accept());
  await page.selectOption('#example-select', 'shapes');
  check('agreeing loads the example', await source(page) === TEXT_EXAMPLES.shapes);
  let again = false;
  page.once('dialog', (d) => { again = true; d.dismiss(); });
  await page.selectOption('#example-select', 'hello');
  check('an unedited example is replaced without a question', !again && await source(page) === TEXT_EXAMPLES.hello);
}

// WCAG 1.4.3 for every token colour under a selection: pure arithmetic on what
// the browser computed.
async function selectionContrast(page) {
  console.log('Test: selected code stays readable');
  await setSource(page, Object.values(TEXT_EXAMPLES).join('\n'));
  const lowest = await page.evaluate(() => {
    const rgb = (s) => s.match(/[\d.]+/g).slice(0, 3).map(Number);
    const lum = (c) => c.map((v) => v / 255).map((v) => (v <= 0.04045 ? v / 12.92 : ((v + 0.055) / 1.055) ** 2.4))
      .reduce((sum, v, i) => sum + v * [0.2126, 0.7152, 0.0722][i], 0);
    const probe = document.createElement('span');
    probe.style.color = 'var(--selection)';
    document.body.append(probe);
    const back = lum(rgb(getComputedStyle(probe).color));
    probe.remove();
    let worst = { ratio: Infinity };
    for (const el of document.querySelectorAll('.cm-line span, .cm-line')) {
      const ratio = (lum(rgb(getComputedStyle(el).color)) + 0.05) / (back + 0.05);
      if (ratio < worst.ratio) worst = { ratio, text: el.textContent };
    }
    return worst;
  });
  check(`lowest contrast on the selection is at least 4.5 (${lowest.ratio.toFixed(2)})`, lowest.ratio >= 4.5,
    JSON.stringify(lowest));
}

async function smallWindow(browser) {
  console.log('Test: 320x256, which is 1280x1024 at 400% zoom');
  const page = await open(browser, { width: 320, height: 256 });
  const sizes = await page.evaluate(() => ({
    width: document.documentElement.scrollWidth,
    editor: document.getElementById('editor').getBoundingClientRect().height,
    console: document.getElementById('console-pane').getBoundingClientRect().height,
  }));
  check('no sideways scrolling', sizes.width <= 320, JSON.stringify(sizes));
  check('the editor and the console are at least 120px high', sizes.editor >= 120 && sizes.console >= 120, JSON.stringify(sizes));
  await focusEditor(page, 6);
  await page.keyboard.type('x');
  check('the editor takes typing in view', await page.evaluate(() => {
    const r = document.querySelector('.cm-cursor-primary').getBoundingClientRect();
    return r.top >= 0 && r.bottom <= innerHeight;
  }));
  await page.keyboard.press('Backspace');
  await page.keyboard.press('Control+Enter');
  await page.waitForFunction(() => document.getElementById('console').textContent.includes('Compiled and ran'),
    null, { timeout: 60000 });
  await page.waitForTimeout(200);
  check('a Run brings the console into view', await page.evaluate(() => {
    const r = document.getElementById('console').getBoundingClientRect();
    return r.top >= 0 && r.top < innerHeight && r.bottom <= innerHeight;
  }));
  await page.screenshot({ path: `${SCREENSHOT_DIR}/a11y_320x256.png` });
  await page.context().close();
}

async function noWasmGC(browser) {
  console.log('Test: a browser without WasmGC');
  const page = await (await browser.newContext()).newPage();
  await page.addInitScript(() => { WebAssembly.validate = () => false; });
  await page.goto(BASE_URL, { waitUntil: 'domcontentloaded' });
  const alert = page.getByRole('alert');
  await alert.filter({ hasText: 'WasmGC' }).waitFor({ timeout: 15000 }).catch(() => { /* recorded below */ });
  check('an alert says why the playground cannot run', /does not support WasmGC/.test(await alert.textContent()));
  await page.context().close();
}

// A Run must always end in words: after a failed download the next one starts over,
// and one in flight when the example changes does not print under the new program.
async function runsThatGoWrong(browser) {
  console.log('Test: a failed download, and an example changed during a compile');
  const page = await (await browser.newContext()).newPage();
  let down = true;
  await page.route('**/dist/core.mdk', (route) => (down ? route.abort() : route.continue()));
  await page.goto(BASE_URL, { waitUntil: 'domcontentloaded' });
  await page.waitForSelector('.cm-editor .cm-content', { timeout: 15000 });
  const status = (text) => page.waitForFunction((t) => document.getElementById('status').textContent.startsWith(t),
    text, { timeout: 60000 }).then(() => true, () => false);
  await page.click('#run-btn');
  check('a failed download is reported', await status('could not load the compiler: '), await page.textContent('#status'));
  down = false;
  await page.click('#run-btn');
  check('the next Run downloads again and finishes', await status('finished'), await page.textContent('#status'));
  await setSource(page, EDITED);
  check('live checking starts then too', await announced(page, EDIT_ERROR), await page.textContent('#announcer'));
  await setSource(page, TEXT_EXAMPLES.effects);
  await page.evaluate(() => {
    document.getElementById('run-btn').click();
    const picker = document.getElementById('example-select');
    picker.value = 'hello';
    picker.dispatchEvent(new Event('change'));
  });
  await page.waitForTimeout(3000);
  check('the old program prints nothing under the new example',
    await source(page) === TEXT_EXAMPLES.hello && await page.textContent('#console') === '', await page.textContent('#console'));
  await page.click('#run-btn');
  check('and the new one runs', await status('finished')
    && (await page.textContent('#console')).includes('hello from Medaka!'), await page.textContent('#console'));
  await page.context().close();
}

const browser = await chromium.launch({ channel: 'chrome' });
try {
  const page = await open(browser, { width: 1300, height: 850 });
  const landmarks = await page.evaluate(() => ['header', 'main'].map((t) =>
    document.querySelectorAll(t).length === 1 && !document.querySelector(`main ${t}`)).every(Boolean)
    && document.querySelector('header nav[aria-label]') !== null);
  check('one header and one main, side by side, with the site links in a nav', landmarks);
  await checkerReady(page);
  await focusRings(page);
  await leavingTheEditor(page);
  await running(page);
  await problems(page);
  await types(page);
  await examples(page);
  await selectionContrast(page);
  await smallWindow(browser);
  await noWasmGC(browser);
  await runsThatGoWrong(browser);
} catch (e) {
  console.error('Harness error:', e.message);
  failures++;
} finally {
  await browser.close();
}
console.log(failures === 0 ? '\nALL CHECKS PASSED' : `\n${failures} CHECK(S) FAILED`);
process.exitCode = failures === 0 ? 0 : 1;
