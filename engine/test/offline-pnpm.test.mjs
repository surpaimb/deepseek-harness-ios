import assert from 'node:assert/strict';
import { mkdtemp, readdir, realpath, rm, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { test } from 'node:test';
import { openOfflinePackages } from '../execution/offline-pnpm.mjs';

const id = 'spdx-licenses';
const install = { id };
const read = { id, asset: 'index.json' };

async function fixture(t) {
  const directory = await realpath(await mkdtemp(join(tmpdir(), 'dsh-offline-pnpm-')));
  t.after(() => rm(directory, { recursive: true, force: true }));
  return directory;
}

test('the lean engine exposes availability and rejects unshipped or arbitrary package requests', async t => {
  const directory = await fixture(t);
  const packages = openOfflinePackages(directory, join(directory, 'unshipped'));
  assert.deepEqual(await packages.dispatch('catalog'), { available: false, packages: [] });
  await assert.rejects(packages.dispatch('install', install), /not shipped/);
  await assert.rejects(packages.dispatch('install', { id: '../foreign' }), /packaged offline profile/);
  await assert.rejects(packages.dispatch('install', { id, args: ['--no-offline'] }), /packaged offline profile/);
  await assert.rejects(packages.dispatch('catalog', { extra: true }), /packaged offline profile/);
  await packages.close();
  await assert.rejects(packages.dispatch('catalog'), { name: 'AbortError' });
  assert.deepEqual(await readdir(directory), []);
});

const bundle = process.env.DSH_TEST_OFFLINE_PNPM_BUNDLE;
test('actual staged pnpm installs and atomically publishes only the verified offline data', {
  skip: bundle ? false : 'Set DSH_TEST_OFFLINE_PNPM_BUNDLE to the staged app resources', timeout: 30_000,
}, async t => {
  const directory = await fixture(t);
  const packages = openOfflinePackages(join(directory, 'first-account'), bundle);
  const other = openOfflinePackages(join(directory, 'second-account'), bundle);
  const before = await packages.dispatch('catalog');
  assert.equal(before.available, true);
  assert.equal(before.managerVersion, '11.28.5');
  assert.equal(before.packages[0].installed, false);

  const [first, second] = await Promise.all([packages.dispatch('install', install), packages.dispatch('install', install)]);
  assert.deepEqual(first, second);
  assert.equal(first.packages[0].installed, true);
  assert.equal((await other.dispatch('catalog')).packages[0].installed, false);
  const { items } = await packages.dispatch('read', read);
  assert.ok(items.length > 500 && items.includes('MIT') && items.includes('Apache-2.0'));
  await assert.rejects(packages.dispatch('read', { id, asset: '../package.json' }), /Unknown offline package asset/);
  await packages.close();
  await other.close();

  const reopened = openOfflinePackages(join(directory, 'first-account'), bundle);
  const privateRoot = join(directory, 'first-account', 'offline-packages');
  assert.deepEqual(await readdir(privateRoot), [id]);
  assert.deepEqual((await readdir(join(privateRoot, id))).sort(), ['deprecated.json', 'index.json']);
  assert.deepEqual(await reopened.dispatch('read', read), { items });
  await writeFile(join(privateRoot, id, 'index.json'), '[]');
  await assert.rejects(reopened.dispatch('read', read), /digest mismatch/);
  await assert.rejects(reopened.dispatch('install', install), /digest mismatch/);
  assert.equal((await reopened.dispatch('remove', install)).packages[0].installed, false);
  await assert.rejects(reopened.dispatch('read', read), /Install the offline package first/);
  assert.equal((await reopened.dispatch('install', install)).packages[0].installed, true);
  assert.deepEqual(await reopened.dispatch('read', read), { items });
  await reopened.close();
});
