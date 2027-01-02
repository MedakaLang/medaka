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
    ['Install', 'theme-select', 'example-select', 'share-btn', 'run-btn', 'console'].every((n) => names.includes(n))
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
    (await page.textContent('#console')).split('calling total').length === 2, await page.textContent('#console'));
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
  const about = page.locator('#problems li a').first();
  const href = await about.getAttribute('href');
  const name = await about.textContent();
  check('the problem links to its code in the error reference',
    /^\/reference\/errors#[a-z]-[a-z0-9-]+$/.test(href) && name.toLowerCase() === 'about ' + href.split('#')[1], `${name} ${href}`);
  check('the link is beside the button, not in it', await page.$('#problems button a') === null);
  if (process.env.E2E_EXPECT_GUIDE) {
    const found = await page.evaluate(async (h) => {
      const [path, id] = h.split('#');
      return (await (await fetch(path)).text()).includes(`id="${id}"`);
    }, href);
    check('and the reference page has that anchor', found, href);
  }
  const selectedLine = () => page.evaluate(() => {
    const { doc, selection } = window.__mdkView.state;
    return doc.lineAt(selection.main.from).number;
  });
  await page.keyboard.press('F8');
  // Counted from 0, as `medaka check` counts columns.
  const column = await page.evaluate(() => {
    const { doc, selection } = window.__mdkView.state;
    return selection.main.from - doc.lineAt(selection.main.from).from;
  });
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
  await page.keyboard.press('Tab');
  check('and then its link', (await focused(page)) === 'code-link', await focused(page));
  await page.keyboard.press('Shift+Tab');
  await page.keyboard.press('Enter');
  check('pressing it goes to the problem, in the editor',
    await selectedLine() === EDIT_LINE && await page.evaluate(() => !!document.activeElement.closest('#editor')));
  await page.keyboard.press('Control+Enter');
  await page.waitForSelector('#console a', { timeout: 60000 });
  const printed = await page.evaluate(() => {
    const a = document.querySelector('#console a');
    return { line: a.parentElement.textContent, label: a.getAttribute('aria-label'), text: a.textContent, href: a.getAttribute('href') };
  });
  check('a Run prints the column the CLI prints, from 0, and links the code',
    new RegExp(`^\\[error\\] ${EDIT_LINE}:${column}  .*\\[${printed.text}\\]$`).test(printed.line)
      && printed.label === 'About ' + printed.text && printed.href === href, JSON.stringify(printed));
  await setSource(page, TEXT_EXAMPLES.effects);
  check('fixing it is announced', await announced(page, 'no problems'), await page.textContent('#announcer'));
}

async function types(page) {
  console.log('Test: the type at the cursor');
  const line = TEXT_EXAMPLES.effects.split('\n').findIndex((l) => l.startsWith('loadConfig name')) + 1;
  await focusEditor(page, line, 2);
  await page.keyboard.press('F2');
  check('F2 says the type', await announced(page, 'loadConfig : String -> <FileRead "config/*"> Result String String'),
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
  const picked = () => page.$eval('#example-select', (el) => el.selectedOptions[0].textContent);
  check('refusing keeps the program, which the picker names as the visitor\'s',
    await source(page) === mine && await picked() === 'your program', await picked());
  page.once('dialog', (d) => d.accept());
  await page.selectOption('#example-select', 'shapes');
  check('agreeing loads the example', await source(page) === TEXT_EXAMPLES.shapes);
  let again = false;
  page.once('dialog', (d) => { again = true; d.dismiss(); });
  await page.selectOption('#example-select', 'hello');
  check('an unedited example is replaced without a question', !again && await source(page) === TEXT_EXAMPLES.hello);
}

// The visitor's program stays with the tab, and a link still shows what it names.
async function keptProgram(browser) {
  console.log('Test: an edited program is still there after leaving the page');
  const page = await (await browser.newContext()).newPage();
  const ready = () => page.waitForSelector('.cm-editor .cm-content', { timeout: 15000 });
  const go = async (url) => { await page.goto(url, { waitUntil: 'domcontentloaded' }); await ready(); };
  // From another document: a change of hash alone would not load the page again.
  const follow = async (url) => { await page.goto('about:blank'); await go(url); };
  const leaveAndReturn = async () => {
    await page.goto(new URL('favicon.svg', BASE_URL).href);
    await page.goBack({ waitUntil: 'domcontentloaded' });
    await ready();
  };
  const picked = () => page.$eval('#example-select', (el) => el.selectedOptions[0].textContent);
  const mine = TEXT_EXAMPLES.hello + '-- mine\n';

  await go(BASE_URL);
  await setSource(page, mine);
  await leaveAndReturn();
  check('it is there after Back', await source(page) === mine, await source(page));
  await page.reload({ waitUntil: 'domcontentloaded' });
  await ready();
  check('after a reload', await source(page) === mine);
  await follow(BASE_URL);
  check('and after a link to the playground', await source(page) === mine && await picked() === 'your program', await picked());
  await page.click('#run-btn');
  await page.waitForFunction(() => document.getElementById('status').textContent === 'finished', null, { timeout: 60000 });

  // A browser may keep the page itself for Back. The test server's no-store headers
  // rule that out here, so the event such a page gets is sent by hand.
  await page.evaluate(() => window.dispatchEvent(new PageTransitionEvent('pagehide', { persisted: true })));
  await setSource(page, TEXT_EXAMPLES.hello);
  await page.click('#run-btn');
  check('a page kept for Back still runs', await page.waitForFunction(
    () => document.getElementById('console').textContent.includes('hello from Medaka!'), null, { timeout: 60000 },
  ).then(() => true, () => false), await page.textContent('#status'));
  await setSource(page, mine);

  await follow(BASE_URL + '#example=shapes');
  check('an #example= link wins over it', await source(page) === TEXT_EXAMPLES.shapes);
  const shared = 'main = println "shared"\n';
  const link = BASE_URL + '#code=' + Buffer.from(shared).toString('base64url');
  await follow(link);
  check('a #code= link wins over it', await source(page) === shared && await picked() === 'shared program', await picked());
  await setSource(page, mine);
  await leaveAndReturn();
  check('an edit of a shared program comes back after Back', await source(page) === mine, await source(page));
  await follow(link);
  check('and following the link again shows what it names', await source(page) === shared);

  // The example the program was made from is the one the picker no longer shows.
  await follow(BASE_URL);
  await setSource(page, TEXT_EXAMPLES.effects + '-- changed\n');
  page.once('dialog', (d) => d.accept());
  await page.selectOption('#example-select', 'effects');
  check('choosing the example again gets the original back',
    await source(page) === TEXT_EXAMPLES.effects && await picked() === 'effects', await picked());
  await follow(BASE_URL);
  check('and the change is forgotten', await source(page) === TEXT_EXAMPLES.effects);
  await page.context().close();

  const refused = await (await browser.newContext()).newPage();
  const errors = [];
  refused.on('pageerror', (e) => errors.push(e.message));
  await refused.addInitScript(() => Object.defineProperty(window, 'sessionStorage', { get() { throw new Error('refused'); } }));
  await refused.goto(BASE_URL, { waitUntil: 'domcontentloaded' });
  await refused.waitForSelector('.cm-editor .cm-content', { timeout: 15000 });
  await setSource(refused, mine);
  check('with storage refused the page still works', await source(refused) === mine && errors.length === 0, errors.join(' | '));
  await refused.context().close();
}

async function sharedLink(browser) {
  console.log('Test: a shared link on a phone');
  const page = await (await browser.newContext({ viewport: { width: 390, height: 667 }, reducedMotion: 'reduce' })).newPage();
  await page.goto(BASE_URL + '#code=' + Buffer.from(TEXT_EXAMPLES.shapes).toString('base64url'), { waitUntil: 'domcontentloaded' });
  await page.waitForSelector('.cm-editor .cm-content', { timeout: 15000 });
  await page.waitForTimeout(300);
  const seen = await page.evaluate(() => {
    const top = (q) => Math.round(document.querySelector(q).getBoundingClientRect().top);
    const lines = [...document.querySelectorAll('.cm-line')].filter((l) => {
      const r = l.getBoundingClientRect();
      return r.top >= 0 && r.bottom <= innerHeight;
    }).length;
    const end = scrollY + innerHeight >= document.documentElement.scrollHeight - 1;
    return { toolbar: top('.b-toolbar'), end, lines, focus: document.activeElement.tagName };
  });
  // A short page ends before the toolbar reaches the very top.
  check('the page scrolls to the toolbar and the code is in view',
    seen.toolbar >= 0 && (seen.toolbar <= 12 || seen.end) && seen.toolbar < 100 && seen.lines >= 5, JSON.stringify(seen));
  check('the focus has not moved', seen.focus === 'BODY', seen.focus);
  await page.screenshot({ path: `${SCREENSHOT_DIR}/a11y_shared_phone.png` });
  await page.context().close();
}

// The colours are arithmetic on theme.css, which guide_render_test.mjs checks. This
// checks that the editor paints those colours, in both themes, and follows the control.
async function themes(browser) {
  console.log('Test: light and dark');
  const ctx = await browser.newContext({ viewport: { width: 1300, height: 850 }, colorScheme: 'light' });
  const page = await ctx.newPage();
  await page.goto(BASE_URL, { waitUntil: 'domcontentloaded' });
  await page.waitForSelector('.cm-editor .cm-content', { timeout: 15000 });
  const look = async () => {
    await setSource(page, Object.values(TEXT_EXAMPLES).join('\n') + '\nbad = nope\n');
    await page.waitForSelector('.cm-lintRange-error', { timeout: 60000 });
    await page.evaluate(() => {
      const v = window.__mdkView;
      v.dispatch({ selection: { anchor: 0, head: 3 } });
      v.focus();
    });
    await page.waitForSelector('.cm-selectionBackground', { timeout: 5000 });
    return page.evaluate(() => {
      const probe = document.body.appendChild(document.createElement('span'));
      const named = (name) => { probe.style.color = `var(--${name})`; return getComputedStyle(probe).color; };
      const style = (q) => getComputedStyle(document.querySelector(q));
      const tokens = ['ink'];
      for (const rule of [...document.styleSheets].find((s) => s.href?.endsWith('theme.css')).cssRules) {
        for (const p of rule.style ?? []) if (p.startsWith('--tok-')) tokens.push(p.slice(2));
      }
      const allowed = new Set(tokens.map(named));
      const other = [...document.querySelectorAll('.cm-line span')].map((el) => getComputedStyle(el).color).filter((c) => !allowed.has(c));
      const wrong = Object.entries({
        'the page': [getComputedStyle(document.body).backgroundColor, named('bg')],
        'the editor': [style('.cm-editor').backgroundColor, named('code-bg')],
        'the gutter': [style('.cm-gutters').backgroundColor, named('code-bg')],
        'the selection': [style('.cm-selectionBackground').backgroundColor, named('selection')],
        'the line under a selection': [style('.cm-activeLine').backgroundColor, 'rgba(0, 0, 0, 0)'],
        'a squiggle': [style('.cm-lintRange-error').textDecorationColor, named('err')],
      }).filter(([, [got, want]]) => got !== want).map(([what, pair]) => `${what}: ${pair.join(', not ')}`);
      probe.remove();
      return { wrong, other, tokens: tokens.length, page: getComputedStyle(document.body).backgroundColor };
    });
  };
  const light = await look();
  check('with a light system the page and the editor are light', light.wrong.length === 0 && light.tokens > 10
    && light.other.length === 0, JSON.stringify(light));
  await page.screenshot({ path: `${SCREENSHOT_DIR}/a11y_light.png` });
  await page.selectOption('#theme-select', 'dark');
  const dark = await look();
  check('the control turns both dark at once', dark.page !== light.page && dark.wrong.length === 0 && dark.other.length === 0,
    JSON.stringify(dark));
  await page.reload({ waitUntil: 'domcontentloaded' });
  check('the choice is kept', await page.evaluate(() => document.documentElement.dataset.theme) === 'dark'
    && await page.waitForFunction(() => document.getElementById('theme-select').value === 'dark', null, { timeout: 5000 }).then(() => true, () => false));
  await page.selectOption('#theme-select', 'system');
  check('and the system setting comes back', await page.evaluate(() => getComputedStyle(document.body).backgroundColor) === light.page);
  await ctx.close();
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

// A compile that never answers: Stop ends it, says so, and the next Run has a new
// compiler worker.
async function stuckCompile(browser) {
  console.log('Test: Stop during a compile that never answers');
  const page = await (await browser.newContext()).newPage();
  let silent = true;
  await page.route('**/compiler-worker.js', async (route) => (silent
    ? route.fulfill({ response: await route.fetch(), body: 'self.onmessage = () => {};' })
    : route.continue()));
  await page.goto(BASE_URL, { waitUntil: 'domcontentloaded' });
  await page.waitForSelector('.cm-editor .cm-content', { timeout: 15000 });
  const status = (text) => page.waitForFunction((t) => document.getElementById('status').textContent === t,
    text, { timeout: 60000 }).then(() => true, () => false);
  await page.click('#run-btn');
  check('the compile starts', await status('compiling…'), await page.textContent('#status'));
  await page.waitForTimeout(1000);
  silent = false;
  await page.focus('#stop-btn');
  await page.keyboard.press('Enter');
  check('the status says what was stopped', await status('stopped while compiling; the program did not run'),
    await page.textContent('#status'));
  check('Run is available again', await page.getAttribute('#run-btn', 'aria-disabled') !== 'true');
  await page.click('#run-btn');
  check('the next Run finishes', await status('finished'), await page.textContent('#status'));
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
  await keptProgram(browser);
  await sharedLink(browser);
  await themes(browser);
  await smallWindow(browser);
  await noWasmGC(browser);
  await runsThatGoWrong(browser);
  await stuckCompile(browser);
} catch (e) {
  console.error('Harness error:', e.message);
  failures++;
} finally {
  await browser.close();
}
console.log(failures === 0 ? '\nALL CHECKS PASSED' : `\n${failures} CHECK(S) FAILED`);
process.exitCode = failures === 0 ? 0 : 1;
