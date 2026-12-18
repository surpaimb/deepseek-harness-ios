import assert from 'node:assert/strict';
import { once } from 'node:events';
import { mkdir, mkdtemp, readFile, readdir, realpath, rm, symlink, unlink, writeFile } from 'node:fs/promises';
import { createServer } from 'node:http';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { Readable, Writable } from 'node:stream';
import { test } from 'node:test';
import { ClientSideConnection, ndJsonStream, PROTOCOL_VERSION } from '@agentclientprotocol/sdk';
import { PNG } from 'pngjs';
import { createRuntime } from '../runtime.mjs';

async function fixture(t) {
  const directory = await realpath(await mkdtemp(join(tmpdir(), 'dsh-ios-session-trash-')));
  const workspace = join(directory, 'workspace');
  const nested = join(workspace, 'nested');
  const state = join(directory, 'account');
  const otherAccount = join(directory, 'other-account');
  await mkdir(nested, { recursive: true });
  await mkdir(state);
  await mkdir(otherAccount);
  const runtimes = new Set();
  const requests = [];
  const model = 'trash-fixture';
  const server = createServer(async (request, response) => {
    const chunks = [];
    for await (const chunk of request) chunks.push(chunk);
    requests.push(JSON.parse(Buffer.concat(chunks)));
    response.setHeader('Content-Type', 'text/event-stream');
    response.end(`data: ${JSON.stringify({
      id: 'chatcmpl-trash', object: 'chat.completion.chunk', created: 1, model,
      choices: [{ index: 0, delta: { role: 'assistant', content: 'The fixture responded.' }, finish_reason: 'stop' }],
    })}\n\ndata: [DONE]\n\n`);
  });
  const listening = once(server, 'listening');
  server.listen(0, '127.0.0.1');
  t.after(async () => {
    await Promise.all([...runtimes].map(runtime => runtime.close()));
    server.closeAllConnections();
    server.close();
    await rm(directory, { recursive: true, force: true });
  });
  await listening;

  async function open(cwd = workspace, account = state) {
    const runtime = await createRuntime(account, { notify() {}, request() { throw new Error('Unexpected tool request'); } });
    runtimes.add(runtime);
    await runtime.dispatch('initialize', {
      cwd, provider: 'openai-compatible', model, apiKey: 'synthetic',
      inputModalities: ['text', 'image'], approvalRequests: true,
      baseURL: `http://127.0.0.1:${server.address().port}/v1`,
    });
    return {
      dispatch: runtime.dispatch,
      async acp() {
        const bridge = await runtime.openAcp();
        const stream = ndJsonStream(Writable.toWeb(bridge.input), Readable.toWeb(bridge.output));
        const connection = new ClientSideConnection(() => ({
          sessionUpdate() {},
          requestPermission() { return { outcome: { outcome: 'cancelled' } }; },
        }), stream);
        await connection.initialize({ protocolVersion: PROTOCOL_VERSION, clientCapabilities: {} });
        return connection;
      },
      async close() {
        await runtime.close();
        runtimes.delete(runtime);
      },
    };
  }

  return { directory, nested, open, otherAccount, requests, state, workspace };
}

test('official DSH closes, trashes and restores an image Session across scopes and restarts', { timeout: 40_000 }, async t => {
  const { nested, open, otherAccount, requests, state, workspace } = await fixture(t);
  const original = await open();
  const acp = await original.acp();
  const { sessionId } = await acp.newSession({ cwd: nested, mcpServers: [] });
  const selector = { sessionId };
  const image = PNG.sync.write({ width: 2, height: 1, data: Buffer.from([10, 30, 60, 255, 80, 5, 3, 255]) });
  assert.equal((await acp.prompt({ ...selector, prompt: [
    { type: 'text', text: 'Remember this synthetic image.' },
    { type: 'image', data: image.toString('base64'), mimeType: 'image/png' },
  ] })).stopReason, 'end_turn');
  const { archive } = await original.dispatch('session/export', selector);
  assert.equal(archive.version, 2);
  assert.equal(archive.images.length, 1);
  assert.ok(!Object.hasOwn(archive, 'workspace'));
  assert.deepEqual((await original.dispatch('session/trash/candidates', {})).sessions, []);
  await assert.rejects(original.dispatch('session/trash/move', selector), /Close this session/);
  await acp.closeSession(selector);
  const candidate = { sessionId, createdAt: archive.header.createdAt, eventCount: archive.events.length };
  assert.deepEqual((await original.dispatch('session/trash/candidates', {})).sessions, [candidate]);

  const basename = `${sessionId}.session.json`;
  const activePath = join(state, 'sessions', basename);
  const trashPath = join(state, 'sessions', 'trash', basename);
  const before = await readFile(activePath);
  assert.deepEqual(await original.dispatch('session/trash/move', selector), { changed: true });
  assert.deepEqual(await original.dispatch('session/trash/move', selector), { changed: false });
  await assert.rejects(readFile(activePath), { code: 'ENOENT' });
  assert.deepEqual(await readFile(trashPath), before);
  assert.deepEqual((await acp.listSessions({ cwd: nested })).sessions, []);
  assert.deepEqual((await original.dispatch('session/list', {})).sessions, []);
  assert.deepEqual((await original.dispatch('session/trash/list', {})).sessions, [candidate]);
  assert.deepEqual((await original.dispatch('session/trash/candidates', {})).sessions, []);
  await original.close();

  const alternateWorkspace = await open(nested);
  assert.deepEqual((await alternateWorkspace.dispatch('session/trash/list', {})).sessions, []);
  await assert.rejects(alternateWorkspace.dispatch('session/trash/restore', selector), /not found/i);
  await alternateWorkspace.close();
  const alternateAccount = await open(workspace, otherAccount);
  assert.deepEqual((await alternateAccount.dispatch('session/trash/list', {})).sessions, []);
  await assert.rejects(alternateAccount.dispatch('session/trash/restore', selector), /not found/i);
  await alternateAccount.close();

  const reopened = await open();
  const resumedAcp = await reopened.acp();
  await assert.rejects(resumedAcp.resumeSession({ ...selector, cwd: nested, mcpServers: [] }));
  await assert.rejects(reopened.dispatch('session/history', selector), /not found/i);
  await assert.rejects(reopened.dispatch('session/export', selector), /not found/i);
  await assert.rejects(reopened.dispatch('session/import', { archive }), /Restore this session/);
  await assert.rejects(reopened.dispatch('session/working-directory/get', selector), /Restore this session/);
  await assert.rejects(reopened.dispatch('session/trash/purge', {
    ...selector, confirmSessionId: sessionId, expectedEventCount: candidate.eventCount - 1,
  }), /session changed/i);
  assert.deepEqual(await reopened.dispatch('session/trash/restore', selector), { changed: true });
  assert.deepEqual(await reopened.dispatch('session/trash/restore', selector), { changed: false });
  assert.deepEqual((await reopened.dispatch('session/trash/candidates', {})).sessions, [candidate]);
  assert.deepEqual(await readFile(activePath), before);
  await assert.rejects(readFile(trashPath), { code: 'ENOENT' });
  assert.deepEqual((await reopened.dispatch('session/export', selector)).archive, archive);
  assert.deepEqual(await readdir(join(state, 'attachments', 'images')), [archive.images[0].attachmentId]);
  const alternateAfterRestore = await open(nested);
  assert.deepEqual((await alternateAfterRestore.dispatch('session/trash/candidates', {})).sessions, []);
  await alternateAfterRestore.close();

  await resumedAcp.resumeSession({ ...selector, cwd: nested, mcpServers: [] });
  assert.equal((await resumedAcp.prompt({ ...selector, prompt: [{ type: 'text', text: 'Continue after restore.' }] })).stopReason,
    'end_turn');
  assert.ok(requests.at(-1).messages.flatMap(message => message.content).some(block => block?.type === 'image_url'));
});

test('image purge reclaims exclusive attachments and preserves any references across workspaces and accounts', { timeout: 30_000 }, async t => {
  const { nested, open, otherAccount, state, workspace } = await fixture(t);
  const image = value => ({ type: 'image', mimeType: 'image/png', data: PNG.sync.write({
    width: 1, height: 1, data: Buffer.from([value, 34, 56, 255]),
  }).toString('base64') });
  const shared = image(12), late = image(34), exclusive = image(56);
  async function add(scope, cwd, ...images) {
    const peer = await scope.acp();
    const selector = await peer.newSession({ cwd, mcpServers: [] });
    assert.equal((await peer.prompt({ ...selector, prompt: [
      { type: 'text', text: 'Save only these synthetic images.' }, ...images,
    ] })).stopReason, 'end_turn');
    const { archive } = await scope.dispatch('session/export', selector);
    await peer.closeSession(selector);
    return { selector, archive };
  }
  const secondAccount = await open(workspace, otherAccount);
  const other = await add(secondAccount, workspace, exclusive);
  await secondAccount.close();

  const differentWorkspace = await open(nested);
  const preserved = await add(differentWorkspace, nested, shared);
  assert.deepEqual(await differentWorkspace.dispatch('session/trash/move', preserved.selector), { changed: true });
  await differentWorkspace.close();

  const original = await open();
  const target = await add(original, workspace, shared, late, exclusive);
  const [sharedId, lateId, exclusiveId] = target.archive.images.map(item => item.attachmentId);
  assert.equal(preserved.archive.images[0].attachmentId, sharedId);
  assert.equal(other.archive.images[0].attachmentId, exclusiveId);
  const confirm = { ...target.selector, confirmSessionId: target.selector.sessionId, expectedEventCount: target.archive.events.length };
  assert.deepEqual(await original.dispatch('session/trash/move', target.selector), { changed: true });
  await original.dispatch('session/working-directory/get', { sessionId: 'unrelated-active-writer' });
  assert.deepEqual(await original.dispatch('session/trash/purge', confirm), { changed: true, attachmentCleanupPending: true });
  const images = join(state, 'attachments', 'images');
  assert.deepEqual(new Set(await readdir(images)), new Set([sharedId, lateId, exclusiveId]));
  const markerPath = join(state, 'sessions', 'trash', `${target.selector.sessionId}.session.json`);
  const pending = JSON.parse(await readFile(markerPath, 'utf8'));
  assert.deepEqual(new Set(pending.pendingImages), new Set([sharedId, lateId, exclusiveId]));
  await assert.rejects(original.dispatch('session/trash/restore', target.selector), /not found/i);
  await original.close();

  const anotherWorkspace = await open(nested);
  await assert.rejects(anotherWorkspace.dispatch('session/trash/purge', confirm), /not found/i);
  const newReference = await add(anotherWorkspace, nested, late);
  assert.equal(newReference.archive.images[0].attachmentId, lateId);
  assert.deepEqual(await readFile(join(images, exclusiveId)), Buffer.from(other.archive.images[0].data, 'base64'));
  await anotherWorkspace.close();

  const recovered = await open();
  assert.deepEqual(await readdir(images).then(objects => new Set(objects)), new Set([sharedId, lateId]));
  const cleaned = JSON.parse(await readFile(markerPath, 'utf8'));
  assert.deepEqual(cleaned, { purged: target.selector.sessionId, scopeKey: pending.scopeKey });
  assert.deepEqual(await recovered.dispatch('session/trash/purge', confirm), { changed: false });
  await assert.rejects(recovered.dispatch('session/import', { archive: target.archive }), /permanently deleted/);
  assert.deepEqual(await readFile(join(otherAccount, 'attachments', 'images', exclusiveId)),
    Buffer.from(other.archive.images[0].data, 'base64'));
  await recovered.close();

  const verifySurvivors = await open(nested);
  assert.deepEqual(await verifySurvivors.dispatch('session/trash/restore', preserved.selector), { changed: true });
  for (const item of [preserved, newReference]) {
    assert.deepEqual((await verifySurvivors.dispatch('session/export', item.selector)).archive.images, item.archive.images);
  }
  const last = { ...preserved.selector, confirmSessionId: preserved.selector.sessionId };
  assert.deepEqual(await verifySurvivors.dispatch('session/trash/move', last), { changed: true });
  assert.deepEqual(await verifySurvivors.dispatch('session/trash/purge', last), { changed: true });
  await assert.rejects(readFile(join(images, sharedId)), { code: 'ENOENT' });
  assert.deepEqual(await readdir(images), [lateId]);
});

test('image purge leaves a durable retry when a candidate object is unsafe', { timeout: 20_000 }, async t => {
  const { directory, open, state, workspace } = await fixture(t);
  const original = await open();
  const peer = await original.acp();
  const selector = await peer.newSession({ cwd: workspace, mcpServers: [] });
  const image = PNG.sync.write({ width: 1, height: 1, data: Buffer.from([10, 30, 60, 255]) });
  assert.equal((await peer.prompt({ ...selector, prompt: [{ type: 'image', mimeType: 'image/png', data: image.toString('base64') }] })).stopReason,
    'end_turn');
  const { archive } = await original.dispatch('session/export', selector);
  await peer.closeSession(selector);
  assert.deepEqual(await original.dispatch('session/trash/move', selector), { changed: true });
  const stored = join(state, 'attachments', 'images', archive.images[0].attachmentId);
  const unrelated = join(directory, 'independent-file');
  await writeFile(unrelated, 'unrelated data');
  await unlink(stored);
  await symlink(unrelated, stored);
  const confirmation = { ...selector, confirmSessionId: selector.sessionId };
  assert.deepEqual(await original.dispatch('session/trash/purge', confirmation), { changed: true, attachmentCleanupPending: true });
  const marker = join(state, 'sessions', 'trash', `${selector.sessionId}.session.json`);
  assert.deepEqual(JSON.parse(await readFile(marker, 'utf8')).pendingImages, [archive.images[0].attachmentId]);
  await original.close();

  const stillUnsafe = await open();
  assert.deepEqual(await stillUnsafe.dispatch('session/trash/purge', confirmation), { changed: false, attachmentCleanupPending: true });
  assert.deepEqual((await stillUnsafe.dispatch('session/trash/list', {})).sessions, []);
  assert.equal(await readFile(unrelated, 'utf8'), 'unrelated data');
  await stillUnsafe.close();
  await unlink(stored);
  await writeFile(stored, Buffer.from(archive.images[0].data, 'base64'));

  await open();
  assert.equal(Object.hasOwn(JSON.parse(await readFile(marker, 'utf8')), 'pendingImages'), false);
  await assert.rejects(readFile(stored), { code: 'ENOENT' });
  assert.equal(await readFile(unrelated, 'utf8'), 'unrelated data');
});

test('legacy SDK sessions survive close, and schedules prevent conflicting trash moves', { timeout: 30_000 }, async t => {
  const { nested, open, state } = await fixture(t);
  const sessionId = 'legacy-session';
  const selector = { sessionId };
  const original = await open();
  await original.dispatch('session/working-directory/get', selector);
  await assert.rejects(original.dispatch('session/trash/move', selector), /Close this session/);
  await original.close();
  const journal = join(state, 'sessions', `${sessionId}.session.json`);
  const legacy = JSON.parse(await readFile(journal, 'utf8'));
  delete legacy.workspace;
  await writeFile(journal, JSON.stringify(legacy));

  const alternateWorkspace = await open(nested);
  await assert.rejects(alternateWorkspace.dispatch('session/trash/move', selector), /not found/i);
  await alternateWorkspace.close();

  const runtime = await open();
  const [scheduled, moveWhileScheduled] = await Promise.allSettled([
    runtime.dispatch('schedule/create', {
      title: 'Synthetic task', prompt: 'Never delivered in this test.', timing: { kind: 'after', after_seconds: 3600 },
      target: { kind: 'session', sessionId },
    }),
    runtime.dispatch('session/trash/move', selector),
  ]);
  assert.equal(scheduled.status, 'fulfilled');
  assert.equal(moveWhileScheduled.status, 'rejected');
  assert.match(moveWhileScheduled.reason.message, /Retarget or remove schedules/);
  await runtime.dispatch('schedule/edit', { id: scheduled.value.id, action: 'delete' });
  assert.deepEqual(await runtime.dispatch('session/trash/move', selector), { changed: true });
  assert.deepEqual(await runtime.dispatch('session/trash/restore', selector), { changed: true });
  assert.deepEqual(JSON.parse(await readFile(journal, 'utf8')), legacy);
  const confirmed = { ...selector, confirmSessionId: sessionId };
  await assert.rejects(runtime.dispatch('session/trash/purge', confirmed), /Move this session to the trash/);
  assert.deepEqual(await runtime.dispatch('session/trash/move', selector), { changed: true });
  await assert.rejects(runtime.dispatch('session/trash/purge', { ...selector, confirmSessionId: 'different' }),
    /Confirm the exact session/);
  assert.deepEqual(await runtime.dispatch('session/trash/purge', confirmed), { changed: true });
  const marker = JSON.parse(await readFile(join(state, 'sessions', 'trash', `${sessionId}.session.json`), 'utf8'));
  assert.deepEqual(Object.keys(marker), ['purged', 'scopeKey']);
  assert.equal(marker.purged, sessionId);
  await runtime.close();

  const fresh = await open();
  assert.deepEqual(await fresh.dispatch('session/trash/purge', confirmed), { changed: false });
  assert.deepEqual((await fresh.dispatch('session/trash/list', {})).sessions, []);
  await assert.rejects(fresh.dispatch('session/trash/restore', selector), /not found/i);
  await assert.rejects(fresh.dispatch('session/working-directory/get', selector), /permanently deleted/);
});

test('permanent deletion keeps root journals with retained children intact', { timeout: 20_000 }, async t => {
  const { open, state } = await fixture(t);
  const sessionId = 'synthetic-root';
  const original = await open();
  await original.dispatch('session/working-directory/get', { sessionId });
  await original.close();
  const path = join(state, 'sessions', `${sessionId}.session.json`);
  const saved = JSON.parse(await readFile(path, 'utf8'));
  const child = { ...saved, header: { ...saved.header, id: 'synthetic-child', parentSession: sessionId,
    origin: 'subagent', delegationDepth: 1 } };
  await writeFile(join(state, 'sessions', 'synthetic-child.session.json'), JSON.stringify(child));
  const runtime = await open();
  assert.deepEqual(await runtime.dispatch('session/trash/move', { sessionId }), { changed: true });
  await assert.rejects(runtime.dispatch('session/trash/purge', { sessionId, confirmSessionId: sessionId }),
    /retained child sessions/);
  assert.deepEqual(await runtime.dispatch('session/trash/restore', { sessionId }), { changed: true });
  assert.deepEqual(JSON.parse(await readFile(path, 'utf8')), saved);
});

test('trash refuses symlinked directories and path-shaped identities', { timeout: 20_000 }, async t => {
  const { directory, open, state } = await fixture(t);
  const sessionId = 'symlink-fixture';
  const original = await open();
  await original.dispatch('session/working-directory/get', { sessionId });
  await original.close();
  const filename = `${sessionId}.session.json`;
  const external = join(directory, 'unrelated');
  await mkdir(external);
  await writeFile(join(external, filename), 'synthetic independent data');
  await symlink(external, join(state, 'sessions', 'trash'));
  const runtime = await open();
  await assert.rejects(runtime.dispatch('session/trash/move', { sessionId }), /Invalid private session trash directory/);
  await assert.rejects(runtime.dispatch('session/trash/restore', { sessionId: '../symlink-fixture' }), /Invalid session identity/);
  assert.equal(await readFile(join(external, filename), 'utf8'), 'synthetic independent data');
  assert.ok((await readFile(join(state, 'sessions', filename))).length > 0);
});
