import { relative, resolve, sep } from 'node:path';
import { contains, validateWorkspacePath } from '../workspace.mjs';

export const listWorkspaceDirectoryTool = 'list_workspace_directory';
export const searchWorkspaceTextTool = 'search_workspace_text';
export const workspaceDiscoveryToolNames = Object.freeze([listWorkspaceDirectoryTool, searchWorkspaceTextTool]);

const defaultResults = 20;
const maximumResults = 50;
const maximumEntries = 256;
const maximumDepth = 5;
const maximumFileBytes = 64 * 1024;
const maximumTextBytes = 512 * 1024;
const maximumResultBytes = 27 * 1024;
const maximumLineCharacters = 160;
const queryControls = /[\x00-\x08\x0a-\x1f\x7f-\x9f\u2028-\u202e\u2066-\u2069]/u;

const pathAndLimit = {
  path: { type: 'string', description: 'Relative directory path. Use "." for the current session directory.' },
  limit: { type: 'integer', minimum: 1, maximum: maximumResults, description: 'Maximum results. Defaults to 20.' },
};

function discoveryInput(args, search) {
  const path = validateWorkspacePath(args?.path);
  if (!path.trim()) throw new Error('Use a file path relative to the workspace');
  const limit = args?.limit ?? defaultResults;
  if (!Number.isInteger(limit) || limit < 1 || limit > maximumResults) {
    throw new Error('The result limit must be between 1 and 50');
  }
  const query = args?.query;
  if (search && (typeof query !== 'string' || !query || Buffer.byteLength(query) > 128 || queryControls.test(query))) {
    throw new Error('Use a literal single-line query of at most 128 UTF-8 bytes');
  }
  return { path, limit, query };
}

export function prepareWorkspaceDiscovery(call, directory, workspace) {
  const isSearch = call.name === searchWorkspaceTextTool;
  const input = discoveryInput(call.arguments, isSearch);
  const target = resolve(directory, input.path);
  if (!contains(workspace, directory) || !contains(workspace, target)) {
    throw new Error('The directory is outside the workspace');
  }
  const display = relative(workspace, target).split(sep).join('/') || '.';
  const reason = isSearch
    ? `Allow searching for ${JSON.stringify(input.query)} in the workspace directory ${JSON.stringify(display)}?`
    : `Allow listing the workspace directory ${JSON.stringify(display)}?`;
  return { ...input, directory, reason };
}

const rendered = (args, result) => [{ type: 'text', text: JSON.stringify(result) }];

export function registerWorkspaceDiscovery(registry, context, approvals) {
  const execute = action => async (_args, call) => {
    const request = approvals.get(call);
    if (!request) throw new Error('The workspace discovery approval is unavailable');
    const { signal } = call;
    signal?.throwIfAborted();
    const fs = context.fs;
    const target = await fs.resolve(request.path, { cwd: request.directory, signal });
    return action(fs, target, request, signal);
  };
  registry.register({
    name: listWorkspaceDirectoryTool,
    description: 'List regular files and directories directly inside a workspace directory. This does not follow links.',
    parameters: { type: 'object', properties: pathAndLimit, required: ['path'], additionalProperties: false },
    output: { schema: {
      type: 'object', properties: {
        entries: { type: 'array', items: { type: 'object', properties: {
          name: { type: 'string' }, type: { type: 'string', enum: ['file', 'directory'] },
        }, required: ['name', 'type'] } },
        truncated: { type: 'boolean' },
      }, required: ['entries', 'truncated'],
    }, render: rendered },
    execute: execute(list),
  });
  registry.register({
    name: searchWorkspaceTextTool,
    description: 'Search UTF-8 workspace files for a case-sensitive literal. Returns bounded matching lines and relative paths. Does not follow links.',
    parameters: { type: 'object', properties: {
      ...pathAndLimit, query: { type: 'string', description: 'Literal single-line text of at most 128 UTF-8 bytes.' },
    }, required: ['path', 'query'], additionalProperties: false },
    output: { schema: {
      type: 'object', properties: {
        matches: { type: 'array', items: { type: 'object', properties: {
          path: { type: 'string' }, line: { type: 'integer' }, text: { type: 'string' },
        }, required: ['path', 'line', 'text'] } },
        truncated: { type: 'boolean' },
        partial: { type: 'boolean' },
      }, required: ['matches', 'truncated', 'partial'],
    }, render: rendered },
    execute: execute(search),
  });
}

async function list(fs, target, { limit }, signal) {
  const { entries, truncated } = await fs.listDirBounded(target, maximumEntries, signal);
  const visible = [];
  let bytes = 0;
  for (const { name, type } of entries.slice(0, limit)) {
    const item = { name, type };
    bytes += Buffer.byteLength(JSON.stringify(item)) + 1;
    if (bytes > maximumResultBytes) break;
    visible.push(item);
  }
  return { entries: visible, truncated: truncated || entries.length > visible.length };
}

function collectMatches(contents, path, query, matches, limit, remaining) {
  let bytes = 0;
  const lines = contents.split(/\r?\n/);
  for (let index = 0; index < lines.length; index++) {
    const line = lines[index];
    const at = line.indexOf(query);
    if (at < 0) continue;
    // Clip around the match so long lines remain useful inside the transfer limit.
    let start = Math.max(0, at - 32);
    if (line.charCodeAt(start) >= 0xdc00 && line.charCodeAt(start) <= 0xdfff) start--;
    const text = [...line.slice(start, start + maximumLineCharacters * 2)].slice(0, maximumLineCharacters).join('');
    const match = { path, line: index + 1, text };
    bytes += Buffer.byteLength(JSON.stringify(match)) + 1;
    if (matches.length === limit || bytes > remaining) return { bytes, truncated: true };
    matches.push(match);
  }
  return { bytes, truncated: false };
}

async function search(fs, target, { query, limit }, signal) {
  const first = await fs.listDirBounded(target, maximumEntries, signal);
  const queue = first.entries.map(entry => ({ ...entry, path: entry.name, depth: 0 }));
  const matches = [];
  let visited = first.visited;
  let textBytes = 0;
  let matchBytes = 0;
  let truncated = first.truncated;
  let partial = false;
  for (const entry of queue) {
    signal?.throwIfAborted();
    if (entry.type === 'directory') {
      if (entry.depth === maximumDepth || visited >= maximumEntries) {
        truncated = true;
        continue;
      }
      try {
        const page = await fs.listDirBounded(entry.target, maximumEntries - visited, signal);
        visited += page.visited;
        truncated ||= page.truncated;
        for (const child of page.entries) queue.push({
          ...child, path: `${entry.path}/${child.name}`, depth: entry.depth + 1,
        });
      } catch {
        signal?.throwIfAborted();
        partial = true;
      }
      continue;
    }
    if (typeof entry.size !== 'number' || entry.size > maximumFileBytes) {
      partial = true;
      continue;
    }
    if (entry.size === 0) continue;
    if (textBytes + entry.size > maximumTextBytes) {
      truncated = true;
      break;
    }
    try {
      const bytes = await fs.readBytes(entry.target, signal, Math.min(maximumFileBytes, maximumTextBytes - textBytes));
      textBytes += bytes.byteLength;
      if (bytes.includes(0)) continue;
      const contents = new TextDecoder('utf-8', { fatal: true }).decode(bytes);
      const page = collectMatches(contents, entry.path, query, matches, limit, maximumResultBytes - matchBytes);
      matchBytes += page.bytes;
      if (page.truncated) {
        truncated = true;
        break;
      }
    } catch {
      signal?.throwIfAborted();
      partial = true;
    }
  }
  signal?.throwIfAborted();
  return { matches, truncated, partial };
}
