import assert from 'node:assert/strict';
import { execFile } from 'node:child_process';
import { createHash, generateKeyPairSync, verify } from 'node:crypto';
import { mkdir, mkdtemp, readFile, rm, symlink, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import test from 'node:test';
import { fileURLToPath } from 'node:url';
import { promisify } from 'node:util';

const run = promisify(execFile);
const signer = fileURLToPath(new URL('./sign-quickjs-plugin-catalog.mjs', import.meta.url));

async function fixture(t) {
  const root = await mkdtemp(join(tmpdir(), 'dsh-quickjs-sign-'));
  t.after(() => rm(root, { recursive: true, force: true }));
  const directory = join(root, 'published');
  const archives = join(directory, 'bundles');
  await mkdir(archives, { recursive: true });
  const { publicKey, privateKey } = generateKeyPairSync('ed25519');
  const keyPath = join(root, 'throwaway.pem');
  await writeFile(keyPath, privateKey.export({ type: 'pkcs8', format: 'pem' }), { flag: 'wx', mode: 0o600 });
  const packageValue = { formatVersion: 1, id: 'trim_input', version: '2.1.0', description: '修剪输入。', source: 'print(input.trim());' };
  const archiveBytes = Buffer.from(`${JSON.stringify(packageValue, null, 2)}\n`);
  await writeFile(join(archives, 'trim.json'), archiveBytes);
  const planPath = join(root, 'reviewed-plan.json');
  const plan = { revision: 7, expiresAt: Math.floor(Date.now() / 1000) + 60,
    universalLinkOrigin: 'https://fixture.example.invalid/', entries: [{ archive: 'bundles/trim.json', minimumAge: 13 }] };
  const output = join(directory, 'publisher-releases.json');
  return { root, directory, archives, packageValue, archiveBytes, plan, output, publicKey, keyPath,
    async sign(changes = {}, selectedKey = keyPath) {
      await writeFile(planPath, JSON.stringify({ ...plan, ...changes }));
      return run(process.execPath, [signer, planPath, selectedKey, output]);
    } };
}

test('signs the reviewed package bytes and preserves the chosen catalog name', async t => {
  const files = await fixture(t);
  const { stdout, stderr } = await files.sign();
  assert.equal(stdout, 'Signed 1 QuickJS plug-in release(s).\n');
  assert.equal(stderr, '');
  const saved = await readFile(files.output);
  const envelope = JSON.parse(saved);
  const payload = Buffer.from(envelope.payload, 'base64');
  assert.equal(verify(null, payload, files.publicKey, Buffer.from(envelope.signature, 'base64')), true);
  assert.deepEqual(JSON.parse(payload), {
    kind: 'dsh-quickjs-plugin-catalog', formatVersion: 1, revision: files.plan.revision, expiresAt: files.plan.expiresAt,
    entries: [{ id: 'trim_input', version: '2.1.0', description: '修剪输入。', archive: 'bundles/trim.json',
      sha256: createHash('sha256').update(files.archiveBytes).digest('hex'), bytes: files.archiveBytes.length,
      minimumAge: 13, universalLink: 'https://fixture.example.invalid/plugins/trim_input' }],
  });
  await assert.rejects(files.sign(), /catalog file already exists/);
  assert.deepEqual(await readFile(files.output), saved);
});

test('rejects traversal and symlinks in the archive path', async t => {
  const files = await fixture(t);
  await symlink(join(files.archives, 'trim.json'), join(files.archives, 'alias.json'));
  await symlink(files.archives, join(files.directory, 'alias-bundles'));
  for (const archive of ['../outside.json', 'bundles/%2e%2e/trim.json', 'bundles/alias.json', 'alias-bundles/trim.json']) {
    await assert.rejects(files.sign({ entries: [{ archive, minimumAge: 0 }] }));
    await assert.rejects(readFile(files.output), { code: 'ENOENT' });
  }
});

test('rejects non-Ed25519 keys, invalid metadata, and forbidden publisher settings', async t => {
  const files = await fixture(t);
  const ec = generateKeyPairSync('ec', { namedCurve: 'P-256' }).privateKey.export({ type: 'pkcs8', format: 'pem' });
  const wrongKey = join(files.root, 'different-throwaway.pem');
  await writeFile(wrongKey, ec, { flag: 'wx', mode: 0o600 });
  await assert.rejects(files.sign({}, wrongKey), /local Ed25519 private key/);
  await assert.rejects(files.sign({ expiresAt: 1 }), /future UTC Unix expiration/);
  await assert.rejects(files.sign({ universalLinkOrigin: 'https://fixture.example.invalid:443' }), /HTTPS Universal Link origin/);
  await assert.rejects(files.sign({ entries: [{ archive: 'bundles/trim.json', minimumAge: 19 }] }), /minimum age/);
  await writeFile(join(files.archives, 'same-id.json'), files.archiveBytes);
  await assert.rejects(files.sign({ entries: [...files.plan.entries, { archive: 'bundles/same-id.json', minimumAge: 0 }] }), /more than once/);
  await writeFile(join(files.archives, 'trim.json'), JSON.stringify({ ...files.packageValue, source: '\ud800' }));
  await assert.rejects(files.sign(), /invalid QuickJS plug-in metadata or source/);
  await assert.rejects(readFile(files.output), { code: 'ENOENT' });
});

test('leaves an existing output symlink and its target untouched', async t => {
  const files = await fixture(t);
  const target = join(files.root, 'existing.json');
  await writeFile(target, 'keep');
  await symlink(target, files.output);
  await assert.rejects(files.sign(), /catalog file already exists/);
  assert.equal(await readFile(target, 'utf8'), 'keep');
  assert.equal(await readFile(files.output, 'utf8'), 'keep');
});
