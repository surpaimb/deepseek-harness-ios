import assert from 'node:assert/strict';
import { once } from 'node:events';
import { mkdir, mkdtemp, realpath, rm, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { Readable, Writable } from 'node:stream';
import { test } from 'node:test';
import { ClientSideConnection, ndJsonStream, PROTOCOL_VERSION } from '@agentclientprotocol/sdk';
import { startFixture } from '../../Examples/VerificationApp/mock-model.mjs';
import { createRuntime } from '../runtime.mjs';

async function open(t, dataDirectory, workspace, baseURL, decidePermission = selectAllow) {
  const runtime = await createRuntime(dataDirectory, {
    notify() {},
    request(method) {
      throw new Error(`ACP request unexpectedly escaped to the iOS SDK transport: ${method}`);
    },
  });
  t.after(() => runtime.close());
  await runtime.dispatch('initialize', {
    cwd: workspace, provider: 'deepseek-official', model: 'deepseek-v4-pro',
    apiKey: 'dsh-simulator-fixture', baseURL, approvalRequests: true,
  });
  const bridge = await runtime.openAcp();
  const stream = ndJsonStream(Writable.toWeb(bridge.input), Readable.toWeb(bridge.output));
  const updates = [];
  const approvals = [];
  const connection = new ClientSideConnection(() => ({
    sessionUpdate(params) { updates.push(params); },
    requestPermission(params) {
      approvals.push(params);
      return decidePermission(params);
    },
  }), stream);
  const initialize = await connection.initialize({ protocolVersion: PROTOCOL_VERSION, clientCapabilities: {} });
  assert.equal(initialize.protocolVersion, PROTOCOL_VERSION);
  assert.ok(initialize.agentCapabilities.sessionCapabilities.list);
  assert.ok(initialize.agentCapabilities.sessionCapabilities.resume);
  return { connection, updates, approvals, rpc: (method, params) => runtime.dispatch(method, params),
    disconnect: () => bridge.close(), close: () => runtime.close() };
}

function choosePermission(params, kind) {
  const option = params.options.find(entry => entry.kind === kind);
  assert.ok(option, `expected the official ${kind} option`);
  return { outcome: { outcome: 'selected', optionId: option.optionId } };
}

function selectAllow(params) {
  return choosePermission(params, 'allow_once');
}

async function fixture(t) {
  const root = await mkdtemp(join(tmpdir(), 'dsh-ios-acp-'));
  const workspace = join(root, 'workspace');
  const dataDirectory = join(root, 'runtime');
  const marker = 'dsh-simulator-marker-00000000-0000-4000-8000-000000000000';
  await mkdir(workspace);
  await mkdir(dataDirectory);
  await writeFile(join(workspace, 'welcome.txt'), marker);
  t.after(() => rm(root, { recursive: true, force: true }));
  const cwd = await realpath(workspace);

  const model = startFixture(0);
  t.after(() => { model.closeAllConnections(); model.close(); });
  const modelRequests = [];
  model.prependListener('request', request => {
    const chunks = [];
    request.on('data', chunk => chunks.push(chunk));
    request.once('end', () => modelRequests.push(Buffer.concat(chunks).toString('utf8')));
  });
  await once(model, 'listening');
  const baseURL = `http://127.0.0.1:${model.address().port}`;
  return { cwd, dataDirectory, baseURL, marker, modelRequests };
}

test('official ACP client drives the stock DSH ACP profile over app-owned streams', { timeout: 35_000 }, async t => {
  const { cwd, dataDirectory, baseURL, marker, modelRequests } = await fixture(t);
  const first = await open(t, dataDirectory, cwd, baseURL);
  const { sessionId } = await first.connection.newSession({ cwd, mcpServers: [] });
  const response = await first.connection.prompt({ sessionId, prompt: [{ type: 'text', text: 'Read welcome.txt' }] });
  assert.equal(response.stopReason, 'end_turn');
  assert.equal(first.approvals.length, 1);
  assert.equal(first.approvals[0].sessionId, sessionId);
  assert.ok(first.updates.some(({ update }) => update.sessionUpdate === 'tool_call'));
  assert.ok(first.updates.some(({ update }) => update.sessionUpdate === 'agent_message_chunk'));
  assert.ok(modelRequests.some(request => request.includes(marker)));
  await first.connection.closeSession({ sessionId });
  await first.close();

  const second = await open(t, dataDirectory, cwd, baseURL);
  const listed = await second.connection.listSessions({ cwd });
  assert.ok(listed.sessions.some(session => session.sessionId === sessionId));
  await second.connection.resumeSession({ sessionId, cwd, mcpServers: [] });
  const resumed = await second.connection.prompt({
    sessionId, prompt: [{ type: 'text', text: 'Verify saved simulator smoke context' }],
  });
  assert.equal(resumed.stopReason, 'end_turn');
  assert.match(modelRequests.at(-1), new RegExp(marker));
  assert.ok(second.updates.some(({ update }) => update.sessionUpdate === 'agent_message_chunk' &&
    update.content.text.includes(marker)));
  assert.equal(second.approvals.length, 0);
  await second.connection.closeSession({ sessionId });
  await second.close();
});

test('restores the Chat tool restriction on the app-owned ACP session', { timeout: 25_000 }, async t => {
  const { cwd, dataDirectory, baseURL, modelRequests } = await fixture(t);
  const first = await open(t, dataDirectory, cwd, baseURL);
  const { sessionId } = await first.connection.newSession({ cwd, mcpServers: [] });
  assert.deepEqual(await first.rpc('session/preset/get', { sessionId }), { presetId: 'mobile-standard', selectable: true });
  assert.deepEqual(await first.rpc('session/preset/select', { sessionId, presetId: 'mobile-chat' }),
    { presetId: 'mobile-chat', selectable: true });
  await first.connection.closeSession({ sessionId });
  await first.close();

  const second = await open(t, dataDirectory, cwd, baseURL);
  await second.connection.resumeSession({ sessionId, cwd, mcpServers: [] });
  const response = await second.connection.prompt({ sessionId, prompt: [{ type: 'text', text: 'Hello from ACP Chat' }] });
  assert.equal(response.stopReason, 'end_turn');
  assert.deepEqual(JSON.parse(modelRequests.at(-1)).tools ?? [], []);
  assert.equal(second.approvals.length, 0);
  assert.deepEqual(await second.rpc('session/preset/get', { sessionId }), { presetId: 'mobile-chat', selectable: false });
  await second.connection.closeSession({ sessionId });
  await second.close();
});

test('official ACP rejection and disconnect leave an unapproved workspace file undisclosed', { timeout: 35_000 }, async t => {
  const { cwd, dataDirectory, baseURL, marker, modelRequests } = await fixture(t);
  const denied = await open(t, dataDirectory, cwd, baseURL, params => choosePermission(params, 'reject_once'));
  const first = await denied.connection.newSession({ cwd, mcpServers: [] });
  await denied.connection.prompt({ sessionId: first.sessionId, prompt: [{ type: 'text', text: 'Read welcome.txt' }] });
  assert.equal(denied.approvals.length, 1);
  assert.ok(modelRequests.length >= 2);
  assert.ok(modelRequests.every(request => !request.includes(marker)));
  await denied.connection.closeSession({ sessionId: first.sessionId });
  await denied.close();

  const pending = Promise.withResolvers();
  const second = await open(t, dataDirectory, cwd, baseURL, () => {
    pending.resolve();
    return new Promise(() => {});
  });
  const { sessionId } = await second.connection.newSession({ cwd, mcpServers: [] });
  const stopped = assert.rejects(second.connection.prompt({
    sessionId, prompt: [{ type: 'text', text: 'Read welcome.txt' }],
  }));
  await pending.promise;
  await second.disconnect();
  await stopped;
  assert.equal(second.approvals.length, 1);
  assert.ok(modelRequests.every(request => !request.includes(marker)));
  await second.close();

  const resumed = await open(t, dataDirectory, cwd, baseURL);
  await resumed.connection.resumeSession({ sessionId, cwd, mcpServers: [] });
  await resumed.connection.closeSession({ sessionId });
  await resumed.close();
});
