import assert from 'node:assert/strict';
import { execFile } from 'node:child_process';
import { randomUUID } from 'node:crypto';
import { once } from 'node:events';
import { mkdir, mkdtemp, readFile, rm, writeFile } from 'node:fs/promises';
import { request as httpsRequest } from 'node:https';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { Readable } from 'node:stream';
import { checkServerIdentity } from 'node:tls';
import { promisify } from 'node:util';
import { ClientSideConnection, ndJsonStream } from '@agentclientprotocol/sdk';
import { test } from 'node:test';
import { startFixture } from '../../Examples/VerificationApp/mock-model.mjs';
import { makeClaudeFixture, makeCodexGuestFixture } from '../../Examples/CompanionAdapters/no-account.mjs';
import { startCompanion } from '../companion.mjs';

const root = '/v1/companion';
const exec = promisify(execFile);

async function setup(t, runner, adapter) {
  const directory = await mkdtemp(join(tmpdir(), 'dsh-companion-'));
  const rootKey = join(directory, 'ca.key');
  const rootFile = join(directory, 'ca.pem');
  const keyFile = join(directory, 'tls.key');
  const certFile = join(directory, 'tls.pem');
  const csrFile = join(directory, 'tls.csr');
  const extensions = join(directory, 'tls.ext');
  const cwd = join(directory, 'workspace');
  const stateDirectory = join(directory, 'private');
  const marker = 'dsh-simulator-marker-' + randomUUID();
  let companion;
  let model;
  t.after(async () => {
    try { await companion?.close(); } finally {
      model?.closeAllConnections();
      model?.close();
      await rm(directory, { recursive: true, force: true });
    }
  });
  await writeFile(extensions, 'subjectAltName=DNS:localhost,IP:127.0.0.1\nbasicConstraints=CA:FALSE\n' +
    'extendedKeyUsage=serverAuth\nkeyUsage=digitalSignature,keyEncipherment\n');
  await exec('openssl', ['req', '-x509', '-newkey', 'rsa:2048', '-nodes', '-days', '1',
    '-subj', '/CN=Companion Test Root', '-addext', 'basicConstraints=critical,CA:TRUE',
    '-addext', 'keyUsage=critical,keyCertSign,cRLSign', '-keyout', rootKey, '-out', rootFile], { windowsHide: true });
  await exec('openssl', ['req', '-newkey', 'rsa:2048', '-nodes', '-subj', '/CN=localhost',
    '-keyout', keyFile, '-out', csrFile], { windowsHide: true });
  await exec('openssl', ['x509', '-req', '-in', csrFile, '-CA', rootFile, '-CAkey', rootKey,
    '-CAcreateserial', '-days', '1', '-sha256', '-extfile', extensions, '-out', certFile], { windowsHide: true });
  await mkdir(cwd);
  await writeFile(join(cwd, 'welcome.txt'), marker + '\n');
  const tls = { ca: await readFile(rootFile), cert: await readFile(certFile), key: await readFile(keyFile) };
  let modelConfiguration;
  if (!adapter) {
    model = startFixture(0);
    await once(model, 'listening');
    modelConfiguration = { provider: 'deepseek-official', model: 'deepseek-flash', apiKey: 'dsh-simulator-fixture',
      baseURL: 'http://127.0.0.1:' + model.address().port };
  }
  const configuredAdapter = typeof adapter === 'function' ? await adapter(t, directory) : adapter;
  companion = await startCompanion({
    runner: runner ?? 'dsh', port: 0, publicHost: 'localhost', tls, workspace: cwd, stateDirectory,
    model: modelConfiguration, adapter: configuredAdapter,
  });
  return { companion, tls, rootFile, marker, directory };
}

function request(origin, tls, path, { token, method = 'GET', headers, body, signal } = {}) {
  return new Promise((resolve, reject) => {
    const outgoing = httpsRequest(new URL(root + path, origin), {
      method, ca: tls?.ca, signal, timeout: 7000,
      checkServerIdentity: (_, cert) => checkServerIdentity(new URL(origin).hostname, cert),
      headers: { ...(token ? { Authorization: 'Bearer ' + token } : {}), ...headers },
    }, resolve);
    outgoing.on('timeout', () => outgoing.destroy(new Error('Fixture request timed out')));
    outgoing.on('error', reject);
    outgoing.end(body);
  });
}

async function openACP(companion, tls, token, t) {
  const controller = new AbortController();
  t.after(() => controller.abort());
  const outgoing = await request(companion.endpoint, tls, '/acp/output', { token, signal: controller.signal });
  assert.equal(outgoing.statusCode, 200);
  const id = outgoing.headers['dsh-acp-connection'];
  assert.match(id, /^[0-9a-f-]{36}$/);
  const input = new WritableStream({
    async write(body) {
      const result = await request(companion.endpoint, tls, '/acp/input', {
        token, method: 'POST', headers: { 'DSH-ACP-Connection': id }, body,
      });
      assert.equal(result.statusCode, 204);
      result.resume();
    },
  });
  const updates = [];
  const approvals = [];
  let permissionFound = Promise.withResolvers();
  const acp = new ClientSideConnection(() => ({
    sessionUpdate(update) { updates.push(update); },
    requestPermission(params) {
      const choice = Promise.withResolvers();
      approvals.push(choice);
      permissionFound.resolve({ params, resolve: choice.resolve });
      permissionFound = Promise.withResolvers();
      return choice.promise;
    },
  }), ndJsonStream(input, Readable.toWeb(outgoing)));
  const handshake = await acp.initialize({ protocolVersion: 1, clientCapabilities: {} });
  assert.equal(handshake.protocolVersion, 1);
  return { acp, handshake, updates, nextPermission: () => permissionFound.promise, id,
    close() {
      for (const approval of approvals) approval.resolve({ outcome: { outcome: 'cancelled' } });
      controller.abort();
    } };
}

const prompt = (sessionId, text) => ({ sessionId, prompt: [{ type: 'text', text }] });

test('HTTPS companion pairs once, forwards official DSH ACP, resumes and revokes', { timeout: 45_000 }, async t => {
  const { companion, tls, marker, directory } = await setup(t);
  const offer = companion.issuePairing();
  const call = (path, options) => request(companion.endpoint, tls, path, options);
  await assert.rejects(request(companion.endpoint, undefined, '/pair', { method: 'POST', token: offer.code }),
    /certificate|trust/i);
  for (const result of [
    await call('/pair', { method: 'POST', token: 'incorrect' }),
    await call('/acp/output', { token: offer.code }),
    await call('/pair', { method: 'POST', token: offer.code, headers: { Origin: 'https://wrong.invalid' } }),
    await call('/pair', { method: 'POST', token: offer.code, headers: { Host: 'wrong.invalid' } }),
  ]) {
    assert.ok([401, 403].includes(result.statusCode));
    result.resume();
  }
  const paired = await call('/pair', { method: 'POST', token: offer.code });
  assert.equal(paired.statusCode, 201);
  const body = [];
  for await (const chunk of paired) body.push(chunk);
  const grant = JSON.parse(Buffer.concat(body));
  assert.match(grant.token, /^[a-zA-Z0-9_-]{43}$/);
  assert.notEqual(grant.token, offer.code);
  assert.equal(grant.protocolVersion, 1);
  assert.equal(grant.runner, 'dsh');
  assert.equal(grant.workspace, companion.workspace);
  assert.equal(grant.apiKey, undefined);

  const replay = await call('/pair', { method: 'POST', token: offer.code });
  assert.equal(replay.statusCode, 401);
  replay.resume();
  const denied = await call('/rpc', { method: 'POST', token: grant.token });
  assert.equal(denied.statusCode, 404);
  denied.resume();
  const first = await openACP(companion, tls, grant.token, t);
  await assert.rejects(first.acp.newSession({ cwd: directory, mcpServers: [] }), /one configured workspace/);
  await assert.rejects(first.acp.newSession({ cwd: companion.workspace, mcpServers: [{ type: 'http',
    name: 'unconfigured', url: 'https://example.invalid/', headers: [] }] }), /operator-managed connectors/);
  const { sessionId } = await first.acp.newSession({ cwd: companion.workspace, mcpServers: [] });
  const nextApproval = first.nextPermission();
  const turn = first.acp.prompt(prompt(sessionId, 'Read welcome.txt'));
  const approval = await nextApproval;
  assert.equal(approval.params.sessionId, sessionId);
  assert.ok(first.updates.some(({ update }) => update.sessionUpdate === 'agent_message_chunk'));
  assert.ok(!JSON.stringify(first.updates).includes(marker));
  const allowed = approval.params.options.find(option => option.kind === 'allow_once');
  assert.ok(allowed);
  approval.resolve({ outcome: { outcome: 'selected', optionId: allowed.optionId } });
  assert.equal((await turn).stopReason, 'end_turn');
  assert.ok(JSON.stringify(first.updates).includes(marker));

  const nextCancellation = first.nextPermission();
  const cancelled = first.acp.prompt(prompt(sessionId, 'Read welcome.txt'));
  const held = await nextCancellation;
  await first.acp.cancel({ sessionId });
  assert.equal((await cancelled).stopReason, 'cancelled');
  held.resolve({ outcome: { outcome: 'cancelled' } });

  first.close();
  const second = await openACP(companion, tls, grant.token, t);
  const stale = await call('/acp/input', {
    method: 'POST', token: grant.token, headers: { 'DSH-ACP-Connection': first.id, 'Content-Type': 'application/json' },
    body: JSON.stringify({ jsonrpc: '2.0', method: 'session/cancel', params: { sessionId } }),
  });
  assert.equal(stale.statusCode, 409);
  stale.resume();
  const listed = await second.acp.listSessions({ cwd: companion.workspace });
  assert.ok(listed.sessions.some(session => session.sessionId === sessionId));
  await second.acp.resumeSession({ sessionId, cwd: companion.workspace, mcpServers: [] });
  assert.equal((await second.acp.prompt(prompt(sessionId, 'Verify saved simulator smoke context'))).stopReason, 'end_turn');
  assert.ok(second.updates.some(({ update }) => update.content?.text?.includes(marker)));
  const revoked = await call('/pair', { method: 'DELETE', token: grant.token });
  assert.equal(revoked.statusCode, 204);
  revoked.resume();
  const dead = await call('/acp/output', { token: grant.token });
  assert.equal(dead.statusCode, 401);
  dead.resume();
  second.close();
});

test('configured ACP stdio bridge scopes adapter session IDs and keeps the workspace fixed', { timeout: 20_000 }, async t => {
  const adapterFixture = String.raw`
    import { createInterface } from 'node:readline';
    const output = createInterface({input: process.stdin});
    for await (const line of output) {
      const frame = JSON.parse(line);
      const { id, method, params } = frame;
      if (id === undefined) continue;
      let result;
      if (method === 'initialize') result = { protocolVersion: 1, agentCapabilities: {} };
      else if (method === 'session/new' && params.cwd === process.cwd()) result = {
        sessionId: 'stdio-owned-session',
        modes: {
          currentModeId: 'agent',
          availableModes: [{ id: 'agent', name: 'Agent' }, { id: 'read-only', name: 'Read only' }],
        },
      };
      else if (method === 'session/set_mode' && params.modeId === 'read-only') result = {};
      else if (method === 'session/prompt') result = { stopReason: 'end_turn' };
      else if (method === 'session/close') result = {};
      else process.exit(4);
      process.stdout.write(JSON.stringify({ jsonrpc: '2.0', id, result }) + '\n');
    }`;
  const { companion, tls } = await setup(t, 'codex', {
    executable: process.execPath, args: ['--input-type=module', '-e', adapterFixture],
    allowedModes: ['read-only'],
  });
  const { code } = companion.issuePairing();
  const paired = await request(companion.endpoint, tls, '/pair', { method: 'POST', token: code });
  assert.equal(paired.statusCode, 201);
  const body = [];
  for await (const chunk of paired) body.push(chunk);
  const { token } = JSON.parse(Buffer.concat(body));
  const link = await openACP(companion, tls, token, t);
  await assert.rejects(link.acp.listSessions({ cwd: companion.workspace }), /created through this companion/);
  await assert.rejects(link.acp.prompt(prompt('a-session-owned-by-another-profile', 'Hello.')), /Unknown session/);
  const { sessionId } = await link.acp.newSession({ cwd: companion.workspace, mcpServers: [] });
  assert.equal(sessionId, 'stdio-owned-session');
  await assert.rejects(link.acp.prompt(prompt(sessionId, 'Hello.')), /Select an allowed ACP mode/);
  await assert.rejects(link.acp.setSessionMode({ sessionId, modeId: 'agent' }), /not allowed/);
  await link.acp.setSessionMode({ sessionId, modeId: 'read-only' });
  assert.equal((await link.acp.prompt(prompt(sessionId, 'Hello.'))).stopReason, 'end_turn');
  await link.acp.closeSession({ sessionId });
  link.close();
});

if (process.env.DSH_SWIFT_COMPANION_SMOKE) {
  test('Swift companion verifies trust, reconnects after an interrupted DSH approval and rejects stale replies', { timeout: 45_000 }, async t => {
    const { companion, rootFile, directory } = await setup(t);
    const offerPath = join(directory, 'pairing.json');
    const certPath = join(directory, 'root.der');
    await writeFile(offerPath, JSON.stringify(companion.issuePairing()), { mode: 0o600 });
    await exec('openssl', ['x509', '-in', rootFile, '-outform', 'der', '-out', certPath]);
    const { stdout } = await exec(process.env.DSH_SWIFT_COMPANION_SMOKE, [offerPath, certPath], { timeout: 35_000 });
    assert.match(stdout, /Swift companion smoke passed.*Pending approval disconnect, stale reply, reconnect deadline, cancellation and revocation/);
  });
}

const adapterDependencies = process.env.DSH_ACP_ADAPTER_FIXTURE;
test('real Claude Agent ACP creates and closes a local session through companion HTTPS', {
  skip: process.platform !== 'darwin' || !adapterDependencies,
  timeout: 30_000,
}, async t => {
  const { companion, tls, directory } = await setup(t, 'claude-code',
    (fixtureTest, scratch) => makeClaudeFixture(fixtureTest, scratch, adapterDependencies));
  const offer = companion.issuePairing();
  const pair = await request(companion.endpoint, tls, '/pair', { method: 'POST', token: offer.code });
  assert.equal(pair.statusCode, 201);
  const { token, workspace, runner } = await new Response(Readable.toWeb(pair)).json();
  assert.equal(runner, 'claude-code');
  const { acp, handshake } = await openACP(companion, tls, token, t);
  assert.equal(handshake.agentInfo.name, '@agentclientprotocol/claude-agent-acp');
  assert.equal(handshake.agentInfo.version, '0.117.1');
  await assert.rejects(acp.newSession({ cwd: directory, mcpServers: [] }), /one configured workspace/);
  await assert.rejects(acp.loadSession({ sessionId: 'unknown', cwd: workspace, mcpServers: [] }), /Unknown session/);
  const { sessionId } = await acp.newSession({ cwd: workspace, mcpServers: [] });
  assert.match(sessionId, /^[a-f0-9-]{36}$/i);
  await assert.rejects(acp.setSessionMode({ sessionId, modeId: 'bypassPermissions' }), /not allowed/);
  await acp.setSessionMode({ sessionId, modeId: 'plan' });
  await acp.closeSession({ sessionId });
  const revoked = await request(companion.endpoint, tls, '/pair', { method: 'DELETE', token });
  assert.equal(revoked.statusCode, 204);
  revoked.resume();
  const stale = await request(companion.endpoint, tls, '/acp/output', { token });
  assert.equal(stale.statusCode, 401);
  stale.resume();
});

const codexSSHConfig = process.env.DSH_ACP_CODEX_SSH_CONFIG;
test('real Codex ACP negotiates v1 and preserves the account requirement through companion HTTPS', {
  skip: process.platform !== 'darwin' || !codexSSHConfig,
  timeout: 30_000,
}, async t => {
  const { companion, tls } = await setup(t, 'codex',
    (fixtureTest, scratch) => makeCodexGuestFixture(fixtureTest, scratch, codexSSHConfig));
  const offer = companion.issuePairing();
  const pair = await request(companion.endpoint, tls, '/pair', { method: 'POST', token: offer.code });
  assert.equal(pair.statusCode, 201);
  const { token, workspace, runner } = await new Response(Readable.toWeb(pair)).json();
  assert.equal(runner, 'codex');
  const { acp, handshake } = await openACP(companion, tls, token, t);
  assert.equal(handshake.agentInfo.name, '@agentclientprotocol/codex-acp');
  assert.equal(handshake.agentInfo.version, '2.14.1');
  assert.ok(handshake.authMethods?.some(method => method.id === 'api-key'));
  await assert.rejects(acp.newSession({ cwd: workspace, mcpServers: [] }), error =>
    error.code === -32000 && error.message.includes('Authentication required'));
  const revoked = await request(companion.endpoint, tls, '/pair', { method: 'DELETE', token });
  assert.equal(revoked.statusCode, 204);
  revoked.resume();
});
