import assert from 'node:assert/strict';
import { mkdtemp, readdir, realpath, rm } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { pathToFileURL } from 'node:url';
import { test } from 'node:test';
import { dispatchDSBotRouting } from '../ds-bot-routing.mjs';
import { openOfficialCLI } from '../execution/official-cli.mjs';

async function fixture(t) {
  const path = await realpath(await mkdtemp(join(tmpdir(), 'dsh-offline-compatibility-')));
  t.after(() => rm(path, { recursive: true, force: true }));
  return path;
}

const first = '00000000-0000-4000-8000-000000000001';
const second = '00000000-0000-4000-8000-000000000002';
const group = { members: [first, second], admin: second, mode: 'admin', mentions: [], everyone: false };
const botPath = process.env.DSH_TEST_DS_BOT_ROUTING_BUNDLE;

test('reports lean build availability and denies arbitrary launcher or DS Bot inputs', async t => {
  const directory = await fixture(t);
  const cli = openOfficialCLI(directory, join(directory, 'unshipped'));
  const missing = pathToFileURL(join(directory, 'unshipped.mjs'));
  assert.deepEqual(await cli.dispatch('info', {}), { available: false });
  await assert.rejects(cli.dispatch('run', { mode: 'headless' }), /fixed DSH diagnostic/);
  await assert.rejects(cli.dispatch('run', { mode: 'version', args: ['plugin'] }), /fixed DSH diagnostic/);
  await assert.rejects(cli.dispatch('run', { mode: 'version' }), /not shipped/);
  assert.deepEqual(await dispatchDSBotRouting('info', {}, missing), { available: false });
  assert.deepEqual(await dispatchDSBotRouting('search/info', {}, missing, missing), { available: false });
  await assert.rejects(dispatchDSBotRouting('search', { texts: ['room note'], query: 'room' }, missing, missing), /not shipped/);
  await assert.rejects(dispatchDSBotRouting('send', group, missing), /explicit DS Bot invite preview/);
  assert.deepEqual(await readdir(directory), []);
  await cli.close();
});

test('searches bounded DS Bot 0.4.7 group messages with neighbors and older pages', { skip: !botPath }, async () => {
  const module = pathToFileURL(join(botPath, 'room-message.mjs'));
  const search = pathToFileURL(join(botPath, 'group-search.js'));
  const texts = ['before', ...Array.from({ length: 22 }, (_, i) => `Room fixture ${i + 1}`), 'after'];
  assert.deepEqual(await dispatchDSBotRouting('search/info', {}, module, search), { available: true });
  const page = await dispatchDSBotRouting('search', { texts, query: 'FIXTURE room room' }, module, search);
  assert.equal(page.hits.length, 20);
  assert.deepEqual(page.hits[0], { seq: 23, before: 22, after: 24 });
  assert.equal(page.hasMore, true);
  const next = await dispatchDSBotRouting('search', { texts, query: 'fixture room', before: page.hits.at(-1).seq }, module, search);
  assert.deepEqual(next, { hits: [{ seq: 3, before: 2, after: 4 }, { seq: 2, before: 1, after: 3 }], hasMore: false });
  await assert.rejects(dispatchDSBotRouting('search', { texts, query: ' ', before: 0 }, module, search), /Invalid DS Bot/);
  await assert.rejects(dispatchDSBotRouting('search', { texts: Array(9).fill('字'.repeat(1365)), query: '字' }, module, search), /Invalid DS Bot/);
  await assert.rejects(dispatchDSBotRouting('search', { texts, query: 'room', workspace: '/private' }, module, search), /Invalid DS Bot/);
});

const cliPath = process.env.DSH_TEST_OFFICIAL_CLI_BUNDLE;
test('calls the official 0.3.0-rc.2 launcher and composes the default headless config without profile boot', {
  skip: !cliPath, timeout: 15_000,
}, async t => {
  const directory = await fixture(t);
  const cli = openOfficialCLI(directory, cliPath);
  t.after(() => cli.close());
  assert.deepEqual(await cli.dispatch('info', {}), { available: true });
  assert.equal((await cli.dispatch('run', { mode: 'version' })).output.trim(), '0.3.0-rc.2');
  assert.match((await cli.dispatch('run', { mode: 'help' })).output, /Usage: dsh/);
  const { output } = await cli.dispatch('run', { mode: 'headlessDefaults' });
  assert.match(output, /# == @deepseek-ai\/dsh-base, patched by @deepseek-ai\/dsh-headless/);
  assert.deepEqual(await readdir(directory), []);
});

test('uses DS Bot 0.4.7 invite rules for admins, an ordered group and selected members', { skip: !botPath }, async () => {
  const module = pathToFileURL(join(botPath, 'room-message.mjs'));
  assert.deepEqual(await dispatchDSBotRouting('info', {}, module), { available: true });
  assert.deepEqual(await dispatchDSBotRouting('invite', group, module), {
    members: [second], ordered: false, reason: 'user_admin',
  });
  assert.deepEqual(await dispatchDSBotRouting('invite', { ...group, mode: 'everyone' }, module), {
    members: [second, first], ordered: true, reason: 'user_everyone',
  });
  assert.deepEqual(await dispatchDSBotRouting('invite', { ...group, mentions: [first] }, module), {
    members: [first], ordered: false, reason: 'user_mention',
  });
  assert.deepEqual(await dispatchDSBotRouting('invite', { ...group, everyone: true }, module), {
    members: [second, first], ordered: false, reason: 'user_all',
  });
  await assert.rejects(dispatchDSBotRouting('invite', { ...group, mentions: [first, second, first] }, module), /Invalid DS Bot/);
  await assert.rejects(dispatchDSBotRouting('invite', { ...group, mentions: [first], everyone: true }, module), /Invalid DS Bot/);
  await assert.rejects(dispatchDSBotRouting('invite', { ...group, text: '@Reviewer' }, module), /explicit DS Bot/);
});
