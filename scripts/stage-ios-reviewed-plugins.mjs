#!/usr/bin/env node
import { createHash, randomUUID } from 'node:crypto';
import { execFileSync } from 'node:child_process';
import { lstat, mkdir, mkdtemp, readFile, rename, rm, writeFile } from 'node:fs/promises';
import { basename, dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';

const root = fileURLToPath(new URL('../', import.meta.url));
const definition = join(root, 'tooling', 'reviewed-plugins', 'catalog.json');
const byteLimit = 4 * 1024 * 1024;
const largestArchive = 32 * 1024 * 1024;
const approvedLicenses = new Set(['MIT', 'Apache-2.0', 'BSD-2-Clause', 'BSD-3-Clause', 'ISC']);
const approvedOperations = new Set(['session-trash-list', 'image-studio-capabilities']);
const packageName = /^(?:@[a-z0-9][a-z0-9_.-]*\/)?[a-z0-9][a-z0-9_.-]*$/;
const versionNumber = /^\d+\.\d+\.\d+(?:-[a-zA-Z0-9.-]+)?$/;
const approvedEntry = /^(?:[a-zA-Z0-9_-]+\/)*[a-zA-Z0-9_-]+\.m?js$/;
const handdrawNotice = 'handraw-style-LICENSE.txt';
const handdrawNoticeDigest = '7af45d0332fe85bd08e4b5f5f9094b1ed94a86046541a04bfbdc0775743b11b5';
const originalImageStudioDigest = '966a1650de0ca0450bd4fe7b0c3d01bf7936a4242c864b7f22e8d329194ce55c';
const stagedImageStudioDigest = 'bb719246702de2469fff3f33b064eb00d6b8f17f602ca784892a44b28e99e796';

function stageImageStudioEntry(input) {
  if (createHash('sha256').update(input).digest('hex') !== originalImageStudioDigest) {
    throw new Error('The original Image Studio entry changed and needs a new review');
  }
  // The second prompt collection includes third-party cases without entry-level licenses.
  const source = input.toString('utf8');
  const first = source.indexOf('//#region lib/types/inspiration/data/awesome-gpt-image-2.json\n');
  const last = source.indexOf('//#region lib/types/inspiration/data/handraw-style.json\n');
  if (first < 0 || last <= first) throw new Error('The reviewed Image Studio data regions changed');
  const notice = '/* Modified by dsh-ios-runtime to omit the awesome-gpt-image-2 case corpus and its built-in catalog entry. */\n';
  const entry = (source.slice(0, first) + source.slice(last))
    .replace('parseInspirationSnapshot(awesome_gpt_image_2_default).sources[0], ', '');
  const data = Buffer.from(notice + entry);
  if (createHash('sha256').update(data).digest('hex') !== stagedImageStudioDigest) {
    throw new Error('The staged Image Studio entry does not match its approved digest');
  }
  return data;
}

async function readIfPresent(path, limit) {
  try {
    const info = await lstat(path);
    if (!info.isFile() || info.size > limit) throw new Error('Invalid cached reviewed plug-in archive');
    return await readFile(path);
  }
  catch (error) { if (error.code !== 'ENOENT') throw error; }
}

function checkIntegrity(bytes, integrity) {
  return `sha512-${createHash('sha512').update(bytes).digest('base64')}` === integrity;
}

async function readBounded(response, limit) {
  const buffers = [];
  let size = 0;
  for await (const chunk of response.body) {
    size += chunk.length;
    if (size > limit) throw new Error('The reviewed archive exceeded its download limit');
    buffers.push(chunk);
  }
  return Buffer.concat(buffers);
}

async function archiveFor(entry, cache) {
  const filename = `${entry.name.split('/').at(-1)}-${entry.version}.tgz`;
  const cacheName = `${entry.name.replace('/', '-')}-${entry.version}.tgz`;
  const archive = join(cache, cacheName);
  const limit = entry.archiveByteLimit ?? byteLimit;
  const existing = await readIfPresent(archive, limit);
  if (existing !== undefined) {
    if (existing.length > limit || !checkIntegrity(existing, entry.integrity)) throw new Error(`Invalid cached archive for ${entry.name}`);
    return existing;
  }
  if (process.env.DSH_REVIEWED_PLUGINS_OFFLINE === '1') throw new Error(`Offline reviewed package cache is missing ${cacheName}`);
  const url = `https://registry.npmjs.org/${entry.name}/-/${filename}`;
  const response = await fetch(url, { redirect: 'error', signal: AbortSignal.timeout(45_000) });
  if (!response.ok) throw new Error(`Could not fetch ${entry.name}: HTTP ${response.status}`);
  const bytes = await readBounded(response, limit);
  if (!checkIntegrity(bytes, entry.integrity)) throw new Error(`Archive integrity did not match ${entry.name}@${entry.version}`);
  const temporary = `${archive}.${randomUUID()}.tmp`;
  try {
    await writeFile(temporary, bytes, { flag: 'wx', mode: 0o600 });
    await rename(temporary, archive);
  } finally { await rm(temporary, { force: true }); }
  return bytes;
}

function approvedPackage(entry, unique) {
  if (!entry || typeof entry.name !== 'string' || !packageName.test(entry.name) || unique.has(entry.name) ||
      typeof entry.version !== 'string' || !versionNumber.test(entry.version) ||
      typeof entry.integrity !== 'string' || !/^sha512-[a-zA-Z0-9+/]{86}==$/.test(entry.integrity) ||
      typeof entry.entry !== 'string' || !approvedEntry.test(entry.entry) ||
      !approvedLicenses.has(entry.license) || !approvedOperations.has(entry.operation) ||
      [entry.galleryZIP, entry.canvasSnapshot, entry.handdrawInspiration].some(value => value !== undefined && (value !== true ||
        entry.name !== 'dsh-image-gen' || entry.operation !== 'image-studio-capabilities')) ||
      (entry.archiveByteLimit !== undefined && (!Number.isSafeInteger(entry.archiveByteLimit) ||
        entry.archiveByteLimit < byteLimit || entry.archiveByteLimit > largestArchive)) ||
      typeof entry.description !== 'string' || !entry.description.trim() || entry.description.length > 300 ||
      !Array.isArray(entry.notices) || !entry.notices.includes('LICENSE') ||
      entry.notices.some(file => typeof file !== 'string' || !/^[a-zA-Z0-9_.-]+$/.test(file) || file === '.' || file === '..')) {
    throw new Error('Invalid reviewed plug-in release declaration');
  }
  unique.add(entry.name);
}

async function stage(destination, cache) {
  try { await lstat(destination); throw new Error('Choose a new reviewed plug-in destination'); }
  catch (error) { if (error.code !== 'ENOENT') throw error; }
  const catalog = JSON.parse(await readFile(definition, 'utf8'));
  if (catalog.format !== 1 || !Array.isArray(catalog.packages) || catalog.packages.length > 16) {
    throw new Error('Invalid reviewed plug-in catalog');
  }
  const unique = new Set();
  for (const entry of catalog.packages) approvedPackage(entry, unique);
  await mkdir(cache, { recursive: true, mode: 0o700 });
  const temporary = await mkdtemp(join(dirname(destination), '.reviewed-plugins-'));
  const packages = [];
  try {
    for (const entry of catalog.packages) {
      const verified = await archiveFor(entry, cache);
      const extracted = join(temporary, 'packages', entry.name);
      const filenames = ['package.json', entry.entry, ...new Set(entry.notices)];
      const files = Object.create(null);
      for (const name of filenames) {
        const original = execFileSync('tar', ['-xOf', '-', `package/${name}`], { input: verified, maxBuffer: byteLimit });
        if (!original.length) throw new Error(`Missing approved package file ${entry.name}/${name}`);
        const data = entry.name === 'dsh-image-gen' && name === entry.entry ? stageImageStudioEntry(original) : original;
        const target = join(extracted, name);
        await mkdir(dirname(target), { recursive: true });
        await writeFile(target, data, { flag: 'wx' });
        files[name] = createHash('sha256').update(data).digest('hex');
      }
      if (entry.handdrawInspiration) {
        const notice = await readFile(join(dirname(definition), handdrawNotice));
        if (createHash('sha256').update(notice).digest('hex') !== handdrawNoticeDigest) {
          throw new Error('The licensed handraw-style notice does not match its pinned revision');
        }
        await writeFile(join(extracted, handdrawNotice), notice, { flag: 'wx' });
        files[handdrawNotice] = handdrawNoticeDigest;
      }
      const metadata = JSON.parse(await readFile(join(extracted, 'package.json'), 'utf8'));
      if (metadata.name !== entry.name || metadata.version !== entry.version || metadata.license !== entry.license ||
          (metadata.type !== 'module' && !entry.entry.endsWith('.mjs')) ||
          Object.keys(metadata.dependencies ?? {}).length || Object.keys(metadata.optionalDependencies ?? {}).length) {
        throw new Error(`Unexpected identity or dependency closure for ${entry.name}`);
      }
      packages.push({ ...entry, files });
      console.log(`Reviewed ${entry.name}@${entry.version}: ${entry.integrity}`);
    }
    await writeFile(join(temporary, 'manifest.json'), JSON.stringify({ format: 1, packages }, null, 2) + '\n');
    await rename(temporary, destination);
  } finally { await rm(temporary, { force: true, recursive: true }); }
}

if (process.argv.length !== 3 || !process.argv[2] || basename(process.argv[2]) === '.') {
  throw new Error('Usage: node stage-ios-reviewed-plugins.mjs <new-reviewed-package-directory>');
}
await stage(resolve(process.argv[2]), resolve(process.env.DSH_REVIEWED_PLUGINS_CACHE ?? join(root, '.artifacts', 'reviewed-plugin-cache')));
