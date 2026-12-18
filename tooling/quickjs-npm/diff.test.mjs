import assert from 'node:assert/strict';
import { execFile } from 'node:child_process';
import { createHash } from 'node:crypto';
import { mkdtemp, readFile, rm, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import test from 'node:test';
import { fileURLToPath } from 'node:url';
import { promisify } from 'node:util';

const run = promisify(execFile);
const builder = fileURLToPath(new URL('../../scripts/build-quickjs-npm-diff.mjs', import.meta.url));
const { DSH_QUICKJS_NPM_TARBALL: tarball, DSH_QUICKJS_NPM_TEST_RUNNER: runner } = process.env;

async function buildFixture(t) {
  const directory = await mkdtemp(join(tmpdir(), 'dsh-npm-diff-'));
  t.after(() => rm(directory, { recursive: true, force: true }));
  const output = join(directory, 'text-diff.json');
  await run(process.execPath, [builder, tarball, output]);
  return { directory, output };
}

test('packages the pinned upstream factory and preserves an existing output', { skip: !tarball }, async t => {
  const { directory, output } = await buildFixture(t);
  const bytes = await readFile(output);
  const { source, ...metadata } = JSON.parse(bytes);
  const lock = JSON.parse(await readFile(new URL('./diff-9.0.0.json', import.meta.url)));
  assert.equal(createHash('sha256').update(bytes).digest('hex'), '2b7d3eff3c30dae81a3bb48285322b58561bb8e0872147cc5bab21235c667941');
  assert.equal(metadata.id, 'npm_text_diff');
  assert.equal(metadata.version, '9.0.0');
  const factoryStart = source.indexOf('((global,factory)=>');
  const factoryEnd = source.indexOf('\nreturn module.exports;', factoryStart);
  assert.equal(createHash('sha256').update(source.slice(factoryStart, factoryEnd)).digest('hex'), lock.entrySHA256);
  assert.match(source, /BSD 3-Clause License/);
  await assert.rejects(run(process.execPath, [builder, tarball, output]), /EEXIST/);
  assert.deepEqual(await readFile(output), bytes);

  const altered = await readFile(tarball);
  altered[altered.length - 1] ^= 1;
  const wrongArchive = join(directory, 'altered.tgz');
  await writeFile(wrongArchive, altered);
  const invalidOutput = join(directory, 'invalid.json');
  await assert.rejects(run(process.execPath, [builder, wrongArchive, invalidOutput]), /pinned SHA-512/);
  await assert.rejects(readFile(invalidOutput), { code: 'ENOENT' });
});

test('runs upstream line diff and unified patch exports in the native QuickJS bridge', { skip: !tarball || !runner }, async t => {
  const { output } = await buildFixture(t);
  async function execute(args) {
    const { stdout } = await run(runner, [output, JSON.stringify(args)]);
    const result = JSON.parse(stdout);
    assert.equal(result.status, 'completed');
    assert.equal(result.stdoutTruncated, false);
    return JSON.parse(result.stdout);
  }

  const before = 'title\n旧文\nlast\n';
  const after = 'title\n新文\nlast\n';
  const compared = await execute({ operation: 'lines', before, after });
  assert.equal(compared.ok, true);
  assert.deepEqual(compared.changes.map(({ value, added, removed }) => [value, !!added, !!removed]), [
    ['title\n', false, false], ['旧文\n', false, true], ['新文\n', true, false], ['last\n', false, false],
  ]);
  const { ok, patch } = await execute({ operation: 'unified', before, after });
  assert.equal(ok, true);
  assert.match(patch, /--- before\n\+\+\+ after\n@@ -1,3 \+1,3 @@\n title\n-旧文\n\+新文\n last\n/u);
  assert.deepEqual(await execute({ operation: 'apply', before, patch }), { ok: true, text: after });
  assert.deepEqual(await execute({ operation: 'apply', before: 'changed\nanywhere\n', patch }), { ok: false, error: 'patch_conflict' });
  assert.deepEqual(await execute({ operation: 'lines', before, after, filename: '/tmp/should-not-be-used' }), { ok: false, error: 'invalid_arguments' });
  assert.deepEqual(await execute({ operation: 'lines', before: 'a\n'.repeat(401), after: 'b\n'.repeat(401) }), { ok: false, error: 'comparison_limit' });
  assert.deepEqual(await execute({ operation: 'lines', before, after: 'x'.repeat(12_000) }), { ok: false, error: 'input_limit' });
  const long = '測'.repeat(3_000);
  assert.deepEqual(await execute({ operation: 'lines', before: long, after: long }), { ok: false, error: 'output_limit' });
});
