import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { once } from 'node:events';
import { mkdir, mkdtemp, readdir, rm, writeFile } from 'node:fs/promises';
import { createServer } from 'node:http';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { test } from 'node:test';
import { Context } from '@deepseek-ai/cordis';
import jpeg from 'jpeg-js';
import { PNG } from 'pngjs';
import { MobileAttachmentStore, restoreArchiveImages } from '../mobile-attachments.mjs';
import { createRuntime } from '../runtime.mjs';

const source = PNG.sync.write({ width: 2, height: 1, data: Buffer.from([255, 0, 0, 255, 0, 0, 255, 127]) });
const model = 'fixture-vision';
const sessionId = 'picture-fixture';

test('normalizes JPEG uploads and rejects metadata-bearing portable images', async t => {
  const directory = await mkdtemp(join(tmpdir(), 'dsh-ios-jpeg-'));
  const context = new Context();
  t.after(async () => {
    await context.fiber.dispose();
    await rm(directory, { recursive: true, force: true });
  });
  await context.plugin(MobileAttachmentStore, { directory });
  const mediaType = 'image/jpeg';
  const comment = 'synthetic private comment';
  const exifBuffer = Buffer.from('Exif\0\0synthetic private fields');
  const original = jpeg.encode({ width: 2, height: 1, data: PNG.sync.read(source).data,
    comments: [comment], exifBuffer }, 95).data;
  assert.ok(original.includes(exifBuffer));
  assert.ok(original.includes(comment));
  const ref = await context.attachments.saveImage({ mediaType, data: original });
  const saved = await context.attachments.readImage(ref);
  assert.equal(jpeg.decode(saved.data).width, 2);
  assert.equal(saved.data.includes(exifBuffer), false);
  assert.equal(saved.data.includes(comment), false);
  const forged = { ...ref, bytes: original.length, attachmentId: createHash('sha256').update(original).digest('hex') };
  const events = [{ type: 'user/message', data: { content: [{ type: 'image', attachment: forged }] } }];
  const archive = { version: 2, images: [{ attachmentId: forged.attachmentId, data: original.toString('base64') }] };
  await assert.rejects(restoreArchiveImages(context.attachments, archive, events), /unexpected format/);
  assert.deepEqual(await readdir(directory), [ref.attachmentId]);
});

test('official DSH admits, routes, journals and replays images using private mobile storage', { timeout: 15_000 }, async t => {
  const directory = await mkdtemp(join(tmpdir(), 'dsh-ios-vision-'));
  const workspace = join(directory, 'workspace');
  const state = join(directory, 'state');
  const images = join(state, 'attachments', 'images');
  await mkdir(workspace);
  await mkdir(state);
  const requests = [];
  const server = createServer(async (request, response) => {
    const chunks = [];
    for await (const chunk of request) chunks.push(chunk);
    requests.push(JSON.parse(Buffer.concat(chunks)));
    response.setHeader('Content-Type', 'text/event-stream');
    response.end('data: ' + JSON.stringify({
      id: 'chatcmpl-dsh', object: 'chat.completion.chunk', created: 1, model,
      choices: [{ index: 0, delta: { role: 'assistant', content: 'Received.' }, finish_reason: 'stop' }],
    }) + '\n\ndata: [DONE]\n\n');
  });
  const listening = once(server, 'listening');
  server.listen(0, '127.0.0.1');
  await listening;

  let runtime;
  async function initialize(directory, inputModalities = ['text', 'image']) {
    runtime = await createRuntime(directory, {
      notify() {},
      request() { throw new Error('The image fixture did not request a host tool'); },
    });
    await runtime.dispatch('initialize', {
      cwd: workspace, provider: 'openai-compatible', model, inputModalities,
      baseURL: `http://127.0.0.1:${server.address().port}/v1`, apiKey: 'synthetic',
      approvalRequests: true,
    });
  }
  t.after(async () => {
    await runtime?.close();
    server.closeAllConnections();
    server.close();
    await rm(directory, { recursive: true, force: true });
  });

  await initialize(state);
  const image = { type: 'image', data: source.toString('base64'), mimeType: 'image/png', name: '../selected.png' };
  await assert.rejects(runtime.dispatch('session/prompt', { sessionId, contentBlocks: [
    image, { ...image, data: 'YWJj', mimeType: 'image/jpeg' },
  ] }), /does not match/);
  await assert.rejects(readdir(images), { code: 'ENOENT' });
  await runtime.dispatch('session/prompt', { sessionId, contentBlocks: [image] });
  await runtime.dispatch('session/wait', { sessionId });
  const sent = requests.at(-1).messages.flatMap(message => message.content).find(block => block?.type === 'image_url');
  assert.match(sent.image_url.url, /^data:image\/png;base64,/);
  assert.deepEqual(PNG.sync.read(Buffer.from(sent.image_url.url.split(',')[1], 'base64')).data, PNG.sync.read(source).data);

  const { events } = await runtime.dispatch('session/history', { sessionId });
  const saved = JSON.stringify(events);
  assert.equal(saved.includes(source.toString('base64')), false);
  assert.match(saved, /"name":"selected.png"/);
  assert.match(saved, /"attachmentId":"[0-9a-f]{64}"/);
  const [object] = await readdir(images);
  assert.match(object, /^[0-9a-f]{64}$/);

  await runtime.close();
  await initialize(state);
  await runtime.dispatch('session/resume', { sessionId });
  await runtime.dispatch('session/prompt', {
    sessionId, contentBlocks: [{ type: 'text', text: 'Continue from the saved picture.' }],
  });
  await runtime.dispatch('session/wait', { sessionId });
  assert.deepEqual(requests.at(-1).messages.flatMap(message => message.content)
    .find(block => block?.type === 'image_url'), sent);
  await assert.rejects(runtime.dispatch('session/prompt', { sessionId, contentBlocks: [
    { type: 'image', attachment: { attachmentId: object } },
  ] }), /Upload image data/);

  const { archive } = await runtime.dispatch('session/export', { sessionId });
  assert.equal(archive.version, 2);
  assert.equal(archive.images[0].attachmentId, object);

  await writeFile(join(images, object), Buffer.alloc(Buffer.from(sent.image_url.url.split(',')[1], 'base64').length));
  const before = requests.length;
  await runtime.dispatch('session/prompt', { sessionId, contentBlocks: [{ type: 'text', text: 'Continue.' }] });
  await runtime.dispatch('session/wait', { sessionId });
  assert.equal(requests.length, before);

  await runtime.close();
  const newState = join(directory, 'second-state');
  await mkdir(newState);
  await initialize(newState);
  const tampered = { ...archive, images: [{ ...archive.images[0], data: 'A'.repeat(archive.images[0].data.length) }] };
  await assert.rejects(runtime.dispatch('session/import', { archive: tampered }), /integrity check/);
  assert.deepEqual((await runtime.dispatch('session/list')).sessions, []);
  await runtime.dispatch('session/import', { archive });
  await runtime.dispatch('session/resume', { sessionId });
  await runtime.dispatch('session/prompt', {
    sessionId, contentBlocks: [{ type: 'text', text: 'Continue from the portable history.' }],
  });
  await runtime.dispatch('session/wait', { sessionId });
  assert.deepEqual(requests.at(-1).messages.flatMap(message => message.content)
    .find(block => block?.type === 'image_url'), sent);
  await runtime.close();
  const textState = join(directory, 'text-state');
  await mkdir(textState);
  await initialize(textState, ['text']);
  await assert.rejects(runtime.dispatch('session/prompt', { sessionId, contentBlocks: [image] }), /does not accept image input/);
  await assert.rejects(readdir(join(textState, 'attachments', 'images')), { code: 'ENOENT' });
});
