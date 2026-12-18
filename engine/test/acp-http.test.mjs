import assert from 'node:assert/strict';
import { execFile, spawn } from 'node:child_process';
import { createHash, randomUUID } from 'node:crypto';
import { once } from 'node:events';
import { mkdir, mkdtemp, readFile, realpath, rm, symlink, writeFile } from 'node:fs/promises';
import { createServer as createHTTP } from 'node:http';
import { createServer as createHTTPS } from 'node:https';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { setTimeout as delay } from 'node:timers/promises';
import { fileURLToPath } from 'node:url';
import { test } from 'node:test';
import { promisify } from 'node:util';
import { ClientSideConnection, ndJsonStream, PROTOCOL_VERSION } from '@agentclientprotocol/sdk';
import { startFixture } from '../../Examples/VerificationApp/mock-model.mjs';
import { mcpToolLoadingKey } from '../acp-mcp.mjs';

const entry = fileURLToPath(new URL('../main.mjs', import.meta.url));

async function start(t, path, cwd, baseURL, generation, extraCA = '', engineEntry = entry) {
  const descriptor = join(path, `acp-${generation}.json`);
  const token = randomUUID();
  const processHandle = spawn(process.execPath, [engineEntry, descriptor, token, join(path, 'private')], {
    windowsHide: true, env: { ...process.env, NODE_EXTRA_CA_CERTS: extraCA },
  });
  const exited = once(processHandle, 'exit');
  let diagnostic = '';
  processHandle.stderr.setEncoding('utf8').on('data', chunk => { diagnostic += chunk; });
  const connectionAbort = new AbortController();
  t.after(async () => {
    connectionAbort.abort();
    if (processHandle.exitCode === null) processHandle.kill();
    await exited;
  });
  let ready;
  for (let attempt = 0; attempt < 150 && processHandle.exitCode === null; attempt += 1) {
    try {
      ready = JSON.parse(await readFile(descriptor, 'utf8'));
      break;
    } catch (error) {
      if (error.code !== 'ENOENT') throw error;
      await delay(30);
    }
  }
  assert.ok(ready, diagnostic);
  const endpoint = `http://127.0.0.1:${ready.port}`;
  const headers = { Authorization: `Bearer ${token}` };
  const rpc = async (method, params = {}) => {
    const response = await fetch(`${endpoint}/rpc`, {
      method: 'POST', headers: { ...headers, 'Content-Type': 'application/json' },
      body: JSON.stringify({ id: method, method, params }), signal: AbortSignal.timeout(6000),
    });
    const body = await response.json();
    if (body.error) throw new Error(body.error.message);
    return body.result;
  };

  assert.equal((await fetch(`${endpoint}/acp/output`)).status, 401);
  assert.equal((await fetch(`${endpoint}/acp/output`, { headers })).status, 409);
  await rpc('initialize', {
    cwd, provider: 'deepseek-official', model: 'deepseek-flash',
    apiKey: 'dsh-simulator-fixture', baseURL, approvalRequests: true,
  });
  const connect = () => openAcp(endpoint, headers, connectionAbort.signal);
  const first = await connect();
  return { ...first, connect, rpc, endpoint, headers, async close() {
    first.permission.resolve({ outcome: { outcome: 'cancelled' } });
    await rpc('shutdown');
    assert.deepEqual(await exited, [0, null], diagnostic);
  } };
}

async function openAcp(endpoint, headers, signal) {
  const stream = await fetch(`${endpoint}/acp/output`, { headers, signal });
  assert.equal(stream.status, 200);
  assert.match(stream.headers.get('content-type'), /^application\/x-ndjson/);
  const connectionID = stream.headers.get('dsh-acp-connection');
  assert.match(connectionID, /^[a-f0-9-]{36}$/);
  assert.equal((await fetch(`${endpoint}/acp/output`, { headers })).status, 409);
  assert.equal((await fetch(`${endpoint}/acp/input`, { method: 'POST', headers })).status, 409);
  const notifications = [];
  const permissions = [];
  const waitingPermission = Promise.withResolvers();
  const permission = Promise.withResolvers();
  const outbound = new WritableStream({
    async write(bytes) {
      const response = await fetch(`${endpoint}/acp/input`, {
        method: 'POST', headers: { ...headers, 'Content-Type': 'application/json', 'DSH-ACP-Connection': connectionID },
        body: bytes, signal: AbortSignal.timeout(6000),
      });
      assert.equal(response.status, 204);
    },
  });
  const acp = new ClientSideConnection(() => ({
    sessionUpdate(params) { notifications.push(params); },
    requestPermission(params) {
      permissions.push(params);
      waitingPermission.resolve(params);
      return permission.promise;
    },
  }), ndJsonStream(outbound, stream.body));
  const init = await acp.initialize({ protocolVersion: PROTOCOL_VERSION, clientCapabilities: {} });
  assert.equal(init.protocolVersion, PROTOCOL_VERSION);
  return { acp, notifications, permissions, waitingPermission, permission, connectionID };
}

test('official ACP client uses the authenticated app transport and resumes a prior session', { timeout: 35_000 }, async t => {
  const directory = await mkdtemp(join(tmpdir(), 'dsh-ios-acp-http-'));
  t.after(() => rm(directory, { recursive: true, force: true }));
  const workspace = join(directory, 'workspace');
  await mkdir(workspace);
  const cwd = await realpath(workspace);
  const workspaceAlias = join(directory, 'workspace-alias');
  await symlink(cwd, workspaceAlias, 'dir');
  const model = startFixture(0);
  t.after(() => { model.closeAllConnections(); model.close(); });
  await once(model, 'listening');
  const baseURL = `http://127.0.0.1:${model.address().port}`;

  const first = await start(t, directory, cwd, baseURL, 'first');
  await assert.rejects(first.acp.newSession({ cwd: directory, mcpServers: [] }), /outside the workspace/);
  await assert.rejects(first.acp.newSession({ cwd, mcpServers: [{
    type: 'http', name: 'unconfigured', url: 'https://example.test/mcp', headers: [],
  }] }), /not configured by the host/);
  const { sessionId } = await first.acp.newSession({ cwd: workspaceAlias, mcpServers: [] });
  const result = await first.acp.prompt({ sessionId, prompt: [{ type: 'text', text: 'Say hello.' }] });
  assert.equal(result.stopReason, 'end_turn');
  assert.ok(first.notifications.some(frame => frame.sessionId === sessionId &&
    frame.update.sessionUpdate === 'agent_message_chunk'));
  const cancelling = first.acp.prompt({ sessionId, prompt: [{ type: 'text', text: 'Read welcome.txt' }] });
  assert.equal((await first.waitingPermission.promise).sessionId, sessionId);
  await first.acp.cancel({ sessionId });
  assert.equal((await cancelling).stopReason, 'cancelled');
  await first.close();

  const second = await start(t, directory, cwd, baseURL, 'second');
  const listed = await second.acp.listSessions({ cwd });
  assert.ok(listed.sessions.some(session => session.sessionId === sessionId));
  await second.acp.resumeSession({ sessionId, cwd: workspaceAlias, mcpServers: [] });
  assert.equal((await second.acp.prompt({ sessionId, prompt: [{ type: 'text', text: 'Continue.' }] })).stopReason, 'end_turn');
  await second.acp.closeSession({ sessionId });
  await second.close();
});

async function listen(t, listener) {
  listener.listen(0, '127.0.0.1');
  await once(listener, 'listening');
  t.after(() => { listener.closeAllConnections(); listener.close(); });
  return listener.address().port;
}

async function readJSON(request) {
  const chunks = [];
  for await (const chunk of request) chunks.push(chunk);
  return JSON.parse(Buffer.concat(chunks));
}

async function openFixtureTLS(t, directory, oauth = false) {
  const keyPath = join(directory, 'fixture-tls-key.pem');
  const certPath = join(directory, 'fixture-tls-ca.pem');
  let serverKey = keyPath;
  let serverCertificate = certPath;
  try {
    const exec = promisify(execFile);
    await exec('openssl', ['req', '-x509', '-newkey', 'rsa:2048', '-nodes', '-days', '1',
      '-subj', '/CN=local-mcp-fixture', '-addext', 'subjectAltName=IP:127.0.0.1',
      '-keyout', keyPath, '-out', certPath], { windowsHide: true });
    if (oauth) {
      serverKey = join(directory, 'server.pem');
      serverCertificate = join(directory, 'server-cert.pem');
      const csr = join(directory, 'server.csr');
      const extensions = join(directory, 'server.cnf');
      await writeFile(extensions, 'subjectAltName=IP:127.0.0.1\nextendedKeyUsage=serverAuth\n');
      await exec('openssl', ['req', '-newkey', 'rsa:2048', '-nodes', '-subj', '/CN=127.0.0.1',
        '-keyout', serverKey, '-out', csr]);
      await exec('openssl', ['x509', '-req', '-days', '1', '-in', csr, '-CA', certPath,
        '-CAkey', keyPath, '-CAcreateserial', '-extfile', extensions, '-out', serverCertificate]);
    }
  } catch (error) {
    if (error.code === 'ENOENT') {
      t.skip('OpenSSL is required to generate a disposable loopback TLS certificate');
      return;
    }
    throw error;
  }
  const calls = [];
  const held = Promise.withResolvers();
  const closed = Promise.withResolvers();
  let redirects = 0;
  const authorizationCodes = new Map();
  const grants = new Set();
  const revoked = new Set();
  let authorizationExchanges = 0;
  const listener = createHTTPS({ key: await readFile(serverKey), cert: await readFile(serverCertificate) }, async (request, response) => {
    const issuer = `https://127.0.0.1:${listener.address().port}`;
    const url = new URL(request.url, issuer);
    if (oauth && url.pathname === '/authorize' && request.method === 'GET') {
      const fields = url.searchParams;
      if (fields.get('client_id') !== 'local-fixture' || fields.get('response_type') !== 'code' ||
          fields.get('scope') !== 'read' || fields.get('resource') !== `${issuer}/mcp` ||
          fields.get('redirect_uri') !== 'com.example.dsh:/connectors/fixture' ||
          fields.get('code_challenge_method') !== 'S256' || !/^[\w-]{43}$/.test(fields.get('code_challenge')) ||
          !/^[\w-]{43}$/.test(fields.get('state'))) {
        response.writeHead(400).end();
        return;
      }
      const code = randomUUID();
      authorizationCodes.set(code, fields.get('code_challenge'));
      const callback = new URL(fields.get('redirect_uri'));
      callback.search = new URLSearchParams({ code, state: fields.get('state'), iss: issuer });
      if (request.headers.accept === 'application/json') {
        response.writeHead(200, { 'Content-Type': 'application/json' }).end(JSON.stringify({ callback: callback.href }));
        return;
      }
      response.writeHead(302, { Location: callback.href }).end();
      return;
    }
    if (oauth && ['/token', '/revoke'].includes(url.pathname) && request.method === 'POST') {
      const chunks = [];
      for await (const chunk of request) chunks.push(chunk);
      const fields = new URLSearchParams(Buffer.concat(chunks).toString('utf8'));
      if (fields.get('client_id') !== 'local-fixture') {
        response.writeHead(400).end();
        return;
      }
      if (url.pathname === '/revoke') {
        revoked.add(fields.get('token_type_hint'));
        grants.delete(fields.get('token'));
        response.writeHead(200).end();
        return;
      }
      const code = fields.get('code');
      const challenge = authorizationCodes.get(code);
      const verifier = fields.get('code_verifier') ?? '';
      if (!challenge || fields.get('grant_type') !== 'authorization_code' ||
          fields.get('resource') !== `${issuer}/mcp` || fields.get('redirect_uri') !== 'com.example.dsh:/connectors/fixture' ||
          createHash('sha256').update(verifier).digest('base64url') !== challenge) {
        response.writeHead(400).end();
        return;
      }
      authorizationCodes.delete(code);
      authorizationExchanges += 1;
      const access = randomUUID();
      grants.add(access);
      response.writeHead(200, { 'Content-Type': 'application/json' });
      response.end(JSON.stringify({ access_token: access, refresh_token: randomUUID(),
        token_type: 'Bearer', expires_in: 3600, scope: 'read' }));
      return;
    }
    if (request.url === '/redirect') {
      redirects += 1;
      response.writeHead(307, { Location: '/mcp' }).end();
      return;
    }
    const authorization = request.headers.authorization;
    const authorized = oauth ? authorization?.startsWith('Bearer ') && grants.has(authorization.slice(7))
      : authorization === 'Bearer fixture-mcp-token';
    if (request.url !== '/mcp' || !authorized) {
      response.writeHead(403).end();
      return;
    }
    if (request.method !== 'POST') {
      response.writeHead(405).end();
      return;
    }
    try {
      const input = await readJSON(request);
      calls.push(input.method);
      if (input.id === undefined) {
        response.writeHead(202).end();
        return;
      }
      let result;
      switch (input.method) {
        case 'initialize':
          result = { protocolVersion: input.params.protocolVersion, capabilities: { tools: {} },
            serverInfo: { name: 'loopback-fixture', version: '1.0.0' } };
          break;
        case 'tools/list':
          result = { tools: [{ name: 'echo_text', description: 'Echo synthetic text.',
            inputSchema: { type: 'object', properties: { text: { type: 'string' } }, required: ['text'] } }] };
          break;
        case 'tools/call':
          if (input.params.arguments.text === 'hold') {
            response.once('close', () => closed.resolve());
            held.resolve();
            return;
          }
          result = { content: [{ type: 'text', text: `fixture:${input.params.arguments.text}` }] };
          break;
        default:
          response.writeHead(400).end();
          return;
      }
      response.writeHead(200, { 'Content-Type': 'application/json' });
      response.end(JSON.stringify({ jsonrpc: '2.0', id: input.id, result }));
    } catch {
      response.writeHead(400).end();
    }
  });
  const port = await listen(t, listener);
  return { certPath, url: `https://127.0.0.1:${port}/mcp`, redirectURL: `https://127.0.0.1:${port}/redirect`,
    calls, held: held.promise, closed: closed.promise, redirects: () => redirects,
    oauthResult: () => ({ exchanges: authorizationExchanges, revoked: [...revoked], remaining: grants.size }) };
}

async function openMcpModel(t, tool = 'mcp__fixture__echo_text', toolText = 'round-trip', toolDecision) {
  const listener = createHTTP(async (request, response) => {
    try {
      const { model, messages, tools, system } = await readJSON(request);
      const latest = messages.at(-1)?.content ?? [];
      const previous = latest.find(block => block.type === 'tool_result');
      const text = latest.find(block => block.type === 'text')?.text;
      let call;
      if (!previous) {
        if (toolDecision) call = toolDecision({ tools, system, messages });
        else if (['Run MCP fixture', 'Wait at MCP fixture'].includes(text) && tools.some(item => item.name === tool)) {
          call = { name: tool, input: { text: text === 'Wait at MCP fixture' ? 'hold' : toolText } };
        }
      }
      const send = frame => response.write(`event: ${frame.type}\ndata: ${JSON.stringify(frame)}\n\n`);
      response.writeHead(200, { 'Content-Type': 'text/event-stream' });
      send({ type: 'message_start', message: { id: randomUUID(), model, type: 'message', role: 'assistant',
        content: [], stop_reason: null, stop_sequence: null, usage: { input_tokens: 10, output_tokens: 0 } } });
      if (call) {
        send({ type: 'content_block_start', index: 0, content_block: { type: 'tool_use',
          id: randomUUID(), name: call.name, input: {} } });
        send({ type: 'content_block_delta', index: 0, delta: { type: 'input_json_delta',
          partial_json: JSON.stringify(call.input) } });
      } else {
        const answer = previous?.content?.map?.(block => block.text).join(' ') ?? 'Ready.';
        send({ type: 'content_block_start', index: 0, content_block: { type: 'text', text: '' } });
        send({ type: 'content_block_delta', index: 0, delta: { type: 'text_delta', text: answer } });
      }
      send({ type: 'content_block_stop', index: 0 });
      send({ type: 'message_delta', delta: { stop_reason: call ? 'tool_use' : 'end_turn', stop_sequence: null },
        usage: { output_tokens: 4 } });
      send({ type: 'message_stop' });
      response.end();
    } catch {
      if (!response.headersSent) response.writeHead(400);
      response.end();
    }
  });
  return `http://127.0.0.1:${await listen(t, listener)}`;
}

const bundledMcpStage = process.env.DSH_TEST_BUNDLED_MCP_ENGINE;

test('official ACP calls a bundled stdio MCP tool through a real Worker after per-call approval', {
  skip: !bundledMcpStage && 'Stage the Engine with the reviewed MCP SDK first.', timeout: 35_000,
}, async t => {
  const directory = await mkdtemp(join(tmpdir(), 'dsh-ios-mcp-stdio-'));
  t.after(() => rm(directory, { recursive: true, force: true }));
  const workspace = join(directory, 'workspace');
  await mkdir(workspace);
  const cwd = await realpath(workspace);
  const baseURL = await openMcpModel(t, 'mcp__fixture__count_text', 'hello 世界\nhi');
  const host = await start(t, directory, cwd, baseURL, 'stdio', '', join(bundledMcpStage, 'main.mjs'));
  const declaration = { name: 'fixture', command: '/dsh-bundled-mcp/text-tools', args: [], env: [] };
  const expectResults = { lines: 2, words: 3, codePoints: 11, bytes: 15 };
  assert.deepEqual(await host.rpc('runtime/acp-mcp/bundled/info'), {
    programs: [{ id: 'text-tools', title: 'Local text statistics', approved: false }],
  });
  await assert.rejects(host.acp.newSession({ cwd, mcpServers: [declaration] }), /not approved by the host/);
  await assert.rejects(host.rpc('runtime/acp-mcp/bundled/update', { ids: ['not-shipped'] }), /reviewed app-bundled MCP/);
  await host.rpc('runtime/acp-mcp/bundled/update', { ids: ['text-tools'] });
  const approved = await host.connect();
  await assert.rejects(approved.acp.newSession({ cwd, mcpServers: [{ ...declaration, command: '/bin/echo' }] }), /approved bundled stdio/);
  await assert.rejects(approved.acp.newSession({ cwd, mcpServers: [{ ...declaration, args: ['not-allowed'] }] }), /empty arguments/);
  await assert.rejects(approved.acp.newSession({ cwd, mcpServers: [{ ...declaration, env: [{ name: 'HOME', value: 'synthetic' }] }] }), /empty arguments/);
  const { sessionId } = await approved.acp.newSession({ cwd, mcpServers: [declaration] });
  const prompt = () => approved.acp.prompt({ sessionId, prompt: [{ type: 'text', text: 'Run MCP fixture' }] });
  const output = prompt();
  assert.equal((await approved.waitingPermission.promise).sessionId, sessionId);
  const resultText = JSON.stringify(expectResults);
  const hasResult = () => approved.notifications.some(({ update }) => update.sessionUpdate === 'tool_call_update' &&
    update.content?.some(block => block.content?.text === resultText));
  assert.equal(hasResult(), false);
  approved.permission.resolve({ outcome: { outcome: 'selected', optionId: 'allow-once' } });
  assert.equal((await output).stopReason, 'end_turn');
  assert.ok(hasResult(), 'The official tool bridge did not return the actual Worker result');

  await host.rpc('runtime/acp-mcp/bundled/update', { ids: ['text-tools'] });
  const waiting = await host.connect();
  await waiting.acp.resumeSession({ cwd, sessionId, mcpServers: [declaration] });
  const unapproved = waiting.acp.prompt({ sessionId, prompt: [{ type: 'text', text: 'Run MCP fixture' }] })
    .catch(() => ({ stopReason: 'cancelled' }));
  await waiting.waitingPermission.promise;
  await host.rpc('runtime/acp-mcp/bundled/update', { ids: [] });
  waiting.permission.resolve({ outcome: { outcome: 'cancelled' } });
  assert.equal((await unapproved).stopReason, 'cancelled');
  assert.equal(waiting.notifications.some(({ update }) => update.sessionUpdate === 'tool_call_update' &&
    update.content?.some(block => block.content?.text === resultText)), false);
  const old = await fetch(`${host.endpoint}/acp/input`, { method: 'POST', headers: {
    ...host.headers, 'Content-Type': 'application/json', 'DSH-ACP-Connection': waiting.connectionID,
  }, body: '{}' });
  assert.equal(old.status, 409);
  const revoked = await host.connect();
  await assert.rejects(revoked.acp.resumeSession({ cwd, sessionId, mcpServers: [declaration] }), /not approved by the host/);
  await revoked.acp.resumeSession({ cwd, sessionId, mcpServers: [] });
  const continued = await revoked.acp.prompt({ sessionId, prompt: [{ type: 'text', text: 'Continue without the old Worker' }] });
  assert.equal(continued.stopReason, 'end_turn');
  await host.close();
});

test('official ACP connects to trusted TLS MCP, disallows redirection and revokes an active tool', { timeout: 35_000 }, async t => {
  const engineArchive = process.env.DSH_TEST_ACP_TLS_ENGINE;
  const engineEntry = engineArchive ? join(engineArchive, 'main.mjs') : entry;
  const directory = await mkdtemp(join(tmpdir(), 'dsh-ios-mcp-'));
  t.after(() => rm(directory, { recursive: true, force: true }));
  const workspace = join(directory, 'workspace');
  await mkdir(workspace);
  const cwd = await realpath(workspace);
  const service = await openFixtureTLS(t, directory);
  if (!service) return;
  const baseURL = await openMcpModel(t);
  const declaration = (url = service.url) => [{ type: 'http', name: 'fixture', url,
    headers: [{ name: 'Authorization', value: 'Bearer fixture-mcp-token' }] }];

  const untrusted = await start(t, directory, cwd, baseURL, 'untrusted', '', engineEntry);
  await untrusted.rpc('runtime/acp-mcp/update', { endpoints: [service.url] });
  const noCA = await untrusted.connect();
  await assert.rejects(noCA.acp.newSession({ cwd, mcpServers: declaration() }));
  assert.deepEqual(service.calls, []);
  await untrusted.close();

  const host = await start(t, directory, cwd, baseURL, 'trusted', service.certPath, engineEntry);
  const imported = await host.rpc('runtime/acp-mcp/import/preview', {
    format: 'claudeCode',
    text: JSON.stringify({ mcpServers: {
      fixture: { type: 'http', url: service.url, headers: { Authorization: 'Bearer unused-desktop-token' } },
    } }),
  });
  assert.deepEqual(imported, [{ name: 'fixture', status: 'available', endpoint: service.url }]);
  await assert.rejects(host.acp.newSession({ cwd, mcpServers: declaration(imported[0].endpoint) }), /not configured by the host/);
  assert.deepEqual(service.calls, []);
  await host.rpc('runtime/acp-mcp/update', { endpoints: [service.redirectURL] });
  const redirect = await host.connect();
  await assert.rejects(redirect.acp.newSession({ cwd, mcpServers: declaration(service.redirectURL) }));
  assert.equal(service.redirects(), 1);
  assert.deepEqual(service.calls, []);

  await host.rpc('runtime/acp-mcp/update', { endpoints: [imported[0].endpoint] });
  const approved = await host.connect();
  const { sessionId } = await approved.acp.newSession({ cwd, mcpServers: declaration() });
  const approve = () => approved.permission.resolve({ outcome: { outcome: 'selected', optionId: 'allow-once' } });
  const prompt = text => approved.acp.prompt({ sessionId, prompt: [{ type: 'text', text }] });
  const echo = prompt('Run MCP fixture');
  await approved.waitingPermission.promise;
  approve();
  assert.equal((await echo).stopReason, 'end_turn');
  assert.ok(approved.notifications.some(({ update }) => update.sessionUpdate === 'tool_call_update' &&
    JSON.stringify(update.content).includes('fixture:round-trip')));

  prompt('Wait at MCP fixture').catch(() => {});
  await service.held;
  await assert.rejects(host.rpc('runtime/acp-mcp/update', { endpoints: ['http://127.0.0.1'] }), /HTTPS/);
  await host.rpc('runtime/acp-mcp/update', { endpoints: [] });
  await service.closed;
  const old = await fetch(`${host.endpoint}/acp/input`, { method: 'POST', headers: {
    ...host.headers, 'Content-Type': 'application/json', 'DSH-ACP-Connection': approved.connectionID,
  }, body: '{}' });
  assert.equal(old.status, 409);

  const revoked = await host.connect();
  await assert.rejects(revoked.acp.newSession({ cwd, mcpServers: declaration() }), /not configured by the host/);
  await revoked.acp.resumeSession({ cwd, sessionId, mcpServers: [] });
  assert.equal((await revoked.acp.prompt({ sessionId, prompt: [{ type: 'text', text: 'Continue after revocation.' }] })).stopReason, 'end_turn');
  assert.equal(service.calls.filter(method => method === 'tools/call').length, 2);
  await host.close();
});

const onDemandMcpStage = process.env.DSH_TEST_ACP_ON_DEMAND_ENGINE;

test('official ACP discovers and loads MCP tools on demand per Agent and resets loaded tools after restart', {
  skip: !onDemandMcpStage && 'Stage the Engine with the ACP MCP adapter first.', timeout: 40_000,
}, async t => {
  const directory = await mkdtemp(join(tmpdir(), 'dsh-ios-mcp-lazy-'));
  t.after(() => rm(directory, { recursive: true, force: true }));
  const workspace = join(directory, 'workspace');
  await mkdir(workspace);
  const cwd = await realpath(workspace);
  const service = await openFixtureTLS(t, directory);
  if (!service) return;
  const loader = 'mcp__fixture__load_tools';
  const echo = 'mcp__fixture__echo_text';
  const visits = [];
  const prompts = ['Load fixture', 'Call loaded fixture', 'Inspect separate session',
    'Inspect restarted session', 'Inspect after revocation'];
  const markerIn = message => message.role === 'user' &&
    prompts.find(marker => message.content.some(block => block.type === 'text' && block.text.includes(marker)));
  const endpoint = await openMcpModel(t, echo, 'round-trip', ({ tools, system, messages }) => {
    const index = messages.findLastIndex(markerIn);
    if (index === -1) return;
    const prompt = markerIn(messages[index]);
    if (messages.slice(index + 1).some(message => message.content.some(block => block.type === 'tool_result'))) return;
    const names = tools.map(item => item.name);
    const guidance = JSON.stringify([system, ...messages.slice(index)]);
    visits.push({ prompt, loader: names.includes(loader), echo: names.includes(echo),
      catalog: guidance.includes('On-demand tools from MCP server fixture'),
      retired: guidance.includes('Earlier on-demand MCP catalogs no longer apply.') });
    if (prompt === 'Load fixture') return { name: loader, input: { tools: ['echo_text'] } };
    if (prompt === 'Call loaded fixture') return { name: echo, input: { text: 'round-trip' } };
  });
  const declaration = [{ type: 'http', name: 'fixture', url: service.url,
    headers: [{ name: 'Authorization', value: 'Bearer fixture-mcp-token' }],
    _meta: { [mcpToolLoadingKey]: 'on-demand' } }];
  const engineEntry = join(onDemandMcpStage, 'main.mjs');
  const host = await start(t, directory, cwd, endpoint, 'lazy', service.certPath, engineEntry);
  assert.equal((await host.rpc('runtime/feature-support')).features.mcpOnDemand.state, 'available');
  await assert.rejects(host.acp.newSession({ cwd, mcpServers: declaration }), /not configured by the host/);
  assert.deepEqual(service.calls, []);
  await host.rpc('runtime/acp-mcp/update', { endpoints: [service.url] });
  const approved = await host.connect();
  const { sessionId } = await approved.acp.newSession({ cwd, mcpServers: declaration });
  const prompt = (peer, sessionId, text) => peer.acp.prompt({ sessionId, prompt: [{ type: 'text', text }] });
  assert.ok(service.calls.includes('tools/list'));

  const load = prompt(approved, sessionId, 'Load fixture');
  assert.equal((await approved.waitingPermission.promise).sessionId, sessionId);
  assert.equal(service.calls.filter(method => method === 'tools/call').length, 0);
  approved.permission.resolve({ outcome: { outcome: 'selected', optionId: 'allow-once' } });
  assert.equal((await load).stopReason, 'end_turn');
  assert.ok(JSON.stringify(approved.notifications).includes(`Loaded: ${echo}.`));

  assert.equal((await prompt(approved, sessionId, 'Call loaded fixture')).stopReason, 'end_turn');
  assert.equal(approved.permissions.length, 2);
  assert.ok(JSON.stringify(approved.notifications).includes('fixture:round-trip'));
  const isolated = await approved.acp.newSession({ cwd, mcpServers: declaration });
  await prompt(approved, isolated.sessionId, 'Inspect separate session');
  await host.close();

  const fresh = await start(t, directory, cwd, endpoint, 'after-restart', service.certPath, engineEntry);
  await assert.rejects(fresh.acp.resumeSession({ cwd, sessionId, mcpServers: declaration }), /not configured by the host/);
  await fresh.rpc('runtime/acp-mcp/update', { endpoints: [service.url] });
  const restored = await fresh.connect();
  await restored.acp.resumeSession({ cwd, sessionId, mcpServers: declaration });
  await prompt(restored, sessionId, 'Inspect restarted session');
  await fresh.rpc('runtime/acp-mcp/update', { endpoints: [] });
  const revoked = await fresh.connect();
  await revoked.acp.resumeSession({ cwd, sessionId, mcpServers: [] });
  await prompt(revoked, sessionId, 'Inspect after revocation');
  await fresh.close();
  assert.deepEqual(visits, [
    { prompt: 'Load fixture', loader: true, echo: false, catalog: true, retired: false },
    { prompt: 'Call loaded fixture', loader: true, echo: true, catalog: true, retired: false },
    { prompt: 'Inspect separate session', loader: true, echo: false, catalog: true, retired: false },
    { prompt: 'Inspect restarted session', loader: true, echo: false, catalog: true, retired: false },
    { prompt: 'Inspect after revocation', loader: false, echo: false, catalog: true, retired: true },
  ]);
  assert.equal(service.calls.filter(method => method === 'tools/call').length, 1);
});

test('Swift OAuth connector authorizes an official DSH ACP MCP call over TLS and revokes access', {
  skip: process.platform !== 'darwin' || process.env.DSH_OAUTH_E2E !== '1',
  timeout: 150_000,
}, async t => {
  const directory = await mkdtemp(join(tmpdir(), 'dsh-ios-connector-'));
  t.after(() => rm(directory, { recursive: true, force: true }));
  const workspace = join(directory, 'workspace');
  await mkdir(workspace);
  const cwd = await realpath(workspace);
  const service = await openFixtureTLS(t, directory, true);
  if (!service) return;
  const declarationPath = join(directory, 'connector.private.json');
  const revokeSignal = join(directory, 'revoke-now');
  const derPath = join(directory, 'cert.der');
  const swiftAbort = new AbortController();
  await promisify(execFile)('openssl', ['x509', '-in', service.certPath, '-outform', 'der', '-out', derPath]);
  const swift = promisify(execFile)('swift', ['test', '--filter', 'testLoopbackTLSACPConnector'], {
    cwd: fileURLToPath(new URL('../..', import.meta.url)),
    env: {
      ...process.env, DSH_OAUTH_FIXTURE_RESOURCE: service.url, DSH_OAUTH_FIXTURE_ANCHOR: derPath,
      DSH_OAUTH_FIXTURE_DECLARATION: declarationPath, DSH_OAUTH_FIXTURE_REVOKE: revokeSignal,
    },
    timeout: 125_000, maxBuffer: 512 * 1024, signal: swiftAbort.signal,
  });
  let swiftError;
  void swift.catch(error => { swiftError = error; });
  t.after(async () => {
    swiftAbort.abort();
    await swift.catch(() => {});
  });
  let declaration;
  for (let attempt = 0; attempt < 900; attempt++) {
    if (swiftError) throw swiftError;
    try {
      declaration = JSON.parse(await readFile(declarationPath, 'utf8'));
      break;
    } catch (error) {
      if (error.code !== 'ENOENT') throw error;
      await delay(100);
    }
  }
  assert.ok(declaration, 'Swift did not exchange a fixture authorization code');
  assert.equal(declaration.url, service.url);
  const baseURL = await openMcpModel(t);
  const host = await start(t, directory, cwd, baseURL, 'oauth', service.certPath);
  await host.rpc('runtime/acp-mcp/update', { endpoints: [service.url] });
  const approved = await host.connect();
  const { sessionId } = await approved.acp.newSession({ cwd, mcpServers: [declaration] });
  const echo = approved.acp.prompt({ sessionId, prompt: [{ type: 'text', text: 'Run MCP fixture' }] });
  await approved.waitingPermission.promise;
  approved.permission.resolve({ outcome: { outcome: 'selected', optionId: 'allow-once' } });
  assert.equal((await echo).stopReason, 'end_turn');
  assert.ok(approved.notifications.some(({ update }) => update.sessionUpdate === 'tool_call_update' &&
    JSON.stringify(update.content).includes('fixture:round-trip')));

  await host.rpc('runtime/acp-mcp/update', { endpoints: [] });
  await writeFile(revokeSignal, '', { mode: 0o600 });
  const result = await swift;
  assert.match(result.stdout, /testLoopbackTLSACPConnector.*passed/);
  assert.deepEqual(service.oauthResult(), { exchanges: 1, revoked: ['refresh_token', 'access_token'], remaining: 0 });

  // Deliberately reallow the endpoint to prove the provider itself rejects the old bearer.
  await host.rpc('runtime/acp-mcp/update', { endpoints: [service.url] });
  const reopened = await host.connect();
  await assert.rejects(reopened.acp.newSession({ cwd, mcpServers: [declaration] }));
  assert.equal(service.calls.filter(method => method === 'tools/call').length, 1);
  await host.close();
});
