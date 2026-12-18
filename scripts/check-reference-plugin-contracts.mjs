#!/usr/bin/env node
import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { createHash } from 'node:crypto';
import { existsSync, mkdirSync, mkdtempSync, readFileSync, renameSync, rmSync, symlinkSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';

const root = fileURLToPath(new URL('../', import.meta.url));
const artifacts = join(root, '.artifacts', 'upstream-component-audit');
const downloads = [
  {
    label: 'image', name: 'dsh-image-gen', version: '0.11.4',
    url: 'https://registry.npmjs.org/dsh-image-gen/-/dsh-image-gen-0.11.4.tgz',
    digest: 'yXAqFbO9gRvwDjasK7AYCNmfWP8q5U9ZjeVJcMVtyyt1DS5qZJ3k0ndPfxdUU9tMTlSX/DUPWtd8P1UAdVUkkg==',
  },
  {
    label: 'trash', name: '@xrn1997/dsh-session-delete', version: '0.14.1',
    url: 'https://registry.npmjs.org/@xrn1997/dsh-session-delete/-/dsh-session-delete-0.14.1.tgz',
    digest: 'EMWqWKZZs2/VJOLUtOnscYY5IKtTPGcd5DyNcR8/bIEvBRKSFO9O6XncPV6O7PO/UASncMCXeZYOuSLec/aRPQ==',
  },
];
mkdirSync(artifacts, { recursive: true });
const workspace = mkdtempSync(join(artifacts, '.contract-'));

function verify(bytes, item) {
  assert.equal(createHash('sha512').update(bytes).digest('base64'), item.digest, item.name);
}

async function stage(item) {
  const archive = join(artifacts, `${item.label}.tgz`);
  if (!existsSync(archive)) {
    if (process.env.DSH_REFERENCE_PLUGINS_OFFLINE === '1') throw new Error(`Missing cached ${item.name} archive`);
    const response = await fetch(item.url, { redirect: 'error', signal: AbortSignal.timeout(60_000) });
    if (!response.ok) throw new Error(`Could not fetch ${item.name}: HTTP ${response.status}`);
    const bytes = Buffer.from(await response.arrayBuffer());
    verify(bytes, item);
    const temporary = join(workspace, `${item.label}.tgz`);
    writeFileSync(temporary, bytes);
    renameSync(temporary, archive);
  }
  verify(readFileSync(archive), item);
  const staged = join(workspace, item.label);
  mkdirSync(join(staged, 'lib'), { recursive: true });
  const files = ['package.json', 'lib/index.js', 'LICENSE'];
  if (item.label === 'trash') files.push('THIRD_PARTY_NOTICES.md');
  for (const name of files) {
    const data = execFileSync('tar', ['-xOf', archive, `package/${name}`], { maxBuffer: 8 * 1024 * 1024 });
    writeFileSync(join(staged, name), data);
  }
  const { name, version, license } = JSON.parse(readFileSync(join(staged, 'package.json'), 'utf8'));
  assert.deepEqual({ name, version, license }, { name: item.name, version: item.version, license: 'Apache-2.0' });
  assert.match(readFileSync(join(staged, 'LICENSE'), 'utf8'), /Apache License/);
  return { ...item, path: join(staged, 'lib', 'index.js') };
}

async function verifyTrashPing(entry) {
  const plugin = await import(pathToFileURL(entry.path));
  assert.deepEqual(plugin.inject, ['workspaceRegistry', 'storageDomain', 'connection']);
  const registered = new Map();
  const disposers = [];
  const connection = { fetch: { register(route) {
    registered.set(route.path, route);
    return async () => registered.delete(route.path);
  } } };
  plugin.apply({
    workspaceRegistry: {},
    storageDomain: { open() { throw new Error('The ping must not access storage'); } },
    get(name) { return name === 'connection' ? connection : undefined; },
    effect(start) { disposers.push(start()); },
  });
  try {
    const ping = registered.get('/api/dsh-session-delete-api/ping');
    assert.deepEqual(ping.methods, ['GET']);
    const result = await ping.fetch(new Request(`http://127.0.0.1${ping.path}`));
    assert.equal(result.status, 200);
    assert.deepEqual(await result.json(), { ok: true, value: 'pong' });
  } finally {
    for (const dispose of disposers.reverse()) await dispose();
  }
  assert.equal(registered.size, 0);
}

try {
  const [image, trash] = await Promise.all(downloads.map(stage));
  const dependencies = join(root, 'engine', 'node_modules');
  assert.ok(existsSync(join(dependencies, '@deepseek-ai', 'cordis')), 'Install the pinned engine dependencies first');
  symlinkSync(dependencies, join(workspace, 'node_modules'), 'dir');
  process.env.DSH_HOME = join(workspace, 'local-home');
  globalThis.fetch = () => { throw new Error('Unexpected network in local contract smoke'); };
  const imagePlugin = await import(pathToFileURL(image.path));
  assert.deepEqual(imagePlugin.inject, ['tools', 'attachments', 'credentials']);
  const attachment = { attachmentId: 'synthetic-reference', mediaType: 'image/png', bytes: 64, width: 3, height: 2 };
  assert.deepEqual(imagePlugin.imageAttachmentFromMeta({ kind: 'dsh-image-gen', attachment }), attachment);
  assert.equal(imagePlugin.imageAttachmentFromMeta({ kind: 'dsh-image-gen', attachment: { ...attachment, width: 0 } }), undefined);
  await verifyTrashPing(trash);
  console.log(JSON.stringify({ imageAttachmentMetadata: image.version, trashWebHostPing: trash.version,
    licenses: 'Apache-2.0', requestsToProvider: 0, changedSessions: 0 }, null, 2));
} finally {
  rmSync(workspace, { recursive: true, force: true });
}
