import { createHash } from 'node:crypto';
import { lstat, mkdtemp, readFile, realpath, rm } from 'node:fs/promises';
import { join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { Worker } from 'node:worker_threads';
import { contains } from '../workspace.mjs';
import { gallerySnapshots, galleryZIPLimit } from './reviewed-image-gallery.mjs';
import { checkedCanvasSnapshot } from './reviewed-image-canvas.mjs';
import { checkedInspirationSearch } from './reviewed-image-inspiration.mjs';

const defaultBundle = fileURLToPath(new URL('../ReviewedPlugins/', import.meta.url));
const runner = new URL('./reviewed-plugin-worker.mjs', import.meta.url);
const operations = new Set(['session-trash-list', 'image-studio-capabilities']);
const digestPattern = /^[a-f0-9]{64}$/;
const fileSizeLimit = 4 * 1024 * 1024;
const sessionLimit = 200;

export async function readReviewedPlugins(bundle = defaultBundle) {
  const path = join(bundle, 'manifest.json');
  let source;
  try {
    const info = await lstat(path);
    if (!info.isFile() || info.size > 64 * 1024) throw new Error('Invalid reviewed plug-in manifest');
    source = await readFile(path, 'utf8');
  } catch (error) {
    if (error.code === 'ENOENT') return new Map();
    throw error;
  }
  const manifest = JSON.parse(source);
  if (manifest?.format !== 1 || !Array.isArray(manifest.packages) || manifest.packages.length > 16) {
    throw new Error('Invalid reviewed plug-in manifest');
  }
  const root = await realpath(bundle);
  const packages = new Map();
  for (const record of manifest.packages) {
    if (!record || typeof record.name !== 'string' || !/^(?:@[a-z0-9][a-z0-9_.-]*\/)?[a-z0-9][a-z0-9_.-]*$/.test(record.name) ||
        packages.has(record.name) || typeof record.version !== 'string' || typeof record.description !== 'string' ||
        !operations.has(record.operation) || typeof record.entry !== 'string' ||
        [record.galleryZIP, record.canvasSnapshot, record.handdrawInspiration].some(value => value !== undefined && (value !== true ||
          record.name !== 'dsh-image-gen' || record.operation !== 'image-studio-capabilities')) ||
        !/^(?:[a-zA-Z0-9_-]+\/)*[a-zA-Z0-9_-]+\.m?js$/.test(record.entry) ||
        !digestPattern.test(record.files?.[record.entry])) {
      throw new Error('Invalid reviewed plug-in release');
    }
    const directory = join(root, 'packages', record.name);
    const entry = await verifiedPath(root, resolve(directory, record.entry));
    let metadata;
    if (record.operation === 'image-studio-capabilities') {
      const digest = record.files?.['package.json'];
      if (!digestPattern.test(digest)) throw new Error('Invalid reviewed plug-in metadata');
      metadata = { path: await verifiedPath(root, join(directory, 'package.json')), digest };
    }
    if (record.handdrawInspiration) {
      const notice = 'handraw-style-LICENSE.txt';
      const digest = record.files?.[notice];
      if (!digestPattern.test(digest)) throw new Error('Missing reviewed prompt-library license metadata');
      await verifiedBytes(await verifiedPath(root, join(directory, notice)), digest, 16 * 1024);
    }
    packages.set(record.name, {
      id: record.name, version: record.version, description: record.description, tools: [],
      operation: record.operation, entry, digest: record.files[record.entry], metadata,
      galleryZIP: record.galleryZIP, canvasSnapshot: record.canvasSnapshot,
      handdrawInspiration: record.handdrawInspiration,
    });
  }
  return packages;
}

async function verifiedPath(root, path) {
  if (!contains(root, path) || await realpath(path) !== path) throw new Error('Reviewed plug-in file is outside its app bundle');
  return path;
}

async function verifiedBytes(path, digest, byteLimit) {
  const info = await lstat(path);
  if (!info.isFile() || info.size > byteLimit) {
    throw new Error('The app-bundled plug-in failed its integrity check');
  }
  const bytes = await readFile(path);
  if (bytes.length > byteLimit || createHash('sha256').update(bytes).digest('hex') !== digest) {
    throw new Error('The app-bundled plug-in failed its integrity check');
  }
  return bytes;
}

async function verifyMetadata(metadata, id, version) {
  const value = JSON.parse(await verifiedBytes(metadata.path, metadata.digest, 64 * 1024));
  if (value?.name !== id || value.version !== version) throw new Error('The app-bundled plug-in metadata did not match its release');
}

async function runReviewedWorker(definition, dataDirectory, operation, payload, shutdown) {
  shutdown.throwIfAborted();
  const { id, version, metadata } = definition;
  const source = await verifiedBytes(definition.entry, definition.digest, fileSizeLimit);
  if (metadata) await verifyMetadata(metadata, id, version);
  const scratch = await realpath(await mkdtemp(join(dataDirectory, '.reviewed-plugin-')));
  try {
    const controller = AbortSignal.any([shutdown, AbortSignal.timeout(5_000)]);
    controller.throwIfAborted();
    const worker = new Worker(runner, {
      workerData: { source, name: id, version, operation, scratch, ...payload },
      env: { DSH_HOME: scratch, HOME: scratch }, argv: [], execArgv: [], stdout: true, stderr: true,
      resourceLimits: { maxOldGenerationSizeMb: 80, stackSizeMb: 4 },
    });
    const terminate = () => { void worker.terminate().catch(() => {}); };
    worker.stdout.resume();
    worker.stderr.resume();
    let response;
    let failure;
    worker.once('message', value => { response = value; });
    worker.once('error', error => { failure = error; });
    const stopped = new Promise(done => worker.once('exit', done));
    controller.addEventListener('abort', terminate, { once: true });
    try {
      const code = await stopped;
      controller.throwIfAborted();
      if (failure) throw failure;
      if (code !== 0 || response === undefined) throw new Error('The reviewed plug-in did not complete its approved operation');
      return response;
    } finally { controller.removeEventListener('abort', terminate); }
  } finally { await rm(scratch, { recursive: true, force: true }); }
}

export async function inspectReviewedPlugin(definition, dataDirectory, sessions, shutdown) {
  const { id, version, operation } = definition;
  const rows = sessions.slice(0, sessionLimit).map(({ sessionId, createdAt, eventCount }) => ({ sessionId, createdAt, eventCount }));
  const response = await runReviewedWorker(definition, dataDirectory, operation, { sessions: rows }, shutdown);
  if (operation === 'image-studio-capabilities' && response?.schemaVersion === 1) {
    return { id, version, schemaVersion: response.schemaVersion, defaultProvider: response.defaultProvider, providers: response.providers };
  }
  if (operation === 'session-trash-list' && Array.isArray(response)) {
    return { id, version, sessions: response, truncated: sessions.length > sessionLimit };
  }
  throw new Error('The reviewed plug-in did not complete its approved inspection');
}

export async function exportReviewedGalleryZIP(definition, dataDirectory, images, shutdown) {
  if (!definition.galleryZIP) throw new Error('This reviewed plug-in does not offer gallery ZIP export');
  const snapshots = gallerySnapshots(images);
  const response = await runReviewedWorker(definition, dataDirectory, 'image-gallery-zip', { images: snapshots }, shutdown);
  if (response?.imageCount !== snapshots.length || !/^dsh-gallery-\d{8}\.zip$/.test(response.filename) ||
      !(response.data instanceof Uint8Array) || response.data.byteLength > galleryZIPLimit) {
    throw new Error('The reviewed plug-in did not complete its approved export');
  }
  return { id: definition.id, version: definition.version, filename: response.filename,
    imageCount: response.imageCount, data: Buffer.from(response.data).toString('base64') };
}

export async function inspectReviewedImageCanvas(definition, dataDirectory, input, shutdown) {
  if (!definition.canvasSnapshot) throw new Error('This reviewed plug-in does not offer canvas inspection');
  const snapshot = checkedCanvasSnapshot(input);
  const result = await runReviewedWorker(definition, dataDirectory, 'image-canvas', { snapshot }, shutdown);
  if (result?.schemaVersion !== 1) throw new Error('The reviewed plug-in did not complete its approved canvas inspection');
  return { id: definition.id, version: definition.version, ...result };
}

export async function searchReviewedImageInspiration(definition, dataDirectory, input, shutdown) {
  if (!definition.handdrawInspiration) throw new Error('This reviewed plug-in does not offer offline inspiration');
  const search = checkedInspirationSearch(input);
  const result = await runReviewedWorker(definition, dataDirectory, 'image-inspiration', { search }, shutdown);
  if (result?.schemaVersion !== 1) throw new Error('The reviewed plug-in did not complete its approved inspiration search');
  return { id: definition.id, version: definition.version, ...result };
}
