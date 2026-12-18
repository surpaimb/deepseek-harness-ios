import assert from 'node:assert/strict';
import { execFile, spawn } from 'node:child_process';
import { randomUUID } from 'node:crypto';
import { once } from 'node:events';
import { mkdir, mkdtemp, readFile, realpath, rm } from 'node:fs/promises';
import { createServer } from 'node:http';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { setTimeout as delay } from 'node:timers/promises';
import { fileURLToPath } from 'node:url';
import { promisify } from 'node:util';
import { startFixture } from '../Examples/VerificationApp/mock-model.mjs';

const root = fileURLToPath(new URL('..', import.meta.url));
const directory = await mkdtemp(join(tmpdir(), 'dsh-telegram-smoke-'));
const workspace = join(directory, 'workspace');
const descriptor = join(directory, 'engine.json');
const token = randomUUID();
const offsets = [];
const writes = [];
let redirected = 0;
let failure;
let runtime;
let exited;

const model = startFixture(0);
const destination = createServer((_request, response) => { redirected++; response.writeHead(404).end(); });
const external = createServer(async (request, response) => {
  try {
    assert.equal(request.method, 'POST');
    let body = '';
    for await (const chunk of request) {
      body += chunk.toString('utf8');
      assert.ok(body.length <= 48 * 1024);
    }
    const input = JSON.parse(body);
    const expectedToken = /^\/bot1234567890:synthetic_fixture_(main|redirect|oversized)_token\/(getUpdates|sendMessage)$/.exec(request.url);
    assert.ok(expectedToken, 'Unexpected local Bot API route');
    const [, mode, method] = expectedToken;
    if (mode === 'redirect') {
      response.writeHead(307, { Location: 'http://127.0.0.1:' + destination.address().port + '/unapproved' }).end();
      return;
    }
    if (mode === 'oversized') {
      response.writeHead(200, { 'Content-Type': 'application/json', 'Content-Length': 300 * 1024 });
      response.end(Buffer.alloc(300 * 1024, 'x'));
      return;
    }
    if (method === 'getUpdates') {
      assert.deepEqual(input.allowed_updates, ['message']);
      assert.equal(input.limit, 16);
      assert.equal(input.timeout, 0);
      offsets.push(input.offset ?? null);
      const batch = [
        update(100, 1001, 2001, 5, 'Unexpected sender'),
        update(101, 1001, 1001, 7, 'read welcome.txt'),
        update(102, -2203, 3303, 8, 'Unexpected chat', 44),
        update(103, -2202, 3303, 9, 'Unexpected topic', 45),
        update(104, 1001, 1001, 10, 'Unexpected bot sender', undefined, true),
        update(105, -2202, 3303, 18, 'Approved topic input', 44),
        { update_id: 106, edited_message: { text: 'Unsolicited edit' } },
      ];
      // Model a retried delivery so the persisted offset must reject already stored messages.
      json(response, 200, { ok: true, result: batch });
      return;
    }
    assert.deepEqual(input.link_preview_options, { is_disabled: true });
    assert.equal(input.reply_parameters.allow_sending_without_reply, false);
    assert.equal(input.parse_mode, undefined);
    writes.push({ chatID: input.chat_id, threadID: input.message_thread_id ?? null, replyTo: input.reply_parameters.message_id });
    if (input.chat_id === 1001) {
      assert.equal(input.reply_parameters.message_id, 7);
      assert.equal(input.message_thread_id, undefined);
      assert.ok(input.text.startsWith('工具调用已返回。'));
      json(response, 200, { ok: true, result: { message_id: 71, chat: { id: 1001, type: 'private' } } });
      return;
    }
    assert.deepEqual(writes.at(-1), { chatID: -2202, threadID: 44, replyTo: 18 });
    assert.equal(input.text, '设备测试答复已完成。');
    json(response, 503, { ok: false, error_code: 503 });
  } catch (error) {
    failure = error.message;
    response.writeHead(500).end();
  }
});

function json(response, status, value) {
  response.writeHead(status, { 'Content-Type': 'application/json' }).end(JSON.stringify(value));
}

function update(updateID, chatID, senderID, messageID, text, threadID, isBot = false) {
  return { update_id: updateID, message: { message_id: messageID, chat: { id: chatID, type: chatID > 0 ? 'private' : 'supergroup' },
    from: { id: senderID, is_bot: isBot }, text, message_thread_id: threadID } };
}

async function listen(server) {
  const ready = once(server, 'listening');
  server.listen(0, '127.0.0.1');
  await ready;
}

try {
  await Promise.all([listen(external), listen(destination), once(model, 'listening')]);
  await mkdir(workspace);
  runtime = spawn(process.execPath, [join(root, 'engine/main.mjs'), descriptor, token, join(directory, 'engine')], { stdio: 'inherit' });
  exited = once(runtime, 'exit');
  let ready;
  for (let attempt = 0; attempt < 300 && runtime.exitCode === null; attempt++) {
    try { ready = JSON.parse(await readFile(descriptor, 'utf8')); break; }
    catch (error) { if (error.code !== 'ENOENT') throw error; }
    await delay(20);
  }
  assert.ok(ready?.port, 'DSH runtime did not become ready');
  const rpc = async (method, params) => {
    const response = await fetch('http://127.0.0.1:' + ready.port + '/rpc', {
      method: 'POST', headers: { Authorization: 'Bearer ' + token, 'Content-Type': 'application/json' },
      body: JSON.stringify({ id: method, method, params }), signal: AbortSignal.timeout(5000),
    });
    assert.equal(response.status, 200);
    const value = await response.json();
    assert.ok(value.result, 'Local DSH RPC failed');
  };
  await rpc('initialize', { cwd: await realpath(workspace), provider: 'deepseek-official', model: 'deepseek-flash',
    apiKey: 'dsh-simulator-fixture', baseURL: 'http://127.0.0.1:' + model.address().port, approvalRequests: true });
  const test = await promisify(execFile)('swift', ['test', '--jobs', '2', '--filter', 'testTelegramTransportWithOfficialDSH'], {
    cwd: root, timeout: 120_000, env: { ...process.env, DSH_TELEGRAM_FIXTURE_DSH: String(ready.port),
      DSH_TELEGRAM_FIXTURE_DSH_TOKEN: token, DSH_TELEGRAM_FIXTURE_DIRECTORY: directory,
      DSH_TELEGRAM_FIXTURE_HTTP: 'http://127.0.0.1:' + external.address().port },
  });
  process.stdout.write(test.stdout);
  assert.ok(test.stdout.includes("testTelegramTransportWithOfficialDSH]' passed"), 'The Swift Bot fixture did not pass');
  assert.equal(failure, undefined);
  assert.deepEqual(offsets, [null, 107, 107]);
  assert.deepEqual(writes, [{ chatID: 1001, threadID: null, replyTo: 7 }, { chatID: -2202, threadID: 44, replyTo: 18 }]);
  assert.equal(redirected, 0);
  console.log('Verified scoped Telegram inbox, DSH approval, exact reviewed external reply, and no retry after uncertain delivery.');
  await rpc('shutdown', {});
  assert.deepEqual(await Promise.race([exited, delay(5000, null, { ref: false })]), [0, null]);
} catch (error) {
  if (error.stdout) process.stderr.write(error.stdout);
  if (error.stderr) process.stderr.write(error.stderr);
  throw error;
} finally {
  if (runtime?.exitCode === null) runtime.kill();
  if (exited) await exited;
  for (const server of [model, external, destination]) {
    server.closeAllConnections();
    server.close();
  }
  await rm(directory, { recursive: true, force: true });
}
