import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import { randomUUID } from 'node:crypto';
import { once } from 'node:events';
import { mkdir, mkdtemp, readFile, realpath, rm, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { setTimeout as delay } from 'node:timers/promises';
import { fileURLToPath } from 'node:url';
import { test } from 'node:test';
import { startFixture } from '../../Examples/VerificationApp/mock-model.mjs';

const entry = fileURLToPath(new URL('../main.mjs', import.meta.url));

test('account transition revokes old clients and only restores the selected account', { timeout: 30_000 }, async t => {
  const directory = await mkdtemp(join(tmpdir(), 'dsh-scopes-'));
  const alphaWorkspace = join(directory, 'alpha-workspace');
  const betaWorkspace = join(directory, 'beta-workspace');
  await Promise.all([mkdir(alphaWorkspace), mkdir(betaWorkspace)]);
  await writeFile(join(alphaWorkspace, 'welcome.txt'), 'alpha private workspace');
  await writeFile(join(betaWorkspace, 'welcome.txt'), 'beta private workspace');

  const model = startFixture(0);
  await once(model, 'listening');
  const control = randomUUID();
  const descriptor = join(directory, 'ready.json');
  const child = spawn(process.execPath, [entry, descriptor, control, join(directory, 'private'), 'scoped']);
  const exited = once(child, 'exit');
  const abort = new AbortController();
  t.after(async () => {
    abort.abort();
    model.closeAllConnections();
    model.close();
    if (child.exitCode === null && child.signalCode === null) child.kill();
    await exited;
    await rm(directory, { recursive: true, force: true });
  });

  let ready;
  for (let attempt = 0; attempt < 150 && child.exitCode === null; attempt += 1) {
    try {
      ready = JSON.parse(await readFile(descriptor, 'utf8'));
      break;
    } catch (error) {
      if (error.code !== 'ENOENT') throw error;
      await delay(25);
    }
  }
  assert.ok(ready, 'The scoped runtime did not become ready');

  const endpoint = `http://127.0.0.1:${ready.port}`;
  const request = (token, path, options = {}) => fetch(`${endpoint}${path}`, {
    ...options,
    headers: { Authorization: `Bearer ${token}`, ...options.headers },
    signal: AbortSignal.any([abort.signal, AbortSignal.timeout(7000)]),
  });
  async function rpc(token, method, params = {}) {
    const response = await request(token, '/rpc', {
      method: 'POST', headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ id: randomUUID(), method, params }),
    });
    const body = await response.json();
    return { status: response.status, ...body };
  }
  async function call(token, method, params) {
    const reply = await rpc(token, method, params);
    assert.equal(reply.status, 200);
    assert.equal(reply.error, undefined);
    return reply.result;
  }
  const open = (scopeId, leaseId, cwd) => call(control, 'runtime/scope/open', {
    scopeId, leaseId, configuration: {
      cwd, provider: 'deepseek-official', model: 'deepseek-v4-pro',
      apiKey: 'dsh-simulator-fixture', baseURL: `http://127.0.0.1:${model.address().port}`,
      approvalRequests: true,
    },
  });

  assert.equal((await request(control, '/events')).status, 404);
  assert.equal((await rpc(control, 'session/list')).error.message, 'Unknown runtime control method');
  const alphaLease = randomUUID();
  const alpha = (await open('alpha', alphaLease, alphaWorkspace)).token;
  await assert.rejects(open('beta', randomUUID(), betaWorkspace));
  assert.ok((await rpc(alpha, 'runtime/scope/close', { leaseId: alphaLease })).error);
  const alphaSession = randomUUID();
  await call(alpha, 'session/working-directory/get', { sessionId: alphaSession });

  const pendingApproval = Promise.withResolvers();
  const stream = await request(alpha, '/events');
  assert.equal(stream.status, 200);
  const consume = (async () => {
    let remaining = '';
    try {
      for await (const chunk of stream.body.pipeThrough(new TextDecoderStream())) {
        remaining += chunk;
        const records = remaining.split('\n\n');
        remaining = records.pop();
        for (const record of records) {
          if (!record.startsWith('data: ')) continue;
          const frame = JSON.parse(record.slice(6));
          if (frame.method === 'approval/request') pendingApproval.resolve(frame);
        }
      }
    } finally {
      pendingApproval.resolve(undefined);
    }
  })();
  await call(alpha, 'session/prompt', {
    sessionId: alphaSession, contentBlocks: [{ type: 'text', text: 'Write unapproved.txt' }],
  });
  assert.equal((await pendingApproval.promise)?.params.sessionId, alphaSession);
  const unfinished = rpc(alpha, 'session/wait', { sessionId: alphaSession });
  unfinished.catch(() => {});
  assert.equal(await Promise.race([unfinished, delay(50, 'pending')]), 'pending');
  await call(control, 'runtime/scope/close', { leaseId: alphaLease });
  assert.equal((await unfinished).status, 401);
  await consume;
  assert.equal((await request(alpha, '/events')).status, 401);
  assert.equal((await request(alpha, '/acp/output')).status, 401);
  await assert.rejects(readFile(join(alphaWorkspace, 'unapproved.txt')), { code: 'ENOENT' });

  const betaLease = randomUUID();
  const beta = (await open('beta', betaLease, betaWorkspace)).token;
  assert.notEqual(beta, alpha);
  assert.equal((await rpc(alpha, 'session/list')).status, 401);
  await call(control, 'runtime/scope/close', { leaseId: alphaLease });
  assert.deepEqual((await call(beta, 'session/list')).sessions, []);
  assert.ok((await rpc(beta, 'session/history', { sessionId: alphaSession })).error);
  const betaSession = randomUUID();
  assert.equal((await call(beta, 'session/working-directory/get', { sessionId: betaSession })).cwd, await realpath(betaWorkspace));
  await call(control, 'runtime/scope/close', { leaseId: betaLease });

  const alphaAgain = (await open('alpha', randomUUID(), alphaWorkspace)).token;
  assert.notEqual(alphaAgain, alpha);
  const ids = (await call(alphaAgain, 'session/list')).sessions.map(session => session.header.id);
  assert.deepEqual(ids, [alphaSession]);
  await call(alphaAgain, 'session/resume', { sessionId: alphaSession });
  await call(control, 'shutdown');
  assert.deepEqual(await exited, [0, null]);
});
