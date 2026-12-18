import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import { once } from 'node:events';
import { mkdir, mkdtemp, rm } from 'node:fs/promises';
import { createServer } from 'node:http';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { test } from 'node:test';
import { setTimeout as delay } from 'node:timers/promises';
import { createRuntime } from '../runtime.mjs';

test('official schedule keeps scoped tasks and delivers one missed prompt to the original DSH session', { timeout: 14_000 }, async t => {
  const directory = await mkdtemp(join(tmpdir(), 'dsh-mobile-schedule-'));
  const state = join(directory, 'state');
  const project = join(directory, 'workspace');
  const alternate = join(directory, 'alternate');
  await Promise.all([state, project, alternate].map(path => mkdir(path)));
  const sessionId = randomUUID();
  const model = 'schedule-fixture';
  const requests = [];
  const server = createServer(async (request, response) => {
    const chunks = [];
    for await (const bytes of request) chunks.push(bytes);
    requests.push(JSON.parse(Buffer.concat(chunks)).messages);
    response.writeHead(200, { 'Content-Type': 'text/event-stream' });
    response.end('data: ' + JSON.stringify({
      id: 'schedule', object: 'chat.completion.chunk', created: 1, model,
      choices: [{ index: 0, delta: { role: 'assistant', content: 'Scheduled answer' }, finish_reason: 'stop' }],
    }) + '\n\ndata: [DONE]\n\n');
  });
  const listening = once(server, 'listening');
  server.listen(0, '127.0.0.1');
  await listening;

  const events = [];
  let runtime;
  t.after(async () => {
    await runtime?.close();
    server.closeAllConnections();
    server.close();
    await rm(directory, { recursive: true, force: true });
  });
  async function open(cwd) {
    runtime = await createRuntime(state, {
      notify(method, params) { events.push({ method, params }); },
      request() { throw new Error('This fixture does not request tools'); },
    });
    await runtime.dispatch('initialize', {
      cwd, provider: 'openai-compatible', model, approvalRequests: true,
      apiKey: 'synthetic', baseURL: `http://127.0.0.1:${server.address().port}/v1`,
    });
  }
  const call = (method, args = {}) => runtime.dispatch(method, args);
  const target = { kind: 'session', sessionId };
  const timing = { kind: 'after', after_seconds: 2 };

  await open(project);
  await call('session/working-directory/get', { sessionId });
  const task = await call('schedule/create', { title: 'Reopen fixture', prompt: 'DSH-TIMED-MARKER', timing, target });
  assert.equal(task.status, 'active');
  await runtime.close();
  await open(alternate);
  assert.deepEqual((await call('schedule/list')).items, []);
  await assert.rejects(call('schedule/create', { title: 'Cross workspace', prompt: 'Denied', timing, target }), /this workspace/);
  await delay(2100);
  assert.equal(requests.length, 0);
  await runtime.close();
  await open(project);
  const deadline = Date.now() + 6000;
  while ((await call('schedule/view', { id: task.id })).status !== 'ended' && Date.now() < deadline) await delay(25);
  await call('session/wait', { sessionId });
  const record = await call('schedule/view', { id: task.id });
  assert.equal(record.status, 'ended');
  assert.equal(record.lastDelivery.targetSessionId, sessionId);
  assert.equal(requests.length, 1);
  assert.match(JSON.stringify(requests[0]), /DSH-TIMED-MARKER/);
  assert.equal((await call('schedule/history', { id: task.id, limit: 10 })).records.length, 1);
  assert.ok(events.some(event => event.method === 'schedule.changed'));
  assert.equal((await call('schedule/edit', {
    id: task.id, action: 'update', expectedUpdatedAt: 'stale', patch: { title: 'stale edit' },
  })).code, 'schedule_conflict');
  assert.equal((await call('schedule/edit', {
    id: task.id, action: 'update', expectedUpdatedAt: record.updatedAt, patch: { title: 'Updated title' },
  })).title, 'Updated title');

  await runtime.close();
  await open(project);
  assert.equal((await call('schedule/view', { id: task.id })).title, 'Updated title');
  assert.equal((await call('schedule/history', { id: task.id, limit: 10 })).records.length, 1);
  assert.equal((await call('schedule/edit', { id: task.id, action: 'delete' })).deleted, true);
  assert.deepEqual((await call('schedule/list')).items, []);
  assert.equal(requests.length, 1);
});
