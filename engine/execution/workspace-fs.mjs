import { lstat, opendir, readdir } from 'node:fs/promises';
import { isAbsolute, relative, resolve, sep } from 'node:path';
import { FsError } from '@deepseek-ai/dsh-fs';
import LocalFileSystem from '@deepseek-ai/dsh-fs-local';
import { contains, validateWorkspacePath } from '../workspace.mjs';

export const shellWorkspace = '/workspace';

// The app grants a fixed directory. Unlike the desktop sandbox modes, this
// resource boundary does not widen when a tool request is approved.
function denied() {
  return new FsError('The path is outside the accessible workspace or is a filesystem link.', 'FS_PERMISSION_DENIED');
}

function workspacePath(root, path, cwd = root) {
  if (typeof path !== 'string' || !path.trim() || path.startsWith('~') || path.includes('\0') ||
      !isAbsolute(cwd) || !contains(root, cwd)) {
    throw denied();
  }
  const inShell = (path === shellWorkspace || path.startsWith(`${shellWorkspace}/`)) &&
    !(isAbsolute(path) && contains(root, resolve(path)));
  const target = inShell ? resolve(root, `.${path.slice(shellWorkspace.length)}`) : resolve(cwd, path);
  if (!contains(root, target) || relative(root, target).includes(':')) throw denied();
  return target;
}

export async function checkWorkspaceEntry(root, target, signal) {
  if (!contains(root, target)) throw denied();
  const position = relative(root, target);
  const parts = position === '' ? [] : position.split(sep);
  let current = root;
  for (const part of ['', ...parts]) {
    signal?.throwIfAborted();
    if (part) current = resolve(current, part);
    try {
      const entry = await lstat(current);
      if (entry.isSymbolicLink() || (!entry.isDirectory() && (!entry.isFile() || entry.nlink !== 1))) {
        throw denied();
      }
    } catch (error) {
      if (error.code === 'ENOENT') return;
      if (error.code === 'ENOTDIR') throw new FsError('A workspace path component is not a directory.', 'FS_NOT_DIRECTORY');
      throw error;
    }
  }
}

export function workspaceFileSystem(getWorkspace) {
  const root = () => {
    const workspace = getWorkspace();
    if (!workspace) throw new FsError('The workspace has not been initialized.', 'FS_IO_ERROR');
    return workspace;
  };
  const processPath = target => {
    const path = String(target.targetKey);
    if (!isAbsolute(path) || !contains(root(), path)) throw denied();
    return path;
  };
  const checked = async (target, signal) => {
    await checkWorkspaceEntry(root(), processPath(target), signal);
    return target;
  };

  return class WorkspaceFileSystem extends LocalFileSystem {
    async resolve(path, { cwd, signal } = {}) {
      const workspace = root();
      const target = workspacePath(workspace, path, cwd);
      await checkWorkspaceEntry(workspace, target, signal);
      const resolved = await super.resolve(target, { cwd: workspace, signal });
      if (!contains(workspace, resolved.targetKey)) throw denied();
      return resolved;
    }

    processPath(target) {
      return processPath(target);
    }

    processPathFromHostPath(path) {
      const target = super.processPathFromHostPath(path);
      return target && contains(root(), target) ? target : undefined;
    }

    async lstat(path, { cwd } = {}, signal) {
      const workspace = root();
      const target = workspacePath(workspace, path, cwd);
      await checkWorkspaceEntry(workspace, target, signal);
      return super.lstat(target, { cwd: workspace }, signal);
    }

    async stat(target, signal) {
      return super.stat(await checked(target, signal), signal);
    }

    async watch(target, changed, signal) {
      return super.watch(await checked(target, signal), changed, signal);
    }

    async readText(target, signal) {
      return super.readText(await checked(target, signal), signal);
    }

    async streamText(target, signal) {
      return super.streamText(await checked(target, signal), signal);
    }

    async readBytes(target, signal, maxBytes) {
      return super.readBytes(await checked(target, signal), signal, maxBytes);
    }

    async readByteRange(target, range, signal) {
      return super.readByteRange(await checked(target, signal), range, signal);
    }

    async listDir(target, signal) {
      await checked(target, signal);
      const directory = processPath(target);
      let names;
      try {
        names = await readdir(directory, { withFileTypes: true });
      } catch (error) {
        if (error.code === 'ENOENT') throw new FsError('Workspace directory not found.', 'FS_NOT_FOUND');
        if (error.code === 'ENOTDIR') throw new FsError('Workspace path is not a directory.', 'FS_NOT_DIRECTORY');
        throw error;
      }
      const entries = [];
      for (const name of names.sort((a, b) => a.name.localeCompare(b.name))) {
        if (name.isDirectory() || name.isFile()) {
          try {
            const child = await this.resolve(name.name, { cwd: directory, signal });
            const info = await this.stat(child, signal);
            if (info) entries.push({ name: name.name, ...info, target: child });
          } catch (error) {
            if (error.code !== 'FS_PERMISSION_DENIED') throw error;
          }
        }
      }
      return entries;
    }

    async listDirBounded(target, maximum, signal) {
      await checked(target, signal);
      const path = processPath(target);
      const directory = await opendir(path).catch(error => {
        if (error.code === 'ENOENT') throw new FsError('Workspace directory not found.', 'FS_NOT_FOUND');
        if (error.code === 'ENOTDIR') throw new FsError('Workspace path is not a directory.', 'FS_NOT_DIRECTORY');
        throw new FsError('Unable to read the workspace directory.', 'FS_IO_ERROR');
      });
      const entries = [];
      let visited = 0;
      let truncated = false;
      try {
        while (visited < maximum) {
          signal?.throwIfAborted();
          const entry = await directory.read();
          if (!entry) break;
          visited++;
          if (!entry.isDirectory() && !entry.isFile()) continue;
          try {
            validateWorkspacePath(entry.name);
          } catch {
            continue;
          }
          try {
            const child = await this.resolve(entry.name, { cwd: path, signal });
            const info = await this.stat(child, signal);
            if (info?.type === 'directory' || info?.type === 'file') entries.push({ name: entry.name, ...info, target: child });
          } catch (error) {
            signal?.throwIfAborted();
            if (error.code === 'FS_PERMISSION_DENIED' || error.code === 'FS_NOT_FOUND') continue;
            throw new FsError('Unable to read a workspace directory entry.', 'FS_IO_ERROR');
          }
        }
        if (visited === maximum) {
          signal?.throwIfAborted();
          truncated = await directory.read() !== null;
        }
      } finally {
        await directory.close();
      }
      await checked(target, signal);
      return { entries: entries.sort((a, b) => a.name < b.name ? -1 : a.name > b.name ? 1 : 0), visited, truncated };
    }

    async writeText(target, content, expected, signal) {
      return super.writeText(await checked(target, signal), content, expected, signal);
    }

    async writeBytes(target, content, expected, signal) {
      return super.writeBytes(await checked(target, signal), content, expected, signal);
    }

    async editText(target, edit, expected, signal) {
      return super.editText(await checked(target, signal), edit, expected, signal);
    }

    async patchText(target, hunks, expected, signal) {
      return super.patchText(await checked(target, signal), hunks, expected, signal);
    }

    async deleteFile(target, expected, signal) {
      return super.deleteFile(await checked(target, signal), expected, signal);
    }

    async moveFile(source, destination, options, signal) {
      await checked(source, signal);
      await checked(destination, signal);
      return super.moveFile(source, destination, options, signal);
    }
  };
}
