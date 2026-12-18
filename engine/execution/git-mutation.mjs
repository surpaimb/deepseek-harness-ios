import { randomUUID } from 'node:crypto';
import { constants } from 'node:fs';
import * as fs from 'node:fs/promises';
import { dirname, join } from 'node:path';
import { checkWorkspaceEntry } from './workspace-fs.mjs';

export const gitFileLimit = 8 * 1024 * 1024;
export const gitReadLimit = 32 * 1024 * 1024;

async function replaceFile(path, data, mode, encoding) {
  const temporary = join(dirname(path), `.dsh-git-${randomUUID()}`);
  const file = await fs.open(temporary, 'wx', mode);
  try {
    try { await file.writeFile(data, { encoding }); }
    finally { await file.close(); }
    await fs.rename(temporary, path);
  } finally {
    await fs.unlink(temporary).catch(error => {
      if (error.code !== 'ENOENT') throw error;
    });
  }
}

async function existingEntry(path) {
  return await fs.lstat(path).catch(error => {
    if (error.code !== 'ENOENT') throw error;
  });
}

// isomorphic-git checks paths in parallel. Serialize its writes so we can
// rewind successful filesystem mutations in reverse order after an error.
export class GitMutation {
  #dir;
  #tail = Promise.resolve();
  #undo = [];
  #bytes = 0;
  #stopped = false;

  constructor(dir) {
    this.#dir = dir;
  }

  enqueue(write) {
    const task = this.#tail.then(() => {
      if (this.#stopped) throw new Error('Git stopped after a workspace change failed');
      return write();
    });
    this.#tail = task.catch(() => {});
    return task;
  }

  async write(method, path, ...args) {
    const previous = await existingEntry(path);
    if (method === 'mkdir') {
      await fs.mkdir(path, ...args);
      this.#undo.push(() => this.#restore(path, () => fs.rmdir(path)));
      return;
    }
    if (method === 'rmdir') {
      await fs.rmdir(path);
      this.#undo.push(() => this.#restore(path, () => fs.mkdir(path, { mode: previous.mode & 0o777 })));
      return;
    }

    let snapshot;
    let mode;
    if (previous) {
      this.#bytes += previous.size;
      if (!previous.isFile() || previous.nlink !== 1 ||
          previous.size > gitFileLimit || this.#bytes > gitReadLimit) {
        throw new Error('Git cannot preserve this file before updating the worktree');
      }
      const file = await fs.open(path, constants.O_RDONLY | constants.O_NOFOLLOW | constants.O_NONBLOCK);
      try {
        const current = await file.stat();
        if (!current.isFile() || current.nlink !== 1 || current.ino !== previous.ino || current.dev !== previous.dev ||
            current.size !== previous.size || current.mtimeMs !== previous.mtimeMs) {
          throw new Error('A Git workspace file changed during checkout');
        }
        snapshot = await file.readFile();
        if (snapshot.length !== previous.size) throw new Error('A Git workspace file changed during checkout');
        mode = previous.mode & 0o777;
      } finally {
        await file.close();
      }
    }
    if (method === 'writeFile') {
      const [data, options] = args;
      const encoding = typeof options === 'string' ? options : options?.encoding;
      const requestedMode = options?.mode === 0o777 ? 0o755 : 0o644;
      await replaceFile(path, data, mode ?? requestedMode, encoding);
    } else {
      await fs.unlink(path);
    }
    this.#undo.push(() => this.#restore(path, async () => {
      if (snapshot) await replaceFile(path, snapshot, mode);
      else await fs.unlink(path);
    }));
  }

  async rewind() {
    this.#stopped = true;
    await this.#tail;
    const errors = [];
    for (const undo of this.#undo.reverse()) {
      try { await undo(); }
      catch (error) { errors.push(error); }
    }
    if (errors.length) throw new AggregateError(errors, 'Git could not restore the worktree after an interrupted update');
  }

  async #restore(path, undo) {
    await checkWorkspaceEntry(this.#dir, path);
    await undo();
  }
}
