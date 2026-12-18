import * as files from 'node:fs/promises';
import { randomUUID } from 'node:crypto';
import { dirname, isAbsolute, join, relative, resolve, sep } from 'node:path';
import { inflateSync } from 'node:zlib';
import git from 'isomorphic-git';
import { contains, validateWorkspacePath } from '../workspace.mjs';
import { GitMutation, gitFileLimit, gitReadLimit } from './git-mutation.mjs';
import { checkWorkspaceEntry, shellWorkspace } from './workspace-fs.mjs';

const active = new Set();
const readOperations = ['stat', 'lstat', 'readdir', 'readFile'];
const writeOperations = ['mkdir', 'writeFile', 'unlink', 'rmdir'];
const leasePrefix = 'dsh-git-lease-';
const leaseName = /^dsh-git-lease-([1-9][0-9]{0,9})-[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}$/u;

// Swift creates the same unique marker before inspecting the directory. A holder's marker
// stays present for the whole operation, and a marker from an exited process cannot block it.
async function reserveGitDirectory(gitdir, signal) {
  const name = `${leasePrefix}${process.pid}-${randomUUID()}`;
  const path = join(gitdir, name);
  const release = async () => {
    await files.rmdir(path).catch(error => { if (error.code !== 'ENOENT') throw error; });
  };
  await files.mkdir(path, { mode: 0o700 });
  try {
    for (const entry of await files.readdir(gitdir)) {
      if (entry === name || !entry.startsWith(leasePrefix)) continue;
      const match = leaseName.exec(entry);
      if (match && Number(match[1]) <= 2147483647) {
        try { process.kill(Number(match[1]), 0); }
        catch (error) { if (error.code === 'ESRCH') continue; }
      }
      throw new Error('There is an active Git operation for this repository');
    }
    signal?.throwIfAborted();
    return release;
  } catch (error) {
    await release();
    throw error;
  }
}

function gitFilesystem(dir, gitdir, signal, mutation, allowed) {
  let operations = 0;
  let bytes = 0;
  const execute = async (method, path, ...args) => {
    signal?.throwIfAborted();
    if (++operations > 16_384) throw new Error('Git exceeded its workspace file operation limit');
    const target = resolve(path);
    if (!isAbsolute(path) || !contains(dir, target) ||
        (writeOperations.includes(method) && !(allowed ? allowed[method].has(target) : contains(gitdir, target)))) {
      throw new Error('Git path is outside the repository');
    }
    if (target !== dir) validateWorkspacePath(relative(dir, target).split(sep).join('/'));
    await checkWorkspaceEntry(dir, target, signal);
    if (method === 'readdir' && target === dir) {
      return (await files.readdir(target, ...args)).filter(entry => (entry.name ?? entry) !== '.git');
    }
    if (method === 'readFile') {
      const { size } = await files.stat(target);
      bytes += size;
      if (size > gitFileLimit || bytes > gitReadLimit) throw new Error('Git file reads exceed the size limit');
      const object = contains(gitdir, target) ? relative(gitdir, target).split(sep).join('/') : '';
      if (/^objects\/pack\/.+\.pack$/iu.test(object)) throw new Error('Packed Git objects are unavailable on this device');
      if (/^objects\/[a-f0-9]{2}\/[a-f0-9]{38}$/iu.test(object)) {
        const data = await files.readFile(target, { signal });
        bytes += inflateSync(data, { maxOutputLength: gitFileLimit }).length;
        if (bytes > gitReadLimit) throw new Error('Git objects exceed the decompressed read limit');
        return data;
      }
      return await files.readFile(target, typeof args[0] === 'string'
        ? { encoding: args[0], signal } : { ...args[0], signal });
    }
    if (method === 'writeFile' && Buffer.byteLength(args[0]) > gitFileLimit) {
      throw new Error('Git object exceeds the size limit');
    }
    if (mutation && writeOperations.includes(method)) return await mutation.write(method, target, ...args);
    return await files[method](target, ...args);
  };
  const wrap = method => mutation && writeOperations.includes(method)
    ? (...args) => mutation.enqueue(() => execute(method, ...args)) : (...args) => execute(method, ...args);
  const denyLink = async () => { throw new Error('Git filesystem links are unavailable'); };
  return { promises: {
    ...Object.fromEntries([...readOperations, ...writeOperations].map(method => [method, wrap(method)])),
    readlink: denyLink, symlink: denyLink,
  } };
}

async function repository(workspace, cwd, signal) {
  let dir = cwd;
  while (contains(workspace, dir)) {
    const path = join(dir, '.git');
    await checkWorkspaceEntry(workspace, path, signal);
    try {
      if (!(await files.lstat(path)).isDirectory()) throw new Error('Git worktree pointers are unavailable');
      return dir;
    } catch (error) {
      if (error.code !== 'ENOENT') throw error;
    }
    if (dir === workspace) break;
    dir = dirname(dir);
  }
  throw new Error('The workspace does not contain a Git repository');
}

function shortStatus([path, head, worktree, index]) {
  if (head === worktree && head === index) return '';
  if (head === 0 && index === 0) return `?? ${JSON.stringify(path)}\n`;
  const staged = index === head ? ' ' : index === 0 ? 'D' : head === 0 ? 'A' : 'M';
  const unstaged = worktree === index ? ' ' : worktree === 0 ? 'D' : 'M';
  return `${staged}${unstaged} ${JSON.stringify(path)}\n`;
}

function filesystemKey(path) {
  return path.normalize('NFD').toLowerCase().replace(/\p{Default_Ignorable_Code_Point}/gu, '');
}

function branchName(name) {
  validateWorkspacePath(name);
  if (name.startsWith('-') || ['head', '@'].includes(filesystemKey(name)) || name.includes('..') ||
      name.includes('@{') || /[\s~^?*\[]/u.test(name) || name.endsWith('.') ||
      name.split('/').some(part => !part || part.startsWith('.') || filesystemKey(part).endsWith('.lock'))) {
    throw new Error('Use a valid local branch name');
  }
  return name;
}

function branchPath(name) {
  return `refs/heads/${branchName(name)}`;
}

async function currentLocalBranch(options) {
  const ref = await git.currentBranch({ ...options, fullname: true });
  const prefix = 'refs/heads/';
  return ref?.startsWith(prefix) ? ref.slice(prefix.length) : undefined;
}

async function branchTip(options, name) {
  const ref = branchPath(name);
  if (!(await git.listBranches(options)).includes(name)) throw new Error(`Local branch does not exist: ${name}`);
  return await git.resolveRef({ ...options, ref });
}

function allowedWrites(options, refs) {
  const allowed = Object.fromEntries(writeOperations.map(method => [method, new Set()]));
  for (const ref of refs) {
    const path = join(options.gitdir, ref);
    allowed.writeFile.add(path);
    for (let parent = dirname(path); parent !== options.dir; parent = dirname(parent)) {
      allowed.mkdir.add(parent);
    }
  }
  return allowed;
}

async function mutate(options, signal, allowed, perform) {
  const update = new GitMutation(options.dir);
  const fs = gitFilesystem(options.dir, options.gitdir, signal, update, allowed);
  try {
    return await perform({ ...options, fs });
  } catch (error) {
    await update.rewind();
    throw error;
  }
}

async function requireIdleWorktree(options, ref) {
  for (const path of ['MERGE_HEAD', 'CHERRY_PICK_HEAD', 'REVERT_HEAD', 'rebase-merge', 'rebase-apply',
    'sequencer', 'index.lock', 'HEAD.lock', `${ref}.lock`]) {
    const entry = await options.fs.promises.lstat(join(options.gitdir, path)).catch(error => {
      if (error.code !== 'ENOENT') throw error;
    });
    if (entry) throw new Error('Finish the active Git operation before switching or merging.');
  }
}

async function createBranch(options, name, checkout, signal) {
  const path = branchPath(name);
  const existing = (await git.listBranches(options)).map(filesystemKey);
  const key = filesystemKey(name);
  if (existing.some(branch => key === branch || key.startsWith(`${branch}/`) || branch.startsWith(`${key}/`))) {
    throw new Error(`Branch already exists or conflicts with a local branch: ${name}`);
  }
  if (checkout) await requireIdleWorktree(options, path);
  if (!checkout) {
    try { await git.resolveRef({ ...options, ref: 'HEAD' }); }
    catch (error) {
      if (error.code !== 'NotFoundError') throw error;
      throw new Error('Create the first Git commit before creating another branch');
    }
  }
  const allowed = allowedWrites(options, checkout ? [path, 'HEAD'] : [path]);
  await mutate(options, signal, allowed, updated => git.branch({ ...updated, ref: name, checkout }));
  return checkout ? `Switched to a new branch '${name}'\n` : '';
}

async function planCheckout(options, current, target, headRef) {
  await requireIdleWorktree(options, headRef);
  const rows = await git.statusMatrix({ ...options, ignored: true, refresh: false });
  if (rows.some(([, head, worktree, index]) => head !== worktree || head !== index)) {
    throw new Error('The Git worktree or index is dirty. Commit changes and move untracked files before switching or merging.');
  }
  const allowed = allowedWrites(options, ['index', headRef]);
  const seen = new Map();
  const blobs = new Set();
  await git.walk({
    ...options, trees: [git.TREE({ ref: current }), git.TREE({ ref: target }), git.STAGE(), git.WORKDIR({ refresh: false })],
    map: async (path, [before, after, stage, worktree]) => {
      if (path === '.' || (!before && !after)) return;
      validateWorkspacePath(path);
      const name = filesystemKey(path);
      if (name.split('/').some(part => part === '.git' || part === '.' || part === '..' || !part) ||
          (seen.has(name) && seen.get(name) !== path)) {
        throw new Error('Git tree contains a reserved or case/Unicode-colliding workspace path');
      }
      seen.set(name, path);
      const [oldMode, newMode, indexMode, worktreeMode] = await Promise.all(
        [before, after, stage, worktree].map(entry => entry?.mode())
      );
      if (before && (oldMode !== worktreeMode || (oldMode !== 0o040000 && oldMode !== indexMode))) {
        throw new Error(`The Git worktree or index is dirty at ${JSON.stringify(path)}`);
      }
      if ([oldMode, newMode].some(mode => mode !== undefined && ![0o040000, 0o100644, 0o100755].includes(mode))) {
        throw new Error('Git branch switching supports regular files and directories only');
      }
      if (oldMode && newMode && (oldMode === 0o040000) !== (newMode === 0o040000)) {
        throw new Error(`Git cannot replace a file with a directory, or a directory with a file, at ${JSON.stringify(path)}`);
      }
      const absolute = join(options.dir, path);
      if (newMode === 0o040000 || oldMode === 0o040000) {
        if (after) allowed.mkdir.add(absolute);
        if (!after) allowed.rmdir.add(absolute);
      } else if (!before || !after || oldMode !== newMode || await before.oid() !== await after.oid()) {
        if (before) allowed.unlink.add(absolute);
        if (after) {
          allowed.writeFile.add(absolute);
          blobs.add(await after.oid());
        }
      }
    },
  });
  // Verify all incoming loose objects and size limits before any mutation.
  for (const oid of blobs) await git.readBlob({ ...options, oid });
  return allowed;
}

async function applyCheckout(options, target, allowed) {
  await git.checkout({ ...options, ref: target, noUpdateHead: true, track: false });
  // Checkout may try an outer directory before removing its nested directories.
  for (const path of [...allowed.rmdir].sort((left, right) => right.length - left.length)) {
    await options.fs.promises.rmdir(path).catch(error => {
      if (error.code !== 'ENOENT' && error.code !== 'ENOTEMPTY') throw error;
    });
  }
}

async function switchBranch(options, name, signal) {
  const target = await branchTip(options, name);
  if (await currentLocalBranch(options) === name) return `Already on '${name}'\n`;
  let current;
  try { current = await git.resolveRef({ ...options, ref: 'HEAD' }); }
  catch (error) {
    if (error.code !== 'NotFoundError') throw error;
    throw new Error('Create the first Git commit before switching branches');
  }
  const allowed = await planCheckout(options, current, target, 'HEAD');
  await mutate(options, signal, allowed, async updated => {
    await applyCheckout(updated, target, allowed);
    await git.writeRef({ ...updated, ref: 'HEAD', value: branchPath(name), force: true, symbolic: true });
  });
  return `Switched to branch '${name}'\n`;
}

async function mergeBranch(options, name, signal) {
  const branch = await currentLocalBranch(options);
  if (!branch) throw new Error('Switch to a local branch before merging');
  const ref = branchPath(branch);
  const current = await branchTip(options, branch);
  const target = await branchTip(options, name);
  if (current === target || await git.isDescendent({ ...options, oid: current, ancestor: target })) {
    return 'Already up to date.\n';
  }
  if (!await git.isDescendent({ ...options, oid: target, ancestor: current })) {
    throw new Error('Cannot fast-forward: local branches have diverged');
  }
  const allowed = await planCheckout(options, current, target, ref);
  await mutate(options, signal, allowed, async updated => {
    await applyCheckout(updated, target, allowed);
    await git.writeRef({ ...updated, ref, value: target, force: true });
  });
  return `Fast-forward ${current.slice(0, 12)}..${target.slice(0, 12)}\n`;
}

async function execute(options, cwd, command, args, signal) {
  switch (command) {
    case 'init':
      if (args.length !== 0) break;
      await git.init({ ...options, defaultBranch: 'main', noHooks: true });
      return 'Initialized workspace Git repository.\n';
    case 'add': {
      const names = args[0] === '--' ? args.slice(1) : args;
      if (names.length !== 1 || (args[0] !== '--' && names[0].startsWith('-'))) break;
      const path = resolve(cwd, validateWorkspacePath(names[0]));
      if (!contains(options.dir, path) || contains(options.gitdir, path)) throw new Error('Select a repository file');
      if (!(await options.fs.promises.stat(path)).isFile()) throw new Error('Stage one regular file at a time');
      await git.add({ ...options, filepath: relative(options.dir, path).split(sep).join('/') });
      return '';
    }
    case 'status':
      if (args.length && (args.length !== 1 || args[0] !== '--short')) break;
      return (await git.statusMatrix(options)).map(shortStatus).join('');
    case 'commit': {
      if (args.length !== 2 || args[0] !== '-m' || !args[1].trim() || Buffer.byteLength(args[1]) > 4096) break;
      const changed = (await git.statusMatrix(options)).some(([, head,, index]) => head !== index);
      if (!changed) throw new Error('There are no staged changes to commit');
      const author = { name: 'DSH Workspace', email: 'dsh-workspace@local.invalid' };
      return `${await git.commit({ ...options, message: args[1], author })}\n`;
    }
    case 'log': {
      const depth = args.length === 0 ? 20 : args.length === 2 && args[0] === '-n' ? Number(args[1]) : NaN;
      if (!Number.isSafeInteger(depth) || depth < 1 || depth > 50) break;
      return (await git.log({ ...options, depth })).map(({ oid, commit }) =>
        `${oid.slice(0, 12)} ${commit.message.split('\n')[0]}\n`).join('');
    }
    case 'branch': {
      if (args.length === 0 || (args.length === 1 && args[0] === '--list')) {
        const current = await currentLocalBranch(options);
        const branches = await git.listBranches(options);
        return branches.sort().map(branch => `${branch === current ? '*' : ' '} ${branchName(branch)}\n`).join('');
      }
      if (args.length === 1) return await createBranch(options, args[0], false, signal);
      break;
    }
    case 'switch':
      if (args.length === 1) return await switchBranch(options, args[0], signal);
      if (args.length === 2 && args[0] === '-c') return await createBranch(options, args[1], true, signal);
      break;
    case 'merge':
      if (args.length === 1) return await mergeBranch(options, args[0], signal);
      if (args.length === 2 && args[0] === '--ff-only') return await mergeBranch(options, args[1], signal);
      break;
  }
  throw new Error('Usage: git init | add [--] FILE | status [--short] | commit -m MESSAGE | log [-n COUNT] | branch [NAME] | switch [-c] NAME | merge [--ff-only] NAME');
}

export async function runWorkspaceGit(workspace, shellCwd, [command, ...args], signal) {
  try {
    if (command === '--version' && args.length === 0) {
      return { stdout: `isomorphic-git ${git.version()}\n`, stderr: '', exitCode: 0 };
    }
    if (!command) throw new Error('A workspace Git subcommand is required');
    const virtual = shellCwd === shellWorkspace || shellCwd.startsWith(`${shellWorkspace}/`);
    const cwd = virtual && !contains(workspace, shellCwd)
      ? resolve(workspace, `.${shellCwd.slice(shellWorkspace.length)}`) : shellCwd;
    await checkWorkspaceEntry(workspace, cwd, signal);
    const dir = command === 'init' ? cwd : await repository(workspace, cwd, signal);
    const { dev, ino } = await files.stat(dir, { bigint: true });
    const repositoryID = `${dev}:${ino}`;
    if (active.has(repositoryID)) throw new Error('There is an active Git operation for this repository');
    active.add(repositoryID);
    try {
      const gitdir = join(dir, '.git');
      const metadata = await files.lstat(gitdir).catch(error => {
        if (error.code !== 'ENOENT') throw error;
      });
      if (metadata && !metadata.isDirectory()) throw new Error('Git worktree pointers are unavailable');
      const release = metadata && await reserveGitDirectory(gitdir, signal);
      try {
        const stdout = await execute({ fs: gitFilesystem(dir, gitdir, signal), dir, gitdir }, cwd, command, args, signal);
        if (Buffer.byteLength(stdout) > 128 * 1024) throw new Error('Git output exceeds 128 KiB');
        return { stdout, stderr: '', exitCode: 0 };
      } finally {
        await release?.();
      }
    } finally {
      active.delete(repositoryID);
    }
  } catch (error) {
    if (signal?.aborted) throw error;
    return { stdout: '', stderr: `git: ${error.message}\n`, exitCode: 1 };
  }
}
