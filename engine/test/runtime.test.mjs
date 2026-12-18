import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import { randomUUID } from 'node:crypto';
import { once } from 'node:events';
import { link, mkdir, mkdtemp, readFile, realpath, rm, writeFile } from 'node:fs/promises';
import { createServer } from 'node:http';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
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
      if (latestText.includes('Live-input fixture')) {
        await streamModel(response, ['Live-input fixture received.']);
      } else if (latest?.some(block => block.type === 'tool_result')) {
        await streamModel(response, ['Result received.']);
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

async function launch(t, directory, workspace, endpoint, runtimeName, tools, dataName = 'private', engineEntry = entry) {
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
    baseURL: endpoint, apiKey: key, approvalRequests: true, capabilities: { userQuestions: true }, tools });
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
  await second.rpc('session/resume', { sessionId: interruptedId });
  const recovered = await second.rpc('session/history', { sessionId: interruptedId, offset: incomplete.nextOffset });
  assert.ok(recovered.events.some(event => event.type === 'turn/end' && event.data.reason.kind === 'interrupted'));
  assert.equal(calls.length, 2);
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
  await engine.finish();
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
