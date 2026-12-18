import assert from 'node:assert/strict';
import { execFile } from 'node:child_process';
import { createHash, randomUUID } from 'node:crypto';
import { once } from 'node:events';
import { chmod, cp, mkdir, mkdtemp, readFile, rm, stat, symlink, writeFile } from 'node:fs/promises';
import { createServer } from 'node:http';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';
import { setTimeout as delay } from 'node:timers/promises';
import { fileURLToPath } from 'node:url';
import { promisify } from 'node:util';

const exec = promisify(execFile);
const [app, requestedDevice] = process.argv.slice(2);
assert.ok(app && process.argv.length <= 4,
  'Usage: node scripts/smoke-native-git-ios.mjs /path/to/DSHVerification.app [booted simulator UUID]');
const uuidPattern = /^[a-fA-F0-9-]{36}$/;
if (requestedDevice) assert.match(requestedDevice, uuidPattern);
const root = fileURLToPath(new URL('../', import.meta.url));
const run = randomUUID().toUpperCase();
const artifacts = join(root, '.artifacts', 'libgit2-ios', 'simulator', run);
const scratch = await mkdtemp(join(tmpdir(), 'dsh-native-git-'));
const model = 'native-git-fixture';
let bundle;
const answers = new Map();
const requests = new Map();
let server;
let simulator;
let temporaryInstall = false;

async function git(repo, ...args) {
  const environment = {
    PATH: '/usr/bin:/bin',
    GIT_TERMINAL_PROMPT: '0',
    GIT_CONFIG_NOSYSTEM: '1',
    GIT_CONFIG_GLOBAL: '/dev/null',
    GIT_AUTHOR_NAME: 'Git Fixture',
    GIT_COMMITTER_NAME: 'Git Fixture',
    GIT_AUTHOR_EMAIL: 'fixture@example.invalid',
    GIT_COMMITTER_EMAIL: 'fixture@example.invalid'
  };
  return (await exec('/usr/bin/git', ['-C', repo, '-c', 'core.hooksPath=/dev/null', ...args],
    { env: environment, timeout: 20_000 })).stdout.trim();
}

async function makeFixture() {
  const repo = join(scratch, 'fixture');
  await mkdir(repo);
  await git(repo, 'init', '-b', 'main');
  await writeFile(join(repo, 'conflict.txt'), 'base\n');
  await writeFile(join(repo, 'fixture.sh'), '#!/bin/sh\nexit 0\n');
  await chmod(join(repo, 'fixture.sh'), 0o755);
  await mkdir(join(repo, 'docs'));
  await writeFile(join(repo, 'docs', 'selected.txt'), 'intro\nold detail\nend\n');
  await writeFile(join(repo, 'docs', 'unselected.txt'), 'private synthetic detail before\n');
  await writeFile(join(repo, 'mode-only.sh'), '#!/bin/sh\nexit 0\n');
  await writeFile(join(repo, 'binary.dat'), Buffer.from([0, 1, 2, 3, 4]));
  await git(repo, 'add', '.');
  await git(repo, 'commit', '-qm', 'base');
  const base = await git(repo, 'rev-parse', 'HEAD');
  await writeFile(join(repo, 'ours.txt'), 'from ours\n');
  await writeFile(join(repo, 'conflict.txt'), 'ours\n');
  await writeFile(join(repo, 'docs', 'selected.txt'), 'intro\nnew detail\nend\n');
  await writeFile(join(repo, 'docs', 'unselected.txt'), 'private synthetic detail after\n');
  await chmod(join(repo, 'mode-only.sh'), 0o755);
  await writeFile(join(repo, 'binary.dat'), Buffer.from([0, 4, 3, 2, 1]));
  await git(repo, 'add', '.');
  await git(repo, 'commit', '-qm', 'ours');
  const ours = await git(repo, 'rev-parse', 'HEAD');
  await git(repo, 'switch', '-qc', 'clean', base);
  await writeFile(join(repo, 'theirs.txt'), 'from theirs\n');
  await git(repo, 'add', '.');
  await git(repo, 'commit', '-qm', 'clean side');
  const clean = await git(repo, 'rev-parse', 'HEAD');
  await git(repo, 'switch', '-qc', 'conflict', base);
  await writeFile(join(repo, 'conflict.txt'), 'theirs\n');
  await git(repo, 'commit', '-qam', 'conflicting side');
  const conflict = await git(repo, 'rev-parse', 'HEAD');
  await git(repo, 'switch', '-qc', 'diff-limits', base);
  await writeFile(join(repo, 'large-blob.txt'), 'z'.repeat(600 * 1024));
  await writeFile(join(repo, 'large-patch.txt'), 'y'.repeat(70 * 1024) + '\n');
  await symlink('docs/selected.txt', join(repo, 'not-a-regular-file'));
  await git(repo, 'add', '.');
  await git(repo, 'commit', '-qm', 'patch bounds and symlink fixture');
  const diffLimits = await git(repo, 'rev-parse', 'HEAD');
  const exactPatch = await git(repo, 'diff', '--no-ext-diff', '--no-textconv', '--no-renames', base, ours, '--', 'docs/selected.txt');
  const modePatch = await git(repo, 'diff', '--no-ext-diff', '--no-textconv', '--no-renames', base, ours, '--', 'mode-only.sh');
  const expectedTree = await git(repo, 'merge-tree', '--write-tree', ours, clean);
  await git(repo, 'switch', '-q', 'main');
  const originalIndex = await readFile(join(repo, '.git', 'index'));
  await git(repo, 'read-tree', clean);
  const stagedIndex = await readFile(join(repo, '.git', 'index'));
  await writeFile(join(repo, '.git', 'index'), originalIndex);
  const looseRepo = join(scratch, 'loose-fixture');
  await cp(repo, looseRepo, { recursive: true });
  await git(repo, '-c', 'gc.auto=0', 'gc', '--prune=now');
  await git(repo, 'pack-refs', '--all', '--prune');
  assert.match(await git(repo, 'count-objects', '-v'), /packs: [1-9][0-9]*/);
  // This external ODB hint is deliberately unusable. The native snapshot never reads it.
  await writeFile(join(repo, '.git', 'objects', 'info', 'alternates'), '/dsh-native-git-fixture-do-not-follow\n');
  return { repo, looseRepo, base, ours, clean, conflict, expectedTree, stagedIndex, diffLimits, exactPatch, modePatch };
}

function stream(response, tool, toolName = 'host_native_git') {
  response.writeHead(200, { 'Content-Type': 'text/event-stream' });
  const send = frame => response.write(`event: ${frame.type}\ndata: ${JSON.stringify(frame)}\n\n`);
  send({ type: 'message_start', message: {
    id: randomUUID(), type: 'message', role: 'assistant', content: [], model,
    stop_reason: null, stop_sequence: null, usage: { input_tokens: 15, output_tokens: 0 }
  } });
  if (tool) {
    send({ type: 'content_block_start', index: 0, content_block: {
      type: 'tool_use', id: 'git_' + randomUUID(), name: toolName, input: {}
    } });
    send({ type: 'content_block_delta', index: 0, delta: { type: 'input_json_delta', partial_json: JSON.stringify(tool) } });
  } else {
    send({ type: 'content_block_start', index: 0, content_block: { type: 'text', text: '' } });
    send({ type: 'content_block_delta', index: 0, delta: { type: 'text_delta', text: 'Fixture complete.' } });
  }
  send({ type: 'content_block_stop', index: 0 });
  send({ type: 'message_delta', delta: { stop_reason: tool ? 'tool_use' : 'end_turn', stop_sequence: null },
    usage: { output_tokens: 8 } });
  send({ type: 'message_stop' });
  response.end();
}

const simctl = (...args) => exec('xcrun', ['simctl', ...args], { timeout: 125_000 });

try {
  assert.ok((await stat(resolve(app))).isDirectory(), "Select a built Debug .app directory");
  bundle = (await exec('/usr/bin/plutil', ['-extract', 'CFBundleIdentifier', 'raw', '-o', '-', join(resolve(app), 'Info.plist')])).stdout.trim();
  if (requestedDevice) assert.match(bundle, /^dev\.dshruntime\.nativegit\.fixture\.[a-f0-9]{16}$/);
  await mkdir(artifacts, { recursive: true });
  console.log("Native Git simulator artifacts:", artifacts);
  const fixture = await makeFixture();
  const fileMerge = output => ({ basePath: 'file-merge/base.txt', currentPath: 'file-merge/current.txt',
    incomingPath: 'file-merge/incoming.txt', destinationPath: 'file-merge/' + output });
  const diff = (filePath, ours = fixture.base, theirs = fixture.ours) => ({ operation: 'diff', ours, theirs, filePath });
  const commands = new Map([
    ['native-git-dsh-denied', { operation: 'log' }],
    ['native-git-native-denied', { operation: 'log' }],
    ['native-git-packed-log', { operation: 'log', limit: 8 }],
    ['native-git-clean-merge', { operation: 'mergePreview', ours: fixture.ours, theirs: fixture.clean }],
    ['native-git-conflict-merge', { operation: 'mergePreview', ours: fixture.ours, theirs: fixture.conflict }],
    ['native-git-diff-dsh-denied', diff('docs/selected.txt')],
    ['native-git-diff-native-denied', diff('docs/selected.txt')],
    ['native-git-diff-selected', diff('docs/selected.txt')],
    ['native-git-diff-mode', diff('mode-only.sh')],
    ['native-git-diff-binary', diff('binary.dat')],
    ['native-git-diff-added', diff('ours.txt')],
    ['native-git-diff-deleted', diff('ours.txt', fixture.ours, fixture.base)],
    ['native-git-diff-unchanged', diff('fixture.sh')],
    ['native-git-diff-blob-limit', diff('large-blob.txt', fixture.base, fixture.diffLimits)],
    ['native-git-diff-output-limit', diff('large-patch.txt', fixture.base, fixture.diffLimits)],
    ['native-git-diff-symlink', diff('not-a-regular-file', fixture.base, fixture.diffLimits)],
    ['native-git-diff-traversal', diff('../docs/selected.txt')],
    ['native-git-file-dsh-denied', fileMerge('rejected-dsh.txt')],
    ['native-git-file-native-denied', fileMerge('rejected-native.txt')],
    ['native-git-file-save', fileMerge('saved.txt')]
  ]);
  let failure;
  server = createServer(async (request, response) => {
    try {
      assert.equal(new URL(request.url, 'http://127.0.0.1').pathname, '/v1/messages');
      assert.equal(request.headers['x-api-key'], 'native-git-fixture-only');
      const chunks = [];
      for await (const chunk of request) chunks.push(chunk);
      const payload = JSON.parse(Buffer.concat(chunks).toString('utf8'));
      assert.ok(payload.tools.some(tool => tool.name === 'host_native_git'));
      assert.ok(payload.tools.some(tool => tool.name === 'host_native_git_file_merge'));
      const blocks = payload.messages.flatMap(message => typeof message.content === 'string'
        ? [{ type: 'text', text: message.content }] : message.content);
      const command = [...commands.keys()].find(key => blocks.some(block => block.type === 'text' && block.text.includes(key)));
      assert.ok(command, 'The fixture received an unknown command');
      const result = blocks.findLast(block => block.type === 'tool_result');
      if (result) {
        const value = typeof result.content === 'string' ? result.content
          : result.content.filter(block => block.type === 'text').map(block => block.text).join('\n');
        answers.set(command, value);
        stream(response);
      } else {
        requests.set(command, (requests.get(command) ?? 0) + 1);
        const toolName = command.startsWith('native-git-file-') ? 'host_native_git_file_merge' : 'host_native_git';
        stream(response, commands.get(command), toolName);
      }
    } catch (error) {
      failure = error.message;
      response.writeHead(400).end();
    }
  });
  const listening = once(server, 'listening');
  server.listen(0, '127.0.0.1');
  await listening;
  if (requestedDevice) {
    const { stdout } = await simctl('list', 'devices', 'booted', '-j');
    assert.ok(Object.values(JSON.parse(stdout).devices).flat().some(device => device.udid === requestedDevice && device.state === 'Booted'),
      'The selected simulator must be booted');
    simulator = requestedDevice;
    const installed = await simctl('listapps', simulator);
    assert.equal(installed.stdout.includes(bundle), false, 'A test app with this bundle ID is already installed');
    temporaryInstall = true;
  } else {
    const device = await simctl('create', 'DSH Git Fixture ' + run.slice(0, 8),
      'com.apple.CoreSimulator.SimDeviceType.iPhone-17e', 'com.apple.CoreSimulator.SimRuntime.iOS-26-3');
    simulator = device.stdout.trim();
    assert.match(simulator, uuidPattern);
    await simctl('boot', simulator);
    await simctl('bootstatus', simulator, '-b');
  }
  await simctl('install', simulator, resolve(app));
  const container = (await simctl('get_app_container', simulator, bundle, 'data')).stdout.trim();
  const directory = join(container, 'Documents', 'DSHNativeGitSmoke', run);
  await mkdir(directory, { recursive: true });
  await cp(fixture.repo, join(directory, 'fixture'), { recursive: true });
  await cp(fixture.looseRepo, join(directory, 'loose-fixture'), { recursive: true });
  await writeFile(join(directory, 'staged.index'), fixture.stagedIndex);
  await writeFile(join(directory, 'commit-fixture.json'), JSON.stringify({ base: fixture.base, ours: fixture.ours,
    clean: fixture.clean, conflict: fixture.conflict, expectedTree: fixture.expectedTree }));
  await simctl('launch', '--terminate-running-process', `--stdout=${join(artifacts, 'app.stdout')}`,
    `--stderr=${join(artifacts, 'app.stderr')}`, simulator, bundle, '--dsh-native-git-smoke',
    run, String(server.address().port));
  let report;
  for (let attempt = 0; attempt < 180; attempt++) {
    try { report = JSON.parse(await readFile(join(directory, 'report.json'), 'utf8')); break; }
    catch (error) { if (error.code !== 'ENOENT') throw error; }
    await delay(350);
  }
  assert.ok(report, 'Native Git smoke app did not write a report');
  await writeFile(join(artifacts, 'report.json'), JSON.stringify(report, null, 2) + '\n');
  assert.equal(report.passed, true, report.error ?? JSON.stringify(report.checks));
  assert.equal(failure, undefined);
  assert.equal(answers.size, commands.size);
  assert.ok([...commands.keys()].every(command => requests.get(command) === 1));
  assert.match(answers.get('native-git-dsh-denied'), /user rejected tool/i);
  assert.match(answers.get('native-git-native-denied'), /user declined the native git request/i);
  const log = JSON.parse(answers.get('native-git-packed-log'));
  const clean = JSON.parse(answers.get('native-git-clean-merge'));
  const conflict = JSON.parse(answers.get('native-git-conflict-merge'));
  assert.equal(log.version, '1.9.7');
  assert.ok(log.packfiles >= 1 && clean.packfiles >= 1 && conflict.packfiles >= 1);
  assert.deepEqual(log.commits.map(commit => commit.id), [fixture.ours, fixture.base]);
  assert.equal(clean.merge.clean, true);
  assert.equal(clean.merge.tree, fixture.expectedTree);
  assert.deepEqual(conflict.merge, { clean: false, conflicts: ['conflict.txt'] });
  assert.match(answers.get('native-git-diff-dsh-denied'), /user rejected tool/i);
  assert.match(answers.get('native-git-diff-native-denied'), /user declined the native git request/i);
  const selected = JSON.parse(answers.get('native-git-diff-selected'));
  assert.ok(selected.packfiles >= 1);
  assert.deepEqual({ ...selected.diff, patch: selected.diff.patch.trimEnd() }, {
    binary: false, changed: true, filePath: 'docs/selected.txt', from: fixture.base, to: fixture.ours,
    oldMode: '100644', newMode: '100644', patch: fixture.exactPatch,
  });
  assert.doesNotMatch(selected.diff.patch, /unselected|private synthetic detail/);
  const mode = JSON.parse(answers.get('native-git-diff-mode')).diff;
  assert.equal(mode.oldMode, '100644');
  assert.equal(mode.newMode, '100755');
  assert.equal(mode.patch.trimEnd(), fixture.modePatch);
  const binary = JSON.parse(answers.get('native-git-diff-binary')).diff;
  assert.equal(binary.binary, true);
  assert.match(binary.patch, /Binary files .* differ/);
  assert.doesNotMatch(binary.patch, /GIT binary patch/);
  const added = JSON.parse(answers.get('native-git-diff-added')).diff;
  const deleted = JSON.parse(answers.get('native-git-diff-deleted')).diff;
  assert.equal(added.oldMode, undefined);
  assert.equal(added.newMode, '100644');
  assert.match(added.patch, /\+from ours/);
  assert.equal(deleted.oldMode, '100644');
  assert.equal(deleted.newMode, undefined);
  assert.match(deleted.patch, /-from ours/);
  const unchanged = JSON.parse(answers.get('native-git-diff-unchanged')).diff;
  assert.equal(unchanged.changed, false);
  assert.equal(unchanged.patch, '');
  assert.match(answers.get('native-git-diff-blob-limit'), /comparison limits/i);
  assert.match(answers.get('native-git-diff-output-limit'), /comparison limits/i);
  assert.match(answers.get('native-git-diff-symlink'), /regular file/i);
  assert.match(answers.get('native-git-diff-traversal'), /exact relative file/i);
  assert.match(answers.get('native-git-file-dsh-denied'), /user rejected tool/i);
  assert.match(answers.get('native-git-file-native-denied'), /user declined saving the merged file/i);
  const file = JSON.parse(answers.get('native-git-file-save'));
  const expectedFile = 'intro\ncurrent-one\ncontext-a\ncontext-b\nincoming-two\nend\n';
  assert.deepEqual(file, { path: 'file-merge/saved.txt', bytes: Buffer.byteLength(expectedFile),
    sha256: createHash('sha256').update(expectedFile).digest('hex') });
  const mergedRepo = join(directory, 'repository-result');
  const [commit, parents, tree, author, message] = (await git(mergedRepo, 'show', '-s', '--format=%H%n%P%n%T%n%an%n%s')).split('\n');
  const branch = await git(mergedRepo, 'symbolic-ref', '--short', 'HEAD');
  const status = await git(mergedRepo, 'status', '--porcelain=v1', '--untracked-files=all');
  const index = (await git(mergedRepo, 'ls-files', '--stage')).split('\n');
  assert.match(commit, /^[0-9a-f]{40}$/);
  assert.match(branch, /^git-merge-[0-9a-f-]{36}$/);
  assert.equal(parents, fixture.ours + ' ' + fixture.clean);
  assert.equal(tree, fixture.expectedTree);
  assert.equal(author, 'Git Merge Fixture');
  assert.equal(message, 'Merge approved fixture branches');
  assert.equal(status, '');
  assert.ok(index.some(entry => /^100755 [0-9a-f]{40} 0\tfixture\.sh$/.test(entry)));
  await writeFile(join(artifacts, 'repository-merge-evidence.json'), JSON.stringify({ commit, parents: parents.split(' '),
    tree, branch, author, message, status, index }, null, 2) + '\n');

  const published = join(directory, 'branch-publication');
  const applied = join(directory, 'branch-applied');
  const publishedBranch = await git(published, 'for-each-ref', '--format=%(refname:short)', 'refs/heads/git-merge-*');
  assert.match(publishedBranch, /^git-merge-[0-9a-f-]{36}$/);
  const [publishedCommit, publishedParents, publishedTree] = (await git(published, 'show', '-s', '--format=%H%n%P%n%T', publishedBranch)).split('\n');
  assert.equal(await git(published, 'rev-parse', 'HEAD'), fixture.ours);
  assert.deepEqual(await readFile(join(published, '.git', 'index')), await readFile(join(fixture.looseRepo, '.git', 'index')));
  assert.equal(await git(published, 'status', '--porcelain=v1', '--untracked-files=all'), '');
  assert.equal(publishedParents, fixture.ours + ' ' + fixture.clean);
  assert.equal(publishedTree, fixture.expectedTree);
  assert.equal(await git(applied, 'symbolic-ref', '--short', 'HEAD'), 'main');
  assert.equal(await git(applied, 'rev-parse', 'HEAD'), publishedCommit);
  assert.equal(await git(applied, 'status', '--porcelain=v1', '--untracked-files=all'), '');
  const appliedIndex = await git(applied, 'ls-files', '--stage');
  assert.ok(appliedIndex.split('\n').some(entry => /^100755 [0-9a-f]{40} 0\tfixture\.sh$/.test(entry)));
  assert.equal(await readFile(join(applied, 'theirs.txt'), 'utf8'), 'from theirs\n');
  await writeFile(join(artifacts, 'branch-publication-evidence.json'), JSON.stringify({
    branch: publishedBranch, commit: publishedCommit, parents: publishedParents.split(' '), tree: publishedTree,
    headAtPublication: fixture.ours, indexUnchangedAtPublication: true, fastForwardedMain: publishedCommit,
    cleanAfterFastForward: true,
  }, null, 2) + '\n');
  await writeFile(join(artifacts, 'model-evidence.json'),
    JSON.stringify({ log, clean, conflict, file, diffs: { selected: selected.diff, mode, binary, added, deleted, unchanged },
      expectedTree: fixture.expectedTree }, null, 2) + '\n');
  console.log('Verified Git approvals, patches, file merge, and two-parent merge publication with a mobile-shell fast-forward.');
  console.log(artifacts);
} finally {
  server?.closeAllConnections();
  server?.close();
  try {
    if (temporaryInstall) {
      await simctl('uninstall', simulator, bundle);
    } else if (simulator && !requestedDevice) {
      await simctl('shutdown', simulator).catch(() => {});
      await simctl('delete', simulator);
    }
  } finally {
    await rm(scratch, { recursive: true, force: true });
  }
}
