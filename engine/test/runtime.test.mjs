import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import { randomUUID } from 'node:crypto';
import { once } from 'node:events';
import { link, mkdir, mkdtemp, readFile, realpath, rm, symlink, writeFile } from 'node:fs/promises';
import { createServer } from 'node:http';
import { tmpdir } from 'node:os';
import { join, relative } from 'node:path';
import { setTimeout as delay } from 'node:timers/promises';
import { fileURLToPath } from 'node:url';
import { test } from 'node:test';

const model = 'deepseek-v4-pro';
const key = 'sk-desktop-integration-test';
const entry = fileURLToPath(new URL('../main.mjs', import.meta.url));

function writeEvent(response, event) {
  response.write(`event: ${event.type}\ndata: ${JSON.stringify(event)}\n\n`);
}

async function streamModel(response, blocks) {
  response.writeHead(200, { 'Content-Type': 'text/event-stream' });
  const message = { id: randomUUID(), type: 'message', role: 'assistant', content: [], model,
    stop_reason: null, stop_sequence: null, usage: { input_tokens: 20, output_tokens: 0 } };
  writeEvent(response, { type: 'message_start', message });
  for (const [index, block] of blocks.entries()) {
    if (typeof block === 'string') {
      writeEvent(response, { type: 'content_block_start', index, content_block: { type: 'text', text: '' } });
      for (const text of [block.slice(0, 4), block.slice(4)]) {
        writeEvent(response, { type: 'content_block_delta', index, delta: { type: 'text_delta', text } });
        await delay(30);
      }
    } else {
      writeEvent(response, { type: 'content_block_start', index,
        content_block: { type: 'tool_use', id: block.id, name: block.name ?? 'read_workspace_text', input: {} } });
      writeEvent(response, { type: 'content_block_delta', index,
        delta: { type: 'input_json_delta', partial_json: JSON.stringify(block.arguments ?? { path: block.path }) } });
    }
    writeEvent(response, { type: 'content_block_stop', index });
  }
  const stop = typeof blocks.at(-1) === 'string' ? 'end_turn' : 'tool_use';
  writeEvent(response, { type: 'message_delta', delta: { stop_reason: stop, stop_sequence: null }, usage: { output_tokens: 10 } });
  writeEvent(response, { type: 'message_stop' });
  response.end();
}

async function createModel(t) {
  const calls = [];
  const failures = [];
  const server = createServer(async (request, response) => {
    try {
      assert.equal(request.method, 'POST');
      assert.equal(request.url, '/v1/messages');
      assert.equal(request.headers['x-api-key'], key);
      const buffers = [];
      for await (const bytes of request) buffers.push(bytes);
      const body = JSON.parse(Buffer.concat(buffers).toString());
      calls.push(body);
      const messages = JSON.stringify(body.messages);
      const latest = body.messages.at(-1)?.content;
      const latestText = latest?.filter(block => block.type === 'text').map(block => block.text).join(' ') ?? '';
      if (latestText.startsWith('Continue the interrupted work.')) {
        await streamModel(response, ['Continuation received.']);
      } else if (latestText.includes('Mobile chat preset fixture')) {
        assert.deepEqual(body.tools ?? [], []);
        await streamModel(response, ['Chat response without tools.']);
      } else if (latestText.includes('Live-input fixture')) {
        await streamModel(response, ['Live-input fixture received.']);
      } else if (latest?.some(block => block.type === 'tool_result')) {
        await streamModel(response, ['Result received.']);
      } else if (latestText.includes('Try the unavailable program tool')) {
        assert.ok(body.tools.some(tool => tool.name === 'read_workspace_text'));
        assert.ok(!body.tools.some(tool => ['run_code', 'list_workspace_directory', 'search_workspace_text'].includes(tool.name)));
        await streamModel(response, [{ id: 'unavailable-program', name: 'run_code', arguments: {
          code: 'inspect(2 + 2)',
          description: 'Compute a synthetic fixture value.',
        } }]);
      } else if (latestText.includes('Try unavailable workspace discovery')) {
        assert.ok(!body.tools.some(tool => ['list_workspace_directory', 'search_workspace_text'].includes(tool.name)));
        await streamModel(response, [{ id: 'unavailable-list', name: 'list_workspace_directory', arguments: { path: '.' } }]);
      } else if (latest?.some(block => block.type === 'text' && block.text.startsWith('Stock tool fixture '))) {
        const instruction = latest.find(block => block.type === 'text' && block.text.startsWith('Stock tool fixture '));
        const requested = JSON.parse(instruction.text.slice('Stock tool fixture '.length));
        assert.ok(body.tools.some(tool => tool.name === requested.name), `Missing ${requested.name} among ${body.tools.map(tool => tool.name)}`);
        await streamModel(response, [requested]);
      } else if (latestText.includes('Continue after relaunch')) {
        assert.match(messages, /contents visible only after approval/);
        await streamModel(response, ['History preserved.']);
      } else if (latestText.includes('Check explicit fixture invocation')) {
        await streamModel(response, ['Skill invocation seen.']);
      } else if (latestText.includes('Deny the next tool')) {
        await streamModel(response, [{ id: 'denied-read', path: 'welcome.txt' }]);
      } else if (latestText.includes('Interrupt the next tool')) {
        await streamModel(response, [{ id: 'interrupted-read', path: 'welcome.txt' }]);
      } else if (latestText.includes('Use the host echo')) {
        assert.ok(body.tools.some(tool => tool.name === 'host_echo'));
        await streamModel(response, [{ id: 'host-echo', name: 'host_echo', arguments: { text: 'proof' } }]);
      } else if (latestText.includes('Confirm managed host echo is removed')) {
        assert.equal(body.tools.some(tool => tool.name === 'host_echo'), false);
        assert.ok(body.tools.some(tool => tool.name === 'host_static'));
        await streamModel(response, ['Managed tool was removed.']);
      } else if (latestText.includes('Ask my preference')) {
        await streamModel(response, [{ id: 'ask', name: 'ask_user_question', arguments: {
          questions: [{ id: 'color', question: 'Which color?', options: [{ label: 'Blue' }, { label: 'Green' }] }],
        } }]);
      } else if (latestText.includes('Write a plan')) {
        assert.ok(body.tools.some(tool => tool.name === 'exit_plan_mode'));
        await streamModel(response, [{ id: 'plan', name: 'exit_plan_mode', arguments: { plan: '# Small plan\n\n- Check workspace.' } }]);
      } else if (latestText.includes('Delegate the task')) {
        assert.ok(body.tools.some(tool => tool.name === 'subagent'));
        await streamModel(response, [{ id: 'spawn', name: 'subagent', arguments: {
          name: 'worker', description: 'Assigned child task', prompt: 'Work on assigned child task.',
        } }]);
      } else if (messages.includes('Work on assigned child task.') && !messages.includes('Delegate the task')) {
        await streamModel(response, ['Child task done.']);
      } else if (messages.includes('Child task done.')) {
        await streamModel(response, ['Parent received child result.']);
      } else {
        assert.ok(body.tools.some(tool => tool.name === 'read_workspace_text'));
        await streamModel(response, ['Reading workspace.', { id: 'allowed-read', path: 'welcome.txt' }]);
      }
    } catch (error) {
      failures.push(error);
      if (!response.headersSent) response.writeHead(500);
      response.end();
    }
  });
  const listening = once(server, 'listening');
  server.listen(0, '127.0.0.1');
  await listening;
  t.after(() => {
    server.closeAllConnections();
    server.close();
    assert.deepEqual(failures, []);
  });
  return { calls, failures, endpoint: `http://127.0.0.1:${server.address().port}` };
}

async function launch(t, directory, workspace, endpoint, runtimeName, tools, dataName = 'private', engineEntry = entry, options = {}) {
  const token = randomUUID();
  const ready = join(directory, `${runtimeName}-ready.json`);
  const runtime = spawn(process.execPath, [engineEntry, ready, token, join(directory, dataName)], { windowsHide: true });
  const exited = once(runtime, 'exit');
  let diagnostic = '';
  runtime.stderr.setEncoding('utf8').on('data', chunk => { diagnostic += chunk; });
  const streamAbort = new AbortController();
  t.after(async () => {
    streamAbort.abort();
    if (runtime.exitCode === null) runtime.kill();
    await exited;
  });
  let readyInfo;
  for (let attempt = 0; attempt < 120 && runtime.exitCode === null; attempt += 1) {
    try {
      readyInfo = JSON.parse(await readFile(ready, 'utf8'));
      break;
    } catch (error) {
      if (error.code !== 'ENOENT') throw error;
      await delay(25);
    }
  }
  assert.ok(readyInfo, `Runtime did not become ready: ${diagnostic}`);
  assert.equal(readyInfo.protocolVersion, 1);
  const base = `http://127.0.0.1:${readyInfo.port}`;
  const headers = { Authorization: `Bearer ${token}` };
  assert.equal((await fetch(`${base}/events`)).status, 401);
  const frames = [];
  const events = await fetch(`${base}/events`, { headers, signal: streamAbort.signal });
  assert.equal(events.status, 200);
  const receive = (async () => {
    let partial = '';
    for await (const chunk of events.body.pipeThrough(new TextDecoderStream())) {
      partial += chunk;
      let boundary;
      while ((boundary = partial.indexOf('\n\n')) >= 0) {
        const frame = partial.slice(0, boundary);
        partial = partial.slice(boundary + 2);
        if (frame.startsWith('data: ')) frames.push(JSON.parse(frame.slice(6)));
      }
    }
  })();
  receive.catch(() => {});
  let id = 0;
  async function rpc(method, params) {
    const requestId = ++id;
    const response = await fetch(`${base}/rpc`, {
      method: 'POST', headers: { ...headers, 'Content-Type': 'application/json' },
      body: JSON.stringify({ id: requestId, method, params }), signal: AbortSignal.timeout(8000),
    });
    const body = await response.json();
    assert.equal(body.id, requestId);
    if (body.error) throw new Error(`${method}: ${body.error.message}`);
    return body.result;
  }
  assert.deepEqual(await rpc('runtime/info'), { protocolVersion: 1, nodeVersion: '24.23.0',
    mobileVersion: null, platform: process.platform });
  const result = await rpc('initialize', { provider: 'deepseek-official', cwd: workspace, model,
    baseURL: endpoint, apiKey: key, approvalRequests: true, capabilities: { userQuestions: true }, tools, ...options });
  assert.equal(result.serverInfo.name, 'deepseek-harness-sdk-runtime');
  return { rpc, frames,
    async kill() {
      runtime.kill('SIGKILL');
      await exited;
    },
    async finish() {
      await rpc('shutdown');
      assert.deepEqual(await exited, [0, null], diagnostic);
      await receive;
    } };
}

async function waitForApproval(frames, callId) {
  return waitForFrame(frames, 'approval/request', ({ params }) => params.callId === callId);
}

async function waitForFrame(frames, method, matches = () => true) {
  for (let attempt = 0; attempt < 240; attempt += 1) {
    const event = frames.find(frame => frame.method === method && matches(frame));
    if (event) return event;
    await delay(25);
  }
  assert.fail(`Expected ${method}, ending at ${JSON.stringify(frames.slice(-5))}`);
}

test('durably edits, removes and moves queued DSH input while an approved action is pending', { timeout: 22_000 }, async t => {
  const directory = await mkdtemp(join(tmpdir(), 'dsh-live-input-'));
  t.after(() => rm(directory, { recursive: true, force: true }));
  const workspace = join(directory, 'workspace');
  await mkdir(workspace);
  await writeFile(join(workspace, 'welcome.txt'), 'input ordering marker');
  const { endpoint, calls } = await createModel(t);
  const { rpc, frames, finish } = await launch(t, directory, workspace, endpoint, 'input');
  const sessionId = randomUUID();
  const scope = { sessionId };
  const prompt = text => rpc('session/prompt', { ...scope, contentBlocks: [{ type: 'text', text }] });
  await prompt('Read welcome.txt');
  const approval = await waitForApproval(frames, 'allowed-read');
  const edits = await prompt('Queued old text');
  const removed = await prompt('Queued text to discard');
  const steered = await prompt('Live-input fixture moved to this step');
  await rpc('session/input/update', { ...scope, messageId: edits.messageId, action: 'edit', text: 'Live-input fixture edited' });
  await rpc('session/input/update', { ...scope, messageId: removed.messageId, action: 'remove' });
  await rpc('session/input/update', { ...scope, messageId: steered.messageId, action: 'steer' });
  const direct = await rpc('session/input/steer', { ...scope, text: 'Live-input fixture direct step' });
  const { nextTurn, nextStep } = await rpc('session/input/list', scope);
  assert.deepEqual(nextTurn.map(item => [item.id, item.text]), [[edits.messageId, 'Live-input fixture edited']]);
  assert.deepEqual(nextStep.map(item => item.id), [steered.messageId, direct.messageId]);
  await rpc('host/reply', { requestId: approval.id, result: { outcome: 'allowed-once' } });
  await rpc('session/wait', scope);
  const forwarded = calls.map(call => JSON.stringify(call.messages.at(-1)));
  assert.ok(forwarded.some(message => message.includes('moved to this step')));
  assert.ok(forwarded.some(message => message.includes('direct step')));
  assert.ok(forwarded.some(message => message.includes('fixture edited')));
  assert.ok(!forwarded.some(message => /Queued (old text|text to discard)/.test(message)));
  assert.deepEqual(await rpc('session/input/list', scope), { nextStep: [], nextTurn: [] });
  await assert.rejects(rpc('session/input/update', { ...scope, messageId: edits.messageId, action: 'remove' }), /no longer queued/);
  await finish();
});

test('streams and persists official DSH sessions with approved and denied workspace reads', { timeout: 25_000 }, async t => {
  assert.equal(process.version, 'v24.23.0');
  const directory = await mkdtemp(join(tmpdir(), 'dsh-ios-e2e-'));
  t.after(() => rm(directory, { recursive: true, force: true }));
  const workspace = join(directory, 'workspace');
  await mkdir(workspace);
  await writeFile(join(workspace, 'welcome.txt'), 'contents visible only after approval');
  const { endpoint, calls } = await createModel(t);
  const sessionId = randomUUID();
  const first = await launch(t, directory, workspace, endpoint, 'first');
  await first.rpc('session/working-directory/get', { sessionId });
  await first.rpc('session/prompt', { sessionId, contentBlocks: [{ type: 'text', text: 'Read welcome.txt' }] });
  const approval = await waitForApproval(first.frames, 'allowed-read');
  assert.equal(approval.params.toolName, 'read_workspace_text');
  assert.match(approval.params.reason, /"welcome\.txt"/);
  assert.deepEqual(await first.rpc('session/status/get', { sessionId }), { status: 'running' });
  assert.ok(first.frames.some(frame => frame.method === 'session.assistant-stream' &&
    frame.params.frame.chunk?.type === 'text-delta' && frame.params.frame.chunk.text === 'Read'));
  assert.equal(calls.length, 1);
  await first.rpc('host/reply', { requestId: approval.id, result: { outcome: 'allowed-once' } });
  await first.rpc('session/wait', { sessionId });
  assert.deepEqual(await first.rpc('session/status/get', { sessionId }), { status: 'idle' });
  assert.equal(calls.length, 2);
  assert.match(JSON.stringify(calls[1].messages), /contents visible only after approval/);
  const firstHistory = await first.rpc('session/history', { sessionId });
  assert.ok(firstHistory.events.some(event => event.type === 'assistant/message'));
  assert.ok(firstHistory.events.some(event => event.type === 'tool/result'));
  await first.finish();

  const second = await launch(t, directory, workspace, endpoint, 'second');
  await second.rpc('session/resume', { sessionId });
  const secondHistory = await second.rpc('session/history', { sessionId });
  assert.deepEqual(secondHistory.events.slice(0, firstHistory.events.length), firstHistory.events);
  assert.ok(secondHistory.events.slice(firstHistory.events.length).every(event => event.type === 'session/end-seed'));
  await second.rpc('session/prompt', { sessionId, contentBlocks: [{ type: 'text', text: 'Continue after relaunch' }] });
  await second.rpc('session/wait', { sessionId });
  assert.equal(calls.length, 3);
  const resumed = await second.rpc('session/history', { sessionId, offset: secondHistory.nextOffset });
  assert.ok(resumed.events.some(event => event.type === 'assistant/message' &&
    JSON.stringify(event).includes('History preserved.')), JSON.stringify(resumed.events));

  await second.rpc('session/prompt', { sessionId, contentBlocks: [{ type: 'text', text: 'Deny the next tool' }] });
  const denial = await waitForApproval(second.frames, 'denied-read');
  await second.rpc('host/reply', { requestId: denial.id, result: { outcome: 'rejected' } });
  await second.rpc('session/wait', { sessionId });
  assert.equal(calls.length, 5);
  assert.match(JSON.stringify(calls[4].messages.at(-1)), /rejected/);
  assert.doesNotMatch(JSON.stringify(calls[4].messages.at(-1)), /contents visible only after approval/);
  await second.finish();
});

test('runs the shipped official headless driver with host approval, cancellation and restart', {
  skip: !process.env.DSH_TEST_OFFICIAL_HEADLESS_ENGINE, timeout: 25_000,
}, async t => {
  const directory = await mkdtemp(join(tmpdir(), 'dsh-headless-e2e-'));
  t.after(() => rm(directory, { recursive: true, force: true }));
  const workspace = join(directory, 'workspace');
  await mkdir(workspace);
  await writeFile(join(workspace, 'welcome.txt'), 'contents visible only after approval');
  const { endpoint, calls } = await createModel(t);
  const engine = join(process.env.DSH_TEST_OFFICIAL_HEADLESS_ENGINE, 'main.mjs');
  const path = 'official-cli/headless';
  const first = await launch(t, directory, workspace, endpoint, 'first', undefined, 'private', engine);
  assert.deepEqual(await first.rpc(`${path}/info`), { available: true });
  const { sessionId } = await first.rpc(`${path}/prepare`);
  assert.match(sessionId, /^headless-/);
  await assert.rejects(first.rpc(`${path}/run`, { sessionId, task: '-   ', format: 'text' }), /up to 16 KiB/);
  await assert.rejects(first.rpc(`${path}/run`, { sessionId, task: 'read', format: 'text', approvalPolicy: 'off' }), /up to 16 KiB/);
  const run = first.rpc(`${path}/run`, { sessionId, task: 'Read welcome.txt', format: 'json' });
  void run.catch(() => {});
  const approval = await waitForApproval(first.frames, 'allowed-read');
  assert.equal(approval.params.sessionId, sessionId);
  await assert.rejects(first.rpc('session/prompt', { sessionId, contentBlocks: [] }), /one-shot runner/);
  await assert.rejects(first.rpc(`${path}/run`, { sessionId, task: 'Another request', format: 'text' }), /already running/);
  assert.equal(calls.length, 1);
  await first.rpc('host/reply', { requestId: approval.id, result: { outcome: 'allowed-once' } });
  const result = await run;
  assert.equal(result.exitCode, 0);
  const events = result.stdout.trim().split('\n').map(row => JSON.parse(row));
  assert.equal(events[0].type, 'session');
  assert.equal(events[0].sessionId, sessionId);
  assert.ok(events.some(event => event.type === 'tool_result'));
  assert.equal(events.at(-1).text, 'Result received.');
  await first.finish();

  const second = await launch(t, directory, workspace, endpoint, 'second', undefined, 'private', engine);
  const resumed = await second.rpc(`${path}/run`, { sessionId, task: 'Continue after relaunch', format: 'text' });
  assert.equal(resumed.exitCode, 0);
  assert.equal(resumed.stdout.trim(), 'History preserved.');
  const interrupted = second.rpc(`${path}/run`, { sessionId, task: 'Interrupt the next tool', format: 'json' });
  void interrupted.catch(() => {});
  const pending = await waitForApproval(second.frames, 'interrupted-read');
  await second.rpc('session/cancel', { sessionId });
  assert.equal((await interrupted).exitCode, 1);
  await assert.rejects(second.rpc('host/reply', { requestId: pending.id, result: { outcome: 'allowed-once' } }));
  await second.finish();
});

test('loads a bundled skill and approved tool, and persists the plug-in lifecycle', { timeout: 30_000 }, async t => {
  const directory = await mkdtemp(join(tmpdir(), 'dsh-bundled-plugin-'));
  t.after(() => rm(directory, { recursive: true, force: true }));
  const workspace = join(directory, 'workspace');
  await mkdir(workspace);
  await writeFile(join(workspace, 'sample.txt'), 'content never read by the overview');
  const { endpoint, calls } = await createModel(t);
  const id = 'workspace-overview';
  const first = await launch(t, directory, workspace, endpoint, 'plugin-first');
  assert.deepEqual((await first.rpc('skills/list')).skills, []);
  assert.equal((await first.rpc('plugins/catalog')).plugins[0].installedVersion, null);
  await assert.rejects(first.rpc('plugins/enable', { id }), /Install/);
  await assert.rejects(first.rpc('plugins/install', { id: 'unbundled' }), /app bundle/);
  assert.equal((await first.rpc('plugins/install', { id })).plugins[0].enabled, false);
  assert.equal((await first.rpc('plugins/enable', { id })).plugins[0].enabled, true);
  assert.equal((await first.rpc('skills/list')).skills[0].name, id);

  const sessionId = randomUUID();
  const promptTool = (name, arguments_, callID) => first.rpc('session/prompt', {
    sessionId, contentBlocks: [{ type: 'text', text: 'Stock tool fixture ' +
      JSON.stringify({ id: callID, name, arguments: arguments_ }) }],
  });
  await promptTool('skill', { name: id }, 'load-overview-skill');
  await first.rpc('session/wait', { sessionId });
  const skillResult = calls.at(-1).messages.at(-1).content.find(block => block.type === 'tool_result');
  assert.match(skillResult.content[0].text, /<skill_content name="workspace-overview">/);

  await promptTool('workspace_overview', {}, 'run-overview');
  const approval = await waitForApproval(first.frames, 'run-overview');
  await first.rpc('host/reply', { requestId: approval.id, result: { outcome: 'allowed-once' } });
  await first.rpc('session/wait', { sessionId });
  assert.match(JSON.stringify(calls.at(-1).messages), /Workspace entries: 1/);
  assert.doesNotMatch(JSON.stringify(calls.at(-1).messages), /content never read by the overview/);

  await promptTool('workspace_overview', {}, 'revoked-overview');
  const stale = await waitForApproval(first.frames, 'revoked-overview');
  await first.rpc('plugins/disable', { id });
  await first.rpc('host/reply', { requestId: stale.id, result: { outcome: 'allowed-once' } });
  await first.rpc('session/wait', { sessionId });
  const revokedResult = calls.at(-1).messages.at(-1).content.find(block => block.tool_use_id === 'revoked-overview');
  assert.equal(revokedResult?.is_error, true);
  await first.rpc('plugins/enable', { id });
  await first.finish();

  // Simulate a stored entry from an older app version before reopening the runtime.
  await writeFile(join(directory, 'private', 'bundled-plugins.json'), JSON.stringify({
    format: 1, plugins: [{ id, version: '0.9.0', enabled: true }],
  }));
  const second = await launch(t, directory, workspace, endpoint, 'plugin-second');
  assert.equal((await second.rpc('plugins/catalog')).plugins[0].upgradeAvailable, true);
  assert.deepEqual((await second.rpc('skills/list')).skills, []);
  await assert.rejects(second.rpc('plugins/enable', { id }), /Upgrade/);
  assert.equal((await second.rpc('plugins/upgrade', { id })).plugins[0].enabled, true);
  assert.equal((await second.rpc('plugins/disable', { id })).plugins[0].enabled, false);
  assert.deepEqual((await second.rpc('skills/list')).skills, []);
  assert.equal((await second.rpc('plugins/uninstall', { id })).plugins[0].installedVersion, null);
  await second.finish();
});

test('installs scoped SKILL.md packages and exercises the official skill and resource tools', { timeout: 35_000 }, async t => {
  const directory = await mkdtemp(join(tmpdir(), 'dsh-selected-skills-'));
  t.after(() => rm(directory, { recursive: true, force: true }));
  const workspace = join(directory, 'workspace');
  const projectPath = '项目 notes';
  await mkdir(join(workspace, projectPath), { recursive: true });
  const { endpoint, calls } = await createModel(t);
  const first = await launch(t, directory, workspace, endpoint, 'skill-packages');
  const root = { kind: 'user' };
  const project = { kind: 'project', projectPath };
  const id = 'document-review';
  const makeSkill = (name, marker, fields = '') => `---\nname: ${name}\ndescription: >-\n  Review a document.\nwhenToUse: Review notes\nmetadata:\n  category: writing\n${fields}---\n${marker}\n`;
  const resource = (text, path = 'references/guide.md') => [{ path, text }];
  const shared = makeSkill(id, 'shared instruction');
  const local = makeSkill(id, 'project instruction');
  const onlyUser = makeSkill('manual-review', 'human invocation body', 'disable-model-invocation: yes\nuser-invocable: true\n');
  const standalone = (markdown, placement, resources = []) => first.rpc('skills/install-markdown', { markdown, placement, resources });
  const scoped = (action, placement) => first.rpc(`skills/${action}`, { id, placement });

  const scaffolding = (await first.rpc('skills/scaffold', { name: 'new-skill', description: 'Plan: draft notes.' })).package;
  assert.match(scaffolding.skills[0].markdown, /description: "Plan: draft notes\."/);
  await assert.rejects(first.rpc('skills/install', { package: { ...scaffolding, main: 'index.js' } }), /instruction documents/);
  await assert.rejects(standalone(shared, root, resource('Unsafe', '../outside.md')), /relative path/);
  await assert.rejects(standalone(shared, root, resource('Unsafe', 'reference.js')), /Skill resources/);
  await assert.rejects(standalone(shared.replace('category: writing', 'category: &example [writing]\n  alias: *example'), root), /YAML/);
  await assert.rejects(standalone(local, { kind: 'project', projectPath: '../other' }), /relative path/);
  await assert.rejects(standalone(local, { kind: 'project', projectPath: 'missing' }), /project directory/);
  assert.equal((await standalone(shared, root, resource('shared reference body'))).packages[0].enabled, false);
  assert.deepEqual((await first.rpc('skills/list')).skills, []);
  await standalone(local, project, resource('project reference body'));
  await standalone(onlyUser, root);
  await scoped('enable', root);
  await scoped('enable', project);
  await first.rpc('skills/enable', { id: 'manual-review' });
  const summary = (await first.rpc('skills/list')).skills.find(skill => skill.name === id);
  assert.equal(summary.source, 'user-dsh');
  assert.equal(summary.whenToUse, 'Review notes');
  assert.deepEqual((await first.rpc('skills/installed')).packages[0].skills[0].metadata, { category: 'writing' });

  const sessionId = randomUUID();
  const prompt = text => first.rpc('session/prompt', { sessionId, contentBlocks: [{ type: 'text', text }] });
  const wait = () => first.rpc('session/wait', { sessionId });
  const promptTool = (name, arguments_, callID) => prompt(`Stock tool fixture ${JSON.stringify({ id: callID, name, arguments: arguments_ })}`);
  const result = callID => calls.at(-1).messages.at(-1).content.find(block => block.tool_use_id === callID);
  await promptTool('skill', { name: id }, 'shared-skill');
  await wait();
  assert.match(result('shared-skill').content[0].text, /shared instruction/);
  await promptTool('skill', { name: 'manual-review' }, 'model-only-rejected');
  await wait();
  assert.equal(result('model-only-rejected').is_error, true);
  assert.doesNotMatch(JSON.stringify(result('model-only-rejected')), /human invocation body/);
  await prompt('/manual-review Check explicit fixture invocation');
  await wait();
  assert.match(JSON.stringify(calls.at(-1).messages), /human invocation body/);
  assert.ok((await first.rpc('session/history', { sessionId })).events.some(event =>
    event.type === 'user/message' && event.data.source.kind === 'skill-invocation'));

  await first.rpc('session/working-directory/set', { sessionId, path: projectPath });
  await promptTool('skill', { name: id }, 'project-skill');
  await wait();
  const instructions = result('project-skill').content[0].text;
  assert.match(instructions, /project instruction/);
  const packageRef = /packageRef ([a-f0-9]{64})/.exec(instructions)?.[1];
  assert.ok(packageRef);
  const args = { name: id, packageRef, path: 'references/guide.md' };
  await promptTool('skill_resource', args, 'read-project-reference');
  const approval = await waitForApproval(first.frames, 'read-project-reference');
  assert.match(approval.params.reason, /references\/guide\.md/);
  await first.rpc('host/reply', { requestId: approval.id, result: { outcome: 'allowed-once' } });
  await wait();
  assert.match(result('read-project-reference').content[0].text, /project reference body/);
  await promptTool('skill_resource', args, 'stale-project-reference');
  const stale = await waitForApproval(first.frames, 'stale-project-reference');
  await scoped('disable', project);
  await first.rpc('host/reply', { requestId: stale.id, result: { outcome: 'allowed-once' } });
  await wait();
  assert.equal(result('stale-project-reference').is_error, true);
  assert.doesNotMatch(JSON.stringify(result('stale-project-reference')), /project reference body|shared reference body/);

  await scoped('enable', project);
  await promptTool('skill', { name: id }, 'refreshed-project-skill');
  await wait();
  const refreshed = /packageRef ([a-f0-9]{64})/.exec(result('refreshed-project-skill').content[0].text)?.[1];
  assert.ok(refreshed && refreshed !== packageRef);
  await promptTool('skill_resource', { ...args, packageRef: refreshed }, 'cycled-project-reference');
  const cycled = await waitForApproval(first.frames, 'cycled-project-reference');
  await scoped('disable', project);
  await scoped('enable', project);
  await first.rpc('host/reply', { requestId: cycled.id, result: { outcome: 'allowed-once' } });
  await wait();
  assert.equal(result('cycled-project-reference').is_error, true);
  assert.doesNotMatch(JSON.stringify(result('cycled-project-reference')), /project reference body|shared reference body/);
  await scoped('disable', project);

  const exported = (await scoped('export', project)).package;
  assert.equal(exported.skills[0].markdown, local);
  await assert.rejects(first.rpc('skills/upgrade', { package: exported, placement: project }), /increase/);
  await first.rpc('skills/upgrade', { package: { ...exported, version: 2 }, placement: project });
  await first.finish();

  const other = await launch(t, directory, workspace, endpoint, 'skill-packages-other-account', undefined, 'other-private');
  assert.deepEqual((await other.rpc('skills/installed')).packages, []);
  await other.finish();

  const otherWorkspace = join(directory, 'alternate-workspace');
  await mkdir(join(otherWorkspace, projectPath), { recursive: true });
  const differentWorkspace = await launch(t, directory, otherWorkspace, endpoint, 'skill-packages-other-workspace');
  assert.deepEqual((await differentWorkspace.rpc('skills/installed')).packages.map(entry => entry.placement.kind), ['user', 'user']);
  await assert.rejects(differentWorkspace.rpc('skills/export', { id, placement: project }), /not installed/);
  await differentWorkspace.finish();

  const second = await launch(t, directory, workspace, endpoint, 'skill-packages-resume');
  const installed = (await second.rpc('skills/installed')).packages;
  assert.equal(installed.find(entry => entry.placement.kind === 'project').version, 2);
  assert.equal(installed.find(entry => entry.placement.kind === 'project').enabled, false);
  assert.equal(installed.find(entry => entry.placement.kind === 'user' && entry.id === id).enabled, true);
  assert.equal((await second.rpc('skills/remove', { id, placement: project })).packages.length, 2);
  await second.finish();
});

test('applies catalog skill releases atomically and protects exact installed dependency pins', { timeout: 25_000 }, async t => {
  const directory = await mkdtemp(join(tmpdir(), 'dsh-catalog-dependencies-'));
  t.after(() => rm(directory, { recursive: true, force: true }));
  const workspace = join(directory, 'workspace');
  await mkdir(workspace);
  const { endpoint, calls } = await createModel(t);
  const engine = await launch(t, directory, workspace, endpoint, 'package-manager');
  const catalogSource = 'a'.repeat(64);
  const dataPackage = (id, version, dependencies = []) => ({
    formatVersion: 1, id, version, dependencies,
    skills: [{ markdown: `---\nname: ${id}\ndescription: Use the vetted package resources.\n---\nLoad the reference.\n`,
      resources: [{ path: 'data/schema.json', text: '{"type":"object"}' }] }],
  });
  const root = version => dataPackage('report-workflow', version, [{ id: 'report-schema', version }]);
  const schema = version => dataPackage('report-schema', version);
  const release = (pkg, previousVersion) => ({ package: pkg, previousVersion, digest: String(pkg.version).repeat(64) });
  const apply = (...packages) => engine.rpc('skills/apply', { catalogSource, packages });
  const list = () => engine.rpc('skills/installed');
  await assert.rejects(apply(release(root(1), null)), /requires report-schema at revision 1/);
  assert.deepEqual((await list()).packages, []);
  await apply(release(schema(1), null), release(root(1), null));
  await engine.rpc('skills/enable', { id: 'report-workflow' });
  await assert.rejects(engine.rpc('skills/remove', { id: 'report-schema' }), /requires report-schema/);
  await assert.rejects(engine.rpc('skills/upgrade', { package: schema(2) }), /owning catalog/);
  await assert.rejects(apply(release(schema(2), 1), release(root(2), null)), /changed since the catalog preview/);
  assert.deepEqual((await list()).packages.map(pkg => pkg.version), [1, 1]);
  await apply(release(schema(2), 1), release(root(2), 1));
  const installed = (await list()).packages;
  assert.deepEqual(installed.map(pkg => pkg.version), [2, 2]);
  assert.equal(installed[1].enabled, true);
  assert.equal(installed[1].catalogDigest, '2'.repeat(64));
  assert.equal(installed[1].catalogSource, catalogSource);
  await engine.rpc('skills/enable', { id: 'report-schema' });
  const sessionId = randomUUID();
  const useTool = (name, id, arguments_) => engine.rpc('session/prompt', {
    sessionId, contentBlocks: [{ type: 'text', text: `Stock tool fixture ${JSON.stringify({ id, name, arguments: arguments_ })}` }],
  });
  const toolOutput = id => calls.at(-1).messages.at(-1).content.find(block => block.tool_use_id === id);
  await useTool('skill', 'schema-skill', { name: 'report-schema' });
  await engine.rpc('session/wait', { sessionId });
  const instructions = toolOutput('schema-skill').content[0].text;
  const packageRef = /packageRef ([a-f0-9]{64})/.exec(instructions)?.[1];
  assert.ok(packageRef);
  await useTool('skill_resource', 'schema-data', { name: 'report-schema', packageRef, path: 'data/schema.json' });
  const approval = await waitForApproval(engine.frames, 'schema-data');
  await engine.rpc('host/reply', { requestId: approval.id, result: { outcome: 'allowed-once' } });
  await engine.rpc('session/wait', { sessionId });
  assert.equal(toolOutput('schema-data').content[0].text, '{"type":"object"}');
  await assert.rejects(
    apply(release(dataPackage('cycle-first', 1, [{ id: 'cycle-second', version: 1 }]), null),
          release(dataPackage('cycle-second', 1, [{ id: 'cycle-first', version: 1 }]), null)),
    /Circular/
  );
  const persisted = (await list()).packages;
  await engine.finish();

  const reopened = await launch(t, directory, workspace, endpoint, 'package-manager-reopen');
  assert.deepEqual((await reopened.rpc('skills/installed')).packages, persisted);
  await reopened.rpc('skills/remove', { id: 'report-workflow' });
  await reopened.rpc('skills/remove', { id: 'report-schema' });
  assert.deepEqual((await reopened.rpc('skills/installed')).packages, []);
  await reopened.finish();
});

test('runs local workspace Git from the host terminal and the approved DSH shell', { timeout: 25_000 }, async t => {
  const directory = await mkdtemp(join(tmpdir(), 'dsh-workspace-git-'));
  t.after(() => rm(directory, { recursive: true, force: true }));
  const workspace = join(directory, 'workspace');
  await mkdir(workspace);
  await writeFile(join(workspace, 'hello.txt'), 'workspace Git fixture');
  await writeFile(join(directory, 'private.txt'), 'outside the workspace');
  const { endpoint, calls } = await createModel(t);
  const runtime = await launch(t, directory, workspace, endpoint, 'git');
  const git = args => runtime.rpc('terminal/run', { runId: randomUUID(), command: 'git', args, timeoutMs: 5000 });
  assert.match((await git(['--version'])).stdout, /^isomorphic-git 1\.45\.10/);
  assert.equal((await git(['init'])).exitCode, 0);
  assert.match((await git(['status', '--short'])).stdout, /^\?\? "hello\.txt"/);
  assert.equal((await git(['add', '../private.txt'])).exitCode, 1);
  assert.equal((await git(['fetch'])).exitCode, 1);

  const sessionId = randomUUID();
  const fixture = {
    id: 'approved-git', name: 'bash',
    arguments: { command: 'git add -- hello.txt && git commit -m "Local test" && git switch -c review/notes' },
  };
  await runtime.rpc('session/prompt', {
    sessionId, contentBlocks: [{ type: 'text', text: `Stock tool fixture ${JSON.stringify(fixture)}` }],
  });
  const approval = await waitForApproval(runtime.frames, fixture.id);
  assert.equal((await git(['log', '-n', '1'])).exitCode, 1);
  await runtime.rpc('host/reply', { requestId: approval.id, result: { outcome: 'allowed-once' } });
  await runtime.rpc('session/wait', { sessionId });
  assert.match(JSON.stringify(calls.at(-1).messages.at(-1).content), /[a-f0-9]{40}/);
  assert.match((await git(['log', '-n', '1'])).stdout, /^[a-f0-9]{12} Local test/);
  assert.match((await git(['branch'])).stdout, /^  main\n\* review\/notes\n$/);
  await writeFile(join(workspace, 'hello.txt'), 'edited on the review branch');
  assert.equal((await git(['add', 'hello.txt'])).exitCode, 0);
  assert.equal((await git(['commit', '-m', 'Reviewed'])).exitCode, 0);
  assert.equal((await git(['switch', 'main'])).exitCode, 0);
  assert.equal(await readFile(join(workspace, 'hello.txt'), 'utf8'), 'workspace Git fixture');

  const merge = {
    id: 'approved-git-merge', name: 'bash', arguments: { command: 'git merge --ff-only review/notes' },
  };
  const askForMerge = async (fixture, outcome) => {
    await runtime.rpc('session/prompt', {
      sessionId, contentBlocks: [{ type: 'text', text: `Stock tool fixture ${JSON.stringify(fixture)}` }],
    });
    const request = await waitForApproval(runtime.frames, fixture.id);
    assert.equal(await readFile(join(workspace, 'hello.txt'), 'utf8'), 'workspace Git fixture');
    await runtime.rpc('host/reply', { requestId: request.id, result: { outcome } });
    await runtime.rpc('session/wait', { sessionId });
  };
  await askForMerge({ ...merge, id: 'rejected-git-merge' }, 'rejected');
  assert.equal(await readFile(join(workspace, 'hello.txt'), 'utf8'), 'workspace Git fixture');
  await askForMerge(merge, 'allowed-once');
  assert.match(JSON.stringify(calls.at(-1).messages.at(-1).content), /Fast-forward/);
  assert.equal(await readFile(join(workspace, 'hello.txt'), 'utf8'), 'edited on the review branch');
  assert.match((await git(['branch'])).stdout, /^\* main\n  review\/notes\n$/);
  assert.equal((await git(['status'])).stdout, '');
  await runtime.finish();
});

test('cancels an outstanding approval and repairs a forcibly terminated turn', { timeout: 25_000 }, async t => {
  const directory = await mkdtemp(join(tmpdir(), 'dsh-ios-interrupt-'));
  t.after(() => rm(directory, { recursive: true, force: true }));
  const workspace = join(directory, 'workspace');
  await mkdir(workspace);
  await writeFile(join(workspace, 'welcome.txt'), 'must not be admitted to the model');
  const { endpoint, calls } = await createModel(t);
  const cancelledId = randomUUID();
  const interruptedId = randomUUID();
  const first = await launch(t, directory, workspace, endpoint, 'first');

  await first.rpc('session/prompt', { sessionId: cancelledId, contentBlocks: [{ type: 'text', text: 'Deny the next tool' }] });
  const pending = await waitForApproval(first.frames, 'denied-read');
  await first.rpc('session/cancel', { sessionId: cancelledId });
  await first.rpc('session/wait', { sessionId: cancelledId });
  await assert.rejects(first.rpc('host/reply', { requestId: pending.id, result: { outcome: 'allowed-once' } }), /expired/);
  const cancelled = await first.rpc('session/history', { sessionId: cancelledId });
  assert.equal(cancelled.events.at(-1).type, 'turn/end');
  assert.equal(cancelled.events.at(-1).data.reason.kind, 'aborted');

  await first.rpc('session/prompt', { sessionId: interruptedId, contentBlocks: [{ type: 'text', text: 'Interrupt the next tool' }] });
  await waitForApproval(first.frames, 'interrupted-read');
  const incomplete = await first.rpc('session/history', { sessionId: interruptedId });
  assert.equal(incomplete.events.at(-1).type, 'approval/asked');
  await first.kill();

  const second = await launch(t, directory, workspace, endpoint, 'second');
  const session = { sessionId: interruptedId };
  assert.deepEqual(await second.rpc('session/recovery/get', { sessionId: cancelledId }),
    { available: false, reason: 'noInterruptedTurn' });
  assert.deepEqual(await second.rpc('session/recovery/get', session), { available: true, turn: 1 });
  await assert.rejects(second.rpc('session/recovery/continue', { ...session, turn: 2 }), /no longer available/);
  assert.equal(calls.length, 2);
  assert.ok((await second.rpc('session/recovery/continue', { ...session, turn: 1 })).messageId);
  await second.rpc('session/wait', session);
  const recovered = await second.rpc('session/history', { ...session, offset: incomplete.nextOffset });
  assert.ok(recovered.events.some(event => event.type === 'turn/end' && event.data.reason.kind === 'interrupted'));
  assert.ok(recovered.events.some(event => event.type === 'user/message' && event.data.source.kind === 'session-auto-resume'));
  assert.equal(calls.length, 3);
  await assert.rejects(second.rpc('session/recovery/continue', { ...session, turn: 1 }), /no longer available/);
  await second.finish();
});

test('replaces managed host tools without reusing decisions for an older registration', { timeout: 25_000 }, async t => {
  const directory = await mkdtemp(join(tmpdir(), 'dsh-ios-managed-tools-'));
  t.after(() => rm(directory, { recursive: true, force: true }));
  const workspace = join(directory, 'workspace');
  await mkdir(workspace);
  const { endpoint, calls } = await createModel(t);
  const parameters = { type: 'object', properties: { text: { type: 'string' } }, required: ['text'], additionalProperties: false };
  const engine = await launch(t, directory, workspace, endpoint, 'managed', [
    { name: 'host_static', description: 'Original host tool.', parameters },
  ]);
  const tool = { name: 'host_echo', description: 'Original managed echo.', parameters };
  const replace = (expectedRevision, revision, tools) => engine.rpc('runtime/managed-host-tools/replace', {
    expectedRevision, revision, tools,
  });
  const prompt = (sessionId, text) => engine.rpc('session/prompt', { sessionId, contentBlocks: [{ type: 'text', text }] });
  const wait = sessionId => engine.rpc('session/wait', { sessionId });
  const approve = frame => engine.rpc('host/reply', { requestId: frame.id, result: { outcome: 'allowed-once' } });

  assert.deepEqual(await engine.rpc('runtime/managed-host-tools/status'), { revision: null });
  const initialRevision = randomUUID();
  await replace(null, initialRevision, [tool]);
  const previous = randomUUID();
  await prompt(previous, 'Use the host echo');
  const staleApproval = await waitForApproval(engine.frames, 'host-echo');
  const currentRevision = randomUUID();
  assert.deepEqual(await replace(initialRevision, currentRevision, [{ ...tool, description: 'Updated managed echo.' }]), { revision: currentRevision });
  await assert.rejects(replace(initialRevision, randomUUID(), []), /changed/);
  assert.deepEqual(await engine.rpc('runtime/managed-host-tools/status'), { revision: currentRevision });
  await approve(staleApproval);
  await wait(previous);
  assert.equal(engine.frames.some(frame => frame.method === 'tool/execute'), false);
  assert.match(JSON.stringify(calls.at(-1).messages), /registration has changed|unknown tool/);

  const current = randomUUID();
  await prompt(current, 'Use the host echo');
  const approval = await waitForFrame(engine.frames, 'approval/request', frame => frame.params.sessionId === current);
  await approve(approval);
  const execution = await waitForFrame(engine.frames, 'tool/execute');
  assert.deepEqual(execution.params, {
    sessionId: current, toolName: 'host_echo', callId: 'host-echo', input: { text: 'proof' }, revision: currentRevision,
  });
  await engine.rpc('host/reply', { requestId: execution.id, result: { text: 'Current registration ran.' } });
  await wait(current);

  await replace(currentRevision, randomUUID(), []);
  await prompt(current, 'Confirm managed host echo is removed');
  await wait(current);
  assert.match(JSON.stringify(calls.at(-1).messages), /Confirm managed host echo is removed/);
  await engine.finish();
});

test('uses host tools only after approval and routes DSH questions, plan review, and local delegation', { timeout: 35_000 }, async t => {
  const directory = await mkdtemp(join(tmpdir(), 'dsh-ios-interaction-'));
  t.after(() => rm(directory, { recursive: true, force: true }));
  const workspace = join(directory, 'workspace');
  await mkdir(workspace);
  const { endpoint, calls } = await createModel(t);
  const engine = await launch(t, directory, workspace, endpoint, 'interaction', [{
    name: 'host_echo', description: 'Echo text through an approved test host.',
    parameters: { type: 'object', properties: { text: { type: 'string' } }, required: ['text'], additionalProperties: false },
  }]);
  const ask = (sessionId, text, method = 'session/prompt') => engine.rpc(method, {
    sessionId, contentBlocks: [{ type: 'text', text }],
  });
  const reply = (frame, result) => engine.rpc('host/reply', { requestId: frame.id, result });
  const wait = (sessionId) => engine.rpc('session/wait', { sessionId });

  const toolSession = randomUUID();
  await ask(toolSession, 'Use the host echo');
  const approval = await waitForApproval(engine.frames, 'host-echo');
  assert.equal(approval.params.toolName, 'host_echo');
  assert.equal(engine.frames.some(frame => frame.method === 'tool/execute'), false);
  await reply(approval, { outcome: 'allowed-once' });
  const execution = await waitForFrame(engine.frames, 'tool/execute');
  assert.deepEqual(execution.params, { sessionId: toolSession, callId: 'host-echo', toolName: 'host_echo', input: { text: 'proof' } });
  await reply(execution, { text: 'Host answer: proof' });
  await wait(toolSession);
  assert.match(JSON.stringify(calls.at(-1).messages), /Host answer: proof/);

  const questionSession = randomUUID();
  await ask(questionSession, 'Ask my preference');
  const question = await waitForFrame(engine.frames, 'user-question/ask', ({ params }) => params.sessionId === questionSession);
  assert.equal(question.params.questions[0].id, 'color');
  await reply(question, { answers: [{ id: 'color', selected: ['Blue'] }] });
  await wait(questionSession);
  assert.match(JSON.stringify(calls.at(-1).messages.at(-1)), /Blue/);

  const planSession = randomUUID();
  assert.equal((await ask(planSession, '/plan Write a plan', 'session/query')).kind, 'command');
  const plan = await waitForFrame(engine.frames, 'user-question/ask', ({ params }) => params.sessionId === planSession);
  const review = plan.params.questions[0];
  assert.equal(review.intent.kind, 'plan-review');
  assert.match(review.detail, /Small plan/);
  await reply(plan, { answers: [{ id: review.id, selected: [review.intent.approve] }] });
  await wait(planSession);
  assert.ok((await engine.rpc('session/history', { sessionId: planSession })).events.some(event => event.type === 'plan/mode'));

  const parentId = randomUUID();
  await ask(parentId, 'Delegate the task');
  const start = await waitForFrame(engine.frames, 'subagent.started').catch(async error => {
    const parent = await engine.rpc('session/history', { sessionId: parentId });
    assert.fail(`${error.message.split(', ending')[0]}: ${JSON.stringify(parent.events.find(event => event.type === 'tool/result'))}`);
  });
  assert.equal(start.params.parentSessionId, parentId);
  const finish = await waitForFrame(engine.frames, 'subagent.finished');
  assert.equal(finish.params.childSessionId, start.params.childSessionId);
  assert.match(JSON.stringify(finish.params.lastAssistantMessage), /Child task done/);
  await wait(parentId);

  const rosterPrompt = 'Stock tool fixture ' + JSON.stringify({ id: 'roster', name: 'list_agents', arguments: {} });
  async function inspectRoster(id) {
    await ask(id, rosterPrompt);
    await wait(id);
    const { events } = await engine.rpc('session/history', { sessionId: id });
    const reply = events.find(event => event.type === 'tool/result' && event.data.message.toolCallId === 'roster')?.data.message;
    assert.equal(reply?.isError, false);
    return reply.content.map(block => block.text).join('\n');
  }
  const parentRoster = await inspectRoster(parentId);
  assert.match(parentRoster, /Subagent capacity: running=0, limit=2/);
  assert.match(parentRoster, /lead \[running\]/);
  assert.match(parentRoster, /worker \[inactive\]/);
  const unrelatedRoster = await inspectRoster(randomUUID());
  assert.match(unrelatedRoster, /Subagent capacity: running=0, limit=2/);
  assert.match(unrelatedRoster, /lead \[running\]/);
  assert.doesNotMatch(unrelatedRoster, /worker/);
  await engine.finish();
});

test('selects bundled mobile presets and preserves the choice through restart and import', { timeout: 35_000 }, async t => {
  const directory = await realpath(await mkdtemp(join(tmpdir(), 'dsh-ios-presets-')));
  t.after(() => rm(directory, { recursive: true, force: true }));
  const workspace = join(directory, 'workspace');
  await mkdir(workspace);
  const { endpoint, calls } = await createModel(t);
  const session = { sessionId: randomUUID() };
  const pluginSession = { sessionId: randomUUID() };
  const standard = { presetId: 'mobile-standard', selectable: true };
  const chat = { presetId: 'mobile-chat', selectable: true };
  const prompt = (engine, target, text) => engine.rpc('session/prompt', {
    ...target, contentBlocks: [{ type: 'text', text }],
  });
  const first = await launch(t, directory, workspace, endpoint, 'preset-first');
  const { features } = await first.rpc('runtime/feature-support');
  assert.deepEqual(features.sdkPreset, { state: 'unavailable', reason: 'usesFixedMobileComposition' });
  assert.deepEqual(features.mobileSessionPresets, { state: 'available' });
  const { presets } = await first.rpc('runtime/presets/list');
  assert.deepEqual(presets.map(({ id, isDefault }) => [id, isDefault]), [['mobile-standard', true], ['mobile-chat', false]]);
  assert.ok(presets.every(row => row.broken === undefined));
  await first.rpc('session/working-directory/get', session);
  assert.deepEqual(await first.rpc('session/preset/get', session), standard);
  await assert.rejects(first.rpc('session/preset/select', { ...session, presetId: 'standard' }), /supported mobile preset/);
  assert.deepEqual(await first.rpc('session/preset/select', { ...session, presetId: 'mobile-chat' }), chat);
  await prompt(first, session, 'Mobile chat preset fixture initial turn');
  await first.rpc('session/wait', session);
  assert.deepEqual(await first.rpc('session/preset/get', session), { ...chat, selectable: false });
  await assert.rejects(first.rpc('session/preset/select', { ...session, presetId: 'mobile-standard' }), /already started/);
  assert.ok(first.frames.every(frame => frame.method !== 'approval/request'));
  await prompt(first, pluginSession, 'Deny the next tool');
  const approval = await waitForApproval(first.frames, 'denied-read');
  await first.rpc('host/reply', { requestId: approval.id, result: { outcome: 'rejected' } });
  await first.rpc('session/wait', pluginSession);
  assert.deepEqual(await first.rpc('session/preset/get', pluginSession), { ...standard, selectable: false });
  const { archive } = await first.rpc('session/export', session);
  assert.equal(archive.header.agentPreset, 'mobile-standard');
  assert.ok(archive.events.some(event => event.type === 'agent-preset/selected' && event.data.agentPreset === 'mobile-chat'));
  await first.finish();

  const restarted = await launch(t, directory, workspace, endpoint, 'preset-restarted');
  assert.deepEqual(await restarted.rpc('session/preset/get', session), { ...chat, selectable: false });
  await restarted.rpc('session/resume', session);
  await prompt(restarted, session, 'Mobile chat preset fixture restarted turn');
  await restarted.rpc('session/wait', session);
  assert.deepEqual(calls.at(-1).tools ?? [], []);
  await restarted.finish();

  const imported = await launch(t, directory, workspace, endpoint, 'preset-imported', undefined, 'receiver');
  assert.deepEqual(await imported.rpc('session/import', { archive }), session);
  assert.deepEqual(await imported.rpc('session/preset/get', session), { ...chat, selectable: false });
  await imported.rpc('session/resume', session);
  await prompt(imported, session, 'Mobile chat preset fixture imported turn');
  await imported.rpc('session/wait', session);
  assert.deepEqual(calls.at(-1).tools ?? [], []);
  const priorArchive = structuredClone(archive);
  priorArchive.header.id = randomUUID();
  delete priorArchive.header.agentPreset;
  priorArchive.events.find(event => event.type === 'agent-preset/selected').data.agentPreset = 'standard';
  const priorSession = { sessionId: priorArchive.header.id };
  assert.deepEqual(await imported.rpc('session/import', { archive: priorArchive }), priorSession);
  assert.deepEqual(await imported.rpc('session/preset/get', priorSession), { ...standard, selectable: false });
  await imported.rpc('session/resume', priorSession);
  const { events } = await imported.rpc('session/history', priorSession);
  assert.ok(events.some(event => event.type === 'agent-preset/selected' && event.data.agentPreset === 'standard'));
  await imported.finish();
});

test('exports and imports a root DSH journal with a new workspace and refuses duplicates or corrupt history', { timeout: 30_000 }, async t => {
  const directory = await realpath(await mkdtemp(join(tmpdir(), 'dsh-ios-archive-')));
  t.after(() => rm(directory, { recursive: true, force: true }));
  const source = join(directory, 'source');
  const target = join(directory, 'target');
  await mkdir(join(source, 'nested'), { recursive: true });
  await mkdir(target);
  const { endpoint } = await createModel(t);
  const sessionId = randomUUID();
  const first = await launch(t, directory, source, endpoint, 'export');
  await first.rpc('session/working-directory/set', { sessionId, path: 'nested' });
  const { archive } = await first.rpc('session/export', { sessionId });
  assert.equal(archive.header.id, sessionId);
  assert.equal(archive.header.cwd, source);
  assert.ok(archive.events.some(event => event.data.cwd === join(source, 'nested')));
  await first.finish();

  const second = await launch(t, directory, target, endpoint, 'import', undefined, 'receiver');
  const broken = structuredClone(archive);
  broken.events[0].seq = 2;
  await assert.rejects(second.rpc('session/import', { archive: broken }), /append seq mismatch/);
  assert.deepEqual(await second.rpc('session/import', { archive }), { sessionId });
  await assert.rejects(second.rpc('session/import', { archive }), /already exists/);
  await second.rpc('session/resume', { sessionId });
  assert.deepEqual(await second.rpc('session/working-directory/get', { sessionId }), { cwd: target });
  await second.finish();
});

test('runs allowlisted commands against explicit workspace copies with literal arguments, stdin, deadlines and cancellation', { timeout: 25_000 }, async t => {
  const directory = await mkdtemp(join(tmpdir(), 'dsh-ios-terminal-'));
  t.after(() => rm(directory, { recursive: true, force: true }));
  const workspace = join(directory, 'workspace');
  await mkdir(workspace);
  await writeFile(join(workspace, 'welcome.txt'), 'workspace data\n');
  await writeFile(join(directory, 'outside.txt'), 'outside data');
  const { endpoint } = await createModel(t);
  const engine = await launch(t, directory, workspace, endpoint, 'terminal');
  const run = options => engine.rpc('terminal/run', { runId: randomUUID(), ...options });
  assert.deepEqual(await run({ command: 'cat', args: ['welcome.txt'], workspaceFiles: ['welcome.txt'] }),
    { stdout: 'workspace data\n', stderr: '', exitCode: 0, timedOut: false, cancelled: false });
  assert.equal((await run({ command: 'cat', stdin: 'line from stdin\n' })).stdout, 'line from stdin\n');
  assert.equal((await run({ command: 'node', args: ['--version'] })).stdout, 'v24.23.0\n');
  assert.match((await run({ command: 'node', args: ['--list'] })).stdout, /yaml-to-json/);
  const converted = await run({ command: 'node', args: ['yaml-to-json'], stdin: '标题: 本机\n' });
  assert.equal(converted.exitCode, 0);
  assert.deepEqual(JSON.parse(converted.stdout), { 标题: '本机' });
  const summary = await run({ command: 'node', args: ['text-summary', 'welcome.txt'], workspaceFiles: ['welcome.txt'] });
  assert.equal(summary.exitCode, 0);
  assert.equal(JSON.parse(summary.stdout).lines, 1);
  assert.equal((await run({ command: 'node', args: ['text-summary', 'welcome.txt'] })).exitCode, 2);
  assert.equal((await run({ command: 'node', args: ['-e', 'process.exit(0)'] })).exitCode, 2);
  const invalidYAML = await run({ command: 'node', args: ['yaml-to-json'], stdin: 'value: [' });
  assert.equal(invalidYAML.exitCode, 1);
  assert.equal(invalidYAML.stdout, '');
  assert.match(invalidYAML.stderr, /Unable to convert/);
  const nodeTimeout = await run({ command: 'node', args: ['yaml-to-json'], stdin: 'value: 1', timeoutMs: 10 });
  assert.equal(nodeTimeout.timedOut, true);
  assert.equal(nodeTimeout.exitCode, 124);
  const commands = [
    { command: 'cut', args: ['-d', ':', '-f', '2'], stdin: 'first:second\n', stdout: 'second\n' },
    { command: 'grep', args: ['-F', 'yes'], stdin: 'yes\nno\n', stdout: 'yes\n' },
    { command: 'head', args: ['-n', '1'], stdin: 'first\nlast\n', stdout: 'first\n' },
    { command: 'ls', args: ['-1'], workspaceFiles: ['welcome.txt'], stdout: 'welcome.txt\n' },
    { command: 'printf', args: ['%s\n', 'literal'], stdout: 'literal\n' },
    { command: 'pwd', stdout: '/workspace\n' },
    { command: 'sleep', args: ['0'], stdout: '' },
    { command: 'sort', stdin: 'b\na\n', stdout: 'a\nb\n' },
    { command: 'tail', args: ['-n', '1'], stdin: 'first\nlast\n', stdout: 'last\n' },
    { command: 'tr', args: ['ab', 'AB'], stdin: 'ab\n', stdout: 'AB\n' },
    { command: 'uniq', stdin: 'a\na\nb\n', stdout: 'a\nb\n' },
    { command: 'wc', args: ['-l'], stdin: 'a\nb\n', pattern: /^\s*2\s*$/ },
  ];
  for (const { stdout, pattern, ...options } of commands) {
    const result = await run(options);
    assert.equal(result.exitCode, 0, options.command);
    assert.equal(result.stderr, '', options.command);
    if (pattern) assert.match(result.stdout, pattern, options.command);
    else assert.equal(result.stdout, stdout, options.command);
  }
  assert.equal((await run({ command: 'echo', args: ['$(cat welcome.txt) ; rm welcome.txt'] })).stdout,
    '$(cat welcome.txt) ; rm welcome.txt\n');
  assert.equal((await run({ command: 'cat', args: ['welcome.txt'] })).exitCode, 1);
  await assert.rejects(run({ command: 'cat', args: ['outside.txt'], workspaceFiles: ['../outside.txt'] }), /relative to the workspace/);
  await assert.rejects(run({ command: 'curl', args: ['https://example.com'] }), /unavailable/);
  const timeout = await run({ command: 'sleep', args: ['10'], timeoutMs: 50 });
  assert.equal(timeout.exitCode, 124);
  assert.equal(timeout.timedOut, true);
  const runId = randomUUID();
  const pending = run({ runId, command: 'sleep', args: ['10'], timeoutMs: 5000 });
  await delay(100);
  assert.deepEqual(await engine.rpc('terminal/cancel', { runId }), { cancelled: true });
  const cancelled = await pending;
  assert.equal(cancelled.cancelled, true);
  assert.equal(cancelled.exitCode, 124);
  await engine.finish();
});

test('the stock tools share the confined iOS workspace and keep bash state per agent', { timeout: 35_000 }, async t => {
  const directory = await mkdtemp(join(tmpdir(), 'dsh-ios-stock-tools-'));
  const workspace = join(directory, 'workspace');
  const secret = join(directory, 'private.txt');
  t.after(() => rm(directory, { recursive: true, force: true }));
  await mkdir(workspace);
  await writeFile(secret, 'PRIVATE_MARKER');
  await link(secret, join(workspace, 'linked-private.txt'));
  const { calls, failures, endpoint } = await createModel(t);
  const runtime = await launch(t, directory, workspace, endpoint, 'stock-tools');
  const sessionId = randomUUID();
  async function tool(name, args, outcome = 'allowed-once', owner = sessionId) {
    const id = randomUUID();
    await runtime.rpc('session/prompt', { sessionId: owner, contentBlocks: [{ type: 'text',
      text: `Stock tool fixture ${JSON.stringify({ id, name, arguments: args })}` }] });
    const approval = await waitForApproval(runtime.frames, id).catch(error => {
      if (failures.length) throw failures[0];
      throw error;
    });
    assert.equal(approval.params.toolName, name);
    await runtime.rpc('host/reply', { requestId: approval.id, result: { outcome } });
    await runtime.rpc('session/wait', { sessionId: owner });
    const result = calls.at(-1).messages.at(-1).content.find(block => block.type === 'tool_result' && block.tool_use_id === id);
    assert.ok(result);
    return JSON.stringify(result.content);
  }

  await tool('write', { file_path: 'sample.txt', content: 'bravo\nalpha\n' });
  assert.equal(await readFile(join(workspace, 'sample.txt'), 'utf8'), 'bravo\nalpha\n');
  assert.match(await tool('read', { file_path: '/workspace/sample.txt' }), /bravo/);
  await tool('edit', { file_path: 'sample.txt', old_string: 'bravo', new_string: 'charlie' });
  assert.equal(await readFile(join(workspace, 'sample.txt'), 'utf8'), 'charlie\nalpha\n');
  await tool('apply_patch', { input: '*** Begin Patch\n*** Add File: patched.txt\n+through stock patch\n*** End Patch' });
  assert.equal(await readFile(join(workspace, 'patched.txt'), 'utf8'), 'through stock patch\n');

  const setup = await tool('bash', { command: 'mkdir work; cd work; export DSH_LOCAL_NOTE=portable; sort ../sample.txt > ordered.txt; cat ordered.txt' });
  assert.match(setup, /alpha.*charlie/);
  assert.match(setup, /exit code 0/);
  assert.equal(await readFile(join(workspace, 'work', 'ordered.txt'), 'utf8'), 'alpha\ncharlie\n');
  const next = await tool('bash', { command: 'pwd; echo "$DSH_LOCAL_NOTE"; cat missing.txt' });
  assert.match(next, /\/workspace\/work/);
  assert.match(next, /portable/);
  assert.match(next, /missing.txt.*exit code 1/);
  const anotherAgent = await tool('bash', { command: 'pwd; echo "NOTE=$DSH_LOCAL_NOTE"' }, 'allowed-once', randomUUID());
  assert.match(anotherAgent, /\/workspace\\nNOTE=/);
  assert.doesNotMatch(anotherAgent, /portable/);
  const node = await tool('bash', { command: 'printf "%s\\n" "标题: 本机" | node yaml-to-json' });
  assert.match(node, /标题.*本机/);
  assert.match(node, /exit code 0/);

  assert.match(await tool('read', { file_path: secret }), /outside the accessible workspace/);
  assert.doesNotMatch(await tool('bash', { command: 'cat /private.txt; cat ../../private.txt; cat ../linked-private.txt' }), /PRIVATE_MARKER/);
  await tool('write', { file_path: 'sample.txt', content: 'denied' }, 'rejected');
  assert.equal(await readFile(join(workspace, 'sample.txt'), 'utf8'), 'charlie\nalpha\n');
  assert.equal(await readFile(secret, 'utf8'), 'PRIVATE_MARKER');

  const cancelledCall = 'cancel-stock-bash';
  await runtime.rpc('session/prompt', { sessionId, contentBlocks: [{ type: 'text',
    text: `Stock tool fixture ${JSON.stringify({ id: cancelledCall, name: 'bash',
      arguments: { command: 'printf started > /workspace/started.txt; sleep 15; printf complete > /workspace/complete.txt' } })}` }] });
  const approval = await waitForApproval(runtime.frames, cancelledCall);
  await runtime.rpc('host/reply', { requestId: approval.id, result: { outcome: 'allowed-once' } });
  let started;
  for (let attempt = 0; attempt < 120 && !started; attempt++) {
    started = await readFile(join(workspace, 'started.txt'), 'utf8').catch(error => {
      if (error.code !== 'ENOENT') throw error;
    });
    if (!started) await delay(25);
  }
  assert.equal(started, 'started');
  await runtime.rpc('session/cancel', { sessionId });
  await runtime.rpc('session/wait', { sessionId });
  await assert.rejects(readFile(join(workspace, 'complete.txt'), 'utf8'), { code: 'ENOENT' });
  await runtime.finish();
});

test('exposes native tool calling and refuses the unavailable program transport before execution', { timeout: 20_000 }, async t => {
  const directory = await realpath(await mkdtemp(join(tmpdir(), 'dsh-ios-native-tool-transport-')));
  t.after(() => rm(directory, { recursive: true, force: true }));
  const workspace = join(directory, 'workspace');
  await mkdir(workspace);
  await writeFile(join(workspace, 'welcome.txt'), 'Approved native fixture');
  const { endpoint, calls } = await createModel(t);
  const { rpc, frames, finish } = await launch(t, directory, workspace, endpoint, 'native-transport');
  const { features } = await rpc('runtime/feature-support');
  assert.deepEqual(features.nativeToolCalling, { state: 'available' });
  assert.deepEqual(features.programToolCalling, { state: 'unavailable', reason: 'usesNativeToolRegistry' });
  assert.deepEqual(features.programToolRuntime, { state: 'unavailable', reason: 'requiresIsolatedProgramRuntime' });

  const session = { sessionId: randomUUID() };
  const prompt = text => rpc('session/prompt', { ...session, contentBlocks: [{ type: 'text', text }] });
  await prompt('Try the unavailable program tool');
  await rpc('session/wait', session);
  const rejected = calls.at(-1).messages.at(-1).content.find(block =>
    block.type === 'tool_result' && block.tool_use_id === 'unavailable-program');
  assert.ok(rejected?.is_error);
  assert.match(JSON.stringify(rejected.content), /unknown tool/i);
  assert.ok(!frames.some(frame => frame.method === 'approval/request'));
  const { events } = await rpc('session/history', session);
  assert.ok(!events.some(event => event.type.startsWith('tool/ptc-')));

  await prompt('Try unavailable workspace discovery');
  await rpc('session/wait', session);
  const rejectedList = calls.at(-1).messages.at(-1).content.find(block =>
    block.type === 'tool_result' && block.tool_use_id === 'unavailable-list');
  assert.ok(rejectedList?.is_error);
  assert.match(JSON.stringify(rejectedList.content), /unknown tool/i);
  assert.ok(!frames.some(frame => frame.method === 'approval/request'));

  await prompt('Read the native fixture');
  const approval = await waitForApproval(frames, 'allowed-read');
  assert.equal(approval.params.toolName, 'read_workspace_text');
  await rpc('host/reply', { requestId: approval.id, result: { outcome: 'allowed-once' } });
  await rpc('session/wait', session);
  assert.match(JSON.stringify(calls.at(-1).messages.at(-1)), /Approved native fixture/);
  await finish();
});

test('scopes the opt-in PTC bridge and dispatches nested read and discovery approvals', { timeout: 30_000 }, async t => {
  const directory = await realpath(await mkdtemp(join(tmpdir(), 'dsh-ios-mobile-ptc-')));
  t.after(() => rm(directory, { recursive: true, force: true }));
  const workspace = join(directory, 'workspace');
  await mkdir(workspace);
  await writeFile(join(workspace, 'approved.txt'), 'Approved program fixture');
  await writeFile(join(workspace, 'denied.txt'), 'Never disclose denied fixture');
  await mkdir(join(workspace, 'scan'));
  await mkdir(join(workspace, 'different'));
  await mkdir(join(directory, 'outside'));
  await writeFile(join(workspace, 'scan', 'a.txt'), 'First line\nneedle.* fixture\n');
  await writeFile(join(workspace, 'scan', 'b.txt'), 'needle.* other fixture');
  await writeFile(join(workspace, 'scan', 'literal-negative.txt'), 'needleX must not match');
  await writeFile(join(directory, 'outside', 'excluded.txt'), 'needle.* never enter outside fixture');
  await symlink(join(directory, 'outside'), join(workspace, 'scan', 'link'));
  const budget = join(workspace, 'budget');
  const deepBudget = join(budget, 'a'.repeat(180), 'b'.repeat(180), 'c'.repeat(180), 'd'.repeat(180));
  await mkdir(deepBudget, { recursive: true });
  await writeFile(join(budget, 'oversize.txt'), 'x'.repeat(65_537));
  await Promise.all(Array.from({ length: 50 }, (_, index) =>
    writeFile(join(deepBudget, `match-${index}.txt`), 'needle budget ' + '/'.repeat(180))));
  const { endpoint, calls } = await createModel(t);
  const { rpc, frames, finish } = await launch(t, directory, workspace, endpoint, 'mobile-ptc');
  const session = { sessionId: randomUUID() };
  const rootPreset = { ...session, presetId: 'mobile-ptc' };
  await rpc('session/working-directory/get', session);
  await assert.rejects(rpc('session/preset/select', rootPreset), /supported mobile preset/);
  const bridgeId = randomUUID();
  await rpc('runtime/ptc/enable', { bridgeId });
  await assert.rejects(rpc('runtime/ptc/enable', { bridgeId: randomUUID() }), /already connected/);
  assert.deepEqual((await rpc('runtime/feature-support')).features.programToolCalling, { state: 'available' });
  await rpc('session/preset/select', rootPreset);
  const prompt = (id, code, timeoutMs = 8000) => rpc('session/prompt', { ...session, contentBlocks: [{
    type: 'text', text: 'Stock tool fixture ' + JSON.stringify({ id, name: 'run_code',
      arguments: { code, description: 'Run a synthetic mobile program', timeoutMs } }),
  }] });
  const invoke = (runId, path, callId = randomUUID()) => rpc('runtime/ptc/invoke',
    { bridgeId, runId, namespace: 'tools', name: 'read_workspace_text', args: { path }, callId });
  const discover = (runId, name, args) => rpc('runtime/ptc/invoke',
    { bridgeId, runId, namespace: 'tools', name, args, callId: randomUUID() });
  await prompt('async-read', 'const path: string = "approved.txt"; return await tools.read_workspace_text({path});');
  const first = await waitForFrame(frames, 'ptc/execute');
  assert.equal(first.params.bridgeId, bridgeId);
  assert.match(first.params.source, /return await tools\.read_workspace_text/);
  assert.doesNotMatch(first.params.source, /: string/);
  assert.equal(first.params.discardCompletion, true);
  assert.deepEqual(first.params.bindings, [{ global: 'tools',
    functions: ['read_workspace_text', 'list_workspace_directory', 'search_workspace_text'],
    errorClass: { name: 'ToolCallError', memberNameProperty: 'toolName' } }]);
  const requestKey = randomUUID();
  const allowed = invoke(first.params.runId, 'approved.txt', requestKey);
  allowed.catch(() => {});
  const approval = await waitForFrame(frames, 'approval/request');
  assert.equal(approval.params.toolName, 'read_workspace_text');
  await assert.rejects(invoke(first.params.runId, 'approved.txt', requestKey), /repeated/);
  await assert.rejects(invoke(randomUUID(), 'approved.txt'), /ended/);
  await rpc('host/reply', { requestId: approval.id, result: { outcome: 'allowed-once' } });
  assert.deepEqual(await allowed, { value: 'Approved program fixture' });

  const denied = invoke(first.params.runId, 'denied.txt');
  denied.catch(() => {});
  const secondApproval = await waitForFrame(frames, 'approval/request', frame => frame.id !== approval.id);
  assert.equal(secondApproval.params.toolName, 'read_workspace_text');
  await rpc('host/reply', { requestId: secondApproval.id, result: { outcome: 'rejected' } });
  await assert.rejects(denied, /reject|denied/i);
  await rpc('host/reply', { requestId: first.id, result: { output: [{ type: 'text', text: 'Fixture runner result' }] } });
  await rpc('session/wait', session);
  await assert.rejects(invoke(first.params.runId, 'approved.txt'), /ended/);
  assert.deepEqual(calls[0].tools.map(({ name }) => name), ['run_code']);
  assert.match(JSON.stringify(calls.at(-1).messages.at(-1)), /Fixture runner result/);
  const { events } = await rpc('session/history', session);
  assert.equal(events.filter(event => event.type === 'tool/ptc-dispatch').length, 2);
  assert.doesNotMatch(JSON.stringify(events), /Never disclose denied fixture/);

  const beforeDiscovery = frames.length;
  await prompt('discovery', 'await tools.list_workspace_directory({path: "scan"});');
  const discovery = await waitForFrame(frames, 'ptc/execute', frame => frame.id !== first.id);
  const list = (args) => discover(discovery.params.runId, 'list_workspace_directory', args);
  const search = (args) => discover(discovery.params.runId, 'search_workspace_text', args);
  await assert.rejects(list({ path: '../outside' }), /relative to the workspace/);
  await assert.rejects(list({ path: 'scan', limit: 0 }), /limit|schema/i);
  await assert.rejects(search({ path: 'scan', query: 'bad\nquery' }), /single-line/);
  assert.ok(!frames.slice(beforeDiscovery).some(({ method }) => method === 'approval/request'));
  const pendingList = list({ path: 'scan' });
  const listApproval = await waitForFrame(frames, 'approval/request', frame => frame.params.toolName === 'list_workspace_directory');
  assert.match(JSON.stringify(listApproval.params), /scan/);
  await rpc('session/working-directory/set', { ...session, path: 'different' });
  await rpc('host/reply', { requestId: listApproval.id, result: { outcome: 'allowed-once' } });
  assert.deepEqual(await pendingList, { value: { entries: [
    { name: 'a.txt', type: 'file' }, { name: 'b.txt', type: 'file' }, { name: 'literal-negative.txt', type: 'file' },
  ], truncated: false } });
  await rpc('session/working-directory/set', { ...session, path: workspace });

  const pendingSearch = search({ path: 'scan', query: 'needle.*', limit: 1 });
  const searchApproval = await waitForFrame(frames, 'approval/request', frame => frame.params.toolName === 'search_workspace_text');
  assert.match(JSON.stringify(searchApproval.params), /needle\.\*/);
  await rpc('host/reply', { requestId: searchApproval.id, result: { outcome: 'allowed-once' } });
  assert.deepEqual(await pendingSearch, { value: { matches: [
    { path: 'a.txt', line: 2, text: 'needle.* fixture' },
  ], truncated: true, partial: false } });

  const pendingBudget = search({ path: 'budget', query: 'needle budget', limit: 50 });
  const budgetApproval = await waitForFrame(frames, 'approval/request', frame =>
    frame.params.toolName === 'search_workspace_text' && frame.id !== searchApproval.id);
  await rpc('host/reply', { requestId: budgetApproval.id, result: { outcome: 'allowed-once' } });
  const { value: budgetResult } = await pendingBudget;
  assert.ok(budgetResult.matches.length > 0 && budgetResult.matches.length < 50);
  assert.equal(budgetResult.truncated, true);
  assert.equal(budgetResult.partial, true);
  assert.ok(Buffer.byteLength(JSON.stringify(budgetResult)) < 32 * 1024);

  const pendingLink = list({ path: 'scan/link' });
  pendingLink.catch(() => {});
  const linkApproval = await waitForFrame(frames, 'approval/request', frame =>
    frame.params.toolName === 'list_workspace_directory' && frame.id !== listApproval.id);
  await rpc('host/reply', { requestId: linkApproval.id, result: { outcome: 'allowed-once' } });
  await assert.rejects(pendingLink, /workspace or is a filesystem link/);
  await rpc('host/reply', { requestId: discovery.id, result: { output: [] } });
  await rpc('session/wait', session);
  assert.doesNotMatch(JSON.stringify((await rpc('session/history', session)).events), /never enter outside fixture/);

  await prompt('deadline', 'while (true) {}', 250);
  const timed = await waitForFrame(frames, 'ptc/execute', frame => frame.id !== first.id && frame.id !== discovery.id);
  await waitForFrame(frames, 'ptc/cancelled', ({ params }) => params.runId === timed.params.runId);
  await rpc('session/wait', session);
  assert.match(JSON.stringify(calls.at(-1).messages.at(-1)), /code run failed \(timeout\)/);
  await assert.rejects(rpc('host/reply', { requestId: timed.id, result: { output: [] } }), /expired/);

  await prompt('cancel-approval', 'await tools.read_workspace_text({path: "denied.txt"});');
  const cancelling = await waitForFrame(frames, 'ptc/execute', frame =>
    frame.id !== first.id && frame.id !== discovery.id && frame.id !== timed.id);
  const pending = invoke(cancelling.params.runId, 'denied.txt');
  pending.catch(() => {});
  const pendingApproval = await waitForFrame(frames, 'approval/request',
    frame => frame.params.toolName === 'read_workspace_text' && frame.id !== approval.id && frame.id !== secondApproval.id);
  await rpc('session/cancel', session);
  await waitForFrame(frames, 'ptc/cancelled', ({ params }) => params.runId === cancelling.params.runId && params.bridgeId === bridgeId);
  await assert.rejects(pending, /aborted|cancelled|ended|result discarded/i);
  await assert.rejects(rpc('host/reply', { requestId: pendingApproval.id, result: { outcome: 'allowed-once' } }), /expired/);
  await rpc('session/wait', session);
  assert.doesNotMatch(JSON.stringify((await rpc('session/history', session)).events), /Never disclose denied fixture/);

  await rpc('runtime/ptc/disable', { bridgeId });
  assert.deepEqual((await rpc('runtime/feature-support')).features.programToolRuntime,
    { state: 'unavailable', reason: 'requiresIsolatedProgramRuntime' });
  await finish();
});

test('scopes retained Mobile PTC to one live Agent and retires interrupted environments', { timeout: 45_000 }, async t => {
  const directory = await realpath(await mkdtemp(join(tmpdir(), 'dsh-ios-mobile-ptc-repl-')));
  t.after(() => rm(directory, { recursive: true, force: true }));
  const workspace = join(directory, 'workspace');
  const changedDirectory = join(workspace, 'changed');
  await mkdir(changedDirectory, { recursive: true });
  const { endpoint, calls } = await createModel(t);
  const { rpc, frames, finish } = await launch(t, directory, workspace, endpoint, 'mobile-ptc-repl');
  const bridgeId = randomUUID();
  const session = { sessionId: randomUUID() };
  const second = { sessionId: randomUUID() };
  const third = { sessionId: randomUUID() };
  const presetId = 'mobile-ptc-repl';
  const scopedPresetId = 'mobile-ptc-scoped';
  const reset = target => rpc('runtime/ptc/reset', { bridgeId, ...target });
  const listed = async () => (await rpc('runtime/presets/list')).presets.map(({ id }) => id);
  await rpc('session/working-directory/get', session);
  await rpc('runtime/ptc/enable', { bridgeId });
  assert.ok(!(await listed()).includes(presetId));
  await assert.rejects(rpc('session/preset/select', { ...session, presetId }), /supported mobile preset/);
  await rpc('runtime/ptc/disable', { bridgeId });
  await rpc('runtime/ptc/enable', { bridgeId, supportsRetainedPrograms: true });
  assert.ok((await listed()).includes(presetId));
  assert.ok(!(await listed()).includes(scopedPresetId));
  const legacyFeatures = (await rpc('runtime/feature-support')).features;
  assert.deepEqual(legacyFeatures.programToolRetainedState, { state: 'available' });
  assert.deepEqual(legacyFeatures.programToolScopedRepl, { state: 'unavailable', reason: 'requiresScopedProgramBridge' });
  await assert.rejects(reset(session), /root conversation using Mobile PTC REPL/);
  for (const target of [session, second, third]) {
    await rpc('session/working-directory/get', target);
    await rpc('session/preset/select', { ...target, presetId });
  }

  const read = 'inspect(globalThis.marker);';
  const saved = 'const marker: number = 7; globalThis.marker = marker;';
  const begin = async (target, id, code, timeoutMs = 8000) => {
    const start = frames.length;
    await rpc('session/prompt', { ...target, contentBlocks: [{
      type: 'text', text: 'Stock tool fixture ' + JSON.stringify({ id, name: 'run_code',
        arguments: { code, description: 'Run a retained program fixture', timeoutMs } }),
    }] });
    return waitForFrame(frames, 'ptc/execute', frame => frames.indexOf(frame) >= start);
  };
  const reply = async (target, frame, result = { output: [] }) => {
    await rpc('host/reply', { requestId: frame.id, result });
    await rpc('session/wait', target);
  };
  const released = ownerId => waitForFrame(frames, 'ptc/release',
    ({ params }) => params.bridgeId === bridgeId && params.ownerId === ownerId);

  const first = await begin(session, 'write-state', saved);
  assert.match(first.params.ownerId, /^[a-f0-9-]{36}$/);
  assert.doesNotMatch(first.params.source, /: number/);
  assert.equal(first.params.scoped, undefined);
  await reply(session, first);
  const same = await begin(session, 'read-state', read);
  assert.equal(same.params.ownerId, first.params.ownerId);
  await reply(session, same);

  const separate = await begin(second, 'separate-state', read);
  assert.notEqual(separate.params.ownerId, first.params.ownerId);
  await reply(second, separate);
  const overflow = await begin(third, 'third-state', read);
  assert.notEqual(overflow.params.ownerId, separate.params.ownerId);
  await released(first.params.ownerId);
  await reply(third, overflow);
  const recovered = await begin(session, 'after-eviction', read);
  assert.notEqual(recovered.params.ownerId, first.params.ownerId);
  assert.ok(calls.some(body => JSON.stringify(body.messages).includes('fresh persistent PTC environment')));
  await reply(session, recovered);

  const resetting = await begin(session, 'reset-active', saved);
  assert.equal(resetting.params.ownerId, recovered.params.ownerId);
  assert.deepEqual(await reset(session), {});
  await waitForFrame(frames, 'ptc/cancelled', ({ params }) => params.runId === resetting.params.runId);
  await released(recovered.params.ownerId);
  await assert.rejects(rpc('host/reply', { requestId: resetting.id, result: { output: [] } }), /expired/);
  await rpc('session/wait', session);

  const beforeMove = await begin(session, 'before-move', saved);
  assert.notEqual(beforeMove.params.ownerId, recovered.params.ownerId);
  await reply(session, beforeMove);
  await rpc('session/working-directory/set', { ...session, path: workspace });
  const sameDirectory = await begin(session, 'same-directory', read);
  assert.equal(sameDirectory.params.ownerId, beforeMove.params.ownerId);
  await reply(session, sameDirectory);
  await rpc('session/working-directory/set', { ...session, path: changedDirectory });
  await rpc('session/working-directory/set', { ...session, path: workspace });
  await released(beforeMove.params.ownerId);

  const beforeTimeout = await begin(session, 'before-timeout', saved);
  assert.notEqual(beforeTimeout.params.ownerId, beforeMove.params.ownerId);
  await reply(session, beforeTimeout);
  const timed = await begin(session, 'timeout', saved, 350);
  assert.equal(timed.params.ownerId, beforeTimeout.params.ownerId);
  await waitForFrame(frames, 'ptc/cancelled', ({ params }) => params.runId === timed.params.runId);
  await released(beforeTimeout.params.ownerId);
  await rpc('session/wait', session);

  const beforeStop = await begin(session, 'before-stop', saved);
  assert.notEqual(beforeStop.params.ownerId, beforeTimeout.params.ownerId);
  await reply(session, beforeStop);
  const exception = await begin(session, 'exception', 'throw new Error("fixture");');
  assert.equal(exception.params.ownerId, beforeStop.params.ownerId);
  await reply(session, exception, { output: [], error: { kind: 'exception', message: 'fixture' } });
  await released(beforeStop.params.ownerId);
  const final = await begin(session, 'before-disable', saved);
  assert.notEqual(final.params.ownerId, beforeStop.params.ownerId);
  await reply(session, final);
  await rpc('runtime/ptc/disable', { bridgeId });
  await released(final.params.ownerId);
  assert.ok(!(await listed()).includes(presetId));

  await assert.rejects(rpc('runtime/ptc/enable', { bridgeId, supportsScopedPrograms: true }), /requires retained/);
  await rpc('runtime/ptc/enable', { bridgeId, supportsRetainedPrograms: true, supportsScopedPrograms: true });
  assert.ok((await listed()).includes(scopedPresetId));
  assert.deepEqual((await rpc('runtime/feature-support')).features.programToolScopedRepl, { state: 'available' });
  const scopedSession = { sessionId: randomUUID() };
  await rpc('session/working-directory/get', scopedSession);
  await rpc('session/preset/select', { ...scopedSession, presetId: scopedPresetId });
  const seed = await begin(scopedSession, 'scoped-seed', 'const marker: number = 7; let count = 3;');
  assert.deepEqual(seed.params.scoped, { carryIndices: [], bindingCount: 2 });
  assert.doesNotMatch(seed.params.source, /: number/);
  await reply(scopedSession, seed);
  const redeclare = await begin(scopedSession, 'scoped-redeclare', 'let marker = 11; count += marker;');
  assert.equal(redeclare.params.ownerId, seed.params.ownerId);
  assert.deepEqual(redeclare.params.scoped, { carryIndices: [1], bindingCount: 2 });
  await reply(scopedSession, redeclare);
  await reset(scopedSession);
  await released(seed.params.ownerId);
  const cleared = await begin(scopedSession, 'scoped-cleared', 'inspect(typeof count);');
  assert.notEqual(cleared.params.ownerId, seed.params.ownerId);
  assert.deepEqual(cleared.params.scoped, { carryIndices: [], bindingCount: 0 });
  await reply(scopedSession, cleared);
  await finish();
});

test('reports rc.2 support, marks reading, branches side conversations, and reopens Timeline after restart', { timeout: 30_000 }, async t => {
  const directory = await realpath(await mkdtemp(join(tmpdir(), 'dsh-ios-session-features-')));
  t.after(() => rm(directory, { recursive: true, force: true }));
  const workspace = join(directory, 'workspace');
  await mkdir(workspace);
  const { endpoint } = await createModel(t);
  const app = { enableTimeline: true };
  const runtime = await launch(t, directory, workspace, endpoint, 'features', undefined, 'private', entry, app);
  const { rpc, frames } = runtime;
  const { dshVersion, features } = await rpc('runtime/feature-support');
  assert.equal(dshVersion, '0.3.0-rc.2');
  assert.deepEqual(features.computerUse, { state: 'unavailable', reason: 'desktopHelperRequiresMacOSOrWindows' });
  assert.equal(features.timeline.state, 'available');

  const sessionId = randomUUID();
  const session = { sessionId };
  const instruction = JSON.stringify({ id: 'timeline-plan', name: 'timeline_tree', arguments: { action: 'start', title: 'Review files' } });
  await rpc('session/prompt', { ...session, timeZone: 'Asia/Shanghai',
    contentBlocks: [{ type: 'text', text: `Stock tool fixture ${instruction}` }] });
  const approval = await waitForApproval(frames, 'timeline-plan');
  await rpc('host/reply', { requestId: approval.id, result: { outcome: 'allowed-once' } });
  await rpc('session/wait', session);
  const { params: latest } = await waitForFrame(frames, 'session.reading-changed');
  assert.deepEqual(latest, { ...session, completedTurn: 1, readTurn: 0, failed: false, manualUnread: false });
  assert.deepEqual(await rpc('session/reading/get', session), latest);
  await rpc('session/reading/mark', { ...session, action: 'unread' });
  await rpc('session/reading/mark', { ...session, action: 'acknowledge', throughTurn: 30 });
  assert.deepEqual(await rpc('session/reading/get', session), { ...latest, readTurn: 1, manualUnread: true });
  await rpc('session/reading/mark', { ...session, action: 'read', throughTurn: 0 });
  assert.deepEqual(await rpc('session/reading/get', session), { ...latest, readTurn: 1 });

  const { events } = await rpc('session/history', session);
  assert.equal(events.find(event => event.type === 'user/message').data.source.clientTimeZone, 'Asia/Shanghai');
  const throughSeq = events.at(-1).seq;
  await assert.rejects(rpc('session/side/create', { ...session, throughSeq: throughSeq + 1, title: 'Invalid' }), /missing/);
  const side = await rpc('session/side/create', { ...session, throughSeq, title: 'Side review' });
  assert.equal(side.parentSessionId, sessionId);
  assert.equal(side.inheritedEventCount, throughSeq + 1);
  const branch = { sessionId: side.sessionId };
  await rpc('session/side/rename', { ...branch, title: 'Follow-up notes' });
  const branchHistory = (await rpc('session/history', branch)).events;
  assert.deepEqual(branchHistory.slice(0, throughSeq + 1), events);
  assert.equal(branchHistory.at(-1).data.title, 'Follow-up notes');
  const timeline = await rpc('session/timeline', session);
  assert.equal(timeline.stopped, false);
  assert.equal(timeline.projection.trees[0].title, 'Review files');
  await runtime.finish();

  const restarted = await launch(t, directory, workspace, endpoint, 'features-restart', undefined, 'private', entry, app);
  assert.deepEqual(await restarted.rpc('session/timeline', session), timeline);
  assert.deepEqual(await restarted.rpc('session/reading/get', session), { ...latest, readTurn: 1 });
  await restarted.rpc('session/resume', branch);
  await restarted.rpc('session/side/rename', { ...branch, title: 'Active notes' });
  assert.equal((await restarted.rpc('session/history', branch)).events.at(-1).data.title, 'Active notes');
  await restarted.finish();
});

test('recovers an app-owned 0.2.0 workspace after its iOS data container moves', { timeout: 20_000 }, async t => {
  const directory = await realpath(await mkdtemp(join(tmpdir(), 'dsh-mobile-sandbox-')));
  t.after(() => rm(directory, { recursive: true, force: true }));
  const containerParent = join(directory, 'CoreSimulator', 'Devices', randomUUID(), 'data', 'Containers', 'Data', 'Application');
  const previousHome = join(containerParent, randomUUID());
  const currentHome = join(containerParent, randomUUID());
  const previousWorkspace = join(previousHome, 'Documents', 'workspace');
  const workspace = join(currentHome, 'Documents', 'workspace');
  const dataName = join(relative(directory, currentHome), 'Documents', 'runtime');
  const sessionDirectory = join(directory, dataName, 'sessions');
  await mkdir(sessionDirectory, { recursive: true });
  await mkdir(join(workspace, 'subfolder'), { recursive: true });

  const sessionId = randomUUID();
  const raw = JSON.stringify({
    header: { id: sessionId, version: 4, createdAt: 10, cwd: previousWorkspace, isSeeded: false },
    inheritedEventCount: 0, workspace: previousWorkspace,
    events: [{ type: 'working-directory/change', seq: 0, time: 20, data: { cwd: join(previousWorkspace, 'subfolder') } }],
  });
  const file = join(sessionDirectory, `${sessionId}.session.json`);
  await writeFile(file, raw);
  const { endpoint } = await createModel(t);
  const wrongWorkspace = join(currentHome, 'Documents', 'other');
  await mkdir(wrongWorkspace);
  const wrong = await launch(t, directory, wrongWorkspace, endpoint, 'wrong-workspace', undefined, dataName, entry,
    { applicationDataDirectory: currentHome });
  await assert.rejects(wrong.rpc('session/resume', { sessionId }), /workspace|directory|outside/i);
  assert.equal(await readFile(file, 'utf8'), raw);
  await wrong.finish();

  const right = await launch(t, directory, workspace, endpoint, 'moved-workspace', undefined, dataName, entry,
    { applicationDataDirectory: currentHome });
  const { sessions } = await right.rpc('session/list');
  assert.equal(sessions.find(session => session.header.id === sessionId).header.cwd, workspace);
  assert.equal(await readFile(file, 'utf8'), raw);
  await right.rpc('session/resume', { sessionId });
  assert.deepEqual(await right.rpc('session/working-directory/get', { sessionId }), { cwd: join(workspace, 'subfolder') });
  await right.finish();
});
