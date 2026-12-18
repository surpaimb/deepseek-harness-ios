import { open, realpath, stat } from 'node:fs/promises';
import { isAbsolute, relative, resolve, sep } from 'node:path';
import { constants } from 'node:fs';

export async function canonicalDirectory(path) {
  if (typeof path !== 'string' || !isAbsolute(path)) throw new Error('An absolute workspace directory is required');
  const directory = await realpath(path);
  if (!(await stat(directory)).isDirectory()) throw new Error('Workspace path is not a directory');
  return directory;
}

export function contains(directory, path) {
  const position = relative(directory, path);
  return position !== '..' && !position.startsWith(`..${sep}`) && !isAbsolute(position);
}

export function validateWorkspacePath(relativePath) {
  if (typeof relativePath !== 'string' || !relativePath || isAbsolute(relativePath) ||
      relativePath.length > 1024 || /[\x00-\x1f\x7f-\x9f\u202a-\u202e\u2066-\u2069]/u.test(relativePath) ||
      relativePath.includes(':') || relativePath.includes('\\') || relativePath.split('/').includes('..')) {
    throw new Error('Use a file path relative to the workspace');
  }
  return relativePath;
}

export async function readWorkspaceText(directory, relativePath, signal) {
  const limit = 64 * 1024;
  validateWorkspacePath(relativePath);
  signal?.throwIfAborted();
  const target = await realpath(resolve(directory, relativePath));
  if (!contains(directory, target)) throw new Error('File is outside the workspace');
  const file = await open(target, constants.O_RDONLY | (constants.O_NOFOLLOW ?? 0) | (constants.O_NONBLOCK ?? 0));
  try {
    const metadata = await file.stat();
    if (!metadata.isFile() || metadata.nlink !== 1) {
      throw new Error('The workspace path must identify a regular file without hard links');
    }
    const bytes = Buffer.alloc(limit + 1);
    let offset = 0;
    while (offset < bytes.length) {
      signal?.throwIfAborted();
      const { bytesRead } = await file.read(bytes, offset, bytes.length - offset, offset);
      if (bytesRead === 0) break;
      offset += bytesRead;
    }
    if (offset > limit) throw new Error('Workspace text reads are limited to 64 KiB per call');
    return new TextDecoder('utf-8', { fatal: true }).decode(bytes.subarray(0, offset));
  } finally {
    await file.close();
  }
}
