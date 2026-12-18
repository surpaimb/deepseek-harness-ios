#!/usr/bin/env node
import { createHash, createPrivateKey, randomUUID, sign } from 'node:crypto';
import { constants } from 'node:fs';
import { link, lstat, open, realpath, unlink } from 'node:fs/promises';
import { basename, dirname, join, resolve } from 'node:path';

const maximumCatalogBytes = 256 * 1024;
const maximumArchiveBytes = 400 * 1024;
const decodeUTF8 = new TextDecoder('utf-8', { fatal: true });

function hasFields(value, fields) {
  return value !== null && typeof value === 'object' && !Array.isArray(value) &&
    Object.keys(value).length === fields.length && fields.every(field => Object.hasOwn(value, field));
}

function validPathComponent(component) {
  return component.length > 0 && component.length <= 128 && component !== '.' && component !== '..' &&
    !/[^a-zA-Z0-9._-]/u.test(component);
}

async function readBoundedFile(path, maximumBytes, label, canonicalArchive = false) {
  if (constants.O_NOFOLLOW === undefined) throw new Error('This filesystem needs no-follow file access.');
  const file = await open(path, constants.O_RDONLY | constants.O_NOFOLLOW | constants.O_NONBLOCK);
  try {
    const initial = await file.stat({ bigint: true });
    if (!initial.isFile() || initial.size < 1n || initial.size > BigInt(maximumBytes)) {
      throw new Error(`${label} must be a nonempty regular file within its size limit.`);
    }
    if (canonicalArchive && await realpath(path) !== path) throw new Error(`${label} must not use symbolic links.`);

    const buffer = Buffer.alloc(maximumBytes + 1);
    let length = 0;
    while (length < buffer.length) {
      const { bytesRead } = await file.read(buffer, length, buffer.length - length, null);
      if (bytesRead === 0) break;
      length += bytesRead;
    }
    const final = await file.stat({ bigint: true });
    if (length > maximumBytes || BigInt(length) !== initial.size || final.mtimeNs !== initial.mtimeNs || final.ctimeNs !== initial.ctimeNs) {
      throw new Error(`${label} changed while it was being read.`);
    }
    if (canonicalArchive) {
      const named = await lstat(path, { bigint: true });
      if (!named.isFile() || named.dev !== initial.dev || named.ino !== initial.ino || await realpath(path) !== path) {
        throw new Error(`${label} changed while it was being read.`);
      }
    }
    return buffer.subarray(0, length);
  } finally {
    await file.close();
  }
}

function json(bytes, label) {
  try { return JSON.parse(decodeUTF8.decode(bytes)); }
  catch { throw new Error(`${label} must contain UTF-8 JSON.`); }
}

function trustedOrigin(value) {
  if (typeof value !== 'string' || value.length > 512 || !/^https:\/\/[^/?#@\s\\]+\/?$/u.test(value)) {
    throw new Error('Provide a trusted HTTPS Universal Link origin, without a port or path.');
  }
  const url = URL.parse(value);
  const authority = value.slice('https://'.length).replace(/\/$/u, '');
  const explicitPort = authority.startsWith('[') ? !authority.endsWith(']') : authority.includes(':');
  if (!url || !url.hostname || explicitPort || url.username || url.password || url.pathname !== '/' || url.search || url.hash) {
    throw new Error('Provide a trusted HTTPS Universal Link origin, without a port or path.');
  }
  return url.origin;
}

async function readArchive(directory, archive) {
  if (typeof archive !== 'string' || archive.length > 240 || !archive.endsWith('.json')) {
    throw new Error('Every archive must use a relative JSON path.');
  }
  const components = archive.split('/');
  if (components.length > 8 || !components.every(validPathComponent)) {
    throw new Error('Every archive must use a relative JSON path without traversal.');
  }
  let parent = directory;
  for (const component of components.slice(0, -1)) {
    parent = join(parent, component);
    if (!(await lstat(parent)).isDirectory()) throw new Error(`Archive ${archive} must not use symbolic links.`);
  }
  return readBoundedFile(join(parent, components.at(-1)), maximumArchiveBytes, `Archive ${archive}`, true);
}

function packageMetadata(bytes, archive) {
  const fields = json(bytes, `Archive ${archive}`);
  if (!hasFields(fields, ['formatVersion', 'id', 'version', 'description', 'source']) || fields.formatVersion !== 1) {
    throw new Error(`Archive ${archive} must be a version 1 QuickJS plug-in package.`);
  }
  const { id, version, description, source } = fields;
  const parts = typeof version === 'string' ? version.split('.') : [];
  if (typeof id !== 'string' || id.length > 32 || !/^[a-z]/u.test(id) || /[^a-z0-9_]/u.test(id) ||
      parts.length !== 3 || !parts.every(part => /^(?:0|[1-9][0-9]{0,5})$/u.exec(part)?.[0] === part) ||
      typeof description !== 'string' || !description.trim() || description.length > 280 ||
      !description.isWellFormed() || /[\p{Cc}\p{Cf}]/u.test(description) ||
      typeof source !== 'string' || !source || !source.isWellFormed() || Buffer.byteLength(source) > 64 * 1024 || source.includes('\0')) {
    throw new Error(`Archive ${archive} contains invalid QuickJS plug-in metadata or source.`);
  }
  return { id, version, description };
}

async function readSigningKey(path) {
  let bytes;
  try {
    bytes = await readBoundedFile(path, 16 * 1024, 'Signing key');
    const key = createPrivateKey({ key: bytes, format: 'pem' });
    if (key.asymmetricKeyType !== 'ed25519') throw new Error('Unexpected signing key type.');
    return key;
  } catch {
    throw new Error('Provide a local Ed25519 private key in PEM format.');
  } finally {
    bytes?.fill(0);
  }
}

async function writeExclusive(output, bytes) {
  const temporary = join(dirname(output), `.quickjs-catalog-${randomUUID()}.tmp`);
  const handle = await open(temporary, 'wx', 0o644);
  try {
    try {
      await handle.writeFile(bytes);
      await handle.sync();
    }
    finally { await handle.close(); }
    await link(temporary, output);
  } catch (error) {
    if (error.code === 'EEXIST') throw new Error('The requested catalog file already exists.');
    throw error;
  } finally {
    await unlink(temporary);
  }
}

async function main() {
  const [planPath, privateKeyPath, outputPath] = process.argv.slice(2);
  if (process.argv.length !== 5 || !planPath || !privateKeyPath || !outputPath) {
    throw new Error('Usage: node scripts/sign-quickjs-plugin-catalog.mjs <plan.json> <ed25519-private.pem> <output.json>');
  }
  const outputName = basename(outputPath);
  if (!validPathComponent(outputName) || !outputName.endsWith('.json')) throw new Error('Choose a JSON catalog filename.');
  const selectedDirectory = dirname(resolve(outputPath));
  if (!(await lstat(selectedDirectory)).isDirectory()) throw new Error('Choose an existing catalog directory.');
  const directory = await realpath(selectedDirectory);
  const plan = json(await readBoundedFile(resolve(planPath), maximumCatalogBytes, 'Plan'), 'Plan');
  if (!hasFields(plan, ['revision', 'expiresAt', 'universalLinkOrigin', 'entries']) ||
      !Number.isSafeInteger(plan.revision) || plan.revision < 1 ||
      !Number.isSafeInteger(plan.expiresAt) || plan.expiresAt <= Math.floor(Date.now() / 1000) ||
      !Array.isArray(plan.entries) || plan.entries.length > 200) {
    throw new Error('Provide a positive revision, future UTC Unix expiration, link origin, and up to 200 entries.');
  }
  const origin = trustedOrigin(plan.universalLinkOrigin);
  const ids = new Set();
  const archives = new Set();
  const entries = [];
  for (const entry of plan.entries) {
    if (!hasFields(entry, ['archive', 'minimumAge']) || !Number.isInteger(entry.minimumAge) ||
        entry.minimumAge < 0 || entry.minimumAge > 18 || archives.has(entry.archive)) {
      throw new Error('Every entry must have a unique archive and set its minimum age from 0 to 18.');
    }
    const bytes = await readArchive(directory, entry.archive);
    const metadata = packageMetadata(bytes, entry.archive);
    if (ids.has(metadata.id)) throw new Error(`Plug-in ID ${metadata.id} is listed more than once.`);
    ids.add(metadata.id);
    archives.add(entry.archive);
    entries.push({
      ...metadata, archive: entry.archive, sha256: createHash('sha256').update(bytes).digest('hex'),
      bytes: bytes.length, minimumAge: entry.minimumAge, universalLink: `${origin}/plugins/${metadata.id}`,
    });
  }

  const payload = Buffer.from(JSON.stringify({ kind: 'dsh-quickjs-plugin-catalog', formatVersion: 1,
    revision: plan.revision, expiresAt: plan.expiresAt, entries }));
  const key = await readSigningKey(resolve(privateKeyPath));
  const signature = sign(null, payload, key);
  const envelope = JSON.stringify({ payload: payload.toString('base64'), signature: signature.toString('base64') }) + '\n';
  if (Buffer.byteLength(envelope) > maximumCatalogBytes) throw new Error('The signed catalog exceeds its size limit.');
  await writeExclusive(join(directory, outputName), envelope);
  process.stdout.write(`Signed ${entries.length} QuickJS plug-in release(s).\n`);
}

main().catch(error => {
  process.stderr.write(`${error.message}\n`);
  process.exitCode = 1;
});
