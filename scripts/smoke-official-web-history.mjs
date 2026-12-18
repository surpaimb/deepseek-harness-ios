import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import { createHash, randomUUID } from 'node:crypto';
import { once } from 'node:events';
import { mkdir, mkdtemp, readFile, rm, realpath, writeFile } from 'node:fs/promises';
import { createServer } from 'node:http';
import { createRequire } from 'node:module';
import { tmpdir } from 'node:os';
import { dirname, join, resolve } from 'node:path';
import { setTimeout as delay } from 'node:timers/promises';

const [cliArgument, playwrightArgument, chromeArgument, widthArgument = '1600'] = process.argv.slice(2);
assert.ok(cliArgument && playwrightArgument && chromeArgument,
  'Usage: node scripts/smoke-official-web-history.mjs <official CLI> <Playwright directory> <Chrome> [width]');
const launcher = resolve(cliArgument);
const { chromium } = createRequire(launcher)(resolve(playwrightArgument));
const width = Number(widthArgument);
assert.ok(Number.isSafeInteger(width) && width > 0);
const release = '0.3.0-rc.2';
const model = 'deepseek-v4-pro';
const key = 'local-synthetic-web-history';
const turnCount = 70;
const marker = turn => `Fixture history turn ${String(turn).padStart(3, '0')}`;
const answer = turn => `Fixture historical reply ${String(turn).padStart(3, '0')}`;

async function waitFor(operation, message, timeout = 12000) {
  const stop = Date.now() + timeout;
  do {
    const value = await operation();
    if (value) return value;
    await delay(40);
  } while (Date.now() < stop);
  assert.fail(message);
}

async function startModel() {
  let turns = 0;
  let failure;
  const server = createServer(async (request, response) => {
    try {
      assert.equal(request.method, 'POST');
      assert.equal(request.url, '/v1/messages');
      assert.equal(request.headers['x-api-key'], key);
      const chunks = [];
      for await (const chunk of request) chunks.push(chunk);
      const body = JSON.parse(Buffer.concat(chunks).toString('utf8'));
      assert.equal(body.model, model);
      assert.ok(JSON.stringify(body.messages.at(-1)).includes(marker(turns + 1)));
      turns += 1;
      response.writeHead(200, { 'content-type': 'text/event-stream' });
      for (const event of [
        { type: 'message_start', message: { id: 'msg_' + randomUUID(), type: 'message',
          role: 'assistant', model, content: [], stop_reason: null, stop_sequence: null,
          usage: { input_tokens: 16, output_tokens: 1 } } },
        { type: 'content_block_start', index: 0, content_block: { type: 'text', text: '' } },
        { type: 'content_block_delta', index: 0, delta: { type: 'text_delta', text: answer(turns) } },
        { type: 'content_block_stop', index: 0 },
        { type: 'message_delta', delta: { stop_reason: 'end_turn', stop_sequence: null }, usage: { output_tokens: 10 } },
        { type: 'message_stop' },
      ]) response.write(`event: ${event.type}\ndata: ${JSON.stringify(event)}\n\n`);
      response.end();
    } catch (error) {
      failure ??= error;
      response.writeHead(400, { 'content-type': 'application/json' });
      response.end(JSON.stringify({ type: 'error',
        error: { type: 'invalid_request_error', message: 'Local fixture assertion failed' } }));
    }
  });
  const listening = once(server, 'listening');
  server.listen(0, '127.0.0.1');
  await listening;
  return {
    origin: `http://127.0.0.1:${server.address().port}`,
    get count() {
      if (failure) throw failure;
      return turns;
    },
    async close() {
      server.closeAllConnections();
      await new Promise(done => server.close(done));
    },
  };
}

async function startHost(root, modelOrigin) {
  const home = join(root, 'home');
  const workspace = join(root, 'workspace');
  const patch = join(root, 'patch.yml');
  for (const folder of [home, workspace]) await mkdir(folder, { mode: 0o700 });
  await writeFile(patch, '- id: session-title-llm\n  disabled: true\n', { mode: 0o600 });
  const processHost = spawn(process.execPath,
    [launcher, 'web', '--patch', patch, '--host', '127.0.0.1', '--port', '0', '--no-open'], {
      cwd: workspace,
      env: { HOME: home, DSH_HOME: home, DSH_TELEMETRY_DISABLED: '1', TMPDIR: root,
        PATH: [dirname(process.execPath), '/usr/bin', '/bin'].join(':'),
        DEEPSEEK_API_KEY: key, DEEPSEEK_BASE_URL: modelOrigin },
      stdio: ['ignore', 'pipe', 'pipe'],
    });
  const exit = once(processHost, 'exit');
  let output = '';
  processHost.stdout.setEncoding('utf8').on('data', chunk => { output = (output + chunk).slice(-16384); });
  processHost.stderr.resume();
  async function close() {
    if (processHost.exitCode === null && processHost.signalCode === null) processHost.kill('SIGTERM');
    await exit;
  }
  try {
    const login = await waitFor(() => {
      assert.equal(processHost.exitCode, null, 'Official Web Host exited before readiness');
      return output.match(/http:\/\/127\.0\.0\.1:\d+\/[?][^\s\u001b]+/u)?.[0];
    }, 'Official Web Host owner address was not announced');
    const origin = new URL(login).origin;
    const response = await fetch(login, { redirect: 'manual', signal: AbortSignal.timeout(6000) });
    assert.equal(response.status, 303);
    const cookie = response.headers.get('set-cookie')?.split(';', 1)[0];
    assert.ok(cookie);
    await response.body?.cancel();
    const split = cookie.indexOf('=');
    return {
      origin, workspace, close,
      cookie: { name: cookie.slice(0, split), value: cookie.slice(split + 1), url: origin, httpOnly: true },
      async rpc(method, request) {
        const rpcId = randomUUID();
        const result = await fetch(`${origin}/api/${method}`, {
          method: 'POST', redirect: 'error', signal: AbortSignal.timeout(8000),
          headers: { 'content-type': 'application/json', origin, cookie },
          body: JSON.stringify({ type: 'client-request', rpcId, method, payload: { args: { request } } }),
        });
        assert.ok(result.ok, `${method} returned HTTP ${result.status}`);
        const frame = await result.json();
        assert.equal(frame.rpcId, rpcId);
        assert.ok(frame.result.ok, `${method} failed with ${frame.result.error?.code}`);
        return frame.result.value;
      },
    };
  } catch (error) {
    await close();
    throw error;
  }
}

async function seedHistory(host, backend) {
  const { workspace: group } = await host.rpc('workspace/create', { path: host.workspace });
  const { sessionId } = await host.rpc('session/create', { workspaceId: group.workspaceId, agentPreset: 'standard' });
  const selection = await host.rpc('session/selectModel', { sessionId, provider: 'deepseek-official', model });
  assert.equal(selection.selected.model, model);
  for (let turn = 1; turn <= turnCount; turn += 1) {
    const prompt = await host.rpc('session/prompt', { sessionId, requestId: randomUUID(), mode: 'queue',
      content: [{ type: 'text', text: marker(turn) }] });
    assert.equal(prompt.accepted, true);
  }
  const records = await waitFor(async () => {
    const history = await host.rpc('session/events', { address: { kind: 'session', sessionId }, maxMessages: 500 });
    return backend.count === turnCount && history.records.filter(row => row.event.type === 'turn/end').length === turnCount
      ? history.records : undefined;
  }, 'The 70 synthetic turns did not settle', 80000);
  const inputs = records.filter(row => row.event.type === 'user/message')
    .flatMap(row => JSON.stringify(row.event.data).match(/Fixture history turn [0-9]{3}/gu) ?? []);
  assert.deepEqual(inputs, Array.from({ length: turnCount }, (_, index) => marker(index + 1)));
  await host.rpc('session/rename', { sessionId, title: 'Fixture Deep History' });
  return { sessionId, workspaceId: group.workspaceId };
}

async function openConversation(browser, host, { sessionId, workspaceId }) {
  const context = await browser.newContext({ viewport: { width, height: 900 }, locale: 'en-US',
    serviceWorkers: 'block', reducedMotion: 'reduce' });
  let gate;
  const requests = [];
  try {
    await context.route('**/*', async route => {
      const request = route.request();
      const url = new URL(request.url());
      if (url.origin !== host.origin) return route.abort();
      if (url.pathname === '/api/session/page') {
        const page = request.postDataJSON()?.payload?.args?.request;
        if (Number.isSafeInteger(page?.beforeSeq)) {
          const record = { beforeSeq: page.beforeSeq, minMessages: page.turnWindow?.minMessages };
          requests.push(record);
          if (gate && !gate.request) {
            gate.request = record;
            await gate.wait;
          }
        }
      }
      return route.continue();
    });
    await context.addCookies([host.cookie]);
    const page = await context.newPage();
    page.setDefaultTimeout(8000);
    const scope = page.locator(`[data-conversation-session="${sessionId}"]:visible`);
    const scroller = scope.locator('[data-conversation-scroll]').first();
    const transcript = scroller.locator('[data-chat-flow]').first();
    const historyButton = scope.locator('[data-chat-history] button');
    const message = turn => transcript.getByText(marker(turn), { exact: true });
    const markers = () => transcript.evaluate(node =>
      Array.from(node.innerText.matchAll(/Fixture history turn ([0-9]{3})/gu), match => Number(match[1])));
    const geometry = turn => message(turn).evaluate(node => {
      const scrollport = node.closest('[data-conversation-scroll]');
      const viewport = scrollport.getBoundingClientRect();
      const row = node.getBoundingClientRect();
      return { anchor: Math.round(row.top - viewport.top), bottom: Math.round(row.bottom - viewport.top),
        height: Math.round(viewport.height), scrollTop: Math.round(scrollport.scrollTop), contentHeight: scrollport.scrollHeight };
    });
    await page.goto(host.origin + '/');
    const notice = page.getByRole('dialog', { name: 'Preview Notice', exact: true });
    if (await notice.waitFor({ state: 'visible', timeout: 2000 }).then(() => true, () => false)) {
      await notice.getByRole('button', { name: 'Continue', exact: true }).click();
    }
    if (!(await scope.isVisible())) {
      const row = page.locator(`[data-row-key="workspace:${workspaceId}"]`);
      const opener = page.locator('[data-sidebar-opener]').first();
      if (!(await row.isVisible()) && await opener.isVisible()) await opener.click();
      await row.waitFor({ state: 'visible' });
      if (await row.getAttribute('aria-expanded') === 'false') await row.click();
      await page.locator(`[data-row-key="session:${sessionId}"]`).click();
    }
    await transcript.getByText(answer(turnCount), { exact: true }).waitFor({ state: 'visible' });
    assert.deepEqual(await markers(), Array.from({ length: 25 }, (_, index) => index + 46));
    return {
      page, scope, scroller, transcript, historyButton, markerGeometry: geometry, markers, requests,
      holdEarlierPage() {
        const { promise, resolve } = Promise.withResolvers();
        gate = { wait: promise, release: resolve };
        return gate;
      },
      async close() {
        gate?.release();
        await context.close();
      },
    };
  } catch (error) {
    gate?.release();
    await context.close();
    throw error;
  }
}

async function measurePrepend(view, { firstTurn, nextTurn, count, click }) {
  const requestCount = view.requests.length;
  const gate = view.holdEarlierPage();
  let before;
  let trustedClick;
  try {
    const wheelPoint = await view.scroller.evaluate(scrollport => {
      const area = scrollport.getBoundingClientRect();
      const x = area.left + area.width / 2;
      for (const fraction of [0.5, 0.35, 0.65]) {
        const y = area.top + area.height * fraction;
        const hit = scrollport.ownerDocument.elementFromPoint(x, y);
        if (scrollport.contains(hit) && !hit.closest('[data-step-process-body], nav')) return { x, y };
      }
      return null;
    });
    assert.ok(wheelPoint, 'The conversation scrollport is unavailable');
    await view.page.mouse.move(wheelPoint.x, wheelPoint.y);
    await view.page.mouse.wheel(0, -(await view.markerGeometry(firstTurn)).contentHeight);
    await waitFor(async () => (await view.markerGeometry(firstTurn)).scrollTop === 0,
      'The wheel gesture did not reach the history button');
    // Keep the old transcript in place until the baseline and the actual pointer
    // click have both been measured. A locator click can scroll after a prepend.
    before = await view.markerGeometry(firstTurn);
    assert.equal(before.scrollTop, 0);
    assert.ok(before.anchor >= 0 && before.bottom < before.height);
    if (click) {
      const anchor = await view.transcript.getByText(marker(firstTurn), { exact: true }).elementHandle();
      await view.historyButton.evaluate((button, anchor) => {
        const scrollport = anchor.closest('[data-conversation-scroll]');
        const transcript = anchor.closest('[data-chat-flow]');
        button.addEventListener('click', event => {
          globalThis.historyFixtureClick = { trusted: event.isTrusted, scrollTop: scrollport.scrollTop,
            anchor: Math.round(anchor.getBoundingClientRect().top - scrollport.getBoundingClientRect().top),
            markerCount: [...transcript.innerText.matchAll(/Fixture history turn [0-9]{3}/gu)].length };
        }, { once: true, capture: true });
      }, anchor);
      const point = await view.historyButton.evaluate(button => {
        const rect = button.getBoundingClientRect();
        const x = rect.x + rect.width / 2;
        const y = rect.y + rect.height / 2;
        return button.contains(button.ownerDocument.elementFromPoint(x, y)) ? { x, y } : null;
      });
      assert.ok(point, 'History button is outside of the visible scrollport');
      await view.page.mouse.click(point.x, point.y);
      trustedClick = await view.page.evaluate(() => globalThis.historyFixtureClick);
      assert.equal(trustedClick?.trusted, true);
      assert.equal(trustedClick.scrollTop, before.scrollTop);
      assert.equal(trustedClick.anchor, before.anchor);
      assert.equal(trustedClick.markerCount, turnCount - firstTurn + 1);
    }
    await waitFor(() => gate.request, 'No earlier-page request reached Chrome');
  } finally {
    gate.release();
  }
  await waitFor(async () => (await view.markers()).length >= count, 'Earlier page did not reach the transcript');
  await delay(250);
  const after = await view.markerGeometry(firstTurn);
  assert.deepEqual(await view.markers(), Array.from({ length: count }, (_, index) => index + nextTurn));
  assert.equal(view.requests.length, requestCount + 1, 'This action must consume exactly one earlier page');
  assert.equal(gate.request.minMessages, 50);
  assert.ok(after.contentHeight > before.contentHeight);
  assert.ok(Math.abs(after.anchor - before.anchor) <= 2, JSON.stringify({ firstTurn, before, after, trustedClick }));
  return { firstTurn, count, before, after, trustedClick, ...gate.request };
}

async function checkOutline(browser, host, session) {
  const view = await openConversation(browser, host, session);
  try {
    const rail = view.scope.getByRole('navigation', { name: 'Turn navigation', exact: true });
    if (!(await rail.isVisible())) return null;
    const railScroll = rail.locator(':scope > div').first();
    const visible = async turn => {
      if (!(await view.markers()).includes(turn)) return false;
      const point = await view.markerGeometry(turn);
      return point.bottom > 0 && point.anchor < point.height - 120;
    };
    await railScroll.evaluate(node => { node.scrollTop = 0; });
    await rail.getByRole('button', { name: 'Load and jump to turn 1', exact: true }).click();
    await waitFor(() => visible(1), 'Outline did not land on the unloaded first turn');
    await railScroll.evaluate(node => { node.scrollTop = node.scrollHeight; });
    await rail.getByRole('button', { name: `Jump to turn ${turnCount}`, exact: true }).click();
    await waitFor(() => visible(turnCount), 'Outline did not return to the last turn');
    assert.deepEqual(await view.markers(), Array.from({ length: turnCount }, (_, index) => index + 1));
    assert.equal(await view.transcript.getByText(answer(turnCount), { exact: true }).count(), 1);
    assert.ok(view.requests.some(request => request.minMessages === 200));
    return true;
  } finally {
    await view.close();
  }
}

const official = JSON.parse(await readFile(join(dirname(launcher), '../package.json'), 'utf8'));
assert.equal(official.name, '@deepseek-ai/dsh');
assert.equal(official.version, release);
const lock = await readFile(join(dirname(launcher), '../../../../package-lock.json'));
const installationLockSha256 = createHash('sha256').update(lock).digest('hex');
assert.equal(installationLockSha256, '03021300f768d0feb38a35aea9ffdd8b0f7bcb5b034295ebbab72cf5dfec701c');
const root = await realpath(await mkdtemp(join(tmpdir(), 'dsh-web-history-')));
let host;
let backend;
let browser;
try {
  backend = await startModel();
  host = await startHost(root, backend.origin);
  const session = await seedHistory(host, backend);
  browser = await chromium.launch({ executablePath: resolve(chromeArgument), headless: true,
    args: ['--disable-background-networking', '--disable-component-update', '--no-first-run'] });
  const automatic = await openConversation(browser, host, session);
  let auto;
  try {
    auto = await measurePrepend(automatic, { firstTurn: 46, nextTurn: 21, count: 50, click: false });
  } finally {
    await automatic.close();
  }
  const manual = await openConversation(browser, host, session);
  const clicked = [];
  try {
    clicked.push(await measurePrepend(manual, { firstTurn: 46, nextTurn: 21, count: 50, click: true }));
    clicked.push(await measurePrepend(manual, { firstTurn: 21, nextTurn: 1, count: 70, click: true }));
  } finally {
    await manual.close();
  }
  const outline = await checkOutline(browser, host, session);
  if (width === 1600) assert.equal(outline, true, 'The desktop turn navigation must be tested');
  assert.equal(backend.count, turnCount);
  console.log(JSON.stringify({ release, installationLockSha256, node: process.version, chrome: browser.version(),
    viewportWidth: width, auto, clicked, outline, modelRequests: backend.count }, null, 2));
} finally {
  try {
    await browser?.close();
  } finally {
    try {
      await Promise.all([host?.close(), backend?.close()]);
    } finally {
      await rm(root, { recursive: true, force: true });
    }
  }
}
