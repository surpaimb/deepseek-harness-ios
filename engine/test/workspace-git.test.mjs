import assert from 'node:assert/strict';
import fs from 'node:fs';
import { chmod, mkdir, mkdtemp, readFile, rm, rmdir, stat, unlink, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import test from 'node:test';
import git from 'isomorphic-git';
import { GitMutation } from '../execution/git-mutation.mjs';
import { runWorkspaceGit } from '../execution/workspace-git.mjs';

async function repository(t) {
  const dir = await mkdtemp(join(tmpdir(), 'dsh-workspace-branches-'));
  t.after(() => rm(dir, { recursive: true, force: true }));
  const run = (...args) => runWorkspaceGit(dir, dir, args);
  const runOK = async (...args) => {
    const result = await run(...args);
    assert.equal(result.exitCode, 0, result.stderr);
    return result.stdout.trimEnd();
  };
  const write = async (path, data) => writeFile(join(dir, path), data);
  const read = async path => readFile(join(dir, path), 'utf8');
  const tip = async (ref = 'HEAD') => git.resolveRef({ fs, dir, ref });
  const snapshot = async () => [
    await tip(), await read('.git/HEAD'), await read('notes.txt'), await readFile(join(dir, '.git/index')),
  ];
  await runOK('init');
  assert.equal(await runOK('branch'), '');
  assert.match((await run('branch', 'empty')).stderr, /first Git commit/);
  await write('notes.txt', 'draft\n');
  await runOK('add', 'notes.txt');
  await runOK('commit', '-m', 'Draft');
  return { dir, run, runOK, write, read, tip, snapshot };
}

test('switches between local branches and fast-forwards the checked-out ref, index and working tree', async t => {
  const { dir, run, runOK, write, read, tip } = await repository(t);
  const draft = await tip();
  await runOK('branch', 'feature/report');
  assert.equal(await runOK('branch', '--list'), '  feature/report\n* main');
  assert.match((await run('branch', 'FEATURE/report')).stderr, /already exists/);
  assert.match((await run('branch', '../outside')).stderr, /relative to the workspace/);
  assert.match((await run('branch', 'ref.lock')).stderr, /valid local branch/);
  assert.match((await run('switch', 'unknown')).stderr, /does not exist/);
  await runOK('switch', 'feature/report');
  await mkdir(join(dir, 'reports', '2026'), { recursive: true });
  await write('reports/2026/summary.txt', 'reviewed\n');
  await chmod(join(dir, 'reports/2026/summary.txt'), 0o755);
  await write('notes.txt', 'published\n');
  await runOK('add', 'reports/2026/summary.txt');
  await runOK('add', 'notes.txt');
  await runOK('commit', '-m', 'Published');
  const published = await tip();
  assert.notEqual(published, draft);

  await runOK('switch', 'main');
  assert.equal(await tip(), draft);
  assert.equal(await read('notes.txt'), 'draft\n');
  await assert.rejects(stat(join(dir, 'reports')), { code: 'ENOENT' });
  assert.equal(await runOK('status', '--short'), '');

  assert.match(await runOK('merge', '--ff-only', 'feature/report'), /^Fast-forward /);
  assert.equal(await tip(), published);
  assert.equal(await read('notes.txt'), 'published\n');
  assert.equal(await read('reports/2026/summary.txt'), 'reviewed\n');
  assert.equal((await stat(join(dir, 'reports/2026/summary.txt'))).mode & 0o100, 0o100);
  assert.equal(await runOK('branch'), '  feature/report\n* main');
  assert.equal(await runOK('status'), '');
  assert.equal(await runOK('merge', 'feature/report'), 'Already up to date.');
  assert.equal((await git.readCommit({ fs, dir, oid: published })).commit.parent[0], draft);
});

test('preserves files, index and refs on dirty, ignored, active-operation or divergent states', async t => {
  const { dir, run, runOK, write, snapshot } = await repository(t);
  await write('.gitignore', 'ignored.txt\n');
  await runOK('add', '.gitignore');
  await runOK('commit', '-m', 'Ignore local files');
  await runOK('switch', '-c', 'feature');
  await write('notes.txt', 'feature text\n');
  await runOK('add', 'notes.txt');
  await runOK('commit', '-m', 'Feature change');
  await runOK('switch', 'main');
  const expectUnchanged = async (args, message) => {
    const before = await snapshot();
    const denied = await run(...args);
    assert.equal(denied.exitCode, 1);
    assert.match(denied.stderr, message);
    assert.deepEqual(await snapshot(), before);
  };
  const merge = ['merge', '--ff-only', 'feature'];
  await write('notes.txt', 'dirty worktree\n');
  await expectUnchanged(merge, /dirty/);
  await expectUnchanged(['switch', 'feature'], /dirty/);
  await runOK('add', 'notes.txt');
  await write('notes.txt', 'draft\n');
  await expectUnchanged(merge, /dirty/);
  await runOK('add', 'notes.txt');
  await write('ignored.txt', 'untracked and ignored');
  await expectUnchanged(merge, /dirty/);
  await unlink(join(dir, 'ignored.txt'));
  await write('.git/MERGE_HEAD', 'active merge');
  await expectUnchanged(merge, /active Git operation/);
  await unlink(join(dir, '.git/MERGE_HEAD'));
  await write('notes.txt', 'main change\n');
  await runOK('add', 'notes.txt');
  await runOK('commit', '-m', 'Different main change');
  await expectUnchanged(merge, /diverged/);
  assert.equal(await runOK('status'), '');
});

test('restores file contents and directories after a failed filesystem mutation', async t => {
  const { dir, write, read } = await repository(t);
  const update = new GitMutation(dir);
  const old = join(dir, 'notes.txt');
  const folder = join(dir, 'created');
  await write('another.txt', 'untouched');
  await update.enqueue(() => update.write('writeFile', old, 'replacement'));
  await update.enqueue(() => update.write('mkdir', folder));
  await update.enqueue(() => update.write('writeFile', join(folder, 'new.txt'), 'new file'));
  await update.enqueue(() => update.write('unlink', join(dir, 'another.txt')));
  await assert.rejects(
    update.enqueue(() => update.write('writeFile', join(folder, 'missing', 'failure.txt'), 'failure')),
    { code: 'ENOENT' }
  );
  await update.rewind();
  assert.equal(await read('notes.txt'), 'draft\n');
  assert.equal(await read('another.txt'), 'untouched');
  await assert.rejects(stat(folder), { code: 'ENOENT' });
});

test('serializes competing changes across tools opened on the same repository', async t => {
  const { dir, run, runOK, tip } = await repository(t);
  await mkdir(join(dir, 'nested'));
  const [terminal, bash] = await Promise.all([
    run('branch', 'terminal'),
    runWorkspaceGit(dir, '/workspace/nested', ['branch', 'bash']),
  ]);
  const [winner, loser] = [terminal, bash].sort((left, right) => left.exitCode - right.exitCode);
  assert.equal(winner.exitCode, 0);
  assert.equal(loser.exitCode, 1);
  assert.match(loser.stderr, /active Git operation/);
  assert.equal((await runOK('branch')).split('\n').length, 2);
  const created = terminal.exitCode === 0 ? 'terminal' : 'bash';
  assert.equal(await tip(`refs/heads/${created}`), await tip());
});

test('honors the native publication reservation and proceeds after a process exits', async t => {
  const { dir, run, runOK, tip, snapshot } = await repository(t);
  const marker = `.git/dsh-git-lease-${process.pid}-a0000000-b000-4000-8000-000000000000`;
  const expired = '.git/dsh-git-lease-2147483647-a0000000-b000-4000-8000-000000000001';
  await mkdir(join(dir, marker));
  await mkdir(join(dir, expired));
  const before = await snapshot();
  const busy = await run('branch', 'blocked');
  assert.equal(busy.exitCode, 1);
  assert.match(busy.stderr, /active Git operation/);
  assert.deepEqual(await snapshot(), before);
  await assert.rejects(stat(join(dir, '.git/refs/heads/blocked')), { code: 'ENOENT' });
  await rmdir(join(dir, marker));
  await runOK('branch', 'unblocked');
  assert.equal(await tip('refs/heads/unblocked'), await tip());
  assert.equal((await stat(join(dir, expired))).isDirectory(), true);
});
