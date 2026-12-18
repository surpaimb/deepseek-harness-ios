import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { cp, mkdir, mkdtemp, readFile, readdir, rm, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';
import { pathToFileURL } from 'node:url';
import { test } from 'node:test';
import { crc32 } from 'node:zlib';
import jpeg from 'jpeg-js';
import { PNG } from 'pngjs';
import yauzl from 'yauzl';
import { inspectReviewedPlugin, readReviewedPlugins } from '../execution/reviewed-plugins.mjs';

const staged = process.env.DSH_TEST_REVIEWED_ENGINE;
const skip = !staged && 'Set DSH_TEST_REVIEWED_ENGINE to an Engine staged with reviewed plug-ins.';
const id = '@xrn1997/dsh-session-delete';
const version = '0.14.1';
const imagePlugin = { id: 'dsh-image-gen', version: '0.11.4' };

async function directory(t) {
  const path = await mkdtemp(join(tmpdir(), 'dsh-ios-reviewed-'));
  t.after(() => rm(path, { force: true, recursive: true }));
  return path;
}

async function fixture(t) {
  const path = await mkdtemp(join(tmpdir(), 'dsh-ios-reviewed-'));
  const openRuntimes = new Set();
  t.after(async () => {
    try { await Promise.all([...openRuntimes].map(runtime => runtime.close())); }
    finally { await rm(path, { force: true, recursive: true }); }
  });
  const workspace = join(path, 'workspace');
  const otherWorkspace = join(path, 'other-workspace');
  const account = join(path, 'account');
  const otherAccount = join(path, 'other-account');
  await Promise.all([mkdir(workspace), mkdir(otherWorkspace)]);
  const { createRuntime } = await import(pathToFileURL(resolve(staged, 'runtime.mjs')));
  async function open(cwd = workspace, storage = account) {
    const runtime = await createRuntime(storage, {
      notify() {}, request() { throw new Error('Unexpected model or tool request'); },
    });
    openRuntimes.add(runtime);
    await runtime.dispatch('initialize', {
      cwd, provider: 'openai-compatible', model: 'offline-fixture', apiKey: 'reviewed-plugin-test-synthetic',
      baseURL: 'http://127.0.0.1:9/v1', approvalRequests: true,
    });
    return runtime;
  }
  async function close(runtime) {
    await runtime.close();
    openRuntimes.delete(runtime);
  }
  return { path, workspace, otherWorkspace, account, otherAccount, open, close };
}

test('reviewed original npm plug-in reads real Engine trash with scoped, durable host approval', { skip }, async t => {
  const { workspace, otherWorkspace, account, otherAccount, open, close } = await fixture(t);
  const first = await open();
  const sessionId = 'reviewed-plugin-session';
  await first.dispatch('session/working-directory/get', { sessionId });
  await close(first);

  const runtime = await open();
  const chosen = { id };
  const initial = await runtime.dispatch('plugins/catalog', {});
  assert.ok(initial.plugins.some(item => item.id === 'workspace-overview'));
  assert.deepEqual(initial.plugins.find(item => item.id === id), {
    id, version, description: 'View the current workspace trash using the original DSH session-delete plug-in.',
    source: 'app-bundle', tools: [], installedVersion: null, enabled: false, upgradeAvailable: false,
    inspection: 'session-trash-list',
  });
  await assert.rejects(runtime.dispatch('plugins/inspect', chosen), /enable/i);
  await runtime.dispatch('plugins/install', chosen);
  await assert.rejects(runtime.dispatch('plugins/inspect', chosen), /enable/i);
  await runtime.dispatch('plugins/enable', chosen);
  assert.deepEqual(await runtime.dispatch('plugins/inspect', chosen), { id, version, sessions: [], truncated: false });

  await runtime.dispatch('session/trash/move', { sessionId });
  const journal = join(account, 'sessions', 'trash', `${sessionId}.session.json`);
  const before = await readFile(journal);
  const { sessions } = await runtime.dispatch('session/trash/list', {});
  assert.equal(sessions[0]?.sessionId, sessionId);
  assert.deepEqual(await runtime.dispatch('plugins/inspect', chosen), { id, version, sessions, truncated: false });
  await assert.rejects(runtime.dispatch('plugins/inspect', { ...chosen, operation: 'restore' }), /choose/i);
  await assert.rejects(runtime.dispatch('plugins/purge', chosen), /unknown/i);
  await assert.rejects(runtime.dispatch('session/trash/purge', { sessionId }), /confirm/i);
  assert.deepEqual(await readFile(journal), before);
  assert.equal((await readdir(account)).some(name => name.startsWith('.reviewed-plugin-')), false);
  await close(runtime);

  const alternate = await open(otherWorkspace);
  assert.deepEqual(await alternate.dispatch('plugins/inspect', chosen), { id, version, sessions: [], truncated: false });
  await close(alternate);
  const distinctAccount = await open(workspace, otherAccount);
  await assert.rejects(distinctAccount.dispatch('plugins/inspect', chosen), /enable/i);
  await close(distinctAccount);

  const reopened = await open();
  assert.deepEqual(await reopened.dispatch('plugins/inspect', chosen), { id, version, sessions, truncated: false });
  await reopened.dispatch('session/trash/restore', { sessionId });
  assert.deepEqual(await reopened.dispatch('plugins/inspect', chosen), { id, version, sessions: [], truncated: false });
  await reopened.dispatch('plugins/disable', chosen);
  await assert.rejects(reopened.dispatch('plugins/inspect', chosen), /enable/i);
  await reopened.dispatch('plugins/uninstall', chosen);
  const final = await reopened.dispatch('plugins/catalog', {});
  assert.equal(final.plugins.find(item => item.id === id)?.installedVersion, null);
  await close(reopened);
});

test('reviewed original Image Studio returns only its static model and output options', { skip }, async t => {
  const { path, open, close } = await fixture(t);
  const runtime = await open();
  const chosen = { id: imagePlugin.id };
  const initial = await runtime.dispatch('plugins/catalog', {});
  const listed = initial.plugins.find(item => item.id === imagePlugin.id);
  assert.equal(listed.version, imagePlugin.version);
  assert.equal(listed.inspection, 'image-studio-capabilities');
  assert.deepEqual(listed.tools, []);
  await assert.rejects(runtime.dispatch('plugins/inspect', chosen), /enable/i);
  await runtime.dispatch('plugins/install', chosen);
  await runtime.dispatch('plugins/enable', chosen);
  await assert.rejects(runtime.dispatch('plugins/inspect', { ...chosen, method: 'POST' }), /choose/i);
  const result = await runtime.dispatch('plugins/inspect', chosen);
  assert.deepEqual(Object.keys(result).sort(), ['defaultProvider', 'id', 'providers', 'schemaVersion', 'version']);
  assert.equal(result.id, imagePlugin.id);
  assert.equal(result.version, imagePlugin.version);
  assert.equal(result.schemaVersion, 1);
  assert.equal(result.defaultProvider, 'google');
  assert.deepEqual(result.providers.map(row => row.provider), [
    'google', 'openai', 'openai-compat', 'seedream', 'dashscope', 'xai', 'zhipu', 'chatgpt-sub', 'grok-sub', 'google-sub',
  ]);
  const openai = result.providers.find(row => row.provider === 'openai');
  assert.equal(openai.model, 'gpt-image-2.6-flare');
  assert.equal(openai.supportsEditing, true);
  assert.deepEqual(openai.resolutionOptions['1:1'].map(row => row.label), ['1K · 1024x1024', '2K · 2048x2048']);
  assert.deepEqual(openai.qualityOptions.map(row => row.value), ['auto', 'low', 'medium', 'high']);
  assert.deepEqual(openai.watermark, { generate: 'unavailable', edit: 'unavailable' });
  const qwen = result.providers.find(row => row.provider === 'dashscope');
  assert.equal(qwen.watermark.generate, 'supported');
  const encoded = JSON.stringify(result);
  for (const excluded of ['reviewed-plugin-test-synthetic', path, 'workspaceRoot', 'configured', 'modelDiscoveryPending', 'http:']) {
    assert.equal(encoded.includes(excluded), false);
  }
  await close(runtime);
  const reopened = await open();
  assert.deepEqual(await reopened.dispatch('plugins/inspect', chosen), result);
  await close(reopened);
});

function unzip(data) {
  return new Promise((resolve, reject) => {
    yauzl.fromBuffer(data, { lazyEntries: true, strictFileNames: true }, (error, zip) => {
      if (error) return reject(error);
      const files = [];
      zip.on('error', reject);
      zip.on('end', () => resolve(files));
      zip.on('entry', entry => zip.openReadStream(entry, async (failure, readable) => {
        if (failure) return reject(failure);
        try {
          const chunks = [];
          for await (const chunk of readable) chunks.push(chunk);
          files.push({ name: entry.fileName, crc: entry.crc32, data: Buffer.concat(chunks) });
          zip.readEntry();
        } catch (cause) { reject(cause); }
      }));
      zip.readEntry();
    });
  });
}

test('reviewed original gallery ZIP preserves selected image bytes, names and CRCs', { skip }, async t => {
  const { open, close } = await fixture(t);
  const runtime = await open();
  const chosen = { id: imagePlugin.id };
  const source = { width: 3, height: 2, data: Buffer.from(Array.from({ length: 24 }, (_, index) => index * 10)) };
  const originalPNG = PNG.sync.write(source);
  const originalJPG = Buffer.from(jpeg.encode(source, 80).data);
  const alternateJPG = Buffer.from(jpeg.encode(source, 90).data);
  const stem = '0cd2926a-352f-446c-ae54-677bab75b855';
  const from = (file, mediaType, data) => ({ name: stem + file, mediaType, width: source.width, height: source.height,
    base64: data.toString('base64') });
  const images = [from('.png', 'image/png', originalPNG), from('.jpeg', 'image/jpeg', originalJPG), from('.jpg', 'image/jpeg', alternateJPG)];
  const initialCatalog = await runtime.dispatch('plugins/catalog', {});
  assert.equal(initialCatalog.plugins.find(item => item.id === imagePlugin.id)?.galleryZIPAvailable, true);
  await assert.rejects(runtime.dispatch('plugins/gallery-zip', { ...chosen, images }), /enable/i);
  await runtime.dispatch('plugins/install', chosen);
  await runtime.dispatch('plugins/enable', chosen);
  await assert.rejects(runtime.dispatch('plugins/gallery-zip', { ...chosen, images, outputPath: '/export' }), /choose/i);
  await assert.rejects(runtime.dispatch('plugins/gallery-zip', { ...chosen, images: [] }), /selected gallery/i);
  await assert.rejects(runtime.dispatch('plugins/gallery-zip', { ...chosen, images: Array(17).fill(images[0]) }), /selected gallery/i);
  for (const invalid of [{ name: '../outside.png' }, { mediaType: 'image/jpeg' }, { width: 2 }, { base64: 'aGk=' }, { originalKey: 'a'.repeat(64) }]) {
    await assert.rejects(runtime.dispatch('plugins/gallery-zip', { ...chosen, images: [{ ...images[0], ...invalid }] }), /selected gallery/i);
  }
  const exported = await runtime.dispatch('plugins/gallery-zip', { ...chosen, images });
  assert.deepEqual(Object.keys(exported).sort(), ['data', 'filename', 'id', 'imageCount', 'version']);
  assert.equal(exported.version, imagePlugin.version);
  assert.equal(exported.imageCount, 3);
  assert.match(exported.filename, /^dsh-gallery-\d{8}\.zip$/);
  const files = await unzip(Buffer.from(exported.data, 'base64'));
  assert.deepEqual(files.map(file => file.name), [`${stem}.png`, `${stem}.jpg`, `${stem}-1.jpg`]);
  assert.deepEqual(files.map(file => file.data), [originalPNG, originalJPG, alternateJPG]);
  assert.deepEqual(files.map(file => file.crc), [originalPNG, originalJPG, alternateJPG].map(data => crc32(data)));
  await runtime.dispatch('plugins/disable', chosen);
  await assert.rejects(runtime.dispatch('plugins/gallery-zip', { ...chosen, images }), /enable/i);
  await close(runtime);
});

test('original Image Studio mirrors a canvas push and reviews the exact selected screenshot', { skip }, async t => {
  const { account, open, close } = await fixture(t);
  const runtime = await open();
  const chosen = { id: imagePlugin.id };
  const data = PNG.sync.write(new PNG({ width: 3, height: 2 }));
  const image = { width: 3, height: 2, mediaType: 'image/png', base64: data.toString('base64') };
  const nodes = [
    { kind: 'note', text: '画布上的用户批注' }, { kind: 'draw' }, { kind: 'image', name: 'Reference', width: 12.7, height: 20.2 },
  ];
  const snapshot = { nodes, selectedIndices: [0, 2], image };
  const catalog = await runtime.dispatch('plugins/catalog', {});
  assert.equal(catalog.plugins.find(row => row.id === chosen.id).canvasSnapshotAvailable, true);
  await assert.rejects(runtime.dispatch('plugins/image-canvas', { ...chosen, snapshot }), /enable/i);
  await runtime.dispatch('plugins/install', chosen);
  await runtime.dispatch('plugins/enable', chosen);
  for (const invalid of [
    { ...snapshot, selectedIndices: [0, 0] }, { ...snapshot, selectedIndices: [] }, { ...snapshot, selectedIndices: [nodes.length] },
    { ...snapshot, nodes: Array(49).fill(nodes[0]) },
    { ...snapshot, image: { ...image, width: 2 } }, { ...snapshot, image: { ...image, base64: 'aGk=' } },
    { ...snapshot, selectionPath: '/arbitrary.png' }, { ...snapshot, nodes: [{ kind: 'image', width: -1 }], selectedIndices: [0] },
  ]) {
    await assert.rejects(runtime.dispatch('plugins/image-canvas', { ...chosen, snapshot: invalid }), /invalid reviewed image studio/i);
  }
  const review = await runtime.dispatch('plugins/image-canvas', { ...chosen, snapshot });
  assert.deepEqual(Object.keys(review).sort(), ['digest', 'id', 'nodeCount', 'schemaVersion', 'selectionCount', 'selectionImage', 'version']);
  assert.equal(review.version, imagePlugin.version);
  assert.equal(review.schemaVersion, 1);
  assert.equal(review.nodeCount, 3);
  assert.equal(review.selectionCount, 2);
  assert.match(review.digest, /Selection: 2 shapes \(note, image\)/);
  assert.match(review.digest, /selected: note "画布上的用户批注"/);
  assert.match(review.digest, /selected: image 13x20 "Reference"/);
  assert.match(review.digest, /draw \(freehand stroke\)/);
  assert.deepEqual(review.selectionImage, { bytes: data.length, width: image.width, height: image.height,
    mediaType: 'image/png', attachmentId: createHash('sha256').update(data).digest('hex') });
  const jpegData = Buffer.from(jpeg.encode({ ...image, data: Buffer.alloc(24, 127) }, 90).data);
  const jpegReview = await runtime.dispatch('plugins/image-canvas', { ...chosen,
    snapshot: { ...snapshot, image: { ...image, mediaType: 'image/jpeg', base64: jpegData.toString('base64') } } });
  assert.equal(jpegReview.selectionImage?.mediaType, 'image/jpeg');
  assert.equal(jpegReview.selectionImage?.attachmentId, createHash('sha256').update(jpegData).digest('hex'));
  const second = await runtime.dispatch('plugins/image-canvas', { ...chosen, snapshot: { nodes: [], selectedIndices: [] } });
  assert.match(second.digest, /Selection: none/);
  assert.doesNotMatch(second.digest, /画布上的用户批注/);
  assert.equal(second.selectionImage, null);
  assert.equal((await readdir(account)).some(name => name.startsWith('.reviewed-plugin-')), false);
  await close(runtime);
});

test('original Image Studio searches only the licensed Handraw-style prompts offline', { skip }, async t => {
  const { open, close } = await fixture(t);
  const runtime = await open();
  const chosen = { id: imagePlugin.id };
  const bundle = resolve(staged, 'ReviewedPlugins');
  const path = resolve(bundle, 'packages', imagePlugin.id, 'handraw-style-LICENSE.txt');
  const pinnedNoticeSHA = '7af45d0332fe85bd08e4b5f5f9094b1ed94a86046541a04bfbdc0775743b11b5';
  assert.equal(createHash('sha256').update(await readFile(path)).digest('hex'), pinnedNoticeSHA);
  const release = (await readReviewedPlugins(bundle)).get(imagePlugin.id);
  const entry = await readFile(release.entry, 'utf8');
  assert.equal(release.digest, 'bb719246702de2469fff3f33b064eb00d6b8f17f602ca784892a44b28e99e796');
  assert.equal(createHash('sha256').update(entry).digest('hex'), release.digest);
  assert.match(entry, /^\/\* Modified by dsh-ios-runtime/);
  assert.doesNotMatch(entry, /awesome_gpt_image_2_default|awesome-gpt-image-2\.json/);
  const catalog = await runtime.dispatch('plugins/catalog', {});
  assert.equal(catalog.plugins.find(row => row.id === chosen.id)?.inspirationAvailable, true);
  const search = input => runtime.dispatch('plugins/image-inspiration', { ...chosen, search: input });
  await assert.rejects(search({}), /enable/i);
  await runtime.dispatch('plugins/install', chosen);
  await runtime.dispatch('plugins/enable', chosen);
  for (const invalid of [{ source: 'awesome-gpt-image-2' }, { limit: 21 }, { category: ' ' }, { query: 'x'.repeat(257) }]) {
    await assert.rejects(search(invalid), /bundled prompt library/i);
  }
  const sample = await search({ limit: 1 });
  assert.equal(sample.version, imagePlugin.version);
  assert.equal(sample.schemaVersion, 1);
  assert.equal(sample.total, 435);
  assert.deepEqual(sample.hits.map(hit => hit.id), ['s-001']);
  assert.deepEqual(sample.source, { id: 'handraw-style', author: 'yang0', repository: 'https://github.com/yang0/handraw-style',
    revision: '50998b094866e22007001161bca12c892a3796b1', license: 'MIT' });
  const color = await search({ query: '克莱因蓝' });
  assert.equal(color.total, 1);
  assert.equal(color.hits[0].id, 'c-c-01');
  assert.match(color.hits[0].prompt, /克莱因蓝/);
  assert.deepEqual(Object.keys(color.hits[0]).sort(), ['category', 'id', 'prompt', 'title']);
  const layout = await search({ category: '排版 · 信息图', limit: 2 });
  assert.equal(layout.total, 33);
  assert.deepEqual(layout.hits.map(hit => hit.id), ['l-ig-001', 'l-ig-002']);
  const nonexistent = await search({ query: 'not-a-handraw-fixture-9f1840' });
  assert.equal(nonexistent.total, 0);
  assert.deepEqual(nonexistent.hits, []);
  await runtime.dispatch('plugins/disable', chosen);
  await assert.rejects(search({}), /enable/i);
  await close(runtime);
});

test('bundle digest rejects a modified reviewed executable before Worker launch', { skip }, async t => {
  const path = await directory(t);
  const bundle = join(path, 'ReviewedPlugins');
  await cp(resolve(staged, 'ReviewedPlugins'), bundle, { recursive: true });
  const release = (await readReviewedPlugins(bundle)).get(id);
  assert.equal(release?.version, version);
  await writeFile(release.entry, 'throw new Error("unexpected execution")');
  await assert.rejects(inspectReviewedPlugin(release, path, [], new AbortController().signal), /integrity/i);
});

test('image plug-in reads its own verified version without general package require', { skip }, async t => {
  const path = await directory(t);
  const bundle = join(path, 'ReviewedPlugins');
  await cp(resolve(staged, 'ReviewedPlugins'), bundle, { recursive: true });
  const release = (await readReviewedPlugins(bundle)).get(imagePlugin.id);
  assert.equal(release?.version, imagePlugin.version);
  await writeFile(release.metadata.path, JSON.stringify({ name: imagePlugin.id, version: '0.0.0' }));
  await assert.rejects(inspectReviewedPlugin(release, path, [], new AbortController().signal), /integrity/i);
});
