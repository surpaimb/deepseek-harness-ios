import assert from 'node:assert/strict';
import { execFile } from 'node:child_process';
import { copyFile, mkdtemp, readFile, rm, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import test from 'node:test';
import { fileURLToPath } from 'node:url';
import { promisify } from 'node:util';

const run = promisify(execFile);
const builder = fileURLToPath(new URL('../../scripts/build-quickjs-npm.mjs', import.meta.url));
const { DSH_QUICKJS_SEMVER_TARBALL: tarball, DSH_QUICKJS_NPM_TEST_RUNNER: runner } = process.env;

async function scratch(t) {
  const directory = await mkdtemp(join(tmpdir(), 'dsh-npm-semver-'));
  t.after(() => rm(directory, { recursive: true, force: true }));
  return directory;
}

test('generates a deterministic archive from the pinned CommonJS closure', { skip: !tarball }, async t => {
  const directory = await scratch(t);
  const first = join(directory, 'version-tool.json');
  const second = join(directory, 'regenerated.json');
  await run(process.execPath, [builder, 'semver', tarball, first]);
  await run(process.execPath, [builder, 'semver', tarball, second]);
  const bytes = await readFile(first);
  assert.deepEqual(bytes, await readFile(second));
  const archive = JSON.parse(bytes);
  assert.equal(archive.id, 'npm_semver');
  assert.equal(archive.version, '7.8.6');
  assert.ok(Buffer.byteLength(archive.source) <= 64 * 1024);
  assert.match(archive.source, /ISC License/);
  assert.doesNotMatch(archive.source, /Usage: semver/u);
  await assert.rejects(run(process.execPath, [builder, 'unreviewed', tarball, first]), /<diff\|semver>/);
});

test('blocks a builtin import introduced into a CommonJS review', { skip: !tarball }, async t => {
  const directory = await scratch(t);
  await copyFile(new URL('./build.mjs', import.meta.url), join(directory, 'build.mjs'));
  const lock = JSON.parse(await readFile(new URL('./semver-7.8.6.json', import.meta.url)));
  lock.modules['functions/satisfies.js'].requires.push('node:fs');
  await writeFile(join(directory, 'semver-7.8.6.json'), JSON.stringify(lock));
  const script = join(directory, 'run.mjs');
  await writeFile(script, "import { run } from './build.mjs';\nawait run(process.argv.slice(2));\n");
  const output = join(directory, 'blocked.json');
  await assert.rejects(run(process.execPath, [script, 'semver', tarball, output]), /must be package-relative/);
  await assert.rejects(readFile(output), { code: 'ENOENT' });
});

test('runs npm version matching and candidate selection in native QuickJS', { skip: !tarball || !runner }, async t => {
  const output = join(await scratch(t), 'npm-semver.json');
  await run(process.execPath, [builder, 'semver', tarball, output]);
  async function execute(args) {
    const { stdout } = await run(runner, [output, JSON.stringify(args)]);
    const reply = JSON.parse(stdout);
    assert.equal(reply.status, 'completed');
    assert.equal(reply.stdoutTruncated, false);
    return JSON.parse(reply.stdout);
  }

  const matches = { operation: 'satisfies', version: '0.2.8', range: '^0.2.3' };
  assert.deepEqual(await execute(matches), { ok: true, value: true });
  assert.deepEqual(await execute({ ...matches, version: '0.3.0' }), { ok: true, value: false });
  assert.deepEqual(await execute({ ...matches, version: '0.2.1', range: '0.2.0 - 0.2.4 || ^2' }), { ok: true, value: true });
  const prerelease = { ...matches, version: '2.1.0-rc.1', range: '>=2.0.0 <3' };
  assert.deepEqual(await execute(prerelease), { ok: true, value: false });
  assert.deepEqual(await execute({ ...prerelease, includePrerelease: true }), { ok: true, value: true });
  const choose = { operation: 'maxSatisfying', versions: ['1.4.0', '1.9.4', '2.1.0', '2.0.1-beta.1'], range: '^1.2' };
  assert.deepEqual(await execute(choose), { ok: true, value: '1.9.4' });
  assert.deepEqual(await execute({ ...choose, range: '^3' }), { ok: true, value: null });
  assert.deepEqual(await execute({ ...choose, versions: Array(129).fill('1.2.3') }), { ok: false, error: 'invalid_arguments' });
  assert.deepEqual(await execute({ ...choose, workingDirectory: '/tmp' }), { ok: false, error: 'invalid_arguments' });
});
