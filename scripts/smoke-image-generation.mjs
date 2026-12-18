import assert from 'node:assert/strict';
import { execFile, spawn } from 'node:child_process';
import { randomUUID } from 'node:crypto';
import { once } from 'node:events';
import { copyFile, mkdir, mkdtemp, readFile, rm, writeFile } from 'node:fs/promises';
import { createServer } from 'node:http';
import { createServer as createTLSServer } from 'node:https';
import { createRequire } from 'node:module';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';
import { setTimeout as delay } from 'node:timers/promises';
import { fileURLToPath } from 'node:url';
import { promisify } from 'node:util';

const root = fileURLToPath(new URL('../', import.meta.url));
const requireEngine = createRequire(new URL('../engine/package.json', import.meta.url));
const { PNG } = requireEngine('pngjs');
const jpeg = requireEngine('jpeg-js');
const exec = promisify(execFile);
const artifacts = join(root, '.artifacts', 'image-generation');
const report = { imageCalls: [], modelReplies: [], forbiddenRequests: 0 };
const token = randomUUID();
const modelName = 'fixture-chat-model';
const validPrompt = '  画一只蓝色的猫 🐈\n左边有太阳。  ';
const editPrompt = '  给照片加一点蓝色。\nKeep the selected region.  ';
const arguments_ = process.argv.slice(2);
const editing = arguments_[0] === '--edit';
const appArguments = editing ? arguments_.slice(1) : arguments_;
assert.ok(appArguments.length === 0 || (appArguments.length === 2 && appArguments[0] === '--ios-app'),
  'Usage: node scripts/smoke-image-generation.mjs [--edit] [--ios-app path/to/DSHVerification.app]');
const iosApp = appArguments[1] ? resolve(appArguments[1]) : undefined;
const canvasPrompt = 'edit-painted-mask';
const staleCanvasPrompt = 'edit-stale-painted-mask';
const toolName = editing ? 'host_edit_workspace_image' : 'host_generate_workspace_image';
const commands = editing
  ? ['edit-ordinary-denied', 'edit-selection-denied', 'edit-native-denied', 'edit-invalid-source', 'edit-opaque-mask',
    'edit-wrong-mask-size', 'edit-source-changed', 'edit-jpeg-source', 'edit-url-only', 'edit-redirect',
    ...(iosApp ? [] : [staleCanvasPrompt, canvasPrompt])]
  : ['ordinary-denied', 'native-denied', 'valid-media', 'valid-jpeg', 'url-only',
    'redirect', 'invalid-pixels', 'wrong-size', 'oversized-json'];
const scratch = await mkdtemp(join(tmpdir(), 'dsh-image-generation-'));
let engine;
let provider;
let chat;
let simulator;

async function listen(service) {
  const listening = once(service, 'listening');
  service.listen(0, '127.0.0.1');
  await listening;
  return service.address().port;
}

async function requestBytes(request) {
  const chunks = [];
  for await (const part of request) chunks.push(part);
  return Buffer.concat(chunks);
}

async function json(request) {
  return JSON.parse((await requestBytes(request)).toString('utf8'));
}

async function reviewedEdit(request, providerPort, png, response) {
  const multipart = await new Request(`https://127.0.0.1:${providerPort}/relay/v1/images/edits`, {
    method: 'POST', headers: { 'Content-Type': request.headers['content-type'] }, body: await requestBytes(request),
  }).formData();
  const prompt = multipart.get('prompt');
  const expectedFields = ['image[]', 'model', 'n', 'prompt', 'response_format', 'size'];
  if (prompt === editPrompt || prompt === canvasPrompt) expectedFields.push('mask');
  assert.deepEqual([...multipart.keys()].sort(), expectedFields.sort());
  assert.equal(multipart.get('model'), 'fixture-image-model');
  assert.equal(multipart.get('size'), '1024x1024');
  assert.equal(multipart.get('response_format'), 'b64_json');
  assert.equal(multipart.get('n'), '1');

  const source = multipart.get('image[]');
  if (prompt === editPrompt) {
    assert.equal(source.name, 'source.png');
    assert.equal(source.type, 'image/png');
    const pixels = PNG.sync.read(Buffer.from(await source.arrayBuffer()));
    assert.deepEqual([...pixels.data], [16, 32, 64, 255, 80, 12, 21, 255]);
    const mask = multipart.get('mask');
    assert.equal(mask.name, 'mask.png');
    assert.equal(mask.type, 'image/png');
    const maskPixels = PNG.sync.read(Buffer.from(await mask.arrayBuffer()));
    assert.equal(maskPixels.width, pixels.width);
    assert.deepEqual([maskPixels.data[3], maskPixels.data[7]], [255, 0]);
  } else if (prompt === canvasPrompt) {
    assert.equal(source.type, 'image/png');
    const pixels = PNG.sync.read(Buffer.from(await source.arrayBuffer()));
    assert.deepEqual([pixels.width, pixels.height], [64, 40]);
    const mask = multipart.get('mask');
    assert.equal(mask.type, 'image/png');
    const masked = PNG.sync.read(Buffer.from(await mask.arrayBuffer()));
    assert.deepEqual([masked.width, masked.height], [64, 40]);
    const alpha = (x, y) => masked.data[(y * masked.width + x) * 4 + 3];
    assert.deepEqual([alpha(16, 10), alpha(32, 10), alpha(48, 10), alpha(16, 30)], [0, 255, 0, 255]);
    report.paintedMask = [masked.width, masked.height];
  } else {
    assert.equal(source.name, 'source.jpg');
    assert.equal(source.type, 'image/jpeg');
    const pixels = jpeg.decode(Buffer.from(await source.arrayBuffer()));
    assert.equal(pixels.width, 2);
    assert.equal(pixels.height, 1);
  }
  report.imageCalls.push(prompt);
  const forbiddenURL = `https://127.0.0.1:${providerPort}/forbidden`;
  if (prompt === 'edit-redirect') {
    response.writeHead(307, { location: forbiddenURL }).end();
  } else {
    const item = prompt === 'edit-url-only' ? { url: forbiddenURL } : { b64_json: png };
    response.writeHead(200, { 'Content-Type': 'application/json' }).end(JSON.stringify({ data: [item] }));
  }
}

async function simctl(...arguments_) {
  return exec('xcrun', ['simctl', ...arguments_], { timeout: 90_000 });
}

async function runIOS(app, ca, chatPort, imagePort) {
  const run = randomUUID().toUpperCase();
  const directory = join(artifacts, 'simulator', run);
  const bundle = 'dev.dshruntime.verification';
  await mkdir(directory, { recursive: true });
  process.stdout.write(`iOS image ${editing ? 'editing' : 'generation'} artifacts: ${directory}\n`);
  const created = await simctl('create', `DSH Image Fixture ${run.slice(0, 8)}`,
    'com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro-Max', 'com.apple.CoreSimulator.SimRuntime.iOS-26-3');
  const deviceID = created.stdout.trim();
  assert.match(deviceID, /^[A-Fa-f0-9-]{36}$/);
  simulator = deviceID;
  await simctl('boot', simulator);
  await simctl('bootstatus', simulator, '-b');
  await simctl('keychain', simulator, 'add-root-cert', ca);
  await simctl('install', simulator, app);
  const container = (await simctl('get_app_container', simulator, bundle, 'data')).stdout.trim();
  const reportPath = join(container, 'Documents', 'DSHImageGenerationSmoke', run, 'report.json');
  await simctl('launch', '--terminate-running-process', `--stdout=${join(directory, 'app.stdout')}`,
    `--stderr=${join(directory, 'app.stderr')}`, simulator, bundle, '--dsh-image-generation-smoke',
    run, String(chatPort), String(imagePort), ...(editing ? ['edit'] : []));

  let result;
  for (let attempt = 0; attempt < 180; attempt += 1) {
    try { result = JSON.parse(await readFile(reportPath, 'utf8')); break; }
    catch (error) { if (error.code !== 'ENOENT') throw error; }
    await delay(350);
  }
  assert.ok(result, 'The Debug verification app did not write its workspace image report');
  await copyFile(reportPath, join(directory, 'report.json'));
  process.stdout.write(`${JSON.stringify(result, null, 2)}\n`);
  assert.equal(result.passed, true, result.error);
}

function streamModel(response, toolPrompt) {
  response.writeHead(200, { 'Content-Type': 'text/event-stream' });
  function send(frame) { response.write(`event: ${frame.type}\ndata: ${JSON.stringify(frame)}\n\n`); }
  const message = { id: randomUUID(), type: 'message', role: 'assistant', content: [], model: modelName,
    stop_reason: null, stop_sequence: null, usage: { input_tokens: 20, output_tokens: 0 } };
  send({ type: 'message_start', message });
  if (toolPrompt !== undefined) {
    send({ type: 'content_block_start', index: 0, content_block: {
      type: 'tool_use', id: 'image_' + randomUUID(), name: toolName, input: {},
    } });
    send({ type: 'content_block_delta', index: 0,
      delta: { type: 'input_json_delta', partial_json: JSON.stringify({ prompt: toolPrompt }) } });
  } else {
    send({ type: 'content_block_start', index: 0, content_block: { type: 'text', text: '' } });
    send({ type: 'content_block_delta', index: 0, delta: { type: 'text_delta', text: 'Fixture complete.' } });
  }
  send({ type: 'content_block_stop', index: 0 });
  send({ type: 'message_delta', delta: { stop_reason: toolPrompt === undefined ? 'end_turn' : 'tool_use', stop_sequence: null },
    usage: { output_tokens: 10 } });
  send({ type: 'message_stop' });
  response.end();
}

try {
  const ca = join(scratch, 'fixture-ca.pem');
  const caKey = join(scratch, 'fixture-ca-key.pem');
  const certificate = join(scratch, 'fixture-server.pem');
  const privateKey = join(scratch, 'fixture-key.pem');
  await exec('openssl', ['req', '-x509', '-newkey', 'rsa:2048', '-nodes', '-days', '1', '-subj', '/CN=DSH Image Fixture CA',
    '-keyout', caKey, '-out', ca]);
  const csr = join(scratch, 'fixture.csr');
  const extensions = join(scratch, 'fixture-extensions.cnf');
  await writeFile(extensions, 'subjectAltName=IP:127.0.0.1\nextendedKeyUsage=serverAuth\n');
  await exec('openssl', ['req', '-newkey', 'rsa:2048', '-nodes', '-subj', '/CN=127.0.0.1', '-keyout', privateKey, '-out', csr]);
  await exec('openssl', ['x509', '-req', '-days', '1', '-in', csr, '-CA', ca, '-CAkey', caKey, '-CAcreateserial',
    '-extfile', extensions, '-out', certificate]);
  const anchor = join(scratch, 'fixture.der');
  await exec('openssl', ['x509', '-in', ca, '-outform', 'DER', '-out', anchor]);
  const sample = { width: 1024, height: 1024, data: Buffer.alloc(1024 * 1024 * 4, 125) };
  const png = PNG.sync.write(sample).toString('base64');
  const jpg = jpeg.encode({ ...sample, comments: ['synthetic fixture metadata'] }, 90).data.toString('base64');
  const wrongSize = PNG.sync.write({ width: 1, height: 1, data: Buffer.from([255, 0, 0, 255]) }).toString('base64');

  provider = createTLSServer({ key: await readFile(privateKey), cert: await readFile(certificate) }, async (request, response) => {
    try {
      const expectedEndpoint = editing ? '/relay/v1/images/edits' : '/relay/v1/images/generations';
      if (request.url !== expectedEndpoint) {
        report.forbiddenRequests += 1;
        response.writeHead(404).end();
        return;
      }
      assert.equal(request.method, 'POST');
      assert.equal(request.headers.authorization, 'Bearer synthetic-image-key');
      if (editing) return await reviewedEdit(request, provider.address().port, png, response);
      const body = await json(request);
      assert.deepEqual(body, { model: 'fixture-image-model', prompt: body.prompt, size: '1024x1024', response_format: 'b64_json', n: 1 });
      report.imageCalls.push(body.prompt);
      const forbiddenURL = `https://127.0.0.1:${provider.address().port}/forbidden`;
      if (body.prompt === 'redirect') {
        response.writeHead(307, { location: forbiddenURL }).end();
      } else if (body.prompt === 'oversized-json') {
        response.writeHead(200, { 'Content-Type': 'application/json', 'Transfer-Encoding': 'chunked' })
          .end(Buffer.alloc(12 * 1024 * 1024 + 1, 32));
      } else {
        const formats = { 'invalid-pixels': Buffer.from('not an image').toString('base64'), 'wrong-size': wrongSize, 'valid-jpeg': jpg };
        const inline = Object.hasOwn(formats, body.prompt) ? formats[body.prompt] : png;
        const item = body.prompt === 'url-only' ? { url: forbiddenURL } : { b64_json: inline };
        response.writeHead(200, { 'Content-Type': 'application/json' }).end(JSON.stringify({ data: [item] }));
      }
    } catch (error) {
      response.writeHead(400).end();
      report.fixtureFailure = error.message;
    }
  });
  const providerPort = await listen(provider);

  chat = createServer(async (request, response) => {
    try {
      assert.equal(new URL(request.url, 'http://127.0.0.1').pathname, '/v1/messages');
      assert.equal(request.headers['x-api-key'], 'synthetic-chat-key');
      const body = await json(request);
      assert.equal(JSON.stringify(body).includes('synthetic-image-key'), false);
      assert.ok(body.tools.some(tool => tool.name === toolName));
      const content = body.messages.flatMap(message => typeof message.content === 'string'
        ? [{ type: 'text', text: message.content }] : message.content);
      const result = content.findLast(block => block.type === 'tool_result');
      if (result) report.modelReplies.push(JSON.stringify(result.content));
      const texts = content.filter(block => block.type === 'text').map(block => block.text);
      const prompt = result ? undefined : [...commands].find(command => texts.some(text => text.includes(command)));
      if (!result) assert.ok(prompt, `Model fixture expected a test command in ${JSON.stringify(texts.map(text =>
        text.replace(/<system-reminder>[\s\S]*?<\/system-reminder>/g, '').trim()).filter(Boolean))}`);
      streamModel(response, prompt === 'valid-media' ? validPrompt : prompt === 'edit-source-changed' ? editPrompt : prompt);
    } catch (error) {
      response.writeHead(400).end();
      report.fixtureFailure = error.message;
    }
  });
  const chatPort = await listen(chat);
  if (iosApp) {
    await runIOS(iosApp, ca, chatPort, providerPort);
  } else {
    const ready = join(scratch, 'ready.json');
    engine = spawn(process.execPath, [join(root, 'engine', 'main.mjs'), ready, token, join(scratch, 'state')], {
      env: { PATH: '/usr/bin:/bin' }, stdio: ['ignore', 'ignore', 'inherit'],
    });
    let port;
    for (let attempt = 0; attempt < 150 && engine.exitCode === null; attempt += 1) {
      try { ({ port } = JSON.parse(await readFile(ready, 'utf8'))); break; }
      catch (error) { if (error.code !== 'ENOENT') throw error; }
      await delay(30);
    }
    assert.ok(port, 'DSH runtime did not become ready');
    await mkdir(artifacts, { recursive: true });
    const testEnv = {
      PATH: process.env.PATH,
      DSH_IMAGE_FIXTURE_PORT: String(port),
      DSH_IMAGE_FIXTURE_TOKEN: token,
      DSH_IMAGE_FIXTURE_CHAT: `http://127.0.0.1:${chatPort}`,
      DSH_IMAGE_FIXTURE_PROVIDER: `https://127.0.0.1:${providerPort}/relay/v1`,
      DSH_IMAGE_FIXTURE_CERTIFICATE: anchor,
    };
    try {
      const { stdout, stderr } = await exec('swift', ['test', '--scratch-path', join(artifacts, 'swift-build'),
        '--filter', editing ? 'DSHImageEditingTests' : 'DSHImageGenerationTests'],
      { cwd: root, env: testEnv, maxBuffer: 4 * 1024 * 1024, timeout: 150_000 });
      process.stdout.write(stdout);
      process.stderr.write(stderr);
    } catch (error) {
      process.stdout.write(error.stdout ?? '');
      process.stderr.write(error.stderr ?? '');
      throw new Error(`Swift image generation fixture failed (${error.code ?? error.signal ?? 'unknown error'})`);
    }
  }
  assert.equal(report.fixtureFailure, undefined);
  assert.equal(report.forbiddenRequests, 0);
  if (editing) {
    assert.deepEqual(report.imageCalls, [editPrompt, 'edit-jpeg-source', 'edit-url-only', 'edit-redirect', ...(iosApp ? [] : [canvasPrompt])]);
    assert.equal(report.modelReplies.length, iosApp ? 10 : 12);
    assert.match(report.modelReplies[0], /user rejected tool/i);
    assert.match(report.modelReplies[1], /did not select an image to edit/i);
    assert.match(report.modelReplies[2], /user declined the image editing request/i);
    assert.match(report.modelReplies[3], /readable, single-frame PNG or JPEG/i);
    assert.match(report.modelReplies[4], /same-size PNG mask/);
    assert.match(report.modelReplies[5], /same-size PNG mask/);
    assert.match(report.modelReplies[6], /generated-images\/[0-9a-f-]+\.png/);
    assert.match(report.modelReplies[7], /generated-images\/[0-9a-f-]+\.png/);
    assert.match(report.modelReplies[8], /inline base64 image/i);
    assert.match(report.modelReplies[9], /HTTP 307/i);
    if (!iosApp) {
      assert.deepEqual(report.paintedMask, [64, 40]);
      assert.match(report.modelReplies[10], /image changed after the mask was drawn/i);
      assert.match(report.modelReplies[11], /generated-images\/[0-9a-f-]+\.png/);
      process.stdout.write(`Verified painted mask ${report.paintedMask.join('×')}, erased pixels, and that a replaced source is rejected.\n`);
    }
    process.stdout.write('Verified official DSH edit approvals, immutable selected pixels and mask, private multipart uploads, and new output files.\n');
  } else {
    assert.deepEqual(report.imageCalls, [validPrompt, 'valid-jpeg', 'url-only', 'redirect', 'invalid-pixels', 'wrong-size', 'oversized-json']);
    assert.equal(report.modelReplies.length, 9);
    assert.match(report.modelReplies[1], /user declined the image generation request/i);
    assert.match(report.modelReplies[2], /generated-images\/[0-9a-f-]+\.png/);
    assert.match(report.modelReplies[3], /generated-images\/[0-9a-f-]+\.jpg/);
    assert.match(report.modelReplies[4], /inline base64 image/i);
    assert.match(report.modelReplies[5], /HTTP 307/i);
    assert.match(report.modelReplies[6], /valid PNG or JPEG/i);
    assert.match(report.modelReplies[7], /valid PNG or JPEG/i);
    assert.match(report.modelReplies[8], /exceeds the workspace image size limit/i);
    process.stdout.write('Verified official DSH approvals, unchanged native approval payload, scoped PNG/JPEG, blocked URL results and redirects, and media bounds.\n');
  }
} catch (error) {
  if (report.fixtureFailure) process.stderr.write(`${report.fixtureFailure}\n`);
  process.stderr.write(`Fixture activity: ${report.modelReplies.length} tool results and ${report.imageCalls.length} image requests.\n`);
  process.stderr.write(`Synthetic tool replies: ${report.modelReplies.join(' | ')}\n`);
  throw error;
} finally {
  if (engine?.exitCode === null) {
    const exited = once(engine, 'exit');
    engine.kill();
    await exited;
  }
  for (const service of [chat, provider]) {
    service?.closeAllConnections();
    service?.close();
  }
  try {
    if (simulator) {
      await simctl('shutdown', simulator).catch(() => {});
      await simctl('delete', simulator);
    }
  } finally {
    await rm(scratch, { recursive: true, force: true });
  }
}
